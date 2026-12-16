import Foundation
import AppKit
import PhotoExplorerCore
import PhotoExplorerLink

extension AppModel {
    // MARK: - Public actions

    func startCopy(launch: JobLaunch = .button) {
        guard launch == .button else { return }
        if isPreparingCopy || activeJob != nil || jobProgress?.state.isActive == true || pausedJob != nil {
            alert = AlertPayload(
                title: "Уже идёт задание",
                message: "Завершите, приостановите или отмените текущее задание."
            )
            return
        }
        guard let device, let store else {
            alert = AlertPayload(title: "Нет подключения", message: "Подключите iPhone и повторите.")
            return
        }
        guard !isPlanning, !checkingCopyScope else { return }
        guard !preview.plan.items.isEmpty else {
            alert = AlertPayload(
                title: "Ничего не выбрано",
                message: "Отметьте файлы или выберите папку с подходящими файлами."
            )
            return
        }
        if destination == nil {
            chooseDestination { [weak self] selected in
                guard let self, selected != nil else { return }
                let task = self.previewTask
                Task {
                    await task?.value
                    guard task == self.previewTask else { return }
                    self.startCopy(launch: .button)
                }
            }
            return
        }
        guard let destination else { return }
        try? DestinationInspector.verify(destination)
        let configuration = previewConfiguration
        let job = JobRecord(
            deviceKey: device.deviceKey,
            destinationID: destination.destinationID,
            launch: .button,
            configuration: configuration,
            selectedPaths: [copyFolder],
            excludedPaths: [],
            explicitlySelectedTrash: [],
            state: .copying,
            totalBytes: preview.plan.totalBytes,
            totalFiles: preview.plan.items.count
        )
        do {
            try store.saveJob(job)
        } catch {
            alert = AlertPayload(title: "Не удалось сохранить задание", message: "\(error)")
            return
        }
        pausedJob = nil
        let plan = preview.plan
        setLiveMode(settings.includeLiveVideo ? .paired : .photo)
        showResults = false
        Task { [weak self] in
            guard let self else { return }
            _ = await self.performJob(job: job, plan: plan, destination: destination, showResultsAfter: true)
        }
    }

    func pauseCopy() {
        if jobProgress?.state == .frames {
            frameStopFlag.requestStop()
            return
        }
        Task { await copyCoordinator?.pause() }
        if var progress = jobProgress {
            progress.message = "Пауза будет применена после текущего блока."
            jobProgress = progress
        }
    }

    func cancelCopy() {
        if jobProgress?.state == .frames {
            cancelFrameExport = true
            frameStopFlag.requestStop()
            return
        }
        Task { await copyCoordinator?.cancel() }
    }

    func resumePausedJob() {
        guard let store, let device, let job = pausedJob, job.deviceKey == device.deviceKey, activeJob == nil else { return }
        guard let destination else {
            alert = AlertPayload(
                title: "Диск не выбран",
                message: "Подключите диск и снова укажите папку назначения."
            )
            chooseDestination()
            return
        }
        do {
            try DestinationInspector.verify(destination)
        } catch {
            alert = AlertPayload(title: "Диск недоступен", message: "\(error)")
            return
        }
        guard job.destinationID == destination.destinationID else {
            alert = AlertPayload(
                title: "Другая папка назначения",
                message: "Продолжить можно только в прежнюю папку. Выберите её снова."
            )
            chooseDestination()
            return
        }
        let items = (try? store.items(jobID: job.id)) ?? []
        guard !items.isEmpty else {
            alert = AlertPayload(title: "Задание пусто", message: "Список файлов не найден.")
            return
        }
        let planItems = items.compactMap { item -> PlannedCopy? in
            guard item.state != .done, item.state != .copiedBefore else { return nil }
            return PlannedCopy(
                sourcePath: item.sourcePath,
                sourceVersion: item.sourceVersion,
                targetRelativePath: item.targetRelativePath,
                outputKind: item.outputIsJPEG ? .jpeg : .original,
                category: FileTypeClassifier.category(for: item.sourceVersion.type),
                size: item.expectedSize,
                livePhotoGroupID: item.livePhotoGroupID,
                exportFrames: item.isFrameSource
            )
        }
        let pairs = Self.resumedFramePairs(job: job, items: items)
        var resumed = job
        resumed.state = .copying
        resumed.pauseReason = nil
        resumed.attempt += 1
        try? store.saveJob(resumed)
        pausedJob = nil
        Task { [weak self] in
            guard let self else { return }
            _ = await self.performJob(
                job: resumed,
                plan: CopyPlan(items: planItems, framePairs: pairs),
                destination: destination,
                showResultsAfter: true
            )
        }
    }

