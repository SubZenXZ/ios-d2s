// SPDX-License-Identifier: BSD-2-Clause
// d2s-springboard: SpringBoard enhancements for Galaxy Note 10+ (iPhone10,3 / iOS 16.7.16)
//   - Wallpaper placeholder behind/over PosterBoard black remote views (b2l-springboard.m)
//   - Drop arm64e capability check on CCSModuleMetadata so Control Center loads all modules
//   - Raise SpringBoard animation frame-rate caps (<60 -> 60 fps, Jesvi-iOS inject_sb.c)
//   - Plain vibrancy mode when software CoreAnimation is active (BSUIVibrancyEffectViewDisabled)
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <mach-o/dyld.h>
#include <stdio.h>
#include <math.h>
#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <errno.h>
#include <sys/sysctl.h>
#include <unistd.h>

#define B2L_FORCE_WALLPAPER 0
static const NSInteger kB2LTag = 0x42324c42;
static unsigned rounds;
static FILE *b2l_logfile;

static void b2l_log(NSString *s)
{
    if (!b2l_logfile) b2l_logfile = fopen("/private/var/mobile/Library/Logs/b2l-springboard.log", "a");
    if (b2l_logfile) { fprintf(b2l_logfile, "%s\n", s.UTF8String); fflush(b2l_logfile); }
}

static BOOL wants_placeholder(UIWindow *w)
{
    NSString *n = NSStringFromClass([w class]);
    NSString *r = w.rootViewController ? NSStringFromClass([w.rootViewController class]) : @"";
    return [n rangeOfString:@"Wallpaper" options:NSCaseInsensitiveSearch].location != NSNotFound ||
           [r rangeOfString:@"Wallpaper" options:NSCaseInsensitiveSearch].location != NSNotFound;
}

static UIImage *b2l_owner_wallpaper(void)
{
    Dl_info info;
    unsigned long size = 0;
    if (!dladdr((const void *)&b2l_owner_wallpaper, &info) || !info.dli_fbase) return nil;
    uint8_t *data = getsectiondata((const struct mach_header_64 *)info.dli_fbase, "__DATA", "__b2l_wall", &size);
    if (!data || size < 1024) return nil;
    UIImage *jpeg = [UIImage imageWithData:[NSData dataWithBytesNoCopy:data length:size freeWhenDone:NO]];
    UIImage *img = nil;
    if (jpeg) {
        CGSize screen = UIScreen.mainScreen.bounds.size;
        UIGraphicsImageRendererFormat *f = [UIGraphicsImageRendererFormat preferredFormat];
        f.opaque = YES;
        f.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
        UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:screen format:f];
        img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            (void)ctx;
            CGSize js = jpeg.size;
            CGFloat k = MAX(screen.width / js.width, screen.height / js.height);
            CGSize d = CGSizeMake(js.width * k, js.height * k);
            [jpeg drawInRect:CGRectMake((screen.width - d.width) / 2, (screen.height - d.height) / 2, d.width, d.height)];
        }];
    }
    return img;
}

static UIImage *b2l_wallpaper(CGSize size)
{
    static UIImage *img;
    if (img) return img;
    img = b2l_owner_wallpaper();
    if (img) return img;
    if (size.width < 1 || size.height < 1) size = UIScreen.mainScreen.bounds.size;
    UIGraphicsImageRendererFormat *f = [UIGraphicsImageRendererFormat preferredFormat];
    f.opaque = YES;
    f.preferredRange = UIGraphicsImageRendererFormatRangeStandard;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:size format:f];
    img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef c = ctx.CGContext;
        CGFloat W = size.width, H = size.height;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat comps[] = { 0.13, 0.05, 0.32, 1,   0.04, 0.30, 0.50, 1,   0.93, 0.42, 0.22, 1 };
        CGFloat locs[] = { 0, 0.55, 1 };
        CGGradientRef g = CGGradientCreateWithColorComponents(cs, comps, locs, 3);
        CGContextDrawLinearGradient(c, g, CGPointMake(0, 0), CGPointMake(W, H), 0);
        CGGradientRelease(g);
        const CGFloat blobs[][6] = {
            { 0.18, 0.12, 0.55, 1.00, 0.22, 0.55 }, { 0.88, 0.30, 0.45, 0.15, 0.90, 0.70 },
            { 0.25, 0.62, 0.55, 0.55, 0.30, 1.00 }, { 0.80, 0.86, 0.50, 1.00, 0.80, 0.20 },
            { 0.55, 0.42, 0.30, 0.20, 0.55, 1.00 },
        };
        for (unsigned i = 0; i < sizeof(blobs) / sizeof(blobs[0]); i++) {
            CGFloat bc[] = { blobs[i][3], blobs[i][4], blobs[i][5], 0.80, blobs[i][3], blobs[i][4], blobs[i][5], 0.0 };
            CGFloat bl[] = { 0, 1 };
            CGGradientRef rg = CGGradientCreateWithColorComponents(cs, bc, bl, 2);
            CGPoint p = CGPointMake(blobs[i][0] * W, blobs[i][1] * H);
            CGContextDrawRadialGradient(c, rg, p, 0, p, blobs[i][2] * W, 0);
            CGGradientRelease(rg);
        }
        CGColorSpaceRelease(cs);
    }];
    return img;
}

