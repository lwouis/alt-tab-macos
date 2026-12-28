import Foundation
import CoreGraphics
import CoreVideo
import IOSurface

final class CaptureViewport {
    fileprivate final class Visit {}

    struct Ticket {
        let wid: CGWindowID
        fileprivate weak var visit: Visit?
        var active: Bool { visit != nil }
    }

    private var visits = [CGWindowID: Visit]()

    func move(to ids: Set<CGWindowID>) -> [Ticket] {
        for id in visits.keys where !ids.contains(id) { forget(id) }
        var entered = [Ticket]()
        for id in ids where visits[id] == nil {
            let visit = Visit()
            visits[id] = visit
            entered.append(Ticket(wid: id, visit: visit))
        }
        return entered
    }

    func forget(_ id: CGWindowID) { visits[id] = nil }
    func clear() { visits.removeAll() }
}

enum CaptureUse {
    case thumbnail(limit: CGSize, ticket: CaptureViewport.Ticket? = nil)
    case preview(session: UUID, selected: Bool = false)

    var fullRes: Bool {
        if case .preview = self { return true }
        return false
    }

    var prioritized: Bool {
        switch self {
        case .thumbnail(_, let ticket): ticket != nil
        case .preview(_, let selected): selected
        }
    }

    func isCurrent(for id: CGWindowID, session: @autoclosure () -> UUID?, background: @autoclosure () -> Bool) -> Bool {
        switch self {
        case .thumbnail(_, .none): background() || session() != nil
        case .thumbnail(_, .some(let ticket)): ticket.wid == id && ticket.active
        case .preview(let owner, _): owner == session()
        }
    }

    func preservingBackgroundRefresh(from previous: Self) -> Self {
        guard case .thumbnail(_, .none) = previous, case .thumbnail(let size, _) = self else { return self }
        return .thumbnail(limit: size)
    }
}

struct CapturePixels {
    let width: Int
    let height: Int
    var size: CGSize { CGSize(width: width, height: height) }

    init?(_ size: CGSize, scale: CGFloat, for use: CaptureUse) {
        guard scale.isFinite, scale > 0 else { return nil }
        let w = size.width * scale
        let h = size.height * scale
        guard w.isFinite, h.isFinite, w > 0, h > 0 else { return nil }
        let pixels: CGSize
        switch use {
        case .preview:
            pixels = CGSize(width: w.rounded(.down), height: h.rounded(.down))
        case .thumbnail(let limit, _):
            guard limit.width.isFinite, limit.height.isFinite, limit.width >= 1, limit.height >= 1 else { return nil }
            let factor = min(1, limit.width.rounded(.down) / w, limit.height.rounded(.down) / h)
            pixels = CGSize(width: (w * factor).rounded(), height: (h * factor).rounded())
        }
        guard let x = Int32(exactly: pixels.width), let y = Int32(exactly: pixels.height) else { return nil }
        width = max(1, Int(x))
        height = max(1, Int(y))
        guard width <= Int.max / 4 / height else { return nil }
    }

    // ScreenCaptureKit can return a frame a pixel or two smaller. A restoring window can be drawn at a fraction of its size.
    func isPartial(_ actual: CGSize) -> Bool {
        actual.width < size.width * 0.9 || actual.height < size.height * 0.9
    }
}

struct CaptureRecovery {
    fileprivate final class Lifetime {}

    struct Ticket {
        fileprivate weak var lifetime: Lifetime?
        var active: Bool { lifetime != nil }
    }

    final class Delay {
        fileprivate enum Reason { case restore, partial(attempt: Int) }
        fileprivate let reason: Reason
        fileprivate init(_ reason: Reason) { self.reason = reason }

        // macOS 26 clears the minimized tag about 644 ms after ordering a window back in.
        var seconds: TimeInterval {
            switch reason {
            case .restore: 0.7
            case .partial: 0.25
            }
        }
    }

    enum Decision { case accept, wait, retry(Delay) }
    private enum Phase { case ready(attempts: Int), waiting(Delay) }
    private var phase = Phase.ready(attempts: 0)
    private var lifetime: Lifetime?

    mutating func ticket() -> Ticket? {
        guard !restoring else { return nil }
        if lifetime == nil { lifetime = Lifetime() }
        return Ticket(lifetime: lifetime)
    }

    var restoring: Bool {
        if case .waiting(let delay) = phase, case .restore = delay.reason { return true }
        return false
    }

    mutating func beginRestore() -> Delay {
        lifetime = nil
        let delay = Delay(.restore)
        phase = .waiting(delay)
        return delay
    }

    mutating func receive(partial: Bool) -> Decision {
        guard !restoring else { return .wait }
        if partial {
            guard case .ready(let attempts) = phase else { return .wait }
            if attempts < 3 {
                let delay = Delay(.partial(attempt: attempts + 1))
                phase = .waiting(delay)
                return .retry(delay)
            }
        }
        phase = .ready(attempts: 0)
        return .accept
    }

