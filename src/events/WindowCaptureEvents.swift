import Cocoa
import ScreenCaptureKit

@available(macOS 14.0, *)
class WindowCaptureScreenshots {
    // SCShareableContent.getExcludingDesktopWindows is expensive for the OS; we cache as much as possible,
    // keep only one discovery call in flight, and ask for on-screen windows only while the switcher is closed.
    // Wrapped in ConcurrentArray because reads and writes happen from different operations on
    // BackgroundWork.screenshotsQueue, which is concurrent (maxConcurrentOperationCount = 8).
    static let cachedSCWindows = ConcurrentArray<SCWindow>()
    private static let shareableContentLock = NSLock()
    private static let maxPendingShareableCaptures = 256
    private static var shareableCaptures = CaptureDiscovery<PendingCapture>(capacity: maxPendingShareableCaptures)
    private static let discoveryTimeoutSeconds = 30.0
    private static var inFlightDiscovery: InFlightDiscovery?
    private static var lastPublishedDiscoveryGeneration: UInt64 = 0
    #if DEBUG
    private static var dropNextDiscovery = false

    static func dropNextDiscoveryForQa() {
        shareableContentLock.lock()
        dropNextDiscovery = true
        cachedSCWindows.withLock { $0.removeAll() }
        shareableContentLock.unlock()
    }
    #endif

    private struct InFlightDiscovery {
        let generation: UInt64
        let onScreenOnly: Bool
        let isRetry: Bool
    }

    struct CaptureRequest {
        let window: Window
        let size: CGSize
        let scaleFactor: CGFloat
        let isFullscreen: Bool
        let previewSession: UUID?
        var fullRes: Bool { previewSession != nil }
        /// top-left global, like `Window.position`; nil when AX hasn't reported the position
        let frame: CGRect?
        let pid: pid_t
        /// The app's other surfaces, any of which may be a child window drawn into this capture
        /// (`CaptureArea`). Their parent and visibility are re-read at capture time: attaching a child window
        /// posts no event, so the inventory's copy of those fields can be stale.
        let childCandidates: [CGWindowID]
    }

    private struct PendingCapture {
        let request: CaptureRequest
        let source: RefreshCausedBy
        let prioritized: Bool
    }

    /// `fullRes: false` = thumbnail-scale captures, delivered to `Window.thumbnail`.
    /// `fullRes: true` = full-resolution Preview frames, delivered to the session's capped cache (#5861).
    static func oneTimeScreenshots(_ windowsToScreenshot: [Window], _ source: RefreshCausedBy, prioritizedIds: Set<CGWindowID>? = nil, fullRes: Bool = false) {
        // Snapshot Window state on the main thread before hopping to screenshotsQueue. Windows.byWindowId,
        // Window.size, Window.screenId, Screens.all, and NSScreen.preferred are plain (lock-free) dictionaries
        // and mutable properties touched only on main; reading them from screenshotsQueue (8-way concurrent)
        // races with main-thread mutation and can corrupt the heap.
        // Trade-off: size is fixed at call time, so a window resized between snapshot and capture will be captured
        // at the old size. Acceptable because the next refresh will re-snapshot.
        let previewSession = fullRes ? SwitcherSession.current?.previewCaptureId : nil
        guard !fullRes || previewSession != nil else { return }
        var requests = [CGWindowID: CaptureRequest]()
        let candidatesByPid = childCandidatesByPid()
        for window in windowsToScreenshot {
            guard let wid = window.cgWindowId, let size = window.size else { continue }
            let scaleFactor = WindowThumbnails.captureScaleFactor(window)
            requests[wid] = CaptureRequest(window: window, size: size, scaleFactor: scaleFactor,
                isFullscreen: window.isFullscreen, previewSession: previewSession,
                frame: window.position.map { CGRect(origin: $0, size: size) }, pid: window.application.pid,
                childCandidates: candidatesByPid[window.application.pid] ?? [])
        }
        guard !requests.isEmpty else { return }
        let prioritized = prioritizedIds ?? []
        BackgroundWork.screenshotsQueue.addOperation {
            guard source != .refreshOnlyThumbnailsAfterShowUi || SwitcherSession.isActive else { return }
            let (cachedWindows, notCachedWindows) = sortCachedAndNotCached(Array(requests.keys))
            Logger.debug { "cached:\(cachedWindows.map { $0.windowID }) notCached:\(notCachedWindows)" }
            // iterate prioritized windows first so they enqueue (and grab queue slots) ahead of the rest
            let sortedCached = cachedWindows.sorted { prioritized.contains($0.windowID) && !prioritized.contains($1.windowID) }
            let sortedNotCached = notCachedWindows.sorted { prioritized.contains($0) && !prioritized.contains($1) }
            handleCachedWindows(sortedCached, requests, source, prioritized)
            handleNotCachedWindows(sortedNotCached, requests, source, prioritized)
        }
    }

