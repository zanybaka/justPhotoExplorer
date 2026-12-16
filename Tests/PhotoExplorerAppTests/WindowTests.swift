#if DEBUG
import XCTest
import SwiftUI
import AppKit
import PhotoExplorerLink
@testable import PhotoExplorerCore
@testable import PhotoExplorerApp

@MainActor
final class WindowTests: XCTestCase {
    private func fixture(connected: Bool = true) throws -> AppModel {
        let folders = try (100...107).map { try PathComponents(["\($0)APPLE"]) }
        let folder = folders[4]
        let folderURL = FileManager.default.temporaryDirectory.appendingPathComponent("Фото 2026")
        let scratch = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: scratch) }
        let store = try TransferStore(url: scratch.appendingPathComponent("test.sqlite"),
                                      keyProvider: StaticDeviceKeyProvider(key: Data(repeating: 1, count: 32)))
        let destination = DestinationLocation(destinationID: "test", url: folderURL, volumeUUID: nil,
            folderID: nil, supportsExclusiveRename: true, isCaseSensitive: false,
            isSolidState: true, isReadOnly: false, availableBytes: 2_000_000_000)
        let device = LinkedDevice(identity: DeviceIdentity(stableID: "test", displayName: "iPhone 16 Pro"),
                                  sessionID: 1, deviceKey: "test", source: InMemoryDeviceSource())
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        let model = AppModel(testDevice: connected ? device : nil, folder: connected ? folder : .root,
                             target: connected ? destination : nil, defaults: defaults, store: store)
        guard connected else { return model }
        model.folders = folders
        model.expandedFolders = [PathComponents.root.storageKey]
        let extensions = ["HEIC","JPG","PNG","JPG","HEIC","DNG","HEIC","HEIC","HEIC","MOV","MOV","MOV","AAE","AAE"]
        let sizes = [38,24,41,12,36,223,45,28,39,48,12600,6400,1,1]
        let date = try XCTUnwrap(ISO8601DateFormatter().date(from: "2026-12-12T10:00:00Z"))
        for (index, ext) in extensions.enumerated() {
            let pair = index == 1 || index == 9
            let burst = (6...8).contains(index)
            let path = try folder.appending("IMG_\(pair ? 8235 : 8236-index).\(ext)")
            let relations = MediaRelations(livePhotoGroupID: pair ? "live" : nil,
                role: pair ? (index == 9 ? .video : .photo) : nil, burstGroupID: burst ? "burst" : nil)
            let entry = FileEntry(path: path, size: Int64(sizes[index])*100_000,
                modified: date.addingTimeInterval(-86400 * Double(pair ? 1 : index)),
                quality: index == 3 ? .reduced : .original,
                screenshot: [0,2].contains(index) ? .yes : .no, trash: .normal, relations: relations)
            model.currentEntries.append(entry)
            if index == 5 { model.operationSelection.setChecked(entry, false) }
            if burst {
                model.copyStatuses[entry.id] = .matches(CopyRecord(deviceKey: "test", sourcePath: path,
                    sourceVersion: entry.version, destinationID: "test", targetPath: path,
                    sha256: String(repeating: "0", count: 64), size: entry.size!, verifiedAt: date.addingTimeInterval(-86400)))
            }
        }
        try store.upsertDevice(deviceKey: "test", displayName: "iPhone 16 Pro", model: nil)
        model.folderVolumes[.root] = FolderVolume(confirmed: true)
        for path in folders {
            let entries = path == folder ? model.currentEntries : [
                FileEntry(path: try path.appending("IMG_1000.JPG"), size: 100, modified: date)
            ]
            if path != folders.last {
                model.folderVolumes[path] = FolderVolume(entries: entries, confirmed: true)
            }
            _ = try store.applyCatalogSnapshot(deviceKey: "test", parent: path, entries: entries, generation: 1)
        }
        preparePreview(model)
        return model
    }

    private func preparePreview(_ model: AppModel) {
        // Для снимка используем заданный набор копий без обращения к тестовому пути.
        model.previewTask?.cancel()
        model.isPlanning = false
        let plan = CopyPlanner.makePlan(entries: model.currentEntries, selection: model.operationSelection,
            configuration: model.previewConfiguration, scope: .folder(model.copyFolder),
            showRecentlyDeleted: false, baseFolder: model.copyFolder)
        let pending = plan.items.filter { model.copyStatuses[$0.sourcePath.storageKey] == nil }
        model.preview = AppModel.CopyPreview(plan: plan, newFiles: pending.count,
            skipped: plan.items.count - pending.count, bytes: pending.reduce(0) { $0 + $1.size })
    }

    func testCopyLabelStaysConstantWhileSummaryChanges() throws {
        let model = try fixture()
        XCTAssertEqual(model.copyButtonTitle, "Скопировать")
        XCTAssertTrue(model.copySummary.contains("шт."))
        XCTAssertTrue(model.copyDetails.contains("Уже в папке"))
        model.isPlanning = true
        XCTAssertEqual(model.copyButtonTitle, "Скопировать")
        XCTAssertEqual(model.copySummary, "Считаем отмеченные…")
        model.isPlanning = false
        model.isPreparingCopy = true
        XCTAssertEqual(model.copyButtonTitle, "Скопировать")
        XCTAssertEqual(model.copyDetails, "Проверяем копии…")
        model.isPreparingCopy = false
        model.uncheckAll()
        XCTAssertEqual(model.copyButtonTitle, "Скопировать")
        XCTAssertEqual(model.copySummary, "Нет отмеченных файлов")
        XCTAssertFalse(model.copyButtonEnabled)
    }

    func testVisibleSelection() async throws {
        let model = try fixture()
        model.setFilter(.photos)
        preparePreview(model)
        XCTAssertEqual(model.visibleEntries.count, 9)
        XCTAssertEqual(model.preview.newFiles, 5)
        model.settings.includeLiveVideo = true
        model.setLiveMode(.photo)
        XCTAssertEqual(model.visibleEntries.count, 9)
        XCTAssertFalse(model.previewConfiguration.includeLiveVideo)
        model.setLiveMode(.paired)
        XCTAssertEqual(model.visibleEntries.count, 10)
        model.updateTableSelection([model.currentEntries[0].id])
        model.uncheckAll()
        XCTAssertTrue(model.visibleEntries.allSatisfy { !model.isChecked($0) })
        XCTAssertTrue(model.isChecked(model.currentEntries[10]))
        XCTAssertTrue(model.tableSelection.isEmpty)
        XCTAssertFalse(model.operationSelection.hasExplicitSelection)
        model.toggleHeaderCheckbox()
        XCTAssertTrue(model.visibleEntries.allSatisfy(model.isChecked))
        model.setFilter(.screenshots)
        XCTAssertEqual(model.visibleEntries.count, 2)
    }

    private func seedResult(_ model: AppModel) throws {
        var folder = try XCTUnwrap(model.destination)
        folder.destinationID = "finder-test"
        let job = JobRecord(deviceKey: "test", destinationID: folder.destinationID, launch: .finder,
            configuration: model.previewConfiguration, selectedPaths: [], state: .completed)
        let items = model.currentEntries.prefix(5).map { entry in
            JobItem(jobID: job.id, sourcePath: entry.path, sourceVersion: entry.version,
                targetRelativePath: entry.path, state: .done, expectedSize: entry.size ?? 0,
                expectedSHA256: String(repeating: "1", count: 64))
        }
        let summary = JobSummary(jobID: job.id, newFiles: items.count, previousCopies: 3,
            bytesCopied: 15_100_000, destinationPath: folder.url.path, destinationReachable: true, isComplete: true)
        model.resultLocation = (job.id, job.deviceKey, folder)
        model.lastSummary = summary
        model.deletionSelection = DeletionPlanner.makeSelection(job: job, items: items,
            entries: model.currentEntries, summary: summary, destinationReachable: true)
    }

    private func seedMediaResult(_ model: AppModel, name: String) throws {
        let store = try XCTUnwrap(model.store)
        let target = try XCTUnwrap(model.destination)
        let frames = name == "frames-result"
        let jpeg = name == "jpeg"
        let indices = frames ? [1, 9] : jpeg ? [0, 2] : [6, 7, 8]
        var config = model.previewConfiguration
        config.makeJPEG = jpeg
        config.keepHEIC = false
        config.groupBursts = name == "series"
        config.liveMode = frames ? .frames : .photo
        let job = JobRecord(deviceKey: "test", destinationID: target.destinationID, launch: .button,
            configuration: config, selectedPaths: [], state: .completed)
        try store.saveDestination(DestinationRecord(destinationID: target.destinationID, bookmark: nil,
            volumeUUID: nil, folderID: nil, lastPath: target.url.path))
        try store.saveJob(job)
        let items = try indices.map { index in
            let entry = model.currentEntries[index]
            let converted = jpeg && index == 0
            let path = name == "series" ? try PathComponents(["Серия IMG_8228 (A317C2)", entry.name])
                : converted ? try PathComponents(["IMG_8236.jpg"]) : entry.path
            return JobItem(jobID: job.id, sourcePath: entry.path, sourceVersion: entry.version,
                targetRelativePath: path, state: .done, expectedSize: entry.size ?? 0,
                outputIsJPEG: converted, livePhotoGroupID: entry.relations.livePhotoGroupID,
                isFrameSource: index == 9)
        }
        try store.upsertItems(items)
        if frames {
            let files = (1...45).map { ExportedFrame(fileName: String(format: "%06d.jpg", $0),
                sha256: String(repeating: "1", count: 64), index: $0) }
            try store.saveFrameExport(FrameExportRecord(jobID: job.id, movPath: items[1].sourcePath,
                destinationID: target.destinationID, state: "done", version: 1, frames: files))
        }
        model.resultLocation = (job.id, job.deviceKey, target)
        model.lastSummary = JobSummary(jobID: job.id, newFiles: items.count, jpegCount: jpeg ? 1 : 0,
            frameCount: frames ? 45 : 0, destinationPath: target.url.path, destinationReachable: true, isComplete: true)
        model.deletionSelection = DeletionSelection(jobID: job.id, candidates: [], exclusions: [])
    }

    func testResultUsesExactFinderJobAndConfirmedSubset() async throws {
        let model = try fixture()
        try seedResult(model)
        XCTAssertNil(model.pendingDeletionRequest())
        let candidate = try XCTUnwrap(model.deletionSelection.candidates.first)
        model.deletionChecked = [candidate.id]
        let request = try XCTUnwrap(model.pendingDeletionRequest())
        XCTAssertEqual(request.candidates, [candidate])
        XCTAssertEqual(request.destination.destinationID, "finder-test")
        XCTAssertEqual(model.destination?.destinationID, "test")
        model.resultLocation?.deviceKey = "other"
        XCTAssertNil(model.pendingDeletionRequest())
        model.resultLocation?.jobID = "other"
        XCTAssertNil(model.resultDestination)
    }

    func testLiveFrameResumeUsesPersistedPair() async throws {
        let model = try fixture()
        model.setFilter(.photos)
        model.setLiveMode(.frames)
        let job = JobRecord(deviceKey: "test", destinationID: "test", launch: .button,
            configuration: model.previewConfiguration, selectedPaths: [model.currentFolder], state: .paused)
        let plan = model.preview.plan
        let items = plan.items.map {
            JobItem(jobID: job.id, sourcePath: $0.sourcePath, sourceVersion: $0.sourceVersion,
                targetRelativePath: $0.targetRelativePath, state: .done, livePhotoGroupID: $0.livePhotoGroupID,
                isFrameSource: $0.exportFrames)
        }
        XCTAssertEqual(plan.framePairs.count, 1)
        XCTAssertEqual(AppModel.resumedFramePairs(job: job, items: items), plan.framePairs)
        model.updateTableSelection([model.currentEntries[9].id])
        model.setLiveMode(.photo)
        XCTAssertTrue(model.tableSelection.isEmpty)
        XCTAssertFalse(model.visibleEntries.contains(where: { $0.category == .video }))
    }

    private func tables(in view: NSView) -> [FilesTableView] {
        if let table = view as? FilesTableView { return [table] }
        return view.subviews.flatMap { tables(in: $0) }
    }

    private func checkHover(in table: FilesTableView, window: NSWindow) throws {
        let clip = try XCTUnwrap(table.enclosingScrollView?.contentView as? RowHoverClipView)
        let selected = table.selectedRowIndexes
        for index in [0, 1, 4] {
            let row = try XCTUnwrap(table.rowView(atRow: index, makeIfNecessary: false))
            let original = row.subviews
            let point = NSPoint(x: row.bounds.midX, y: row.bounds.midY)
            let event = try XCTUnwrap(NSEvent.mouseEvent(with: .mouseMoved, location: row.convert(point, to: nil),
                modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 0, pressure: 0))
            clip.mouseMoved(with: event)
            if index == 0 {
                let overlay = try XCTUnwrap(row.subviews.first { !original.contains($0) })
                XCTAssertNil(overlay.hitTest(point))
                XCTAssertFalse(overlay.isAccessibilityElement())
            } else {
                // На второй строке выделение, на пятой предупреждение о качестве.
                XCTAssertEqual(row.subviews, original)
            }
            clip.mouseExited(with: event)
            XCTAssertEqual(row.subviews, original)
            XCTAssertEqual(table.selectedRowIndexes, selected)
        }
    }

    func testInitialFilterAndExplicitPreference() throws {
        let suite = UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let store = SettingsStore(defaults: defaults)
        XCTAssertEqual(store.load().initialFilter, .all)
        store.save(AppSettings(initialFilter: .photos))
        XCTAssertEqual(store.load().initialFilter, .photos)
        store.reset()
        XCTAssertEqual(store.load().initialFilter, .all)
    }

    func testFileTableKeys() async throws {
        _ = NSApplication.shared
        let model = try fixture()
        XCTAssertEqual(model.filter, .all)
        let host = NSHostingView(rootView: FileList(model: model, scheme: .dark))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 900, height: 480),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(for: .milliseconds(120))
        let table = try XCTUnwrap(tables(in: host).first)
        let initial = model.preview
        XCTAssertGreaterThan(initial.newFiles, 1)
        table.selectRowIndexes([0], byExtendingSelection: false)
        XCTAssertTrue(window.makeFirstResponder(table))
        let first = try XCTUnwrap(model.visibleEntries.first)
        XCTAssertEqual(model.tableSelection, [first.id])
        func send(_ code: UInt16, _ key: String, repeated: Bool = false) throws {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: repeated, keyCode: code))
            window.sendEvent(event)
        }
        XCTAssertEqual(model.preview.plan, initial.plan)
        table.selectRowIndexes([1, 2], byExtendingSelection: true)
        XCTAssertEqual(model.tableSelection.count, 3)
        XCTAssertEqual(model.preview.plan, initial.plan)
        XCTAssertEqual(model.preview.newFiles, initial.newFiles)
        XCTAssertEqual(model.preview.sourceBytes, initial.sourceBytes)
        try send(53, "\u{1B}")
        XCTAssertTrue(model.tableSelection.isEmpty)
        XCTAssertEqual(model.preview.plan, initial.plan)
        try await Task.sleep(for: .milliseconds(50))
        table.selectRowIndexes([0], byExtendingSelection: false)
        try send(49, " ")
        try send(49, " ", repeated: true)
        XCTAssertFalse(model.isChecked(first))
        XCTAssertNil(model.phonePreview)
        XCTAssertEqual(model.tableSelection, [first.id])
        try send(49, " ")
        XCTAssertTrue(model.isChecked(first))
        for code: UInt16 in [36, 76] {
            try send(code, "\r")
            for _ in 0..<100 where model.phonePreview == nil { try await Task.sleep(for: .milliseconds(5)) }
            XCTAssertNotNil(model.phonePreview)
            XCTAssertTrue(model.isChecked(first))
            model.phonePreview = nil
        }
        table.selectRowIndexes([0, 1], byExtendingSelection: false)
        try send(49, " ")
        XCTAssertTrue(model.visibleEntries.prefix(2).allSatisfy { !model.isChecked($0) })
        XCTAssertTrue(model.isChecked(model.visibleEntries[2]))
    }

    func testSingleSpaceActivation() async throws {
        guard ProcessInfo.processInfo.environment["PHOTO_WINDOW_SNAPSHOTS"] != nil else {
            throw XCTSkip("Для проверки фокуса нужен сеанс macOS")
        }
        _ = NSApplication.shared
        var presses = 0
        let host = NSHostingView(rootView: Button { presses += 1 } label: {
            Text("Настройки").frame(width: 180, height: 36)
        }.photoInline(.row).frame(width: 260, height: 90))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 260, height: 90),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = host
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        try await Task.sleep(nanoseconds: 200_000_000)
        XCTAssertEqual(presses, 0)
        for (key, code) in [("\t", 48), (" ", 49)] {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: UInt16(code)))
            window.sendEvent(event)
            try await Task.sleep(nanoseconds: 100_000_000)
        }
        XCTAssertEqual(presses, 1)
    }

    func testKitResources() async throws {
        for scheme in [ColorScheme.light, .dark] {
            let frame = try XCTUnwrap(PhotoTheme.frame(for: scheme))
            XCTAssertNotNil(frame.design.nsColor("work"))
        }
        XCTAssertNotNil(PhotoTheme.github)
    }

    private func tabSnapshot(in window: NSWindow, steps: Int, url: URL, focus: NSColor) async throws -> Int {
        for _ in 0..<steps {
            let event = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "\t", charactersIgnoringModifiers: "\t", isARepeat: false, keyCode: 48))
            window.sendEvent(event)
            try await Task.sleep(nanoseconds: 65_000_000)
        }
        let view = try XCTUnwrap(window.contentView?.superview)
        let rep = try XCTUnwrap(view.bitmapImageRepForCachingDisplay(in: view.bounds))
        view.cacheDisplay(in: view.bounds, to: rep)
        let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
        try data.write(to: url)
        // Обе горизонтальные стороны рамки должны целиком попадать в строку.
        // Берём несколько точек по ширине, чтобы не принять буквы ссылки за контур.
        let metrics = UKFrame.MacMetrics()
        let scale = CGFloat(rep.pixelsWide) / view.bounds.width
        let end = view.bounds.width - metrics.dialogInset - metrics.dialogGroupInset
        let columns = (3...10).map { Int((end - CGFloat($0) * metrics.gap) * scale) }
        let footer = metrics.dialogInset + metrics.dialogButtonHeight
        let endY = rep.pixelsHigh - Int(footer * scale)
        // При преобразовании профиля дисплея оттенок может отличаться от исходного sRGB.
        let tolerance: CGFloat = 0.18
        let edges = (0..<endY).filter { y in
            columns.allSatisfy { x in
                guard let color = rep.colorAt(x: x, y: y)?.usingColorSpace(.sRGB) else { return false }
                return abs(color.redComponent - focus.redComponent) < tolerance
                    && abs(color.greenComponent - focus.greenComponent) < tolerance
                    && abs(color.blueComponent - focus.blueComponent) < tolerance
            }
        }
        let top = try XCTUnwrap(edges.first, url.lastPathComponent)
        let bottom = try XCTUnwrap(edges.last)
        let height = CGFloat(bottom - top + 1) / scale
        XCTAssertEqual(height, metrics.dialogRowHeight - 2 * metrics.segmentPadding, accuracy: metrics.lineWidth)
        return top
    }

    func testNativeWindow() async throws {
        guard let output = ProcessInfo.processInfo.environment["PHOTO_WINDOW_SNAPSHOTS"] else {
            throw XCTSkip("Для съёмки требуется каталог PHOTO_WINDOW_SNAPSHOTS")
        }
        let root = URL(fileURLWithPath: output, isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        _ = NSApplication.shared
        for shot in ["photos", "tree-dark", "dark", "settings-dark", "jpeg-settings-dark", "narrow", "types", "screenshots", "first", "first-dark", "live", "settings", "jpeg-settings", "guide", "guide-dark", "frames", "database", "database-dark", "notice", "phone-dark", "complete", "confirm", "result", "resume", "clear", "jpeg", "series", "frames-result"] {
            let name = shot.replacingOccurrences(of: "-dark", with: "")
            let model = try fixture(connected: name != "first")
            if ["photos", "live", "frames", "series"].contains(name) { model.setFilter(.photos) }
            if name == "types" { model.setFilter(.all); model.settings.compactRows = true; model.setSort(.type) }
            if name == "screenshots" { model.setFilter(.screenshots) }
            if name == "live" {
                model.setLiveMode(.paired)
                model.updateTableSelection([model.currentEntries[1].id, model.currentEntries[9].id])
            }
            if name == "tree" {
                model.toggleFolderCheckbox(PathComponents(storageKey: "103APPLE"))
                await model.previewTask?.value
                XCTAssertTrue(model.usesTreeChecks)
                XCTAssertGreaterThan(model.preview.sourceCount, model.currentEntries.count)
            } else if name != "first" { preparePreview(model) }
            let size = name == "narrow" ? CGSize(width: 780, height: 560) : CGSize(width: 1128, height: 704)
            if name == "jpeg-settings" {
                model.settings.makeJPEG = true
                model.settings.groupBursts = true
                model.settings.includeLiveVideo = shot.hasSuffix("dark")
            }
            let view: AnyView
            switch name {
            case "complete", "confirm", "result", "frames-result":
                try seedResult(model)
                if name == "confirm" {
                    model.deletionChecked = Set(model.deletionSelection.candidates.prefix(2).map(\.id))
                    model.showDeletionConfirmation = true
                } else if name == "result", let job = model.lastSummary {
                    let rows = model.deletionSelection.candidates.prefix(2).enumerated().map { index, item in
                        DeletionReportRow(path: item.item.sourcePath, state: index == 0 ? .succeeded : .failed)
                    }
                    model.deletionReport = DeletionReport(jobID: job.jobID, rows: rows, verifiedCount: 1, failedCount: 1)
                } else if name == "frames-result" {
                    try seedMediaResult(model, name: name)
                }
                view = AnyView(ResultsView(model: model))
            case "resume":
                model.pausedJob = JobRecord(deviceKey: "test", destinationID: "test", launch: .button,
                    configuration: model.previewConfiguration, selectedPaths: [], state: .paused,
                    pauseReason: .disconnected, totalBytes: 15_100_000, completedBytes: 6_200_000,
                    completedFiles: 2, totalFiles: 5)
                view = AnyView(MainWindowView(model: model))
            case "clear":
                model.historyStats = try model.store?.databaseStats()
                model.historySelected = ["test"]
                view = AnyView(HistoryClearConfirmation(model: model))
            case "jpeg", "series":
                try seedMediaResult(model, name: name)
                view = AnyView(ResultsView(model: model))
            case "frames":
                model.setLiveMode(.frames)
                view = AnyView(PhotoLiveDialog(model: model, metrics: .init()))
            case "database":
                view = AnyView(DatabaseHistoryView(model: model, goBack: {}))
            default: view = AnyView(MainWindowView(model: model))
            }
            let host = NSHostingView(rootView: view)
            let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.titled,.resizable,.closable,.miniaturizable,.fullSizeContentView],
                backing: .buffered, defer: false)
            window.isReleasedWhenClosed = false
            window.appearance = NSAppearance(named: shot.hasSuffix("dark") ? .darkAqua : .aqua)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            host.sizingOptions = []
            window.contentView = host
            window.center()
            window.makeKeyAndOrderFront(nil)
            defer { window.orderOut(nil) }
            let sheet = ["settings", "jpeg-settings", "guide", "notice", "phone"].contains(name)
            if sheet {
                try await Task.sleep(nanoseconds: 180_000_000)
                switch name {
                case "guide": model.openHelp()
                case "notice":
                    let videos = model.currentEntries.filter { $0.category == .video }
                    model.updateTableSelection(Set(videos.map { $0.id }))
                    model.previewSelection()
                case "phone":
                    let path = try PathComponents(["104APPLE", "IMG_005.PNG"])
                    let source = try XCTUnwrap(model.device?.source as? InMemoryDeviceSource)
                    let sample = NSImage(size: NSSize(width: 720, height: 480), flipped: false) { rect in
                        NSColor.systemTeal.setFill()
                        rect.fill()
                        NSColor.systemYellow.setFill()
                        NSBezierPath(ovalIn: rect.insetBy(dx: 200, dy: 80)).fill()
                        return true
                    }
                    let data = try XCTUnwrap(sample.tiffRepresentation)
                    let png = try XCTUnwrap(NSBitmapImageRep(data: data)?.representation(using: .png, properties: [:]))
                    await source.addFile(path, data: png)
                    let entry = try await source.stat(path).entry
                    model.currentEntries = [entry]
                    model.updateTableSelection([entry.id])
                    model.previewSelection()
                default: model.showSettings = true
                }
            }
            try await Task.sleep(nanoseconds: sheet ? 650_000_000 : 360_000_000)
            window.displayIfNeeded()
            if name == "settings" || name == "jpeg-settings" {
                let sheetWindow = try XCTUnwrap(window.attachedSheet)
                XCTAssertTrue(sheetWindow.isSheet)
                XCTAssertLessThanOrEqual(sheetWindow.frame.height, window.frame.height)
                XCTAssertEqual(sheetWindow.frame.width, UKFrame.MacMetrics().dialogWidth, accuracy: 2)
            }
            if ["photos", "types", "narrow", "live", "screenshots", "dark"].contains(name) {
                let table = try XCTUnwrap(tables(in: host).first)
                XCTAssertEqual(table.numberOfRows, model.visibleEntries.count)
                XCTAssertEqual(table.tableColumns.count, 7)
                XCTAssertFalse(table.tableColumns[2].isHidden)
                if name == "live" {
                    XCTAssertEqual(table.selectedRowIndexes.count, 2)
                    let selected = table.selectedRowIndexes.map { model.visibleEntries[$0].id }
                    XCTAssertEqual(Set(selected), model.tableSelection)
                    try checkHover(in: table, window: window)
                }
                if name == "photos" {
                    XCTAssertEqual(table.rowHeight, UKFrame.MacMetrics().fileRowHeight, accuracy: 1)
                    XCTAssertTrue(table.tableColumns.allSatisfy { !$0.isHidden })
                    XCTAssertGreaterThanOrEqual(table.visibleRect.height, table.rect(ofRow: 8).maxY - 1)
                }
            }
            let frameView = try XCTUnwrap(sheet ? window.attachedSheet?.contentView?.superview : host.superview)
            let rep = try XCTUnwrap(frameView.bitmapImageRepForCachingDisplay(in: frameView.bounds))
            frameView.cacheDisplay(in: frameView.bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: root.appendingPathComponent(shot + ".png"))
            if name == "guide" {
                func findScroll(_ view: NSView) -> NSScrollView? {
                    if let scroll = view as? NSScrollView { return scroll }
                    for child in view.subviews {
                        if let scroll = findScroll(child) { return scroll }
                    }
                    return nil
                }
                let scroll = try XCTUnwrap(findScroll(frameView))
                let clip = scroll.contentView
                let fade = try XCTUnwrap(scroll.subviews.compactMap { $0 as? UKFrame.ScrollFade }.first)
                let enabled = !NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast
                    && !NSWorkspace.shared.accessibilityDisplayShouldReduceTransparency
                let distance = clip.documentRect.height - clip.bounds.height
                XCTAssertGreaterThan(distance, 0)
                XCTAssertFalse(fade.top)
                XCTAssertEqual(fade.bottom, enabled)
                for (suffix, position) in [("middle", distance / 2), ("end", distance)] {
                    clip.scroll(to: NSPoint(x: 0, y: position))
                    try await Task.sleep(for: .milliseconds(90))
                    XCTAssertEqual(fade.top, enabled)
                    XCTAssertEqual(fade.bottom, enabled && suffix == "middle")
                    frameView.cacheDisplay(in: frameView.bounds, to: rep)
                    let data = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
                    try data.write(to: root.appendingPathComponent(shot + "-" + suffix + ".png"))
                }
            }
            if name == "settings" {
                let panel = try XCTUnwrap(window.attachedSheet)
                let skin = try XCTUnwrap(PhotoTheme.frame(for: shot.hasSuffix("dark") ? .dark : .light))
                let focus = try XCTUnwrap(skin.design.nsColor("focus"))
                let compact = try await tabSnapshot(in: panel, steps: 4,
                    url: root.appendingPathComponent(shot + "-compact.png"), focus: focus)
                let history = try await tabSnapshot(in: panel, steps: 8,
                    url: root.appendingPathComponent(shot + "-history.png"), focus: focus)
                XCTAssertLessThan(compact, history)
            }
            if name == "resume", let content = window.attachedSheet?.contentView?.superview {
                let rep = try XCTUnwrap(content.bitmapImageRepForCachingDisplay(in: content.bounds))
                content.cacheDisplay(in: content.bounds, to: rep)
                try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: root.appendingPathComponent("resume.png"))
                window.attachedSheet?.cancelOperation(nil)
                try await Task.sleep(nanoseconds: 520_000_000)
            }
            if name == "notice" || name == "phone" {
                let panel = try XCTUnwrap(window.attachedSheet)
                let key = try XCTUnwrap(NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: panel.windowNumber,
                    context: nil, characters: " ", charactersIgnoringModifiers: " ", isARepeat: false, keyCode: 49))
                panel.sendEvent(key)
                try await Task.sleep(nanoseconds: 520_000_000)
                XCTAssertNil(model.phonePreview)
                XCTAssertNil(window.attachedSheet)
            } else if sheet {
                model.showSettings = false
                model.helpContext = nil
                try await Task.sleep(nanoseconds: 520_000_000)
                XCTAssertNil(window.attachedSheet)
            }
        }
    }
}
#endif
