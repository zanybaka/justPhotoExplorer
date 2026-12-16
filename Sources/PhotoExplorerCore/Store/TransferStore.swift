import Foundation

public struct CatalogApplyResult: Equatable, Sendable {
    public var added: Int
    public var updated: Int
    public var removed: Int
    public var unchanged: Int

    public init(added: Int = 0, updated: Int = 0, removed: Int = 0, unchanged: Int = 0) {
        self.added = added
        self.updated = updated
        self.removed = removed
        self.unchanged = unchanged
    }
}

public struct CatalogCounts: Equatable, Sendable {
    public var photos: Int
    public var screenshots: Int
    public var videos: Int
    public var others: Int
    public var total: Int

    public init(photos: Int = 0, screenshots: Int = 0, videos: Int = 0, others: Int = 0, total: Int = 0) {
        self.photos = photos
        self.screenshots = screenshots
        self.videos = videos
        self.others = others
        self.total = total
    }
}

public struct DestinationRecord: Hashable, Codable, Sendable {
    public var destinationID: String
    public var bookmark: Data?
    public var volumeUUID: String?
    public var folderID: String?
    public var lastPath: String?
    public var createdAt: Date

    public init(
        destinationID: String,
        bookmark: Data?,
        volumeUUID: String?,
        folderID: String?,
        lastPath: String?,
        createdAt: Date = Date()
    ) {
        self.destinationID = destinationID
        self.bookmark = bookmark
        self.volumeUUID = volumeUUID
        self.folderID = folderID
        self.lastPath = lastPath
        self.createdAt = createdAt
    }
}

public final class TransferStore: @unchecked Sendable {
    public static let supportedSchemaVersion = 1

    let db: SQLiteDatabase
    let keyProvider: DeviceKeyProviding
    let queue = DispatchQueue(label: "justPhotoExplorer.transferstore")

    public init(url: URL, keyProvider: DeviceKeyProviding) throws {
        self.keyProvider = keyProvider
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        self.db = try SQLiteDatabase(url: url)
        do {
            try migrate()
            let check: String? = try db.queryOne("PRAGMA quick_check;") { $0.text(0) } ?? nil
            if let check, check != "ok" {
                throw StorageError.corrupted(check)
            }
        } catch {
            db.close()
            throw error
        }
        try? FileManager.default.setAttributes(
            [.posixPermissions: 0o600],
            ofItemAtPath: url.path
        )
    }

    public func close() {
        queue.sync {
            db.close()
        }
    }

    public var schemaVersion: Int {
        (try? queue.sync {
            try db.queryOne("PRAGMA user_version;") { Int($0.int(0) ?? 0) } ?? 0
        }) ?? 0
    }

    private func migrate() throws {
        let version = try db.queryOne("PRAGMA user_version;") { Int($0.int(0) ?? 0) } ?? 0
        if version > Self.supportedSchemaVersion {
            throw StorageError.newerSchema(found: version, supported: Self.supportedSchemaVersion)
        }
        if version == 0 {
            try createSchema()
            try db.execute("PRAGMA user_version = 1;")
        }
    }

