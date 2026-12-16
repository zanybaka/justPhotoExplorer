import Foundation
import SwiftUI
import AppKit
import UniformTypeIdentifiers
import PhotoExplorerCore
import PhotoExplorerLink

@MainActor
final class AppModel: ObservableObject {
    enum ConnectionPhase: Equatable {
        case searching
        case absent
        case multiple([LinkDevice])
        case connecting
        case waitingForKey
        case keyUnavailable
        case locked
        case trustPending
        case denied
        case failed(String)
        case ready

        var showsBrowser: Bool { self == .ready }
        var canRefresh: Bool { self != .searching && self != .connecting && self != .waitingForKey }
        var refreshTitle: String { self == .keyUnavailable ? "Повторить" : "Проверить подключение" }
    }

    struct AlertPayload: Identifiable {
        let id = UUID()
        var title: String
        var message: String
        var destructiveTitle: String?
        var action: (() -> Void)?
    }

    struct CopyPreview {
        var plan = CopyPlan()
        var newFiles = 0
        var skipped = 0
        var conflicts = 0
        var bytes: Int64 = 0

        let sourceBytes: Int64
        let sourceCount: Int

        init(plan: CopyPlan = CopyPlan(), newFiles: Int = 0, skipped: Int = 0,
             conflicts: Int = 0, bytes: Int64 = 0) {
            self.plan = plan
            self.newFiles = newFiles
            self.skipped = skipped
            self.conflicts = conflicts
            self.bytes = bytes
            var paths = Set<PathComponents>()
            sourceBytes = plan.items.reduce(0) { sum, item in
                paths.insert(item.sourcePath).inserted ? sum + item.size : sum
            }
            sourceCount = paths.count
        }

        var isEmpty: Bool { plan.items.isEmpty }
        var jpegCount: Int { plan.jpegCount }
    }

    // MARK: - Published state

    @Published private(set) var store: TransferStore?
    @Published private(set) var device: LinkedDevice?
    @Published private(set) var connectionPhase: ConnectionPhase = .searching
    @Published private(set) var deviceList: [LinkDevice] = []
    @Published private(set) var currentFolder = PathComponents.root
    @Published var currentEntries: [FileEntry] = []
    @Published var folders: [PathComponents] = []
    @Published var folderVolumes: [PathComponents: FolderVolume] = [:]
    @Published var folderVisibility = FolderVisibility()
    @Published var isProbingFolders = false
    @Published var showEmptyFolders: Bool {
        didSet {
            UserDefaults.standard.set(showEmptyFolders, forKey: AppModel.showEmptyFoldersKey)
        }
    }
    @Published var expandedFolders: Set<String> = []
    @Published private(set) var loadingFolders: Set<String> = []
    @Published private(set) var isRefreshing = false
    @Published private(set) var refreshError: String?
    @Published var filter: TypeFilter = .all
    @Published var sort = CatalogSort()
    @Published var operationSelection = SelectionModel()
    @Published var tableSelection: Set<String> = []
    @Published var settings: AppSettings
    @Published private(set) var destination: DestinationLocation?
    @Published var copyStatuses: [String: CopyVerification] = [:]
    @Published var preview = CopyPreview()
    @Published var jobProgress: JobProgress?
    @Published var activeJob: JobRecord?
    @Published var lastSummary: JobSummary?
    var resultLocation: (jobID: String, deviceKey: String, destination: DestinationLocation)?
    var resultDestination: DestinationLocation? {
        guard let resultLocation, resultLocation.jobID == lastSummary?.jobID else { return nil }
        return resultLocation.destination
    }
    var cancelFrameExport = false
    @Published var pausedJob: JobRecord?
    @Published private(set) var metadataPhase: MetadataPhase = .idle
    @Published var helpContext: HelpContext?
    @Published var alert: AlertPayload?
    @Published var phonePreview: PhonePhotoPreview? {
        willSet {
            if phonePreview !== newValue { phonePreview?.close() }
        }
    }
    @Published private(set) var isPromptingForDestination = false
    @Published var isPreparingCopy = false
    @Published var liveMode: LiveMode = .photo
    @Published var deletionSelection = DeletionSelection(jobID: "", candidates: [], exclusions: [])
    @Published var deletionChecked: Set<String> = []
    @Published var deletionReport: DeletionReport?
    @Published var showResults = false
    @Published var showDeletionConfirmation = false
    @Published var historyStats: DatabaseStats?
    @Published var historySelected: Set<String> = []
    @Published var showHistoryClearConfirmation = false
    @Published var showSettings = false

    let repositoryURL: URL? = AppModel.configuredRepositoryURL()
    let helperAvailable: Bool

    private let settingsStore: SettingsStore
    private let session: DeviceSession?
    private let linkClient: LinkClient?
    private let metadataService = MetadataService()
    var copyCoordinator: CopyCoordinator?
    private var frameExporter: FrameExporter?
    let finderQueue = FinderWriteQueue()
    let frameStopFlag = FrameStopFlag()
    private lazy var quickLookPreviewer = QuickLookPreviewer()
    private var jpegEvidence: [String: CopyRecord] = [:]
    private var changedTargets: Set<String> = []
    private(set) var unavailableDestination = false
    lazy var finderPromises: FinderPromiseCoordinator = FinderPromiseCoordinator(model: self)
    var deletionCoordinator = DeletionCoordinator()
    private var generation: UInt64 = 0
    private var metadataLoadedForSession = false
    private var metadataAttemptedForSession = false
    private var libraryGeneration = 0
    private var libraryRequest = UUID()
    private var metadataTask: Task<Void, Never>?
    private var verifiedFolders = Set<PathComponents>()
    private var fullScan = Set<PathComponents>()
    @Published var usesTreeChecks = false
    @Published private(set) var catalogRevision = 0
    private var ordinaryFolders: Set<PathComponents>?
    private var activeMarks: [PathComponents: FolderCheckState] = [:]
    private var markSnapshot = SelectionModel()
    private var metadataSnapshot: PhotosLibrarySnapshot?
    private var monitorTask: Task<Void, Never>?
    private var refreshTask: Task<Void, Never>?
    var previewTask: Task<Void, Never>?
    var statusTask: Task<Void, Never>?
    @Published var isPlanning = false
    private var lastDeviceSessionID: UInt64?
    private var isMonitoringRefresh = false
    private var probeTask: Task<Void, Never>?
    private var probeQueue: [PathComponents] = []
    private var measurements: [(path: PathComponents, cursor: String?)] = []
    private var pendingFolders = Set<PathComponents>()
    private var foregroundRequests: [PathComponents: UInt64] = [:]
    private var measuring: PathComponents?
    var phoneOperations = 0
    private var probeRunID: UInt64 = 0
    private static let showEmptyFoldersKey = "justPhotoExplorer.showEmptyFolders"

