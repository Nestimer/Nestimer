import AppKit
import UserNotifications
import ServiceManagement

class AppDelegate: NSObject, NSApplicationDelegate {
    private var statusBar: StatusBarController!
    private var agentConfig: AgentConfig!
    private var apiClient: APIClient!
    private var usageTracker: UsageTracker!
    private var policyEnforcer: PolicyEnforcer!
    private var notificationManager: NotificationManager!
    private var selfProtection: SelfProtection!

    private var syncTimer: Timer?
    private var tickTimer: Timer?
    /// True after the first successful server sync. Lock screen won't show before this.
    private var initialSyncCompleted = false
    /// Last fetched policy — used to calculate adaptive sync interval.
    private var lastPolicy: ServerPolicy?
    /// Timestamp of last successful sync.
    private var lastSyncTime: Date = .distantPast
    /// Minutes the child spent on their OTHER devices, from the last server snapshot.
    /// The local tracker only ever holds THIS device's own usage, so the child's shared
    /// total is this plus the local counter — see `childUsedMinutes()`.
    private var otherDevicesUsedMinutes: Double = 0
    /// Cached TOTP shared secret — stored in Keychain, not UserDefaults (child can't read).
    private var sharedSecret: String? {
        get { KeychainStore.get(key: "totp_shared_secret") }
        set {
            if let v = newValue { KeychainStore.set(key: "totp_shared_secret", value: v) }
            else { KeychainStore.delete(key: "totp_shared_secret") }
        }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        handleSIGTERM()
        NSLog("[NesTimerAgent] Application starting...")

        // Load config
        agentConfig = AgentConfig.load()

        // If another instance is already running from /Applications, kill it first
        // (happens during manual update when old agent is still alive)
        if !SystemInstaller.isRunningFromSystemLocation && SystemInstaller.isInstalled {
            killOtherInstances()
        }

        // Install or update as a protected system service (Release builds only).
        // Triggers when: not installed yet, OR running from outside /Applications (= update).
        if !agentConfig.devMode && (!SystemInstaller.isInstalled || !SystemInstaller.isRunningFromSystemLocation) {
            SystemInstaller.promptAndInstallIfNeeded()
        } else if !SystemInstaller.isInstalled && agentConfig.devMode {
            registerAsLoginItem()
        }

        guard !agentConfig.apiToken.isEmpty else {
            NSLog("[NesTimerAgent] ERROR: No API token configured.")
            showSetupRequiredAlert()
            return
        }

        if agentConfig.devMode {
            NSLog("[NesTimerAgent] ⚠️ DEV MODE ENABLED — lock screen will auto-dismiss, quit allowed")
        }

        // Initialize services
        apiClient = APIClient(serverURL: agentConfig.serverURL, apiToken: agentConfig.apiToken)
        usageTracker = UsageTracker()
        notificationManager = NotificationManager()
        policyEnforcer = PolicyEnforcer(notificationManager: notificationManager)
        selfProtection = SelfProtection()

        // Configure dev mode on enforcer (auto-unlock, emergency hotkey, floating window)
        policyEnforcer.configureDevMode(
            enabled: agentConfig.devMode,
            autoUnlockSeconds: agentConfig.devAutoUnlockSeconds
        )

        // Wire up TOTP code handler on lock screen
        policyEnforcer.setCodeHandler { [weak self] code in
            self?.handleCodeSubmission(code)
        }

        // Initialize menu bar
        statusBar = StatusBarController(usageTracker: usageTracker)
        statusBar.devMode = agentConfig.devMode

        // Request notification permissions
        notificationManager.requestPermission()

        // Start self-protection (skip in dev mode — allows normal quit)
        if !agentConfig.devMode {
            selfProtection.start()
            // Deep lock's keyboard guard needs Accessibility; the parent grants it once.
            KeyboardGuard.promptOnce()
        } else {
            NSLog("[NesTimerAgent] DEV: Self-protection DISABLED")
        }

        // Timer intervals: faster in dev mode for quick testing
        let tickInterval: TimeInterval = agentConfig.devMode ? 5 : 30
        let syncInterval: TimeInterval = agentConfig.devMode ? 10 : agentConfig.pollInterval

        // Start tracking timer
        tickTimer = Timer.scheduledTimer(withTimeInterval: tickInterval, repeats: true) { [weak self] _ in
            self?.performTick()
        }
        // Fire immediately
        performTick()

        // Adaptive sync timer — checks every 5s, syncs based on current state:
        //   Locked:              every 5s  (parent might change policy)
        //   < 5 min remaining:   every 10s (approaching limit)
        //   < 30 min remaining:  every 20s
        //   > 30 min remaining:  every 60s (idle, save bandwidth)
        //   Dev mode:            every 10s
        syncTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            guard let self else { return }
            self.policyEnforcer.sleepDisplayIfIdle()
            let elapsed = Date().timeIntervalSince(self.lastSyncTime)
            let interval = self.adaptiveSyncInterval()
            if elapsed >= interval {
                Task { await self.performSync() }
            }
        }
        // Initial sync
        Task { await performSync() }