    private func createSchema() throws {
        let schema = """
        CREATE TABLE IF NOT EXISTS Device (
            deviceKey TEXT PRIMARY KEY,
            displayName TEXT NOT NULL,
            model TEXT,
            lastConnected REAL,
            weight INTEGER NOT NULL DEFAULT 0
        );
        CREATE TABLE IF NOT EXISTS BrowserState (
            deviceKey TEXT PRIMARY KEY REFERENCES Device(deviceKey) ON DELETE CASCADE,
            path TEXT NOT NULL
        );
        CREATE TABLE IF NOT EXISTS Folder (
            deviceKey TEXT NOT NULL,
            path TEXT NOT NULL,
            parent TEXT NOT NULL,
            name TEXT NOT NULL,
            generation INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (deviceKey, path),
            FOREIGN KEY (deviceKey) REFERENCES Device(deviceKey) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_folder_parent ON Folder(deviceKey, parent);
        CREATE TABLE IF NOT EXISTS Catalog (
            deviceKey TEXT NOT NULL,
            path TEXT NOT NULL,
            parent TEXT NOT NULL,
            name TEXT NOT NULL,
            category TEXT NOT NULL,
            type TEXT NOT NULL,
            size INTEGER,
            modified REAL,
            generation INTEGER NOT NULL DEFAULT 0,
            quality TEXT NOT NULL DEFAULT 'unknown',
            screenshot TEXT NOT NULL DEFAULT 'unknown',
            trash TEXT NOT NULL DEFAULT 'unknown',
            metadataGeneration INTEGER NOT NULL DEFAULT 0,
            liveGroup TEXT,
            role TEXT,
            burstGroup TEXT,
            burstFolder TEXT,
            hasAdjustment INTEGER,
            sharedAlbum INTEGER,
            explicitTrashSelection INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (deviceKey, path),
            FOREIGN KEY (deviceKey) REFERENCES Device(deviceKey) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_catalog_page
            ON Catalog(deviceKey, parent, category, modified DESC, name);
        CREATE INDEX IF NOT EXISTS idx_catalog_parent
            ON Catalog(deviceKey, parent);
        CREATE INDEX IF NOT EXISTS idx_catalog_all_page
            ON Catalog(deviceKey, parent, modified DESC, name);
        CREATE TABLE IF NOT EXISTS Destination (
            destinationID TEXT PRIMARY KEY,
            bookmark BLOB,
            volumeUUID TEXT,
            folderID TEXT,
            lastPath TEXT,
            createdAt REAL NOT NULL
        );
        CREATE TABLE IF NOT EXISTS Job (
            jobID TEXT PRIMARY KEY,
            deviceKey TEXT NOT NULL,
            destinationID TEXT,
            launch TEXT NOT NULL,
            filter TEXT NOT NULL,
            showRecentlyDeleted INTEGER NOT NULL,
            includeLiveVideo INTEGER NOT NULL,
            groupBursts INTEGER NOT NULL,
            hideShots INTEGER NOT NULL,
            makeJPEG INTEGER NOT NULL,
            keepHEIC INTEGER NOT NULL,
            liveMode TEXT NOT NULL,
            selectedPaths BLOB NOT NULL,
            excludedPaths BLOB NOT NULL,
            trashSelected BLOB NOT NULL,
            pendingFolders BLOB NOT NULL,
            state TEXT NOT NULL,
            pauseReason TEXT,
            attempt INTEGER NOT NULL DEFAULT 1,
            createdAt REAL NOT NULL,
            updatedAt REAL NOT NULL,
            totalBytes INTEGER NOT NULL DEFAULT 0,
            completedBytes INTEGER NOT NULL DEFAULT 0,
            completedFiles INTEGER NOT NULL DEFAULT 0,
            totalFiles INTEGER NOT NULL DEFAULT 0,
            FOREIGN KEY (deviceKey) REFERENCES Device(deviceKey) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_job_state ON Job(state, updatedAt DESC);
        CREATE INDEX IF NOT EXISTS idx_job_device ON Job(deviceKey, updatedAt DESC);
        CREATE TABLE IF NOT EXISTS Item (
            jobID TEXT NOT NULL,
            path TEXT NOT NULL,
            sourceVersionType TEXT NOT NULL,
            sourceVersionSize INTEGER NOT NULL,
            sourceVersionModified REAL,
            targetPath TEXT NOT NULL,
            state TEXT NOT NULL,
            expectedSize INTEGER NOT NULL DEFAULT 0,
            confirmedLength INTEGER NOT NULL DEFAULT 0,
            expectedSHA256 TEXT,
            partName TEXT,
            failureReason TEXT,
            outputIsJPEG INTEGER NOT NULL DEFAULT 0,
            liveGroup TEXT,
            isFrameSource INTEGER NOT NULL DEFAULT 0,
            PRIMARY KEY (jobID, path),
            FOREIGN KEY (jobID) REFERENCES Job(jobID) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_item_state ON Item(jobID, state);
        CREATE TABLE IF NOT EXISTS Chunk (
            jobID TEXT NOT NULL,
            itemPath TEXT NOT NULL,
            start INTEGER NOT NULL,
            length INTEGER NOT NULL,
            sha256 TEXT NOT NULL,
            PRIMARY KEY (jobID, itemPath, start),
            FOREIGN KEY (jobID, itemPath) REFERENCES Item(jobID, path) ON DELETE CASCADE
        );
        CREATE TABLE IF NOT EXISTS Copy (
            deviceKey TEXT NOT NULL,
            sourcePath TEXT NOT NULL,
            versionType TEXT NOT NULL,
            versionSize INTEGER NOT NULL,
            versionModified REAL,
            destinationID TEXT NOT NULL,
            targetPath TEXT NOT NULL,
            sha256 TEXT NOT NULL,
            size INTEGER NOT NULL,
            verifiedAt REAL NOT NULL,
            PRIMARY KEY (deviceKey, sourcePath, versionType, versionSize, destinationID, targetPath)
        );
        CREATE INDEX IF NOT EXISTS idx_copy_lookup
            ON Copy(deviceKey, destinationID, targetPath, versionSize);
        CREATE TABLE IF NOT EXISTS DeletionAttempt (
            attemptID TEXT PRIMARY KEY,
            jobID TEXT NOT NULL,
            itemPath TEXT NOT NULL,
            state TEXT NOT NULL,
            result TEXT,
            createdAt REAL NOT NULL,
            updatedAt REAL NOT NULL,
            FOREIGN KEY (jobID) REFERENCES Job(jobID) ON DELETE CASCADE
        );
        CREATE INDEX IF NOT EXISTS idx_deletion_job ON DeletionAttempt(jobID, state);
        CREATE TABLE IF NOT EXISTS FrameExport (
            jobID TEXT NOT NULL,
            movPath TEXT NOT NULL,
            destinationID TEXT NOT NULL,
            state TEXT NOT NULL,
            version INTEGER NOT NULL,
            framesJSON BLOB NOT NULL,
            PRIMARY KEY (jobID, movPath),
            FOREIGN KEY (jobID) REFERENCES Job(jobID) ON DELETE CASCADE
        );
        CREATE TABLE IF NOT EXISTS JpegExport (
            jobID TEXT NOT NULL,
            itemPath TEXT NOT NULL,
            destinationID TEXT NOT NULL,
            targetPath TEXT NOT NULL,
            sourceVersionType TEXT NOT NULL,
            sourceVersionSize INTEGER NOT NULL,
            sourceVersionModified REAL,
            conversionVersion INTEGER NOT NULL,
            params TEXT NOT NULL,
            state TEXT NOT NULL,
            tempFlag INTEGER NOT NULL DEFAULT 0,
            size INTEGER,
            sha256 TEXT,
            PRIMARY KEY (jobID, itemPath),
            FOREIGN KEY (jobID, itemPath) REFERENCES Item(jobID, path) ON DELETE CASCADE
        );
        """
        try db.execute(schema)
    }

