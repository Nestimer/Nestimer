#!/bin/bash
# Pure-logic test harness for the macOS agent.
#
# This Xcode project has no XCTest target (adding one means hand-editing
# project.pbxproj, the project's sharpest edge — see CLAUDE.md's "known
# sharp edges" and the shared-budget task briefs under .superpowers/sdd/).
# So pure-logic Swift files are compiled and run directly with `swiftc`
# instead of going through `xcodebuild test`.
#
# To add a case: add another `check(...)` call in the "Cases" section of the
# embedded main.swift below, and add the source file under test to SOURCES.
# The harness exits non-zero and prints "FAIL: <name>" for each failing case
# on the first failure.
#
# Usage: bash macos-agent/NesTimerAgentTests/run-logic-tests.sh

set -uo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
AGENT_DIR="$(dirname "$SCRIPT_DIR")/NesTimerAgent"
SERVICES_DIR="$AGENT_DIR/Services"

WORKDIR="$(mktemp -d)"
trap 'rm -rf "$WORKDIR"' EXIT

BINARY="$WORKDIR/logic-tests"

# Pure-logic source files under test. Tasks 9 and 10 add more here.
# APIClient.swift is Foundation-only (ServerPolicy/ScheduledActivity/UsageReport + the
# APIClient class itself use only Foundation types — no AppKit/UIKit or other
# app-target-only dependency), so it compiles standalone here just like RemainingTime.swift.
#
# LockScreenWindow.swift imports AppKit and SwiftUI (not just Foundation), but Task 10
# confirmed it compiles and links standalone via `swiftc` on this platform (AppKit/SwiftUI
# are system frameworks available to any macOS command-line swiftc invocation, not just
# app-target builds) — no NSApplication run loop is needed just to construct enum values
# and read their computed properties. So LockReason's distinct-strings guarantee gets a
# real executed assertion below instead of only build-plus-inspection.
AGENT_VIEWS_DIR="$AGENT_DIR/Views"
SOURCES=(
    "$SERVICES_DIR/RemainingTime.swift"
    "$SERVICES_DIR/APIClient.swift"
    "$SERVICES_DIR/UsageTracker.swift"
    "$SERVICES_DIR/DeepLockRules.swift"
    "$SERVICES_DIR/DeepLock.swift"
    "$AGENT_VIEWS_DIR/LockScreenWindow.swift"
)

cat > "$WORKDIR/main.swift" <<'SWIFT'
import Foundation

var failures = 0

func check(_ name: String, _ actual: Double, _ expected: Double) {
    if actual != expected {
        failures += 1
        FileHandle.standardError.write("FAIL: \(name) — expected \(expected), got \(actual)\n".data(using: .utf8)!)
    } else {
        print("PASS: \(name)")
    }
}

func check(_ name: String, _ actual: LimitSource, _ expected: LimitSource) {
    if actual != expected {
        failures += 1
        FileHandle.standardError.write("FAIL: \(name) — expected \(expected), got \(actual)\n".data(using: .utf8)!)
    } else {
        print("PASS: \(name)")
    }
}

func check(_ name: String, _ actual: Int?, _ expected: Int?) {
    if actual != expected {
        failures += 1
        FileHandle.standardError.write("FAIL: \(name) — expected \(String(describing: expected)), got \(String(describing: actual))\n".data(using: .utf8)!)
    } else {
        print("PASS: \(name)")
    }
}

func check(_ name: String, _ actual: Bool, _ expected: Bool) {
    if actual != expected {
        failures += 1
        FileHandle.standardError.write("FAIL: \(name) — expected \(expected), got \(actual)\n".data(using: .utf8)!)
    } else {
        print("PASS: \(name)")
    }
}

func fail(_ name: String, _ message: String) {
    failures += 1
    FileHandle.standardError.write("FAIL: \(name) — \(message)\n".data(using: .utf8)!)
}

func check(_ name: String, _ actual: Set<Int32>, _ expected: Set<Int32>) {
    if actual != expected {
        failures += 1
        FileHandle.standardError.write("FAIL: \(name) — expected \(expected.sorted()), got \(actual.sorted())\n".data(using: .utf8)!)
    } else {
        print("PASS: \(name)")
    }
}

