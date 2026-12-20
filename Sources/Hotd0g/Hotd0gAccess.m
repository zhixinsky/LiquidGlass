//
//  Hotd0gAccess.m
//  LiquidGlass for Douyin & WeChat
//
//  hotd0g 沙箱逃逸的访问层实现。
//  技术来源：lostfnm/hotd0g（Copyright (C) 2026 Simon Münch，GPL-3.0），
//  工程化参考：kolbicz/WQFiles（GPL-3.0）。
//  本文件同样以 GPL-3.0 发布；其中用到的 bookmark 记录布局、fp: 标识符格式
//  和 PhotosFileProvider 相对路径穿越的思路来自上述项目。
//

#import "Hotd0gAccess.h"

#import <FileProvider/FileProvider.h>
#import <CoreFoundation/CoreFoundation.h>
#import <dlfcn.h>
#import <dirent.h>
#import <sys/stat.h>
#import <sys/xattr.h>
#import <sys/utsname.h>
#import <unistd.h>
#import <errno.h>
#import <fcntl.h>
#import <string.h>

NSErrorDomain const HDAccessErrorDomain = @"HDAccessErrorDomain";
NSString *const HDBundleIDDouyin = @"com.ss.iphone.ugc.Aweme";
NSString *const HDBundleIDWeChat = @"com.tencent.xin";

/// 沙箱扩展消费接口（libsystem_sandbox）
extern int64_t sandbox_extension_consume(const char *token);

@class FPSandboxingURLWrapper;

/// resolveBookmarkData: 的回复有三个参数，签名必须完全一致，否则只会得到 4097
@protocol HDVoiceShortcuts <NSObject>
- (void)getVoiceShortcutsWithCompletion:(void (^)(NSArray *shortcuts, NSError *error))completion;
- (void)resolveBookmarkData:(NSData *)data
                 completion:(void (^)(FPSandboxingURLWrapper *wrapper, NSData *bookmark, NSError *error))completion;
@end

#pragma mark - 常量

static NSString *const kPhotosProvider = @"com.apple.mobileslideshow.PhotosFileProvider";
static NSString *const kLocalStorageProvider = @"com.apple.FileProvider.LocalStorage";
static NSString *const kContainersRoot = @"/private/var/mobile/Containers";
static NSString *const kMediaRoot = @"/private/var/mobile/Media";
static NSString *const kCarrierDefaultsKey = @"HDCarrierBookmark";

static const uint32_t kFPIdentifierKey = 0x2070;
static const uint32_t kStringRecordType = 0x0101;

#pragma mark - 全局状态

static NSXPCConnection *gConn;
static id<HDVoiceShortcuts> gProxy;
static NSData *gCarrierBookmark;
static NSString *gCarrierBlob;
static NSString *gCarrierDomain;
static unsigned long long gMobileInode;

static NSError *HDMakeError(HDAccessErrorCode code, NSString *description) {
    return [NSError errorWithDomain:HDAccessErrorDomain code:code
                            userInfo:@{NSLocalizedDescriptionKey: description ?: @""}];
}

