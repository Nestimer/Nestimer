# Agent Pseudo-Sleep Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** While the macOS agent is locked, freeze every user app, enter kiosk mode and swallow system keys, with a dashboard kill switch.

**Architecture:** A new Foundation-only `DeepLock` engine (injected process snapshot, signal sender and hardening hooks, so it runs in the `swiftc` logic harness) decides what to `SIGSTOP`/`SIGCONT` and persists frozen PIDs. Thin AppKit/CoreGraphics glue supplies the real process list, kiosk options and a `CGEvent` tap. `PolicyEnforcer` drives it next to the existing `MediaController`, which stays as the fallback behavior. The API adds `devices.deep_lock_enabled` (default true), surfaced in `/agent/config` and a dashboard toggle.

**Tech Stack:** Swift 5 / AppKit / CoreGraphics / libproc (agent, macOS 13+); FastAPI + SQLAlchemy (API); React (web).

**Spec:** `docs/superpowers/specs/2026-12-12-agent-pseudo-sleep-design.md`

## Global Constraints

- Agent deployment target macOS 13+; availability-check 14-only APIs.
- New Swift files need PBXBuildFile + PBXFileReference + group + PBXSourcesBuildPhase entries in `macos-agent/NesTimerAgent.xcodeproj/project.pbxproj`.
- Dev mode (`#if DEBUG` / `agentConfig.devMode`): deep lock is dry-run (log only, no signals, no kiosk, no tap).
- Never freeze: own PID, `com.apple.finder`, `com.apple.loginwindow`, `com.apple.dock`, `com.apple.systemuiserver`, `com.apple.controlcenter`, `com.apple.notificationcenterui`, `com.apple.WindowManager`, or any process with a different UID.
- `deep_lock_enabled` missing on the wire → `true` (agent), column `NOT NULL DEFAULT TRUE` (API).
- All UI text English. Conventional commits.
- API tests: `cd api && DATABASE_URL="sqlite+aiosqlite:///:memory:" SECRET_KEY="test-secret-key-aaaaaaaaaaaaaaaaaaaaaa" TESTING=1 .venv/bin/python -m pytest tests/ -q`
- Agent logic tests: `bash macos-agent/NesTimerAgentTests/run-logic-tests.sh`

## Review Focus

1. Agent killed or crashing mid-lock → on restart every PID it froze is resumed, but a reused PID (different start time) is not touched. (Task 4 test `testCrashFileResumesOnlyMatchingStartTimes`.)
2. Kill switch flipped off while locked → all deep-lock PIDs resumed and hardening dropped on the next evaluate; lock window stays. (Task 4 test `testDisableWhileEngagedResumesEverything`.)
3. Shutdown/restart chosen while locked → everything resumed so apps can quit, nothing re-frozen afterwards. (Task 4 test `testPowerOffResumesAndStopsRefreezing`.)
4. A process that appears after the lock (game launcher spawning `java`, new app) → frozen on the next refresh. (Task 4 test `testRefreshFreezesNewTargets`.)
5. Keypad digits and Delete must reach the TOTP field; ⌘/⌃/⌥/fn/shift combos must not. (Task 3 tests `testKeypadDigitPasses`, `testFnDigitDropped`.)

---

### Task 1: API `deep_lock_enabled` flag

**Files:**
- Modify: `api/app/models/models.py` (Device), `api/app/database.py:101` (migration), `api/app/schemas.py` (DeviceUpdate, DeviceOut, AgentConfig), `api/app/routers/devices.py` (every `DeviceOut(...)` construction at ~186, 232, 412, 738; PATCH at ~395), `api/app/routers/agent.py` (both `AgentConfig(...)` returns, ~166 and ~237)
- Test: `api/tests/test_devices.py`, `api/tests/test_agent.py`

**Interfaces:**
- Produces: JSON field `deep_lock_enabled: bool` on device GET/PATCH responses and on `/api/v1/agent/config`; PATCH accepts `{"deep_lock_enabled": false}`.

- [ ] **Step 1: Write failing tests**
  - `test_deep_lock_defaults_to_enabled`: create device → GET `/devices/{id}` has `deep_lock_enabled is True`.
  - `test_deep_lock_can_be_turned_off_and_on`: PATCH false → response and GET show False; PATCH true → True.
  - `test_unrelated_patch_keeps_deep_lock`: PATCH false, then PATCH `{"name": "x"}` → still False.
  - `test_agent_config_carries_deep_lock`: default `/agent/config` → True; after PATCH false → False. Also for the no-policy branch (device without child/policy, the early return at ~166).
  Follow fixtures used by `test_daily_cap_can_be_set_and_cleared`.
