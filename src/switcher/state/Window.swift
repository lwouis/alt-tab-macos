import Cocoa

@dynamicMemberLookup
class Window {
    let arrival = WindowArrival.record()
    private struct FocusTarget {
        let generation: FocusGeneration
        let reference: AxReference?
        let axRevision: UInt64
        let origin: Origin?
        var identity: WindowIdentity { generation.target }
        let isMinimized: Bool
        let returningToSibling: Bool

        var wid: CGWindowID { identity.wid }
        var pid: pid_t { identity.process.pid }
        var element: AXUIElement? { reference?.value }
    }

    private struct Origin {
        let space: CGSSpaceID
        let app: NSRunningApplication
        let pid: pid_t

        init?(space: CGSSpaceID, target: WindowIdentity, destination: [CGSSpaceID]) {
            guard FocusIntentPolicy.crossesSpaces(from: space, to: destination),
                  let app = NSWorkspace.shared.frontmostApplication, let pid = Applications.knownPid(app),
                  pid != target.process.pid else { return nil }
            self.space = space
            self.app = app
            self.pid = pid
        }

        // Fronting by window number can also change the app remembered on the original Space (#4507).
        // Even a superseded request owes this repair once it has fronted.
        func restore() {
            guard !app.isTerminated, let psn = ProcessSerialNumber(pid: pid) else { return }
            SLSSpaceSetFrontPSN(CGS_CONNECTION, space, psn)
        }
    }

    private(set) var tracked: TrackedWindow {
        didSet { Windows.trackedWindowChanged(self) }
    }
    var cgWindowId: CGWindowID? { tracked.wid }
    var spaceIds: [CGSSpaceID] { tracked.isWindowlessApp ? [.max] : tracked.spaceIds }
    var spaceIndexes: [SpaceIndex] { tracked.isWindowlessApp ? [.max] : tracked.spaceIndexes }

    func visibility(for app: ApplicationState) -> WindowState {
        tracked.visibility(for: app, groups: TabGroups.table, held: Windows.windowsHeldVisibleForTab) {
            Windows.byWindowId[$0]?.spaceIds.isEmpty == false
        }
    }

    var captureRecovery = CaptureRecovery()
    var thumbnail: CapturedFrame? { didSet { tracked.hasThumbnail = thumbnail != nil } }
    var thumbnailArea: CGRect? { thumbnail?.area ?? frame }

    var frame: CGRect? {
        guard let position = self.position, let size = self.size else { return nil }
        return CGRect(origin: position, size: size)
    }
    var icon: CGImage? { get { application.icon } }
    var shouldShowTheUser = true
    var tabbedSiblingWids: [CGWindowID]? { cgWindowId.flatMap { TabGroups.siblingWids(of: $0) } }
    var isTabbed: Bool { cgWindowId.map { TabGroups.isTabbed($0) } ?? false }
    var isHidden: Bool { get { application.isHidden } }
    var dockLabel: String? { get { application.dockLabel } }
    var screenId: ScreenUuid?
    private(set) weak var nativeWindow: NSWindow?
    private(set) var axUiElement: AXUIElement?
    private(set) var axRevision: UInt64 = 0
    var pendingAxEnd: Applications.AxEndRequest?
    var axDestroy = AxDestroyCorrelation()
    lazy var inactiveTabScan = InactiveTabScan()
    var admissionEvidence = WindowAdmissionEvidence.discovery
    var semanticSurface: SemanticSurface?
    let application: Application
    var rowIndex: Int?
    var tileIndex: Int?
    private(set) lazy var debugId: String = {
        guard let cgWindowId else { return "\(application.debugId) (title:\(tracked.title))" }
        return "\(application.debugId) (wid:\(cgWindowId) title:\(tracked.title))"
    }()
    var titleSearch = SearchFieldIndex()
    var titleEvidence = WindowTitleEvidence()
    var lastTabRead: TabRead?

    subscript<T>(dynamicMember keyPath: KeyPath<TrackedWindow, T>) -> T {
        tracked[keyPath: keyPath]
    }

    func acceptNativeState(isMain: Bool, orderedIn: Bool) {
        var next = tracked
        next.isMainWindow = isMain
        next.isOrderedIn = orderedIn
        tracked = next
    }

