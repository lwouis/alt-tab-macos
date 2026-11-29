import Foundation

/// **Attention is two facts, not one, and they come from different places.**
///
/// Which app has attention comes from `NSWorkspace` and from the click's pid. Which window inside that app
/// normally comes from that app, over Accessibility. Modelled separately, a late answer from app X is only a
/// fact about X; it cannot compete with whichever process is now in front.
///
///     frontProcess                <- NSWorkspace, and the click's pid
///     focusedWindow[process]      <- that app's own answer, the click's wid, one bounded read
///     the visible front           == the app’s focused window unless its answer needs confirming
///
/// The design is measured rather than reasoned: twelve focus scenarios with all four signal sources on one
/// clock. What it settled, in the two lines
/// that shape this file: **Accessibility names the window in 10 of 12 scenarios and is the earliest
/// window-naming source in 8**, including the Space follow-up, so it is the primary rather than the fallback;
/// and **the WindowServer is never the best source in any scenario where anything else speaks, and has no
/// exclusive scenario at all**, so 808/815 are not attention inputs. Physical lifecycle may invalidate a
/// cached wid, but it can never name attention.
///
/// `AttentionDriver` feeds it, and its `.front` decisions are the only attention-driven writes to the order.
enum AttentionModel {
    static func reduce(_ state: inout AttentionModelState,
                       _ input: AttentionModelInput) -> AttentionModelDecision {
        switch input {
        case let .processStarted(process):
            if let previous = state.liveGenerations[process.pid], previous != process { forget(&state, previous) }
            state.liveGenerations[process.pid] = process
            return .none
        case let .processExited(process):
            guard isLive(state, process) else { return .ignored(.staleGeneration) }
            state.liveGenerations[process.pid] = nil
            forget(&state, process)
            return .none
        case let .windowInvalidated(wid):
            state.focusedWindow = state.focusedWindow.filter {
                $0.value.observed.wid != wid && $0.value.target.wid != wid
            }
            return .none
        case let .frontProcessChanged(process, answerPending, verifyWindow):
            guard isLive(state, process) else { return .ignored(.staleGeneration) }
            let sameVisit = state.frontProcess == process
            if sameVisit, state.visibleFront != nil, !answerPending { return .none }
            let needsConfirmation = verifyWindow || (sameVisit && state.awaitingWindow)
            state.frontProcess = process
            // A plain Cmd+Tab can leave the app's focused-window property unchanged and emit no window
            // notification. Reuse its reported value unless another observation calls it into question.
            if !answerPending, !needsConfirmation, let fact = state.focusedWindow[process] {
                state.awaitingWindow = false
                return .front(fact.target)
            }
            state.awaitingWindow = true
            return answerPending ? .none : .readFocusedWindow(process)
        case let .named(namer, observed, representative, sequence):
            guard isLive(state, observed.process) else { return .ignored(.staleGeneration) }
            guard let target = eligible(observed, representative) else { return .ignored(.ineligible) }
            let process = target.process
            // R1, per-process monotonicity, and nothing else is compared. Sequences are allocated on arrival,
            // so this only ever bites the one answer that carries an OLDER sequence than its arrival: the
            // bounded read, which is issued at the activation and lands after whatever the app said in the
            // meantime. Across processes nothing is compared at all.
            if let existing = state.focusedWindow[process], sequence < existing.sequence {
                return .ignored(.staleSequence)
            }
            let before = state.visibleFrontFact
            // The app can name its window before activation, then finish settling that answer while the
            // activation read is in flight. That read has a later issue sequence but is only a fallback.
            if namer == .activationRead, state.frontProcess == process, before != nil { return .none }
            if namer.carriesTheFrontProcess { state.frontProcess = process }
            state.focusedWindow[process] = FocusedWindowFact(observed: observed, target: target,
                sequence: sequence)
            // R2, every namer writes a fact, never a command. A late answer from an app the user has already
            // left updates that app's entry and moves nothing.
            guard state.frontProcess == process else { return .recorded(target) }
            state.awaitingWindow = false
            guard !repeats(before, observed, target) else {
                return .recorded(target)
            }
            return .front(target)
        case let .focusedWindowUnknown(process):
            // R5, unknown is a value: do not move the front for this process. A read that came back empty is
            // not evidence against whatever the app said before it, so an existing fact stands.
            guard isLive(state, process) else { return .ignored(.staleGeneration) }
            return .none
        }
    }

    /// A repeat names the same window AND lands on the same tile. The tile alone is not enough: the order is
    /// written to the window the app named (the reducer's `semanticTab` rule), so a different window behind
    /// the same tile is a move. A tab just moved to a window of its own is named while its old group still
    /// lists it, so the fact records the old group's tile; the user's switch to that group then names the
    /// tile the fact already holds, and comparing tiles alone left the moved window first in the order
    /// (`testANewWindowNamedBehindTheTileThatHoldsTheFrontMovesTheFront`).
    private static func repeats(_ before: FocusedWindowFact?, _ observed: WindowIdentity,
                                _ target: WindowIdentity) -> Bool {
        before?.target == target && before?.observed == observed
    }

