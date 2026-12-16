import Foundation
import CryptoKit

public enum CopyScope: Hashable, Sendable {
    case folder(PathComponents)
    case rows(Set<String>)

    public var description: String {
        switch self {
        case .folder(let path): return "Папка \(path.name)"
        case .rows: return "Выделенные строки"
        }
    }
}

public enum CopyOutputKind: String, Codable, Sendable {
    case original
    case jpeg
}

public struct PlannedCopy: Hashable, Sendable, Identifiable {
    public var sourcePath: PathComponents
    public var sourceVersion: SourceVersion
    public var targetRelativePath: PathComponents
    public var outputKind: CopyOutputKind
    public var category: FileCategory
    public var size: Int64
    public var livePhotoGroupID: String?
    public var exportFrames: Bool

    public var id: String {
        sourcePath.storageKey + "|" + targetRelativePath.storageKey + "|" + outputKind.rawValue
    }

    public init(
        sourcePath: PathComponents,
        sourceVersion: SourceVersion,
        targetRelativePath: PathComponents,
        outputKind: CopyOutputKind,
        category: FileCategory,
        size: Int64,
        livePhotoGroupID: String? = nil,
        exportFrames: Bool = false
    ) {
        self.sourcePath = sourcePath
        self.sourceVersion = sourceVersion
        self.targetRelativePath = targetRelativePath
        self.outputKind = outputKind
        self.category = category
        self.size = size
        self.livePhotoGroupID = livePhotoGroupID
        self.exportFrames = exportFrames
    }
}

public struct CopyPlan: Hashable, Sendable {
    public var items: [PlannedCopy]
    public var framePairs: [FramePair]
    public var notes: [String]
    public var scopeDescription: String

    public init(
        items: [PlannedCopy] = [],
        framePairs: [FramePair] = [],
        notes: [String] = [],
        scopeDescription: String = ""
    ) {
        self.items = items
        self.framePairs = framePairs
        self.notes = notes
        self.scopeDescription = scopeDescription
    }

    public var totalBytes: Int64 {
        items.reduce(0) { $0 + $1.size }
    }

    public var jpegCount: Int {
        items.filter { $0.outputKind == .jpeg }.count
    }
}

public struct FramePair: Hashable, Sendable {
    public var photoPath: PathComponents
    public var movPath: PathComponents
    public var movVersion: SourceVersion
    public var targetFolderRelativePath: PathComponents

    public init(
        photoPath: PathComponents,
        movPath: PathComponents,
        movVersion: SourceVersion,
        targetFolderRelativePath: PathComponents
    ) {
        self.photoPath = photoPath
        self.movPath = movPath
        self.movVersion = movVersion
        self.targetFolderRelativePath = targetFolderRelativePath
    }
}

public enum CopyPlanError: Error, Equatable, CustomStringConvertible {
    case nothingSelected
    case emptyFolder
    case unsupported

    public var description: String {
        switch self {
        case .nothingSelected: return "Ничего не выбрано."
        case .emptyFolder: return "В папке нет подходящих файлов."
        case .unsupported: return "Этот состав копировать нельзя."
        }
    }
}

