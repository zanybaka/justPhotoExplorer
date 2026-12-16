import CryptoKit
import Foundation

public enum MetadataServiceError: Error, Equatable, CustomStringConvertible {
    case unavailable
    case changedDuringCopy
    case integrityFailed(String)

    public var description: String {
        switch self {
        case .unavailable: return "Метаданные медиатеки недоступны."
        case .changedDuringCopy: return "Медиатека изменилась во время чтения."
        case .integrityFailed(let detail): return "Проверка копии медиатеки не прошла: \(detail)"
        }
    }
}

/// Копирует Photos.sqlite и журнал во временный закрытый каталог,
/// проверяет неизменность и разбирает подтверждённую схему.
public actor MetadataService {
    private let tempRoot: URL
    private var sessionDirectory: URL?
    private let chunkSize = 1 << 20

    public init(tempRoot: URL? = nil) {
        if let tempRoot {
            self.tempRoot = tempRoot
        } else {
            let base = FileManager.default.temporaryDirectory
                .appendingPathComponent("justPhotoExplorer-metadata", isDirectory: true)
            self.tempRoot = base
        }
    }

    private struct LibraryState: Equatable {
        let main: RemoteFile
        let wal: RemoteFile?

        init(device: DeviceSource) async throws {
            guard let main = try await device.statMetadata(.main) else {
                throw MetadataServiceError.unavailable
            }
            self.main = main
            wal = try await device.statMetadata(.wal)
        }

        // Время берём с телефона. У временной копии на Mac оно каждый раз новое.
        var generation: Int {
            func stamp(_ file: RemoteFile) -> String? {
                guard let size = file.size, size >= 0,
                      let seconds = file.modified?.timeIntervalSince1970,
                      seconds.isFinite, seconds > 0 else { return nil }
                return "\(size):\(seconds.bitPattern)"
            }
            guard let database = stamp(main) else { return 0 }
            var journal = "absent"
            if let wal {
                guard let value = stamp(wal) else { return 0 }
                journal = value
            }
            let key = "\(PhotosLibraryReader.algorithmVersion):\(database):\(journal)"
            let digest = SHA256.hash(data: Data(key.utf8))
            let prefix = digest.prefix(8).reduce(UInt64(0)) { ($0 << 8) | UInt64($1) }
            // В старых каталогах 0 и 1 обозначали отсутствие и наличие пометок.
            return max(2, Int(prefix & UInt64(Int.max)))
        }
    }

    public func refresh(device: DeviceSource) async throws -> PhotosLibrarySnapshot {
        let state = try await LibraryState(device: device)
        return try await readSnapshot(device: device, initial: state, retries: 0).snapshot
    }

    /// nil подтверждает совпадение с сохранённым поколением этого iPhone.
    /// При неизвестном времени изменения поколение 0 запрещает повторное использование.
    public func refreshIfChanged(
        device: DeviceSource,
        cachedGeneration: Int?
    ) async throws -> (snapshot: PhotosLibrarySnapshot, generation: Int)? {
        var state = try await LibraryState(device: device)
        if let cachedGeneration, cachedGeneration > 1, cachedGeneration == state.generation {
            // Основной файл и WAL запрашиваем отдельно. Между запросами возможна запись.
            let confirmed = try await LibraryState(device: device)
            if state == confirmed { return nil }
            state = confirmed
        }
        return try await readSnapshot(device: device, initial: state, retries: 2)
    }

    private func readSnapshot(
        device: DeviceSource, initial: LibraryState, retries: Int
    ) async throws -> (snapshot: PhotosLibrarySnapshot, generation: Int) {
        try Task.checkCancellation()
        let fileManager = FileManager.default
        try? fileManager.removeItem(at: tempRoot)
        try fileManager.createDirectory(
            at: tempRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let session = tempRoot.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(
            at: session,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        sessionDirectory = session
        defer {
            try? fileManager.removeItem(at: session)
            if sessionDirectory == session { sessionDirectory = nil }
        }

        let mainURL = session.appendingPathComponent("Photos.sqlite")
        let walURL = session.appendingPathComponent("Photos.sqlite-wal")
        let state = try await copyStablePair(device: device, initial: initial, retries: retries,
                                             mainURL: mainURL, walURL: walURL)
        try Task.checkCancellation()
        let snapshot: PhotosLibrarySnapshot
        do {
            snapshot = try PhotosLibraryReader.parse(databaseURL: mainURL)
        } catch {
            throw MetadataServiceError.integrityFailed(String(describing: error))
        }
        if let expectedSize = state.main.size, snapshot.fingerprint.databaseSize != expectedSize {
            throw MetadataServiceError.changedDuringCopy
        }
        return (snapshot, snapshot.schemaSupported ? state.generation : 0)
    }

    private func copyStablePair(
        device: DeviceSource, initial: LibraryState, retries: Int, mainURL: URL, walURL: URL
    ) async throws -> LibraryState {
        var state = initial
        var reusableMain: RemoteFile?
        for attempt in 0...retries {
            if attempt > 0 {
                try await Task.sleep(for: .milliseconds(500 * attempt))
                state = try await LibraryState(device: device)
                // Журнал мог исчезнуть после переноса изменений в основную базу.
                if FileManager.default.fileExists(atPath: walURL.path) {
                    try FileManager.default.removeItem(at: walURL)
                }
            }
            try Task.checkCancellation()
            do {
                if reusableMain != state.main || state.generation == 0 {
                    reusableMain = nil
                    try await copy(kind: .main, expectedSize: state.main.size, to: mainURL, device: device)
                }
                if let wal = state.wal {
                    do {
                        try await copy(kind: .wal, expectedSize: wal.size, to: walURL, device: device)
                    } catch DeviceSourceError.missing {
                        throw MetadataServiceError.changedDuringCopy
                    }
                }
                let confirmed = try await LibraryState(device: device)
                if confirmed == state { return state }
                // Пока SQLite не открывала копию, при смене только WAL можно сохранить
                // полностью прочитанную базу с проверенными размером и временем.
                reusableMain = confirmed.main == state.main && state.generation > 1 ? state.main : nil
                throw MetadataServiceError.changedDuringCopy
            } catch MetadataServiceError.changedDuringCopy where attempt < retries {
                continue
            }
        }
        throw MetadataServiceError.changedDuringCopy
    }

    public func cleanup() {
        if let sessionDirectory {
            try? FileManager.default.removeItem(at: sessionDirectory)
        }
        try? FileManager.default.removeItem(at: tempRoot)
        sessionDirectory = nil
    }

    private func copy(
        kind: MetadataKind,
        expectedSize: Int64?,
        to url: URL,
        device: DeviceSource
    ) async throws {
        try Task.checkCancellation()
        let handle = try await device.openMetadata(kind)
        defer { Task { await handle.close() } }
        FileManager.default.createFile(
            atPath: url.path,
            contents: nil,
            attributes: [.posixPermissions: 0o600]
        )
        guard let stream = OutputStream(url: url, append: false) else {
            throw MetadataServiceError.integrityFailed("не удалось создать временный файл")
        }
        stream.open()
        defer { stream.close() }
        var written: Int64 = 0
        while true {
            try Task.checkCancellation()
            let block = try await handle.read(limit: chunkSize)
            if block.data.isEmpty { break }
            let data = block.data
            try data.withUnsafeBytes { raw -> Void in
                guard let base = raw.baseAddress else { return }
                var offset = 0
                while offset < raw.count {
                    let result = stream.write(
                        base.advanced(by: offset).assumingMemoryBound(to: UInt8.self),
                        maxLength: raw.count - offset
                    )
                    if result <= 0 {
                        throw MetadataServiceError.integrityFailed("запись временного файла")
                    }
                    offset += result
                }
            }
            written += Int64(data.count)
            if let expectedSize, written > expectedSize {
                throw MetadataServiceError.changedDuringCopy
            }
        }
        if let expectedSize, written != expectedSize {
            throw MetadataServiceError.changedDuringCopy
        }
    }
}
