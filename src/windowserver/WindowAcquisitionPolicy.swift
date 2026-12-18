import Cocoa

/// How to obtain an `AXUIElement` for a WindowServer-discovered wid. SLS discovery yields wids cheaply, but
/// subrole/title/tabs and the raise/minimize/close/fullscreen actions still need an AX element, and there is
/// NO wid→element API (RE-confirmed: the AX↔wid bridge is one-directional), so elements are acquired by
/// enumerate-and-match (then cached). This enum names the two acquisition routes; `WindowElementAcquisition`
/// executes one for an event or inventory batch belonging to one process.
enum WindowAcquisitionPolicy {
    /// How to get the AX element for a newly-discovered wid.
    enum Route: Equatable {
        case currentSpaceViaApplicationWindows  // cheap: one batched read of the app's published windows, match by wid
        case otherSpaceViaBruteForce            // _AXUIElementCreateWithRemoteToken enumeration, targeted + cached
    }

    /// The scheduler keeps only the last pending request per key. A partial overlap
    /// must not supersede a batch, and closing one window cannot cancel its siblings.
    static func discoveryKey(_ pid: pid_t, _ requested: Set<CGWindowID>) -> String {
        if requested.count == 1, let wid = requested.first { return "wid-\(wid)-acquire" }
        return "pid-\(pid)-acquire-" + requested.sorted().map(String.init).joined(separator: ",")
    }

    struct Published<Element> {
        var requested = [CGWindowID: Element]()
        var unlisted = [CGWindowID: Element]()
    }

    /// Finder can publish every minimized tab through AX while only its selected window appears
    /// in a Space. Keep the extra candidates separate so they cannot mask a missing requested ID.
    static func matchPublished<Element>(_ elements: [Element], requested: Set<CGWindowID>,
                                        inventory: Set<CGWindowID>? = nil,
                                        readID: (Element) -> CGWindowID?) -> Published<Element> {
        var result = Published<Element>()
        for element in elements {
            guard inventory != nil || result.requested.count < requested.count else { break }
            guard let id = readID(element), id != 0 else { continue }
            if requested.contains(id) {
                if result.requested[id] == nil { result.requested[id] = element }
            } else if let inventory, !inventory.contains(id), result.unlisted[id] == nil {
                result.unlisted[id] = element
            }
        }
        return result
    }

    /// Finder on macOS 27.3 publishes its minimized inactive tabs as AXDialog. Only accept that
    /// subrole from the app's own list for a missing tab title, with independent Space evidence.
    static func isMinimizedTab(_ row: WsRawWindow, pid: pid_t, role: String?, subrole: String?, spaces: [UInt64]?) -> Bool {
        row.pid == pid && row.parentWid == 0 && role == kAXWindowRole &&
            (subrole == kAXDialogSubrole || subrole == kAXStandardWindowSubrole) &&
            WsWindowState.isMinimized(row) && !WsWindowState.isVisible(row) && spaces?.isEmpty == true
    }
}
