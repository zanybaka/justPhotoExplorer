import SwiftUI
import PhotoExplorerCore

private extension DeviceDatabaseStats {
    var isBusy: Bool { hasActiveJob || hasActiveDeletion }
}

struct DatabaseHistoryView: View {
    @ObservedObject var model: AppModel
    let goBack: () -> Void

    @Environment(\.colorScheme) private var colorScheme
    @State private var clearTargets: Set<String>?
    @State private var returnFocus: ClearCommand = .back
    @State private var notice: AppModel.AlertPayload?
    @FocusState private var focusedCommand: ClearCommand?

    private enum ClearCommand: Hashable { case all, selected, back }
    private var appearance: PhotoDialogAppearance { PhotoDialogAppearance(colorScheme) }
    private var metrics: UKFrame.MacMetrics { appearance.metrics }

    var body: some View {
        ZStack {
            if model.showHistoryClearConfirmation {
                HistoryClearConfirmation(model: model, targets: clearTargets) { result in
                    model.showHistoryClearConfirmation = false
                    notice = result
                }
            } else {
                history
            }
        }
        .onAppear {
            if model.store != nil { model.loadHistoryStats() }
        }
        .task {
            await Task.yield()
            guard !Task.isCancelled else { return }
            focusedCommand = .back
        }
        .onChange(of: model.showHistoryClearConfirmation) { _, confirming in
            if !confirming { focusedCommand = returnFocus }
        }
        .onChange(of: model.historyStats) { _, value in
            if let value {
                model.historySelected.formIntersection(value.devices.filter { !$0.isBusy }.map(\.deviceKey))
            }
        }
        .alert(item: $notice) { notice in
            Alert(title: Text(notice.title), message: Text(notice.message), dismissButton: .default(Text("Готово")))
        }
    }

    private var history: some View {
        appearance.dialog("История на Mac", width: metrics.dialogHistoryWidth) {
            if let stats = model.historyStats {
                summary(stats)
                appearance.group {
                    if stats.devices.isEmpty {
                        Text("История пока пуста.")
                    } else {
                        historyHeader
                        ForEach(stats.devices) { device in
                            historyRow(device)
                        }
                    }
                }
            } else if model.store != nil {
                ProgressView("Считаем размер истории…")
                    .controlSize(.small)
            } else {
                Text("История недоступна.")
                    .foregroundStyle(appearance.muted)
            }
            Text("В базе хранится история копирования. Размер по телефонам примерный. Очистка истории сохранит все фото и видео.")
                .foregroundStyle(appearance.muted)
                .lineSpacing(metrics.compactGap)
            HStack(spacing: metrics.gap) {
                Button("Обновить") { model.loadHistoryStats() }
                Button("Считать заново") { model.recalculateHistoryWeights() }
            }
            .photoInline(.link)
            .font(.system(size: metrics.secondarySize))
            .disabled(model.store == nil)
        } actions: {
            appearance.button("Очистить всё…", .destructive) {
                askToClear(Set(model.historyStats?.devices.map(\.deviceKey) ?? []), returningTo: .all)
            }
            .focused($focusedCommand, equals: .all)
            .disabled(model.historyStats?.devices.isEmpty ?? true)
            appearance.button("Очистить выбранные…", .destructive) {
                askToClear(model.historySelected, returningTo: .selected)
            }
            .focused($focusedCommand, equals: .selected)
            .disabled(model.historySelected.isEmpty)
            appearance.button("Назад", .primary, action: goBack)
                .focused($focusedCommand, equals: .back)
                .keyboardShortcut(.cancelAction)
        }
        .defaultFocus($focusedCommand, .back)
    }

    private func askToClear(_ keys: Set<String>, returningTo command: ClearCommand) {
        guard !keys.isEmpty else { return }
        clearTargets = keys
        returnFocus = command
        model.showHistoryClearConfirmation = true
    }

