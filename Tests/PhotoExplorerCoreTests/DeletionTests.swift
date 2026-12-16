import XCTest
import CryptoKit
@testable import PhotoExplorerCore

final class DeletionTests: XCTestCase {
    func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func completedJob(deviceKey: String, destinationID: String, makeJPEG: Bool = false, keepHEIC: Bool = false) -> JobRecord {
        JobRecord(
            deviceKey: deviceKey,
            destinationID: destinationID,
            launch: .button,
            configuration: JobConfiguration(makeJPEG: makeJPEG, keepHEIC: keepHEIC),
            selectedPaths: [PathComponents("100APPLE")],
            state: .completed
        )
    }

    func item(jobID: String, path: String, size: Int64, hash: String, state: ItemState = .done, outputIsJPEG: Bool = false) -> JobItem {
        JobItem(
            jobID: jobID,
            sourcePath: PathComponents(path),
            sourceVersion: SourceVersion(type: FileEntry.extensionOf(path), size: size, modified: Date(timeIntervalSince1970: 1_700_000_000)),
            targetRelativePath: PathComponents(path),
            state: state,
            expectedSize: size,
            expectedSHA256: hash,
            outputIsJPEG: outputIsJPEG
        )
    }

    func testPlannerExcludesUnsafeCompositions() {
        let job = completedJob(deviceKey: "dev", destinationID: "dest")
        let single = TestSupport.entry("100APPLE/IMG_1.JPG", size: 10, quality: .original)
        let live = TestSupport.entry("100APPLE/IMG_2.HEIC", quality: .original, liveGroup: "g", role: .photo)
        let burst = TestSupport.entry("100APPLE/IMG_3.JPG", quality: .original, burst: "b")
        let reduced = TestSupport.entry("100APPLE/IMG_4.JPG", quality: .reduced)
        let recent = TestSupport.entry("100APPLE/IMG_5.JPG", quality: .original, trash: .recent)
        let unknown = TestSupport.entry("100APPLE/IMG_6.JPG", quality: .unknown)
        let raw = TestSupport.entry("100APPLE/IMG_7.DNG", quality: .original)
        let jpegPair = TestSupport.entry("100APPLE/IMG_7.JPG", quality: .original)
        let adjusted = TestSupport.entry("100APPLE/IMG_8.JPG", quality: .original)
        var adjustedWithRelation = adjusted
        adjustedWithRelation.relations.hasAdjustment = true
        let shared = TestSupport.entry("100APPLE/IMG_9.JPG", quality: .original)
        var sharedWithRelation = shared
        sharedWithRelation.relations.sharedAlbum = true
        let entries = [single, live, burst, reduced, recent, unknown, raw, jpegPair, adjustedWithRelation, sharedWithRelation]
        let items = entries.map { entry in
            item(jobID: job.id, path: entry.path.string, size: entry.size ?? 0, hash: "hash")
        }
        let summary = JobSummary(jobID: job.id, newFiles: entries.count, isComplete: true)
        let selection = DeletionPlanner.makeSelection(
            job: job,
            items: items,
            entries: entries,
            summary: summary,
            destinationReachable: true
        )
        XCTAssertEqual(selection.candidates.map(\.displayPath), ["100APPLE/IMG_1.JPG"])
        XCTAssertEqual(selection.exclusions.count, entries.count - 1)
    }

    func testPlannerExcludesJPEGOnlyMode() {
        let job = completedJob(deviceKey: "dev", destinationID: "dest", makeJPEG: true, keepHEIC: false)
        let heic = TestSupport.entry("100APPLE/IMG_1.HEIC", quality: .original)
        let items = [item(jobID: job.id, path: heic.path.string, size: 10, hash: "h", outputIsJPEG: true)]
        let selection = DeletionPlanner.makeSelection(
            job: job,
            items: items,
            entries: [heic],
            summary: JobSummary(jobID: job.id, isComplete: true),
            destinationReachable: true
        )
        XCTAssertTrue(selection.candidates.isEmpty)
    }

