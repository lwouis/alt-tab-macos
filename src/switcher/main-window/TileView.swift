import Cocoa

class TileView: FlippedView {
    static let noOpenWindowToolTip = NSLocalizedString("App is running but has no open window", comment: "")
    // when calculating the width of a nstextfield, somehow we need to add this suffix to get the correct width
    static let extraTextForPadding = "lmnopqrstuvw"

    private struct Binding {
        let window: Window
        let title: TileTitle
        let index: Int
        let thumbnailSize: CGSize
        let iconPlaceholder: Bool
        var rendered = false
    }

    private var binding: Binding?
    private var controlsInstalled = false
    private var help: String?
    var hasRenderedContents: Bool { binding?.rendered == true }
    var window_: Window? { binding?.window }
    private(set) lazy var thumbnail = LightImageLayer()
    private(set) lazy var appIcon = LightImageLayer()
    private(set) lazy var appIconHighlight = noAnimation { CALayer() }
    private(set) lazy var label = TileTitleView(font: Appearance.font)
    private(set) var statusIcons: StatusIconsView?
    private var badgeMetrics: DockBadgeView.Metrics {
        DockBadgeView.Metrics(iconWidth: TilesView.layoutCache.geometry.iconSize.width, style: Appearance.layout.style)
    }
    private(set) var dockLabelIcon: DockBadgeView?
    private var windowlessAppIndicator: WindowlessAppIndicator?
    private var fullTitle: String { binding?.title.text ?? "" }
    private var fullTitleWidth = CGFloat(0)
    private struct PlainTitle: Equatable {
        let text: String
        let font: NSFont
        let color: NSColor
        let alignment: NSTextAlignment
        let lineBreakMode: NSLineBreakMode
    }
    private var displayedTitle: PlainTitle?
    private struct TruncationKey: Hashable {
        let title: String
        let font: NSFont
        let width: CGFloat
        let mode: UInt

        static func == (lhs: Self, rhs: Self) -> Bool {
            lhs.width == rhs.width && lhs.mode == rhs.mode && lhs.font == rhs.font && lhs.title.utf8.elementsEqual(rhs.title.utf8)
        }
    }
    private static var truncationCache = [TruncationKey: TruncatedTitle]()

    var rowPosition = TileGridLayout.RowPosition(column: 0, count: 1, leftToRight: true)

    // Detached pooled tiles can provoke a cross-window validation failure in AppKit's key-view traversal.
    override var canBecomeKeyView: Bool { window != nil }
    override var acceptsFirstResponder: Bool { window != nil }

    // AppKit walks every descendant on key and resize changes. TilesView already positions this subtree.
    // periphery:ignore - private AppKit override
    @objc func _windowChangedKeyState() {}
    // periphery:ignore - private AppKit override
    @objc func _layoutSubtreeWithOldSize(_ oldSize: NSSize) {}

    override func isAccessibilityElement() -> Bool { binding != nil }

    override func becomeFirstResponder() -> Bool {
        render()
        return super.becomeFirstResponder()
    }

    func mouseMoved() {
        updateLabelTooltipIfNeeded()
        hoverBoundWindow()
    }

    func hoverBoundWindow() {
        guard let binding, let index = Windows.index(of: binding.window, hint: binding.index) else { return }
        Windows.updateSelectedAndHoveredWindowIndex(index, true)
    }

    func focusBoundWindow() {
        guard let binding, Windows.index(of: binding.window, hint: binding.index) != nil,
              Windows.shouldDisplay(binding.window) else { return }
        App.focusSelectedWindow(binding.window)
    }

    private func updateLabelTooltipIfNeeded() {
        guard Appearance.layout.style != .appIcons else { return }
        label.toolTip = fullTitleWidth >= label.frame.size.width ? fullTitle : nil
    }

    convenience init(prewarm: Bool) {
        self.init(frame: .zero)
        setAccessibilityChildren([])
        if prewarm { installControls() }
    }

