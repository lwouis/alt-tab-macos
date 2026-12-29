import Foundation
import CoreGraphics

struct SemanticAttentionOffer: Equatable {
    let process: ProcessGeneration
    let wid: CGWindowID
    let sequence: IngressSequence
    let requestedBy: FocusGeneration?
}

struct AttentionDriver {
    struct Context {
        let generation: (pid_t) -> ProcessGeneration?
        let representativeOf: (WindowIdentity) -> WindowIdentity?
        let frontmostPid: () -> pid_t?
        var awaitedGeneration: (pid_t, CGWindowID?) -> FocusGeneration? = { _, _ in nil }
        var selectionSnapshot: () -> (episode: UInt64, isVisible: Bool) = { (0, false) }
        var hasOtherWindow: (WindowIdentity) -> Bool = { _ in false }
        var isFinder: (ProcessGeneration) -> Bool = { _ in false }
        var onOtherSpace: (CGWindowID) -> Bool = { _ in false }
        var isDisplaced: (WindowIdentity) -> Bool = { _ in false }
        var now: () -> DispatchTime = { .now() }

        func answerPending(_ pid: pid_t) -> Bool { awaitedGeneration(pid, nil) != nil }
    }

    struct Outcome: Equatable {
        var wid: CGWindowID?
        var reason = "noInput"
        var observedWid: CGWindowID?
        var readPid: pid_t?
    }

    private(set) var attention = AttentionModelState()
    private var attentionSequence: UInt64 = 0
    private var visitStarted = IngressSequence(rawValue: 0)
    private var selectionEpisode: UInt64 = 0
    private struct OverviewOrigin {
        let episode: UInt64
        let previous: WindowIdentity?
    }
    private struct PendingOffer {
        let offer: SemanticAttentionOffer
        enum Origin {
            case ordinary
            case whileSwitchingToAnotherWindow
            case activation(afterEpisode: UInt64, stableAt: DispatchTime)
            case overview(OverviewOrigin)
        }

        var origin: Origin
        var left = false
        var overview: OverviewOrigin? {
            guard case let .overview(selection) = origin else { return nil }
            return selection
        }

        enum Phase { case waiting, resolving, settled }
        var phase = Phase.waiting
    }
    private var pendingOffers = [ProcessGeneration: PendingOffer]()
    private var overviewSelection: (process: ProcessGeneration, visible: Bool, episode: UInt64)?
    private var awaitingOverview: ProcessGeneration? {
        overviewSelection?.visible == true ? overviewSelection?.process : nil
    }

    private(set) var previousWindowWhileConfirming: WindowIdentity?
    private var awaitingSpace: WindowIdentity?
    private var readIssuedAt = [ProcessGeneration: IngressSequence]()

    mutating func decide(_ input: ReducerInput, context: Context, confirming selection: FocusGeneration? = nil) -> Outcome {
        var restore: WindowIdentity?
        if let selection, case let .axFocusedWindowRead(pid, wid, false) = input {
            restore = Self.displacedSelection(selection, pid, wid, context)
        }
        let result = reduceAttention(translate(input, context), restoring: restore)
        return Outcome(wid: result.wid, reason: result.reason,
            observedWid: Self.namedWindow(in: input) ?? result.observedWid, readPid: result.readProcess?.pid)
    }

    struct FocusRecovery: Equatable {
        fileprivate let previous: WindowIdentity
        fileprivate let sequence: UInt64
        fileprivate let episode: UInt64
    }

    func focusRecovery(for process: ProcessGeneration, context: Context) -> FocusRecovery? {
        guard let current = attention.visibleFront, current.process == process,
              context.generation(process.pid) == process, context.frontmostPid() == process.pid,
              pendingOffers[process] == nil, !context.answerPending(process.pid),
              context.hasOtherWindow(current), context.representativeOf(current) == current else { return nil }
        let selection = context.selectionSnapshot()
        guard !selection.isVisible else { return nil }
        return FocusRecovery(previous: current, sequence: attentionSequence, episode: selection.episode)
    }

    func acceptsRecoveredFocus(_ wid: CGWindowID, after read: FocusRecovery, context: Context) -> Bool {
        let process = read.previous.process
        guard focusRecovery(for: process, context: context) == read,
              let target = identity(wid, process, context)?.representative,
              target.process == process, target != read.previous else { return false }
        return !context.onOtherSpace(target.wid)
    }

