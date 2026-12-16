import Foundation
import PhotoExplorerCore

public enum DeviceSessionState: Sendable, Equatable {
    case idle
    case discovering
    case absent
    case multiple([LinkDevice])
    case connecting(LinkDevice)
    case waitingForKey
    case keyUnavailable
    case trustPending(LinkDevice)
    case locked(LinkDevice)
    case denied(LinkDevice)
    case ready(LinkedDevice)
    case failed(String)

    public var message: String {
        switch self {
        case .idle: return "Ищем iPhone"
        case .discovering: return "Ищем iPhone"
        case .absent: return "Mac не видит iPhone"
        case .multiple: return "Подключено несколько iPhone"
        case .connecting: return "Соединяемся с iPhone"
        case .waitingForKey: return "Ждём доступа к Связке ключей"
        case .keyUnavailable: return "Нет доступа к истории на Mac"
        case .trustPending: return "Подтвердите доверие на iPhone"
        case .locked: return "Разблокируйте iPhone"
        case .denied: return "Доступ к iPhone не разрешён"
        case .ready(let device): return "\(device.identity.displayName) готов"
        case .failed(let detail): return "Связь с iPhone не удалась: \(detail)"
        }
    }

    public var isReady: Bool {
        if case .ready = self { return true }
        return false
    }
}

public struct LinkedDevice: Sendable, Equatable {
    public var identity: DeviceIdentity
    public var sessionID: UInt64
    public var deviceKey: String
    public var source: DeviceSource

    public init(identity: DeviceIdentity, sessionID: UInt64, deviceKey: String, source: DeviceSource) {
        self.identity = identity
        self.sessionID = sessionID
        self.deviceKey = deviceKey
        self.source = source
    }

    public static func == (lhs: LinkedDevice, rhs: LinkedDevice) -> Bool {
        lhs.identity == rhs.identity && lhs.sessionID == rhs.sessionID && lhs.deviceKey == rhs.deviceKey
    }
}

public enum DeviceSessionError: Error, Equatable, CustomStringConvertible {
    case disconnected
    case staleSession
    case unavailable

    public var description: String {
        switch self {
        case .disconnected: return "iPhone отключён."
        case .staleSession: return "Ответ относится к прежнему сеансу."
        case .unavailable: return "Связь с iPhone недоступна."
        }
    }
}

public actor DeviceSession {
    private let discovery: DeviceDiscovery
    private let linkClient: LinkClient?
    private let sourceProvider: (@Sendable (LinkConnectedDevice) -> DeviceSource)?
    private let store: TransferStore
    private var generation: UInt64 = 0
    private var state: DeviceSessionState = .idle
    private var continuation: AsyncStream<DeviceSessionState>.Continuation?
    private var connected: LinkedDevice?

    public init(
        discovery: DeviceDiscovery,
        linkClient: LinkClient? = nil,
        store: TransferStore,
        sourceProvider: (@Sendable (LinkConnectedDevice) -> DeviceSource)? = nil
    ) {
        self.discovery = discovery
        self.linkClient = linkClient
        self.sourceProvider = sourceProvider
        self.store = store
    }

    public nonisolated func states() -> AsyncStream<DeviceSessionState> {
        AsyncStream { continuation in
            Task { await self.attach(continuation) }
        }
    }

    private func attach(_ continuation: AsyncStream<DeviceSessionState>.Continuation) {
        self.continuation = continuation
        continuation.yield(state)
    }

    private func publish(_ newState: DeviceSessionState) {
        state = newState
        continuation?.yield(newState)
    }

    public func currentState() -> DeviceSessionState { state }

    public func currentDevice() -> LinkedDevice? { connected }

    public func refresh() async {
        guard state != .waitingForKey else { return }
        let currentGeneration = generation
        publish(.discovering)
        do {
            let devices = try await discovery.discoverDevices()
            guard currentGeneration == generation else { return }
            switch devices.count {
            case 0:
                connected = nil
                publish(.absent)
            case 1:
                await connect(devices[0])
            default:
                publish(.multiple(devices))
            }
        } catch {
            guard currentGeneration == generation else { return }
            publish(.absent)
        }
    }

    public func select(_ device: LinkDevice) async {
        await connect(device)
    }

    public func connect(_ device: LinkDevice) async {
        generation += 1
        let currentGeneration = generation
        connected = nil
        publish(.connecting(device))
        do {
            let linked = try await makeLinkedDevice(device, request: currentGeneration)
            guard currentGeneration == generation else { return }
            connected = linked
            try store.upsertDevice(
                deviceKey: linked.deviceKey,
                displayName: linked.identity.displayName,
                model: linked.identity.model
            )
            publish(.ready(linked))
        } catch {
            guard currentGeneration == generation else { return }
            connected = nil
            switch error {
            case StorageError.keyUnavailable:
                publish(.keyUnavailable)
            case DeviceSourceError.locked:
                publish(.locked(device))
            case DeviceSourceError.trustPending:
                publish(.trustPending(device))
            case DeviceSourceError.denied:
                publish(.denied(device))
            case DeviceSourceError.disconnected:
                publish(.absent)
            default:
                publish(.failed(String(describing: error)))
            }
        }
    }

    public func disconnect() async {
        generation += 1
        let request = generation
        if connected != nil || state == .waitingForKey || state == .keyUnavailable {
            try? await discovery.disconnect()
            guard request == generation else { return }
        }
        connected = nil
        publish(.absent)
    }

    public func isValid(sessionID: UInt64) -> Bool {
        guard let connected else { return false }
        return connected.sessionID == sessionID
    }

    /// Проверяет, что ответ относится к текущему сеансу.
    public func guardSession(_ sessionID: UInt64) throws {
        guard isValid(sessionID: sessionID) else { throw DeviceSessionError.staleSession }
    }

    private func makeLinkedDevice(_ device: LinkDevice, request: UInt64) async throws -> LinkedDevice {
        let connected: LinkConnectedDevice
        do {
            connected = try await discovery.connect(device)
        } catch let error as LinkProtocolError {
            throw error.deviceError
        }
        guard generation == request else { throw DeviceSessionError.staleSession }
        publish(.waitingForKey)
        // Системный запрос может ждать пользователя. Оставляем сеанс доступным для смены телефона.
        let deviceKey: String = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async { [store] in
                do {
                    continuation.resume(returning: try store.deviceKey(forStableID: connected.stableID))
                } catch {
                    continuation.resume(throwing: StorageError.keyUnavailable)
                }
            }
        }
        guard generation == request else { throw DeviceSessionError.staleSession }
        // За время запроса кабель могли переставить. Сверяем только список USB без обхода файлов.
        if let serial = connected.serial {
            let devices = try? await discovery.discoverDevices()
            guard generation == request else { throw DeviceSessionError.staleSession }
            guard devices?.contains(where: { $0.serial == serial }) == true else {
                throw DeviceSourceError.disconnected
            }
        }
        let identity = DeviceIdentity(
            stableID: connected.stableID,
            displayName: connected.displayName,
            model: connected.model,
            serial: connected.serial,
            connection: .ready
        )
        let source: DeviceSource
        if let sourceProvider {
            source = sourceProvider(connected)
        } else if let linkClient {
            source = LinkDeviceSource(client: linkClient, sessionID: connected.sessionID)
        } else {
            throw DeviceSessionError.unavailable
        }
        return LinkedDevice(
            identity: identity,
            sessionID: connected.sessionID,
            deviceKey: deviceKey,
            source: source
        )
    }
}
