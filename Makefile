TARGET := iphone:clang:latest:14.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = OctopusIM

include $(THEOS)/makefiles/common.mk

TWEAK_NAME = HKRedPacket

HKRedPacket_FILES = Tweak.xm
HKRedPacket_CFLAGS = -fobjc-arc -Wno-unused-function
HKRedPacket_FRAMEWORKS = Foundation UIKit

include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 OctopusIM || true"
