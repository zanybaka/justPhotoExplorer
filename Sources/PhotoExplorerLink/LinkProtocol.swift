import Foundation
import PhotoExplorerCore

public enum LinkConstants {
    public static let version = 1
    public static let maxHeaderBytes = 64 * 1024
    public static let maxPayloadBytes = 4 * 1024 * 1024
}

public enum LinkKind: String, Codable, Sendable {
    case hello
    case devices
    case connect
    case disconnect
    case list
    case probe
    case stat
    case open
    case close
    case read
    case readAt
    case hashRange
    case statMetadata
    case openMetadata
    case done
    case error
}

public struct LinkHeader: Codable, Hashable, Sendable {
    public var version: Int
    public var requestID: UInt64
    public var sessionID: UInt64
    public var kind: String
    public var byteCount: Int
    public var errorCode: String?
    public var message: String?

    public init(
        version: Int = LinkConstants.version,
        requestID: UInt64,
        sessionID: UInt64,
        kind: LinkKind,
        byteCount: Int,
        errorCode: String? = nil,
        message: String? = nil
    ) {
        self.version = version
        self.requestID = requestID
        self.sessionID = sessionID
        self.kind = kind.rawValue
        self.byteCount = byteCount
        self.errorCode = errorCode
        self.message = message
    }
}

public struct LinkFrame: Hashable, Sendable {
    public var header: LinkHeader
    public var payload: Data

    public init(header: LinkHeader, payload: Data = Data()) {
        self.header = header
        self.payload = payload
    }
}

public enum LinkProtocolError: Error, Equatable, CustomStringConvertible {
    case truncated
    case headerTooLarge(Int)
    case payloadTooLarge(Int)
    case invalidHeader(String)
    case invalidPayloadLength(expected: Int, actual: Int)
    case unsupportedVersion(Int)
    case processExited
    case timeout
    case remote(code: String, message: String)

    public var description: String {
        switch self {
        case .truncated: return "Поток программы связи оборвался."
        case .headerTooLarge(let size): return "Заголовок связи слишком велик: \(size) байт."
        case .payloadTooLarge(let size): return "Блок данных слишком велик: \(size) байт."
        case .invalidHeader(let detail): return "Некорректный заголовок связи: \(detail)"
        case .invalidPayloadLength(let expected, let actual):
            return "Длина данных не совпала: ожидалось \(expected), получено \(actual)."
        case .unsupportedVersion(let version): return "Версия протокола \(version) не поддерживается."
        case .processExited: return "Программа связи завершилась."
        case .timeout: return "Программа связи не ответила вовремя."
        case .remote(let code, let message): return "Ошибка связи \(code): \(message)"
        }
    }

    public var deviceError: DeviceSourceError {
        switch self {
        case .timeout: return .timeout
        case .processExited, .truncated: return .disconnected
        case .remote(let code, let message):
            switch code {
            case "locked": return .locked
            case "trustPending": return .trustPending
            case "denied": return .denied
            case "disconnected": return .disconnected
            case "missing": return .missing
            case "unsupported": return .unsupported
            default: return .readFailed(message)
            }
        default:
            return .protocolFailure(description)
        }
    }
}

public enum LinkCodec {
    public static func encode(_ frame: LinkFrame) throws -> Data {
        let headerData = try JSONEncoder().encode(frame.header)
        guard headerData.count <= LinkConstants.maxHeaderBytes else {
            throw LinkProtocolError.headerTooLarge(headerData.count)
        }
        guard frame.payload.count <= LinkConstants.maxPayloadBytes else {
            throw LinkProtocolError.payloadTooLarge(frame.payload.count)
        }
        guard frame.header.byteCount == frame.payload.count else {
            throw LinkProtocolError.invalidPayloadLength(
                expected: frame.header.byteCount,
                actual: frame.payload.count
            )
        }
        var data = Data()
        var length = UInt32(headerData.count).bigEndian
        withUnsafeBytes(of: &length) { data.append(contentsOf: $0) }
        data.append(headerData)
        data.append(frame.payload)
        return data
    }

    public static func decodeHeader(_ data: Data) throws -> LinkHeader {
        guard data.count <= LinkConstants.maxHeaderBytes else {
            throw LinkProtocolError.headerTooLarge(data.count)
        }
        let header: LinkHeader
        do {
            header = try JSONDecoder().decode(LinkHeader.self, from: data)
        } catch {
            throw LinkProtocolError.invalidHeader(String(describing: error))
        }
        guard header.version == LinkConstants.version else {
            throw LinkProtocolError.unsupportedVersion(header.version)
        }
        guard header.byteCount >= 0, header.byteCount <= LinkConstants.maxPayloadBytes else {
            throw LinkProtocolError.payloadTooLarge(header.byteCount)
        }
        return header
    }

    /// Читает ровно один кадр из потока. Блокирующий вызов для фонового потока.
    public static func readFrame(from handle: FileHandle) throws -> LinkFrame? {
        guard let lengthData = try readExactly(handle: handle, count: 4) else {
            return nil
        }
        let length = lengthData.withUnsafeBytes { raw -> UInt32 in
            raw.loadUnaligned(as: UInt32.self).bigEndian
        }
        guard length > 0, Int(length) <= LinkConstants.maxHeaderBytes else {
            throw LinkProtocolError.headerTooLarge(Int(length))
        }
        guard let headerData = try readExactly(handle: handle, count: Int(length)) else {
            throw LinkProtocolError.truncated
        }
        let header = try decodeHeader(headerData)
        let payload: Data
        if header.byteCount > 0 {
            guard let data = try readExactly(handle: handle, count: header.byteCount) else {
                throw LinkProtocolError.truncated
            }
            payload = data
        } else {
            payload = Data()
        }
        return LinkFrame(header: header, payload: payload)
    }

