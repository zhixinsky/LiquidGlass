//
//  WCSandbox.m
//

#import "WCSandbox.h"
#import "WCHotd0g.h"

#include <dlfcn.h>
#include <xpc/xpc.h>
#include <sys/stat.h>
#include <sys/mount.h>
#include <sys/fsgetpath.h>
#include <sys/xattr.h>
#include <dirent.h>
#include <string.h>
#include <fcntl.h>
#include <unistd.h>
#include <errno.h>
#include <objc/message.h>
#include <objc/runtime.h>

static NSString *const kDefaultGroup = @"group.com.example.wcduoglass";

#pragma mark - Entitlements

static id WCCopyEntitlement(NSString *key) {
    void *security = dlopen("/System/Library/Frameworks/Security.framework/Security", RTLD_NOW);
    if (!security) return nil;
    typedef void *(*create_fn)(CFAllocatorRef);
    typedef CFTypeRef (*copy_fn)(void *, CFStringRef, CFErrorRef *);
    create_fn createTask = (create_fn)dlsym(security, "SecTaskCreateFromSelf");
    copy_fn copyValue = (copy_fn)dlsym(security, "SecTaskCopyValueForEntitlement");
    id value = nil;
    if (createTask && copyValue) {
        void *task = createTask(kCFAllocatorDefault);
        if (task) {
            CFTypeRef raw = copyValue(task, (__bridge CFStringRef)key, NULL);
            value = CFBridgingRelease(raw);
            CFRelease(task);
        }
    }
    dlclose(security);
    return value;
}

NSArray<NSString *> *WCEntitledAppGroups(void) {
    id value = WCCopyEntitlement(@"com.apple.security.application-groups");
    NSMutableArray<NSString *> *groups = [NSMutableArray array];
    if ([value isKindOfClass:NSString.class]) [groups addObject:value];
    if ([value isKindOfClass:NSArray.class]) {
        for (id item in value) {
            if ([item isKindOfClass:NSString.class]) [groups addObject:item];
        }
    }
    return groups;
}

NSString *WCResolvedAppGroup(void) {
    static NSString *resolved;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        NSMutableArray<NSString *> *ordered = [NSMutableArray array];
        NSArray<NSString *> *entitled = WCEntitledAppGroups();
        // 优先本工程自己的组（签名工具可能改名），其次任意可用组。
        for (NSString *g in entitled) {
            if ([g rangeOfString:@"wcduoglass" options:NSCaseInsensitiveSearch].location != NSNotFound) {
                [ordered addObject:g];
            }
        }
        for (NSString *g in entitled) {
            if (![ordered containsObject:g]) [ordered addObject:g];
        }
        if (![ordered containsObject:kDefaultGroup]) [ordered addObject:kDefaultGroup];
        NSFileManager *files = NSFileManager.defaultManager;
        for (NSString *g in ordered) {
            if ([files containerURLForSecurityApplicationGroupIdentifier:g]) {
                resolved = g;
                break;
            }
        }
    });
    return resolved;
}

#pragma mark - Grant（hotd0g）

/// hotd0g 的沙盒扩展由进程持有，没有句柄也不可单独释放。
/// 为了保持 ExptStore / ExptInsert 的调用形状，这里返回 0 表示成功、-1 表示失败。
int64_t WCGrantAccess(NSString *path, NSString **method) {
    NSString *why = nil;
    BOOL ok = WCHDEnsureAccess(path, &why);
    if (method) *method = why ?: (ok ? @"hotd0g" : @"失败");
    return ok ? 0 : -1;
}

void WCReleaseAccess(int64_t handle) {
    // hotd0g：扩展属于进程，无需释放。
    (void)handle;
}

#pragma mark - 后端探测

NSString *WCBackendStatus(void) {
    return WCHDStatusSummary();
}

BOOL WCBackendProbe(NSString **report) {
    // 先过一遍连接与载体（WCHDProbe 内部有 10s 负缓存，重复调用很快）。
    NSString *why = nil;
    BOOL ok = WCHDProbe(&why);

    NSString *container = ok ? WCWeChatDataContainer(NULL) : nil;

    if (report) {
        NSMutableString *text = [NSMutableString string];
        [text appendString:WCHDDiagnosticReport()];
        [text appendString:@"\n── 微信容器 ──\n"];
        if (container.length) {
            [text appendString:@"已定位并取得访问权：\n"];
            [text appendFormat:@"%@\n", container];
        } else if (ok) {
            [text appendString:@"后端可用，但没找到微信数据容器（微信未安装或从未登录）。\n"];
        } else {
            [text appendString:@"后端不可用，跳过容器探测。\n"];
        }
        *report = text;
    }
    return ok;
}

