//
//  FSGesture.h
//  FSGesture - 为 iOS 6 (iPhone 4s) 模拟 iPhone X 式全面屏手势
//
//  对外暴露的只有：偏好设置结构体、控制器单例。
//  所有私有 API 调用都集中在 FSGesture.m 里，便于维护和排查。
//

#ifndef FSGESTURE_H
#define FSGESTURE_H

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>

/// 偏好设置（来自 /var/mobile/Library/Preferences/com.zhf.fsgesture.plist）
typedef struct {
    BOOL    enabled;                   // 总开关
    BOOL    showIndicator;             // 是否显示底部小横条
    BOOL    vibrateOnSwitcher;         // 呼出多任务时震动一下
    BOOL    showScreenshots;           // 卡片后台是否加载应用截图，默认 YES
    CGFloat activationHeight;          // 底部触发区高度（pt），默认 20
    CGFloat keyboardActivationHeight;  // 键盘弹出时的触发区高度（pt），默认 10
    CGFloat homeDistance;              // 上滑触发“回主屏”的距离（pt），默认 24
    CGFloat holdDelay;                 // 上滑后停顿多久呼出卡片后台（秒），默认 0.25
    CGFloat holdMinProgress;           // 至少上滑多少 pt 才允许停顿触发多任务，默认 6
    CGFloat holdTolerance;             // 停顿判定允许的抖动范围（pt），默认 6
    CGFloat switchDistance;            // 底部横向滑动切换应用的距离（pt），默认 32
    CGFloat flickTime;                 // 甩动判定：手势最长持续时长（秒），默认 0.22
    CGFloat flickDistance;             // 甩动判定：最小位移（pt），默认 14
    CGFloat indicatorHideSeconds;      // 底部横条闲置多少秒后自动淡出；0 = 常驻显示，默认 5
} FSPrefs;

// Tweak.xm 会被 clang 当作 Objective-C++ 编译，而 FSGesture.m 是纯 C：
// 这里的 C 符号声明必须用 extern "C" 包住，否则 Tweak.xm 引用它们时
// 会按 C++ 规则把名字修饰成 _Z... 形式，链接阶段报 undefined symbol。
#ifdef __cplusplus
extern "C" {
#endif

extern FSPrefs gFSPrefs;

/// 重新读取偏好设置文件
void FSReloadPrefs(void);

/// 仅当偏好设置文件有变化（mtime 变了）时才重新读取；返回 YES 表示发生了重载。
/// SpringBoard 端每秒轮询它，这样在"设置"里改完选项无需重启/注销即可生效。
BOOL FSReloadPrefsIfChanged(void);

/// Darwin 通知回调（com.zhf.fsgesture.prefsChanged）
void FSPrefsChangedCallback(CFNotificationCenterRef center,
                            void *observer,
                            CFStringRef name,
                            const void *object,
                            CFDictionaryRef userInfo);

/// 当前界面方向（SpringBoard 私有 API，失败时退回 UIApplication.statusBarOrientation）
UIInterfaceOrientation FSCurrentInterfaceOrientation(void);

/// 是否运行在 SpringBoard 进程里（tweak 同时注入 App 进程，用这个分流）
BOOL FSIsSpringBoardProcess(void);

/// App 进程内手势识别（hook UIWindow sendEvent 调用）。
/// 返回 YES 表示触摸落在了底部手势区、已被手势状态机接管——调用方必须吞掉这次事件（不调原实现）。
BOOL FSAppHandleSendEvent(UIWindow *window, UIEvent *event);

/// SpringBoard 端：注册“App 进程转发来的手势动作”通知（home / switcher / prev / next）
void FSRegisterActionObservers(void);

#ifdef __cplusplus
}
#endif

/// 全局控制器：负责悬浮窗、指示条、手势动作与卡片式后台
@interface FSGestureController : NSObject {
    UIWindow                *_window;
    UIView                  *_overlayView;
    UIView                  *_indicatorView;
    UIInterfaceOrientation   _layoutOrientation;
    BOOL                     _installed;
    BOOL                     _indicatorShown;   // 横条“期望可见”状态（自动隐藏动画用）
    NSTimer                 *_indicatorHideTimer; // 横条自动隐藏计时器
    NSMutableArray          *_forwardStack;   // “向右滑回去”的前进栈
}

+ (FSGestureController *)sharedInstance;

/// 幂等安装：创建悬浮 Window、手势层、指示条
- (void)installIfNeeded;
- (void)installTimerFired:(NSTimer *)timer;

/// 屏幕方向变化 / 偏好变化（都会切回主线程）
- (void)interfaceOrientationChanged;
- (void)preferencesChanged;

/// 悬浮 Window 的 hitTest 会调用它：判断某个点是否落在底部触发区
- (BOOL)shouldInterceptPoint:(CGPoint)point inWindow:(UIWindow *)window;

/// 手势悬浮窗（卡片后台以子视图方式挂在它上面）
- (UIWindow *)gestureWindow;

/// 手势动作
- (void)handleHomeGesture;                    // 上滑 / 快速上甩：回主屏
- (void)handleSwitcherGesture;                // 上滑停顿：呼出/收起卡片式后台（绝不模拟 Home 键）
- (void)toggleCardSwitcher;                   // 切换卡片后台
- (void)handleAppSwitchGesture:(BOOL)towardsPrevious; // 底部横滑 / 快甩：切到上一个应用
- (void)handleAppSwitchGestureTowardsPrevious;        // 供 Darwin 通知回调使用
- (void)handleAppSwitchGestureTowardsNext;            // 供 Darwin 通知回调使用

/// 底部横条“召唤”：手指一碰手势区就把横条淡入请回来并重置自动隐藏计时。
/// 自动隐藏只是视觉收起，手势区域永远有效；横条被用户关掉（ShowIndicator=NO）时才不召唤。
- (void)peekIndicator;

@end

#endif /* FSGESTURE_H */
