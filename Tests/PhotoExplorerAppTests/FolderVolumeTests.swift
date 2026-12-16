#if DEBUG
import AppKit
import SwiftUI
import XCTest
import PhotoExplorerCore
import PhotoExplorerLink
@testable import PhotoExplorerApp

@MainActor
final class FolderVolumeTests: XCTestCase {
    private let a = PathComponents(storageKey: "100APPLE")
    private let b = PathComponents(storageKey: "100APPLE/Album")
    private let c = PathComponents(storageKey: "101APPLE")

    private func volume(_ sizes: [Int64?], confirmed: Bool = true) -> FolderVolume {
        FolderVolume(entries: sizes.enumerated().map {
            FileEntry(path: .init(storageKey: "IMG_\($0.offset).HEIC"), size: $0.element)
        }, confirmed: confirmed)
    }

    func testCountsFilesAndSubfoldersOnceUntilAllAreKnown() async {
        var direct: [PathComponents: FolderVolume] = [.root: volume([1]), a: volume([2, 3]), b: volume([4])]
        var visibility = FolderVisibility()
        func totals() -> [PathComponents: FolderVolume] {
            FolderVolume.totals(folders: [b, a, b, c], direct: direct, visibility: visibility)
        }
        XCTAssertEqual(totals()[a], volume([9]))
        XCTAssertEqual(totals()[.root], volume([10], confirmed: false))
        XCTAssertNil(totals()[c]?.caption)
        direct[c] = volume([5], confirmed: false)
        XCTAssertEqual(totals()[.root]?.caption, "Часть · 15 Б")
        direct[c] = volume([5, nil])
        XCTAssertEqual(totals()[.root]?.complete, false)
        direct[c] = volume([7])
        XCTAssertEqual(totals()[.root]?.caption, "17 Б")
        visibility.record(a, hasVisibleEntries: false)
        XCTAssertEqual(totals()[.root]?.caption, "8 Б")
        XCTAssertEqual(totals()[a]?.caption, "0 Б")
        let remaining = FolderVolume.totals(folders: [c], direct: direct, visibility: FolderVisibility())
        XCTAssertEqual(remaining[.root]?.caption, "8 Б")
    }

    func testUnknownAndServiceEntriesDoNotGiveFalseTotals() async {
        XCTAssertNil(volume([nil, -1]).caption)
        XCTAssertFalse(volume([Int64.max, 1]).complete)
        let hidden = FileEntry(path: .init(storageKey: ".DS_Store"), size: 15)
        let root = FolderVolume(entries: [hidden], confirmed: true)
        let totals = FolderVolume.totals(folders: [.init(storageKey: ".Trash")], direct: [.root: root],
                                         visibility: FolderVisibility())
        XCTAssertEqual(totals[.root]?.caption, "0 Б")
    }

