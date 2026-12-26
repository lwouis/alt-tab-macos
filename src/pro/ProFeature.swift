import Foundation

enum ProFeature: Equatable, Hashable {
    case appIconsAndTitlesStyle
    case autoSize
    case searchOnReleaseShortcut
    case extraShortcut(index: Int)
    case searchInSwitcher

    func attemptUse() -> Bool {
        guard !LicenseManager.shared.state.isPending else { return false }
        if LicenseManager.shared.isProAvailable { return true }
        if ProTransitionManager.shared.isFreePassSessionActive { return true }
        switch self {
        case .extraShortcut, .searchInSwitcher:
            return ProTransitionManager.shared.attemptHardGatedFeature(self)
        case .appIconsAndTitlesStyle, .autoSize, .searchOnReleaseShortcut:
            return true
        }
    }
}
