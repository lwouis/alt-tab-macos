class CliEvents {
    private static var messagePort: CFMessagePort?
    static let portName = "\(App.bundleIdentifier).cli"

    static func observe() {
        guard messagePort == nil else { return }
        var context = CFMessagePortContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        if let messagePort = CFMessagePortCreateLocal(nil, portName as CFString, handleEvent, &context, nil),
           let source = CFMessagePortCreateRunLoopSource(nil, messagePort, 0) {
            self.messagePort = messagePort
            CFRunLoopAddSource(BackgroundWork.cliEventsThread.runLoop, source, .commonModes)
        } else {
            Logger.error { "Can't listen on message port. Is another AltTab already running?" }
        }
    }

    static func stop() {
        if let messagePort { CFMessagePortInvalidate(messagePort) }
        messagePort = nil
    }

    /// Returning nil is not an error the caller can see: a NULL from a message-port callback arrives as a
    /// zero-byte reply, so the CLI prints an empty line and exits 0, exactly like a healthy call. Every
    /// way out therefore says in the log what it could not do.
    private static let handleEvent: CFMessagePortCallBack = { (_: CFMessagePort?, _: Int32, _ data: CFData?, _: UnsafeMutableRawPointer?) in
        Logger.debug { "" }
        guard let data, let message = String(data: data as Data, encoding: .utf8) else {
            Logger.error { "Failed to decode message" }
            return nil
        }
        Logger.info { message }
        let output = CliServer.executeCommandAndSendReponse(message)
        do {
            let reply = try CliServer.jsonEncoder.encode(output)
            Logger.debug { "replying \(reply.count) bytes to \(message): \(String(data: reply.prefix(60), encoding: .utf8) ?? "?")" }
            return Unmanaged.passRetained(reply as CFData)
        } catch {
            Logger.error { "Failed to encode the response to \(message): \(error)" }
            return nil
        }
    }
}

