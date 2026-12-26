import Cocoa
import ApplicationServices

// Immutable handles to remote objects. AX messaging runs on AXCallScheduler.
// An element is never used as a unique window or process identifier.
struct AxReference: Equatable {
    let value: AXUIElement
    init(_ value: AXUIElement) { self.value = value }
}

struct AxSubscription: AxObserverSource {
    let observer: AXObserver
    let element: AXUIElement
    let nonWindowElements = Locked([AxReference]())
    var observerID: ObjectIdentifier { ObjectIdentifier(observer) }

    // The first registration takes about 25 ms per app, subsequent ones about 0.1 ms on the same observer.
    func subscribe(to notification: String) -> AXError {
        AXObserverAddNotification(observer, element, notification as CFString, nil)
    }
}

private extension AxObservers.Entry where Source == AxSubscription {
    func deliver(_ update: @escaping () -> Void) {
        process.deliver { if self.isActive { update() } }
    }
}

extension ProcessGeneration {
    func deliver(_ update: @escaping () -> Void) {
        DispatchQueue.main.async {
            guard Applications.isCurrent(self) else { return }
            update()
        }
    }
}

// One application-level observer receives descendant notifications. Per-window
// sources leak when windows disappear without a destruction callback (#5612).
struct AxObserverRegistry {
    private init() {}
    private static let state = Locked(AxObserverRegistry())

    private typealias ObserverEntry = AxObservers<AxSubscription>.Entry
    private var observers = AxObservers<AxSubscription>()
    private var health = AxObserverHealthState(permission: .awaitingGrant)
    private var recoveryTickArmed = false
    private static let titleSources = Locked(Set<ProcessGeneration>())

    #if DEBUG
    // AppKit cannot reproduce the silent closes of custom toolkits. QA can suppress just that signal here.
    private static var mutedDestroyPids = Set<pid_t>()

    static func muteDestroys(pids: Set<pid_t>) {
        mutedDestroyPids = pids
        for window in Windows.list where pids.contains(window.application.pid) {
            window.axDestroy = AxDestroyCorrelation()
        }
    }
    #endif

    // Dead elements cannot answer for their window. CFEqual compares locally in about 30 ns.
    private static let trackedElements = Locked([ProcessGeneration: [CGWindowID: AxReference]]())

    static func deliversTitles(_ process: ProcessGeneration) -> Bool {
        titleSources.withLock { $0.contains(process) }
    }

    static func noteTrackedElement(_ process: ProcessGeneration, wid: CGWindowID, element: AXUIElement?) {
        trackedElements.withLock { map in
            if let element {
                map[process, default: [:]][wid] = AxReference(element)
            } else {
                map[process]?[wid] = nil
                if map[process]?.isEmpty == true { map[process] = nil }
            }
        }
    }

    private static func trackedWid(of element: AXUIElement, in process: ProcessGeneration) -> CGWindowID? {
        trackedElements.withLock { map in
            map[process]?.first { CFEqual($0.value.value, element) }?.key
        }
    }

    static func processStarted(_ process: ProcessGeneration) {
        guard RemoteAXProcess(process.pid) != nil else { return }
        onAxThread { $0.register(process) }
    }

    static func processExited(_ process: ProcessGeneration) {
        onAxThread {
            guard $0.health.entry(for: process) != nil else { return }
            $0.teardown(process.pid)
        }
    }

    static func recover(_ pid: pid_t, _ trigger: AxRecoveryTrigger) {
        onAxThread { $0.recoverOnAxThread(pid, trigger) }
    }

    private mutating func recoverOnAxThread(_ pid: pid_t, _ trigger: AxRecoveryTrigger) {
        guard let process = health.entries[pid]?.process else { return }
        guard let entry = observers[pid] else { return startObserverCreation(process) }
        let decision = AxObserverHealth.reduce(&health,
            .recoveryTriggered(entry.process, trigger, at: Self.now()))
        guard case .recoveryStarted = decision else { return }
        subscribeAll(entry.process)
        publishHealth(entry.process)
    }

    static func startRecoveryTicks() {
        onAxThread { $0.armRecoveryTickIfNeeded() }
    }