/// 枚举目录：先确保有扩展，再交给 NSFileManager。
/// hotd0g 的扩展是给目录（整棵子树）的，所以这里一次授权就够。
static NSArray<NSString *> *WCListDir(NSString *dir, NSError **outError) {
    NSString *why = nil;
    if (!WCHDEnsureAccess(dir, &why)) {
        if (outError) {
            *outError = [NSError errorWithDomain:@"WCListDir" code:1
                                       userInfo:@{NSLocalizedDescriptionKey: why ?: @"没有权限"}];
        }
        return nil;
    }
    return [NSFileManager.defaultManager contentsOfDirectoryAtPath:dir error:outError];
}

#pragma mark - 微信容器定位

/// 用 fsgetpath 做 inode 反查，扫描出微信数据容器的 UUID。
///
/// 仅作为最后兜底：只用来定位路径，真正的访问权仍然由 hotd0g 签发。
/// APFS 的 inode 大致按创建顺序分配，微信的偏好设置 plist 和 mmexpt 缓存文件都是
/// 近期写过的，所以从当前 inode 高水位向下扫，很快就能撞到带 com.tencent.xin 的路径。
static NSString *WCInodeScanWeChatContainer(NSMutableString *log) {
    struct statfs volume;
    if (statfs(NSHomeDirectory().fileSystemRepresentation, &volume) != 0) {
        [log appendString:@"inode 扫描：statfs 失败\n"];
        return nil;
    }
    uint64_t top = 0;
    NSString *probe = [NSTemporaryDirectory() stringByAppendingPathComponent:NSUUID.UUID.UUIDString];
    int fd = open(probe.fileSystemRepresentation, O_CREAT | O_EXCL | O_WRONLY | O_CLOEXEC, 0600);
    if (fd >= 0) {
        struct stat st;
        if (fstat(fd, &st) == 0) top = st.st_ino;
        close(fd);
        unlink(probe.fileSystemRepresentation);
    }
    const uint64_t margin = 262144, fallbackTop = 40000000;
    uint64_t start = top ? top + margin : fallbackTop;

    char path[PATH_MAX];
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;
    uint64_t scanned = 0, hits = 0;
    NSString *found = nil;

    for (uint64_t inode = start; inode >= 16; --inode) {
        if ((inode & 4095) == 0 && NSProcessInfo.processInfo.systemUptime - began > 20.0) break;
        scanned++;
        if (fsgetpath(path, sizeof(path), &volume.f_fsid, inode) <= 0) continue;
        if (!strstr(path, "Containers/Data/Application/")) continue;
        if (!strstr(path, "com.tencent.xin")) continue;
        hits++;
        NSString *full = [NSString stringWithUTF8String:path];
        if (!full.length) continue;
        if ([full hasPrefix:@"/var/"]) full = [@"/private" stringByAppendingString:full];
        NSArray<NSString *> *parts = [full componentsSeparatedByString:@"/"];
        NSUInteger idx = [parts indexOfObject:@"Application"];
        if (idx == NSNotFound || idx + 1 >= parts.count) continue;
        NSString *uuid = parts[idx + 1];
        if (![[NSUUID alloc] initWithUUIDString:uuid]) continue;
        NSString *container = [@"/private/var/mobile/Containers/Data/Application"
                               stringByAppendingPathComponent:uuid];
        [log appendFormat:@"inode %llu → %@\n  容器：%@\n", inode, full, container];
        found = container;
        break;
    }
    [log appendFormat:@"inode 扫描：从 %llu 向下扫 %llu 个 inode，命中微信路径 %llu 个，用时 %.2fs%@\n",
     start, scanned, hits, NSProcessInfo.processInfo.systemUptime - began,
     found ? @"" : @"（未找到）"];
    return found;
}

