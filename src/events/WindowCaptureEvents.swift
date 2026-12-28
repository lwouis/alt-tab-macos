import Cocoa
import ScreenCaptureKit

extension CaptureUse {
    func isCurrent(for id: CGWindowID) -> Bool {
        isCurrent(for: id, session: SwitcherSession.activeId, background: Preferences.captureWindowsInBackground)
    }
}

@available(macOS 14.0, *)
enum WindowCaptureScreenshots {
    private static let discovery = Locked(CaptureDiscovery<Request, SCWindow>(capacity: 256))
    static var revision: CaptureCatalogRevision { discovery.withLock { $0.revision } }

    static func indexWindows(_ windows: [SCWindow]) -> [CGWindowID: SCWindow] {
        var indexed = [CGWindowID: SCWindow]()
        indexed.reserveCapacity(windows.count)
        for window in windows { indexed[window.windowID] = window }
        return indexed
    }

    static func cacheWindows(_ windows: [CGWindowID: SCWindow], since revision: CaptureCatalogRevision) {
        discovery.withLock { $0.seed(windows, since: revision) }
    }

    static func invalidate() {
        discovery.withLock { $0.invalidate() }
    }

    static func forgetWindows(_ ids: [CGWindowID]) {
        if !ids.isEmpty { discovery.withLock { $0.forget(ids) } }
    }

    #if DEBUG
    private static let dropNext = Locked(false)

    static func dropNextDiscoveryForQa() {
        discovery.withLock { state in
            dropNext.snapshot = true
            state.seed([:], since: state.revision)
        }
    }
    #endif

    private struct Request {
        weak var window: Window?
        let ticket: CaptureRecovery.Ticket
        let id: CGWindowID
        let pid: pid_t
        let size: CGSize
        let frame: CGRect?
        let scaleFactor: CGFloat
        var use: CaptureUse
        let isOnScreen: Bool
        let isFullscreen: Bool
        let childCandidates: [CGWindowID]
        let permit: RecordingAccess.Permit
        var prioritized: Bool

        var key: CaptureDiscoveryKey { CaptureDiscoveryKey(wid: id, fullRes: use.fullRes) }

        var isCurrent: Bool {
            guard permit == ScreenRecordingPermission.permit, ticket.active else { return false }
            return use.isCurrent(for: id)
        }

        func finishCapture(_ finish: () -> Bool, _ error: Error?) -> Bool {
            permit.finishCapture(finish, error, declined: ScreenRecordingPermission.captureDeclined) && isCurrent
        }

        func captureArea(_ reader: inout WindowServerQuery) -> CGRect? {
            guard let frame else { return nil }
            guard !childCandidates.isEmpty else { return frame }
            // Attaching a sheet posts no event. Its parent and visibility can change after enumeration.
            return CaptureArea.bounds(frame, id, pid, reader.query(childCandidates))
        }

        static func merge(_ previous: Request, _ next: Request) -> Request {
            guard previous.window === next.window, previous.permit == next.permit else { return next }
            var merged = next
            merged.use = next.use.preservingBackgroundRefresh(from: previous.use)
            merged.prioritized = previous.prioritized || next.prioritized
            return merged
        }

        func deliver(_ contents: CALayerContents, _ area: CGRect?) {
            DispatchQueue.main.async {
                guard isCurrent, let window, window.cgWindowId == id, Windows.byWindowId[id] === window else { return }
                if case .preview(let previewSession, _) = use {
                    guard let session = SwitcherSession.current, session.gridIsPresented, session.previewCaptureId == previewSession,
                          Preferences.effectivePreviewSelectedWindow(session.shortcutIndex),
                          !window.captureRecovery.restoring, !WindowThumbnails.isPartialFrame(window, contents, for: use) else { return }
                    session.storePreviewFrame(id, contents, area)
                    if let area = area ?? window.frame { PreviewPanel.captureArrived(id, contents, area) }
                } else {
                    window.refreshThumbnail(contents, area)
                }
            }
        }
    }

    static func oneTimeScreenshots(_ wanted: [WindowThumbnails.Request]) {
        guard let permit = ScreenRecordingPermission.permit else { return }
        var candidates = [pid_t: [CGWindowID]]()
        for surface in WindowSurfaceInventory.byWindowId.values where Windows.byWindowId[surface.wid] == nil {
            candidates[surface.pid, default: []].append(surface.wid)
        }
        let requests = wanted.compactMap { demand -> Request? in
            let window = demand.window
            let id = demand.id
            let use = demand.use
            guard let size = window.size else { return nil }
            let pid = window.application.pid
            return Request(window: window, ticket: demand.ticket, id: id, pid: pid, size: size, frame: window.frame,
                           scaleFactor: WindowThumbnails.captureScaleFactor(window), use: use,
                           isOnScreen: Windows.isShowing(window), isFullscreen: window.isFullscreen,
                           childCandidates: candidates[pid] ?? [], permit: permit, prioritized: use.prioritized)
        }
        guard !requests.isEmpty else { return }
        BackgroundWork.screenshotsQueue.addOperation { enqueue(requests, permit) }
    }

