import Cocoa

private extension SettingsPane {
    var definition: (title: String, symbol: Symbols, build: (SettingsWindow) -> NSView, indexRows: (() -> Void)?) {
        switch self {
        case .appearance: (NSLocalizedString("Appearance", comment: ""), .paintpalette, AppearanceTab.initTab, nil)
        case .controls: (NSLocalizedString("Controls", comment: ""), .command, ControlsTab.initTab, ControlsTab.registerSidebarRowsSearchContent)
        case .general: (NSLocalizedString("General", comment: ""), .gearshape, { _ in GeneralTab.initTab() }, nil)
        case .exceptions: (NSLocalizedString("Exceptions", comment: ""), .handRaised, { _ in ExceptionsTab.initTab() }, ExceptionsTab.registerSidebarRowsSearchContent)
        }
    }
}

enum SettingsSheet: String, CaseIterable {
    case style = "customize-style"
    case animations
    case shortcuts = "shortcuts-when-active"
    case additional = "additional-controls"

    var definition: (title: String, terms: [String], build: () -> SheetWindow) {
        switch self {
        case .style: (NSLocalizedString("Customize more…", comment: ""), CustomizeStyleSheet.searchableStrings, { CustomizeStyleSheet() })
        case .animations: (AnimationsSheet.title + "…", AnimationsSheet.searchableStrings, { AnimationsSheet() })
        case .shortcuts: (ShortcutsWhenActiveSheet.title + "…", ShortcutsWhenActiveSheet.searchableStrings, { ShortcutsWhenActiveSheet() })
        case .additional: (AdditionalControlsSheet.title + "…", AdditionalControlsSheet.searchableStrings, { AdditionalControlsSheet() })
        }
    }
}

private struct SettingsSection {
    let id: SettingsPane
    let icon: NSImage
    let container: NSView
    let anchor: NSView
    let search: SettingsSectionSearchContent
    let interSectionSpacingConstraint: NSLayoutConstraint
    let bottomSpacingConstraint: NSLayoutConstraint
    let titleTopConstraint: NSLayoutConstraint
}

private final class SettingsSidebarCellView: NSTableCellView {
    static let identifier = NSUserInterfaceItemIdentifier(rawValue: "SettingsSidebarCell")
    private let iconView = NSImageView()
    private let titleLabel = NSTextField(labelWithString: "")

    override var backgroundStyle: NSView.BackgroundStyle {
        didSet { refreshStyle() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        setupView()
    }

    required init?(coder: NSCoder) { nil }

    private func setupView() {
        iconView.imageScaling = .scaleProportionallyDown
        iconView.setContentHuggingPriority(.required, for: .horizontal)
        titleLabel.lineBreakMode = .byTruncatingTail
        titleLabel.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        iconView.translatesAutoresizingMaskIntoConstraints = false
        titleLabel.translatesAutoresizingMaskIntoConstraints = false
        addSubview(iconView)
        addSubview(titleLabel)
        NSLayoutConstraint.activate([
            iconView.leadingAnchor.constraint(equalTo: leadingAnchor, constant: SettingsWindow.sidebarItemContentInset),
            iconView.centerYAnchor.constraint(equalTo: centerYAnchor),
            iconView.widthAnchor.constraint(equalToConstant: 22),
            iconView.heightAnchor.constraint(equalToConstant: 22),
            titleLabel.leadingAnchor.constraint(equalTo: iconView.trailingAnchor, constant: 6),
            titleLabel.trailingAnchor.constraint(lessThanOrEqualTo: trailingAnchor, constant: -SettingsWindow.sidebarItemContentInset),
            titleLabel.centerYAnchor.constraint(equalTo: centerYAnchor),
        ])
        refreshStyle()
    }

    func configure(_ section: SettingsSection) {
        titleLabel.stringValue = section.id.definition.title
        iconView.image = section.icon
        iconView.image?.isTemplate = true
        refreshStyle()
    }

    private func refreshStyle() {
        let selected = backgroundStyle == .emphasized
        titleLabel.font = NSFont.systemFont(ofSize: 13.5, weight: .medium)
        titleLabel.textColor = selected ? .white : .labelColor
        iconView.contentTintColor = selected ? .white : .secondaryLabelColor
    }
}

final class UpgradeButton: ProGradientButton {
    private static let mainFont = NSFont.systemFont(ofSize: 13, weight: .semibold)
    private static let secondaryAttributes: [NSAttributedString.Key: Any] = [
        .foregroundColor: NSColor.white.withAlphaComponent(0.8),
        .font: NSFont.systemFont(ofSize: 11, weight: .regular),
    ]
    private static let emailMaxLines = 3
    private static let emailMinFontSize = CGFloat(11.5)
    private static let titleHorizontalInset = CGFloat(6)
    private static let oneLineHeight = CGFloat(24)
    private static let twoLineHeight = CGFloat(35)

    private lazy var heightConstraint = heightAnchor.constraint(equalToConstant: Self.oneLineHeight)
    private var wrappedWidth = CGFloat(0)

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        heightConstraint.isActive = true
        refreshTitle()
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        guard bounds.width != wrappedWidth else { return }
        refreshTitle()
    }

    func refreshTitle() {
        wrappedWidth = bounds.width
        let state = LicenseManager.shared.state
        if state.isPending {
            toolTip = state == .trialNotStarted ? ProFeatureCopy.trialSetup : nil
            applyTitle(secondary: nil, main: Self.attributed("Pro", Self.mainFont), height: Self.oneLineHeight)
            return
        }
        guard case .pro = state else {
            toolTip = nil
            applyTitle(secondary: trialSubtitle(state), main: Self.attributed(NSLocalizedString("Get Pro", comment: ""), Self.mainFont), height: Self.twoLineHeight)
            return
        }
        let title = LicenseManager.shared.isLifetimeVariant
            ? NSLocalizedString("Pro Lifetime activated", comment: "")
            : NSLocalizedString("Pro activated", comment: "")
        guard let email = LicenseManager.shared.customerEmail, !email.isEmpty else {
            toolTip = nil
            applyTitle(secondary: nil, main: Self.attributed(title, Self.mainFont), height: Self.oneLineHeight)
            return
        }
        setEmailTitle(title, email)
    }

