import Foundation

// A single Keychain item is the write-ahead record. Never put it in defaults,
// logs or inventory. A lost activation reply is ambiguous even after a timeout.
enum LicenseJournal: Codable {
    typealias Instance = LicenseManager.Instance
    struct Claim: Codable {
        let target: String
        let machine: String
        let previous: Instance?
        let previousVariant: String?
        let withdrawn: Bool

        func matches(_ fields: LicenseManager.SavedFields, _ id: String) -> Bool {
            (fields.key == nil || fields.key == previous?.key || fields.key == target) &&
                (fields.id == nil || fields.id == previous?.id || fields.id == id)
        }
    }

    case empty
    case managed(machine: String, id: String)
    case withdrawn
    case claiming(Claim)
    case installing(Claim, id: String, variant: String?)
    case retiring(Claim, id: String)
    case releasing(Instance, machine: String)
    case clearing(Instance, machine: String)

    static let account = "managedLicense.v1"

    static func read(_ store: Keychain) throws -> Self {
        guard let value = try store.read(account: account) else { return .empty }
        return try JSONDecoder().decode(Self.self, from: Data(value.utf8))
    }

    func save(_ store: Keychain) throws {
        let value = String(decoding: try JSONEncoder().encode(self), as: UTF8.self)
        guard store.setValue(value, account: Self.account) == errSecSuccess else { throw LicenseOutcome.keychain }
    }

    var phase: String? {
        switch self {
        case .claiming: "claiming"
        case .installing: "installing"
        case .retiring: "retiring"
        case .releasing: "releasing"
        case .clearing: "clearing"
        default: nil
        }
    }

    var pending: Bool { phase != nil }

    func canRead(_ store: Keychain) throws -> Bool {
        switch self {
        case .clearing: return false
        case .installing(let claim, let id, _):
            let fields = try LicenseManager.SavedFields(from: store)
            guard let instance = fields.instance else { return false }
            return instance == claim.previous || instance == Instance(key: claim.target, id: id)
        default: return true
        }
    }
}

enum LicenseOperation: String, CaseIterable {
    case help, version, status, activate, validate, deactivate, rotate, reassign, resume

    var keyCount: Int {
        switch self {
        case .help, .version, .status: 0
        case .rotate: 2
        default: 1
        }
    }

    func parse(_ data: Data) throws -> [String] {
        guard data.count <= 80, var input = String(data: data, encoding: .utf8) else { throw LicenseOutcome.usage }
        input = input.replacingOccurrences(of: "\r\n", with: "\n")
        if input.last == "\n" { input.removeLast() }
        let lines = input.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
        guard lines.count == keyCount, lines.allSatisfy({ UUID(uuidString: $0)?.uuidString == $0 }),
              Set(lines).count == keyCount else { throw LicenseOutcome.usage }
        return lines
    }
}

enum LicenseOutcome: String, Error {
    case help, version, active, inactive, withdrawn, unverified, compliant, activated, validated, rotated, deactivated, absent
    case usage, noSession, appRunning, busy, keychain, otherLicense, invalidKey, revoked, quota, denied
    case offline, timeout, throttled, service, recoveryRequired, inconsistent, machineChanged, preferences

    var code: Int32 {
        switch self {
        case .usage: 2
        case .noSession: 10
        case .appRunning: 11
        case .busy: 12
        case .keychain: 13
        case .preferences: 14
        case .otherLicense: 20
        case .invalidKey: 21
        case .revoked: 22
        case .quota: 23
        case .denied: 24
        case .machineChanged: 25
        case .offline: 30
        case .timeout: 31
        case .throttled: 32
        case .service: 33
        case .recoveryRequired: 40
        case .inconsistent: 41
        default: 0
        }
    }

    static func failure(_ error: Error) -> Self {
        switch error {
        case let outcome as Self: outcome
        case is KeychainReadFailure, LicenseAPIError.keychainWriteFailed: .keychain
        case LicenseAPIError.invalidKey: .invalidKey
        case LicenseAPIError.activationRejected("revoked"): .revoked
        case LicenseAPIError.teamSeatLimitExceeded, LicenseAPIError.seatLimitExceeded: .quota
        case LicenseAPIError.apiError("rate_limited"): .throttled
        case let url as URLError: url.code == .timedOut ? .timeout : .offline
        default: .service
        }
    }
}

@MainActor
final class LicenseCommand {
    typealias Fields = LicenseManager.SavedFields
    typealias Instance = LicenseManager.Instance
    typealias Claim = LicenseJournal.Claim
    private let manager: LicenseManager
    private let api: LicenseAPI
    private let machine: () throws -> String
    private var store: Keychain { manager.keychain }
    private var defaults: UserDefaults { manager.defaults }
    private(set) var journal = LicenseJournal.empty
    private(set) var binding = "none"

