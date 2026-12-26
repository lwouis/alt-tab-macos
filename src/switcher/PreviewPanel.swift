import Cocoa
#if DEBUG
import IOSurface
#endif

class PreviewPanel: NSPanel, SwitcherAuxiliarySurface {
    private static let previewView = LightImageView()
    private static let borderView = BorderView()
    private static var currentId: CGWindowID?
    private static let shared = PreviewPanel()
    private(set) static var windowId: CGWindowID?

    #if DEBUG
    static var qaWindowId: CGWindowID? { windowId != nil && shared.isVisible ? currentId : nil }

    static var qaPixelSize: CGSize? {
        guard qaWindowId != nil, let contents = previewView.imageLayer.contents else { return nil }
        let value = contents as CFTypeRef
        if CFGetTypeID(value) == CGImage.typeID {
            return unsafeDowncast(value, to: CGImage.self).size()
        }
        if CFGetTypeID(value) == IOSurfaceGetTypeID() {
            let surface = unsafeDowncast(value, to: IOSurfaceRef.self)
            return CGSize(width: IOSurfaceGetWidth(surface), height: IOSurfaceGetHeight(surface))
        }
        return nil
    }
    #endif

    // AppKit can transfer key status to a surviving preview and take focus back from the chosen window.
    override var canBecomeKey: Bool { false }

    // The menu bar would otherwise constrain a preview at the top edge.
    override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect {
        frameRect
    }

    private convenience init() {
        self.init(contentRect: .zero, styleMask: [.nonactivatingPanel, .titled, .fullSizeContentView], backing: .buffered, defer: false)
        applyFloatingPanelChrome()
        titlebarAppearsTransparent = true
        contentView = Self.previewView
        Self.borderView.autoresizingMask = [.width, .height]
        Self.previewView.addSubview(Self.borderView)
        Self.windowId = CGWindowID(exactly: windowNumber)
    }

    static func prepare() { _ = shared }

    static func show(_ id: CGWindowID, _ preview: CALayerContents, _ area: CGRect) {
        guard repositionAndResize(area) else { return hide() }
        if id != currentId {
            previewView.updateContents(preview, area.size)
        }
        if id != currentId || !Self.shared.isVisible {
            if Preferences.previewFadeInAnimation {
                Self.shared.alphaValue = 0
                NSAnimationContext.runAnimationGroup { context in
                    context.duration = 0.3
                    Self.shared.animator().alphaValue = 1
                }
            }
            currentId = id
            Self.shared.order(.below, relativeTo: TilesPanel.shared.windowNumber)
            // When crossing displays, ordering below the switcher alone can put a preview above it for one frame.
            Self.shared.level = NSWindow.Level(rawValue: TilesPanel.shared.level.rawValue - 1)
        }
    }

    static func captureArrived(_ id: CGWindowID?, _ preview: CALayerContents, _ area: CGRect) {
        guard let id else { return }
        if id == currentId && Self.shared.isVisible {
            guard repositionAndResize(area) else { return hide() }
            previewView.updateContents(preview, area.size)
        } else if SwitcherSession.current?.pendingPreviewId == id, Windows.selectedWindow()?.cgWindowId == id {
            WindowThumbnails.previewSelectedIfNeeded()
        }
    }

    static func hide() {
        guard windowId != nil else { return }
        if Self.shared.isVisible { Self.shared.orderOut(nil) }
        guard currentId != nil else { return }
        previewView.releaseImage()
        currentId = nil
    }

    static func clearIfShowing(_ wid: CGWindowID) {
        if currentId == wid {
            previewView.releaseImage()
            currentId = nil
        }
    }

    private static func repositionAndResize(_ area: CGRect) -> Bool {
        guard area.isUsableWindowFrame, let primaryTop = NSScreen.screens.first?.frame.maxY else { return false }
        let frame = NativeWindowSnapshot.topLeftFrame(area, primaryTop: primaryTop)
        guard frame.isUsableWindowFrame else { return false }
        Self.shared.setFrame(frame, display: false)
        SearchDiscoveryHint.shared.refreshAfterVisibleWork()
        return true
    }
}

private class BorderView: NSView {
    override func draw(_ dirtyRect: NSRect) {
        let path = NSBezierPath(rect: bounds)
        path.append(NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 5), xRadius: 5, yRadius: 5).reversed)
        NSColor.systemAccentColor.withAlphaComponent(0.5).setFill()
        path.fill()
    }
}
