import Foundation
import CoreGraphics

/// Names one focus request. Monotonic, so a later request is always the newer intent.
struct FocusGeneration: RawRepresentable, Hashable, Comparable {
    let rawValue: UInt64
    static func < (lhs: Self, rhs: Self) -> Bool { lhs.rawValue < rhs.rawValue }
}

/// **Whether a switch that reported success left another app's window over its target** (#6064). See "Verifying
/// the result" in FocusIntentPolicySpecs.md.
struct FocusOutcomePolicy {
    struct Surface {
        let wid: CGWindowID
        let pid: pid_t
        let layer: Int
        let bounds: CGRect
        let alpha: Double
    }

    /// Re-read at the execution boundary: a native click or Cmd-Tab does not create an AltTab generation.
    /// Unknown focus and work delayed more than a second are not grounds for moving another window.
    static func mayRaise(_ targetWid: CGWindowID, _ targetPid: pid_t, frontPid: pid_t?, focusedWid: CGWindowID?,
                         current: Bool, now: TimeInterval, deadline: TimeInterval) -> Bool {
        current && now <= deadline && frontPid == targetPid && focusedWid == targetWid
    }

    static func needsRaise(_ targetWid: CGWindowID, _ targetPid: pid_t, _ frontPid: pid_t?, _ current: Bool,
                           _ surfaces: [Surface]) -> Bool {
        guard current, frontPid == targetPid,
              let targetIndex = surfaces.firstIndex(where: { $0.wid == targetWid }) else { return false }
        let target = surfaces[targetIndex]
        return surfaces[..<targetIndex].contains {
            $0.layer == 0 && $0.alpha > 0 && $0.pid != targetPid && $0.bounds.intersects(target.bounds)
        }
    }
}

/// **Which of several in-flight focus operations may still touch the screen.**
///
/// `Window.focus()` puts the whole activate-key-raise sequence on the shared 4-wide
/// `accessibilityCommandsQueue` and returns without waiting, so two quick alt-tabs are two concurrent
/// operations that start in order and finish in any order. Only `_SLPSSetFrontProcessWithOptions` sets the
/// front process; `makeKeyWindow` and `kAXRaiseAction` only move the z-order. When the older operation's
/// z-order call lands after the newer one's front-switch, the menu bar names the new app while the old app's
/// window sits on top.
///
/// Checking here before each step stops an operation blocked in the 1s AX messaging timeout from spending its
/// #5586 retry budget on a target the user has left. But a z-order call is a post to another process and
/// cannot be recalled, so a bail alone still leaves the screen wrong for an operation that already acted —
/// hence the repair, which re-asserts the current intent. This is that rule as a pure function; `FocusIntents`
/// holds it behind a lock and `Window.focus()` does the actual calls.
struct FocusIntentPolicy {
    static func returningToSibling(_ wid: CGWindowID, _ pid: pid_t, frontPid: pid_t?, focusedWid: CGWindowID?) -> Bool {
        guard let frontPid, let focusedWid else { return false }
        return frontPid != pid && focusedWid != wid
    }

    /// The process-wide AX messaging timeout (`AXUIElement.globalMessagingTimeoutInSeconds`), which is the
    /// longest a stale operation can plausibly have been blocked. Past it, the front the user is looking at is
    /// more likely one they chose than one AltTab owes them.
    static let repairHorizon: TimeInterval = 1

    struct Intent: Equatable {
        let generation: FocusGeneration
        let target: WindowIdentity
        let at: TimeInterval
        let origin: WindowIdentity?
        let unrankedDeparture: WindowIdentity?

        var wid: CGWindowID { target.wid }
        var pid: pid_t { target.process.pid }
    }