    private static func enqueue(_ requests: [Request], _ permit: RecordingAccess.Permit) {
        var ready = [(SCWindow, Request)]()
        var dropped = 0
        let generation = discovery.withLock { state -> CaptureDiscoveryGeneration? in
            guard permit == ScreenRecordingPermission.permit else { return nil }
            for request in requests where request.ticket.active {
                if let target = state.windows[request.id] {
                    ready.append((target, request))
                } else {
                    dropped += state.insert(request.key, request, prioritized: request.prioritized,
                                            isCurrent: { $0.isCurrent }, merge: Request.merge)
                }
            }
            return state.begin(isCurrent: { $0.isCurrent }, isOnScreen: { $0.isOnScreen })
        }
        if dropped > 0 { Logger.warning { "Dropped \(dropped) requests at the discovery limit" } }
        schedule(ready)
        if let generation { refreshShareableContent(generation, permit) }
    }

    private static func refreshShareableContent(_ generation: CaptureDiscoveryGeneration, _ permit: RecordingAccess.Permit) {
        guard permit == ScreenRecordingPermission.permit else { return }
        #if DEBUG
        let drop = dropNext.withLock { pending in
            defer { pending = false }
            return pending
        }
        // A deliberately discarded reply exercises recovery on the short deadline.
        let duration = drop ? CaptureDeadline.frameNanoseconds : CaptureDeadline.discoveryNanoseconds
        #else
        let duration = CaptureDeadline.discoveryNanoseconds
        #endif
        let timeout = CaptureDeadline(nanoseconds: duration) {
            Logger.warning { "shareable-content discovery timed out for generation \(generation.serial)" }
            finishDiscovery(generation, nil, permit)
        }
        Logger.debug { "Listing capture targets onScreenOnly=\(generation.onScreenOnly)" }
        SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: generation.onScreenOnly) { content, error in
            #if DEBUG
            if drop {
                Logger.info { "QA: dropping shareable-content discovery callback generation=\(generation.serial)" }
                return
            }
            #endif
            let windows = error == nil ? content.map { indexWindows($0.windows) } : nil
            BackgroundWork.screenshotsQueue.addOperation {
                guard permit.finishCapture(timeout.finish, error, declined: ScreenRecordingPermission.captureDeclined) else { return }
                if let error { Logger.error { error } }
                finishDiscovery(generation, windows, permit)
            }
        }
    }

    private static func finishDiscovery(_ generation: CaptureDiscoveryGeneration, _ windows: [CGWindowID: SCWindow]?, _ permit: RecordingAccess.Permit) {
        var ready = [(SCWindow, Request)]()
        let next = discovery.withLock { state -> CaptureDiscoveryGeneration? in
            guard let pending = state.finish(generation: generation, windows: windows) else { return nil }
            if windows != nil {
                for (key, request) in pending {
                    if let target = state.windows[key.wid] { ready.append((target, request)) }
                }
            }
            return state.begin(isCurrent: { $0.isCurrent })
        }
        if let next { refreshShareableContent(next, permit) }
        schedule(ready)
    }

    private static func schedule(_ ready: [(SCWindow, Request)]) {
        for priority in [true, false] {
            for (target, request) in ready where request.prioritized == priority && request.isCurrent {
                WindowThumbnails.prepareScreenshot(request.key, priority: priority ? .high : .normal) { reader in
                    guard request.isCurrent, !ActiveWindowCaptures.isTerminating else { return }
                    let area = request.captureArea(&reader)
                    ActiveWindowCaptures.run(prioritized: priority, isCurrent: { request.isCurrent }) { finish in
                        capture(target, request, area, finish)
                    }
                }
            }
        }
    }

    private static func capture(_ target: SCWindow, _ request: Request, _ area: CGRect?,
                                _ finish: @escaping () -> Bool) {
        guard let pixels = CapturePixels(area?.size ?? request.size, scale: request.scaleFactor, for: request.use) else {
            _ = finish()
            return
        }
        let filter = SCContentFilter(desktopIndependentWindow: target)
        // On 26.5.1, ~355 captures created ~355 WindowServer sharing contexts via streams vs zero via screenshots.
        // Screen attribution CPU was within 2% either way. Never retry a failed screenshot through a stream.
        // Each sample-buffer capture starts a stream. On macOS 26 that can leak WindowServer memory
        // (#5786) or wedge replayd (#5861). The screenshot path fails for inactive fullscreen Spaces (-3811).
        if #available(macOS 26.0, *), !request.isFullscreen {
            let config = SCScreenshotConfiguration()
            config.width = pixels.width
            config.height = pixels.height
            config.showsCursor = false
            config.dynamicRange = .sdr
            SCScreenshotManager.captureScreenshot(contentFilter: filter, configuration: config) { output, error in
                guard request.finishCapture(finish, error) else { return }
                guard let image = output?.sdrImage, error == nil else {
                    Logger.error { "wid:\(request.id) screenshot: \(error)" }
                    return
                }
                request.deliver(.cgImage(image), area)
            }
        } else {
            let config = SCStreamConfiguration()
            config.width = pixels.width
            config.height = pixels.height
            config.pixelFormat = kCVPixelFormatType_32BGRA
            config.showsCursor = false
            SCScreenshotManager.captureSampleBuffer(contentFilter: filter, configuration: config) { sample, error in
                guard request.finishCapture(finish, error) else { return }
                guard let image = sample?.imageBuffer, error == nil else {
                    Logger.error { "wid:\(request.id) sample: \(error)" }
                    return
                }
                request.deliver(.surface(CapturedSurface(image)), area)
            }
        }
    }
}