    /// Switch destinations are parentless roots, so they can't be anyone's child window.
    private static func childCandidatesByPid() -> [pid_t: [CGWindowID]] {
        var byPid = [pid_t: [CGWindowID]]()
        for surface in WindowSurfaceInventory.byWindowId.values where Windows.byWindowId[surface.wid] == nil {
            byPid[surface.pid, default: []].append(surface.wid)
        }
        return byPid
    }

    /// Runs off main: `WindowServerQuery` is a WindowServer round trip.
    private static func captureArea(_ request: CaptureRequest, _ wid: CGWindowID) -> CGRect? {
        guard let frame = request.frame else { return nil }
        guard !request.childCandidates.isEmpty else { return frame }
        return CaptureArea.bounds(frame, wid, request.pid, WindowServerQuery.query(request.childCandidates))
    }

    private static func handleCachedWindows(_ cachedWindows: [SCWindow], _ requests: [CGWindowID: CaptureRequest], _ source: RefreshCausedBy, _ prioritized: Set<CGWindowID>) {
        guard !cachedWindows.isEmpty else { return }
        for cachedWindow in cachedWindows {
            guard let request = requests[cachedWindow.windowID] else { continue }
            oneTimeCapture(cachedWindow, request, source, prioritized.contains(cachedWindow.windowID))
        }
    }

    private static func handleNotCachedWindows(_ notCachedWindows: [CGWindowID], _ requests: [CGWindowID: CaptureRequest], _ source: RefreshCausedBy, _ prioritized: Set<CGWindowID>) {
        guard !notCachedWindows.isEmpty else { return }
        var dropped = 0
        shareableContentLock.lock()
        for wid in notCachedWindows {
            guard let request = requests[wid] else { continue }
            let key = CaptureDiscoveryKey(wid: wid, fullRes: request.fullRes)
            let next = PendingCapture(request: request, source: source, prioritized: prioritized.contains(wid))
            dropped += shareableCaptures.insert(key, next, prioritized: next.prioritized, merge: merge)
        }
        let discovery = beginDiscoveryLocked(isRetry: false)
        shareableContentLock.unlock()
        if dropped > 0 { Logger.warning { "dropped \(dropped) queued shareable-content captures at the \(maxPendingShareableCaptures)-request cap" } }
        guard let discovery else { return }
        refreshShareableContent(discovery.generation, onScreenOnly: discovery.onScreenOnly)
    }

    /// At most one discovery call is outstanding until it answers or its generous watchdog fires. Requests
    /// arriving meanwhile wait in `shareableCaptures` instead of piling more full-window enumerations onto
    /// `replayd`, which a slow CPU already starves the system screenshot path with.
    private static func beginDiscoveryLocked(isRetry: Bool) -> InFlightDiscovery? {
        guard inFlightDiscovery == nil else { return nil }
        let onScreenOnly = !SwitcherSession.isActive
        guard let generation = shareableCaptures.begin() else { return nil }
        let discovery = InFlightDiscovery(generation: generation, onScreenOnly: onScreenOnly, isRetry: isRetry)
        inFlightDiscovery = discovery
        return discovery
    }