    private var modifier: (pid: pid_t, at: TimeInterval)?
    private var nextGeneration = UInt64(1)
    private(set) var current: Intent?
    /// **The switch AltTab has asked for and not yet heard about.** Once an operation has run, it reads the
    /// app's focused window back (`readFocusedWindowAfterFocusing`); until that answer lands, what the app
    /// would say about its focused window is about the window the user is LEAVING. Its one reader does not
    /// write the order from the request either: attention refuses to reuse that previous answer on the
    /// activation this focus provokes, and waits for the real one.
    private var awaited: Intent?
    /// When each live operation LAST moved the z-order — every such call reports, so the newest stamp is
    /// the one the one-repair rule compares against. Absent means the operation bailed before touching
    /// anything.
    private var reorderedAt = [FocusGeneration: TimeInterval]()
    /// When `current` was last re-asserted, so a second stale operation whose last touch predates it owes
    /// nothing.
    private var repairedAt: TimeInterval?

    /// A focus was asked for. It supersedes whatever was pending.
    mutating func request(target: WindowIdentity, now: TimeInterval, firstRanked: WindowIdentity?, frontPid: pid_t?) -> FocusGeneration {
        let generation = FocusGeneration(rawValue: nextGeneration)
        nextGeneration += 1
        let front = observedFront(frontPid, now: now)
        modifier = nil
        let origin = firstRanked?.process.pid == front ? firstRanked : nil
        var unrankedDeparture: WindowIdentity?
        if let current, current.pid == front, current.pid != target.process.pid, current.origin == target,
           firstRanked == target, now - current.at <= Self.repairHorizon {
            unrankedDeparture = current.target
        }
        current = Intent(generation: generation, target: target, at: now, origin: origin, unrankedDeparture: unrankedDeparture)
        awaited = current
        repairedAt = nil
        return generation
    }

    /// The app receiving the next modifier press can already have the keyboard before
    /// Workspace announces activation. Use this evidence only for the pending pair (SP-09).
    mutating func modifierPressed(pid: pid_t, at: TimeInterval) {
        guard let current, at >= current.at, at - current.at <= Self.repairHorizon else { return }
        modifier = pid > 0 ? (pid, at) : nil
    }

    private func observedFront(_ frontPid: pid_t?, now: TimeInterval, pressedAt: TimeInterval? = nil) -> pid_t? {
        guard let current, now - current.at <= Self.repairHorizon, let modifier, modifier.at <= (pressedAt ?? now),
              let previous = current.origin ?? current.unrankedDeparture,
              frontPid == previous.process.pid || frontPid == current.pid else { return frontPid }
        return modifier.pid
    }

    /// The app took focus, but its window never reached the head of the list before we switched back.
    /// Only that exact round trip may bypass a sibling that still ranks ahead of the chosen window.
    func rapidReturn(frontPid: pid_t?, first: WindowIdentity?, now: TimeInterval, pressedAt: TimeInterval? = nil) -> WindowIdentity? {
        guard let current, current.pid == observedFront(frontPid, now: now, pressedAt: pressedAt), current.target == first,
              now - current.at <= Self.repairHorizon else { return nil }
        return current.unrankedDeparture
    }

    func returnWindow(frontPid: pid_t?, now: TimeInterval, pressedAt: TimeInterval? = nil) -> WindowIdentity? {
        guard let current, now - current.at <= Self.repairHorizon,
              let origin = current.origin, origin.process.pid != current.pid else { return nil }
        let frontPid = observedFront(frontPid, now: now, pressedAt: pressedAt)
        // A second press already queued before we asked for focus cannot be a retry after a refusal.
        if current.pid != frontPid {
            guard origin.process.pid == frontPid, awaited == current,
                  let pressedAt, pressedAt < current.at, now - pressedAt < Self.repairHorizon else { return nil }
        }
        return origin
    }

    /// The app answered where focus landed. Only the app the pending switch aimed at can answer for it, so a
    /// read about anyone else leaves it waiting.
    mutating func heardBack(pid: pid_t) {
        guard awaited?.pid == pid else { return }
        awaited = nil
    }

    /// Bounded by `repairHorizon`, like a repair and for the same reason: an operation that bailed before its
    /// read never answers at all, and past that horizon what the app says is more likely the user's own doing.
    func awaitedAnswer(now: TimeInterval) -> Intent? {
        guard let awaited, now - awaited.at <= Self.repairHorizon else { return nil }
        return awaited
    }

