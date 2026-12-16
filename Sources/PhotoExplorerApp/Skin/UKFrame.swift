// Рамка macOS для существующих экранов SwiftUI и таблиц AppKit.
// Добавьте в цель вместе с UKDesign.swift. Приложение хранит настройки окна.
import AppKit
import SwiftUI

@available(macOS 15, *)
extension View {
    /// Добавляет одну остановку Tab и активирует доступную команду пробелом.
    /// Стиль рисует один контур внутри кнопки. Для флажка в строке используйте значок.
    /// Роль и действие флажка передавайте через accessibilityRepresentation.
    public func ukMacButtonStyle<Style: ButtonStyle>(_ style: Style) -> some View {
        buttonStyle(UKKeyboardButton(style: style))
    }
}

@available(macOS 15, *)
private struct UKCommandFocus: EnvironmentKey {
    static let defaultValue = false
}

@available(macOS 15, *)
extension EnvironmentValues {
    fileprivate var ukCommandFocused: Bool {
        get { self[UKCommandFocus.self] }
        set { self[UKCommandFocus.self] = newValue }
    }
}

@available(macOS 15, *)
private struct UKKeyboardButton<Style: ButtonStyle>: PrimitiveButtonStyle {
    let style: Style
    @Environment(\.isEnabled) private var enabled

    func makeBody(configuration: Configuration) -> some View {
        KeyTarget(configuration: configuration, style: style, enabled: enabled)
    }

    private struct KeyTarget: View {
        let configuration: PrimitiveButtonStyleConfiguration
        let style: Style
        let enabled: Bool
        @FocusState private var active: Bool

        var body: some View {
            Button(configuration)
                .buttonStyle(style)
                .environment(\.ukCommandFocused, active)
                .focusable(enabled)
                .focused($active)
                .focusEffectDisabled()
                .onKeyPress(.space) {
                    guard enabled else { return .ignored }
                    configuration.trigger()
                    return .handled
                }
        }
    }
}

public struct UKFrame {
    public enum Width: Int, CaseIterable, Codable, Sendable {
        case full, inset, limited
    }

    public enum RowDensity: Sendable {
        case regular, compact
    }

    public enum Panel: String, CaseIterable, Codable, Sendable {
        case sidebar, header, footer

        var symbol: String {
            switch self {
            case .header: "rectangle.topthird.inset.filled"
            case .sidebar: "rectangle.leftthird.inset.filled"
            case .footer: "rectangle.bottomthird.inset.filled"
            }
        }
    }

    static let focusSymbol = "viewfinder"

    /// Экземпляр на окно. Сохраняйте только ширину, предел, видимость фона и закрепление.
    public struct State: Equatable, Sendable {
        public var width: Width = .full
        public var limit: CGFloat = 80
        public var showsBackdrop = true
        public var pinned: Set<Panel> = Set(Panel.allCases)
        public private(set) var temporary: Panel?
        public private(set) var focus = false

        public init() {}

        public mutating func toggle(_ panel: Panel) {
            guard !focus else { return }
            if pinned.remove(panel) != nil || temporary == panel {
                temporary = nil
            } else {
                temporary = panel
            }
        }

        public mutating func pin() {
            if let temporary { pinned.insert(temporary) }
            temporary = nil
        }

        public mutating func toggleFocus() {
            temporary = nil
            focus.toggle()
        }

        @discardableResult
        public mutating func dismiss() -> Bool {
            if temporary != nil { temporary = nil }
            else if focus { focus = false }
            else { return false }
            return true
        }

        public func visible(_ panel: Panel) -> Bool {
            !focus && (pinned.contains(panel) || temporary == panel)
        }
    }

    public let design: UKDesign
    let choice: Choice
    let wall: Backdrop

    public init?(artwork: Data, design: UKDesign, key: String, backdrop: String? = nil) {
        guard let catalog = try? JSONDecoder().decode(Catalog.self, from: artwork),
              catalog.version == 1,
              Set(catalog.choices.map(\.key)).count == catalog.choices.count,
              Set(catalog.walls.map(\.key)).count == catalog.walls.count,
              let choice = catalog.choices.first(where: { $0.key == key }),
              choice.label == design.label, choice.backdrop == design.backdrop,
              (0...2).contains(choice.corner), (0...2).contains(choice.rounding),
              [choice.padding, choice.heading, choice.gap, choice.control, choice.controlCompact]
                .allSatisfy({ $0 > 0 && $0 <= 8 }),
              let wall = catalog.walls.first(where: { $0.key == (backdrop ?? choice.backdrop) }),
              wall.isValid(for: design),
              ["bg", "line-strong", "text-muted"].allSatisfy({ design.colors[$0] != nil })
        else { return nil }
        self.design = design
        self.choice = choice
        self.wall = wall
    }

    struct Catalog: Decodable {
        let version: Int
        let choices: [Choice]
        let walls: [Backdrop]
    }

    struct Choice: Decodable {
        let key, label, backdrop: String
        let corner, rounding, padding, gap, heading, control, controlCompact: CGFloat
        let mono, italic, uppercase, pill: Bool
    }

    /// Масштаб подчинён системному шрифту. При смене дизайна обновите метрики приложения.
    @MainActor public var rowHeight: CGFloat {
        ceil(unit * (choice.corner >= 0.75 ? choice.control : choice.controlCompact))
    }

    /// Передайте высоту самой высокой ячейки без отступов и шрифт таблицы.
    /// Плотность выбирает минимум. Текст и контролы могут увеличить строку.
    @MainActor public func rowHeight(density: RowDensity, contentHeight: CGFloat,
                                     font: NSFont? = nil) -> CGFloat {
        let body = font ?? .preferredFont(forTextStyle: .body)
        let minimum = density == .regular ? choice.control : choice.controlCompact
        let content = max(contentHeight, NSLayoutManager().defaultLineHeight(for: body))
        return ceil(max(body.pointSize * minimum, content + body.pointSize * choice.gap))
    }

    @MainActor public var headingFont: NSFont {
        let size = unit * choice.heading
        let font = choice.mono ? NSFont.monospacedSystemFont(ofSize: size, weight: .bold)
                              : NSFont.systemFont(ofSize: size, weight: .bold)
        return choice.italic ? NSFontManager.shared.convert(font, toHaveTrait: .italicFontMask) : font
    }

    @MainActor private var unit: CGFloat { NSFont.preferredFont(forTextStyle: .body).pointSize }

    @MainActor public func rowView() -> NSTableRowView { makeRow(macLine: nil) }

    /// Отдельный вид со сплошным разделителем для таблицы окна macOS.
    @available(macOS 15, *)
    @MainActor public func macRowView(metrics: MacMetrics) -> NSTableRowView {
        let row = makeRow(macLine: metrics.lineWidth)
        row.radius = metrics.fileRowRadius
        return row
    }

    @MainActor static func drawMacSeparator(in bounds: NSRect, design: UKDesign,
                                            lineWidth: CGFloat, window: NSWindow?) {
        let height = lineWidth / (window?.backingScaleFactor ?? 1)
        design.nsColor("line")?.setFill()
        NSRect(x: bounds.minX, y: bounds.maxY - height, width: bounds.width, height: height).fill()
    }

    @MainActor private func makeRow(macLine: CGFloat?) -> Row {
        let result = Row()
        result.macLine = macLine
        result.style = design
        result.radius = choice.rounding * unit
        result.designKey = choice.key
        return result
    }

    public func contentRect(in bounds: NSRect, state: State, minimumWidth: CGFloat = 0,
                            minimumHeight: CGFloat = 0, unit: CGFloat) -> NSRect {
        Self.rect(in: bounds, width: state.width, limit: state.limit, minimumWidth: minimumWidth,
                  minimumHeight: minimumHeight, margin: choice.padding * unit)
    }

    static func rect(in bounds: NSRect, width: Width, limit: CGFloat, minimumWidth: CGFloat,
                     minimumHeight: CGFloat, margin: CGFloat) -> NSRect {
        guard width != .full else { return bounds }
        let dx = max(0, min(margin, (bounds.width - minimumWidth) / 2))
        let dy = max(0, min(margin, (bounds.height - minimumHeight) / 2))
        let available = bounds.insetBy(dx: dx, dy: dy)
        guard width == .limited else { return available }
        let percent = limit.isFinite ? min(100, max(50, limit)) : 80
        let target = max(minimumWidth, available.width * percent / 100)
        return available.insetBy(dx: max(0, (available.width - target) / 2), dy: 0)
    }

    struct Backdrop: Decodable {
        let key, label, pattern: String
        struct Stop: Decodable {
            let key: String
            let at: CGFloat
        }
        struct Layer: Decodable {
            let x, y: CGFloat
            let rx, ry, length: CGFloat?
            let stops: [Stop]
        }
        struct Tile: Decodable {
            struct Stroke: Decodable {
                let x1, y1, x2, y2, weight: CGFloat
                let ink: String
            }
            struct Dot: Decodable {
                let x, y, radius: CGFloat
                let ink: String
            }
            let size, opacity: CGFloat
            let strokes: [Stroke]
            let dots: [Dot]

