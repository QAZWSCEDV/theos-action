ARCHS = armv7

# 云端 Vusys/legacy-ios-actions 环境专用：L1ghtmann armv7 工具链（clang 11）
# + iPhoneOS6.1.sdk，部署目标 6.0 —— 已在 iOS 6.1.3 (iPhone 4s) 真机验证的组合。
TARGET = iphone:clang:6.1:6.0

TWEAK_NAME = FSGesture
FSGesture_FILES = Tweak.xm FSGesture.m
FSGesture_FRAMEWORKS = UIKit CoreGraphics Foundation CoreFoundation QuartzCore AudioToolbox
# 全部使用手动引用计数（MRR），避免旧工具链 / 旧 runtime 下 ARC 的坑
FSGesture_CFLAGS = -fno-objc-arc

# iOS 6 打包硬门禁（社区真机验证过的组合）：
#  - ldid SHA-1 adhoc 签名：防 iOS 6 内核直接 Killed: 9
#  - deb 用 gzip 压缩：iOS 6 的 Cydia dpkg 只认 gzip，xz 包装不上
TARGET_CODESIGN_FLAGS = -Hsha1 -S
THEOS_PLATFORM_DEB_COMPRESSION_TYPE = gzip
_THEOS_PLATFORM_DPKG_DEB_COMPRESSION = gzip

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard"
