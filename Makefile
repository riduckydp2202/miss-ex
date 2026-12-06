# lang: Makefile, file: Makefile, target: iOS arm64 Rootless/Rootful, Theos
THEOS_DEVICE_IP      ?= 192.168.1.1
THEOS_DEVICE_PORT    ?= 22
THEOS_PACKAGE_SCHEME ?= rootless
ARCHS  = arm64
TARGET = iphone:clang:latest:14.0
INSTALL_TARGET_PROCESSES = SpringBoard
include $(THEOS)/makefiles/common.mk

# ---- iClean App — 2-toggle UI ----
APPLICATION_NAME = iClean

iClean_FILES = \
    App/main.m \
    App/ICAppDelegate.m \
    App/ICSimpleViewController.m

iClean_FRAMEWORKS         = UIKit Foundation
iClean_CFLAGS             = -fobjc-arc -Wno-deprecated-declarations
iClean_CODESIGN_FLAGS     = -Sentitlements.plist
iClean_INSTALL_PATH       = /Applications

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
