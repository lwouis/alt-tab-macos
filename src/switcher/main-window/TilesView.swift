import Cocoa
import Carbon.HIToolbox.Events
import ShortcutRecorder
import UniformTypeIdentifiers

enum SearchKeyResult {
    case handled
    case passToField
    case passToShortcuts
}

class TilesView {
    static var scrollView: ScrollView!
    static var contentView: EffectView!
    static var currentEffectViewKind: EffectViewKind?
    private static var cachedEffectViews: [EffectViewKind: EffectView] = [:]
    static var searchField = NSSearchField(frame: NSRect(x: 0, y: 0, width: 320, height: 30))
    static var noWindowLabel = NSTextField(labelWithString: NSLocalizedString("No Window", comment: ""))
    private(set) static var searchMode: SearchMode = .off
    static var rows = [[TileView]]()
    static var recycledViews = [TileView]()
    static var thumbnailsWidth = CGFloat(0.0)
    static var thumbnailsHeight = CGFloat(0.0)
    static var layoutCache = LayoutCache()
    static var thumbnailUnderLayer = TileUnderLayer()
    static var thumbnailOverView = TileOverView()
    private static var initialized = false

    static func initialize() {
        guard !initialized else { return }
        configureSearchField()
        configureNoWindowLabel()
        updateBackgroundView()
        initialized = true
        growPoolToCoverWindows()
        Self.updateCachedSizes()
    }

    static func growPoolToCoverWindows() {
        let count = TilePool.tilesToAdd(poolSize: recycledViews.count, windowCount: Windows.list.count, uiIsBuilt: initialized)
        (0..<count).forEach { _ in recycledViews.append(TileView()) }
    }

    static var isSearchModeOn: Bool { searchMode != .off }
    static var isSearchEditing: Bool { searchMode == .editing }

    static func startSearchSession(_ startInSearchMode: Bool) {
        Windows.updateSearchQuery("")
        searchMode = SearchModeResolver.startMode(startInSearch: startInSearchMode)
    }

    static func prepareSearchFieldForPresentation(_ session: SwitcherSession) {
        let query = session.searchQuery.raw
        if searchField.stringValue != query { searchField.stringValue = query }
        updateSearchFieldEditability()
    }

    static func endSearchSession() {
        MainThreadStall.step()
        Windows.updateSearchQuery("")
        TilesPanel.shared.resetFrozenPosition()
        searchMode = .off
        takeTheCaretFromTheField()
    }

    /// The counterpart to `giveTheFieldTheCaret`, and a turn late for the mirror reason: clearing the field
    /// and dropping its editability resigns it as first responder, and AppKit answers that by DEACTIVATING
    /// the system text-input context, a synchronous XPC to the input-method services (`CursorUIViewService`,
    /// `CharacterPalette`). Measured 4-7ms on macOS 26.6.2, but it is unbounded: on one user's machine it
    /// returned only by timing out after 3.0s, and the whole dismissal sat behind it (#5981). Callers run it
    /// last, behind whatever the user is actually waiting for: the panel hiding, or the re-layout that puts
    /// the unfiltered list back.
    /// `focusingSelectedTile` moves the tile focus into the same deferred turn: handing first responder to the
    /// tile resigns the field just the same.
    private static func takeTheCaretFromTheField(focusingSelectedTile: Bool = false) {
        let owner = SwitcherSession.current
        DispatchQueue.main.async { [weak owner] in
            guard SwitcherSession.current === owner, searchMode == .off else { return } // search restarted meanwhile and owns the field now
            if focusingSelectedTile && SwitcherSession.current != nil { focusSelectedTileIfPossible() }
            searchField.stringValue = ""
            updateSearchFieldEditability()
        }
    }

    static func toggleSearchModeFromShortcut() {
        switch SearchModeResolver.toggle(mode: searchMode) {
            case .enterEditing: enableSearchEditing()
            case .disable: disableSearchMode()
        }
    }