    // The address identifies the account. Keep it legible and put the full value in the tooltip.
    private func setEmailTitle(_ title: String, _ email: String) {
        let width = availableTitleWidth
        let (font, wrapped) = EmailLineWrap.fit(email, baseFont: Self.mainFont, maxWidth: width, minSize: Self.emailMinFontSize, maxLines: Self.emailMaxLines)
        toolTip = wrapped.isTruncated ? email : nil
        applyTitle(secondary: title, main: Self.attributed(wrapped.lines.joined(separator: "\n"), font),
            height: Self.twoLineHeight + CGFloat(max(0, wrapped.lines.count - 1)) * Self.lineHeight(font))
    }

    private func applyTitle(secondary: String?, main: NSAttributedString, height: CGFloat) {
        let result = NSMutableAttributedString()
        if let secondary = secondary {
            result.append(NSAttributedString(string: secondary + "\n", attributes: Self.secondaryAttributes))
        }
        result.append(main)
        let style = NSMutableParagraphStyle()
        style.alignment = .center
        style.lineBreakMode = .byTruncatingTail
        result.addAttribute(.paragraphStyle, value: style, range: NSRange(location: 0, length: result.length))
        attributedTitle = result
        contentTintColor = .white
        heightConstraint.constant = height
    }

    private func trialSubtitle(_ state: LicenseState) -> String {
        if case .trial(let days) = state {
            return String(format: NSLocalizedString("Trial: %d days remaining", comment: ""), days.remaining)
        }
        if case .proExpired = state {
            return NSLocalizedString("License doesn't cover this version", comment: "")
        }
        return NSLocalizedString("Trial expired", comment: "")
    }

    private var availableTitleWidth: CGFloat {
        let pillWidth = bounds.width > 0 ? bounds.width : SettingsWindow.sidebarWidth - 2 * SettingsWindow.sidebarHorizontalPadding
        return pillWidth - 2 * Self.titleHorizontalInset
    }

    private static func attributed(_ text: String, _ font: NSFont) -> NSAttributedString {
        NSAttributedString(string: text, attributes: [.foregroundColor: NSColor.white, .font: font])
    }

    private static func lineHeight(_ font: NSFont) -> CGFloat {
        ceil(font.ascender - font.descender + font.leading)
    }
}

private final class SettingsFlippedView: NSView {
    override var isFlipped: Bool { true }
}

private final class SidebarTableView: NSTableView {
    weak var tabPeer: NSView?

    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        super.mouseDown(with: event)
    }

    // AppKit may recalculate the key-view loop after assigning nextKeyView. Keep Tab inside search and the sidebar.
    override var nextValidKeyView: NSView? { tabPeer }
    override var previousValidKeyView: NSView? { tabPeer }
}

private final class SidebarSearchField: NSSearchField {
    weak var tabPeer: NSView?

    override var nextValidKeyView: NSView? { tabPeer }
    override var previousValidKeyView: NSView? { tabPeer }
}

class SettingsWindow: NSWindow {
    static let contentWidth = CGFloat(710)
    static let sectionContentHorizontalMargin = CGFloat(15)
    static let sidebarWidth = SettingsSidebar.width(fitting: makeQuitButton())
    private static let contentHorizontalPadding = CGFloat(5)
    private static let contentTrailingPadding = CGFloat(5)
    private static let contentTopPadding = CGFloat(0)
    private static let topSectionTitlePadding = CGFloat(20)
    private static let contentBottomPadding = CGFloat(20)
    static let sectionTitleSpacing = CGFloat(10)
    private static let sectionInterSectionSpacing = CGFloat(15)
    private static let sectionBottomSpacing = CGFloat(30) - sectionInterSectionSpacing
    private static let sectionScrollTopPadding = CGFloat(20)
    private static let sectionSelectionTriggerRatioWhenScrollingDown = CGFloat(0.4)
    private static let sectionSelectionTriggerRatioWhenScrollingUp = CGFloat(0.6)
    private static let sectionSelectionDirectionDeltaThreshold = CGFloat(0.25)
    private static let minWindowHeight = CGFloat(400)
    private static let defaultWindowHeight = CGFloat(600)
    private static let sidebarTopInset = CGFloat(40)
    private static let logoIconSize = NSSize(width: 48, height: 48)
    static let sidebarHorizontalPadding = SettingsSidebar.horizontalPadding
    static let sidebarItemContentInset = CGFloat(4)
    private static let controlHighlightLayerName = "settingsSearchControlHighlight"
    private static let segmentedControlHighlightLayerName = "settingsSearchSegmentHighlight"
    private static let controlHighlightInset = CGFloat(1)
    private static let controlHighlightMinCornerRadius = CGFloat(4)
    private static let controlHighlightMaxCornerRadius = CGFloat(9)
    private(set) static var shared: SettingsWindow?

    override var canBecomeKey: Bool { SecondaryWindows.canBecomeKey }

