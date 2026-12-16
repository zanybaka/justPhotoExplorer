import SwiftUI

private struct InlineStyle: ViewModifier {
    let kind: UKFrame.MacInlineAction
    @Environment(\.colorScheme) private var scheme

    func body(content: Content) -> some View {
        if let frame = PhotoTheme.frame(for: scheme) {
            content.ukMacButtonStyle(frame.macInlineButton(kind))
        } else {
            content.buttonStyle(.borderless)
        }
    }
}

extension View {
    func photoInline(_ kind: UKFrame.MacInlineAction) -> some View {
        modifier(InlineStyle(kind: kind))
    }
}

struct RoundButtonStyle: ViewModifier {
    let skin: UKFrame?
    var side: CGFloat? = nil

    func body(content: Content) -> some View {
        if let skin {
            content.ukMacButtonStyle(skin.macWindowButton(side: side))
        } else {
            content.buttonStyle(.borderless)
        }
    }
}
