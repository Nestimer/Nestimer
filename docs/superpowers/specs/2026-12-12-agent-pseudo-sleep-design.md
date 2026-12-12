# macOS agent: "pseudo-sleep" while locked

Date: 2026-12-12 · Status: awaiting approval

## Why

When the agent locks the screen, the Mac keeps working behind the lock window.
The child leaves a game running, YouTube keeps playing, and he presses
system key combos (fn+F-keys, Mission Control, Launchpad, ⌘Tab, media keys)
that reach macOS past the lock window. The child actively probes bypasses
(see threat model), so the fix has to cover *anything* running, not a list.

Goal: while locked, the Mac should behave as if asleep. Nothing the child
opened makes progress, makes sound, or reacts to keys. The only thing that
works is typing a TOTP code into the lock screen. On unlock everything
resumes where it was.

## Today

`Services/MediaController.swift` on lock: MediaRemote pause, mute with
CoreAudio listeners that re-mute, `SIGSTOP` of ~30 hard-coded bundle IDs
(browsers, media players, Telegram/Discord/Zoom), and an app-launch observer
that freezes new launches from that list. `init()` `SIGCONT`s those bundle IDs
as crash recovery. Called from `PolicyEnforcer.transitionToLocked/Unlocked`.

Gaps: games and any app outside the list keep running; no keyboard
interception at all; only the main PID is stopped (helper/child processes,
e.g. `java` under a game launcher, are not).

## Goals

1. **Freeze everything the user opened**, not a list.
2. **Kiosk mode** while locked: no Dock, menu bar, ⌘Tab, Force Quit, logout.
3. **Swallow system keys** while locked: only what the TOTP field needs
   gets through.
4. Everything resumes on unlock, also after an agent crash/kill mid-lock.

## Non-goals

- Real system sleep (`pmset sleepnow`): any key wakes it and the agent can't
  sync while asleep, so a remote unlock wouldn't arrive. Rejected.
- A per-app exceptions list. Scheduled activities (lessons etc.) already
  unlock the Mac completely, which covers "don't freeze Zoom during a lesson".
- Blocking the power button, Touch ID, or hardware keys the OS handles below
  the event-tap layer.
- Reporting keyboard-guard status to the dashboard (later, if needed).

## Anti-goals (failure even if it "works")

- Freezing a process the system needs (WindowServer, loginwindow, Dock,
  SystemUIServer, ControlCenter, our agent): this can hang the session.
- Leaving apps frozen after unlock or after an agent restart.
- Breaking TOTP entry on the lock screen.
- Freezing the developer's own Mac in Debug builds.

## Approaches considered

- **A. Pseudo-sleep (chosen):** freeze all user apps + kiosk presentation
  options + global key event tap. Covers every app; needs the Accessibility
  permission once (granted by the parent with an admin password; survives
  updates because builds are Developer ID signed and notarized).
- B. Real sleep: rejected, see non-goals.
- C. Extend the bundle-ID list with games: cheap, but the child finds an
  app outside the list in days.

## Design

### 1. Freeze all user apps (`MediaController` → rename to `LockFreezer`)

On lock:
- Targets = every `NSRunningApplication` with `activationPolicy == .regular`,
  owned by the current user, **except** an allowlist: our own PID, Finder
  (`com.apple.finder`), `com.apple.loginwindow`, `com.apple.dock`,
  `com.apple.systemuiserver`, `com.apple.controlcenter`,
  `com.apple.notificationcenterui`, `com.apple.WindowManager`.
- For each target, `SIGSTOP` the app's PID and all its descendants
  (walk the process tree via `proc_listchildpids` / `sysctl KERN_PROC`;
  only processes with the same UID). Descendants first is not required;
  stop parent, then children.
- WebKit helpers are launched by launchd, not as children of Safari, so the
  tree walk misses them (Safari YouTube video would keep running). Also
  freeze every same-UID process whose name starts with `com.apple.WebKit.`
  (WebContent, GPU, Networking). *(Builder's call; no private
  responsibility API.)*
- Keep the existing hard-coded list *in addition*, so `.accessory` media
  apps that are on it still get frozen.
- The app-launch observer freezes any newly launched regular app (and its
  descendants) while locked, not only listed ones.
- Keep: MediaRemote pause, mute + re-mute listeners.

On unlock: `SIGCONT` every PID we stopped, then restore audio, as today.

**Crash safety:** persist the set of stopped PIDs (with each process's start
time to guard against PID reuse) to
`~/Library/Application Support/NesTimerAgent/frozen-pids.json`, written
before the first `SIGSTOP` and updated as PIDs are added. On agent start, if
the file exists: `SIGCONT` each PID whose start time still matches, then
delete the file. Keep the existing bundle-ID `SIGCONT` sweep too. If the agent
restarts while the policy is still "locked", the next evaluation simply
freezes again.

### 2. Kiosk presentation options (`LockScreenWindow`)

