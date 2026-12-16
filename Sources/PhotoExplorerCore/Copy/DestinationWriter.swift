import Foundation
import CryptoKit
import Darwin

public struct WriterConfiguration: Hashable, Sendable {
    public var chunkCommitSize: Int64
    public var readBlockSize: Int
    public var maxConcurrentFiles: Int

    public init(
        chunkCommitSize: Int64 = 64 * 1024 * 1024,
        readBlockSize: Int = 1 * 1024 * 1024,
        maxConcurrentFiles: Int = 1
    ) {
        self.chunkCommitSize = max(1, chunkCommitSize)
        self.readBlockSize = max(4096, readBlockSize)
        self.maxConcurrentFiles = max(1, maxConcurrentFiles)
    }
}

public enum CopyOutcome: Equatable, Sendable {
    case done(sha256: String, bytes: Int64)
    case copiedBefore
    case conflict(String)
    case skipped(String)
    case failed(String)
    case cancelled
}

public enum DestinationWriterError: Error, Equatable, CustomStringConvertible {
    case sourceChanged
    case sourceMissing
    case verificationFailed(String)
    case io(String)
    case unsafe(String)

    public var description: String {
        switch self {
        case .sourceChanged: return "Источник изменился с момента начала передачи."
        case .sourceMissing: return "Источник исчез с телефона."
        case .verificationFailed(let detail): return "Проверка копии не прошла: \(detail)"
        case .io(let detail): return "Ошибка записи: \(detail)"
        case .unsafe(let detail): return "Небезопасная операция с файлом: \(detail)"
        }
    }
}

public final class DestinationWriter: @unchecked Sendable {
    public let destination: DestinationLocation
    public let store: TransferStore
    public let configuration: WriterConfiguration

    public init(
        destination: DestinationLocation,
        store: TransferStore,
        configuration: WriterConfiguration = WriterConfiguration()
    ) {
        self.destination = destination
        self.store = store
        self.configuration = configuration
    }

