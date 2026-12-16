import Foundation
import CryptoKit
import SQLite3

public struct MetadataFingerprint: Hashable, Codable, Sendable {
    public var databaseSize: Int64
    public var databaseModified: Date?
    public var walSize: Int64
    public var walModified: Date?
    public var schemaHash: String
    public var algorithmVersion: Int

    public init(
        databaseSize: Int64,
        databaseModified: Date?,
        walSize: Int64,
        walModified: Date?,
        schemaHash: String,
        algorithmVersion: Int
    ) {
        self.databaseSize = databaseSize
        self.databaseModified = databaseModified
        self.walSize = walSize
        self.walModified = walModified
        self.schemaHash = schemaHash
        self.algorithmVersion = algorithmVersion
    }
}

public struct PhotosAssetInfo: Hashable, Sendable {
    public var directory: String
    public var fileName: String
    public var quality: OriginalQuality
    public var screenshot: ScreenshotState
    public var trash: TrashState
    public var livePhotoVideoFile: String?
    public var burstGroupID: String?
    public var hasAdjustment: Bool
    public var sharedAlbum: Bool
    public var stableGroupKey: String

    public var lookupKey: String {
        directory + "/" + fileName
    }
}

public struct PhotosLibrarySnapshot: Sendable {
    public var fingerprint: MetadataFingerprint
    public var assets: [String: PhotosAssetInfo]
    public var schemaSupported: Bool
    public var notes: [String]

    public init(
        fingerprint: MetadataFingerprint,
        assets: [String: PhotosAssetInfo],
        schemaSupported: Bool,
        notes: [String] = []
    ) {
        self.fingerprint = fingerprint
        self.assets = assets
        self.schemaSupported = schemaSupported
        self.notes = notes
    }
}

public enum PhotosLibraryError: Error, Equatable, CustomStringConvertible {
    case unsupportedSchema
    case corrupted(String)
    case missingFile

    public var description: String {
        switch self {
        case .unsupportedSchema: return "Схема медиатеки не подтверждена."
        case .corrupted(let detail): return "Копия медиатеки повреждена: \(detail)"
        case .missingFile: return "Файл медиатеки не найден."
        }
    }
}

/// Разбор подтверждённой схемы Photos.sqlite.
/// Неподтверждённые схемы дают "Неизвестно", а не догадку.
public enum PhotosLibraryReader {
    public static let algorithmVersion = 1
    public static let verifiedKindScreenshot = 10
    public static let verifiedKindVideoRecording = 103