            func draw(in bounds: NSRect, design: UKDesign, context: CGContext) {
                let image = NSImage(size: NSSize(width: size, height: size), flipped: true) { _ in
                    for stroke in strokes {
                        design.nsColor(stroke.ink)?.setStroke()
                        let path = NSBezierPath()
                        path.lineWidth = stroke.weight
                        path.move(to: NSPoint(x: stroke.x1, y: stroke.y1))
                        path.line(to: NSPoint(x: stroke.x2, y: stroke.y2))
                        path.stroke()
                    }
                    for dot in dots {
                        design.nsColor(dot.ink)?.setFill()
                        NSBezierPath(
                            ovalIn: NSRect(
                                x: dot.x - dot.radius, y: dot.y - dot.radius,
                                width: 2 * dot.radius, height: 2 * dot.radius)
                        ).fill()
                    }
                    return true
                }
                context.saveGState()
                context.setAlpha(opacity)
                NSColor(patternImage: image).setFill()
                bounds.fill()
                context.restoreGState()
            }
        }
        let tile: Tile?
        let layers: [Layer]
        static func draw(_ art: Backdrop?, in bounds: NSRect, design: UKDesign, step: CGFloat) {
            guard step > 0, !bounds.isEmpty, let ctx = NSGraphicsContext.current?.cgContext else { return }
            design.nsColor("bg")?.setFill()
            bounds.fill()
            art?.drawArt(in: bounds, design: design, step: step, context: ctx)
        }

        private func drawArt(in bounds: NSRect, design: UKDesign, step: CGFloat, context ctx: CGContext) {
            if let tile {
                tile.draw(in: bounds, design: design, context: ctx)
            } else if !pattern.isEmpty {
                ctx.saveGState()
                ctx.setAlpha(0.55)
                let scope = pattern == "scope"
                ctx.setStrokeColor((design.nsColor(scope ? "accent" : "line-strong") ?? .labelColor).cgColor)
                if pattern == "dots" {
                    ctx.setFillColor((design.nsColor("line-strong") ?? .labelColor).cgColor)
                    for x in stride(from: step / 2, to: bounds.width, by: step) {
                        for y in stride(from: step / 2, to: bounds.height, by: step) {
                            ctx.fill(CGRect(x: x, y: y, width: 1, height: 1))
                        }
                    }
                } else {
                    if scope {
                        for x in stride(from: step / 2, to: bounds.width, by: step) {
                            ctx.move(to: CGPoint(x: x, y: 0))
                            ctx.addLine(to: CGPoint(x: x, y: bounds.height))
                        }
                        for y in stride(from: step / 2, to: bounds.height, by: step) {
                            ctx.move(to: CGPoint(x: 0, y: y))
                            ctx.addLine(to: CGPoint(x: bounds.width, y: y))
                        }
                        ctx.strokePath()
                    }
                    for radius in stride(from: step, to: bounds.width + bounds.height, by: step) {
                        ctx.strokeEllipse(
                            in: CGRect(
                                x: bounds.width * 0.85 - radius, y: bounds.height * 0.08 - radius,
                                width: 2 * radius, height: 2 * radius))
                    }
                }
                ctx.restoreGState()
            }
            for layer in layers {
                var colors: [CGColor] = []
                for stop in layer.stops {
                    if let color = design.nsColor(stop.key) {
                        colors.append(color.cgColor)
                    } else if let last = colors.last?.copy(alpha: 0) {
                        colors.append(last)
                    }
                }
                guard colors.count == layer.stops.count,
                    let gradient = CGGradient(
                        colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                        colors: colors as CFArray, locations: layer.stops.map(\.at))
                else { continue }
                ctx.saveGState()
                let options: CGGradientDrawingOptions = [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                if let length = layer.length {
                    let span = abs(layer.x) * bounds.width + abs(layer.y) * bounds.height
                    let dx = layer.x * span
                    let dy = layer.y * span
                    let start = CGPoint(x: bounds.midX - dx / 2, y: bounds.midY - dy / 2)
                    let end = CGPoint(x: start.x + dx * length, y: start.y + dy * length)
                    ctx.drawLinearGradient(gradient, start: start, end: end, options: options)
                } else if let rx = layer.rx, let ry = layer.ry {
                    ctx.translateBy(x: layer.x * bounds.width, y: layer.y * bounds.height)
                    ctx.scaleBy(x: rx * bounds.width, y: ry * bounds.height)
                    ctx.drawRadialGradient(
                        gradient, startCenter: .zero, startRadius: 0,
                        endCenter: .zero, endRadius: 1, options: options)
                }
                ctx.restoreGState()
            }
        }

        func isValid(for design: UKDesign) -> Bool {
            guard !key.isEmpty, !label.isEmpty else { return false }
            if let tile {
                return tile.size >= 1 && tile.size <= 1024 && (0...1).contains(tile.opacity)
                    && tile.strokes.allSatisfy { design.colors[$0.ink] != nil && $0.weight > 0 }
                    && tile.dots.allSatisfy { design.colors[$0.ink] != nil && $0.radius > 0 }
            }
            if !pattern.isEmpty { return ["dots", "scope", "topo"].contains(pattern) }
            guard !layers.isEmpty else { return key == "plain" }
            return layers.allSatisfy { layer in
                let positions = layer.stops.map(\.at)
                return ((layer.length ?? 0) > 0 || ((layer.rx ?? 0) > 0 && (layer.ry ?? 0) > 0))
                    && positions.count >= 2 && positions == positions.sorted()
                    && positions.allSatisfy { (0...1).contains($0) }
                    && layer.stops.first?.key != ""
                    && layer.stops.allSatisfy { $0.key.isEmpty || design.colors[$0.key] != nil }
            }
        }
    }

    @MainActor protocol WarningSource {
        var hasWarning: Bool { get }
    }

    @MainActor protocol SelectionObserver {
        func updateSelection(_ selected: Bool)
    }

    final class Row: NSTableRowView {
        private var hasWarning: Bool {
            subviews.contains { ($0 as? WarningSource)?.hasWarning == true }
        }

        private func drawWarningRule() {
            guard hasWarning, let color = style.nsColor("warning") else { return }
            color.setFill()
            NSRect(x: bounds.minX, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
        }

        var style: UKDesign!
        var macLine: CGFloat?
        var radius: CGFloat = 0
        var designKey = ""
        var marker: Bool { ["graphite", "signature", "memphis"].contains(designKey) }
        override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
        override var isSelected: Bool {
            didSet {
                needsDisplay = true
                if macLine != nil {
                    for case let cell as SelectionObserver in subviews { cell.updateSelection(isSelected) }
                }
            }
        }

        private func drawMacFill(_ role: String) {
            style.nsColor(role)?.setFill()
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).fill()
        }

        override func drawBackground(in dirtyRect: NSRect) {
            super.drawBackground(in: dirtyRect)
            if let macLine {
                if hasWarning && !isSelected {
                    drawMacFill("warning-bg")
                } else {
                    UKFrame.drawMacSeparator(in: bounds, design: style, lineWidth: macLine, window: window)
                }
            } else if hasWarning, let color = style.nsColor("warning-bg") {
                color.setFill()
                bounds.fill()
                drawWarningRule()
            } else if designKey == "markup" {
                let rule = NSBezierPath()
                rule.move(to: NSPoint(x: 0, y: bounds.maxY - 1))
                rule.line(to: NSPoint(x: bounds.width, y: bounds.maxY - 1))
                rule.setLineDash([bounds.height / 12, bounds.height / 12], count: 2, phase: 0)
                style.nsColor("line-strong")?.setStroke()
                rule.stroke()
            } else if radius < 3 || marker {
                style.nsColor("line")?.setFill()
                NSRect(x: 0, y: bounds.maxY - 1, width: bounds.width, height: 1).fill()
            }
        }
        override func drawSelection(in dirtyRect: NSRect) {
            if macLine != nil {
                drawMacFill("selected")
                return
            }
            defer { drawWarningRule() }
            let rect = bounds.insetBy(dx: 0, dy: 1)
            style.nsColor("selected")?.setFill()
            NSBezierPath(roundedRect: rect, xRadius: radius, yRadius: radius).fill()
            if designKey == "drafting" {
                NSGraphicsContext.saveGraphicsState()
                rect.clip()
                let stripe = NSBezierPath()
                let step = max(1, rect.height / 6)
                stripe.lineWidth = step / 4
                for x in stride(from: -rect.height, to: rect.width, by: step) {
                    stripe.move(to: NSPoint(x: x, y: rect.minY))
                    stripe.line(to: NSPoint(x: x + rect.height, y: rect.maxY))
                }
                style.nsColor("hover")?.setStroke()
                stripe.stroke()
                NSGraphicsContext.restoreGraphicsState()
            }
            if isSelected {
                style.nsColor("accent")?.setFill()
                NSRect(x: 0, y: rect.minY, width: max(2, rect.height / 9), height: rect.height).fill()
            }
        }

    }

}

@available(macOS 15, *)
extension UKFrame {
    /// Отдайте приложению состояние рамки и содержимое. В AppKit установите результат в NSHostingView.
    @MainActor public func wrap<Sidebar: View, Header: View, Footer: View, Content: View>(
        state: Binding<State>, minimumSize: CGSize = .zero, showsCommandBar: Bool = true,
        @ViewBuilder sidebar: () -> Sidebar, @ViewBuilder header: () -> Header,
        @ViewBuilder footer: () -> Footer, @ViewBuilder content: () -> Content
    ) -> some View {
        Window(frame: self, state: state, minimumSize: minimumSize, showsCommandBar: showsCommandBar,
               sidebar: sidebar(),
               header: header(), footer: footer(), content: content())
    }

    /// Размеры окна в пунктах при заданном системном шрифте.
    public struct MacMetrics: Sendable {
        private let scale: CGFloat

