import AppKit
import ApplicationServices
import os

final class OverlayPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}

final class WindowCellView: NSView {
    let highlight = NSView()
    let stack = NSStackView()
    var row = -1
    var onHover: ((Bool) -> Void)?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        let hasHoverTracking = trackingAreas.contains { $0.options.contains(.mouseEnteredAndExited) }
        if !hasHoverTracking {
            addTrackingArea(NSTrackingArea(rect: bounds,
                                           options: [.mouseEnteredAndExited, .activeInKeyWindow, .inVisibleRect],
                                           owner: self,
                                           userInfo: nil))
        }
    }

    override func mouseEntered(with event: NSEvent) {
        onHover?(true)
    }

    override func mouseExited(with event: NSEvent) {
        onHover?(false)
    }
}

final class OverlayController: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private static let panelWidth: CGFloat = 680
    private static let headerHeight: CGFloat = 56
    private static let rowHeight: CGFloat = 40
    private static let maxVisibleRows = 9
    private static let listInsetTop: CGFloat = 8
    private static let listInsetBottom: CGFloat = 16

    private let panel = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: 680, height: 416),
                                     styleMask: [.borderless],
                                     backing: .buffered, defer: false)
    private let glassView = NSGlassEffectView()
    private let content = NSView()
    private let searchIcon = NSImageView()
    private let searchField = NSTextField()
    private let separator = NSBox()
    private let scrollView = NSScrollView()
    private let tableView = NSTableView()
    private let emptyLabel = NSTextField(labelWithString: "No matching windows")
    private let hotKeys = HotKeyCenter()

    private var entries: [WindowEntry] = []
    private var filtered: [WindowEntry] = []
    private var previouslyFrontmost: NSRunningApplication?
    private var showGeneration = 0
    private var restartingForNames = false
    private var hoverRow: Int?

    override init() {
        super.init()

        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Transparent borderless windows can fall back to a rectangular
        // frame shadow, which reads as a gray outline around the glass panel.
        // The glass material carries its own edge definition — no shadow.
        panel.hasShadow = false
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]

        glassView.cornerRadius = 20
        glassView.style = .regular
        // Interactive glass renders extra highlight/ring states around the
        // panel; the overlay is a passive popup, so keep it off.
        glassView.effectIsInteractive = false
        glassView.contentView = content
        panel.contentView = glassView

        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 15, weight: .medium))
        searchIcon.contentTintColor = .secondaryLabelColor
        content.addSubview(searchIcon)

        searchField.isBezeled = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 17)
        searchField.placeholderString = "Search windows…"
        searchField.delegate = self
        content.addSubview(searchField)

        separator.boxType = .separator
        content.addSubview(separator)

        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("window"))
        column.resizingMask = .autoresizingMask
        column.width = 680
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.rowHeight = Self.rowHeight
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .none
        tableView.backgroundColor = .clear
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked(_:))

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: Self.listInsetTop, left: 0,
                                                bottom: Self.listInsetBottom, right: 0)
        content.addSubview(scrollView)

        emptyLabel.alignment = .center
        emptyLabel.textColor = .secondaryLabelColor
        emptyLabel.isHidden = true
        content.addSubview(emptyLabel)

        hotKeys.handler = { [weak self] in self?.toggle(nil) }
        hotKeys.register()
    }

    // MARK: Visibility

    private static let log = Logger(subsystem: "com.bensonshen.winsearch", category: "overlay")

    @objc func toggle(_ sender: Any?) {
        Self.log.notice("toggle: visible=\(self.panel.isVisible) active=\(NSApp.isActive)")
        if panel.isVisible && NSApp.isActive {
            hide()
        } else if panel.isVisible {
            // Panel is on screen but activation never landed (deferred or lost
            // during the previous hide) — finish opening instead of closing.
            Self.log.notice("toggle: re-asserting visible-but-inactive panel")
            reassertPanel()
            scheduleActivationRetries(generation: showGeneration)
        } else {
            show()
        }
    }

    private func show() {
        guard AXIsProcessTrusted() else {
            Permissions.offerGrantHelp()
            return
        }
        previouslyFrontmost = NSWorkspace.shared.frontmostApplication
        showGeneration += 1
        let generation = showGeneration
        Self.log.notice("show: generation=\(generation)")
        searchField.stringValue = ""
        // Paint instantly from the cached list so the hotkey feels immediate;
        // never block the main thread on window enumeration.
        refilter()
        positionPanel()
        reassertPanel()
        scheduleActivationRetries(generation: generation)
        // Refresh the list off the main thread; apply only if the overlay is still open.
        let apps = WindowIndex.orderedApps()
        DispatchQueue.global(qos: .userInteractive).async { [weak self] in
            let snapshot = WindowIndex.snapshot(apps: apps)
            DispatchQueue.main.async { [weak self] in
                guard let self, self.panel.isVisible, generation == self.showGeneration else { return }
                self.entries = snapshot.entries
                self.refilter(preservingSelection: true)
                self.handleScreenRecordingState(sawNameless: snapshot.sawNamelessCGEntry,
                                                granted: snapshot.screenRecordingGranted)
            }
        }
    }

    /// Orders the panel front, requests activation and focuses the search
    /// field. Deliberately does NOT re-position — retries must not move the
    /// overlay if the pointer moved between attempts.
    private func reassertPanel() {
        panel.orderFrontRegardless()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        panel.makeFirstResponder(searchField)
        Self.log.notice("reassert: active=\(NSApp.isActive) key=\(self.panel.isKeyWindow)")
    }

    /// Cooperative activation can stay deferred while the frontmost app is
    /// handling input; keep re-asserting briefly so one press is enough.
    private func scheduleActivationRetries(generation: Int) {
        for delay in [0.08, 0.2, 0.45, 0.9] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                guard let self, self.panel.isVisible, generation == self.showGeneration, !NSApp.isActive else { return }
                Self.log.notice("activation retry at +\(delay)s")
                self.reassertPanel()
            }
        }
    }

    /// Restarts once per Screen Recording grant transition (false→true).
    /// Persisting the previous state keeps a relaunch from re-triggering the
    /// same transition, even when legitimately untitled windows keep
    /// `sawNameless` true.
    private func handleScreenRecordingState(sawNameless: Bool, granted: Bool) {
        let key = "screenRecordingPreflightWasGranted"
        let wasGranted = UserDefaults.standard.bool(forKey: key)
        UserDefaults.standard.set(granted, forKey: key)
        guard sawNameless, granted, !wasGranted else { return }
        restartToAdoptScreenRecording()
    }

    /// Relaunch the app so a freshly granted Screen Recording permission takes
    /// effect for window-title reads.
    private func restartToAdoptScreenRecording() {
        guard !restartingForNames else { return }
        restartingForNames = true

        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/zsh")
        task.arguments = ["-c", "sleep 0.6; open /Applications/WinSearch.app"]
        do {
            try task.run()
        } catch {
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) {
            NSApp.terminate(nil)
        }
    }

    private func hide() {
        showGeneration += 1
        Self.log.notice("hide")
        panel.orderOut(nil)
        if let previous = previouslyFrontmost,
           previous != NSRunningApplication.current,
           !previous.isTerminated {
            previous.activate(options: [])
        }
        previouslyFrontmost = nil
    }

    // MARK: Search + layout

    private func refilter(preservingSelection: Bool = false) {
        // Capture the selection before the data changes so a background refresh
        // can re-select the same window even if the list order shifted.
        var selectedKey: (pid: pid_t, title: String)?
        if preservingSelection,
           tableView.selectedRow >= 0,
           tableView.selectedRow < filtered.count {
            let entry = filtered[tableView.selectedRow]
            selectedKey = (entry.app.processIdentifier, entry.title)
        }

        hoverRow = nil
        filtered = WindowIndex.filter(entries, query: searchField.stringValue)
        tableView.reloadData()
        // No automatic selection: highlight appears on hover or via arrow keys.
        // reloadData preserves selection by index — drop it unless the
        // preserving path re-selects the same window.
        if let key = selectedKey,
           let index = filtered.firstIndex(where: { $0.app.processIdentifier == key.pid && $0.title == key.title }) {
            tableView.selectRowIndexes(IndexSet(integer: index), byExtendingSelection: false)
            tableView.scrollRowToVisible(index)
        } else {
            tableView.deselectAll(nil)
        }
        relayout()
    }

    private func desiredHeight() -> CGFloat {
        let listHeight = filtered.isEmpty
            ? CGFloat(56)
            : min(CGFloat(filtered.count), CGFloat(Self.maxVisibleRows)) * Self.rowHeight
              + Self.listInsetTop + Self.listInsetBottom
        return Self.headerHeight + listHeight
    }

    /// The screen the pointer is on, falling back to the keyboard-focus screen.
    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { $0.frame.contains(mouse) } ?? NSScreen.main
    }

    private func positionPanel() {
        guard let screen = targetScreen() else { return }
        let visible = screen.visibleFrame
        let height = desiredHeight()
        let x = visible.midX - Self.panelWidth / 2
        let y = visible.maxY - visible.height * 0.18 - height
        panel.setFrame(NSRect(x: x, y: y, width: Self.panelWidth, height: height), display: true)
        layoutSubviews(height: height)
        tableView.sizeLastColumnToFit()
    }

    private func relayout() {
        guard panel.isVisible else { return }
        let height = desiredHeight()
        panel.setFrame(NSRect(x: panel.frame.minX, y: panel.frame.maxY - height,
                              width: Self.panelWidth, height: height), display: true)
        layoutSubviews(height: height)
        tableView.sizeLastColumnToFit()
    }

    private func layoutSubviews(height: CGFloat) {
        let width = Self.panelWidth
        glassView.frame = NSRect(x: 0, y: 0, width: width, height: height)
        content.frame = glassView.bounds
        searchIcon.frame = NSRect(x: 25, y: height - 34, width: 16, height: 16)
        searchField.frame = NSRect(x: 52, y: height - 40, width: width - 72, height: 24)
        separator.frame = NSRect(x: 20, y: height - Self.headerHeight, width: width - 40, height: 2)
        let listHeight = height - Self.headerHeight
        if filtered.isEmpty {
            scrollView.isHidden = true
            emptyLabel.isHidden = false
            emptyLabel.frame = NSRect(x: 0, y: listHeight / 2 - 10, width: width, height: 20)
        } else {
            emptyLabel.isHidden = true
            scrollView.isHidden = false
            scrollView.frame = NSRect(x: 0, y: 0, width: width, height: listHeight)
        }
    }

    // MARK: Actions

    private func moveSelection(by delta: Int) {
        guard !filtered.isEmpty else { return }
        let current = tableView.selectedRow
        let next: Int
        if current < 0 {
            // No selection yet: ↓ enters at the top, ↑ at the bottom.
            next = delta > 0 ? 0 : filtered.count - 1
        } else {
            next = max(0, min(filtered.count - 1, current + delta))
        }
        tableView.selectRowIndexes(IndexSet(integer: next), byExtendingSelection: false)
        tableView.scrollRowToVisible(next)
    }

    private func activateSelected() {
        guard !filtered.isEmpty else { return }
        // With no selection, Enter activates the best match (row 0).
        activate(row: tableView.selectedRow >= 0 ? tableView.selectedRow : 0)
    }

    private func activate(row: Int) {
        guard row >= 0, row < filtered.count else { return }
        let entry = filtered[row]
        hide()
        WindowIndex.activate(entry)
    }

    // MARK: Row highlight capsule

    private func applyHighlight(to cell: WindowCellView, row: Int) {
        let selected = tableView.selectedRow == row
        let hovered = hoverRow == row
        let alpha: CGFloat = selected ? 0.10 : hovered ? 0.05 : 0
        cell.highlight.layer?.backgroundColor = alpha > 0
            ? NSColor.labelColor.withAlphaComponent(alpha).cgColor
            : nil
    }

    private func setHover(_ entered: Bool, row: Int) {
        hoverRow = entered ? row : (hoverRow == row ? nil : hoverRow)
        updateHighlightsForVisibleRows()
    }

    private func updateHighlightsForVisibleRows() {
        let range = tableView.rows(in: tableView.visibleRect)
        for row in range.location..<(range.location + range.length) where row < filtered.count {
            if let cell = tableView.view(atColumn: 0, row: row, makeIfNecessary: false) as? WindowCellView {
                applyHighlight(to: cell, row: row)
            }
        }
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        refilter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)): moveSelection(by: -1); return true
        case #selector(NSResponder.moveDown(_:)): moveSelection(by: 1); return true
        case #selector(NSResponder.cancelOperation(_:)): hide(); return true
        case #selector(NSResponder.insertNewline(_:)): activateSelected(); return true
        default: return false
        }
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        filtered.count
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        updateHighlightsForVisibleRows()
    }

    @objc private func rowClicked(_ sender: Any?) {
        // Single click activates; -1 means the click missed any row.
        activate(row: tableView.clickedRow)
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < filtered.count else { return nil }
        let entry = filtered[row]
        let identifier = NSUserInterfaceItemIdentifier("windowCell")
        let cell = (tableView.makeView(withIdentifier: identifier, owner: nil) as? WindowCellView) ?? Self.makeCellView()
        cell.identifier = identifier
        cell.row = row
        cell.onHover = { [weak self] entered in self?.setHover(entered, row: row) }

        if let icon = cell.viewWithTag(1) as? NSImageView {
            icon.image = entry.app.icon
        }
        if let title = cell.viewWithTag(2) as? NSTextField {
            title.stringValue = entry.title
        }
        if let subtitle = cell.viewWithTag(3) as? NSTextField {
            var text = entry.app.localizedName ?? "?"
            if entry.minimized { text += " · minimized" }
            subtitle.stringValue = text
        }
        applyHighlight(to: cell, row: row)
        return cell
    }

    private static func makeCellView() -> WindowCellView {
        let cell = WindowCellView()

        let highlight = cell.highlight
        highlight.wantsLayer = true
        highlight.layer?.cornerRadius = 10
        highlight.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(highlight)
        NSLayoutConstraint.activate([
            highlight.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 10),
            highlight.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -10),
            highlight.topAnchor.constraint(equalTo: cell.topAnchor, constant: 3),
            highlight.bottomAnchor.constraint(equalTo: cell.bottomAnchor, constant: -3),
        ])

        let stack = cell.stack
        stack.orientation = .horizontal
        stack.spacing = 10
        stack.alignment = .centerY
        stack.distribution = .fill
        stack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 22),
            stack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -16),
            stack.centerYAnchor.constraint(equalTo: cell.centerYAnchor),
        ])

        let icon = NSImageView()
        icon.tag = 1
        icon.widthAnchor.constraint(equalToConstant: 24).isActive = true
        icon.heightAnchor.constraint(equalToConstant: 24).isActive = true

        let title = NSTextField(labelWithString: "")
        title.tag = 2
        title.font = .systemFont(ofSize: 13, weight: .medium)
        title.lineBreakMode = .byTruncatingTail
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let subtitle = NSTextField(labelWithString: "")
        subtitle.tag = 3
        subtitle.font = .systemFont(ofSize: 11)
        subtitle.textColor = .secondaryLabelColor
        subtitle.setContentHuggingPriority(.required, for: .horizontal)

        stack.addArrangedSubview(icon)
        stack.addArrangedSubview(title)
        stack.addArrangedSubview(subtitle)
        return cell
    }
}
