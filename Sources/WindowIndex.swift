import AppKit
import ApplicationServices

/// Private but long-stable HIServices call (used by AltTab, Hammerspoon,
/// yabai): maps an AX window to its window-server ID, so AX and CGWindowList
/// entries can be matched exactly instead of by frame heuristics.
@_silgen_name("_AXUIElementGetWindow")
private func _AXUIElementGetWindow(_ element: AXUIElement, _ windowID: inout CGWindowID) -> AXError

struct WindowEntry {
    let app: NSRunningApplication
    let appName: String
    /// nil for windows known only to the window server (typically on
    /// another Space); those can only be reached by activating the app.
    let window: AXUIElement?
    let windowID: CGWindowID?
    /// Empty when the window has no title.
    let title: String
    let minimized: Bool
    let appHidden: Bool

    var pid: pid_t { app.processIdentifier }
    var isOnOtherSpace: Bool { window == nil }

    func isSameWindow(as other: WindowEntry) -> Bool {
        if let a = windowID, let b = other.windowID { return a == b }
        if let a = window, let b = other.window { return CFEqual(a, b) }
        return pid == other.pid && title == other.title
    }
}

enum WindowIndex {
    struct Snapshot {
        let entries: [WindowEntry]
        /// A window-server window had no readable title even though Screen
        /// Recording reports granted — the grant needs a relaunch to apply.
        let sawUntitledOffscreenWindow: Bool
        let screenRecordingGranted: Bool
    }

    struct Match {
        let entry: WindowEntry
        /// Ranges in `entry.title` matched by the query, for bolding.
        let titleRanges: [NSRange]
    }

    /// Bounds every AX call this process makes. The default is ~6 s, so a
    /// single hung app would otherwise stall the whole refresh.
    static func configure() {
        AXUIElementSetMessagingTimeout(AXUIElementCreateSystemWide(), 0.5)
    }

    /// Apps that can own switchable windows. Call on the main thread.
    static func candidateApps() -> [NSRunningApplication] {
        NSWorkspace.shared.runningApplications.filter {
            $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier > 0
        }
    }

    // MARK: Snapshot

    /// Apps already given the Chromium/Electron AX nudge. Only touched from
    /// the controller's serial index queue.
    private static var nudgedPIDs = Set<pid_t>()

