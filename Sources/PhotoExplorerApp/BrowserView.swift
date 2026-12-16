import AppKit
import SwiftUI
import PhotoExplorerCore

struct MainWindowView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @State private var layout = UKFrame.State()
    @State private var resumeJob: JobRecord?
    private let metrics = UKFrame.MacMetrics()

    private var connected: Bool { model.connectionPhase.showsBrowser && model.device != nil }

    var body: some View {
        let skin = PhotoTheme.frame(for: colorScheme)
        let rows = connected ? model.visibleEntries : []
        Group {
            if let skin {
                skin.macWindow(state: $layout, metrics: metrics) {
                    SidebarView(model: model, skin: skin, metrics: metrics)
                } header: {
                    header(skin, rows: rows)
                } footer: {
                    PhotoFooter(model: model, skin: skin, metrics: metrics, rows: rows)
                } content: {
                    content(rows: rows)
                }
            } else {
                fallback(rows: rows)
            }
        }
        .background(WindowChrome())
        .sheet(item: $model.phonePreview) { request in
            PhonePreviewSheet(request: request)
        }
        .sheet(isPresented: $model.showSettings) {
            SettingsView(model: model)
        }
        .sheet(item: $model.helpContext) { context in
            HelpView(context: context, folderName: connected ? model.folderLabel : nil)
        }
        .sheet(isPresented: $model.showResults) {
            ResultsView(model: model)
        }
        .sheet(item: $resumeJob) { job in
            if let progress = model.pausedProgress {
                PhotoResumeDialog(model: model, metrics: metrics, job: job, progress: progress)
            }
        }
        .onChange(of: connected, initial: true) { _, isReady in
            resumeJob = nil
            guard isReady, let job = model.pausedJob, job.deviceKey == model.device?.deviceKey,
                  !model.showSettings, !model.showResults, model.helpContext == nil, model.alert == nil else { return }
            resumeJob = job
        }
        .alert(item: $model.alert) { payload in
            if let destructive = payload.destructiveTitle {
                return Alert(
                    title: Text(payload.title), message: Text(payload.message),
                    primaryButton: .destructive(Text(destructive)) { payload.action?() },
                    secondaryButton: .cancel(Text("Отмена"))
                )
            }
            return Alert(
                title: Text(payload.title), message: Text(payload.message),
                dismissButton: .default(Text("Понятно")) { payload.action?() }
            )
        }
    }

    private func header(_ skin: UKFrame, rows: [FileEntry]) -> some View {
        let marked = rows.contains(where: model.isChecked)
        let total = model.currentEntries.count { $0.trash != .recent || model.settings.showRecentlyDeleted }
        return skin.macToolbar(
            title: connected ? model.folderLabel : "Фотографии с iPhone",
            subtitle: connected ? "Показано \(rows.count) из \(total)" : nil,
            filterTitle: "Типы файлов",
            filters: connected ? TypeFilter.allCases.map { .init($0, title: $0.title) } : [],
            selection: Binding(get: { model.filter }, set: model.setFilter),
            clearTitle: rows.isEmpty ? nil : (marked ? "Снять отметки" : "Отметить все"),
            canClear: marked || rows.contains { $0.trash != .recent },
            clear: { model.changeVisibleMarks(clear: marked) },
            metrics: metrics
        ) {
            ToolbarActions(model: model, skin: skin)
        }
    }

    @ViewBuilder private func content(rows: [FileEntry]) -> some View {
        if connected {
            BrowserView(model: model, isEmpty: rows.isEmpty)
        } else {
            ConnectionView(model: model)
        }
    }

    private func fallback(rows: [FileEntry]) -> some View {
        HStack(spacing: 0) {
            if layout.visible(.sidebar) {
                SidebarView(model: model, skin: nil, metrics: metrics)
                    .padding(.top, metrics.actionSize)
                    .frame(width: metrics.sidebarWidth)
                Divider()
            }
            VStack(spacing: 0) {
                HStack {
                    Button("Боковая панель", systemImage: "sidebar.left") {
                        layout.toggle(.sidebar)
                        layout.pin()
                    }
                    .keyboardShortcut("s", modifiers: [.control, .command])
                    .labelStyle(.iconOnly)
                    Text(connected ? model.folderLabel : "Фотографии с iPhone").font(.headline)
                    Spacer()
                    if connected {
                        Picker("Тип", selection: Binding(get: { model.filter }, set: model.setFilter)) {
                            ForEach(TypeFilter.allCases, id: \.self) { Text($0.title).tag($0) }
                        }.labelsHidden().fixedSize()
                    }
                    ToolbarActions(model: model, skin: nil).labelStyle(.iconOnly)
                }
                .padding()
                content(rows: rows)
                Divider()
                PhotoFooter(model: model, skin: nil, metrics: metrics, rows: rows)
            }
        }
        .padding(.top, layout.visible(.sidebar) ? 0 : metrics.actionSize)
        .ignoresSafeArea()
    }
}