    private let splitViewController = NSSplitViewController()
    private let sidebarContainer = NSView()
    private let contentContainer = NSView()
    private let searchField = SidebarSearchField(frame: .zero)
    private let sidebarScrollView = NSScrollView()
    private let sidebarTableView = SidebarTableView()
    private let rightScrollView = NSScrollView()
    private let sectionsDocumentView = SettingsFlippedView(frame: .zero)
    private let sectionsStack = NSStackView()
    private let upgradeButton = UpgradeButton()
    private let quitButton = SettingsWindow.makeQuitButton()
    private var sections = [SettingsSection]()
    private var visibleSections = [SettingsSection]()
    private var page = SettingsPage.noResults
    private var upgrade: (view: NSView, bottom: NSLayoutConstraint)?
    private lazy var sectionsStackBottomConstraint = sectionsStack.bottomAnchor.constraint(
        equalTo: sectionsDocumentView.bottomAnchor, constant: -Self.contentBottomPadding)
    private var hasPlayedShine = false
    private var sheetLinks = [SettingsSheet: SettingsSheetLink<SheetWindow>]()
    private var liveResizeOriginX: CGFloat?
    private var sectionSelectionTriggerRatio = SettingsWindow.sectionSelectionTriggerRatioWhenScrollingDown
    private var lastContentScrollY: CGFloat?
    private var isProgrammaticScrollInProgress = false

    convenience init() {
        let windowWidth = Self.sidebarWidth + Self.contentWidth + Self.contentHorizontalPadding + Self.contentTrailingPadding + 2 * Self.sectionContentHorizontalMargin
        self.init(contentRect: NSRect(x: 0, y: 0, width: windowWidth, height: Self.defaultWindowHeight),
                  styleMask: [.titled, .miniaturizable, .closable, .resizable, .fullSizeContentView],
                  backing: .buffered, defer: false)
        minSize = NSSize(width: windowWidth, height: Self.minWindowHeight)
        maxSize = NSSize(width: windowWidth, height: CGFloat.greatestFiniteMagnitude)
        setupWindow()
        setupView()
        let hasSavedFrame = setFrameAutosaveNameSafely("SettingsWindow")
        if !hasSavedFrame {
            setContentSize(NSSize(width: windowWidth, height: Self.defaultWindowHeight))
            center()
        }
        Self.shared = self
    }

    private func setupWindow() {
        delegate = self
        isReleasedWhenClosed = false
        hidesOnDeactivate = false
        titleVisibility = .hidden
        titlebarAppearsTransparent = true
        isMovableByWindowBackground = true
        let toolbar = NSToolbar(identifier: "SettingsToolbar")
        toolbar.showsBaselineSeparator = false
        self.toolbar = toolbar
        toolbarStyle = .unified
        titlebarSeparatorStyle = .none
    }

    private func setupView() {
        setupSplitView()
        setupSidebar()
        setupContentPane()
        SettingsPane.allCases.forEach(addSection)
        refreshControlsFromSettings()
        sections.forEach { refreshSectionSearchContent($0.id) }
        applySearch(.init(""))
    }

    private func setupSplitView() {
        let sidebarVC = NSViewController()
        sidebarVC.view = sidebarContainer
        let contentVC = NSViewController()
        contentVC.view = contentContainer
        let sidebarItem = NSSplitViewItem(sidebarWithViewController: sidebarVC)
        sidebarItem.canCollapse = false
        sidebarItem.minimumThickness = Self.sidebarWidth
        sidebarItem.maximumThickness = Self.sidebarWidth
        let contentItem = NSSplitViewItem(viewController: contentVC)
        splitViewController.splitViewItems = [sidebarItem, contentItem]
        splitViewController.splitView.dividerStyle = .thin
        contentViewController = splitViewController
    }

    private func setupSidebar() {
        let logo = setupLogo(sidebarContainer)
        setupSearchField(sidebarContainer, below: logo)
        setupQuitButton(sidebarContainer)
        setupUpgradeButton(sidebarContainer)
        setupSidebarTable(sidebarContainer)
        searchField.tabPeer = sidebarTableView
        sidebarTableView.tabPeer = searchField
    }

    private func setupContentPane() {
        rightScrollView.drawsBackground = false
        rightScrollView.hasVerticalScroller = true
        rightScrollView.hasHorizontalScroller = false
        rightScrollView.scrollerStyle = .overlay
        rightScrollView.automaticallyAdjustsContentInsets = false
        rightScrollView.contentInsets = NSEdgeInsetsZero
        rightScrollView.scrollerInsets = NSEdgeInsetsZero
        rightScrollView.translatesAutoresizingMaskIntoConstraints = false
        contentContainer.addSubview(rightScrollView)
        sectionsDocumentView.translatesAutoresizingMaskIntoConstraints = false
        rightScrollView.documentView = sectionsDocumentView
        sectionsStack.orientation = .vertical
        sectionsStack.spacing = 0
        sectionsStack.alignment = .leading
        sectionsStack.translatesAutoresizingMaskIntoConstraints = false
        sectionsDocumentView.addSubview(sectionsStack)
        installContentScrollObserver()
        // macOS anchors the traffic lights to the titlebar, even when it is hidden.
        let contentPaneIsOnTrafficLightSide = App.shared.userInterfaceLayoutDirection != windowTitlebarLayoutDirection
        let rightScrollViewTopInset = contentPaneIsOnTrafficLightSide ? Self.sidebarTopInset : 0
        let rightScrollViewTop = rightScrollView.topAnchor.constraint(equalTo: contentContainer.topAnchor, constant: rightScrollViewTopInset)
        NSLayoutConstraint.activate([
            rightScrollView.leadingAnchor.constraint(equalTo: contentContainer.leadingAnchor),
            rightScrollView.trailingAnchor.constraint(equalTo: contentContainer.trailingAnchor),
            rightScrollViewTop,
            rightScrollView.bottomAnchor.constraint(equalTo: contentContainer.bottomAnchor),
            sectionsStack.topAnchor.constraint(equalTo: sectionsDocumentView.topAnchor, constant: Self.contentTopPadding),
            sectionsStack.leadingAnchor.constraint(equalTo: sectionsDocumentView.leadingAnchor, constant: Self.contentHorizontalPadding),
            sectionsStack.trailingAnchor.constraint(equalTo: sectionsDocumentView.trailingAnchor, constant: -Self.contentTrailingPadding),
            sectionsDocumentView.widthAnchor.constraint(equalTo: rightScrollView.contentView.widthAnchor),
        ])
        sectionsStackBottomConstraint.isActive = true
    }