    mutating func resume(_ delay: Delay) -> Bool {
        guard case .waiting(let current) = phase, delay === current else { return false }
        switch delay.reason {
        case .restore: phase = .ready(attempts: 0)
        case .partial(let attempt): phase = .ready(attempts: attempt)
        }
        return true
    }
}

struct CaptureDiscoveryKey: Hashable {
    let wid: UInt32
    let fullRes: Bool
}

struct CaptureCatalogRevision: Equatable {
    fileprivate var serial: UInt64 = 0
}

struct CaptureDiscoveryGeneration: Equatable {
    let serial: UInt64
    let onScreenOnly: Bool
}

struct CaptureDiscovery<Value, Surface> {
    private struct Scan {
        let covered: Set<CaptureDiscoveryKey>
        var retired = Set<UInt32>()
    }

    private struct Entry {
        let value: Value
        let prioritized: Bool
    }

    private let capacity: Int
    private var pending = [CaptureDiscoveryKey: Entry]()
    private var scan: Scan?
    private(set) var windows = [UInt32: Surface]()
    private(set) var revision = CaptureCatalogRevision()
    private(set) var generation = CaptureDiscoveryGeneration(serial: 0, onScreenOnly: false)

    init(capacity: Int) {
        self.capacity = capacity
    }

    mutating func insert(_ key: CaptureDiscoveryKey, _ value: Value, prioritized: Bool,
                         isCurrent: (Value) -> Bool = { _ in true }, merge: (Value, Value) -> Value) -> Int {
        if let previous = pending[key] {
            pending[key] = Entry(value: merge(previous.value, value), prioritized: previous.prioritized || prioritized)
            return 0
        }
        if prioritized && pending.count >= capacity {
            pending = pending.filter { isCurrent($0.value.value) }
        }
        var dropped = 0
        if pending.count >= capacity {
            guard prioritized, let victim = pending.first(where: { !$0.value.prioritized })?.key else { return 1 }
            pending[victim] = nil
            dropped = 1
        }
        pending[key] = Entry(value: value, prioritized: prioritized)
        return dropped
    }

    mutating func invalidate() {
        revision.serial += 1
        windows.removeAll()
        pending.removeAll()
        scan = nil
    }

    mutating func seed(_ snapshot: [UInt32: Surface], since start: CaptureCatalogRevision) {
        guard revision == start else { return }
        windows = snapshot
        revision.serial += 1
    }

    mutating func forget(_ ids: [UInt32]) {
        guard !ids.isEmpty else { return }
        revision.serial += 1
        for id in ids {
            windows[id] = nil
            pending[CaptureDiscoveryKey(wid: id, fullRes: false)] = nil
            pending[CaptureDiscoveryKey(wid: id, fullRes: true)] = nil
            scan?.retired.insert(id)
        }
    }

    mutating func begin(isCurrent: (Value) -> Bool = { _ in true },
                        isOnScreen: (Value) -> Bool = { _ in false }) -> CaptureDiscoveryGeneration? {
        guard scan == nil else { return nil }
        pending = pending.filter { isCurrent($0.value.value) }
        guard !pending.isEmpty else { return nil }
        // A cold list of all windows can stall unrelated screenshots for seconds.
        let onScreenOnly = windows.isEmpty && pending.values.allSatisfy { isOnScreen($0.value) }
        generation = CaptureDiscoveryGeneration(serial: generation.serial + 1, onScreenOnly: onScreenOnly)
        scan = Scan(covered: Set(pending.keys))
        return generation
    }

    mutating func finish(generation: CaptureDiscoveryGeneration, windows snapshot: [UInt32: Surface]?) -> [CaptureDiscoveryKey: Value]? {
        guard generation == self.generation, let scan else { return nil }
        self.scan = nil
        let partial = snapshot != nil && generation.onScreenOnly
        if let snapshot {
            revision.serial += 1
            if partial {
                // A concurrent permission check may already have supplied off-screen windows.
                windows.merge(snapshot) { _, latest in latest }
            } else {
                windows = snapshot
            }
            for id in scan.retired { windows[id] = nil }
        }
        var drained = [CaptureDiscoveryKey: Value]()
        for (key, entry) in pending {
            guard !scan.retired.contains(key.wid) else { continue }
            // A successful partial list cannot establish absence. Leave misses for one full scan.
            if (!partial && scan.covered.contains(key)) || (snapshot != nil && windows[key.wid] != nil) {
                drained[key] = entry.value
            }
        }
        for key in drained.keys { pending[key] = nil }
        return drained
    }
}

// On macOS 27.3 two outstanding screenshots still exhausted tccd's file descriptors
// in a 120-window burst, causing false recording denials. Limit starts as well as concurrency.
struct CapturePace {
    private struct Budget {
        let burst: Int
        let interval: Int
        var next = DispatchTime(uptimeNanoseconds: 0)