static void give_placeholder(UIWindow *w, BOOL on_top)
{
    UIView *v = [w viewWithTag:kB2LTag];
    if (v) {
        if (on_top && w.subviews.lastObject != v) [w bringSubviewToFront:v];
        return;
    }
    UIImageView *iv = [[UIImageView alloc] initWithFrame:w.bounds];
    iv.image = b2l_wallpaper(UIScreen.mainScreen.bounds.size);
    iv.contentMode = UIViewContentModeScaleAspectFill;
    iv.clipsToBounds = YES;
    v = iv;
    v.tag = kB2LTag;
    v.userInteractionEnabled = NO;
    v.autoresizingMask = UIViewAutoresizingFlexibleWidth | UIViewAutoresizingFlexibleHeight;
    v.backgroundColor = [UIColor colorWithRed:0.07 green:0.30 blue:0.78 alpha:1.0];
    if (on_top) [w addSubview:v]; else [w insertSubview:v atIndex:0];
}

static NSArray *all_windows(void)
{
    SEL s = NSSelectorFromString(@"allWindowsIncludingInternalWindows:onlyVisibleWindows:");
    if ([UIWindow respondsToSelector:s]) {
        NSArray *(*f)(id, SEL, BOOL, BOOL) = (void *)objc_msgSend;
        return f([UIWindow class], s, YES, NO);
    }
    return @[];
}

static void look(void)
{
    rounds++;
    NSArray *ws = all_windows();
    if (rounds == 1 || rounds == 10 || rounds == 60) {
        NSMutableString *m = [NSMutableString stringWithFormat:@"round %u: %lu windows:", rounds, (unsigned long)ws.count];
        for (UIWindow *w in ws) [m appendFormat:@" %@/%@", NSStringFromClass([w class]), NSStringFromClass([w.rootViewController class])];
        b2l_log(m);
    }
    for (UIWindow *w in ws) {
        if (!B2L_FORCE_WALLPAPER) break;
        if (wants_placeholder(w)) give_placeholder(w, YES);
        else if ([NSStringFromClass([w class]) isEqualToString:@"SBHomeScreenWindow"]) give_placeholder(w, NO);
    }
    double next = rounds < 120 ? 1.0 : 10.0;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(next * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ look(); });
}

/* Drop arm64e and camera-flash capability checks on CCSModuleMetadata */
static NSSet *(*caps_was)(id, SEL);
static NSSet *caps_without_arm64e(id self, SEL cmd)
{
    NSSet *s = caps_was(self, cmd);
    if (![s containsObject:@"arm64e"] && ![s containsObject:@"camera-flash"]) return s;
    NSMutableSet *m = [s mutableCopy];
    [m removeObject:@"arm64e"];
    [m removeObject:@"camera-flash"];
    return m;
}
static void hook_module_caps(void)
{
    static BOOL done;
    if (done) return;
    Class c = objc_getClass("CCSModuleMetadata");
    Method meth = c ? class_getInstanceMethod(c, NSSelectorFromString(@"requiredDeviceCapabilities")) : NULL;
    if (!meth) return;
    caps_was = (NSSet *(*)(id, SEL))method_setImplementation(meth, (IMP)caps_without_arm64e);
    done = YES;
    b2l_log(@"CCSModuleMetadata requiredDeviceCapabilities: arm64e & camera-flash dropped");
}

/* Safe AVFlashlight + SBUIFlashlightController hooks -> kern.d2s_torch */
static float g_d2s_av_lvl = 0.0f;

