import Foundation
import ShortcutRecorder

final class PreferenceStore {
    private enum Value {
        case string(String?), integer(Int), flag(Bool), shortcut(Shortcut?), exceptions(ExceptionMatcher.Rules)
    }

    // Capture workers recheck the switch before starting queued work. The general cache belongs to main.
    private let backgroundCapture = Locked(false)
    var captureWindowsInBackground: Bool { backgroundCapture.snapshot }

    private let defaults: UserDefaults
    private let domain: String
    private let registered: [String: Any]
    private var cache = [String: Value]()
    private var snapshot: [String: Any]?
    private var overrides = [String: Lookup<Int>]()
    private var recording: (global: AppearanceStylePreference, first: AppearanceStylePreference,
                            features: PermissionCalloutResolver.Features?)?

    init(_ defaults: UserDefaults, domain: String, registered: [String: Any]) {
        self.defaults = defaults
        self.domain = domain
        self.registered = registered
        updateBackgroundCapture()
    }

    var stored: [String: Any] {
        if let snapshot { return snapshot }
        let settings = (defaults.persistentDomain(forName: domain) ?? [:]).filter { registered[$0.key] != nil }
        snapshot = settings
        return settings
    }

    func write(_ value: Any?, for key: String) {
        defaults.set(value, forKey: key)
        cache[key] = nil
        if key == "captureWindowsInBackground" { updateBackgroundCapture() }
        overrides[key] = nil
        snapshot = nil
        recording = nil
    }

    private static let formatKey = "altTabSettingsVersion"

    var exportSettings: [String: Any] {
        var file = stored
        file["crashPolicy"] = nil
        file[Self.formatKey] = "1"
        return file
    }

    private func recognizes(_ file: [String: Any]) -> Bool {
        if let version = file[Self.formatKey] {
            guard version as? String == "1" else { return false }
            if file.count == 1 { return true }
        } else {
            // Legacy exports contained only registered keys. A foreign plist can also have a language.
            guard file.keys.allSatisfy({ registered[$0] != nil }) else { return false }
        }
        let settings = file.filter { $0.key != "crashPolicy" && registered[$0.key] != nil }
        return !settings.isEmpty && settings.allSatisfy { key, value in
            guard let example = registered[key] as? String else { return Self.readShortcut(value).isKnown }
            let text = value as? String ?? (value as? NSNumber)?.stringValue
            if key == "exceptions" { return Self.decodeExceptions(text) != nil }
            if example == "true" || example == "false" { return Self.flag(text) != nil }
            guard let index = text.flatMap(Int.init) else { return false }
            return key != "updatePolicy" || UpdatePolicyPreference.allCases.indices.contains(index)
        }
    }

    func replaceSettings(with imported: [String: Any], applyUpdatePolicy: (UpdatePolicyPreference) -> Void) -> Bool {
        guard recognizes(imported) else { return false }
        var current = defaults.persistentDomain(forName: domain) ?? [:]
        for key in registered.keys where key != "crashPolicy" { current[key] = imported[key] }
        defaults.setPersistentDomain(current, forName: domain)
        invalidate()
        // The updater reports its own settings on launch, before AltTab applies its preference.
        if registered["updatePolicy"] != nil {
            applyUpdatePolicy(choice("updatePolicy", UpdatePolicyPreference.allCases))
        }
        return true
    }

    func reset() {
        defaults.removePersistentDomain(forName: domain)
        invalidate()
    }

    func removeShortcut(_ slot: ShortcutSlot, count: Int) -> ShortcutSlot? {
        guard let next = slot.remove(from: count, defaults: defaults, stored: stored) else { return nil }
        invalidate()
        return next
    }

    func resetShortcut(_ slot: ShortcutSlot) {
        slot.reset(in: defaults)
        invalidate()
    }

    func invalidate() {
        cache.removeAll(keepingCapacity: true)
        updateBackgroundCapture()
        overrides.removeAll(keepingCapacity: true)
        snapshot = nil
        recording = nil
    }

    private func updateBackgroundCapture() {
        backgroundCapture.snapshot = bool("captureWindowsInBackground")
    }

    func overrideIndex(_ field: AppearanceOverride, _ index: Int) -> Lookup<Int> {
        guard SwitcherProfile(index) != nil else { return .unknown }
        let key = field.key(index)
        if let result = overrides[key] { return result }
        let result = stored[key] == nil ? Lookup<Int>.absent : field.decode(defaults.string(forKey: key))
        overrides[key] = result
        return result
    }

    func style(_ index: Int, global: @autoclosure () -> AppearanceStylePreference,
               first: @autoclosure () -> AppearanceStylePreference) -> AppearanceStylePreference {
        guard case .present(let choice) = overrideIndex(.appearanceStyle, index) else { return global() }
        return index == 0 ? first() : AppearanceStylePreference.allCases[choice]
    }

    func showsPreview(_ index: Int) -> Bool {
        guard case .present(let choice) = overrideIndex(.previewFocusedWindow, index) else { return bool("previewFocusedWindow") }
        return choice == 1
    }

    func recordingFeatures(global: AppearanceStylePreference, first: AppearanceStylePreference) -> PermissionCalloutResolver.Features? {
        // A license or free-pass change can alter the effective styles without writing a preference.
        if let recording, recording.global == global, recording.first == first { return recording.features }
        var thumbnails = false
        var previews = false
        for profile in SwitcherProfile.allCases {
            thumbnails = thumbnails || style(profile.index, global: global, first: first) == .thumbnails
            previews = previews || showsPreview(profile.index)
            if thumbnails && previews { break }
        }
        let features = PermissionCalloutResolver.Features(usesThumbnails: thumbnails, usesPreviews: previews)
        recording = (global, first, features)
        return features
    }

