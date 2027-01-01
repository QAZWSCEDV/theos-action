//
//  FSGesture.m
//  FSGesture - 为 iOS 6 (iPhone 4s) 模拟 iPhone X 式全面屏手势
//
//  架构：
//    1. 在 SpringBoard 进程里放一个全屏透明 UIWindow（windowLevel 高于键盘窗口）。
//    2. FSWindow 重写 -hitTest:withEvent:，只有落在“物理 Home 键那一侧”的窄条内的触摸
//       才交给 FSOverlayView，其余触摸返回 nil，原样透传给 App / 系统。
//    3. FSOverlayView 用 touchesBegan/Moved/Ended 做手势状态机：
//         快速上滑 >= HomeDistance           -> 回主屏（GSEvent 模拟 Home 键）
//         上滑后停住 >= HoldDelay             -> 多任务栏（SBUIController 私有方法）
//         贴着底边横向滑 >= SwitchDistance    -> 上一个 / 下一个应用
//    4. 所有私有 API 都用 objc_getClass / dlsym 动态拿，拿不到就安全降级，不会一加载就崩。
//

#import "FSGesture.h"

#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <string.h>
#import <stddef.h>

#import <QuartzCore/QuartzCore.h>
#import <AudioToolbox/AudioToolbox.h>

#define FSLog(fmt, ...) NSLog(@"[FSGesture] " fmt, ##__VA_ARGS__)

#pragma mark - 偏好设置

FSPrefs gFSPrefs;

static NSString *const kFSPrefsPath = @"/var/mobile/Library/Preferences/com.zhf.fsgesture.plist";

static CGFloat FSPrefFloat(NSDictionary *dict, NSString *key, CGFloat def) {
    id value = [dict objectForKey:key];
    return [value isKindOfClass:[NSNumber class]] ? (CGFloat)[value doubleValue] : def;
}

static BOOL FSPrefBool(NSDictionary *dict, NSString *key, BOOL def) {
    id value = [dict objectForKey:key];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : def;
}

void FSReloadPrefs(void) {
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kFSPrefsPath];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        dict = nil;
    }

    FSPrefs p;
    memset(&p, 0, sizeof(p));

    p.enabled                  = FSPrefBool(dict, @"Enabled", YES);
    p.showIndicator            = FSPrefBool(dict, @"ShowIndicator", YES);
    p.vibrateOnSwitcher        = FSPrefBool(dict, @"VibrateOnSwitcher", YES);
    p.activationHeight         = FSPrefFloat(dict, @"ActivationHeight", 16.0f);
    p.keyboardActivationHeight = FSPrefFloat(dict, @"KeyboardActivationHeight", 10.0f);
    p.homeDistance             = FSPrefFloat(dict, @"HomeDistance", 40.0f);
    p.holdDelay                = FSPrefFloat(dict, @"HoldDelay", 0.40f);
    p.holdMinProgress          = FSPrefFloat(dict, @"HoldMinProgress", 9.0f);
    p.holdTolerance            = FSPrefFloat(dict, @"HoldTolerance", 4.0f);
    p.switchDistance           = FSPrefFloat(dict, @"SwitchDistance", 55.0f);

    // 防御：手滑写错的配置不能把屏幕底部整条变成死区
    if (p.activationHeight < 6.0f)   p.activationHeight = 6.0f;
    if (p.activationHeight > 80.0f)  p.activationHeight = 80.0f;
    if (p.keyboardActivationHeight < 4.0f) p.keyboardActivationHeight = 4.0f;
    if (p.keyboardActivationHeight > p.activationHeight) p.keyboardActivationHeight = p.activationHeight;
    if (p.homeDistance < 18.0f)     p.homeDistance = 18.0f;
    if (p.holdDelay < 0.15f)        p.holdDelay = 0.15f;
    if (p.holdDelay > 2.0f)         p.holdDelay = 2.0f;
    if (p.holdMinProgress < 1.0f)   p.holdMinProgress = 1.0f;
    if (p.holdTolerance < 1.0f)     p.holdTolerance = 1.0f;
    if (p.switchDistance < 25.0f)   p.switchDistance = 25.0f;

    gFSPrefs = p;
}

#pragma mark - 设备 / SpringBoard 状态查询

