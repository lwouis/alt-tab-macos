import Cocoa

typealias ObservedWindow = WindowReference<Window>

extension WindowReference where Owner == Window {
    init?(_ wid: CGWindowID) {
        self.init(wid, in: Windows.byWindowId)
    }

    var isCurrent: Bool { isCurrent(in: Windows.byWindowId) }
}

class Windows {
    static let projection = TrackedWindows.Projection()
    private(set) static var list = [Window]() {
        didSet { projection.invalidate() }
    }

    static func trackedWindowChanged(_ window: Window) {
        precondition(Thread.isMainThread)
        guard let wid = window.cgWindowId else { return projection.invalidate() }
        if byWindowId[wid] === window { projection.update(window.tracked) }
    }

    private(set) static var byWindowId = [CGWindowID: Window]()
    static var windowsHeldVisibleForTab = Set<CGWindowID>()
    private struct SurfaceRetirement {
        let oldWid: CGWindowID
        let process: ProcessGeneration
        let element: AXUIElement
        let expiresAt: TimeInterval
        let focusedAt: FocusTime
        let creationOrder: Int
        var thumbnail: CapturedFrame?
        let group: TabGroupsTable.Replacement<Window>?
        let wasFocusedWindow: Bool
    }
    private static var surfaceRetirements = [SurfaceRetirement]()

    static func shouldDisplay(_ window: Window) -> Bool {
        guard window.shouldShowTheUser else { return false }
        guard let query = SwitcherSession.current?.searchQuery, !query.isEmpty else { return true }
        return window.search(query).relevance > 0
    }

    static func searchChanged() {
        sort(AttentionEngine.switcherOrder)
    }

    private static var needsDefaultOrder = false

    static func finishSearch() {
        if needsDefaultOrder { sort(AttentionEngine.switcherOrder) }
    }

    static func updatesBeforeShowing() -> Bool {
        guard !MissionControl.state().isWindowOverview else { return false }
        // This summon can be the first observation of dismissal. Apply the settled pick before sorting
        // the tiles: the user can switch away before the queued dismissal callback gets a turn.
        AttentionEngine.windowOverviewEnded()
        if list.isEmpty { return true }
        // Space membership can block on WindowServer. Use cached placement until the post-show refresh (#5721).
        if WindowServerEvents.inSpaceTransition {
            Spaces.refresh()
        }
        let filters = WindowFilterResolver.snapshot()
        let order = AttentionEngine.switcherOrder
        let onePerApp = Preferences.showsOneWindowPerApp()
        let current = AttentionEngine.currentUserContext
        let session = SwitcherSession.current
        var choices = [ObjectIdentifier: ApplicationRepresentativeResolver]()
        if onePerApp { choices.reserveCapacity(min(list.count, Applications.list.count)) }
        for (index, window) in list.enumerated() {
            window.shouldShowTheUser = shouldShowTheUser(window, filters)
            guard onePerApp, window.shouldShowTheUser else { continue }
            let process = window.application.process
            if let hidden = choices[ObjectIdentifier(window.application), default: ApplicationRepresentativeResolver(
                process: process, current: current, stable: session?.representativeByProcess[process],
                attended: AttentionEngine.lastAttendedWindow(process.pid)
            )].indexToHide(considering: index, key: window.tracked.key, main: window.isMainWindow,
                           focus: order(window), creation: window.creationOrder) {
                list[hidden].shouldShowTheUser = false
            }
        }
        if let session {
            for choice in choices.values {
                session.representativeByProcess[choice.process] = choice.representative
            }
        }
        sort(order)
        return true
    }