    // MARK: - Devices

    public func upsertDevice(
        deviceKey: String,
        displayName: String,
        model: String?,
        connectedAt: Date = Date()
    ) throws {
        try queue.sync {
            try db.run(
                """
                INSERT INTO Device(deviceKey, displayName, model, lastConnected, weight)
                VALUES(?, ?, ?, ?, 0)
                ON CONFLICT(deviceKey) DO UPDATE SET
                    displayName = excluded.displayName,
                    model = COALESCE(excluded.model, Device.model),
                    lastConnected = excluded.lastConnected;
                """,
                bind: [
                    .text(deviceKey),
                    .text(displayName),
                    SQLiteValue(model),
                    .double(connectedAt.timeIntervalSince1970)
                ]
            )
        }
    }

    public func devices() throws -> [KnownDevice] {
        try queue.sync {
            try db.query(
                "SELECT deviceKey, displayName, model, lastConnected FROM Device ORDER BY lastConnected DESC;"
            ) { row in
                KnownDevice(
                    deviceKey: try row.requiredText(0),
                    displayName: try row.requiredText(1),
                    model: row.text(2),
                    lastConnected: row.date(3)
                )
            }
        }
    }

    public func device(deviceKey: String) throws -> KnownDevice? {
        try queue.sync {
            try db.queryOne(
                "SELECT deviceKey, displayName, model, lastConnected FROM Device WHERE deviceKey = ?;",
                bind: [.text(deviceKey)]
            ) { row in
                KnownDevice(
                    deviceKey: try row.requiredText(0),
                    displayName: try row.requiredText(1),
                    model: row.text(2),
                    lastConnected: row.date(3)
                )
            }
        }
    }

    public func deviceKey(forStableID stableID: String) throws -> String {
        let key: Data
        do {
            key = try keyProvider.loadKey()
        } catch let error as StorageError {
            throw error
        } catch {
            throw StorageError.keyUnavailable
        }
        return DeviceKey.derive(stableID: stableID, key: key)
    }

    // MARK: - Browser state

    public func saveBrowserState(deviceKey: String, path: PathComponents) throws {
        try queue.sync {
            try db.run(
                """
                INSERT INTO BrowserState(deviceKey, path) VALUES(?, ?)
                ON CONFLICT(deviceKey) DO UPDATE SET path = excluded.path;
                """,
                bind: [.text(deviceKey), .text(path.storageKey)]
            )
        }
    }

    public func browserState(deviceKey: String) throws -> PathComponents? {
        try queue.sync {
            let value: String? = try db.queryOne(
                "SELECT path FROM BrowserState WHERE deviceKey = ?;",
                bind: [.text(deviceKey)]
            ) { $0.text(0) } ?? nil
            guard let value else { return nil }
            return PathComponents(storageKey: value)
        }
    }

    // MARK: - Catalog

