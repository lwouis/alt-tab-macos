import Cocoa

struct WindowArrival {
    private(set) static var latest = WindowArrival(order: 0)
    let order: Int

    private init(order: Int) { self.order = order }

    static func record() -> Self {
        precondition(Thread.isMainThread)
        latest = WindowArrival(order: latest.order + 1)
        return latest
    }
}

final class SwitcherSession {
    private static let identity = Locked<UUID?>(nil)
    static var activeId: UUID? { identity.snapshot }
    static var current: SwitcherSession? {
        precondition(Thread.isMainThread)
        return session
    }

    private static var session: SwitcherSession? {
        didSet {
            guard session !== oldValue else { return }
            oldValue?.opening.cancel()
            oldValue?.repaints.cancel()
            oldValue?.endKeyboardGesture()
            identity.snapshot = session?.previewCaptureId
            ModifierReleaseLog.trackHoldCommands(in: session)
        }
    }

    @discardableResult
    static func open(profile: SwitcherProfile = .keyboard(.first), pressedAt: DispatchTime? = nil) -> (session: SwitcherSession, isNew: Bool) {
        if let current { return (current, false) }
        let session = SwitcherSession(profile: profile, pressedAt: pressedAt)
        self.session = session
        return (session, true)
    }

    func close() {
        guard Self.current === self else { return }
        Self.session = nil
    }

    // Carbon can start a session before main delivers modifier changes from the previous one.
    let openingPress: DispatchTime?
    var pendingRelease: ModifierReleaseLog.ReleaseWait?
    var holdReleaseRecheck: MainQueueAction?
    static var isActive: Bool { activeId != nil }
    static var activeShortcutIndex: Int { current?.shortcutIndex ?? 0 }

    private(set) var profile: SwitcherProfile
    var shortcutIndex: Int { profile.index }

    init(profile: SwitcherProfile = .keyboard(.first), pressedAt: DispatchTime? = nil) {
        self.profile = profile
        openingPress = pressedAt
    }

    func changeProfile(to next: SwitcherProfile) {
        precondition(Thread.isMainThread)
        guard profile != next else { return }
        opening.cancel()
        opening = Opening()
        repaints.cancel()
        catalogueNeedsRefresh = false
        profile = next
        search = SearchModeResolver()
        resetSelection()
        presentation = SelectionPresentation()
        navigation = SwitcherGridNavigation()
        responderTarget = nil
        responderScheduled = false
        discardPreviewFrames()
        panelShownAt = nil
        panelBecameVisibleAt = nil
        guard Self.current === self else { return }
        endKeyboardGesture()
        Self.identity.snapshot = previewCaptureId
        ModifierReleaseLog.trackHoldCommands(in: self)
    }

    private func endKeyboardGesture() {
        holdReleaseRecheck?.cancel()
        holdReleaseRecheck = nil
        pendingRelease = nil
        KeyRepeatTimer.stopRepeating()
    }

    let searchDiscovery = SearchDiscoveryPolicy.Opportunity()
    private var releaseSuppressed = false
    var forceDoNothingOnRelease: Bool {
        get { releaseSuppressed || search.mode == .editing }
        set {
            guard releaseSuppressed != newValue else { return }
            releaseSuppressed = newValue
            if Self.current === self { ModifierReleaseLog.trackHoldCommands(in: self) }
        }
    }

    // WindowServer order-in can trail show by ~500 ms during a Space transition or never arrive for a panel outside the opt-in set.
    var panelBecameVisibleAt: TimeInterval?
    var panelShownAt: TimeInterval?

    lazy var repaints = RepaintCoalescer()
    private(set) var opening = Opening()
    var gridIsPresented: Bool { opening.isPresented }

