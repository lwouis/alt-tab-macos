import Foundation
import CoreGraphics

protocol AxObserverSource {
    var observerID: ObjectIdentifier { get }
}

struct AxObservers<Source: AxObserverSource> {
    final class Entry: IdentifiedProcess {
        let process: ProcessGeneration
        let subscription: Source
        let observerGeneration: UInt64
        private let active = Locked(true)

        var isActive: Bool { active.snapshot }
        fileprivate func retire() { active.snapshot = false }

        init(process: ProcessGeneration, subscription: Source, observerGeneration: UInt64) {
            self.process = process
            self.subscription = subscription
            self.observerGeneration = observerGeneration
        }
    }

    private var byPid = [pid_t: Entry]()
    private var owners = [ObjectIdentifier: pid_t]()

    var pids: [pid_t] { Array(byPid.keys) }
    subscript(pid: pid_t) -> Entry? { byPid[pid] }

    func registration(of observer: AnyObject) -> Entry? {
        owners[ObjectIdentifier(observer)].flatMap { byPid[$0] }
    }

    mutating func install(_ entry: Entry) {
        let pid = entry.process.pid
        let key = entry.subscription.observerID
        precondition(entry.isActive && byPid[pid] == nil && owners[key] == nil)
        byPid[pid] = entry
        owners[key] = pid
    }

    mutating func remove(_ pid: pid_t) -> Entry? {
        guard let entry = byPid.removeValue(forKey: pid) else { return nil }
        owners[entry.subscription.observerID] = nil
        entry.retire()
        return entry
    }
}

struct AxDestroyCorrelation: Equatable {
    static let horizon: TimeInterval = 2
    private var deliveredAt: TimeInterval?

    mutating func note(at time: TimeInterval) {
        deliveredAt = time
    }

    mutating func shouldReviewOrderOut(_ lifecycle: WindowLifecycleState, at time: TimeInterval) -> Bool {
        defer { deliveredAt = nil }
        switch lifecycle {
        case .axElementEnded, .replacementPending:
            return true
        case .alive:
            guard let deliveredAt else { return true }
            return !(0...Self.horizon).contains(time - deliveredAt)
        case .native, .unverified, .surfaceEnded, .confirmedClosed:
            return false
        }
    }
}

enum AxNotificationCapability: CaseIterable, Hashable {
    case focusedWindowChanged
    // AX reported 11 closes in six apps after about 175 ms. WindowServer 804 arrived 57 to 231 seconds later.
    case elementDestroyed
    // In 11 window creations, WindowServer 811 preceded AX creation by 36 to 597 ms.
    case windowCreated
    case mainWindowChanged
    // WindowServer sends no title events. AXTitleChanged registered on every user-facing app in the 52-app sample.
    case titleChanged
    // The focused-tab capability is an experimental measurement.
    case focusedTabChanged

    static let focusedTabProbeEnabled = false

    var isEnabled: Bool {
        self != .focusedTabChanged || Self.focusedTabProbeEnabled
    }
}

enum AxNotificationState: Equatable {
    case unattempted
    case subscribing
    case subscribed
    case unsupported
    case cooldown(until: MonotonicTimestamp)
}

enum AxProviderLifecycle: Equatable {
    case unregistered
    case registering
    case healthy
    case degraded
    case unresponsive
    case recovering
    case globalPermissionFailure
}

enum AxObserverInstanceState: Equatable {
    case absent
    case creating
    case ready
    case cooldown(until: MonotonicTimestamp)
}

enum AxObserverError: Equatable {
    case notificationUnsupported
    case notImplemented
    case cannotComplete
    case invalidUIElement
    case apiDisabled
    case invalidObserver
    case invalidArgument
    case genericFailure

    static func accessDenied(hasFullAccess: Bool) -> Self {
        hasFullAccess ? .cannotComplete : .apiDisabled
    }
}

enum AxSubscriptionResult: Equatable {
    case success
    case alreadyRegistered
    case failed(AxObserverError)
}

enum AxRecoveryTrigger: Equatable {
    case processBecameFrontmost
    case wake
    case unlock
    case otherAxCallSucceeded
    case recoveryTick
}