static void HDLog(NSString *format, ...) {
    va_list ap;
    va_start(ap, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    NSLog(@"[hotd0g] %@", line);
}

static NSString *HDNormalize(NSString *path) {
    if (!path.length) return @"";
    NSString *p = path;
    if ([p hasPrefix:@"/var/"]) p = [@"/private" stringByAppendingString:p];
    while (p.length > 1 && [p hasSuffix:@"/"]) p = [p substringToIndex:p.length - 1];
    return p;
}

/// read-write 要先判断，因为 read 是它的前缀
static NSString *HDTokenClass(NSData *token) {
    NSString *s = [[NSString alloc] initWithData:token encoding:NSASCIIStringEncoding];
    if (!s) return @"unknown";
    if ([s containsString:@"com.apple.app-sandbox.read-write"]) return @"read-write";
    if ([s containsString:@"com.apple.app-sandbox.read"]) return @"read";
    if ([s containsString:@"com.apple.security.exception"]) return @"exception";
    return @"unknown";
}

#pragma mark - bookmark 记录布局

static uint32_t HDRead32(NSData *d, NSUInteger off, BOOL *ok) {
    if (off + 4 > d.length) { *ok = NO; return 0; }
    uint32_t v = 0;
    [d getBytes:&v range:NSMakeRange(off, 4)];
    return OSSwapLittleToHostInt32(v);
}

/// 走完整条 TOC 链，返回某个 key 的记录偏移；找不到返回 UINT32_MAX
static uint32_t HDKeyOffset(NSData *bm, NSUInteger hdr, uint32_t key) {
    BOOL ok = YES;
    uint32_t tocOff = HDRead32(bm, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t next = HDRead32(bm, t + 12, &ok);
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

static uint32_t HDAppendRecord(NSMutableData *body, uint32_t type, const void *data, uint32_t len) {
    while (body.length % 4) {
        uint8_t z = 0;
        [body appendBytes:&z length:1];
    }
    uint32_t off = (uint32_t)body.length;
    uint32_t l = OSSwapHostToLittleInt32(len);
    uint32_t t = OSSwapHostToLittleInt32(type);
    [body appendBytes:&l length:4];
    [body appendBytes:&t length:4];
    if (len) [body appendBytes:data length:len];
    while (body.length % 4) {
        uint8_t z = 0;
        [body appendBytes:&z length:1];
    }
    return off;
}

static uint32_t HDEmitRecord(NSData *src, NSUInteger hdr, uint32_t oldOff,
                             NSMutableData *body, NSMutableDictionary *memo,
                             uint32_t leafOldOff, NSData *leafReplacement,
                             uint32_t leafType, BOOL *bad);

/// 数组记录（0x0601）存的是子记录偏移，所以先写子记录再回填
static uint32_t HDEmitRecord(NSData *src, NSUInteger hdr, uint32_t oldOff,
                             NSMutableData *body, NSMutableDictionary *memo,
                             uint32_t leafOldOff, NSData *leafReplacement,
                             uint32_t leafType, BOOL *bad) {
    if (*bad) return 0;
    if (oldOff == leafOldOff && leafReplacement) {
        return HDAppendRecord(body, leafType, leafReplacement.bytes, (uint32_t)leafReplacement.length);
    }
    NSNumber *seen = memo[@(oldOff)];
    if (seen) return seen.unsignedIntValue;

    BOOL ok = YES;
    NSUInteger base = hdr + oldOff;
    uint32_t len = HDRead32(src, base, &ok);
    uint32_t type = HDRead32(src, base + 4, &ok);
    if (!ok || base + 8 + len > src.length) { *bad = YES; return 0; }

    uint32_t newOff;
    if (type == 0x0601) {
        NSMutableArray<NSNumber *> *children = [NSMutableArray array];
        for (uint32_t i = 0; i + 4 <= len; i += 4) {
            uint32_t child = HDRead32(src, base + 8 + i, &ok);
            if (!ok) { *bad = YES; return 0; }
            [children addObject:@(HDEmitRecord(src, hdr, child, body, memo,
                                               leafOldOff, leafReplacement, leafType, bad))];
            if (*bad) return 0;
        }
        NSMutableData *offsets = [NSMutableData data];
        for (NSNumber *n in children) {
            uint32_t v = OSSwapHostToLittleInt32(n.unsignedIntValue);
            [offsets appendBytes:&v length:4];
        }
        newOff = HDAppendRecord(body, 0x0601, offsets.bytes, (uint32_t)offsets.length);
    } else {
        newOff = HDAppendRecord(body, type, (const uint8_t *)src.bytes + base + 8, len);
    }
    memo[@(oldOff)] = @(newOff);
    return newOff;
}

/// key 指向记录的原始字节与类型
static NSData *HDRecordFor(NSData *bm, uint32_t key, uint32_t *outType) {
    BOOL ok = YES;
    uint32_t hdr = HDRead32(bm, 12, &ok);
    if (!ok) return nil;
    uint32_t off = HDKeyOffset(bm, hdr, key);
    if (off == UINT32_MAX) return nil;
    NSUInteger base = hdr + off;
    uint32_t len = HDRead32(bm, base, &ok);
    uint32_t type = HDRead32(bm, base + 4, &ok);
    if (!ok || base + 8 + len > bm.length) return nil;
    if (outType) *outType = type;
    return [bm subdataWithRange:NSMakeRange(base + 8, len)];
}

/// 整体重建 bookmark，只替换一个 key 的记录（长度、类型都可以变）
static NSData *HDRebuildWithKey(NSData *src, uint32_t key, NSData *newRec,
                                uint32_t newType, NSString **err) {
    BOOL ok = YES;
    uint32_t hdr = HDRead32(src, 12, &ok);
    if (!ok || hdr < 16 || hdr > src.length) {
        if (err) *err = @"bookmark 头部无效";
        return nil;
    }
    uint32_t targetOff = HDKeyOffset(src, hdr, key);

    NSMutableArray<NSNumber *> *tocIDs = [NSMutableArray array];
    NSMutableArray<NSMutableArray<NSArray *> *> *tocEntries = [NSMutableArray array];
    uint32_t tocOff = HDRead32(src, hdr, &ok);
    int guard = 0;
    while (tocOff && ok && guard++ < 8) {
        NSUInteger t = hdr + tocOff;
        uint32_t tid = HDRead32(src, t + 8, &ok);
        uint32_t next = HDRead32(src, t + 12, &ok);
        uint32_t count = HDRead32(src, t + 16, &ok);
        if (!ok || count > 256) {
            if (err) *err = @"bookmark TOC 无效";
            return nil;
        }
        NSMutableArray<NSArray *> *entries = [NSMutableArray array];
        for (uint32_t i = 0; i < count; i++) {
            NSUInteger e = t + 20 + i * 12;
            uint32_t k = HDRead32(src, e, &ok);
            uint32_t o = HDRead32(src, e + 4, &ok);
            if (!ok) {
                if (err) *err = @"bookmark TOC 条目无效";
                return nil;
            }
            [entries addObject:@[@(k), @(o)]];
        }
        [tocIDs addObject:@(tid)];
        [tocEntries addObject:entries];
        tocOff = next;
    }
    if (!tocIDs.count) {
        if (err) *err = @"bookmark 没有 TOC";
        return nil;
    }
    if (targetOff == UINT32_MAX && newRec) {
        NSMutableArray *primary = tocEntries[0];
        if (primary.count >= 256) {
            if (err) *err = @"bookmark 主 TOC 已满";
            return nil;
        }
        [primary addObject:@[@(key), @(UINT32_MAX)]];
    }

    NSMutableData *body = [NSMutableData data];
    uint32_t zero = 0;
    [body appendBytes:&zero length:4];
    NSMutableDictionary *memo = [NSMutableDictionary dictionary];
    BOOL bad = NO;
    NSMutableArray<NSMutableArray<NSArray *> *> *newEntries = [NSMutableArray array];
    for (NSMutableArray<NSArray *> *entries in tocEntries) {
        NSMutableArray<NSArray *> *ne = [NSMutableArray array];
        for (NSArray *kv in entries) {
            uint32_t k = [kv[0] unsignedIntValue];
            uint32_t o = [kv[1] unsignedIntValue];
            uint32_t n = HDEmitRecord(src, hdr, o, body, memo,
                                      newRec ? targetOff : UINT32_MAX, newRec, newType, &bad);
            if (bad) {
                if (err) *err = @"bookmark 记录遍历失败";
                return nil;
            }
            [ne addObject:@[@(k), @(n)]];
        }
        [newEntries addObject:ne];
    }

    NSMutableArray<NSNumber *> *tocOffsets = [NSMutableArray array];
    for (NSUInteger i = 0; i < newEntries.count; i++) {
        while (body.length % 4) {
            uint8_t z = 0;
            [body appendBytes:&z length:1];
        }
        [tocOffsets addObject:@(body.length)];
        NSArray<NSArray *> *ne = newEntries[i];
        uint32_t count = (uint32_t)ne.count;
        uint32_t size = 20 + count * 12 - 8;
        uint32_t magic = 0xfffffffe;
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

    NSMutableData *out = [NSMutableData dataWithBytes:src.bytes length:hdr];
    [out appendData:body];
    uint32_t total = OSSwapHostToLittleInt32((uint32_t)out.length);
    [out replaceBytesInRange:NSMakeRange(4, 4) withBytes:&total length:4];
    return out;
}

static NSString *HDMakeFPIdentifier(NSString *blob, NSString *provider, NSString *domain, NSString *item) {
    return [NSString stringWithFormat:@"fp:/%@/%@/%@/%@", blob, provider, domain, item];
}

#pragma mark - XPC 往返

static BOOL HDResolveBookmark(NSData *bm, NSString **outURL, NSData **outScope,
                              NSString **outError, NSTimeInterval timeout) {
    if (!gProxy) {
        if (outError) *outError = @"XPC 未连接";
        return NO;
    }
    __block NSString *url = nil;
    __block NSString *err = nil;
    __block NSData *scope = nil;
    dispatch_semaphore_t sem = dispatch_semaphore_create(0);
    [gProxy resolveBookmarkData:bm completion:^(FPSandboxingURLWrapper *wrapper, NSData *bookmark, NSError *error) {
        id w = (id)wrapper;
        if (w) {
            @try {
                // scope 是守护进程签发的沙箱扩展 token，url 是它指向的真实路径
                scope = [w valueForKey:@"scope"];
                url = [[w valueForKey:@"url"] path];
            } @catch (NSException *ex) {
                err = [NSString stringWithFormat:@"读取 wrapper 失败：%@", ex.reason];
            }
        }
        if (error) {
            err = [NSString stringWithFormat:@"%@ %ld %@", error.domain, (long)error.code,
                   error.localizedDescription ?: @""];
        }
        dispatch_semaphore_signal(sem);
    }];
    if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW,
                                                   (int64_t)(timeout * NSEC_PER_SEC))) != 0) {
        if (outError) *outError = @"resolveBookmarkData 超时";
        return NO;
    }
    if (outURL) *outURL = url;
    if (outScope) *outScope = scope;
    if (outError) *outError = err;
    return scope.length > 0;
}

static int64_t HDConsumeScope(NSData *scope) {
    if (!scope.length) return -1;
    NSMutableData *z = [scope mutableCopy];
    char nul = 0;
    [z appendBytes:&nul length:1];
    return sandbox_extension_consume((const char *)z.bytes);
}

static void HDLoadPrivateFrameworks(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSArray<NSString *> *paths = @[
            @"/System/Library/PrivateFrameworks/VoiceShortcuts.framework/VoiceShortcuts",
            @"/System/Library/PrivateFrameworks/LinkServices.framework/LinkServices",
            @"/System/Library/PrivateFrameworks/LinkMetadata.framework/LinkMetadata",
            @"/System/Library/PrivateFrameworks/WorkflowKit.framework/WorkflowKit",
        ];
        for (NSString *p in paths) dlopen(p.fileSystemRepresentation, RTLD_NOW);
    });
}

