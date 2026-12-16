import Foundation
import PhotoExplorerCore

extension AppModel.CopyPreview {
    static func make(_ entries: [FileEntry], scope: CopyScope, selection: SelectionModel,
                     config: JobConfiguration) -> Self {
        let plan = CopyPlanner.makePlan(entries: entries, selection: selection, configuration: config,
                                       scope: scope, showRecentlyDeleted: config.showRecentlyDeleted)
        return Self(plan: plan, newFiles: plan.items.count, bytes: plan.totalBytes)
    }

    /// Проверка назначения выполняется вне главного потока и отменяется при смене выбора.
    nonisolated static func calculate(initial: Self?, entries: [FileEntry], tree: PathComponents?,
                                      scope: CopyScope, selection: SelectionModel, config: JobConfiguration,
                                      store: TransferStore, key: String, target: DestinationLocation?) async throws -> Self {
        try Task.checkCancellation()
        let input = try tree.map { try store.catalogDescendants(deviceKey: key, path: $0) } ?? entries
        try Task.checkCancellation()
        let pending = initial ?? make(input, scope: scope, selection: selection, config: config)
        guard !pending.isEmpty, let target else { return pending }
        try Task.checkCancellation()
        let accessed = target.url.startAccessingSecurityScopedResource()
        defer { if accessed { target.url.stopAccessingSecurityScopedResource() } }
        guard (try? DestinationInspector.verify(target)) != nil else { return pending }

        let originals = try store.copies(deviceKey: key, destinationID: target.destinationID)
        let exports = config.makeJPEG ? try store.exportedJPEGs(deviceKey: key, destinationID: target.destinationID) : []
        let byPath = Dictionary(grouping: originals + exports, by: \.targetPath)
        var result = Self(plan: pending.plan)
        var newSources = Set<PathComponents>()
        for item in pending.plan.items {
            try Task.checkCancellation()
            let record = byPath[item.targetRelativePath]?.first {
                $0.sourcePath == item.sourcePath && $0.sourceVersion == item.sourceVersion
            }
            if let record, case .matches = try? DestinationInspector.existingFileStatus(
                destination: target, target: item.targetRelativePath, expected: record
            ) {
                result.skipped += 1
            } else if FileManager.default.fileExists(atPath: target.url.appendingPathComponent(item.targetRelativePath.string).path) {
                result.conflicts += 1
            } else {
                result.newFiles += 1
                if newSources.insert(item.sourcePath).inserted { result.bytes += item.size }
            }
        }
        return result
    }
}

struct DestinationStatuses: Sendable {
    var unavailable = false
    var statuses: [String: CopyVerification] = [:]
    var jpeg: [String: CopyRecord] = [:]
    var changed = Set<String>()

    static func scan(store: TransferStore, key: String, destination: DestinationLocation,
                     entries: [FileEntry]) async -> Self {
        var result = Self()
        guard !Task.isCancelled else { return result }
        let accessed = destination.url.startAccessingSecurityScopedResource()
        defer { if accessed { destination.url.stopAccessingSecurityScopedResource() } }
        guard (try? DestinationInspector.verify(destination)) != nil else {
            result.unavailable = true
            result.statuses = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, .missing) })
            return result
        }
        let copies = (try? store.copies(deviceKey: key, destinationID: destination.destinationID)) ?? []
        let exports = (try? store.exportedJPEGs(deviceKey: key, destinationID: destination.destinationID)) ?? []
        let bySource = Dictionary(grouping: copies, by: { $0.sourcePath.storageKey })
        let byInput = Dictionary(grouping: exports, by: { $0.sourcePath.storageKey })
        var statuses: [String: CopyVerification] = [:]
        func inspect(_ record: CopyRecord) -> CopyVerification {
            (try? DestinationInspector.existingFileStatus(
                destination: destination, target: record.targetPath, expected: record
            )) ?? .conflict
        }
        for entry in entries {
            if Task.isCancelled { return result }
            let records = bySource[entry.id] ?? []
            let matches = records.filter { $0.sourceVersion == entry.version }
                .sorted { $0.verifiedAt > $1.verifiedAt }
            var status: CopyVerification = records.isEmpty ? .missing : .modified
            for record in matches {
                status = inspect(record)
                if case .matches = status { break }
            }
            if case .modified = status, !matches.isEmpty { result.changed.insert(entry.id) }
            if case .missing = status {
                if let jpeg = byInput[entry.id]?.first(where: {
                    $0.sourceVersion == entry.version && inspect($0) == .matches($0)
                }) {
                    result.jpeg[entry.id] = jpeg
                    status = .jpeg
                } else if records.isEmpty && FileManager.default.fileExists(
                    atPath: destination.url.appendingPathComponent(entry.path.string).path
                ) {
                    status = .conflict
                }
            }
            statuses[entry.id] = status
        }
        result.statuses = statuses
        return result
    }
}
