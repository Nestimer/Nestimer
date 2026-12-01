import Foundation

/// What every wake does — in the app, the monitor extension, or after a code entry.
///
/// Anti-goal: a silent unlock. Every path that can't establish the policy keeps the shield:
/// no snapshot at all → shield; server unreachable → last snapshot + local count; the
/// phone's clock disagrees with trusted time → shield.
///
/// Wakes run in three steps so that concurrent wakes (actor reentrancy, or the app and
/// the monitor extension at once) never erase each other's state: (A) record local facts
/// in one atomic store update, (B) network with no state held, (C) reload, merge the
/// network results, decide and save in one atomic update.
public actor SyncEngine {
    public static let unlockMinutes = 5
    public static let codeAttemptLimit = 5
    public static let codeAttemptWindow: TimeInterval = 300
    /// Clock disagreement tolerated before the phone is shielded.
    public static let clockTolerance: TimeInterval = 10 * 60
    /// A snapshot older than this is "offline": only half the remaining budget may be spent.
    public static let staleAfter: TimeInterval = 30 * 60
    /// Wakes closer together than this skip the network (iOS delivers events in bursts).
    public static let networkDebounce: TimeInterval = 5
    /// iOS fires window callbacks a few seconds early (seen: 8 s). A wake this close
    /// before a schedule edge decides as if the edge had passed; otherwise a shielded phone
    /// (no usage events) would stay on the stale decision.
    public static let edgeLookahead: TimeInterval = 60
    /// iOS can fire every event at once right after a restart; if it did so after each one,
    /// re-arming would loop. At most this many restarts per `armStormWindow`; a re-arm past
    /// that waits for the next wake (the heartbeat at the latest).
    public static let armStormLimit = 5
    public static let armStormWindow: TimeInterval = 60
    /// How long an arming may take to reach iOS (the extension arms after its callback
    /// returns) before a different live epoch means it was lost.
    public static let armGrace: TimeInterval = 30
    /// Diagnostic lines kept for the next report; past this the oldest are dropped.
    public static let diagLimit = 60
    /// The server keeps at most 8000 characters; send only the newest lines that fit.
    public static let diagMaxChars = 7500

    private let api: AgentAPI
    private let store: StateStore
    private let shield: Shield
    private let scheduler: MonitorScheduler
    private let notifier: Notifier
    private let secrets: SecretStore
    private let calendar: Calendar
    private let now: @Sendable () -> Date
    private let uptime: @Sendable () -> TimeInterval
    /// Diagnostics: (step, seconds) for slow steps.
    private let trace: @Sendable (String, TimeInterval) -> Void

    public init(api: AgentAPI, store: StateStore, shield: Shield, scheduler: MonitorScheduler,
                notifier: Notifier, secrets: SecretStore, calendar: Calendar = .current,
                now: @escaping @Sendable () -> Date = Date.init,
                uptime: @escaping @Sendable () -> TimeInterval = { ProcessInfo.processInfo.systemUptime },
                trace: @escaping @Sendable (String, TimeInterval) -> Void = { _, _ in }) {
        self.trace = trace
        self.api = api; self.store = store; self.shield = shield; self.scheduler = scheduler
        self.notifier = notifier; self.secrets = secrets; self.calendar = calendar
        self.now = now; self.uptime = uptime
    }

    // MARK: Wake entry points

    /// A usage event fired. `observedMinutes` is the event's threshold (today's usage per iOS).
    public func onThreshold(eventName: String, observedMinutes: Int) async -> Decision {
        await wake(observed: Double(observedMinutes), firedEvent: eventName)
    }

    /// A downtime/activity/bonus window started or ended, or the daily interval rolled over.
    public func onIntervalBoundary() async -> Decision { await wake(observed: nil) }

    /// The app came to the foreground.
    public func onForeground() async -> Decision { await wake(observed: nil) }

    /// The parent changed which apps and categories count (the selection is stored by the
    /// app). What iOS has armed still counts the old selection: re-arm now, under a new
    /// epoch, from today's count so far.
    public func countedSelectionChanged(summary: String) async -> Decision {
        let device = now()
        store.update { s in
            s.armedEvents = nil
            s.recentArms = nil   // a parent's change is not a restart storm
            note(&s, device, "counted changed: \(summary)")
        }
        return await wake(observed: nil)
    }

    /// The parent's 6-digit code. True if it unlocked the phone.
    public func submitCode(_ code: String) async -> Bool {
        guard await verifyParentCode(code) else { return false }
        let device = now()
        store.update { s in
            s.unlockUntil = device.addingTimeInterval(TimeInterval(Self.unlockMinutes * 60))
            s.unlockEndsAtObserved = Int(s.observedMinutes.rounded(.up)) + Self.unlockMinutes
        }
        let decision = await wake(observed: nil)
        return !decision.isShielded
    }

    /// Checks a parent code — rate limited, one-time — without unlocking anything. Used
    /// for unlocks and for parent confirmations such as switching to the local time zone.
    public func verifyParentCode(_ code: String) async -> Bool {
        let device = now()
        // Record the attempt first, atomically, so no concurrent save can drop it.
        let allowed: Bool = store.update { s in
            s.codeAttempts = s.codeAttempts.filter { device.timeIntervalSince($0) < Self.codeAttemptWindow && $0 <= device }
            guard s.codeAttempts.count < Self.codeAttemptLimit else { return false }
            s.codeAttempts.append(device)
            return true
        }
        guard allowed else { return false }

        var step: Int64?
        do {
            guard try await api.verifyTOTP(code: code) else { return false }  // server enforces one-time use online
            step = trustedTime(store.load()).flatMap {
                TOTP.matchingStep(secretHex: secrets.totpSecret() ?? "", code: code, now: $0)
            }
        } catch {
            // Offline: check against the Keychain secret, at *trusted* time only, and only
            // codes newer than the last one used.
            let s = store.load()
            guard let t = trustedTime(s), !clockTampered(s, device: device),
                  let secret = secrets.totpSecret(),
                  let matched = TOTP.matchingStep(secretHex: secret, code: code, now: t),
                  matched > s.lastCodeStep else { return false }
            step = matched
        }
        store.update { s in
            if let step { s.lastCodeStep = max(s.lastCodeStep, step) }
            s.codeAttempts = []
        }
        return true
    }

    // MARK: The wake

    private func wake(observed: Double?, firedEvent: String? = nil) async -> Decision {
        let device = now()
        let fired = firedEvent.map(PlannedEvent.parse(armName:))

        // (A) Local facts: rollover, usage growth, unlock expiry.
        let (pending, reportDate, flushYesterday, useNetwork, diag) = store.update { s -> (Double?, String, (String, Double)?, Bool, [String]) in
            var flush: (String, Double)?
            let tampered = clockTampered(s, device: device)
            let today = localDate(device)

            // Day rollover only on a trustworthy clock; otherwise keep counting on the old day.
            // Never back to an earlier date (flying west, or switching time zones): that
            // would start a second budget for a day already spent.
            if (s.date.isEmpty || (today > s.date && !tampered && trustedOrUnanchored(s))) {
                if !s.date.isEmpty, s.countedMinutes > s.reportedMinutes { flush = (s.date, s.countedMinutes) }
                var fresh = AgentState()
                fresh.date = today
                for kp in Self.carriedAcrossDays { kp(&fresh, s) }
                s = fresh
            }

            accumulateWallTime(&s, device: device, tampered: tampered)
            if var o = observed {
                let raw = o, was = s.observedMinutes
                // A late event from yesterday can't be more than the minutes since midnight,
                // and usage can't grow faster than the clock (iOS fires thresholds early
                // right after monitoring restarts).
                o = min(o, minutesSinceMidnight(device))
                if let last = s.lastObservedAt, !tampered {
                    o = min(o, s.observedMinutes + max(0, device.timeIntervalSince(last)) / 60)
                }
                let clockCapped = o
                let evCap = fired.map { eventCap(s, fired: $0.name) } ?? .infinity
                o = min(o, evCap)
                if o > s.observedMinutes {
                    addObservation(&s, o)
                    s.lastObservedAt = device
                } else if s.lastObservedAt == nil {
                    s.lastObservedAt = device
                }
                let ahead = (s.armedEvents ?? []).filter { Double($0.deviceMinutes) > was }.prefix(4)
                    .map(\.name).joined(separator: ",")
                note(&s, device, "ev \(firedEvent ?? "?") raw=\(Self.num(raw)) clock=\(Self.num(clockCapped))"
                     + (evCap.isFinite ? " evcap=\(Self.num(evCap))" : "")
                     + " obs \(Self.num(was))>\(Self.num(s.observedMinutes)) cur=e\(s.armEpoch.map(String.init) ?? "-")"
                     + " armed=[\(ahead)]")
            }
            // iOS delivers each event once: whatever fired is no longer armed, even if the
            // clock cap kept our count below its point — so it gets re-armed from now.
            // Lower points go too: either they fired and the delivery was lost, or the event
            // was premature. Either way they've capped this one event; left armed, a lost
            // one would cap every later event, the lock included.
            // An event from an earlier arming (its epoch is in the name) says nothing about
            // what is armed now: iOS can deliver it after the restart that replaced it.
            if let fired, let point = observed, fired.epoch == nil || fired.epoch == s.armEpoch {
                s.armedEvents?.removeAll { $0.name == fired.name || Double($0.deviceMinutes) <= point }
            }
            if let end = s.unlockEndsAtObserved, s.observedMinutes >= Double(end) { Self.clearUnlock(&s) }
            if let until = s.unlockUntil, device >= until || tampered { Self.clearUnlock(&s) }

            let pending = s.countedMinutes > s.reportedMinutes ? s.countedMinutes : nil
            let recent = s.lastNetworkAt.map { abs(device.timeIntervalSince($0)) < Self.networkDebounce } ?? false
            let useNetwork = !recent || flush != nil || s.snapshot == nil
            if useNetwork { s.lastNetworkAt = device }
            let diag = useNetwork ? Self.newestFitting(s.diagLines ?? []) : []
            // Nothing new to count, but lines to send: report the same total with them.
            let total = pending ?? (diag.isEmpty ? nil : s.countedMinutes)
            return (total, s.date, flush, useNetwork, diag)
        }

        // (B) Network, holding no state.
        if let (date, total) = flushYesterday { try? await api.reportUsage(date: date, totalMinutes: total) }
        var reported: Double?
        var diagSent = false
        if useNetwork, let total = pending,
           (try? await api.reportUsage(date: reportDate, totalMinutes: total,
                                       diag: diag.isEmpty ? nil : diag.joined(separator: "\n"))) != nil {
            reported = total
            diagSent = !diag.isEmpty
        }
        let fetched = useNetwork ? try? await api.fetchConfig(localDate: reportDate) : nil
        let fetchedAtUptime = uptime()
        let liveEpoch = scheduler.liveEpoch()

        // (C) Merge and decide atomically; then act on iOS *outside* the lock — arming
        // monitoring makes iOS wake the monitor extension, which needs the same lock.
        let plan = store.update { s -> EnforcementPlan in
            if let reported, s.date == reportDate { s.reportedMinutes = max(s.reportedMinutes, reported) }
            if diagSent {
                let sent = Set(diag)
                s.diagLines?.removeAll { sent.contains($0) }
            }
            if let fetched {
                if let serverTime = fetched.serverTime {
                    s.anchorTime = serverTime
                    s.anchorUptime = fetchedAtUptime
                } else if s.anchorTime == nil || s.anchorUptime == nil || uptime() < (s.anchorUptime ?? 0) {
                    // No server clock available: anchor on the device clock, once per boot.
                    s.anchorTime = device
                    s.anchorUptime = fetchedAtUptime
                }
                if s.date == reportDate {
                    s.snapshot = fetched.policy
                    s.snapshotDate = reportDate
                    s.snapshotAt = trustedTime(s) ?? device
                    if fetched.policy.reportsDeviceUsage {
                        s.serverFloorMinutes = max(s.serverFloorMinutes, fetched.policy.deviceUsedMinutes)
                    }
                }
            } else if s.anchorTime == nil, useNetwork {
                s.anchorTime = device
                s.anchorUptime = uptime()
            }
            if let t = trustedTime(s) { s.latestTrusted = max(s.latestTrusted ?? t, t) }

            let at = policyTime(s, device: device)
            let decision = decide(&s, device: device, policyTime: at)
            return record(&s, decision, policyTime: at, device: device, liveEpoch: liveEpoch)
        }
        return carryOut(plan)
    }

    // MARK: Decide / enforce

    /// Schedule windows (downtime, activities, bonus end) for the policy, from `t` on.
    private nonisolated func policyWindows(_ policy: ServerPolicy?, at t: Date) -> [PlannedWindow] {
        guard let policy else { return [] }
        var windows = SchedulePlanner.plan(policy: policy, now: t, calendar: calendar)
        if let bonusEnd = policy.bonusUntilDate, bonusEnd > t {
            // Windows are armed to the minute: end on the minute after, never before.
            let end = Date(timeIntervalSince1970: (bonusEnd.timeIntervalSince1970 / 60).rounded(.up) * 60)
            windows.append(PlannedWindow(name: "bonusend-\(Int(bonusEnd.timeIntervalSince1970))",
                                         start: end.addingTimeInterval(-SchedulePlanner.minimumLength),
                                         end: end, kind: .bonusEnd))
        }
        return windows
    }

    /// Times at which the policy's decision can change: downtime and activity boundaries
    /// and the bonus end. Not the synthetic bonus-window start.
    private nonisolated func policyEdges(_ policy: ServerPolicy?, at t: Date) -> [Date] {
        guard let policy else { return [] }
        var edges = SchedulePlanner.plan(policy: policy, now: t, calendar: calendar).flatMap { [$0.start, $0.end] }
        if let bonusEnd = policy.bonusUntilDate { edges.append(bonusEnd) }
        return edges
    }

    /// The time the policy is evaluated at: the next schedule edge if it is within
    /// `edgeLookahead`, else the device time. Usage accounting always uses the device time.
    private nonisolated func policyTime(_ s: AgentState, device: Date) -> Date {
        policyEdges(effectivePolicy(s), at: device)
            .filter { $0 > device && $0.timeIntervalSince(device) <= Self.edgeLookahead }
            .min() ?? device
    }

    private func decide(_ s: inout AgentState, device: Date, policyTime: Date) -> Decision {
        if clockTampered(s, device: device) { return .shield(.clockChanged) }
        guard var policy = effectivePolicy(s) else { return .shield(.timeExpired) }  // never seen a policy
        if isStale(s, device: device) { policy = Self.halveRemaining(policy, deviceUsed: s.countedMinutes) }
        return PolicyEvaluator.evaluate(policy: policy, deviceUsedMinutes: s.countedMinutes,
                                        unlockUntil: s.unlockUntil, now: policyTime, calendar: calendar)
    }

    /// Everything to do on iOS after a decision, computed under the lock.
    struct EnforcementPlan {
        var decision: Decision
        /// Nil: what's armed on iOS is still right — don't restart monitoring (a restart
        /// resets iOS's count and makes it echo interval callbacks).
        var events: [PlannedEvent]?
        var windows: [PlannedWindow]
        var warnings: [Int]
        var expired: Bool
    }

    /// Updates state for the decision (warned, shielded, paused) and plans the side effects.
    private func record(_ s: inout AgentState, _ decision: Decision, policyTime: Date, device: Date,
                        liveEpoch: Int?) -> EnforcementPlan {
        var decision = decision
        var events: [PlannedEvent]?
        switch armingNeeded(plannedEvents(decision, s), &s, device: device, liveEpoch: liveEpoch) {
        case .keep: break
        case .arm(let e):
            events = e
            note(&s, device, "arm e\(s.armEpoch ?? 0) base=\(Self.num(s.observedMinutes)) live=e\(liveEpoch.map(String.init) ?? "-") "
                 + e.map { "\($0.name)@\($0.armThreshold)" }.joined(separator: ","))
        case .deferred:
            // The events that matter can't be armed right now: not open and unwatched.
            note(&s, device, "arm deferred (\(s.recentArms?.count ?? 0) restarts/min)")
            if !decision.isShielded { decision = .shield(.agentError) }
        }
        // Edges at or before policyTime are already decided; don't re-arm a window iOS
        // has just ended.
        // Heartbeat first: if iOS refuses a window (activity limit), it's the one to keep.
        let windows = [SchedulePlanner.heartbeat(now: device)] + policyWindows(effectivePolicy(s), at: policyTime)
        var plan = EnforcementPlan(decision: decision, events: events,
                                   windows: windows, warnings: [], expired: false)
        let described = Self.describe(decision)
        if s.lastDecision != described {
            note(&s, device, "\(described) counted=\(Self.num(s.countedMinutes))")
            s.lastDecision = described
        }
        switch decision {
        case .shield(let reason):
            plan.expired = !s.shielded && (reason == .timeExpired || reason == .deviceCapReached)
            s.shielded = true
            s.paused = false
        case .open(let remaining, let why):
            s.shielded = false
            // Whole minutes left, as the planner arms warnings (rounded down): 1.06 left is
            // the 1-minute warning.
            if why == .withinLimit, let r = remaining?.rounded(.down) {
                for n in ThresholdPlanner.warningMinutes where r <= Double(n) && !s.warned.contains(n) {
                    s.warned.insert(n)
                    plan.warnings.append(n)
                }
            }
            if let r = remaining?.rounded(.down), r > 15 { s.warned = [] }
            switch why {
            case .activity, .temporaryUnlock, .bonus: s.paused = true   // as on the Mac
            default: s.paused = false
            }
        }
        return plan
    }

    /// iOS side effects, with no lock held. If no lock event can be armed, the phone must
    /// not stay open.
    private func timed<T>(_ step: String, _ work: () throws -> T) rethrows -> T {
        let t0 = Date()
        defer { trace(step, Date().timeIntervalSince(t0)) }
        return try work()
    }

    private func carryOut(_ plan: EnforcementPlan) -> Decision {
        var decision = plan.decision
        if let events = plan.events {
            do {
                try timed("armEvents") { try scheduler.armEvents(events) }
            } catch {
                let device = now()
                store.update { s in
                    s.armedEvents = nil  // retry next wake
                    note(&s, device, "arm failed: \(error)")
                }
                if !decision.isShielded {
                    decision = .shield(.agentError)
                    store.update { s in s.shielded = true; s.paused = false }
                }
            }
        }
        timed("armWindows") { try? scheduler.armWindows(plan.windows) }
        timed("shield") {
            switch decision {
            case .shield(let reason): shield.apply(reason)
            case .open: shield.remove()
            }
        }
        for n in plan.warnings { notifier.warn(minutesLeft: n) }
        if plan.expired { notifier.expired() }
        return decision
    }

    // MARK: Diagnostics

    /// Appends a line for the server's usage journal: "13:03:40 ev e17.warn1-14 …" (UTC).
    private nonisolated func note(_ s: inout AgentState, _ device: Date, _ line: String) {
        let t = Int(device.timeIntervalSince1970) % 86400
        let stamp = String(format: "%02d:%02d:%02d", t / 3600, t / 60 % 60, t % 60)
        var lines = s.diagLines ?? []
        lines.append("\(stamp) \(line)")
        if lines.count > Self.diagLimit { lines.removeFirst(lines.count - Self.diagLimit) }
        s.diagLines = lines
    }

    /// The newest lines whose joined length fits `diagMaxChars`. Older ones stay pending
    /// and go out with later reports (or are dropped at `diagLimit`).
    static func newestFitting(_ lines: [String]) -> [String] {
        var out: [String] = [], size = 0
        for line in lines.reversed() {
            let add = String(line.prefix(Self.diagMaxChars))
            if size + add.count + 1 > Self.diagMaxChars { break }
            out.append(add); size += add.count + 1
        }
        return out.reversed()
    }

    static func num(_ v: Double) -> String {
        guard v.isFinite else { return "inf" }
        return v == v.rounded() ? String(Int(v)) : String(format: "%.2f", v)
    }

    /// A decision without its changing numbers: logged when it changes.
    static func describe(_ d: Decision) -> String {
        switch d {
        case .shield(let r):
            switch r {
            case .downtime(let until): return "shield downtime until \(until)"
            case .timeExpired: return "shield time"
            case .deviceCapReached: return "shield cap"
            case .clockChanged: return "shield clock"
            case .agentError: return "shield agentError"
            }
        case .open(let remaining, let why):
            let w: String
            switch why {
            case .activity: w = "activity"
            case .temporaryUnlock: w = "unlock"
            case .bonus: w = "bonus"
            case .withinLimit: w = "limit"
            case .noLimit: w = "nolimit"
            }
            // Whole minutes left, so it's logged as it counts down, not on every wake.
            return remaining.map { "open \(w) left=\(Int($0.rounded(.down)))" } ?? "open \(w)"
        }
    }

    // MARK: Time

    /// Trusted "now": the anchor plus monotonic uptime since. Nil after a reboot until the
    /// next server contact (uptime restarts at boot).
    private nonisolated func trustedTime(_ s: AgentState) -> Date? {
        guard let t = s.anchorTime, let u = s.anchorUptime else { return nil }
        let up = uptime()
        guard up >= u else { return nil }
        return t.addingTimeInterval(up - u)
    }

    private nonisolated func trustedOrUnanchored(_ s: AgentState) -> Bool {
        s.anchorTime == nil || trustedTime(s) != nil
    }

    /// The device clock is off from trusted time, or (after a reboot) earlier than any
    /// trusted time ever seen.
    private nonisolated func clockTampered(_ s: AgentState, device: Date) -> Bool {
        if let t = trustedTime(s) { return abs(device.timeIntervalSince(t)) > Self.clockTolerance }
        if let latest = s.latestTrusted { return device < latest.addingTimeInterval(-Self.clockTolerance) }
        return false
    }

    private func isStale(_ s: AgentState, device: Date) -> Bool {
        guard let at = s.snapshotAt else { return true }
        return (trustedTime(s) ?? device).timeIntervalSince(at) > Self.staleAfter
    }

    /// Offline, the Macs may be spending the same budget: allow only half of what was left.
    static func halveRemaining(_ p: ServerPolicy, deviceUsed: Double) -> ServerPolicy {
        guard p.screenTimeEnabled else { return p }
        let leftAtSnapshot = Double(p.screenTimeLimitMinutes) - (p.otherDevicesUsed + p.deviceUsedMinutes)
        guard leftAtSnapshot > 0 else { return p }
        let reduced = Int((p.otherDevicesUsed + p.deviceUsedMinutes + leftAtSnapshot / 2).rounded(.down))
        return ServerPolicy(downtimeEnabled: p.downtimeEnabled, downtimeStart: p.downtimeStart,
                            downtimeEnd: p.downtimeEnd, screenTimeEnabled: true, screenTimeLimitMinutes: reduced,
                            usedMinutesToday: p.usedMinutesToday, activities: p.activities, bonusUntil: p.bonusUntil,
                            deviceUsedMinutes: p.reportsDeviceUsage ? p.deviceUsedMinutes : nil,
                            deviceCapMinutes: p.deviceCapMinutes)
    }

    // MARK: Usage accounting

    /// Wall time since the last wake, split into paused and counted, so a usage delta that
    /// spans a pause boundary is attributed proportionally instead of all-or-nothing.
    private nonisolated func accumulateWallTime(_ s: inout AgentState, device: Date, tampered: Bool) {
        defer { s.lastWakeAt = device }
        guard !tampered, let last = s.lastWakeAt, device > last else { return }
        let dt = device.timeIntervalSince(last)
        s.secondsSinceObservation += dt
        if s.paused { s.pausedSecondsSinceObservation += dt }
    }

    private nonisolated func addObservation(_ s: inout AgentState, _ o: Double) {
        let delta = o - s.observedMinutes
        let total = s.secondsSinceObservation
        let pausedShare = total > 0 ? min(1, s.pausedSecondsSinceObservation / total) : (s.paused ? 1 : 0)
        s.pausedMinutes += delta * pausedShare
        s.observedMinutes = o
        s.secondsSinceObservation = 0
        s.pausedSecondsSinceObservation = 0
    }

    /// iOS also fires events early long after the last observation (seen 2026-11-12: at
    /// 43.97, "warn15-69" fired while chunk-45…65 never did — 25 phantom minutes). iOS fires
    /// usage thresholds in order, so an event can't be ahead of a lower one still armed.
    /// Chunks are 5 minutes apart, so a premature event adds at most that much.
    private nonisolated func eventCap(_ s: AgentState, fired: String) -> Double {
        guard let armed = s.armedEvents, s.armedDate == s.date else { return .infinity }
        let lower = armed.filter { $0.name != fired && Double($0.deviceMinutes) > s.observedMinutes }
            .map(\.deviceMinutes).min()
        return lower.map(Double.init) ?? .infinity
    }

    private nonisolated func minutesSinceMidnight(_ d: Date) -> Double {
        d.timeIntervalSince(calendar.startOfDay(for: d)) / 60
    }

    // MARK: Helpers

    /// Fields that survive a day rollover.
    private static let carriedAcrossDays: [(inout AgentState, AgentState) -> Void] = [
        { $0.snapshot = $1.snapshot }, { $0.snapshotDate = $1.snapshotDate }, { $0.snapshotAt = $1.snapshotAt },
        { $0.unlockUntil = $1.unlockUntil }, { $0.codeAttempts = $1.codeAttempts }, { $0.shielded = $1.shielded },
        { $0.lastCodeStep = $1.lastCodeStep }, { $0.anchorTime = $1.anchorTime }, { $0.anchorUptime = $1.anchorUptime },
        { $0.latestTrusted = $1.latestTrusted }, { $0.lastWakeAt = $1.lastWakeAt }, { $0.paused = $1.paused },
        { $0.armEpoch = $1.armEpoch }, { $0.recentArms = $1.recentArms },
        { $0.diagLines = $1.diagLines }, { $0.lastDecision = $1.lastDecision },
    ]

    private static func clearUnlock(_ s: inout AgentState) {
        s.unlockUntil = nil
        s.unlockEndsAtObserved = nil
    }

    /// The snapshot, with its usage numbers zeroed if they belong to another day.
    private nonisolated func effectivePolicy(_ s: AgentState) -> ServerPolicy? {
        guard let p = s.snapshot else { return nil }
        guard s.snapshotDate != s.date else { return p }
        return ServerPolicy(downtimeEnabled: p.downtimeEnabled, downtimeStart: p.downtimeStart,
                            downtimeEnd: p.downtimeEnd, screenTimeEnabled: p.screenTimeEnabled,
                            screenTimeLimitMinutes: p.screenTimeLimitMinutes, usedMinutesToday: 0,
                            activities: p.activities, bonusUntil: p.bonusUntil,
                            deviceUsedMinutes: p.reportsDeviceUsage ? 0 : nil, deviceCapMinutes: p.deviceCapMinutes)
    }

    /// Re-arm only when the key points (lock, warnings, unlock end) move, when fewer than
    /// two chunks are left ahead, or on a new day. Thresholds become relative to now.
    ///
    /// Every arming gets a new epoch, so its event names are new to iOS and to the scheduler:
    /// events iOS has already delivered are spent, and arming the same names and thresholds
    /// again was skipped as "already armed" (2026-11-22: no count and no lock all day).
    private nonisolated func armingNeeded(_ planned: [PlannedEvent], _ s: inout AgentState, device: Date,
                                          liveEpoch: Int?) -> Arming {
        func keys(_ e: [PlannedEvent]) -> [String] { e.filter { $0.kind != .chunk }.map(\.name).sorted() }
        let recent = (s.recentArms ?? []).filter { $0 <= device && device.timeIntervalSince($0) < Self.armStormWindow }
        var keysArmed = false
        // What a build without epochs armed can't be trusted (it may all be spent): re-arm.
        if let armed = s.armedEvents, s.armedDate == s.date, s.armEpoch != nil {
            // The arming we recorded never reached iOS (the extension was suspended first).
            let settled = recent.last.map { device.timeIntervalSince($0) > Self.armGrace } ?? true
            let lost = settled && liveEpoch != nil && armed.first?.epoch != nil && armed.first?.epoch != liveEpoch
            let chunksAhead = armed.filter { $0.kind == .chunk && Double($0.deviceMinutes) > s.observedMinutes }.count
            // Only when a restart would add chunks; otherwise every wake would restart.
            let plannedChunks = planned.filter { $0.kind == .chunk }.count
            let keysAhead = keys(armed.filter { Double($0.deviceMinutes) > s.observedMinutes })
            keysArmed = keys(planned) == keysAhead && !lost
            if keysArmed && (chunksAhead >= 2 || plannedChunks <= chunksAhead) { return .keep }
        }
        // A restart can make iOS fire everything at once, which asks for another restart.
        // Past the limit, leave the state as it is: the next wake sees the same mismatch.
        if recent.count >= Self.armStormLimit, s.armedEvents != nil { return keysArmed ? .keep : .deferred }
        // From the clock, so a lost state file can't bring back names iOS has already seen.
        let epoch = max((s.armEpoch ?? 0) + 1, Int(device.timeIntervalSince1970))
        let base = Int(s.observedMinutes.rounded(.down))
        let events = planned.map {
            PlannedEvent(name: $0.name, deviceMinutes: $0.deviceMinutes, kind: $0.kind,
                         armThreshold: max(1, $0.deviceMinutes - base), epoch: epoch)
        }
        s.armEpoch = epoch
        s.recentArms = recent + [device]
        s.armedEvents = events
        s.armedDate = s.date
        return .arm(events)
    }

    enum Arming {
        /// What's armed is right, or only chunks are missing and a restart must wait.
        case keep
        case arm([PlannedEvent])
        /// The lock or a warning should be (re-)armed but restarts are over the limit.
        case deferred
    }

    private nonisolated func plannedEvents(_ d: Decision, _ s: AgentState) -> [PlannedEvent] {
        switch d {
        case .shield:
            return []
        case .open(let remaining, let why):
            switch why {
            case .withinLimit:
                return ThresholdPlanner.plan(deviceUsedMinutes: s.observedMinutes, remainingMinutes: remaining,
                                             unlockEndsAfterMinutes: nil)
            case .temporaryUnlock:
                let after = (s.unlockEndsAtObserved ?? 0) - Int(s.observedMinutes.rounded(.up))
                return ThresholdPlanner.plan(deviceUsedMinutes: s.observedMinutes, remainingMinutes: nil,
                                             unlockEndsAfterMinutes: max(1, after))
            case .noLimit, .activity, .bonus:
                return ThresholdPlanner.plan(deviceUsedMinutes: s.observedMinutes, remainingMinutes: nil,
                                             unlockEndsAfterMinutes: nil)
            }
        }
    }

    private nonisolated func localDate(_ d: Date) -> String {
        let c = calendar.dateComponents([.year, .month, .day], from: d)
        return String(format: "%04d-%02d-%02d", c.year!, c.month!, c.day!)
    }
}
