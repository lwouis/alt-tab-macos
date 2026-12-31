import CoreGraphics
import Foundation

enum StandaloneTabCheck {
    case refreshFrames
    case confirmSeparation
}

enum TabRecheck {
    static let interval: TimeInterval = 0.4
    static let holdRetries = Int(20 / interval)
    static let dragRetries = Int(3.2 / interval)

    static func pairingElapsed(attempt: Int) -> Bool {
        (TimeInterval(attempt) + 1) * interval >= WindowEventReducer.recentPairingWindow
    }
}

// Live dispatch and scenario replay must make the same decisions from these inputs alone.
enum WindowEventReducer {

    // A tab switch arrives as separate Space join and leave events (1325/1326), in either order, without a shared ID.
    static let recentPairingWindow: TimeInterval = 0.5
    // The native tab count and the burst of Space departures can reach the reducer in either order.
    private static let mergeDepartureWindow: TimeInterval = 2
    private static let maximumMergeReadAge: TimeInterval = 4

    static func reduce(_ state: inout TrackedWindowState, _ input: ReducerInput) -> [ReducerEffect] {
        switch input {
        case .windowCreated(let wid, let now, let inSpaceTransition):
            state.carried.moveDiscoveryAt.removeValue(forKey: wid)
            // Space transitions create transient animation windows.
            guard !inSpaceTransition else { return [] }
            state.carried.recentlyCreated[wid] = .created
            state.carried.lastCreation = .init(wid: wid, at: now)
            return [.discoverWindow(wid: wid)]
        case .windowDestroyed(let wid):
            state.carried.retire(wid)
            state.held.remove(wid)
            if state.window(wid) != nil {
                if let i = state.windowIndex(wid) { state.windows[i].lifecycle = .surfaceEnded }
                return [.log(state.removalLog(wid, reason: "wsDestroyed")),
                        .retireSurface(wid), .removeWindow(wid)]
                    + refrontAfterFocusedWindowBecomesUnavailable(&state, wid: wid)
            }
            return []
        case .windowMovedOrResized(let wid, let resized, let inSpaceTransition):
            if state.windowIndex(wid) != nil { return [.queryWindowServerState(wids: [wid])] }
            guard !inSpaceTransition, reserveGeometryDiscovery(&state, wid: wid, resized: resized) else { return [] }
            if state.carried.recentlyCreated[wid] == .orderedIn {
                state.carried.recentlyCreated[wid] = .geometryChanged
            }
            return [.discoverWindow(wid: wid)]
        case .windowOrderedIn(let wid, let now, let inSpaceTransition):
            return windowOrderedIn(&state, wid: wid, now: now, inSpaceTransition: inSpaceTransition)
        case .windowOrderedOut(let wid, let inSpaceTransition):
            // An order-out can arrive during a Space transition or before discovery reads the previous on-screen state.
            state.carried.offScreen.insert(wid)
            var orderedOutEffects = [ReducerEffect]()
            if state.windowIndex(wid) != nil {
                orderedOutEffects = orderedInPhantomEdge(&state, wid: wid) { $0.windows[$1].isOrderedIn = false }
                orderedOutEffects += reconcile(&state)
            }
            guard state.window(wid) != nil, !inSpaceTransition else { return orderedOutEffects }
            // Minimization has no dedicated event. The WindowServer tag settles ~35 ms after minimize, before order-out (~500 ms).
            return orderedOutEffects + [.probeWindowLiveness(wid), .queryWindowServerState(wids: [wid]),
                    .readTitleAndTabs(wid: wid, readTabs: false)]
        case .windowFocused(let wid, _):
            state.carried.moveDiscoveryAt.removeValue(forKey: wid)
            guard state.window(wid) != nil else { return [.discoverWindow(wid: wid)] }
            state.carried.recentlyCreated[wid] = nil
            return []
        case .spaceMembershipChanged(let wid, let spaceId, let added, let now, let inSpaceTransition):
            return spaceMembershipChanged(&state, wid: wid, spaceId: spaceId, added: added, now: now,
                inSpaceTransition: inSpaceTransition)
        case .spaceTransitionStarted:
            state.carried.deferredSpaceJoins = []
            state.carried.moveDiscoveryAt.removeAll()
            state.carried.standaloneSpaceDepartures.removeAll()
            state.carried.newTabBarObservedAt.removeAll()
            // Repainting before the Space animation settles would expose transient surfaces and stale memberships.
            return [.refreshSpacesTopology]
        case .spaceChangeSettled:
            return spaceChangeSettled(&state)
        case .appActivated(let pid, _):
            return appActivated(&state, pid: pid)
        case .discoveryLanded(let wid, let discovery):
            return discoveryLanded(&state, wid: wid, discovery)
        case .titleAndTabsRead(let wid, let tabGroup, let reconcileTabs, let changedSoFar, let requestedAt):
            return titleAndTabsRead(&state, wid: wid, tabGroup: tabGroup,
                reconcileTabs: reconcileTabs, changedSoFar: changedSoFar, requestedAt: requestedAt)
        case .axFocusedWindowRead:
            return []
        case .axFocusedWindowReadFailed:
            return []
        case .windowServerStateRead(let snapshots):
            return windowServerStateRead(&state, snapshots)
        case .spacesSynced(let readings, let topologyChanged):
            return spacesSynced(&state, readings, topologyChanged: topologyChanged)
        case .livenessConfirmedDead(let wid):
            guard let i = state.windowIndex(wid), state.windows[i].lifecycle.acceptsLivenessCheck else { return [] }
            state.windows[i].lifecycle = .confirmedClosed
            return [.log(state.removalLog(wid, reason: "axElementDead")), .removeWindow(wid)]
                + refrontAfterFocusedWindowBecomesUnavailable(&state, wid: wid)
        case .axElementEnded(let wid):
            guard let i = state.windowIndex(wid), state.windows[i].lifecycle == .alive else { return [] }
            state.windows[i].lifecycle = .axElementEnded
            return [.log("lifecycle #\(wid) axElementEnded"), .reconcileAxElementEnd(wid)]
        case .axElementReconciled(let wid, let verdict):
            guard let i = state.windowIndex(wid), state.windows[i].lifecycle == .axElementEnded else { return [] }
            switch verdict {
            case .replacementFound:
                state.windows[i].lifecycle = .alive
                return [.log("lifecycle #\(wid) replacementFound")]
            case .inconclusive:
                state.windows[i].lifecycle = .replacementPending
                return [.log("lifecycle #\(wid) replacementPending")]
            case .confirmedClosed:
                state.windows[i].lifecycle = .confirmedClosed
                return [.log(state.removalLog(wid, reason: "axDestroyReconciled")), .removeWindow(wid)]
                    + refrontAfterFocusedWindowBecomesUnavailable(&state, wid: wid)
            }
        case .cgsWindowListsRead(let visible, let all, let queried):
            return cgsWindowListsRead(&state, visible: visible, all: all, queried: queried)
        case .zOrderRead(let widsTopFirst):
            let changed = state.seedFocusOrderFromZOrder(widsTopFirst)
            guard !changed.isEmpty else { return [] }
            return [.log("zOrder seed reordered \(changed.count) never-focused window(s)"),
                    .refreshUi(wids: changed, onlyWhileSwitcherOpen: true)]
        case .attentionCommitted(let wid, let observed, let at):
            return attentionCommitted(&state, wid: wid, observed: observed, at: at)
        case .holdReleaseCheck(let wid, let attempt):
            return holdReleaseCheck(&state, wid: wid, attempt: attempt)
        case .dragOutCheck(let wid, let previousRepWid, let attempt, let attendedWid):
            return dragOutCheck(&state, wid: wid, previousRepWid: previousRepWid, attempt: attempt, attendedWid: attendedWid)
        case .standaloneTabCheck(let wid, let siblingWid, let phase):
            return standaloneTabCheck(&state, wid: wid, siblingWid: siblingWid, phase: phase)
        }
    }

    private static func orderedInPhantomEdge(_ state: inout TrackedWindowState, wid: CGWindowID,
                                             _ write: (inout TrackedWindowState, Int) -> Void) -> [ReducerEffect] {
        guard let i = state.windowIndex(wid) else { return [] }
        let before = state.isPhantom(state.windows[i])
        write(&state, i)
        guard state.isPhantom(state.windows[i]) != before, !state.windows[i].isWindowlessApp else { return [] }
        let pid = state.windows[i].pid
        if before { return [.removeWindowlessPlaceholder(pid: pid)] }
        return appHasRealWindow(state, pid: pid) ? [] : [.addWindowlessPlaceholder(pid: pid)]
    }

