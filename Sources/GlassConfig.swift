//
//  GlassConfig.swift
//  LiquidGlass for Douyin & WeChat
//
//  注入侧与宿主共用的配置模型：宿主用 hotd0g 写进目标 App 容器，
//  注入进抖音 / 微信的运行时读同一个文件来决定哪些页面启用液态玻璃。
//

import Foundation

/// 目标 App
public enum AppTarget: String, CaseIterable, Codable, Sendable {
    case douyin = "com.ss.iphone.ugc.Aweme"
    case wechat = "com.tencent.xin"

    public var displayName: String {
        switch self {
        case .douyin: return "抖音"
        case .wechat: return "微信"
        }
    }
}

/// 可由配置单独开关的页面
public enum GlassPage: String, CaseIterable, Codable, Sendable {
    case wechatChatList = "wechat.chatList"
    case wechatChatDetail = "wechat.chatDetail"
    case wechatMoments = "wechat.moments"
    case wechatDiscover = "wechat.discover"
    case douyinFeed = "douyin.feed"
    case douyinComments = "douyin.comments"
    case douyinProfile = "douyin.profile"
    case douyinMessages = "douyin.messages"

    public var app: AppTarget {
        rawValue.hasPrefix("wechat.") ? .wechat : .douyin
    }

    public static func pages(for app: AppTarget) -> [GlassPage] {
        allCases.filter { $0.app == app }
    }
}

/// 单个 App 的开关集合
public struct AppGlassSettings: Codable, Equatable, Sendable {
    public var enabled: Bool
    /// 页面 id → 是否启用；缺省视为启用
    public var pages: [String: Bool]

    public init(enabled: Bool = true, pages: [String: Bool] = [:]) {
        self.enabled = enabled
        self.pages = pages
    }

    public func isEnabled(_ page: GlassPage) -> Bool {
        enabled && (pages[page.rawValue] ?? true)
    }
}

/// 写入容器 config.json 的完整配置
public struct GlassConfig: Codable, Equatable, Sendable {
    public var version: Int
    /// 按 bundle ID 存，注入侧只取自己那一份
    public var apps: [String: AppGlassSettings]

    public init(version: Int = 1, apps: [String: AppGlassSettings] = [:]) {
        self.version = version
        self.apps = apps
    }

    public subscript(app: AppTarget) -> AppGlassSettings {
        get { apps[app.rawValue] ?? AppGlassSettings() }
        set { apps[app.rawValue] = newValue }
    }

    public static func makeDefault() -> GlassConfig {
        var config = GlassConfig()
        for app in AppTarget.allCases {
            var pages: [String: Bool] = [:]
            for page in GlassPage.pages(for: app) {
                pages[page.rawValue] = true
            }
            config[app] = AppGlassSettings(enabled: true, pages: pages)
        }
        return config
    }
}