static void d2s_torch_write(const char *s)
{
    int rc = sysctlbyname("kern.d2s_torch", NULL, NULL, (void *)s, strlen(s));
    if (rc != 0) {
        int err = errno;
        NSString *cmdStr = [NSString stringWithUTF8String:s];
        dispatch_async(dispatch_get_main_queue(), ^{
            b2l_log([NSString stringWithFormat:@"d2s_torch(%@) failed errno=%d", cmdStr, err]);
        });
    }
}

static void d2s_set_torch_level(int lvl)
{
    if (lvl <= 0) {
        d2s_torch_write("0");
        return;
    }
    if (lvl > 4) lvl = 4;
    static const char *const kReg[4] = {
        "reg=0x14 val=0x33", "reg=0x14 val=0x66", "reg=0x14 val=0x99", "reg=0x14 val=0xcc"
    };
    d2s_torch_write(kReg[lvl - 1]);
    d2s_torch_write("1");
}

static int d2s_step_from_float(float lvl)
{
    if (lvl <= 0.0f) return 0;
    int step = (int)lroundf(lvl * 4.0f);
    if (step < 1) step = 1;
    if (step > 4) step = 4;
    return step;
}

static BOOL d2s_cls_has_flash(id self, SEL cmd) { (void)self; (void)cmd; return YES; }

static id d2s_av_init(id self, SEL cmd)
{
    (void)cmd;
    struct objc_super sup = { self, [NSObject class] };
    return ((id (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, @selector(init));
}
static void d2s_av_dealloc(id self, SEL cmd)
{
    (void)cmd;
    struct objc_super sup = { self, [NSObject class] };
    ((void (*)(struct objc_super *, SEL))objc_msgSendSuper)(&sup, sel_registerName("dealloc"));
}
static BOOL d2s_av_bool_yes(id self, SEL cmd) { (void)self; (void)cmd; return YES; }
static BOOL d2s_av_bool_no(id self, SEL cmd) { (void)self; (void)cmd; return NO; }
static float d2s_av_level(id self, SEL cmd) { (void)self; (void)cmd; return g_d2s_av_lvl; }
static BOOL d2s_av_set_level(id self, SEL cmd, float lvl, NSError *__autoreleasing *err)
{
    (void)self; (void)cmd;
    g_d2s_av_lvl = lvl;
    if (err) *err = nil;
    d2s_set_torch_level(d2s_step_from_float(lvl));
    return YES;
}
static void d2s_av_turn_off(id self, SEL cmd)
{
    (void)self; (void)cmd;
    g_d2s_av_lvl = 0.0f;
    d2s_set_torch_level(0);
}
static BOOL d2s_av_turn_on(id self, SEL cmd, NSError *__autoreleasing *err)
{
    (void)self; (void)cmd;
    if (g_d2s_av_lvl <= 0.0f) g_d2s_av_lvl = 1.0f;
    if (err) *err = nil;
    d2s_set_torch_level(d2s_step_from_float(g_d2s_av_lvl));
    return YES;
}
static BOOL d2s_av_noop_bool(id self, SEL cmd) { (void)self; (void)cmd; return YES; }
static void d2s_av_noop_void(id self, SEL cmd) { (void)self; (void)cmd; }

static BOOL d2s_sb_has_flash(id self, SEL cmd) { (void)self; (void)cmd; return YES; }
static BOOL d2s_sb_is_avail(id self, SEL cmd) { (void)self; (void)cmd; return YES; }
static BOOL d2s_sb_is_overheated(id self, SEL cmd) { (void)self; (void)cmd; return NO; }

static void hook_flashlight(void)
{
    static BOOL done_av, done_sb;
    if (!done_av) {
        Class c = objc_getClass("AVFlashlight");
        if (c) {
            Class meta = object_getClass((id)c);
            Method m;
            if (meta && (m = class_getClassMethod(c, NSSelectorFromString(@"hasFlashlight"))))
                method_setImplementation(m, (IMP)d2s_cls_has_flash);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"init"))))
                method_setImplementation(m, (IMP)d2s_av_init);
            if ((m = class_getInstanceMethod(c, sel_registerName("dealloc"))))
                method_setImplementation(m, (IMP)d2s_av_dealloc);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"hasFlashlight"))))
                method_setImplementation(m, (IMP)d2s_av_bool_yes);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"isAvailable"))))
                method_setImplementation(m, (IMP)d2s_av_bool_yes);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"isOverheated"))))
                method_setImplementation(m, (IMP)d2s_av_bool_no);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"flashlightLevel"))))
                method_setImplementation(m, (IMP)d2s_av_level);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"setFlashlightLevel:withError:"))))
                method_setImplementation(m, (IMP)d2s_av_set_level);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"turnPowerOnWithError:"))))
                method_setImplementation(m, (IMP)d2s_av_turn_on);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"turnPowerOff"))))
                method_setImplementation(m, (IMP)d2s_av_turn_off);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"_setupFlashlight"))))
                method_setImplementation(m, (IMP)d2s_av_noop_bool);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"_teardownFlashlight"))))
                method_setImplementation(m, (IMP)d2s_av_noop_void);
            done_av = YES;
            b2l_log(@"AVFlashlight (cls+init+dealloc+on/off+4-step-level) hooked -> kern.d2s_torch");
        }
    }
    if (!done_sb) {
        Class c = objc_getClass("SBUIFlashlightController");
        if (c) {
            Method m;
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"hasFlashlight"))))
                method_setImplementation(m, (IMP)d2s_sb_has_flash);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"isAvailable"))))
                method_setImplementation(m, (IMP)d2s_sb_is_avail);
            if ((m = class_getInstanceMethod(c, NSSelectorFromString(@"isOverheated"))))
                method_setImplementation(m, (IMP)d2s_sb_is_overheated);
            done_sb = YES;
            b2l_log(@"SBUIFlashlightController availability hooked (native KVO/level preserved)");
        }
    }
}

