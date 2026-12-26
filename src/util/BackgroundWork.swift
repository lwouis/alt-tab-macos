import Foundation

final class MainQueueAction {
    private typealias Body = () -> Void
    private enum Phase {
        case ready(Body)
        case scheduled(Body)
        case cancelled
        case performed
    }
    private var phase: Phase

    init(_ body: @escaping () -> Void) {
        phase = .ready(body)
    }

    func schedule(at deadline: DispatchTime) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard case .ready(let body) = phase else { return }
        phase = .scheduled(body)
        DispatchQueue.main.asyncAfter(deadline: deadline) { self.perform() }
        #if TRACE_SCHEDULING
        SchedulingTrace.observe?(self, deadline)
        #endif
    }

    func schedule(wallDeadline: DispatchWallTime) {
        dispatchPrecondition(condition: .onQueue(.main))
        guard case .ready(let body) = phase else { return }
        phase = .scheduled(body)
        DispatchQueue.main.asyncAfter(wallDeadline: wallDeadline) { self.perform() }
    }

    func perform() {
        dispatchPrecondition(condition: .onQueue(.main))
        switch phase {
        case .ready(let body), .scheduled(let body):
            phase = .performed
            body()
        case .performed, .cancelled: break
        }
    }

    func cancel() {
        dispatchPrecondition(condition: .onQueue(.main))
        if case .performed = phase { return }
        phase = .cancelled
    }

    var isCancelled: Bool {
        dispatchPrecondition(condition: .onQueue(.main))
        if case .cancelled = phase { return true }
        return false
    }
}

#if DEBUG
struct QueuePeaks {
    struct Sampler {
        let label: String
        let read: () -> Double
    }

    private let samplers: [Sampler]
    private var peaks: [Double]
    private var ticks = 0

    init(_ samplers: [Sampler]) {
        self.samplers = samplers
        peaks = Array(repeating: 0, count: samplers.count)
    }

    mutating func sample() -> [String: Double]? {
        for index in samplers.indices {
            peaks[index] = max(peaks[index], samplers[index].read())
        }
        ticks += 1
        guard ticks == 32 else { return nil }
        ticks = 0
        var frame = [String: Double](minimumCapacity: samplers.count)
        for index in samplers.indices {
            frame[samplers[index].label] = peaks[index]
            peaks[index] = 0
        }
        return frame
    }
}
#endif

enum BackgroundWork {
    enum EventLoop: String, CaseIterable {
        case inputDevices, trackpadGestures, missionControl, cliMessages, axSemantics
    }

    static let inputDevicesThread = BackgroundThreadWithRunLoop(.inputDevices)
    static let trackpadGesturesThread = BackgroundThreadWithRunLoop(.trackpadGestures)
    static let missionControlThread = BackgroundThreadWithRunLoop(.missionControl)
    static let cliEventsThread = BackgroundThreadWithRunLoop(.cliMessages)
    static let axSemanticsThread = BackgroundThreadWithRunLoop(.axSemantics)

    static let repeatingKeyQueue = DispatchQueue(label: "repeatingKey", qos: .userInteractive)
    static let screenshotsQueue = LabeledOperationQueue(.screenshots)
    static let accessibilityCommandsQueue = LabeledOperationQueue(.axCommands)
    static let crashReportsQueue = LabeledOperationQueue(.crashReports)
    static let permissionsCheckQueue = LabeledOperationQueue(.permissionsCheck)
    // The permission check waits for a bounded time on this second queue.
    static let permissionsSystemCallsQueue = LabeledOperationQueue(.permissionsSystemCalls)
    static let axQueryFirstTryQueue = LabeledOperationQueue(.axQueryFirstTry)
    static let axQueryScanQueue = LabeledOperationQueue(.axQueryScan)
    static let axQueryRetryQueue = LabeledOperationQueue(.axQueryRetry)
    static let windowServerQueue = LabeledOperationQueue(.cgsCall)
    static let processQueue = LabeledOperationQueue(.processCall)
    static let recoveryQueue = LabeledOperationQueue(.inputRecovery)

    static var queues: [LabeledOperationQueue] {
        [screenshotsQueue, accessibilityCommandsQueue, axQueryFirstTryQueue, axQueryScanQueue, axQueryRetryQueue,
         windowServerQueue, processQueue, crashReportsQueue, permissionsCheckQueue, permissionsSystemCallsQueue, recoveryQueue]
    }

    static var parallelismLimit: Int {
        queues.reduce(EventLoop.allCases.count + 1) { $0 + $1.capacity }
    }

    #if DEBUG
    // dev-only helpers to inspect thread count / queue depth; call from lldb when diagnosing
    private static func logQueues() -> Void {
        var map = [String:Int]()
        for queue in queues {
            map[queue.label] = queue.executingCount
        }
        let prettyPrintMap = map.sorted { $0.key < $1.key }.map { "\($0.key): \($0.value)" }.joined(separator: ", ")
        Logger.debug { prettyPrintMap }
    }

