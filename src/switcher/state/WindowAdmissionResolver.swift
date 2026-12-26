import Cocoa

struct PhysicalSurface: Equatable {
    let wid: CGWindowID
    let pid: pid_t
    let bounds: CGRect
    let level: CGWindowLevel
    let parentWid: CGWindowID
    let isVisible: Bool
    // periphery:ignore - read by the synthesized Equatable
    let isMinimized: Bool
    let isFullscreen: Bool
    // periphery:ignore - read by the synthesized Equatable
    let alpha: Float

    init(wid: CGWindowID, pid: pid_t, bounds: CGRect, level: CGWindowLevel, parentWid: CGWindowID = 0,
         isVisible: Bool = true, isMinimized: Bool = false, isFullscreen: Bool = false, alpha: Float = 1) {
        self.wid = wid
        self.pid = pid
        self.bounds = bounds
        self.level = level
        self.parentWid = parentWid
        self.isVisible = isVisible
        self.isMinimized = isMinimized
        self.isFullscreen = isFullscreen
        self.alpha = alpha
    }

    init(_ raw: WsRawWindow) {
        self.init(wid: raw.wid, pid: raw.pid, bounds: raw.bounds,
            level: CGWindowLevel(raw.level), parentWid: raw.parentWid,
            isVisible: WsWindowState.isVisible(raw), isMinimized: WsWindowState.isMinimized(raw),
            isFullscreen: WsWindowState.isFullscreen(raw), alpha: raw.alpha)
    }

    var isSubstantial: Bool {
        bounds.isUsableWindowFrame && bounds.width >= WindowAdmissionResolver.minimumWidth &&
            bounds.height >= WindowAdmissionResolver.minimumHeight
    }
}

struct SemanticReading: Equatable {
    let title: Lookup<String>
    let subrole: Lookup<String>
    let role: Lookup<String>
    let main: Lookup<Bool>

    func atDelivery(_ latest: WindowTitleEvidence?, since revision: UInt64) -> Self {
        guard let latest, latest.revision != revision, latest.read.isKnown else { return self }
        return Self(title: latest.read, subrole: subrole, role: role, main: main)
    }

    func applying(to previous: SemanticSurface?) -> SemanticSurface {
        SemanticSurface(title: title.preserving(previous?.title),
                        subrole: subrole.preserving(previous?.subrole),
                        role: role.preserving(previous?.role),
                        isMain: main.preserving(previous?.isMain))
    }
}

struct SemanticSurface: Equatable {
    let title: String?
    let subrole: String?
    let role: String?
    let isMain: Bool?

    var hasTitle: Bool { !(title ?? "").isEmpty }
    var isWindowRole: Bool { role == kAXWindowRole }
    var mayAttachAfterOrderIn: Bool {
        isWindowRole && isMain != true && subrole != kAXStandardWindowSubrole && subrole != kAXDialogSubrole
    }
}

enum WindowAdmissionEvidence: Equatable {
    case discovery
    case attention
}

enum SwitchDestinationDecision: Equatable {
    enum Destination: String { case exactAttention, conventionalWindow, mainWindow, customWindowRoot }
    enum Representation: String { case attachedSurface, fullscreenChrome }
    enum Pending: String { case awaitingAccessibility, untitledDialog, undersizedCustomSurface, unsupportedSemantics }
    enum Rejection: String { case invalidWindowId, auxiliarySurface, nonWindowRole }

    case destination(Destination)
    case represent(parentWid: CGWindowID, Representation)
    case latent(Pending)
    case reject(Rejection)

    var reason: String {
        switch self {
        case .destination(let cause): cause.rawValue
        case .represent(_, let cause): cause.rawValue
        case .latent(let cause): cause.rawValue
        case .reject(let cause): cause.rawValue
        }
    }

    var isDestination: Bool {
        if case .destination = self { return true }
        return false
    }
}

enum WindowAdmissionResolver {
    static let minimumWidth: CGFloat = 100
    static let minimumHeight: CGFloat = 50
    static let normalLevel: CGWindowLevel = 0

    static func shouldAcquireSemantics(_ physical: PhysicalSurface) -> Bool {
        WindowNumber.isValid(physical.wid) && physical.parentWid == 0 &&
            (physical.level == normalLevel || physical.isSubstantial)
    }