    public static func readExactly(handle: FileHandle, count: Int) throws -> Data? {
        guard count >= 0 else { throw LinkProtocolError.truncated }
        if count == 0 { return Data() }
        var result = Data(capacity: count)
        while result.count < count {
            guard let chunk = try handle.read(upToCount: count - result.count), !chunk.isEmpty else {
                if result.isEmpty { return nil }
                throw LinkProtocolError.truncated
            }
            result.append(chunk)
        }
        return result
    }

    public static func request(
        _ kind: LinkKind,
        requestID: UInt64,
        sessionID: UInt64,
        body: Encodable? = nil,
        payload: Data = Data()
    ) throws -> LinkFrame {
        let bodyData: Data
        if let body {
            bodyData = try JSONEncoder().encode(AnyEncodable(body))
        } else {
            bodyData = Data()
        }
        let total = bodyData + payload
        let header = LinkHeader(
            requestID: requestID,
            sessionID: sessionID,
            kind: kind,
            byteCount: total.count
        )
        return LinkFrame(header: header, payload: total)
    }
}

struct AnyEncodable: Encodable {
    let value: Encodable

    init(_ value: Encodable) {
        self.value = value
    }

    func encode(to encoder: Encoder) throws {
        try value.encode(to: encoder)
    }
}

// MARK: - Payload models

public struct LinkHello: Codable, Hashable, Sendable {
    public var version: Int
    public var capabilities: [String]

    public init(version: Int, capabilities: [String]) {
        self.version = version
        self.capabilities = capabilities
    }

    public var canReadAt: Bool { capabilities.contains("readAt") }
    public var canHashRange: Bool { capabilities.contains("hashRange") }
}

public struct LinkDevice: Codable, Hashable, Sendable, Identifiable {
    public var temporaryID: String
    public var label: String
    public var model: String?
    public var serial: String?
    public var connectionType: String

    public var id: String { temporaryID }

    public init(
        temporaryID: String,
        label: String,
        model: String? = nil,
        serial: String? = nil,
        connectionType: String = "USB"
    ) {
        self.temporaryID = temporaryID
        self.label = label
        self.model = model
        self.serial = serial
        self.connectionType = connectionType
    }
}

public struct LinkConnectedDevice: Codable, Hashable, Sendable {
    public var stableID: String
    public var displayName: String
    public var model: String?
    public var serial: String?
    public var sessionID: UInt64

    public init(
        stableID: String,
        displayName: String,
        model: String? = nil,
        serial: String? = nil,
        sessionID: UInt64
    ) {
        self.stableID = stableID
        self.displayName = displayName
        self.model = model
        self.serial = serial
        self.sessionID = sessionID
    }
}

public struct LinkEntry: Codable, Hashable, Sendable {
    public var name: String
    public var type: String
    public var size: Int64?
    public var modified: Double?
    public var isDirectory: Bool

    public init(name: String, type: String, size: Int64?, modified: Double?, isDirectory: Bool) {
        self.name = name
        self.type = type
        self.size = size
        self.modified = modified
        self.isDirectory = isDirectory
    }
}

public struct LinkDirectoryPage: Codable, Hashable, Sendable {
    public var entries: [LinkEntry]
    public var names: [String]?
    public var done: Bool
    public var cursor: String?

    public init(entries: [LinkEntry], done: Bool, cursor: String? = nil) {
        self.entries = entries
        self.done = done
        self.cursor = cursor
    }
}

public struct LinkProbeResult: Codable, Hashable, Sendable {
    public var hasEntries: Bool
    public var cursor: String? = nil

    public init(hasEntries: Bool) {
        self.hasEntries = hasEntries
    }
}

public struct LinkStatResult: Codable, Hashable, Sendable {
    public var type: String
    public var size: Int64?
    public var modified: Double?
    public var isDirectory: Bool
}

public struct LinkOpenResult: Codable, Hashable, Sendable {
    public var handle: UInt64
    public var size: Int64
}

public struct LinkReadMeta: Codable, Hashable, Sendable {
    public var offset: Int64
    public var length: Int
    public var eof: Bool
}

public struct LinkNameComponents: Codable, Hashable, Sendable {
    public var components: [String]

    public init(_ path: PathComponents) {
        self.components = path.components
    }
}

public struct LinkDeviceRequest: Codable, Hashable, Sendable {
    public var temporaryID: String
}

public struct LinkMetadataRequest: Codable, Hashable, Sendable {
    public var kind: String
}

public struct LinkOpenRequest: Codable, Hashable, Sendable {
    public var components: [String]
}

public struct LinkStatRequest: Codable, Hashable, Sendable {
    public var components: [String]
}

public struct LinkListRequest: Codable, Hashable, Sendable {
    public var background: Bool? = nil
    public var namesOnly: Bool? = nil
    public var components: [String]
    public var cursor: String?
}

public struct LinkReadRequest: Codable, Hashable, Sendable {
    public var handle: UInt64
    public var limit: Int
}

public struct LinkReadAtRequest: Codable, Hashable, Sendable {
    public var handle: UInt64
    public var offset: Int64
    public var limit: Int
}

public struct LinkHashRangeRequest: Codable, Hashable, Sendable {
    public var components: [String]
    public var offset: Int64
    public var length: Int64
}

public struct LinkCloseRequest: Codable, Hashable, Sendable {
    public var handle: UInt64
}
