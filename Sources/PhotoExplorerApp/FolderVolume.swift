import PhotoExplorerCore

/// Размер обычных файлов из уже полученного списка. Не зависит от фильтра и галочек.
struct FolderVolume: Equatable {
    private(set) var bytes: Int64 = 0
    private(set) var complete: Bool

    init(entries: [FileEntry] = [], confirmed: Bool = false) {
        complete = confirmed
        for entry in entries { include(entry) }
    }

    mutating func include(_ entry: FileEntry) {
        include(name: entry.name, size: entry.size)
    }

    private mutating func include(name: String, size: Int64?) {
        guard !FolderVisibility.isServiceName(name) else { return }
        guard let size, size >= 0 else {
            complete = false
            return
        }
        add(size)
    }

    init(cachedBytes: Int64, complete: Bool) {
        bytes = cachedBytes
        self.complete = complete
    }

    private mutating func add(_ size: Int64) {
        let (sum, overflow) = bytes.addingReportingOverflow(size)
        if overflow { complete = false } else { bytes = sum }
    }

    var caption: String? {
        guard complete || bytes > 0 else { return nil }
        let size = FileTableFormat.size(bytes)
        return complete ? size : "Часть · " + size
    }

    // Дерево сворачиваем снизу вверх. Непроверенные ветви тоже участвуют,
    // даже если пока скрыты в интерфейсе. Пустая ветвь отменяет старые данные.
    static func totals(folders: [PathComponents], direct: [PathComponents: FolderVolume],
                       visibility: FolderVisibility) -> [PathComponents: FolderVolume] {
        let paths = Set(folders).union([.root])
        var result = [PathComponents: FolderVolume]()
        for path in paths.sorted(by: { $0.components.count > $1.components.count }) {
            guard !FolderVisibility.isServiceName(path.name) else { continue }
            var value = direct[path] ?? FolderVolume()
            if visibility.hasVisibleEntries(for: path) == false {
                value = FolderVolume(confirmed: true)
            } else if let children = result[path] {
                value.add(children.bytes)
                value.complete = value.complete && children.complete
            }
            result[path] = value
            if let parent = path.parent, paths.contains(parent) {
                var group = result[parent] ?? FolderVolume(confirmed: true)
                group.add(value.bytes)
                group.complete = group.complete && value.complete
                result[parent] = group
            }
        }
        return result
    }
}
