import Cocoa

enum PermissionRecordingRow {
    static func switchFrame(pid: pid_t, windowID: CGWindowID, bounds: CGRect, pane: String) -> CGRect? {
        guard let app = RemoteAXProcess(pid)?.application else { return nil }
        guard let window = (try? app.attributes([kAXWindowsAttribute]))?.windows?.first(where: { (try? $0.cgWindowId()) == windowID }),
              (try? window.attributes([kAXTitleAttribute]))?.title == pane else { return nil }
        let list = PermissionRecordingList<AXUIElement>(
            item: { element in
                guard let row = try? element.attributes([kAXRoleAttribute, kAXDescriptionAttribute, kAXIdentifierAttribute]) else { return .other }
                switch row.role {
                case kAXHeadingRole: return .heading(matchesPane: row.description == pane)
                case kAXCheckBoxRole where row.identifier == App.name + "_Toggle": return .appSwitch
                case kAXGroupRole: return .group
                case kAXSplitGroupRole, kAXCellRole: return .container
                case kAXScrollAreaRole: return .scroll
                case kAXOutlineRole: return .outline
                default: return .other
                }
            },
            children: { (try? $0.attributes([kAXChildrenAttribute]))?.children ?? [] },
            visibleRows: { element in
                // AXChildren includes offscreen rows and the duplicate AXColumn representation.
                let rows = try? element.attributes([kAXVisibleRowsAttribute, kAXChildrenAttribute])
                return rows?.visibleRows ?? rows?.children ?? []
            },
            frame: frame(of:))
        return list.switchFrame(in: window, viewport: bounds)
    }

    private static func frame(of element: AXUIElement) -> CGRect? {
        guard let item = try? element.attributes([kAXPositionAttribute, kAXSizeAttribute]),
              let origin = item.position, let size = item.size, size.width > 0, size.height > 0 else { return nil }
        return CGRect(origin: origin, size: size)
    }
}
