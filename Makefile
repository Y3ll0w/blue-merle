include $(TOPDIR)/rules.mk

PKG_NAME:=blue-merle
PKG_VERSION:=3.0.0-e750-485
PKG_RELEASE:=$(AUTORELEASE)

# Data-only package (empty Build/Compile — shell/python/lua/LuCI assets only), so it is
# architecture-independent. Declaring this explicitly (best-practices audit item 4) means one
# package installs across targets and opkg never rejects it on an arch-string mismatch.
PKGARCH:=all

PKG_MAINTAINER:=Matthias <matthias@srlabs.de>
PKG_LICENSE:=BSD-3-Clause

include $(INCLUDE_DIR)/package.mk

# gl-sdk4-mcu is kept (unlike the mudi7/E5800 fork): verified present in-image
# on the E750/E750V2, backing mcu_send_message / the OLED notify path.
# python3-pyserial and luci-base are not preinstalled on stock 4.8.5, so
# `opkg install` pulls them from the GL feed — this requires feed network
# access at install time.
define Package/blue-merle
	SECTION:=utils
	CATEGORY:=Utilities
	EXTRA_DEPENDS:=luci-base, gl-sdk4-mcu, coreutils-shred, python3-pyserial
	TITLE:=Anonymity Enhancements for GL-E750/E750V2 (EP06+EM060K, fw 4.8.5)
endef

define Package/blue-merle/description
	The blue-merle package enhances anonymity and reduces forensic traceability
	of the GL-E750 / GL-E750V2 4G mobile wi-fi router. This port targets the
	EP06+EM060K modem pairing on stock firmware 4.8.5.
endef

define Build/Configure
endef

define Build/Compile
endef

define Package/blue-merle/install
	$(CP) ./files/* $(1)/
	$(INSTALL_BIN) ./files/etc/init.d/* $(1)/etc/init.d/
	$(INSTALL_BIN) ./files/etc/gl-switch.d/* $(1)/etc/gl-switch.d/
	$(INSTALL_BIN) ./files/usr/bin/* $(1)/usr/bin/
	$(INSTALL_BIN) ./files/usr/libexec/blue-merle $(1)/usr/libexec/blue-merle
	$(INSTALL_BIN) ./files/lib/blue-merle/imei_generate.py  $(1)/lib/blue-merle/imei_generate.py
endef

define Package/blue-merle/preinst
	#!/bin/sh
	[ -n "$${IPKG_INSTROOT}" ] && exit 0	# buildroot guard

	ABORT_GLVERSION () {
		echo
		[ -f /tmp/sysinfo/model ] && [ -f /etc/glversion ] && \
			echo "You have a $$(cat /tmp/sysinfo/model), firmware $$(cat /etc/glversion)."
		echo "This blue-merle fork targets GL-E750 / GL-E750V2 on firmware 4.8.x."
		echo "It has not been verified on the exact device/firmware you are running."
		echo -n "Continue at your own risk? (y/N): "
		read answer
		case "$$answer" in
			y*|Y*) ;;
			*) exit 1 ;;
		esac
	}

	MODEL=$$(cat /tmp/sysinfo/model 2>/dev/null)
	case "$$MODEL" in
		*GL-E750*)
			GL_VERSION=$$(cat /etc/glversion 2>/dev/null)
			case "$$GL_VERSION" in
				4.8.*) echo "GL-E750/E750V2 firmware $$GL_VERSION is supported" ;;
				4.*)   echo "Firmware $$GL_VERSION is *probably* supported"; ABORT_GLVERSION ;;
				*)     echo "Unknown firmware $$GL_VERSION"; ABORT_GLVERSION ;;
			esac
			;;
		*)	ABORT_GLVERSION ;;
	esac

	# volatile-mac service touches the gl_clients DB; stop it if present (non-fatal)
	[ -x /etc/init.d/gl_clients ] && /etc/init.d/gl_clients stop
	exit 0
endef

define Package/blue-merle/postinst
	#!/bin/sh
	[ -n "$${IPKG_INSTROOT}" ] && exit 0
	if uci -q get switch-button.@main[0] >/dev/null 2>&1; then
		uci set switch-button.@main[0].func='sim'
		uci commit switch-button
	else
		logger -p notice -t blue-merle "no switch-button config; toggle disabled, use CLI/LuCI"
	fi

	[ -x /etc/init.d/gl_clients ] && /etc/init.d/gl_clients start

	[ -c /dev/ttyS0 ] && echo '{ "msg": "Successfully installed Blue Merle" }' > /dev/ttyS0 2>/dev/null
	logger -p notice -t blue-merle "Successfully installed Blue Merle"
	exit 0
endef

define Package/blue-merle/postrm
	#!/bin/sh
	[ -n "$${IPKG_INSTROOT}" ] && exit 0
	if uci -q get switch-button.@main[0] >/dev/null 2>&1; then
		uci -q delete switch-button.@main[0].func
		uci commit switch-button
	fi
	exit 0
endef
$(eval $(call BuildPackage,$(PKG_NAME)))