    // A rejected auxiliary panel can move every frame (#6147). Reserve the attempt before starting the async lookup.
    private static func reserveGeometryDiscovery(_ state: inout TrackedWindowState, wid: CGWindowID,
                                                 resized: Bool) -> Bool {
        if resized {
            state.carried.moveDiscoveryAt.removeValue(forKey: wid)
            return true
        }
        if let previous = state.carried.moveDiscoveryAt[wid], state.now - previous < 1 { return false }
        state.carried.moveDiscoveryAt = state.carried.moveDiscoveryAt.filter { state.now - $0.value < 1 }
        // Some surfaces never emit a destroy. Expiration is lazy; the hard cap also bounds a burst of new wids.
        if state.carried.moveDiscoveryAt.count >= 256,
           let oldest = state.carried.moveDiscoveryAt.min(by: { $0.value < $1.value })?.key {
            state.carried.moveDiscoveryAt.removeValue(forKey: oldest)
        }
        state.carried.moveDiscoveryAt[wid] = state.now
        return true
    }

    private static func windowOrderedIn(_ state: inout TrackedWindowState, wid: CGWindowID,
                                        now: TimeInterval, inSpaceTransition: Bool) -> [ReducerEffect] {
        state.carried.moveDiscoveryAt[wid] = nil
        state.carried.offScreen.remove(wid)
        guard let i = state.windowIndex(wid) else {
            guard !inSpaceTransition else { return [] }
            if state.carried.recentlyCreated[wid] == .created {
                state.carried.recentlyCreated[wid] = .orderedIn
            }
            // Reopening WeChat from the tray reuses the same ID. The order-in can be the only event (#5785).
            if state.carried.pendingFocusPromotion[wid] == nil, let frontmostPid = state.frontmostPid {
                state.carried.pendingFocusPromotion[wid] = .orderedIn(at: now, frontmostPid: frontmostPid)
            }
            return [.discoverWindow(wid: wid)]
        }
        // A Space switch also orders in every visible window. This alone cannot establish focus.
        var effects: [ReducerEffect] = [.queryWindowServerState(wids: [wid])]
        effects += orderedInPhantomEdge(&state, wid: wid) { $0.windows[$1].isOrderedIn = true }
        effects.append(.readTitleAndTabs(wid: wid, readTabs: false))
        guard state.windows[i].isMinimized else { return effects }
        state.windows[i].isMinimized = false
        effects.append(.log("unminimized #\(wid) (ws orderedIn while flagged minimized)"))
        effects += reconcile(&state)
        // The minimized badge can disappear immediately. Capturing mid-animation returns a scaled-down window.
        effects.append(.refreshUi(wids: [], onlyWhileSwitcherOpen: true))
        effects.append(.deferCaptureUntilRestoreEnds(wid: wid))
        return effects
    }

    private static func holdThroughDiscoveryIfReplaced(_ state: inout TrackedWindowState,
                                                       wid: CGWindowID) -> [ReducerEffect] {
        guard let window = state.window(wid), !anotherTabIsHeld(state, window),
              !TabGroupResolver.hasPresentableReplacement(for: state.tabWindow(window),
                  among: state.windows.filter { $0.pid == window.pid && $0.wid != nil }.map { state.tabWindow($0) }),
              TabGroupResolver.shouldHoldVisibleThroughDiscovery(
                  isTabbed: state.isTabbed(window), becomesSpaceless: true,
                  hadRecentWindowCreate: state.carried.lastCreation?.recent(at: state.now) != nil,
                  hadRecentUntrackedSpaceJoin:
                      state.carried.lastVisibleJoin?.recent(at: state.now) != nil) else { return [] }
        state.held.insert(wid)
        return [.log("hold-visible #\(wid) (removed before discovery)"), .scheduleHoldReleaseCheck(wid: wid, attempt: 0)]
    }

    // A burst of new tabs can leave multiple predecessors with identical geometry awaiting discovery.
    private static func anotherTabIsHeld(_ state: TrackedWindowState, _ window: TrackedWindow) -> Bool {
        guard let size = window.size else { return false }
        return state.held.contains { wid in
            wid != window.wid && state.window(wid).map { $0.pid == window.pid && $0.size == size } ?? false
        }
    }

    // Closing a window can leave another app second in the list while focus stays with the first app.
    private static func refrontAfterFocusedWindowBecomesUnavailable(_ state: inout TrackedWindowState,
                                                                    wid: CGWindowID) -> [ReducerEffect] {
        guard let window = state.window(wid), window.lastFocusOrder == 0,
              let pid = state.frontmostPid, window.pid == pid else { return [] }
        let successor = state.windows
            .filter { $0.wid != nil && $0.wid != wid && $0.pid == pid && !$0.isWindowlessApp
                && !$0.isMinimized && !state.isTabbed($0) && !state.isPhantom($0) }
            .min { $0.lastFocusOrder < $1.lastFocusOrder }
        guard let successorWid = successor?.wid else { return [] }
        return applyFocusAndBump(&state, wid: successorWid, at: nil, .structuralRepair)
    }

    private static func attentionCommitted(_ state: inout TrackedWindowState, wid: CGWindowID,
                                           observed: CGWindowID, at: TimeInterval) -> [ReducerEffect] {
        var effects = [ReducerEffect]()
        var target = wid
        if observed != wid, state.window(observed) != nil,
           let group = state.groups.groupId(of: observed), state.groups.groupId(of: wid) == group {
            effects += state.setGroupRepresentative(observed, reason: "semanticTab").logs.map { .log($0) }
            target = observed
        }
        guard state.window(target) != nil else { return effects }
        effects += inheritHeldGroupAtAttention(&state, target: target)
        effects += applyFocusAndBump(&state, wid: target, at: at, .attentionReducer)
        normalizeGroupVisibility(&state, into: &effects)
        // A detach animation can leave alpha zero cached after the window becomes key. Attention invalidates
        // the in-flight visibility read, so request its replacement without inventing an opaque alpha.
        if state.window(target)?.alpha == 0 {
            effects.append(.queryWindowServerState(wids: [target]))
        }
        return effects
    }

    // Finder can publish two fullscreen surfaces for one tab. The app’s focus answer identifies the replacement.
    private static func inheritHeldGroupAtAttention(_ state: inout TrackedWindowState,
                                                    target: CGWindowID) -> [ReducerEffect] {
        guard state.groups.groupId(of: target) == nil, let incoming = state.window(target) else { return [] }
        let incomingSpaces = Set(incoming.spaceIds)
        guard !incomingSpaces.isEmpty,
              let outgoing = state.held.compactMap({ state.window($0) }).filter({ candidate in
                  candidate.wid != target && candidate.pid == incoming.pid && !state.isTabbed(candidate)
                      && (!incomingSpaces.isDisjoint(with: candidate.spaceIds)
                          || candidate.lastLeftSpaceId.map(incomingSpaces.contains) == true)
              }).min(by: { $0.lastFocusOrder < $1.lastFocusOrder }),
              let outgoingWid = outgoing.wid else { return [] }
        // Entering fullscreen can also leave a window temporarily held and without a Space.
        guard let members = heldTabEvidence(state, outgoing: outgoingWid, target: target) else { return [] }
        let formed = state.formGroup([target] + members, representative: target, reason: "semanticHandover")
        return formed.logs.map { .log($0) }
    }

    private static func heldTabEvidence(_ state: TrackedWindowState, outgoing: CGWindowID,
                                        target: CGWindowID) -> [CGWindowID]? {
        if let members = state.groups.siblingWids(of: outgoing), members.count > 1 { return members }
        let linked = state.carried.pendingGroupInheritance.contains { key, members in
            let chain = Set(members + [key])
            return chain.contains(outgoing) && chain.contains(target)
        }
        return linked ? [outgoing] : nil
    }

    private static func applyFocusAndBump(_ state: inout TrackedWindowState, wid: CGWindowID,
                                          at: TimeInterval? = nil,
                                          _ source: AttentionWriteSource) -> [ReducerEffect] {
        var effects: [ReducerEffect] = [.applyFocus(wid), .log(state.mruBumpLog(wid, source))]
        if state.clearPhantomOnFocus(wid), let pid = state.window(wid)?.pid {
            effects.append(.removeWindowlessPlaceholder(pid: pid))
        }
        let toCapture = state.noteFocus(wid, at: at ?? state.now)
        effects.append(source == .attentionReducer ? .refreshUiImmediately(wids: toCapture)
            : .refreshUi(wids: toCapture, onlyWhileSwitcherOpen: false))
        return effects
    }

    private static func recordHandover(_ state: inout TrackedWindowState, wid: CGWindowID, spaceId: UInt64,
                                       added: Bool, now: TimeInterval, inSpaceTransition: Bool, into effects: inout [ReducerEffect]) {
        guard !inSpaceTransition else { return }
        if let i = state.windowIndex(wid) {
            if added { state.windows[i].replacedByWid = nil } else { state.windows[i].replacedWid = nil }
        }
        let half = TrackedWindowState.WindowMoment(wid: wid, at: now)
        let opposite = added ? state.carried.lastSpaceLeave[spaceId] : state.carried.lastSpaceJoin[spaceId]
        if added { state.carried.lastSpaceJoin[spaceId] = half } else { state.carried.lastSpaceLeave[spaceId] = half }
        guard let other = opposite?.recent(at: now), other.wid != wid else { return }
        let leftWid = added ? other.wid : wid
        let joinedWid = added ? wid : other.wid
        switch (state.windowIndex(leftWid), state.windowIndex(joinedWid)) {
        case let (leftIndex?, joinedIndex?):
            guard state.windows[leftIndex].pid == state.windows[joinedIndex].pid else { return }
            state.windows[leftIndex].replacedByWid = joinedWid
            state.windows[joinedIndex].replacedWid = leftWid
            applyKnownTabHandover(&state, joined: joinedWid, left: leftWid, into: &effects)
        case (_?, nil):
            state.carried.pendingHandoverEdge[joinedWid] = .joined(after: leftWid)
        case (nil, _?):
            state.carried.pendingHandoverEdge[leftWid] = .left(before: joinedWid)
        case (nil, nil): return
        }
        // A separate Finder window can open within the pairing window of a completed tab switch.
        state.carried.lastSpaceJoin.removeValue(forKey: spaceId)
        state.carried.lastSpaceLeave.removeValue(forKey: spaceId)
    }