    private func installContentScrollObserver() {
        rightScrollView.contentView.postsBoundsChangedNotifications = true
        lastContentScrollY = rightScrollView.contentView.bounds.minY
        NotificationCenter.default.addObserver(self, selector: #selector(contentViewBoundsDidChange), name: NSView.boundsDidChangeNotification, object: rightScrollView.contentView)
    }

    private func setupLogo(_ parent: NSView) -> NSView {
        let icon = NSImageView(image: NSImage(cgImage: App.appIcon, size: Self.logoIconSize))
        icon.translatesAutoresizingMaskIntoConstraints = false
        icon.fit(Self.logoIconSize.width, Self.logoIconSize.height)
        let name = NSTextField(labelWithString: App.name)
        name.font = .systemFont(ofSize: 15, weight: .semibold)
        let logo = NSStackView(views: [icon, name])
        logo.translatesAutoresizingMaskIntoConstraints = false
        logo.spacing = 8
        logo.alignment = .centerY
        parent.addSubview(logo)
        NSLayoutConstraint.activate([
            logo.topAnchor.constraint(equalTo: parent.topAnchor, constant: Self.sidebarTopInset),
            logo.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: Self.sidebarHorizontalPadding + 2),
        ])
        return logo
    }

    private func setupSearchField(_ parent: NSView, below logo: NSView) {
        searchField.delegate = self
        searchField.applySearchStyle()
        searchField.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(searchField)
        NSLayoutConstraint.activate([
            searchField.topAnchor.constraint(equalTo: logo.bottomAnchor, constant: 12),
            searchField.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: Self.sidebarHorizontalPadding),
            searchField.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -Self.sidebarHorizontalPadding),
        ])
    }

    private func setupSidebarTable(_ parent: NSView) {
        sidebarScrollView.drawsBackground = false
        sidebarScrollView.hasVerticalScroller = true
        sidebarScrollView.hasHorizontalScroller = false
        sidebarScrollView.scrollerStyle = .overlay
        sidebarTableView.headerView = nil
        sidebarTableView.intercellSpacing = NSSize(width: 0, height: 2)
        sidebarTableView.rowHeight = 30
        sidebarTableView.backgroundColor = .clear
        sidebarTableView.focusRingType = .none
        sidebarTableView.usesAlternatingRowBackgroundColors = false
        sidebarTableView.style = .sourceList
        sidebarTableView.delegate = self
        sidebarTableView.dataSource = self
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(rawValue: "SettingsSidebarColumn"))
        column.resizingMask = .autoresizingMask
        sidebarTableView.addTableColumn(column)
        sidebarScrollView.documentView = sidebarTableView
        sidebarScrollView.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(sidebarScrollView)
        NSLayoutConstraint.activate([
            sidebarScrollView.topAnchor.constraint(equalTo: searchField.bottomAnchor, constant: 12),
            sidebarScrollView.leadingAnchor.constraint(equalTo: parent.leadingAnchor),
            sidebarScrollView.trailingAnchor.constraint(equalTo: parent.trailingAnchor),
            sidebarScrollView.bottomAnchor.constraint(equalTo: upgradeButton.topAnchor, constant: -10),
        ])
    }

    private func setupUpgradeButton(_ parent: NSView) {
        upgradeButton.target = self
        upgradeButton.action = #selector(upgradeButtonClicked)
        upgradeButton.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(upgradeButton)
        let inset = Self.sidebarHorizontalPadding
        NSLayoutConstraint.activate([
            upgradeButton.centerXAnchor.constraint(equalTo: parent.centerXAnchor),
            upgradeButton.bottomAnchor.constraint(equalTo: quitButton.topAnchor, constant: -20),
            upgradeButton.leadingAnchor.constraint(equalTo: parent.leadingAnchor, constant: inset),
            upgradeButton.trailingAnchor.constraint(equalTo: parent.trailingAnchor, constant: -inset),
        ])
    }

    @objc private func upgradeButtonClicked() {
        showUpgradeView()
    }

    private func setupQuitButton(_ parent: NSView) {
        quitButton.toolTip = quitButton.title
        quitButton.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(quitButton)
        NSLayoutConstraint.activate([
            quitButton.centerXAnchor.constraint(equalTo: parent.centerXAnchor),
            quitButton.bottomAnchor.constraint(equalTo: parent.bottomAnchor, constant: -10),
            quitButton.widthAnchor.constraint(lessThanOrEqualTo: parent.widthAnchor, constant: -Self.sidebarHorizontalPadding * 2),
        ])
    }

    private static func makeQuitButton() -> NSButton {
        let button = NSButton(title: App.quitTitle, target: nil, action: #selector(NSApplication.terminate(_:)))
        button.bezelStyle = .rounded
        return button
    }

    private func addSection(_ pane: SettingsPane) {
        let definition = pane.definition
        let (built, builder) = SettingsSearchIndex.indexed { () -> (title: LightLabel, view: NSView) in
            let sectionTitle = TableGroupView.makeText(definition.title, bold: true)
            sectionTitle.font = NSFont.systemFont(ofSize: 15, weight: .medium)
            sectionTitle.lineBreakMode = .byWordWrapping
            sectionTitle.maximumNumberOfLines = 0
            sectionTitle.alignment = App.shared.userInterfaceLayoutDirection == .rightToLeft ? .right : .left
            let view = definition.build(self)
            return (sectionTitle, view)
        }
        let (sectionTitle, sectionView) = built
        let container = NSView()
        let spacer = NSView()
        container.addSubview(sectionTitle)
        container.addSubview(sectionView)
        container.addSubview(spacer)
        sectionTitle.translatesAutoresizingMaskIntoConstraints = false
        sectionView.translatesAutoresizingMaskIntoConstraints = false
        spacer.translatesAutoresizingMaskIntoConstraints = false
        container.translatesAutoresizingMaskIntoConstraints = false
        let titleTopConstraint = sectionTitle.topAnchor.constraint(equalTo: container.topAnchor)
        let interSectionSpacingConstraint = spacer.topAnchor.constraint(equalTo: sectionView.bottomAnchor, constant: Self.sectionInterSectionSpacing)
        let spacerHeightConstraint = spacer.heightAnchor.constraint(equalToConstant: Self.sectionBottomSpacing)
        NSLayoutConstraint.activate([
            titleTopConstraint,
            sectionTitle.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.sectionContentHorizontalMargin + TableGroupView.padding),
            sectionTitle.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            sectionView.topAnchor.constraint(equalTo: sectionTitle.bottomAnchor, constant: Self.sectionTitleSpacing),
            sectionView.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.sectionContentHorizontalMargin),
            sectionView.trailingAnchor.constraint(lessThanOrEqualTo: container.trailingAnchor, constant: -Self.sectionContentHorizontalMargin),
            interSectionSpacingConstraint,
            spacer.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            spacer.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            spacer.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            spacerHeightConstraint,
        ])
        sectionsStack.addArrangedSubview(container)
        container.widthAnchor.constraint(equalTo: sectionsStack.widthAnchor).isActive = true
        Self.index(sectionView, in: builder, skipSidebarRows: definition.indexRows != nil)
        sections.append(SettingsSection(id: pane, icon: NSImage.fromSymbol(definition.symbol, pointSize: 18),
            container: container, anchor: sectionTitle, search: builder.content,
            interSectionSpacingConstraint: interSectionSpacingConstraint, bottomSpacingConstraint: spacerHeightConstraint,
            titleTopConstraint: titleTopConstraint))
    }

    func refreshSectionSearchContent(_ id: SettingsPane) {
        guard let register = id.definition.indexRows, let section = sections.first(where: { $0.id == id }) else { return }
        let (_, builder) = SettingsSearchIndex.indexed { register() }
        section.search.setDynamic(strings: builder.strings, targets: builder.targets)
        let query = SettingsSearch.Query(searchField.stringValue)
        if !query.isEmpty { applySearch(query) }
    }

    private func updateVisibleSectionsSpacing() {
        visibleSections.enumerated().forEach { index, section in
            let isFirst = index == 0
            let isLast = index == visibleSections.count - 1
            section.titleTopConstraint.constant = isFirst ? Self.topSectionTitlePadding : 0
            section.interSectionSpacingConstraint.constant = isLast ? 0 : Self.sectionInterSectionSpacing
            section.bottomSpacingConstraint.constant = isLast ? 0 : Self.sectionBottomSpacing
        }
    }

    static func sheetSearchContent(in root: NSView?) -> SettingsSectionSearchContent {
        let builder = SettingsSearchIndex.Builder()
        if let root { index(root, in: builder, skipSidebarRows: false) }
        return builder.content
    }

    private static func index(_ root: NSView, in builder: SettingsSearchIndex.Builder, skipSidebarRows: Bool) {
        if skipSidebarRows, root is SidebarListRow { return }
        switch root {
        case is ProBadgeView:
            builder.add(ProBadgeView.proLabel)
            return
        case let label as LightLabel:
            builder.register(label, SettingsSearchHighlight.highlightTarget(label))
        case let text as NSTextField:
            builder.register(text, SettingsSearchHighlight.highlightTarget(text))
        case let popup as NSPopUpButton:
            builder.register(popup, highlightTarget(popup))
        case let button as NSButton:
            builder.add(button.title)
        case let segments as NSSegmentedControl:
            builder.register(segments, highlightTarget(segments))
        case let info as ClickHoverImageView:
            builder.register(info, highlightTarget(info))
        case let text as NSTextView:
            builder.add(text.string)
        default: break
        }
        for view in root.subviews { index(view, in: builder, skipSidebarRows: skipSidebarRows) }
    }

    static func highlightTarget(_ popUpButton: NSPopUpButton) -> SettingsSearchHighlightTarget? {
        controlHighlightTarget(popUpButton) {
            SettingsWindow.searchStrings(popUpButton)
        }
    }

    func sheetButton(_ kind: SettingsSheet) -> NSButton {
        let link = link(kind)
        let button = link.makeButton()
        SettingsSearchIndex.registerTarget(for: button, Self.controlTarget(button) { query in
            link.terms.contains { !query.ranges(in: $0).isEmpty } || link.loaded?.search.matches(query) == true
        })
        return button
    }

    static func highlightTarget(_ segmentedControl: NSSegmentedControl, keywords: [[String]] = []) -> SettingsSearchHighlightTarget? {
        let segmentLabels = (0..<segmentedControl.segmentCount).map {
            SettingsWindow.trimmedText(segmentedControl.label(forSegment: $0) ?? "")
        }
        if segmentLabels.allSatisfy(\.isEmpty) { return nil }
        var matchingSegmentIndexes = [Int]()
        return SettingsSearchHighlightTarget({ query in
            matchingSegmentIndexes = []
            segmentLabels.enumerated().forEach { index, label in
                if !label.isEmpty, !query.ranges(in: label).isEmpty {
                    matchingSegmentIndexes.append(index)
                    return
                }
                if keywords.indices.contains(index), keywords[index].contains(where: { !query.ranges(in: $0).isEmpty }) {
                    matchingSegmentIndexes.append(index)
                }
            }
            if matchingSegmentIndexes.isEmpty { return [] }
            return [0..<1]
        }, { _ in
            SettingsWindow.applySegmentedControlHighlight(to: segmentedControl, segmentIndexes: matchingSegmentIndexes)
        }, {
            SettingsWindow.clearSegmentedControlHighlight(from: segmentedControl)
        })
    }

    static func highlightTarget(_ infoButton: ClickHoverImageView) -> SettingsSearchHighlightTarget? {
        controlHighlightTarget(infoButton) {
            SettingsWindow.searchStrings(infoButton)
        }
    }

    private static func controlHighlightTarget(_ control: NSView, _ strings: @escaping () -> [String]) -> SettingsSearchHighlightTarget? {
        guard !strings().isEmpty else { return nil }
        return controlTarget(control) { query in strings().contains { !query.ranges(in: $0).isEmpty } }
    }

    private static func controlTarget(_ control: NSView, _ matches: @escaping (SettingsSearch.Query) -> Bool) -> SettingsSearchHighlightTarget {
        SettingsSearchHighlightTarget(matches, { applyControlHighlight(to: control) }, { clearControlHighlight(from: control) })
    }

    private static func clearControlHighlight(from view: NSView) {
        view.layer?.sublayers?.filter { $0.name == controlHighlightLayerName }.forEach { $0.removeFromSuperlayer() }
    }

    private static func clearSegmentedControlHighlight(from view: NSView) {
        view.layer?.sublayers?.filter { $0.name == segmentedControlHighlightLayerName }.forEach { $0.removeFromSuperlayer() }
    }

    private static func applySegmentedControlHighlight(to control: NSSegmentedControl, segmentIndexes: [Int]) {
        clearSegmentedControlHighlight(from: control)
        control.layoutSubtreeIfNeeded()
        guard !segmentIndexes.isEmpty else { return }
        control.wantsLayer = true
        let segmentRects = segmentedControlSegmentRects(control)
        segmentIndexes.forEach {
            guard segmentRects.indices.contains($0) else { return }
            let rect = segmentRects[$0].insetBy(dx: 0, dy: 1)
            guard rect.width > 0, rect.height > 0 else { return }
            let layer = noAnimation { CAShapeLayer() }
            layer.name = segmentedControlHighlightLayerName
            layer.fillColor = Appearance.searchMatchHighlightColor.cgColor
            let cornerRadius = min(max(rect.height * 0.3, 4), 7)
            layer.path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
            control.layer?.insertSublayer(layer, at: 0)
        }
    }

    private static func segmentedControlSegmentRects(_ control: NSSegmentedControl) -> [CGRect] {
        let segmentCount = control.segmentCount
        if segmentCount <= 0 { return [] }
        let widths = (0..<segmentCount).map { max(control.width(forSegment: $0), 0) }
        let explicitWidthTotal = widths.reduce(0) {
            $0 + ($1 > 0 ? $1 : 0)
        }
        let autoSegmentCount = widths.filter { $0 == 0 }.count
        let autoSegmentWidth = autoSegmentCount > 0 ? max(control.bounds.width - explicitWidthTotal, 0) / CGFloat(autoSegmentCount) : 0
        var currentX = control.bounds.minX
        return widths.enumerated().map { index, width in
            let resolvedWidth = width > 0 ? width : autoSegmentWidth
            let isLastSegment = index == segmentCount - 1
            let segmentWidth = isLastSegment ? max(control.bounds.maxX - currentX, 0) : resolvedWidth
            defer { currentX += segmentWidth }
            return CGRect(x: currentX, y: control.bounds.minY, width: segmentWidth, height: control.bounds.height)
        }
    }

    private static func applyControlHighlight(to view: NSView) {
        clearControlHighlight(from: view)
        view.layoutSubtreeIfNeeded()
        guard view.bounds.width > 0, view.bounds.height > 0 else { return }
        view.wantsLayer = true
        let layer = noAnimation { CAShapeLayer() }
        layer.name = controlHighlightLayerName
        layer.fillColor = Appearance.searchMatchHighlightColor.cgColor
        let rect = view.bounds.insetBy(dx: -controlHighlightInset, dy: -controlHighlightInset)
        let cornerRadius = min(max(rect.height * 0.35, controlHighlightMinCornerRadius), controlHighlightMaxCornerRadius)
        layer.path = CGPath(roundedRect: rect, cornerWidth: cornerRadius, cornerHeight: cornerRadius, transform: nil)
        view.layer?.insertSublayer(layer, at: 0)
    }

    private static func appendTrimmed(_ text: String, _ values: inout [String]) {
        let value = trimmedText(text)
        if !value.isEmpty {
            values.append(value)
        }
    }

    private static func trimmedText(_ text: String) -> String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func searchStrings(_ popUpButton: NSPopUpButton) -> [String] {
        var values = [String]()
        appendTrimmed(popUpButton.title, &values)
        popUpButton.itemTitles.forEach {
            appendTrimmed($0, &values)
        }
        return Array(Set(values))
    }

    private static func searchStrings(_ infoButton: ClickHoverImageView) -> [String] {
        var values = [String]()
        infoButton.searchableStrings.forEach {
            appendTrimmed($0, &values)
        }
        return Array(Set(values))
    }

    func link(_ kind: SettingsSheet) -> SettingsSheetLink<SheetWindow> {
        if let link = sheetLinks[kind] { return link }
        let definition = kind.definition
        let link = SettingsSheetLink(title: definition.title, terms: definition.terms, build: definition.build) { [weak self] sheet in
            guard let self, SettingsWindow.shared === self, sheet.sheetParent == nil, attachedSheet == nil else { return }
            beginSheetWithSearchHighlight(sheet)
        }
        sheetLinks[kind] = link
        return link
    }

    private func refreshControlsFromSettings() {
        GeneralTab.refreshControlsFromPreferences()
    }

    private func beginSheetWithSearchHighlight(_ sheet: SheetWindow) {
        #if DEBUG
        if Preferences.qaPristine { sheet.animationBehavior = .none }
        QaSheetAnimation.disable(on: sheet)
        #endif
        sheet.contentView?.layoutSubtreeIfNeeded()
        beginSheet(sheet) { [weak sheet] _ in
            sheet?.search.clearHighlights()
        }
        sheet.search.highlightMatches(.init(searchField.stringValue))
    }

    private func applySearchToVisibleSheets(_ query: SettingsSearch.Query) {
        for case let sheet as SheetWindow in sheets { sheet.search.highlightMatches(query) }
    }

    // periphery:ignore:parameters notification - NotificationCenter selector signature
    @objc private func contentViewBoundsDidChange(_ notification: Notification) {
        guard page != .upgrade else { return }
        let currentY = rightScrollView.contentView.bounds.minY
        if isProgrammaticScrollInProgress {
            lastContentScrollY = currentY
            return
        }
        updateSectionSelectionTriggerRatio(currentY)
        guard let section = sectionAtCurrentScrollPosition(sectionSelectionTriggerRatio) else { return }
        guard page != .section(section.id) else { return }
        selectSection(section, scroll: false)
    }

    private func updateSectionSelectionTriggerRatio(_ currentY: CGFloat) {
        defer { lastContentScrollY = currentY }
        guard let lastContentScrollY else { return }
        let deltaY = currentY - lastContentScrollY
        if deltaY > Self.sectionSelectionDirectionDeltaThreshold {
            sectionSelectionTriggerRatio = Self.sectionSelectionTriggerRatioWhenScrollingDown
            return
        }
        if deltaY < -Self.sectionSelectionDirectionDeltaThreshold {
            sectionSelectionTriggerRatio = Self.sectionSelectionTriggerRatioWhenScrollingUp
        }
    }

    private func sectionAtCurrentScrollPosition(_ triggerRatio: CGFloat) -> SettingsSection? {
        guard let first = visibleSections.first else { return nil }
        let visibleBounds = rightScrollView.contentView.bounds
        let sectionTopY = visibleBounds.minY + visibleBounds.height * triggerRatio
        return visibleSections.last {
            $0.anchor.convert($0.anchor.bounds, to: sectionsDocumentView).minY <= sectionTopY
        } ?? first
    }

    func navigateToSection(_ pane: SettingsPane) {
        if let section = visibleSections.first(where: { $0.id == pane }) {
            selectSection(section, scroll: true)
        } else {
            searchField.stringValue = ""
            applySearch(.init(""), destination: .section(pane))
        }
    }

    func preserveScrollPosition(during changes: () -> Void) {
        sectionsDocumentView.layoutSubtreeIfNeeded()
        let oldHeight = sectionsDocumentView.frame.height
        let oldY = rightScrollView.contentView.bounds.origin.y
        changes()
        sectionsDocumentView.layoutSubtreeIfNeeded()
        let delta = sectionsDocumentView.frame.height - oldHeight
        if oldY > 0 && delta != 0 {
            rightScrollView.contentView.scroll(to: NSPoint(x: 0, y: max(oldY + delta, 0)))
            rightScrollView.reflectScrolledClipView(rightScrollView.contentView)
        }
    }

    func showUpgradeView() {
        guard page != .upgrade else { return }
        page = .upgrade
        sidebarTableView.deselectAll(nil)
        sectionsStackBottomConstraint.isActive = false
        sectionsStack.isHidden = true
        if upgrade == nil {
            let view = UpgradeTab.initTab()
            view.translatesAutoresizingMaskIntoConstraints = false
            sectionsDocumentView.addSubview(view)
            let bottomConstraint = view.bottomAnchor.constraint(equalTo: sectionsDocumentView.bottomAnchor, constant: -Self.contentBottomPadding)
            NSLayoutConstraint.activate([
                view.topAnchor.constraint(equalTo: sectionsDocumentView.topAnchor, constant: Self.contentTopPadding + Self.topSectionTitlePadding),
                view.leadingAnchor.constraint(equalTo: sectionsDocumentView.leadingAnchor, constant: Self.contentHorizontalPadding + Self.sectionContentHorizontalMargin),
                view.trailingAnchor.constraint(lessThanOrEqualTo: sectionsDocumentView.trailingAnchor, constant: -(Self.contentTrailingPadding + Self.sectionContentHorizontalMargin)),
                bottomConstraint,
            ])
            upgrade = (view, bottomConstraint)
        } else {
            UpgradeTab.refreshStatus()
        }
        upgrade?.bottom.isActive = true
        upgrade?.view.isHidden = false
        isProgrammaticScrollInProgress = true
        defer { isProgrammaticScrollInProgress = false }
        rightScrollView.contentView.scroll(to: .zero)
        rightScrollView.reflectScrolledClipView(rightScrollView.contentView)
        lastContentScrollY = 0
    }

    private func showSections(_ next: SettingsPage) {
        let replacingUpgrade = page == .upgrade
        page = next
        guard replacingUpgrade else { return }
        upgrade?.bottom.isActive = false
        upgrade?.view.isHidden = true
        sectionsStack.isHidden = false
        sectionsStackBottomConstraint.isActive = true
    }

    func refreshUpgradeButton() {
        upgradeButton.refreshTitle()
    }

    private func selectSection(_ section: SettingsSection, scroll: Bool, selectInSidebar: Bool = true) {
        showSections(.section(section.id))
        if selectInSidebar, let row = visibleSections.firstIndex(where: { $0.id == section.id }), sidebarTableView.selectedRow != row {
            sidebarTableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        guard scroll else { return }
        scrollToSection(section)
    }

    private func scrollToSection(_ section: SettingsSection) {
        guard isVisible else { return }
        sectionsDocumentView.layoutSubtreeIfNeeded()
        let anchorFrame = section.anchor.convert(section.anchor.bounds, to: sectionsDocumentView)
        let targetY = max(anchorFrame.minY - Self.sectionScrollTopPadding, 0)
        isProgrammaticScrollInProgress = true
        defer { isProgrammaticScrollInProgress = false }
        rightScrollView.contentView.scroll(to: NSPoint(x: 0, y: targetY))
        rightScrollView.reflectScrolledClipView(rightScrollView.contentView)
        lastContentScrollY = targetY
    }

    private func applySearch(_ query: SettingsSearch.Query, destination: SettingsPage? = nil) {
        let preferred = destination ?? page
        Popover.shared.updateSearchContext(query)
        visibleSections = sections.filter { section in
            if section.container.isHidden {
                guard section.search.matches(query) else { return false }
                section.container.isHidden = false
            }
            let matches = section.search.highlightMatches(query)
            section.container.isHidden = !matches
            return matches
        }
        applySearchToVisibleSheets(query)
        updateVisibleSectionsSpacing()
        sidebarTableView.reloadData()
        guard let row = preferred.selectedRow(in: visibleSections.map(\.id)) else {
            showSections(.noResults)
            sidebarTableView.deselectAll(nil)
            return
        }
        selectSection(visibleSections[row], scroll: true)
    }

    override func close() {
        hasPlayedShine = false
        hideAppIfLastWindowIsClosed()
        super.close()
    }

#if DEBUG
    func qaCloseWithoutHidingApp() {
        hasPlayedShine = false
        super.close()
    }
#endif
}

