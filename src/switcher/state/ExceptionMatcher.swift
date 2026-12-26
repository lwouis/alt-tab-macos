import Foundation

struct FullscreenWindowEvidence: Equatable {
    let identity: WindowIdentity
    let isFullscreen: Bool
    let isOnCurrentSpace: Bool
}

enum ShortcutExceptionContextResolver {
    static func isFullscreen(_ context: CurrentUserContext, process: ProcessGeneration, activeWindowIsFullscreen: Bool,
                             windows: some Sequence<FullscreenWindowEvidence>) -> Bool {
        let focused: WindowIdentity?
        if case .window(let identity) = context, identity.process == process {
            focused = identity
        } else {
            focused = nil
        }
        var fallback = activeWindowIsFullscreen
        if focused == nil && fallback { return true }
        for window in windows where window.identity.process == process {
            if window.identity == focused { return window.isFullscreen }
            if window.isFullscreen && window.isOnCurrentSpace {
                if focused == nil { return true }
                fallback = true
            }
        }
        return fallback
    }
}

final class ExceptionMatcher {
    struct HideRule {
        private enum Mode {
            case always, windowless
            case title([String], matching: Bool)
        }
        private let mode: Mode

        init?(_ entry: ExceptionEntry) {
            switch entry.hide {
            case .none: return nil
            case .always: mode = .always
            case .whenNoOpenWindow: mode = .windowless
            case .windowTitleContains, .windowTitleDoesNotContain:
                guard let terms = entry.windowTitleContains?.filter({ !$0.isEmpty }), !terms.isEmpty else { return nil }
                mode = .title(terms, matching: entry.hide == .windowTitleContains)
            }
        }

        func hides(_ window: WindowState, explicitlyRequested: Bool) -> Bool {
            switch mode {
            case .always: !explicitlyRequested
            case .windowless: !explicitlyRequested && window.isWindowlessApp
            case .title(let terms, let matching): terms.contains(where: window.title.contains) == matching
            }
        }
    }

    struct Rules {
        let entries: [ExceptionEntry]
        fileprivate let hiding: [(prefix: String, rule: HideRule)]

        init(_ entries: [ExceptionEntry]) {
            self.entries = entries
            hiding = entries.compactMap { entry in
                guard !entry.bundleIdentifier.isEmpty, let rule = HideRule(entry) else { return nil }
                return (entry.bundleIdentifier, rule)
            }
        }
    }

    private let rules: [(prefix: String, rule: HideRule)]
    private var byBundle = [String: [HideRule]]()

    init(_ snapshot: Rules) { rules = snapshot.hiding }

    func hidesWindow(_ window: WindowState, _ app: ApplicationState, activeAppOverride: Bool = false) -> Bool {
        guard !rules.isEmpty, let id = app.bundleIdentifier else { return false }
        // A dictionary costs more than a direct scan for the two default hide rules.
        if rules.count <= 8 {
            return rules.contains { id.hasPrefix($0.prefix) && $0.rule.hides(window, explicitlyRequested: activeAppOverride) }
        }
        let applicable: [HideRule]
        if let known = byBundle[id] {
            applicable = known
        } else {
            applicable = rules.compactMap { id.hasPrefix($0.prefix) ? $0.rule : nil }
            byBundle[id] = applicable
        }
        return applicable.contains { $0.hides(window, explicitlyRequested: activeAppOverride) }
    }

    static func disablesShortcuts(_ app: ApplicationState, isFullscreen: @autoclosure () -> Bool, exceptions: [ExceptionEntry]) -> Bool {
        guard let id = app.bundleIdentifier else { return false }
        var checkFullscreen = false
        for entry in exceptions where entry.ignore != .none && !entry.bundleIdentifier.isEmpty && id.hasPrefix(entry.bundleIdentifier) {
            if entry.ignore == .always { return true }
            checkFullscreen = true
        }
        return checkFullscreen && isFullscreen()
    }
}