    static func resumedFramePairs(job: JobRecord, items: [JobItem]) -> [FramePair] {
        guard job.configuration.liveMode == .frames else { return [] }
        let groups = Dictionary(grouping: items.filter { $0.jobID == job.id }, by: \.livePhotoGroupID)
        return items.compactMap { video in
            guard video.jobID == job.id, video.isFrameSource, let group = video.livePhotoGroupID,
                  FileTypeClassifier.category(for: video.sourceVersion.type) == .video,
                  let photo = groups[group]?.first(where: {
                      $0.sourcePath.parent == video.sourcePath.parent &&
                      FileTypeClassifier.category(for: $0.sourceVersion.type) == .photo
                  }) else { return nil }
            let folder = CopyPlanner.replacingExtension(in: video.targetRelativePath, with: "кадры")
            return FramePair(photoPath: photo.sourcePath, movPath: video.sourcePath,
                             movVersion: video.sourceVersion, targetFolderRelativePath: folder)
        }
    }

    func cancelPausedJob() {
        guard let store, let job = pausedJob else { return }
        // Имя .part не доказывает принадлежность файла. Не удаляем по этому пути чужие данные.
        do {
            try store.updateJobState(job.id, state: .cancelled, reason: .cancelled)
        } catch {
            alert = AlertPayload(title: "Не удалось отменить задание", message: "Проверьте доступ к истории на Mac.")
            return
        }
        pausedJob = nil
        jobProgress = JobProgress(state: .cancelled, message: "Задание отменено.")
        refreshCopyStatuses()
    }

    func loadPausedJob() {
        guard let store, let device else {
            pausedJob = nil
            return
        }
        var active = (try? store.activeJob(deviceKey: device.deviceKey)) ?? nil
        if let job = active, job.state != .paused && job.state != .completed && job.state != .cancelled {
            try? store.updateJobState(job.id, state: .paused, reason: .appTerminated)
            active = try? store.loadJob(id: job.id)
        }
        pausedJob = active
        if let pausedJob, pausedJob.state == .paused {
            let unfinished = try? store.items(jobID: pausedJob.id).first { !$0.state.isFinished }
            jobProgress = JobProgress(
                state: .paused,
                currentFileName: unfinished?.sourcePath.name,
                transferredBytes: pausedJob.completedBytes,
                totalBytes: pausedJob.totalBytes,
                completedFiles: pausedJob.completedFiles,
                totalFiles: pausedJob.totalFiles,
                pauseReason: pausedJob.pauseReason
            )
        }
    }

    // MARK: - Job execution