public enum CopyPlanner {
    public static func makePlan(
        entries: [FileEntry],
        selection: SelectionModel,
        configuration: JobConfiguration,
        scope: CopyScope,
        showRecentlyDeleted: Bool,
        baseFolder: PathComponents? = nil
    ) -> CopyPlan {
        let candidates: [FileEntry]
        let rows: Set<String>?
        switch scope {
        case .folder(let folder):
            let prefix = folder.storageKey.isEmpty ? "" : folder.storageKey + "/"
            candidates = entries.filter {
                (showRecentlyDeleted || $0.trash != .recent)
                    && ($0.path.storageKey == folder.storageKey || $0.path.storageKey.hasPrefix(prefix))
            }
            rows = nil
        case .rows(let keys):
            candidates = showRecentlyDeleted ? entries : entries.filter { $0.trash != .recent }
            rows = keys
        }
        let selectedEntries = selection.checkedEntries(
            candidates, filter: configuration.filter,
            includeLiveVideo: configuration.includeLiveVideo || configuration.liveMode != .photo,
            hideScreenshots: configuration.hideScreenshots, rows: rows
        )

        guard !selectedEntries.isEmpty else {
            return CopyPlan(
                items: [],
                framePairs: [],
                notes: [CopyPlanError.nothingSelected.description],
                scopeDescription: scope.description
            )
        }

        var items: [PlannedCopy] = []
        var framePairs: [FramePair] = []
        var notes: [String] = []

        for entry in selectedEntries {
            guard let relative = relativeTarget(
                for: entry,
                scope: scope,
                baseFolder: baseFolder,
                entries: entries,
                groupBursts: configuration.groupBursts
            ) else {
                notes.append("Пропущен файл вне выбранной папки: \(entry.path.name)")
                continue
            }

            let isHEIC = FileTypeClassifier.isHEIC(entry.type)
            if isHEIC && configuration.makeJPEG {
                let jpegPath = replacingExtension(in: relative, with: "jpg")
                items.append(PlannedCopy(
                    sourcePath: entry.path,
                    sourceVersion: entry.version,
                    targetRelativePath: jpegPath,
                    outputKind: .jpeg,
                    category: entry.category,
                    size: entry.size ?? 0,
                    livePhotoGroupID: entry.relations.livePhotoGroupID,
                    exportFrames: false
                ))
                if configuration.keepHEIC {
                    items.append(PlannedCopy(
                        sourcePath: entry.path,
                        sourceVersion: entry.version,
                        targetRelativePath: relative,
                        outputKind: .original,
                        category: entry.category,
                        size: entry.size ?? 0,
                        livePhotoGroupID: entry.relations.livePhotoGroupID,
                        exportFrames: false
                    ))
                }
            } else {
                let wantsFrames = configuration.liveMode == .frames
                    && entry.category == .photo
                    && entry.relations.livePhotoGroupID != nil
                items.append(PlannedCopy(
                    sourcePath: entry.path,
                    sourceVersion: entry.version,
                    targetRelativePath: relative,
                    outputKind: .original,
                    category: entry.category,
                    size: entry.size ?? 0,
                    livePhotoGroupID: entry.relations.livePhotoGroupID,
                    exportFrames: false
                ))
                if wantsFrames,
                   let group = entry.relations.livePhotoGroupID,
                   let mov = pairedVideo(
                    photo: entry,
                    entries: entries,
                    selected: selectedEntries
                   ) {
                    let movRelative = relativeTarget(
                        for: mov,
                        scope: scope,
                        baseFolder: baseFolder,
                        entries: entries,
                        groupBursts: configuration.groupBursts
                    ) ?? PathComponents(unchecked: [mov.name])
                    if !items.contains(where: { $0.sourcePath == mov.path && $0.outputKind == .original }) {
                        items.append(PlannedCopy(
                            sourcePath: mov.path,
                            sourceVersion: mov.version,
                            targetRelativePath: movRelative,
                            outputKind: .original,
                            category: .video,
                            size: mov.size ?? 0,
                            livePhotoGroupID: group,
                            exportFrames: true
                        ))
                    } else if let index = items.firstIndex(where: { $0.sourcePath == mov.path }) {
                        items[index].exportFrames = true
                    }
                    let folder = replacingExtension(in: movRelative, with: "кадры")
                    framePairs.append(FramePair(
                        photoPath: entry.path,
                        movPath: mov.path,
                        movVersion: mov.version,
                        targetFolderRelativePath: folder
                    ))
                } else if configuration.liveMode == .frames {
                    notes.append("Для \(entry.name) не подтверждено видео Live Photo.")
                }
            }
        }

        // Убираем точные дубликаты, сохраняя порядок.
        var seen = Set<String>()
        items = items.filter { seen.insert($0.id).inserted }
        framePairs = Array(Set(framePairs)).sorted { $0.targetFolderRelativePath < $1.targetFolderRelativePath }

        if items.isEmpty {
            return CopyPlan(
                items: [],
                framePairs: [],
                notes: notes + [CopyPlanError.nothingSelected.description],
                scopeDescription: scope.description
            )
        }

        if configuration.makeJPEG {
            notes.append("Режим JPEG: \(items.filter { $0.outputKind == .jpeg }.count) файлов .jpg.")
        }
        if configuration.liveMode == .frames {
            notes.append("Кадры Live Photo: по одной папке JPEG на подтверждённую пару.")
        }
        return CopyPlan(
            items: items.sorted { $0.targetRelativePath < $1.targetRelativePath },
            framePairs: framePairs,
            notes: notes,
            scopeDescription: scope.description
        )
    }

    static func pairedVideo(
        photo: FileEntry,
        entries: [FileEntry],
        selected: [FileEntry]
    ) -> FileEntry? {
        guard let group = photo.relations.livePhotoGroupID else { return nil }
        return entries.first { candidate in
            candidate.category == .video
                && candidate.relations.livePhotoGroupID == group
                && candidate.relations.role == .video
                && candidate.path.parent == photo.path.parent
                && selected.contains(where: { $0.path == candidate.path })
        }
    }

    static func relativeTarget(
        for entry: FileEntry,
        scope: CopyScope,
        baseFolder: PathComponents?,
        entries: [FileEntry],
        groupBursts: Bool
    ) -> PathComponents? {
        let base: PathComponents
        switch scope {
        case .folder(let folder):
            base = folder.parent ?? PathComponents.root
            guard entry.path.isDescendant(of: base) || entry.path == base else { return nil }
        case .rows:
            base = entry.path.parent ?? PathComponents.root
        }
        guard var relative = entry.path.relativePath(from: base) else { return nil }
        if case .rows = scope {
            relative = PathComponents(unchecked: [entry.name])
        }
        if groupBursts,
           let burst = entry.relations.burstGroupID,
           entry.category == .photo,
           let folderName = burstFolderName(groupID: burst, entries: entries) {
            relative = PathComponents(unchecked: relative.components.dropLast() + [folderName, relative.name])
        }
        return relative
    }

    public static func burstFolderName(groupID: String, entries: [FileEntry]) -> String? {
        let group = entries.filter { $0.relations.burstGroupID == groupID }
        guard !group.isEmpty else { return nil }
        if let assigned = group.compactMap(\.relations.burstSubfolderName).first(where: { !$0.isEmpty }) {
            return assigned
        }
        let first = group.sorted { $0.name.localizedStandardCompare($1.name) == .orderedAscending }.first
        guard let first else { return nil }
        let base = (first.name as NSString).deletingPathExtension
        let digest = SHA256.hash(data: Data(groupID.utf8))
        let suffix = digest.prefix(3).map { String(format: "%02X", $0) }.joined()
        return "Серия \(base) (\(suffix))"
    }

    package static func replacingExtension(in path: PathComponents, with newExtension: String) -> PathComponents {
        guard let name = path.components.last else { return path }
        let base = (name as NSString).deletingPathExtension
        return PathComponents(unchecked: path.components.dropLast() + ["\(base).\(newExtension)"])
    }
}
