import Cocoa

/// WindowServer-owned facts about one painted surface. A surface is not necessarily something the switcher
/// should offer: sheets, children, panels and menus are surfaces too.
struct PhysicalSurface: Equatable {
    let wid: CGWindowID
    // periphery:ignore - read by the synthesized Equatable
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
        bounds.width >= WindowAdmissionResolver.minimumWidth &&
            bounds.height >= WindowAdmissionResolver.minimumHeight
    }
}

/// Accessibility-owned meaning for a physical surface. Nil fields are evidence too: broken/custom toolkits
/// often expose a real AXWindow root while omitting the conventional subrole.
struct SemanticSurface: Equatable {
    let title: String?
    let subrole: String?
    let role: String?
    let isMain: Bool?

    var hasTitle: Bool { !(title ?? "").isEmpty }
    var isWindowRole: Bool { role == kAXWindowRole }
}

enum WindowAdmissionEvidence: Equatable {
    case discovery
    case attention
}

enum WindowAdmissionReason: String, Equatable {
    case invalidWindowId
    case attachedSurface
    case fullscreenChrome
    case exactAttention
    case awaitingAccessibility
    case conventionalWindow
    case mainWindow
    case customWindowRoot
    case auxiliarySurface
    case untitledDialog
    case undersizedCustomSurface
    case nonWindowRole
    case unsupportedSemantics
}

/// The user-facing result is deliberately richer than a Boolean. A painted surface may itself be a switch
/// destination, represent another destination, need more evidence, or be known not to be one.
enum SwitchDestinationDecision: Equatable {
    case destination(WindowAdmissionReason)
    case represent(parentWid: CGWindowID, WindowAdmissionReason)
    case latent(WindowAdmissionReason)
    case reject(WindowAdmissionReason)

    var reason: WindowAdmissionReason {
        switch self {
        case let .destination(reason), let .represent(_, reason), let .latent(reason), let .reject(reason):
            return reason
        }
    }

    var isDestination: Bool {
        if case .destination = self { return true }
        return false
    }
}

/// Resolves physical, semantic and behavioral evidence into a switch destination. Rules are ordered by
/// authority rather than scored: exact relationships beat behavioral evidence, which beats conventions,
/// which beat coarse size/level priors.
enum WindowAdmissionResolver {
    static let minimumWidth: CGFloat = 100
    static let minimumHeight: CGFloat = 50
    static let normalLevel: CGWindowLevel = 0

    /// Root surfaces whose level or size warrants discovery. Callers can also observe them for physical
    /// changes, and exact attention bypasses this size check.
    static func shouldAcquireSemantics(_ physical: PhysicalSurface) -> Bool {
        physical.wid != 0 && physical.parentWid == 0 &&
            (physical.level == normalLevel || physical.isSubstantial)
    }

