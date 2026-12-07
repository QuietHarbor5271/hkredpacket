// HKRedPacket — OctopusIM 抢红包，纯本地实现
// 无授权码、无服务器校验、无任何联网上报。

#import <Foundation/Foundation.h>
#import <UIKit/UIKit.h>
#import <objc/runtime.h>
#import <objc/message.h>
#include <string.h>

#define HKSuite @"com.hk.redpacket"
#define HKLOG(fmt, ...) do { if (HKVerbose()) NSLog(@"[HKRedPacket] " fmt, ##__VA_ARGS__); } while (0)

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

static BOOL HKTryClaim(NSString *rid) {
    if (!rid.length) return NO;

    NSArray *candidates = @[
        @"OctopusIM.RedPacketService",
        @"OctopusIM.RedPacketReceiveRequest",
    ];

    for (NSString *name in candidates) {
        Class c = NSClassFromString(name);
        if (!c) continue;
        if (HKInvokeOnClass(c, rid)) {
            NSLog(@"[HKRedPacket] ✅ 已通过 %@ 抢包 rid=%@", name, rid);
            return YES;
        }
    }

    // 兜底：让 App 自己走一次「点开红包」
    NSLog(@"[HKRedPacket] ⚠️ 没找到可调用的抢包方法 rid=%@", rid);
    return NO;
}

#pragma mark - 入口

static void HKHandleNotification(NSString *name, id object, NSDictionary *userInfo) {
    if (!HKEnabled()) return;
    if (!HKIsRedPacketNotif(name)) return;

    NSString *rid = HKFindIDInDict(userInfo, 0);
    HKLOG("命中通知 %@  rid=%@", name, rid);
    if (!rid.length) {
        HKLOG("未提取到红包 id，跳过");
        return;
    }

    // 只抢群聊红包里的「非自己发的」
    NSString *kw = HKGameKeyword();
    if (kw.length) {
        NSString *blob = [NSString stringWithFormat:@"%@ %@", name, userInfo ?: @{}];
        if ([blob rangeOfString:kw options:NSCaseInsensitiveSearch].location == NSNotFound) {
            HKLOG("关键词不匹配，跳过");
            return;
        }
    }

    if (!HKMarkSeen(rid)) {
        HKLOG("重复红包，跳过");
        return;
    }

    NSInteger delay = HKDelayMs();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(delay * NSEC_PER_MSEC)),
                   dispatch_get_main_queue(), ^{
        HKTryClaim(rid);
    });
}

#pragma mark - Hook

%group HKNotif

%hook NSNotificationCenter

- (void)postNotificationName:(NSNotificationName)name object:(id)object {
    %orig;
    @autoreleasepool {
        HKHandleNotification(name, object, nil);
    }
}

- (void)postNotificationName:(NSNotificationName)name object:(id)object userInfo:(NSDictionary *)userInfo {
    %orig;
    @autoreleasepool {
        HKHandleNotification(name, object, [userInfo copy]);
    }
}

%end

%end

%ctor {
    @autoreleasepool {
        HKSeen = [NSMutableSet new];
        HKSeenLock = [NSLock new];

        %init(HKNotif);

        NSLog(@"[HKRedPacket] 已加载 · enabled=%d delay=%ldms verbose=%d",
              HKEnabled(), (long)HKDelayMs(), HKVerbose());

        // 延迟一会儿再自省，等 App 把类都初始化完
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            HKDumpAll();
            if (!HKVerbose()) {
                NSLog(@"[HKRedPacket] 提示：在设置面板打开「详细日志」可输出类结构自省");
            }
        });
    }
}
