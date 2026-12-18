import Cocoa

/// The WindowServer event tap: AltTab's source of truth for window lifecycle, geometry and Space
/// membership. Those physical facts come from SkyLight's notify-proc stream — immune to a busy or AX-lying
/// app (e.g. Electron throwing away its AX tree). See `SkyLight.framework.swift` for the underlying calls and
/// `windowserver/` for the pure decision layer (routing, decode, acquisition). Per-process AX observers own
/// semantic focus and title signals; AX reads still supply discovery attributes and actions.
class WindowServerEvents {
    /// The wids opted in for per-window delivery (mandatory since Sequoia). Order in/out, focus, and the
    /// removal side of the model all depend on it: a wid absent here is one we are deaf to.
    ///
    /// Two things measured on macOS 26.5 shape everything below. Create/destroy (811/804) and the Space
    /// notifications are connection-wide, but only once the connection has opted at least one window in:
    /// with every `SLSRequestNotificationsForWindows` call skipped, not even 811 arrived. And the call
    /// REPLACES this list rather than adding to it, so the request must always carry the whole set and
    /// removing a wid from it is a real unsubscribe (see `requestNotifications` and `pruneSubscriptions`).
    ///
    /// Grown by `subscribe`, from surfaces the admission resolver considers worth semantic acquisition.
    /// Level is only a positive hint: substantial floating/presentation surfaces are subscribed too.
    private static var wsWindows = Set<CGWindowID>()
    private static var started = false
    private static let ingressLock = NSLock()
    private static var ingress = WsEventIngress()
    private static var frontCheck = FrontmostAppCheck()
    private static var frontmostObservation: NSKeyValueObservation?
    private static var ingressDrainScheduled = false
    #if DEBUG
    static var delayNextDestructionForQa: CGWindowID?
    #endif

    /// The cadence the shell re-arms the reducer's re-checks on (hold-release, drag-out). The reducer owns the
    /// attempt CAPS (`WindowEventReducer.holdReleaseMaxAttempts` / `dragOutMaxAttempts`); the wall-clock
    /// backstop is `cap × this`, so changing this silently rescales those caps — keep the two in view together.
    static let recheckInterval: TimeInterval = 0.4
    /// Space switches emit storms of transient animation/snapshot windows; ignore create/destroy briefly
    /// around a Space transition so they aren't mistaken for real windows (RE "transition noise").
    private static var spaceTransitionUntil: TimeInterval = 0
    /// Also read by the switcher's show path, which re-reads the topology while this holds — see
    /// `Windows.updatesBeforeShowing`.
    static var inSpaceTransition: Bool { ProcessInfo.processInfo.systemUptime < spaceTransitionUntil }
    /// debounces the 1329/1401 Space-change burst into one settled handler (replaces SpacesEvents)
    private static var spaceChangeWorkItem: DispatchWorkItem?

    private static var installed = false
    private static var guideWindows = Set<CGWindowID>()

    static func watchPermissionGuide(_ windows: Set<CGWindowID>) {
        guard guideWindows != windows else { return }
        guideWindows = windows
        installNotifyProcs()
        scheduleRequestNotifications()
    }

    private static func installNotifyProcs() {
        guard !installed else { return }
        installed = true
        // Register our notify procs on the (AppKit-shared) main connection. The per-window opt-in is NOT seeded
        // here: `SLSGetOnScreenWindowList` sees only the current Space's on-screen windows, which is a subset
        // of what the inventory sweep enumerates a beat later and misses exactly the windows this opt-in is
        // for (hidden ones that come back). `subscribe` owns the set; see it for why the sweep feeds it.
        // We deliberately DO NOT call `SLSConnectionDispatchNotificationsToMainQueueIfNotMainThread`: on the
        // shared connection it overrode AppKit's own coordinated-notification routing, so AppKit's
        // `activeSpaceChanged:` / appearance handlers started firing inline on the `_NSEventThread` (whichever
        // thread snarfs the datagram), crashing on their main-thread-only AppKit work. Our `notifyProc` hops to
        // main itself, so we don't need that call — letting AppKit keep its main-thread delivery.
        for n in WsEventRouting.Notification.allCases {
            SLSRegisterConnectionNotifyProc(CGS_CONNECTION, notifyProc, n.rawValue, nil)
        }
        Logger.info { "WindowServerEvents: tap installed on cid \(CGS_CONNECTION)" }
    }

