import Cocoa
import ApplicationServices

class Applications {
    private static var directory = ProcessDirectory<Application>() {
        didSet { invalidateStates() }
    }
    private static var states: [pid_t: ApplicationState]?

    static func invalidateStates() {
        precondition(Thread.isMainThread)
        states = nil
    }

    static var appStates: [pid_t: ApplicationState] {
        precondition(Thread.isMainThread)
        if let states { return states }
        let current = Dictionary(uniqueKeysWithValues: list.lazy.map { ($0.pid, $0.state) })
        states = current
        return current
    }

    static var list: [Application] { directory.ordered }
    static func tracked(_ pid: pid_t) -> Application? { directory[pid] }
    static func isCurrent(_ process: ProcessGeneration) -> Bool { directory.contains(process) }
    private(set) static var frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    static func observedActivation(_ event: FrontmostActivation) {
        frontmostPid = event.pid
    }
    // In 12 lifecycle and Space scenarios a 200 ms throttle suppressed 3 of 50 requests and delayed 12 by 203–210 ms. Coalesce only concurrent reads.
    static let titleThrottler = WindowThrottler(delayInMs: 200)
    static let fullRescanThrottler = Throttler(delayInMs: 1000)
    static let dockBadgeThrottler = Throttler(delayInMs: 1000)
    private final class PendingAxCreation {
        let process: ProcessGeneration
        let element: AXUIElement
        let tabGroup: TabGroupObservation
        let expiresAt = DispatchTime.now() + 2

        init(_ process: ProcessGeneration, _ element: AXUIElement, _ tabGroup: TabGroupObservation) {
            self.process = process
            self.element = element
            self.tabGroup = tabGroup
        }
    }
    private static var pendingAxCreations = [CGWindowID: PendingAxCreation]()
    final class AxEndRequest {
        let wid: CGWindowID
        let scope: AxEndScope
        let visibleSpaces: [CGSSpaceID]
        var check = AxEndCheck<AxReference>()

        init(_ wid: CGWindowID, _ window: Window) {
            self.wid = wid
            scope = Applications.endScope(wid, window)
            visibleSpaces = Spaces.visibleSpaces
        }

        var current: Window? {
            guard let window = Windows.byWindowId[wid], window.pendingAxEnd === self,
                  window.lifecycle == .axElementEnded, Applications.isCurrent(window.application.process) else { return nil }
            return window
        }
    }

    private static var inspections = ApplicationInspections<NSRunningApplication>()

    static func initialDiscovery() {
        // WindowServer can discover an app during permission setup, before the AX runloop exists.
        // Register those live generations now so their later focus changes are heard (OB-01).
        list.forEach { AxObserverRegistry.processStarted($0.process) }
        addInitialRunningApplications()
        RunningApplicationsEvents.observe()
    }

    static func addInitialRunningApplications() {
        addRunningApplications(NSWorkspace.shared.runningApplications)
    }

    static func manuallyRefreshAllWindows() {
        fullRescanThrottler.throttleOrProceed {
            syncSpacesState()
            refreshWindowsViaWindowServer()
            reviewExistingWindows()
            discardDeadPhantomWindows()
        }
    }

    // A window can close before the subscription to event 804. Slack windows can also remain live with no Space (#5791).
    static func discardDeadPhantomWindows() {
        let queried = Windows.list.compactMap { window in
            window.isPhantom ? window.cgWindowId.flatMap { ObservedWindow($0) } : nil
        }
        guard !queried.isEmpty else { return }
        CGSCallScheduler.existingWindowIds(among: queried.map(\.wid)) { alive in
            guard let alive else { return }
            let dead = queried.compactMap { query -> Window? in
                guard !alive.contains(query.wid), query.isCurrent, let window = Windows.byWindowId[query.wid],
                      window.isPhantom else { return nil }
                return window
            }
            guard !dead.isEmpty else { return }
            Logger.debug { "remove phantomSweep count=\(dead.count) \(dead.map { $0.debugId })" }
            Windows.removeWindows(dead, true)
            dead.compactMap { $0.cgWindowId }.forEach { WindowServerEvents.unsubscribe($0) }
        }
    }

    static func syncSpacesState() {
        let mainScreenUuid = Spaces.mainScreenUuid()
        let tracked = Windows.list.compactMap { $0.cgWindowId }
        let request = Spaces.beginQuery()
        CGSCallScheduler.read { reader in
            let snapshot = Spaces.query(mainScreenUuid) { reader.spacesByWindow($0) }
            let response = snapshot.map { snapshot in
                SpaceReadings(snapshot.windowToSpacesMap, tracked: tracked, read: { reader.windowSpaces($0) }) { unplaced in
                    reader.snapshot(unplaced).map { rows in
                        Set(rows.compactMap { $0.spaceTypeMask == 0 ? nil : $0.wid })
                    }
                }
            }
            DispatchQueue.main.async {
                guard let update = Spaces.applyTopology(snapshot, request: request), var readings = response else { return }
                readings.exclude(update.stale)
                Logger.debug { "spacesSync tracked=\(tracked.count) probes=\(String(describing: response?.probes)) stale=\(update.stale)" }
                TrackedWindowStateBridge.dispatch(.spacesSynced(readings, topologyChanged: update.changed))
            }
        }
    }

