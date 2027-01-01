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
    CGFloat activationHeight;          // 底部触发区高度（pt），默认 16
    CGFloat keyboardActivationHeight;  // 键盘弹出时的触发区高度（pt），默认 10
    CGFloat homeDistance;              // 上滑触发“回主屏”的距离（pt），默认 40
    CGFloat holdDelay;                 // 上滑后停顿多久呼出多任务（秒），默认 0.40
    CGFloat holdMinProgress;           // 至少上滑多少 pt 才允许停顿触发多任务，默认 9
    CGFloat holdTolerance;             // 停顿判定允许的抖动范围（pt），默认 4
    CGFloat switchDistance;            // 底部横向滑动切换应用的距离（pt），默认 55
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

/// Darwin 通知回调（com.zhf.fsgesture.prefsChanged）
void FSPrefsChangedCallback(CFNotificationCenterRef center,
                            void *observer,
                            CFStringRef name,
                            const void *object,
                            CFDictionaryRef userInfo);

/// 当前界面方向（SpringBoard 私有 API，失败时退回 UIApplication.statusBarOrientation）
UIInterfaceOrientation FSCurrentInterfaceOrientation(void);

#ifdef __cplusplus
}
#endif

/// 全局控制器：负责悬浮窗、指示条以及三个手势动作
@interface FSGestureController : NSObject {
    UIWindow                *_window;
    UIView                  *_overlayView;
    UIView                  *_indicatorView;
    UIInterfaceOrientation   _layoutOrientation;
    BOOL                     _installed;
    NSMutableArray          *_forwardStack;   // “向右滑回去”的前进栈
    NSTimer                 *_doubleClickTimer;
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

/// 手势动作
- (void)handleHomeGesture;                    // 上滑：回主屏
- (void)handleSwitcherGesture;                // 上滑停顿：多任务栏
- (void)handleAppSwitchGesture:(BOOL)towardsPrevious; // 底部横滑：切到上一个应用

@end

#endif /* FSGESTURE_H */
