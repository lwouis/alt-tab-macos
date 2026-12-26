enum AccessibilityStatus: CaseIterable {
    case granted, notGranted
}

enum RecordingStatus: CaseIterable {
    case granted, notGranted, skipped
}

struct PermissionFlow {
    enum Step: CaseIterable {
        case accessibility, screenRecording
    }

    enum StepState: Equatable {
        case live, upcoming, allowed
        case skipped(offerGrant: Bool)

        var offersGrantAfterSkip: Bool { self == .skipped(offerGrant: true) }

        var isDone: Bool {
            switch self {
            case .live, .upcoming: false
            case .allowed, .skipped: true
            }
        }
    }

    enum PrimaryAction {
        case grant, close
    }

    let accessibility: AccessibilityStatus
    let screenRecording: RecordingStatus

    var liveStep: Step? {
        guard accessibility == .granted else { return .accessibility }
        return screenRecording == .notGranted ? .screenRecording : nil
    }

    var isComplete: Bool { liveStep == nil }
    var showsWaiveOption: Bool { liveStep == .screenRecording }
    var primaryAction: PrimaryAction { isComplete ? .close : .grant }

    func state(of step: Step) -> StepState {
        if step == liveStep { return .live }
        switch step {
        case .accessibility: return .allowed
        case .screenRecording:
            switch screenRecording {
            case .skipped: return .skipped(offerGrant: accessibility == .granted)
            case .granted: return .allowed
            case .notGranted: return .upcoming
            }
        }
    }
}
