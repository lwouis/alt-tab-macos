import Cocoa

enum TrackedWindowStateBridge {
    static var carried = TrackedWindowState.Carried()

    static func dispatch(_ input: ReducerInput, confirming selection: FocusGeneration? = nil) {
        Applications.invalidateWindowStateReads(for: input)
        let decision = AttentionEngine.dispatched(input, confirming: selection)
        let effects = reduce { state in
            var effects = WindowEventReducer.reduce(&state, input)
            if let pid = decision.readPid { effects.append(.readFocusedWindowOnActivation(pid: pid)) }
            // Publishing attention a runloop turn later draws the first frame in the previous order.
            if let attention = decision.attention {
                let committed = ReducerInput.attentionCommitted(wid: attention.wid,
                    observed: attention.observed, at: state.now)
                Applications.invalidateWindowStateReads(for: committed)
                effects += WindowEventReducer.reduce(&state, committed)
            }
            return effects
        }
        if case .spacesSynced = input { AttentionEngine.spacesUpdated() }
        execute(effects)
        logDecisions(input, effects)
    }

    private static func logDecisions(_ input: ReducerInput, _ effects: [ReducerEffect]) {
        guard Logger.debugEnabled else { return }
        let facts = effects.compactMap { effect -> String? in
            if case .log(let line) = effect { return line }
            return nil
        }
        // A trace must distinguish ignored WindowServer events from notifications that never arrived.
        guard !facts.isEmpty || isWindowServerEvent(input) else { return }
        let line = facts.isEmpty ? describe(input) : "\(describe(input)) | \(facts.joined(separator: " | "))"
        Logger.debug { line }
    }

    private static func isWindowServerEvent(_ input: ReducerInput) -> Bool {
        switch input {
        case .windowCreated, .windowDestroyed, .windowMovedOrResized, .windowOrderedIn, .windowOrderedOut,
             .windowFocused, .spaceMembershipChanged, .spaceTransitionStarted, .spaceChangeSettled,
             .appActivated:
            return true
        case .attentionCommitted:
            return false
        case .discoveryLanded, .titleAndTabsRead, .windowServerStateRead, .spacesSynced,
             .axFocusedWindowRead, .livenessConfirmedDead, .axElementEnded, .axElementReconciled,
             .cgsWindowListsRead, .zOrderRead,
             .holdReleaseCheck, .dragOutCheck, .standaloneTabCheck,
             .axFocusedWindowReadFailed:
            return false
        }
    }

    private static func describe(_ input: ReducerInput) -> String {
        let full = String(describing: input)
        guard let paren = full.firstIndex(of: "(") else { return full }
        let name = String(full[..<paren])
        guard let wid = full.range(of: #"wid: (\d+)"#, options: .regularExpression) else { return name }
        return "\(name) #\(full[wid].dropFirst(5))"
    }

    static func reduce<Result>(_ body: (inout TrackedWindowState) -> Result) -> Result {
        var state = TrackedWindowState()
        state.windows = Windows.projection.take(Windows.list.map(\.tracked))
        state.apps = Applications.appStates
        state.groups = TabGroups.table
        state.held = Windows.windowsHeldVisibleForTab
        state.carried = carried
        state.visibleSpaces = Spaces.visibleSpaces
        state.currentSpaceId = Spaces.currentSpaceId
        state.spaceIndexById = Spaces.indexById
        state.frontmostPid = Applications.frontmostPid
        state.now = ProcessInfo.processInfo.systemUptime
        let result = body(&state)
        TabGroups.replace(state.groups)
        Windows.windowsHeldVisibleForTab = state.held
        carried = state.carried
        Windows.projection.store(&state.windows) { i, record in
            Windows.list[i].adopt(&record)
        }
        return result
    }

    static func execute(_ effects: [ReducerEffect]) {
        for effect in effects {
            switch effect {
            case .discoverWindow(let wid):
                Applications.discoverWindow(wid)
            case .probeWindowLiveness(let wid):
                if let w = Windows.byWindowId[wid] { Applications.removeIfClosedAfterOrderOut(w) }
            case .readTitleAndTabs(let wid, let readTabs):
                if let w = Windows.byWindowId[wid], let ax = w.axUiElement {
                    Applications.refreshWindowTitleAndTabs(ax, wid, w.application, readTabs)
                }
            case .queryWindowServerState(let wids):
                Applications.updateWindowStatesViaWindowServer(wids)
            case .queryWindowServerStateLater(let wids):
                WindowServerEvents.requeryLater(wids)
            case .discoverInactiveTabs(let requesterWid):
                Applications.discoverInactiveTabs(requesterWid)
            case .applyFocus(let wid):
                if let w = Windows.byWindowId[wid] {
                    w.application.focusedWindow = w
                    App.checkIfShortcutsShouldBeDisabled(for: w.application)
                    WindowThumbnails.captureFocusedInBackground(w)
                }
            case .refreshUi(let wids, let onlyWhileSwitcherOpen):
                if !onlyWhileSwitcherOpen || SwitcherSession.isActive {
                    App.refreshOpenUiAfterExternalEvent(wids.compactMap { Windows.byWindowId[$0] })
                }
            case .refreshUiImmediately(let wids):
                App.refreshOpenUiAfterExternalEvent(wids.compactMap { Windows.byWindowId[$0] }, immediately: true)
            case .removeWindow(let wid):
                if let w = Windows.byWindowId[wid] { Windows.removeWindows([w], true) }
            case .reconcileAxElementEnd(let wid):
                Applications.reconcileAxElementEnd(wid)
            case .retireSurface(let wid):
                Windows.retireSurfaceForReplacement(wid)
            case .deferCaptureUntilRestoreEnds(let wid):
                if let w = Windows.byWindowId[wid] { WindowThumbnails.deferCaptureUntilRestoreEnds(w) }
            case .copyThumbnail(let from, let to):
                if let src = Windows.byWindowId[from], let dst = Windows.byWindowId[to], dst.thumbnail == nil {
                    dst.thumbnail = src.thumbnail
                }
            case .scheduleHoldReleaseCheck(let wid, let attempt):
                WindowServerEvents.armHoldReleaseCheck(wid, attempt: attempt)
            case .scheduleDragOutCheck(let wid, let previousRepWid, let attempt):
                WindowServerEvents.armDragOutCheck(wid, previousRepWid: previousRepWid, attempt: attempt)
            case .scheduleStandaloneTabCheck(let wid, let siblingWid, let phase):
                WindowServerEvents.armStandaloneTabCheck(wid, siblingWid: siblingWid, phase: phase)
            case .refreshSpacesTopology:
                Spaces.refresh()
            case .refreshSpacesTopologyAndSync:
                Applications.syncSpacesState()
            case .updateScreenId(let wid):
                Windows.byWindowId[wid]?.updateScreenId()
            case .removeWindowlessPlaceholder(let pid), .addWindowlessPlaceholder(let pid):
                guard let app = Applications.tracked(pid) else { continue }
                DispatchQueue.main.async { [weak app] in app?.reconcileWindowlessApp() }
            case .readFocusedWindowOnActivation(let pid):
                AttentionEngine.readOnActivation(pid)
            case .checkShortcutsForFocusedWindow:
                if let frontmostPid = Applications.frontmostPid,
                   let frontmostApp = Applications.findOrCreate(frontmostPid),
                   frontmostApp.focusedWindow != nil {
                    App.checkIfShortcutsShouldBeDisabled(for: frontmostApp)
                }
            case .log:
                break  // joined into one line per input by `logDecisions`
            }
        }
    }
}
