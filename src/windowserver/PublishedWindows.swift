import Cocoa
import ApplicationServices.HIServices.AXValue

let kAXStatusLabelAttribute = "AXStatusLabel"

struct AXAttributes {
    private let keys: [String]
    private let values: [CFTypeRef]

    init(_ keys: [String], _ values: [CFTypeRef]) {
        self.keys = keys
        self.values = values
    }

    var semantic: SemanticReading {
        SemanticReading(title: titleRead, subrole: subroleRead, role: roleRead, main: read(kAXMainAttribute, CFBooleanGetTypeID()))
    }

    var titleRead: Lookup<String> { read(kAXTitleAttribute, CFStringGetTypeID()) }
    var roleRead: Lookup<String> { read(kAXRoleAttribute, CFStringGetTypeID()) }
    var subroleRead: Lookup<String> { read(kAXSubroleAttribute, CFStringGetTypeID()) }
    var statusLabel: Lookup<String> { read(kAXStatusLabelAttribute, CFStringGetTypeID()) }
    var focusedRead: Lookup<AXUIElement> { read(kAXFocusedWindowAttribute, AXUIElementGetTypeID()) }
    var mainRead: Lookup<AXUIElement> { read(kAXMainWindowAttribute, AXUIElementGetTypeID()) }
    var title: String? { titleRead.value }
    var role: String? { roleRead.value }
    var subrole: String? { subroleRead.value }
    var identifier: String? { read(kAXIdentifierAttribute, CFStringGetTypeID()).value }
    var description: String? { read(kAXDescriptionAttribute, CFStringGetTypeID()).value }
    var appIsRunning: Lookup<Bool> { read(kAXIsApplicationRunningAttribute, CFBooleanGetTypeID()) }
    var url: URL? { read(kAXURLAttribute, CFURLGetTypeID()).value }
    var closeButton: AXUIElement? { read(kAXCloseButtonAttribute, AXUIElementGetTypeID()).value }
    var visibleRows: [AXUIElement]? { elements(kAXVisibleRowsAttribute) }
    var windows: [AXUIElement]? { elements(kAXWindowsAttribute) }
    var children: [AXUIElement]? { elements(kAXChildrenAttribute) }
    var focusedWindow: AXUIElement? { focusedRead.value }
    var mainWindow: AXUIElement? { mainRead.value }

    var position: CGPoint? {
        guard let value = axValue(kAXPositionAttribute, .cgPoint) else { return nil }
        var result = CGPoint.zero
        return AXValueGetValue(value, .cgPoint, &result) ? result : nil
    }

    var size: CGSize? {
        guard let value = axValue(kAXSizeAttribute, .cgSize) else { return nil }
        var result = CGSize.zero
        return AXValueGetValue(value, .cgSize, &result) ? result : nil
    }

    private func elements(_ key: String) -> [AXUIElement]? {
        guard let list: [CFTypeRef] = read(key, CFArrayGetTypeID()).value,
              list.allSatisfy({ CFGetTypeID($0) == AXUIElementGetTypeID() }) else { return nil }
        return list as? [AXUIElement]
    }

    private func value(_ key: String) -> CFTypeRef? {
        guard let index = keys.firstIndex(of: key), values.indices.contains(index) else { return nil }
        return values[index]
    }

    private func axValue(_ key: String, _ type: AXValueType) -> AXValue? {
        guard let raw = value(key), CFGetTypeID(raw) == AXValueGetTypeID() else { return nil }
        let result = raw as! AXValue
        return AXValueGetType(result) == type ? result : nil
    }

    // A successful batch can contain an AX error in place of any individual answer.
    // Swift can cast such a placeholder to an AXUIElement, so check the CF type first.
    private func read<Value>(_ key: String, _ expectedType: CFTypeID) -> Lookup<Value> {
        guard let raw = value(key) else { return .unknown }
        let type = CFGetTypeID(raw)
        if type == expectedType, let answer = raw as? Value { return .present(answer) }
        guard type == AXValueGetTypeID() else { return .unknown }
        let placeholder = raw as! AXValue
        var error = AXError.failure
        guard AXValueGetType(placeholder) == .axError,
              AXValueGetValue(placeholder, .axError, &error) else { return .unknown }
        switch error {
        case .noValue, .attributeUnsupported: return .absent
        default: return .unknown
        }
    }
}

