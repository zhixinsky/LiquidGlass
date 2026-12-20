//
//  WCSandbox.h
//  hotd0g 后端门面：授权、微信数据容器定位、mmexpt 实验目录发现。
//
//  后端只使用 lostfnm/hotd0g 的沙盒逃逸链（VoiceShortcuts XPC + 伪造 fp: 书签），
//  不再使用 worse_query，也不需要 App Group 能力。
//  hotd0g 可读写 /private/var/mobile/{Containers, Media, Library} 下 mobile 拥有的内容
//  （不含 Keychain、TCC、实时 Health）。
//

#import <Foundation/Foundation.h>

NS_ASSUME_NONNULL_BEGIN

/// 本 App 签名里的 App Group。hotd0g 本身不需要它；
/// 列出来只用于展示，以及在找 FileProvider 载体时顺带检查 App Group 的 File Provider Storage。
NSArray<NSString *> *WCEntitledAppGroups(void);

/// 探测 hotd0g 后端：连接 VoiceShortcuts XPC → 找 FileProvider 载体 → 三条路线实测。
/// report 输出完整诊断文本。必须在后台线程调用（会阻塞数秒）。
BOOL WCBackendProbe(NSString *_Nullable *_Nullable report);

/// 最近一次后端状态摘要（不会触发探测）。
NSString *WCBackendStatus(void);

/// 为 path 申请访问权。成功返回 0，失败返回 -1；method 输出本次使用的路线/失败原因。
int64_t WCGrantAccess(NSString *path, NSString *_Nullable *_Nullable method);

/// 兼容旧调用：hotd0g 的沙盒扩展属于进程，没有句柄可释放。
void WCReleaseAccess(int64_t handle);

/// 定位微信的 Data 容器根目录，例如
/// /private/var/mobile/Containers/Data/Application/<UUID>
/// 失败返回 nil，diagnostic 输出尝试过程。
NSString *_Nullable WCWeChatDataContainer(NSString *_Nullable *_Nullable diagnostic);

/// 在微信 Data 容器里查找所有名为 mmexpt 的目录（可能多个账号）。
/// 先直接探测已知的 mmexpt 候选路径（Library/WechatPrivate/<账号>/mmexpt 等），
/// 未命中再对容器根授权后遍历整棵子树兜底。
/// diagnostic 输出容器浅层结构、遍历统计和名字带 expt 的条目，便于定位。
NSArray<NSString *> *WCExptDirectories(NSString *_Nullable *_Nullable diagnostic);

NS_ASSUME_NONNULL_END