    static func refreshWindowsViaWindowServer() {
        // A single all-Spaces query matched the union of per-Space results.
        let allSpaceIds = Spaces.idsAndIndexes.map { $0.0 }
        guard !allSpaceIds.isEmpty else { return }
        let inventory = WindowSurfaceInventory.beginSnapshot()
        let queriedWids = Set(Windows.list.compactMap { $0.cgWindowId })
        CGSCallScheduler.read { reader in
            guard let allSpaceWids = reader.windowsInSpaces(allSpaceIds, true),
                  let visible = reader.windowsInSpaces(allSpaceIds, false),
                  let rawWindows = reader.snapshot(allSpaceWids) else {
                DispatchQueue.main.async { WindowSurfaceInventory.abandon(inventory) }
                return
            }
            let visibleWids = Set(visible)
            let allWids = Set(allSpaceWids).union(visibleWids)
            DispatchQueue.main.async {
                guard WindowSurfaceInventory.replace(rawWindows, listed: allWids, issuedAt: inventory) else {
                    Logger.debug { "windowScan drop stale inventory" }
                    return
                }
                let acceptedRawWindows = rawWindows.compactMap { WindowSurfaceInventory.raw($0.wid) }
                Windows.reevaluatePhysicalEvidence(acceptedRawWindows)
                let currentVisibility = inventory.current(visibleWids)
                let live = inventory.includingSubsequentChanges(allWids)
                for app in list {
                    app.acquisitions.listed(live, visible: currentVisibility)
                    app.discoveries.listed(live)
                }
                WindowServerEvents.pruneSubscriptions(live)
                // Locked apps on macOS 26 publish empty lists (#6021). Spending the retry budget then can hide a window permanently.
                let screenIsDark = ScreenLockEvents.isScreenLocked
                var acquisitionRequests = [(raw: WsRawWindow, app: Application, situation: UInt64)]()
                for raw in acceptedRawWindows {
                    if raw.pid == getpid() {
                        NativeAppWindows.synchronize(raw.wid)
                        continue
                    }
                    let physical = PhysicalSurface(raw)
                    guard WindowAdmissionResolver.shouldAcquireSemantics(physical) ||
                            Windows.byWindowId[raw.wid]?.admissionEvidence == .attention else { continue }
                    WindowServerEvents.subscribe(raw.wid)
                    guard let app = findOrCreate(raw.pid) else { continue }
                    // Below the normal level even a main window is ineligible. Keep observing it in case it rises.
                    guard physical.level >= WindowAdmissionResolver.normalLevel else { continue }
                    guard Windows.byWindowId[raw.wid]?.semanticSurface == nil else { continue }
                    guard !screenIsDark, app.acquisitions.shouldAttempt(raw.wid) else { continue }
                    acquisitionRequests.append((raw, app, app.acquisitions.version))
                }
                scheduleSurfaceAcquisitions(acquisitionRequests, inventory: allWids)
                if !screenIsDark {
                    let pidsAcquiringSurfaces = Set(acquisitionRequests.map { $0.raw.pid })
                    for app in list where !pidsAcquiringSurfaces.contains(app.pid) {
                        app.reconcileWindowlessApp()
                    }
                }
                TrackedWindowStateBridge.dispatch(.cgsWindowListsRead(visible: currentVisibility,
                    all: inventory.current(allWids), queried: inventory.current(queriedWids)))
            }
        }
    }

    private static func scheduleSurfaceAcquisitions(_ requests: [(raw: WsRawWindow, app: Application, situation: UInt64)],
                                                    inventory: Set<CGWindowID>) {
        let acquisition = WindowSurfaceInventory.beginAcquisitions(requests.map { $0.raw.wid })
        let lookups = requests.lazy.filter { acquisition.includes($0.raw.wid) }
        for (pid, batch) in Dictionary(grouping: lookups, by: { $0.raw.pid }) {
            guard let app = batch.first?.app else { continue }
            let rows = batch.map { $0.raw }
            AXCallScheduler.shared.schedule(key: .surfaces, context: app.debugId, pid: pid) {
                let checkTabs = rows.contains(where: WsWindowState.isMinimized)
                let matches = WindowElementAcquisition.elements(for: rows, pid: pid, inventory: checkTabs ? inventory : nil)
                let elements = matches.requested
                DispatchQueue.main.async {
                    guard isCurrent(app.process), !app.isTerminated, !ScreenLockEvents.isScreenLocked else {
                        for row in rows { WindowSurfaceInventory.finishAcquisition(row.wid, acquisition) }
                        return
                    }
                    var stillWaiting = false
                    let current = batch.filter {
                        let found = elements[$0.raw.wid] != nil
                        switch WindowSurfaceInventory.lookupResult($0.raw.wid, pid: pid, batch: acquisition, found: found) {
                        case .accept: return true
                        case .discard: return false
                        case .stillWaiting: stillWaiting = true; return false
                        }
                    }
                    guard !current.isEmpty else {
                        if stillWaiting && elements.isEmpty && matches.coverage == .partial { app.reconcileWindowlessApp() }
                        return
                    }
                    if checkTabs {
                        let candidates = matches.unlisted.filter {
                            Windows.byWindowId[$0.key] == nil && !app.acquisitions.isClosed($0.key)
                        }
                        if matches.coverage == .complete { app.publishedTabCandidates = candidates }
                        else { app.publishedTabCandidates.merge(candidates) { _, latest in latest } }
                    }
                    var requestedDescription = false
                    for request in current {
                        let wid = request.raw.wid
                        guard !app.acquisitions.isClosed(wid), Windows.byWindowId[wid]?.semanticSurface == nil else {
                            WindowSurfaceInventory.finishAcquisition(wid, acquisition)
                            continue
                        }
                        guard let element = elements[wid]?.value else {
                            // One AX traversal can take 250 ms, long enough for the app’s window set to change.
                            if app.acquisitions.failed(wid, at: request.situation, coverage: matches.coverage) == .dropUndescribedCandidate {
                                Windows.dropUndescribedAttentionAdmission(wid)
                            }
                            WindowSurfaceInventory.finishAcquisition(wid, acquisition)
                            continue
                        }
                        requestedDescription = true
                        addDiscoveredWindow(element, request.raw, request.app)
                    }
                    if !requestedDescription && !ScreenLockEvents.isScreenLocked {
                        app.reconcileWindowlessApp()
                    }
                }
            }
        }
    }