    var highlightFrame: CGRect {
        if Appearance.layout.style == .appIcons {
            return CGRect(x: 0, y: 0,
                          width: frame.width, height: appIcon.frame.height + Appearance.layout.edgeInsetsSize * 2)
        }
        return CGRect(origin: .zero, size: frame.size)
    }

    func bind(_ element: Window, at index: Int, frame tileFrame: CGRect, thumbnailSize: CGSize, iconPlaceholder: Bool) {
        if window_ !== element { releaseImages() }
        let title = TileTitle(Preferences.showTitles, app: element.application.localizedName, window: element.title)
        let titleChanged = binding?.title.text != title.text
        binding = Binding(window: element, title: title, index: index, thumbnailSize: thumbnailSize, iconPlaceholder: iconPlaceholder)
        if frame != tileFrame { frame = tileFrame }
        if titleChanged { setAccessibilityLabel(title.text) }
        updateHelp(element)
    }

    func unbind() {
        guard binding != nil else { return }
        binding = nil
        frame = .zero
        releaseImages()
    }

    func releaseThumbnail() {
        if controlsInstalled { thumbnail.releaseImage() }
    }

    private func releaseImages() {
        guard controlsInstalled else { return }
        thumbnail.releaseImage()
        appIcon.releaseImage()
    }

    func updateThumbnail(_ contents: CALayerContents, size: CGSize) -> Bool {
        guard let binding, !Appearance.layout.hideThumbnails else { return false }
        if binding.rendered { thumbnail.updateContents(contents, size) }
        return size != binding.thumbnailSize
    }

    func render() {
        guard let binding, !binding.rendered else { return }
        installControls()
        guard controlsInstalled, window_ === binding.window else { return }
        self.binding?.rendered = true
        if label.toolTip != nil { label.toolTip = nil }
        applyCurrentStyle()
        updateValues(binding.window, binding.thumbnailSize, iconPlaceholder: binding.iconPlaceholder)
        updatePositions()
        updateDockLabelIcon(binding.window.dockLabel)
        applySearchHighlight(drawTitle: !label.isHidden)
    }

    func refreshBadge() {
        guard let binding else { return }
        updateHelp(binding.window)
        if binding.rendered { updateDockLabelIcon(binding.window.dockLabel) }
    }

    private func updateHelp(_ element: Window) {
        let next = getAccessibilityHelp(element.application.localizedName, element.dockLabel)
        if next != help {
            help = next
            setAccessibilityHelp(next)
        }
    }

    // Match macOS Command-Tab: keep the theme's text on glass even when a contrasting
    // window behind the panel makes the selected title hard to read.
    func showAppIconsLabel() {
        // A reused label can still have its side-by-side frame from thumbnail mode until this point.
        updateAppIconsLabelFrame()
        label.isHidden = false
    }

    private func install<View: NSView>(_ control: View, above sibling: NSView? = nil) -> View {
        addSubview(control, positioned: .above, relativeTo: sibling)
        TileView.disableImplicitLayerAnimations(on: control)
        return control
    }

    private func updateDockLabelIcon(_ dockLabel: String?) {
        guard let dockLabel, Appearance.layout.iconSize != 0 else {
            dockLabelIcon?.setHiddenIfNeeded(true)
            return
        }
        let metrics = badgeMetrics
        let badge: DockBadgeView
        if let dockLabelIcon, dockLabelIcon.metrics == metrics {
            badge = dockLabelIcon
            badge.setHiddenIfNeeded(false)
        } else {
            dockLabelIcon?.removeFromSuperview()
            badge = install(DockBadgeView(metrics: metrics))
            badge.shadow = TileView.makeShadow(Appearance.imagesShadowColor)
            dockLabelIcon = badge
        }
        badge.setText(dockLabel)
        badge.setAccessibilityLabel(getAccessibilityTextForBadge(dockLabel))
        updateDockLabelIconPosition(badge)
    }