        public init(font: NSFont? = nil) {
            scale = (font ?? .preferredFont(forTextStyle: .body)).pointSize / Self.baseFont
        }

        private static let baseFont: CGFloat = 13
        public var `sidebarWidth`: CGFloat { max(1, (230 * scale).rounded()) }
        public var `barHeight`: CGFloat { max(1, (76 * scale).rounded()) }
        public var `actionSize`: CGFloat { max(1, (36 * scale).rounded()) }
        public var `inset`: CGFloat { max(1, (24 * scale).rounded()) }
        public var `gap`: CGFloat { max(1, (8 * scale).rounded()) }
        public var `compactGap`: CGFloat { max(1, (4 * scale).rounded()) }
        public var `toolbarGap`: CGFloat { max(1, (12 * scale).rounded()) }
        public var `segmentInset`: CGFloat { max(1, (16 * scale).rounded()) }
        public var `segmentFont`: CGFloat { max(1, (13 * scale).rounded()) }
        public var `segmentPadding`: CGFloat { max(1, (2 * scale).rounded()) }
        public var `headingSize`: CGFloat { max(1, (20 * scale).rounded()) }
        public var `secondarySize`: CGFloat { max(1, (12 * scale).rounded()) }
        public var `sidebarInset`: CGFloat { max(1, (13 * scale).rounded()) }
        public var `sidebarTop`: CGFloat { max(1, (15 * scale).rounded()) }
        public var `deviceHeight`: CGFloat { max(1, (52 * scale).rounded()) }
        public var `deviceNameSize`: CGFloat { max(1, (15 * scale).rounded()) }
        public var `deviceGap`: CGFloat { max(1, (28 * scale).rounded()) }
        public var `statusDot`: CGFloat { max(1, (7 * scale).rounded()) }
        public var `footerNoticeHeight`: CGFloat { max(1, (51 * scale).rounded()) }
        public var `footerGap`: CGFloat { max(1, (14 * scale).rounded()) }
        public var `footerActionInset`: CGFloat { max(1, (18 * scale).rounded()) }
        public var `resumeWidth`: CGFloat { max(1, (454 * scale).rounded()) }
        public var `resumeProgressHeight`: CGFloat { max(1, (5 * scale).rounded()) }
        public var `folderIconSize`: CGFloat { max(1, (20 * scale).rounded()) }
        public var `sidebarRadius`: CGFloat { max(1, (11 * scale).rounded()) }
        public var `tableInset`: CGFloat { max(1, (17 * scale).rounded()) }
        public var `tableHeaderHeight`: CGFloat { max(1, (33 * scale).rounded()) }
        public var `fileRowHeight`: CGFloat { max(1, (52 * scale).rounded()) }
        public var `fileRowRadius`: CGFloat { max(1, (9 * scale).rounded()) }
        public var `fileStatusSize`: CGFloat { max(1, (17 * scale).rounded()) }
        public var `fileStatusTextSize`: CGFloat { max(1, (13 * scale).rounded()) }
        public var `fileStatusGap`: CGFloat { max(1, (6 * scale).rounded()) }
        public var `compactRowHeight`: CGFloat { max(1, (32 * scale).rounded()) }
        public var `compactGroupHeight`: CGFloat { max(1, (40 * scale).rounded()) }
        public var `previewWidth`: CGFloat { max(1, (40 * scale).rounded()) }
        public var `previewHeight`: CGFloat { max(1, (32 * scale).rounded()) }
        public var `previewGap`: CGFloat { max(1, (11 * scale).rounded()) }
        public var `fileNameSize`: CGFloat { max(1, (14 * scale).rounded()) }
        public var `fileCaptionSize`: CGFloat { max(1, (11 * scale).rounded()) }
        public var `markWidth`: CGFloat { max(1, (41 * scale).rounded()) }
        public var `minimumNameWidth`: CGFloat { max(1, (170 * scale).rounded()) }
        public var `typeWidth`: CGFloat { max(1, (78 * scale).rounded()) }
        public var `modifiedWidth`: CGFloat { max(1, (147 * scale).rounded()) }
        public var `sizeWidth`: CGFloat { max(1, (96 * scale).rounded()) }
        public var `qualityWidth`: CGFloat { max(1, (145 * scale).rounded()) }
        public var `copyWidth`: CGFloat { max(1, (136 * scale).rounded()) }
        public var `dialogWidth`: CGFloat { max(1, (456 * scale).rounded()) }
        public var `dialogResultWidth`: CGFloat { max(1, (490 * scale).rounded()) }
        public var `dialogHistoryWidth`: CGFloat { max(1, (550 * scale).rounded()) }
        public var `dialogInset`: CGFloat { max(1, (28 * scale).rounded()) }
        public var `dialogGap`: CGFloat { max(1, (20 * scale).rounded()) }
        public var `dialogRadius`: CGFloat { max(1, (24 * scale).rounded()) }
        public var `dialogGroupInset`: CGFloat { max(1, (15 * scale).rounded()) }
        public var `dialogGroupRadius`: CGFloat { max(1, (14 * scale).rounded()) }
        public var `dialogRowHeight`: CGFloat { max(1, (36 * scale).rounded()) }
        public var `dialogResultRowHeight`: CGFloat { max(1, (46 * scale).rounded()) }
        public var `dialogDetailHeight`: CGFloat { max(1, (56 * scale).rounded()) }
        public var `dialogButtonInset`: CGFloat { max(1, (14 * scale).rounded()) }
        public var `dialogButtonWidth`: CGFloat { max(1, (98 * scale).rounded()) }
        public var `dialogButtonHeight`: CGFloat { max(1, (32 * scale).rounded()) }
        public var `dialogSummarySize`: CGFloat { max(1, (18 * scale).rounded()) }
        public var `lineWidth`: CGFloat { max(1, (1 * scale).rounded()) }
        static let navigationOpacity: [String: Double] = [
            "lens": 0.92,
            "crisp": 1,
            "graphite": 1,
            "porcelain": 1,
            "spectrum": 1,
            "studio": 1,
            "atlas": 1,
            "prism": 1,
            "terminal": 1,
            "osnova": 1,
            "markup": 1,
            "swiss": 1,
            "signature": 1,
            "drafting": 1,
            "nightlight": 1,
            "bauhaus": 1,
            "memphis": 1,
        ]
    }

    /// Для NSWindow с fullSizeContentView, скрытым заголовком и прозрачной строкой заголовка.
    /// Временная панель и режим фокуса используют тот же State, что и wrap.
    @MainActor public func macWindow<Sidebar: View, Header: View, Footer: View, Content: View>(
        state: Binding<State>, metrics: MacMetrics = MacMetrics(),
        @ViewBuilder sidebar: () -> Sidebar, @ViewBuilder header: () -> Header,
        @ViewBuilder footer: () -> Footer, @ViewBuilder content: () -> Content
    ) -> some View {
        let open = state.wrappedValue.visible(.sidebar)
        let toggle = SidebarButton(frame: self, state: state, metrics: metrics)
        return VStack(spacing: 0) {
            if !open {
                toggle.background(design.color("work"))
            }
            Window(frame: self, state: state, minimumSize: .zero, showsCommandBar: false,
                   sidebar: VStack(spacing: 0) {
                       if open { toggle }
                       sidebar()
                   }.frame(width: metrics.sidebarWidth),
                   header: header(), footer: footer(), content: content(), macMetrics: metrics)
        }
        .ignoresSafeArea()
    }

    private struct SidebarButton: View {
        let frame: UKFrame
        @Binding var state: State
        let metrics: MacMetrics

        var body: some View {
            let open = state.visible(.sidebar)
            let label = state.focus ? "Показать панели" :
                (open ? "Свернуть боковую панель" : "Показать боковую панель")
            HStack(spacing: metrics.gap) {
                Spacer(minLength: 0)
                if state.temporary == .sidebar {
                    Button("Закрепить", systemImage: "pin") { state.pin() }
                        .help("Закрепить открытую панель")
                }
                Button(label, systemImage: "sidebar.left") {
                    if state.focus { state.toggleFocus() } else { state.toggle(.sidebar) }
                }
                .keyboardShortcut("s", modifiers: [.control, .command])
                .accessibilityValue(open ? "Развёрнута" : "Свёрнута")
                .help(label)
            }
            .labelStyle(.iconOnly)
            .ukMacButtonStyle(WindowAction(frame: frame, side: metrics.actionSize, line: metrics.lineWidth))
            .padding(.horizontal, metrics.sidebarInset)
            .padding(.vertical, metrics.sidebarTop)
        }
    }

    // Состояние указателя принадлежит каждой кнопке, даже когда стиль задан всей панели.
    private struct ButtonSurface<S: InsettableShape>: ViewModifier {
        let design: UKDesign
        let shape: S
        let line: CGFloat
        let ink: String
        let fill: String?
        let edge: String?
        let pressed: Bool
        @Environment(\.isEnabled) private var enabled
        @Environment(\.ukCommandFocused) private var focused
        @Environment(\.colorSchemeContrast) private var contrast
        @SwiftUI.State private var hovering = false

        func body(content: Content) -> some View {
            let colors = ButtonPalette(ink, fill, edge, line)
                .resolved(enabled: enabled, hovering: hovering, pressed: pressed,
                          focused: focused, highContrast: contrast == .increased)
            content
                .foregroundStyle(colors.foreground(in: design) ?? .primary)
                .background(colors.fill.flatMap(design.color) ?? .clear, in: shape)
                .overlay(shape.strokeBorder(colors.edge.flatMap(design.color) ?? .clear,
                                            lineWidth: colors.width).allowsHitTesting(false))
                .contentShape([.interaction, .focusEffect], shape)
                .onHover { hovering = $0 }
        }
    }