    private static func logThreads() -> Void {
        var count: mach_msg_type_number_t = 0
        var threadList: thread_act_array_t?
        let kr = task_threads(mach_task_self_, &threadList, &count)
        guard kr == KERN_SUCCESS, let threads = threadList else { return }
        var namedThreads = [String]()
        var unnamedThreadsCount = 0
        for i in 0..<Int(count) {
            let thread = threads[i]
            defer { mach_port_deallocate(mach_task_self_, thread) }
            if let pth = pthread_from_mach_thread_np(thread) {
                var nameBuffer = [CChar](repeating: 0, count: 64)
                if pthread_getname_np(pth, &nameBuffer, nameBuffer.count) == 0 {
                    let name = String(decoding: nameBuffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self)
                    if !name.isEmpty {
                        namedThreads.append(name)
                    } else {
                        unnamedThreadsCount += 1
                    }
                }
            }
        }
        vm_deallocate(mach_task_self_,
            vm_address_t(bitPattern: threads),
            vm_size_t(count) * vm_size_t(MemoryLayout<thread_t>.size))
        Logger.info { "\(namedThreads.count) named threads:\(namedThreads.sorted())" }
        Logger.info { "\(unnamedThreadsCount) unnamed threads (e.g. from GCD queues)" }
    }
    #endif

    final class BackgroundThreadWithRunLoop {
        let runLoop: CFRunLoop

        fileprivate init?(_ event: EventLoop) {
            let name = event.rawValue
            let started = DispatchSemaphore(value: 0)
            let published = Locked<CFRunLoop?>(nil)
            let thread = Thread {
                // Without a source CFRunLoopRun returns immediately, before clients can register.
                var context = CFRunLoopSourceContext()
                context.perform = { _ in }
                guard let loop = CFRunLoopGetCurrent(), let source = CFRunLoopSourceCreate(nil, 0, &context) else {
                    started.signal()
                    return
                }
                CFRunLoopAddSource(loop, source, .commonModes)
                published.snapshot = loop
                started.signal()
                Logger.debug { "Thread ready" }
                CFRunLoopRun()
            }
            thread.name = name
            thread.qualityOfService = .userInteractive
            thread.start()
            started.wait()
            guard let loop = published.snapshot else {
                Logger.error { "Could not start event loop: \(name)" }
                return nil
            }
            runLoop = loop
        }

        func preconditionIsCurrent() {
            precondition(CFRunLoopGetCurrent() === runLoop)
        }

        func async(_ block: @escaping () -> Void) {
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
            CFRunLoopWakeUp(runLoop)
        }

        func asyncAfter(_ seconds: Double, _ block: @escaping () -> Void) {
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + seconds, 0, 0, 0) { _ in block() }
            CFRunLoopTimerSetTolerance(timer, seconds / 10)
            CFRunLoopAddTimer(runLoop, timer, .commonModes)
            CFRunLoopWakeUp(runLoop)
        }
    }
}

final class LabeledOperationQueue {
    enum Role: String, CaseIterable {
        case screenshots, axCommands, crashReports, permissionsCheck, permissionsSystemCalls, inputRecovery
        case axQueryFirstTry, axQueryScan, axQueryRetry, cgsCall, processCall

        var parallelism: Int {
            switch self {
            case .screenshots, .axQueryFirstTry: 8
            case .axQueryScan, .axQueryRetry: 6
            case .axCommands, .cgsCall: 4
            case .processCall: 2
            case .crashReports, .permissionsCheck, .permissionsSystemCalls, .inputRecovery: 1
            }
        }

        // AX is synchronous Mach IPC. macOS donates the sender's QoS to the target application.
        var qos: DispatchQoS {
            switch self {
            case .axQueryFirstTry, .screenshots, .axCommands, .permissionsCheck, .permissionsSystemCalls: .userInteractive
            case .axQueryScan, .processCall, .cgsCall, .inputRecovery: .userInitiated
            case .axQueryRetry, .crashReports: .utility
            }
        }
    }

    let role: Role
    private let operations: OperationQueue
    private let underlying: DispatchQueue

    fileprivate init(_ role: Role) {
        self.role = role
        underlying = DispatchQueue(label: role.rawValue, qos: role.qos, attributes: .concurrent)
        operations = OperationQueue()
        operations.maxConcurrentOperationCount = role.parallelism
        // The SDK imports this reference as assign. Store both queues together.
        operations.underlyingQueue = underlying
    }

    var operationCount: Int { operations.operationCount }

    var label: String { underlying.label }
    var capacity: Int { operations.maxConcurrentOperationCount }
    #if DEBUG
    var executingCount: Int { operations.operations.count { $0.isExecuting } }
    #endif

    func addOperation(priority: Operation.QueuePriority = .normal, _ block: @escaping () -> Void) {
        if priority == .normal { return operations.addOperation(block) }
        let operation = BlockOperation(block: block)
        operation.queuePriority = priority
        operations.addOperation(operation)
    }

    func addOperationAfter(deadline: DispatchTime, priority: Operation.QueuePriority = .normal,
                           _ block: @escaping () -> Void) {
        underlying.asyncAfter(deadline: deadline) { [weak self] in
            self?.addOperation(priority: priority, block)
        }
    }
}
