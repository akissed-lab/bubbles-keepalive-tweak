ARCHS = arm64
TARGET = iphone:clang:latest:15.0
INSTALL_TARGET_PROCESSES = Telegram
include $(THEOS)/makefiles/common.mk
TWEAK_NAME = BubblesKeepAlive
BubblesKeepAlive_FILES = Tweak.x
BubblesKeepAlive_CFLAGS = -fobjc-arc
BubblesKeepAlive_FRAMEWORKS = UIKit AVFoundation UserNotifications Vision
include $(THEOS_MAKE_PATH)/tweak.mk