    @discardableResult
    private static func applyPendingHandoverEdge(_ state: inout TrackedWindowState, wid: CGWindowID) -> CGWindowID? {
        guard let pending = state.carried.pendingHandoverEdge.removeValue(forKey: wid),
              let mine = state.windowIndex(wid), let theirs = state.windowIndex(pending.partnerWid),
              state.windows[mine].pid == state.windows[theirs].pid else { return nil }
        if case .joined = pending {
            state.windows[mine].replacedWid = pending.partnerWid
            state.windows[theirs].replacedByWid = wid
            return pending.partnerWid
        }
        state.windows[mine].replacedByWid = pending.partnerWid
        state.windows[theirs].replacedWid = wid
        return nil
    }

    // Finder can reuse tab titles and leave stale positions on background tabs. Paired Space events arrive before the first post-click AX read.
    private static func applyKnownTabHandover(_ state: inout TrackedWindowState, joined: CGWindowID,
                                              left: CGWindowID, into effects: inout [ReducerEffect]) {
        guard let departing = state.window(left), !departing.isFullscreen, let bar = departing.tabGroupObservation.token,
              let arriving = state.window(joined), !arriving.isFullscreen, arriving.tabGroupObservation != .standalone else { return }
        if let incomingBar = arriving.tabGroupObservation.token, incomingBar != bar { return }
        if arriving.tabGroupObservation.token == bar, state.frontmostPid == arriving.pid, departing.lastFocusOrder == 0 {
            effects.append(contentsOf: applyFocusAndBump(&state, wid: joined, .structuralRepair))
        }
        guard let inferred = state.groups.siblingWids(of: joined), !inferred.contains(left),
              inferred.contains(where: { wid in
                  guard wid != joined, let other = state.window(wid), other.isOrderedIn,
                        let otherBar = other.tabGroupObservation.token else { return false }
                  return otherBar != bar
              }) else { return }
        let members = state.groups.siblingWids(of: left) ?? [left]
        effects.append(contentsOf: state.formGroup([joined] + members, representative: joined, reason: "tabHandover").logs.map { .log($0) })
    }

    private static func spaceMembershipChanged(_ state: inout TrackedWindowState, wid: CGWindowID, spaceId: UInt64,
                                               added: Bool, now: TimeInterval,
                                               inSpaceTransition: Bool) -> [ReducerEffect] {
        var effects = [ReducerEffect]()
        guard spaceId != 0, spaceId != .max else { return [] }
        // Moving to a new Space can report the old departure last. It cannot replace a tab on either Space.
        if !added, case .joined(let destination) = state.carried.untrackedMembership[wid],
           destination != spaceId, state.window(wid) == nil {
            return [.log("removed untracked#\(wid) space=\(spaceId) (moved, kept pending)")]
        }
        recordHandover(&state, wid: wid, spaceId: spaceId, added: added, now: now,
                       inSpaceTransition: inSpaceTransition, into: &effects)
        guard let window = state.window(wid) else {
            if added {
                if case .left = state.carried.pendingHandoverEdge[wid] { state.carried.pendingHandoverEdge[wid] = nil }
                state.carried.untrackedMembership[wid] = .joined(spaceId)
                if inSpaceTransition { state.carried.deferredSpaceJoins?.insert(wid) }
                state.carried.lastUntrackedJoin = .init(wid: wid, at: now)
                armInheritanceAfterJoin(&state, joiner: wid)
                if state.visibleSpaces.contains(spaceId) {
                    state.carried.lastVisibleJoin = state.carried.lastUntrackedJoin
                    // A fullscreen switch to a reused tab ID can emit just this Space join.
                    if !inSpaceTransition { state.carried.pendingFocusPromotion[wid] = .visibleSpaceJoin }
                    if !inSpaceTransition || state.carried.deferredSpaceJoins == nil {
                        effects.append(.discoverWindow(wid: wid))
                    }
                }
            } else {
                state.carried.untrackedMembership[wid] = .departed(spaceId)
                state.carried.recentlyCreated[wid] = nil
                // The departure itself may have completed a handover. Only a pending arrival is stale.
                if case .joined = state.carried.pendingHandoverEdge[wid] { state.carried.pendingHandoverEdge[wid] = nil }
                state.carried.pendingFocusPromotion.removeValue(forKey: wid)
                // During a Space animation a tab can leave and return. Keep its membership until an actual successor appears.
                if let carried = state.carried.pendingGroupInheritance[wid] {
                    if let successor = state.carried.successor(to: wid, on: spaceId, at: now,
                                                               isUntracked: { state.window($0) == nil }) {
                        state.carried.pendingGroupInheritance.removeValue(forKey: wid)
                        state.carried.pendingGroupInheritance[successor] = carried + [wid]
                        effects.append(.log("inheritance #\(wid) → #\(successor) members=\(carried)"))
                    }
                }
            }
            effects.append(.log("\(added ? "added" : "removed") untracked#\(wid) space=\(spaceId)"))
            return effects
        }
        let isTabbedBefore = state.isTabbed(window)
        state.carried.standaloneSpaceDepartures[wid] = nil
        if !added, !inSpaceTransition, !isTabbedBefore, window.tabCount == 0,
           !window.isMinimized, !window.isFullscreen, !window.spaceIsBorrowed, window.spaceIds == [spaceId] {
            state.carried.standaloneSpaceDepartures = state.carried.standaloneSpaceDepartures.filter {
                now - $0.value < mergeDepartureWindow
            }
            state.carried.standaloneSpaceDepartures[wid] = now
        }
        effects.append(.log("\(added ? "added" : "removed") tracked#\(wid) space=\(spaceId) isTabbed=\(isTabbedBefore) sp\(window.spaceIds)"))
        if let i = state.windowIndex(wid) {
            state.windows[i].lastLeftSpaceId = added ? nil : spaceId
        }
        if !added,
           TabGroupResolver.shouldHoldVisibleThroughDiscovery(
               isTabbed: isTabbedBefore,
               becomesSpaceless: window.spaceIds.allSatisfy { $0 == spaceId },
               hadRecentWindowCreate: state.carried.lastCreation?.recent(at: now) != nil,
               hadRecentUntrackedSpaceJoin: state.carried.lastVisibleJoin?.recent(at: now) != nil) {
            effects.append(.log("hold-visible #\(wid) space=\(spaceId) (recent create)"))
            state.held.insert(wid)
            // Fullscreen Finder tabs expose no AX tab bar, and siblings can retain their pre-fullscreen sizes.
            if let joiner = exactUntrackedSuccessor(of: wid, in: state) {
                armInheritanceAfterJoin(&state, joiner: joiner)
            } else if let joiner = state.carried.lastVisibleJoin?.recent(at: now)?.wid, joiner != wid,
               state.carried.untrackedMembership[joiner] == .joined(spaceId),
               state.carried.pendingGroupInheritance[joiner] == nil,
               state.window(joiner) == nil {
                let members = state.groups.siblingWids(of: wid) ?? [wid]
                state.carried.pendingGroupInheritance[joiner] = members
            }
            effects.append(.scheduleHoldReleaseCheck(wid: wid, attempt: 0))
        }
        let wasOffScreenTab = !window.isOrderedIn && window.placement.canBorrow
            && state.visibleSpaces.contains(spaceId)
        let inactiveTabBecameActive = added && (isTabbedBefore || wasOffScreenTab)
            && state.frontmostPid == window.pid
        let delta = state.applySpaceMembershipDelta(wid, spaceId: spaceId, added: added)
        if delta.changed {
            effects.append(.updateScreenId(wid))
            if delta.unphantomedRealWindow { effects.append(.removeWindowlessPlaceholder(pid: window.pid)) }
            effects.append(contentsOf: reconcile(&state))
            effects.append(.refreshUi(wids: [wid], onlyWhileSwitcherOpen: true))
        }
        if !added, state.window(wid)?.spaceIds.isEmpty == true, !inSpaceTransition {
            effects.append(contentsOf: reconcileTabsForAppEffects(state, pid: window.pid))
        }
        // Finder can keep old tab elements alive and accessible after a fullscreen switch.
        if inactiveTabBecameActive {
            let previousRepWid = state.groups.group(of: wid)?.representative
            effects.append(contentsOf: state.setGroupRepresentative(wid, reason: "joinedSpace").logs.map { .log($0) })
            if let members = state.groups.siblingWids(of: wid) {
                showAsGroupRepresentative(&state, repWid: wid, memberWids: members, into: &effects)
            }
            if let previousRepWid, previousRepWid != wid {
                // A background tab can retain its previous position for ~215 ms after a switch. Refresh both frames before testing separation.
                effects.append(.queryWindowServerState(wids: [wid, previousRepWid]))
                effects.append(.scheduleDragOutCheck(wid: wid, previousRepWid: previousRepWid, attempt: 0))
            }
            effects.append(contentsOf: applyFocusAndBump(&state, wid: wid, at: now, .structuralRepair))
            effects.append(contentsOf: reconcileTabsForAppEffects(state, pid: window.pid))
        }
        return effects
    }

