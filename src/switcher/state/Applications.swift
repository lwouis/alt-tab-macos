import Cocoa
import ApplicationServices

class Applications {
    static var list = [Application]()
    static var frontmostPid = NSWorkspace.shared.frontmostApplication?.processIdentifier
    // Discovery, attribute reads and WindowServer state deliberately have no clock throttle. Measured over
    // 12 lifecycle/Space/tab/volume scenarios, the old shared 200ms gate suppressed only 3 of 50 requests,
    // delayed 12 by 203-210ms, and guarded model writes costing 0.21ms mean / 0.84ms max. AX keeps one call
    // per key in flight and retains the latest pending request; WindowServer reads keep one active batch
    // and one pending set.
    // Throttlers coalesce redundant work. Each one below states what it coalesces and why:
    // A — cap title pushes chosen by another app to ≤1 model update per window per 200ms
    static let titleThrottler = ThrottlerWithKey(delayInMs: 200)
    // B — suppress redundant recompute: ≤1 full window-inventory scan per second (on switcher show)
    static let fullRescanThrottler = Throttler(delayInMs: 1000)
    // B — ≤1 Dock-badge fetch per second
    static let dockBadgeThrottler = Throttler(delayInMs: 1000)
    // C — cap a resource: ≤1 thumbnail capture per window per 200ms
    static let screenshotThrottler = ThrottlerWithKey(delayInMs: 200)
    /// Wids whose close the OS confirmed twice (`removeIfClosedAfterOrderOut`) while CGS still lists them.
    /// CGS keeps a closed wid in its all-Space list for seconds, and some apps (Slack) keep handing back a
    /// live `AXWindow` element for it by brute-force, so the inventory sweep re-acquired the corpse it had
    /// just removed — the window came back for one summon, was flagged phantom on the next, and only then got
    /// its app's placeholder (#5849). Suppresses the SWEEP only; see `refreshWindowsViaWindowServer`.
    static var widsConfirmedClosed = Set<CGWindowID>()
    /// Surfaces the inventory sweep could not acquire an AX element for, with the app window-set version it
    /// failed at and how many attempts that situation has spent (`SurfaceAcquisitionPolicy`). Keyed by wid;
    /// the pid rides along so an app quitting can drop its entries. Cleared on a successful acquisition, on
    /// the wid being re-created, on window removal, on app quit, and whenever the WindowServer stops listing
    /// the wid at all.
    static var failedAcquisitions = [CGWindowID: (pid: pid_t, situation: UInt64, attempts: Int)]()
    /// Re-asks made by `retryAcquisition`, per wid. Dropped on success, at the limit, and whenever the
    /// WindowServer stops listing the wid.
    private static var acquisitionRetries = [CGWindowID: Int]()
    private static let acquisitionRetryLimit = 3
    private struct PendingAxCreation {
        let pid: pid_t
        let element: AXUIElement
        let tabGroup: TabGroupObservation
        let expiresAt: TimeInterval
    }
    private static var pendingAxCreations = [CGWindowID: PendingAxCreation]()
    private struct PendingAxEndReconciliation {
        let token: UInt64
        let pid: pid_t
        let isTabbed: Bool
        let groupWids: [CGWindowID]
        let previousTabCount: Int?
        let axQueryCoversWindow: Bool
        /// the group's `AXTabGroup` identities, and whether a member is on a visible Space so the current-Space
        /// AX read would list the group's active tab if the group still existed
        let groupTokens: Set<TabGroupToken>
        let axQueryCoversGroup: Bool
        var ax: AxElementEndAvailability?
        var freshElement: AXUIElement?
        var groupShrank = false
        var groupGone = false
        var surfacePresent: Bool?
    }
    private static var axEndSequence: UInt64 = 0
    private static var pendingAxEnds = [CGWindowID: PendingAxEndReconciliation]()

    /// Pids the discovery path has already refused, and what they were refused as. Read through
    /// `ApplicationVerdictCache.refusalStillAnswers`, which owns both rules (discovery-only, bundle id must
    /// still match) and says why each is load-bearing. Dropped in `removeRunningApplications` alongside the
    /// other per-pid caches.
    static var refusedByDiscovery = [pid_t: RefusedApplication]()

    static func noteAcquisitionFailed(_ wid: CGWindowID, _ pid: pid_t, _ situation: UInt64) {
        // The sweep already refuses to ask in the dark (`refreshWindowsViaWindowServer`); this is the same
        // rule for a batch issued while the screen was up that lands after it locked. It has to hold here
        // too, because giving up also CONDEMNS a window below, and a locked screen is the one moment where
        // an app answering "no windows" means nothing.
        guard !ScreenLockEvents.isScreenLocked else { return }
        let previous = failedAcquisitions[wid]
        let attempts = SurfaceAcquisitionPolicy.attemptsAfterFailure(
            previousAttempts: previous?.attempts ?? 0, sameSituation: previous?.situation == situation)
        failedAcquisitions[wid] = (pid, situation, attempts)
        guard SurfaceAcquisitionPolicy.hasGivenUp(attempts: attempts) else { return }
        Windows.dropUndescribedAttentionAdmission(wid)
    }

    static func forgetAcquisitionFailure(_ wid: CGWindowID) {
        failedAcquisitions[wid] = nil
    }

    /// Every verdict the sweep reached about one process, dropped. Its two callers are the two moments a
    /// verdict about that process stops meaning anything: it exited, or it started answering accessibility
    /// after answering nothing, which is the moment its windows may be acquirable at last
    /// (`AxObserverRegistry.applySubscriptionResult`).
    static func forgetAcquisitionFailures(pid: pid_t) {
        failedAcquisitions = failedAcquisitions.filter { $0.value.pid != pid }
    }

    static func initialDiscovery() {
        // WindowServer can discover an app during permission setup, before the AX runloop exists.
        // Register those live generations now so their later focus changes are heard (OB-01).
        list.forEach { AxObserverRegistry.shared.processStarted($0.pid) }
        addInitialRunningApplications()
        RunningApplicationsEvents.observe()
    }

    static func addInitialRunningApplications() {
        addRunningApplications(NSWorkspace.shared.runningApplications)
    }

    /// The four correction passes, fired together behind the fixed throttle.
    static func manuallyRefreshAllWindows() {
        fullRescanThrottler.throttleOrProceed {
            syncSpacesState()
            refreshWindowsViaWindowServer()
            reviewExistingWindows()
            discardDeadPhantomWindows()
        }
    }

    /// A window can die before discovery subscribes to its destroy event (804), leaving a phantom behind.
    /// Only queried windows that are still phantom when the answer lands may be discarded. A query failure
    /// cannot establish absence; live windows with empty Space membership (e.g. Slack, #5791) must be kept.
    static func discardDeadPhantomWindows() {
        let phantomWids = Windows.list.compactMap { $0.isPhantom ? $0.cgWindowId : nil }
        guard !phantomWids.isEmpty else { return }
        let queriedWids = Set(phantomWids)
        CGSCallScheduler.existingWindowIds(among: phantomWids) { alive in
            guard let alive else { return }
            let dead = Windows.list.filter { $0.isPhantom && ($0.cgWindowId.map { queriedWids.contains($0) && !alive.contains($0) } ?? false) }
            guard !dead.isEmpty else { return }
            Logger.debug { "remove phantomSweep count=\(dead.count) \(dead.map { $0.debugId })" }
            Windows.removeWindows(dead, true)
            // CGS itself says these wids no longer exist, so unlike every other removal there is nothing left
            // to come back; drop the opt-in `removeWindows` deliberately keeps.
            dead.compactMap { $0.cgWindowId }.forEach { WindowServerEvents.unsubscribe($0) }
        }
    }

