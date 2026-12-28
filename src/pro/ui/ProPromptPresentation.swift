import Foundation

final class ProPromptPresentation {
    private final class Request {}
    private enum Phase {
        case idle
        case checking(Request)
        case waiting(Request, deadline: MainQueueAction?)
    }

    private var phase = Phase.idle
    private let scheduleTimeout: (MainQueueAction) -> Void
    var isPending: Bool {
        if case .waiting = phase { return true }
        return false
    }

    init(scheduleTimeout: @escaping (MainQueueAction) -> Void = {
        $0.schedule(at: .now() + 2)
    }) {
        self.scheduleTimeout = scheduleTimeout
    }

    func cancel() {
        if case .waiting(_, let deadline) = phase { deadline?.cancel() }
        phase = .idle
    }

    private func eligible(_ request: Request, _ canPresent: () -> Bool) -> Bool {
        phase = .checking(request)
        let allowed = canPresent()
        guard case .checking(let current) = phase, current === request else { return false }
        phase = .idle
        return allowed
    }

    func loadTrialEvidence(preferences: ProJourneyEvidence,
                           using read: (ProJourneyEvidence, @escaping (ProJourneyEvidence) -> Void) -> Void,
                           canPresent: @escaping () -> Bool, show: @escaping (ProJourneyEvidence) -> Void) {
        load(using: { read(preferences, $0) }, fallback: preferences, canPresent: canPresent, show: show)
    }

    func load<Value>(using load: (@escaping (Value) -> Void) -> Void,
                     fallback: Value? = nil,
                     canPresent: @escaping () -> Bool, show: @escaping (Value) -> Void) {
        cancel()
        let request = Request()
        guard eligible(request, canPresent) else { return }
        let finish: (Value) -> Void = { [weak self] value in
            guard let self, case .waiting(let current, let deadline) = self.phase, current === request else { return }
            deadline?.cancel()
            guard self.eligible(request, canPresent) else { return }
            show(value)
        }
        let deadline = fallback.map { value in MainQueueAction { finish(value) } }
        phase = .waiting(request, deadline: deadline)
        if let deadline { scheduleTimeout(deadline) }
        guard case .waiting(let current, _) = phase, current === request else { return }
        load(finish)
    }

    struct Context {
        var sessionAvailable = true
        var isPro = false
        var switcherActive = false
        var onboarding = false
        var competingUI = false
        var fullscreen = false
        var optedOut = false
        var messageToday = false

        var canPresentProactively: Bool {
            sessionAvailable && !switcherActive && !onboarding && !competingUI && !fullscreen
        }

        // The reminder preference is Pro-only. A second announcement can follow an announcement, never a Pro reminder.
        func allowsAnnouncement(sameDayException: @autoclosure () -> Bool) -> Bool {
            canPresentProactively && (!messageToday || sameDayException())
        }

        func allows(userInitiated: Bool, blockedFeaturePopover: Bool = false) -> Bool {
            guard sessionAvailable, !isPro, (!switcherActive || blockedFeaturePopover), !onboarding else { return false }
            return userInitiated || (canPresentProactively && !optedOut && !messageToday)
        }
    }
}
