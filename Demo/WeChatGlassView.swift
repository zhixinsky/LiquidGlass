import SwiftUI

/// 微信液态玻璃：数据层开关。
/// 写的是微信 mmexpt 实验缓存（key `clicfg_ios26_redesign_enabled`），
/// 不注入 dylib、不改二进制；微信需完全退出后冷启动才生效。
struct WeChatGlassView: View {

    @State private var directories: [String] = []
    @State private var selected: String?
    @State private var isOn = false
    @State private var loaded = false
    @State private var status = "尚未定位实验目录"
    @State private var log = ""
    @State private var busy = false

    private static let recordPrefix = "lgglass.wechat.record."

    var body: some View {
        List {
            Section("实验缓存") {
                Button(busy ? "处理中…" : "定位微信实验目录") { locate() }
                    .disabled(busy)
                if let selected {
                    Text(selected)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            Section("液态玻璃") {
                Toggle("微信液态玻璃", isOn: Binding(get: { isOn }, set: { setSwitch($0) }))
                    .disabled(selected == nil || busy)
                Text(status).font(.footnote).foregroundStyle(.secondary)
            }

            Section("说明") {
                Text("写入微信的 mmexpt 实验缓存：exptappkey.cache + exptappitem.cache。")
                Text("需在 LiveContainer 里运行；微信必须完全退出，改完冷启动才生效。")
                Text("关闭会用第一次修改前记录的原始状态还原。")
            }

            if !log.isEmpty {
                Section("日志") {
                    Text(log).font(.caption.monospaced())
                }
            }
        }
        .navigationTitle("微信液态玻璃")
        .onAppear { if selected == nil { locate() } }
    }

    // MARK: - 动作

    private func locate() {
        busy = true
        status = "正在定位…"
        Task.detached {
            var diagnostic: NSString?
            let found = WCExptDirectories(&diagnostic)
            let text = diagnostic as String? ?? ""
            await MainActor.run {
                directories = found
                selected = found.first
                log = text
                busy = false
                if found.isEmpty {
                    status = "没有找到 mmexpt 目录（微信未安装、未登录或运行环境不对）"
                } else {
                    refreshState()
                }
            }
        }
    }

    private func refreshState() {
        guard let directory = selected else { return }
        Task.detached {
            let state = WCExptInsert.state(forKey: WCExptKeyLiquidGlass, inDirectory: directory)
            let exists = state.exists
            let value = state.value
            let text = state.log
            await MainActor.run {
                loaded = true
                isOn = exists && (Int(value ?? "0") ?? 0) != 0
                status = exists
                    ? "当前值 \(value ?? "?")（\(isOn ? "已开启" : "已关闭")）"
                    : "本地缓存里没有这个 key（当前为关）"
                if !text.isEmpty { log = text }
            }
        }
    }

    private func setSwitch(_ on: Bool) {
        guard let directory = selected else { return }
        busy = true
        isOn = on
        let key = WCExptKeyLiquidGlass
        let defaults = UserDefaults.standard
        let recordKey = Self.recordPrefix + directory + "." + key

        Task.detached {
            var resultLog = ""
            var ok = false
            if on {
                if defaults.data(forKey: recordKey) == nil {
                    let state = WCExptInsert.state(forKey: key, inDirectory: directory)
                    let record = ToggleRecord(existed: state.exists,
                                              exptId: state.exptId ?? WCExptInsert.defaultExptId(),
                                              itemBase64: state.itemBytes?.base64EncodedString())
                    if let data = try? JSONEncoder().encode(record) {
                        defaults.set(data, forKey: recordKey)
                    }
                }
                let result = WCExptInsert.writeKey(key, value: "1", inDirectory: directory)
                ok = result.ok
                resultLog = result.log
            } else if let data = defaults.data(forKey: recordKey),
                      let record = try? JSONDecoder().decode(ToggleRecord.self, from: data) {
                let itemBytes = record.itemBase64.flatMap { Data(base64Encoded: $0) }
                let result = WCExptInsert.restoreKey(key,
                                                     exptId: record.exptId,
                                                     itemBytes: itemBytes,
                                                     inDirectory: directory)
                ok = result.ok
                resultLog = result.log
                if ok { defaults.removeObject(forKey: recordKey) }
            } else {
                let result = WCExptInsert.writeKey(key, value: "0", inDirectory: directory)
                ok = result.ok
                resultLog = result.log
            }

            await MainActor.run {
                busy = false
                if !resultLog.isEmpty { log = resultLog }
                if !ok {
                    isOn = !on
                    status = on ? "开启失败（看日志）" : "关闭失败（看日志）"
                } else {
                    status = on ? "已写入，冷启动微信生效" : "已还原"
                }
            }
        }
    }

    private struct ToggleRecord: Codable {
        var existed: Bool
        var exptId: String
        var itemBase64: String?
    }
}
