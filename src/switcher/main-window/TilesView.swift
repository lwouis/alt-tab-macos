import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder
import UniformTypeIdentifiers

class TilesView {
    private(set) static var scrollView = ScrollView()
    private static var currentEffectViewKind = requiredEffectViewKind()
    private(set) static var contentView = cachedEffectView(for: currentEffectViewKind)
    private static var cachedEffectViews: [EffectViewKind: EffectView] = [:]
    static var searchField = NSSearchField(frame: NSRect(x: 0, y: 0, width: 320, height: 30))
    static var noWindowLabel = NSTextField(labelWithString: NSLocalizedString("No Window", comment: ""))
    static var searchMode: SearchMode { SwitcherSession.current?.search.mode ?? .off }
    private struct Grid {
        let sessionId: UUID
        let tiles: [TileView]
        let plan: TileGridLayout.Plan
        var rendered = 0..<0
    }

    private static var grid: Grid?
    static var rowCount: Int { grid?.plan.layout.rows.count(where: { !$0.isEmpty }) ?? 0 }
    private(set) static var recycledViews = [TileView]()
    static var thumbnailsWidth = CGFloat(0.0)
    static var thumbnailsHeight = CGFloat(0.0)
    private(set) static var layoutCache = LayoutCache()
    static var thumbnailUnderLayer = TileUnderLayer()
    static var thumbnailOverView = TileOverView()
    private static var initialized = false

    static func initialize() {
        guard !initialized else { return }
        configureSearchField()
        configureNoWindowLabel()
        updateBackgroundView()
        initialized = true
        Self.updateCachedSizes()
        growPoolToCoverWindows()
    }

    static func growPoolToCoverWindows() {
        let count = TilePool.tilesToAdd(poolSize: recycledViews.count, windowCount: Windows.list.count, uiIsBuilt: initialized)
        for _ in 0..<count {
            recycledViews.append(TileView(prewarm: recycledViews.count < TilePool.minimumSize))
        }
    }

    static var isSearchModeOn: Bool { searchMode != .off }
    static var isSearchEditing: Bool { searchMode == .editing }

    static func prepareSearchFieldForPresentation(_ session: SwitcherSession) {
        let query = session.searchQuery.raw
        if searchField.stringValue != query { searchField.stringValue = query }
        updateSearchFieldEditability()
    }

    static func endSearchSession() {
        MainThreadStall.step()
        grid = nil
        Windows.finishSearch()
        TilesPanel.shared.resetFrozenPosition()
        takeTheCaretFromTheField()
    }

    // Changing first responder activates or deactivates the input method synchronously. A 3 s timeout (#5981) can delay reveal or dismissal until the run loop returns.
    private static func takeTheCaretFromTheField(focusingSelectedTile: Bool = false) {
        let owner = SwitcherSession.current
        DispatchQueue.main.async { [weak owner] in
            guard SwitcherSession.current === owner, searchMode == .off else { return }
            if focusingSelectedTile && SwitcherSession.current != nil { focusSelectedTileIfPossible() }
            searchField.stringValue = ""
            updateSearchFieldEditability()
        }
    }

    static func toggleSearchModeFromShortcut() {
        guard let session = SwitcherSession.current else { return }
        switch session.search.toggle {
            case .enterEditing: enableSearchEditing()
            case .disable: disableSearchMode()
        }
    }

    static func disableSearchMode() {
        MainThreadStall.step()
        guard let session = SwitcherSession.current, session.disableSearch() else { return }
        TilesPanel.shared.resetFrozenPosition()
        clearHover()
        Windows.searchChanged()
        App.refreshUiAfterSearchChange()
        takeTheCaretFromTheField(focusingSelectedTile: true)
    }

    static func enableSearchEditing() {
        MainThreadStall.step()
        guard let session = SwitcherSession.current else { return }
        let allowed = ProFeature.searchInSwitcher.attemptUse()
        guard SwitcherSession.current === session else { return }
        switch session.enableSearch(canSearch: allowed) {
            case .placeCaretOnly:
                giveTheFieldTheCaret()
            case .enterEditing:
                SearchDiscoveryHint.shared.cancel()
                updateSearchFieldEditability()
                clearHover()
                stopKeyRepeatTimers()
                App.refreshUiAfterSearchChange()
                giveTheFieldTheCaret()
            case .proGateBlocked:
                return
        }
    }