    struct Click: Equatable {
        let window: WindowIdentity
        let sequence: IngressSequence
    }
    private var click: Click?
    private(set) var raisedWindow: WindowIdentity?

    @discardableResult
    mutating func activationClick(_ pid: pid_t, wid: CGWindowID, context: Context) -> Click? {
        guard let process = context.generation(pid), process != attention.frontProcess else { return nil }
        click = Click(window: WindowIdentity(process: process, wid: wid), sequence: nextAttention())
        pendingOffers[process] = nil
        raisedWindow = nil
        return click
    }

    mutating func needsOrderCheck(_ event: Click) -> Bool {
        guard click == event else { return false }
        guard needsWindowFromApp(event.window.process) else {
            click = nil
            return false
        }
        return true
    }

    mutating func observedOrder(_ event: Click, first: CGWindowID?) {
        guard needsOrderCheck(event) else { return }
        click = nil
        if first == event.window.wid { raisedWindow = event.window }
    }

    static func switcherOrder(_ rank: Int, raisedRank: Int) -> Int {
        if rank == raisedRank { return 0 }
        return rank < raisedRank ? rank + 1 : rank
    }

    private mutating func clearClick() {
        click = nil
        raisedWindow = nil
    }

    mutating func offerSemantic(pid: pid_t, wid: CGWindowID, context: Context) -> SemanticAttentionOffer? {
        syncFrontmost(context)
        guard let process = register(pid, context) else { return nil }
        let offer = SemanticAttentionOffer(process: process, wid: wid, sequence: nextAttention(),
            requestedBy: context.awaitedGeneration(pid, wid))
        let selection = context.selectionSnapshot()
        let origin: PendingOffer.Origin
        if selection.isVisible, attention.frontProcess != process || awaitingOverview == process {
            origin = .overview(overviewOrigin(process, selection.episode))
        } else if offer.requestedBy == nil, context.answerPending(pid) {
            origin = .whileSwitchingToAnotherWindow
        } else if !selection.isVisible, offer.requestedBy == nil, attention.currentUserContext == .application(process) {
            origin = .activation(afterEpisode: selection.episode, stableAt: context.now() + AttentionSettlePolicy.userSettle)
        } else {
            origin = .ordinary
        }
        pendingOffers[process] = PendingOffer(offer: offer, origin: origin)
        return offer
    }

    mutating func beginResolution(_ offer: SemanticAttentionOffer) -> Bool {
        guard let pending = pendingOffers[offer.process],
              pending.offer == offer, pending.phase == .waiting else { return false }
        pendingOffers[offer.process]?.phase = .resolving
        return true
    }

    func isResolving(_ offer: SemanticAttentionOffer) -> Bool {
        guard let pending = pendingOffers[offer.process] else { return false }
        return pending.offer == offer && pending.phase == .resolving
    }

    func settleInterval(for offer: SemanticAttentionOffer, recentInputAge: @autoclosure () -> TimeInterval) -> TimeInterval {
        // SP-09 recorded a Mission Control return after 357 ms with no recent click timestamp.
        let pending = pendingOffers[offer.process]
        if pending?.overview != nil { return AttentionSettlePolicy.userSettle }
        // Finder can name its previous window 200ms before the selected one (A-09).
        // Recent input initiated the switch, but did not select that intermediate window.
        if case .whileSwitchingToAnotherWindow = pending?.origin { return AttentionSettlePolicy.programmaticSettle }
        return AttentionSettlePolicy.settle(recentInputAge: recentInputAge())
    }

    // A background app can report the chosen window before its activation.
    private func overviewOrigin(_ process: ProcessGeneration, _ episode: UInt64) -> OverviewOrigin {
        if let origin = pendingOffers[process]?.overview, origin.episode == episode { return origin }
        return OverviewOrigin(episode: episode, previous: attention.focusedWindow[process]?.observed)
    }

