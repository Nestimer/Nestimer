import Foundation
import AppKit
import IOKit.pwr_mgt

/// Core logic: decides whether to lock/unlock based on current policy and usage.
class PolicyEnforcer {
    private let lockScreen = LockScreenWindow()
    private let notifications: NotificationManager
    private let mediaController = MediaController()
    private let keyboardGuard = KeyboardGuard()
    /// Freeze-everything + kiosk + keyboard guard while locked. Dry-run in dev mode.
    private var deepLock: DeepLock!
    private var powerOffObserver: NSObjectProtocol?
    private var launchObserver: NSObjectProtocol?
    private var activateObserver: NSObjectProtocol?
    /// Held while locked with a keep-running app (Roblox) open, so forcing the display to
    /// sleep never lets the whole Mac idle-sleep and disconnect it. Lid close still sleeps.
    private var systemSleepAssertion: IOPMAssertionID?
    private static let frozenStorePath: String = {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return base.appendingPathComponent("NesTimerAgent/frozen-pids.json").path
    }()
    private var lastPolicyLimitMinutes: Int?
    /// Last-seen device cap, as a double optional: `nil` (outer) means "no policy evaluated
    /// yet", `.some(nil)` means "a policy was evaluated and it had no cap". This distinguishes
    /// "never seen" from "seen and absent" so that a cap appearing (nil -> value) is detected
    /// as a change just like a cap disappearing or moving.
    private var lastDeviceCapMinutes: Int??
    /// Tracks which warning thresholds have been crossed (remaining went below this value).
    private var warningThresholdsCrossed: Set<Int> = []
    private var previousRemaining: Double?
    /// Temporary unlock granted via TOTP code.
    private var temporaryUnlockUntil: Date?
    /// Parent-granted bonus window from the server. Refreshed on each evaluate().
    private var bonusUntil: Date?
    /// Puts the display to sleep after 2 idle minutes behind the lock screen.
    private var displaySleepGate = DisplaySleepGate(threshold: 120, repeatEvery: 300)
    /// Whether the lock screen is currently visible (used to drive fast sync).
    private(set) var isLocked: Bool = false

    /// True while a TOTP-granted temporary unlock window is active.
    var isTemporaryUnlockActive: Bool {
        guard let until = temporaryUnlockUntil else { return false }
        return Date() < until
    }

    /// True while a parent-granted bonus window is active.
    var isBonusActive: Bool {
        guard let until = bonusUntil else { return false }
        return Date() < until
    }

    init(notificationManager: NotificationManager) {
        self.notifications = notificationManager
        // A previous instance killed mid-lock may have left apps frozen: resume them first.
        DeepLock.recoverFromCrash(storePath: Self.frozenStorePath, snapshot: ProcessSnapshot.current()) { pid, sig in
            kill(pid, sig)
        }
        #if DEBUG
        deepLock = makeDeepLock(dryRun: true)
        #else
        deepLock = makeDeepLock(dryRun: false)
        #endif
        observeWorkspace()
    }

    private func makeDeepLock(dryRun: Bool) -> DeepLock {
        DeepLock(
            snapshot: { ProcessSnapshot.current() },
            signal: { pid, sig in _ = kill(pid, sig) },
            harden: { [weak self] on in
                guard let self else { return }
                if on {
                    KioskMode.enter()
                    self.keyboardGuard.start()
                } else {
                    self.keyboardGuard.stop()
                    KioskMode.exit()
                }
            },
            ownPID: getpid(),
            uid: getuid(),
            storePath: Self.frozenStorePath,
            dryRun: dryRun
        )
    }

