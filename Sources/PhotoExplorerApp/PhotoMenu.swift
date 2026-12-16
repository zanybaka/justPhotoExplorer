import AppKit
import SwiftUI

struct PhotoMenuItem {
    let title: String
    var checked = false
    var action: (() -> Void)?
}

// У SwiftUI Menu на macOS 15 отдельная остановка Tab пропускает пробел.
// Открываем одно системное меню для мыши, клавиатуры и VoiceOver.
struct PhotoMenu<Label: View>: View {
    let items: [PhotoMenuItem]
    let kind: UKFrame.MacInlineAction
    @ViewBuilder let label: () -> Label
    @State private var anchor = NSView()

    var body: some View {
        Button(action: show, label: label)
            .photoInline(kind)
            .background(Anchor(view: anchor).allowsHitTesting(false).accessibilityHidden(true))
            .accessibilityHint("Открыть меню")
    }

    private func show() {
        guard anchor.window != nil else { return }
        let menu = NSMenu()
        menu.autoenablesItems = false
        menu.minimumWidth = anchor.bounds.width
        for item in items {
            if item.title.isEmpty {
                menu.addItem(.separator())
            } else {
                menu.addItem(Command(item))
            }
        }
        let y = anchor.isFlipped ? anchor.bounds.maxY : anchor.bounds.minY
        menu.popUp(positioning: nil, at: NSPoint(x: anchor.bounds.minX, y: y), in: anchor)
    }

    private struct Anchor: NSViewRepresentable {
        let view: NSView
        func makeNSView(context: Context) -> NSView { view }
        func updateNSView(_ view: NSView, context: Context) {}
    }

    private final class Command: NSMenuItem {
        let run: (() -> Void)?

        init(_ item: PhotoMenuItem) {
            run = item.action
            super.init(title: item.title, action: #selector(choose), keyEquivalent: "")
            target = self
            isEnabled = run != nil
            state = item.checked ? .on : .off
        }

        @available(*, unavailable)
        required init(coder: NSCoder) { fatalError() }
        @objc private func choose() { run?() }
    }
}
