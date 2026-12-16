import Foundation

public struct DeletionCandidate: Hashable, Sendable, Identifiable {
    public var item: JobItem
    public var displayPath: String
    public var size: Int64
    public var sourceVersion: SourceVersion

    public var id: String { item.sourcePath.storageKey }
}

public struct DeletionExclusion: Hashable, Sendable {
    public var path: PathComponents
    public var reason: String

    public init(path: PathComponents, reason: String) {
        self.path = path
        self.reason = reason
    }
}

public struct DeletionSelection: Hashable, Sendable {
    public var jobID: String
    public var candidates: [DeletionCandidate]
    public var exclusions: [DeletionExclusion]

    public init(jobID: String, candidates: [DeletionCandidate], exclusions: [DeletionExclusion]) {
        self.jobID = jobID
        self.candidates = candidates
        self.exclusions = exclusions
    }

    public var totalBytes: Int64 {
        candidates.reduce(0) { $0 + $1.size }
    }
}

public enum DeletionResult: String, Codable, Sendable {
    case deleted
    case refused
    case failed
    case unknown
    case skipped
}

public struct DeletionVerification: Hashable, Sendable {
    public var path: PathComponents
    public var exists: Bool
    public var sourceVersion: SourceVersion?
    public var detail: String?

    public init(path: PathComponents, exists: Bool, sourceVersion: SourceVersion? = nil, detail: String? = nil) {
        self.path = path
        self.exists = exists
        self.sourceVersion = sourceVersion
        self.detail = detail
    }
}

public protocol DeletionGateway: Sendable {
    /// Открывает сеанс для конкретного USB-подключения и проверяет поддержку удаления.
    func openSession(for device: DeviceIdentity) async throws -> DeletionSession
}

public protocol DeletionSession: AnyObject, Sendable {
    func requestDelete(
        path: PathComponents,
        expectedVersion: SourceVersion
    ) async throws -> DeletionResult
    func verify(path: PathComponents) async throws -> DeletionVerification
    func close() async
}

public enum DeletionGatewayError: Error, Equatable, CustomStringConvertible {
    case unsupported
    case accessDenied
    case deviceLocked
    case deviceMismatch
    case enumerationIncomplete
    case notFound(String)

    public var description: String {
        switch self {
        case .unsupported: return "Этот iPhone не поддерживает удаление через приложение."
        case .accessDenied: return "Нет доступа к камере iPhone."
        case .deviceLocked: return "iPhone заблокирован."
        case .deviceMismatch: return "Подключён другой iPhone."
        case .enumerationIncomplete: return "Не удалось перечислить файлы iPhone."
        case .notFound(let detail): return "Объект не найден: \(detail)"
        }
    }
}

public struct DeletionReportRow: Hashable, Sendable {
    public var path: PathComponents
    public var state: DeletionAttemptState
    public var detail: String?

    public init(path: PathComponents, state: DeletionAttemptState, detail: String? = nil) {
        self.path = path
        self.state = state
        self.detail = detail
    }
}

public struct DeletionReport: Hashable, Sendable {
    public var jobID: String
    public var rows: [DeletionReportRow]
    public var verifiedCount: Int
    public var failedCount: Int
    public var unknownCount: Int
    public var notes: [String]

    public init(
        jobID: String,
        rows: [DeletionReportRow],
        verifiedCount: Int = 0,
        failedCount: Int = 0,
        unknownCount: Int = 0,
        notes: [String] = []
    ) {
        self.jobID = jobID
        self.rows = rows
        self.verifiedCount = verifiedCount
        self.failedCount = failedCount
        self.unknownCount = unknownCount
        self.notes = notes
    }
}

