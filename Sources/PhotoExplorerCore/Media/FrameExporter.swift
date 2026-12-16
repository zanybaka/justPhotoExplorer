import Foundation
import AVFoundation
import CoreImage
import CoreMedia
import CoreVideo
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

public enum FrameExportError: Error, Equatable, CustomStringConvertible {
    case movNotVerified
    case movChanged
    case unsafeFolder(String)
    case noVideoTrack
    case decodeFailed
    case encodeFailed
    case cancelled

    public var description: String {
        switch self {
        case .movNotVerified: return "Нет проверенной локальной копии MOV."
        case .movChanged: return "Локальная копия MOV изменилась."
        case .unsafeFolder(let detail): return "Папка кадров небезопасна: \(detail)"
        case .noVideoTrack: return "В MOV нет видеодорожки."
        case .decodeFailed: return "Не удалось декодировать кадр."
        case .encodeFailed: return "Не удалось сохранить JPEG кадра."
        case .cancelled: return "Экспорт кадров остановлен."
        }
    }
}

public struct FrameExportResult: Hashable, Sendable {
    public var exported: Int
    public var verifiedExisting: Int
    public var state: String
    public var notes: [String]

    public init(exported: Int, verifiedExisting: Int, state: String, notes: [String] = []) {
        self.exported = exported
        self.verifiedExisting = verifiedExisting
        self.state = state
        self.notes = notes
    }
}

public final class FrameExporter: @unchecked Sendable {
    public static let conversionVersion = 1
    public static let jpegQuality: Double = 0.9

    private let store: TransferStore
    private let destination: DestinationLocation

    public init(store: TransferStore, destination: DestinationLocation) {
        self.store = store
        self.destination = destination
    }

