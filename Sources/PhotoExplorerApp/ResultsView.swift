import SwiftUI
import PhotoExplorerCore

struct ResultsView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var showExclusions = false
    @State private var details: CopyResultDetails?
    @FocusState private var doneFocused: Bool

    private var summary: JobSummary? { model.lastSummary }
    private var report: DeletionReport? {
        guard let report = model.deletionReport, report.jobID == summary?.jobID else { return nil }
        return report
    }
    private var appearance: PhotoDialogAppearance { PhotoDialogAppearance(colorScheme) }
    private var metrics: UKFrame.MacMetrics { appearance.metrics }
    private var checkedCount: Int { model.deletionChecked.count }
    private var candidates: [DeletionCandidate] { model.deletionSelection.candidates }
    private var destinationURL: URL? {
        summary?.destinationPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? model.resultDestination?.url
    }

    var body: some View {
        ZStack {
            if model.showDeletionConfirmation {
                DeletionConfirmationView(model: model) {
                    model.showDeletionConfirmation = false
                }
            } else if let report {
                deletionResult(report)
            } else {
                copyResult
            }
        }
        .task(id: summary?.jobID) {
            details = nil
            guard let store = model.store, let jobID = summary?.jobID else { return }
            let result = await Task.detached(priority: .utility) { CopyResultDetails.load(store: store, jobID: jobID) }.value
            if !Task.isCancelled { details = result }
        }
        .interactiveDismissDisabled(model.showDeletionConfirmation)
        .onDisappear {
            if summary?.isComplete == true { model.deletionChecked = [] }
        }
    }

    private var copyResult: some View {
        appearance.dialog(title, width: candidates.isEmpty ? metrics.dialogWidth : metrics.dialogResultWidth) {
            if let summary {
                copySummary(summary)
                ForEach(Array(summary.notes.enumerated()), id: \.offset) { _, note in
                    Text(note).foregroundStyle(appearance.muted)
                }
                deletionChoices
            }
        } actions: {
            doneButton
            if checkedCount > 0 {
                appearance.button("Оставить всё", .secondary) { model.deletionChecked = [] }
            }
            if !candidates.isEmpty {
                appearance.button("Удалить с iPhone…", .destructive) {
                    model.showDeletionConfirmation = true
                }
                .disabled(checkedCount == 0 || !canOpenDestination || model.pendingDeletionRequest() == nil)
            }
        }
        .defaultFocus($doneFocused, true)
        .onExitCommand(perform: close)
    }

    private var title: String {
        guard let summary else { return "Итоги копирования" }
        if summary.errors > 0 || summary.conflicts > 0 { return "Копирование завершено с замечаниями" }
        if !summary.isComplete { return "Итоги копирования" }
        if summary.previousCopies > 0 && summary.newFiles == 0 { return "Новых файлов нет" }
        return "Копирование завершено"
    }

    private var canOpenDestination: Bool {
        guard summary?.destinationReachable == true, let destination = model.resultDestination,
              destination.url.standardizedFileURL == destinationURL?.standardizedFileURL else { return false }
        return (try? DestinationInspector.verify(destination)) != nil
    }

    private func copySummary(_ summary: JobSummary) -> some View {
        appearance.group {
            if let destinationURL {
                HStack(spacing: metrics.gap) {
                    Label(appearance.shortPath(destinationURL), systemImage: "externaldrive")
                        .lineLimit(2)
                        .help("\(destinationURL.path) · \(ByteCount.string(summary.bytesCopied)) скопировано")
                        .accessibilityHint("Скопировано \(ByteCount.string(summary.bytesCopied))")
                    Spacer(minLength: 0)
                    Button("Открыть в Finder") { model.openResultInFinder() }
                        .photoInline(.link)
                        .font(.system(size: metrics.segmentFont, weight: .semibold))
                        .foregroundStyle(appearance.accent)
                        .disabled(!canOpenDestination)
                }
                .frame(minHeight: metrics.dialogResultRowHeight)
            }
            row("Скопировано и проверено", "\(summary.newFiles)")
            row("Уже были в папке", "\(summary.previousCopies)")
            if summary.conflicts > 0 { row("Конфликты", "\(summary.conflicts)") }
            if summary.errors > 0 { row("Ошибки", "\(summary.errors)") }
            if summary.skipped > 0 { row("Пропущено", "\(summary.skipped)") }
            if let mode = details?.jpegMode { row("Формат для HEIC", mode) }
            if summary.jpegCount > 0 { row("Создано JPEG", "\(summary.jpegCount)") }
            if let liveResult = details?.liveResult { row("Live Photo", liveResult) }
            ForEach(details?.frameFolders ?? []) { folder in
                row(folder.path.name, "\(folder.count) JPEG", icon: "folder.fill")
                    .help(folder.path.string)
            }
            if summary.frameCount > 0, details?.frameFolders.isEmpty != false {
                row("Кадры Live Photo", "\(summary.frameCount) JPEG")
            }
            ForEach(details?.seriesFolders ?? []) { folder in
                row(folder.path.name, "\(folder.count)", icon: "folder.fill")
                    .help(folder.path.string)
            }
        }
    }

    private func row(_ title: String, _ value: String, icon: String? = nil) -> some View {
        HStack(spacing: metrics.gap) {
            if let icon {
                Label {
                    Text(title)
                } icon: {
                    Image(systemName: icon).foregroundStyle(appearance.accent)
                }
            } else {
                Text(title)
            }
            Spacer(minLength: 0)
            Text(value).fontWeight(.semibold).multilineTextAlignment(.trailing)
        }
        .frame(minHeight: metrics.dialogResultRowHeight)
        .accessibilityElement(children: .combine)
    }

    private var deletionChoices: some View {
        Group {
            Text(remainingFilesHint)
                .foregroundStyle(appearance.muted)
                .lineSpacing(metrics.compactGap)
            if !candidates.isEmpty {
                HStack(spacing: metrics.gap) {
                    Text(checkedCount == 0 ? "Освободить место на iPhone" : "Выбрано \(checkedCount)")
                        .fontWeight(.semibold)
                        .accessibilityAddTraits(.isHeader)
                    Spacer(minLength: 0)
                    let allChecked = checkedCount == candidates.count
                    Button(allChecked ? "Снять отметки" : "Выбрать все (\(candidates.count))") {
                        model.deletionChecked = allChecked ? [] : Set(candidates.map(\.id))
                    }
                    .photoInline(.link)
                    .font(.system(size: metrics.segmentFont))
                    .foregroundStyle(appearance.accent)
                }
                appearance.group {
                    ForEach(candidates) { candidate in
                        deletionChoice(candidate)
                    }
                }
            }
            if !model.deletionSelection.exclusions.isEmpty, !candidates.isEmpty || details?.hasMediaOutput != true {
                DisclosureGroup("Почему доступны не все файлы?", isExpanded: $showExclusions) {
                    VStack(alignment: .leading, spacing: metrics.compactGap) {
                        ForEach(model.deletionSelection.exclusions, id: \.path.storageKey) { exclusion in
                            if exclusion.path == .root { Text(exclusion.reason) }
                            else { Text("\(exclusion.path.string): \(exclusion.reason)") }
                        }
                    }
                    .foregroundStyle(appearance.muted)
                    .padding(.top, metrics.compactGap)
                }
                .font(.system(size: metrics.segmentFont))
                .foregroundStyle(appearance.accent)
            }
        }
    }

    private var remainingFilesHint: String {
        if !candidates.isEmpty {
            return "Все файлы остались на iPhone. Нажмите «Готово», чтобы их оставить, или выберите ниже, что удалить."
        }
        if details?.jpegOnly == true {
            return "Оригиналы HEIC остались на iPhone. JPEG может отличаться по качеству, поэтому удаление этих снимков недоступно."
        }
        if details?.liveResult == "Фото и MOV", details?.frameFolders.isEmpty == false {
            return "Фото и MOV сохранены рядом с папкой кадров. Live Photo останется на iPhone."
        }
        return "Файлы остались на iPhone. Удаление доступно только для проверенных одиночных фото и видео без правок."
    }

    private func deletionChoice(_ candidate: DeletionCandidate) -> some View {
        let checked = Binding(get: { model.deletionChecked.contains(candidate.id) }, set: { enabled in
            if enabled { model.deletionChecked.insert(candidate.id) }
            else { model.deletionChecked.remove(candidate.id) }
        })
        return HStack(spacing: metrics.gap) {
            Toggle(candidate.displayPath, isOn: checked)
                .toggleStyle(.checkbox)
                .focusable()
                .lineLimit(2)
                .truncationMode(.middle)
                .accessibilityHint(ByteCount.string(candidate.size))
            Spacer(minLength: 0)
            Text(ByteCount.string(candidate.size)).foregroundStyle(appearance.muted).accessibilityHidden(true)
        }
        .font(.system(size: metrics.segmentFont))
        .frame(minHeight: metrics.dialogResultRowHeight)
    }

    private func deletionResult(_ report: DeletionReport) -> some View {
        let title = report.rows.isEmpty ? "Удаление с iPhone" : "Удалено с iPhone · \(report.verifiedCount) из \(report.rows.count)"
        return appearance.dialog(title, width: metrics.dialogResultWidth) {
            if !report.rows.isEmpty {
                appearance.group {
                    ForEach(report.rows, id: \.path.storageKey) { result in
                        VStack(alignment: .leading, spacing: 0) {
                            row(result.path.string, result.state.title)
                            if let detail = result.detail {
                                Text(detail)
                                    .font(.system(size: metrics.secondarySize))
                                    .foregroundStyle(appearance.muted)
                                    .padding(.bottom, metrics.gap)
                            }
                        }
                        .font(.system(size: metrics.segmentFont))
                    }
                }
            }
            ForEach(Array(report.notes.enumerated()), id: \.offset) { _, note in
                Text(note).foregroundStyle(appearance.muted)
            }
            if let destinationURL {
                Text("Удаление с iPhone не меняет копии в папке \(appearance.shortPath(destinationURL)).")
                    .foregroundStyle(appearance.muted)
            }
        } actions: {
            doneButton
        }
        .defaultFocus($doneFocused, true)
        .onExitCommand(perform: close)
    }

    private var doneButton: some View {
        appearance.button("Готово", .primary, action: close)
            .focused($doneFocused)
            .keyboardShortcut(.defaultAction)
    }

    private func close() {
        if summary?.isComplete == true { model.deletionChecked = [] }
        model.showResults = false
        dismiss()
    }
}

