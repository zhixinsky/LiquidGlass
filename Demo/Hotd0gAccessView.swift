import SwiftUI
import UniformTypeIdentifiers

/// hotd0g 访问层的调试页：连接、选载体、定位抖音 / 微信容器。
/// 真机验证时把它放在设置里，检查每一步的日志。
struct Hotd0gAccessView: View {

    private let access = Hotd0gAccess.shared()

    @State private var log = ""
    @State private var showingFolderPicker = false
    @State private var route: HDAccessRoute = .photos
    @State private var target: AppTarget = .douyin

    private var installer: LiquidGlassInstaller {
        LiquidGlassInstaller(access: access)
    }

    var body: some View {
        Form {
            Section("环境") {
                LabeledContent("系统", value: access.platformSummary)
                LabeledContent("载体", value: access.requiresFileProviderCarrier ? "必须提供" : "不需要")
                LabeledContent("状态", value: access.isConnected ? "已连接" : "未连接")
            }

            Section("连接") {
                Button("连接 VoiceShortcuts") {
                    run("连接") { try access.connect() }
                }
            }

            Section("载体") {
                Button(access.hasCarrier ? "更换载体文件夹" : "选择「我的 iPhone」文件夹") {
                    showingFolderPicker = true
                }
                if access.hasCarrier {
                    Button("清除载体", role: .destructive) {
                        access.clearCarrier()
                        append("已清除载体")
                    }
                }
            }

            Section("路线") {
                Picker("路线", selection: $route) {
                    Text("Photos 穿越").tag(HDAccessRoute.photos)
                    Text("LocalStorage fid").tag(HDAccessRoute.localStorage)
                }
                .pickerStyle(.segmented)
            }

            Section("目标 App") {
                Button("定位抖音容器") { findContainer(HDBundleIDDouyin) }
                Button("定位微信容器") { findContainer(HDBundleIDWeChat) }
            }

            Section("配置落地") {
                Picker("目标", selection: $target) {
                    ForEach(AppTarget.allCases, id: \.self) { app in
                        Text(app.displayName).tag(app)
                    }
                }
                .pickerStyle(.segmented)

                Button("写入默认配置") {
                    run("写入配置") {
                        let path = try installer.install(.makeDefault(), for: target)
                        append("写入：\(path)")
                    }
                }
                Button("读取配置") {
                    run("读取配置") {
                        let config = try installer.loadConfig(for: target)
                        append(describe(config))
                    }
                }
                Button("移除配置", role: .destructive) {
                    run("移除配置") {
                        try installer.removeConfig(for: target)
                    }
                }
            }

            Section("日志") {
                ScrollView {
                    Text(log.isEmpty ? "（空）" : log)
                        .font(.system(.footnote, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                .frame(minHeight: 120)
                Button("清空") { log = "" }
            }
        }
        .navigationTitle("hotd0g 访问层")
        .onAppear {
            access.logger = { line in
                DispatchQueue.main.async { append(line) }
            }
        }
        .fileImporter(isPresented: $showingFolderPicker, allowedContentTypes: [.folder]) { result in
            switch result {
            case .success(let url):
                run("载体") {
                    defer { url.stopAccessingSecurityScopedResource() }
                    _ = url.startAccessingSecurityScopedResource()
                    try access.setCarrierFolder(url)
                }
            case .failure(let error):
                append("选择文件夹失败：\(error.localizedDescription)")
            }
        }
    }

    private func findContainer(_ bundleID: String) {
        run("定位 \(bundleID)") {
            let path = try access.container(for: bundleID)
            append("容器：\(path.isEmpty ? "未找到" : path)")
        }
    }

    private func run(_ title: String, _ body: () throws -> Void) {
        do {
            try body()
            append("\(title)：成功")
        } catch {
            append("\(title)：\(error.localizedDescription)")
        }
    }

    private func describe(_ config: GlassConfig) -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        guard let data = try? encoder.encode(config),
              let text = String(data: data, encoding: .utf8) else {
            return "配置无法序列化"
        }
        return text
    }

    private func append(_ line: String) {
        log += line + "\n"
    }
}