    private func installControls() {
        guard !controlsInstalled else { return }
        wantsLayer = true
        guard let layer else { return }
        controlsInstalled = true
        layer.masksToBounds = false // The label can extend beyond the tile in App Icons.
        setupSharedSubviews(layer)
    }

    // Keep these views alive across theme changes while NSToolTipManager may hold their timers.
    private func setupSharedSubviews(_ layer: CALayer) {
        thumbnail.masksToBounds = false
        appIconHighlight.isHidden = true
        layer.addSublayer(appIconHighlight)
        layer.addSublayer(appIcon)
        layer.addSublayer(thumbnail)
        addSubview(label)
        TileView.disableImplicitLayerAnimations(on: label)
        thumbnail.applyShadow(TileView.makeThumbnailShadow(Appearance.imagesShadowColor))
        appIcon.applyShadow(TileView.makeAppIconShadow(Appearance.imagesShadowColor))
    }

    private static let nullActions: [String: any CAAction] = [
        "position": NSNull(),
        "bounds": NSNull(),
        "frame": NSNull(),
        "hidden": NSNull(),
        "opacity": NSNull(),
        "transform": NSNull(),
    ]
    private static func disableImplicitLayerAnimations(on view: NSView) {
        view.wantsLayer = true
        view.layer?.actions = nullActions
    }

    private func applyCurrentStyle() {
        if label.font != Appearance.font || label.textColor != Appearance.fontColor {
            displayedTitle = nil
            label.font = Appearance.font
            label.textColor = Appearance.fontColor
        }
        let height = TilesView.layoutCache.labelHeight
        if label.frame.height != height { label.frame.size.height = height }
        let style = Appearance.layout.style
        thumbnail.isHidden = Appearance.layout.hideThumbnails
        let alignment: NSTextAlignment = style == .appIcons ? .center : .natural
        if label.alignment != alignment { label.alignment = alignment }
        label.isHidden = style == .appIcons
    }

    private func updateAppIconsLabelFrame() {
        let padding = Appearance.layout.resolvedSize.choose(0, 1, 2) * TileGeometry.intraCellPadding
        let bounds = rowPosition.labelBounds(tileWidth: frame.width, titleWidth: fullTitleWidth,
            viewportWidth: TilesView.thumbnailsWidth, inset: TileGeometry.intraCellPadding, edgePadding: padding)
        let height = TilesView.layoutCache.labelHeight
        let yPosition = appIcon.frame.maxY + TileGeometry.intraCellPadding * 2
        label.frame = NSRect(x: bounds.x, y: yPosition, width: bounds.width, height: height)
        label.setWidth(bounds.width)
        label.toolTip = fullTitleWidth >= label.frame.size.width ? fullTitle : nil
        applySearchHighlight()
    }

    private func updateAppIcon(_ element: Window) {
        let appIconSize = TilesView.layoutCache.geometry.iconSize
        appIcon.updateContents(element.icon.map(CALayerContents.cgImage), appIconSize)
    }

    private func showSpaceNumber(_ element: Window) -> Bool {
        guard !element.isWindowlessApp, !Spaces.isSingleSpace(), !Preferences.hideSpaceNumberLabels else { return false }
        let shortcut = SwitcherSession.activeShortcutIndex
        return Preferences.spacesToShow(shortcut) != .visible ||
            (Preferences.screensToShow(shortcut) != .showingAltTab && NSScreen.screens.count >= 2)
    }

