import Cocoa

struct FrontmostActivation {
    let pid: pid_t
    fileprivate init(_ value: pid_t) { pid = value }
}

class WindowServerEvents {
    // On macOS 26.5 even connection-wide create events required at least one per-window subscription.
    private static var subscriptions = WindowSubscriptions()
    private static var started = false
    private static let ingress = Locked(WsEventIngress())
    static var hasPendingDeparture: Bool { ingress.withLock { $0.hasPendingDeparture } }
    private static var frontCheck = FrontmostAppCheck()
    private static var frontmostObservation: NSKeyValueObservation?
    #if DEBUG
    static var delayNextDestructionForQa: CGWindowID?
    #endif

    // Space transitions generate temporary animation windows.
    private static var spaceTransitionUntil: TimeInterval = 0
    static var inSpaceTransition: Bool { ProcessInfo.processInfo.systemUptime < spaceTransitionUntil }
    private static var spaceChangeWorkItem: MainQueueAction?

    private static var registrations = WindowEventRegistrations()

    static func watchPermissionGuide(_ windows: Set<CGWindowID>) {
        guard subscriptions.watchGuide(windows) else { return }
        scheduleRequestNotifications()
    }

    private static func installNotifyProcs() {
        guard !registrations.missing.isEmpty else { return }
        // Redirecting this connection's notifications makes AppKit run activeSpaceChanged on _NSEventThread.
        registrations.install { event in
            SLSRegisterConnectionNotifyProc(CGS_CONNECTION, notifyProc, event.rawValue, nil) == .success
        }
        if !registrations.missing.isEmpty {
            Logger.error { "WindowServer registration failed for \(registrations.missing.map(\.rawValue))" }
        }
    }

    static func observe() {
        guard !started else { return }
        started = true
        installNotifyProcs()
        let center = NSWorkspace.shared.notificationCenter
        frontmostObservation = NSWorkspace.shared.observe(\.frontmostApplication, options: [.new]) { _, change in
            guard let app = change.newValue ?? nil else { return }
            DispatchQueue.main.async {
                guard let request = frontCheck.observedChange(to: app.processIdentifier),
                      let owner = Windows.byWindowId[request.window]?.application,
                      owner.runningApplication.isEqual(app) else { return }
                confirmActivation(request.pid, replacing: request.previous)
            }
        }
        observeApp(center, NSWorkspace.didActivateApplicationNotification) { app in
            if let pid = Applications.knownPid(app) {
                frontCheck.cancel()
                Applications.observedActivation(FrontmostActivation(pid))
                let frontmostApp = Applications.findOrCreate(pid)
                TrackedWindowStateBridge.dispatch(.appActivated(pid: pid, now: ProcessInfo.processInfo.systemUptime))
                App.frontmostAppConfirmed()
                if let frontmostApp {
                    frontmostApp.reconcileWindowlessApp()
                    App.checkIfShortcutsShouldBeDisabled(for: frontmostApp)
                }
                AxObserverRegistry.recover(pid, .processBecameFrontmost)
            }
        }
        observeApp(center, NSWorkspace.didHideApplicationNotification) { app in
            if let pid = Applications.knownPid(app) { applicationVisibilityChanged(pid, hidden: true) }
        }
        observeApp(center, NSWorkspace.didUnhideApplicationNotification) { app in
            if let pid = Applications.knownPid(app) { applicationVisibilityChanged(pid, hidden: false) }
        }
    }

    // Often arrives on _NSEventThread. The borrowed datagram expires on return, and queuing
    // behind a render can distort the measured interval between two focus events.
    private static let notifyProc: CGSConnectionNotifyProc = { event, data, len, _, _ in
        let at = ProcessInfo.processInfo.systemUptime
        guard len >= 0, len == 0 || data != nil else { return }
        let bytes = UnsafeRawBufferPointer(start: data, count: min(len, 12))
        guard let action = WsEventRouting.decode(event, from: bytes) else { return }
        enqueue(WsEventIngress.Event(action: action, at: at))
    }

    private static func enqueue(_ event: WsEventIngress.Event) {
        ingress.withLock {
            // Publish the pending flag only once the drain is ahead of any layout retry.
            if $0.append(event) { DispatchQueue.main.async { drainIngress() } }
        }
    }