    /// Refresh Space topology + per-window Space/screen membership via SkyLight, OFF the main thread, then
    /// reconcile the open switcher only if something moved. Deliberately NOT inside
    /// `Windows.updatesBeforeShowing`, where it blocked the show (#5721). The panel requests this throttled
    /// pass after frame submission. Space membership is queried first to prioritize its correction.
    /// Capture on main → query off-main → apply on main, like the other cross-thread refreshes here.
    static func syncSpacesState() {
        let mainScreenUuid = Spaces.mainScreenUuid()
        let trackedWids = Windows.list.compactMap { $0.cgWindowId }
        let querySequence = Spaces.beginQuery()
        CGSCallScheduler.run {
            let snapshot = Spaces.query(mainScreenUuid, includeWindowMap: true)
            // #5791: the inverted per-Space enumeration can miss a window (e.g. Slack), leaving it absent from
            // the map → empty spaceIds → flagged phantom → hidden ("No Window"). Backfill any tracked wid the
            // map missed with a per-window CGSCopySpacesForWindows (off-main; only the misses pay, usually none).
            var windowToSpacesMap = snapshot.windowToSpacesMap
            var backfillProbe = [String]()
            for wid in trackedWids where windowToSpacesMap[wid] == nil {
                let spaces = CGSCallScheduler.windowSpaces(wid)
                // What this per-window query answers for a BACKGROUNDED TAB decides whether the re-query can
                // ever strip a group of its claim — the rec24 vanish. `sp[]` means the enumeration and the
                // per-window query agree the tab is nowhere; a non-empty answer means the tab keeps a stale
                // Space and the group is never wiped. Logged because the test model has to assume one.
                backfillProbe.append("#\(wid)→\(spaces.map { "\($0)" } ?? "noAnswer")")
                if let spaces { windowToSpacesMap[wid] = spaces }
            }
            // CORROBORATE the wids both reads left unplaced, because "no Space" is not what an empty answer
            // means. CGS returns a non-NULL EMPTY array for a wid it has no record of at all (measured on
            // macOS 26: wid 0, 1, 999999, UINT32_MAX all answer `[]`), so dead-wid, genuinely-unplaced and
            // failed-read are one value here — and the reducer used to hide the window on all three. A
            // WindowServer row with a Space type is a SECOND read that disagrees, and a window two OS reads
            // disagree about is not one to hide: the reducer keeps its last known membership (#5954). One
            // batched IPC, only for the misses — usually none.
            //
            // Deliberately not read as "this window is definitely alive and definitely on a Space". Measured:
            // the WindowServer keeps a full row, `spaceTypeMask` unchanged, for a window CLOSED while its app
            // keeps running — so this says "the WindowServer has not forgotten this wid", which is weaker.
            // It is enough here because it only ever RETAINS a membership CGS itself reported earlier, and
            // because the strong-signal phantoms it must not resurrect (Joplin / Sprig / `show:false`
            // Electron) are caught by a separate pipeline that this cannot reach: `cgsWindowListsRead` latches
            // them from the two CGS window lists, and that latch hides a window whatever its `spaceIds` say.
            let stillUnplaced = trackedWids.filter { windowToSpacesMap[$0]?.isEmpty != false }
            let placedByWindowServer = Set(WindowServerQuery.query(stillUnplaced)
                .filter { $0.spaceTypeMask != 0 }.map { $0.wid })
            Logger.debug { "spacesSync enumerated=\(snapshot.windowToSpacesMap.count)/\(trackedWids.count) "
                + "perWindowProbe=[\(backfillProbe.joined(separator: " "))] "
                + "unplaced=\(stillUnplaced) wsPlaces=\(placedByWindowServer.sorted())" }
            DispatchQueue.main.async {
                // apply the topology first (the reducer's snapshot must see the fresh Space⇄index map),
                // then the per-window backfill + regroup is the reducer's `.spacesSynced` branch.
                // `queried` is `trackedWids` as captured ABOVE, before the off-main work: windows discovered
                // while this pass ran were never asked about, and the reducer must not read our silence about
                // them as "CGS places them nowhere" (see `.spacesSynced`).
                guard let topologyChanged = Spaces.applyTopology(snapshot, issuedAt: querySequence) else {
                    Logger.debug { "spacesSync drop stale issue=\(querySequence)" }
                    return
                }
                TrackedWindowStateBridge.dispatch(.spacesSynced(windowToSpaces: windowToSpacesMap,
                    queried: Set(trackedWids), answered: Set(windowToSpacesMap.keys),
                    placedByWindowServer: placedByWindowServer,
                    topologyChanged: topologyChanged))
            }
        }
    }