    func awaitedGeneration(from pid: pid_t, window wid: CGWindowID?, now: TimeInterval) -> FocusGeneration? {
        guard let intent = awaitedAnswer(now: now), intent.pid == pid, wid == nil || intent.wid == wid else { return nil }
        return intent.generation
    }

    /// **Is the read after a switch too early to believe?** The focus calls return before the app has moved its
    /// key window, so a read that lands first names the window being LEFT, and believing it walks that window
    /// up the order the way the activation's cached answer would. Measured in a macOS 27 VM (2026-10-04): the
    /// read 7ms after the switch named Finder's previous window, Finder's own answer naming the target was
    /// committed 240ms later, and the stale window was left second in the order, above the one the user came
    /// from.
    /// An answer naming another window of the awaited app is asked again; one that still names it after
    /// `earlyAnswerRereads` is the truth, a switch that did not take (#6055).
    func answeredTooEarly(pid: pid_t, wid: CGWindowID?, attempt: Int, now: TimeInterval) -> Bool {
        guard let wid, attempt < Self.earlyAnswerRereads, let awaited = awaitedAnswer(now: now) else { return false }
        return awaited.pid == pid && awaited.wid != wid
    }

    static let earlyAnswerRereads = 3
    static let earlyAnswerRereadDelay: TimeInterval = 0.1

    /// **An app too busy to answer has not answered.** The focused-window read's 250ms cap expiring is
    /// `.appUnresponsive`. Read as "no window", the switch would go unheard: the activation has already
    /// deferred to this read, and a busy app that recovers posts no focus change. It propagates,
    /// so `AXCallScheduler` asks again within its 60-second retry budget
    /// (`testFocusedWindowReadPropagatesOnlyBusyErrors`). Any other failure is the app's answer: no window.
    static func focusedWindowAnswer<T>(_ read: () throws -> T?) throws -> T? {
        do { return try read() } catch AxError.appUnresponsive { throw AxError.appUnresponsive } catch { return nil }
    }

    /// A focus that this policy cannot re-assert took over: `Window.focus()` also lands on AltTab's own
    /// window and on a windowless app, and neither is a wid this can front. Pending operations still have to
    /// stop, so they are superseded with nothing to repair to.
    mutating func supersede() {
        current = nil
        modifier = nil
        awaited = nil
        repairedAt = nil
    }

    /// May the operation stamped `generation` run its next step?
    func mayProceed(_ generation: FocusGeneration) -> Bool {
        current?.generation == generation
    }

    /// The operation stamped `generation` moved the target in the z-order, by fronting it, making it key, or
    /// raising it. Only such an operation can owe a repair. Called after EVERY one of those calls, not just
    /// the first: the raise can land a second after the front, and the one-repair rule below compares against
    /// when the operation last touched anything.
    mutating func noteReordered(_ generation: FocusGeneration, now: TimeInterval) {
        reorderedAt[generation] = now
    }

    /// The operation stamped `generation`, which was focusing `wid`, is done. Returns the intent to
    /// re-assert, or nil.
    mutating func finish(_ generation: FocusGeneration, wid: CGWindowID, now: TimeInterval) -> Intent? {
        guard let touchedAt = reorderedAt.removeValue(forKey: generation) else { return nil }
        guard let current, current.generation != generation else { return nil }
        guard current.wid != wid else { return nil }
        guard now - current.at <= Self.repairHorizon else { return nil }
        guard touchedAt > (repairedAt ?? -.greatestFiniteMagnitude) else { return nil }
        repairedAt = now
        return current
    }
}

/// The lock-holding shell around `FocusIntentPolicy`, since focus operations run on several queue workers at
/// once. It branches on nothing: every decision is the policy's.
class FocusIntents {
    static let shared = FocusIntents()
    private let lock = NSLock()
    private var policy = FocusIntentPolicy()

    private func withPolicy<T>(_ body: (inout FocusIntentPolicy) -> T) -> T {
        lock.lock()
        defer { lock.unlock() }
        return body(&policy)
    }

    func request(target: WindowIdentity, firstRanked: WindowIdentity?, frontPid: pid_t?) -> FocusGeneration {
        withPolicy { $0.request(target: target, now: ProcessInfo.processInfo.systemUptime, firstRanked: firstRanked, frontPid: frontPid) }
    }

