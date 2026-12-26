import Foundation
import CoreGraphics

struct FocusGeneration: Hashable {
    let serial: UInt64
    let target: WindowIdentity
}

struct FocusOutcomePolicy {
    struct Surface {
        let wid: CGWindowID
        let pid: pid_t
        let layer: Int
        let bounds: CGRect
        let alpha: Double?

        var visible: Bool {
            guard WindowNumber.isValid(wid), pid > 0, bounds.isUsableWindowFrame, let alpha else { return false }
            return alpha.isFinite && alpha > 0
        }
    }

    // Native clicks and Cmd-Tab change focus without requesting another AltTab switch.
    static func mayRaise(_ targetWid: CGWindowID, _ targetPid: pid_t, frontPid: pid_t?, focusedWid: CGWindowID?,
                         current: Bool, now: TimeInterval, deadline: TimeInterval) -> Bool {
        current && WindowNumber.isValid(targetWid) && targetPid > 0 && now <= deadline &&
            frontPid == targetPid && focusedWid == targetWid
    }

    static func needsRaise(_ targetWid: CGWindowID, _ targetPid: pid_t, _ frontPid: pid_t?, _ current: Bool,
                           _ surfaces: [Surface]) -> Bool {
        guard current, frontPid == targetPid,
              let targetIndex = surfaces.firstIndex(where: { $0.wid == targetWid }) else { return false }
        let target = surfaces[targetIndex]
        guard target.pid == targetPid, target.visible else { return false }
        return surfaces[..<targetIndex].contains {
            $0.layer == 0 && $0.pid != targetPid && $0.visible && $0.bounds.intersects(target.bounds)
        }
    }
}

struct FocusIntentPolicy {
    static func crossesSpaces(from origin: UInt64, to spaces: [UInt64]) -> Bool {
        guard origin != 0, origin != .max, !spaces.contains(origin) else { return false }
        return spaces.contains { $0 != 0 && $0 != .max }
    }

    static func returningToSibling(_ wid: CGWindowID, _ pid: pid_t, frontPid: pid_t?, focusedWid: CGWindowID?) -> Bool {
        guard let frontPid, let focusedWid else { return false }
        return frontPid != pid && focusedWid != wid
    }

    // A foreign AX raise can take 1 s. Reasserting the switch after that may undo a native click.
    static let repairHorizon: TimeInterval = 1

    enum Departure: Equatable {
        case origin(WindowIdentity), unranked(WindowIdentity)

        var window: WindowIdentity {
            switch self {
            case .origin(let window), .unranked(let window): window
            }
        }
    }

    struct Intent {
        let generation: FocusGeneration
        let at: TimeInterval
        var departure: Departure?
        var modifier: (pid: pid_t, at: TimeInterval)?
        enum Handoff {
            case requested
            case accepted
            case dismissed(during: ClosedRange<TimeInterval>)
            case answered
        }

        var handoff = Handoff.requested
        var awaitingAnswer: Bool {
            if case .answered = handoff { return false }
            return true
        }
        var repairedAt: TimeInterval?
        var target: WindowIdentity { generation.target }
        var wid: CGWindowID { target.wid }
        var pid: pid_t { target.process.pid }

        func isRecent(_ now: TimeInterval) -> Bool {
            (0...repairHorizon).contains(now - at)
        }

        // The receiving process can get the next modifier before its activation notification (SP-09).
        func observedFront(_ frontPid: pid_t?, now: TimeInterval, pressedAt: TimeInterval? = nil) -> pid_t? {
            guard isRecent(now), let departure, frontPid == departure.window.process.pid || frontPid == pid else { return frontPid }
            let recipient = modifier.flatMap { $0.at <= (pressedAt ?? now) ? $0.pid : nil }
            // AppKit can block in orderOut while the next shortcut arrives, before activation reaches the main loop.
            if let pressedAt, case .dismissed(let dismissal) = handoff, dismissal.contains(pressedAt),
               recipient == nil || recipient == departure.window.process.pid || recipient == getpid() { return pid }
            return recipient ?? frontPid
        }
    }

    private var nextGeneration: UInt64 = 1
    private var current: Intent?
    private var reorderedAt = [FocusGeneration: TimeInterval]()

