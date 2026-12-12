import Foundation

/// Owns the single timed wake-up for Welcome and the trial deadlines.
/// The coordinator rechecks eligibility when this scheduler fires.
class ProTransitionScheduler {
    enum Wake { case welcome, trialDeadline }

    private struct ScheduledWake: Equatable {
        let date: Date
        let reason: Wake
    }

    private let defaults: UserDefaults
    private let licenseManager: LicenseManager
    private let state: ProTransitionState
    private let onFire: (Wake) -> Void
    private var workItem: DispatchWorkItem?
    private var scheduled: ScheduledWake?
    private var attemptedWelcome = false

    private static let nextScheduledDateKey = "proTransition.nextScheduledDate"

    init(defaults: UserDefaults, licenseManager: LicenseManager, state: ProTransitionState,
         onFire: @escaping (Wake) -> Void) {
        self.defaults = defaults
        self.licenseManager = licenseManager
        self.state = state
        self.onFire = onFire
    }

    /// Fire now if a missed wake-up was persisted, then schedule the next one.
    func onAppLaunchComplete() {
        guard licenseManager.state != .trialNotStarted, !state.onboardingInProgress else { cancel(); return }
        let saved = defaults.double(forKey: Self.nextScheduledDateKey)
        if saved > 0 && Date(timeIntervalSince1970: saved) <= licenseManager.clock.now {
            fire(nextWake()?.reason ?? .trialDeadline)
        }
        scheduleNext()
    }

    /// Cancel any pending work and clear the persisted date — e.g. when the user purchases Pro.
    func cancel() {
        defaults.removeObject(forKey: Self.nextScheduledDateKey)
        workItem?.cancel()
        workItem = nil
        scheduled = nil
    }

    /// Compute the next fire date and arm a single `DispatchWorkItem`. Reschedules itself after firing.
    func scheduleNext() {
        let next = nextWake()
        if next == scheduled, workItem != nil { return }
        workItem?.cancel()
        workItem = nil
        scheduled = next
        guard let next else {
            if defaults.object(forKey: Self.nextScheduledDateKey) != nil {
                defaults.removeObject(forKey: Self.nextScheduledDateKey)
            }
            return
        }
        defaults.set(next.date.timeIntervalSince1970, forKey: Self.nextScheduledDateKey)
        let delay = max(0, next.date.timeIntervalSince(licenseManager.clock.now))
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            workItem = nil
            scheduled = nil
            fire(next.reason)
            scheduleNext()
        }
        workItem = item
        // Wall time keeps counting while the Mac sleeps; `deadline:` would push the trial's end back by every
        // night the Mac spent asleep. A wall deadline that passed during sleep fires on wake.
        DispatchQueue.main.asyncAfter(wallDeadline: .now() + delay, execute: item)
    }

    private func fire(_ wake: Wake) {
        attemptedWelcome = true
        onFire(wake)
    }

    private func nextWake() -> ScheduledWake? {
        guard case .trial = licenseManager.state, !state.onboardingInProgress,
              let start = licenseManager.trialStartDate else { return nil }
        let now = licenseManager.clock.now
        if !attemptedWelcome && !state.userOptedOut && !state.hasSeenWelcome {
            return ScheduledWake(date: now, reason: .welcome)
        }
        guard let date = ProTransitionManagerTestable.nextTrialDeadline(after: now, trialStart: start) else { return nil }
        return ScheduledWake(date: date, reason: .trialDeadline)
    }

    #if DEBUG
    /// QA time jumps do not move GCD's wall clock. Preserve the saved deadline, but discard
    /// its old real-time delay before the next explicit QA scheduling request.
    func invalidateTimerForQa() {
        workItem?.cancel()
        workItem = nil
        scheduled = nil
    }

    func resetForQa() {
        attemptedWelcome = false
    }
    #endif
}
