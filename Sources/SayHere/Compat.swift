import SwiftUI

// 最低支持 macOS 14（Sonoma）：macOS 15 才有的接口统一包在这里，14 上退回到不带这项效果

extension View {
    /// 鼠标悬停时的指针样式（.pointerStyle 是 macOS 15 的）；macOS 14 上保持默认箭头
    @ViewBuilder
    func pointerStyleIfAvailable(_ style: CompatPointer) -> some View {
        if #available(macOS 15, *) {
            switch style {
            case .text: self.pointerStyle(.horizontalText)
            case .arrow: self.pointerStyle(.default)
            case .link: self.pointerStyle(.link)
            }
        } else {
            self
        }
    }
}

enum CompatPointer { case text, arrow, link }