UIInterfaceOrientation FSCurrentInterfaceOrientation(void) {
    Class sbApp = objc_getClass("SBApp");
    SEL sel = sel_registerName("_frontMostAppOrientation");
    if (sbApp && [(id)sbApp respondsToSelector:sel]) {
        UIInterfaceOrientation o = ((UIInterfaceOrientation (*)(id, SEL))objc_msgSend)((id)sbApp, sel);
        if (o >= UIInterfaceOrientationPortrait && o <= UIInterfaceOrientationLandscapeRight) {
            return o;
        }
    }
    return [[UIApplication sharedApplication] statusBarOrientation];
}

static BOOL FSIsLocked(void) {
    Class away = objc_getClass("SBAwayController");
    SEL shared = sel_registerName("sharedAwayController");
    SEL locked = sel_registerName("isLocked");
    if (away && [(id)away respondsToSelector:shared]) {
        id ctrl = ((id (*)(id, SEL))objc_msgSend)((id)away, shared);
        if (ctrl && [ctrl respondsToSelector:locked]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(ctrl, locked);
        }
    }
    return NO;
}

static BOOL FSAssistantVisible(void) {
    Class cls = objc_getClass("SBAssistantController");
    if (!cls) return NO;

    SEL visible = sel_registerName("isAssistantVisible");
    if ([(id)cls respondsToSelector:visible]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)((id)cls, visible);
    }
    SEL shared = sel_registerName("sharedInstance");
    if ([(id)cls respondsToSelector:shared]) {
        id inst = ((id (*)(id, SEL))objc_msgSend)((id)cls, shared);
        if (inst && [inst respondsToSelector:visible]) {
            return ((BOOL (*)(id, SEL))objc_msgSend)(inst, visible);
        }
    }
    return NO;
}

static BOOL FSKeyboardIsOnScreen(void) {
    Class cls = objc_getClass("UIKeyboard");
    SEL sel = sel_registerName("isOnScreen");
    if (cls && [(id)cls respondsToSelector:sel]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)((id)cls, sel);
    }
    return NO;
}

static BOOL FSIsSwitcherShowing(void) {
    id uic = [objc_getClass("SBUIController") sharedInstance];
    SEL sel = sel_registerName("isSwitcherShowing");
    if (uic && [uic respondsToSelector:sel]) {
        return ((BOOL (*)(id, SEL))objc_msgSend)(uic, sel);
    }
    return NO;
}

#pragma mark - 几何：把“界面坐标系”映射到“物理固定坐标系”

// 悬浮 Window 不随界面旋转，坐标系永远是竖屏的 (320 x 480)。
// up    = 界面坐标系里“向上”的单位向量（物理固定坐标）
// right = 界面坐标系里“向右”的单位向量（物理固定坐标）
typedef struct {
    UIInterfaceOrientation orientation;
    CGPoint up;
    CGPoint right;
} FSGeo;

static FSGeo FSGeoForOrientation(UIInterfaceOrientation o) {
    FSGeo g;
    g.orientation = o;
    switch (o) {
        case UIInterfaceOrientationPortraitUpsideDown:
            // 界面旋转 180°：Home 键在物理顶部
            g.up    = CGPointMake(0.0f, 1.0f);
            g.right = CGPointMake(-1.0f, 0.0f);
            break;
        case UIInterfaceOrientationLandscapeLeft:
            // 界面逆时针转 90°：Home 键在物理右侧
            g.up    = CGPointMake(-1.0f, 0.0f);
            g.right = CGPointMake(0.0f, -1.0f);
            break;
        case UIInterfaceOrientationLandscapeRight:
            // 界面顺时针转 90°：Home 键在物理左侧
            g.up    = CGPointMake(1.0f, 0.0f);
            g.right = CGPointMake(0.0f, 1.0f);
            break;
        default: // UIInterfaceOrientationPortrait
            g.up    = CGPointMake(0.0f, -1.0f);
            g.right = CGPointMake(1.0f, 0.0f);
            break;
    }
    return g;
}

