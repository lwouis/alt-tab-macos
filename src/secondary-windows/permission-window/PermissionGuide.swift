import Cocoa
import Carbon.HIToolbox

final class PermissionGuide {
    private static var active: PermissionGuide?
    private static var dismissed = Set<PermissionGuideStages.Stage>()
    private var displayedStage: PermissionGuideStages.Stage?
    private let step: PermissionFlow.Step
    private let seed: CGWindowID
    private let panel = PermissionGuidePanel()
    private var workspaceObservers = [NSObjectProtocol]()
    private var navigationMonitor: Any?
    private var layoutMonitor: Any?
    private var listFrame: CGRect?
    private var sawPaneTitle = false
    private var screenObserver: NSObjectProtocol?
    private var reading = false
    private var readAgain = false
    private var stages = PermissionGuideStages()
    private var settledActivation: DispatchWorkItem?
    private var discovery: DispatchWorkItem?
    private var discoveryAttempt = 0
    private var mainWindow: CGWindowID?
    private var watchedPID: pid_t?
    private var watchedWindows = Set<CGWindowID>()
    private var grantAlert: CGWindowID?
    private var grantTimeout: DispatchWorkItem?
    private var lastBounds: CGRect?
    private var lastWindow: CGWindowID?

    static let permissionName = NSLocalizedString("System & App Protection Override", comment: "macOS 27.3 permission pane")
    static let overrideButton = systemLabel("ACCESSIBILITY_ADD_BYPASS", NSLocalizedString("Override System Protections", comment: "macOS 27.3 permission choice"))
    static let allowButton = systemLabel("ACCESSIBILITY_BYPASS_ALLOW", "Allow System & App Protection Override")
    static let addButton = systemLabel("ADD", NSLocalizedString("Add", comment: "Button in the application picker"))
    static let laterButton = systemLabel("QUIT_LATER", "Later")
    static let doneButton = systemLabel("DONE", NSLocalizedString("Done", comment: ""))
    static let undoButton = systemLabel("BYPASS_APPROVAL_UNCONFIRM", "Undo")
    static let okButton = systemLabel("BYPASS_APPROVAL_OK", NSLocalizedString("OK", comment: ""))
    private static let overridePane = systemLabel("ACCESSIBILITY", "System & App Protection Override")
    private static let recordingPane = systemLabel("SCREENANDAUDIOCAPTURE", "Screen & System Audio Recording")
    private static let settingsLanguages = (UserDefaults.standard.persistentDomain(forName: "com.apple.systempreferences")?["AppleLanguages"] as? [String])
        ?? (UserDefaults.standard.persistentDomain(forName: UserDefaults.globalDomain)?["AppleLanguages"] as? [String]) ?? Locale.preferredLanguages

    static var settingsRTL: Bool {
        settingsLanguages.first.map { Locale.characterDirection(forLanguage: $0) == .rightToLeft } ?? false
    }

    private static func systemLabel(_ key: String, _ fallback: String) -> String {
        guard #available(macOS 27.3, *), let bundle = Bundle(path: "/System/Library/ExtensionKit/Extensions/SecurityPrivacyExtension.appex")
        else { return fallback }
        return bundle.localizedString(forKey: key, value: fallback, table: nil,
            localizations: settingsLanguages.map { Locale.Language(identifier: $0) })
    }

    private init(step: PermissionFlow.Step, seed: CGWindowID) {
        self.step = step
        self.seed = seed
        panel.dismissGuide = { [weak self] in
            guard let self, let stage = self.displayedStage else { return }
            Self.dismissed.insert(stage)
            self.panel.orderOut(nil)
        }
    }

    static func begin(_ step: PermissionFlow.Step) {
        guard #available(macOS 27.3, *), let window = PermissionsWindow.shared, window.windowNumber > 0 else { return }
        stop()
        let guide = PermissionGuide(step: step, seed: CGWindowID(window.windowNumber))
        active = guide
        #if DEBUG
        if QaLifecycle.enabled { guide.refresh(); return }
        #endif
        guide.observe()
    }

