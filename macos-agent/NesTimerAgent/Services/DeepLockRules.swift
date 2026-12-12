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