    static func pidUnderCursor(_ point: CGPoint) -> Lookup<pid_t> {
        guard let rows = CGWindowListCopyWindowInfo([.excludeDesktopElements, .optionOnScreenOnly], kCGNullWindowID) as? [CGWindow] else {
            return .unknown
        }
        let windows = rows.lazy.compactMap { w -> OnScreenWindow? in
            guard let pid = w.ownerPID(), let layer = w.layer(), let bounds = w.bounds() else { return nil }
            return OnScreenWindow(pid: pid, layer: layer, alpha: w.alpha() ?? 1, bounds: bounds)
        }
        return Lookup(WindowFilterResolver.pidUnderCursor(point, windows))
    }

    static func shouldShowTheUser(_ window: Window, _ f: WindowFilterResolver) -> Bool {
        guard !window.tracked.isClosingOffScreen(appHidden: window.application.isHidden) else { return false }
        let app = window.application.state
        return f.shouldShow(window.visibility(for: app), app,
            isOnPreferredScreen: NSScreen.preferred.map { window.isOnScreen($0) } ?? true,
            contains: { window.contains($0) })
    }

    static func tileDump() -> String? {
        guard Logger.debugEnabled else { return nil }
        let selected = SwitcherSession.current?.selectedIndex ?? -1
        let frontmostPid = Applications.frontmostPid
        let tiles = list.enumerated().map { (i, w) -> String in
            let held = w.cgWindowId.map { windowsHeldVisibleForTab.contains($0) } ?? false
            let focused = w.application.pid == frontmostPid && w.application.focusedWindow === w
            let flags = "\(w.isTabbed ? "t" : "")\(w.isPhantom ? "p" : "")\(w.isFullscreen ? "f" : "")\(held ? "h" : "")\(w.isWindowlessApp ? "w" : "")\(focused ? "F" : "")"
            let app = w.application.runningApplication.localizedName ?? "?"
            let frame = TileDump.frame(size: w.size, origin: w.position)
            // Finder can keep one AX element across multiple window numbers during tab switches.
            let ax = w.axUiElement.map { String(CFHash($0) % 100000) } ?? "-"
            return "\(i == selected ? "*" : "")\(shouldDisplay(w) ? "+" : "-")\(i):\(app)#\(w.cgWindowId ?? 0)ax\(ax)\(flags.isEmpty ? "" : "(\(flags))")\(frame)sp\(w.spaceIds)"
        }
        return "sel=\(selected) space=\(Spaces.currentSpaceId) tiles=\(tiles.joined(separator: " "))"
    }

    static func index(of window: Window, hint: Int) -> Int? {
        if list.indices.contains(hint), list[hint] === window { return hint }
        return list.firstIndex { $0 === window }
    }

    static func selectedWindow() -> Window? {
        guard let session = SwitcherSession.current,
              let window = SelectionResolver.selectedWindow(in: list, at: session.selectedIndex,
                  target: session.selectedTarget, id: { $0.id }) else { return nil }
        return shouldDisplay(window) ? window : nil
    }

    static func setInitialSelectedAndHoveredWindowIndex() {
        guard let session = SwitcherSession.current else { return }
        let pickIndex = initialPick(session)
        Logger.debug { "select initialPick=\(pickIndex.map(String.init) ?? "nil") visible=\(list.indices.filter { shouldDisplay(list[$0]) }) newcomers=\(list.indices.filter { session.arrivedAfterSummon(list[$0].arrival) })" }
        session.resetSelection()
        if let idx = pickIndex {
            selectForLayout(idx, session)
        }
    }

    static func updateSelectedWindow() {
        guard let session = SwitcherSession.current else { return }
        let decision = SelectionResolver.decide(session.selectionRequest, in: list, id: { $0.id }, visible: { shouldDisplay($0) }) {
            initialPick(session)
        }
        Logger.debug { "select decide=\(decision) fromTarget=\(session.selectedTarget ?? "nil") sel=\(session.selectedIndex)" }
        session.selectionReconciled()
        applySelectionDecision(decision, session: session)
        if session.hoveredTarget != nil { session.reanchorHover(in: list.lazy.map { $0.id }) }
    }