    func testCoordinatorDeletesOnlySelectedOnce() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let data = Data(repeating: 5, count: 1000)
        let path = PathComponents("100APPLE/IMG_1.JPG")
        let entry = TestSupport.entry("100APPLE/IMG_1.JPG", size: 1000, quality: .original)
        let source = InMemoryDeviceSource()
        await source.addFile(path, data: data, modified: entry.modified)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("100APPLE"), withIntermediateDirectories: true)
        try data.write(to: dir.appendingPathComponent("100APPLE/IMG_1.JPG"))
        let job = completedJob(deviceKey: "dev", destinationID: dest.destinationID)
        try store.saveJob(job)
        let jobItem = item(jobID: job.id, path: path.string, size: 1000, hash: sha(data))
        try store.upsertItems([jobItem])
        let candidate = DeletionCandidate(item: jobItem, displayPath: path.string, size: 1000, sourceVersion: jobItem.sourceVersion)
        let selection = DeletionSelection(jobID: job.id, candidates: [candidate], exclusions: [])
        let gateway = FakeDeletionGateway()
        await gateway.add(path, version: jobItem.sourceVersion)
        let consent = DeletionConsent(
            jobID: job.id,
            sessionID: "s",
            selected: [path.storageKey],
            destinationID: dest.destinationID
        )
        let coordinator = DeletionCoordinator()
        let report = await coordinator.execute(
            job: job,
            selection: selection,
            consent: consent,
            source: source,
            destination: dest,
            store: store,
            gateway: gateway,
            device: DeviceIdentity(stableID: "stable", displayName: "iPhone")
        ) { _, _ in }
        XCTAssertEqual(report.verifiedCount, 1)
        let deleteCalls = await gateway.deleteCalls
        XCTAssertEqual(deleteCalls.count, 1)
        let attempts = try store.deletionAttempts(jobID: job.id)
        XCTAssertEqual(attempts.first?.state, .succeeded)
        XCTAssertFalse(consent.consume())
    }

    func testCoordinatorRefusesChangedSourceBeforeRequest() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let data = Data(repeating: 5, count: 1000)
        let path = PathComponents("100APPLE/IMG_2.JPG")
        let entry = TestSupport.entry("100APPLE/IMG_2.JPG", size: 1000, quality: .original)
        let source = InMemoryDeviceSource()
        await source.addFile(path, data: data, modified: entry.modified)
        try FileManager.default.createDirectory(at: dir.appendingPathComponent("100APPLE"), withIntermediateDirectories: true)
        try data.write(to: dir.appendingPathComponent("100APPLE/IMG_2.JPG"))
        let job = completedJob(deviceKey: "dev", destinationID: dest.destinationID)
        try store.saveJob(job)
        let jobItem = item(jobID: job.id, path: path.string, size: 1000, hash: sha(Data(repeating: 9, count: 1000)))
        try store.upsertItems([jobItem])
        let selection = DeletionSelection(
            jobID: job.id,
            candidates: [DeletionCandidate(item: jobItem, displayPath: path.string, size: 1000, sourceVersion: jobItem.sourceVersion)],
            exclusions: []
        )
        let gateway = FakeDeletionGateway()
        await gateway.add(path, version: jobItem.sourceVersion)
        let report = await DeletionCoordinator().execute(
            job: job,
            selection: selection,
            consent: DeletionConsent(jobID: job.id, sessionID: "s", selected: [path.storageKey], destinationID: dest.destinationID),
            source: source,
            destination: dest,
            store: store,
            gateway: gateway,
            device: DeviceIdentity(stableID: "stable", displayName: "iPhone")
        ) { _, _ in }
        XCTAssertEqual(report.failedCount, 1)
        let refusedCalls = await gateway.deleteCalls
        XCTAssertEqual(refusedCalls.count, 0)
    }

    func testUnknownResponseStopsRemainingRequests() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let dest = try TestSupport.destination(in: dir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let job = completedJob(deviceKey: "dev", destinationID: dest.destinationID)
        try store.saveJob(job)
        var items: [JobItem] = []
        let source = InMemoryDeviceSource()
        let gateway = FakeDeletionGateway()
        for index in 0..<3 {
            let path = PathComponents("100APPLE/IMG_\(index).JPG")
            let data = Data(repeating: UInt8(index), count: 50)
            let entry = TestSupport.entry("100APPLE/IMG_\(index).JPG", size: 50, quality: .original)
            await source.addFile(path, data: data, modified: entry.modified)
            try FileManager.default.createDirectory(at: dir.appendingPathComponent("100APPLE"), withIntermediateDirectories: true)
            try data.write(to: dir.appendingPathComponent("100APPLE/IMG_\(index).JPG"))
            let jobItem = item(jobID: job.id, path: path.string, size: 50, hash: sha(data))
            items.append(jobItem)
            await gateway.add(path, version: jobItem.sourceVersion)
        }
        try store.upsertItems(items)
        await gateway.setResultOverride(.unknown)
        let selection = DeletionSelection(
            jobID: job.id,
            candidates: items.map { DeletionCandidate(item: $0, displayPath: $0.sourcePath.string, size: 50, sourceVersion: $0.sourceVersion) },
            exclusions: []
        )
        let report = await DeletionCoordinator().execute(
            job: job,
            selection: selection,
            consent: DeletionConsent(
                jobID: job.id,
                sessionID: "s",
                selected: Set(items.map { $0.sourcePath.storageKey }),
                destinationID: dest.destinationID
            ),
            source: source,
            destination: dest,
            store: store,
            gateway: gateway,
            device: DeviceIdentity(stableID: "stable", displayName: "iPhone")
        ) { _, _ in }
        let calls = await gateway.deleteCalls
        XCTAssertEqual(calls.count, 1)
        XCTAssertEqual(report.unknownCount, 3)
    }
}