    mutating func decideSemantic(_ offer: SemanticAttentionOffer, context: Context) -> Outcome {
        syncFrontmost(context)
        guard let pending = pendingOffers[offer.process], pending.offer == offer else {
            return Outcome(reason: "ignored.staleSequence", observedWid: offer.wid)
        }
        if awaitingOverview == offer.process {
            pendingOffers[offer.process]?.phase = .settled
            return Outcome(reason: "awaitingOverview", observedWid: offer.wid)
        }
        guard context.generation(offer.process.pid) == offer.process,
              let identity = identity(offer.wid, offer.process, context) else {
            pendingOffers[offer.process] = nil
            return Outcome(wid: nil, reason: "unknownProcess", observedWid: offer.wid, readPid: nil)
        }
        if attention.frontProcess != offer.process, pending.overview != nil, !pending.left {
            pendingOffers[offer.process]?.phase = .settled
        } else {
            pendingOffers[offer.process] = nil
            if let origin = pending.overview, attention.frontProcess == offer.process,
               overviewSelection?.process != offer.process || overviewSelection?.episode != origin.episode ||
                origin.previous == identity.observed || identity.representative.map({ context.onOtherSpace($0.wid) }) != false {
                return Outcome(reason: "awaitingOverview", observedWid: offer.wid, readPid: requestConfirmation(offer.process, context))
            }
        }
        var restore: WindowIdentity?
        if let request = offer.requestedBy, context.awaitedGeneration(offer.process.pid, offer.wid) == request {
            restore = Self.displacedSelection(request, offer.process.pid, offer.wid, context)
        }
        let result = reduceAttention([.named(.app, observed: identity.observed,
            representative: identity.representative, offer.sequence)], restoring: restore)
        return Outcome(wid: result.wid, reason: result.reason, observedWid: offer.wid, readPid: nil)
    }

    mutating func readAfterUnrepresentedOffer(_ offer: SemanticAttentionOffer, context: Context) -> pid_t? {
        guard pendingOffers[offer.process]?.offer == offer else { return nil }
        pendingOffers[offer.process] = nil
        return requestConfirmation(offer.process, context)
    }

    mutating func processExited(_ generation: ProcessGeneration) {
        if click?.window.process == generation || raisedWindow?.process == generation { clearClick() }
        pendingOffers[generation] = nil
        if overviewSelection?.process == generation { overviewSelection = nil }
        if attention.frontProcess == generation || previousWindowWhileConfirming?.process == generation { previousWindowWhileConfirming = nil }
        if awaitingSpace?.process == generation { awaitingSpace = nil }
        readIssuedAt[generation] = nil
        _ = AttentionModel.reduce(&attention, .processExited(generation))
    }

    private static func namedWindow(in input: ReducerInput) -> CGWindowID? {
        switch input {
        case let .axFocusedWindowRead(_, wid, _): return wid
        default: return nil
        }
    }

    private func needsWindowFromApp(_ process: ProcessGeneration) -> Bool {
        attention.frontProcess == process && attention.awaitingWindow && pendingOffers[process] == nil && awaitingOverview != process
    }

    func shouldSendScheduledRead(_ process: ProcessGeneration) -> Bool {
        guard let issued = readIssuedAt[process], issued >= visitStarted else { return false }
        return needsWindowFromApp(process)
    }

    func shouldRetryFirstRead(_ process: ProcessGeneration) -> Bool {
        shouldSendScheduledRead(process) && attention.focusedWindow[process] == nil
    }

    mutating func overviewEnded(context: Context) -> Outcome {
        guard let process = awaitingOverview else { return lateOverviewPick(context) }
        guard !context.selectionSnapshot().isVisible else { return Outcome() }
        overviewSelection?.visible = false
        if let pending = pendingOffers[process], pending.phase == .settled {
            return decideSemantic(pending.offer, context: context)
        }
        return Outcome(readPid: requestConfirmation(process, context))
    }

    // The overlay can first be observed after both activation and AXMainWindowChanged (SP-10).
    private mutating func lateOverviewPick(_ context: Context) -> Outcome {
        guard case let .application(process) = attention.currentUserContext,
              let pending = pendingOffers[process], pending.phase == .waiting, !pending.left,
              case let .activation(episode, stableAt) = pending.origin else { return Outcome() }
        let selection = context.selectionSnapshot()
        guard !selection.isVisible, selection.episode == episode + 1,
              selection.episode != selectionEpisode, context.frontmostPid() == process.pid,
              !context.answerPending(process.pid) else { return Outcome() }
        let origin = overviewOrigin(process, selection.episode)
        pendingOffers[process]?.origin = .overview(origin)
        overviewSelection = (process, false, selection.episode)
        guard context.now() >= stableAt,
              let window = identity(pending.offer.wid, process, context), window.representative != nil else { return Outcome() }
        return decideSemantic(pending.offer, context: context)
    }