    /// Применяет полный список имён одной папки. Неполный список сюда не попадает.
    public func applyCatalogSnapshot(
        deviceKey: String,
        parent: PathComponents,
        entries: [FileEntry],
        generation: Int
    ) throws -> CatalogApplyResult {
        try queue.sync {
            try db.transaction {
                let existing = try db.query(
                    """
                    SELECT path, name, category, type, size, modified, generation, quality,
                           screenshot, trash, metadataGeneration, liveGroup, role, burstGroup,
                           burstFolder, hasAdjustment, sharedAlbum, explicitTrashSelection
                    FROM Catalog WHERE deviceKey = ? AND parent = ?;
                    """,
                    bind: [.text(deviceKey), .text(parent.storageKey)],
                    map: Self.mapCatalogRow
                )
                let existingByKey = Dictionary(uniqueKeysWithValues: existing.map { ($0.path.storageKey, $0) })
                let incomingByKey = Dictionary(uniqueKeysWithValues: entries.map { ($0.path.storageKey, $0) })

                var added = 0
                var updated = 0
                var unchanged = 0
                var weightDelta: Int64 = 0

                for (key, entry) in incomingByKey {
                    guard entry.path.parent == parent else {
                        throw StorageError.invalidData("путь \(entry.path.string) не принадлежит \(parent.string)")
                    }
                    if let old = existingByKey[key] {
                        // Поколение отмечает последнее изменение строки. Сверка не переписывает весь каталог.
                        if old.size == entry.size, old.modified == entry.modified, old.type == entry.type,
                           old.category == entry.category, old.quality == entry.quality,
                           old.screenshot == entry.screenshot, old.trash == entry.trash,
                           old.relations == entry.relations, old.metadataGeneration == entry.metadataGeneration,
                           old.explicitlySelectedTrash == entry.explicitlySelectedTrash {
                            unchanged += 1
                            continue
                        }
                        try db.run(
                            """
                            UPDATE Catalog SET parent = ?, name = ?, category = ?, type = ?, size = ?,
                                modified = ?, generation = ?, quality = ?, screenshot = ?, trash = ?,
                                metadataGeneration = ?, liveGroup = ?, role = ?, burstGroup = ?,
                                burstFolder = ?, hasAdjustment = ?, sharedAlbum = ?, explicitTrashSelection = ?
                            WHERE deviceKey = ? AND path = ?;
                            """,
                            bind: [
                                .text(parent.storageKey),
                                .text(entry.name),
                                .text(entry.category.rawValue),
                                .text(entry.type),
                                SQLiteValue(entry.size),
                                SQLiteValue(date: entry.modified),
                                .int(Int64(generation)),
                                .text(entry.quality.rawValue),
                                .text(entry.screenshot.rawValue),
                                .text(entry.trash.rawValue),
                                .int(Int64(entry.metadataGeneration)),
                                SQLiteValue(entry.relations.livePhotoGroupID),
                                SQLiteValue(entry.relations.role?.rawValue),
                                SQLiteValue(entry.relations.burstGroupID),
                                SQLiteValue(entry.relations.burstSubfolderName),
                                entry.relations.hasAdjustment.map(SQLiteValue.init) ?? .null,
                                entry.relations.sharedAlbum.map(SQLiteValue.init) ?? .null,
                                .int(entry.explicitlySelectedTrash ? 1 : 0),
                                .text(deviceKey),
                                .text(key)
                            ]
                        )
                        weightDelta += Self.weight(entry) - Self.weight(old)
                        updated += 1
                    } else {
                        try db.run(
                            """
                            INSERT INTO Catalog(deviceKey, path, parent, name, category, type, size,
                                modified, generation, quality, screenshot, trash, metadataGeneration,
                                liveGroup, role, burstGroup, burstFolder, hasAdjustment, sharedAlbum,
                                explicitTrashSelection)
                            VALUES(?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?, ?);
                            """,
                            bind: [
                                .text(deviceKey),
                                .text(key),
                                .text(parent.storageKey),
                                .text(entry.name),
                                .text(entry.category.rawValue),
                                .text(entry.type),
                                SQLiteValue(entry.size),
                                SQLiteValue(date: entry.modified),
                                .int(Int64(generation)),
                                .text(entry.quality.rawValue),
                                .text(entry.screenshot.rawValue),
                                .text(entry.trash.rawValue),
                                .int(Int64(entry.metadataGeneration)),
                                SQLiteValue(entry.relations.livePhotoGroupID),
                                SQLiteValue(entry.relations.role?.rawValue),
                                SQLiteValue(entry.relations.burstGroupID),
                                SQLiteValue(entry.relations.burstSubfolderName),
                                entry.relations.hasAdjustment.map(SQLiteValue.init) ?? .null,
                                entry.relations.sharedAlbum.map(SQLiteValue.init) ?? .null,
                                .int(entry.explicitlySelectedTrash ? 1 : 0)
                            ]
                        )
                        weightDelta += Self.weight(entry)
                        added += 1
                    }
                }

                var removed = 0
                for (key, old) in existingByKey where incomingByKey[key] == nil {
                    try db.run(
                        "DELETE FROM Catalog WHERE deviceKey = ? AND path = ?;",
                        bind: [.text(deviceKey), .text(key)]
                    )
                    weightDelta -= Self.weight(old)
                    removed += 1
                }

                if weightDelta != 0 {
                    try adjustWeight(deviceKey: deviceKey, delta: weightDelta)
                }
                return CatalogApplyResult(
                    added: added,
                    updated: updated,
                    removed: removed,
                    unchanged: unchanged
                )
            }
        }
    }

    public func catalogEntries(deviceKey: String, parent: PathComponents) throws -> [FileEntry] {
        try queue.sync {
            try db.query(
                """
                SELECT path, name, category, type, size, modified, generation, quality, screenshot,
                       trash, metadataGeneration, liveGroup, role, burstGroup, burstFolder,
                       hasAdjustment, sharedAlbum, explicitTrashSelection
                FROM Catalog WHERE deviceKey = ? AND parent = ?
                ORDER BY name;
                """,
                bind: [.text(deviceKey), .text(parent.storageKey)],
                map: Self.mapCatalogRow
            )
        }
    }

    /// Суммы прямых файлов для первого показа дерева. Данные разных телефонов не смешиваются.
    public func cachedFolderSizes(deviceKey: String) throws -> [PathComponents: (bytes: Int64, complete: Bool, count: Int, hasOrdinary: Bool)] {
        try queue.sync {
            let rows = try db.query(
                """
                SELECT parent, SUM(CASE WHEN size >= 0 THEN size ELSE 0 END),
                       MIN(size IS NOT NULL AND size >= 0), COUNT(*), MAX(trash != 'recent')
                FROM Catalog
                WHERE deviceKey = ? AND name NOT GLOB '.*'
                  AND parent NOT GLOB '.*' AND parent NOT GLOB '*/.*'
                GROUP BY parent;
                """,
                bind: [.text(deviceKey)]
            ) { row in
                let parent = PathComponents(storageKey: try row.requiredText(0))
                return (parent, (row.int(1) ?? 0, row.bool(2) ?? false, Int(row.int(3) ?? 0), row.bool(4) ?? false))
            }
            return Dictionary(uniqueKeysWithValues: rows)
        }
    }