func checkNotEqual(_ name: String, _ actual: String, _ notExpected: String) {
    if actual == notExpected {
        failures += 1
        FileHandle.standardError.write("FAIL: \(name) — expected a value different from \(notExpected), got \(actual)\n".data(using: .utf8)!)
    } else {
        print("PASS: \(name)")
    }
}

// MARK: - Cases

check(
    "testRemainingUsesSharedBudgetWhenNoCap",
    RemainingTime.minutes(limitMinutes: 120, childUsedMinutes: 45, deviceCapMinutes: nil, deviceUsedMinutes: 45),
    75.0
)

check(
    "testRemainingCountsTimeSpentOnOtherDevices",
    // 120 min budget, 80 used total (this device's own usedMinutesToday
    // includes time reported from other devices), 30 used on this device.
    RemainingTime.minutes(limitMinutes: 120, childUsedMinutes: 80, deviceCapMinutes: nil, deviceUsedMinutes: 30),
    40.0
)

check(
    "testRemainingIsClampedToZero",
    RemainingTime.minutes(limitMinutes: 120, childUsedMinutes: 150, deviceCapMinutes: nil, deviceUsedMinutes: 150),
    0.0
)

check(
    "testDeviceCapBindsBeforeSharedBudget",
    // 120 min budget with 20 used overall, but only 60 allowed here and 55 already spent.
    RemainingTime.minutes(limitMinutes: 120, childUsedMinutes: 20, deviceCapMinutes: 60, deviceUsedMinutes: 55),
    5.0
)

check(
    "testSharedBudgetBindsWhenCapIsLooser",
    RemainingTime.minutes(limitMinutes: 120, childUsedMinutes: 115, deviceCapMinutes: 60, deviceUsedMinutes: 10),
    5.0
)

// testSharedBudgetBindsWhenCapIsLooser (above) passes even if the cap logic were deleted
// entirely, because the budget is already the binding constraint at those values (5.0
// either way). This case is chosen so the cap genuinely is looser (80 remaining from the
// cap vs. 30 from the budget) AND deviceUsedMinutes (20) is deliberately far from
// childUsedMinutes (90) — the exact shape of Task 8's deliberate no-op regression, where
// deviceUsedMinutes was accidentally passed the same value as childUsedMinutes. If that
// aliasing regressed (deviceUsedMinutes read as childUsedMinutes = 90), fromCap would become
// 100 - 90 = 10, which is LESS than the budget's 30 and would flip the answer to 10 — so
// this case fails loudly under that regression instead of silently agreeing with it.
check(
    "testCapPresentAndLooserStillReadsRealDeviceUsage",
    RemainingTime.minutes(limitMinutes: 120, childUsedMinutes: 90, deviceCapMinutes: 100, deviceUsedMinutes: 20),
    30.0
)

check(
    "testBindingLimitIsReportedForTheLockScreen_deviceCap",
    RemainingTime.binding(limitMinutes: 120, childUsedMinutes: 20, deviceCapMinutes: 60, deviceUsedMinutes: 55),
    LimitSource.deviceCap
)

check(
    "testBindingLimitIsReportedForTheLockScreen_sharedBudget",
    RemainingTime.binding(limitMinutes: 120, childUsedMinutes: 115, deviceCapMinutes: 60, deviceUsedMinutes: 10),
    LimitSource.sharedBudget
)

check(
    "testBindingLimitIsATieOnExactMatch_reportsSharedBudget",
    // When both limits would hit zero in the same minute, .binding reports .sharedBudget —
    // a deliberate choice (see PolicyEnforcer's call site comment): on a tie the cap isn't
    // what ran out first, so the honest message is the shared-budget one.
    RemainingTime.binding(limitMinutes: 120, childUsedMinutes: 100, deviceCapMinutes: 40, deviceUsedMinutes: 20),
    LimitSource.sharedBudget
)

// MARK: - LockScreenWindow.LockReason (device cap gets its own lock screen message)
//
// LockScreenWindow.swift imports AppKit/SwiftUI but has no dependency on a running app —
// it compiles and links here, so the "distinct strings" guarantee is a real executed
// assertion, not just build-plus-inspection.