    private static func forget(_ state: inout AttentionModelState, _ process: ProcessGeneration) {
        state.focusedWindow[process] = nil
        if state.frontProcess == process { state.frontProcess = nil }
    }

    /// Child, sheet, panel and utility targets enter as the window that stands for them in the switcher. A
    /// missing or cross-process representative is refused rather than guessed.
    private static func eligible(_ observed: WindowIdentity,
                                 _ representative: WindowIdentity?) -> WindowIdentity? {
        guard let representative, representative.process == observed.process else { return nil }
        return representative
    }

    private static func isLive(_ state: AttentionModelState, _ process: ProcessGeneration) -> Bool {
        state.liveGenerations[process.pid] == process
    }
}

struct AttentionModelState: Equatable {
    var liveGenerations = [Int32: ProcessGeneration]()
    var frontProcess: ProcessGeneration?
    var focusedWindow = [ProcessGeneration: FocusedWindowFact]()
    var awaitingWindow = false

    /// **Nil means "nobody has said", not "nothing is focused".** The decision stream is the API: a consumer
    /// moves the order when it is handed `.front`, and does nothing otherwise. Writing this value through
    /// would clear the front every time an app is activated before it has answered, which is exactly the
    /// guess the design refuses to make.
    var visibleFront: WindowIdentity? { visibleFrontFact?.target }

    var visibleFrontFact: FocusedWindowFact? { awaitingWindow ? nil : frontProcess.flatMap { focusedWindow[$0] } }

    var currentUserContext: CurrentUserContext {
        guard let frontProcess else { return .unknown }
        guard let visibleFront else { return .application(frontProcess) }
        return .window(visibleFront)
    }

    func lastAttendedWindow(_ pid: Int32) -> WindowIdentity? {
        guard let process = liveGenerations[pid] else { return nil }
        return focusedWindow[process]?.target
    }
}

/// The strongest current statement the attention model can make for downstream UX. App-only is distinct
/// from unknown, and neither is treated as evidence that the user is looking at no window.
enum CurrentUserContext: Equatable {
    case unknown
    case application(ProcessGeneration)
    case window(WindowIdentity)

    var pid: Int32? {
        switch self {
        case .unknown: return nil
        case .application(let process): return process.pid
        case .window(let window): return window.process.pid
        }
    }

    var wid: UInt32? {
        guard case .window(let window) = self else { return nil }
        return window.wid
    }
}

/// One app's answer about one of its own windows, with the sequence that answer arrived (or, for the bounded
/// read, was issued) under.
struct FocusedWindowFact: Equatable {
    var observed: WindowIdentity
    var target: WindowIdentity
    var sequence: IngressSequence
}

/// Who named the window. The click carries the front process with it, because the user's action names the app
/// and the window in the same breath; the other two are the app talking about itself.
enum AttentionNamer: Equatable {
    /// the type-13 click channel — the earliest source there is, and the only one that survives a wedged app
    case click
    /// the app's own accessibility answer about which of its windows is focused
    case app
    /// the one bounded `kAXFocusedWindow` read fired on an activation that named no window
    case activationRead

    var carriesTheFrontProcess: Bool { self == .click }
}

enum AttentionModelInput: Equatable {
    case processStarted(ProcessGeneration)
    case processExited(ProcessGeneration)
    /// Lifecycle invalidation removes a cached answer; it does not name attention or move the front.
    case windowInvalidated(UInt32)
    /// `NSWorkspace` named an app. It names no window, and that is the whole point of the split.
    case frontProcessChanged(ProcessGeneration, answerPending: Bool = false, verifyWindow: Bool = false)
    case named(AttentionNamer, observed: WindowIdentity, representative: WindowIdentity?, IngressSequence)
    /// the bounded read came back with no window
    case focusedWindowUnknown(ProcessGeneration)
}

enum AttentionModelDecision: Equatable {
    /// the visible front moved to this window
    case front(WindowIdentity)
    /// a fact landed, and nothing the user can see moved: either for an app that is not in front, or naming
    /// the window that already held the front
    case recorded(WindowIdentity)
    /// No window has been confirmed for this activation. Fire one
    /// `kAXFocusedWindow` read, off-main, with a 250 ms messaging timeout.
    case readFocusedWindow(ProcessGeneration)
    case ignored(AttentionIgnoreReason)
    case none
}

enum AttentionIgnoreReason: Equatable {
    case staleGeneration
    case staleSequence
    case ineligible
}