    // В двоичном порядке за "/" идёт "0". Диапазон охватывает точное имя и пути с разделителем.
    // Сравнение учитывает регистр и воспринимает символы "%" и "_" буквально.
    private static let subtreePredicate = """
        deviceKey = ?1 AND path >= ?2 AND path < (?2 || '0')
        AND (path = ?2 OR path >= (?2 || '/'))
        """

    /// Все записи поддерева, включая вложенные папки. Нужны для плана папки.
    public func catalogDescendants(deviceKey: String, path: PathComponents) throws -> [FileEntry] {
        try queue.sync {
            let predicate = path.isRoot ? "deviceKey = ?" : Self.subtreePredicate
            let bind: [SQLiteValue] = path.isRoot ? [.text(deviceKey)] : [.text(deviceKey), .text(path.storageKey)]
            return try db.query(
                """
                SELECT path, name, category, type, size, modified, generation, quality, screenshot,
                       trash, metadataGeneration, liveGroup, role, burstGroup, burstFolder,
                       hasAdjustment, sharedAlbum, explicitTrashSelection
                FROM Catalog WHERE \(predicate)
                ORDER BY path;
                """,
                bind: bind,
                map: Self.mapCatalogRow
            )
        }
    }

    /// Первая страница для окна. Использует индекс, проверяется через EXPLAIN QUERY PLAN.
    public func catalogPage(
        deviceKey: String,
        parent: PathComponents,
        filter: TypeFilter,
        sort: CatalogSort,
        limit: Int = 64,
        after pathCursor: PathComponents? = nil
    ) throws -> [FileEntry] {
        try queue.sync {
            var conditions = ["deviceKey = ?", "parent = ?"]
            var bind: [SQLiteValue] = [.text(deviceKey), .text(parent.storageKey)]
            switch filter {
            case .photos:
                conditions.append("category = 'photo'")
            case .screenshots:
                conditions.append("category = 'photo' AND screenshot = 'yes'")
            case .videos:
                conditions.append("category = 'video'")
            case .others:
                conditions.append("category = 'other'")
            case .all:
                break
            }
            let order: String
            switch sort.field {
            case .modified:
                order = "CASE WHEN modified IS NULL THEN 1 ELSE 0 END, modified \(sort.direction == .ascending ? "ASC" : "DESC"), path ASC"
            case .name:
                order = "name COLLATE NOCASE \(sort.direction == .ascending ? "ASC" : "DESC"), path ASC"
            case .type:
                order = "type COLLATE NOCASE \(sort.direction == .ascending ? "ASC" : "DESC"), path ASC"
            case .size:
                order = "CASE WHEN size IS NULL THEN 1 ELSE 0 END, size \(sort.direction == .ascending ? "ASC" : "DESC"), path ASC"
            case .quality:
                order = """
                CASE quality WHEN 'original' THEN 0 WHEN 'reduced' THEN 1 ELSE 2 END \
                \(sort.direction == .ascending ? "ASC" : "DESC"), path ASC
                """
            case .copyResult:
                order = "path ASC"
            }
            if let pathCursor {
                conditions.append("path > ?")
                bind.append(.text(pathCursor.storageKey))
            }
            let sql = """
            SELECT path, name, category, type, size, modified, generation, quality, screenshot,
                   trash, metadataGeneration, liveGroup, role, burstGroup, burstFolder,
                   hasAdjustment, sharedAlbum, explicitTrashSelection
            FROM Catalog
            WHERE \(conditions.joined(separator: " AND "))
            ORDER BY \(order)
            LIMIT ?;
            """
            bind.append(.int(Int64(max(1, limit))))
            return try db.query(sql, bind: bind) { row in
                let path = PathComponents(storageKey: try row.requiredText(0))
                var entry = FileEntry(
                    path: path,
                    type: row.text(3) ?? "",
                    category: FileCategory(rawValue: row.text(2) ?? "") ?? .other,
                    size: row.int(4),
                    modified: row.date(5),
                    quality: OriginalQuality(rawValue: row.text(7) ?? "") ?? .unknown,
                    screenshot: ScreenshotState(rawValue: row.text(8) ?? "") ?? .unknown,
                    trash: TrashState(rawValue: row.text(9) ?? "") ?? .unknown,
                    relations: MediaRelations(
                        livePhotoGroupID: row.text(11),
                        role: ResourceRole(rawValue: row.text(12) ?? ""),
                        burstGroupID: row.text(13),
                        burstSubfolderName: row.text(14),
                        hasAdjustment: row.bool(15),
                        sharedAlbum: row.bool(16)
                    ),
                    metadataGeneration: Int(row.int(10) ?? 0),
                    catalogGeneration: Int(row.int(6) ?? 0),
                    explicitlySelectedTrash: row.bool(17) ?? false
                )
                entry.type = row.text(3) ?? entry.type
                return entry
            }
        }
    }

    public func catalogCounts(deviceKey: String, parent: PathComponents) throws -> CatalogCounts {
        try queue.sync {
            try db.query(
                """
                SELECT category, screenshot, COUNT(*) FROM Catalog
                WHERE deviceKey = ? AND parent = ?
                GROUP BY category, screenshot;
                """,
                bind: [.text(deviceKey), .text(parent.storageKey)]
            ) { row in
                (row.text(0) ?? "", row.text(1) ?? "", Int(row.int(2) ?? 0))
            }
            .reduce(into: CatalogCounts()) { counts, item in
                counts.total += item.2
                switch item.0 {
                case "photo":
                    counts.photos += item.2
                    if item.1 == "yes" { counts.screenshots += item.2 }
                case "video": counts.videos += item.2
                default: counts.others += item.2
                }
            }
        }
    }

