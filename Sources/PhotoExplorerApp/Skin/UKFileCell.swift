import AppKit

/// Одна ячейка имени на строку. Изображение и результаты работы передаёт приложение.
@available(macOS 15, *)
@MainActor
public final class UKFileCell: NSTableCellView, UKFrame.WarningSource {
    public enum Quality {
        case normal(String)
        case warning(String)
    }

    public enum Operation {
        case pending(String)
        case success(String)
    }

    /// Сохраните результат show вместе с запросом. Новое назначение ячейки отменяет старую доставку.
    @MainActor
    public final class Delivery {
        private weak var cell: UKFileCell?

        fileprivate init(_ cell: UKFileCell) { self.cell = cell }

        public func preview(_ image: NSImage) {
            guard let cell, cell.delivery === self, !cell.preview.isHidden else { return }
            cell.preview.image = image
        }

        public func status(quality: Quality, operation: Operation) {
            guard let cell, cell.delivery === self else { return }
            cell.status(quality, operation)
            guard cell.mac != nil, let row = cell.superview as? NSTableRowView else { return }
            for case let status as StatusCell in row.subviews {
                status.update(quality, operation)
            }
        }
    }

    private var delivery: Delivery?
    private final class Preview: NSImageView {
        var cropRadius: CGFloat?

        override func draw(_ dirtyRect: NSRect) {
            guard let radius = cropRadius, let image, !image.isTemplate,
                  image.size.width > 0, image.size.height > 0 else {
                super.draw(dirtyRect)
                return
            }
            let scale = max(bounds.width / image.size.width, bounds.height / image.size.height)
            let width = image.size.width * scale
            let height = image.size.height * scale
            let target = NSRect(x: bounds.midX - width / 2, y: bounds.midY - height / 2,
                                width: width, height: height)
            NSBezierPath(roundedRect: bounds, xRadius: radius, yRadius: radius).addClip()
            image.draw(in: target, from: .zero, operation: .sourceOver, fraction: 1,
                       respectFlipped: true, hints: nil)
        }
    }

    private let preview = Preview()
    private let name = NSTextField(labelWithString: "")
    private let caption = NSTextField(labelWithString: "")
    private let warning = NSImageView()
    private let reason = NSTextField(labelWithString: "")
    private let success = NSImageView()
    private var gap: CGFloat = 0
    private var mac: UKFrame.MacMetrics?
    private(set) var hasWarning = false

    /// Включайте только при скрытой колонке качества в окне macOS.
    public var showsInlineWarning = false {
        didSet {
            guard mac != nil else { return }
            warning.isHidden = !hasWarning || !showsInlineWarning
            needsLayout = true
        }
    }

    public override init(frame: NSRect) {
        super.init(frame: frame)
        setAccessibilityElement(true)
        setAccessibilityRole(.staticText)
        setAccessibilityChildren([])
        for view in [preview, name, caption, warning, reason, success] {
            view.setAccessibilityElement(false)
            addSubview(view)
        }
        for field in [name, caption, reason] {
            field.maximumNumberOfLines = 1
            field.lineBreakMode = field === name ? .byTruncatingMiddle : .byTruncatingTail
        }
        for image in [preview, warning, success] { image.imageScaling = .scaleProportionallyUpOrDown }
        warning.image = NSImage(systemSymbolName: "exclamationmark.triangle.fill", accessibilityDescription: nil)
        success.image = NSImage(systemSymbolName: "checkmark.circle.fill", accessibilityDescription: nil)
        textField = name
        imageView = preview
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) { fatalError() }

    public override func prepareForReuse() {
        super.prepareForReuse()
        delivery = nil
        preview.image = nil
    }

    public static func contentHeight(density: UKFrame.RowDensity, font: NSFont) -> CGFloat {
        let field = NSTextField(labelWithString: "Ag")
        field.font = font
        return ceil(field.intrinsicContentSize.height) * (density == .regular ? 2 : 1)
    }

    /// Резервируем ширину для эскиза, двух значков, предупреждения и сокращённого имени.
    public static func minimumWidth(warning: String, frame: UKFrame, font: NSFont) -> CGFloat {
        let line = contentHeight(density: .compact, font: font)
        let reason = (warning as NSString).size(withAttributes: [.font: font]).width
        let gap = ceil(frame.choice.gap * font.pointSize)
        return ceil(5 * line + reason + 4 * gap)
    }

