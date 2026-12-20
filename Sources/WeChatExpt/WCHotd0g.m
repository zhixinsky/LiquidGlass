//
//  WCHotd0g.m
//  WCDuoGlass 2.0 · hotd0g 后端
//
//  改编自：
//    lostfnm/hotd0g — Hotd0gShim.m（GPL-3.0），© 2026 Simon Münch
//    iOSVNNews/M7C10 — WQHotd0gBridge.m（GPL-3.0-or-later）
//
//  改动：
//    - 去掉 worse_query 回退，只保留 hotd0g 一条链；
//    - 载体兜底不再经 worse_query 进入 AppGroup 根，改用本 App 自己可访问的
//      App Group 容器（File Provider Storage）与本 App 的 iCloud 容器；
//    - 增加诊断报告、目录枚举、可访问性实测与失败缓存。
//

#import "WCHotd0g.h"

#import <TargetConditionals.h>
#import <dirent.h>
#import <dlfcn.h>
#import <errno.h>
#import <fcntl.h>
#import <stdatomic.h>
#import <stdlib.h>
#import <string.h>
#import <sys/stat.h>
#import <sys/xattr.h>
#import <unistd.h>

extern int64_t sandbox_extension_consume(const char *token);

typedef struct __SecTask *WCTaskRef;
extern WCTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(WCTaskRef task, CFStringRef entitlement, CFErrorRef *error);

@interface NSXPCConnection (WCHotd0g)
- (instancetype)initWithMachServiceName:(NSString *)name options:(NSUInteger)options;
- (void)setRemoteObjectInterface:(id)remoteInterface;
- (void)setInterruptionHandler:(void (^)(void))handler;
- (void)setInvalidationHandler:(void (^)(void))handler;
- (void)resume;
- (void)invalidate;
- (id)remoteObjectProxyWithErrorHandler:(void (^)(NSError *error))handler;
@end

@interface NSXPCInterface (WCHotd0g)
+ (id)interfaceWithProtocol:(Protocol *)protocol;
- (void)setClasses:(NSSet<Class> *)classes forSelector:(SEL)sel argumentIndex:(NSUInteger)arg ofReply:(BOOL)ofReply;
- (NSSet<Class> *)classesForSelector:(SEL)sel argumentIndex:(NSUInteger)arg ofReply:(BOOL)ofReply;
@end

@protocol WCHDVoiceShortcuts <NSObject>
- (void)getVoiceShortcutsWithCompletion:(void (^)(NSArray *shortcuts, NSError *error))completion;
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(id wrapper, NSData *bookmark, NSError *error))completion;
@end

#pragma mark - 日志

static NSMutableString *gHDLog = nil;
static NSLock *gHDLogLock = nil;

static void WCHDLogInit(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        gHDLog = [NSMutableString new];
        gHDLogLock = [NSLock new];
    });
}

static void HDLog(NSString *fmt, ...)
{
    WCHDLogInit();
    va_list ap;
    va_start(ap, fmt);
    NSString *line = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    [gHDLogLock lock];
    if (gHDLog.length > 24000) {
        [gHDLog deleteCharactersInRange:NSMakeRange(0, 12000)];
    }
    [gHDLog appendFormat:@"[hotd0g] %@\n", line];
    [gHDLogLock unlock];
    NSLog(@"[hotd0g] %@", line);
}

static NSString *WCHDLogText(void)
{
    WCHDLogInit();
    [gHDLogLock lock];
    NSString *text = [gHDLog copy];
    [gHDLogLock unlock];
    return text ?: @"";
}

#pragma mark - 路径与状态

static NSString *HDNorm(NSString *path)
{
    NSString *std = path.stringByStandardizingPath ?: @"";
    if ([std isEqualToString:@"/var"] || [std hasPrefix:@"/var/"]) {
        return [@"/private" stringByAppendingString:std];
    }
    return std;
}

static BOOL HDIsSupportedPath(NSString *canonical)
{
    return [canonical isEqualToString:@"/private/var/mobile"]
        || [canonical isEqualToString:@"/private/var/mobile/Containers"]
        || [canonical hasPrefix:@"/private/var/mobile/Containers/"]
        || [canonical isEqualToString:@"/private/var/mobile/Media"]
        || [canonical hasPrefix:@"/private/var/mobile/Media/"]
        || [canonical isEqualToString:@"/private/var/mobile/Library"]
        || [canonical hasPrefix:@"/private/var/mobile/Library/"];
}

static atomic_int gHDAvailable = 0;      // 0 未知 / 1 可用 / -1 上次失败
static CFAbsoluteTime gHDLastFailure = 0;

#if TARGET_OS_IPHONE && !TARGET_OS_SIMULATOR

static NSLock *gHDLock = nil;
static id gHDConn = nil;
static id<WCHDVoiceShortcuts> gHDProxy = nil;
static NSMutableSet<NSString *> *gHDGranted = nil;
static NSMutableSet<NSString *> *gHDFailed = nil;
static NSMutableDictionary<NSString *, NSNumber *> *gHDInodes = nil;
static NSData *gHDCarrierBM = nil;
static NSString *gHDCarrierBlob = nil;
static NSString *gHDCarrierSource = nil;
static NSString *gHDStatus = nil;
static BOOL gHDTriedRootInodeScan = NO;

static void HDInitState(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        WCHDLogInit();
        gHDLock = [NSLock new];
        gHDGranted = [NSMutableSet new];
        gHDFailed = [NSMutableSet new];
        gHDInodes = [NSMutableDictionary new];
    });
}

static void HDSetStatus(NSString *summary)
{
    HDInitState();
    [gHDLock lock];
    gHDStatus = [summary copy];
    [gHDLock unlock];
}

#pragma mark - 环境加载

static void HDLoadFrameworks(void)
{
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        const char *paths[] = {
            "/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts",
            "/System/Library/PrivateFrameworks/LinkServices.framework/LinkServices",
            "/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
            "/System/Library/Frameworks/FileProvider.framework/FileProvider",
        };
        for (size_t i = 0; i < sizeof(paths) / sizeof(paths[0]); i++) {
            (void)dlopen(paths[i], RTLD_NOW);
        }
    });
}

static int HDMachLookupStatus(const char *service)
{
    typedef int (*sb_check_fn)(pid_t, const char *, int, ...);
    static sb_check_fn fn = NULL;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        fn = (sb_check_fn)dlsym(RTLD_DEFAULT, "sandbox_check");
    });
    if (!fn) return -1;
    // SANDBOX_FILTER_GLOBAL_NAME = 2
    return fn(getpid(), "mach-lookup", 2, service);
}


/// App Groups 列表（诊断用，和 WCSandbox 的 WCEntitledAppGroups 等价）。
static NSArray<NSString *> *WCEntitledAppGroupsCompat(void)
{
    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    WCTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return groups;
    CFTypeRef v = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
    CFRelease(task);
    if (!v) return groups;
    if (CFGetTypeID(v) == CFArrayGetTypeID()) {
        for (id g in CFBridgingRelease(v)) if ([g isKindOfClass:[NSString class]]) [groups addObject:g];
    } else {
        CFRelease(v);
    }
    return groups;
}

