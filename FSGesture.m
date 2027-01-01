//
//  FSGesture.m
//  FSGesture - 为 iOS 6 (iPhone 4s) 模拟 iPhone X 式全面屏手势
//
//  架构：
//    1. 在 SpringBoard 进程里放一个全屏透明 UIWindow（windowLevel 高于键盘窗口）。
//    2. FSWindow 重写 -hitTest:withEvent:，只有落在“物理 Home 键那一侧”的窄条内的触摸
//       才交给 FSOverlayView，其余触摸返回 nil，原样透传给 App / 系统。
//    3. FSOverlayView 用 touchesBegan/Moved/Ended 做手势状态机：
//         快速上滑 / 上甩 >= 阈值              -> 回主屏（GSEvent 模拟 Home 键）
//         上滑后停住 >= HoldDelay              -> 卡片式多任务后台（自带 UI，带动画）
//         贴着底边横向滑 / 快甩 >= 阈值        -> 上一个 / 下一个应用
//    4. FSCardSwitcherView：iOS 7 风格卡片式后台——截图卡片横向翻页、
//         点卡片切应用、卡片上滑关闭应用、拖下/点背景退出，全程带动画。
//    5. 所有私有 API 都用 objc_getClass / dlsym 动态拿，拿不到就安全降级，不会一加载就崩。
//

#import "FSGesture.h"

#import <objc/runtime.h>
#import <objc/message.h>
#import <dlfcn.h>
#import <mach/mach_time.h>
#import <string.h>
#import <stddef.h>
#import <math.h>
#import <signal.h>
#import <sys/types.h>

#import <QuartzCore/QuartzCore.h>
#import <AudioToolbox/AudioToolbox.h>

#define FSLog(fmt, ...) NSLog(@"[FSGesture] " fmt, ##__VA_ARGS__)

#pragma mark - 偏好设置

FSPrefs gFSPrefs;

static NSString *const kFSPrefsPath = @"/var/mobile/Library/Preferences/com.zhf.fsgesture.plist";

static CFAbsoluteTime gFSLastPrefsMTime = -1.0;

static CFAbsoluteTime FSPrefsFileMTime(void) {
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfItemAtPath:kFSPrefsPath error:NULL];
    id d = [attrs objectForKey:NSFileModificationDate];
    return d ? (CFAbsoluteTime)[d timeIntervalSinceReferenceDate] : 0.0;
}

static CGFloat FSPrefFloat(NSDictionary *dict, NSString *key, CGFloat def) {
    id value = [dict objectForKey:key];
    return [value isKindOfClass:[NSNumber class]] ? (CGFloat)[value doubleValue] : def;
}

static BOOL FSPrefBool(NSDictionary *dict, NSString *key, BOOL def) {
    id value = [dict objectForKey:key];
    return [value isKindOfClass:[NSNumber class]] ? [value boolValue] : def;
}

void FSReloadPrefs(void) {
    gFSLastPrefsMTime = FSPrefsFileMTime();
    NSDictionary *dict = [NSDictionary dictionaryWithContentsOfFile:kFSPrefsPath];
    if (![dict isKindOfClass:[NSDictionary class]]) {
        dict = nil;
    }

    FSPrefs p;
    memset(&p, 0, sizeof(p));

    p.enabled                  = FSPrefBool(dict, @"Enabled", YES);
    p.showIndicator            = FSPrefBool(dict, @"ShowIndicator", YES);
    p.vibrateOnSwitcher        = FSPrefBool(dict, @"VibrateOnSwitcher", YES);
    p.showScreenshots          = FSPrefBool(dict, @"ShowScreenshots", YES);
    p.activationHeight         = FSPrefFloat(dict, @"ActivationHeight", 20.0f);
    p.keyboardActivationHeight = FSPrefFloat(dict, @"KeyboardActivationHeight", 10.0f);
    p.homeDistance             = FSPrefFloat(dict, @"HomeDistance", 24.0f);
    p.holdDelay                = FSPrefFloat(dict, @"HoldDelay", 0.25f);
    p.holdMinProgress          = FSPrefFloat(dict, @"HoldMinProgress", 6.0f);
    p.holdTolerance            = FSPrefFloat(dict, @"HoldTolerance", 6.0f);
    p.switchDistance           = FSPrefFloat(dict, @"SwitchDistance", 32.0f);
    p.flickTime                = FSPrefFloat(dict, @"FlickTime", 0.22f);
    p.flickDistance            = FSPrefFloat(dict, @"FlickDistance", 14.0f);
    p.indicatorHideSeconds     = FSPrefFloat(dict, @"IndicatorHideSeconds", 5.0f);

    // 防御：手滑写错的配置不能把屏幕底部整条变成死区
    if (p.activationHeight < 6.0f)   p.activationHeight = 6.0f;
    if (p.activationHeight > 80.0f)  p.activationHeight = 80.0f;
    if (p.keyboardActivationHeight < 4.0f) p.keyboardActivationHeight = 4.0f;
    if (p.keyboardActivationHeight > p.activationHeight) p.keyboardActivationHeight = p.activationHeight;
    if (p.homeDistance < 14.0f)     p.homeDistance = 14.0f;
    if (p.holdDelay < 0.12f)        p.holdDelay = 0.12f;
    if (p.holdDelay > 2.0f)         p.holdDelay = 2.0f;
    if (p.holdMinProgress < 1.0f)   p.holdMinProgress = 1.0f;
    if (p.holdTolerance < 1.0f)     p.holdTolerance = 1.0f;
    if (p.switchDistance < 18.0f)   p.switchDistance = 18.0f;
    if (p.flickTime < 0.08f)        p.flickTime = 0.08f;
    if (p.flickTime > 0.60f)        p.flickTime = 0.60f;
    if (p.flickDistance < 6.0f)     p.flickDistance = 6.0f;
    if (p.flickDistance > 60.0f)    p.flickDistance = 60.0f;
    if (p.indicatorHideSeconds < 0.0f)   p.indicatorHideSeconds = 0.0f;   // 0 = 常驻
    if (p.indicatorHideSeconds > 3600.0f) p.indicatorHideSeconds = 3600.0f;

    gFSPrefs = p;
}

BOOL FSReloadPrefsIfChanged(void) {
    CFAbsoluteTime m = FSPrefsFileMTime();
    if (m == gFSLastPrefsMTime) return NO;
    FSReloadPrefs();
    return YES;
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

    // 主路径：GSEvent 系统菜单键（SpringBoard 的事件循环处理，与前台是谁无关）
    if (FSGSSendSystemEventPtr) {
        FSSendMenuButtonEvent(kFSGSEventMenuButtonDown);
        FSSendMenuButtonEvent(kFSGSEventMenuButtonUp);
    }

    // 兜底：直接触发 SBUIController 的菜单键处理 —— 两条路径都试，
    // 重复按 Home 无害（最坏情况只是再次回到桌面/首页）。
    id uic = [objc_getClass("SBUIController") sharedInstance];
    SEL sel = sel_registerName("clickedMenuButton");
    if (uic && [uic respondsToSelector:sel]) {
        ((void (*)(id, SEL))objc_msgSend)(uic, sel);
    }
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
    FSLog(@"launch %@ -> ret=%d", identifier, ret);
    return ret == 0;
}

static NSString *FSTopAppIdentifier(void) {
    // iOS 6.1 私有头（SpringBoard.h）证实：- _accessibilityFrontMostApplication
    // 是 SpringBoard 类（UIApplication 子类）的实例方法，不是 SBApp 类方法。
    // 之前对 SBApp 调用永远返回 nil —— 导致横滑切应用直接 return、
    // App 内呼卡片不会先退桌面等一连串问题。
    id sb = [UIApplication sharedApplication];
    SEL sel  = sel_registerName("_accessibilityFrontMostApplication");
    SEL disp = sel_registerName("displayIdentifier");

    if (sb && [sb respondsToSelector:sel]) {
        id app = ((id (*)(id, SEL))objc_msgSend)(sb, sel);
        if (app && [app respondsToSelector:disp]) {
            id ident = ((id (*)(id, SEL))objc_msgSend)(app, disp);
            if ([ident isKindOfClass:[NSString class]]) {
                return ident;
            }
        }
    }
    return nil;
}

static id FSApplicationObjectForIdentifier(NSString *ident);

static NSArray *FSRecentAppIdentifiers(void) {
    // 1. SBAppSwitcherModel identifiers：最近使用顺序，最理想。
    //    注意：这个模型记录“最近打开过”，被 kill 清掉的应用也可能仍残留在列表里，
    //    必须用 SBApplication isRunning / pid 过滤，否则清掉的卡片还会复活。
    Class modelClass = objc_getClass("SBAppSwitcherModel");
    SEL shared = sel_registerName("sharedInstance");
    SEL idsSel = sel_registerName("identifiers");

    if (modelClass && [(id)modelClass respondsToSelector:shared]) {
        id model = ((id (*)(id, SEL))objc_msgSend)((id)modelClass, shared);
        if (model && [model respondsToSelector:idsSel]) {
            id ids = ((id (*)(id, SEL))objc_msgSend)(model, idsSel);
            if ([ids isKindOfClass:[NSArray class]]) {
                NSMutableArray *result = [NSMutableArray array];
                SEL runSel = sel_registerName("isRunning");
                SEL pidSel = sel_registerName("pid");
                for (id ident in (NSArray *)ids) {
                    if ([ident isKindOfClass:[NSString class]] &&
                        ![ident isEqualToString:@"com.apple.springboard"]) {
                        BOOL running = YES;
                        id app = FSApplicationObjectForIdentifier(ident);
                        if (app != nil) {
                            if ([app respondsToSelector:runSel]) {
                                running = ((BOOL (*)(id, SEL))objc_msgSend)(app, runSel);
                            } else if ([app respondsToSelector:pidSel]) {
                                running = (((pid_t (*)(id, SEL))objc_msgSend)(app, pidSel) > 0);
                            }
                        }
                        if (!running) {
                            FSLog(@"skip dead app in recents: %@", ident);
                            continue;
                        }
                        [result addObject:ident];
                    }
                }
                if ([result count] > 0) return result;
            }
        }
    }

    // 2. 兜底：SBApplicationController 里挑运行中的应用
    //    （顺序不保证最近使用，但保证有卡片可显示）
    Class ctlCls = objc_getClass("SBApplicationController");
    if (ctlCls && [(id)ctlCls respondsToSelector:shared]) {
        id ctl = ((id (*)(id, SEL))objc_msgSend)((id)ctlCls, shared);
        // iOS 6.1 SBApplicationController.h：列表方法叫 allApplications（没有 applications）
        SEL allSel = sel_registerName("allApplications");
        if (!ctl || ![ctl respondsToSelector:allSel]) {
            allSel = sel_registerName("applications");
        }
        if (ctl && [ctl respondsToSelector:allSel]) {
            NSArray *apps = ((id (*)(id, SEL))objc_msgSend)(ctl, allSel);
            if ([apps isKindOfClass:[NSArray class]]) {
                NSMutableArray *result = [NSMutableArray array];
                SEL runSel = sel_registerName("isRunning");
                SEL pidSel = sel_registerName("pid");
                SEL disp   = sel_registerName("displayIdentifier");
                for (id app in apps) {
                    BOOL running = NO;
                    if ([app respondsToSelector:runSel]) {
                        running = ((BOOL (*)(id, SEL))objc_msgSend)(app, runSel);
                    } else if ([app respondsToSelector:pidSel]) {
                        running = (((pid_t (*)(id, SEL))objc_msgSend)(app, pidSel) > 0);
                    }
                    if (!running) continue;
                    id ident = [app respondsToSelector:disp]
                                   ? ((id (*)(id, SEL))objc_msgSend)(app, disp)
                                   : nil;
                    if ([ident isKindOfClass:[NSString class]] &&
                        ![ident isEqualToString:@"com.apple.springboard"]) {
                        [result addObject:ident];
                    }
                }
                return result;
            }
        }
    }
    return nil;
}

