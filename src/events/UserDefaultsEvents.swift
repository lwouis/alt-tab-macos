import Cocoa
import Sparkle

enum UserDefaultsEvents {
    private static var observer: UpdatePolicyObservation?
    private static var applyingPolicy = false

    static func observe() {
        guard observer == nil, let updater = App.updaterController?.updater else { return }
        observer = UpdatePolicyObservation(updater, checks: \.automaticallyChecksForUpdates,
                                           downloads: \.automaticallyDownloadsUpdates, didChange: readPolicy)
        readPolicy()
    }

    static func applyPreference(_ policy: UpdatePolicyPreference = Preferences.updatePolicy) {
        guard !applyingPolicy, let updater = App.updaterController?.updater else { return }
        applyingPolicy = true
        defer { applyingPolicy = false }
        policy.apply(setChecks: { updater.automaticallyChecksForUpdates = $0 },
                     setDownloads: { updater.automaticallyDownloadsUpdates = $0 })
    }

    private static func readPolicy() {
        guard !applyingPolicy, let updater = App.updaterController?.updater else { return }
        let policy = UpdatePolicyPreference(checks: updater.automaticallyChecksForUpdates, downloads: updater.automaticallyDownloadsUpdates)
        Logger.debug { "Sparkle updatePolicy:\(policy)" }
        if policy != Preferences.updatePolicy {
            Preferences.set("updatePolicy", policy.indexAsString)
        } else if policy.checks != updater.automaticallyChecksForUpdates {
            // Sparkle’s download checkbox can leave periodic checks switched off.
            applyPreference()
        }
    }
}