enum WindowCaptureScreenshotsPrivateApi {
    static func oneTimeScreenshots(_ requests: [WindowThumbnails.Request]) {
        guard let permit = ScreenRecordingPermission.permit else { return }
        for request in requests {
            let id = request.id
            let use = request.use
            let ticket = request.ticket
            let key = CaptureDiscoveryKey(wid: id, fullRes: use.fullRes)
            WindowThumbnails.screenshotThrottler.throttleOrProceed(key: key, queue: BackgroundWork.screenshotsQueue,
                                                                   priority: use.prioritized ? .high : .normal) { [weak window = request.window] in
                guard ticket.active, use.isCurrent(for: id),
                      let image = capture(id, permit) else { return }
                DispatchQueue.main.async { [weak window] in
                    guard let window, ticket.active, permit == ScreenRecordingPermission.permit,
                          window.cgWindowId == id, Windows.byWindowId[id] === window,
                          use.isCurrent(for: id) else { return }
                    window.refreshThumbnail(.cgImage(image), nil)
                }
            }
        }
    }

    private static func capture(_ id: CGWindowID, _ permit: RecordingAccess.Permit) -> CGImage? {
        var wid = id
        var image: CGImage?
        ActiveWindowCaptures.runSync {
            guard permit == ScreenRecordingPermission.permit else { return }
            // CGWindowListCreateImage cannot capture minimized windows.
            let images = CGSHWCaptureWindowList(CGS_CONNECTION, &wid, 1, [.ignoreGlobalClipShape, .bestResolution, .fullSize])?.takeRetainedValue()
            image = (images as? [CGImage])?.first
        }
        return image
    }
}

// Terminating with an outstanding capture can trigger a system permission dialog (#5106).
enum ActiveWindowCaptures {
    private struct Job {
        let prioritized: Bool
        let isCurrent: () -> Bool
        let capture: (@escaping () -> Bool) -> Void
    }

    private static let pace = Locked(CapturePace())
    // replayd serializes requests. With 43 windows on macOS 27, 2–16 concurrent requests
    // all took 1.7 s in total, but per-frame latency grew from 66 to 515 ms.
    private static let slots = Locked(CaptureSlots<Job>(limit: 2, capacity: 256))
    private static let drained = DispatchGroup()

    static var isTerminating: Bool { slots.withLock { $0.terminating } }

    static func terminateAndWait(until deadline: DispatchTime) -> DispatchTimeoutResult {
        slots.withLock {
            if $0.beginDrain() { drained.enter() }
        }
        return drained.wait(timeout: deadline)
    }

    static func discardWaiting() { slots.withLock { $0.discardWaiting() } }

    static func run(prioritized: Bool, isCurrent: @escaping () -> Bool,
                    _ capture: @escaping (@escaping () -> Bool) -> Void) {
        let job = Job(prioritized: prioritized, isCurrent: isCurrent, capture: capture)
        switch slots.withLock({ $0.admit(job, prioritized: prioritized, isCurrent: { $0.isCurrent() }) }) {
        case .start: start(job)
        case .queued, .stopped: return
        case .overflow: Logger.warning { "Dropped a capture at the waiting limit" }
        }
    }

    static func runSync(_ capture: () -> Void) {
        guard slots.withLock({ $0.startSynchronousCapture() }) else { return }
        defer { release() }
        capture()
    }

    private static func start(_ job: Job) {
        if #available(macOS 27, *) {
            guard job.isCurrent(), !isTerminating else { release(); return }
            let when = pace.withLock { $0.reserve(at: .now(), prioritized: job.prioritized) }
            if when > .now() {
                BackgroundWork.screenshotsQueue.addOperationAfter(deadline: when) { perform(job) }
                return
            }
        }
        perform(job)
    }

    private static func perform(_ job: Job) {
        guard job.isCurrent(), !isTerminating else { release(); return }
        let deadline = CaptureDeadline(drain: drained) {
            Logger.warning { "Window capture did not answer in 5s" }
            release()
        }
        job.capture {
            guard deadline.finish() else { return false }
            release()
            return true
        }
    }

    private static func release() {
        switch slots.withLock({ $0.finish() }) {
        case .drained: drained.leave()
        case .start(let next): BackgroundWork.screenshotsQueue.addOperation { start(next) }
        case .idle: break
        }
    }
}