class CliServer {
    /// `JSONEncoder` refuses a NaN or an infinite `Double` by default. Window geometry comes from AX and
    /// can be either, and one such window would otherwise make every response fail to encode for as long
    /// as it exists — silently, since the client cannot tell a failed reply from an empty one.
    static let jsonEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.nonConformingFloatEncodingStrategy = .convertToString(
            positiveInfinity: "inf", negativeInfinity: "-inf", nan: "nan")
        return encoder
    }()
    static let error = "error"
    static let noOutput = "noOutput"
    #if DEBUG
    private(set) static var qaSelectionCommitCount = 0
    private(set) static var qaLastSelectionCommitWid: CGWindowID?

    static func recordSelectionCommit(_ wid: CGWindowID?) {
        qaSelectionCommitCount += 1
        qaLastSelectionCommitWid = wid
    }
    #endif

    // main.sync is safe here: the main thread never synchronously waits on the CLI thread
    static func executeCommandAndSendReponse(_ rawValue: String) -> Codable {
        var output: Codable = ""
        DispatchQueue.main.sync {
            output = executeCommandAndSendReponse_(rawValue)
        }
        return output
    }

    private static func executeCommandAndSendReponse_(_ rawValue: String) -> Codable {
        if rawValue == "--list" {
            return JsonWindowList(windows: Windows.list
                .filter { !$0.isWindowlessApp }
                .map { JsonWindow(id: $0.cgWindowId, title: $0.title) }
            )
        }
        if rawValue == "--detailed-list" {
            return JsonWindowFullList(windows: Windows.list
                .filter { !$0.isWindowlessApp }
                .map {
                    JsonWindowFull(
                        id: $0.cgWindowId,
                        title: $0.title,
                        appName: $0.application.localizedName,
                        appBundleId: $0.application.bundleIdentifier,
                        spaceIndexes: $0.spaceIndexes,
                        lastFocusOrder: AttentionEngine.switcherOrder($0),
                        creationOrder: $0.creationOrder,
                        isTabbed: $0.isTabbed,
                        isHidden: $0.isHidden,
                        isFullscreen: $0.isFullscreen,
                        isMinimized: $0.isMinimized,
                        isOnAllSpaces: $0.isOnAllSpaces,
                        position: $0.position,
                        size: $0.size
                    )
                }
            )
        }
        #if DEBUG
        if rawValue == "--qa-state" || rawValue == "--qa-model" {
            return qaState(includeApps: rawValue == "--qa-state")
        }
        if rawValue == "--qa-repeat-selection" {
            let selected = SwitcherSession.current.flatMap { $0.gridIsPresented ? $0.selectedIndex : nil }
            let walkable = selected.map { Windows.list.dropFirst($0 + 1).filter(Windows.shouldDisplay).count } ?? 0
            return QaRepeatSelection(selectedIndex: selected, walkable: walkable)
        }
        if let reply = QaLifecycle.command(rawValue) { return reply }
        if rawValue.hasPrefix("--qa-defer-repaints=") {
            let ms = Int(rawValue.dropFirst("--qa-defer-repaints=".count)) ?? 0
            App.deferRepaintsForQa(min(5000, max(0, ms)))
            return noOutput
        }
        if rawValue == "--qa-hold-focus-verification" {
            FocusIntents.shared.holdNextVerificationForQa()
            return noOutput
        }
        if rawValue == "--qa-resume-focus-verification" {
            FocusIntents.shared.resumeVerificationForQa()
            return noOutput
        }
        if rawValue.hasPrefix("--qa-delay-focus-verification=") {
            let milliseconds = Int(rawValue.dropFirst("--qa-delay-focus-verification=".count)) ?? 0
            FocusIntents.shared.delayNextVerificationForQa(milliseconds)
            return noOutput
        }
        if rawValue == "--qa-refuse-next-focus" {
            FocusIntents.shared.refuseNextForQa()
            Logger.info { "QA: refusing the next focus" }
            return noOutput
        }
        if rawValue == "--qa-drop-next-discovery", #available(macOS 26.0, *) {
            WindowCaptureScreenshots.dropNextDiscoveryForQa()
            return noOutput
        }
        // The visual non-regression test opening each window, sheet, popover, alert and menu in turn.
        if let reply = QaSurfaces.command(rawValue) {
            return reply
        }
        // The provider timeline, drained rather than read: each record is reported exactly once, so a test
        // gets the events of its own session and not the whole run's backlog. The harness writes them out as
        // NDJSON (`TrackingTelemetryNdjson`).
        if rawValue == "--qa-telemetry" {
            return QaTelemetryDrain(v: TrackingTelemetryState.schemaVersion,
                records: TrackingTelemetryRecorder.drain())
        }
        if rawValue.hasPrefix("--qa-delay-ws-destroy=") {
            let raw = rawValue.dropFirst("--qa-delay-ws-destroy=".count)
            guard raw.isEmpty || UInt32(raw).map({ $0 > 0 }) == true else { return error }
            WindowServerEvents.delayNextDestructionForQa = UInt32(raw)
            return noOutput
        }
        // **Fault injection: make an app look like one that never announces its window closes.** Takes a
        // comma-separated pid list and REPLACES the muted set; an empty value clears it. Its
        // `elementDestroyed` deliveries are then dropped on arrival, so the app never proves it delivers and
        // every close of its windows falls back to the WindowServer's order-out probe. The fallback has no
        // other way to be exercised — see `AxObserverRegistry.mutedDestroyPids` for why no real app can be
        // asked to behave this way on demand.
        if rawValue.hasPrefix("--qa-mute-ax-destroys=") {
            let raw = rawValue.dropFirst("--qa-mute-ax-destroys=".count)
            let pids = Set(raw.split(separator: ",").compactMap { pid_t($0.trimmingCharacters(in: .whitespaces)) })
            AxObserverRegistry.muteDestroys(pids: pids)
            Logger.info { "QA: muting ax destroys for \(pids.isEmpty ? "no pids" : "\(pids.sorted())")" }
            return noOutput
        }
        if rawValue == "--qa-defer-modifiers" {
            KeyboardEvents.deferredModifiersForQA = []
            return noOutput
        }
        if rawValue == "--qa-deliver-modifiers" {
            return KeyboardEvents.deliverDeferredModifiersForQA()
        }
        // **Fault injection: hold the main thread for a while.** Takes milliseconds, and returns before the
        // stall starts so the caller can post events into it. Keyboard events keep arriving throughout — the
        // Carbon hotkeys queue on the main run loop, the `.flagsChanged` tap keeps running on its own thread
        // — and what they look like when main comes back is the thing under test.
        //
        // The machine does this on its own, rarely: on 2026-09-15 a 450ms gap under load made two alt-tab
        // pairs arrive back to back and AltTab committed the wrong window. Waiting for that to happen again
        // is not a test, so the gap is posed here instead. Nothing else can pose it: every other path into
        // main is work AltTab would also have to do, which changes what the events land on.
        if rawValue.hasPrefix("--qa-stall-main=") {
            let ms = Int(rawValue.dropFirst("--qa-stall-main=".count)) ?? 0
            Logger.info { "QA: stalling main for \(ms)ms" }
            DispatchQueue.main.async { Thread.sleep(forTimeInterval: Double(ms) / 1000) }
            return noOutput
        }
        if rawValue.hasPrefix("--qa-mark=") {
            let mark = String(rawValue.dropFirst("--qa-mark=".count))
            Logger.info { "QAMARK \(mark)" }
            return noOutput
        }
        #endif
        if rawValue.hasPrefix("--focus="),
           let id = CGWindowID(rawValue.dropFirst("--focus=".count)), let window = (Windows.list.first { $0.cgWindowId == id }) {
            window.focus()
            return noOutput
        }
        if rawValue.hasPrefix("--focusUsingLastFocusOrder="),
           let lastFocusOrder = Int(rawValue.dropFirst("--focusUsingLastFocusOrder=".count)), let window = (Windows.list.first { AttentionEngine.switcherOrder($0) == lastFocusOrder }) {
            window.focus()
            return noOutput
        }
        if rawValue.hasPrefix("--show="),
           let shortcutIndex = Int(rawValue.dropFirst("--show=".count)), (0..<Preferences.shortcutCount).contains(shortcutIndex) {
            App.showUi(shortcutIndex)
            return noOutput
        }
        // The counterpart to `--show=`, for automated runs. `--show=` opens the switcher WITHOUT making
        // AltTab the active app (no modifier is held, nothing activates us), and in that state Esc can
        // only arrive through the global cghid tap — the local monitor never sees it, because local
        // monitors only get events aimed at their own app. So a synthetic Esc is not a reliable way for
        // the harness to close what `--show=` opened, and when it failed the whole suite cascaded: the
        // switcher stayed up, later tests died in their setup, and it was written up as a product bug
        // before the maintainer showed a real keyboard never reproduces it. Dismissal the harness drives
        // itself, so a test that is not ABOUT Esc cannot be derailed by it.
        if rawValue == "--hide" {
            App.hideUi()
            return noOutput
        }
        return error
    }

    #if DEBUG
    /// Read-only snapshot of everything the switcher would decide, without showing the UI. Exists for the
    /// automated runs: a live assertion oracle that costs one IPC round-trip instead of
    /// parsing debug logs or screenshotting tiles. Mutates nothing — `shown` is computed into a local, not
    /// written to `Window.shouldShowTheUser`, and the list is not sorted.
    private static func qaState(includeApps: Bool) -> Codable {
        let filters = WindowFilters.snapshot()
        let frontmostPid = Applications.frontmostPid
        let visibleSpaceIds = Spaces.visibleSpaces
        let windows = Windows.list.enumerated().map { (i, w) -> QaWindow in
            let wid = w.cgWindowId
            let shown = Windows.shouldShowTheUser(w, filters)
            return QaWindow(
                index: i,
                wid: wid,
                title: w.title,
                app: w.application.runningApplication.localizedName,
                bundleId: w.application.bundleIdentifier,
                pid: w.application.pid,
                shown: shown,
                tabbed: w.isTabbed,
                groupId: wid.flatMap { TabGroups.groupId(of: $0) },
                siblings: w.tabbedSiblingWids,
                isGroupRepresentative: wid.flatMap { w2 in TabGroups.groupId(of: w2).map { TabGroups.representativeByGroup[$0] == w2 } } ?? false,
                tabCount: w.tabCount,
                phantom: w.isPhantom,
                phantomLatch: w.cgsPhantomLatch,
                orderedIn: w.isOrderedIn,
                alpha: w.alpha,
                held: wid.map { Windows.windowsHeldVisibleForTab.contains($0) } ?? false,
                fullscreen: w.isFullscreen,
                fullscreenMirrored: w.isFullscreenMirrored,
                minimized: w.isMinimized,
                appHidden: w.isHidden,
                windowless: w.isWindowlessApp,
                focused: w.application.pid == frontmostPid && w.application.focusedWindow === w,
                isMainWindow: w.state.isMainWindow,
                spaceIds: w.spaceIds,
                spaceIndexes: w.spaceIndexes,
                spaceIsBorrowed: w.spaceIsBorrowed,
                screenId: w.screenId as String?,
                lastFocusOrder: AttentionEngine.switcherOrder(w),
                confirmedFocusOrder: w.lastFocusOrder,
                creationOrder: w.creationOrder,
                focusedAt: w.focusedAt,
                position: w.position,
                size: w.size,
                trackingSource: w.isWindowlessApp ? nil : w.trackingSource.rawValue,
                axHash: w.axUiElement.map { Int(CFHash($0) % 100000) })
        }
        let groups = TabGroups.membersByGroup.map {
            QaGroup(groupId: $0.key, members: $0.value, representative: TabGroups.representativeByGroup[$0.key])
        }.sorted { $0.groupId < $1.groupId }
        #if DEBUG
        let selectionCommitCount: Int? = qaSelectionCommitCount
        let lastSelectionCommitWid = qaLastSelectionCommitWid
        #else
        let selectionCommitCount: Int? = nil
        let lastSelectionCommitWid: CGWindowID? = nil
        #endif
        return QaState(
            at: Date().timeIntervalSince1970,
            frontmostPid: frontmostPid,
            frontmostApp: NSWorkspace.shared.frontmostApplication?.localizedName,
            pidUnderCursor: filters.pidUnderCursor,
            currentSpaceId: Spaces.currentSpaceId,
            currentSpaceIndex: Spaces.currentSpaceIndex,
            visibleSpaceIds: visibleSpaceIds,
            allSpaces: Spaces.idsAndIndexes.map { QaSpace(id: $0.0, index: $0.1) },
            screens: qaScreens(),
            missionControl: MissionControl.state().rawValue,
            switcherVisible: SwitcherSession.isActive,
            previewWid: PreviewPanel.qaWindowId,
            previewPixelSize: PreviewPanel.qaPixelSize,
            selectedIndex: SwitcherSession.current?.selectedIndex,
            selectionCommitCount: selectionCommitCount,
            lastSelectionCommitWid: lastSelectionCommitWid,
            hoveredIndex: SwitcherSession.current?.hoveredIndex,
            windowControlsWid: windowControlsWid(),
            heldWids: Array(Windows.windowsHeldVisibleForTab),
            recentlyCreatedWids: Array(Windows.recentlyCreatedWindows),
            // Looking up every running app name dominates the snapshot. Only the full request needs the roster.
            apps: includeApps ? Applications.list.map {
                QaApp(pid: $0.pid, name: $0.runningApplication.localizedName, bundleId: $0.bundleIdentifier, hidden: $0.isHidden)
            } : nil,
            groups: groups,
            windows: windows,
            tiles: renderedTiles(),
            layout: renderedLayout(),
            tracking: TrackingTelemetryRecorder.state.summary(),
            pendingWork: AXCallScheduler.shared.pendingCallCount + CGSCallScheduler.pendingCallCount)
    }

    private struct QaRepeatSelection: Codable {
        let selectedIndex: Int?
        let walkable: Int
    }

    private static func windowControlsWid() -> CGWindowID? {
        guard SwitcherSession.isActive, TilesView.thumbnailOverView.isShowingWindowControls else { return nil }
        return TilesView.thumbnailOverView.closeButton.window_?.cgWindowId
    }

    private static func qaScreens() -> [QaScreen] {
        let preferredUuid = NSScreen.preferred.cachedUuid()
        return NSScreen.screens.compactMap { screen in
            guard let uuid = screen.cachedUuid() else { return nil }
            return QaScreen(uuid: uuid as String, frame: screen.frame,
                spaceIds: Spaces.screenSpacesMap[uuid] ?? [],
                isPreferred: uuid == preferredUuid)
        }
    }

    /// What the tiles on screen are CURRENTLY showing, as opposed to what the model says they should show.
    /// The two are the same only if every model flip that happens while the panel is open also asks for a
    /// repaint — and one that didn't is a bug the user sees and no model-side oracle can: un-minimizing a
    /// window from the open switcher left the minimized indicator on its tile until the panel was closed
    /// and reopened. Read straight off the laid-out `TileView`s, so it reports the last frame drawn.
    private static func renderedTiles() -> [QaTile] {
        guard SwitcherSession.isActive else { return [] }
        return TilesView.recycledViews.enumerated().compactMap { (i, view) -> QaTile? in
            guard view.frame != .zero, let window = view.window_ else { return nil }
            let icons = view.statusIcons.icons
            let frame = view.frame
            let badge = view.dockLabelIcon
            return QaTile(index: i, wid: window.cgWindowId, title: window.title,
                app: window.application.runningApplication.localizedName,
                minimizedIcon: icons[StatusIconsView.minimizedIdx].visible,
                fullscreenIcon: icons[StatusIconsView.fullscreenIdx].visible,
                appHiddenIcon: icons[StatusIconsView.hiddenIdx].visible,
                spaceIcon: icons[StatusIconsView.spaceIdx].visible,
                dockLabel: badge.isHidden ? nil : badge.text,
                dockLabelAccessibility: badge.isHidden ? nil : badge.accessibilityLabel(),
                dockLabelHeight: badge.isHidden ? nil : badge.frame.height,
                appIconHeight: view.appIcon.frame.height,
                thumbnailPixelSize: window.thumbnail?.size(),
                expectedThumbnailPixelSize: expectedThumbnailPixelSize(window),
                thumbnailSize: view.thumbnail.isHidden ? nil : view.thumbnail.frame.size,
                x: frame.origin.x, y: frame.origin.y, w: frame.size.width, h: frame.size.height,
                thumbY: view.thumbnail.frame.origin.y, labelY: view.label.frame.origin.y,
                visibleLabelX: view.label.isHidden ? nil : view.label.frame.minX, visibleLabelWidth: view.label.isHidden ? nil : view.label.frame.width,
                row: window.rowIndex ?? -1,
                pointerTarget: pointerTarget(view))
        }
    }

    /// The tile's centre where a synthetic pointer event would land on it: CGEvent space, origin at the
    /// top-left of the primary screen, unlike the bottom-left origin of the Cocoa frame it converts from.
    private static func pointerTarget(_ view: TileView) -> CGPoint? {
        guard let panel = view.window, let primary = NSScreen.screens.first else { return nil }
        let inPanel = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let onScreen = panel.convertPoint(toScreen: inPanel)
        return CGPoint(x: onScreen.x, y: primary.frame.height - onScreen.y)
    }

    /// The pixel size a thumbnail capture of this window should measure right now, from the same
    /// `capturePixelSize` the capture request is configured with. Reported next to the size the last
    /// capture actually came back with, so a harness can judge the capture path without knowing the
    /// thumbnail-scale arithmetic. Sized from the area the last capture covered, which a sheet hanging past
    /// the window makes larger than the window (`CaptureArea`).
    private static func expectedThumbnailPixelSize(_ window: Window) -> CGSize? {
        guard let size = window.thumbnailArea?.size else { return nil }
        return WindowThumbnails.capturePixelSize(size, WindowThumbnails.captureScaleFactor(window), false)
    }

    /// The panel-wide numbers every tile is placed from. `labelHeight` is the one #6010 moved: it is meant
    /// to be the font's line height and nothing else, so a test can compare it against a run whose titles
    /// hold no line breaks.
    private static func renderedLayout() -> QaLayout? {
        guard SwitcherSession.isActive else { return nil }
        return QaLayout(labelHeight: TilesView.layoutCache.labelHeight,
            thumbnailsWidth: TilesView.thumbnailsWidth, thumbnailsHeight: TilesView.thumbnailsHeight,
            rowCount: TilesView.rows.filter { !$0.isEmpty }.count)
    }

    private struct QaLayout: Codable {
        var labelHeight: CGFloat
        var thumbnailsWidth: CGFloat
        var thumbnailsHeight: CGFloat
        var rowCount: Int
    }

    private struct QaState: Codable {
        var supportsQaModel = true
        var at: TimeInterval
        var frontmostPid: pid_t?
        var frontmostApp: String?
        /// The app the "App under the cursor" scope resolved, as of the press when the switcher is open. Nil
        /// under any other scope.
        var pidUnderCursor: pid_t?
        var currentSpaceId: UInt64
        var currentSpaceIndex: Int
        var visibleSpaceIds: [UInt64]
        var allSpaces: [QaSpace]
        var screens: [QaScreen]
        /// What the app believes Mission Control, App Exposé or Show Desktop is doing, as the notification
        /// name `MissionControlState` carries. Two decisions hang off it — whether the pre-show refresh is
        /// skipped, and whether a pick may focus — and nothing else reports it.
        var missionControl: String
        var switcherVisible: Bool
        var previewObservation = true
        var previewWid: CGWindowID?
        var previewPixelSize: CGSize?
        var selectedIndex: Int?
        /// DEBUG builds count the selections handed to the focus path. The QA harness snapshots the count
        /// before injecting input, so it can judge a release after the switcher has correctly closed.
        var selectionCommitCount: Int?
        var lastSelectionCommitWid: CGWindowID?
        /// The tile under the pointer, and the window the traffic lights drawn over it act on (nil: none
        /// shown). The two must move together: controls left on a tile that now draws another window would
        /// close the wrong one.
        var hoveredIndex: Int?
        var windowControlsWid: CGWindowID?
        var heldWids: [CGWindowID]
        var recentlyCreatedWids: [CGWindowID]
        var apps: [QaApp]?
        var groups: [QaGroup]
        var windows: [QaWindow]
        /// empty while the switcher is closed — there is nothing drawn to report
        var tiles: [QaTile]
        /// nil while the switcher is closed, for the same reason
        var layout: QaLayout?
        /// provider health and the last committed attention decision (`TrackingTelemetryState`)
        var tracking: TrackingTelemetrySummary
        /// AX and CGS calls not answered yet. A launch scan finds a window before it has read what kind of
        /// window it is, so a window list that stopped changing is not yet a complete model; the reads still
        /// out are counted here. Their answers are applied on main after the count drops.
        var pendingWork: Int
    }

    private struct QaTelemetryDrain: Codable {
        var v: Int
        var records: [TelemetryRecord]
    }

    private struct QaTile: Codable {
        var index: Int
        var wid: CGWindowID?
        var title: String
        var app: String?
        var minimizedIcon: Bool
        var fullscreenIcon: Bool
        var appHiddenIcon: Bool
        var spaceIcon: Bool
        /// The Dock badge as DRAWN on the tile, nil when the badge view is hidden. `dockLabelAccessibility`
        /// is the VoiceOver text next to it, which differs for a numeric and a non-numeric label
        /// (`TileView.getAccessibilityTextForBadge`).
        var dockLabel: String?
        var dockLabelAccessibility: String?
        /// The badge's drawn height next to the app icon's, so a test can judge the badge against the icon it sits on.
        var dockLabelHeight: CGFloat?
        var appIconHeight: CGFloat
        /// The pixel size of the window's last accepted capture (nil: never captured, so the tile shows the
        /// app icon), and the size a capture should come back with now (nil: no window geometry). The
        /// ScreenCaptureKit path is configured with the second, so the two differ by at most a pixel or two
        /// when the capture path works.
        var thumbnailPixelSize: CGSize?
        var expectedThumbnailPixelSize: CGSize?
        /// The thumbnail as drawn on the tile, in points (nil: thumbnails hidden in this style). Its shape
        /// should be the capture's: a tile shaped after the window alone while the capture also holds an
        /// overflowing sheet shows the picture squashed or beside an empty band.
        var thumbnailSize: CGSize?
        /// **The laid-out geometry, so a test can judge the GRID and not just the list.** The tile's own
        /// frame moves when the row height is wrong (titles / appIcons styles), and the thumbnail's origin
        /// inside it moves when only the label metric is wrong (thumbnails style) — which is the shape of
        /// #6010 and is invisible in every other field here.
        var x: CGFloat
        var y: CGFloat
        var w: CGFloat
        var h: CGFloat
        var thumbY: CGFloat
        var labelY: CGFloat
        var visibleLabelX: CGFloat?
        var visibleLabelWidth: CGFloat?
        var row: Int
        /// Where to post a pointer event to land on the tile (`pointerTarget`); nil when it is not on screen.
        var pointerTarget: CGPoint?
    }

    private struct QaSpace: Codable {
        var id: UInt64
        var index: Int
    }

    /// The screen⇄Space map the `screensToShow: showing AltTab` filter is judged against
    /// (`Spaces.screenSpacesMap`), plus which screen that filter currently prefers. A window whose
    /// `spaceIds` name no Space of the preferred screen is hidden by that filter, and the two halves
    /// of that verdict were previously invisible here (#6021).
    private struct QaScreen: Codable {
        var uuid: String
        var frame: CGRect
        var spaceIds: [UInt64]
        var isPreferred: Bool
    }

    private struct QaApp: Codable {
        var pid: pid_t
        var name: String?
        var bundleId: String?
        var hidden: Bool
    }

    private struct QaGroup: Codable {
        var groupId: Int
        var members: [CGWindowID]
        var representative: CGWindowID?
    }

    private struct QaWindow: Codable {
        var index: Int
        var wid: CGWindowID?
        var title: String
        var app: String?
        var bundleId: String?
        var pid: pid_t
        var shown: Bool
        var tabbed: Bool
        var groupId: Int?
        var siblings: [CGWindowID]?
        var isGroupRepresentative: Bool
        var tabCount: Int
        var phantom: Bool
        var phantomLatch: Bool
        /// The two WindowServer facts the phantom verdict reads, as last recorded.
        var orderedIn: Bool
        var alpha: Float
        var held: Bool
        var fullscreen: Bool
        var fullscreenMirrored: Bool
        var minimized: Bool
        var appHidden: Bool
        var windowless: Bool
        var focused: Bool
        var isMainWindow: Bool
        var spaceIds: [UInt64]
        var spaceIndexes: [Int]
        var spaceIsBorrowed: Bool
        var screenId: String?
        var lastFocusOrder: Int
        var confirmedFocusOrder: Int
        var creationOrder: Int
        var focusedAt: TimeInterval
        var position: CGPoint?
        var size: CGSize?
        var trackingSource: String?
        var axHash: Int?
    }
    #endif

    private struct JsonWindowList: Codable {
        var windows: [JsonWindow]
    }

    private struct JsonWindow: Codable {
        var id: CGWindowID?
        var title: String
    }

    private struct JsonWindowFullList: Codable {
        var windows: [JsonWindowFull]
    }

    private struct JsonWindowFull: Codable {
        var id: CGWindowID?
        var title: String
        // -- additional properties
        var appName: String?
        var appBundleId: String?
        var spaceIndexes: [SpaceIndex]
        var lastFocusOrder: Int
        var creationOrder: Int
        var isTabbed: Bool
        var isHidden: Bool
        var isFullscreen: Bool
        var isMinimized: Bool
        var isOnAllSpaces: Bool
        var position: CGPoint?
        var size: CGSize?
    }
}