    private static func exactUntrackedSuccessor(of wid: CGWindowID, in state: TrackedWindowState) -> CGWindowID? {
        state.carried.pendingHandoverEdge.first { joiner, edge in
            edge == .joined(after: wid) && state.window(joiner) == nil
        }?.key
    }

    private static func armInheritanceAfterJoin(_ state: inout TrackedWindowState, joiner: CGWindowID) {
        guard case .joined(let departing) = state.carried.pendingHandoverEdge[joiner],
              state.held.contains(departing) else { return }
        var members = state.groups.siblingWids(of: departing) ?? [departing]
        if let prior = state.carried.pendingGroupInheritance[joiner], prior.contains(departing) {
            for wid in prior where state.window(wid) == nil {
                if case .departed = state.carried.untrackedMembership[wid] { members.append(wid) }
            }
        }
        state.carried.pendingGroupInheritance[joiner] = members
    }

    // In fullscreen the tab bar can be unavailable. Geometry reconciliation still runs on Space changes.
    static func reconcileTabsForAppEffects(_ state: TrackedWindowState, pid: pid_t) -> [ReducerEffect] {
        state.windows.compactMap { w in
            guard w.pid == pid, let wid = w.wid, !w.isWindowlessApp, !w.isFullscreen,
                  !w.spaceIds.isEmpty, !state.isTabbed(w) else { return nil }
            return .readTitleAndTabs(wid: wid, readTabs: true)
        }
    }

    private static func spaceChangeSettled(_ state: inout TrackedWindowState) -> [ReducerEffect] {
        let trackedWids = state.windows.compactMap { $0.isWindowlessApp ? nil : $0.wid }
        var effects: [ReducerEffect] = [.refreshSpacesTopologyAndSync,
                                        .queryWindowServerState(wids: trackedWids),
                                        .checkShortcutsForFocusedWindow,
                                        .refreshUi(wids: widsOnVisibleSpaces(state), onlyWhileSwitcherOpen: false)]
        // A newly launched app can open all its windows while create events are muted.
        // A background window may never send another signal (WL-30).
        guard var joins = state.carried.deferredSpaceJoins else { return effects }
        state.carried.deferredSpaceJoins = nil
        guard !joins.isEmpty else { return effects }
        joins.subtract(trackedWids)
        for wid in joins.sorted() {
            guard case .joined(let space) = state.carried.untrackedMembership[wid],
                  state.visibleSpaces.contains(space) else { continue }
            effects.append(.discoverWindow(wid: wid))
        }
        return effects
    }

    private static func widsOnVisibleSpaces(_ state: TrackedWindowState) -> [CGWindowID] {
        state.windows.filter { $0.spaceIds.contains { state.visibleSpaces.contains($0) } }.compactMap { $0.wid }
    }

    private static func appActivated(_ state: inout TrackedWindowState, pid: pid_t) -> [ReducerEffect] {
        state.frontmostPid = pid
        guard let toCapture = state.noteWindowlessFocus(pid, at: state.now) else { return [] }
        return [.log("mru windowless pid=\(pid) by=activation"),
                .refreshUi(wids: toCapture, onlyWhileSwitcherOpen: true)]
    }

    // An attention candidate can already be tracked when its first Space observation arrives.
    private static func recordFirstSpaceMembership(_ state: inout TrackedWindowState, wid: CGWindowID, pid: pid_t,
                                                   spaceMembership: SpaceMembershipObservation,
                                                   isOrderedIn: Bool) -> [ReducerEffect] {
        guard let i = state.windowIndex(wid), state.windows[i].spaceMembershipObservation == .unavailable,
              let queried = spaceMembership.spaceIds else { return [] }
        state.windows[i].spaceMembershipObservation = spaceMembership
        guard !queried.isEmpty || !isOrderedIn else { return [] }
        let r = state.applyWindowSpaces(wid, spaceIds: queried)
        return [.updateScreenId(wid)] + (r.unphantomedRealWindow ? [.removeWindowlessPlaceholder(pid: pid)] : [])
    }

