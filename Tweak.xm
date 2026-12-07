// HKRedPacket — OctopusIM 抢红包
// 纯 runtime swizzle，不依赖 Substrate / Substitute / ellekit
// 越狱、非越狱（注入 IPA）通用

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <string.h>

#define HKSuite @"com.hk.redpacket"
#define HKLOG(fmt, ...) do { if (HKVerbose()) NSLog(@"[HKRedPacket] " fmt, ##__VA_ARGS__); } while (0)

// 前置声明
static void HKHandleNotification(NSString *name, id object, NSDictionary *userInfo);

// 最近事件（面板里直接看，不用连 Console）
static NSMutableArray<NSString *> *hk_events = nil;
static NSLock *hk_eventLock = nil;

static NSMutableSet<NSString *> *hk_notifNames = nil;
static NSLock *hk_notifLock = nil;

static void hk_note_name(NSString *name) {
    if (!name.length || !hk_notifNames) return;
    [hk_notifLock lock];
    if (hk_notifNames.count < 40 && ![hk_notifNames containsObject:name]) {
        [hk_notifNames addObject:name];
    }
    [hk_notifLock unlock];
}

static void hk_log_event(NSString *fmt, ...) {
    va_list ap; va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    NSLog(@"[HKRedPacket] %@", line);
    if (!hk_events) return;
    [hk_eventLock lock];
    [hk_events insertObject:line atIndex:0];
    while (hk_events.count > 12) [hk_events removeLastObject];
    [hk_eventLock unlock];
}

#pragma mark - 配置

static NSUserDefaults *HKPrefs(void) {
    static NSUserDefaults *inst;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        inst = [[NSUserDefaults alloc] initWithSuiteName:HKSuite];
    });
    return inst;
}

static BOOL HKEnabled(void) {
    id v = [HKPrefs() objectForKey:@"enabled"];
    return v ? [v boolValue] : YES;          // 默认开启
}

static BOOL HKVerbose(void) {
    return [[HKPrefs() objectForKey:@"verbose"] boolValue];
}

static NSInteger HKDelayMs(void) {
    id v = [HKPrefs() objectForKey:@"delayMs"];
    return v ? [v integerValue] : 300;       // 默认 300ms
}

static NSString *HKGameKeyword(void) {
    return [HKPrefs() stringForKey:@"gameKeyword"] ?: @"";
}

static BOOL HKOnlyKeyword(void) {
    return [[HKPrefs() objectForKey:@"onlyKeyword"] boolValue];
}

static BOOL HKAutoBet(void) {
    return [[HKPrefs() objectForKey:@"autoBet"] boolValue];
}

static NSString *HKBetScore(void) {
    return [HKPrefs() stringForKey:@"betScore"] ?: @"1";
}

#pragma mark - 已处理去重

static NSMutableSet<NSString *> *HKSeen;
static NSLock *HKSeenLock;

static BOOL HKMarkSeen(NSString *rid) {
    if (!rid.length) return NO;
    [HKSeenLock lock];
    BOOL dup = [HKSeen containsObject:rid];
    if (!dup) {
        [HKSeen addObject:rid];
        if (HKSeen.count > 512) [HKSeen removeAllObjects];
    }
    [HKSeenLock unlock];
    return !dup;
}

#pragma mark - 通知识别

// App 内部真实通知名（从主二进制扒出，可能随版本变化）
static NSArray<NSString *> *HKNotifHints(void) {
    return @[
        @"mainRedPacketReceived",
        @"notification.name.key.RedPacketID",
        @"redpacket.RedPacketDetailChange",
        @"RedPacketPending",
    ];
}

static BOOL HKIsRedPacketNotif(NSString *name) {
    if (!name.length) return NO;
    NSString *l = name.lowercaseString;
    if ([l containsString:@"redpacket"]) return YES;
    if ([l containsString:@"red_packet"]) return YES;
    if ([l containsString:@"redpackage"]) return YES;
    if ([l containsString:@"hongbao"]) return YES;
    if ([l containsString:@"lucky"]) return YES;
    if ([l containsString:@"packet"]) return YES;
    for (NSString *h in HKNotifHints()) {
        if ([name isEqualToString:h]) return YES;
    }
    return NO;
}

