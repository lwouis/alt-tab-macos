import Cocoa
import Sparkle

enum AnnouncementDelivery {
    // Pin the raw 32-byte public key in a reviewed release. No key means no announcements.
    private static let pin: Data? = {
        guard let encoded = Bundle.main.object(forInfoDictionaryKey: "AnnouncementPublicKey") as? String,
              let value = Data(base64Encoded: encoded), value.count == 32 else { return nil }
        return value
    }()
    private static var observedSchedule: String?
    private static var observedAppcast = false
    private static var started = false
    private static let defaults = ProTransitionState.defaults
    private static let historyKey = "announcements.v2.history"
    private static var loading: Task<Void, Never>?
    private static var loadingToken: UInt64 = 0
    private static var generation: UInt64 = 0
    private static var wake: MainQueueAction?
    private static var dismissal: DispatchSourceTimer?
    private static var panel: NSPanel?
    private static var exposureObserver: NSObjectProtocol?
    private static var popover: AnchoredPopover?
    private static var now: Int { Int(Date().timeIntervalSince1970) }

    static func start() {
        dispatchPrecondition(condition: .onQueue(.main))
        PromptActivity.beginSession()
        guard pin != nil, !LicenseManager.shared.isMocked else { return }
        ProPromptHost.cancelAnnouncement = dismiss
        started = true
        appcast(observedAppcast ? observedSchedule : load()?.pending)
    }

    static func profileChanged() {
        dispatchPrecondition(condition: .onQueue(.main))
        guard started else { return }
        cancelDelivery()
        // Wait for the license transaction, without superseding a newer feed.
        let token = generation
        DispatchQueue.main.async {
            guard generation == token else { return }
            appcast(load()?.pending)
        }
    }

    private static func cancelDelivery() {
        generation &+= 1
        loading?.cancel()
        loading = nil
        wake?.cancel()
        wake = nil
        dismiss()
    }

    private static func request(_ id: String?) -> AnnouncementRequest? {
        guard let id, AnnouncementRequest.validID(id),
              let language = Bundle.main.preferredLocalizations.first,
              let audience = LicenseManager.shared.announcementAudience else { return nil }
        return AnnouncementRequest(id: id, language: language.lowercased(), audience: audience)
    }

    private static func load() -> AnnouncementHistory? {
        guard let stored = defaults.object(forKey: historyKey) else { return AnnouncementHistory() }
        guard let bytes = stored as? Data, bytes.count <= 131072 else { return nil }
        return try? JSONDecoder().decode(AnnouncementHistory.self, from: bytes)
    }

    static func appcast(_ encoded: String?) {
        dispatchPrecondition(condition: .onQueue(.main))
        observedAppcast = true
        observedSchedule = encoded
        guard started, let pin, var history = load() else { return }
        let schedule = AnnouncementSchedule.verify(encoded, key: pin, now: now)
        if loading != nil, schedule != nil, history.pending == encoded, loadingToken == generation { return }
        cancelDelivery()
        history.observe(encoded, schedule: schedule)
        guard save(history), history.pending != nil, let schedule else { return }
        plan(schedule, history, generation, initial: true)
    }

    private static func save(_ history: AnnouncementHistory) -> Bool {
        guard let data = try? JSONEncoder().encode(history), data.count <= 131072 else { return false }
        defaults.set(data, forKey: historyKey)
        return true
    }

    private static func ready(_ schedule: AnnouncementSchedule, _ history: AnnouncementHistory) -> Bool {
        // The weekly offer is not an AppKit modal. Wait for the user to finish with Sparkle.
        if App.updaterController?.updater.sessionInProgress == true,
           case .updateAvailable? = App.sparkleDelegate?.cachedResult { return false }
        let date = now
        guard !LicenseManager.shared.isMocked, !ProTransitionManager.shared.hasPendingPrompt,
              schedule.eligible(now: date, moment: PromptActivity.moment(age: date - schedule.preferred),
                                offset: history.offset ?? 0) else { return false }
        let context = ProPromptHost.presentationContext()
        return context.allowsAnnouncement(sameDayException: history.allowsDailyException(
            lastMessage: ProTransitionManager.shared.state.lastMessageDate, now: date))
    }

    private static func plan(_ schedule: AnnouncementSchedule, _ history: AnnouncementHistory,
                             _ token: UInt64, initial: Bool = false) {
        guard token == generation, history.pending != nil else { return }
        let first = history.firstOpportunity(for: schedule)
        guard max(first, now) < schedule.expires else { return }
        let action = MainQueueAction {
            guard token == generation, now < schedule.expires, let pin else { return }
            var next = history
            guard ready(schedule, history), let target = request(schedule.id), let request = target.httpRequest,
                  next.beginRequest(schedule, audience: target.audience, now: now), save(next) else {
                plan(schedule, history, token)
                return
            }
            fetch(schedule, target, request, pin, next, token)
        }
        wake = action
        let delay = max(Double(first - now), initial ? 0 : Double.random(in: 90...150))
        action.schedule(wallDeadline: .now() + delay)
    }