    /// В прежних версиях 0 и 1 обозначали состояние загрузки, без отпечатка медиатеки.
    public func cachedMetadataGeneration(deviceKey: String) throws -> Int? {
        try queue.sync {
            let limits = try db.queryOne(
                "SELECT MIN(metadataGeneration), MAX(metadataGeneration) FROM Catalog WHERE deviceKey = ?;",
                bind: [.text(deviceKey)]
            ) { ($0.int(0), $0.int(1)) }
            guard let limits, let generation = limits.0, generation > 1, generation == limits.1 else { return nil }
            return Int(generation)
        }
    }

    public func updateCatalogMetadata(
        deviceKey: String,
        path: PathComponents,
        quality: OriginalQuality,
        screenshot: ScreenshotState,
        trash: TrashState,
        relations: MediaRelations,
        metadataGeneration: Int
    ) throws {
        let entry = FileEntry(path: path, quality: quality, screenshot: screenshot, trash: trash,
                              relations: relations, metadataGeneration: metadataGeneration)
        try updateCatalogMetadataBatch(deviceKey: deviceKey, entries: [entry])
    }

    public func updateCatalogMetadataBatch(deviceKey: String, entries: [FileEntry]) throws {
        guard !entries.isEmpty else { return }
        try queue.sync {
            try db.transaction {
                var weightDelta: Int64 = 0
                try db.withStatement(
                    """
                    SELECT quality, screenshot, trash, liveGroup, role, burstGroup, burstFolder
                    FROM Catalog WHERE deviceKey = ?1 AND path = ?2 AND
                        (quality, screenshot, trash, liveGroup, role, burstGroup, burstFolder,
                         hasAdjustment, sharedAlbum, metadataGeneration, explicitTrashSelection)
                        IS NOT (?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12,
                            CASE WHEN ?5 = 'recent' THEN explicitTrashSelection ELSE 0 END);
                    """,
                    map: Self.storedMetadataWeight
                ) { lookup in
                    try db.withStatement(
                        """
                        UPDATE Catalog SET quality = ?3, screenshot = ?4, trash = ?5, liveGroup = ?6, role = ?7,
                            burstGroup = ?8, burstFolder = ?9, hasAdjustment = ?10, sharedAlbum = ?11,
                            metadataGeneration = ?12,
                            explicitTrashSelection = CASE WHEN ?5 = 'recent' THEN explicitTrashSelection ELSE 0 END
                        WHERE deviceKey = ?1 AND path = ?2;
                        """,
                        map: { _ in () }
                    ) { update in
                        for entry in entries {
                            let fields: [SQLiteValue] = [
                                .text(deviceKey), .text(entry.path.storageKey), .text(entry.quality.rawValue),
                                .text(entry.screenshot.rawValue), .text(entry.trash.rawValue),
                                SQLiteValue(entry.relations.livePhotoGroupID), SQLiteValue(entry.relations.role?.rawValue),
                                SQLiteValue(entry.relations.burstGroupID), SQLiteValue(entry.relations.burstSubfolderName),
                                entry.relations.hasAdjustment.map(SQLiteValue.init) ?? .null,
                                entry.relations.sharedAlbum.map(SQLiteValue.init) ?? .null,
                                .int(Int64(entry.metadataGeneration))
                            ]
                            guard let oldBytes = try lookup(fields) else { continue }
                            weightDelta += Self.metadataWeight(entry) - oldBytes
                            _ = try update(fields)
                        }
                    }
                }
                if weightDelta != 0 { try adjustWeight(deviceKey: deviceKey, delta: weightDelta) }
            }
        }
    }

    /// Снимает пометки, привязанные к прежнему снимку медиатеки.
    public func clearMetadata(deviceKey: String) throws {
        try queue.sync {
            try db.transaction {
                let predicate = """
                    deviceKey = ? AND (quality != 'unknown' OR screenshot != 'unknown' OR trash != 'unknown'
                        OR liveGroup IS NOT NULL OR role IS NOT NULL OR burstGroup IS NOT NULL
                        OR burstFolder IS NOT NULL OR hasAdjustment IS NOT NULL OR sharedAlbum IS NOT NULL
                        OR metadataGeneration != 0 OR explicitTrashSelection != 0)
                    """
                let oldWeights = try db.query(
                    """
                    SELECT quality, screenshot, trash, liveGroup, role, burstGroup, burstFolder
                    FROM Catalog WHERE \(predicate);
                    """,
                    bind: [.text(deviceKey)],
                    map: Self.storedMetadataWeight
                )
                guard !oldWeights.isEmpty else { return }
                try db.run(
                    """
                    UPDATE Catalog SET quality = 'unknown', screenshot = 'unknown', trash = 'unknown',
                        metadataGeneration = 0, liveGroup = NULL, role = NULL, burstGroup = NULL,
                        burstFolder = NULL, hasAdjustment = NULL, sharedAlbum = NULL,
                        explicitTrashSelection = 0
                    WHERE \(predicate);
                    """,
                    bind: [.text(deviceKey)]
                )
                let resetWeight = Self.metadataWeight(FileEntry(path: .root))
                let delta = resetWeight * Int64(oldWeights.count) - oldWeights.reduce(0, +)
                if delta != 0 { try adjustWeight(deviceKey: deviceKey, delta: delta) }
            }
        }
    }

