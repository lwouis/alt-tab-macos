import Cocoa

enum SettingsSearchIndex {

    private(set) static var current: Builder?

    final class Builder {
        private var indexedViews = Set<ObjectIdentifier>()
        private(set) var strings = [String]()
        private(set) var targets = [SettingsSearchHighlightTarget]()

        func add(_ value: String?) {
            guard let text = value?.trimmingCharacters(in: .whitespacesAndNewlines), !text.isEmpty else { return }
            strings.append(text)
        }

        func register(_ view: NSView, _ makeTarget: @autoclosure () -> SettingsSearchHighlightTarget?) {
            let id = ObjectIdentifier(view)
            guard !indexedViews.contains(id), let target = makeTarget() else { return }
            indexedViews.insert(id)
            targets.append(target)
        }

        var content: SettingsSectionSearchContent {
            SettingsSectionSearchContent(strings: Array(Set(strings)), targets: targets)
        }
    }

    static func indexed<T>(_ build: () -> T) -> (result: T, builder: Builder) {
        let previous = current
        let builder = Builder()
        current = builder
        defer { current = previous }
        let result = build()
        return (result, builder)
    }

    static func registerString(_ value: String?) {
        current?.add(value)
    }

    static func registerStrings(_ strings: [String]) {
        guard let current else { return }
        for string in strings { current.add(string) }
    }

    static func registerTarget(for view: NSView, _ target: @autoclosure () -> SettingsSearchHighlightTarget?) {
        current?.register(view, target())
    }
}

final class SettingsSheetLink<Sheet: AnyObject> {
    private enum Phase {
        case empty
        case building
        case ready(Sheet)
    }

    private var phase = Phase.empty
    let title: String
    let terms: [String]
    private let build: () -> Sheet
    private let present: (Sheet) -> Void

    init(title: String, terms: [String], build: @escaping () -> Sheet, present: @escaping (Sheet) -> Void) {
        self.title = title
        self.terms = [title] + terms
        self.build = build
        self.present = present
    }

    func makeButton() -> NSButton {
        let button = NSButton(title: title, target: nil, action: nil)
        button.onAction = { _ in self.open() }
        SettingsSearchIndex.registerStrings(terms)
        return button
    }

    var loaded: Sheet? {
        guard case .ready(let sheet) = phase else { return nil }
        return sheet
    }

    func open() {
        switch phase {
        case .building: return
        case .ready(let sheet): present(sheet)
        case .empty:
            phase = .building
            let sheet = build()
            guard case .building = phase else { return }
            phase = .ready(sheet)
            present(sheet)
        }
    }

    func invalidate() { phase = .empty }
}