- [ ] **Step 2: Run, expect FAIL** (`KeyError`/`assert None is True`).
- [ ] **Step 3: Implement**
  - Model: `deep_lock_enabled = Column(Boolean, nullable=False, default=True, server_default=text("true"))`.
  - Migration: `_add_column_if_missing(conn, "devices", "deep_lock_enabled", "BOOLEAN NOT NULL DEFAULT TRUE", dev_cols)`.
  - `DeviceUpdate.deep_lock_enabled: Optional[bool] = None`; PATCH applies it only when in `model_fields_set` and not None.
  - `DeviceOut.deep_lock_enabled: bool = True`; pass `device.deep_lock_enabled` at every construction.
  - `AgentConfig.deep_lock_enabled: bool = True`; pass `device.deep_lock_enabled` in both returns.
- [ ] **Step 4: Full API suite passes.**
- [ ] **Step 5: Commit** `feat(api): per-device deep_lock_enabled flag`

### Task 2: Dashboard toggle

**Files:** Modify `web-dashboard/src/pages/DeviceDetailPage.jsx`

**Interfaces:** Consumes Task 1's `deep_lock_enabled` and `api.updateDevice(id, {deep_lock_enabled})`.

- [ ] **Step 1:** Add a `toggle-row` (same markup as "Enable Downtime") rendered only when `device.platform === 'macos'`. Label "Deep lock", sublabel "Freeze apps and block system keys while locked". Checkbox `checked={device.deep_lock_enabled !== false}`; on change call `api.updateDevice(id, { deep_lock_enabled: e.target.checked })` and set the returned device into state, same error handling as the daily-cap save.
- [ ] **Step 2:** `cd web-dashboard && npm run build` succeeds.
- [ ] **Step 3: Commit** `feat(web): deep lock toggle for macOS devices`

### Task 3: Agent pure rules: policy field, freeze targets, key filter

**Files:**
- Modify: `macos-agent/NesTimerAgent/Services/APIClient.swift` (ServerPolicy)
- Create: `macos-agent/NesTimerAgent/Services/DeepLockRules.swift` (Foundation only)
- Modify: `macos-agent/NesTimerAgentTests/run-logic-tests.sh` (add source + cases)

**Interfaces (Produces):**
```swift
// ServerPolicy
let deepLockEnabled: Bool          // CodingKey "deep_lock_enabled"; decodeIfPresent ?? true
// memberwise init gains `deepLockEnabled: Bool = true` as the last parameter

struct ProcSnapshot: Equatable {
    let pid: Int32
    let ppid: Int32
    let uid: UInt32
    let startTime: UInt64          // microseconds since epoch (pbi_start_tvsec*1e6 + usec)
    let executableName: String     // last path component of proc_pidpath (p_comm truncates to 16 chars)
    let bundleID: String?
    let isRegularApp: Bool         // NSRunningApplication.activationPolicy == .regular
}

enum DeepLockRules {
    static let protectedBundleIDs: Set<String>   // exactly the Global Constraints list
    /// Roots = same-uid regular apps not protected + same-uid processes whose executableName
    /// hasPrefix "com.apple.WebKit."; result = roots ∪ all same-uid descendants (via ppid),
    /// minus ownPID and minus every pid whose bundleID is protected.
    static func freezeTargets(_ procs: [ProcSnapshot], ownPID: Int32, uid: UInt32) -> Set<Int32>
    /// eventType: CGEventType raw value. keyDown(10)/keyUp(11): pass only if keyCode ∈ allowedKeyCodes
    /// and flags ∩ (command 0x100000 | control 0x40000 | alternate 0x80000 | secondaryFn 0x800000 | shift 0x20000) == 0.
    /// flagsChanged(12): pass. Everything else (14 systemDefined, gestures 18,19,20,22,29,30,31): drop.
    static func shouldPass(eventType: UInt32, keyCode: Int64, flags: UInt64) -> Bool
    static let allowedKeyCodes: Set<Int64> // 18,19,20,21,23,22,26,28,25,29 (top-row 1–0), 82–89,91,92 (keypad 0–9), 51 delete, 117 fwd-delete, 36 return, 76 keypad enter, 53 escape
}
```
Note: keypad keys carry `numericPad` (0x200000); it is not in the drop mask.

