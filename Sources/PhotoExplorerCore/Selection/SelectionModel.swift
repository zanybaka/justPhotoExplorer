import Foundation

public enum FolderCheckState: String, Sendable {
    case checked
    case unchecked
    case mixed
    case empty
}

/// Правила галочек в дереве и таблице.
/// Правило папки наследуется вниз, исключения хранятся для конкретных путей.
public struct SelectionModel: Codable, Sendable {
    public private(set) var folderRules: [String: Bool]
    public private(set) var exceptions: [String: Bool]
    public private(set) var explicitTrash: Set<String>
    public private(set) var explicitSelection: Set<String>?

    public init(
        folderRules: [String: Bool] = [:],
        exceptions: [String: Bool] = [:],
        explicitTrash: Set<String> = [],
        explicitSelection: Set<String>? = nil
    ) {
        self.folderRules = folderRules
        self.exceptions = exceptions
        self.explicitTrash = explicitTrash
        self.explicitSelection = explicitSelection
    }

    public var hasExplicitSelection: Bool {
        explicitSelection != nil
    }

    public var selectedRowKeys: Set<String> {
        explicitSelection ?? []
    }

    public mutating func setExplicitSelection(_ paths: Set<PathComponents>?) {
        guard let paths else {
            explicitSelection = nil
            return
        }
        explicitSelection = Set(paths.map(\.storageKey))
    }

    public func isExplicitlySelected(_ path: PathComponents) -> Bool {
        explicitSelection?.contains(path.storageKey) ?? false
    }

    /// Правило, унаследованное от ближайшей отмеченной папки.
    public func inheritedRule(for path: PathComponents) -> Bool {
        var current = path.parent
        while let folder = current {
            if let rule = folderRules[folder.storageKey] {
                return rule
            }
            current = folder.parent
        }
        return true
    }

    public func isChecked(_ entry: FileEntry) -> Bool {
        if entry.trash == .recent {
            return explicitTrash.contains(entry.path.storageKey)
        }
        if let exception = exceptions[entry.path.storageKey] {
            return exception
        }
        return inheritedRule(for: entry.path)
    }

    public mutating func setChecked(_ entry: FileEntry, _ checked: Bool) {
        if entry.trash == .recent {
            if checked {
                explicitTrash.insert(entry.path.storageKey)
            } else {
                explicitTrash.remove(entry.path.storageKey)
            }
            return
        }
        let inherited = inheritedRule(for: entry.path)
        if inherited == checked {
            exceptions.removeValue(forKey: entry.path.storageKey)
        } else {
            exceptions[entry.path.storageKey] = checked
        }
    }

    /// Галочка папки заменяет правило и сбрасывает исключения ниже.
    public mutating func setFolder(_ path: PathComponents, checked: Bool, entries: [FileEntry]) {
        folderRules[path.storageKey] = checked
        let prefix = path.storageKey.isEmpty ? "" : path.storageKey + "/"
        folderRules = folderRules.filter { key, _ in
            key == path.storageKey || !key.hasPrefix(prefix)
        }
        exceptions = exceptions.filter { key, _ in
            !(key == path.storageKey || key.hasPrefix(prefix))
        }
        if !checked {
            explicitTrash = explicitTrash.filter { key in
                !(key == path.storageKey || key.hasPrefix(prefix))
            }
        }
        if let selection = explicitSelection {
            explicitSelection = selection.filter { key in
                !(key == path.storageKey || key.hasPrefix(prefix)) || checked
            }
        }
        _ = entries
    }

    /// Состояние галочки папки по обычным файлам поддерева.
    public func folderState(_ path: PathComponents, entries: [FileEntry]) -> FolderCheckState {
        let prefix = path.storageKey.isEmpty ? "" : path.storageKey + "/"
        var checkedCount = 0
        var uncheckedCount = 0
        for entry in entries {
            let key = entry.path.storageKey
            guard key == path.storageKey || key.hasPrefix(prefix) else { continue }
            guard entry.trash != .recent else { continue }
            if isChecked(entry) { checkedCount += 1 } else { uncheckedCount += 1 }
        }
        if checkedCount == 0 && uncheckedCount == 0 { return .empty }
        if uncheckedCount == 0 { return .checked }
        if checkedCount == 0 { return .unchecked }
        return .mixed
    }

    /// Снимает отметки текущего фильтра и сбрасывает выделение строк.
    public mutating func uncheckAll(entries: [FileEntry], filter: TypeFilter, hideScreenshots: Bool) {
        for entry in entries where filter.includes(entry, hideScreenshots: hideScreenshots) {
            setChecked(entry, false)
        }
        explicitSelection = nil
    }

    /// Отмечает обычные файлы текущего фильтра. Недавно удалённые требуют личной галочки.
    public mutating func checkAll(entries: [FileEntry], filter: TypeFilter, hideScreenshots: Bool) {
        for entry in entries
        where filter.includes(entry, hideScreenshots: hideScreenshots) && entry.trash != .recent {
            setChecked(entry, true)
        }
        explicitSelection = nil
    }

    /// Смена фильтра сохраняет галочки, но снимает выделение строк.
    public mutating func filterChanged() {
        explicitSelection = nil
    }

    /// Строки, попадающие в текущую область копирования.
    public func checkedEntries(
        _ entries: [FileEntry],
        filter: TypeFilter,
        includeLiveVideo: Bool,
        hideScreenshots: Bool
    ) -> [FileEntry] {
        checkedEntries(entries, filter: filter, includeLiveVideo: includeLiveVideo,
                       hideScreenshots: hideScreenshots, rows: explicitSelection)
    }

    /// nil означает копирование папки. При явном выделении пустой набор не выбирает файлы.
    func checkedEntries(
        _ entries: [FileEntry], filter: TypeFilter, includeLiveVideo: Bool,
        hideScreenshots: Bool, rows: Set<String>?
    ) -> [FileEntry] {
        let includePair = includeLiveVideo && filter == .photos
        let photos = Dictionary(grouping: includePair ? entries.filter {
            $0.category == .photo && $0.relations.livePhotoGroupID != nil
                && filter.includes($0, hideScreenshots: hideScreenshots)
        } : [], by: { $0.relations.livePhotoGroupID })
        return entries.filter { entry in
            guard isChecked(entry) else { return false }
            let direct = rows?.contains(entry.path.storageKey) ?? true
            if filter.includes(entry, hideScreenshots: hideScreenshots) { return direct }
            guard includePair, entry.category == .video, entry.relations.role == .video,
                  let group = entry.relations.livePhotoGroupID else { return false }
            return photos[group]?.contains { photo in
                guard photo.path.parent == entry.path.parent else { return false }
                if rows?.contains(entry.path.storageKey) == true { return true }
                return isChecked(photo) && (rows?.contains(photo.path.storageKey) ?? true)
            } == true
        }
    }
}
