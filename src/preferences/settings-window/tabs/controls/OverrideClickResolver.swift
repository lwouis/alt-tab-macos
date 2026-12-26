import Foundation

enum OverrideClickDecision: Equatable {
    case skip
    case write(value: String)
}

enum OverrideClickResolver {
    static func decide(newIndex: Int, stored: Lookup<Int>, globalIndex: Int,
                       valueAtIndex: (Int) -> String = String.init) -> OverrideClickDecision {
        guard newIndex >= 0 else { return .skip }
        switch stored {
        case .absent where newIndex == globalIndex: return .skip
        case .present(newIndex): return .skip
        default: return .write(value: valueAtIndex(newIndex))
        }
    }
}

extension AppearanceOverride {
    var indices: Range<Int> {
        switch self {
        case .appearanceStyle: AppearanceStylePreference.allCases.indices
        case .appearanceSize: AppearanceSizePreference.allCases.indices
        case .appearanceTheme: AppearanceThemePreference.allCases.indices
        case .shortcutStyle: ShortcutStylePreference.allCases.indices
        case .previewFocusedWindow: 0..<2
        }
    }

    func decode(_ value: String?) -> Lookup<Int> {
        switch (self, value) {
        case (.previewFocusedWindow, "true"): return .present(1)
        case (.previewFocusedWindow, "false"): return .present(0)
        default:
            guard let value, let index = Int(value), indices.contains(index) else { return .unknown }
            return .present(index)
        }
    }

    func encode(_ index: Int) -> String {
        self == .previewFocusedWindow ? String(index == 1) : String(index)
    }
}
