import Carbon.HIToolbox
import CoreGraphics
import Foundation

/// A system-wide keyboard shortcut.
///
/// Uses Carbon's `RegisterEventHotKey` (works without extra permissions in normal apps
/// and borderless windows) and, when Input Monitoring permission is granted, adds a
/// listen-only `CGEventTap` so shortcuts also work inside exclusive fullscreen games.
final class HotKey {
    private var hotKeyRef: EventHotKeyRef?
    private var handlerRef: EventHandlerRef?
    private var eventTap: CFMachPort?
    private var runLoopSource: CFRunLoopSource?
    private let keyCode: UInt32
    private let cgModifiers: CGEventFlags
    private let action: () -> Void
    private var lastFired: CFAbsoluteTime = 0

    var hasFullscreenAccess: Bool { eventTap != nil }
    static var canListenEvents: Bool { CGPreflightListenEventAccess() }

    init?(keyCode: UInt32, modifiers: UInt32, action: @escaping () -> Void) {
        self.keyCode = keyCode
        self.cgModifiers = Self.cgFlags(from: modifiers)
        self.action = action

        var eventType = EventTypeSpec(eventClass: OSType(kEventClassKeyboard), eventKind: UInt32(kEventHotKeyPressed))
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        let installStatus = InstallEventHandler(GetApplicationEventTarget(), { _, _, userData in
            guard let userData else { return noErr }
            let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
            hotKey.trigger()
            return noErr
        }, 1, &eventType, selfPointer, &handlerRef)
        guard installStatus == noErr else { return nil }

        let id = EventHotKeyID(signature: OSType(0x434C_4250), id: 1)  // "CLBP"
        let status = RegisterEventHotKey(keyCode, modifiers, id, GetApplicationEventTarget(), 0, &hotKeyRef)
        guard status == noErr else {
            if let handlerRef { RemoveEventHandler(handlerRef) }
            return nil
        }

        if Self.canListenEvents {
            installEventTap()
        }
    }

    deinit {
        if let hotKeyRef { UnregisterEventHotKey(hotKeyRef) }
        if let handlerRef { RemoveEventHandler(handlerRef) }
        if let eventTap {
            CGEvent.tapEnable(tap: eventTap, enable: false)
            CFMachPortInvalidate(eventTap)
        }
        if let runLoopSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), runLoopSource, .commonModes)
        }
    }

    private func trigger() {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            let now = CFAbsoluteTimeGetCurrent()
            guard now - self.lastFired > 0.35 else { return }
            self.lastFired = now
            self.action()
        }
    }

    private func installEventTap() {
        let mask = CGEventMask(1 << CGEventType.keyDown.rawValue)
        let selfPointer = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .listenOnly,
            eventsOfInterest: mask,
            callback: { _, type, event, userData in
                guard let userData else { return Unmanaged.passUnretained(event) }
                let hotKey = Unmanaged<HotKey>.fromOpaque(userData).takeUnretainedValue()
                if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
                    if let tap = hotKey.eventTap {
                        CGEvent.tapEnable(tap: tap, enable: true)
                    }
                    return Unmanaged.passUnretained(event)
                }
                if type == .keyDown,
                   event.getIntegerValueField(.keyboardEventAutorepeat) == 0,
                   UInt32(event.getIntegerValueField(.keyboardEventKeycode)) == hotKey.keyCode {
                    let relevant: CGEventFlags = [.maskControl, .maskShift, .maskAlternate, .maskCommand]
                    if event.flags.intersection(relevant) == hotKey.cgModifiers {
                        hotKey.trigger()
                    }
                }
                return Unmanaged.passUnretained(event)
            },
            userInfo: selfPointer
        ) else { return }

        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        eventTap = tap
        runLoopSource = source
    }

    private static func cgFlags(from carbonModifiers: UInt32) -> CGEventFlags {
        var flags: CGEventFlags = []
        if carbonModifiers & UInt32(controlKey) != 0 { flags.insert(.maskControl) }
        if carbonModifiers & UInt32(shiftKey) != 0 { flags.insert(.maskShift) }
        if carbonModifiers & UInt32(optionKey) != 0 { flags.insert(.maskAlternate) }
        if carbonModifiers & UInt32(cmdKey) != 0 { flags.insert(.maskCommand) }
        return flags
    }

    /// True if macOS itself uses this combination (System Settings → Keyboard →
    /// Keyboard Shortcuts), e.g. screenshots, Spotlight, Mission Control.
    static func isUsedByMacOS(keyCode: UInt32, modifiers: UInt32) -> Bool {
        var list: Unmanaged<CFArray>?
        guard CopySymbolicHotKeys(&list) == noErr,
              let entries = list?.takeRetainedValue() as? [[String: Any]]
        else { return false }
        let relevant = UInt32(cmdKey | optionKey | controlKey | shiftKey)
        return entries.contains { entry in
            guard (entry[kHISymbolicHotKeyEnabled as String] as? Bool) == true,
                  let code = entry[kHISymbolicHotKeyCode as String] as? Int,
                  let mods = entry[kHISymbolicHotKeyModifiers as String] as? Int
            else { return false }
            return UInt32(code) == keyCode && (UInt32(mods) & relevant) == (modifiers & relevant)
        }
    }
}