let deviceCapReason = LockScreenWindow.LockReason.deviceCapReached
let timeExpiredReason = LockScreenWindow.LockReason.timeExpired
checkNotEqual("testDeviceCapLockHasItsOwnMessage_title", deviceCapReason.title, timeExpiredReason.title)
checkNotEqual("testDeviceCapLockHasItsOwnMessage_message", deviceCapReason.message, timeExpiredReason.message)
checkNotEqual("testDeviceCapLockHasItsOwnMessage_icon", deviceCapReason.icon, timeExpiredReason.icon)

// MARK: - ServerPolicy decode compatibility
//
// This is the highest-stakes guarantee in the shared-budget change: a server that hasn't
// been upgraded yet omits device_used_minutes/device_cap_minutes entirely. If decoding ever
// throws on that response, the agent gets no config at all and the device goes unmanaged.

do {
    // Legacy payload: a pre-upgrade server response with BOTH new fields absent.
    let legacyJSON = """
    {"downtime_enabled": true, "downtime_start": "22:00", "downtime_end": "08:00",
     "screen_time_enabled": true, "screen_time_limit_minutes": 120,
     "used_minutes_today": 10.0}
    """.data(using: .utf8)!

    let policy = try JSONDecoder().decode(ServerPolicy.self, from: legacyJSON)
    check("testMissingFieldsDecodeToSafeDefaults_deviceUsedMinutes", policy.deviceUsedMinutes, 0)
    check("testMissingFieldsDecodeToSafeDefaults_deviceCapMinutes", policy.deviceCapMinutes, nil)
    // An absent device_used_minutes is NOT "this device used 0 of the child's 10 minutes":
    // on such a server used_minutes_today IS this device's own total. If the agent treated
    // the gap as time spent elsewhere it would count those 10 minutes twice — once from the
    // local counter it reconciles, once again as "other devices" — and lock early.
    check("testLegacyServerIsNotTreatedAsPerDeviceBreakdown", policy.reportsDeviceUsage, false)
    check("testLegacyServerReportsNoOtherDeviceUsage", policy.otherDevicesUsed, 0)
    // The agent reconciles its local counter (this device's own usage) against this value
    // every sync. Against a legacy server it MUST be used_minutes_today — that is already
    // this device's own total there. Taking deviceUsedMinutes (0) instead would force the
    // counter to 0 on the first sync and, on every later one, trip UsageTracker's
    // "server reset detected" branch and pin it back to ~0: the child's screen time would
    // never accumulate and the limit would never be reached.
    check("testLegacyServerReconcilesAgainstUsedMinutesToday", policy.deviceUsedMinutesForReconciliation, 10.0)
} catch {
    fail("testMissingFieldsDecodeToSafeDefaults", "decode threw \(error) instead of defaulting")
}

do {
    // Upgraded-server payload: both new fields present, should round-trip to their real values.
    let upgradedJSON = """
    {"downtime_enabled": true, "downtime_start": "22:00", "downtime_end": "08:00",
     "screen_time_enabled": true, "screen_time_limit_minutes": 120,
     "used_minutes_today": 10.0, "device_used_minutes": 7.5, "device_cap_minutes": 60}
    """.data(using: .utf8)!

    let policy = try JSONDecoder().decode(ServerPolicy.self, from: upgradedJSON)
    check("testPresentFieldsDecodeCorrectly_deviceUsedMinutes", policy.deviceUsedMinutes, 7.5)
    check("testPresentFieldsDecodeCorrectly_deviceCapMinutes", policy.deviceCapMinutes, 60)
    check("testUpgradedServerIsTreatedAsPerDeviceBreakdown", policy.reportsDeviceUsage, true)
    // The agent reports its OWN counter and derives the child total as
    // otherDevicesUsed + local. 10.0 shared - 7.5 here = 2.5 spent on other devices.
    check("testOtherDeviceUsageIsTheSharedTotalMinusThisDevice", policy.otherDevicesUsed, 2.5)
    // With a real breakdown, reconciliation uses the per-device figure — never the shared
    // total, which is what caused the runaway echo loop.
    check("testUpgradedServerReconcilesAgainstDeviceUsedMinutes", policy.deviceUsedMinutesForReconciliation, 7.5)
} catch {
    fail("testPresentFieldsDecodeCorrectly", "decode threw \(error)")
}