    struct ButtonPalette: Equatable {
        let ink: String
        let fill: String?
        let edge: String?
        let width: CGFloat

        init(_ ink: String, _ fill: String?, _ edge: String?, _ width: CGFloat) {
            self.ink = ink
            self.fill = fill
            self.edge = edge
            self.width = width
        }

        func foreground(in design: UKDesign) -> Color? {
            // Значок можно приглушить сильнее подписи. Для текста сохраняем контраст AA.
            if ink == "line-strong", let fill, let text = design.nsColor(ink),
               let bg = design.nsColor(fill) {
                func luminance(_ color: NSColor) -> CGFloat {
                    func linear(_ channel: CGFloat) -> CGFloat {
                        channel <= 0.04045 ? channel / 12.92 : pow((channel + 0.055) / 1.055, 2.4)
                    }
                    return 0.2126 * linear(color.redComponent)
                        + 0.7152 * linear(color.greenComponent)
                        + 0.0722 * linear(color.blueComponent)
                }
                let a = luminance(text), b = luminance(bg)
                if (max(a, b) + 0.05) / (min(a, b) + 0.05) < 4.5 {
                    return design.color("text-muted")
                }
            }
            return design.color(ink)
        }

        func resolved(enabled: Bool, hovering: Bool, pressed: Bool,
                      focused: Bool = false, highContrast: Bool = false) -> Self {
            guard enabled else {
                let muted = highContrast ? "text-muted" : "line-strong"
                if fill == "tools" { return Self(muted, nil, "line", width) }
                return Self(fill == nil ? "text-muted" : muted, fill == nil ? nil : "surface",
                            edge == nil ? nil : "line", width)
            }
            if pressed {
                if let fill, fill == "danger" || ink == "danger" { return Self(fill, ink, "danger", width) }
                if fill == "accent" { return Self("on-accent", "text", "text", width) }
                return Self("on-accent", "accent", "accent", width)
            }
            let focusWidth = (highContrast ? 3 : 2) * width
            if hovering {
                // Указатель меняет заливку даже на кнопке с фокусом. Рамка остаётся одна.
                let stroke = focused ? focusWidth : width
                if fill == "accent" {
                    return Self("accent", "selected", focused ? "focus" : "accent", stroke)
                }
                if fill == "danger" || ink == "danger" {
                    return Self("danger", "work", focused ? "focus" : "danger", stroke)
                }
                if fill == "work" { return Self("accent", fill, focused ? "focus" : "accent", stroke) }
                return Self(ink, "selected", focused ? "focus" : "accent", stroke)
            }
            if focused {
                let outline = fill == "accent" || fill == "danger" ? ink : "focus"
                return Self(ink, fill, outline, focusWidth)
            }
            return self
        }
    }

    /// Для круглой команды с собственной иконкой, в том числе SVG.
    @MainActor public func macWindowButton(side: CGFloat? = nil, metrics: MacMetrics = MacMetrics()) -> some ButtonStyle {
        WindowAction(frame: self, side: side ?? metrics.actionSize, line: metrics.lineWidth)
    }

    private struct WindowAction: ButtonStyle {
        let frame: UKFrame
        let side: CGFloat
        let line: CGFloat

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .frame(width: side, height: side)
                .modifier(ButtonSurface(design: frame.design, shape: Circle(), line: line,
                                        ink: "text", fill: "tools", edge: "line", pressed: configuration.isPressed))
        }
    }

    private struct SidebarMaterial: NSViewRepresentable {
        let material: NSVisualEffectView.Material
        func makeNSView(context: Context) -> NSVisualEffectView {
            let view = NSVisualEffectView()
            view.blendingMode = .behindWindow
            return view
        }
        func updateNSView(_ view: NSVisualEffectView, context: Context) {
            view.material = material
        }
    }

    struct Navigation: View {
        let frame: UKFrame
        let reduceTransparency: Bool
        let increaseContrast: Bool

        var body: some View {
            let color = frame.design.color("navigation") ?? Color(nsColor: .windowBackgroundColor)
            if let material = frame.design.navigationMaterial(reduceTransparency: reduceTransparency,
                                                             increaseContrast: increaseContrast),
               let opacity = MacMetrics.navigationOpacity[frame.choice.key] {
                SidebarMaterial(material: material)
                    .overlay(color.opacity(opacity))
            } else {
                color
            }
        }
    }

    private struct Control: ButtonStyle {
        let frame: UKFrame
        let selected: Bool

        func makeBody(configuration: Configuration) -> some View {
            let side = frame.unit * frame.choice.controlCompact
            let radius = frame.choice.pill ? side / 2 : min(frame.unit * frame.choice.rounding, side / 2)
            let shape = RoundedRectangle(cornerRadius: radius, style: .circular)
            return configuration.label
                .font(.body.weight(.medium))
                .frame(width: side, height: side)
                .modifier(ButtonSurface(design: frame.design, shape: shape, line: MacMetrics().lineWidth,
                                        ink: selected ? "on-accent" : "text",
                                        fill: selected ? "accent" : "surface",
                                        edge: selected ? "accent" : "line-strong", pressed: configuration.isPressed))
        }
    }

    private struct Window<Sidebar: View, Header: View, Footer: View, Content: View>: View {
        let frame: UKFrame
        @Binding var state: State
        let minimumSize: CGSize
        let showsCommandBar: Bool
        let sidebar: Sidebar
        let header: Header
        let footer: Footer
        let content: Content
        var macMetrics: MacMetrics? = nil
        @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
        @Environment(\.colorSchemeContrast) private var contrast
        @FocusState private var active: Panel?
        @SwiftUI.State private var previous: Panel?

        var body: some View {
            GeometryReader { proxy in
                let bounds = CGRect(origin: .zero, size: proxy.size)
                let rect = frame.contentRect(in: bounds, state: state,
                    minimumWidth: minimumSize.width, minimumHeight: minimumSize.height, unit: frame.unit)
                let corner = rect == bounds ? 0 : frame.choice.corner * frame.unit
                let outline = RoundedRectangle(cornerRadius: corner, style: .continuous)
                ZStack {
                    Wallpaper(frame: frame, state: $state, visible: state.showsBackdrop && rect != bounds,
                              sidebar: macMetrics.map {
                                  CGRect(x: rect.minX, y: rect.minY, width: min(rect.width, $0.sidebarWidth),
                                         height: rect.height)
                              })
                        .accessibilityHidden(true).allowsHitTesting(false)
                    Regions(state: state) {
                        VStack(spacing: 0) { content }.frame(maxWidth: .infinity, maxHeight: .infinity)
                            .modifier(ScrollRegion(color: frame.design.nsColor("work") ?? .windowBackgroundColor,
                                                   depth: frame.rowHeight / 2))
                        surface(.sidebar, sidebar)
                        surface(.header, header)
                        surface(.footer, footer)
                        if showsCommandBar { rail(width: rect.width) }
                    }
                    .frame(width: rect.width, height: rect.height)
                    .background(frame.design.color("work"))
                    .clipShape(outline)
                    .overlay(outline.strokeBorder(frame.design.color("line") ?? .clear,
                                                  lineWidth: corner > 0 ? 1 : 0).allowsHitTesting(false))
                    .foregroundStyle(frame.design.color("text") ?? .primary)
                    .tint(frame.design.color("accent"))
                }
                .frame(width: proxy.size.width, height: proxy.size.height)
            }
            .onKeyPress(.escape) {
                let panel = state.temporary ?? previous
                guard state.dismiss() else { return .ignored }
                if showsCommandBar { active = panel }
                return .handled
            }
        }

        private func surface(_ panel: Panel, _ view: some View) -> some View {
            let overlay = state.temporary == panel
            let role = panel == .sidebar ? "navigation" : "tools"
            return VStack(spacing: 0) { view }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .modifier(ScrollRegion(color: frame.design.nsColor(overlay ? "popup" : role) ?? .windowBackgroundColor,
                                       depth: frame.rowHeight / 2))
                .background {
                    if let macMetrics, panel == .sidebar, state.visible(panel) {
                        Navigation(frame: frame, reduceTransparency: reduceTransparency,
                                   increaseContrast: contrast == .increased)
                            .overlay(alignment: .trailing) {
                                Rectangle().fill(frame.design.color("line") ?? .secondary)
                                    .frame(width: macMetrics.lineWidth)
                            }
                            .accessibilityHidden(true).allowsHitTesting(false)
                    } else {
                        frame.design.color(overlay ? "popup" : role)
                    }
                }
                .overlay {
                    if overlay {
                        Rectangle().strokeBorder(frame.design.color("line-strong") ?? .primary)
                            .allowsHitTesting(false)
                    }
                }
                .clipped()
                .opacity(state.visible(panel) ? 1 : 0)
                .allowsHitTesting(state.visible(panel))
                .disabled(!state.visible(panel))
                .accessibilityHidden(!state.visible(panel))
                .zIndex(overlay ? 1 : 0)
        }

