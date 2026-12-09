include ../AxsStealthCamBuild.mk
include $(THEOS)/makefiles/common.mk

BUNDLE_NAME = AxsStealthCamPrefs
AxsStealthCamPrefs_FILES = $(wildcard *.m)
AxsStealthCamPrefs_CFLAGS = -fobjc-arc -I../Sources
AxsStealthCamPrefs_FRAMEWORKS = UIKit Foundation CoreFoundation
AxsStealthCamPrefs_PRIVATE_FRAMEWORKS = Preferences
AxsStealthCamPrefs_INSTALL_PATH = /Library/PreferenceBundles

include $(THEOS_MAKE_PATH)/bundle.mk
