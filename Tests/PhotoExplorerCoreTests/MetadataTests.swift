import Darwin
import XCTest
import SQLite3
@testable import PhotoExplorerCore

final class MetadataTests: XCTestCase {
    func createLibrary(at url: URL) throws {
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let schema = """
        CREATE TABLE ZASSET (
            Z_PK INTEGER PRIMARY KEY,
            ZDIRECTORY TEXT,
            ZFILENAME TEXT,
            ZKINDSUBTYPE INTEGER,
            ZTRASHEDSTATE INTEGER,
            ZBURSTUUID TEXT
        );
        CREATE TABLE ZINTERNALRESOURCE (
            ZASSET INTEGER,
            ZLOCALAVAILABILITY INTEGER,
            ZUNIFORMTYPEIDENTIFIER TEXT,
            ZSOURCEFILENAME TEXT,
            ZRESOURCETYPE INTEGER,
            ZDATASTORESUBTYPE INTEGER
        );
        INSERT INTO ZASSET VALUES (1, '100APPLE', 'IMG_1.HEIC', 0, 0, 'BURST-1');
        INSERT INTO ZASSET VALUES (2, '100APPLE', 'IMG_1.MOV', 0, 0, NULL);
        INSERT INTO ZASSET VALUES (3, '100APPLE', 'IMG_2.HEIC', 0, 0, 'BURST-1');
        INSERT INTO ZASSET VALUES (4, '100APPLE', 'IMG_3.PNG', 10, 0, NULL);
        INSERT INTO ZASSET VALUES (5, '100APPLE', 'IMG_4.MOV', 103, 0, NULL);
        INSERT INTO ZASSET VALUES (6, '100APPLE', 'IMG_5.PNG', 20, 1, NULL);
        INSERT INTO ZASSET VALUES (7, '100APPLE', 'IMG_6.JPG', 0, 0, NULL);
        INSERT INTO ZINTERNALRESOURCE VALUES (1, 1, 'public.heic', 'IMG_1.HEIC', 0, 0);
        INSERT INTO ZINTERNALRESOURCE VALUES (1, 1, 'com.apple.quicktime-movie', 'IMG_1.MOV', 1, 1);
        INSERT INTO ZINTERNALRESOURCE VALUES (2, 1, 'com.apple.quicktime-movie', 'IMG_1.MOV', 1, 1);
        INSERT INTO ZINTERNALRESOURCE VALUES (3, 0, 'public.heic', 'IMG_2.HEIC', 0, 2);
        INSERT INTO ZINTERNALRESOURCE VALUES (4, 1, 'public.png', 'IMG_3.PNG', 0, 0);
        INSERT INTO ZINTERNALRESOURCE VALUES (5, 1, 'com.apple.quicktime-movie', 'IMG_4.MOV', 1, 1);
        INSERT INTO ZINTERNALRESOURCE VALUES (6, 1, 'public.png', 'IMG_5.PNG', 0, 0);
        """
        XCTAssertEqual(sqlite3_exec(handle, schema, nil, nil, nil), SQLITE_OK)
    }

