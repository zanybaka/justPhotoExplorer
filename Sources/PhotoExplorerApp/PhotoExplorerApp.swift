import SwiftUI
import AppKit
import PhotoExplorerCore

enum WindowAppearance: String, CaseIterable {
    case system, light, dark

    static let storageKey = "windowAppearance"

    var title: String {
        switch self {
        case .system: return "Как в macOS"
        case .light: return "Светлая"
        case .dark: return "Тёмная"
        }
    }

    var scheme: ColorScheme? {
        switch self {
        case .system: return nil
        case .light: return .light
        case .dark: return .dark
        }
    }
}

@main
@MainActor
struct PhotoExplorerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()
    @AppStorage(WindowAppearance.storageKey) private var appearance = WindowAppearance.system

    var body: some Scene {
        Window("justPhotoExplorer", id: "main") {
            MainWindowView(model: model)
                .preferredColorScheme(appearance.scheme)
                .frame(minWidth: 640, minHeight: 480)
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1128, height: 704)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(replacing: .appSettings) {
                Button("Настройки…") { model.showSettings = true }
                    .keyboardShortcut(",", modifiers: .command)
                    .disabled(model.showSettings || model.showResults || model.helpContext != nil)
            }
            CommandGroup(replacing: .help) {
                Button("Справка") {
                    model.openHelp(model.connectionPhase.showsBrowser ? .selection : .connection)
                }
                .keyboardShortcut("?", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                Menu("Тема") {
                    Picker("Тема", selection: $appearance) {
                        ForEach(WindowAppearance.allCases, id: \.self) { theme in
                            Text(theme.title).tag(theme)
                        }
                    }
                    .pickerStyle(.inline)
                }
                Divider()
                Button("Обновить папку") {
                    model.refreshCurrentFolder()
                }
                .keyboardShortcut("r", modifiers: .command)
                .disabled(model.device == nil)
                Button("Обновить метаданные") {
                    model.refreshMetadata(force: true)
                }
                .disabled(model.device == nil)
                Divider()
                Button("Быстрый просмотр") {
                    model.previewSelection()
                }
                .disabled(model.device == nil)
                Button("Отметить или снять") {
                    model.toggleSelectedChecked()
                }
                .keyboardShortcut("d", modifiers: .command)
                .disabled(model.device == nil)
                Divider()
                Button("Проверить подключение") {
                    model.refreshConnection()
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])
                .disabled(!model.connectionPhase.canRefresh)
                Divider()
                ForEach(TypeFilter.allCases, id: \.self) { filter in
                    Button(filter.title) {
                        model.setFilter(filter)
                    }
                }
                Divider()
                ForEach(CatalogSortField.allCases, id: \.self) { field in
                    Button("Сортировать по: \(field.title)") {
                        model.setSort(field)
                    }
                }
                Divider()
                Toggle("Показывать недавно удалённые", isOn: Binding(
                    get: { model.settings.showRecentlyDeleted },
                    set: { value in
                        model.settings.showRecentlyDeleted = value
                        model.clearTableSelection()
                        model.saveSettings()
                    }
                ))
                Toggle("Компактные строки", isOn: Binding(
                    get: { model.settings.compactRows },
                    set: { value in
                        model.settings.compactRows = value
                        model.saveSettings()
                    }
                ))
            }
            CommandGroup(after: .pasteboard) {
                Divider()
                Button("Снять отметки") { model.changeVisibleMarks(clear: true) }
                    .disabled(model.device == nil)
                Button("Отметить все") { model.changeVisibleMarks(clear: false) }
                    .disabled(model.device == nil)
                Button("Снять выделение строк") { model.clearTableSelection() }
                    .disabled(model.tableSelection.isEmpty)
            }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }
}