// 从 userInfo 里挖红包 id：先按 key 猜，再递归扫字典
static NSString *HKFindIDInDict(NSDictionary *dict, int depth);

static NSString *HKStringFromValue(id v) {
    if ([v isKindOfClass:[NSString class]]) return v;
    if ([v isKindOfClass:[NSNumber class]]) return [v stringValue];
    return nil;
}

static NSString *HKFindIDInDict(NSDictionary *dict, int depth) {
    if (![dict isKindOfClass:[NSDictionary class]] || depth > 4) return nil;

    static NSArray *keyNames;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        keyNames = @[@"redPacketId", @"redPacketID", @"redpacketid",
                     @"packetId", @"packetID", @"rpId", @"rpID", @"redId"];
    });

    // 1) 精确 key
    for (NSString *k in keyNames) {
        NSString *s = HKStringFromValue(dict[k]);
        if (s.length >= 4) return s;
    }
    // 2) 模糊 key：同时含 red/packet 和 id
    for (id k in dict) {
        if (![k isKindOfClass:[NSString class]]) continue;
        NSString *lk = [(NSString *)k lowercaseString];
        BOOL hit = ([lk containsString:@"red"] || [lk containsString:@"packet"])
                 && [lk containsString:@"id"];
        if (!hit) continue;
        NSString *s = HKStringFromValue(dict[k]);
        if (s.length >= 4) return s;
    }
    // 3) 递归
    for (id v in dict.allValues) {
        if ([v isKindOfClass:[NSDictionary class]]) {
            NSString *r = HKFindIDInDict(v, depth + 1);
            if (r) return r;
        }
        if ([v isKindOfClass:[NSArray class]]) {
            for (id e in (NSArray *)v) {
                if ([e isKindOfClass:[NSDictionary class]]) {
                    NSString *r = HKFindIDInDict(e, depth + 1);
                    if (r) return r;
                }
            }
        }
    }
    return nil;
}

#pragma mark - 自省：把类的方法/属性打到日志

static void HKDumpClass(NSString *clsName) {
    Class c = NSClassFromString(clsName);
    if (!c) {
        HKLOG("类不存在: %@", clsName);
        return;
    }
    NSLog(@"[HKRedPacket] ===== %@ (%p) =====", clsName, c);

    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        Method m = ms[i];
        SEL s = method_getName(m);
        int argc = method_getNumberOfArguments(m);
        NSLog(@"[HKRedPacket]   - %@  (argc=%d)  imp=%p",
              NSStringFromSelector(s), argc, method_getImplementation(m));
    }
    free(ms);

    n = 0;
    Ivar *ivs = class_copyIvarList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        NSLog(@"[HKRedPacket]   ivar %s : %s",
              ivar_getName(ivs[i]), ivar_getTypeEncoding(ivs[i]));
    }
    free(ivs);

    Class meta = object_getClass(c);
    n = 0;
    ms = class_copyMethodList(meta, &n);
    for (unsigned i = 0; i < n; i++) {
        NSLog(@"[HKRedPacket]   + %@  (argc=%d)",
              NSStringFromSelector(method_getName(ms[i])),
              method_getNumberOfArguments(ms[i]));
    }
    free(ms);
}

static void HKDumpAll(void) {
    if (!HKVerbose()) return;
    NSArray *names = @[
        @"OctopusIM.RedPacketService",
        @"OctopusIM.RedPacketReceiveRequest",
        @"OctopusIM.RedPacketMessageInfo",
        @"OctopusIM.RedPacket",
        @"OctopusIM.ClaimRedPacketReq",
        @"OctopusIM.RedPacketMessageCell",
        @"OctopusIM.ChatRedPacketPopView",
        @"OctopusIM.LoginManager",
    ];
    for (NSString *n in names) HKDumpClass(n);
}

#pragma mark - 抢包执行