#pragma mark - 应用信息（图标 / 名称 / 截图）与关闭应用

static id FSApplicationObjectForIdentifier(NSString *ident) {
    Class cls = objc_getClass("SBApplicationController");
    SEL shared = sel_registerName("sharedInstance");
    if (!cls || ![(id)cls respondsToSelector:shared]) return nil;

    id ctl = ((id (*)(id, SEL))objc_msgSend)((id)cls, shared);
    if (!ctl) return nil;

    SEL sel = sel_registerName("applicationWithDisplayIdentifier:");
    if (![ctl respondsToSelector:sel]) return nil;
    return ((id (*)(id, SEL, id))objc_msgSend)(ctl, sel, ident);
}

/// 从卡片激活应用。【借鉴开源 CardSwitcher】优先用 SpringBoard 自己的激活接口
/// （iOS 6.1 头已核实存在）：
///   - 当前在桌面（无前台 App）：SBUIController -activateApplicationAnimated:
///   - 当前有前台 App：        SBUIController -activateApplicationFromSwitcher:
/// 失败再退回 SBSLaunchApplicationWithIdentifier。
static BOOL FSActivateApp(NSString *ident) {
    if (![ident isKindOfClass:[NSString class]] || [ident length] == 0) return NO;

    @try {
        id app = FSApplicationObjectForIdentifier(ident);
        Class uicCls = objc_getClass("SBUIController");
        if (app != nil && uicCls) {
            SEL shared = sel_registerName("sharedInstance");
            if ([(id)uicCls respondsToSelector:shared]) {
                id uic = ((id (*)(id, SEL))objc_msgSend)((id)uicCls, shared);
                if (uic != nil) {
                    SEL sel = NULL;
                    if (FSTopAppIdentifier() != nil) {
                        SEL fromSwitcher = sel_registerName("activateApplicationFromSwitcher:");
                        if ([uic respondsToSelector:fromSwitcher]) sel = fromSwitcher;
                    } else {
                        SEL animated = sel_registerName("activateApplicationAnimated:");
                        if ([uic respondsToSelector:animated]) sel = animated;
                    }
                    if (sel != NULL) {
                        ((void (*)(id, SEL, id))objc_msgSend)(uic, sel, app);
                        FSLog(@"activate %@ via SBUIController", ident);
                        return YES;
                    }
                }
            }
        }
    } @catch (id exception) {
        FSLog(@"activate exception for %@", ident);
    }
    return FSLaunchApp(ident);
}

/// 从 iOS 4-6 标准图标缓存目录读图标（最可靠的兜底）
static UIImage *FSAppIconFromIconCache(NSString *ident) {
    NSString *dir = @"/var/mobile/Library/Caches/com.apple.IconsCache";
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray *suffixes = [NSArray arrayWithObjects:@"-icon@2x.png", @"-icon.png", @"", nil];
    for (NSString *suf in suffixes) {
        NSString *p = [dir stringByAppendingPathComponent:[ident stringByAppendingString:suf]];
        if (![fm fileExistsAtPath:p]) continue;
        UIImage *raw = [UIImage imageWithContentsOfFile:p];
        if (raw == nil || [raw size].width < 10.0f) continue;
        // @2x 文件手动指定 scale，避免在 retina 上被当 1x 放大显示
        CGFloat scale = [suf isEqualToString:@"-icon@2x.png"] ? 2.0f : 1.0f;
        return [UIImage imageWithCGImage:[raw CGImage]
                                   scale:scale
                             orientation:UIImageOrientationUp];
    }
    return nil;
}

/// SBIconModel 路径（iOS 6.1 私有头 + 开源 AppList 服务端同款）：
///   [[SBIconController sharedInstance] model]                → SBIconModel
///   - applicationIconForDisplayIdentifier: / leafIconForIdentifier:  → SBIcon
///   - [icon getIconImage:2]                                   → UIImage（iOS 6 format=2）
/// 注意：不要在 SpringBoard 里调用 [UIImage _applicationIconImageForBundleIdentifier:...]——
/// 那是 AppList 的"客户端(app 进程)直连"路径，SpringBoard 自己正是图标服务方，
/// 在 SpringBoard 内调用有自锁(XPC 等自己)风险 → 卡死。
static UIImage *FSAppIconFromIconModel(NSString *ident) {
    id model = nil;
    SEL shared = sel_registerName("sharedInstance");

    // 1) SBIconController → model
    Class ctrlCls = objc_getClass("SBIconController");
    if (ctrlCls && [(id)ctrlCls respondsToSelector:shared]) {
        id ctrl = ((id (*)(id, SEL))objc_msgSend)((id)ctrlCls, shared);
        SEL modelSel = sel_registerName("model");
        if (ctrl && [ctrl respondsToSelector:modelSel]) {
            model = ((id (*)(id, SEL))objc_msgSend)(ctrl, modelSel);
        }
    }
    // 2) 兜底 SBIconModel sharedInstance（老固件存在）
    if (model == nil) {
        Class modelCls = objc_getClass("SBIconModel");
        if (modelCls && [(id)modelCls respondsToSelector:shared]) {
            model = ((id (*)(id, SEL))objc_msgSend)((id)modelCls, shared);
        }
    }
    if (model == nil) return nil;

    id icon = nil;
    SEL s1 = sel_registerName("applicationIconForDisplayIdentifier:");
    SEL s2 = sel_registerName("leafIconForIdentifier:");
    if ([model respondsToSelector:s1]) {
        icon = ((id (*)(id, SEL, id))objc_msgSend)(model, s1, ident);
    }
    if (icon == nil && [model respondsToSelector:s2]) {
        icon = ((id (*)(id, SEL, id))objc_msgSend)(model, s2, ident);
    }
    if (icon == nil) return nil;

    SEL imgSel = sel_registerName("getIconImage:");
    if ([icon respondsToSelector:imgSel]) {
        id img = ((id (*)(id, SEL, int))objc_msgSend)(icon, imgSel, 2);
        if ([img isKindOfClass:[UIImage class]] && [img size].width > 10.0f) return img;
        // 个别固件 format 2 拿不到，试 0
        img = ((id (*)(id, SEL, int))objc_msgSend)(icon, imgSel, 0);
        if ([img isKindOfClass:[UIImage class]] && [img size].width > 10.0f) return img;
    }
    return nil;
}

static UIImage *FSAppIconForIdentifier(NSString *ident) {
    if ([ident isKindOfClass:[NSString class]] == NO || [ident length] == 0) return nil;

    // 整套图标查找全部包在异常保护里：任何私有 API 抛异常都不能把 SpringBoard 带崩
    @try {
        // 1. SBIconModel 取大图标（iOS 6.1 私有头已核实；AppList 服务端同路径）
        UIImage *img = FSAppIconFromIconModel(ident);
        if (img) return img;

        // 2. 图标缓存文件兜底
        img = FSAppIconFromIconCache(ident);
        if (img) return img;

        // 3. 旧固件 SBApplication -icon（iOS 6 没有此方法，纯防御）
        id app = FSApplicationObjectForIdentifier(ident);
        if (app) {
            SEL icon = sel_registerName("icon");
            if ([app respondsToSelector:icon]) {
                id value = ((id (*)(id, SEL))objc_msgSend)(app, icon);
                if ([value isKindOfClass:[UIImage class]]) return value;
            }
        }
    } @catch (id exception) {
        FSLog(@"icon lookup exception for %@", ident);
    }
    return nil;
}

static NSString *FSAppNameForIdentifier(NSString *ident) {
    id app = FSApplicationObjectForIdentifier(ident);
    if (app) {
        SEL disp = sel_registerName("displayName");
        if ([app respondsToSelector:disp]) {
            id name = ((id (*)(id, SEL))objc_msgSend)(app, disp);
            if ([name isKindOfClass:[NSString class]] && [name length] > 0) return name;
        }
        SEL nameSel = sel_registerName("name");
        if ([app respondsToSelector:nameSel]) {
            id name = ((id (*)(id, SEL))objc_msgSend)(app, nameSel);
            if ([name isKindOfClass:[NSString class]] && [name length] > 0) return name;
        }
    }
    // 兜底：取 bundle id 最后一段（按最后一个 '.' 分割）
    NSRange lastDot = [ident rangeOfString:@"." options:NSBackwardsSearch];
    if (lastDot.location != NSNotFound && lastDot.location + 1 < [ident length]) {
        NSString *last = [ident substringFromIndex:lastDot.location + 1];
        if ([last length] > 0) return last;
    }
    return ident;
}

