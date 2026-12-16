import XCTest
import SQLite3
@testable import PhotoExplorerCore

final class StoreTests: XCTestCase {
    func testFirstLaunchCreatesSchemaAndDeviceKeyIsStable() throws {
        let dir = try TestSupport.temporaryDirectory()
        let (store, _) = try TestSupport.makeStore(directory: dir)
        XCTAssertEqual(store.schemaVersion, 1)
        let key1 = try store.deviceKey(forStableID: "AAA-BBB")
        let key2 = try store.deviceKey(forStableID: "AAA-BBB")
        XCTAssertEqual(key1, key2)
        XCTAssertNotEqual(key1, try store.deviceKey(forStableID: "AAA-CCC"))
        XCTAssertEqual(key1.count, 64)
        store.close()

        let reopened = try TransferStore(
            url: dir.appendingPathComponent("transfer.sqlite"),
            keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 7, count: 32))
        )
        XCTAssertEqual(try reopened.deviceKey(forStableID: "AAA-BBB"), key1)
        reopened.close()
    }

    func testMissingKeyDoesNotSilentlyReplaceIt() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appendingPathComponent("transfer.sqlite")
        let store = try TransferStore(url: url, keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 1, count: 32)))
        let key = try store.deviceKey(forStableID: "device")
        store.close()

        let broken = try TransferStore(url: url, keyProvider: StaticDeviceKeyProvider(key: nil))
        XCTAssertThrowsError(try broken.deviceKey(forStableID: "device")) { error in
            XCTAssertEqual(error as? StorageError, .keyUnavailable)
        }
        broken.close()
        _ = key
    }

    func testCatalogSnapshotKeepsSameNameInDifferentFolders() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: "17")
        let entries = [
            TestSupport.entry("100APPLE/IMG_0001.JPG"),
            TestSupport.entry("101APPLE/IMG_0001.JPG"),
            TestSupport.entry("100APPLE/IMG_0002.HEIC")
        ]
        let result = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: [entries[0]],
            generation: 1
        )
        XCTAssertEqual(result.added, 1)
        let second = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("101APPLE"),
            entries: [entries[1]],
            generation: 1
        )
        XCTAssertEqual(second.added, 1)
        let all = try store.catalogDescendants(deviceKey: "dev", path: PathComponents.root)
        XCTAssertEqual(Set(all.map(\.path.string)).count, 2)
    }

    func testSnapshotRemovesMissingPathsOnlyAfterCompleteList() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let entries = (0..<100).map { TestSupport.entry("100APPLE/IMG_\(String(format: "%04d", $0)).JPG") }
        _ = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: entries,
            generation: 1
        )
        let kept = Array(entries.dropFirst(10))
        let result = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: kept,
            generation: 2
        )
        XCTAssertEqual(result.removed, 10)
        let rows = try store.catalogEntries(deviceKey: "dev", parent: PathComponents("100APPLE"))
        XCTAssertEqual(rows.count, 90)
    }

    func testCatalogPageUsesIndex() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let entries = (0..<500).map {
            TestSupport.entry("100APPLE/IMG_\(String(format: "%04d", $0)).JPG", size: Int64($0))
        }
        _ = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: entries,
            generation: 1
        )
        let page = try store.catalogPage(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            filter: .photos,
            sort: CatalogSort(field: .modified, direction: .descending),
            limit: 64
        )
        XCTAssertEqual(page.count, 64)
        let plan = try store.explainCatalogPage(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            filter: .photos
        ).joined(separator: " ")
        XCTAssertTrue(plan.contains("USING INDEX"), plan)
        XCTAssertFalse(plan.contains("SCAN Catalog"), plan)
    }

    func testMetadataUpdateAndCounts() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let photo = TestSupport.entry("100APPLE/IMG_1.HEIC", quality: .reduced, screenshot: .yes)
        let video = TestSupport.entry("100APPLE/IMG_2.MOV", size: 500)
        _ = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: [photo, video],
            generation: 1
        )
        try store.updateCatalogMetadata(
            deviceKey: "dev",
            path: photo.path,
            quality: .original,
            screenshot: .no,
            trash: .normal,
            relations: .none,
            metadataGeneration: 2
        )
        let entries = try store.catalogEntries(deviceKey: "dev", parent: PathComponents("100APPLE"))
        XCTAssertEqual(entries.first(where: { $0.path.name == photo.name })?.quality, .original)
        let counts = try store.catalogCounts(deviceKey: "dev", parent: PathComponents("100APPLE"))
        XCTAssertEqual(counts.photos, 1)
        XCTAssertEqual(counts.videos, 1)
        XCTAssertEqual(counts.total, 2)
    }

    func testCorruptDatabaseIsReported() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appendingPathComponent("transfer.sqlite")
        try Data("not a sqlite database at all".utf8).write(to: url)
        XCTAssertThrowsError(try TransferStore(url: url, keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 1, count: 32))))
    }

    func testNewerSchemaIsRejectedWithoutWriting() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appendingPathComponent("transfer.sqlite")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        XCTAssertNotNil(handle)
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA user_version = 99;", nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        XCTAssertThrowsError(try TransferStore(url: url, keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 1, count: 32)))) { error in
            guard case StorageError.newerSchema(let found, let supported) = error else {
                return XCTFail("неожиданная ошибка \(error)")
            }
            XCTAssertEqual(found, 99)
            XCTAssertEqual(supported, 1)
        }
    }

    func testSnapshotRollbackOnInvalidEntry() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let good = TestSupport.entry("100APPLE/IMG_1.JPG")
        let bad = TestSupport.entry("200APPLE/IMG_2.JPG")
        XCTAssertThrowsError(try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: [good, bad],
            generation: 1
        ))
        XCTAssertEqual(try store.catalogEntries(deviceKey: "dev", parent: PathComponents("100APPLE")).count, 0)
    }

    func testBrowserStateRoundTrip() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let path = PathComponents("100APPLE/Подпапка")
        try store.saveBrowserState(deviceKey: "dev", path: path)
        XCTAssertEqual(try store.browserState(deviceKey: "dev"), path)
    }

    func testDatabaseStatsAndCleanup() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "a", displayName: "iPhone A", model: "17")
        try store.upsertDevice(deviceKey: "b", displayName: "iPhone B", model: "17")
        _ = try store.applyCatalogSnapshot(
            deviceKey: "a",
            parent: PathComponents("100APPLE"),
            entries: (0..<20).map { TestSupport.entry("100APPLE/A_\($0).JPG") },
            generation: 1
        )
        _ = try store.applyCatalogSnapshot(
            deviceKey: "b",
            parent: PathComponents("100APPLE"),
            entries: (0..<5).map { TestSupport.entry("100APPLE/B_\($0).JPG") },
            generation: 1
        )
        let stats = try store.databaseStats()
        XCTAssertEqual(stats.devices.count, 2)
        XCTAssertEqual(stats.totalCatalog, 25)
        let a = stats.devices.first { $0.displayName == "iPhone A" }!
        let b = stats.devices.first { $0.displayName == "iPhone B" }!
        XCTAssertGreaterThan(a.estimatedBytes, b.estimatedBytes)

        try store.clearDevices(keys: ["a"])
        XCTAssertEqual(try store.databaseStats().devices.count, 1)
        XCTAssertEqual(try store.catalogEntries(deviceKey: "b", parent: PathComponents("100APPLE")).count, 5)
    }

    func testCleanupBlockedByActiveJobAndRollsBackAllDevices() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "a", displayName: "iPhone A", model: nil)
        try store.upsertDevice(deviceKey: "b", displayName: "iPhone B", model: nil)
        _ = try store.applyCatalogSnapshot(
            deviceKey: "a",
            parent: PathComponents("100APPLE"),
            entries: [TestSupport.entry("100APPLE/A.JPG")],
            generation: 1
        )
        _ = try store.applyCatalogSnapshot(
            deviceKey: "b",
            parent: PathComponents("100APPLE"),
            entries: [TestSupport.entry("100APPLE/B.JPG")],
            generation: 1
        )
        let job = JobRecord(
            deviceKey: "a",
            destinationID: nil,
            launch: .button,
            configuration: JobConfiguration(),
            selectedPaths: [PathComponents("100APPLE")],
            state: .paused
        )
        try store.saveJob(job)
        XCTAssertThrowsError(try store.clearDevices(keys: ["a", "b"]))
        XCTAssertEqual(try store.databaseStats().devices.count, 2)
        XCTAssertEqual(try store.catalogEntries(deviceKey: "b", parent: PathComponents("100APPLE")).count, 1)
    }
}
