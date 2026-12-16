import Foundation

public struct CopyRecord: Hashable, Codable, Sendable {
    public var deviceKey: String
    public var sourcePath: PathComponents
    public var sourceVersion: SourceVersion
    public var destinationID: String
    public var targetPath: PathComponents
    public var sha256: String
    public var size: Int64
    public var verifiedAt: Date

    public init(
        deviceKey: String,
        sourcePath: PathComponents,
        sourceVersion: SourceVersion,
        destinationID: String,
        targetPath: PathComponents,
        sha256: String,
        size: Int64,
        verifiedAt: Date = Date()
    ) {
        self.deviceKey = deviceKey
        self.sourcePath = sourcePath
        self.sourceVersion = sourceVersion
        self.destinationID = destinationID
        self.targetPath = targetPath
        self.sha256 = sha256
        self.size = size
        self.verifiedAt = verifiedAt
    }
}

public enum DeletionAttemptState: String, Codable, Sendable {
    case pending
    case succeeded
    case failed
    case unknown
    case refused

    public var title: String {
        switch self {
        case .pending: return "Исход неизвестен"
        case .succeeded: return "Удалено"
        case .failed: return "Не удалено"
        case .unknown: return "Не удалось проверить"
        case .refused: return "Отказано устройством"
        }
    }
}

public struct DeletionAttemptRecord: Hashable, Codable, Sendable {
    public var attemptID: String
    public var jobID: String
    public var itemPath: PathComponents
    public var state: DeletionAttemptState
    public var result: String?
    public var createdAt: Date
    public var updatedAt: Date
}

public struct ExportedFrame: Hashable, Codable, Sendable {
    public var fileName: String
    public var sha256: String
    public var index: Int

    public init(fileName: String, sha256: String, index: Int) {
        self.fileName = fileName
        self.sha256 = sha256
        self.index = index
    }
}

public struct FrameExportRecord: Hashable, Codable, Sendable {
    public var jobID: String
    public var movPath: PathComponents
    public var destinationID: String
    public var state: String
    public var version: Int
    public var frames: [ExportedFrame]
}

public struct JpegExportRecord: Hashable, Codable, Sendable {
    public var jobID: String
    public var itemPath: PathComponents
    public var destinationID: String
    public var targetPath: PathComponents
    public var sourceVersion: SourceVersion
    public var conversionVersion: Int
    public var params: String
    public var state: String
    public var tempFlag: Bool
    public var size: Int64?
    public var sha256: String?
}

extension TransferStore {
    // MARK: - Jobs

    public func saveJob(_ job: JobRecord) throws {
        let encoder = JSONEncoder()
        let selected = try encoder.encode(job.selectedPaths.map(\.storageKey))
        let excluded = try encoder.encode(job.excludedPaths.map(\.storageKey))
        let trash = try encoder.encode(job.explicitlySelectedTrash.map(\.storageKey))
        let pending = try encoder.encode(job.pendingFolders.map(\.storageKey))
        try queue.sync {
            try db.run(
                """
                INSERT INTO Job(jobID, deviceKey, destinationID, launch, filter, showRecentlyDeleted,
                    includeLiveVideo, groupBursts, hideShots, makeJPEG, keepHEIC, liveMode,
                    selectedPaths, excludedPaths, trashSelected, pendingFolders, state, pauseReason,
                    attempt, createdAt, updatedAt, totalBytes, completedBytes, completedFiles, totalFiles)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                ON CONFLICT(jobID) DO UPDATE SET
                    destinationID = excluded.destinationID, state = excluded.state,
                    pauseReason = excluded.pauseReason, attempt = excluded.attempt,
                    updatedAt = excluded.updatedAt, totalBytes = excluded.totalBytes,
                    completedBytes = excluded.completedBytes, completedFiles = excluded.completedFiles,
                    totalFiles = excluded.totalFiles, pendingFolders = excluded.pendingFolders,
                    selectedPaths = excluded.selectedPaths, excludedPaths = excluded.excludedPaths,
                    trashSelected = excluded.trashSelected;
                """,
                bind: [
                    .text(job.id),
                    .text(job.deviceKey),
                    SQLiteValue(job.destinationID),
                    .text(job.launch.rawValue),
                    .text(job.configuration.filter.rawValue),
                    .int(job.configuration.showRecentlyDeleted ? 1 : 0),
                    .int(job.configuration.includeLiveVideo ? 1 : 0),
                    .int(job.configuration.groupBursts ? 1 : 0),
                    .int(job.configuration.hideScreenshots ? 1 : 0),
                    .int(job.configuration.makeJPEG ? 1 : 0),
                    .int(job.configuration.keepHEIC ? 1 : 0),
                    .text(job.configuration.liveMode.rawValue),
                    .blob(selected),
                    .blob(excluded),
                    .blob(trash),
                    .blob(pending),
                    .text(job.state.rawValue),
                    SQLiteValue(job.pauseReason?.rawValue),
                    .int(Int64(job.attempt)),
                    .double(job.createdAt.timeIntervalSince1970),
                    .double(job.updatedAt.timeIntervalSince1970),
                    .int(job.totalBytes),
                    .int(job.completedBytes),
                    .int(Int64(job.completedFiles)),
                    .int(Int64(job.totalFiles))
                ]
            )
        }
    }