    // Closing one native tab may leave its window visible through another tab.
    static func commitToActionTarget(_ window: Window, closesOneTab: Bool) {
        guard let session = SwitcherSession.current else { return }
        let siblings = closesOneTab ? (window.tabbedSiblingWids ?? []).compactMap { byWindowId[$0]?.id } : []
        session.commitSelection(after: SelectionResolver.removalFallback(Array(selectionRows(session)), target: window.id, tabSiblings: siblings))
    }

    private static func initialPick(_ session: SwitcherSession) -> Int? {
        let count = session.visibleCountAtSummon(list.count(where: { shouldDisplay($0) }))
        return SelectionResolver.initialPickIndex(selectionRows(session),
            useLastFocusedRule: Applications.frontmostPid != nil && Preferences.windowOrder(session.shortcutIndex) != .recentlyFocused,
            visibleCountAtSummon: count, currentWindowIsDrawn: currentWindowIsDrawn(), returnTarget: returnTarget(session)
        ) { front, outgoing in
            guard !windowsHeldVisibleForTab.isEmpty, session.gridIsPresented,
                  session.selectionRequest == .automatic else { return nil }
            let tab = list[outgoing]
            guard let wid = tab.cgWindowId, windowsHeldVisibleForTab.contains(wid),
                  tab.spaceIds.isEmpty, tab.tabCount > 1, tab.application === list[front].application,
                  Preferences.groupTabs(session.shortcutIndex) == .singleWindow else { return nil }
            return session.selectedTarget
        }
    }

    static var firstRankedWindow: WindowIdentity? {
        guard let first = list.first, first.lastFocusOrder == 0, !first.isMinimized, !first.isPhantom,
              !first.isTabbed, let wid = first.cgWindowId else { return nil }
        return WindowIdentity(process: first.application.process, wid: wid)
    }

    private static func returnTarget(_ session: SwitcherSession) -> SelectionReturnTarget? {
        let first = firstRankedWindow
        let departure = FocusIntents.shared.departure(frontPid: Applications.frontmostPid, first: first, pressedAt: session.openingPress)
        if case .unranked(let previous) = departure, let window = byWindowId[previous.wid], window.application.process == previous.process,
           !window.isMinimized, !window.isPhantom, !window.isTabbed { return .rapid(window.id) }
        if let previous = AttentionEngine.previousWindowWhileConfirming, let window = byWindowId[previous.wid],
           window.application.process == previous.process { return .awaitingConfirmation(window.id) }
        guard case .origin(let origin) = departure, origin == first, let id = list.first?.id else { return nil }
        return .awaitingConfirmation(id)
    }

    private static func currentWindowIsDrawn() -> Bool {
        SelectionResolver.currentWindowIsDrawn(AttentionEngine.currentUserContext, exact: { identity in
            guard let window = byWindowId[identity.wid], window.application.process == identity.process,
                  !window.isMinimized, !window.isPhantom, !window.isWindowlessApp, !window.isTabbed else { return nil }
            return shouldDisplay(window)
        }, application: { process in
            SelectionResolver.currentWindowIsDrawn(list.lazy.compactMap { window -> FrontmostAppWindow? in
                guard window.application.process == process else { return nil }
                return FrontmostAppWindow(visible: shouldDisplay(window), isWindowlessApp: window.isWindowlessApp,
                                          isPhantom: window.isPhantom, isMinimized: window.isMinimized)
            })
        })
    }

    private static func selectionRows(_ session: SwitcherSession) -> LazyMapCollection<[Window], SelectionWindow> {
        let order = AttentionEngine.switcherOrder
        return list.lazy.map {
            SelectionWindow(id: $0.id, visible: shouldDisplay($0), lastFocusOrder: order($0),
                            isMinimized: $0.isMinimized, isWindowlessApp: $0.isWindowlessApp,
                            appearedAfterSummon: session.arrivedAfterSummon($0.arrival))
        }
    }

