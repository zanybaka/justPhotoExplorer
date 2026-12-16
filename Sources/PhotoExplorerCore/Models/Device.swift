import Foundation

public struct DeviceIdentity: Hashable, Codable, Sendable {
    /// Стабильный идентификатор устройства, полученный от программы связи.
    public var stableID: String
    public var displayName: String
    public var model: String?
    public var serial: String?
    public var connection: ConnectionState

    public init(
        stableID: String,
        displayName: String,
        model: String? = nil,
        serial: String? = nil,
        connection: ConnectionState = .ready
    ) {
        self.stableID = stableID
        self.displayName = displayName
        self.model = model
        self.serial = serial
        self.connection = connection
    }
}

public enum ConnectionState: String, Codable, Sendable {
    case absent
    case multiple
    case locked
    case trustPending
    case denied
    case ready
    case disconnected

    public var message: String {
        switch self {
        case .absent: return "Mac не видит iPhone"
        case .multiple: return "Подключено несколько iPhone"
        case .locked: return "Разблокируйте iPhone"
        case .trustPending: return "Подтвердите доверие на iPhone"
        case .denied: return "Доступ к iPhone не разрешён"
        case .ready: return "iPhone готов"
        case .disconnected: return "Связь с iPhone прервана"
        }
    }
}

public struct KnownDevice: Hashable, Codable, Sendable {
    public var deviceKey: String
    public var displayName: String
    public var model: String?
    public var lastConnected: Date?

    public init(deviceKey: String, displayName: String, model: String?, lastConnected: Date?) {
        self.deviceKey = deviceKey
        self.displayName = displayName
        self.model = model
        self.lastConnected = lastConnected
    }
}

public struct DeviceDatabaseStats: Hashable, Codable, Sendable, Identifiable {
    public var deviceKey: String
    public var displayName: String
    public var model: String?
    public var lastConnected: Date?
    public var catalogCount: Int
    public var copyCount: Int
    public var estimatedBytes: Int64
    public var hasActiveJob: Bool
    public var hasActiveDeletion: Bool

    public var id: String { deviceKey }

    public init(
        deviceKey: String,
        displayName: String,
        model: String?,
        lastConnected: Date?,
        catalogCount: Int,
        copyCount: Int,
        estimatedBytes: Int64,
        hasActiveJob: Bool = false,
        hasActiveDeletion: Bool = false
    ) {
        self.deviceKey = deviceKey
        self.displayName = displayName
        self.model = model
        self.lastConnected = lastConnected
        self.catalogCount = catalogCount
        self.copyCount = copyCount
        self.estimatedBytes = estimatedBytes
        self.hasActiveJob = hasActiveJob
        self.hasActiveDeletion = hasActiveDeletion
    }
}