    func globalString(_ key: String) -> String? {
        if case .string(let value) = cache[key] { return value }
        let value = defaults.string(forKey: key)
        cache[key] = .string(value)
        return value
    }

    func int(_ key: String) -> Int {
        if case .integer(let value) = cache[key] { return value }
        let value = defaults.string(forKey: key).flatMap(Int.init) ?? fallbackInteger(key)
        cache[key] = .integer(value)
        return value
    }

    var displayDelayInMilliseconds: Int {
        min(max(0, int("windowDisplayDelay")), Int.max / 1_000_000)
    }

    func bool(_ key: String) -> Bool {
        if case .flag(let value) = cache[key] { return value }
        let value = Self.flag(defaults.string(forKey: key)) ?? Self.flag(registered[key] as? String) ?? false
        cache[key] = .flag(value)
        return value
    }

    private static func flag(_ text: String?) -> Bool? {
        switch text {
        case "1", "true": true
        case "0", "false": false
        default: nil
        }
    }

    private func fallbackInteger(_ key: String) -> Int {
        (registered[key] as? String).flatMap(Int.init) ?? 0
    }

    func choiceIndex<Choice>(_ key: String, _ choices: [Choice]) -> Int {
        precondition(!choices.isEmpty)
        let index = int(key)
        if choices.indices.contains(index) { return index }
        let fallback = fallbackInteger(key)
        return choices.indices.contains(fallback) ? fallback : 0
    }

    func choice<Choice>(_ key: String, _ choices: [Choice]) -> Choice {
        choices[choiceIndex(key, choices)]
    }

    func shortcut(_ key: String) -> Shortcut? {
        if case .shortcut(let value) = cache[key] { return value }
        let read = Self.readShortcut(defaults.object(forKey: key))
        let shortcut = read.isKnown ? read.value : Self.readShortcut(registered[key]).value
        cache[key] = .shortcut(shortcut)
        return shortcut
    }

    static func readShortcut(_ raw: Any?) -> Lookup<Shortcut> {
        guard let storage = raw as? [String: Any], let data = storage["secureData"] as? Data,
              let shortcut = try? NSKeyedUnarchiver.unarchivedObject(ofClass: Shortcut.self, from: data) else { return .unknown }
        return shortcut.keyCode == .none && shortcut.modifierFlags == [] ? .absent : .present(shortcut)
    }

    private static func decodeExceptions(_ raw: String?) -> [ExceptionEntry]? {
        raw.flatMap { try? JSONDecoder().decode([ExceptionEntry].self, from: Data($0.utf8)) }
    }

    var exceptions: [ExceptionEntry] { exceptionRules.entries }

    var exceptionRules: ExceptionMatcher.Rules {
        let key = "exceptions"
        if case .exceptions(let entries) = cache[key] { return entries }
        let entries = Self.decodeExceptions(defaults.string(forKey: key)) ?? Self.decodeExceptions(registered[key] as? String) ?? []
        let rules = ExceptionMatcher.Rules(entries)
        cache[key] = .exceptions(rules)
        return rules
    }
}

extension Preferences {
    static func jsonEncode(_ entries: [ExceptionEntry]) -> String {
        String(decoding: try! JSONEncoder().encode(entries), as: UTF8.self)
    }

    static func shortcutFromKeyEquivalent(_ keyEquivalent: String) -> Shortcut? {
        keyEquivalent.isEmpty ? nil : Shortcut(keyEquivalent: keyEquivalent)
    }
}

enum UpdatePolicyPreference: CaseIterable {
    case manual, autoCheck, autoInstall

    init(checks: Bool, downloads: Bool) {
        self = downloads ? .autoInstall : checks ? .autoCheck : .manual
    }

    var checks: Bool { self != .manual }
    var downloads: Bool { self == .autoInstall }

    // Sparkle ignores download changes while periodic checks are disabled.
    func apply(setChecks: (Bool) -> Void, setDownloads: (Bool) -> Void) {
        if checks { setChecks(true) }
        setDownloads(downloads)
        if !checks { setChecks(false) }
    }
}

// Sparkle can write its defaults before the updater has refreshed both of these properties.
final class UpdatePolicyObservation {
    private var observations = [NSKeyValueObservation]()
    private var pending = false
    private let didChange: () -> Void

    init<Updater: NSObject>(_ updater: Updater, checks: KeyPath<Updater, Bool>, downloads: KeyPath<Updater, Bool>,
                            didChange: @escaping () -> Void) {
        self.didChange = didChange
        observations = [checks, downloads].map { key in
            updater.observe(key) { [weak self] _, _ in
                deliverOnMain { [weak self] in self?.scheduleRefresh() }
            }
        }
    }

    private func scheduleRefresh() {
        guard !pending else { return }
        pending = true
        // Changing the scheduling preference can change downloads in the same notification.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.pending = false
            self.didChange()
        }
    }
}

enum CrashPolicyPreference: CaseIterable {
    case never, ask, always

    init(send: Bool, remember: Bool) {
        self = remember ? (send ? .always : .never) : .ask
    }
}