    private static func drainIngress() {
        dispatchPrecondition(condition: .onQueue(.main))
        let batch = ingress.withLock { $0.drain() }
        if !subscriptions.guide.isEmpty, batch.events.contains(where: { $0.action.affectsGuide(subscriptions.guide) }) {
            PermissionGuide.refreshActive()
        }
        guard started else { return }
        if batch.coalescedGeometryEvents > 0 {
            Logger.debug { "coalesced \(batch.coalescedGeometryEvents) WindowServer geometry events" }
        }
        for event in batch.events { handle(event) }
    }

    private static func handle(_ event: WsEventIngress.Event) {
        let input: ReducerInput
        switch event.action {
        case .activeSpaceChanged(let space), .currentSpaceChanged(let space):
            let isLeadingEdge = !inSpaceTransition
            spaceTransitionUntil = ProcessInfo.processInfo.systemUptime + 0.5
            if isLeadingEdge { TrackedWindowStateBridge.dispatch(.spaceTransitionStarted) }
            Logger.debug { "WS \(event.action) space=\(space)" }
            return scheduleSpaceChangeHandling()
        case .created(let wid):
            missionControlSurfaceChanged(wid)
            guard !isLocalTransient(wid) else { return }
            input = .windowCreated(wid: wid, now: event.at, inSpaceTransition: inSpaceTransition)
        case .destroyed(let wid):
            #if DEBUG
            if delayNextDestructionForQa == wid {
                delayNextDestructionForQa = nil
                DispatchQueue.main.asyncAfter(deadline: .now() + 10) { handle(event) }
                return
            }
            #endif
            missionControlSurfaceChanged(wid)
            unsubscribe(wid)
            if let pid = WindowSurfaceInventory.raw(wid)?.pid { Applications.tracked(pid)?.discoveries.cancel(wid) }
            WindowSurfaceInventory.remove(wid)
            input = .windowDestroyed(wid: wid)
        case .orderedIn(let wid):
            if let window = LocalWindowTracking.localWindow(wid, pid: WindowSurfaceInventory.raw(wid)?.pid) {
                NativeAppWindows.source.orderedIn(window)
            }
            // WindowServer can delay the first visible frame by 500 ms during a Space transition.
            if let session = SwitcherSession.current, session.panelBecameVisibleAt == nil,
               TilesPanel.windowId == wid {
                session.panelBecameVisibleAt = ProcessInfo.processInfo.systemUptime
            }
            missionControlSurfaceChanged(wid)
            input = .windowOrderedIn(wid: wid, now: event.at, inSpaceTransition: inSpaceTransition)
        case .orderedOut(let wid):
            missionControlSurfaceChanged(wid)
            input = .windowOrderedOut(wid: wid, inSpaceTransition: inSpaceTransition)
        case .focused(let wid):
            checkFrontmostApp(wid)
            input = .windowFocused(wid: wid, now: event.at)
        case .geometry(let wid, let resized):
            input = .windowMovedOrResized(wid: wid, resized: resized, inSpaceTransition: inSpaceTransition)
        case .membership(let wid, let space, let added):
            guard !isLocalTransient(wid) else { return }
            input = .spaceMembershipChanged(wid: wid, spaceId: space, added: added, now: event.at,
                inSpaceTransition: inSpaceTransition)
        }
        TrackedWindowStateBridge.dispatch(input)
    }

    private static func missionControlSurfaceChanged(_ wid: CGWindowID) {
        guard wid != TilesPanel.windowId, wid != PreviewPanel.windowId,
              WindowSurfaceInventory.raw(wid)?.pid != getpid() else { return }
        MissionControl.surfacesChanged()
    }

    static func displayDeadline(_ filter: AppsToShowPreference) -> DispatchTime? {
        frontCheck.displayDeadline(filtersByActivation: filter == .active || filter == .nonActive)
    }

    // A focus notification can precede workspace activation (G-16). It names a candidate,
    // but only the workspace can confirm which app owns the keyboard.
    private static func checkFrontmostApp(_ wid: CGWindowID) {
        let previous = Applications.frontmostPid
        guard let app = Windows.byWindowId[wid]?.application,
              let request = frontCheck.begin(app.pid, current: previous, window: wid) else { return }
        ProcessCallScheduler.frontmostPid { [weak app] front in
            guard frontCheck.confirm(request, observed: front), let app, Windows.byWindowId[wid]?.application === app else { return }
            confirmActivation(app.pid, replacing: previous)
        }
    }

    private static func confirmActivation(_ pid: pid_t, replacing previous: pid_t?) {
        guard Applications.frontmostPid == previous else { return }
        Applications.observedActivation(FrontmostActivation(pid))
        TrackedWindowStateBridge.dispatch(.appActivated(pid: pid, now: ProcessInfo.processInfo.systemUptime))
        App.frontmostAppConfirmed()
    }

