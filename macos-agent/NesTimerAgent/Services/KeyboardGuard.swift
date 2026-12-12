import AppKit
import ApplicationServices

/// While locked, a session-level event tap that drops every key event except what the TOTP
/// field needs (see `DeepLockRules.shouldPass`): F-keys, fn/⌘/⌃/⌥ combos, media and
/// brightness keys, Mission Control/Launchpad keys and trackpad gestures never reach macOS.
/// Needs the Accessibility permission; without it `start()` returns false and the lock
/// carries on with freezing + kiosk only.
final class KeyboardGuard {
    private var tap: CFMachPort?
    private var source: CFRunLoopSource?

    static var isTrusted: Bool { AXIsProcessTrusted() }

    /// Shows the system "allow Accessibility" prompt once per launch if not yet granted.
    static func promptOnce() {
        guard !isTrusted else { return }
        let key = kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String
        _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary)
        NSLog("[NesTimerAgent] KeyboardGuard: Accessibility not granted, prompted")
    }

    /// keyDown, keyUp, flagsChanged, systemDefined (media/brightness keys) and gesture types.
    private static let eventTypes: [UInt32] = [10, 11, 12, 14, 18, 19, 20, 22, 29, 30, 31]

    @discardableResult
    func start() -> Bool {
        guard tap == nil else { return true }
        guard Self.isTrusted else {
            NSLog("[NesTimerAgent] KeyboardGuard: not started, Accessibility permission missing")
            return false
        }
        let mask = Self.eventTypes.reduce(CGEventMask(0)) { $0 | (CGEventMask(1) << CGEventMask($1)) }
        let refcon = Unmanaged.passUnretained(self).toOpaque()
        guard let tap = CGEvent.tapCreate(
            tap: .cgSessionEventTap,
            place: .headInsertEventTap,
            options: .defaultTap,
            eventsOfInterest: mask,
            callback: keyboardGuardCallback,
            userInfo: refcon
        ) else {
            NSLog("[NesTimerAgent] KeyboardGuard: CGEvent.tapCreate failed")
            return false
        }
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
        self.tap = tap
        self.source = source
        NSLog("[NesTimerAgent] KeyboardGuard: started")
        return true
    }

    func stop() {
        guard let tap else { return }
        CGEvent.tapEnable(tap: tap, enable: false)
        if let source { CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes) }
        CFMachPortInvalidate(tap)
        self.tap = nil
        self.source = nil
        NSLog("[NesTimerAgent] KeyboardGuard: stopped")
    }

    fileprivate func reenable() {
        if let tap { CGEvent.tapEnable(tap: tap, enable: true) }
        NSLog("[NesTimerAgent] KeyboardGuard: tap was disabled by the system, re-enabled")
    }

    deinit { stop() }
}

private func keyboardGuardCallback(
    proxy: CGEventTapProxy, type: CGEventType, event: CGEvent, refcon: UnsafeMutableRawPointer?
) -> Unmanaged<CGEvent>? {
    if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
        if let refcon {
            Unmanaged<KeyboardGuard>.fromOpaque(refcon).takeUnretainedValue().reenable()
        }
        return Unmanaged.passUnretained(event)
    }
    let keyCode = event.getIntegerValueField(.keyboardEventKeycode)
    let pass = DeepLockRules.shouldPass(eventType: type.rawValue, keyCode: keyCode, flags: event.flags.rawValue)
    return pass ? Unmanaged.passUnretained(event) : nil
}
