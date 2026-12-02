import AppKit
import ApplicationServices

struct WindowEntry {
    let app: NSRunningApplication
    // nil for windows that are only visible via the window server
    // (typically on another Space).
    let window: AXUIElement?
    let title: String
    let minimized: Bool
    let cgWindowID: CGWindowID?
    var searchText: String { ((app.localizedName ?? "") + " " + title).lowercased() }
}

enum Permissions {
    private static var lastOffer = Date.distantPast

    /// Triggers the system Accessibility prompt, which also registers WinSearch in
    /// System Settings → Privacy & Security → Accessibility so it can simply be toggled on.
    /// TCC shows the prompt once per build; later calls are harmless no-ops while untrusted.
    static func offerGrantHelp() {
        guard Date().timeIntervalSince(lastOffer) > 5 else { return }
        lastOffer = Date()
        DispatchQueue.main.async {
            AXIsProcessTrustedWithOptions(
                [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): kCFBooleanTrue] as CFDictionary)
        }
    }
}

enum WindowIndex {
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

    private static func windows(of app: NSRunningApplication) -> [AXUIElement] {
        let axApp = AXUIElementCreateApplication(app.processIdentifier)
        func readWindows() -> [AXUIElement]? {
            var raw: CFTypeRef?
            guard AXUIElementCopyAttributeValue(axApp, kAXWindowsAttribute as CFString, &raw) == .success,
                  let list = raw as? [AXUIElement] else { return nil }
            return list
        }
        if let list = readWindows(), !list.isEmpty { return list }
        // Chromium-family apps only expose their windows after this nudge.
        AXUIElementSetAttributeValue(axApp, "AXManualAccessibility" as CFString, kCFBooleanTrue)
        return readWindows() ?? []
    }

    /// pid → rank of the app's frontmost on-screen window, front-to-back (cmd-tab-ish order).
    private static func appZRank() -> [pid_t: Int] {
        guard let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else {
            return [:]
        }
        var rank: [pid_t: Int] = [:]
        var next = 0
        for info in list {
            guard let pidNumber = info[kCGWindowOwnerPID as String] as? Int else { continue }
            let pid = pid_t(pidNumber)
            if rank[pid] == nil {
                rank[pid] = next
                next += 1
            }
        }
        return rank
    }

    /// Frontmost-app-first app list; call on the main thread.
    static func orderedApps() -> [NSRunningApplication] {
        let rank = appZRank()
        return NSWorkspace.shared.runningApplications
            .filter { $0.activationPolicy == .regular && !$0.isTerminated && $0.processIdentifier > 0 }
            .sorted { (rank[$0.processIdentifier] ?? Int.max) < (rank[$1.processIdentifier] ?? Int.max) }
    }

