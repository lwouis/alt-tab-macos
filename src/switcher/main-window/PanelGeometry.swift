import Cocoa

extension NSWindow {
    /// The switcher has already resized its content view while arranging the tiles. The window's
    /// effective content rect still tells us whether AppKit needs to resize the window itself.
    func setContentSizeIfNeeded(_ size: CGSize) {
        let effective = CGSize(width: ceil(size.width), height: ceil(size.height))
        if contentRect(forFrameRect: frame).size != effective { setContentSize(effective) }
    }

    func setFrameOriginIfNeeded(_ origin: CGPoint) {
        // NSWindow floors origins and rounds content sizes up to whole points, even at 2×.
        let effective = CGPoint(x: floor(origin.x), y: floor(origin.y))
        if frame.origin != effective { setFrameOrigin(effective) }
    }

    func centerInVisibleFrame(_ visible: CGRect) {
        let size = frame.size
        setFrameOriginIfNeeded(CGPoint(x: visible.minX + max(visible.width - size.width, 0) * 0.5,
                                       y: visible.minY + max(visible.height - size.height, 0) * 0.5))
    }
}