public enum DeletionPlanner {
    public static func makeSelection(
        job: JobRecord,
        items: [JobItem],
        entries: [FileEntry],
        summary: JobSummary,
        destinationReachable: Bool
    ) -> DeletionSelection {
        var candidates: [DeletionCandidate] = []
        var exclusions: [DeletionExclusion] = []
        let entriesByPath = Dictionary(uniqueKeysWithValues: entries.map { ($0.path.storageKey, $0) })

        guard summary.isComplete, summary.errors == 0, summary.conflicts == 0 else {
            return DeletionSelection(
                jobID: job.id,
                candidates: [],
                exclusions: [DeletionExclusion(
                    path: PathComponents.root,
                    reason: "Задание не завершено без ошибок и конфликтов."
                )]
            )
        }
        guard destinationReachable else {
            return DeletionSelection(
                jobID: job.id,
                candidates: [],
                exclusions: [DeletionExclusion(path: PathComponents.root, reason: "Диск назначения недоступен.")]
            )
        }

        let pairGroups = Dictionary(grouping: entries.filter { isRaw($0.type) || isJPEG($0.type) }) {
            ($0.path.parent?.storageKey ?? "") + "|" + baseName($0.name)
        }
        let rawJPEGBases = Set(pairGroups.compactMap { key, group -> String? in
            let hasRaw = group.contains { isRaw($0.type) }
            let hasJPEG = group.contains { isJPEG($0.type) }
            return hasRaw && hasJPEG ? key : nil
        })

        for item in items where item.state == .done {
            guard !item.outputIsJPEG else {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Файл сохранён только как JPEG."))
                continue
            }
            guard let entry = entriesByPath[item.sourcePath.storageKey] else {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Файл отсутствует в каталоге телефона."))
                continue
            }
            if job.configuration.makeJPEG && !job.configuration.keepHEIC && FileTypeClassifier.isHEIC(entry.type) {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Режим «Только JPEG» исключает снимок из удаления."))
                continue
            }
            if entry.quality != .original {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Оригинал не подтверждён."))
                continue
            }
            if entry.trash == .recent || entry.trash == .unknown {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Недавно удалённый или неизвестный статус."))
                continue
            }
            if entry.relations.livePhotoGroupID != nil {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Live Photo удаляется только вручную в «Фото»."))
                continue
            }
            if entry.relations.burstGroupID != nil {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Кадр серии удаляется только вручную в «Фото»."))
                continue
            }
            if entry.relations.hasAdjustment == true {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "У снимка есть правки."))
                continue
            }
            if entries.contains(where: {
                $0.path.parent == entry.path.parent
                    && baseName($0.name) == baseName(entry.name)
                    && FileTypeClassifier.normalizedExtension($0.type) == "aae"
            }) {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "У снимка есть файл правок AAE."))
                continue
            }
            if entry.relations.sharedAlbum == true {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Общий снимок не удаляем."))
                continue
            }
            if isRaw(entry.type) || isJPEG(entry.type) {
                let key = (entry.path.parent?.storageKey ?? "") + "|" + baseName(entry.name)
                if rawJPEGBases.contains(key) {
                    exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Пара RAW и JPEG удаляется только вручную."))
                    continue
                }
            }
            guard item.expectedSHA256 != nil else {
                exclusions.append(DeletionExclusion(path: item.sourcePath, reason: "Копия не подтверждена контрольной суммой."))
                continue
            }
            candidates.append(DeletionCandidate(
                item: item,
                displayPath: item.sourcePath.string,
                size: item.expectedSize,
                sourceVersion: item.sourceVersion
            ))
        }

        return DeletionSelection(
            jobID: job.id,
            candidates: candidates.sorted { $0.displayPath < $1.displayPath },
            exclusions: exclusions
        )
    }

    static func baseName(_ name: String) -> String {
        (name as NSString).deletingPathExtension.lowercased()
    }

    static func isRaw(_ type: String) -> Bool {
        ["dng", "raw", "cr2", "nef", "arw", "tif", "tiff"].contains(FileTypeClassifier.normalizedExtension(type))
    }

    static func isJPEG(_ type: String) -> Bool {
        ["jpg", "jpeg"].contains(FileTypeClassifier.normalizedExtension(type))
    }
}

/// Одноразовое согласие на удаление показанного набора.
public final class DeletionConsent: @unchecked Sendable {
    private let lock = NSLock()
    private var used = false
    public let jobID: String
    public let sessionID: String
    public let selected: Set<String>
    public let destinationID: String

    public init(jobID: String, sessionID: String, selected: Set<String>, destinationID: String) {
        self.jobID = jobID
        self.sessionID = sessionID
        self.selected = selected
        self.destinationID = destinationID
    }

    public func consume() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !used else { return false }
        used = true
        return true
    }
}
