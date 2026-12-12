import Foundation

/// "Pseudo-sleep" while locked: freezes every user app (SIGSTOP), switches on hardening
/// (kiosk + keyboard guard) and undoes it all on unlock, kill switch or power-off.
///
/// Foundation-only with every side effect injected, so the state machine runs in the logic
/// harness. The PIDs it froze are persisted before each SIGSTOP batch, so an agent killed
/// mid-lock never leaves the child's apps frozen: `recoverFromCrash` resumes them on start.
final class DeepLock {
    private let snapshot: () -> [ProcSnapshot]
    private let signal: (Int32, Int32) -> Void
    private let harden: (Bool) -> Void
    private let ownPID: Int32
    private let uid: UInt32
    private let storePath: String
    private let dryRun: Bool

    /// True between `engage()` and `disengage()`: the lock screen is up.
    private(set) var isEngaged = false
    /// Parent kill switch (`deep_lock_enabled`). Starts on.
    private(set) var enabled = true
    /// pid → start time of every process we stopped and have not resumed.
    private(set) var frozen: [Int32: UInt64] = [:]
    private var hardened = false
    /// Set by `powerOff()`: apps must be able to quit, so nothing is frozen until the next lock.
    private var poweringOff = false

    init(snapshot: @escaping () -> [ProcSnapshot],
         signal: @escaping (Int32, Int32) -> Void,
         harden: @escaping (Bool) -> Void,
         ownPID: Int32, uid: UInt32,
         storePath: String,
         dryRun: Bool) {
        self.snapshot = snapshot
        self.signal = signal
        self.harden = harden
        self.ownPID = ownPID
        self.uid = uid
        self.storePath = storePath
        self.dryRun = dryRun
    }

    // MARK: - Public API

    func engage() {
        isEngaged = true
        poweringOff = false
        if enabled { activate() }
    }

    func refresh() {
        guard isEngaged, enabled, !poweringOff else { return }
        freezeNewTargets()
    }

    func disengage() {
        isEngaged = false
        deactivate()
    }

    func setEnabled(_ on: Bool) {
        guard on != enabled else { return }
        enabled = on
        log("kill switch → \(on ? "on" : "off")")
        guard isEngaged, !poweringOff else { return }
        if on { activate() } else { deactivate() }
    }

    /// Shutdown/restart/logout confirmed: resume everything so apps can quit. Hardening stays
    /// on: if the shutdown is cancelled the lock must not have opened up.
    func powerOff() {
        poweringOff = true
        resumeAll()
    }

    /// Resume processes a previous agent instance left frozen. Only PIDs whose start time still
    /// matches are touched: anything else is a different process that reused the PID.
    static func recoverFromCrash(storePath: String, snapshot: [ProcSnapshot], signal: (Int32, Int32) -> Void) {
        guard let data = FileManager.default.contents(atPath: storePath) else { return }
        let entries = (try? JSONDecoder().decode([StoredPID].self, from: data)) ?? []
        let starts = Dictionary(snapshot.map { ($0.pid, $0.startTime) }, uniquingKeysWith: { a, _ in a })
        var resumed = 0
        for e in entries where starts[e.pid] == e.start {
            signal(e.pid, SIGCONT)
            resumed += 1
        }
        try? FileManager.default.removeItem(atPath: storePath)
        NSLog("[NesTimerAgent] DeepLock: crash recovery resumed \(resumed) of \(entries.count) processes")
    }

    // MARK: - Internals

    private struct StoredPID: Codable {
        let pid: Int32
        let start: UInt64
    }

    private func activate() {
        if dryRun {
            log("would harden (kiosk + keyboard guard)")
        } else if !hardened {
            harden(true)
            hardened = true
        }
        freezeNewTargets()
    }

    private func deactivate() {
        resumeAll()
        if hardened {
            harden(false)
            hardened = false
        }
    }

    private func freezeNewTargets() {
        let procs = snapshot()
        let starts = Dictionary(procs.map { ($0.pid, $0.startTime) }, uniquingKeysWith: { a, _ in a })
        let fresh = DeepLockRules.freezeTargets(procs, ownPID: ownPID, uid: uid)
            .subtracting(frozen.keys)
            .sorted()
        guard !fresh.isEmpty else { return }

        if dryRun {
            let names = Dictionary(procs.map { ($0.pid, $0.executableName) }, uniquingKeysWith: { a, _ in a })
            log("would freeze \(fresh.map { "\(names[$0] ?? "?")(\($0))" }.joined(separator: ", "))")
            return
        }

        for pid in fresh { frozen[pid] = starts[pid] ?? 0 }
        persist()   // before any SIGSTOP: a crash mid-batch must still be recoverable
        for pid in fresh { signal(pid, SIGSTOP) }
        log("froze \(fresh.count) processes (\(frozen.count) total)")
    }

    private func resumeAll() {
        guard !frozen.isEmpty else { return }
        for pid in frozen.keys { signal(pid, SIGCONT) }
        log("resumed \(frozen.count) processes")
        frozen.removeAll()
        try? FileManager.default.removeItem(atPath: storePath)
    }

    private func persist() {
        let entries = frozen.map { StoredPID(pid: $0.key, start: $0.value) }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        let dir = (storePath as NSString).deletingLastPathComponent
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        do {
            // Atomic: a kill mid-write must never leave a truncated store that recovery reads as empty.
            try data.write(to: URL(fileURLWithPath: storePath), options: .atomic)
        } catch {
            NSLog("[NesTimerAgent] DeepLock: failed to write \(storePath): \(error)")
        }
    }

    private func log(_ message: String) {
        NSLog("[NesTimerAgent] DeepLock\(dryRun ? "(dry-run)" : ""): \(message)")
    }
}
