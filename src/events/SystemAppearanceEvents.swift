import Cocoa

class SystemAppearanceEvents {
    static func observe() {
        DistributedNotificationCenter.default.addObserver(self, selector: #selector(handleEvent), name: NSNotification.Name("AppleInterfaceThemeChangedNotification"), object: nil)
    }

    @objc private static func handleEvent(_ notification: Notification) {
        Logger.debug { notification.name.rawValue }
        Logger.info { UserDefaults.standard.string(forKey: "AppleInterfaceStyle") ?? "Light" }
        DispatchQueue.main.async {
            App.resetPreferencesDependentComponents(appearanceChanged: true)
        }
    }
}
