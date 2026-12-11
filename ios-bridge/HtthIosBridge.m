#import "CfTunnelProxy.h"
#import "fishhook.h"
#import <Foundation/Foundation.h>
#import <GLKit/GLKit.h>
#import <QuartzCore/QuartzCore.h>
#import <UIKit/UIKit.h>
#import <arpa/inet.h>
#import <mach/mach_time.h>
#import <netdb.h>
#import <netinet/in.h>
#import <objc/runtime.h>
#import <os/lock.h>
#import <pthread.h>
#import <stdlib.h>
#import <string.h>
#import <sys/socket.h>
#import <sys/time.h>
#import <time.h>

static volatile int gSpeedMultiplier = 2; // Default 2x game speed matching PC & Android
static uint64_t gMachBaseReal = 0;
static uint64_t gMachBaseVirt = 0;
static int64_t gTvBaseRealUs = 0;
static int64_t gTvBaseVirtUs = 0;
static os_unfair_lock gClockLock = OS_UNFAIR_LOCK_INIT;

static BOOL isRedirectHost(const char *host) {
    if (!host) return NO;
    return strcmp(host, "haitac.teamobi.com") == 0
        || strcmp(host, "haitac2.teamobi.com") == 0
        || strcmp(host, "haitac4.teamobi.com") == 0
        || strcmp(host, "pirateus.indonaga.com") == 0
        || strcmp(host, "210.211.109.119") == 0
        || strcmp(host, "27.0.12.101") == 0
        || strcmp(host, "27.0.12.18") == 0
        || strcmp(host, "27.0.14.124") == 0
        || strcmp(host, "54.255.184.239") == 0
        || strcmp(host, "112.213.94.23") == 0;
}

static BOOL isRedirectGamePort(uint16_t port) {
    return port == 2228 || port == 2229 || port == 2239 || port == 2220;
}

// Note: fishhook only rebinds MH_EXECUTE (CuopBienChiBi), so direct BSD/Mach calls
// inside htth_ios.dylib always invoke Apple's original unhooked libSystem implementations.
static int hooked_getaddrinfo(const char *node, const char *service,
                              const struct addrinfo *hints, struct addrinfo **res) {
    if (isRedirectHost(node)) {
        return getaddrinfo("127.0.0.1", service, hints, res);
    }
    return getaddrinfo(node, service, hints, res);
}

static int hooked_connect(int sockfd, const struct sockaddr *addr, socklen_t addrlen) {
    if (addr && addr->sa_family == AF_INET) {
        const struct sockaddr_in *in = (const struct sockaddr_in *)addr;
        uint16_t port = ntohs(in->sin_port);
        char ip[INET_ADDRSTRLEN] = {0};
        inet_ntop(AF_INET, &in->sin_addr, ip, sizeof(ip));
        if (isRedirectGamePort(port) || isRedirectHost(ip)) {
            uint16_t localPort = [[HtthCfTunnelProxy sharedProxy] startProxy];
            if (localPort > 0) {
                struct sockaddr_in redir;
                memcpy(&redir, in, sizeof(redir));
                redir.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
                redir.sin_port = htons(localPort);
                return connect(sockfd, (const struct sockaddr *)&redir, sizeof(redir));
            }
        }
    }
    return connect(sockfd, addr, addrlen);
}

static int64_t realTimeUs(void) {
    struct timeval tv;
    gettimeofday(&tv, NULL);
    return (int64_t)tv.tv_sec * 1000000LL + (int64_t)tv.tv_usec;
}

static uint64_t hooked_mach_absolute_time(void) {
    uint64_t realNow = mach_absolute_time();
    os_unfair_lock_lock(&gClockLock);
    if (gMachBaseReal == 0) {
        gMachBaseReal = realNow;
        gMachBaseVirt = realNow;
    }
    uint64_t delta = realNow - gMachBaseReal;
    uint64_t virtNow = gMachBaseVirt + delta * (uint64_t)gSpeedMultiplier;
    os_unfair_lock_unlock(&gClockLock);
    return virtNow;
}

