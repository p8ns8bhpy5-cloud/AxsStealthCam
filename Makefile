DEBUG = 0
FINALPACKAGE = 1

ARCHS = arm64 arm64e

# Share the SDK and deployment targets with the PreferenceBundle / CC modules.
include AxsStealthCamBuild.mk
include $(THEOS)/makefiles/common.mk

TWEAK_NAME = AxsStealthCam
AxsStealthCam_FILES = $(wildcard Hooks/*.xm Sources/*.m)
AxsStealthCam_CFLAGS = -fobjc-arc -I./Headers -I./Sources
AxsStealthCam_FRAMEWORKS = UIKit Foundation CoreFoundation AVFoundation AVFAudio AudioToolbox CoreMedia CoreGraphics QuartzCore Photos CoreLocation

# NathanLR + ElleKit 环境的进程内只有 libellekit，没有 CydiaSubstrate.framework。
# 本插件全部使用运行时 method swizzling（不引用 MSHookMessageEx），因此不链接
# CydiaSubstrate；-undefined dynamic_lookup 让个别系统私有符号在运行时解析。
AxsStealthCam_LDFLAGS = -undefined dynamic_lookup

include $(THEOS_MAKE_PATH)/tweak.mk

SUBPROJECTS += AxsStealthCamPrefs AxsStealthCamCCVideo AxsStealthCamCCAudio AxsStealthCamCCPhoto
include $(THEOS_MAKE_PATH)/aggregate.mk
