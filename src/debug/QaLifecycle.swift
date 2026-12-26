#if DEBUG
import Cocoa
import Security

// Only permission replies are simulated. The session writes to a separate license namespace.
enum QaLifecycle {
    typealias Session = QaLifecycleEnvironment.Session
    static var session: Session? { QaLifecycleEnvironment.session }
    static var enabled: Bool { QaLifecycleEnvironment.enabled }
    static var now: Date? {
        get { QaLifecycleEnvironment.now }
        set { QaLifecycleEnvironment.now = newValue }
    }
    static var actions = [String]()
    static var launchCount = 0
    private static var openSettingsWhenReminderIsQueued = false
    private struct Access {
        var control: AccessibilityPermission.Access
        var recording: Bool
        var askedForControl = true
        var askedForRecording = true
    }

    private static var access: Access = {
        let mode = CommandLine.arguments.first { $0.hasPrefix("--qa-permissions=") }
            .map { String($0.dropFirst("--qa-permissions=".count)) }
        switch mode {
        case "new": return Access(control: .ungranted, recording: false, askedForControl: false, askedForRecording: false)
        case "denied": return Access(control: .ungranted, recording: false)
        case "screen": return Access(control: .full, recording: false)
        case "accessibility": return Access(control: .ungranted, recording: true)
        default: return Access(control: .full, recording: true)
        }
    }()

    static var controlAccess: AccessibilityPermission.Access { access.control }
    static var recordingGranted: Bool { access.recording }

    static func entry(for service: String) -> PermissionEntry {
        let asked = service == "kTCCServiceAccessibility" ? access.askedForControl : access.askedForRecording
        return asked ? .present : .absent
    }

    static func recordPermissionRequest(_ service: String, prompt: Bool) {
        actions.append("\(prompt ? "permissionPrompt" : "permissionPane"):\(service)")
        if service == "kTCCServiceAccessibility" {
            access.askedForControl = true
        } else {
            access.askedForRecording = true
        }
    }

    static var restartArguments: [String] {
        let mode = controlAccess == .full ? (recordingGranted ? "granted" : "screen") : (recordingGranted ? "accessibility" : "denied")
        return CommandLine.arguments.dropFirst().filter { !$0.hasPrefix("--qa-permissions=") } + ["--qa-permissions=\(mode)"]
    }
    static func switcherDidConfirmSelection() {
        guard openSettingsWhenReminderIsQueued,
              case .showLateReminder = ProTransitionManager.shared.pendingPromptForQa else { return }
        openSettingsWhenReminderIsQueued = false
        actions.append("openSettingsWithQueuedLateReminder")
        App.showSettingsWindow()
    }

    struct Request: Decodable {
        let action: String
        var day: Int?
        var fresh: Bool?
        var completed: Bool?
        var welcome: Bool?
        var text: String?
        var key: String?
        var value: String?
        var hour: Int?
        var seconds: Double?
        var seen: [String]?
        var accessibility: Bool?
        var partialAccess: Bool?
        var guideScene: PermissionGuide.Snapshot?
        var screenRecording: Bool?
        var failures: Int?
        var lateReminderArm: String?
    }

    struct LateReminderSnapshot: Codable {
        let arm: String?
        let opportunityAt: Double?
        let optedOut: Bool
        let lastMessageAt: Double?
    }

    struct Surface: Codable {
        let name: String
        let number: Int
        let texts: [String]
        let buttons: [String]
        let purchaseHasReturn: Bool
        let width: Double
        let height: Double
        let layoutIssues: [String]
    }

    struct Snapshot: Codable {
        var permissionGuideScenes = true
        let permissionAnchor: CGRect?
        let permissionHint: String?
        let recoveryFailures: Int?
        let recoveryPending: Bool?
        let session: String
        let pid: Int32
        let ready: Bool
        let launchCount: Int
        let accessibility: String
        let screenRecording: String
        let axEntryAbsent: Bool?
        let screenEntryAbsent: Bool?
        let permissionsMocked: Bool
        let license: String
        let lifetime: Bool?
        let trialStart: Double?
        let day: Int
        let welcomeSeen: Bool
        let completed: Bool
        let pending: Bool
        let freePass: Bool
        let badge: Bool
        let badgeDrawn: Bool
        let switcher: Bool
        let actions: [String]
        let surfaces: [Surface]
        var lateReminder: LateReminderSnapshot? = nil
        let error: String?
    }

