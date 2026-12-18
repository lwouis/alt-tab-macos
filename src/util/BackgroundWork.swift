import Foundation

// queues and dedicated threads to observe background events such as keyboard inputs, or Mission Control's accessibility notifications
class BackgroundWork {
    // we use Threads when the APIs we observe require a RunLoop (e.g. CGEvent.tapCreate, AXObserverGetRunLoopSource, CFMessagePortCreateRunLoopSource)
    // when possible, we prefer OperationQueues
    static var keyboardAndMouseAndTrackpadEventsThread: BackgroundThreadWithRunLoop!
    static var missionControlThread: BackgroundThreadWithRunLoop!
    static var cliEventsThread: BackgroundThreadWithRunLoop!
    static var axSemanticsThread: BackgroundThreadWithRunLoop!

    // we use an OperationQueue for most tasks, especially when we need to call blocking APIs in parallel
    static var repeatingKeyQueue: LabeledOperationQueue!
    static var screenshotsQueue: LabeledOperationQueue!
    static var accessibilityCommandsQueue: LabeledOperationQueue!
    static var crashReportsQueue: LabeledOperationQueue!
    static var permissionsCheckQueue: LabeledOperationQueue!
    static var permissionsSystemCallsQueue: LabeledOperationQueue!

    // Lazy schedulers can initialize on different threads.
    private static let budgetLock = NSLock()
    private static var totalPotentialThreadCount = 0

    static func preStart() {
        // we make calls to the system permissions API to know if permissions are granted, at launch and when tccd reports a change
        permissionsCheckQueue = LabeledOperationQueue("permissionsCheck", .userInteractive, 1)
        // if macOS is overwhelmed, let's reduce the pressure on it by calling permission APIs one at a time
        permissionsSystemCallsQueue = LabeledOperationQueue("permissionsSystemCalls", .userInteractive, 1)
        // we update cachedSCWindows during the first permission check; so we need this queue early
        screenshotsQueue = LabeledOperationQueue("screenshots", .userInteractive, 8)
    }

    static func start() {
        // calls to focus/close/minimize/etc windows
        // They are tried once and if they timeout we don't retry. The OS seems to still execute them even if the call timed out
        accessibilityCommandsQueue = LabeledOperationQueue("axCommands", .userInteractive, 4)
        // we time key repeat on a background queue. We handle their consequence on the main-thread
        repeatingKeyQueue = LabeledOperationQueue("repeatingKey", .userInteractive, 1)
        // we listen to as any keyboard events as possible on a background thread, as it's more available/reliable than the main thread
        keyboardAndMouseAndTrackpadEventsThread = BackgroundThreadWithRunLoop("inputDevices", .userInteractive)
        // we main Mission Control state on a background thread. We protect reads from main-thread with an NSLock
        missionControlThread = BackgroundThreadWithRunLoop("missionControl", .userInteractive)
        // we listen to CLI commands (CFMessagePort events)
        if cliEventsThread == nil { cliEventsThread = BackgroundThreadWithRunLoop("cliMessages", .userInteractive) }
        // ONE runloop for every app's AXObserver, however many apps are running. Per-app runloops would put
        // the thread budget in each user's app count; per-window sources are what leaked in #5612.
        axSemanticsThread = BackgroundThreadWithRunLoop("axSemantics", .userInteractive)
    }

    static func startCrashReportsQueue() {
        if crashReportsQueue == nil {
            // crash reports can be sent off the main thread
            crashReportsQueue = LabeledOperationQueue("crashReports", .utility, 1)
        }
    }

    static func addPotentialThreadCount(_ additionalCount: Int) {
        budgetLock.lock()
        defer { budgetLock.unlock() }
        totalPotentialThreadCount += additionalCount
        // a macos process has a soft limit of 64 threads. We need to be careful to don't spawn too many threads through DispatchQueues.
        // budget: BackgroundWork (~21) + AXCallScheduler (20: 8+6+6) + CGSCallScheduler (4) + ProcessCallScheduler (2) + crashReports (1) = 48
        assert(totalPotentialThreadCount <= 50)
    }

