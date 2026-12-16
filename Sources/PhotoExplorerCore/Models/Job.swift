import Foundation

public enum JobLaunch: String, Codable, Sendable {
    case button
    case finder
}

public enum LiveMode: String, Codable, CaseIterable, Sendable {
    case photo
    case paired
    case frames

    public var title: String {
        switch self {
        case .photo: return "Только фото"
        case .paired: return "Фото и MOV"
        case .frames: return "Фото, MOV и кадры"
        }
    }
}

public struct JobConfiguration: Hashable, Codable, Sendable {
    public var filter: TypeFilter
    public var showRecentlyDeleted: Bool
    public var includeLiveVideo: Bool
    public var groupBursts: Bool
    public var hideScreenshots: Bool
    public var makeJPEG: Bool
    public var keepHEIC: Bool
    public var liveMode: LiveMode

    public init(
        filter: TypeFilter = .photos,
        showRecentlyDeleted: Bool = false,
        includeLiveVideo: Bool = false,
        groupBursts: Bool = false,
        hideScreenshots: Bool = false,
        makeJPEG: Bool = false,
        keepHEIC: Bool = false,
        liveMode: LiveMode = .photo
    ) {
        self.filter = filter
        self.showRecentlyDeleted = showRecentlyDeleted
        self.includeLiveVideo = includeLiveVideo
        self.groupBursts = groupBursts
        self.hideScreenshots = hideScreenshots
        self.makeJPEG = makeJPEG
        self.keepHEIC = keepHEIC
        self.liveMode = liveMode
    }
}

public enum JobState: String, Codable, Sendable {
    case preparing
    case copying
    case frames
    case jpeg
    case finishing
    case paused
    case completed
    case cancelled
    case failed

    public var isActive: Bool {
        switch self {
        case .preparing, .copying, .frames, .jpeg, .finishing: return true
        case .paused, .completed, .cancelled, .failed: return false
        }
    }

    public var isTerminal: Bool {
        self == .completed || self == .cancelled || self == .failed
    }

    public var title: String {
        switch self {
        case .preparing: return "Готовим список"
        case .copying: return "Копирование"
        case .frames: return "Обработка кадров"
        case .jpeg: return "Преобразование JPEG"
        case .finishing: return "Завершение"
        case .paused: return "Приостановлено"
        case .completed: return "Готово"
        case .cancelled: return "Отменено"
        case .failed: return "Ошибка"
        }
    }
}

public enum PauseReason: String, Codable, Sendable {
    case disconnected
    case deviceLocked
    case trustLost
    case diskUnavailable
    case diskFull
    case diskReadOnly
    case permissionDenied
    case macStorageFull
    case storeFailure
    case sourceChanged
    case cancelled
    case user
    case sleep
    case appTerminated
    case unknown

    public var message: String {
        switch self {
        case .disconnected: return "Кабель отключён. Подключите тот же iPhone."
        case .deviceLocked: return "iPhone заблокирован. Разблокируйте его и продолжите."
        case .trustLost: return "iPhone больше не доверяет этому Mac."
        case .diskUnavailable: return "Диск назначения недоступен."
        case .diskFull: return "На диске назначения не хватает места."
        case .diskReadOnly: return "Диск назначения закрыт для записи."
        case .permissionDenied: return "Нет доступа к папке назначения."
        case .macStorageFull: return "На Mac не хватает места для временных файлов."
        case .storeFailure: return "Не удалось сохранить журнал задания."
        case .sourceChanged: return "Источник изменился. Нужен новый выбор файла."
        case .cancelled: return "Задание отменено."
        case .user: return "Задание приостановлено."
        case .sleep: return "Mac вышел из сна. Проверьте устройства и продолжите."
        case .appTerminated: return "Приложение было закрыто. Задание сохранено."
        case .unknown: return "Задание приостановлено. Проверьте устройства."
        }
    }
}

public enum ItemState: String, Codable, Sendable {
    case planned
    case transferring
    case verifying
    case finishing
    case done
    case copiedBefore
    case skipped
    case conflict
    case failed
    case cancelled

    public var isFinished: Bool {
        switch self {
        case .done, .copiedBefore, .skipped, .conflict, .failed, .cancelled: return true
        default: return false
        }
    }
}

public struct JobItem: Hashable, Codable, Sendable, Identifiable {
    public var jobID: String
    public var sourcePath: PathComponents
    public var sourceVersion: SourceVersion
    public var targetRelativePath: PathComponents
    public var state: ItemState
    public var expectedSize: Int64
    public var confirmedLength: Int64
    public var expectedSHA256: String?
    public var partName: String?
    public var failureReason: String?
    public var outputIsJPEG: Bool
    public var livePhotoGroupID: String?
    public var isFrameSource: Bool

    public var id: String { jobID + "|" + sourcePath.storageKey + "|" + targetRelativePath.storageKey }