    @discardableResult
    public func show(name: String, caption: String, preview: NSImage?,
                     quality: Quality, operation: Operation,
                     frame: UKFrame, density: UKFrame.RowDensity, font: NSFont) -> Delivery {
        configure(name: name, caption: caption, preview: preview, quality: quality,
                  operation: operation, frame: frame, density: density, font: font, mac: nil)
    }

    /// В окне macOS статусы видны в соседних колонках. Полное описание остаётся у имени.
    @discardableResult
    public func show(name: String, caption: String, preview: NSImage?,
                     quality: Quality, operation: Operation, frame: UKFrame,
                     density: UKFrame.RowDensity, metrics: UKFrame.MacMetrics) -> Delivery {
        configure(name: name, caption: caption, preview: preview, quality: quality,
                  operation: operation, frame: frame, density: density,
                  font: .systemFont(ofSize: metrics.fileNameSize, weight: .medium), mac: metrics)
    }

    private func configure(name: String, caption: String, preview: NSImage?,
                           quality: Quality, operation: Operation, frame: UKFrame,
                           density: UKFrame.RowDensity, font: NSFont, mac: UKFrame.MacMetrics?) -> Delivery {
        self.mac = mac
        showsInlineWarning = false
        let current = Delivery(self)
        delivery = current
        gap = ceil(frame.choice.gap * font.pointSize)
        self.name.stringValue = name
        self.caption.stringValue = caption
        self.preview.cropRadius = mac?.compactGap
        self.preview.isHidden = density == .compact
        self.preview.image = density == .compact ? nil : preview
        self.caption.isHidden = mac == nil ? density == .compact : caption.isEmpty
        self.name.font = font
        self.caption.font = mac.map { .systemFont(ofSize: $0.fileCaptionSize) } ?? font
        reason.font = font
        self.name.textColor = frame.design.nsColor("text")
        self.caption.textColor = frame.design.nsColor(mac == nil ? "text-muted" : "accent")
        reason.textColor = self.name.textColor
        self.preview.contentTintColor = self.name.textColor
        warning.contentTintColor = frame.design.nsColor("warning") ?? self.name.textColor
        success.contentTintColor = frame.design.nsColor("success") ?? self.name.textColor
        status(quality, operation)
        return current
    }

    private func status(_ quality: Quality, _ operation: Operation) {
        let detail: String
        switch quality {
        case .normal(let text):
            detail = text
            reason.stringValue = ""
            hasWarning = false
        case .warning(let text):
            detail = text
            reason.stringValue = text
            hasWarning = true
        }
        warning.isHidden = !hasWarning || (mac != nil && !showsInlineWarning)
        reason.isHidden = mac != nil || !hasWarning
        let result: String
        switch operation {
        case .pending(let text):
            result = text
            success.isHidden = true
        case .success(let text):
            result = text
            success.isHidden = mac != nil
        }
        let parts = [name.stringValue, caption.stringValue, detail, result].filter { !$0.isEmpty }
        let description = parts.joined(separator: "\n")
        setAccessibilityLabel(parts.joined(separator: ", "))
        toolTip = description
        for view in subviews { view.toolTip = description }
        needsLayout = true
        superview?.needsDisplay = true
    }

    public override func layout() {
        super.layout()
        let line = ceil(name.intrinsicContentSize.height)
        let detail = caption.isHidden ? 0 : ceil(caption.intrinsicContentSize.height)
        let height = line + detail
        let y = floor(bounds.midY - height / 2)
        let center = floor(bounds.midY - line / 2)
        var left = bounds.minX
        var right = bounds.maxX
        if !preview.isHidden {
            let size = NSSize(width: mac?.previewWidth ?? height, height: mac?.previewHeight ?? height)
            preview.frame = NSRect(x: left, y: floor(bounds.midY - size.height / 2),
                                   width: size.width, height: size.height)
            left += size.width + (mac?.previewGap ?? gap)
        }
        let titleY = isFlipped ? y : y + detail
        let captionY = isFlipped ? y + line : y
        // В двухстрочной ячейке разделяем значки по строкам, чтобы оставить место имени.
        let split = !caption.isHidden && !warning.isHidden
        if !success.isHidden {
            right -= line
            success.frame = NSRect(x: right, y: split ? titleY : center, width: line, height: line)
            right -= gap
        }
        let titleRight = right
        if !warning.isHidden {
            if split { right = bounds.maxX }
            let statusY = split ? captionY : center
            let available = reason.isHidden ? 0 : max(0, right - left - 2 * line - gap)
            let width = min(ceil(reason.intrinsicContentSize.width) + gap, available)
            right -= width
            reason.frame = NSRect(x: right, y: statusY, width: width, height: line)
            right -= line
            warning.frame = NSRect(x: right, y: statusY, width: line, height: line)
            right -= gap
        }
        let titleWidth = max(0, (split ? titleRight : right) - left)
        name.frame = NSRect(x: left, y: titleY, width: titleWidth, height: line)
        caption.frame = NSRect(x: left, y: captionY, width: max(0, right - left), height: detail)
    }
}