do {
    // A snapshot where this device's own row is somehow ahead of the child's sum (a
    // partially applied write, a device re-pointed at another child mid-day). The
    // derived "other devices" share must floor at 0, never go negative and hand the
    // child back time they already spent.
    let inconsistentJSON = """
    {"downtime_enabled": false, "downtime_start": "22:00", "downtime_end": "08:00",
     "screen_time_enabled": true, "screen_time_limit_minutes": 120,
     "used_minutes_today": 5.0, "device_used_minutes": 40.0}
    """.data(using: .utf8)!

    let policy = try JSONDecoder().decode(ServerPolicy.self, from: inconsistentJSON)
    check("testOtherDeviceUsageNeverGoesNegative", policy.otherDevicesUsed, 0)
} catch {
    fail("testOtherDeviceUsageNeverGoesNegative", "decode threw \(error)")
}

do {
    // 2026-11-19: a sync that straddled local midnight reported yesterday's 104 minutes
    // under today's date. A usage report must take its date and its total from one
    // snapshot, and a new day must start from zero even if no tick has run yet.
    var clock = DateComponents(calendar: .current, timeZone: .current,
                               year: 2026, month: 11, day: 18, hour: 23, minute: 59, second: 58).date!
    let path = NSTemporaryDirectory() + "nestimer-usage-\(UUID().uuidString).json"
    defer { try? FileManager.default.removeItem(atPath: path) }
    let tracker = UsageTracker(now: { clock }, storagePath: path)
    tracker.forceSetUsedMinutes(104, forDate: "2026-11-18")

    let before = tracker.snapshot()
    check("testSnapshotBeforeMidnightIsYesterday", before.date == "2026-11-18", true)
    check("testSnapshotBeforeMidnightKeepsTotal", before.minutes, 104)

    clock = clock.addingTimeInterval(3)   // 00:00:01, no tick in between
    let after = tracker.snapshot()
    check("testSnapshotAfterMidnightIsToday", after.date == "2026-11-19", true)
    check("testSnapshotAfterMidnightStartsFromZero", after.minutes, 0)

    // The server's answer to a request sent before midnight arrives after it.
    tracker.setUsedMinutes(104, forDate: "2026-11-18")
    check("testYesterdaysServerTotalIsNotAppliedToToday", tracker.snapshot().minutes, 0)
}

// MARK: - Deep lock: config flag

do {
    let legacy = """
    {"downtime_enabled": false, "downtime_start": "22:00", "downtime_end": "08:00",
     "screen_time_enabled": true, "screen_time_limit_minutes": 120, "used_minutes_today": 0}
    """.data(using: .utf8)!
    check("testLegacyConfigDefaultsDeepLockOn", try JSONDecoder().decode(ServerPolicy.self, from: legacy).deepLockEnabled, true)
    let off = """
    {"downtime_enabled": false, "downtime_start": "22:00", "downtime_end": "08:00",
     "screen_time_enabled": true, "screen_time_limit_minutes": 120, "used_minutes_today": 0,
     "deep_lock_enabled": false}
    """.data(using: .utf8)!
    check("testDeepLockOffDecodes", try JSONDecoder().decode(ServerPolicy.self, from: off).deepLockEnabled, false)
} catch {
    fail("testDeepLockConfig", "decode threw \(error)")
}

// MARK: - Deep lock: freeze targets

func proc(_ pid: Int32, ppid: Int32 = 1, uid: UInt32 = 501, name: String = "x",
          bundle: String? = nil, regular: Bool = false, keepRunning: Bool = false) -> ProcSnapshot {
    ProcSnapshot(pid: pid, ppid: ppid, uid: uid, startTime: UInt64(pid) * 1000,
                 executableName: name, bundleID: bundle, isRegularApp: regular, keepRunning: keepRunning)
}

check("testRegularAppAndChildrenFrozen",
      DeepLockRules.freezeTargets([
          proc(100, bundle: "net.minecraft.launcher", regular: true),
          proc(101, ppid: 100, name: "java"),
          proc(102, ppid: 101, name: "java-helper"),
          proc(300, name: "unrelated-daemon"),
      ], ownPID: 50, uid: 501),
      [100, 101, 102])