    private static func applySelectionDecision(_ decision: SelectionDecision, session: SwitcherSession) {
        switch decision {
        case .clearTargetAndHover:
            session.clearSelection()
        case .resetThenSelect(let idx):
            session.resetSelection()
            selectForLayout(idx, session)
        case .resetWithoutSelection:
            session.resetSelection()
        case .selectAt(let idx):
            selectForLayout(idx, session)
        }
    }

    private static func selectForLayout(_ index: Int, _ session: SwitcherSession) {
        guard list.indices.contains(index), shouldDisplay(list[index]) else { return }
        session.select(index: index, id: list[index].id, from: .catalogue)
    }

    static func updateSelectedAndHoveredWindowIndex(_ index: Int, _ fromMouse: Bool = false) {
        guard let session = SwitcherSession.current, list.indices.contains(index), shouldDisplay(list[index]) else { return }
        if session.select(index: index, id: list[index].id, from: fromMouse ? .pointer(selects: Preferences.mouseHoverEnabled) : .keyboard) {
            App.requestPresentation(.selection, for: session)
        }
    }

    static func navigateVertically(down: Bool, allowWrap: Bool) {
        guard let session = SwitcherSession.current else { return }
        let step = down ? 1 : -1
        guard !session.navigation.rows.isEmpty else { return cycleSelectedWindowIndex(step, allowWrap: allowWrap) }
        let wrap = allowWrap && !ATShortcut.lastEventIsARepeat && KeyRepeatTimer.timerIsSuspended
        guard let selected = selectedWindow(), let row = selected.rowIndex,
              let id = session.navigation.neighbour(of: selected.id, row: row, step: step, allowWrap: wrap),
              let index = list.firstIndex(where: { $0.id == id }) else { return }
        session.performUserSelection { updateSelectedAndHoveredWindowIndex(index) }
    }

    static func cycleSelectedWindowIndex(_ step: Int, allowWrap: Bool = true) {
        guard let session = SwitcherSession.current else { return }
        guard list.contains(where: { shouldDisplay($0) }) else { return }
        let selectedIndex = selectedWindow().flatMap { index(of: $0, hint: session.selectedIndex) } ?? min(session.selectedIndex, list.count - 1)
        session.commitSelection()
        let nextIndex = selectedWindowIndexAfterCycling(step, from: selectedIndex)
        if (((step > 0 && nextIndex < selectedIndex) || (step < 0 && nextIndex > selectedIndex)) &&
            (!allowWrap || ATShortcut.lastEventIsARepeat || !KeyRepeatTimer.timerIsSuspended))
               || (!allowWrap && list[nextIndex].rowIndex != list[selectedIndex].rowIndex) {
            return
        }
        updateSelectedAndHoveredWindowIndex(nextIndex)
    }

    // Full-resolution previews are expensive. Prefetch only windows reachable by a short burst of Tab presses (#5861).
    static func selectedNeighborhoodIds(_ radius: Int = 2) -> Set<CGWindowID> {
        guard let session = SwitcherSession.current, let selected = selectedWindow(),
              let selectedIndex = index(of: selected, hint: session.selectedIndex) else { return [] }
        var ids = Set<CGWindowID>()
        if let wid = selected.cgWindowId { ids.insert(wid) }
        for step in [1, -1] {
            var index = selectedIndex
            var found = 0
            var iterations = 0
            while found < radius && iterations < list.count {
                index = (index + step + list.count) % list.count
                iterations += 1
                if shouldDisplay(list[index]) {
                    found += 1
                    if let wid = list[index].cgWindowId { ids.insert(wid) }
                }
            }
        }
        return ids
    }

    private static func selectedWindowIndexAfterCycling(_ step: Int, from index: Int) -> Int {
        var targetIndex = index
        var iterations = 0
        repeat {
            let next = (targetIndex + step) % list.count
            targetIndex = next < 0 ? list.count + next : next
            iterations += 1
        } while !shouldDisplay(list[targetIndex]) && iterations <= list.count
        return targetIndex
    }

