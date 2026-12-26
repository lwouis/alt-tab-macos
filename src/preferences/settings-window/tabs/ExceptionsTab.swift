import Cocoa
import UniformTypeIdentifiers

class ExceptionsTab {
    private static let sidebarWidth = CGFloat(280)
    private static let rowHeight = CGFloat(56)
    private static let iconSize = CGFloat(40)
    private static let minContainerHeight = CGFloat(470)
    private static let sidebarHorizontalPadding = TableGroupView.padding
    private static let editorTopBottomPadding = TableGroupView.padding
    private static let editorHorizontalPadding = TableGroupView.padding
    private static var editorWidth: CGFloat { SettingsWindow.contentWidth - sidebarWidth - 1 }

    private static var list = ExceptionList<AppDisplayInfo>([])
    private static var items: [ExceptionEntry] { list.entries }
    private static var selectedIndex: Int? { list.selected?.index }
    private static var rowsStack: NSStackView?
    private static var rows: [SidebarListRow] = []
    private static var rowsScrollView: NSScrollView?
    private static var rowsScrollObserver: NSObjectProtocol?
    private static var sidebarSection: SidebarListContainer?
    private static var editorView: ExceptionEditorView?
    private static var countButtons: NSSegmentedControl?
    private static var searchContentRefreshScheduled = false

    static func initTab() -> NSView {
        list = ExceptionList(Preferences.exceptions)
        let editor = ExceptionEditorView()
        editorView = editor
        let view = makeContainer(editor)
        refreshSidebarRows()
        refreshSelection()
        refreshCountButtons()
        return view
    }

    static func cleanup() {
        NotificationCenter.default.removeObserver(&rowsScrollObserver)
        list = ExceptionList([])
        rows.removeAll()
        editorView?.clear()
        searchContentRefreshScheduled = false
        rowsStack = nil
        rowsScrollView = nil
        sidebarSection = nil
        editorView = nil
        countButtons = nil
    }

    private static func makeContainer(_ editor: ExceptionEditorView) -> NSView {
        let container = makeSidebarEditorContainer(sidebar: makeSidebar(), editor: makeEditorPane(editor), minHeight: minContainerHeight)
        return TableGroupSetView(originalViews: [container], padding: 0, bottomPadding: 0)
    }

