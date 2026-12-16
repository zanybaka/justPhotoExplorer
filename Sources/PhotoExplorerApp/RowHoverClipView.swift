import AppKit

final class RowHoverClipView: NSClipView {
    var hoverColor: NSColor?
    var hoverRadius: CGFloat = 0

    private var hoverArea: NSTrackingArea?
    private let highlight = HoverHighlight()
    private var lastBounds: NSRect = .zero

    override init(frame: NSRect) {
        super.init(frame: frame)
        postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(boundsChanged(_:)),
                                               name: NSView.boundsDidChangeNotification, object: self)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        let center = NotificationCenter.default
        center.removeObserver(self, name: NSWindow.didResignKeyNotification, object: nil)
        clearHover()
        if let window {
            center.addObserver(self, selector: #selector(windowResigned(_:)),
                               name: NSWindow.didResignKeyNotification, object: window)
        }
    }

    @objc private func boundsChanged(_ notification: Notification) {
        guard lastBounds != bounds else { return }
        lastBounds = bounds
        clearHover()
    }

    @objc private func windowResigned(_ notification: Notification) {
        clearHover()
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let hoverArea { removeTrackingArea(hoverArea) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.inVisibleRect, .activeInKeyWindow, .mouseEnteredAndExited, .mouseMoved],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        hoverArea = area
    }

    override func mouseEntered(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseMoved(with event: NSEvent) {
        updateHover(with: event)
    }

    override func mouseExited(with event: NSEvent) {
        clearHover()
    }

    func clearHover() {
        highlight.removeFromSuperview()
    }

    func clearHoverIfSelected() {
        if (highlight.superview as? NSTableRowView)?.isSelected == true { clearHover() }
    }

    private func updateHover(with event: NSEvent) {
        guard let table = documentView as? NSTableView, let hoverColor else { return }
        let index = table.row(at: table.convert(event.locationInWindow, from: nil))
        guard index >= 0, let row = table.rowView(atRow: index, makeIfNecessary: false),
              !row.isSelected,
              !row.subviews.contains(where: { ($0 as? UKFrame.WarningSource)?.hasWarning == true }) else {
            clearHover()
            return
        }
        guard highlight.superview !== row else { return }
        highlight.removeFromSuperview()
        highlight.color = hoverColor
        highlight.radius = hoverRadius
        highlight.frame = row.bounds
        highlight.needsDisplay = true
        highlight.autoresizingMask = [.width, .height]
        row.addSubview(highlight, positioned: .below, relativeTo: nil)
    }

    private final class HoverHighlight: NSView {
        var color = NSColor.clear
        var radius: CGFloat = 0

        override func hitTest(_ point: NSPoint) -> NSView? { nil }
        override func isAccessibilityElement() -> Bool { false }

        override func draw(_ dirtyRect: NSRect) {
            color.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }
    }
}