/// LSApplicationProxy 给出的容器路径。只用于定位，不代表已经有访问权。
static NSString *WCContainerPathFromLS(NSMutableString *log) {
    dlopen("/System/Library/Frameworks/CoreServices.framework/CoreServices", RTLD_LAZY | RTLD_LOCAL);
    Class proxy = NSClassFromString(@"LSApplicationProxy");
    SEL proxySel = NSSelectorFromString(@"applicationProxyForIdentifier:");
    if (!proxy || ![proxy respondsToSelector:proxySel]) {
        [log appendString:@"LSApplicationProxy 不可用\n"];
        return nil;
    }
    id appProxy = ((id (*)(id, SEL, NSString *))objc_msgSend)(proxy, proxySel, @"com.tencent.xin");
    if (!appProxy) {
        [log appendString:@"LSApplicationProxy 返回 nil（微信可能没有安装）\n"];
        return nil;
    }
    for (NSString *key in @[@"dataContainerURL", @"containerURL"]) {
        SEL getter = NSSelectorFromString(key);
        if (![appProxy respondsToSelector:getter]) continue;
        id value = ((id (*)(id, SEL))objc_msgSend)(appProxy, getter);
        NSString *path = [value isKindOfClass:NSURL.class] ? ((NSURL *)value).path : nil;
        if (!path.length) continue;
        if ([path hasPrefix:@"/var/"]) path = [@"/private" stringByAppendingString:path];
        [log appendFormat:@"LSApplicationProxy.%@ = %@\n", key, path];
        if ([path hasPrefix:@"/private/var/mobile/Containers/Data/Application/"]) return path;
    }
    return nil;
}

/// 读容器身份（xattr 优先，metadata.plist 兜底），判断是不是微信。
static BOOL WCContainerIsWeChat(NSString *dir) {
    char buf[2048];
    ssize_t n = getxattr(dir.fileSystemRepresentation,
                         "com.apple.containermanager.identity", buf, sizeof(buf) - 1, 0, 0);
    if (n > 0) {
        buf[n] = '\0';
        if (strstr(buf, "com.tencent.xin")) return YES;
    }
    NSString *meta = [dir stringByAppendingPathComponent:
                      @".com.apple.mobile_container_manager.metadata.plist"];
    NSData *data = [NSData dataWithContentsOfFile:meta];
    if (!data.length) return NO;
    id plist = [NSPropertyListSerialization propertyListWithData:data options:0 format:nil error:nil];
    NSDictionary *dict = [plist isKindOfClass:NSDictionary.class] ? plist : nil;
    NSString *ident = [dict[@"MCMMetadataIdentifier"] isKindOfClass:NSString.class]
        ? dict[@"MCMMetadataIdentifier"] : nil;
    return [ident isEqualToString:@"com.tencent.xin"];
}

/// 授权并实测能打开容器根。
static BOOL WCOpenContainer(NSString *path, NSString *label, NSMutableString *log) {
    NSString *method = nil;
    BOOL ok = WCHDEnsureAccess(path, &method);
    [log appendFormat:@"%@：%@ → %@（%@）\n", label, path, ok ? @"可访问" : @"被拒绝", method ?: @"?"];
    return ok;
}

NSString *WCWeChatDataContainer(NSString **diagnostic) {
    NSMutableString *log = [NSMutableString string];

    // 方法 1：LSApplicationProxy 给出路径，再由 hotd0g 签发访问权。
    NSString *lsPath = WCContainerPathFromLS(log);

    // 方法 2：hotd0g 枚举 Containers/Data/Application，按容器身份找微信。
    NSMutableArray<NSString *> *candidates = [NSMutableArray array];
    if (lsPath.length) [candidates addObject:lsPath];

    NSString *listErr = nil;
    NSArray<NSString *> *apps =
        WCHDListDirectory(@"/private/var/mobile/Containers/Data/Application", &listErr);
    if (apps) {
        [log appendFormat:@"hotd0g 枚举 Application：%lu 个容器\n", (unsigned long)apps.count];
        for (NSString *dir in apps) {
            if (!WCHDEnsureAccess(dir, NULL)) continue;
            if (WCContainerIsWeChat(dir)) {
                [log appendFormat:@"  身份命中：%@\n", dir];
                [candidates addObject:dir];
                break;
            }
        }
    } else {
        [log appendFormat:@"hotd0g 枚举 Application 失败：%@\n", listErr ?: @"未知"];
    }

    for (NSString *candidate in candidates) {
        if (!WCOpenContainer(candidate, @"微信容器", log)) continue;
        if (diagnostic) *diagnostic = log;
        return candidate;
    }

    // 方法 3：inode 反查（只找路径，仍然要 hotd0g 授权）。
    NSString *scanned = WCInodeScanWeChatContainer(log);
    if (scanned.length) {
        if (WCOpenContainer(scanned, @"inode 反查候选", log)) {
            if (diagnostic) *diagnostic = log;
            return scanned;
        }
    }

    if (!lsPath.length && !apps) {
        [log appendString:@"没有找到微信数据容器：确认微信已安装并至少登录过一次。\n"];
    }
    if (diagnostic) *diagnostic = log;
    return nil;
}
#pragma mark - 递归查找 mmexpt