        private func button(_ panel: Panel, _ title: String) -> some View {
            let open = state.visible(panel)
            return Button { state.toggle(panel) } label: {
                Label(title + " панель", systemImage: panel.symbol)
            }
            .buttonStyle(Control(frame: frame, selected: open))
            .focused($active, equals: panel)
            .help((open ? "Свернуть " : "Показать ") + "панель «" + title + "»")
            .accessibilityValue(open ? "Развёрнута" : "Свёрнута")
        }

        private var spacing: CGFloat { frame.choice.gap * frame.unit }

        private var appearance: some View {
            HStack(spacing: spacing) {
                Picker("Ширина", selection: $state.width) {
                    Label("Во всю ширину", systemImage: "arrow.left.and.right").tag(Width.full)
                    Label("С отступами", systemImage: "rectangle.inset.filled").tag(Width.inset)
                    Label("Ограниченная", systemImage: "arrow.right.and.line.vertical.and.arrow.left").tag(Width.limited)
                }.pickerStyle(.segmented).labelsHidden()
                if state.width == .limited {
                    Slider(value: $state.limit, in: 50...100) { Text("Доля ширины") }
                        .labelsHidden().frame(width: frame.unit * 8)
                }
                Toggle(isOn: $state.showsBackdrop) {
                    Label("Показывать фон", systemImage: "photo")
                }.toggleStyle(.button).help("Показывать фон")
            }
            .labelStyle(.iconOnly)
            .fixedSize()
        }

        @SwiftUI.State private var showingAppearance = false

        @ViewBuilder private var panelActions: some View {
            if state.temporary != nil {
                Button { state.pin() } label: { Label("Закрепить", systemImage: "pin") }
                    .help("Закрепить открытую панель")
            }
            if Header.self != EmptyView.self { button(.header, "Верхняя") }
            if Sidebar.self != EmptyView.self { button(.sidebar, "Боковая") }
            if Footer.self != EmptyView.self { button(.footer, "Нижняя") }
        }

        private func rail(width: CGFloat) -> some View {
            let count = [Header.self != EmptyView.self, Sidebar.self != EmptyView.self,
                         Footer.self != EmptyView.self].filter { $0 }.count
            // Резервируем место для настроек, закрепления и фокуса заранее.
            let step = frame.unit * frame.choice.controlCompact + spacing
            let compact = width < CGFloat(count + 3) * step + frame.unit * frame.choice.padding * 2
            return HStack(spacing: spacing) {
                if !state.focus {
                    ViewThatFits(in: .horizontal) {
                        Text(frame.design.label)
                            .font(Font(frame.headingFont))
                            .textCase(frame.choice.uppercase ? .uppercase : nil)
                            .fixedSize()
                        Color.clear.frame(width: 0, height: 0)
                    }
                    Spacer(minLength: 0)
                    ViewThatFits(in: .horizontal) {
                        appearance
                        Button { showingAppearance.toggle() } label: {
                            Label("Ширина и фон", systemImage: "slider.horizontal.3")
                        }
                        .help("Ширина и фон")
                        .popover(isPresented: $showingAppearance) { appearance.padding() }
                    }
                    .layoutPriority(1)
                    if compact && count > 0 {
                        Menu {
                            panelActions.labelStyle(.titleAndIcon)
                        } label: {
                            Label("Панели", systemImage: "rectangle.split.3x1")
                        }
                        .help("Панели")
                        .fixedSize()
                    } else {
                        panelActions
                    }
                } else {
                    Spacer(minLength: 0)
                }
                Button {
                    if !state.focus { previous = state.temporary ?? active }
                    state.toggleFocus()
                    if !state.focus { active = previous }
                } label: {
                    Label(state.focus ? "Показать панели" : "Фокус", systemImage: UKFrame.focusSymbol)
                }
                .buttonStyle(Control(frame: frame, selected: state.focus))
                .help(state.focus ? "Показать панели (Esc)" : "Фокус. Скрыть панели")
                .accessibilityValue(state.focus ? "Включён" : "Выключен")
            }
            .labelStyle(.iconOnly)
            .padding(.horizontal, frame.unit * frame.choice.padding)
            .padding(.vertical, spacing)
            .background(frame.design.color("tools"))
        }
    }

    /// Один и тот же экземпляр каждой области остаётся в дереве при сворачивании и закреплении.
    private struct Regions: Layout {
        let state: State

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            proposal.replacingUnspecifiedDimensions()
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let width = bounds.width
            let commands = subviews.dropFirst(4).first
            let rail = commands?.sizeThatFits(.init(width: width, height: nil)).height ?? 0
            let height = max(0, bounds.height - rail)
            let sidebar = min(width, subviews[1].sizeThatFits(.init(width: nil, height: height)).width)
            let left = state.visible(.sidebar) && state.temporary != .sidebar ? sidebar : 0
            let main = max(0, width - left)
            let header = min(height, subviews[2].sizeThatFits(.init(width: main, height: nil)).height)
            let footer = min(height, subviews[3].sizeThatFits(.init(width: main, height: nil)).height)
            let top = state.visible(.header) && state.temporary != .header ? header : 0
            let bottom = state.visible(.footer) && state.temporary != .footer ? footer : 0
            func place(_ i: Int, _ x: CGFloat, _ y: CGFloat, _ w: CGFloat, _ h: CGFloat) {
                subviews[i].place(at: CGPoint(x: bounds.minX + x, y: bounds.minY + y),
                                  anchor: .topLeading, proposal: .init(width: w, height: h))
            }
            commands?.place(at: bounds.origin, anchor: .topLeading, proposal: .init(width: width, height: rail))
            place(0, left, rail + top, main, max(0, height - top - bottom))
            place(1, 0, rail, sidebar, height)
            place(2, left, rail, main, header)
            place(3, left, rail + height - footer, main, footer)
        }
    }

    private struct Wallpaper: NSViewRepresentable {
        let frame: UKFrame
        @Binding var state: State
        let visible: Bool
        let sidebar: CGRect?

        func makeNSView(context: Context) -> Surface { Surface() }

        func updateNSView(_ view: Surface, context: Context) {
            view.source = frame
            view.visible = visible
            view.sidebar = sidebar
            view.needsDisplay = true
            view.track(state: $state)
        }

        static func dismantleNSView(_ view: Surface, coordinator: ()) {
            view.stopTracking(restore: false)
        }

        final class Surface: NSView {
            var source: UKFrame?
            var visible = false
            var sidebar: CGRect?
            private var monitor: Any?
            private var clickedOutside = false
            private weak var previous: NSResponder?

            // Вложенный NSView может забрать Escape в keyDown до SwiftUI.
            // Локальный обработчик работает только в окне своей рамки.
            func track(state: Binding<State>) {
                guard state.wrappedValue.focus || state.wrappedValue.temporary != nil else {
                    stopTracking(restore: true)
                    return
                }
                guard monitor == nil else { return }
                previous = window?.firstResponder
                let mask: NSEvent.EventTypeMask = [.keyDown, .leftMouseDown, .leftMouseUp]
                monitor = NSEvent.addLocalMonitorForEvents(matching: mask) { [weak self] event in
                    guard let self, let window = self.window, event.window === window,
                          !self.isHiddenOrHasHiddenAncestor, window.attachedSheet == nil else { return event }
                    if event.type != .keyDown {
                        self.handleClick(event, state: state)
                        return event
                    }
                    guard event.keyCode == 53, !event.isARepeat,
                          event.modifierFlags.intersection([.command, .control, .option, .shift]).isEmpty,
                          (window.firstResponder as? NSTextView)?.hasMarkedText() != true,
                          state.wrappedValue.dismiss() else { return event }
                    return nil
                }
            }

            private func handleClick(_ event: NSEvent, state: Binding<State>) {
                guard state.wrappedValue.temporary == .sidebar, let sidebar else { return }
                if event.type == .leftMouseDown {
                    let point = convert(event.locationInWindow, from: nil)
                    clickedOutside = bounds.contains(point) && !sidebar.contains(point)
                }
                guard clickedOutside else { return }
                // Пока кнопка нажата, новое расположение шапки могло бы сдвинуть цель.
                // AppKit иногда забирает mouseUp в собственном цикле обработки mouseDown.
                let released = event.type == .leftMouseUp
                DispatchQueue.main.async { [weak self] in
                    guard let self, self.clickedOutside, released || NSEvent.pressedMouseButtons & 1 == 0,
                          state.wrappedValue.temporary == .sidebar else { return }
                    self.stopTracking(restore: false)
                    state.wrappedValue.dismiss()
                }
            }

            func stopTracking(restore: Bool) {
                guard let monitor else { return }
                NSEvent.removeMonitor(monitor)
                self.monitor = nil
                clickedOutside = false
                defer { previous = nil }
                guard restore, let window, let view = previous as? NSView, view.window === window,
                      window.firstResponder !== view else { return }
                DispatchQueue.main.async { [weak window, weak view] in
                    guard let view, let window, view.window === window,
                          !view.isHiddenOrHasHiddenAncestor else { return }
                    window.makeFirstResponder(view)
                }
            }

            override var isFlipped: Bool { true }
            override func draw(_ dirtyRect: NSRect) {
                guard let source else { return }
                Backdrop.draw(visible ? source.wall : nil, in: bounds, design: source.design, step: source.unit)
            }
        }
    }
}

extension UKFrame {
    /// Рисуем только над областью документа, ниже системных полос и заголовка таблицы.
    /// Положение и размер полос по-прежнему определяет NSScrollView.
    @MainActor final class ScrollFade: NSView {
        private weak var document: NSView?
        private(set) var color = NSColor.clear
        private var depth: CGFloat = 0
        private(set) var top = false
        private(set) var bottom = false