    public func loadJob(id: String) throws -> JobRecord? {
        try queue.sync { try loadJobUnlocked(id: id) }
    }

    func loadJobUnlocked(id: String) throws -> JobRecord? {
        try db.queryOne(
            """
            SELECT jobID, deviceKey, destinationID, launch, filter, showRecentlyDeleted,
                   includeLiveVideo, groupBursts, hideShots, makeJPEG, keepHEIC, liveMode,
                   selectedPaths, excludedPaths, trashSelected, pendingFolders, state, pauseReason,
                   attempt, createdAt, updatedAt, totalBytes, completedBytes, completedFiles, totalFiles
            FROM Job WHERE jobID = ?;
            """,
            bind: [.text(id)],
            map: Self.mapJobRow
        )
    }

    public func latestJob(deviceKey: String) throws -> JobRecord? {
        try queue.sync {
            try db.queryOne(
                """
                SELECT jobID, deviceKey, destinationID, launch, filter, showRecentlyDeleted,
                       includeLiveVideo, groupBursts, hideShots, makeJPEG, keepHEIC, liveMode,
                       selectedPaths, excludedPaths, trashSelected, pendingFolders, state, pauseReason,
                       attempt, createdAt, updatedAt, totalBytes, completedBytes, completedFiles, totalFiles
                FROM Job WHERE deviceKey = ? ORDER BY updatedAt DESC LIMIT 1;
                """,
                bind: [.text(deviceKey)],
                map: Self.mapJobRow
            )
        }
    }

    public func activeJob(deviceKey: String) throws -> JobRecord? {
        try queue.sync {
            try db.queryOne(
                """
                SELECT jobID, deviceKey, destinationID, launch, filter, showRecentlyDeleted,
                       includeLiveVideo, groupBursts, hideShots, makeJPEG, keepHEIC, liveMode,
                       selectedPaths, excludedPaths, trashSelected, pendingFolders, state, pauseReason,
                       attempt, createdAt, updatedAt, totalBytes, completedBytes, completedFiles, totalFiles
                FROM Job
                WHERE deviceKey = ? AND state IN ('preparing','copying','frames','jpeg','finishing','paused')
                ORDER BY updatedAt DESC LIMIT 1;
                """,
                bind: [.text(deviceKey)],
                map: Self.mapJobRow
            )
        }
    }

    public func updateJobState(_ jobID: String, state: JobState, reason: PauseReason? = nil) throws {
        try queue.sync {
            try db.run(
                "UPDATE Job SET state = ?, pauseReason = ?, updatedAt = ? WHERE jobID = ?;",
                bind: [
                    .text(state.rawValue),
                    SQLiteValue(reason?.rawValue),
                    .double(Date().timeIntervalSince1970),
                    .text(jobID)
                ]
            )
        }
    }