    private mutating func armRecoveryTickIfNeeded() {
        guard !recoveryTickArmed, health.awaitsRecovery else { return }
        recoveryTickArmed = true
        Self.onAxThread(after: 30) {
            $0.recoveryTickArmed = false
            $0.recoverAllOnAxThread(.recoveryTick)
            $0.armRecoveryTickIfNeeded()
        }
    }

    static func recoverAll(_ trigger: AxRecoveryTrigger) {
        onAxThread { $0.recoverAllOnAxThread(trigger) }
    }

    private mutating func recoverAllOnAxThread(_ trigger: AxRecoveryTrigger) {
        if health.permission != .granted, AccessibilityPermission.status == .granted {
            restoreGlobalPermission()
            return
        }
        for pid in health.entries.keys { recoverOnAxThread(pid, trigger) }
    }

    static func accessibilityGranted() {
        onAxThread {
            guard AccessibilityPermission.status == .granted else { return }
            $0.restoreGlobalPermission()
        }
    }

    private mutating func restoreGlobalPermission() {
        let decision = AxObserverHealth.reduce(&health, .globalPermissionRestored(at: Self.now()))
        guard case let .globalRecoveryStarted(processes) = decision else { return }
        for process in processes {
            releaseObserver(process.pid)
            startObserverCreation(process)
        }
    }

    private mutating func register(_ process: ProcessGeneration) {
        let decision = AxObserverHealth.reduce(&health, .processStarted(process))
        if case let .processGenerationReplaced(previous, _) = decision {
            releaseObserver(previous.pid)
            Self.trackedElements.withLock { $0[previous] = nil }
        }
        if case .ignored = decision { return }
        startObserverCreation(process)
    }

    private mutating func startObserverCreation(_ process: ProcessGeneration) {
        let decision = AxObserverHealth.reduce(&health, .beginObserverCreation(process, at: Self.now()))
        guard case let .observerCreationStarted(generation) = decision else { return }
        createObserver(process, generation: generation)
    }

    private mutating func createObserver(_ process: ProcessGeneration, generation: UInt64) {
        let made = makeObserver(process, generation: generation)
        let decision = AxObserverHealth.reduce(&health, .observerCreationResult(process,
            observerGeneration: generation, error: made.error, at: Self.now()))
        guard case .ready(let entry) = made, case .observerReady = decision else {
            if case let .observerCreationRetry(at) = decision { scheduleObserverCreationRetry(process, at) }
            if case .globalPermissionFailed = decision {
                Logger.debug { "ax provider: accessibility API disabled" }
                for pid in observers.pids { releaseObserver(pid) }
            }
            publishHealth(process)
            return
        }
        observers.install(entry)
        installSource(entry)
        subscribeAll(process)
        publishHealth(process)
    }

    private enum Creation {
        case ready(ObserverEntry)
        case failed(AxObserverError)

        var error: AxObserverError? {
            guard case .failed(let error) = self else { return nil }
            return error
        }
    }

    private func makeObserver(_ process: ProcessGeneration, generation: UInt64) -> Creation {
        guard let remote = RemoteAXProcess(process.pid) else { return .failed(.invalidArgument) }
        var observer: AXObserver?
        let result = AXObserverCreate(remote.pid, Self.callback, &observer)
        guard result == .success, let observer else {
            let error = Self.error(from: result)
            return .failed(error)
        }
        let subscription = AxSubscription(observer: observer, element: remote.application)
        return .ready(ObserverEntry(process: process, subscription: subscription, observerGeneration: generation))
    }

    private mutating func scheduleObserverCreationRetry(_ process: ProcessGeneration,
                                               _ deadline: MonotonicTimestamp) {
        armRecoveryTickIfNeeded()
        let delay = Self.delay(until: deadline)
        Self.onAxThread(after: delay) { $0.startObserverCreation(process) }
    }

    // A default-mode source stops delivering while scrolling or tracking a menu.
    private func installSource(_ entry: ObserverEntry) {
        guard let runLoop = BackgroundWork.axSemanticsThread?.runLoop else { return }
        CFRunLoopAddSource(runLoop, AXObserverGetRunLoopSource(entry.subscription.observer), .commonModes)
    }

    // AXFocusedUIElementChanged degrades JetBrains apps, LibreOffice and MATLAB.
    private mutating func subscribeAll(_ process: ProcessGeneration) {
        for capability in AxNotificationCapability.allCases where capability.isEnabled {
            subscribe(process, capability)
        }
    }