extension SettingsWindow: NSWindowDelegate {
    func windowWillStartLiveResize(_ notification: Notification) {
        liveResizeOriginX = frame.origin.x
    }

    func windowDidResize(_ notification: Notification) {
        guard inLiveResize, let liveResizeOriginX else { return }
        guard abs(frame.origin.x - liveResizeOriginX) > 0 else { return }
        setFrameOrigin(NSPoint(x: liveResizeOriginX, y: frame.origin.y))
    }

    func windowDidEndLiveResize(_ notification: Notification) {
        liveResizeOriginX = nil
    }

    func windowDidBecomeKey(_ notification: Notification) {
        LicenseManager.shared.refreshState()
        if page == .upgrade {
            UpgradeTab.refreshStatus()
        }
        guard !hasPlayedShine else { return }
        hasPlayedShine = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in
            self?.upgradeButton.playShineAnimation()
        }
    }

    func windowWillClose(_ notification: Notification) {
        // Releasing AppKit's view tree inside the close callback can re-enter layout and crash in objc_release.
        DispatchQueue.main.async { [weak self] in
            guard let self, SettingsWindow.shared === self, !isVisible, !isMiniaturized else { return }
            Self.releaseContent()
        }
    }

    private static func releaseContent() {
        Popover.shared.updateSearchContext(nil)
        AppearanceTab.cleanup()
        ControlsTab.cleanup()
        GeneralTab.cleanup()
        ExceptionsTab.cleanup()
        UpgradeTab.cleanup()
        shared = nil
    }
}

