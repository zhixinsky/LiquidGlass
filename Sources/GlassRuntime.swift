//
//  GlassRuntime.swift
//  LiquidGlass for Douyin & WeChat
//
//  注入侧运行时：进程已经在抖音 / 微信内部，直接读自己容器的配置文件，
//  不需要 hotd0g。宿主只负责用 LiquidGlassInstaller 把配置写进来。
//

import Foundation

public final class GlassRuntime: @unchecked Sendable {

    public static let shared = GlassRuntime()
    public static let relativeDirectory = LiquidGlassInstaller.relativeDirectory
    public static let fileName = LiquidGlassInstaller.fileName

    private let queue = DispatchQueue(label: "liquidglass.runtime.config")
    private var cachedConfig: GlassConfig?
    private var cachedMTime: Date?

    public init() {}

    /// 当前进程所属 App；注入进抖音 / 微信时就是目标 App 自己
    public var currentApp: AppTarget? {
        guard let bundleID = Bundle.main.bundleIdentifier else { return nil }
        return AppTarget(rawValue: bundleID)
    }

    /// 是否在目标 App 进程内（宿主调试页里为 false）
    public var isTargetProcess: Bool { currentApp != nil }

    /// 配置文件路径：注入进程的 NSHomeDirectory() 就是目标 App 的 Data 容器
    public var configURL: URL {
        URL(fileURLWithPath: NSHomeDirectory())
            .appendingPathComponent(Self.relativeDirectory)
            .appendingPathComponent(Self.fileName)
    }

    /// 页面开关：只认当前 App 自己的页面
    public func isEnabled(_ page: GlassPage) -> Bool {
        guard let app = currentApp, app == page.app else { return false }
        return settings(for: app).isEnabled(page)
    }

    public func settings(for app: AppTarget) -> AppGlassSettings {
        loadConfig()[app]
    }

    /// 读配置；文件没变化就用缓存，文件缺失时按默认全开处理
    public func loadConfig() -> GlassConfig {
        queue.sync {
            let url = configURL
            let mtime = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date
            if let cached = cachedConfig, mtime == cachedMTime {
                return cached
            }
            let config: GlassConfig
            if let data = try? Data(contentsOf: url),
               let decoded = try? JSONDecoder().decode(GlassConfig.self, from: data) {
                config = decoded
            } else {
                config = .makeDefault()
            }
            cachedConfig = config
            cachedMTime = mtime
            return config
        }
    }

    /// 强制下次读取重新加载
    public func reload() {
        queue.sync {
            cachedConfig = nil
            cachedMTime = nil
        }
    }
}