    static func finishIfResolved(_ liveStep: PermissionFlow.Step?) {
        guard let guide = active else { return }
        guard guide.step != liveStep else {
            guide.refresh()
            return
        }
        if liveStep == nil, keepRecordingGuideAfterGrant() { return }
        stop()
        if liveStep != nil {
            App.shared.activate(ignoringOtherApps: true)
            PermissionsWindow.shared?.makeKeyAndOrderFront(nil)
        }
    }

    // The permission window can close before Settings orders its Quit & Reopen alert.
    // Leave the guide attached through that transition without delaying AltTab startup.
    static func keepRecordingGuideAfterGrant() -> Bool {
        guard let guide = active, guide.step == .screenRecording, ScreenRecordingPermission.status == .granted else { return false }
        if guide.grantTimeout == nil && guide.grantAlert == nil {
            let timeout = DispatchWorkItem { [weak guide] in
                guard let guide, active === guide else { return }
                stop()
            }
            guide.grantTimeout = timeout
            DispatchQueue.main.asyncAfter(deadline: .now() + 5, execute: timeout)
            guide.refreshAfterActivation()
        }
        return true
    }

    static func stop() {
        guard let guide = active else { return }
        active = nil
        guide.settledActivation?.cancel()
        guide.discovery?.cancel()
        guide.grantTimeout?.cancel()
        if let monitor = guide.layoutMonitor { NSEvent.removeMonitor(monitor) }
        if let monitor = guide.navigationMonitor { NSEvent.removeMonitor(monitor) }
        guide.panel.orderOut(nil)
        guide.panel.dismissGuide = nil
        guide.workspaceObservers.forEach { NSWorkspace.shared.notificationCenter.removeObserver($0) }
        if let observer = guide.screenObserver { NotificationCenter.default.removeObserver(observer) }
        guide.watchWindows([])
    }

    static func refreshActive() { active?.refresh() }

    private func watchWindows(_ windows: Set<CGWindowID>) {
        #if DEBUG
        if QaLifecycle.enabled { return }
        #endif
        WindowServerEvents.watchPermissionGuide(windows)
    }