    public func updateJobProgress(
        _ jobID: String,
        totalBytes: Int64,
        completedBytes: Int64,
        completedFiles: Int,
        totalFiles: Int
    ) throws {
        try queue.sync {
            try db.run(
                """
                UPDATE Job SET totalBytes = ?, completedBytes = ?, completedFiles = ?,
                    totalFiles = ?, updatedAt = ? WHERE jobID = ?;
                """,
                bind: [
                    .int(totalBytes),
                    .int(completedBytes),
                    .int(Int64(completedFiles)),
                    .int(Int64(totalFiles)),
                    .double(Date().timeIntervalSince1970),
                    .text(jobID)
                ]
            )
        }
    }

    public func deleteJob(_ jobID: String) throws {
        try queue.sync {
            try db.run("DELETE FROM Job WHERE jobID = ?;", bind: [.text(jobID)])
        }
    }

    static func mapJobRow(_ row: SQLiteRow) throws -> JobRecord {
        let decoder = JSONDecoder()
        func paths(_ index: Int32) throws -> [PathComponents] {
            guard let data = row.data(index) else { return [] }
            let keys = (try? decoder.decode([String].self, from: data)) ?? []
            return keys.map(PathComponents.init(storageKey:))
        }
        let launch = JobLaunch(rawValue: row.text(3) ?? "") ?? .button
        let configuration = JobConfiguration(
            filter: TypeFilter(rawValue: row.text(4) ?? "") ?? .photos,
            showRecentlyDeleted: row.bool(5) ?? false,
            includeLiveVideo: row.bool(6) ?? false,
            groupBursts: row.bool(7) ?? false,
            hideScreenshots: row.bool(8) ?? false,
            makeJPEG: row.bool(9) ?? false,
            keepHEIC: row.bool(10) ?? false,
            liveMode: LiveMode(rawValue: row.text(11) ?? "") ?? .photo
        )
        return JobRecord(
            id: try row.requiredText(0),
            deviceKey: try row.requiredText(1),
            destinationID: row.text(2),
            launch: launch,
            configuration: configuration,
            selectedPaths: try paths(12),
            excludedPaths: try paths(13),
            explicitlySelectedTrash: try paths(14),
            pendingFolders: try paths(15),
            state: JobState(rawValue: row.text(16) ?? "") ?? .paused,
            pauseReason: PauseReason(rawValue: row.text(17) ?? ""),
            attempt: Int(row.int(18) ?? 1),
            createdAt: row.date(19) ?? Date(),
            updatedAt: row.date(20) ?? Date(),
            totalBytes: row.int(21) ?? 0,
            completedBytes: row.int(22) ?? 0,
            completedFiles: Int(row.int(23) ?? 0),
            totalFiles: Int(row.int(24) ?? 0)
        )
    }

    // MARK: - Items and chunks

    public func upsertItems(_ items: [JobItem]) throws {
        guard !items.isEmpty else { return }
        try queue.sync {
            try db.transaction {
                for item in items {
                    try db.run(
                        """
                        INSERT INTO Item(jobID, path, sourceVersionType, sourceVersionSize,
                            sourceVersionModified, targetPath, state, expectedSize, confirmedLength,
                            expectedSHA256, partName, failureReason, outputIsJPEG, liveGroup, isFrameSource)
                        VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                        ON CONFLICT(jobID, path) DO UPDATE SET
                            sourceVersionType = excluded.sourceVersionType,
                            sourceVersionSize = excluded.sourceVersionSize,
                            sourceVersionModified = excluded.sourceVersionModified,
                            targetPath = excluded.targetPath,
                            state = excluded.state,
                            expectedSize = excluded.expectedSize,
                            confirmedLength = excluded.confirmedLength,
                            expectedSHA256 = excluded.expectedSHA256,
                            partName = excluded.partName,
                            failureReason = excluded.failureReason,
                            outputIsJPEG = excluded.outputIsJPEG,
                            liveGroup = excluded.liveGroup,
                            isFrameSource = excluded.isFrameSource;
                        """,
                        bind: [
                            .text(item.jobID),
                            .text(item.sourcePath.storageKey),
                            .text(item.sourceVersion.type),
                            .int(item.sourceVersion.size),
                            SQLiteValue(date: item.sourceVersion.modified),
                            .text(item.targetRelativePath.storageKey),
                            .text(item.state.rawValue),
                            .int(item.expectedSize),
                            .int(item.confirmedLength),
                            SQLiteValue(item.expectedSHA256),
                            SQLiteValue(item.partName),
                            SQLiteValue(item.failureReason),
                            .int(item.outputIsJPEG ? 1 : 0),
                            SQLiteValue(item.livePhotoGroupID),
                            .int(item.isFrameSource ? 1 : 0)
                        ]
                    )
                }
            }
        }
    }

