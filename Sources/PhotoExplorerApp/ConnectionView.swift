import SwiftUI
import PhotoExplorerLink

struct ConnectionView: View {
    @ObservedObject var model: AppModel
    @Environment(\.colorScheme) private var colorScheme
    private let metrics = UKFrame.MacMetrics()

    var body: some View {
        let design = PhotoTheme.frame(for: colorScheme)?.design
        ScrollView {
            VStack(spacing: metrics.footerActionInset) {
                PhoneIcon(height: metrics.barHeight)
                VStack(spacing: metrics.toolbarGap) {
                    Text(title)
                        .font(.system(size: metrics.inset, weight: .bold))
                        .accessibilityAddTraits(.isHeader)
                    Text(message)
                        .font(.system(size: metrics.deviceNameSize))
                        .lineSpacing(metrics.compactGap)
                        .foregroundStyle(design?.color("text-muted") ?? .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .frame(maxWidth: metrics.dialogWidth - 3 * metrics.inset)
                }
                if case .multiple(let devices) = model.connectionPhase {
                    ForEach(devices) { device in
                        Button {
                            model.selectDevice(device)
                        } label: {
                            HStack {
                                Image(systemName: "iphone")
                                Text(device.label)
                                if let name = device.model, name != device.label {
                                    Text(name).foregroundStyle(.secondary)
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                            }
                            .frame(maxWidth: metrics.resumeWidth - 3 * metrics.inset)
                            .padding(metrics.gap)
                            .contentShape(Rectangle())
                        }
                        .photoInline(.area)
                    }
                }
                if model.connectionPhase != .waitingForKey && model.connectionPhase != .keyUnavailable {
                    Button("Mac не видит iPhone?") { model.openHelp(.connection) }
                        .photoInline(.link)
                        .font(.system(size: metrics.fileNameSize))
                        .foregroundStyle(design?.color("accent") ?? .accentColor)
                }
            }
            .multilineTextAlignment(.center)
            .padding(metrics.inset)
            .frame(maxWidth: .infinity)
        }
        .defaultScrollAnchor(.center, for: .alignment)
        .scrollBounceBehavior(.basedOnSize)
    }

    private var title: String {
        switch model.connectionPhase {
        case .absent: return "Подключите iPhone к Mac"
        case .multiple: return "Выберите iPhone"
        case .connecting: return "Соединяемся с iPhone"
        case .waitingForKey: return DeviceSessionState.waitingForKey.message
        case .keyUnavailable: return DeviceSessionState.keyUnavailable.message
        case .locked: return "Разблокируйте iPhone"
        case .trustPending: return "Подтвердите доверие на iPhone"
        case .denied: return "Доступ к iPhone не разрешён"
        case .failed: return "Не удалось подключиться к iPhone"
        case .searching, .ready: return model.connectionPhase.status
        }
    }

    private var message: String {
        switch model.connectionPhase {
        case .searching, .absent:
            return "Используйте кабель для передачи данных.\nРазблокируйте iPhone и нажмите \"Доверять\", если появится запрос."
        case .multiple: return "У каждого телефона свой каталог и история копирования."
        case .connecting: return "Ждём ответа телефона. Это может занять несколько секунд."
        case .waitingForKey:
            return "iPhone ответил. Чтобы открыть историю копирования, проверьте запрос macOS для justPhotoExplorer. Пароль вводите только в системном окне."
        case .keyUnavailable:
            return "Не удалось прочитать ключ истории из Связки ключей. История сохранена. Нажмите «Повторить» и проверьте запрос macOS."
        case .locked: return "Проведите пальцем по экрану iPhone и оставьте его разблокированным."
        case .trustPending: return "На экране iPhone нажмите \"Доверять\" и введите код доступа."
        case .denied: return "Отключите кабель, подключите снова и подтвердите доверие."
        case .failed(let detail): return detail
        case .ready: return "Можно выбирать папки."
        }
    }
}

extension AppModel.ConnectionPhase {
    var status: String {
        switch self {
        case .searching: return "Ищем iPhone"
        case .absent: return "Нет подключения"
        case .multiple: return "Выберите iPhone"
        case .connecting: return "Подключение"
        case .waitingForKey: return "Связка ключей"
        case .keyUnavailable: return "Нет доступа"
        case .locked: return "Заблокирован"
        case .trustPending: return "Ждём доверия"
        case .denied: return "Доступ запрещён"
        case .failed: return "Нет связи"
        case .ready: return "Подключён по USB"
        }
    }
}

struct PhoneIcon: View {
    let height: CGFloat

    // Иллюстрация экрана повторяет два градиента из docs/design/window.css.
    var body: some View {
        let width = height / 2
        let bezel = RoundedRectangle(cornerRadius: width * 0.28, style: .continuous)
        let ink = Color(white: 0.12)
        ZStack(alignment: .top) {
            EllipticalGradient(colors: [
                Color(red: 1, green: 0.80, blue: 0.67),
                Color(red: 0.86, green: 0.50, blue: 0.93),
                Color(red: 0.29, green: 0.15, blue: 0.50),
                Color(red: 0.08, green: 0.07, blue: 0.29)
            ], center: UnitPoint(x: 0.46, y: 0.13), endRadiusFraction: 0.44)
            EllipticalGradient(stops: [
                .init(color: Color(red: 0.60, green: 0.93, blue: 0.99), location: 0),
                .init(color: Color(red: 0.20, green: 0.39, blue: 0.99), location: 0.86),
                .init(color: .clear, location: 1)
            ], center: UnitPoint(x: 0.51, y: 0.79), endRadiusFraction: 0.32)
            Capsule().fill(ink).frame(width: width * 0.36, height: width * 0.11)
                .padding(.top, width * 0.13)
        }
        .frame(width: width, height: height)
        .clipShape(bezel)
        .overlay(bezel.strokeBorder(ink, lineWidth: width * 0.075))
        .overlay(bezel.stroke(.gray, lineWidth: width * 0.025))
        .shadow(color: .black.opacity(0.18), radius: width * 0.07, y: width * 0.06)
        .accessibilityHidden(true)
    }
}