    final class Opening {
        enum Wait { case delay, activation, departures }
        private enum Phase {
            case ready
            case waiting(Wait, MainQueueAction)
            case presenting
            case presented
            case cancelled
        }
        let id = UUID()
        let viewport = CaptureViewport()
        var viewportUpdateScheduled = false
        private var phase = Phase.ready
        var session: SwitcherSession? {
            guard let current = SwitcherSession.current, current.opening === self else { return nil }
            return current
        }
        var isPresented: Bool {
            if case .presented = phase { return true }
            return false
        }
        var awaitsActivation: Bool {
            if case .waiting(.activation, _) = phase { return true }
            return false
        }

        func wait(_ reason: Wait, until deadline: DispatchTime, then action: @escaping (Opening) -> Void) {
            guard case .ready = phase else { return }
            let work = MainQueueAction { [weak self] in
                guard let self else { return }
                phase = .ready
                action(self)
            }
            phase = .waiting(reason, work)
            work.schedule(at: deadline)
        }

        func resume(_ reason: Wait) {
            guard case .waiting(reason, let work) = phase else { return }
            work.perform()
        }

        func beginPresentation() -> Bool {
            guard case .ready = phase else { return false }
            phase = .presenting
            return true
        }

        private var retriedLayout = false

        // A resize can deliver departures while the grid is still transparent. Rebuild once
        // behind their batch, even if a stream of unrelated windows continues to disappear.
        func deferStaleLayout(_ stale: Bool, retry: @escaping (Opening) -> Void) -> Bool {
            guard stale, !retriedLayout, case .presenting = phase else { return false }
            retriedLayout = true
            phase = .ready
            wait(.departures, until: .now(), then: retry)
            return true
        }

        func didPresent() -> Bool {
            guard case .presenting = phase else { return false }
            phase = .presented
            return true
        }

        func cancel() {
            if case .waiting(_, let work) = phase { work.cancel() }
            viewport.clear()
            phase = .cancelled
        }
    }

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

    @discardableResult
    func select(index: Int, id: String, from source: SelectionSource) -> Bool {
        let previousHover = hoveredTarget
        let canSelect: Bool
        switch source {
        case .pointer(let selects):
            commitSelection()
            searchDiscovery.lastNavigationAt = ProcessInfo.processInfo.systemUptime
            hover = Anchor(index: index, id: id)
            canSelect = selects
        case .keyboard:
            commitSelection()
            clearHover()
            canSelect = true
        case .catalogue:
            canSelect = true
        }
        let moved = canSelect && (selectedTarget != id || selectedIndex != index)
        if moved {
            if source != .catalogue { commitSelection(after: nil) }
            selection = .bound(Anchor(index: index, id: id))
            presentation.refreshPreview = true
        }
        guard moved || previousHover != hoveredTarget else { return false }
        if source == .keyboard { presentation.scrollTarget = id }
        else if source != .catalogue || presentation.scrollTarget != id { presentation.scrollTarget = nil }
        presentation.responderTarget = id
        return true
    }

    private typealias Anchor = SelectionAnchor

    private enum Selection {
        case unbound(index: Int)
        case bound(Anchor)

        var target: String? {
            guard case .bound(let anchor) = self else { return nil }
            return anchor.id
        }

        var index: Int {
            switch self {
            case .unbound(let index): index
            case .bound(let anchor): anchor.index
            }
        }
    }

    private var selection = Selection.unbound(index: 0) {
        didSet {
            if oldValue.target != selection.target, Self.current === self {
                ModifierReleaseLog.updateWindowCommandTarget(selection.target)
            }
        }
    }
    private var hover: Anchor?
    var selectedIndex: Int { selection.index }
    var selectedTarget: String? { selection.target }
    var hoveredIndex: Int? { hover?.index }
    var hoveredTarget: String? { hover?.id }
    var expiringWindowCommand: UInt64?

    func clearHover() { hover = nil }

    func reanchorHover<Rows: RandomAccessCollection<String>>(in ids: Rows) where Rows.Index == Int {
        guard let hover else { return }
        self.hover = SelectionResolver.reanchorHover(target: hover.id, hint: hover.index, in: ids).map { Anchor(index: $0, id: hover.id) }
    }