    public func items(jobID: String) throws -> [JobItem] {
        try queue.sync {
            try db.query(
                """
                SELECT jobID, path, sourceVersionType, sourceVersionSize, sourceVersionModified,
                       targetPath, state, expectedSize, confirmedLength, expectedSHA256, partName,
                       failureReason, outputIsJPEG, liveGroup, isFrameSource
                FROM Item WHERE jobID = ? ORDER BY path;
                """,
                bind: [.text(jobID)]
            ) { row in
                JobItem(
                    jobID: try row.requiredText(0),
                    sourcePath: PathComponents(storageKey: try row.requiredText(1)),
                    sourceVersion: SourceVersion(
                        type: row.text(2) ?? "",
                        size: row.int(3) ?? 0,
                        modified: row.date(4)
                    ),
                    targetRelativePath: PathComponents(storageKey: try row.requiredText(5)),
                    state: ItemState(rawValue: row.text(6) ?? "") ?? .planned,
                    expectedSize: row.int(7) ?? 0,
                    confirmedLength: row.int(8) ?? 0,
                    expectedSHA256: row.text(9),
                    partName: row.text(10),
                    failureReason: row.text(11),
                    outputIsJPEG: row.bool(12) ?? false,
                    livePhotoGroupID: row.text(13),
                    isFrameSource: row.bool(14) ?? false
                )
            }
        }
    }

    public func updateItem(_ item: JobItem) throws {
        try queue.sync {
            try db.run(
                """
                UPDATE Item SET targetPath = ?, state = ?, expectedSize = ?, confirmedLength = ?,
                    expectedSHA256 = ?, partName = ?, failureReason = ? WHERE jobID = ? AND path = ?;
                """,
                bind: [
                    .text(item.targetRelativePath.storageKey),
                    .text(item.state.rawValue),
                    .int(item.expectedSize),
                    .int(item.confirmedLength),
                    SQLiteValue(item.expectedSHA256),
                    SQLiteValue(item.partName),
                    SQLiteValue(item.failureReason),
                    .text(item.jobID),
                    .text(item.sourcePath.storageKey)
                ]
            )
        }
    }

    public func appendChunk(jobID: String, itemPath: PathComponents, chunk: ChunkRecord, confirmedLength: Int64) throws {
        try queue.sync {
            try db.transaction {
                try db.run(
                    """
                    INSERT OR REPLACE INTO Chunk(jobID, itemPath, start, length, sha256)
                    VALUES(?, ?, ?, ?, ?);
                    """,
                    bind: [
                        .text(jobID),
                        .text(itemPath.storageKey),
                        .int(chunk.start),
                        .int(chunk.length),
                        .text(chunk.sha256)
                    ]
                )
                try db.run(
                    "UPDATE Item SET confirmedLength = ? WHERE jobID = ? AND path = ?;",
                    bind: [.int(confirmedLength), .text(jobID), .text(itemPath.storageKey)]
                )
            }
        }
    }

    public func chunks(jobID: String, itemPath: PathComponents) throws -> [ChunkRecord] {
        try queue.sync {
            try db.query(
                """
                SELECT start, length, sha256 FROM Chunk
                WHERE jobID = ? AND itemPath = ? ORDER BY start;
                """,
                bind: [.text(jobID), .text(itemPath.storageKey)]
            ) { row in
                ChunkRecord(
                    start: row.int(0) ?? 0,
                    length: row.int(1) ?? 0,
                    sha256: try row.requiredText(2)
                )
            }
        }
    }