// 在类里找一个能直接调的抢包方法
static BOOL HKInvokeOnClass(Class c, NSString *rid) {
    if (!c) return NO;

    // 单例
    id inst = nil;
    if ([c respondsToSelector:NSSelectorFromString(@"shared")]) {
        inst = ((id (*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"shared"));
    }
    if (!inst && [c respondsToSelector:NSSelectorFromString(@"sharedInstance")]) {
        inst = ((id (*)(id, SEL))objc_msgSend)(c, NSSelectorFromString(@"sharedInstance"));
    }
    if (!inst) inst = [[c alloc] init];

    unsigned int n = 0;
    Method *ms = class_copyMethodList(c, &n);
    BOOL done = NO;

    for (unsigned i = 0; i < n && !done; i++) {
        Method m = ms[i];
        NSString *sn = NSStringFromSelector(method_getName(m));
        NSString *ls = sn.lowercaseString;

        BOOL looksLikeClaim = ([ls containsString:@"claim"]
                            || [ls containsString:@"receive"]
                            || [ls containsString:@"open"]);
        if (!looksLikeClaim) continue;

        int argc = method_getNumberOfArguments(m);
        // argc 含 self/_cmd，所以 2 = 无参，3 = 一个参数
        if (argc == 2) {
            HKLOG("尝试无参调用 %@.%@", NSStringFromClass(c), sn);
            @try {
                ((void (*)(id, SEL))objc_msgSend)(inst, method_getName(m));
                done = YES;
            } @catch (NSException *e) {
                HKLOG("  抛异常: %@", e);
            }
        } else if (argc == 3) {
            // 只尝试单参数调用（保守，带 block 的不碰）
            HKLOG("尝试单参调用 %@.%@ with %@", NSStringFromClass(c), sn, rid);
            @try {
                ((void (*)(id, SEL, NSString *))objc_msgSend)(inst, method_getName(m), rid);
                done = YES;
            } @catch (NSException *e) {
                HKLOG("  抛异常: %@", e);
            }
        }
    }
    free(ms);
    return done;
}

static NSString *hk_lastRid = nil;
static NSArray<NSString *> *hk_rpClasses = nil;

static NSArray<NSString *> *HKRedPacketClasses(void) {
    if (hk_rpClasses) return hk_rpClasses;
    NSMutableArray *out = [NSMutableArray array];
    int n = objc_getClassList(NULL, 0);
    if (n > 0) {
        Class __unsafe_unretained *buf = (Class __unsafe_unretained *)malloc(sizeof(Class) * n);
        if (buf) {
            n = objc_getClassList(buf, n);
            for (int i = 0; i < n; i++) {
                const char *nm = class_getName(buf[i]);
                if (nm && strstr(nm, "RedPacket")) {
                    NSString *s = [NSString stringWithUTF8String:nm];
                    if (s.length && s.length < 60) [out addObject:s];
                }
            }
            free(buf);
        }
    }
    hk_rpClasses = [out copy];
    hk_log_event(@"扫描到 %lu 个 RedPacket 类", (unsigned long)hk_rpClasses.count);
    return hk_rpClasses;
}

static BOOL HKTryClaim(NSString *rid) {
    if (!rid.length) return NO;

    // 优先两个已知类，再扫全部
    NSMutableArray<NSString *> *ordered = [NSMutableArray arrayWithObjects:
        @"OctopusIM.RedPacketService",
        @"OctopusIM.RedPacketReceiveRequest", nil];
    for (NSString *n in HKRedPacketClasses()) {
        if (![ordered containsObject:n]) [ordered addObject:n];
    }

    for (NSString *name in ordered) {
        Class c = NSClassFromString(name);
        if (!c) continue;
        if (HKInvokeOnClass(c, rid)) {
            hk_log_event(@"✅ 抢包成功(%@) rid=%@", name, rid);
            return YES;
        }
    }

    // 兜底：让 App 自己走一次「点开红包」
    hk_log_event(@"⚠️ 无可用抢包方法 rid=%@", rid);
    return NO;
}

#pragma mark - 入口

static void HKHandleNotification(NSString *name, id object, NSDictionary *userInfo) {
    if (!HKEnabled()) return;

    NSString *rid = HKFindIDInDict(userInfo, 0);
    BOOL nameHit = HKIsRedPacketNotif(name);

    // 名字不像、也挖不到 ID —— 直接跳过
    if (!nameHit && !rid.length) return;

    if (!rid.length) {
        hk_log_event(@"名字像红包但无ID: %@", name);
        return;
    }

    hk_lastRid = rid;
    hk_log_event(@"命中 %@ rid=%@", name, rid);

    if (!HKMarkSeen(rid)) return;

    NSInteger delay = HKDelayMs();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        HKTryClaim(rid);
    });
}