    private mutating func subscribe(_ process: ProcessGeneration, _ capability: AxNotificationCapability) {
        let begun = AxObserverHealth.reduce(&health, .beginSubscription(process, capability))
        guard case let .subscriptionStarted(_, observerGeneration) = begun,
              let entry = observers[process.pid], entry.process == process else { return }
        AXCallScheduler.shared.schedule(key: .subscribe(capability),
                                        context: "axSemantics", pid: process.pid) {
            guard entry.isActive else { return }
            let result = entry.subscription.subscribe(to: capability.notificationName)
            if result != .success && result != .notificationAlreadyRegistered {
                Logger.debug { "axobs pid=\(process.pid) \(capability.telemetryName) refused \(result.rawValue)" }
            }
            Self.onAxThread {
                $0.applySubscriptionResult(process, observerGeneration, capability, Self.result(from: result))
            }
        }
    }

    private mutating func applySubscriptionResult(_ process: ProcessGeneration, _ observerGeneration: UInt64,
                                         _ capability: AxNotificationCapability,
                                         _ result: AxSubscriptionResult) {
        let hadNothing = health.entry(for: process)?.capabilities.isEmpty ?? true
        let decision = AxObserverHealth.reduce(&health, .subscriptionResult(process,
            observerGeneration: observerGeneration, capability, result, at: Self.now()))
        publishHealth(process)
        if decision == .capabilitySubscribed(.focusedWindowChanged, afterRetry: true),
           let entry = observers[process.pid], entry.process == process, entry.observerGeneration == observerGeneration {
            entry.deliver { AttentionEngine.focusSubscriptionRestored(process) { entry.isActive } }
        }
        // Rescanning for every retry cost 903 scans in 55 minutes with six unresponsive apps.
        if hadNothing, case .capabilitySubscribed = decision {
            process.deliver {
                // Previously refused surfaces may now answer even when the window set has not changed (#6031).
                Applications.tracked(process.pid)?.acquisitions.resetAttempts()
                Applications.manuallyRefreshAllWindows()
            }
        }
        switch decision {
        case let .retryScheduled(_, at, _): scheduleRetry(process, at)
        case .observerRebuildRequired(_, let generation):
            releaseObserver(process.pid)
            createObserver(process, generation: generation)
        case .globalPermissionFailed:
            Logger.debug { "ax provider: accessibility API disabled" }
            for pid in observers.pids { releaseObserver(pid) }
        default: break
        }
    }

    private mutating func scheduleRetry(_ process: ProcessGeneration, _ deadline: MonotonicTimestamp) {
        armRecoveryTickIfNeeded()
        let delay = Self.delay(until: deadline)
        Self.onAxThread(after: delay) { state in
            guard state.health.entry(for: process) != nil else { return }
            let decision = AxObserverHealth.reduce(&state.health, .cooldownElapsed(process, at: Self.now()))
            guard case .recoveryStarted = decision else { return }
            state.subscribeAll(process)
            state.publishHealth(process)
        }
    }

    private mutating func teardown(_ pid: pid_t) {
        guard let process = health.entries[pid]?.process else { return }
        _ = AxObserverHealth.reduce(&health, .teardown(process))
        releaseObserver(pid)
        Self.trackedElements.withLock { $0[process] = nil }
    }

    private static func setTitleCapability(_ process: ProcessGeneration, _ delivers: Bool) {
        titleSources.withLock { sources in
            if delivers { sources.insert(process) } else { sources.remove(process) }
        }
    }

    private mutating func releaseObserver(_ pid: pid_t) {
        guard let entry = observers.remove(pid) else { return }
        Self.setTitleCapability(entry.process, false)
        guard let runLoop = BackgroundWork.axSemanticsThread?.runLoop else { return }
        CFRunLoopRemoveSource(runLoop, AXObserverGetRunLoopSource(entry.subscription.observer), .commonModes)
    }

    private static let callback: AXObserverCallback = { observer, element, notification, _ in
        guard let thread = BackgroundWork.axSemanticsThread else { return }
        thread.preconditionIsCurrent()
        guard let capability = AxNotificationCapability(notificationName: notification as String) else { return }
        state.withLock {
            guard let entry = $0.observers.registration(of: observer) else { return }
            $0.handle(entry, capability, element)
        }
    }

