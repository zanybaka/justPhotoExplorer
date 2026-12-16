import AppKit
import SwiftUI
import PhotoExplorerCore

struct FileTableView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        FileList(model: model, scheme: scheme)
            .padding(.horizontal, UKFrame.MacMetrics().tableInset)
    }
}

final class FilesTableView: NSTableView {
    weak var actions: FileList.Coordinator?

    override func keyDown(with event: NSEvent) {
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        switch (event.keyCode, modifiers) {
        case (36, []), (76, []):
            guard !event.isARepeat, selectedRow >= 0 else { return }
            actions?.openPreview()
        case (49, []):
            guard !event.isARepeat, selectedRow >= 0 else { return }
            actions?.model.toggleSelectedChecked()
        case (53, []): actions?.clearTableSelection()
        case (2, .command): actions?.model.toggleSelectedChecked()
        case (15, .command): actions?.model.refreshCurrentFolder()
        default: super.keyDown(with: event)
        }
    }

    override func menu(for event: NSEvent) -> NSMenu? {
        let index = row(at: convert(event.locationInWindow, from: nil))
        guard index >= 0 else { return nil }
        if !isRowSelected(index) { selectRowIndexes([index], byExtendingSelection: false) }
        return actions?.contextMenu()
    }
}

final class FileMark: NSButton {
    func configureAccessibility(_ title: String) {
        setAccessibilityElement(true)
        setAccessibilityRole(.checkBox)
        setAccessibilityChildren([])
        setAccessibilityLabel(title)
    }

    override func accessibilityPerformPress() -> Bool {
        guard isEnabled else { return false }
        performClick(nil)
        return true
    }

    override func accessibilityValue() -> Any? { state == .mixed ? 2 : state.rawValue }
}

final class FileScroll: NSScrollView {
    weak var markAll: NSButton?
    private var fittedWidth: CGFloat = -1

    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren() ?? []
        guard let markAll else { return children }
        return [markAll] + children
    }

    override func layout() {
        super.layout()
        guard let table = documentView as? NSTableView, let header = table.headerView,
              let markAll, contentSize.width != fittedWidth else { return }
        fittedWidth = contentSize.width
        let columns = table.tableColumns
        let hidden = columns[5].isHidden
        UKFileTable(table).fitColumns(width: fittedWidth, flexible: columns[1],
                                      hideFirst: [columns[4], columns[6], columns[5], columns[3]])
        if hidden != columns[5].isHidden {
            table.enumerateAvailableRowViews { row, _ in
                (row.view(atColumn: 1) as? UKFileCell)?.showsInlineWarning = columns[5].isHidden
            }
        }
        let rect = header.headerRect(ofColumn: 0)
        markAll.setFrameOrigin(NSPoint(x: floor(rect.midX - markAll.frame.width / 2),
                                       y: floor(rect.midY - markAll.frame.height / 2)))
    }
}

struct FileList: NSViewRepresentable {
    @ObservedObject var model: AppModel
    let scheme: ColorScheme

    func makeCoordinator() -> Coordinator { Coordinator(model: model) }

    func makeNSView(context: Context) -> FileScroll {
        let owner = context.coordinator
        let metrics = owner.metrics
        let table = FilesTableView()
        table.actions = owner
        table.allowsMultipleSelection = true
        table.allowsEmptySelection = true
        table.allowsColumnReordering = false
        table.allowsColumnResizing = false
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.setAccessibilityLabel("Файлы")
        table.setDraggingSourceOperationMask(.copy, forLocal: false)
        table.target = owner
        table.doubleAction = #selector(Coordinator.openPreview)
        let columns: [(CatalogSortField?, CGFloat)] = [
            (nil, metrics.markWidth), (.name, metrics.minimumNameWidth), (.type, metrics.typeWidth),
            (.modified, metrics.modifiedWidth), (.size, metrics.sizeWidth),
            (.quality, metrics.qualityWidth), (.copyResult, metrics.copyWidth)
        ]
        for (field, width) in columns {
            let column = NSTableColumn(identifier: .init(field?.rawValue ?? "check"))
            column.title = field == .modified ? "Изменён" : field?.title ?? ""
            column.minWidth = width
            column.width = width
            if let field {
                column.sortDescriptorPrototype = NSSortDescriptor(key: field.rawValue,
                                                                  ascending: field == .name || field == .type)
            }
            table.addTableColumn(column)
        }
        owner.table = table
        owner.applyStyle(scheme)
        let mark = owner.markAll
        mark.target = owner
        mark.action = #selector(Coordinator.toggleAll)
        mark.allowsMixedState = true
        mark.controlSize = .large
        mark.configureAccessibility("Отметить все видимые файлы")
        mark.toolTip = mark.accessibilityLabel()
        mark.sizeToFit()
        table.headerView?.addSubview(mark)
        table.dataSource = owner
        table.delegate = owner
        let scroll = FileScroll()
        scroll.markAll = mark
        mark.setAccessibilityParent(scroll)
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        scroll.borderType = .noBorder
        let clip = RowHoverClipView()
        clip.drawsBackground = false
        clip.hoverRadius = metrics.fileRowRadius
        clip.hoverColor = PhotoTheme.frame(for: scheme)?.design.nsColor("hover")
        scroll.contentView = clip
        scroll.documentView = table
        return scroll
    }

