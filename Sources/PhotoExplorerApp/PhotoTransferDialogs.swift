import SwiftUI
import PhotoExplorerCore

struct PhotoLiveDialog: View {
    @ObservedObject var model: AppModel
    let metrics: UKFrame.MacMetrics
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var draft: LiveMode
    @FocusState private var focused: LiveMode?

    init(model: AppModel, metrics: UKFrame.MacMetrics) {
        self.model = model
        self.metrics = metrics
        _draft = State(initialValue: model.liveMode)
    }

    var body: some View {
        if let skin = PhotoTheme.frame(for: colorScheme) {
            skin.macDialog(title: "Live Photo", metrics: metrics) {
                Text("Только для следующего копирования. Обычные видео в выбор не попадут.")
                    .foregroundStyle(skin.design.color("text-muted") ?? .secondary)
                skin.macDialogGroup(metrics: metrics) {
                    ForEach(LiveMode.allCases, id: \.self) { mode in
                        modeButton(mode, skin: skin)
                    }
                }
                if draft == .frames { frameExample(skin: skin) }
            } actions: {
                Button("Отменить") { dismiss() }
                    .ukMacButtonStyle(skin.macDialogButton(.secondary, metrics: metrics))
                    .keyboardShortcut(.cancelAction)
                Button("Применить", action: apply)
                    .ukMacButtonStyle(skin.macDialogButton(.primary, metrics: metrics))
                    .keyboardShortcut(.defaultAction)
            }
            .lineSpacing(metrics.compactGap)
            .onAppear { focused = draft }
        } else {
            VStack {
                Picker("Live Photo", selection: $draft) {
                    ForEach(LiveMode.allCases, id: \.self) { Text($0.title).tag($0) }
                }.pickerStyle(.radioGroup)
                Text("JPEG для каждого кадра могут занять много места.")
                HStack {
                    Button("Отменить") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Применить", action: apply).keyboardShortcut(.defaultAction)
                }
            }
            .padding()
            .background(.regularMaterial)
        }
    }

    private func modeButton(_ mode: LiveMode, skin: UKFrame) -> some View {
        let muted = skin.design.color("text-muted") ?? .secondary
        return Button {
            draft = mode
            focused = mode
        } label: {
            HStack(spacing: metrics.toolbarGap) {
                Image(systemName: draft == mode ? "circle.inset.filled" : "circle")
                    .font(.system(size: metrics.fileStatusSize))
                    .foregroundStyle(draft == mode ? skin.design.color("accent") ?? .accentColor : muted)
                VStack(alignment: .leading, spacing: 0) {
                    Text(mode.title)
                    Text(mode.explanation)
                        .font(.system(size: metrics.secondarySize))
                        .foregroundStyle(muted)
                }
            }
            .frame(maxWidth: .infinity, minHeight: metrics.dialogDetailHeight + metrics.compactGap, alignment: .leading)
            .contentShape(Rectangle())
        }
        .photoInline(.row)
        .focused($focused, equals: mode)
        .accessibilityLabel(mode.title)
        .accessibilityHint(mode.explanation)
        .accessibilityAddTraits(draft == mode ? .isSelected : [])
        .onKeyPress(keys: [.upArrow, .downArrow, .leftArrow, .rightArrow]) { key in
            let modes = LiveMode.allCases
            guard let index = modes.firstIndex(of: mode) else { return .ignored }
            let next = index + (key.key == .upArrow || key.key == .leftArrow ? -1 : 1)
            if modes.indices.contains(next) {
                draft = modes[next]
                focused = draft
            }
            return .handled
        }
    }

    @ViewBuilder private func frameExample(skin: UKFrame) -> some View {
        let muted = skin.design.color("text-muted") ?? .secondary
        if let folder = frameFolder {
            HStack(spacing: metrics.toolbarGap) {
                Image(systemName: "folder.fill").font(.title2).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 0) {
                    Text(folder).bold().lineLimit(1).truncationMode(.middle)
                    Text("000001.jpg, 000002.jpg, …")
                        .font(.system(size: metrics.secondarySize))
                        .foregroundStyle(muted)
                }
            }
            .padding(.horizontal, metrics.toolbarGap)
            .frame(maxWidth: .infinity, minHeight: metrics.dialogDetailHeight, alignment: .leading)
            .background(skin.design.color("hover") ?? .clear, in: RoundedRectangle(cornerRadius: metrics.dialogGroupRadius))
        } else {
            Text("Для экспорта кадров нужны отмеченные снимок и связанный с ним MOV.")
                .foregroundStyle(skin.design.color("warning") ?? .primary)
        }
        Text("Для каждой пары появится отдельная папка. Кадры сохранятся с разрешением видео и могут занять много места.")
            .foregroundStyle(muted)
    }

    private var frameFolder: String? {
        var config = model.previewConfiguration
        config.liveMode = .frames
        config.includeLiveVideo = true
        return CopyPlanner.makePlan(
            entries: model.currentEntries, selection: model.operationSelection, configuration: config,
            scope: .folder(model.copyFolder), showRecentlyDeleted: model.settings.showRecentlyDeleted, baseFolder: model.copyFolder
        ).framePairs.first?.targetFolderRelativePath.name
    }

    private func apply() {
        model.setLiveMode(draft)
        dismiss()
    }
}