    func testParsesVerifiedLibraryStates() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appendingPathComponent("Photos.sqlite")
        try createLibrary(at: url)
        let snapshot = try PhotosLibraryReader.parse(databaseURL: url)
        XCTAssertTrue(snapshot.schemaSupported)
        let one = snapshot.assets["100APPLE/IMG_1.HEIC"]
        XCTAssertEqual(one?.quality, .original)
        XCTAssertEqual(one?.screenshot, .unknown)
        XCTAssertEqual(one?.livePhotoVideoFile, "IMG_1.MOV")
        XCTAssertEqual(one?.burstGroupID, "BURST-1")
        let two = snapshot.assets["100APPLE/IMG_2.HEIC"]
        XCTAssertEqual(two?.quality, .reduced)
        let screenshot = snapshot.assets["100APPLE/IMG_3.PNG"]
        XCTAssertEqual(screenshot?.screenshot, .yes)
        let recording = snapshot.assets["100APPLE/IMG_4.MOV"]
        XCTAssertEqual(recording?.screenshot, .no)
        let trashed = snapshot.assets["100APPLE/IMG_5.PNG"]
        XCTAssertEqual(trashed?.trash, .recent)
        let unknown = snapshot.assets["100APPLE/IMG_6.JPG"]
        XCTAssertEqual(unknown?.quality, .unknown)
    }

    func testUnsupportedSchemaReturnsUnknownInsteadOfGuessing() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appendingPathComponent("Photos.sqlite")
        var handle: OpaquePointer?
        sqlite3_open(url.path, &handle)
        sqlite3_exec(handle, "CREATE TABLE ZASSET(Z_PK INTEGER, ZFILENAME TEXT);", nil, nil, nil)
        sqlite3_exec(handle, "CREATE TABLE ZINTERNALRESOURCE(ZASSET INTEGER);", nil, nil, nil)
        sqlite3_close(handle)
        let snapshot = try PhotosLibraryReader.parse(databaseURL: url)
        XCTAssertFalse(snapshot.schemaSupported)
        XCTAssertTrue(snapshot.assets.isEmpty)
    }

    func testFingerprintChangesWithWal() throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appendingPathComponent("Photos.sqlite")
        try createLibrary(at: url)
        let first = try PhotosLibraryReader.fingerprint(databaseURL: url)
        XCTAssertEqual(first.walSize, 0)
        try Data("wal data".utf8).write(to: URL(fileURLWithPath: url.path + "-wal"))
        let second = try PhotosLibraryReader.fingerprint(databaseURL: url)
        XCTAssertGreaterThan(second.walSize, 0)
        XCTAssertNotEqual(first, second)
    }

    func testCleanupAndRefreshPreserveAnotherActiveMetadataCopy() async throws {
        let root = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let other = root.appendingPathComponent(UUID().uuidString)
        let abandoned = root.appendingPathComponent(UUID().uuidString)
        for folder in [other, abandoned] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        }
        let copy = other.appendingPathComponent("Photos.sqlite")
        try createLibrary(at: copy)
        let data = try Data(contentsOf: copy)
        let fd = open(other.path, O_RDONLY | O_DIRECTORY | O_EXLOCK | O_NONBLOCK)
        guard fd >= 0 else { return XCTFail("Не удалось занять каталог активной копии") }
        defer { close(fd) }
        let service = MetadataService(tempRoot: root)
        await service.cleanup()
        XCTAssertTrue(FileManager.default.fileExists(atPath: copy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: abandoned.path))
        let device = InMemoryDeviceSource()
        await device.setMetadata(.main, data: data)
        let snapshot = try await service.refresh(device: device)
        XCTAssertTrue(snapshot.schemaSupported)
        XCTAssertEqual(try Data(contentsOf: copy), data)
    }

    func testMetadataServiceCopiesAndCleansTemporaryFiles() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appendingPathComponent("Photos.sqlite")
        try createLibrary(at: url)
        let mainData = try Data(contentsOf: url)
        let tempRoot = dir.appendingPathComponent("metadata-temp")
        let service = MetadataService(tempRoot: tempRoot)
        let source = InMemoryDeviceSource()
        await source.setMetadata(.main, data: mainData)
        let snapshot = try await service.refresh(device: source)
        XCTAssertTrue(snapshot.schemaSupported)
        XCTAssertEqual(snapshot.assets.count, 7)
        let leftovers = (try? FileManager.default.contentsOfDirectory(atPath: tempRoot.path)) ?? []
        XCTAssertTrue(leftovers.isEmpty)
    }

    func testMetadataServiceRejectsChangingDatabase() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let url = dir.appendingPathComponent("Photos.sqlite")
        try createLibrary(at: url)
        let mainData = try Data(contentsOf: url)
        let service = MetadataService(tempRoot: dir.appendingPathComponent("temp"))
        let source = InMemoryDeviceSource()
        await source.setMetadata(.main, data: mainData, modified: Date(timeIntervalSince1970: 10))
        // После первой проверки размер и время изменятся; имитируем это через источник.
        let changing = ChangingMetadataSource(data: mainData)
        do {
            _ = try await service.refresh(device: changing)
            XCTFail("ожидалось изменение медиатеки")
        } catch MetadataServiceError.changedDuringCopy {
        } catch {
            XCTFail("неожиданная ошибка \(error)")
        }
    }
    func testRetryAfterMainChangeValidatesNewGeneration() async throws {
        let dir = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Photos.sqlite")
        try createLibrary(at: url)
        let changing = ChangingMetadataSource(data: try Data(contentsOf: url))
        let service = MetadataService(tempRoot: dir.appendingPathComponent("temp"))
        let result = try await service.refreshIfChanged(device: changing, cachedGeneration: nil)
        XCTAssertEqual(result?.snapshot.assets["100APPLE/IMG_3.PNG"]?.quality, .original)
        let warm = try await service.refreshIfChanged(device: changing, cachedGeneration: result?.generation)
        XCTAssertNil(warm)
        let attempts = await changing.opens
        XCTAssertEqual(attempts, 2)
    }

    func testChangingLibraryStopsAfterThreeAttemptsAndRemovesCopies() async throws {
        let dir = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let temp = dir.appendingPathComponent("temp")
        let service = MetadataService(tempRoot: temp)
        let changing = ChangingMetadataSource(data: Data(count: 64), continuous: true)
        do {
            _ = try await service.refreshIfChanged(device: changing, cachedGeneration: nil)
            XCTFail("Нельзя применять несогласованную копию")
        } catch MetadataServiceError.changedDuringCopy {}
        let attempts = await changing.opens
        XCTAssertEqual(attempts, 3)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: temp.path).isEmpty)
    }

    func testCancellationStopsMetadataRetries() async throws {
        let dir = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let service = MetadataService(tempRoot: dir.appendingPathComponent("temp"))
        let changing = ChangingMetadataSource(data: Data(count: 64), continuous: true)
        let request = Task {
            try await service.refreshIfChanged(device: changing, cachedGeneration: nil)
        }
        for _ in 0..<100 {
            if await changing.opens > 0 { break }
            try await Task.sleep(for: .milliseconds(5))
        }
        request.cancel()
        do {
            _ = try await request.value
            XCTFail("Ожидалась отмена проверки")
        } catch is CancellationError {}
        let attempts = await changing.opens
        XCTAssertEqual(attempts, 1)
    }

    func testWALChangeRetriesOnlyJournalAndIncludesNewPhoto() async throws {
        let dir = try TestSupport.temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("Photos.sqlite")
        try createLibrary(at: url)
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(url.path, &handle), SQLITE_OK)
        defer { sqlite3_close(handle) }
        let sql = """
        PRAGMA journal_mode=WAL;
        INSERT INTO ZASSET VALUES (8, '100APPLE', 'NEW.JPG', 0, 0, NULL);
        INSERT INTO ZINTERNALRESOURCE VALUES (8, 1, 'public.jpeg', 'NEW.JPG', 0, 0);
        """
        XCTAssertEqual(sqlite3_exec(handle, sql, nil, nil, nil), SQLITE_OK)
        let wal = try Data(contentsOf: URL(fileURLWithPath: url.path + "-wal"))
        let source = InMemoryDeviceSource()
        let date = Date(timeIntervalSince1970: 12345)
        await source.setMetadata(.main, data: try Data(contentsOf: url), modified: date)
        await source.setMetadata(.wal, data: Data(), modified: date)
        let changing = UpdatedJournal(source: source, wal: wal)
        let service = MetadataService(tempRoot: dir.appendingPathComponent("temp"))
        let result = try await service.refreshIfChanged(device: changing, cachedGeneration: nil)
        XCTAssertEqual(result?.snapshot.assets["100APPLE/NEW.JPG"]?.quality, .original)
        let warm = try await service.refreshIfChanged(device: changing, cachedGeneration: result?.generation)
        XCTAssertNil(warm)
        let opened = await changing.opened
        XCTAssertEqual(opened, [.main, .wal, .wal])
    }

    func testWalCopyParsesWithoutOriginalConnection() throws {
        let dir = try TestSupport.temporaryDirectory()
        let sourceURL = dir.appendingPathComponent("Photos.sqlite")
        var handle: OpaquePointer?
        XCTAssertEqual(sqlite3_open(sourceURL.path, &handle), SQLITE_OK)
        XCTAssertEqual(sqlite3_exec(handle, "PRAGMA journal_mode=WAL;", nil, nil, nil), SQLITE_OK)
        let schema = """
        CREATE TABLE ZASSET (Z_PK INTEGER PRIMARY KEY, ZDIRECTORY TEXT, ZFILENAME TEXT,
            ZKINDSUBTYPE INTEGER, ZTRASHEDSTATE INTEGER, ZBURSTUUID TEXT);
        CREATE TABLE ZINTERNALRESOURCE (ZASSET INTEGER, ZLOCALAVAILABILITY INTEGER,
            ZUNIFORMTYPEIDENTIFIER TEXT, ZSOURCEFILENAME TEXT, ZRESOURCETYPE INTEGER,
            ZDATASTORESUBTYPE INTEGER);
        INSERT INTO ZASSET VALUES (1, '100APPLE', 'IMG_1.HEIC', 0, 0, NULL);
        INSERT INTO ZINTERNALRESOURCE VALUES (1, 1, 'public.heic', 'IMG_1.HEIC', 0, 0);
        """
        XCTAssertEqual(sqlite3_exec(handle, schema, nil, nil, nil), SQLITE_OK)
        let copyDir = try TestSupport.temporaryDirectory()
        let copied = copyDir.appendingPathComponent("Photos.sqlite")
        try FileManager.default.copyItem(at: sourceURL, to: copied)
        let wal = URL(fileURLWithPath: sourceURL.path + "-wal")
        if FileManager.default.fileExists(atPath: wal.path) {
            try FileManager.default.copyItem(at: wal, to: URL(fileURLWithPath: copied.path + "-wal"))
        }
        sqlite3_close(handle)
        let snapshot = try PhotosLibraryReader.parse(databaseURL: copied)
        XCTAssertTrue(snapshot.schemaSupported)
        XCTAssertEqual(snapshot.assets["100APPLE/IMG_1.HEIC"]?.quality, .original)
    }

}