/* Watch kern.d2s_power_chord and trigger native Slide-to-Power-Off overlay */
static dispatch_source_t g_chord_timer;
static uint32_t g_chord_last;

static void start_power_chord_watcher(void)
{
    size_t sz = sizeof(g_chord_last);
    if (sysctlbyname("kern.d2s_power_chord", &g_chord_last, &sz, NULL, 0) != 0) {
        g_chord_last = 0;
    }
    dispatch_queue_t q = dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0);
    g_chord_timer = dispatch_source_create(DISPATCH_SOURCE_TYPE_TIMER, 0, 0, q);
    if (!g_chord_timer) return;
    dispatch_source_set_timer(g_chord_timer,
        dispatch_time(DISPATCH_TIME_NOW, (int64_t)(200 * NSEC_PER_MSEC)),
        200 * NSEC_PER_MSEC, 50 * NSEC_PER_MSEC);
    dispatch_source_set_event_handler(g_chord_timer, ^{
        uint32_t cur = 0;
        size_t csz = sizeof(cur);
        if (sysctlbyname("kern.d2s_power_chord", &cur, &csz, NULL, 0) != 0 || cur == g_chord_last) return;
        g_chord_last = cur;
        dispatch_async(dispatch_get_main_queue(), ^{
            b2l_log([NSString stringWithFormat:@"power+vol chord #%u detected", cur]);
            Class wsCls = objc_getClass("SBMainWorkspace");
            SEL shSel = @selector(sharedInstance);
            id ws = (wsCls && [wsCls respondsToSelector:shSel])
                ? ((id (*)(id, SEL))objc_msgSend)((id)wsCls, shSel)
                : nil;
            SEL pdSel = NSSelectorFromString(@"presentPowerDownTransientOverlay");
            if (ws && [ws respondsToSelector:pdSel]) {
                ((void (*)(id, SEL))objc_msgSend)(ws, pdSel);
                b2l_log(@"presented power down overlay");
            } else {
                b2l_log([NSString stringWithFormat:@"power down overlay unavailable (wsCls=%@ ws=%@)",
                    wsCls ? @"yes" : @"no", ws ? NSStringFromClass([ws class]) : @"nil"]);
            }
        });
    });
    dispatch_resume(g_chord_timer);
    b2l_log(@"power_chord_watcher active");
}