    private static func giveTheFieldTheCaret() {
        DispatchQueue.main.async { [weak opening = SwitcherSession.current?.opening] in
            guard opening?.isPresented == true, searchMode == .editing else { return }
            giveTheFieldTheCaretNow()
        }
    }

    // A keystroke can beat the deferred handoff by up to 77 ms on a cold launch.
    static func giveTheFieldTheCaretNow() {
        let intent = SearchFieldEditing.caretIntent(mode: searchMode, fieldOwnsCaret: fieldOwnsTheCaret())
        guard intent == .takeCaretAndCollapseToEnd else { return }
        guard TilesPanel.shared.makeFirstResponder(searchField), fieldOwnsTheCaret() else { return }
        placeSearchCaretAtEnd()
    }

    private static func fieldOwnsTheCaret() -> Bool {
        guard let editor = searchField.currentEditor() else { return false }
        return TilesPanel.shared.firstResponder === editor
    }

    static func handleSearchEditingKeyDown(_ event: NSEvent) -> SearchKeyResult {
        let decision = SearchModeResolver.routeKey(
            hasMarkedText: hasMarkedText(),
            isMenuOpen: ContextMenuEvents.isMenuOpen,
            arrow: arrowCycleDirection(event.keyCode),
            isTab: Int(event.keyCode) == kVK_Tab,
            matchesShortcut: matchesAnyWhenActiveShortcut(event, eventProducesText(event)))
        switch decision {
            case .cycleSelection(let direction):
                App.cycleSelection(direction)
                return .handled
            case .handled: return .handled
            case .passToShortcuts: return .passToShortcuts
            case .passToField: return .passToField
        }
    }

    private static func arrowCycleDirection(_ keyCode: UInt16) -> Direction? {
        switch Int(keyCode) {
            case kVK_LeftArrow: return .left
            case kVK_RightArrow: return .right
            case kVK_UpArrow: return .up
            case kVK_DownArrow: return .down
            default: return nil
        }
    }

    private static func configureNoWindowLabel() {
        noWindowLabel.textColor = .secondaryLabelColor
        noWindowLabel.font = .systemFont(ofSize: 13)
        noWindowLabel.alignment = .center
        noWindowLabel.isHidden = true
    }

    private static func configureSearchField() {
        searchField.applySearchStyle()
        searchField.usesSingleLineMode = true
        searchField.target = Self.self
        searchField.action = #selector(Self.searchFieldChanged(_:))
        _ = NotificationCenter.default.observeOnMain(NSControl.textDidChangeNotification, object: searchField) {
            updateSearchQuery(searchField.stringValue)
        }
        updateSearchFieldEditability()
    }

    @objc private static func searchFieldChanged(_ sender: NSSearchField) {
        updateSearchQuery(sender.stringValue)
    }

    private static func updateSearchQuery(_ query: String) {
        guard let session = SwitcherSession.current, session.search.mode == .editing, session.searchQuery.raw != query else { return }
        clearHover()
        guard session.updateSearch(query) else { return }
        if !query.isEmpty { UsageStats.recordSearchIfFirst() }
        Windows.searchChanged()
        stopKeyRepeatTimers()
        App.refreshUiAfterSearchChange()
    }

    private static func clearHover() {
        guard let session = SwitcherSession.current, session.hoveredIndex != nil else { return }
        thumbnailOverView.resetHoveredWindow()
    }

    private static func stopKeyRepeatTimers() {
        if let slot = SwitcherSession.current?.profile.slot {
            KeyRepeatTimer.stopTimerForRepeatingKey(slot.key(.nextWindowShortcut))
        }
        KeyRepeatTimer.stopTimerForRepeatingKey("previousWindowShortcut")
    }

    private static func focusSelectedTileIfPossible() {
        guard let session = SwitcherSession.current, let tile = boundTile(session.selectedTarget, session.selectedIndex),
              tile.window != nil else { return }
        TilesPanel.shared.makeFirstResponder(tile)
    }

    // AppKit selects the entire string on focus. Later selection changes belong to the user (#6019).
    private static func placeSearchCaretAtEnd() {
        guard let editor = searchField.currentEditor() else { return }
        editor.selectedRange = SearchFieldEditing.endOfText(length: searchField.stringValue.utf16.count)
    }

