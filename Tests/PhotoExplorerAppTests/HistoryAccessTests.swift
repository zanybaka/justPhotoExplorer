#if DEBUG
import XCTest
import PhotoExplorerCore
import PhotoExplorerLink
@testable import PhotoExplorerApp

private final class DelayedKey: DeviceKeyProviding, @unchecked Sendable {
    let requested = XCTestExpectation(description: "Первое чтение ключа")
    let decision = DispatchSemaphore(value: 0)
    let denyFirst: Bool
    let bytes = Data(repeating: 3, count: 32)
    private let lock = NSLock()
    private var count = 0

    init(denyFirst: Bool) { self.denyFirst = denyFirst }

    var calls: Int { lock.withLock { count } }

    func loadKey() throws -> Data {
        let first = lock.withLock {
            count += 1
            return count == 1
        }
        if first {
            requested.fulfill()
            guard decision.wait(timeout: .now() + 5) == .success else {
                XCTFail("Чтение ключа заблокировало смену сеанса")
                throw StorageError.keyUnavailable
            }
            if denyFirst { throw StorageError.invalidData("synthetic-private-detail") }
        }
        return bytes
    }
}

private actor HistoryDiscovery: DeviceDiscovery {
    var phone = LinkDevice(temporaryID: "one", label: "iPhone", serial: "one")

    func replacePhone() {
        phone = LinkDevice(temporaryID: "two", label: "iPhone", serial: "two")
    }

    func discoverDevices() async throws -> [LinkDevice] { [phone] }

    func connect(_ device: LinkDevice) async throws -> LinkConnectedDevice {
        LinkConnectedDevice(stableID: device.temporaryID, displayName: device.label,
                            serial: device.serial, sessionID: device.temporaryID == "one" ? 1 : 2)
    }

    func disconnect() async throws {}
}

@MainActor
final class HistoryAccessTests: XCTestCase {
    private func fixture(_ key: DelayedKey) throws -> (AppModel, DeviceSession, HistoryDiscovery, TransferStore) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = try TransferStore(url: directory.appendingPathComponent("test.sqlite"), keyProvider: key)
        let discovery = HistoryDiscovery()
        let session = DeviceSession(discovery: discovery, store: store, sourceProvider: { _ in InMemoryDeviceSource() })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = AppModel(testDevice: nil, folder: .root, target: nil, defaults: defaults,
                             store: store, session: session)
        return (model, session, discovery, store)
    }

    func testWaitingAndDenialNeedManualRetryAndKeepHistory() async throws {
        let key = DelayedKey(denyFirst: true)
        let (model, session, _, store) = try fixture(key)
        let id = DeviceKey.derive(stableID: "one", key: key.bytes)
        let saved = try PathComponents(["101APPLE"])
        try store.upsertDevice(deviceKey: id, displayName: "iPhone", model: nil)
        try store.saveBrowserState(deviceKey: id, path: saved)
        let lookup = Task { await model.tickRefresh() }
        await fulfillment(of: [key.requested], timeout: 2)
        let pending = await session.currentState()
        XCTAssertEqual(pending, .waitingForKey)
        await model.handle(pending)
        XCTAssertEqual(model.connectionPhase, .waitingForKey)
        XCTAssertFalse(model.connectionPhase.canRefresh)
        model.showSettings = true
        await model.tickRefresh()
        model.refreshConnection()
        XCTAssertEqual(model.connectionPhase, .waitingForKey)
        XCTAssertTrue(model.showSettings)
        model.showSettings = false
        key.decision.signal()
        await lookup.value

        let denied = await session.currentState()
        XCTAssertEqual(denied, .keyUnavailable)
        XCTAssertFalse(denied.message.contains("synthetic-private-detail"))
        XCTAssertFalse(denied.message.contains(id))
        await model.handle(denied)
        XCTAssertEqual(model.connectionPhase, .keyUnavailable)
        XCTAssertTrue(model.connectionPhase.canRefresh)
        XCTAssertNil(model.device)
        await model.tickRefresh()
        await model.tickRefresh()
        XCTAssertEqual(key.calls, 1)
        XCTAssertEqual(try store.browserState(deviceKey: id), saved)

        var events = session.states().makeAsyncIterator()
        _ = await events.next()
        let ready = expectation(description: "Повторное открытие истории")
        let observation = Task {
            while let event = await events.next() {
                await model.handle(event)
                if event.isReady { ready.fulfill(); break }
            }
        }
        defer { observation.cancel() }
        model.refreshConnection()
        await fulfillment(of: [ready], timeout: 2)
        XCTAssertEqual(key.calls, 2)
        XCTAssertEqual(model.device?.deviceKey, id)
        XCTAssertEqual(model.currentFolder, .root)
        XCTAssertEqual(try store.devices().count, 1)
    }

    func testUSBReplacementWhileWaitingDoesNotExposePreviousHistory() async throws {
        let key = DelayedKey(denyFirst: false)
        let (_, session, discovery, store) = try fixture(key)
        let lookup = Task { await session.refresh() }
        await fulfillment(of: [key.requested], timeout: 2)
        await discovery.replacePhone()
        key.decision.signal()
        await lookup.value
        let state = await session.currentState()
        XCTAssertEqual(state, .absent)
        XCTAssertTrue(try store.devices().isEmpty)
        await session.refresh()
        let current = await session.currentDevice()
        XCTAssertEqual(current?.sessionID, 2)
        XCTAssertEqual(try store.devices().count, 1)
    }

    func testLateGrantCannotReopenDisconnectedDevice() async throws {
        let key = DelayedKey(denyFirst: false)
        let (_, session, _, store) = try fixture(key)
        let lookup = Task { await session.refresh() }
        await fulfillment(of: [key.requested], timeout: 2)
        await session.disconnect()
        key.decision.signal()
        await lookup.value
        let state = await session.currentState()
        XCTAssertEqual(state, .absent)
        XCTAssertTrue(try store.devices().isEmpty)
    }

    func testLateDenialCannotCloseNewSession() async throws {
        let key = DelayedKey(denyFirst: true)
        let (_, session, discovery, store) = try fixture(key)
        let lookup = Task { await session.refresh() }
        await fulfillment(of: [key.requested], timeout: 2)
        await discovery.replacePhone()
        await session.select(discovery.phone)
        key.decision.signal()
        await lookup.value
        let current = await session.currentDevice()
        XCTAssertEqual(current?.sessionID, 2)
        XCTAssertEqual(try store.devices().count, 1)
    }
}
#endif