/// 延后扫描的大型媒体/缓存目录（主扫描未命中 mmexpt 时再兜底扫描）。
@interface WCDeferredDir : NSObject
@property (nonatomic, copy) NSString *path;
@property (nonatomic, assign) int depth;
@end

@implementation WCDeferredDir
@end

/// 递归遍历的状态。微信容器可能有几十 GB、几十万条目，所以要有优先级、子树限流、总预算和超时。
typedef struct {
    NSMutableArray<NSString *> *exptDirs;       ///< 名为 mmexpt 的目录（真正的目标）
    NSMutableArray<NSString *> *exptish;        ///< 名字里带 expt 的其它条目（诊断用）
    NSMutableArray<WCDeferredDir *> *deferred;  ///< 延后扫描的大型媒体/系统缓存目录
    NSMutableString *tree;                      ///< 浅层结构文本（诊断用）
    NSUInteger treeLines;                       ///< 已写入 tree 的行数
    NSUInteger budget;                          ///< 还能访问多少个目录项
    NSUInteger visited;                         ///< 已访问的目录项
    NSUInteger dirs;                            ///< 已进入的目录数
    NSUInteger openFailed;                      ///< opendir 失败次数
    NSUInteger depthLimited;                    ///< 因深度上限而没继续下钻的目录数
    NSUInteger subtreeCapped;                   ///< 单棵深层子树触及局部预算上限的次数
    NSUInteger skippedHeavy;                    ///< 已命中目标后跳过的大型缓存目录数
    NSTimeInterval deadline;                    ///< 绝对超时点（systemUptime）
    BOOL deferHeavy;                            ///< 当前阶段是否延后大型媒体/缓存目录
    BOOL timedOut;
    BOOL budgetHit;
} WCTreeScan;

static const NSUInteger kTreeLineLimit = 2000;
static const NSUInteger kTotalBudget = 2000000;
static const NSUInteger kSubtreeBudgetCap = 200000;
static const int kMaxDepth = 8;

static BOOL WCIsHex32(NSString *name) {
    if (name.length != 32) return NO;
    for (NSUInteger i = 0; i < 32; ++i) {
        unichar c = [name characterAtIndex:i];
        BOOL hex = (c >= '0' && c <= '9') || (c >= 'a' && c <= 'f') || (c >= 'A' && c <= 'F');
        if (!hex) return NO;
    }
    return YES;
}

/// 聊天媒体、小程序包、全文索引及系统渲染缓存等重型目录：体量极大（常有数十万文件），
/// 主扫描阶段先延后，避免像 Issue #12 那样在 Documents/.../Img 里耗光预算而漏掉 Library/WechatPrivate。
static BOOL WCIsHeavyDir(NSString *name) {
    static NSSet<NSString *> *heavy;
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        heavy = [NSSet setWithArray:@[
            @"img", @"imgv2", @"video", @"audio", @"voice", @"emoticon",
            @"bakchatfile", @"mmappmsgdownload", @"mmappmsgupload",
            @"filebrowse", @"fileindex", @"newchatbk", @"fts",
            @"weapp", @"magicpkg", @"flutterupdate", @"mmlive",
            @"mmliveextendedtemp", @"finder", @"opendata", @"appicon",
            @"webkit", @"splashboard", @"fscacheddata",
            @"com.apple.opengl", @"com.apple.metal",
            @"httpstorages", @"saved application state",
        ]];
    });
    return [heavy containsObject:name.lowercaseString];
}

/// 目录扫描优先级（数值越小越优先）：确保第一时间直达
/// Library/WechatPrivate/<MD5>/mmexpt（真实路径，见 WCDirectMmexptDirectories 注释）。
static int WCDirPriority(NSString *name, int depth) {
    if ([name rangeOfString:@"expt" options:NSCaseInsensitiveSearch].location != NSNotFound) {
        return 0;
    }
    if (depth == 0) {
        if ([name isEqualToString:@"Library"]) return 1;
        if ([name isEqualToString:@"Documents"]) return 2;
        return 3;
    }
    if (depth == 1) {
        if ([name isEqualToString:@"WechatPrivate"]) return 1;
        if ([name isEqualToString:@"Caches"]) return 2;
        if ([name isEqualToString:@"MMappedKV"] ||
            [name isEqualToString:@"Application Support"] ||
            WCIsHex32(name)) {
            return 3;
        }
        if (WCIsHeavyDir(name)) return 9;
        return 4;
    }
    if (WCIsHex32(name)) return 1;
    if (WCIsHeavyDir(name)) return 9;
    return 3;
}