    func updateFocusRank(_ rank: Int) {
        tracked.lastFocusOrder = rank
    }

    func restoreContinuity(focusedAt: FocusTime, creationOrder: Int) {
        var next = tracked
        next.focusedAt = focusedAt
        next.creationOrder = creationOrder
        tracked = next
    }

    func recordMainAttribute(_ main: Bool?) {
        tracked.isMainWindow = main ?? false
    }

    func commitTitle(_ title: String) -> Bool {
        guard tracked.title != title else { return false }
        tracked.title = title
        return true
    }

    // A requested thumbnail copy may fail if its source closes before effects run.
    func adopt(_ record: inout TrackedWindow) {
        precondition(record.key == tracked.key)
        record.hasThumbnail = thumbnail != nil
        tracked = record
    }

    enum Source {
        case accessibility(AXUIElement, SemanticSurface)
        case attention
        case native(NSWindow)
    }

    init(_ application: Application, _ source: Source, title: String?, snapshot: WsWindowSnapshot) {
        precondition(WindowNumber.isValid(snapshot.wid))
        tracked = TrackedWindow(key: .init(wid: snapshot.wid, pid: application.pid))
        self.application = application
        switch source {
        case .accessibility(let element, let semantic):
            axUiElement = element
            semanticSurface = semantic
        case .attention:
            admissionEvidence = .attention
            tracked.lifecycle = .unverified
        case .native(let window):
            nativeWindow = window
            tracked.lifecycle = .native
        }
        // A newly focused tab can be in the background by the time the query returns.
        if tracked.lifecycle != .unverified || snapshot.isVisible || snapshot.isMinimized {
            tracked.placement = SpacePlacement([Spaces.currentSpaceId], indexById: Spaces.indexById)
        }
        updateDescription(title, snapshot: snapshot)
        updateScreenId()
        mirrorAxElementForDestroyMatching()
        tracked.creationOrder = arrival.order
        application.removeWindowlessAppWindow()
        application.ensureAxUiElement()
        application.fetchAppIcon()
        checkIfFocused()
        Logger.debug { self.debugId }
    }

    init(_ application: Application) {
        tracked = TrackedWindow(key: .init(windowlessApp: application.pid))
        self.application = application
        tracked.title = bestEffortTitle(nil)
        tracked.creationOrder = arrival.order
        application.fetchAppIcon()
        Logger.debug { self.debugId }
    }

    func updateDescription(_ title: String?, snapshot: WsWindowSnapshot) {
        let title = bestEffortTitle(title)
        var record = tracked
        record.title = title
        record.apply(snapshot)
        tracked = record
    }

    var isPhantom: Bool { visibility(for: application.state).isPhantom }

    var cgsPhantomLatch: Bool { tracked.cgsPhantomLatch }

    // Zoom can replace a live window’s AX element without sending AXUIElementDestroyed (#5586).
    func rebindAxElement(_ fresh: AXUIElement) {
        guard cgWindowId != nil, tracked.trackingSource != .native else { return }
        let wasCandidate = tracked.trackingSource == .attentionCandidate
        pendingAxEnd = nil
        axRevision &+= 1
        if axUiElement != fresh { titleEvidence.record(.unknown) }
        axUiElement = fresh
        tracked.lifecycle = .alive
        mirrorAxElementForDestroyMatching()
        if wasCandidate { application.removeWindowlessAppWindow() }
    }

    // AXUIElementDestroyed arrives after the element has stopped answering. Only the cached reference can identify it.
    private func mirrorAxElementForDestroyMatching() {
        guard let wid = cgWindowId else { return }
        AxObserverRegistry.noteTrackedElement(application.process, wid: wid, element: axUiElement)
    }

    func refreshThumbnail(_ screenshot: CALayerContents, _ area: CGRect?) {
        guard WindowThumbnails.acceptCapture(self, screenshot) else { return }
        thumbnail = CapturedFrame(contents: screenshot, area: area)
        guard SwitcherSession.current?.gridIsPresented == true, shouldShowTheUser else { return }
        if let shownArea = thumbnailArea, let view = TilesView.tileDisplaying(self) {
            if !Appearance.layout.hideThumbnails,
               view.updateThumbnail(screenshot, size: TileView.thumbnailSize(shownArea.size, false)) {
                App.refreshOpenUiAfterExternalEvent([])
            }
            if cgWindowId.flatMap({ SwitcherSession.current?.hasPreviewFrame($0) }) != true {
                PreviewPanel.captureArrived(cgWindowId, screenshot, shownArea)
            }
        }
    }