    static func command(_ raw: String) -> (any Encodable)? {
        guard let session, raw.hasPrefix("--qa-lifecycle=") else { return nil }
        guard let data = Data(base64Encoded: String(raw.dropFirst("--qa-lifecycle=".count))),
              let request = try? JSONDecoder().decode(Request.self, from: data) else { return snapshot(session, "Malformed lifecycle request") }
        do {
            try execute(request, session)
            return snapshot(session, nil)
        } catch { return snapshot(session, String(describing: error)) }
    }

    private static func execute(_ r: Request, _ session: Session) throws {
        switch r.action {
        case "state": break
        case "seed": try seed(r, session)
        case "advance", "travel":
            guard let start = LicenseManager.shared.trialStartDate, let day = r.day, day > 0 else { throw QaError("A trial and positive day are required") }
            let date = start.addingTimeInterval(Double(day - 1) * 86400 + (r.seconds ?? 0))
            guard r.action == "travel" else { now = date; LicenseManager.shared.refreshState(); break }
            now = nil
            QaLifecycleEnvironment.menuClockOffset = date.timeIntervalSinceNow
        case "startup": App.replayFirstLaunchForQa()
        case "schedule":
            Menubar.menubarIconCallback(nil)
            ProTransitionManager.shared.rescheduleForQa()
        case "permissions":
            if let value = r.accessibility { access.control = value ? .full : .ungranted }
            if let partial = r.partialAccess, access.control != .full { access.control = partial ? .partial : .ungranted }
            if let granted = r.screenRecording { access.recording = granted }
            SystemPermissions.checkPermissionsSoon()
        case "permission-guide-scene": PermissionGuide.sceneForQA = r.guideScene
        case "dismiss-permission-guide": PermissionGuide.dismissForQA()
        case "open-permissions": App.showPermissionsWindow()
        case "open-settings": App.showSettingsWindow()
        case "open-settings-with-queued-late-reminder": openSettingsWhenReminderIsQueued = true
        case "request-accessibility": AccessibilityPermission.request()
        case "request-screen": ScreenRecordingPermission.request()
        case "skip-screen": ScreenRecordingPermission.waive()
        case "unskip-screen": ScreenRecordingPermission.unwaive()
        case "click": try click(r.text ?? "")
        case "purchase": try purchase(r.value ?? "pro", session)
        case "search": _ = ProFeature.searchInSwitcher.attemptUse()
        case "extra-shortcut": _ = ProFeature.extraShortcut(index: 1).attemptUse()
        case "preference":
            guard let key = r.key, let value = r.value, ["appearanceStyle", "appearanceSize", "shortcutStyle", "screenRecordingPermissionSkipped"].contains(key) else { throw QaError("Unsupported preference") }
            Preferences.set(key, value)
        case "keychain": try keychainRoundTrip(session)
        case "input-failure":
            try StartupRecovery.configureForQa(control: r.text ?? "", recoverAfter: r.failures)
        case "close": closeSurfaces()
        default: throw QaError("Unknown lifecycle action")
        }
    }

    private static func seed(_ r: Request, _ session: Session) throws {
        let day = r.day ?? 1
        let hour = r.hour ?? 10
        guard day > 0, (0..<24).contains(hour),
              let clock = Calendar.current.date(bySettingHour: hour, minute: 0, second: 0, of: Date()) else {
            throw QaError("Invalid trial day or time")
        }
        let allowed: Set<String> = ["hasSeenDay4Tour", "freePassUsed", "hasTriggeredPostExpirationSwitcher",
            "hasSeenFullUpgrade", "hasSeenProactiveDay15", "hasSeenDay35", "userOptedOut"]
        guard (r.seen ?? []).allSatisfy(allowed.contains) else { throw QaError("Unsupported transition flag") }
        if let arm = r.lateReminderArm, LateReminderExperiment.Arm(rawValue: arm) == nil {
            throw QaError("Unsupported late reminder arm")
        }
        openSettingsWhenReminderIsQueued = false
        App.hideUi()
        closeSurfaces()
        OnboardingPopover.closeForQa()
        let manager = ProTransitionManager.shared
        manager.clearSessionForQa()
        let store = LicenseManager.shared.defaults
        UserDefaults.standard.removePersistentDomain(forName: session.namespace)
        guard store.synchronize() else { throw QaError("Could not clear QA license defaults") }
        let status = SystemKeychain(service: session.namespace).removeAll()
        guard status == errSecSuccess || status == errSecItemNotFound else { throw QaError("Could not clear QA keychain: \(status)") }
        for key in ["appearanceStyle", "shortcutStyle"] { Preferences.set(key, "0", false) }
        now = clock
        store.set(clock.addingTimeInterval(-Double(day - 1) * 86400).timeIntervalSince1970, forKey: "trialStartDate")
        if let arm = r.lateReminderArm { store.set(arm, forKey: "lateReminder.arm") }
        ProTransitionState.markFreshInstallIfUnknown(r.fresh ?? true)
        manager.hasSeenWelcome = r.welcome ?? true
        for key in r.seen ?? [] {
            store.set(true, forKey: "proTransition.\(key)")
        }
        Preferences.set("settingsWindowShownOnFirstLaunch", r.completed == false ? "false" : "true", false)
        Preferences.remove("onboardingShortcutUsed", false)
        manager.state.onboardingInProgress = r.completed == false && r.fresh != false
        LicenseManager.shared.refreshState()
        actions.removeAll(keepingCapacity: true)
        guard store.synchronize() && UserDefaults.standard.synchronize() else { throw QaError("Could not persist QA fixture") }
    }

