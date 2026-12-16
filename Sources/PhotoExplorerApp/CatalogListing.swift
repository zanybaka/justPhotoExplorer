import Foundation
import PhotoExplorerCore
import PhotoExplorerLink

/// Сначала получаем весь список. Обрыв между страницами не меняет каталог на Mac.
struct CatalogListing: Sendable {
    let previous: [FileEntry]
    let entries: [FileEntry]
    let children: [PathComponents]
    let volume: FolderVolume
    let changed: Bool
    let structureChanged: Bool

    static func fetch(_ path: PathComponents, device: LinkedDevice, store: TransferStore,
                      incremental: Bool, cursor: String? = nil, empty: Bool = false,
                      beforePage: (@Sendable () async throws -> Void)? = nil) async throws -> Self {
        let previous = try store.catalogEntries(deviceKey: device.deviceKey, parent: path)
        let folders = try store.folderChildren(deviceKey: device.deviceKey, parent: path)
        let files: [RemoteFile]
        if empty {
            files = []
        } else if let link = device.source as? LinkDeviceSource {
            var cached: [RemoteFile] = []
            if incremental {
                cached = previous.map { RemoteFile(path: $0.path, type: $0.type, size: $0.size, modified: $0.modified) }
                cached += try folders.map { RemoteFile(path: try path.appending($0), size: nil, modified: nil, isDirectory: true) }
            }
            files = try await link.reconcile(path, cached: cached, startingAt: cursor, beforePage: beforePage)
        } else {
            files = try await device.source.list(path)
        }
        try Task.checkCancellation()
        var existing = Dictionary(uniqueKeysWithValues: previous.map { ($0.id, $0) })
        var entries: [FileEntry] = []
        var children: [PathComponents] = []
        var volume = FolderVolume(confirmed: true)
        var changed = false
        var seen = Set<String>()
        for file in files where !FolderVisibility.isServiceName(file.path.name) {
            guard file.path.parent == path, seen.insert(file.path.storageKey).inserted else {
                throw DeviceSourceError.protocolFailure("Неверная запись в списке папки")
            }
            if file.isDirectory {
                children.append(file.path)
                continue
            }
            let entry: FileEntry
            if let old = existing.removeValue(forKey: file.path.storageKey),
               old.size == file.size, old.version == file.version {
                entry = old
            } else {
                entry = file.entry
                changed = true
            }
            entries.append(entry)
            volume.include(entry)
        }
        return Self(previous: previous, entries: entries, children: children, volume: volume,
                    changed: changed || !existing.isEmpty, structureChanged: Set(folders) != Set(children.map(\.name)))
    }
}