static BOOL HDBoolEnt(CFStringRef key)
{
    WCTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (!task) return NO;
    CFTypeRef v = SecTaskCopyValueForEntitlement(task, key, NULL);
    CFRelease(task);
    if (!v) return NO;
    BOOL ok = (CFGetTypeID(v) == CFBooleanGetTypeID()) && CFBooleanGetValue((CFBooleanRef)v);
    CFRelease(v);
    return ok;
}

/// LiveContainer 会把 Guest App 的家目录嵌在宿主 App 的 Documents 下：
///   /var/mobile/Containers/Data/Application/<LC-UUID>/Documents/Data/Application/<guest-UUID>
static BOOL HDRunningInLiveContainer(void)
{
    NSString *home = NSHomeDirectory() ?: @"";
    if ([home containsString:@"/Documents/Data/Application/"]) return YES;
    NSString *tmp = NSTemporaryDirectory() ?: @"";
    return [tmp containsString:@"/Documents/Data/Application/"];
}

NSString *WCHDSignatureSnapshot(void)
{
    WCTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    NSString *appid = @"?";
    NSString *groups = @"-";
    if (task) {
        CFTypeRef v = SecTaskCopyValueForEntitlement(task, CFSTR("application-identifier"), NULL);
        if (v && CFGetTypeID(v) == CFStringGetTypeID()) appid = [NSString stringWithFormat:@"%@", (__bridge NSString *)v];
        if (v) CFRelease(v);
        v = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.security.application-groups"), NULL);
        if (v) {
            NSArray *list = [(__bridge id)v isKindOfClass:NSArray.class] ? (__bridge NSArray *)v : nil;
            groups = list.count ? [list componentsJoinedByString:@","] : @"(空)";
            CFRelease(v);
        }
        CFRelease(task);
    }
    return [NSString stringWithFormat:@"appid=%@ dev=%d runtime=%@ groups=%@",
            appid,
            HDBoolEnt(CFSTR("get-task-allow")) ? 1 : 0,
            HDRunningInLiveContainer() ? @"LiveContainer" : @"普通安装",
            groups];
}

#pragma mark - XPC 连接

/// 按 blobswap / hotd0g 原版的顺序：resume → remoteObjectProxy → 第一次调用再取一次 proxy。
/// 不调用 -invalidate（原版也没有），连接失效时由 invalidationHandler 清状态。
static BOOL HDProbeConnection(NSData *probeBM,
                              id _Nullable *outConn,
                              id<WCHDVoiceShortcuts> _Nullable *outProxy,
                              NSString *_Nullable *outError,
                              NSInteger *outCode)
{
    Class connCls = NSClassFromString(@"NSXPCConnection");
    Class ifaceCls = NSClassFromString(@"NSXPCInterface");
    if (!connCls || !ifaceCls) {
        if (outError) *outError = @"NSXPCConnection 不可用";
        return NO;
    }

    id conn = [[connCls alloc] initWithMachServiceName:@"com.apple.siri.VoiceShortcuts.xpc" options:0];
    if (!conn) {
        if (outError) *outError = @"initWithMachServiceName 返回 nil";
        return NO;
    }

    Protocol *realProto = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
    id iface = [ifaceCls interfaceWithProtocol:realProto ?: @protocol(WCHDVoiceShortcuts)];
    HDLog(@"接口：%@", realProto ? @"真实 VCVoiceShortcutManagerXPCInterface" : @"本地协议");

    [conn setRemoteObjectInterface:iface];
    [conn setInterruptionHandler:^{
        HDLog(@"VoiceShortcuts XPC interrupted（内核沙盒中断，通常是签名权限问题）");
        HDLog(@"签名权限快照：%@", WCHDSignatureSnapshot());
    }];
    [conn setInvalidationHandler:^{
        HDLog(@"VoiceShortcuts XPC invalidated");
        if (!gHDLock) return;
        [gHDLock lock];
        gHDProxy = nil;
        gHDConn = nil;
        [gHDLock unlock];
    }];
    [conn resume];

    // 与 blobswap 一致：proxy 用 errorHandler 版本，第一次调用前再取一次。
    id proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *e) {
        HDLog(@"proxy 错误：%@ %ld %@", e.domain, (long)e.code, e.localizedDescription ?: @"");
    }];
    id callProxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *e) {
        HDLog(@"proxy 错误（调用）：%@ %ld", e.domain, (long)e.code);
    }];

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block BOOL replied = NO;
    __block NSError *probeError = nil;
    [callProxy resolveBookmarkData:probeBM completion:^(id __unused wrapper, NSData * __unused replyBM, NSError *error) {
        replied = YES;
        if (error) probeError = error;
        dispatch_semaphore_signal(sem);
    }];
    BOOL timedOut = dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
        (int64_t)(5.0 * NSEC_PER_SEC))) != 0;

    if (timedOut || !replied) {
        if (probeError) (void)probeError;
        if (outCode) *outCode = timedOut ? -1001 : -1;
        if (outError) *outError = timedOut ? @"VoiceShortcuts XPC 超时（5s）" : @"VoiceShortcuts XPC 无回复";
        return NO;
    }
    if (probeError.code == 4097) {
        if (outCode) *outCode = 4097;
        if (outError) *outError = [NSString stringWithFormat:@"%@ %ld", probeError.domain, (long)probeError.code];
        return NO;
    }
    if (probeError) {
        // 通道是通的，只是这份书签被拒——留给具体路线处理。
        HDLog(@"探测书签被拒（通道正常）：%@ %ld", probeError.domain, (long)probeError.code);
    }

    if (outConn) *outConn = conn;
    if (outProxy) *outProxy = proxy;
    return YES;
}