private actor ChangingMetadataSource: DeviceSource {
    let data: Data
    private(set) var opens = 0
    private let continuous: Bool

    init(data: Data, continuous: Bool = false) {
        self.data = data
        self.continuous = continuous
    }

    func list(_ path: PathComponents) async throws -> [RemoteFile] { [] }

    func stat(_ path: PathComponents) async throws -> RemoteFile {
        RemoteFile(path: path, size: Int64(data.count), modified: Date(timeIntervalSince1970: 1))
    }

    func open(_ path: PathComponents) async throws -> RemoteFileHandle {
        throw DeviceSourceError.missing
    }

    func hashRange(_ path: PathComponents, offset: Int64, length: Int64) async throws -> Data {
        throw DeviceSourceError.unsupported
    }

    func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile? {
        guard kind == .main else { return nil }
        let modified = Date(timeIntervalSince1970: Double(1 + (continuous ? opens : min(opens, 1))))
        return RemoteFile(
            path: PathComponents(unchecked: [kind.rawValue]),
            type: "sqlite",
            size: Int64(data.count),
            modified: modified
        )
    }

    func openMetadata(_ kind: MetadataKind) async throws -> RemoteFileHandle {
        opens += 1
        return ChangingHandle(path: PathComponents(unchecked: [kind.rawValue]), data: data)
    }
}

