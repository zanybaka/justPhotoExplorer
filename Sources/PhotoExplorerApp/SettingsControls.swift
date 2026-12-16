import SwiftUI

struct SettingsMenu: View {
    let title: String
    let value: String
    let appearance: PhotoDialogAppearance
    let items: [PhotoMenuItem]

    var body: some View {
        let metrics = appearance.metrics
        HStack(spacing: metrics.gap) {
            Text(title).accessibilityHidden(true)
            Spacer(minLength: 0)
            PhotoMenu(items: items, kind: .field) {
                HStack(spacing: metrics.gap) {
                    Text(value)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Image(systemName: "chevron.down")
                        .font(.system(size: metrics.fileCaptionSize, weight: .medium))
                        .foregroundStyle(appearance.muted)
                        .accessibilityHidden(true)
                }
                .font(.system(size: metrics.segmentFont))
                .padding(.horizontal, metrics.gap)
                .frame(width: metrics.minimumNameWidth + metrics.deviceGap, height: metrics.dialogRowHeight - metrics.gap)
                .contentShape(Rectangle())
            }
            .accessibilityLabel(title)
            .accessibilityValue(value)
        }
        .padding(.horizontal, metrics.gap)
    }
}