    private static let startupZOrderThrottler = Throttler(delayInMs: 250)

    private(set) static var startupOrderIsAGuess = true

    // The initial inventory can arrive 280 ms after a one-second launch timer. A late reorder during a summon changes the selection.
    static func reseedZOrderDuringStartup() {
        guard startupOrderIsAGuess else { return }
        startupZOrderThrottler.throttleOrProceed { sortByLevel() }
    }

    static func endStartupOrderSeeding() {
        startupOrderIsAGuess = false
    }

    static func sortByLevel() {
        CGSCallScheduler.windowsInSpaces(Spaces.visibleSpaces) { wids in   // `thenMain`: already on main
            guard startupOrderIsAGuess else { return }
            TrackedWindowStateBridge.dispatch(.zOrderRead(widsTopFirst: wids))
        }
    }

    private static func sort(_ order: AttentionEngine.SwitcherOrder) {
        precondition(Thread.isMainThread)
        let query = SwitcherSession.current?.searchQuery ?? .empty
        let shortcut = SwitcherSession.activeShortcutIndex
        needsDefaultOrder = !query.isEmpty || shortcut != 0
        if !query.isEmpty {
            list = WindowOrderResolver.sorted(list, by: {
                SearchRank(relevance: $0.search(query).relevance, lastFocusOrder: order($0))
            }, precedes: <)
            return
        }
        let windowlessAtEnd = Preferences.showWindowlessApps(shortcut) == .showAtTheEnd
        let hiddenAtEnd = Preferences.showHiddenWindows(shortcut) == .showAtTheEnd
        let minimizedAtEnd = Preferences.showMinimizedWindows(shortcut) == .showAtTheEnd
        let sortType = Preferences.windowOrder(shortcut)
        if sortType == .recentlyFocused, !windowlessAtEnd, !hiddenAtEnd, !minimizedAtEnd {
            list = WindowOrderResolver.sorted(list, by: { order($0) }, precedes: <)
            return
        }
        list = WindowOrderResolver.sorted(list, by: { window in
            OrderWindow(isWindowlessApp: window.isWindowlessApp, isHidden: window.isHidden,
                        isMinimized: window.isMinimized,
                        space: .init(onAllSpaces: window.isOnAllSpaces, first: window.spaceIndexes.first),
                        lastFocusOrder: order(window), creationOrder: window.creationOrder,
                        appName: window.application.localizedName ?? "", title: window.title)
        }) { a, b in
            WindowOrderResolver.isOrderedBefore(a, b, windowlessAtEnd: windowlessAtEnd, hiddenAtEnd: hiddenAtEnd,
                                                minimizedAtEnd: minimizedAtEnd, sortType: sortType)
        }
    }

    static func findOrCreate(_ windowAxUiElement: AXUIElement, _ raw: WsRawWindow, _ app: Application,
                             _ semantic: SemanticSurface) -> (window: Window, change: WindowDiscovery.Change)? {
        let wid = raw.wid
        let existing = byWindowId[wid]
        guard WindowNumber.isValid(wid), raw.pid == app.pid, existing == nil || existing?.application === app else { return nil }
        let evidence = existing?.admissionEvidence ?? .discovery
        let decision = WindowAdmissionResolver.resolve(PhysicalSurface(raw), semantic, evidence: evidence)
        guard decision.isDestination else {
            logAdmission(decision, raw, app)
            if let existing { removeWindows([existing], true) }
            return nil
        }
        let title = semantic.hasTitle ? semantic.title : raw.title
        if let window = existing {
            if window.axUiElement != windowAxUiElement || window.lifecycle != .alive {
                window.rebindAxElement(windowAxUiElement)
            }
            window.semanticSurface = semantic
            window.updateDescription(title, snapshot: raw.snapshot)
            logAdmission(decision, raw, app)
            return (window, .existing)
        }
        let window = Window(app, .accessibility(windowAxUiElement, semantic), title: title, snapshot: raw.snapshot)
        guard appendWindow(window) else { return nil }
        restoreSurfaceContinuity(window, element: windowAxUiElement)
        logAdmission(decision, raw, app)
        return (window, .inserted)
    }