- [ ] **Step 1: Write failing cases** in `run-logic-tests.sh` (add a `Set<Int32>` `check` overload):
  - `testLegacyConfigDefaultsDeepLockOn` (payload without the key → true), `testDeepLockOffDecodes` (false).
  - `testRegularAppAndChildrenFrozen`: app 100 (regular) → child 101 → grandchild 102 ⇒ {100,101,102}.
  - `testProtectedAndOwnPidNeverFrozen`: Finder, Dock, own pid ⇒ excluded even if regular.
  - `testOtherUidNeverFrozen`: regular app with uid 0 and its child ⇒ excluded.
  - `testWebKitHelpersFrozen`: `com.apple.WebKit.WebContent` with ppid 1 ⇒ included.
  - `testAccessoryAppNotARoot`: non-regular, non-WebKit process with ppid 1 ⇒ excluded.
  - `testTopRowDigitPasses` (18, flags 0), `testKeypadDigitPasses` (83, flags 0x200000), `testDeletePasses` (51), `testFnDigitDropped` (18, 0x800000), `testCmdSpaceDropped` (49, 0x100000), `testLetterDropped` (0, 0), `testF11Dropped` (103, 0), `testSystemDefinedDropped` (type 14), `testSwipeDropped` (type 31), `testFlagsChangedPasses` (type 12).
- [ ] **Step 2: Run harness, expect compile failure / FAIL.**
- [ ] **Step 3: Implement** ServerPolicy field and `DeepLockRules.swift`.
- [ ] **Step 4: Harness passes** (all old cases too).
- [ ] **Step 5: Commit** `feat(agent): deep lock rules and deep_lock_enabled config`

### Task 4: Agent `DeepLock` engine (state machine + crash file)

**Files:**
- Create: `macos-agent/NesTimerAgent/Services/DeepLock.swift` (Foundation + Darwin only)
- Modify: `run-logic-tests.sh` (add source + cases)

**Interfaces:**
- Consumes: `ProcSnapshot`, `DeepLockRules.freezeTargets`.
- Produces:
```swift
final class DeepLock {
    init(snapshot: @escaping () -> [ProcSnapshot],
         signal: @escaping (Int32, Int32) -> Void,      // (pid, SIGSTOP/SIGCONT)
         harden: @escaping (Bool) -> Void,              // kiosk + keyboard guard on/off
         ownPID: Int32, uid: UInt32,
         storePath: String,
         dryRun: Bool)
    private(set) var isEngaged: Bool
    private(set) var frozen: [Int32: UInt64]           // pid → startTime
    var enabled: Bool { get }
    func setEnabled(_ on: Bool)    // off while engaged → resume all + harden(false); on while engaged → engage work
    func engage()                  // lock: if enabled: harden(true), freeze targets
    func refresh()                 // while engaged+enabled: freeze targets not yet frozen
    func disengage()               // unlock: resume all, harden(false), delete store
    func powerOff()                // resume all, harden(false), stop refreezing until next engage()
    static func recoverFromCrash(storePath: String, snapshot: [ProcSnapshot], signal: (Int32, Int32) -> Void)
}
```
Behavior pinned: the store (JSON `[{"pid":Int32,"start":UInt64}]`) is written **before** each batch of `SIGSTOP`s and contains every frozen pid; deleted on full resume. `recoverFromCrash` sends `SIGCONT` only to pids whose current snapshot startTime equals the stored one, then deletes the file. `dryRun`: no `signal`, no `harden`, no store; logs via `NSLog("[NesTimerAgent] DeepLock(dry-run): would …")`. `enabled` starts `true`.

- [ ] **Step 1: Write failing cases** with a fake snapshot array and a recording `signal`/`harden`:
  - `testEngageFreezesTargetsAndWritesStore`: SIGSTOP sent to each target; store file lists them; harden(true).
  - `testDisengageResumesAndDeletesStore`.
  - `testRefreshFreezesNewTargets`: add a pid to the snapshot after engage → refresh stops only the new pid.
  - `testDisableWhileEngagedResumesEverything`: setEnabled(false) → SIGCONT all, harden(false); refresh then freezes nothing; setEnabled(true) → freezes again.
  - `testPowerOffResumesAndStopsRefreezing`: powerOff → SIGCONT all; refresh freezes nothing.
  - `testCrashFileResumesOnlyMatchingStartTimes`: store {200:start A, 201:start B}; snapshot has 200 with A and 201 with C ⇒ only 200 gets SIGCONT; file removed.
  - `testDryRunSendsNothing`: engage/disengage with dryRun → no signals, no harden, no file.
- [ ] **Step 2: Expect FAIL.**
- [ ] **Step 3: Implement `DeepLock`.**
- [ ] **Step 4: Harness passes.**
- [ ] **Step 5: Commit** `feat(agent): deep lock engine with crash-safe freeze store`

### Task 5: Agent system glue and wiring  ⚠️ risk point (independent review)