    public init(
        jobID: String,
        sourcePath: PathComponents,
        sourceVersion: SourceVersion,
        targetRelativePath: PathComponents,
        state: ItemState = .planned,
        expectedSize: Int64 = 0,
        confirmedLength: Int64 = 0,
        expectedSHA256: String? = nil,
        partName: String? = nil,
        failureReason: String? = nil,
        outputIsJPEG: Bool = false,
        livePhotoGroupID: String? = nil,
        isFrameSource: Bool = false
    ) {
        self.jobID = jobID
        self.sourcePath = sourcePath
        self.sourceVersion = sourceVersion
        self.targetRelativePath = targetRelativePath
        self.state = state
        self.expectedSize = expectedSize
        self.confirmedLength = confirmedLength
        self.expectedSHA256 = expectedSHA256
        self.partName = partName
        self.failureReason = failureReason
        self.outputIsJPEG = outputIsJPEG
        self.livePhotoGroupID = livePhotoGroupID
        self.isFrameSource = isFrameSource
    }
}

public struct ChunkRecord: Hashable, Codable, Sendable {
    public var start: Int64
    public var length: Int64
    public var sha256: String

    public init(start: Int64, length: Int64, sha256: String) {
        self.start = start
        self.length = length
        self.sha256 = sha256
    }
}

public struct JobRecord: Hashable, Codable, Sendable, Identifiable {
    public var id: String
    public var deviceKey: String
    public var destinationID: String?
    public var launch: JobLaunch
    public var configuration: JobConfiguration
    public var selectedPaths: [PathComponents]
    public var excludedPaths: [PathComponents]
    public var explicitlySelectedTrash: [PathComponents]
    public var pendingFolders: [PathComponents]
    public var state: JobState
    public var pauseReason: PauseReason?
    public var attempt: Int
    public var createdAt: Date
    public var updatedAt: Date
    public var totalBytes: Int64
    public var completedBytes: Int64
    public var completedFiles: Int
    public var totalFiles: Int

    public init(
        id: String = UUID().uuidString,
        deviceKey: String,
        destinationID: String?,
        launch: JobLaunch,
        configuration: JobConfiguration,
        selectedPaths: [PathComponents],
        excludedPaths: [PathComponents] = [],
        explicitlySelectedTrash: [PathComponents] = [],
        pendingFolders: [PathComponents] = [],
        state: JobState = .preparing,
        pauseReason: PauseReason? = nil,
        attempt: Int = 1,
        createdAt: Date = Date(),
        updatedAt: Date = Date(),
        totalBytes: Int64 = 0,
        completedBytes: Int64 = 0,
        completedFiles: Int = 0,
        totalFiles: Int = 0
    ) {
        self.id = id
        self.deviceKey = deviceKey
        self.destinationID = destinationID
        self.launch = launch
        self.configuration = configuration
        self.selectedPaths = selectedPaths
        self.excludedPaths = excludedPaths
        self.explicitlySelectedTrash = explicitlySelectedTrash
        self.pendingFolders = pendingFolders
        self.state = state
        self.pauseReason = pauseReason
        self.attempt = attempt
        self.createdAt = createdAt
        self.updatedAt = updatedAt
        self.totalBytes = totalBytes
        self.completedBytes = completedBytes
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
    }
}

public struct JobProgress: Hashable, Sendable {
    public var state: JobState
    public var currentFileName: String?
    public var activeTransfers: Int
    public var bytesPerSecond: Double
    public var transferredBytes: Int64
    public var totalBytes: Int64
    public var completedFiles: Int
    public var totalFiles: Int
    public var pauseReason: PauseReason?
    public var message: String?

    public init(
        state: JobState,
        currentFileName: String? = nil,
        activeTransfers: Int = 0,
        bytesPerSecond: Double = 0,
        transferredBytes: Int64 = 0,
        totalBytes: Int64 = 0,
        completedFiles: Int = 0,
        totalFiles: Int = 0,
        pauseReason: PauseReason? = nil,
        message: String? = nil
    ) {
        self.state = state
        self.currentFileName = currentFileName
        self.activeTransfers = activeTransfers
        self.bytesPerSecond = bytesPerSecond
        self.transferredBytes = transferredBytes
        self.totalBytes = totalBytes
        self.completedFiles = completedFiles
        self.totalFiles = totalFiles
        self.pauseReason = pauseReason
        self.message = message
    }
}

public struct JobSummary: Hashable, Sendable {
    public var jobID: String
    public var newFiles: Int
    public var previousCopies: Int
    public var conflicts: Int
    public var errors: Int
    public var skipped: Int
    public var bytesCopied: Int64
    public var jpegCount: Int
    public var frameCount: Int
    public var destinationPath: String?
    public var destinationReachable: Bool
    public var isComplete: Bool
    public var notes: [String]

    public init(
        jobID: String,
        newFiles: Int = 0,
        previousCopies: Int = 0,
        conflicts: Int = 0,
        errors: Int = 0,
        skipped: Int = 0,
        bytesCopied: Int64 = 0,
        jpegCount: Int = 0,
        frameCount: Int = 0,
        destinationPath: String? = nil,
        destinationReachable: Bool = false,
        isComplete: Bool = false,
        notes: [String] = []
    ) {
        self.jobID = jobID
        self.newFiles = newFiles
        self.previousCopies = previousCopies
        self.conflicts = conflicts
        self.errors = errors
        self.skipped = skipped
        self.bytesCopied = bytesCopied
        self.jpegCount = jpegCount
        self.frameCount = frameCount
        self.destinationPath = destinationPath
        self.destinationReachable = destinationReachable
        self.isComplete = isComplete
        self.notes = notes
    }
}
