import Cocoa

class AttentionEngine {
    private static var driver = AttentionDriver()

    static var currentUserContext: CurrentUserContext { driver.attention.currentUserContext }

    static var previousWindowWhileConfirming: WindowIdentity? { driver.previousWindowWhileConfirming }

    static func lastAttendedWindow(_ pid: pid_t) -> WindowIdentity? {
        driver.attention.lastAttendedWindow(pid)
    }

    struct DispatchOutcome {
        var attention: (wid: CGWindowID, observed: CGWindowID)? = nil
        var readPid: pid_t? = nil
    }

    @discardableResult
    static func dispatched(_ input: ReducerInput, confirming selection: FocusGeneration? = nil) -> DispatchOutcome {
        if case .attentionCommitted = input { return DispatchOutcome() }
        if case let .axFocusedWindowRead(pid, wid, viaActivationRead) = input,
           Windows.byWindowId[WindowSurfaceInventory.representativeWid(wid)] == nil {
            withRepresentedWindow(wid, pid: pid, success: { TrackedWindowStateBridge.dispatch(input) }) {
                if viaActivationRead {
                    TrackedWindowStateBridge.dispatch(.axFocusedWindowReadFailed(pid: pid))
                }
            }
            return DispatchOutcome()
        }
        let context = context()
        let outcome = driver.decide(input, context: context, confirming: selection)
        guard let target = outcome.wid else { return DispatchOutcome(attention: nil, readPid: outcome.readPid) }
        PromptActivity.focusChanged()
        Windows.promoteAttentionEvidence(outcome.observedWid ?? target)
        let owner = Windows.byWindowId[target]?.application.process
        TrackingTelemetryRecorder.attentionCommitted(pid: owner?.pid ?? 0, wid: target,
            processGeneration: owner?.generation, source: provider(of: input),
            reason: AttentionDriver.reason(for: input), status: outcome.reason)
        return DispatchOutcome(attention: (target, outcome.observedWid ?? target), readPid: outcome.readPid)
    }

    // Overview dismissal and activation can arrive without a matching focus notification.
    static func readOnActivation(_ pid: pid_t, waitForNotification: Bool = true) {
        guard let process = Applications.tracked(pid)?.process else { return }
        guard driver.attention.focusedWindow[process] != nil else {
            return WindowServerEvents.readFocusedWindowOnActivation(pid, retryWhile: {
                driver.shouldRetryFirstRead(process) && !FocusIntents.shared.isAwaitingAnswer(from: pid)
            })
        }
        guard waitForNotification else { return WindowServerEvents.readFocusedWindowOnActivation(pid) }
        DispatchQueue.main.asyncAfter(deadline: .now() + AttentionSettlePolicy.userSettle) {
            guard Applications.isCurrent(process) else { return }
            if driver.shouldSendScheduledRead(process), !FocusIntents.shared.isAwaitingAnswer(from: pid) {
                WindowServerEvents.readFocusedWindowOnActivation(pid)
            } else {
                TrackedWindowStateBridge.dispatch(.axFocusedWindowReadFailed(pid: pid))
            }
        }
    }

    static func windowOverviewEnded() {
        let outcome = driver.overviewEnded(context: context())
        if let pid = outcome.readPid { readOnActivation(pid, waitForNotification: false) }
        if let wid = outcome.wid { commit(wid, observed: outcome.observedWid) }
    }

    static func spacesUpdated() {
        if let pid = driver.spacesUpdated(context: context()) { readOnActivation(pid) }
    }

    private static func provider(of input: ReducerInput) -> TrackingProvider {
        switch input {
        case .appActivated: return .workspace
        default: return .accessibility
        }
    }

    private static func commit(_ wid: CGWindowID?, observed: CGWindowID? = nil) {
        guard let wid else { return }
        Windows.promoteAttentionEvidence(observed ?? wid)
        TrackedWindowStateBridge.dispatch(.attentionCommitted(wid: wid, observed: observed ?? wid,
            at: ProcessInfo.processInfo.systemUptime))
    }

    static func processExited(_ process: ProcessGeneration) {
        driver.processExited(process)
        TrackingTelemetryRecorder.processExited(process.pid)
    }