class CliClient {
    static func detectCommand() -> String? {
        let args = CommandLine.arguments
        if args.count == 2 && !args[1].starts(with: "--logs=") {
            if args[1] == "--list" || args[1] == "--detailed-list" || args[1] == "--hide" || args[1].hasPrefix("--focus=") || args[1].hasPrefix("--focusUsingLastFocusOrder=") || args[1].hasPrefix("--show=") {
                return args[1]
            }
            #if DEBUG
            if args[1] == "--qa-state" || args[1] == "--qa-repeat-selection" || args[1] == "--qa-telemetry" || args[1].hasPrefix("--qa-mark=") {
                return args[1]
            }
            #endif
        }
        return nil
    }

    /// Every failure exits non-zero and says which one it was, on stderr so it cannot be mistaken for the
    /// answer. Silence on stdout with exit 0 means one thing only: the command ran and has no output.
    /// A reply of zero bytes is a failure, not an answer — that is what the callback returning NULL looks
    /// like from here, and reading it as success is what let a broken port pass for a healthy one.
    static func sendCommandAndProcessResponse(_ command: String) {
        do {
            let serverPortClient = try CFMessagePortCreateRemote(nil, CliEvents.portName as CFString).unwrapOrThrow()
            let data = try command.data(using: .utf8).unwrapOrThrow()
            var returnData: Unmanaged<CFData>?
            let status = CFMessagePortSendRequest(serverPortClient, 0, data as CFData, 2, 2, CFRunLoopMode.defaultMode.rawValue, &returnData)
            guard let responseData = returnData?.takeRetainedValue() as Data?, !responseData.isEmpty else {
                fail("AltTab did not answer \(command) (CFMessagePortSendRequest status \(status), "
                    + "\(returnData == nil ? "no reply" : "empty reply"))")
            }
            guard let response = String(data: responseData, encoding: .utf8) else {
                fail("AltTab's answer to \(command) is \(responseData.count) bytes that are not text")
            }
            guard response != "\"\(CliServer.error)\"" else {
                fail("Couldn't execute command. Is it correct?")
            }
            if response != "\"\(CliServer.noOutput)\"" {
                print(response)
            }
            exit(0)
        } catch {
            fail("AltTab.app needs to be running for CLI commands to work")
        }
    }

    private static func fail(_ message: String) -> Never {
        FileHandle.standardError.write(Data((message + "\n").utf8))
        exit(1)
    }
}