    static func observe() {
        guard !started else { return }
        started = true
        installNotifyProcs()
        // app activation + hidden state have no WindowServer equivalent (they're AppKit concepts) — NSWorkspace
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
        center.addObserver(forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: .main) { note in
            if let app = runningApp(note), let pid = Applications.knownPid(app) {
                frontCheck.cancel()
                Applications.frontmostPid = pid
                let frontmostApp = Applications.findOrCreate(pid)
                TrackedWindowStateBridge.dispatch(.appActivated(pid: pid, now: ProcessInfo.processInfo.systemUptime))
                App.frontmostAppConfirmed()
                if let frontmostApp {
                    _ = frontmostApp.addWindowlessWindowIfNeeded()
                    App.checkIfShortcutsShouldBeDisabled(frontmostApp.focusedWindow, frontmostApp)
                }
                // An app the user just went to is worth one more subscription attempt if its earlier ones
                // were refused: it is demonstrably alive and it is the app whose semantics matter next.
                AxObserverRegistry.shared.recover(pid, .processBecameFrontmost)
            }
        }
        center.addObserver(forName: NSWorkspace.didHideApplicationNotification, object: nil, queue: .main) { note in
            if let app = runningApp(note), let pid = Applications.knownPid(app) { applicationVisibilityChanged(pid, hidden: true) }
        }
        center.addObserver(forName: NSWorkspace.didUnhideApplicationNotification, object: nil, queue: .main) { note in
            if let app = runningApp(note), let pid = Applications.knownPid(app) { applicationVisibilityChanged(pid, hidden: false) }
        }
    }

    /// Non-capturing C callback. The WindowServer calls it on whichever thread snarfs the datagram (often the
    /// `_NSEventThread`, since we don't route this connection's notifications to the main queue — that broke
    /// AppKit's own coordinated handlers). The payload pointer is only valid for this call, so extract the
    /// integers synchronously, then hop to main ourselves before touching the model.
    private static let notifyProc: CGSConnectionNotifyProc = { event, data, len, _, _ in
        // Stamp the ARRIVAL, not the processing: the hop to main can queue behind our own work (a show, a
        // capture), which stretches the apparent gap between two events the WindowServer emitted in the same
        // instant. Every timing decision downstream — above all how long an activation's raise burst is
        // considered in flight — is only as good as this stamp.
        let at = ProcessInfo.processInfo.systemUptime
        var w0: UInt32 = 0, w8: UInt32 = 0
        var s0: UInt64 = 0
        if let d = data, len >= 4 { memcpy(&w0, d, 4) }
        if let d = data, len >= 8 { memcpy(&s0, d, 8) }
        if let d = data, len >= 12 { memcpy(&w8, d.advanced(by: 8), 4) }
        guard let notification = WsEventRouting.notification(event) else { return }
        enqueue(WsEventIngress.Event(notification: notification, w0: w0, space: s0, widInSpace: w8, at: at))
    }

    /// Serialize every callback through one ordered buffer. A resize drag can emit faster than main can
    /// snapshot and reduce the model; one queued GCD block per notification then turns a finite drag into a
    /// long tail of stale work. The pure buffer keeps the latest geometry report per wid and segment while
    /// semantic edges split segments, so nothing capable of changing focus/lifecycle/order is crossed.
    private static func enqueue(_ event: WsEventIngress.Event) {
        ingressLock.lock()
        ingress.append(event)
        let shouldSchedule = !ingressDrainScheduled
        ingressDrainScheduled = true
        ingressLock.unlock()
        if shouldSchedule { DispatchQueue.main.async { drainIngress() } }
    }

