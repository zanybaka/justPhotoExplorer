#if DEBUG
import AVKit
import SwiftUI
import AVFoundation
import XCTest
import PhotoExplorerLink
@testable import PhotoExplorerCore
@testable import PhotoExplorerApp

@MainActor
final class PhoneMovieStreamTests: XCTestCase {
    func testPlayerSeeksToTailWithoutReadingWholeMovie() async throws {
        let source = try SparseMovie(data: await makeMovie())
        let stream = try await PhoneMovieStream.open(source.file.entry, from: source)
        defer { stream.stop() }
        stream.player.play()
        for _ in 0..<500 where stream.item.status == .unknown {
            try await Task.sleep(for: .milliseconds(10))
        }
        guard stream.item.status == .readyToPlay else {
            return XCTFail("Статус проигрывателя \(stream.item.status.rawValue) \(String(describing: stream.item.error))")
        }
        let target = CMTime(value: 2, timescale: 1)
        let moved = await stream.player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        XCTAssertTrue(moved)
        XCTAssertGreaterThanOrEqual(stream.player.currentTime().seconds, 1.99)
        for _ in 0..<150 where stream.player.currentTime().seconds <= 2.01 {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertGreaterThan(stream.player.currentTime().seconds, 2.01)
        stream.stop()
        try await assertClosed(source)
        let final = await source.stats
        XCTAssertGreaterThan(final.maxOffset, Int64(UInt32.max))
        // Для ролика нужны начальные кадры и индекс в конце, но не содержимое блока free.
        XCTAssertLessThanOrEqual(final.bytes, 4 * Int64(PhoneMovieStream.blockSize))
        XCTAssertLessThanOrEqual(final.calls, 4)
        XCTAssertLessThanOrEqual(final.maxBlock, PhoneMovieStream.blockSize)
        XCTAssertEqual(final.maxInFlight, 1)
    }

    func testUnsupportedVideoDoesNotReadPhone() async throws {
        let source = InMemoryDeviceSource()
        let path = try PathComponents(["101APPLE", "MOVIE.MKV"])
        do {
            _ = try await PhoneMovieStream.open(FileEntry(path: path), from: source)
            XCTFail("Для неподдерживаемого формата нужен локальный просмотр")
        } catch PhoneMovieStream.Failure.unsupported {}
        let reads = await source.readCalls
        XCTAssertEqual(reads, 0)
    }

    func testFailedReadDoesNotTriggerSequentialDownload() async throws {
        let source = try SparseMovie(data: nil, disconnected: true)
        let stream = try await PhoneMovieStream.open(source.file.entry, from: source)
        defer { stream.stop() }
        stream.player.play()
        for _ in 0..<200 where stream.item.status == .unknown {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertEqual(stream.item.status, .failed)
        let stats = await source.stats
        XCTAssertGreaterThan(stats.calls, 0)
        XCTAssertEqual(stats.bytes, 0)
    }

    func testCloseStopsPendingRequestAndReleasesHandleOnce() async throws {
        let source = try SparseMovie(data: nil)
        let stream = try await PhoneMovieStream.open(source.file.entry, from: source)
        stream.player.play()
        for _ in 0..<200 where await source.stats.maxInFlight == 0 {
            try await Task.sleep(for: .milliseconds(10))
        }
        stream.stop()
        stream.stop()
        try await assertClosed(source)
        let final = await source.stats
        XCTAssertEqual(final.maxInFlight, 1)
        XCTAssertEqual(final.bytes, 0)
    }

    func testUnverifiedVideoIgnoresCopyHistoryAndRejectsChangedSource() async throws {
        let source = InMemoryDeviceSource()
        let path = try PathComponents(["101APPLE", "MOVIE.MP4"])
        await source.addFile(path, data: Data([1, 2]))
        let entry = try await source.stat(path).entry
        let device = LinkedDevice(identity: DeviceIdentity(stableID: "test", displayName: "Phone"),
            sessionID: 1, deviceKey: "test", source: source)
        let model = AppModel(testDevice: device, folder: .root, target: nil,
            defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        model.currentEntries = [entry]
        model.updateTableSelection([entry.id])
        model.previewSelection()
        for _ in 0..<100 where model.phonePreview == nil { try await Task.sleep(for: .milliseconds(5)) }
        guard case let .video(video, link) = model.phonePreview?.content else {
            return XCTFail("Ожидался просмотр видео")
        }
        await source.addFile(path, data: Data([1, 2, 3]))
        do {
            _ = try await PhoneMovieStream.open(video, from: link)
            XCTFail("Ожидался отказ при изменении видео")
        } catch PhonePhotoPreview.Failure.changed {}
        let reads = await source.readCalls
        XCTAssertEqual(reads, 0)
        XCTAssertNil(model.destination)
        XCTAssertNil(model.activeJob)
        XCTAssertTrue(model.copyStatuses.isEmpty)
        XCTAssertEqual(model.tableSelection, [entry.id])
    }

    func testNativeVideoSheet() async throws {
        guard ProcessInfo.processInfo.environment["PHOTO_WINDOW_SNAPSHOTS"] != nil else {
            throw XCTSkip("Для проверки листа видео требуется сеанс macOS с PHOTO_WINDOW_SNAPSHOTS")
        }
        _ = NSApplication.shared
        let source = try SparseMovie(data: await makeMovie())
        let model = AppModel(testDevice: nil, folder: .root, target: nil,
            defaults: try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString)))
        let host = NSHostingView(rootView: MainWindowView(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 650),
                              styleMask: [.titled, .closable, .resizable], backing: .buffered, defer: false)
        host.sizingOptions = []
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        try await Task.sleep(for: .milliseconds(200))
        model.phonePreview = PhonePhotoPreview(content: .video(source.file.entry, source))
        func find(_ view: NSView?) -> AVPlayerView? {
            guard let view else { return nil }
            if let player = view as? AVPlayerView { return player }
            for child in view.subviews { if let result = find(child) { return result } }
            return nil
        }
        for _ in 0..<200 {
            if let player = find(window.attachedSheet?.contentView)?.player,
               player.currentTime().seconds > 0 { break }
            try await Task.sleep(for: .milliseconds(20))
        }
        let panel = try XCTUnwrap(window.attachedSheet)
        let player = try XCTUnwrap(find(panel.contentView))
        XCTAssertGreaterThan(player.frame.width, 0)
        XCTAssertGreaterThan(player.player?.currentTime().seconds ?? 0, 0)
        let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber, context: nil,
            characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
        panel.sendEvent(key)
        for _ in 0..<50 where player.player?.rate != 0 { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNotNil(model.phonePreview)
        XCTAssertEqual(player.player?.rate, 0)
        model.phonePreview = nil
        for _ in 0..<100 where window.attachedSheet != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(window.attachedSheet)
        try await assertClosed(source)
    }

    private func assertClosed(_ source: SparseMovie) async throws {
        for _ in 0..<100 where await source.stats.closes == 0 { try await Task.sleep(for: .milliseconds(5)) }
        let stats = await source.stats
        XCTAssertEqual(stats.closes, 1)
        XCTAssertEqual(stats.inFlight, 0)
    }

    private func makeMovie() async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString + ".mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: 64, AVVideoHeightKey: 48
        ])
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input)
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<32 {
            while !input.isReadyForMoreMediaData && writer.status == .writing {
                try await Task.sleep(for: .milliseconds(1))
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(nil, 64, 48, kCVPixelFormatType_32BGRA, nil, &buffer)
            let pixels = try XCTUnwrap(buffer)
            CVPixelBufferLockBaseAddress(pixels, [])
            memset(CVPixelBufferGetBaseAddress(pixels), Int32(index * 8), CVPixelBufferGetDataSize(pixels))
            CVPixelBufferUnlockBaseAddress(pixels, [])
            XCTAssertTrue(adaptor.append(pixels, withPresentationTime: CMTime(value: Int64(index), timescale: 8)))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
        return try Data(contentsOf: url)
    }
}