    mutating func spacesUpdated(context: Context) -> pid_t? {
        guard let window = awaitingSpace, !context.onOtherSpace(window.wid) else { return nil }
        awaitingSpace = nil
        return requestConfirmation(window.process, context)
    }

    private mutating func requestConfirmation(_ process: ProcessGeneration, _ context: Context) -> pid_t? {
        guard needsWindowFromApp(process), !context.answerPending(process.pid) else { return nil }
        return reduceAttention([.frontProcessChanged(process, verifyWindow: true)]).readProcess?.pid
    }

    static func reason(for input: ReducerInput) -> String {
        switch input {
        case .windowFocused: return "ws808"
        case .windowOrderedIn: return "ws815"
        case .windowOrderedOut: return "ws816"
        case .windowCreated: return "wsCreate"
        case .windowDestroyed: return "wsDestroy"
        case .windowMovedOrResized: return "wsGeometry"
        case .appActivated: return "activation"
        case .spaceMembershipChanged, .spaceTransitionStarted, .spaceChangeSettled: return "space"
        case .discoveryLanded: return "discovery"
        case .titleAndTabsRead: return "titleAndTabs"
        case .windowServerStateRead: return "wsStateRead"
        case .spacesSynced: return "spacesSynced"
        case .axFocusedWindowRead(_, _, let viaActivationRead):
            return viaActivationRead ? "axActivationRead" : "axFocusedRead"
        case .axFocusedWindowReadFailed: return "axReadFailed"
        case .livenessConfirmedDead: return "livenessDead"
        case .axElementEnded: return "axElementEnded"
        case .axElementReconciled: return "axElementReconciled"
        case .cgsWindowListsRead: return "phantomScan"
        case .zOrderRead: return "zOrderSeed"
        case .attentionCommitted: return "attentionCommitted"
        case .holdReleaseCheck: return "holdRelease"
        case .dragOutCheck: return "dragOut"
        case .standaloneTabCheck: return "standaloneTab"
        }
    }

    private mutating func translate(_ input: ReducerInput, _ context: Context) -> [AttentionModelInput] {
        switch input {
        case let .appActivated(pid, _):
            guard let process = context.generation(pid) else { return [.frontProcessUntracked] }
            guard AttentionModel.reduce(&attention, .processStarted(process)) == .none else { return [] }
            let selection = context.selectionSnapshot()
            let clicked = click?.window.process == process
            let afterSelection = selection.isVisible || selection.episode != selectionEpisode
            let request = context.awaitedGeneration(pid, nil)
            let postFocusRead = request != nil
            if attention.frontProcess == process, attention.visibleFront != nil, !postFocusRead {
                return [.frontProcessChanged(process)]
            }
            let fact = attention.focusedWindow[process]
            // An activation can precede the app naming a different window (WL-35).
            // A fresh answer delivered before activation already identifies the destination.
            let ambiguous = !postFocusRead && fact.map {
                // Finder can activate before the new window requested from the Dock exists.
                $0.sequence < visitStarted && (context.hasOtherWindow($0.observed) || context.isFinder(process))
            } == true
            let returningBeforeSettle = pendingOffers[process]?.left == true
            observeActivation(process, selection, postFocusRead, ambiguous: ambiguous)
            if !selection.isVisible { selectionEpisode = selection.episode }
            let needsWindow = ambiguous || clicked || afterSelection || returningBeforeSettle || fact.map {
                context.onOtherSpace($0.target.wid) || context.representativeOf($0.observed) != $0.target
            } == true
            let pending = awaitingOverview == process || postFocusRead || (pendingOffers[process] != nil && !returningBeforeSettle)
            let activation = AttentionModelInput.frontProcessChanged(process, answerPending: pending, verifyWindow: needsWindow)
            guard let request, !returningBeforeSettle, !selection.isVisible,
                  let answer = takeSwitchAnswer(process, request, context) else { return [activation] }
            return [activation, answer]
        case let .axFocusedWindowRead(pid, wid, true):
            return activationRead(pid, wid, context)
        case let .axFocusedWindowReadFailed(pid):
            return activationRead(pid, nil, context)
        case let .axFocusedWindowRead(pid, wid, false):
            syncFrontmost(context)
            guard let process = register(pid, context),
                  let identity = identity(wid, process, context) else { return [] }
            guard awaitingOverview != process else { return [] }
            return [.named(.app, observed: identity.observed, representative: identity.representative, nextAttention())]
        case let .windowDestroyed(wid), let .livenessConfirmedDead(wid):
            if click?.window.wid == wid || raisedWindow?.wid == wid { clearClick() }
            if previousWindowWhileConfirming?.wid == wid { previousWindowWhileConfirming = nil }
            var recovery: ProcessGeneration?
            for (process, pending) in pendingOffers where pending.offer.wid == wid {
                pendingOffers[process] = nil
                if needsWindowFromApp(process), !context.answerPending(process.pid) { recovery = process }
            }
            if awaitingSpace?.wid == wid { awaitingSpace = nil }
            guard let recovery else { return [.windowInvalidated(wid)] }
            return [.windowInvalidated(wid), .frontProcessChanged(recovery, verifyWindow: true)]
        case .windowFocused, .windowOrderedIn, .windowOrderedOut, .windowCreated,
             .windowMovedOrResized, .zOrderRead, .spaceMembershipChanged,
             .spaceTransitionStarted, .spaceChangeSettled, .discoveryLanded, .titleAndTabsRead,
             .windowServerStateRead, .spacesSynced, .cgsWindowListsRead,
             .axElementEnded, .axElementReconciled,
             .holdReleaseCheck, .dragOutCheck, .standaloneTabCheck,
             .attentionCommitted:
            return []
        }
    }

