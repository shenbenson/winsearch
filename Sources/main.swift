import AppKit
import ApplicationServices

final class AppDelegate: NSObject, NSApplicationDelegate {
    private var overlay: OverlayController?

    func applicationDidFinishLaunching(_ notification: Notification) {
        let controller = OverlayController()
        overlay = controller
        installStatusItem(controller: controller)
        if !AXIsProcessTrusted() {
            Permissions.offerGrantHelp()
        }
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
