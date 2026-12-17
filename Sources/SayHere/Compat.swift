import SwiftUI

// Minimum is macOS 14 (Sonoma): APIs only in macOS 15 are wrapped here; on 14 it falls back to going without that effect

extension View {
    /// Pointer style on hover (.pointerStyle is macOS 15); on macOS 14 keep the default arrow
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
