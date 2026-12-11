TARGET = iphone:clang:16.5:15.0
ARCHS = arm64 arm64e
BF_VERSION := $(shell awk '/^Version:/ {print $$2}' ../control)

include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = BeatFadePrefs

BeatFadePrefs_FILES = BFRootListController.m ../Common/BFPrefs.m ../Common/BFLog.m
BeatFadePrefs_INSTALL_PATH = /Library/PreferenceBundles
BeatFadePrefs_FRAMEWORKS = UIKit
BeatFadePrefs_PRIVATE_FRAMEWORKS = Preferences
BeatFadePrefs_CFLAGS = -fobjc-arc -I../Common -DBF_VERSION=\"$(BF_VERSION)\"

include $(THEOS_MAKE_PATH)/bundle.mk

internal-stage::
	$(ECHO_NOTHING)mkdir -p $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences$(ECHO_END)
	$(ECHO_NOTHING)cp entry.plist $(THEOS_STAGING_DIR)/Library/PreferenceLoader/Preferences/BeatFadePrefs.plist$(ECHO_END)