static BOOL HDConnect(NSString *_Nullable *outError)
{
    HDInitState();
    [gHDLock lock];
    if (gHDProxy && gHDConn) {
        [gHDLock unlock];
        return YES;
    }
    [gHDLock unlock];

    HDLoadFrameworks();
    NSString *tmp = NSTemporaryDirectory() ?: NSHomeDirectory();
    NSData *selfBM = [[NSURL fileURLWithPath:tmp] bookmarkDataWithOptions:0
                                        includingResourceValuesForKeys:nil
                                                         relativeToURL:nil
                                                                 error:nil];
    if (!selfBM.length) {
        if (outError) *outError = @"本进程临时目录书签生成失败";
        return NO;
    }

    id conn = nil;
    id<WCHDVoiceShortcuts> proxy = nil;
    NSString *err = nil;
    NSInteger code = 0;

    BOOL ok = HDProbeConnection(selfBM, &conn, &proxy, &err, &code);
    if (!ok && code == 4097) {
        // 原版 hotd0g 会重试一次：串行守护进程刚被拉起时第一次调用会被打断。
        usleep(200000);
        ok = HDProbeConnection(selfBM, &conn, &proxy, &err, &code);
    }

    if (!ok) {
        int machCheck = HDMachLookupStatus("com.apple.siri.VoiceShortcuts.xpc");
        NSString *snapshot = WCHDSignatureSnapshot();
        NSString *hint = @"";
        if (code == 4097) {
            if (!HDRunningInLiveContainer()) {
                hint = @"; 本工具需要在 LiveContainer 容器里运行：普通签名会让 VoiceShortcuts XPC 在 resume 时被内核中断";
            } else {
                hint = @"; 已在 LiveContainer 中仍被拒：确认 LC 本体是开发签名（get-task-allow=1），并重启 App 再试";
            }
        }
        NSString *msg = [NSString stringWithFormat:@"%@ [sb=%d %@]%@",
                         err ?: @"VoiceShortcuts XPC 失败", machCheck, snapshot, hint];
        HDLog(@"连接失败：%@ (bundle=%@)", msg, NSBundle.mainBundle.bundleIdentifier ?: @"?");
        if (outError) *outError = msg;
        HDSetStatus([@"连接失败：" stringByAppendingString:msg]);
        return NO;
    }

    [gHDLock lock];
    gHDConn = conn;
    gHDProxy = proxy;
    [gHDLock unlock];
    HDLog(@"已连接 com.apple.siri.VoiceShortcuts.xpc");
    return YES;
}

static int64_t HDConsumeScope(NSData *scope)
{
    if (!scope.length) return -1;
    NSMutableData *nul = [scope mutableCopy];
    char z = 0;
    [nul appendBytes:&z length:1];
    return sandbox_extension_consume((const char *)nul.bytes);
}

/// 解析书签。返回 wrapper 里的 scope（并在内部把 promise/original scope 也消费掉）。
static BOOL HDResolveBookmark(NSData *bm, NSString **outURL, NSData **outScope,
                              NSTimeInterval timeout, NSString **outError)
{
    if (!bm.length) {
        if (outError) *outError = @"书签为空";
        return NO;
    }
    if (!HDConnect(outError)) return NO;

    id conn = nil;
    id<WCHDVoiceShortcuts> proxy = nil;
    [gHDLock lock];
    conn = gHDConn;
    proxy = gHDProxy;
    [gHDLock unlock];
    if (!conn || !proxy) {
        if (outError) *outError = @"没有 VoiceShortcuts 代理";
        return NO;
    }

    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    __block NSString *resolved = nil;
    __block NSData *scope = nil;
    __block NSData *promiseScope = nil;
    __block NSData *originalScope = nil;
    __block NSError *resolveError = nil;
    __block NSString *kvcError = nil;

    id callProxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *err) {
        resolveError = err;
        dispatch_semaphore_signal(sem);
    }];
    [callProxy resolveBookmarkData:bm completion:^(id wrapper, NSData * __unused replyBM, NSError *error) {
        if (wrapper) {
            @try {
                scope = [wrapper valueForKey:@"scope"];
                resolved = [[wrapper valueForKey:@"url"] path];
                promiseScope = [wrapper valueForKey:@"promiseScope"];
                id orig = [wrapper valueForKey:@"originalDocumentURLWrapper"];
                originalScope = [orig valueForKey:@"scope"];
            } @catch (NSException *ex) {
                kvcError = ex.reason;
            }
        }
        if (error) resolveError = error;
        dispatch_semaphore_signal(sem);
    }];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, (int64_t)(timeout * NSEC_PER_SEC))) != 0) {
        if (outError) *outError = @"resolveBookmarkData 超时";
        return NO;
    }
    if (promiseScope.length) (void)HDConsumeScope(promiseScope);
    if (originalScope.length) (void)HDConsumeScope(originalScope);
    if (!scope.length && outError && !(*outError).length) {
        *outError = kvcError.length
            ? kvcError
            : (resolveError
                ? [NSString stringWithFormat:@"%@ %ld", resolveError.domain, (long)resolveError.code]
                : @"没有 scope token");
    }
    if (outURL) *outURL = resolved;
    if (outScope) *outScope = scope;
    return scope.length > 0;
}

#pragma mark - 书签序列化（与 Hotd0gShim 字节级一致）

static uint32_t HDRead32(NSData *d, NSUInteger off, BOOL *ok)
{
    if (off + 4 > d.length) { *ok = NO; return 0; }
    uint32_t v = 0;
    [d getBytes:&v range:NSMakeRange(off, 4)];
    return OSSwapLittleToHostInt32(v);
}

static uint32_t HDKeyOffset(NSData *bm, NSUInteger hdr, uint32_t key)
{
    BOOL ok = YES;
    uint32_t tocOff = HDRead32(bm, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t next  = HDRead32(bm, t + 12, &ok);
        uint32_t count = HDRead32(bm, t + 16, &ok);
        if (!ok || count > 256) break;
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = HDRead32(bm, e, &ok);
            uint32_t o = HDRead32(bm, e + 4, &ok);
            if (!ok) break;
            if (k == key) return o;
        }
        tocOff = next;
    }
    return UINT32_MAX;
}

static uint32_t HDAppend(NSMutableData *body, uint32_t type, const void *data, uint32_t len)
{
    while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
    uint32_t off = (uint32_t)body.length;
    uint32_t l = OSSwapHostToLittleInt32(len);
    uint32_t t = OSSwapHostToLittleInt32(type);
    [body appendBytes:&l length:4];
    [body appendBytes:&t length:4];
    if (len) [body appendBytes:data length:len];
    while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
    return off;
}