    private func observe() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didActivateApplicationNotification, NSWorkspace.didLaunchApplicationNotification,
                     NSWorkspace.didUnhideApplicationNotification, NSWorkspace.didTerminateApplicationNotification,
                     NSWorkspace.didHideApplicationNotification, NSWorkspace.activeSpaceDidChangeNotification] {
            workspaceObservers.append(center.addObserver(forName: name, object: nil, queue: .main) { [weak self] note in
                if let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                   app.bundleIdentifier == "com.apple.systempreferences" {
                    if name == NSWorkspace.didTerminateApplicationNotification, self?.watchedPID == app.processIdentifier {
                        PermissionGuide.stop()
                        return
                    }
                    if name != NSWorkspace.didHideApplicationNotification { self?.resetDiscovery() }
                }
                self?.refreshAfterActivation()
            })
        }
        screenObserver = NotificationCenter.default.addObserver(forName: NSApplication.didChangeScreenParametersNotification,
            object: nil, queue: .main) { [weak self] _ in self?.refresh() }
        navigationMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .otherMouseDown, .swipe]) { [weak self] event in
            guard let self, let frame = self.listFrame,
                  NSWorkspace.shared.frontmostApplication?.bundleIdentifier == "com.apple.systempreferences" else { return }
            let point = NSEvent.mouseLocation
            let menuBar = NSScreen.screens.contains { $0.frame.contains(point) && point.y >= $0.visibleFrame.maxY }
            if menuBar || event.type == .swipe || PermissionGuideLayout.leavesPermissionList(at: point, frame: frame,
                rightToLeft: Self.settingsRTL) || event.buttonNumber == 3 || event.buttonNumber == 4 {
                Self.stop()
            }
        }
        if step == .screenRecording {
            layoutMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.scrollWheel, .leftMouseUp, .keyUp]) { [weak self] _ in
                guard let self,
                      NSWorkspace.shared.frontmostApplication?.processIdentifier == self.watchedPID else { return }
                self.refreshAfterTransition()
            }
        }
        watchWindows([seed])
        refreshAfterActivation()
    }

    /// The activation notification can arrive before Settings has ordered an already-open window
    /// to the front. That window doesn't emit a creation event at the end of the animation.
    private func refreshAfterActivation() {
        refresh()
        refreshAfterTransition()
    }

    // A cold launch can activate Settings before its first window is registered. Bounded
    // rediscovery bridges that gap until there is a window to subscribe to.
    private func resetDiscovery() {
        discovery?.cancel()
        discovery = nil
        discoveryAttempt = 0
        lastWindow = nil
    }

    private func discoverIfNeeded(waitingForPane: Bool = false) {
        let delays = [0.2, 0.5, 1, 2, 4, 8]
        guard lastWindow == nil || waitingForPane, discovery == nil, discoveryAttempt < delays.count else { return }
        let work = DispatchWorkItem { [weak self] in
            self?.discovery = nil
            self?.refresh()
        }
        discovery = work
        DispatchQueue.main.asyncAfter(deadline: .now() + delays[discoveryAttempt], execute: work)
        discoveryAttempt += 1
    }

    private func refreshAfterTransition() {
        settledActivation?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.refresh() }
        settledActivation = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5, execute: work)
    }

    private func refresh() {
        guard Self.active === self else { return }
        #if DEBUG
        if QaLifecycle.enabled { present(Self.sceneForQA ?? Snapshot()); return }
        #endif
        guard !reading else { readAgain = true; return }
        reading = true
        DispatchQueue.global(qos: .userInitiated).async {
            var windows = Self.settingsWindows()
            if self.step == .screenRecording, windows.settingsInFront, windows.surfaces.count == 1,
               let top = windows.surfaces.first, let pid = windows.pid {
                windows.recordingSwitch = PermissionRecordingRow.switchFrame(pid: pid, windowID: top.id, bounds: top.bounds, pane: Self.recordingPane)
            }
            DispatchQueue.main.async {
                guard Self.active === self else { return }
                self.reading = false
                self.present(windows)
                if self.readAgain {
                    self.readAgain = false
                    self.refresh()
                }
            }
        }
    }

    struct Surface {
        let id: CGWindowID
        let bounds: CGRect
        let layer: Int
        let title: String?
    }

    #if DEBUG
    static var sceneForQA: Snapshot? { didSet { refreshActive() } }
    static var hintForQA: String? { active?.panel.hintForQA }
    static var anchorForQA: CGRect? { active?.panel.anchorForQA }
    static func dismissForQA() { active?.panel.dismissGuide?() }
    #endif

    struct Snapshot {
        var surfaces = [Surface]()
        var recordingSwitch: CGRect?
        var settingsInFront = false
        var pid: pid_t?
    }

    private static func settingsWindows() -> Snapshot {
        var snapshot = Snapshot()
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: "com.apple.systempreferences").first,
              let rows = CGWindowListCopyWindowInfo([.optionOnScreenOnly, .excludeDesktopElements], 0) as? [[String: Any]]
        else { return snapshot }
        snapshot.pid = app.processIdentifier
        snapshot.settingsInFront = NSWorkspace.shared.frontmostApplication?.processIdentifier == app.processIdentifier && !IsSecureEventInputEnabled()
        var covering = [CGRect]()
        for row in rows {
            guard let layer = row[kCGWindowLayer as String] as? Int, layer == 0 || layer == NSWindow.Level.modalPanel.rawValue,
                  let pid = row[kCGWindowOwnerPID as String] as? pid_t, let rect = row[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: rect), !bounds.isEmpty else { continue }
            guard pid == app.processIdentifier else {
                if snapshot.surfaces.isEmpty, pid != getpid() { covering.append(bounds) }
                continue
            }
            guard let id = row[kCGWindowNumber as String] as? CGWindowID else { continue }
            if snapshot.surfaces.isEmpty, covering.contains(where: { $0.intersects(bounds) }) { snapshot.settingsInFront = false }
            snapshot.surfaces.append(Surface(id: id, bounds: bounds, layer: layer, title: row[kCGWindowName as String] as? String))
        }
        return snapshot
    }

    private func present(_ snapshot: Snapshot) {
        let returningToList = listFrame == nil
        listFrame = nil
        let surfaces = snapshot.surfaces
        // Minimized windows disappear from the on-screen list. Keep the last subscription
        // until restoration or process exit so an order-in can reattach the native popover.
        if watchedPID != snapshot.pid || !surfaces.isEmpty {
            watchedWindows = Set(surfaces.map(\.id))
            watchedPID = snapshot.pid
        }
        watchWindows(watchedWindows.union([seed]))
        if snapshot.settingsInFront, let grantAlert, !surfaces.contains(where: { $0.id == grantAlert }) {
            Self.stop()
            return
        }
        let screens = NSScreen.screens
        guard snapshot.settingsInFront, let top = surfaces.first, let primary = screens.first,
              let stage = stages.stage(step: step, id: top.id, size: top.bounds.size, windowCount: surfaces.count,
                  isPicker: top.layer == NSWindow.Level.modalPanel.rawValue, recordingGrantAlert: isRecordingAlert(surfaces)) else {
            panel.orderOut(nil)
            discoverIfNeeded()
            return
        }
        // Reopening Settings from the Dock after closing its window opens General. Only
        // an explicit Grant request can bind a different window to the permission pane.
        if let mainWindow, !surfaces.contains(where: { $0.id == mainWindow }) {
            Self.stop()
            return
        }
        // The first bounds of a newly ordered sheet can describe an intermediate animation frame.
        if lastWindow != top.id || lastBounds != top.bounds {
            lastWindow = top.id
            lastBounds = top.bounds
            refreshAfterTransition()
        }
        let window = PermissionGuideLayout.appKitFrame(top.bounds, primaryTop: primary.frame.maxY)
        if stage == .list || stage == .recording {
            let expected = stage == .list ? Self.overridePane : Self.recordingPane
            if let title = top.title, !title.isEmpty {
                if title == expected { sawPaneTitle = true }
                else {
                    if sawPaneTitle { Self.stop() } else {
                        panel.orderOut(nil)
                        discoverIfNeeded(waitingForPane: true)
                    }
                    return
                }
            }
            listFrame = window
            // Settings can finish saving a scoped selection after the permission notification.
            if stage == .list, returningToList { SystemPermissions.checkPermissionsSoon() }
        }
        if mainWindow == nil { mainWindow = surfaces.last?.id }
        if stage == .later {
            grantAlert = top.id
            grantTimeout?.cancel()
            grantTimeout = nil
        }
        if stage == .recording, snapshot.recordingSwitch == nil || ScreenRecordingPermission.status == .granted {
            panel.orderOut(nil)
            discoverIfNeeded(waitingForPane: true)
            return
        }
        discovery?.cancel()
        discovery = nil
        let page: PermissionGuideStages.Stage = stage == .list && AccessibilityPermission.hasPartialAccess ? .existingEntry : stage
        displayedStage = page
        guard !Self.dismissed.contains(page) else { panel.orderOut(nil); return }
        let guide = instruction(page)
        let rowAnchor = snapshot.recordingSwitch.map { PermissionGuideLayout.appKitFrame($0, primaryTop: primary.frame.maxY) }
        guard let anchor = rowAnchor ?? guide.anchor(in: window, rightToLeft: Self.settingsRTL) else {
            panel.orderOut(nil)
            return
        }
        guard let index = PermissionGuideLayout.screen(for: anchor, in: screens.map(\.visibleFrame))
                ?? PermissionGuideLayout.screen(for: window, in: screens.map(\.visibleFrame)) else {
            panel.orderOut(nil)
            return
        }
        panel.present(guide.text, target: anchor, sheet: window, screen: screens[index].visibleFrame,
            sides: guide.sides, controls: guide.controls, illustratesOK: stage == .review)
    }

    // In 27.3 the relaunch alert is a separate, centered 260-point window. Its height
    // follows the localized message. The taller password sheet precedes the grant.
    private func isRecordingAlert(_ surfaces: [Surface]) -> Bool {
        guard step == .screenRecording, ScreenRecordingPermission.status == .granted, surfaces.count == 2,
              let owner = surfaces.last, owner.id == mainWindow, owner.title == Self.recordingPane else { return false }
        let alert = surfaces[0].bounds
        let pane = owner.bounds
        return abs(alert.width - 260) <= 1 && (185...295).contains(alert.height)
            && abs(alert.midX - pane.midX) <= 2 && abs(alert.midY - pane.midY) <= 2
    }

    private func instruction(_ stage: PermissionGuideStages.Stage) -> PermissionGuideInstruction {
        switch stage {
        case .later:
            return .init(text: NSLocalizedString("Click %@", comment: "Permission guide; placeholder illustrates the Settings control"), location: .later, controls: [.later])
        case .recording:
            return .init(text: NSLocalizedString("Click %@", comment: "Permission guide; placeholder illustrates the Settings control"), location: .recordingRow, controls: [.toggle])
        case .picker:
            return .init(text: NSLocalizedString("Select %1$@ then click %2$@", comment: "Permission guide: AltTab, Add button"), location: .trailingButton, controls: [.appEntry, .add])
        case .existingEntry:
            return .init(text: NSLocalizedString("Select %1$@, then click %2$@ to remove its limited access", comment: "Permission guide: AltTab, minus button"), location: .existingEntry, controls: [.appEntry, .minus])
        case .list:
            return .init(text: NSLocalizedString("Click %1$@ below the app list, then choose %2$@", comment: "Permission guide: plus button, AltTab"), location: .add, controls: [.plus, .appEntry])
        case .limited:
            return .init(text: NSLocalizedString("AltTab doesn’t support app-specific access. Click %@", comment: "Permission guide; placeholder is the Done button"), location: .trailingButton, controls: [.done])
        case .review:
            return .init(text: NSLocalizedString("Click %1$@ in each section, then click %2$@", comment: "Permission review: macOS acknowledgment button, final authorization button"), location: .footer(Self.allowButton), controls: [.ok, .allow])
        case .scope:
            return .init(text: NSLocalizedString("Click %@", comment: "Permission guide; placeholder illustrates the Settings control"), location: .footer(Self.overrideButton), controls: [.chooseOverride])
        }
    }
}