/// Перед индексом moov вставлен виртуальный блок free размером 5 ГиБ.
/// Данные блока существуют только для диапазона, который запросил проигрыватель.
private actor SparseMovie: RemoteFileHandle, DeviceSource {
    struct Stats {
        var bytes: Int64 = 0
        var maxOffset: Int64 = 0
        var maxBlock = 0
        var calls = 0
        var maxInFlight = 0
        var inFlight = 0
        var closes = 0
    }

    let path: PathComponents
    let size: Int64
    let file: RemoteFile
    private let disconnected: Bool
    private let head: Data
    private let tail: Data
    private(set) var stats = Stats()

    init(data: Data?, disconnected: Bool = false) throws {
        self.disconnected = disconnected
        path = try PathComponents(["101APPLE", "MOVIE.MOV"])
        let gap: Int64 = 5 << 30
        if let data {
            let index = try XCTUnwrap(data.range(of: Data("moov".utf8), options: .backwards)).lowerBound - 4
            var header = Data([0, 0, 0, 1]) + Data("free".utf8)
            header += withUnsafeBytes(of: gap.bigEndian) { Data($0) }
            head = data.prefix(index) + header
            tail = Data(data.suffix(from: index))
        } else {
            head = Data()
            tail = Data()
        }
        size = Int64(data?.count ?? 0) + gap
        file = RemoteFile(path: path, size: size, modified: nil)
    }

    func readAt(offset: Int64, limit: Int) async throws -> Data {
        stats.inFlight += 1
        stats.calls += 1
        defer { stats.inFlight -= 1 }
        stats.maxInFlight = max(stats.maxInFlight, stats.inFlight)
        stats.maxBlock = max(stats.maxBlock, limit)
        stats.maxOffset = max(stats.maxOffset, offset)
        if disconnected { throw DeviceSourceError.disconnected }
        try await Task.sleep(for: head.isEmpty ? .seconds(10) : .milliseconds(4))
        guard offset >= 0, limit > 0, offset + Int64(limit) <= size else { throw DeviceSourceError.missing }
        var result = Data(count: limit)
        let requested = Int(offset)..<(Int(offset) + limit)
        for (start, bytes) in [(0, head), (Int(size) - tail.count, tail)] {
            let range = requested.clamped(to: start..<(start + bytes.count))
            if !range.isEmpty {
                result.replaceSubrange((range.lowerBound - Int(offset))..<(range.upperBound - Int(offset)),
                    with: bytes[(range.lowerBound - start)..<(range.upperBound - start)])
            }
        }
        stats.bytes += Int64(result.count)
        return result
    }

    func close() async { stats.closes += 1 }
    func stat(_ path: PathComponents) async throws -> RemoteFile { file }
    func open(_ path: PathComponents) async throws -> RemoteFileHandle { self }
    func list(_ path: PathComponents) async throws -> [RemoteFile] { [file] }
    func read(limit: Int) async throws -> (data: Data, offset: Int64) { throw DeviceSourceError.unsupported }
    func hashRange(_ path: PathComponents, offset: Int64, length: Int64) async throws -> Data {
        throw DeviceSourceError.unsupported
    }
    func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile? { nil }
    func openMetadata(_ kind: MetadataKind) async throws -> RemoteFileHandle { throw DeviceSourceError.unsupported }
}
#endif
