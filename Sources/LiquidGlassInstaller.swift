//
//  LiquidGlassInstaller.swift
//  LiquidGlass for Douyin & WeChat
//
//  配置落地：通过 hotd0g 拿到目标 App 的数据容器，把液态玻璃配置写进
//  Library/Application Support/LiquidGlass/config.json。
//  注入进抖音 / 微信的运行时随后读同一个文件，决定哪些页面启用玻璃效果。
//

import Foundation

public struct LiquidGlassInstaller {

    public enum InstallerError: LocalizedError {
        case containerNotFound(AppTarget)
        case encodingFailed(String)
        case writeFailed(String)
        case readbackMismatch(String)
        case notInstalled(String)
        case readFailed(String)
        case decodeFailed(String)

        public var errorDescription: String? {
            switch self {
            case .containerNotFound(let app):
                return "没有找到 \(app.displayName) 的数据容器"
            case .encodingFailed(let reason):
                return "配置编码失败：\(reason)"
            case .writeFailed(let path):
                return "写入失败：\(path)"
            case .readbackMismatch(let path):
                return "写入后读回的内容不一致：\(path)"
            case .notInstalled(let path):
                return "还没有写入配置：\(path)"
            case .readFailed(let path):
                return "读取失败：\(path)"
            case .decodeFailed(let reason):
                return "配置解析失败：\(reason)"
            }
        }
    }

    /// 目标容器内的相对目录
    public static let relativeDirectory = "Library/Application Support/LiquidGlass"
    public static let fileName = "config.json"

    private let access: Hotd0gAccess

    public init(access: Hotd0gAccess = Hotd0gAccess.shared()) {
        self.access = access
    }

    // MARK: - 路径

    /// 目标 App 的配置文件绝对路径；会顺带完成容器定位与授权
    public func configPath(for app: AppTarget) throws -> String {
        // 定位失败时 ObjC 侧返回空串
        let container = try access.container(for: app.rawValue)
        guard !container.isEmpty else {
            throw InstallerError.containerNotFound(app)
        }
        let directory = (container as NSString).appendingPathComponent(Self.relativeDirectory)
        return (directory as NSString).appendingPathComponent(Self.fileName)
    }

    public func isInstalled(for app: AppTarget) throws -> Bool {
        FileManager.default.fileExists(atPath: try configPath(for: app))
    }

    // MARK: - 写入

    /// 写入配置，写完立刻读回比对；返回写入路径
    @discardableResult
    public func install(_ config: GlassConfig, for app: AppTarget) throws -> String {
        let path = try configPath(for: app)
        let directory = (path as NSString).deletingLastPathComponent

        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
        } catch {
            throw InstallerError.writeFailed(directory)
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        let data: Data
        do {
            data = try encoder.encode(config)
        } catch {
            throw InstallerError.encodingFailed(error.localizedDescription)
        }

        do {
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
        } catch {
            throw InstallerError.writeFailed(path)
        }

        let readback = try loadConfig(for: app)
        guard readback == config else {
            throw InstallerError.readbackMismatch(path)
        }
        return path
    }

    /// 只更新某个 App 的开关，其余保持不变
    @discardableResult
    public func update(_ settings: AppGlassSettings, for app: AppTarget) throws -> String {
        var config: GlassConfig
        if let existing = try? loadConfig(for: app) {
            config = existing
        } else {
            config = .makeDefault()
        }
        config[app] = settings
        return try install(config, for: app)
    }

    // MARK: - 读取

    public func loadConfig(for app: AppTarget) throws -> GlassConfig {
        let path = try configPath(for: app)
        guard FileManager.default.fileExists(atPath: path) else {
            throw InstallerError.notInstalled(path)
        }
        let data: Data
        do {
            data = try Data(contentsOf: URL(fileURLWithPath: path))
        } catch {
            throw InstallerError.readFailed(path)
        }
        do {
            return try JSONDecoder().decode(GlassConfig.self, from: data)
        } catch {
            throw InstallerError.decodeFailed(error.localizedDescription)
        }
    }

    // MARK: - LiveContainer

    /// LiveContainer 里注入的 App 跑在 LiveContainer 进程内，
    /// 额外把同一份配置写进 LiveContainer 自己的容器，注入的 dylib 才能读到。
    @discardableResult
    public func installShared(_ config: GlassConfig,
                              liveContainerBundleID: String = "com.kdt.livecontainer") throws -> String? {
        guard let container = try access.container(for: liveContainerBundleID),
              !container.isEmpty else { return nil }
        let directory = (container as NSString).appendingPathComponent(Self.relativeDirectory)
        let path = (directory as NSString).appendingPathComponent(Self.fileName)
        // 再写一份到 Documents，兼容 LiveContainer 把 guest 家目录指到 Documents 的情况
        let altDirectory = ((container as NSString).appendingPathComponent("Documents/LiquidGlass"))
        do {
            try FileManager.default.createDirectory(atPath: directory, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(atPath: altDirectory, withIntermediateDirectories: true)
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(config)
            try data.write(to: URL(fileURLWithPath: path), options: .atomic)
            let altPath = (altDirectory as NSString).appendingPathComponent(Self.fileName)
            try? data.write(to: URL(fileURLWithPath: altPath), options: .atomic)
        } catch {
            throw InstallerError.writeFailed(path)
        }
        return path
    }

    // MARK: - 移除

    public func removeConfig(for app: AppTarget) throws {
        let path = try configPath(for: app)
        guard FileManager.default.fileExists(atPath: path) else { return }
        do {
            try FileManager.default.removeItem(atPath: path)
        } catch {
            throw InstallerError.writeFailed(path)
        }
    }
}