    private static func makeSidebar() -> NSView {
        let sidebar = NSView()
        sidebar.translatesAutoresizingMaskIntoConstraints = false
        sidebar.widthAnchor.constraint(equalToConstant: sidebarWidth).isActive = true

        let listContainer = NSView()
        listContainer.translatesAutoresizingMaskIntoConstraints = false

        let section = SidebarListContainer()
        sidebarSection = section
        section.onArrowKey = { direction in
            guard let selectedIndex else { return }
            let next: Int
            switch direction {
            case .up: next = max(0, selectedIndex - 1)
            case .down: next = min(items.count - 1, selectedIndex + 1)
            }
            if next != selectedIndex {
                selectIndex(next)
            }
        }
        let list = makeSidebarRowsList()
        let rows = list.rows
        let scrollView = list.scrollView
        rowsStack = rows
        rowsScrollView = scrollView
        rowsScrollObserver = observeSidebarListScroll(scrollView, replacing: rowsScrollObserver) { syncHoverState() }

        section.addSubview(scrollView)
        listContainer.addSubview(section)

        let buttons = makeAddRemoveButtons()
        listContainer.addSubview(buttons)

        sidebar.addSubview(listContainer)
        NSLayoutConstraint.activate([
            listContainer.topAnchor.constraint(equalTo: sidebar.topAnchor),
            listContainer.leadingAnchor.constraint(equalTo: sidebar.leadingAnchor),
            listContainer.trailingAnchor.constraint(equalTo: sidebar.trailingAnchor),
            listContainer.bottomAnchor.constraint(equalTo: sidebar.bottomAnchor),
            section.topAnchor.constraint(equalTo: listContainer.topAnchor, constant: TableGroupView.padding),
            section.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: sidebarHorizontalPadding),
            section.trailingAnchor.constraint(equalTo: listContainer.trailingAnchor, constant: -sidebarHorizontalPadding),
            section.bottomAnchor.constraint(equalTo: buttons.topAnchor, constant: -TableGroupView.padding),
            scrollView.topAnchor.constraint(equalTo: section.topAnchor),
            scrollView.leadingAnchor.constraint(equalTo: section.leadingAnchor),
            scrollView.trailingAnchor.constraint(equalTo: section.trailingAnchor),
            scrollView.bottomAnchor.constraint(equalTo: section.bottomAnchor),
            buttons.leadingAnchor.constraint(equalTo: listContainer.leadingAnchor, constant: sidebarHorizontalPadding),
            buttons.trailingAnchor.constraint(lessThanOrEqualTo: listContainer.trailingAnchor, constant: -sidebarHorizontalPadding),
            buttons.bottomAnchor.constraint(equalTo: listContainer.bottomAnchor, constant: -TableGroupView.padding),
        ])
        return sidebar
    }

    private static func makeEditorPane(_ editorView: ExceptionEditorView) -> NSView {
        let pane = NSView()
        pane.translatesAutoresizingMaskIntoConstraints = false
        pane.widthAnchor.constraint(equalToConstant: editorWidth).isActive = true
        pane.addSubview(editorView)
        NSLayoutConstraint.activate([
            editorView.topAnchor.constraint(equalTo: pane.topAnchor, constant: editorTopBottomPadding),
            editorView.leadingAnchor.constraint(equalTo: pane.leadingAnchor),
            editorView.trailingAnchor.constraint(equalTo: pane.trailingAnchor, constant: -editorHorizontalPadding),
            editorView.bottomAnchor.constraint(lessThanOrEqualTo: pane.bottomAnchor, constant: -editorTopBottomPadding),
        ])
        return pane
    }

    private static func makeAddRemoveButtons() -> NSView {
        let plus = NSImage.fromSymbol(.plus, pointSize: 11)
        let minus = NSImage.fromSymbol(.minus, pointSize: 11)
        let segments = NSSegmentedControl(images: [plus, minus], trackingMode: .momentary, target: self, action: #selector(countButtonClicked(_:)))
        segments.translatesAutoresizingMaskIntoConstraints = false
        segments.segmentStyle = .rounded
        segments.setWidth(28, forSegment: 0)
        segments.setWidth(28, forSegment: 1)
        countButtons = segments
        let row = NSStackView(views: [segments])
        row.orientation = .horizontal
        row.alignment = .leading
        row.translatesAutoresizingMaskIntoConstraints = false
        return row
    }

    @objc private static func countButtonClicked(_ sender: NSSegmentedControl) {
        let segment = sender.selectedSegment
        sender.selectedSegment = -1
        if segment == 0 {
            showAddMenu(near: sender)
        } else if segment == 1 {
            removeSelected()
        }
    }

    private static func showAddMenu(near sender: NSSegmentedControl) {
        let menu = NSMenu()
        let runningAppsItem = NSMenuItem(title: NSLocalizedString("Add a running app", comment: ""), action: nil, keyEquivalent: "")
        runningAppsItem.submenu = buildRunningAppsSubmenu()
        menu.addItem(runningAppsItem)
        let diskItem = NSMenuItem(title: NSLocalizedString("Add an app from disk", comment: ""), action: #selector(addFromDisk(_:)), keyEquivalent: "")
        diskItem.target = self
        menu.addItem(diskItem)
        menu.popUp(positioning: nil, at: NSPoint(x: 0, y: sender.bounds.height + 2), in: sender)
    }

    // periphery:ignore:parameters sender - NSMenuItem target/action signature
    @objc private static func addFromDisk(_ sender: NSMenuItem) {
        guard let window = SettingsWindow.shared else { return }
        let dialog = NSOpenPanel()
        dialog.allowsMultipleSelection = false
        dialog.allowedContentTypes = [.application]
        dialog.canChooseDirectories = false
        dialog.beginSheetModal(for: window) { [weak list] in
            if list === Self.list, $0 == .OK, let url = dialog.url, let bundleId = Bundle(url: url)?.bundleIdentifier {
                addException(bundleId)
            }
        }
    }

    private static func buildRunningAppsSubmenu() -> NSMenu {
        let submenu = NSMenu()
        runningAppsForMenu().forEach { submenu.addItem(makeRunningAppItem($0.app, $0.bundleId)) }
        return submenu
    }

    private static func runningAppsForMenu() -> [(app: NSRunningApplication, bundleId: String)] {
        let existingIds = Set(items.map { $0.bundleIdentifier })
        var appsByBundleId = [String: NSRunningApplication]()
        runningAppCandidates().forEach {
            guard let bundleId = $0.bundleIdentifier, !existingIds.contains(bundleId), appsByBundleId[bundleId] == nil else { return }
            appsByBundleId[bundleId] = $0
        }
        return appsByBundleId.map { ($0.value, $0.key) }.sorted { appMenuTitle($0.app).localizedStandardCompare(appMenuTitle($1.app)) == .orderedAscending }
    }

    private static func runningAppCandidates() -> [NSRunningApplication] {
        Windows.list.map { $0.application.runningApplication } + NSWorkspace.shared.runningApplications.filter { $0.activationPolicy == .regular }
    }

    private static func makeRunningAppItem(_ app: NSRunningApplication, _ bundleId: String) -> NSMenuItem {
        let item = NSMenuItem(title: appMenuTitle(app), action: #selector(addRunningApp(_:)), keyEquivalent: "")
        if let path = app.bundleURL?.path {
            let icon = NSWorkspace.shared.icon(forFile: path)
            icon.size = NSSize(width: 16, height: 16)
            item.image = icon
        }
        item.representedObject = bundleId
        item.target = self
        return item
    }

    private static func appMenuTitle(_ app: NSRunningApplication) -> String {
        app.localizedName ?? app.bundleIdentifier ?? ""
    }

    @objc private static func addRunningApp(_ sender: NSMenuItem) {
        guard let bundleId = sender.representedObject as? String else { return }
        addException(bundleId)
    }

    private static func addException(_ bundleId: String) {
        guard !bundleId.isEmpty else { return }
        if list.add(bundleId) {
            savePreferences()
            refreshSidebarRows()
        }
        refreshSelection()
        refreshCountButtons()
    }

    private static func removeSelected() {
        guard list.removeSelected() else { return }
        savePreferences()
        refreshSidebarRows()
        refreshSelection()
        refreshCountButtons()
    }

    private static func savePreferences() {
        Preferences.setExceptions(items)
    }

    static func registerSidebarRowsSearchContent() {
        rows.forEach { $0.registerSearchContent() }
    }

    private static func scheduleSearchContentRefresh() {
        guard !searchContentRefreshScheduled else { return }
        searchContentRefreshScheduled = true
        DispatchQueue.main.async { [weak list] in
            guard list === Self.list else { return }
            searchContentRefreshScheduled = false
            SettingsWindow.shared?.refreshSectionSearchContent(.exceptions)
        }
    }

    private static func refreshSidebarRows() {
        guard let rowsStack else { return }
        setHoveredRow(nil)
        rowsStack.arrangedSubviews.forEach {
            rowsStack.removeArrangedSubview($0)
            $0.removeFromSuperview()
        }
        rows.removeAll(keepingCapacity: true)
        for index in 0..<items.count {
            let row = SidebarListRow()
            applyContent(row, index: index)
            row.setSelected(index == selectedIndex)
            row.onClick = { [weak row] _, _ in
                guard let row else { return }
                if let i = ExceptionsTab.rows.firstIndex(where: { $0 === row }) {
                    ExceptionsTab.selectIndex(i)
                }
                if let section = ExceptionsTab.sidebarSection {
                    section.window?.makeFirstResponder(section)
                }
            }
            row.onMouseEntered = { [weak row] _, _ in setHoveredRow(row) }
            row.onMouseExited = { _, _ in setHoveredRow(nil) }
            rowsStack.addArrangedSubview(row)
            row.widthAnchor.constraint(equalTo: rowsStack.widthAnchor).isActive = true
            row.heightAnchor.constraint(equalToConstant: rowHeight).isActive = true
            rows.append(row)
            if index < items.count - 1 {
                let separator = sidebarSeparatorView()
                rowsStack.addArrangedSubview(separator)
                separator.leadingAnchor.constraint(equalTo: rowsStack.leadingAnchor, constant: TableGroupView.padding).isActive = true
                separator.trailingAnchor.constraint(equalTo: rowsStack.trailingAnchor, constant: -TableGroupView.padding).isActive = true
                separator.heightAnchor.constraint(equalToConstant: TableGroupView.borderWidth).isActive = true
            }
        }
        syncHoverState()
        scheduleSearchContentRefresh()
    }

    private static func applyContent(_ row: SidebarListRow, index: Int) {
        let entry = items[index]
        let app = displayInfo(for: entry)
        row.setIcon(app.icon, size: iconSize)
        row.setContent(app.name, summaryString(for: entry))
        if selectedIndex == index { editorView?.display(app) }
        scheduleSearchContentRefresh()
        guard let id = list.requestDisplay(at: index) else { return }
        DispatchQueue.global(qos: .userInitiated).async { [weak list] in
            let info = AppDisplayInfo.resolve(bundleId: id)
            DispatchQueue.main.async {
                guard let list, list === Self.list else { return }
                for index in list.finishDisplay(info, for: id) where rows.indices.contains(index) {
                    applyContent(rows[index], index: index)
                }
            }
        }
    }

    private static func displayInfo(for entry: ExceptionEntry) -> AppDisplayInfo {
        list.display(for: entry.bundleIdentifier) ?? AppDisplayInfo(name: entry.bundleIdentifier, icon: AppDisplayInfo.genericIcon)
    }

    private static func selectIndex(_ index: Int) {
        guard list.select(index) else { return }
        refreshSelection()
        refreshCountButtons()
        if rows.indices.contains(index) { rows[index].scrollToVisible(rows[index].bounds) }
    }

    private static func refreshSelection() {
        rows.enumerated().forEach { $1.setSelected($0 == selectedIndex) }
        guard let editorView else { return }
        guard let selection = list.selected else { editorView.clear(); return }
        let entry = items[selection.index]
        editorView.display(displayInfo(for: entry))
        editorView.bind(to: entry) { updated in
            guard list.update(updated, for: selection) else { return }
            savePreferences()
            if rows.indices.contains(selection.index) { applyContent(rows[selection.index], index: selection.index) }
        }
    }

    private static func refreshCountButtons() {
        countButtons?.setEnabled(true, forSegment: 0)
        countButtons?.setEnabled(selectedIndex != nil, forSegment: 1)
    }

    private static func summaryString(for entry: ExceptionEntry) -> String {
        var parts: [String] = []
        if entry.hide != .none {
            parts.append(NSLocalizedString("Hide", comment: ""))
        }
        if entry.ignore != .none {
            parts.append(NSLocalizedString("Ignore shortcuts", comment: ""))
        }
        return parts.joined(separator: " • ")
    }

    private static func setHoveredRow(_ row: SidebarListRow?) {
        rows.forEach { $0.setHovered($0 === row) }
    }

    private static func syncHoverState() {
        guard let rowsScrollView else { return }
        setHoveredRow(sidebarListRowAtCursor(rowsScrollView))
    }
}

#if DEBUG
extension ExceptionsTab {
    static func qaClearHover() {
        setHoveredRow(nil)
    }
}
#endif

struct AppDisplayInfo {
    let name: String
    let icon: NSImage

    static let genericIcon: NSImage = NSWorkspace.shared.icon(for: .application)

    static func resolve(bundleId: String) -> AppDisplayInfo {
        guard !bundleId.isEmpty else {
            return AppDisplayInfo(name: bundleId, icon: genericIcon)
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            return fromBundle(at: url, fallbackName: bundleId)
        }
        if let running = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first,
           let path = running.bundleURL?.path {
            return AppDisplayInfo(name: running.localizedName ?? bundleId, icon: NSWorkspace.shared.icon(forFile: path))
        }
        if let running = NSWorkspace.shared.runningApplications.first(where: {
            ($0.bundleIdentifier ?? "").hasPrefix(bundleId)
        }), let path = running.bundleURL?.path {
            return AppDisplayInfo(name: bundleId, icon: NSWorkspace.shared.icon(forFile: path))
        }
        if let match = installedApps.first(where: { $0.bundleId.hasPrefix(bundleId) }) {
            return AppDisplayInfo(name: bundleId, icon: NSWorkspace.shared.icon(forFile: match.url.path))
        }
        return AppDisplayInfo(name: bundleId, icon: genericIcon)
    }

    private static func fromBundle(at url: URL, fallbackName: String) -> AppDisplayInfo {
        let icon = NSWorkspace.shared.icon(forFile: url.path)
        let bundle = Bundle(url: url)
        let name = (bundle?.localizedInfoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleDisplayName"] as? String)
            ?? (bundle?.infoDictionary?["CFBundleName"] as? String)
            ?? fallbackName
        return AppDisplayInfo(name: name, icon: icon)
    }

    private static let installedApps: [(bundleId: String, url: URL)] = {
        var apps: [(String, URL)] = []
        let dirs = ["/Applications", "/System/Applications", NSHomeDirectory() + "/Applications"]
        let fm = FileManager.default
        for dir in dirs {
            guard let enumerator = fm.enumerator(at: URL(fileURLWithPath: dir), includingPropertiesForKeys: nil, options: [.skipsHiddenFiles, .skipsPackageDescendants]) else { continue }
            while let item = enumerator.nextObject() as? URL {
                guard item.pathExtension == "app", let bundleId = Bundle(url: item)?.bundleIdentifier else { continue }
                apps.append((bundleId, item))
            }
        }
        return apps
    }()
}
