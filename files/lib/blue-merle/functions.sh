#!/usr/bin/env ash

# This script provides helper functions for blue-merle
#
# E750 / E750V2 port (firmware 4.8.5). See artifacts/e750-485/port/PORT-PLAN.md
# and the firmware reverse-engineering report at
# artifacts/e750-485/firmware-re/findings/RE-REPORT.md.
#
# Modem transport ground truth (RE-REPORT C2/A5, 4.8.5 stock image): GL's own
# `gl_modem` REQUIRES `-B <bus>` on 4.8.5 and fails with "Bus parameters need
# to be specified" when called bare (`gl_modem AT '<cmd>'` is the obsolete
# 4.3.x form). MODEM_AT() below abstracts this. The E750 ships either an EP06
# or EM060K Quectel modem (shared AT verb surface); detect_modem_variant()
# and resolve_modem_tty() select the right AT tty for the pyserial fallback.

IMEI_GEN=/lib/blue-merle/imei_generate.py

# detect_modem_variant: prints "EP06" or "EM060K" (best-effort). GL's firmware drives
# both Quectel modems; the AT verb surface is shared (AT+EGMR/+GSN/+CIMI/+CFUN), so the
# variant mainly selects the AT tty for the pyserial path. [VERIFY ON HW] the PID map.
detect_modem_variant () {
    # Quectel USB VID 0x2c7c. Override via env/uci for certainty.
    local override="${BLUE_MERLE_MODEM}"
    [ -z "$override" ] && override="$(uci -q get blue-merle.modem.variant 2>/dev/null)"
    if [ -n "$override" ]; then echo "$override"; return 0; fi
    if command -v gl_modem >/dev/null 2>&1; then
        # Route through MODEM_AT so the probe uses the required 4.8.5 form
        # `gl_modem -B $bus AT AT+CGMM` (finding C2) — a bare `gl_modem AT` here
        # fails on 4.8.5 and would make this always fall back to EP06.
        local mm; mm=$(MODEM_AT AT+CGMM 2>/dev/null)
        case "$mm" in
            *EM060*) echo "EM060K"; return 0 ;;
            *EP06*)  echo "EP06";   return 0 ;;
        esac
    fi
    echo "EP06"   # default (original E750 target); callers degrade safely if wrong
}

# resolve_modem_tty: the pyserial AT device. EP06 -> /dev/ttyUSB3 (upstream default);
# EM060K -> the investigation-determined path (RE-REPORT §4). Override: --tty/env/uci.
resolve_modem_tty () {
    local t="${BLUE_MERLE_TTY}"
    [ -z "$t" ] && t="$(uci -q get blue-merle.modem.tty 2>/dev/null)"
    if [ -z "$t" ]; then
        case "$(detect_modem_variant)" in
            EM060K) t="${BLUE_MERLE_TTY_EM060K:-/dev/ttyUSB2}" ;;  # confirm in RE-REPORT §4
            *)      t="/dev/ttyUSB3" ;;
        esac
    fi
    echo "$t"
}

# resolve_modem_bus: the bus id gl_modem REQUIRES on 4.8.5 (RE-REPORT C2). GL's own scripts
# call `gl_modem -B $bus AT '<cmd>'`; bare `gl_modem AT` is the 4.3.x form and no longer valid.
# Reuse GL's get_modem_bus (default "1-1.2") rather than reinventing bus discovery.
resolve_modem_bus () {
    local b="${BLUE_MERLE_BUS}"
    if [ -z "$b" ] && [ -f /lib/functions/modem.sh ]; then
        . /lib/functions/modem.sh 2>/dev/null
        command -v get_modem_bus >/dev/null 2>&1 && b="$(get_modem_bus)"
    fi
    [ -z "$b" ] && b="1-1.2"   # GL default; override via BLUE_MERLE_BUS
    echo "$b"
}

# MODEM_AT "<AT cmd>" -> modem response on stdout. Primary: gl_modem in the REQUIRED 4.8.5 form
# `-B $bus AT '<cmd>'` (RE-REPORT C2) — NOT bare `gl_modem AT`. Fallback: pyserial --at (preserves
# byte-level quoting for EGMR) only when gl_modem is absent.
MODEM_AT () {
    local cmd="$1"
    if command -v gl_modem >/dev/null 2>&1; then
        gl_modem -B "$(resolve_modem_bus)" AT "$cmd"
    else
        BLUE_MERLE_TTY="$(resolve_modem_tty)" python3 "$IMEI_GEN" --at "$cmd"
    fi
}

# PREP_MODEM_ENV: resolve+cache the modem bus and AT tty once per script run.
# MODEM_AT resolves the bus on every call (re-sourcing /lib/functions/modem.sh +
# get_modem_bus), and direct imei_generate.py calls resolve the tty; caching both
# here (via the same env-override guard the resolvers already honor) removes that
# repeated work inside the CFUN/CIMI retry loops. Call once, after sourcing this
# file, ONLY in scripts that talk to the modem. Deliberately NOT run at source
# time: sim.sh sources this file but never touches the modem, and resolve_modem_tty
# does an AT+CGMM probe.
PREP_MODEM_ENV () {
    export BLUE_MERLE_BUS="${BLUE_MERLE_BUS:-$(resolve_modem_bus)}"
    export BLUE_MERLE_TTY="${BLUE_MERLE_TTY:-$(resolve_modem_tty)}"
}