    public func trimChunks(jobID: String, itemPath: PathComponents, keepLength: Int64) throws {
        try queue.sync {
            try db.transaction {
                try db.run(
                    """
                    DELETE FROM Chunk WHERE jobID = ? AND itemPath = ? AND (start + length) > ?;
                    """,
                    bind: [.text(jobID), .text(itemPath.storageKey), .int(keepLength)]
                )
                try db.run(
                    "UPDATE Item SET confirmedLength = ? WHERE jobID = ? AND path = ?;",
                    bind: [.int(keepLength), .text(jobID), .text(itemPath.storageKey)]
                )
            }
        }
    }

    public func clearChunks(jobID: String, itemPath: PathComponents) throws {
        try queue.sync {
            try db.run(
                "DELETE FROM Chunk WHERE jobID = ? AND itemPath = ?;",
                bind: [.text(jobID), .text(itemPath.storageKey)]
            )
        }
    }

    // MARK: - Copies

    public func recordCopy(_ record: CopyRecord) throws {
        try queue.sync {
            try db.transaction {
                try db.run(
                    """
                    INSERT OR REPLACE INTO Copy(deviceKey, sourcePath, versionType, versionSize,
                        versionModified, destinationID, targetPath, sha256, size, verifiedAt)
                    VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                    """,
                    bind: [
                        .text(record.deviceKey),
                        .text(record.sourcePath.storageKey),
                        .text(record.sourceVersion.type),
                        .int(record.sourceVersion.size),
                        SQLiteValue(date: record.sourceVersion.modified),
                        .text(record.destinationID),
                        .text(record.targetPath.storageKey),
                        .text(record.sha256),
                        .int(record.size),
                        .double(record.verifiedAt.timeIntervalSince1970)
                    ]
                )
                let weight = Self.weight(record)
                try adjustWeight(deviceKey: record.deviceKey, delta: weight)
            }
        }
    }

    public func copyRecord(
        deviceKey: String,
        sourcePath: PathComponents,
        version: SourceVersion,
        destinationID: String,
        targetPath: PathComponents
    ) throws -> CopyRecord? {
        try queue.sync {
            try db.queryOne(
                """
                SELECT deviceKey, sourcePath, versionType, versionSize, versionModified,
                       destinationID, targetPath, sha256, size, verifiedAt
                FROM Copy
                WHERE deviceKey = ? AND sourcePath = ? AND versionType = ? AND versionSize = ?
                    AND destinationID = ? AND targetPath = ?;
                """,
                bind: [
                    .text(deviceKey),
                    .text(sourcePath.storageKey),
                    .text(version.type),
                    .int(version.size),
                    .text(destinationID),
                    .text(targetPath.storageKey)
                ],
                map: Self.mapCopyRow
            )
        }
    }

    public func copies(deviceKey: String, destinationID: String) throws -> [CopyRecord] {
        try queue.sync {
            try db.query(
                """
                SELECT deviceKey, sourcePath, versionType, versionSize, versionModified,
                       destinationID, targetPath, sha256, size, verifiedAt
                FROM Copy WHERE deviceKey = ? AND destinationID = ?;
                """,
                bind: [.text(deviceKey), .text(destinationID)],
                map: Self.mapCopyRow
            )
        }
    }

    public func removeCopy(_ record: CopyRecord) throws {
        try queue.sync {
            try db.transaction {
                try db.run(
                    """
                    DELETE FROM Copy WHERE deviceKey = ? AND sourcePath = ? AND versionType = ?
                        AND versionSize = ? AND destinationID = ? AND targetPath = ?;
                    """,
                    bind: [
                        .text(record.deviceKey),
                        .text(record.sourcePath.storageKey),
                        .text(record.sourceVersion.type),
                        .int(record.sourceVersion.size),
                        .text(record.destinationID),
                        .text(record.targetPath.storageKey)
                    ]
                )
                try adjustWeight(deviceKey: record.deviceKey, delta: -Self.weight(record))
            }
        }
    }