/// 应用快照（卡片预览图）。
/// 【借鉴开源 CardSwitcher (kylehowells/CardSwitcher_old)】iOS 上拿应用最近画面的
/// 正道是 SBApplication 的 defaultImage 接口（SpringBoard 自己做 zoom 动画用的快照）：
///   - iOS 4/5  : - (id)defaultImage:(char *)arg1;            直接返回 UIImage
///   - iOS 6.1  : - (id)defaultImage:(char *)arg1 preferredScale:(float)arg2
///                originalOrientation:(int *)arg3 currentOrientation:(int *)arg4;
///                返回 UIImage 或 SBDefaultImageInfo（带 -image 属性）
/// 必须在主线程调用（SpringBoard 内部对象，不做线程安全保证）。
static UIImage *FSAppSnapshotFromDefaultImage(NSString *ident) {
    id app = FSApplicationObjectForIdentifier(ident);
    if (app == nil) return nil;

    id result = nil;
    SEL plain = sel_registerName("defaultImage:");
    SEL full  = sel_registerName("defaultImage:preferredScale:originalOrientation:currentOrientation:");
    if ([app respondsToSelector:plain]) {
        result = ((id (*)(id, SEL, char *))objc_msgSend)(app, plain, NULL);
    } else if ([app respondsToSelector:full]) {
        result = ((id (*)(id, SEL, char *, float, int *, int *))objc_msgSend)(app, full, NULL, 0.0f, NULL, NULL);
    }
    if (result == nil) return nil;

    UIImage *img = nil;
    if ([result isKindOfClass:[UIImage class]]) {
        img = (UIImage *)result;
    } else {
        // iOS 6 可能返回 SBDefaultImageInfo，-image 才是图
        SEL imgSel = sel_registerName("image");
        if ([result respondsToSelector:imgSel]) {
            id value = ((id (*)(id, SEL))objc_msgSend)(result, imgSel);
            if ([value isKindOfClass:[UIImage class]]) img = (UIImage *)value;
        }
    }
    if (img != nil && [img size].width > 20.0f && [img size].height > 20.0f) {
        return img;
    }
    return nil;
}

static UIImage *FSAppSnapshotForIdentifier(NSString *ident) {
    if (!gFSPrefs.showScreenshots) return nil;
    if (![ident isKindOfClass:[NSString class]] || [ident length] == 0) return nil;

    // 1. SBApplication defaultImage（iOS 6 真正可用的快照来源）
    @try {
        UIImage *snapshot = FSAppSnapshotFromDefaultImage(ident);
        if (snapshot != nil) return snapshot;
    } @catch (id exception) {
        FSLog(@"defaultImage exception for %@", ident);
    }

    // 2. 磁盘快照兜底（SplashBoard 是 iOS 7+ 的目录；保留只为兼容，iOS 6 通常不会命中）
    NSArray *dirs = [NSArray arrayWithObjects:
                     @"/var/mobile/Library/SplashBoard/Snapshots",
                     @"/var/mobile/Library/Caches/Snapshots",
                     nil];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSMutableArray *candidates = [NSMutableArray array];   // (path, mtime)

    for (NSString *dir in dirs) {
        NSArray *files = [fm contentsOfDirectoryAtPath:dir error:NULL];
        if (![files isKindOfClass:[NSArray class]]) continue;

        for (NSString *f in files) {
            // containsString: 是 iOS 8+ API，这里用 rangeOfString
            if ([f rangeOfString:ident].location == NSNotFound) continue;
            NSString *full = [dir stringByAppendingPathComponent:f];
            NSDictionary *attrs = [fm attributesOfItemAtPath:full error:NULL];
            NSDate *mtime = [attrs objectForKey:NSFileModificationDate];
            if (mtime == nil) continue;
            [candidates addObject:[NSArray arrayWithObjects:full, mtime, nil]];
        }
    }
    if ([candidates count] == 0) return nil;

    // 按修改时间排序，最多解码尝试 5 个（避免全目录解码拖慢呼出）
    [candidates sortUsingComparator:^NSComparisonResult(NSArray *a, NSArray *b) {
        return [(NSDate *)[a objectAtIndex:1] compare:(NSDate *)[b objectAtIndex:1]];
    }];
    NSUInteger tried = 0;
    for (NSInteger i = (NSInteger)[candidates count] - 1; i >= 0 && tried < 5; i--, tried++) {
        NSString *full = [(NSArray *)[candidates objectAtIndex:i] objectAtIndex:0];
        UIImage *img = [UIImage imageWithContentsOfFile:full];
        if (img && [img size].width > 50.0f && [img size].height > 50.0f) {
            return img;
        }
    }
    return nil;
}

/// 从系统的"最近使用"模型里删掉该应用（iOS 6.1: SBAppSwitcherModel -remove:），
/// 这样系统的双击 Home 卡片里它也会消失，不会"清完又复活"。
static void FSRemoveFromSwitcherModel(NSString *ident) {
    @try {
        Class cls = objc_getClass("SBAppSwitcherModel");
        SEL shared = sel_registerName("sharedInstance");
        SEL rem    = sel_registerName("remove:");
        if (!cls || ![(id)cls respondsToSelector:shared]) return;
        id model = ((id (*)(id, SEL))objc_msgSend)((id)cls, shared);
        if (model && [model respondsToSelector:rem]) {
            ((void (*)(id, SEL, id))objc_msgSend)(model, rem, ident);
        }
    } @catch (id exception) {
        FSLog(@"switcher model remove exception for %@", ident);
    }
}

/// 关闭（杀掉）应用：优先用进程 PID kill，其次 BackBoardServices 终止接口
static void FSTerminateAppWithIdentifier(NSString *ident) {
    if (![ident isKindOfClass:[NSString class]] || [ident length] == 0) return;

    // 先从系统最近使用列表里移除（无论后面杀进程走哪条路）
    FSRemoveFromSwitcherModel(ident);

    // 1. SBApplication -pid -> kill(pid, SIGKILL)，签名 100% 可靠
    id app = FSApplicationObjectForIdentifier(ident);
    if (app) {
        SEL pidSel    = sel_registerName("pid");
        SEL pidSel2   = sel_registerName("processIdentifier");
        pid_t pid = 0;
        if ([app respondsToSelector:pidSel]) {
            pid = ((pid_t (*)(id, SEL))objc_msgSend)(app, pidSel);
        }
        if (pid <= 0 && [app respondsToSelector:pidSel2]) {
            pid = ((pid_t (*)(id, SEL))objc_msgSend)(app, pidSel2);
        }
        if (pid > 0) {
            kill(pid, SIGKILL);
            FSLog(@"killed %@ (pid %d)", ident, pid);
            return;
        }
        FSLog(@"no live pid for %@, falling back to BKS", ident);
    }

    // 2. BKSTerminateApplicationForIdentifier（iOS 6 BackBoardServices 有导出）
    typedef int (*FSTerminateFn)(CFStringRef);
    void *handle = dlopen("/System/Library/PrivateFrameworks/BackBoardServices.framework/BackBoardServices", RTLD_LAZY);
    if (handle) {
        FSTerminateFn fn = (FSTerminateFn)dlsym(handle, "BKSTerminateApplicationForIdentifier");
        if (fn) {
            fn((CFStringRef)ident);
            FSLog(@"terminated %@ via BKS", ident);
            return;
        }
    }
    FSLog(@"cannot terminate %@ (no method available)", ident);
}

#pragma mark - 卡片式多任务后台

@interface FSCardView : UIView {
    NSString     *_identifier;
    UIImageView  *_shotView;      // 截图区（无截图时放占位大图标）
    UIImageView  *_iconView;      // 占位大图标
    UIImageView  *_rowIconView;   // 底部一行的小图标
    UILabel      *_nameLabel;
    UILabel      *_letterLabel;   // 图标缺失时的首字母占位（保证卡片不空白）
    BOOL         _loadedShot;
}
- (id)initWithIdentifier:(NSString *)identifier cardSize:(CGSize)cardSize;
- (NSString *)identifier;
- (void)fs_loadImageAsync;
@end

@implementation FSCardView

- (id)initWithIdentifier:(NSString *)identifier cardSize:(CGSize)cardSize {
    CGFloat rowHeight = 46.0f;
    if ((self = [super initWithFrame:CGRectMake(0.0f, 0.0f, cardSize.width, cardSize.height + rowHeight)])) {
        _identifier = [identifier copy];

        CGFloat cardW = cardSize.width;
        CGFloat cardH = cardSize.height;
        UIImage *icon = FSAppIconForIdentifier(identifier);

        // 截图区
        _shotView = [[UIImageView alloc] initWithFrame:CGRectMake(0.0f, 0.0f, cardW, cardH)];
        _shotView.contentMode = UIViewContentModeScaleAspectFill;
        _shotView.clipsToBounds = YES;
        _shotView.backgroundColor = [UIColor colorWithWhite:0.14f alpha:1.0f];
        _shotView.layer.cornerRadius = 6.0f;
        _shotView.layer.borderWidth = 1.0f;
        _shotView.layer.borderColor = [[UIColor colorWithWhite:1.0f alpha:0.55f] CGColor];
        _shotView.userInteractionEnabled = NO;
        [self addSubview:_shotView];

        // 占位大图标（截图加载成功后隐藏）
        if (icon) {
            CGFloat big = 84.0f;
            _iconView = [[UIImageView alloc] initWithImage:icon];
            _iconView.frame = CGRectMake((cardW - big) / 2.0f, (cardH - big) / 2.0f, big, big);
            _iconView.layer.cornerRadius = 14.0f;
            _iconView.layer.masksToBounds = YES;
            _iconView.layer.borderWidth = 1.0f;
            _iconView.layer.borderColor = [[UIColor colorWithWhite:1.0f alpha:0.6f] CGColor];
            _iconView.userInteractionEnabled = NO;
            [_shotView addSubview:_iconView];
        } else {
            // 图标拿不到：用应用名首字母大占位，卡片绝不空白
            NSString *fallbackName = FSAppNameForIdentifier(identifier);
            unichar ch = (fallbackName != nil && [fallbackName length] > 0)
                             ? [fallbackName characterAtIndex:0] : '?';
            _letterLabel = [[UILabel alloc] initWithFrame:CGRectMake(0.0f, (cardH - 96.0f) / 2.0f, cardW, 96.0f)];
            _letterLabel.text = [[NSString stringWithCharacters:&ch length:1] uppercaseString];
            _letterLabel.textAlignment = NSTextAlignmentCenter;
            _letterLabel.font = [UIFont boldSystemFontOfSize:64.0f];
            _letterLabel.textColor = [UIColor colorWithWhite:1.0f alpha:0.85f];
            _letterLabel.backgroundColor = [UIColor clearColor];
            _letterLabel.userInteractionEnabled = NO;
            [_shotView addSubview:_letterLabel];
        }

        // 底部一行：小图标 + 应用名（整体居中）
        NSString *name = FSAppNameForIdentifier(identifier);
        if (!name) name = identifier;
        UIFont *font = [UIFont boldSystemFontOfSize:12.0f];
        CGSize textSize = [name sizeWithFont:font];
        CGFloat iconW = icon ? 28.0f : 0.0f;
        CGFloat gap = icon ? 6.0f : 0.0f;
        CGFloat groupW = iconW + gap + textSize.width;
        CGFloat rowY = cardH + 10.0f;

        if (icon) {
            _rowIconView = [[UIImageView alloc] initWithImage:icon];
            _rowIconView.frame = CGRectMake((cardW - groupW) / 2.0f, rowY, 28.0f, 28.0f);
            _rowIconView.layer.cornerRadius = 6.0f;
            _rowIconView.layer.masksToBounds = YES;
            _rowIconView.layer.borderWidth = 0.5f;
            _rowIconView.layer.borderColor = [[UIColor colorWithWhite:1.0f alpha:0.5f] CGColor];
            _rowIconView.userInteractionEnabled = NO;
            [self addSubview:_rowIconView];
        }

        _nameLabel = [[UILabel alloc] initWithFrame:CGRectMake((cardW - groupW) / 2.0f + iconW + gap,
                                                               rowY + 4.0f,
                                                               textSize.width + 4.0f,
                                                               20.0f)];
        _nameLabel.backgroundColor = [UIColor clearColor];
        _nameLabel.textColor = [UIColor whiteColor];
        _nameLabel.font = font;
        _nameLabel.textAlignment = NSTextAlignmentCenter;
        _nameLabel.shadowColor = [UIColor colorWithWhite:0.0f alpha:0.85f];
        _nameLabel.shadowOffset = CGSizeMake(0.0f, 1.0f);
        _nameLabel.text = name;
        _nameLabel.userInteractionEnabled = NO;
        [self addSubview:_nameLabel];
    }
    return self;
}