#pragma mark - HDGrant

@interface HDGrant ()
@property (nonatomic, copy, readwrite) NSString *requestedPath;
@property (nonatomic, copy, readwrite) NSString *resolvedPath;
@property (nonatomic, assign, readwrite, getter=isGranted) BOOL granted;
@property (nonatomic, assign, readwrite, getter=isWritable) BOOL writable;
@property (nonatomic, copy, readwrite) NSString *tokenClass;
@property (nonatomic, copy, readwrite, nullable) NSString *failureReason;
@end

@implementation HDGrant

- (instancetype)initWithPath:(NSString *)path
                    resolved:(NSString *)resolved
                     granted:(BOOL)granted
                    writable:(BOOL)writable
                  tokenClass:(NSString *)tokenClass
               failureReason:(NSString *)failureReason {
    if (self = [super init]) {
        _requestedPath = [path copy] ?: @"";
        _resolvedPath = [resolved copy] ?: @"";
        _granted = granted;
        _writable = writable;
        _tokenClass = [tokenClass copy] ?: @"none";
        _failureReason = [failureReason copy];
    }
    return self;
}

@end

#pragma mark - Hotd0gAccess

@interface Hotd0gAccess ()
@end

@implementation Hotd0gAccess

+ (instancetype)sharedAccess {
    static Hotd0gAccess *shared;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ shared = [Hotd0gAccess new]; });
    return shared;
}

