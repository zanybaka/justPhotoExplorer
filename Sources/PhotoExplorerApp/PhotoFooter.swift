import SwiftUI
import PhotoExplorerCore

struct PhotoFooter: View {
    @ObservedObject var model: AppModel
    let skin: UKFrame?
    let metrics: UKFrame.MacMetrics
    let rows: [FileEntry]
    @State private var showsLivePhoto = false
    @FocusState private var liveFocused: Bool
    @FocusState private var copyFocused: Bool

    private var connected: Bool { model.connectionPhase.showsBrowser && model.device != nil }
    private var muted: Color { skin?.design.color("text-muted") ?? .secondary }
    private var accent: Color { skin?.design.color("accent") ?? .accentColor }

    var body: some View {
        let active = model.jobProgress.flatMap { $0.state.isActive ? $0 : nil }
        let progress = active ?? (connected ? model.pausedProgress : nil)
        let reduced = rows.contains { $0.quality == .reduced }
        let metadata = metadataNotice
        let needsNotice = reduced || metadata != nil || model.refreshError != nil

        Group {
            if let skin {
                skin.macFooter(metrics: metrics, showsNotice: connected && progress == nil && needsNotice) {
                    if progress == nil { destination }
                } summary: {
                    summary(progress)
                } action: {
                    actions(progress)
                } notice: {
                    notices(reduced: reduced, metadata: metadata)
                }
            } else {
                VStack(spacing: metrics.gap) {
                    if connected && needsNotice { notices(reduced: reduced, metadata: metadata) }
                    if progress == nil { destination }
                    summary(progress)
                    actions(progress)
                }
                .padding(metrics.gap)
            }
        }
        .sheet(isPresented: $showsLivePhoto, onDismiss: { liveFocused = true }) {
            PhotoLiveDialog(model: model, metrics: metrics)
        }
        .onChange(of: connected) { _, isReady in
            if !isReady { showsLivePhoto = false }
        }
    }

    @ViewBuilder private var destination: some View {
        if connected {
            Button(action: model.changeDestination) {
                HStack(spacing: metrics.gap) {
                    Image(systemName: "externaldrive").font(.title3)
                    VStack(alignment: .leading, spacing: 0) {
                        Text("Куда сохранить")
                            .font(.system(size: metrics.secondarySize))
                            .foregroundStyle(muted)
                        Text(model.destination?.label ?? "Папка не выбрана")
                            .font(.system(size: metrics.fileNameSize, weight: .medium))
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }
                    Image(systemName: "chevron.down").font(.caption2.weight(.semibold))
                }
                .padding(metrics.gap)
                .frame(maxWidth: metrics.dialogWidth * 0.65)
                .contentShape(Rectangle())
            }
            .photoInline(.destination)
            .help(model.destination?.url.path ?? "Выбрать папку…")
        } else {
            Text(model.pausedJob?.pauseReason?.message ?? "Копирование начнётся только после выбора папки.")
                .foregroundStyle(muted)
                .font(.system(size: metrics.segmentFont))
        }
    }