/* Raise SpringBoard 20-30 fps caps to 60 fps (Jesvi-iOS sb_fps_hooks) */
#define SB_FPS_FLOOR 60.0f
typedef struct { float minimum, maximum, preferred; } sb_frame_rate_range;
static void (*orig_fluid_set_range)(id, SEL, sb_frame_rate_range, unsigned);
static void (*orig_anim_set_range)(id, SEL, sb_frame_rate_range, unsigned);
static sb_frame_rate_range sb_fps_raise(sb_frame_rate_range r)
{
    if (r.maximum > 0.0f && r.maximum < SB_FPS_FLOOR) {
        r.maximum = SB_FPS_FLOOR;
        r.preferred = SB_FPS_FLOOR;
    }
    return r;
}
static void d2s_fluid_set_range(id self, SEL cmd, sb_frame_rate_range r, unsigned reason)
{
    orig_fluid_set_range(self, cmd, sb_fps_raise(r), reason);
}
static void d2s_anim_set_range(id self, SEL cmd, sb_frame_rate_range r, unsigned reason)
{
    orig_anim_set_range(self, cmd, sb_fps_raise(r), reason);
}
static void hook_sb_fps(void)
{
    static BOOL done_f, done_a;
    if (!done_f) {
        Class c = objc_getClass("SBFFluidBehaviorSettings");
        Method m = c ? class_getInstanceMethod(c, NSSelectorFromString(@"setFrameRateRange:highFrameRateReason:")) : NULL;
        if (m) { orig_fluid_set_range = (void *)method_setImplementation(m, (IMP)d2s_fluid_set_range); done_f = YES; }
    }
    if (!done_a) {
        Class c = objc_getClass("SBFAnimationSettings");
        Method m = c ? class_getInstanceMethod(c, NSSelectorFromString(@"setFrameRateRange:highFrameRateReason:")) : NULL;
        if (m) { orig_anim_set_range = (void *)method_setImplementation(m, (IMP)d2s_anim_set_range); done_a = YES; }
    }
}

static void apply_plain_vibrancy_if_needed(void)
{
    BOOL want_plain = NO;
    if (access("/var/tmp/d2s_no_bb_metal", F_OK) == 0 || access("/var/tmp/d2s_plain_vibrancy", F_OK) == 0) {
        want_plain = YES;
    } else {
        char args[1024] = "";
        size_t len = sizeof(args) - 1;
        if (sysctlbyname("kern.bootargs", args, &len, NULL, 0) == 0 && strstr(args, "b2l_metal_ui=0") != NULL) {
            want_plain = YES;
        }
    }
    if (want_plain) {
        CFPreferencesSetAppValue(CFSTR("BSUIVibrancyEffectViewDisabled"), kCFBooleanTrue, kCFPreferencesCurrentApplication);
        b2l_log(@"BSUIVibrancyEffectViewDisabled=true (CPU vibrancy fix)");
    } else {
        CFPreferencesSetAppValue(CFSTR("BSUIVibrancyEffectViewDisabled"), NULL, kCFPreferencesCurrentApplication);
    }
}

static void d2s_dismiss_powerdown(id vc)
{
    static BOOL in_dismiss;
    if (in_dismiss) return;
    in_dismiss = YES;
    b2l_log(@"powerDown cancel/dismiss requested");

    Class wsCls = objc_getClass("SBMainWorkspace");
    SEL shSel = @selector(sharedInstance);
    id ws = (wsCls && [wsCls respondsToSelector:shSel])
        ? ((id (*)(id, SEL))objc_msgSend)((id)wsCls, shSel)
        : nil;

    SEL dm0 = NSSelectorFromString(@"dismissPowerDownTransientOverlay");
    if (ws && [ws respondsToSelector:dm0]) {
        ((void (*)(id, SEL))objc_msgSend)(ws, dm0);
        b2l_log(@"called dismissPowerDownTransientOverlay");
    }
    SEL dm1 = NSSelectorFromString(@"dismissPowerDownTransientOverlayWithCompletion:");
    if (ws && [ws respondsToSelector:dm1]) {
        ((void (*)(id, SEL, id))objc_msgSend)(ws, dm1, nil);
        b2l_log(@"called dismissPowerDownTransientOverlayWithCompletion:");
    }

    SEL mgrSel = NSSelectorFromString(@"transientOverlayPresentationManager");
    id mgr = (ws && [ws respondsToSelector:mgrSel])
        ? ((id (*)(id, SEL))objc_msgSend)(ws, mgrSel)
        : nil;
    if (!mgr) {
        Class mgrCls = objc_getClass("SBTransientOverlayPresentationManager");
        if (mgrCls && [mgrCls respondsToSelector:shSel]) {
            mgr = ((id (*)(id, SEL))objc_msgSend)((id)mgrCls, shSel);
        }
    }
    Class reqCls = objc_getClass("SBTransientOverlayDismissalRequest");
    id req = nil;
    SEL rvc = NSSelectorFromString(@"dismissalRequestForViewController:");
    SEL rall = NSSelectorFromString(@"dismissalRequestForAllViewControllers");
    if (reqCls && vc && [reqCls respondsToSelector:rvc]) {
        req = ((id (*)(id, SEL, id))objc_msgSend)((id)reqCls, rvc, vc);
    } else if (reqCls && [reqCls respondsToSelector:rall]) {
        req = ((id (*)(id, SEL))objc_msgSend)((id)reqCls, rall);
    }
    if (req) {
        SEL sa = NSSelectorFromString(@"setAnimated:");
        if ([req respondsToSelector:sa]) {
            ((void (*)(id, SEL, BOOL))objc_msgSend)(req, sa, YES);
        }
        SEL perf = NSSelectorFromString(@"performDismissalRequest:");
        if (mgr && [mgr respondsToSelector:perf]) {
            ((void (*)(id, SEL, id))objc_msgSend)(mgr, perf, req);
            b2l_log(@"performed SBTransientOverlayDismissalRequest");
        }
    }

    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(150 * NSEC_PER_MSEC)), dispatch_get_main_queue(), ^{
        for (UIWindow *w in all_windows()) {
            NSString *wn = NSStringFromClass([w class]);
            NSString *rn = w.rootViewController ? NSStringFromClass([w.rootViewController class]) : @"";
            if (!w.hidden && ([wn rangeOfString:@"PowerDown" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                              [rn rangeOfString:@"PowerDown" options:NSCaseInsensitiveSearch].location != NSNotFound)) {
                w.hidden = YES;
                b2l_log([NSString stringWithFormat:@"fallback hid %@/%@", wn, rn]);
            }
        }
    });
    in_dismiss = NO;
}