    mutating func request(target: WindowIdentity, now: TimeInterval, firstRanked: WindowIdentity?, frontPid: pid_t?,
                          pressedAt: TimeInterval? = nil) -> FocusGeneration {
        let generation = FocusGeneration(serial: nextGeneration, target: target)
        nextGeneration += 1
        let front = current?.observedFront(frontPid, now: now, pressedAt: pressedAt) ?? frontPid
        let departure: Departure?
        if let current, current.pid == front, current.pid != target.process.pid, current.departure == .origin(target),
           firstRanked == target, current.isRecent(now) {
            departure = .unranked(current.target)
        } else if let firstRanked, firstRanked.process.pid == front {
            departure = .origin(firstRanked)
        } else {
            departure = nil
        }
        current = Intent(generation: generation, at: now, departure: departure)
        return generation
    }

    mutating func modifierPressed(pid: pid_t, at: TimeInterval) {
        guard let intent = current, intent.isRecent(at), at >= (intent.modifier?.at ?? intent.at) else { return }
        current?.modifier = pid > 0 ? (pid, at) : nil
    }

    func rapidReturn(frontPid: pid_t?, first: WindowIdentity?, now: TimeInterval, pressedAt: TimeInterval? = nil) -> WindowIdentity? {
        guard let current, current.isRecent(now), case .unranked(let previous) = current.departure,
              current.target == first, current.pid == current.observedFront(frontPid, now: now, pressedAt: pressedAt) else { return nil }
        return previous
    }

    func returnWindow(frontPid: pid_t?, now: TimeInterval, pressedAt: TimeInterval? = nil) -> WindowIdentity? {
        guard let current, current.isRecent(now), case .origin(let origin) = current.departure,
              origin.process.pid != current.pid else { return nil }
        let front = current.observedFront(frontPid, now: now, pressedAt: pressedAt)
        if current.pid != front {
            guard origin.process.pid == front, current.awaitingAnswer, let pressedAt,
                  pressedAt < current.at, now - pressedAt < Self.repairHorizon else { return nil }
        }
        return origin
    }

    @discardableResult
    mutating func heardBack(pid: pid_t, for generation: FocusGeneration) -> Bool {
        guard current?.generation == generation, generation.target.process.pid == pid else { return false }
        current?.handoff = .answered
        return true
    }

    func awaitedAnswer(now: TimeInterval) -> Intent? {
        guard let current, current.awaitingAnswer, current.isRecent(now) else { return nil }
        return current
    }

    func awaitedGeneration(from pid: pid_t, window wid: CGWindowID?, now: TimeInterval) -> FocusGeneration? {
        guard let intent = awaitedAnswer(now: now), intent.pid == pid, wid == nil || intent.wid == wid else { return nil }
        return intent.generation
    }

    // Finder still reported the previous window 7 ms after activation on macOS 27 (#6055).
    func answeredTooEarly(pid: pid_t, wid: CGWindowID?, attempt: Int, now: TimeInterval) -> Bool {
        guard let wid, attempt < Self.earlyAnswerRereads, let awaited = awaitedAnswer(now: now) else { return false }
        return awaited.pid == pid && awaited.wid != wid
    }

    static let earlyAnswerRereads = 3
    static let earlyAnswerRereadDelay: TimeInterval = 0.1

    static func focusedWindowAnswer<T>(_ read: () throws -> T?) throws -> T? {
        do { return try read() } catch AxError.appUnresponsive { throw AxError.appUnresponsive } catch { return nil }
    }

    mutating func processExited(_ process: ProcessGeneration) {
        if current?.target.process == process { supersede() }
        if current?.departure?.window.process == process { current?.departure = nil }
        if current?.modifier?.pid == process.pid { current?.modifier = nil }
    }

    mutating func windowClosed(_ window: WindowIdentity) {
        if current?.target == window { supersede() }
        if current?.departure?.window == window { current?.departure = nil }
    }

    mutating func supersede() { current = nil }

    func mayProceed(_ generation: FocusGeneration) -> Bool { current?.generation == generation }

    mutating func noteReordered(_ generation: FocusGeneration, now: TimeInterval, acceptedFocus: Bool = false) {
        reorderedAt[generation] = now
        if acceptedFocus, current?.generation == generation, case .requested = current?.handoff {
            current?.handoff = .accepted
        }
    }

    mutating func panelDismissed(from start: TimeInterval, through end: TimeInterval) {
        guard let intent = current, case .accepted = intent.handoff,
              intent.at <= start, start <= end, intent.isRecent(end) else { return }
        current?.handoff = .dismissed(during: start...end)
    }

    // A front switch changes the menu bar, while a late AX raise can independently change the top window.
    mutating func finish(_ generation: FocusGeneration, now: TimeInterval) -> Intent? {
        guard let touchedAt = reorderedAt.removeValue(forKey: generation),
              let intent = current, intent.target != generation.target, intent.isRecent(now),
              touchedAt > (intent.repairedAt ?? -.greatestFiniteMagnitude) else { return nil }
        current?.repairedAt = now
        return intent
    }
}