    func updateNSView(_ scrollView: FileScroll, context: Context) {
        context.coordinator.model = model
        context.coordinator.update(scheme)
    }

    static func dismantleNSView(_ view: FileScroll, coordinator: Coordinator) {
        coordinator.thumbnails.reset()
    }

    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate {
        var model: AppModel
        weak var table: FilesTableView?
        let metrics = UKFrame.MacMetrics()
        let markAll = FileMark(checkboxWithTitle: "", target: nil, action: nil)
        let thumbnails = FileThumbnails()
        private let modified = FileTableFormat.date("d MMM yyyy")
        private let copied = FileTableFormat.date("d MMM")
        private var frame: UKFrame?
        private var scheme: ColorScheme?
        private var density = UKFrame.RowDensity.regular
        private var rows: [FileEntry] = []
        private var captions = FileCaptions()
        private var indexes: [PathComponents: Int] = [:]
        private var isUpdating = false

        // Обновления скорости копирования не должны снова сортировать всю папку.
        private struct Source: Equatable {
            let folder: PathComponents
            let entries: [FileEntry]
            let filter: TypeFilter
            let sort: CatalogSort
            let showTrash: Bool
            let hideShots: Bool
            let live: Bool
            let device: String?
            let destination: DestinationLocation?
            let statuses: [String: CopyVerification]
        }
        private var source: Source?
        private var marks = SelectionModel()

        init(model: AppModel) { self.model = model }

        func applyStyle(_ scheme: ColorScheme) {
            guard let table else { return }
            self.scheme = scheme
            frame = PhotoTheme.frame(for: scheme)
            density = model.settings.compactRows ? .compact : .regular
            (table.enclosingScrollView?.contentView as? RowHoverClipView)?.hoverColor = frame?.design.nsColor("hover")
            if let frame {
                UKFileTable(table).applyMac(frame: frame, density: density, metrics: metrics)
            } else {
                table.style = .plain
                table.intercellSpacing = .zero
                table.rowHeight = density == .regular ? metrics.fileRowHeight : metrics.compactRowHeight
            }
        }

        func update(_ scheme: ColorScheme) {
            guard let table, !isUpdating else { return }
            isUpdating = true
            defer { isUpdating = false }
            let next = Source(folder: model.currentFolder, entries: model.currentEntries,
                              filter: model.filter, sort: model.sort,
                              showTrash: model.settings.showRecentlyDeleted, hideShots: model.settings.hideScreenshots,
                              live: model.includesLiveVideo,
                              device: model.device?.deviceKey, destination: model.destination, statuses: model.copyStatuses)
            let changed = next != source
            let changedLocation = next.folder != source?.folder || next.device != source?.device
            if next.device != source?.device || next.destination != source?.destination { thumbnails.reset() }
            let restyle = self.scheme != scheme || model.settings.compactRows != (density == .compact)
            let selection = model.operationSelection
            let marksChanged = marks.folderRules != selection.folderRules || marks.exceptions != selection.exceptions
                || marks.explicitTrash != selection.explicitTrash
            marks = selection
            if changed || restyle {
                (table.enclosingScrollView?.contentView as? RowHoverClipView)?.clearHover()
                let replaceRows = { [self] in
                    if changed {
                        rows = model.visibleEntries
                        indexes = Dictionary(uniqueKeysWithValues: rows.indices.map { (rows[$0].path, $0) })
                        captions = FileCaptions(rows: rows)
                        source = next
                    }
                    if restyle { applyStyle(scheme) }
                }
                if changedLocation {
                    table.deselectAll(nil)
                    replaceRows()
                    table.reloadData()
                    if !rows.isEmpty { table.scrollRowToVisible(0) }
                } else {
                    UKFileTable(table).reload(idAt: { rows[$0].path }, update: replaceRows)
                }
            } else if marksChanged {
                table.enumerateAvailableRowViews { [self] view, index in
                    guard rows.indices.contains(index) else { return }
                    let entry = rows[index]
                    (view.view(atColumn: 0) as? NSButton)?.state = model.isChecked(entry) ? .on : .off
                    if entry.relations.livePhotoGroupID != nil, let cell = view.view(atColumn: 1) as? UKFileCell {
                        configureName(cell, entry: entry)
                    }
                }
            }
            if changed || marksChanged { updateHeader() }
            let sort = model.sort
            let descriptor = table.sortDescriptors.first
            if descriptor?.key != sort.field.rawValue || descriptor?.ascending != (sort.direction == .ascending) {
                table.sortDescriptors = [NSSortDescriptor(key: sort.field.rawValue, ascending: sort.direction == .ascending)]
                table.headerView?.needsDisplay = true
            }
            synchronizeSelection(table)
        }

        private func synchronizeSelection(_ table: NSTableView) {
            var selected = IndexSet()
            for key in model.tableSelection {
                if let index = indexes[PathComponents(storageKey: key)] { selected.insert(index) }
            }
            if selected != table.selectedRowIndexes {
                table.selectRowIndexes(selected, byExtendingSelection: false)
                (table.enclosingScrollView?.contentView as? RowHoverClipView)?.clearHoverIfSelected()
            }
        }

        private func updateHeader() {
            var checked = false
            var unchecked = false
            for entry in rows where entry.trash != .recent {
                if model.isChecked(entry) { checked = true } else { unchecked = true }
                if checked && unchecked { break }
            }
            markAll.isEnabled = checked || unchecked
            markAll.state = checked && unchecked ? .mixed : checked ? .on : .off
        }

        func numberOfRows(in tableView: NSTableView) -> Int { rows.count }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            frame?.macRowView(metrics: metrics)
        }

