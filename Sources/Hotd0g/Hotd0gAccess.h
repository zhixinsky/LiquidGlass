//
//  Hotd0gAccess.h
//  LiquidGlass for Douyin & WeChat
//
//  hotd0g 沙箱逃逸的访问层：连接 Siri Shortcuts 的 XPC 服务，用伪造的
//  FileProvider bookmark 换取 /private/var/mobile 下的读写权限。
//  技术来源：lostfnm/hotd0g（GPL-3.0），工程参考 kolbicz/WQFiles（GPL-3.0）。
//  本文件与其实现同样以 GPL-3.0 发布。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 错误域，code 见实现文件里的 HDAccessErrorCode
extern NSErrorDomain const HDAccessErrorDomain;

/// 目标 App 的 bundle ID
extern NSString *const HDBundleIDDouyin;
extern NSString *const HDBundleIDWeChat;

/// 两条独立路线：PhotosFileProvider 路径穿越、LocalStorage 的 fid=<inode>
typedef NS_ENUM(NSInteger, HDAccessRoute) {
    HDAccessRoutePhotos = 0,
    HDAccessRouteLocalStorage = 1,
};

typedef NS_ENUM(NSInteger, HDAccessErrorCode) {
    HDAccessErrorNotConnected = 1,
    HDAccessErrorNoCarrier = 2,
    HDAccessErrorUnsupportedPath = 3,
    HDAccessErrorResolveFailed = 4,
    HDAccessErrorNoScope = 5,
    HDAccessErrorFileSystem = 6,
    HDAccessErrorContainerNotFound = 7,
};

/// 一次授权的最终结果
@interface HDGrant : NSObject
/// 调用方请求的路径
@property (nonatomic, copy, readonly) NSString *requestedPath;
/// 守护进程实际返回的路径
@property (nonatomic, copy, readonly) NSString *resolvedPath;
@property (nonatomic, assign, readonly, getter=isGranted) BOOL granted;
@property (nonatomic, assign, readonly, getter=isWritable) BOOL writable;
/// token 里的沙箱扩展类别：read / read-write / exception / unknown
@property (nonatomic, copy, readonly) NSString *tokenClass;
@property (nonatomic, copy, readonly, nullable) NSString *failureReason;
@end

/// 访问层。所有方法都是同步的，第一次调用会建立 XPC 连接。
@interface Hotd0gAccess : NSObject

+ (instancetype)sharedAccess NS_SWIFT_NAME(shared());

/// iOS 18 与 iOS 27 需要用户先提供一次 FileProvider 载体；iOS 15–17 不需要
@property (nonatomic, readonly) BOOL requiresFileProviderCarrier;
/// 是否已有可用的载体书签
@property (nonatomic, readonly, getter=hasCarrier) BOOL carrierAvailable;
@property (nonatomic, readonly, getter=isConnected) BOOL connected;
/// 例如 "iOS 27.0 · hotd0g · 需要载体"
@property (nonatomic, readonly) NSString *platformSummary;

/// 调试日志，可在设置页接到一个文本框
@property (nonatomic, copy, nullable) void (^logger)(NSString *line);

#pragma mark - 连接

- (BOOL)connectWithError:(NSError **)error NS_SWIFT_NAME(connect());

/// 自动获取 FileProvider 载体：自身 Documents（LocalStorage 域）→ iCloud Drive。
/// 只有两条自动路径都拿不到时才需要手动指定文件夹。
- (BOOL)prepareCarrierWithError:(NSError **)error NS_SWIFT_NAME(prepareCarrier());

#pragma mark - 载体

/// 保存用户通过 UIDocumentPicker 选中的文件夹作为载体（只取书签，不读内容）
- (BOOL)setCarrierFolderURL:(NSURL *)url error:(NSError **)error NS_SWIFT_NAME(setCarrierFolder(_:));
- (void)clearCarrier;

#pragma mark - 授权

/// 打开 /private/var/mobile/Containers 或 /private/var/mobile/Media 下的路径
- (HDGrant *)grantPath:(NSString *)path error:(NSError **)error NS_SWIFT_NAME(grant(path:));
/// 打开 App 数据容器的父目录，后续按 UUID 枚举
- (HDGrant *)grantAppContainersRoot:(NSError **)error NS_SWIFT_NAME(grantAppContainersRoot());
/// 用 lstat 能读到的 inode 走 LocalStorage 路线（Library 等不在 Containers 下的路径）
- (HDGrant *)grantPathByInode:(NSString *)path error:(NSError **)error NS_SWIFT_NAME(grant(pathByInode:));

#pragma mark - 容器

/// 按 bundle ID 找到 Data 容器，并顺带对该容器再做一次授权
- (nullable NSString *)dataContainerForBundleID:(NSString *)bundleID error:(NSError **)error NS_SWIFT_NAME(container(for:));

#pragma mark - 文件

- (NSArray<NSString *> *)entriesAtPath:(NSString *)path error:(NSError **)error NS_SWIFT_NAME(entries(atPath:));
- (nullable NSData *)dataAtPath:(NSString *)path maxBytes:(NSUInteger)maxBytes error:(NSError **)error NS_SWIFT_NAME(data(atPath:maxBytes:));
- (BOOL)writeData:(NSData *)data toPath:(NSString *)path error:(NSError **)error NS_SWIFT_NAME(write(_:toPath:));

@end

NS_ASSUME_NONNULL_END
