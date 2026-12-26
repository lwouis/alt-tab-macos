import Foundation

enum SessionTapLifecycle: String {
    case uninstalled, disabled, enabled
}

enum TileDump {
    static func frame(size: CGSize?, origin: CGPoint?) -> String {
        guard let size, let origin,
              let width = Int(exactly: size.width.rounded(.towardZero)), width >= 0,
              let height = Int(exactly: size.height.rounded(.towardZero)), height >= 0,
              let x = Int(exactly: origin.x.rounded(.towardZero)),
              let y = Int(exactly: origin.y.rounded(.towardZero)) else { return "-" }
        return "\(width)x\(height)@\(x),\(y)"
    }
}

#if DEBUG
struct TrackingTelemetryState: Equatable {
    static let schemaVersion = 1

    var trackingGeneration: UInt64 = 0
    var lastAttention: AttentionTelemetry?
    var sessionTap = SessionTapTelemetry()
    var axByPid = [Int32: AxProviderTelemetry]()
    private var ring: TelemetryRing
    private var nextSequence: UInt64 = 1

    init(capacity: Int = 512) {
        ring = TelemetryRing(capacity: capacity)
    }

    mutating func bumpTrackingGeneration() {
        trackingGeneration += 1
    }

    mutating func recordAttention(pid: Int32, wid: UInt32?, processGeneration: UInt64?, source: TrackingProvider,
                                  reason: String, status: String, at: TimeInterval) {
        lastAttention = AttentionTelemetry(pid: pid, wid: wid, processGeneration: processGeneration,
            source: source.telemetryName, reason: reason, sourceTimestamp: at, status: status)
        append(kind: .attention, at: at) {
            $0.source = source.telemetryName
            $0.reason = reason
            $0.pid = pid
            $0.wid = wid
            $0.generation = processGeneration
            $0.status = status
        }
    }

    mutating func recordAttentionRefused(pid: Int32, wid: UInt32, source: TrackingProvider, reason: String,
                                         at: TimeInterval) {
        append(kind: .attention, at: at) {
            $0.source = source.telemetryName
            $0.reason = reason
            $0.pid = pid
            $0.wid = wid
            $0.status = "refused"
        }
    }

    mutating func recordAxProvider(pid: Int32, state: AxProviderLifecycle, observerGeneration: UInt64,
                                   attempts: Int, capabilities: [AxNotificationCapability],
                                   lastError: AxObserverError?, at: TimeInterval) {
        let previous = axByPid[pid]
        if let previous, observerGeneration < previous.observerGeneration { return }
        let rebuilt = previous.map { $0.observerGeneration != observerGeneration } ?? false
        axByPid[pid] = AxProviderTelemetry(providerState: state.telemetryName,
            observerGeneration: observerGeneration, attempts: rebuilt ? 0 : attempts,
            capabilities: capabilities.map { $0.telemetryName }.sorted(),
            lastError: rebuilt ? nil : lastError?.telemetryName,
            lastNotificationAt: rebuilt ? nil : previous?.lastNotificationAt)
        append(kind: .provider, at: at) {
            $0.source = TrackingProvider.accessibility.telemetryName
            $0.pid = pid
            $0.generation = observerGeneration
            $0.status = state.telemetryName
            $0.count = attempts
            $0.reason = lastError?.telemetryName
        }
    }

    mutating func recordAxNotification(pid: Int32, observerGeneration: UInt64, at: TimeInterval) {
        guard var entry = axByPid[pid], entry.observerGeneration == observerGeneration else { return }
        entry.lastNotificationAt = at
        axByPid[pid] = entry
    }

    mutating func recordSessionTapLifecycle(_ lifecycle: SessionTapLifecycle, at: TimeInterval) {
        sessionTap.update(lifecycle)
        append(kind: .sessionTap, at: at) {
            $0.source = TrackingProvider.annotatedSession.telemetryName
            $0.status = lifecycle.rawValue
        }
    }

    mutating func recordSessionTapEvent(subtype: Int?, target: SessionTapTarget?,
                                        length: Int64? = nil, at: TimeInterval) {
        if target != nil { sessionTap.decodedCount += 1 } else { sessionTap.invalidCount += 1 }
        sessionTap.lastEventAt = at
        sessionTap.lastSubtype = subtype
        append(kind: .sessionTap, at: at) {
            $0.source = TrackingProvider.annotatedSession.telemetryName
            $0.pid = target?.pid
            $0.wid = target?.wid
            $0.recordLength = length
            $0.subtype = subtype
            $0.status = target != nil ? "decoded" : "invalid"
        }
    }

    mutating func drainRecords() -> [TelemetryRecord] {
        ring.drain()
    }

