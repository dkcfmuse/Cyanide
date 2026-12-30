//
//  dakoubar.m
//  DakouBar (大口浮条) — see dakoubar.h. AGPL-3.0 (Cyanide fork).
//  Author: 大口吃饭 (Douyin @大口吃饭网络).
//
//  Design notes:
//  - Host app samples time + interface traffic counters (getifaddrs diff),
//    formats one line, and writes it into a UILabel inside a dedicated
//    UIWindow created in SpringBoard via the RemoteCall bridge
//    (remote_objc.h). Same overlay pattern as StatBar, own implementation.
//  - FPS: measured with a host CADisplayLink while Cyanide is foregrounded;
//    when the host is backgrounded the link pauses, so we fall back to
//    UIScreen.maximumFramesPerSecond (the panel cap, e.g. 120/60). This is
//    a known limitation, not a live SpringBoard frame rate.
//  - Positioned just below the Dynamic Island / status-bar pill area so it
//    can coexist with StatBar.
//  - Cleanup: dakoubar_stop_in_session hides the window and clears the
//    associated-object reference; forget_remote_state drops cached pointers.
//

#import "dakoubar.h"
#import "remote_objc.h"
#import "../TaskRop/RemoteCall.h"

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <QuartzCore/QuartzCore.h>
#import <ifaddrs.h>
#import <math.h>
#import <net/if.h>
#import <net/if_dl.h>
#import <stdio.h>
#import <string.h>
#import <time.h>
#import <unistd.h>

static const uint64_t kDakouBarTag = 99422;
static const double kDakouBarWinH = 20.0;
static const double kDakouBarWidth = 310.0;
static const double kDakouBarFontPt = 12.0;
static const double kDakouBarWinLevel = 999998.0;

static uint64_t gWin = 0;
static uint64_t gLabel = 0;
static uint64_t gTick = 0;

// ---- host-side sampling -------------------------------------------------

static double dakou_now(void) {
    struct timespec ts;
    if (clock_gettime(CLOCK_MONOTONIC, &ts) != 0) return 0.0;
    return (double)ts.tv_sec + (double)ts.tv_nsec / 1e9;
}

static bool dakou_net_totals(uint64_t *inB, uint64_t *outB) {
    *inB = 0; *outB = 0;
    struct ifaddrs *head = NULL;
    if (getifaddrs(&head) != 0) return false;
    for (struct ifaddrs *ifa = head; ifa; ifa = ifa->ifa_next) {
        if (!ifa->ifa_addr || !ifa->ifa_data || !ifa->ifa_name) continue;
        if (ifa->ifa_addr->sa_family != AF_LINK) continue;
        if (ifa->ifa_flags & IFF_LOOPBACK) continue;
        if (strncmp(ifa->ifa_name, "lo", 2) == 0) continue;
        const struct if_data *d = (const struct if_data *)ifa->ifa_data;
        *inB += (uint64_t)d->ifi_ibytes;
        *outB += (uint64_t)d->ifi_obytes;
    }
    freeifaddrs(head);
    return true;
}

static void dakou_net_kbps(double *downKB, double *upKB) {
    static bool havePrev = false;
    static uint64_t prevIn = 0, prevOut = 0;
    static double prevT = 0.0;
    *downKB = 0.0; *upKB = 0.0;
    uint64_t inB = 0, outB = 0;
    double now = dakou_now();
    if (now <= 0.0 || !dakou_net_totals(&inB, &outB)) return;
    if (havePrev && now > prevT) {
        double dt = now - prevT;
        if (inB >= prevIn)  *downKB = ((double)(inB - prevIn) / dt) / 1024.0;
        if (outB >= prevOut) *upKB  = ((double)(outB - prevOut) / dt) / 1024.0;
    }
    prevIn = inB; prevOut = outB; prevT = now; havePrev = true;
}

static NSString *dakou_fmt_rate(double kb) {
    if (!isfinite(kb) || kb < 0.0) kb = 0.0;
    if (kb < 1024.0) return [NSString stringWithFormat:@"%.0fKB", kb];
    return [NSString stringWithFormat:@"%.1fMB", kb / 1024.0];
}