    private static func refreshShareableContent(_ generation: UInt64, onScreenOnly: Bool) {
        let watchdog = DispatchWorkItem {
            expireShareableContent(generation)
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + discoveryTimeoutSeconds, execute: watchdog)
        #if DEBUG
        shareableContentLock.lock()
        let drop = dropNextDiscovery
        dropNextDiscovery = false
        shareableContentLock.unlock()
        #endif
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: onScreenOnly) { shareableContent, error in
            #if DEBUG
            if drop {
                Logger.info { "QA: dropping shareable-content discovery callback generation=\(generation)" }
                return
            }
            #endif
            BackgroundWork.screenshotsQueue.addOperation {
                finishShareableContent(generation, shareableContent, error, onScreenOnly: onScreenOnly)
                watchdog.cancel()
            }
        }
    }

    /// Timeout and callback race under the same lock. The first timeout expires the generation but keeps its
    /// pending requests for a late snapshot and starts one retry; a second timeout drops what the retry
    /// covered, so a lost OS callback cannot retry forever.
    private static func expireShareableContent(_ generation: UInt64) {
        var retry: InFlightDiscovery?
        shareableContentLock.lock()
        guard let inFlight = inFlightDiscovery, inFlight.generation == generation,
              shareableCaptures.expire(generation: generation) else {
            shareableContentLock.unlock()
            return
        }
        inFlightDiscovery = nil
        if inFlight.isRetry {
            _ = shareableCaptures.finish(generation: generation) { _ in false }
        } else {
            retry = beginDiscoveryLocked(isRetry: true)
        }
        shareableContentLock.unlock()
        Logger.warning { "shareable-content discovery timed out after \(Int(discoveryTimeoutSeconds))s" }
        if let retry { refreshShareableContent(retry.generation, onScreenOnly: retry.onScreenOnly) }
    }

    private static func finishShareableContent(_ generation: UInt64, _ content: SCShareableContent?,
                                              _ error: Error?, onScreenOnly: Bool) {
        var windowsById = [CGWindowID: SCWindow]()
        let succeeded = content != nil && error == nil
        if let content, succeeded {
            for window in content.windows { windowsById[window.windowID] = window }
        }
        var pending = [CaptureDiscoveryKey: PendingCapture]()
        shareableContentLock.lock()
        let isActive = inFlightDiscovery?.generation == generation
        if isActive {
            inFlightDiscovery = nil
            if let finished = shareableCaptures.finish(generation: generation, contains: { windowsById[$0.wid] != nil }) {
                pending = finished
            }
        }
        if succeeded, !isActive {
            // A late callback after the watchdog still has a valid snapshot. Publish its cache and satisfy
            // whatever requests it contains; it must not finish or replace the newer generation.
            pending = shareableCaptures.drain { windowsById[$0.wid] != nil }
        }
        if let content, succeeded, generation > lastPublishedDiscoveryGeneration {
            lastPublishedDiscoveryGeneration = generation
            publishCache(content, onScreenOnly: onScreenOnly)
        }
        let next = isActive ? beginDiscoveryLocked(isRetry: false) : nil
        shareableContentLock.unlock()
        if let next { refreshShareableContent(next.generation, onScreenOnly: next.onScreenOnly) }
        guard succeeded else {
            if let error { Logger.error { error } }
            return
        }
        for (key, capture) in pending.sorted(by: { $0.value.prioritized && !$1.value.prioritized }) {
            guard capture.source != .refreshOnlyThumbnailsAfterShowUi || SwitcherSession.isActive else { continue }
            if let window = windowsById[key.wid] {
                oneTimeCapture(window, capture.request, capture.source, capture.prioritized)
            } else {
                Logger.debug { "wid:\(key.wid) was not found in SCShareableContent windows" }
            }
        }
    }

    /// While the switcher is closed, only currently shown windows can be captured into the background cache.
    /// Enumerating every offscreen window there makes an idle machine pay for a full desktop scan whenever a
    /// window focuses; keeping the previously learned entries lets a later full scan fill offscreen windows.
    private static func publishCache(_ content: SCShareableContent, onScreenOnly: Bool) {
        guard onScreenOnly else {
            cachedSCWindows.withLock { $0 = content.windows }
            return
        }
        mergeCachedSCWindows(content.windows)
    }

    /// Merge instead of replacing: an on-screen snapshot must not discard offscreen windows learned from a
    /// previous full discovery.
    static func mergeCachedSCWindows(_ windows: [SCWindow]) {
        cachedSCWindows.withLock { cache in
            var byId = [CGWindowID: SCWindow]()
            byId.reserveCapacity(cache.count + windows.count)
            for window in cache { byId[window.windowID] = window }
            for window in windows { byId[window.windowID] = window }
            cache = Array(byId.values)
        }
    }

    private static func merge(_ previous: PendingCapture, _ next: PendingCapture) -> PendingCapture {
        let source: RefreshCausedBy
        switch (previous.source, next.source) {
            case (.refreshUiAfterExternalEvent, _), (_, .refreshUiAfterExternalEvent):
                source = .refreshUiAfterExternalEvent
            default:
                source = .refreshOnlyThumbnailsAfterShowUi
        }
        return PendingCapture(request: next.request, source: source,
                              prioritized: previous.prioritized || next.prioritized)
    }

    private static func sortCachedAndNotCached(_ windows: [CGWindowID]) -> ([SCWindow], [CGWindowID]) {
        return cachedSCWindows.withLock { cache in
            var cachedWindows = [SCWindow]()
            var notCachedWindows = [CGWindowID]()
            for window in windows {
                if let cachedWindow = (cache.first { $0.windowID == window }) {
                    cachedWindows.append(cachedWindow)
                } else {
                    notCachedWindows.append(window)
                }
            }
            return (cachedWindows, notCachedWindows)
        }
    }

    private static func oneTimeCapture(_ scWindow: SCWindow, _ request: CaptureRequest, _ source: RefreshCausedBy, _ isPrioritized: Bool = false) {
        let scaleFactor = request.scaleFactor
        // distinct key per resolution: a preview fetch must not be coalesced away by the thumbnail
        // capture of the same window submitted milliseconds earlier at show time
        let keyPrefix = request.fullRes ? "preview" : "capture"
        // [weak window] avoids keeping a closed Window alive while the capture is queued or in-flight with the OS
        Applications.screenshotThrottler.throttleOrProceed(key: "\(keyPrefix)-wid-\(scWindow.windowID)", queue: BackgroundWork.screenshotsQueue, priority: isPrioritized ? .high : .normal) { [weak window = request.window] in
            guard !ActiveWindowCaptures.isTerminating, !ScreenLockEvents.isScreenLocked, let window else { return }
            let area = captureArea(request, scWindow.windowID)
            let config = SCStreamConfiguration.forWindow(area?.size ?? request.size, scaleFactor, request.fullRes)
            let filter = SCContentFilter(desktopIndependentWindow: scWindow)
            // These APIs return before the OS answers, so `screenshotsQueue` cannot bound their concurrency.
            // The gate limits bursts that can wedge replayd machine-wide (#5861).
            ActiveWindowCaptures.run { finish in
                guard !ActiveWindowCaptures.isTerminating, !ScreenLockEvents.isScreenLocked else {
                    finish()
                    return
                }
                guard source != .refreshOnlyThumbnailsAfterShowUi || SwitcherSession.isActive else {
                    finish()
                    return
                }
                // captureSampleBuffer spins up a short-lived capture stream per call; on some macOS 26 machines that
                // churn leaks WindowServer memory until the session is force-logged-out (#5786), and the per-call
                // replayd attribution work can wedge screenshots machine-wide under bursts (#5861). captureScreenshot
                // avoids the churn but fails (SCStreamError -3811) on fullscreen windows whose Space is inactive, so
                // that one case stays on captureSampleBuffer. Its CGImage copy (vs a shared IOSurface) is acceptable
                // even at full resolution now that Preview frames are fetched lazily, a few per session (#5861).
                if #available(macOS 26.0, *), !request.isFullscreen {
                    captureScreenshot(filter, config, window, source, request.previewSession, area, finish)
                } else {
                    captureSampleBuffer(filter, config, window, source, request.previewSession, area, finish)
                }
            }
        }
    }

    @available(macOS 26.0, *)
    private static func captureScreenshot(_ filter: SCContentFilter, _ streamConfig: SCStreamConfiguration, _ window: Window, _ source: RefreshCausedBy, _ previewSession: UUID?, _ area: CGRect?, _ finish: @escaping () -> Void) {
        let config = SCScreenshotConfiguration()
        config.width = streamConfig.width
        config.height = streamConfig.height
        config.showsCursor = false
        config.dynamicRange = .sdr
        SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config) { [weak window] output, error in
            finish()
            guard let window else { return }
            // no captureSampleBuffer fallback: the only known failure is a stale isFullscreen snapshot during a
            // fullscreen transition, and the next refresh re-routes it. Retrying here would silently reintroduce
            // the stream churn this path exists to avoid, and would hide new failure modes from the logs.
            guard let cgImage = output?.sdrImage, error == nil else { Logger.error { "\(window.debugId) \(output == nil) \(error)" }; return }
            deliver(window, source, .cgImage(cgImage), previewSession, area)
        }
    }

    private static func captureSampleBuffer(_ filter: SCContentFilter, _ config: SCStreamConfiguration, _ window: Window, _ source: RefreshCausedBy, _ previewSession: UUID?, _ area: CGRect?, _ finish: @escaping () -> Void) {
        SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config) { [weak window] sampleBuffer, error in
            finish()
            guard let window else { return }
            guard let sampleBuffer, error == nil else { Logger.error { "\(window.debugId) \(sampleBuffer == nil) \(error)" }; return }
            guard let pixelBuffer = sampleBuffer.pixelBuffer() ?? sampleBuffer.imageBuffer else { Logger.error { "\(window.debugId) no pixelBuffer" }; return }
            deliver(window, source, .pixelBuffer(pixelBuffer), previewSession, area)
        }
    }

    private static func deliver(_ window: Window, _ source: RefreshCausedBy, _ contents: CALayerContents, _ previewSession: UUID?, _ area: CGRect?) {
        guard source != .refreshOnlyThumbnailsAfterShowUi || SwitcherSession.isActive else { return }
        DispatchQueue.main.async { [weak window] in
            guard let window, source != .refreshOnlyThumbnailsAfterShowUi || SwitcherSession.isActive else { return }
            if let previewSession {
                // full-res Preview frames go to the session's capped cache, not Window.thumbnail, so they
                // are released when the session ends; swap the sharp frame in if it's the one being previewed
                guard let session = SwitcherSession.current, session.gridIsPresented, session.previewCaptureId == previewSession,
                      let wid = window.cgWindowId, Windows.byWindowId[wid] === window else { return }
                // a mid-animation frame is refused here too; leaving the cache empty makes the next selection
                // move re-fetch it, and the thumbnail stands in as the Preview's placeholder meanwhile
                guard !WindowThumbnails.isPartialFrame(window, contents, fullRes: true) else { return }
                session.storePreviewFrame(wid, contents, area)
                if let area = area ?? window.frame {
                    PreviewPanel.captureArrived(wid, contents, area)
                }
            } else {
                window.refreshThumbnail(contents, area)
            }
        }
    }
}