    func modifierPressed(pid: pid_t, timestamp: UInt64) {
        withPolicy { $0.modifierPressed(pid: pid, at: Double(timestamp) / 1_000_000_000) }
    }

    func returnTargets(frontPid: pid_t?, first: WindowIdentity?, pressedAt: DispatchTime?) -> (rapid: WindowIdentity?, origin: WindowIdentity?) {
        let press = pressedAt.map { Double($0.uptimeNanoseconds) / 1_000_000_000 }
        let now = ProcessInfo.processInfo.systemUptime
        return withPolicy { ($0.rapidReturn(frontPid: frontPid, first: first, now: now, pressedAt: press),
                             $0.returnWindow(frontPid: frontPid, now: now, pressedAt: press)) }
    }

    func supersede() {
        withPolicy { $0.supersede() }
    }

    func mayProceed(_ generation: FocusGeneration) -> Bool {
        withPolicy { $0.mayProceed(generation) }
    }

    func noteReordered(_ generation: FocusGeneration) {
        withPolicy { $0.noteReordered(generation, now: ProcessInfo.processInfo.systemUptime) }
    }

    func finish(_ generation: FocusGeneration, wid: CGWindowID) -> FocusIntentPolicy.Intent? {
        withPolicy { $0.finish(generation, wid: wid, now: ProcessInfo.processInfo.systemUptime) }
    }

    func heardBack(pid: pid_t) {
        withPolicy { $0.heardBack(pid: pid) }
    }

    func answeredTooEarly(pid: pid_t, wid: CGWindowID?, attempt: Int) -> Bool {
        withPolicy { $0.answeredTooEarly(pid: pid, wid: wid, attempt: attempt, now: ProcessInfo.processInfo.systemUptime) }
    }

    /// Is AltTab still waiting to hear where its own switch into this app landed? See
    /// `FocusIntentPolicy.awaited`.
    func isAwaitingAnswer(from pid: pid_t) -> Bool {
        awaitedGeneration(from: pid, window: nil) != nil
    }

    func awaitedGeneration(from pid: pid_t, window wid: CGWindowID?) -> FocusGeneration? {
        withPolicy { $0.awaitedGeneration(from: pid, window: wid, now: ProcessInfo.processInfo.systemUptime) }
    }

    #if DEBUG
    private var holdVerificationForQa = false
    private var heldVerificationForQa: (() -> Void)?

    func holdNextVerificationForQa() {
        lock.lock()
        holdVerificationForQa = true
        lock.unlock()
    }

    /// Pose the covering window before the snapshot, without racing the production settle delay.
    func deferVerificationForQa(_ verification: @escaping () -> Void) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard holdVerificationForQa else { return false }
        holdVerificationForQa = false
        heldVerificationForQa = verification
        return true
    }

    func resumeVerificationForQa() {
        lock.lock()
        let verification = heldVerificationForQa
        heldVerificationForQa = nil
        holdVerificationForQa = false
        lock.unlock()
        verification?()
    }

    private var verificationDelayForQa = 0

    func delayNextVerificationForQa(_ milliseconds: Int) {
        lock.lock()
        verificationDelayForQa = min(800, max(0, milliseconds))
        lock.unlock()
    }

    func consumeVerificationDelayForQa() -> Int {
        lock.lock()
        defer { lock.unlock() }
        let delay = verificationDelayForQa
        verificationDelayForQa = 0
        return delay
    }

    private var refusalArmedForQa = false

    /// **Fault injection (`--qa-refuse-next-focus`): the next focus operation makes none of its OS calls**, as
    /// if macOS had refused the switch. That is the state #6055 is about, a switch AltTab asked for and the OS
    /// never carried out, and no app can be made to refuse one on demand.
    func refuseNextForQa() {
        lock.lock()
        refusalArmedForQa = true
        lock.unlock()
    }

    func consumeRefusalForQa() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let armed = refusalArmedForQa
        refusalArmedForQa = false
        return armed
    }
    #endif
}