    init(manager: LicenseManager, api: LicenseAPI, machine: @escaping () throws -> String) {
        self.manager = manager
        self.api = api
        self.machine = machine
    }

    func run(_ operation: LicenseOperation, keys: [String]) async throws -> LicenseOutcome {
        guard keys.count == operation.keyCount else { throw LicenseOutcome.usage }
        do { journal = try LicenseJournal.read(store) }
        catch is DecodingError { throw LicenseOutcome.inconsistent }
        let fields = try Fields(from: store)
        if journal.pending { return try await recover(operation, keys, fields) }
        if let instance = fields.instance {
            binding = "untracked"
            if case .managed(let original, let id) = journal, instance.id == id {
                guard try machine() == original else { throw LicenseOutcome.machineChanged }
                binding = "managed"
            }
            return try await existing(operation, keys, fields, instance)
        }
        guard fields.key == nil, fields.id == nil, fields.variant == nil else { throw LicenseOutcome.inconsistent }
        let withdrawn: Bool
        switch journal {
        case .withdrawn, .managed: withdrawn = true
        default:
            withdrawn = defaults.bool(forKey: "announcements.deactivated") ||
                defaults.object(forKey: "lastValidationResult") as? Bool == false
        }
        switch operation {
        case .status: return withdrawn ? .withdrawn : .inactive
        case .deactivate:
            if !withdrawn { try save(.withdrawn) }
            return .absent
        case .resume where withdrawn: return .absent
        case .activate where withdrawn: throw LicenseOutcome.denied
        case .activate, .reassign:
            return try await begin(keys[0], previous: nil, withdrawn: withdrawn)
        default: throw LicenseOutcome.otherLicense
        }
    }

    private func existing(_ op: LicenseOperation, _ keys: [String], _ fields: Fields, _ current: Instance) async throws -> LicenseOutcome {
        let state = manager.computeState()
        guard state != .unavailable else { throw LicenseOutcome.keychain }
        if op == .status {
            if state == .pro { return .active }
            return defaults.object(forKey: "lastValidationResult") == nil ? .unverified : .withdrawn
        }
        if op == .rotate, current.key == keys.last {
            guard state == .pro else { throw LicenseOutcome.denied }
            return .compliant
        }
        guard current.key == keys.first else { throw LicenseOutcome.otherLicense }
        switch op {
        case .activate, .reassign, .resume:
            if state == .pro { return .compliant }
            guard op == .reassign else { throw LicenseOutcome.denied }
            return try await begin(current.key, previous: current, withdrawn: true)
        case .validate:
            let response = try await validate(current)
            guard try Fields(from: store) == fields else { throw LicenseOutcome.otherLicense }
            try manager.applyValidation(response, to: fields)
            try flush()
            guard response.valid else { throw LicenseOutcome.denied }
            return .validated
        case .rotate:
            guard state == .pro else { throw LicenseOutcome.denied }
            return try await begin(keys[1], previous: current, withdrawn: false)
        case .deactivate:
            try save(.releasing(current, machine: machine()))
            return try await release(current, fields)
        default: throw LicenseOutcome.usage
        }
    }

    private func save(_ next: LicenseJournal) throws {
        try next.save(store)
        journal = next
    }

    private func flush() throws {
        guard defaults.synchronize() else { throw LicenseOutcome.preferences }
    }

    private func begin(_ target: String, previous: Instance?, withdrawn: Bool) async throws -> LicenseOutcome {
        let variant = try store.read(account: LicenseManager.keychainVariantAccount)
        let claim = Claim(target: target, machine: try machine(), previous: previous, previousVariant: variant, withdrawn: withdrawn)
        try save(.claiming(claim))
        return try await activate(claim)
    }

    private func activate(_ claim: Claim) async throws -> LicenseOutcome {
        let receipt: ActivateResult
        do {
            receipt = try await withCheckedThrowingContinuation { continuation in
                api.activate(claim.target) { continuation.resume(with: $0) }
            }
        } catch {
            let failure = LicenseOutcome.failure(error)
            switch failure {
            case .invalidKey, .revoked, .quota:
                if let old = claim.previous {
                    try save(.managed(machine: claim.machine, id: old.id))
                } else {
                    try save(claim.withdrawn ? .withdrawn : .empty)
                }
            default: break
            }
            throw failure
        }
        guard !receipt.instanceId.isEmpty else { throw LicenseOutcome.service }
        try save(.installing(claim, id: receipt.instanceId, variant: receipt.variantId))
        return try await install(claim, receipt.instanceId, receipt.variantId)
    }