    static func disableSearchMode() {
        MainThreadStall.step()
        guard SearchModeResolver.disable(mode: searchMode) == .exitToOff else { return }
        TilesPanel.shared.resetFrozenPosition()
        searchMode = .off
        clearHover()
        Windows.updateSearchQuery("")
        App.refreshUiAfterSearchChange()
        takeTheCaretFromTheField(focusingSelectedTile: true)
    }

    static func enableSearchEditing() {
        MainThreadStall.step()
        switch SearchModeResolver.enableEditing(mode: searchMode, canSearch: ProFeature.searchInSwitcher.attemptUse()) {
            case .placeCaretOnly:
                giveTheFieldTheCaret()
            case .enterEditing:
                SearchDiscoveryHint.shared.cancel()
                searchMode = .editing
                updateSearchFieldEditability()
                SwitcherSession.current?.forceDoNothingOnRelease = true
                clearHover()
                stopKeyRepeatTimers()
                App.refreshUiAfterSearchChange()
                giveTheFieldTheCaret()
            default:
                return
        }
    }

    /// The show-path twin of `endSearchSession`: making the field first responder ACTIVATES the system
    /// text-input context, the same synchronous XPC whose deactivation timed out for 3.0s in #5981. It runs
    /// a runloop turn late so the CoreAnimation transaction that reveals the panel commits first —
    /// `TilesPanel.show()` has only SET alpha at this point, so a stall here would keep the old frame on
    /// screen. Measured under 1ms on macOS 26.6.2; the deferral is for the tail, not the median.
    private static func giveTheFieldTheCaret() {
        DispatchQueue.main.async { [weak session = SwitcherSession.current] in
            guard let session, SwitcherSession.current === session, session.gridIsPresented, searchMode == .editing else { return }
            giveTheFieldTheCaretNow()
        }
    }

    /// Until the deferred pass above runs, the field is not first responder and a typed key would go to the
    /// panel instead. It normally wins that race by a wide margin (measured 5-9ms, and 77ms on the first
    /// summon of a launch where the main thread is still busy discovering windows), but the user is waiting
    /// for this keystroke, so close the window rather than bet on it. A no-op once the field already has it:
    /// past that point the selection belongs to the user, and moving it is what broke ⌘A (#6019). See
    /// `SearchFieldEditing`.
    static func giveTheFieldTheCaretNow() {
        let intent = SearchFieldEditing.caretIntent(mode: searchMode, fieldOwnsCaret: fieldOwnsTheCaret())
        guard intent == .takeCaretAndCollapseToEnd else { return }
        TilesPanel.shared.makeFirstResponder(searchField)
        placeSearchCaretAtEnd()
    }

    private static func fieldOwnsTheCaret() -> Bool {
        guard let editor = searchField.currentEditor() else { return false }
        return TilesPanel.shared.firstResponder === editor
    }

    static func handleSearchEditingKeyDown(_ event: NSEvent) -> SearchKeyResult {
        let isPrintable = eventProducesText(event)
        let decision = SearchModeResolver.routeKey(
            hasMarkedText: hasMarkedText(),
            isMenuOpen: ContextMenuEvents.isMenuOpen,
            arrow: arrowCycleDirection(event.keyCode),
            isTab: Int(event.keyCode) == kVK_Tab,
            matchesShortcut: matchesAnyWhenActiveShortcut(event, isPrintable))
        switch decision {
            case .cycleSelection(let direction):
                App.cycleSelection(cycleToDirection(direction))
                return .handled
            case .handled: return .handled
            case .passToShortcuts: return .passToShortcuts
            case .passToField: return .passToField
        }
    }

    private static func arrowCycleDirection(_ keyCode: UInt16) -> CycleDirection? {
        switch Int(keyCode) {
            case kVK_LeftArrow: return .left
            case kVK_RightArrow: return .right
            case kVK_UpArrow: return .up
            case kVK_DownArrow: return .down
            default: return nil
        }
    }

    private static func cycleToDirection(_ direction: CycleDirection) -> Direction {
        switch direction {
            case .left: return .left
            case .right: return .right
            case .up: return .up
            case .down: return .down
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
        NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: searchField, queue: .main) { _ in
            updateSearchQuery(searchField.stringValue)
        }
        updateSearchFieldEditability()
    }

