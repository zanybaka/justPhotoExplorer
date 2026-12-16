import Foundation
import PhotoExplorerCore
import PhotoExplorerLink

extension AppModel {
    struct DeletionRequest: Equatable {
        let device: LinkedDevice
        let destination: DestinationLocation
        let jobID: String
        let candidates: [DeletionCandidate]
    }

    func pendingDeletionRequest() -> DeletionRequest? {
        guard let device, let destination = resultDestination, let summary = lastSummary,
              resultLocation?.deviceKey == device.deviceKey,
              summary.isComplete, summary.jobID == deletionSelection.jobID,
              deletionReport?.jobID != summary.jobID else { return nil }
        let selected = deletionSelection.candidates.filter { deletionChecked.contains($0.id) }
        guard !selected.isEmpty else { return nil }
        return DeletionRequest(device: device, destination: destination, jobID: summary.jobID, candidates: selected)
    }

    @discardableResult
    func confirmDeletion(_ request: DeletionRequest? = nil, presentAlert: Bool = true) async -> DeletionReport? {
        guard let current = pendingDeletionRequest(), request == nil || request == current,
              let store, let job = try? store.loadJob(id: current.jobID),
              job.deviceKey == current.device.deviceKey, job.destinationID == current.destination.destinationID,
              (try? DestinationInspector.verify(current.destination)) != nil else { return nil }
        let selection = DeletionSelection(jobID: job.id, candidates: current.candidates, exclusions: [])
        let consent = DeletionConsent(
            jobID: job.id,
            sessionID: UUID().uuidString,
            selected: Set(current.candidates.map { $0.item.sourcePath.storageKey }),
            destinationID: current.destination.destinationID
        )
        phoneOperations += 1
        defer { phoneOperations -= 1 }
        let gateway = ImageCaptureDeletionGateway()
        let report = await deletionCoordinator.execute(
            job: job,
            selection: selection,
            consent: consent,
            source: current.device.source,
            destination: current.destination,
            store: store,
            gateway: gateway,
            device: current.device.identity,
            progress: { _, _ in }
        )
        deletionReport = report
        deletionChecked = []
        openFolder(currentFolder, force: true)
        if presentAlert {
            alert = AlertPayload(title: "Удаление завершено", message: deletionReportMessage(report))
        }
        return report
    }

    private func deletionReportMessage(_ report: DeletionReport) -> String {
        var parts: [String] = []
        parts.append("Удалено: \(report.verifiedCount)")
        if report.failedCount > 0 { parts.append("Не удалено: \(report.failedCount)") }
        if report.unknownCount > 0 { parts.append("Не удалось проверить: \(report.unknownCount)") }
        if !report.notes.isEmpty { parts.append(contentsOf: report.notes) }
        return parts.joined(separator: "\n")
    }

    // MARK: - History

    func loadHistoryStats() {
        guard let store else {
            historyStats = nil
            return
        }
        Task { [weak self] in
            let stats = await Task.detached(priority: .utility) {
                let current = try? store.databaseStats()
                if let current, current.totalCatalog > 0,
                   current.devices.allSatisfy({ $0.estimatedBytes == 0 }) {
                    try? store.recalculateWeights()
                    return try? store.databaseStats()
                }
                return current
            }.value
            self?.historyStats = stats
        }
    }

    func recalculateHistoryWeights() {
        guard let store else { return }
        Task { [weak self] in
            await Task.detached(priority: .utility) { try? store.recalculateWeights() }.value
            self?.loadHistoryStats()
        }
    }

    @discardableResult
    func confirmClearHistory(keys selectedKeys: Set<String>? = nil, presentAlert: Bool = true) async -> AlertPayload? {
        let keys = selectedKeys ?? (historySelected.isEmpty
            ? Set(historyStats?.devices.map(\.deviceKey) ?? [])
            : historySelected)
        guard let store, !keys.isEmpty else { return nil }
        let notice: AlertPayload
        do {
            var preserve: Set<String> = []
            if let id = settings.destinationID { preserve.insert(id) }
            try store.clearDevices(keys: keys, preserveDestinationIDs: preserve)
            if let current = device, keys.contains(current.deviceKey) {
                currentEntries = []
                folders = []
                statusTask?.cancel()
                usesTreeChecks = false
                resetMetadata()
                resetFolderVisibility()
                operationSelection = SelectionModel()
                tableSelection = []
                preview = CopyPreview()
                copyStatuses = [:]
                deletionSelection = DeletionSelection(jobID: "", candidates: [], exclusions: [])
            }
            loadHistoryStats()
            historySelected = []
            rebuildPreview()
            notice = AlertPayload(
                title: "История очищена",
                message: "Файлы на телефоне и диске не изменились."
            )
        } catch {
            notice = AlertPayload(title: "Очистка не выполнена", message: "\(error)")
        }
        if presentAlert { alert = notice }
        return notice
    }

    func deleteHistorySelection() {
        showHistoryClearConfirmation = true
    }
}