    private static func addDiscoveredWindow(_ element: AXUIElement, _ discoveredRaw: WsRawWindow, _ app: Application,
                                            origin: WindowSurfaceInventory.Origin = .surface) {
        let wid = discoveredRaw.wid
        let pid = app.pid
        guard pid != getpid(), !app.isTerminated, isCurrent(app.process), discoveredRaw.pid == pid,
              let description = WindowSurfaceInventory.beginDescription(wid, pid: pid, origin: origin) else { return }
        app.acquisitions.acquired(wid)
        app.discoveries.cancel(wid)
        let version = app.acquisitions.version
        let initial = Windows.byWindowId[wid]
        let revision = initial?.axRevision ?? 0
        let titleRevision = initial?.titleEvidence.revision ?? 0
        let previousTabRead = initial?.lastTabRead
        let abandon: () -> Void = {
            DispatchQueue.main.async { WindowSurfaceInventory.finishAcquisition(wid, description) }
        }
        AXCallScheduler.shared.scheduleWindowRead(key: .window(wid, .describe), context: app.debugId, pid: pid,
                                                  onGiveUp: abandon) { [weak app, reference = AxReference(element)] reader in
            guard let app else { return abandon() }
            let keys = [kAXTitleAttribute, kAXSubroleAttribute, kAXRoleAttribute, kAXMainAttribute]
            let a: AXAttributes
            do {
                a = try reference.value.attributes(keys)
            } catch AxError.appUnresponsive {
                DispatchQueue.main.async { WindowSurfaceInventory.retrying(description) }
                throw AxError.appUnresponsive
            } catch {
                abandon()
                throw error
            }
            let captured = a.semantic
            let tabObservation: TabGroupObservation = reference.value.tabGroupObservation()
            let raw = reader.query([discoveredRaw.wid]).first ?? discoveredRaw
            // Inactive tabs can still report their previous Space after leaving it.
            let presence: WindowDiscovery.Presence = origin == .inactiveTab ? .inactiveTab
                : .init(orderedIn: WsWindowState.isVisible(raw),
                        spaces: reader.windowSpaces(wid).map(SpaceMembershipObservation.known) ?? .unavailable)
            DispatchQueue.main.async { [weak app] in
                defer { WindowSurfaceInventory.finishAcquisition(wid, description) }
                guard WindowSurfaceInventory.isCurrent(wid, description), let app, isCurrent(app.process),
                      !app.isTerminated, raw.pid == pid, !app.acquisitions.isClosed(wid) else { return }
                let previous = Windows.byWindowId[wid]
                guard previous == nil || previous?.application === app else { return }
                if let previous, previous.axRevision != revision, previous.axUiElement != reference.value { return }
                let reading = captured.atDelivery(previous?.titleEvidence, since: titleRevision)
                let semantic = reading.applying(to: previous?.semanticSurface)
                let firstDescription = previous?.semanticSurface == nil
                let pending = consumePendingAxCreation(wid: wid, process: app.process)
                guard let (window, change) = Windows.findOrCreate(reference.value, raw, app, semantic) else {
                    TrackedWindowStateBridge.dispatch(.discoveryLanded(wid: wid, .rejected))
                    return
                }
                window.titleEvidence.record(reading.title)
                if let pending { window.rebindAxElement(pending.element) }
                let announcement = pending?.tabGroup ?? .unknown
                let latest = announcement == .unknown ? tabObservation : announcement
                let observedTabs = window.lastTabRead == previousTabRead ? latest : .unknown
                noteTabRead(window, observedTabs, version: version)
                if reading.main.isKnown { window.recordMainAttribute(semantic.isMain) }
                TrackedWindowStateBridge.dispatch(.discoveryLanded(wid: wid, .admitted(change, presence, observedTabs)))
                if change == .inserted { Windows.reseedZOrderDuringStartup() }
                // Chrome can attach its find bar after both the order-in and the first AX description (#6096).
                if firstDescription, origin == .surface, semantic.mayAttachAfterOrderIn {
                    WindowServerEvents.requeryLater([wid], after: 0.1)
                }
            }
        }
    }

    private static let windowStateReads = BatchCoalescer<CGWindowID> { wids, finish in
        readWindowStatesViaWindowServer(Array(wids), finish)
    }

    static func updateWindowStatesViaWindowServer(_ wids: [CGWindowID]) {
        var external = Set<CGWindowID>()
        for wid in wids {
            if let window = Windows.byWindowId[wid], window.trackingSource == .native {
                if let native = window.nativeWindow { NativeAppWindows.source.enqueue(native) }
            } else {
                external.insert(wid)
            }
        }
        if !external.isEmpty { windowStateReads.request(external) }
    }

    static func invalidateWindowStateReads(for input: ReducerInput) {
        windowStateReads.invalidate(for: input)
        WindowSurfaceInventory.invalidateMembership(input.invalidatedWindowStateReads)
        switch input {
        case .windowDestroyed(let wid):
            discoveryReads.cancel(wid)
            pendingAxCreations[wid] = nil
            Windows.byWindowId[wid]?.application.discoveries.cancel(wid)
            Spaces.invalidate(wid)
        case .windowCreated(let wid, _, _):
            if let pid = WindowSurfaceInventory.raw(wid)?.pid, let app = tracked(pid) {
                app.discoveries.cancel(wid)
                app.acquisitions.acquired(wid)
            }
        case .spaceMembershipChanged(let wid, _, _, _, _):
            Spaces.invalidate(wid)
        default: break
        }
    }

    static func cancelWindowStateRead(_ wid: CGWindowID) {
        windowStateReads.cancel(wid)
        Spaces.invalidate(wid)
    }

    private static func readWindowStatesViaWindowServer(_ wids: [CGWindowID], _ finish: @escaping () -> Void) {
        CGSCallScheduler.read { reader in
            let raws = reader.query(wids)
            let decoded = raws.map { ($0, $0.snapshot) }
            DispatchQueue.main.async {
                defer { finish() }
                let fresh = decoded.filter { windowStateReads.accepts($0.0.wid) && $0.0.pid != getpid() && Windows.byWindowId[$0.0.wid]?.application.pid == $0.0.pid }
                guard !fresh.isEmpty else { return }
                let rows = fresh.map { $0.0 }
                WindowSurfaceInventory.upsert(rows)
                Windows.reevaluatePhysicalEvidence(rows)
                TrackedWindowStateBridge.dispatch(.windowServerStateRead(fresh.map { $0.1 }))
            }
        }
    }

    // Finder can retain the CGWindow long after close. Its AX element generally dies within 20 ms.
    static func removeIfClosedAfterOrderOut(_ window: Window) {
        guard window.axDestroy.shouldReviewOrderOut(window.lifecycle, at: ProcessInfo.processInfo.systemUptime) else { return }
        removeIfClosed(window, trigger: .orderOut)
    }

    static func confirmClosedAfterNoAnswer(_ window: Window) {
        removeIfClosed(window, trigger: .unansweredReview)
    }

    private static func endScope(_ wid: CGWindowID, _ window: Window) -> AxEndScope {
        guard let id = TabGroups.groupId(of: wid), let group = TabGroups.table.records[id] else {
            return .window(covered: window.spaceMembershipObservation.covered(by: Spaces.visibleSpaces))
        }
        let count = window.tabGroupObservation.titles?.count ?? (window.tabCount > 1 ? window.tabCount : nil)
        let covered = group.members.contains {
            Windows.byWindowId[$0]?.spaceMembershipObservation.spaceIds?.contains(where: Spaces.visibleSpaces.contains) == true
        }
        return .tabs(id: id, members: Set(group.members), count: count,
                     tokens: Set(group.members.compactMap { TabGroups.table.tokenByWid[$0] }), covered: covered)
    }

