import XCTest
@testable import PhotoExplorerLink
import PhotoExplorerCore

private actor FakeDiscovery: DeviceDiscovery {
    var devices: [LinkDevice]
    var failure: Error?
    var connectFailure: Error?
    var connected: [String: LinkConnectedDevice] = [:]
    private(set) var connectCalls: [String] = []
    private(set) var disconnectCalls = 0

    init(devices: [LinkDevice], failure: Error? = nil, connectFailure: Error? = nil) {
        self.devices = devices
        self.failure = failure
        self.connectFailure = connectFailure
    }

    func discoverDevices() async throws -> [LinkDevice] {
        if let failure { throw failure }
        return devices
    }

    func connect(_ device: LinkDevice) async throws -> LinkConnectedDevice {
        if let connectFailure { throw connectFailure }
        if let failure { throw failure }
        connectCalls.append(device.temporaryID)
        if let result = connected[device.temporaryID] { return result }
        return LinkConnectedDevice(
            stableID: device.serial ?? device.temporaryID,
            displayName: device.label,
            model: device.model,
            serial: device.serial,
            sessionID: UInt64(connectCalls.count + 10)
        )
    }

    func disconnect() async throws {
        disconnectCalls += 1
    }
}

final class DeviceSessionTests: XCTestCase {
    func makeStore() throws -> TransferStore {
        let dir = try FileManager.default.temporaryDirectory
            .appendingPathComponent("device-session-tests", isDirectory: true)
            .appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return try TransferStore(
            url: dir.appendingPathComponent("store.sqlite"),
            keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 4, count: 32))
        )
    }

    func testMultipleSameNamedDevicesStaySeparate() async throws {
        let store = try makeStore()
        let discovery = FakeDiscovery(devices: [
            LinkDevice(temporaryID: "t1", label: "iPhone", serial: "SERIAL-A"),
            LinkDevice(temporaryID: "t2", label: "iPhone", serial: "SERIAL-B")
        ])
        let session = DeviceSession(
            discovery: discovery,
            store: store,
            sourceProvider: { _ in InMemoryDeviceSource() }
        )
        await session.refresh()
        guard case .multiple(let list) = await session.currentState() else {
            return XCTFail("ожидался выбор устройства")
        }
        XCTAssertEqual(list.count, 2)
        let noDevice = await session.currentDevice()
        XCTAssertNil(noDevice)

        await session.select(list[0])
        guard case .ready(let first) = await session.currentState() else {
            return XCTFail("первое устройство не готово")
        }
        let firstSession = first.sessionID
        XCTAssertEqual(first.identity.serial, "SERIAL-A")

        await session.select(list[1])
        guard case .ready(let second) = await session.currentState() else {
            return XCTFail("второе устройство не готово")
        }
        XCTAssertNotEqual(first.deviceKey, second.deviceKey)
        XCTAssertNotEqual(firstSession, second.sessionID)
        XCTAssertEqual(second.identity.serial, "SERIAL-B")
        do {
            try await session.guardSession(firstSession)
            XCTFail("старый сеанс не должен быть действительным")
        } catch DeviceSessionError.staleSession {
        } catch {
            XCTFail("неожиданная ошибка \(error)")
        }
        let valid = try await session.isValid(sessionID: second.sessionID)
        XCTAssertTrue(valid)
    }

    func testTrustPendingStateIsShownBeforeCatalog() async throws {
        let store = try makeStore()
        let discovery = FakeDiscovery(
            devices: [LinkDevice(temporaryID: "t1", label: "iPhone", serial: "SERIAL-A")],
            connectFailure: DeviceSourceError.trustPending
        )
        let session = DeviceSession(
            discovery: discovery,
            store: store,
            sourceProvider: { _ in InMemoryDeviceSource() }
        )
        await session.refresh()
        guard case .trustPending = await session.currentState() else {
            return XCTFail("ожидалось ожидание доверия")
        }
        let pendingDevice = await session.currentDevice()
        XCTAssertNil(pendingDevice)
    }

    func testSingleDeviceAutoConnectsAndDisconnectClears() async throws {
        let store = try makeStore()
        let discovery = FakeDiscovery(devices: [
            LinkDevice(temporaryID: "t1", label: "iPhone", serial: "SERIAL-A")
        ])
        let session = DeviceSession(
            discovery: discovery,
            store: store,
            sourceProvider: { _ in InMemoryDeviceSource() }
        )
        await session.refresh()
        guard case .ready(let linked) = await session.currentState() else {
            return XCTFail("устройство не подключилось")
        }
        XCTAssertEqual(linked.identity.displayName, "iPhone")
        XCTAssertNotNil(try store.device(deviceKey: linked.deviceKey))
        await session.disconnect()
        guard case .absent = await session.currentState() else {
            return XCTFail("устройство не отключилось")
        }
        let clearedDevice = await session.currentDevice()
        XCTAssertNil(clearedDevice)
        let disconnectCalls = await discovery.disconnectCalls
        XCTAssertEqual(disconnectCalls, 1)
    }
}