static void WCScanTree(WCTreeScan *s, NSString *dir, int depth);

/// 对 depth >= 3 的子树施加局部预算上限，防止单个未知超大目录耗尽全局预算。
static void WCScanSubtreeWithCap(WCTreeScan *s, NSString *path, int childDepth) {
    NSUInteger savedExtra = 0;
    if (childDepth >= 3 && s->budget > kSubtreeBudgetCap) {
        savedExtra = s->budget - kSubtreeBudgetCap;
        s->budget = kSubtreeBudgetCap;
    }
    WCScanTree(s, path, childDepth);
    if (savedExtra > 0) {
        if (s->budgetHit) s->subtreeCapped++;
        s->budget += savedExtra;
        s->budgetHit = NO;
    }
}

static void WCScanTree(WCTreeScan *s, NSString *dir, int depth) {
    if (s->timedOut || s->budgetHit) return;
    if (depth > kMaxDepth) { s->depthLimited++; return; }

    DIR *d = opendir(dir.fileSystemRepresentation);
    if (!d) {
        s->openFailed++;
        if (depth <= 1) {
            [s->tree appendFormat:@"%@⚠️ opendir 失败 errno=%d (%s)\n",
             [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0],
             errno, strerror(errno)];
        }
        return;
    }
    s->dirs++;

    @autoreleasepool {
        NSMutableArray<NSString *> *foundHere = [NSMutableArray array];
        NSMutableArray<NSString *> *childDirs = [NSMutableArray array];
        NSMutableArray<NSString *> *leafLines = (depth <= 2) ? [NSMutableArray array] : nil;

        struct dirent *entry;
        while ((entry = readdir(d)) != NULL) {
            if (s->timedOut || s->budgetHit) break;
            const char *raw = entry->d_name;
            if (raw[0] == '.' && (raw[1] == '\0' || (raw[1] == '.' && raw[2] == '\0'))) continue;

            if (s->budget == 0) { s->budgetHit = YES; break; }
            s->budget--;
            s->visited++;
            if ((s->visited & 2047) == 0 &&
                NSProcessInfo.processInfo.systemUptime > s->deadline) {
                s->timedOut = YES;
                break;
            }

            NSString *name = nil;
            NSString *full = nil;

            // d_type 在 APFS 上可用；DT_UNKNOWN 时退回 lstat。
            BOOL isDir = NO, isLink = NO;
            if (entry->d_type == DT_DIR) {
                isDir = YES;
            } else if (entry->d_type == DT_LNK) {
                isLink = YES;
            } else if (entry->d_type == DT_UNKNOWN) {
                name = [NSString stringWithUTF8String:raw];
                if (!name.length) continue;
                full = [dir stringByAppendingPathComponent:name];
                struct stat st;
                if (lstat(full.fileSystemRepresentation, &st) == 0) {
                    isDir = S_ISDIR(st.st_mode);
                    isLink = S_ISLNK(st.st_mode);
                }
            }

            if (isDir && strcmp(raw, "mmexpt") == 0) {
                if (!name) name = @"mmexpt";
                if (!full) full = [dir stringByAppendingPathComponent:name];
                [s->exptDirs addObject:full];
                [foundHere addObject:name];
                continue; // 目标已找到，不再往下钻
            }

            if (strcasestr(raw, "expt") != NULL) {
                if (!name) name = [NSString stringWithUTF8String:raw];
                if (name.length) {
                    if (!full) full = [dir stringByAppendingPathComponent:name];
                    [s->exptish addObject:full];
                    if (s->exptish.count > 200) [s->exptish removeObjectAtIndex:0];
                }
            }

            if (isDir && !isLink) {
                if (!name) name = [NSString stringWithUTF8String:raw];
                if (name.length) [childDirs addObject:name];
            } else if (leafLines && leafLines.count < kTreeLineLimit) {
                if (!name) name = [NSString stringWithUTF8String:raw];
                if (name.length) {
                    [leafLines addObject:isLink ? [name stringByAppendingString:@" →"] : name];
                }
            }
        }
        closedir(d);

        NSString *indent = (foundHere.count || depth <= 2)
            ? [@"" stringByPaddingToLength:depth * 2 withString:@" " startingAtIndex:0]
            : nil;

        for (NSString *hit in foundHere) {
            [s->tree appendFormat:@"%@★ %@  ← 实验目录\n", indent, hit];
            s->treeLines++;
        }

        if (leafLines.count) {
            [leafLines sortUsingSelector:@selector(compare:)];
            for (NSString *leaf in leafLines) {
                if (s->treeLines >= kTreeLineLimit) break;
                [s->tree appendFormat:@"%@%@\n", indent, leaf];
                s->treeLines++;
            }
        }

        [childDirs sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
            int pa = WCDirPriority(a, depth);
            int pb = WCDirPriority(b, depth);
            if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
            return [a compare:b];
        }];

        for (NSString *childName in childDirs) {
            if (depth <= 2 && s->treeLines < kTreeLineLimit) {
                [s->tree appendFormat:@"%@%@/\n", indent, childName];
                s->treeLines++;
            }
            if (s->timedOut || s->budgetHit) continue;

            NSString *childFull = [dir stringByAppendingPathComponent:childName];
            if (s->deferHeavy && WCIsHeavyDir(childName)) {
                WCDeferredDir *item = [[WCDeferredDir alloc] init];
                item.path = childFull;
                item.depth = depth + 1;
                [s->deferred addObject:item];
                continue;
            }
            WCScanSubtreeWithCap(s, childFull, depth + 1);
        }
    }
}