# NOTIFY "<msg>": OLED via MCU JSON on /dev/ttyS0 (E750 sdk4), + log. The E750 HAS a
# free-text OLED surface (unlike E5800), so we keep the original behavior behind the seam.
# The trailing `return 0` is a minimal, behavior-preserving addition (not in the byte-verbatim
# brief snippet): without it the function's exit status is whatever the last guarded statement
# returns, which is 1 whenever mcu_send_message is undefined -- that would trip `set -e`
# callers even though nothing here actually failed. See test_seam.sh Section 5.
NOTIFY () {
    local msg="$1"
    logger -p notice -t blue-merle "$msg"
    [ -c /dev/ttyS0 ] && echo "{ \"msg\": \"$msg\" }" > /dev/ttyS0 2>/dev/null
    command -v mcu_send_message >/dev/null 2>&1 && mcu_send_message "$msg" 2>/dev/null
    return 0
}

# POWEROFF: E750 deliberate MCU poweroff (NOT /sbin/poweroff — see upstream stage2:81).
# Finding C6, unverified on 4.8.5 — keep the MCU JSON mechanism as-is (do NOT swap in
# /sbin/poweroff; upstream stage2:81 warns it bricks). [verify-on-device] C6
# The trailing `return 0` is the same minimal addition as NOTIFY above, for the same reason:
# the guarded ttyS0 write is POWEROFF's only statement besides the log line, so without this
# its exit status is 1 whenever /dev/ttyS0 is absent. See test_seam.sh Section 5.
POWEROFF () {
    logger -p notice -t blue-merle "POWEROFF"
    [ -c /dev/ttyS0 ] && echo '{ "poweroff": "1" }' > /dev/ttyS0 2>/dev/null
    return 0
}

UNICAST_MAC_GEN () {
    loc_mac_numgen=`python3 -c "import random; print(f'{random.randint(0,2**48) & 0b111111101111111111111111111111111111111111111111:0x}'.zfill(12))"`
    loc_mac_formatted=$(echo "$loc_mac_numgen" | sed 's/^\(..\)\(..\)\(..\)\(..\)\(..\)\(..\).*$/\1:\2:\3:\4:\5:\6/')
    echo "$loc_mac_formatted"
}

# randomize BSSID
RESET_BSSIDS () {
    uci set wireless.@wifi-iface[1].macaddr=`UNICAST_MAC_GEN`
    uci set wireless.@wifi-iface[0].macaddr=`UNICAST_MAC_GEN`
    uci commit wireless
    # you need to reset wifi for changes to apply, i.e. executing "wifi"
}


RANDOMIZE_MACADDR () {
    # This changes the MAC address clients see when connecting to the WiFi spawned by the device.
    # You can check with "arp -a" that your endpoint, e.g. your laptop, sees a different MAC after a reboot of the Mudi.
    uci set network.@device[1].macaddr=`UNICAST_MAC_GEN`
    # Here we change the MAC address the upstream wifi sees
    uci set glconfig.general.macclone_addr=`UNICAST_MAC_GEN`
    uci commit network
    # You need to restart the network, i.e. /etc/init.d/network restart
}

READ_ICCID() {
    MODEM_AT AT+CCID
}


READ_IMEI () {
	local answer=1
	while [[ "$answer" -eq 1 ]]; do
	        local imei=$(MODEM_AT AT+GSN | grep -w -E "[0-9]{14,15}")
	        if [[ $? -eq 1 ]]; then
                	echo -n "Failed to read IMEI. Try again? (Y/n): "
	                read answer
	                case $answer in
	                        n*) answer=0;;
	                        N*) answer=0;;
	                        *) answer=1;;
	                esac
	                if [[ $answer -eq 0 ]]; then
	                        exit 1
	                fi
	        else
	                answer=0
	        fi
	done
	echo $imei
}

READ_IMSI () {
	local answer=1
	while [[ "$answer" -eq 1 ]]; do
	        local imsi=$(MODEM_AT AT+CIMI | grep -w -E "[0-9]{6,15}")
	        if [[ $? -eq 1 ]]; then
                	echo -n "Failed to read IMSI. Try again? (Y/n): "
	                read answer
	                case $answer in
	                        n*) answer=0;;
	                        N*) answer=0;;
	                        *) answer=1;;
	                esac
	                if [[ $answer -eq 0 ]]; then
	                        exit 1
	                fi
	        else
	                answer=0
	        fi
	done
	echo $imsi
}


GENERATE_IMEI() {
    local seed=$(head -100 /dev/urandom | tr -dc "0123456789" | head -c10)
    local imei=$(lua /lib/blue-merle/luhn.lua $seed)
    echo -n $imei
}

SET_IMEI() {
    local imei="$1"

    if [[ ${#imei} -eq 14 ]]; then
        BLUE_MERLE_TTY="$(resolve_modem_tty)" python3 "$IMEI_GEN" -s "$imei"
    else
        echo "IMEI is ${#imei} not 14 characters long"
    fi
}

RECORD_IMEI_HINT () {
    local imei="$1"
    # Modem-manager hint: reuse an existing /tmp/modem.* dir if present, else the
    # E750 default (harmless if unused). Do NOT hardcode a bus id that won't match.
    local mdir
    mdir=$(ls -d /tmp/modem.* 2>/dev/null | head -n1)
    [ -z "$mdir" ] && mdir=/tmp/modem.$(resolve_modem_bus)
    mkdir -p "$mdir" && echo "$imei" > "$mdir/modem-imei"
    # LPA leak-prevention (only if the eSIM area exists on this firmware).
    if [ -d /root/esim ]; then
        echo "$imei" > /root/esim/imei
        [ -f /root/esim/log.txt ] && shred -u /root/esim/log.txt
    fi
}

CHECK_ABORT () {
        sim_change_switch=`cat /tmp/sim_change_switch`
        if [[ "$sim_change_switch" = "off" ]]; then
                NOTIFY "SIM change      aborted."
                sleep 1
                exit 1
        fi
}
