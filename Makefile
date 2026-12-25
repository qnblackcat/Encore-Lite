# The package for roothide and rootless, built by Theos. What it does not compile here comes from tweak/theos.py.
TARGET := iphone:clang:16.5:16.0
ARCHS = arm64

include $(THEOS)/makefiles/common.mk

SCHEME := $(or $(THEOS_PACKAGE_SCHEME),roothide)
JAILBREAK := $(if $(filter rootless,$(SCHEME)),1,2)

# Programs for apps are arm64 on every chip, as the apps are.
TOOL_NAME = encore-patch decrypt

encore-patch_FILES = $(addprefix tweak/patcher/,metallib.cpp chained.cpp rewrite.cpp exports.cpp main.mm)
encore-patch_CFLAGS = -fobjc-arc -DENCORE_JAILBREAK=$(JAILBREAK) -Wno-missing-field-initializers
encore-patch_CCFLAGS = -std=c++17
encore-patch_FRAMEWORKS = Foundation
encore-patch_CODESIGN_FLAGS = -Stweak/patcher/entitlements.plist

decrypt_FILES = $(wildcard third_party/ipadecrypt-helper/*.c)
decrypt_CFLAGS = -Wno-deprecated-declarations -Wno-unused-function
decrypt_LIBRARIES = z
decrypt_CODESIGN_FLAGS = -Sthird_party/ipadecrypt-helper/entitlements.plist
decrypt_INSTALL_PATH = /usr/libexec/encore-lite

include $(THEOS_MAKE_PATH)/tool.mk

# In iOS's own programs, which are arm64e on A12 and newer.
TWEAK_NAME = EncoreInstaller EncoreLaunch EncoreStore

EncoreStore_FILES = tweak/store/EncoreStore.m
EncoreStore_ARCHS = arm64 arm64e
EncoreStore_CFLAGS = -fobjc-arc
EncoreStore_FRAMEWORKS = UIKit QuartzCore

EncoreInstaller_FILES = tweak/installer/EncoreInstaller.m
EncoreInstaller_ARCHS = arm64 arm64e
EncoreInstaller_CFLAGS = -fobjc-arc

EncoreLaunch_FILES = tweak/launch/EncoreLaunch.m
EncoreLaunch_ARCHS = arm64 arm64e
EncoreLaunch_CFLAGS = -fobjc-arc

include $(THEOS_MAKE_PATH)/tweak.mk

# The app on the home screen.
APPLICATION_NAME = EncoreLite

EncoreLite_FILES = $(addprefix tweak/app/,EncoreLite.m DecryptDay.m Install.m)
EncoreLite_CFLAGS = -fobjc-arc
EncoreLite_FRAMEWORKS = UIKit Foundation CoreGraphics UserNotifications WebKit
EncoreLite_LIBRARIES = z
EncoreLite_RESOURCE_FILES = tweak/app/Info.plist $(wildcard tweak/app/icons/*@*.png)
EncoreLite_CODESIGN_FLAGS = -Stweak/app/entitlements.plist

include $(THEOS_MAKE_PATH)/application.mk

before-all::
	$(ECHO_NOTHING)python3 -B tweak/theos.py $(SCHEME)$(ECHO_END)
