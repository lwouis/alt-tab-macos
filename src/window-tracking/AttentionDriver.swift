import Foundation
import CoreGraphics

/// An AX semantic answer stamped when it enters the main-thread model, before burst settling or discovery
/// can delay it. The sequence therefore expresses observation order, not timer completion order.
struct SemanticAttentionOffer: Equatable {
    let process: ProcessGeneration
    let wid: CGWindowID
    let sequence: IngressSequence
    let requestedBy: FocusGeneration?
}

/// **Drives `AttentionModel` from the reducer's input stream.** It holds the model's state and allocates
/// arrival sequences; every decision itself belongs to the pure kernel.
///
/// Its real job is translation, and the translation IS the architecture. The reducer's vocabulary is shaped
/// by where an event came from (the WindowServer, accessibility, `NSWorkspace`). The model's is shaped by
/// what the evidence MEANS: a plain activation names an app and nothing else, an app's answer is a fact about
/// that app rather than a bid for the global front, and the WindowServer's order and focus family maps to
/// nothing at all. Physical lifecycle can erase a dead cached wid but cannot name attention, which is why the
/// mapping below otherwise has a long list of cases that return an empty array.
struct AttentionDriver {
    /// Resolves the facts the model needs but a reducer input does not carry. Closures because the live
    /// answers come from `Applications`/`TabGroups`, and tests supply their own.
    struct Context {
        let generation: (pid_t) -> ProcessGeneration?
        /// the wid that stands for this window in the switcher — itself, or its tab group's representative
        let representativeOf: (CGWindowID) -> CGWindowID?
        /// the app that is frontmost RIGHT NOW, from the model rather than from observed transitions
        let frontmostPid: () -> pid_t?
        /// The switch still awaiting a reply from this app, optionally restricted to its exact window.
        var awaitedGeneration: (pid_t, CGWindowID?) -> FocusGeneration? = { _, _ in nil }
        var selectionSnapshot: () -> (episode: UInt64, isVisible: Bool) = { (0, false) }
        var hasOtherWindow: (WindowIdentity) -> Bool = { _ in false }
        var onOtherSpace: (CGWindowID) -> Bool = { _ in false }

        func answerPending(_ pid: pid_t) -> Bool { awaitedGeneration(pid, nil) != nil }
    }

    /// What the model decided, and the window it decided about before the tab mapping was applied.
    struct Outcome: Equatable {
        /// the window to put in front, or nil when nothing should move
        var wid: CGWindowID?
        /// why, for telemetry: `front`, `recorded`, `needsRead`, `none`, or `ignored.<reason>`
        var reason = "noInput"
        /// the window the provider NAMED, before the tab mapping — see `ReducerInput.attentionCommitted`
        var observedWid: CGWindowID?
        /// the activation that needs an off-main `kAXFocusedWindow` read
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
    /// An answer still settling when the app leaves can update its background fact, but it cannot
    /// confirm a return visit.
    private struct PendingOffer {
        let offer: SemanticAttentionOffer
        let awaitingAnotherWindow: Bool
        var left = false
        var overview: OverviewOrigin?
        var isSettled = false
    }
    private var pendingOffers = [ProcessGeneration: PendingOffer]()
    private var overviewSelection: (process: ProcessGeneration, visible: Bool, episode: UInt64)?
    private var awaitingOverview: ProcessGeneration? {
        overviewSelection?.visible == true ? overviewSelection?.process : nil
    }

    /// A process change identifies the window we left even while the new app is still answering.
    private(set) var previousWindowWhileConfirming: WindowIdentity?
    private var awaitingSpace: WindowIdentity?
    /// When the model asked for a bounded `kAXFocusedWindow` read. The answer is generated at the activation
    /// and lands after whatever the app said in the meantime, so it has to carry the sequence it was ISSUED
    /// at — that is the one place per-process monotonicity has teeth.
    private var readIssuedAt = [ProcessGeneration: IngressSequence]()

    /// One reducer dispatch, decided.
    mutating func decide(_ input: ReducerInput, context: Context) -> Outcome {
        let result = reduceAttention(translate(input, context))
        return Outcome(wid: result.wid, reason: result.reason,
            observedWid: Self.namedWindow(in: input) ?? result.observedWid, readPid: result.readProcess?.pid)
    }

    /// One click can invalidate the cached answer on the next activation. A slow app may
    /// leave the switcher with only physical ordering evidence for the duration of this visit.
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

    /// Stamp an AX answer at ingress. Settling may delay when it is reduced, but never redates it.
    mutating func offerSemantic(pid: pid_t, wid: CGWindowID, context: Context) -> SemanticAttentionOffer? {
        syncFrontmost(context)
        guard let process = register(pid, context) else { return nil }
        let offer = SemanticAttentionOffer(process: process, wid: wid, sequence: nextAttention(),
            requestedBy: context.awaitedGeneration(pid, wid))
        var pending = PendingOffer(offer: offer, awaitingAnotherWindow: offer.requestedBy == nil && context.answerPending(pid))
        let selection = context.selectionSnapshot()
        if selection.isVisible, attention.frontProcess != process || awaitingOverview == process {
            pending.overview = overviewOrigin(process, selection.episode)
        }
        pendingOffers[process] = pending
        return offer
    }

