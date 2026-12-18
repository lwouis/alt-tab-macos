import Cocoa

/// Holds all state scoped to a single switcher invocation: from when the user
/// first triggers the shortcut to when the panel is dismissed.
///
/// `current` is non-nil iff the switcher panel is conceptually shown to the
/// user. Lifetime is owned by `App.showUiOrCycleSelection` (creates) and
/// `App.hideUi` (destroys).
final class SwitcherSession {
    /// Only main may access the session object. Input taps and capture workers read this
    /// identity without retaining the session or racing its destruction.
    @LockedSnapshot private(set) static var activeId: UUID? = nil
    static var current: SwitcherSession? {
        didSet {
            guard current !== oldValue else { return }
            activeId = current?.previewCaptureId
            ModifierReleaseLog.trackWindowCommands(in: current)
        }
    }
    /// The tap timestamp of the opening shortcut. Carbon can start a new session before
    /// main receives the previous session’s queued modifier changes (#6210).
    var openingPress: DispatchTime?
    /// The physical press whose input or hotkey callback must catch up before release can commit.
    var pendingReleaseKeyDown: UInt64?
    var holdReleaseRecheck: DispatchWorkItem?
    static var isActive: Bool { activeId != nil }
    /// The shortcut index of the currently-active session, or 0 when no session is active.
    /// Used by every per-shortcut effective preference read in `Appearance`, `TileView`, etc.
    static var activeShortcutIndex: Int { current?.shortcutIndex ?? 0 }

    var shortcutIndex: Int = 0 {
        didSet { if oldValue != shortcutIndex && Self.current === self { ModifierReleaseLog.trackWindowCommands(in: self) } }
    }
    let searchDiscovery = SearchDiscoveryPolicy.Opportunity()
    var isFirstSummon: Bool = true
    var forceDoNothingOnRelease: Bool = false {
        didSet { if oldValue != forceDoNothingOnRelease && Self.current === self { ModifierReleaseLog.trackWindowCommands(in: self) } }
    }

    /// `systemUptime` at which the panel's pixels actually reached the screen this summon — set when our own
    /// panel's WindowServer `orderedIn` arrives (WindowServerEvents), which can lag the show's main-thread work
    /// by ~500ms when the WindowServer is busy settling a Space transition. The artificial key-repeat
    /// (`KeyRepeatTimer`) measures its initial-delay grace from here, not from arm time, so a slow show can't
    /// consume the grace and auto-advance the selection before the user has even seen the switcher.
    ///
    /// **Not set today**, and `panelShownAt` exists because of it: order-in is only delivered for wids in the
    /// per-window opt-in set (`WindowServerEvents.wsWindows`), which the panel is not in, and putting it there
    /// would feed our own panel's events into the reducer. Kept as the accurate correction should that change.
    var panelBecameVisibleAt: TimeInterval?
    /// `systemUptime` at which `TilesPanel.show()` ordered the panel front this summon. The anchor for the
    /// key-repeat grace that cannot go missing, where `panelBecameVisibleAt` can and does — without it every
    /// tick fell through to the 1s `missedVisibleSignalBudget` and hold-to-cycle started 1377ms in instead of
    /// the system's 417ms.
    var panelShownAt: TimeInterval?

    lazy var repaints = RepaintCoalescer()
    var gridIsPresented = false
    var catalogueNeedsRefresh = false
    var navigation = SwitcherGridNavigation()
    var responderTarget: String?
    var responderScheduled = false

    struct SelectionPresentation {
        var scrollTarget: String?
        var responderTarget: String?
        var refreshPreview = false
    }
    private(set) var presentation = SelectionPresentation()

    func takePresentation() -> SelectionPresentation {
        let result = presentation
        presentation = SelectionPresentation()
        return result
    }

    enum SelectionSource: Equatable { case keyboard, pointer(selects: Bool), catalogue }

    /// Logical selection is available from the first press, including throughout the display delay.
    /// A trailing presentation reads the latest intent. Pointer navigation never scrolls an edge tile.
    @discardableResult
    func select(index: Int, id: String, from source: SelectionSource) -> Bool {
        let previousHover = hoveredTarget
        let canSelect: Bool
        switch source {
        case .pointer(let selects):
            userPickedSelection = true
            searchDiscovery.lastNavigationAt = ProcessInfo.processInfo.systemUptime
            hoveredIndex = index
            hoveredTarget = id
            canSelect = selects
        case .keyboard:
            clearHover()
            canSelect = true
        case .catalogue:
            canSelect = true
        }
        let moved = canSelect && (selectedTarget != id || selectedIndex != index)
        if moved {
            if source != .catalogue { removalFallback = nil }
            selectedIndex = index
            selectedTarget = id
            presentation.refreshPreview = true
        }
        guard moved || previousHover != hoveredTarget else { return false }
        if source == .keyboard { presentation.scrollTarget = id }
        else if source != .catalogue || presentation.scrollTarget != id { presentation.scrollTarget = nil }
        presentation.responderTarget = id
        return true
    }

    func clearHover() {
        hoveredIndex = nil
        hoveredTarget = nil
    }