    @objc private static func searchFieldChanged(_ sender: NSSearchField) {
        updateSearchQuery(sender.stringValue)
    }

    private static func updateSearchQuery(_ query: String) {
        if (SwitcherSession.current?.searchQuery.raw ?? "") == query { return }
        if !query.isEmpty { UsageStats.recordSearchIfFirst() }
        clearHover()
        Windows.updateSearchQuery(query)
        stopKeyRepeatTimers()
        App.refreshUiAfterSearchChange()
    }

    private static func clearHover() {
        guard let session = SwitcherSession.current, session.hoveredIndex != nil else { return }
        thumbnailOverView.resetHoveredWindow()
    }

    private static func stopKeyRepeatTimers() {
        let shortcutIndex = SwitcherSession.current?.shortcutIndex ?? 0
        KeyRepeatTimer.stopTimerForRepeatingKey(Preferences.indexToName("nextWindowShortcut", shortcutIndex))
        KeyRepeatTimer.stopTimerForRepeatingKey("previousWindowShortcut")
    }

    private static func focusSelectedTileIfPossible() {
        guard let session = SwitcherSession.current, let tile = boundTile(session.selectedTarget, session.selectedIndex),
              tile.window != nil else { return }
        TilesPanel.shared.makeFirstResponder(tile)
    }

    /// AppKit selects the whole content when a text field becomes first responder, so the keystroke that
    /// made us take the caret would REPLACE what is already in the field. Collapse to the end instead.
    /// Only ever runs on the turn we take the caret; see `giveTheFieldTheCaretNow`.
    private static func placeSearchCaretAtEnd() {
        guard let editor = searchField.currentEditor() else { return }
        editor.selectedRange = SearchFieldEditing.endOfText(length: searchField.stringValue.utf16.count)
    }

    static func hasMarkedText() -> Bool {
        (searchField.currentEditor() as? NSTextView)?.hasMarkedText() == true
    }

    /// While editing the search field, any when-active shortcut (close / minimize / quit / fullscreen /
    /// hide / focus / cancel / search) can be triggered by re-pressing the hold modifiers (e.g.
    /// Cmd+Option+W); a bare printable key still types into the field. `Preferences.staticShortcutKeys`
    /// is the single source of truth for the set. See `SearchModeResolver.editingShortcutMatch`.
    private static func matchesAnyWhenActiveShortcut(_ event: NSEvent, _ isPrintable: Bool) -> Bool {
        Preferences.staticShortcutKeys.contains { matchesShortcut(event, $0, isPrintable) }
    }

    private static func matchesShortcut(_ event: NSEvent, _ shortcutId: String, _ isPrintable: Bool) -> Bool {
        guard let shortcut = ControlsTab.shortcuts[shortcutId]?.shortcut else { return false }
        if shortcut.keyCode == .none || shortcut.carbonKeyCode != UInt32(event.keyCode) { return false }
        let shortcutIndex = SwitcherSession.current?.shortcutIndex ?? 0
        let holdModifiers = ControlsTab.shortcuts[Preferences.indexToName("holdShortcut", shortcutIndex)]?.shortcut.carbonModifierFlags.cleaned() ?? 0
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

    /// Whether this key-down inserts text into the field (a letter / digit / punctuation / space) as
    /// opposed to a control key (Escape / Return / Tab / arrows / function keys). Lets a plain typed
    /// key beat a when-active shortcut bound to it. See `SearchModeResolver.editingShortcutMatch`.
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
        if SwitcherSession.isActive {
            MainMenu.toggleEditMenu(editable)
        }
    }

    /// A title label is always drawn on one line, so its height is a property of the FONT and of nothing
    /// else. Measuring it off a tile's own label made it a property of that window's title instead:
    /// `NSCell.cellSize.height` grows by one line height per line break in the string, so a single window
    /// titled with a multi-line string made every tile in the grid that much taller and pushed the
    /// thumbnails down inside them (#6010). `WindowTitle` keeps such a string out of the model; this keeps
    /// the metric out of reach of whatever does get in.
    private static let labelHeightProbe = TileTitleView(font: Appearance.font)