    static func resolve(_ physical: PhysicalSurface, _ semantic: SemanticSurface?,
                        evidence: WindowAdmissionEvidence = .discovery,
                        describedSiblings: [PhysicalSurface] = []) -> SwitchDestinationDecision {
        guard physical.wid != 0 else { return .reject(.invalidWindowId) }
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

    /// **Above the ordinary window level, a subrole is not authority; `kAXMain` is.** A surface an app places
    /// over its own document windows is a HUD, a panel, an overlay or a presentation, and only the last of
    /// those is somewhere to switch to. AppKit reserves `kAXMain` for the one window an app would restore the
    /// user to, and it survives the app going to the background (measured across Chrome, TextEdit and
    /// ChatGPT, all reporting `AXMain` true for a background window), so it is a fact about the surface
    /// rather than about who is in front.
    ///
    /// The subrole cannot do this job. ChatGPT's dictation strip is a 720x84 bar at level 3 that Chromium
    /// describes as a titled `AXDialog`, and its floating sidebar as `AXStandardWindow`; the same two
    /// subroles name the ordinary windows of every AppKit app. Gating them by placement is what separates
    /// them, and it is why this is one rule over every subrole instead of a list of the ones caught so far
    /// (#5565).
    ///
    /// Covering the screen is the other positive vouch: a fullscreen surface is where the user already is,
    /// whatever level the WindowServer parks it at.
    ///
    /// **Below the ordinary level, nothing vouches.** That is the desktop's layer: the wallpaper and the
    /// desktop icons. QSpace Pro 7.0.4 draws its own desktop there, a screen-sized `AXWindow` with subrole
    /// `AXUnknown` and no title at the desktop level, and once an icon on it is selected and no other
    /// QSpace window is open, AppKit makes it the app's main window: `AXMain` true (measured on macOS 27,
    /// #6125). A replacement desktop is not somewhere to switch to.
    private static func admissiblePlacement(_ physical: PhysicalSurface, _ semantic: SemanticSurface?) -> Bool {
        guard physical.level >= normalLevel else { return false }
        return physical.level == normalLevel || physical.isFullscreen || semantic?.isMain == true
    }

    /// **Exact attention fills a silence; it does not overrule an answer.** Both channels that reach here read
    /// `kAXFocusedWindow`, the app's own focus notification and the activation read, and that attribute names
    /// floating panels and borderless HUDs where `kAXMain` names neither, measured across ~100 installed apps
    /// in #5983. So attention is evidence about where focus went, never about what the surface IS.
    ///
    /// Which is why `admissiblePlacement` binds here too, and it is the whole reason the gate holds. An app
    /// that key-focuses its own HUD reaches attention exactly as a real window does — ChatGPT's dictation
    /// strip takes focus the moment it appears — so a placement rule that discovery applied and attention did
    /// not would only delay the surface by one focus event.
    ///
    /// What attention does buy is the benefit of the doubt on meaning. A non-window role still needs
    /// independent evidence from discovery. A role it FAILED to read is not that refusal — a
    /// nil role is the absence of an answer, and reading absence as a verdict is the mistake
    /// `WindowElementAcquisition` exists to prevent.
    ///
    /// Attention never refuses what discovery admits. Emacs 29.4 (emacsformacosx.com) reports its frames as
    /// role `AXTextField`, subrole `AXStandardWindow`, and discovery accepts them on the subrole
    /// (`testExactAttentionKeepsAStandardWindowWithATextFieldRole`).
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

    /// **A fullscreen window's toolbar is a window of its own, and accessibility does not list it.** AppKit
    /// hosts the toolbar of a fullscreen window in a separate `NSToolbarFullScreenWindow` at the top of the
    /// screen, overlapping the content window, absent from `kAXWindows` (measured on Terminal and TextEdit).
    /// Chrome's fullscreen toolbar has the same shape: a level-0, parentless 2560x158 strip at y=0 over its
    /// 2560x1318 content window at y=122, which accessibility could not describe, and which attention named
    /// (#6094). Admitted on attention, it showed as a second Chrome tile until the acquisition sweep gave up
    /// on it.
    ///
    /// It is recognized by where it sits: ordered in, overlapping a described fullscreen window of the same
    /// app that is on a Space a display is showing. Its own Space type is not asked for: a surface ordered in
    /// over a shown fullscreen window can only be on that Space, and a window AppKit lets onto a fullscreen
    /// Space reads mask 0x40 there, not the 0x20 its fullscreen window does (measured on the QA rig's strip,
    /// macOS 27). A native tab of that window shares its frame exactly, and a window beside it in Split View
    /// does not overlap it, so neither is taken for its toolbar.
    private static func fullscreenChromeOwner(_ physical: PhysicalSurface,
                                              _ describedSiblings: [PhysicalSurface]) -> CGWindowID? {
        guard physical.isVisible else { return nil }
        return describedSiblings.first {
            $0.wid != physical.wid && $0.isFullscreen && $0.isVisible && $0.bounds != physical.bounds &&
                !$0.bounds.intersection(physical.bounds).isEmpty
        }?.wid
    }
}
