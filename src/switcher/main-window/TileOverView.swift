import Cocoa

class TileOverView: FlippedView {
    private let windowControlButtons = [
        TrafficLightButton(.quit, NSLocalizedString("Quit app", comment: "")),
        TrafficLightButton(.close, NSLocalizedString("Close window", comment: "")),
        TrafficLightButton(.miniaturize, NSLocalizedString("Minimize/Deminimize window", comment: "")),
        TrafficLightButton(.fullscreen, NSLocalizedString("Fullscreen/Defullscreen window", comment: "")),
    ]

    private(set) var controlledWindow: Window?
    var isShowingWindowControls: Bool { controlledWindow != nil }
    weak var scrollView: ScrollView?
    weak var previousTarget: TileView?
    private var previousHoveredButton: TrafficLightButton?

    // periphery:ignore - AppKit private overrides, found by the ObjC runtime rather than called
    @objc func _windowChangedKeyState() {}
    // periphery:ignore - AppKit private overrides, found by the ObjC runtime rather than called
    @objc func _layoutSubtreeWithOldSize(_ oldSize: NSSize) {}

    convenience init() {
        self.init(frame: .zero)
        wantsLayer = true
        layer?.masksToBounds = false
        for button in windowControlButtons {
            addSubview(button)
            button.onAction = { [weak self, weak button] _ in
                if let button { self?.perform(button) }
            }
            button.isHidden = true
        }
    }

    override func hitTest(_ point: NSPoint) -> NSView? {
        findButton(point)
    }

    private var hoveredWindow: Window? {
        guard let window = controlledWindow, let session = SwitcherSession.current,
              window.id == session.hoveredTarget, let index = session.hoveredIndex,
              Windows.list.indices.contains(index), Windows.list[index] === window else { return nil }
        return window
    }

    func perform(_ button: TrafficLightButton) {
        guard let window = hoveredWindow, !button.isHidden, button.isAvailable(for: window) else { return }
        button.perform(on: window)
    }

    func updateHover(at screenPoint: CGPoint) {
        guard let scrollView, !scrollView.isCurrentlyScrolling, !TilesView.hasMarkedText(), !ContextMenuEvents.isMenuOpen else { return }
        let location = convert(TilesPanel.shared.convertPoint(fromScreen: screenPoint), from: nil)
        let newTarget = SearchDiscoveryHint.shared.contains(screenPoint) ? nil : findTarget(location)
        if let target = newTarget ?? previousTarget {
            target.render()
            if let icons = target.statusIcons {
                let statusFrame = target.convert(icons.frame, to: superview)
                if statusFrame.contains(location) { icons.ensureTooltipsInstalled() }
            }
        }
        guard newTarget !== previousTarget || newTarget?.window_?.id != SwitcherSession.current?.hoveredTarget else {
            updateButtonHover(location)
            return
        }
        caTransaction {
            if let newTarget {
                newTarget.mouseMoved()
                showWindowControls(for: newTarget)
            } else {
                resetHoveredWindow()
            }
            previousTarget = newTarget
            updateButtonHover(location)
        }
    }

    func findButton(_ location: NSPoint) -> TrafficLightButton? {
        guard hoveredWindow != nil else { return nil }
        for button in windowControlButtons where !button.isHidden {
            if button.bounds.contains(button.convert(location, from: self)) { return button }
        }
        return nil
    }

    private func updateButtonHover(_ location: NSPoint) {
        let newHoveredButton = findButton(location)
        guard newHoveredButton !== previousHoveredButton else { return }
        if let old = previousHoveredButton {
            old.isMouseOver = false
            old.needsDisplay = true
        }
        if let new = newHoveredButton {
            new.isMouseOver = true
            new.needsDisplay = true
        }
        previousHoveredButton = newHoveredButton
    }

    func findTarget(_ location: NSPoint) -> TileView? {
        TilesView.tile(at: location)
    }

    func resetHoveredWindow() {
        previousTarget = nil
        guard let session = SwitcherSession.current, session.hoveredTarget != nil else { return hideWindowControls() }
        session.clearHover()
        App.requestPresentation(.selection, for: session)
        hideWindowControls()
    }

    func showWindowControls(for view: TileView) {
        guard Preferences.effectiveAppearanceStyle(SwitcherSession.activeShortcutIndex) == .thumbnails else { hideWindowControls(); return }
        let shouldShow = !Preferences.hideColoredCircles && !Appearance.layout.hideThumbnails
        guard shouldShow, let window = view.window_ else { hideWindowControls(); return }
        view.render()
        controlledWindow = window
        let thumbnailOrigin = NSPoint(
            x: view.frame.origin.x + view.thumbnail.frame.origin.x,
            y: view.frame.origin.y + view.thumbnail.frame.origin.y
        )
        let thumbnailWidth = view.thumbnail.frame.width
        var xOffset = CGFloat(3)
        var yOffset = CGFloat(2)
        for button in windowControlButtons {
            let shouldHide = !button.isAvailable(for: window)
            if button.isHidden != shouldHide { button.isHidden = shouldHide }
            if button.type == .fullscreen { button.showsExitFullscreen = window.isFullscreen }
            button.moveIfNeeded(x: thumbnailOrigin.x + xOffset, y: thumbnailOrigin.y + yOffset)
            xOffset += TrafficLightButton.size + TrafficLightButton.spacing
            if xOffset + TrafficLightButton.size > thumbnailWidth {
                xOffset = 3
                yOffset += TrafficLightButton.size + TrafficLightButton.spacing
            }
        }
    }

    func hideWindowControls() {
        guard isShowingWindowControls else { return }
        controlledWindow = nil
        if let old = previousHoveredButton {
            old.isMouseOver = false
            old.needsDisplay = true
            previousHoveredButton = nil
        }
        for button in windowControlButtons {
            button.isHidden = true
        }
    }
}