check("testProtectedAndOwnPidNeverFrozen",
      DeepLockRules.freezeTargets([
          proc(10, bundle: "com.apple.finder", regular: true),
          proc(11, bundle: "com.apple.dock", regular: true),
          proc(50, bundle: "com.nestimer.agent", regular: true),
          proc(60, bundle: "com.google.Chrome", regular: true),
          proc(61, ppid: 60, name: "Google Chrome Helper"),
      ], ownPID: 50, uid: 501),
      [60, 61])

check("testOtherUidNeverFrozen",
      DeepLockRules.freezeTargets([
          proc(70, uid: 0, bundle: "com.example.rootapp", regular: true),
          proc(71, ppid: 70, uid: 0, name: "child"),
          proc(80, bundle: "com.example.game", regular: true),
          proc(81, ppid: 80, uid: 0, name: "setuid-helper"),
      ], ownPID: 50, uid: 501),
      [80])

check("testWebKitHelpersFrozen",
      DeepLockRules.freezeTargets([
          proc(90, name: "com.apple.WebKit.WebContent"),
          proc(91, name: "com.apple.WebKit.GPU"),
      ], ownPID: 50, uid: 501),
      [90, 91])

check("testAccessoryAppNotARoot",
      DeepLockRules.freezeTargets([
          proc(95, bundle: "com.example.menubar", regular: false),
      ], ownPID: 50, uid: 501),
      [])

check("testTerminalShellBehindRootLoginFrozen",
      DeepLockRules.freezeTargets([
          proc(400, bundle: "com.apple.Terminal", regular: true),
          proc(401, ppid: 400, uid: 0, name: "login"),
          proc(402, ppid: 401, name: "zsh"),
          proc(403, ppid: 402, name: "java"),
      ], ownPID: 50, uid: 501),
      [400, 402, 403])

check("testOwnPidStopsTheWalk",
      DeepLockRules.freezeTargets([
          proc(410, bundle: "com.googlecode.iterm2", regular: true),
          proc(50, ppid: 410, name: "NesTimerAgent"),
          proc(411, ppid: 50, name: "agent-child"),
      ], ownPID: 50, uid: 501),
      [410])

check("testRobloxKeepsRunning",
      DeepLockRules.freezeTargets([
          proc(500, bundle: "com.roblox.RobloxPlayer", regular: true, keepRunning: true),
          proc(501, ppid: 500, name: "RobloxCrashHandler"),
          proc(60, bundle: "com.google.Chrome", regular: true),
      ], ownPID: 50, uid: 501),
      [60])

check("testSpoofedRobloxBundleIdStillFrozen",
      DeepLockRules.freezeTargets([
          proc(510, bundle: "com.roblox.RobloxPlayer", regular: true, keepRunning: false),
          proc(511, ppid: 510, name: "helper"),
      ], ownPID: 50, uid: 501),
      [510, 511])

check("testRobloxIsTheOnlyKeepRunningApp",
      DeepLockRules.keepRunningBundleIDs == ["com.roblox.RobloxPlayer": "Roblox Corporation"], true)

// MARK: - Deep lock: display sleep gate

do {
    var g = DisplaySleepGate(threshold: 120, repeatEvery: 300)
    check("testDisplaySleepNotWhenUnlocked", g.shouldSleep(locked: false, idleSeconds: 600), false)
    check("testDisplaySleepNotBeforeThreshold", g.shouldSleep(locked: true, idleSeconds: 119), false)
    check("testDisplaySleepAtThreshold", g.shouldSleep(locked: true, idleSeconds: 120), true)
    check("testDisplaySleepOncePerIdlePeriod", g.shouldSleep(locked: true, idleSeconds: 125), false)
    check("testDisplaySleepRepeatsWhileStillIdle", g.shouldSleep(locked: true, idleSeconds: 420), true)
    check("testDisplaySleepNoRepeatTooSoon", g.shouldSleep(locked: true, idleSeconds: 500), false)
    check("testDisplaySleepResetOnInput", g.shouldSleep(locked: true, idleSeconds: 3), false)
    check("testDisplaySleepAgainAfterInput", g.shouldSleep(locked: true, idleSeconds: 121), true)
    _ = g.shouldSleep(locked: false, idleSeconds: 600)
    check("testDisplaySleepResetOnUnlock", g.shouldSleep(locked: true, idleSeconds: 600), true)
}

