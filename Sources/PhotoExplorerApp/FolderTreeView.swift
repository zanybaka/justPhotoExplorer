import SwiftUI
import AppKit
import PhotoExplorerCore

final class FolderNode: NSObject {
    let path: PathComponents
    let title: String
    var children: [FolderNode]

    init(path: PathComponents, title: String, children: [FolderNode] = []) {
        self.path = path
        self.title = title
        self.children = children
    }
}

struct FolderTreeView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let metrics = UKFrame.MacMetrics()
        VStack(alignment: .leading, spacing: 0) {
            Text("Папки")
                .font(.system(size: metrics.secondarySize, weight: .semibold))
                .foregroundStyle(PhotoTheme.frame(for: scheme)?.design.color("text-muted") ?? .secondary)
                .padding(.horizontal, metrics.inset)
                .padding(.top, metrics.deviceGap)
                .padding(.bottom, metrics.gap)
            FolderTree(model: model, scheme: scheme)
                .padding(.horizontal, metrics.sidebarInset)
        }
    }
}

private final class FolderOutline: NSOutlineView {
    let metrics = UKFrame.MacMetrics()
    var toggle: ((Int) -> Void)?
    var maximumDepth = 0
    private var availableWidth: CGFloat { outlineTableColumn?.width ?? bounds.width }

    // Стрелка и флажок сдвигаются вместе. В глубоком дереве оставляем место для значков и подписи.
    private func markerOrigin(for row: Int) -> CGFloat {
        let reserved = 3 * metrics.folderIconSize + 3 * metrics.gap + metrics.compactGap + metrics.actionSize
        let step = min(indentationPerLevel, max(0, availableWidth - reserved) / CGFloat(max(1, maximumDepth)))
        return metrics.gap + (CGFloat(level(forRow: row)) * step).rounded(.down)
    }

    override func frameOfOutlineCell(atRow row: Int) -> NSRect {
        var marker = super.frameOfOutlineCell(atRow: row)
        guard row >= 0, !marker.isEmpty else { return marker }
        marker.origin.x = markerOrigin(for: row)
        return marker
    }

    override func frameOfCell(atColumn column: Int, row: Int) -> NSRect {
        var cell = super.frameOfCell(atColumn: column, row: row)
        guard row >= 0 else { return cell }
        let offset = markerOrigin(for: row) + metrics.folderIconSize
        cell.size.width = max(0, availableWidth - offset)
        cell.origin.x = offset
        return cell
    }

    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49, event.modifierFlags.intersection([.command, .option, .control, .shift]).isEmpty {
            toggle?(selectedRow)
        } else {
            super.keyDown(with: event)
        }
    }
}

private final class FolderRow: NSTableRowView {
    var design: UKDesign?
    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }

    override func drawSelection(in dirtyRect: NSRect) {
        let radius = UKFrame.MacMetrics().sidebarRadius
        (design?.nsColor("tools") ?? .selectedContentBackgroundColor).setFill()
        NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
    }
}

private struct FolderTree: NSViewRepresentable {
    @ObservedObject var model: AppModel

    let scheme: ColorScheme

    func makeCoordinator() -> Coordinator {
        Coordinator(model: model)
    }