    public func export(
        jobID: String,
        pair: FramePair,
        isCancelled: @escaping @Sendable () -> Bool
    ) async throws -> FrameExportResult {
        try DestinationInspector.verify(destination)
        guard let job = try store.loadJob(id: jobID) else {
            throw FrameExportError.movNotVerified
        }
        let copies = try store.copies(deviceKey: job.deviceKey, destinationID: destination.destinationID)
        guard let movCopy = copies.first(where: {
            $0.sourcePath == pair.movPath
                && $0.sourceVersion == pair.movVersion
                && FileTypeClassifier.normalizedExtension(FileEntry.extensionOf($0.targetPath.name)) == "mov"
        }) else {
            throw FrameExportError.movNotVerified
        }
        let movURL = destination.url.appendingPathComponent(movCopy.targetPath.string)
        guard FileManager.default.fileExists(atPath: movURL.path),
              let values = try? movURL.resourceValues(forKeys: [.fileSizeKey]),
              Int64(values.fileSize ?? 0) == movCopy.size else {
            throw FrameExportError.movNotVerified
        }
        let movHash = try JpegExportHashing.hashFile(movURL)
        guard movHash == movCopy.sha256 else {
            throw FrameExportError.movChanged
        }

        let folderURL = destination.url.appendingPathComponent(pair.targetFolderRelativePath.string)
        try createFrameFolder(folderURL)

        let existingRecords = try store.frameExports(jobID: jobID)
        let existing = existingRecords.first {
            $0.movPath == pair.movPath && $0.version == Self.conversionVersion
        }
        var verifiedFrames: [ExportedFrame] = []
        if let existing {
            for frame in existing.frames.sorted(by: { $0.index < $1.index }) where verifiedFrames.count + 1 == frame.index {
                let url = folderURL.appendingPathComponent(frame.fileName)
                guard FileManager.default.fileExists(atPath: url.path),
                      let hash = try? JpegExportHashing.hashFile(url),
                      hash == frame.sha256 else { break }
                verifiedFrames.append(frame)
            }
        } else {
            let contents = (try? FileManager.default.contentsOfDirectory(atPath: folderURL.path)) ?? []
            guard contents.isEmpty else {
                throw FrameExportError.unsafeFolder("папка уже содержит чужие файлы")
            }
        }

        var record = FrameExportRecord(
            jobID: jobID,
            movPath: pair.movPath,
            destinationID: destination.destinationID,
            state: "inProgress",
            version: Self.conversionVersion,
            frames: verifiedFrames
        )
        try store.saveFrameExport(record)

        let asset = AVURLAsset(url: movURL)
        let tracks = asset.tracks(withMediaType: .video)
        guard let track = tracks.first else { throw FrameExportError.noVideoTrack }
        let reader = try AVAssetReader(asset: asset)
        let output = AVAssetReaderTrackOutput(
            track: track,
            outputSettings: [
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA
            ]
        )
        output.alwaysCopiesSampleData = false
        guard reader.canAdd(output) else { throw FrameExportError.decodeFailed }
        reader.add(output)
        guard reader.startReading() else {
            throw FrameExportError.decodeFailed
        }
        defer { reader.cancelReading() }

        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = CIContext(options: [.workingColorSpace: colorSpace])
        let transform = track.preferredTransform
        var index = 0
        var exported = 0

        while let sample = output.copyNextSampleBuffer() {
            if isCancelled() {
                record.state = "paused"
                record.frames = verifiedFrames
                try store.saveFrameExport(record)
                throw FrameExportError.cancelled
            }
            index += 1
            if index <= verifiedFrames.count { continue }
            guard let imageBuffer = CMSampleBufferGetImageBuffer(sample) else {
                continue
            }
            var image = CIImage(cvPixelBuffer: imageBuffer)
            if !transform.isIdentity {
                image = image.transformed(by: transform)
            }
            let extent = image.extent.integral
            guard extent.width > 0, extent.height > 0 else { continue }
            if extent.origin != .zero {
                image = image.transformed(by: CGAffineTransform(
                    translationX: -extent.origin.x,
                    y: -extent.origin.y
                ))
            }
            guard let cgImage = context.createCGImage(
                image,
                from: CGRect(origin: .zero, size: extent.size),
                format: .RGBA8,
                colorSpace: colorSpace
            ) else {
                throw FrameExportError.decodeFailed
            }
            let fileName = String(format: "%06d.jpg", index)
            let targetURL = folderURL.appendingPathComponent(fileName)
            let partURL = folderURL.appendingPathComponent(".\(fileName).\(UUID().uuidString).part")
            do {
                try encodeJPEG(cgImage, to: partURL)
                let hash = try JpegExportHashing.hashFile(partURL)
                let published = try ExclusivePublisher.publish(
                    partURL: partURL,
                    targetURL: targetURL,
                    supportsExclusiveRename: destination.supportsExclusiveRename
                )
                guard published else {
                    try? FileManager.default.removeItem(at: partURL)
                    throw FrameExportError.encodeFailed
                }
                let frame = ExportedFrame(fileName: fileName, sha256: hash, index: index)
                verifiedFrames.append(frame)
                exported += 1
                record.frames = verifiedFrames
                record.state = "inProgress"
                try store.saveFrameExport(record)
            } catch {
                try? FileManager.default.removeItem(at: partURL)
                record.state = "failed"
                record.frames = verifiedFrames
                try? store.saveFrameExport(record)
                throw error
            }
            if index % 20 == 0 {
                record.frames = verifiedFrames
                try store.saveFrameExport(record)
            }
        }
        if reader.status == .failed {
            record.state = "failed"
            record.frames = verifiedFrames
            try store.saveFrameExport(record)
            throw FrameExportError.decodeFailed
        }
        record.state = "done"
        record.frames = verifiedFrames
        try store.saveFrameExport(record)
        return FrameExportResult(
            exported: exported,
            verifiedExisting: verifiedFrames.count - exported,
            state: "done"
        )
    }

    private func createFrameFolder(_ url: URL) throws {
        var current = destination.url
        for component in url.pathComponents.dropFirst(destination.url.pathComponents.count) {
            current.appendPathComponent(component)
            if FileManager.default.fileExists(atPath: current.path) {
                let values = try current.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if values.isSymbolicLink == true {
                    throw FrameExportError.unsafeFolder("символическая ссылка")
                }
                if values.isDirectory != true {
                    throw FrameExportError.unsafeFolder("на пути лежит файл")
                }
            } else {
                try FileManager.default.createDirectory(
                    at: current,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o755]
                )
            }
        }
    }

    private func encodeJPEG(_ image: CGImage, to url: URL) throws {
        guard let destination = CGImageDestinationCreateWithURL(
            url as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw FrameExportError.encodeFailed
        }
        CGImageDestinationAddImage(destination, image, [
            kCGImageDestinationLossyCompressionQuality: Self.jpegQuality
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw FrameExportError.encodeFailed
        }
        guard let check = CGImageSourceCreateWithURL(url as CFURL, nil),
              CGImageSourceCreateImageAtIndex(check, 0, nil) != nil else {
            throw FrameExportError.encodeFailed
        }
    }
}

enum JpegExportHashing {
    static func hashFile(_ url: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var hasher = SHA256()
        while true {
            guard let data = try handle.read(upToCount: 1 << 20), !data.isEmpty else { break }
            hasher.update(data: data)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
