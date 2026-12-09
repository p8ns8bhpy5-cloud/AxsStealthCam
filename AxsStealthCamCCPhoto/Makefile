include ../AxsStealthCamBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsStealthCamCCPhoto
AxsStealthCamCCPhoto_FILES = AxsStealthCamCCPhoto.m
AxsStealthCamCCPhoto_CFLAGS = -fobjc-arc -I../Headers
AxsStealthCamCCPhoto_FRAMEWORKS = UIKit Foundation CoreFoundation
# CCUIToggleModule 来自系统私有框架 ControlCenterUIKit，不链接其 tbd，运行时解析。
AxsStealthCamCCPhoto_LDFLAGS = -undefined dynamic_lookup
AxsStealthCamCCPhoto_INSTALL_PATH = /Library/ControlCenter/Bundles

include $(THEOS_MAKE_PATH)/bundle.mk
