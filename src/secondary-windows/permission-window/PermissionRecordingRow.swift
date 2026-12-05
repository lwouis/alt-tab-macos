import Cocoa

enum PermissionRecordingRow {
    static func switchFrame(pid: pid_t, windowID: CGWindowID, bounds: CGRect, pane: String) -> CGRect? {
        let app = AXUIElementCreateApplication(pid)
        guard let window = (try? app.attributes([kAXWindowsAttribute]))?.windows?.first(where: { (try? $0.cgWindowId()) == windowID }),
              (try? window.attributes([kAXTitleAttribute]))?.title == pane else { return nil }
        return find(in: window, pane: pane, insideList: false, viewport: bounds)
    }

    // The screen and audio-only sections both use "<app>_Toggle". Only the group following
    // the screen-recording heading contains the switch that grants window previews.
    private static func find(in node: AXUIElement, pane: String, insideList: Bool, viewport: CGRect) -> CGRect? {
        guard let children = (try? node.attributes([kAXChildrenAttribute]))?.children else { return nil }
        var followsHeading = false
        for child in children {
            guard let item = try? child.attributes([kAXRoleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute]) else { continue }
            switch item.role {
            case kAXHeadingRole:
                followsHeading = item.description == pane
            case kAXCheckBoxRole where insideList && item.identifier == App.name + "_Toggle":
                guard let frame = frame(of: child), viewport.contains(frame) else { continue }
                return frame
            case kAXScrollAreaRole:
                guard let frame = frame(of: child) else { continue }
                let clip = viewport.intersection(frame)
                if !clip.isEmpty, let target = find(in: child, pane: pane, insideList: insideList, viewport: clip) { return target }
            case kAXOutlineRole where insideList:
                // AXChildren includes offscreen rows and the duplicate AXColumn representation.
                let rows = try? child.attributes([kAXVisibleRowsAttribute, kAXChildrenAttribute])
                for row in rows?.visibleRows ?? rows?.children ?? [] {
                    if let target = find(in: row, pane: pane, insideList: true, viewport: viewport) { return target }
                }
            case kAXGroupRole, kAXSplitGroupRole, kAXCellRole:
                if followsHeading && item.role == kAXGroupRole {
                    return find(in: child, pane: pane, insideList: true, viewport: viewport)
                }
                if let target = find(in: child, pane: pane, insideList: insideList, viewport: viewport) { return target }
            default: continue
            }
        }
        return nil
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let item = try? element.attributes([kAXPositionAttribute, kAXSizeAttribute]),
              let origin = item.position, let size = item.size, size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