    @discardableResult
    static func reevaluateAdmission(_ window: Window, _ semantic: SemanticSurface) -> Bool {
        guard let wid = window.cgWindowId,
              let raw = WindowSurfaceInventory.raw(wid), raw.pid == window.application.pid else { return true }
        let decision = WindowAdmissionResolver.resolve(PhysicalSurface(raw), semantic,
            evidence: window.admissionEvidence)
        window.semanticSurface = semantic
        logAdmission(decision, raw, window.application)
        guard decision.isDestination else {
            removeWindows([window], true)
            return false
        }
        return true
    }

    static func reevaluatePhysicalEvidence(_ raws: [WsRawWindow]) {
        for raw in raws {
            guard let window = byWindowId[raw.wid], let semantic = window.semanticSurface else { continue }
            _ = reevaluateAdmission(window, semantic)
        }
    }

    private static func logAdmission(_ decision: SwitchDestinationDecision, _ raw: WsRawWindow,
                                     _ app: Application) {
        Logger.debug { "surface \(decision.isDestination ? "accepted" : "not admitted") \(app.debugId) wid:\(raw.wid) level:\(raw.level) parent:\(raw.parentWid) reason:\(decision.reason)" }
    }

    // Inactive native tabs have no published AX element. Creating candidates for every missing element would hide them from tab discovery.
    @discardableResult
    static func findOrCreateCandidate(_ raw: WsRawWindow, _ app: Application) -> Window? {
        guard raw.pid == app.pid, raw.parentWid == 0, WindowNumber.isValid(raw.wid),
              Applications.isCurrent(app.process), !app.isTerminated else { return nil }
        if raw.pid == getpid() {
            guard !LocalWindowTracking.isAuxiliary(raw) else { return nil }
            return NativeAppWindows.synchronize(raw.wid)
        }
        if let existing = byWindowId[raw.wid] {
            guard existing.application === app else { return nil }
            existing.admissionEvidence = .attention
            return existing
        }
        let decision = WindowAdmissionResolver.resolve(PhysicalSurface(raw), nil, evidence: .attention,
            describedSiblings: describedSurfaces(pid: raw.pid))
        guard decision.isDestination else {
            logAdmission(decision, raw, app)
            return nil
        }
        let window = Window(app, .attention, title: raw.title, snapshot: raw.snapshot)
        guard appendWindow(window) else { return nil }
        logAdmission(decision, raw, app)
        return window
    }

    private static func describedSurfaces(pid: pid_t) -> [PhysicalSurface] {
        list.compactMap { window in
            guard window.application.pid == pid, window.axUiElement != nil, let wid = window.cgWindowId,
                  let position = window.position, let size = window.size else { return nil }
            return PhysicalSurface(wid: wid, pid: pid, bounds: CGRect(origin: position, size: size),
                level: WindowAdmissionResolver.normalLevel, isVisible: isShowing(window),
                isMinimized: window.isMinimized, isFullscreen: window.fullscreen == .observed)
        }
    }

    static func isShowing(_ window: Window) -> Bool {
        !window.isMinimized && !window.isHidden && window.spaceIds.contains { Spaces.visibleSpaces.contains($0) }
    }

    static func dropUndescribedAttentionAdmission(_ wid: CGWindowID) {
        guard let window = byWindowId[wid], window.axUiElement == nil,
              window.admissionEvidence == .attention, window.trackingSource == .attentionCandidate else { return }
        Logger.debug { "surface not admitted \(window.application.debugId) wid:\(wid) reason:neverDescribed" }
        removeWindows([window], true)
    }

