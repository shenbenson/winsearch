import AppKit

/// Results list. Moving the pointer highlights the row under it, so hover and
/// keyboard share one highlight (and ⏎ always acts on what is highlighted);
/// leaving the list hands the highlight back to the keyboard's choice.
/// Hover follows real pointer movement only — rows scrolling or reloading
/// under a stationary pointer leave it alone.
final class ResultsTableView: NSTableView {
    var onPointerOverRow: ((Int) -> Void)?
    var onPointerExited: (() -> Void)?
    private var pointerTracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let pointerTracking { removeTrackingArea(pointerTracking) }
        let area = NSTrackingArea(rect: .zero,
                                  options: [.mouseMoved, .mouseEnteredAndExited, .activeAlways, .inVisibleRect],
                                  owner: self, userInfo: nil)
        addTrackingArea(area)
        pointerTracking = area
    }

    override func mouseMoved(with event: NSEvent) {
        super.mouseMoved(with: event)
        let row = self.row(at: convert(event.locationInWindow, from: nil))
        if row >= 0 { onPointerOverRow?(row) }
    }

    override func mouseExited(with event: NSEvent) {
        super.mouseExited(with: event)
        if event.trackingArea === pointerTracking { onPointerExited?() }
    }
}

/// Draws the selection as an inset rounded capsule that stays legible on the
/// frosted material, and keeps cell text in its normal (non-inverted) colors.
final class ResultRowView: NSTableRowView {
    static let identifier = NSUserInterfaceItemIdentifier("ResultRow")

    override func drawSelection(in dirtyRect: NSRect) {
        let rect = bounds.insetBy(dx: 10, dy: 2)
        NSColor.labelColor.withAlphaComponent(0.09).setFill()
        NSBezierPath(roundedRect: rect, xRadius: 12, yRadius: 12).fill()
    }

    override var interiorBackgroundStyle: NSView.BackgroundStyle { .normal }
}

final class ResultCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier("ResultCell")

    private static let titleFont = NSFont.systemFont(ofSize: 14)
    private static let matchFont = NSFont.systemFont(ofSize: 14, weight: .semibold)

    private let icon = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")
    private let detailLabel = NSTextField(labelWithString: "")

    init() {
        super.init(frame: .zero)
        identifier = Self.identifier

        icon.imageScaling = .scaleProportionallyUpOrDown
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.maximumNumberOfLines = 1
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        titleLabel.setContentHuggingPriority(.defaultLow, for: .horizontal)
        detailLabel.font = .systemFont(ofSize: 12.5)
        detailLabel.textColor = .secondaryLabelColor
        detailLabel.lineBreakMode = .byTruncatingTail
        detailLabel.alignment = .right
        detailLabel.setContentCompressionResistancePriority(.defaultHigh, for: .horizontal)
        detailLabel.setContentHuggingPriority(.required, for: .horizontal)

        for view in [icon, titleLabel, detailLabel] as [NSView] {
            view.translatesAutoresizingMaskIntoConstraints = false
            addSubview(view)
        }
        NSLayoutConstraint.activate([
            icon.leadingAnchor.constraint(equalTo: leadingAnchor, constant: 24),
            icon.centerYAnchor.constraint(equalTo: centerYAnchor),
            icon.widthAnchor.constraint(equalToConstant: 30),
            icon.heightAnchor.constraint(equalToConstant: 30),
            titleLabel.leadingAnchor.constraint(equalTo: icon.trailingAnchor, constant: 14),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
            detailLabel.leadingAnchor.constraint(greaterThanOrEqualTo: titleLabel.trailingAnchor, constant: 20),
            detailLabel.trailingAnchor.constraint(equalTo: trailingAnchor, constant: -26),
            detailLabel.firstBaselineAnchor.constraint(equalTo: titleLabel.firstBaselineAnchor),
            detailLabel.widthAnchor.constraint(lessThanOrEqualToConstant: 240),
        ])
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is not used") }

    func configure(with match: WindowIndex.Match) {
        let entry = match.entry
        icon.image = entry.app.icon
        // Dock-style cue: windows that are tucked away read dimmer.
        icon.alphaValue = entry.minimized || entry.appHidden ? 0.5 : 1

        let paragraph = NSMutableParagraphStyle()
        paragraph.lineBreakMode = .byTruncatingTail
        if entry.title.isEmpty {
            titleLabel.attributedStringValue = NSAttributedString(string: "Untitled", attributes: [
                .font: Self.titleFont, .foregroundColor: NSColor.secondaryLabelColor, .paragraphStyle: paragraph,
            ])
        } else {
            let title = NSMutableAttributedString(string: entry.title, attributes: [
                .font: Self.titleFont, .foregroundColor: NSColor.labelColor, .paragraphStyle: paragraph,
            ])
            for range in match.titleRanges {
                title.addAttribute(.font, value: Self.matchFont, range: range)
            }
            titleLabel.attributedStringValue = title
        }

        var detail = entry.appName
        if let badge = Self.badge(for: entry) { detail += " · " + badge }
        detailLabel.stringValue = detail

        setAccessibilityLabel([entry.title.isEmpty ? "Untitled" : entry.title, detail].joined(separator: ", "))
    }

    private static func badge(for entry: WindowEntry) -> String? {
        if entry.appHidden { return "Hidden" }
        if entry.minimized { return "Minimized" }
        if entry.isOnOtherSpace { return "Other Desktop" }
        return nil
    }
}
