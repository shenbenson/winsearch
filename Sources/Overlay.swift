import AppKit
import ApplicationServices
import os

final class OverlayPanel: NSPanel {
    /// Esc when no text field handles it (the Accessibility notice).
    var onCancel: (() -> Void)?

    override var canBecomeKey: Bool { true }

    override func cancelOperation(_ sender: Any?) {
        onCancel?()
    }
}

/// Window content: the glass panel inset by a transparent margin. Liquid
/// Glass draws its drop shadow inside its own view, so the window must be
/// larger than the glass or the shadow is cut off square at the window edge.
final class OverlayRootView: NSView {
    var glassFrame: NSRect = .zero
    var onClickOutsideGlass: (() -> Void)?

    override func mouseDown(with event: NSEvent) {
        // Clicks inside the glass also bubble here from its subviews.
        if !glassFrame.contains(convert(event.locationInWindow, from: nil)) {
            onClickOutsideGlass?()
        }
    }
}

final class OverlayController: NSObject, NSTextFieldDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private enum Metrics {
        static let width: CGFloat = 740
        static let cornerRadius: CGFloat = 24
        static let headerHeight: CGFloat = 66
        static let rowHeight: CGFloat = 52
        static let maxVisibleRows = 8
        static let listPadding: CGFloat = 10
        static let messageHeight: CGFloat = 84
        static let noticeHeight: CGFloat = 176
        static let sideInset: CGFloat = 28
        /// Transparent room around the glass for its shadow to fade out.
        static let shadowMargin: CGFloat = 40
    }

    private enum Mode {
        case results
        case needsAccessibility
    }

    private static let log = Logger(subsystem: "com.bensonshen.winsearch", category: "overlay")

    private let panel = OverlayPanel(contentRect: NSRect(x: 0, y: 0, width: Metrics.width, height: 400),
                                     styleMask: [.borderless],
                                     backing: .buffered, defer: false)
    private let rootView = OverlayRootView()
    private let glassView = NSGlassEffectView()
    private let content = NSView()
    private let searchIcon = NSImageView()
    private let searchField = NSTextField()
    private let countLabel = NSTextField(labelWithString: "")
    private let separator = NSBox()
    private let scrollView = NSScrollView()
    private let tableView = ResultsTableView()
    private let messageLabel = NSTextField(labelWithString: "")
    private let noticeView = NSStackView()
    private let hotKeys = HotKeyCenter()
    private let indexQueue = DispatchQueue(label: "com.bensonshen.winsearch.index", qos: .userInitiated)

    private var entries: [WindowEntry] = []
    private var results: [WindowIndex.Match] = []
    private var hasLoaded = false
    private var mode = Mode.results
    private var previouslyFrontmost: NSRunningApplication?
    private var showGeneration = 0
    private var refreshInFlight = false
    private var refreshPending = false
    private var restartingForScreenRecording = false
    private var trustPollTimer: Timer?
    /// Where this open placed the panel; activation retries put it back here
    /// if the window server moved it, without re-reading the pointer.
    private var intendedFrame: NSRect?
    /// The glass panel's rect in screen coordinates (window minus margin).
    private var glassScreenFrame: NSRect = .zero
    /// The highlight the keyboard chose (auto-selected best match or ↑↓),
    /// restored when a hover ends. nil: nothing highlighted at rest.
    private var keyboardSelection: WindowEntry?

    private(set) var hotKeyRegistered = false

    override init() {
        super.init()
        configurePanel()
        configureHeader()
        configureList()
        configureNotice()

        hotKeys.handler = { [weak self] in self?.toggle(nil) }
        hotKeyRegistered = hotKeys.register()

        // hidesOnDeactivate orders the panel out without going through hide().
        NotificationCenter.default.addObserver(self, selector: #selector(appDidResignActive),
                                               name: NSApplication.didResignActiveNotification, object: nil)
        // Posted system-wide whenever any app's Accessibility grant changes.
        DistributedNotificationCenter.default().addObserver(self, selector: #selector(accessibilityGrantsChanged),
                                                            name: NSNotification.Name("com.apple.accessibility.api"),
                                                            object: nil)
        // Warm the cache so the first ⌥Space paints a real list.
        refreshIndex()
    }

    // MARK: Setup

    private func configurePanel() {
        panel.level = .floating
        panel.isOpaque = false
        panel.backgroundColor = .clear
        // Transparent borderless windows fall back to a rectangular frame
        // shadow, which reads as a gray outline around the glass. Liquid
        // Glass draws its own shadow (see OverlayRootView), so this stays off.
        panel.hasShadow = false
        panel.hidesOnDeactivate = true
        panel.isReleasedWhenClosed = false
        panel.isMovable = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.onCancel = { [weak self] in self?.hide() }

        glassView.style = .regular
        glassView.cornerRadius = Metrics.cornerRadius
        // Interactive glass adds press/hover highlight rings around the
        // panel; the overlay is a passive surface.
        glassView.effectIsInteractive = false
        glassView.contentView = content
        rootView.addSubview(glassView)
        rootView.onClickOutsideGlass = { [weak self] in self?.hide() }
        panel.contentView = rootView
    }

    private func configureHeader() {
        searchIcon.image = NSImage(systemSymbolName: "magnifyingglass", accessibilityDescription: nil)?
            .withSymbolConfiguration(.init(pointSize: 19, weight: .regular))
        searchIcon.contentTintColor = .secondaryLabelColor
        content.addSubview(searchIcon)

        searchField.isBezeled = false
        searchField.isBordered = false
        searchField.drawsBackground = false
        searchField.focusRingType = .none
        searchField.font = .systemFont(ofSize: 22, weight: .light)
        searchField.placeholderString = "Search windows"
        searchField.usesSingleLineMode = true
        searchField.cell?.wraps = false
        searchField.cell?.isScrollable = true
        searchField.delegate = self
        searchField.setAccessibilityLabel("Search windows")
        content.addSubview(searchField)

        countLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .regular)
        countLabel.textColor = .tertiaryLabelColor
        countLabel.alignment = .right
        content.addSubview(countLabel)

        separator.boxType = .separator
        content.addSubview(separator)
    }

    private func configureList() {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("window"))
        column.resizingMask = .autoresizingMask
        tableView.addTableColumn(column)
        tableView.headerView = nil
        tableView.style = .plain
        tableView.rowHeight = Metrics.rowHeight
        tableView.rowSizeStyle = .custom
        tableView.intercellSpacing = .zero
        tableView.selectionHighlightStyle = .regular
        tableView.backgroundColor = .clear
        tableView.focusRingType = .none
        // Clicks must not pull keyboard focus out of the search field.
        tableView.refusesFirstResponder = true
        tableView.dataSource = self
        tableView.delegate = self
        tableView.target = self
        tableView.action = #selector(rowClicked(_:))
        tableView.onPointerOverRow = { [weak self] row in self?.pointerMoved(overRow: row) }
        tableView.onPointerExited = { [weak self] in self?.pointerLeftList() }
        tableView.setAccessibilityLabel("Windows")

        scrollView.documentView = tableView
        scrollView.hasVerticalScroller = true
        scrollView.drawsBackground = false
        scrollView.scrollerStyle = .overlay
        scrollView.automaticallyAdjustsContentInsets = false
        scrollView.contentInsets = NSEdgeInsets(top: Metrics.listPadding, left: 0,
                                                bottom: Metrics.listPadding, right: 0)
        content.addSubview(scrollView)

        messageLabel.alignment = .center
        messageLabel.textColor = .secondaryLabelColor
        messageLabel.font = .systemFont(ofSize: 14)
        messageLabel.lineBreakMode = .byTruncatingMiddle
        messageLabel.isHidden = true
        content.addSubview(messageLabel)
    }

    private func configureNotice() {
        let title = NSTextField(labelWithString: "Allow Accessibility Access")
        title.font = .systemFont(ofSize: 15, weight: .semibold)

        let body = NSTextField(wrappingLabelWithString:
            "WinSearch needs Accessibility permission to list and switch windows. "
            + "Turn on WinSearch in System Settings → Privacy & Security → Accessibility.")
        body.font = .systemFont(ofSize: 12)
        body.textColor = .secondaryLabelColor
        body.alignment = .center
        body.preferredMaxLayoutWidth = 460

        let button = NSButton(title: "Open System Settings", target: self, action: #selector(openAccessibilitySettings))
        button.bezelStyle = .push
        button.controlSize = .large
        button.keyEquivalent = "\r"

        noticeView.orientation = .vertical
        noticeView.alignment = .centerX
        noticeView.spacing = 8
        noticeView.addArrangedSubview(title)
        noticeView.addArrangedSubview(body)
        noticeView.addArrangedSubview(button)
        noticeView.setCustomSpacing(16, after: body)
        noticeView.isHidden = true
        noticeView.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(noticeView)
        NSLayoutConstraint.activate([
            noticeView.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            noticeView.centerYAnchor.constraint(equalTo: content.bottomAnchor, constant: -Metrics.noticeHeight / 2),
        ])
    }

    // MARK: Visibility

    @objc func toggle(_ sender: Any?) {
        Self.log.notice("toggle: visible=\(self.panel.isVisible) active=\(NSApp.isActive)")
        if panel.isVisible && NSApp.isActive {
            hide()
        } else if panel.isVisible {
            // On screen but activation never landed (deferred or lost during
            // the previous hide) — finish opening instead of closing.
            Self.log.notice("toggle: re-asserting visible-but-inactive panel")
            reassertPanel()
            scheduleActivationRetries(generation: showGeneration)
        } else {
            show()
        }
    }

    /// Opens the overlay if it is not already open (e.g. on app reopen).
    func present() {
        if !panel.isVisible { show() } else { reassertPanel() }
    }

    @objc func close(_ sender: Any?) {
        hide()
    }

    private func show() {
        previouslyFrontmost = NSWorkspace.shared.frontmostApplication
        showGeneration += 1
        let generation = showGeneration
        Self.log.notice("show: generation=\(generation)")

        searchField.stringValue = ""
        setMode(Permissions.accessibilityGranted ? .results : .needsAccessibility)
        // Paint instantly from the cache, re-ordered for the current z-order,
        // so the hotkey feels immediate; the fresh snapshot follows.
        entries = WindowIndex.ordered(entries, frontmostPID: previouslyFrontmost?.processIdentifier)
        refilter()
        positionPanel()

        panel.alphaValue = 0
        reassertPanel()
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.1
            panel.animator().alphaValue = 1
        }
        scheduleActivationRetries(generation: generation)

        if mode == .results {
            refreshIndex()
        } else {
            startTrustPolling()
        }
    }

    /// Orders the panel front, requests activation and focuses the search
    /// field. Deliberately does NOT re-position — retries must not move the
    /// overlay if the pointer moved between attempts.
    private func reassertPanel() {
        panel.orderFrontRegardless()
        NSApp.activate()
        panel.makeKeyAndOrderFront(nil)
        if let intendedFrame, panel.frame != intendedFrame {
            Self.log.notice("reassert: panel moved off its target, restoring")
            panel.setFrame(intendedFrame, display: true)
        }
        panel.makeFirstResponder(mode == .results ? searchField : nil)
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

    /// - Parameter restoringFocus: hand focus back to the app that was in
    ///   front before the overlay opened. Off when jumping to a window —
    ///   activating two apps back to back races, and the wrong one can win.
    private func hide(restoringFocus: Bool = true) {
        guard panel.isVisible else { return }
        Self.log.notice("hide: restoringFocus=\(restoringFocus)")
        panel.orderOut(nil)
        if restoringFocus, let previous = previouslyFrontmost,
           previous != NSRunningApplication.current, !previous.isTerminated {
            NSApp.yieldActivation(to: previous)
            previous.activate(options: [])
        }
        didClose()
    }

    /// Shared teardown for every way the panel goes away.
    private func didClose() {
        showGeneration += 1
        previouslyFrontmost = nil
        stopTrustPolling()
        // Refresh in the background so the next open starts from a near-fresh
        // list; the delay lets the newly focused app settle first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.4) { [weak self] in
            guard let self, !self.panel.isVisible else { return }
            self.refreshIndex()
        }
    }

    @objc private func appDidResignActive(_ notification: Notification) {
        // hidesOnDeactivate already ordered the panel out (click elsewhere,
        // ⌘⇥, opened System Settings…).
        guard !panel.isVisible, previouslyFrontmost != nil else { return }
        didClose()
    }

    // MARK: Accessibility permission

    private func setMode(_ newMode: Mode) {
        mode = newMode
        let needsAccess = newMode == .needsAccessibility
        searchField.isEnabled = !needsAccess
        noticeView.isHidden = !needsAccess
        if needsAccess { searchField.stringValue = "" }
    }

    @objc private func openAccessibilitySettings() {
        hide(restoringFocus: false)
        Permissions.openAccessibilitySettings()
    }

    private func startTrustPolling() {
        stopTrustPolling()
        trustPollTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            self?.accessibilityGrantsChanged()
        }
    }

    private func stopTrustPolling() {
        trustPollTimer?.invalidate()
        trustPollTimer = nil
    }

    @objc private func accessibilityGrantsChanged() {
        // The notification can arrive before TCC reports the new state.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.3) { [weak self] in
            guard let self, Permissions.accessibilityGranted else { return }
            if self.panel.isVisible, self.mode == .needsAccessibility {
                self.stopTrustPolling()
                self.setMode(.results)
                self.panel.makeFirstResponder(self.searchField)
                self.refilter()
            }
            self.refreshIndex()
        }
    }

    // MARK: Index refresh

    /// Snapshots windows on a background queue; never blocks the main thread.
    /// Calls made while a snapshot is running coalesce into one more pass.
    func refreshIndex() {
        guard Permissions.accessibilityGranted else { return }
        guard !refreshInFlight else {
            refreshPending = true
            return
        }
        refreshInFlight = true
        let apps = WindowIndex.candidateApps()
        // While the overlay is up WinSearch itself is frontmost; rank the app
        // the user came from first instead.
        let front = panel.isVisible ? previouslyFrontmost : NSWorkspace.shared.frontmostApplication
        let frontPID = front?.processIdentifier
        indexQueue.async { [weak self] in
            let snapshot = WindowIndex.snapshot(apps: apps, frontmostPID: frontPID)
            DispatchQueue.main.async { self?.apply(snapshot) }
        }
    }

    private func apply(_ snapshot: WindowIndex.Snapshot) {
        refreshInFlight = false
        entries = snapshot.entries
        hasLoaded = true
        if panel.isVisible, mode == .results {
            refilter(preservingSelection: true)
        }
        handleScreenRecordingState(snapshot)
        if refreshPending {
            refreshPending = false
            refreshIndex()
        }
    }

    /// Relaunches once per Screen Recording grant (false → true) when titles
    /// are still withheld — the grant only takes effect in a new process.
    /// The persisted flag keeps a relaunch from re-triggering the same
    /// transition, even when legitimately untitled windows remain.
    private func handleScreenRecordingState(_ snapshot: WindowIndex.Snapshot) {
        let key = "screenRecordingPreflightWasGranted"
        let wasGranted = UserDefaults.standard.bool(forKey: key)
        if snapshot.sawUntitledOffscreenWindow, snapshot.screenRecordingGranted, !wasGranted {
            // Never restart under the user's fingers; the refresh after the
            // overlay closes will get here again.
            guard !panel.isVisible else { return }
            UserDefaults.standard.set(true, forKey: key)
            relaunch()
            return
        }
        UserDefaults.standard.set(snapshot.screenRecordingGranted, forKey: key)
    }

    private func relaunch() {
        guard !restartingForScreenRecording else { return }
        restartingForScreenRecording = true
        Self.log.notice("relaunching to adopt Screen Recording grant")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = ["-c", "sleep 0.6; /usr/bin/open \"$0\"", Bundle.main.bundleURL.path]
        do {
            try task.run()
        } catch {
            Self.log.error("relaunch failed: \(error.localizedDescription)")
            restartingForScreenRecording = false
            return
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.2) { NSApp.terminate(nil) }
    }

    // MARK: Search + layout

    private var query: String {
        searchField.stringValue.trimmingCharacters(in: .whitespaces)
    }

    private func refilter(preservingSelection: Bool = false) {
        // Capture the selection before the data changes so a background
        // refresh re-selects the same window even if the order shifted.
        let row = tableView.selectedRow
        let previous = preservingSelection && row >= 0 && row < results.count ? results[row].entry : nil

        results = mode == .results ? WindowIndex.search(entries, query: query) : []
        tableView.reloadData()

        // While typing, the best match is selected so ⏎ visibly targets it.
        // With an empty query nothing is selected until ↑↓ or the pointer.
        let preserved = previous.flatMap { entry in results.firstIndex { $0.entry.isSameWindow(as: entry) } }
        let target = preserved ?? (!query.isEmpty && !results.isEmpty ? 0 : nil)
        if let target {
            tableView.selectRowIndexes(IndexSet(integer: target), byExtendingSelection: false)
        } else {
            tableView.deselectAll(nil)
        }
        if !preservingSelection {
            keyboardSelection = target.map { results[$0].entry }
        }

        updateLabels()
        relayout()
        if preservingSelection, let target {
            tableView.scrollRowToVisible(target)
        } else if !preservingSelection {
            scrollToTop()
        }
    }

    private func updateLabels() {
        let showsList = mode == .results && !results.isEmpty
        scrollView.isHidden = !showsList
        messageLabel.isHidden = mode != .results || showsList
        if !showsList, mode == .results {
            if !query.isEmpty, hasLoaded || !entries.isEmpty {
                messageLabel.stringValue = "No windows match “\(query)”"
            } else if !hasLoaded {
                messageLabel.stringValue = "Loading windows…"
            } else {
                messageLabel.stringValue = "No open windows"
            }
        }

        if mode != .results || entries.isEmpty {
            countLabel.stringValue = ""
        } else if query.isEmpty {
            countLabel.stringValue = entries.count == 1 ? "1 window" : "\(entries.count) windows"
        } else {
            countLabel.stringValue = "\(results.count) of \(entries.count)"
        }
    }

    private func desiredHeight() -> CGFloat {
        switch mode {
        case .needsAccessibility:
            return Metrics.headerHeight + Metrics.noticeHeight
        case .results where results.isEmpty:
            return Metrics.headerHeight + Metrics.messageHeight
        case .results:
            // When the list scrolls, show half of the next row as a hint.
            let rows = results.count > Metrics.maxVisibleRows
                ? CGFloat(Metrics.maxVisibleRows) + 0.5
                : CGFloat(results.count)
            return Metrics.headerHeight + rows * Metrics.rowHeight + 2 * Metrics.listPadding
        }
    }

    /// The screen the pointer is on, falling back to the key screen.
    private func targetScreen() -> NSScreen? {
        let mouse = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) }
            ?? NSScreen.screens.first { $0.frame.insetBy(dx: -1, dy: -1).contains(mouse) }
            ?? NSScreen.main
    }

    private func positionPanel() {
        guard let screen = targetScreen() else { return }
        let visible = screen.visibleFrame
        let height = desiredHeight()
        let x = (visible.midX - Metrics.width / 2).rounded()
        let y = (visible.maxY - visible.height * 0.18 - height).rounded()
        setGlassFrame(NSRect(x: x, y: y, width: Metrics.width, height: height))
    }

    /// Resizes in place, keeping the top edge fixed.
    private func relayout() {
        guard panel.isVisible else { return }
        let height = desiredHeight()
        guard height != glassScreenFrame.height else {
            // Same size, but the count label's width may have changed.
            layoutSubviews(height: height)
            return
        }
        setGlassFrame(NSRect(x: glassScreenFrame.minX, y: glassScreenFrame.maxY - height,
                             width: Metrics.width, height: height))
    }

    /// Places the glass at `frame` (screen coordinates); the window extends
    /// past it by the shadow margin on every side.
    private func setGlassFrame(_ frame: NSRect) {
        glassScreenFrame = frame
        let margin = Metrics.shadowMargin
        let windowFrame = frame.insetBy(dx: -margin, dy: -margin)
        intendedFrame = windowFrame
        panel.setFrame(windowFrame, display: true)
        layoutSubviews(height: frame.height)
        panel.displayIfNeeded()
    }

    private func layoutSubviews(height: CGFloat) {
        let width = Metrics.width
        let margin = Metrics.shadowMargin
        glassView.frame = NSRect(x: margin, y: margin, width: width, height: height)
        rootView.glassFrame = glassView.frame
        content.frame = glassView.bounds
        let headerY = height - Metrics.headerHeight
        let header = Metrics.headerHeight

        searchIcon.frame = NSRect(x: Metrics.sideInset, y: headerY + (header - 22) / 2, width: 22, height: 22)

        countLabel.sizeToFit()
        let countWidth = ceil(countLabel.frame.width)
        let countHeight = ceil(countLabel.frame.height)
        countLabel.frame = NSRect(x: width - Metrics.sideInset - countWidth, y: headerY + (header - countHeight) / 2,
                                  width: countWidth, height: countHeight)

        let fieldX = searchIcon.frame.maxX + 14
        let fieldHeight = ceil(searchField.intrinsicContentSize.height)
        let fieldTrailing = countWidth > 0 ? countLabel.frame.minX - 12 : width - Metrics.sideInset
        searchField.frame = NSRect(x: fieldX, y: headerY + (header - fieldHeight) / 2,
                                   width: fieldTrailing - fieldX, height: fieldHeight)

        separator.frame = NSRect(x: 0, y: headerY - 1, width: width, height: 1)

        let bodyHeight = headerY - 1
        scrollView.frame = NSRect(x: 0, y: 0, width: width, height: bodyHeight)
        tableView.sizeLastColumnToFit()
        scrollView.verticalScrollElasticity = results.count > Metrics.maxVisibleRows ? .allowed : .none

        let messageHeight = ceil(messageLabel.intrinsicContentSize.height)
        messageLabel.frame = NSRect(x: Metrics.sideInset, y: ((bodyHeight - messageHeight) / 2).rounded(),
                                    width: width - 2 * Metrics.sideInset, height: messageHeight)
    }

    private func scrollToTop() {
        let clip = scrollView.contentView
        clip.scroll(to: NSPoint(x: 0, y: -scrollView.contentInsets.top))
        scrollView.reflectScrolledClipView(clip)
    }

    // MARK: Actions

    private func select(row: Int) {
        guard !results.isEmpty else { return }
        let clamped = max(0, min(results.count - 1, row))
        tableView.selectRowIndexes(IndexSet(integer: clamped), byExtendingSelection: false)
        tableView.scrollRowToVisible(clamped)
        keyboardSelection = results[clamped].entry
    }

    private func moveSelection(by delta: Int) {
        guard !results.isEmpty else { return }
        let current = tableView.selectedRow
        if current < 0 {
            // No selection yet: ↓ enters at the top, ↑ at the bottom.
            select(row: delta > 0 ? 0 : results.count - 1)
        } else {
            select(row: current + delta)
        }
    }

    private func pointerMoved(overRow row: Int) {
        guard row != tableView.selectedRow, row < results.count else { return }
        tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
    }

    /// Hover highlights are temporary: put back the keyboard's choice.
    private func pointerLeftList() {
        let row = keyboardSelection.flatMap { entry in results.firstIndex { $0.entry.isSameWindow(as: entry) } }
        if let row {
            if row != tableView.selectedRow {
                tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            }
        } else {
            tableView.deselectAll(nil)
        }
    }

    private func activateSelected() {
        guard !results.isEmpty else {
            NSSound.beep()
            return
        }
        // With no selection (empty query), ⏎ takes the frontmost window.
        activate(row: max(tableView.selectedRow, 0))
    }

    private func activate(row: Int) {
        guard row >= 0, row < results.count else { return }
        let entry = results[row].entry
        Self.log.notice("activate: \(entry.appName, privacy: .public)")
        hide(restoringFocus: false)
        WindowIndex.activate(entry)
    }

    @objc private func rowClicked(_ sender: Any?) {
        // Single click activates; -1 means the click missed every row.
        activate(row: tableView.clickedRow)
    }

    // MARK: NSTextFieldDelegate

    func controlTextDidChange(_ obj: Notification) {
        refilter()
    }

    func control(_ control: NSControl, textView: NSTextView, doCommandBy commandSelector: Selector) -> Bool {
        let page = Metrics.maxVisibleRows - 1
        switch commandSelector {
        case #selector(NSResponder.moveUp(_:)), #selector(NSResponder.insertBacktab(_:)):
            moveSelection(by: -1)
        case #selector(NSResponder.moveDown(_:)), #selector(NSResponder.insertTab(_:)):
            moveSelection(by: 1)
        case #selector(NSResponder.scrollPageUp(_:)), #selector(NSResponder.pageUp(_:)):
            moveSelection(by: -page)
        case #selector(NSResponder.scrollPageDown(_:)), #selector(NSResponder.pageDown(_:)):
            moveSelection(by: page)
        case #selector(NSResponder.moveToBeginningOfDocument(_:)), #selector(NSResponder.scrollToBeginningOfDocument(_:)):
            select(row: 0)
        case #selector(NSResponder.moveToEndOfDocument(_:)), #selector(NSResponder.scrollToEndOfDocument(_:)):
            select(row: results.count - 1)
        case #selector(NSResponder.insertNewline(_:)):
            activateSelected()
        case #selector(NSResponder.cancelOperation(_:)):
            // Esc clears the query first, closes on the second press.
            if searchField.stringValue.isEmpty {
                hide()
            } else {
                searchField.stringValue = ""
                refilter()
            }
        default:
            return false
        }
        return true
    }

    // MARK: NSTableViewDataSource / Delegate

    func numberOfRows(in tableView: NSTableView) -> Int {
        results.count
    }

    func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
        let rowView = tableView.makeView(withIdentifier: ResultRowView.identifier, owner: nil) as? ResultRowView
            ?? ResultRowView()
        rowView.identifier = ResultRowView.identifier
        return rowView
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard row < results.count else { return nil }
        let cell = tableView.makeView(withIdentifier: ResultCellView.identifier, owner: nil) as? ResultCellView
            ?? ResultCellView()
        cell.configure(with: results[row])
        return cell
    }
}