    /// Builds the merged window list: AX windows (current Space, minimized,
    /// hidden apps) plus window-server-only windows (other Spaces), which are
    /// listed only when their title is readable (needs Screen Recording).
    static func snapshot(apps: [NSRunningApplication], frontmostPID: pid_t?) -> Snapshot {
        var entries: [WindowEntry] = []
        var knownIDs = Set<CGWindowID>()
        // AX windows whose window ID could not be read: frame-matched against
        // offscreen window-server entries as a fallback.
        var unidentified: [(pid: pid_t, frame: CGRect)] = []

        for app in apps {
            let name = app.localizedName ?? app.bundleURL?.deletingPathExtension().lastPathComponent ?? "App"
            let hidden = app.isHidden
            for window in axWindows(of: app) {
                guard axString(window, kAXRoleAttribute) == kAXWindowRole else { continue }
                let minimized = axBool(window, kAXMinimizedAttribute) ?? false
                guard minimized || isUserWindow(window) else { continue }
                let frame = axFrame(window)
                if let frame, frame.width < 20 || frame.height < 20 { continue }

                var rawID: CGWindowID = 0
                let windowID = _AXUIElementGetWindow(window, &rawID) == .success && rawID != 0 ? rawID : nil
                if let windowID {
                    guard knownIDs.insert(windowID).inserted else { continue }
                } else if let frame, minimized || hidden {
                    unidentified.append((app.processIdentifier, frame))
                }

                entries.append(WindowEntry(app: app, appName: name, window: window, windowID: windowID,
                                           title: cleanTitle(axString(window, kAXTitleAttribute)),
                                           minimized: minimized, appHidden: hidden))
            }
        }

        let screenRecordingGranted = CGPreflightScreenCaptureAccess()
        var sawUntitled = false
        let appsByPID = Dictionary(apps.map { ($0.processIdentifier, $0) }, uniquingKeysWith: { a, _ in a })
        let list = CGWindowListCopyWindowInfo([.optionAll, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []

        for info in list {
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  // Current-Space windows are already covered by the AX pass.
                  (info[kCGWindowIsOnscreen as String] as? Bool) != true,
                  let pidNumber = info[kCGWindowOwnerPID as String] as? Int,
                  let app = appsByPID[pid_t(pidNumber)],
                  let number = info[kCGWindowNumber as String] as? Int,
                  !knownIDs.contains(CGWindowID(number)),
                  let boundsDict = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: boundsDict),
                  bounds.width >= 20, bounds.height >= 20,
                  (info[kCGWindowAlpha as String] as? Double ?? 1) > 0 else { continue }

            // Without Screen Recording the window server withholds titles;
            // skip those rather than listing anonymous placeholders.
            guard let title = info[kCGWindowName as String] as? String, !title.isEmpty else {
                if screenRecordingGranted { sawUntitled = true }
                continue
            }
            let pid = pid_t(pidNumber)
            let duplicate = unidentified.contains { candidate in
                candidate.pid == pid
                    && abs(candidate.frame.minX - bounds.minX) < 12 && abs(candidate.frame.minY - bounds.minY) < 12
                    && abs(candidate.frame.width - bounds.width) < 12 && abs(candidate.frame.height - bounds.height) < 12
            }
            if duplicate { continue }

            knownIDs.insert(CGWindowID(number))
            entries.append(WindowEntry(app: app, appName: app.localizedName ?? "App", window: nil,
                                       windowID: CGWindowID(number), title: cleanTitle(title),
                                       minimized: false, appHidden: app.isHidden))
        }

        return Snapshot(entries: ordered(entries, frontmostPID: frontmostPID),
                        sawUntitledOffscreenWindow: sawUntitled,
                        screenRecordingGranted: screenRecordingGranted)
    }

    // MARK: Ordering

    /// ⌘⇥-style order: frontmost app first, then apps by their frontmost
    /// on-screen window; within an app, on-screen windows front-to-back, then
    /// minimized / hidden / other-Space windows in their existing order.
    /// Cheap enough to run synchronously before painting a cached list.
    static func ordered(_ entries: [WindowEntry], frontmostPID: pid_t?) -> [WindowEntry] {
        var appRank: [pid_t: Int] = [:]
        var windowRank: [CGWindowID: Int] = [:]
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID) as? [[String: Any]] ?? []
        for (index, info) in list.enumerated() {
            // Layer 0 only: menu-bar extras and overlays live on higher layers
            // and would otherwise rank their apps above the one in use.
            guard (info[kCGWindowLayer as String] as? Int) == 0,
                  let pid = info[kCGWindowOwnerPID as String] as? Int,
                  let number = info[kCGWindowNumber as String] as? Int else { continue }
            if appRank[pid_t(pid)] == nil { appRank[pid_t(pid)] = appRank.count }
            windowRank[CGWindowID(number)] = index
        }

        func key(_ entry: WindowEntry, _ index: Int) -> (Int, Int, Int, Int) {
            let app = entry.pid == frontmostPID ? -1 : appRank[entry.pid] ?? Int.max
            let window = entry.windowID.flatMap { windowRank[$0] }
            return (app, window == nil ? 1 : 0, window ?? 0, index)
        }
        return entries.enumerated()
            .map { (key: key($0.element, $0.offset), entry: $0.element) }
            .sorted { $0.key < $1.key }
            .map(\.entry)
    }

    // MARK: Search

    /// Every whitespace-separated term must match the title or the app name
    /// (case- and diacritic-insensitive). Matches at a word start rank higher;
    /// ties keep the ⌘⇥ order.
    static func search(_ entries: [WindowEntry], query: String) -> [Match] {
        let terms = query.split(whereSeparator: \.isWhitespace).map(String.init)
        guard !terms.isEmpty else { return entries.map { Match(entry: $0, titleRanges: []) } }

        var scored: [(match: Match, score: Int, index: Int)] = []
        for (index, entry) in entries.enumerated() {
            var score = 0
            var ranges: [NSRange] = []
            var matchedAll = true
            for term in terms {
                let inTitle = locate(term, in: entry.title)
                let inApp = locate(term, in: entry.appName)
                guard inTitle != nil || inApp != nil else { matchedAll = false; break }
                if let inTitle { ranges.append(inTitle.range) }
                score += max(inTitle.map { $0.range.location == 0 ? 4 : $0.atWordStart ? 3 : 1 } ?? 0,
                             inApp.map { $0.atWordStart ? 2 : 1 } ?? 0)
            }
            if matchedAll {
                scored.append((Match(entry: entry, titleRanges: ranges), score, index))
            }
        }
        return scored
            .sorted { $0.score != $1.score ? $0.score > $1.score : $0.index < $1.index }
            .map(\.match)
    }