/// Phase 0：直接探测已知的 mmexpt 候选路径，不做全树遍历。
///
/// 只判断 mmexpt 目录是否存在（与 WCScanTree 的命中语义一致），
/// 顺带在日志里注明 exptappkey.cache / exptappitem.cache 是否在位。
/// 返回命中的 mmexpt 目录（已去重、未排序，调用方沿用原有排序）。
///
/// 背景：Issue #12 的根因是全树 DFS 在 Documents/.../Img 这类重型目录里耗尽预算，
/// 导致真正的 mmexpt 被假阴性漏掉。这里先按已知布局直查，
/// 命中就完全不必进入几十 GB 的全树扫描；未命中才退回原有 DFS 兜底。
///
/// 真实路径（1.0.2 日志实测确认）：
///   +[CUtility GetLibraryCachePath] 名字里带 Cache，实际用的是 NSLibraryDirectory，
///   并在后面追加 /WechatPrivate。所以实验缓存在
///     <Data 容器>/Library/WechatPrivate/<MD5(用户名)>/mmexpt/
///   里面是 exptappkey.cache 与 exptappitem.cache。
///   旧版本按 Library/Caches/<MD5>/mmexpt 探测，全部落空。
static NSArray<NSString *> *WCDirectMmexptDirectories(NSString *container,
                                                       NSMutableString *log) {
    NSFileManager *fm = NSFileManager.defaultManager;
    NSMutableArray<NSString *> *found = [NSMutableArray array];

    // 候选 1（主路径，已实测）：Library/WechatPrivate/<子目录>/mmexpt
    // 候选 2：Library/WechatPrivate/mmexpt（无账号子目录）
    // 候选 3：Library/Caches/<子目录>/mmexpt（旧假设，保留兼容）
    // 候选 4：Library/Caches/mmexpt
    // 候选 5：Library/Caches/com.tencent.xin/<子目录>/mmexpt
    NSString *library = [container stringByAppendingPathComponent:@"Library"];
    NSString *privateDir = [library stringByAppendingPathComponent:@"WechatPrivate"];
    NSString *caches = [library stringByAppendingPathComponent:@"Caches"];

    void (^checkMmexpt)(NSString *) = ^(NSString *candidate) {
        BOOL isDir = NO;
        if (![fm fileExistsAtPath:candidate isDirectory:&isDir] || !isDir) return;
        if ([found containsObject:candidate]) return;
        [found addObject:candidate];
        BOOL hasKey = [fm fileExistsAtPath:
            [candidate stringByAppendingPathComponent:@"exptappkey.cache"]];
        BOOL hasItem = [fm fileExistsAtPath:
            [candidate stringByAppendingPathComponent:@"exptappitem.cache"]];
        [log appendFormat:@"  直接定位命中：%@（exptappkey.cache %@，exptappitem.cache %@）\n",
         candidate, hasKey ? @"在" : @"不在", hasItem ? @"在" : @"不在"];
    };

    // 枚举一个父目录的全部子目录，对每个子目录查 <子目录>/mmexpt。
    // 父目录不存在/不可读时静默跳过（只记一行），避免 Documents 下几十个子目录刷屏。
    void (^probeChildren)(NSString *, NSString *) = ^(NSString *parent, NSString *label) {
        NSError *error = nil;
        NSArray<NSString *> *children = WCListDir(parent, &error);
        if (!children) {
            [log appendFormat:@"  直接定位：%@ 不可枚举（%@）\n", label,
             error.localizedDescription ?: @"未知错误"];
            return;
        }
        NSUInteger hitsBefore = found.count;
        for (NSString *child in children) {
            if ([child isEqualToString:@"."] || [child isEqualToString:@".."]) continue;
            NSString *childPath = [parent stringByAppendingPathComponent:child];
            BOOL isDir = NO;
            if (![fm fileExistsAtPath:childPath isDirectory:&isDir] || !isDir) continue;
            checkMmexpt([childPath stringByAppendingPathComponent:@"mmexpt"]);
        }
        if (found.count == hitsBefore) {
            [log appendFormat:@"  直接定位：%@ 下枚举 %lu 个条目，未命中。\n",
             label, (unsigned long)children.count];
        }
    };

    [log appendString:@"\n── 直接定位（Phase 0）──\n"];
    // 主路径：Library/WechatPrivate/<账号>/mmexpt
    probeChildren(privateDir, @"Library/WechatPrivate");
    checkMmexpt([privateDir stringByAppendingPathComponent:@"mmexpt"]);
    // 旧假设兜底：Library/Caches/<账号>/mmexpt
    probeChildren(caches, @"Library/Caches");
    checkMmexpt([caches stringByAppendingPathComponent:@"mmexpt"]);
    // 候选 5：Library/Caches/com.tencent.xin/<子目录>/mmexpt
    probeChildren([caches stringByAppendingPathComponent:@"com.tencent.xin"],
                  @"Library/Caches/com.tencent.xin");

    if (!found.count) [log appendString:@"  直接定位：5 条候选路径均未命中。\n"];
    return found;
}