    static func resolve(_ physical: PhysicalSurface, _ semantic: SemanticSurface?,
                        evidence: WindowAdmissionEvidence = .discovery,
                        describedSiblings: [PhysicalSurface] = []) -> SwitchDestinationDecision {
        guard WindowNumber.isValid(physical.wid), physical.parentWid != .max,
              physical.wid != physical.parentWid else { return .reject(.invalidWindowId) }
        guard physical.parentWid == 0 else { return .represent(parentWid: physical.parentWid, .attachedSurface) }
        // Bridge 17.0.2 on macOS 27.3 calls its document a floating layout area, even when
        // minimized. It never sets AXMain and drops AXFocusedWindow on minimization (WL-36).
        if let semantic, semantic.role == kAXLayoutAreaRole, semantic.subrole == kAXFloatingWindowSubrole,
           semantic.hasTitle, physical.level == normalLevel, physical.isSubstantial {
            return .destination(.customWindowRoot)
        }
        if let semantic, isAuxiliary(semantic.subrole) { return .reject(.auxiliarySurface) }
        if evidence == .attention { return attentionDecision(physical, semantic, describedSiblings) }
        guard let semantic else { return .latent(.awaitingAccessibility) }
        guard admissiblePlacement(physical, semantic) else { return .reject(.auxiliarySurface) }
        if semantic.isWindowRole && semantic.isMain == true { return .destination(.mainWindow) }
        if semantic.subrole == kAXStandardWindowSubrole { return .destination(.conventionalWindow) }
        if semantic.subrole == kAXDialogSubrole {
            return semantic.hasTitle ? .destination(.conventionalWindow) : .latent(.untitledDialog)
        }
        if semantic.isWindowRole && semantic.hasTitle && physical.isSubstantial {
            return .destination(.customWindowRoot)
        }
        guard semantic.isWindowRole else { return .reject(.nonWindowRole) }
        guard physical.isSubstantial else { return .latent(.undersizedCustomSurface) }
        return .latent(.unsupportedSemantics)
    }

    private static func isAuxiliary(_ subrole: String?) -> Bool {
        subrole == kAXFloatingWindowSubrole || subrole == "AXSystemDialog"
    }

    // AXMain survives deactivation in Chrome, TextEdit and ChatGPT. QSpace’s replacement desktop can also be main below normal level (#6125).
    private static func admissiblePlacement(_ physical: PhysicalSurface, _ semantic: SemanticSurface?) -> Bool {
        guard physical.level >= normalLevel else { return false }
        return physical.level == normalLevel || physical.isFullscreen || semantic?.isMain == true
    }

    // ChatGPT’s dictation strip takes keyboard focus and reports AXDialog. Emacs 29.4 reports AXTextField for real AXStandardWindow frames.
    private static func attentionDecision(_ physical: PhysicalSurface, _ semantic: SemanticSurface?,
                                          _ describedSiblings: [PhysicalSurface]) -> SwitchDestinationDecision {
        guard admissiblePlacement(physical, semantic) else { return .reject(.auxiliarySurface) }
        if semantic == nil, let owner = fullscreenChromeOwner(physical, describedSiblings) {
            return .represent(parentWid: owner, .fullscreenChrome)
        }
        guard let semantic, semantic.role != nil, !semantic.isWindowRole else { return .destination(.exactAttention) }
        let discovery = resolve(physical, semantic)
        return discovery.isDestination ? discovery : .reject(.nonWindowRole)
    }

    // AppKit hosts fullscreen toolbars outside kAXWindows. Chrome’s toolbar can overlap its document while reporting a different Space mask (#6094).
    private static func fullscreenChromeOwner(_ physical: PhysicalSurface,
                                              _ describedSiblings: [PhysicalSurface]) -> CGWindowID? {
        guard physical.isVisible, physical.bounds.isUsableWindowFrame else { return nil }
        return describedSiblings.first {
            $0.pid == physical.pid && $0.wid != physical.wid && WindowNumber.isValid($0.wid) &&
                $0.isFullscreen && $0.isVisible && $0.bounds.isUsableWindowFrame && $0.bounds != physical.bounds &&
                !$0.bounds.intersection(physical.bounds).isEmpty
        }?.wid
    }
}
