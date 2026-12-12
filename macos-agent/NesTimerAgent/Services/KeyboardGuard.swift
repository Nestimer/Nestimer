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
    /// The deep lock wants the guard on (between start() and stop()).
    private var wanted = false
    /// macOS's own lock screen / login window or another user's session is in front: the tap
    /// must not eat the account password, so it is removed until our session is back.
    private var pausedBySystem = false
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []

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
        wanted = true
        observeSessionChanges()
        guard !pausedBySystem else { return true }
        return installTap()
    }

    func stop() {
        wanted = false
        removeTap()
    }

    private func observeSessionChanges() {
        guard observers.isEmpty else { return }
        let distributed = DistributedNotificationCenter.default()
        let workspace = NSWorkspace.shared.notificationCenter
        let pause: (Notification) -> Void = { [weak self] n in self?.systemPause(true, n.name.rawValue) }
        let resume: (Notification) -> Void = { [weak self] n in self?.systemPause(false, n.name.rawValue) }
        observers = [
            (distributed, distributed.addObserver(forName: .init("com.apple.screenIsLocked"), object: nil, queue: .main, using: pause)),
            (distributed, distributed.addObserver(forName: .init("com.apple.screenIsUnlocked"), object: nil, queue: .main, using: resume)),
            (workspace, workspace.addObserver(forName: NSWorkspace.sessionDidResignActiveNotification, object: nil, queue: .main, using: pause)),
            (workspace, workspace.addObserver(forName: NSWorkspace.sessionDidBecomeActiveNotification, object: nil, queue: .main, using: resume)),
        ]
    }

    private func systemPause(_ paused: Bool, _ reason: String) {
        pausedBySystem = paused
        NSLog("[NesTimerAgent] KeyboardGuard: \(paused ? "paused" : "resumed") (\(reason))")
        if paused {
            removeTap()
        } else if wanted {
            installTap()
        }
    }

    @discardableResult
    private func installTap() -> Bool {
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

    private func removeTap() {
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

    deinit {
        removeTap()
        for (center, token) in observers { center.removeObserver(token) }
    }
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
    let subtype = type.rawValue == 14 ? Int(NSEvent(cgEvent: event)?.subtype.rawValue ?? -1) : -1
    let pass = DeepLockRules.shouldPass(eventType: type.rawValue, keyCode: keyCode,
                                        flags: event.flags.rawValue, systemSubtype: subtype)
    return pass ? Unmanaged.passUnretained(event) : nil
}