    /// First occurrence of `term` in `text`, preferring one at a word start.
    private static func locate(_ term: String, in text: String) -> (range: NSRange, atWordStart: Bool)? {
        let string = text as NSString
        var first: NSRange?
        var searchRange = NSRange(location: 0, length: string.length)
        while searchRange.length > 0 {
            let found = string.range(of: term, options: [.caseInsensitive, .diacriticInsensitive], range: searchRange)
            guard found.location != NSNotFound else { break }
            if isWordStart(string, at: found.location) { return (found, true) }
            if first == nil { first = found }
            let next = NSMaxRange(found)
            searchRange = NSRange(location: next, length: string.length - next)
        }
        return first.map { ($0, false) }
    }

    private static func isWordStart(_ string: NSString, at location: Int) -> Bool {
        guard location > 0 else { return true }
        guard let previous = Unicode.Scalar(string.character(at: location - 1)) else { return false }
        if !CharacterSet.alphanumerics.contains(previous) { return true }
        // camelCase boundary: "fooBar" matches "bar" at a word start.
        if let current = Unicode.Scalar(string.character(at: location)),
           CharacterSet.lowercaseLetters.contains(previous),
           CharacterSet.uppercaseLetters.contains(current) {
            return true
        }
        return false
    }

    // MARK: Activation

    static func activate(_ entry: WindowEntry) {
        let app = entry.app
        guard !app.isTerminated else { return }
        if app.isHidden { app.unhide() }
        if let window = entry.window {
            if entry.minimized {
                AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
            }
            AXUIElementSetAttributeValue(window, kAXMainAttribute as CFString, kCFBooleanTrue)
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
        // Window-server-only entries (another Space): activating the app
        // switches to its Space and raises its key window — the closest
        // public API gets.
        NSApp.yieldActivation(to: app)
        app.activate(options: [])
        guard let window = entry.window else { return }
        // Some apps bring their own key window forward on activation; raise
        // the chosen one again once that has happened.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.1) {
            AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        }
    }

    // MARK: AX helpers

    private static func axWindows(of app: NSRunningApplication) -> [AXUIElement] {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        func read() -> [AXUIElement]? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &raw) == .success else { return nil }
            return raw as? [AXUIElement]
        }
        if let list = read(), !list.isEmpty { return list }
        // Chromium/Electron apps build their AX tree only after this nudge;
        // it can take a moment, so the next refresh picks the windows up.
        if nudgedPIDs.insert(app.processIdentifier).inserted {
            AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
            return read() ?? []
        }
        return []
    }

    /// Real windows are standard windows, or at least closable ones. This
    /// drops widget windows that apps expose as AXWindow — Chrome's ⌘F find
    /// bar (AXUnknown, no close button), Finder's desktop, tool palettes.
    private static func isUserWindow(_ window: AXUIElement) -> Bool {
        if axString(window, kAXSubroleAttribute) == kAXStandardWindowSubrole { return true }
        var closeButton: CFTypeRef?
        return AXUIElementCopyAttributeValue(window, kAXCloseButtonAttribute as CFString, &closeButton) == .success
            && closeButton != nil
    }

    /// One line, single-spaced: some titles carry newlines or runs of spaces.
    private static func cleanTitle(_ title: String?) -> String {
        (title ?? "").split(whereSeparator: \.isWhitespace).joined(separator: " ")
    }

    private static func axString(_ element: AXUIElement, _ attribute: String) -> String? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? String
    }

    private static func axBool(_ element: AXUIElement, _ attribute: String) -> Bool? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, attribute as CFString, &value) == .success else { return nil }
        return value as? Bool
    }

    private static func axFrame(_ element: AXUIElement) -> CGRect? {
        var positionRef: CFTypeRef?
        var sizeRef: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &positionRef) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &sizeRef) == .success,
              let positionRef, let sizeRef,
              CFGetTypeID(positionRef) == AXValueGetTypeID(),
              CFGetTypeID(sizeRef) == AXValueGetTypeID() else { return nil }
        var point = CGPoint.zero
        var size = CGSize.zero
        guard AXValueGetValue(positionRef as! AXValue, .cgPoint, &point),
              AXValueGetValue(sizeRef as! AXValue, .cgSize, &size) else { return nil }
        return CGRect(origin: point, size: size)
    }
}
