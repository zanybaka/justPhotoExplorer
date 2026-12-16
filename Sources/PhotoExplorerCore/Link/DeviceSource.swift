import Foundation

public struct RemoteFile: Hashable, Sendable {
    public var path: PathComponents
    public var type: String
    public var size: Int64?
    public var modified: Date?
    public var isDirectory: Bool

    public init(
        path: PathComponents,
        type: String? = nil,
        size: Int64?,
        modified: Date?,
        isDirectory: Bool = false
    ) {
        self.path = path
        self.type = type ?? FileEntry.extensionOf(path.name)
        self.size = size
        self.modified = modified
        self.isDirectory = isDirectory
    }

    public var version: SourceVersion {
        SourceVersion(type: type, size: size ?? 0, modified: modified)
    }

    public var entry: FileEntry {
        FileEntry(
            path: path,
            type: type,
            size: size,
            modified: modified
        )
    }
}

public enum MetadataKind: String, Codable, Sendable {
    case main
    case wal
}

public protocol RemoteFileHandle: AnyObject, Sendable {
    var path: PathComponents { get }
    var size: Int64 { get }
    func read(limit: Int) async throws -> (data: Data, offset: Int64)
    func readAt(offset: Int64, limit: Int) async throws -> Data
    func close() async
}

public protocol DeviceSource: Sendable {
    func list(_ path: PathComponents) async throws -> [RemoteFile]
    /// Есть ли в папке хотя бы одна обычная запись. Не читает содержимое файлов.
    func hasEntries(_ path: PathComponents) async throws -> Bool
    func stat(_ path: PathComponents) async throws -> RemoteFile
    func open(_ path: PathComponents) async throws -> RemoteFileHandle
    /// SHA-1 участка, вычисленный на телефоне. Может не поддерживаться.
    func hashRange(_ path: PathComponents, offset: Int64, length: Int64) async throws -> Data
    func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile?
    func openMetadata(_ kind: MetadataKind) async throws -> RemoteFileHandle
}

public extension DeviceSource {
    func hasEntries(_ path: PathComponents) async throws -> Bool {
        let entries = try await list(path)
        return entries.contains { !$0.path.name.hasPrefix(".") }
    }
}

public enum DeviceSourceError: Error, Equatable, CustomStringConvertible {
    case locked
    case trustPending
    case denied
    case disconnected
    case missing
    case readFailed(String)
    case unsupported
    case timeout
    case protocolFailure(String)

    public var description: String {
        switch self {
        case .locked: return "iPhone заблокирован."
        case .trustPending: return "Ожидается подтверждение доверия на iPhone."
        case .denied: return "Доступ к iPhone запрещён."
        case .disconnected: return "Связь с iPhone прервана."
        case .missing: return "Файл или папка не найдены на iPhone."
        case .readFailed(let detail): return "Не удалось прочитать данные с iPhone: \(detail)"
        case .unsupported: return "Телефон не поддерживает операцию."
        case .timeout: return "iPhone не ответил вовремя."
        case .protocolFailure(let detail): return "Ошибка протокола связи: \(detail)"
        }
    }

    public var pauseReason: PauseReason {
        switch self {
        case .locked: return .deviceLocked
        case .trustPending: return .trustLost
        case .denied: return .permissionDenied
        case .disconnected, .timeout, .protocolFailure: return .disconnected
        case .missing: return .sourceChanged
        case .readFailed, .unsupported: return .unknown
        }
    }
}

/// Источник для тестов и предварительного просмотра без телефона.
public actor InMemoryDeviceSource: DeviceSource {
    public struct StoredFile: Sendable {
        public var path: PathComponents
        public var type: String
        public var size: Int64?
        public var modified: Date?
        public var data: Data?
        public var isDirectory: Bool
    }

    private var files: [String: StoredFile] = [:]
    private var metadata: [MetadataKind: StoredFile] = [:]
    public var listCalls: [String] = []
    public var readCalls: Int = 0
    public var metadataReads: Int = 0
    public var supportedHashRange = true
    public var failure: DeviceSourceError?

    public init() {}

    public func add(_ file: StoredFile) {
        files[file.path.storageKey] = file
    }

    public func addFile(
        _ path: PathComponents,
        data: Data,
        type: String? = nil,
        modified: Date? = nil
    ) {
        add(StoredFile(
            path: path,
            type: type ?? FileEntry.extensionOf(path.name),
            size: Int64(data.count),
            modified: modified,
            data: data,
            isDirectory: false
        ))
    }

    public func addDirectory(_ path: PathComponents) {
        add(StoredFile(path: path, type: "", size: nil, modified: nil, data: nil, isDirectory: true))
    }

    public func setMetadata(_ kind: MetadataKind, data: Data, modified: Date? = nil, present: Bool = true) {
        if present {
            metadata[kind] = StoredFile(
                path: PathComponents(unchecked: [kind.rawValue]),
                type: "sqlite",
                size: Int64(data.count),
                modified: modified,
                data: data,
                isDirectory: false
            )
        } else {
            metadata[kind] = nil
        }
    }

    public func setFailure(_ failure: DeviceSourceError?) {
        self.failure = failure
    }

    public func hasEntries(_ path: PathComponents) async throws -> Bool {
        if let failure { throw failure }
        return files.values.contains { $0.path.parent == path && !FolderVisibility.isServiceName($0.path.name) }
    }

    public func list(_ path: PathComponents) async throws -> [RemoteFile] {
        if let failure { throw failure }
        listCalls.append(path.storageKey)
        let prefix = path.storageKey.isEmpty ? "" : path.storageKey + "/"
        var result: [RemoteFile] = []
        for file in files.values {
            guard let parent = file.path.parent, parent == path else { continue }
            _ = prefix
            result.append(RemoteFile(
                path: file.path,
                type: file.type,
                size: file.size,
                modified: file.modified,
                isDirectory: file.isDirectory
            ))
        }
        return result.sorted { $0.path < $1.path }
    }

    public func stat(_ path: PathComponents) async throws -> RemoteFile {
        if let failure { throw failure }
        guard let file = files[path.storageKey] else { throw DeviceSourceError.missing }
        return RemoteFile(
            path: file.path,
            type: file.type,
            size: file.size,
            modified: file.modified,
            isDirectory: file.isDirectory
        )
    }

    public func open(_ path: PathComponents) async throws -> RemoteFileHandle {
        if let failure { throw failure }
        guard let file = files[path.storageKey], let data = file.data else {
            throw DeviceSourceError.missing
        }
        return InMemoryHandle(path: path, data: data, source: self)
    }

    public func hashRange(_ path: PathComponents, offset: Int64, length: Int64) async throws -> Data {
        if let failure { throw failure }
        guard supportedHashRange else { throw DeviceSourceError.unsupported }
        guard let file = files[path.storageKey], let data = file.data else {
            throw DeviceSourceError.missing
        }
        let start = Int(offset)
        let end = min(data.count, start + Int(length))
        guard start >= 0, start <= end else { throw DeviceSourceError.readFailed("неверный диапазон") }
        return Data(InsecureSHA1.hash(Data(data[start..<end])))
    }

    public func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile? {
        if let failure { throw failure }
        guard let file = metadata[kind] else { return nil }
        return RemoteFile(path: file.path, type: file.type, size: file.size, modified: file.modified)
    }

    public func openMetadata(_ kind: MetadataKind) async throws -> RemoteFileHandle {
        if let failure { throw failure }
        guard let file = metadata[kind], let data = file.data else {
            throw DeviceSourceError.missing
        }
        metadataReads += 1
        return InMemoryHandle(path: file.path, data: data, source: self)
    }

    func recordRead() {
        readCalls += 1
    }
}

