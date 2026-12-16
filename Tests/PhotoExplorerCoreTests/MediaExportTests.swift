import XCTest
import ImageIO
import UniformTypeIdentifiers
import CoreGraphics
import AVFoundation
import CryptoKit
@testable import PhotoExplorerCore

final class MediaExportTests: XCTestCase {
    func makeCGImage(width: Int = 96, height: Int = 64) -> CGImage? {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let context = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: colorSpace,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        context.setFillColor(CGColor(red: 0.2, green: 0.5, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        context.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.1, alpha: 1))
        context.fill(CGRect(x: 10, y: 10, width: width / 2, height: height / 2))
        return context.makeImage()
    }

    func writeImage(_ image: CGImage, to url: URL, type: UTType) -> Bool {
        guard let destination = CGImageDestinationCreateWithURL(url as CFURL, type.identifier as CFString, 1, nil) else {
            return false
        }
        CGImageDestinationAddImage(destination, image, [
            kCGImagePropertyOrientation: 1
        ] as CFDictionary)
        return CGImageDestinationFinalize(destination)
    }

    func sha(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    func testJPEGConversionFromHEIC() async throws {
        guard let image = makeCGImage() else { return XCTFail("нет изображения") }
        let dir = try TestSupport.temporaryDirectory()
        let heicURL = dir.appendingPathComponent("source.heic")
        guard writeImage(image, to: heicURL, type: .heic) else {
            throw XCTSkip("HEIC-кодирование недоступно на этой машине")
        }
        let heicData = try Data(contentsOf: heicURL)
        let destinationDir = dir.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let dest = try TestSupport.destination(in: destinationDir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let job = JobRecord(
            deviceKey: "dev",
            destinationID: dest.destinationID,
            launch: .button,
            configuration: JobConfiguration(makeJPEG: true),
            selectedPaths: [PathComponents("100APPLE")],
            state: .copying
        )
        try store.saveJob(job)
        let path = PathComponents("100APPLE/IMG_1.HEIC")
        let version = SourceVersion(type: "HEIC", size: Int64(heicData.count), modified: Date(timeIntervalSince1970: 1))
        var item = JobItem(
            jobID: job.id,
            sourcePath: path,
            sourceVersion: version,
            targetRelativePath: PathComponents("100APPLE/IMG_1.jpg"),
            state: .planned,
            expectedSize: Int64(heicData.count),
            outputIsJPEG: true
        )
        try store.upsertItems([item])
        let source = InMemoryDeviceSource()
        await source.addFile(path, data: heicData, modified: version.modified)
        let result = try await ImageIOJPEGExporter().export(
            item: &item,
            source: source,
            destination: dest,
            store: store,
            progress: { _ in },
            isCancelled: { false }
        )
        guard case .done(let sourceHash, _) = result else {
            return XCTFail("неожиданный результат \(result)")
        }
        XCTAssertEqual(sourceHash, sha(heicData))
        let jpegURL = destinationDir.appendingPathComponent("100APPLE/IMG_1.jpg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: jpegURL.path))
        guard let check = CGImageSourceCreateWithURL(jpegURL as CFURL, nil),
              let decoded = CGImageSourceCreateImageAtIndex(check, 0, nil) else {
            return XCTFail("JPEG не декодируется")
        }
        XCTAssertEqual(decoded.width, image.width)
        XCTAssertEqual(decoded.height, image.height)
        let record = try store.jpegExport(jobID: job.id, itemPath: path)
        XCTAssertEqual(record?.state, "done")
        XCTAssertEqual(record?.size, Int64((try FileManager.default.attributesOfItem(atPath: jpegURL.path)[.size] as? NSNumber)?.int64Value ?? 0))
        let items = try store.items(jobID: job.id)
        XCTAssertEqual(items.first?.state, .done)

        let jpegData = try Data(contentsOf: jpegURL)
        let previews = try store.exportedJPEGs(deviceKey: job.deviceKey, destinationID: dest.destinationID)
        XCTAssertEqual(previews.count, 1)
        let preview = try XCTUnwrap(previews.first)
        XCTAssertEqual(preview.deviceKey, job.deviceKey)
        XCTAssertEqual(preview.destinationID, dest.destinationID)
        XCTAssertEqual(preview.sourcePath, path)
        XCTAssertEqual(preview.sourceVersion, version)
        XCTAssertEqual(preview.targetPath, item.targetRelativePath)
        XCTAssertEqual(preview.sha256, sha(jpegData))
        XCTAssertEqual(preview.size, Int64(jpegData.count))
        XCTAssertTrue(try store.copies(deviceKey: job.deviceKey, destinationID: dest.destinationID).isEmpty)
        XCTAssertTrue(try store.exportedJPEGs(deviceKey: "other", destinationID: dest.destinationID).isEmpty)
        XCTAssertTrue(try store.exportedJPEGs(deviceKey: job.deviceKey, destinationID: "other").isEmpty)

        let complete = try XCTUnwrap(record)
        func assertExcluded(_ change: (inout JpegExportRecord) -> Void, line: UInt = #line) throws {
            var invalid = complete
            change(&invalid)
            try store.saveJpegExport(invalid)
            let rows = try store.exportedJPEGs(deviceKey: job.deviceKey, destinationID: invalid.destinationID)
            XCTAssertTrue(rows.isEmpty, line: line)
        }
        try assertExcluded { $0.destinationID = "other" }
        try assertExcluded { $0.state = "finishing" }
        try assertExcluded { $0.tempFlag = true }
        try assertExcluded { $0.size = nil }
        try assertExcluded { $0.sha256 = nil }
        try assertExcluded { $0.sha256 = "" }
    }

    func testJPEGConversionReusesVerifiedLocalHEIC() async throws {
        guard let image = makeCGImage() else { return XCTFail("нет изображения") }
        let dir = try TestSupport.temporaryDirectory()
        let heicURL = dir.appendingPathComponent("source.heic")
        guard writeImage(image, to: heicURL, type: .heic) else {
            throw XCTSkip("HEIC-кодирование недоступно")
        }
        let heicData = try Data(contentsOf: heicURL)
        let destinationDir = dir.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let dest = try TestSupport.destination(in: destinationDir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let job = JobRecord(
            deviceKey: "dev",
            destinationID: dest.destinationID,
            launch: .button,
            configuration: JobConfiguration(makeJPEG: true, keepHEIC: true),
            selectedPaths: [PathComponents("100APPLE")],
            state: .copying
        )
        try store.saveJob(job)
        let path = PathComponents("100APPLE/IMG_2.HEIC")
        let version = SourceVersion(type: "HEIC", size: Int64(heicData.count), modified: Date(timeIntervalSince1970: 1))
        try FileManager.default.createDirectory(at: destinationDir.appendingPathComponent("100APPLE"), withIntermediateDirectories: true)
        let targetHEIC = destinationDir.appendingPathComponent("100APPLE/IMG_2.HEIC")
        try heicData.write(to: targetHEIC)
        try store.recordCopy(CopyRecord(
            deviceKey: "dev",
            sourcePath: path,
            sourceVersion: version,
            destinationID: dest.destinationID,
            targetPath: PathComponents("100APPLE/IMG_2.HEIC"),
            sha256: sha(heicData),
            size: Int64(heicData.count)
        ))
        var item = JobItem(
            jobID: job.id,
            sourcePath: path,
            sourceVersion: version,
            targetRelativePath: PathComponents("100APPLE/IMG_2.jpg"),
            state: .planned,
            expectedSize: Int64(heicData.count),
            outputIsJPEG: true
        )
        try store.upsertItems([item])
        let source = InMemoryDeviceSource()
        await source.addFile(path, data: heicData, modified: version.modified)
        let result = try await ImageIOJPEGExporter().export(
            item: &item,
            source: source,
            destination: dest,
            store: store,
            progress: { _ in },
            isCancelled: { false }
        )
        guard case .done = result else { return XCTFail("\(result)") }
        let reads = await source.readCalls
        XCTAssertEqual(reads, 0)
        XCTAssertTrue(FileManager.default.fileExists(atPath: destinationDir.appendingPathComponent("100APPLE/IMG_2.jpg").path))
    }

    func makeMovie(at url: URL, frames: Int = 10) async throws {
        let writer = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(
            mediaType: .video,
            outputSettings: [
                AVVideoCodecKey: AVVideoCodecType.h264,
                AVVideoWidthKey: 64,
                AVVideoHeightKey: 48
            ]
        )
        let adaptor = AVAssetWriterInputPixelBufferAdaptor(
            assetWriterInput: input,
            sourcePixelBufferAttributes: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferWidthKey as String: 64,
                kCVPixelBufferHeightKey as String: 48
            ]
        )
        writer.add(input)
        XCTAssertTrue(writer.startWriting())
        writer.startSession(atSourceTime: .zero)
        for index in 0..<frames {
            while !input.isReadyForMoreMediaData {
                try await Task.sleep(nanoseconds: 1_000_000)
            }
            var buffer: CVPixelBuffer?
            CVPixelBufferCreate(
                kCFAllocatorDefault,
                64,
                48,
                kCVPixelFormatType_32BGRA,
                nil,
                &buffer
            )
            guard let buffer else { continue }
            CVPixelBufferLockBaseAddress(buffer, [])
            if let base = CVPixelBufferGetBaseAddress(buffer) {
                let bytes = base.assumingMemoryBound(to: UInt8.self)
                let rowBytes = CVPixelBufferGetBytesPerRow(buffer)
                for y in 0..<48 {
                    for x in 0..<64 {
                        let offset = y * rowBytes + x * 4
                        bytes[offset] = UInt8((x * 4 + index * 8) % 255)
                        bytes[offset + 1] = UInt8((y * 4) % 255)
                        bytes[offset + 2] = UInt8((index * 20) % 255)
                        bytes[offset + 3] = 255
                    }
                }
            }
            CVPixelBufferUnlockBaseAddress(buffer, [])
            adaptor.append(buffer, withPresentationTime: CMTime(value: CMTimeValue(index), timescale: 10))
        }
        input.markAsFinished()
        await writer.finishWriting()
        XCTAssertEqual(writer.status, .completed)
    }

    func testFrameExportFromVerifiedMOV() async throws {
        let dir = try TestSupport.temporaryDirectory()
        let destinationDir = dir.appendingPathComponent("dest", isDirectory: true)
        try FileManager.default.createDirectory(at: destinationDir, withIntermediateDirectories: true)
        let movURL = destinationDir.appendingPathComponent("100APPLE/IMG_1.MOV")
        try FileManager.default.createDirectory(at: destinationDir.appendingPathComponent("100APPLE"), withIntermediateDirectories: true)
        try await makeMovie(at: movURL, frames: 10)
        let movData = try Data(contentsOf: movURL)
        let dest = try TestSupport.destination(in: destinationDir)
        let (store, _) = try TestSupport.makeStore(directory: dir)
        try store.upsertDevice(deviceKey: "dev", displayName: "iPhone", model: nil)
        let job = JobRecord(
            deviceKey: "dev",
            destinationID: dest.destinationID,
            launch: .button,
            configuration: JobConfiguration(liveMode: .frames),
            selectedPaths: [PathComponents("100APPLE")],
            state: .completed
        )
        try store.saveJob(job)
        let movPath = PathComponents("100APPLE/IMG_1.MOV")
        let version = SourceVersion(type: "MOV", size: Int64(movData.count), modified: nil)
        let target = PathComponents("100APPLE/IMG_1.MOV")
        try store.recordCopy(CopyRecord(
            deviceKey: "dev",
            sourcePath: movPath,
            sourceVersion: version,
            destinationID: dest.destinationID,
            targetPath: target,
            sha256: sha(movData),
            size: Int64(movData.count)
        ))
        let pair = FramePair(
            photoPath: PathComponents("100APPLE/IMG_1.HEIC"),
            movPath: movPath,
            movVersion: version,
            targetFolderRelativePath: PathComponents("100APPLE/IMG_1 (кадры)")
        )
        let exporter = FrameExporter(store: store, destination: dest)
        let result = try await exporter.export(jobID: job.id, pair: pair, isCancelled: { false })
        XCTAssertEqual(result.exported, 10)
        let folder = destinationDir.appendingPathComponent("100APPLE/IMG_1 (кадры)")
        let files = try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
        XCTAssertEqual(files.count, 10)
        XCTAssertEqual(files.first, "000001.jpg")
        for file in files {
            let url = folder.appendingPathComponent(file)
            XCTAssertNotNil(CGImageSourceCreateImageAtIndex(CGImageSourceCreateWithURL(url as CFURL, nil)!, 0, nil))
        }
        let records = try store.frameExports(jobID: job.id)
        XCTAssertEqual(records.first?.state, "done")
        XCTAssertEqual(records.first?.frames.count, 10)

        // Повтор не создаёт дубликаты.
        let second = try await exporter.export(jobID: job.id, pair: pair, isCancelled: { false })
        XCTAssertEqual(second.exported, 0)
        XCTAssertEqual(second.verifiedExisting, 10)
        XCTAssertEqual(
            try FileManager.default.contentsOfDirectory(atPath: folder.path).count,
            10
        )
    }
}