    private static func discoveryLanded(_ state: inout TrackedWindowState, wid: CGWindowID,
                                        _ discovery: WindowDiscovery) -> [ReducerEffect] {
        guard case .admitted(let change, let presence, let tabGroup) = discovery else {
            // A custom AX root may lack geometry at creation and become admissible on its first move.
            guard state.carried.recentlyCreated[wid] == nil else { return [] }
            state.carried.untrackedMembership[wid] = nil
            state.carried.pendingFocusPromotion[wid] = nil
            state.carried.pendingHandoverEdge[wid] = nil
            state.carried.pendingGroupInheritance[wid] = nil
            return []
        }
        state.carried.moveDiscoveryAt[wid] = nil
        let membership = state.carried.untrackedMembership.removeValue(forKey: wid)
        guard let window = state.window(wid) else { return [] }
        let newlyTracked = change == .inserted
        let adoptedAsInactiveTab = presence == .inactiveTab
        let spaceMembership = presence.spaces
        let isOrderedIn = presence.isOrderedIn
        let wasRemovedFromSpaceWhileUntracked = membership?.wasRemoved(before: spaceMembership) == true
        let tabTitles = tabGroup.titles
        let tabGroupToken = tabGroup.token
        recordTabObservation(&state, wid: wid, observation: tabGroup, discoveredInactive: adoptedAsInactiveTab)
        var effects = [ReducerEffect]()
        let creation = newlyTracked ? state.carried.recentlyCreated.removeValue(forKey: wid) : nil
        let justCreated = creation != nil
        var replacedOnArrival: CGWindowID?
        if newlyTracked {
            replacedOnArrival = applyPendingHandoverEdge(&state, wid: wid)
            let replacedAnother = replacedOnArrival != nil || state.carried.pendingGroupInheritance[wid] != nil
            if let at = state.carried.pendingFocusPromotion.removeValue(forKey: wid)?.timeForDiscovery(
                pid: window.pid, created: justCreated, replacedAnother: replacedAnother, now: state.now) {
                effects.append(contentsOf: applyFocusAndBump(&state, wid: wid, at: at, .structuralRepair))
                if let members = state.groups.siblingWids(of: wid) {
                    showAsGroupRepresentative(&state, repWid: wid, memberWids: members, into: &effects)
                }
            }
            // Windows open at launch may never send an order-in. Later order-out and Space events supersede the first snapshot.
            if let i = state.windowIndex(wid) {
                state.windows[i].isOrderedIn = isOrderedIn
                    && !wasRemovedFromSpaceWhileUntracked
                    && !state.carried.offScreen.contains(wid)
                state.windows[i].spaceMembershipObservation = spaceMembership
                if case .departed(let space, _) = membership, adoptedAsInactiveTab || wasRemovedFromSpaceWhileUntracked {
                    state.windows[i].lastLeftSpaceId = space
                }
            }
            if adoptedAsInactiveTab {
                if let i = state.windowIndex(wid) {
                    let borrowed = state.activeTabSibling(of: state.windows[i])?.placement.borrowed
                    state.windows[i].placement = borrowed ?? SpacePlacement()
                }
                effects.append(.updateScreenId(wid))
            } else if wasRemovedFromSpaceWhileUntracked {
                // CGS can still report a background tab’s former Space even on a cold scan (#5830).
                let r = state.applyWindowSpaces(wid, spaceIds: [])
                effects.append(.updateScreenId(wid))
                if r.unphantomedRealWindow { effects.append(.removeWindowlessPlaceholder(pid: window.pid)) }
                effects.append(contentsOf: holdThroughDiscoveryIfReplaced(&state, wid: wid))
            } else if let queriedSpaceIds = spaceMembership.spaceIds, !queriedSpaceIds.isEmpty || !isOrderedIn {
                let r = state.applyWindowSpaces(wid, spaceIds: queriedSpaceIds)
                effects.append(.updateScreenId(wid))
                if r.unphantomedRealWindow { effects.append(.removeWindowlessPlaceholder(pid: window.pid)) }
            }
        } else if !adoptedAsInactiveTab {
            effects.append(contentsOf: recordFirstSpaceMembership(&state, wid: wid, pid: window.pid,
                spaceMembership: spaceMembership, isOrderedIn: isOrderedIn))
        }
        // A move after order-in can race the first description, leaving even a nonempty frame stale.
        // Recheck once on admission, without rereading every window's initial placement.
        let movedAfterOrderIn = creation == .geometryChanged && !adoptedAsInactiveTab
        if let i = state.windowIndex(wid), movedAfterOrderIn || !(state.windows[i].size.map { $0.width > 0 && $0.height > 0 } ?? false) {
            effects.append(.queryWindowServerState(wids: [wid]))
        }
        var tabStateChanged = false
        if tabTitles != nil || state.groups.siblingWids(of: wid) != nil {
            let r = updateTabState(&state, activeWid: wid, siblingTitles: tabTitles, tabGroupToken: tabGroupToken,
                activeIsNewlyDiscovered: justCreated)
            effects.append(contentsOf: r.effects)
            tabStateChanged = r.changed
        }
        if newlyTracked, state.carried.pendingGroupInheritance[wid] == nil,
           let replaced = replacedOnArrival, state.held.contains(replaced),
           let replacedWindow = state.window(replaced),
           !state.tabWindow(replacedWindow).isFullscreen,
           !(state.window(wid).map { state.tabWindow($0).isFullscreen } ?? true) {
            state.carried.pendingGroupInheritance[wid] = state.groups.siblingWids(of: replaced) ?? [replaced]
        }
        if newlyTracked, let inherited = state.carried.pendingGroupInheritance.removeValue(forKey: wid) {
            let members = inherited.filter { state.window($0).map { $0.pid == window.pid } ?? false }
            if !members.isEmpty {
                // An AX read during a cold scan can already have located more siblings than the outgoing tab knew.
                let alreadyGrouped = state.groups.siblingWids(of: wid) ?? []
                let formed = state.formGroup([wid] + members + alreadyGrouped, representative: wid,
                    reason: "mintedTabSwitch")
                effects.append(contentsOf: formed.logs.map { .log($0) })
                if let group = state.groups.groupId(of: wid) {
                    for pending in inherited where state.windowIndex(pending) == nil {
                        state.recordSuccessor(group, for: pending)
                    }
                }
                // A background tab may still have the frame it held before we subscribed to position changes.
                effects.append(.queryWindowServerState(wids: [wid] + members))
                effects.append(contentsOf: applyFocusAndBump(&state, wid: wid, at: state.now,
                    .structuralRepair))
                if let all = state.groups.siblingWids(of: wid) {
                    showAsGroupRepresentative(&state, repWid: wid, memberWids: all, into: &effects)
                }
            }
        }
        if newlyTracked, adoptedAsInactiveTab,
           case .departed(_, let group?) = membership,
           let successor = state.groups.records[group], let active = state.window(successor.representative),
           active.pid == window.pid,
           state.groups.admitInactive(wid, to: group) {
            effects.append(.log("late inactive tab #\(wid) joined g\(group)"))
        }
        if newlyTracked, adoptedAsInactiveTab, let owner = stackedTabOwner(state, wid) {
            let matched = updateTabState(&state, activeWid: owner.wid, siblingTitles: owner.tabGroupObservation.titles,
                                         tabGroupToken: owner.tabGroupObservation.token)
            effects.append(contentsOf: matched.effects)
        }
        // A new tab has no focus history. Record it before reconciliation elects the visible member by recency.
        if justCreated, !adoptedAsInactiveTab, let gid = state.groups.groupId(of: wid),
           state.window(wid)?.spaceIds.isEmpty == false {
            effects.append(contentsOf: applyFocusAndBump(&state, wid: wid, at: state.now, .structuralRepair))
            if let members = state.groups.records[gid]?.members {
                showAsGroupRepresentative(&state, repWid: wid, memberWids: members, into: &effects)
            }
        }
        if newlyTracked {
            effects.append(contentsOf: reconcile(&state,
                newlyDiscovered: adoptedAsInactiveTab || wasRemovedFromSpaceWhileUntracked ? nil : wid))
            if adoptedAsInactiveTab { effects.append(contentsOf: reconcileTabsForAppEffects(state, pid: window.pid)) }
            let w = state.window(wid)
            effects.append(.log("discovered new#\(wid) app=\(state.apps[window.pid]?.localizedName ?? "?") axTitles=\(tabTitles ?? []) isTabbed=\(w.map { state.isTabbed($0) } ?? false) siblings=\(state.groups.siblingWids(of: wid) ?? []) sp\(w?.spaceIds ?? []) pendingRemoval=\(wasRemovedFromSpaceWhileUntracked)\(adoptedAsInactiveTab ? " adoptedTab" : "")"))
            effects.append(.refreshUi(wids: [wid], onlyWhileSwitcherOpen: false))
        } else if tabStateChanged {
            effects.append(.refreshUi(wids: [wid], onlyWhileSwitcherOpen: true))
        }
        return effects
    }

    // Two tab bars can share a frame. Let a unique pending title claim a newly found
    // tab before geometry assigns it to the other bar and consumes an unrelated title.
    private static func stackedTabOwner(_ state: TrackedWindowState, _ wid: CGWindowID) -> TrackedWindow? {
        guard let tab = state.window(wid), !tab.title.isEmpty, !tab.isFullscreen, !tab.isMinimized,
              !tab.isOrderedIn, tab.tabGroupObservation == .unknown,
              tab.replacedByWid == nil, state.groups.groupId(of: wid) == nil,
              let origin = tab.position, let size = tab.size, size.width > 0, size.height > 0 else { return nil }
        let visible = state.windows.filter { other in
            other.pid == tab.pid && other.isOrderedIn && !other.isFullscreen && !other.isMinimized &&
                !other.spaceIsBorrowed && other.spaceIds.count == 1 && other.size == size &&
                other.tabGroupObservation.token != nil && !state.isTabbed(other) &&
                other.position.map { TabWindowOrigin.same($0, origin) } == true
        }
        guard visible.count > 1, let owner = visible.first(where: { $0.untrackedTabTitles.contains(tab.title) }),
              tab.lastLeftSpaceId.map({ owner.spaceIds.contains($0) }) != false,
              visible.allSatisfy({ $0.wid == owner.wid || ($0.spaceIds == owner.spaceIds &&
                  $0.tabGroupObservation.token != owner.tabGroupObservation.token &&
                  $0.tabGroupObservation.titles?.contains(tab.title) == false) }) else { return nil }
        return owner
    }

    private static func titleAndTabsRead(_ state: inout TrackedWindowState, wid: CGWindowID,
                                         tabGroup: TabGroupObservation, reconcileTabs: Bool,
                                         changedSoFar: Bool, requestedAt: TimeInterval?) -> [ReducerEffect] {
        guard state.window(wid) != nil else { return [] }
        var effects = [ReducerEffect]()
        var changed = changedSoFar
        var tabCountMoved = false
        if reconcileTabs { tabCountMoved = recordTabObservation(&state, wid: wid, observation: tabGroup) }
        let tabTitles = tabGroup.titles
        let tabGroupToken = tabGroup.token
        if reconcileTabs, tabTitles != nil || state.groups.siblingWids(of: wid) != nil {
            let r = updateTabState(&state, activeWid: wid, siblingTitles: tabTitles, tabGroupToken: tabGroupToken,
                                   requestedAt: tabCountMoved ? requestedAt : nil)
            effects.append(contentsOf: r.effects)
            if r.changed || tabCountMoved {
                changed = true
                effects.append(contentsOf: reconcile(&state))
            }
        }
        // Inactive tabs can keep reporting standalone until selected. A later tear-off can return the same answer.
        if reconcileTabs, tabGroup == .standalone, state.groups.groupId(of: wid) != nil {
            let siblingWid = standaloneSplitSibling(state, wid: wid)
            effects.append(.log("standalone #\(wid) peer=\(siblingWid.map { "#\($0)" } ?? "none") "
                + "members=[\(standaloneSplitFacts(state, wid: wid))]"))
            if let siblingWid {
                effects.append(.queryWindowServerState(wids: [wid, siblingWid]))
                effects.append(.scheduleStandaloneTabCheck(wid: wid, siblingWid: siblingWid, phase: .refreshFrames))
            }
        }
        if changed { effects.append(.refreshUi(wids: [wid], onlyWhileSwitcherOpen: true)) }
        return effects
    }

    private static func standaloneSplitFacts(_ state: TrackedWindowState, wid: CGWindowID) -> String {
        (state.groups.siblingWids(of: wid) ?? []).sorted().map { member -> String in
            guard let w = state.window(member) else { return "#\(member)gone" }
            let spaces = w.spaceMembershipObservation.spaceIds.map { "\($0)" } ?? "nil"
            return "#\(member)\(w.isOrderedIn ? "in" : "out")\(w.spaceIsBorrowed ? "borrowed" : "")sp\(spaces)"
        }.joined(separator: " ")
    }