private extension LiveMode {
    var explanation: String {
        switch self {
        case .photo: return "Сохранить один снимок"
        case .paired: return "Оставить оба исходных файла рядом"
        case .frames: return "Дополнительно сохранить каждый кадр как JPEG"
        }
    }
}

private extension PauseReason {
    var clearedByConnection: Bool {
        self == .disconnected || self == .deviceLocked || self == .trustLost
    }
}

extension AppModel {
    var pausedProgress: JobProgress? {
        guard connectionPhase.showsBrowser, let job = pausedJob,
              job.deviceKey == device?.deviceKey else { return nil }
        return JobProgress(
            state: .paused, currentFileName: jobProgress?.currentFileName,
            transferredBytes: job.completedBytes, totalBytes: job.totalBytes,
            completedFiles: job.completedFiles, totalFiles: job.totalFiles,
            pauseReason: job.pauseReason?.clearedByConnection == true ? nil : job.pauseReason
        )
    }
}

struct PhotoResumeDialog: View {
    @ObservedObject var model: AppModel
    let metrics: UKFrame.MacMetrics
    let job: JobRecord
    let progress: JobProgress
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        if let skin = PhotoTheme.frame(for: colorScheme) {
            skin.macDialog(title: "Продолжить копирование?", width: metrics.resumeWidth, metrics: metrics) {
                Text(explanation)
                    .foregroundStyle(skin.design.color("text-muted") ?? .secondary)
                    .lineSpacing(metrics.compactGap)
                skin.macDialogGroup(metrics: metrics) {
                    HStack {
                        Image(systemName: "externaldrive").accessibilityHidden(true)
                        Spacer()
                        Text(destinationLabel).lineLimit(1).truncationMode(.middle)
                    }
                    PhotoProgress(progress: progress, skin: skin, metrics: metrics, inDialog: true)
                        .padding(.vertical, metrics.gap)
                }
            } actions: {
                Button("Позже") { dismiss() }
                    .ukMacButtonStyle(skin.macDialogButton(.secondary, metrics: metrics))
                    .keyboardShortcut(.cancelAction)
                Button("Продолжить", action: resume)
                    .ukMacButtonStyle(skin.macDialogButton(.primary, metrics: metrics))
                    .keyboardShortcut(.defaultAction)
            }
        } else {
            VStack {
                Text(explanation)
                Text(destinationLabel)
                PhotoProgress(progress: progress, skin: nil, metrics: metrics)
                HStack {
                    Button("Позже") { dismiss() }.keyboardShortcut(.cancelAction)
                    Button("Продолжить", action: resume)
                }
            }
            .frame(width: metrics.resumeWidth)
            .padding()
            .background(.regularMaterial)
        }
    }

    private var explanation: String {
        let reason = job.pauseReason?.clearedByConnection == true
            ? "iPhone снова подключён." : job.pauseReason?.message ?? "Задание сохранено."
        return "\(reason) Приложение проверит незавершённый файл и продолжит с места остановки. Готовые копии останутся на диске."
    }

    private var destinationLabel: String {
        guard let destination = model.destination, destination.destinationID == job.destinationID else {
            return "Нужна прежняя папка назначения"
        }
        return destination.label
    }

    private func resume() {
        dismiss()
        guard model.pausedJob?.id == job.id, model.device?.deviceKey == job.deviceKey else { return }
        model.resumePausedJob()
    }
}

struct PhotoProgress: View {
    let progress: JobProgress
    let skin: UKFrame?
    let metrics: UKFrame.MacMetrics
    var inDialog = false

    private var fraction: Double {
        min(1, max(0, Double(progress.transferredBytes) / Double(max(1, progress.totalBytes))))
    }

    private var title: String {
        let status = progress.state == .paused ? "На паузе" : progress.state.title
        guard let file = progress.currentFileName else { return status }
        return inDialog ? file : "\(status) · \(file)"
    }

    private var counts: String {
        var fields = ["\(progress.completedFiles) из \(progress.totalFiles)", ByteCount.string(progress.transferredBytes)]
        if progress.totalBytes > 0 { fields.append("\(Int(fraction * 100)) %") }
        if progress.state == .copying {
            fields.append("Передач \(progress.activeTransfers)")
            if progress.bytesPerSecond > 0 { fields.append(ByteCount.string(Int64(progress.bytesPerSecond)) + "/с") }
        }
        return fields.joined(separator: " · ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: metrics.compactGap) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: metrics.gap) {
                    Text(title).fontWeight(.semibold)
                    Spacer(minLength: 0)
                    details
                }
                VStack(alignment: .leading, spacing: metrics.compactGap) {
                    Text(title).lineLimit(1).truncationMode(.middle).fontWeight(.semibold)
                    details
                }
            }
            .font(.system(size: metrics.segmentFont))
            GeometryReader { area in
                Capsule().fill(skin?.design.color("line") ?? .secondary)
                    .overlay(alignment: .leading) {
                        Capsule().fill(skin?.design.color("accent") ?? .accentColor)
                            .frame(width: area.size.width * fraction)
                    }
            }
            .frame(height: metrics.resumeProgressHeight)
            if !inDialog, let message = progress.message ?? progress.pauseReason?.message {
                Text(message).font(.system(size: metrics.secondarySize))
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var details: some View {
        Text(counts).foregroundStyle(skin?.design.color("text-muted") ?? .secondary).monospacedDigit()
    }
}
