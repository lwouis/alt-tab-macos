import Foundation

enum PermissionGuideLayout {
    /// WindowServer and AppKit both report points. Their Y axes meet at the top of the menu-bar display,
    /// even when the Settings window is on a display above or to the left of it.
    static func appKitFrame(_ bounds: CGRect, primaryTop: CGFloat) -> CGRect {
        CGRect(x: bounds.minX, y: primaryTop - bounds.maxY, width: bounds.width, height: bounds.height)
    }

    static func screen(for window: CGRect, in frames: [CGRect]) -> Int? {
        frames.indices.filter { frames[$0].intersects(window) }.max {
            area(frames[$0].intersection(window)) < area(frames[$1].intersection(window))
        }
    }

    private static func area(_ rect: CGRect) -> CGFloat { rect.width * rect.height }

    // Before consent the pane title can be withheld. Sidebar selection or toolbar navigation
    // invalidates the current request even when Settings reuses the same window number.
    static func leavesPermissionList(at point: CGPoint, frame: CGRect, rightToLeft: Bool) -> Bool {
        guard frame.contains(point) else { return false }
        let x = rightToLeft ? frame.maxX - point.x : point.x - frame.minX
        let y = frame.maxY - point.y
        let sidebar = min(250, frame.width * 0.34)
        if y < 52 { return x >= sidebar - 32 && x <= sidebar + 64 }
        return x < sidebar
    }

    enum Side { case above, below, left, right }

    // On the 27.3 English empty-list pane the plus is 263.5 pt from the leading edge
    // and 208 pt from the top. The minus is one 25-pt button farther along the toolbar.
    static func listControl(in window: CGRect, removing: Bool, rightToLeft: Bool) -> CGRect {
        let leading: CGFloat = removing ? 288.5 : 263.5
        let x = rightToLeft ? window.maxX - leading : window.minX + leading
        return CGRect(x: x - 5, y: window.maxY - 208 - 8, width: 10, height: 16)
    }

    static func directionalFrame(_ frame: CGRect, in bounds: CGRect, rightToLeft: Bool) -> CGRect {
        guard rightToLeft else { return frame }
        return CGRect(x: bounds.minX + bounds.maxX - frame.maxX, y: frame.minY, width: frame.width, height: frame.height)
    }

    static func reviewAnchors(around sheet: CGRect, rightToLeft: Bool) -> [(Side, CGRect)] {
        let right = (Side.right, CGRect(x: sheet.maxX + 2, y: sheet.midY - 0.5, width: 1, height: 1))
        let left = (Side.left, CGRect(x: sheet.minX - 3, y: sheet.midY - 0.5, width: 1, height: 1))
        return [rightToLeft ? left : right, rightToLeft ? right : left,
                (.below, CGRect(x: sheet.midX - 0.5, y: sheet.minY - 3, width: 1, height: 1)),
                (.above, CGRect(x: sheet.midX - 0.5, y: sheet.maxY + 2, width: 1, height: 1))]
    }

    static func fits(_ size: CGSize, near target: CGRect, in screen: CGRect, on side: Side) -> Bool {
        let room = screen.insetBy(dx: 8, dy: 8)
        guard screen.intersects(target), size.width <= room.width, size.height <= room.height else { return false }
        let arrow: CGFloat = 8
        switch side {
        case .above: return target.maxY + arrow + size.height <= room.maxY
        case .below: return target.minY - arrow - size.height >= room.minY
        case .left: return target.minX - arrow - size.width >= room.minX
        case .right: return target.maxX + arrow + size.width <= room.maxX
        }
    }

}

struct PermissionGuideStages {
    enum Stage { case list, existingEntry, picker, scope, limited, review, recording, later }

    private var choiceID: UInt32?
    private var choiceSize: CGSize?
    private var limitedID: UInt32?

    mutating func stage(step: PermissionFlow.Step, id: UInt32, size: CGSize, windowCount: Int, isPicker: Bool, recordingGrantAlert: Bool = false) -> Stage? {
        if step == .screenRecording {
            if windowCount == 2 && recordingGrantAlert { return .later }
            return windowCount == 1 ? .recording : nil
        }
        if windowCount == 1 {
            self = Self()
            return .list
        }
        if isPicker { return windowCount == 2 ? .picker : nil }
        // 27.3 presents authentication over the review, or directly over the list for removal.
        // Leave password entry entirely to macOS, including while its secure field is gaining focus.
        guard windowCount == 2, size.width >= 340 else { return nil }
        // Settings briefly returns to the list between Choose Apps and its 460-point editor.
        // Opening an existing row's info button also reaches the editor without a scope sheet.
        if limitedID == id || abs(size.width - 460) <= 1 {
            limitedID = id
            return .limited
        }
        if let choiceID, choiceID != id, let choiceSize, size.width < choiceSize.width {
            limitedID = id
            return .limited
        }
        if choiceID != id {
            choiceID = id
            choiceSize = size
        }
        // The scope choice becomes a taller review in the same window. Compare to the initial
        // sheet in the user's language. A tall first snapshot also covers resuming on the review.
        if size.height > size.width || (choiceSize.map { size.width == $0.width && size.height > $0.height * 1.22 } ?? false) {
            return .review
        }
        return .scope
    }
}