    // MARK: - Init

#if DEBUG
    /// Изолированная модель нативных проверок без USB, Keychain и пользовательского каталога.
    init(testDevice: LinkedDevice?, folder: PathComponents, target: DestinationLocation?,
         defaults: UserDefaults, store: TransferStore? = nil, session: DeviceSession? = nil) {
        settingsStore = SettingsStore(defaults: defaults)
        settings = AppSettings()
        showEmptyFolders = true
        self.session = session
        linkClient = nil
        helperAvailable = true
        self.store = store
        device = testDevice
        metadataPhase = testDevice == nil ? .idle : .ready
        if let testDevice { deviceList = [LinkDevice(temporaryID: "test", label: testDevice.identity.displayName)] }
        currentFolder = folder
        destination = target
        connectionPhase = testDevice == nil ? .absent : .ready
    }
#endif

    init() {
        let settingsStore = SettingsStore()
        let loadedSettings = settingsStore.load()
        self.settingsStore = settingsStore
        self.settings = loadedSettings
        self.filter = loadedSettings.initialFilter
        self.sort = loadedSettings.sort
        self.liveMode = loadedSettings.includeLiveVideo ? .paired : .photo
        self.showEmptyFolders = UserDefaults.standard.bool(forKey: AppModel.showEmptyFoldersKey)

        var createdStore: TransferStore?
        var createdSession: DeviceSession?
        var createdClient: LinkClient?
        var available = false
        do {
            let url = try AppModel.storeURL()
            createdStore = try TransferStore(url: url, keyProvider: KeychainDeviceKeyProvider())
        } catch {
            createdStore = nil
        }
        if let client = AppModel.makeLinkClient() {
            createdClient = client
            if let createdStore {
                createdSession = DeviceSession(discovery: client, linkClient: client, store: createdStore)
            }
            available = true
        }
        self.store = createdStore
        self.linkClient = createdClient
        self.session = createdSession
        self.helperAvailable = available
        if createdStore == nil {
            self.connectionPhase = .failed("Локальная база недоступна.")
        } else if createdSession == nil {
            self.connectionPhase = .failed("Программа связи с iPhone не найдена.")
        }
        restoreDestination()
        startMonitoring()
    }

    deinit {
        metadataTask?.cancel()
        probeTask?.cancel()
        monitorTask?.cancel()
        refreshTask?.cancel()
        previewTask?.cancel()
    }

    private static func storeURL() throws -> URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Library/Application Support", isDirectory: true)
        let folder = base.appendingPathComponent("justPhotoExplorer", isDirectory: true)
        try FileManager.default.createDirectory(
            at: folder,
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        return folder.appendingPathComponent("transfer.sqlite")
    }

    private static func makeLinkClient() -> LinkClient? {
        if let launch = try? HelperLaunch.bundled() {
            return LinkClient(launch: launch)
        }
        let packageRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        if let launch = try? HelperLaunch.development(root: packageRoot) {
            return LinkClient(launch: launch)
        }
        return nil
    }

    static func configuredRepositoryURL() -> URL? {
        let value = ""
        guard let url = URL(string: value),
              url.scheme == "https",
              url.host == "github.com",
              url.pathComponents.count >= 3,
              url.query == nil,
              url.user == nil else { return nil }
        return url
    }

    // MARK: - Monitoring

