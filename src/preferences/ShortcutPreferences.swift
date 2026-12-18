// Case order is persisted. In particular, migrated tab grouping uses 0 for one tile and 1 for separate tabs.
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
    static let maxShortcutCount = 9
    static let gestureIndex = maxShortcutCount

    /// Local commands in the order shown in Shortcuts when active.
    static let staticShortcutKeys = [
        "focusWindowShortcut", "previousWindowShortcut", "cancelShortcut", "searchShortcut",
        "closeWindowShortcut", "minDeminWindowShortcut", "toggleFullscreenWindowShortcut", "quitAppShortcut", "hideShowAppShortcut",
    ]

    static func indexToName(_ baseName: String, _ index: Int) -> String {
        return baseName + (index == 0 ? "" : String(index + 1))
    }

    static func nameToIndex(_ name: String) -> Int {
        let digits = String(name.reversed().prefix { $0.isNumber }.reversed())
        guard !digits.isEmpty, let number = Int(digits) else { return 0 }
        return number - 1
    }
}

extension CaseIterable where Self: Equatable {
    var index: Int {
        return Self.allCases.distance(from: Self.allCases.startIndex, to: Self.allCases.firstIndex(of: self)!)
    }
    var indexAsString: String {
        return String(describing: self.index)
    }
}
