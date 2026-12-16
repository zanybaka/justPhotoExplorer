import SwiftUI
import PhotoExplorerCore

struct SettingsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @AppStorage(WindowAppearance.storageKey) private var savedTheme = WindowAppearance.system
    @State private var draftTheme = WindowAppearance.system
    @State private var draft = AppSettings()
    @State private var showEmptyFolders = false
    @State private var showsHistory = false
    @State private var entryFocus = Command.theme
    @FocusState private var focusedCommand: Command?

    private enum Command: Hashable { case theme, compact, live, bursts, destination, history }

    private var appearance: PhotoDialogAppearance { PhotoDialogAppearance(colorScheme) }
    private var metrics: UKFrame.MacMetrics { appearance.metrics }

    var body: some View {
        ZStack {
            if showsHistory {
                DatabaseHistoryView(model: model) {
                    entryFocus = .history
                    showsHistory = false
                }
            } else {
                ScrollViewReader { proxy in
                    form.onChange(of: focusedCommand) { _, command in
                        // macOS пропускает целиком скрытые кнопки при следующем Tab.
                        switch command {
                        case .theme, .compact:
                            proxy.scrollTo(Command.theme, anchor: .top)
                        case .live, .bursts, .destination, .history:
                            proxy.scrollTo(Command.history, anchor: .bottom)
                        case nil: break
                        }
                    }
                }
            }
        }
        .onAppear {
            draftTheme = savedTheme
            draft = model.settings
            showEmptyFolders = model.showEmptyFolders
        }
        .onChange(of: savedTheme) { _, value in draftTheme = value }
    }

    private var form: some View {
        appearance.dialog("Настройки") {
            appearance.group {
                menu("Тема", $draftTheme, WindowAppearance.allCases) { $0.title }
                    .focused($focusedCommand, equals: .theme)
                    .id(Command.theme)
                menu("При запуске", $draft.initialFilter, TypeFilter.allCases) { $0.title }
                menu("Сортировка", $draft.sort.field, CatalogSortField.allCases) {
                    $0 == .modified ? "По дате изменения" : $0.title
                }
                menu("Порядок", $draft.sort.direction, [.ascending, .descending]) {
                    $0 == .ascending ? "По возрастанию" : "По убыванию"
                }
                check("Компактные строки", $draft.compactRows)
                    .focused($focusedCommand, equals: .compact)
                    .help("Скрывает миниатюры в таблице.")
                check("Скрывать скриншоты в «Фото»", $draft.hideScreenshots)
                check("Показывать недавно удалённые", $draft.showRecentlyDeleted)
                check("Показывать пустые папки", $showEmptyFolders)
                    .help("Приложение проверяет пустые папки в фоне. Служебные папки с точкой в имени скрыты.")
            }
            appearance.group {
                check("Создавать JPEG из HEIC", $draft.makeJPEG, note: jpegNote)
                if draft.makeJPEG {
                    check("Также сохранять оригинал HEIC", $draft.keepHEIC, nested: true)
                }
                check("Копировать видео Live Photo", $draft.includeLiveVideo,
                      note: draft.includeLiveVideo
                        ? "В «Фото» к снимку добавится отмеченный MOV"
                        : "В «Фото» скопируется только снимок")
                    .focused($focusedCommand, equals: .live)
                    .help("В «Все» снимок и MOV выбираются отдельно. В «Видео» можно взять только MOV.")
                check("Группировать серии снимков", $draft.groupBursts,
                      note: draft.groupBursts
                        ? "Для каждой серии создаётся своя подпапка"
                        : "Кадры серии остаются рядом с другими фото")
                    .focused($focusedCommand, equals: .bursts)
                    .help("Серийная съёмка даёт несколько отдельных фотографий. Вы сами отмечаете нужные кадры.")
                destinationRow
                    .focused($focusedCommand, equals: .destination)
                HStack(spacing: metrics.gap) {
                    Text("История на Mac").padding(.leading, metrics.gap)
                    Spacer(minLength: 0)
                    Button {
                        model.historySelected = []
                        focusedCommand = nil
                        showsHistory = true
                    } label: {
                        Text("Размер и очистка…")
                            .foregroundStyle(appearance.accent)
                            .frame(minHeight: metrics.dialogRowHeight)
                            .contentShape(Rectangle())
                    }
                    .photoInline(.row)
                    .focused($focusedCommand, equals: .history)
                }
                .id(Command.history)
            }
        } actions: {
            appearance.button("Отменить", .secondary, action: close)
                .keyboardShortcut(.cancelAction)
            appearance.button("Готово", .primary, action: apply)
                .keyboardShortcut(.defaultAction)
        }
        .defaultFocus($focusedCommand, entryFocus)
        .task {
            // После замены содержимого листа новые кнопки попадают в цепочку Tab на следующем проходе.
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedCommand = entryFocus
        }
        .onChange(of: draft.makeJPEG) { _, makesJPEG in
            if !makesJPEG { draft.keepHEIC = false }
        }
    }

    private var jpegNote: String {
        guard draft.makeJPEG else { return "На диск попадут оригиналы HEIC" }
        return draft.keepHEIC ? "На диск попадут JPEG и оригиналы HEIC" : "На диск попадут только JPEG"
    }

    private var destinationRow: some View {
        let folder = model.destination.map { appearance.shortPath($0.url) } ?? "Выбрать папку…"
        return SettingsMenu(title: "Копировать в", value: folder, appearance: appearance, items: [
            PhotoMenuItem(title: "Выбрать папку…") { model.chooseDestination() },
            PhotoMenuItem(title: "Папка сохраняется сразу после выбора.")
        ])
        .accessibilityLabel("Папка для копирования")
        .accessibilityValue(model.destination?.url.path ?? "Папка не выбрана")
        .accessibilityHint("Папка сохраняется сразу после выбора.")
        .help("Папка сохраняется сразу после выбора.")
        .disabled(model.isPreparingCopy || model.jobProgress?.state.isActive == true || model.activeJob != nil)
    }

    private func menu<Value: Hashable>(
        _ title: String, _ value: Binding<Value>, _ choices: [Value], label: @escaping (Value) -> String
    ) -> some View {
        let items = choices.map { choice in
            PhotoMenuItem(title: label(choice), checked: value.wrappedValue == choice) {
                value.wrappedValue = choice
            }
        }
        return SettingsMenu(title: title, value: label(value.wrappedValue), appearance: appearance, items: items)
    }

    private func check(
        _ title: String, _ value: Binding<Bool>, note: String? = nil, nested: Bool = false
    ) -> some View {
        Button {
            value.wrappedValue.toggle()
        } label: {
            HStack(spacing: metrics.gap) {
                VStack(alignment: .leading, spacing: metrics.segmentPadding) {
                    Text(title)
                    if let note {
                        Text(note).font(.system(size: metrics.secondarySize)).foregroundStyle(appearance.muted)
                    }
                }
                .padding(.leading, nested ? metrics.tableInset : 0)
                Spacer(minLength: 0)
                // Фокус принадлежит строке. Вложенный Toggle рисовал второй системный контур.
                Image(systemName: value.wrappedValue ? "checkmark.square.fill" : "square")
                    .font(.system(size: metrics.fileNameSize, weight: .medium))
                    .imageScale(.large)
                    .foregroundStyle(value.wrappedValue ? appearance.accent : appearance.muted)
                    .accessibilityHidden(true)
            }
            .frame(minHeight: note == nil ? metrics.dialogRowHeight : metrics.dialogDetailHeight)
            .contentShape(Rectangle())
        }
        .photoInline(.row)
        .accessibilityRepresentation {
            Toggle(title, isOn: value).toggleStyle(.checkbox).accessibilityHint(note ?? "")
        }
    }

    private func apply() {
        draft.destinationBookmark = model.settings.destinationBookmark
        draft.destinationID = model.settings.destinationID
        model.settings = draft
        if model.showEmptyFolders != showEmptyFolders { model.showEmptyFolders = showEmptyFolders }
        model.saveSettings()
        savedTheme = draftTheme
        close()
    }

    private func close() {
        model.showSettings = false
        dismiss()
    }
}