#if DEBUG
extension PermissionGuide.Surface: Decodable {}
extension PermissionGuide.Snapshot: Decodable {}
#endif

private struct PermissionGuideInstruction {
    enum Location: Equatable { case add, existingEntry, footer(String), trailingButton, recordingRow, later }
    let text: String
    let location: Location
    let controls: [PermissionGuideControl]

    var sides: [PermissionGuideLayout.Side] {
        switch location {
        case .add, .existingEntry: return PermissionGuide.settingsRTL ? [.right, .left, .above, .below] : [.left, .right, .above, .below]
        case .footer, .trailingButton, .recordingRow, .later: return [.below, .above, .left, .right]
        }
    }

    func anchor(in frame: CGRect, rightToLeft: Bool) -> CGRect? {
        let leading: CGFloat
        let y: CGFloat
        var width: CGFloat = 10
        let height: CGFloat
        switch location {
        case .add, .existingEntry:
            return PermissionGuideLayout.listControl(in: frame, removing: location == .existingEntry, rightToLeft: rightToLeft)
        case .footer(let title):
            // In the 27.3 sheet the leading button starts 20 pt inside the sheet; its title
            // has 12 pt of padding at each end. Measure the label in the Settings language.
            width = ceil((title as NSString).size(withAttributes: [.font: NSFont.systemFont(ofSize: 13)]).width) + 24
            leading = 20 + width / 2
            y = frame.minY + 32
            height = 24
        case .trailingButton:
            leading = frame.width - 55
            y = frame.minY + 32
            height = 24
        case .later:
            return CGRect(x: frame.minX + 16, y: frame.minY + 16, width: frame.width - 32, height: 28)
        case .recordingRow:
            return nil
        }
        let x = rightToLeft ? frame.maxX - leading : frame.minX + leading
        return CGRect(x: x - width / 2, y: y - height / 2, width: width, height: height)
    }
}
