ARCHS = arm64
TARGET = iphone:clang:latest:15.0

include $(THEOS)/makefiles/common.mk

# Built as a plain dynamic library instead of a tweak: the dylib is embedded
# into a sideloaded IPA, where CydiaSubstrate is not available. Hooks are done
# with the Objective-C runtime directly (see Tweak.m).
LIBRARY_NAME = BubblesKeepAlive
BubblesKeepAlive_FILES = Tweak.m
BubblesKeepAlive_CFLAGS = -fobjc-arc
BubblesKeepAlive_FRAMEWORKS = UIKit AVFoundation
BubblesKeepAlive_LDFLAGS = -Wl,-install_name,@executable_path/BubblesKeepAlive.dylib

include $(THEOS_MAKE_PATH)/library.mk
