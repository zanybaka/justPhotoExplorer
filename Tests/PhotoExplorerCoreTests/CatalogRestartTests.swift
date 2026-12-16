import XCTest
@testable import PhotoExplorerCore

final class CatalogRestartTests: XCTestCase {
    private func changes(_ store: TransferStore) throws -> Int64 {
        try store.queue.sync {
            try XCTUnwrap(store.db.queryOne("SELECT total_changes();") { $0.int(0) ?? 0 })
        }
    }

    private func weight(_ store: TransferStore, device: String) throws -> Int64 {
        try store.queue.sync {
            try XCTUnwrap(store.db.queryOne("SELECT weight FROM Device WHERE deviceKey = ?;",
                                           bind: [.text(device)]) { $0.int(0) ?? 0 })
        }
    }

    func testRestartAndRemovalOnlyWriteChangesForTenThousandFiles() throws {
        let directory = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let (initial, _) = try TestSupport.makeStore(directory: directory)
        try initial.upsertDevice(deviceKey: "dev", displayName: "Phone", model: nil)
        let parent = PathComponents("100APPLE")
        let entries = (1...10_000).map { TestSupport.entry("100APPLE/\($0).jpg", size: 2) }
        _ = try initial.applyCatalogSnapshot(deviceKey: "dev", parent: parent, entries: entries, generation: 1)
        initial.close()

        let (store, _) = try TestSupport.makeStore(directory: directory)
        defer { store.close() }
        let before = try changes(store)
        let sizes = try store.cachedFolderSizes(deviceKey: "dev")
        XCTAssertEqual(sizes[parent]?.bytes, 20_000)
        XCTAssertEqual(sizes[parent]?.count, 10_000)
        XCTAssertEqual(sizes[parent]?.complete, true)
        let unchanged = try store.applyCatalogSnapshot(deviceKey: "dev", parent: parent,
                                                       entries: entries, generation: 2)
        XCTAssertEqual(unchanged.unchanged, 10_000)
        try store.updateCatalogMetadataBatch(deviceKey: "dev", entries: entries)
        XCTAssertEqual(try changes(store), before)

        let removed = try store.applyCatalogSnapshot(deviceKey: "dev", parent: parent,
                                                     entries: Array(entries.dropLast(10)), generation: 3)
        XCTAssertEqual(removed.removed, 10)
        XCTAssertEqual(removed.unchanged, 9_990)
        // Десять удалений и одна поправка к весу устройства.
        XCTAssertEqual(try changes(store) - before, 11)
        XCTAssertEqual(try store.cachedFolderSizes(deviceKey: "dev")[parent]?.bytes, 19_980)
    }