// Host CADisplayLink FPS measurement (foreground only).
@interface DakouFPSMeter : NSObject
@property (nonatomic, strong) CADisplayLink *link;
@property (nonatomic, assign) double fps;
@property (nonatomic, assign) CFTimeInterval lastTs;
@property (nonatomic, assign) NSInteger frames;
@end
@implementation DakouFPSMeter
- (void)start {
    if (self.link) return;
    self.link = [CADisplayLink displayLinkWithTarget:self selector:@selector(tick:)];
    if (@available(iOS 15.0, *)) {
        self.link.preferredFrameRateRange = CAFrameRateRangeMake(30, 120, 120);
    }
    [self.link addToRunLoop:NSRunLoop.mainRunLoop forMode:NSRunLoopCommonModes];
}
- (void)tick:(CADisplayLink *)link {
    if (self.lastTs == 0) { self.lastTs = link.timestamp; return; }
    self.frames++;
    double dt = link.timestamp - self.lastTs;
    if (dt >= 0.5) {
        self.fps = self.frames / dt;
        self.frames = 0;
        self.lastTs = link.timestamp;
    }
}
@end

static double dakou_fps(void) {
    static DakouFPSMeter *meter = nil;
    if (!meter) {
        meter = [DakouFPSMeter new];
        dispatch_async(dispatch_get_main_queue(), ^{ [meter start]; });
    }
    if (meter.fps > 1.0 && UIApplication.sharedApplication.applicationState == UIApplicationStateActive) {
        return meter.fps;
    }
    return (double)UIScreen.mainScreen.maximumFramesPerSecond;
}

static NSString *dakou_build_text(bool showFPS, bool showTime, bool showNet) {
    NSMutableArray<NSString *> *parts = [NSMutableArray array];
    if (showFPS) {
        [parts addObject:[NSString stringWithFormat:@"%.0f FPS", dakou_fps()]];
    }
    if (showTime) {
        NSDateFormatter *fmt = [NSDateFormatter new];
        fmt.dateFormat = @"HH:mm:ss";
        [parts addObject:[fmt stringFromDate:[NSDate date]]];
    }
    if (showNet) {
        double down = 0.0, up = 0.0;
        dakou_net_kbps(&down, &up);
        [parts addObject:[NSString stringWithFormat:@"\u2193%@ \u2191%@",
                          dakou_fmt_rate(down), dakou_fmt_rate(up)]];
    }
    return parts.count ? [parts componentsJoinedByString:@"  "] : @"大口浮条";
}

// ---- remote overlay -----------------------------------------------------

typedef struct { double x, y, width, height; } DakouRect;

static bool dakou_send_rect(uint64_t obj, const char *sel,
                            double x, double y, double w, double h) {
    if (!r_is_objc_ptr(obj)) return false;
    DakouRect rect = { x, y, w, h };
    r_msg2_main_raw(obj, sel, &rect, sizeof(rect), NULL, 0, NULL, 0, NULL, 0);
    usleep(20000);
    return true;
}

static bool dakou_send_double(uint64_t obj, const char *sel, double v) {
    if (!r_is_objc_ptr(obj)) return false;
    r_msg2_main_raw(obj, sel, &v, sizeof(v), NULL, 0, NULL, 0, NULL, 0);
    usleep(20000);
    return true;
}

static uint64_t dakou_remote_nsstring(const char *cstr) {
    if (!cstr) cstr = "";
    uint64_t buf = r_alloc_str(cstr);
    if (!buf) return 0;
    uint64_t cls = r_class("NSString");
    uint64_t allocSel = r_sel("alloc");
    uint64_t initSel = r_sel("initWithUTF8String:");
    uint64_t ns = 0;
    if (r_is_objc_ptr(cls) && allocSel && initSel) {
        uint64_t allocated = r_msg(cls, allocSel, 0, 0, 0, 0);
        if (r_is_objc_ptr(allocated)) ns = r_msg(allocated, initSel, buf, 0, 0, 0);
    }
    r_free(buf);
    return ns;
}

static void dakou_release(uint64_t obj) {
    if (r_is_objc_ptr(obj)) {
        r_dlsym_call(R_TIMEOUT, "CFRelease", obj, 0, 0, 0, 0, 0, 0, 0);
    }
}