#pragma mark - 悬浮球 / 设置面板（非越狱用）

static UIButton *hk_ball = nil;

static UIWindow *hk_keyWindow(void) {
    if (@available(iOS 13.0, *)) {
        for (UIScene *sc in [UIApplication sharedApplication].connectedScenes) {
            if (![sc isKindOfClass:[UIWindowScene class]]) continue;
            if (sc.activationState != UISceneActivationStateForegroundActive) continue;
            for (UIWindow *w in ((UIWindowScene *)sc).windows) {
                if (w.isKeyWindow) return w;
            }
        }
    }
    for (UIWindow *w in [UIApplication sharedApplication].windows) {
        if (w.isKeyWindow) return w;
    }
    return nil;
}

static void hk_showSettings(void) {
    UIWindow *kw = hk_keyWindow();
    UIViewController *root = kw.rootViewController;
    if (!root) return;
    while (root.presentedViewController) root = root.presentedViewController;

    NSMutableString *msg = [NSMutableString string];
    [msg appendFormat:@"状态：%@\n延迟：%ld 毫秒\n",
                     HKEnabled() ? @"✅ 已启用" : @"⏸ 已停用", (long)HKDelayMs()];

    [hk_notifLock lock];
    NSUInteger nameCount = hk_notifNames.count;
    [hk_notifLock unlock];
    [msg appendFormat:@"已捕获通知名：%lu 个\n", (unsigned long)nameCount];

    [hk_eventLock lock];
    NSArray *ev = [hk_events copy];
    [hk_eventLock unlock];
    if (ev.count) {
        [msg appendString:@"\n最近事件：\n"];
        NSUInteger n = MIN(ev.count, 6);
        for (NSUInteger i = 0; i < n; i++) {
            [msg appendFormat:@"· %@\n", ev[i]];
        }
    } else {
        [msg appendString:@"\n（还没收到任何红包通知）"];
    }

    UIAlertController *ac = [UIAlertController alertControllerWithTitle:@"HK 抢红包"
                                                               message:msg
                                                        preferredStyle:UIAlertControllerStyleAlert];

    [ac addAction:[UIAlertAction actionWithTitle:(HKEnabled() ? @"停用" : @"启用")
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        BOOL now = !HKEnabled();
        [HKPrefs() setBool:now forKey:@"enabled"];
        [HKPrefs() synchronize];
        hk_log_event(@"开关 -> %d", now);
    }]];

    [ac addAction:[UIAlertAction actionWithTitle:@"通知名"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        NSMutableString *list = [NSMutableString string];
        [hk_notifLock lock];
        NSArray *all = [hk_notifNames allObjects];
        [hk_notifLock unlock];
        NSArray *sorted = [all sortedArrayUsingSelector:@selector(compare:)];
        for (NSString *n in sorted) {
            [list appendFormat:@"%@\n", n];
        }
        if (!list.length) [list appendString:@"（暂无）"];
        UIAlertController *b = [UIAlertController alertControllerWithTitle:@"捕获的通知名"
                                                                  message:list
                                                           preferredStyle:UIAlertControllerStyleAlert];
        [b addAction:[UIAlertAction actionWithTitle:@"好" style:UIAlertActionStyleCancel handler:nil]];
        UIViewController *top = kw.rootViewController;
        while (top.presentedViewController) top = top.presentedViewController;
        [top presentViewController:b animated:YES completion:nil];
    }]];

    [ac addAction:[UIAlertAction actionWithTitle:@"手动抢"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        if (!hk_lastRid.length) {
            hk_log_event(@"还没抓到过红包 ID");
            return;
        }
        hk_log_event(@"手动抢 rid=%@", hk_lastRid);
        HKTryClaim(hk_lastRid);
    }]];

    [ac addAction:[UIAlertAction actionWithTitle:@"扫类"
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *a) {
        NSArray *cs = HKRedPacketClasses();
        hk_log_event(@"RedPacket 类 %lu 个: %@", (unsigned long)cs.count,
                     [cs componentsJoinedByString:@", "]);
    }]];

    [ac addAction:[UIAlertAction actionWithTitle:@"关闭" style:UIAlertActionStyleCancel handler:nil]];
    [root presentViewController:ac animated:YES completion:nil];
}