    private static func fetch(_ schedule: AnnouncementSchedule, _ target: AnnouncementRequest,
                              _ request: URLRequest, _ pin: Data, _ history: AnnouncementHistory, _ token: UInt64) {
        loadingToken = token
        loading = Task.detached(priority: .utility) {
            do {
                let transport = AnnouncementTransport()
                guard let data = try await transport.download(request, limit: AnnouncementFile.maxBytes),
                      let file = AnnouncementFile.verify(data, key: pin, request: target, now: now),
                      schedule.permits(file.schedule) else {
                    await MainActor.run {
                        guard generation == token else { return }
                        loading = nil
                        var next = history
                        next.decline(schedule, now: now)
                        _ = save(next)
                    }
                    return
                }
                var images = [String: CGImage]()
                for digest in Set(file.announcement.pages.compactMap(\.image)) {
                    try Task.checkCancellation()
                    guard let image = try await transport.read(digest) else { throw URLError(.cannotDecodeContentData) }
                    images[digest] = image
                }
                let verified = images
                await MainActor.run {
                    guard generation == token else { return }
                    loading = nil
                    present(file, verified, schedule, history, target, token)
                }
            } catch {
                await MainActor.run {
                    guard generation == token else { return }
                    loading = nil
                    plan(schedule, history, token)
                }
            }
        }
    }

    private static func present(_ file: AnnouncementFile, _ images: [String: CGImage], _ schedule: AnnouncementSchedule,
                                _ stored: AnnouncementHistory, _ target: AnnouncementRequest, _ token: UInt64) {
        let item = file.announcement
        func canShow() -> Bool {
            token == generation && request(target.id) == target && ready(schedule, stored)
        }
        // A missed opportunity or an unacknowledged popover can retry within the same budget.
        plan(schedule, stored, token)
        guard (item.layout == .window || Menubar.statusItem?.isVisible == true), canShow() else { return }
        func shown() {
            guard generation == token else { return }
            wake?.cancel()
            var history = stored
            let date = now
            guard date < file.expires, history.reserve(item, now: date), save(history) else { dismiss(); return }
            ProTransitionManager.shared.state.recordMessage(at: Date(timeIntervalSince1970: Double(date)))
            scheduleDismissal(at: file.expires, for: token)
        }
        let screen = item.layout == .popover ? Menubar.statusItem?.button?.window?.screen : NSScreen.main
        guard let visible = screen?.visibleFrame else { return }
        let maximum = NSSize(width: visible.width - 40, height: visible.height - 80)
        let content = AnnouncementView(item, maximum: maximum, images: images) { link in
            guard token == generation else { return }
            dismiss()
            if let link, now < file.expires, request(target.id) == target,
               let url = URL(string: "https://alt-tab.app" + link.path) {
                NSWorkspace.shared.open(url)
            }
        }
        guard content.controlsFit else { return }
        guard canShow() else { return }
        switch item.layout {
        case .popover:
            let bubble = AnchoredPopover()
            popover = bubble
            bubble.takesKeyboardFocus = false
            bubble.dismissesOnEscapeAndOutsideClick = true
            // The anchor can disappear, or work can resume while AppKit is positioning.
            bubble.acknowledgesUserDismissal = true
            bubble.present(content, from: Menubar.statusItem, canPresent: {
                canShow()
            }, onShown: shown)
        case .window:
            let window = NSPanel(contentRect: content.bounds, styleMask: [.titled, .closable, .nonactivatingPanel, .fullSizeContentView],
                                 backing: .buffered, defer: false)
            panel = window
            window.isReleasedWhenClosed = false
            window.hidesOnDeactivate = false
            window.title = "AltTab"
            window.titlebarAppearsTransparent = true
            window.titleVisibility = .hidden
            window.contentView = content
            window.center()
            // Raise once at the normal level without taking keyboard focus. A panel
            // can be ordered on screen but entirely covered by another application.
            window.orderFrontRegardless()
            guard panel === window, token == generation else { return }
            // AppKit can first report a new window as occluded even on an empty
            // desktop. Wait for its notification, with one last check if none comes.
            let check = { [weak window] (deadlineReached: Bool) in
                guard let window, panel === window, token == generation, exposureObserver != nil else { return }
                if window.isVisible && window.occlusionState.contains(.visible) {
                    stopObservingExposure()
                    shown()
                } else if deadlineReached {
                    dismiss()
                }
            }
            exposureObserver = NotificationCenter.default.observeOnMain(NSWindow.didChangeOcclusionStateNotification,
                                                                         object: window) { check(false) }
            check(false)
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { check(true) }
        }
    }

    private static func scheduleDismissal(at expiry: Int, for token: UInt64) {
        // asyncAfter can add tens of seconds of leeway to a ten-minute delay.
        let limit = DispatchWallTime(timespec: timespec(tv_sec: expiry, tv_nsec: 0))
        let timer = DispatchSource.makeTimerSource(flags: .strict, queue: .main)
        timer.setEventHandler {
            if generation == token { dismiss() }
        }
        timer.schedule(wallDeadline: min(.now() + 600, limit), leeway: .nanoseconds(0))
        dismissal?.cancel()
        dismissal = timer
        timer.activate()
    }

    private static func stopObservingExposure() {
        guard let exposureObserver else { return }
        NotificationCenter.default.removeObserver(exposureObserver)
        self.exposureObserver = nil
    }

    static func dismiss() {
        dismissal?.cancel()
        dismissal = nil
        stopObservingExposure()
        panel?.close()
        panel = nil
        popover?.close()
        popover = nil
    }
}
