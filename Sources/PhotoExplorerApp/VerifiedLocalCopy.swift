import CryptoKit
import Darwin
import Foundation
import PhotoExplorerCore

/// Проверяем ту же версию файла, для которой приложение сохранило контрольную сумму.
struct VerifiedLocalCopy: Hashable, Sendable {
    let record: CopyRecord
    private let destination: DestinationLocation

    init?(entry: FileEntry, deviceKey: String?, destination: DestinationLocation?, status: CopyVerification?) {
        guard let deviceKey, let destination, destination.url.isFileURL,
              case .matches(let record) = status,
              record.deviceKey == deviceKey, record.destinationID == destination.destinationID,
              record.sourcePath == entry.path, record.sourceVersion == entry.version,
              !record.targetPath.isRoot, (try? PathComponents(validating: record.targetPath.components)) != nil,
              record.size >= 0, record.sha256.count == 64 else { return nil }
        self.record = record
        self.destination = destination
    }

    func verifiedURL() throws -> URL {
        try read(keepingBytes: false).url
    }

    func verifiedImageData() throws -> Data {
        // При прокрутке не держим в памяти целые RAW большого размера.
        guard record.size <= 64 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
        return try read(keepingBytes: true).bytes
    }

    private func read(keepingBytes: Bool) throws -> (url: URL, bytes: Data) {
        try Task.checkCancellation()
        try DestinationInspector.verify(destination)
        let root = destination.url.resolvingSymlinksInPath()
        let url = root.appendingPathComponent(record.targetPath.string)
        let fd = open(url.path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW_ANY | O_NONBLOCK)
        guard fd >= 0 else { throw CocoaError(.fileReadNoPermission) }
        let file = FileHandle(fileDescriptor: fd, closeOnDealloc: true)
        defer { try? file.close() }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_size == record.size else { throw CocoaError(.fileReadCorruptFile) }
        var hasher = SHA256()
        var bytes = Data()
        var remaining = record.size
        while remaining > 0 {
            try Task.checkCancellation()
            guard let chunk = try file.read(upToCount: Int(min(remaining, 1024 * 1024))), !chunk.isEmpty else {
                throw CocoaError(.fileReadCorruptFile)
            }
            remaining -= Int64(chunk.count)
            hasher.update(data: chunk)
            if keepingBytes { bytes.append(chunk) }
        }
        let digest = hasher.finalize().map { String(format: "%02x", $0) }.joined()
        var current = stat()
        guard digest == record.sha256, lstat(url.path, &current) == 0,
              current.st_dev == info.st_dev, current.st_ino == info.st_ino,
              current.st_size == info.st_size, current.st_mtimespec.tv_sec == info.st_mtimespec.tv_sec,
              current.st_mtimespec.tv_nsec == info.st_mtimespec.tv_nsec else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (url, bytes)
    }
}
