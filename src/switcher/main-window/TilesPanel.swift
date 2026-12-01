import Cocoa

class TilesPanel: NSPanel, SwitcherAuxiliarySurface {
    override var canBecomeKey: Bool { true }
    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren() ?? []
        guard let hint = SearchDiscoveryHint.shared.accessibilityGroup else { return children }
        return children + [hint]
    }
    static var maxPossibleThumbnailSize = NSSize.zero
    static var maxPossibleAppIconSize = NSSize.zero
    static var shared: TilesPanel!
    private static let windowIdLock = NSLock()
    private static var windowId: CGWindowID = 0
    // NSWindow.windowNumber is main-thread-only; AX workers read this synchronized snapshot instead.
    static var windowIdSnapshot: CGWindowID {
        windowIdLock.lock()
        defer { windowIdLock.unlock() }
        return windowId
    }
    private var frozenTopCenter: NSPoint?
    private var highWaterHeight: CGFloat = 0
    private var showGeneration: UInt = 0
    private var afterOrderOut: (() -> Void)?

    convenience init() {
        self.init(contentRect: .zero, styleMask: .nonactivatingPanel, backing: .buffered, defer: false)
        delegate = self
        applyFloatingPanelChrome()
        TilesView.initialize()
        contentView! = TilesView.contentView
        // 2nd highest level possible; this allows the app to go on top of context menus
        // highest level is .screenSaver but makes drag and drop on top the main window impossible
        level = .popUpMenu
        // for VoiceOver
        setAccessibilityLabel(App.name)
        updateAppearance()
        Self.shared = self
        let wid = CGWindowID(windowNumber)
        Self.windowIdLock.lock()
        Self.windowId = wid
        Self.windowIdLock.unlock()
    }

    func updateAppearance() {
        hasShadow = Appearance.enablePanelShadow
        appearance = NSAppearance(named: Appearance.currentTheme == .dark ? .vibrantDark : .vibrantLight)
    }

    func updateContents(_ preservedScrollOrigin: CGPoint?) {
        MainThreadStall.step()
        caTransaction {
            TilesView.updateItemsAndLayout(preservedScrollOrigin)
            guard SwitcherSession.isActive else { return }
            setContentSizeIfNeeded(TilesView.contentView.frame.size)
            guard SwitcherSession.isActive else { return }
            repositionOrFreeze()
        }
        // prevent further AppKit work
        TilesView.clearNeedsLayout()
        SearchDiscoveryHint.shared.refreshAfterVisibleWork()
    }


    private func repositionOrFreeze() {
        let size = frame.size
        guard TilesView.isSearchModeOn else {
            NSScreen.preferred.repositionPanel(self)
            resetFrozenPosition()
            return
        }
        if size.height > highWaterHeight {
            NSScreen.preferred.repositionPanel(self)
            highWaterHeight = size.height
            frozenTopCenter = NSPoint(x: frame.midX, y: frame.maxY)
        } else if let topCenter = frozenTopCenter {
            let origin = NSPoint(x: topCenter.x - size.width * 0.5, y: topCenter.y - size.height)
            setFrameOriginIfNeeded(origin)
        }
    }

    func resetFrozenPosition() {
        frozenTopCenter = nil
        highWaterHeight = 0
    }

    override func orderOut(_ sender: Any?) {
        beginOrderOut()
        if Preferences.fadeOutAnimation {
            let generation = showGeneration
            NSAnimationContext.runAnimationGroup(
                { _ in animator().alphaValue = 0 },
                completionHandler: {
                    // A re-summon during the fade must not have its fresh panel ordered out by the stale fade.
                    guard self.showGeneration == generation else { return }
                    super.orderOut(sender)
                    self.runAfterOrderOut()
                }
            )
        } else {
            // Not a hedge against a slow `orderOut`: both land in the same CoreAnimation transaction, which
            // only commits when this runloop turn ends, so nothing here reaches the screen any earlier.
            // It leaves the panel at alpha 0 for the NEXT summon, which is what lets
            // `showUiOrCycleSelection` mask a cross-shortcut rebuild and `show()` reveal it atomically.
            alphaValue = 0
            super.orderOut(sender)
            runAfterOrderOut()
        }
    }

    /// Dismissal bookkeeping must wait for the keyboard release, including an unfinished focus or fade.
    /// Its AppKit calls can pump incoming keys while blocking the main queue that releases the panel (S-21).
    func whenOrderedOut(_ work: @escaping () -> Void) {
        afterOrderOut = work
        if !isVisible { runAfterOrderOut() }
    }

    private func runAfterOrderOut() {
        guard let work = afterOrderOut else { return }
        afterOrderOut = nil
        let generation = showGeneration
        DispatchQueue.main.async {
            guard self.showGeneration == generation, SwitcherSession.current == nil else { return }
            work()
        }
    }

    /// Hides the panel now, but orders it out only once the returned release runs, or after `keyHoldLimit`.
    /// Ordering it out gives the keyboard back to the app being left, and CapCut answers that by making itself
    /// front again, over the front switch the focus requests a moment later (#6097). So the focus releases the
    /// panel once it has fronted the target; the limit covers a focus that never does (refused, superseded,
    /// queued behind older ones). The fade-out already keeps the panel ordered in longer than that.
    func orderOutOnceFronted() -> () -> Void {
        guard !Preferences.fadeOutAnimation else {
            App.hideTilesPanelWithoutChangingKeyWindow()
            return {}
        }
        beginOrderOut()
        alphaValue = 0
        let generation = showGeneration
        let release = { [weak self] in
            guard let self, self.showGeneration == generation, self.isVisible else { return }
            App.hideTilesPanelWithoutChangingKeyWindow()
        }
        DispatchQueue.main.asyncAfter(deadline: .now() + Self.keyHoldLimit, execute: release)
        return release
    }

    private static let keyHoldLimit = DispatchTimeInterval.milliseconds(100)

    private func beginOrderOut() {
        MainThreadStall.step()
        SearchDiscoveryHint.shared.cancel()
        TilesView.clearNeedsLayout()
    }

    func show() {
        MainThreadStall.step()
        showGeneration &+= 1
        afterOrderOut = nil
        updateAppearance()
        // The panel may have been hidden (alpha=0) by `App.showUiOrCycleSelection` on a
        // cross-shortcut summon to mask the rebuild. Reveal it atomically now that contents
        // and Appearance are in their final state.
        alphaValue = 1
        makeKeyAndOrderFront(nil)
        // The artificial key-repeat measures its initial-delay grace from when the panel could be SEEN, and this
        // is the only anchor for that which is guaranteed to exist — see `SwitcherSession.panelShownAt`. Set
        // once per summon (a re-show within one session must not restart the grace under the user's fingers).
        if let session = SwitcherSession.current, session.panelShownAt == nil {
            session.panelShownAt = ProcessInfo.processInfo.systemUptime
        }
        ContextMenuEvents.toggle(true)
        CursorEvents.toggle(true)
        DispatchQueue.main.async { [weak session = SwitcherSession.current] in
            guard let session, SwitcherSession.current === session, session.gridIsPresented else { return }
            TilesView.scrollView.flashScrollers()
        }
        SearchDiscoveryHint.shared.switcherShown()
    }

    static func maxThumbnailsWidth(_ screen: NSScreen = NSScreen.preferred) -> CGFloat {
        if Preferences.effectiveAppearanceStyle(SwitcherSession.activeShortcutIndex) == .titles,
           let readableWidth = TilesView.layoutCache.comfortableReadabilityWidth {
            return (
                min(
                    screen.frame.width * Appearance.maxWidthOnScreen,
                    readableWidth + Appearance.intraCellPadding * 2 + Appearance.appIconLabelSpacing + Appearance.iconSize
                    // widthOfLongestTitle + Appearance.intraCellPadding * 2 + Appearance.appIconLabelSpacing + Appearance.iconSize
                ) - Appearance.windowPadding * 2
            ).rounded()
        }
        return (screen.frame.width * Appearance.maxWidthOnScreen - Appearance.windowPadding * 2).rounded()
    }

    static func maxThumbnailsHeight(_ screen: NSScreen = NSScreen.preferred) -> CGFloat {
        return (screen.frame.height * Appearance.maxHeightOnScreen - Appearance.windowPadding * 2).rounded()
    }

    static func updateMaxPossibleThumbnailSize() {
        let (w, h) = NSScreen.screens.reduce((CGFloat.zero, CGFloat.zero)) { acc, screen in
            (max(acc.0, TileView.maxThumbnailWidth(screen) * screen.backingScaleFactor),
            max(acc.1, TileView.maxThumbnailHeight(screen) * screen.backingScaleFactor))
        }
        maxPossibleThumbnailSize = NSSize(width: w.rounded(), height: h.rounded())
    }

    static func updateMaxPossibleAppIconSize() {
        let (w, h) = NSScreen.screens.reduce((CGFloat.zero, CGFloat.zero)) { acc, screen in
            // in Thumbnails Appearance, AppIcons can be used for windowless apps, thus much bigger than the app icon near the title
            if Preferences.effectiveAppearanceStyle(SwitcherSession.activeShortcutIndex) == .thumbnails {
                return (max(acc.0, TileView.maxThumbnailWidth(screen) * screen.backingScaleFactor),
                    max(acc.1, TileView.maxThumbnailHeight(screen) * screen.backingScaleFactor))
            } else {
                let size = TileView.iconSize(screen)
                return (max(acc.0, size.width * screen.backingScaleFactor),
                    max(acc.1, size.height * screen.backingScaleFactor))
            }
        }
        maxPossibleAppIconSize = NSSize(width: w.rounded(), height: h.rounded())
    }
}