    // A newly launched app can change its key window while it still refuses AX notifications.
    static func focusSubscriptionRestored(_ process: ProcessGeneration, isCurrent: @escaping () -> Bool) {
        guard let read = driver.focusRecovery(for: process, context: context()) else { return }
        AXCallScheduler.shared.schedule(key: .restoredFocus, pid: process.pid, retry: .never) {
            guard isCurrent(), let wid = try WindowServerEvents.focusedWindowID(process.pid) else { return }
            process.deliver {
                guard isCurrent(), driver.acceptsRecoveredFocus(wid, after: read, context: context()) else { return }
                Logger.debug { "restored focus pid=\(process.pid) #\(wid)" }
                axSemanticFocus(pid: process.pid, wid: wid)
            }
        }
    }

    // A single raise-all can emit one genuine AX key-window change per window, up to 29 ms apart (#5974).
    static func axSemanticFocus(pid: pid_t, wid: CGWindowID) {
        guard let offer = driver.offerSemantic(pid: pid, wid: wid, context: context()) else { return }
        // A rapid return switch can finish within the settle interval. The front app naming the
        // very window the user just selected confirms this visit before the user leaves again.
        if Applications.frontmostPid == pid && offer.requestedBy != nil {
            resolve(offer)
            return
        }
        let settle = driver.settleInterval(for: offer, recentInputAge: recentInputAge())
        let scheduled = AttentionSettlePolicy.Scheduled(offer, delay: settle)
        DispatchQueue.main.asyncAfter(deadline: scheduled.deadline) { resolve(scheduled.offer) }
    }

    private static func recentInputAge() -> TimeInterval {
        [CGEventType.keyDown, .leftMouseDown, .rightMouseDown, .otherMouseDown, .scrollWheel]
            .map { CGEventSource.secondsSinceLastEventType(.combinedSessionState, eventType: $0) }
            .min() ?? .infinity
    }

    private static func resolve(_ offer: SemanticAttentionOffer) {
        guard driver.beginResolution(offer) else { return }
        applySemanticFocus(offer)
    }

    private static func applySemanticFocus(_ offer: SemanticAttentionOffer) {
        guard driver.isResolving(offer), Applications.isCurrent(offer.process) else { return }
        let pid = offer.process.pid
        let wid = offer.wid
        let representativeWid = WindowSurfaceInventory.representativeWid(wid)
        guard Windows.byWindowId[representativeWid] != nil else {
            return withRepresentedWindow(wid, pid: pid,
                success: { applySemanticFocus(offer) }) {
                    guard driver.isResolving(offer) else { return }
                    if let pid = driver.readAfterUnrepresentedOffer(offer, context: context()) { readOnActivation(pid) }
                    TrackingTelemetryRecorder.attentionRefused(pid: pid, wid: wid,
                        source: .accessibility, reason: "unrepresented")
                }
        }
        let outcome = driver.decideSemantic(offer, context: context())
        if let pid = outcome.readPid { readOnActivation(pid, waitForNotification: false) }
        guard let target = outcome.wid else {
            return TrackingTelemetryRecorder.attentionRefused(pid: pid, wid: wid, source: .accessibility,
                reason: outcome.reason)
        }
        TrackingTelemetryRecorder.attentionCommitted(pid: pid, wid: target,
            processGeneration: offer.process.generation, source: .accessibility, reason: "axObserver",
            status: outcome.reason)
        commit(target, observed: outcome.observedWid)
    }