struct DockBadges {
    private var labels = [URL: Lookup<String>]()
    private var complete = true

    mutating func record(_ item: AXAttributes?) {
        guard let item, item.subroleRead.isKnown else { complete = false; return }
        guard item.subrole == kAXApplicationDockItemSubrole else { return }
        guard let running = item.appIsRunning.value else { complete = false; return }
        guard running else { return }
        guard let url = item.url else { complete = false; return }
        let label = item.statusLabel
        if let previous = labels[url], previous.isKnown { return }
        labels[url] = label
    }

    subscript(_ url: URL) -> Lookup<String> {
        labels[url] ?? (complete ? .absent : .unknown)
    }
}

struct AxReadBatch {
    private(set) var timedOut = false

    mutating func read<Value>(_ fetch: () throws -> Value) -> Value? {
        guard !timedOut else { return nil }
        do { return try fetch() }
        catch AxError.appUnresponsive {
            timedOut = true
            return nil
        }
        catch { return nil }
    }
}

// AppKit 26.6.2 filters AXWindows to current Spaces except for hidden apps and minimized windows.
// AXFocusedWindow and AXMainWindow still reach other Spaces for inactive apps in the same round trip.
enum PublishedWindows {
    static let attributes = [kAXWindowsAttribute, kAXFocusedWindowAttribute, kAXMainWindowAttribute]

    // Finder on macOS 26 can publish the desktop in AXWindows and as both the focused and main window.
    static func windowID(_ id: CGWindowID, result: AXError, isFinder: Bool,
                         role: () throws -> String?) throws -> Lookup<CGWindowID> {
        if result == .success && WindowNumber.isValid(id) { return .present(id) }
        if result == .cannotComplete { throw AxError.appUnresponsive }
        guard isFinder, result == .illegalArgument, id == 0, try role() == kAXScrollAreaRole else { return .unknown }
        return .absent
    }

    static func lookup<Element: Hashable>(_ id: CGWindowID, windows: [Element]?, focused: Lookup<Element>, main: Lookup<Element>,
                                          whileNeeded: () -> Bool = { true },
                                          other: (CGWindowID, Element) -> Void = { _, _ in },
                                          readID: (Element) -> Lookup<CGWindowID>) -> Lookup<Element> {
        var complete = windows != nil && focused.isKnown && main.isKnown
        for element in merge(windows: windows, focused: focused.value, main: main.value) {
            guard whileNeeded() else { return .unknown }
            let identity = readID(element)
            if case .absent = identity { continue }
            guard case .present(let candidate) = identity, WindowNumber.isValid(candidate) else {
                complete = false
                continue
            }
            if candidate == id { return .present(element) }
            other(candidate, element)
        }
        return complete ? .absent : .unknown
    }

    static func merge<Element: Hashable>(windows: [Element]?, focused: Element?, main: Element?) -> [Element] {
        var seen = Set<Element>()
        var result = [Element]()
        for element in (windows ?? []) + [focused, main].compactMap({ $0 }) {
            guard seen.insert(element).inserted else { continue }
            result.append(element)
        }
        return result
    }
}

enum AxEndScope: Equatable {
    case window(covered: Bool)
    case tabs(id: Int, members: Set<CGWindowID>, count: Int?, tokens: Set<TabGroupToken>, covered: Bool)