/// 物理 Home 键那一侧的触发区（固定竖屏坐标）
static CGRect FSActivationRect(CGSize screen, UIInterfaceOrientation o, CGFloat h) {
    switch (o) {
        case UIInterfaceOrientationPortraitUpsideDown:
            return CGRectMake(0.0f, 0.0f, screen.width, h);
        case UIInterfaceOrientationLandscapeLeft:   // Home 在物理右侧
            return CGRectMake(screen.width - h, 0.0f, h, screen.height);
        case UIInterfaceOrientationLandscapeRight:  // Home 在物理左侧
            return CGRectMake(0.0f, 0.0f, h, screen.height);
        default:                                    // 竖屏：Home 在物理底部
            return CGRectMake(0.0f, screen.height - h, screen.width, h);
    }
}

/// 底部小横条（Home Indicator）的位置
static CGRect FSIndicatorFrame(CGSize screen, UIInterfaceOrientation o) {
    const CGFloat kLength = 116.0f;
    const CGFloat kThick  = 5.0f;
    const CGFloat kMargin = 6.0f;
    switch (o) {
        case UIInterfaceOrientationPortraitUpsideDown:
            return CGRectMake((screen.width - kLength) / 2.0f, kMargin, kLength, kThick);
        case UIInterfaceOrientationLandscapeLeft:
            return CGRectMake(screen.width - kMargin - kThick, (screen.height - kLength) / 2.0f, kThick, kLength);
        case UIInterfaceOrientationLandscapeRight:
            return CGRectMake(kMargin, (screen.height - kLength) / 2.0f, kThick, kLength);
        default:
            return CGRectMake((screen.width - kLength) / 2.0f, screen.height - kMargin - kThick, kLength, kThick);
    }
}

#pragma mark - GraphicsServices (GSEvent)：模拟 Home 键

// 与 iOS 6 (armv7) 上真实 GSEventRecord 布局一致（4 字节对齐，timestamp 在 0x1C）。
#pragma pack(push, 4)
typedef struct FSGSEventRecord {
    uint32_t type;
    uint32_t subtype;
    CGPoint  location;
    CGPoint  windowLocation;
    int32_t  windowContextId;
    uint64_t timestamp;
    void    *window;
    uint32_t flags;
    uint32_t senderPID;
    CFIndex  infoSize;
} FSGSEventRecord;
#pragma pack(pop)

// 编译期校验布局：armv7 上必须是 52 字节，timestamp 落在 0x1C
typedef char FSGSEventTimestampOffsetCheck[(offsetof(FSGSEventRecord, timestamp) == 28) ? 1 : -1];
typedef char FSGSEventRecordSizeCheck[(sizeof(FSGSEventRecord) == 52) ? 1 : -1];

enum {
    kFSGSEventMenuButtonDown = 1000,
    kFSGSEventMenuButtonUp   = 1001
};

typedef void (*FSGSSendSystemEventFn)(const FSGSEventRecord *record);
typedef uint64_t (*FSGSCurrentEventTimestampFn)(void);

static FSGSSendSystemEventFn        FSGSSendSystemEventPtr        = NULL;
static FSGSCurrentEventTimestampFn  FSGSCurrentEventTimestampPtr  = NULL;
static BOOL                         FSGraphicsServicesTried       = NO;

static void FSLoadGraphicsServicesIfNeeded(void) {
    if (FSGraphicsServicesTried) return;
    FSGraphicsServicesTried = YES;

    void *handle = dlopen("/System/Library/PrivateFrameworks/GraphicsServices.framework/GraphicsServices", RTLD_LAZY);
    if (!handle) {
        FSLog(@"dlopen GraphicsServices failed: %s", dlerror());
        return;
    }
    FSGSSendSystemEventPtr       = (FSGSSendSystemEventFn)dlsym(handle, "GSSendSystemEvent");
    FSGSCurrentEventTimestampPtr = (FSGSCurrentEventTimestampFn)dlsym(handle, "GSCurrentEventTimestamp");
}

static uint64_t FSEventTimestamp(void) {
    if (FSGSCurrentEventTimestampPtr) {
        return FSGSCurrentEventTimestampPtr();
    }
    return mach_absolute_time();
}

static void FSSendMenuButtonEvent(uint32_t type) {
    if (!FSGSSendSystemEventPtr) return;
    FSGSEventRecord record;
    memset(&record, 0, sizeof(record));
    record.type = type;
    record.timestamp = FSEventTimestamp();
    FSGSSendSystemEventPtr(&record);
}