- (NSString *)identifier {
    return _identifier;
}

- (void)dealloc {
    [_identifier release];
    [_shotView release];
    [_iconView release];
    [_rowIconView release];
    [_nameLabel release];
    [_letterLabel release];
    [super dealloc];
}

/// 加载应用快照并交叉淡入替换占位图标。
/// 必须在主线程调用：SBApplication 的 defaultImage 接口操作的是 SpringBoard 内部对象，
/// 不做跨线程保护（开源 CardSwitcher 同样只在主线程调用）。
- (void)fs_loadImageAsync {
    if (_loadedShot) return;

    UIImage *img = nil;
    @try {
        img = FSAppSnapshotForIdentifier(_identifier);
    } @catch (id exception) {
        img = nil;
    }
    if (img == nil) {
        FSLog(@"no snapshot for %@", _identifier);
        return;
    }
    _loadedShot = YES;
    FSLog(@"snapshot loaded for %@", _identifier);
    [UIView transitionWithView:_shotView
                      duration:0.25
                       options:UIViewAnimationOptionTransitionCrossDissolve
                    animations:^{
                        _shotView.image = img;
                        if (_iconView) _iconView.hidden = YES;
                        if (_letterLabel) _letterLabel.hidden = YES;
                    }
                    completion:nil];
}

@end

@interface FSCardSwitcherView : UIView {
    UIView         *_bgView;
    UILabel        *_emptyLabel;
    NSMutableArray *_cards;        // FSCardView*
    NSMutableArray *_identifiers;  // NSString*
    CGFloat         _offset;       // 当前选中卡（可带小数）
    CGFloat         _cardW, _cardH, _step;
    CGFloat         _screenW, _screenH;   // 界面坐标系尺寸
    BOOL            _visible;
    BOOL            _hiding;
    BOOL            _tracking;
    BOOL            _didMove;
    CGPoint         _startPoint;
    CGFloat         _startOffset;
    CFAbsoluteTime  _startTime;
    char            _axis;         // 0 / 'h' / 'v'
    FSCardView     *_dragCard;
    CGFloat         _dragDy;
}
+ (FSCardSwitcherView *)sharedInstance;
- (BOOL)isVisible;
- (void)showAnimated:(BOOL)animated;
- (void)hideAnimated:(BOOL)animated;
- (void)relayoutIfVisible;
@end

// 悬浮 Window 永远竖屏，卡片层按当前界面方向整体旋转
static CGAffineTransform FSSwitcherTransform(UIInterfaceOrientation o) {
    switch (o) {
        case UIInterfaceOrientationPortraitUpsideDown:
            return CGAffineTransformMakeRotation((CGFloat)M_PI);
        case UIInterfaceOrientationLandscapeLeft:      // Home 在物理右侧
            return CGAffineTransformMakeRotation(-(CGFloat)M_PI_2);
        case UIInterfaceOrientationLandscapeRight:     // Home 在物理左侧
            return CGAffineTransformMakeRotation((CGFloat)M_PI_2);
        default:
            return CGAffineTransformIdentity;
    }
}

static FSCardSwitcherView *FSCardSwitcherShared = nil;

@implementation FSCardSwitcherView

+ (FSCardSwitcherView *)sharedInstance {
    if (FSCardSwitcherShared == nil) {
        FSCardSwitcherShared = [[FSCardSwitcherView alloc] initWithFrame:CGRectZero];
        FSCardSwitcherShared.backgroundColor = [UIColor clearColor];
        FSCardSwitcherShared.hidden = YES;
        FSCardSwitcherShared.multipleTouchEnabled = NO;
        FSCardSwitcherShared.userInteractionEnabled = YES;
    }
    return FSCardSwitcherShared;
}

- (id)initWithFrame:(CGRect)frame {
    if ((self = [super initWithFrame:frame])) {
        _cards       = [[NSMutableArray alloc] init];
        _identifiers = [[NSMutableArray alloc] init];

        _bgView = [[UIView alloc] initWithFrame:CGRectZero];
        _bgView.backgroundColor = [UIColor blackColor];
        _bgView.alpha = 0.0f;
        _bgView.userInteractionEnabled = NO;
        [self addSubview:_bgView];
    }
    return self;
}

- (void)dealloc {
    [_bgView release];
    [_emptyLabel release];
    [_cards release];
    [_identifiers release];
    [super dealloc];
}

- (BOOL)isVisible {
    return _visible;
}

#pragma mark 布局

- (void)fs_applyLayoutMetricsWithWindowSize:(CGSize)ws {
    UIInterfaceOrientation o = FSCurrentInterfaceOrientation();
    BOOL landscape = (o == UIInterfaceOrientationLandscapeLeft ||
                      o == UIInterfaceOrientationLandscapeRight);
    _screenW = landscape ? ws.height : ws.width;
    _screenH = landscape ? ws.width : ws.height;

    _cardW = _screenW * 0.58f;
    if (_cardW > 200.0f) _cardW = 200.0f;
    _cardH = _cardW * 1.5f;
    CGFloat maxH = _screenH - 170.0f;
    if (_cardH > maxH) _cardH = maxH;
    if (_cardH < 120.0f) _cardH = 120.0f;
    _step = _cardW + 24.0f;

    self.bounds  = CGRectMake(0.0f, 0.0f, _screenW, _screenH);
    self.center  = CGPointMake(ws.width / 2.0f, ws.height / 2.0f);
    self.transform = FSSwitcherTransform(o);

    _bgView.frame = self.bounds;
    if (_emptyLabel) {
        _emptyLabel.frame = CGRectMake(_screenW / 2.0f - 110.0f, _screenH / 2.0f - 40.0f, 220.0f, 80.0f);
    }
}

- (void)fs_layoutCards {
    CGFloat centerX = _screenW / 2.0f;
    CGFloat centerY = _screenH / 2.0f - 12.0f;

    for (NSUInteger i = 0; i < [_cards count]; i++) {
        FSCardView *card = [_cards objectAtIndex:i];
        CGFloat x = centerX + ((CGFloat)i - _offset) * _step;
        card.center = CGPointMake(x, centerY);

        CGFloat dist = fabsf((CGFloat)i - _offset);
        CGFloat k = dist < 1.0f ? dist : 1.0f;
        CGFloat scale = 1.0f - 0.14f * k;   // iOS 7 风格：两侧卡片缩小变暗
        CGFloat alpha = 1.0f - 0.55f * k;
        card.transform = CGAffineTransformMakeScale(scale, scale);
        card.alpha = alpha;
        card.hidden = (dist > 2.5f);
    }
}

- (void)fs_fetchCards {
    for (FSCardView *card in _cards) {
        [card removeFromSuperview];
    }
    [_cards removeAllObjects];
    [_identifiers removeAllObjects];

    NSArray *ids = FSRecentAppIdentifiers();
    NSUInteger maxCards = 12;
    for (NSString *ident in ids) {
        if ([_identifiers count] >= maxCards) break;
        [_identifiers addObject:ident];
    }

    CGSize cardSize = CGSizeMake(_cardW, _cardH);
    for (NSString *ident in _identifiers) {
        FSCardView *card = [[FSCardView alloc] initWithIdentifier:ident cardSize:cardSize];
        [self addSubview:card];
        [_cards addObject:card];
        [card release];
    }
    for (FSCardView *card in _cards) {
        [card fs_loadImageAsync];
    }
}

- (void)fs_clearCards {
    for (FSCardView *card in _cards) {
        [card removeFromSuperview];
    }
    [_cards removeAllObjects];
    [_identifiers removeAllObjects];
}

- (FSCardView *)fs_cardAtPoint:(CGPoint)p {
    for (FSCardView *card in _cards) {
        if (card.hidden) continue;
        CGPoint local = [self convertPoint:p toView:card];
        if ([card pointInside:local withEvent:nil]) return card;
    }
    return nil;
}

- (void)fs_animateToOffset:(CGFloat)target {
    CGFloat maxOff = (CGFloat)[_cards count] - 1.0f;
    if (target < 0.0f) target = 0.0f;
    if (maxOff < 0.0f) maxOff = 0.0f;
    if (target > maxOff) target = maxOff;
    _offset = target;
    [UIView animateWithDuration:0.26
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
                         [self fs_layoutCards];
                     }
                     completion:nil];
}

#pragma mark 打开 / 关闭