private struct WindowChrome: NSViewRepresentable {
    final class Host: NSView {
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            guard let window else { return }
            window.styleMask.insert(.fullSizeContentView)
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.titlebarSeparatorStyle = .none
        }
    }

    func makeNSView(context: Context) -> Host { Host() }
    func updateNSView(_ view: Host, context: Context) {}
}

private struct ToolbarActions: View {
    @ObservedObject var model: AppModel
    let skin: UKFrame?
    @Environment(\.openURL) private var openURL
    @FocusState private var helpFocused: Bool
    @State private var openedHelp = false

    private var projectLabel: String {
        model.repositoryURL == nil ? "Проект на GitHub. Ссылка пока недоступна" : "Проект на GitHub"
    }

    private func openHelp() {
        openedHelp = true
        model.openHelp(model.connectionPhase.showsBrowser ? .selection : .connection)
    }

    private func refresh() {
        model.refreshCurrentFolder()
    }

    var body: some View {
        Button("Справка", systemImage: "questionmark", action: openHelp)
            .modifier(RoundButtonStyle(skin: skin))
            .focused($helpFocused)
            .help(model.connectionPhase.showsBrowser ? "Справка по фильтру и выбору" : "Помощь с подключением")
            .onChange(of: model.helpContext) { _, current in
                if current == nil && openedHelp {
                    openedHelp = false
                    helpFocused = true
                }
            }
        Button("Обновить", systemImage: "arrow.clockwise", action: refresh)
            .disabled(!model.connectionPhase.showsBrowser)
            .modifier(RoundButtonStyle(skin: skin))
            .help("Обновить (⌘R)")
        Button {
            if let url = model.repositoryURL { openURL(url) }
        } label: {
            Label {
                Text(projectLabel)
            } icon: {
                if let image = PhotoTheme.github {
                    Image(nsImage: image).resizable().scaledToFit()
                        .frame(width: 17, height: 17)
                } else {
                    Image(systemName: "link")
                }
            }
            .frame(width: 30, height: 30)
        }
        .modifier(RoundButtonStyle(skin: skin, side: 30))
        .disabled(model.repositoryURL == nil)
        .help(projectLabel)
        .accessibilityLabel(projectLabel)
    }
}

private struct BrowserView: View {
    @ObservedObject var model: AppModel
    let isEmpty: Bool

    var body: some View {
        FileTableView(model: model)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .overlay {
                if isEmpty {
                    VStack(spacing: 10) {
                        if model.isRefreshing || model.checkingCopyScope || model.metadataPhase.isLoading {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "folder").font(.largeTitle).accessibilityHidden(true)
                        }
                        Text(emptyTitle).font(.headline)
                        if !model.currentEntries.isEmpty && model.filter != .all {
                            Button("Показать все типы") { model.setFilter(.all) }
                        }
                    }
                    .multilineTextAlignment(.center)
                    .padding()
                }
            }
    }

    private var emptyTitle: String {
        if model.isRefreshing || model.checkingCopyScope { return "Обновляем папку" }
        if model.refreshError != nil { return "Не удалось получить список файлов" }
        if model.currentEntries.isEmpty { return "Папка пуста" }
        if model.filter == .screenshots && model.hasUnknownScreenshot {
            return model.metadataPhase.isLoading ? "Определяем скриншоты" : "Нет подтверждённых скриншотов"
        }
        return "Нет файлов этого типа"
    }
}

private struct SidebarView: View {
    @ObservedObject var model: AppModel
    let skin: UKFrame?
    let metrics: UKFrame.MacMetrics
    @FocusState private var settingsFocused: Bool