static void FSSimulateHomeButton(void) {
    FSLoadGraphicsServicesIfNeeded();

    if (FSGSSendSystemEventPtr) {
        FSSendMenuButtonEvent(kFSGSEventMenuButtonDown);
        FSSendMenuButtonEvent(kFSGSEventMenuButtonUp);
        return;
    }

    // 兜底：老办法，仅部分系统版本有效
    id uic = [objc_getClass("SBUIController") sharedInstance];
    SEL sel = sel_registerName("clickedMenuButton");
    if (uic && [uic respondsToSelector:sel]) {
        ((void (*)(id, SEL))objc_msgSend)(uic, sel);
    }
}

/// 返回 YES 表示已经用私有方法打开了多任务栏；返回 NO 时调用方走双击 Home 兜底
static BOOL FSOpenAppSwitcherDirectly(void) {
    FSLoadGraphicsServicesIfNeeded();

    id uic = [objc_getClass("SBUIController") sharedInstance];
    if (!uic) return NO;
    if (FSIsSwitcherShowing()) return YES;

    SEL selDuration = sel_registerName("_activateSwitcher:");
    if ([uic respondsToSelector:selDuration]) {
        ((void (*)(id, SEL, double))objc_msgSend)(uic, selDuration, 0.35);
        return YES;
    }

    SEL selWithDuration = sel_registerName("_activateSwitcherWithDuration:");
    if ([uic respondsToSelector:selWithDuration]) {
        ((void (*)(id, SEL, double))objc_msgSend)(uic, selWithDuration, 0.35);
        return YES;
    }

    return NO;
}

#pragma mark - 应用切换（SpringBoardServices）

typedef int (*FSSBSLaunchApplicationWithIdentifierFn)(CFStringRef displayIdentifier, Boolean suspended);
static FSSBSLaunchApplicationWithIdentifierFn FSLaunchAppFn = NULL;
static BOOL FSLaunchAppTried = NO;

static BOOL FSLaunchApp(NSString *identifier) {
    if (![identifier isKindOfClass:[NSString class]] || [identifier length] == 0) return NO;

    if (!FSLaunchAppTried) {
        FSLaunchAppTried = YES;
        void *handle = dlopen("/System/Library/PrivateFrameworks/SpringBoardServices.framework/SpringBoardServices", RTLD_LAZY);
        if (handle) {
            FSLaunchAppFn = (FSSBSLaunchApplicationWithIdentifierFn)dlsym(handle, "SBSLaunchApplicationWithIdentifier");
        }
        if (!FSLaunchAppFn) {
            FSLog(@"SBSLaunchApplicationWithIdentifier unavailable");
        }
    }
    if (!FSLaunchAppFn) return NO;

    int ret = FSLaunchAppFn((CFStringRef)identifier, false);
    return ret == 0;
}

static NSString *FSTopAppIdentifier(void) {
    Class sbApp = objc_getClass("SBApp");
    SEL sel = sel_registerName("_accessibilityFrontMostApplication");
    SEL disp = sel_registerName("displayIdentifier");

    if (sbApp && [(id)sbApp respondsToSelector:sel]) {
        id app = ((id (*)(id, SEL))objc_msgSend)((id)sbApp, sel);
        if (app && [app respondsToSelector:disp]) {
            id ident = ((id (*)(id, SEL))objc_msgSend)(app, disp);
            if ([ident isKindOfClass:[NSString class]]) {
                return ident;
            }
        }
    }
    return nil;
}

static NSArray *FSRecentAppIdentifiers(void) {
    Class modelClass = objc_getClass("SBAppSwitcherModel");
    SEL shared = sel_registerName("sharedInstance");
    SEL idsSel = sel_registerName("identifiers");

    if (!modelClass || ![(id)modelClass respondsToSelector:shared]) return nil;

    id model = ((id (*)(id, SEL))objc_msgSend)((id)modelClass, shared);
    if (!model || ![model respondsToSelector:idsSel]) return nil;

    id ids = ((id (*)(id, SEL))objc_msgSend)(model, idsSel);
    if (![ids isKindOfClass:[NSArray class]]) return nil;

    NSMutableArray *result = [NSMutableArray array];
    for (id ident in (NSArray *)ids) {
        if ([ident isKindOfClass:[NSString class]] &&
            ![ident isEqualToString:@"com.apple.springboard"]) {
            [result addObject:ident];
        }
    }
    return result;
}