    func settleInterval(for offer: SemanticAttentionOffer, recentInputAge: @autoclosure () -> TimeInterval) -> TimeInterval {
        // A Mission Control pick can arrive without a recent click (SP-09). Dismissal still gates the selection.
        let pending = pendingOffers[offer.process]
        if pending?.overview != nil { return AttentionSettlePolicy.userSettle }
        // Finder can name its previous window 200ms before the selected one (A-09).
        // Recent input initiated the switch, but did not select that intermediate window.
        if pending?.awaitingAnotherWindow == true { return AttentionSettlePolicy.programmaticSettle }
        return AttentionSettlePolicy.settle(recentInputAge: recentInputAge())
    }

    /// A background app can report the chosen window before its activation. Its own fact can advance
    /// in the meantime, so compare successive reports with the window from before this overview.
    private func overviewOrigin(_ process: ProcessGeneration, _ episode: UInt64) -> OverviewOrigin {
        if let origin = pendingOffers[process]?.overview, origin.episode == episode { return origin }
        return OverviewOrigin(episode: episode, previous: attention.focusedWindow[process]?.observed)
    }

    /// An older offer cannot overtake the AX answer that superseded it during settling.
    mutating func decideSemantic(_ offer: SemanticAttentionOffer, context: Context) -> Outcome {
        syncFrontmost(context)
        guard let pending = pendingOffers[offer.process], pending.offer == offer else {
            return Outcome(reason: "ignored.staleSequence", observedWid: offer.wid)
        }
        if awaitingOverview == offer.process {
            pendingOffers[offer.process]?.isSettled = true
            return Outcome(reason: "awaitingOverview", observedWid: offer.wid)
        }
        guard context.generation(offer.process.pid) == offer.process,
              let identity = identity(offer.wid, offer.process, context) else {
            pendingOffers[offer.process] = nil
            return Outcome(wid: nil, reason: "unknownProcess", observedWid: offer.wid, readPid: nil)
        }
        if attention.frontProcess != offer.process, pending.overview != nil, !pending.left {
            pendingOffers[offer.process]?.isSettled = true
        } else {
            pendingOffers[offer.process] = nil
            if let origin = pending.overview, attention.frontProcess == offer.process,
               overviewSelection?.process != offer.process || overviewSelection?.episode != origin.episode ||
                origin.previous == identity.observed || identity.representative.map({ context.onOtherSpace($0.wid) }) != false {
                return Outcome(reason: "awaitingOverview", observedWid: offer.wid, readPid: requestConfirmation(offer.process, context))
            }
        }
        let result = reduceAttention([.named(.app, observed: identity.observed,
            representative: identity.representative, offer.sequence)])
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

    /// The window an input NAMED, where it names one. A tab switch arrives as an app naming one of its
    /// background tabs, and that wid is the whole signal — see `ReducerInput.attentionCommitted`.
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
        guard let process = awaitingOverview, !context.selectionSnapshot().isVisible else { return Outcome() }
        overviewSelection?.visible = false
        if let pending = pendingOffers[process], pending.isSettled {
            return decideSemantic(pending.offer, context: context)
        }
        return Outcome(readPid: requestConfirmation(process, context))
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

    /// Which input produced a decision, for telemetry. `ws808`/`ws815` are named because they are exactly the
    /// two the architecture refuses as attention, so seeing them here at all is a finding.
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

    /// The reducer's vocabulary, expressed in the model's.
    private mutating func translate(_ input: ReducerInput, _ context: Context) -> [AttentionModelInput] {
        switch input {
        case let .appActivated(pid, _):
            guard let process = register(pid, context) else { return [] }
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
                $0.sequence < visitStarted && context.hasOtherWindow($0.observed)
            } == true
            let returningBeforeSettle = pendingOffers[process]?.left == true
            observeActivation(process, selection, postFocusRead, ambiguous: ambiguous)
            if !selection.isVisible { selectionEpisode = selection.episode }
            let needsWindow = ambiguous || clicked || afterSelection || returningBeforeSettle || fact.map {
                context.onOtherSpace($0.target.wid) || context.representativeOf($0.observed.wid) != $0.target.wid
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
            return [.windowInvalidated(wid)]
        case .windowFocused, .windowOrderedIn, .windowOrderedOut, .windowCreated,
             .windowMovedOrResized, .zOrderRead, .spaceMembershipChanged,
             .spaceTransitionStarted, .spaceChangeSettled, .discoveryLanded, .titleAndTabsRead,
             .windowServerStateRead, .spacesSynced, .cgsWindowListsRead,
             .axElementEnded, .axElementReconciled,
             .holdReleaseCheck, .dragOutCheck, .standaloneTabCheck,
             // Our own commit coming back through the bridge. Offering it again would decide against our own
             // output.
             .attentionCommitted:
            return []
        }
    }

    /// The chosen window can answer first. A later switch, even to the same window,
    /// must wait for its own answer (SP-09).
    private mutating func takeSwitchAnswer(_ process: ProcessGeneration, _ request: FocusGeneration, _ context: Context) -> AttentionModelInput? {
        guard let answer = pendingOffers[process], answer.overview == nil, answer.offer.requestedBy == request,
              let window = identity(answer.offer.wid, process, context), let target = window.representative else { return nil }
        pendingOffers[process] = nil
        return .named(.app, observed: window.observed, representative: target, answer.offer.sequence)
    }

    private mutating func activationRead(_ pid: pid_t, _ wid: CGWindowID?, _ context: Context) -> [AttentionModelInput] {
        syncFrontmost(context)
        guard let process = register(pid, context), let issued = readIssuedAt.removeValue(forKey: process) else { return [] }
        // A return to this app can share the outstanding call, but its answer belongs to the earlier visit.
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

    /// Reduces and reports: the last window the model put in front, or why it put none there. A
    /// `readFocusedWindow` decision is where the bounded read fires, so its issue sequence is remembered here
    /// for the answer to carry back.
    private mutating func reduceAttention(_ inputs: [AttentionModelInput])
        -> (wid: CGWindowID?, observedWid: CGWindowID?, reason: String,
            readProcess: ProcessGeneration?) {
        var decisions = [AttentionModelDecision]()
        var readProcess: ProcessGeneration?
        for input in inputs {
            let decision = reduce(input)
            if case let .readFocusedWindow(process) = decision {
                if readIssuedAt[process] == nil {
                    readIssuedAt[process] = nextAttention()
                    readProcess = process
                }
            }
            decisions.append(decision)
        }
        let front = decisions.compactMap { decision -> WindowIdentity? in
            guard case let .front(target) = decision else { return nil }
            return target
        }.last
        let observed = front.flatMap { attention.focusedWindow[$0.process]?.observed.wid }
        return (front?.wid, observed, front == nil ? describe(decisions) : "front", readProcess)
    }

    private mutating func reduce(_ input: AttentionModelInput) -> AttentionModelDecision {
        let previous = attention.frontProcess
        let decision = AttentionModel.reduce(&attention, input)
        // An activation may follow a post-focus read while an older notification is still settling.
        // Once the read has supplied the app's fact, that notification can no longer confirm anything.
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

    private func describe(_ decisions: [AttentionModelDecision]) -> String {
        guard let last = decisions.last else { return "noInput" }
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

    /// **Seed the model's idea of the front app from the world, not only from transitions it happened to
    /// witness.** It learns "frontmost" from activations, and an app that was already frontmost when AltTab
    /// started produced none — so every answer that app gave was about a process the model did not think was
    /// in front, and Cmd+` inside it moved nothing.
    private mutating func syncFrontmost(_ context: Context) {
        guard let pid = context.frontmostPid(), let process = context.generation(pid) else { return }
        guard attention.frontProcess != process else { return }
        _ = AttentionModel.reduce(&attention, .processStarted(process))
        let selection = context.selectionSnapshot()
        observeActivation(process, selection, context.answerPending(pid))
        _ = reduce(.frontProcessChanged(process, answerPending: true))
    }

    private mutating func observeActivation(_ process: ProcessGeneration, _ selection: (episode: UInt64, isVisible: Bool), _ postFocus: Bool, ambiguous: Bool = false) {
        let fromOverview = selection.isVisible || selection.episode != selectionEpisode
        if attention.frontProcess != process {
            if let pending = pendingOffers[process], pending.isSettled,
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
            pendingOffers[process]?.overview = origin
        }
        guard overviewSelection?.process != process || overviewSelection?.episode != selection.episode else { return }
        overviewSelection = (process, selection.isVisible, selection.episode)
    }

    /// A pid the model has not seen — or has seen under an older generation — is registered before its event
    /// is offered, so it does not answer `staleGeneration` for every app that was already running when AltTab
    /// started.
    private mutating func register(_ pid: pid_t, _ context: Context) -> ProcessGeneration? {
        guard let process = context.generation(pid) else { return nil }
        _ = AttentionModel.reduce(&attention, .processStarted(process))
        return process
    }

    private func identity(_ wid: CGWindowID, _ process: ProcessGeneration,
                          _ context: Context) -> (observed: WindowIdentity, representative: WindowIdentity?)? {
        let observed = WindowIdentity(process: process, wid: wid)
        guard let representativeWid = context.representativeOf(wid) else { return (observed, nil) }
        return (observed, WindowIdentity(process: process, wid: representativeWid))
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
