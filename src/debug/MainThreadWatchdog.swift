#if DEBUG
import Foundation

enum MainThreadWatchdog {
    static let thresholdInMs = 100.0
    private static let maxSamples = 20
    private static let maxFrames = 64
    private static var timer: DispatchSourceTimer?

    private struct Turn {
        var busySince: Double?
        var lastBusy: (since: Double, until: Double)?
    }

    private typealias Stall = (since: Double, samples: [[UInt]])
    private static let turn = Locked(Turn())

    static func start() {
        guard timer == nil else { return }
        let thread = pthread_self()
        let top = UInt(bitPattern: pthread_get_stackaddr_np(thread))
        let bottom = top - UInt(pthread_get_stacksize_np(thread))
        let sampler = Sampler(mainThread: pthread_mach_thread_np(thread), stack: bottom...top)
        // The first register read resolves Swift metadata. Resolve it while main can still
        // release the runtime lock (C-12 captured both sides of that deadlock).
        _ = sampler.sample(warmingUp: true)
        observeRunLoop()
        let queue = DispatchQueue(label: "mainThreadWatchdog", qos: .userInteractive)
        let timer = DispatchSource.makeTimerSource(queue: queue)
        let stall = Locked<Stall?>(nil)
        timer.schedule(deadline: .now(), repeating: .milliseconds(50), leeway: .milliseconds(10))
        timer.setEventHandler {
            stall.withLock { tick(&$0, sampler) }
        }
        timer.resume()
        self.timer = timer
    }

    private static func observeRunLoop() {
        let activities = CFRunLoopActivity.afterWaiting.rawValue | CFRunLoopActivity.beforeWaiting.rawValue
        let observer = CFRunLoopObserverCreateWithHandler(nil, activities, true, 0) { _, activity in
            let now = ProcessInfo.processInfo.systemUptime
            turn.withLock {
                if activity == .afterWaiting {
                    $0.busySince = now
                } else if let since = $0.busySince {
                    if (now - since) * 1000 >= thresholdInMs { $0.lastBusy = (since, now) }
                    $0.busySince = nil
                }
            }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    private static func tick(_ stall: inout Stall?, _ sampler: Sampler) {
        let state = turn.snapshot
        if let current = stall, current.since != state.busySince {
            stall = nil
            report(current, state.lastBusy)
        }
        guard let since = state.busySince, (ProcessInfo.processInfo.systemUptime - since) * 1000 >= thresholdInMs else { return }
        if stall == nil { stall = (since, []) }
        guard let count = stall?.samples.count, count < maxSamples else { return }
        stall?.samples.append(sampler.sample())
    }

    private static func report(_ current: (since: Double, samples: [[UInt]]), _ ended: (since: Double, until: Double)?) {
        let duration = ended.flatMap { $0.since == current.since ? $0.until - $0.since : nil }
        let length = duration.map { "\(Int(($0 * 1000).rounded()))ms" } ?? "over \(Int(thresholdInMs))ms"
        let stacks = grouped(current.samples).map { "\($0.count)x: " + $0.frames.map(symbol).joined(separator: " < ") }
        Logger.warning { "main was busy for \(length); \(current.samples.count) stack samples, innermost frame first:\n" + stacks.joined(separator: "\n") }
    }

    private static func grouped(_ samples: [[UInt]]) -> [(count: Int, frames: [UInt])] {
        samples.reduce(into: []) { groups, frames in
            if groups.last?.frames == frames { groups[groups.count - 1].count += 1 } else { groups.append((1, frames)) }
        }
    }

    private static func symbol(_ address: UInt) -> String {
        var info = Dl_info()
        guard dladdr(UnsafeRawPointer(bitPattern: address), &info) != 0, let file = info.dli_fname else { return String(address, radix: 16) }
        let image = (String(cString: file) as NSString).lastPathComponent
        let offset = "+0x" + String(address - UInt(bitPattern: info.dli_fbase), radix: 16)
        return image + offset + (info.dli_sname.map { " " + String(cString: $0) } ?? "")
    }

    private struct Sampler {
        let mainThread: thread_act_t
        let stack: ClosedRange<UInt>

        func sample(warmingUp: Bool = false) -> [UInt] {
            // Main can hold malloc or dyld while suspended. Acquire storage before suspending
            // and copy the samples only after resuming.
            withUnsafeTemporaryAllocation(of: UInt.self, capacity: maxFrames) { buffer in
                guard let frames = buffer.baseAddress else { return [] }
                if !warmingUp, thread_suspend(mainThread) != KERN_SUCCESS { return [] }
                let count = walkStack(frames)
                if !warmingUp { thread_resume(mainThread) }
                return Array(UnsafeBufferPointer(start: frames, count: count))
            }
        }

        private func walkStack(_ frameBuffer: UnsafeMutablePointer<UInt>) -> Int {
            #if arch(arm64)
            var state = arm_thread_state64_t()
            var stateCount = mach_msg_type_number_t(MemoryLayout<arm_thread_state64_t>.size / MemoryLayout<natural_t>.size)
            let result = withUnsafeMutablePointer(to: &state) {
                $0.withMemoryRebound(to: natural_t.self, capacity: Int(stateCount)) { thread_get_state(mainThread, ARM_THREAD_STATE64, $0, &stateCount) }
            }
            guard result == KERN_SUCCESS else { return 0 }
            // Return addresses saved by arm64e system code carry a pointer-authentication signature in the high bits.
            let addressMask = UInt(0x0000_7FFF_FFFF_FFFF)
            frameBuffer[0] = UInt(state.__pc) & addressMask
            frameBuffer[1] = UInt(state.__lr) & addressMask
            var count = 2
            var fp = UInt(state.__fp)
            while count < maxFrames, fp % 8 == 0, stack.contains(fp), stack.contains(fp &+ 15) {
                let record = UnsafePointer<UInt>(bitPattern: fp)!
                frameBuffer[count] = record[1] & addressMask
                count += 1
                guard record[0] > fp else { break }
                fp = record[0]
            }
            return count
            #else
            return 0
            #endif
        }
    }
}
#endif
