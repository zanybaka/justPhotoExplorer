import XCTest
import PhotoExplorerCore
@testable import PhotoExplorerLink

final class LinkIntegrationTests: XCTestCase {
    func testClientTalksToHelperOverPipes() async throws {
        let helperScript = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("helper/tests/fake_phone_link.py")
        guard FileManager.default.fileExists(atPath: helperScript.path) else {
            throw XCTSkip("скрипт имитатора не найден")
        }
        let launch = HelperLaunch(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [helperScript.path]
        )
        let client = LinkClient(launch: launch, timeout: 10)
        let hello = try await client.start()
        XCTAssertEqual(hello.version, 1)
        XCTAssertTrue(hello.canReadAt)

        let devices = try await client.discoverDevices()
        XCTAssertEqual(devices.count, 1)
        let connected = try await client.connect(devices[0])
        XCTAssertGreaterThan(connected.sessionID, 0)

        let page = try await client.list(path: PathComponents("100APPLE"))
        XCTAssertEqual(page.entries.map(\.name), ["IMG_1.JPG", "IMG_2.MOV"])
        let stat = try await client.stat(path: PathComponents("100APPLE/IMG_1.JPG"))
        XCTAssertEqual(stat.size, 11)
        let hasEntries = try await client.probe(path: PathComponents("100APPLE"))
        XCTAssertTrue(hasEntries)
        let emptyEntries = try await client.probe(path: PathComponents("101APPLE"))
        XCTAssertFalse(emptyEntries)

        let opened = try await client.open(path: PathComponents("100APPLE/IMG_1.JPG"))
        let read = try await client.read(handle: opened.handle, limit: 5)
        XCTAssertEqual(read.data, Data("hello".utf8))
        let rest = try await client.readAt(handle: opened.handle, offset: 6, limit: 5)
        XCTAssertEqual(rest, Data("world".utf8))
        do {
            _ = try await client.hashRange(path: PathComponents("100APPLE/IMG_1.JPG"), offset: 0, length: 5)
            XCTFail("имитатор не поддерживает hashRange")
        } catch {
            XCTAssertTrue(String(describing: error).contains("unsupported"))
        }
        try await client.close(handle: opened.handle)
        try await client.disconnect()
        await client.stop()
    }

    private func openSource(arguments: [String] = []) async throws -> (LinkClient, LinkDeviceSource) {
        let helperScript = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("helper/tests/fake_phone_link.py")
        guard FileManager.default.fileExists(atPath: helperScript.path) else {
            throw XCTSkip("скрипт имитатора не найден")
        }
        let launch = HelperLaunch(
            executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
            arguments: [helperScript.path] + arguments
        )
        let client = LinkClient(launch: launch, timeout: 10)
        _ = try await client.start()
        let devices = try await client.discoverDevices()
        let connected = try await client.connect(devices[0])
        let source = LinkDeviceSource(client: client, sessionID: connected.sessionID)
        return (client, source)
    }

    func testRestartListsEachFolderOnceAndStatsOnlyAdditions() async throws {
        let stats = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: stats) }
        let (client, source) = try await openSource(arguments: ["--counters", stats.path])
        let folder = PathComponents("100APPLE")
        let cached = try (0..<10_000).map { i in
            RemoteFile(path: try folder.appending("\(i).jpg"), size: 1, modified: nil)
        }
        let probe = try await source.prepareList(folder)
        let updated = try await source.reconcile(folder, cached: cached, startingAt: probe.cursor, beforePage: {})
        XCTAssertEqual(updated.count, 9_991)
        XCTAssertEqual(updated.last?.size, 3)
        XCTAssertEqual(Set(updated.map(\.path)), Set(cached.dropFirst(10).map(\.path) + [try folder.appending("new.jpg")]))
        let again = try await source.reconcile(folder, cached: updated, startingAt: nil)
        XCTAssertEqual(again, updated)
        try await client.disconnect()
        await client.stop()
        let calls = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: stats))
        XCTAssertEqual(calls, ["listdir": 2, "stat": 1, "open": 0])
    }

    func testCancelledReconcileDoesNotReturnPartialListing() async throws {
        let (client, source) = try await openSource()
        let folder = PathComponents("100APPLE")
        let cached = try await source.list(folder)
        let token = try await source.prepareList(folder)
        let cursor = try XCTUnwrap(token.cursor)
        do {
            _ = try await source.reconcile(folder, cached: cached, startingAt: cursor) {
                throw CancellationError()
            }
            XCTFail("Отменённая сверка не должна возвращать список.")
        } catch is CancellationError {}
        let ready = try await source.reconcile(folder, cached: cached, startingAt: cursor)
        XCTAssertEqual(ready, cached)
        do {
            _ = try await source.reconcile(folder, cached: cached, startingAt: cursor)
            XCTFail("Повторный курсор не должен возвращать список.")
        } catch DeviceSourceError.readFailed {}
        await client.stop()
    }

    func testReconcileResolvesUnknownSizeAndRejectsAnExpiredSession() async throws {
        let (client, source) = try await openSource()
        let folder = PathComponents("100APPLE")
        var cached = try await source.list(folder)
        cached[0].size = nil
        let result = try await source.reconcile(folder, cached: cached, startingAt: nil)
        XCTAssertEqual(result.first?.size, 11)
        let root = try await source.reconcile(.root, cached: [RemoteFile(path: folder, size: nil, modified: nil, isDirectory: true)],
                                              startingAt: nil)
        XCTAssertEqual(root.map(\.path), [folder])
        XCTAssertEqual(root.first?.isDirectory, true)
        try await client.disconnect()
        do {
            _ = try await source.reconcile(folder, cached: result, startingAt: nil)
            XCTFail("Завершённый сеанс не должен возвращать список.")
        } catch DeviceSourceError.disconnected {}
        await client.stop()
    }

    func testSourceAdapterReadsAndCloses() async throws {
        let (client, source) = try await openSource()
        let entries = try await source.list(PathComponents("100APPLE"))
        XCTAssertEqual(entries.count, 2)
        let probe = try await source.prepareList(PathComponents("100APPLE"))
        let cursor = try XCTUnwrap(probe.cursor)
        let measured = try await source.list(PathComponents("100APPLE"), startingAt: cursor, beforePage: {})
        XCTAssertEqual(measured.map(\.size), entries.map(\.size))
        let hasEntries = try await source.hasEntries(PathComponents("100APPLE"))
        XCTAssertTrue(hasEntries)
        let wal = try await source.statMetadata(.wal)
        XCTAssertNil(wal)
        let handle = try await source.open(PathComponents("100APPLE/IMG_2.MOV"))
        let (data, offset) = try await handle.read(limit: 5)
        XCTAssertEqual(offset, 0)
        XCTAssertEqual(data, Data("video".utf8))
        await handle.close()
        await client.stop()
    }
}

extension PathComponents {
    init(_ path: String) {
        self = PathComponents(storageKey: path)
    }
}