struct AxObserverDiagnostics: Equatable {
    var attemptCount = 0
    var capabilityAttemptCounts = [AxNotificationCapability: Int]()
    var observerGeneration: UInt64 = 0
    var consecutiveCannotComplete = 0
    var capabilityConsecutiveCannotComplete = [AxNotificationCapability: Int]()
    var lastError: AxObserverError?
    var nextRetry: MonotonicTimestamp?
    var observerCreationAttempts = 0
    var consecutiveObserverCreationFailures = 0

    mutating func recordAttempt(_ capability: AxNotificationCapability) {
        attemptCount += 1
        capabilityAttemptCounts[capability, default: 0] += 1
    }

    mutating func recordCannotComplete(_ capability: AxNotificationCapability) -> Int {
        capabilityConsecutiveCannotComplete[capability, default: 0] += 1
        refreshCannotCompleteAggregate()
        return capabilityConsecutiveCannotComplete[capability, default: 0]
    }

    mutating func resetCannotComplete(_ capability: AxNotificationCapability) {
        capabilityConsecutiveCannotComplete[capability] = nil
        refreshCannotCompleteAggregate()
    }

    mutating func resetCannotComplete() {
        capabilityConsecutiveCannotComplete.removeAll(keepingCapacity: true)
        consecutiveCannotComplete = 0
    }

    private mutating func refreshCannotCompleteAggregate() {
        consecutiveCannotComplete = capabilityConsecutiveCannotComplete.values.max() ?? 0
    }
}

struct AxProcessObserverHealth: Equatable {
    let process: ProcessGeneration
    var lifecycle = AxProviderLifecycle.unregistered
    var notifications: [AxNotificationCapability: AxNotificationState]
    var diagnostics = AxObserverDiagnostics()
    var observer = AxObserverInstanceState.absent

    init(process: ProcessGeneration) {
        self.process = process
        notifications = Dictionary(uniqueKeysWithValues: AxNotificationCapability.allCases.map { (
            $0,
            .unattempted
        ) })
    }

    var capabilities: Set<AxNotificationCapability> {
        Set(notifications.compactMap { $0.value == .subscribed ? $0.key : nil })
    }
}

struct AxObserverHealthState: Equatable {
    fileprivate(set) var entries = [Int32: AxProcessObserverHealth]()
    enum Permission {
        case awaitingGrant, granted, refused

        var blocked: AxObserverHealthIgnoreReason? {
            switch self {
            case .awaitingGrant: .awaitingGrant
            case .refused: .globalPermissionFailure
            case .granted: nil
            }
        }
    }

    fileprivate(set) var permission: Permission

    init(permission: Permission) { self.permission = permission }

    func entry(for process: ProcessGeneration) -> AxProcessObserverHealth? {
        guard let entry = entries[process.pid], entry.process == process else { return nil }
        return entry
    }

    var awaitsRecovery: Bool {
        entries.values.contains { entry in
            if case .cooldown = entry.observer { return true }
            return entry.notifications.values.contains { if case .cooldown = $0 { return true }; return false }
        }
    }
}

struct AxObserverRetryPolicy: Equatable {
    let shortRetryLimit: Int
    let initialRetryDelay: UInt64
    let maximumRetryDelay: UInt64
    let initialSparseDelay: UInt64
    let sparseCooldown: UInt64

    static let `default` = Self(shortRetryLimit: 4, initialRetryDelay: 100_000_000,
                                maximumRetryDelay: 800_000_000, initialSparseDelay: 1_000_000_000,
                                sparseCooldown: 30_000_000_000)

    func sparseDelay(_ tier: Int) -> UInt64 { delay(tier, from: initialSparseDelay, limit: sparseCooldown) }

    func shortDelay(_ tier: Int) -> UInt64 { delay(tier, from: initialRetryDelay, limit: maximumRetryDelay) }

    private func delay(_ tier: Int, from initial: UInt64, limit: UInt64) -> UInt64 {
        guard initial > 0 else { return 0 }
        let shifts = max(tier, 1) - 1
        guard shifts <= initial.leadingZeroBitCount else { return limit }
        return min(initial << shifts, limit)
    }
}