    static func labelLineHeight() -> CGFloat {
        labelHeightProbe.font = Appearance.font
        labelHeightProbe.stringValue = "Ag"
        return labelHeightProbe.cell!.cellSize.height
    }

    private static var textMetrics = [NSFont: (height: CGFloat, readableWidth: CGFloat?)]()
    private static var symbolAppearance: (size: CGFloat, color: NSColor)?

    private static func updateTextMetrics() {
        let font = Appearance.font
        let metrics = textMetrics[font] ?? (labelLineHeight(), TileView.widthOfComfortableReadability())
        textMetrics[font] = metrics
        layoutCache.labelHeight = metrics.0
        layoutCache.comfortableReadabilityWidth = metrics.1
    }

    static func updateCachedSizes() {
        guard let firstView = TilesView.recycledViews.first else { return }
        updateTextMetrics()
        let iconCellSize = firstView.statusIcons.iconCellSize
        layoutCache.iconWidth = iconCellSize.width
        layoutCache.iconHeight = iconCellSize.height
        if let previous = symbolAppearance, previous.size == Appearance.fontHeight, previous.color == Appearance.fontColor { return }
        symbolAppearance = (Appearance.fontHeight, Appearance.fontColor)
        TileFontIconView.symbolCache.removeAll(keepingCapacity: true)
        let spaceNumberStrings = (0...19).map { StatusIconsView.symbolForSpace($0) }
        TileFontIconView.warmCaches(symbols: [.circledPlusSign, .circledMinusSign, .circledSlashSign, .circledStar], extraStrings: spaceNumberStrings, size: Appearance.fontHeight, color: Appearance.fontColor)
    }

    static func updateBackgroundView() {
        let kind = requiredEffectViewKind()
        contentView = cachedEffectView(for: kind)
        currentEffectViewKind = kind
        let host = contentView.hostView
        scrollView?.removeFromSuperview()
        scrollView = ScrollView()
        if searchMode != .off {
            host.addSubview(searchField)
        } else {
            searchField.removeFromSuperview()
        }
        host.addSubview(scrollView)
        host.addSubview(noWindowLabel)
    }

    static func swapBackgroundViewIfNeeded() {
        guard contentView != nil else { return }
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
        // it would be nicer to remove this whole "reset" logic, and instead update each component to check Appearance properties before showing
        // Maybe in some Appkit willDraw() function that triggers before drawing it
        textMetrics.removeAll(keepingCapacity: true)
        NSScreen.updatePreferred()
        Appearance.update()
        // thumbnails are captured continuously. They will pick up the new size on the next cycle
        TilesPanel.updateMaxPossibleThumbnailSize()
        // app icons are captured once at launch; we need to manually update them if needed
        let old = TilesPanel.maxPossibleAppIconSize.width
        TilesPanel.updateMaxPossibleAppIconSize()
        if old != TilesPanel.maxPossibleAppIconSize.width {
            Applications.updateAppIcons()
        }
        updateBackgroundView()
        TilesPanel.shared.contentView = contentView
        // Reuse the pooled tiles instead of reallocating them: recreating freed the tooltip-owning
        // subviews while NSToolTipManager still referenced them, crashing when an in-flight tooltip
        // timer fired. reapplyAppearance() refreshes the construction-time appearance state in place.
        for view in TilesView.recycledViews {
            view.reapplyAppearance()
        }
        thumbnailUnderLayer = TileUnderLayer()
        thumbnailOverView = TileOverView()
        thumbnailOverView.scrollView = scrollView
        cachedSearchBarHeight = nil
        Self.updateCachedSizes()
    }

    private static weak var visibleIconLabel: TileView?

    /// The displayed grid can still have the previous order while a structural repaint is pending.
    /// A recycled tile can only receive the scroll, label or first responder for its bound destination.
    private static func boundTile(_ id: String?, _ index: Int?) -> TileView? {
        guard let id else { return nil }
        return TilePool.displayedTile(in: recycledViews, document: scrollView?.documentView, at: index) { $0.window_?.id == id }
    }

