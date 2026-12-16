import Foundation
import CoreServices

public enum DestinationError: Error, Equatable, CustomStringConvertible {
    case unavailable
    case volumeMismatch
    case readOnly
    case notADirectory
    case permissionDenied
    case bookmarkInvalid
    case unsafePath(String)
    case noSpace(required: Int64, available: Int64)

    public var description: String {
        switch self {
        case .unavailable: return "Диск назначения недоступен."
        case .volumeMismatch: return "Подключён другой диск с тем же именем."
        case .readOnly: return "Диск назначения закрыт для записи."
        case .notADirectory: return "Папка назначения больше не существует."
        case .permissionDenied: return "Нет прав на запись в папку назначения."
        case .bookmarkInvalid: return "Ссылка на папку назначения устарела."
        case .unsafePath(let detail): return "Небезопасный путь назначения: \(detail)"
        case .noSpace(let required, let available):
            return "На диске назначения нужно \(ByteCount.string(required)), доступно \(ByteCount.string(available))."
        }
    }

    public var pauseReason: PauseReason {
        switch self {
        case .unavailable, .bookmarkInvalid, .notADirectory: return .diskUnavailable
        case .volumeMismatch: return .diskUnavailable
        case .readOnly: return .diskReadOnly
        case .permissionDenied: return .permissionDenied
        case .noSpace: return .diskFull
        case .unsafePath: return .permissionDenied
        }
    }
}

public struct DestinationLocation: Hashable, Sendable {
    public var destinationID: String
    public var url: URL
    public var bookmark: Data?
    public var volumeUUID: String?
    public var folderID: String?
    public var supportsExclusiveRename: Bool
    public var isCaseSensitive: Bool
    public var isSolidState: Bool
    public var isReadOnly: Bool
    public var availableBytes: Int64?
    public var fileSystemName: String?

    public init(
        destinationID: String,
        url: URL,
        bookmark: Data? = nil,
        volumeUUID: String?,
        folderID: String?,
        supportsExclusiveRename: Bool,
        isCaseSensitive: Bool,
        isSolidState: Bool,
        isReadOnly: Bool,
        availableBytes: Int64?,
        fileSystemName: String? = nil
    ) {
        self.destinationID = destinationID
        self.url = url
        self.bookmark = bookmark
        self.volumeUUID = volumeUUID
        self.folderID = folderID
        self.supportsExclusiveRename = supportsExclusiveRename
        self.isCaseSensitive = isCaseSensitive
        self.isSolidState = isSolidState
        self.isReadOnly = isReadOnly
        self.availableBytes = availableBytes
        self.fileSystemName = fileSystemName
    }

    public var record: DestinationRecord {
        DestinationRecord(
            destinationID: destinationID,
            bookmark: bookmark,
            volumeUUID: volumeUUID,
            folderID: folderID,
            lastPath: url.path,
            createdAt: Date()
        )
    }
}

public enum ByteCount {
    public static func string(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        formatter.allowedUnits = [.useKB, .useMB, .useGB, .useTB]
        formatter.includesUnit = true
        formatter.isAdaptive = true
        return formatter.string(fromByteCount: bytes)
    }
}

