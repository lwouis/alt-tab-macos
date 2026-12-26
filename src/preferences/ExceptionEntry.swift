import Foundation

enum ExceptionHidePreference: String, CaseIterable, Codable {
    case none = "0"
    case always = "1"
    case whenNoOpenWindow = "2"
    case windowTitleContains = "3"
    case windowTitleDoesNotContain = "4"
}

enum ExceptionIgnorePreference: String, CaseIterable, Codable {
    case none = "0"
    case always = "1"
    case whenFullscreen = "2"
}

struct ExceptionEntry: Codable, Equatable {
    var bundleIdentifier: String
    var hide: ExceptionHidePreference
    var ignore: ExceptionIgnorePreference
    var windowTitleContains: [String]?

    init(bundleIdentifier: String, hide: ExceptionHidePreference, ignore: ExceptionIgnorePreference, windowTitleContains: [String]? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.hide = hide
        self.ignore = ignore
        self.windowTitleContains = windowTitleContains
    }

    private enum CodingKeys: String, CodingKey {
        case bundleIdentifier, hide, ignore, windowTitleContains, windowTitleDoesNotContain
    }

    // 11.10.2 resets the entire exceptions list if any hide value is unknown.
    // It can safely ignore the inverse filter when its fallback is "Don't hide".
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bundleIdentifier, forKey: .bundleIdentifier)
        try c.encode(ignore, forKey: .ignore)
        try c.encodeIfPresent(windowTitleContains, forKey: .windowTitleContains)
        if hide == .windowTitleDoesNotContain {
            try c.encode(ExceptionHidePreference.none, forKey: .hide)
            try c.encode(true, forKey: .windowTitleDoesNotContain)
        } else {
            try c.encode(hide, forKey: .hide)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.bundleIdentifier = try c.decode(String.self, forKey: .bundleIdentifier)
        self.hide = try c.decode(ExceptionHidePreference.self, forKey: .hide)
        if hide == .none, try c.decodeIfPresent(Bool.self, forKey: .windowTitleDoesNotContain) == true {
            hide = .windowTitleDoesNotContain
        }
        self.ignore = try c.decode(ExceptionIgnorePreference.self, forKey: .ignore)
        if let array = try? c.decode([String].self, forKey: .windowTitleContains) {
            self.windowTitleContains = array.isEmpty ? nil : array
        } else if let string = try? c.decode(String.self, forKey: .windowTitleContains), !string.isEmpty {
            self.windowTitleContains = [string]
        } else {
            self.windowTitleContains = nil
        }
    }
}

final class ExceptionList<Display> {
    final class Selection {
        let index: Int
        fileprivate init(_ index: Int) { self.index = index }
    }

    private(set) var entries: [ExceptionEntry]
    private(set) var selected: Selection?
    private enum Icon {
        case loading(Set<Int>)
        case ready(Display)
    }
    private var icons = [String: Icon]()

    init(_ entries: [ExceptionEntry]) {
        self.entries = entries
        selected = entries.indices.first.map(Selection.init)
    }

    @discardableResult
    func select(_ index: Int) -> Bool {
        guard entries.indices.contains(index) else { return false }
        selected = Selection(index)
        return true
    }

    func add(_ id: String) -> Bool {
        guard !id.isEmpty else { return false }
        if let index = entries.firstIndex(where: { $0.bundleIdentifier == id }) {
            select(index)
            return false
        }
        entries.append(ExceptionEntry(bundleIdentifier: id, hide: .always, ignore: .none))
        select(entries.count - 1)
        return true
    }

    func removeSelected() -> Bool {
        guard let selected else { return false }
        entries.remove(at: selected.index)
        self.selected = entries.isEmpty ? nil : Selection(min(selected.index, entries.count - 1))
        return true
    }

    func update(_ entry: ExceptionEntry, for selection: Selection) -> Bool {
        guard selection === selected, entries[selection.index] != entry else { return false }
        entries[selection.index] = entry
        return true
    }

    func display(for id: String) -> Display? {
        guard case .ready(let value) = icons[id] else { return nil }
        return value
    }

    func requestDisplay(at index: Int) -> String? {
        guard entries.indices.contains(index) else { return nil }
        let id = entries[index].bundleIdentifier
        guard !id.isEmpty else { return nil }
        switch icons[id] {
        case .ready: return nil
        case .loading(let observers):
            if !observers.contains(index) { icons[id] = .loading(observers.union([index])) }
            return nil
        case nil:
            icons[id] = .loading([index])
            return id
        }
    }

    func finishDisplay(_ display: Display, for id: String) -> Set<Int> {
        guard case .loading(let indices) = icons[id] else { return [] }
        icons[id] = .ready(display)
        return indices.filter { entries.indices.contains($0) && entries[$0].bundleIdentifier == id }
    }
}
