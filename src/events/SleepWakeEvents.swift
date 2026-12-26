import Cocoa

class SleepWakeEvents {
    static func observe() {
        // system sleep/wake and display sleep/wake both suspend our event taps long enough for macOS to
        // disable them with kCGEventTapDisabledByTimeout; we re-enable them on resume (#5723)
        let nc = NSWorkspace.shared.notificationCenter
        nc.addObserver(self, selector: #selector(handleWake), name: NSWorkspace.didWakeNotification, object: nil)
        nc.addObserver(self, selector: #selector(handleWake), name: NSWorkspace.screensDidWakeNotification, object: nil)
    }

    // periphery:ignore:parameters notification - NotificationCenter selector signature
    @objc private static func handleWake(_ notification: Notification) {
        Logger.info { "" }
        reEnableAllTaps()
        DispatchQueue.main.asyncAfter(deadline: .now() + 3) { reEnableAllTaps() }
        AxObserverRegistry.recoverAll(.wake)
        // On macOS 26, waking renumbered a Space on the same display from 5253 to 5257 (#6021).
        Applications.manuallyRefreshAllWindows()
        DispatchQueue.main.async { LicenseManager.shared.retryUnavailableLicense() }
    }

    static func reEnableAllTaps() {
        TrackpadEvents.reEnableTapIfNeeded()
        ScrollwheelEvents.reEnableTapIfNeeded()
        KeyboardEvents.reEnableTapIfNeeded()
        CursorEvents.reEnableTapIfNeeded()
        WindowAttentionEvents.reEnableTapIfNeeded()
    }
}
