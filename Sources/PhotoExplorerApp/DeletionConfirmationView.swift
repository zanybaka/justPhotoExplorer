import SwiftUI
import PhotoExplorerCore

struct DeletionConfirmationView: View {
    @ObservedObject var model: AppModel
    var onClose: (() -> Void)?

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @FocusState private var safeActionFocused: Bool
    @State private var request: AppModel.DeletionRequest?
    @State private var confirmationUnavailable = false
    @State private var isWorking = false

    private var appearance: PhotoDialogAppearance { PhotoDialogAppearance(colorScheme) }
    private var metrics: UKFrame.MacMetrics { appearance.metrics }
    private var selected: [DeletionCandidate] {
        request?.candidates ?? model.deletionSelection.candidates.filter { model.deletionChecked.contains($0.id) }
    }

    var body: some View {
        appearance.dialog("Удалить с iPhone?", width: metrics.dialogResultWidth) {
            let deviceName = request?.device.identity.displayName ?? model.device?.identity.displayName ?? "iPhone"
            Text("\(deviceName) · \(ByteCount.string(selected.reduce(0) { $0 + $1.size }))")
                .fontWeight(.semibold)
            if !selected.isEmpty {
                appearance.group {
                    ForEach(selected) { candidate in
                        HStack(spacing: metrics.gap) {
                            Text(candidate.displayPath)
                                .lineLimit(2)
                                .truncationMode(.middle)
                            Spacer(minLength: 0)
                            Text(ByteCount.string(candidate.size)).foregroundStyle(appearance.muted)
                        }
                        .font(.system(size: metrics.segmentFont))
                        .frame(minHeight: metrics.dialogResultRowHeight)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            warning
            if let destination = request?.destination ?? model.resultDestination {
                Text("Проверьте резервную копию. Файлы в папке \(appearance.shortPath(destination.url)) останутся на диске.")
                    .foregroundStyle(appearance.muted)
            } else {
                Text("Проверьте резервную копию перед удалением.").foregroundStyle(appearance.muted)
            }
            if confirmationUnavailable {
                Text("Удаление не началось. Проверьте подключение iPhone и диска и снова откройте подтверждение.")
                    .foregroundStyle(appearance.muted)
            }
            if isWorking { ProgressView("Удаляем выбранные файлы…").controlSize(.small) }
        } actions: {
            appearance.button("Отменить", .secondary, action: close)
                .focused($safeActionFocused)
                .keyboardShortcut(.cancelAction)
                .disabled(isWorking)
            appearance.button("Удалить (\(selected.count))", .danger, role: .destructive, action: delete)
                .disabled(request == nil || confirmationUnavailable || isWorking)
        }
        .defaultFocus($safeActionFocused, true)
        .interactiveDismissDisabled(isWorking)
        .onAppear {
            request = model.pendingDeletionRequest()
            confirmationUnavailable = request == nil
        }
    }

    private var warning: some View {
        Label {
            Text("Файлы могут исчезнуть без возможности восстановления, минуя «Недавно удалённые». Если включены «Фото iCloud», удаление затронет iCloud и другие устройства.")
                .fixedSize(horizontal: false, vertical: true)
        } icon: {
            Image(systemName: "exclamationmark.triangle.fill").accessibilityHidden(true)
        }
        .font(.system(size: metrics.segmentFont))
        .foregroundStyle(appearance.frame?.design.color("warning") ?? .primary)
        .padding(metrics.dialogGroupInset)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(appearance.frame?.design.color("warning-bg") ?? .clear,
                    in: RoundedRectangle(cornerRadius: metrics.dialogGroupRadius))
    }

    private func delete() {
        guard let request, !confirmationUnavailable, !isWorking else { return }
        isWorking = true
        Task {
            let report = await model.confirmDeletion(request, presentAlert: onClose == nil)
            isWorking = false
            if report == nil {
                confirmationUnavailable = true
            } else {
                close()
            }
        }
    }

    private func close() {
        guard !isWorking else { return }
        if let onClose {
            onClose()
        } else {
            model.showDeletionConfirmation = false
            dismiss()
        }
    }
}
