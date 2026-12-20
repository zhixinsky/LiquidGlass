//
//  GlassGate.swift
//  LiquidGlass for Douyin & WeChat
//
//  把配置开关接到 UI：页面开关打开时才套液态玻璃，关闭时保持原样。
//

import SwiftUI

public extension View {
    /// 注入侧按 config.json 的页面开关决定是否套液态玻璃
    @ViewBuilder
    func liquidGlassGate(_ page: GlassPage, cornerRadius: CGFloat = 20) -> some View {
        if GlassRuntime.shared.isEnabled(page) {
            liquidGlass(cornerRadius: cornerRadius)
        } else {
            self
        }
    }
}
