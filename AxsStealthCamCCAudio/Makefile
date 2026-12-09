include ../AxsStealthCamBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsStealthCamCCAudio
AxsStealthCamCCAudio_FILES = AxsStealthCamCCAudio.m
AxsStealthCamCCAudio_CFLAGS = -fobjc-arc -I../Headers
AxsStealthCamCCAudio_FRAMEWORKS = UIKit Foundation CoreFoundation
# CCUIToggleModule 来自系统私有框架 ControlCenterUIKit，不链接其 tbd，运行时解析。
AxsStealthCamCCAudio_LDFLAGS = -undefined dynamic_lookup
AxsStealthCamCCAudio_INSTALL_PATH = /Library/ControlCenter/Bundles

include $(THEOS_MAKE_PATH)/bundle.mk