- (void)log:(NSString *)format, ... {
    va_list ap;
    va_start(ap, format);
    NSString *line = [[NSString alloc] initWithFormat:format arguments:ap];
    va_end(ap);
    HDLog(@"%@", line);
    void (^logger)(NSString *) = self.logger;
    if (logger) logger(line);
}

#pragma mark 版本

- (NSInteger)majorVersion {
    return [NSProcessInfo processInfo].operatingSystemVersion.majorVersion;
}

- (BOOL)requiresFileProviderCarrier {
    NSInteger major = [self majorVersion];
    return major == 18 || major == 27;
}

- (NSString *)platformSummary {
    NSOperatingSystemVersion v = [NSProcessInfo processInfo].operatingSystemVersion;
    NSString *version = [NSString stringWithFormat:@"iOS %ld.%ld.%ld",
                         (long)v.majorVersion, (long)v.minorVersion, (long)v.patchVersion];
    NSString *carrier = self.requiresFileProviderCarrier ? @"需要载体" : @"不需要载体";
    return [NSString stringWithFormat:@"%@ · hotd0g · %@", version, carrier];
}

- (BOOL)isConnected { return gProxy != nil; }
- (BOOL)hasCarrier { return gCarrierBookmark != nil; }

#pragma mark 连接

- (BOOL)connectWithError:(NSError **)error {
    @synchronized (self) {
        if (gProxy && gConn) return YES;
        HDLoadPrivateFrameworks();

        // iOS SDK 把 initWithMachServiceName:options: 标成不可用，走运行时调用
        Class connClass = NSClassFromString(@"NSXPCConnection");
        NSXPCConnection *conn = connClass
            ? [[connClass alloc] performSelector:NSSelectorFromString(@"initWithMachServiceName:options:")
                                       withObject:@"com.apple.siri.VoiceShortcuts.xpc"
                                       withObject:nil]
            : nil;
        if (!conn) {
            if (error) *error = HDMakeError(HDAccessErrorNotConnected, @"无法创建 XPC 连接");
            return NO;
        }
        // 优先使用守护进程真实协议，避免回复签名写错
        Protocol *real = NSProtocolFromString(@"VCVoiceShortcutManagerXPCInterface");
        NSXPCInterface *iface = real
            ? [NSXPCInterface interfaceWithProtocol:real]
            : [NSXPCInterface interfaceWithProtocol:@protocol(HDVoiceShortcuts)];
        if (!real) {
            Class wrapper = NSClassFromString(@"FPSandboxingURLWrapper");
            if (wrapper) {
                [iface setClasses:[NSSet setWithObjects:wrapper, [NSData class], [NSError class], nil]
                     forSelector:NSSelectorFromString(@"resolveBookmarkData:completion:")
                   argumentIndex:0 ofReply:YES];
            }
        }
        conn.remoteObjectInterface = iface;
        conn.interruptionHandler = ^{
            HDLog(@"XPC 中断，下次调用会重新连接");
            gProxy = nil;
            gConn = nil;
        };
        conn.invalidationHandler = ^{
            HDLog(@"XPC 失效，下次调用会重新连接");
            gProxy = nil;
            gConn = nil;
        };
        [conn resume];

        id proxy = [conn remoteObjectProxyWithErrorHandler:^(NSError *e) {
            HDLog(@"XPC 错误：%@ %ld %@", e.domain, (long)e.code, e.localizedDescription ?: @"");
        }];
        gConn = conn;
        gProxy = proxy;

        // 先确认控制调用有回复，再谈后面的解析
        __block NSString *controlError = nil;
        dispatch_semaphore_t sem = dispatch_semaphore_create(0);
        [proxy getVoiceShortcutsWithCompletion:^(NSArray *shortcuts, NSError *e) {
            if (e) controlError = [NSString stringWithFormat:@"%@ %ld", e.domain, (long)e.code];
            dispatch_semaphore_signal(sem);
        }];
        if (dispatch_semaphore_wait(sem, dispatch_time(DISPATCH_TIME_NOW, 8 * NSEC_PER_SEC)) != 0) {
            [self log:@"VoiceShortcuts XPC 8 秒无回复（4097 多为 application-identifier 的 bundle ID 与实际安装不一致）"];
            gProxy = nil;
            gConn = nil;
            if (error) *error = HDMakeError(HDAccessErrorNotConnected, @"VoiceShortcuts XPC 无回复");
            return NO;
        }
        [self log:@"已连接 com.apple.siri.VoiceShortcuts.xpc（%@）",
              controlError ?: @"控制调用有回复"];
        return YES;
    }
}