    func makeNSView(context: Context) -> NSScrollView {
        let outline = FolderOutline()
        outline.style = .plain
        outline.headerView = nil
        outline.backgroundColor = .clear
        outline.intercellSpacing = .zero
        outline.rowHeight = outline.metrics.actionSize
        outline.indentationPerLevel = outline.metrics.folderIconSize
        outline.autoresizesOutlineColumn = false
        outline.indentationMarkerFollowsCell = false
        outline.setAccessibilityLabel("Папки")
        outline.toggle = { [weak owner = context.coordinator] row in owner?.toggleFolder(at: row) }
        outline.allowsMultipleSelection = false
        outline.registerForDraggedTypes([.fileURL])
        outline.setDraggingSourceOperationMask(.copy, forLocal: false)
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("folder"))
        column.title = "Папки"
        column.resizingMask = .autoresizingMask
        outline.addTableColumn(column)
        outline.outlineTableColumn = column
        outline.dataSource = context.coordinator
        outline.delegate = context.coordinator
        outline.target = context.coordinator
        outline.doubleAction = nil
        let scroll = NSScrollView()
        let clip = RowHoverClipView()
        clip.drawsBackground = false
        clip.hoverRadius = outline.metrics.sidebarRadius
        scroll.contentView = clip
        scroll.documentView = outline
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.drawsBackground = false
        context.coordinator.outlineView = outline
        return scroll
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        context.coordinator.model = model
        context.coordinator.update(scheme)
    }

    @MainActor
    final class Coordinator: NSObject, NSOutlineViewDataSource, NSOutlineViewDelegate {
        var model: AppModel
        weak var outlineView: FolderOutline?
        private var roots: [FolderNode] = []
        private var isRebuilding = false
        private var scheme: ColorScheme?
        private var folders = Set<PathComponents>()
        private var allFolders = [PathComponents]()
        private var revision = -1
        private var direct = [PathComponents: FolderVolume]()
        private var volumes = [PathComponents: FolderVolume]()
        private var marks = SelectionModel()
        private var current: PathComponents?
        private var entries = [FileEntry]()
        private var visibility = FolderVisibility()
        private var device: String?
        private var collapsedRoot = false
        private var design: UKDesign? { scheme.flatMap { PhotoTheme.frame(for: $0)?.design } }

        init(model: AppModel) {
            self.model = model
        }

        func update(_ scheme: ColorScheme) {
            guard let outlineView else { return }
            isRebuilding = true
            defer { isRebuilding = false }
            let paths = Set(model.visibleFolders + [model.currentFolder, .root])
            let selection = model.operationSelection
            let changedFolder = current != model.currentFolder
            let changedDevice = device != model.device?.deviceKey
            let reload = changedDevice || self.scheme != scheme || folders != paths
            let refresh = revision != model.catalogRevision || changedFolder || visibility != model.folderVisibility || entries != model.currentEntries
                || marks.folderRules != selection.folderRules || marks.exceptions != selection.exceptions
            let volumeChanged = direct != model.folderVolumes || allFolders != model.folders
                || visibility.emptyFolders != model.folderVisibility.emptyFolders || changedFolder
            if !reload && !refresh && !volumeChanged { return }
            if volumeChanged {
                direct = model.folderVolumes
                allFolders = model.folders
                volumes = FolderVolume.totals(folders: allFolders + [model.currentFolder], direct: direct,
                                              visibility: model.folderVisibility)
            }
            if changedDevice || changedFolder { collapsedRoot = false }
            self.scheme = scheme
            revision = model.catalogRevision
            marks = selection
            entries = model.currentEntries
            visibility = model.folderVisibility
            device = model.device?.deviceKey
            current = model.currentFolder
            if reload {
                let clip = outlineView.enclosingScrollView?.contentView as? RowHoverClipView
                clip?.clearHover()
                clip?.hoverColor = design?.nsColor("hover")
                folders = paths
                let root = FolderNode(path: .root, title: "DCIM")
                for path in paths where !path.isRoot { insert(path, into: root) }
                sort(root)
                roots = [root]
                outlineView.maximumDepth = paths.lazy.map { $0.components.count }.max() ?? 0
                outlineView.reloadData()
            }
            if changedFolder || reload {
                restoreExpansion(in: outlineView)
                restoreSelection(in: outlineView, scroll: changedFolder)
            }
            if (refresh || volumeChanged) && !reload {
                outlineView.enumerateAvailableRowViews { [self] view, row in
                    guard let node = outlineView.item(atRow: row) as? FolderNode,
                          let cell = view.view(atColumn: 0) as? FolderCellView else { return }
                    if refresh { cell.update(state: model.folderCheckState(node.path), selected: node.path == current) }
                    if volumeChanged { cell.setVolume(volumes[node.path], path: node.path) }
                }
            }
        }

        private func insert(_ path: PathComponents, into root: FolderNode) {
            let components = path.components
            var current = root
            var built: [String] = []
            for component in components {
                built.append(component)
                let currentPath = PathComponents(unchecked: built)
                if let existing = current.children.first(where: { $0.path == currentPath }) {
                    current = existing
                } else {
                    let node = FolderNode(path: currentPath, title: component)
                    current.children.append(node)
                    current = node
                }
            }
        }

        private func sort(_ node: FolderNode) {
            node.children.sort { $0.title.localizedStandardCompare($1.title) == .orderedAscending }
            for child in node.children { sort(child) }
        }

        private func restoreExpansion(in outline: NSOutlineView) {
            func visit(_ node: FolderNode) {
                let expand = node.path.isRoot ? !collapsedRoot : model.expandedFolders.contains(node.path.storageKey)
                    || model.currentFolder.isDescendant(of: node.path)
                if expand {
                    outline.expandItem(node)
                } else {
                    outline.collapseItem(node)
                }
                for child in node.children { visit(child) }
            }
            for root in roots { visit(root) }
        }

        private func restoreSelection(in outline: NSOutlineView, scroll: Bool = false) {
            func visit(_ node: FolderNode) -> Bool {
                if node.path == model.currentFolder {
                    let row = outline.row(forItem: node)
                    if row >= 0 && outline.selectedRow != row {
                        outline.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
                        if scroll { outline.scrollRowToVisible(row) }
                    }
                    return true
                }
                for child in node.children where visit(child) { return true }
                return false
            }
            for root in roots { if visit(root) { break } }
        }

        func outlineView(_ outlineView: NSOutlineView, numberOfChildrenOfItem item: Any?) -> Int {
            if let node = item as? FolderNode { return node.children.count }
            return roots.count
        }

        func outlineView(_ outlineView: NSOutlineView, child index: Int, ofItem item: Any?) -> Any {
            if let node = item as? FolderNode { return node.children[index] }
            return roots[index]
        }

        func outlineView(_ outlineView: NSOutlineView, isItemExpandable item: Any) -> Bool {
            guard let node = item as? FolderNode else { return false }
            return !node.children.isEmpty
        }

        func outlineView(_ outlineView: NSOutlineView, rowViewForItem item: Any) -> NSTableRowView? {
            let row = FolderRow()
            row.design = design
            return row
        }

        func outlineView(_ outlineView: NSOutlineView, viewFor tableColumn: NSTableColumn?, item: Any) -> NSView? {
            guard let node = item as? FolderNode else { return nil }
            let identifier = NSUserInterfaceItemIdentifier("FolderCell")
            let cell: FolderCellView
            if let reused = outlineView.makeView(withIdentifier: identifier, owner: self) as? FolderCellView {
                cell = reused
            } else {
                cell = FolderCellView()
                cell.identifier = identifier
            }
            let state = model.folderCheckState(node.path)
            cell.configure(
                title: node.title,
                design: design,
                state: state,
                selected: node.path == model.currentFolder
            ) { [weak self] in
                self?.model.toggleFolderCheckbox(node.path)
            }
            cell.setVolume(volumes[node.path], path: node.path)
            return cell
        }

        func outlineViewSelectionDidChange(_ notification: Notification) {
            guard let outlineView else { return }
            (outlineView.enclosingScrollView?.contentView as? RowHoverClipView)?.clearHoverIfSelected()
            let row = outlineView.selectedRow
            guard !isRebuilding, row >= 0, let node = outlineView.item(atRow: row) as? FolderNode,
                  node.path != model.currentFolder else { return }
            model.selectFolder(node.path)
        }

        func outlineViewItemDidExpand(_ notification: Notification) {
            (outlineView?.enclosingScrollView?.contentView as? RowHoverClipView)?.clearHover()
            guard !isRebuilding, let node = notification.userInfo?["NSObject"] as? FolderNode else { return }
            if node.path.isRoot { collapsedRoot = false }
            model.expandedFolders.insert(node.path.storageKey)
            if let outlineView { restoreSelection(in: outlineView) }
        }

        func outlineViewItemDidCollapse(_ notification: Notification) {
            (outlineView?.enclosingScrollView?.contentView as? RowHoverClipView)?.clearHover()
            guard !isRebuilding, let node = notification.userInfo?["NSObject"] as? FolderNode else { return }
            if node.path.isRoot { collapsedRoot = true }
            model.expandedFolders.remove(node.path.storageKey)
        }

        func toggleFolder(at row: Int) {
            guard row >= 0, let node = outlineView?.item(atRow: row) as? FolderNode,
                  model.folderCheckState(node.path) != .empty else { return }
            model.toggleFolderCheckbox(node.path)
        }

        func outlineView(_ outlineView: NSOutlineView, pasteboardWriterForItem item: Any) -> NSPasteboardWriting? {
            guard let node = item as? FolderNode, !node.path.isRoot else { return nil }
            return model.finderProviderForFolder(node.path)
        }
    }
}