    func read<Element: Hashable, Reference>(
        _ target: CGWindowID, windows: [Element]?, focused: Lookup<Element>, main: Lookup<Element>,
        id: (Element) -> Lookup<CGWindowID>, tabBar: (Element) -> TabGroupObservation,
        reference: (Element) -> Reference
    ) -> AxEndCheck<Reference>.Publication {
        var siblings = [Element]()
        var others = [Element]()
        let result = PublishedWindows.lookup(target, windows: windows, focused: focused, main: main, other: { wid, element in
            guard case .tabs(_, let members, _, _, _) = self else { return }
            if members.contains(wid) { siblings.append(element) } else { others.append(element) }
        }, readID: id)
        switch result {
        case .unknown: return .unknown
        case .present(let element): return .replacement(reference(element))
        case .absent: break
        }
        switch self {
        case .window(let covered):
            return .absent(covered ? .coveredWindow : .outOfScope)
        case .tabs(_, _, let count, let tokens, let covered):
            if let count {
                for sibling in siblings {
                    if case .group(let titles, _) = tabBar(sibling), titles.count < count { return .absent(.groupShrank) }
                }
            }
            guard siblings.isEmpty, covered, !tokens.isEmpty else { return .absent(.unresolvedGroup) }
            // The new selected tab can be the only published window and still have an unknown ID in AltTab.
            for other in others {
                switch tabBar(other) {
                case .unknown, .group(_, nil): return .absent(.unresolvedGroup)
                case .standalone: continue
                case .group(_, let token?):
                    if tokens.contains(token) { return .absent(.unresolvedGroup) }
                }
            }
            return .absent(.noGroupHost)
        }
    }
}

struct AxEndCheck<Reference> {
    enum Omission {
        case coveredWindow, outOfScope, groupShrank, noGroupHost, unresolvedGroup
    }

    enum Publication {
        case replacement(Reference)
        case absent(Omission)
        case unknown

        var confirmsOmission: Bool {
            switch self {
            case .absent(.coveredWindow), .absent(.groupShrank), .absent(.noGroupHost): return true
            case .absent(.outOfScope), .absent(.unresolvedGroup), .unknown, .replacement: return false
            }
        }
    }

    enum Surface: String {
        case present = "true"
        case absent = "false"
        case unknown

        init(_ wid: CGWindowID, among ids: Set<CGWindowID>?) {
            self = ids.map { $0.contains(wid) ? .present : .absent } ?? .unknown
        }
    }

    enum Input {
        case application(Publication)
        case server(Surface)
        case timeout
    }

    enum Review: String { case orderOut, unansweredReview }

    struct Resolution {
        let publication: Publication
        let surface: Surface
        let trustOmissions: Bool
        fileprivate let requestedReview: Review?

        var followUp: Review? {
            if case .unknown = outcome { return requestedReview }
            return nil
        }

        var outcome: Lookup<Reference> {
            if case .replacement(let element) = publication { return .present(element) }
            if case .absent = surface { return .absent }
            guard case .present = surface, trustOmissions, publication.confirmsOmission else { return .unknown }
            return .absent
        }

        var evidence: String {
            let ax = switch publication {
            case .absent(let reason): "absent(\(reason))"
            case .replacement: "present"
            case .unknown: "unknown"
            }
            return "ax=\(ax) surface=\(surface.rawValue) trustOmissions=\(trustOmissions)"
        }
    }

    private enum Phase {
        case waiting
        case receivedApp(Publication)
        case receivedServer(Surface)
        case finished
    }

    private var phase = Phase.waiting
    private var requestedReview: Review?

    mutating func deferReview(_ review: Review) {
        if case .finished = phase { return }
        requestedReview = review
    }

    mutating func receive(_ input: Input, trustOmissions: Bool) -> Resolution? {
        let publication: Publication
        let surface: Surface
        switch (phase, input) {
        case (.finished, _), (.receivedApp, .application), (.receivedServer, .server):
            return nil
        case (.waiting, .application(let answer)):
            phase = .receivedApp(answer)
            return nil
        case (.waiting, .server(let answer)):
            phase = .receivedServer(answer)
            return nil
        case (.receivedServer(let physical), .application(let semantic)),
             (.receivedApp(let semantic), .server(let physical)):
            publication = semantic
            surface = physical
        case (.receivedServer(let physical), .timeout):
            publication = .unknown
            surface = physical
        case (.receivedApp(let semantic), .timeout):
            publication = semantic
            surface = .unknown
        case (.waiting, .timeout):
            publication = .unknown
            surface = .unknown
        }
        phase = .finished
        return Resolution(publication: publication, surface: surface, trustOmissions: trustOmissions, requestedReview: requestedReview)
    }
}

extension AxEndCheck.Publication: Equatable where Reference: Equatable {}