class WindowCaptureScreenshotsPrivateApi {
    static func oneTimeScreenshots(_ eligibleWindows: [Window], _ source: RefreshCausedBy, prioritizedIds: Set<CGWindowID>? = nil) {
        let prioritized = prioritizedIds ?? []
        // iterate prioritized windows first so they enqueue (and grab queue slots) ahead of the rest
        let sorted = eligibleWindows.sorted { a, b in
            let aPri = a.cgWindowId.map { prioritized.contains($0) } ?? false
            let bPri = b.cgWindowId.map { prioritized.contains($0) } ?? false
            return aPri && !bPri
        }
        for window in sorted {
            guard let wid = window.cgWindowId else { continue }
            let isPrioritized = prioritized.contains(wid)
            Applications.screenshotThrottler.throttleOrProceed(key: "capture-wid-\(wid)", queue: BackgroundWork.screenshotsQueue, priority: isPrioritized ? .high : .normal) { [weak window] in
                guard source != .refreshOnlyThumbnailsAfterShowUi || SwitcherSession.isActive else { return }
                guard let wid = window?.cgWindowId, let cgImage = oneTimeCapture(wid) else { return }
                guard source != .refreshOnlyThumbnailsAfterShowUi || SwitcherSession.isActive else { return }
                DispatchQueue.main.async { [weak window] in
                    guard source != .refreshOnlyThumbnailsAfterShowUi || SwitcherSession.isActive else { return }
                    window?.refreshThumbnail(.cgImage(cgImage), nil)
                }
            }
        }
    }