    public static func fingerprint(databaseURL: URL) throws -> MetadataFingerprint {
        let fileManager = FileManager.default
        guard let attributes = try? fileManager.attributesOfItem(atPath: databaseURL.path) else {
            throw PhotosLibraryError.missingFile
        }
        let walURL = URL(fileURLWithPath: databaseURL.path + "-wal")
        let walAttributes = try? fileManager.attributesOfItem(atPath: walURL.path)
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            throw PhotosLibraryError.corrupted("не удалось открыть только для чтения")
        }
        defer { sqlite3_close(handle) }
        let schemaHash = try schemaFingerprint(ReadOnlySQLite(handle: handle))
        return MetadataFingerprint(
            databaseSize: (attributes[.size] as? NSNumber)?.int64Value ?? 0,
            databaseModified: attributes[.modificationDate] as? Date,
            walSize: (walAttributes?[.size] as? NSNumber)?.int64Value ?? 0,
            walModified: walAttributes?[.modificationDate] as? Date,
            schemaHash: schemaHash,
            algorithmVersion: algorithmVersion
        )
    }

    public static func parse(databaseURL: URL) throws -> PhotosLibrarySnapshot {
        let fingerprint = try self.fingerprint(databaseURL: databaseURL)
        // Открываем отдельным read-only соединением, чтобы не менять базу.
        var handle: OpaquePointer?
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_FULLMUTEX
        guard sqlite3_open_v2(databaseURL.path, &handle, flags, nil) == SQLITE_OK, let handle else {
            throw PhotosLibraryError.corrupted("не удалось открыть только для чтения")
        }
        defer { sqlite3_close(handle) }
        let readOnly = ReadOnlySQLite(handle: handle)
        guard try readOnly.hasTable("ZASSET"), try readOnly.hasTable("ZINTERNALRESOURCE") else {
            return PhotosLibrarySnapshot(
                fingerprint: fingerprint,
                assets: [:],
                schemaSupported: false,
                notes: ["Схема медиатеки не подтверждена."]
            )
        }
        let assetColumns = try readOnly.columns(of: "ZASSET")
        guard assetColumns.isSuperset(of: ["Z_PK", "ZDIRECTORY", "ZFILENAME", "ZKINDSUBTYPE", "ZTRASHEDSTATE"]) else {
            return PhotosLibrarySnapshot(
                fingerprint: fingerprint,
                assets: [:],
                schemaSupported: false,
                notes: ["В схеме медиатеки нет нужных столбцов."]
            )
        }
        let resourceColumns = try readOnly.columns(of: "ZINTERNALRESOURCE")
        guard resourceColumns.isSuperset(of: ["ZASSET", "ZLOCALAVAILABILITY"]) else {
            return PhotosLibrarySnapshot(
                fingerprint: fingerprint,
                assets: [:],
                schemaSupported: false,
                notes: ["В схеме ресурсов медиатеки нет нужных столбцов."]
            )
        }

        let burstColumn = assetColumns.contains("ZBURSTUUID") ? "ZBURSTUUID" : nil
        let assetsSQL = """
        SELECT Z_PK, ZDIRECTORY, ZFILENAME, ZKINDSUBTYPE, ZTRASHEDSTATE\(burstColumn.map { ", \($0)" } ?? "")
        FROM ZASSET;
        """
        struct AssetRow {
            var pk: Int64
            var directory: String
            var fileName: String
            var kindSubtype: Int64?
            var trashed: Int64?
            var burstUUID: String?
        }
        let rows: [AssetRow] = try readOnly.query(assetsSQL) { row in
            AssetRow(
                pk: row.int(0) ?? 0,
                directory: row.text(1) ?? "",
                fileName: row.text(2) ?? "",
                kindSubtype: row.int(3),
                trashed: row.int(4),
                burstUUID: burstColumn != nil ? row.text(5) : nil
            )
        }
        let resourceSQL = """
        SELECT ZASSET, ZLOCALAVAILABILITY,
               \(resourceColumns.contains("ZUNIFORMTYPEIDENTIFIER") ? "ZUNIFORMTYPEIDENTIFIER" : "NULL"),
               \(resourceColumns.contains("ZSOURCEFILENAME") ? "ZSOURCEFILENAME" : "NULL"),
               \(resourceColumns.contains("ZRESOURCETYPE") ? "ZRESOURCETYPE" : "NULL"),
               \(resourceColumns.contains("ZDATASTORESUBTYPE") ? "ZDATASTORESUBTYPE" : "NULL")
        FROM ZINTERNALRESOURCE;
        """
        struct ResourceRow {
            var assetPK: Int64
            var localAvailability: Int64?
            var uti: String?
            var sourceFileName: String?
            var resourceType: Int64?
            var dataStoreSubtype: Int64?
        }
        let resources: [ResourceRow] = try readOnly.query(resourceSQL) { row in
            ResourceRow(
                assetPK: row.int(0) ?? 0,
                localAvailability: row.int(1),
                uti: row.text(2),
                sourceFileName: row.text(3),
                resourceType: row.int(4),
                dataStoreSubtype: row.int(5)
            )
        }
        var resourcesByAsset: [Int64: [ResourceRow]] = [:]
        for resource in resources {
            resourcesByAsset[resource.assetPK, default: []].append(resource)
        }

        var parsed: [String: PhotosAssetInfo] = [:]
        for row in rows where !row.directory.isEmpty && !row.fileName.isEmpty {
            let normalizedDirectory = Self.normalizeDirectory(row.directory)
            let key = normalizedDirectory + "/" + row.fileName
            let assetResources = resourcesByAsset[row.pk] ?? []
            let photoResources = assetResources.filter { resource in
                if let uti = resource.uti {
                    return uti.contains("jpeg") || uti.contains("heic") || uti.contains("heif") || uti.contains("png") || uti.contains("raw")
                }
                return resource.resourceType == nil || resource.resourceType == 0
            }
            let videoResources = assetResources.filter { resource in
                if let uti = resource.uti { return uti.contains("quicktime") || uti.contains("movie") || uti.contains("mp4") }
                return resource.resourceType == 1
            }
            let photoOriginal = photoResources.contains { resource in
                (resource.localAvailability ?? 0) >= 1 && (resource.dataStoreSubtype ?? 0) <= 1
            }
            let photoReduced = photoResources.contains { resource in
                (resource.localAvailability ?? 0) == 0
                    && ((resource.dataStoreSubtype ?? 0) >= 2 || resource.resourceType == 2)
            }
            let quality: OriginalQuality
            if photoOriginal && !photoReduced {
                quality = .original
            } else if photoReduced && !photoOriginal {
                quality = .reduced
            } else {
                quality = .unknown
            }
            let screenshot: ScreenshotState
            switch row.kindSubtype {
            case Int64(verifiedKindScreenshot): screenshot = .yes
            case Int64(verifiedKindVideoRecording): screenshot = .no
            case nil: screenshot = .unknown
            default: screenshot = .unknown
            }
            let trash: TrashState
            switch row.trashed {
            case 1: trash = .recent
            case 0: trash = .normal
            default: trash = .unknown
            }
            let liveVideo = videoResources.compactMap(\.sourceFileName).first { name in
                name.uppercased().hasSuffix(".MOV")
            }
            let groupBase = normalizedDirectory + "|" + row.fileName + "|" + String(row.pk)
            let groupKey = Self.stableKey(groupBase)
            let hasAdjustment = assetResources.contains { resource in
                (resource.uti?.contains("adjustment") ?? false) || resource.resourceType == 3
            }
            parsed[key] = PhotosAssetInfo(
                directory: normalizedDirectory,
                fileName: row.fileName,
                quality: quality,
                screenshot: screenshot,
                trash: trash,
                livePhotoVideoFile: liveVideo,
                burstGroupID: row.burstUUID.flatMap { $0.isEmpty ? nil : $0 },
                hasAdjustment: hasAdjustment,
                sharedAlbum: false,
                stableGroupKey: groupKey
            )
        }
        return PhotosLibrarySnapshot(
            fingerprint: fingerprint,
            assets: parsed,
            schemaSupported: true
        )
    }

    public static func normalizeDirectory(_ directory: String) -> String {
        var components = directory
            .replacingOccurrences(of: "\\", with: "/")
            .split(separator: "/", omittingEmptySubsequences: true)
            .map(String.init)
        if components.first?.uppercased() == "DCIM" {
            components.removeFirst()
        }
        return components.joined(separator: "/")
    }

    public static func stableKey(_ value: String) -> String {
        let digest = SHA256.hash(data: Data(value.utf8))
        return digest.prefix(8).map { String(format: "%02X", $0) }.joined()
    }

    static func schemaFingerprint(_ db: ReadOnlySQLite) throws -> String {
        let tables = try db.query(
            "SELECT name FROM sqlite_master WHERE type = 'table' ORDER BY name;"
        ) { $0.text(0) ?? "" }
        var parts: [String] = []
        for table in tables where table == "ZASSET" || table == "ZINTERNALRESOURCE" || table == "ZADDITIONALASSETATTRIBUTES" {
            let columns = try db.query("PRAGMA table_info(\(table));") { $0.text(1) ?? "" }.sorted()
            parts.append(table + ":" + columns.joined(separator: ","))
        }
        return stableKey(parts.joined(separator: ";"))
    }
}