    private func updateValues(_ element: Window, _ thumbnailSize: CGSize, iconPlaceholder: Bool) {
        let showStatus = !Preferences.hideStatusIcons
        let space = StatusIconsView.Space(show: showSpaceNumber(element), all: element.isOnAllSpaces, first: element.spaceIndexes.first)
        let status = StatusIconsView.State(space: space, hidden: showStatus && element.isHidden,
            fullscreen: showStatus && element.isFullscreen, minimized: showStatus && element.isMinimized)
        if status.count > 0 && statusIcons == nil { statusIcons = install(StatusIconsView(), above: label) }
        statusIcons?.setHiddenIfNeeded(Appearance.layout.style == .appIcons)
        statusIcons?.update(status)
        if !thumbnail.isHidden {
            thumbnail.contentsGravity = element.thumbnail == nil && !iconPlaceholder ? .resizeAspect : .resize
            thumbnail.updateContents(element.thumbnail?.contents ?? element.icon.map(CALayerContents.cgImage), thumbnailSize)
        }
        if displayedTitle?.text != fullTitle || displayedTitle?.font != Appearance.font {
            displayedTitle = nil
            if label.stringValue != fullTitle { label.stringValue = fullTitle }
            fullTitleWidth = label.cell?.cellSize.width ?? label.fittingSize.width
        }
        label.updateTruncationModeIfNeeded()
        updateAppIcon(element)
    }

    private func applySearchHighlight(drawTitle: Bool = true) {
        let query = SwitcherSession.current?.searchQuery ?? .empty
        let match = query.isEmpty ? nil : window_?.search(query)
        appIconHighlight.isHidden = match?.app == nil
        if !appIconHighlight.isHidden {
            if Appearance.layout.style == .appIcons {
                let rect = appIcon.frame.insetBy(dx: -2, dy: -2)
                appIconHighlight.frame = rect
                let blueRatio = Appearance.layout.cellCornerRadius / max(highlightFrame.height, 1)
                appIconHighlight.cornerRadius = rect.height * blueRatio
            } else {
                let inset = max(2, appIcon.frame.height * 0.06)
                let rect = appIcon.frame.insetBy(dx: -inset, dy: -inset)
                appIconHighlight.frame = rect
                appIconHighlight.cornerRadius = rect.height * 0.3237
            }
            appIconHighlight.backgroundColor = Appearance.searchMatchHighlightColor.cgColor
        }
        guard drawTitle, let binding else { return }
        guard let match else {
            let title = PlainTitle(text: fullTitle, font: Appearance.font, color: Appearance.fontColor,
                alignment: label.alignment, lineBreakMode: label.lineBreakMode)
            guard displayedTitle != title else { return }
            label.attributedStringValue = NSAttributedString(string: fullTitle, attributes: baseTitleAttributes())
            displayedTitle = title
            return
        }
        displayedTitle = nil
        let clippingAttributes = baseTitleAttributes(true)
        let truncation = truncatedDisplay(binding.title.text, maxWidth: label.frame.width,
                                          mode: label.lineBreakMode, attributes: clippingAttributes)
        let attributed = NSMutableAttributedString(string: truncation.text, attributes: clippingAttributes)
        for range in truncation.highlights(binding.title.spans(match)) {
            attributed.addAttribute(TileTitleView.searchHighlightBackgroundKey, value: Appearance.searchMatchHighlightColor, range: range)
            attributed.addAttribute(.foregroundColor, value: Appearance.searchMatchForegroundColor, range: range)
        }
        label.attributedStringValue = attributed
    }

    private func baseTitleAttributes(_ forceClipping: Bool = false) -> [NSAttributedString.Key: Any] {
        let paragraphStyle = NSMutableParagraphStyle()
        paragraphStyle.alignment = label.alignment
        paragraphStyle.baseWritingDirection = .leftToRight
        paragraphStyle.lineBreakMode = forceClipping ? .byClipping : label.lineBreakMode
        return [.foregroundColor: Appearance.fontColor, .font: Appearance.font, .paragraphStyle: paragraphStyle]
    }

    private func truncatedDisplay(_ title: String, maxWidth: CGFloat, mode: NSLineBreakMode, attributes: [NSAttributedString.Key: Any]) -> TruncatedTitle {
        let key = TruncationKey(title: title, font: Appearance.font, width: maxWidth, mode: mode.rawValue)
        if let cached = Self.truncationCache[key] { return cached }
        let edge: TruncatedTitle.Edge = switch mode {
        case .byTruncatingHead: .head
        case .byTruncatingMiddle: .middle
        default: .tail
        }
        let result = TruncatedTitle(title, width: maxWidth, edge: edge) {
            ($0 as NSString).size(withAttributes: attributes).width
        }
        if Self.truncationCache.count >= 256 { Self.truncationCache.removeAll(keepingCapacity: true) }
        Self.truncationCache[key] = result
        return result
    }

