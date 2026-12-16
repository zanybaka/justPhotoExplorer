import Foundation

/// Решает, какие папки показывать в дереве.
/// Папка появляется после проверки, что в ней есть хотя бы одна обычная запись.
public struct FolderVisibility: Equatable, Sendable {
    public private(set) var emptyFolders: Set<String>
    public private(set) var nonEmptyFolders: Set<String>
    public private(set) var probedFolders: Set<String>

    public init() {
        emptyFolders = []
        nonEmptyFolders = []
        probedFolders = []
    }

    public static func isServiceName(_ name: String) -> Bool {
        name.hasPrefix(".")
    }

    public mutating func record(_ path: PathComponents, hasVisibleEntries: Bool) {
        guard !path.isRoot, !Self.isServiceName(path.name) else { return }
        let key = path.storageKey
        probedFolders.insert(key)
        if hasVisibleEntries {
            nonEmptyFolders.insert(key)
            emptyFolders.remove(key)
        } else {
            emptyFolders.insert(key)
            nonEmptyFolders.remove(key)
        }
    }

    public mutating func reset() {
        emptyFolders = []
        nonEmptyFolders = []
        probedFolders = []
    }

    public func isVisible(
        _ path: PathComponents,
        currentFolder: PathComponents,
        showEmptyFolders: Bool
    ) -> Bool {
        if path.isRoot { return true }
        if Self.isServiceName(path.name) { return false }
        if showEmptyFolders { return true }
        // Текущая папка и её родители остаются на месте, чтобы не пропадал контекст.
        if path == currentFolder || currentFolder.isDescendant(of: path) { return true }
        let key = path.storageKey
        if emptyFolders.contains(key) { return false }
        if nonEmptyFolders.contains(key) { return true }
        if probedFolders.contains(key) { return false }
        return false
    }

    public func hasVisibleEntries(for path: PathComponents) -> Bool? {
        let key = path.storageKey
        if nonEmptyFolders.contains(key) { return true }
        if emptyFolders.contains(key) { return false }
        return nil
    }
}
