import Cocoa

final class ScreenLockEvents {
    private static let locked = Locked(false)
    static var isScreenLocked: Bool { locked.snapshot }

    static func observe() {
        let dnc = DistributedNotificationCenter.default()
        dnc.addObserver(self, selector: #selector(handleLocked), name: NSNotification.Name("com.apple.screenIsLocked"), object: nil, suspensionBehavior: .deliverImmediately)
        dnc.addObserver(self, selector: #selector(handleUnlocked), name: NSNotification.Name("com.apple.screenIsUnlocked"), object: nil, suspensionBehavior: .deliverImmediately)
        // seed the state in case AltTab (re)starts while already locked, so we don't capture-storm until the first unlock
        if let dict = CGSessionCopyCurrentDictionary() as? [String: Any] {
            locked.snapshot = (dict["CGSSessionScreenIsLocked"] as? Bool) ?? false
            ScreenRecordingPermission.setLocked(locked.snapshot)
        }
    }

    @objc private static func handleLocked() {
        Logger.info { "" }
        locked.snapshot = true
        ScreenRecordingPermission.setLocked(true)
        ProPromptHost.cancelTransientPrompts()
    }

    @objc private static func handleUnlocked() {
        Logger.info { "" }
        PromptActivity.beginSession()
        locked.snapshot = false
        ScreenRecordingPermission.setLocked(false)
        AxObserverRegistry.recoverAll(.unlock)
        // Whatever the OS reported while the screen was dark was measured on apps publishing zero windows;
        // re-enumerate now that they answer again, instead of waiting for the next summon's throttled pass
        // (#6021). Cheap: the same four passes a show already runs, behind the same throttle.
        Applications.manuallyRefreshAllWindows()
        // a locked/idle screen can let macOS disable our event taps (kCGEventTapDisabledByTimeout); re-enable on unlock (#5723)
        SleepWakeEvents.reEnableAllTaps()
    }
}