    /// Returns the merged window list plus Screen Recording facts:
    /// `sawNamelessCGEntry` (a window-server window had no readable title) and
    /// `screenRecordingGranted` (current preflight state). The controller uses
    /// them to detect the false→true grant transition and relaunch once.
    /// Untitled other-Space windows are skipped rather than shown as
    /// placeholders, so without the grant the list is AX-only.
    static func snapshot(apps: [NSRunningApplication]) -> (entries: [WindowEntry], sawNamelessCGEntry: Bool, screenRecordingGranted: Bool) {
        let appsByPid = Dictionary(uniqueKeysWithValues: apps.map { ($0.processIdentifier, $0) })
        var axByPid: [pid_t: [(entry: WindowEntry, frame: CGRect?)]] = [:]

        for app in apps {
            for window in windows(of: app) {
                guard axString(window, kAXRoleAttribute) == "AXWindow" else { continue }
                let title = axString(window, kAXTitleAttribute) ?? ""
                let entry = WindowEntry(app: app,
                                        window: window,
                                        title: title.isEmpty ? "(untitled)" : title,
                                        minimized: axBool(window, kAXMinimizedAttribute) ?? false,
                                        cgWindowID: nil)
                axByPid[app.processIdentifier, default: []].append((entry, axFrame(window)))
            }
        }

        guard let list = CGWindowListCopyWindowInfo([.optionAll], kCGNullWindowID) as? [[String: Any]] else {
            return (axByPid.values.flatMap { $0.map(\.entry) }, false, false)
        }

        var cgOnly: [pid_t: [WindowEntry]] = [:]
        var sawNamelessCGEntry = false
        let screenRecordingGranted = CGPreflightScreenCaptureAccess()
        for info in list {
            guard let layer = info[kCGWindowLayer as String] as? Int, layer == 0,
                  let pidNumber = info[kCGWindowOwnerPID as String] as? Int,
                  let app = appsByPid[pid_t(pidNumber)],
                  let boundsAny = info[kCGWindowBounds as String],
                  let bounds = CGRect(dictionaryRepresentation: boundsAny as! CFDictionary),
                  bounds.width >= 10, bounds.height >= 10,
                  let windowNumber = (info[kCGWindowNumber as String] as? Int).map({ CGWindowID($0) }) else { continue }
            // Current-Space windows are already covered by the AX pass.
            guard (info[kCGWindowIsOnscreen as String] as? Bool) != true else { continue }

            let candidates = axByPid[pid_t(pidNumber)] ?? []
            let name = info[kCGWindowName as String] as? String
            // Without Screen Recording the window server withholds titles for
            // other-Space windows; skip those entirely instead of cluttering
            // the list with "(window)" placeholders.
            guard let name = name, !name.isEmpty else {
                if screenRecordingGranted { sawNamelessCGEntry = true }
                continue
            }
            // Offscreen CG windows are either minimized (the AX pass lists
            // those) or live on another Space (it doesn't). Only dedupe
            // against minimized AX entries — matching current-Space entries
            // would swallow other-Space windows with identical frames or
            // identical titles.
            let matched = candidates.contains { candidate in
                guard candidate.entry.minimized, let frame = candidate.frame else { return false }
                return abs(frame.minX - bounds.minX) < 12 && abs(frame.minY - bounds.minY) < 12
                    && abs(frame.width - bounds.width) < 12 && abs(frame.height - bounds.height) < 12
            }
            if matched { continue }

            let entry = WindowEntry(app: app,
                                    window: nil,
                                    title: name,
                                    minimized: false,
                                    cgWindowID: windowNumber)
            cgOnly[pid_t(pidNumber), default: []].append(entry)
        }

        var result: [WindowEntry] = []
        for app in apps {
            result.append(contentsOf: (axByPid[app.processIdentifier] ?? []).map(\.entry))
            result.append(contentsOf: cgOnly[app.processIdentifier] ?? [])
        }
        return (result, sawNamelessCGEntry, screenRecordingGranted)
    }

    private static func axFrame(_ element: AXUIElement) -> CGRect? {
        var position: CFTypeRef?
        var size: CFTypeRef?
        guard AXUIElementCopyAttributeValue(element, kAXPositionAttribute as CFString, &position) == .success,
              AXUIElementCopyAttributeValue(element, kAXSizeAttribute as CFString, &size) == .success,
              let positionRef = position, let sizeRef = size else { return nil }
        // AX guarantees AXValue payloads for these attributes.
        let positionValue = positionRef as! AXValue
        let sizeValue = sizeRef as! AXValue
        var point = CGPoint.zero
        var cgSize = CGSize.zero
        AXValueGetValue(positionValue, .cgPoint, &point)
        AXValueGetValue(sizeValue, .cgSize, &cgSize)
        return CGRect(origin: point, size: cgSize)
    }

    static func filter(_ entries: [WindowEntry], query: String) -> [WindowEntry] {
        let terms = query.lowercased().split(separator: " ").map(String.init)
        guard !terms.isEmpty else { return entries }
        return entries.filter { entry in terms.allSatisfy { entry.searchText.contains($0) } }
    }

    static func activate(_ entry: WindowEntry) {
        guard let window = entry.window else {
            // Window known only via the window server (typically on another
            // Space): activating the app switches to its Space and raises its
            // key window.
            entry.app.activate(options: [])
            return
        }
        if entry.minimized {
            AXUIElementSetAttributeValue(window, kAXMinimizedAttribute as CFString, kCFBooleanFalse)
        }
        AXUIElementPerformAction(window, kAXRaiseAction as CFString)
        entry.app.activate(options: [])
    }
}
