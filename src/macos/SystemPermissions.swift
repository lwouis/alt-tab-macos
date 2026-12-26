import Cocoa
import notify
import ScreenCaptureKit

enum SystemPermissions {
    static var preStartupPermissionsPassed: Bool { StartupRecovery.started }
    private static var notifyToken = NOTIFY_TOKEN_INVALID
    private static var checks = PermissionChecks.idle
    private static var permissionRetry = PermissionCheckRetry()
    private static var revocation = AccessibilityRevocation()

    static var current: PermissionFlow {
        PermissionFlow(accessibility: AccessibilityPermission.status, screenRecording: ScreenRecordingPermission.status)
    }

    static func ensurePermissionsAreGranted() {
        #if DEBUG
        if QaLifecycle.enabled { checkPermissionsSoon(); return }
        #endif
        // tccd posts after every write (~30 ms on macOS 27). System Settings' distributed
        // accessibility notification arrives before the write and can return the old grant.
        notify_register_dispatch("com.apple.tcc.access.changed", &notifyToken, .main) { _ in
            deliverOnMain { checkPermissionsSoon(afterSystemChange: true) }
        }
        checkPermissionsSoon()
    }

    static func checkPermissionsSoon(afterSystemChange: Bool = false) {
        precondition(Thread.isMainThread)
        // On macOS 26, reading the grant at the revocation notification can still return the old value.
        permissionRetry.begin(confirmGrant: afterSystemChange && ScreenRecordingPermission.status == .granted)
        if checks.request() { readPermissions() }
    }

    private static func readPermissions() {
        let skipped = Preferences.screenRecordingPermissionSkipped
        #if DEBUG
        if QaLifecycle.enabled {
            let control = QaLifecycle.controlAccess
            let recording: ScreenRecordingPermission.Reading = QaLifecycle.recordingGranted ? .granted() : (skipped ? .skipped : .denied)
            DispatchQueue.main.async { publish(control, ProcessInfo.processInfo.systemUptime, recording) }
            return
        }
        #endif
        let displays: [CGDirectDisplayID]
        if #available(macOS 12.3, *) {
            displays = []
        } else {
            displays = NSScreen.screens.compactMap { $0.number() }
        }
        BackgroundWork.permissionsCheckQueue.addOperation {
            let control = AccessibilityPermission.detect()
            let checkedAt = ProcessInfo.processInfo.systemUptime
            let recording = ScreenRecordingPermission.detect(skipped: skipped, displays: displays)
            DispatchQueue.main.async { publish(control, checkedAt, recording) }
        }
    }

    private static func publish(_ detected: AccessibilityPermission.Access?, _ checkedAt: TimeInterval,
                                _ recording: ScreenRecordingPermission.Reading) {
        precondition(Thread.isMainThread)
        switch checks.finish() {
        case .ignore: return
        case .readAgain:
            if case .denied = recording { ScreenRecordingPermission.update(.denied) }
            return readPermissions()
        case .publish: break
        }
        let control = AccessibilityPermission.update(detected)
        ScreenRecordingPermission.update(recording)
        var retry = permissionRetry.nextDelay(unknown: control == nil || recording.isUnknown,
                                              granted: ScreenRecordingPermission.status == .granted)
        if !preStartupPermissionsPassed {
            checkPermissionsPreStartup()
        } else {
            switch revocation.review(control, now: checkedAt) {
            case .none: break
            case .verify(let delay): retry = delay
            case .restart: restartAfterRevocation()
            }
        }
        if let retry { schedulePermissionCheck(after: retry) }
        publishStatus()
    }

    fileprivate static func recordingDeclined() {
        checks.supersedeCurrentRead()
        publishStatus()
    }

    private static func publishStatus() {
        Logger.debug { "accessibility:\(AccessibilityPermission.status) screenRecording:\(ScreenRecordingPermission.status)" }
        Menubar.refreshPermissionCallout()
        PermissionsWindow.updatePermissionViews()
    }

    private static func schedulePermissionCheck(after delay: TimeInterval) {
        let generation = permissionRetry.generation
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) {
            guard permissionRetry.generation == generation, checks.request() else { return }
            readPermissions()
        }
    }

    private static func checkPermissionsPreStartup() {
        PermissionStartup(
            isComplete: { current.isComplete && checks == .idle },
            hasStarted: { preStartupPermissionsPassed },
            enqueue: { DispatchQueue.main.async(execute: $0) },
            start: { App.continueAppLaunchAfterPermissionsAreGranted() },
            showWindow: { App.showPermissionsWindow() },
            checkAgain: { if checks == .idle { checkPermissionsSoon() } }
        ).check()
    }

    private static func restartAfterRevocation() {
        DispatchQueue.main.async {
            guard checks == .idle, AccessibilityPermission.status == .notGranted else { return }
            Logger.error { "Accessibility permission revoked while AltTab was running" }
            StartupRecovery.failed("accessibility revoked")
        }
    }

    // On macOS 27 both enabled and disabled entries return 0. Only an unlisted app can trigger the system prompt.
    static func promptOrOpenPane(_ service: String, _ paneURL: String, _ prompt: @escaping () -> Void) {
        #if DEBUG
        if QaLifecycle.enabled {
            QaLifecycle.recordPermissionRequest(service, prompt: QaLifecycle.entry(for: service) == .absent)
            return
        }
        #endif
        BackgroundWork.permissionsCheckQueue.addOperation {
            let entry = entry(for: service)
            DispatchQueue.main.async {
                if entry == .present {
                    NSWorkspace.shared.open(URL(string: paneURL)!)
                } else {
                    prompt()
                }
            }
        }
    }

    static func entry(for service: String) -> PermissionEntry {
        PermissionEntry(tccAccessPreflight?(service as CFString, nil))
    }

    private typealias TCCAccessPreflight = @convention(c) (CFString, CFDictionary?) -> Int32

    private static let tccAccessPreflight: TCCAccessPreflight? = {
        guard let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
              let symbol = dlsym(tcc, "TCCAccessPreflight") else { return nil }
        return unsafeBitCast(symbol, to: TCCAccessPreflight.self)
    }()
}