    private static func drainIngress() {
        dispatchPrecondition(condition: .onQueue(.main))
        ingressLock.lock()
        let batch = ingress.drain()
        ingressDrainScheduled = false
        ingressLock.unlock()
        if !guideWindows.isEmpty, batch.events.contains(where: {
            guideWindows.contains($0.w0) || $0.notification == .windowCreated || $0.notification == .windowOrderedIn
        }) { PermissionGuide.refreshActive() }
        guard started else { return }
        if batch.coalescedGeometryEvents > 0 {
            Logger.debug { "coalesced \(batch.coalescedGeometryEvents) WindowServer geometry events" }
        }
        for event in batch.events {
            handle(event.notification, event.w0, event.space, event.widInSpace, event.at)
        }
    }

    /// The four window-lifecycle cases each tell `MissionControl` to take a look: the overlay that says a
    /// gesture is up is created, ordered in, ordered out and destroyed like any other surface, and that is
    /// the only announcement left on macOS 27 (see `MissionControl`). The look is coalesced there, so every
    /// other app's window doing the same thing costs one throttled window-list read.
    private static func handle(_ n: WsEventRouting.Notification, _ w0: UInt32, _ space: UInt64, _ widInSpace: UInt32,
                              _ at: TimeInterval) {
        #if DEBUG
        if n == .windowDestroyed, delayNextDestructionForQa == w0 {
            delayNextDestructionForQa = nil
            // P-11 exercises a silent close while the real destruction notice is still outstanding.
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { handle(n, w0, space, widInSpace, at) }
            return
        }
        #endif
        switch n {
        case .activeSpaceChanged, .spaceCurrentChanged:
            // The same clock that mutes the transition's window storm also names the burst's LEADING edge:
            // "not already in a transition" is the first 1329/1401 of this switch. That edge gets the cheap
            // half of the reaction (`WindowEventReducer.spaceTransitionStarted`); `route` below debounces
            // the expensive half to the trailing edge, as it always has.
            let isLeadingEdge = !inSpaceTransition
            spaceTransitionUntil = ProcessInfo.processInfo.systemUptime + 0.5
            if isLeadingEdge { TrackedWindowStateBridge.dispatch(.spaceTransitionStarted) }
        case .windowCreated:
            // Creation bookkeeping lives in the reducer (`.windowCreated`). Window numbers are unique for
            // the login session, so this event must not discard facts already learned for the same surface.
            // Discovery subscribes after it has read the level.
            missionControlSurfaceChanged(w0)
        case .windowDestroyed:
            missionControlSurfaceChanged(w0)
            unsubscribe(w0)
            WindowSurfaceInventory.remove(w0)
        case .windowOrderedIn:
            if let window = LocalWindowTracking.localWindow(w0, pid: WindowSurfaceInventory.raw(w0)?.pid) {
                NativeAppWindows.source.orderedIn(window)
            }
            // Our own panel's orderedIn is the true "pixels on screen" moment — it can trail the show's
            // main-thread work by ~500ms while the WindowServer settles a Space transition. Anchor the
            // key-repeat grace to it (see `SwitcherSession.panelBecameVisibleAt`).
            if let session = SwitcherSession.current, session.panelBecameVisibleAt == nil,
               let panel = TilesPanel.shared, panel.windowNumber > 0, w0 == CGWindowID(panel.windowNumber) {
                session.panelBecameVisibleAt = ProcessInfo.processInfo.systemUptime
            }
            missionControlSurfaceChanged(w0)
        case .windowOrderedOut:
            missionControlSurfaceChanged(w0)
        default:
            break
        }
        // The raw notification is NOT logged here. Every one of them routes to the reducer, which logs the
        // input plus everything it decided as a single line (`TrackedWindowStateBridge.dispatch`), so a line
        // here just doubled every event — and that duplication is what made `--logs=debug` the firehose a
        // second log channel was invented to escape. The one notification that reaches no reducer input is
        // the Space transition, which is debounced; it logs below.
        route(n, w0, space, widInSpace, at)
    }