    private var muted: Color { skin?.design.color("text-muted") ?? .secondary }
    private var connected: Bool { model.connectionPhase.showsBrowser && model.device != nil }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            deviceMenu.padding(.top, metrics.sidebarInset)
            if connected {
                FolderTreeView(model: model)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                Text("Папки").font(.system(size: metrics.secondarySize, weight: .semibold))
                    .foregroundStyle(muted)
                    .padding(.horizontal, metrics.inset)
                    .padding(.top, metrics.deviceGap)
                Spacer()
            }
            Button {
                model.showSettings = true
            } label: {
                HStack {
                    Label("Настройки", systemImage: "gearshape")
                    Spacer()
                    Text("⌘ ,").foregroundStyle(muted).accessibilityHidden(true)
                }
                .font(.system(size: metrics.fileNameSize))
                .frame(minHeight: metrics.actionSize)
                .contentShape(Rectangle())
            }
            .photoInline(.row)
            .focused($settingsFocused)
            .onChange(of: model.showSettings) { _, showing in
                if !showing { settingsFocused = true }
            }
            .padding(.horizontal, metrics.inset - metrics.gap)
            .padding(.vertical, metrics.sidebarTop)
        }
    }

    private var deviceStatus: String {
        model.isRefreshing ? "Обновляется" : model.isProbingFolders ? "Считаем объём" : "Подключён по USB"
    }

    private var deviceMenu: some View {
        var items: [PhotoMenuItem] = []
        if case .multiple(let devices) = model.connectionPhase {
            items = devices.map { device in
                PhotoMenuItem(title: device.label) { model.selectDevice(device) }
            }
            items.append(PhotoMenuItem(title: ""))
        }
        items.append(PhotoMenuItem(title: "Проверить подключение",
                                   action: model.connectionPhase.canRefresh ? { model.refreshConnection() } : nil))
        items.append(PhotoMenuItem(title: "Помощь с подключением") { model.openHelp(.connection) })
        return PhotoMenu(items: items, kind: .area) {
            HStack(spacing: 0) {
                PhoneIcon(height: metrics.deviceHeight)
                    .opacity(connected ? 1 : 0.55)
                    .padding(.trailing, metrics.gap)
                VStack(alignment: .leading, spacing: metrics.compactGap) {
                    Text(connected ? model.device?.identity.displayName ?? "iPhone" : model.connectionPhase.status)
                        .font(.system(size: metrics.deviceNameSize, weight: .semibold))
                        .foregroundStyle(connected ? skin?.design.color("text") ?? .primary : muted)
                        .lineLimit(1)
                    if connected {
                        HStack(spacing: metrics.compactGap) {
                            Circle().fill(skin?.design.color("success") ?? .primary)
                                .frame(width: metrics.statusDot, height: metrics.statusDot)
                                .accessibilityHidden(true)
                            Text(deviceStatus)
                                .font(.system(size: metrics.secondarySize))
                                .foregroundStyle(muted)
                                .lineLimit(1)
                        }
                    }
                }
                .minimumScaleFactor(0.9)
                .frame(maxWidth: .infinity, alignment: .leading)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: metrics.secondarySize, weight: .medium))
                    .foregroundStyle(muted)
                    .frame(width: metrics.folderIconSize)
                    .accessibilityHidden(true)
            }
            .accessibilityElement(children: .ignore)
            .padding(.leading, metrics.inset - metrics.gap)
            .padding(.trailing, metrics.compactGap)
            .padding(.vertical, metrics.compactGap)
            .contentShape(Rectangle())
        }
        .padding(.leading, metrics.gap)
        .padding(.trailing, metrics.gap - metrics.compactGap)
        .accessibilityLabel("Подключение iPhone")
        .accessibilityValue(connected ? "\(model.device?.identity.displayName ?? "iPhone"), \(deviceStatus)" : model.connectionPhase.status)
        .disabled(model.jobProgress?.state.isActive == true)
        .help("Подключение iPhone")
    }
}

extension AppModel {
    var folderLabel: String { currentFolder.isRoot ? "DCIM" : currentFolder.name }

    func changeVisibleMarks(clear: Bool) {
        if clear { uncheckAll() } else { checkAll() }
    }
}