    @ViewBuilder private func summary(_ progress: JobProgress?) -> some View {
        if let progress {
            PhotoProgress(progress: progress, skin: skin, metrics: metrics)
        } else if connected {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: metrics.footerGap) { livePhoto; scope }
                VStack(alignment: .trailing, spacing: metrics.compactGap) { scope; livePhoto }
            }
            .font(.system(size: metrics.segmentFont))
        }
    }

    @ViewBuilder private var livePhoto: some View {
        if model.filter == .photos && model.preview.plan.items.contains(where: {
            $0.category == .photo && $0.livePhotoGroupID != nil
        }) {
            Button(model.preview.plan.framePairs.isEmpty ? "Live Photo…" : "Live Photo + кадры…") {
                showsLivePhoto = true
            }
            .photoInline(.link)
            .foregroundStyle(accent)
            .focused($liveFocused)
            .keyboardShortcut("l", modifiers: .command)
        }
    }

    private var scope: some View {
        let details = model.copyDetails
        return VStack(alignment: .trailing, spacing: 0) {
            Text(model.copySummary).fontWeight(.medium)
            if !details.isEmpty {
                Text(details)
                    .foregroundStyle(muted)
                    .font(.system(size: metrics.secondarySize))
            }
            if model.usesTreeChecks && !model.currentFolder.isRoot {
                Button("Только эта папка") {
                    model.usesTreeChecks = false
                    model.rebuildPreview()
                    copyFocused = true
                }
                .font(.system(size: metrics.secondarySize))
                .photoInline(.link)
                .foregroundStyle(accent)
                .help("Считать только отмеченные файлы открытой папки и её подпапок.")
            }
        }
        .multilineTextAlignment(.trailing)
        .help(model.scopeHint)
    }

    @ViewBuilder private func actions(_ progress: JobProgress?) -> some View {
        if let progress {
            HStack(spacing: metrics.footerGap) {
                Button("Отменить") { confirmCancel(paused: progress.state == .paused) }
                    .modifier(FooterStyle(skin: skin, metrics: metrics, primary: false))
                Button(progress.state == .paused ? "Продолжить" : "Пауза") {
                    if progress.state == .paused { model.resumePausedJob() }
                    else { model.pauseCopy() }
                }
                .modifier(FooterStyle(skin: skin, metrics: metrics, primary: true))
                .keyboardShortcut(.return, modifiers: .command)
                .disabled(progress.state == .paused && model.pausedJob?.deviceKey != model.device?.deviceKey)
            }
        } else if connected {
            Button {
                model.startCopy(launch: .button)
            } label: {
                Label(model.copyButtonTitle, systemImage: "square.on.square")
            }
            .modifier(FooterStyle(skin: skin, metrics: metrics, primary: true))
            .fixedSize()
            .focused($copyFocused)
            .disabled(!model.copyButtonEnabled || model.isPromptingForDestination)
            .keyboardShortcut(.return, modifiers: .command)
        } else {
            Button(model.connectionPhase.refreshTitle, action: model.refreshConnection)
                .modifier(FooterStyle(skin: skin, metrics: metrics, primary: false))
                .keyboardShortcut(.defaultAction)
                .disabled(!model.connectionPhase.canRefresh)
        }
    }

    private func confirmCancel(paused: Bool) {
        let id = (paused ? model.pausedJob : model.activeJob)?.id
        model.alert = .init(
            title: "Отменить копирование?",
            message: "Готовые копии останутся на диске. Могут остаться временные файлы .part. Продолжить задание будет нельзя.",
            destructiveTitle: "Прекратить"
        ) { [weak model] in
            guard let model else { return }
            if let job = model.pausedJob, job.id == id { model.cancelPausedJob() }
            else if model.jobProgress?.state.isActive == true && model.activeJob?.id == id { model.cancelCopy() }
        }
    }

    private var metadataNotice: String? {
        guard connected else { return nil }
        if let failure = model.metadataPhase.message { return failure }
        if model.metadataPhase.isLoading { return "Проверяем качество снимков и определяем скриншоты…" }
        if model.hasUnknownScreenshot && (model.filter == .screenshots || model.filter == .photos) {
            return model.filter == .screenshots ? "Показаны только подтверждённые скриншоты." : "Среди фото могут быть скриншоты."
        }
        if rows.contains(where: { $0.trash == .unknown }) {
            return "В списке могут быть недавно удалённые файлы."
        }
        return nil
    }

    private func notices(reduced: Bool, metadata: String?) -> some View {
        VStack(alignment: .leading, spacing: metrics.compactGap) {
            if let error = model.refreshError {
                Label(error, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(skin?.design.color("warning") ?? .primary)
            }
            if reduced {
                let pending = rows.contains { $0.quality == .reduced && model.isChecked($0) }
                HStack(spacing: metrics.gap) {
                    Label(pending ? "Снимок скопируется в меньшем разрешении." : "На iPhone есть уменьшенная копия.",
                          systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(skin?.design.color("warning") ?? .primary)
                    Button("Как получить оригинал?") { model.openHelp(.quality) }
                        .foregroundStyle(accent)
                }
            }
            if let metadata {
                HStack(spacing: metrics.gap) {
                    Label(metadata, systemImage: "info.circle").foregroundStyle(muted)
                    if model.filter == .screenshots {
                        Button("Все файлы") { model.setFilter(.all) }
                            .foregroundStyle(accent)
                    }
                    Button("Обновить") { model.refreshMetadata(force: true) }
                        .foregroundStyle(accent)
                        .disabled(model.metadataPhase.isLoading)
                }
            }
        }
        .font(.system(size: metrics.segmentFont))
        .photoInline(.link)
    }
}

private struct FooterStyle: ViewModifier {
    let skin: UKFrame?
    let metrics: UKFrame.MacMetrics
    let primary: Bool

    func body(content: Content) -> some View {
        if let skin {
            if primary { content.ukMacButtonStyle(skin.macPrimaryButtonStyle(metrics: metrics)) }
            else { content.ukMacButtonStyle(skin.macSecondaryButtonStyle(metrics: metrics)) }
        } else {
            content.buttonStyle(.bordered)
        }
    }
}

extension DestinationLocation {
    var label: String {
        let components = url.pathComponents
        if components.count > 3 && components[1] == "Volumes" {
            return components.dropFirst(2).joined(separator: " / ")
        }
        return url.lastPathComponent
    }
}

extension AppModel {
    var copySummary: String {
        if isPlanning { return "Считаем отмеченные…" }
        if checkingCopyScope && preview.isEmpty { return "Проверяем папки…" }
        guard !preview.isEmpty else { return "Нет отмеченных файлов" }
        let scope = usesTreeChecks ? "Отмечено в DCIM" : "Из \(folderLabel)"
        let size = preview.plan.items.contains { $0.size == 0 } ? "уточняем размер" : FileTableFormat.size(preview.sourceBytes)
        return "\(scope) · \(preview.sourceCount) шт. · \(size)"
    }

    var copyDetails: String {
        if isPreparingCopy { return "Проверяем копии…" }
        if isPlanning || preview.isEmpty { return "" }
        if checkingCopyScope { return "Проверяем папки…" }
        if destination == nil { return "Выберите папку для сохранения" }
        return preview.details(keepHEIC: settings.keepHEIC)
    }
}

private extension AppModel.CopyPreview {
    func details(keepHEIC: Bool) -> String {
        var lines = [String]()
        if newFiles > 0 && (skipped + conflicts > 0 || newFiles != sourceCount) { lines.append("Новых: \(newFiles) (\(FileTableFormat.size(bytes)))") }
        if skipped > 0 { lines.append("Уже в папке \(skipped)") }
        if conflicts > 0 { lines.append("Занятых имён \(conflicts)") }
        if jpegCount > 0 { lines.append(keepHEIC ? "HEIC и JPEG \(jpegCount)" : "Только JPEG \(jpegCount)") }
        return lines.joined(separator: " · ")
    }
}