#pragma mark 载体

- (NSData *)bookmarkDataForURL:(NSURL *)url error:(NSString **)outError {
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *e = nil;
    NSData *bm = [url bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil
                                relativeToURL:nil error:&e];
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!bm.length && outError) {
        *outError = [NSString stringWithFormat:@"%@ %ld", e.domain, (long)e.code];
    }
    return bm;
}

- (BOOL)adoptCarrierBookmark:(NSData *)bm error:(NSError **)error {
    if (!bm.length) return NO;
    NSData *rec = HDRecordFor(bm, kFPIdentifierKey, NULL);
    NSString *fpID = rec ? [[NSString alloc] initWithData:rec encoding:NSUTF8StringEncoding] : nil;
    NSArray<NSString *> *parts = [fpID componentsSeparatedByString:@"/"];
    if (parts.count < 4 || !parts[1].length || !parts[3].length) {
        if (error) *error = HDMakeError(HDAccessErrorNoCarrier,
                                        @"书签里没有可用的 FileProvider 标识，请选择「我的 iPhone」下的文件夹");
        return NO;
    }
    gCarrierBookmark = [bm copy];
    gCarrierBlob = parts[1];
    gCarrierDomain = parts[3];
    [self log:@"载体就绪：domain=%@ blob=%lu 字节", gCarrierDomain, (unsigned long)gCarrierBlob.length];
    return YES;
}

- (BOOL)prepareCarrierWithError:(NSError **)error {
    return [self loadCarrierWithError:error];
}

- (BOOL)setCarrierFolderURL:(NSURL *)url error:(NSError **)error {
    NSString *e = nil;
    NSData *bm = [self bookmarkDataForURL:url error:&e];
    if (!bm.length) {
        if (error) *error = HDMakeError(HDAccessErrorNoCarrier,
                                        [NSString stringWithFormat:@"无法为所选文件夹建立书签：%@", e ?: @"未知原因"]);
        return NO;
    }
    if (![self adoptCarrierBookmark:bm error:error]) return NO;
    [[NSUserDefaults standardUserDefaults] setObject:bm forKey:kCarrierDefaultsKey];
    return YES;
}

- (void)clearCarrier {
    @synchronized (self) {
        gCarrierBookmark = nil;
        gCarrierBlob = nil;
        gCarrierDomain = nil;
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:kCarrierDefaultsKey];
    }
}

/// 先解析真实 bookmark（不需要伪造），用来打开系统自己的 iCloud 目录
- (BOOL)directGrantPath:(NSString *)path {
    NSString *err = nil;
    NSString *e = nil;
    NSData *bm = [self bookmarkDataForURL:[NSURL fileURLWithPath:path] error:&e];
    if (!bm.length) return NO;
    NSString *url = nil;
    NSData *scope = nil;
    if (!HDResolveBookmark(bm, &url, &scope, &err, 8)) return NO;
    HDConsumeScope(scope);
    [self log:@"直接授权 %@ → %@", path, url ?: @"?"];
    return YES;
}