static void (*orig_pd_cancel)(id, SEL);
static void (*orig_pd_ws_dismiss)(id, SEL, id);

static void d2s_pd_cancel(id self, SEL cmd)
{
    if (orig_pd_cancel) { @try { orig_pd_cancel(self, cmd); } @catch (id e) { (void)e; } }
    d2s_dismiss_powerdown(self);
}

static void d2s_pd_ws_dismiss(id self, SEL cmd, id vc)
{
    if (orig_pd_ws_dismiss) { @try { orig_pd_ws_dismiss(self, cmd, vc); } @catch (id e) { (void)e; } }
    d2s_dismiss_powerdown(vc);
}

static void hook_powerdown_cancel(void)
{
    static BOOL done_sbpd, done_uipd, done_ws;
    if (!done_sbpd) {
        Class c = objc_getClass("SBPowerDownViewController");
        if (c) {
            Method m = class_getInstanceMethod(c, NSSelectorFromString(@"cancel"));
            if (m) {
                orig_pd_cancel = (void *)method_setImplementation(m, (IMP)d2s_pd_cancel);
                b2l_log(@"SBPowerDownViewController -cancel hooked");
            } else {
                b2l_log(@"SBPowerDownViewController present without -cancel");
            }
            done_sbpd = YES;
        }
    }
    if (!done_uipd) {
        Class c = objc_getClass("SBUIPowerDownViewController");
        if (c) {
            Method m = class_getInstanceMethod(c, NSSelectorFromString(@"cancel"));
            if (m && !orig_pd_cancel) {
                orig_pd_cancel = (void *)method_setImplementation(m, (IMP)d2s_pd_cancel);
                b2l_log(@"SBUIPowerDownViewController -cancel hooked");
            }
            done_uipd = YES;
        }
    }
    if (!done_ws) {
        Class c = objc_getClass("SBMainWorkspace");
        if (c) {
            Method m = class_getInstanceMethod(c, NSSelectorFromString(@"powerDownViewControllerRequestsDismissal:"));
            if (m) {
                orig_pd_ws_dismiss = (void *)method_setImplementation(m, (IMP)d2s_pd_ws_dismiss);
                b2l_log(@"SBMainWorkspace -powerDownViewControllerRequestsDismissal: hooked");
            }
            done_ws = YES;
        }
    }
}

static void image_added(const struct mach_header *mh, intptr_t slide)
{
    (void)mh; (void)slide;
    hook_module_caps();
    hook_sb_fps();
    hook_flashlight();
    hook_powerdown_cancel();
}

__attribute__((constructor)) static void d2s_springboard_init(void)
{
    b2l_log(@"d2s-springboard (sb_fps + vibrancy + flashlight + power-chord + powerdown-cancel + rotation-ready) loaded");
    apply_plain_vibrancy_if_needed();
    hook_module_caps();
    hook_sb_fps();
    hook_flashlight();
    hook_powerdown_cancel();
    start_power_chord_watcher();
    _dyld_register_func_for_add_image(image_added);
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{ look(); });
}