    private func install(_ claim: Claim, _ id: String, _ variant: String?) async throws -> LicenseOutcome {
        let fields = try Fields(from: store)
        guard claim.matches(fields, id) else { throw LicenseOutcome.otherLicense }
        let receipt = ActivateResult(instanceId: id, variantId: variant, customerEmail: nil)
        do { try manager.commit(.activate(claim.target, receipt), replacing: fields) }
        catch { throw LicenseOutcome.keychain }
        try flush()
        if let old = claim.previous, old.key != claim.target {
            try save(.retiring(claim, id: id))
            return try await retire(old, claim, id)
        }
        try save(.managed(machine: claim.machine, id: id))
        return .activated
    }

    private func retire(_ old: Instance, _ claim: Claim, _ id: String) async throws -> LicenseOutcome {
        guard try Fields(from: store).instance == Instance(key: claim.target, id: id) else { throw LicenseOutcome.otherLicense }
        try await deactivate(old)
        try save(.managed(machine: claim.machine, id: id))
        return .rotated
    }

    private func release(_ current: Instance, _ fields: Fields) async throws -> LicenseOutcome {
        guard fields.instance == current else { throw LicenseOutcome.otherLicense }
        try await deactivate(current)
        try save(.clearing(current, machine: machine()))
        return try clear(current)
    }

    private func clear(_ current: Instance) throws -> LicenseOutcome {
        let fields = try Fields(from: store)
        guard fields.key == nil || fields.key == current.key,
              fields.id == nil || fields.id == current.id else { throw LicenseOutcome.otherLicense }
        do { try manager.commit(.deactivate, replacing: fields) }
        catch { throw LicenseOutcome.keychain }
        try flush()
        try save(.withdrawn)
        return .deactivated
    }

    private func recover(_ op: LicenseOperation, _ keys: [String], _ fields: Fields) async throws -> LicenseOutcome {
        switch journal {
        case .claiming(let claim) where op == .resume:
            try checkTarget(claim, keys)
            guard fields.key == claim.previous?.key, fields.id == claim.previous?.id else { throw LicenseOutcome.otherLicense }
            return try await activate(claim)
        case .installing(let claim, let id, let variant) where op == .resume:
            try checkTarget(claim, keys)
            try await confirm(claim, id, fields)
            return try await install(claim, id, variant)
        case .retiring(let claim, let id) where op == .resume || op == .rotate:
            try checkTarget(claim, keys)
            guard let old = claim.previous, op == .resume || old.key == keys.first else { throw LicenseOutcome.otherLicense }
            try await confirm(claim, id, fields)
            return try await retire(old, claim, id)
        case .releasing(let current, let original) where op == .deactivate || op == .resume:
            guard try machine() == original else { throw LicenseOutcome.machineChanged }
            guard current.key == keys.first else { throw LicenseOutcome.otherLicense }
            return try await release(current, fields)
        case .clearing(let current, let original) where op == .deactivate || op == .resume:
            guard try machine() == original else { throw LicenseOutcome.machineChanged }
            guard current.key == keys.first else { throw LicenseOutcome.otherLicense }
            return try clear(current)
        default: throw LicenseOutcome.recoveryRequired
        }
    }

    // A cached receipt may be days old. Never release the previous seat on
    // restart if the owner removed the replacement in the meantime.
    private func confirm(_ claim: Claim, _ id: String, _ fields: Fields) async throws {
        guard claim.matches(fields, id) else { throw LicenseOutcome.otherLicense }
        let current = Instance(key: claim.target, id: id)
        let response = try await validate(current)
        guard !response.valid else { return }
        guard try Fields(from: store) == fields else { throw LicenseOutcome.otherLicense }
        if fields.instance != claim.previous || claim.previous == nil || claim.previous?.key == claim.target || fields.variant != claim.previousVariant {
            manager.clearValidation()
            do { try fields.replace(in: store, with: claim.previous, variant: claim.previousVariant) }
            catch { throw LicenseOutcome.keychain }
            try flush()
        }
        if let old = claim.previous {
            try save(.managed(machine: claim.machine, id: old.id))
        } else {
            try save(.withdrawn)
        }
        throw LicenseOutcome.denied
    }

    private func checkTarget(_ claim: Claim, _ keys: [String]) throws {
        guard claim.target == keys.last else { throw LicenseOutcome.otherLicense }
        guard try machine() == claim.machine else { throw LicenseOutcome.machineChanged }
    }

    private func validate(_ instance: Instance) async throws -> ValidateResult {
        try await withCheckedThrowingContinuation { continuation in
            api.validate(instance.key, instanceId: instance.id) { continuation.resume(with: $0) }
        }
    }

    private func deactivate(_ instance: Instance) async throws {
        try await withCheckedThrowingContinuation { continuation in
            api.deactivate(instance.key, instanceId: instance.id) { continuation.resume(with: $0) }
        }
    }
}