    private static func purchase(_ variant: String, _ session: Session) throws {
        guard ["pro", "pro_lifetime"].contains(variant) else { throw QaError("Unsupported license variant") }
        let license = LicenseManager.shared
        for (account, value) in [(LicenseManager.keychainKeyAccount, "qa-\(session.id)"), (LicenseManager.keychainInstanceAccount, "qa-instance"), (LicenseManager.keychainVariantAccount, variant)] {
            let status = license.keychain.setValue(value, account: account)
            guard status == errSecSuccess else { throw QaError("Real keychain write failed: \(status)") }
        }
        license.defaults.set(true, forKey: "lastValidationResult")
        license.defaults.set(license.clock.now.timeIntervalSince1970, forKey: "lastValidation")
        license.onBeforeProUnlock()
        license.refreshState()
    }

    private static func keychainRoundTrip(_ session: Session) throws {
        let keychain = SystemKeychain(service: session.namespace)
        let account = "roundTrip"
        let accounts = [account, "roundTripSecond", "roundTripThird"]
        defer { accounts.forEach { keychain.remove(account: $0) } }
        guard try keychain.read(account: account) == nil else { throw QaError("QA keychain item unexpectedly exists") }
        guard keychain.setValue("first", account: account) == errSecSuccess, try keychain.read(account: account) == "first",
              keychain.setValue("second", account: account) == errSecSuccess, try keychain.read(account: account) == "second",
              keychain.remove(account: account) == errSecSuccess, try keychain.read(account: account) == nil else {
            throw QaError("Real Security read/add/update/delete did not round-trip")
        }
        for account in accounts {
            guard keychain.setValue("fixture", account: account) == errSecSuccess else { throw QaError("Could not write cleanup fixture") }
        }
        guard keychain.removeAll() == errSecSuccess, try accounts.allSatisfy({ try keychain.read(account: $0) == nil }) else {
            throw QaError("QA keychain cleanup must remove every matching account")
        }
        actions.append("keychainRoundTrip")
    }

    static func closeSurfaces() {
        ProPromptHost.windowPresentation.cancel()
        ProPromptPopover.closeAll()
        ProActivationPopover.close()
        for window in NSApp.windows where window is ProPromptWindow || window is SettingsWindow { window.close() }
    }

    private static func click(_ text: String) throws {
        let matches = NSApp.windows.filter(\.isVisible).compactMap(\.contentView).flatMap(controls).filter { $0.title == text && $0.isEnabled }
        guard matches.count == 1 else { throw QaError("Expected one visible button ‘\(text)’, got \(matches.count)") }
        matches[0].performClick(nil)
    }

    private static func controls(_ view: NSView) -> [NSButton] {
        guard !view.isHidden else { return [] }
        if let button = view as? NSButton { return [button] }
        return view.subviews.flatMap(controls)
    }

    private static func texts(_ view: NSView) -> [String] {
        guard !view.isHidden else { return [] }
        let own = (view as? NSTextField).map { [$0.stringValue] } ?? []
        return own + view.subviews.flatMap(texts)
    }

    private static func layoutIssues(_ view: NSView, _ root: NSView) -> [String] {
        guard !view.isHidden else { return [] }
        var issues = [String]()
        if view is NSTextField || view is NSButton {
            let frame = view.convert(view.bounds, to: root)
            if frame.width <= 0 || frame.height <= 0 || !root.bounds.insetBy(dx: -1, dy: -1).contains(frame) {
                issues.append("\(type(of: view)): \(frame), root: \(root.bounds)")
            }
        }
        return issues + view.subviews.flatMap { layoutIssues($0, root) }
    }