static int hooked_gettimeofday(struct timeval *tv, void *tz) {
    int rc = gettimeofday(tv, tz);
    if (rc == 0 && tv != NULL) {
        int64_t realNow = (int64_t)tv->tv_sec * 1000000LL + (int64_t)tv->tv_usec;
        os_unfair_lock_lock(&gClockLock);
        if (gTvBaseRealUs == 0) {
            gTvBaseRealUs = realNow;
            gTvBaseVirtUs = realNow;
        }
        int64_t delta = realNow - gTvBaseRealUs;
        int64_t virtNow = gTvBaseVirtUs + delta * (int64_t)gSpeedMultiplier;
        os_unfair_lock_unlock(&gClockLock);
        tv->tv_sec = (time_t)(virtNow / 1000000LL);
        tv->tv_usec = (suseconds_t)(virtNow % 1000000LL);
    }
    return rc;
}

static int hooked_pthread_cond_timedwait(pthread_cond_t *cond, pthread_mutex_t *mutex,
                                         const struct timespec *abstime) {
    if (abstime != NULL) {
        int64_t realNow = realTimeUs();
        int64_t virtNow = realNow;
        int mult = 1;
        os_unfair_lock_lock(&gClockLock);
        if (gTvBaseRealUs == 0) {
            gTvBaseRealUs = realNow;
            gTvBaseVirtUs = realNow;
        }
        mult = gSpeedMultiplier;
        virtNow = gTvBaseVirtUs + (realNow - gTvBaseRealUs) * (int64_t)mult;
        os_unfair_lock_unlock(&gClockLock);

        int64_t absUs = (int64_t)abstime->tv_sec * 1000000LL + (int64_t)(abstime->tv_nsec / 1000LL);
        int64_t diffVirt = absUs - virtNow;
        int64_t diffReal = absUs - realNow;
        if (llabs(diffVirt) <= llabs(diffReal)) {
            int64_t scaledWaitUs = (diffVirt > 0 && mult > 0) ? (diffVirt / (int64_t)mult) : 0;
            int64_t targetUs = realNow + scaledWaitUs;
            struct timespec adj;
            adj.tv_sec = (time_t)(targetUs / 1000000LL);
            adj.tv_nsec = (long)((targetUs % 1000000LL) * 1000LL);
            return pthread_cond_timedwait(cond, mutex, &adj);
        }
    }
    return pthread_cond_timedwait(cond, mutex, abstime);
}

static int hooked_nanosleep(const struct timespec *rqtp, struct timespec *rmtp) {
    int mult = gSpeedMultiplier;
    if (rqtp != NULL && mult > 1 && rqtp->tv_sec == 0 && rqtp->tv_nsec > 0) {
        struct timespec adj;
        adj.tv_sec = 0;
        adj.tv_nsec = rqtp->tv_nsec / mult;
        return nanosleep(&adj, rmtp);
    }
    return nanosleep(rqtp, rmtp);
}

static void setSpeedMultiplier(int mult) {
    uint64_t realMach = mach_absolute_time();
    int64_t realTv = realTimeUs();
    os_unfair_lock_lock(&gClockLock);
    if (gMachBaseReal == 0) {
        gMachBaseReal = realMach;
        gMachBaseVirt = realMach;
    } else {
        gMachBaseVirt += (realMach - gMachBaseReal) * (uint64_t)gSpeedMultiplier;
        gMachBaseReal = realMach;
    }
    if (gTvBaseRealUs == 0) {
        gTvBaseRealUs = realTv;
        gTvBaseVirtUs = realTv;
    } else {
        gTvBaseVirtUs += (realTv - gTvBaseRealUs) * (int64_t)gSpeedMultiplier;
        gTvBaseRealUs = realTv;
    }
    gSpeedMultiplier = mult;
    os_unfair_lock_unlock(&gClockLock);
}

