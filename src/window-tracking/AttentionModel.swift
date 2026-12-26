import Foundation

// AX named the window in 10 of 12 measured transitions, first in 8. WindowServer 808/815 never identified a unique selection.
enum AttentionModel {
    static func reduce(_ state: inout AttentionModelState,
                       _ input: AttentionModelInput) -> AttentionModelDecision {
        switch input {
        case let .processStarted(process):
            if let previous = state.liveGenerations[process.pid] {
                guard previous != process else { return .none }
                guard previous.generation < process.generation else { return .ignored(.staleGeneration) }
                forget(&state, previous)
            }
            state.liveGenerations[process.pid] = process
            return .none
        case let .processExited(process):
            guard isLive(state, process) else { return .ignored(.staleGeneration) }
            state.liveGenerations[process.pid] = nil
            forget(&state, process)
            return .none
        case let .windowInvalidated(wid):
            for (process, fact) in state.focusedWindow where fact.observed.wid == wid || fact.target.wid == wid {
                state.focusedWindow[process] = nil
                if state.frontProcess == process { state.currentUserContext = .application(process) }
            }
            return .none
        case .frontProcessUntracked:
            state.currentUserContext = .unknown
            return .none
        case let .frontProcessChanged(process, answerPending, verifyWindow):
            guard isLive(state, process) else { return .ignored(.staleGeneration) }
            let sameVisit = state.frontProcess == process
            if sameVisit, state.visibleFront != nil, !answerPending { return .none }
            let needsConfirmation = verifyWindow || (sameVisit && state.awaitingWindow)
            // Plain Cmd+Tab can leave the focused AX element unchanged and silent.
            if !answerPending, !needsConfirmation, let fact = state.focusedWindow[process] {
                state.currentUserContext = .window(fact.target)
                return .front(fact.target)
            }
            state.currentUserContext = .application(process)
            return answerPending ? .none : .readFocusedWindow(process)
        case let .named(namer, observed, representative, sequence):
            guard isLive(state, observed.process) else { return .ignored(.staleGeneration) }
            guard let fact = FocusedWindowFact(observed: observed, target: representative, sequence: sequence) else {
                return .ignored(.ineligible)
            }
            let target = fact.target
            let process = target.process
            if let existing = state.focusedWindow[process], sequence < existing.sequence {
                return .ignored(.staleSequence)
            }
            let before = state.visibleFrontFact
            // The app can name its window before activation and finish settling it while the fallback read is in flight.
            if namer == .activationRead, state.frontProcess == process, before != nil { return .none }
            state.focusedWindow[process] = fact
            guard state.frontProcess == process else { return .recorded(target) }
            state.currentUserContext = .window(target)
            guard !repeats(before, observed, target) else {
                return .recorded(target)
            }
            return .front(target)
        case let .focusedWindowUnknown(process):
            guard isLive(state, process) else { return .ignored(.staleGeneration) }
            return .none
        }
    }

    private static func repeats(_ before: FocusedWindowFact?, _ observed: WindowIdentity,
                                _ target: WindowIdentity) -> Bool {
        before?.target == target && before?.observed == observed
    }

    private static func forget(_ state: inout AttentionModelState, _ process: ProcessGeneration) {
        state.focusedWindow[process] = nil
        if state.frontProcess == process { state.currentUserContext = .unknown }
    }

    private static func isLive(_ state: AttentionModelState, _ process: ProcessGeneration) -> Bool {
        state.liveGenerations[process.pid] == process
    }
}

struct AttentionModelState: Equatable {
    fileprivate(set) var liveGenerations = [Int32: ProcessGeneration]()
    fileprivate(set) var focusedWindow = [ProcessGeneration: FocusedWindowFact]()
    fileprivate(set) var currentUserContext: CurrentUserContext = .unknown

    var frontProcess: ProcessGeneration? { currentUserContext.process }

    var awaitingWindow: Bool {
        if case .application = currentUserContext { return true }
        return false
    }

    var visibleFront: WindowIdentity? {
        guard case .window(let identity) = currentUserContext else { return nil }
        return identity
    }

    var visibleFrontFact: FocusedWindowFact? { visibleFront.flatMap { focusedWindow[$0.process] } }

    func lastAttendedWindow(_ pid: Int32) -> WindowIdentity? {
        guard let process = liveGenerations[pid] else { return nil }
        return focusedWindow[process]?.target
    }
}

enum CurrentUserContext: Equatable {
    case unknown
    case application(ProcessGeneration)
    case window(WindowIdentity)

    var process: ProcessGeneration? {
        switch self {
        case .unknown: return nil
        case .application(let process): return process
        case .window(let window): return window.process
        }
    }

    var pid: Int32? { process?.pid }

    var wid: UInt32? {
        guard case .window(let window) = self else { return nil }
        return window.wid
    }
}

struct FocusedWindowFact: Equatable {
    let observed: WindowIdentity
    let target: WindowIdentity
    let sequence: IngressSequence

    fileprivate init?(observed: WindowIdentity, target: WindowIdentity?, sequence: IngressSequence) {
        guard let target, target.process == observed.process,
              WindowNumber.isValid(observed.wid), WindowNumber.isValid(target.wid) else { return nil }
        self.observed = observed
        self.target = target
        self.sequence = sequence
    }
}

enum AttentionNamer: Equatable {
    case app
    case activationRead
}

enum AttentionModelInput: Equatable {
    case processStarted(ProcessGeneration)
    case processExited(ProcessGeneration)
    case windowInvalidated(UInt32)
    case frontProcessUntracked
    case frontProcessChanged(ProcessGeneration, answerPending: Bool = false, verifyWindow: Bool = false)
    case named(AttentionNamer, observed: WindowIdentity, representative: WindowIdentity?, IngressSequence)
    case focusedWindowUnknown(ProcessGeneration)
}

enum AttentionModelDecision: Equatable {
    case front(WindowIdentity)
    case recorded(WindowIdentity)
    case readFocusedWindow(ProcessGeneration)
    case ignored(AttentionIgnoreReason)
    case none
}

enum AttentionIgnoreReason: Equatable {
    case staleGeneration
    case staleSequence
    case ineligible
}
