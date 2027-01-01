//
//  Tweak.xm
//  FSGesture - 为 iOS 6 (iPhone 4s) 模拟 iPhone X 式全面屏手势
//
//  处理层（Tweak.xm）只做两件事：
//    1. 找到合适的时机把悬浮窗装进 SpringBoard（SBUIController finishLaunching + 兜底定时器）
//    2. 界面方向变化时通知控制器更新小横条位置
//  真正的逻辑全部在 FSGesture.m 里。
//

#import "FSGesture.h"

%group FSHooks

%hook SBUIController

// Zephyr 同款锚点：SpringBoard 启动收尾时安装悬浮窗
- (void)finishLaunching {
    %orig;
    [[FSGestureController sharedInstance] installIfNeeded];
}

%end

%hook SpringBoard

// 界面方向变化（横竖屏切换）时重新摆放小横条
- (void)noteInterfaceOrientationChanged:(UIInterfaceOrientation)orientation {
    %orig;
    [[FSGestureController sharedInstance] interfaceOrientationChanged];
}

%end

%end

%ctor {
    %init(FSHooks);

    FSReloadPrefs();

    // 监听偏好设置变更：从 Cydia/SSH 里 post 一下通知即可热重载
    CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                    NULL,
                                    FSPrefsChangedCallback,
                                    CFSTR("com.zhf.fsgesture.prefsChanged"),
                                    NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);

    // 兜底：万一 finishLaunching 的 hook 没有触发（不同版本的 SpringBoard 内部调用顺序不同），
    // 1 秒后自己装一次。installIfNeeded 是幂等的。
    [NSTimer scheduledTimerWithTimeInterval:1.0
                                     target:[FSGestureController sharedInstance]
                                   selector:@selector(installTimerFired:)
                                   userInfo:nil
                                    repeats:NO];
}
