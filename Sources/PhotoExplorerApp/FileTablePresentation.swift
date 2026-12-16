import AppKit
import ImageIO
import PhotoExplorerCore

struct FileCaptions {
    private var bursts: [PathComponents: String] = [:]
    private var videos: [String: PathComponents] = [:]

    init(rows: [FileEntry] = []) {
        var series: [String: [FileEntry]] = [:]
        for entry in rows {
            if let group = entry.relations.burstGroupID, entry.category == .photo {
                series[group, default: []].append(entry)
            }
            if let group = entry.relations.livePhotoGroupID, entry.category == .video {
                videos[group] = entry.path
            }
        }
        // Нумерация снимков внутри серии не зависит от сортировки таблицы.
        for members in series.values where members.count > 1 {
            let ordered = members.sorted {
                let lhs = $0.modified ?? .distantFuture, rhs = $1.modified ?? .distantFuture
                if lhs != rhs { return lhs < rhs }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            for (index, entry) in ordered.enumerated() {
                bursts[entry.path] = "Серия · \(index + 1) из \(members.count)"
            }
        }
    }

    func text(for entry: FileEntry, filter: TypeFilter, checked: (PathComponents) -> Bool) -> String {
        var parts = [String]()
        if entry.trash == .recent { parts.append("Недавно удалено") }
        if entry.screenshot == .yes { parts.append("Скриншот") }
        if let group = entry.relations.livePhotoGroupID {
            if entry.category == .video {
                parts.append("Видео Live Photo")
            } else if filter == .photos && videos[group].map(checked) != true {
                parts.append("Live Photo · без видео")
            } else {
                parts.append("Live Photo")
            }
        }
        if entry.relations.burstGroupID != nil { parts.append(bursts[entry.path] ?? "Серия") }
        return parts.joined(separator: " · ")
    }
}

enum FileTableFormat {
    static func date(_ pattern: String) -> DateFormatter {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "ru_RU")
        formatter.dateFormat = pattern
        return formatter
    }

    static func size(_ bytes: Int64) -> String {
        let units = ["Б", "КБ", "МБ", "ГБ", "ТБ"]
        var index = 0
        var value = Double(bytes)
        while value >= 1_000 && index < units.count - 1 {
            value /= 1_000
            index += 1
        }
        let digits = index < 2 ? 0 : 1
        return value.formatted(.number.precision(.fractionLength(digits)).locale(Locale(identifier: "ru_RU")))
            + " " + units[index]
    }
}

// Последовательная очередь ограничивает расход памяти при быстрой прокрутке.
private actor ThumbnailDecoder {
    func decode(_ copy: VerifiedLocalCopy, pixelSize: Int) -> CGImage? {
        guard !Task.isCancelled, let data = try? copy.verifiedImageData(),
              !Task.isCancelled, let source = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        return CGImageSourceCreateThumbnailAtIndex(source, 0, [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: pixelSize
        ] as CFDictionary)
    }
}

@MainActor
final class FileThumbnails {
    private let cache = NSCache<NSString, NSImage>()
    private let decoder = ThumbnailDecoder()
    private var requests = [ObjectIdentifier: Task<Void, Never>]()

    init() { cache.countLimit = 256 }

    func reset() {
        for request in requests.values { request.cancel() }
        requests.removeAll()
        cache.removeAllObjects()
    }

    func cancel(_ cell: UKFileCell) {
        requests.removeValue(forKey: ObjectIdentifier(cell))?.cancel()
    }

    func load(_ copy: VerifiedLocalCopy, cell: UKFileCell, delivery: UKFileCell.Delivery, pixelSize: Int) {
        let id = ObjectIdentifier(cell)
        let key = "\(copy.record.sha256)-\(pixelSize)" as NSString
        if let image = cache.object(forKey: key) {
            delivery.preview(image)
            return
        }
        requests[id] = Task(priority: .utility) { [weak self, weak delivery, decoder] in
            defer { if !Task.isCancelled { self?.requests.removeValue(forKey: id) } }
            guard delivery != nil,
                  let cg = await decoder.decode(copy, pixelSize: pixelSize),
                  !Task.isCancelled, let delivery, let self else { return }
            let image = NSImage(cgImage: cg, size: .zero)
            cache.setObject(image, forKey: key)
            delivery.preview(image)
        }
    }
}