extension SettingsWindow: NSSearchFieldDelegate {
    func controlTextDidChange(_ notification: Notification) {
        applySearch(.init(searchField.stringValue))
    }
}

extension SettingsWindow: NSTableViewDataSource, NSTableViewDelegate {
    func numberOfRows(in tableView: NSTableView) -> Int {
        visibleSections.count
    }

    func tableView(_ tableView: NSTableView, heightOfRow row: Int) -> CGFloat {
        30
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        guard visibleSections.indices.contains(row) else { return nil }
        let section = visibleSections[row]
        let cell = tableView.makeView(withIdentifier: SettingsSidebarCellView.identifier, owner: self) as? SettingsSidebarCellView ?? {
            let view = SettingsSidebarCellView()
            view.identifier = SettingsSidebarCellView.identifier
            return view
        }()
        cell.configure(section)
        return cell
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        let row = sidebarTableView.selectedRow
        guard row >= 0, row < visibleSections.count else { return }
        let section = visibleSections[row]
        if page == .section(section.id) { return }
        selectSection(section, scroll: true, selectInSidebar: false)
    }
}

#if DEBUG
extension SettingsWindow {
    func qaShow(_ id: String?) {
        if !searchField.stringValue.isEmpty {
            searchField.stringValue = ""
            applySearch(.init(""))
        }
        setContentSize(NSSize(width: contentRect(forFrameRect: frame).width, height: Self.defaultWindowHeight))
        if let id, let pane = SettingsPane(rawValue: id) { navigateToSection(pane) }
        else { showUpgradeView() }
        qaHideScrollers()
    }