    static func reconcileAxElementEnd(_ wid: CGWindowID) {
        guard let window = Windows.byWindowId[wid] else { return }
        let request = AxEndRequest(wid, window)
        window.pendingAxEnd = request
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak request] in
            guard let request, let current = request.current else { return }
            let pid = current.application.pid
            let isFinder = current.application.isFinder
            let scope = request.scope
            AXCallScheduler.shared.schedule(key: .window(wid, .end), pid: pid) {
                let answer = readAfterElementEnd(wid, pid, scope, isFinder: isFinder)
                DispatchQueue.main.async { receive(request, .application(answer)) }
            }
            CGSCallScheduler.existingWindowIds(among: [wid]) { ids in
                receive(request, .server(.init(wid, among: ids)))
            }
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.15) { [weak request] in
            if let request { receive(request, .timeout) }
        }
    }

    private static func readAfterElementEnd(_ wid: CGWindowID, _ pid: pid_t,
                                            _ scope: AxEndScope, isFinder: Bool) -> AxEndCheck<AxReference>.Publication {
        guard !ScreenLockEvents.isScreenLocked, let remote = RemoteAXProcess(pid),
              let batch = try? remote.application.attributes(PublishedWindows.attributes) else { return .unknown }
        var reads = AxReadBatch()
        let result = scope.read(wid, windows: batch.windows, focused: batch.focusedRead, main: batch.mainRead,
            id: { element in reads.read { try element.publishedWindowID(isFinder: isFinder) } ?? .unknown },
            tabBar: { $0.tabGroupObservation() }, reference: AxReference.init)
        return ScreenLockEvents.isScreenLocked ? .unknown : result
    }

    private static func receive(_ request: AxEndRequest, _ input: AxEndCheck<AxReference>.Input) {
        guard let window = request.current else { return }
        let wid = request.wid
        let trust = !window.isHidden && !ScreenLockEvents.isScreenLocked && request.visibleSpaces == Spaces.visibleSpaces
            && request.scope == endScope(wid, window)
        guard let resolution = request.check.receive(input, trustOmissions: trust) else { return }
        window.pendingAxEnd = nil
        let verdict: AxElementEndVerdict
        let outcome = resolution.outcome
        switch outcome {
        case .present: verdict = .replacementFound
        case .unknown: verdict = .inconclusive
        case .absent:
            window.application.acquisitions.confirmedClose(wid)
            verdict = .confirmedClosed
        }
        Logger.debug { "axEnd #\(wid) verdict=\(verdict) \(resolution.evidence) scope=\(request.scope)" }
        TrackedWindowStateBridge.dispatch(.axElementReconciled(wid: wid, verdict: verdict))
        guard Windows.byWindowId[wid] === window else { return }
        if case .present(let fresh) = outcome {
            window.rebindAxElement(fresh.value)
        } else if let trigger = resolution.followUp {
            removeIfClosed(window, trigger: trigger)
        }
    }

    private static func removeIfClosed(_ window: Window, trigger: AxEndCheck<AxReference>.Review) {
        if let end = window.pendingAxEnd {
            end.check.deferReview(trigger)
            return
        }
        let lifecycle = window.lifecycle
        guard lifecycle.acceptsLivenessCheck, let axWindow = window.axUiElement, let wid = window.cgWindowId else { return }
        let pid = window.application.pid
        let revision = window.axRevision
        let isFinder = window.application.isFinder
        let scope = endScope(wid, window)
        let visible = Spaces.visibleSpaces
        AXCallScheduler.shared.schedule(key: .window(wid, .liveness), pid: pid) { [weak window, reference = AxReference(axWindow)] in
            let result = reference.value.liveness()
            if result == .cannotComplete { throw AxError.appUnresponsive }
            guard result == .invalidUIElement else { return }
            let answer = readAfterElementEnd(wid, pid, scope, isFinder: isFinder)
            if case .unknown = answer { throw AxError.appUnresponsive }
            DispatchQueue.main.async {
                guard let window, Windows.byWindowId[wid] === window, window.axRevision == revision,
                      isCurrent(window.application.process) else { return }
                guard window.lifecycle == lifecycle else {
                    window.pendingAxEnd?.check.deferReview(trigger)
                    return
                }
                if case .replacement(let fresh) = answer {
                    window.rebindAxElement(fresh.value)
                    return
                }
                guard !window.isHidden, !ScreenLockEvents.isScreenLocked, visible == Spaces.visibleSpaces,
                      scope == endScope(wid, window), answer.confirmsOmission else { return }
                window.application.acquisitions.confirmedClose(wid)
                Logger.debug { "liveness #\(wid) verdict=DEAD | liveness removal #\(wid) source=\(trigger.rawValue)" }
                TrackedWindowStateBridge.dispatch(.livenessConfirmedDead(wid: wid))
            }
        }
    }

    static func applyObservedWindowCreated(wid: CGWindowID, pid: pid_t, element: AXUIElement,
                                           tabGroup: TabGroupObservation) {
        guard let window = Windows.byWindowId[wid] else {
            // WindowServer can omit 811 for a retained window or a background tab being selected for the first time.
            guard let process = tracked(pid)?.process else { return }
            let request = PendingAxCreation(process, element, tabGroup)
            pendingAxCreations[wid] = request
            DispatchQueue.main.asyncAfter(deadline: request.expiresAt) { [weak request] in
                guard let request, pendingAxCreations[wid] === request else { return }
                pendingAxCreations[wid] = nil
            }
            return discoverWindow(wid)
        }
        guard window.application.pid == pid else { return }
        window.rebindAxElement(element)
        applyObservedTabGroup(wid: wid, pid: pid, observation: tabGroup, source: "axCreated")
    }

    // AX events can supply off-Space elements omitted by AXWindows. Chrome’s AXStaticText also reports the containing window’s ID, so the role check protects subsequent actions.
    static func applyObservedElement(wid: CGWindowID, pid: pid_t, element: AXUIElement, source: String) {
        guard pid != getpid(), let window = Windows.byWindowId[wid], window.application.pid == pid,
              window.axUiElement == nil else { return }
        AXCallScheduler.shared.schedule(key: .window(wid, .adopt), context: window.application.debugId, pid: pid) { [weak window, reference = AxReference(element), process = window.application.process] in
            let role = try reference.value.attributes([kAXRoleAttribute]).role
            guard BruteForceWindowMatch.isTargetWindowRoot(candidateWid: wid, candidateRole: role,
                targetWid: wid) else { return }
            process.deliver { [weak window] in
                guard let window, Windows.byWindowId[wid] === window, window.axUiElement == nil else { return }
                Logger.debug { "axAdopt #\(wid) pid=\(pid) src=\(source)" }
                window.rebindAxElement(reference.value)
            }
        }
    }

    private static func consumePendingAxCreation(wid: CGWindowID, process: ProcessGeneration) -> PendingAxCreation? {
        guard let pending = pendingAxCreations.removeValue(forKey: wid), pending.process == process,
              pending.expiresAt > .now() else { return nil }
        return pending
    }

    // Native tabs share the same AXTabGroup identity as each takes its turn in front.
    static func applyObservedTabGroup(wid: CGWindowID, pid: pid_t, observation: TabGroupObservation,
                                      source: String) {
        guard let window = Windows.byWindowId[wid], window.application.pid == pid else { return }
        noteTabRead(window, observation, version: window.application.acquisitions.version)
        Logger.debug { "axTabGroup #\(wid) src=\(source) observation=\(observation)" }
        TrackedWindowStateBridge.dispatch(.titleAndTabsRead(wid: wid, tabGroup: observation,
            reconcileTabs: true, changedSoFar: false))
    }

    private static let discoveryReads = BatchCoalescer<CGWindowID> { wids, finish in
        readDiscoveredWindows(wids, finish)
    }

    private static func readDiscoveredWindows(_ wids: Set<CGWindowID>, _ finish: @escaping () -> Void) {
        CGSCallScheduler.read { reader in
            let roots = Dictionary(reader.query(Array(wids)).map { ($0.wid, $0) }, uniquingKeysWith: { first, _ in first })
            let chains = wids.map { wid in
                (wid, WindowParentChain.resolve(wid) { wids.contains($0) ? roots[$0] : reader.query([$0]).first })
            }
            DispatchQueue.main.async {
                defer { finish() }
                var requests = [pid_t: Set<CGWindowID>]()
                for (wid, chain) in chains {
                    guard discoveryReads.accepts(wid), let row = applyDiscoveredChain(wid, chain) else { continue }
                    requests[row.pid, default: []].insert(row.wid)
                }
                for (pid, ids) in requests { findOrCreate(pid)?.discoveries.request(ids) }
            }
        }
    }

    static func discoverWindow(_ wid: CGWindowID) {
        guard !LocalWindowTracking.isAuxiliary(wid, pid: WindowSurfaceInventory.raw(wid)?.pid) else { return }
        discoveryReads.request([wid])
    }

    private static func applyDiscoveredChain(_ wid: CGWindowID, _ chain: WindowParentChain.Resolution) -> WsRawWindow? {
        guard let raw = chain.rows.last else { return nil }
        WindowSurfaceInventory.upsert(chain.rows)
        guard !chain.rows.contains(where: LocalWindowTracking.isAuxiliary) else { return nil }
        if raw.pid == getpid() {
            NativeAppWindows.synchronize(raw.wid)
            return nil
        }
        for parent in chain.rows.dropFirst() { WindowServerEvents.subscribe(parent.wid) }
        if chain.stop != .root {
            Logger.warning { "stopped WindowServer parent chain for #\(wid) at #\(raw.wid): \(chain.stop)" }
        }
        guard WindowAdmissionResolver.shouldAcquireSemantics(PhysicalSurface(raw)) ||
                Windows.byWindowId[raw.wid]?.admissionEvidence == .attention else { return nil }
        // On macOS 26.5 filtering before subscription delayed it by 7.2 ms median, 12.7 ms p99. Subscribing at 811 gave identical first-event coverage across 25 rapid create/close cycles.
        WindowServerEvents.subscribe(raw.wid)
        // An AX notification may have supplied just a role. That alone does not establish eligibility.
        return Windows.byWindowId[raw.wid]?.semanticSurface == nil ? raw : nil
    }

    static func acquireDiscoveredWindows(_ app: Application, _ attempts: [WindowDiscoveryQueue.Attempt],
                                         _ finish: @escaping () -> Void) {
        let process = app.process
        let pid = app.pid
        guard isCurrent(process), !app.isTerminated else { return finish() }
        let requested = Set(attempts.map(\.wid))
        let retry = AXCallScheduler.Retry.whileNeeded { [weak app] in
            guard let app, isCurrent(process), !app.isTerminated else { return false }
            return attempts.contains { app.discoveries.isCurrent($0) }
        }
        AXCallScheduler.shared.schedule(key: .discoveries, context: app.debugId, pid: pid, retry: retry, onGiveUp: {
            DispatchQueue.main.async {
                if let app = tracked(pid), app.process == process { app.discoveries.abandon(attempts) }
                finish()
            }
        }) {
            var batch = AxReadBatch()
            let elements = WindowElementAcquisition.published(requested, pid: pid, batch: &batch).requested
            if batch.timedOut && elements.isEmpty { throw AxError.appUnresponsive }
            DispatchQueue.main.async {
                defer { finish() }
                guard let app = tracked(pid), app.process == process, !app.isTerminated else { return }
                for attempt in attempts where app.discoveries.isCurrent(attempt) {
                    let wid = attempt.wid
                    guard let raw = WindowSurfaceInventory.raw(wid), raw.pid == pid,
                          Windows.byWindowId[wid]?.semanticSurface == nil else {
                        app.discoveries.cancel(wid)
                        continue
                    }
                    if let element = elements[wid] {
                        addDiscoveredWindow(element.value, raw, app)
                    } else if let retry = app.discoveries.failed(attempt) {
                        DispatchQueue.main.asyncAfter(deadline: .now() + retry.delay) {
                            guard isCurrent(process), tracked(pid)?.discoveries.isCurrent(retry) == true,
                                  WindowSurfaceInventory.raw(wid)?.pid == pid else { return }
                            discoverWindow(wid)
                        }
                    }
                }
            }
        }
    }

    static func discoverInactiveTabs(_ requesterWid: CGWindowID) {
        guard let window = Windows.byWindowId[requesterWid] else { return }
        window.inactiveTabScan.throttle.throttleOrProceed { [weak window] in
            guard let window, Windows.byWindowId[requesterWid] === window, !window.untrackedTabTitles.isEmpty else { return }
            let app = window.application
            if app.inactiveTabScans.offer(requesterWid) { drainInactiveTabScans(app) }
        }
    }

    private static func drainInactiveTabScans(_ app: Application) {
        while isCurrent(app.process), !app.isTerminated {
            switch app.inactiveTabScans.next(nowMs: CACurrentMediaTime() * 1000) {
                case .idle: return
                case .awaitBar(let token):
                    DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(InactiveTabScanPolicy.probeRecoveryMs)) { [weak app] in
                        guard let app, app.inactiveTabScans.resumeAfterBarTimeout(token) else { return }
                        drainInactiveTabScans(app)
                    }
                    return
                case .wait(let seconds):
                    DispatchQueue.main.asyncAfter(deadline: .now() + seconds) { [weak app] in
                        if let app { drainInactiveTabScans(app) }
                    }
                    return
                case .scan(let requesterWid, let budgetMs):
                    guard let window = Windows.byWindowId[requesterWid], window.application === app, !window.isTabbed,
                          !window.untrackedTabTitles.isEmpty,
                      let target = TabScanTarget(requesterWid, in: Windows.byWindowId, observation: window.tabGroupObservation) else { continue }
                    // Snapshot when the request actually runs. A throttled tail may be three seconds old.
                    let situation = InactiveTabScanHistory.Situation(window.untrackedTabTitles, app.acquisitions.version)
                    guard let slice = window.inactiveTabScan.history.next(for: situation, availableMs: budgetMs,
                        tabGroup: window.tabGroupObservation.token, probeNearBar: app.inactiveTabScans.isFinder, lowestKnownId:
                        Windows.list.lazy.filter { $0.application === app }.compactMap { $0.axUiElement?.id() }.min()) else { continue }
                    scanInactiveTabs(app, requesterWid, window, situation, slice, target)
                    return
            }
        }
    }

    private typealias TabFrames = (requester: CGRect?, others: [(wid: CGWindowID, frame: CGRect)])

    // An untracked sibling may already be visible. A tab that merged may still have its own surface row.
    private static func tabFrames(_ rows: [WsRawWindow], _ pid: pid_t, _ requesterWid: CGWindowID, _ requester: WsRawWindow?) -> TabFrames {
        (requester?.bounds, rows.compactMap { row in
            guard row.pid == pid, row.wid != requesterWid, WsWindowState.isVisible(row) else { return nil }
            return (row.wid, row.bounds)
        })
    }

    private static func scanInactiveTabs(_ app: Application, _ requesterWid: CGWindowID, _ window: Window,
                                         _ situation: InactiveTabScanHistory.Situation, _ slice: InactiveTabScanHistory.Slice,
                                         _ target: TabScanTarget<Window>) {
        let pid = app.pid
        let start = slice.start
        let budgetMs = slice.budgetMs
        let batchMatches = app.inactiveTabScans.isFinder
        let tracked = app.inactiveTabScans.trackedIncludingStaged(Set(Windows.byWindowId.keys))
        let published = window.isMinimized ? app.publishedTabCandidates : [:]
        let cached = WindowSurfaceInventory.visibleSurfaces(pid: pid).map { rows in
            tabFrames(rows, pid, requesterWid, WindowSurfaceInventory.raw(requesterWid))
        }
        AXCallScheduler.shared.scheduleWindowRead(key: .inactiveTabs, context: app.debugId, pid: pid) { [weak app, weak window] reader in
            guard let app else { return }
            let timer = LightweightTimer()
            let frames = cached ?? {
                let rows = reader.query(CGWindow.windows(.optionOnScreenOnly).compactMap { $0.id() })
                return tabFrames(rows, pid, requesterWid, rows.first { $0.wid == requesterWid })
            }()
            Logger.debug { "inactive-tab scan pid:\(pid) from=\(start) requester=#\(requesterWid)@\(String(describing: frames.requester?.origin)) others=\(frames.others.map { "#\($0.wid)@\($0.frame.origin)" })" }
            var matches = [(AxReference, WsRawWindow, String)]()
            let result = AXUIElement.discoverInactiveTabs(pid, reader: &reader, published: published, excluding: tracked, titles: situation.titles, from: start,
                                                          preferred: slice.preferred, budgetMs: budgetMs - timer.elapsedMilliseconds) { raw, element, title in
                let wid = raw.wid
                guard raw.pid == pid, !WsWindowState.isVisible(raw),
                      BruteForceWindowMatch.isPlausibleInactiveTab(candidateWid: wid, candidate: raw.bounds,
                          requester: frames.requester, otherWindowsOfApp: frames.others) else { return false }
                let source = published[wid] == nil ? "brute-force" : "AXWindows"
                Logger.debug { "discovered inactive tab via \(source): wid:\(wid) '\(title)' at \(raw.bounds.origin) for #\(requesterWid)" }
                matches.append((AxReference(element), raw, title))
                return true
            }
            let elapsed = timer.elapsedMilliseconds
            if result.adopted == 0 {
                Logger.debug { "inactive-tab scan for #\(requesterWid) found nothing in ids \(start)..<\(result.nextId) in \(Int(elapsed))ms" }
            }
            // Acquiring attributes and reading the tab bar compete with ongoing probes in Finder.
            DispatchQueue.main.async { [weak app, weak window, matches] in
                guard let app, isCurrent(app.process), !app.isTerminated else { return }
                app.inactiveTabScans.spent(elapsed)
                defer { drainInactiveTabScans(app) }
                guard let window, target.isCurrent(in: Windows.byWindowId, observation: window.tabGroupObservation) else { return }
                window.inactiveTabScan.history.record(situation, adopted: result.adopted, sweptTo: result.nextId,
                    budgetMs: budgetMs, fallbackAfterMiss: slice.resumeAfterMiss, tabGroup: target.token)
                if slice.resumeAfterMiss != nil && result.adopted < situation.titles.count {
                    app.inactiveTabScans.retryAfterProbes(requesterWid)
                }
                guard !matches.isEmpty else { return }
                var missing = MissingTabTitles(window.untrackedTabTitles)
                for (element, raw, title) in matches {
                    let wid = raw.wid
                    if missing.consider(title, adopt: {
                        guard Windows.byWindowId[wid] == nil else { return false }
                        let acquire = { [weak app, weak window] in
                            guard let app, let window, Windows.byWindowId[wid] == nil,
                                  target.isCurrent(in: Windows.byWindowId, observation: window.tabGroupObservation) else { return }
                            if let original = published[wid], app.publishedTabCandidates[wid] == original {
                                app.publishedTabCandidates[wid] = nil
                            }
                            addDiscoveredWindow(element.value, raw, app, origin: .inactiveTab)
                        }
                        if batchMatches { app.inactiveTabScans.stage(wid, acquire: acquire) }
                        else { acquire() }
                        return true
                    }) { break }
                }
                if batchMatches, missing.adopted > 0 {
                    for other in frames.others where other.frame == frames.requester && Windows.byWindowId[other.wid]?.tabGroupObservation.titles == nil {
                        app.inactiveTabScans.expectBar(other.wid)
                    }
                }
            }
        }
    }

    // Web apps can rename all their windows without posting AXTitleChanged. Read those names
    // together after the first frame, independently of tab scans and slow AX replies.
    static func refreshWindowServerTitles(_ opening: SwitcherSession.Opening) {
        guard let permit = ScreenRecordingPermission.permit, !ScreenLockEvents.isScreenLocked else { return }
        var pending = [CGWindowID: (owner: ObservedWindow, revision: UInt64)]()
        for window in Windows.list where window.shouldShowTheUser && window.titleEvidence.needsServerTitle {
            guard let wid = window.cgWindowId, window.axUiElement != nil, let owner = ObservedWindow(wid) else { continue }
            pending[wid] = (owner, window.titleEvidence.revision)
        }
        guard !pending.isEmpty else { return }
        CGSCallScheduler.read { [weak opening, pending] reader in
            guard permit == ScreenRecordingPermission.permit, let rows = reader.snapshot(Array(pending.keys)) else { return }
            DispatchQueue.main.async { [weak opening] in
                guard let opening, opening.session != nil, opening.isPresented,
                      permit == ScreenRecordingPermission.permit, !ScreenLockEvents.isScreenLocked else { return }
                var changed = false
                for row in rows {
                    guard let query = pending[row.wid], query.owner.isCurrent, let window = Windows.byWindowId[row.wid],
                          window.application.pid == row.pid, isCurrent(window.application.process), window.lifecycle == .alive,
                          let current = window.semanticSurface,
                          let name = window.titleEvidence.serverTitle(row.title, since: query.revision),
                          name != window.title else { continue }
                    let semantic = SemanticSurface(title: name, subrole: current.subrole, role: current.role, isMain: current.isMain)
                    guard Windows.reevaluateAdmission(window, semantic) else { continue }
                    if window.commitTitle(name) { changed = true }
                }
                if changed { App.refreshOpenUiAfterExternalEvent([]) }
            }
        }
    }

    static func refreshWindowTitleAndTabs(_ axWindow: AXUIElement, _ wid: CGWindowID, _ app: Application, _ reconcileTabs: Bool = true) {
        guard app.pid != getpid(), let requested = Windows.byWindowId[wid], requested.application === app else { return }
        guard reconcileTabs || !requested.titleEvidence.coveredByPush(AxObserverRegistry.deliversTitles(app.process)) else { return }
        let appWindowSetVersionAtRead = app.acquisitions.version
        let previousRead = requested.lastTabRead
        // A single event in the departure batch can start the read for all of them.
        let mayMerge = reconcileTabs && requested.tabCount == 0
            && !TrackedWindowStateBridge.carried.standaloneSpaceDepartures.isEmpty
        let requestedAt = mayMerge ? ProcessInfo.processInfo.systemUptime : nil
        let titleRevision = requested.titleEvidence.revision
        let serverRevision = requested.titleEvidence.serverRevision
        AXCallScheduler.shared.schedule(key: .window(wid, .titleAndTabs), context: app.debugId, pid: app.pid) { [weak app, weak requested, reference = AxReference(axWindow)] in
            guard let app, let requested else { return }
            guard WindowNumber.isValid(wid) else { return }
            // An ordered-out window can report an inconsistent AXTabGroup during a transition.
            let keys = [kAXTitleAttribute, kAXSubroleAttribute, kAXRoleAttribute, kAXMainAttribute]
            let attributes: AXAttributes
            do {
                attributes = try reference.value.attributes(keys)
            } catch AxError.noAnswer {
                app.process.deliver {
                    guard Windows.byWindowId[wid] === requested, requested.axUiElement == reference.value else { return }
                    confirmClosedAfterNoAnswer(requested)
                }
                return
            }
            let tabObservation: TabGroupObservation = reconcileTabs ? reference.value.tabGroupObservation() : .unknown
            let reading = attributes.semantic
            let title = reading.title.isKnown ? Window.axOrLiveWindowServerTitle(reading.title.value, wid) : nil
            app.process.deliver {
                guard let window = Windows.byWindowId[wid], window === requested, window.axUiElement == reference.value else { return }
                let tabsAreCurrent = reconcileTabs && window.lastTabRead == previousRead
                if tabsAreCurrent { noteTabRead(window, tabObservation, version: appWindowSetVersionAtRead) }
                let acceptTitle = window.titleEvidence.record(reading.title, since: titleRevision, serverAtRead: serverRevision)
                let newTitle = acceptTitle ? window.bestEffortTitle(title) : window.title
                let facts = reading.applying(to: window.semanticSurface)
                let semantic = SemanticSurface(title: newTitle, subrole: facts.subrole, role: facts.role, isMain: facts.isMain)
                guard Windows.reevaluateAdmission(window, semantic) else { return }
                let changed = window.commitTitle(newTitle)
                if reading.main.isKnown { window.recordMainAttribute(facts.isMain) }
                TrackedWindowStateBridge.dispatch(.titleAndTabsRead(wid: wid, tabGroup: tabsAreCurrent ? tabObservation : .unknown,
                    reconcileTabs: tabsAreCurrent, changedSoFar: changed,
                    requestedAt: app.acquisitions.version == appWindowSetVersionAtRead ? requestedAt : nil))
            }
        }
    }

    static func applyObservedTitle(wid: CGWindowID, source: AxReference, axTitle: String, title: String?) {
        guard let requested = Windows.byWindowId[wid] else { return }
        titleThrottler.run(wid) { [weak requested] in
            guard let window = Windows.byWindowId[wid], window === requested,
                  window.axUiElement == nil || window.axUiElement == source.value else { return }
            window.titleEvidence.record(.present(axTitle))
            let newTitle = window.bestEffortTitle(title)
            guard window.commitTitle(newTitle) else { return }
            TrackedWindowStateBridge.dispatch(.titleAndTabsRead(wid: wid, tabGroup: .unknown,
                reconcileTabs: false, changedSoFar: true))
        }
    }

    private static var tabReadGeneration: UInt64 = 0

    private static func noteTabRead(_ window: Window, _ observation: TabGroupObservation, version: UInt64) {
        guard window.application.tabCapability.record(observation) else { return }
        tabReadGeneration &+= 1
        window.lastTabRead = TabRead(generation: tabReadGeneration, windowSetVersion: version)
    }

    static func reviewExistingWindows() {
        var reviewable = [(Window, CGWindowID, AXUIElement)]()
        for window in Windows.list {
            guard !window.isWindowlessApp, let wid = window.cgWindowId, let axUiElement = window.axUiElement
                else { continue }
            reviewable.append((window, wid, axUiElement))
        }
        let candidates = reviewable.lazy.map { window, wid, _ in
            TabReadCandidate(wid: wid, capability: window.application.tabCapability,
                version: window.application.acquisitions.version, last: window.lastTabRead)
        }
        let readTabsFor = TabReadPolicy.windowsToRead(candidates)
        Logger.debug { "reviewExistingWindows windows=\(reviewable.count) tabReads=\(readTabsFor.count)" }
        for (window, wid, axUiElement) in reviewable {
            refreshWindowTitleAndTabs(axUiElement, wid, window.application, readTabsFor.contains(wid))
        }
    }

    static func addRunningApplications(_ runningApps: [NSRunningApplication]) {
        runningApps.forEach { runningApp in
            let bundleIdentifier = runningApp.bundleIdentifier
            guard let processIdentifier = ApplicationPidResolver.resolve(
                discoveredPid: nil, reportedPid: runningApp.processIdentifier) else { return }
            if bundleIdentifier == "com.apple.dock" {
                DockEvents.observe(processIdentifier)
            }
            // Universal Control refuses every observed AX subscription.
            guard bundleIdentifier != "com.apple.universalcontrol" else { return }
            guard directory[processIdentifier] == nil,
                  inspections.recorded(runningApp, pid: processIdentifier, bundleId: bundleIdentifier) == nil else { return }
            let request = inspections.begin(runningApp, pid: processIdentifier, bundleId: bundleIdentifier)
            ProcessCallScheduler.inspect(processIdentifier, bundleIdentifier) { kind in
                guard inspections.finish(request, kind, evidence: .discovery), directory[processIdentifier] == nil,
                      !runningApp.isTerminated, processIdentifier.isAlive() else { return }
                directory.insert(Application(runningApp, pid: processIdentifier))
            }
        }
    }

    static func removeRunningApplications(_ terminatingApps: [NSRunningApplication]) {
        let terminating = Set(terminatingApps)
        inspections.forget(terminating)
        let removed = Windows.list.filter { terminating.contains($0.application.runningApplication) }
        let stopped = list.filter { terminating.contains($0.runningApplication) }
        let exited = Set(stopped.map(\.process) + removed.map { $0.application.process })
        guard !exited.isEmpty else { return }
        if !removed.isEmpty {
            Logger.debug { "remove appQuit count=\(removed.count) \(removed.map { $0.debugId })" }
            Windows.removeWindows(removed, false)
        }
        // LaunchServices can already report -1. Match the retained NSRunningApplication above.
        for process in exited {
            let pid = process.pid
            guard directory.remove(process) || directory[pid] == nil else { continue }
            WindowSurfaceInventory.remove(pid: pid)
            AxObserverRegistry.processExited(process)
            FocusIntents.shared.processExited(process)
            if frontmostPid == pid { frontmostPid = nil }
            AttentionEngine.processExited(process)
            AXCallScheduler.shared.processExited(pid)
            pendingAxCreations = pendingAxCreations.filter { $0.value.process != process }
            Windows.forgetSurfaceRetirements(process)
        }
        App.refreshOpenUiAfterExternalEvent([])
    }

    static func refreshBadgesAsync() {
        guard let sessionId = SwitcherSession.current?.previewCaptureId else { return }
        dockBadgeThrottler.throttleOrProceed {
            guard SwitcherSession.current?.previewCaptureId == sessionId else { return }
            guard let dockPid = list.first(where: { $0.bundleIdentifier == "com.apple.dock" })?.pid else { return }
            AXCallScheduler.shared.schedule(key: .badges, context: "badges", pid: dockPid) {
                guard let remote = RemoteAXProcess(dockPid),
                    let axDockChildren = try remote.application.attributes([kAXChildrenAttribute]).children,
                    let axListAttrs = (axDockChildren.lazy.compactMap { try? $0.attributes([kAXRoleAttribute, kAXChildrenAttribute]) }.first { $0.role == kAXListRole }),
                    let axListChildren = axListAttrs.children else { return }
                var badges = DockBadges()
                for child in axListChildren {
                    badges.record(try? child.attributes([kAXSubroleAttribute, kAXIsApplicationRunningAttribute, kAXURLAttribute, kAXStatusLabelAttribute]))
                }
                DispatchQueue.main.async { [badges] in
                    guard SwitcherSession.current?.previewCaptureId == sessionId else { return }
                    refreshBadges(badges)
                }
            }
        }
    }

    private static func refreshBadges(_ badges: DockBadges) {
        var changed = Set<pid_t>()
        for app in list {
            guard let url = app.bundleURL else { continue }
            let label = app.activationPolicy == .regular ? badges[url].preserving(app.dockLabel) : nil
            guard label != app.dockLabel else { continue }
            app.dockLabel = label
            changed.insert(app.pid)
        }
        guard !changed.isEmpty else { return }
        for view in TilesView.recycledViews {
            if let app = view.window_?.application, changed.contains(app.pid) { view.refreshBadge() }
        }
    }

    static func knownPid(_ runningApp: NSRunningApplication) -> pid_t? {
        directory.pid(reported: runningApp.processIdentifier) { $0.runningApplication.isEqual(runningApp) }
    }

    @discardableResult
    static func findOrCreate(_ pid: pid_t, evidence: ApplicationAdmissionEvidence = .discovery) -> Application? {
        if let app = directory[pid] { return app }
        // An inventory can contain over 1,000 ownerless surfaces.
        guard pid > 0 else { return nil }
        guard let runningApp = NSRunningApplication(processIdentifier: pid) else {
            Logger.debug { "NSRunningApplication init failed for pid:\(pid)" }
            return nil
        }
        let bundleId = runningApp.bundleIdentifier
        let previous = inspections.recorded(runningApp, pid: pid, bundleId: bundleId)
        if let previous, !previous.accepts(evidence) { return nil }
        let request = inspections.begin(runningApp, pid: pid, bundleId: bundleId)
        let kind = previous ?? ApplicationDiscriminator.inspect(pid, bundleId)
        guard inspections.finish(request, kind, evidence: evidence), !runningApp.isTerminated else { return nil }
        let app = Application(runningApp, pid: pid)
        directory.insert(app)
        return app
    }

    static func updateAppIcons() {
        for app in list { app.fetchAppIcon(refresh: true) }
    }
}
