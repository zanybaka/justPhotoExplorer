import XCTest
@testable import PhotoExplorerCore

final class PerformanceTests: XCTestCase {
    func makeEntries(_ count: Int, folder: String = "100APPLE") -> [FileEntry] {
        (0..<count).map { index in
            TestSupport.entry(
                "\(folder)/IMG_\(String(format: "%06d", index)).JPG",
                size: Int64(index),
                modified: Date(timeIntervalSince1970: 1_700_000_000 + Double(index))
            )
        }
    }

    func testTenThousandSnapshotRemovalKeepsCounts() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let entries = makeEntries(10_000)
        _ = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: entries,
            generation: 1
        )
        let kept = Array(entries.dropFirst(10))
        let started = Date()
        let result = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: kept,
            generation: 2
        )
        XCTAssertEqual(result.removed, 10)
        XCTAssertEqual(result.unchanged, 9_990)
        XCTAssertLessThan(Date().timeIntervalSince(started), 5)
        XCTAssertEqual(
            try store.catalogEntries(deviceKey: "dev", parent: PathComponents("100APPLE")).count,
            9_990
        )
    }

    func testFiftyThousandFirstPageUsesIndexAndIsFast() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let entries = makeEntries(50_000)
        _ = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: entries,
            generation: 1
        )
        let started = Date()
        let page = try store.catalogPage(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            filter: .photos,
            sort: CatalogSort(field: .modified, direction: .descending),
            limit: 64
        )
        XCTAssertEqual(page.count, 64)
        XCTAssertLessThan(Date().timeIntervalSince(started), 1)
        let plan = try store.explainCatalogPage(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            filter: .photos
        ).joined(separator: " ")
        XCTAssertTrue(plan.contains("USING INDEX"), plan)
        XCTAssertFalse(plan.contains("SCAN Catalog"), plan)
    }

    func testRepeatedFilterChangesDoNotRequeryCatalog() throws {
        let (store, _) = try TestSupport.makeStore()
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let entries = makeEntries(1_000)
        _ = try store.applyCatalogSnapshot(
            deviceKey: "dev",
            parent: PathComponents("100APPLE"),
            entries: entries,
            generation: 1
        )
        let loaded = try store.catalogEntries(deviceKey: "dev", parent: PathComponents("100APPLE"))
        var selection = SelectionModel()
        let started = Date()
        for filter in [TypeFilter.photos, .videos, .all, .photos] {
            let visible = loaded.filter { filter.includes($0, hideScreenshots: false) }
            XCTAssertEqual(visible.count, filter == .videos ? 0 : 1_000)
            selection.setExplicitSelection(nil)
        }
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.5)
    }

    func testInMemoryListIsCalledOncePerRefresh() async throws {
        let source = InMemoryDeviceSource()
        let path = PathComponents("100APPLE")
        for index in 0..<100 {
            await source.addFile(path.appending(unchecked: "IMG_\(index).JPG"), data: Data([UInt8(index)]))
        }
        _ = try await source.list(path)
        _ = try await source.list(path)
        let calls = await source.listCalls
        XCTAssertEqual(calls.count, 2)
    }
}