static uint32_t HDEmit(NSData *src, NSUInteger hdr, uint32_t oldOff,
                       NSMutableData *body, NSMutableDictionary *memo,
                       uint32_t leafOldOff, NSData *leafReplacement,
                       uint32_t leafType, BOOL *bad)
{
    if (*bad) return 0;
    if (oldOff == leafOldOff && leafReplacement) {
        return HDAppend(body, leafType, leafReplacement.bytes, (uint32_t)leafReplacement.length);
    }
    NSNumber *seen = memo[@(oldOff)];
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = hdr + oldOff;
    uint32_t len  = HDRead32(src, base, &ok);
    uint32_t type = HDRead32(src, base + 4, &ok);
    if (!ok || base + 8 + len > src.length) { *bad = YES; return 0; }

    uint32_t newOff;
    if (type == 0x0601) {
        NSMutableArray *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= len; i += 4) {
            uint32_t c = HDRead32(src, base + 8 + i, &ok);
            if (!ok) { *bad = YES; return 0; }
            [children addObject:@(HDEmit(src, hdr, c, body, memo, leafOldOff, leafReplacement, leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offs = [NSMutableData data];
        for (NSNumber *n in children) {
            uint32_t v = OSSwapHostToLittleInt32(n.unsignedIntValue);
            [offs appendBytes:&v length:4];
        }
        newOff = HDAppend(body, 0x0601, offs.bytes, (uint32_t)offs.length);
    } else {
        newOff = HDAppend(body, type, (const uint8_t *)src.bytes + base + 8, len);
    }
    memo[@(oldOff)] = @(newOff);
    return newOff;
}

static NSData *_Nullable HDRecordFor(NSData *bm, uint32_t key)
{
    BOOL ok = YES;
    uint32_t hdr = HDRead32(bm, 12, &ok);
    if (!ok) return nil;
    uint32_t off = HDKeyOffset(bm, hdr, key);
    if (off == UINT32_MAX) return nil;
    NSUInteger base = hdr + off;
    uint32_t len  = HDRead32(bm, base, &ok);
    if (!ok || base + 8 + len > bm.length) return nil;
    return [bm subdataWithRange:NSMakeRange(base + 8, len)];
}

/// 把 0x2070（FileProvider 标识符）整条记录换成 newRec，其余记录原样重写。
static NSData *_Nullable HDRebuildWithKey(NSData *src, uint32_t key, NSData *newRec, uint32_t newType)
{
    BOOL ok = YES;
    uint32_t hdr = HDRead32(src, 12, &ok);
    if (!ok || hdr < 16 || hdr > src.length) return nil;
    uint32_t targetOff = HDKeyOffset(src, hdr, key);

    NSMutableArray *tocIDs = [NSMutableArray array];
    NSMutableArray *tocEntries = [NSMutableArray array];
    uint32_t tocOff = HDRead32(src, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t tid = HDRead32(src, t + 8, &ok);
        uint32_t next = HDRead32(src, t + 12, &ok);
        uint32_t count = HDRead32(src, t + 16, &ok);
        if (!ok || count > 256) return nil;
        NSMutableArray *ents = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = HDRead32(src, e, &ok);
            uint32_t o = HDRead32(src, e + 4, &ok);
            if (!ok) return nil;
            [ents addObject:@[@(k), @(o)]];
        }
        [tocIDs addObject:@(tid)];
        [tocEntries addObject:ents];
        tocOff = next;
    }
    if (!tocIDs.count) return nil;
    if (targetOff == UINT32_MAX && newRec) {
        NSMutableArray *primary = tocEntries[0];
        if (primary.count >= 256) return nil;
        [primary addObject:@[@(key), @(UINT32_MAX)]];
    }

    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray *newEntries = [NSMutableArray array];
    for (NSArray *ents in tocEntries) {
        NSMutableArray *ne = [NSMutableArray array];
        for (NSArray *kv in ents) {
            uint32_t k = [kv[0] unsignedIntValue];
            uint32_t o = [kv[1] unsignedIntValue];
            uint32_t n = HDEmit(src, hdr, o, body, memo,
                                newRec ? targetOff : UINT32_MAX, newRec, newType, &bad);
            if (bad) return nil;
            [ne addObject:@[@(k), @(n)]];
        }
        [newEntries addObject:ne];
    }

    NSMutableArray *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) { uint8_t z = 0; [body appendBytes:&z length:1]; }
        [tocOffsets addObject:@(body.length)];
        NSArray *ne = newEntries[i];
        uint32_t count = (uint32_t)ne.count;
        uint32_t size = 20 + count * 12 - 8;
        uint32_t magic = 0xfffffffeU;
        uint32_t tid = [tocIDs[i] unsignedIntValue];
        uint32_t next = 0;
        uint32_t v;
        v = OSSwapHostToLittleInt32(size);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(magic); [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(tid);   [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(next);  [body appendBytes:&v length:4];
        v = OSSwapHostToLittleInt32(count); [body appendBytes:&v length:4];
        for (NSArray *kv in ne) {
            v = OSSwapHostToLittleInt32([kv[0] unsignedIntValue]); [body appendBytes:&v length:4];
            v = OSSwapHostToLittleInt32([kv[1] unsignedIntValue]); [body appendBytes:&v length:4];
            v = 0; [body appendBytes:&v length:4];
        }
    }
    for (NSUInteger i = 0; i + 1 < tocOffsets.count; i++) {
        uint32_t nextOff = OSSwapHostToLittleInt32([tocOffsets[i + 1] unsignedIntValue]);
        [body replaceBytesInRange:NSMakeRange([tocOffsets[i] unsignedIntValue] + 12, 4)
                        withBytes:&nextOff length:4];
    }
    uint32_t firstTOC = OSSwapHostToLittleInt32([tocOffsets[0] unsignedIntValue]);
    [body replaceBytesInRange:NSMakeRange(0, 4) withBytes:&firstTOC length:4];

    NSMutableData *outBM = [NSMutableData dataWithBytes:src.bytes length:hdr];
    [outBM appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)outBM.length);
    [outBM replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return outBM;
}

static BOOL HDParseFPBlob(NSString *fpid, NSString **outBlob)
{
    if (![fpid hasPrefix:@"fp:/"]) return NO;
    NSRange provRange = [fpid rangeOfString:@"/com." options:0 range:NSMakeRange(4, fpid.length - 4)];
    if (provRange.location != NSNotFound && provRange.location > 4) {
        NSString *blob = [fpid substringWithRange:NSMakeRange(4, provRange.location - 4)];
        if (blob.length > 0) {
            if (outBlob) *outBlob = blob;
            return YES;
        }
    }
    NSArray<NSString *> *parts = [fpid componentsSeparatedByString:@"/"];
    if (parts.count >= 4 && [parts[1] length] > 0) {
        if (outBlob) *outBlob = parts[1];
        return YES;
    }
    return NO;
}

#pragma mark - FileProvider 载体（真实 blob 来源）

static BOOL HDExtractCarrier(NSString *path, NSData **outBM, NSString **outBlob)
{
    NSError *err = nil;
    NSData *bm = [[NSURL fileURLWithPath:path] bookmarkDataWithOptions:0
                                        includingResourceValuesForKeys:nil
                                                         relativeToURL:nil
                                                                 error:&err];
    if (!bm.length) {
        HDLog(@"载体：%@ 生成书签失败（%@ %ld）", path,
              err.domain ?: @"?", (long)(err ? err.code : 0));
        return NO;
    }
    NSData *rec = HDRecordFor(bm, 0x2070);
    NSString *fpid = rec.length ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
    if (HDParseFPBlob(fpid, outBlob)) {
        if (outBM) *outBM = bm;
        HDLog(@"载体：%@ → fp 标识符 %lu 字节", path, (unsigned long)fpid.length);
        return YES;
    }
    return NO;
}

static BOOL HDScanCarrierDir(NSString *dirPath, NSUInteger maxDepth, NSData **outBM, NSString **outBlob)
{
    if (HDExtractCarrier(dirPath, outBM, outBlob)) return YES;
    if (maxDepth == 0) return NO;
    NSArray<NSString *> *entries = [NSFileManager.defaultManager contentsOfDirectoryAtPath:dirPath error:nil];
    NSUInteger checked = 0;
    for (NSString *entry in entries) {
        if ([entry hasPrefix:@"."]) continue;
        NSString *child = [dirPath stringByAppendingPathComponent:entry];
        if (HDExtractCarrier(child, outBM, outBlob)) return YES;
        if (maxDepth > 1 && HDScanCarrierDir(child, maxDepth - 1, outBM, outBlob)) return YES;
        if (++checked >= 16) break;
    }
    return NO;
}

/// 本 App 自己本来就能访问的候选目录：自己的 iCloud 容器、自己 App Group 的 File Provider Storage。
static NSArray<NSString *> *HDOwnCarrierDirs(void)
{
    NSMutableArray<NSString *> *dirs = [NSMutableArray array];
    NSString *home = NSHomeDirectory();
    if (home.length) {
        [dirs addObject:[home stringByAppendingPathComponent:@"Library/Mobile Documents"]];
        [dirs addObject:[home stringByAppendingPathComponent:@"Documents"]];
    }
    // 本 App 若带 iCloud Documents 能力，自己的 ubiquity 容器也是 FileProvider 载体。
    NSURL *ubiquity = [NSFileManager.defaultManager URLForUbiquityContainerIdentifier:nil];
    if (ubiquity.path.length) [dirs addObject:ubiquity.path];
    id groups = nil;
    WCTaskRef task = SecTaskCreateFromSelf(kCFAllocatorDefault);
    if (task) {
        groups = CFBridgingRelease(SecTaskCopyValueForEntitlement(
            task, CFSTR("com.apple.security.application-groups"), NULL));
        CFRelease(task);
    }
    NSArray *list = [groups isKindOfClass:NSArray.class] ? groups
                   : ([groups isKindOfClass:NSString.class] ? @[groups] : @[]);
    for (NSString *g in list) {
        if (![g isKindOfClass:NSString.class]) continue;
        NSURL *url = [NSFileManager.defaultManager containerURLForSecurityApplicationGroupIdentifier:g];
        if (!url) continue;
        [dirs addObject:[url.path stringByAppendingPathComponent:@"File Provider Storage"]];
    }
    return dirs;
}

/// 在 App 自己的 Documents 里放一个文件，尝试拿它当载体。
/// 普通安装时 App 自己的容器不是 FileProvider 域，书签通常没有 0x2070；
/// 但打开 UIFileSharingEnabled 后它会在「文件 → 我的 iPhone」里出现，
/// 用选择器选同一个文件时拿到的就是 FileProvider 书签（有 0x2070）。
static BOOL HDTryInternalFileCarrier(NSData **outBM, NSString **outBlob)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSString *docs = [NSHomeDirectory() stringByAppendingPathComponent:@"Documents"];
    [fm createDirectoryAtPath:docs withIntermediateDirectories:YES attributes:nil error:nil];
    NSString *path = [docs stringByAppendingPathComponent:@"载体.txt"];
    if (![fm fileExistsAtPath:path]) {
        NSString *text = [NSString stringWithFormat:@"WCDuoGlass carrier %@\n", NSUUID.UUID.UUIDString];
        [text writeToFile:path atomically:YES encoding:NSUTF8StringEncoding error:nil];
    }
    if ([fm fileExistsAtPath:path] && HDExtractCarrier(path, outBM, outBlob)) return YES;
    if (HDExtractCarrier(docs, outBM, outBlob)) return YES;
    HDLog(@"内部载体（Documents/载体.txt）书签没有 fp 标识符——App 自己的容器不是 FileProvider 域，属正常");
    return NO;
}

static BOOL HDEnsureCarrier(NSString **outReason)
{
    HDInitState();
    [gHDLock lock];
    if (gHDCarrierBM && gHDCarrierBlob) {
        [gHDLock unlock];
        return YES;
    }
    [gHDLock unlock];

    NSData *bm = nil;
    NSString *blob = nil;
    NSString *source = nil;
    NSMutableArray<NSString *> *notes = [NSMutableArray array];

    // 0) 本 App 的 Documents（Files 暴露时可能直接是 FileProvider 域）
    if (HDTryInternalFileCarrier(&bm, &blob)) {
        source = @"本 App Documents（自动）";
    }

    // 1) 系统 Mobile Documents（M7C10 主路径：iCloud Drive 已初始化时可用）
    NSString *docs = @"/private/var/mobile/Library/Mobile Documents";
    NSError *docsErr = nil;
    NSData *docsBM = bm ? nil : [[NSURL fileURLWithPath:docs] bookmarkDataWithOptions:0
                                            includingResourceValuesForKeys:nil
                                                             relativeToURL:nil
                                                                     error:&docsErr];
    if (docsBM.length) {
        NSData *rec = HDRecordFor(docsBM, 0x2070);
        NSString *fpid = rec.length ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
        if (HDParseFPBlob(fpid, &blob)) {
            bm = docsBM;
            source = @"Mobile Documents";
        }
    } else {
        [notes addObject:[NSString stringWithFormat:@"Mobile Documents 书签失败（%@ %ld）",
                          docsErr.domain ?: @"?", (long)(docsErr ? docsErr.code : 0)]];
    }

    // 2) com~apple~CloudDocs
    if (!bm) {
        NSString *cloudDocs = [docs stringByAppendingPathComponent:@"com~apple~CloudDocs"];
        if (HDExtractCarrier(cloudDocs, &bm, &blob)) {
            source = @"com~apple~CloudDocs";
        } else if (HDScanCarrierDir(docs, 2, &bm, &blob)) {
            source = @"Mobile Documents 子目录";
        }
    }

    // 3) 自己本来就有权限的目录（自己的 iCloud 容器 / App Group 的 File Provider Storage）
    if (!bm) {
        for (NSString *dir in HDOwnCarrierDirs()) {
            if (HDExtractCarrier(dir, &bm, &blob)) {
                source = dir;
                break;
            }
            if (HDScanCarrierDir(dir, 2, &bm, &blob)) {
                source = [dir stringByAppendingString:@"（子目录）"];
                break;
            }
        }
    }

    if (!bm || !blob.length) {
        NSString *detail = notes.count
            ? [notes componentsJoinedByString:@"；"]
            : @"自动路径都不可见：沙盒里看不到系统的 Mobile Documents，本 App 也没有 iCloud 容器";
        NSString *reason = [NSString stringWithFormat:
            @"没有可用的 FileProvider 载体（%@）。请点「选择载体文件」，"
            @"用「文件」App 选一个 iCloud 云盘或「我的 iPhone」里的文件。", detail];
        HDLog(@"%@", reason);
        HDSetStatus(reason);
        if (outReason) *outReason = reason;
        return NO;
    }

    [gHDLock lock];
    gHDCarrierBM = bm;
    gHDCarrierBlob = blob;
    gHDCarrierSource = source;
    [gHDLock unlock];
    HDSetStatus([NSString stringWithFormat:@"可用（载体：%@）", source ?: @"FileProvider"]);
    HDLog(@"载体就绪：%@", source ?: @"FileProvider");
    return YES;
}

#pragma mark - 三条授权路线

static BOOL HDProbeProvider(NSString *provider, NSString *domain, NSString *item,
                            NSString *_Nullable *outResolved, NSString *_Nullable *outErr)
{
    NSString *blob = nil;
    if (!HDEnsureCarrier(outErr)) return NO;
    [gHDLock lock];
    NSData *bm = gHDCarrierBM;
    blob = gHDCarrierBlob;
    [gHDLock unlock];

    NSString *fpid = [NSString stringWithFormat:@"fp:/%@/%@/%@/%@", blob, provider, domain ?: @"", item];
    NSData *forged = HDRebuildWithKey(bm, 0x2070, [fpid dataUsingEncoding:NSUTF8StringEncoding], 0x0101);
    if (!forged.length) {
        if (outErr) *outErr = @"书签重建失败";
        return NO;
    }

    NSString *url = nil;
    NSData *scope = nil;
    if (!HDResolveBookmark(forged, &url, &scope, 5.0, outErr)) return NO;
    if (HDConsumeScope(scope) < 0) {
        if (outErr) *outErr = @"sandbox_extension_consume 失败";
        return NO;
    }
    if (outResolved) *outResolved = HDNorm(url ?: @"");
    return YES;
}

BOOL WCHDIsAccessible(NSString *path)
{
    const char *p = path.fileSystemRepresentation;
    if (!p) return NO;
    struct stat st = {0};
    if (lstat(p, &st) != 0) return NO;
    if (S_ISDIR(st.st_mode)) {
        DIR *d = opendir(p);
        if (!d) return NO;
        closedir(d);
        return YES;
    }
    int fd = open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return NO;
    close(fd);
    return YES;
}

static BOOL HDTryPlainBookmark(NSString *canonical, NSString **outErr)
{
    NSError *err = nil;
    NSData *bm = [[NSURL fileURLWithPath:canonical] bookmarkDataWithOptions:0
                                            includingResourceValuesForKeys:nil
                                                             relativeToURL:nil
                                                                     error:&err];
    if (!bm.length) {
        if (outErr) *outErr = err ? [NSString stringWithFormat:@"书签 %@ %ld", err.domain, (long)err.code] : @"书签为空";
        return NO;
    }
    NSData *scope = nil;
    if (!HDResolveBookmark(bm, NULL, &scope, 5.0, outErr)) return NO;
    if (HDConsumeScope(scope) < 0) {
        if (outErr) *outErr = @"consume 失败";
        return NO;
    }
    BOOL openable = WCHDIsAccessible(canonical);
    if (!openable && outErr) *outErr = [NSString stringWithFormat:@"仍被拒（%s）", strerror(errno)];
    return openable;
}

static BOOL HDTryPhotosRoute(NSString *canonical, NSString **outErr)
{
    NSString *mediaRoot = @"/private/var/mobile/Media";
    NSString *libraryRoot = @"/private/var/mobile/Library";
    NSString *containersRoot = @"/private/var/mobile/Containers";
    NSString *item = nil;

    if ([canonical isEqualToString:@"/private/var/mobile"]) {
        item = @"../../../../..";
    } else if ([canonical isEqualToString:mediaRoot]) {
        item = @"../../../../../Media";
    } else if ([canonical hasPrefix:[mediaRoot stringByAppendingString:@"/"]]) {
        item = [@"../../../../../Media" stringByAppendingString:[canonical substringFromIndex:mediaRoot.length]];
    } else if ([canonical isEqualToString:libraryRoot]) {
        item = @"../../../../../Library";
    } else if ([canonical hasPrefix:[libraryRoot stringByAppendingString:@"/"]]) {
        item = [@"../../../../../Library" stringByAppendingString:[canonical substringFromIndex:libraryRoot.length]];
    } else if ([canonical isEqualToString:containersRoot]) {
        item = @"../../../..";
    } else if ([canonical hasPrefix:[containersRoot stringByAppendingString:@"/"]]) {
        item = [@"../../../../" stringByAppendingString:[canonical substringFromIndex:containersRoot.length + 1]];
    } else {
        if (outErr) *outErr = @"不在 Photos 可达范围";
        return NO;
    }

    NSString *resolved = nil;
    if (!HDProbeProvider(@"com.apple.mobileslideshow.PhotosFileProvider", @"", item, &resolved, outErr)) {
        return NO;
    }
    BOOL openable = WCHDIsAccessible(canonical);
    if (!openable && outErr) {
        *outErr = [NSString stringWithFormat:@"解析到 %@ 但仍被拒（%s）",
                   resolved ?: @"?", strerror(errno)];
    }
    return openable;
}

/// 从 /private/var/mobile 逐级用 LocalStorage fid=<inode> 走下来，拿到目标的 inode。
static unsigned long long HDWalkInode(NSString *canonical)
{
    if (!HDIsSupportedPath(canonical)) return 0;

    [gHDLock lock];
    NSNumber *cachedIno = gHDInodes[canonical];
    NSNumber *rootInoStored = gHDInodes[@"/private/var/mobile"];
    BOOL alreadyTriedRoot = gHDTriedRootInodeScan;
    [gHDLock unlock];
    if (cachedIno.unsignedLongLongValue > 0) return cachedIno.unsignedLongLongValue;

    unsigned long long rootIno = rootInoStored.unsignedLongLongValue;
    if (!rootIno) {
        struct stat mst = {0};
        if (lstat("/private/var/mobile", &mst) == 0 && mst.st_ino > 0) {
            rootIno = mst.st_ino;
        } else if (!alreadyTriedRoot) {
            [gHDLock lock];
            gHDTriedRootInodeScan = YES;
            [gHDLock unlock];
            // 从 1 往上探：fid 能解析出 /private/var/mobile 的那个就是根 inode。
            for (unsigned long long i = 1; i <= 512; i++) {
                NSString *resolved = nil;
                if (HDProbeProvider(@"com.apple.FileProvider.LocalStorage", @"",
                                    [NSString stringWithFormat:@"fid=%llu", i], &resolved, NULL)) {
                    if ([resolved isEqualToString:@"/private/var/mobile"]) {
                        rootIno = i;
                        break;
                    }
                }
            }
        }
        if (rootIno > 0) {
            [gHDLock lock];
            gHDInodes[@"/private/var/mobile"] = @(rootIno);
            [gHDLock unlock];
        }
    }
    if (!rootIno) return 0;
    if ([canonical isEqualToString:@"/private/var/mobile"]) return rootIno;

    NSArray<NSString *> *comps = canonical.pathComponents;
    if (comps.count < 4) return 0;

    NSString *curPath = @"/private/var/mobile";
    unsigned long long curIno = rootIno;
    for (NSUInteger i = 4; i < comps.count; i++) {
        NSString *want = comps[i];
        NSString *nextPath = [curPath stringByAppendingPathComponent:want];

        [gHDLock lock];
        NSNumber *stepCached = gHDInodes[nextPath];
        [gHDLock unlock];
        if (stepCached.unsignedLongLongValue > 0) {
            curIno = stepCached.unsignedLongLongValue;
            curPath = nextPath;
            continue;
        }

        struct stat childStat = {0};
        if (lstat(nextPath.fileSystemRepresentation, &childStat) == 0 && childStat.st_ino > 0) {
            curIno = childStat.st_ino;
            curPath = nextPath;
            [gHDLock lock];
            gHDInodes[curPath] = @(curIno);
            [gHDLock unlock];
            continue;
        }

        // 没有直接权限：先拿到当前目录的扩展，再用 readdir 的 d_ino 取下一级。
        if (!HDProbeProvider(@"com.apple.FileProvider.LocalStorage", @"",
                             [NSString stringWithFormat:@"fid=%llu", curIno], NULL, NULL)) {
            return 0;
        }
        DIR *d = opendir(curPath.fileSystemRepresentation);
        if (!d) return 0;
        unsigned long long nextIno = 0;
        struct dirent *e = NULL;
        while ((e = readdir(d)) != NULL) {
            if (strcmp(e->d_name, want.fileSystemRepresentation) == 0) {
                nextIno = e->d_ino;
                break;
            }
        }
        closedir(d);
        if (!nextIno) return 0;

        curIno = nextIno;
        curPath = nextPath;
        [gHDLock lock];
        gHDInodes[curPath] = @(curIno);
        [gHDLock unlock];
    }
    return curIno;
}

static BOOL HDTryFidRoute(NSString *canonical, NSString **outErr)
{
    if (!HDIsSupportedPath(canonical)) {
        if (outErr) *outErr = @"不在 LocalStorage 可达范围";
        return NO;
    }
    unsigned long long ino = 0;
    struct stat st = {0};
    if (lstat(canonical.fileSystemRepresentation, &st) == 0 && st.st_ino > 0) {
        ino = st.st_ino;
    } else {
        ino = HDWalkInode(canonical);
    }
    if (!ino) {
        if (outErr) *outErr = @"无法确定 inode";
        return NO;
    }

    NSString *resolved = nil;
    if (!HDProbeProvider(@"com.apple.FileProvider.LocalStorage", @"",
                         [NSString stringWithFormat:@"fid=%llu", ino], &resolved, outErr)) {
        return NO;
    }
    BOOL openable = WCHDIsAccessible(canonical);
    if (!openable && outErr) {
        *outErr = [NSString stringWithFormat:@"fid=%llu 解析到 %@ 但仍被拒（%s）",
                   ino, resolved ?: @"?", strerror(errno)];
    }
    return openable;
}

#pragma mark - 公共 API

BOOL WCHDCachedAvailable(void)
{
    return atomic_load(&gHDAvailable) == 1;
}

NSString *WCHDStatusSummary(void)
{
    HDInitState();
    [gHDLock lock];
    NSString *s = gHDStatus;
    [gHDLock unlock];
    if (s.length) return s;
    return atomic_load(&gHDAvailable) == 1 ? @"可用" : @"尚未探测";
}

BOOL WCHDProbe(NSString **_Nullable reason)
{
    if (atomic_load(&gHDAvailable) == 1) return YES;
    if ([NSThread isMainThread]) {
        if (reason) *reason = @"探测必须在后台线程执行";
        return NO;
    }

    HDInitState();
    int cached = atomic_load(&gHDAvailable);
    if (cached == -1) {
        [gHDLock lock];
        CFAbsoluteTime last = gHDLastFailure;
        [gHDLock unlock];
        if (CFAbsoluteTimeGetCurrent() - last < 10.0) {
            if (reason) *reason = WCHDStatusSummary();
            return NO;
        }
    }

    NSString *err = nil;
    BOOL ok = HDConnect(&err) && HDEnsureCarrier(&err);
    if (!ok) {
        [gHDLock lock];
        gHDLastFailure = CFAbsoluteTimeGetCurrent();
        if (err.length) gHDStatus = err;
        [gHDLock unlock];
        atomic_store(&gHDAvailable, -1);
        if (reason) *reason = WCHDStatusSummary();
        HDLog(@"探测结果：不可用（%@）", WCHDStatusSummary());
        return NO;
    }
    atomic_store(&gHDAvailable, 1);
    [gHDLock lock];
    [gHDFailed removeAllObjects];
    [gHDLock unlock];
    if (reason) *reason = WCHDStatusSummary();
    HDLog(@"探测结果：可用（%@）", WCHDStatusSummary());
    return YES;
}

BOOL WCHDEnsureAccess(NSString *path, NSString **_Nullable method)
{
    NSString *canonical = HDNorm(path);
    if (!canonical.length || !HDIsSupportedPath(canonical)) {
        if (method) *method = @"路径不在 hotd0g 可达范围（Containers / Media / Library）";
        return NO;
    }

    struct stat st = {0};
    if (lstat(canonical.fileSystemRepresentation, &st) != 0 && errno == ENOENT) {
        NSString *parent = canonical.stringByDeletingLastPathComponent;
        if (parent.length > 1 && access(parent.fileSystemRepresentation, R_OK | X_OK) == 0) {
            if (method) *method = @"目标不存在（父目录已有权限）";
            return NO;
        }
    }

    if (WCHDIsAccessible(canonical)) {
        if (method) *method = @"已有权限";
        return YES;
    }

    if ([NSThread isMainThread] && atomic_load(&gHDAvailable) != 1) {
        if (method) *method = @"未探测且在主线程，跳过阻塞式授权";
        return NO;
    }

    HDInitState();
    [gHDLock lock];
    BOOL alreadyGranted = [gHDGranted containsObject:canonical];
    BOOL knownFailed = [gHDFailed containsObject:canonical];
    BOOL recentFailure = (atomic_load(&gHDAvailable) == -1 &&
                          (CFAbsoluteTimeGetCurrent() - gHDLastFailure) < 5.0);
    [gHDLock unlock];
    if (alreadyGranted && WCHDIsAccessible(canonical)) {
        if (method) *method = @"已授权";
        return YES;
    }
    if (knownFailed || recentFailure) {
        if (method) *method = @"近期失败，已跳过（稍后重试）";
        return NO;
    }

    NSString *photosErr = nil;
    NSString *fidErr = nil;
    NSString *plainErr = nil;
    if (HDTryPhotosRoute(canonical, &photosErr)
        || HDTryFidRoute(canonical, &fidErr)
        || HDTryPlainBookmark(canonical, &plainErr)) {
        atomic_store(&gHDAvailable, 1);
        [gHDLock lock];
        if (gHDGranted.count >= 1024) [gHDGranted removeAllObjects];
        [gHDGranted addObject:canonical];
        [gHDLock unlock];
        if (method) {
            *method = photosErr.length == 0
                ? @"Photos 穿越"
                : (fidErr.length == 0 ? @"LocalStorage fid" : @"普通书签");
        }
        return YES;
    }

    NSString *detail = [NSString stringWithFormat:@"%@ 失败（photos=%@，fid=%@，plain=%@）",
                        canonical.lastPathComponent,
                        photosErr ?: @"跳过", fidErr ?: @"跳过", plainErr ?: @"跳过"];
    HDLog(@"授权 %@", detail);
    if ([canonical isEqualToString:@"/private/var/mobile"]
        || [canonical isEqualToString:@"/private/var/mobile/Media"]
        || [canonical isEqualToString:@"/private/var/mobile/Library"]
        || [canonical isEqualToString:@"/private/var/mobile/Containers"]) {
        HDSetStatus(detail);
    }

    [gHDLock lock];
    if (gHDFailed.count >= 2048) [gHDFailed removeAllObjects];
    [gHDFailed addObject:canonical];
    [gHDLock unlock];
    if (method) *method = detail;
    return NO;
}

NSArray<NSString *> *_Nullable WCHDListDirectory(NSString *path, NSString **_Nullable error)
{
    NSString *canonical = HDNorm(path);
    if (!HDIsSupportedPath(canonical)) {
        if (error) *error = @"路径不在可达范围";
        return nil;
    }
    if (!WCHDEnsureAccess(canonical, NULL)) {
        if (error) *error = @"没有权限";
        return nil;
    }
    DIR *d = opendir(canonical.fileSystemRepresentation);
    if (!d) {
        if (error) *error = [NSString stringWithFormat:@"opendir errno=%d", errno];
        return nil;
    }
    NSMutableArray<NSString *> *paths = [NSMutableArray array];
    struct dirent *e = NULL;
    while ((e = readdir(d)) != NULL) {
        if (!strcmp(e->d_name, ".") || !strcmp(e->d_name, "..")) continue;
        NSString *name = [NSString stringWithUTF8String:e->d_name];
        if (!name.length) continue;
        [paths addObject:[canonical stringByAppendingPathComponent:name]];
    }
    closedir(d);
    [paths sortUsingSelector:@selector(localizedStandardCompare:)];
    return paths;
}

#pragma mark - 诊断报告

static NSString *HDDescribeOpen(NSString *path)
{
    const char *p = path.fileSystemRepresentation;
    struct stat st = {0};
    if (lstat(p, &st) != 0) {
        return [NSString stringWithFormat:@"lstat 失败 errno=%d（%s）", errno, strerror(errno)];
    }
    BOOL isDir = S_ISDIR(st.st_mode);
    if (isDir) {
        DIR *d = opendir(p);
        if (!d) return [NSString stringWithFormat:@"目录 opendir 被拒 errno=%d（%s）", errno, strerror(errno)];
        int n = 0;
        struct dirent *e;
        while ((e = readdir(d))) { if (strcmp(e->d_name, ".") && strcmp(e->d_name, "..")) n++; }
        closedir(d);
        return [NSString stringWithFormat:@"目录可读，%d 项", n];
    }
    int fd = open(p, O_RDONLY | O_CLOEXEC | O_NONBLOCK);
    if (fd < 0) return [NSString stringWithFormat:@"文件 open 被拒 errno=%d（%s）", errno, strerror(errno)];
    close(fd);
    return [NSString stringWithFormat:@"文件可读，%llu 字节", (unsigned long long)st.st_size];
}

NSString *WCHDDiagnosticReport(void)
{
    NSMutableString *out = [NSMutableString string];

    [out appendString:@"── 环境 ──\n"];
    [out appendFormat:@"系统：%@\n", NSProcessInfo.processInfo.operatingSystemVersionString];
    [out appendFormat:@"Bundle：%@\n", NSBundle.mainBundle.bundleIdentifier ?: @"?"];
    [out appendFormat:@"运行环境：%@\n", HDRunningInLiveContainer() ? @"LiveContainer 容器" : @"普通安装（本工具需要在 LiveContainer 里运行）"];
    [out appendFormat:@"get-task-allow：%d\n", HDBoolEnt(CFSTR("get-task-allow")) ? 1 : 0];
    [out appendFormat:@"环境快照：%@\n", WCHDSignatureSnapshot()];
    [out appendFormat:@"mach-lookup sandbox_check：%d\n", HDMachLookupStatus("com.apple.siri.VoiceShortcuts.xpc")];

    [out appendFormat:@"VCVoiceShortcutManagerXPCInterface：%@\n",
        NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface") ? @"存在" : @"不存在（用本地协议）"];

    [out appendString:@"\n── VoiceShortcuts XPC ──\n"];
    NSString *err = nil;
    BOOL connected = HDConnect(&err);
    [out appendFormat:@"连接：%@%@\n", connected ? @"成功" : @"失败",
        err.length ? [NSString stringWithFormat:@"（%@）", err] : @""];

    if (connected) {
        [out appendString:@"\n── FileProvider 载体 ──\n"];
        NSString *carrierErr = nil;
        BOOL carrier = HDEnsureCarrier(&carrierErr);
        [gHDLock lock];
        NSString *source = gHDCarrierSource;
        NSUInteger blobLen = gHDCarrierBlob.length;
        [gHDLock unlock];
        [out appendFormat:@"载体：%@\n", carrier ? (source ?: @"FileProvider") : @"未找到"];
        if (blobLen) [out appendFormat:@"真实 blob 长度：%lu 字节\n", (unsigned long)blobLen];
        if (!carrier) [out appendFormat:@"原因：%@\n", carrierErr ?: @"未知"];

        [out appendString:@"\n── 授权实测 ──\n"];
        NSArray<NSString *> *probes = @[
            @"/private/var/mobile/Containers",
            @"/private/var/mobile/Containers/Data/Application",
            @"/private/var/mobile/Media",
            @"/private/var/mobile/Containers/Shared/AppGroup",
        ];
        for (NSString *probe in probes) {
            NSString *method = nil;
            BOOL ok = WCHDEnsureAccess(probe, &method);
            [out appendFormat:@"%@\n  %@ → %@（%@）\n", probe, ok ? @"✅" : @"❌",
                ok ? HDDescribeOpen(probe) : @"不可访问", method ?: @"?"];
        }
    }

    if (!connected) {
        [out appendString:@"\n连接失败时先确认：本工具必须在 LiveContainer 容器里运行，\n"
                          @"且 LiveContainer 本体是开发签名（get-task-allow=1）。\n"];
    }

    NSString *log = WCHDLogText();
    if (log.length) {
        [out appendString:@"\n── 最近日志 ──\n"];
        if (log.length > 6000) log = [log substringFromIndex:log.length - 6000];
        [out appendString:log];
    }

    HDLog(@"诊断报告生成完毕");
    return out;
}

#else

#pragma mark - 非 iOS 构建的桩

BOOL WCHDCachedAvailable(void) { return NO; }
NSString *WCHDStatusSummary(void) { return @"仅支持 iOS 真机"; }
BOOL WCHDProbe(NSString **reason) { if (reason) *reason = @"仅支持 iOS 真机"; return NO; }
BOOL WCHDEnsureAccess(NSString *path, NSString **method) { if (method) *method = @"仅支持 iOS 真机"; return NO; }
NSArray<NSString *> *WCHDListDirectory(NSString *path, NSString **error) { if (error) *error = @"仅支持 iOS 真机"; return nil; }
BOOL WCHDIsAccessible(NSString *path) { return NO; }
NSString *WCHDSignatureSnapshot(void) { return @"仅支持 iOS 真机"; }
NSString *WCHDDiagnosticReport(void) { return @"仅支持 iOS 真机"; }

#endif