enum AxObserverHealthInput: Equatable {
    case processStarted(ProcessGeneration)
    case beginObserverCreation(ProcessGeneration, at: MonotonicTimestamp)
    case observerCreationResult(ProcessGeneration, observerGeneration: UInt64,
                                error: AxObserverError?, at: MonotonicTimestamp)
    case beginSubscription(ProcessGeneration, AxNotificationCapability)
    case subscriptionResult(ProcessGeneration, observerGeneration: UInt64, AxNotificationCapability,
                            AxSubscriptionResult, at: MonotonicTimestamp)
    case callback(ProcessGeneration, observerGeneration: UInt64, AxNotificationCapability,
                  at: MonotonicTimestamp)
    case recoveryTriggered(ProcessGeneration, AxRecoveryTrigger, at: MonotonicTimestamp)
    case cooldownElapsed(ProcessGeneration, at: MonotonicTimestamp)
    case globalPermissionRestored(at: MonotonicTimestamp)
    case teardown(ProcessGeneration)
}

enum AxObserverHealthIgnoreReason: Equatable {
    case unknownProcess
    case staleProcessGeneration
    case staleObserverGeneration
    case awaitingGrant
    case globalPermissionFailure
    case notificationState
    case cooldown
    case duplicateProcess
    case noRecoveryNeeded
}

enum AxObserverHealthDecision: Equatable {
    case processRegistered(ProcessGeneration)
    case processGenerationReplaced(ProcessGeneration, cancelledObserverGeneration: UInt64)
    case observerCreationStarted(observerGeneration: UInt64)
    case observerReady(observerGeneration: UInt64)
    case observerCreationRetry(at: MonotonicTimestamp)
    case subscriptionStarted(AxNotificationCapability, observerGeneration: UInt64)
    case capabilitySubscribed(AxNotificationCapability, afterRetry: Bool = false)
    case capabilityUnsupported(AxNotificationCapability)
    case retryScheduled(AxNotificationCapability, at: MonotonicTimestamp, sparse: Bool)
    case observerRebuildRequired(cancelledGeneration: UInt64, replacementGeneration: UInt64)
    case callbackAccepted(AxNotificationCapability)
    case recoveryStarted(AxRecoveryTrigger)
    case globalPermissionFailed
    case globalRecoveryStarted([ProcessGeneration])
    case tornDown(cancelledObserverGeneration: UInt64)
    case ignored(AxObserverHealthIgnoreReason)
}

enum AxObserverHealth {
    static func reduce(_ state: inout AxObserverHealthState, _ input: AxObserverHealthInput,
                       policy: AxObserverRetryPolicy = .default) -> AxObserverHealthDecision {
        switch input {
        case let .processStarted(process): return processStarted(&state, process)
        case let .beginObserverCreation(process, time): return beginObserverCreation(&state, process, time)
        case let .observerCreationResult(process, generation, error, time):
            return observerCreationResult(&state, process, generation, error, time, policy)
        case let .beginSubscription(process, capability):
            return beginSubscription(&state, process, capability)
        case let .subscriptionResult(process, generation, capability, result, time):
            return subscriptionResult(&state, process, generation, capability, result, time, policy)
        case let .callback(process, generation, capability, _):
            return callback(&state, process, generation, capability)
        case let .recoveryTriggered(process, trigger, time):
            return recovery(&state, process, trigger, time)
        case let .cooldownElapsed(process, time):
            return recovery(&state, process, .recoveryTick, time)
        case .globalPermissionRestored:
            return permissionRestored(&state)
        case let .teardown(process): return teardown(&state, process)
        }
    }

    private static func processStarted(_ state: inout AxObserverHealthState,
                                       _ process: ProcessGeneration) -> AxObserverHealthDecision {
        guard let previous = state.entries[process.pid] else {
            state.entries[process.pid] = newEntry(process, state.permission)
            return .processRegistered(process)
        }
        guard previous.process != process else { return .ignored(.duplicateProcess) }
        guard previous.process.generation < process.generation else { return .ignored(.staleProcessGeneration) }
        state.entries[process.pid] = newEntry(process, state.permission)
        return .processGenerationReplaced(previous.process,
                                          cancelledObserverGeneration: previous.diagnostics.observerGeneration)
    }

    private static func newEntry(_ process: ProcessGeneration,
                                 _ permission: AxObserverHealthState.Permission) -> AxProcessObserverHealth {
        var entry = AxProcessObserverHealth(process: process)
        guard permission == .refused else { return entry }
        entry.lifecycle = .globalPermissionFailure
        entry.diagnostics.lastError = .apiDisabled
        return entry
    }