    private func observeWorkspace() {
        let center = NSWorkspace.shared.notificationCenter
        // Shutdown/restart/logout confirmed: frozen apps would stall it, so resume everything.
        // If an app cancels the shutdown and we are still running a minute later, re-freeze.
        powerOffObserver = center.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self else { return }
            NSLog("[NesTimerAgent] PolicyEnforcer: power off requested, resuming frozen apps")
            self.deepLock.powerOff()
            self.mediaController.resumeFrozenApps()
            DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in
                guard let self, self.isLocked else { return }
                NSLog("[NesTimerAgent] PolicyEnforcer: still running after power off request, re-engaging deep lock")
                self.deepLock.engage()
                self.mediaController.reapplyFreeze()
            }
        }
        // An app left running behind the lock (Roblox) can activate itself and take keyboard
        // focus from the code field: take it straight back.
        activateObserver = center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { [weak self] note in
            guard let self, self.isLocked, !self.lockScreen.devMode,
                  let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  app.processIdentifier != getpid() else { return }
            NSLog("[NesTimerAgent] PolicyEnforcer: \(app.bundleIdentifier ?? "?") activated while locked, reclaiming focus")
            self.lockScreen.refocus()
        }
        // Catch apps opened while locked without waiting for the next evaluate().
        launchObserver = center.addObserver(forName: NSWorkspace.didLaunchApplicationNotification, object: nil, queue: .main) { [weak self] _ in
            guard let self, self.isLocked else { return }
            self.deepLock.refresh()
        }
    }

    /// Set a callback for when a TOTP code is submitted on the lock screen.
    func setCodeHandler(_ handler: @escaping (String) -> Void) {
        lockScreen.onCodeSubmitted = handler
    }

    /// Grant temporary access (e.g. 30 minutes) — hides lock screen immediately.
    func grantTemporaryAccess(minutes: Int = 30) {
        temporaryUnlockUntil = Date().addingTimeInterval(TimeInterval(minutes * 60))
        lockScreen.hide()
        transitionToUnlocked()
        NSLog("[NesTimerAgent] Temporary access granted for \(minutes) minutes (until \(temporaryUnlockUntil!))")
    }

    /// Called every few seconds: sleeps the display once the child has left the locked Mac
    /// alone for a while. Frozen apps can hold display-sleep assertions, so macOS's own idle
    /// timer would never fire. Any input wakes the display back onto the lock screen.
    func sleepDisplayIfIdle() {
        updateSystemSleepAssertion()
        guard let idle = UsageTracker.hidIdleSeconds(),
              displaySleepGate.shouldSleep(locked: isLocked, idleSeconds: idle) else { return }
        if lockScreen.devMode {
            NSLog("[NesTimerAgent] PolicyEnforcer(dry-run): would sleep display (idle \(Int(idle))s)")
            return
        }
        NSLog("[NesTimerAgent] PolicyEnforcer: locked and idle \(Int(idle))s, sleeping display")
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        task.arguments = ["displaysleepnow"]
        do { try task.run() } catch {
            NSLog("[NesTimerAgent] PolicyEnforcer: pmset displaysleepnow failed: \(error)")
        }
    }

    private func updateSystemSleepAssertion() {
        let keepAwake = isLocked && deepLock.enabled && NSWorkspace.shared.runningApplications.contains {
            $0.bundleIdentifier.map { DeepLockRules.keepRunningBundleIDs[$0] != nil } ?? false
        }
        if keepAwake, systemSleepAssertion == nil {
            var id = IOPMAssertionID(0)
            let r = IOPMAssertionCreateWithName(kIOPMAssertionTypePreventUserIdleSystemSleep as CFString,
                                                IOPMAssertionLevel(kIOPMAssertionLevelOn),
                                                "NesTimer: keep an allowed app running behind the lock" as CFString, &id)
            if r == kIOReturnSuccess {
                systemSleepAssertion = id
                NSLog("[NesTimerAgent] PolicyEnforcer: holding system awake for a keep-running app")
            }
        } else if !keepAwake, let id = systemSleepAssertion {
            IOPMAssertionRelease(id)
            systemSleepAssertion = nil
            NSLog("[NesTimerAgent] PolicyEnforcer: released system-awake assertion")
        }
    }

    // MARK: - Lock state transitions (media control)

    private func transitionToLocked() {
        guard !isLocked else { return }
        isLocked = true
        mediaController.onLock()
        deepLock.engage()
    }

    private func transitionToUnlocked() {
        guard isLocked else { return }
        isLocked = false
        deepLock.disengage()
        mediaController.onUnlock()
    }

    /// The agent is exiting (quit, SIGTERM from the watchdog's update): resume everything it
    /// froze and drop hardening, so nothing stays frozen without an agent to undo it.
    func resumeAllForExit() {
        deepLock.powerOff()
        mediaController.resumeFrozenApps()
        keyboardGuard.stop()
        KioskMode.exit()
        NSLog("[NesTimerAgent] PolicyEnforcer: exiting, resumed frozen apps")
    }

    /// Apply the parent's kill switch. Turning it off while locked resumes everything deep lock
    /// froze, so the list-based freeze is re-applied to keep the old behavior exactly.
    private func applyDeepLockSwitch(_ on: Bool) {
        guard on != deepLock.enabled else { return }
        deepLock.setEnabled(on)
        if !on && isLocked {
            mediaController.reapplyFreeze()
        }
    }

    /// Enable dev mode on the lock screen (auto-unlock, emergency hotkey, lower window level).
    func configureDevMode(enabled: Bool, autoUnlockSeconds: TimeInterval = 10) {
        lockScreen.devMode = enabled
        lockScreen.devAutoUnlockSeconds = autoUnlockSeconds
        if enabled && !isLocked {
            deepLock = makeDeepLock(dryRun: true)
        }
        if enabled {
            NSLog("[NesTimerAgent] PolicyEnforcer: dev mode enabled (auto-unlock: \(Int(autoUnlockSeconds))s)")
        }
    }

    /// The activity currently active (with buffer), if any. Updated on each evaluate().
    private(set) var activeActivity: ScheduledActivity?
    /// End time (HH:MM) of current activity window (including buffer), for status bar display.
    private(set) var activeActivityEndsAt: String?

    /// Evaluate rules and enforce lock/unlock. Must be called on main thread.
    ///
    /// `usedMinutesToday` is the CHILD's total across all their devices; `deviceUsedMinutes`
    /// is this device's own usage, for the per-device ceiling. Pass the agent's live local
    /// counter for the latter when there is one — it is fresher than `policy.deviceUsedMinutes`,
    /// which is a server snapshot up to one sync interval old. Omitting it falls back to that
    /// snapshot.
    func evaluate(policy: ServerPolicy, usedMinutesToday: Double, deviceUsedMinutes: Double? = nil) {
        let deviceUsed = deviceUsedMinutes ?? policy.deviceUsedMinutes
        applyDeepLockSwitch(policy.deepLockEnabled)
        // 0. Check scheduled activities (highest priority — bypasses downtime + limit)
        let (active, endsAt) = findActiveActivity(in: policy.activities ?? [])
        activeActivity = active
        activeActivityEndsAt = endsAt
        if active != nil {
            lockScreen.hide()
            transitionToUnlocked()
            return
        }

        // Check temporary unlock (granted via TOTP code)
        if let unlockUntil = temporaryUnlockUntil {
            if Date() < unlockUntil {
                lockScreen.hide()
                transitionToUnlocked()
                return  // Temporary override active
            } else {
                temporaryUnlockUntil = nil  // Expired
            }
        }

        // Check parent-granted bonus window (server-driven)
        bonusUntil = policy.bonusUntilDate
        if let until = bonusUntil, Date() < until {
            lockScreen.hide()
            transitionToUnlocked()
            return
        }

        // Reset warnings if policy limit OR device cap changed (parent granted more time,
        // or raised/lowered/added/removed the per-device ceiling). lastDeviceCapMinutes is a
        // double optional: the outer nil means "no policy evaluated yet" (never treated as a
        // change), while `.some(nil)` means "evaluated and there was no cap" — this lets a cap
        // appearing from nil be detected as a change, not just a cap moving between two values.
        let capChanged = lastDeviceCapMinutes.map { $0 != policy.deviceCapMinutes } ?? false
        if let lastLimit = lastPolicyLimitMinutes,
           lastLimit != policy.screenTimeLimitMinutes || capChanged {
            warningThresholdsCrossed.removeAll()
            previousRemaining = nil
        }
        lastPolicyLimitMinutes = policy.screenTimeLimitMinutes
        lastDeviceCapMinutes = policy.deviceCapMinutes

        // 1. Check downtime
        if policy.downtimeEnabled && isInDowntime(start: policy.downtimeStart, end: policy.downtimeEnd) {
            lockScreen.show(reason: .downtime(until: policy.downtimeEnd))
            transitionToLocked()
            deepLock.refresh()
            return
        }

        // 2. Check screen time limit
        if policy.screenTimeEnabled {
            let remaining = RemainingTime.minutes(
                limitMinutes: policy.screenTimeLimitMinutes,
                childUsedMinutes: usedMinutesToday,
                deviceCapMinutes: policy.deviceCapMinutes,
                deviceUsedMinutes: deviceUsed
            )

            // Lock when less than 1 minute remaining (menu shows 0m at this point)
            if remaining < 1 {
                let source = RemainingTime.binding(
                    limitMinutes: policy.screenTimeLimitMinutes,
                    childUsedMinutes: usedMinutesToday,
                    deviceCapMinutes: policy.deviceCapMinutes,
                    deviceUsedMinutes: deviceUsed
                )
                notifications.showTimeExpired()
                // On a tie (both limits reach zero together), .binding reports .sharedBudget —
                // deliberately, since the cap isn't what ran out first. Whoever binds strictly
                // gets the specific message; a tie gets the honest "shared budget" framing.
                lockScreen.show(reason: source == .deviceCap ? .deviceCapReached : .timeExpired)
                previousRemaining = remaining
                transitionToLocked()
                deepLock.refresh()
                return
            }

            // Warnings when remaining crosses below a threshold
            for threshold in [15, 10, 5, 1] {
                let thresholdDouble = Double(threshold)
                if remaining <= thresholdDouble && !warningThresholdsCrossed.contains(threshold) {
                    warningThresholdsCrossed.insert(threshold)
                    notifications.showTimeWarning(remainingMinutes: threshold)
                }
            }

            // Reset if time was added (remaining went back up past all thresholds)
            if remaining > 15 {
                warningThresholdsCrossed.removeAll()
            }

            previousRemaining = remaining
        }

        // No restrictions active — unlock
        lockScreen.hide()
        transitionToUnlocked()
    }

    // MARK: - Downtime check

    private func isInDowntime(start: String, end: String) -> Bool {
        let startTotal = parseTimeToMinutes(start)
        let endTotal = parseTimeToMinutes(end)

        // start == end means no downtime window (not "24h lock")
        guard startTotal != endTotal else { return false }

        let now = Date()
        let calendar = Calendar.current
        let currentHour = calendar.component(.hour, from: now)
        let currentMinute = calendar.component(.minute, from: now)
        let currentTotal = currentHour * 60 + currentMinute

        if startTotal < endTotal {
            // Same day range (e.g., 13:00 - 15:00)
            return currentTotal >= startTotal && currentTotal < endTotal
        } else {
            // Overnight (e.g., 22:00 - 08:00)
            return currentTotal >= startTotal || currentTotal < endTotal
        }
    }

    private func parseTimeToMinutes(_ time: String) -> Int {
        let parts = time.split(separator: ":").compactMap { Int($0) }
        guard parts.count == 2 else { return 0 }
        return parts[0] * 60 + parts[1]
    }

    // MARK: - Activity check

    /// Returns the currently active activity (considering buffer) and its end time, if any.
    private func findActiveActivity(in activities: [ScheduledActivity]) -> (ScheduledActivity?, String?) {
        let now = Date()
        let calendar = Calendar.current
        // Swift weekday: Sun=1..Sat=7 → convert to Mon=0..Sun=6
        let swiftWeekday = calendar.component(.weekday, from: now)
        let mondayBased = (swiftWeekday + 5) % 7
        let currentTotal = calendar.component(.hour, from: now) * 60 + calendar.component(.minute, from: now)

        for activity in activities where activity.enabled {
            let rawStart = parseTimeToMinutes(activity.startTime) - activity.bufferBeforeMinutes
            let rawEnd = parseTimeToMinutes(activity.endTime) + activity.bufferAfterMinutes
            let start = max(0, rawStart)
            let end = rawEnd  // can exceed 1440 for overnight

            // Check if this activity matches today (or yesterday for overnight)
            let isToday = activity.dayOfWeek == mondayBased
            let yesterday = (mondayBased + 6) % 7
            let isOvernightFromYesterday = activity.dayOfWeek == yesterday && end > 1440

            var active = false
            if isToday {
                if end <= 1440 {
                    // Normal same-day activity
                    active = currentTotal >= start && currentTotal < end
                } else {
                    // Overnight: starts today, extends past midnight
                    active = currentTotal >= start
                }
            } else if isOvernightFromYesterday {
                // We're in the early morning part of an overnight activity from yesterday
                let overflowEnd = end - 1440
                active = currentTotal < overflowEnd
            }

            if active {
                let displayEnd = end > 1440 ? end - 1440 : end
                let endH = displayEnd / 60
                let endM = displayEnd % 60
                let endStr = String(format: "%02d:%02d", endH % 24, endM)
                return (activity, endStr)
            }
        }
        return (nil, nil)
    }
}