    func clearSelection() {
        selection = .unbound(index: selectedIndex)
        clearHover()
    }

    func resetSelection() {
        selection = .unbound(index: 0)
        intent = .automatic
        clearHover()
    }

    private enum Intent {
        case automatic
        case chosen(SelectionRemovalFallback?)
    }

    private var intent = Intent.automatic

    var selectionRequest: SelectionRequest {
        if case .bound(let anchor) = selection, case .chosen(let fallback) = intent {
            return SelectionRequest(search: searchSelection, choice: anchor, after: fallback)
        }
        if searchSelection == .preserve, !searchQuery.isEmpty { return .bestMatch }
        return SelectionRequest(search: searchSelection, choice: nil)
    }

    func commitSelection() {
        if case .automatic = intent { intent = .chosen(nil) }
    }

    func commitSelection(after removal: SelectionRemovalFallback?) {
        intent = .chosen(removal)
    }

    func performUserSelection(_ update: () -> Void) {
        searchDiscovery.lastNavigationAt = ProcessInfo.processInfo.systemUptime
        commitSelection()
        update()
    }

    private let inventoryAtSummon = WindowArrival.latest
    private var initialVisibleCount: Int?

    func arrivedAfterSummon(_ arrival: WindowArrival) -> Bool {
        arrival.order > inventoryAtSummon.order
    }

    func visibleCountAtSummon(_ count: @autoclosure () -> Int) -> Int {
        if let initialVisibleCount { return initialVisibleCount }
        let visible = count()
        initialVisibleCount = visible
        return visible
    }

    var representativeByProcess = [ProcessGeneration: CGWindowID]()
    private(set) var search = SearchModeResolver()
    var searchQuery: SearchQuery { search.query }
    var searchSelection: SearchSelection { search.selection }

    func startSearchSession(_ startInSearch: Bool) {
        search = SearchModeResolver(startInSearch: startInSearch)
        if startInSearch { forceDoNothingOnRelease = true }
    }

    func enableSearch(canSearch: Bool) -> SearchModeDecision {
        let result = search.enableEditing(canSearch: canSearch)
        if result == .enterEditing { forceDoNothingOnRelease = true }
        return result
    }

    func disableSearch() -> Bool { search.disable() }

    @discardableResult
    func updateSearch(_ raw: String) -> Bool {
        guard search.update(raw) else { return false }
        if search.selection == .selectBestMatch {
            commitSelection(after: nil)
            clearHover()
        }
        return true
    }

    func selectionReconciled() { search.selectionReconciled() }

    let cursorAtSummon = CGEvent(source: nil)?.location
    var pidUnderCursorAtSummon = Lookup<pid_t>.unknown

    var previewCaptureId: UUID { opening.id }
    var pendingPreviewId: CGWindowID?
    private static let maxPreviewFrames = 10
    private var previewFrames = [(id: CGWindowID, frame: CapturedFrame)]()

    func discardPreviewFrames() {
        pendingPreviewId = nil
        previewFrames.removeAll()
    }

    func forgetPreview(_ id: CGWindowID) {
        if pendingPreviewId == id { pendingPreviewId = nil }
        previewFrames.removeAll { $0.id == id }
    }

    func hasPreviewFrame(_ id: CGWindowID) -> Bool { previewFrames.contains { $0.id == id } }

    func previewFrame(_ id: CGWindowID) -> CapturedFrame? {
        guard let index = previewFrames.firstIndex(where: { $0.id == id }) else { return nil }
        let entry = previewFrames.remove(at: index)
        previewFrames.append(entry)
        return entry.frame
    }

    func storePreviewFrame(_ id: CGWindowID, _ contents: CALayerContents, _ area: CGRect?) {
        previewFrames.removeAll { $0.id == id }
        previewFrames.append((id, CapturedFrame(contents: contents, area: area)))
        if previewFrames.count > Self.maxPreviewFrames { previewFrames.removeFirst() }
    }
}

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
