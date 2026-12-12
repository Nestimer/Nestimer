import AppKit

/// Kiosk presentation while locked: no Dock, menu bar, ⌘Tab, Force Quit or app hiding.
/// Shutdown/restart/logout are deliberately left possible (see the deep lock design):
/// `DeepLock.powerOff()` resumes frozen apps so they can quit.
///
/// The agent is `LSUIElement` (accessory); presentation options only apply to the active
/// regular app, so it becomes regular for the duration of the lock.
enum KioskMode {
    private(set) static var isActive = false

    static func enter() {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
        NSApp.presentationOptions = [
            .hideDock, .hideMenuBar,
            .disableProcessSwitching, .disableForceQuit,
            .disableHideApplication, .disableAppleMenu,
        ]
        isActive = true
        NSLog("[NesTimerAgent] KioskMode: entered (options \(NSApp.presentationOptions.rawValue))")
    }

    static func exit() {
        guard isActive else { return }
        NSApp.presentationOptions = []
        NSApp.setActivationPolicy(.accessory)
        isActive = false
        NSLog("[NesTimerAgent] KioskMode: exited")
    }
}