    static func hasMarkedText() -> Bool {
        (searchField.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    private static func matchesAnyWhenActiveShortcut(_ event: NSEvent, _ isPrintable: Bool) -> Bool {
        Preferences.staticShortcutKeys.contains { matchesShortcut(event, $0, isPrintable) }
    }

    private static func matchesShortcut(_ event: NSEvent, _ shortcutId: String, _ isPrintable: Bool) -> Bool {
        guard let shortcut = ControlsTab.shortcuts[shortcutId]?.shortcut else { return false }
        if shortcut.keyCode == .none || shortcut.carbonKeyCode != UInt32(event.keyCode) { return false }
        let holdModifiers = SwitcherSession.current?.profile.slot.flatMap {
            ControlsTab.shortcuts[$0.key(.holdShortcut)]?.shortcut.carbonModifierFlags.cleaned()
        } ?? 0
        let eventModifiers = cocoaToCarbonFlags(event.modifierFlags).cleaned()
        let shortcutModifiers = shortcut.carbonModifierFlags.cleaned()
        let hasCommandModifier = (shortcutModifiers & (UInt32(cmdKey) | UInt32(controlKey))) != 0
        return SearchModeResolver.editingShortcutMatch(
            eventModifiers: eventModifiers,
            shortcutModifiers: shortcutModifiers,
            holdModifiers: holdModifiers,
            isPrintable: isPrintable,
            shortcutHasCommandModifier: hasCommandModifier)
    }

    private static func eventProducesText(_ event: NSEvent) -> Bool {
        guard let scalar = event.charactersIgnoringModifiers?.unicodeScalars.first else { return false }
        let v = scalar.value
        if v < 0x20 || v == 0x7F { return false }      // C0 control characters + delete
        if v >= 0xF700 && v <= 0xF8FF { return false } // arrows / function keys (NSEvent reserved range)
        return true
    }

    private static func updateSearchFieldEditability() {
        let editable = SearchModeResolver.isFieldEditable(searchMode)
        searchField.isEditable = editable
        searchField.isSelectable = editable
        if SwitcherSession.isActive { MainMenu.searchChanged(searchMode) }
    }

    // NSCell grows by a line height at each newline in a window title.
    private static let labelHeightProbe = TileTitleView(font: Appearance.font)

    static func labelLineHeight() -> CGFloat {
        labelHeightProbe.font = Appearance.font
        labelHeightProbe.stringValue = "Ag"
        return labelHeightProbe.cell?.cellSize.height ?? labelHeightProbe.fittingSize.height
    }

    private static var textMetrics = [NSFont: (height: CGFloat, readableWidth: CGFloat?)]()
    private static func updateTextMetrics() {
        let font = Appearance.font
        let metrics = textMetrics[font] ?? (labelLineHeight(), TileView.widthOfComfortableReadability())
        textMetrics[font] = metrics
        layoutCache = LayoutCache(labelHeight: metrics.0, comfortableReadabilityWidth: metrics.1)
    }

    private static func updateCachedSizes() {
        updateTextMetrics()
        StatusIconsView.prepare(size: Appearance.layout.fontHeight, color: Appearance.fontColor)
    }

    static func updateBackgroundView() {
        grid = nil
        let kind = requiredEffectViewKind()
        if initialized {
            contentView = cachedEffectView(for: kind)
            currentEffectViewKind = kind
            scrollView.removeFromSuperview()
            scrollView = ScrollView()
        }
        let host = contentView.hostView
        if searchMode != .off {
            host.addSubview(searchField)
        } else {
            searchField.removeFromSuperview()
        }
        host.addSubview(scrollView)
        host.addSubview(noWindowLabel)
    }

    static func swapBackgroundViewIfNeeded() {
        guard initialized else { return }
        let desired = requiredEffectViewKind()
        guard desired != currentEffectViewKind else { return }
        let newView = cachedEffectView(for: desired)
        currentEffectViewKind = desired
        let host = newView.hostView
        if searchField.superview === contentView.hostView {
            host.addSubview(searchField)
        }
        host.addSubview(scrollView)
        host.addSubview(noWindowLabel)
        contentView = newView
        TilesPanel.shared.contentView = newView
    }

    private static func cachedEffectView(for kind: EffectViewKind) -> EffectView {
        if let cached = cachedEffectViews[kind] {
            cached.updateAppearance()
            return cached
        }
        let view = makeEffectView(for: kind)
        cachedEffectViews[kind] = view
        return view
    }

    static func reset() {
        textMetrics.removeAll(keepingCapacity: true)
        NSScreen.updatePreferred()
        Appearance.update()
        let old = TilesPanel.appIconPixels
        TilesPanel.updateCaptureLimits()
        if old != TilesPanel.appIconPixels {
            Applications.updateAppIcons()
        }
        updateBackgroundView()
        TilesPanel.shared.contentView = contentView
        thumbnailUnderLayer = TileUnderLayer()
        thumbnailOverView = TileOverView()
        thumbnailOverView.scrollView = scrollView
        cachedSearchBarHeight = nil
        Self.updateCachedSizes()
    }

    private static weak var visibleIconLabel: TileView?

    // A pending structural repaint can leave the displayed grid in the previous order.
    private static func boundTile(_ id: String?, _ index: Int?) -> TileView? {
        guard let id else { return nil }
        return TilePool.displayedTile(in: recycledViews, document: scrollView.tiles, at: index) { $0.window_?.id == id }
    }

    static func tileDisplaying(_ window: Window) -> TileView? {
        TilePool.displayedTile(in: recycledViews, document: scrollView.tiles, at: window.tileIndex) { $0.window_ === window }
    }

    static func presentSelection(_ session: SwitcherSession, scrollTo: String?) {
        let focused = boundTile(session.selectedTarget, session.selectedIndex)
        let hovered = boundTile(session.hoveredTarget, session.hoveredIndex)
        focused?.render()
        hovered?.render()
        if Appearance.layout.style == .appIcons {
            let label = hovered ?? focused
            if visibleIconLabel !== label { visibleIconLabel?.label.isHidden = true }
            label?.showAppIconsLabel()
            visibleIconLabel = label
        } else {
            visibleIconLabel = nil
        }
        thumbnailUnderLayer.updateHighlight(focusedView: focused, hoveredView: hovered !== focused ? hovered : nil)
        if thumbnailOverView.previousTarget !== hovered { thumbnailOverView.previousTarget = nil }
        if let hovered {
            if thumbnailOverView.isShowingWindowControls { thumbnailOverView.showWindowControls(for: hovered) }
        } else if thumbnailOverView.isShowingWindowControls {
            thumbnailOverView.hideWindowControls()
        }
        if let id = scrollTo, let focused, focused.window_?.id == id {
            scrollView.contentView.scrollToVisible(focused.frame)
            renderViewport()
        }
    }

    static func requestTileResponder(_ id: String?, _ session: SwitcherSession) {
        guard let id else { return }
        session.responderTarget = id
        guard !session.responderScheduled, TilesPanel.shared.isKeyWindow, !isSearchEditing else { return }
        session.responderScheduled = true
        // AppKit can delay showing the panel if a tile takes first responder before it is on screen.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak opening = session.opening] in
            guard let session = opening?.session else { return }
            session.responderScheduled = false
            guard session.gridIsPresented, !isSearchEditing, TilesPanel.shared.isKeyWindow, let id = session.responderTarget,
                  id == session.selectedTarget || id == session.hoveredTarget,
                  let tile = boundTile(id, id == session.selectedTarget ? session.selectedIndex : session.hoveredIndex),
                  tile.window != nil, TilesPanel.shared.firstResponder !== tile else { return }
            TilesPanel.shared.makeFirstResponder(tile)
        }
    }

    private static var lastPlan: TileGridLayout.Plan?
    private static var preparedPlan: TileGridLayout.Plan?

    // Limit preparation on the input path to 256 windows.
    static func prepareGridDuringDelay(_ session: SwitcherSession) {
        preparedPlan = nil
        guard let lastPlan, Windows.list.count <= 256, session.searchQuery.raw.isEmpty else { return }
        let sources = gridSources()
        guard sources != lastPlan.sources else { return }
        let metrics = lastPlan.metrics
        let opening = session.opening
        DispatchQueue.global(qos: .utility).async {
            let plan = TileGridLayout.Plan(sources, metrics)
            DispatchQueue.main.async {
                guard opening.session != nil, !opening.isPresented else { return }
                preparedPlan = plan
            }
        }
    }

    private static func gridSources() -> [TileGridLayout.Source] {
        Windows.list.prefix(recycledViews.count).compactMap { Windows.shouldDisplay($0) ? TileView.thumbnailSource($0) : nil }
    }

    private static func gridPlan(_ sources: [TileGridLayout.Source], _ widthMax: CGFloat) -> TileGridLayout.Plan {
        let metrics = TileView.gridMetrics(widthMax, TileView.height(layoutCache.labelHeight))
        if let plan = preparedPlan, plan.matches(sources, metrics) { return plan }
        if let plan = lastPlan, plan.matches(sources, metrics) { return plan }
        return TileGridLayout.Plan(sources, metrics)
    }

    static func updateItemsAndLayout(_ preservedScrollOrigin: CGPoint?) {
        guard let session = SwitcherSession.current else { return }
        let opening = session.opening
        let sources = gridSources()
        updateTextMetrics()
        StatusIconsView.prepare(size: Appearance.layout.fontHeight, color: Appearance.fontColor)
        var widthMax = layoutCache.geometry.panelSize.width
        if Preferences.effectiveAppearanceSize(SwitcherSession.activeShortcutIndex) == .auto {
            resolveAutoSize(widthMax, sources)
            Self.updateCachedSizes()
            widthMax = layoutCache.geometry.panelSize.width
        }
        contentView.updateAppearance()
        let plan = gridPlan(sources, widthMax)
        preparedPlan = nil
        grid = nil
        guard let tiles = layoutTileViews(plan, for: opening), opening.session != nil else { return }
        lastPlan = plan
        layoutParentViews(plan, layoutCache.labelHeight)
        if let preservedScrollOrigin { restoreScrollOrigin(preservedScrollOrigin) }
        guard opening.session != nil else { return }
        grid = Grid(sessionId: opening.id, tiles: tiles, plan: plan)
        publishNavigation(plan, tiles, session)
        renderViewport()
    }

    fileprivate static func renderViewport() {
        guard let grid, let session = SwitcherSession.current, grid.sessionId == session.previewCaptureId else { return }
        let range = grid.plan.tiles(around: scrollView.documentVisibleRect)
        guard range != grid.rendered else { return }
        self.grid?.rendered = range
        for index in range where !grid.rendered.contains(index) {
            guard grid.sessionId == SwitcherSession.current?.previewCaptureId else { return }
            grid.tiles[index].render()
        }
        let opening = session.opening
        guard opening.isPresented, !opening.viewportUpdateScheduled else { return }
        opening.viewportUpdateScheduled = true
        DispatchQueue.main.async { [weak opening] in
            guard let opening, opening.isPresented, opening.session != nil else { return }
            opening.viewportUpdateScheduled = false
            WindowThumbnails.refreshViewport()
        }
    }

    static func currentScrollOrigin() -> CGPoint {
        return scrollView.contentView.bounds.origin
    }

    private static func restoreScrollOrigin(_ scrollOrigin: CGPoint) {
        let documentView = scrollView.tiles
        let visibleSize = scrollView.contentView.bounds.size
        let documentSize = documentView.frame.size
        let maxX = max(0, documentSize.width - visibleSize.width)
        let maxY = max(0, documentSize.height - visibleSize.height)
        let clampedOrigin = CGPoint(x: min(max(0, scrollOrigin.x), maxX), y: min(max(0, scrollOrigin.y), maxY))
        scrollView.contentView.scroll(to: clampedOrigin)
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }

    private static func resolveAutoSize(_ widthMax: CGFloat, _ sources: [TileGridLayout.Source]) {
        let searchReservedHeight: CGFloat = searchMode == .off ? 0 : searchBarHeight() + 10
        let heightMax = max(0, layoutCache.geometry.panelSize.height - searchReservedHeight)
        _ = TileGridLayout.firstSizeThatFits(AppearanceLayout.automaticSizes, heightMax: heightMax) { size in
            Appearance.applySize(size)
            updateTextMetrics()
            let plan = gridPlan(sources, widthMax)
            if plan.layout.maxY <= heightMax || size == .small { preparedPlan = plan }
            return plan.layout.maxY
        }
    }

    private static func layoutTileViews(_ plan: TileGridLayout.Plan, for opening: SwitcherSession.Opening) -> [TileView]? {
        var tiles = [TileView]()
        tiles.reserveCapacity(plan.widths.count)
        for (index, view) in recycledViews.enumerated() {
            guard opening.session != nil else { return nil }
            guard Windows.list.indices.contains(index), Windows.shouldDisplay(Windows.list[index]) else {
                view.unbind()
                continue
            }
            let window = Windows.list[index]
            let position = tiles.count
            guard position < plan.widths.count else { return nil }
            window.tileIndex = index
            view.bind(window, at: index, frame: plan.frame(at: position), thumbnailSize: plan.thumbnailSizes[position],
                      iconPlaceholder: plan.sources[position].isIcon)
            tiles.append(view)
        }
        guard tiles.count == plan.widths.count else { return nil }
        let document = scrollView.tiles
        plan.layout.forEachPosition(leftToRight: plan.metrics.isLeftToRight) { position, row, column in
            tiles[position].rowPosition = column
            tiles[position].window_?.rowIndex = row
        }
        let current = document.subviews
        if current.count != tiles.count + 1 || current.last !== thumbnailOverView ||
            !zip(current, tiles).allSatisfy({ $0.0 === $0.1 }) {
            document.subviews = tiles + [thumbnailOverView]
        }
        thumbnailOverView.scrollView = scrollView
        if let layer = document.layer, thumbnailUnderLayer.superlayer !== layer {
            layer.insertSublayer(thumbnailUnderLayer, at: 0)
        }
        return tiles
    }

    private static func layoutParentViews(_ plan: TileGridLayout.Plan, _ labelHeight: CGFloat) {
        let maxX = plan.layout.maxX
        let maxY = plan.layout.maxY
        let widthMax = plan.metrics.widthMax
        let searchBarHeight = searchBarHeight()
        let searchBottomPadding = CGFloat(10)
        let searchReservedHeight = searchMode == .off ? 0 : searchBarHeight + searchBottomPadding
        let heightMax = max(0, layoutCache.geometry.panelSize.height - searchReservedHeight)
        let minSearchWidth = min(widthMax, 320)
        TilesView.thumbnailsWidth = plan.viewportWidth
        TilesView.thumbnailsHeight = min(maxY, heightMax)
        let appIconsBottomViewportPadding = appIconsBottomViewportPadding(maxY, heightMax, labelHeight)
        let frameWidth = TilesView.thumbnailsWidth + Appearance.layout.windowPadding * 2
        var frameHeight = TilesView.thumbnailsHeight + Appearance.layout.windowPadding * 2 + searchReservedHeight
        let originX = Appearance.layout.windowPadding
        var originY = Appearance.layout.windowPadding
        if Appearance.layout.style == .appIcons {
            frameHeight = frameHeight - TileGeometry.intraCellPadding - labelHeight
            originY = originY - TileGeometry.intraCellPadding - labelHeight
        }
        contentView.frame.size = NSSize(width: frameWidth, height: frameHeight)
        let host = contentView.hostView
        if host !== contentView {
            host.frame = CGRect(origin: .zero, size: NSSize(width: frameWidth, height: frameHeight))
        }
        let scrollHeight = max(0, min(maxY, heightMax) - appIconsBottomViewportPadding * 2)
        scrollView.frame.size = NSSize(width: TilesView.thumbnailsWidth, height: scrollHeight)
        scrollView.frame.origin = CGPoint(x: originX, y: originY + appIconsBottomViewportPadding * 2)
        scrollView.contentView.frame.size = scrollView.frame.size
        if searchMode != .off {
            if searchField.superview !== host {
                host.addSubview(searchField)
            }
            let searchWidth = minSearchWidth
            searchField.frame.size = NSSize(width: searchWidth, height: searchBarHeight)
            let searchX = originX + (TilesView.thumbnailsWidth - searchWidth) * 0.5
            searchField.frame.origin = CGPoint(x: searchX, y: frameHeight - Appearance.layout.windowPadding - searchBarHeight)
            searchField.layoutSubtreeIfNeeded()
        } else if searchField.superview != nil {
            searchField.removeFromSuperview()
        }
        let docSize = NSSize(width: max(maxX, TilesView.thumbnailsWidth), height: maxY)
        scrollView.tiles.frame.size = docSize
        thumbnailOverView.frame = CGRect(origin: .zero, size: docSize)
        thumbnailUnderLayer.frame = CGRect(origin: .zero, size: docSize)
        let isEmpty = maxX == 0
        noWindowLabel.isHidden = !isEmpty
        if isEmpty {
            noWindowLabel.sizeToFit()
            let labelX = originX + (TilesView.thumbnailsWidth - noWindowLabel.frame.width) * 0.5
            let labelY = scrollView.frame.origin.y + (scrollView.frame.height - noWindowLabel.frame.height) * 0.5
            noWindowLabel.frame.origin = CGPoint(x: labelX, y: labelY)
        }
    }

    private static var cachedSearchBarHeight: CGFloat?

    private static func searchBarHeight() -> CGFloat {
        if let cached = cachedSearchBarHeight { return cached }
        let fitting = searchField.fittingSize.height
        let height = fitting > 0 ? ceil(fitting) : ceil(searchField.cell?.cellSize.height ?? 30)
        cachedSearchBarHeight = height
        return height
    }

    private static func appIconsBottomViewportPadding(_ maxY: CGFloat, _ heightMax: CGFloat, _ labelHeight: CGFloat) -> CGFloat {
        guard Appearance.layout.style == .appIcons, maxY > heightMax else { return 0 }
        return max(0, Appearance.layout.windowPadding - labelHeight)
    }

    private static func publishNavigation(_ plan: TileGridLayout.Plan, _ tiles: [TileView], _ session: SwitcherSession) {
        let rows = plan.layout.rows.map { row in
            row.compactMap { index -> SwitcherGridNavigation.Cell? in
                guard let id = tiles[index].window_?.id else { return nil }
                let x = plan.layout.origins[index].x
                return SwitcherGridNavigation.Cell(id: id, minX: x, maxX: x + plan.widths[index])
            }
        }
        session.navigation = SwitcherGridNavigation(rows: rows, middleX: scrollView.documentVisibleRect.midX,
                                                   leftToRight: plan.metrics.isLeftToRight)
    }

    static func tile(at point: CGPoint) -> TileView? {
        guard let grid, grid.sessionId == SwitcherSession.activeId,
              let index = grid.plan.tile(at: point) else { return nil }
        return grid.tiles[index]
    }

    static func windowIdsAroundViewport() -> Set<CGWindowID> {
        guard let grid, grid.sessionId == SwitcherSession.current?.previewCaptureId else { return [] }
        return Set(grid.tiles[grid.rendered].compactMap { $0.window_?.cgWindowId })
    }

    static func clearNeedsLayout() {
        let views: [NSView] = [contentView, noWindowLabel, scrollView, scrollView.contentView, scrollView.tiles]
        for view in views {
            view.needsLayout = false
            view.needsDisplay = false
            view.needsUpdateConstraints = false
        }
    }

    struct LayoutCache {
        let labelHeight: CGFloat
        let comfortableReadabilityWidth: CGFloat?
        let geometry: TileGeometry

        init(labelHeight: CGFloat = 0, comfortableReadabilityWidth: CGFloat? = nil) {
            self.labelHeight = labelHeight
            self.comfortableReadabilityWidth = comfortableReadabilityWidth
            geometry = TileGeometry(Appearance.layout, screen: Appearance.display?.size ?? .zero, readableWidth: comfortableReadabilityWidth)
        }
    }

}

class ScrollView: NSScrollView {
    // overriding scrollWheel() turns this false; we force it to be true to enable responsive scrolling
    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    let tiles = TilesDocumentView(frame: .zero)
    var isCurrentlyScrolling = false

    convenience init() {
        self.init(frame: .zero)
        tiles.wantsLayer = true
        documentView = tiles
        drawsBackground = false
        hasVerticalScroller = true
        verticalScrollElasticity = .none
        scrollerStyle = .overlay
        scrollerKnobStyle = .light
        horizontalScrollElasticity = .none
        usesPredominantAxisScrolling = true
        observeScrollingEvents()
    }

    private func observeScrollingEvents() {
        contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(self, selector: #selector(viewportChanged), name: NSView.boundsDidChangeNotification, object: contentView)
        NotificationCenter.default.addObserver(self, selector: #selector(scrollingStarted), name: NSScrollView.willStartLiveScrollNotification, object: self)
        NotificationCenter.default.addObserver(self, selector: #selector(scrollingEnded), name: NSScrollView.didEndLiveScrollNotification, object: self)
    }

    @objc private func viewportChanged() {
        if self === TilesView.scrollView { TilesView.renderViewport() }
    }

    @objc private func scrollingStarted() { isCurrentlyScrolling = true }
    @objc private func scrollingEnded() { isCurrentlyScrolling = false }

    // AppKit turns Shift-wheel into horizontal scrolling. Shift may already be held for the shortcut.
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.shift), event.scrollingDeltaY == 0, let cgEvent = event.cgEvent {
            cgEvent.setDoubleValueField(.scrollWheelEventDeltaAxis1, value: cgEvent.getDoubleValueField(.scrollWheelEventDeltaAxis2))
            cgEvent.setDoubleValueField(.scrollWheelEventDeltaAxis2, value: 0)
            super.scrollWheel(with: NSEvent(cgEvent: cgEvent) ?? event)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

class TilesDocumentView: FlippedView {
    private static let dragAndDropTimerDelay = TimeInterval(2)
    private static let dragAndDropTimerResetDistance = CGFloat(5)

    private var dragTarget: PressTarget?
    private var timerResetLocation: NSPoint?
    private var dragAndDropTimer: Timer?

    // periphery:ignore - AppKit private overrides, found by the ObjC runtime rather than called
    @objc func _windowChangedKeyState() {}
    // periphery:ignore - AppKit private overrides, found by the ObjC runtime rather than called
    @objc func _layoutSubtreeWithOldSize(_ oldSize: NSSize) {}

    override func wantsPeriodicDraggingUpdates() -> Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.url.identifier)])
    }

    required init?(coder: NSCoder) { nil }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragOperation(sender.draggingLocation)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        dragOperation(sender.draggingLocation)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        resetDraggingState(true)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { resetDraggingState(false) }
        let destination = targetView(sender.draggingLocation)?.window_?.application.bundleURL
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
        guard let drop = DragAndDropResolver.Drop(application: destination, urls: urls) else { return false }
        NSWorkspace.shared.open(drop.urls, withApplicationAt: drop.application, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { Logger.error { "drag-and-drop failed to open urls: \(error)" } }
        }
        App.hideUi()
        return true
    }

    override func concludeDragOperation(_ sender: NSDraggingInfo?) {
        resetDraggingState(false)
    }

    private func dragOperation(_ location: NSPoint) -> NSDragOperation {
        let target = targetView(location)
        let pastDeadzone = target != nil && (window.map { CursorEvents.movement.allowsDrag(at: $0.convertPoint(toScreen: location)) } ?? false)
        let sameTarget = target.flatMap { view in view.window_.map { dragTarget?.matches(view, $0) == true } } ?? false
        let decision = DragAndDropResolver.dragOver(
            hasTarget: target != nil,
            pastDeadzone: pastDeadzone,
            targetChanged: !sameTarget,
            movedBeyondResetRadius: DragAndDropResolver.movedBeyondResetRadius(from: timerResetLocation, to: location, resetRadius: Self.dragAndDropTimerResetDistance))
        switch decision {
        case .noTarget:
            resetDraggingState(true)
            return []
        case .inDeadzone:
            return .link
        case .track(let restartTimer):
            guard let target, let window = target.window_ else { return [] }
            if restartTimer {
                dragTarget = PressTarget(target, window)
                restartDraggingTimer(location, target, window)
            }
            target.hoverBoundWindow()
            return .link
        }
    }

    private func restartDraggingTimer(_ location: NSPoint, _ target: TileView, _ owner: Window) {
        timerResetLocation = location
        dragAndDropTimer?.invalidate()
        let id = SwitcherSession.activeId
        dragAndDropTimer = Timer.onMain(after: Self.dragAndDropTimerDelay, tolerance: 0.2) { [weak self, weak target, weak owner] in
            guard let id, SwitcherSession.activeId == id, let target, let owner,
                  target.window_ === owner, self?.dragTarget?.matches(target, owner) == true else { return }
            target.focusBoundWindow()
        }
    }

    func cancelDraggingTimer() {
        dragTarget = nil
        timerResetLocation = nil
        dragAndDropTimer?.invalidate()
        dragAndDropTimer = nil
    }

    private func resetDraggingState(_ resetHoveredWindow: Bool) {
        cancelDraggingTimer()
        if resetHoveredWindow { TilesView.thumbnailOverView.resetHoveredWindow() }
    }

    private func targetView(_ location: NSPoint) -> TileView? {
        let overlay = TilesView.thumbnailOverView
        return overlay.findTarget(overlay.convert(location, from: nil))
    }
}

class FlippedView: NSView {
    override var isFlipped: Bool { true }
}

extension Direction {
    func step() -> Int {
        if self == .left {
            return App.shared.userInterfaceLayoutDirection == .leftToRight ? -1 : 1
        } else if self == .right {
            return App.shared.userInterfaceLayoutDirection == .leftToRight ? 1 : -1
        }
        return self == .leading ? 1 : -1
    }
}