    // Joining a Space can keep a tab visible while its counterpart arrives. The switcher’s own overlays must not take part.
    private static func isLocalTransient(_ wid: CGWindowID) -> Bool {
        guard let window = NSApp.window(withWindowNumber: Int(wid)) else { return false }
        return LocalWindowTracking.isTransient(window)
    }

    private static func recheck(_ wid: CGWindowID, with sibling: CGWindowID,
                                _ input: @escaping () -> ReducerInput) {
        guard let subject = ObservedWindow(wid), let peer = ObservedWindow(sibling) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + TabRecheck.interval) {
            guard subject.isCurrent, peer.isCurrent else { return }
            TrackedWindowStateBridge.dispatch(input())
        }
    }

    static func armHoldReleaseCheck(_ wid: CGWindowID, attempt: Int) {
        guard let subject = ObservedWindow(wid) else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + TabRecheck.interval) {
            guard subject.isCurrent, Windows.windowsHeldVisibleForTab.contains(wid) else { return }
            TrackedWindowStateBridge.dispatch(.holdReleaseCheck(wid: wid, attempt: attempt))
        }
    }

    static func armDragOutCheck(_ wid: CGWindowID, previousRepWid: CGWindowID, attempt: Int) {
        recheck(wid, with: previousRepWid) {
            .dragOutCheck(wid: wid, previousRepWid: previousRepWid, attempt: attempt,
                          attendedWid: AttentionEngine.currentUserContext.wid)
        }
    }

    static func armStandaloneTabCheck(_ wid: CGWindowID, siblingWid: CGWindowID, phase: StandaloneTabCheck) {
        recheck(wid, with: siblingWid) {
            .standaloneTabCheck(wid: wid, siblingWid: siblingWid, phase: phase)
        }
    }

    static func requeryLater(_ wids: [CGWindowID], after delay: TimeInterval = TabRecheck.interval) {
        let observed = wids.compactMap { ObservedWindow($0) }
        guard !observed.isEmpty else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            let current = observed.compactMap { $0.isCurrent ? $0.wid : nil }
            if !current.isEmpty { Applications.updateWindowStatesViaWindowServer(current) }
        }
    }

    static func readFocusedWindowOnActivation(_ pid: pid_t, retryWhile: (() -> Bool)? = nil) {
        guard let app = Applications.tracked(pid) else {
            return TrackedWindowStateBridge.dispatch(.axFocusedWindowReadFailed(pid: pid))
        }
        let process = app.process
        let deliver: (CGWindowID?) -> Void = { wid in
            guard Applications.isCurrent(process) else { return }
            if let wid, WindowNumber.isValid(wid) {
                TrackedWindowStateBridge.dispatch(.axFocusedWindowRead(pid: pid, wid: wid, viaActivationRead: true))
            } else {
                TrackedWindowStateBridge.dispatch(.axFocusedWindowReadFailed(pid: pid))
            }
        }
        if pid == getpid() {
            DispatchQueue.main.async { deliver(NativeAppWindows.source.focusedWid()) }
            return
        }
        func finish(_ wid: CGWindowID?) { DispatchQueue.main.async { deliver(wid) } }
        let retry = retryWhile.map(AXCallScheduler.Retry.whileNeeded) ?? .never
        AXCallScheduler.shared.schedule(key: .activationFocus, pid: pid, retry: retry, onGiveUp: { finish(nil) }) {
            do {
                finish(try focusedWindowID(pid))
            } catch AxError.appUnresponsive {
                throw AxError.appUnresponsive
            } catch {
                finish(nil)
                throw AxError.noAnswer
            }
        }
    }

    // Switching within an app emits no activation and can fail silently (#6055).
    static func readFocusedWindowAfterFocusing(_ generation: FocusGeneration, attempt: Int = 0) {
        let process = generation.target.process
        guard FocusIntents.shared.mayProceed(generation), Applications.isCurrent(process) else { return }
        let pid = process.pid
        if pid == getpid() {
            guard FocusIntents.shared.heardBack(pid: pid, for: generation) else { return }
            if let wid = NativeAppWindows.source.focusedWid() {
                TrackedWindowStateBridge.dispatch(.axFocusedWindowRead(pid: pid, wid: wid, viaActivationRead: false),
                    confirming: generation)
            }
            return
        }
        let previousFront = Applications.frontmostPid
        AXCallScheduler.shared.schedule(key: .postFocus, pid: pid) {
            let focused = try FocusIntentPolicy.focusedWindowAnswer { try focusedWindowElement(pid) }
            let wid = focused.flatMap { try? $0.cgWindowId() }
            let becameFront = wid != nil && previousFront != pid && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            DispatchQueue.main.async {
                guard Applications.isCurrent(process), FocusIntents.shared.mayProceed(generation),
                      !readAgainIfTooEarly(pid, wid, generation, attempt) else { return }
                // Workspace can announce the activation after the app has confirmed its window and
                // the next shortcut has arrived (SP-09). Apply the observed pair in the same turn.
                if becameFront { confirmActivation(pid, replacing: previousFront) }
                guard FocusIntents.shared.heardBack(pid: pid, for: generation) else { return }
                if let wid {
                    TrackedWindowStateBridge.dispatch(.axFocusedWindowRead(pid: pid, wid: wid, viaActivationRead: false),
                        confirming: generation)
                }
            }
        }
    }

    static func focusedWindowID(_ pid: pid_t) throws -> CGWindowID? {
        guard let focused = try focusedWindowElement(pid) else { return nil }
        AXUIElementSetMessagingTimeout(focused, 0.25)
        return try focused.cgWindowId()
    }

    private static func focusedWindowElement(_ pid: pid_t) throws -> AXUIElement? {
        guard let appAx = RemoteAXProcess(pid)?.application else { throw AxError.noAnswer }
        AXUIElementSetMessagingTimeout(appAx, 0.25)
        return try appAx.attributes([kAXFocusedWindowAttribute]).focusedWindow
    }

    private static func readAgainIfTooEarly(_ pid: pid_t, _ wid: CGWindowID?, _ generation: FocusGeneration, _ attempt: Int) -> Bool {
        guard FocusIntents.shared.answeredTooEarly(pid: pid, wid: wid, attempt: attempt) else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + FocusIntentPolicy.earlyAnswerRereadDelay) {
            readFocusedWindowAfterFocusing(generation, attempt: attempt + 1)
        }
        return true
    }

    // One Space transition can generate several 1329 and 1401 events.
    private static func scheduleSpaceChangeHandling() {
        spaceChangeWorkItem?.cancel()
        let work = MainQueueAction { TrackedWindowStateBridge.dispatch(.spaceChangeSettled) }
        spaceChangeWorkItem = work
        work.schedule(at: .now() + 0.25)
    }

    private static func observeApp(_ center: NotificationCenter, _ name: Notification.Name,
                                   _ action: @escaping (NSRunningApplication) -> Void) {
        center.addObserver(forName: name, object: nil, queue: nil) { note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication else { return }
            deliverOnMain { action(app) }
        }
    }

    private static func applicationVisibilityChanged(_ pid: pid_t, hidden: Bool) {
        guard let app = Applications.tracked(pid) else { return }
        Logger.debug { "appVisibility \(app.runningApplication.bundleIdentifier ?? "?") hidden=\(hidden)" }
        app.isHidden = hidden
        App.refreshOpenUiAfterExternalEvent(Windows.list.filter { $0.application.pid == pid })
    }

    private static func requestNotifications() {
        installNotifyProcs()
        let result = subscriptions.submit { list in
            guard let count = Int32(exactly: list.count) else { return false }
            return list.withUnsafeMutableBufferPointer {
                SLSRequestNotificationsForWindows(CGS_CONNECTION, $0.baseAddress, count) == .success
            }
        }
        switch result {
        case .idle, .accepted: break
        case .retry: scheduleRequestNotifications()
        case .failed: Logger.error { "WindowServer rejected the window subscription" }
        }
    }

    // Electron can destroy its AX tree on hide and return with only an order-in for the same window (#5785).
    static func subscribe(_ wid: CGWindowID) {
        guard subscriptions.subscribe(wid) else { return }
        scheduleRequestNotifications()
    }

    static func unsubscribe(_ wid: CGWindowID) {
        subscriptions.remove(wid)
    }

    static func pruneSubscriptions(_ alive: Set<CGWindowID>) {
        let dropped = subscriptions.prune(alive: alive) { Windows.byWindowId[$0] != nil }
        if dropped > 0 { Logger.debug { "pruned \(dropped) dead subscriptions" } }
    }

    private static func scheduleRequestNotifications() {
        DispatchQueue.main.async { requestNotifications() }
    }
}