// Swizzle GLKViewController & CADisplayLink preferredFramesPerSecond to keep smooth 60fps
static void (*orig_glkSetFps)(id, SEL, NSInteger) = NULL;
static void hooked_glkSetFps(id self, SEL _cmd, NSInteger fps) {
    orig_glkSetFps(self, _cmd, fps > 0 && fps < 60 ? 60 : fps);
}

static void (*orig_cadSetFps)(id, SEL, NSInteger) = NULL;
static void hooked_cadSetFps(id self, SEL _cmd, NSInteger fps) {
    orig_cadSetFps(self, _cmd, fps > 0 && fps < 60 ? 60 : fps);
}

static void installFpsSwizzles(void) {
    Method m1 = class_getInstanceMethod([GLKViewController class], @selector(setPreferredFramesPerSecond:));
    if (m1) {
        orig_glkSetFps = (void (*)(id, SEL, NSInteger))method_setImplementation(m1, (IMP)hooked_glkSetFps);
    }
    Method m2 = class_getInstanceMethod([CADisplayLink class], @selector(setPreferredFramesPerSecond:));
    if (m2) {
        orig_cadSetFps = (void (*)(id, SEL, NSInteger))method_setImplementation(m2, (IMP)hooked_cadSetFps);
    }
}

// Compact draggable floating pill (MAP/LOCK + 2x/1x) for iPhone screen
@interface HtthFloatingHud : NSObject
@property (nonatomic, strong) UIView *pillView;
@property (nonatomic, strong) UIButton *lockBtn;
@property (nonatomic, strong) UIButton *speedBtn;
+ (instancetype)sharedHud;
- (void)attachWhenReady;
@end

@implementation HtthFloatingHud

+ (instancetype)sharedHud {
    static HtthFloatingHud *hud = nil;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        hud = [[HtthFloatingHud alloc] init];
    });
    return hud;
}

- (void)attachWhenReady {
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(2.0 * NSEC_PER_SEC)), dispatch_get_main_queue(), ^{
        [self ensureAttached];
    });
}

- (UIWindow *)activeKeyWindow {
    for (UIScene *scene in UIApplication.sharedApplication.connectedScenes) {
        if ([scene isKindOfClass:[UIWindowScene class]]) {
            UIWindowScene *ws = (UIWindowScene *)scene;
            for (UIWindow *w in ws.windows) {
                if (w.isKeyWindow) return w;
            }
            if (ws.windows.firstObject) return ws.windows.firstObject;
        }
    }
    return UIApplication.sharedApplication.windows.firstObject;
}

- (void)ensureAttached {
    UIWindow *win = [self activeKeyWindow];
    if (!win) {
        [self attachWhenReady];
        return;
    }
    if (self.pillView && self.pillView.superview == win) {
        [win bringSubviewToFront:self.pillView];
        return;
    }

    UIView *pill = [[UIView alloc] initWithFrame:CGRectMake(win.bounds.size.width - 108, 42, 96, 28)];
    pill.backgroundColor = [UIColor colorWithWhite:0.08 alpha:0.75];
    pill.layer.cornerRadius = 8;
    pill.layer.borderWidth = 1.0;
    pill.layer.borderColor = [UIColor colorWithWhite:0.55 alpha:0.8].CGColor;
    pill.autoresizingMask = UIViewAutoresizingFlexibleLeftMargin | UIViewAutoresizingFlexibleBottomMargin;

    UIButton *lockBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    lockBtn.frame = CGRectMake(3, 3, 50, 22);
    lockBtn.layer.cornerRadius = 5;
    lockBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [lockBtn addTarget:self action:@selector(onTapLock) forControlEvents:UIControlEventTouchUpInside];

    UIButton *speedBtn = [UIButton buttonWithType:UIButtonTypeCustom];
    speedBtn.frame = CGRectMake(56, 3, 37, 22);
    speedBtn.layer.cornerRadius = 5;
    speedBtn.titleLabel.font = [UIFont boldSystemFontOfSize:11];
    [speedBtn addTarget:self action:@selector(onTapSpeed) forControlEvents:UIControlEventTouchUpInside];

    [pill addSubview:lockBtn];
    [pill addSubview:speedBtn];

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self action:@selector(onPan:)];
    [pill addGestureRecognizer:pan];

    self.pillView = pill;
    self.lockBtn = lockBtn;
    self.speedBtn = speedBtn;
    [self refreshButtons];

    [win addSubview:pill];
    [win bringSubviewToFront:pill];
}