    /// Window discovery inventories every WindowServer surface, then acquires AX semantics only for plausible
    /// parentless destinations. Physical rows remain separate from tracked `Window`s, so unresolved native
    /// tabs cannot block inactive-tab adoption.
    static func refreshWindowsViaWindowServer() {
        // the all-Space wid list comes from ONE CGSCopyWindowsWithOptionsAndTags call over every Space
        // (verified to match the per-Space fan-out), not a second windowToSpacesMap rebuild — syncSpacesState
        // owns the per-window membership map; here we only need the wid set.
        let allSpaceIds = Spaces.idsAndIndexes.map { $0.0 }
        guard !allSpaceIds.isEmpty else { return }
        let inventory = WindowSurfaceInventory.beginSnapshot()
        let queriedWids = Set(Windows.list.compactMap { $0.cgWindowId })
        CGSCallScheduler.run {
            let allSpaceWids = CGSCallScheduler.windowsInSpaces(allSpaceIds, true)
            // phantom detection reuses this same all-Space fetch (was a separate per-show CGS double-query
            // that also ran on the AX pool): a wid CGS omits from "visible" but keeps in "all" is alive-but-hidden.
            let visibleWids = Set(CGSCallScheduler.windowsInSpaces(allSpaceIds, false))
            let allWids = Set(allSpaceWids)
            let rawWindows = WindowServerQuery.query(allSpaceWids)
            DispatchQueue.main.async {
                guard WindowSurfaceInventory.replace(rawWindows, issuedAt: inventory) else {
                    Logger.debug { "windowScan drop stale inventory" }
                    return
                }
                // Consume the inventory's accepted version of each row. A targeted query may have updated
                // one after this snapshot was issued; feeding the original answer onward would bypass the
                // very ordering fence `replace` just applied.
                let acceptedRawWindows = rawWindows.compactMap { WindowSurfaceInventory.raw($0.wid) }
                Windows.reevaluatePhysicalEvidence(acceptedRawWindows)
                // Drain the confirmed-closed tombstones against the two lists we just fetched, BEFORE they
                // gate anything: a wid CGS lists as visible again is genuinely back (a reopened window is
                // untagged, wherever its Space), and a wid CGS finally forgot is gone for good. What's left is
                // exactly the corpse case — closed, yet still lingering in the all-Space list. No clock
                // involved, and no event-driven path is gated: an order-in / focus for the wid reaches
                // `discoverWindow` as it always did.
                widsConfirmedClosed.formIntersection(allWids)
                widsConfirmedClosed.subtract(visibleWids)
                // Same reconcile for the opt-in dedup set: this enumeration is the only place that sees which
                // wids still exist, and destroy events don't erase reliably.
                WindowServerEvents.pruneSubscriptions(allWids)
                // **Nothing is asked in the dark, and nothing is concluded from it.** A locked screen makes
                // every app publish zero windows (#6021), so a sweep that runs then acquires nothing at all
                // and spends the surface budget on every window on the machine. That budget is keyed to the
                // app's window set, which a quiescent background app never moves, so verdicts reached in the
                // dark outlive the lock and the windows stay icon placeholders once the screen is back
                // (#6031). Measured 2026-09-13 with the screen locked: every app whose window AltTab had to
                // acquire was a placeholder, while the two it already held elements for were untouched.
                // Read once, so the whole pass judges against one verdict rather than a flag that can flip
                // mid-enumeration.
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
                    // tracked windows AX has described stay fresh via the WS event stream
                    // (geometry/min/fullscreen) + reviewExistingWindows (title/tabs); discovery only ACQUIRES
                    // genuinely-new windows, and ones only attention vouched for (`applyDiscoveredChain`).
                    guard Windows.byWindowId[raw.wid]?.semanticSurface == nil else { continue }
                    guard !widsConfirmedClosed.contains(raw.wid) else { continue }
                    guard !screenIsDark else { continue }
                    // A surface that has failed to acquire three times at this app's current window set is
                    // not asked a fourth time. Eligible surfaces are collected here and grouped by pid below,
                    // so one app pays at most one 250ms traversal for the whole inventory pass rather than one
                    // per wid. Event-driven discovery is untouched.
                    let situation = Windows.appWindowSetVersion[raw.pid] ?? 0
                    let previousAttempt = failedAcquisitions[raw.wid]
                    guard SurfaceAcquisitionPolicy.shouldAttempt(recordedSituation: previousAttempt?.situation,
                        attempts: previousAttempt?.attempts ?? 0, situation: situation) else { continue }
                    acquisitionRequests.append((raw, app, situation))
                }
                scheduleSurfaceAcquisitions(acquisitionRequests, inventory: allWids)
                // Bound the failure table by the same enumeration that gates everything else here: a wid the
                // WindowServer no longer lists can never be swept again, so its record is dead weight.
                failedAcquisitions = failedAcquisitions.filter { allWids.contains($0.key) }
                acquisitionRetries = acquisitionRetries.filter { allWids.contains($0.key) }
                // regular apps with no windows show as an icon placeholder. It's dropped when a real window
                // arrives (Window.init) or when an existing window un-phantoms (Window.updateSpaces), so a
                // window that recovers its Space after a fullscreen transition clears the stale placeholder
                // instead of leaving both the window tile and the icon tile shown.
                //
                // An app whose surfaces are still being acquired is not windowless: this very enumeration
                // just proved it owns a window, and only the AX element is missing. Measured 2026-09-02 on a
                // cold start: this sweep landed 34ms before the acquisition, and a summon in that gap drew
                // Finder, Chrome, ChatGPT and TextEdit as four icon placeholders (measured live).
                //
                // The first summon also waits for these pending acquisitions, even when another app's
                // window has already arrived. A partial inventory must not bypass the launch grace.
                //
                // The suppression is lifted by the batch itself, in `scheduleSurfaceAcquisitions`, not by a
                // later sweep — sweeps are event-driven, so there may not be one.
                //
                // In the dark nothing was attempted, so "no surface being acquired" says nothing about which
                // apps have windows and the whole pass would put a placeholder under every one of them.
                if !screenIsDark {
                    let pidsAcquiringSurfaces = Set(acquisitionRequests.map { $0.raw.pid })
                    for app in list where !pidsAcquiringSurfaces.contains(app.pid) {
                        _ = app.addWindowlessWindowIfNeeded()
                    }
                }
                // phantom detection reuses this same all-Space fetch; the per-window verdicts + latches are
                // the reducer's `.cgsWindowListsRead` branch
                TrackedWindowStateBridge.dispatch(.cgsWindowListsRead(visible: visibleWids, all: allWids,
                    queried: queriedWids))
            }
        }
    }

    /// One inventory request per PROCESS, because every requested wid is tested by the same AXUIElementID
    /// sequence. The scheduler key also coalesces a newer inventory arriving while this process's traversal is
    /// in flight. Each unresolved wid keeps its own situation-keyed retry record; batching changes cost, not
    /// eligibility or the meaning of a failure.
    private static func scheduleSurfaceAcquisitions(_ requests: [(raw: WsRawWindow, app: Application, situation: UInt64)],
                                                    inventory: Set<CGWindowID>) {
        let acquisition = WindowSurfaceInventory.beginAcquisitions(requests.map { $0.raw.wid })
        for (pid, batch) in Dictionary(grouping: requests, by: { $0.raw.pid }) {
            guard let app = batch.first?.app else { continue }
            let rows = batch.map { $0.raw }
            AXCallScheduler.shared.schedule(key: "pid-\(pid)-surface-acquire", context: app.debugId, pid: pid, scan: true) {
                let checkTabs = rows.contains(where: WsWindowState.isMinimized)
                let matches = WindowElementAcquisition.elements(for: rows, pid: pid, inventory: checkTabs ? inventory : nil)
                let elements = matches.requested
                DispatchQueue.main.async {
                    guard !app.isTerminated, !ScreenLockEvents.isScreenLocked else {
                        for row in rows { WindowSurfaceInventory.finishAcquisition(row.wid, acquisition) }
                        return
                    }
                    let current = batch.filter {
                        WindowSurfaceInventory.acceptsLookup($0.raw.wid, pid: pid, batch: acquisition,
                                                             found: elements[$0.raw.wid] != nil)
                    }
                    guard !current.isEmpty else { return }
                    if checkTabs {
                        app.publishedTabCandidates = matches.unlisted.filter {
                            Windows.byWindowId[$0.key] == nil && !widsConfirmedClosed.contains($0.key)
                        }
                    }
                    var requestedDescription = false
                    for request in current {
                        let wid = request.raw.wid
                        guard !widsConfirmedClosed.contains(wid), Windows.byWindowId[wid]?.semanticSurface == nil else {
                            WindowSurfaceInventory.finishAcquisition(wid, acquisition)
                            continue
                        }
                        guard let element = elements[wid] else {
                            // Recorded against the situation the batch was ISSUED at, not the one current
                            // when its shared 250ms traversal finished.
                            noteAcquisitionFailed(wid, pid, request.situation)
                            WindowSurfaceInventory.finishAcquisition(wid, acquisition)
                            continue
                        }
                        failedAcquisitions[wid] = nil
                        requestedDescription = true
                        addDiscoveredWindow(element, request.raw, request.app)
                    }
                    // The sweep skipped this app's icon placeholder while the batch was in flight, on the
                    // grounds that a surface being acquired is not a windowless app. When the batch resolves
                    // NOTHING that has to end here rather than at the next sweep: sweeps are event-driven,
                    // not periodic, so an app that answers nothing (SIGSTOP'd, hung) can wait indefinitely
                    // for one — and until then it is absent from the switcher entirely while its windows sit
                    // on screen, leaving the user no way back to them (measured live). Only on an empty batch: a
                    // resolved element becomes a `Window` a few main-thread turns later, so testing the app
                    // for windows here instead would put a placeholder up in that gap.
                    // Not in the dark: an empty batch there is the locked screen answering, not the app.
                    if !requestedDescription && !ScreenLockEvents.isScreenLocked {
                        _ = app.addWindowlessWindowIfNeeded()
                    }
                }
            }
        }
    }

    /// Acquire and classify a newly-discovered surface. WindowServer-owned facts (geometry, level,
    /// fullscreen) come from the snapshot `raw`; AX is read for what WS can't give cleanly — subrole/role
    /// (admission), title (AX title is preferred), the main flag, minimized (the WS ordered-out bit is
    /// ambiguous — see below), and tab children.
    /// Used for genuinely-new windows only (discovery + discoverWindow). Uses the "generic" bucket so a real
    /// focus event (in the "focus" bucket) is never clobbered.
    /// `adoptedAsInactiveTab`: the inactive-tab scan already verified this sibling
    /// — we already KNOW it's a background tab, so the per-window Space query must not be trusted for it: it
    /// returns the STALE old Space for a backgrounded tab (the same lie behind the #5830 burst fix), which
    /// made a cold-start adoption flood arrive as visible "on-screen" windows that the tab matcher was then
    /// forbidden to claim — a switcher full of ghost tiles that only the NEXT show's re-query healed (rec15).
    /// Forced Space-less, it arrives hidden like any unclaimed background tab, and the group converges below.
    private static func addDiscoveredWindow(_ element: AXUIElement, _ discoveredRaw: WsRawWindow, _ app: Application,
                                    adoptedAsInactiveTab: Bool = false) {
        let wid = discoveredRaw.wid
        guard app.pid != getpid(), !app.isTerminated, discoveredRaw.pid == app.pid else { return }
        let description = WindowSurfaceInventory.beginDescription(wid)
        AXCallScheduler.shared.schedule(key: "wid-\(wid)-generic", context: app.debugId, pid: app.pid, scan: true) { [weak app] in
            // Enqueued after the successful model write below, or immediately when this attempt fails.
            // A retrying app must not retain the startup gate until its full retry budget expires.
            defer {
                if let description {
                    DispatchQueue.main.async { WindowSurfaceInventory.finishAcquisition(wid, description) }
                }
            }
            guard let app else { return }
            guard wid != 0 else { return }
            // The WS minimized tag is distinct from the ordered-out bit, which is also cleared for closing,
            // app-hidden and other-Space windows.
            let keys = [kAXTitleAttribute, kAXSubroleAttribute, kAXRoleAttribute, kAXMainAttribute]
            let a = try element.attributes(keys, pid: app.pid)
            let semantic = SemanticSurface(title: a.title, subrole: a.subrole, role: a.role, isMain: a.isMain)
            let raw = currentRaw(discoveredRaw)
            let tabObservation: TabGroupObservation = element.tabGroupObservation(pid: app.pid)
            let isFullscreen = WsWindowState.isFullscreen(raw)
            // Both from the SAME WindowServer snapshot this discovery already holds. Minimized used to be an
            // AX `kAXMinimized` read in the batch above; it is a WindowServer tag now, so it cannot be
            // delayed by the app being busy, and one fewer attribute crosses the AX boundary per window.
            let isMinimized = WsWindowState.isMinimized(raw)
            // Resolve the window's REAL Space(s) now, off-main. Window.init defaults spaceIds to the current
            // Space (it runs on main and must avoid this blocking CGS call, #5721); for an other-Space window
            // that default is wrong, and the first post-show syncSpacesState would then correct it → a visible
            // reflow on the first summon (misaligned space numbers / shifted title). Setting it right here makes
            // that later correction a no-op. Skipped for an adopted inactive tab: the query lies for those
            // (stale old Space), and a background tab's true membership is NO Space.
            // A nil answer says nothing. Keep it distinct from a completed empty answer: discovery can use
            // the latter as Space-less evidence, while a later sync is responsible for filling an unknown.
            let spaceMembership: SpaceMembershipObservation = adoptedAsInactiveTab ? .known([])
                : CGSCallScheduler.windowSpaces(wid).map { .known($0) } ?? .unavailable
            DispatchQueue.main.async { [weak app] in
                guard let app, !app.isTerminated, raw.pid == app.pid else { return }
                // Inactive tabs can legitimately be missing from the all-Spaces inventory.
                if description != nil && !adoptedAsInactiveTab {
                    guard WindowSurfaceInventory.raw(wid)?.pid == app.pid, !widsConfirmedClosed.contains(wid) else { return }
                }
                // discovery always reads tabs, so it teaches `TabReadPolicy` as much as the
                // review pass does — and it is what settles a brand-new app's capability on its first window
                if case .group = tabObservation {
                    noteTabRead(wid: wid, pid: app.pid, foundTabGroup: true)
                } else if tabObservation == .standalone {
                    noteTabRead(wid: wid, pid: app.pid, foundTabGroup: false)
                }
                // The shell's job ends at acquisition + raw-fact ingestion: findOrCreate applies the AX/WS
                // attributes (and appends a genuinely-new window). Everything decided AFTER that — the
                // pending-removal consume, the MRU promotion, the Space override for background tabs, the
                // tab-state update, the reconcile — is the reducer's `.discoveryLanded` branch. A surface
                // not admitted yet still dispatches, so the reducer's pending-removal marker stays self-draining.
                let findOrCreate = Windows.findOrCreate(element, raw, app, semantic, isFullscreen, isMinimized)
                let pending = consumePendingAxCreation(wid: wid, pid: app.pid)
                if let pending { findOrCreate.0?.rebindAxElement(pending.element) }
                let observedTabs = pending?.tabGroup == .unknown ? tabObservation
                    : (pending?.tabGroup ?? tabObservation)
                // not logged here: the reducer's `.discoveryLanded` line names this window with the facts
                // that actually matter (tab titles, group, Spaces, whether it was adopted as a tab)
                findOrCreate.0?.isMainWindow = a.isMain ?? false
                TrackedWindowStateBridge.dispatch(.discoveryLanded(wid: wid, accepted: findOrCreate.0 != nil,
                    newlyTracked: findOrCreate.1, adoptedAsInactiveTab: adoptedAsInactiveTab,
                    spaceMembership: spaceMembership, isOrderedIn: WsWindowState.isVisible(raw),
                    tabGroup: observedTabs))
                // A genuinely new window changes what the startup guess has to rank, so re-make it here
                // rather than once on a timer that fires before discovery lands.
                if findOrCreate.1 { Windows.reseedZOrderDuringStartup() }
            }
        }
    }

    /// **The surface is judged as it is when accessibility describes it, not as it was when the sweep listed
    /// it.** Chrome keeps its find bar alive while it is closed: ordered out, parentless, and absent from
    /// accessibility, so the sweep keeps asking for it. Reopened, it is a child of its browser window and
    /// accessibility answers for it (`AXWindow` titled "Find in page …"), and the row from the sweep still
    /// read parentless, so it was admitted as a second Chrome window and put in front (#6096).
    private static func currentRaw(_ raw: WsRawWindow) -> WsRawWindow {
        WindowServerQuery.query([raw.wid]).first ?? raw
    }

    /// WindowServer-driven per-window state refresh (geometry + fullscreen), replacing the AX attribute read
    /// on move/resize/visibility events and the Space-change fullscreen re-read. ONE batched WS query for the
    /// whole wid set, off-main, and applied in one UI reconcile. Minimized comes from WindowServer tags.
    /// One batch runs at a time; arrivals during it form one follow-up batch. Apply the completed answer
    /// before starting that follow-up, so sustained resize input cannot supersede every result. A newer
    /// semantic event fences its window out of the answer before inventory or reducer state can be written.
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
    }

    static func cancelWindowStateRead(_ wid: CGWindowID) {
        windowStateReads.cancel(wid)
    }

    private static func readWindowStatesViaWindowServer(_ wids: [CGWindowID], _ finish: @escaping () -> Void) {
        CGSCallScheduler.run {
            let raws = WindowServerQuery.query(wids)
            // decode off-main; the apply (geometry writes, regroup, re-render/re-capture decisions) is the
            // reducer's `.windowServerStateRead` branch
            let decoded = raws.map { raw in
                (raw, WsWindowSnapshot(wid: raw.wid, position: raw.bounds.origin, size: raw.bounds.size,
                    isFullscreen: WsWindowState.isFullscreen(raw), isVisible: WsWindowState.isVisible(raw),
                    isMinimized: WsWindowState.isMinimized(raw), alpha: raw.alpha))
            }
            DispatchQueue.main.async {
                defer { finish() }
                let fresh = decoded.filter { windowStateReads.accepts($0.0.wid) && $0.0.pid != getpid() && Windows.byWindowId[$0.0.wid] != nil }
                guard !fresh.isEmpty else { return }
                Windows.reevaluatePhysicalEvidence(fresh.map { $0.0 })
                TrackedWindowStateBridge.dispatch(.windowServerStateRead(fresh.map { $0.1 }))
            }
        }
    }

    /// A tracked window just ordered out (left the screen): it was either CLOSED, or merely minimized / hidden
    /// / moved to another Space. WindowServer can't disambiguate promptly — its destroy event (804) lags a real
    /// close by seconds, or never fires at all, for apps that retain the CGWindow after closing the window
    /// (Finder does). The window's AX element, by contrast, dies within ~20ms of a real close. So probe AX off
    /// -main: a live element means it's just off-screen → leave it. `.cannotComplete` (app busy) throws so the
    /// scheduler retries with backoff instead of wrongly concluding the window closed.
    ///
    /// A dead element (`.invalidUIElement`) is NOT proof of a close on its own: some apps silently rebuild a
    /// window's a11y node, which kills our cached ref while the window lives on (#5586, and the same rebind is
    /// why `Window.focus` retries a raise). So take a second opinion before condemning — ask the app for the
    /// wid again, exactly as discovery would. Measured on macOS 26 (TextEdit): closing a window drops its wid
    /// from `kAXWindows` at once (CGS keeps listing it for seconds), while minimize and app-hide both keep it
    /// there with a still-valid ref. Not found ⇒ really closed ⇒ remove now (prompt, OS-confirmed, NOT
    /// optimistic); found ⇒ our ref was merely stale ⇒ heal it and keep the window.
    ///
    /// Condemning on the weaker test than the one that re-adds the window is what made a live QQ window
    /// disappear and come back seconds later as a "new" window with no MRU history (#5785).
    ///
    /// The ordered-out edge is not the only way in, because it is not the only way a window dies. A window
    /// CLOSED while it was already ordered out — parked on another Space, or behind an app-hide — emits no
    /// second order-out, so nothing here was ever armed for it, and Finder's retained surface then kept the
    /// corpse alive in every list we ask: the WindowServer ordered the dead surface back IN when the app
    /// came back, so it was not even phantom, and the switcher drew a tile for a window that no longer
    /// existed for the rest of the session (measured on macOS 26: hide Finder, close its window, unhide).
    /// It cost more than one bad tile — the corpse's stale frame stood in as "another window of this app"
    /// in `BruteForceWindowMatch.isPlausibleInactiveTab`, so every tab the app opened over it was rejected
    /// as that window's tab and tab groups stopped being adopted at all (measured live, four separate scenarios). So
    /// `refreshWindowTitleAndTabs` calls this too, on the one symptom a corpse cheaply has: the app not
    /// answering for its element in the periodic review, which visits every tracked window.
    static func removeIfClosedAfterOrderOut(_ window: Window) {
        // An AX destroy usually leads this surface's order-out, so consume that one correlated duplicate.
        // Delivery for another window — or an old delivery for this one — cannot disable the fallback.
        guard window.trackingSource != .native, let wid = window.cgWindowId,
              AxObserverRegistry.shouldProbeAfterOrderOut(pid: window.application.pid, wid: wid,
                at: ProcessInfo.processInfo.systemUptime) else { return }
        removeIfClosed(window, trigger: .orderOut)
    }

    /// The per-show review could not message a window's own element (`reviewExistingWindows`). Same verdict
    /// path as the order-out, and it keeps the liveness probe, but it deliberately does NOT consume an AX
    /// destroy correlation: a corpse is precisely a window for which this review obtained no usable answer,
    /// so an earlier notification cannot make the backstop skip its independent check.
    static func confirmClosedAfterNoAnswer(_ window: Window) {
        removeIfClosed(window, trigger: .unansweredReview)
    }

    /// Reconcile an app-side node end against an independently queried WindowServer surface. A replacement
    /// AX node heals in place; physical absence confirms a close; retained Electron surfaces are retired only
    /// when AX positively omits a non-tab, current-Space window. Tabs and other-Space AX absences remain
    /// pending unless a positive group shrink, or the group's disappearance from every published window,
    /// corroborates them (`AxElementEndPolicy`).
    static func reconcileAxElementEnd(_ wid: CGWindowID) {
        guard let window = Windows.byWindowId[wid] else { return }
        axEndSequence += 1
        let token = axEndSequence
        let groupWids = TabGroups.siblingWids(of: wid) ?? [wid]
        let previousTabCount = window.tabGroupObservation.titles?.count
            ?? (window.tabCount > 1 ? window.tabCount : nil)
        let axQueryCoversWindow: Bool
        switch window.spaceMembershipObservation {
        case .unavailable: axQueryCoversWindow = false
        case .known(let ids):
            axQueryCoversWindow = ids.isEmpty || ids.contains { Spaces.visibleSpaces.contains($0) }
        }
        let axQueryCoversGroup = groupWids.contains { memberWid in
            guard case .known(let ids) = Windows.byWindowId[memberWid]?.spaceMembershipObservation else { return false }
            return ids.contains { Spaces.visibleSpaces.contains($0) }
        }
        pendingAxEnds[wid] = PendingAxEndReconciliation(token: token, pid: window.application.pid,
            isTabbed: groupWids.count > 1, groupWids: groupWids,
            previousTabCount: previousTabCount, axQueryCoversWindow: axQueryCoversWindow,
            groupTokens: Set(groupWids.compactMap { TabGroups.table.tokenByWid[$0] }),
            axQueryCoversGroup: axQueryCoversGroup)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) {
            guard pendingAxEnds[wid]?.token == token else { return }
            queryAxElementEnd(wid: wid, token: token)
            querySurfaceEnd(wid: wid, token: token)
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + 2.15) {
            timeoutAxElementEnd(wid: wid, token: token)
        }
    }

    private static func queryAxElementEnd(wid: CGWindowID, token: UInt64) {
        guard let pending = pendingAxEnds[wid] else { return }
        AXCallScheduler.shared.schedule(key: "wid-\(wid)-ax-end", pid: pending.pid) {
            let outcome = WindowElementAcquisition.outcome(for: wid, pid: pending.pid,
                route: .currentSpaceViaApplicationWindows)
            var groupShrank = false
            var siblingMayLive = false
            if outcome == .absent, let previousTabCount = pending.previousTabCount {
                for siblingWid in pending.groupWids where siblingWid != wid {
                    let sibling = WindowElementAcquisition.outcome(for: siblingWid, pid: pending.pid,
                                                                    route: .currentSpaceViaApplicationWindows)
                    siblingMayLive = siblingMayLive || sibling != .absent
                    guard case let .found(element) = sibling,
                          case .group(let titles, _) = element.tabGroupObservation(pid: pending.pid) else { continue }
                    groupShrank = titles.count < previousTabCount
                    if groupShrank { break }
                }
            }
            // Every tracked member absent is not yet a close: a tab created a moment ago can be the group's
            // active tab before discovery lands, and it is the only member the app publishes. So ask the app
            // whether any window it publishes still carries the group's identity.
            let groupGone = outcome == .absent && pending.isTabbed && !siblingMayLive && pending.axQueryCoversGroup
                && !pending.groupTokens.isEmpty && !appHostsTabGroup(pid: pending.pid, tokens: pending.groupTokens)
            DispatchQueue.main.async {
                receiveAxElementEnd(wid: wid, token: token, outcome: outcome, groupShrank: groupShrank,
                                    groupGone: groupGone)
            }
        }
    }

    /// Whether a window the app publishes on the current Space still names one of these `AXTabGroup`
    /// elements. Silence from the app counts as "still hosted": only a positive answer may condemn.
    private static func appHostsTabGroup(pid: pid_t, tokens: Set<TabGroupToken>) -> Bool {
        let app = AXUIElementCreateApplication(pid)
        guard let published = AXUIElement.onCorrectThread(pid: pid, { try? app.windowsIncludingKeyAndMain() }) else {
            return true
        }
        for window in published {
            switch window.tabGroupObservation(pid: pid) {
                case .unknown: return true
                case .standalone: continue
                case .group(_, let token):
                    if let token, tokens.contains(token) { return true }
            }
        }
        return false
    }

    private static func querySurfaceEnd(wid: CGWindowID, token: UInt64) {
        CGSCallScheduler.run {
            let present = WindowServerQuery.query([wid]).contains { $0.wid == wid }
            DispatchQueue.main.async { receiveSurfaceEnd(wid: wid, token: token, present: present) }
        }
    }

    private static func receiveAxElementEnd(wid: CGWindowID, token: UInt64,
                                            outcome: WindowElementAcquisition.Outcome,
                                            groupShrank: Bool, groupGone: Bool) {
        guard var pending = pendingAxEnds[wid], pending.token == token else { return }
        switch outcome {
        case .found(let element):
            pending.ax = .foundReplacement
            pending.freshElement = element
        case .absent: pending.ax = .absent
        case .noAnswer: pending.ax = .noAnswer
        }
        pending.groupShrank = groupShrank
        pending.groupGone = groupGone
        pendingAxEnds[wid] = pending
        finishAxElementEnd(wid: wid, token: token)
    }

    private static func receiveSurfaceEnd(wid: CGWindowID, token: UInt64, present: Bool) {
        guard var pending = pendingAxEnds[wid], pending.token == token else { return }
        pending.surfacePresent = present
        pendingAxEnds[wid] = pending
        finishAxElementEnd(wid: wid, token: token)
    }

    private static func finishAxElementEnd(wid: CGWindowID, token: UInt64) {
        guard let pending = pendingAxEnds[wid], pending.token == token, let ax = pending.ax,
              let surfacePresent = pending.surfacePresent else { return }
        // Read at decision time: the AX destroy can lead the app-hide notification.
        let appHidden = Windows.byWindowId[wid]?.application.isHidden ?? false
        let verdict = AxElementEndPolicy.decide(ax: ax, surfacePresent: surfacePresent,
            isTabbed: pending.isTabbed, groupShrank: pending.groupShrank, groupGone: pending.groupGone,
            axQueryCoversWindow: pending.axQueryCoversWindow, appHidden: appHidden)
        commitAxElementEnd(wid: wid, pending: pending, verdict: verdict)
    }

    private static func timeoutAxElementEnd(wid: CGWindowID, token: UInt64) {
        guard let pending = pendingAxEnds[wid], pending.token == token else { return }
        let verdict: AxElementEndVerdict = pending.freshElement != nil ? .replacementFound
            : (pending.surfacePresent == false ? .confirmedClosed : .inconclusive)
        commitAxElementEnd(wid: wid, pending: pending, verdict: verdict)
    }

    private static func commitAxElementEnd(wid: CGWindowID, pending: PendingAxEndReconciliation,
                                           verdict: AxElementEndVerdict) {
        // The evidence behind the verdict, so a capture says WHICH fact condemned or kept the window
        Logger.debug { "axEnd #\(wid) verdict=\(verdict) ax=\(pending.ax.map { "\($0)" } ?? "pending") "
            + "surface=\(pending.surfacePresent.map { "\($0)" } ?? "pending") tabbed=\(pending.isTabbed) "
            + "shrank=\(pending.groupShrank) gone=\(pending.groupGone) "
            + "hidden=\(Windows.byWindowId[wid]?.application.isHidden ?? false)" }
        pendingAxEnds[wid] = nil
        if let fresh = pending.freshElement { Windows.byWindowId[wid]?.rebindAxElement(fresh) }
        if verdict == .confirmedClosed { widsConfirmedClosed.insert(wid) }
        TrackedWindowStateBridge.dispatch(.axElementReconciled(wid: wid, verdict: verdict))
    }

    private enum LivenessTrigger: String { case orderOut, unansweredReview }

    private static func removeIfClosed(_ window: Window, trigger: LivenessTrigger) {
        guard let axWindow = window.axUiElement, let wid = window.cgWindowId else { return }
        let pid = window.application.pid
        // A review and an order-out for the same window share one scheduled read.
        AXCallScheduler.shared.schedule(key: "wid-\(wid)-liveness", pid: pid) {
            let result = axWindow.liveness(pid: pid)
            if result == .cannotComplete { throw AxError.appUnresponsive }
            guard result == .invalidUIElement else {
                Logger.debug { "liveness #\(wid) result=\(result.rawValue) verdict=alive" }
                return
            }
            try confirmAbsentFromApp(wid: wid, pid: pid, trigger: trigger)
        }
    }

    /// Ask the OWNING APP whether it still lists this wid, and act on the answer. Runs on the AX pool.
    ///
    /// Only the cheap published-windows route: the brute-force one is time-budgeted, so on an app with high
    /// AXUIElementIDs it can time out on a window that IS there and hand back the same false "closed" this
    /// guard exists to prevent.
    private static func confirmAbsentFromApp(wid: CGWindowID, pid: pid_t, trigger: LivenessTrigger) throws {
        // A locked screen makes every app publish zero windows, so `.absent` here says "the screen is
        // locked", not "the window is gone" (measured on macOS 26: locking condemned every tracked window
        // 0.7s later, and they stayed gone until the next WindowServer rescan — #6021, which reads as the
        // switcher listing only the frontmost window after a wake). Nothing can be learned in the dark, so
        // throw and let the scheduler re-ask once the screen is back. Only this app-side route is void; the
        // WindowServer half of `reconcileAxElementEnd` keeps answering while locked.
        guard !ScreenLockEvents.isScreenLocked else { throw AxError.appUnresponsive }
        let outcome = WindowElementAcquisition.outcome(for: wid, pid: pid, route: .currentSpaceViaApplicationWindows)
        // Log all three verdicts: a capture where a window vanished needs to show whether this probe ran
        // at all and what it answered.
        Logger.debug { "liveness #\(wid) verdict=\(outcome == .absent ? "DEAD" : outcome == .noAnswer ? "noAnswer" : "staleRef")" }
        // The app never answered, so nothing was learned. Throw rather than condemn: the scheduler retries
        // with backoff, and a window whose app is merely busy stays in the switcher. Reading silence as
        // "the app says this window is gone" is what the second opinion exists to prevent.
        guard outcome != .noAnswer else { throw AxError.appUnresponsive }
        DispatchQueue.main.async {
            guard case let .found(fresh) = outcome else {
                // The route reaches the current Space plus the app's key/main window, so it does not cover
                // an arbitrary other-Space window. It may condemn only when a completed membership
                // observation puts the window inside that scope; a display value borrowed from a tab or
                // guessed at initialization is not evidence that the query covered it. Nor does a hidden
                // app's list cover its windows (`AxElementEndPolicy`).
                let axQueryCoversWindow = Windows.byWindowId[wid].map { window -> Bool in
                    guard !window.application.isHidden,
                          case let .known(ids) = window.spaceMembershipObservation else { return false }
                    return ids.isEmpty || ids.contains { Spaces.visibleSpaces.contains($0) }
                } ?? false
                if !axQueryCoversWindow {
                    Logger.debug { "liveness #\(wid) verdict=absentButOutOfScope — kept" }
                    return
                }
                // Remember the verdict, or the inventory sweep re-acquires this very wid a beat later:
                // CGS keeps listing it and the app can still hand back an element for it (see
                // `widsConfirmedClosed`).
                widsConfirmedClosed.insert(wid)
                #if DEBUG
                Logger.debug { "liveness removal #\(wid) source=\(trigger.rawValue)" }
                #endif
                TrackedWindowStateBridge.dispatch(.livenessConfirmedDead(wid: wid))
                return
            }
            Windows.byWindowId[wid]?.rebindAxElement(fresh)
        }
    }

    /// An app announced one of its window elements (`AxObserverRegistry.windowCreated`). Three things, all
    /// idempotent: make sure the wid is tracked, refresh the cached element with the live one the
    /// notification handed over, and record the tab group it named.
    static func applyObservedWindowCreated(wid: CGWindowID, pid: pid_t, element: AXUIElement,
                                           tabGroup: TabGroupObservation) {
        guard let window = Windows.byWindowId[wid] else {
            // Not tracked yet. The WindowServer's 811 is normally first and discovery is already in flight;
            // this covers what 811 does not emit at all — a retained window shown again, and a background tab
            // becoming selected for the first time.
            let now = ProcessInfo.processInfo.systemUptime
            pendingAxCreations = pendingAxCreations.filter { $0.value.expiresAt > now }
            let expiresAt = now + 2
            pendingAxCreations[wid] = PendingAxCreation(pid: pid, element: element, tabGroup: tabGroup,
                expiresAt: expiresAt)
            DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
                guard pendingAxCreations[wid]?.pid == pid,
                      pendingAxCreations[wid]?.expiresAt == expiresAt else { return }
                pendingAxCreations[wid] = nil
            }
            return discoverWindow(wid)
        }
        guard window.application.pid == pid else { return }
        window.rebindAxElement(element)
        applyObservedTabGroup(wid: wid, pid: pid, observation: tabGroup, source: "axCreated")
    }

    /// **The element every OTHER notification arrives holding, offered to a window that has none.** A
    /// notification is a push: nothing in AppKit's posting path consults a Space, so an app announcing a
    /// window on another Space hands over that window's element even though `kAXWindows` omits it and
    /// `kAXFocusedWindow` / `kAXMainWindow` name a different one. Measured cross-process on macOS 26.6.2:
    /// the element carries the right wid, reads its attributes, and accepts writes for as long as the
    /// window lives. For such a wid this is a free
    /// acquisition on a channel already open, where the alternative is the brute-force sweep.
    ///
    /// **Only for a window with no element**, deliberately. Adopting on every focus change would rebind a
    /// perfectly good element on the hot path and pay the role read below every time, for nothing: a window
    /// AltTab already resolved keeps its element when it moves to another Space. Staleness has its own repair
    /// (`Window.refreshedAxElement`).
    ///
    /// **The role read is not optional.** `_AXUIElementGetWindow` answers with the CONTAINING window's id for
    /// a descendant too, and apps do name descendants: Chrome posts `AXTitleChanged` with an `AXStaticText`
    /// whose wid is its window's. Binding that as the window's element would send every later read and AX
    /// action to a text node. `BruteForceWindowMatch.isTargetWindowRoot` is the same #5849 root check the
    /// sweep applies to its candidates; the wid half is already proven by the caller, the role half is what
    /// this pays one round trip for, and only for windows that have no element at all.
    static func applyObservedElement(wid: CGWindowID, pid: pid_t, element: AXUIElement, source: String) {
        guard pid != getpid(), let window = Windows.byWindowId[wid], window.application.pid == pid,
              window.axUiElement == nil else { return }
        AXCallScheduler.shared.schedule(key: "wid-\(wid)-adopt", context: window.application.debugId, pid: pid) {
            let role = try element.attributes([kAXRoleAttribute], pid: pid).role
            guard BruteForceWindowMatch.isTargetWindowRoot(candidateWid: wid, candidateRole: role,
                targetWid: wid) else { return }
            DispatchQueue.main.async {
                guard let window = Windows.byWindowId[wid], window.application.pid == pid,
                      window.axUiElement == nil else { return }
                Logger.debug { "axAdopt #\(wid) pid=\(pid) src=\(source)" }
                window.rebindAxElement(element)
            }
        }
    }

    private static func consumePendingAxCreation(wid: CGWindowID, pid: pid_t) -> PendingAxCreation? {
        guard let pending = pendingAxCreations.removeValue(forKey: wid), pending.pid == pid,
              pending.expiresAt > ProcessInfo.processInfo.systemUptime else { return nil }
        return pending
    }

    /// A tab group an app named through its own AX notification rather than through the per-show read
    /// (`AxObserverRegistry.readTabGroup`). This is the group's own identity — every window of a native group
    /// hands out the same `AXTabGroup` element while it is the selected tab — arriving at the instant the OS
    /// announces the switch, which is what the reducer otherwise reconstructs from arrival-time pairing.
    /// `source` names the notification that carried the group, because both channels log this same line and a
    /// capture otherwise cannot say whether the create path contributed anything at all.
    static func applyObservedTabGroup(wid: CGWindowID, pid: pid_t, observation: TabGroupObservation,
                                      source: String) {
        guard let window = Windows.byWindowId[wid], window.application.pid == pid else { return }
        // Recorded whatever the answer was, INCLUDING the empty one. "No tab group" is a read that happened,
        // and it is the only thing that moves an app to `AppTabCapability.neverSeenTabGroup` — without it
        // every main-window change on every app would pay the `kAXChildren` walk forever, which is the exact
        // expense `TabReadPolicy` exists to ration.
        noteTabRead(wid: wid, pid: pid, foundTabGroup: observation.titles != nil,
            appWindowSetVersion: Windows.appWindowSetVersion[pid] ?? 0)
        // A completed standalone answer is retained as distinct from unknown, but does not by itself dissolve
        // an existing group (only the selected tab exposes a bar at all). Membership shrinks on positive
        // evidence such as a smaller completed group, Space handover, or window removal.
        Logger.debug { "axTabGroup #\(wid) src=\(source) observation=\(observation)" }
        TrackedWindowStateBridge.dispatch(.titleAndTabsRead(wid: wid, tabGroup: observation,
            reconcileTabs: true, changedSoFar: false))
    }

    /// Physical events and attention signals name specific windows for discovery. Batch their initial query
    /// without a full inventory; `Window.init` seeds the app's per-process focus fact after append.
    private static let discoveryReads = BatchCoalescer<CGWindowID> { wids, finish in
        CGSCallScheduler.run {
            let roots = Dictionary(uniqueKeysWithValues: WindowServerQuery.query(Array(wids)).map { ($0.wid, $0) })
            let chains = wids.map { wid in
                (wid, WindowParentChain.resolve(wid) { wids.contains($0) ? roots[$0] : WindowServerQuery.query([$0]).first })
            }
            DispatchQueue.main.async {
                defer { finish() }
                var requests = [pid_t: [CGWindowID: WsRawWindow]]()
                for (wid, chain) in chains {
                    guard let row = applyDiscoveredChain(wid, chain) else { continue }
                    requests[row.pid, default: [:]][row.wid] = row
                }
                for (pid, rows) in requests { acquireDiscoveredWindows(pid, rows) }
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
        // Opt in HERE, not on the raw 811: the physical acquisition verdict is only known once the
        // query above answers, and subscribing before it put every menu, tooltip and Dock indicator
        // on our per-window stream.
        //
        // The cost is a gap: this wid's per-window events are unheard between its create and this
        // line. MEASURED on macOS 26.5, 25 rapid create/destroy cycles with the WindowServer driven
        // to ~99% CPU by 8 window-list hammers — gap p50 7.2ms, p99 12.7ms, and the WindowServer's
        // first per-window event for a brand-new window never arrived before 7.1ms. A/B against a
        // build that subscribed on the 811 instead: same 54 first-events, same 7.0ms floor, same
        // distribution (p50 34ms), same 49 windows accepted. Nothing measurable is lost in the gap.
        // Re-run that A/B before assuming it still holds on a new macOS.
        //
        // It is also survivable by construction: everything discovery needs is read fresh here, and
        // exact attention arriving inside the gap waits for this wid to have a model object before it
        // commits. The per-app discovery seed covers an already-front app at cold start.
        // Deliberately before the guards below — a window AX rejects must stay subscribed (#5785).
        WindowServerEvents.subscribe(raw.wid)
        // A window kept on WindowServer evidence alone must NOT block its own re-acquisition: it is
        // tracked, so the old "already tracked, nothing to do" guard would leave it unverified and
        // unshown for good. Proceed until AX has described it, not merely until it has an element: an
        // element adopted from a notification (`applyObservedElement`) only had its role read, and skipping
        // here then kept a surface admission rejects on its subrole, e.g. Little Arc's `AXSystemDialog` (#6092).
        return Windows.byWindowId[raw.wid]?.semanticSurface == nil ? raw : nil
    }

    /// The physical batch can contain several roots of the same app, including a root reached
    /// through multiple children. Read the app's published list once. A missing root keeps its
    /// own retry budget and never triggers the inventory's other-Space scan.
    private static func acquireDiscoveredWindows(_ pid: pid_t, _ rows: [CGWindowID: WsRawWindow]) {
        guard let app = findOrCreate(pid) else { return }
        let requested = Set(rows.keys)
        let key = WindowAcquisitionPolicy.discoveryKey(pid, requested)
        AXCallScheduler.shared.schedule(key: key, context: app.debugId, pid: pid, scan: true) {
            let elements = WindowElementAcquisition.published(requested, pid: pid).requested
            DispatchQueue.main.async {
                guard !app.isTerminated else { return }
                for (wid, raw) in rows {
                    guard WindowSurfaceInventory.raw(wid)?.pid == pid,
                          Windows.byWindowId[wid]?.semanticSurface == nil else { continue }
                    guard let element = elements[wid] else {
                        retryAcquisition(wid)
                        continue
                    }
                    acquisitionRetries[wid] = nil
                    addDiscoveredWindow(element, raw, app)
                }
            }
        }
    }

    /// An app describes a window it created a moment ago only once it has set it up. A window opened 7ms
    /// after its app launched read as unavailable 300ms later, and with no later event naming it, it stayed
    /// out of the switcher until the next summon. So the event-driven acquisition is asked again, a bounded
    /// number of times, for as long as the WindowServer lists the wid (`applyDiscoveredChain` stops there).
    private static func retryAcquisition(_ wid: CGWindowID) {
        let attempt = (acquisitionRetries[wid] ?? 0) + 1
        guard attempt <= acquisitionRetryLimit else {
            acquisitionRetries[wid] = nil
            return
        }
        acquisitionRetries[wid] = attempt
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.25 * Double(attempt)) { discoverWindow(wid) }
    }

    /// Each window asks for its own missing tabs. Repeated reads of one tab bar are throttled, while a
    /// second window can use the unused part of the same app's AX traversal budget.
    static func discoverInactiveTabs(_ requesterWid: CGWindowID) {
        guard let window = Windows.byWindowId[requesterWid] else { return }
        window.inactiveTabScan.throttle.throttleOrProceed { [weak window] in
            guard let window, Windows.byWindowId[requesterWid] === window, !window.untrackedTabTitles.isEmpty else { return }
            let app = window.application
            if app.inactiveTabScans.offer(requesterWid) { drainInactiveTabScans(app) }
        }
    }

    private static func drainInactiveTabScans(_ app: Application) {
        while true {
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
                          !window.untrackedTabTitles.isEmpty, window.tabGroupObservation != .standalone else { continue }
                    // Snapshot when the request actually runs. A throttled tail may be three seconds old.
                    let situation = InactiveTabScanHistory.Situation(window.untrackedTabTitles, Windows.appWindowSetVersion[app.pid] ?? 0)
                    guard let slice = window.inactiveTabScan.history.next(for: situation, availableMs: budgetMs,
                        tabGroup: window.tabGroupObservation.token, probeNearBar: app.inactiveTabScans.isFinder, lowestKnownId:
                        Windows.list.lazy.filter { $0.application === app }.compactMap { $0.axUiElement?.id() }.min()) else { continue }
                    scanInactiveTabs(app, requesterWid, window, situation, slice)
                    return
            }
        }
    }

    private typealias TabFrames = (requester: CGRect?, others: [(wid: CGWindowID, frame: CGRect)])

    /// The second real window may be on screen before AltTab tracks it. Use the surface inventory for
    /// ownership, falling back to the live list on the scan worker before the first inventory is ready.
    /// Keep each row's wid: a merged tab may still occupy its own stale surface row.
    private static func tabFrames(_ rows: [WsRawWindow], _ pid: pid_t, _ requesterWid: CGWindowID, _ requester: WsRawWindow?) -> TabFrames {
        (requester?.bounds, rows.compactMap { row in
            guard row.pid == pid, row.wid != requesterWid, WsWindowState.isVisible(row) else { return nil }
            return (row.wid, row.bounds)
        })
    }

    private static func scanInactiveTabs(_ app: Application, _ requesterWid: CGWindowID, _ window: Window,
                                         _ situation: InactiveTabScanHistory.Situation, _ slice: InactiveTabScanHistory.Slice) {
        let pid = app.pid
        let start = slice.start
        let budgetMs = slice.budgetMs
        let tabGroup = window.tabGroupObservation.token
        let batchMatches = app.inactiveTabScans.isFinder
        let tracked = app.inactiveTabScans.trackedIncludingStaged(Set(Windows.byWindowId.keys))
        let published = window.isMinimized ? app.publishedTabCandidates : [:]
        let cached = WindowSurfaceInventory.visibleSurfaces(pid: pid).map { rows in
            tabFrames(rows, pid, requesterWid, WindowSurfaceInventory.raw(requesterWid))
        }
        AXCallScheduler.shared.schedule(key: "pid-\(pid)-tabadopt", context: app.debugId, pid: pid, scan: true) { [weak app, weak window] in
            guard let app else { return }
            let timer = LightweightTimer()
            let frames = cached ?? {
                let rows = WindowServerQuery.query(CGWindow.windows(.optionOnScreenOnly).compactMap { $0.id() })
                return tabFrames(rows, pid, requesterWid, rows.first { $0.wid == requesterWid })
            }()
            Logger.debug { "inactive-tab scan pid:\(pid) from=\(start) requester=#\(requesterWid)@\(String(describing: frames.requester?.origin)) others=\(frames.others.map { "#\($0.wid)@\($0.frame.origin)" })" }
            var matches = [(AXUIElement, WsRawWindow)]()
            let result = AXUIElement.discoverInactiveTabs(pid, published: published, excluding: tracked, titles: situation.titles, from: start,
                                                          preferred: slice.preferred, budgetMs: budgetMs - timer.elapsedMilliseconds) { raw, element, title in
                let wid = raw.wid
                guard raw.pid == pid, !WsWindowState.isVisible(raw),
                      BruteForceWindowMatch.isPlausibleInactiveTab(candidateWid: wid, candidate: raw.bounds,
                          requester: frames.requester, otherWindowsOfApp: frames.others) else { return false }
                let source = published[wid] == nil ? "brute-force" : "AXWindows"
                Logger.debug { "discovered inactive tab via \(source): wid:\(wid) '\(title)' at \(raw.bounds.origin) for #\(requesterWid)" }
                matches.append((element, raw))
                return true
            }
            let elapsed = timer.elapsedMilliseconds
            if result.adopted == 0 {
                Logger.debug { "inactive-tab scan for #\(requesterWid) found nothing in ids \(start)..<\(result.nextId) in \(Int(elapsed))ms" }
            }
            // Acquiring attributes and reading the tab bar compete with ongoing probes in Finder.
            let immediate = batchMatches ? [] : matches
            let staged = batchMatches ? matches : []
            let consumed = published.isEmpty ? [] : matches.map { $0.1.wid }
            DispatchQueue.main.async { [weak app] in
                guard let app else { return }
                for (element, raw) in immediate { addDiscoveredWindow(element, raw, app, adoptedAsInactiveTab: true) }
                app.inactiveTabScans.spent(elapsed)
                for wid in consumed where app.publishedTabCandidates[wid] == published[wid] {
                    app.publishedTabCandidates[wid] = nil
                }
                for (element, raw) in staged {
                    app.inactiveTabScans.stage(raw.wid) { [weak app] in
                        if let app { addDiscoveredWindow(element, raw, app, adoptedAsInactiveTab: true) }
                    }
                }
                window?.inactiveTabScan.history.record(situation, adopted: result.adopted, sweptTo: result.nextId,
                    budgetMs: budgetMs, fallbackAfterMiss: slice.resumeAfterMiss, tabGroup: tabGroup)
                if slice.resumeAfterMiss != nil && result.adopted < situation.titles.count {
                    app.inactiveTabScans.retryAfterProbes(requesterWid)
                }
                if !staged.isEmpty {
                    for other in frames.others where other.frame == frames.requester && Windows.byWindowId[other.wid]?.tabGroupObservation.titles == nil {
                        app.inactiveTabScans.expectBar(other.wid)
                    }
                }
                drainInactiveTabScans(app)
            }
        }
    }

    /// Light per-window AX read for already-tracked windows: the facts the WindowServer genuinely cannot
    /// deliver — title (no WS title-change event), the main-window flag, and tab siblings. Minimized is NOT
    /// among them any more: it is `WsWindowState.minimizedTag`, read from the WS query instead.
    /// Shares the "wid-N-generic" scheduler key with discovery. One read may run while the scheduler retains
    /// only the latest pending request, so backpressure follows the actual AX cost instead of a guessed delay.
    static func refreshWindowTitleAndTabs(_ axWindow: AXUIElement, _ wid: CGWindowID, _ app: Application, _ reconcileTabs: Bool = true) {
        guard app.pid != getpid() else { return }
        // Snapshotted HERE, on main, at issue time. Recording the version the answer lands against instead
        // would mark a window up to date with a window set that changed while its read was in flight.
        let appWindowSetVersionAtRead = Windows.appWindowSetVersion[app.pid] ?? 0
        // A read with no tabs to reconcile exists ONLY to refresh the title, and an app whose observer holds
        // a live `AXTitleChanged` subscription has already pushed it (`applyObservedTitle`). So this is the
        // whole call skipped, not a shortened one: order-in and order-out fire on every minimize, every
        // Space move and every raise, which made them the most frequent AX calls the app issued.
        // Nothing waits on the `.titleAndTabsRead` this skips — it would reconcile no tabs and report no
        // change. The per-show pass takes this same skip, so for an app that pushes titles the title
        // backstop is `TabReadPolicy`'s rolling cursor: the windows it elects for a tab read get their title
        // re-read too, and the rest ride on the push. Narrow on purpose — the gaps a push leaves are an
        // observer rebuild and an element adopted after the fact, both rare, both corrected within a few
        // summons, against a read that would otherwise cost one round trip per window per summon.
        // A window whose AX title is empty gets no push to ride on, so it is read every time.
        guard reconcileTabs || !AxTitleNotificationPolicy.pushCoversTitle(
            appDeliversTitles: AxObserverRegistry.deliversTitles(app.pid),
            axTitleIsEmpty: Windows.byWindowId[wid]?.axTitleIsEmpty ?? false) else { return }
        AXCallScheduler.shared.schedule(key: "wid-\(wid)-generic", context: app.debugId, pid: app.pid, scan: true) { [weak app] in
            guard let app else { return }
            guard wid != 0 else { return }
            // Skip the tab-group read when the caller says not to reconcile tabs (an order-out): an
            // ordered-out window reports its AXTabGroup inconsistently mid-transition, and order-out never
            // changes tab membership anyway. Saves the kAXChildren IPC too.
            let keys = [kAXTitleAttribute, kAXSubroleAttribute, kAXRoleAttribute, kAXMainAttribute]
            let a: AXAttributes
            do {
                a = try axWindow.attributes(keys, pid: app.pid)
            } catch AxError.noAnswer {
                // The element itself could not be messaged — the app answered nothing about a window it is
                // supposed to own. That is the only cheap symptom a CORPSE has, and this pass is the only
                // one that visits every tracked window, so it is where the corpse has to be caught. It is
                // not a verdict: `confirmClosedAfterNoAnswer` re-asks liveness and then asks the app for
                // the wid, and removes only on a real `.absent`. `.appUnresponsive` deliberately keeps
                // propagating so the scheduler retries with backoff instead.
                DispatchQueue.main.async {
                    guard let window = Windows.byWindowId[wid] else { return }
                    confirmClosedAfterNoAnswer(window)
                }
                return
            }
            let tabObservation: TabGroupObservation = reconcileTabs ? axWindow.tabGroupObservation(pid: app.pid) : .unknown
            let title = Window.axOrLiveWindowServerTitle(a.title, wid)
            DispatchQueue.main.async {
                // This read HAPPENED, and "no tab group" is as much of an answer as a group.
                if reconcileTabs, tabObservation != .unknown {
                    if case .group = tabObservation {
                        noteTabRead(wid: wid, pid: app.pid, foundTabGroup: true,
                            appWindowSetVersion: appWindowSetVersionAtRead)
                    } else {
                        noteTabRead(wid: wid, pid: app.pid, foundTabGroup: false,
                            appWindowSetVersion: appWindowSetVersionAtRead)
                    }
                }
                guard let window = Windows.byWindowId[wid] else { return }
                // raw-fact ingestion stays here (bestEffortTitle needs the CG-title fallback IPC); the
                // tab reconcile + re-render decision is the reducer's `.titleAndTabsRead` branch
                let newTitle = window.bestEffortTitle(title)
                let semantic = SemanticSurface(title: newTitle, subrole: a.subrole, role: a.role, isMain: a.isMain)
                guard Windows.reevaluateAdmission(window, semantic) else { return }
                let changed = window.title != newTitle
                if changed { window.title = newTitle; window.lastSearchQuery = nil }
                window.axTitleIsEmpty = a.title?.isEmpty ?? true
                window.isMainWindow = a.isMain ?? false
                TrackedWindowStateBridge.dispatch(.titleAndTabsRead(wid: wid, tabGroup: tabObservation,
                    reconcileTabs: reconcileTabs, changedSoFar: changed))
            }
        }
    }

    /// A title an app PUSHED through its own AX observer (`AxObserverRegistry.refreshTitle`), applied on the
    /// same path a read would take. Before this, `kAXTitleChanged` had no equivalent anywhere in the app and
    /// the title was only as fresh as the last order event or switcher show — the staleness `matchSiblings`
    /// sees when it compares fresh AX tab titles against model window titles.
    /// Throttled separately because its rate is chosen by the observed app, not by AltTab's own reads.
    static func applyObservedTitle(wid: CGWindowID, title: String?) {
        titleThrottler.throttleOrProceed(key: "\(wid)-title") {
            guard let window = Windows.byWindowId[wid] else { return }
            let newTitle = window.bestEffortTitle(title)
            guard window.title != newTitle else { return }
            window.title = newTitle
            window.lastSearchQuery = nil
            TrackedWindowStateBridge.dispatch(.titleAndTabsRead(wid: wid, tabGroup: .unknown,
                reconcileTabs: false, changedSoFar: true))
        }
    }

    /// Whether each app has ever exposed an `AXTabGroup`, and when each window's tabs were last read against
    /// which version of its app's window set. `TabReadPolicy` turns the three into a per-show verdict; see
    /// its Specs for why the blanket per-show read was the wrong size.
    private static var appSawTabGroup = [pid_t: Bool]()
    private static var lastTabRead = [CGWindowID: (generation: UInt64, appWindowSetVersion: UInt64)]()
    private static var tabReadGeneration: UInt64 = 0

    static func forgetTabRead(_ wid: CGWindowID) {
        lastTabRead[wid] = nil
    }

    /// Record what a completed tab read learned. Called for every read that actually looked for tabs, so a
    /// window that answers "no tab group" is as much of an answer as one that answers with tabs.
    static func noteTabRead(wid: CGWindowID, pid: pid_t, foundTabGroup: Bool, appWindowSetVersion: UInt64? = nil) {
        // sticky: an app that has shown a tab group once is a tabbing app even while its current windows
        // happen to have no tabs open
        appSawTabGroup[pid] = (appSawTabGroup[pid] ?? false) || foundTabGroup
        tabReadGeneration &+= 1
        lastTabRead[wid] = (tabReadGeneration, appWindowSetVersion ?? Windows.appWindowSetVersion[pid] ?? 0)
    }

    private static func tabCapability(_ pid: pid_t) -> AppTabCapability {
        guard let saw = appSawTabGroup[pid] else { return .unknown }
        return saw ? .seenTabGroup : .neverSeenTabGroup
    }

    /// Re-read the AX-only facts WindowServer can't deliver, for all tracked windows, in case events were
    /// incomplete: title, the main-window flag, and tab siblings. Geometry/fullscreen/minimized are
    /// WindowServer-maintained (806/807 + the tags), so those are NOT re-read or overwritten here.
    ///
    /// The TAB half is not asked of every window every time — `TabReadPolicy` picks the few that owe an
    /// answer. The TITLE half rides along inside `refreshWindowTitleAndTabs`: every window of an app that
    /// does not push titles, and for an app that does, only the windows the policy elected. So a window this
    /// pass visits costs one round trip or none.
    static func reviewExistingWindows() {
        var reviewable = [(Window, CGWindowID, AXUIElement)]()
        for window in Windows.list {
            guard !window.isWindowlessApp, let wid = window.cgWindowId, let axUiElement = window.axUiElement
                else { continue }
            reviewable.append((window, wid, axUiElement))
        }
        let candidates = reviewable.map { window, wid, _ -> TabReadCandidate in
            let pid = window.application.pid
            let last = lastTabRead[wid]
            return TabReadCandidate(wid: wid, capability: tabCapability(pid),
                appWindowsChangedSinceLastRead: last?.appWindowSetVersion != Windows.appWindowSetVersion[pid] ?? 0,
                lastReadGeneration: last?.generation)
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
            // com.apple.universalcontrol always fails subscribeToNotification. We blacklist it to save resources on everyone's machines
            guard bundleIdentifier != "com.apple.universalcontrol" else { return }
            // classify off-main (process & sysctl IPC), then create on main if it's a real app (#5721).
            // findOrCreate stays synchronous for the rarer AX-event new-pid path (it re-checks the list).
            // `thenMain`, so the verdict is recorded on the thread that owns the table.
            ProcessCallScheduler.isActualApplication(processIdentifier, bundleIdentifier) { isActual in
                guard isActual else {
                    refusedByDiscovery[processIdentifier] = RefusedApplication(bundleId: bundleIdentifier)
                    return
                }
                refusedByDiscovery[processIdentifier] = nil
                createActualApp(runningApp, processIdentifier)
            }
        }
    }

    // The post-classification half of findOrCreate, for the discovery path where classification already
    // ran off-main via ProcessCallScheduler. Runs on main; dedups by pid so it can't race a parallel creation.
    private static func createActualApp(_ runningApp: NSRunningApplication, _ pid: pid_t) {
        guard !(list.contains { $0.pid == pid }) else { return }
        list.append(Application(runningApp, pid: pid))
    }

    static func removeRunningApplications(_ terminatingApps: [NSRunningApplication]) {
        let existingAppsToRemove = list.filter { app in terminatingApps.contains { tApp in app.runningApplication.isEqual(tApp) } }
        let existingWindowstoRemove = Windows.list.filter { window in terminatingApps.contains { tApp in window.application.runningApplication.isEqual(tApp) } }
        if existingAppsToRemove.isEmpty && existingWindowstoRemove.isEmpty { return }
        let pidsToRemove = Set(existingAppsToRemove.map(\.pid) + existingWindowstoRemove.map { $0.application.pid })
        for tApp in terminatingApps {
            let ofQuitApp = Windows.list.filter { $0.application.runningApplication.isEqual(tApp) }
            if !ofQuitApp.isEmpty { Logger.debug { "remove appQuit count=\(ofQuitApp.count) \(ofQuitApp.map { $0.debugId })" } }
            Windows.removeWindows(ofQuitApp, false)
            // processIdentifier may already be -1; identity comparison keeps the tracked pid available for cleanup
            list.removeAll { $0.runningApplication.isEqual(tApp) }
        }
        for pid in pidsToRemove {
            WindowSurfaceInventory.remove(pid: pid)
            AxObserverRegistry.shared.processExited(pid, generation: AttentionEngine.generation(of: pid))
            AttentionEngine.processExited(pid)
            AXCallScheduler.shared.processExited(pid)
            appSawTabGroup[pid] = nil
            Windows.forgetAppWindowSetVersion(pid)
            refusedByDiscovery[pid] = nil
            ApplicationDiscriminator.forgetProcess(pid)
            forgetAcquisitionFailures(pid: pid)
            pendingAxCreations = pendingAxCreations.filter { $0.value.pid != pid }
            pendingAxEnds = pendingAxEnds.filter { $0.value.pid != pid }
            Windows.forgetSurfaceRetirements(pid)
        }
        App.refreshOpenUiAfterExternalEvent([])
    }

    static func refreshBadgesAsync() {
        guard SwitcherSession.isActive else { return }
        dockBadgeThrottler.throttleOrProceed {
            let dockPid = list.first { $0.bundleIdentifier == "com.apple.dock" }?.pid
            AXCallScheduler.shared.schedule(key: "badges", context: "badges", pid: dockPid) {
                guard let dockPid,
                    let axDockChildren = try AXUIElementCreateApplication(dockPid).attributes([kAXChildrenAttribute]).children,
                    let axListAttrs = (axDockChildren.lazy.compactMap { try? $0.attributes([kAXRoleAttribute, kAXChildrenAttribute]) }.first { $0.role == kAXListRole }),
                    let axListChildren = axListAttrs.children else { return }
                // `try?` per item, deliberately: one Dock tile that fails to answer skips itself rather than
                // aborting the whole badge refresh.
                let axAppDockItemUrlAndLabel: [(URL?, String?)] = axListChildren.compactMap {
                    guard let a = try? $0.attributes([kAXSubroleAttribute, kAXIsApplicationRunningAttribute, kAXURLAttribute, kAXStatusLabelAttribute]),
                          a.subrole == kAXApplicationDockItemSubrole, a.appIsRunning ?? false else { return nil }
                    return (a.url, a.statusLabel)
                }
                guard !axAppDockItemUrlAndLabel.isEmpty else { return }
                DispatchQueue.main.async {
                    guard SwitcherSession.isActive else { return }
                    refreshBadges_(axAppDockItemUrlAndLabel)
                }
            }
        }
    }

    static func refreshBadges_(_ items: [(URL?, String?)]) {
        Windows.list.enumerated().forEach { (i, window) in
            let view = TilesView.recycledViews[i]
            if let app = findOrCreate(window.application.pid) {
                if app.activationPolicy == .regular,
                   let matchingItem = (items.first { $0.0 == app.bundleURL }),
                   let label = matchingItem.1 {
                    app.dockLabel = label
                    view.updateDockLabelIcon(label)
                } else {
                    app.dockLabel = nil
                    assignIfDifferent(&view.dockLabelIcon.isHidden, true)
                }
            }
        }
    }

    static func knownPid(_ runningApp: NSRunningApplication) -> pid_t? {
        let trackedPid = list.first { $0.runningApplication.isEqual(runningApp) }?.pid
        return ApplicationPidResolver.resolve(discoveredPid: trackedPid, reportedPid: runningApp.processIdentifier)
    }

    @discardableResult
    static func findOrCreate(_ pid: pid_t, evidence: ApplicationAdmissionEvidence = .discovery) -> Application? {
        if let app = (list.first { $0.pid == pid }) { return app }
        // A WindowServer row can name pid 0 (no owner). Asking LaunchServices about it fails 1,078 times a
        // pass and can never do anything else.
        guard pid > 0 else { return nil }
        guard let runningApp = NSRunningApplication(processIdentifier: pid) else {
            Logger.debug { "NSRunningApplication init failed for pid:\(pid)" }
            return nil
        }
        // Asked with the bundle id in hand, so a reused pid misses and is classified properly. The lookup
        // above is a LaunchServices read AppKit already caches; what the refusal saves is the process and
        // sysctl IPC below.
        guard !ApplicationVerdictCache.refusalStillAnswers(refusedByDiscovery[pid],
                  bundleId: runningApp.bundleIdentifier, evidence: evidence) else { return nil }
        guard ApplicationDiscriminator.isActualApplication(pid, runningApp.bundleIdentifier, evidence: evidence) else {
            if evidence == .discovery {
                refusedByDiscovery[pid] = RefusedApplication(bundleId: runningApp.bundleIdentifier)
            }
            return nil
        }
        refusedByDiscovery[pid] = nil
        let app = Application(runningApp, pid: pid)
        list.append(app)
        return app
    }

    static func updateAppIcons() {
        for app in list {
            BackgroundWork.screenshotsQueue.addOperation { [weak app] in
                guard let app else { return }
                let r = Application.appIconWithoutPadding(app.runningApplication.icon)
                DispatchQueue.main.async { [weak app] in
                    app?.icon = r?.image
                    app?.iconSourcePixels = r?.sourcePixels
                }
            }
        }
    }
}