private final class ChangingHandle: RemoteFileHandle, @unchecked Sendable {
    let path: PathComponents
    let data: Data
    private var position = 0

    init(path: PathComponents, data: Data) {
        self.path = path
        self.data = data
    }

    var size: Int64 { Int64(data.count) }

    func read(limit: Int) async throws -> (data: Data, offset: Int64) {
        let start = position
        let end = min(data.count, start + limit)
        position = end
        return (Data(data[start..<end]), Int64(start))
    }

    func readAt(offset: Int64, limit: Int) async throws -> Data {
        Data(data[Int(offset)..<min(data.count, Int(offset) + limit)])
    }

    func close() async {}

}


private actor UpdatedJournal: DeviceSource {
    let source: InMemoryDeviceSource
    let wal: Data
    private(set) var opened: [MetadataKind] = []

    init(source: InMemoryDeviceSource, wal: Data) {
        self.source = source
        self.wal = wal
    }

    func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile? {
        try await source.statMetadata(kind)
    }

    func openMetadata(_ kind: MetadataKind) async throws -> RemoteFileHandle {
        opened.append(kind)
        let handle = try await source.openMetadata(kind)
        if opened == [.main, .wal] {
            await source.setMetadata(.wal, data: wal, modified: Date(timeIntervalSince1970: 12346))
        }
        return handle
    }

    func list(_ path: PathComponents) async throws -> [RemoteFile] { throw DeviceSourceError.unsupported }
    func stat(_ path: PathComponents) async throws -> RemoteFile { throw DeviceSourceError.unsupported }
    func open(_ path: PathComponents) async throws -> RemoteFileHandle { throw DeviceSourceError.unsupported }
    func hashRange(_ path: PathComponents, offset: Int64, length: Int64) async throws -> Data {
        throw DeviceSourceError.unsupported
    }
}