        override var isFlipped: Bool { true }
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        @discardableResult
        static func attach(to scroll: NSScrollView, color: NSColor, depth: CGFloat) -> ScrollFade {
            let fade = scroll.subviews.compactMap { $0 as? ScrollFade }.first ?? ScrollFade()
            if fade.superview == nil {
                fade.setAccessibilityElement(false)
                scroll.addSubview(fade, positioned: .above, relativeTo: scroll.contentView)
            }
            if fade.color != color || fade.depth != depth {
                fade.color = color
                fade.depth = depth
                fade.needsDisplay = true
            }
            if fade.document !== scroll.documentView {
                fade.document = scroll.documentView
                let center = NotificationCenter.default
                center.removeObserver(fade)
                center.addObserver(fade, selector: #selector(refresh),
                                   name: NSView.boundsDidChangeNotification, object: scroll.contentView)
                for view in [scroll.contentView, scroll.documentView].compactMap({ $0 }) {
                    center.addObserver(fade, selector: #selector(refresh),
                                       name: NSView.frameDidChangeNotification, object: view)
                }
                NSWorkspace.shared.notificationCenter.removeObserver(fade)
                NSWorkspace.shared.notificationCenter.addObserver(fade, selector: #selector(refresh),
                    name: NSWorkspace.accessibilityDisplayOptionsDidChangeNotification, object: nil)
            }
            fade.refresh()
            return fade
        }

        @objc private func refresh() {
            guard let scroll = superview as? NSScrollView else { return }
            let clip = scroll.contentView
            if frame != clip.frame { frame = clip.frame }
            let accessibility = NSWorkspace.shared
            let threshold = 1 / (window?.backingScaleFactor ?? 1)
            let show = document != nil && !accessibility.accessibilityDisplayShouldIncreaseContrast
                && !accessibility.accessibilityDisplayShouldReduceTransparency
                && clip.documentRect.height - clip.bounds.height >= threshold
            let before = show && clip.bounds.minY - clip.documentRect.minY >= threshold
            let after = show && clip.documentRect.maxY - clip.bounds.maxY >= threshold
            let edges = clip.isFlipped ? (before, after) : (after, before)
            if (top, bottom) != edges {
                (top, bottom) = edges
                needsDisplay = true
            }
        }

        override func draw(_ dirtyRect: NSRect) {
            guard top || bottom, let gradient = NSGradient(starting: color, ending: color.withAlphaComponent(0))
            else { return }
            let height = min(depth, bounds.height / 4)
            if top { gradient.draw(from: .zero, to: NSPoint(x: 0, y: height)) }
            if bottom {
                gradient.draw(from: NSPoint(x: 0, y: bounds.maxY),
                              to: NSPoint(x: 0, y: bounds.maxY - height))
            }
        }
    }

    /// Ограничиваем поиск областью между фоном и передним планом конкретного региона SwiftUI.
    /// Замена списка внутри него не требует пересоздания рамки или перехвата событий.
    struct ScrollRegion: ViewModifier {
        let color: NSColor
        let depth: CGFloat
        @SwiftUI.State private var scope = Scope()

        init(color: NSColor, depth: CGFloat) {
            self.color = color
            self.depth = depth
        }

        func body(content: Content) -> some View {
            content
                .background(Marker(scope: scope, end: false, color: color, depth: depth)
                    .accessibilityHidden(true).allowsHitTesting(false))
                .overlay(Marker(scope: scope, end: true, color: color, depth: depth)
                    .accessibilityHidden(true).allowsHitTesting(false))
        }

        private struct Marker: NSViewRepresentable {
            let scope: Scope
            let end: Bool
            let color: NSColor
            let depth: CGFloat

            func makeNSView(context: Context) -> Anchor {
                let view = Anchor()
                view.scope = scope
                if end { scope.end = view } else { scope.start = view }
                return view
            }

            func updateNSView(_ view: Anchor, context: Context) {
                scope.color = color
                scope.depth = depth
                scope.schedule()
            }

            final class Anchor: NSView {
                weak var scope: Scope?

                override func viewDidMoveToWindow() {
                    super.viewDidMoveToWindow()
                    scope?.schedule()
                }
            }
        }

        @MainActor private final class Scope: NSObject {
            weak var start: NSView?
            weak var end: NSView?
            private weak var window: NSWindow?
            private var pending = false
            private var fades: [ScrollFade] = []
            var color = NSColor.clear
            var depth: CGFloat = 0

            func schedule() {
                guard !pending else { return }
                pending = true
                DispatchQueue.main.async { [weak self] in self?.connect() }
            }

            private func connect() {
                pending = false
                guard let window = start?.window, end?.window === window else {
                    NotificationCenter.default.removeObserver(self)
                    window = nil
                    for fade in fades { fade.removeFromSuperview() }
                    fades.removeAll()
                    return
                }
                if self.window !== window {
                    NotificationCenter.default.removeObserver(self)
                    self.window = window
                    NotificationCenter.default.addObserver(self, selector: #selector(update),
                        name: NSWindow.didUpdateNotification, object: window)
                }
                update()
            }

            @objc private func update() {
                guard let start, let end, let parent = start.ancestorShared(with: end) else { return }
                let previous = fades
                fades.removeAll(keepingCapacity: true)
                var inside = false
                for child in parent.subviews {
                    if end.isDescendant(of: child) { break }
                    if inside { visit(child) }
                    if start.isDescendant(of: child) { inside = true }
                }
                for fade in previous where !fades.contains(fade) { fade.removeFromSuperview() }
            }

            private func visit(_ view: NSView) {
                if let scroll = view as? NSScrollView {
                    guard !(scroll.documentView is NSTextView) else { return }
                    fades.append(ScrollFade.attach(to: scroll, color: color, depth: depth))
                } else {
                    for child in view.subviews { visit(child) }
                }
            }
        }
    }
}

@available(macOS 15, *)
extension UKFrame {
    public struct MacFilter<Value: Hashable>: Identifiable {
        public let id: Value
        public let title: String

        public init(_ id: Value, title: String) {
            self.id = id
            self.title = title
        }
    }

    /// Приложение хранит выбор фильтра и передаёт действия как Button с Label.
    @MainActor public func macToolbar<Value: Hashable, Actions: View>(
        title: String, subtitle: String?, filterTitle: String,
        filters: [MacFilter<Value>], selection: Binding<Value>,
        clearTitle: String?, canClear: Bool, clear: @escaping () -> Void,
        metrics: MacMetrics = MacMetrics(), @ViewBuilder actions: () -> Actions
    ) -> some View {
        MacToolbar(frame: self, metrics: metrics, title: title, subtitle: subtitle,
                   filterTitle: filterTitle, filters: filters, selection: selection,
                   clearTitle: clearTitle, canClear: canClear, clear: clear, actions: actions())
    }

    private struct MacToolbar<Value: Hashable, Actions: View>: View {
        let frame: UKFrame
        let metrics: MacMetrics
        let title: String
        let subtitle: String?
        let filterTitle: String
        let filters: [MacFilter<Value>]
        @Binding var selection: Value
        let clearTitle: String?
        let canClear: Bool
        let clear: () -> Void
        let actions: Actions
        @FocusState private var focusedFilter: Value?