    static func activationClick(pid: pid_t, wid: CGWindowID) {
        let representative = WindowSurfaceInventory.representativeWid(wid)
        if let window = Windows.byWindowId[representative], window.application.pid != pid {
            return TrackingTelemetryRecorder.attentionRefused(pid: pid, wid: wid,
                source: .annotatedSession, reason: "pidMismatch")
        }
        guard let click = driver.activationClick(pid, wid: wid, context: context()) else { return }
        // Allow one AX timeout interval from the click before paying for a physical snapshot.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) {
            guard driver.needsOrderCheck(click) else { return }
            CGSCallScheduler.run {
                let first = CGWindow.windows(.optionOnScreenOnly).first { $0.layer() == 0 && $0.ownerPID() == pid }?.id()
                DispatchQueue.main.async {
                    driver.observedOrder(click, first: FocusIntents.shared.isAwaitingAnswer(from: pid) ? nil : first)
                    guard driver.raisedWindow == click.window, SwitcherSession.current != nil else { return }
                    App.refreshOpenUiAfterExternalEvent([], immediately: true)
                }
            }
        }
    }

    struct SwitcherOrder {
        let raisedRank: Int?

        func callAsFunction(_ window: Window) -> Int {
            let rank = window.lastFocusOrder
            guard let raisedRank else { return rank }
            return AttentionDriver.switcherOrder(rank, raisedRank: raisedRank)
        }
    }

    static var switcherOrder: SwitcherOrder {
        guard let raised = driver.raisedWindow, let first = Windows.byWindowId[raised.wid],
              first.application.process == raised.process, Applications.frontmostPid == raised.process.pid,
              !first.isMinimized, !first.isHidden, !first.isTabbed else { return .init(raisedRank: nil) }
        return .init(raisedRank: first.lastFocusOrder)
    }

    private static func withRepresentedWindow(_ wid: CGWindowID, pid: pid_t,
                                              success: @escaping () -> Void,
                                              failure: @escaping () -> Void) {
        guard WindowNumber.isValid(wid), !LocalWindowTracking.isAuxiliary(wid, pid: pid),
              let app = Applications.findOrCreate(pid, evidence: .attention) else { return failure() }
        let process = app.process
        let target = WindowIdentity(process: process, wid: wid)
        guard let request = WindowSurfaceInventory.beginRepresentation(target, completion: { represented in
            guard Applications.isCurrent(process) else { return }
            if represented { success() } else { failure() }
        }) else { return }
        CGSCallScheduler.read { reader in
            let chain = WindowParentChain.resolve(wid) { reader.query([$0]).first }
            DispatchQueue.main.async {
                guard Applications.isCurrent(process) else { return }
                WindowSurfaceInventory.finishRepresentation(request, chain) { root in
                    if let window = Windows.byWindowId[root.wid] { return window.application === app }
                    guard Windows.findOrCreateCandidate(root, app) != nil else { return false }
                    WindowServerEvents.subscribe(root.wid)
                    Applications.discoverWindow(root.wid)
                    return true
                }
            }
        }
    }

    private static func context() -> AttentionDriver.Context {
        AttentionDriver.Context(
            generation: { Applications.tracked($0)?.process },
            representativeOf: { observed in
                let physical = WindowSurfaceInventory.representativeWid(observed.wid)
                guard Windows.byWindowId[physical]?.application.process == observed.process else { return nil }
                let wid = TabGroups.table.group(of: physical)?.representative ?? physical
                guard Windows.byWindowId[wid]?.application.process == observed.process else { return nil }
                return WindowIdentity(process: observed.process, wid: wid)
            },
            frontmostPid: { Applications.frontmostPid },
            awaitedGeneration: FocusIntents.shared.awaitedGeneration,
            selectionSnapshot: MissionControl.selectionSnapshot,
            hasOtherWindow: { known in
                guard let owner = Applications.tracked(known.process.pid), owner.process == known.process else { return false }
                return owner.windows.hasWindow(otherThan: known.wid)
            },
            isFinder: { process in
                guard let owner = Applications.tracked(process.pid), owner.process == process else { return false }
                return owner.isFinder
            },
            onOtherSpace: { wid in
                guard let window = Windows.byWindowId[wid], !window.tracked.spaceIsBorrowed,
                      let ids = window.tracked.spaceMembershipObservation.spaceIds,
                      !ids.isEmpty, !Spaces.visibleSpaces.isEmpty else { return false }
                return !ids.contains(where: Spaces.visibleSpaces.contains)
            },
            isDisplaced: { target in
                guard let window = Windows.byWindowId[target.wid],
                      window.application.process == target.process else { return false }
                return window.lastFocusOrder > 0
            })
    }
}