    private func updatePositions() {
        let edgeInsets = Appearance.layout.edgeInsetsSize
        let style = Appearance.layout.style
        let hWidth = frame.width - edgeInsets * 2
        let rtl = style != .appIcons && App.shared.userInterfaceLayoutDirection == .rightToLeft
        let iconX = rtl ? edgeInsets + hWidth - appIcon.frame.width : edgeInsets
        appIcon.moveIfNeeded(x: iconX, y: edgeInsets)
        if style != .appIcons {
            let hHeight = max(appIcon.frame.height, TilesView.layoutCache.labelHeight)
            statusIcons?.layoutIcons(hWidth: hWidth, hHeight: hHeight, edgeInsets: edgeInsets)
            let labelWidth = hWidth - appIcon.frame.width - TileGeometry.appIconLabelSpacing - (statusIcons?.totalWidth ?? 0)
            label.setWidth(labelWidth)
            let labelX = rtl ? iconX - TileGeometry.appIconLabelSpacing - labelWidth : appIcon.frame.maxX + TileGeometry.appIconLabelSpacing
            let labelY = edgeInsets + ((hHeight - TilesView.layoutCache.labelHeight) / 2).rounded()
            label.moveIfNeeded(x: labelX, y: labelY)
            if style == .thumbnails {
                thumbnail.moveIfNeeded(x: edgeInsets, y: edgeInsets + hHeight + TileGeometry.intraCellPadding)
                thumbnail.centerInSuperlayer(x: true)
            }
        }
        updateWindowlessAppIndicatorPosition()
    }

    private func updateDockLabelIconPosition(_ dockLabelIcon: DockBadgeView) {
        let iconSize = max(appIcon.frame.width, appIcon.frame.height)
        let offset = (iconSize * (Appearance.layout.style == .appIcons && Appearance.layout.resolvedSize == .large ? 0.03 : 0.05)).rounded()
        let badgeTopRightX = appIcon.frame.maxX + offset
        let badgeTopRightY = appIcon.frame.minY - offset
        dockLabelIcon.moveIfNeeded(x: badgeTopRightX - dockLabelIcon.frame.width, y: badgeTopRightY)
    }

    private func updateWindowlessAppIndicatorPosition() {
        guard window_?.isWindowlessApp == true else {
            windowlessAppIndicator?.setHiddenIfNeeded(true)
            return
        }
        let indicator: WindowlessAppIndicator
        if let windowlessAppIndicator {
            indicator = windowlessAppIndicator
            indicator.applySize()
            indicator.setHiddenIfNeeded(false)
        } else {
            let below: NSView = statusIcons ?? label
            indicator = install(WindowlessAppIndicator(tooltip: TileView.noOpenWindowToolTip), above: below)
            windowlessAppIndicator = indicator
        }
        let style = Appearance.layout.style
        let offset: CGFloat = style == .titles ? 5 : 10
        let x = style == .thumbnails
            ? thumbnail.frame.minX + ((thumbnail.frame.width - indicator.frame.width) / 2).rounded()
            : (appIcon.frame.midX - indicator.frame.width / 2).rounded()
        let bottom = style == .thumbnails ? thumbnail.frame.maxY : appIcon.frame.maxY
        indicator.moveIfNeeded(x: x, y: (bottom - indicator.frame.height + offset).rounded())
        indicator.needsDisplay = true
    }

    static func thumbnailSource(_ window: Window) -> TileGridLayout.Source {
        if window.thumbnail != nil { return .init(size: window.thumbnailArea?.size, isIcon: false) }
        let reserve = ThumbnailPlaceholderLayout.reservesWindowGeometry(window.size, screenRecordingGranted: ScreenRecordingPermission.status == .granted)
        return .init(size: reserve ? window.size : window.icon?.size(), isIcon: !reserve)
    }