static void dakou_layout(uint64_t win, uint64_t label) {
    CGRect bounds = UIScreen.mainScreen.bounds;
    double screenW = bounds.size.width > 100.0 ? bounds.size.width : 390.0;
    double width = fmin(kDakouBarWidth, screenW - 16.0);
    double x = floor((screenW - width) / 2.0);
    // Below the status-bar / Dynamic Island pill so StatBar can coexist.
    double topArea = 59.0;
    double longSide = fmax(bounds.size.width, bounds.size.height);
    double shortSide = fmin(bounds.size.width, bounds.size.height);
    if (longSide >= 852.0 && shortSide >= 390.0) topArea = 59.0;
    else if (longSide >= 844.0) topArea = 47.0;
    else if (longSide >= 812.0) topArea = 44.0;
    else topArea = 20.0;
    double y = topArea + 4.0;

    dakou_send_rect(win, "setFrame:", x, y, width, kDakouBarWinH);
    dakou_send_double(win, "setWindowLevel:", kDakouBarWinLevel);
    r_msg2_main(win, "setUserInteractionEnabled:", 0, 0, 0, 0);
    if (r_is_objc_ptr(label)) {
        dakou_send_rect(label, "setFrame:", 0.0, 0.0, width, kDakouBarWinH);
        uint64_t UIFont = r_class("UIFont");
        if (r_is_objc_ptr(UIFont)) {
            double size = kDakouBarFontPt, weight = 0.0;
            uint64_t font = r_msg2_main_raw(UIFont, "monospacedDigitSystemFontOfSize:weight:",
                                            &size, sizeof(size), &weight, sizeof(weight),
                                            NULL, 0, NULL, 0);
            if (r_is_objc_ptr(font)) r_msg2_main(label, "setFont:", font, 0, 0, 0);
        }
        uint64_t layer = r_msg2_main(label, "layer", 0, 0, 0, 0);
        if (r_is_objc_ptr(layer)) {
            dakou_send_double(layer, "setCornerRadius:", kDakouBarWinH / 2.0);
            r_msg2_main(layer, "setMasksToBounds:", 1, 0, 0, 0);
        }
    }
}

static bool dakou_install(NSString *text) {
    uint64_t textObj = dakou_remote_nsstring(text.UTF8String ?: "");
    if (!r_is_objc_ptr(textObj)) return false;

    if (r_is_objc_ptr(gWin) && r_is_objc_ptr(gLabel)) {
        r_msg2_main(gLabel, "setText:", textObj, 0, 0, 0);
        dakou_layout(gWin, gLabel);
        dakou_release(textObj);
        return true;
    }

    uint64_t UIApplicationCls = r_class("UIApplication");
    uint64_t app = r_is_objc_ptr(UIApplicationCls)
        ? r_msg2_main(UIApplicationCls, "sharedApplication", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(app)) { dakou_release(textObj); return false; }

    uint64_t assocKey = r_sel("darkswordDakouBarOverlayWindow");
    if (!assocKey) { dakou_release(textObj); return false; }

    uint64_t cachedWin = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                      app, assocKey, 0, 0, 0, 0, 0, 0);
    if (r_is_objc_ptr(cachedWin)) {
        uint64_t cachedLabel = r_msg2_main(cachedWin, "viewWithTag:", kDakouBarTag, 0, 0, 0);
        if (r_is_objc_ptr(cachedLabel)) {
            gWin = cachedWin; gLabel = cachedLabel;
            r_msg2_main(cachedLabel, "setText:", textObj, 0, 0, 0);
            dakou_layout(cachedWin, cachedLabel);
            r_msg2_main(cachedWin, "setHidden:", 0, 0, 0, 0);
            dakou_release(textObj);
            return true;
        }
        r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject", app, assocKey, 0, 1, 0, 0, 0, 0);
    }

    uint64_t keyWin = r_msg2_main(app, "keyWindow", 0, 0, 0, 0);
    if (!r_is_objc_ptr(keyWin)) {
        uint64_t windows = r_msg2_main(app, "windows", 0, 0, 0, 0);
        uint64_t count = r_is_objc_ptr(windows) ? r_msg2_main(windows, "count", 0, 0, 0, 0) : 0;
        if (count > 0 && count < 64) keyWin = r_msg2_main(windows, "objectAtIndex:", 0, 0, 0, 0);
    }
    uint64_t scene = r_is_objc_ptr(keyWin) ? r_msg2_main(keyWin, "windowScene", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(scene)) { dakou_release(textObj); return false; }

    uint64_t UIWindowCls = r_class("UIWindow");
    uint64_t winAlloc = r_is_objc_ptr(UIWindowCls) ? r_msg2_main(UIWindowCls, "alloc", 0, 0, 0, 0) : 0;
    uint64_t win = r_is_objc_ptr(winAlloc)
        ? r_msg2_main(winAlloc, "initWithWindowScene:", scene, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(win)) { dakou_release(textObj); return false; }

    uint64_t UIColorCls = r_class("UIColor");
    if (r_is_objc_ptr(UIColorCls)) {
        uint64_t clear = r_msg2_main(UIColorCls, "clearColor", 0, 0, 0, 0);
        if (r_is_objc_ptr(clear)) r_msg2_main(win, "setBackgroundColor:", clear, 0, 0, 0);
    }

    uint64_t UILabelCls = r_class("UILabel");
    uint64_t labelAlloc = r_is_objc_ptr(UILabelCls) ? r_msg2_main(UILabelCls, "alloc", 0, 0, 0, 0) : 0;
    uint64_t label = r_is_objc_ptr(labelAlloc) ? r_msg2_main(labelAlloc, "init", 0, 0, 0, 0) : 0;
    if (!r_is_objc_ptr(label)) { dakou_release(textObj); return false; }

    r_msg2_main(label, "setText:", textObj, 0, 0, 0);
    r_msg2_main(label, "setTag:", kDakouBarTag, 0, 0, 0);
    r_msg2_main(label, "setTextAlignment:", 1, 0, 0, 0);
    r_msg2_main(label, "setNumberOfLines:", 1, 0, 0, 0);
    if (r_is_objc_ptr(UIColorCls)) {
        uint64_t black = r_msg2_main(UIColorCls, "blackColor", 0, 0, 0, 0);
        uint64_t white = r_msg2_main(UIColorCls, "whiteColor", 0, 0, 0, 0);
        if (r_is_objc_ptr(black)) r_msg2_main(label, "setBackgroundColor:", black, 0, 0, 0);
        if (r_is_objc_ptr(white)) r_msg2_main(label, "setTextColor:", white, 0, 0, 0);
    }

    dakou_layout(win, label);
    r_msg2_main(win, "addSubview:", label, 0, 0, 0);
    r_msg2_main(win, "setHidden:", 0, 0, 0, 0);
    r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject", app, assocKey, win, 1, 0, 0, 0, 0);
    gWin = win; gLabel = label;
    dakou_release(textObj);
    if (gTick == 1) printf("[DAKOUBAR] overlay installed\n");
    return true;
}

