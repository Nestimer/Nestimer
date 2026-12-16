import Foundation

/// One process as seen by the deep lock. Built by `ProcessSnapshot.current()` from libproc +
/// NSWorkspace; plain data so the freeze rules can be tested without a running app.
struct ProcSnapshot: Equatable {
    let pid: Int32
    let ppid: Int32
    let uid: UInt32
    /// Process start time in microseconds since the epoch. Guards against PID reuse.
    let startTime: UInt64
    /// Last path component of the executable (`proc_pidpath`); `p_comm` truncates to 16 chars.
    let executableName: String
    let bundleID: String?
    /// `NSRunningApplication.activationPolicy == .regular`: an app with a Dock icon and windows.
    let isRegularApp: Bool
    /// In `DeepLockRules.keepRunningBundleIDs` AND its running code carries the vendor's
    /// Developer ID signature (`KeepRunningVerifier`). A bundle ID alone is trivially spoofed.
    var keepRunning: Bool = false
}

/// Pure decisions for the deep lock: which processes to freeze, which key events to let through.
enum DeepLockRules {
    /// Never frozen: freezing these can hang the login session or the lock screen itself.
    static let protectedBundleIDs: Set<String> = [
        "com.apple.finder",
        "com.apple.loginwindow",
        "com.apple.dock",
        "com.apple.systemuiserver",
        "com.apple.controlcenter",
        "com.apple.notificationcenterui",
        "com.apple.WindowManager",
    ]

    /// Apps the parent lets keep running behind the lock screen (not frozen, nor their
    /// children), keyed by bundle ID → the Developer ID organization that must have signed
    /// them. Kiosk mode, focus reclaim and the keyboard guard still keep the child out.
    /// Roblox: the child AFK-farms and asked for the game not to stop while locked.
    static let keepRunningBundleIDs: [String: String] = [
        "com.roblox.RobloxPlayer": "Roblox Corporation",
    ]

    /// Safari and other WebKit apps play video in launchd-spawned helpers that are not
    /// children of the app, so the tree walk alone would miss them.
    static let webKitHelperPrefix = "com.apple.WebKit."

    /// Roots are the user's regular apps (minus protected ones) plus WebKit helpers; the
    /// result is the roots plus every same-user descendant. Other users' processes are walked
    /// through but never included (Terminal → root `login` → the user's shell and whatever it
    /// started). Our own PID, launchd and protected apps stop the walk entirely.
    static func freezeTargets(_ procs: [ProcSnapshot], ownPID: Int32, uid: UInt32) -> Set<Int32> {
        func blocked(_ p: ProcSnapshot) -> Bool {
            p.pid == ownPID || p.pid <= 1 ||
                p.keepRunning ||
                (p.bundleID.map { protectedBundleIDs.contains($0) } ?? false)
        }

        var children: [Int32: [ProcSnapshot]] = [:]
        for p in procs { children[p.ppid, default: []].append(p) }

        var targets = Set<Int32>()
        var visited = Set<Int32>()
        var queue = procs.filter { p in
            p.uid == uid && !blocked(p) && (p.isRegularApp || p.executableName.hasPrefix(webKitHelperPrefix))
        }
        while let p = queue.popLast() {
            guard visited.insert(p.pid).inserted else { continue }
            if p.uid == uid { targets.insert(p.pid) }
            for child in children[p.pid] ?? [] where !blocked(child) {
                queue.append(child)
            }
        }
        return targets
    }

    // MARK: - Keyboard

    /// Top-row 1–0, keypad 0–9, Delete, Forward Delete, Return, keypad Enter, Escape.
    static let allowedKeyCodes: Set<Int64> = [
        18, 19, 20, 21, 23, 22, 26, 28, 25, 29,
        82, 83, 84, 85, 86, 87, 88, 89, 91, 92,
        51, 117, 36, 76, 53,
    ]

    /// Command, Control, Option, fn, Shift. `numericPad` (0x200000) is deliberately absent:
    /// keypad digits carry it and must reach the code field.
    static let blockedModifierMask: UInt64 = 0x100000 | 0x40000 | 0x80000 | 0x800000 | 0x20000

    /// NX_SUBTYPE_POWER_KEY: the power button's shutdown dialog stays reachable while locked.
    static let powerKeySubtype = 1

    /// `eventType` is a `CGEventType` raw value; `systemSubtype` is the `NSEvent.subtype` of a
    /// system-defined (14) event. Key down/up pass only for an allowed key with no blocked
    /// modifier; modifier-only changes pass; the power key passes; everything else
    /// (media and brightness keys, scroll, trackpad gestures) is dropped.
    static func shouldPass(eventType: UInt32, keyCode: Int64, flags: UInt64, systemSubtype: Int = -1) -> Bool {
        switch eventType {
        case 10, 11:   // keyDown, keyUp
            return allowedKeyCodes.contains(keyCode) && flags & blockedModifierMask == 0
        case 12:       // flagsChanged
            return true
        case 14:       // systemDefined
            return systemSubtype == powerKeySubtype
        default:
            return false
        }
    }
}

/// Decides when to force the display to sleep while locked. Frozen apps (a paused video, a
/// game) can keep holding a "don't sleep the display" power assertion, so the screen used to
/// stay on behind the lock until the lid was closed. Fires once when HID idle time crosses
/// `threshold`, then again every `repeatEvery` seconds of continued idle (in case something
/// woke the display without input). Any input or an unlock re-arms it.
struct DisplaySleepGate {
    let threshold: Double
    let repeatEvery: Double
    private var lastFiredAtIdle: Double?

    init(threshold: Double, repeatEvery: Double) {
        self.threshold = threshold
        self.repeatEvery = repeatEvery
    }

    mutating func shouldSleep(locked: Bool, idleSeconds: Double) -> Bool {
        guard locked, idleSeconds >= threshold else {
            lastFiredAtIdle = nil
            return false
        }
        // Idle went down since the last fire: the user touched something and went idle again.
        if let last = lastFiredAtIdle, idleSeconds >= last, idleSeconds - last < repeatEvery {
            return false
        }
        lastFiredAtIdle = idleSeconds
        return true
    }
}
