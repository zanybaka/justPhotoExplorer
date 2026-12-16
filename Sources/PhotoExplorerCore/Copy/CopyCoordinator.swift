import Foundation

public protocol JPEGExporting: Sendable {
    func export(
        item: inout JobItem,
        source: DeviceSource,
        destination: DestinationLocation,
        store: TransferStore,
        progress: @escaping @Sendable (Int64) -> Void,
        isCancelled: @escaping @Sendable () -> Bool
    ) async throws -> CopyOutcome
}

final class ProgressCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var current: Int64 = 0

    func update(_ value: Int64) {
        lock.lock()
        current = max(current, value)
        lock.unlock()
    }

    var value: Int64 {
        lock.lock()
        defer { lock.unlock() }
        return current
    }
}

final class StopFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var stopped = false

    func requestStop() {
        lock.lock()
        stopped = true
        lock.unlock()
    }

    func reset() {
        lock.lock()
        stopped = false
        lock.unlock()
    }

    var isStopped: Bool {
        lock.lock()
        defer { lock.unlock() }
        return stopped
    }
}

public actor CopyCoordinator {
    private var pauseRequested = false
    private var cancelRequested = false
    private var activeJobID: String?
    private let writerConfiguration: WriterConfiguration
    private let jpegExporter: JPEGExporting?
    nonisolated private let stopFlag = StopFlag()

    public init(
        writerConfiguration: WriterConfiguration = WriterConfiguration(),
        jpegExporter: JPEGExporting? = nil
    ) {
        self.writerConfiguration = writerConfiguration
        self.jpegExporter = jpegExporter
    }

    public var isRunning: Bool { activeJobID != nil }

    public func pause() {
        pauseRequested = true
        stopFlag.requestStop()
    }

    public func cancel() {
        cancelRequested = true
        stopFlag.requestStop()
    }

    private func restoreParts(
        in items: inout [JobItem], job: JobRecord, destination: DestinationLocation, store: TransferStore
    ) throws {
        guard let saved = try store.loadJob(id: job.id) else { return }
        guard saved.deviceKey == job.deviceKey, saved.destinationID == job.destinationID,
              saved.destinationID == destination.destinationID, saved.state != .cancelled else {
            throw DestinationWriterError.unsafe("проверьте задание, телефон и папку назначения")
        }
        let previous = try store.items(jobID: job.id)
        let parts = Dictionary(uniqueKeysWithValues: previous.compactMap { item -> (Data, JobItem)? in
            guard item.confirmedLength > 0, item.partName != nil,
                  item.state != .done, item.state != .copiedBefore, item.state != .cancelled else { return nil }
            return (Data(item.sourcePath.storageKey.utf8), item)
        })
        guard !parts.isEmpty else { return }
        try DestinationInspector.verify(destination)
        for index in items.indices {
            let item = items[index]
            guard let prior = parts[Data(item.sourcePath.storageKey.utf8)],
                  prior.jobID == item.jobID, prior.sourceVersion == item.sourceVersion,
                  prior.targetRelativePath.storageKey.utf8.elementsEqual(item.targetRelativePath.storageKey.utf8),
                  !item.outputIsJPEG, !prior.outputIsJPEG, prior.expectedSize == item.expectedSize,
                  prior.confirmedLength <= item.expectedSize,
                  let name = prior.partName, name.hasPrefix(".\(item.targetRelativePath.name)."),
                  name.hasSuffix(".part"), (try? PathComponents.validate(component: name)) != nil,
                  let parent = item.targetRelativePath.parent else { continue }
            let url = destination.url.appendingPathComponent(parent.string).appendingPathComponent(name)
            // Не передаём на обрезку укороченный файл или ссылку. Хеши участков сверит DestinationWriter.
            guard let attributes = try? FileManager.default.attributesOfItem(atPath: url.path),
                  attributes[.type] as? FileAttributeType == .typeRegular,
                  (attributes[.referenceCount] as? NSNumber)?.intValue == 1,
                  let size = (attributes[.size] as? NSNumber)?.int64Value,
                  size >= prior.confirmedLength else { continue }
            items[index].partName = name
            items[index].confirmedLength = prior.confirmedLength
        }
    }

    public func run(
        job: JobRecord,
        plan: CopyPlan,
        source: DeviceSource,
        destination: DestinationLocation,
        store: TransferStore,
        progress: @escaping @Sendable (JobProgress) -> Void
    ) async -> JobSummary {
        activeJobID = job.id
        pauseRequested = false
        cancelRequested = false
        stopFlag.reset()
        defer { activeJobID = nil }

        var items: [JobItem] = plan.items.map { planned in
            JobItem(
                jobID: job.id,
                sourcePath: planned.sourcePath,
                sourceVersion: planned.sourceVersion,
                targetRelativePath: planned.targetRelativePath,
                state: .planned,
                expectedSize: planned.size,
                outputIsJPEG: planned.outputKind == .jpeg,
                livePhotoGroupID: planned.livePhotoGroupID,
                isFrameSource: planned.exportFrames
            )
        }
        do {
            try restoreParts(in: &items, job: job, destination: destination, store: store)
            try store.saveJob(job)
            try store.upsertItems(items)
            try store.updateJobState(job.id, state: .copying)
        } catch {
            return JobSummary(
                jobID: job.id,
                errors: 1,
                destinationPath: destination.url.path,
                destinationReachable: (try? DestinationInspector.verify(destination)) != nil,
                isComplete: false,
                notes: ["Не удалось сохранить задание: \(error)"]
            )
        }

        if let available = destination.availableBytes,
           plan.totalBytes > 0,
           available < plan.totalBytes {
            try? store.updateJobState(job.id, state: .paused, reason: .diskFull)
            let reason = PauseReason.diskFull
            progress(JobProgress(
                state: .paused,
                totalBytes: plan.totalBytes,
                totalFiles: plan.items.count,
                pauseReason: reason,
                message: reason.message
            ))
            return JobSummary(
                jobID: job.id,
                destinationPath: destination.url.path,
                destinationReachable: true,
                isComplete: false,
                notes: [reason.message]
            )
        }

        let writer = DestinationWriter(
            destination: destination,
            store: store,
            configuration: writerConfiguration
        )
        var summary = JobSummary(
            jobID: job.id,
            destinationPath: destination.url.path,
            destinationReachable: true
        )
        var transferredBytes: Int64 = 0
        var pauseReason: PauseReason?
        let transferCounter = ProgressCounter()
        var completedFiles = 0
        var totalBytes = plan.totalBytes
        let started = Date()
        var lastReport = Date.distantPast
        var currentName: String?

        func report(_ state: JobState, force: Bool = false) {
            let now = Date()
            guard force || now.timeIntervalSince(lastReport) >= 0.1 else { return }
            lastReport = now
            let elapsed = max(0.001, now.timeIntervalSince(started))
            progress(JobProgress(
                state: state,
                currentFileName: currentName,
                activeTransfers: state == .copying ? 1 : 0,
                bytesPerSecond: Double(transferredBytes) / elapsed,
                transferredBytes: transferredBytes,
                totalBytes: totalBytes,
                completedFiles: completedFiles,
                totalFiles: items.count,
                message: state == .paused ? PauseReason.user.message : nil
            ))
        }

        report(.copying, force: true)

        for index in items.indices {
            if cancelRequested {
                try? store.updateJobState(job.id, state: .cancelled, reason: .cancelled)
                summary.isComplete = false
                summary.notes.append(PauseReason.cancelled.message)
                report(.cancelled, force: true)
                return summary
            }
            if pauseRequested {
                try? store.updateJobState(job.id, state: .paused, reason: .user)
                summary.isComplete = false
                summary.notes.append(PauseReason.user.message)
                report(.paused, force: true)
                return summary
            }
            var item = items[index]
            if item.state == .done || item.state == .copiedBefore {
                completedFiles += 1
                continue
            }
            currentName = item.sourcePath.name
            report(.copying, force: true)

            let outcome: CopyOutcome
            transferCounter.update(transferredBytes)
            do {
                if item.outputIsJPEG, let exporter = jpegExporter {
                    outcome = try await exporter.export(
                        item: &item,
                        source: source,
                        destination: destination,
                        store: store,
                        progress: { value in transferCounter.update(value) },
                        isCancelled: { [stopFlag] in stopFlag.isStopped }
                    )
                } else if item.outputIsJPEG {
                    outcome = .failed("Преобразование JPEG недоступно.")
                } else {
                    outcome = try await writer.copy(
                        item: &item,
                        from: source,
                        progress: { value in transferCounter.update(value) },
                        isCancelled: { [stopFlag] in stopFlag.isStopped }
                    )
                }
            } catch let deviceError as DeviceSourceError where deviceError.pauseReason != .unknown {
                item.state = .planned
                items[index] = item
                try? store.updateItem(item)
                pauseReason = deviceError.pauseReason
                summary.notes.append(deviceError.description)
                break
            } catch let destinationError as DestinationError {
                pauseReason = destinationError.pauseReason
                summary.notes.append(destinationError.description)
                break
            } catch {
                outcome = .failed(String(describing: error))
            }

            transferredBytes = max(transferredBytes, transferCounter.value)
            switch outcome {
            case .done(let sha, let bytes):
                item.state = .done
                item.expectedSHA256 = sha
                item.confirmedLength = bytes
                summary.newFiles += 1
                if item.outputIsJPEG { summary.jpegCount += 1 }
                summary.bytesCopied += bytes
                transferredBytes += item.expectedSize
                completedFiles += 1
            case .copiedBefore:
                item.state = .copiedBefore
                summary.previousCopies += 1
                summary.bytesCopied += item.expectedSize
                transferredBytes += item.expectedSize
                completedFiles += 1
            case .conflict(let reason):
                item.state = .conflict
                item.failureReason = reason
                summary.conflicts += 1
            case .skipped(let reason):
                item.state = .skipped
                item.failureReason = reason
                summary.skipped += 1
            case .failed(let reason):
                item.state = .failed
                item.failureReason = reason
                summary.errors += 1
                summary.notes.append("\(item.sourcePath.name): \(reason)")
            case .cancelled:
                item.state = .planned
                items[index] = item
                try? store.updateItem(item)
                if cancelRequested {
                    try? store.updateJobState(job.id, state: .cancelled, reason: .cancelled)
                    summary.isComplete = false
                    report(.cancelled, force: true)
                } else {
                    try? store.updateJobState(job.id, state: .paused, reason: .user)
                    summary.isComplete = false
                    report(.paused, force: true)
                }
                return summary
            }
            items[index] = item
            try? store.updateItem(item)
            try? store.updateJobProgress(
                job.id,
                totalBytes: totalBytes,
                completedBytes: transferredBytes,
                completedFiles: completedFiles,
                totalFiles: items.count
            )
            report(.copying)
        }

        if let pauseReason {
            try? store.updateJobState(job.id, state: .paused, reason: pauseReason)
            try? store.updateJobProgress(
                job.id,
                totalBytes: totalBytes,
                completedBytes: transferredBytes,
                completedFiles: completedFiles,
                totalFiles: items.count
            )
            summary.isComplete = false
            progress(JobProgress(
                state: .paused,
                currentFileName: currentName,
                transferredBytes: transferredBytes,
                totalBytes: totalBytes,
                completedFiles: completedFiles,
                totalFiles: items.count,
                pauseReason: pauseReason,
                message: pauseReason.message
            ))
            return summary
        }

        try? store.updateJobState(job.id, state: .completed)
        try? store.updateJobProgress(
            job.id,
            totalBytes: totalBytes,
            completedBytes: transferredBytes,
            completedFiles: completedFiles,
            totalFiles: items.count
        )
        summary.isComplete = summary.errors == 0 && summary.conflicts == 0 && summary.skipped == 0
        summary.frameCount = plan.framePairs.count
        summary.destinationReachable = (try? DestinationInspector.verify(destination)) != nil
        report(.completed, force: true)
        return summary
    }

}