        // Keep timers alive when menu is open
        RunLoop.current.add(tickTimer!, forMode: .common)
        RunLoop.current.add(syncTimer!, forMode: .common)

        NSLog("[NesTimerAgent] Started. Server: \(agentConfig.serverURL), poll: \(Int(syncInterval))s, devMode: \(agentConfig.devMode)")
    }

    func applicationWillTerminate(_ notification: Notification) {
        tickTimer?.invalidate()
        syncTimer?.invalidate()
        policyEnforcer?.resumeAllForExit()
    }

    /// SIGTERM (the watchdog's `pkill` before an update) does not go through
    /// applicationWillTerminate: catch it so frozen apps are resumed before exiting.
    private var sigtermSource: DispatchSourceSignal?

    private func handleSIGTERM() {
        signal(SIGTERM, SIG_IGN)
        let source = DispatchSource.makeSignalSource(signal: SIGTERM, queue: .main)
        source.setEventHandler { [weak self] in
            NSLog("[NesTimerAgent] SIGTERM received")
            self?.policyEnforcer?.resumeAllForExit()
            exit(0)
        }
        source.resume()
        sigtermSource = source
    }

    // MARK: - Core loop

    private func performTick() {
        // Don't count or evaluate until first server sync completes
        guard initialSyncCompleted else { return }
        // Pause counting during scheduled activity, TOTP temp unlock, or parent-granted bonus
        if policyEnforcer.activeActivity != nil || policyEnforcer.isTemporaryUnlockActive || policyEnforcer.isBonusActive {
            let current = usageTracker.getUsedMinutesToday()
            statusBar?.updateDisplay(deviceUsedMinutes: current)
            return
        }
        let usedMinutes = usageTracker.tick()
        statusBar?.updateDisplay(deviceUsedMinutes: usedMinutes)
    }

    /// The child's shared total: what they used on their other devices (last server
    /// snapshot) plus this device's live local counter, which is fresher than the snapshot.
    private func childUsedMinutes() -> Double {
        otherDevicesUsedMinutes + usageTracker.getUsedMinutesToday()
    }

    private func performSync() async {
        do {
            // One date for the whole sync. Every step below used to ask the clock again,
            // so a sync that started just before midnight fetched yesterday's total and
            // then reported it under today's date — the child woke up with yesterday's
            // minutes already spent.
            let syncDate = usageTracker.snapshot().date

            // Fetch policy from server
            let policy = try await apiClient.fetchConfig(localDate: syncDate)

            // The local tracker holds THIS device's own usage and nothing else. Reconciling
            // it against `usedMinutesToday` — the child's combined total across every device
            // — and then reporting the result back as this device's total would make each
            // device's usage row absorb the whole child's sum, which the next poll feeds back
            // in again: two Macs on one child inflate each other (30+20 → 50 → 70 → 120 → …)
            // until both lock permanently and only a manual database edit clears it.
            // Reconcile against the per-device figure instead — falling back to
            // `usedMinutesToday` on a server that reports no per-device breakdown at all,
            // where that value already IS this device's own total (see
            // `deviceUsedMinutesForReconciliation`).
            let serverDeviceUsed = policy.deviceUsedMinutesForReconciliation
            otherDevicesUsedMinutes = policy.otherDevicesUsed

            // On first sync, trust server value completely (local cache may be stale)
            if !initialSyncCompleted {
                usageTracker.forceSetUsedMinutes(serverDeviceUsed, forDate: syncDate)
                initialSyncCompleted = true
                NSLog("[NesTimerAgent] Initial sync — server says \(String(format: "%.1f", serverDeviceUsed))m on this device, \(String(format: "%.1f", policy.usedMinutesToday))m across the child's devices")
                // Fetch TOTP secret if not in Keychain yet
                if sharedSecret == nil {
                    if let secret = try? await apiClient.fetchTOTPSecret() {
                        sharedSecret = secret
                        NSLog("[NesTimerAgent] TOTP secret stored in Keychain")
                    }
                }
            } else {
                // Normal sync — reconcile local and server, on this device's own counter
                usageTracker.setUsedMinutes(serverDeviceUsed, forDate: syncDate)
            }

            // Report OUR OWN usage back (use fresh value after sync)
            let (reportDate, localDeviceUsed) = usageTracker.snapshot()
            guard reportDate == syncDate else {
                // Midnight passed while the request was in flight: the policy and totals
                // we hold are yesterday's. Drop them; the next sync starts the new day.
                NSLog("[NesTimerAgent] Date changed during sync (\(syncDate) → \(reportDate)) — skipping this round")
                return
            }
            try await apiClient.reportUsage(
                date: reportDate,
                totalMinutes: localDeviceUsed
            )

            // Enforce policy (lock/unlock, warnings) against the child's shared total.
            // `otherDevicesUsed` is already floored at 0 by ServerPolicy, so childUsed can
            // never come out below this device's own usage even if the server snapshot and
            // the local counter disagree; against a pre-shared-budget server it is 0 and
            // `usedMinutesToday` (this device's own total there) is not double-counted.
            let childUsed = childUsedMinutes()
            await MainActor.run {
                policyEnforcer.evaluate(
                    policy: policy,
                    usedMinutesToday: childUsed,
                    deviceUsedMinutes: localDeviceUsed
                )
                statusBar?.updatePolicy(policy: policy)
                statusBar?.otherDevicesUsedMinutes = otherDevicesUsedMinutes
                statusBar?.activeActivityName = policyEnforcer.activeActivity?.name
                statusBar?.activeActivityEndsAt = policyEnforcer.activeActivityEndsAt
            }

            lastPolicy = policy
            lastSyncTime = Date()

            let remaining = RemainingTime.minutes(
                limitMinutes: policy.screenTimeLimitMinutes,
                childUsedMinutes: childUsed,
                deviceCapMinutes: policy.deviceCapMinutes,
                deviceUsedMinutes: localDeviceUsed
            )
            let nextIn = Int(adaptiveSyncInterval())
            NSLog("[NesTimerAgent] Sync OK — used: \(String(format: "%.1f", childUsed))m across devices (\(String(format: "%.1f", localDeviceUsed))m here), limit: \(policy.screenTimeLimitMinutes)m, remaining: \(String(format: "%.0f", remaining))m, next sync: \(nextIn)s")
        } catch {
            NSLog("[NesTimerAgent] Sync failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Adaptive sync

    private func adaptiveSyncInterval() -> TimeInterval {
        if agentConfig.devMode { return 10 }
        if policyEnforcer.isLocked { return 5 }
        if policyEnforcer.activeActivity != nil { return 60 }
        if policyEnforcer.isTemporaryUnlockActive { return 60 }
        if policyEnforcer.isBonusActive { return 30 }

        // Calculate remaining minutes from last policy
        if let policy = lastPolicy, policy.screenTimeEnabled {
            let remaining = RemainingTime.minutes(
                limitMinutes: policy.screenTimeLimitMinutes,
                childUsedMinutes: childUsedMinutes(),
                deviceCapMinutes: policy.deviceCapMinutes,
                deviceUsedMinutes: usageTracker.getUsedMinutesToday()
            )
            if remaining < 5 { return 10 }
            if remaining < 30 { return 20 }
        }

        return 60  // Everything is fine — sync once per minute
    }

    // MARK: - Duplicate instance handling

    private func killOtherInstances() {
        let myPID = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/pgrep")
        task.arguments = ["-f", "NesTimerAgent"]
        let pipe = Pipe()
        task.standardOutput = pipe
        try? task.run()
        task.waitUntilExit()
        let output = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        for line in output.split(separator: "\n") {
            if let pid = Int32(line.trimmingCharacters(in: .whitespaces)), pid != myPID {
                NSLog("[NesTimerAgent] Killing other instance PID \(pid)")
                kill(pid, SIGTERM)
            }
        }
        usleep(500_000) // 0.5s for graceful exit
    }

    // MARK: - Autostart

    private func registerAsLoginItem() {
        let service = SMAppService.mainApp
        switch service.status {
        case .enabled:
            NSLog("[NesTimerAgent] Login item: already enabled")
        case .notRegistered, .notFound:
            do {
                try service.register()
                NSLog("[NesTimerAgent] Login item: registered ✓")
            } catch {
                NSLog("[NesTimerAgent] Login item: failed to register — \(error.localizedDescription)")
            }
        case .requiresApproval:
            NSLog("[NesTimerAgent] Login item: requires user approval in System Settings")
        @unknown default:
            break
        }
    }

    // MARK: - TOTP code handling

    private func handleCodeSubmission(_ code: String) {
        guard let secret = sharedSecret else {
            NSLog("[NesTimerAgent] TOTP: No shared secret available")
            return
        }
        if TOTPGenerator.verifyCode(secretHex: secret, code: code) {
            NSLog("[NesTimerAgent] TOTP: Code accepted — granting 5 minutes")
            policyEnforcer.grantTemporaryAccess(minutes: 5)
        } else {
            NSLog("[NesTimerAgent] TOTP: Code rejected")
        }
    }

    // MARK: - Setup alert

    private func showSetupRequiredAlert() {
        let alert = NSAlert()
        alert.messageText = "NesTimer Setup"
        alert.informativeText = "Paste the setup string from the parent dashboard.\nFormat: http://server:8000|token"
        alert.alertStyle = .informational
        alert.addButton(withTitle: "Connect")
        alert.addButton(withTitle: "Quit")

        let input = NSTextField(frame: NSRect(x: 0, y: 0, width: 400, height: 24))
        input.placeholderString = "http://server:8000|your-agent-token"
        alert.accessoryView = input
        alert.window.initialFirstResponder = input

        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else {
            NSApp.terminate(nil)
            return
        }

        let setupString = input.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = setupString.components(separatedBy: "|")
        guard parts.count == 2, !parts[0].isEmpty, !parts[1].isEmpty else {
            let err = NSAlert()
            err.messageText = "Invalid setup string"
            err.informativeText = "Expected format: http://server:8000|token\nGot: \(setupString)"
            err.alertStyle = .critical
            err.runModal()
            NSApp.terminate(nil)
            return
        }

        let serverURL = parts[0]
        let apiToken = parts[1]

        // Save to UserDefaults so it persists across restarts
        let defaults = UserDefaults.standard
        defaults.set(serverURL, forKey: "ServerURL")
        defaults.set(apiToken, forKey: "APIToken")
        NSLog("[NesTimerAgent] Setup saved: server=\(serverURL)")

        // Restart app to pick up new config
        let url = URL(fileURLWithPath: Bundle.main.bundlePath)
        NSWorkspace.shared.openApplication(at: url, configuration: .init())
        NSApp.terminate(nil)
    }
}