    func canBeClosed() -> Bool {
        return !self.isWindowlessApp
    }

    func close() {
        if !canBeClosed() {
            NSSound.beep()
            return
        }
        if let altTabWindow = altTabWindow() {
            altTabWindow.close()
            return
        }
        afterLeavingFullscreen { element in
            if let close = try? element.attributes([kAXCloseButtonAttribute]).closeButton {
                try? close.performAction(kAXPressAction)
            }
        }
    }

    private func afterLeavingFullscreen(_ action: @escaping (AXUIElement) -> Void) {
        guard let reference = axUiElement.map(AxReference.init) else { return }
        let fullscreen = self.isFullscreen
        let queue = BackgroundWork.accessibilityCommandsQueue
        queue.addOperation {
            guard fullscreen else { return action(reference.value) }
            try? reference.value.setAttribute(kAXFullscreenAttribute, false)
            // AX ignores minimize during the full-screen exit animation.
            queue.addOperationAfter(deadline: .now() + .seconds(1)) { action(reference.value) }
        }
    }

    func canBeMinDeminOrFullscreened() -> Bool {
        return !self.isWindowlessApp && !self.isTabbed && (axUiElement != nil || altTabWindow() != nil)
    }

    func minDemin() {
        guard canBeMinDeminOrFullscreened() else {
            NSSound.beep()
            return
        }
        if let altTabWindow = altTabWindow() {
            self.isMinimized ? altTabWindow.deminiaturize(nil) : altTabWindow.miniaturize(nil)
            return
        }
        let minimize = self.isFullscreen || !self.isMinimized
        afterLeavingFullscreen { [weak self] element in
            guard self != nil else { return }
            try? element.setAttribute(kAXMinimizedAttribute, minimize)
        }
    }

    func toggleFullscreen() {
        guard canBeMinDeminOrFullscreened() else {
            NSSound.beep()
            return
        }
        if let altTabWindow = altTabWindow() {
            altTabWindow.toggleFullScreen(nil)
            return
        }
        guard let reference = axUiElement.map(AxReference.init) else { return }
        let fullscreen = !self.isFullscreen
        BackgroundWork.accessibilityCommandsQueue.addOperation { [weak self] in
            guard self != nil else { return }
            try? reference.value.setAttribute(kAXFullscreenAttribute, fullscreen)
        }
    }

    func focus(_ onFronted: @escaping () -> Void = {}, pressedAt: DispatchTime? = nil) {
        MainThreadStall.step()
        if application.pid == getpid(), !self.isWindowlessApp {
            guard let altTabWindow = altTabWindow(),
                  altTabWindow.isVisible || altTabWindow.isMiniaturized || App.shared.isHidden else { return onFronted() }
            FocusIntents.shared.supersede()
            App.shared.activate(ignoringOtherApps: true)
            if altTabWindow.isMiniaturized { altTabWindow.deminiaturize(nil) }
            altTabWindow.makeKeyAndOrderFront(nil)
            onFronted()
            WindowThumbnails.previewSelectedIfNeeded()
        } else if self.isWindowlessApp {
            FocusIntents.shared.supersede()
            if let bundleUrl = application.bundleURL {
                // `openApplication` reports its outcome on a background queue, so the fallback
                // activation runs there. `NSRunningApplication.activate` is documented thread safe.
                let runningApplication = application.runningApplication
                NSWorkspace.shared.openApplication(at: bundleUrl, configuration: NSWorkspace.OpenConfiguration()) { app, _ in
                    if app == nil { runningApplication.activate(options: .activateAllWindows) }
                    DispatchQueue.main.async(execute: onFronted)
                }
            } else {
                application.runningApplication.activate(options: .activateAllWindows)
                onFronted()
            }
            WindowThumbnails.previewSelectedIfNeeded()
        } else if let wid = cgWindowId {
            let originSpaceId = Spaces.currentSpaceId
            let identity = WindowIdentity(process: application.process, wid: wid)
            let generation = FocusIntents.shared.request(target: identity, firstRanked: Windows.firstRankedWindow,
                                                         frontPid: Applications.frontmostPid, pressedAt: pressedAt)
            Windows.promoteAttentionEvidence(wid)
            let origin = Origin(space: originSpaceId, target: identity, destination: spaceIds)
            let returningToSibling = FocusIntentPolicy.returningToSibling(wid, application.pid,
                frontPid: Applications.frontmostPid, focusedWid: application.focusedWindow?.cgWindowId)
            let target = FocusTarget(generation: generation, reference: axUiElement.map(AxReference.init), axRevision: axRevision, origin: origin,
                                     isMinimized: self.isMinimized, returningToSibling: returningToSibling)
            BackgroundWork.accessibilityCommandsQueue.addOperation { [weak self] in
                self?.applyFocus(target, onFronted)
            }
        }
    }