final class FocusIntents {
    static let shared = FocusIntents()
    private let policy = Locked(FocusIntentPolicy())

    // The input timestamp and both dismissal edges must agree even within
    // one clock tick. systemUptime retains fractions of a nanosecond.
    private static func seconds(_ time: DispatchTime = .now()) -> TimeInterval {
        Double(time.uptimeNanoseconds) / 1_000_000_000
    }

    func request(target: WindowIdentity, firstRanked: WindowIdentity?, frontPid: pid_t?, pressedAt: DispatchTime? = nil) -> FocusGeneration {
        let press = pressedAt.map(Self.seconds)
        return policy.withLock {
            $0.request(target: target, now: Self.seconds(), firstRanked: firstRanked, frontPid: frontPid, pressedAt: press)
        }
    }

    func modifierPressed(pid: pid_t, timestamp: UInt64) {
        policy.withLock { $0.modifierPressed(pid: pid, at: Double(timestamp) / 1_000_000_000) }
    }

    func departure(frontPid: pid_t?, first: WindowIdentity?, pressedAt: DispatchTime?) -> FocusIntentPolicy.Departure? {
        let press = pressedAt.map(Self.seconds)
        let now = Self.seconds()
        return policy.withLock { state in
            if let rapid = state.rapidReturn(frontPid: frontPid, first: first, now: now, pressedAt: press) {
                return .unranked(rapid)
            }
            return state.returnWindow(frontPid: frontPid, now: now, pressedAt: press).map(FocusIntentPolicy.Departure.origin)
        }
    }

    func windowClosed(_ window: WindowIdentity) {
        policy.withLock { $0.windowClosed(window) }
    }

    func processExited(_ process: ProcessGeneration) {
        policy.withLock { $0.processExited(process) }
    }

    func supersede() {
        policy.withLock { $0.supersede() }
    }

    func mayProceed(_ generation: FocusGeneration) -> Bool {
        policy.withLock { $0.mayProceed(generation) }
    }

    func noteReordered(_ generation: FocusGeneration, acceptedFocus: Bool = false) {
        policy.withLock { $0.noteReordered(generation, now: Self.seconds(), acceptedFocus: acceptedFocus) }
    }

    func panelDismissed(from start: DispatchTime) {
        policy.withLock { $0.panelDismissed(from: Self.seconds(start), through: Self.seconds()) }
    }

    func finish(_ generation: FocusGeneration) -> FocusIntentPolicy.Intent? {
        policy.withLock { $0.finish(generation, now: Self.seconds()) }
    }

    func heardBack(pid: pid_t, for generation: FocusGeneration) -> Bool {
        policy.withLock { $0.heardBack(pid: pid, for: generation) }
    }

    func answeredTooEarly(pid: pid_t, wid: CGWindowID?, attempt: Int) -> Bool {
        policy.withLock { $0.answeredTooEarly(pid: pid, wid: wid, attempt: attempt, now: Self.seconds()) }
    }

    func isAwaitingAnswer(from pid: pid_t) -> Bool {
        awaitedGeneration(from: pid, window: nil) != nil
    }

    func awaitedGeneration(from pid: pid_t, window wid: CGWindowID?) -> FocusGeneration? {
        policy.withLock { $0.awaitedGeneration(from: pid, window: wid, now: Self.seconds()) }
    }

    #if DEBUG
    private enum Verification {
        case ready, armed, held(() -> Void)
    }

    private let verification = Locked(Verification.ready)
    private let verificationDelay = Locked(0)
    private let refusalArmed = Locked(false)

    func holdNextVerificationForQa() { verification.snapshot = .armed }

    func deferVerificationForQa(_ work: @escaping () -> Void) -> Bool {
        verification.withLock {
            guard case .armed = $0 else { return false }
            $0 = .held(work)
            return true
        }
    }

    func resumeVerificationForQa() {
        let saved = verification.withLock { state in
            defer { state = .ready }
            return state
        }
        if case .held(let work) = saved { work() }
    }

    func delayNextVerificationForQa(_ milliseconds: Int) {
        verificationDelay.snapshot = min(800, max(0, milliseconds))
    }

    func consumeVerificationDelayForQa() -> Int {
        verificationDelay.withLock { delay in
            defer { delay = 0 }
            return delay
        }
    }

    func refuseNextForQa() { refusalArmed.snapshot = true }

    func consumeRefusalForQa() -> Bool {
        refusalArmed.withLock { armed in
            defer { armed = false }
            return armed
        }
    }
    #endif
}
