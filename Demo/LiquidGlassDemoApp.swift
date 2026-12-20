import SwiftUI

@main
struct LiquidGlassDemoApp: App {
    var body: some Scene {
        WindowGroup { ContentView() }
    }
}

struct ContentView: View {
    @State private var app = 0

    var body: some View {
        VStack {
            Picker("App", selection: $app) {
                Text("微信").tag(0)
                Text("抖音").tag(1)
            }
            .pickerStyle(.segmented)
            .padding()

            if app == 0 {
                WeChatDemoView()
            } else {
                DouyinDemoView()
            }
        }
    }
}

struct Chat: Identifiable {
    let id = UUID()
    let name: String
    let preview: String
    let time: String
    let unread: Int
}

struct WeChatDemoView: View {
    @State private var tab = 0
    @State private var search = ""
    @State private var selectedChat: Chat?

    private let chats = [
        Chat(name: "小明", preview: "液态玻璃效果很通透", time: "20:15", unread: 2),
        Chat(name: "工作群", preview: "明天下午三点开会", time: "19:40", unread: 5),
        Chat(name: "妈妈", preview: "记得吃饭", time: "18:02", unread: 0),
    ]

    var body: some View {
        ZStack(alignment: .bottom) {
            VStack(spacing: 12) {
                GlassNavBar(title: "微信")
                GlassSearchBar(text: $search)
                    .padding(.horizontal, 12)
                List(chats) { chat in
                    Button {
                        selectedChat = chat
                    } label: {
                        HStack {
                            Circle()
                                .fill(Color.green.opacity(0.7))
                                .frame(width: 44, height: 44)
                                .overlay {
                                    Text(String(chat.name.prefix(1)))
                                        .foregroundStyle(.white)
                                }
                            VStack(alignment: .leading) {
                                Text(chat.name).font(.headline)
                                Text(chat.preview)
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer()
                            Text(chat.time)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .listStyle(.plain)
                Spacer()
            }

            if let chat = selectedChat {
                ChatDetailView(chat: chat, onClose: { selectedChat = nil })
            }

            GlassTabBar(selection: $tab, items: [
                ("message", "微信"),
                ("person.2", "通讯录"),
                ("safari", "发现"),
                ("person", "我"),
            ])
            .padding(.bottom, 8)
        }
    }
}

struct ChatDetailView: View {
    let chat: Chat
    let onClose: () -> Void

    @State private var input = ""

    var body: some View {
        VStack {
            HStack {
                Button("返回", action: onClose)
                Spacer()
                Text(chat.name).font(.headline)
                Spacer()
                Button(action: {}) {
                    Image(systemName: "ellipsis")
                }
            }
            .padding()
            .liquidGlass(cornerRadius: 18)
            .padding(.horizontal, 12)

            ScrollView {
                VStack(alignment: .leading, spacing: 12) {
                    Text(chat.preview)
                        .padding(12)
                        .background(Color.green.opacity(0.85), in: RoundedRectangle(cornerRadius: 16))
                    Text("收到，液态玻璃的聊天页就是这样")
                        .padding(12)
                        .background(Color.white.opacity(0.9), in: RoundedRectangle(cornerRadius: 16))
                        .liquidGlass(cornerRadius: 16)
                }
                .padding()
            }

            HStack {
                Button(action: {}) {
                    Image(systemName: "mic.fill")
                }
                .buttonStyle(GlassButtonStyle())
                TextField("输入消息", text: $input)
                    .padding(10)
                    .liquidGlassCapsule()
                Button("发送") {}
                    .buttonStyle(GlassButtonStyle())
            }
            .padding()
        }
    }
}

struct DouyinDemoView: View {
    @State private var tab = 0
    @State private var showComments = false
    @State private var liked = false

    var body: some View {
        ZStack(alignment: .bottom) {
            LinearGradient(
                colors: [.purple.opacity(0.7), .blue.opacity(0.5), .black],
                startPoint: .top,
                endPoint: .bottom
            )
            .ignoresSafeArea()

            VStack {
                Spacer()
                HStack {
                    Spacer()
                    VStack(spacing: 16) {
                        Button(action: { liked.toggle() }) {
                            Image(systemName: liked ? "heart.fill" : "heart")
                                .font(.title2)
                                .foregroundStyle(liked ? .red : .white)
                        }
                        .buttonStyle(GlassButtonStyle())

                        Button(action: { showComments = true }) {
                            Image(systemName: "message")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(GlassButtonStyle())

                        Button(action: {}) {
                            Image(systemName: "square.and.arrow.up")
                                .font(.title2)
                                .foregroundStyle(.white)
                        }
                        .buttonStyle(GlassButtonStyle())
                    }
                    .padding(.trailing, 12)
                }

                Text("抖音推荐视频 · 全屏沉浸式，右侧是悬浮玻璃按钮")
                    .foregroundStyle(.white)
                    .padding()

                if showComments {
                    GlassSheet {
                        VStack(alignment: .leading, spacing: 12) {
                            Text("评论区 · 玻璃抽屉").font(.headline)
                            Text("这个液态玻璃效果很高级")
                                .padding(10)
                                .liquidGlass(cornerRadius: 14)
                            Text("视频切换时 UI 会连续过渡")
                                .padding(10)
                                .liquidGlass(cornerRadius: 14)
                            Button("关闭") { showComments = false }
                                .buttonStyle(GlassButtonStyle())
                        }
                        .padding(16)
                    }
                    .transition(.move(edge: .bottom))
                }

                GlassTabBar(selection: $tab, items: [
                    ("house", "首页"),
                    ("person.2", "朋友"),
                    ("plus", "发布"),
                    ("bell", "消息"),
                    ("person", "我"),
                ])
                .padding(.bottom, 8)
            }
            .animation(.spring(), value: showComments)
        }
    }
}