#pragma mark - 手势视图

@interface FSOverlayView : UIView {
    BOOL      _tracking;
    BOOL      _consumed;
    CGPoint   _startPoint;
    CGPoint   _holdAnchor;
    CGFloat   _progress;    // 沿“向上”方向移动了多少 pt（离开底部边缘）
    CGFloat   _lateral;     // 沿“向右”方向移动了多少 pt
    NSTimer  *_holdTimer;
}
@end

@implementation FSOverlayView

- (void)dealloc {
    [_holdTimer invalidate];
    [_holdTimer release];
    [super dealloc];
}

- (void)fs_cancelHoldTimer {
    [_holdTimer invalidate];
    [_holdTimer release];
    _holdTimer = nil;
}

- (void)fs_scheduleHoldTimer {
    [self fs_cancelHoldTimer];
    if (!_tracking || _consumed) return;

    NSTimer *timer = [[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:gFSPrefs.holdDelay]
                                              interval:0.0
                                                target:self
                                              selector:@selector(fs_holdTimerFired:)
                                              userInfo:nil
                                               repeats:NO];
    _holdTimer = timer;
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

- (void)fs_reset {
    [self fs_cancelHoldTimer];
    _tracking = NO;
    _consumed = NO;
    _progress = 0.0f;
    _lateral  = 0.0f;
}

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];

    // 每次手势开始顺带刷新一次配置，改完 plist 不用重启
    FSReloadPrefs();

    if ([touches count] != 1 || [[event allTouches] count] > 1) {
        [self fs_reset];
        return;
    }

    UITouch *touch = [touches anyObject];
    [self fs_reset];

    _tracking    = YES;
    _startPoint  = [touch locationInView:nil];
    _holdAnchor  = _startPoint;
    _progress    = 0.0f;
    _lateral     = 0.0f;
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesMoved:touches withEvent:event];
    if (!_tracking || _consumed) return;

    if ([touches count] != 1) {
        [self fs_reset];
        return;
    }

    UITouch *touch = [touches anyObject];
    CGPoint p = [touch locationInView:nil];

    FSGeo geo = FSGeoForOrientation(FSCurrentInterfaceOrientation());
    CGFloat dx = p.x - _startPoint.x;
    CGFloat dy = p.y - _startPoint.y;

    _progress = dx * geo.up.x + dy * geo.up.y;
    _lateral  = dx * geo.right.x + dy * geo.right.y;

    // 手指停住后再计时：一旦离开锚点超过容差，就重新计时
    if (fabs(p.x - _holdAnchor.x) > gFSPrefs.holdTolerance ||
        fabs(p.y - _holdAnchor.y) > gFSPrefs.holdTolerance) {
        _holdAnchor = p;
        [self fs_scheduleHoldTimer];
    }
}

- (void)fs_holdTimerFired:(NSTimer *)timer {
    if (timer != _holdTimer) return;
    [_holdTimer release];
    _holdTimer = nil;

    if (!_tracking || _consumed) return;
    if (_progress < gFSPrefs.holdMinProgress) return;

    // 正在横向滑（切应用）时停住，不应该误触发多任务
    if (fabs(_lateral) > fabs(_progress) * 1.4f + 6.0f) return;

    _consumed = YES;
    [[FSGestureController sharedInstance] handleSwitcherGesture];
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    if (!_tracking) return;

    BOOL    wasConsumed = _consumed;
    CGFloat progress    = _progress;
    CGFloat lateral     = _lateral;
    [self fs_reset];

    // 停顿触发过多任务了，抬手不再做别的
    if (wasConsumed) return;

    CGFloat absLateral = fabs(lateral);
    BOOL horizontal = (absLateral >= gFSPrefs.switchDistance) &&
                      (absLateral >= fabs(progress) * 1.4f + 6.0f);

    if (horizontal) {
        // 手指向右滑 -> 上一个应用；向左滑 -> 下一个应用
        [[FSGestureController sharedInstance] handleAppSwitchGesture:(lateral > 0.0f)];
    } else if (progress >= gFSPrefs.homeDistance) {
        [[FSGestureController sharedInstance] handleHomeGesture];
    }
    // 其余情况：滑动距离不够或者又滑回去了，视为取消
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    [self fs_reset];
}