    // A borrowed Space is display information. Only a WindowServer observation can establish physical separation.
    private static func standaloneSplitSibling(_ state: TrackedWindowState, wid: CGWindowID) -> CGWindowID? {
        guard let window = state.window(wid), window.isOrderedIn,
              let spaces = window.spaceMembershipObservation.spaceIds, !spaces.isEmpty,
              let siblings = state.groups.siblingWids(of: wid) else { return nil }
        return siblings.sorted().first { siblingWid in
            guard siblingWid != wid, let sibling = state.window(siblingWid), sibling.isOrderedIn,
                  let siblingSpaces = sibling.spaceMembershipObservation.spaceIds else { return false }
            return siblingSpaces.contains { spaces.contains($0) }
        }
    }

    static let transparentRereadLimit = 4

    private static func windowServerStateRead(_ state: inout TrackedWindowState, _ snapshots: [WsWindowSnapshot]) -> [ReducerEffect] {
        var changedAny = false
        var toCapture = [CGWindowID]()
        var focusRepairs = [ReducerEffect]()
        var placeholders = PlaceholderChanges()
        var rereads = [CGWindowID]()
        for snap in snapshots {
            guard let i = state.windowIndex(snap.wid) else { continue }
            let offScreen = state.carried.offScreen.contains(snap.wid)
            // Dock restore can leave both flags stale until the animation ends (~644 ms after order-in).
            let staleRestore = !snap.isVisible && snap.isMinimized && !offScreen
            let window = state.windows[i]
            let orderedIn = staleRestore ? window.isOrderedIn : snap.isVisible
            let minimized = snap.isMinimized && !offScreen ? window.isMinimized : snap.isMinimized
            let geometryChanged = snap.frame.map { window.position != $0.origin || window.size != $0.size } ?? false
            let opacityChanged = snap.alpha.map { $0 != window.alpha } ?? false
            let changed = geometryChanged || opacityChanged || window.isFullscreen != snap.isFullscreen
                || window.isOrderedIn != orderedIn || window.isMinimized != minimized
            if snap.isVisible, snap.alpha == 0 {
                let done = state.carried.transparentRereads[snap.wid, default: 0]
                if done < transparentRereadLimit {
                    state.carried.transparentRereads[snap.wid] = done + 1
                    rereads.append(snap.wid)
                }
            } else {
                state.carried.transparentRereads[snap.wid] = nil
            }
            if window.fullscreen == .mirrored { state.windows[i].fullscreen = .init(observed: snap.isFullscreen) }
            guard changed else { continue }
            changedAny = true
            var updated = window
            updated.apply(snap)
            updated.isOrderedIn = orderedIn
            updated.isMinimized = minimized
            let wasPhantom = state.isPhantom(window)
            state.windows[i] = updated
            if state.isPhantom(updated) != wasPhantom {
                placeholders.record(window, wasPhantom: wasPhantom)
            }
            if minimized && !window.isMinimized {
                focusRepairs += refrontAfterFocusedWindowBecomesUnavailable(&state, wid: snap.wid)
            }
            if snap.isVisible { toCapture.append(snap.wid) }
        }
        let later: [ReducerEffect] = rereads.isEmpty ? [] : [.queryWindowServerStateLater(wids: rereads)]
        guard changedAny else { return later }
        var effects = focusRepairs + reconcile(&state)
        effects += placeholders.effects(in: state)
        effects += later
        effects.append(.refreshUi(wids: toCapture, onlyWhileSwitcherOpen: true))
        return effects
    }

    private static func spacesSynced(_ state: inout TrackedWindowState, _ readings: SpaceReadings,
                                     topologyChanged: Bool) -> [ReducerEffect] {
        var effects = [ReducerEffect]()
        var changed = topologyChanged
        for index in state.windows.indices {
            let w = state.windows[index]
            guard let wid = w.wid else { continue }
            guard let widReport = readings[wid] else { continue }
            if case .contradicted = widReport {
                effects.append(.log("spacesSync keepPlaced #\(wid) sp\(w.spaceIds) (WindowServer places it, CGS named none)"))
                continue
            }
            guard case .reported(let answer) = widReport, answer.spaceIds != nil else { continue }
            let r = state.applyWindowSpaces(at: index, observation: answer)
            effects.append(.updateScreenId(wid))
            if r.unphantomedRealWindow { effects.append(.removeWindowlessPlaceholder(pid: w.pid)) }
            if r.changed { changed = true }
        }
        guard changed else { return effects }
        effects.append(contentsOf: reconcile(&state))
        effects.append(.refreshUi(wids: [], onlyWhileSwitcherOpen: true))
        return effects
    }

    private struct PlaceholderChanges {
        private var lost = Set<pid_t>()
        private var restored = Set<pid_t>()

        mutating func record(_ window: TrackedWindow, wasPhantom: Bool) {
            guard !window.isWindowlessApp else { return }
            if wasPhantom { restored.insert(window.pid) } else { lost.insert(window.pid) }
        }

        func effects(in state: TrackedWindowState) -> [ReducerEffect] {
            if lost.isEmpty { return restored.sorted().map { .removeWindowlessPlaceholder(pid: $0) } }
            var empty = lost
            for window in state.windows where !window.isWindowlessApp && empty.contains(window.pid) {
                if !state.isPhantom(window) { empty.remove(window.pid) }
                if empty.isEmpty { break }
            }
            return restored.subtracting(empty).sorted().map { .removeWindowlessPlaceholder(pid: $0) }
                + empty.sorted().map { .addWindowlessPlaceholder(pid: $0) }
        }
    }

    private static func cgsWindowListsRead(_ state: inout TrackedWindowState, visible: Set<CGWindowID>,
                                           all: Set<CGWindowID>, queried: Set<CGWindowID>) -> [ReducerEffect] {
        var effects = [ReducerEffect]()
        var changed = [CGWindowID]()
        var placeholders = PlaceholderChanges()
        for i in state.windows.indices {
            let window = state.windows[i]
            guard window.trackingSource != .native, let wid = window.wid, WindowNumber.isValid(wid),
                  let membership = PhantomWindowDetector.Membership(wid, queried: queried, all: all, visible: visible) else { continue }
            let facts = window.rawVisibility(isTabbed: state.groups.isTabbed(wid))
            let verdict = PhantomWindowDetector.cgsVerdict(facts, state.appState(window.pid), membership: membership,
                isOrderedIn: window.isOrderedIn, alpha: window.alpha, visibleSpaceIds: state.visibleSpaces)
            guard window.cgsPhantomLatch != verdict else { continue }
            let before = state.isPhantom(window)
            state.windows[i].cgsPhantomLatch = verdict
            let after = state.isPhantom(state.windows[i])
            guard after != before else { continue }
            effects.append(.log("PhantomDetect flip \(window.id) isPhantom=\(after) (inVisible=\(visible.contains(wid)) inAll=\(all.contains(wid)) isMinimized=\(window.isMinimized) isTabbed=\(facts.isTabbed) spaceIds=\(window.spaceIds))"))
            placeholders.record(window, wasPhantom: before)
            changed.append(wid)
        }
        guard !changed.isEmpty else { return [] }
        effects += placeholders.effects(in: state)
        effects.append(.refreshUi(wids: changed, onlyWhileSwitcherOpen: false))
        return effects
    }

    private static func appHasRealWindow(_ state: TrackedWindowState, pid: pid_t) -> Bool {
        state.windows.contains { $0.pid == pid && !$0.isWindowlessApp && !state.isPhantom($0) }
    }

    private static func holdReleaseCheck(_ state: inout TrackedWindowState, wid: CGWindowID, attempt: Int) -> [ReducerEffect] {
        guard state.held.contains(wid) else { return [] }
        guard let window = state.window(wid) else {
            state.held.remove(wid)
            return []
        }
        let sameApp = state.windows.filter { $0.pid == window.pid && $0.wid != nil }
        guard TabGroupResolver.shouldReleaseHold(isTabbed: state.isTabbed(window),
                hasPresentableReplacement: TabGroupResolver.hasPresentableReplacement(
                    for: state.tabWindow(window), among: sameApp.map { state.tabWindow($0) }),
                attemptsExhausted: attempt >= TabRecheck.holdRetries) else {
            return [.scheduleHoldReleaseCheck(wid: wid, attempt: attempt + 1)]
        }
        state.held.remove(wid)
        guard !state.isTabbed(window) else { return [] }
        return [.refreshUi(wids: [wid], onlyWhileSwitcherOpen: true)]
    }

