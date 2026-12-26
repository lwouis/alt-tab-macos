import Foundation

enum ShortcutStylePreference: CaseIterable {
    case focusOnRelease
    case doNothingOnRelease
    case searchOnRelease
}

enum AppearanceStylePreference: String, CaseIterable {
    case thumbnails
    case appIcons = "app-icons"
    case titles

    var artwork: String { "settings-" + rawValue }
}

enum ShowTitlesPreference: String, CaseIterable {
    case windowTitle = "windows"
    case appName = "applications"
    case appNameAndWindowTitle = "applications-windows"
}

enum AppearanceDetail: String, CaseIterable {
    case hideStatusIcons, hideSpaceNumberLabels, hideColoredCircles

    private var illustration: String {
        switch self {
        case .hideStatusIcons: "status-icons"
        case .hideSpaceNumberLabels: "space-number-labels"
        case .hideColoredCircles: "colored-circles"
        }
    }

    func artwork(in style: AppearanceStylePreference, hidden: Bool) -> String? {
        switch (style, self) {
        case (.appIcons, _), (.titles, .hideColoredCircles): return nil
        case (.thumbnails, _), (.titles, _): return style.artwork + (hidden ? "-hide-" : "-show-") + illustration
        }
    }
}

extension ShowTitlesPreference {
    func artwork(in style: AppearanceStylePreference) -> String { style.artwork + "-show-running-" + rawValue }
}

enum AppearanceSizePreference: CaseIterable {
    case small
    case medium
    case large
    case auto
}

enum AppearanceThemePreference: CaseIterable {
    case light
    case dark
    case system
}

enum ShowHowPreference: CaseIterable {
    case show
    case hide
    case showAtTheEnd
}

enum WindowOrderPreference: CaseIterable {
    case recentlyFocused
    case recentlyCreated
    case alphabetical
    case space
}

enum AppsToShowPreference: CaseIterable {
    case all
    case active
    case nonActive
    case underCursor
    case appUnderCursor
}

enum SpacesToShowPreference: CaseIterable {
    case all
    case visible
    case nonVisible
}

enum ScreensToShowPreference: CaseIterable {
    case all
    case showingAltTab
}

enum GroupAppsPreference: CaseIterable {
    case mainWindow
    case allWindows
}

enum GroupTabsPreference: CaseIterable {
    case singleWindow
    case separateWindows
}

extension Preferences {
    static let minShortcutCount = 1
    static let maxShortcutCount = ShortcutSlot.allCases.count
    static let gestureIndex = maxShortcutCount

    static let staticShortcutKeys = LocalShortcut.allCases.map(\.rawValue)
}

enum LocalShortcut: String, CaseIterable {
    case focusWindowShortcut, previousWindowShortcut, cancelShortcut, searchShortcut
    case closeWindowShortcut, minDeminWindowShortcut, toggleFullscreenWindowShortcut, quitAppShortcut, hideShowAppShortcut
}

extension CaseIterable where Self: Equatable {
    var index: Int {
        return Self.allCases.distance(from: Self.allCases.startIndex, to: Self.allCases.firstIndex(of: self)!)
    }
    var indexAsString: String {
        return String(describing: self.index)
    }
}

enum ShortcutSlot: Int, CaseIterable {
    case first, second, third, fourth, fifth, sixth, seventh, eighth, ninth

    enum Binding: String, CaseIterable {
        case holdShortcut, nextWindowShortcut
    }

    var profile: SwitcherProfile { .keyboard(self) }

    func key(_ binding: Binding) -> String { profile.key(binding.rawValue) }

    static let bindings = Dictionary(uniqueKeysWithValues: allCases.flatMap { slot in
        Binding.allCases.map { (slot.key($0), slot) }
    })

    func reset(in defaults: UserDefaults) {
        for binding in Binding.allCases { defaults.removeObject(forKey: key(binding)) }
        for filter in ShortcutFilter.allCases { defaults.removeObject(forKey: filter.key(rawValue)) }
        for field in AppearanceOverride.allCases { defaults.removeObject(forKey: field.key(rawValue)) }
    }

    func remove(from count: Int, defaults: UserDefaults, stored: [String: Any]) -> Self? {
        guard count > 1, let last = Self(rawValue: count - 1), rawValue < count else { return nil }
        for index in rawValue..<last.rawValue {
            let from = Self.allCases[index + 1]
            let to = Self.allCases[index]
            for binding in Binding.allCases {
                defaults.set(defaults.object(forKey: from.key(binding)), forKey: to.key(binding))
            }
            for filter in ShortcutFilter.allCases {
                let key = filter.key(from.rawValue)
                let value = filter == .appsToShow ? defaults.object(forKey: key) : stored[key]
                defaults.set(value, forKey: filter.key(to.rawValue))
            }
            for field in AppearanceOverride.allCases {
                defaults.set(stored[field.key(from.rawValue)], forKey: field.key(to.rawValue))
            }
        }
        last.reset(in: defaults)
        return Self(rawValue: min(rawValue, count - 2))
    }
}

enum SwitcherProfile: Equatable, CaseIterable {
    case keyboard(ShortcutSlot)
    case gesture

    static let allCases = ShortcutSlot.allCases.map(Self.keyboard) + [.gesture]

    var slot: ShortcutSlot? {
        guard case .keyboard(let slot) = self else { return nil }
        return slot
    }

    var index: Int {
        switch self {
        case .keyboard(let slot): slot.rawValue
        case .gesture: ShortcutSlot.allCases.count
        }
    }

    init?(_ index: Int) {
        guard Self.allCases.indices.contains(index) else { return nil }
        self = Self.allCases[index]
    }

    func key(_ base: String) -> String {
        self == .keyboard(.first) ? base : base + String(index + 1)
    }
}

enum ShortcutFilter: String, CaseIterable {
    case appsToShow, spacesToShow, screensToShow, showMinimizedWindows, showHiddenWindows
    case showFullscreenWindows, showWindowlessApps, windowOrder, showAppsOrWindows, showTabsAsWindows

    func key(_ index: Int) -> String { SwitcherProfile(index)?.key(rawValue) ?? rawValue }

    static let groupingKeys = Set(SwitcherProfile.allCases.flatMap {
        [showAppsOrWindows.key($0.index), showTabsAsWindows.key($0.index)]
    })
}

enum AppearanceOverride: String, CaseIterable {
    case appearanceStyle, appearanceSize, appearanceTheme, shortcutStyle, previewFocusedWindow

    func key(_ index: Int) -> String {
        (SwitcherProfile(index) ?? .keyboard(.first)).key(rawValue + "Override")
    }

    static let keys = Set(SwitcherProfile.allCases.flatMap { profile in allCases.map { $0.key(profile.index) } })
}