    /// Our panels cannot be gesture overlays. Invalidating their own show/hide forces the release path
    /// to synchronously query the window list before handing back the keyboard.
    /// The panel IDs cover creation before inventory admission; unknown owners remain conservative.
    private static func missionControlSurfaceChanged(_ wid: CGWindowID) {
        guard wid != TilesPanel.windowIdSnapshot, wid != PreviewPanel.windowId,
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
        Applications.frontmostPid = pid
        TrackedWindowStateBridge.dispatch(.appActivated(pid: pid, now: ProcessInfo.processInfo.systemUptime))
        App.frontmostAppConfirmed()
    }

    /// Turn a WindowServer notification into a `ReducerInput` and dispatch it through the reducer — which owns
    /// every decision this switch used to make inline (`WindowEventReducer.reduce`). Window events key off
    /// `w0` (the wid); Space-membership events (1325/1326) key off `widInSpace`/`space` from the payload.
    /// Runs on main.
    private static func route(_ n: WsEventRouting.Notification, _ w0: CGWindowID, _ space: CGSSpaceID,
                              _ widInSpace: CGWindowID, _ now: TimeInterval) {
        switch WsEventRouting.action(for: n) {
        case .noteFocusEvent:
            checkFrontmostApp(w0)
            TrackedWindowStateBridge.dispatch(.windowFocused(wid: w0, now: now))
        case .remove:
            TrackedWindowStateBridge.dispatch(.windowDestroyed(wid: w0))
        case .updateGeometry, .refreshVisibility:
            if n == .windowOrderedOut {
                TrackedWindowStateBridge.dispatch(.windowOrderedOut(wid: w0, inSpaceTransition: inSpaceTransition))
            } else if n == .windowOrderedIn {
                TrackedWindowStateBridge.dispatch(.windowOrderedIn(wid: w0, now: now, inSpaceTransition: inSpaceTransition))
            } else {
                TrackedWindowStateBridge.dispatch(.windowMovedOrResized(wid: w0, resized: n == .windowResized,
                    inSpaceTransition: inSpaceTransition))
            }
        case .updateSpaceMembership:
            guard !isLocalTransient(widInSpace) else { return }
            TrackedWindowStateBridge.dispatch(.spaceMembershipChanged(wid: widInSpace, spaceId: space,
                added: n == .windowAddedToSpace, now: now, inSpaceTransition: inSpaceTransition))
        case .acquireAndDiscriminate:
            guard !isLocalTransient(w0) else { return }
            TrackedWindowStateBridge.dispatch(.windowCreated(wid: w0, now: now, inSpaceTransition: inSpaceTransition))
        case .spaceTransition:
            // 1329/1401 fire during the transition (manuallyRefreshAllWindows above stays muted ~0.5s to
            // ignore the create/destroy storm). Debounce, then refresh topology + reconcile once it settles.
            // The half of that reaction a summon can't wait 250ms for already ran on the leading edge, in
            // `handle` above.
            Logger.debug { "WS \(n) space=\(space)" }
            scheduleSpaceChangeHandling()
        }
    }

    /// Joining a Space can hold a tile open for an incoming tab. Showing the switcher itself cannot.
    private static func isLocalTransient(_ wid: CGWindowID) -> Bool {
        guard let window = NSApp.window(withWindowNumber: Int(wid)) else { return false }
        return LocalWindowTracking.isTransient(window)
    }