    public func removeCatalogPaths(deviceKey: String, paths: [PathComponents]) throws {
        guard !paths.isEmpty else { return }
        try queue.sync {
            try db.transaction {
                var delta: Int64 = 0
                for path in paths {
                    if let old = try db.queryOne(
                        """
                        SELECT path, name, category, type, size, modified, generation, quality,
                               screenshot, trash, metadataGeneration, liveGroup, role, burstGroup,
                               burstFolder, hasAdjustment, sharedAlbum, explicitTrashSelection
                        FROM Catalog WHERE deviceKey = ? AND path = ?;
                        """,
                        bind: [.text(deviceKey), .text(path.storageKey)],
                        map: Self.mapCatalogRow
                    ) {
                        delta -= Self.weight(old)
                        try db.run(
                            "DELETE FROM Catalog WHERE deviceKey = ? AND path = ?;",
                            bind: [.text(deviceKey), .text(path.storageKey)]
                        )
                    }
                }
                if delta != 0 { try adjustWeight(deviceKey: deviceKey, delta: delta) }
            }
        }
    }

    public func explainCatalogPage(
        deviceKey: String,
        parent: PathComponents,
        filter: TypeFilter
    ) throws -> [String] {
        try queue.sync {
            let category = filter == .photos ? " AND category = 'photo'" : ""
            return try db.query(
                """
                EXPLAIN QUERY PLAN
                SELECT path FROM Catalog
                WHERE deviceKey = ? AND parent = ?\(category)
                ORDER BY CASE WHEN modified IS NULL THEN 1 ELSE 0 END, modified DESC, path ASC
                LIMIT 64;
                """,
                bind: [.text(deviceKey), .text(parent.storageKey)]
            ) { row in row.text(3) ?? "" }
        }
    }

    // MARK: - Folders

    // В ранних сборках при удалении папки удалялась только строка Folder.
    // Индекс по родителю позволяет найти и прежние пути без загрузки FileEntry.
    private func cachedChildNames(deviceKey: String, parent: PathComponents) throws -> Set<String> {
        let predicate = parent.isRoot ? "deviceKey = ? AND parent > ''"
            : "deviceKey = ?1 AND parent >= (?2 || '/') AND parent < (?2 || '0')"
        let bind: [SQLiteValue] = parent.isRoot ? [.text(deviceKey)] : [.text(deviceKey), .text(parent.storageKey)]
        let names = try db.query("SELECT DISTINCT parent FROM Catalog WHERE \(predicate);", bind: bind) { row in
            let path = PathComponents(storageKey: try row.requiredText(0))
            return path.components[parent.components.count]
        }
        return Set(names)
    }

    public func applyFolderSnapshot(
        deviceKey: String,
        parent: PathComponents,
        folders: [String],
        generation: Int
    ) throws {
        try queue.sync {
            try db.transaction {
                let existing = try db.query(
                    "SELECT name FROM Folder WHERE deviceKey = ? AND parent = ?;",
                    bind: [.text(deviceKey), .text(parent.storageKey)]
                ) { $0.text(0) ?? "" }
                let existingSet = Set(existing)
                let incomingSet = Set(folders)
                let known = try existingSet.union(cachedChildNames(deviceKey: deviceKey, parent: parent))
                var removedWeight: Int64 = 0
                for name in known.subtracting(incomingSet) {
                    let path = try parent.appending(name)
                    let bind: [SQLiteValue] = [.text(deviceKey), .text(path.storageKey)]
                    // На месте удалённой папки мог появиться файл с тем же именем.
                    let weights = try db.query(
                        """
                        DELETE FROM Catalog
                        WHERE deviceKey = ?1 AND path >= (?2 || '/') AND path < (?2 || '0')
                        RETURNING path, name, category, type, size, modified, generation, quality,
                                  screenshot, trash, metadataGeneration, liveGroup, role, burstGroup,
                                  burstFolder, hasAdjustment, sharedAlbum, explicitTrashSelection;
                        """,
                        bind: bind
                    ) { try Self.weight(Self.mapCatalogRow($0)) }
                    removedWeight += weights.reduce(0, +)
                    try db.run("DELETE FROM Folder WHERE \(Self.subtreePredicate);", bind: bind)
                }
                if removedWeight != 0 { try adjustWeight(deviceKey: deviceKey, delta: -removedWeight) }
                for name in incomingSet.subtracting(existingSet) {
                    guard let path = try? parent.appending(name) else { continue }
                    try db.run(
                        "INSERT INTO Folder(deviceKey, path, parent, name, generation) VALUES(?, ?, ?, ?, ?);",
                        bind: [
                            .text(deviceKey),
                            .text(path.storageKey),
                            .text(parent.storageKey),
                            .text(name),
                            .int(Int64(generation))
                        ]
                    )
                }
            }
        }
    }

    public func folders(deviceKey: String) throws -> [PathComponents] {
        try queue.sync {
            try db.query(
                "SELECT path FROM Folder WHERE deviceKey = ? ORDER BY path;",
                bind: [.text(deviceKey)]
            ) { row in
                PathComponents(storageKey: try row.requiredText(0))
            }
        }
    }