    private static func oneTimeCapture(_ wid: CGWindowID) -> CGImage? {
        guard !ActiveWindowCaptures.isTerminating, !ScreenLockEvents.isScreenLocked else { return nil }
        // we use CGSHWCaptureWindowList because it can screenshot minimized windows, which CGWindowListCreateImage can't
        var windowId_ = wid
        // Synchronous, so it was already bounded by the 8-wide `screenshotsQueue`; through the same gate
        // anyway, so in-flight captures have ONE accounting whichever path took them.
        var list = [CGImage]()
        ActiveWindowCaptures.runSync {
            guard !ActiveWindowCaptures.isTerminating, !ScreenLockEvents.isScreenLocked else { return }
            list = CGSHWCaptureWindowList(CGS_CONNECTION, &windowId_, 1, [.ignoreGlobalClipShape, .bestResolution, .fullSize]).takeRetainedValue() as! [CGImage]
        }
        return list.first
    }
}

@available(macOS 12.3, *)
extension SCStreamConfiguration {
    // size/scaleFactor are snapshotted on the main thread by the caller; we do not touch Window state here
    // (Window properties are mutated on main and would race with this background work).
    static func forWindow(_ size: CGSize, _ scaleFactor: CGFloat, _ fullRes: Bool) -> SCStreamConfiguration {
        let config = SCStreamConfiguration()
        config.setWindowSize(size, scaleFactor, fullRes)
        config.pixelFormat = kCVPixelFormatType_32BGRA
        config.showsCursor = false
        return config
    }