private struct CopyResultDetails: Sendable {
    struct Folder: Identifiable, Sendable {
        let path: PathComponents
        let count: Int
        var id: String { path.storageKey }
    }

    let jpegMode: String?
    let jpegOnly: Bool
    let liveResult: String?
    let frameFolders: [Folder]
    let seriesFolders: [Folder]

    var hasMediaOutput: Bool { jpegMode != nil || liveResult != nil || !seriesFolders.isEmpty || !frameFolders.isEmpty }

    static func load(store: TransferStore, jobID: String) -> CopyResultDetails? {
        guard let job = try? store.loadJob(id: jobID), let items = try? store.items(jobID: jobID) else { return nil }
        let verified = items.filter { $0.state == .done || $0.state == .copiedBefore }
        let jpegOnly = items.contains(where: \.outputIsJPEG) && job.configuration.makeJPEG && !job.configuration.keepHEIC
        let jpegMode = items.contains(where: \.outputIsJPEG) && job.configuration.makeJPEG
            ? (jpegOnly ? "Только JPEG" : "HEIC и JPEG") : nil
        let liveGroups = Dictionary(grouping: verified.filter { $0.livePhotoGroupID != nil }, by: \.livePhotoGroupID)
        let liveKinds = liveGroups.values.map { group in
            Set(group.map { FileTypeClassifier.category(for: ($0.sourcePath.name as NSString).pathExtension) })
        }
        let liveResult: String?
        if liveKinds.isEmpty { liveResult = nil }
        else if liveKinds.allSatisfy({ $0.contains(.photo) && $0.contains(.video) }) { liveResult = "Фото и MOV" }
        else if liveKinds.allSatisfy({ $0 == [.photo] }) { liveResult = "Только фото, без видео" }
        else if liveKinds.allSatisfy({ $0 == [.video] }) { liveResult = "Только MOV, без фото" }
        else { liveResult = "Сохранены отдельные части" }

        let frameExports = (try? store.frameExports(jobID: jobID)) ?? []
        let frameFolders = frameExports.compactMap { export -> Folder? in
            guard !export.frames.isEmpty,
                  let mov = verified.first(where: { $0.sourcePath == export.movPath && !$0.outputIsJPEG }),
                  let parent = mov.targetRelativePath.parent else { return nil }
            let name = (mov.targetRelativePath.name as NSString).deletingPathExtension + ".кадры"
            return Folder(path: parent.appending(unchecked: name), count: export.frames.count)
        }.sorted { $0.path < $1.path }
        let seriesMembers = verified.compactMap { item -> PathComponents? in
            guard !item.outputIsJPEG || jpegOnly,
                  let parent = item.targetRelativePath.parent,
                  parent.name.hasPrefix("Серия ") else { return nil }
            return parent
        }
        let seriesFolders = Dictionary(grouping: seriesMembers, by: { $0 })
            .map { Folder(path: $0.key, count: $0.value.count) }
            .sorted { $0.path < $1.path }
        return CopyResultDetails(jpegMode: jpegMode, jpegOnly: jpegOnly, liveResult: liveResult,
                                 frameFolders: frameFolders, seriesFolders: seriesFolders)
    }
}

extension JobSummary {
    var summaryLine: String {
        var parts = ["\(newFiles) новых"]
        if previousCopies > 0 { parts.append("\(previousCopies) прежних") }
        if conflicts > 0 { parts.append("\(conflicts) конфликтов") }
        if errors > 0 { parts.append("\(errors) ошибок") }
        return parts.joined(separator: " · ")
    }
}