    private mutating func handle(_ entry: ObserverEntry, _ capability: AxNotificationCapability, _ element: AXUIElement) {
        let observerGeneration = entry.observerGeneration
        let decision = AxObserverHealth.reduce(&health, .callback(entry.process,
            observerGeneration: observerGeneration, capability, at: Self.now()))
        guard case .callbackAccepted = decision else { return }
        #if DEBUG
        entry.deliver { TrackingTelemetryRecorder.axNotification(entry.process.pid, observerGeneration: observerGeneration) }
        #endif
        switch capability {
        case .titleChanged: refreshTitle(entry, element)
        case .elementDestroyed: windowDestroyed(entry, element)
        case .windowCreated: windowCreated(entry, element)
        case .focusedWindowChanged, .mainWindowChanged, .focusedTabChanged:
            resolveWid(entry, element, capability: capability)
        }
    }

    private func refreshTitle(_ entry: ObserverEntry, _ element: AXUIElement) {
        let process = entry.process
        // A single Chrome AXStaticText accounted for 88 of 100 title notifications in 45 seconds.
        let ignored = entry.subscription.nonWindowElements
        guard !ignored.withLock({ $0.contains { CFEqual($0.value, element) } }) else { return }
        let trackedWid = Self.trackedWid(of: element, in: process)
        AXCallScheduler.shared.schedule(key: .title(ObjectIdentifier(element)),
                                        context: "axSemantics", pid: process.pid) { [ref = AxReference(element)] in
            guard entry.isActive else { return }
            let element = ref.value
            let wid: CGWindowID
            let axTitle: String
            if let trackedWid {
                guard let title = try? element.attributes([kAXTitleAttribute]).title else { return }
                wid = trackedWid
                axTitle = title
            } else {
                guard let attributes = try? element.attributes([kAXTitleAttribute, kAXRoleAttribute]) else { return }
                switch AxTitleNotificationPolicy.verdict(role: attributes.role, title: attributes.title) {
                case .ignoreNotTheWindow:
                    ignored.withLock {
                        if $0.count == 32 { $0.removeFirst() }
                        $0.append(ref)
                    }
                    return
                case .ignoreNoTitle, .ignoreUnknownRole: return
                case .apply(let title):
                    guard let id = try? element.cgWindowId() else { return }
                    Self.offerElement(entry, id, ref, source: "axTitle")
                    wid = id
                    axTitle = title
                }
            }
            let title = Window.axOrLiveWindowServerTitle(axTitle, wid)
            entry.deliver { Applications.applyObservedTitle(wid: wid, source: ref, axTitle: axTitle, title: title) }
        }
    }

    private func windowDestroyed(_ entry: ObserverEntry, _ element: AXUIElement) {
        let process = entry.process
        guard let wid = Self.trackedWid(of: element, in: process) else { return }
        let time = ProcessInfo.processInfo.systemUptime
        entry.deliver { [ref = AxReference(element)] in
            #if DEBUG
            guard !Self.mutedDestroyPids.contains(process.pid) else { return }
            #endif
            guard let window = Windows.byWindowId[wid], window.application.process == process, window.axUiElement == ref.value else { return }
            window.axDestroy.note(at: time)
            Logger.debug { "axDestroy #\(wid) pid=\(process.pid) → reconciling" }
            TrackedWindowStateBridge.dispatch(.axElementEnded(wid: wid))
        }
    }

    private func windowCreated(_ entry: ObserverEntry, _ element: AXUIElement) {
        let pid = entry.process.pid
        AXCallScheduler.shared.schedule(key: .created(ObjectIdentifier(element)),
                                        context: "axSemantics", pid: pid) { [ref = AxReference(element)] in
            guard entry.isActive else { return }
            let wid = try ref.value.cgWindowId()
            let group = ref.value.tabGroupObservation()
            entry.deliver {
                Applications.applyObservedWindowCreated(wid: wid, pid: pid, element: ref.value, tabGroup: group)
            }
        }
    }

    private static func offerElement(_ entry: ObserverEntry, _ wid: CGWindowID, _ ref: AxReference, source: String) {
        guard !trackedElements.withLock({ $0[entry.process]?[wid] != nil }) else { return }
        entry.deliver {
            Applications.applyObservedElement(wid: wid, pid: entry.process.pid, element: ref.value, source: source)
        }
    }