    private func setWindowSize(_ size: CGSize, _ scaleFactor: CGFloat, _ fullRes: Bool) {
        guard let pixels = WindowThumbnails.capturePixelSize(size, scaleFactor, fullRes) else { return }
        width = Int(pixels.width)
        height = Int(pixels.height)
    }
}

extension CMSampleBuffer {
    @available(macOS 12.3, *)
    func pixelBuffer() -> CVPixelBuffer? {
        if let attachmentsArray = CMSampleBufferGetSampleAttachmentsArray(self, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
           let attachments = attachmentsArray.first,
           let statusRawValue = attachments[SCStreamFrameInfo.status] as? Int,
           let status = SCFrameStatus(rawValue: statusRawValue),
           status == .complete || status == .started { // new frame was generated
            return imageBuffer
        }
        return nil
    }
}

/// **The gate on in-flight window captures**, and the counter `main.swift` drains at quit (macOS pops
/// permission dialogs for a capture still outstanding when the process dies, #5106).
///
/// ScreenCaptureKit requests return before the OS answers, freeing their `screenshotsQueue` slots at once;
/// only this gate bounds their concurrency. Shutdown and capture admission share the counter's lock so
/// a zero count after shutdown begins cannot be followed by a newly admitted capture.
class ActiveWindowCaptures {
    /// replayd serves screenshot requests one at a time, each behind its three permission checks, so a
    /// request beyond the one being served only waits there, where we can no longer drop it. Measured on
    /// macOS 27 (M5, one summon over 43 windows): all captures landed in 2.1s with 1 in flight and in 1.7s
    /// with anything from 2 to 16, while each capture's own latency grew with the cap (66ms at 2, 266ms at
    /// 8, 515ms at 16). 2 keeps replayd busy and leaves the rest of the queue here, where a switcher that
    /// closes drops what was never sent.
    private static let maxInFlight = 2
    private static let maxWaiting = 256
    /// A capture the OS never answers must not hold its slot for the life of the session: #5861 has replayd
    /// wedging machine-wide under bursts, which is exactly when a lost callback is likeliest and exactly when
    /// the remaining slots matter most. Generous, because a slow capture is not a lost one — this is the
    /// pathological case only; a CPU-busy queue must not make releasing a slot look like a recovery when the
    /// OS is merely slow to answer.
    private static let watchdogSeconds = 30.0