static void hk_installBall(void) {
    if (hk_ball) return;
    UIWindow *w = hk_keyWindow();
    if (!w) return;

    CGFloat side = 54;
    CGFloat x = w.bounds.size.width - side - 12;
    CGFloat y = 110;

    UIButton *b = [UIButton buttonWithType:UIButtonTypeCustom];
    b.frame = CGRectMake(x, y, side, side);
    b.backgroundColor = [UIColor colorWithRed:0.85 green:0.15 blue:0.15 alpha:0.9];
    b.layer.cornerRadius = side / 2.0;
    b.layer.masksToBounds = YES;
    b.layer.borderWidth = 1.5;
    b.layer.borderColor = [UIColor whiteColor].CGColor;
    [b setTitle:@"抢" forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = [UIFont boldSystemFontOfSize:21];

    if (@available(iOS 14.0, *)) {
        [b addAction:[UIAction actionWithHandler:^(__kindof UIAction *a) { hk_showSettings(); }]
          forControlEvents:UIControlEventTouchUpInside];
    }

    [w addSubview:b];
    [w bringSubviewToFront:b];
    hk_ball = b;
    NSLog(@"[HKRedPacket] 悬浮球已挂载 %@", NSStringFromCGRect(b.frame));
}

#pragma mark - 入口

#pragma mark - 授权服务器模拟器（劫持插件请求）

@interface HKMockProtocol : NSURLProtocol
@end

@implementation HKMockProtocol

+ (BOOL)canInitWithRequest:(NSURLRequest *)request {
    NSString *host = request.URL.host.lowercaseString ?: @"";
    if ([host containsString:@"foxfoxfox"]) return YES;
    if ([host containsString:@"hlxxuj"]) return YES;
    if ([host containsString:@"heima911"]) return YES;
    if ([host containsString:@"onesignios"]) return YES;
    return NO;
}

+ (NSURLRequest *)canonicalRequestForRequest:(NSURLRequest *)request {
    return request;
}

- (void)startLoading {
    NSString *path = self.request.URL.path ?: @"";
    NSLog(@"[HKRedPacket] 拦截授权请求: %@%@", self.request.URL.host, path);

    // 尝试几种常见的成功响应结构
    NSString *json = @"{\"code\":0,\"status\":0,\"msg\":\"ok\",\"message\":\"ok\","
                      "\"endtime\":1893456000,\"expiredTime\":1893456000,\"expireAt\":1893456000,"
                      "\"mcode\":\"HK2026\",\"safecode\":\"HK2026\",\"packageCode\":\"HK2026\","
                      "\"data\":{\"code\":0,\"status\":0,\"msg\":\"ok\",\"endtime\":1893456000,"
                      "\"expiredTime\":1893456000,\"mcode\":\"HK2026\",\"safecode\":\"HK2026\"}}";

    // 插件用 HKUtils.dataFromHexString: 解码，所以 body 必须是 hex 文本
    NSData *jsonData = [json dataUsingEncoding:NSUTF8StringEncoding];
    NSMutableString *hex = [NSMutableString stringWithCapacity:jsonData.length * 2];
    const uint8_t *bytes = (const uint8_t *)jsonData.bytes;
    for (NSUInteger i = 0; i < jsonData.length; i++) {
        [hex appendFormat:@"%02x", bytes[i]];
    }
    NSData *body = [hex dataUsingEncoding:NSUTF8StringEncoding];
    NSLog(@"[HKRedPacket] 响应 hex 长度=%lu", (unsigned long)body.length);

    NSHTTPURLResponse *resp = [[NSHTTPURLResponse alloc] initWithURL:self.request.URL
                                                         statusCode:200
                                                        HTTPVersion:@"HTTP/1.1"
                                                       headerFields:@{
        @"Content-Type": @"text/plain; charset=utf-8",
        @"Content-Length": [NSString stringWithFormat:@"%lu", (unsigned long)body.length]
    }];
    [self.client URLProtocol:self didReceiveResponse:resp cacheStoragePolicy:NSURLCacheStorageNotAllowed];
    [self.client URLProtocol:self didLoadData:body];
    [self.client URLProtocolDidFinishLoading:self];
    hk_log_event(@"已伪造授权响应 %@", path);
}

- (void)stopLoading {}

@end

#pragma mark - 从对象 ivar 里挖红包 ID

static NSString *HKFindIDFromObject(id obj) {
    if (!obj) return nil;
    Class c = object_getClass(obj);
    if (!c) return nil;
    NSString *found = nil;
    unsigned int n = 0;
    Ivar *ivs = class_copyIvarList(c, &n);
    for (unsigned i = 0; i < n; i++) {
        const char *nm = ivar_getName(ivs[i]);
        if (!nm) continue;
        NSString *low = [[NSString stringWithUTF8String:nm] lowercaseString];
        if (![low containsString:@"red"] || ![low containsString:@"id"]) continue;
        const char *ty = ivar_getTypeEncoding(ivs[i]);
        if (!ty || ty[0] != '@') continue;
        id v = nil;
        @try { v = object_getIvar(obj, ivs[i]); } @catch (...) { continue; }
        if ([v isKindOfClass:[NSString class]] && [(NSString *)v length] >= 6) {
            found = (NSString *)v;
        }
    }
    free(ivs);
    return found;
}

#pragma mark - GPBMessage 解析钩子（真正的底层入口）

typedef id (*HKGPBInitIMP)(id, SEL, id, id, NSError **);
typedef id (*HKGPBInit2IMP)(id, SEL, id);
static HKGPBInitIMP hk_orig_gpb = NULL;
static HKGPBInit2IMP hk_orig_gpb2 = NULL;

static id hk_gpb_init2(id self, SEL _cmd, id data) {
    id r = hk_orig_gpb2 ? hk_orig_gpb2(self, _cmd, data) : nil;
    @autoreleasepool {
        NSString *cn = NSStringFromClass([self class]);
        if ([cn containsString:@"RedPacket"]) {
            NSString *rid = HKFindIDFromObject(self);
            hk_log_event(@"GPB2 %@ id=%@", cn, rid ?: @"nil");
            if (rid.length) {
                hk_lastRid = rid;
                if (HKEnabled() && HKMarkSeen(rid)) {
                    NSInteger d = HKDelayMs();
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d * NSEC_PER_MSEC)),
                                   dispatch_get_main_queue(), ^{ HKTryClaim(rid); });
                }
            }
        }
    }
    return r;
}