@available(macOS 15, *)
extension UKFileCell {
    /// Для каждой из двух колонок верните отдельную ячейку с тем же статусом, что у имени.
    public final class StatusCell: NSTableCellView, UKFrame.SelectionObserver {
        public enum Value {
            case quality(Quality)
            case operation(Operation)
        }

        private let symbol = NSImageView()
        private let label = NSTextField(labelWithString: "")
        private var design: UKDesign?
        private var metrics: UKFrame.MacMetrics?
        private var isQuality = false
        private var isWarning = false

        public override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(true)
            setAccessibilityRole(.staticText)
            setAccessibilityChildren([])
            for view in [label, symbol] {
                view.setAccessibilityElement(false)
                addSubview(view)
            }
            symbol.imageScaling = .scaleProportionallyUpOrDown
            label.maximumNumberOfLines = 1
            label.lineBreakMode = .byTruncatingTail
            textField = label
            imageView = symbol
        }

        @available(*, unavailable)
        required init?(coder: NSCoder) { fatalError() }

        public func show(_ value: Value, frame: UKFrame, metrics: UKFrame.MacMetrics) {
            design = frame.design
            self.metrics = metrics
            label.font = .systemFont(ofSize: metrics.fileStatusTextSize)
            render(value)
        }

        fileprivate func update(_ quality: Quality, _ operation: Operation) {
            render(isQuality ? .quality(quality) : .operation(operation))
        }

        private func render(_ value: Value) {
            let text: String
            let icon: String?
            switch value {
            case .quality(.normal(let detail)):
                isQuality = true
                (text, icon) = (detail, nil)
            case .quality(.warning(let reason)):
                isQuality = true
                (text, icon) = (reason, "exclamationmark.triangle.fill")
            case .operation(.pending(let status)):
                isQuality = false
                (text, icon) = (status, nil)
            case .operation(.success(let date)):
                isQuality = false
                (text, icon) = (date, "checkmark.circle")
            }
            isWarning = isQuality && icon != nil
            symbol.image = icon.flatMap { NSImage(systemSymbolName: $0, accessibilityDescription: nil) }
            symbol.isHidden = icon == nil
            symbol.contentTintColor = design?.nsColor(isWarning ? "warning" : "success")
            label.stringValue = text
            updateSelection((superview as? NSTableRowView)?.isSelected == true)
            setAccessibilityLabel(text)
            toolTip = text
            for view in subviews { view.toolTip = text }
            needsLayout = true
        }

        public override func viewDidMoveToSuperview() {
            super.viewDidMoveToSuperview()
            updateSelection((superview as? NSTableRowView)?.isSelected == true)
        }

        func updateSelection(_ selected: Bool) {
            // На фоне selected контраста warning хватает для значка, но не для текста.
            label.textColor = design?.nsColor(isWarning && !selected ? "warning" : "text")
        }

        public override func layout() {
            super.layout()
            guard let metrics else { return }
            var left = bounds.minX
            if !symbol.isHidden {
                let size = metrics.fileStatusSize
                symbol.frame = NSRect(x: left, y: floor(bounds.midY - size / 2), width: size, height: size)
                left += size + metrics.fileStatusGap
            }
            let height = ceil(label.intrinsicContentSize.height)
            label.frame = NSRect(x: left, y: floor(bounds.midY - height / 2),
                                 width: max(0, bounds.maxX - left), height: height)
        }
    }
}