enum AccessibilityPermission {
    enum Access: Int32 {
        case ungranted = 20, partial, full

        static let checkArgument = "--check-control-access"

        // After a scoped grant or removal, AX can keep the previous answer in the running app.
        // Query from a fresh instance of the same signed executable on permission changes.
        static func readFresh() -> Self? {
            guard let executable = Bundle.main.executableURL else { return nil }
            let check = Process()
            check.executableURL = executable
            check.arguments = [checkArgument]
            let completed = DispatchSemaphore(value: 0)
            check.terminationHandler = { _ in completed.signal() }
            do { try check.run() } catch { return nil }
            guard completed.wait(timeout: .now() + 3) == .success else {
                if check.isRunning { check.terminate() }
                return nil
            }
            guard check.terminationReason == .exit else { return nil }
            return Self(rawValue: check.terminationStatus)
        }
    }

    private static let access = Locked<Access?>(nil)
    static var status: AccessibilityStatus { access.snapshot == .full ? .granted : .notGranted }
    // On macOS 27.3 silent checks cannot distinguish a missing entry from “No apps”.
    // The latter can leave the app greyed out in the picker.
    static var hasPartialAccess: Bool { access.snapshot == .partial }

    static func update(_ detected: Access?) -> AccessibilityStatus? {
        let previous = access.snapshot
        guard let detected else {
            if previous != .full { access.snapshot = nil }
            return nil
        }
        access.snapshot = detected
        if previous != .full, detected == .full { AxObserverRegistry.accessibilityGranted() }
        return status
    }

    static func detect() -> Access? {
        if #available(macOS 27.3, *) { return Access.readFresh() }
        // On earlier releases AX can cache the permission before tccd finishes its write.
        if let tccAccessCheckAuditToken {
            return tccAccessCheckAuditToken("kTCCServiceAccessibility" as CFString, ownAuditToken, nil) ? .full : .ungranted
        }
        return AXIsProcessTrustedWithOptions(nil) ? .full : .ungranted
    }