    func testRefreshReplacesSizesWithoutAdditionalUSBReadsAndClearsOnDisconnect() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let store = try TransferStore(url: scratch.appendingPathComponent("test.sqlite"),
                                      keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 1, count: 32)))
        let source = InMemoryDeviceSource()
        let device = LinkedDevice(identity: DeviceIdentity(stableID: "test", displayName: "Phone"),
                                  sessionID: 1, deviceKey: "test", source: source)
        try store.upsertDevice(deviceKey: "test", displayName: "Phone", model: nil)
        let model = AppModel(testDevice: device, folder: a, target: nil,
                             defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), store: store)
        let file = try a.appending("image.jpg")
        for size in [25, 13] {
            await source.addFile(file, data: Data(repeating: 1, count: size))
            model.openFolder(a, force: true)
            XCTAssertEqual(model.folderVolumes[a]?.complete, false)
            for _ in 0..<100 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertEqual(model.folderVolumes[a], volume([Int64(size)]))
        }
        let calls = await source.listCalls
        let reads = await source.readCalls
        XCTAssertEqual(calls, [a.storageKey, a.storageKey])
        XCTAssertEqual(reads, 0)
        await model.handle(.absent)
        XCTAssertTrue(model.folderVolumes.isEmpty)
    }

    private func makeBrowser(_ source: InMemoryDeviceSource, scratch: URL) throws -> AppModel {
        let store = try TransferStore(url: scratch.appendingPathComponent("test.sqlite"),
                                      keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 1, count: 32)))
        let device = LinkedDevice(identity: DeviceIdentity(stableID: "test", displayName: "Phone"),
                                  sessionID: 1, deviceKey: "test", source: source)
        try store.upsertDevice(deviceKey: "test", displayName: "Phone", model: nil)
        return AppModel(testDevice: device, folder: .root, target: nil,
                        defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)), store: store)
    }

    private func finish(_ model: AppModel) async throws {
        for _ in 0..<200 where model.isRefreshing || model.isProbingFolders {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.isRefreshing || model.isProbingFolders)
        XCTAssertNil(model.refreshError)
    }

    private func total(_ model: AppModel) -> FolderVolume? {
        FolderVolume.totals(folders: model.folders, direct: model.folderVolumes,
                            visibility: model.folderVisibility)[.root]
    }

    func testClosedFoldersContributeWithoutClicksOrMediaReads() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = InMemoryDeviceSource()
        let empty = try a.appending("Empty")
        for path in [a, b, c, empty, PathComponents(storageKey: ".Trash")] { await source.addDirectory(path) }
        await source.addFile(try b.appending("clip.mov"), data: Data(count: 40))
        await source.addFile(try a.appending("a.jpg"), data: Data(count: 12))
        await source.addFile(try c.appending("c.jpg"), data: Data(count: 3))
        await source.addFile(try empty.appending(".hidden"), data: Data(count: 200))
        let model = try makeBrowser(source, scratch: scratch)
        model.filter = .photos
        model.openFolder(.root, force: true)
        try await finish(model)
        XCTAssertEqual(model.currentFolder, .root)
        XCTAssertEqual(model.currentEntries.map(\.name).sorted(), ["a.jpg", "c.jpg", "clip.mov"])
        XCTAssertEqual(model.visibleEntries.map(\.name).sorted(), ["a.jpg", "c.jpg"])
        XCTAssertEqual(model.folderVolumes[empty]?.caption, "0 Б")
        XCTAssertEqual(total(model)?.caption, "55 Б")
        let calls = await source.listCalls
        XCTAssertEqual(calls.sorted(), ["", a.storageKey, b.storageKey, c.storageKey].sorted())
        let reads = await source.readCalls
        XCTAssertEqual(reads, 0)
        await source.addFile(try b.appending("clip.mov"), data: Data(count: 7))
        model.selectFolder(.root)
        try await finish(model)
        let revisited = await source.listCalls
        XCTAssertEqual(revisited, calls)
        model.refreshCurrentFolder()
        try await finish(model)
        XCTAssertEqual(total(model)?.caption, "22 Б")
    }

    func testForegroundNavigationTakesPriorityAndDisconnectStopsPendingWork() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = InMemoryDeviceSource()
        for path in [a, c] {
            await source.addDirectory(path)
            await source.addFile(try path.appending("f.heic"), data: Data(count: 5))
        }
        let model = try makeBrowser(source, scratch: scratch)
        model.isPreparingCopy = true
        model.openFolder(.root, force: true)
        for _ in 0..<100 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.isProbingFolders)
        let first = await source.listCalls
        XCTAssertEqual(first, [""])
        model.selectFolder(a)
        model.isPreparingCopy = false
        try await finish(model)
        XCTAssertEqual(model.currentFolder, a)
        XCTAssertEqual(total(model)?.caption, "10 Б")
        let calls = await source.listCalls
        XCTAssertEqual(calls.sorted(), ["", a.storageKey, c.storageKey])
        model.selectFolder(.root)
        try await finish(model)
        model.isPreparingCopy = true
        model.refreshCurrentFolder()
        for _ in 0..<100 where model.isRefreshing { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.isProbingFolders)
        await model.handle(.absent)
        model.isPreparingCopy = false
        try await finish(model)
        XCTAssertTrue(model.folderVolumes.isEmpty)
        XCTAssertTrue(model.folders.isEmpty)
    }

    func testReconnectOpensRootDespiteSavedFolderAndListsEachFolderOnce() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = InMemoryDeviceSource()
        for path in [a, c] { await source.addDirectory(path) }
        await source.addFile(try a.appending("f.jpg"), data: Data(count: 9))
        await source.addFile(try c.appending("item.mov"), data: Data(count: 4))
        let model = try makeBrowser(source, scratch: scratch)
        let device = try XCTUnwrap(model.device)
        try model.store?.saveBrowserState(deviceKey: device.deviceKey, path: a)
        await model.handle(.ready(device))
        try await finish(model)
        XCTAssertEqual(model.currentFolder, .root)
        XCTAssertEqual(model.currentEntries.count, 2)
        XCTAssertEqual(total(model)?.caption, "13 Б")
        let calls = await source.listCalls
        XCTAssertEqual(calls.sorted(), ["", a.storageKey, c.storageKey])
    }

    func testClearingHistoryInvalidatesOutstandingListing() async throws {
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: scratch) }
        let source = InMemoryDeviceSource()
        await source.addDirectory(a)
        let model = try makeBrowser(source, scratch: scratch)
        model.openFolder(.root, force: true)
        XCTAssertTrue(model.isRefreshing)
        let result = await model.confirmClearHistory(keys: ["test"], presentAlert: false)
        XCTAssertEqual(result?.title, "История очищена")
        for _ in 0..<10 { await Task.yield() }
        try await finish(model)
        XCTAssertTrue(model.folders.isEmpty)
        XCTAssertTrue(model.folderVolumes.isEmpty)
        XCTAssertEqual(try model.store?.folders(deviceKey: "test"), [])
    }

    func testSizeFitsBelowTitleInStandardSidebar() async throws {
        _ = NSApplication.shared
        let model = AppModel(testDevice: nil, folder: a, target: nil,
                             defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        model.folders = [a, b, c]
        model.folderVolumes = [.root: volume([]), a: volume([1_240_000_000])]
        let metrics = UKFrame.MacMetrics()
        let host = NSHostingView(rootView: FolderTreeView(model: model))
        let size = NSSize(width: metrics.sidebarWidth, height: 7 * metrics.actionSize)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        defer { window.close() }
        host.layoutSubtreeIfNeeded()
        func outline(in view: NSView) -> NSOutlineView? {
            if let tree = view as? NSOutlineView { return tree }
            return view.subviews.compactMap { outline(in: $0) }.first
        }
        let tree = try XCTUnwrap(outline(in: host))
        for row in 0...1 {
            let cell = try XCTUnwrap(tree.view(atColumn: 0, row: row, makeIfNecessary: true) as? NSTableCellView)
            cell.layoutSubtreeIfNeeded()
            let title = try XCTUnwrap(cell.textField)
            let label = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }.first { $0 !== title })
            XCTAssertTrue(label.stringValue.hasPrefix("Часть"))
            XCTAssertTrue(cell.bounds.contains(label.frame))
            XCTAssertTrue(cell.bounds.contains(title.frame))
            XCTAssertFalse(title.frame.intersects(label.frame))
            XCTAssertGreaterThanOrEqual(label.frame.width, label.intrinsicContentSize.width)
        }
    }
}
#endif