    private static func beginObserverCreation(_ state: inout AxObserverHealthState,
                                              _ process: ProcessGeneration,
                                              _ time: MonotonicTimestamp) -> AxObserverHealthDecision {
        if let reason = state.permission.blocked { return .ignored(reason) }
        guard var entry = state.entries[process.pid] else { return .ignored(.unknownProcess) }
        guard entry.process == process else { return .ignored(.staleProcessGeneration) }
        if case let .cooldown(until) = entry.observer, time < until { return .ignored(.cooldown) }
        guard entry.observer != .creating, entry.observer != .ready else {
            return .ignored(.noRecoveryNeeded)
        }
        entry.diagnostics.observerGeneration &+= 1
        entry.diagnostics.observerCreationAttempts += 1
        entry.observer = .creating
        entry.lifecycle = .registering
        state.entries[process.pid] = entry
        return .observerCreationStarted(observerGeneration: entry.diagnostics.observerGeneration)
    }

    private static func observerCreationResult(_ state: inout AxObserverHealthState,
                                               _ process: ProcessGeneration, _ generation: UInt64,
                                               _ error: AxObserverError?, _ time: MonotonicTimestamp,
                                               _ policy: AxObserverRetryPolicy) -> AxObserverHealthDecision {
        guard var entry = state.entries[process.pid] else { return .ignored(.unknownProcess) }
        guard entry.process == process else { return .ignored(.staleProcessGeneration) }
        guard entry.diagnostics.observerGeneration == generation else {
            return .ignored(.staleObserverGeneration)
        }
        guard entry.observer == .creating else { return .ignored(.notificationState) }
        guard let error else {
            entry.observer = .ready
            entry.lifecycle = .registering
            entry.diagnostics.lastError = nil
            entry.diagnostics.nextRetry = nil
            entry.diagnostics.consecutiveObserverCreationFailures = 0
            state.entries[process.pid] = entry
            return .observerReady(observerGeneration: generation)
        }
        if error == .apiDisabled { return permissionFailed(&state) }
        entry.diagnostics.consecutiveObserverCreationFailures += 1
        let delay = policy.sparseDelay(entry.diagnostics.consecutiveObserverCreationFailures)
        let retry = adding(delay, to: time)
        entry.observer = .cooldown(until: retry)
        entry.lifecycle = .degraded
        entry.diagnostics.lastError = error
        entry.diagnostics.nextRetry = retry
        state.entries[process.pid] = entry
        return .observerCreationRetry(at: retry)
    }

    private static func beginSubscription(_ state: inout AxObserverHealthState, _ process: ProcessGeneration,
                                          _ capability: AxNotificationCapability)
        -> AxObserverHealthDecision {
        if let reason = state.permission.blocked { return .ignored(reason) }
        guard var entry = state.entries[process.pid] else { return .ignored(.unknownProcess) }
        guard entry.process == process else { return .ignored(.staleProcessGeneration) }
        guard entry.observer == .ready, entry.notifications[capability] == .unattempted else {
            return .ignored(.notificationState)
        }
        entry.notifications[capability] = .subscribing
        entry.diagnostics.recordAttempt(capability)
        entry.lifecycle = entry.capabilities.isEmpty ? .registering : .recovering
        state.entries[process.pid] = entry
        return .subscriptionStarted(capability, observerGeneration: entry.diagnostics.observerGeneration)
    }

