import Foundation

/// Переносит подтверждённые сведения медиатеки в строки каталога.
/// Неподтверждённые связи не подставляет и чужие MOV не присоединяет.
public enum MetadataMapper {
    public static func apply(
        snapshot: PhotosLibrarySnapshot,
        to entries: [FileEntry],
        metadataGeneration: Int = 1
    ) -> [FileEntry] {
        guard snapshot.schemaSupported else { return entries }
        var byKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.path.storageKey, $0) })
        let videosByParentName = Dictionary(uniqueKeysWithValues: entries.compactMap { entry -> (String, String)? in
            guard entry.category == .video else { return nil }
            return ((entry.path.parent?.storageKey ?? "") + "|" + entry.name, entry.path.storageKey)
        })
        var videoRelations: [String: (group: String, role: ResourceRole)] = [:]

        for (key, var entry) in byKey {
            guard let info = snapshot.assets[entry.path.string] else {
                entry.quality = .unknown
                entry.screenshot = .unknown
                entry.trash = .unknown
                entry.relations = .none
                entry.metadataGeneration = metadataGeneration
                byKey[key] = entry
                continue
            }
            let previous = entry.relations
            entry.relations = .none
            entry.quality = info.quality
            entry.screenshot = info.screenshot
            entry.trash = info.trash
            entry.relations.hasAdjustment = info.hasAdjustment
            entry.relations.sharedAlbum = info.sharedAlbum
            if let videoName = info.livePhotoVideoFile,
               let videoKey = videosByParentName[(entry.path.parent?.storageKey ?? "") + "|" + videoName] {
                entry.relations.livePhotoGroupID = info.stableGroupKey
                entry.relations.role = .photo
                videoRelations[videoKey] = (info.stableGroupKey, .video)
            }
            if let burst = info.burstGroupID {
                let group = PhotosLibraryReader.stableKey("burst|" + burst)
                entry.relations.burstGroupID = group
                if previous.burstGroupID == group {
                    entry.relations.burstSubfolderName = previous.burstSubfolderName
                }
            }
            entry.metadataGeneration = metadataGeneration
            byKey[key] = entry
        }

        for (key, relation) in videoRelations {
            guard var video = byKey[key] else { continue }
            video.relations.livePhotoGroupID = relation.group
            video.relations.role = relation.role
            byKey[key] = video
        }

        var result = Array(byKey.values)
        var byBurst: [String: [Int]] = [:]
        for index in result.indices {
            if let group = result[index].relations.burstGroupID {
                byBurst[group, default: []].append(index)
            }
        }
        for (group, indices) in byBurst {
            let entries = indices.map { result[$0] }
            guard let name = CopyPlanner.burstFolderName(groupID: group, entries: entries) else { continue }
            for index in indices {
                result[index].relations.burstSubfolderName = name
            }
        }
        return result.sorted { $0.path < $1.path }
    }
}
