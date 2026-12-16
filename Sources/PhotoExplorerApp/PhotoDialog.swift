import SwiftUI

@MainActor
struct PhotoDialogAppearance {
    let frame: UKFrame?
    let metrics = UKFrame.MacMetrics()

    init(_ colorScheme: ColorScheme) {
        frame = PhotoTheme.frame(for: colorScheme)
    }

    var muted: Color { frame?.design.color("text-muted") ?? .secondary }
    var accent: Color { frame?.design.color("accent") ?? .accentColor }

    @ViewBuilder
    func dialog<Content: View, Actions: View>(
        _ title: String,
        width: CGFloat? = nil,
        @ViewBuilder content: () -> Content,
        @ViewBuilder actions: () -> Actions
    ) -> some View {
        let width = width ?? metrics.dialogWidth
        if let frame {
            frame.macDialog(title: title, width: width, metrics: metrics, content: content, actions: actions)
                .frame(idealWidth: width)
        } else {
            VStack(alignment: .leading, spacing: metrics.dialogGap) {
                Text(title).font(.headline).accessibilityAddTraits(.isHeader)
                ScrollView { VStack(alignment: .leading, spacing: metrics.toolbarGap, content: content) }
                HStack(spacing: metrics.gap, content: actions)
                    .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(metrics.dialogInset)
            .frame(idealWidth: width, maxWidth: width)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: metrics.dialogRadius))
        }
    }

    @ViewBuilder
    func group<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        if let frame {
            frame.macDialogGroup(metrics: metrics, content: content)
        } else {
            VStack(alignment: .leading, spacing: metrics.gap, content: content)
                .padding(metrics.dialogGroupInset)
                .background(.quaternary, in: RoundedRectangle(cornerRadius: metrics.dialogGroupRadius))
        }
    }

    @ViewBuilder
    func button<Label: View>(
        _ style: UKFrame.MacDialogAction,
        role: ButtonRole? = nil,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        let button = Button(role: role, action: action, label: label)
        if let frame {
            button.ukMacButtonStyle(frame.macDialogButton(style, metrics: metrics))
        } else {
            button.buttonStyle(.bordered)
        }
    }

    func button(
        _ title: String, _ style: UKFrame.MacDialogAction, role: ButtonRole? = nil, action: @escaping () -> Void
    ) -> some View {
        button(style, role: role, action: action) { Text(title) }
    }

    func shortPath(_ url: URL) -> String {
        let parts = url.pathComponents
        if parts.count > 2, parts[1] == "Volumes" {
            return parts.dropFirst(2).joined(separator: " / ")
        }
        return url.lastPathComponent.isEmpty ? url.path : url.lastPathComponent
    }
}
