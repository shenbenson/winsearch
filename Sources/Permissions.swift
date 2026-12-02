import AppKit
import ApplicationServices

enum Permissions {
    private static var lastPrompt = Date.distantPast

    static var accessibilityGranted: Bool { AXIsProcessTrusted() }
    static var screenRecordingGranted: Bool { CGPreflightScreenCaptureAccess() }

    /// Shows the system Accessibility prompt, which also adds WinSearch to
    /// System Settings → Privacy & Security → Accessibility so it can simply
    /// be toggled on. TCC shows it once per signature; later calls are no-ops.
    static func promptForAccessibility() {
        guard Date().timeIntervalSince(lastPrompt) > 5 else { return }
        lastPrompt = Date()
        AXIsProcessTrustedWithOptions(
            [kAXTrustedCheckOptionPrompt.takeUnretainedValue(): kCFBooleanTrue] as CFDictionary)
    }

    static func openAccessibilitySettings() {
        promptForAccessibility()
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")
    }

    /// Registers WinSearch in the Screen Recording list (the system prompt
    /// appears only the first time) and opens that pane.
    static func openScreenRecordingSettings() {
        let key = "screenRecordingRequested"
        guard UserDefaults.standard.bool(forKey: key) else {
            // First time: the system prompt has its own Open System Settings
            // button — opening the pane as well would stack two dialogs.
            UserDefaults.standard.set(true, forKey: key)
            CGRequestScreenCaptureAccess()
            return
        }
        open("x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture")
    }

    private static func open(_ url: String) {
        if let url = URL(string: url) { NSWorkspace.shared.open(url) }
    }
}