    static func cleanup(_ value: String) -> Int32 {
        guard let session = Session(value) else { return 2 }
        guard let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first else { return 1 }
        let name = session.namespace
        let root = support.appendingPathComponent(App.bundleIdentifier + "/qa/" + session.id)
        if FileManager.default.fileExists(atPath: root.path) {
            do { try FileManager.default.removeItem(at: root) } catch { return 1 }
        }
        let status = SystemKeychain(service: name).removeAll()
        guard status == errSecSuccess || status == errSecItemNotFound else { return 1 }
        UserDefaults.standard.removePersistentDomain(forName: name)
        return UserDefaults.standard.synchronize() ? 0 : 1
    }

    private static func snapshot(_ session: Session, _ error: String?) -> Snapshot {
        let surfaces = NSApp.windows.filter { $0.isVisible && !($0 is QAMenu) }.map { window -> Surface in
            let buttons = window.contentView.map(controls) ?? []
            return Surface(name: OnboardingPopover.ownsForQa(window) ? "OnboardingPopover" : String(describing: type(of: window)), number: window.windowNumber,
                texts: window.contentView.map(texts) ?? [], buttons: buttons.map(\.title),
                purchaseHasReturn: buttons.contains { $0.title == NSLocalizedString("Get Pro", comment: "") && !$0.keyEquivalent.isEmpty },
                width: window.frame.width, height: window.frame.height,
                layoutIssues: window.contentView.map { layoutIssues($0, $0) } ?? [])
        }
        let recovery = StartupRecovery.observation
        guard SystemPermissions.preStartupPermissionsPassed else {
            return Snapshot(permissionAnchor: PermissionGuide.anchorForQA, permissionHint: PermissionGuide.hintForQA,
                            recoveryFailures: recovery?.failures, recoveryPending: recovery?.restartPending,
                            session: session.id, pid: getpid(), ready: false, launchCount: 0,
                accessibility: String(describing: AccessibilityPermission.status), screenRecording: String(describing: ScreenRecordingPermission.status),
                axEntryAbsent: !access.askedForControl, screenEntryAbsent: !access.askedForRecording,
                permissionsMocked: true,
                license: "notInitialized", lifetime: nil, trialStart: nil, day: 0, welcomeSeen: false, completed: false,
                pending: false, freePass: false, badge: false, badgeDrawn: false, switcher: false, actions: actions, surfaces: surfaces, error: error)
        }
        let manager = ProTransitionManager.shared
        let license = LicenseManager.shared
        return Snapshot(permissionAnchor: PermissionGuide.anchorForQA, permissionHint: PermissionGuide.hintForQA,
                            recoveryFailures: recovery?.failures, recoveryPending: recovery?.restartPending,
                            session: session.id, pid: getpid(), ready: StartupRecovery.ready, launchCount: launchCount,
            accessibility: String(describing: AccessibilityPermission.status), screenRecording: String(describing: ScreenRecordingPermission.status),
            axEntryAbsent: !access.askedForControl, screenEntryAbsent: !access.askedForRecording,
            permissionsMocked: true,
            license: String(describing: license.state), lifetime: license.isLifetimeVariant, trialStart: license.trialStartDate?.timeIntervalSince1970,
            day: license.daysSinceTrialStart + 1, welcomeSeen: manager.hasSeenWelcome,
            completed: Preferences.settingsWindowShownOnFirstLaunch, pending: manager.hasPendingPrompt,
            freePass: manager.isFreePassSessionActive, badge: manager.shouldShowBadgeDot, badgeDrawn: Menubar.badgeDotLayer != nil, switcher: TilesPanel.windowId != nil && TilesPanel.shared.isVisible,
            actions: actions, surfaces: surfaces, lateReminder: LateReminderSnapshot(
                arm: license.defaults.string(forKey: "lateReminder.arm"),
                opportunityAt: (license.defaults.object(forKey: "lateReminder.opportunityAt") as? Date)?.timeIntervalSince1970,
                optedOut: manager.userOptedOut,
                lastMessageAt: (license.defaults.object(forKey: "proJourney.lastMessageAt") as? Date)?.timeIntervalSince1970), error: error)
    }

    struct QaError: Error, CustomStringConvertible {
        let description: String
        init(_ text: String) { description = text }
    }
}
#endif
