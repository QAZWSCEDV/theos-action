#import <UIKit/UIKit.h>
#import <substrate.h>

static BOOL gApplying = NO;

static BOOL sbContains(NSString *s, NSString *needle) {
    if (!s || !needle) return NO;
    return [s rangeOfString:needle options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static void sbApplyLeftLayout(id barObj) {
    if (!barObj || gApplying) return;
    if (![barObj isKindOfClass:[UIView class]]) return;

    gApplying = YES;
    UIView *bar = (UIView *)barObj;

    @try {
        UIView *timeView = nil;
        UIView *carrierView = nil;
        UIView *signalView = nil;
        UIView *wifiView = nil;

        for (UIView *v in [bar subviews]) {
            NSString *cn = NSStringFromClass([v class]);
            if (sbContains(cn, @"Time")) timeView = v;
            else if (sbContains(cn, @"Carrier") || sbContains(cn, @"Operator") || sbContains(cn, @"Service")) carrierView = v;
            else if (sbContains(cn, @"Signal")) signalView = v;
            else if (sbContains(cn, @"Wifi") || sbContains(cn, @"WiFi") || sbContains(cn, @"DataNetwork")) wifiView = v;
        }

        if (!timeView) {
            @try {
                id t = [bar valueForKey:@"_timeItemView"];
                if ([t isKindOfClass:[UIView class]]) timeView = (UIView *)t;
            } @catch (NSException *e) {}
        }

        if (carrierView) carrierView.hidden = YES;
        if (!timeView) return;

        CGRect tf = timeView.frame;
        if (fabs(tf.origin.x - 5.0) > 0.5) {
            tf.origin.x = 5.0;
            timeView.frame = tf;
        }

        CGFloat nextX = tf.origin.x + tf.size.width + 4.0;
        if (signalView && !signalView.hidden) {
            CGRect sf = signalView.frame;
            if (fabs(sf.origin.x - nextX) > 0.5) {
                sf.origin.x = nextX;
                signalView.frame = sf;
            }
            nextX = sf.origin.x + sf.size.width + 2.0;
        }
        if (wifiView && !wifiView.hidden) {
            CGRect wf = wifiView.frame;
            if (fabs(wf.origin.x - nextX) > 0.5) {
                wf.origin.x = nextX;
                wifiView.frame = wf;
            }
        }
    } @catch (NSException *e) {}

    gApplying = NO;
}

%hook UIStatusBar
- (void)layoutSubviews {
    %orig;
    sbApplyLeftLayout(self);
}
%end
