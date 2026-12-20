//
//  WCHotd0g.h
//  WCDuoGlass 2.0 · hotd0g 后端
//
//  只使用 lostfnm/hotd0g 的沙盒逃逸链：
//    siriactionsd (com.apple.siri.VoiceShortcuts.xpc)
//      → VCVoiceShortcutManagerAccessWrapper resolveBookmarkData:completion:
//      → 伪造 fp: 标识符（0x2070 记录）
//      → PhotosFileProvider 相对路径穿越 / FileProvider.LocalStorage fid=<inode>
//  不再使用 worse_query，也不依赖 App Group。
//
//  GPL-3.0-or-later。hotd0g © 2026 Simon Münch (lostfnm)。
//  文件访问层参考 iOSVNNews/M7C10 的 WQHotd0gBridge（GPL-3.0-or-later）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 同步探测后端是否可用（会连接 XPC、定位 FileProvider 载体）。
/// 必须在后台线程调用。reason 输出失败原因/当前状态。
BOOL WCHDProbe(NSString *_Nullable *_Nullable reason);

/// 后端是否已经探测通过（不触发网络/XPC，可在主线程调用）。
BOOL WCHDCachedAvailable(void);

/// 最近一次探测/授权的状态摘要，可直接展示。
NSString *WCHDStatusSummary(void);

/// 确保当前进程可以访问 path（hotd0g 三条路线：Photos 穿越 / LocalStorage fid / 普通书签）。
/// 成功后该路径（目录为整棵子树）对本进程可读可写（取决于原文件权限）。
/// method 输出使用的路线，失败时输出三条路线各自的原因。
BOOL WCHDEnsureAccess(NSString *path, NSString *_Nullable *_Nullable method);

/// 目录枚举（内部先 EnsureAccess，再 opendir）。
NSArray<NSString *> *_Nullable WCHDListDirectory(NSString *path, NSString *_Nullable *_Nullable error);

/// path 当前是否真的可打开（open/opendir 实测，不申请新授权）。
BOOL WCHDIsAccessible(NSString *path);

/// 一行运行环境快照（bundle / appid / get-task-allow / app groups / 是否在 LiveContainer 中）。
NSString *WCHDSignatureSnapshot(void);

/// 生成一份人类可读的后端诊断报告（连接、entitlement、载体、三条路线实测）。
/// 只读，不写任何数据。在后台线程调用。
NSString *WCHDDiagnosticReport(void);

NS_ASSUME_NONNULL_END