    private static let lock = NSLock()
    private static var terminating = false
    private static var inFlight = 0
    private static var waiting = [(@escaping () -> Void) -> Void]()

    static var isTerminating: Bool {
        lock.lock()
        defer { lock.unlock() }
        return terminating
    }

    static func beginTermination() {
        lock.lock()
        defer { lock.unlock() }
        terminating = true
        App.isTerminating = true
        waiting.removeAll()
    }

    /// Run `capture` once a slot is free. `capture` receives a `finish` closure it MUST call when the OS
    /// answers; calling it more than once is safe and calling it late (after the watchdog fired) is a no-op.
    static func run(_ capture: @escaping (@escaping () -> Void) -> Void) {
        lock.lock()
        guard !terminating else {
            lock.unlock()
            return
        }
        guard inFlight < maxInFlight else {
            guard waiting.count < maxWaiting else {
                lock.unlock()
                Logger.warning { "dropped a window capture at the \(maxWaiting)-request waiting cap" }
                return
            }
            waiting.append(capture)
            lock.unlock()
            return
        }
        inFlight += 1
        lock.unlock()
        start(capture)
    }

    /// For the synchronous private-API path: counts, runs, releases. It does not WAIT for a slot and does
    /// not need a watchdog — a blocking call cannot lose its answer, and the 8-wide queue it runs on is
    /// already the bound. Here only so both paths report through one counter at quit.
    static func runSync(_ capture: () -> Void) {
        lock.lock()
        guard !terminating else {
            lock.unlock()
            return
        }
        inFlight += 1
        lock.unlock()
        capture()
        release()
    }

    private static func start(_ capture: @escaping (@escaping () -> Void) -> Void) {
        // one-shot: whoever gets there first (the OS callback or the watchdog) releases the slot exactly once
        let done = FinishOnce()
        // Cancelling the watchdog after completion prevents its scheduled deadline from waking an idle
        // process. `done` also guards a callback racing a watchdog that has already started.
        let watchdog = DispatchWorkItem {
            guard done.claim() else { return }
            Logger.warning { "a window capture never answered after \(Int(watchdogSeconds))s; releasing its slot" }
            release()
        }
        let finish = {
            watchdog.cancel()
            if done.claim() { release() }
        }
        DispatchQueue.global().asyncAfter(deadline: .now() + watchdogSeconds, execute: watchdog)
        capture(finish)
    }

    private static func release() {
        lock.lock()
        inFlight -= 1
        var next: ((@escaping () -> Void) -> Void)?
        // Nothing queued may still be started once we are shutting down: the whole reason quit drains this
        // counter is that macOS pops permission dialogs for a capture outstanding when the process dies.
        if terminating {
            waiting.removeAll()
        } else if !waiting.isEmpty {
            next = waiting.removeFirst()
            inFlight += 1
        }
        lock.unlock()
        if let next { start(next) }
    }

    static func value() -> Int {
        lock.lock()
        defer { lock.unlock() }
        return inFlight
    }

    private class FinishOnce {
        private let lock = NSLock()
        private var claimed = false

        func claim() -> Bool {
            lock.lock()
            defer { lock.unlock() }
            if claimed { return false }
            claimed = true
            return true
        }
    }
}
