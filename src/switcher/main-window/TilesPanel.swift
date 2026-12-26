import Cocoa

class TilesPanel: NSPanel, SwitcherAuxiliarySurface {
    override var canBecomeKey: Bool { true }
    override func accessibilityChildren() -> [Any]? {
        let children = super.accessibilityChildren() ?? []
        guard let hint = SearchDiscoveryHint.shared.accessibilityGroup else { return children }
        return children + [hint]
    }
    private(set) static var maxPossibleThumbnailSize = NSSize.zero
    private(set) static var appIconPixels: CGFloat = 0
    private(set) static var windowId: CGWindowID?
    static let shared = TilesPanel()
    private var frozenTopCenter: NSPoint?
    private var highWaterHeight: CGFloat = 0
    private var showGeneration: UInt = 0
    private var afterOrderOut: (() -> Void)?

    private convenience init() {
        self.init(contentRect: .zero, styleMask: .nonactivatingPanel, backing: .buffered, defer: false)
        delegate = self
        applyFloatingPanelChrome()
        TilesView.initialize()
        contentView = TilesView.contentView
        // A screen-saver level panel can cover alerts. The pop-up level still places it above context menus.
        level = .popUpMenu
        setAccessibilityLabel(App.name)
        updateAppearance()
        Self.windowId = CGWindowID(exactly: windowNumber)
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
        TilesView.clearNeedsLayout()
        SearchDiscoveryHint.shared.refreshAfterVisibleWork()
    }

    private func repositionOrFreeze() {
        let size = frame.size
        guard TilesView.isSearchModeOn else {
            NSScreen.preferred?.repositionPanel(self)
            resetFrozenPosition()
            return
        }
        if size.height > highWaterHeight {
            NSScreen.preferred?.repositionPanel(self)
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
            let finish: () -> Void = {
                guard self.showGeneration == generation else { return }
                super.orderOut(sender)
                self.runAfterOrderOut()
            }
            NSAnimationContext.runAnimationGroup({ _ in animator().alphaValue = 0 }) {
                deliverOnMain(finish)
            }
        } else {
            // Alpha zero masks a rebuild on the next shortcut. CoreAnimation submits both changes together at the end of this turn.
            alphaValue = 0
            super.orderOut(sender)
            runAfterOrderOut()
        }
    }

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

    // Ordering out before the target is frontmost lets CapCut take the keyboard back (#6097). Bound the wait in case focus fails.
    func orderOutOnceFronted() -> () -> Void {
        guard !Preferences.fadeOutAnimation else {
            App.hideTilesPanelWithoutChangingKeyWindow()
            return {}
        }
        beginOrderOut()
        alphaValue = 0
        let generation = showGeneration
        let release = MainQueueAction { [weak self] in
            guard let self, self.showGeneration == generation, self.isVisible else { return }
            let start = DispatchTime.now()
            App.hideTilesPanelWithoutChangingKeyWindow()
            FocusIntents.shared.panelDismissed(from: start)
        }
        release.schedule(at: .now() + Self.keyHoldLimit)
        return { release.perform() }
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
        alphaValue = 1
        makeKeyAndOrderFront(nil)
        // Key repeat needs the first visible frame of this session even when the panel is shown again.
        if let session = SwitcherSession.current, session.panelShownAt == nil {
            session.panelShownAt = ProcessInfo.processInfo.systemUptime
        }
        ContextMenuEvents.toggle(true)
        CursorEvents.toggle(true)
        DispatchQueue.main.async { [weak opening = SwitcherSession.current?.opening] in
            guard opening?.isPresented == true else { return }
            TilesView.scrollView.flashScrollers()
        }
        SearchDiscoveryHint.shared.switcherShown()
    }

    static func updateCaptureLimits() {
        let screens = NSScreen.screens
        guard !screens.isEmpty else { return }
        let selections = Set(SwitcherProfile.allCases.map { profile in
            AppearanceLayout.Selection(style: Preferences.effectiveAppearanceStyle(profile.index),
                size: Preferences.effectiveAppearanceSize(profile.index))
        })
        var thumbnails = CGSize.zero
        var pixels: CGFloat = 0
        for screen in screens {
            let scale = screen.backingScaleFactor
            let tile = TileGeometry(Appearance.layout, screen: screen.frame.size,
                readableWidth: TilesView.layoutCache.comfortableReadabilityWidth).maxTileSize
            thumbnails.width = max(thumbnails.width, (tile.width * scale).rounded())
            thumbnails.height = max(thumbnails.height, (tile.height * scale).rounded())
            guard let display = screen.measurements() else { continue }
            for selection in selections {
                pixels = max(pixels, selection.iconPixels(on: display, scale: scale, modern: Appearance.modern))
            }
        }
        maxPossibleThumbnailSize = thumbnails
        appIconPixels = pixels
    }
}

extension TilesPanel: NSWindowDelegate {
    func windowDidResignKey(_ notification: Notification) {
        // A competing key window makes AppKit ignore an immediate makeKey.
        DispatchQueue.main.async { [weak opening = SwitcherSession.current?.opening] in
            if SwitcherSession.current != nil {
                guard opening?.isPresented == true else { return }
                if !self.isKeyWindow { self.makeKeyAndOrderFront(nil) }
            } else {
                MainMenu.use(.application)
            }
        }
    }

    func windowDidBecomeKey(_ notification: Notification) {
        // Disable app menus so Command-Q and Command-P don't act on AltTab while switching.
        DispatchQueue.main.async { [weak opening = SwitcherSession.current?.opening] in
            guard let session = opening?.session, self.isKeyWindow else { return }
            if session.pendingPreviewId != nil { WindowThumbnails.previewSelectedIfNeeded() }
            MainMenu.use(.switcher(TilesView.searchMode))
        }
        // A before-waiting observer with order zero can launch SkyLight reads before CoreAnimation
        // flushes. Those reads share its connection lock even on a background queue.
        let refreshObserver = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, false, CFIndex.max) { _, _ in
            Applications.manuallyRefreshAllWindows()
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), refreshObserver, .commonModes)
    }
}