@end

#pragma mark - 悬浮 Window

@interface FSWindow : UIWindow
@end

@implementation FSWindow

- (UIView *)hitTest:(CGPoint)point withEvent:(UIEvent *)event {
    FSGestureController *controller = [FSGestureController sharedInstance];
    if (![controller shouldInterceptPoint:point inWindow:self]) {
        return nil; // 透传给下面的 SpringBoard 窗口 / App
    }
    return [super hitTest:point withEvent:event];
}

@end

#pragma mark - 控制器

@interface FSGestureController (Private)
- (void)updateIndicatorForOrientation:(UIInterfaceOrientation)orientation;
@end

@implementation FSGestureController

+ (FSGestureController *)sharedInstance {
    static FSGestureController *instance = nil;
    if (instance == nil) {
        instance = [[FSGestureController alloc] init];
    }
    return instance;
}

- (id)init {
    if ((self = [super init])) {
        _forwardStack = [[NSMutableArray alloc] init];
        _layoutOrientation = (UIInterfaceOrientation)-1;
    }
    return self;
}

#pragma mark 安装

- (void)installIfNeeded {
    if (_installed) return;
    if (![NSThread isMainThread]) {
        [self performSelectorOnMainThread:@selector(installIfNeeded) withObject:nil waitUntilDone:NO];
        return;
    }

    _installed = YES;
    FSReloadPrefs();

    CGRect screenRect = [[UIScreen mainScreen] bounds];

    // 悬浮窗口：层级高于键盘窗口(10000000)，保证键盘弹出时底部手势依然可用
    _window = [[FSWindow alloc] initWithFrame:screenRect];
    _window.windowLevel = 10000001.0f;
    _window.backgroundColor = [UIColor clearColor];
    _window.opaque = NO;
    _window.userInteractionEnabled = YES;

    // 手势层：铺满整屏，但只有 FSWindow 的 hitTest 放行的那一条才会收到触摸
    FSOverlayView *overlay = [[FSOverlayView alloc] initWithFrame:_window.bounds];
    overlay.backgroundColor = [UIColor clearColor];
    overlay.opaque = NO;
    overlay.userInteractionEnabled = YES;
    overlay.multipleTouchEnabled = YES; // 需要能看到第二根手指以便取消手势
    overlay.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    [_window addSubview:overlay];
    _overlayView = overlay;

    // 底部小横条（仅装饰，不响应触摸）
    _indicatorView = [[UIView alloc] initWithFrame:CGRectZero];
    _indicatorView.userInteractionEnabled = NO;
    _indicatorView.backgroundColor = [UIColor colorWithWhite:0.42f alpha:0.72f];
    _indicatorView.layer.cornerRadius = 2.5f;
    _indicatorView.layer.borderWidth = 0.5f;
    _indicatorView.layer.borderColor = [[UIColor colorWithWhite:0.0f alpha:0.30f] CGColor];
    [_window addSubview:_indicatorView];

    _layoutOrientation = (UIInterfaceOrientation)-1;
    [self updateIndicatorForOrientation:FSCurrentInterfaceOrientation()];

    _window.hidden = NO;

    FSLog(@"installed (enabled=%d, activationHeight=%.1f)", gFSPrefs.enabled, gFSPrefs.activationHeight);
}

- (void)installTimerFired:(NSTimer *)timer {
    [self installIfNeeded];
}

- (void)updateIndicatorForOrientation:(UIInterfaceOrientation)orientation {
    if (_indicatorView == nil) return;

    CGSize screen = [[UIScreen mainScreen] bounds].size;
    if (orientation != _layoutOrientation) {
        _layoutOrientation = orientation;
        _indicatorView.frame = FSIndicatorFrame(screen, orientation);
    }
    _indicatorView.hidden = !(gFSPrefs.enabled && gFSPrefs.showIndicator);
}

#pragma mark 状态变化