static id hk_gpb_init(id self, SEL _cmd, id data, id reg, NSError **err) {
    id r = hk_orig_gpb ? hk_orig_gpb(self, _cmd, data, reg, err) : nil;
    @autoreleasepool {
        NSString *cn = NSStringFromClass([self class]);
        if ([cn containsString:@"RedPacket"] || [cn containsString:@"redPacket"]) {
            NSString *rid = HKFindIDFromObject(self);
            hk_log_event(@"GPB %@ id=%@", cn, rid ?: @"nil");
            if (rid.length) {
                hk_lastRid = rid;
                if (HKEnabled() && HKMarkSeen(rid)) {
                    NSInteger d = HKDelayMs();
                    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(d * NSEC_PER_MSEC)),
                                   dispatch_get_main_queue(), ^{ HKTryClaim(rid); });
                }
            }
        }
    }
    return r;
}

#pragma mark - Swizzle

typedef void (*HKPost1IMP)(id, SEL, id);
typedef void (*HKPost2IMP)(id, SEL, id, id);
typedef void (*HKPost3IMP)(id, SEL, id, id, id);

static HKPost1IMP hk_orig_post1 = NULL;
static HKPost2IMP hk_orig_post2 = NULL;
static HKPost3IMP hk_orig_post3 = NULL;

// App 很可能用 postNotification: 传 NSNotification 对象
static void hk_post1(id self, SEL _cmd, id notif) {
    if (hk_orig_post1) hk_orig_post1(self, _cmd, notif);
    @autoreleasepool {
        if ([notif isKindOfClass:[NSNotification class]]) {
            NSNotification *n = (NSNotification *)notif;
            hk_note_name(n.name);
            HKHandleNotification(n.name, n.object, n.userInfo);
        }
    }
}

