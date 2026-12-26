import Foundation

struct WindowState: Equatable {
    var isPhantom: Bool
    let isWindowlessApp: Bool
    let isFullscreen: Bool
    let isMinimized: Bool
    var isTabbed: Bool
    var isHeldVisibleForTab = false
    let spaceIds: [UInt64]
    let title: String
}

enum WindowTrackingSource: String {
    case accessibility
    case native
    case attentionCandidate
}
