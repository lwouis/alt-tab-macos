enum CliEvents {
    private static var messagePort: CFMessagePort?
    static let portName = "\(App.bundleIdentifier).cli"

    static func observe() {
        if let messagePort, CFMessagePortIsValid(messagePort) { return }
        messagePort = nil
        var context = CFMessagePortContext(version: 0, info: nil, retain: nil, release: nil, copyDescription: nil)
        guard let port = CFMessagePortCreateLocal(nil, portName as CFString, handleEvent, &context, nil) else {
            Logger.error { "Can't listen on message port. Is another AltTab already running?" }
            return
        }
        guard let source = CFMessagePortCreateRunLoopSource(nil, port, 0),
              let loop = BackgroundWork.cliEventsThread?.runLoop else {
            CFMessagePortInvalidate(port)
            Logger.error { "Couldn't attach the command port to the run loop" }
            return
        }
        CFRunLoopAddSource(loop, source, .commonModes)
        messagePort = port
    }

    static func stop() {
        if let messagePort { CFMessagePortInvalidate(messagePort) }
        messagePort = nil
    }

    // CFMessagePort delivers a nil callback result as a zero-byte reply. Record the actual failure here.
    private static let handleEvent: CFMessagePortCallBack = { (_: CFMessagePort?, _: Int32, _ data: CFData?, _: UnsafeMutableRawPointer?) in
        guard let thread = BackgroundWork.cliEventsThread else { return nil }
        thread.preconditionIsCurrent()
        Logger.debug { "" }
        guard let data, let message = String(data: data as Data, encoding: .utf8) else {
            Logger.error { "Failed to decode message" }
            return nil
        }
        Logger.info { message }
        let output = CliServer.response(to: message)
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
    // A single non-finite AX coordinate otherwise makes JSONEncoder discard the entire window list.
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

    // The CLI thread may wait on main. Keep the reverse dependency out of the main loop.
    static func response(to command: String) -> any Encodable {
        dispatchPrecondition(condition: .notOnQueue(.main))
        return DispatchQueue.main.sync { execute(command) }
    }

    private static func execute(_ rawValue: String) -> any Encodable {
        if rawValue == "--list" {
            return JsonWindowList(windows: Windows.list
                .filter { !$0.isWindowlessApp }
                .map { JsonWindow(id: $0.cgWindowId, title: $0.title) }
            )
        }
        if rawValue == "--detailed-list" {
            let order = AttentionEngine.switcherOrder
            return JsonWindowFullList(windows: Windows.list
                .filter { !$0.isWindowlessApp }
                .map {
                    JsonWindowFull(
                        id: $0.cgWindowId,
                        title: $0.title,
                        appName: $0.application.localizedName,
                        appBundleId: $0.application.bundleIdentifier,
                        spaceIndexes: $0.spaceIndexes,
                        lastFocusOrder: order($0),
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
        if let reply = QaSurfaces.command(rawValue) {
            return reply
        }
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
        // --show leaves the original app active. Sending Escape to close the panel can dismiss a dialog in that app instead.
        if rawValue == "--hide" {
            App.hideUi()
            return noOutput
        }
        return error
    }

    #if DEBUG
    private static func qaState(includeApps: Bool) -> any Encodable {
        let filters = WindowFilterResolver.snapshot()
        let frontmost = Applications.frontmostPid
        let cursorOwner: pid_t?
        if case .appUnderCursor(let result) = filters.scope { cursorOwner = result.value } else { cursorOwner = nil }
        let order = AttentionEngine.switcherOrder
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
                isGroupRepresentative: wid.map { TabGroups.table.group(of: $0)?.representative == $0 } ?? false,
                tabCount: w.tabCount,
                phantom: w.isPhantom,
                phantomLatch: w.cgsPhantomLatch,
                orderedIn: w.isOrderedIn,
                alpha: w.alpha,
                held: wid.map { Windows.windowsHeldVisibleForTab.contains($0) } ?? false,
                fullscreen: w.isFullscreen,
                fullscreenMirrored: w.fullscreen == .mirrored,
                minimized: w.isMinimized,
                appHidden: w.isHidden,
                windowless: w.isWindowlessApp,
                focused: w.application.pid == frontmost && w.application.focusedWindow === w,
                isMainWindow: w.isMainWindow,
                spaceIds: w.spaceIds,
                spaceIndexes: w.spaceIndexes,
                spaceIsBorrowed: w.spaceIsBorrowed,
                screenId: w.screenId as String?,
                lastFocusOrder: order(w),
                confirmedFocusOrder: w.lastFocusOrder,
                creationOrder: w.creationOrder,
                focusedAt: w.focusedAt.uptime ?? 0,
                position: w.position,
                size: w.size,
                trackingSource: w.isWindowlessApp ? nil : w.trackingSource.rawValue,
                axHash: w.axUiElement.map { Int(CFHash($0) % 100000) })
        }
        let groups = TabGroups.table.records.map {
            QaGroup(groupId: $0.key, members: $0.value.members, representative: $0.value.representative)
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
            frontmostPid: frontmost,
            frontmostApp: NSWorkspace.shared.frontmostApplication?.localizedName,
            pidUnderCursor: cursorOwner,
            currentSpaceId: Spaces.currentSpaceId,
            currentSpaceIndex: Spaces.currentSpaceIndex,
            visibleSpaceIds: filters.visibleSpaceIds,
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
            recentlyCreatedWids: Array(TrackedWindowStateBridge.carried.recentlyCreated.keys),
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
        SwitcherSession.isActive ? TilesView.thumbnailOverView.controlledWindow?.cgWindowId : nil
    }

    private static func qaScreens() -> [QaScreen] {
        let preferredUuid = NSScreen.preferred?.cachedUuid()
        return NSScreen.screens.compactMap { screen in
            guard let uuid = screen.cachedUuid() else { return nil }
            return QaScreen(uuid: uuid as String, frame: screen.frame,
                spaceIds: Spaces.screenSpacesMap[uuid] ?? [],
                isPreferred: uuid == preferredUuid)
        }
    }

    // QA reads the last grid layout. Rendering here would hide missed updates and inflate the cost of offscreen tiles.
    private static func renderedTiles() -> [QaTile] {
        guard SwitcherSession.isActive else { return [] }
        return TilesView.recycledViews.enumerated().compactMap { (i, view) -> QaTile? in
            guard view.frame != .zero, let window = view.window_ else { return nil }
            let rendered = view.hasRenderedContents
            let frame = view.frame
            let badge = rendered && view.dockLabelIcon?.isHidden == false ? view.dockLabelIcon : nil
            let label = rendered && !view.label.isHidden ? view.label : nil
            let status = rendered ? view.statusIcons?.state : nil
            return QaTile(index: i, wid: window.cgWindowId, title: window.title,
                app: window.application.runningApplication.localizedName,
                minimizedIcon: status?.minimized == true,
                fullscreenIcon: status?.fullscreen == true,
                appHiddenIcon: status?.hidden == true,
                spaceIcon: status?.space.symbol != nil,
                dockLabel: badge?.text,
                dockLabelAccessibility: badge?.accessibilityLabel(),
                dockLabelHeight: badge?.frame.height,
                appIconHeight: rendered ? view.appIcon.frame.height : 0,
                thumbnailPixelSize: window.thumbnail?.contents.size,
                expectedThumbnailPixelSize: expectedThumbnailPixelSize(window),
                thumbnailSize: !rendered || view.thumbnail.isHidden ? nil : view.thumbnail.frame.size,
                x: frame.origin.x, y: frame.origin.y, w: frame.size.width, h: frame.size.height,
                thumbY: rendered ? view.thumbnail.frame.origin.y : 0, labelY: rendered ? view.label.frame.origin.y : 0,
                visibleLabelX: label?.frame.minX, visibleLabelWidth: label?.frame.width,
                row: window.rowIndex ?? -1,
                pointerTarget: rendered ? pointerTarget(view) : nil, contentsRendered: rendered)
        }
    }

    private static func pointerTarget(_ view: TileView) -> CGPoint? {
        guard let panel = view.window, let primary = NSScreen.screens.first else { return nil }
        let inPanel = view.convert(CGPoint(x: view.bounds.midX, y: view.bounds.midY), to: nil)
        let onScreen = panel.convertPoint(toScreen: inPanel)
        return CGPoint(x: onScreen.x, y: primary.frame.height - onScreen.y)
    }

    private static func expectedThumbnailPixelSize(_ window: Window) -> CGSize? {
        guard let size = window.thumbnailArea?.size else { return nil }
        return CapturePixels(size, scale: WindowThumbnails.captureScaleFactor(window), for: .thumbnail(limit: TilesPanel.maxPossibleThumbnailSize))?.size
    }

    private static func renderedLayout() -> QaLayout? {
        guard SwitcherSession.isActive else { return nil }
        return QaLayout(labelHeight: TilesView.layoutCache.labelHeight,
            thumbnailsWidth: TilesView.thumbnailsWidth, thumbnailsHeight: TilesView.thumbnailsHeight,
            rowCount: TilesView.rowCount)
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
        var pidUnderCursor: pid_t?
        var currentSpaceId: UInt64
        var currentSpaceIndex: Int
        var visibleSpaceIds: [UInt64]
        var allSpaces: [QaSpace]
        var screens: [QaScreen]
        var missionControl: String
        var switcherVisible: Bool
        var previewObservation = true
        var previewWid: CGWindowID?
        var previewPixelSize: CGSize?
        var selectedIndex: Int?
        var selectionCommitCount: Int?
        var lastSelectionCommitWid: CGWindowID?
        var hoveredIndex: Int?
        var windowControlsWid: CGWindowID?
        var heldWids: [CGWindowID]
        var recentlyCreatedWids: [CGWindowID]
        var apps: [QaApp]?
        var groups: [QaGroup]
        var windows: [QaWindow]
        var tiles: [QaTile]
        var layout: QaLayout?
        var tracking: TrackingTelemetrySummary
        // The last scheduler can finish before its answer has been applied on main.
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
        var dockLabel: String?
        var dockLabelAccessibility: String?
        var dockLabelHeight: CGFloat?
        var appIconHeight: CGFloat
        var thumbnailPixelSize: CGSize?
        var expectedThumbnailPixelSize: CGSize?
        var thumbnailSize: CGSize?
        var x: CGFloat
        var y: CGFloat
        var w: CGFloat
        var h: CGFloat
        var thumbY: CGFloat
        var labelY: CGFloat
        var visibleLabelX: CGFloat?
        var visibleLabelWidth: CGFloat?
        var row: Int
        var pointerTarget: CGPoint?
        var contentsRendered: Bool
    }

    private struct QaSpace: Codable {
        var id: UInt64
        var index: Int
    }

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

    static func sendCommandAndProcessResponse(_ command: String) {
        do {
            let serverPortClient = try CFMessagePortCreateRemote(nil, CliEvents.portName as CFString).unwrapOrThrow()
            let data = try command.data(using: .utf8).unwrapOrThrow()
            var returnData: Unmanaged<CFData>?
            let status = CFMessagePortSendRequest(serverPortClient, 0, data as CFData, 2, 2, CFRunLoopMode.defaultMode.rawValue, &returnData)
            guard let responseData = returnData?.takeRetainedValue() as Data?, !responseData.isEmpty else {
                fail("AltTab did not answer \(command) (CFMessagePortSendRequest status \(status), "
                    + ("\(returnData == nil ? "no reply" : "empty reply"))"))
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