- (void)showAnimated:(BOOL)animated {
    if (_visible) return;
    _visible = YES;
    _hiding = NO;

    UIWindow *window = [[FSGestureController sharedInstance] gestureWindow];
    if (window == nil) {
        _visible = NO;
        return;
    }
    if (self.superview != window) {
        [window addSubview:self];
    }

    [self fs_applyLayoutMetricsWithWindowSize:window.bounds.size];
    [self fs_fetchCards];
    FSLog(@"switcher show: %u cards: %@", (unsigned)[_identifiers count], _identifiers);

    // 默认停在当前前台应用那张卡
    NSString *top = FSTopAppIdentifier();
    _offset = 0.0f;
    if (top != nil) {
        NSUInteger idx = [_identifiers indexOfObject:top];
        if (idx != NSNotFound) _offset = (CGFloat)idx;
    }

    if ([_cards count] == 0) {
        // 没有运行中的应用：轻提示后自动收场（绝不模拟 Home 键）
        if (_emptyLabel == nil) {
            _emptyLabel = [[UILabel alloc] initWithFrame:CGRectMake(_screenW / 2.0f - 110.0f,
                                                                    _screenH / 2.0f - 40.0f,
                                                                    220.0f, 80.0f)];
            _emptyLabel.backgroundColor = [UIColor clearColor];
            _emptyLabel.textColor = [UIColor whiteColor];
            _emptyLabel.font = [UIFont systemFontOfSize:15.0f];
            _emptyLabel.textAlignment = NSTextAlignmentCenter;
            _emptyLabel.shadowColor = [UIColor colorWithWhite:0.0f alpha:0.85f];
            _emptyLabel.shadowOffset = CGSizeMake(0.0f, 1.0f);
            _emptyLabel.text = @"没有最近使用的应用";
            _emptyLabel.userInteractionEnabled = NO;
            _emptyLabel.alpha = 0.0f;
            [self addSubview:_emptyLabel];
        }
        self.hidden = NO;
        [UIView animateWithDuration:0.18
                             animations:^{ _bgView.alpha = 0.6f; _emptyLabel.alpha = 1.0f; }
                             completion:^(BOOL finished) {
                                 [UIView animateWithDuration:0.30
                                                       delay:0.9
                                                     options:0
                                                  animations:^{ _bgView.alpha = 0.0f; _emptyLabel.alpha = 0.0f; }
                                                  completion:^(BOOL fin) {
                                                      if (!_visible) return;
                                                      _visible = NO;
                                                      self.hidden = YES;
                                                  }];
                             }];
        return;
    }

    [self fs_layoutCards];
    self.hidden = NO;

    if (!animated) {
        _bgView.alpha = 0.6f;
        return;
    }

    // 入场动画：背景淡入 + 卡片自下而上依次浮入 + 到位缩放
    NSMutableArray *tCenters = [[NSMutableArray alloc] init];
    NSMutableArray *tAlphas  = [[NSMutableArray alloc] init];
    NSMutableArray *tScales  = [[NSMutableArray alloc] init];
    for (FSCardView *card in _cards) {
        [tCenters addObject:[NSValue valueWithCGPoint:card.center]];
        [tAlphas addObject:[NSNumber numberWithFloat:card.alpha]];
        [tScales addObject:[NSValue valueWithCGAffineTransform:card.transform]];
    }

    _bgView.alpha = 0.0f;
    NSUInteger i = 0;
    for (FSCardView *card in _cards) {
        CGPoint tCenter = [[tCenters objectAtIndex:i] CGPointValue];
        CGFloat tAlpha  = [[tAlphas objectAtIndex:i] floatValue];
        CGAffineTransform tScale = [[tScales objectAtIndex:i] CGAffineTransformValue];

        // 起点：屏幕下方 120pt、缩小、全透明
        card.transform = CGAffineTransformMakeTranslation(0.0f, 120.0f);
        card.transform = CGAffineTransformScale(card.transform, 0.86f, 0.86f);
        card.center = CGPointMake(tCenter.x, tCenter.y + 120.0f);
        card.alpha = 0.0f;

        [UIView animateWithDuration:0.30
                              delay:0.035f * (CGFloat)i
                            options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionAllowUserInteraction
                         animations:^{
                             card.center = tCenter;
                             card.alpha = tAlpha;
                             card.transform = tScale;
                         }
                         completion:nil];
        i++;
    }
    [tCenters release];
    [tAlphas release];
    [tScales release];

    [UIView animateWithDuration:0.22 animations:^{ _bgView.alpha = 0.6f; }];
}

- (void)hideAnimated:(BOOL)animated {
    if (!_visible) return;
    _visible = NO;
    _hiding = YES;

    if (!animated) {
        self.hidden = YES;
        _hiding = NO;
        [self fs_clearCards];
        return;
    }

    [UIView animateWithDuration:0.24
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
                         _bgView.alpha = 0.0f;
                         for (FSCardView *card in _cards) {
                             CGPoint c = card.center;
                             card.center = CGPointMake(c.x, c.y + 90.0f);
                             card.alpha = 0.0f;
                         }
                     }
                     completion:^(BOOL finished) {
                         if (_visible) return;   // 期间又被打开了
                         _hiding = NO;
                         self.hidden = YES;
                         [self fs_clearCards];
                     }];
}

- (void)relayoutIfVisible {
    if (!_visible || [_cards count] == 0) return;
    UIWindow *window = self.window;
    CGSize ws = window ? window.bounds.size : CGSizeMake(320.0f, 480.0f);
    [self fs_applyLayoutMetricsWithWindowSize:ws];
    [self fs_fetchCards];

    NSString *top = FSTopAppIdentifier();
    _offset = 0.0f;
    if (top != nil) {
        NSUInteger idx = [_identifiers indexOfObject:top];
        if (idx != NSNotFound) _offset = (CGFloat)idx;
    }
    [self fs_layoutCards];
}

#pragma mark 卡片动作

/// 点卡片：放大到全屏淡出，再启动应用（转场动画）
- (void)fs_activateCard:(FSCardView *)card {
    NSUInteger idx = [_cards indexOfObject:card];
    if (idx == NSNotFound) return;
    NSString *ident = [_identifiers objectAtIndex:idx];
    FSLog(@"card tapped -> %@", ident);

    _visible = NO;
    CGFloat targetScale = (_screenW / _cardW) * 1.05f;
    CGPoint targetCenter = CGPointMake(_screenW / 2.0f, _screenH / 2.0f);

    [UIView animateWithDuration:0.30
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn
                     animations:^{
                         _bgView.alpha = 0.0f;
                         card.center = targetCenter;
                         card.transform = CGAffineTransformMakeScale(targetScale, targetScale);
                         card.alpha = 0.0f;
                         for (FSCardView *other in _cards) {
                             if (other != card) other.alpha = 0.0f;
                         }
                     }
                     completion:^(BOOL finished) {
                         FSActivateApp(ident);
                         self.hidden = YES;
                         [self fs_clearCards];
                         _hiding = NO;
                     }];
}

/// 卡片上滑关闭：飞出屏幕顶部 + 渐隐，其余卡片补位，同时杀掉应用
- (void)fs_closeCard:(FSCardView *)card {
    NSUInteger idx = [_cards indexOfObject:card];
    if (idx == NSNotFound) return;
    NSString *ident = [_identifiers objectAtIndex:idx];

    CGPoint c = card.center;
    [UIView animateWithDuration:0.26
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{
                         card.center = CGPointMake(c.x, c.y - _cardH * 1.2f);
                         card.alpha = 0.0f;
                     }
                     completion:^(BOOL finished) {
                         [card removeFromSuperview];
                         [_cards removeObject:card];
                         [_identifiers removeObject:ident];
                         CGFloat maxOff = (CGFloat)[_cards count] - 1.0f;
                         if (_offset > maxOff) _offset = maxOff;
                         if (_offset < 0.0f) _offset = 0.0f;
                         [UIView animateWithDuration:0.24
                                             animations:^{ [self fs_layoutCards]; }
                                             completion:nil];
                     }];

    FSTerminateAppWithIdentifier(ident);
}

#pragma mark 触摸

- (void)touchesBegan:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesBegan:touches withEvent:event];

    if (!_visible || [[event allTouches] count] > 1 || [touches count] != 1) {
        _tracking = NO;
        return;
    }

    UITouch *touch = [touches anyObject];
    _tracking = YES;
    _didMove = NO;
    _axis = 0;
    _dragCard = nil;
    _dragDy = 0.0f;
    _startPoint = [touch locationInView:self];
    _startOffset = _offset;
    _startTime = CFAbsoluteTimeGetCurrent();
}

- (void)touchesMoved:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesMoved:touches withEvent:event];
    if (!_tracking) return;

    UITouch *touch = [touches anyObject];
    CGPoint p = [touch locationInView:self];
    CGFloat dx = p.x - _startPoint.x;
    CGFloat dy = p.y - _startPoint.y;
    if (fabsf(dx) > 4.0f || fabsf(dy) > 4.0f) _didMove = YES;

    if (_axis == 0) {
        if (fabsf(dx) > 9.0f && fabsf(dx) > fabsf(dy) * 1.15f) {
            _axis = 'h';   // 横向翻卡
        } else if (fabsf(dy) > 12.0f) {
            _axis = 'v';   // 纵向：卡片上滑关闭 / 向下拖退出
        }
    }

    if (_axis == 'h') {
        CGFloat off = _startOffset - dx / _step;
        CGFloat maxOff = (CGFloat)[_cards count] - 1.0f;
        if (off < 0.0f) {
            off *= 0.35f;                                   // 两端橡皮筋阻尼
        } else if (off > maxOff) {
            off = maxOff + (off - maxOff) * 0.35f;
        }
        _offset = off;
        [self fs_layoutCards];
    } else if (_axis == 'v') {
        if (_dragCard == nil) {
            _dragCard = [self fs_cardAtPoint:p];
        }
        if (_dragCard != nil) {
            NSUInteger idx = [_cards indexOfObject:_dragCard];
            CGFloat dist = (idx == NSNotFound) ? 0.0f : fabsf((CGFloat)idx - _offset);
            CGFloat dk = dist < 1.0f ? dist : 1.0f;
            CGFloat baseAlpha = 1.0f - 0.55f * dk;
            CGFloat scale = 1.0f - 0.14f * dk;
            CGFloat down = (dy < 0.0f) ? dy : 0.0f;   // 只有向上拖才有意义
            _dragDy = down;

            CGAffineTransform tr = CGAffineTransformMakeTranslation(0.0f, down);
            tr = CGAffineTransformConcat(tr, CGAffineTransformMakeScale(scale, scale));
            _dragCard.transform = tr;

            CGFloat k = -down / _cardH;
            if (k > 1.0f) k = 1.0f;
            _dragCard.alpha = baseAlpha * (1.0f - 0.85f * k);
        }
        // 拖背景时不动卡片，抬手时判定是否退出
    }
}

