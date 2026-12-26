import Foundation

extension MenubarIconPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            // NSPopUpButton requires unique titles, including the image-only choices.
            case .outlined: return " "
            case .filled: return " "
            case .colored: return " "
            case .legacyOutlined: return "  "
            case .legacyFilled: return "  "
            case .legacyColored: return "  "
        }
    }
}

enum GesturePreference: CaseIterable, MacroPreference {
    case disabled
    case threeFingerHorizontalSwipe
    case threeFingerVerticalSwipe
    case fourFingerHorizontalSwipe
    case fourFingerVerticalSwipe

    var localizedString: LocalizedString {
        switch self {
            case .disabled: return NSLocalizedString("Disabled", comment: "")
            case .threeFingerHorizontalSwipe: return NSLocalizedString("3-finger Horizontal Swipe", comment: "")
            case .threeFingerVerticalSwipe: return NSLocalizedString("3-finger Vertical Swipe", comment: "")
            case .fourFingerHorizontalSwipe: return NSLocalizedString("4-finger Horizontal Swipe", comment: "")
            case .fourFingerVerticalSwipe: return NSLocalizedString("4-finger Vertical Swipe", comment: "")
        }
    }

    var swipe: GestureTriggerKernel.Swipe? {
        switch self {
        case .disabled: nil
        case .threeFingerHorizontalSwipe: .init(fingers: .three, horizontal: true)
        case .threeFingerVerticalSwipe: .init(fingers: .three, horizontal: false)
        case .fourFingerHorizontalSwipe: .init(fingers: .four, horizontal: true)
        case .fourFingerVerticalSwipe: .init(fingers: .four, horizontal: false)
        }
    }
}

enum LanguagePreference: CaseIterable, MacroPreference {
    case systemDefault
    case indonesian
    case german
    case english
    case spanish
    case french
    case italian
    case dutch
    case polish
    case portugueseBrasil
    case swedish
    case vietnamese
    case turkish
    case russian
    case hebrew
    case arabic
    case thai
    case japanese
    case chineseSimplified
    case chineseTraditional
    case chineseHongKong
    case korean

    private var metadata: (name: String, code: String?) {
        switch self {
        case .systemDefault: (NSLocalizedString("System Default", comment: ""), nil)
        case .indonesian: ("Bahasa Indonesia", "id")
        case .german: ("Deutsch", "de")
        case .english: ("English", "en")
        case .spanish: ("Español", "es")
        case .french: ("Français", "fr")
        case .italian: ("Italiano", "it")
        case .dutch: ("Nederlands", "nl")
        case .polish: ("Polski", "pl")
        case .portugueseBrasil: ("Português (Brasil)", "pt-BR")
        case .swedish: ("Svenska", "sv")
        case .vietnamese: ("Tiếng Việt", "vi")
        case .turkish: ("Türkçe", "tr")
        case .russian: ("Русский", "ru")
        case .hebrew: ("עִבְרִית", "he")
        case .arabic: ("العربية", "ar")
        case .thai: ("ภาษาไทย", "th")
        case .japanese: ("日本語", "ja")
        case .chineseSimplified: ("简体中文", "zh-CN")
        case .chineseTraditional: ("繁體中文", "zh-TW")
        case .chineseHongKong: ("繁體中文 (香港)", "zh-HK")
        case .korean: ("한국어", "ko")
        }
    }

    var localizedString: String { metadata.name }

    // AppKit selects the language bundle at launch.
    func applyToAppleLanguages(in defaults: UserDefaults = .standard) {
        if let code = metadata.code { defaults.set([code], forKey: "AppleLanguages") }
        else { defaults.removeObject(forKey: "AppleLanguages") }
    }
}

extension ShortcutStylePreference: SfSymbolMacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .focusOnRelease: return NSLocalizedString("Focus", comment: "")
            case .doNothingOnRelease: return NSLocalizedString("Hold", comment: "")
            case .searchOnRelease: return NSLocalizedString("Search", comment: "")
        }
    }

    var symbol: Symbols {
        switch self {
            case .focusOnRelease: return .cursorarrowRays
            case .doNothingOnRelease: return .pauseRectangle
            case .searchOnRelease: return .magnifyingglass
        }
    }
}

extension ShowHowPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .show: return NSLocalizedString("Show", comment: "")
            case .showAtTheEnd: return NSLocalizedString("Show at the end", comment: "")
            case .hide: return NSLocalizedString("Hide", comment: "")
        }
    }
}

extension WindowOrderPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .recentlyFocused: return NSLocalizedString("Recently Focused First", comment: "")
            case .recentlyCreated: return NSLocalizedString("Recently Created First", comment: "")
            case .alphabetical: return NSLocalizedString("Alphabetical Order", comment: "")
            case .space: return NSLocalizedString("Space Order", comment: "")
        }
    }
}

extension AppsToShowPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .all: return NSLocalizedString("All apps", comment: "")
            case .active: return NSLocalizedString("Active app", comment: "")
            case .nonActive: return NSLocalizedString("Non-active apps", comment: "")
            case .underCursor: return NSLocalizedString("Windows under the cursor", comment: "")
            case .appUnderCursor: return NSLocalizedString("App under the cursor", comment: "")
        }
    }
}

extension SpacesToShowPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .all: return NSLocalizedString("All Spaces", comment: "")
            case .visible: return NSLocalizedString("Visible Spaces", comment: "")
            case .nonVisible: return NSLocalizedString("Non-visible Spaces", comment: "")
        }
    }
}