- (BOOL)loadCarrierWithError:(NSError **)error {
    @synchronized (self) {
        if (gCarrierBookmark) return YES;

        // 1. 用户之前选过的文件夹
        NSData *saved = [[NSUserDefaults standardUserDefaults] dataForKey:kCarrierDefaultsKey];
        if (saved.length && [self adoptCarrierBookmark:saved error:NULL]) return YES;

        // 2. App 自己的 Documents（LocalStorage provider），iOS 15–17 通常这样就够
        NSString *documents = NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES).firstObject;
        if (documents.length) {
            NSData *bm = [self bookmarkDataForURL:[NSURL fileURLWithPath:documents] error:NULL];
            if (bm.length && [self adoptCarrierBookmark:bm error:NULL]) return YES;
        }

        // 3. iCloud Drive（有 iCloud entitlement 时可用）
        NSURL *ubiquity = [[NSFileManager defaultManager] URLForUbiquityContainerIdentifier:nil];
        if (ubiquity) {
            NSData *bm = [self bookmarkDataForURL:ubiquity error:NULL];
            if (bm.length && [self adoptCarrierBookmark:bm error:NULL]) return YES;
        }

        // 4. 自动打开 Mobile Documents 后为 iCloud Drive 建书签
        [self directGrantPath:@"/private/var/mobile/Library/Mobile Documents"];
        NSString *cloudDocs = @"/private/var/mobile/Library/Mobile Documents/com~apple~CloudDocs";
        struct stat st;
        if (lstat(cloudDocs.fileSystemRepresentation, &st) == 0) {
            NSData *bm = [self bookmarkDataForURL:[NSURL fileURLWithPath:cloudDocs] error:NULL];
            if (bm.length && [self adoptCarrierBookmark:bm error:NULL]) return YES;
        }

        if (error) {
            *error = HDMakeError(HDAccessErrorNoCarrier,
                                 @"没有可用的 FileProvider 载体：请在设置里选择一次「我的 iPhone」下的文件夹");
        }
        return NO;
    }
}

#pragma mark 授权

- (HDGrant *)failureGrantForPath:(NSString *)path reason:(NSString *)reason {
    return [[HDGrant alloc] initWithPath:path resolved:@"" granted:NO writable:NO
                              tokenClass:@"none" failureReason:reason];
}

- (HDGrant *)grantForgedBookmark:(NSData *)forged
                      forPath:(NSString *)path
                       method:(NSString *)method
                        error:(NSError **)error {
    NSString *url = nil;
    NSString *err = nil;
    NSData *scope = nil;
    BOOL ok = HDResolveBookmark(forged, &url, &scope, &err, 8);
    if (!ok) {
        NSString *reason = [NSString stringWithFormat:@"%@ 路线解析失败：%@", method, err ?: @"没有返回 scope"];
        [self log:@"%@", reason];
        if (error) *error = HDMakeError(HDAccessErrorResolveFailed, reason);
        return [self failureGrantForPath:path reason:reason];
    }
    int64_t handle = HDConsumeScope(scope);
    NSString *resolved = HDNormalize(url ?: @"");
    BOOL writable = resolved.length && access(resolved.fileSystemRepresentation, W_OK) == 0;
    BOOL readable = resolved.length && access(resolved.fileSystemRepresentation, R_OK) == 0;
    [self log:@"%@ 授权成功：%@（handle=%lld，token=%@）", method, resolved,
          (long long)handle, HDTokenClass(scope)];
    return [[HDGrant alloc] initWithPath:path resolved:resolved
                                 granted:(handle > 0 || readable || writable)
                                writable:writable
                              tokenClass:HDTokenClass(scope)
                           failureReason:nil];
}

- (HDGrant *)grantPath:(NSString *)path error:(NSError **)error {
    NSString *canonical = HDNormalize(path);
    if (![self connectWithError:error]) {
        return [self failureGrantForPath:canonical reason:@"XPC 未连接"];
    }
    if (![self loadCarrierWithError:error]) {
        return [self failureGrantForPath:canonical reason:@"没有 FileProvider 载体"];
    }

    NSString *item = nil;
    if ([canonical isEqualToString:kMediaRoot] ||
        [canonical hasPrefix:[kMediaRoot stringByAppendingString:@"/"]]) {
        // Media 在 mobile 根下浅一层，所以多退一级
        item = @"../../../../../Media";
        if (canonical.length > kMediaRoot.length) {
            item = [item stringByAppendingString:[canonical substringFromIndex:kMediaRoot.length]];
        }
    } else if ([canonical isEqualToString:kContainersRoot] ||
               [canonical hasPrefix:[kContainersRoot stringByAppendingString:@"/"]]) {
        // Containers 的树根，再往上退就到 mobile 家目录
        item = @"../../../..";
        if (canonical.length > kContainersRoot.length) {
            item = [item stringByAppendingString:[canonical substringFromIndex:kContainersRoot.length]];
        }
    } else {
        if (error) *error = HDMakeError(HDAccessErrorUnsupportedPath,
                                        @"只能授权 /private/var/mobile/Containers 或 Media 下的路径");
        return [self failureGrantForPath:canonical reason:@"路径不在可穿越范围内"];
    }

    NSString *fpID = HDMakeFPIdentifier(gCarrierBlob, kPhotosProvider, @"", item);
    NSString *rebuildError = nil;
    NSData *forged = HDRebuildWithKey(gCarrierBookmark, kFPIdentifierKey,
                                      [fpID dataUsingEncoding:NSUTF8StringEncoding],
                                      kStringRecordType, &rebuildError);
    if (!forged) {
        if (error) *error = HDMakeError(HDAccessErrorResolveFailed,
                                        [NSString stringWithFormat:@"伪造书签失败：%@", rebuildError ?: @"?"]);
        return [self failureGrantForPath:canonical reason:rebuildError ?: @"伪造书签失败"];
    }
    return [self grantForgedBookmark:forged forPath:canonical method:@"Photos" error:error];
}