- (void)touchesEnded:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesEnded:touches withEvent:event];
    if (!_tracking) return;
    _tracking = NO;

    UITouch *touch = [touches anyObject];
    CGPoint p = [touch locationInView:self];
    CGFloat dx = p.x - _startPoint.x;
    CGFloat dy = p.y - _startPoint.y;
    CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - _startTime;
    char axis = _axis;
    FSCardView *dragCard = (_dragCard != nil && [_cards indexOfObject:_dragCard] != NSNotFound)
                               ? [_dragCard retain] : nil;
    CGFloat dragDy = _dragDy;
    _dragCard = nil;
    _dragDy = 0.0f;
    _axis = 0;

    if (axis == 'h') {
        // 翻页判定：位移超过 0.35 张卡，或速度够快的甩动
        CGFloat dt = elapsed > 0.01f ? elapsed : 0.01f;
        CGFloat vel = dx / dt;                       // pt/s，正 = 向右甩
        NSInteger count = (NSInteger)[_cards count];
        NSInteger startIdx = (NSInteger)(_startOffset + 0.5f);
        if (startIdx > count - 1) startIdx = count - 1;
        if (startIdx < 0) startIdx = 0;
        CGFloat movedCards = -dx / _step;

        NSInteger target = startIdx;
        if (movedCards > 0.35f || (vel < -550.0f && movedCards > 0.06f)) {
            target = startIdx + 1;   // 手指左移 -> 下一张
        } else if (movedCards < -0.35f || (vel > 550.0f && movedCards < -0.06f)) {
            target = startIdx - 1;   // 手指右移 -> 上一张
        }
        [dragCard release];
        [self fs_animateToOffset:(CGFloat)target];
        return;
    }

    if (axis == 'v' && dragCard != nil) {
        BOOL close = (dragDy < -_cardH * 0.28f) ||
                     (dragDy < -36.0f && elapsed < 0.30f);
        if (close) {
            [self fs_closeCard:dragCard];
        } else {
            // 没到位：弹回原位
            [UIView animateWithDuration:0.24
                                  delay:0.0
                                options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                             animations:^{ [self fs_layoutCards]; }
                             completion:nil];
        }
        [dragCard release];
        return;
    }

    if (axis == 'v' && dragCard == nil && dy > 50.0f) {
        [dragCard release];
        [self hideAnimated:YES];    // 向下拖背景 -> 退出后台
        return;
    }

    // 点击：点卡片切换应用，点背景退出（不限按压时长，只要没移动就算点击）
    if (!_didMove) {
        FSCardView *card = [self fs_cardAtPoint:p];
        if (card != nil) {
            [self fs_activateCard:card];
            return;
        }
        [self hideAnimated:YES];
        return;
    }
}

- (void)touchesCancelled:(NSSet *)touches withEvent:(UIEvent *)event {
    [super touchesCancelled:touches withEvent:event];
    if (_dragCard != nil) {
        [UIView animateWithDuration:0.24
                              animations:^{ [self fs_layoutCards]; }
                              completion:nil];
    }
    _tracking = NO;
    _dragCard = nil;
    _dragDy = 0.0f;
    _axis = 0;
}

@end

#pragma mark - 手势视图

@interface FSOverlayView : UIView {
    BOOL           _tracking;
    BOOL           _consumed;
    CGPoint        _startPoint;
    CGPoint        _holdAnchor;
    CGFloat        _progress;    // 沿“向上”方向移动了多少 pt（离开底部边缘）
    CGFloat        _lateral;     // 沿“向右”方向移动了多少 pt
    CFAbsoluteTime _startTime;   // 手势开始时间（甩动判定用）
    NSTimer       *_holdTimer;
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
    _startTime   = CFAbsoluteTimeGetCurrent();
    _progress    = 0.0f;
    _lateral     = 0.0f;

    // 手指一碰手势区就把横条“召唤”回来（点一下也会）：淡入 + 重置自动隐藏计时。
    // 横条自动隐藏只是视觉收起，手势功能一直都在。
    [[FSGestureController sharedInstance] peekIndicator];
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

    BOOL          wasConsumed = _consumed;
    CGFloat       progress    = _progress;
    CGFloat       lateral     = _lateral;
    CFAbsoluteTime elapsed    = CFAbsoluteTimeGetCurrent() - _startTime;
    [self fs_reset];

    // 停顿触发过卡片后台了，抬手不再做别的
    if (wasConsumed) return;

    CGFloat absLateral  = fabsf(lateral);
    CGFloat absProgress = fabsf(progress);

    BOOL horizontal = (absLateral >= gFSPrefs.switchDistance) &&
                      (absLateral >= absProgress * 1.4f + 6.0f);
    BOOL home = (progress >= gFSPrefs.homeDistance) &&
                (absProgress > absLateral);

    // 快速甩动（flick）：时间短、位移小也触发 —— 灵敏度关键
    // （触发区内的触摸本来就到不了 App，甩动不会和 App 内滚动冲突）
    BOOL isFlick = (elapsed <= gFSPrefs.flickTime);
    if (!horizontal && isFlick &&
        absLateral >= gFSPrefs.flickDistance &&
        absLateral > absProgress + 4.0f) {
        horizontal = YES;
    }
    if (!home && !horizontal && isFlick &&
        progress >= gFSPrefs.flickDistance &&
        absProgress > absLateral) {
        home = YES;
    }

    // 锁屏状态：只放行“上滑解锁”，横滑切应用 / 卡片后台一律不触发
    if (FSIsLocked()) {
        if (home) {
            [[FSGestureController sharedInstance] handleHomeGesture];
        }
        return;
    }

    if (horizontal) {
        // 手指向右滑 -> 上一个应用；向左滑 -> 下一个应用
        [[FSGestureController sharedInstance] handleAppSwitchGesture:(lateral > 0.0f)];
    } else if (home) {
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
    // 卡片式后台打开期间：全屏接管触摸
    if ([[FSCardSwitcherView sharedInstance] isVisible]) {
        return [super hitTest:point withEvent:event];
    }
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
- (void)fs_showIndicatorIfNeeded;      // 按配置显示横条并重新计时自动隐藏
- (void)fs_hideIndicatorAnimated;      // 淡出横条
- (void)fs_scheduleIndicatorHide;      // 启动/重置自动隐藏计时
- (void)fs_indicatorHideTimerFired:(NSTimer *)timer;
- (void)fs_showSwitcherAfterAppExit;   // 退桌面后弹卡片（带一次重试）
- (void)fs_prefsWatchTimerFired:(NSTimer *)timer; // 每秒检查设置文件是否变化
- (void)unlockDevice;                  // 锁屏上滑：调用私有 API 解锁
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

    // 底部小横条（仅装饰，不响应触摸；初始隐藏，稍后淡入）
    _indicatorView = [[UIView alloc] initWithFrame:CGRectZero];
    _indicatorView.userInteractionEnabled = NO;
    _indicatorView.backgroundColor = [UIColor colorWithWhite:0.42f alpha:0.72f];
    _indicatorView.layer.cornerRadius = 2.5f;
    _indicatorView.layer.borderWidth = 0.5f;
    _indicatorView.layer.borderColor = [[UIColor colorWithWhite:0.0f alpha:0.30f] CGColor];
    _indicatorView.alpha = 0.0f;
    _indicatorView.hidden = YES;
    [_window addSubview:_indicatorView];

    _layoutOrientation = (UIInterfaceOrientation)-1;
    [self updateIndicatorForOrientation:FSCurrentInterfaceOrientation()];
    [self fs_showIndicatorIfNeeded];

    _window.hidden = NO;

    // 每秒检查设置文件 mtime：「设置」里改完选项后无需重启/注销，自动热重载
    [NSTimer scheduledTimerWithTimeInterval:1.0
                                     target:self
                                   selector:@selector(fs_prefsWatchTimerFired:)
                                   userInfo:nil
                                    repeats:YES];

    FSLog(@"installed (enabled=%d, activationHeight=%.1f)", gFSPrefs.enabled, gFSPrefs.activationHeight);
}

- (void)fs_prefsWatchTimerFired:(NSTimer *)timer {
    if (FSReloadPrefsIfChanged()) {
        FSLog(@"prefs file changed - hot reloading");
        [self preferencesChanged];
    }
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
    // 可见性由 fs_showIndicatorIfNeeded / fs_hideIndicatorAnimated 管理（自动隐藏），这里只管几何
}

#pragma mark 横条自动隐藏

- (void)fs_showIndicatorIfNeeded {
    if (_indicatorView == nil) return;

    BOOL want = (gFSPrefs.enabled && gFSPrefs.showIndicator);
    if (!want) {
        [self fs_hideIndicatorAnimated];
        return;
    }

    [self fs_scheduleIndicatorHide];
    _indicatorShown = YES;
    _indicatorView.hidden = NO;
    [UIView animateWithDuration:0.25
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ _indicatorView.alpha = 1.0f; }
                     completion:nil];
}

- (void)fs_hideIndicatorAnimated {
    if (_indicatorView == nil || _indicatorView.hidden) return;
    _indicatorShown = NO;
    [UIView animateWithDuration:0.35
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseIn | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ _indicatorView.alpha = 0.0f; }
                     completion:^(BOOL finished) {
                         if (!_indicatorShown) _indicatorView.hidden = YES;
                     }];
}

- (void)fs_scheduleIndicatorHide {
    if (_indicatorHideTimer != nil) {
        [_indicatorHideTimer invalidate];
        [_indicatorHideTimer release];
        _indicatorHideTimer = nil;
    }
    // 0 或负值 = 常驻显示，不启动计时
    if (gFSPrefs.indicatorHideSeconds <= 0.0f) return;

    NSTimer *timer = [[NSTimer alloc] initWithFireDate:[NSDate dateWithTimeIntervalSinceNow:gFSPrefs.indicatorHideSeconds]
                                               interval:0.0
                                                 target:self
                                               selector:@selector(fs_indicatorHideTimerFired:)
                                               userInfo:nil
                                                repeats:NO];
    _indicatorHideTimer = timer;
    [[NSRunLoop mainRunLoop] addTimer:timer forMode:NSRunLoopCommonModes];
}

