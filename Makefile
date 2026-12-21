TARGET := iphone:clang:latest:15.0
ARCHS = arm64 arm64e
INSTALL_TARGET_PROCESSES = BeReal

TWEAK_NAME = BeRealGU
$(TWEAK_NAME)_FILES = Tweak.x
$(TWEAK_NAME)_CFLAGS = -fobjc-arc -Wno-deprecated-declarations -Wno-unused-function
$(TWEAK_NAME)_FRAMEWORKS = Foundation UIKit CoreGraphics QuartzCore AVFoundation CoreMedia CoreVideo CoreImage Photos PhotosUI UniformTypeIdentifiers ImageIO

# Logos の internal ジェネレータを使用。
# CydiaSubstrate / ElleKit へのリンク依存が無くなり、LiveContainer の
# TweakLoader でも直接注入した IPA でも同じ dylib が動く。
$(TWEAK_NAME)_LOGOS_DEFAULT_GENERATOR = internal

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk
