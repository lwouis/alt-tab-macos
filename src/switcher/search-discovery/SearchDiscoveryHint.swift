import Cocoa
import ShortcutRecorder

final class SearchDiscoveryHint {
    static let shared = SearchDiscoveryHint()
    private var history = SearchDiscoveryPolicy.History()
    private typealias Tip = SearchDiscoveryPolicy.Tip
    private typealias Audience = SearchDiscoveryPolicy.Audience
    private var panel: SearchDiscoveryPanel?
    private var material: (kind: EffectViewKind, view: EffectView)?
    private var displayed: (opportunity: SearchDiscoveryPolicy.Opportunity, tip: Tip)?
    private var isDisplayed: Bool { displayed?.opportunity.isDisplayed(current: SwitcherSession.current?.searchDiscovery) == true }
    private var observers = [NSObjectProtocol]()
    private var refreshScheduled = false
    private var initialized = false
    private let defaults = UserDefaults.standard
    #if DEBUG
    private var previewNextSession: Tip?

    func showForQA(extraShortcut: Bool = false) {
        cancel()
        previewNextSession = extraShortcut ? .extraShortcut : .search
    }
    #endif

    func contains(_ screenPoint: CGPoint) -> Bool {
        guard isDisplayed, let panel, panel.isVisible, panel.alphaValue > 0 else { return false }
        return panel.frame.contains(screenPoint)
    }

    var accessibilityGroup: NSView? {
        isDisplayed ? panel?.contentView : nil
    }

    func initialize() {
        guard !initialized else { return }
        initialized = true
        var combined = SearchDiscoveryPolicy.History(defaults: defaults)
        combined.resolvePreviousUsage(search: history.hasSearched, extra: history.hasUsedExtraShortcut)
        history = combined
        UsageStats.loadPreviousUsage { [weak self] search, extraShortcut in
            guard let self else { return }
            history.resolvePreviousUsage(search: search, extra: extraShortcut)
            history.persistUsage(in: defaults)
        }
        observe(NSMenu.didBeginTrackingNotification) { $0.cancel() }
        observe(NSWindow.didBecomeKeyNotification) { hint in
            if hint.isOtherUIBlocking { hint.cancel() }
        }
        observe(NSWindow.didMoveNotification) { $0.refreshAfterVisibleWork() }
        observe(NSWindow.didResizeNotification) { $0.refreshAfterVisibleWork() }
        observe(NSApplication.didChangeScreenParametersNotification) { $0.cancel() }
        observe(ProTransitionManager.proLockStateDidChangeNotification) { $0.refreshAfterVisibleWork() }
        for name in [
            NSWorkspace.didActivateApplicationNotification,
            NSWorkspace.activeSpaceDidChangeNotification,
            NSWorkspace.sessionDidResignActiveNotification,
        ] {
            observers.append(NSWorkspace.shared.notificationCenter.observeOnMain(name) { [weak self] in self?.cancel() })
        }
        let name = NSWorkspace.accessibilityDisplayOptionsDidChangeNotification
        observers.append(NSWorkspace.shared.notificationCenter.observeOnMain(name) { [weak self] in
            self?.refreshAfterVisibleWork()
        })
    }

    private func observe(_ name: Notification.Name, _ action: @escaping (SearchDiscoveryHint) -> Void) {
        observers.append(NotificationCenter.default.observeOnMain(name) { [weak self] in
            if let self { action(self) }
        })
    }

    func switcherShown() {
        guard initialized, let session = SwitcherSession.current, session.searchDiscovery.schedule() else { return }
        #if DEBUG
        session.searchDiscovery.preview = previewNextSession
        previewNextSession = nil
        #endif
        // Start on the next turn, after the transaction revealing the switcher can commit.
        DispatchQueue.main.async { [weak session] in
            guard let session, session === SwitcherSession.current else { return }
            DispatchQueue.main.asyncAfter(deadline: .now() + SearchDiscoveryPolicy.displayDelay) { [weak session] in
                guard let session else { return }
                self.presentIfEligible(session)
            }
        }
    }

    private func presentIfEligible(_ session: SwitcherSession) {
        MainThreadStall.step()
        let opportunity = session.searchDiscovery
        guard opportunity.isReady(current: SwitcherSession.current?.searchDiscovery, now: ProcessInfo.processInfo.systemUptime),
              TilesPanel.shared.isVisible, TilesPanel.shared.alphaValue > 0 else { return }
        let now = LicenseManager.shared.clock.now
        if opportunity.recordsHistory {
            guard access.isEligible, Preferences.store.bool("showSearchHint"), !ProTransitionManager.shared.userOptedOut,
                  history.canPresent(at: now, messageShownToday: ProTransitionManager.shared.state.messageShownToday(now)) else { return }
        }
        let audience = audience()
        let search = usableShortcut()
        let extra = prefersExtra(session, audience.total, search) && audience.canDemonstrateActiveApp ? extraShortcutCandidate() : nil
        let tip: Tip = extra == nil ? .search : .extraShortcut
        guard let shortcut = extra?.shortcut ?? search,
              opportunity.isEligible(context: context(tip, audience), history: history) else { return }
        let hint = panel ?? SearchDiscoveryPanel()
        panel = hint
        guard let frame = prepareFrame(hint, shortcut, extra) else { return }
        hint.setFrame(frame, display: false)
        guard opportunity.isEligible(context: context(tip, audience), history: history),
              opportunity.beginDisplay(current: SwitcherSession.current?.searchDiscovery, now: ProcessInfo.processInfo.systemUptime) else { return }
        displayed = (opportunity, tip)
        hint.onDismiss = { [weak self, weak opportunity] in
            guard let self, let opportunity, isDisplayed, displayed?.opportunity === opportunity else { return }
            cancel()
            if opportunity.recordsHistory { Preferences.set("showSearchHint", "false") }
        }
        hint.contentView?.setAccessibilityParent(TilesPanel.shared)
        hint.level = TilesPanel.shared.level
        hint.alphaValue = 1
        TilesPanel.shared.addChildWindow(hint, ordered: .above)
        guard opportunity.recordsHistory, opportunity.isDisplayed(current: SwitcherSession.current?.searchDiscovery),
              hint.isVisible, history.recordExposure(at: now, tip: tip) else { return }
        ProTransitionManager.shared.state.recordMessage()
        history.persistExposure(in: defaults)
    }

    private func prefersExtra(_ session: SwitcherSession, _ count: Int, _ search: Shortcut?) -> Bool {
        #if DEBUG
        if let preview = session.searchDiscovery.preview { return preview == .extraShortcut }
        #endif
        return history.prefersExtraShortcut(windowCount: count, canSearch: search.flatMap(SearchDiscoveryShortcut.label) != nil)
    }

    func cancel() {
        SwitcherSession.current?.searchDiscovery.cancel()
        displayed?.opportunity.cancel()
        displayed = nil
        panel?.onDismiss = nil
        guard let panel, panel.alphaValue > 0 else { return }
        panel.alphaValue = 0
        // Do not order another AppKit window out before the switcher's dismissal/focus has rendered.
        DispatchQueue.main.async { [weak self, weak panel] in
            guard self?.displayed == nil, let panel, panel.alphaValue == 0 else { return }
            panel.parent?.removeChildWindow(panel)
            panel.orderOut(nil)
        }
    }

    func extraShortcutWasUsed() {
        guard history.hasUsedExtraShortcut != true else { return }
        history.recordExtraShortcut()
        cancel()
        DispatchQueue.main.async { self.history.persistUsage(in: self.defaults) }
    }

    func searchWasUsed() {
        history.recordSearch()
        cancel()
        DispatchQueue.main.async { self.history.persistUsage(in: self.defaults) }
    }

    func refreshAfterVisibleWork() {
        guard isDisplayed, !refreshScheduled else { return }
        refreshScheduled = true
        DispatchQueue.main.async {
            self.refreshScheduled = false
            self.refresh()
        }
    }

    private func refresh() {
        guard let displayed, isDisplayed, let panel else { return }
        let audience = audience()
        let extra = displayed.tip == .extraShortcut && audience.canDemonstrateActiveApp ? extraShortcutCandidate() : nil
        guard displayed.opportunity.isEligible(context: context(displayed.tip, audience), history: history),
              let shortcut = displayed.tip == .search ? usableShortcut() : extra?.shortcut,
              let frame = prepareFrame(panel, shortcut, extra) else { cancel(); return }
        if panel.frame != frame { panel.setFrame(frame, display: false) }
    }

    private func prepareFrame(_ panel: SearchDiscoveryPanel, _ shortcut: Shortcut, _ offeredExtra: ExtraShortcutHint?) -> NSRect? {
        guard let screen = TilesPanel.shared.screen, let label = SearchDiscoveryShortcut.label(shortcut) else { return nil }
        let kind = requiredEffectViewKind()
        if material?.kind != kind {
            let view = makeEffectView(for: kind)
            material = (kind, view)
            panel.setMaterial(view)
        }
        material?.view.updateAppearance(cornerRadius: 0)
        let size = panel.prepare(shortcut: label,
                                 spokenShortcut: shortcut.readableStringRepresentation(isASCII: false),
                                 dark: Appearance.currentTheme == .dark,
                                 highContrast: NSWorkspace.shared.accessibilityDisplayShouldIncreaseContrast,
                                 maxWidth: screen.visibleFrame.width - 16,
                                 title: offeredExtra?.title, instruction: offeredExtra?.instruction,
                                 holdKey: offeredExtra.map { (label: $0.holdLabel, spoken: $0.holdSpoken) })
        return SearchDiscoveryPolicy.frame(size: size, switcher: TilesPanel.shared.frame, visibleScreen: screen.visibleFrame)
    }

    private func audience() -> Audience {
        Audience(Windows.list, frontmost: Applications.frontmostPid) {
            $0.shouldShowTheUser && !$0.isWindowlessApp ? $0.application.pid : nil
        }
    }

    private var access: SearchDiscoveryPolicy.Access {
        let license = LicenseManager.shared
        switch license.state {
        case .trial: return .trial(day: license.daysSinceTrialStart)
        case .pro: return .pro
        case .unavailable, .trialNotStarted, .trialExpired, .proExpired: return .locked
        }
    }

    private func context(_ tip: Tip, _ audience: Audience) -> SearchDiscoveryPolicy.Context {
        SearchDiscoveryPolicy.Context(access: access, windowCount: audience.total,
            enabled: Preferences.store.bool("showSearchHint"), optedOut: ProTransitionManager.shared.userOptedOut,
            searchActive: TilesView.isSearchModeOn,
            blockedByOtherUI: isOtherUIBlocking || ProTransitionManager.shared.hasPendingPrompt, tip: tip)
    }

    private var isOtherUIBlocking: Bool {
        ScreenLockEvents.isScreenLocked || ProTransitionManager.shared.state.onboardingInProgress ||
            ContextMenuEvents.isMenuOpen || ProPromptPopover.isShowing || NSApp.modalWindow != nil
            || NSApp.windows.contains { $0.isVisible && ($0 is ProPromptWindow || $0 is PermissionsWindow || $0 is SettingsWindow ||
                        $0 is FeedbackWindow) }
    }

    private func usableShortcut() -> Shortcut? {
        Self.usableShortcut(for: SwitcherSession.activeShortcutIndex)
    }

    static func usableShortcut(for index: Int) -> Shortcut? {
        guard let shortcut = ControlsTab.shortcuts["searchShortcut"]?.shortcut,
              shortcut.keyCode != .none || !shortcut.modifierFlags.isEmpty else { return nil }
        guard let profile = SwitcherProfile(index) else { return nil }
        let hold = profile.slot.flatMap { ControlsTab.shortcuts[$0.key(.holdShortcut)]?.shortcut.carbonModifierFlags.cleaned() } ?? 0
        let modifiers = shortcut.carbonModifierFlags.cleaned() | hold
        let next = profile.slot?.key(.nextWindowShortcut)
        guard !ControlsTab.shortcuts.contains(where: { key, entry in
            guard key != "searchShortcut", entry.role == .local || key == next else { return false }
            let other = entry.shortcut
            return other.keyCode == shortcut.keyCode && (other.carbonModifierFlags.cleaned() | hold) == modifiers
        }) else { return nil }
        return shortcut
    }

    private struct ExtraShortcutHint {
        let shortcut: Shortcut
        let title: String
        let instruction: String
        let holdLabel: String
        let holdSpoken: String
    }

    private func extraShortcutCandidate() -> ExtraShortcutHint? {
        guard SwitcherSession.activeShortcutIndex == 0, Preferences.appsToShow(0) == .all,
              let pid = Applications.frontmostPid,
              let app = Applications.tracked(pid), let name = app.localizedName,
              let hold = ControlsTab.shortcuts["holdShortcut"]?.shortcut,
              !hold.modifierFlags.isEmpty,
              let holdLabel = SearchDiscoveryShortcut.label(hold) else { return nil }
        let matchingFilters: [ShortcutFilter] = [.spacesToShow, .screensToShow, .showMinimizedWindows, .showHiddenWindows,
                                                 .showFullscreenWindows, .showAppsOrWindows, .showTabsAsWindows]
        let modifiers = hold.carbonModifierFlags.cleaned()
        for slot in ShortcutSlot.allCases.prefix(Preferences.shortcutCount).dropFirst() {
            let index = slot.rawValue
            guard Preferences.appsToShow(index) == .active, Preferences.groupApps(index) == .allWindows,
                  matchingFilters.allSatisfy({
                      UserDefaults.standard.string(forKey: $0.rawValue) == UserDefaults.standard.string(forKey: $0.key(index))
                  }),
                  let targetHold = ControlsTab.shortcuts[slot.key(.holdShortcut)]?.shortcut,
                  targetHold.carbonModifierFlags.cleaned() == modifiers,
                  let next = ControlsTab.shortcuts[slot.key(.nextWindowShortcut)]?.shortcut,
                  next.carbonModifierFlags.cleaned() == modifiers,
                  let key = SearchDiscoveryShortcut.keyToPress(next) else { continue }
            let conflicts = ControlsTab.shortcuts.values.contains { entry in
                if case .hold = entry.role { return false }
                return entry.role != .trigger(slot) && entry.shortcut.keyCode == next.keyCode
                    && (entry.shortcut.carbonModifierFlags.cleaned() | modifiers) == modifiers
            }
            guard !conflicts else { continue }
            let title = LocalizedInstruction(NSLocalizedString("Show only %@ windows (active app)", comment: ""), [name]).message { $0 }
            return ExtraShortcutHint(
                shortcut: key,
                title: title,
                instruction: NSLocalizedString("Keep holding %@ then press %@", comment: ""),
                holdLabel: holdLabel,
                holdSpoken: hold.readableStringRepresentation(isASCII: false)
            )
        }
        return nil
    }
}