- (void)fs_indicatorHideTimerFired:(NSTimer *)timer {
    if (timer != _indicatorHideTimer) return;
    [_indicatorHideTimer release];
    _indicatorHideTimer = nil;
    if (!_indicatorShown) return;
    [self fs_hideIndicatorAnimated];
}

// 手势区被触摸时“召唤”横条：淡入归来 + 重置自动隐藏计时。
// 自动隐藏只收走视觉提示，手势判定和这里完全无关——触摸动作本身就是开关。
- (void)peekIndicator {
    if (_indicatorView == nil) return;
    if (!gFSPrefs.enabled || !gFSPrefs.showIndicator) return;

    [self fs_scheduleIndicatorHide];
    if (_indicatorShown && !_indicatorView.hidden && _indicatorView.alpha > 0.995f) return;

    _indicatorShown = YES;
    _indicatorView.hidden = NO;
    [UIView animateWithDuration:0.25
                          delay:0.0
                        options:UIViewAnimationOptionCurveEaseOut | UIViewAnimationOptionBeginFromCurrentState
                     animations:^{ _indicatorView.alpha = 1.0f; }
                     completion:nil];
}

#pragma mark 状态变化

- (void)interfaceOrientationChanged {
    if (![NSThread isMainThread]) {
        [self performSelectorOnMainThread:@selector(interfaceOrientationChanged) withObject:nil waitUntilDone:NO];
        return;
    }
    FSReloadPrefs();
    [self updateIndicatorForOrientation:FSCurrentInterfaceOrientation()];
    [self fs_showIndicatorIfNeeded];   // 旋转时短暂重现横条，闲置后再次淡出
    [[FSCardSwitcherView sharedInstance] relayoutIfVisible];
}

- (void)preferencesChanged {
    if (![NSThread isMainThread]) {
        [self performSelectorOnMainThread:@selector(preferencesChanged) withObject:nil waitUntilDone:NO];
        return;
    }
    FSReloadPrefs();
    [self updateIndicatorForOrientation:FSCurrentInterfaceOrientation()];
    [self fs_showIndicatorIfNeeded];
}

#pragma mark hitTest 判定

- (BOOL)shouldInterceptPoint:(CGPoint)point inWindow:(UIWindow *)window {
    UIInterfaceOrientation orientation = FSCurrentInterfaceOrientation();

    // 即使手势被禁用也顺便把横条方向对齐
    [self updateIndicatorForOrientation:orientation];

    if (!gFSPrefs.enabled) return NO;
    // 注意：锁屏时也拦截——上滑手势在锁屏界面用于解锁（handleHomeGesture 里分流）
    if (FSAssistantVisible()) return NO;

    CGFloat height = FSKeyboardIsOnScreen() ? gFSPrefs.keyboardActivationHeight : gFSPrefs.activationHeight;
    CGRect rect = FSActivationRect(window.bounds.size, orientation, height);
    return CGRectContainsPoint(rect, point);
}

#pragma mark 手势动作

- (void)handleHomeGesture {
    if (!gFSPrefs.enabled) return;
    if (FSIsLocked()) {
        [self unlockDevice];
        return;
    }
    FSLog(@"home gesture");

    // 有前台 App 时（这条调用多半来自 App 进程转发的远程手势）：
    // Home 键是系统按键，始终由 SpringBoard 自己的事件循环处理 —— GSEvent 菜单键
    // 在任何前台状态下都可靠。FSLaunchApp(springboard) 只作为补充备份。
    NSString *top = FSTopAppIdentifier();
    if (top != nil) {
        FSLog(@"home gesture in app (%@) -> simulate home", top);
        FSSimulateHomeButton();
        FSLaunchApp(@"com.apple.springboard");
        return;
    }
    FSSimulateHomeButton();
}

/// 锁屏上滑解锁：iOS 6 走 SBAwayController，iOS 7+ 走 SBLockScreenManager。
/// 多候选动态尝试，全部失败只记日志不崩溃。设了密码的系统会转入密码输入，无法绕过密码。
- (void)unlockDevice {
    FSLog(@"unlock gesture");

    // 1. iOS 7+：SBLockScreenManager -unlockWithSound:
    Class lockMgr = objc_getClass("SBLockScreenManager");
    if (lockMgr != nil) {
        SEL shared = sel_registerName("sharedInstance");
        if ([(id)lockMgr respondsToSelector:shared]) {
            id inst = ((id (*)(id, SEL))objc_msgSend)((id)lockMgr, shared);
            SEL unlock = sel_registerName("unlockWithSound:");
            if (inst != nil && [inst respondsToSelector:unlock]) {
                FSLog(@"unlock via SBLockScreenManager");
                ((void (*)(id, SEL, BOOL))objc_msgSend)(inst, unlock, YES);
                return;
            }
        }
    }

    // 2. iOS 6：SBAwayController 候选方法依次尝试
    Class awayCls = objc_getClass("SBAwayController");
    SEL awayShared = sel_registerName("sharedAwayController");
    if (awayCls != nil && [(id)awayCls respondsToSelector:awayShared]) {
        id away = ((id (*)(id, SEL))objc_msgSend)((id)awayCls, awayShared);
        if (away != nil) {
            SEL unlockSound = sel_registerName("unlockWithSound:");
            if ([away respondsToSelector:unlockSound]) {
                FSLog(@"unlock via SBAwayController unlockWithSound:");
                ((void (*)(id, SEL, BOOL))objc_msgSend)(away, unlockSound, YES);
                return;
            }
            SEL unlockPlain = sel_registerName("unlock");
            if ([away respondsToSelector:unlockPlain]) {
                FSLog(@"unlock via SBAwayController unlock");
                ((void (*)(id, SEL))objc_msgSend)(away, unlockPlain);
                return;
            }
            SEL dismiss = sel_registerName("dismissAnimated:");
            if ([away respondsToSelector:dismiss]) {
                FSLog(@"unlock via SBAwayController dismissAnimated:");
                ((void (*)(id, SEL, BOOL))objc_msgSend)(away, dismiss, NO);
                return;
            }
        }
    }

    FSLog(@"no unlock API available on this firmware");
}

- (void)handleSwitcherGesture {
    if (!gFSPrefs.enabled) return;
    if (FSIsLocked() || FSAssistantVisible()) return;

    FSLog(@"switcher gesture");
    if (gFSPrefs.vibrateOnSwitcher) {
        AudioServicesPlaySystemSound(kSystemSoundID_Vibrate);
    }

    FSCardSwitcherView *switcher = [FSCardSwitcherView sharedInstance];
    if ([switcher isVisible]) {
        [switcher hideAnimated:YES];
        return;
    }

    // App 在前台（本地手势触发不到这里，多半是 App 进程转发的远程动作）：
    // 卡片 UI 住在 SpringBoard 的悬浮窗里，触摸只在 SpringBoard 前台时才收得到，
    // 所以必须先把 App 退回桌面，确认回到桌面后再弹出卡片。
    if (FSTopAppIdentifier() != nil) {
        FSLog(@"switcher gesture in app -> back to springboard first");
        FSSimulateHomeButton();
        FSLaunchApp(@"com.apple.springboard");
        [self performSelector:@selector(fs_showSwitcherAfterAppExit) withObject:nil afterDelay:0.45f];
        return;
    }

    [switcher showAnimated:YES];
}

/// 退桌面动画结束后检查：还在 App 里就再补一次 Home；回到桌面了就把卡片弹出来。
- (void)fs_showSwitcherAfterAppExit {
    if (FSTopAppIdentifier() != nil) {
        FSLog(@"still in app after home, pressing home again");
        FSSimulateHomeButton();
        [self performSelector:@selector(toggleCardSwitcher) withObject:nil afterDelay:0.40f];
        return;
    }
    FSCardSwitcherView *switcher = [FSCardSwitcherView sharedInstance];
    if (![switcher isVisible]) {
        [switcher showAnimated:YES];
    }
}

- (void)handleAppSwitchGestureTowardsPrevious {
    [self handleAppSwitchGesture:YES];
}

- (void)handleAppSwitchGestureTowardsNext {
    [self handleAppSwitchGesture:NO];
}

- (void)toggleCardSwitcher {
    FSCardSwitcherView *switcher = [FSCardSwitcherView sharedInstance];
    if ([switcher isVisible]) {
        [switcher hideAnimated:YES];
    } else {
        [switcher showAnimated:YES];
    }
}

