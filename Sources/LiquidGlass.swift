//
//  LiquidGlass.swift
//  LiquidGlass for Douyin & WeChat
//
//  液态玻璃组件库。材质统一由 UIKit 侧提供（iOS 26+ 运行时 UIGlassEffect，
//  否则系统超薄材质），因此不依赖新 SDK 即可编译。
//

import SwiftUI
import UIKit

/// 玻璃材质图层
public struct LiquidGlassMaterial: UIViewRepresentable {
    public init() {}

    public func makeUIView(context: Context) -> UIView {
        LGGlassMaterialView(nil)
    }

    public func updateUIView(_ uiView: UIView, context: Context) {}
}

public struct LiquidGlassModifier: ViewModifier {
    public var cornerRadius: CGFloat = 20

    public init(cornerRadius: CGFloat = 20) {
        self.cornerRadius = cornerRadius
    }

    public func body(content: Content) -> some View {
        content.background {
            LiquidGlassMaterial()
                .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
                .overlay {
                    RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                }
        }
    }
}

public struct LiquidGlassCapsuleModifier: ViewModifier {
    public init() {}

    public func body(content: Content) -> some View {
        content.background {
            LiquidGlassMaterial()
                .clipShape(Capsule())
                .overlay {
                    Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5)
                }
        }
    }
}

public extension View {
    func liquidGlass(cornerRadius: CGFloat = 20) -> some View {
        modifier(LiquidGlassModifier(cornerRadius: cornerRadius))
    }

    func liquidGlassCapsule() -> some View {
        modifier(LiquidGlassCapsuleModifier())
    }
}

public struct GlassButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .liquidGlassCapsule()
            .scaleEffect(configuration.isPressed ? 0.96 : 1.0)
            .animation(.spring(response: 0.3, dampingFraction: 0.7), value: configuration.isPressed)
    }
}

public struct GlassTabBar: View {
    @Binding public var selection: Int
    public let items: [(icon: String, title: String)]

    public init(selection: Binding<Int>, items: [(icon: String, title: String)]) {
        _selection = selection
        self.items = items
    }

    public var body: some View {
        HStack {
            ForEach(items.indices, id: \.self) { index in
                Button {
                    selection = index
                } label: {
                    VStack(spacing: 2) {
                        Image(systemName: items[index].icon).font(.system(size: 20))
                        Text(items[index].title).font(.caption2)
                    }
                    .foregroundStyle(selection == index ? .primary : .secondary)
                    .frame(maxWidth: .infinity)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .liquidGlassCapsule()
        .shadow(color: .black.opacity(0.12), radius: 12, y: 4)
        .padding(.horizontal, 16)
    }
}

public struct GlassNavBar: View {
    public let title: String

    public init(title: String) {
        self.title = title
    }

    public var body: some View {
        HStack {
            Text(title).font(.headline)
            Spacer()
            Image(systemName: "magnifyingglass")
            Image(systemName: "plus.circle")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .liquidGlass(cornerRadius: 18)
        .padding(.horizontal, 12)
    }
}

public struct GlassSearchBar: View {
    @Binding public var text: String

    public init(text: Binding<String>) {
        _text = text
    }

    public var body: some View {
        HStack {
            Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
            TextField("搜索", text: $text)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 10)
        .liquidGlassCapsule()
    }
}

public struct GlassCard<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        content.padding(14).liquidGlass(cornerRadius: 20)
    }
}

public struct GlassSheet<Content: View>: View {
    private let content: Content

    public init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    public var body: some View {
        VStack(spacing: 0) {
            Capsule()
                .fill(Color.secondary.opacity(0.5))
                .frame(width: 36, height: 5)
                .padding(.top, 8)
            content
        }
        .liquidGlass(cornerRadius: 28)
        .padding(.horizontal, 8)
    }
}
