import Foundation

enum MenubarIconPreference: Int, CaseIterable {
    case outlined = 0, filled = 1, colored = 2
    case legacyOutlined = 3, legacyFilled = 4, legacyColored = 5

    static let defaultIcon = Self.filled
    static let displayOrder = [defaultIcon] + allCases.filter { $0 != defaultIcon }

    var asset: String { "menubar-\(rawValue)" }
    var isTemplate: Bool { self != .colored && self != .legacyColored }
}

extension LicenseState {
    enum MenuCommand { case upgrade, account, support }

    var menuCommands: Set<MenuCommand> {
        switch self {
        case .unavailable, .trialNotStarted: []
        case .trial: [.upgrade]
        case .pro: [.account]
        case .proExpired: [.upgrade, .account, .support]
        case .trialExpired: [.upgrade, .support]
        }
    }
}

final class StatusItemLifecycle<Item: AnyObject> {
    private final class Registration {
        let item: Item
        var stopObserving: (() -> Void)?

        init(_ item: Item) { self.item = item }
    }

    private var registration: Registration?
    var item: Item? { registration?.item }
    private var generation = UInt64(0)
    private var applying: Bool?
    private var desired = false

    private let create: () -> Item
    private let update: (Item) -> Void
    private let observeRemoval: (Item, @escaping () -> Void) -> (() -> Void)
    private let remove: (Item) -> Void
    private let onUserRemoval: () -> Void

    init(create: @escaping () -> Item, update: @escaping (Item) -> Void,
         observeRemoval: @escaping (Item, @escaping () -> Void) -> (() -> Void),
         remove: @escaping (Item) -> Void, onUserRemoval: @escaping () -> Void) {
        self.create = create
        self.update = update
        self.observeRemoval = observeRemoval
        self.remove = remove
        self.onUserRemoval = onUserRemoval
    }

    func setVisible(_ visible: Bool) {
        generation += 1
        desired = visible
        guard applying == nil else { return }
        // AppKit can reenter during configuration. Finish attaching the observation before removing the item.
        repeat {
            applying = desired
            if desired { show() } else { hide() }
        } while applying != desired
        applying = nil
    }

    private func show() {
        if let item { return update(item) }
        let current = Registration(create())
        registration = current
        update(current.item)
        guard desired else { return }
        current.stopObserving = observeRemoval(current.item) { [weak self, weak current] in
            guard let self, let current, self.registration === current else { return }
            self.deferUserRemoval()
        }
    }

    private func hide() {
        guard let current = registration else { return }
        registration = nil
        current.stopObserving?()
        remove(current.item)
    }

    private func deferUserRemoval() {
        let request = generation
        // Removing the native item inside AppKit's visibility KVO callback can reenter tracking.
        DispatchQueue.main.async { [weak self] in
            guard let self, self.generation == request else { return }
            self.setVisible(false)
            if self.item == nil { self.onUserRemoval() }
        }
    }
}
