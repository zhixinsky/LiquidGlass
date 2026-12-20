# LiquidGlass for Douyin & WeChat

为 iPhone 上的抖音和微信打造的 iOS 26 风格液态玻璃视觉增强。

目标：把抖音、微信的整体风格改为苹果同款液态玻璃，包括但不限于底部导航栏、顶部导航栏、聊天列表、聊天页、发现页等。

## 重要说明

这不是一个普通的 App Store IPA。普通 IPA 装到 iPhone 上改不了系统文件，也改不了其他 App 的界面。

这个项目走注入路线：通过 TrollStore / 越狱注入，在抖音、微信启动时 Hook 它们的 UIKit 界面，再按 iOS 26 的 Liquid Glass 效果重绘。

沙箱外访问（读取 / 改写抖音、微信的数据容器）改用 hotd0g 方案，工程参考 kolbicz/WQFiles。原来的 worse_query 已在 iOS 27.3 beta 2（build 24C5049d）被 Apple 修复，不再作为路线依赖；Erosion-CN、GestaltX、mond、LiveContainer、misaka26 等只作为辅助思路参考。

## 访问方案：hotd0g

原理：siriactionsd 暴露的 `VCVoiceShortcutManagerAccessWrapper resolveBookmarkData:completion:` 漏掉了 `allowFileBookmarksAccess` 检查，可以解析调用方构造的 bookmark；再链上 `PhotosFileProvider` 的路径穿越和 `LocalStorage` 的 `fid=<inode>`，拿到 mobile 用户树下的读写权限。不需要越狱，也不需要内核漏洞。

可达范围（mobile 用户树）：

- `/private/var/mobile/Containers`：App 数据容器、扩展容器、内部守护进程、App Group —— 抖音 / 微信的容器在这一层
- `/private/var/mobile/Media`：DCIM、PhotoData、Books、下载
- `/private/var/mobile/Library`：iOS 27 可读；iOS 15–18 被拒（iOS 27.2.1 上部分子目录被拒）
- 不可达：`/private/var/containers/Bundle/Application`（App 包）、System Data、System Groups、`/private/var/db`、`/Applications`

版本与载体（FileProvider carrier）：

| iOS 版本 | hotd0g | 需要载体 | 说明 |
| --- | --- | --- | --- |
| 15.0 – 17.x | 支持 | 不需要 | 直接可访问 Containers / Media |
| 18.x | 支持 | 需要 | iOS 18.7.8 起 Library 全被拒 |
| 26.0 – 26.7.3 | 支持 | 不需要 | worse_query 在此区间仍可用 |
| 27.0 – 27.3 beta 1 | 支持 | 需要 | worse_query 仍可用 |
| 27.3 beta 2 及更高 | 支持 | 需要 | worse_query 已被修复，只能走 hotd0g |

载体做法：自动获取，无需用户选择。优先用本 App 的 Documents（Info.plist 里 `UIFileSharingEnabled` + `LSSupportsOpeningDocumentsInPlace` 让它成为 LocalStorage FileProvider 域，书签自带 blob），失败再走 iCloud Drive（先解析 `Mobile Documents` 拿 scope，再给 `com~apple~CloudDocs` 建书签）。两条都失败时才需要手动指定「我的 iPhone」下的文件夹兜底。

签名要求：hotd0g 不需要特殊 entitlement，免费证书即可；`application-identifier` 里的 bundle ID 必须与实际安装的一致，否则 XPC 连接报 4097。

边界：hotd0g 只解决文件读写，不提供代码注入。抖音 / 微信的 UI Hook 仍需要 TrollStore / 越狱 / LiveContainer 这类载体，hotd0g 负责访问它们的数据容器（配置、资源、偏好）。

## 访问层模块

- [Hotd0gAccess.h](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Sources/Hotd0g/Hotd0gAccess.h)：连接、载体、授权、容器定位、读写的接口
- [Hotd0gAccess.m](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Sources/Hotd0g/Hotd0gAccess.m)：bookmark 解析与重建、fp: 标识符伪造、Photos 穿越、LocalStorage fid
- [GlassConfig.swift](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Sources/GlassConfig.swift)：按 App、按页面的开关模型
- [LiquidGlassInstaller.swift](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Sources/LiquidGlassInstaller.swift)：把配置写进目标容器并读回校验
- [Hotd0gAccessView.swift](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Demo/Hotd0gAccessView.swift)：真机调试页

```swift
let access = Hotd0gAccess.shared()
try access.connect()                       // 连接 com.apple.siri.VoiceShortcuts.xpc
try access.setCarrierFolder(folderURL)     // iOS 18 / iOS 27 需要；iOS 15–17 可跳过
let container = try access.container(for: HDBundleIDDouyin)
```

## 配置落地

宿主这一侧只负责把配置放进容器，注入进抖音 / 微信的运行时读取自己容器里的同一个文件，这一步不需要再逃逸一次。

