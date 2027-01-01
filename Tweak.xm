//
//  Tweak.xm
//  FSGesture - 为 iOS 6 (iPhone 4s) 模拟 iPhone X 式全面屏手势
//
//  本 tweak 会同时注入两类进程（见 FSGesture.plist 的 Classes filter）：
//
//  1. SpringBoard：真正的动作执行端。
//     - FSWindow 悬浮窗 + 底部手势区（桌面/锁屏时收触摸）
//     - 卡片式多任务后台 UI
//     - 收 App 进程转发来的手势动作通知并执行
//
//  2. 第三方 App 等 UIKit 进程：手势识别哨兵。
//     - iOS 5+ 的触摸事件由 backboardd 直接派发给前台 App 进程，
//       SpringBoard 的悬浮窗在 App 里根本收不到触摸。
//     - 所以 hook UIWindow sendEvent，在底部手势区内自己识别手势，
//       识别成功就把触摸吞掉（不进 App），并经 Darwin 通知把动作
//       送回 SpringBoard 执行（回桌面 / 呼卡片 / 切应用）。
//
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

%group FSAppHooks

%hook UIWindow

// App 进程内的手势哨兵：命中底部手势区的触摸被吞掉并转成系统动作，
// 其余触摸原样放行（FSAppHandleSendEvent 返回 YES 时绝不调 %orig）。
- (void)sendEvent:(UIEvent *)event {
    if (FSAppHandleSendEvent(self, event)) return;
    %orig;
}

%end

%end

%ctor {
    FSReloadPrefs();

    if (FSIsSpringBoardProcess()) {
        %init(FSHooks);

        // 监听偏好设置变更：从 Cydia/SSH 里 post 一下通知即可热重载
        CFNotificationCenterAddObserver(CFNotificationCenterGetDarwinNotifyCenter(),
                                        NULL,
                                        FSPrefsChangedCallback,
                                        CFSTR("com.zhf.fsgesture.prefsChanged"),
                                        NULL,
                                        CFNotificationSuspensionBehaviorDeliverImmediately);

        // App 进程转发来的手势动作（home / switcher / prev / next）
        FSRegisterActionObservers();

        // 兜底：万一 finishLaunching 的 hook 没有触发（不同版本的 SpringBoard 内部调用顺序不同），
        // 1 秒后自己装一次。installIfNeeded 是幂等的。
        [NSTimer scheduledTimerWithTimeInterval:1.0
                                         target:[FSGestureController sharedInstance]
                                       selector:@selector(installTimerFired:)
                                       userInfo:nil
                                        repeats:NO];
    } else if (objc_getClass("UIApplication") != nil) {
        // 普通 App 进程：只装手势哨兵，不建窗口不打日志刷屏
        %init(FSAppHooks);
    }
}