// MARK: - Deep lock: key filter (CGEventType raw values; NX flag masks)

check("testTopRowDigitPasses", DeepLockRules.shouldPass(eventType: 10, keyCode: 18, flags: 0), true)
check("testKeypadDigitPasses", DeepLockRules.shouldPass(eventType: 10, keyCode: 83, flags: 0x200000), true)
check("testDeletePasses", DeepLockRules.shouldPass(eventType: 10, keyCode: 51, flags: 0), true)
check("testKeyUpOfDigitPasses", DeepLockRules.shouldPass(eventType: 11, keyCode: 18, flags: 0), true)
check("testFnDigitDropped", DeepLockRules.shouldPass(eventType: 10, keyCode: 18, flags: 0x800000), false)
check("testShiftDigitDropped", DeepLockRules.shouldPass(eventType: 10, keyCode: 18, flags: 0x20000), false)
check("testCmdSpaceDropped", DeepLockRules.shouldPass(eventType: 10, keyCode: 49, flags: 0x100000), false)
check("testLetterDropped", DeepLockRules.shouldPass(eventType: 10, keyCode: 0, flags: 0), false)
check("testF11Dropped", DeepLockRules.shouldPass(eventType: 10, keyCode: 103, flags: 0), false)
check("testSystemDefinedDropped", DeepLockRules.shouldPass(eventType: 14, keyCode: 0, flags: 0), false)
check("testSwipeDropped", DeepLockRules.shouldPass(eventType: 31, keyCode: 0, flags: 0), false)
check("testPowerKeyPasses", DeepLockRules.shouldPass(eventType: 14, keyCode: 0, flags: 0, systemSubtype: 1), true)
check("testMediaKeyDropped", DeepLockRules.shouldPass(eventType: 14, keyCode: 0, flags: 0, systemSubtype: 8), false)
check("testFlagsChangedPasses", DeepLockRules.shouldPass(eventType: 12, keyCode: 56, flags: 0x20000), true)

// MARK: - Deep lock engine

final class DeepLockHarness {
    var procs: [ProcSnapshot]
    var stops: [Int32] = []
    var conts: [Int32] = []
    var hardening: [Bool] = []
    let path = NSTemporaryDirectory() + "nestimer-frozen-\(UUID().uuidString).json"
    lazy var lock = makeLock(dryRun: false)

    init(_ procs: [ProcSnapshot]) { self.procs = procs }

    func makeLock(dryRun: Bool) -> DeepLock {
        DeepLock(snapshot: { [unowned self] in self.procs },
                 signal: { [unowned self] pid, sig in
                     if sig == SIGSTOP { self.stops.append(pid) } else if sig == SIGCONT { self.conts.append(pid) }
                 },
                 harden: { [unowned self] on in self.hardening.append(on) },
                 ownPID: 50, uid: 501, storePath: path, dryRun: dryRun)
    }

    var storedPIDs: Set<Int32> {
        guard let data = FileManager.default.contents(atPath: path),
              let entries = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else { return [] }
        return Set(entries.compactMap { ($0["pid"] as? NSNumber)?.int32Value })
    }
    var storeExists: Bool { FileManager.default.fileExists(atPath: path) }
    func cleanup() { try? FileManager.default.removeItem(atPath: path) }
}

let gameProcs = [
    proc(100, bundle: "net.minecraft.launcher", regular: true),
    proc(101, ppid: 100, name: "java"),
    proc(10, bundle: "com.apple.finder", regular: true),
]

do {
    let h = DeepLockHarness(gameProcs); defer { h.cleanup() }
    h.lock.engage()
    check("testEngageFreezesTargetsAndWritesStore_stops", Set(h.stops), [100, 101])
    check("testEngageFreezesTargetsAndWritesStore_store", h.storedPIDs, [100, 101])
    check("testEngageFreezesTargetsAndWritesStore_harden", h.hardening == [true], true)
    check("testEngageFreezesTargetsAndWritesStore_engaged", h.lock.isEngaged, true)
}

do {
    let h = DeepLockHarness(gameProcs); defer { h.cleanup() }
    h.lock.engage()
    h.lock.disengage()
    check("testDisengageResumesAndDeletesStore_conts", Set(h.conts), [100, 101])
    check("testDisengageResumesAndDeletesStore_store", h.storeExists, false)
    check("testDisengageResumesAndDeletesStore_harden", h.hardening == [true, false], true)
    check("testDisengageResumesAndDeletesStore_engaged", h.lock.isEngaged, false)
}