- 路径：`<Data 容器>/Library/Application Support/LiquidGlass/config.json`
- 结构：`{ "version": 1, "apps": { "<bundle ID>": { "enabled": true, "pages": { "wechat.chatList": true } } } }`
- 写入流程：定位容器 → 建目录 → 写 JSON → 立即读回比对，不一致就报错

```swift
let installer = LiquidGlassInstaller()
let path = try installer.install(.makeDefault(), for: .wechat)
let config = try installer.loadConfig(for: .douyin)
```

## 注入侧读取

[GlassRuntime.swift](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Sources/GlassRuntime.swift) 在目标进程内直接读 `NSHomeDirectory()` 下的同一个文件，按 mtime 缓存，文件缺失时按默认全开；[GlassGate.swift](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Sources/GlassGate.swift) 提供 `liquidGlassGate(_:)`，页面开关关闭时不套玻璃。

```swift
if GlassRuntime.shared.isEnabled(.wechatChatList) {
    // 给聊天列表套液态玻璃
}
someView.liquidGlassGate(.douyinFeed)   // 或直接用修饰符
```

## 注入层

[GlassInjector.h](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Sources/Injection/GlassInjector.h) / [GlassInjector.m](file:///e:/Surface/工程文件/LiquidGlass-for-Douyin-WeChat/Sources/Injection/GlassInjector.m) 是载入目标进程后执行的模块：

- 构造函数在模块载入后自动安装，只在 bundle ID 为 `com.tencent.xin` / `com.ss.iphone.ugc.Aweme` 时生效
- 交换 `UITabBar` / `UINavigationBar` 的 `didMoveToWindow`，把栏背景改透明后叠一层玻璃；iOS 26 优先 `UIGlassEffect`，取不到就退回系统超薄材质模糊
- 交换 `UITabBarController` 的 `setSelectedIndex:` / `setSelectedViewController:`，切标签时按选中下标映射页面并即时增删玻璃：微信 0 → `wechat.chatList`、2 → `wechat.discover`；抖音 0 → `douyin.feed`、3 → `douyin.messages`、4 → `douyin.profile`，映射不到的标签只按 App 级开关
- 关掉开关时移除玻璃并还原栏的原始 appearance，不会留下「透明但没玻璃」的残局
- 是否生效实时读容器里的 `config.json`（按 mtime 缓存），App 级 `enabled` 与页面级 `pages` 都参与判断
- 页面级布局（聊天气泡、评论抽屉等）仍要按真实类名继续接线，`LGLiquidGlassApplyToView` / `LGLiquidGlassRemoveFromView` 可直接复用

载入方式：用 TrollStore / LiveContainer 把编译产物注入目标进程；打包与签名不在本仓库范围内。如果把它编成静态库，记得给链接参数加 `-ObjC`（或 `-all_load`），否则分类方法和构造函数会被裁掉。

该模块的技术来自 hotd0g 与 WQ Files，两者均为 GPL-3.0，因此这部分代码同样按 GPL-3.0 发布；如需闭源分发，请先评估许可证兼容性。

接入 Xcode：把 `Sources/Hotd0g` 加入目标，并在 Bridging Header 里 `#import "Hotd0gAccess.h"`，Demo 里的 Swift 调试页即可直接调用。

## 适用范围

- 设备：iPhone，iOS 26 风格的液态玻璃
- 目标 App：抖音、微信
- 覆盖界面：底部导航栏、顶部导航栏、聊天列表、聊天页、朋友圈 / 发现页等，后续按页面逐步覆盖

## 风险提示

- 修改第三方 App 界面可能违反抖音、微信的使用条款，有封号风险，请自行评估。
- hotd0g 是未修复的 0 day，Apple 随时可能在后续版本堵掉；注入本身仍需 TrollStore / 越狱 / LiveContainer 环境，不同版本效果可能不同。
- 本项目目前是初始脚手架，README 和实现思路先行，可用的注入代码后续逐步开发和测试。

## 路线图

1. 液态玻璃组件库：按 iOS 26 效果做导航栏、气泡、卡片的玻璃材质
2. 访问层：按 hotd0g 方案实现抖音 / 微信容器访问，按 iOS 版本区分是否需要 FileProvider 载体
3. 抖音注入：底部导航栏、导航栏已接，视频页顶部栏与页面级布局待接线
4. 微信注入：底部导航栏、导航栏已接，聊天列表与聊天页待接线
5. 设置开关：按 App、按页面开关，写入目标容器的 `config.json`

## 参考

- hotd0g（lostfnm）：Siri Shortcuts XPC + PhotosFileProvider 路径穿越 / LocalStorage inode 的沙箱逃逸，覆盖 iOS 15.0 – 27.3
- WQ Files（kolbicz）：hotd0g 的完整工程实现，含 Access Route 切换、载体检测和失败提示。GPL-3.0，复用代码需遵守其协议
- Erosion-CN、GestaltX、mond：MobileGestalt 与系统配置修改
- LiveContainer：iOS App 运行与注入思路
- misaka26、worse_query：早期 TrollRestore / 沙箱逃逸思路，worse_query 自 iOS 27.3 beta 2 起失效，仅作历史参考
