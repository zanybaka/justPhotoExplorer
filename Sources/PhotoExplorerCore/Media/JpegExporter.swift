import Foundation
import CoreImage
import ImageIO
import UniformTypeIdentifiers
import CryptoKit

public enum JpegExportError: Error, Equatable, CustomStringConvertible {
    case invalidSource
    case decodeFailed
    case encodeFailed
    case sourceChanged
    case unsafe(String)

    public var description: String {
        switch self {
        case .invalidSource: return "HEIC повреждён или не является изображением."
        case .decodeFailed: return "Не удалось декодировать HEIC."
        case .encodeFailed: return "Не удалось закодировать JPEG."
        case .sourceChanged: return "HEIC изменился во время преобразования."
        case .unsafe(let detail): return "Небезопасный путь: \(detail)"
        }
    }
}

public final class ImageIOJPEGExporter: JPEGExporting, @unchecked Sendable {
    public static let conversionVersion = 1
    public static let quality: Double = 0.95

    public init() {}

    public func export(
        item: inout JobItem,
        source: DeviceSource,
        destination: DestinationLocation,
        store: TransferStore,
        progress: @escaping @Sendable (Int64) -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) async throws -> CopyOutcome {
        try DestinationInspector.verify(destination)
        let targetURL = destination.url.appendingPathComponent(item.targetRelativePath.string)
        guard let parent = item.targetRelativePath.parent else {
            throw JpegExportError.unsafe("пустое имя файла")
        }
        try createDirectories(parent: parent, destination: destination)

        if FileManager.default.fileExists(atPath: targetURL.path) {
            if let existing = try store.jpegExport(jobID: item.jobID, itemPath: item.sourcePath),
               existing.state == "done",
               existing.sourceVersion == item.sourceVersion,
               let size = existing.size,
               let values = try? targetURL.resourceValues(forKeys: [.fileSizeKey]),
               Int64(values.fileSize ?? 0) == size,
               let diskHash = try? Self.hashFile(targetURL),
               diskHash == existing.sha256 {
                item.state = .copiedBefore
                try store.updateItem(item)
                return .copiedBefore
            }
            item.state = .conflict
            item.failureReason = "Имя JPEG уже занято."
            try store.updateItem(item)
            return .conflict("Имя JPEG уже занято.")
        }

        guard let job = try store.loadJob(id: item.jobID) else {
            return .failed("Не найдено задание для преобразования.")
        }
        let tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("justPhotoExplorer-jpeg", isDirectory: true)
        try? FileManager.default.createDirectory(
            at: tempRoot,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let tempSource = tempRoot.appendingPathComponent(UUID().uuidString + ".heic")
        defer { try? FileManager.default.removeItem(at: tempSource) }

        var sourceHash: String
        if let localHEIC = try verifiedLocalHEIC(
            job: job,
            item: item,
            destination: destination,
            store: store
        ) {
            try FileManager.default.copyItem(at: localHEIC, to: tempSource)
            sourceHash = try Self.hashFile(tempSource)
        } else {
            sourceHash = try await downloadSource(
                item: item,
                source: source,
                to: tempSource,
                progress: progress,
                isCancelled: isCancelled
            )
        }
        if isCancelled() {
            return .cancelled
        }

        let partURL = parentURL(parent, destination: destination)
            .appendingPathComponent(".\(item.targetRelativePath.name).\(UUID().uuidString).part")
        defer { try? FileManager.default.removeItem(at: partURL) }
        let dimensions = try convertToJPEG(sourceURL: tempSource, targetURL: partURL)
        let resultHash = try Self.hashFile(partURL)
        let resultSize = Int64((try FileManager.default.attributesOfItem(atPath: partURL.path)[.size] as? NSNumber)?.int64Value ?? 0)
        guard resultSize > 0 else { throw JpegExportError.encodeFailed }

        let record = JpegExportRecord(
            jobID: item.jobID,
            itemPath: item.sourcePath,
            destinationID: destination.destinationID,
            targetPath: item.targetRelativePath,
            sourceVersion: item.sourceVersion,
            conversionVersion: Self.conversionVersion,
            params: "quality=\(Self.quality);orientation=1;color=sRGB;width=\(dimensions.width);height=\(dimensions.height)",
            state: "finishing",
            tempFlag: true,
            size: resultSize,
            sha256: resultHash
        )
        try store.saveJpegExport(record)
        item.state = .finishing
        item.expectedSize = item.sourceVersion.size
        item.expectedSHA256 = sourceHash
        try store.updateItem(item)

        let published = try ExclusivePublisher.publish(
            partURL: partURL,
            targetURL: targetURL,
            supportsExclusiveRename: destination.supportsExclusiveRename
        )
        guard published else {
            item.state = .conflict
            item.failureReason = "Имя JPEG занято в момент завершения."
            try store.updateItem(item)
            return .conflict("Имя JPEG занято в момент завершения.")
        }

        var finished = record
        finished.state = "done"
        finished.tempFlag = false
        try store.saveJpegExport(finished)
        item.state = .done
        item.confirmedLength = item.sourceVersion.size
        item.expectedSHA256 = sourceHash
        try store.updateItem(item)
        progress(item.sourceVersion.size)
        return .done(sha256: sourceHash, bytes: resultSize)
    }

    private func verifiedLocalHEIC(
        job: JobRecord,
        item: JobItem,
        destination: DestinationLocation,
        store: TransferStore
    ) throws -> URL? {
        let copies = try store.copies(deviceKey: job.deviceKey, destinationID: destination.destinationID)
        guard let copy = copies.first(where: {
            $0.sourcePath == item.sourcePath
                && $0.sourceVersion == item.sourceVersion
                && FileTypeClassifier.isHEIC(FileEntry.extensionOf($0.targetPath.name))
        }) else { return nil }
        let url = destination.url.appendingPathComponent(copy.targetPath.string)
        guard FileManager.default.fileExists(atPath: url.path),
              let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              Int64(values.fileSize ?? 0) == copy.size else { return nil }
        let hash = try Self.hashFile(url)
        guard hash == copy.sha256 else { return nil }
        return url
    }

    private func downloadSource(
        item: JobItem,
        source: DeviceSource,
        to url: URL,
        progress: @escaping @Sendable (Int64) -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) async throws -> String {
        let stat = try await source.stat(item.sourcePath)
        guard stat.size == item.sourceVersion.size,
              stat.modified == item.sourceVersion.modified,
              stat.type == item.sourceVersion.type else {
            throw JpegExportError.sourceChanged
        }
        let handle = try await source.open(item.sourcePath)
        defer { Task { await handle.close() } }
        FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600])
        let output = try FileHandle(forWritingTo: url)
        defer { try? output.close() }
        var hasher = SHA256()
        var written: Int64 = 0
        while true {
            if isCancelled() { throw CancellationError() }
            let block = try await handle.read(limit: 1 << 20)
            if block.data.isEmpty { break }
            hasher.update(data: block.data)
            try output.write(contentsOf: block.data)
            written += Int64(block.data.count)
            progress(written)
        }
        try output.synchronize()
        guard written == item.sourceVersion.size else {
            throw JpegExportError.sourceChanged
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private func convertToJPEG(sourceURL: URL, targetURL: URL) throws -> (width: Int, height: Int) {
        guard let imageSource = CGImageSourceCreateWithURL(sourceURL as CFURL, nil),
              CGImageSourceGetCount(imageSource) > 0,
              let properties = CGImageSourceCopyPropertiesAtIndex(imageSource, 0, nil) as? [CFString: Any] else {
            throw JpegExportError.invalidSource
        }
        let type = CGImageSourceGetType(imageSource) as String?
        let supported = [UTType.heic, .heif, .jpeg, .png].compactMap(\.identifier)
        guard let type, supported.contains(type) else {
            throw JpegExportError.invalidSource
        }
        guard let image = CGImageSourceCreateImageAtIndex(imageSource, 0, nil) else {
            throw JpegExportError.decodeFailed
        }
        let orientation = (properties[kCGImagePropertyOrientation] as? NSNumber)?.int32Value ?? 1
        let ciImage = CIImage(cgImage: image).oriented(forExifOrientation: orientation)
        let colorSpace = CGColorSpace(name: CGColorSpace.sRGB) ?? CGColorSpaceCreateDeviceRGB()
        let context = CIContext(options: [.workingColorSpace: colorSpace])
        guard let rendered = context.createCGImage(ciImage, from: ciImage.extent, format: .RGBA8, colorSpace: colorSpace) else {
            throw JpegExportError.decodeFailed
        }

        guard let destination = CGImageDestinationCreateWithURL(
            targetURL as CFURL,
            UTType.jpeg.identifier as CFString,
            1,
            nil
        ) else {
            throw JpegExportError.encodeFailed
        }
        var outputProperties: [CFString: Any] = [
            kCGImageDestinationLossyCompressionQuality: Self.quality,
            kCGImagePropertyOrientation: 1
        ]
        if let exif = properties[kCGImagePropertyExifDictionary] as? [CFString: Any] {
            var copy = exif
            copy[kCGImagePropertyExifPixelXDimension] = rendered.width
            copy[kCGImagePropertyExifPixelYDimension] = rendered.height
            outputProperties[kCGImagePropertyExifDictionary] = copy
        }
        if let tiff = properties[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            outputProperties[kCGImagePropertyTIFFDictionary] = tiff
        }
        CGImageDestinationAddImage(destination, rendered, outputProperties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else {
            throw JpegExportError.encodeFailed
        }
        guard let check = CGImageSourceCreateWithURL(targetURL as CFURL, nil),
              let checkImage = CGImageSourceCreateImageAtIndex(check, 0, nil),
              checkImage.width == rendered.width,
              checkImage.height == rendered.height else {
            throw JpegExportError.encodeFailed
        }
        return (rendered.width, rendered.height)
    }

    private func createDirectories(parent: PathComponents, destination: DestinationLocation) throws {
        var current = destination.url
        for component in parent.components {
            current.appendPathComponent(component)
            if FileManager.default.fileExists(atPath: current.path) {
                let values = try current.resourceValues(forKeys: [.isSymbolicLinkKey, .isDirectoryKey])
                if values.isSymbolicLink == true {
                    throw JpegExportError.unsafe("символическая ссылка в пути")
                }
                if values.isDirectory != true {
                    throw JpegExportError.unsafe("на пути лежит файл")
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

    private func parentURL(_ parent: PathComponents, destination: DestinationLocation) -> URL {
        var url = destination.url
        for component in parent.components { url.appendPathComponent(component) }
        return url
    }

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