- (void)refreshButtons {
    BOOL locked = [[HtthCfTunnelProxy sharedProxy] isLockMapEnabled];
    [self.lockBtn setTitle:(locked ? @"LOCK" : @"MAP") forState:UIControlStateNormal];
    self.lockBtn.backgroundColor = locked
        ? [UIColor colorWithRed:0.72 green:0.15 blue:0.12 alpha:1.0]
        : [UIColor colorWithWhite:0.22 alpha:1.0];
    [self.lockBtn setTitleColor:(locked ? [UIColor colorWithRed:1.0 green:0.82 blue:0.3 alpha:1.0] : UIColor.whiteColor)
                       forState:UIControlStateNormal];

    BOOL fast = (gSpeedMultiplier >= 2);
    [self.speedBtn setTitle:(fast ? @"2x" : @"1x") forState:UIControlStateNormal];
    self.speedBtn.backgroundColor = fast
        ? [UIColor colorWithRed:0.12 green:0.48 blue:0.28 alpha:1.0]
        : [UIColor colorWithWhite:0.22 alpha:1.0];
    [self.speedBtn setTitleColor:UIColor.whiteColor forState:UIControlStateNormal];
}

- (void)onTapLock {
    [[HtthCfTunnelProxy sharedProxy] toggleLockMap];
    [self refreshButtons];
}

- (void)onTapSpeed {
    setSpeedMultiplier(gSpeedMultiplier >= 2 ? 1 : 2);
    [self refreshButtons];
}

- (void)onPan:(UIPanGestureRecognizer *)gr {
    UIView *v = gr.view;
    UIView *superview = v.superview;
    if (!superview) return;
    CGPoint t = [gr translationInView:superview];
    CGPoint c = CGPointMake(v.center.x + t.x, v.center.y + t.y);
    c.x = MAX(v.bounds.size.width / 2, MIN(superview.bounds.size.width - v.bounds.size.width / 2, c.x));
    c.y = MAX(v.bounds.size.height / 2 + 20, MIN(superview.bounds.size.height - v.bounds.size.height / 2 - 10, c.y));
    v.center = c;
    [gr setTranslation:CGPointZero inView:superview];
}

@end

__attribute__((constructor))
static void htth_ios_bridge_init(void) {
    @autoreleasepool {
        [[HtthCfTunnelProxy sharedProxy] startProxy];

        struct rebinding rebs[6] = {
            { "connect", (void *)hooked_connect, NULL },
            { "getaddrinfo", (void *)hooked_getaddrinfo, NULL },
            { "mach_absolute_time", (void *)hooked_mach_absolute_time, NULL },
            { "gettimeofday", (void *)hooked_gettimeofday, NULL },
            { "pthread_cond_timedwait", (void *)hooked_pthread_cond_timedwait, NULL },
            { "nanosleep", (void *)hooked_nanosleep, NULL },
        };
        rebind_symbols(rebs, 6);
        installFpsSwizzles();

        [[NSNotificationCenter defaultCenter] addObserverForName:UIApplicationDidBecomeActiveNotification
                                                          object:nil
                                                           queue:[NSOperationQueue mainQueue]
                                                      usingBlock:^(NSNotification * _Nonnull note) {
            [[HtthFloatingHud sharedHud] attachWhenReady];
        }];
    }
}
