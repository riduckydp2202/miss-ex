# Makefile — iClean IPA + tweak, iOS arm64 Rootless, Theos
THEOS_DEVICE_IP      ?= 192.168.1.1
THEOS_DEVICE_PORT    ?= 22
THEOS_PACKAGE_SCHEME ?= rootless
ARCHS  = arm64
TARGET = iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = SpringBoard
include $(THEOS)/makefiles/common.mk

# ---- iClean App ----
APPLICATION_NAME = iClean
iClean_FILES = \
    App/main.m \
    App/ICAppDelegate.m \
    App/ICSimpleViewController.m
iClean_FRAMEWORKS         = UIKit Foundation
iClean_CFLAGS             = -fobjc-arc -Wno-deprecated-declarations
iClean_CODESIGN_FLAGS     = -Sentitlements.plist
iClean_INSTALL_PATH       = /Applications
iClean_INFO_PLIST         = Info.plist

# ---- iCleanTweak ----
TWEAK_NAME = iCleanTweak
iCleanTweak_FILES           = Tweak.xm fishhook.c
iCleanTweak_FRAMEWORKS      = UIKit Foundation AdSupport Security CoreTelephony
iCleanTweak_WEAK_FRAMEWORKS = AppTrackingTransparency
iCleanTweak_PRIVATE_FRAMEWORKS = IOKit
iCleanTweak_CFLAGS          = -fobjc-arc -Wno-deprecated-declarations
iCleanTweak_LIBRARIES       = substrate

include $(THEOS)/makefiles/application.mk
include $(THEOS)/makefiles/tweak.mk

# Bundle dylib + plist into app after staging
# App's install action copies them to DynamicLibraries at runtime
after-stage::
	@STAGEDIR="$(THEOS_STAGING_DIR)"; \
	 APP=$$(find "$$STAGEDIR" -name "iClean.app" -type d 2>/dev/null | head -1); \
	 DYLIB=$$(find "$$STAGEDIR" -name "iCleanTweak.dylib" 2>/dev/null | head -1); \
	 if [ -n "$$APP" ] && [ -n "$$DYLIB" ]; then \
	     cp "$$DYLIB" "$$APP/iCleanTweak.dylib"; \
	     cp iCleanTweak.plist "$$APP/iCleanTweak.plist"; \
	     echo "[iClean] Bundled dylib into app"; \
	 fi

# Create TrollStore-compatible IPA
# Usage: make ipa
ipa: stage
	@rm -rf /tmp/iClean_Payload iClean.ipa
	@mkdir -p /tmp/iClean_Payload
	@APP=$$(find "$(THEOS_STAGING_DIR)" -name "iClean.app" -type d | head -1); \
	 cp -r "$$APP" /tmp/iClean_Payload/; \
	 $(THEOS)/bin/ldid -Sentitlements.plist /tmp/iClean_Payload/iClean.app/iClean; \
	 cd /tmp/iClean_Payload && zip -qr "$(THEOS_PROJECT_DIR)/iClean.ipa" iClean.app; \
	 cd "$(THEOS_PROJECT_DIR)"; \
	 rm -rf /tmp/iClean_Payload; \
	 echo "[iClean] IPA: $$(du -h iClean.ipa | cut -f1)"