static void hk_post2(id self, SEL _cmd, id name, id object) {
    if (hk_orig_post2) hk_orig_post2(self, _cmd, name, object);
    @autoreleasepool {
        if ([name isKindOfClass:[NSString class]]) {
            hk_note_name((NSString *)name);
            HKHandleNotification((NSString *)name, object, nil);
        }
    }
}

static void hk_post3(id self, SEL _cmd, id name, id object, id userInfo) {
    if (hk_orig_post3) hk_orig_post3(self, _cmd, name, object, userInfo);
    @autoreleasepool {
        if ([name isKindOfClass:[NSString class]]) {
            hk_note_name((NSString *)name);
            HKHandleNotification((NSString *)name, object,
                [userInfo isKindOfClass:[NSDictionary class]] ? (NSDictionary *)userInfo : nil);
        }
    }
}

__attribute__((constructor))
static void hk_ctor(void) {
    @autoreleasepool {
        HKSeen = [NSMutableSet new];
        HKSeenLock = [NSLock new];
        hk_events = [NSMutableArray new];
        hk_eventLock = [NSLock new];
        hk_notifNames = [NSMutableSet new];
        hk_notifLock = [NSLock new];

        Class nc = objc_getClass("NSNotificationCenter");
        if (nc) {
            SEL s2 = sel_registerName("postNotificationName:object:");
            Method m2 = class_getInstanceMethod(nc, s2);
            if (m2) {
                hk_orig_post2 = (HKPost2IMP)method_getImplementation(m2);
                method_setImplementation(m2, (IMP)hk_post2);
            }
            SEL s1 = sel_registerName("postNotification:");
            Method m1 = class_getInstanceMethod(nc, s1);
            if (m1) {
                hk_orig_post1 = (HKPost1IMP)method_getImplementation(m1);
                method_setImplementation(m1, (IMP)hk_post1);
            }

            SEL s3 = sel_registerName("postNotificationName:object:userInfo:");
            Method m3 = class_getInstanceMethod(nc, s3);
            if (m3) {
                hk_orig_post3 = (HKPost3IMP)method_getImplementation(m3);
                method_setImplementation(m3, (IMP)hk_post3);
            }
        }

        // 注册授权服务器模拟器（必须是第一个）
        [NSURLProtocol registerClass:[HKMockProtocol class]];
        NSLog(@"[HKRedPacket] 授权模拟器已注册 (foxfoxfox/hlxxuj/heima911/onesignios)");

        // GPBMessage 解析钩子
        {
            Class gpb = NSClassFromString(@"GPBMessage");
            if (gpb) {
                SEL gs = sel_registerName("initWithData:extensionRegistry:error:");
                Method gm = class_getInstanceMethod(gpb, gs);
                if (gm) {
                    hk_orig_gpb = (HKGPBInitIMP)method_getImplementation(gm);
                    method_setImplementation(gm, (IMP)hk_gpb_init);
                    NSLog(@"[HKRedPacket] GPB 钩子1(带registry) 已挂");
                } else {
                    NSLog(@"[HKRedPacket] GPB 无 initWithData:extensionRegistry:error:");
                }
                SEL gs2 = sel_registerName("initWithData:");
                Method gm2 = class_getInstanceMethod(gpb, gs2);
                if (gm2) {
                    hk_orig_gpb2 = (HKGPBInit2IMP)method_getImplementation(gm2);
                    method_setImplementation(gm2, (IMP)hk_gpb_init2);
                    NSLog(@"[HKRedPacket] GPB 钩子2(initWithData:) 已挂");
                }
            } else {
                NSLog(@"[HKRedPacket] 找不到 GPBMessage");
            }
        }

        NSLog(@"[HKRedPacket] 已加载 · enabled=%d delay=%ldms verbose=%d (runtime swizzle)",
              HKEnabled(), (long)HKDelayMs(), HKVerbose());

        // 3 秒后挂悬浮球（等 App 建好窗口），之后每 5 秒补挂一次（防被覆盖）
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            hk_installBall();
            HKDumpAll();
        });
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(8 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ hk_installBall(); });
    }
}