    private static func subscriptionResult(_ state: inout AxObserverHealthState, _ process: ProcessGeneration,
                                           _ generation: UInt64, _ capability: AxNotificationCapability,
                                           _ result: AxSubscriptionResult, _ time: MonotonicTimestamp,
                                           _ policy: AxObserverRetryPolicy) -> AxObserverHealthDecision {
        guard var entry = state.entries[process.pid] else { return .ignored(.unknownProcess) }
        guard entry.process == process else { return .ignored(.staleProcessGeneration) }
        guard entry.diagnostics.observerGeneration == generation
        else { return .ignored(.staleObserverGeneration) }
        guard entry.notifications[capability] == .subscribing else { return .ignored(.notificationState) }
        switch result {
        case .success, .alreadyRegistered:
            entry.notifications[capability] = .subscribed
            entry.diagnostics.resetCannotComplete(capability)
            entry.diagnostics.nextRetry = nextRetry(entry)
            refreshLifecycle(&entry)
            state.entries[process.pid] = entry
            let retried = entry.diagnostics.capabilityAttemptCounts[capability, default: 0] > 1
            return .capabilitySubscribed(capability, afterRetry: retried)
        case .failed(let error):
            switch error {
            case .notificationUnsupported, .notImplemented:
                entry.notifications[capability] = .unsupported
                entry.diagnostics.lastError = error
                entry.diagnostics.nextRetry = nextRetry(entry)
                refreshLifecycle(&entry)
                state.entries[process.pid] = entry
                return .capabilityUnsupported(capability)
            case .cannotComplete:
                return cannotComplete(&state, entry, capability, time, policy)
            case .invalidUIElement, .invalidObserver:
                return rebuild(&state, entry, error)
            case .apiDisabled:
                return permissionFailed(&state)
            case .invalidArgument, .genericFailure:
                return sparseFailure(&state, entry, capability, error, time, policy)
            }
        }
    }

    private static func callback(_ state: inout AxObserverHealthState, _ process: ProcessGeneration,
                                 _ generation: UInt64,
                                 _ capability: AxNotificationCapability) -> AxObserverHealthDecision {
        guard var entry = state.entries[process.pid] else { return .ignored(.unknownProcess) }
        guard entry.process == process else { return .ignored(.staleProcessGeneration) }
        guard entry.diagnostics.observerGeneration == generation
        else { return .ignored(.staleObserverGeneration) }
        // The observer can deliver an event before the registration call returns on its worker.
        if entry.notifications[capability] == .subscribing { return .callbackAccepted(capability) }
        guard entry.notifications[capability] == .subscribed else { return .ignored(.notificationState) }
        entry.diagnostics.resetCannotComplete(capability)
        refreshLifecycle(&entry)
        state.entries[process.pid] = entry
        return .callbackAccepted(capability)
    }

    private static func cannotComplete(_ state: inout AxObserverHealthState, _ entry: AxProcessObserverHealth,
                                       _ capability: AxNotificationCapability, _ time: MonotonicTimestamp,
                                       _ policy: AxObserverRetryPolicy) -> AxObserverHealthDecision {
        var entry = entry
        let refusalCount = entry.diagnostics.recordCannotComplete(capability)
        let sparse = refusalCount > policy.shortRetryLimit
        let delay = sparse
            ? policy.sparseDelay(refusalCount - policy.shortRetryLimit)
            : policy.shortDelay(refusalCount)
        let retry = adding(delay, to: time)
        entry.notifications[capability] = .cooldown(until: retry)
        entry.lifecycle = .unresponsive
        entry.diagnostics.lastError = .cannotComplete
        entry.diagnostics.nextRetry = nextRetry(entry)
        state.entries[entry.process.pid] = entry
        return .retryScheduled(capability, at: retry, sparse: sparse)
    }

    private static func sparseFailure(_ state: inout AxObserverHealthState, _ entry: AxProcessObserverHealth,
                                      _ capability: AxNotificationCapability, _ error: AxObserverError,
                                      _ time: MonotonicTimestamp,
                                      _ policy: AxObserverRetryPolicy) -> AxObserverHealthDecision {
        var entry = entry
        let retry = adding(policy.sparseCooldown, to: time)
        entry.notifications[capability] = .cooldown(until: retry)
        entry.lifecycle = .degraded
        entry.diagnostics.lastError = error
        entry.diagnostics.nextRetry = nextRetry(entry)
        state.entries[entry.process.pid] = entry
        return .retryScheduled(capability, at: retry, sparse: true)
    }

    private static func rebuild(_ state: inout AxObserverHealthState, _ entry: AxProcessObserverHealth,
                                _ error: AxObserverError) -> AxObserverHealthDecision {
        var entry = entry
        let cancelled = entry.diagnostics.observerGeneration
        entry.diagnostics.observerGeneration &+= 1
        entry.diagnostics.observerCreationAttempts += 1
        entry.observer = .creating
        entry.diagnostics.lastError = error
        entry.diagnostics.resetCannotComplete()
        entry.diagnostics.nextRetry = nil
        resetAttemptableCapabilities(&entry)
        entry.lifecycle = .recovering
        state.entries[entry.process.pid] = entry
        return .observerRebuildRequired(cancelledGeneration: cancelled,
                                        replacementGeneration: entry.diagnostics.observerGeneration)
    }