    private mutating func takeSwitchAnswer(_ process: ProcessGeneration, _ request: FocusGeneration, _ context: Context) -> AttentionModelInput? {
        guard let answer = pendingOffers[process], answer.overview == nil, answer.offer.requestedBy == request,
              let window = identity(answer.offer.wid, process, context), let target = window.representative else { return nil }
        pendingOffers[process] = nil
        return .named(.app, observed: window.observed, representative: target, answer.offer.sequence)
    }

    private mutating func activationRead(_ pid: pid_t, _ wid: CGWindowID?, _ context: Context) -> [AttentionModelInput] {
        syncFrontmost(context)
        guard let process = register(pid, context), let issued = readIssuedAt.removeValue(forKey: process) else { return [] }
        if attention.frontProcess == process, issued < visitStarted {
            guard attention.visibleFront == nil else { return [] }
            return [.frontProcessChanged(process, answerPending: context.answerPending(pid) || pendingOffers[process] != nil, verifyWindow: true)]
        }
        guard attention.frontProcess == process, awaitingOverview != process, pendingOffers[process] == nil,
              let wid, let identity = identity(wid, process, context) else { return [.focusedWindowUnknown(process)] }
        if let target = identity.representative, context.onOtherSpace(target.wid) {
            awaitingSpace = target
            return [.focusedWindowUnknown(process)]
        }
        return [.named(.activationRead, observed: identity.observed, representative: identity.representative, issued)]
    }

    // A tab handover can move the other window to the front of the list without the app ever
    // naming it. A fresh confirmation of the user's return then looks like a duplicate.
    private static func displacedSelection(_ request: FocusGeneration, _ pid: pid_t, _ wid: CGWindowID,
                                           _ context: Context) -> WindowIdentity? {
        let target = request.target
        guard target.process.pid == pid, target.wid == wid, context.frontmostPid() == pid,
              context.isDisplaced(target), !context.selectionSnapshot().isVisible, !context.onOtherSpace(wid) else { return nil }
        return target
    }

    private mutating func reduceAttention(_ inputs: [AttentionModelInput], restoring: WindowIdentity? = nil)
        -> (wid: CGWindowID?, observedWid: CGWindowID?, reason: String,
            readProcess: ProcessGeneration?) {
        var last: AttentionModelDecision?
        var front: WindowIdentity?
        var readProcess: ProcessGeneration?
        for input in inputs {
            let decision = reduce(input)
            if case let .readFocusedWindow(process) = decision {
                if readIssuedAt[process] == nil {
                    readIssuedAt[process] = nextAttention()
                    readProcess = process
                }
            }
            if case .front(let target) = decision { front = target }
            if case .recorded(let target) = decision, target == restoring, attention.visibleFront == target {
                front = target
            }
            last = decision
        }
        let observed = front.flatMap { attention.focusedWindow[$0.process]?.observed.wid }
        return (front?.wid, observed, front == nil ? describe(last) : "front", readProcess)
    }