    private func startMonitoring() {
        guard let session else { return }
        monitorTask = Task { [weak self] in
            for await state in session.states() {
                guard let self else { return }
                await self.handle(state)
            }
        }
        Task { await session.refresh() }
        refreshTask = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: 3_000_000_000)
                guard let self else { return }
                await self.tickRefresh()
            }
        }
    }

    func tickRefresh() async {
        guard let session else { return }
        switch connectionPhase {
        case .absent, .locked, .trustPending, .denied, .failed:
            guard !isMonitoringRefresh else { return }
            isMonitoringRefresh = true
            await session.refresh()
        case .ready, .searching, .connecting, .multiple, .waitingForKey, .keyUnavailable:
            return
        }
    }

    func refreshConnection() {
        guard let session else {
            alert = AlertPayload(
                title: "Нет программы связи",
                message: "Встроенная программа связи не найдена. Пересоберите приложение."
            )
            return
        }
        guard connectionPhase.canRefresh else { return }
        connectionPhase = .searching
        // Ручная проверка может дождаться результата уже начатого опроса.
        guard !isMonitoringRefresh else { return }
        Task { await session.refresh() }
    }

    func selectDevice(_ device: LinkDevice) {
        guard let session else { return }
        if jobProgress?.state.isActive == true || pausedJob != nil {
            alert = AlertPayload(
                title: "Идёт задание",
                message: "Дождитесь окончания копирования или отмените задание, прежде чем менять iPhone."
            )
            return
        }
        connectionPhase = .connecting
        Task { await session.connect(device) }
    }

    func handle(_ state: DeviceSessionState) async {
        // Поток может доставить ответ после возврата из refresh().
        if state != .discovering { isMonitoringRefresh = false }
        switch state {
        case .idle:
            connectionPhase = .searching
        case .discovering:
            // Фоновый поиск без телефона не должен выключать кнопку под фокусом.
            guard connectionPhase != .absent else { return }
            connectionPhase = .searching
        case .absent:
            guard connectionPhase != .absent else { return }
            connectionPhase = .absent
            clearDevice()
        case .multiple(let devices):
            deviceList = devices
            connectionPhase = .multiple(devices)
            clearDevice()
        case .connecting:
            connectionPhase = .connecting
        case .waitingForKey:
            connectionPhase = .waitingForKey
            if device != nil { clearDevice() }
        case .keyUnavailable:
            connectionPhase = .keyUnavailable
            clearDevice()
        case .trustPending:
            connectionPhase = .trustPending
            clearDevice()
        case .locked:
            connectionPhase = .locked
            clearDevice()
        case .denied:
            connectionPhase = .denied
            clearDevice()
        case .failed(let message):
            connectionPhase = .failed(message)
            clearDevice()
        case .ready(let linked):
            deviceList = []
            if lastDeviceSessionID != linked.sessionID {
                lastDeviceSessionID = linked.sessionID
                await deviceBecameReady(linked)
            }
            connectionPhase = .ready
        }
    }

    private func clearDevice() {
        lastDeviceSessionID = nil
        phonePreview = nil
        device = nil
        currentEntries = []
        folders = []
        refreshError = nil
        resetFolderVisibility()
        operationSelection = SelectionModel()
        tableSelection = []
        preview = CopyPreview()
        copyStatuses = [:]
        jpegEvidence = [:]
        previewTask?.cancel()
        statusTask?.cancel()
        isPlanning = false
        resetMetadata()
    }

    private func deviceBecameReady(_ linked: LinkedDevice) async {
        if device?.sessionID != linked.sessionID { phonePreview = nil }
        if let device, device.sessionID != linked.sessionID { clearDevice() }
        resetMetadata()
        device = linked
        await metadataService.cleanup()
        guard device?.sessionID == linked.sessionID else { return }
        operationSelection = SelectionModel()
        usesTreeChecks = false
        resetFolderVisibility()
        currentFolder = .root
        loadFolders()
        let cached = (try? store?.cachedFolderSizes(deviceKey: linked.deviceKey)) ?? [:]
        ordinaryFolders = Set(cached.compactMap { $0.value.hasOrdinary ? $0.key : nil })
        let parents = Set(folders.compactMap(\.parent))
        var visibility = FolderVisibility()
        var volumes: [PathComponents: FolderVolume] = [:]
        for path in folders + [.root] {
            if let value = cached[path] {
                volumes[path] = FolderVolume(cachedBytes: value.bytes, complete: value.complete)
            } else if parents.contains(path) {
                volumes[path] = FolderVolume(confirmed: true)
            }
            if volumes[path] != nil { visibility.record(path, hasVisibleEntries: true) }
        }
        folderVolumes = volumes
        folderVisibility = visibility
        expandedFolders = [PathComponents.root.storageKey]
        openFolder(.root, force: true, incremental: true)
        loadPausedJob()
    }

    // MARK: - Folders

    func loadFolders() {
        guard let store, let device else { return }
        guard let updated = try? store.folders(deviceKey: device.deviceKey) else { return }
        let paths = Set(updated + [currentFolder, .root])
        folderVolumes = folderVolumes.filter { paths.contains($0.key) }
        verifiedFolders.formIntersection(paths)
        ordinaryFolders?.formIntersection(paths)
        folders = updated
        for path in pendingFolders where !paths.contains(path) { cancelMeasurement(path) }
    }

    private func entriesForTable(_ store: TransferStore, deviceKey: String) throws -> [FileEntry] {
        if currentFolder.isRoot {
            return try store.catalogDescendants(deviceKey: deviceKey, path: .root)
        }
        return try store.catalogEntries(deviceKey: deviceKey, parent: currentFolder)
    }

    func openFolder(_ path: PathComponents, force: Bool = false, incremental: Bool = false) {
        guard let device, let store else { return }
        if !force, path == currentFolder, !currentEntries.isEmpty { return }
        generation += 1
        currentFolder = path
        liveMode = settings.includeLiveVideo ? .paired : .photo
        currentEntries = (try? entriesForTable(store, deviceKey: device.deviceKey)) ?? []
        if !incremental || folderVolumes[path] == nil {
            // В объёме узла учитываем только его файлы. Подпапки прибавляет FolderVolume.totals.
            let direct = path.isRoot ? currentEntries.filter { $0.path.parent == path } : currentEntries
            folderVolumes[path] = FolderVolume(entries: direct)
        }
        refreshError = nil
        try? store.saveBrowserState(deviceKey: device.deviceKey, path: path)
        if path.isRoot {
            expandedFolders.insert(path.storageKey)
        }
        tableSelection = []
        rebuildPreview()
        refreshCopyStatuses()
        listFolder(path, incremental: incremental)
        if !metadataLoadedForSession {
            refreshMetadata(force: false)
        }
    }

    private func completeRequest(_ path: PathComponents, generation: UInt64) {
        guard foregroundRequests[path] == generation else { return }
        foregroundRequests[path] = nil
        loadingFolders.remove(path.storageKey)
        isRefreshing = !loadingFolders.isEmpty
    }

    private func listFolder(_ path: PathComponents, incremental: Bool = false) {
        guard let device, let store else { return }
        let cursor = measurements.first { $0.path == path }?.cursor
        cancelMeasurement(path)
        foregroundRequests[path] = generation
        let requestGeneration = generation
        let deviceKey = device.deviceKey
        isRefreshing = true
        loadingFolders.insert(path.storageKey)
        Task { [weak self] in
            guard let self else { return }
            do {
                let listing = try await CatalogListing.fetch(path, device: device, store: store,
                                                             incremental: incremental, cursor: cursor)
                guard self.foregroundRequests[path] == requestGeneration else { return }
                try self.applyListing(listing, path: path, deviceKey: deviceKey)
            } catch {
                guard self.foregroundRequests[path] == requestGeneration else { return }
                if path == self.currentFolder {
                    await self.handleListError(error, path: path, deviceKey: deviceKey)
                } else if self.folders.contains(path) {
                    self.completeRequest(path, generation: requestGeneration)
                    self.enqueueProbe([path])
                    return
                }
            }
            self.completeRequest(path, generation: requestGeneration)
        }
    }

    private func isCurrent(_ value: UInt64) async -> Bool {
        value == generation
    }

    private func applyListing(_ listing: CatalogListing, path: PathComponents, deviceKey: String) throws {
        guard let store, device?.deviceKey == deviceKey else { return }
        if listing.structureChanged || (path.isRoot && listing.volume.complete) {
            var names = Set(listing.children.map(\.name))
            if !listing.volume.complete {
                names.formUnion(folders.filter { $0.parent == path }.map(\.name))
            }
            let previousFolders = folders
            try store.applyFolderSnapshot(deviceKey: deviceKey, parent: path, folders: Array(names),
                                          generation: Int(generation))
            loadFolders()
            if currentFolder.isRoot {
                let removed = Set(previousFolders).subtracting(folders)
                if !removed.isEmpty {
                    currentEntries.removeAll { $0.path.parent.map(removed.contains) == true }
                    tableSelection.formIntersection(currentEntries.map(\.id))
                    refreshCopyStatuses()
                }
            }
        }
        if listing.changed {
            var entries = listing.entries
            if let snapshot = metadataSnapshot, snapshot.schemaSupported {
                entries = MetadataMapper.apply(snapshot: snapshot, to: entries, metadataGeneration: libraryGeneration)
            }
            let delta = try store.applyCatalogSnapshot(deviceKey: deviceKey, parent: path, entries: entries,
                                                       generation: Int(generation))
            if currentFolder.isRoot || path == currentFolder {
                if currentFolder.isRoot {
                    // Один ответ описывает только прямое содержимое одной папки.
                    if !listing.previous.isEmpty {
                        currentEntries.removeAll { $0.path.parent == path }
                    }
                    currentEntries.append(contentsOf: entries)
                } else {
                    currentEntries = entries
                }
                if delta.removed > 0 { pruneSelection(existing: listing.previous, current: entries) }
                refreshCopyStatuses()
            }
            if metadataLoadedForSession && metadataSnapshot == nil && (delta.added + delta.updated > 0) {
                refreshMetadata(force: true)
            }
        }
        if listing.changed || listing.structureChanged {
            ordinaryFolders = nil
            catalogRevision &+= 1
            if path == currentFolder || copyFolder.isRoot || path.isDescendant(of: copyFolder) {
                rebuildPreview()
            }
        }
        folderVolumes[path] = listing.volume
        if listing.volume.complete { verifiedFolders.insert(path) } else { verifiedFolders.remove(path) }
        fullScan.remove(path)
        folderVisibility.record(path, hasVisibleEntries: !listing.entries.isEmpty || !listing.children.isEmpty)
        let children = path.isRoot ? listing.children.sorted {
            $0.name.localizedStandardCompare($1.name) == .orderedDescending
        } : listing.children
        enqueueProbe(children)
    }

    private func handleListError(_ error: Error, path: PathComponents, deviceKey: String) async {
        guard device?.deviceKey == deviceKey else { return }
        if case DeviceSourceError.missing = error {
            if let parent = path.parent {
                refreshError = "Папка больше не существует на телефоне."
                openFolder(parent, force: true)
            }
            return
        }
        if case DeviceSourceError.disconnected = error {
            refreshError = "Связь с iPhone прервана. Список сохранён."
        } else if case DeviceSourceError.locked = error {
            refreshError = "iPhone заблокирован."
        } else {
            refreshError = "Не удалось обновить папку: \(error)"
        }
    }

    private func pruneSelection(existing: [FileEntry], current: [FileEntry]) {
        let currentKeys = Set(current.map(\.path.storageKey))
        let removed = Set(existing.map(\.path.storageKey)).subtracting(currentKeys)
        if !removed.isEmpty {
            tableSelection.subtract(removed)
        }
    }

    func folderCheckState(_ path: PathComponents) -> FolderCheckState {
        guard let store, let device else { return .empty }
        if ordinaryFolders == nil {
            let cached = (try? store.cachedFolderSizes(deviceKey: device.deviceKey)) ?? [:]
            ordinaryFolders = Set(cached.compactMap { $0.value.hasOrdinary ? $0.key : nil })
            activeMarks = [:]
        }
        if markSnapshot.folderRules != operationSelection.folderRules || markSnapshot.exceptions != operationSelection.exceptions {
            activeMarks = [:]
            markSnapshot = operationSelection
        }
        if let result = activeMarks[path] { return result }
        let state: FolderCheckState
        if !operationSelection.exceptions.isEmpty {
            let entries = (try? store.catalogDescendants(deviceKey: device.deviceKey, path: path)) ?? []
            state = operationSelection.folderState(path, entries: entries)
        } else {
            var checked = false
            var unchecked = false
            for folder in ordinaryFolders ?? [] where folder == path || folder.isDescendant(of: path) {
                if operationSelection.folderRules[folder.storageKey] ?? operationSelection.inheritedRule(for: folder) { checked = true }
                else { unchecked = true }
                if checked && unchecked { break }
            }
            state = checked ? (unchecked ? .mixed : .checked) : (unchecked ? .unchecked : .empty)
        }
        activeMarks[path] = state
        return state
    }

    func toggleFolderCheckbox(_ path: PathComponents) {
        let state = folderCheckState(path)
        guard state != .empty else { return }
        operationSelection.setFolder(path, checked: state != .checked, entries: [])
        usesTreeChecks = true
        clearTableSelection()
        rebuildPreview()
    }

    // MARK: - Folder probing

    func resetFolderVisibility() {
        generation &+= 1
        foregroundRequests.removeAll()
        ordinaryFolders = nil
        activeMarks = [:]
        loadingFolders.removeAll()
        isRefreshing = false
        probeRunID &+= 1
        probeTask?.cancel()
        probeTask = nil
        probeQueue.removeAll()
        measurements.removeAll()
        pendingFolders.removeAll()
        verifiedFolders.removeAll()
        fullScan.removeAll()
        measuring = nil
        isProbingFolders = false
        folderVolumes = [:]
        folderVisibility = FolderVisibility()
    }

    private func cancelMeasurement(_ path: PathComponents) {
        pendingFolders.remove(path)
        if measuring == path { measuring = nil }
        measurements.removeAll { $0.path == path }
        probeQueue.removeAll { $0 == path }
    }

    private func enqueueProbe(_ paths: [PathComponents]) {
        for path in paths where !path.isRoot && !FolderVisibility.isServiceName(path.name) {
            guard foregroundRequests[path] == nil, !verifiedFolders.contains(path),
                  pendingFolders.insert(path).inserted else { continue }
            probeQueue.append(path)
        }
        guard probeTask == nil, !probeQueue.isEmpty else { return }
        let runID = probeRunID
        isProbingFolders = true
        probeTask = Task(priority: .utility) { [weak self] in
            guard let self else { return }
            while !Task.isCancelled, !self.probeQueue.isEmpty || !self.measurements.isEmpty {
                // У программы связи остаётся место для курсоров открытой папки и копирования.
                let probe = !self.probeQueue.isEmpty && self.measurements.count < 8
                let item = probe ? (path: self.probeQueue.removeFirst(), cursor: nil as String?)
                                 : self.measurements.removeFirst()
                let path = item.path
                self.measuring = path
                do {
                    try await self.waitForVolumeTurn(path)
                    if probe { try await self.probeFolder(path) }
                    else { try await self.measureFolder(path, cursor: item.cursor) }
                } catch {
                    // Неполный ответ не подтверждает нулевой размер или исчезновение папки.
                    if self.measuring == path && self.probeRunID == runID {
                        self.pendingFolders.remove(path)
                    }
                }
                guard self.probeRunID == runID else { return }
                self.measuring = nil
            }
            guard self.probeRunID == runID else { return }
            self.isProbingFolders = false
            self.probeTask = nil
        }
    }

    private func waitForVolumeTurn(_ path: PathComponents) async throws {
        while isRefreshing || isPreparingCopy || activeJob != nil || jobProgress?.state.isActive == true
                || phoneOperations > 0 || phonePreview != nil {
            try Task.checkCancellation()
            guard measuring == path else { throw CancellationError() }
            try await Task.sleep(for: .milliseconds(100))
        }
        try Task.checkCancellation()
        guard measuring == path, folders.contains(path) else { throw CancellationError() }
    }

    private func probeFolder(_ path: PathComponents) async throws {
        guard let device else { throw CancellationError() }
        let result: LinkProbeResult
        if let link = device.source as? LinkDeviceSource {
            result = try await link.prepareList(path)
        } else {
            result = LinkProbeResult(hasEntries: try await device.source.hasEntries(path))
        }
        try Task.checkCancellation()
        guard measuring == path, folders.contains(path) else { throw CancellationError() }
        folderVisibility.record(path, hasVisibleEntries: result.hasEntries)
        if !result.hasEntries {
            try await measureFolder(path, cursor: nil, empty: true)
            return
        }
        measurements.append((path, result.cursor))
    }

    private func measureFolder(_ path: PathComponents, cursor: String?, empty: Bool = false) async throws {
        guard let device, let store else { throw CancellationError() }
        let listing = try await CatalogListing.fetch(path, device: device, store: store,
            incremental: !fullScan.contains(path), cursor: cursor, empty: empty) { [weak self] in
                guard let self else { throw CancellationError() }
                try await self.waitForVolumeTurn(path)
            }
        try Task.checkCancellation()
        guard measuring == path, folders.contains(path) else { throw CancellationError() }
        pendingFolders.remove(path)
        try applyListing(listing, path: path, deviceKey: device.deviceKey)
    }

    var visibleFolders: [PathComponents] {
        folders.filter {
            folderVisibility.isVisible(
                $0,
                currentFolder: currentFolder,
                showEmptyFolders: showEmptyFolders
            )
        }
    }

    func toggleFolderExpansion(_ path: PathComponents) {
        if expandedFolders.contains(path.storageKey) {
            expandedFolders.remove(path.storageKey)
        } else {
            expandedFolders.insert(path.storageKey)
        }
    }

    func selectFolder(_ path: PathComponents) {
        if path != currentFolder {
            openFolder(path)
        }
        expandedFolders.insert(path.storageKey)
    }

    func refreshCurrentFolder() {
        guard device != nil else { return }
        let selected = tableSelection.first
        if currentFolder.isRoot {
            resetFolderVisibility()
        } else {
            for path in pendingFolders where path.isDescendant(of: currentFolder) { cancelMeasurement(path) }
            folderVolumes = folderVolumes.filter { !$0.key.isDescendant(of: currentFolder) }
        }
        let subtree = folders.filter { $0.isDescendant(of: currentFolder) }
        verifiedFolders.subtract(subtree)
        fullScan.formUnion(subtree)
        openFolder(currentFolder, force: true)
        refreshMetadata(force: true)
        if let selected {
            refreshSingle(PathComponents(storageKey: selected))
        }
    }

    private func refreshSingle(_ path: PathComponents) {
        guard let device else { return }
        let requestGeneration = generation
        let deviceKey = device.deviceKey
        Task { [weak self] in
            guard let self else { return }
            do {
                let file = try await device.source.stat(path)
                guard await self.isCurrent(requestGeneration) else { return }
                await self.applySingleStat(file, path: path, deviceKey: deviceKey)
            } catch DeviceSourceError.missing {
                guard await self.isCurrent(requestGeneration) else { return }
                self.openFolder(self.currentFolder, force: true)
            } catch {
                guard await self.isCurrent(requestGeneration) else { return }
                await self.setRefreshError("Не удалось обновить файл: \(error)")
            }
        }
    }

    private func applySingleStat(_ file: RemoteFile, path: PathComponents, deviceKey: String) async {
        guard let store, let device, device.deviceKey == deviceKey else { return }
        if file.isDirectory {
            listFolder(path)
            return
        }
        var entry = file.entry
        if let old = currentEntries.first(where: { $0.path == path }), old.version == entry.version {
            entry = old
        }
        do {
            let parent = path.parent ?? .root
            let direct = currentEntries.filter { $0.path.parent == parent && $0.path != path } + [entry]
            _ = try store.applyCatalogSnapshot(deviceKey: device.deviceKey, parent: parent,
                                               entries: direct, generation: Int(generation))
            currentEntries = try entriesForTable(store, deviceKey: device.deviceKey)
            let confirmed = folderVolumes[parent]?.complete == true
            folderVolumes[parent] = FolderVolume(entries: direct, confirmed: confirmed)
            rebuildPreview()
            refreshCopyStatuses()
        } catch {
            refreshError = "Не удалось обновить строку: \(error)"
        }
    }

    private func setRefreshError(_ message: String) async {
        refreshError = message
    }

    // MARK: - Metadata

    enum MetadataPhase: Equatable {
        case idle
        case loading
        case ready
        case unsupported(String)
        case failed(String)

        var message: String? {
            switch self {
            case .idle, .loading, .ready: return nil
            case .unsupported(let value), .failed(let value): return value
            }
        }

        var isLoading: Bool { self == .loading }
    }

    func resetMetadata() {
        metadataTask?.cancel()
        metadataTask = nil
        libraryGeneration = 0
        libraryRequest = UUID()
        metadataLoadedForSession = false
        metadataAttemptedForSession = false
        metadataSnapshot = nil
        metadataPhase = .idle
    }

    func refreshMetadata(force: Bool) {
        guard let device else { return }
        if !force, metadataLoadedForSession || metadataAttemptedForSession { return }
        if metadataPhase == .loading { return }
        metadataAttemptedForSession = true
        metadataPhase = .loading
        let deviceKey = device.deviceKey
        let request = UUID()
        libraryRequest = request
        let cached = force ? nil : (try? store?.cachedMetadataGeneration(deviceKey: deviceKey))
        let service = metadataService
        metadataTask = Task { [weak self] in
            do {
                let result = try await service.refreshIfChanged(device: device.source, cachedGeneration: cached)
                guard let self, self.libraryRequest == request, self.device?.sessionID == device.sessionID else { return }
                if let result {
                    try self.applyMetadata(result.snapshot, generation: result.generation, deviceKey: deviceKey)
                } else if let cached, try self.store?.cachedMetadataGeneration(deviceKey: deviceKey) == cached {
                    self.metadataLoadedForSession = true
                    self.metadataPhase = .ready
                } else {
                    self.metadataPhase = .idle
                    self.refreshMetadata(force: true)
                }
            } catch {
                guard let self, self.libraryRequest == request, self.device?.sessionID == device.sessionID else { return }
                await self.handleMetadataFailure(error, deviceKey: deviceKey)
            }
        }
    }

    private func applyMetadata(_ snapshot: PhotosLibrarySnapshot, generation: Int, deviceKey: String) throws {
        guard let store, device?.deviceKey == deviceKey else { return }
        libraryGeneration = generation
        metadataSnapshot = snapshot
        metadataLoadedForSession = true
        guard snapshot.schemaSupported else {
            metadataPhase = .unsupported("Проверка скриншотов и оригиналов недоступна для этой версии iOS.")
            return
        }
        let allEntries = try store.catalogDescendants(deviceKey: deviceKey, path: .root)
        let updates = MetadataMapper.apply(snapshot: snapshot, to: allEntries, metadataGeneration: generation)
        try store.updateCatalogMetadataBatch(deviceKey: deviceKey, entries: updates)
        currentEntries = try entriesForTable(store, deviceKey: deviceKey)
        metadataPhase = .ready
        ordinaryFolders = nil
        catalogRevision &+= 1
        rebuildPreview()
        refreshCopyStatuses()
    }

    private func handleMetadataFailure(_ error: Error, deviceKey: String) async {
        guard device?.deviceKey == deviceKey else { return }
        metadataSnapshot = nil
        metadataLoadedForSession = false
        if case MetadataServiceError.changedDuringCopy = error {
            metadataPhase = .failed("iPhone обновляет медиатеку. Не удалось подтвердить качество снимков. Повторите проверку позже.")
        } else if case DeviceSourceError.missing = error {
            metadataPhase = .unsupported("На телефоне не найдена база «Фото». Скриншоты и оригиналы не проверены.")
        } else if case MetadataServiceError.unavailable = error {
            metadataPhase = .unsupported("Метаданные «Фото» недоступны. Скриншоты и оригиналы не проверены.")
        } else {
            metadataPhase = .failed("Не удалось проверить метаданные: \(error)")
        }
    }

    // MARK: - Rows and preview

    var sortedEntries: [FileEntry] {
        let visible = currentEntries.filter { entry in
            if entry.trash == .recent && !settings.showRecentlyDeleted { return false }
            return true
        }
        return visible.sorted(by: sortComparator)
    }

    func sortComparator(_ lhs: FileEntry, _ rhs: FileEntry) -> Bool {
        let ascending = sort.direction == .ascending
        func ordered<T: Comparable>(_ left: T?, _ right: T?, _ fallback: @autoclosure () -> Bool) -> Bool {
            switch (left, right) {
            case (nil, nil): return fallback()
            case (nil, _): return false
            case (_, nil): return true
            case (let l?, let r?):
                if l == r { return fallback() }
                return ascending ? l < r : l > r
            }
        }
        switch sort.field {
        case .modified:
            return ordered(lhs.modified, rhs.modified, lhs.path < rhs.path)
        case .name:
            let result = lhs.name.localizedStandardCompare(rhs.name)
            if result == .orderedSame { return lhs.path < rhs.path }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        case .type:
            let result = lhs.type.localizedCaseInsensitiveCompare(rhs.type)
            if result == .orderedSame { return lhs.path < rhs.path }
            return ascending ? result == .orderedAscending : result == .orderedDescending
        case .size:
            return ordered(lhs.size, rhs.size, lhs.path < rhs.path)
        case .quality:
            let rank: (FileEntry) -> Int = { entry in
                switch entry.quality {
                case .original: return 0
                case .reduced: return 1
                case .unknown: return 2
                }
            }
            let left = rank(lhs), right = rank(rhs)
            if left == right { return lhs.path < rhs.path }
            return ascending ? left < right : left > right
        case .copyResult:
            let left = copyStatuses[lhs.path.storageKey]?.title ?? ""
            let right = copyStatuses[rhs.path.storageKey]?.title ?? ""
            if left == right { return lhs.path < rhs.path }
            return ascending ? left < right : left > right
        }
    }

    var includesLiveVideo: Bool { liveMode != .photo }

    var visibleEntries: [FileEntry] {
        let sorted = sortedEntries
        let base = sorted.filter { filter.includes($0, hideScreenshots: settings.hideScreenshots) }
        guard filter == .photos, includesLiveVideo else { return base }
        let groups = Set(base.compactMap { $0.category == .photo ? $0.relations.livePhotoGroupID : nil })
        guard !groups.isEmpty else { return base }
        return sorted.filter { entry in
            if filter.includes(entry, hideScreenshots: settings.hideScreenshots) { return true }
            return entry.category == .video
                && entry.relations.role == .video
                && entry.relations.livePhotoGroupID.map(groups.contains) == true
        }
    }

    var visibleCountText: String {
        let visible = visibleEntries.count
        let total = currentEntries.filter { $0.trash != .recent || settings.showRecentlyDeleted }.count
        return "Показано \(visible) из \(total)"
    }

    var hasReducedEntry: Bool {
        visibleEntries.contains { $0.quality == .reduced }
    }

    var hasUnknownScreenshot: Bool {
        filter == .screenshots
            ? currentEntries.contains { $0.screenshot == .unknown }
            : (settings.hideScreenshots && currentEntries.contains { $0.screenshot == .unknown })
    }

    func isChecked(_ entry: FileEntry) -> Bool {
        operationSelection.isChecked(entry)
    }

    func toggleChecked(_ entry: FileEntry) {
        operationSelection.setChecked(entry, !operationSelection.isChecked(entry))
        rebuildPreview()
    }

    func toggleHeaderCheckbox() {
        let visible = visibleEntries
        let allChecked = visible.filter { $0.trash != .recent }.allSatisfy { operationSelection.isChecked($0) }
        setVisibleChecks(!allChecked, entries: visible)
    }

    func checkAll() { setVisibleChecks(true, entries: visibleEntries) }
    func uncheckAll() { setVisibleChecks(false, entries: visibleEntries) }

    private func setVisibleChecks(_ checked: Bool, entries: [FileEntry]) {
        // visibleEntries уже учитывает фильтр, включая MOV от Live Photo.
        tableSelection.removeAll()
        if checked {
            operationSelection.checkAll(entries: entries, filter: .all, hideScreenshots: false)
        } else {
            operationSelection.uncheckAll(entries: entries, filter: .all, hideScreenshots: false)
        }
        rebuildPreview()
    }

    func setFilter(_ newFilter: TypeFilter) {
        filter = newFilter
        liveMode = settings.includeLiveVideo ? .paired : .photo
        operationSelection.filterChanged()
        tableSelection = []
        rebuildPreview()
    }

    func setSort(_ field: CatalogSortField) {
        sort = sort.toggled(for: field)
    }

    func updateTableSelection(_ keys: Set<String>) {
        tableSelection = keys
    }

    func clearTableSelection() {
        tableSelection.removeAll()
    }

    func setLiveMode(_ mode: LiveMode) {
        liveMode = mode
        tableSelection.formIntersection(visibleEntries.map(\.id))
        rebuildPreview()
    }

    var copyFolder: PathComponents { usesTreeChecks ? .root : currentFolder }

    var checkingCopyScope: Bool {
        let folder = copyFolder
        if folder.isRoot { return !loadingFolders.isEmpty || !pendingFolders.isEmpty }
        return foregroundRequests.keys.contains { $0 == folder || $0.isDescendant(of: folder) } || pendingFolders.contains {
            $0 == folder || $0.isDescendant(of: folder)
        }
    }

    var scopeHint: String {
        let folder = copyFolder.isRoot ? "DCIM" : copyFolder.name
        return "Отмеченные файлы из \(folder) и подпапок с текущим фильтром. Размер указан для исходников."
    }

    func rebuildPreview() {
        previewTask?.cancel()
        isPlanning = false
        guard let device, let store else {
            preview = CopyPreview()
            return
        }
        let path = copyFolder
        let scope: CopyScope = .folder(path)
        let configuration = previewConfiguration
        let selection = operationSelection
        let needTree = path != currentFolder || (!path.isRoot && folders.contains { $0.isDescendant(of: path) })
        let visible = currentEntries
        let target = destination
        let key = device.deviceKey
        let quick = !needTree && visible.count <= 64
        let initial = quick ? CopyPreview.make(visible, scope: scope, selection: selection, config: configuration) : nil
        preview = initial ?? CopyPreview()
        if quick && (target == nil || initial?.isEmpty == true) {
            previewTask = nil
            return
        }
        isPlanning = true
        previewTask = Task { [weak self] in
            do {
                let result = try await CopyPreview.calculate(initial: initial, entries: visible, tree: needTree ? path : nil,
                    scope: scope, selection: selection, config: configuration, store: store, key: key, target: target)
                try Task.checkCancellation()
                self?.preview = result
                self?.isPlanning = false
            } catch {
                guard !Task.isCancelled else { return }
                self?.preview = CopyPreview()
                self?.isPlanning = false
                self?.refreshError = "Не удалось рассчитать объём копирования."
            }
        }
    }

    var previewConfiguration: JobConfiguration {
        var configuration = settings.jobConfiguration
        configuration.filter = filter
        configuration.liveMode = liveMode
        configuration.includeLiveVideo = includesLiveVideo
        configuration.makeJPEG = settings.makeJPEG
        configuration.keepHEIC = settings.makeJPEG && settings.keepHEIC
        configuration.groupBursts = settings.groupBursts
        configuration.hideScreenshots = settings.hideScreenshots
        configuration.showRecentlyDeleted = settings.showRecentlyDeleted
        return configuration
    }

    let copyButtonTitle = "Скопировать"

    var copyButtonEnabled: Bool {
        !isPlanning && !checkingCopyScope && !preview.isEmpty && !isPreparingCopy && !(jobProgress?.state.isActive ?? false) && pausedJob == nil
    }

    // MARK: - Settings

    func saveSettings() {
        if !settings.makeJPEG { settings.keepHEIC = false }
        if settingsStore.load().includeLiveVideo != settings.includeLiveVideo {
            liveMode = settings.includeLiveVideo ? .paired : .photo
        }
        settingsStore.save(settings)
        rebuildPreview()
    }

    func resetSettings() {
        settings = AppSettings()
        saveSettings()
    }

    // MARK: - Destination

    func chooseDestination(completion: ((DestinationLocation?) -> Void)? = nil) {
        guard !isPromptingForDestination else { return }
        isPromptingForDestination = true
        let panel = NSOpenPanel()
        panel.title = "Выберите папку для копий"
        panel.prompt = "Выбрать папку"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.directoryURL = destination?.url
        let response = panel.runModal()
        isPromptingForDestination = false
        guard response == .OK, let url = panel.url else {
            completion?(nil)
            return
        }
        do {
            let bookmark = try DestinationInspector.makeBookmark(for: url)
            let inspected = try DestinationInspector.inspect(
                url: url,
                destinationID: UUID().uuidString,
                bookmark: bookmark
            )
            destination = inspected
            settings.destinationBookmark = bookmark
            settings.destinationID = inspected.destinationID
            if let store {
                try store.saveDestination(inspected.record)
            }
            saveSettings()
            refreshCopyStatuses()
            rebuildPreview()
            completion?(inspected)
        } catch {
            alert = AlertPayload(
                title: "Папка недоступна",
                message: "\(error)"
            )
            completion?(nil)
        }
    }

    private func restoreDestination() {
        guard let bookmark = settings.destinationBookmark else { return }
        do {
            let (url, stale) = try DestinationInspector.resolveBookmark(bookmark)
            let accessed = url.startAccessingSecurityScopedResource()
            defer { if accessed { url.stopAccessingSecurityScopedResource() } }
            let inspected = try DestinationInspector.inspect(
                url: url,
                destinationID: settings.destinationID ?? UUID().uuidString,
                bookmark: stale ? try DestinationInspector.makeBookmark(for: url) : bookmark
            )
            destination = inspected
            if stale, let newBookmark = inspected.bookmark {
                settings.destinationBookmark = newBookmark
                settingsStore.save(settings)
            }
        } catch {
            destination = nil
        }
    }

    func changeDestination() {
        chooseDestination()
    }

    func refreshCopyStatuses() {
        statusTask?.cancel()
        jpegEvidence = [:]
        changedTargets = []
        unavailableDestination = false
        guard let store, let device, let destination else {
            copyStatuses = [:]
            return
        }
        let entries = currentEntries
        copyStatuses = [:]
        statusTask = Task { [weak self] in
            let result = await DestinationStatuses.scan(store: store, key: device.deviceKey,
                                                        destination: destination, entries: entries)
            guard !Task.isCancelled, let self, self.device?.sessionID == device.sessionID else { return }
            self.unavailableDestination = result.unavailable
            self.changedTargets = result.changed
            self.jpegEvidence = result.jpeg
            self.copyStatuses = result.statuses
        }
    }

    /// Экспорт JPEG разрешает просмотр, но не удаление оригинала.
    func previewStatus(for entry: FileEntry) -> CopyVerification? {
        if case .jpeg = copyStatuses[entry.id], let record = jpegEvidence[entry.id] {
            return .matches(record)
        }
        return copyStatuses[entry.id]
    }

    func copyStatusTitle(_ entry: FileEntry) -> String {
        guard destination != nil else { return "" }
        if unavailableDestination { return "Диск недоступен" }
        if changedTargets.contains(entry.id) { return "Копия изменена" }
        guard let status = copyStatuses[entry.path.storageKey] else { return "" }
        switch status {
        case .matches(let record):
            return "Скопировано " + DateFormatter.localizedString(from: record.verifiedAt, dateStyle: .short, timeStyle: .short)
        case .jpeg: return "JPEG"
        case .missing: return "Нет в папке"
        case .conflict: return "Конфликт имён"
        case .modified: return "Источник изменён"
        }
    }

    // MARK: - Help and GitHub

    func openHelp(_ context: HelpContext = .general) {
        helpContext = context
    }

    func previewSelection() {
        guard phonePreview == nil, !showSettings, helpContext == nil, !showResults else { return }
        let selected = currentEntries.filter { tableSelection.contains($0.path.storageKey) }
        guard !selected.isEmpty else {
            phonePreview = PhonePhotoPreview(content: .notice(
                "Файл не выбран", "Выберите строку и нажмите Enter или дважды щёлкните по ней."
            ))
            return
        }
        previewTask?.cancel()
        let selection = tableSelection
        let sessionID = device?.sessionID
        let location = destination
        let copies = selected.compactMap {
            VerifiedLocalCopy(entry: $0, deviceKey: device?.deviceKey,
                              destination: location, status: previewStatus(for: $0))
        }
        previewTask = Task { [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                var urls: [URL] = []
                for copy in copies {
                    if Task.isCancelled { break }
                    if let url = try? copy.verifiedURL() { urls.append(url) }
                }
                return urls
            }
            let urls = await withTaskCancellationHandler {
                await worker.value
            } onCancel: { worker.cancel() }
            guard !Task.isCancelled, let self, self.tableSelection == selection,
                  self.device?.sessionID == sessionID, self.destination == location else { return }
            guard !self.showSettings, self.helpContext == nil, !self.showResults, self.alert == nil else { return }
            if !urls.isEmpty {
                self.quickLookPreviewer.show(urls: urls)
            } else if selected.count == 1, let entry = selected.first, let device = self.device,
                      entry.category == .photo || entry.category == .video {
                self.phonePreview = PhonePhotoPreview(content: entry.category == .video
                    ? .video(entry, device.source) : .photo(entry, device.source))
            } else {
                let message = selected.count > 1
                    ? "Для просмотра с iPhone выделите одно фото или видео. Для просмотра нескольких файлов сначала скопируйте их на Mac."
                    : "Для просмотра этого файла сначала скопируйте его на Mac."
                self.phonePreview = PhonePhotoPreview(content: .notice("Нет проверенной копии", message))
            }
        }
    }

    func toggleSelectedChecked() {
        let selected = currentEntries.filter { tableSelection.contains($0.path.storageKey) }
        for entry in selected {
            operationSelection.setChecked(entry, !operationSelection.isChecked(entry))
        }
        rebuildPreview()
    }

    func openGitHub() {
        if let repositoryURL {
            NSWorkspace.shared.open(repositoryURL)
        } else {
            helpContext = .githubUnavailable
        }
    }

    func openResultInFinder() {
        guard let destination = resultDestination, (try? DestinationInspector.verify(destination)) != nil else { return }
        NSWorkspace.shared.open(destination.url)
    }
}

// MARK: - Preview helpers

extension AppModel.CopyPreview {
    var summaryText: String {
        var parts: [String] = []
        if newFiles > 0 {
            parts.append("\(newFiles) новых")
        }
        if skipped > 0 {
            parts.append("\(skipped) уже есть")
        }
        if conflicts > 0 {
            parts.append("\(conflicts) конфликтов")
        }
        if bytes > 0 {
            parts.append(ByteCount.string(bytes))
        }
        if plan.jpegCount > 0 {
            parts.append("\(plan.jpegCount) JPEG")
        }
        return parts.joined(separator: " · ")
    }
}
