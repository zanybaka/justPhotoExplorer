import XCTest
import CryptoKit
@testable import PhotoExplorerCore

final class CopyTests: XCTestCase {
    func makeJob(deviceKey: String, destination: DestinationLocation) -> JobRecord {
        JobRecord(
            deviceKey: deviceKey,
            destinationID: destination.destinationID,
            launch: .button,
            configuration: JobConfiguration(),
            selectedPaths: [PathComponents("100APPLE")],
            state: .copying
        )
    }

    func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testBasicCopyAndRecord() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let data = Data((0..<300_000).map { UInt8($0 % 251) })
        let source = InMemoryDeviceSource()
        let path = PathComponents("100APPLE/IMG_0001.JPG")
        await source.addFile(path, data: data, modified: Date(timeIntervalSince1970: 1_700_000_000))
        let job = makeJob(deviceKey: "dev", destination: dest)
        try store.saveJob(job)
        var item = JobItem(
            jobID: job.id,
            sourcePath: path,
            sourceVersion: SourceVersion(type: "JPG", size: Int64(data.count), modified: Date(timeIntervalSince1970: 1_700_000_000)),
            targetRelativePath: PathComponents("100APPLE/IMG_0001.JPG"),
            expectedSize: Int64(data.count)
        )
        try store.upsertItems([item])
        let writer = DestinationWriter(
            destination: dest,
            store: store,
            configuration: WriterConfiguration(chunkCommitSize: 50_000, readBlockSize: 64_000)
        )
        let outcome = try await writer.copy(item: &item, from: source) { _ in } isCancelled: { false }
        guard case .done(let hash, let bytes) = outcome else {
            return XCTFail("неожиданный результат \(outcome)")
        }
        XCTAssertEqual(bytes, Int64(data.count))
        XCTAssertEqual(hash, sha(data))
        let copied = try Data(contentsOf: dir.appendingPathComponent("100APPLE/IMG_0001.JPG"))
        XCTAssertEqual(copied, data)
        let record = try store.copyRecord(
            deviceKey: "dev",
            sourcePath: path,
            version: item.sourceVersion,
            destinationID: dest.destinationID,
            targetPath: item.targetRelativePath
        )
        XCTAssertNotNil(record)
        XCTAssertEqual(record?.sha256, hash)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("100APPLE/.IMG_0001.JPG.\(item.partName ?? "x").part").path))
        XCTAssertEqual(item.state, .done)
    }

    func testResumeFromVerifiedPart() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let data = Data((0..<400_000).map { UInt8(($0 * 7) % 251) })
        let path = PathComponents("100APPLE/IMG_0002.MOV")
        let source = InMemoryDeviceSource()
        let modified = Date(timeIntervalSince1970: 1_700_000_100)
        await source.addFile(path, data: data, modified: modified)
        let job = makeJob(deviceKey: "dev", destination: dest)
        try store.saveJob(job)
        let partName = ".IMG_0002.MOV.test.part"
        let targetDir = dir.appendingPathComponent("100APPLE")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let firstHalf = Int64(data.count / 2)
        try data.prefix(Int(firstHalf)).write(to: targetDir.appendingPathComponent(partName))
        var item = JobItem(
            jobID: job.id,
            sourcePath: path,
            sourceVersion: SourceVersion(type: "MOV", size: Int64(data.count), modified: modified),
            targetRelativePath: PathComponents("100APPLE/IMG_0002.MOV"),
            state: .transferring,
            expectedSize: Int64(data.count),
            confirmedLength: firstHalf,
            partName: partName
        )
        try store.upsertItems([item])
        let chunkHash = sha(Data(data.prefix(Int(firstHalf))))
        try store.appendChunk(
            jobID: job.id,
            itemPath: path,
            chunk: ChunkRecord(start: 0, length: firstHalf, sha256: chunkHash),
            confirmedLength: firstHalf
        )
        let writer = DestinationWriter(
            destination: dest,
            store: store,
            configuration: WriterConfiguration(chunkCommitSize: 64_000, readBlockSize: 64_000)
        )
        let readCallsBefore = await source.readCalls
        let outcome = try await writer.copy(item: &item, from: source) { _ in } isCancelled: { false }
        guard case .done(let hash, _) = outcome else {
            return XCTFail("неожиданный результат \(outcome)")
        }
        XCTAssertEqual(hash, sha(data))
        let readCallsAfter = await source.readCalls
        XCTAssertLessThan(readCallsAfter - readCallsBefore, data.count)
        XCTAssertEqual(try Data(contentsOf: targetDir.appendingPathComponent("IMG_0002.MOV")), data)
    }

    func testTamperedPartRestartsWithoutMixing() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let data = Data((0..<200_000).map { UInt8($0 % 240) })
        let path = PathComponents("100APPLE/IMG_0003.JPG")
        let source = InMemoryDeviceSource()
        let modified = Date(timeIntervalSince1970: 1_700_000_200)
        await source.addFile(path, data: data, modified: modified)
        let job = makeJob(deviceKey: "dev", destination: dest)
        try store.saveJob(job)
        let partName = ".IMG_0003.JPG.test.part"
        let targetDir = dir.appendingPathComponent("100APPLE")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        var corrupted = Data(data.prefix(100_000))
        corrupted[500] ^= 0xFF
        try corrupted.write(to: targetDir.appendingPathComponent(partName))
        var item = JobItem(
            jobID: job.id,
            sourcePath: path,
            sourceVersion: SourceVersion(type: "JPG", size: Int64(data.count), modified: modified),
            targetRelativePath: PathComponents("100APPLE/IMG_0003.JPG"),
            state: .transferring,
            expectedSize: Int64(data.count),
            confirmedLength: 100_000,
            partName: partName
        )
        try store.upsertItems([item])
        try store.appendChunk(
            jobID: job.id,
            itemPath: path,
            chunk: ChunkRecord(start: 0, length: 100_000, sha256: sha(Data(data.prefix(100_000)))),
            confirmedLength: 100_000
        )
        let writer = DestinationWriter(
            destination: dest,
            store: store,
            configuration: WriterConfiguration(chunkCommitSize: 64_000, readBlockSize: 32_000)
        )
        let outcome = try await writer.copy(item: &item, from: source) { _ in } isCancelled: { false }
        guard case .done(let hash, _) = outcome else {
            return XCTFail("неожиданный результат \(outcome)")
        }
        XCTAssertEqual(hash, sha(data))
        XCTAssertEqual(try Data(contentsOf: targetDir.appendingPathComponent("IMG_0003.JPG")), data)
    }

    func testConflictDoesNotReplaceExistingFile() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let targetDir = dir.appendingPathComponent("100APPLE")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let existing = Data("чужой файл".utf8)
        try existing.write(to: targetDir.appendingPathComponent("IMG_0004.JPG"))
        let data = Data(repeating: 3, count: 1000)
        let path = PathComponents("100APPLE/IMG_0004.JPG")
        let source = InMemoryDeviceSource()
        let modified = Date(timeIntervalSince1970: 1_700_000_400)
        await source.addFile(path, data: data, modified: modified)
        let job = makeJob(deviceKey: "dev", destination: dest)
        try store.saveJob(job)
        var item = JobItem(
            jobID: job.id,
            sourcePath: path,
            sourceVersion: SourceVersion(type: "JPG", size: Int64(data.count), modified: modified),
            targetRelativePath: PathComponents("100APPLE/IMG_0004.JPG"),
            expectedSize: Int64(data.count)
        )
        try store.upsertItems([item])
        let writer = DestinationWriter(destination: dest, store: store)
        let outcome = try await writer.copy(item: &item, from: source) { _ in } isCancelled: { false }
        guard case .conflict = outcome else {
            return XCTFail("ожидался конфликт, получено \(outcome)")
        }
        XCTAssertEqual(try Data(contentsOf: targetDir.appendingPathComponent("IMG_0004.JPG")), existing)
    }

    func testCopiedBeforeSkipsTransfer() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let data = Data(repeating: 9, count: 5000)
        let path = PathComponents("100APPLE/IMG_0005.JPG")
        let modified = Date(timeIntervalSince1970: 1_700_000_500)
        let version = SourceVersion(type: "JPG", size: Int64(data.count), modified: modified)
        let targetDir = dir.appendingPathComponent("100APPLE")
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        try data.write(to: targetDir.appendingPathComponent("IMG_0005.JPG"))
        try store.recordCopy(CopyRecord(
            deviceKey: "dev",
            sourcePath: path,
            sourceVersion: version,
            destinationID: dest.destinationID,
            targetPath: PathComponents("100APPLE/IMG_0005.JPG"),
            sha256: sha(data),
            size: Int64(data.count)
        ))
        let job = makeJob(deviceKey: "dev", destination: dest)
        try store.saveJob(job)
        let source = InMemoryDeviceSource()
        await source.addFile(path, data: data, modified: modified)
        var item = JobItem(
            jobID: job.id,
            sourcePath: path,
            sourceVersion: version,
            targetRelativePath: PathComponents("100APPLE/IMG_0005.JPG"),
            expectedSize: Int64(data.count)
        )
        try store.upsertItems([item])
        let writer = DestinationWriter(destination: dest, store: store)
        let outcome = try await writer.copy(item: &item, from: source) { _ in } isCancelled: { false }
        XCTAssertEqual(outcome, .copiedBefore)
        let reads = await source.readCalls
        XCTAssertEqual(reads, 0)
    }

    func testCumulativeChunkHashesAndFinalHashMatch() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let data = Data((0..<250_000).map { UInt8($0 % 255) })
        let path = PathComponents("100APPLE/IMG_0006.HEIC")
        let source = InMemoryDeviceSource()
        await source.addFile(path, data: data)
        let job = makeJob(deviceKey: "dev", destination: dest)
        try store.saveJob(job)
        var item = JobItem(
            jobID: job.id,
            sourcePath: path,
            sourceVersion: SourceVersion(type: "HEIC", size: Int64(data.count), modified: nil),
            targetRelativePath: PathComponents("100APPLE/IMG_0006.HEIC"),
            expectedSize: Int64(data.count)
        )
        try store.upsertItems([item])
        let writer = DestinationWriter(
            destination: dest,
            store: store,
            configuration: WriterConfiguration(chunkCommitSize: 100_000, readBlockSize: 70_000)
        )
        let outcome = try await writer.copy(item: &item, from: source) { _ in } isCancelled: { false }
        guard case .done = outcome else { return XCTFail("\(outcome)") }
        XCTAssertEqual(try store.chunks(jobID: job.id, itemPath: path).count, 0)
        XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent("100APPLE/IMG_0006.HEIC")), data)
    }

    func testCoordinatorRunsPlanAndSummarizes() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let source = InMemoryDeviceSource()
        let photo = TestSupport.entry("100APPLE/IMG_1.JPG", size: 1000)
        let video = TestSupport.entry("100APPLE/IMG_2.MOV", size: 2000)
        await source.addFile(photo.path, data: Data(repeating: 1, count: 1000), modified: photo.modified)
        await source.addFile(video.path, data: Data(repeating: 2, count: 2000), modified: video.modified)
        let job = makeJob(deviceKey: "dev", destination: dest)
        let plan = CopyPlan(items: [
            PlannedCopy(sourcePath: photo.path, sourceVersion: photo.version, targetRelativePath: PathComponents("100APPLE/IMG_1.JPG"), outputKind: .original, category: .photo, size: 1000, exportFrames: false),
            PlannedCopy(sourcePath: video.path, sourceVersion: video.version, targetRelativePath: PathComponents("100APPLE/IMG_2.MOV"), outputKind: .original, category: .video, size: 2000, exportFrames: false)
        ])
        let coordinator = CopyCoordinator(writerConfiguration: WriterConfiguration(chunkCommitSize: 512, readBlockSize: 512))
        let summary = await coordinator.run(job: job, plan: plan, source: source, destination: dest, store: store) { _ in }
        XCTAssertEqual(summary.newFiles, 2)
        XCTAssertEqual(summary.errors, 0)
        XCTAssertEqual(summary.conflicts, 0)
        XCTAssertTrue(summary.isComplete)
        XCTAssertEqual(try store.loadJob(id: job.id)?.state, .completed)
    }

    func testCoordinatorResumesOnlyMatchingVerifiedPart() async throws {
        enum Scenario: CaseIterable {
            case intact, shortened, tampered, linked, movedTarget, changedVersion, otherDestination, otherDevice
        }
        for scenario in Scenario.allCases {
            let dir = try TestSupport.temporaryDirectory()
            defer { try? FileManager.default.removeItem(at: dir) }
            var destination = try TestSupport.destination(in: dir)
            let (store, _) = try TestSupport.makeStore(directory: dir)
            try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
            var job = makeJob(deviceKey: "dev", destination: destination)
            job.state = .paused
            try store.saveJob(job)
            let block = 4096
            let bytes = Data(repeating: 3, count: block * 4) + Data(repeating: 7, count: block)
            let entry = TestSupport.entry("100APPLE/IMG_3.MOV", size: Int64(bytes.count))
            let target = PathComponents(entry.name)
            let prefix = Data(bytes.prefix(block * 4))
            let partName = ".IMG_3.MOV.\(UUID().uuidString).part"
            let partURL = dir.appendingPathComponent(partName)
            var partial = prefix
            if scenario == .shortened { partial.removeLast() }
            if scenario == .tampered { partial[0] ^= 0xFF }
            try partial.write(to: partURL)
            if scenario == .linked {
                try FileManager.default.linkItem(at: partURL, to: dir.appendingPathComponent("linked"))
            }
            let item = JobItem(jobID: job.id, sourcePath: entry.path, sourceVersion: entry.version,
                               targetRelativePath: target, expectedSize: entry.version.size, partName: partName)
            try store.upsertItems([item])
            let length = Int64(prefix.count)
            try store.appendChunk(jobID: job.id, itemPath: entry.path,
                                  chunk: ChunkRecord(start: 0, length: length, sha256: sha(prefix)),
                                  confirmedLength: length)

            job.attempt += 1
            job.state = .copying
            var planned = PlannedCopy(sourcePath: entry.path, sourceVersion: entry.version,
                                      targetRelativePath: target, outputKind: .original, category: .video,
                                      size: entry.version.size, livePhotoGroupID: "live", exportFrames: true)
            if scenario == .movedTarget { planned.targetRelativePath = PathComponents("different.MOV") }
            if scenario == .changedVersion { planned.sourceVersion.modified = Date(timeIntervalSince1970: 2) }
            if scenario == .otherDevice { job.deviceKey = "other" }
            if scenario == .otherDestination {
                destination.destinationID = "elsewhere"
                job.destinationID = destination.destinationID
            }
            let source = InMemoryDeviceSource()
            await source.addFile(entry.path, data: bytes, modified: planned.sourceVersion.modified)
            let coordinator = CopyCoordinator(writerConfiguration: WriterConfiguration(readBlockSize: block))
            let result = await coordinator.run(job: job, plan: CopyPlan(items: [planned]), source: source,
                                               destination: destination, store: store) { _ in }
            let saved = try XCTUnwrap(store.items(jobID: job.id).first)
            let reads = await source.readCalls
            if scenario == .otherDestination || scenario == .otherDevice {
                XCTAssertFalse(result.isComplete)
                XCTAssertEqual(reads, 0)
                XCTAssertEqual(saved.partName, partName)
                XCTAssertEqual(try Data(contentsOf: partURL), partial)
                continue
            }
            XCTAssertTrue(result.isComplete, "\(scenario)")
            XCTAssertTrue(saved.isFrameSource)
            XCTAssertEqual(try Data(contentsOf: dir.appendingPathComponent(planned.targetRelativePath.string)), bytes)
            if scenario == .intact {
                XCTAssertEqual(saved.partName, partName)
                XCTAssertFalse(FileManager.default.fileExists(atPath: partURL.path))
                // Запрос позиции, последний блок и проверка конца файла.
                XCTAssertEqual(reads, 3)
            } else {
                XCTAssertNotEqual(saved.partName, partName, "\(scenario)")
                XCTAssertEqual(try Data(contentsOf: partURL), partial, "\(scenario)")
                XCTAssertEqual(reads, bytes.count / block + 1, "\(scenario)")
            }
        }
    }

    func testDeviceFailurePausesJobInsteadOfFailingFiles() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let source = InMemoryDeviceSource()
        let photo = TestSupport.entry("100APPLE/IMG_1.JPG", size: 1000)
        await source.addFile(photo.path, data: Data(repeating: 1, count: 1000), modified: photo.modified)
        await source.setFailure(.disconnected)
        let job = makeJob(deviceKey: "dev", destination: dest)
        let plan = CopyPlan(items: [
            PlannedCopy(sourcePath: photo.path, sourceVersion: photo.version,
                        targetRelativePath: PathComponents("100APPLE/IMG_1.JPG"),
                        outputKind: .original, category: .photo, size: 1000)
        ])
        let coordinator = CopyCoordinator()
        let summary = await coordinator.run(job: job, plan: plan, source: source, destination: dest, store: store) { _ in }
        XCTAssertFalse(summary.isComplete)
        let stored = try store.loadJob(id: job.id)
        XCTAssertEqual(stored?.state, .paused)
        XCTAssertEqual(stored?.pauseReason, .disconnected)
        let items = try store.items(jobID: job.id)
        XCTAssertEqual(items.first?.state, .planned)
    }

}