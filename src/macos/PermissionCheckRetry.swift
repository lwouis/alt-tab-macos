import Foundation
import ScreenCaptureKit

struct AccessibilityRevocation {
    enum Decision: Equatable {
        case none
        case verify(after: TimeInterval)
        case restart
    }

    private var deadline: TimeInterval?

    mutating func review(_ answer: AccessibilityStatus?, now: TimeInterval) -> Decision {
        guard let answer else { return .none }
        guard answer == .notGranted else { deadline = nil; return .none }
        let due = deadline ?? (now + 1)
        deadline = due
        return now < due ? .verify(after: due - now) : .restart
    }
}

enum PermissionChecks {
    case idle, running, superseded
    enum Completion { case ignore, readAgain, publish }

    mutating func request() -> Bool {
        guard self == .idle else {
            self = .superseded
            return false
        }
        self = .running
        return true
    }

    mutating func supersedeCurrentRead() {
        if self == .running { self = .superseded }
    }

    mutating func finish() -> Completion {
        switch self {
        case .idle: return .ignore
        case .superseded:
            self = .running
            return .readAgain
        case .running:
            self = .idle
            return .publish
        }
    }
}

struct RecordingAccess {
    struct Permit: Equatable {
        private let id = UUID()
        fileprivate init() {}

        @available(macOS 12.3, *)
        func finishCapture(_ finish: () -> Bool, _ error: Error?, declined: (Permit) -> Void) -> Bool {
            // The deadline expires the frame, not the permission that was used to request it.
            if RecordingAccess.denied(error) { declined(self) }
            return finish()
        }
    }

    private(set) var observation: RecordingStatus?
    private(set) var permit: Permit?
    private var locked = false
    private var needed = false

    mutating func record(_ answer: RecordingStatus) {
        observation = answer
        updatePermit()
    }

    @available(macOS 12.3, *)
    static func denied(_ error: Error?) -> Bool {
        guard let error = error as NSError? else { return false }
        return error.domain == SCStreamErrorDomain && error.code == SCStreamError.Code.userDeclined.rawValue
    }

    mutating func decline(_ issued: Permit, skipped: Bool) -> Bool {
        guard issued == permit else { return false }
        record(skipped ? .skipped : .notGranted)
        return true
    }

    mutating func setLocked(_ value: Bool) {
        locked = value
        updatePermit()
    }

    mutating func setNeeded(_ value: Bool) {
        needed = value
        updatePermit()
    }

    private mutating func updatePermit() {
        guard observation == .granted, needed, !locked else { permit = nil; return }
        if permit == nil { permit = Permit() }
    }
}

enum PermissionEntry {
    case absent, present, unknown
    init(_ result: Int32?) {
        switch result {
        case 0: self = .present
        case 2: self = .absent
        default: self = .unknown
        }
    }
}

struct PermissionCheckRetry {
    private(set) var generation = UInt64(0)
    private var attempt = 0
    private var confirmGrant = false

    mutating func begin(confirmGrant: Bool = false) {
        generation += 1
        attempt = 0
        self.confirmGrant = confirmGrant
    }

    mutating func nextDelay(unknown: Bool, granted: Bool = false) -> TimeInterval? {
        let verify = confirmGrant && granted
        confirmGrant = false
        guard unknown || verify else { begin(); return nil }
        guard attempt < 3 else { return nil }
        let delay = TimeInterval(1 << attempt)
        attempt += 1
        return delay
    }
}
