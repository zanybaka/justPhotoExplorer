#if DEBUG
import Foundation
import SQLite3
import XCTest
import PhotoExplorerCore
import PhotoExplorerLink
@testable import PhotoExplorerApp

@MainActor
final class RestartAndCheckedPlanTests: XCTestCase {
    let a = PathComponents(storageKey: "100APPLE")
    let b = PathComponents(storageKey: "101APPLE")
    let key = "test"

    private func store(_ directory: URL) throws -> TransferStore {
        try TransferStore(url: directory.appendingPathComponent("test.sqlite"),
                          keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 1, count: 32)))
    }

    private func model(_ store: TransferStore, source: DeviceSource, session: UInt64 = 1,
                       target: DestinationLocation? = nil) throws -> AppModel {
        let linked = LinkedDevice(identity: DeviceIdentity(stableID: key, displayName: "Phone"),
                                  sessionID: session, deviceKey: key, source: source)
        return AppModel(testDevice: linked, folder: .root, target: target,
                        defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), store: store)
    }

    private func settle(_ model: AppModel) async throws {
        for _ in 0..<600 where model.isRefreshing || model.isProbingFolders || model.isPlanning || model.metadataPhase.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isRefreshing || model.isProbingFolders || model.isPlanning)
        XCTAssertNil(model.refreshError)
    }

    private func total(_ model: AppModel) -> Int64? {
        FolderVolume.totals(folders: model.folders, direct: model.folderVolumes,
                            visibility: model.folderVisibility)[.root]?.bytes
    }

    func testRestartShowsSavedTenThousandBeforeReconciliationAndOnlyStatsAddition() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        do {
            let first = try store(dir)
            try first.upsertDevice(deviceKey: key, displayName: "Phone", model: nil)
            try first.applyFolderSnapshot(deviceKey: key, parent: .root, folders: [a.name], generation: 1)
            let entries = try (0..<10_000).map { FileEntry(path: try a.appending("\($0).jpg"), size: 1) }
            _ = try first.applyCatalogSnapshot(deviceKey: key, parent: a, entries: entries, generation: 1)
            try first.saveBrowserState(deviceKey: key, path: a)
        }
        let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("helper/tests/fake_phone_link.py")
        let stats = dir.appendingPathComponent("calls.json")
        let client = LinkClient(launch: HelperLaunch(executableURL: URL(fileURLWithPath: "/usr/bin/python3"),
                                                    arguments: [script.path, "--counters", stats.path]), timeout: 10)
        _ = try await client.start()
        let devices = try await client.discoverDevices()
        let connection = try await client.connect(try XCTUnwrap(devices.first))
        let source = LinkDeviceSource(client: client, sessionID: connection.sessionID)
        let browser = try model(store(dir), source: source, session: connection.sessionID)
        await browser.handle(.ready(try XCTUnwrap(browser.device)))
        XCTAssertEqual(browser.currentFolder, .root)
        XCTAssertEqual(browser.currentEntries.count, 10_000)
        XCTAssertTrue(browser.isRefreshing)
        XCTAssertEqual(total(browser), 10_000)
        XCTAssertTrue(browser.visibleFolders.contains(a))
        try await settle(browser)
        XCTAssertEqual(browser.currentFolder, .root)
        XCTAssertEqual(browser.currentEntries.count, 9_991)
        XCTAssertEqual(browser.preview.plan.items.count, 9_991)
        XCTAssertEqual(browser.preview.bytes, 9_993)
        XCTAssertEqual(total(browser), 9_993)
        try await client.disconnect()
        await client.stop()
        let calls = try JSONDecoder().decode([String: Int].self, from: Data(contentsOf: stats))
        XCTAssertEqual(calls["listdir"], 2) // DCIM и единственная подпапка.
        XCTAssertEqual(calls["open"], 0)
        XCTAssertEqual(calls["stat"], 2) // Новый файл и отсутствие базы Фото.
    }

    func testRefreshFillsNewPhotoQualityWithoutReconnecting() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try store(dir)
        try db.upsertDevice(deviceKey: key, displayName: "Phone", model: nil)
        let source = InMemoryDeviceSource()
        await source.addDirectory(a)
        let photo = try a.appending("new.PNG")
        await source.addFile(photo, data: Data(count: 12))
        let browser = try model(db, source: source)
        await browser.handle(.ready(try XCTUnwrap(browser.device)))
        try await settle(browser)
        XCTAssertNotNil(browser.metadataPhase.message)
        XCTAssertEqual(browser.visibleEntries.first?.quality, .unknown)
        XCTAssertTrue(browser.copyButtonEnabled)

        let url = dir.appendingPathComponent("library.sqlite")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        let sql = """
        CREATE TABLE ZASSET(Z_PK INTEGER PRIMARY KEY, ZDIRECTORY TEXT, ZFILENAME TEXT,
                            ZKINDSUBTYPE INTEGER, ZTRASHEDSTATE INTEGER);
        CREATE TABLE ZINTERNALRESOURCE(ZASSET INTEGER, ZLOCALAVAILABILITY INTEGER);
        INSERT INTO ZASSET VALUES (1, '100APPLE', 'new.PNG', 10, 0);
        INSERT INTO ZINTERNALRESOURCE VALUES (1, 1);
        """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        sqlite3_close(handle)
        await source.setMetadata(.main, data: try Data(contentsOf: url), modified: Date(timeIntervalSince1970: 123))
        browser.refreshCurrentFolder()
        try await settle(browser)
        XCTAssertEqual(browser.metadataPhase, .ready)
        XCTAssertEqual(browser.visibleEntries.first?.quality, .original)
        XCTAssertEqual(browser.visibleEntries.first?.screenshot, .yes)
        XCTAssertEqual(try db.catalogEntries(deviceKey: key, parent: a).first?.quality, .original)
        let reads = await source.metadataReads
        XCTAssertEqual(reads, 1)
    }

    func testClosedFoldersAndCheckmarksControlTheActualPlan() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try store(dir)
        try first.upsertDevice(deviceKey: key, displayName: "Phone", model: nil)
        let source = InMemoryDeviceSource()
        for folder in [a, b] { await source.addDirectory(folder) }
        let photo = try a.appending("a.JPG")
        let movie = try a.appending("a.MOV")
        let other = try b.appending("b.JPG")
        await source.addFile(photo, data: Data(count: 12))
        await source.addFile(movie, data: Data(count: 50))
        await source.addFile(other, data: Data(count: 7))
        let browser = try model(first, source: source)
        browser.openFolder(.root, force: true)
        try await settle(browser)
        XCTAssertEqual(browser.currentFolder, .root)
        XCTAssertEqual(browser.preview.bytes, 69)
        XCTAssertEqual(browser.preview.sourceCount, 3)
        XCTAssertEqual(browser.copySummary, "Из DCIM · 3 шт. · 69 Б")
        browser.selectFolder(b)
        try await settle(browser)
        XCTAssertEqual(browser.currentFolder, b)
        XCTAssertEqual(browser.preview.bytes, 7)
        browser.updateTableSelection([other.storageKey])
        browser.toggleFolderCheckbox(b)
        try await settle(browser)
        XCTAssertEqual(browser.copyFolder, .root)
        XCTAssertEqual(browser.preview.bytes, 62)
        XCTAssertEqual(Set(browser.preview.plan.items.map(\.sourcePath)), [photo, movie])
        browser.toggleFolderCheckbox(b)
        browser.setFilter(.photos)
        try await settle(browser)
        XCTAssertEqual(browser.preview.sourceBytes, 19)
        XCTAssertEqual(browser.preview.newFiles, 2)
        let planned = browser.preview.plan
        let task = browser.previewTask
        browser.updateTableSelection([other.storageKey])
        XCTAssertEqual(browser.previewTask, task)
        XCTAssertEqual(browser.preview.plan, planned)
        XCTAssertEqual(browser.preview.sourceBytes, 19)
        XCTAssertEqual(browser.preview.newFiles, 2)
        browser.toggleSelectedChecked()
        try await settle(browser)
        XCTAssertEqual(browser.preview.plan.items.map(\.sourcePath), [photo])
        browser.toggleFolderCheckbox(.root)
        try await settle(browser)
        XCTAssertEqual(browser.preview.sourceBytes, 19)
        browser.toggleFolderCheckbox(.root)
        try await settle(browser)
        XCTAssertFalse(browser.copyButtonEnabled)
        browser.toggleFolderCheckbox(a)
        try await settle(browser)
        XCTAssertEqual(browser.preview.sourceBytes, 12)
        browser.toggleFolderCheckbox(.root)
        browser.toggleFolderCheckbox(.root)
        try await settle(browser)
        XCTAssertTrue(browser.preview.isEmpty)
        let calls = await source.listCalls
        XCTAssertEqual(calls.count, 4)
    }

    func testHighlightNeverChangesCheckedFilesOrRestartsPlanning() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try store(dir)
        try db.upsertDevice(deviceKey: key, displayName: "Phone", model: nil)
        let source = InMemoryDeviceSource()
        await source.addDirectory(a)
        let paths = try (1...3).map { try a.appending("\($0).JPG") }
        for (index, path) in paths.enumerated() {
            await source.addFile(path, data: Data(count: index + 1))
        }
        let browser = try model(db, source: source)
        browser.openFolder(a, force: true)
        try await settle(browser)
        browser.toggleChecked(try XCTUnwrap(browser.currentEntries.first { $0.path == paths[2] }))
        try await settle(browser)
        let plan = browser.preview.plan
        XCTAssertEqual(Set(plan.items.map(\.sourcePath)), Set(paths.prefix(2)))
        for rows in [[paths[0]], [paths[2]], [paths[1], paths[2]], []] {
            browser.updateTableSelection(Set(rows.map(\.storageKey)))
            XCTAssertEqual(browser.preview.plan, plan)
            XCTAssertEqual(browser.preview.sourceCount, 2)
            XCTAssertEqual(browser.preview.newFiles, 2)
            XCTAssertEqual(browser.preview.sourceBytes, 3)
            XCTAssertEqual(browser.preview.bytes, 3)
            XCTAssertTrue(browser.copyButtonEnabled)
        }
        browser.uncheckAll()
        browser.updateTableSelection(Set(paths.map(\.storageKey)))
        XCTAssertTrue(browser.preview.isEmpty)
        XCTAssertFalse(browser.copyButtonEnabled)
    }

    func testRootChecksAcrossFoldersAndRemovesMissingBranchesOnRestart() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try store(dir)
        try db.upsertDevice(deviceKey: key, displayName: "Phone", model: nil)
        let source = InMemoryDeviceSource()
        let rootFile = PathComponents(storageKey: "cover.JPG")
        let first = try a.appending("item.JPG")
        let second = try b.appending("item.JPG")
        for path in [a, b] { await source.addDirectory(path) }
        for path in [rootFile, first, second] { await source.addFile(path, data: Data(count: 10)) }
        let browser = try model(db, source: source)
        await browser.handle(.ready(try XCTUnwrap(browser.device)))
        try await settle(browser)
        XCTAssertEqual(browser.currentFolder, .root)
        XCTAssertEqual(total(browser), 30)
        XCTAssertEqual(Set(browser.preview.plan.items.map(\.sourcePath)), [rootFile, first, second])
        XCTAssertEqual(Set(browser.preview.plan.items.map(\.targetRelativePath)).count, 3)
        browser.uncheckAll()
        XCTAssertFalse(browser.copyButtonEnabled)
        browser.toggleHeaderCheckbox()
        XCTAssertEqual(browser.preview.sourceCount, 3)
        browser.toggleChecked(try XCTUnwrap(browser.visibleEntries.first { $0.path == first }))
        XCTAssertEqual(Set(browser.preview.plan.items.map(\.sourcePath)), [rootFile, second])
        browser.selectFolder(b)
        try await settle(browser)
        let updated = InMemoryDeviceSource()
        await updated.addDirectory(a)
        await updated.addFile(first, data: Data(count: 10))
        let reopened = try model(db, source: updated, session: 2)
        await reopened.handle(.ready(try XCTUnwrap(reopened.device)))
        XCTAssertEqual(reopened.currentFolder, .root)
        XCTAssertEqual(reopened.currentEntries.count, 3)
        try await settle(reopened)
        XCTAssertEqual(reopened.currentEntries.map(\.path), [first])
        XCTAssertEqual(reopened.preview.sourceBytes, 10)
        XCTAssertEqual(total(reopened), 10)
    }

    func testCopyButtonWritesOnlyCheckedClosedBranchAndRechecksDestination() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let db = try store(dir)
        try db.upsertDevice(deviceKey: key, displayName: "Phone", model: nil)
        let output = dir.appendingPathComponent("out")
        try FileManager.default.createDirectory(at: output, withIntermediateDirectories: false)
        let target = try DestinationInspector.inspect(url: output, destinationID: "target")
        try db.saveDestination(target.record)
        let source = InMemoryDeviceSource()
        for folder in [a, b] {
            await source.addDirectory(folder)
            await source.addFile(try folder.appending("item.JPG"), data: Data(repeating: 3, count: 15),
                                 modified: Date(timeIntervalSince1970: 123456))
        }
        let browser = try model(db, source: source, target: target)
        browser.openFolder(.root, force: true)
        try await settle(browser)
        browser.toggleFolderCheckbox(b)
        try await settle(browser)
        browser.updateTableSelection([try b.appending("item.JPG").storageKey])
        try await settle(browser)
        XCTAssertTrue(browser.copyButtonEnabled)
        XCTAssertEqual(browser.preview.bytes, 15)
        browser.startCopy()
        for _ in 0..<500 where browser.lastSummary == nil {
            try await Task.sleep(for: .milliseconds(10))
        }
        try await settle(browser)
        XCTAssertEqual(browser.lastSummary?.newFiles, 1)
        XCTAssertEqual(try db.latestJob(deviceKey: key)?.selectedPaths, [.root])
        let copied = output.appendingPathComponent("100APPLE/item.JPG")
        XCTAssertEqual(try Data(contentsOf: copied), Data(repeating: 3, count: 15))
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.appendingPathComponent("101APPLE/item.JPG").path))
        XCTAssertEqual(browser.preview.skipped, 1)
        XCTAssertEqual(browser.preview.bytes, 0)
        XCTAssertEqual(browser.preview.sourceBytes, 15)
        try FileManager.default.removeItem(at: copied)
        browser.rebuildPreview()
        try await settle(browser)
        XCTAssertEqual(browser.preview.skipped, 0)
        XCTAssertEqual(browser.preview.bytes, 15)
        XCTAssertEqual(browser.preview.newFiles, 1)
    }
}
#endif