    static func promoteAttentionEvidence(_ wid: CGWindowID) {
        let representativeWid = WindowSurfaceInventory.representativeWid(wid)
        guard let window = byWindowId[representativeWid] else { return }
        window.admissionEvidence = .attention
    }

    static func appendWindow(_ window: Window) -> Bool {
        precondition(Thread.isMainThread)
        if let wid = window.cgWindowId {
            guard byWindowId[wid] == nil else { return false }
            window.application.windows.insert(id: wid)
        } else {
            window.application.windows.insert(placeholder: window, displacing: window.application.focusedWindow)
        }
        window.updateFocusRank(list.count)
        list.append(window)
        window.application.acquisitions.resetAttempts()
        if let wid = window.cgWindowId {
            byWindowId[wid] = window
            WindowServerEvents.subscribe(wid)
        }
        TilesView.growPoolToCoverWindows()
        return true
    }

    // WindowServer can replace a surface while the application keeps the same AX element.
    static func retireSurfaceForReplacement(_ wid: CGWindowID) {
        let now = ProcessInfo.processInfo.systemUptime
        surfaceRetirements.removeAll { $0.expiresAt <= now }
        guard let window = byWindowId[wid], let element = window.axUiElement else { return }
        let group = TabGroupsTable.Replacement(removing: wid, from: TabGroups.table, windows: byWindowId)
        surfaceRetirements.append(SurfaceRetirement(oldWid: wid, process: window.application.process,
            element: element, expiresAt: now + 2, focusedAt: window.focusedAt,
            creationOrder: window.creationOrder, thumbnail: window.thumbnail, group: group,
            wasFocusedWindow: window.application.focusedWindow === window))
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            let now = ProcessInfo.processInfo.systemUptime
            surfaceRetirements.removeAll { $0.expiresAt <= now }
        }
    }

    static func discardCaptures() {
        for window in list {
            window.thumbnail = nil
            window.captureRecovery = CaptureRecovery()
        }
        for i in surfaceRetirements.indices { surfaceRetirements[i].thumbnail = nil }
    }

    static func forgetSurfaceRetirements(_ process: ProcessGeneration) {
        surfaceRetirements.removeAll { $0.process == process }
    }

    private static func restoreSurfaceContinuity(_ window: Window, element: AXUIElement) {
        let now = ProcessInfo.processInfo.systemUptime
        surfaceRetirements.removeAll { $0.expiresAt <= now }
        guard let i = surfaceRetirements.firstIndex(where: {
            $0.process == window.application.process && CFEqual($0.element, element)
        }), let newWid = window.cgWindowId else { return }
        let retirement = surfaceRetirements.remove(at: i)
        window.restoreContinuity(focusedAt: retirement.focusedAt, creationOrder: retirement.creationOrder)
        window.thumbnail = retirement.thumbnail
        let newerFocusExists = list.contains { $0 !== window && $0.focusedAt > retirement.focusedAt }
        let restoreFocus = retirement.wasFocusedWindow && !newerFocusExists
            && window.application.focusedWindow == nil
        if restoreFocus { window.application.focusedWindow = window }
        TrackedWindowStateBridge.reduce { state in
            state.recomputeFocusRanks(preferring: restoreFocus ? newWid : nil)
            if let group = retirement.group?.restoring(newWid, in: state.groups, windows: byWindowId) {
                let mutation = state.formGroup(group.members, representative: group.representative,
                    reason: "surfaceReplacement")
                for line in mutation.logs { Logger.debug { line } }
            }
        }
        Logger.debug { "surface continuity #\(retirement.oldWid)→#\(newWid) pid=\(retirement.process.pid)" }
    }

    static func removeWindows(_ requested: [Window], _ addWindowlessWindowIfNeeded: Bool) {
        precondition(Thread.isMainThread)
        let windows = WindowRemoval.detach(requested, from: &list, rank: { $0.lastFocusOrder }, assign: { $0.updateFocusRank($1) })
        guard !windows.isEmpty else { return }
        let removed = windows.map { $0.tracked }
        let removedWindows = Set(windows.map(ObjectIdentifier.init))
        for view in TilesView.recycledViews {
            if let window = view.window_, removedWindows.contains(ObjectIdentifier(window)) { view.unbind() }
        }
        for w in windows {
            if let wid = w.cgWindowId {
                PreviewPanel.clearIfShowing(wid)
            }
        }
        for w in windows {
            if w.application.focusedWindow === w {
                w.application.focusedWindow = nil
            }
            if let wid = w.cgWindowId {
                w.application.windows.remove(id: wid)
                FocusIntents.shared.windowClosed(WindowIdentity(process: w.application.process, wid: wid))
                Applications.cancelWindowStateRead(wid)
                AxObserverRegistry.noteTrackedElement(w.application.process, wid: wid, element: nil)
                w.captureRecovery = CaptureRecovery()
                byWindowId.removeValue(forKey: wid)
                TrackedWindowStateBridge.carried.retire(wid)
                windowsHeldVisibleForTab.remove(wid)
                // A retained surface can reappear with only an order-in event. Leave its subscription active until WindowServer retires it.
            } else {
                w.application.windows.remove(placeholder: w)
            }
        }
        if #available(macOS 14.0, *) {
            WindowCaptureScreenshots.forgetWindows(windows.compactMap { $0.cgWindowId })
        }
        for w in windows {
            w.application.acquisitions.resetAttempts()
            if let wid = w.cgWindowId {
                WindowSurfaceInventory.cancelAcquisition(wid)
                AXCallScheduler.shared.windowClosed(wid, pid: w.application.pid)
                Applications.titleThrottler.cancel(wid)
                WindowThumbnails.forget(wid)
                w.application.discoveries.cancel(wid)
                w.application.inactiveTabScans.cancel(wid)
                TabGroups.remove(wid, reason: "windowRemoved")
            }
        }
        if addWindowlessWindowIfNeeded {
            var visited = Set<ProcessGeneration>()
            for window in windows where visited.insert(window.application.process).inserted {
                window.application.reconcileWindowlessApp(replacing: removed)
            }
        }
        App.refreshOpenUiAfterExternalEvent([])
    }
}

