import AppKit
import Carbon.HIToolbox
import os

let hotKeyLog = Logger(subsystem: "com.bensonshen.winsearch", category: "hotkey")

/// Default shortcut: ⌥Space. Change these two values to rebind.
let hotKeyCode: UInt32 = UInt32(kVK_Space)       // 49 = Space
let hotKeyModifiers: UInt32 = UInt32(optionKey)  // ⌥ option

final class HotKeyCenter {
    private var hotKeyRef: EventHotKeyRef?
    private let box = CallbackBox()

    final class CallbackBox {
        var handler: (() -> Void)?
    }

    var handler: (() -> Void)? {
        get { box.handler }
        set { box.handler = newValue }
    }

    /// Returns false when the shortcut could not be registered — usually
    /// because another app already owns it.
    @discardableResult
    func register() -> Bool {
        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard),
                                      eventKind: UInt32(kEventHotKeyPressed))
        let hotKeyID = EventHotKeyID(signature: OSType(0x574E53), id: 1) // 'WNS'
        let handlerStatus = InstallEventHandler(GetApplicationEventTarget(), { _, event, userData in
            guard let event, let userData else { return noErr }
            var id = EventHotKeyID()
            guard GetEventParameter(event, EventParamName(kEventParamDirectObject), EventParamType(typeEventHotKeyID),
                                    nil, MemoryLayout<EventHotKeyID>.size, nil, &id) == noErr,
                  id.id == 1 else { return noErr }
            hotKeyLog.notice("hotkey event received")
            Unmanaged<HotKeyCenter.CallbackBox>.fromOpaque(userData).takeUnretainedValue().handler?()
            return noErr
        }, 1, &eventType, Unmanaged.passUnretained(box).toOpaque(), nil)
        guard handlerStatus == noErr else {
            hotKeyLog.error("InstallEventHandler failed: \(handlerStatus)")
            return false
        }
        let status = RegisterEventHotKey(hotKeyCode, hotKeyModifiers, hotKeyID, GetApplicationEventTarget(), 0, &hotKeyRef)
        guard status == noErr else {
            hotKeyLog.error("RegisterEventHotKey failed: \(status) — shortcut likely taken by another app")
            return false
        }
        return true
    }
}
