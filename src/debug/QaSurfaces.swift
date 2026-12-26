#if DEBUG
import Cocoa

enum QaSurfaces {
    struct Info: Codable {
        let id: String
        // Omitting licenses on the wire requests all three states.
        let licenses: [String]?
    }

    struct Shown: Codable {
        let wids: [UInt32]
        let pages: Int
    }

    struct Pager {
        let scrollView: NSScrollView
        let top: CGFloat
        let bottom: CGFloat

        var pages: Int {
            let height = scrollView.contentView.bounds.height
            guard height > 0 else { return 1 }
            return max(1, Int(((bottom - top) / height - 0.01).rounded(.up)))
        }

        func scroll(to page: Int) {
            let clip = scrollView.contentView
            let docHeight = scrollView.documentView?.frame.height ?? 0
            let y = max(0, min(top + CGFloat(page) * clip.bounds.height, docHeight - clip.bounds.height))
            clip.scroll(to: NSPoint(x: 0, y: y))
            scrollView.reflectScrolledClipView(clip)
            // Overlay scrollers fade independently of layout.
            scrollView.verticalScroller?.alphaValue = 0
        }
    }

    private struct Target {
        var windows: (() -> [NSWindow])?
        var pager: (() -> Pager?)?
    }

    private struct Surface {
        let id: String
        let licenses: [String]?
        let inSettings: Bool
        let open: () -> Target
    }

    private static let trial = ["trial"]
    private static let expired = ["expired"]
    private static var current: Target?
    private static var currentId: String?
    private static var windowsBefore = Set<UInt32>()
    private static var popovers = NSHashTable<NSPopover>.weakObjects()
    private static var visualPopoverAnchor: NSWindow?
    private static var observingPopovers = false
    private static var renderGeneration = 0
    private enum RenderPhase { case preparing, settling, ready }
    private static var phase = RenderPhase.preparing

    static func command(_ raw: String) -> (any Encodable)? {
        switch raw {
            case "--qa-surfaces": return list()
            case "--qa-shown": return shown()
            case "--qa-close": closeAll(); return CliServer.noOutput
            default: break
        }
        let parts = raw.split(separator: "=", maxSplits: 1).map(String.init)
        guard parts.count == 2 else { return nil }
        switch parts[0] {
            case "--qa-open": return open(parts[1]) ? CliServer.noOutput : CliServer.error
            case "--qa-look": setLook(parts[1])
            case "--qa-license": setLicense(parts[1])
            case "--qa-page": page(Int(parts[1]) ?? 0)
            default: return nil
        }
        return CliServer.noOutput
    }

    static func list() -> [Info] {
        ProGradient.animationsDisabledForQa = true
        observePopovers()
        disableAnimations()
        return surfaces.map { Info(id: $0.id, licenses: $0.licenses) }
    }