- (void)interfaceOrientationChanged {
    if (![NSThread isMainThread]) {
        [self performSelectorOnMainThread:@selector(interfaceOrientationChanged) withObject:nil waitUntilDone:NO];
        return;
    }
    FSReloadPrefs();
    [self updateIndicatorForOrientation:FSCurrentInterfaceOrientation()];
}

- (void)preferencesChanged {
    if (![NSThread isMainThread]) {
        [self performSelectorOnMainThread:@selector(preferencesChanged) withObject:nil waitUntilDone:NO];
        return;
    }
    FSReloadPrefs();
    [self updateIndicatorForOrientation:FSCurrentInterfaceOrientation()];
}

#pragma mark hitTest 判定

- (BOOL)shouldInterceptPoint:(CGPoint)point inWindow:(UIWindow *)window {
    UIInterfaceOrientation orientation = FSCurrentInterfaceOrientation();

    // 即使手势被禁用也顺便把横条方向对齐
    [self updateIndicatorForOrientation:orientation];

    if (!gFSPrefs.enabled) return NO;
    if (FSIsLocked()) return NO;
    if (FSAssistantVisible()) return NO;

    CGFloat height = FSKeyboardIsOnScreen() ? gFSPrefs.keyboardActivationHeight : gFSPrefs.activationHeight;
    CGRect rect = FSActivationRect(window.bounds.size, orientation, height);
    return CGRectContainsPoint(rect, point);
}

#pragma mark 手势动作

- (void)handleHomeGesture {
    if (!gFSPrefs.enabled) return;
    FSLog(@"home gesture");
    FSSimulateHomeButton();
}

- (void)handleSwitcherGesture {
    if (!gFSPrefs.enabled) return;
    if (FSIsLocked() || FSAssistantVisible()) return;

    FSLog(@"switcher gesture");
    if (gFSPrefs.vibrateOnSwitcher) {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
    }

    if (FSOpenAppSwitcherDirectly()) return;

    // 兜底：模拟快速双击 Home
    FSSimulateHomeButton();
    if (_doubleClickTimer) {
        [_doubleClickTimer invalidate];
        _doubleClickTimer = nil;
    }
    _doubleClickTimer = [NSTimer scheduledTimerWithTimeInterval:0.12
                                                         target:self
                                                       selector:@selector(fs_secondHomeClick:)
                                                       userInfo:nil
                                                        repeats:NO];
}

- (void)fs_secondHomeClick:(NSTimer *)timer {
    _doubleClickTimer = nil;
    FSSimulateHomeButton();
}

- (void)handleAppSwitchGesture:(BOOL)towardsPrevious {
    if (!gFSPrefs.enabled) return;
    if (FSIsLocked() || FSAssistantVisible()) return;

    // 在主屏幕（没有前台 App）时不做切换，避免从桌面莫名其妙跳进某个 App
    NSString *top = FSTopAppIdentifier();
    if (top == nil) return;

    NSString *target = nil;

    if (towardsPrevious) {
        NSArray *recents = FSRecentAppIdentifiers();
        for (NSString *ident in recents) {
            if (![ident isEqualToString:top]) {
                target = ident;
                break;
            }
        }
        if (target == nil) return;

        // 记录前进栈：下次向左滑可以回到当前这个 App
        if ([_forwardStack count] == 0 || ![[_forwardStack lastObject] isEqualToString:top]) {
            [_forwardStack addObject:top];
        }
    } else {
        if ([_forwardStack count] == 0) return;
        target = [[[_forwardStack lastObject] retain] autorelease];
        [_forwardStack removeLastObject];
    }

    FSLog(@"switch app %@ -> %@", top, target);

    if (!FSLaunchApp(target)) {
        // 目标应用启动失败（可能已卸载）：把刚压进去的记录弹掉
        if (towardsPrevious &&
            [_forwardStack count] > 0 &&
            [[_forwardStack lastObject] isEqualToString:top]) {
            [_forwardStack removeLastObject];
        }
    }
}

@end

#pragma mark - Darwin 通知

void FSPrefsChangedCallback(CFNotificationCenterRef center,
                            void *observer,
                            CFStringRef name,
                            const void *object,
                            CFDictionaryRef userInfo) {
    [[FSGestureController sharedInstance] preferencesChanged];
}
