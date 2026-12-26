import Cocoa

enum WindowThumbnails {
    static func discardCaptures() {
        if #available(macOS 14.0, *) { WindowCaptureScreenshots.invalidate() }
        ActiveWindowCaptures.discardWaiting()
        SwitcherSession.current?.opening.viewport.clear()
        Windows.discardCaptures()
        SwitcherSession.current?.discardPreviewFrames()
        PreviewPanel.hide()
        for view in TilesView.recycledViews { view.releaseThumbnail() }
        if let session = SwitcherSession.current { App.requestPresentation(.layout, for: session) }
    }

    static func previewSelectedIfNeeded() {
        guard let session = SwitcherSession.current else { return PreviewPanel.hide() }
        session.pendingPreviewId = nil
        guard session.gridIsPresented, ScreenRecordingPermission.permit != nil,
              Preferences.effectivePreviewSelectedWindow(session.shortcutIndex),
              let window = Windows.selectedWindow(), let id = window.cgWindowId else { return PreviewPanel.hide() }
        guard TilesPanel.shared.isKeyWindow,
              let preview = session.previewFrame(id) ?? window.thumbnail,
              let area = preview.area ?? window.frame else {
            session.pendingPreviewId = id
            return PreviewPanel.hide()
        }
        PreviewPanel.show(id, preview.contents, area)
    }

    static let screenshotThrottler = ThrottlerWithKey<CaptureDiscoveryKey>(delayInMs: 200)
    private static let focusedCaptureThrottler = WindowThrottler(delayInMs: 800)

    static func forget(_ wid: CGWindowID) {
        SwitcherSession.current?.opening.viewport.forget(wid)
        SwitcherSession.current?.forgetPreview(wid)
        focusedCaptureThrottler.cancel(wid)
        screenshotThrottler.removeEntry(withKey: CaptureDiscoveryKey(wid: wid, fullRes: false))
        screenshotThrottler.removeEntry(withKey: CaptureDiscoveryKey(wid: wid, fullRes: true))
    }

    // A tab can no longer be captured once it moves behind a sibling. Keep its last frontmost image through discovery.
    static func captureFocusedInBackground(_ window: Window) {
        guard !SwitcherSession.isActive, let wid = window.cgWindowId, wid != CGWindowID(bitPattern: -1) else { return }
        focusedCaptureThrottler.run(wid) {
            refreshAsync([window], force: true)
        }
    }

    static func captureScaleFactor(_ window: Window) -> CGFloat {
        if let screenId = window.screenId, let screen = Screens.all[screenId] {
            return screen.backingScaleFactor
        }
        return NSScreen.preferred?.backingScaleFactor ?? 1
    }

    static func deferCaptureUntilRestoreEnds(_ window: Window) {
        let delay = window.captureRecovery.beginRestore()
        scheduleCapture(window, delay)
    }

    private static func scheduleCapture(_ window: Window, _ delay: CaptureRecovery.Delay) {
        guard let id = window.cgWindowId else { return }
        DispatchQueue.main.asyncAfter(deadline: .now() + delay.seconds) { [weak window] in
            guard let window, Windows.byWindowId[id] === window, window.captureRecovery.resume(delay) else { return }
            refreshAsync([window])
        }
    }

    static func isPartialFrame(_ window: Window, _ contents: CALayerContents, for use: CaptureUse) -> Bool {
        // CGSHWCaptureWindowList selects its own output dimensions on older systems.
        guard #available(macOS 26.0, *), let size = window.size,
              let expected = CapturePixels(size, scale: captureScaleFactor(window), for: use) else { return false }
        return expected.isPartial(contents.size)
    }

    static func acceptCapture(_ window: Window, _ contents: CALayerContents) -> Bool {
        let partial = isPartialFrame(window, contents, for: .thumbnail(limit: TilesPanel.maxPossibleThumbnailSize))
        switch window.captureRecovery.receive(partial: partial) {
        case .accept: return true
        case .wait: return false
        case .retry(let delay):
            scheduleCapture(window, delay)
            return false
        }
    }

    struct Request {
        let window: Window
        let id: CGWindowID
        let ticket: CaptureRecovery.Ticket
        let use: CaptureUse

        init?(_ window: Window, _ use: CaptureUse) {
            guard let id = window.cgWindowId, WindowNumber.isValid(id), Windows.byWindowId[id] === window,
                  use.isCurrent(for: id, session: SwitcherSession.activeId), let ticket = window.captureRecovery.ticket() else { return nil }
            self.window = window
            self.id = id
            self.ticket = ticket
            self.use = use
        }
    }

    static func refreshAsync(_ windows: [Window], force: Bool = false) {
        guard !windows.isEmpty, ScreenRecordingPermission.permit != nil, !ScreenLockEvents.isScreenLocked,
              Preferences.captureWindowsInBackground || SwitcherSession.isActive || force else { return }
        let use = CaptureUse.thumbnail(limit: TilesPanel.maxPossibleThumbnailSize)
        send(windows.compactMap { Request($0, use) })
    }

    static func refreshViewport() {
        guard let session = SwitcherSession.current, session.gridIsPresented,
              ScreenRecordingPermission.permit != nil, !ScreenLockEvents.isScreenLocked,
              !Appearance.layout.hideThumbnails || Preferences.effectivePreviewSelectedWindow(session.shortcutIndex) else { return }
        let entered = session.opening.viewport.move(to: TilesView.windowIdsAroundViewport())
        guard !entered.isEmpty else { return }
        let limit = TilesPanel.maxPossibleThumbnailSize
        send(entered.compactMap { ticket in
            guard let window = Windows.byWindowId[ticket.wid] else { return nil }
            return Request(window, .thumbnail(limit: limit, ticket: ticket))
        })
    }

    private static func send(_ requests: [Request]) {
        guard !requests.isEmpty else { return }
        // ScreenCaptureKit crashes on teardown on macOS 14 and leaks on macOS 15 (#5190).
        if #available(macOS 26.0, *) {
            WindowCaptureScreenshots.oneTimeScreenshots(requests)
        } else {
            WindowCaptureScreenshotsPrivateApi.oneTimeScreenshots(requests)
        }
    }

    // Full resolution for the whole grid can wedge system-wide capture (#5861). Earlier macOS versions already return full-size thumbnails.
    static func fetchPreviewFrames() {
        guard #available(macOS 26.0, *), let session = SwitcherSession.current,
              ScreenRecordingPermission.permit != nil, !ScreenLockEvents.isScreenLocked,
              Preferences.effectivePreviewSelectedWindow(session.shortcutIndex) else { return }
        let selected = Windows.selectedWindow()?.cgWindowId
        send(Windows.selectedNeighborhoodIds().compactMap { id in
            guard !session.hasPreviewFrame(id), let window = Windows.byWindowId[id] else { return nil }
            return Request(window, .preview(session: session.previewCaptureId, selected: id == selected))
        })
    }
}
