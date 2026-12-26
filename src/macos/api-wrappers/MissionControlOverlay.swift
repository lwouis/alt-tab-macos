import CoreGraphics
import Foundation

enum MissionControlOverlay {
    // Surface names require Screen Recording. Owner, layer and bounds are available without it.
    static let windowManagerProcessName = "WindowManager"
    static let exposeShieldLevel = 19
    static let showDesktopOverlayLevel = 18
    static let spacesBarLevel = 14

    enum Surface {
        case shield(CGSize), spacesBar, desktop, other

        init(ownerName: String?, layer: @autoclosure () -> Int?, bounds: @autoclosure () -> CGRect?) {
            guard ownerName == windowManagerProcessName else { self = .other; return }
            switch layer() {
            case exposeShieldLevel:
                guard let frame = bounds(), frame.isUsableWindowFrame else { self = .other; return }
                self = .shield(frame.size)
            case showDesktopOverlayLevel: self = .desktop
            case spacesBarLevel: self = .spacesBar
            default: self = .other
            }
        }
    }

    static func gesture(_ surfaces: some Sequence<Surface>, screenSizes: @autoclosure () -> [CGSize]) -> MissionControlState? {
        var screens: [CGSize]?
        var shield = false
        var spacesBar = false
        var desktop = false
        for surface in surfaces {
            switch surface {
            case .shield(let size):
                // On macOS 27, a 66×82 Stage Manager icon can be at shield level. CG and NSScreen origins differ.
                if screens == nil {
                    screens = screenSizes().filter { $0.width > 0 && $0.height > 0 && $0.width.isFinite && $0.height.isFinite }
                }
                guard let screens, !screens.isEmpty else { return nil }
                shield = shield || screens.contains { size.width >= $0.width && size.height >= $0.height }
            case .spacesBar: spacesBar = true
            case .desktop: desktop = true
            case .other: continue
            }
            if shield && spacesBar { return .showAllWindows }
        }
        if shield { return .showFrontWindows }
        return desktop ? .showDesktop : .inactive
    }
}

enum MissionControlState: String, CaseIterable {
    case showAllWindows = "AXExposeShowAllWindows"
    case showFrontWindows = "AXExposeShowFrontWindows"
    case showDesktop = "AXExposeShowDesktop"
    case inactive = "AXExposeExit"

    var isWindowOverview: Bool { self == .showAllWindows || self == .showFrontWindows }
}

struct MissionControlObservation {
    private var announced = MissionControlState.inactive
    private var observed = MissionControlState.inactive
    private var observedAt = 0.0
    private var revision = UInt64(0)
    private var dirty = true
    private var scheduled = false
    private var episode = UInt64(0)
    var selection: (episode: UInt64, isVisible: Bool) { (episode, state.isWindowOverview) }

    var state: MissionControlState { observed == .inactive ? announced : observed }

    func needsLook(at now: @autoclosure () -> TimeInterval) -> Bool {
        dirty || (observed != .inactive && now() - observedAt > 0.1)
    }

    mutating func surfacesChanged() -> Bool {
        revision &+= 1
        dirty = true
        defer { scheduled = true }
        return !scheduled
    }

    mutating func beginLook(scheduled: Bool = false) -> UInt64 {
        if scheduled { self.scheduled = false }
        dirty = false
        revision &+= 1
        return revision
    }

    struct Change: Equatable {
        enum Source: String { case announced, observed }
        let source: Source
        let state: MissionControlState
        let endedOverview: Bool

        var message: String { "missionControl \(source.rawValue) \(state.rawValue)" }
    }

    mutating func announce(_ event: MissionControlState) -> Change? {
        guard announced != event else { return nil }
        revision &+= 1
        let wasVisible = state.isWindowOverview
        announced = event
        return change(.announced, event, wasVisible)
    }

    mutating func finish(_ stamp: UInt64, _ overlay: MissionControlState?, now: TimeInterval) -> Change? {
        guard revision == stamp else { return nil }
        revision &+= 1
        guard let overlay else {
            dirty = true
            return nil
        }
        observedAt = now
        guard overlay != observed else { return nil }
        let wasVisible = state.isWindowOverview
        observed = overlay
        return change(.observed, overlay, wasVisible)
    }

    private mutating func change(_ source: Change.Source, _ update: MissionControlState, _ wasVisible: Bool) -> Change {
        let visible = state.isWindowOverview
        if visible && !wasVisible { episode += 1 }
        return Change(source: source, state: update, endedOverview: wasVisible && !visible)
    }
}
