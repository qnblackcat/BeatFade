TARGET = iphone:clang:16.5:16.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = Music Preferences

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = BeatFade

BF_DIRS = Hooks Common Engine Live Experiments
BeatFade_FILES = $(foreach dir,$(BF_DIRS),$(wildcard $(dir)/*.x $(dir)/*.m)) $(wildcard core/bf_*.c)
BeatFade_FRAMEWORKS = Foundation UIKit AVFoundation CoreMedia AudioToolbox MediaToolbox CoreML Accelerate MediaPlayer
BeatFade_CFLAGS = -fobjc-arc -I. $(addprefix -I,$(BF_DIRS))
BeatFade_LDFLAGS = -lm

include $(THEOS_MAKE_PATH)/tweak.mk
SUBPROJECTS += BeatFadePrefs
include $(THEOS_MAKE_PATH)/aggregate.mk
