import Cocoa

final class AXCallScheduler {
    static let shared = AXCallScheduler()

    enum Retry {
        case never
        case untilTimeout
        case whileNeeded(() -> Bool)

        var enabled: Bool {
            if case .never = self { return false }
            return true
        }
    }

    private struct Call {
        let run: () throws -> Void
        let retry: Retry
        let onGiveUp: (() -> Void)?
        let file: String
        let function: String
        let line: Int
        let context: String

        var source: String { "\((file as NSString).lastPathComponent):\(line) \(function) \(context)" }
    }

    private typealias Requests = AxRequests<Call>
    private typealias Request = Requests.Request
    private struct Attempt {
        let request: Request
        let retryStartedAt: UInt64?
        var priority: AxQuery.Priority { request.key.priority(retrying: retryStartedAt != nil) }
    }
    private struct State {
        var requests = Requests()
        var slots = AxProcessSlots<Attempt>()
    }
    private let state = Locked(State())
    private init() {}

    func schedule(key: AxQuery, file: String = #file, function: String = #function, line: Int = #line,
                  context: String = "", pid: pid_t, retry: Retry = .untilTimeout,
                  onGiveUp: (() -> Void)? = nil, block: @escaping () throws -> Void) {
        guard RemoteAXProcess(pid) != nil else {
            onGiveUp?()
            return
        }
        let call = Call(run: block, retry: retry, onGiveUp: onGiveUp, file: file, function: function, line: line, context: context)
        if let request = state.withLock({ $0.requests.submit(key: key, pid: pid, work: call) }) {
            submit(Attempt(request: request, retryStartedAt: nil))
        }
    }

    var pendingCallCount: Int { state.withLock { $0.requests.outstanding } }

    func windowClosed(_ wid: CGWindowID, pid: pid_t) {
        state.withLock { $0.requests.remove(window: wid, pid: pid) }
    }

    func processExited(_ pid: pid_t) {
        state.withLock {
            $0.requests.processExited(pid)
            $0.slots.processExited(pid)
        }
    }

    private func submit(_ attempt: Attempt) {
        let admitted = state.withLock { state in
            guard state.requests.admission(attempt.request) != .cancelled else { return false }
            return state.slots.admit(attempt, pid: attempt.request.pid, priority: attempt.priority)
        }
        if admitted { enqueue(attempt) }
    }

    private func enqueue(_ attempt: Attempt) {
        let request = attempt.request
        guard let start = attempt.retryStartedAt, case .whileNeeded(let needed) = request.work.retry else {
            return enqueueRead(attempt)
        }
        DispatchQueue.main.async { [self] in
            switch state.withLock({ $0.requests.admission(request) }) {
            case .cancelled: releaseSlot(request.pid)
            case .superseded: finish(request, startedAt: start, result: .superseded)
            case .run:
                if needed() { enqueueRead(attempt) }
                else { finish(request, startedAt: start, result: .expired) }
            }
        }
    }

    private func enqueueRead(_ attempt: Attempt) {
        let pool = attempt.retryStartedAt != nil ? .retry : state.withLock {
            $0.requests.pool(for: attempt.request)
        }
        let queue = switch pool {
        case .firstTry: BackgroundWork.axQueryFirstTryQueue
        case .scan: BackgroundWork.axQueryScanQueue
        case .retry: BackgroundWork.axQueryRetryQueue
        }
        queue.addOperation { [self] in execute(attempt) }
    }

    private func execute(_ attempt: Attempt) {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let request = attempt.request
        let start = attempt.retryStartedAt ?? DispatchTime.now().uptimeNanoseconds
        let result: Requests.Result
        switch state.withLock({ $0.requests.admission(request) }) {
        case .cancelled:
            releaseSlot(request.pid)
            return
        case .superseded: result = .superseded
        case .run: result = perform(attempt, startedAt: start)
        }
        finish(request, startedAt: start, result: result)
    }

    private func finish(_ request: Request, startedAt start: UInt64, result: Requests.Result) {
        let next = state.withLock { $0.requests.finish(request, result) }
        releaseSlot(request.pid)
        switch next {
        case .cancelled: break
        case .retry(let delay):
            Logger.debug { "Retrying AX call in \(delay / 1_000_000)ms. \(request.work.source)" }
            BackgroundWork.axQueryRetryQueue.addOperationAfter(deadline: .now() + .nanoseconds(Int(delay))) { [self] in
                submit(Attempt(request: request, retryStartedAt: start))
            }
        case .finished(let pending):
            if case .expired = result { request.work.onGiveUp?() }
            if case .busy = result {
                if request.work.retry.enabled {
                    Logger.warning { "AX call timed out after \(RetryPolicy.giveUpAfterNs / 1_000_000_000)s. \(request.work.source)" }
                }
                request.work.onGiveUp?()
            }
            if let pending { submit(Attempt(request: pending, retryStartedAt: nil)) }
        }
    }

    private func releaseSlot(_ pid: pid_t) {
        let ready = state.withLock { state -> Attempt? in
            while let next = state.slots.release(pid) {
                if state.requests.admission(next.request) != .cancelled { return next }
            }
            return nil
        }
        if let ready { enqueue(ready) }
    }

    private func perform(_ attempt: Attempt, startedAt start: UInt64) -> Requests.Result {
        let call = attempt.request.work
        do {
            try call.run()
            return .success
        } catch AxError.noAnswer {
            return .unanswered
        } catch {
            let elapsed = DispatchTime.now().uptimeNanoseconds - start
            return .busy(retry: call.retry.enabled && !RetryPolicy.shouldGiveUp(elapsedSinceStartNs: elapsed))
        }
    }
}