    private func applyFocus(_ target: FocusTarget, _ onFronted: @escaping () -> Void) {
        let generation = target.generation
        guard FocusIntents.shared.mayProceed(generation) else { return }
        #if DEBUG
        if FocusIntents.shared.consumeRefusalForQa() { return refusedForQa(generation) }
        #endif
        if target.isMinimized, let element = target.element {
            try? element.setAttribute(kAXMinimizedAttribute, false)
        }
        // A repair during the Dock restore animation is drawn over when the window finishes restoring.
        guard FocusIntents.shared.mayProceed(generation) else { return }
        if target.returningToSibling, let element = target.element,
           CGEventSource.buttonState(.combinedSessionState, button: .left) {
            guard FocusIntents.shared.mayProceed(generation) else { return }
            if (try? element.setAttribute(kAXMainAttribute, true)) != nil {
                FocusIntents.shared.noteReordered(generation)
            }
            guard FocusIntents.shared.mayProceed(generation) else { return repairIfSuperseded(generation) }
        }
        guard var psn = ProcessSerialNumber(pid: target.pid), FocusIntents.shared.mayProceed(generation) else {
            DispatchQueue.main.async(execute: onFronted)
            return repairIfSuperseded(generation)
        }
        let result = _SLPSSetFrontProcessWithOptions(&psn, target.wid, SLPSMode.userGenerated.rawValue)
        if result == .success { FocusIntents.shared.noteReordered(generation, acceptedFocus: true) }
        DispatchQueue.main.async(execute: onFronted)
        makeKeyAndRaise(target, &psn)
        target.origin?.restore()
        repairIfSuperseded(generation)
        guard FocusIntents.shared.mayProceed(generation) else { return }
        hearWhereFocusLanded(generation)
        verifyNotCovered(target)
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(50)) {
            WindowThumbnails.previewSelectedIfNeeded()
        }
    }

    private func hearWhereFocusLanded(_ generation: FocusGeneration) {
        DispatchQueue.main.async { WindowServerEvents.readFocusedWindowAfterFocusing(generation) }
    }

    // On macOS 26.6.2 another app could still cover the target 150 ms after a successful AX raise. Raising it again restored the order (#6064).
    private func verifyNotCovered(_ target: FocusTarget) {
        let generation = target.generation
        #if DEBUG
        if FocusIntents.shared.deferVerificationForQa({ [weak self] in self?.verifyNotCovered(target) }) {
            Logger.info { "QA: holding focus verification before snapshot" }
            return
        }
        #endif
        let deadline = ProcessInfo.processInfo.systemUptime + FocusIntentPolicy.repairHorizon
        DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(150)) { [weak self] in
            CGSCallScheduler.run { [weak self] in
                guard let self, FocusIntents.shared.mayProceed(generation) else { return }
                let surfaces = Self.onScreenSurfaces()
                let frontPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
                let current = FocusIntents.shared.mayProceed(generation)
                guard FocusOutcomePolicy.needsRaise(target.wid, target.pid, frontPid, current, surfaces) else { return }
                self.enqueueFocusVerification(target, deadline: deadline)
            }
        }
    }

    private func enqueueFocusVerification(_ target: FocusTarget, deadline: TimeInterval) {
        #if DEBUG
        let delay = FocusIntents.shared.consumeVerificationDelayForQa()
        if delay > 0 {
            Logger.info { "QA: delaying focus verification" }
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + .milliseconds(delay)) { [weak self] in
                BackgroundWork.accessibilityCommandsQueue.addOperation { [weak self] in
                    self?.raiseIfStillFocused(target, deadline: deadline)
                    Logger.info { "QA: delayed focus verification finished" }
                }
            }
            return
        }
        #endif
        BackgroundWork.accessibilityCommandsQueue.addOperation { [weak self] in
            self?.raiseIfStillFocused(target, deadline: deadline)
        }
    }

    private func raiseIfStillFocused(_ target: FocusTarget, deadline: TimeInterval) {
        let generation = target.generation
        let pid = target.pid
        guard FocusIntents.shared.mayProceed(generation), ProcessInfo.processInfo.systemUptime <= deadline,
              NSWorkspace.shared.frontmostApplication?.processIdentifier == pid else { return }
        guard let app = RemoteAXProcess(pid)?.application else { return }
        AXUIElementSetMessagingTimeout(app, 0.25)
        let focused = try? app.attributes([kAXFocusedWindowAttribute]).focusedWindow
        let focusedWid = focused.flatMap { try? $0.cgWindowId() }
        let wid = target.wid
        guard let focused,
              FocusOutcomePolicy.mayRaise(wid, pid,
                  frontPid: NSWorkspace.shared.frontmostApplication?.processIdentifier, focusedWid: focusedWid,
                  current: FocusIntents.shared.mayProceed(generation),
                  now: ProcessInfo.processInfo.systemUptime, deadline: deadline) else { return }
        let raised = raise(focused, generation)
        repairIfSuperseded(generation)
        if raised { Logger.debug { "focus verification: raised #\(wid) again over another app's window" } }
    }

    private static func onScreenSurfaces() -> [FocusOutcomePolicy.Surface] {
        CGWindow.windows(.optionOnScreenOnly).compactMap { window in
            guard let wid = window.id(), let pid = window.ownerPID(), let layer = window.layer(),
                  let bounds = window.bounds() else { return nil }
            return .init(wid: wid, pid: pid, layer: layer, bounds: bounds, alpha: window.alpha())
        }
    }

    #if DEBUG
    private func refusedForQa(_ generation: FocusGeneration) {
        Logger.info { "QA: refused the focus of #\(generation.target.wid)" }
        hearWhereFocusLanded(generation)
    }
    #endif

    // Fronting and keying by number still work when the app cannot answer AX.
    private func makeKeyAndRaise(_ target: FocusTarget, _ psn: inout ProcessSerialNumber) {
        let generation = target.generation
        guard FocusIntents.shared.mayProceed(generation) else { return }
        makeKeyWindow(&psn, target.wid)
        FocusIntents.shared.noteReordered(generation)
        guard FocusIntents.shared.mayProceed(generation) else { return }
        raiseHealingStaleElement(target)
    }

    // Reacquiring the element can add 1.25 s after an AX timeout.
    private func raiseHealingStaleElement(_ target: FocusTarget) {
        let generation = target.generation
        if let element = target.element, raise(element, generation) { return }
        guard let fresh = WindowElementAcquisition.replacement(for: generation) else { return }
        guard FocusIntents.shared.mayProceed(generation) else { return }
        _ = raise(fresh, generation)
        target.identity.process.deliver { [weak self, reference = AxReference(fresh)] in
            guard let self, Windows.byWindowId[target.wid] === self, self.axRevision == target.axRevision,
                  self.axUiElement != reference.value else { return }
            self.rebindAxElement(reference.value)
        }
    }

    private func raise(_ element: AXUIElement, _ generation: FocusGeneration) -> Bool {
        guard element.raiseWindow() == .success else { return false }
        FocusIntents.shared.noteReordered(generation)
        return true
    }

    // Fronting can change the origin Space’s remembered app. Even a superseded request owes that Space its restoration (#4507).
    private func repairIfSuperseded(_ generation: FocusGeneration) {
        guard let intent = FocusIntents.shared.finish(generation),
              var psn = ProcessSerialNumber(pid: intent.pid), FocusIntents.shared.mayProceed(intent.generation) else { return }
        _SLPSSetFrontProcessWithOptions(&psn, intent.wid, SLPSMode.userGenerated.rawValue)
        guard FocusIntents.shared.mayProceed(intent.generation) else { return }
        makeKeyWindow(&psn, intent.wid)
        Logger.debug { "focus repair: re-asserting #\(intent.wid) over the late \(generation.target.wid)" }
        hearWhereFocusLanded(intent.generation)
    }

    static func axOrLiveWindowServerTitle(_ axTitle: String?, _ wid: CGWindowID) -> String? {
        guard let axTitle, !axTitle.isEmpty else { return wid.title() ?? axTitle }
        return axTitle
    }

    func bestEffortTitle(_ axTitle: String?) -> String {
        WindowTitle.singleLine(rawBestEffortTitle(axTitle))
    }

    private func rawBestEffortTitle(_ axTitle: String?) -> String {
        if let axTitle, !axTitle.isEmpty {
            return axTitle
        }
        if let cgWindowId {
            if let row = WindowSurfaceInventory.raw(cgWindowId) {
                if !row.title.isEmpty { return row.title }
            } else if let cgTitle = cgWindowId.title(), !cgTitle.isEmpty {
                return cgTitle
            }
        }
        return application.localizedName ?? ""
    }

    func updateScreenId() {
        screenId = NSScreen.screens.first { isOnScreen($0) }?.cachedUuid()
    }

    func isOnScreen(_ screen: NSScreen) -> Bool {
        if NSScreen.screensHaveSeparateSpaces {
            if let screenUuid = screen.cachedUuid(), let screenSpaces = Spaces.screenSpacesMap[screenUuid] {
                return screenSpaces.contains { screenSpace in self.spaceIds.contains { $0 == screenSpace } }
            }
        } else {
            let referenceWindow = referenceWindowForTabbedWindow()
            if let topLeftCorner = referenceWindow?.position, let size = referenceWindow?.size {
                guard let primaryTop = NSScreen.screens.first?.frame.maxY else { return true }
                let screenFrameInQuartzCoordinates = NativeWindowSnapshot.topLeftFrame(screen.frame, primaryTop: primaryTop)
                let windowRect = CGRect(origin: topLeftCorner, size: size)
                return windowRect.intersects(screenFrameInQuartzCoordinates)
            }
        }
        return true
    }

    func contains(_ point: CGPoint) -> Bool {
        let referenceWindow = referenceWindowForTabbedWindow()
        guard let topLeftCorner = referenceWindow?.position, let size = referenceWindow?.size else { return false }
        return CGRect(origin: topLeftCorner, size: size).contains(point)
    }

    func referenceWindowForTabbedWindow() -> Window? {
        // Background tabs may have no frame until selected.
        self.isTabbed ? (TabGroup.activeTabSibling(of: self) ?? application.focusedWindow) : self
    }

    private func altTabWindow() -> NSWindow? {
        guard let window = nativeWindow, let wid = cgWindowId, Windows.byWindowId[wid] === self,
              window.windowNumber == Int(wid) else { return nil }
        return window
    }

    // The app already in front at launch may never send an activation or AX focus change (#5665).
    private func checkIfFocused() {
        let process = application.process
        guard let reference = application.axUiElement.map(AxReference.init) else { return }
        AXCallScheduler.shared.schedule(key: .discoveryFocus, context: debugId, pid: process.pid) {
            guard let focused = try reference.value.attributes([kAXFocusedWindowAttribute]).focusedWindow else { return }
            let id = try focused.cgWindowId()
            process.deliver {
                guard let window = Windows.byWindowId[id], window.application.process == process else { return }
                window.application.focusedWindow = window
                TrackedWindowStateBridge.dispatch(.axFocusedWindowRead(pid: process.pid, wid: id, viaActivationRead: false))
            }
        }
    }
}

final class InactiveTabScan {
    let throttle = Throttler(delayInMs: InactiveTabScanPolicy.retryIntervalMs)
    var history = InactiveTabScanHistory()
}