do {
    let h = DeepLockHarness(gameProcs); defer { h.cleanup() }
    h.lock.engage()
    h.procs.append(proc(200, bundle: "com.mojang.minecraftlauncher", regular: true))
    h.stops.removeAll()
    h.lock.refresh()
    check("testRefreshFreezesNewTargets_stops", Set(h.stops), [200])
    check("testRefreshFreezesNewTargets_store", h.storedPIDs, [100, 101, 200])
}

do {
    let h = DeepLockHarness(gameProcs); defer { h.cleanup() }
    h.lock.engage()
    h.lock.setEnabled(false)
    check("testDisableWhileEngagedResumesEverything_conts", Set(h.conts), [100, 101])
    check("testDisableWhileEngagedResumesEverything_harden", h.hardening == [true, false], true)
    check("testDisableWhileEngagedResumesEverything_store", h.storeExists, false)
    h.stops.removeAll()
    h.lock.refresh()
    check("testDisabledRefreshFreezesNothing", Set(h.stops), [])
    h.lock.setEnabled(true)
    check("testReenableWhileEngagedFreezesAgain", Set(h.stops), [100, 101])
    check("testReenableWhileEngagedHardensAgain", h.hardening == [true, false, true], true)
}

do {
    let h = DeepLockHarness(gameProcs); defer { h.cleanup() }
    h.lock.setEnabled(false)
    h.lock.engage()
    check("testEngageWhileDisabledDoesNothing_stops", Set(h.stops), [])
    check("testEngageWhileDisabledDoesNothing_harden", h.hardening.isEmpty, true)
}

do {
    let h = DeepLockHarness(gameProcs); defer { h.cleanup() }
    h.lock.engage()
    h.lock.powerOff()
    check("testPowerOffResumesAndStopsRefreezing_conts", Set(h.conts), [100, 101])
    check("testPowerOffKeepsHardening", h.hardening == [true], true)
    h.stops.removeAll()
    h.lock.refresh()
    check("testPowerOffResumesAndStopsRefreezing_refresh", Set(h.stops), [])
}

do {
    let h = DeepLockHarness([]); defer { h.cleanup() }
    let stored = #"[{"pid":200,"start":7},{"pid":201,"start":8}]"#
    FileManager.default.createFile(atPath: h.path, contents: stored.data(using: .utf8))
    let now = [
        ProcSnapshot(pid: 200, ppid: 1, uid: 501, startTime: 7, executableName: "a", bundleID: nil, isRegularApp: true),
        ProcSnapshot(pid: 201, ppid: 1, uid: 501, startTime: 99, executableName: "b", bundleID: nil, isRegularApp: true),
    ]
    var resumed: [Int32] = []
    DeepLock.recoverFromCrash(storePath: h.path, snapshot: now) { pid, sig in if sig == SIGCONT { resumed.append(pid) } }
    check("testCrashFileResumesOnlyMatchingStartTimes", Set(resumed), [200])
    check("testCrashFileRemovedAfterRecovery", h.storeExists, false)
}

do {
    let h = DeepLockHarness(gameProcs); defer { h.cleanup() }
    let dry = h.makeLock(dryRun: true)
    dry.engage(); dry.refresh(); dry.disengage()
    check("testDryRunSendsNothing_signals", h.stops.isEmpty && h.conts.isEmpty, true)
    check("testDryRunSendsNothing_harden", h.hardening.isEmpty, true)
    check("testDryRunSendsNothing_store", h.storeExists, false)
}

// MARK: - Report

if failures > 0 {
    FileHandle.standardError.write("\n\(failures) test case(s) failed.\n".data(using: .utf8)!)
    exit(1)
} else {
    print("\nAll logic tests passed.")
    exit(0)
}
SWIFT

if ! swiftc -O "${SOURCES[@]}" "$WORKDIR/main.swift" -o "$BINARY" 2> "$WORKDIR/compile.log"; then
    echo "Compilation failed:" >&2
    cat "$WORKDIR/compile.log" >&2
    exit 1
fi

"$BINARY"
exit $?