**Files:**
- Create: `Services/ProcessSnapshot.swift` — `enum ProcessSnapshot { static func current() -> [ProcSnapshot] }`: `proc_listallpids` → `proc_pidinfo(PROC_PIDTBSDINFO)` for ppid/uid/start → `proc_pidpath` for executableName; join `NSWorkspace.shared.runningApplications` by pid for bundleID/isRegularApp.
- Create: `Services/KeyboardGuard.swift` — `final class KeyboardGuard { static var isTrusted: Bool; static func promptOnce(); func start() -> Bool; func stop() }`. Tap: `CGEvent.tapCreate(tap: .cgSessionEventTap, place: .headInsertEventTap, options: .defaultTap, eventsOfInterest: mask(10,11,12,14,18,19,20,22,29,30,31), …)`; callback returns `nil` when `!DeepLockRules.shouldPass(...)`; on `.tapDisabledByTimeout`/`.tapDisabledByUserInput` re-enables the tap. `start()` returns false if not trusted or tap creation fails (log it).
- Create: `Services/KioskMode.swift` — `enum KioskMode { static func enter(); static func exit() }`: enter = `NSApp.setActivationPolicy(.regular)`, `NSApp.activate(ignoringOtherApps: true)`, `NSApp.presentationOptions = [.hideDock, .hideMenuBar, .disableProcessSwitching, .disableForceQuit, .disableHideApplication, .disableAppleMenu]`; exit = options `[]`, `.accessory`.
- Modify: `Services/PolicyEnforcer.swift` — own a `DeepLock` built with `ProcessSnapshot.current`, `kill`, harden closure (`KioskMode.enter/exit` + `keyboardGuard.start/stop`), `getpid()`, `getuid()`, store `~/Library/Application Support/NesTimerAgent/frozen-pids.json`. Call `DeepLock.recoverFromCrash` in `init` before anything else. `transitionToLocked` → `deepLock.engage()` after `mediaController.onLock()`; `transitionToUnlocked` → `deepLock.disengage()` before `mediaController.onUnlock()`. In `evaluate`: first `deepLock.setEnabled(policy.deepLockEnabled)`; when locked after the decision, `deepLock.refresh()`. `configureDevMode(enabled:)` rebuilds/flags DeepLock with `dryRun: enabled`. Observe `NSWorkspace.willPowerOffNotification` → `deepLock.powerOff()`; `NSWorkspace.didLaunchApplicationNotification` → `deepLock.refresh()` when locked.
- Modify: `AppDelegate.swift` — Release only: `KeyboardGuard.promptOnce()` after startup.
- Modify: `Views/StatusBarController.swift` `buildMenu()` — when `!KeyboardGuard.isTrusted` (Release), add disabled item "Keyboard guard: needs Accessibility permission".
- Modify: `project.pbxproj` — add the 5 new files (DeepLockRules, DeepLock, ProcessSnapshot, KeyboardGuard, KioskMode).

- [ ] **Step 1:** Implement the files above.
- [ ] **Step 2:** Debug build: `xcodebuild -project macos-agent/NesTimerAgent.xcodeproj -scheme NesTimerAgent -configuration Debug CODE_SIGN_ALLOW_ENTITLEMENTS_MODIFICATION=YES build` → `BUILD SUCCEEDED`.
- [ ] **Step 3:** Release build (CLAUDE.md command) → `BUILD SUCCEEDED`; logic harness still passes.
- [ ] **Step 4:** Dev smoke on the dev Mac (`macos-agent/dev-test.sh`): lock fires, log shows `DeepLock(dry-run): would freeze …` listing open apps and not Finder/Dock/agent; nothing actually freezes; unlock logs resume.
- [ ] **Step 5: Commit** `feat(agent): freeze all apps, kiosk mode and keyboard guard while locked`

### Task 6: Ship

- [ ] Full API suite + logic harness + both xcodebuilds green.
- [ ] Independent review of the branch (focus: Task 5 and Review Focus 1–4).
- [ ] PR, CI green, squash merge.
- [ ] Deploy API + web: `ssh root@134.209.8.62 "cd ~/Nestimer && git pull && docker compose up -d --build"`; confirm `/agent/config` includes `deep_lock_enabled`.
- [ ] Agent: `./push-agent-update.sh 134.209.8.62 3.2`; confirm the child's Mac reports version 3.2 in agent logs.
- [ ] Parent grants Accessibility on the child's Mac; manual checklist from the spec (game, YouTube in Chrome + Safari, Spotify, fn+F-keys, ⌘Tab, ⌘Space, swipe, media keys, TOTP entry, kill agent mid-lock, kill switch off/on while locked, shutdown while locked).