- (UIWindow *)gestureWindow {
    return _window;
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

    if (!FSActivateApp(target)) {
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

#pragma mark - App 进程内的手势识别（iOS 5+ 触摸直达前台 App，SpringBoard 收不到）

BOOL FSIsSpringBoardProcess(void) {
    return objc_getClass("SBApplicationController") != nil;
}

// App 端手势动作 → Darwin 通知名（SpringBoard 端 FSActionCallback 接收执行）
typedef enum {
    kFSActionHome = 0,
    kFSActionSwitcher,
    kFSActionPrev,
    kFSActionNext,
} FSRemoteAction;

static void FSAppPostAction(FSRemoteAction action) {
    CFStringRef name = CFSTR("com.zhf.fsgesture.act.home");
    switch (action) {
        case kFSActionSwitcher: name = CFSTR("com.zhf.fsgesture.act.switcher"); break;
        case kFSActionPrev:     name = CFSTR("com.zhf.fsgesture.act.prev");     break;
        case kFSActionNext:     name = CFSTR("com.zhf.fsgesture.act.next");     break;
        default: break;
    }
    FSLog(@"app-side gesture -> %@", (id)name);
    CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                         name, NULL, NULL, YES);
}

// 追踪状态（同一时间最多一条触摸序列）
static BOOL             gAppTracking  = NO;
static BOOL             gAppConsumed  = NO;
static BOOL             gAppAborted   = NO;
static UITouch         *gAppTouch     = nil;
static CGPoint          gAppStart;
static CFAbsoluteTime   gAppStartT    = 0.0;
static CGFloat          gAppProgress  = 0.0f;
static CGFloat          gAppLateral   = 0.0f;
static CGPoint          gAppHoldAnchor;
static CFRunLoopTimerRef gAppHoldTimer = NULL;

static void FSAppCancelHoldTimer(void) {
    if (gAppHoldTimer != NULL) {
        CFRunLoopTimerInvalidate(gAppHoldTimer);
        CFRelease(gAppHoldTimer);
        gAppHoldTimer = NULL;
    }
}

static void FSAppResetTracking(void) {
    FSAppCancelHoldTimer();
    if (gAppTouch != nil) {
        [gAppTouch release];
        gAppTouch = nil;
    }
    gAppTracking = NO;
    gAppConsumed = NO;
    gAppAborted  = NO;
    gAppProgress = 0.0f;
    gAppLateral  = 0.0f;
}

static void FSAppHoldFired(CFRunLoopTimerRef timer, void *info) {
    FSAppCancelHoldTimer();
    if (!gAppTracking || gAppConsumed || gAppAborted) return;
    if (gAppProgress < gFSPrefs.holdMinProgress) return;
    // 正在横向滑（切应用）时停住，不应该误触发多任务
    if (fabs(gAppLateral) > fabs(gAppProgress) * 1.4 + 6.0) return;
    gAppConsumed = YES;
    FSAppPostAction(kFSActionSwitcher);
}

static void FSAppScheduleHoldTimer(void) {
    FSAppCancelHoldTimer();
    if (!gAppTracking || gAppConsumed || gAppAborted) return;

    CFAbsoluteTime fire = CFAbsoluteTimeGetCurrent() + gFSPrefs.holdDelay;
    CFRunLoopTimerContext ctx = {0, NULL, NULL, NULL, NULL};
    CFRunLoopTimerRef timer = CFRunLoopTimerCreate(kCFAllocatorDefault,
                                                   fire, 0.0, 0, 0,
                                                   FSAppHoldFired, &ctx);
    if (timer == NULL) return;
    gAppHoldTimer = timer;
    CFRunLoopAddTimer(CFRunLoopGetMain(), timer, kCFRunLoopCommonModes);
}

BOOL FSAppHandleSendEvent(UIWindow *window, UIEvent *event) {
    if (window == nil || event == nil) return NO;

    @try {
        NSSet *all = [event allTouches];
        if ([all count] == 0) return NO;

        // —— 看门狗：一次手势不可能超过 2 秒 ——
        // 如果上一次追踪的"结束/取消"事件丢了（最典型：App 内上滑停顿呼卡片，
        // SpringBoard 立刻把 App 退到后台，手指还按着 —— 该触摸的 Ended
        // 永远送不到本进程），不清理的话 gAppTracking 会永远是 YES，
        // 之后本 App 的每一次触摸都被吞掉，点哪都没反应 —— 就是"死机"。
        if (gAppTracking && (CFAbsoluteTimeGetCurrent() - gAppStartT > 2.0)) {
            FSLog(@"app-side tracking watchdog fired - reset");
            FSAppResetTracking();
        }

        // 追踪中：确认之前追踪的触摸还活着（仍在当前事件里、且状态是按下或移动）。
        // 不在了就立刻复位，按全新事件重新判断 —— 绝不能让状态卡死。
        if (gAppTracking) {
            BOOL alive = NO;
            if (gAppTouch != nil && [all containsObject:gAppTouch]) {
                UITouchPhase p = [gAppTouch phase];
                alive = (p == UITouchPhaseBegan || p == UITouchPhaseMoved || p == UITouchPhaseStationary);
            }
            if (!alive) {
                FSLog(@"app-side tracked touch vanished - reset");
                FSAppResetTracking();
            }
        }

        if (!gAppTracking) {
            // 只认“单指落在底部手势区”的 began，其余原样放行给 App
            if ([all count] != 1) return NO;
            UITouch *touch = [all anyObject];
            if ([touch phase] != UITouchPhaseBegan) return NO;

            FSReloadPrefs();   // 手势开始时刷新配置，App 里改完 plist 也热生效
            if (!gFSPrefs.enabled) return NO;

            CGPoint p = [touch locationInView:window];
            CGFloat h = FSKeyboardIsOnScreen() ? gFSPrefs.keyboardActivationHeight
                                               : gFSPrefs.activationHeight;
            CGRect rect = FSActivationRect(window.bounds.size,
                                           FSCurrentInterfaceOrientation(), h);
            if (!CGRectContainsPoint(rect, p)) return NO;

            // 启动追踪：吞掉这整条触摸序列（iPhone X 语义：手势区触摸优先给系统）
            gAppTracking  = YES;
            gAppTouch     = [touch retain];
            gAppStart     = p;
            gAppHoldAnchor = p;
            gAppStartT    = CFAbsoluteTimeGetCurrent();
            gAppProgress  = 0.0f;
            gAppLateral   = 0.0f;
            gAppConsumed  = NO;
            gAppAborted   = NO;
            FSAppScheduleHoldTimer();

            // 让 SpringBoard 把底部横条淡入请回来（横条住在 SpringBoard 的悬浮窗里，
            // App 进程碰不到它；不通知的话在 App 里横条隐藏后就永远不再出现）。
            CFNotificationCenterPostNotification(CFNotificationCenterGetDarwinNotifyCenter(),
                                                 CFSTR("com.zhf.fsgesture.act.peek"),
                                                 NULL, NULL, YES);

            FSLog(@"app-side tracking began");
            return YES;
        }

        // 追踪期间：吞掉属于本手势序列的事件（含第二条手指的新事件，避免误触 App）
        UITouch *touch = gAppTouch;
        if (touch != nil && [all containsObject:touch]) {
            UITouchPhase phase = [touch phase];
            if (phase == UITouchPhaseMoved) {
                CGPoint p = [touch locationInView:window];
                FSGeo geo = FSGeoForOrientation(FSCurrentInterfaceOrientation());
                CGFloat dx = p.x - gAppStart.x;
                CGFloat dy = p.y - gAppStart.y;
                gAppProgress = dx * geo.up.x + dy * geo.up.y;
                gAppLateral  = dx * geo.right.x + dy * geo.right.y;

                // 手指停住后计时：离开锚点超过容差就重新计时
                if (fabs(p.x - gAppHoldAnchor.x) > gFSPrefs.holdTolerance ||
                    fabs(p.y - gAppHoldAnchor.y) > gFSPrefs.holdTolerance) {
                    gAppHoldAnchor = p;
                    FSAppScheduleHoldTimer();
                }
            } else if (phase == UITouchPhaseEnded || phase == UITouchPhaseCancelled) {
                BOOL wasConsumed = gAppConsumed;
                BOOL cancelled   = (phase == UITouchPhaseCancelled);
                CGFloat progress = gAppProgress;
                CGFloat lateral  = gAppLateral;
                CFAbsoluteTime elapsed = CFAbsoluteTimeGetCurrent() - gAppStartT;
                FSAppResetTracking();
                if (cancelled || wasConsumed) return YES;

                CGFloat absLateral  = fabsf(lateral);
                CGFloat absProgress = fabsf(progress);

                BOOL horizontal = (absLateral >= gFSPrefs.switchDistance) &&
                                  (absLateral >= absProgress * 1.4f + 6.0f);
                BOOL home = (progress >= gFSPrefs.homeDistance) &&
                            (absProgress > absLateral);

                // 快速甩动（flick）：时间短、位移小也触发
                BOOL isFlick = (elapsed <= gFSPrefs.flickTime);
                if (!horizontal && isFlick &&
                    absLateral >= gFSPrefs.flickDistance &&
                    absLateral > absProgress + 4.0f) {
                    horizontal = YES;
                }
                if (!home && !horizontal && isFlick &&
                    progress >= gFSPrefs.flickDistance &&
                    absProgress > absLateral) {
                    home = YES;
                }

                if (home) {
                    FSAppPostAction(kFSActionHome);
                } else if (horizontal) {
                    FSAppPostAction(lateral > 0.0f ? kFSActionPrev : kFSActionNext);
                }
                // 未达阈值：手势放弃（手势区内的轻点不回传给 App，避免误触底部控件）
            }
        }
        return YES;
    } @catch (id exception) {
        // 出了任何异常：复位状态并把事件放行，绝不影响 App 正常使用
        FSLog(@"app-side handler exception - reset");
        FSAppResetTracking();
        return NO;
    }
}

// SpringBoard 端：App 进程转发来的手势动作在这里落地执行
static void FSActionCallback(CFNotificationCenterRef center,
                             void *observer,
                             CFStringRef name,
                             const void *object,
                             CFDictionaryRef userInfo) {
    FSGestureController *controller = [FSGestureController sharedInstance];
    SEL sel = NULL;
    if (CFStringCompare(name, CFSTR("com.zhf.fsgesture.act.home"), 0) == 0) {
        sel = @selector(handleHomeGesture);
    } else if (CFStringCompare(name, CFSTR("com.zhf.fsgesture.act.switcher"), 0) == 0) {
        sel = @selector(handleSwitcherGesture);
    } else if (CFStringCompare(name, CFSTR("com.zhf.fsgesture.act.prev"), 0) == 0) {
        sel = @selector(handleAppSwitchGestureTowardsPrevious);
    } else if (CFStringCompare(name, CFSTR("com.zhf.fsgesture.act.next"), 0) == 0) {
        sel = @selector(handleAppSwitchGestureTowardsNext);
    } else if (CFStringCompare(name, CFSTR("com.zhf.fsgesture.act.peek"), 0) == 0) {
        sel = @selector(peekIndicator);
    }
    if (sel == NULL) return;
    FSLog(@"remote action received");
    [controller performSelectorOnMainThread:sel withObject:nil waitUntilDone:NO];
}

void FSRegisterActionObservers(void) {
    CFNotificationCenterRef darwin = CFNotificationCenterGetDarwinNotifyCenter();
    CFNotificationCenterAddObserver(darwin, NULL, FSActionCallback,
                                    CFSTR("com.zhf.fsgesture.act.home"), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(darwin, NULL, FSActionCallback,
                                    CFSTR("com.zhf.fsgesture.act.switcher"), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(darwin, NULL, FSActionCallback,
                                    CFSTR("com.zhf.fsgesture.act.prev"), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(darwin, NULL, FSActionCallback,
                                    CFSTR("com.zhf.fsgesture.act.next"), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
    CFNotificationCenterAddObserver(darwin, NULL, FSActionCallback,
                                    CFSTR("com.zhf.fsgesture.act.peek"), NULL,
                                    CFNotificationSuspensionBehaviorDeliverImmediately);
}