    #if DEBUG
    // dev-only helpers to inspect thread count / queue depth; call from lldb when diagnosing
    private static func logQueues() -> Void {
        let queues = [screenshotsQueue, accessibilityCommandsQueue, AXCallScheduler.shared.axQueryFirstTryQueue, AXCallScheduler.shared.axQueryScanQueue, AXCallScheduler.shared.axQueryRetryQueue, CGSCallScheduler.debugQueue, ProcessCallScheduler.debugQueue, crashReportsQueue].compactMap { $0 }
        var map = [String:Int]()
        for queue in queues {
            map[queue.underlyingQueue!.label] = queue.operations.reduce(0) { $1.isExecuting ? $0 + 1 : $0 }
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
            if let pth = pthread_from_mach_thread_np(thread) {
                var nameBuffer = [CChar](repeating: 0, count: 64)
                if pthread_getname_np(pth, &nameBuffer, nameBuffer.count) == 0 {
                    let name = String(cString: nameBuffer)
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

    class BackgroundThreadWithRunLoop: Thread {
        var runLoop: CFRunLoop?
        // Thread.start() is async; we use a semaphore to make the init() sync
        private let threadStartSemaphore = DispatchSemaphore(value: 0)

        init(_ name: String, _ qos: DispatchQoS) {
            addPotentialThreadCount(1)
            super.init()
            self.name = name
            qualityOfService = qos.toQualityOfService()
            start()
            threadStartSemaphore.wait()
        }

        /// Run `block` on this thread. State owned by a RunLoop thread (typically mutated from CGEvent tap
        /// callbacks, which all run here) has no lock around it, so other threads have to hop instead of
        /// touching it in place.
        func async(_ block: @escaping () -> Void) {
            guard let runLoop else { return }
            CFRunLoopPerformBlock(runLoop, CFRunLoopMode.commonModes.rawValue, block)
            CFRunLoopWakeUp(runLoop)
        }

        /// Same, after a delay. The timer is scheduled ON this thread's runloop, so the block still lands
        /// where the state it touches lives.
        ///
        /// A `CFRunLoopTimer` defaults to ZERO tolerance, i.e. it demands its own exact wakeup and the OS
        /// can't batch it with anything else. Nothing scheduled here is a deadline a user waits on — it is
        /// AX retry backoff and the 30s recovery tick, all of it aimed at apps that are already not
        /// answering — so give it the same 10% the OS applies to `dispatch_after` on its own.
        func asyncAfter(_ seconds: Double, _ block: @escaping () -> Void) {
            guard let runLoop else { return }
            let timer = CFRunLoopTimerCreateWithHandler(nil, CFAbsoluteTimeGetCurrent() + seconds, 0, 0, 0) { _ in
                block()
            }
            CFRunLoopTimerSetTolerance(timer, seconds / 10)
            CFRunLoopAddTimer(runLoop, timer, .commonModes)
            CFRunLoopWakeUp(runLoop)
        }

        override func main() {
            Logger.debug { "Thread ready" }
            // the RunLoop is lazy; calling this initializes it
            runLoop = CFRunLoopGetCurrent()
            addDummySourceToPreventRunLoopTermination()
            threadStartSemaphore.signal()
            CFRunLoopRun()
        }

        /// Adding a no-op source keeps the RunLoop running until actual sources are added.
        /// Otherwise, it would terminate on `CFRunLoopRun()`.
        private func addDummySourceToPreventRunLoopTermination() {
            var context = CFRunLoopSourceContext()
            context.perform = { _ in }
            let source = CFRunLoopSourceCreate(nil, 0, &context)
            CFRunLoopAddSource(runLoop, source, .commonModes)
        }
    }
}

class LabeledOperationQueue: OperationQueue, @unchecked Sendable {
    let strongUnderlyingQueue: DispatchQueue

    init(_ label: String, _ qos: DispatchQoS, _ maxConcurrentOperationCount: Int) {
        strongUnderlyingQueue = DispatchQueue(label: label, qos: qos, attributes: [.concurrent])
        super.init()
        self.maxConcurrentOperationCount = maxConcurrentOperationCount
        BackgroundWork.addPotentialThreadCount(maxConcurrentOperationCount)
        self.underlyingQueue = strongUnderlyingQueue
    }

    func addOperationAfter(deadline: DispatchTime, block: @escaping @convention(block) () -> Void) {
        strongUnderlyingQueue.asyncAfter(deadline: deadline) { [weak self] in
            self?.addOperation(block)
        }
    }
}
