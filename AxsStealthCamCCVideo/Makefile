include ../AxsStealthCamBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsStealthCamCCVideo
AxsStealthCamCCVideo_FILES = AxsStealthCamCCVideo.m
AxsStealthCamCCVideo_CFLAGS = -fobjc-arc -I../Headers
AxsStealthCamCCVideo_FRAMEWORKS = UIKit Foundation CoreFoundation
# CCUIToggleModule 来自系统私有框架 ControlCenterUIKit，不链接其 tbd，运行时解析。
AxsStealthCamCCVideo_LDFLAGS = -undefined dynamic_lookup
AxsStealthCamCCVideo_INSTALL_PATH = /Library/ControlCenter/Bundles

include $(THEOS_MAKE_PATH)/bundle.mk