extension WindowFilterResolver {
    static func snapshot() -> WindowFilterResolver {
        let i = SwitcherSession.current?.shortcutIndex ?? 0
        let scope = Scope.resolve(Preferences.appsToShow(i), frontmost: Applications.frontmostPid,
                                  cursor: cursorAtSummon(), owner: pidUnderCursorAtSummon)
        return WindowFilterResolver(
            scope: scope,
            showHiddenWindows: Preferences.showHiddenWindows(i),
            showWindowlessApps: Preferences.showWindowlessApps(i),
            showFullscreenWindows: Preferences.showFullscreenWindows(i),
            showMinimizedWindows: Preferences.showMinimizedWindows(i),
            spacesToShow: Preferences.spacesToShow(i),
            screensToShow: Preferences.screensToShow(i),
            groupTabs: Preferences.groupTabs(i),
            visibleSpaceIds: Spaces.visibleSpaces,
            exceptions: ExceptionMatcher(Preferences.store.exceptionRules))
    }

    private static func cursorAtSummon() -> CGPoint? {
        guard let session = SwitcherSession.current else { return CGEvent(source: nil)?.location }
        return session.cursorAtSummon
    }

    private static func pidUnderCursorAtSummon(_ cursor: CGPoint) -> Lookup<pid_t> {
        guard let session = SwitcherSession.current else { return Windows.pidUnderCursor(cursor) }
        return session.pidUnderCursorAtSummon.resolve { Windows.pidUnderCursor(cursor) }
    }
}