- (HDGrant *)grantAppContainersRoot:(NSError **)error {
    return [self grantPath:[kContainersRoot stringByAppendingPathComponent:@"Data/Application"]
                     error:error];
}

#pragma mark 按 inode 授权

static BOOL HDGrantFid(unsigned long long inode, NSString **outPath) {
    NSString *err = nil;
    NSString *fpID = HDMakeFPIdentifier(gCarrierBlob, kLocalStorageProvider, @"",
                                        [NSString stringWithFormat:@"fid=%llu", inode]);
    NSData *forged = HDRebuildWithKey(gCarrierBookmark, kFPIdentifierKey,
                                      [fpID dataUsingEncoding:NSUTF8StringEncoding],
                                      kStringRecordType, &err);
    if (!forged) return NO;
    NSString *url = nil;
    NSData *scope = nil;
    if (!HDResolveBookmark(forged, &url, &scope, &err, 8)) return NO;
    HDConsumeScope(scope);
    if (outPath) *outPath = HDNormalize(url ?: @"");
    return YES;
}

/// /private/var/mobile 的 inode 在 LocalStorage 命名空间里靠小范围试探得到
static unsigned long long HDMobileInode(void) {
    if (gMobileInode) return gMobileInode;
    CFAbsoluteTime start = CFAbsoluteTimeGetCurrent();
    for (unsigned long long ino = 1; ino <= 512; ino++) {
        // 服务不工作时每次都要等到超时，超过 15 秒就放弃，避免长时间卡住
        if (CFAbsoluteTimeGetCurrent() - start > 15) break;
        NSString *resolved = nil;
        if (HDGrantFid(ino, &resolved) &&
            [resolved isEqualToString:@"/private/var/mobile"]) {
            gMobileInode = ino;
            break;
        }
    }
    return gMobileInode;
}

static unsigned long long HDInodeForPath(NSString *path) {
    NSString *canonical = HDNormalize(path);
    struct stat st;
    if (lstat(canonical.fileSystemRepresentation, &st) == 0) return st.st_ino;

    NSString *anchor = @"/private/var/mobile";
    if (![canonical hasPrefix:anchor]) return 0;
    unsigned long long current = HDMobileInode();
    if (!current) return 0;
    NSString *currentPath = anchor;

    NSArray<NSString *> *comps = canonical.pathComponents;
    NSArray<NSString *> *anchorComps = anchor.pathComponents;
    for (NSUInteger i = anchorComps.count; i < comps.count; i++) {
        NSString *resolved = nil;
        if (!HDGrantFid(current, &resolved)) return 0;
        DIR *d = opendir(currentPath.fileSystemRepresentation);
        if (!d) return 0;
        unsigned long long next = 0;
        struct dirent *entry;
        while ((entry = readdir(d))) {
            if (!strcmp(entry->d_name, comps[i].fileSystemRepresentation)) {
                next = entry->d_ino;
                break;
            }
        }
        closedir(d);
        if (!next) return 0;
        current = next;
        currentPath = [currentPath stringByAppendingPathComponent:comps[i]];
    }
    return current;
}

- (HDGrant *)grantPathByInode:(NSString *)path error:(NSError **)error {
    NSString *canonical = HDNormalize(path);
    if (![self connectWithError:error]) {
        return [self failureGrantForPath:canonical reason:@"XPC 未连接"];
    }
    if (![self loadCarrierWithError:error]) {
        return [self failureGrantForPath:canonical reason:@"没有 FileProvider 载体"];
    }
    unsigned long long inode = HDInodeForPath(canonical);
    if (!inode) {
        if (error) *error = HDMakeError(HDAccessErrorFileSystem, @"无法确定 inode");
        return [self failureGrantForPath:canonical reason:@"无法确定 inode"];
    }
    NSString *resolved = nil;
    if (!HDGrantFid(inode, &resolved)) {
        if (error) *error = HDMakeError(HDAccessErrorResolveFailed, @"LocalStorage 解析失败");
        return [self failureGrantForPath:canonical reason:@"LocalStorage 解析失败"];
    }
    BOOL writable = access(resolved.fileSystemRepresentation, W_OK) == 0;
    return [[HDGrant alloc] initWithPath:canonical resolved:resolved granted:YES
                                writable:writable tokenClass:@"unknown" failureReason:nil];
}

