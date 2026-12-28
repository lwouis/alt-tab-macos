import Cocoa
import Sparkle

class SparkleDelegate: NSObject, SPUUpdaterDelegate {
    enum UpdateCheckResult {
        case updateAvailable(SUAppcastItem)
        case upToDate
        case unavailable
    }

    var cachedResult: UpdateCheckResult?
    var onNextCheckCompletion: ((UpdateCheckResult) -> Void)?

    func feedURLString(for updater: SPUUpdater) -> String? {
        return Endpoints.appcastUrl
    }

    // The trial day groups updates with purchases without disclosing a stable start date.
    func feedParameters(for updater: SPUUpdater, sendingSystemProfile sendingProfile: Bool) -> [[String: String]] {
        let v = ProcessInfo.processInfo.operatingSystemVersion
        let day = LicenseManager.shared.trialDay.map { [["key": "day", "value": String($0)]] } ?? []
        return [
            ["key": "version", "value": App.version],
            ["key": "macos", "value": "\(v.majorVersion).\(v.minorVersion).\(v.patchVersion)"],
            ["key": "arch", "value": Sysctl.run("hw.machine")],
            ["key": "lang", "value": Locale.preferredLanguages.first ?? "unknown"],
            ["key": "tier", "value": LicenseManager.shared.state.appcastTier],
        ] + day
    }

    func updater(_ updater: SPUUpdater, didFinishLoading appcast: SUAppcast) {
        // Sparkle can offer a recovery update after prolonged validation failures.
        // An unverified feed must neither replace nor withdraw a trusted schedule.
        guard appcast.signingValidationStatus == .succeeded else { return }
        let announcement = appcast.items.first?.propertiesDictionary["altTabAnnouncement"] as? String
        DispatchQueue.main.async { AnnouncementDelivery.appcast(announcement) }
    }

    func updater(_ updater: SPUUpdater, didFindValidUpdate item: SUAppcastItem) {
        store(.updateAvailable(item))
    }

    func updaterDidNotFindUpdate(_ updater: SPUUpdater) {
        store(.upToDate)
    }

    private func store(_ result: UpdateCheckResult) {
        cachedResult = result
        let cb = onNextCheckCompletion
        onNextCheckCompletion = nil
        cb?(result)
    }
}