final class ReadOnlySQLite {
    let handle: OpaquePointer

    init(handle: OpaquePointer) {
        self.handle = handle
    }

    func hasTable(_ name: String) throws -> Bool {
        try query("SELECT name FROM sqlite_master WHERE type = 'table' AND name = ?;", bind: [.text(name)]) { row in
            row.text(0)
        }.isEmpty == false
    }

    func columns(of table: String) throws -> Set<String> {
        Set(try query("PRAGMA table_info(\(table));") { $0.text(1) ?? "" })
    }

    func query<T>(_ sql: String, bind: [SQLiteValue] = [], map: (SQLiteRow) throws -> T) throws -> [T] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(handle, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw PhotosLibraryError.corrupted(String(cString: sqlite3_errmsg(handle)))
        }
        defer { sqlite3_finalize(statement) }
        for (index, value) in bind.enumerated() {
            let position = Int32(index + 1)
            switch value {
            case .null: sqlite3_bind_null(statement, position)
            case .int(let number): sqlite3_bind_int64(statement, position, number)
            case .double(let number): sqlite3_bind_double(statement, position, number)
            case .text(let text):
                sqlite3_bind_text(statement, position, text, Int32(text.utf8.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            case .blob(let data):
                data.withUnsafeBytes { buffer in
                    sqlite3_bind_blob(statement, position, buffer.baseAddress, Int32(buffer.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
            }
        }
        var result: [T] = []
        while true {
            let step = sqlite3_step(statement)
            if step == SQLITE_ROW {
                result.append(try map(SQLiteRow(statement: statement)))
            } else if step == SQLITE_DONE {
                break
            } else {
                throw PhotosLibraryError.corrupted(String(cString: sqlite3_errmsg(handle)))
            }
        }
        return result
    }
}
