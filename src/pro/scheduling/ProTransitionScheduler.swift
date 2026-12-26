import Foundation

final class PendingPresentation<Value> {
    private enum Phase {
        case waiting(Value)
        case scheduled(Value, MainQueueAction)
    }

    private var phase: Phase?

    var value: Value? {
        get {
            switch phase {
            case .waiting(let value), .scheduled(let value, _): return value
            case nil: return nil
            }
        }
        set {
            if case .scheduled(_, let item) = phase { item.cancel() }
            phase = newValue.map(Phase.waiting)
        }
    }

    var isScheduled: Bool {
        if case .scheduled = phase { return true }
        return false
    }

    func pause() {
        guard case .scheduled(let value, let item) = phase else { return }
        item.cancel()
        phase = .waiting(value)
    }

    func schedule(using enqueue: (MainQueueAction) -> Void, deliver: @escaping (Value) -> Void) {
        pause()
        guard case .waiting(let value) = phase else { return }
        let item = MainQueueAction { [weak self] in
            guard let self, case .scheduled(let current, _) = self.phase else { return }
            self.phase = nil
            deliver(current)
        }
        phase = .scheduled(value, item)
        enqueue(item)
    }
}

final class ProTransitionScheduler {
    enum Wake { case welcome, trialDeadline }

    private struct ScheduledWake: Equatable {
        let date: Date
        let reason: Wake
    }

    private let defaults: UserDefaults
    private let licenseManager: LicenseManager
    private let state: ProTransitionState
    private let onFire: (Wake) -> Void
    private let wake = PendingPresentation<ScheduledWake>()
    private var attemptedWelcome = false

    private static let nextScheduledDateKey = "proTransition.nextScheduledDate"

    init(defaults: UserDefaults, licenseManager: LicenseManager, state: ProTransitionState,
         onFire: @escaping (Wake) -> Void) {
        self.defaults = defaults
        self.licenseManager = licenseManager
        self.state = state
        self.onFire = onFire
    }

    func onAppLaunchComplete() {
        guard !licenseManager.state.isPending, !state.onboardingInProgress else { cancel(); return }
        if let saved = Lookup<Date>(unixSeconds: defaults.object(forKey: Self.nextScheduledDateKey)).value,
           saved.timeIntervalSince1970 > 0, saved <= licenseManager.clock.now {
            fire(nextWake()?.reason ?? .trialDeadline)
        }
        scheduleNext()
    }

    func cancel() {
        defaults.removeObject(forKey: Self.nextScheduledDateKey)
        wake.value = nil
    }

    func scheduleNext() {
        let next = nextWake()
        if next == wake.value, wake.isScheduled { return }
        wake.value = next
        guard let next else {
            if defaults.object(forKey: Self.nextScheduledDateKey) != nil {
                defaults.removeObject(forKey: Self.nextScheduledDateKey)
            }
            return
        }
        defaults.set(next.date.timeIntervalSince1970, forKey: Self.nextScheduledDateKey)
        let delay = max(0, next.date.timeIntervalSince(licenseManager.clock.now))
        // A wall clock deadline still counts sleep. A monotonic deadline would extend the trial each night.
        wake.schedule(using: { $0.schedule(wallDeadline: .now() + delay) }) { [weak self] current in
            guard let self else { return }
            fire(current.reason)
            scheduleNext()
        }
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
    // A QA clock jump does not advance GCD’s wall clock.
    func invalidateTimerForQa() {
        wake.value = nil
    }

    func resetForQa() {
        attemptedWelcome = false
    }
    #endif
}