private final class FolderCellView: NSTableCellView {
    private let checkbox = FileMark(checkboxWithTitle: "", target: nil, action: nil)
    private let icon = NSImageView()
    private let label = NSTextField(labelWithString: "")
    private let volume = NSTextField(labelWithString: "")
    private lazy var labelCenter = label.centerYAnchor.constraint(equalTo: centerYAnchor)
    private var onToggle: (() -> Void)?

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        let metrics = UKFrame.MacMetrics()
        checkbox.translatesAutoresizingMaskIntoConstraints = false
        checkbox.controlSize = .large
        checkbox.setButtonType(.switch)
        checkbox.allowsMixedState = true
        checkbox.target = self
        checkbox.action = #selector(toggle)
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.imageScaling = .scaleProportionallyDown
        label.translatesAutoresizingMaskIntoConstraints = false
        label.lineBreakMode = .byTruncatingMiddle
        label.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(checkbox)
        addSubview(icon)
        addSubview(label)
        volume.translatesAutoresizingMaskIntoConstraints = false
        volume.font = .systemFont(ofSize: metrics.secondarySize)
        volume.lineBreakMode = .byTruncatingTail
        volume.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        addSubview(volume)
        textField = label
        imageView = icon
        NSLayoutConstraint.activate([
            checkbox.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 0),
            checkbox.centerYAnchor.constraint(equalTo: centerYAnchor),
            checkbox.widthAnchor.constraint(equalToConstant: metrics.folderIconSize),
            icon.leadingAnchor.constraint(equalTo: checkbox.trailingAnchor, constant: metrics.gap),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: metrics.folderIconSize),
            icon.heightAnchor.constraint(equalToConstant: metrics.folderIconSize),
            label.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: metrics.gap),
            label.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -metrics.compactGap),
            labelCenter,
            volume.leadingAnchor.constraint(equalTo: label.leadingAnchor),
            volume.trailingAnchor.constraint(equalTo: label.trailingAnchor),
            volume.topAnchor.constraint(equalTo: label.bottomAnchor)
        ])
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    func configure(title: String, design: UKDesign?, state: FolderCheckState, selected: Bool,
                   onToggle: @escaping () -> Void) {
        self.onToggle = onToggle
        label.stringValue = title
        label.textColor = design?.nsColor("text") ?? .labelColor
        volume.textColor = design?.nsColor("text-muted") ?? .secondaryLabelColor
        icon.image = NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)
        icon.contentTintColor = design?.nsColor("accent") ?? .controlAccentColor
        checkbox.configureAccessibility("Отметить папку " + title)
        update(state: state, selected: selected)
    }

    func setVolume(_ value: FolderVolume?, path: PathComponents) {
        let caption = value?.caption
        volume.stringValue = caption ?? ""
        volume.isHidden = caption == nil
        labelCenter.constant = caption == nil ? 0 : -volume.intrinsicContentSize.height / 2
        let detail = value?.complete == true
            ? "Объём файлов во всей папке с подпапками по последней проверке. Фильтр и галочки не учитываются."
            : "Папки проверяются автоматически. Если iPhone не сообщил все размеры, показана только известная часть."
        toolTip = path.description + (caption.map { "\n" + $0 + ". " + detail } ?? "")
    }

    func update(state: FolderCheckState, selected: Bool) {
        let size = NSFont.preferredFont(forTextStyle: .body).pointSize
        label.font = .systemFont(ofSize: size, weight: selected ? .semibold : .regular)
        switch state {
        case .checked: checkbox.state = .on
        case .unchecked: checkbox.state = .off
        case .mixed: checkbox.state = .mixed
        case .empty: checkbox.state = .off
        }
        checkbox.isEnabled = state != .empty
    }

    @objc private func toggle() {
        onToggle?()
    }
}