    private static func permissionFailed(_ state: inout AxObserverHealthState) -> AxObserverHealthDecision {
        state.permission = .refused
        for pid in Array(state.entries.keys) {
            guard var entry = state.entries[pid] else { continue }
            resetAttemptableCapabilities(&entry)
            entry.lifecycle = .globalPermissionFailure
            entry.observer = .absent
            entry.diagnostics.lastError = .apiDisabled
            entry.diagnostics.nextRetry = nil
            state.entries[pid] = entry
        }
        return .globalPermissionFailed
    }

    private static func permissionRestored(_ state: inout AxObserverHealthState) -> AxObserverHealthDecision {
        guard state.permission != .granted else { return .ignored(.noRecoveryNeeded) }
        state.permission = .granted
        for pid in Array(state.entries.keys) {
            guard var entry = state.entries[pid], entry.lifecycle == .globalPermissionFailure else { continue }
            entry.observer = .absent
            entry.lifecycle = .recovering
            entry.diagnostics.consecutiveObserverCreationFailures = 0
            state.entries[pid] = entry
        }
        return .globalRecoveryStarted(state.entries.values.map(\.process).sorted())
    }

    private static func recovery(_ state: inout AxObserverHealthState, _ process: ProcessGeneration,
                                 _ trigger: AxRecoveryTrigger,
                                 _ time: MonotonicTimestamp) -> AxObserverHealthDecision {
        if let reason = state.permission.blocked { return .ignored(reason) }
        guard var entry = state.entries[process.pid] else { return .ignored(.unknownProcess) }
        guard entry.process == process else { return .ignored(.staleProcessGeneration) }
        let bypassCooldown = trigger == .otherAxCallSucceeded
        let recoverable = entry.notifications.filter {
            guard case let .cooldown(until) = $0.value else { return false }
            return bypassCooldown || time >= until
        }.map(\.key)
        guard !recoverable.isEmpty else {
            return .ignored(entry.diagnostics.nextRetry == nil ? .noRecoveryNeeded : .cooldown)
        }
        for capability in recoverable { entry.notifications[capability] = .unattempted }
        entry.diagnostics.nextRetry = nextRetry(entry)
        entry.lifecycle = .recovering
        state.entries[process.pid] = entry
        return .recoveryStarted(trigger)
    }

    private static func teardown(_ state: inout AxObserverHealthState,
                                 _ process: ProcessGeneration) -> AxObserverHealthDecision {
        guard let entry = state.entries[process.pid] else { return .ignored(.unknownProcess) }
        guard entry.process == process else { return .ignored(.staleProcessGeneration) }
        state.entries[process.pid] = nil
        return .tornDown(cancelledObserverGeneration: entry.diagnostics.observerGeneration)
    }

    private static func resetAttemptableCapabilities(_ entry: inout AxProcessObserverHealth) {
        for capability in AxNotificationCapability.allCases {
            if entry.notifications[capability] != .unsupported {
                entry.notifications[capability] = .unattempted
            }
        }
    }

    private static func refreshLifecycle(_ entry: inout AxProcessObserverHealth) {
        let hasCooldown = entry.notifications.values.contains {
            if case .cooldown = $0 { return true }; return false
        }
        if hasCooldown { entry.lifecycle = .degraded }
        else if !entry.capabilities.isEmpty { entry.lifecycle = .healthy }
        else if entry.notifications.values.contains(.subscribing) { entry.lifecycle = .registering }
        else { entry.lifecycle = .degraded }
    }

    private static func nextRetry(_ entry: AxProcessObserverHealth) -> MonotonicTimestamp? {
        entry.notifications.values.compactMap {
            if case let .cooldown(until) = $0 { return until }; return nil
        }.min()
    }

    private static func adding(_ value: UInt64, to time: MonotonicTimestamp) -> MonotonicTimestamp {
        let (sum, overflow) = time.rawValue.addingReportingOverflow(value)
        return MonotonicTimestamp(rawValue: overflow ? .max : sum)
    }
}
