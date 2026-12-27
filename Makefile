TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
THEOS_PACKAGE_SCHEME = rootless

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = GoodnotesSortControl

GoodnotesSortControl_FILES = Tweak.x Library.swift
GoodnotesSortControl_CFLAGS = -fobjc-arc
GoodnotesSortControl_FRAMEWORKS = UIKit

include $(THEOS_MAKE_PATH)/tweak.mk