        func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
            guard density == .compact, rows.indices.contains(row) else { return tableView.rowHeight }
            return caption(rows[row]).isEmpty ? metrics.compactRowHeight : metrics.compactGroupHeight
        }

        private func caption(_ entry: FileEntry) -> String {
            captions.text(for: entry, filter: model.filter) { path in
                guard let index = indexes[path] else { return false }
                return model.isChecked(rows[index])
            }
        }

        func tableView(_ tableView: NSTableView, typeSelectStringFor tableColumn: NSTableColumn?, row: Int) -> String? {
            rows.indices.contains(row) ? rows[row].name : nil
        }

        func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
            guard let column, rows.indices.contains(row) else { return nil }
            let entry = rows[row]
            let id = column.identifier
            let reused = tableView.makeView(withIdentifier: id, owner: self)
            guard let field = CatalogSortField(rawValue: id.rawValue) else {
                let button = reused as? FileMark ?? FileMark(checkboxWithTitle: "", target: self, action: #selector(toggle(_:)))
                button.identifier = id
                button.imagePosition = .imageOnly
                button.controlSize = .large
                button.state = model.isChecked(entry) ? .on : .off
                button.configureAccessibility("Отметить " + entry.name)
                button.toolTip = entry.trash == .recent ? "Недавно удалено. Отметьте отдельно." : nil
                return button
            }
            if let frame {
                switch field {
                case .name:
                    let cell = reused as? UKFileCell ?? UKFileCell()
                    cell.identifier = id
                    configureName(cell, entry: entry)
                    return cell
                case .quality, .copyResult:
                    let cell = reused as? UKFileCell.StatusCell ?? UKFileCell.StatusCell()
                    cell.identifier = id
                    cell.show(field == .quality ? .quality(quality(entry)) : .operation(operation(entry)),
                              frame: frame, metrics: metrics)
                    return cell
                default: break
                }
            }
            let cell = reused as? NSTableCellView ?? NSTableCellView()
            cell.identifier = id
            let label = cell.textField ?? NSTextField(labelWithString: "")
            if cell.textField == nil {
                label.translatesAutoresizingMaskIntoConstraints = false
                label.lineBreakMode = .byTruncatingMiddle
                label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
                cell.addSubview(label)
                cell.textField = label
                NSLayoutConstraint.activate([
                    label.leadingAnchor.constraint(equalTo: cell.leadingAnchor),
                    label.trailingAnchor.constraint(equalTo: cell.trailingAnchor),
                    label.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
                ])
            }
            label.font = field == .type ? .systemFont(ofSize: metrics.secondarySize, weight: .medium)
                                        : .preferredFont(forTextStyle: .body)
            label.textColor = frame?.design.nsColor(field == .type ? "text-muted" : "text") ?? .labelColor
            switch field {
            case .name: label.stringValue = [entry.name, caption(entry)].joined(separator: " ")
            case .type: label.stringValue = entry.displayType
            case .modified: label.stringValue = entry.modified.map(modified.string(from:)) ?? ""
            case .size: label.stringValue = entry.size.map(FileTableFormat.size) ?? ""
            case .quality: label.stringValue = entry.quality.title
            case .copyResult: label.stringValue = model.copyStatusTitle(entry)
            }
            label.toolTip = label.stringValue
            return cell
        }

        private func quality(_ entry: FileEntry) -> UKFileCell.Quality {
            entry.quality == .reduced ? .warning(entry.quality.title) : .normal(entry.quality.title)
        }

        private func operation(_ entry: FileEntry, full: Bool = false) -> UKFileCell.Operation {
            guard model.destination != nil, let status = model.copyStatuses[entry.id] else { return .pending("") }
            switch status {
            case .matches(let record):
                guard record.sourceVersion == entry.version, record.deviceKey == model.device?.deviceKey,
                      record.destinationID == model.destination?.destinationID else { return .pending("") }
                return .success(full ? model.copyStatusTitle(entry) : copied.string(from: record.verifiedAt))
            case .missing: return .pending(full || model.unavailableDestination ? model.copyStatusTitle(entry) : "—")
            default: return .pending(model.copyStatusTitle(entry))
            }
        }

        private func configureName(_ cell: UKFileCell, entry: FileEntry) {
            guard let frame else { return }
            thumbnails.cancel(cell)
            let symbol = entry.screenshot == .yes ? "doc.richtext.fill"
                : entry.category == .video ? "film" : entry.category == .photo ? "photo" : "doc"
            let icon = density == .compact ? nil : NSImage(systemSymbolName: symbol, accessibilityDescription: nil)
            let delivery = cell.show(name: entry.name, caption: caption(entry), preview: icon,
                                     quality: quality(entry), operation: operation(entry, full: true),
                                     frame: frame, density: density, metrics: metrics)
            cell.showsInlineWarning = table?.tableColumns[5].isHidden == true
            guard density == .regular, entry.category == .photo,
                  let copy = VerifiedLocalCopy(entry: entry, deviceKey: model.device?.deviceKey,
                                               destination: model.destination, status: model.previewStatus(for: entry)) else { return }
            let scale = table?.window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 1
            thumbnails.load(copy, cell: cell, delivery: delivery, pixelSize: Int(ceil(metrics.previewWidth * scale)))
        }

        func tableView(_ tableView: NSTableView, didRemove rowView: NSTableRowView, forRow row: Int) {
            if let cell = rowView.view(atColumn: 1) as? UKFileCell { thumbnails.cancel(cell) }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard let table else { return }
            (table.enclosingScrollView?.contentView as? RowHoverClipView)?.clearHoverIfSelected()
            guard !isUpdating else { return }
            let keys = Set(table.selectedRowIndexes.compactMap { rows.indices.contains($0) ? rows[$0].id : nil })
            if keys != model.tableSelection { model.updateTableSelection(keys) }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !isUpdating, let key = tableView.sortDescriptors.first?.key,
                  let field = CatalogSortField(rawValue: key) else { return }
            model.setSort(field)
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> NSPasteboardWriting? {
            guard rows.indices.contains(row) else { return nil }
            return model.finderProviderForRow(rows[row])
        }

        @objc func toggleAll() { model.toggleHeaderCheckbox() }
        @objc func openPreview() { model.previewSelection() }
        @objc func clearTableSelection() { model.clearTableSelection() }

        @objc private func toggle(_ sender: NSButton) {
            guard let row = table?.row(for: sender), rows.indices.contains(row) else { return }
            model.toggleChecked(rows[row])
        }

        func contextMenu() -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            menu.addItem(withTitle: "Скопировать отмеченные", action: #selector(copyChecked), keyEquivalent: "")
                .isEnabled = model.copyButtonEnabled && !model.isPromptingForDestination
            menu.addItem(withTitle: "Снять отметки с выделенных", action: #selector(uncheckSelected), keyEquivalent: "")
            menu.addItem(.separator())
            menu.addItem(withTitle: "Снять выделение строк", action: #selector(clearTableSelection), keyEquivalent: "")
            for item in menu.items { item.target = self }
            return menu
        }

        @objc private func copyChecked() {
            guard model.copyButtonEnabled, !model.isPromptingForDestination else { return }
            model.startCopy()
        }

        @objc private func uncheckSelected() {
            guard let table else { return }
            var selection = model.operationSelection
            for row in table.selectedRowIndexes where rows.indices.contains(row) {
                selection.setChecked(rows[row], false)
            }
            model.operationSelection = selection
            model.rebuildPreview()
        }
    }
}