        var body: some View {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: metrics.toolbarGap) {
                    heading(showClear: true).fixedSize(horizontal: true, vertical: false)
                    Spacer(minLength: 0)
                    if !filters.isEmpty { segments.fixedSize() }
                    roundActions.fixedSize()
                }
                if !filters.isEmpty {
                    HStack(spacing: metrics.toolbarGap) {
                        heading(showClear: true).fixedSize(horizontal: true, vertical: false)
                        Spacer(minLength: 0)
                        Menu {
                            filterChoices
                        } label: {
                            Label(currentFilter, systemImage: "line.3.horizontal.decrease")
                        }
                        .help(filterTitle)
                        .fixedSize()
                        roundActions.fixedSize()
                    }
                }
                HStack(spacing: metrics.toolbarGap) {
                    heading(showClear: false)
                    Spacer(minLength: 0)
                    Menu {
                        if !filters.isEmpty {
                            filterChoices
                            Divider()
                        }
                        if let clearTitle { clearButton(clearTitle) }
                        actions
                    } label: {
                        Label(menuTitle, systemImage: "ellipsis.circle")
                            .labelStyle(.iconOnly)
                    }
                    .accessibilityLabel(menuTitle)
                    .accessibilityValue(filters.isEmpty ? "" : currentFilter)
                    .help(menuTitle)
                    .fixedSize()
                }
            }
            .padding(.horizontal, metrics.inset)
            .frame(height: metrics.barHeight)
            .foregroundStyle(frame.design.color("text") ?? .primary)
            .background(frame.design.color("work"))
        }

        private func heading(showClear: Bool) -> some View {
            VStack(alignment: .leading, spacing: metrics.compactGap) {
                Text(title)
                    .font(.system(size: metrics.headingSize, weight: .bold))
                    .accessibilityAddTraits(.isHeader)
                    .lineLimit(1)
                    .help(title)
                if subtitle != nil || (showClear && clearTitle != nil) {
                    HStack(spacing: metrics.gap) {
                        if let subtitle {
                            Text(subtitle)
                                .foregroundStyle(frame.design.color("text-muted") ?? .secondary)
                                .lineLimit(1)
                                .help(subtitle)
                        }
                        if showClear, let clearTitle {
                            clearButton(clearTitle)
                                .ukMacButtonStyle(ClearAction(design: frame.design))
                        }
                    }
                    .font(.system(size: metrics.secondarySize))
                }
            }
        }

        private func clearButton(_ title: String) -> some View {
            Button(title, action: clear).disabled(!canClear)
        }

        private var menuTitle: String { filters.isEmpty ? "Действия" : "Фильтры и действия" }

        private var currentFilter: String {
            filters.first(where: { $0.id == selection })?.title ?? filterTitle
        }

        private var filterChoices: some View {
            ForEach(filters) { filter in
                Button {
                    selection = filter.id
                } label: {
                    if filter.id == selection {
                        Label(filter.title, systemImage: "checkmark")
                    } else {
                        Text(filter.title)
                    }
                }
                .accessibilityAddTraits(filter.id == selection ? .isSelected : [])
            }
        }

        private var segments: some View {
            HStack(spacing: 0) {
                ForEach(filters) { filter in
                    let selected = filter.id == selection
                    Button(filter.title) {
                        selection = filter.id
                    }
                    .buttonStyle(FilterSegment(frame: frame, metrics: metrics, selected: selected))
                    .accessibilityAddTraits(selected ? .isSelected : [])
                    .contentShape(.focusEffect, Capsule(style: .circular))
                    .environment(\.ukCommandFocused, focusedFilter == filter.id)
                    // Сохраняем прежний элемент до передачи фокуса новой кнопке.
                    .focusable(selected || focusedFilter == filter.id)
                    .focusEffectDisabled()
                    .focused($focusedFilter, equals: filter.id)
                    .onKeyPress(.leftArrow) { moveFilter(by: -1) }
                    .onKeyPress(.rightArrow) { moveFilter(by: 1) }
                }
            }
            .padding(metrics.segmentPadding)
            .background(frame.design.color("surface") ?? .clear, in: Capsule(style: .circular))
            .overlay(Capsule(style: .circular).strokeBorder(frame.design.color("line") ?? .secondary,
                                             lineWidth: metrics.lineWidth))
            .accessibilityElement(children: .contain)
            .task(id: selection) {
                guard let origin = focusedFilter, origin != selection else { return }
                let target = selection
                // Список переходов Tab обновляется при следующей отрисовке окна.
                try? await Task.sleep(for: .milliseconds(32))
                guard !Task.isCancelled, selection == target, focusedFilter == origin else { return }
                focusedFilter = target
            }
            .accessibilityLabel(filterTitle)
        }

        private func moveFilter(by step: Int) -> KeyPress.Result {
            guard let index = filters.firstIndex(where: { $0.id == selection }) else { return .ignored }
            let next = index + step
            if filters.indices.contains(next) {
                selection = filters[next].id
            }
            return .handled
        }

        private var roundActions: some View {
            HStack(spacing: metrics.gap) {
                actions
            }
            .labelStyle(.iconOnly)
            .ukMacButtonStyle(WindowAction(frame: frame, side: metrics.actionSize, line: metrics.lineWidth))
        }
    }

    private struct ClearAction: ButtonStyle {
        let design: UKDesign

        func makeBody(configuration: Configuration) -> some View {
            ClearLabel(design: design, configuration: configuration)
        }

        private struct ClearLabel: View {
            let design: UKDesign
            let configuration: ButtonStyleConfiguration
            @Environment(\.isEnabled) private var enabled
            @Environment(\.ukCommandFocused) private var focused
            @SwiftUI.State private var hovering = false

            var body: some View {
                configuration.label
                    .foregroundStyle(design.color(enabled ? (configuration.isPressed ? "text" : "accent")
                                                          : "text-muted") ?? .primary)
                    .underline(enabled && (hovering || configuration.isPressed || focused))
                    .background(enabled && focused ? design.color("selected") ?? .clear : .clear, in: Capsule())
                    .contentShape(.focusEffect, Capsule(style: .circular))
                    .onHover { hovering = $0 }
            }
        }
    }

    private struct FilterSegment: ButtonStyle {
        let frame: UKFrame
        let metrics: MacMetrics
        let selected: Bool

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.system(size: metrics.segmentFont, weight: .semibold))
                .padding(.horizontal, metrics.segmentInset)
                .frame(height: metrics.actionSize - 2 * metrics.segmentPadding)
                .modifier(ButtonSurface(design: frame.design, shape: Capsule(style: .circular),
                                        line: metrics.lineWidth, ink: "text", fill: selected ? "work" : nil,
                                        edge: selected ? "line-strong" : nil, pressed: configuration.isPressed))
        }
    }
}

@available(macOS 15, *)
extension UKFrame {
    /// Нижняя панель рабочей области. Команды и их доступность задаёт приложение.
    @MainActor public func macFooter<Destination: View, Summary: View, Action: View, Notice: View>(
        metrics: MacMetrics = MacMetrics(), showsNotice: Bool = false,
        @ViewBuilder destination: () -> Destination, @ViewBuilder summary: () -> Summary,
        @ViewBuilder action: () -> Action, @ViewBuilder notice: () -> Notice = { EmptyView() }
    ) -> some View {
        VStack(spacing: 0) {
            if showsNotice {
                notice()
                    .padding(.horizontal, metrics.inset)
                    .padding(.vertical, metrics.compactGap)
                    .frame(maxWidth: .infinity, minHeight: metrics.footerNoticeHeight, alignment: .leading)
                    .background(design.color("work"))
            }
            MacFooterRows(gap: metrics.footerGap) {
                HStack(spacing: 0) { destination() }
                HStack(spacing: metrics.footerGap) {
                    summary()
                    action().layoutPriority(1)
                }
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(.horizontal, metrics.inset)
            .padding(.vertical, metrics.gap)
            .frame(minHeight: metrics.barHeight)
            .background(design.color("tools"))
            .overlay(alignment: .top) {
                Rectangle().fill(design.color("line") ?? .clear)
                    .frame(height: metrics.lineWidth)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
        }
        .foregroundStyle(design.color("text") ?? .primary)
        .tint(design.color("accent"))
    }

    /// Стиль Button для основного действия в панели или диалоге.
    @MainActor public func macPrimaryButtonStyle(metrics: MacMetrics = MacMetrics()) -> some ButtonStyle {
        MacFooterButton(design: design, metrics: metrics, prominent: true)
    }

    /// Стиль Button для дополнительного действия в панели или диалоге.
    @MainActor public func macSecondaryButtonStyle(metrics: MacMetrics = MacMetrics()) -> some ButtonStyle {
        MacFooterButton(design: design, metrics: metrics, prominent: false)
    }

    private struct MacFooterButton: ButtonStyle {
        let design: UKDesign
        let metrics: MacMetrics
        let prominent: Bool

        func makeBody(configuration: Configuration) -> some View {
            configuration.label
                .font(.body.weight(.semibold))
                .padding(.horizontal, metrics.footerActionInset)
                .frame(minHeight: metrics.actionSize)
                .modifier(ButtonSurface(design: design, shape: Capsule(style: .circular),
                                        line: metrics.lineWidth, ink: prominent ? "on-accent" : "text",
                                        fill: prominent ? "accent" : "surface",
                                        edge: prominent ? "accent" : "line-strong", pressed: configuration.isPressed))
        }
    }

    // Перенос назначения сохраняет идентичность кнопок и их клавиатурный фокус.
    private struct MacFooterRows: Layout {
        let gap: CGFloat

        func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
            let (destination, trailing) = frames(width: proposal.width, subviews: subviews)
            return CGSize(width: trailing.maxX, height: max(destination.maxY, trailing.maxY))
        }

        func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
            let (destination, trailing) = frames(width: bounds.width, subviews: subviews)
            for (index, rect) in [destination, trailing].enumerated() {
                subviews[index].place(at: CGPoint(x: bounds.minX + rect.minX, y: bounds.minY + rect.minY),
                                      anchor: .topLeading, proposal: ProposedViewSize(rect.size))
            }
        }

        private func frames(width: CGFloat?, subviews: Subviews) -> (CGRect, CGRect) {
            let destination = subviews[0].sizeThatFits(.unspecified)
            let trailing = subviews[1].sizeThatFits(.unspecified)
            let gap = destination.width > 0 && trailing.width > 0 ? self.gap : 0
            let idealWidth = destination.width + gap + trailing.width
            let width = width.flatMap { $0.isFinite ? $0 : nil } ?? idealWidth
            let stacked = destination.width > 0 && trailing.width > 0 && width < idealWidth

            let destinationWidth = min(width, destination.width)
            let leading = subviews[0].sizeThatFits(.init(width: destinationWidth, height: nil))
            let trailingX = stacked ? 0 : min(width, destinationWidth + gap)
            let trailingWidth = width - trailingX
            let ending = subviews[1].sizeThatFits(.init(width: trailingWidth, height: nil))
            if stacked {
                return (CGRect(x: 0, y: 0, width: destinationWidth, height: leading.height),
                        CGRect(x: 0, y: leading.height + gap, width: trailingWidth, height: ending.height))
            }
            let height = max(leading.height, ending.height)
            return (CGRect(x: 0, y: (height - leading.height) / 2, width: destinationWidth, height: leading.height),
                    CGRect(x: trailingX, y: (height - ending.height) / 2,
                           width: trailingWidth, height: ending.height))
        }
    }
}