    static func tileDisplaying(_ window: Window) -> TileView? {
        TilePool.displayedTile(in: recycledViews, document: scrollView?.documentView) { $0.window_ === window }
    }

    static func presentSelection(_ session: SwitcherSession, scrollTo: String?) {
        let focused = boundTile(session.selectedTarget, session.selectedIndex)
        let hovered = boundTile(session.hoveredTarget, session.hoveredIndex)
        if Preferences.effectiveAppearanceStyle(session.shortcutIndex) == .appIcons {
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
        }
    }

    static func requestTileResponder(_ id: String?, _ session: SwitcherSession) {
        guard let id else { return }
        session.responderTarget = id
        guard !session.responderScheduled, TilesPanel.shared.isKeyWindow, !isSearchEditing else { return }
        session.responderScheduled = true
        // AppKit can delay showing the panel if a tile takes first responder before it is on screen.
        DispatchQueue.main.asyncAfter(deadline: .now() + .milliseconds(10)) { [weak session] in
            guard let session, SwitcherSession.current === session else { return }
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

    /// Only dimensions leave main. Cap the snapshot on the input path; larger lists are planned at reveal.
    /// A late result cannot order a panel, and its dimensions are checked again against the live model.
    static func prepareGridDuringDelay(_ session: SwitcherSession) {
        preparedPlan = nil
        guard let lastPlan, Windows.list.count <= 256, session.searchQuery.raw.isEmpty else { return }
        let sources = gridSources()
        guard sources != lastPlan.sources else { return }
        let metrics = lastPlan.metrics
        let shortcut = session.shortcutIndex
        DispatchQueue.global(qos: .utility).async { [weak session] in
            let plan = TileGridLayout.Plan(sources, metrics)
            DispatchQueue.main.async {
                guard let session, SwitcherSession.current === session, session.shortcutIndex == shortcut, !session.gridIsPresented else { return }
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
        let sources = gridSources()
        var widthMax = TilesPanel.maxThumbnailsWidth().rounded()
        if Preferences.effectiveAppearanceSize(SwitcherSession.activeShortcutIndex) == .auto {
            resolveAutoSize(widthMax, sources)
            Self.updateCachedSizes()
            widthMax = TilesPanel.maxThumbnailsWidth().rounded()
        }
        let plan = gridPlan(sources, widthMax)
        preparedPlan = nil
        if layoutTileViews(plan) {
            lastPlan = plan
            layoutParentViews(plan, layoutCache.labelHeight)
            publishNavigation(plan)
            if let preservedScrollOrigin {
                restoreScrollOrigin(preservedScrollOrigin)
            }
        }
    }

    static func currentScrollOrigin() -> CGPoint {
        return scrollView.contentView.bounds.origin
    }

    private static func restoreScrollOrigin(_ scrollOrigin: CGPoint) {
        guard let documentView = scrollView.documentView else { return }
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
        let heightMax = max(0, TilesPanel.maxThumbnailsHeight() - searchReservedHeight)
        _ = TileGridLayout.firstSizeThatFits([AppearanceSizePreference.large, .medium, .small], heightMax: heightMax) { size in
            Appearance.applySize(size)
            updateTextMetrics()
            let plan = gridPlan(sources, widthMax)
            if plan.layout.maxY <= heightMax || size == .small { preparedPlan = plan }
            return plan.layout.maxY
        }
    }

    /// Puts this render's window on every recycled tile that has one, and releases the images the rest are
    /// still holding. Returns the tiles that will be placed, in model order, and whether the session ended
    /// half way — a caller that is about to commit a layout has nothing to commit in that case.
    private static func fillTiles(_ plan: TileGridLayout.Plan) -> (tiles: [(index: Int, view: TileView)], aborted: Bool) {
        var tiles = [(index: Int, view: TileView)]()
        for index in 0..<TilesView.recycledViews.count {
            guard SwitcherSession.isActive else { return (tiles, true) }
            let view = TilesView.recycledViews[index]
            guard index < Windows.list.count else {
                // release images and stale window references from unused recycledViews; they take lots of RAM
                view.thumbnail.releaseImage()
                view.appIcon.releaseImage()
                view.window_ = nil
                continue
            }
            let window = Windows.list[index]
            guard Windows.shouldDisplay(window) else {
                view.frame = .zero
                continue
            }
            let position = tiles.count
            guard position < plan.widths.count else { return (tiles, true) }
            let frame = CGRect(origin: plan.layout.origins[position], size: CGSize(width: plan.widths[position], height: plan.metrics.tileHeight))
            view.updateRecycledCellWithNewContent(window, index, frame, plan.thumbnailSizes[position], iconPlaceholder: plan.sources[position].isIcon)
            tiles.append((index, view))
        }
        return (tiles, false)
    }

    private static func layoutTileViews(_ plan: TileGridLayout.Plan) -> Bool {
        let filled = fillTiles(plan)
        guard !filled.aborted, filled.tiles.count == plan.widths.count else { return false }
        let tiles = filled.tiles
        let layout = plan.layout
        rows = layout.rows.map { $0.map { tiles[$0].view } }
        layout.forEachPosition(leftToRight: plan.metrics.isLeftToRight) { position, rowIndex, rowPosition in
            let tile = tiles[position]
            tile.view.rowPosition = rowPosition
            Windows.list[tile.index].rowIndex = rowIndex
        }
        let document = scrollView.documentView!
        let current = document.subviews
        if current.count != tiles.count + 1 || current.last !== thumbnailOverView ||
            !zip(current, tiles).allSatisfy({ $0.0 === $0.1.view }) {
            document.subviews = tiles.map { $0.view } + [thumbnailOverView]
        }
        thumbnailOverView.scrollView = scrollView
        let docLayer = scrollView.documentView!.layer!
        if thumbnailUnderLayer.superlayer !== docLayer {
            docLayer.insertSublayer(thumbnailUnderLayer, at: 0)
        }
        return true
    }

    private static func layoutParentViews(_ plan: TileGridLayout.Plan, _ labelHeight: CGFloat) {
        let maxX = plan.layout.maxX
        let maxY = plan.layout.maxY
        let widthMax = plan.metrics.widthMax
        let searchBarHeight = searchBarHeight()
        let searchBottomPadding = CGFloat(10)
        let searchReservedHeight = searchMode == .off ? 0 : searchBarHeight + searchBottomPadding
        let heightMax = max(0, TilesPanel.maxThumbnailsHeight() - searchReservedHeight)
        let minSearchWidth = min(widthMax, 320)
        TilesView.thumbnailsWidth = plan.viewportWidth
        TilesView.thumbnailsHeight = min(maxY, heightMax)
        let appIconsBottomViewportPadding = appIconsBottomViewportPadding(maxY, heightMax, labelHeight)
        let frameWidth = TilesView.thumbnailsWidth + Appearance.windowPadding * 2
        var frameHeight = TilesView.thumbnailsHeight + Appearance.windowPadding * 2 + searchReservedHeight
        let originX = Appearance.windowPadding
        var originY = Appearance.windowPadding
        if Preferences.effectiveAppearanceStyle(SwitcherSession.activeShortcutIndex) == .appIcons {
            // If there is title under the icon on the last line, the height of the title needs to be subtracted.
            frameHeight = frameHeight - Appearance.intraCellPadding - labelHeight
            originY = originY - Appearance.intraCellPadding - labelHeight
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
            searchField.frame.origin = CGPoint(x: searchX, y: frameHeight - Appearance.windowPadding - searchBarHeight)
            searchField.layoutSubtreeIfNeeded()
        } else if searchField.superview != nil {
            searchField.removeFromSuperview()
        }
        scrollView.documentView!.frame.size = NSSize(width: max(maxX, TilesView.thumbnailsWidth), height: maxY)
        let docSize = scrollView.documentView!.frame.size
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
        guard Preferences.effectiveAppearanceStyle(SwitcherSession.activeShortcutIndex) == .appIcons, maxY > heightMax else { return 0 }
        return max(0, Appearance.windowPadding - labelHeight)
    }

    private static func publishNavigation(_ plan: TileGridLayout.Plan) {
        guard let session = SwitcherSession.current else { return }
        let navigationRows = rows.enumerated().map { rowIndex, row in
            row.enumerated().compactMap { column, view -> SwitcherGridNavigation.Cell? in
                guard let id = view.window_?.id else { return nil }
                let index = plan.layout.rows[rowIndex][column]
                let x = plan.layout.origins[index].x
                return SwitcherGridNavigation.Cell(id: id, minX: x, maxX: x + plan.widths[index])
            }
        }
        session.navigation = SwitcherGridNavigation(rows: navigationRows, middleX: scrollView.documentVisibleRect.midX, leftToRight: plan.metrics.isLeftToRight)
    }

    static func windowIdsInViewport() -> Set<CGWindowID> {
        guard let scrollView else { return [] }
        let visibleBounds = scrollView.documentVisibleRect
        var ids = Set<CGWindowID>()
        let count = min(recycledViews.count, Windows.list.count)
        for index in 0..<count {
            let frame = recycledViews[index].frame
            if frame == .zero { continue } // filtered-out window, not "off-screen"
            if visibleBounds.intersects(frame), let wid = Windows.list[index].cgWindowId {
                ids.insert(wid)
            }
        }
        return ids
    }

    static func clearNeedsLayout() {
        var views = [NSView]()
        if let contentView { views.append(contentView as NSView) }
        views.append(noWindowLabel)
        if let scrollView {
            views.append(scrollView)
            views.append(scrollView.contentView)
            if let documentView = scrollView.documentView { views.append(documentView) }
        }
        for view in views {
            view.needsLayout = false
            view.needsDisplay = false
            view.needsUpdateConstraints = false
        }
    }

    struct LayoutCache {
        var labelHeight = CGFloat(0)
        var iconWidth = CGFloat(0)
        var iconHeight = CGFloat(0)
        var comfortableReadabilityWidth: CGFloat?
    }

    
}

class ScrollView: NSScrollView {
    // overriding scrollWheel() turns this false; we force it to be true to enable responsive scrolling
    override class var isCompatibleWithResponsiveScrolling: Bool { true }

    var isCurrentlyScrolling = false

    convenience init() {
        self.init(frame: .zero)
        documentView = TilesDocumentView(frame: .zero)
        documentView!.wantsLayer = true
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
        NotificationCenter.default.addObserver(self, selector: #selector(scrollingStarted), name: NSScrollView.willStartLiveScrollNotification, object: nil)
        NotificationCenter.default.addObserver(self, selector: #selector(scrollingEnded), name: NSScrollView.didEndLiveScrollNotification, object: nil)
    }

    @objc private func scrollingStarted() { isCurrentlyScrolling = true }
    @objc private func scrollingEnded() { isCurrentlyScrolling = false }

    /// holding shift and using the scrolling wheel will generate a horizontal movement
    /// shift can be part of shortcuts so we force shift scrolls to be vertical
    override func scrollWheel(with event: NSEvent) {
        if event.modifierFlags.contains(.shift) && event.scrollingDeltaY == 0 {
            let cgEvent = event.cgEvent!
            cgEvent.setDoubleValueField(.scrollWheelEventDeltaAxis1, value: cgEvent.getDoubleValueField(.scrollWheelEventDeltaAxis2))
            cgEvent.setDoubleValueField(.scrollWheelEventDeltaAxis2, value: 0)
            super.scrollWheel(with: NSEvent(cgEvent: cgEvent)!)
        } else {
            super.scrollWheel(with: event)
        }
    }
}

class TilesDocumentView: FlippedView {
    private static let dragAndDropTimerDelay = TimeInterval(2)
    private static let dragAndDropTimerResetDistance = CGFloat(5)

    private weak var dragTarget: TileView?
    private var lastDragLocation: NSPoint?
    private var timerResetLocation: NSPoint?
    private var dragAndDropTimer: Timer?

    // periphery:ignore - AppKit private overrides, found by the ObjC runtime rather than called
    @objc func _windowChangedKeyState() {}
    // periphery:ignore - AppKit private overrides, found by the ObjC runtime rather than called
    @objc func _layoutSubtreeWithOldSize(_ oldSize: NSSize) {}

    override func wantsPeriodicDraggingUpdates() -> Bool { false }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        // we only handle URLs (i.e. not text, image, or other draggable things)
        registerForDraggedTypes([NSPasteboard.PasteboardType(UTType.url.identifier)])
    }

    required init?(coder: NSCoder) {
        fatalError("Class only supports programmatic initialization")
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        let location = sender.draggingLocation
        lastDragLocation = location
        return dragOperation(location)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        let location = sender.draggingLocation
        if location != lastDragLocation { lastDragLocation = location }
        return dragOperation(location)
    }

    override func draggingExited(_ sender: NSDraggingInfo?) {
        resetDraggingState(true)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        defer { resetDraggingState(false) }
        let target = targetView(sender.draggingLocation) ?? dragTarget
        let appUrl = target?.window_?.application.bundleURL
        let urls = (sender.draggingPasteboard.readObjects(forClasses: [NSURL.self]) as? [URL]) ?? []
        guard DragAndDropResolver.canDrop(hasTarget: target != nil, hasWindow: target?.window_ != nil, hasAppBundleURL: appUrl != nil, urlCount: urls.count),
              let appUrl else { return false }
        // `openApplication` reports the launch outcome on a background queue, long after AppKit
        // needs this return value. So the drop is accepted on the guard above, and a failed launch
        // is only logged.
        NSWorkspace.shared.open(urls, withApplicationAt: appUrl, configuration: NSWorkspace.OpenConfiguration()) { _, error in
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
        let decision = DragAndDropResolver.dragOver(
            hasTarget: target != nil,
            pastDeadzone: pastDeadzone,
            targetChanged: dragTarget !== target,
            movedBeyondResetRadius: DragAndDropResolver.movedBeyondResetRadius(from: timerResetLocation, to: location, resetRadius: Self.dragAndDropTimerResetDistance))
        switch decision {
        case .noTarget:
            resetDraggingState(true)
            return []
        case .inDeadzone:
            return .link
        case .track(let restartTimer):
            if let target {
                dragTarget = target
                if restartTimer { restartDraggingTimer(location) }
                target.hoverBoundWindow()
            }
            return .link
        }
    }

    private func restartDraggingTimer(_ location: NSPoint) {
        timerResetLocation = location
        dragAndDropTimer?.invalidate()
        dragAndDropTimer = Timer(timeInterval: Self.dragAndDropTimerDelay, repeats: false, block: { [weak self, weak session = SwitcherSession.current, weak destination = dragTarget?.window_] _ in
            guard let session, SwitcherSession.current === session, let destination,
                  let target = self?.dragTarget, target.window_ === destination else { return }
            target.focusBoundWindow()
        })
        dragAndDropTimer?.tolerance = 0.2
        if let dragAndDropTimer { RunLoop.main.add(dragAndDropTimer, forMode: .common) }
    }

    func cancelDraggingTimer() {
        dragAndDropTimer?.invalidate()
        dragAndDropTimer = nil
    }

    private func resetDraggingState(_ resetHoveredWindow: Bool) {
        lastDragLocation = nil
        dragTarget = nil
        timerResetLocation = nil
        dragAndDropTimer?.invalidate()
        dragAndDropTimer = nil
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


enum Direction {
    case right
    case left
    case leading
    case trailing
    case up
    case down

    func step() -> Int {
        if self == .left {
            return App.shared.userInterfaceLayoutDirection == .leftToRight ? -1 : 1
        } else if self == .right {
            return App.shared.userInterfaceLayoutDirection == .leftToRight ? 1 : -1
        }
        return self == .leading ? 1 : -1
    }
}
