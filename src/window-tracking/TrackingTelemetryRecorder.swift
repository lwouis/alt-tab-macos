import Cocoa

enum TrackingTelemetryRecorder {
    #if DEBUG
    static var state = TrackingTelemetryState()

    private static func now() -> TimeInterval { Date().timeIntervalSince1970 }
    #endif

    static func attentionCommitted(pid: pid_t, wid: CGWindowID, processGeneration: UInt64?,
                                   source: TrackingProvider, reason: String, status: String) {
        #if DEBUG
        state.recordAttention(pid: pid, wid: wid, processGeneration: processGeneration, source: source,
            reason: reason, status: status, at: now())
        #endif
    }

    static func attentionRefused(pid: pid_t, wid: CGWindowID, source: TrackingProvider, reason: String) {
        #if DEBUG
        state.recordAttentionRefused(pid: pid, wid: wid, source: source, reason: reason, at: now())
        #endif
    }

    static func trackingGenerationChanged() {
        #if DEBUG
        state.bumpTrackingGeneration()
        #endif
    }

    static func processExited(_ pid: pid_t) {
        #if DEBUG
        state.axByPid[pid] = nil
        state.bumpTrackingGeneration()
        #endif
    }

    static func axProviderHealth(pid: pid_t, state providerState: AxProviderLifecycle,
                                 observerGeneration: UInt64, attempts: Int,
                                 capabilities: [AxNotificationCapability], lastError: AxObserverError?) {
        #if DEBUG
        state.recordAxProvider(pid: pid, state: providerState, observerGeneration: observerGeneration,
            attempts: attempts, capabilities: capabilities, lastError: lastError, at: now())
        #endif
    }

    #if DEBUG
    static func axNotification(_ pid: pid_t, observerGeneration: UInt64) {
        state.recordAxNotification(pid: pid, observerGeneration: observerGeneration, at: now())
    }
    #endif

    static func axFocusedTabSignal(pid: pid_t, wid: CGWindowID) {
        #if DEBUG
        state.recordAttentionRefused(pid: pid, wid: wid, source: .accessibility, reason: "focusedTabProbe",
            at: now())
        #endif
    }

    static func sessionTapEvent(length: Int64?, subtype: Int, target: SessionTapTarget) {
        #if DEBUG
        state.recordSessionTapEvent(subtype: subtype, target: target, length: length, at: now())
        #endif
    }

    static func attentionTapInvalid(length: Int64?, subtype: Int) {
        #if DEBUG
        DispatchQueue.main.async {
            state.recordSessionTapEvent(subtype: subtype, target: nil, length: length, at: now())
        }
        #endif
    }

    static func attentionTapLifecycle(_ lifecycle: SessionTapLifecycle) {
        #if DEBUG
        deliverOnMain { state.recordSessionTapLifecycle(lifecycle, at: now()) }
        #endif
    }

    #if DEBUG
    static func drain() -> [TelemetryRecord] {
        state.drainRecords()
    }

    #endif
}