    var selectedIndex: Int = 0
    var hoveredIndex: Int?
    var selectedTarget: String? {
        didSet { if oldValue != selectedTarget && Self.current === self { ModifierReleaseLog.updateWindowCommandTarget(selectedTarget) } }
    }
    var expiringWindowCommand: UInt64?
    /// The window `hoveredIndex` MEANS, so the highlight can be re-anchored when the list changes under it.
    /// An index alone survives a structural change as a valid number pointing at a different window: insert
    /// or remove a tile before the hovered one and the hover silently moves to its neighbour, which the
    /// bounds check cannot catch because the index is still in range.
    var hoveredTarget: String?
    /// True once the USER moved the selection themselves (cycled with the shortcut/arrows, or hovered) or
    /// acted on it (`ShortcutActions`), as opposed to it sitting on the default pick untouched. It decides
    /// whether `selectedTarget` is a commitment to
    /// follow or just where the default landed: a user's pick must stay on ITS window however the list
    /// reorders (#5665), while the default must keep tracking the model — the window set is still settling
    /// when the switcher opens, and locking the default onto whatever occupied the slot mid-churn made the
    /// selection trail that window to a nonsense position as the list reordered.
    var userPickedSelection = false
    /// Set by a shortcut action on the selected window; see `SelectionRemovalFallback`. Any selection move
    /// the user makes afterwards supersedes it.
    var removalFallback: SelectionRemovalFallback?

    func performUserSelection(_ update: () -> Void) {
        searchDiscovery.lastNavigationAt = ProcessInfo.processInfo.systemUptime
        userPickedSelection = true
        update()
    }

    /// Every window id the model held when the shortcut was pressed. A window in here is one the user was
    /// already choosing among, so it can never be a "newcomer" the default pick steps over, however its
    /// focus moves afterwards.
    ///
    /// Gaining focus is NOT enough on its own, which cost a live bug: a tab group re-elected its
    /// representative mid-session (one tab of a window handing off to another tab of the SAME window), the
    /// incoming tab was focused and therefore stepped over, and the pick slid one tile further — repeatedly,
    /// so the selection walked away from where the user was aiming. No tile appeared; only which member of
    /// an existing group was drawn changed. Presence at the summon is what tells a genuine newcomer from a
    /// reshuffle of what was already on screen.
    var windowIdsAtSummon = Set<String>()
    /// How many windows were DRAWN when the shortcut was pressed, measured on the first selection pass of the
    /// summon (see `Windows.selectionInputs`). Newcomers only push the default pick along while the list is
    /// longer than this — one that merely took the tile of a window that left it moved nothing.
    var visibleWindowCountAtSummon: Int?
    /// Keeps one-per-app tiles from changing identity while discovery, grouping and search settle.
    var representativeByPid = [pid_t: String]()
    var searchQuery = SearchQuery.empty
    /// Where the pointer was at the press, in Quartz coordinates. The cursor scopes filter against it for the
    /// whole session: read again at a repaint, it would follow the pointer onto the switcher's own tiles.
    let cursorAtSummon = CGEvent(source: nil)?.location
    /// What `Windows.pidUnderCursor` found at `cursorAtSummon`: `nil` until a shortcut scoped to the app
    /// under the cursor first asks, `.some(nil)` when no window was drawn there.
    var pidUnderCursorAtSummon: pid_t??

    /// Full-resolution frames for the Preview panel, fetched just-in-time for the selected window and
    /// its cycling neighbors (`WindowThumbnails.fetchPreviewFrames`, #5861). Living on the session, they
    /// are released wholesale when it ends, so idle RAM only holds thumbnail-scale images. Capped +
    /// least-recently-used-evicted so a long session arrow-keying through many windows stays bounded.
    private static let maxPreviewFrames = 10
    /// A preview capture can outlive dismissal. Its identifier does not retain the old session or its images.
    let previewCaptureId = UUID()
    /// Only this selection can open a missing preview when its image or keyboard focus arrives.
    var pendingPreviewId: CGWindowID?
    /// each frame with the area its capture covered (`Window.capturedArea`)
    private var previewFrames = [CGWindowID: (contents: CALayerContents, area: CGRect?)]()
    private var previewFramesLru = [CGWindowID]() // most recently used last

    func hasPreviewFrame(_ wid: CGWindowID) -> Bool { previewFrames[wid] != nil }

    func previewFrame(_ wid: CGWindowID) -> (contents: CALayerContents, area: CGRect?)? {
        guard let frame = previewFrames[wid] else { return nil }
        previewFramesLru.removeAll { $0 == wid }
        previewFramesLru.append(wid)
        return frame
    }

    func storePreviewFrame(_ wid: CGWindowID, _ frame: CALayerContents, _ area: CGRect?) {
        previewFrames[wid] = (frame, area)
        previewFramesLru.removeAll { $0 == wid }
        previewFramesLru.append(wid)
        if previewFramesLru.count > Self.maxPreviewFrames {
            previewFrames.removeValue(forKey: previewFramesLru.removeFirst())
        }
    }
}

/// Horizontal bounds from the last complete layout. Navigation can identify a neighbour even if its
/// recycled view has moved to another index since that frame.
struct SwitcherGridNavigation {
    struct Cell {
        let id: String
        let minX: CGFloat
        let maxX: CGFloat
    }
    var rows = [[Cell]]()
    var middleX: CGFloat = 0
    var leftToRight = true

    func neighbour(of id: String, row: Int, step: Int, allowWrap: Bool) -> String? {
        guard rows.indices.contains(row), let origin = rows[row].first(where: { $0.id == id }) else { return nil }
        let next = row + step
        guard allowWrap || rows.indices.contains(next) else { return nil }
        let cells = rows[(next + rows.count) % rows.count]
        let x = (origin.minX + origin.maxX) / 2
        let left = x < middleX
        let leading = leftToRight == left
        if leading { return (cells.first { left ? $0.maxX > x : $0.minX < x } ?? cells.last)?.id }
        return (cells.last { left ? $0.maxX > x : $0.minX < x } ?? cells.first)?.id
    }
}