        mutating func reserve(at now: DispatchTime) -> DispatchTime {
            next = max(now, next) + .milliseconds(interval)
            return max(now, next - .milliseconds(interval * burst))
        }
    }

    private var background = Budget(burst: 6, interval: 50)
    private var all = Budget(burst: 20, interval: 50)

    mutating func reserve(at now: DispatchTime, prioritized: Bool = false) -> DispatchTime {
        let earliest = prioritized ? now : background.reserve(at: now)
        return all.reserve(at: earliest)
    }
}

struct CaptureSlots<Job> {
    enum Admission { case start, queued, overflow, stopped }
    enum Completion { case idle, start(Job), drained }

    private let limit: Int
    private let capacity: Int
    private var active = 0
    private var visible = FIFO<Job>()
    private var waiting = FIFO<Job>()
    private(set) var terminating = false

    init(limit: Int, capacity: Int) {
        precondition(limit > 0 && capacity >= 0)
        self.limit = limit
        self.capacity = capacity
    }

    mutating func admit(_ job: Job, prioritized: Bool = false, isCurrent: (Job) -> Bool = { _ in true }) -> Admission {
        guard !terminating else { return .stopped }
        guard active < limit else {
            // Leaving the viewport expires a visit before its queued capture gets a turn.
            if prioritized && waiting.count + visible.count == capacity {
                visible.removeAll { !isCurrent($0) }
            }
            if waiting.count + visible.count == capacity {
                guard prioritized, !waiting.isEmpty else { return .overflow }
                _ = waiting.pop()
            }
            if prioritized { visible.append(job) } else { waiting.append(job) }
            return .queued
        }
        active += 1
        return .start
    }

    mutating func startSynchronousCapture() -> Bool {
        guard !terminating else { return false }
        active += 1
        return true
    }

    mutating func discardWaiting() {
        visible = FIFO()
        waiting = FIFO()
    }

    mutating func beginDrain() -> Bool {
        guard !terminating else { return false }
        terminating = true
        discardWaiting()
        return active > 0
    }

    mutating func finish() -> Completion {
        precondition(active > 0)
        active -= 1
        if terminating { return active == 0 ? .drained : .idle }
        guard active < limit, let job = visible.pop() ?? waiting.pop() else { return .idle }
        active += 1
        return .start(job)
    }
}

struct CaptureDeadline {
    // Listing windows took up to 62.377 s in #6143. Expiring the request cannot cancel macOS’s work.
    static let discoveryNanoseconds: UInt64 = 70_000_000_000
    static let frameNanoseconds: UInt64 = 5_000_000_000

    // ScreenCaptureKit may keep the completion after the slot is reused. Quitting before
    // it replies or releases the callback can trigger another permission prompt (#5106).
    private final class LateReply {
        private let drain: DispatchGroup

        init(_ drain: DispatchGroup) {
            self.drain = drain
            drain.enter()
        }

        deinit { drain.leave() }
    }

    private enum State {
        case waiting(DispatchSourceTimer)
        case expired(LateReply?)
        case finished
    }

    private let state: Locked<State>

    init(nanoseconds: UInt64 = Self.frameNanoseconds, drain: DispatchGroup? = nil, expired: @escaping () -> Void) {
        let timer = DispatchSource.makeTimerSource(queue: .global(qos: .userInitiated))
        let state = Locked(State.waiting(timer))
        self.state = state
        // Keep the timeout alive even if the system discards the callback without replying.
        timer.setEventHandler {
            let won = state.withLock { phase in
                guard case .waiting(let pending) = phase else { return false }
                pending.cancel()
                phase = .expired(drain.map(LateReply.init))
                return true
            }
            if won { expired() }
        }
        timer.schedule(deadline: .now() + .nanoseconds(Int(clamping: nanoseconds)))
        timer.activate()
    }

    func finish() -> Bool {
        state.withLock { phase in
            defer { phase = .finished }
            guard case .waiting(let timer) = phase else { return false }
            timer.cancel()
            return true
        }
    }
}

struct CapturedFrame {
    let contents: CALayerContents
    let area: CGRect?
}

// ScreenCaptureKit hands off a finished frame. Only the layer reads the surface,
// and retaining its pixel buffer keeps the producer from recycling it.
struct CapturedSurface {
    private let buffer: CVPixelBuffer

    init(_ buffer: CVPixelBuffer) { self.buffer = buffer }

    var size: CGSize { CGSize(width: CVPixelBufferGetWidth(buffer), height: CVPixelBufferGetHeight(buffer)) }

    var contents: IOSurface? {
        CVPixelBufferGetIOSurface(buffer)?.takeUnretainedValue()
    }
}

enum CALayerContents {
    case cgImage(CGImage)
    case surface(CapturedSurface)

    var size: CGSize {
        switch self {
        case .cgImage(let image): CGSize(width: image.width, height: image.height)
        case .surface(let surface): surface.size
        }
    }
}