bool dakoubar_stop_in_session(void) {
    uint64_t UIApplicationCls = r_class("UIApplication");
    if (!r_is_objc_ptr(UIApplicationCls)) return false;
    uint64_t app = r_msg2_main(UIApplicationCls, "sharedApplication", 0, 0, 0, 0);
    if (!r_is_objc_ptr(app)) return false;
    uint64_t assocKey = r_sel("darkswordDakouBarOverlayWindow");
    if (!assocKey) return false;
    uint64_t win = r_dlsym_call(R_TIMEOUT, "objc_getAssociatedObject",
                                app, assocKey, 0, 0, 0, 0, 0, 0);
    if (r_is_objc_ptr(win)) {
        r_msg2_main(win, "setHidden:", 1, 0, 0, 0);
        r_dlsym_call(R_TIMEOUT, "objc_setAssociatedObject", app, assocKey, 0, 1, 0, 0, 0, 0);
    }
    gWin = 0; gLabel = 0;
    printf("[DAKOUBAR] overlay stopped\n");
    return true;
}

void dakoubar_forget_remote_state(void) {
    gWin = 0; gLabel = 0; gTick = 0;
    printf("[DAKOUBAR] forgot remote overlay state\n");
}

bool dakoubar_apply_in_session(bool showFPS, bool showTime, bool showNet) {
    gTick++;
    NSString *text = dakou_build_text(showFPS, showTime, showNet);
    if (gTick == 1) printf("[DAKOUBAR] entry text='%s'\n", text.UTF8String);
    return dakou_install(text);
}

bool dakoubar_apply(bool showFPS, bool showTime, bool showNet) {
    if (init_remote_call("SpringBoard", false) != 0) {
        printf("[DAKOUBAR] init_remote_call(SpringBoard) failed\n");
        return false;
    }
    bool ok = dakoubar_apply_in_session(showFPS, showTime, showNet);
    destroy_remote_call();
    return ok;
}