On `show`: set `NSApp.presentationOptions` to `.hideDock`, `.hideMenuBar`,
`.disableProcessSwitching`, `.disableForceQuit`,
`.disableHideApplication`, `.disableAppleMenu`.

**Shutdown/restart/logout stay possible** (power button dialog). A Mac that
is off is not a bypass, and the agent re-locks after boot/login. Frozen apps
would stall shutdown, so on `NSWorkspace.willPowerOffNotification` the
freezer `SIGCONT`s everything (and stops freezing new launches) so apps can
quit. *(Builder's call; `.disableSessionTermination` deliberately dropped.)*
On `hide`: restore `[]`. Must be applied after `NSApp.activate`. The agent is
`LSUIElement`; if options don't take effect for an accessory app while
active, temporarily switch `NSApp.setActivationPolicy(.regular)`
during the lock and back to `.accessory` on unlock (verify on a real Mac).
No permission needed.

### 3. Keyboard guard (`KeyboardGuard`, new)

A session-level `CGEvent` tap (`.cgSessionEventTap`, `.headInsertEventTap`,
`.defaultTap`) enabled only while locked. Event mask: `keyDown`, `keyUp`,
`flagsChanged`, `NX_SYSDEFINED` (14: media, brightness, volume, Mission
Control/Launchpad keys), and trackpad gesture events (29 gesture, 30
magnify, 31 swipe, 18 rotate, 19 begin, 20 end, 22 smart magnify, if the
mask accepts them).

Rule: **pass** a key event only if it has no ⌘/⌃/⌥/fn modifiers and its
keycode is a digit (top row or keypad), Delete/Backspace, Return/Enter or
Escape. **Drop** everything else: all F-keys, every modified combo (⌘Space,
⌘Tab, ⌃↑, fn+…), all `NX_SYSDEFINED` events, all gestures.
`flagsChanged` passes (harmless alone, and the field needs no modifiers).

If the tap is disabled by timeout (`tapDisabledByTimeout`/`ByUserInput`),
re-enable it in the callback.

Permission: on launch call `AXIsProcessTrustedWithOptions` with the prompt
once. Without permission the tap can't be created: lock still works with
freeze + kiosk; log it and show "Keyboard guard: needs Accessibility" in the
menu bar menu. Re-check every lock.

### 4. Debug / dev mode

In `#if DEBUG` / dev mode, freeze-all and keyboard guard run as **dry run**:
log the PIDs/events they would freeze/drop, change nothing. Kiosk options are
skipped (dev lock is meant to be Cmd+Tab-able). The existing list-based freeze
keeps its current dev behavior.

### 5. Remote kill switch (parent decided: yes)

The child's Mac is the test machine and this change can wedge a session, so
the parent can turn pseudo-sleep off from the web dashboard without shipping
a new agent.

- API: new `devices.deep_lock_enabled` boolean, `NOT NULL DEFAULT TRUE`,
  added in `init_db()` via `_add_column_if_missing`. Exposed in `DeviceOut`,
  settable via `DeviceUpdate`, and sent to the agent in `AgentConfig`
  (`deep_lock_enabled: bool = True`). Other agents (iOS, Android) ignore it.
- Web dashboard: a toggle on `DeviceDetailPage` next to Downtime/Screen Time,
  "Deep lock: freeze apps and block system keys while locked", shown for
  macOS devices. Parent App untouched for now.
- Agent: reads the flag on every sync (missing → `true`). When `false`, the
  lock falls back to today's behavior exactly (mute + list-based freeze, no
  kiosk, no keyboard guard). If it flips to `false` while locked, the agent
  immediately unfreezes non-list apps, drops kiosk options and the event tap,
  keeping the lock window. The locked sync interval is 5s, so it takes effect
  within ~5s as long as the agent's process still runs.

## Testing

- Logic tests (`NesTimerAgentTests/run-logic-tests.sh`, CI): target
  selection (allowlist, activation policy, own PID), key pass/drop rule
  per keycode + modifier combo, frozen-PID file round trip and PID-reuse
  guard. Make these pure functions so they test without AppKit side effects.
- API tests: column default, `DeviceUpdate` round trip, flag in `/agent/config`.
- Manual on the child's Mac (the parent's decision; no separate test Mac)
  with the Release build, kill switch at hand: game (Minecraft/Roblox),
  YouTube in Chrome, Spotify, fn+F-keys, ⌘Tab, ⌘Space, Mission Control
  swipe, media keys, TOTP entry; kill the agent mid-lock and confirm the
  watchdog-restarted agent unfreezes or re-freezes correctly.

## Rollout

Ship via `./push-agent-update.sh` (new MARKETING_VERSION). After the update,
the parent grants Accessibility once on the child's Mac
(System Settings → Privacy & Security → Accessibility → NesTimerAgent).

## Left to the builder

Exact file split, how to enumerate descendants, logging format, menu text.