NSArray<NSString *> *WCExptDirectories(NSString **diagnostic) {
    NSMutableString *log = [NSMutableString string];
    NSString *container = WCWeChatDataContainer(&log);
    if (!container) {
        if (diagnostic) *diagnostic = log;
        return @[];
    }

    // 对容器根申请扩展：实测 std flags 可以签发，扩展覆盖整棵子树，
    // 所以不需要再猜 mmexpt 到底在 WechatPrivate 还是 Caches、几层嵌套。
    NSString *method = nil;
    int64_t token = WCGrantAccess(container, &method);
    [log appendFormat:@"授权容器根 %@\n  → %@\n", container, method ?: @"(nil)"];
    if (token < 0) {
        if (diagnostic) *diagnostic = log;
        return @[];
    }

    // 计时起点放在 Phase 0 之前：日志里的「用时」要包含直接定位本身。
    NSTimeInterval began = NSProcessInfo.processInfo.systemUptime;

    // Phase 0：先直接探测已知路径；命中即返回，不做全树扫描。
    NSArray<NSString *> *directDirs = WCDirectMmexptDirectories(container, log);
    BOOL directHit = directDirs.count > 0;
    BOOL scanRan = NO;

    WCTreeScan scan;
    scan.exptDirs = [NSMutableArray array];
    scan.exptish = [NSMutableArray array];
    scan.deferred = [NSMutableArray array];
    scan.tree = [NSMutableString string];
    scan.treeLines = 0;
    scan.budget = kTotalBudget;
    scan.visited = 0;
    scan.dirs = 0;
    scan.openFailed = 0;
    scan.depthLimited = 0;
    scan.subtreeCapped = 0;
    scan.skippedHeavy = 0;
    scan.deferHeavy = YES;
    scan.timedOut = NO;
    scan.budgetHit = NO;
    // 全树扫描的超时只从扫描开始算，不被 Phase 0 占用。
    scan.deadline = NSProcessInfo.processInfo.systemUptime + 40.0;

    if (!directHit) {
        scanRan = YES;
        // 第一阶段：按优先级（Library/WechatPrivate 优先）扫描全容器，暂缓进入聊天图片/视频等重型目录。
        WCScanTree(&scan, container, 0);

        // 第二阶段：若常规目录完全未命中 mmexpt，再用剩余预算兜底扫描延后的重型目录。
        if (scan.exptDirs.count == 0 && scan.deferred.count > 0 && !scan.timedOut && !scan.budgetHit) {
            scan.deferHeavy = NO;
            for (WCDeferredDir *item in scan.deferred) {
                if (scan.timedOut || scan.budgetHit) break;
                WCScanSubtreeWithCap(&scan, item.path, item.depth);
            }
        } else if (scan.exptDirs.count > 0) {
            scan.skippedHeavy = scan.deferred.count;
        }
    }

    // 容器结构与遍历统计两段日志只在实际扫描时输出；直接定位命中时跳过。
    if (scanRan) {
        [log appendFormat:@"\n── 容器结构（深度 ≤ 2，最多 %lu 行）──\n", (unsigned long)kTreeLineLimit];
        [log appendString:scan.tree];
        if (scan.treeLines >= kTreeLineLimit) [log appendString:@"…（结构输出已达上限）\n"];

        [log appendFormat:@"\n── 遍历统计 ──\n"
                           @"访问条目 %lu，进入目录 %lu，opendir 失败 %lu，"
                           @"因深度上限未下钻 %lu",
         (unsigned long)scan.visited, (unsigned long)scan.dirs,
         (unsigned long)scan.openFailed, (unsigned long)scan.depthLimited];
        if (scan.skippedHeavy > 0) {
            [log appendFormat:@"，已命中后跳过大型缓存目录 %lu", (unsigned long)scan.skippedHeavy];
        }
        if (scan.subtreeCapped > 0) {
            [log appendFormat:@"，单子树超限截断 %lu", (unsigned long)scan.subtreeCapped];
        }
        [log appendFormat:@"\n用时 %.2fs%@%@\n",
         NSProcessInfo.processInfo.systemUptime - began,
         scan.timedOut ? @"（超时中止，结果可能不完整）" : @"",
         scan.budgetHit ? @"（总条目预算用尽，结果可能不完整）" : @""];
    } else {
        [log appendFormat:@"\n── 直接定位完成 ──\n"
                           @"跳过全树扫描，用时 %.4fs\n",
         NSProcessInfo.processInfo.systemUptime - began];
    }

    if (scan.exptish.count) {
        [log appendFormat:@"\n── 名字带 expt 的条目（%lu 个，最多列 40）──\n",
         (unsigned long)scan.exptish.count];
        NSUInteger shown = 0;
        for (NSString *path in scan.exptish) {
            if (shown++ >= 40) break;
            [log appendFormat:@"  %@\n", path];
        }
    }

    NSArray<NSString *> *result = [(directHit ? directDirs : scan.exptDirs)
        sortedArrayUsingSelector:@selector(compare:)];
    if (result.count) {
        [log appendFormat:@"\n── 命中 mmexpt（%lu 个）──\n", (unsigned long)result.count];
        for (NSString *path in result) [log appendFormat:@"  %@\n", path];
    } else if (scanRan && (scan.budgetHit || scan.timedOut)) {
        // 关键修复：预算耗尽/超时时不再断言「整棵树没有 mmexpt」。
        [log appendString:@"\n扫描未完成（条目预算用尽或超时），无法断定 mmexpt 不存在。\n"];
        [log appendString:@"直接定位的 5 条候选路径也未命中：可能是微信还没落盘实验缓存，"
                           @"可先完全退出微信、冷启动进主界面一次、再清后台后重试。\n"];
        if (scan.exptish.count) {
            [log appendString:@"但存在名字带 expt 的条目（见上），实验数据可能换了目录名。\n"];
        }
    } else {
        [log appendString:@"\n整棵容器树里没有名为 mmexpt 的目录。\n"];
        if (scan.exptish.count) {
            [log appendString:@"但存在名字带 expt 的条目（见上），实验数据可能换了目录名。\n"];
        } else {
            [log appendString:@"也没有任何名字带 expt 的条目：微信可能还没落盘实验缓存"
                               @"（可尝试先打开一次微信进入主界面，再彻底退出后台重试），"
                               @"或该账号的实验数据在别的位置。\n"];
        }
    }

    WCReleaseAccess(token);
    if (diagnostic) *diagnostic = log;
    return result;
}
