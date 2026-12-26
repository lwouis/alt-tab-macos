import Cocoa
import Sparkle

final class UserDefaultsEvents: NSObject {
    private static var observer: UserDefaultsEvents?
    private static var applyingPolicy = false

    static func observe() {
        guard observer == nil else { return }
        let policyObserver = UserDefaultsEvents()
        observer = policyObserver
        UserDefaults.standard.addObserver(policyObserver, forKeyPath: "SUAutomaticallyUpdate", options: [.initial, .new], context: nil)
        UserDefaults.standard.addObserver(policyObserver, forKeyPath: "SUEnableAutomaticChecks", options: [.initial, .new], context: nil)
    }

    override func observeValue(forKeyPath keyPath: String?, of object: Any?, change: [NSKeyValueChangeKey: Any]?, context: UnsafeMutableRawPointer?) {
        deliverOnMain { [weak self] in self?.handleEvent(keyPath) }
    }

    static func applyPreference(_ policy: UpdatePolicyPreference = Preferences.updatePolicy) {
        guard !applyingPolicy, let updater = App.updaterController?.updater else { return }
        applyingPolicy = true
        defer { applyingPolicy = false }
        policy.apply(setChecks: { updater.automaticallyChecksForUpdates = $0 },
                     setDownloads: { updater.automaticallyDownloadsUpdates = $0 })
    }

    private func handleEvent(_ keyPath: String?) {
        guard !Self.applyingPolicy, let updater = App.updaterController?.updater else { return }
        let policy = UpdatePolicyPreference(checks: updater.automaticallyChecksForUpdates, downloads: updater.automaticallyDownloadsUpdates)
        Logger.debug { "\(keyPath ?? "keyPath:nil") updatePolicy:\(policy)" }
        if policy != Preferences.updatePolicy {
            Preferences.set("updatePolicy", policy.indexAsString)
        } else if policy.checks != updater.automaticallyChecksForUpdates {
            // Sparkle’s download checkbox can leave periodic checks switched off.
            Self.applyPreference()
        }
    }
}