    func testDirectSizesSkipServiceNamesAndIncludeUnknownFilesInCount() throws {
        let (store, url) = try TestSupport.makeStore()
        defer { store.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try store.upsertDevice(deviceKey: "dev", displayName: "Phone", model: nil)
        let entries = [TestSupport.entry("root.jpg", size: 7), TestSupport.entry(".hidden", size: 100),
                       FileEntry(path: PathComponents("unknown.mov")), TestSupport.entry("missing", size: -1)]
        _ = try store.applyCatalogSnapshot(deviceKey: "dev", parent: .root, entries: entries, generation: 1)
        for folder in ["A", "A/B", ".hidden", "A/.hidden/more"] {
            _ = try store.applyCatalogSnapshot(deviceKey: "dev", parent: PathComponents(folder),
                                               entries: [TestSupport.entry("\(folder)/item.jpg", size: 4)], generation: 1)
        }
        let sizes = try store.cachedFolderSizes(deviceKey: "dev")
        XCTAssertEqual(sizes.count, 3)
        XCTAssertEqual(sizes[.root]?.bytes, 7)
        XCTAssertEqual(sizes[.root]?.complete, false)
        XCTAssertEqual(sizes[.root]?.count, 3)
        XCTAssertEqual(sizes[PathComponents("A")]?.bytes, 4)
        XCTAssertEqual(sizes[PathComponents("A/B")]?.bytes, 4)
        var updated = entries
        updated[2].size = 0
        updated[3].size = 0
        _ = try store.applyCatalogSnapshot(deviceKey: "dev", parent: .root, entries: updated, generation: 2)
        XCTAssertEqual(try store.cachedFolderSizes(deviceKey: "dev")[.root]?.complete, true)
    }

    func testRemovalKeepsNamesakesOtherDevicesAndCopyHistory() throws {
        let (store, url) = try TestSupport.makeStore()
        defer { store.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        let names = ["A_%", "a_%", "A_%!", "Ax1", "A_%2"]
        let folder = PathComponents(names[0])
        let item = TestSupport.entry("A_%/sub/img.jpg", size: 3)
        for key in ["a", "b"] {
            try store.upsertDevice(deviceKey: key, displayName: "Phone", model: nil)
            try store.applyFolderSnapshot(deviceKey: key, parent: .root, folders: names, generation: 1)
            try store.applyFolderSnapshot(deviceKey: key, parent: folder, folders: ["sub"], generation: 1)
            for name in names {
                _ = try store.applyCatalogSnapshot(deviceKey: key, parent: PathComponents(name),
                                                   entries: [TestSupport.entry("\(name)/img.jpg")], generation: 1)
            }
            _ = try store.applyCatalogSnapshot(deviceKey: key, parent: PathComponents("A_%/sub"),
                                               entries: [item], generation: 1)
        }
        let copy = CopyRecord(deviceKey: "a", sourcePath: item.path, sourceVersion: item.version,
                              destinationID: "disk", targetPath: item.path, sha256: "abc", size: 3)
        try store.recordCopy(copy)
        XCTAssertEqual(try store.catalogDescendants(deviceKey: "a", path: folder).count, 2)
        try store.applyFolderSnapshot(deviceKey: "a", parent: .root, folders: Array(names.dropFirst()), generation: 2)
        XCTAssertTrue(try store.catalogDescendants(deviceKey: "a", path: folder).isEmpty)
        XCTAssertEqual(try store.catalogDescendants(deviceKey: "a", path: .root).count, 4)
        XCTAssertEqual(try store.catalogDescendants(deviceKey: "b", path: folder).count, 2)
        XCTAssertEqual(try store.folders(deviceKey: "a").count, 4)
        XCTAssertEqual(try store.folders(deviceKey: "b").count, 6)
        XCTAssertEqual(try store.cachedFolderSizes(deviceKey: "b")[folder]?.count, 1)
        XCTAssertNil(try store.cachedFolderSizes(deviceKey: "a")[folder])
        XCTAssertEqual(try store.copies(deviceKey: "a", destinationID: "disk").map(\.sourcePath), [item.path])
        let remainingWeight = try weight(store, device: "a")
        try store.recalculateWeights()
        XCTAssertEqual(try weight(store, device: "a"), remainingWeight)
    }

    func testLegacyOrphanIsRemovedOnlyWhenItsParentIsReconciled() throws {
        let (store, url) = try TestSupport.makeStore()
        defer { store.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try store.upsertDevice(deviceKey: "dev", displayName: "Phone", model: nil)
        let old = TestSupport.entry("A/B/C/old.jpg")
        _ = try store.applyCatalogSnapshot(deviceKey: "dev", parent: PathComponents("A/B/C"),
                                           entries: [old], generation: 1)
        try store.applyFolderSnapshot(deviceKey: "dev", parent: .root, folders: ["A"], generation: 2)
        XCTAssertEqual(try store.folders(deviceKey: "dev"), [PathComponents("A")])
        XCTAssertEqual(try store.catalogDescendants(deviceKey: "dev", path: .root).count, 1)
        try store.applyFolderSnapshot(deviceKey: "dev", parent: PathComponents("A"), folders: [], generation: 2)
        XCTAssertTrue(try store.catalogDescendants(deviceKey: "dev", path: .root).isEmpty)
        XCTAssertEqual(try weight(store, device: "dev"), 0)
    }

    func testMetadataFingerprintRequiresAllRowsAndPersistsGenerationOnlyChanges() throws {
        let (store, url) = try TestSupport.makeStore()
        defer { store.close(); try? FileManager.default.removeItem(at: url.deletingLastPathComponent()) }
        try store.upsertDevice(deviceKey: "dev", displayName: "Phone", model: nil)
        XCTAssertNil(try store.cachedMetadataGeneration(deviceKey: "dev"))
        var rows = [TestSupport.entry("a.jpg"), TestSupport.entry("b.jpg")]
        for generation in [0, 1, 2, 3] {
            for i in rows.indices { rows[i].metadataGeneration = generation }
            _ = try store.applyCatalogSnapshot(deviceKey: "dev", parent: .root, entries: rows, generation: generation)
            XCTAssertEqual(try store.cachedMetadataGeneration(deviceKey: "dev"), generation > 1 ? generation : nil)
        }
        rows[0].metadataGeneration = 4
        try store.updateCatalogMetadataBatch(deviceKey: "dev", entries: [rows[0]])
        XCTAssertNil(try store.cachedMetadataGeneration(deviceKey: "dev"))
        try store.updateCatalogMetadata(deviceKey: "dev", path: rows[1].path, quality: .unknown,
                                        screenshot: .unknown, trash: .normal, relations: .none, metadataGeneration: 4)
        XCTAssertEqual(try store.cachedMetadataGeneration(deviceKey: "dev"), 4)
        rows[0].relations.burstGroupID = "group"
        try store.updateCatalogMetadataBatch(deviceKey: "dev", entries: [rows[0]])
        let mappedWeight = try weight(store, device: "dev")
        try store.recalculateWeights()
        XCTAssertEqual(try weight(store, device: "dev"), mappedWeight)
        try store.clearMetadata(deviceKey: "dev")
        XCTAssertNil(try store.cachedMetadataGeneration(deviceKey: "dev"))
        let clearedWeight = try weight(store, device: "dev")
        try store.recalculateWeights()
        XCTAssertEqual(try weight(store, device: "dev"), clearedWeight)
    }
}
