import AppKit
import ServiceManagement

final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private var overlay: OverlayController!
    private var statusItem: NSStatusItem!

    func applicationDidFinishLaunching(_ notification: Notification) {
        WindowIndex.configure()
        overlay = OverlayController()
        installMainMenu()
        installStatusItem()
        if !Permissions.accessibilityGranted {
            Permissions.promptForAccessibility()
        }
    }

    /// Launching WinSearch again (Finder, Spotlight, `open`) opens the overlay.
    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        overlay.present()
        return false
    }

    /// Accessory apps have no visible menu bar, but macOS still routes ⌘A/⌘C/
    /// ⌘V/⌘X/⌘Z and ⌘W through main-menu items — without them the search
    /// field loses those shortcuts.
    private func installMainMenu() {
        let mainMenu = NSMenu()

        let file = NSMenu(title: "File")
        file.addItem(withTitle: "Close", action: #selector(OverlayController.close(_:)), keyEquivalent: "w")
            .target = overlay
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Undo", action: Selector(("undo:")), keyEquivalent: "z")
        edit.addItem(withTitle: "Redo", action: Selector(("redo:")), keyEquivalent: "Z")
        edit.addItem(.separator())
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")

        for submenu in [file, edit] {
            let item = NSMenuItem()
            item.submenu = submenu
            mainMenu.addItem(item)
        }
        NSApp.mainMenu = mainMenu
    }

    private func installStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        statusItem.button?.image = NSImage(systemSymbolName: "macwindow.on.rectangle", accessibilityDescription: "WinSearch")
            ?? NSImage(systemSymbolName: "macwindow", accessibilityDescription: "WinSearch")
        statusItem.button?.toolTip = overlay.hotKeyRegistered ? "WinSearch — ⌥Space" : "WinSearch"
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    // MARK: NSMenuDelegate — rebuilt on open so permission/login state is current

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        let search = NSMenuItem(title: "Search Windows", action: #selector(OverlayController.toggle(_:)),
                                keyEquivalent: overlay.hotKeyRegistered ? " " : "")
        search.keyEquivalentModifierMask = [.option]
        search.target = overlay
        menu.addItem(search)
        if !overlay.hotKeyRegistered {
            let note = NSMenuItem(title: "⌥Space is in use by another app", action: nil, keyEquivalent: "")
            note.isEnabled = false
            menu.addItem(note)
        }

        let needsAccessibility = !Permissions.accessibilityGranted
        let needsScreenRecording = !Permissions.screenRecordingGranted
        if needsAccessibility || needsScreenRecording {
            menu.addItem(.separator())
            if needsAccessibility {
                let item = NSMenuItem(title: "Allow Accessibility Access…",
                                      action: #selector(grantAccessibility), keyEquivalent: "")
                item.target = self
                item.image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: nil)
                menu.addItem(item)
            }
            if needsScreenRecording {
                let item = NSMenuItem(title: "Show Windows on Other Desktops…",
                                      action: #selector(grantScreenRecording), keyEquivalent: "")
                item.target = self
                item.toolTip = "Needs Screen Recording permission to read window titles on other desktops."
                menu.addItem(item)
            }
        }

        menu.addItem(.separator())
        let login = NSMenuItem(title: "Launch at Login", action: #selector(toggleLaunchAtLogin), keyEquivalent: "")
        login.target = self
        switch SMAppService.mainApp.status {
        case .enabled: login.state = .on
        case .requiresApproval: login.state = .mixed
        default: login.state = .off
        }
        menu.addItem(login)

        menu.addItem(.separator())
        let about = NSMenuItem(title: "About WinSearch", action: #selector(showAbout), keyEquivalent: "")
        about.target = self
        menu.addItem(about)
        menu.addItem(withTitle: "Quit WinSearch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
    }

    // MARK: Actions

    @objc private func grantAccessibility() {
        Permissions.openAccessibilitySettings()
    }

    @objc private func grantScreenRecording() {
        Permissions.openScreenRecordingSettings()
    }

    @objc private func toggleLaunchAtLogin() {
        let service = SMAppService.mainApp
        do {
            switch service.status {
            case .enabled:
                try service.unregister()
            case .requiresApproval:
                SMAppService.openSystemSettingsLoginItems()
            default:
                try service.register()
                if service.status == .requiresApproval {
                    SMAppService.openSystemSettingsLoginItems()
                }
            }
        } catch {
            NSApp.activate()
            NSAlert(error: error).runModal()
        }
    }

    @objc private func showAbout() {
        NSApp.activate()
        NSApp.orderFrontStandardAboutPanel(options: [
            .credits: NSAttributedString(string: "Search and jump to any open window with ⌥Space.",
                                         attributes: [.font: NSFont.systemFont(ofSize: 11),
                                                      .foregroundColor: NSColor.secondaryLabelColor]),
        ])
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
