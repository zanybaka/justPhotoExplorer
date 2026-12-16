import Foundation

public enum FileCategory: String, Codable, CaseIterable, Sendable {
    case photo
    case video
    case other

    public var title: String {
        switch self {
        case .photo: return "Фото"
        case .video: return "Видео"
        case .other: return "Другие"
        }
    }
}

public enum TypeFilter: String, Codable, CaseIterable, Sendable {
    case photos
    case screenshots
    case videos
    case others
    case all

    public var title: String {
        switch self {
        case .photos: return "Фото"
        case .screenshots: return "Скриншоты"
        case .videos: return "Видео"
        case .others: return "Другие"
        case .all: return "Все"
        }
    }

    public func includes(_ entry: FileEntry, hideScreenshots: Bool) -> Bool {
        if entry.trash == .recent, entry.explicitlySelectedTrash == false {
            // Видимость решает настройка showRecentlyDeleted на уровне модели каталога.
        }
        switch self {
        case .photos:
            guard entry.category == .photo else { return false }
            if hideScreenshots, entry.screenshot == .yes { return false }
            return true
        case .screenshots:
            return entry.category == .photo && entry.screenshot == .yes
        case .videos:
            return entry.category == .video
        case .others:
            return entry.category == .other
        case .all:
            return true
        }
    }
}

public enum OriginalQuality: String, Codable, CaseIterable, Sendable {
    case original
    case reduced
    case unknown

    public var title: String {
        switch self {
        case .original: return "Оригинал"
        case .reduced: return "Уменьшено"
        case .unknown: return ""
        }
    }
}

public enum ScreenshotState: String, Codable, CaseIterable, Sendable {
    case yes
    case no
    case unknown

    public var title: String {
        switch self {
        case .yes: return "Да"
        case .no: return "Нет"
        case .unknown: return "Неизвестно"
        }
    }
}

public enum TrashState: String, Codable, CaseIterable, Sendable {
    case normal
    case recent
    case unknown
}

public enum ResourceRole: String, Codable, CaseIterable, Sendable {
    case photo
    case video
    case adjustment
    case other
}

public struct SourceVersion: Hashable, Codable, Sendable {
    public var type: String
    public var size: Int64
    public var modified: Date?

    public init(type: String, size: Int64, modified: Date?) {
        self.type = type
        self.size = size
        self.modified = modified
    }

    public static let empty = SourceVersion(type: "", size: 0, modified: nil)
}

public struct MediaRelations: Hashable, Codable, Sendable {
    public var livePhotoGroupID: String?
    public var role: ResourceRole?
    public var burstGroupID: String?
    public var burstSubfolderName: String?
    public var isScreenshot: Bool?
    public var hasAdjustment: Bool?
    public var sharedAlbum: Bool?

    public init(
        livePhotoGroupID: String? = nil,
        role: ResourceRole? = nil,
        burstGroupID: String? = nil,
        burstSubfolderName: String? = nil,
        isScreenshot: Bool? = nil,
        hasAdjustment: Bool? = nil,
        sharedAlbum: Bool? = nil
    ) {
        self.livePhotoGroupID = livePhotoGroupID
        self.role = role
        self.burstGroupID = burstGroupID
        self.burstSubfolderName = burstSubfolderName
        self.isScreenshot = isScreenshot
        self.hasAdjustment = hasAdjustment
        self.sharedAlbum = sharedAlbum
    }

    public static let none = MediaRelations()
}

public struct FileEntry: Hashable, Codable, Sendable, Identifiable {
    public var path: PathComponents
    public var type: String
    public var category: FileCategory
    public var size: Int64?
    public var modified: Date?
    public var quality: OriginalQuality
    public var screenshot: ScreenshotState
    public var trash: TrashState
    public var relations: MediaRelations
    public var metadataGeneration: Int
    public var catalogGeneration: Int
    /// Явная галочка для подтверждённой недавно удалённой строки.
    public var explicitlySelectedTrash: Bool

    public init(
        path: PathComponents,
        type: String? = nil,
        category: FileCategory? = nil,
        size: Int64? = nil,
        modified: Date? = nil,
        quality: OriginalQuality = .unknown,
        screenshot: ScreenshotState = .unknown,
        trash: TrashState = .unknown,
        relations: MediaRelations = .none,
        metadataGeneration: Int = 0,
        catalogGeneration: Int = 0,
        explicitlySelectedTrash: Bool = false
    ) {
        self.path = path
        self.type = type ?? FileEntry.extensionOf(path.name)
        self.category = category ?? FileTypeClassifier.category(for: self.type)
        self.size = size
        self.modified = modified
        self.quality = quality
        self.screenshot = screenshot
        self.trash = trash
        self.relations = relations
        self.metadataGeneration = metadataGeneration
        self.catalogGeneration = catalogGeneration
        self.explicitlySelectedTrash = explicitlySelectedTrash
    }

    public var id: String { path.storageKey }
    public var name: String { path.name }
    public var parent: PathComponents? { path.parent }
    public var displayType: String { FileTypeClassifier.displayType(for: type) }
    public var version: SourceVersion {
        SourceVersion(type: type, size: size ?? 0, modified: modified)
    }

    public static func extensionOf(_ name: String) -> String {
        guard let dot = name.lastIndex(of: "."), dot != name.startIndex else { return "" }
        return String(name[name.index(after: dot)...])
    }
}

public enum FileTypeClassifier {
    public static let photoExtensions: Set<String> = [
        "heic", "heif", "jpg", "jpeg", "png", "dng", "tif", "tiff", "gif", "bmp", "webp", "raw", "cr2", "nef", "arw"
    ]
    public static let videoExtensions: Set<String> = [
        "mov", "mp4", "m4v", "avi", "mkv", "3gp", "mpg", "mpeg"
    ]

    public static func normalizedExtension(_ value: String) -> String {
        value.lowercased()
    }

    public static func category(for type: String) -> FileCategory {
        let ext = normalizedExtension(type)
        if photoExtensions.contains(ext) { return .photo }
        if videoExtensions.contains(ext) { return .video }
        return .other
    }

    public static func displayType(for type: String) -> String {
        type.isEmpty ? "Без расширения" : type.uppercased()
    }

    public static func isHEIC(_ type: String) -> Bool {
        let ext = normalizedExtension(type)
        return ext == "heic" || ext == "heif"
    }
}
