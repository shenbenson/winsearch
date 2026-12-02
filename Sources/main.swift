import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var overlay: OverlayController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        installAppMenu()
        let controller = OverlayController()
        overlay = controller
        installStatusItem(controller: controller)
        if !AXIsProcessTrusted() {
            Permissions.offerGrantHelp()
        }
    }

    /// Accessory apps have no menu bar, and macOS delivers ⌘A/⌘C/⌘V/⌘X via
    /// Edit-menu items — without one the search field loses select-all and
    /// clipboard shortcuts.
    private func installAppMenu() {
        let mainMenu = NSMenu()
        let edit = NSMenu(title: "Edit")
        edit.addItem(withTitle: "Cut", action: #selector(NSText.cut(_:)), keyEquivalent: "x")
        edit.addItem(withTitle: "Copy", action: #selector(NSText.copy(_:)), keyEquivalent: "c")
        edit.addItem(withTitle: "Paste", action: #selector(NSText.paste(_:)), keyEquivalent: "v")
        edit.addItem(withTitle: "Select All", action: #selector(NSText.selectAll(_:)), keyEquivalent: "a")
        let editItem = NSMenuItem()
        editItem.submenu = edit
        mainMenu.addItem(editItem)
        NSApp.mainMenu = mainMenu
    }

    private func installStatusItem(controller: OverlayController) {
        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "macwindow", accessibilityDescription: "WinSearch")

        let menu = NSMenu()
        let search = NSMenuItem(title: "Search Windows (⌥Space)",
                                action: #selector(OverlayController.toggle(_:)),
                                keyEquivalent: "")
        search.target = controller
        menu.addItem(search)
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit WinSearch", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        item.menu = menu
    }
}

let app = NSApplication.shared
let delegate = AppDelegate()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