    /// Arm the hold-release re-check (the reducer's `scheduleHoldReleaseCheck` effect): the shell owns the
    /// timer (`recheckInterval`), the reducer owns the release decision (`.holdReleaseCheck`). Re-checking rather than
    /// waiting a fixed delay is what makes the hold last exactly as long as a discovery is actually pending
    /// — a hardcoded delay expired mid-gap on a slow/busy OS and the tile vanished anyway.
    static func armHoldReleaseCheck(_ wid: CGWindowID, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + recheckInterval) {
            TrackedWindowStateBridge.dispatch(.holdReleaseCheck(wid: wid, attempt: attempt))
        }
    }

    /// Arm the drag-out re-check (the reducer's `scheduleDragOutCheck` effect), mirroring the hold-release
    /// split: shell timer, reducer verdict (`.dragOutCheck`).
    static func armDragOutCheck(_ wid: CGWindowID, previousRepWid: CGWindowID, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + recheckInterval) {
            TrackedWindowStateBridge.dispatch(.dragOutCheck(wid: wid, previousRepWid: previousRepWid,
                                                           attempt: attempt, attendedWid: AttentionEngine.currentUserContext.wid))
        }
    }

    static func requeryLater(_ wids: [CGWindowID]) {
        DispatchQueue.main.asyncAfter(deadline: .now() + recheckInterval) {
            Applications.updateWindowStatesViaWindowServer(wids)
        }
    }

    static func armStandaloneTabCheck(_ wid: CGWindowID, siblingWid: CGWindowID, attempt: Int) {
        DispatchQueue.main.asyncAfter(deadline: .now() + recheckInterval) {
            TrackedWindowStateBridge.dispatch(.standaloneTabCheck(wid: wid, siblingWid: siblingWid,
                                                                  attempt: attempt))
        }
    }

    /// A missing activation answer must release the driver's outstanding request, including when the
    /// activation named a process that was not admitted to the switcher.
    static func readFocusedWindowOnActivation(_ pid: pid_t, retryWhile: (() -> Bool)? = nil) {
        guard let app = Applications.list.first(where: { $0.pid == pid }) else {
            return TrackedWindowStateBridge.dispatch(.axFocusedWindowReadFailed(pid: pid))
        }
        let generation = app.trackingGeneration
        func deliver(_ wid: CGWindowID?) {
            guard Applications.list.contains(where: { $0.pid == pid && $0.trackingGeneration == generation }) else { return }
            if let wid, wid != 0 {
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
        var retrying = false
        AXCallScheduler.shared.schedule(key: "pid-\(pid)-activation-focus", pid: pid, focus: true, retryIfBusy: retryWhile != nil, onGiveUp: { finish(nil) }) {
            // Only a first observation can retry. Check the visit again after backoff, before asking the app.
            if retrying, let retryWhile, !DispatchQueue.main.sync(execute: retryWhile) {
                finish(nil)
                throw AxError.noAnswer
            }
            do {
                let focused = try focusedWindowElement(pid)
                if let focused { AXUIElementSetMessagingTimeout(focused, 0.25) }
                finish(try focused?.cgWindowId(pid: pid))
            } catch AxError.appUnresponsive {
                retrying = true
                throw AxError.appUnresponsive
            } catch {
                finish(nil)
                throw AxError.noAnswer
            }
        }
    }

    /// **AltTab's own switch is heard from the OS, never assumed.** Once the focus operation has run, ask the
    /// app where key focus actually landed. A switch inside the app that is already frontmost produces no
    /// activation, so for an app whose AX focus notifications never arrive this read is the only thing that
    /// says the user moved (`testTwoAltTabsIntoTheSameAppBothMoveTheOrder`). A focus that did not take reads
    /// back the window that kept focus, and the order stays true to the screen (#6055).
    static func readFocusedWindowAfterFocusing(_ pid: pid_t, _ generation: FocusGeneration, attempt: Int = 0) {
        guard FocusIntents.shared.mayProceed(generation), Applications.findOrCreate(pid) != nil else { return }
        if pid == getpid() {
            FocusIntents.shared.heardBack(pid: pid)
            if let wid = NativeAppWindows.source.focusedWid() {
                TrackedWindowStateBridge.dispatch(.axFocusedWindowRead(pid: pid, wid: wid, viaActivationRead: false))
            }
            return
        }
        let previousFront = Applications.frontmostPid
        AXCallScheduler.shared.schedule(key: "pid-\(pid)-post-focus", pid: pid, focus: true) {
            let focused = try FocusIntentPolicy.focusedWindowAnswer { try focusedWindowElement(pid) }
            let wid = focused.flatMap { try? $0.cgWindowId(pid: pid) }
            let becameFront = wid != nil && previousFront != pid && NSWorkspace.shared.frontmostApplication?.processIdentifier == pid
            DispatchQueue.main.async {
                guard FocusIntents.shared.mayProceed(generation), !readAgainIfTooEarly(pid, wid, generation, attempt) else { return }
                // Workspace can announce the activation after the app has confirmed its window and
                // the next shortcut has arrived (SP-09). Apply the observed pair in the same turn.
                if becameFront { confirmActivation(pid, replacing: previousFront) }
                FocusIntents.shared.heardBack(pid: pid)
                if let wid {
                    TrackedWindowStateBridge.dispatch(.axFocusedWindowRead(pid: pid, wid: wid, viaActivationRead: false))
                }
            }
        }
    }

    private static func focusedWindowElement(_ pid: pid_t) throws -> AXUIElement? {
        let appAx = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(appAx, 0.25)
        return try appAx.attributes([kAXFocusedWindowAttribute], pid: pid).focusedWindow
    }

    /// See `FocusIntentPolicy.answeredTooEarly`.
    private static func readAgainIfTooEarly(_ pid: pid_t, _ wid: CGWindowID?, _ generation: FocusGeneration, _ attempt: Int) -> Bool {
        guard FocusIntents.shared.answeredTooEarly(pid: pid, wid: wid, attempt: attempt) else { return false }
        DispatchQueue.main.asyncAfter(deadline: .now() + FocusIntentPolicy.earlyAnswerRereadDelay) {
            readFocusedWindowAfterFocusing(pid, generation, attempt: attempt + 1)
        }
        return true
    }

    /// 1329/1401 can fire several times during one Space transition; debounce so the topology refresh + UI
    /// reconcile run once, after it settles. The settled reaction (topology refresh + Space re-sync +
    /// fullscreen re-read + shortcut re-check + UI reconcile) is the reducer's `.spaceChangeSettled` branch.
    private static func scheduleSpaceChangeHandling() {
        spaceChangeWorkItem?.cancel()
        let work = DispatchWorkItem { TrackedWindowStateBridge.dispatch(.spaceChangeSettled) }
        spaceChangeWorkItem = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25, execute: work)
    }

    private static func runningApp(_ note: Notification) -> NSRunningApplication? {
        note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication
    }

    /// Replaces AX's kAXApplicationHidden/Shown: "hidden" is an AppKit state the WindowServer doesn't own.
    private static func applicationVisibilityChanged(_ pid: pid_t, hidden: Bool) {
        guard let app = Applications.list.first(where: { $0.pid == pid }) else { return }
        // Timestamped so a capture can place the hide/unhide against the per-window AX end it races (#6020).
        Logger.debug { "appVisibility \(app.runningApplication.bundleIdentifier ?? "?") hidden=\(hidden)" }
        app.isHidden = hidden
        App.refreshOpenUiAfterExternalEvent(Windows.list.filter { $0.application.pid == pid })
    }

    private static func requestNotifications() {
        var list = Array(wsWindows.union(guideWindows))
        // The WHOLE set goes out every time, not the delta. `SLSRequestNotificationsForWindows` REPLACES this
        // connection's watch list; it does not add to it. Sending only the new wids left exactly one window
        // watched and every previously-watched one deaf: measured live, 0 order-outs, 0 destroys and
        // 0 focus events arrived (vs 91 / 143 / 51 for the same tests with the full array), while the
        // connection-wide creates/moves kept coming, so the app looked alive and simply never removed a
        // closed window, never noticed a minimize, and never updated the MRU.
        list.withUnsafeMutableBufferPointer {
            _ = SLSRequestNotificationsForWindows(CGS_CONNECTION, $0.baseAddress, Int32($0.count))
        }
        // How many wids we can hear from at all. A window missing from the switcher with no event trail in a
        // capture is either not enumerated or not opted in; this separates the two.
        Logger.debug { "opted in to \(list.count) windows" }
    }

    /// Opt the WindowServer into per-window notifications for a wid. Called for EVERY app-level wid the
    /// inventory sweep enumerates, not only the ones we end up tracking: an app that hides its window instead
    /// of closing it (Electron: QQ, WeChat, Notion, Slack) also tears down its a11y tree, so the sweep can
    /// acquire no element and rejects the window — and if rejection also meant "unsubscribed", the re-show
    /// would be silent (it emits no `windowCreated`; the per-window events are the ONLY signal it is back) and
    /// the window stayed invisible until the next switcher-show sweep, seconds later (#5785). Subscribing is a
    /// WindowServer fact (CGS lists this wid at an app window level); being tracked is an AX one. Coalesced so
    /// a sweep sends one request.
    ///
    /// "App-level" is a precondition, not a formality: both callers gate on it (the sweep filters its
    /// enumeration, `Applications.discoverWindow` runs `WindowAdmissionResolver.shouldAcquireSemantics`
    /// first). Subscribing before that verdict is what put every menu, tooltip and Dock indicator on this
    /// connection's per-window stream.
    static func subscribe(_ wid: CGWindowID) {
        guard wsWindows.insert(wid).inserted else { return }
        scheduleRequestNotifications()
    }

    /// Drop a wid from the opt-in set. Only for a wid the OS confirmed gone: the destroy event (804), or the
    /// phantom sweep's CGS existence check. Our own model removals never unsubscribe — see `subscribe`.
    /// Dropping IS the unsubscribe, since the next request carries the set as it stands and the call
    /// replaces the watch list; SkyLight exports no explicit counterpart (re-checked with `dyld_info
    /// -exports` on macOS 26.5: no `SLSRemoveNotificationsForWindows` / `SLSStopNotificationsForWindows`).
    /// No request is sent from here: a dead window has nothing left to tell us, and the next real
    /// subscribe carries the shortened set anyway.
    static func unsubscribe(_ wid: CGWindowID) {
        wsWindows.remove(wid)
    }

    /// Drop from the dedup set every wid the WindowServer no longer lists, called with the inventory sweep's
    /// all-Space enumeration. `windowDestroyed` is not a reliable eraser (an app that retains its CGWindow
    /// closes a window without one), so without this the set is the size of the session's HISTORY rather than
    /// of its current windows.
    ///
    /// Dropping a wid here is a real unsubscribe, not just bookkeeping: the next request carries the set as
    /// it stands, and the call replaces the watch list. So the enumeration alone must NOT decide — a window
    /// it happens to miss (an inactive tab, an other-Space window CGS omits, #1324) would go silently deaf,
    /// which is the same failure the delta request caused. Anything still in the model is kept whatever the
    /// enumeration says; what's left to drop is a wid that is neither listed by the OS nor tracked by us.
    static func pruneSubscriptions(_ alive: Set<CGWindowID>) {
        let before = wsWindows.count
        let tracked = Set(Windows.list.compactMap { $0.cgWindowId })
        wsWindows.formIntersection(alive.union(tracked))
        let dropped = before - wsWindows.count
        if dropped > 0 { Logger.debug { "pruned \(dropped) dead subscriptions (\(wsWindows.count) left)" } }
    }

    private static var requestNotificationsPending = false
    /// Coalesce re-requests to once per main-runloop tick — a discovery pass appends many windows at once.
    private static func scheduleRequestNotifications() {
        guard !requestNotificationsPending else { return }
        requestNotificationsPending = true
        DispatchQueue.main.async {
            requestNotificationsPending = false
            requestNotifications()
        }
    }
}
