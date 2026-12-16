import SQLite3
import XCTest
@testable import PhotoExplorerCore

final class MetadataRestartTests: XCTestCase {
    private let modified = Date(timeIntervalSince1970: 1_700_000_000)

    private func library(in dir: URL) throws -> Data {
        let url = dir.appendingPathComponent("Photos.sqlite")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = """
        CREATE TABLE ZASSET(Z_PK INTEGER PRIMARY KEY, ZDIRECTORY TEXT, ZFILENAME TEXT,
                            ZKINDSUBTYPE INTEGER, ZTRASHEDSTATE INTEGER);
        CREATE TABLE ZINTERNALRESOURCE(ZASSET INTEGER, ZLOCALAVAILABILITY INTEGER);
        INSERT INTO ZASSET VALUES (1, '100APPLE', 'A.JPG', 0, 0);
        INSERT INTO ZASSET VALUES (2, '100APPLE', 'A.MOV', 0, 0);
        """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        return try Data(contentsOf: url)
    }

    func testRestartReusesGenerationWithoutOpeningDatabaseAndDetectsWalChanges() async throws {
        let dir = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = try library(in: dir)
        let source = InMemoryDeviceSource()
        await source.setMetadata(.main, data: data, modified: modified)
        func refresh(_ cached: Int?) async throws -> Int? {
            let service = MetadataService(tempRoot: dir.appendingPathComponent("session"))
            return try await service.refreshIfChanged(device: source, cachedGeneration: cached)?.generation
        }

        let first = try await refresh(1)
        XCTAssertGreaterThan(try XCTUnwrap(first), 1)
        let warm = try await refresh(first)
        XCTAssertNil(warm)
        let reads = await source.metadataReads
        XCTAssertEqual(reads, 1)

        await source.setMetadata(.wal, data: Data(), modified: modified)
        let withWAL = try await refresh(first)
        XCTAssertGreaterThan(try XCTUnwrap(withWAL), 1)
        XCTAssertNotEqual(first, withWAL)
        let repeated = try await refresh(withWAL)
        XCTAssertNil(repeated)
        let readsWithWAL = await source.metadataReads
        XCTAssertEqual(readsWithWAL, 3)

        await source.setMetadata(.wal, data: Data(), modified: modified.addingTimeInterval(1))
        let changedWAL = try await refresh(withWAL)
        XCTAssertNotNil(changedWAL)
        XCTAssertNotEqual(changedWAL, withWAL)
        await source.setMetadata(.wal, data: Data(), present: false)
        let removedWAL = try await refresh(changedWAL)
        XCTAssertEqual(removedWAL, first)
        await source.setMetadata(.main, data: data, modified: modified.addingTimeInterval(1))
        let changedMain = try await refresh(removedWAL)
        XCTAssertNotNil(changedMain)
        XCTAssertNotEqual(changedMain, first)
    }

    func testWriteBetweenDatabaseAndWalProbesInvalidatesCacheHit() async throws {
        let dir = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let source = InMemoryDeviceSource()
        await source.setMetadata(.main, data: try library(in: dir), modified: modified)
        let service = MetadataService(tempRoot: dir.appendingPathComponent("session"))
        let old = try await service.refreshIfChanged(device: source, cachedGeneration: nil)
        let previous = try XCTUnwrap(old?.generation)
        let changing = ChangedAfterFirstProbe(source: source)
        let fresh = try await service.refreshIfChanged(device: changing, cachedGeneration: previous)
        XCTAssertNotEqual(try XCTUnwrap(fresh?.generation), previous)
        let reads = await source.metadataReads
        XCTAssertEqual(reads, 2)
    }

    func testUnknownTimeCannotValidateOldRows() async throws {
        let dir = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let data = try library(in: dir)
        let source = InMemoryDeviceSource()
        let service = MetadataService(tempRoot: dir.appendingPathComponent("session"))
        await source.setMetadata(.main, data: data)
        let first = try await service.refreshIfChanged(device: source, cachedGeneration: nil)
        XCTAssertEqual(first?.generation, 0)
        let second = try await service.refreshIfChanged(device: source, cachedGeneration: first?.generation)
        XCTAssertEqual(second?.generation, 0)
        await source.setMetadata(.main, data: data, modified: modified)
        await source.setMetadata(.wal, data: Data(), modified: Date(timeIntervalSince1970: 0))
        let third = try await service.refreshIfChanged(device: source, cachedGeneration: nil)
        XCTAssertEqual(third?.generation, 0)
        let reads = await source.metadataReads
        XCTAssertEqual(reads, 4)
    }

    func testDisappearingPairsAndBurstsAreRemovedFromPreviouslyMappedRows() throws {
        let dir = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        _ = try library(in: dir)
        let snapshot = try PhotosLibraryReader.parse(databaseURL: dir.appendingPathComponent("Photos.sqlite"))
        let old = [
            TestSupport.entry("100APPLE/A.JPG", liveGroup: "Live", role: .photo, burst: "Burst"),
            TestSupport.entry("100APPLE/A.MOV", liveGroup: "Live", role: .video)
        ]
        let current = MetadataMapper.apply(snapshot: snapshot, to: old, metadataGeneration: 42)
        XCTAssertEqual(current.count, 2)
        for file in current {
            XCTAssertEqual(file.metadataGeneration, 42)
            XCTAssertNil(file.relations.livePhotoGroupID)
            XCTAssertNil(file.relations.role)
            XCTAssertNil(file.relations.burstGroupID)
            XCTAssertNil(file.relations.burstSubfolderName)
        }
    }
}

private actor ChangedAfterFirstProbe: DeviceSource {
    private let source: InMemoryDeviceSource
    private var initial = true

    init(source: InMemoryDeviceSource) { self.source = source }

    func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile? {
        var file = try await source.statMetadata(kind)
        if kind == .main {
            if !initial, let time = file?.modified { file?.modified = time.addingTimeInterval(1) }
            initial = false
        }
        return file
    }

    func openMetadata(_ kind: MetadataKind) async throws -> RemoteFileHandle {
        try await source.openMetadata(kind)
    }

    func list(_ path: PathComponents) async throws -> [RemoteFile] { throw DeviceSourceError.unsupported }
    func stat(_ path: PathComponents) async throws -> RemoteFile { throw DeviceSourceError.unsupported }
    func open(_ path: PathComponents) async throws -> RemoteFileHandle { throw DeviceSourceError.unsupported }
    func hashRange(_ path: PathComponents, offset: Int64, length: Int64) async throws -> Data {
        throw DeviceSourceError.unsupported
    }
}