    public func copy(
        item: inout JobItem,
        from source: DeviceSource,
        progress: @escaping @Sendable (Int64) -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) async throws -> CopyOutcome {
        try DestinationInspector.verify(destination)
        let initialStat = try await source.stat(item.sourcePath)
        guard initialStat.type == item.sourceVersion.type,
              initialStat.size == item.sourceVersion.size,
              initialStat.modified == item.sourceVersion.modified else {
            throw DestinationWriterError.sourceChanged
        }
        let target = destination.url.appendingPathComponent(item.targetRelativePath.string)
        guard let parent = item.targetRelativePath.parent else {
            throw DestinationWriterError.unsafe("пустое имя файла")
        }
        try createDirectories(relative: parent)

        // Итоговый файл уже на месте.
        if fileExists(target.path) {
            if let record = try store.copyRecord(
                deviceKey: item.jobID.isEmpty ? "" : currentDeviceKey(item),
                sourcePath: item.sourcePath,
                version: item.sourceVersion,
                destinationID: destination.destinationID,
                targetPath: item.targetRelativePath
            ) {
                let values = try target.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey])
                if values.isRegularFile == true, Int64(values.fileSize ?? 0) == record.size,
                   let diskHash = try? hashFile(at: target),
                   diskHash == record.sha256,
                   record.sourceVersion == item.sourceVersion {
                    item.state = .copiedBefore
                    try store.updateItem(item)
                    return .copiedBefore
                }
            }
            item.state = .conflict
            item.failureReason = "Имя уже занято другим файлом."
            try store.updateItem(item)
            return .conflict("Имя уже занято другим файлом.")
        }

        var verifiedLength: Int64 = 0
        var partURL: URL
        var chunks: [ChunkRecord] = []
        var canUseReadAt = false

        if let partName = item.partName, item.confirmedLength > 0 {
            partURL = parentURL(relative: parent).appendingPathComponent(partName)
            if let attributes = try? FileManager.default.attributesOfItem(atPath: partURL.path),
               attributes[.type] as? FileAttributeType == .typeRegular,
               Int64((attributes[.size] as? NSNumber)?.int64Value ?? 0) >= item.confirmedLength {
                chunks = try store.chunks(jobID: item.jobID, itemPath: item.sourcePath)
                verifiedLength = try await verifyResume(
                    partURL: partURL,
                    item: &item,
                    chunks: &chunks,
                    source: source
                )
                canUseReadAt = true
            } else {
                try? FileManager.default.removeItem(at: partURL)
                item.partName = nil
                item.confirmedLength = 0
            }
        }

        if item.partName == nil {
            item.partName = ".\(item.targetRelativePath.name).\(UUID().uuidString).part"
            item.confirmedLength = 0
            item.state = .transferring
            try store.updateItem(item)
        }
        partURL = parentURL(relative: parent).appendingPathComponent(item.partName ?? "")

        let descriptor: FileDescriptor
        if fileExists(partURL.path) {
            guard let opened = FileDescriptor(open(partURL.path, O_RDWR | O_NOFOLLOW)) else {
                throw DestinationWriterError.io("не удалось открыть собственную .part")
            }
            descriptor = opened
        } else {
            guard let created = FileDescriptor(open(partURL.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)) else {
                throw DestinationWriterError.io("не удалось создать .part")
            }
            descriptor = created
        }
        let fd = descriptor.value

        // Пересобираем хеш уже подтверждённого начала из файла.
        var hasher = SHA256()
        if verifiedLength > 0 {
            try updateHashFromFile(fd: fd, length: verifiedLength, hasher: &hasher)
        }
        if ftruncate(fd, verifiedLength) != 0 {
            descriptor.close()
            throw DestinationWriterError.io("не удалось обрезать .part")
        }
        guard lseek(fd, verifiedLength, SEEK_SET) >= 0 else {
            descriptor.close()
            throw DestinationWriterError.io("не удалось перейти к позиции")
        }

        var handle: RemoteFileHandle? = try await source.open(item.sourcePath)
        var sequentialOffset: Int64 = 0
        if verifiedLength > 0 {
            if canUseReadAt {
                do {
                    _ = try await handle?.readAt(offset: verifiedLength, limit: 0)
                    sequentialOffset = verifiedLength
                } catch {
                    await handle?.close()
                    handle = try await source.open(item.sourcePath)
                    do {
                        try await skipSequential(handle: handle!, to: verifiedLength)
                        sequentialOffset = verifiedLength
                        canUseReadAt = false
                    } catch {
                        await handle?.close()
                        throw error
                    }
                }
            } else {
                do {
                    try await skipSequential(handle: handle!, to: verifiedLength)
                    sequentialOffset = verifiedLength
                } catch {
                    await handle?.close()
                    throw error
                }
            }
        }

        var written = verifiedLength
        var chunkStart = verifiedLength
        var chunkHasher = SHA256()
        var lastProgress = verifiedLength
        progress(verifiedLength)

        do {
            while true {
                if isCancelled() {
                    try commitChunkIfNeeded(
                        force: true,
                        fd: fd,
                        written: written,
                        chunkStart: &chunkStart,
                        chunkHasher: chunkHasher,
                        item: &item
                    )
                    item.state = .planned
                    try store.updateItem(item)
                    await handle?.close()
                    descriptor.close()
                    return .cancelled
                }

                let block: Data
                if canUseReadAt {
                    block = try await handle!.readAt(offset: written, limit: configuration.readBlockSize)
                } else {
                    let result = try await handle!.read(limit: configuration.readBlockSize)
                    guard result.offset == sequentialOffset else {
                        throw DestinationWriterError.verificationFailed("неверная позиция чтения")
                    }
                    block = result.data
                }
                if block.isEmpty { break }
                if let expected = item.sourceVersion.size > 0 ? item.sourceVersion.size : nil,
                   written + Int64(block.count) > expected {
                    throw DestinationWriterError.verificationFailed("телефон вернул больше байтов, чем размер файла")
                }
                try writeAll(fd: fd, data: block)
                hasher.update(data: block)
                chunkHasher.update(data: block)
                written += Int64(block.count)
                sequentialOffset = written
                if written - max(lastProgress, chunkStart) >= 1 * 1024 * 1024 {
                    progress(written)
                    lastProgress = written
                }
                if written - chunkStart >= configuration.chunkCommitSize {
                    try commitChunk(
                        fd: fd,
                        written: written,
                        chunkStart: &chunkStart,
                        chunkHasher: &chunkHasher,
                        item: &item
                    )
                }
            }

            let endStat = try await source.stat(item.sourcePath)
            guard endStat.size == item.sourceVersion.size,
                  endStat.modified == item.sourceVersion.modified,
                  endStat.type == item.sourceVersion.type else {
                throw DestinationWriterError.sourceChanged
            }
            if item.sourceVersion.size > 0, written != item.sourceVersion.size {
                throw DestinationWriterError.verificationFailed("ранний конец файла")
            }
            if written != chunkStart {
                try commitChunk(
                    fd: fd,
                    written: written,
                    chunkStart: &chunkStart,
                    chunkHasher: &chunkHasher,
                    item: &item
                )
            }
            guard fsync(fd) == 0 else {
                throw DestinationWriterError.io("fsync")
            }
            let inputHash = hasher.finalize().map { String(format: "%02x", $0) }.joined()
            let diskHash = try hashFile(at: partURL)
            guard inputHash == diskHash else {
                throw DestinationWriterError.verificationFailed("SHA-256 принятых данных и .part не совпали")
            }
            item.expectedSHA256 = inputHash
            item.expectedSize = written
            item.confirmedLength = written
            item.state = .finishing
            try store.updateItem(item)
            await handle?.close()
            handle = nil
            descriptor.close()

            let published = try publish(partURL: partURL, targetURL: target)
            guard published else {
                item.state = .conflict
                item.failureReason = "Имя занято в момент завершения."
                try store.updateItem(item)
                return .conflict("Имя занято в момент завершения.")
            }
            guard let deviceKey = itemDeviceKey(item, store: store) else {
                throw DestinationWriterError.io("не найден владелец задания")
            }
            let copy = CopyRecord(
                deviceKey: deviceKey,
                sourcePath: item.sourcePath,
                sourceVersion: item.sourceVersion,
                destinationID: destination.destinationID,
                targetPath: item.targetRelativePath,
                sha256: inputHash,
                size: written
            )
            try store.recordCopy(copy)
            item.state = .done
            item.confirmedLength = written
            try store.updateItem(item)
            try store.clearChunks(jobID: item.jobID, itemPath: item.sourcePath)
            try? FileManager.default.removeItem(at: partURL)
            progress(written)
            return .done(sha256: inputHash, bytes: written)
        } catch {
            await handle?.close()
            descriptor.close()
            if error is CancellationError {
                return .cancelled
            }
            if let deviceError = error as? DeviceSourceError,
               deviceError.pauseReason != .unknown {
                item.state = .planned
                item.failureReason = String(describing: deviceError)
                try? store.updateItem(item)
                throw error
            }
            item.state = .failed
            item.failureReason = String(describing: error)
            try? store.updateItem(item)
            throw error
        }
    }

    // MARK: - Resume

    private func verifyResume(
        partURL: URL,
        item: inout JobItem,
        chunks: inout [ChunkRecord],
        source: DeviceSource
    ) async throws -> Int64 {
        let fd = open(partURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            chunks = []
            return 0
        }
        defer { close(fd) }
        var confirmed: Int64 = 0
        var verified: [ChunkRecord] = []
        for chunk in chunks.sorted(by: { $0.start < $1.start }) {
            guard chunk.start == confirmed, chunk.length > 0 else { break }
            let data = try readFile(fd: fd, offset: chunk.start, length: chunk.length)
            guard data.count == chunk.length else { break }
            let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            guard hash == chunk.sha256 else { break }
            verified.append(chunk)
            confirmed += chunk.length
        }
        chunks = verified
        if confirmed == 0 {
            item.partName = nil
            return 0
        }

        // Сверяем сохранённое начало с текущим источником.
        if (try? await source.hashRange(item.sourcePath, offset: 0, length: 1)) != nil {
            var sourceMatches = true
            for chunk in verified {
                let sourceHash: Data
                do {
                    sourceHash = try await source.hashRange(
                        item.sourcePath,
                        offset: chunk.start,
                        length: chunk.length
                    )
                } catch DeviceSourceError.unsupported {
                    sourceMatches = false
                    break
                }
                let local = try readFile(fd: fd, offset: chunk.start, length: chunk.length)
                let localHash = Data(InsecureSHA1.hash(local))
                if sourceHash != localHash {
                    throw DestinationWriterError.sourceChanged
                }
            }
            if sourceMatches { return confirmed }
        }

        // Запасной способ: читаем начало источника последовательно.
        let handle = try await source.open(item.sourcePath)
        defer { Task { await handle.close() } }
        var offset: Int64 = 0
        for chunk in verified {
            let block = try await handle.read(limit: Int(chunk.length))
            guard block.offset == offset, Int64(block.data.count) == chunk.length else {
                item.partName = nil
                return 0
            }
            let local = try readFile(fd: fd, offset: offset, length: chunk.length)
            guard block.data == local else {
                throw DestinationWriterError.sourceChanged
            }
            offset += chunk.length
        }
        return confirmed
    }

    private func skipSequential(handle: RemoteFileHandle, to length: Int64) async throws {
        var offset: Int64 = 0
        while offset < length {
            let block = try await handle.read(limit: min(1 << 20, Int(length - offset)))
            if block.data.isEmpty { throw DestinationWriterError.sourceChanged }
            offset += Int64(block.data.count)
        }
    }

    // MARK: - Publishing

    private func publish(partURL: URL, targetURL: URL) throws -> Bool {
        try ExclusivePublisher.publish(
            partURL: partURL,
            targetURL: targetURL,
            supportsExclusiveRename: destination.supportsExclusiveRename
        )
    }

    // MARK: - Helpers

    private func itemDeviceKey(_ item: JobItem, store: TransferStore) -> String? {
        try? store.loadJob(id: item.jobID)?.deviceKey
    }

    private func currentDeviceKey(_ item: JobItem) -> String {
        itemDeviceKey(item, store: store) ?? ""
    }

    private func parentURL(relative: PathComponents) -> URL {
        var url = destination.url
        for component in relative.components {
            url.appendPathComponent(component)
        }
        return url
    }

    private func createDirectories(relative: PathComponents) throws {
        var current = destination.url
        for component in relative.components {
            current.appendPathComponent(component)
            if fileExists(current.path) {
                let values = try current.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if values.isSymbolicLink == true {
                    throw DestinationWriterError.unsafe("символическая ссылка в пути назначения")
                }
                if values.isDirectory != true {
                    throw DestinationWriterError.io("на пути назначения лежит файл")
                }
            } else {
                try FileManager.default.createDirectory(
                    at: current,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o755]
                )
            }
        }
    }

    private func fileExists(_ path: String) -> Bool {
        var isDirectory: ObjCBool = false
        return FileManager.default.fileExists(atPath: path, isDirectory: &isDirectory)
    }

    private func writeAll(fd: Int32, data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let count = write(fd, base.advanced(by: offset), raw.count - offset)
                if count <= 0 { throw DestinationWriterError.io("короткая запись") }
                offset += count
            }
        }
    }

    private func readFile(fd: Int32, offset: Int64, length: Int64) throws -> Data {
        var data = Data(count: Int(length))
        let result = data.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return 0 }
            return pread(fd, base, Int(length), off_t(offset))
        }
        guard result == Int(length) else {
            throw DestinationWriterError.io("короткое чтение .part")
        }
        return data
    }

    private func updateHashFromFile(fd: Int32, length: Int64, hasher: inout SHA256) throws {
        var offset: Int64 = 0
        while offset < length {
            let count = Int(min(Int64(1 << 20), length - offset))
            let block = try readFile(fd: fd, offset: offset, length: Int64(count))
            hasher.update(data: block)
            offset += Int64(count)
        }
    }

    private func hashFile(at url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func commitChunkIfNeeded(
        force: Bool,
        fd: Int32,
        written: Int64,
        chunkStart: inout Int64,
        chunkHasher: SHA256,
        item: inout JobItem
    ) throws {
        guard force, written > chunkStart else { return }
        guard fsync(fd) == 0 else { throw DestinationWriterError.io("fsync участка") }
        let data = try readFile(fd: fd, offset: chunkStart, length: written - chunkStart)
        let hash = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let chunk = ChunkRecord(start: chunkStart, length: written - chunkStart, sha256: hash)
        try store.appendChunk(
            jobID: item.jobID,
            itemPath: item.sourcePath,
            chunk: chunk,
            confirmedLength: written
        )
        item.confirmedLength = written
        chunkStart = written
    }

    private func commitChunk(
        fd: Int32,
        written: Int64,
        chunkStart: inout Int64,
        chunkHasher: inout SHA256,
        item: inout JobItem
    ) throws {
        try commitChunkIfNeeded(
            force: true,
            fd: fd,
            written: written,
            chunkStart: &chunkStart,
            chunkHasher: chunkHasher,
            item: &item
        )
        chunkHasher = SHA256()
    }
}
