import Foundation

struct ApplicationState: Equatable {
    let pid: pid_t
    let bundleIdentifier: String?
    let localizedName: String?
    var isHidden: Bool
}

enum ApplicationPidResolver {
    // LaunchServices can report -1 even for a running app. Xcode 27 Device Hub re-execs in place and has a usable PID only through WindowServer.
    static func resolve(discoveredPid: pid_t?, reportedPid: pid_t) -> pid_t? {
        if let discoveredPid, discoveredPid > 0 { return discoveredPid }
        return reportedPid > 0 ? reportedPid : nil
    }
}

extension ProcessDirectory {
    func pid(reported: pid_t, matching matches: (App) -> Bool) -> pid_t? {
        let candidate = self[reported]
        if let candidate, matches(candidate) { return reported }
        let known = ordered.first(where: matches)
        guard candidate == nil || known != nil else { return nil }
        return ApplicationPidResolver.resolve(discoveredPid: known?.process.pid, reportedPid: reported)
    }
}

struct ApplicationIconCache<Image> {
    final class Request {
        let width: CGFloat
        fileprivate init(_ width: CGFloat) { self.width = width }
    }

    private var pending: Request?
    private(set) var rendered: (image: Image, sourcePixels: Int)?

    mutating func begin(width: CGFloat, refresh: Bool) -> Request? {
        guard width >= 1, width.isFinite, width <= CGFloat(Int32.max), refresh || rendered == nil,
              pending?.width != width else { return nil }
        let request = Request(width)
        pending = request
        return request
    }

    mutating func finish(_ request: Request, _ result: (image: Image, sourcePixels: Int)?) {
        guard pending === request else { return }
        pending = nil
        if let result { rendered = result }
    }
}

enum ApplicationAdmissionEvidence: Equatable {
    case discovery
    case attention
}

enum ApplicationKind {
    case application, interactiveService, backgroundService, windowManager, exited, unclassified

    // Wallpaper and Stage Manager surfaces pass the physical window filter. Asking WindowManager for their AX elements costs three 250 ms scans.
    static let windowManagerBundleId = "com.apple.WindowManager"

    func accepts(_ evidence: ApplicationAdmissionEvidence) -> Bool {
        switch self {
        case .application, .interactiveService, .unclassified: true
        case .backgroundService: evidence == .attention
        case .windowManager, .exited: false
        }
    }
}

struct ApplicationInspections<Owner: Hashable> {
    final class Request {
        let pid: pid_t
        let owner: Owner
        let bundleId: String?

        fileprivate init(_ owner: Owner, _ pid: pid_t, _ bundleId: String?) {
            self.pid = pid
            self.owner = owner
            self.bundleId = bundleId
        }
    }

    private struct Entry {
        let request: Request
        var refusal: ApplicationKind?
    }

    private var entries = [pid_t: Entry]()

    func recorded(_ owner: Owner, pid: pid_t, bundleId: String?) -> ApplicationKind? {
        guard let entry = entries[pid], entry.request.owner == owner, entry.request.bundleId == bundleId else { return nil }
        return entry.refusal
    }

    mutating func begin(_ owner: Owner, pid: pid_t, bundleId: String?) -> Request {
        let request = Request(owner, pid, bundleId)
        entries[pid] = Entry(request: request)
        return request
    }

    mutating func finish(_ request: Request, _ kind: ApplicationKind, evidence: ApplicationAdmissionEvidence) -> Bool {
        guard let entry = entries[request.pid], entry.request === request, entry.refusal == nil else { return false }
        let accepted = kind.accepts(evidence)
        if !accepted && kind != .exited {
            entries[request.pid]?.refusal = kind
        } else {
            entries[request.pid] = nil
        }
        return accepted
    }

    mutating func forget(_ owners: Set<Owner>) {
        guard !owners.isEmpty else { return }
        for (pid, entry) in entries where owners.contains(entry.request.owner) { entries[pid] = nil }
    }
}

struct ApplicationWindows<Window: AnyObject> {
    enum PlaceholderChange { case insert, remove, none }

    private struct Placeholder {
        weak var tile: Window?
        weak var displacedFocus: Window?
    }

    private(set) var ids = Set<UInt32>()
    private var fallback: Placeholder?
    var placeholder: Window? { fallback?.tile }

    mutating func insert(id: UInt32) {
        let inserted = ids.insert(id).inserted
        precondition(inserted)
    }

    mutating func insert(placeholder window: Window, displacing focus: Window?) {
        precondition(placeholder == nil)
        fallback = Placeholder(tile: window, displacedFocus: focus)
    }

    func returningFocus(for identity: WindowIdentity, owner: ProcessGeneration, frontmost: pid_t?,
                        in windows: [UInt32: Window]) -> Window? {
        guard placeholder != nil, let previous = fallback?.displacedFocus, ids.count == 1,
              frontmost == owner.pid, identity.process == owner,
              ids.contains(identity.wid), windows[identity.wid] === previous else { return nil }
        return previous
    }

    mutating func remove(id: UInt32) {
        ids.remove(id)
    }

    mutating func remove(placeholder window: Window) {
        if placeholder === window { fallback = nil }
    }

    func hasWindow(otherThan id: UInt32) -> Bool {
        ids.count > 1 || (ids.count == 1 && !ids.contains(id))
    }

    func placeholderChange(isRegular: Bool, isTerminated: Bool, isPhantom: (UInt32) -> Bool) -> PlaceholderChange {
        if isRegular, !isTerminated, ids.allSatisfy(isPhantom) {
            return placeholder == nil ? .insert : .none
        }
        return placeholder == nil ? .none : .remove
    }
}