    func qaHideScrollers() {
        sidebarScrollView.verticalScroller?.alphaValue = 0
        rightScrollView.verticalScroller?.alphaValue = 0
    }

    static func qaDiscard() {
        guard let window = shared else { return }
        if let sheet = window.attachedSheet {
            sheet.animationBehavior = .none
            QaSheetAnimation.disable(on: sheet)
            window.endSheet(sheet)
            sheet.orderOut(nil)
        }
        window.delegate = nil
        window.qaCloseWithoutHidingApp()
        releaseContent()
    }

    func qaPager(_ id: String?) -> QaSurfaces.Pager {
        sectionsDocumentView.layoutSubtreeIfNeeded()
        let height = sectionsDocumentView.frame.height
        guard let id, let i = visibleSections.firstIndex(where: { $0.id.rawValue == id }) else {
            return QaSurfaces.Pager(scrollView: rightScrollView, top: 0, bottom: height)
        }
        let bottom = i + 1 < visibleSections.count ? qaScrollTarget(visibleSections[i + 1]) : height
        return QaSurfaces.Pager(scrollView: rightScrollView, top: qaScrollTarget(visibleSections[i]), bottom: bottom)
    }

    private func qaScrollTarget(_ section: SettingsSection) -> CGFloat {
        max(section.anchor.convert(section.anchor.bounds, to: sectionsDocumentView).minY - Self.sectionScrollTopPadding, 0)
    }
}
#endif