    static func mapCopyRow(_ row: SQLiteRow) throws -> CopyRecord {
        CopyRecord(
            deviceKey: try row.requiredText(0),
            sourcePath: PathComponents(storageKey: try row.requiredText(1)),
            sourceVersion: SourceVersion(
                type: row.text(2) ?? "",
                size: row.int(3) ?? 0,
                modified: row.date(4)
            ),
            destinationID: try row.requiredText(5),
            targetPath: PathComponents(storageKey: try row.requiredText(6)),
            sha256: try row.requiredText(7),
            size: row.int(8) ?? 0,
            verifiedAt: row.date(9) ?? Date()
        )
    }

    static func weight(_ record: CopyRecord) -> Int64 {
        Int64(96 + record.deviceKey.utf8.count + record.sourcePath.storageKey.utf8.count
            + record.sourceVersion.type.utf8.count + record.destinationID.utf8.count
            + record.targetPath.storageKey.utf8.count + record.sha256.utf8.count)
    }

    // MARK: - Deletion attempts

    public func beginDeletionAttempt(jobID: String, itemPath: PathComponents, now: Date = Date()) throws -> DeletionAttemptRecord {
        try queue.sync {
            if let existing = try db.queryOne(
                """
                SELECT attemptID, jobID, itemPath, state, result, createdAt, updatedAt
                FROM DeletionAttempt WHERE jobID = ? AND itemPath = ?;
                """,
                bind: [.text(jobID), .text(itemPath.storageKey)],
                map: Self.mapDeletionRow
            ) {
                return existing
            }
            let record = DeletionAttemptRecord(
                attemptID: UUID().uuidString,
                jobID: jobID,
                itemPath: itemPath,
                state: .pending,
                result: nil,
                createdAt: now,
                updatedAt: now
            )
            try db.run(
                """
                INSERT INTO DeletionAttempt(attemptID, jobID, itemPath, state, result, createdAt, updatedAt)
                VALUES(?, ?, ?, ?, ?, ?, ?);
                """,
                bind: [
                    .text(record.attemptID),
                    .text(record.jobID),
                    .text(record.itemPath.storageKey),
                    .text(record.state.rawValue),
                    .null,
                    .double(now.timeIntervalSince1970),
                    .double(now.timeIntervalSince1970)
                ]
            )
            return record
        }
    }

    public func finishDeletionAttempt(_ attemptID: String, state: DeletionAttemptState, result: String?) throws {
        try queue.sync {
            try db.run(
                "UPDATE DeletionAttempt SET state = ?, result = ?, updatedAt = ? WHERE attemptID = ?;",
                bind: [
                    .text(state.rawValue),
                    SQLiteValue(result),
                    .double(Date().timeIntervalSince1970),
                    .text(attemptID)
                ]
            )
        }
    }

    public func deletionAttempts(jobID: String) throws -> [DeletionAttemptRecord] {
        try queue.sync {
            try db.query(
                """
                SELECT attemptID, jobID, itemPath, state, result, createdAt, updatedAt
                FROM DeletionAttempt WHERE jobID = ? ORDER BY createdAt;
                """,
                bind: [.text(jobID)],
                map: Self.mapDeletionRow
            )
        }
    }

    static func mapDeletionRow(_ row: SQLiteRow) throws -> DeletionAttemptRecord {
        DeletionAttemptRecord(
            attemptID: try row.requiredText(0),
            jobID: try row.requiredText(1),
            itemPath: PathComponents(storageKey: try row.requiredText(2)),
            state: DeletionAttemptState(rawValue: row.text(3) ?? "") ?? .unknown,
            result: row.text(4),
            createdAt: row.date(5) ?? Date(),
            updatedAt: row.date(6) ?? Date()
        )
    }

    // MARK: - Frame and JPEG exports

    public func saveFrameExport(_ record: FrameExportRecord) throws {
        let data = try JSONEncoder().encode(record.frames)
        try queue.sync {
            try db.run(
                """
                INSERT OR REPLACE INTO FrameExport(jobID, movPath, destinationID, state, version, framesJSON)
                VALUES(?, ?, ?, ?, ?, ?);
                """,
                bind: [
                    .text(record.jobID),
                    .text(record.movPath.storageKey),
                    .text(record.destinationID),
                    .text(record.state),
                    .int(Int64(record.version)),
                    .blob(data)
                ]
            )
        }
    }