    private static func dragOutCheck(_ state: inout TrackedWindowState, wid: CGWindowID, previousRepWid: CGWindowID,
                                     attempt: Int, attendedWid: CGWindowID?) -> [ReducerEffect] {
        guard let window = state.window(wid), let prevRep = state.window(previousRepWid), window.pid == prevRep.pid,
              let gid = state.groups.groupId(of: wid) else { return [] }
        let movedSelectedTab = (window.tabGroupObservation.titles?.count ?? 0) > 1 && prevRep.tabGroupObservation == .standalone
        let keptFocus = attendedWid == previousRepWid && state.frontmostPid == prevRep.pid && state.mruFrontWid == wid
        guard let previousGroup = state.groups.groupId(of: previousRepWid) else {
            guard movedSelectedTab, keptFocus, state.groups.records[gid]?.representative == wid,
                  separateWindowsOnSameSpace(state, window, prevRep) else { return [] }
            return applyFocusAndBump(&state, wid: previousRepWid, .structuralRepair)
        }
        guard previousGroup == gid else { return [] }
        switch TabGroupResolver.dragOutVerdict(joiner: state.tabWindow(window),
                                               previousRepresentative: state.tabWindow(prevRep),
                                               groupMembers: Set(state.groups.records[gid]?.members ?? []),
                                               pairingWindowElapsed: TabRecheck.pairingElapsed(attempt: attempt)) {
        case .detached:
            if movedSelectedTab {
                var effects = standaloneTabCheck(&state, wid: previousRepWid, siblingWid: wid, phase: .confirmSeparation)
                guard state.groups.groupId(of: previousRepWid) == nil else {
                    return attempt < TabRecheck.dragRetries ? [.scheduleDragOutCheck(wid: wid, previousRepWid: previousRepWid, attempt: attempt + 1)] : []
                }
                if keptFocus {
                    effects += applyFocusAndBump(&state, wid: previousRepWid, .structuralRepair)
                }
                return effects
            }
            var effects: [ReducerEffect] = [.log("dragOut confirmed #\(wid) left the group of #\(previousRepWid)")]
            effects.append(contentsOf: state.removeFromGroup(wid, reason: "dragOut").map { .log($0) })
            effects.append(.refreshUi(wids: [wid, previousRepWid], onlyWhileSwitcherOpen: true))
            return effects
        case .keepGrouped:
            return []
        case .retry:
            return attempt < TabRecheck.dragRetries ? [.scheduleDragOutCheck(wid: wid, previousRepWid: previousRepWid, attempt: attempt + 1)] : []
        }
    }

    private static func standaloneTabCheck(_ state: inout TrackedWindowState, wid: CGWindowID,
                                           siblingWid: CGWindowID, phase: StandaloneTabCheck) -> [ReducerEffect] {
        guard let window = state.window(wid), let sibling = state.window(siblingWid),
              let gid = state.groups.groupId(of: wid), state.groups.groupId(of: siblingWid) == gid,
              window.tabGroupObservation == .standalone else { return [] }
        if phase == .refreshFrames {
            return [.queryWindowServerState(wids: [wid, siblingWid]),
                    .scheduleStandaloneTabCheck(wid: wid, siblingWid: siblingWid, phase: .confirmSeparation)]
        }
        guard separateWindowsOnSameSpace(state, window, sibling) else { return [] }
        var effects: [ReducerEffect] = [.log("standalone split confirmed #\(wid) from group peer #\(siblingWid)")]
        effects.append(contentsOf: state.removeFromGroup(wid, reason: "standaloneSplit").map { .log($0) })
        if let i = state.windowIndex(wid) { state.windows[i].tabCount = 0 }
        effects.append(contentsOf: reconcile(&state))
        effects.append(.refreshUi(wids: [wid, siblingWid], onlyWhileSwitcherOpen: true))
        return effects
    }

    private static func separateWindowsOnSameSpace(_ state: TrackedWindowState, _ window: TrackedWindow, _ sibling: TrackedWindow) -> Bool {
        guard window.isOrderedIn, sibling.isOrderedIn,
              let spaces = window.spaceMembershipObservation.spaceIds, !spaces.isEmpty,
              let siblingSpaces = sibling.spaceMembershipObservation.spaceIds,
              siblingSpaces.contains(where: { spaces.contains($0) }),
              let frame = TabGroupResolver.visibleFrame(state.tabWindow(window)),
              let peer = TabGroupResolver.visibleFrame(state.tabWindow(sibling)) else { return false }
        return frame != peer
    }

    static func reconcile(_ state: inout TrackedWindowState, newlyDiscovered: CGWindowID? = nil) -> [ReducerEffect] {
        var effects = [ReducerEffect]()
        inferTabGroupsByGeometry(&state, newlyDiscovered: newlyDiscovered, into: &effects)
        normalizeGroupVisibility(&state, into: &effects)
        mirrorActiveTabStateToInactiveTabs(&state)
        return effects
    }

    private static func inferTabGroupsByGeometry(_ state: inout TrackedWindowState, newlyDiscovered: CGWindowID?,
                                                 into effects: inout [ReducerEffect]) {
        let candidates = state.windows.filter { !$0.isWindowlessApp && !$0.isMinimized && $0.wid != nil && $0.size != nil }
        guard candidates.count > 1 else { return }
        let candidateWids = Set(candidates.compactMap { $0.wid })
        for group in TabGroupResolver.geometryGroups(candidates.map { state.tabWindow($0) }, newlyDiscovered: newlyDiscovered) {
            guard candidateWids.contains(group.visibleWid) else { continue }
            let visibleBar = observedBar(group.visibleWid, in: state)
            // A background Finder tab can report the origin of a different window of the same size.
            let background = group.backgroundWids.filter { wid in
                guard candidateWids.contains(wid) else { return false }
                if let visibleBar, let other = observedBar(wid, in: state), other != visibleBar { return false }
                guard let existing = state.groups.groupId(of: wid),
                      existing != state.groups.groupId(of: group.visibleWid),
                      let rep = state.groups.records[existing]?.representative, rep != wid,
                      let repWindow = state.window(rep), !repWindow.spaceIds.isEmpty else { return true }
                return false
            }
            guard !background.isEmpty else { continue }
            // Minimized and size-less members are absent from the geometry candidates.
            var wids = [group.visibleWid] + background
            let visibleTab = state.window(group.visibleWid).map { state.tabWindow($0) }
            var covered = Set(wids)
            var visited = Set<Int>()
            for w in wids {
                guard let gid = state.groups.groupId(of: w), visited.insert(gid).inserted,
                      let siblings = state.groups.records[gid]?.members else { continue }
                for m in siblings where covered.insert(m).inserted {
                    if let visibleBar, let other = observedBar(m, in: state), other != visibleBar { continue }
                    if let visibleTab, let member = state.window(m),
                       TabGroupResolver.isShownElsewhere(state.tabWindow(member), than: visibleTab) { continue }
                    wids.append(m)
                }
            }
            let formed = state.formGroup(wids, representative: group.visibleWid, reason: "geometry")
            effects.append(contentsOf: formed.logs.map { .log($0) })
            if group.visibleWid == newlyDiscovered {
                effects.append(.log("bumpElectedVisible #\(group.visibleWid) (newlyDiscovered took over group)"))
                effects += applyFocusAndBump(&state, wid: group.visibleWid, at: state.now, .structuralRepair)
            }
            guard let visible = state.window(group.visibleWid) else { continue }
            for wid in background {
                guard let i = state.windowIndex(wid), state.windows[i].placement.canBorrow else { continue }
                state.windows[i].placement = visible.placement.borrowed
            }
            effects.append(.log("geometryGroup \(state.apps[visible.pid]?.localizedName ?? "?") visible#\(group.visibleWid) sp\(visible.spaceIds) background=\(background)"))
        }
    }

    private static func observedBar(_ wid: CGWindowID, in state: TrackedWindowState) -> TabGroupToken? {
        guard let window = state.window(wid) else { return nil }
        guard window.tabGroupObservation == .unknown else { return window.tabGroupObservation.token }
        return window.replacedWid.flatMap { state.window($0)?.tabGroupObservation.token }
    }

    private static func normalizeGroupVisibility(_ state: inout TrackedWindowState, into effects: inout [ReducerEffect]) {
        for (_, group) in state.groups.records.sorted(by: { $0.key < $1.key }) {
            let wids = group.members
            let members = wids.compactMap { state.window($0) }.map { state.tabWindow($0) }
            guard members.count > 1 else { continue }
            guard let repWid = TabGroupResolver.groupRepresentative(members),
                  let rep = members.first(where: { $0.wid == repWid }) else { continue }
            for wid in TabGroupResolver.membersThatLeftGroup(
                visible: rep, members: members) {
                effects.append(contentsOf: state.removeFromGroup(wid, reason: "leftFullscreenGroup").map { .log($0) })
            }
            effects.append(contentsOf: state.setGroupRepresentative(repWid, reason: "normalize").logs.map { .log($0) })
            showAsGroupRepresentative(&state, repWid: repWid, memberWids: wids, into: &effects)
            if let placement = state.window(repWid)?.placement, !placement.ids.isEmpty {
                for wid in wids where wid != repWid {
                    guard let i = state.windowIndex(wid), state.windows[i].spaceIds.isEmpty else { continue }
                    state.windows[i].placement = placement.borrowed
                    effects.append(.updateScreenId(wid))
                }
            }
        }
    }