final class InMemoryHandle: RemoteFileHandle, @unchecked Sendable {
    let path: PathComponents
    let data: Data
    private var position: Int = 0
    private weak var source: InMemoryDeviceSource?

    init(path: PathComponents, data: Data, source: InMemoryDeviceSource) {
        self.path = path
        self.data = data
        self.source = source
    }

    var size: Int64 { Int64(data.count) }

    func read(limit: Int) async throws -> (data: Data, offset: Int64) {
        let start = position
        let end = min(data.count, start + max(0, limit))
        guard start <= end else { throw DeviceSourceError.readFailed("позиция за концом") }
        position = end
        await source?.recordRead()
        return (Data(data[start..<end]), Int64(start))
    }

    func readAt(offset: Int64, limit: Int) async throws -> Data {
        guard offset >= 0, offset <= Int64(data.count) else {
            throw DeviceSourceError.readFailed("неверное смещение")
        }
        let start = Int(offset)
        let end = min(data.count, start + max(0, limit))
        await source?.recordRead()
        return Data(data[start..<end])
    }

    func close() async {}
}

/// SHA-1 нужен только для сверки сохранённого начала через AFC.
enum InsecureSHA1 {
    static func hash(_ data: Data) -> [UInt8] {
        var h: [UInt32] = [0x67452301, 0xEFCDAB89, 0x98BADCFE, 0x10325476, 0xC3D2E1F0]
        var message = [UInt8](data)
        let bitLength = UInt64(message.count) * 8
        message.append(0x80)
        while message.count % 64 != 56 { message.append(0) }
        for shift in stride(from: 56, through: 0, by: -8) {
            message.append(UInt8((bitLength >> UInt64(shift)) & 0xFF))
        }
        for chunkStart in stride(from: 0, to: message.count, by: 64) {
            var w = [UInt32](repeating: 0, count: 80)
            for index in 0..<16 {
                let base = chunkStart + index * 4
                w[index] = (UInt32(message[base]) << 24)
                    | (UInt32(message[base + 1]) << 16)
                    | (UInt32(message[base + 2]) << 8)
                    | UInt32(message[base + 3])
            }
            for index in 16..<80 {
                w[index] = rotateLeft(w[index - 3] ^ w[index - 8] ^ w[index - 14] ^ w[index - 16], by: 1)
            }
            var a = h[0], b = h[1], c = h[2], d = h[3], e = h[4]
            for index in 0..<80 {
                let f: UInt32
                let k: UInt32
                switch index {
                case 0..<20:
                    f = (b & c) | ((~b) & d)
                    k = 0x5A827999
                case 20..<40:
                    f = b ^ c ^ d
                    k = 0x6ED9EBA1
                case 40..<60:
                    f = (b & c) | (b & d) | (c & d)
                    k = 0x8F1BBCDC
                default:
                    f = b ^ c ^ d
                    k = 0xCA62C1D6
                }
                let temp = rotateLeft(a, by: 5) &+ f &+ e &+ k &+ w[index]
                e = d
                d = c
                c = rotateLeft(b, by: 30)
                b = a
                a = temp
            }
            h[0] = h[0] &+ a
            h[1] = h[1] &+ b
            h[2] = h[2] &+ c
            h[3] = h[3] &+ d
            h[4] = h[4] &+ e
        }
        var result: [UInt8] = []
        for value in h {
            result.append(UInt8((value >> 24) & 0xFF))
            result.append(UInt8((value >> 16) & 0xFF))
            result.append(UInt8((value >> 8) & 0xFF))
            result.append(UInt8(value & 0xFF))
        }
        return result
    }

    private static func rotateLeft(_ value: UInt32, by count: UInt32) -> UInt32 {
        (value << count) | (value >> (32 - count))
    }
}