    @available(macOS 27.3, *)
    static func checkControlAccess() -> Access {
        guard let allApplicationsOptions else { return .ungranted }
        if AXIsProcessTrustedWithOptions(allApplicationsOptions) { return .full }
        // An untargeted check also succeeds for one app set to Ask First. An empty
        // “No apps” entry and an absent entry both return false and use the add guide.
        return AXIsProcessTrustedWithOptions(nil) ? .partial : .ungranted
    }

    private static var allApplicationsOptions: CFDictionary? {
        guard let key = SystemString.target.value, let all = SystemString.all.value else { return nil }
        return [key: all] as CFDictionary
    }

    static func request() {
        if #available(macOS 27.3, *) {
            #if DEBUG
            if QaLifecycle.enabled { QaLifecycle.recordPermissionRequest("kTCCServiceAccessibility", prompt: false); return }
            #endif
            NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
            return
        }
        SystemPermissions.promptOrOpenPane("kTCCServiceAccessibility", "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
            if let key = SystemString.prompt.value { _ = AXIsProcessTrustedWithOptions([key: true] as CFDictionary) }
        }
    }

    private typealias TCCAccessCheckAuditToken = @convention(c) (CFString, audit_token_t, CFDictionary?) -> Bool

    private static let tccAccessCheckAuditToken: TCCAccessCheckAuditToken? = {
        guard let tcc = dlopen("/System/Library/PrivateFrameworks/TCC.framework/TCC", RTLD_LAZY),
              let symbol = dlsym(tcc, "TCCAccessCheckAuditToken") else { return nil }
        return unsafeBitCast(symbol, to: TCCAccessCheckAuditToken.self)
    }()

    private static let ownAuditToken: audit_token_t = {
        var token = audit_token_t()
        var count = mach_msg_type_number_t(MemoryLayout<audit_token_t>.size / MemoryLayout<natural_t>.size)
        _ = withUnsafeMutablePointer(to: &token) {
            $0.withMemoryRebound(to: integer_t.self, capacity: Int(count)) { task_info(mach_task_self_, task_flavor_t(TASK_AUDIT_TOKEN), $0, &count) }
        }
        return token
    }()
}

enum ScreenRecordingPermission {
    enum Reading {
        case unknown, denied, skipped
        case granted(cache: (() -> Void)? = nil)

        var isUnknown: Bool {
            if case .unknown = self { return true }
            return false
        }
    }

    private static let access = Locked(RecordingAccess())
    static var status: RecordingStatus { access.snapshot.observation ?? .notGranted }
    static var permit: RecordingAccess.Permit? { access.snapshot.permit }

    static func update(_ reading: Reading) {
        let previous = permit
        switch reading {
        case .unknown: return
        case .denied: access.withLock { $0.record(.notGranted) }
        case .skipped: access.withLock { $0.record(.skipped) }
        case .granted(let cache):
            let needed = Preferences.recordingFeatures != nil
            access.withLock {
                $0.setNeeded(needed)
                $0.record(.granted)
            }
            if permit != nil { cache?() }
        }
        if previous != nil, permit == nil { WindowThumbnails.discardCaptures() }
    }

    @available(macOS 12.3, *)
    static func handleCaptureError(_ error: Error?, permit: RecordingAccess.Permit) {
        guard RecordingAccess.denied(error) else { return }
        DispatchQueue.main.async {
            let skipped = Preferences.screenRecordingPermissionSkipped
            guard access.withLock({ $0.decline(permit, skipped: skipped) }) else { return }
            WindowThumbnails.discardCaptures()
            SystemPermissions.recordingDeclined()
        }
    }

    static func refreshCaptureDemand() {
        let needed = Preferences.recordingFeatures != nil
        let retired = access.withLock { access in
            let previous = access.permit
            access.setNeeded(needed)
            return previous != nil && access.permit == nil
        }
        if retired { WindowThumbnails.discardCaptures() }
    }