    public func folderChildren(deviceKey: String, parent: PathComponents) throws -> [String] {
        try queue.sync {
            try db.query(
                "SELECT name FROM Folder WHERE deviceKey = ? AND parent = ? ORDER BY name;",
                bind: [.text(deviceKey), .text(parent.storageKey)]
            ) { $0.text(0) ?? "" }
        }
    }

    // MARK: - Destinations

    public func saveDestination(_ record: DestinationRecord) throws {
        try queue.sync {
            try db.run(
                """
                INSERT INTO Destination(destinationID, bookmark, volumeUUID, folderID, lastPath, createdAt)
                VALUES(?, ?, ?, ?, ?, ?)
                ON CONFLICT(destinationID) DO UPDATE SET
                    bookmark = excluded.bookmark,
                    volumeUUID = excluded.volumeUUID,
                    folderID = excluded.folderID,
                    lastPath = excluded.lastPath;
                """,
                bind: [
                    .text(record.destinationID),
                    record.bookmark.map(SQLiteValue.blob) ?? .null,
                    SQLiteValue(record.volumeUUID),
                    SQLiteValue(record.folderID),
                    SQLiteValue(record.lastPath),
                    .double(record.createdAt.timeIntervalSince1970)
                ]
            )
        }
    }

    public func destination(_ id: String) throws -> DestinationRecord? {
        try queue.sync { try loadDestination(id) }
    }

    func loadDestination(_ id: String) throws -> DestinationRecord? {
        try db.queryOne(
            "SELECT destinationID, bookmark, volumeUUID, folderID, lastPath, createdAt FROM Destination WHERE destinationID = ?;",
            bind: [.text(id)]
        ) { row in
            DestinationRecord(
                destinationID: try row.requiredText(0),
                bookmark: row.data(1),
                volumeUUID: row.text(2),
                folderID: row.text(3),
                lastPath: row.text(4),
                createdAt: row.date(5) ?? Date()
            )
        }
    }

    public func allDestinations() throws -> [DestinationRecord] {
        try queue.sync {
            try db.query(
                "SELECT destinationID, bookmark, volumeUUID, folderID, lastPath, createdAt FROM Destination ORDER BY createdAt;"
            ) { row in
                DestinationRecord(
                    destinationID: try row.requiredText(0),
                    bookmark: row.data(1),
                    volumeUUID: row.text(2),
                    folderID: row.text(3),
                    lastPath: row.text(4),
                    createdAt: row.date(5) ?? Date()
                )
            }
        }
    }

    // MARK: - Weight

    func adjustWeight(deviceKey: String, delta: Int64) throws {
        try db.run(
            "UPDATE Device SET weight = MAX(0, weight + ?) WHERE deviceKey = ?;",
            bind: [.int(delta), .text(deviceKey)]
        )
    }

    static func weight(_ entry: FileEntry) -> Int64 {
        var bytes = 96
        bytes += entry.path.storageKey.utf8.count
        bytes += entry.path.parent?.storageKey.utf8.count ?? 0
        bytes += entry.name.utf8.count
        bytes += entry.type.utf8.count
        bytes += entry.category.rawValue.utf8.count
        return Int64(bytes) + metadataWeight(entry)
    }

    private static func storedMetadataWeight(_ row: SQLiteRow) -> Int64 {
        (0...6).reduce(0) { $0 + Int64(row.text(Int32($1))?.utf8.count ?? 0) }
    }

    private static func metadataWeight(_ entry: FileEntry) -> Int64 {
        var bytes = entry.quality.rawValue.utf8.count
        bytes += entry.screenshot.rawValue.utf8.count
        bytes += entry.trash.rawValue.utf8.count
        bytes += entry.relations.livePhotoGroupID?.utf8.count ?? 0
        bytes += entry.relations.role?.rawValue.utf8.count ?? 0
        bytes += entry.relations.burstGroupID?.utf8.count ?? 0
        bytes += entry.relations.burstSubfolderName?.utf8.count ?? 0
        return Int64(bytes)
    }

    static func mapCatalogRow(_ row: SQLiteRow) throws -> FileEntry {
        let path = PathComponents(storageKey: try row.requiredText(0))
        var entry = FileEntry(
            path: path,
            type: row.text(3) ?? "",
            category: FileCategory(rawValue: row.text(2) ?? "") ?? .other,
            size: row.int(4),
            modified: row.date(5),
            quality: OriginalQuality(rawValue: row.text(7) ?? "") ?? .unknown,
            screenshot: ScreenshotState(rawValue: row.text(8) ?? "") ?? .unknown,
            trash: TrashState(rawValue: row.text(9) ?? "") ?? .unknown,
            relations: MediaRelations(
                livePhotoGroupID: row.text(11),
                role: ResourceRole(rawValue: row.text(12) ?? ""),
                burstGroupID: row.text(13),
                burstSubfolderName: row.text(14),
                hasAdjustment: row.bool(15),
                sharedAlbum: row.bool(16)
            ),
            metadataGeneration: Int(row.int(10) ?? 0),
            catalogGeneration: Int(row.int(6) ?? 0),
            explicitlySelectedTrash: row.bool(17) ?? false
        )
        entry.type = row.text(3) ?? entry.type
        return entry
    }
}