    private func resolveWid(_ entry: ObserverEntry, _ element: AXUIElement, capability: AxNotificationCapability) {
        let pid = entry.process.pid
        // Main and focused notifications can arrive together. Only the main one carries the tab group.
        AXCallScheduler.shared.schedule(key: .resolve(capability),
                                        context: "axSemantics", pid: pid) { [ref = AxReference(element)] in
            guard entry.isActive else { return }
            let wid = try ref.value.cgWindowId()
            Self.offerElement(entry, wid, ref, source: capability.telemetryName)
            if capability == .focusedTabChanged {
                #if DEBUG
                entry.deliver { TrackingTelemetryRecorder.axFocusedTabSignal(pid: pid, wid: wid) }
                #endif
                return
            }
            let group = capability == .mainWindowChanged ? ref.value.tabGroupObservation() : nil
            entry.deliver {
                if let group {
                    Applications.applyObservedTabGroup(wid: wid, pid: pid, observation: group, source: "axMainWindow")
                }
                AttentionEngine.axSemanticFocus(pid: pid, wid: wid)
            }
        }
    }

    private func publishHealth(_ process: ProcessGeneration) {
        guard let entry = health.entry(for: process) else { return }
        Self.setTitleCapability(process, entry.capabilities.contains(.titleChanged))
        #if DEBUG
        let capabilities = Array(entry.capabilities)
        let diagnostics = entry.diagnostics
        let lifecycle = entry.lifecycle
        process.deliver {
            TrackingTelemetryRecorder.axProviderHealth(pid: process.pid, state: lifecycle,
                observerGeneration: diagnostics.observerGeneration, attempts: diagnostics.attemptCount,
                capabilities: capabilities, lastError: diagnostics.lastError)
        }
        #endif
    }

    private static func onAxThread(after delay: TimeInterval = 0,
                                   _ update: @escaping (inout AxObserverRegistry) -> Void) {
        guard let thread = BackgroundWork.axSemanticsThread else { return }
        let apply = {
            thread.preconditionIsCurrent()
            state.withLock(update)
        }
        if delay > 0 { thread.asyncAfter(delay, apply) } else { thread.async(apply) }
    }

    private static func now() -> MonotonicTimestamp {
        MonotonicTimestamp(rawValue: DispatchTime.now().uptimeNanoseconds)
    }

    private static func delay(until deadline: MonotonicTimestamp) -> TimeInterval {
        let now = Self.now().rawValue
        guard deadline.rawValue > now else { return 0 }
        return Double(deadline.rawValue - now) / 1_000_000_000
    }

    // Finder can create five tabs in one millisecond. A process-wide scheduler key drops intermediate elements.
    private static func error(from result: AXError) -> AxObserverError {
        switch result {
        case .notificationUnsupported: return .notificationUnsupported
        case .notImplemented: return .notImplemented
        case .cannotComplete: return .cannotComplete
        case .invalidUIElement: return .invalidUIElement
        case .invalidUIElementObserver: return .invalidObserver
        case .apiDisabled: return .accessDenied(hasFullAccess: AccessibilityPermission.status == .granted)
        case .illegalArgument: return .invalidArgument
        default: return .genericFailure
        }
    }

    private static func result(from axError: AXError) -> AxSubscriptionResult {
        switch axError {
        case .success: return .success
        case .notificationAlreadyRegistered: return .alreadyRegistered
        default: return .failed(error(from: axError))
        }
    }
}

extension AxNotificationCapability {
    var notificationName: String {
        switch self {
        case .focusedWindowChanged: return kAXFocusedWindowChangedNotification
        case .mainWindowChanged: return kAXMainWindowChangedNotification
        case .titleChanged: return kAXTitleChangedNotification
        case .focusedTabChanged: return "AXFocusedTabChanged"
        case .windowCreated: return kAXWindowCreatedNotification
        case .elementDestroyed: return kAXUIElementDestroyedNotification
        }
    }

    init?(notificationName: String) {
        guard let match = Self.allCases.first(where: { $0.notificationName == notificationName }) else {
            return nil
        }
        self = match
    }
}