public enum DestinationInspector {
    public static func inspect(url: URL, destinationID: String, bookmark: Data? = nil) throws -> DestinationLocation {
        let values = try url.resourceValues(forKeys: [
            .isDirectoryKey,
            .isReadableKey,
            .isWritableKey,
            .volumeUUIDStringKey,
            .volumeIsReadOnlyKey,
            .volumeAvailableCapacityForImportantUsageKey,
            .volumeSupportsExclusiveRenamingKey,
            .volumeSupportsCaseSensitiveNamesKey,
            .volumeIsLocalKey
        ])
        guard values.isDirectory == true else { throw DestinationError.notADirectory }
        if values.volumeIsReadOnly == true || values.isWritable == false {
            throw DestinationError.readOnly
        }
        let volumeURL = url
        let volumeValues = try? volumeURL.resourceValues(forKeys: [
            .volumeSupportsExclusiveRenamingKey,
            .volumeSupportsCaseSensitiveNamesKey,
            .volumeAvailableCapacityForImportantUsageKey
        ])
        let folderID = try? url.resourceValues(forKeys: [.fileResourceIdentifierKey]).fileResourceIdentifier
        let note = noteForSolidState(url: url)
        return DestinationLocation(
            destinationID: destinationID,
            url: url,
            bookmark: bookmark,
            volumeUUID: values.volumeUUIDString,
            folderID: folderID.map { String(describing: $0) },
            supportsExclusiveRename: volumeValues?.volumeSupportsExclusiveRenaming == true,
            isCaseSensitive: volumeValues?.volumeSupportsCaseSensitiveNames == true,
            isSolidState: note,
            isReadOnly: values.volumeIsReadOnly == true,
            availableBytes: volumeValues?.volumeAvailableCapacityForImportantUsage,
            fileSystemName: fileSystemName(url: url)
        )
    }

    public static func verify(_ destination: DestinationLocation) throws {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: destination.url.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw DestinationError.notADirectory
        }
        let values = try? destination.url.resourceValues(forKeys: [
            .volumeUUIDStringKey,
            .volumeIsReadOnlyKey,
            .isWritableKey
        ])
        if let expected = destination.volumeUUID,
           let actual = values?.volumeUUIDString,
           expected != actual {
            throw DestinationError.volumeMismatch
        }
        if values?.volumeIsReadOnly == true || values?.isWritable == false {
            throw DestinationError.readOnly
        }
    }

    public static func resolveBookmark(_ data: Data) throws -> (URL, Bool) {
        var stale = false
        do {
            let url = try URL(
                resolvingBookmarkData: data,
                options: [.withSecurityScope],
                relativeTo: nil,
                bookmarkDataIsStale: &stale
            )
            return (url, stale)
        } catch {
            throw DestinationError.bookmarkInvalid
        }
    }

    public static func makeBookmark(for url: URL) throws -> Data {
        do {
            return try url.bookmarkData(
                options: [.withSecurityScope],
                includingResourceValuesForKeys: [
                    .volumeUUIDStringKey,
                    .fileResourceIdentifierKey
                ],
                relativeTo: nil
            )
        } catch {
            throw DestinationError.bookmarkInvalid
        }
    }

    public static func existingFileStatus(
        destination: DestinationLocation,
        target: PathComponents,
        expected: CopyRecord?
    ) throws -> CopyVerification {
        guard try pathExistsInside(destination: destination, relative: target) else {
            return .missing
        }
        let url = destination.url.appendingPathComponent(target.string)
        let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey, .contentModificationDateKey])
        guard values?.isRegularFile == true else { return .conflict }
        guard let expected else { return .conflict }
        if let size = values?.fileSize, Int64(size) != expected.size {
            return .modified
        }
        return .matches(expected)
    }

    public static func pathExistsInside(destination: DestinationLocation, relative: PathComponents) throws -> Bool {
        var current = destination.url
        for component in relative.components {
            current.appendPathComponent(component)
            let values = try? current.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
            if values?.isSymbolicLink == true {
                throw DestinationError.unsafePath("символическая ссылка в пути")
            }
            if !FileManager.default.fileExists(atPath: current.path) {
                return false
            }
        }
        return true
    }

    static func fileSystemName(url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.volumeLocalizedFormatDescriptionKey]) else {
            return nil
        }
        return values.volumeLocalizedFormatDescription
    }

    static func noteForSolidState(url: URL) -> Bool {
        guard let values = try? url.resourceValues(forKeys: [.volumeIsInternalKey]) else {
            return false
        }
        return values.volumeIsInternal == true
    }
}

public enum CopyVerification: Equatable, Sendable {
    case missing
    case conflict
    case modified
    case jpeg
    case matches(CopyRecord)

    public var title: String {
        switch self {
        case .missing: return "Нет в папке"
        case .conflict: return "Конфликт имён"
        case .modified: return "Копия изменена"
        case .jpeg: return "JPEG"
        case .matches: return "Скопировано"
        }
    }
}
