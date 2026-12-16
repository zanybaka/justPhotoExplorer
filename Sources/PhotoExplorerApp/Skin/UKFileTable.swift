import AppKit

/// Оформление существующей таблицы. Делегат, источник данных и команды остаются у приложения.
@available(macOS 15, *)
@MainActor
public struct UKFileTable {
    private let table: NSTableView

    public init(_ table: NSTableView) {
        self.table = table
    }

    /// В делегате rowViewForRow верните frame.rowView() для выделения в выбранном дизайне.
    public func apply(frame: UKFrame, density: UKFrame.RowDensity,
                      contentHeight: CGFloat, font: NSFont? = nil) {
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = frame.design.nsColor("work") ?? .textBackgroundColor
        table.rowSizeStyle = .custom
        table.rowHeight = frame.rowHeight(density: density, contentHeight: contentHeight, font: font)
    }

    /// Вызовите до добавления кнопок в шапку. Заголовки и сортировка остаются у NSTableView.
    public func applyMac(frame: UKFrame, density: UKFrame.RowDensity, metrics: UKFrame.MacMetrics) {
        table.style = .plain
        table.usesAlternatingRowBackgroundColors = false
        table.backgroundColor = frame.design.nsColor("work") ?? .textBackgroundColor
        table.rowSizeStyle = .custom
        table.intercellSpacing = .zero
        table.rowHeight = density == .regular ? metrics.fileRowHeight : metrics.compactRowHeight
        let header = table.headerView as? MacHeader ?? MacHeader()
        header.design = frame.design
        header.metrics = metrics
        header.setFrameSize(NSSize(width: table.frame.width, height: metrics.tableHeaderHeight))
        if table.headerView !== header { table.headerView = header }
        header.needsDisplay = true
    }

    private final class MacHeader: NSTableHeaderView {
        var design: UKDesign?
        var metrics: UKFrame.MacMetrics?

        override func draw(_ dirtyRect: NSRect) {
            guard let table = tableView, let design, let metrics else { return }
            table.backgroundColor.setFill()
            dirtyRect.fill()
            let sort = table.sortDescriptors.first
            let font = NSFont.systemFont(ofSize: metrics.secondarySize, weight: .semibold)
            for (index, column) in table.tableColumns.enumerated() where !column.isHidden {
                let rect = headerRect(ofColumn: index)
                guard dirtyRect.intersects(rect), !column.title.isEmpty else { continue }
                let active = sort != nil && column.sortDescriptorPrototype?.key == sort?.key
                let color = design.nsColor(active ? "text" : "text-muted") ?? .labelColor
                let text = NSAttributedString(string: column.title, attributes: [
                    .font: font, .foregroundColor: color
                ])
                let size = text.size()
                NSGraphicsContext.saveGraphicsState()
                rect.clip()
                text.draw(at: NSPoint(x: rect.minX, y: floor(rect.midY - size.height / 2)))
                if active, let sort {
                    let symbol = sort.ascending ? "chevron.up" : "chevron.down"
                    let config = NSImage.SymbolConfiguration(pointSize: metrics.fileCaptionSize, weight: .semibold)
                        .applying(.init(paletteColors: [color]))
                    if let image = NSImage(systemSymbolName: symbol, accessibilityDescription: nil)?
                        .withSymbolConfiguration(config) {
                        let origin = NSPoint(x: rect.minX + ceil(size.width) + metrics.compactGap,
                                             y: floor(rect.midY - image.size.height / 2))
                        image.draw(in: NSRect(origin: origin, size: image.size), from: .zero,
                                   operation: .sourceOver, fraction: 1, respectFlipped: true, hints: nil)
                    }
                }
                NSGraphicsContext.restoreGraphicsState()
            }
            UKFrame.drawMacSeparator(in: bounds, design: design, lineWidth: metrics.lineWidth, window: window)
        }
    }

    /// Приложение задаёт ширины колонок и минимум растяжимой колонки.
    /// При расширении окна возвращаем только колонки из hideFirst.
    public func fitColumns(width: CGFloat, flexible: NSTableColumn, hideFirst: [NSTableColumn]) {
        table.columnAutoresizingStyle = .noColumnAutoresizing
        let fixed = table.tableColumns.filter {
            $0 !== flexible && !hideFirst.contains($0) && !$0.isHidden
        }
        let spacing = table.intercellSpacing.width
        var available = width - spacing - fixed.reduce(0) { $0 + $1.width + spacing }
        // Сначала резервируем место для самых важных колонок.
        var fits = true
        for column in hideFirst.reversed() {
            fits = fits && available >= flexible.minWidth + column.width + spacing
            column.isHidden = !fits
            if fits { available -= column.width + spacing }
        }
        flexible.width = max(flexible.minWidth, floor(available))
    }

    /// До изменения и после него idAt возвращает уникальный идентификатор по текущему индексу.
    /// Меняйте порядок данных или плотность в update. Отметки храните отдельно по тем же ID.
    public func reload<ID: Hashable>(idAt: (Int) -> ID, update: () -> Void) {
        let selection = table.selectedRowIndexes
        let selected = Set(selection.map(idAt))
        let visible = table.rows(in: table.visibleRect)
        let active = table.selectedRow
        let anchor = active >= 0 && NSLocationInRange(active, visible)
            ? active : selection.first(where: { NSLocationInRange($0, visible) })
            ?? (visible.length > 0 ? visible.location : nil)
        let current = anchor.map(idAt)

        update()
        table.reloadData()
        var restored = IndexSet()
        var target: Int?
        if !selected.isEmpty || current != nil {
            for index in 0..<table.numberOfRows {
                let id = idAt(index)
                if selected.contains(id) { restored.insert(index) }
                if id == current { target = index }
                if target != nil && restored.count == selected.count { break }
            }
        }
        table.selectRowIndexes(restored, byExtendingSelection: false)
        if let target { table.scrollRowToVisible(target) }
    }
}