    static func gridMetrics(_ widthMax: CGFloat, _ height: CGFloat) -> TileGridLayout.Metrics {
        let geometry = TilesView.layoutCache.geometry
        let insets = Appearance.layout.edgeInsetsSize * 2
        let fixedWidth: CGFloat?
        switch Appearance.layout.style {
        case .thumbnails: fixedWidth = nil
        case .titles: fixedWidth = geometry.maxTileSize.width - insets
        case .appIcons: fixedWidth = Appearance.layout.iconSize
        }
        return .init(thumbnailLimit: geometry.thumbnailLimit, minTileWidth: geometry.minTileWidth, fixedContentWidth: fixedWidth,
            horizontalInsets: insets, tileHeight: height, widthMax: widthMax, padding: TileGeometry.interCellPadding,
            isLeftToRight: App.shared.userInterfaceLayoutDirection == .leftToRight, searchVisible: TilesView.isSearchModeOn)
    }

    private func getAccessibilityHelp(_ appName: String?, _ dockLabel: String?) -> String {
        [appName, dockLabel.map { getAccessibilityTextForBadge($0) }]
            .compactMap { $0 }
            .joined(separator: " - ")
    }

    private func getAccessibilityTextForBadge(_ dockLabel: String) -> String {
        if let dockLabelInt = Int(dockLabel) {
            return String(format: NSLocalizedString("Red badge with number %@", comment: "VoiceOver description of an app notification badge"), UsageStats.formatCount(dockLabelInt))
        }
        return NSLocalizedString("Red badge", comment: "VoiceOver description of an app notification badge")
    }

    static func makeShadow(_ color: NSColor?) -> NSShadow? {
        let shadow = NSShadow()
        shadow.shadowColor = color
        shadow.shadowOffset = .zero
        shadow.shadowBlurRadius = 1
        return shadow
    }

    static func makeAppIconShadow(_ color: NSColor?) -> NSShadow? {
        guard let color else { return nil }
        let shadow = NSShadow()
        shadow.shadowColor = color.withAlphaComponent(0.4)
        shadow.shadowOffset = NSSize(width: 0.1, height: 1)
        shadow.shadowBlurRadius = 2
        return shadow
    }

    static func makeThumbnailShadow(_ color: NSColor?) -> NSShadow? {
        guard let color else { return nil }
        let shadow = NSShadow()
        shadow.shadowColor = color.withAlphaComponent(0.4)
        shadow.shadowOffset = NSSize(width: 0.8, height: 2.2)
        shadow.shadowBlurRadius = 3
        return shadow
    }

    static func widthOfComfortableReadability() -> CGFloat? {
        let labTitleView = TileTitleView(font: Appearance.font)
        labTitleView.stringValue = "abcdefghijklmnopqrstuvwxyz-abcdefghijklmnopqrstuvwxyz-abcdefghijklmnopqrstuvwxyz" + extraTextForPadding
        return labTitleView.cell?.cellSize.width
    }

    static func thumbnailSize(_ imageSize: NSSize?, _ isWindowlessApp: Bool) -> NSSize {
        TileGridLayout.thumbnailSize(.init(size: imageSize, isIcon: isWindowlessApp), limit: TilesView.layoutCache.geometry.thumbnailLimit)
    }

    static func height(_ labelHeight: CGFloat) -> CGFloat {
        if Appearance.layout.style == .titles {
            return max(TilesView.layoutCache.geometry.iconSize.height, labelHeight) + Appearance.layout.edgeInsetsSize * 2
        } else if Appearance.layout.style == .appIcons {
            return TilesView.layoutCache.geometry.iconSize.height + Appearance.layout.edgeInsetsSize * 2 + TileGeometry.intraCellPadding * 2 + labelHeight
        }
        return TilesView.layoutCache.geometry.maxTileSize.height
    }
}