    private static func showAsGroupRepresentative(_ state: inout TrackedWindowState, repWid: CGWindowID,
                                                  memberWids: [CGWindowID], into effects: inout [ReducerEffect]) {
        guard let ri = state.windowIndex(repWid) else { return }
        // All siblings can have borrowed Spaces during a tab switch. A known departure constrains which Space is plausible.
        if state.windows[ri].spaceIds.isEmpty,
           let src = memberWids.compactMap({ state.window($0) }).first(where: { m in
               !m.spaceIds.isEmpty
                   && (state.windows[ri].lastLeftSpaceId.map { m.spaceIds.contains($0) } ?? true)
           }),
           src.wid != repWid {
            state.windows[ri].placement = src.placement.borrowed
        }
        state.windows[ri].cgsPhantomLatch = false
        if !state.windows[ri].hasThumbnail,
           let src = memberWids.compactMap({ state.window($0) }).first(where: { $0.hasThumbnail }),
           let srcWid = src.wid {
            state.windows[ri].hasThumbnail = true
            effects.append(.copyThumbnail(from: srcWid, to: repWid))
        }
    }

    // Only the visible tab receives WindowServer geometry events.
    private static func mirrorActiveTabStateToInactiveTabs(_ state: inout TrackedWindowState) {
        for i in state.windows.indices where state.isTabbed(state.windows[i]) {
            guard let active = state.activeTabSibling(of: state.windows[i]) else { continue }
            // A mirrored fullscreen flag must never count as a physical fullscreen observation.
            if state.windows[i].isFullscreen != active.isFullscreen {
                state.windows[i].fullscreen = active.isFullscreen ? .mirrored : .windowed
            }
            state.windows[i].isMinimized = active.isMinimized
        }
    }

    @discardableResult
    private static func recordTabObservation(_ state: inout TrackedWindowState, wid: CGWindowID,
                                             observation: TabGroupObservation, discoveredInactive: Bool = false) -> Bool {
        guard let i = state.windowIndex(wid) else { return false }
        // Finder only exposes the bar on the active tab. A missing bar on an inactive tab
        // must not veto a later handover that corrects its stale frame.
        if observation == .standalone, discoveredInactive ||
            (!state.windows[i].isOrderedIn && state.windows[i].spaceIsBorrowed && state.groups.isTabbed(wid)) {
            return false
        }
        let before = state.windows[i].tabCount
        if observation != .unknown { state.windows[i].tabGroupObservation = observation }
        if observation == .standalone { state.windows[i].untrackedTabTitles = [] }
        if let titles = observation.titles, titles.count > 1 {
            state.windows[i].tabCount = titles.count
            if before <= 1, titles.count >= 3, observation.token != nil {
                state.carried.newTabBarObservedAt = state.carried.newTabBarObservedAt.filter {
                    state.now - $0.value < mergeDepartureWindow
                }
                state.carried.newTabBarObservedAt[wid] = state.now
            }
        } else if observation == .standalone, state.groups.groupId(of: wid) == nil {
            state.windows[i].tabCount = 0
            state.carried.newTabBarObservedAt[wid] = nil
        }
        return state.windows[i].tabCount != before
    }

    static func updateTabState(_ state: inout TrackedWindowState, activeWid: CGWindowID?, siblingTitles: [String]?,
                               tabGroupToken: TabGroupToken? = nil,
                               activeIsNewlyDiscovered: Bool = false,
                               requestedAt: TimeInterval? = nil) -> (changed: Bool, effects: [ReducerEffect]) {
        var effects = [ReducerEffect]()
        var changed = false
        guard let titles = siblingTitles else {
            // Terminal can temporarily lose its tab bar while animating a switch.
            let siblings = activeWid.flatMap { state.groups.siblingWids(of: $0) } ?? []
            effects.append(.log("updateState active#\(activeWid ?? 0) nilTitles keptGroup siblings=\(siblings)"))
            return (changed, effects)
        }
        guard let activeWid, let index = state.windowIndex(activeWid) else { return (changed, effects) }
        let active = state.windows[index]
        let pid = active.pid
        state.groups.recordToken(tabGroupToken, for: activeWid)
        let sameApp = state.windows.filter { $0.pid == pid && $0.wid != nil }
        if tabGroupToken != nil, let merged = mergedStandaloneWindows(state, active, sameApp, titles.count, requestedAt) {
            state.windows[index].untrackedTabTitles = []
            state.carried.newTabBarObservedAt[activeWid] = nil
            let formed = state.formGroup([activeWid] + merged, representative: activeWid, reason: "mergeDepartures")
            return (formed.changed, formed.logs.map { .log($0) })
        }
        let match = TabGroupResolver.matchSiblings(active: state.tabWindow(active), axTitles: titles,
            sameAppWindows: sameApp.map { state.tabWindow($0) }, activeIsNewlyDiscovered: activeIsNewlyDiscovered)
        // Some apps compose tab and window titles differently (#5785). Zero matches cannot disprove membership.
        let titlesNamedNothing = titles.count > 1 && match.matchedWids.isEmpty
        state.windows[index].untrackedTabTitles = match.untrackedTitles
        if !match.untrackedTitles.isEmpty {
            effects.append(.discoverInactiveTabs(requesterWid: activeWid))
        }
        if match.siblingWids.count > 1 {
            let memberSnapshots = match.siblingWids.compactMap { state.window($0) }.map { state.tabWindow($0) }
            let repWid = TabGroupResolver.groupRepresentative(memberSnapshots) ?? activeWid
            let inherited = state.carried.pendingGroupInheritance[activeWid]?.filter { state.window($0)?.pid == pid } ?? []
            let formed = state.formGroup(match.siblingWids + inherited, representative: repWid, reason: "axTitles")
            effects.append(contentsOf: formed.logs.map { .log($0) })
            if formed.changed { changed = true }
        } else if !titlesNamedNothing, state.groups.groupId(of: activeWid) != nil {
            effects.append(contentsOf: state.removeFromGroup(activeWid, reason: "axTitlesSolo").map { .log($0) })
            changed = true
        }
        let activeNow = state.window(activeWid) ?? active
        for wid in match.matchedWids {
            guard let i = state.windowIndex(wid) else { continue }
            if state.windows[i].spaceIds != activeNow.spaceIds { changed = true }
            state.windows[i].placement = activeNow.placement.borrowed
        }
        for wid in match.toUntabWids where !titlesNamedNothing {
            if state.groups.groupId(of: wid) != nil {
                effects.append(contentsOf: state.removeFromGroup(wid, reason: "axUntab").map { .log($0) })
                changed = true
            }
        }
        effects.append(.log("updateState active#\(activeWid)\(activeIsNewlyDiscovered ? " NEW" : "") tok=\(tabGroupToken.map(String.init) ?? "-") titles=\(titles) matched=\(match.matchedWids) untracked=\(match.untrackedTitles) untab=\(match.toUntabWids)\(titlesNamedNothing ? " namedNothing keptGroup" : "") changed=\(changed)"))
        return (changed, effects)
    }

    // Merge All Windows preserves the old frames until tabs settle.
    private static func mergedStandaloneWindows(_ state: TrackedWindowState, _ active: TrackedWindow,
                                                 _ sameApp: [TrackedWindow], _ count: Int,
                                                 _ requestedAt: TimeInterval?) -> [CGWindowID]? {
        guard count >= 3, let activeWid = active.wid, let observedAt = state.carried.newTabBarObservedAt[activeWid],
              state.now - observedAt < mergeDepartureWindow, state.frontmostPid == active.pid,
              state.groups.groupId(of: activeWid) == nil, active.isOrderedIn, !active.isFullscreen,
              !active.isMinimized, !active.spaceIsBorrowed, active.spaceIds.count == 1, let space = active.spaceIds.first,
              sameApp.allSatisfy({ $0.wid == activeWid || !$0.isOrderedIn || !$0.spaceIds.contains(space) }) else { return nil }
        // Only the first reply can describe a delayed merge, and only if the
        // native bar accounts for every tracked window of this app.
        let firstRead = requestedAt != nil && observedAt == state.now && sameApp.count == count
        let departures: [(wid: CGWindowID, at: TimeInterval)] = sameApp.compactMap { window in
            guard let wid = window.wid, wid != activeWid, !window.isOrderedIn, window.spaceIds.isEmpty,
                  window.lastLeftSpaceId == space, window.tabCount == 0, state.groups.groupId(of: wid) == nil,
                  !window.isMinimized, !window.isFullscreen, window.size != nil,
                  let at = state.carried.standaloneSpaceDepartures[wid],
                  abs(at - observedAt) < mergeDepartureWindow || (firstRead && at <= observedAt) else { return nil }
            return (wid, at)
        }
        let times = departures.map(\.at)
        guard departures.count == count - 1, let first = times.min(), let last = times.max(),
              last - first < recentPairingWindow, departures.contains(where: { state.window($0.wid)?.size != active.size }) else { return nil }
        if observedAt - first >= mergeDepartureWindow {
            // The entire burst must precede the request. Mixing fresh and stale
            // departures can pick up an unrelated window while the read is in flight.
            guard let start = requestedAt, last <= start, start - first < mergeDepartureWindow,
                  start <= observedAt, observedAt - start < maximumMergeReadAge else { return nil }
        }
        return departures.map(\.wid)
    }
}