    func summary() -> TrackingTelemetrySummary {
        TrackingTelemetrySummary(v: Self.schemaVersion, trackingGeneration: trackingGeneration,
            lastAttention: lastAttention, sessionTap: sessionTap,
            axByPid: Dictionary(uniqueKeysWithValues: axByPid.map { (String($0.key), $0.value) }),
            recordsBuffered: ring.count, recordsDropped: ring.droppedCount)
    }

    private mutating func append(kind: TelemetryEventKind, at: TimeInterval,
                                 _ fill: (inout TelemetryRecord) -> Void) {
        var record = TelemetryRecord(v: Self.schemaVersion, seq: nextSequence, at: at, kind: kind.rawValue)
        nextSequence += 1
        fill(&record)
        ring.append(record)
    }
}

struct TelemetryRecord: Codable, Equatable {
    let v: Int
    let seq: UInt64
    let at: TimeInterval
    let kind: String
    var source: String?
    var reason: String?
    var pid: Int32?
    var wid: UInt32?
    var generation: UInt64?
    var status: String?
    var recordLength: Int64?
    var subtype: Int?
    var count: Int?
}

enum TelemetryEventKind: String {
    case attention
    case provider
    case sessionTap
}

private struct TelemetryRing: Equatable {
    private let capacity: Int
    private var records = [TelemetryRecord]()
    private var oldest = 0
    private(set) var droppedCount = 0

    init(capacity: Int) {
        precondition(capacity > 0)
        self.capacity = capacity
    }

    var count: Int { records.count }

    mutating func append(_ record: TelemetryRecord) {
        guard count == capacity else { return records.append(record) }
        records[oldest] = record
        oldest = (oldest + 1) % capacity
        droppedCount += 1
    }

    mutating func drain() -> [TelemetryRecord] {
        guard oldest != 0 else {
            defer { records = [] }
            return records
        }
        var result = [TelemetryRecord]()
        result.reserveCapacity(count)
        result.append(contentsOf: records[oldest...])
        result.append(contentsOf: records[..<oldest])
        records.removeAll(keepingCapacity: true)
        oldest = 0
        return result
    }
}

struct AttentionTelemetry: Codable, Equatable {
    var pid: Int32
    var wid: UInt32?
    var processGeneration: UInt64?
    var source: String
    var reason: String
    var sourceTimestamp: TimeInterval
    var status: String
}

struct SessionTapTelemetry: Codable, Equatable {
    private(set) var installed = false
    private(set) var enabled = false
    var decodedCount = 0
    var invalidCount = 0
    var lastEventAt: TimeInterval?
    var lastSubtype: Int?

    fileprivate mutating func update(_ lifecycle: SessionTapLifecycle) {
        installed = lifecycle != .uninstalled
        enabled = lifecycle == .enabled
    }
}

struct AxProviderTelemetry: Codable, Equatable {
    var providerState: String
    var observerGeneration: UInt64
    var attempts: Int
    var capabilities: [String]
    var lastError: String?
    var lastNotificationAt: TimeInterval?
}

struct TrackingTelemetrySummary: Codable, Equatable {
    var v: Int
    var trackingGeneration: UInt64
    var lastAttention: AttentionTelemetry?
    var sessionTap: SessionTapTelemetry
    var axByPid: [String: AxProviderTelemetry]
    var recordsBuffered: Int
    var recordsDropped: Int
}

#endif

extension TrackingProvider {
    var telemetryName: String {
        switch self {
        case .windowServer: return "ws"
        case .workspace: return "workspace"
        case .accessibility: return "ax"
        case .annotatedSession: return "type13"
        }
    }
}

extension AxProviderLifecycle {
    var telemetryName: String {
        switch self {
        case .unregistered: return "unregistered"
        case .registering: return "registering"
        case .healthy: return "healthy"
        case .degraded: return "degraded"
        case .unresponsive: return "unresponsive"
        case .recovering: return "recovering"
        case .globalPermissionFailure: return "globalPermissionFailure"
        }
    }
}

extension AxNotificationCapability {
    var telemetryName: String {
        switch self {
        case .focusedWindowChanged: return "focusedWindow"
        case .mainWindowChanged: return "mainWindow"
        case .titleChanged: return "titleChanged"
        case .focusedTabChanged: return "focusedTab"
        case .windowCreated: return "windowCreated"
        case .elementDestroyed: return "elementDestroyed"
        }
    }
}

extension AxObserverError {
    var telemetryName: String {
        switch self {
        case .notificationUnsupported: return "notificationUnsupported"
        case .notImplemented: return "notImplemented"
        case .cannotComplete: return "cannotComplete"
        case .invalidUIElement: return "invalidUIElement"
        case .apiDisabled: return "apiDisabled"
        case .invalidObserver: return "invalidObserver"
        case .invalidArgument: return "invalidArgument"
        case .genericFailure: return "genericFailure"
        }
    }
}