    @discardableResult
    func performJob(
        job: JobRecord,
        plan: CopyPlan,
        destination: DestinationLocation,
        showResultsAfter: Bool
    ) async -> JobSummary {
        guard let store else {
            return JobSummary(jobID: job.id, errors: 1, notes: ["Нет локальной базы."])
        }
        isPreparingCopy = true
        activeJob = job
        jobProgress = JobProgress(
            state: .copying,
            totalBytes: plan.totalBytes,
            totalFiles: plan.items.count
        )
        refreshMetadata(force: false)
        let accessed = destination.url.startAccessingSecurityScopedResource()
        let coordinator = CopyCoordinator(
            writerConfiguration: WriterConfiguration(),
            jpegExporter: ImageIOJPEGExporter()
        )
        copyCoordinator = coordinator
        var summary = await coordinator.run(
            job: job,
            plan: plan,
            source: device?.source ?? EmptyDeviceSource(),
            destination: destination,
            store: store
        ) { [weak self] progress in
            Task { @MainActor in
                guard self?.activeJob?.id == job.id, self?.copyCoordinator != nil else { return }
                self?.jobProgress = progress
            }
        }
        copyCoordinator = nil
        isPreparingCopy = false
        defer {
            activeJob = nil
            if accessed { destination.url.stopAccessingSecurityScopedResource() }
        }

        if !plan.framePairs.isEmpty, summary.isComplete {
            cancelFrameExport = false
            try? store.updateJobState(job.id, state: .frames)
            frameStopFlag.reset()
            let exporter = FrameExporter(store: store, destination: destination)
            let frameProgress = JobProgress(
                state: .frames,
                transferredBytes: summary.bytesCopied,
                totalBytes: plan.totalBytes,
                completedFiles: summary.newFiles,
                totalFiles: plan.items.count
            )
            jobProgress = frameProgress
            var frameCount = 0
            for pair in plan.framePairs {
                do {
                    let result = try await exporter.export(
                        jobID: job.id,
                        pair: pair,
                        isCancelled: { [frameStopFlag] in frameStopFlag.isStopped }
                    )
                    frameCount += result.exported
                } catch FrameExportError.cancelled {
                    summary.notes.append(cancelFrameExport ? "Обработка кадров отменена." : "Обработка кадров приостановлена.")
                    summary.isComplete = false
                    try? store.updateJobState(job.id, state: cancelFrameExport ? .cancelled : .paused,
                                              reason: cancelFrameExport ? .cancelled : .user)
                    break
                } catch {
                    summary.notes.append("Кадры \(pair.movPath.name): \(error)")
                    summary.errors += 1
                    try? store.updateJobState(job.id, state: .failed)
                    summary.isComplete = false
                    break
                }
            }
            summary.frameCount = frameCount
            if summary.isComplete { try? store.updateJobState(job.id, state: .completed) }
        }

        resultLocation = (job.id, job.deviceKey, destination)
        deletionChecked = []
        showDeletionConfirmation = false
        lastSummary = summary
        if let finalState = try? store.loadJob(id: job.id)?.state {
            if finalState == .paused {
                pausedJob = try? store.loadJob(id: job.id)
                jobProgress = JobProgress(
                    state: .paused,
                    transferredBytes: summary.bytesCopied,
                    totalBytes: summary.bytesCopied,
                    completedFiles: summary.newFiles + summary.previousCopies,
                    totalFiles: plan.items.count,
                    pauseReason: pausedJob?.pauseReason
                )
            } else if finalState == .cancelled {
                pausedJob = nil
                jobProgress = JobProgress(state: .cancelled, message: "Задание отменено.")
            } else {
                pausedJob = nil
                jobProgress = JobProgress(
                    state: .completed,
                    transferredBytes: summary.bytesCopied,
                    totalBytes: max(summary.bytesCopied, plan.totalBytes),
                    completedFiles: summary.newFiles + summary.previousCopies,
                    totalFiles: plan.items.count
                )
            }
        }
        if let reason = pausedJob?.pauseReason,
           reason == .disconnected || reason == .deviceLocked || reason == .trustLost {
            refreshConnection()
        }
        refreshCopyStatuses()
        rebuildPreview()
        if summary.isComplete, (try? DestinationInspector.verify(destination)) != nil {
            let entries = (try? store.catalogDescendants(
                deviceKey: job.deviceKey,
                path: PathComponents.root
            )) ?? []
            let items = (try? store.items(jobID: job.id)) ?? []
            deletionSelection = DeletionPlanner.makeSelection(
                job: job,
                items: items,
                entries: entries,
                summary: summary,
                destinationReachable: true
            )
            deletionChecked = []
        } else {
            deletionSelection = DeletionSelection(jobID: job.id, candidates: [], exclusions: [])
        }
        if showResultsAfter, jobProgress?.state == .completed || summary.errors > 0 || summary.conflicts > 0 {
            showResults = true
        }
        return summary
    }

    // MARK: - Finder promises

    func finderProviderForRow(_ entry: FileEntry) -> NSFilePromiseProvider? {
        guard jobProgress?.state.isActive != true, pausedJob == nil else { return nil }
        let promisedName: String
        var outputIsJPEG = false
        if settings.makeJPEG, FileTypeClassifier.isHEIC(entry.type) {
            promisedName = (entry.name as NSString).deletingPathExtension + ".jpg"
            outputIsJPEG = true
        } else {
            promisedName = entry.name
        }
        var pairedVideo: PathComponents?
        var pairedName: String?
        if filter == .photos, includesLiveVideo,
           entry.category == .photo, operationSelection.isChecked(entry),
           let group = entry.relations.livePhotoGroupID,
           let video = currentEntries.first(where: {
               $0.category == .video && $0.relations.role == .video
                   && $0.relations.livePhotoGroupID == group
                   && $0.path.parent == entry.path.parent
                   && operationSelection.isChecked($0)
           }) {
            pairedVideo = video.path
            pairedName = video.name
        }
        let payload = FinderDragPayload(
            kind: .file,
            sourcePath: entry.path,
            promisedName: promisedName,
            outputIsJPEG: outputIsJPEG,
            pairedVideo: pairedVideo,
            pairedVideoName: pairedName
        )
        return finderPromises.provider(for: payload)
    }

    func finderProviderForFolder(_ path: PathComponents) -> NSFilePromiseProvider? {
        guard !path.isRoot else { return nil }
        guard jobProgress?.state.isActive != true, pausedJob == nil else { return nil }
        let payload = FinderDragPayload(kind: .folder, sourcePath: path, promisedName: path.name)
        return finderPromises.provider(for: payload)
    }