    private mutating func reduce(_ input: AttentionModelInput) -> AttentionModelDecision {
        let previous = attention.frontProcess
        if input == .frontProcessUntracked {
            previousWindowWhileConfirming = nil
            clearClick()
        }
        let decision = AttentionModel.reduce(&attention, input)
        if case let .named(_, window, _, sequence) = input, let pending = pendingOffers[window.process],
           pending.offer.sequence < sequence, attention.focusedWindow[window.process]?.sequence == sequence {
            pendingOffers[window.process] = nil
        }
        if attention.visibleFront != nil {
            if click?.window.process == attention.frontProcess { click = nil }
            raisedWindow = nil
        }
        if previous != attention.frontProcess {
            if click?.window.process != attention.frontProcess { clearClick() }
            if let previous { pendingOffers[previous]?.left = true }
            if let current = attention.frontProcess, pendingOffers[current]?.left == true { pendingOffers[current] = nil }
            if overviewSelection?.process != attention.frontProcess { overviewSelection = nil }
            awaitingSpace = nil
            visitStarted = nextAttention()
        }
        if previousWindowWhileConfirming != nil, attention.visibleFront != nil { previousWindowWhileConfirming = nil }
        if let selection = overviewSelection, attention.visibleFront != nil {
            selectionEpisode = selection.episode
            overviewSelection = nil
        }
        return decision
    }

    private func describe(_ last: AttentionModelDecision?) -> String {
        guard let last else { return "noInput" }
        switch last {
        case .front: return "front"
        case .recorded: return "recorded"
        case .readFocusedWindow: return "needsRead"
        case .none: return "none"
        case let .ignored(reason): return "ignored.\(reason.telemetryName)"
        }
    }

    private mutating func nextAttention() -> IngressSequence {
        attentionSequence += 1
        return IngressSequence(rawValue: attentionSequence)
    }

    // The app in front at launch can report a key window without ever sending an activation.
    private mutating func syncFrontmost(_ context: Context) {
        guard let pid = context.frontmostPid() else { return }
        guard let process = context.generation(pid) else {
            _ = reduce(.frontProcessUntracked)
            return
        }
        guard attention.frontProcess != process else { return }
        guard AttentionModel.reduce(&attention, .processStarted(process)) == .none else { return }
        let selection = context.selectionSnapshot()
        observeActivation(process, selection, context.answerPending(pid))
        _ = reduce(.frontProcessChanged(process, answerPending: true))
    }

    private mutating func observeActivation(_ process: ProcessGeneration, _ selection: (episode: UInt64, isVisible: Bool), _ postFocus: Bool, ambiguous: Bool = false) {
        let fromOverview = selection.isVisible || selection.episode != selectionEpisode
        if attention.frontProcess != process {
            if let pending = pendingOffers[process], pending.phase == .settled,
               postFocus || !selection.isVisible || pending.overview?.episode != selection.episode ||
                attention.focusedWindow[process]?.sequence != pending.offer.sequence {
                pendingOffers[process] = nil
            }
            previousWindowWhileConfirming = postFocus || fromOverview || ambiguous ? attention.visibleFront : nil
        }
        if postFocus {
            overviewSelection = nil
            return
        }
        guard fromOverview else { return }
        if selection.isVisible, let pending = pendingOffers[process], pending.overview == nil {
            let origin = OverviewOrigin(episode: selection.episode, previous: attention.focusedWindow[process]?.observed)
            pendingOffers[process]?.origin = .overview(origin)
        }
        guard overviewSelection?.process != process || overviewSelection?.episode != selection.episode else { return }
        overviewSelection = (process, selection.isVisible, selection.episode)
    }

    private mutating func register(_ pid: pid_t, _ context: Context) -> ProcessGeneration? {
        guard let process = context.generation(pid) else { return nil }
        guard AttentionModel.reduce(&attention, .processStarted(process)) == .none else { return nil }
        return process
    }

    private func identity(_ wid: CGWindowID, _ process: ProcessGeneration,
                          _ context: Context) -> (observed: WindowIdentity, representative: WindowIdentity?)? {
        let observed = WindowIdentity(process: process, wid: wid)
        guard WindowNumber.isValid(wid) else { return nil }
        return (observed, context.representativeOf(observed))
    }
}

extension AttentionIgnoreReason {
    var telemetryName: String {
        switch self {
        case .staleGeneration: return "staleGeneration"
        case .staleSequence: return "staleSequence"
        case .ineligible: return "ineligible"
        }
    }
}