    public func frameExports(jobID: String) throws -> [FrameExportRecord] {
        try queue.sync {
            try db.query(
                "SELECT jobID, movPath, destinationID, state, version, framesJSON FROM FrameExport WHERE jobID = ?;",
                bind: [.text(jobID)]
            ) { row in
                let frames = (try? JSONDecoder().decode([ExportedFrame].self, from: row.data(5) ?? Data())) ?? []
                return FrameExportRecord(
                    jobID: try row.requiredText(0),
                    movPath: PathComponents(storageKey: try row.requiredText(1)),
                    destinationID: try row.requiredText(2),
                    state: try row.requiredText(3),
                    version: Int(row.int(4) ?? 0),
                    frames: frames
                )
            }
        }
    }

    public func saveJpegExport(_ record: JpegExportRecord) throws {
        try queue.sync {
            try db.run(
                """
                INSERT OR REPLACE INTO JpegExport(jobID, itemPath, destinationID, targetPath,
                    sourceVersionType, sourceVersionSize, sourceVersionModified, conversionVersion,
                    params, state, tempFlag, size, sha256)
                VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                """,
                bind: [
                    .text(record.jobID),
                    .text(record.itemPath.storageKey),
                    .text(record.destinationID),
                    .text(record.targetPath.storageKey),
                    .text(record.sourceVersion.type),
                    .int(record.sourceVersion.size),
                    SQLiteValue(date: record.sourceVersion.modified),
                    .int(Int64(record.conversionVersion)),
                    .text(record.params),
                    .text(record.state),
                    .int(record.tempFlag ? 1 : 0),
                    SQLiteValue(record.size),
                    SQLiteValue(record.sha256)
                ]
            )
        }
    }

    /// Только для предпросмотра. Дату берём у задания, контрольную сумму у готового JPEG.
    /// При проверке оригиналов для удаления используем только записи Copy.
    package func exportedJPEGs(deviceKey: String, destinationID: String) throws -> [CopyRecord] {
        try queue.sync {
            try db.query(
                """
                SELECT j.deviceKey, e.itemPath, e.sourceVersionType, e.sourceVersionSize, e.sourceVersionModified,
                       e.destinationID, e.targetPath, e.sha256, e.size, j.updatedAt
                FROM JpegExport e
                JOIN Job j ON j.jobID = e.jobID AND j.destinationID = e.destinationID
                WHERE j.deviceKey = ? AND e.destinationID = ?
                  AND e.state = 'done' AND e.tempFlag = 0 AND e.size > 0 AND length(e.sha256) = 64
                ORDER BY j.updatedAt DESC;
                """,
                bind: [.text(deviceKey), .text(destinationID)],
                map: Self.mapCopyRow
            )
        }
    }

    public func jpegExport(jobID: String, itemPath: PathComponents) throws -> JpegExportRecord? {
        try queue.sync {
            try db.queryOne(
                """
                SELECT jobID, itemPath, destinationID, targetPath, sourceVersionType,
                       sourceVersionSize, sourceVersionModified, conversionVersion, params,
                       state, tempFlag, size, sha256
                FROM JpegExport WHERE jobID = ? AND itemPath = ?;
                """,
                bind: [.text(jobID), .text(itemPath.storageKey)]
            ) { row in
                JpegExportRecord(
                    jobID: try row.requiredText(0),
                    itemPath: PathComponents(storageKey: try row.requiredText(1)),
                    destinationID: try row.requiredText(2),
                    targetPath: PathComponents(storageKey: try row.requiredText(3)),
                    sourceVersion: SourceVersion(
                        type: row.text(4) ?? "",
                        size: row.int(5) ?? 0,
                        modified: row.date(6)
                    ),
                    conversionVersion: Int(row.int(7) ?? 0),
                    params: row.text(8) ?? "",
                    state: row.text(9) ?? "",
                    tempFlag: row.bool(10) ?? false,
                    size: row.int(11),
                    sha256: row.text(12)
                )
            }
        }
    }
}
