import Cocoa
import Darwin
import ShortcutRecorder
import AppCenterCrashes
import Sparkle

class App: AppCenterApplication {
    /// Held for the process lifetime. `static let` is lazy, so `init` has to touch it or App Nap is never
    /// disabled.
    private static let activity = ProcessInfo.processInfo.beginActivity(options: .userInitiatedAllowingIdleSystemSleep,
        reason: "Prevent App Nap to preserve responsiveness")
    static let bundleIdentifier = Bundle.main.bundleIdentifier!
    static let bundleURL = Bundle.main.bundleURL
    static let name = Bundle.main.object(forInfoDictionaryKey: "CFBundleName") as! String
    static let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as! String
    static let licence = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as! String
    static let repository = "https://github.com/lwouis/alt-tab-macos"
    static let appIcon: CGImage = {
        let url = Bundle.main.url(forResource: "app", withExtension: "png")!
        let source = CGImageSourceCreateWithURL(url as CFURL, nil)!
        return CGImageSourceCreateImageAtIndex(source, 0, nil)!
    }()

    override class var shared: App { super.shared as! App }
    static var supportProjectAction: Selector { #selector(App.supportProject) }
    static var upgradeToProAction: Selector { #selector(App.upgradeToPro) }
    static var openAccountAction: Selector { #selector(App.openAccount) }
    static var isTerminating = false
    private static var isVeryFirstSummon = true
    /// How long the panel waits for the launch inventory when the very first summon arrives before it
    /// (`showUiOrCycleSelection`). One inventory lands ~280ms after it is asked for, measured.
    private static let launchInventoryGraceInMs = 400
    private static var pendingShowSettingsWindow = false
    private static var firstLaunchSettingsObserver: NSObjectProtocol?
    /// Written once and never read: AppCenter holds its delegate weakly, so this is the strong reference
    /// that keeps the crash handler alive for the process lifetime.
    // periphery:ignore
    private static var appCenterDelegate: AppCenterCrash?
    static var sparkleDelegate: SparkleDelegate?
    static var updaterController: SPUStandardUpdaterController?
    private static var delayedDisplayWork: DispatchWorkItem?
    private static var awaitingActivation: DispatchWorkItem?

    override init() {
        super.init()
        _ = Self.activity
        delegate = self
    }

    required init?(coder: NSCoder) {
        fatalError("Class only supports programmatic initialization")
    }

    /// we put application code here which should be executed on init() and Preferences change
    /// The switcher UI only exists once permissions are granted. Activating a license through the
    /// `alt-tab://activate` url launches the app and can land its callback before that, so we bail
    /// instead of resetting a UI that isn't built yet (`TilesView.reset` traps on `TilesPanel.shared`).
    static func resetPreferencesDependentComponents(appearanceChanged: Bool = false) {
        guard TilesPanel.shared != nil else { return }
        TilesView.reset(appearanceChanged: appearanceChanged)
    }

    static func restart() {
        // we use -n to open a new instance, to avoid calling applicationShouldHandleReopen
        // we use Bundle.main.bundlePath in case of multiple AltTab versions on the machine
        printStackTrace()
        // A successor can register its command port before this process finishes terminating.
        CliEvents.stop()
        var arguments = ["-n", Bundle.main.bundlePath]
        #if DEBUG
        if QaLifecycle.enabled { arguments += ["--args"] + QaLifecycle.restartArguments }
        #endif
        Process.launchedProcess(launchPath: "/usr/bin/open", arguments: arguments)
        App.shared.terminate(nil)
    }

    static func hideUi(_ keepPreview: Bool = false) {
        guard beginHideUi(keepPreview) else { return }
        endHideUi()
    }

    /// The part of the dismissal the user can see, with the focus the user is waiting for, so both are out
    /// before any bookkeeping. Returns false when the switcher was already hidden.
    private static func beginHideUi(_ keepPreview: Bool, focusing window: Window? = nil) -> Bool {
        MainThreadStall.step()
        Logger.debug { "active:\(SwitcherSession.isActive)" }
        guard let session = SwitcherSession.current else { return false }
        awaitingActivation?.cancel()
        awaitingActivation = nil
        session.repaints.cancel()
        DismissalInput.begin()
        SwitcherSession.current = nil
        // The badge read only runs while a session is open, so once this one closes its quiet period has no
        // next call left to throttle: all it can still do is delay the FIRST read of the next session by up
        // to a second. An app that cleared its badge in between was drawn with the badge it had cleared for
        // that whole second (QA DB-02).
        Applications.dockBadgeThrottler.reset()
        if let window {
            window.focus(TilesPanel.shared.orderOutOnceFronted())
        } else {
            hideTilesPanelWithoutChangingKeyWindow()
        }
        if !keepPreview {
            PreviewPanel.hide()
        }
        return true
    }

    /// Reset session state now; AppKit cleanup waits until the panel has given the keyboard back.
    private static func endHideUi(didSwitchWindow: Bool = false) {
        MainThreadStall.step()
        UsageStats.resetSession()
        ContextMenuEvents.toggle(false)
        TrackpadEvents.reset()
        ProTransitionManager.shared.onSwitcherDismissed(didSwitchWindow: didSwitchWindow)
        OnboardingPopover.switcherWasDismissed()
        TilesPanel.shared.whenOrderedOut(finishHideUi)
        #if DEBUG
        if didSwitchWindow { QaLifecycle.switcherDidConfirmSelection() }
        #endif
    }

    private static func finishHideUi() {
        MainThreadStall.step()
        // Two event-server round trips (`tapIsEnabled`, then `tapEnable`), measured at up to 8ms on
        // macOS 26.6.2. Behind the focus request rather than in front of it: the tap's callback passes Esc
        // through once `SwitcherSession.isActive` is false. The local monitor discards keys still sent here.
        KeyboardEvents.updateEscapeAbsorptionTap()
        TilesView.endSearchSession()
        CursorEvents.toggle(false)
        Tooltips.hideAll()
        MainMenu.toggle(true)
        ProTransitionManager.shared.refreshAfterSwitcherDismissal()
    }

    /// we don't want another window to become key when the TilesPanel is hidden
    static func hideTilesPanelWithoutChangingKeyWindow() {
        SecondaryWindows.canBecomeKey = false
        TilesPanel.shared.orderOut(nil)
        SecondaryWindows.canBecomeKey = true
    }

    static func focusTarget() {
        guard SwitcherSession.isActive else { return } // already hidden
        if Preferences.mouseHoverEnabled { CursorEvents.applyPendingHover() }
        let selectedWindow = Windows.selectedWindow()
        #if DEBUG
        CliServer.recordSelectionCommit(selectedWindow?.cgWindowId)
        #endif
        Logger.info { selectedWindow?.debugId }
        focusSelectedWindow(selectedWindow)
    }

    @objc static func checkForUpdatesNow(_ sender: NSMenuItem) {
        GeneralTab.checkForUpdatesNow(sender)
    }

    // periphery:ignore:parameters sender - NSMenuItem target/action signature
    @objc static func checkPermissions(_ sender: NSMenuItem) {
        showPermissionsWindow()
    }

    @objc static func supportProject() {
        NSWorkspace.shared.open(URL(string: Endpoints.supportUrl)!)
    }

    @objc static func upgradeToPro() {
        ProTransitionManager.openCheckout(from: .menubar)
    }

    @objc static func openAccount() {
        UpgradeTab.openAccountPage()
    }

    @objc static func showFeedbackPanel() {
        let wasFresh = FeedbackWindow.shared == nil
        initializeFeedbackWindowIfNeeded()
        // Fresh init already runs reset(); skip the redundant second call so we don't
        // double-fire the Sparkle preflight on the first ever open.
        if !wasFresh { FeedbackWindow.shared?.reset() }
        showSecondaryWindow(FeedbackWindow.shared!)
    }

    @objc static func showDebugLogsWindow() {
        initializeDebugLogsWindowIfNeeded()
        showSecondaryWindow(DebugLogsWindow.shared!)
    }

    @objc static func showSettingsWindow() {
        guard Menubar.isInitialized else {
            pendingShowSettingsWindow = true
            return
        }
        // AppKit can run pending presentation work while building the first Settings window.
        ProTransitionManager.shared.cancelPendingPrompts()
        LateReminderPopover.shared.close()
        initializeSettingsWindowIfNeeded()
        showSecondaryWindow(SettingsWindow.shared!)
        if SettingsWindow.shared!.isVisible != true {
            let window = SettingsWindow()
            showSecondaryWindow(window)
            window.orderFrontRegardless()
        }
    }

    @objc static func showAboutWindow() {
        initializeAboutWindowIfNeeded()
        showSecondaryWindow(AboutWindow.shared!)
    }

    static func showSecondaryWindow(_ window: NSWindow) {
        DismissalInput.cancel()
        ProPromptHost.windowPresentation.cancel()
        ProPromptPopover.cancelPendingPresentations()
        NSScreen.updatePreferred()
        App.shared.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)
        // if the window was resized/repositioned by the user, restore the window the way it was.
        // ObjCExceptionCatcher guards a corrupt persisted frame (non-finite / out of Int32 bounds):
        // applying it throws NSInternalInconsistencyException and would abort the app (f481d5b0).
        var restored = false
        ObjCExceptionCatcher.catching { restored = window.setFrameUsingName(window.frameAutosaveName) }
        if !restored {
            NSScreen.preferred.repositionPanel(window)
            // Use the center function to continue to center, the `repositionPanel` function cannot center, it may be a system bug
            window.center()
        }
    }

    private static func initializeSettingsWindowIfNeeded() {
        if SettingsWindow.shared == nil { _ = SettingsWindow() }
    }

    private static func initializeAboutWindowIfNeeded() {
        if AboutWindow.shared == nil { _ = AboutWindow() }
    }

    private static func initializeFeedbackWindowIfNeeded() {
        if FeedbackWindow.shared == nil { _ = FeedbackWindow() }
    }

    private static func initializeDebugLogsWindowIfNeeded() {
        if DebugLogsWindow.shared == nil { _ = DebugLogsWindow() }
    }

    private static func initializePermissionsWindowIfNeeded() {
        if PermissionsWindow.shared == nil { _ = PermissionsWindow() }
    }

    /// A new user's unfinished first launch resumes the onboarding popover. The popover leads
    /// into Settings once the shortcut was used; regranting permissions alone does not replay it.
    #if DEBUG
    static func replayFirstLaunchForQa() {
        endFirstLaunchWithPopoverOrSettings()
        ProTransitionManager.shared.onAppLaunchComplete()
    }
    #endif

    private static func endFirstLaunchWithPopoverOrSettings() {
        let isNewUsersFirstLaunch = !Preferences.settingsWindowShownOnFirstLaunch && ProTransitionState.isFreshInstall
        let announcesTrial = willShowDay1WelcomeOnAppLaunch()
        guard isNewUsersFirstLaunch,
              OnboardingPopover.show(announcesTrial: announcesTrial) else {
            showSettingsWindowOnFirstLaunchIfNeeded()
            return
        }
        ProTransitionManager.shared.state.onboardingInProgress = true
    }

    @discardableResult
    private static func showSettingsWindowOnFirstLaunchIfNeeded() -> Bool {
        guard !Preferences.settingsWindowShownOnFirstLaunch else { return false }
        // If the Day1 Welcome window will be shown on this launch, wait for the user to close it
        // before showing Settings — otherwise both windows appear stacked.
        if willShowDay1WelcomeOnAppLaunch() {
            deferFirstLaunchSettingsUntilDay1WelcomeCloses()
        } else {
            showAndCenterSettingsWindowOnFirstLaunch()
        }
        return true
    }

    private static func willShowDay1WelcomeOnAppLaunch() -> Bool {
        guard case .trial = LicenseManager.shared.state else { return false }
        return !ProTransitionManager.shared.hasSeenWelcome
    }

    private static func deferFirstLaunchSettingsUntilDay1WelcomeCloses() {
        NotificationCenter.default.removeObserver(&firstLaunchSettingsObserver)
        firstLaunchSettingsObserver = NotificationCenter.default.addObserver(
            forName: NSPopover.didCloseNotification, object: nil, queue: .main) { notification in
            guard Day1WelcomeLetterPopover.owns(notification.object) else { return }
            NotificationCenter.default.removeObserver(&firstLaunchSettingsObserver)
            DispatchQueue.main.async { showAndCenterSettingsWindowOnFirstLaunch() }
        }
    }

    private static func showAndCenterSettingsWindowOnFirstLaunch() {
        showAndCenterSettingsWindow()
        Preferences.markSettingsWindowShownOnFirstLaunch()
    }

    /// `showSettingsWindow()` relies on a saved autosave frame to position the window. On first
    /// launch there's no saved frame, and `showSecondaryWindow`'s fallback centering doesn't always
    /// stick (the window has been observed at the lower-left corner). Force a center pass after
    /// showing so the user sees the window in the middle of the screen.
    static func showAndCenterSettingsWindow() {
        showSettingsWindow()
        if let window = SettingsWindow.shared {
            NSScreen.preferred.repositionPanel(window)
            window.center()
        }
    }

    static func showPermissionsWindow() {
        initializePermissionsWindowIfNeeded()
        PermissionsWindow.show()
    }

    static func showUi(_ shortcutIndex: Int) {
        showUiOrCycleSelection(shortcutIndex, true)
    }

    @objc static func showUiFromShortcut0() {
        showUi(0)
    }

    static func cycleSelection(_ direction: Direction, allowWrap: Bool = true) {
        SwitcherSession.current?.searchDiscovery.lastNavigationAt = ProcessInfo.processInfo.systemUptime
        if direction == .up || direction == .down {
            Windows.navigateVertically(down: direction == .down, allowWrap: allowWrap)
        } else {
            Windows.cycleSelectedWindowIndex(direction.step(), allowWrap: allowWrap)
        }
        (TilesView.scrollView?.documentView as? TilesDocumentView)?.cancelDraggingTimer()
        CursorEvents.resetDeadzone()
    }

    static func previousWindowShortcutWithRepeatingKey() {
        cycleSelection(.trailing)
        KeyRepeatTimer.startRepeatingKeyPreviousWindow()
    }

    static func focusSelectedWindow(_ selectedWindow: Window?) {
        MainThreadStall.step()
        let missionControl = MissionControl.state()
        let window = missionControl == .inactive || missionControl == .showDesktop ? selectedWindow : nil
        guard beginHideUi(window != nil, focusing: window) else { return } // already hidden
        if let window, Preferences.cursorFollowFocus == .always || (
            Preferences.cursorFollowFocus == .differentScreen && (Spaces.screenSpacesMap.first { $0.value.contains { space in window.spaceIds.contains(space) } })?.key != NSScreen.active()?.cachedUuid()) {
            moveCursorToSelectedWindow(window)
        }
        endHideUi(didSwitchWindow: window != nil)
    }

    static func moveCursorToSelectedWindow(_ window: Window) {
        let referenceWindow = window.referenceWindowForTabbedWindow()
        guard let position = referenceWindow?.position, let size = referenceWindow?.size else { return }
        let point = CGPoint(x: position.x + size.width / 2, y: position.y + size.height / 2)
        CGWarpMouseCursorPosition(point)
    }

    static func refreshOpenUiAfterExternalEvent(_ windowsToScreenshot: [Window], windowRemoved: Bool = false,
                                              immediately: Bool = false) {
        WindowThumbnails.refreshAsync(windowsToScreenshot, .refreshUiAfterExternalEvent, windowRemoved: windowRemoved)
        guard let session = SwitcherSession.current else { return }
        session.catalogueNeedsRefresh = !immediately
        if immediately {
            // Attention changes the default destination. A release can be next in the input queue.
            guard Windows.updatesBeforeShowing() else { return hideUi() }
            Windows.updateSelectedWindow()
        }
        requestPresentation(.layout, for: session, urgent: immediately)
    }

    static func requestPresentation(_ work: RepaintCoalescer.Work, for session: SwitcherSession, urgent: Bool = false) {
        guard session.gridIsPresented, SwitcherSession.current === session else { return }
        session.repaints.request(work, urgent: urgent) { [weak session] work in
            guard let session, SwitcherSession.current === session, session.gridIsPresented else { return }
            switch work {
            case .selection: presentSelection(session)
            case .layout:
                let reconcile = session.catalogueNeedsRefresh
                session.catalogueNeedsRefresh = false
                if reconcile, !Windows.updatesBeforeShowing() { return hideUi() }
                refreshUi(true, reconcileSelection: reconcile)
            }
        }
    }

    #if DEBUG
    static func deferRepaintsForQa(_ milliseconds: Int) {
        SwitcherSession.current?.repaints.deferRepaints(milliseconds: milliseconds)
    }
    #endif

    static func refreshUiAfterSearchChange() {
        guard let session = SwitcherSession.current else { return }
        Windows.updateSelectedWindow()
        if session.gridIsPresented { refreshUi(true, reconcileSelection: false) }
    }

    private static func refreshUi(_ preserveScrollPosition: Bool = false, reconcileSelection: Bool = true) {
        MainThreadStall.step()
        guard let session = SwitcherSession.current else { return }
        if reconcileSelection { Windows.updateSelectedWindow() }
        let preservedScrollOrigin = preserveScrollPosition ? TilesView.currentScrollOrigin() : nil
        Windows.logTileDump("refreshUi")
        guard SwitcherSession.current === session else { return }
        TilesPanel.shared.updateContents(preservedScrollOrigin)
        guard SwitcherSession.current === session else { return }
        presentSelection(session, afterLayout: true)
        Applications.refreshBadgesAsync()
    }

    private static func presentSelection(_ session: SwitcherSession, afterLayout: Bool = false) {
        let intent = session.takePresentation()
        TilesView.presentSelection(session, scrollTo: intent.scrollTarget ?? (session.gridIsPresented ? nil : session.selectedTarget))
        guard session.gridIsPresented, SwitcherSession.current === session else { return }
        TilesView.requestTileResponder(intent.responderTarget ?? (afterLayout ? session.selectedTarget : nil), session)
        if afterLayout || intent.refreshPreview { WindowThumbnails.previewSelectedIfNeeded() }
        if intent.refreshPreview { WindowThumbnails.fetchPreviewFrames() }
    }

    static func showUiOrCycleSelection(_ shortcutIndex: Int, _ forceDoNothingOnRelease_: Bool, _ pressedAt: DispatchTime? = nil) {
        guard !StartupRecovery.isRecovering else { return }
        MainThreadStall.step()
        if !SwitcherSession.isActive { DismissalInput.cancel() }
        OnboardingPopover.switcherWasSummoned()
        let session = SwitcherSession.current ?? {
            let new = SwitcherSession()
            new.openingPress = pressedAt
            // The window set as it stood at the press. Only something ABSENT from it can be a newcomer that
            // the default pick steps over — see `SwitcherSession.windowIdsAtSummon`.
            new.windowIdsAtSummon = Set(Windows.list.map { $0.id })
            SwitcherSession.current = new
            KeyboardEvents.enableEscapeAbsorptionForSession()
            return new
        }()
        session.forceDoNothingOnRelease = forceDoNothingOnRelease_
        Logger.debug { "isFirstSummon:\(session.isFirstSummon) shortcutIndex:\(shortcutIndex)" }
        UsageStats.recordTrigger(shortcutIndex)
        if session.isFirstSummon || shortcutIndex != session.shortcutIndex {
            delayedDisplayWork?.cancel()
            delayedDisplayWork = nil
            awaitingActivation?.cancel()
            awaitingActivation = nil
            NSScreen.updatePreferred()
            let isLaunchSummon = isVeryFirstSummon
            if isVeryFirstSummon {
                Windows.endStartupOrderSeeding()
                isVeryFirstSummon = false
            }
            if !session.isFirstSummon { SearchDiscoveryHint.shared.cancel() }
            session.isFirstSummon = false
            session.shortcutIndex = shortcutIndex
            session.gridIsPresented = false
            session.navigation = SwitcherGridNavigation()
            session.repaints.cancel()
            let shouldStartInSearchMode = Preferences.effectiveShortcutStyle(shortcutIndex) == .searchOnRelease
            TilesView.startSearchSession(shouldStartInSearchMode)
            if shouldStartInSearchMode {
                session.forceDoNothingOnRelease = true
            }
            if !Windows.updatesBeforeShowing() { hideUi(); return }
            Windows.setInitialSelectedAndHoveredWindowIndex()
            // A second shortcut can change the appearance while the panel is still ordered front.
            TilesPanel.shared.alphaValue = 0
            ProTransitionManager.shared.onSwitcherShown()
            // Discovery lands one window at a time: a nonempty list can still omit the front app. C-01
            // caught TextEdit arriving 13ms before Finder and bypassing the empty-list grace. Wait for a
            // pending inventory too, capped so an unavailable app cannot hold the first summon forever.
            let awaitingLaunchInventory = isLaunchSummon && (Windows.list.isEmpty || WindowSurfaceInventory.isDiscoveryPending)
            if awaitingLaunchInventory { Applications.manuallyRefreshAllWindows() }
            let displayDelay = awaitingLaunchInventory
                ? DispatchTimeInterval.milliseconds(max(Preferences.windowDisplayDelayInMs, launchInventoryGraceInMs))
                : Preferences.windowDisplayDelay
            if displayDelay == DispatchTimeInterval.milliseconds(0) {
                showAfterActivation(session, delayed: false)
            } else {
                let work = DispatchWorkItem { [weak session] in
                    guard let session, SwitcherSession.current === session else { return }
                    delayedDisplayWork = nil
                    showAfterActivation(session, delayed: true)
                }
                delayedDisplayWork = work
                // Keep the full startup discovery grace. Queue even an elapsed deadline so dismissal can cancel it.
                let now = DispatchTime.now()
                let start = awaitingLaunchInventory ? now : min(pressedAt ?? now, now)
                let deadline = start + displayDelay
                DispatchQueue.main.asyncAfter(deadline: deadline, execute: work)
                if deadline > now, !awaitingLaunchInventory { TilesView.prepareGridDuringDelay(session) }
            }
        } else {
            cycleSelection(.leading)
            KeyRepeatTimer.startRepeatingKeyNextWindow()
        }
    }

    private static func showAfterActivation(_ session: SwitcherSession, delayed: Bool) {
        guard let deadline = WindowServerEvents.displayDeadline(Preferences.appsToShow[session.shortcutIndex]) else {
            buildUiAndShowPanel(delayed)
            return
        }
        let work = DispatchWorkItem { [weak session] in
            guard let session, SwitcherSession.current === session else { return }
            awaitingActivation = nil
            buildUiAndShowPanel(true)
        }
        awaitingActivation = work
        DispatchQueue.main.asyncAfter(deadline: deadline, execute: work)
    }

    static func frontmostAppConfirmed() {
        guard let work = awaitingActivation else { return }
        DispatchQueue.main.async {
            guard awaitingActivation === work else { return }
            work.cancel()
            awaitingActivation = nil
            buildUiAndShowPanel(true)
        }
    }

    static func buildUiAndShowPanel(_ listChangedSincePress: Bool = false) {
        MainThreadStall.step()
        guard let opening = SwitcherSession.current else { return }
        // A delayed show renders a list that was filtered at the PRESS. Windows discovered during the delay
        // are appended with `shouldShowTheUser` still at its default `true`, and the repaint that would
        // filter them is coalesced onto a trailing edge, so the first frame can draw a window the filters exclude.
        // Measured on a cold start: three tabs of a 4-tab Finder group were adopted 28ms before the grace
        // expired, and the group opened unfolded as 3 tiles, then folded a beat later (measured live).
        if listChangedSincePress, !Windows.updatesBeforeShowing() { hideUi(); return }
        TilesView.prepareSearchFieldForPresentation(opening)
        Appearance.update()
        guard SwitcherSession.current === opening else { return }
        TilesView.swapBackgroundViewIfNeeded()
        guard SwitcherSession.current === opening else { return }
        refreshUi()
        guard SwitcherSession.current === opening else { return }
        TilesPanel.shared.show()
        guard SwitcherSession.current === opening else { return }
        opening.gridIsPresented = true
        TilesView.requestTileResponder(opening.selectedTarget, opening)
        WindowThumbnails.previewSelectedIfNeeded()
        if TilesView.isSearchEditing {
            TilesView.enableSearchEditing()
        }
        KeyRepeatTimer.startRepeatingKeyNextWindow()
        refreshCapturesAfterPresenting(opening)
    }

    private static func refreshCapturesAfterPresenting(_ opening: SwitcherSession) {
        let shortcutIndex = opening.shortcutIndex
        // Capture requests also send work to WindowServer. Let the panel commit its first frame
        // before starting that work, even though the captures themselves already run off main.
        DispatchQueue.main.async { [weak opening] in
            guard let opening, SwitcherSession.current === opening, opening.gridIsPresented,
                  opening.shortcutIndex == shortcutIndex else { return }
            #if DEBUG
            Logger.debug { "show[firstFrameReady]" }
            #endif
            // Put the full-resolution Preview ahead of the thumbnails so it sharpens first.
            WindowThumbnails.fetchPreviewFrames()
            WindowThumbnails.refreshAsync(Windows.list, .refreshOnlyThumbnailsAfterShowUi,
                                          prioritizedIds: TilesView.windowIdsInViewport())
        }
    }

    static func checkIfShortcutsShouldBeDisabled(_ activeWindow: Window?, _ activeApp: Application?) {
        let app = activeWindow?.application ?? activeApp!
        let isFullscreen = attendedWindowIsFullscreen(app, activeWindow)
        let shortcutsShouldBeDisabled = ExceptionMatcher.disablesShortcuts(
            app.state,
            isFullscreen: isFullscreen,
            exceptions: Preferences.exceptions)
        KeyboardEvents.toggleGlobalShortcuts(shortcutsShouldBeDisabled)
        if shortcutsShouldBeDisabled && SwitcherSession.isActive {
            hideUi()
        }
    }

    private static func attendedWindowIsFullscreen(_ app: Application, _ activeWindow: Window?) -> Bool {
        ShortcutExceptionContextResolver.isFullscreen(AttentionEngine.currentUserContext, appPid: app.pid,
            activeWindowIsFullscreen: activeWindow?.isFullscreen == true,
            windows: Windows.list.compactMap {
                guard let wid = $0.cgWindowId else { return nil }
                return FullscreenWindowEvidence(pid: $0.application.pid, wid: wid,
                    isFullscreen: $0.isFullscreen, isOnCurrentSpace: $0.spaceIds.contains(Spaces.currentSpaceId))
            })
    }

    private static var didContinueAppLaunch = false

    /// Exactly once, whatever asks. `SystemPermissions` polls every 500ms while the permissions window is
    /// up and hops its "granted" verdict to main, where `preStartupPermissionsPassed` is set, so a
    /// main-thread stall longer than one tick queues this function twice. A second run starts a second
    /// input-events thread while the first keeps running (the old RunLoop still retains the old taps'
    /// sources, so both threads get every event), and the gesture state in `TrackpadEvents` is unlocked on
    /// the grounds that one thread reaches it. Two of them segfault in `GestureTracker.prune`.
    static func continueAppLaunchAfterPermissionsAreGranted() {
        guard !didContinueAppLaunch, !StartupRecovery.isRecovering else {
            Logger.warning { "launch continuation asked for twice; ignoring" }
            return
        }
        didContinueAppLaunch = true
        Logger.info { "System permissions are granted; continuing launch" }
        BackgroundWork.start()
        NSScreen.updatePreferred()
        Appearance.update()
        TilesPanel.updateMaxPossibleThumbnailSize()
        TilesPanel.updateMaxPossibleAppIconSize()
        // Discovery starts as soon as Accessibility is granted, so windows found while the permissions window
        // still waited on Screen Recording fetched their app icon at size zero, and got none
        Set(Windows.list.map { $0.application }).forEach { $0.fetchAppIcon() }
        Menubar.initialize()
        MainMenu.create()
        _ = TilesPanel()
        _ = PreviewPanel()
        Spaces.refresh()
        Screens.refresh()
        ScreensEvents.observe()
        SystemAppearanceEvents.observe()
        SystemScrollerStyleEvents.observe()
        InputSourceEvents.observe()
        ScreenLockEvents.observe()
        SleepWakeEvents.observe()
        NativeAppWindows.source.start()
        Applications.initialDiscovery()
        KeyboardEvents.addEventHandlers()
        guard !StartupRecovery.isRecovering else { return }
        // Evaluate the "ignore shortcuts" exception for whatever app is already frontmost at launch (#5842):
        // no didActivateApplication fires for it, so without this an app blacklisted with ignore=.always keeps
        // AltTab's shortcut registered after an auto-update relaunch until the user switches away and back.
        if let frontmostPid = Applications.frontmostPid, let frontmostApp = Applications.findOrCreate(frontmostPid) {
            checkIfShortcutsShouldBeDisabled(frontmostApp.focusedWindow, frontmostApp)
        }
        CursorEvents.observe()
        guard !StartupRecovery.isRecovering else { return }
        TrackpadEvents.observe()
        guard !StartupRecovery.isRecovering else { return }
        // With the other taps, not with `WindowServerEvents`: it needs Accessibility (`tapCreate` returns nil
        // without it) and the input-devices runloop, neither of which exists before this point.
        WindowAttentionEvents.observe()
        // Needs the AX runloop `BackgroundWork.start()` created, so it cannot go with the launch-time setup.
        AxObserverRegistry.shared.startRecoveryTicks()
        CliEvents.observe()
        App.sparkleDelegate = SparkleDelegate()
        App.updaterController = SPUStandardUpdaterController(
            startingUpdater: false,
            updaterDelegate: App.sparkleDelegate!,
            userDriverDelegate: nil)
        #if DEBUG
        if !Preferences.qaPristine && !QaLifecycle.enabled {
            DispatchQueue.main.asyncAfter(deadline: .now() + 30) { App.updaterController?.startUpdater() }
        }
        #else
        DispatchQueue.main.asyncAfter(deadline: .now() + 30) { App.updaterController?.startUpdater() }
        #endif
        PreferencesEvents.initialize()
        #if DEBUG
        BenchmarkRunner.startIfNeeded()
        #endif
        LicenseManager.shared.onAppBecameUsable(accessibility: AccessibilityPermission.status,
                                               screenRecording: ScreenRecordingPermission.status)
        endFirstLaunchWithPopoverOrSettings()
        if pendingShowSettingsWindow {
            pendingShowSettingsWindow = false
            showSettingsWindow()
        }
        #if DEBUG
        if !QAMenu.suppressed {
            QAMenu.shared = QAMenu()
            QAMenu.shared?.orderFront(nil)
            if QAMenu.openSettingsOnLaunch { App.showSettingsWindow() }
            if QAMenu.graphEnabled { DebugMenu.setEnabled(true) }
        }
        #endif
        SearchDiscoveryHint.shared.initialize()
        UsageStats.prune()
        // Created now rather than on the first prompt: its observers cancel prompts queued before that.
        let promptHost = ProPromptHost.shared
        ProTransitionManager.shared.onAction = { promptHost.dispatch($0) }
        ProTransitionManager.shared.onAppLaunchComplete(didUpdate: PreferencesMigrations.didUpdate)
        #if DEBUG
        if QaLifecycle.enabled { QaLifecycle.finishedLaunching = true; QaLifecycle.launchCount += 1 }
        #endif
        StartupRecovery.becameReady()
        // Start discovery after this launch turn so it can fill the first switcher frame.
        DispatchQueue.main.async { Applications.manuallyRefreshAllWindows() }
        Logger.info { "Finished launching AltTab" }
    }
}

extension App: NSApplicationDelegate {
    func applicationDidFinishLaunching(_ aNotification: Notification) {
        App.appCenterDelegate = AppCenterCrash()
        App.shared.disableRelaunchOnLogin()
        Logger.initialize()
        MainThreadStall.observe()
        #if DEBUG
        MainThreadWatchdog.start()
        #endif
        Logger.info { "Launching AltTab \(App.version)" }
        // Create the background queues first, before anything that can pump the main run loop re-entrantly
        // (the "move to /Applications" modal below, the WindowServer tap's discovery). Window.init reads
        // BackgroundWork.screenshotsQueue (an implicitly-unwrapped optional) via Application.fetchAppIcon, so
        // if a queued discovery block drains re-entrantly before this runs, it traps on the nil queue (#5819).
        // preStart just allocates queues and depends on nothing, so it's safe at the very top.
        BackgroundWork.preStart()
        #if DEBUG
        if QaLifecycle.enabled {
            BackgroundWork.cliEventsThread = BackgroundWork.BackgroundThreadWithRunLoop("cliMessages", .userInteractive)
            CliEvents.observe()
        }
        #endif
        // Same reasoning as the queues above: a preference the user never changed lives only in the
        // registration domain, so reading one before `registerDefaults()` traps on the force-unwrap in
        // `CachedUserDefaults.getThenConvertOrReset`. The "move to /Applications" modal below drains the
        // main queue, and the crash-report attachment delegate hops to main there to build the debug
        // profile, which reads `showOnScreen` / `appearanceStyle`. Migrations must keep running before
        // `registerDefaults()` (they read raw plist values), which `initialize()` already guarantees.
        // This only touches UserDefaults + TIS (main-thread), so it depends on nothing below.
        Preferences.initialize()
        // Handle the "move to /Applications" prompt before anything else sets up the model. It runs a modal
        // alert (and may relaunch + exit), both of which pump the main run loop, so it must come before the
        // WindowServer tap below: otherwise the tap's queued window discovery drains re-entrantly during the
        // modal and builds a Window while the model is half-built. A translocated instance the user moves
        // relaunches from /Applications, so the setup we skip by returning here early is thrown away anyway.
        #if DEBUG
        UserDefaults.standard.set(true, forKey: "NSConstraintBasedLayoutVisualizeMutuallyExclusiveConstraints")
        #else
        MoveToApplicationsFolder.promptIfNeeded()
        #endif
        // after the prompt, which may copy this bundle elsewhere and relaunch from there
        StapledTicket.parkInBackground()
        // The WindowServer event tap is CGS-only (needs no Accessibility, no Preferences, no model), so
        // install it before licensing / the permission gate. The skeleton is then available immediately and
        // independent of whether the user has granted AX.
        WindowServerEvents.observe()
        AXUIElement.setGlobalTimeout()
        PreferencesPersistenceCheck.runInBackground()
        LicenseManager.shared.onActivationSucceeded = {
            DispatchQueue.main.async { ProActivationPopover.show() }
        }
        LicenseManager.shared.onBeforeProUnlock = {
            if !LicenseManager.shared.isMocked { ProTransitionManager.shared.onProUnlocked() }
        }
        LicenseManager.shared.onStateChanged = { state in
            Menubar.refreshLicenseMenuItems()
            if !LicenseManager.shared.isMocked {
                syncLicenseCookie(state: state)
                ProTransitionManager.shared.onLicenseStateChanged()
            }
            UpgradeTab.refreshStatus()
            SettingsWindow.shared?.refreshUpgradeButton()
            App.resetPreferencesDependentComponents()
            // `isProLocked` reads from state, so a state change implicitly changes the lock.
            // Notify UI observers so Settings rows repaint their ghost/pro-locked styling.
            NotificationCenter.default.post(name: ProTransitionManager.proLockStateDidChangeNotification, object: nil)
        }
        #if DEBUG
        // The QA launch never initializes persisted licensing: its in-memory state must neither read nor
        // alter the real license, and it must not schedule a revalidation that can later replace the mock.
        if CommandLine.arguments.contains("--mock-pro") {
            LicenseManager.shared.mockProUser()
        } else {
            LicenseManager.shared.initialize()
        }
        #else
        LicenseManager.shared.initialize()
        #endif
        SystemPermissions.ensurePermissionsAreGranted()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls {
            if url.scheme == App.bundleIdentifier {
                handleCustomUrl(url)
            }
        }
    }

    private func handleCustomUrl(_ url: URL) {
        guard url.host == "activate",
              let components = URLComponents(url: url, resolvingAgainstBaseURL: false),
              let licenseKey = components.queryItems?.first(where: { $0.name == "license_key" })?.value,
              !licenseKey.isEmpty else {
            return
        }
        UpgradeTab.showAutoActivating()
        LicenseManager.shared.activate(licenseKey) { result in
            switch result {
            case .success:
                UpgradeTab.showAutoActivationSuccess()
                App.resetPreferencesDependentComponents()
            case .failure:
                UpgradeTab.showAutoActivationFailed(licenseKey)
            }
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        App.showSettingsWindow()
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        // symbolic hotkeys state persist after the app is quit; we restore this shortcut before quitting
        setNativeCommandTabEnabled(true)
        // usage counters are appended in memory and written back on a debounce; land the pending ones
        UsageStats.flushNow()
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        Logger.info { "" }
        makeSureAllCapturesAreFinished()
        StapledTicket.restoreBeforeExit()
        return .terminateNow
    }
}

enum RefreshCausedBy {
    case refreshOnlyThumbnailsAfterShowUi
    case refreshUiAfterExternalEvent
}
