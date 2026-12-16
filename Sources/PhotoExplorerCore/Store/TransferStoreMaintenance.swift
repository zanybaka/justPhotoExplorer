import Foundation

public struct DatabaseStats: Hashable, Sendable {
    public var fileBytes: Int64
    public var usedPageBytes: Int64
    public var devices: [DeviceDatabaseStats]
    public var totalCatalog: Int
    public var totalCopies: Int

    public init(
        fileBytes: Int64,
        usedPageBytes: Int64,
        devices: [DeviceDatabaseStats],
        totalCatalog: Int,
        totalCopies: Int
    ) {
        self.fileBytes = fileBytes
        self.usedPageBytes = usedPageBytes
        self.devices = devices
        self.totalCatalog = totalCatalog
        self.totalCopies = totalCopies
    }
}

extension TransferStore {
    public func databaseStats() throws -> DatabaseStats {
        try queue.sync {
            let devices = try db.query(
                "SELECT deviceKey, displayName, model, lastConnected, weight FROM Device ORDER BY displayName;"
            ) { row -> (String, String, String?, Date?, Int64) in
                (
                    try row.requiredText(0),
                    try row.requiredText(1),
                    row.text(2),
                    row.date(3),
                    row.int(4) ?? 0
                )
            }
            let catalogCounts = try db.query(
                "SELECT deviceKey, COUNT(*) FROM Catalog GROUP BY deviceKey;"
            ) { row in
                (try row.requiredText(0), Int(row.int(1) ?? 0))
            }
            let copyCounts = try db.query(
                "SELECT deviceKey, COUNT(*) FROM Copy GROUP BY deviceKey;"
            ) { row in
                (try row.requiredText(0), Int(row.int(1) ?? 0))
            }
            let activeJobs = try db.query(
                """
                SELECT deviceKey, COUNT(*) FROM Job
                WHERE state IN ('preparing','copying','frames','jpeg','finishing','paused')
                GROUP BY deviceKey;
                """
            ) { row in
                (try row.requiredText(0), Int(row.int(1) ?? 0))
            }
            let activeDeletions = try db.query(
                """
                SELECT j.deviceKey, COUNT(*) FROM DeletionAttempt d
                JOIN Job j ON j.jobID = d.jobID
                WHERE d.state IN ('pending','unknown') GROUP BY j.deviceKey;
                """
            ) { row in
                (try row.requiredText(0), Int(row.int(1) ?? 0))
            }
            let pageCount = try db.queryOne("PRAGMA page_count;") { Int($0.int(0) ?? 0) } ?? 0
            let freeCount = try db.queryOne("PRAGMA freelist_count;") { Int($0.int(0) ?? 0) } ?? 0
            let pageSize = try db.queryOne("PRAGMA page_size;") { Int($0.int(0) ?? 0) } ?? 4096
            let usedPageBytes = Int64(max(0, pageCount - freeCount) * pageSize)
            let totalWeight = devices.reduce(Int64(0)) { $0 + max(0, $1.4) }
            let catalogMap = Dictionary(uniqueKeysWithValues: catalogCounts)
            let copyMap = Dictionary(uniqueKeysWithValues: copyCounts)
            let jobMap = Dictionary(uniqueKeysWithValues: activeJobs)
            let deletionMap = Dictionary(uniqueKeysWithValues: activeDeletions)

            let stats = devices.map { device -> DeviceDatabaseStats in
                let weight = max(0, device.4)
                let estimate: Int64
                if totalWeight > 0 {
                    estimate = Int64((Double(usedPageBytes) * Double(weight) / Double(totalWeight)).rounded())
                } else {
                    estimate = 0
                }
                return DeviceDatabaseStats(
                    deviceKey: device.0,
                    displayName: device.1,
                    model: device.2,
                    lastConnected: device.3,
                    catalogCount: catalogMap[device.0] ?? 0,
                    copyCount: copyMap[device.0] ?? 0,
                    estimatedBytes: estimate,
                    hasActiveJob: (jobMap[device.0] ?? 0) > 0,
                    hasActiveDeletion: (deletionMap[device.0] ?? 0) > 0
                )
            }
            return DatabaseStats(
                fileBytes: databaseFileBytesUnlocked(),
                usedPageBytes: usedPageBytes,
                devices: stats.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending },
                totalCatalog: catalogMap.values.reduce(0, +),
                totalCopies: copyMap.values.reduce(0, +)
            )
        }
    }

    public func databaseFileBytes() throws -> Int64 {
        try queue.sync { databaseFileBytesUnlocked() }
    }

    func databaseFileBytesUnlocked() -> Int64 {
        var total: Int64 = 0
        for suffix in ["", "-wal", "-shm"] {
            let path = db.url.path + suffix
            if let attributes = try? FileManager.default.attributesOfItem(atPath: path),
               let size = attributes[.size] as? NSNumber {
                total += size.int64Value
            }
        }
        return total
    }

    /// Пересчитывает хранимые веса записей. Нужен для базы без счётчиков.
    public func recalculateWeights() throws {
        try queue.sync {
            try db.transaction {
                let deviceKeys = try db.query("SELECT deviceKey FROM Device;") { try $0.requiredText(0) }
                for key in deviceKeys {
                    var weight: Int64 = 0
                    let entries = try db.query(
                        """
                        SELECT path, name, category, type, size, modified, generation, quality,
                               screenshot, trash, metadataGeneration, liveGroup, role, burstGroup,
                               burstFolder, hasAdjustment, sharedAlbum, explicitTrashSelection
                        FROM Catalog WHERE deviceKey = ?;
                        """,
                        bind: [.text(key)],
                        map: Self.mapCatalogRow
                    )
                    weight += entries.reduce(Int64(0)) { $0 + Self.weight($1) }
                    let copies = try db.query(
                        """
                        SELECT deviceKey, sourcePath, versionType, versionSize, versionModified,
                               destinationID, targetPath, sha256, size, verifiedAt
                        FROM Copy WHERE deviceKey = ?;
                        """,
                        bind: [.text(key)],
                        map: Self.mapCopyRow
                    )
                    weight += copies.reduce(Int64(0)) { $0 + Self.weight($1) }
                    try db.run(
                        "UPDATE Device SET weight = ? WHERE deviceKey = ?;",
                        bind: [.int(weight), .text(key)]
                    )
                }
            }
        }
    }

    /// Очищает историю выбранных телефонов. Активное задание или удаление блокирует очистку.
    public func clearDevices(keys: Set<String>, preserveDestinationIDs: Set<String> = []) throws {
        guard !keys.isEmpty else { return }
        try queue.sync {
            try db.transaction {
                for key in keys {
                    let deviceName: String? = try db.queryOne(
                        "SELECT displayName FROM Device WHERE deviceKey = ?;",
                        bind: [.text(key)]
                    ) { try $0.requiredText(0) } ?? nil
                    guard let device = deviceName else { continue }
                    let activeJobs = try db.queryOne(
                        """
                        SELECT COUNT(*) FROM Job WHERE deviceKey = ?
                        AND state IN ('preparing','copying','frames','jpeg','finishing','paused');
                        """,
                        bind: [.text(key)]
                    ) { Int($0.int(0) ?? 0) } ?? 0
                    let activeDeletions = try db.queryOne(
                        """
                        SELECT COUNT(*) FROM DeletionAttempt d JOIN Job j ON j.jobID = d.jobID
                        WHERE j.deviceKey = ? AND d.state IN ('pending','unknown');
                        """,
                        bind: [.text(key)]
                    ) { Int($0.int(0) ?? 0) } ?? 0
                    if activeJobs > 0 || activeDeletions > 0 {
                        throw StorageError.deviceBusy(device)
                    }
                }

                for key in keys {
                    let jobIDs = try db.query(
                        "SELECT jobID FROM Job WHERE deviceKey = ?;",
                        bind: [.text(key)]
                    ) { try $0.requiredText(0) }
                    for jobID in jobIDs {
                        try db.run("DELETE FROM DeletionAttempt WHERE jobID = ?;", bind: [.text(jobID)])
                        try db.run("DELETE FROM FrameExport WHERE jobID = ?;", bind: [.text(jobID)])
                        try db.run("DELETE FROM JpegExport WHERE jobID = ?;", bind: [.text(jobID)])
                        try db.run("DELETE FROM Chunk WHERE jobID = ?;", bind: [.text(jobID)])
                        try db.run("DELETE FROM Item WHERE jobID = ?;", bind: [.text(jobID)])
                    }
                    try db.run("DELETE FROM Job WHERE deviceKey = ?;", bind: [.text(key)])
                    try db.run("DELETE FROM Copy WHERE deviceKey = ?;", bind: [.text(key)])
                    try db.run("DELETE FROM Catalog WHERE deviceKey = ?;", bind: [.text(key)])
                    try db.run("DELETE FROM Folder WHERE deviceKey = ?;", bind: [.text(key)])
                    try db.run("DELETE FROM BrowserState WHERE deviceKey = ?;", bind: [.text(key)])
                    try db.run("DELETE FROM Device WHERE deviceKey = ?;", bind: [.text(key)])
                }

                let referenced = try db.query(
                    "SELECT DISTINCT destinationID FROM Job WHERE destinationID IS NOT NULL;"
                ) { try $0.requiredText(0) }
                let keep = Set(referenced).union(preserveDestinationIDs)
                let destinations = try db.query("SELECT destinationID FROM Destination;") { try $0.requiredText(0) }
                for id in destinations where !keep.contains(id) {
                    try db.run("DELETE FROM Destination WHERE destinationID = ?;", bind: [.text(id)])
                }
            }
        }
    }

    public func hasActiveWork(deviceKey: String) throws -> Bool {
        try queue.sync {
            let activeJobs = try db.queryOne(
                """
                SELECT COUNT(*) FROM Job WHERE deviceKey = ?
                AND state IN ('preparing','copying','frames','jpeg','finishing','paused');
                """,
                bind: [.text(deviceKey)]
            ) { Int($0.int(0) ?? 0) } ?? 0
            let activeDeletions = try db.queryOne(
                """
                SELECT COUNT(*) FROM DeletionAttempt d JOIN Job j ON j.jobID = d.jobID
                WHERE j.deviceKey = ? AND d.state IN ('pending','unknown');
                """,
                bind: [.text(deviceKey)]
            ) { Int($0.int(0) ?? 0) } ?? 0
            return activeJobs > 0 || activeDeletions > 0
        }
    }
}