    func writeFinderPromise(_ payload: FinderDragPayload, to url: URL) async throws {
        guard let store, let device else { throw FinderPromiseError.notReady }
        phoneOperations += 1
        defer { phoneOperations -= 1 }
        await finderQueue.acquire()
        do {
            try await writeFinderPromiseLocked(payload, to: url, store: store, device: device)
            await finderQueue.release()
        } catch {
            await finderQueue.release()
            throw error
        }
    }

    private func writeFinderPromiseLocked(
        _ payload: FinderDragPayload,
        to url: URL,
        store: TransferStore,
        device: LinkedDevice
    ) async throws {
        let parent = url.deletingLastPathComponent()
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: parent.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw FinderPromiseError.notReady
        }
        let destination = try DestinationInspector.inspect(
            url: parent,
            destinationID: "finder-" + parent.path
        )
        let configuration = previewConfiguration
        let plan: CopyPlan
        let job: JobRecord

        switch payload.kind {
        case .file:
            let providedName = url.lastPathComponent
            guard providedName == payload.promisedName else {
                throw FinderPromiseError.nameConflict(providedName)
            }
            guard let entry = currentEntries.first(where: { $0.path == payload.sourcePath })
                    ?? (try? store.catalogEntries(
                        deviceKey: device.deviceKey,
                        parent: payload.sourcePath.parent ?? PathComponents.root
                    ).first(where: { $0.path == payload.sourcePath })) else {
                throw FinderPromiseError.notReady
            }
            var items: [PlannedCopy] = []
            items.append(PlannedCopy(
                sourcePath: entry.path,
                sourceVersion: entry.version,
                targetRelativePath: PathComponents(unchecked: [providedName]),
                outputKind: payload.outputIsJPEG ? .jpeg : .original,
                category: entry.category,
                size: entry.size ?? 0,
                livePhotoGroupID: entry.relations.livePhotoGroupID,
                exportFrames: false
            ))
            if let paired = payload.pairedVideo,
               let pairedName = payload.pairedVideoName,
               let video = currentEntries.first(where: { $0.path == paired }) {
                items.append(PlannedCopy(
                    sourcePath: video.path,
                    sourceVersion: video.version,
                    targetRelativePath: PathComponents(unchecked: [pairedName]),
                    outputKind: .original,
                    category: .video,
                    size: video.size ?? 0,
                    livePhotoGroupID: video.relations.livePhotoGroupID,
                    exportFrames: false
                ))
            }
            plan = CopyPlan(items: items, scopeDescription: "Finder")
            job = JobRecord(
                deviceKey: device.deviceKey,
                destinationID: destination.destinationID,
                launch: .finder,
                configuration: configuration,
                selectedPaths: [entry.path],
                state: .copying,
                totalBytes: plan.totalBytes,
                totalFiles: plan.items.count
            )
        case .folder:
            let providedName = url.lastPathComponent
            guard providedName == payload.promisedName else {
                throw FinderPromiseError.nameConflict(providedName)
            }
            let entries = (try? store.catalogDescendants(
                deviceKey: device.deviceKey,
                path: payload.sourcePath
            )) ?? []
            plan = CopyPlanner.makePlan(
                entries: entries,
                selection: operationSelection,
                configuration: configuration,
                scope: .folder(payload.sourcePath),
                showRecentlyDeleted: settings.showRecentlyDeleted,
                baseFolder: currentFolder
            )
            guard !plan.items.isEmpty else { throw FinderPromiseError.emptySelection }
            job = JobRecord(
                deviceKey: device.deviceKey,
                destinationID: destination.destinationID,
                launch: .finder,
                configuration: configuration,
                selectedPaths: [payload.sourcePath],
                state: .copying,
                totalBytes: plan.totalBytes,
                totalFiles: plan.items.count
            )
        }

        try store.saveJob(job)
        let summary = await performJob(job: job, plan: plan, destination: destination, showResultsAfter: true)
        guard summary.isComplete else {
            throw FinderPromiseError.copyIncomplete(
                summary.notes.first ?? "есть незавершённые файлы"
            )
        }
    }
}

private struct EmptyDeviceSource: DeviceSource {
    func list(_ path: PathComponents) async throws -> [RemoteFile] { [] }
    func stat(_ path: PathComponents) async throws -> RemoteFile { throw DeviceSourceError.disconnected }
    func open(_ path: PathComponents) async throws -> RemoteFileHandle { throw DeviceSourceError.disconnected }
    func hashRange(_ path: PathComponents, offset: Int64, length: Int64) async throws -> Data {
        throw DeviceSourceError.unsupported
    }
    func statMetadata(_ kind: MetadataKind) async throws -> RemoteFile? { nil }
    func openMetadata(_ kind: MetadataKind) async throws -> RemoteFileHandle {
        throw DeviceSourceError.disconnected
    }
}
