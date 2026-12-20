import SwiftUI
import UniformTypeIdentifiers

/// IPA 管理界面：列出抖音 / 微信，给每个 App 一个液态玻璃开关。
/// 开关通过 hotd0g 写进目标 App 容器的 config.json；
/// 界面变化由已注入的 LiquidGlassInjection.dylib 读取配置后生效。
struct GlassManagerView: View {

    private let access = Hotd0gAccess.shared()
    private let installer = LiquidGlassInstaller()

    @State private var enabled: [AppTarget: Bool] = [:]
    @State private var status = "未连接"
    @State private var message = ""
    @State private var showingFolderPicker = false

    var body: some View {
        List {
            Section("环境") {
                LabeledContent("系统", value: access.platformSummary)
                LabeledContent("hotd0g", value: status)
                LabeledContent("载体", value: access.hasCarrier ? "已自动获取" : "未获取")

                Button("连接并授权") { connect() }
                if !access.hasCarrier {
                    Button("手动指定载体（自动失败时）") {
                        showingFolderPicker = true
                    }
                }
            }

            Section("玻璃效果") {
                NavigationLink {
                    WeChatGlassView()
                } label: {
                    LabeledContent("微信", value: "实验缓存开关")
                }
                Toggle("抖音", isOn: binding(for: .douyin))
            }

            Section("说明") {
                Text("开关会写入对应 App 容器的 Library/Application Support/LiquidGlass/config.json。")
                Text("界面变化需要 LiquidGlassInjection.dylib 已注入该 App；LiveContainer 里先在 Tweaks 中启用它。")
                if !message.isEmpty {
                    Text(message).font(.footnote).foregroundStyle(.secondary)
                }
            }

            Section {
                NavigationLink("hotd0g 访问层调试") { Hotd0gAccessView() }
            }
        }
        .navigationTitle("Liquid Glass")
        .onAppear { reloadToggles() }
        .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                defer { url.stopAccessingSecurityScopedResource() }
                _ = url.startAccessingSecurityScopedResource()
                do {
                    try access.setCarrierFolder(url)
                    status = "载体已保存"
                } catch {
                    status = "载体失败：\(error.localizedDescription)"
                }
            case .failure(let error):
                status = "选择失败：\(error.localizedDescription)"
            }
        }
    }

    private func binding(for app: AppTarget) -> Binding<Bool> {
        Binding(
            get: { enabled[app] ?? false },
            set: { newValue in
                enabled[app] = newValue
                apply(app, newValue)
            }
        )
    }

    private func connect() {
        do {
            try access.connect()
        } catch {
            status = "连接失败：\(error.localizedDescription)"
            return
        }
        do {
            try access.prepareCarrier()
            status = "已连接 · 载体已自动获取"
        } catch {
            status = "已连接 · 载体自动获取失败，可手动指定"
        }
        reloadToggles()
    }

    private func reloadToggles() {
        for app in AppTarget.allCases {
            if let config = try? installer.loadConfig(for: app) {
                enabled[app] = config[app].enabled
            }
        }
    }

    private func apply(_ app: AppTarget, _ isOn: Bool) {
        var config = (try? installer.loadConfig(for: app)) ?? .makeDefault()
        var settings = config[app]
        settings.enabled = isOn
        config[app] = settings
        do {
            let path = try installer.install(config, for: app)
            // LiveContainer 里注入进程读的是它自己的容器，同步写一份
            _ = try? installer.installShared(config)
            message = "\(app.displayName)：\(isOn ? "已开启" : "已关闭")\n\(path)"
        } catch {
            message = "\(app.displayName)：写入失败 \(error.localizedDescription)"
            enabled[app] = !isOn
        }
    }
}