extension ScreensToShowPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .all: return NSLocalizedString("All screens", comment: "")
            case .showingAltTab: return NSLocalizedString("Screen showing AltTab", comment: "")
        }
    }
}

enum ShowOnScreenPreference: CaseIterable, MacroPreference {
    case active
    case includingMouse
    case includingMenubar

    var localizedString: LocalizedString {
        switch self {
            case .active: return NSLocalizedString("Active screen", comment: "")
            case .includingMouse: return NSLocalizedString("Screen including mouse", comment: "")
            case .includingMenubar: return NSLocalizedString("Screen including menu bar", comment: "")
        }
    }
}

enum TitleTruncationPreference: CaseIterable, MacroPreference {
    case start
    case middle
    case end

    var localizedString: LocalizedString {
        switch self {
            case .start: return NSLocalizedString("Start", comment: "")
            case .middle: return NSLocalizedString("Middle", comment: "")
            case .end: return NSLocalizedString("End", comment: "")
        }
    }
}

extension GroupAppsPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .mainWindow: return NSLocalizedString("Show one window per app", comment: "")
            case .allWindows: return NSLocalizedString("Show all windows", comment: "")
        }
    }
}

extension GroupTabsPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .singleWindow: return NSLocalizedString("Show single window for all tabs", comment: "")
            case .separateWindows: return NSLocalizedString("Show separate window for each tab", comment: "")
        }
    }
}

enum CursorFollowFocus: CaseIterable, MacroPreference {
    case never
    case always
    case differentScreen

    var localizedString: LocalizedString {
        switch self {
            case .never: return NSLocalizedString("Never", comment: "")
            case .always: return NSLocalizedString("Always", comment: "")
            case .differentScreen: return NSLocalizedString("Only on different screen", comment: "")
        }
    }
}

extension ShowTitlesPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .windowTitle: return NSLocalizedString("Window Title", comment: "")
            case .appName: return NSLocalizedString("Application Name", comment: "")
            case .appNameAndWindowTitle: return NSLocalizedString("Application Name - Window Title", comment: "")
        }
    }
}

extension AppearanceStylePreference: ImageMacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .thumbnails: return NSLocalizedString("Thumbnails", comment: "")
            case .appIcons: return NSLocalizedString("App Icons", comment: "")
            case .titles: return NSLocalizedString("Titles", comment: "")
        }
    }

    var image: WidthHeightImage {
        let width = CGFloat(150)
        let height = width / 1.6
        switch self {
            case .thumbnails: return WidthHeightImage(width: width, height: height, name: "thumbnails")
            case .appIcons: return WidthHeightImage(width: width, height: height, name: "app_icons")
            case .titles: return WidthHeightImage(width: width, height: height, name: "titles")
        }
    }
}

extension AppearanceSizePreference: SfSymbolMacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .small: return NSLocalizedString("Small", comment: "")
            case .medium: return NSLocalizedString("Medium", comment: "")
            case .large: return NSLocalizedString("Large", comment: "")
            case .auto: return NSLocalizedString("Auto", comment: "")
        }
    }

    var symbol: Symbols {
        switch self {
            case .small: return .moonphaseWaningGibbousInverse
            case .medium: return .moonphaseLastQuarterInverse
            case .large: return .moonphaseWaningCrescentInverse
            case .auto: return .sparkles
        }
    }
}

extension AppearanceThemePreference: SfSymbolMacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .light: return NSLocalizedString("Light", comment: "")
            case .dark: return NSLocalizedString("Dark", comment: "")
            case .system: return NSLocalizedString("System", comment: "")
        }
    }

    var symbol: Symbols {
        switch self {
            case .light: return .sunMax
            case .dark: return .moonFill
            case .system: return .laptopcomputer
        }
    }
}

extension UpdatePolicyPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .manual: return NSLocalizedString("Don’t check for updates periodically", comment: "")
            case .autoCheck: return NSLocalizedString("Check for updates periodically", comment: "")
            case .autoInstall: return NSLocalizedString("Auto-install updates periodically", comment: "")
        }
    }
}

extension CrashPolicyPreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .never: return NSLocalizedString("Never send crash reports", comment: "")
            case .ask: return NSLocalizedString("Ask whether to send crash reports", comment: "")
            case .always: return NSLocalizedString("Always send crash reports", comment: "")
        }
    }
}

extension ExceptionHidePreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .none: return NSLocalizedString("Don't hide", comment: "")
            case .always: return NSLocalizedString("Always", comment: "")
            case .whenNoOpenWindow: return NSLocalizedString("When no open window", comment: "")
            case .windowTitleContains: return NSLocalizedString("Window title contains", comment: "")
            case .windowTitleDoesNotContain: return NSLocalizedString("Window title does not contain", comment: "")
        }
    }
}

extension ExceptionIgnorePreference: MacroPreference {
    var localizedString: LocalizedString {
        switch self {
            case .none: return NSLocalizedString("Never", comment: "")
            case .always: return NSLocalizedString("Always", comment: "")
            case .whenFullscreen: return NSLocalizedString("When fullscreen", comment: "")
        }
    }
}

protocol MacroPreference {
    var localizedString: LocalizedString { get }
}

protocol SfSymbolMacroPreference: MacroPreference {
    var symbol: Symbols { get }
}

protocol ImageMacroPreference: MacroPreference {
    var image: WidthHeightImage { get }
}

struct WidthHeightImage {
    var width: CGFloat
    var height: CGFloat
    var name: String

    init(width: CGFloat = 80, height: CGFloat = 50, name: String) {
        self.width = width
        self.height = height
        self.name = name
    }
}

typealias LocalizedString = String
