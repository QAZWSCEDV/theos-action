ARCHS = armv7

# 云端/本地通用组合：L1ghtmann armv7 工具链（clang 11）+ iPhoneOS10.3.sdk
# （theos/sdks 里最后一个支持 armv7 的 SDK），部署目标 6.0，
# 产物直接装到 iOS 6.1.3 的 iPhone 4s。本地若换成 iPhoneOS6.1.sdk，
# 把中间的 10.3 改回 6.1 即可。
TARGET = iphone:clang:10.3:6.0

TWEAK_NAME = FSGesture
FSGesture_FILES = Tweak.xm FSGesture.m
FSGesture_FRAMEWORKS = UIKit Foundation CoreFoundation QuartzCore AudioToolbox
# 全部使用手动引用计数（MRR），避免旧工具链 / 旧 runtime 下 ARC 的坑
FSGesture_CFLAGS = -fno-objc-arc

# iOS 6 打包硬门禁（社区真机验证过的组合）：
#  - ldid SHA-1 adhoc 签名：防 iOS 6 内核直接 Killed: 9
#  - deb 用 gzip 压缩：iOS 6 的 Cydia dpkg 只认 gzip，xz 包装不上
TARGET_CODESIGN_FLAGS = -Hsha1 -S
THEOS_PLATFORM_DEB_COMPRESSION_TYPE = gzip

include $(THEOS)/makefiles/common.mk
include $(THEOS_MAKE_PATH)/tweak.mk

after-install::
	install.exec "killall -9 SpringBoard"