    static func open(_ id: String) -> Bool {
        guard let surface = surfaces.first(where: { $0.id == id }) else { return false }
        observePopovers()
        pinVolatileContent()
        closeAll(keepSettings: surface.inSettings)
        currentId = id
        AnchoredPopover.qaPositioningView = positioningView
        let generation = renderGeneration
        if id != "switcher" { App.shared.activate(ignoringOtherApps: true) }
        if surface.inSettings { SettingsWindow.shared?.disableScreenUpdatesUntilFlush() }
        windowsBefore = Set(onScreenWindowNumbers())
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0
            context.allowsImplicitAnimation = false
            current = surface.open()
        }
        disableAnimations()
        current?.windows?().forEach { prepareForRendering($0, generation) }
        return true
    }

    static func shown() -> Shown {
        disableAnimations()
        if #available(macOS 27.3, *), currentId == "menubar.menu", Menubar.statusItem?.menu === Menubar.menu {
            let menuLayer = Int(CGWindowLevelForKey(.popUpMenuWindow))
            let ids = onScreenWindowNumbers { ($0[kCGWindowLayer as String] as? Int) == menuLayer }
            return Shown(wids: ids.filter { !windowsBefore.contains($0) }, pages: 1)
        }
        if #available(macOS 27.3, *), currentId?.hasPrefix("alert.") == true {
            let alert: NSWindow?
            if let sheet = current?.windows { alert = sheet().first } else { alert = NSApp.modalWindow }
            guard let alert, alert.isVisible, alert.isKeyWindow else { return Shown(wids: [], pages: 1) }
            if let editor = alert.firstResponder as? NSTextView, editor.isFieldEditor {
                // The separate sheet can still display the preselected key for one frame.
                editor.setSelectedRange(NSRange(location: 0, length: 0))
                alert.makeFirstResponder(nil)
                settleLayout(alert)
                return Shown(wids: [], pages: 1)
            }
            return Shown(wids: captureIds(for: alert), pages: 1)
        }
        let windows = current?.windows?() ?? []
        let pages = current?.pager?()?.pages ?? 1
        let wids = windows.isEmpty
            ? onScreenWindowNumbers().filter { !windowsBefore.contains($0) }
            : windows.filter { $0.isVisible }.compactMap { UInt32(exactly: $0.windowNumber) }
        let numbered = NSApp.windows.compactMap { window in
            UInt32(exactly: window.windowNumber).map { ($0, window) }
        }
        let byNumber = Dictionary(numbered, uniquingKeysWith: { first, _ in first })
        // A modal alert can bring the underlying form forward at the same time.
        let modal = NSApp.modalWindow.flatMap { m in wids.contains { $0 == UInt32(exactly: m.windowNumber) } ? m : nil }
        let generation = renderGeneration
        guard !wids.isEmpty else { return Shown(wids: [], pages: pages) }
        if phase != .ready {
            if phase == .preparing {
                let renderedWindows = windows.isEmpty ? wids.compactMap { byNumber[$0] } : windows
                renderedWindows.forEach { prepareForRendering($0, generation) }
                if currentId != "switcher", let front = modal ?? wids.first.flatMap({ byNumber[$0] }) {
                    App.shared.activate(ignoringOtherApps: true)
                    front.makeKey()
                    front.makeFirstResponder(nil)
                    settleLayout(front)
                    guard NSApp.isActive, front.isKeyWindow else { return Shown(wids: [], pages: pages) }
                }
                guard generation == renderGeneration else { return Shown(wids: [], pages: pages) }
                phase = .settling
                finishRendering(renderedWindows, generation)
            }
            return Shown(wids: [], pages: pages)
        }
        if currentId != "switcher", let front = modal ?? wids.first.flatMap({ byNumber[$0] }) {
            guard NSApp.isActive, front.isKeyWindow else {
                // AppKit can make the alert key before its modal session starts, then return focus to the form.
                if front === modal {
                    front.makeKey()
                    front.makeFirstResponder(nil)
                }
                return Shown(wids: [], pages: pages)
            }
        }
        return Shown(wids: wids, pages: pages)
    }

    static func page(_ n: Int) {
        current?.pager?()?.scroll(to: n)
        current?.windows?().forEach(settleLayout)
    }

    static func setLook(_ look: String) {
        SettingsWindow.qaDiscard()
        let appearance = NSAppearance(named: look == "dark" ? .darkAqua : .aqua)
        App.shared.appearance = appearance
        Menubar.menu.appearance = appearance
    }

    static func setLicense(_ license: String) {
        QaLifecycleEnvironment.visualNow = Calendar(identifier: .gregorian).date(from:
            DateComponents(year: 2026, month: 10, day: 21, hour: 12))
        SettingsWindow.qaDiscard()
        switch license {
            case "trial":
                LicenseManager.shared.mockTrialDay(4)
            case "expired":
                LicenseManager.shared.mockTrialDay(40)
            default:
                LicenseManager.shared.mockProUser()
        }
        Menubar.menubarIconCallback(nil)
    }

    static func closeAll(keepSettings: Bool = false) {
        ProPromptHost.windowPresentation.cancel()
        renderGeneration += 1
        phase = .preparing
        currentId = nil
        Menubar.menu.cancelTrackingWithoutAnimation()
        if NSApp.modalWindow != nil { NSApp.abortModal() }
        popovers.allObjects.forEach { $0.close() }
        AnchoredPopover.qaPositioningView = nil
        visualPopoverAnchor?.orderOut(nil)
        Popover.shared.hide()
        if SwitcherSession.isActive { App.hideUi() }
        for parent in [SettingsWindow.shared, FeedbackWindow.shared].compactMap({ $0 }) {
            guard let sheet = parent.attachedSheet else { continue }
            sheet.animationBehavior = .none
            QaSheetAnimation.disable(on: sheet)
            parent.endSheet(sheet)
            sheet.orderOut(nil)
        }
        if !keepSettings { SettingsWindow.qaDiscard() }
        let windows: [NSWindow?] = [AboutWindow.shared, FeedbackWindow.shared, PermissionsWindow.shared,
            Day15FullUpgradeWindow.shared, Day35FinalWindow.shared]
        windows.compactMap { $0 }.filter { $0.isVisible }.forEach { $0.close() }
        PermissionsWindow.qaForceMissing = false
        current = nil
    }

    private static let surfaces: [Surface] = settingsSurfaces() + controlsSurfaces() + sheetSurfaces()
        + windowSurfaces() + proSurfaces() + alertSurfaces() + menubarSurfaces()

    private static func settingsSurfaces() -> [Surface] {
        ["appearance", "general", "exceptions"].map { section in
            Surface(id: "settings.\(section)", licenses: nil, inSettings: true) { settings(section) }
        } + [Surface(id: "settings.upgrade", licenses: nil, inSettings: true) { settings(nil) }]
    }

    private static func controlsSurfaces() -> [Surface] {
        let segments = ["filtering", "appearance", "ordering"]
        return [false, true].flatMap { gesture in
            segments.enumerated().map { segment, name in
                Surface(id: "settings.controls.\(gesture ? "gesture" : "shortcut").\(name)", licenses: nil, inSettings: true) {
                    _ = settings("controls")
                    ControlsTab.qaSelect(gesture: gesture, segment: segment)
                    return settings("controls")
                }
            }
        } + [Surface(id: "popover.gesture-info", licenses: nil, inSettings: true) {
            _ = settings("controls")
            ControlsTab.qaSelect(gesture: true, segment: 0)
            hoverInfoButton(in: SettingsWindow.shared)
            return Target()
        }]
    }

    private static func sheetSurfaces() -> [Surface] {
        SettingsSheet.allCases.map { sheet in
            Surface(id: "sheet.\(sheet.rawValue)", licenses: nil, inSettings: true) {
                _ = settings(nil)
                SettingsWindow.shared?.link(sheet).open()
                return Target(windows: { [SettingsWindow.shared?.attachedSheet].compactMap { $0 } })
            }
        } + [Surface(id: "popover.hide-status-icons-info", licenses: nil, inSettings: true) {
            _ = settings(nil)
            SettingsWindow.shared?.link(.style).open()
            hoverInfoButton(in: SettingsWindow.shared?.attachedSheet)
            return Target()
        }]
    }

    private static func windowSurfaces() -> [Surface] {
        [
            Surface(id: "about", licenses: nil, inSettings: false) {
                App.showAboutWindow()
                return target(AboutWindow.shared) { AboutWindow.shared.flatMap { documentPager($0.contentView as? NSScrollView) } }
            },
            Surface(id: "feedback", licenses: nil, inSettings: false) { feedback(nil) },
            Surface(id: "feedback.bug", licenses: nil, inSettings: false) { feedback("selectBug") },
            Surface(id: "feedback.suggestion", licenses: nil, inSettings: false) { feedback("selectEnhancement") },
            Surface(id: "permissions", licenses: nil, inSettings: false) { permissions(granted: true) },
            Surface(id: "permissions.missing", licenses: nil, inSettings: false) { permissions(granted: false) },
        ]
    }

    private static func proSurfaces() -> [Surface] {
        let reasons: [(String, HardGateReason?)] = [
            ("not-engaged", nil),
            ("extra-shortcut", .feature(.extraShortcut(index: 1))),
            ("search", .feature(.searchInSwitcher)),
            ("app-icons", .proPreferences(appearanceStyle: .appIcons, shortcut: false)),
            ("titles", .proPreferences(appearanceStyle: .titles, shortcut: false)),
        ]
        return [
            Surface(id: "pro.welcome.new", licenses: trial, inSettings: false) { welcome(freshInstall: true) },
            Surface(id: "pro.welcome.upgrade", licenses: trial, inSettings: false) { welcome(freshInstall: false) },
            Surface(id: "pro.day4-tour", licenses: trial, inSettings: false) { Day4TourPopover.show(); return Target() },
            Surface(id: "pro.day35-final", licenses: expired, inSettings: false) {
                ProPromptWindow.showWithTrialEvidence { evidence in
                    let window = Day35FinalWindow(evidence: evidence, preferred: ProTransitionManager.shared.state.lastIntent)
                    Day35FinalWindow.shared = window
                    App.showSecondaryWindow(window)
                }
                return Target()
            },
        ] + reasons.flatMap { name, reason in
            [
                Surface(id: "pro.day15-full-upgrade.\(name)", licenses: expired, inSettings: false) {
                    let previous = UsageStats.qaEvidence
                    if case let .proPreferences(style?, _) = reason {
                        UsageStats.qaEvidence = ProJourneyEvidence(searches: UsageStats.qaPinned?["searches"]?.count,
                            extraShortcuts: UsageStats.qaPinned?["triggersExtraShortcuts"]?.count, adoptedStyle: style.index)
                    }
                    Day15FullUpgradeWindow.show(for: reason)
                    UsageStats.qaEvidence = previous
                    return target(Day15FullUpgradeWindow.shared)
                },
                Surface(id: "pro.day15-hard-gate.\(name)", licenses: expired, inSettings: false) {
                    Day15HardGatePopover.show(for: reason)
                    return Target()
                },
            ]
        }
    }

    // NSAlert owns its sheet, so animation must be disabled before presentation.
    static func prepareAlert(_ alert: NSAlert) {
        guard currentId?.hasPrefix("alert.") == true, Preferences.qaPristine else { return }
        QaSheetAnimation.disable(on: alert.window)
    }

    private static func alertSurfaces() -> [Surface] {
        let appModal: [(String, () -> Void)] = [
            ("settings-not-saved.symlink", { PreferencesPersistenceCheck.debugShowDialog(symlinked: true) }),
            ("settings-not-saved.unwritable", { PreferencesPersistenceCheck.debugShowDialog(symlinked: false) }),
        ]
        let settingsSheets: [(String, String?, () -> Void)] = [
            ("reset-settings", "general", { GeneralTab.resetPreferences() }),
            ("language-change", "general", { GeneralTab.setLanguageCallback(NSControl()) }),
            ("conflicting-shortcut", "controls", { _ = ControlsTab.confirmUnassigningConflict("• " + NSLocalizedString("Show", comment: "Menubar option")) }),
            ("activate-license", nil, { UpgradeTab.presentActivationSheet() }),
            ("activation-failed", nil, { UpgradeTab.presentActivationSheet(prefilledKey: "QA-LICENSE-KEY", autoFailedHint: true) }),
            ("seat-limit", nil, { UpgradeTab.presentSeatLimitSheet(key: "QA-LICENSE-KEY", instances: seats) }),
            ("license-error", nil, { UpgradeTab.presentLicenseError(NSLocalizedString("Activation failed", comment: ""), LicenseAPIError.invalidKey) }),
            ("license-error.details", nil, {
                UpgradeTab.presentLicenseError(NSLocalizedString("Activation failed", comment: ""),
                    LicenseAPIError.invalidResponse(debugInfo: "HTTP 500\n{\"error\": \"qa\"}"))
            }),
        ]
        return appModal.map { name, show in
            Surface(id: "alert.\(name)", licenses: nil, inSettings: false) {
                later(show)
                return Target()
            }
        } + settingsSheets.map { name, section, show in
            Surface(id: "alert.\(name)", licenses: nil, inSettings: true) {
                _ = settings(section)
                later(show)
                return Target(windows: { [SettingsWindow.shared?.attachedSheet].compactMap { $0 } })
            }
        } + [Surface(id: "alert.feedback-confirm", licenses: nil, inSettings: false) {
            _ = feedback("selectEnhancement")
            later { _ = FeedbackWindow.shared?.perform(NSSelectorFromString("sendCallback")) }
            return Target(windows: { [FeedbackWindow.shared?.attachedSheet].compactMap { $0 } })
        }]
    }

    // Display notches and other apps can obscure the status item.
    private static func menubarSurfaces() -> [Surface] {
        [
            Surface(id: "menubar.menu", licenses: nil, inSettings: false) {
                later { Menubar.popUpMenu() }
                return Target()
            },
            Surface(id: "switcher", licenses: ["pro"], inSettings: false) {
                App.showUi(0)
                return target(TilesPanel.shared)
            },
        ]
    }

    // A modal or menu tracking loop can keep the calling thread from replying until dismissal.
    private static func later(_ body: @escaping () -> Void) {
        RunLoop.main.perform(inModes: [.default]) {
            precondition(Thread.isMainThread)
            body()
        }
    }

    private static func settings(_ section: String?) -> Target {
        let window = SettingsWindow.shared ?? SettingsWindow()
        App.showSecondaryWindow(window)
        window.orderFrontRegardless()
        window.qaShow(section)
        return Target(windows: { [SettingsWindow.shared].compactMap { $0 } },
                      pager: { SettingsWindow.shared?.qaPager(section) })
    }

    private static func feedback(_ selector: String?) -> Target {
        App.sparkleDelegate?.cachedResult = .upToDate
        App.showFeedbackPanel()
        if let selector { _ = FeedbackWindow.shared?.perform(NSSelectorFromString(selector)) }
        return target(FeedbackWindow.shared)
    }

    // Each permission check repaints these indicators.
    private static func permissions(granted: Bool) -> Target {
        PermissionsWindow.qaForceMissing = !granted
        App.showPermissionsWindow()
        PermissionsWindow.updatePermissionViews()
        return target(PermissionsWindow.shared)
    }

    private static func welcome(freshInstall: Bool) -> Target {
        Day1WelcomeLetterPopover.show(forceFreshInstall: freshInstall)
        return Target()
    }

    private static func target(_ window: NSWindow?, pager: (() -> Pager?)? = nil) -> Target {
        Target(windows: { [window].compactMap { $0 } }, pager: pager)
    }

    private static func documentPager(_ scrollView: NSScrollView?) -> Pager? {
        guard let scrollView, let document = scrollView.documentView else { return nil }
        scrollView.layoutSubtreeIfNeeded()
        return Pager(scrollView: scrollView, top: 0, bottom: document.frame.height)
    }

    private static func hoverInfoButton(in window: NSWindow?) {
        guard let root = window?.contentView, let button = firstInfoButton(root) else { return }
        let event = NSEvent.mouseEvent(with: .mouseMoved, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: window?.windowNumber ?? 0, context: nil, eventNumber: 0, clickCount: 0, pressure: 0)
        if let event { button.onMouseEntered?(event, button) }
    }

    private static func firstInfoButton(_ view: NSView) -> ClickHoverImageView? {
        if let button = view as? ClickHoverImageView, button.onMouseEntered != nil, !button.isHiddenOrHasHiddenAncestor {
            return button
        }
        for subview in view.subviews {
            if let found = firstInfoButton(subview) { return found }
        }
        return nil
    }

    // AppKit clamps wide popovers to the screen edge and shifts the arrow with the status item.
    private static func positioningView(_ proposed: NSView) -> NSView {
        guard currentId != nil, proposed === Menubar.statusItem?.button,
              let screen = proposed.window?.screen else { return proposed }
        let window = visualPopoverAnchor ?? makeVisualPopoverAnchor()
        visualPopoverAnchor = window
        window.appearance = proposed.effectiveAppearance
        window.setFrameOrigin(NSPoint(x: screen.frame.midX, y: screen.visibleFrame.maxY))
        window.orderFrontRegardless()
        return window.contentView!
    }

    private static func makeVisualPopoverAnchor() -> NSWindow {
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 1, height: 1), styleMask: .borderless, backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.isOpaque = false
        window.backgroundColor = .clear
        window.ignoresMouseEvents = true
        window.level = .statusBar
        window.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        return window
    }

    private static let seats = [
        ActiveInstance(id: "qa-instance-1", machineName: "MacBook Pro", lastSeenAt: Date(timeIntervalSince1970: 1_767_225_600)),
        ActiveInstance(id: "qa-instance-2", machineName: "Mac mini", lastSeenAt: Date(timeIntervalSince1970: 1_769_904_000)),
    ]

    private static func pinVolatileContent() {
        ProTransitionState.defaults.removeObject(forKey: "proJourney.lastMessageAt")
        let now = Int(Date().timeIntervalSince1970)
        // A sample right on the weekly boundary can expire between pinning and capture.
        let triggers = (0..<4600).map { now - 60 - 300 * $0 }
        UsageStats.qaPinned = [
            "triggers": triggers,
            "triggersAppIcons": triggers.enumerated().filter { $0.offset % 4 == 0 }.map { $0.element },
            "triggersExtraShortcuts": triggers.enumerated().filter { $0.offset % 7 == 0 }.map { $0.element },
            "searches": triggers.enumerated().filter { $0.offset % 10 == 0 }.map { $0.element },
        ]
        App.sparkleDelegate?.cachedResult = .upToDate
    }

    private static func observePopovers() {
        guard !observingPopovers else { return }
        observingPopovers = true
        NotificationCenter.default.addObserver(forName: NSPopover.willShowNotification, object: nil, queue: .main) { note in
            if let popover = note.object as? NSPopover {
                precondition(Thread.isMainThread)
                popover.animates = false
                popovers.add(popover)
            }
        }
    }

    private static func disableAnimations() {
        NSApp.windows.forEach { $0.animationBehavior = .none }
    }

    private static func settleLayout(_ window: NSWindow) {
        guard let view = window.contentView else { return }
        view.needsUpdateConstraints = true
        view.updateConstraintsForSubtreeIfNeeded()
        view.needsLayout = true
        view.layoutSubtreeIfNeeded()
        view.needsDisplay = true
        view.displayIfNeeded()
        CATransaction.flush()
    }

    private static func prepareForRendering(_ window: NSWindow, _ generation: Int) {
        guard generation == renderGeneration else { return }
        window.animationBehavior = .none
        if window is SettingsWindow {
            window.collectionBehavior.insert(.canJoinAllSpaces)
            App.shared.activate(ignoringOtherApps: true)
            window.makeKeyAndOrderFront(nil)
            window.orderFrontRegardless()
        }
        alignToBackingPixels(window)
        window.disableScreenUpdatesUntilFlush()
        settleLayout(window)
        if window is SettingsWindow {
            ControlsTab.qaClearHover()
            ExceptionsTab.qaClearHover()
            (window as? SettingsWindow)?.qaHideScrollers()
            settleLayout(window)
        }
    }

    private static func alignToBackingPixels(_ window: NSWindow) {
        let scale = window.screen?.backingScaleFactor ?? NSScreen.preferred?.backingScaleFactor ?? 1
        guard scale > 0 else { return }
        let origin = window.frame.origin
        window.setFrameOrigin(NSPoint(x: (origin.x * scale).rounded() / scale,
                                      y: (origin.y * scale).rounded() / scale))
    }

    private static func finishRendering(_ windows: [NSWindow], _ generation: Int) {
        var idlePass = 0
        let observer = CFRunLoopObserverCreateWithHandler(nil, CFRunLoopActivity.beforeWaiting.rawValue, true,
                                                          CFIndex.max) { observer, _ in
            guard generation == renderGeneration else {
                if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
                return
            }
            idlePass += 1
            if idlePass == 1 {
                windows.forEach(settleLayout)
                DispatchQueue.main.async {}
                return
            }
            if let observer { CFRunLoopRemoveObserver(CFRunLoopGetMain(), observer, .commonModes) }
            windows.forEach(settleLayout)
            if generation == renderGeneration { phase = .ready }
        }
        CFRunLoopAddObserver(CFRunLoopGetMain(), observer, .commonModes)
    }

    // On macOS 27.3 an alert’s key window can differ from the window ScreenCaptureKit lists.
    private static func captureIds(for alert: NSWindow) -> [UInt32] {
        guard let top = NSScreen.screens.first?.frame.maxY else { return [] }
        let frame = alert.frame
        let centre = CGPoint(x: frame.midX, y: top - frame.midY)
        let candidates = onScreenWindowNumbers { info in
            guard let raw = info[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw) else { return false }
            return bounds.contains(centre) && abs(bounds.midX - centre.x) < 10 && abs(bounds.midY - centre.y) < 32
                && abs(bounds.width - frame.width) < 180 && abs(bounds.height - frame.height) < 180
        }
        if let number = UInt32(exactly: alert.windowNumber), candidates.contains(number) { return [number] }
        let parent = alert.sheetParent.flatMap { UInt32(exactly: $0.windowNumber) }
        let appeared = candidates.filter { $0 != parent && !windowsBefore.contains($0) }
        return appeared.count == 1 ? appeared : []
    }

    private static func onScreenWindowNumbers(matching predicate: ([String: Any]) -> Bool = { _ in true }) -> [UInt32] {
        let pid = ProcessInfo.processInfo.processIdentifier
        let infos = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        let excluded = Set([QAMenu.shared?.windowNumber, Menubar.statusItem?.button?.window?.windowNumber,
                            visualPopoverAnchor?.windowNumber].compactMap { $0 })
        return infos.compactMap { info in
            guard info[kCGWindowOwnerPID as String] as? pid_t == pid,
                  let number = info[kCGWindowNumber as String] as? UInt32,
                  !excluded.contains(Int(number)), predicate(info) else { return nil }
            return number
        }
    }
}
#endif