@available(macOS 15, *)
extension UKFrame {
    /// Контейнер внутри системного окна. Приложение управляет показом и фокусом.
    @MainActor public func macDialog<Content: View, Actions: View>(
        title: String, width: CGFloat? = nil, metrics: MacMetrics = MacMetrics(),
        @ViewBuilder content: () -> Content, @ViewBuilder actions: () -> Actions
    ) -> some View {
        MacDialog(design: design, title: title, width: width ?? metrics.dialogWidth,
                  metrics: metrics, content: content(), actions: actions())
    }

    /// Каждое дочернее представление занимает строку. Разделитель не меняет высоту.
    @MainActor public func macDialogGroup<Content: View>(
        metrics: MacMetrics = MacMetrics(), @ViewBuilder content: () -> Content
    ) -> some View {
        MacDialogGroup(design: design, metrics: metrics, content: content())
    }

    private struct MacDialogGroup<Content: View>: View {
        let design: UKDesign
        let metrics: MacMetrics
        let content: Content
        @Environment(\.displayScale) private var displayScale
        @Environment(\.colorSchemeContrast) private var contrast

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: metrics.dialogGroupRadius)
            let increasedContrast = contrast == .increased
            let line = design.color(increasedContrast ? "line-strong" : "line") ?? .secondary
            let lineWidth = increasedContrast ? metrics.lineWidth : metrics.lineWidth / displayScale
            VStack(spacing: 0) {
                Group(subviews: content) { rows in
                    ForEach(rows) { row in
                        row.frame(maxWidth: .infinity, alignment: .leading)
                            .frame(minHeight: metrics.dialogRowHeight)
                            .overlay(alignment: .top) {
                                if row.id != rows.first?.id {
                                    Rectangle().fill(line).frame(height: lineWidth)
                                        .allowsHitTesting(false)
                                }
                            }
                    }
                }
            }
            .padding(.horizontal, metrics.dialogGroupInset)
            .background(design.color("work") ?? .clear, in: shape)
            .overlay(shape.strokeBorder(design.color("line-strong") ?? line,
                                        lineWidth: lineWidth).allowsHitTesting(false))
        }
    }

    public enum MacDialogAction: Sendable { case primary, secondary, danger, destructive }

    @MainActor public func macDialogButton(_ action: MacDialogAction,
                                          metrics: MacMetrics = MacMetrics()) -> some ButtonStyle {
        MacDialogButton(design: design, action: action, metrics: metrics)
    }

    private struct MacDialogButton: ButtonStyle {
        let design: UKDesign
        let action: MacDialogAction
        let metrics: MacMetrics

        func makeBody(configuration: Configuration) -> some View {
            let foreground: String, background: String
            switch action {
            case .primary: (foreground, background) = ("on-accent", "accent")
            case .secondary: (foreground, background) = ("text", "popup")
            case .danger: (foreground, background) = ("danger-bg", "danger")
            case .destructive: (foreground, background) = ("danger", "danger-bg")
            }
            return configuration.label
                .font(.system(size: metrics.segmentFont, weight: .semibold))
                .padding(.horizontal, metrics.dialogButtonInset)
                .frame(minWidth: metrics.dialogButtonWidth, minHeight: metrics.dialogButtonHeight)
                .modifier(ButtonSurface(design: design, shape: Capsule(style: .circular),
                                        line: metrics.lineWidth, ink: foreground, fill: background,
                                        edge: "line", pressed: configuration.isPressed))
        }
    }

    private struct MacDialog<Content: View, Actions: View>: View {
        let design: UKDesign
        let title: String
        let width: CGFloat
        let metrics: MacMetrics
        let content: Content
        let actions: Actions
        @SwiftUI.State private var contentHeight: CGFloat?
        @SwiftUI.State private var isSheet = false

        var body: some View {
            let shape = RoundedRectangle(cornerRadius: metrics.dialogRadius)
            let surface = design.color("surface") ?? .clear
            VStack(spacing: metrics.dialogGap) {
                Text(title)
                    .font(.system(size: metrics.headingSize, weight: .bold))
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .accessibilityAddTraits(.isHeader)
                ScrollView {
                    VStack(alignment: .leading, spacing: metrics.toolbarGap) { content }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { contentHeight = $0 }
                }
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: contentHeight)
                .modifier(ScrollRegion(color: design.nsColor("surface") ?? .windowBackgroundColor,
                                       depth: metrics.dialogRowHeight / 2))
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: metrics.gap) { actions }
                    VStack(alignment: .trailing, spacing: metrics.gap) { actions }
                }
                .fixedSize(horizontal: false, vertical: true)
                .frame(maxWidth: .infinity, alignment: .trailing)
            }
            .padding(metrics.dialogInset)
            .frame(maxWidth: width)
            .font(.system(size: metrics.fileNameSize))
            .foregroundStyle(design.color("text") ?? .primary)
            .tint(design.color("accent"))
            .background {
                if !isSheet { shape.fill(surface) }
                SheetHost(isSheet: $isSheet).allowsHitTesting(false).accessibilityHidden(true)
            }
            .overlay {
                if !isSheet {
                    shape.strokeBorder(design.color("line") ?? .secondary, lineWidth: metrics.lineWidth)
                        .allowsHitTesting(false)
                }
            }
            .presentationBackground(surface)
        }
    }

    private struct SheetHost: NSViewRepresentable {
        @Binding var isSheet: Bool

        func makeNSView(context: Context) -> Marker {
            Marker { attached in isSheet = attached }
        }

        func updateNSView(_ view: Marker, context: Context) {}

        final class Marker: NSView {
            let onChange: (Bool) -> Void
            private var isSheet = false

            init(onChange: @escaping (Bool) -> Void) {
                self.onChange = onChange
                super.init(frame: .zero)
            }

            required init?(coder: NSCoder) { nil }

            override func viewDidMoveToWindow() {
                super.viewDidMoveToWindow()
                // AppKit связывает лист с окном после установки представления.
                DispatchQueue.main.async { [weak self] in self?.updateSheet() }
            }

            override func viewWillDraw() {
                super.viewWillDraw()
                if (window?.isSheet == true) != isSheet {
                    DispatchQueue.main.async { [weak self] in self?.updateSheet() }
                }
            }

            private func updateSheet() {
                let attached = window?.isSheet == true
                guard attached != isSheet else { return }
                isSheet = attached
                onChange(attached)
            }
        }
    }

}

@available(macOS 15, *)
extension UKFrame {
    public enum MacInlineAction: Sendable { case row, field, area, destination, link }

    /// Стиль добавляет поля по бокам строки и вокруг ссылки.
    /// У остальных кнопок приложение задаёт отступы внутри подписи.
    @MainActor public func macInlineButton(_ kind: MacInlineAction,
                                          metrics: MacMetrics = MacMetrics()) -> some ButtonStyle {
        InlineButton(design: design, kind: kind, metrics: metrics)
    }

    private struct InlineButton: ButtonStyle {
        let design: UKDesign
        let kind: MacInlineAction
        let metrics: MacMetrics

        func makeBody(configuration: Configuration) -> some View {
            Label(style: self, configuration: configuration)
        }

        private struct Label: View {
            let style: InlineButton
            let configuration: ButtonStyleConfiguration
            @Environment(\.isEnabled) private var enabled
            @Environment(\.ukCommandFocused) private var focused
            @Environment(\.colorSchemeContrast) private var contrast
            @SwiftUI.State private var hovering = false

            var body: some View {
                configuration.label
                    .modifier(InlineSurface(design: style.design, kind: style.kind, metrics: style.metrics,
                                            enabled: enabled, focused: focused, hovering: hovering,
                                            pressed: configuration.isPressed, contrast: contrast))
                    .onHover { hovering = $0 }
            }
        }
    }

    struct InlineSurface: ViewModifier {
        let design: UKDesign
        let kind: MacInlineAction
        let metrics: MacMetrics
        let enabled, focused, hovering, pressed: Bool
        let contrast: ColorSchemeContrast

        func body(content: Content) -> some View {
            let focus = enabled && focused
            let down = enabled && pressed
            let hot = enabled && hovering && !down
            let link = kind == .link
            let increased = contrast == .increased
            let shape = RoundedRectangle(cornerRadius: metrics.gap, style: .circular)
            let rest: String? = switch kind {
            case .field: "surface"
            case .destination: "hover"
            default: nil
            }
            let menu = kind == .field || kind == .destination
            let fill = down ? (menu ? "work" : "selected") : hot ? (menu ? "selected" : "hover") : rest
            let edge: String? = if focus { "focus" }
                else if down { "accent" }
                else if hot || (increased && kind == .field) { "line-strong" }
                else { nil }
            let width = focus ? (increased ? 3 : 2) * metrics.lineWidth : metrics.lineWidth
            let ink = enabled ? (link ? "accent" : "text") : "text-muted"
            let horizontal = kind == .row ? metrics.gap : link ? metrics.compactGap : 0
            let inset = kind == .row ? metrics.segmentPadding : 0

            content
                .foregroundStyle(design.color(ink) ?? .primary)
                .underline(link && (hot || down))
                .padding(.horizontal, horizontal)
                .padding(.vertical, link ? metrics.compactGap : 0)
                .background {
                    shape.fill(fill.flatMap(design.color) ?? .clear)
                        .padding(.vertical, inset)
                        .allowsHitTesting(false)
                }
                .overlay {
                    shape.strokeBorder(edge.flatMap(design.color) ?? .clear, lineWidth: width)
                        .padding(.vertical, inset)
                        .allowsHitTesting(false)
                }
                .contentShape(Rectangle())
        }
    }
}
