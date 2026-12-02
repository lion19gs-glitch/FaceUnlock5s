export TARGET = iphone:clang:latest:12.0
export ARCHS = arm64
INSTALL_TARGET_PROCESSES = SpringBoard

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = FaceUnlock
FaceUnlock_FILES = Tweak.xm
FaceUnlock_FRAMEWORKS = UIKit AVFoundation CoreImage Vision CoreMedia CoreVideo Security AudioToolbox
FaceUnlock_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += faceunlockprefs
include $(THEOS_MAKE_PATH)/aggregate.mk