    private func summary(_ stats: DatabaseStats) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: metrics.gap) {
                metric(ByteCount.string(stats.fileBytes), "На Mac")
                    .help("Занято страницами базы: \(ByteCount.string(stats.usedPageBytes)).")
                metric(number(stats.devices.count), "Телефонов")
                metric(number(stats.totalCatalog), "Файлов")
                metric(number(stats.totalCopies), "Копий")
            }
            VStack(alignment: .leading, spacing: metrics.gap) {
                metric(ByteCount.string(stats.fileBytes), "На Mac")
                metric(number(stats.devices.count), "Телефонов")
                metric(number(stats.totalCatalog), "Файлов")
                metric(number(stats.totalCopies), "Копий")
            }
        }
    }

    private func metric(_ value: String, _ label: String) -> some View {
        VStack(spacing: metrics.segmentPadding) {
            Text(value).font(.system(size: metrics.dialogSummarySize, weight: .bold))
            Text(label).font(.system(size: metrics.secondarySize)).foregroundStyle(appearance.muted)
        }
        .frame(maxWidth: .infinity)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .combine)
    }

    private var historyHeader: some View {
        HStack(spacing: metrics.gap) {
            Text("Последнее подключение").padding(.leading, metrics.folderIconSize + metrics.gap)
            Spacer(minLength: 0)
            columns(files: "Файлы", copies: "Копии", size: "В базе")
        }
        .padding(.horizontal, metrics.gap)
        .font(.system(size: metrics.secondarySize))
        .foregroundStyle(appearance.muted)
        .accessibilityHidden(true)
    }

    private func historyRow(_ device: DeviceDatabaseStats) -> some View {
        let selected = Binding(get: { model.historySelected.contains(device.deviceKey) }, set: { enabled in
            if enabled { model.historySelected.insert(device.deviceKey) }
            else { model.historySelected.remove(device.deviceKey) }
        })
        let date = device.lastConnected.map {
            $0.formatted(Date.FormatStyle(date: .abbreviated, time: .omitted, locale: Locale(identifier: "ru_RU")))
        } ?? "Дата неизвестна"
        let size = "≈ \(ByteCount.string(device.estimatedBytes))"
        let busyMessage = "Есть незавершённое задание"
        let counts = "Файлов \(device.catalogCount), копий \(device.copyCount), в базе \(size)"
        return Button {
            selected.wrappedValue.toggle()
        } label: {
            HStack(spacing: metrics.gap) {
                Image(systemName: selected.wrappedValue ? "checkmark.square.fill" : "square")
                    .font(.system(size: metrics.fileNameSize, weight: .medium))
                    .imageScale(.large)
                    .frame(width: metrics.folderIconSize)
                    .foregroundStyle(selected.wrappedValue ? appearance.accent : appearance.muted)
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: metrics.segmentPadding) {
                    Text(device.displayName)
                    Text(date).font(.system(size: metrics.secondarySize)).foregroundStyle(appearance.muted)
                    if device.isBusy {
                        Text(busyMessage).font(.system(size: metrics.secondarySize)).foregroundStyle(appearance.muted)
                    }
                }
                Spacer(minLength: 0)
                columns(files: number(device.catalogCount), copies: number(device.copyCount), size: size)
            }
            .padding(.vertical, metrics.compactGap)
            .frame(minHeight: metrics.fileRowHeight)
            .contentShape(Rectangle())
        }
        .photoInline(.row)
        .accessibilityRepresentation {
            Toggle("\(device.displayName), \(date), \(counts)", isOn: selected)
                .toggleStyle(.checkbox)
                .accessibilityHint(device.isBusy ? busyMessage : "Выбрать для очистки истории")
        }
        .disabled(device.isBusy)
    }

    private func columns(files: String, copies: String, size: String) -> some View {
        HStack(spacing: metrics.gap) {
            Text(files).frame(width: metrics.fileRowHeight, alignment: .trailing)
            Text(copies).frame(width: metrics.fileRowHeight, alignment: .trailing)
            Text(size).frame(width: metrics.typeWidth, alignment: .trailing)
        }
        .monospacedDigit()
    }

    private func number(_ count: Int) -> String {
        count.formatted(.number.locale(Locale(identifier: "ru_RU")))
    }
}

struct HistoryClearConfirmation: View {
    @ObservedObject var model: AppModel
    var targets: Set<String>?
    var onClose: ((AppModel.AlertPayload?) -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var safeActionFocused: Bool
    @State private var isWorking = false

    private var appearance: PhotoDialogAppearance { PhotoDialogAppearance(colorScheme) }
    private var devices: [DeviceDatabaseStats] {
        let records = model.historyStats?.devices ?? []
        guard let targets = targets ?? (model.historySelected.isEmpty ? nil : model.historySelected) else {
            return records
        }
        return records.filter { targets.contains($0.deviceKey) }
    }

    private var isBlocked: Bool {
        devices.contains(where: \.isBusy)
    }

    var body: some View {
        appearance.dialog("Очистить историю на Mac?") {
            Text(devices.map(\.displayName).joined(separator: ", "))
                .bold()
                .foregroundStyle(appearance.muted)
            Text("Приложение забудет каталог и историю копирования. При следующем подключении оно заново прочитает список файлов.")
                .foregroundStyle(appearance.muted)
            Text("Снимки на iPhone и дисках, а также настройки сохранятся.")
                .foregroundStyle(appearance.muted)
            if isBlocked {
                Text("Сначала завершите задания выбранных телефонов.")
                    .foregroundStyle(appearance.frame?.design.color("warning") ?? .primary)
            }
        } actions: {
            appearance.button("Отменить", .secondary) { close(nil) }
                .focused($safeActionFocused)
                .keyboardShortcut(.cancelAction)
                .disabled(isWorking)
            appearance.button("Очистить", .danger, role: .destructive, action: clear)
                .disabled(devices.isEmpty || isBlocked || isWorking)
        }
        .defaultFocus($safeActionFocused, true)
        .interactiveDismissDisabled(isWorking)
    }

    private func clear() {
        guard !isWorking, !isBlocked else { return }
        let selectedKeys = Set(devices.map(\.deviceKey))
        guard !selectedKeys.isEmpty else { return }
        isWorking = true
        Task {
            let notice = await model.confirmClearHistory(keys: selectedKeys, presentAlert: onClose == nil)
            close(notice)
        }
    }

    private func close(_ notice: AppModel.AlertPayload?) {
        if let onClose {
            onClose(notice)
        } else {
            model.showHistoryClearConfirmation = false
            dismiss()
        }
    }
}