#pragma mark 容器

- (NSString *)dataContainerForBundleID:(NSString *)bundleID error:(NSError **)error {
    HDGrant *root = [self grantAppContainersRoot:error];
    if (!root.isGranted) return @"";

    // 授权回来的路径带 ../.. ，readdir 前先规整
    NSString *rootPath = HDNormalize(root.resolvedPath);
    NSArray<NSString *> *entries = [self entriesAtPath:rootPath error:error];
    [self log:@"Data/Application：%lu 个容器（%@）",
          (unsigned long)entries.count, rootPath];

    NSInteger probed = 0;
    for (NSString *name in entries) {
        NSString *container = [rootPath stringByAppendingPathComponent:name];
        NSString *identifier = [self containerIdentifierAtPath:container];
        if (identifier.length && [identifier isEqualToString:bundleID]) {
            // 容器本身再授权一次，后面的读写都基于这个目录
            HDGrant *grant = [self grantPath:container error:NULL];
            [self log:@"%@ → %@（%@）", bundleID, container, grant.isGranted ? @"已授权" : @"授权失败"];
            return container;
        }
        if (!identifier.length && probed < 3) {
            probed++;
            [self log:@"容器 %@ 没有可读标识", name];
        }
    }
    if (error) {
        *error = HDMakeError(HDAccessErrorContainerNotFound,
                             [NSString stringWithFormat:@"没有找到 %@ 的数据容器", bundleID]);
    }
    return @"";
}

/// 容器标识：先读容器管理器写在目录上的 xattr，读不到才退回 metadata plist。
/// metadata plist 通常是 600 root-only，普通 App 打不开，不能作为首选。
- (NSString *)containerIdentifierAtPath:(NSString *)container {
    char buffer[512];
    ssize_t length = getxattr(container.fileSystemRepresentation,
                              "com.apple.containermanager.identifier",
                              buffer, sizeof(buffer) - 1, 0, 0);
    if (length > 0) {
        buffer[length] = 0;
        return [NSString stringWithUTF8String:buffer];
    }
    NSString *metadata = [container stringByAppendingPathComponent:
                          @".com.apple.mobile_container_manager.metadata.plist"];
    NSDictionary *info = [NSDictionary dictionaryWithContentsOfFile:metadata];
    id identifier = info[@"MCMMetadataIdentifier"];
    return [identifier isKindOfClass:[NSString class]] ? identifier : nil;
}

#pragma mark 文件

- (NSArray<NSString *> *)entriesAtPath:(NSString *)path error:(NSError **)error {
    DIR *d = opendir(path.fileSystemRepresentation);
    if (!d) {
        if (error) *error = HDMakeError(HDAccessErrorFileSystem,
                                        [NSString stringWithFormat:@"opendir 失败：%s", strerror(errno)]);
        return @[];
    }
    NSMutableArray<NSString *> *names = [NSMutableArray array];
    struct dirent *entry;
    while ((entry = readdir(d))) {
        if (!strcmp(entry->d_name, ".") || !strcmp(entry->d_name, "..")) continue;
        NSString *name = @(entry->d_name);
        if (name.length) [names addObject:name];
    }
    closedir(d);
    [names sortUsingSelector:@selector(localizedStandardCompare:)];
    return names;
}

- (NSData *)dataAtPath:(NSString *)path maxBytes:(NSUInteger)maxBytes error:(NSError **)error {
    int fd = open(path.fileSystemRepresentation, O_RDONLY);
    if (fd < 0) {
        if (error) *error = HDMakeError(HDAccessErrorFileSystem,
                                        [NSString stringWithFormat:@"open 失败：%s", strerror(errno)]);
        return nil;
    }
    NSUInteger capacity = maxBytes ?: 256 * 1024;
    NSMutableData *data = [NSMutableData dataWithLength:capacity];
    ssize_t got = read(fd, data.mutableBytes, capacity);
    int readError = got < 0 ? errno : 0;
    close(fd);
    if (got < 0) {
        if (error) *error = HDMakeError(HDAccessErrorFileSystem,
                                        [NSString stringWithFormat:@"read 失败：%s", strerror(readError)]);
        return nil;
    }
    [data setLength:(NSUInteger)got];
    return data;
}

- (BOOL)writeData:(NSData *)data toPath:(NSString *)path error:(NSError **)error {
    if (![data writeToFile:path atomically:YES]) {
        if (error) *error = HDMakeError(HDAccessErrorFileSystem, @"写入失败（目录没有写权限？）");
        return NO;
    }
    return YES;
}

@end
