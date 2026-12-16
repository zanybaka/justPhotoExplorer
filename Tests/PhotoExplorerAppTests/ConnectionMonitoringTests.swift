#if DEBUG
import XCTest
import Combine
import PhotoExplorerCore
import PhotoExplorerLink
@testable import PhotoExplorerApp

private actor PollDiscovery: DeviceDiscovery {
    private(set) var calls = 0

    func discoverDevices() async throws -> [LinkDevice] {
        calls += 1
        return []
    }

    func connect(_ device: LinkDevice) async throws -> LinkConnectedDevice {
        throw DeviceSourceError.locked
    }

    func disconnect() async throws {}
}

@MainActor
final class ConnectionMonitoringTests: XCTestCase {
    private func fixture() throws -> (AppModel, DeviceSession, PollDiscovery) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: directory) }
        let store = try TransferStore(url: directory.appendingPathComponent("test.sqlite"),
                                      keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 1, count: 32)))
        let discovery = PollDiscovery()
        let session = DeviceSession(discovery: discovery, store: store)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = AppModel(testDevice: nil, folder: .root, target: nil, defaults: defaults,
                             store: store, session: session)
        return (model, session, discovery)
    }

    func testRepeatedAbsentPollsKeepCheckButtonAvailable() async throws {
        let (model, session, discovery) = try fixture()
        var states = session.states().makeAsyncIterator()
        _ = await states.next() // Дождаться подписки до первого опроса.
        var phases = [AppModel.ConnectionPhase]()
        let observation = model.$connectionPhase.sink { phases.append($0) }
        defer { observation.cancel() }

        for poll in 1...3 {
            await model.tickRefresh()
            guard await discovery.calls == poll else { return XCTFail("Пропущен фоновый опрос") }
            let search = await states.next()
            XCTAssertEqual(search, .discovering)
            await model.handle(try XCTUnwrap(search))
            let result = await states.next()
            XCTAssertEqual(result, .absent)
            await model.handle(try XCTUnwrap(result))
        }
        XCTAssertEqual(phases, [.absent])
    }

    func testManualCheckJoinsPollUntilItsResultIsDelivered() async throws {
        let (model, _, discovery) = try fixture()
        await model.tickRefresh()
        await model.handle(.discovering)
        XCTAssertEqual(model.connectionPhase, .absent)
        await model.tickRefresh()
        let pendingCalls = await discovery.calls
        XCTAssertEqual(pendingCalls, 1)
        model.refreshConnection()
        XCTAssertEqual(model.connectionPhase, .searching)
        await model.tickRefresh()
        await model.handle(.absent)
        XCTAssertEqual(model.connectionPhase, .absent)
        await model.tickRefresh()
        let calls = await discovery.calls
        XCTAssertEqual(calls, 2)
    }

    func testManualCheckStartsSearchWithoutPendingPoll() async throws {
        let (model, session, discovery) = try fixture()
        var states = session.states().makeAsyncIterator()
        _ = await states.next()
        model.refreshConnection()
        XCTAssertEqual(model.connectionPhase, .searching)
        let finished = expectation(description: "Ручной поиск завершён")
        let observer = Task {
            guard let search = await states.next() else { return }
            XCTAssertEqual(search, .discovering)
            await model.handle(search)
            XCTAssertEqual(model.connectionPhase, .searching)
            guard let result = await states.next() else { return }
            await model.handle(result)
            finished.fulfill()
        }
        defer { observer.cancel() }
        await fulfillment(of: [finished], timeout: 2)
        XCTAssertEqual(model.connectionPhase, .absent)
        let calls = await discovery.calls
        XCTAssertEqual(calls, 1)
    }

    func testDiscoveredPhoneStillDisablesCheckWhileConnecting() async throws {
        let (model, _, discovery) = try fixture()
        let phone = LinkDevice(temporaryID: "test", label: "iPhone")
        await model.handle(.connecting(phone))
        model.refreshConnection()
        await model.tickRefresh()
        XCTAssertEqual(model.connectionPhase, .connecting)
        let calls = await discovery.calls
        XCTAssertEqual(calls, 0)
        await model.handle(.locked(phone))
        XCTAssertEqual(model.connectionPhase, .locked)
    }
}
#endif