    static func setLocked(_ locked: Bool) {
        access.withLock { $0.setLocked(locked) }
        if locked { WindowThumbnails.discardCaptures() }
    }

    static func detect(skipped: Bool, displays: [CGDirectDisplayID]) -> Reading {
        // On macOS 27 preflight can stay frozen at launch. WindowServer changes title visibility
        // on a live grant. Only normal windows count, since some system layers keep their titles.
        if otherAppsWindowTitlesAreVisible() { return .granted() }
        // Both discovery APIs can trigger a system prompt, including after the user removed AltTab.
        if skipped { return CGPreflightScreenCaptureAccess() ? .granted() : .skipped }
        if SystemPermissions.entry(for: "kTCCServiceScreenCapture") == .absent { return .denied }
        if #available(macOS 12.3, *) { return checkWithSCShareableContent() }
        let main = CGMainDisplayID()
        var unknown = false
        for id in [main] + displays.filter({ $0 != main }) {
            switch checkWithCGDisplayStream(id) {
            case .granted: return .granted()
            case .unknown: unknown = true
            default: break
            }
        }
        return unknown ? .unknown : .denied
    }

    static func request() {
        SystemPermissions.promptOrOpenPane("kTCCServiceScreenCapture", "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            CGRequestScreenCaptureAccess()
        }
    }

    static func waive() {
        Preferences.set("screenRecordingPermissionSkipped", "true")
        SystemPermissions.checkPermissionsSoon()
    }

    static func unwaive() {
        Preferences.remove("screenRecordingPermissionSkipped")
        SystemPermissions.checkPermissionsSoon()
    }

    private static func otherAppsWindowTitlesAreVisible() -> Bool {
        let ownPid = ProcessInfo.processInfo.processIdentifier
        guard let windows = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] else { return false }
        return windows.contains {
            ($0[kCGWindowOwnerPID as String] as? pid_t) != ownPid
                && ($0[kCGWindowLayer as String] as? Int) == 0
                && !(($0[kCGWindowName as String] as? String) ?? "").isEmpty
        }
    }

    @available(macOS 12.3, *)
    private static func checkWithSCShareableContent() -> Reading {
        let revision: CaptureCatalogRevision? = if #available(macOS 14.0, *) { WindowCaptureScreenshots.revision } else { nil }
        return runWithTimeout { completion in
            SCShareableContent.getExcludingDesktopWindows(true, onScreenWindowsOnly: false) { content, error in
                guard error == nil, let content else {
                    completion(RecordingAccess.denied(error) ? .denied : .unknown)
                    return
                }
                if #available(macOS 14.0, *), let revision {
                    let windows = WindowCaptureScreenshots.indexWindows(content.windows)
                    completion(.granted { WindowCaptureScreenshots.cacheWindows(windows, since: revision) })
                } else {
                    completion(.granted())
                }
            }
        }
    }

    private static func checkWithCGDisplayStream(_ id: CGDirectDisplayID) -> Reading {
        runWithTimeout { completion in
            let stream = CGDisplayStream(dispatchQueueDisplay: id, outputWidth: 1, outputHeight: 1,
                                         pixelFormat: Int32(kCVPixelFormatType_32BGRA), properties: nil, queue: .global()) { _, _, _, _ in }
            completion(stream == nil ? .denied : .granted())
        }
    }

    // CGDisplayStream can hang in its initializer. Timing out must abandon even a late successful answer.
    private static func runWithTimeout(_ block: @escaping (@escaping (Reading) -> Void) -> Void) -> Reading {
        dispatchPrecondition(condition: .notOnQueue(.main))
        let completed = DispatchSemaphore(value: 0)
        let answer = Locked(Reading.unknown)
        BackgroundWork.permissionsSystemCallsQueue.addOperation {
            block { reading in
                answer.snapshot = reading
                completed.signal()
            }
        }
        guard completed.wait(timeout: .now() + 6) == .success else {
            Logger.error { "Screen-recording permission call timed out after 6s" }
            return .unknown
        }
        return answer.snapshot
    }
}