extension TilesPanel: NSWindowDelegate {
    func windowDidResignKey(_ notification: Notification) {
        // other windows can steal key focus from alt-tab; we make sure that if it's active, if keeps key focus
        // dispatching to the main queue is necessary to introduce a delay in scheduling the makeKey; otherwise it is ignored
        DispatchQueue.main.async { [weak session = SwitcherSession.current] in
            if let current = SwitcherSession.current {
                guard session === current, current.gridIsPresented else { return }
                if !self.isKeyWindow { self.makeKeyAndOrderFront(nil) }
            } else {
                MainMenu.toggle(true)
            }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // we toggle the mainMenu off when showing the main window
        // this avoids command+q from quitting AltTab itself, or command+p from printing
        DispatchQueue.main.async { [weak session = SwitcherSession.current] in
            guard let session, SwitcherSession.current === session, self.isKeyWindow else { return }
            MainMenu.toggle(false)
            if TilesView.isSearchEditing {
                MainMenu.toggleEditMenu(true)
            }
        }
        // Refresh the window model once the main run loop next goes idle after showing — i.e. after AppKit has
        // finished ALL the show's main-thread work for this frame. A one-shot kCFRunLoopBeforeWaiting observer
        // fires only when the loop is about to sleep, so it provably can't preempt the render, yet still runs
        // ASAP with no timer guess. (Replaces a 0.25s timer, then a CATransaction-commit hook that fired mid
        // -render and let the reconcile's re-layout race the first frame.)
        let refreshObserver = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, 0) { observer, _ in
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            // The show is its own reason to re-read the world, and it does not wait out any quiet period:
            // a correction that lands after the user has already chosen is worth nothing.
            Applications.manuallyRefreshAllWindows()
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), refreshObserver, .commonModes)
    }
}
