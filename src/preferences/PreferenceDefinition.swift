import Foundation

enum MenubarIconPreference: Int, CaseIterable {
    case outlined = 0, filled = 1, colored = 2
    case legacyOutlined = 3, legacyFilled = 4, legacyColored = 5

    static let defaultIcon = Self.filled
    static let displayOrder = [defaultIcon] + allCases.filter { $0 != defaultIcon }

    var asset: String { "menubar-\(rawValue)" }
    var isTemplate: Bool { self != .colored && self != .legacyColored }
}

protocol ProPreference {
    var key: String { get }
    var rememberedKey: String { get }
    var feature: ProJourneyFeature { get }
    var freeValue: String { get }
    var proIndices: Set<Int> { get }
    func proIndex(in store: PreferenceStore) -> Int?
    func restore(_ index: Int, in store: PreferenceStore)
}

struct PreferenceDefinition<Value: CaseIterable & Equatable>: ProPreference {
    let key: String
    let rememberedKey: String
    let feature: ProJourneyFeature
    let freeEquivalent: Value
    let requiresPro: (Value) -> Bool
    private let choices = Array(Value.allCases)
    private let isOverride: Bool

    init(_ field: AppearanceOverride, rememberedKey: String, feature: ProJourneyFeature,
         free: Value, requiresPro: @escaping (Value) -> Bool) {
        precondition(!requiresPro(free))
        key = field.rawValue
        self.rememberedKey = rememberedKey
        self.feature = feature
        freeEquivalent = free
        self.requiresPro = requiresPro
        isOverride = false
    }

    private init(overriding global: Self) {
        key = global.key + "Override"
        rememberedKey = global.rememberedKey + "Override"
        feature = global.feature
        freeEquivalent = global.freeEquivalent
        requiresPro = global.requiresPro
        isOverride = true
    }

    fileprivate var firstShortcut: Self { Self(overriding: self) }
    var freeValue: String { freeEquivalent.indexAsString }
    var proIndices: Set<Int> { Set(choices.indices.filter { requiresPro(choices[$0]) }) }

    func proIndex(in store: PreferenceStore) -> Int? {
        guard !isOverride || store.stored[key] != nil else { return nil }
        let stored = store.choice(key, choices)
        return requiresPro(stored) ? stored.index : nil
    }

    func rememberedChoice(_ index: Int?) -> Value? {
        guard let index, choices.indices.contains(index), requiresPro(choices[index]) else { return nil }
        return choices[index]
    }

    func read(from store: PreferenceStore, locked: Bool, preview: @autoclosure () -> Int?) -> Value {
        let stored = store.choice(key, choices)
        guard locked else { return stored }
        if let remembered = rememberedChoice(preview()) { return remembered }
        return requiresPro(stored) ? freeEquivalent : stored
    }

    func restore(_ index: Int, in store: PreferenceStore) {
        guard !isOverride || store.stored[key] != nil, let choice = rememberedChoice(index) else { return }
        store.write(choice.indexAsString, for: key)
    }
}

enum ProGatedPreferences {
    static let appearanceStyle = PreferenceDefinition<AppearanceStylePreference>(
        .appearanceStyle, rememberedKey: "rememberedAppearanceStyle", feature: .styles,
        free: .thumbnails, requiresPro: { $0 != .thumbnails })
    static let appearanceSize = PreferenceDefinition<AppearanceSizePreference>(
        .appearanceSize, rememberedKey: "rememberedAppearanceSize", feature: .autoSize,
        free: .medium, requiresPro: { $0 == .auto })
    static let shortcutStyle = PreferenceDefinition<ShortcutStylePreference>(
        .shortcutStyle, rememberedKey: "rememberedShortcutStyle", feature: .search,
        free: .doNothingOnRelease, requiresPro: { $0 == .searchOnRelease })

    static let appearanceStyleOverride0 = appearanceStyle.firstShortcut
    static let appearanceSizeOverride0 = appearanceSize.firstShortcut
    static let shortcutStyleOverride0 = shortcutStyle.firstShortcut

    static let all: [any ProPreference] = [
        appearanceStyle, appearanceSize, shortcutStyle,
        appearanceStyleOverride0, appearanceSizeOverride0, shortcutStyleOverride0,
    ]

    static func forPreferenceKey(_ key: String) -> (any ProPreference)? {
        all.first { $0.key == key }
    }
}
