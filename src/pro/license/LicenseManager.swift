import Foundation

final class LicenseManager {
    private static let storageNamespace: String = {
        #if DEBUG
        if let session = QaLifecycleEnvironment.session { return session.namespace }
        #endif
        return "\(App.bundleIdentifier).license"
    }()
    static var keychainService: String { storageNamespace }
    static var defaultsSuiteName: String { storageNamespace }

    static let shared: LicenseManager = {
        let keychain = SystemKeychain(service: keychainService)
        return LicenseManager(
            clock: SystemClock(),
            keychain: keychain,
            api: RemoteLicenseClient(baseUrl: Endpoints.licenseApiBaseUrl, keychain: keychain),
            defaults: UserDefaults(suiteName: defaultsSuiteName)!
        )
    }()

    static let trialDuration = TrialDays.duration
    private static let revalidationInterval: TimeInterval = 30 * 24 * 60 * 60
    static let keychainKeyAccount = "licenseKey"
    static let keychainInstanceAccount = "instanceId"
    static let keychainVariantAccount = "variantId"
    static let customerEmailKey = "customerEmail"
    static let lifetimeVariants: Set<String> = ["pro_lifetime"]

    let clock: Clock
    let keychain: Keychain
    private let api: LicenseAPI
    let defaults: UserDefaults
    private let versionLimits: [String: String]
    var currentAppVersion = { Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0" }
    var onStateChanged: ((LicenseState) -> Void)?
    var onBeforeProUnlock: () -> Void = {}
    var onActivationSucceeded: () -> Void = {}

    private enum Request: Equatable {
        case idle
        case validating(UUID)
        case changing(UUID)
        case committing
    }

    private var recoveryPending = false
    private var request = Request.idle
    private var appIsUsable = false
    private(set) var state = LicenseState.trialNotStarted
    private var lastKnownVariant: String?
    var isLifetimeVariant: Bool { state == .pro && lastKnownVariant.map(Self.lifetimeVariants.contains) == true }
    var isProAvailable: Bool { state.isProAvailable }
    var isProLocked: Bool { state.isProLocked }

    #if DEBUG
    private enum Preview { case trial(Date), pro }
    private var preview: Preview?
    var isMocked: Bool { preview != nil }
    #else
    var isMocked: Bool { false }
    #endif

    var customerEmail: String? {
        #if DEBUG
        if let preview {
            if case .pro = preview { return "john@cool-software.com" }
            return nil
        }
        #endif
        return defaults.string(forKey: Self.customerEmailKey)
    }

    private var trialStart: Lookup<Date> {
        #if DEBUG
        if let preview {
            if case .trial(let start) = preview { return .present(start) }
            return .absent
        }
        #endif
        return Lookup(unixSeconds: defaults.object(forKey: "trialStartDate"))
    }

    var trialStartDate: Date? { trialStart.value }

    private func elapsedDays(since start: Date) -> Int? {
        let now = clock.now
        guard start.isValidPersistedDate, now.isValidPersistedDate else { return nil }
        return Int(now.timeIntervalSince(start) / 86400)
    }

    var daysSinceTrialStart: Int { trialStartDate.flatMap(elapsedDays) ?? 0 }

    var trialDay: Int? {
        guard let start = trialStartDate, clock.now >= start, let days = elapsedDays(since: start) else { return nil }
        return days + 1
    }

    var trialEndDate: Date? {
        trialStartDate?.addingTimeInterval(Double(Self.trialDuration) * 86400)
    }

    var trialEndedSinceLastRefresh: Bool {
        guard case .trial = state, let trialEndDate else { return false }
        return clock.now >= trialEndDate
    }

    init(clock: Clock, keychain: Keychain, api: LicenseAPI, defaults: UserDefaults, versionLimits: [String: String] = [:]) {
        self.clock = clock
        self.keychain = keychain
        self.api = api
        self.defaults = defaults
        self.versionLimits = versionLimits
    }

    func initialize() {
        // Never allow GUI changes or automatic validation against a half-written pair.
        recoveryPending = !isMocked && ((try? LicenseJournal.read(keychain).pending) ?? true)
        refresh(notify: true)
        scheduleAsyncRevalidationIfNeeded()
    }

    func refreshState() { refresh() }

    func retryUnavailableLicense() {
        guard state == .unavailable else { return }
        recoveryPending = !isMocked && ((try? LicenseJournal.read(keychain).pending) ?? true)
        refresh()
        scheduleAsyncRevalidationIfNeeded()
    }

    func onAppBecameUsable(accessibility: AccessibilityStatus, screenRecording: RecordingStatus) {
        guard PermissionFlow(accessibility: accessibility, screenRecording: screenRecording).isComplete else { return }
        appIsUsable = true
        refresh()
    }

    private func refresh(notify: Bool = false) {
        let before = isLifetimeVariant
        var next = computeState()
        if appIsUsable, !isMocked, next == .trialNotStarted, clock.now.isValidPersistedDate {
            defaults.set(clock.now.timeIntervalSince1970, forKey: "trialStartDate")
            next = .trial(afterDays: 0)
        }
        publish(next, notify: notify || before != isLifetimeVariant)
    }

    private func publish(_ next: LicenseState, notify: Bool = false) {
        precondition(Thread.isMainThread)
        guard notify || state != next else { return }
        state = next
        onStateChanged?(next)
    }

    private var missingValidation = false

    var announcementAudience: Announcement.Audience? {
        guard !isChangingLicense, !isMocked else { return nil }
        switch state {
        case .unavailable, .trialNotStarted: return nil
        case .trial: return .trial
        case .pro: return .pro
        case .proExpired: return .proExpired
        case .trialExpired:
            guard !missingValidation else { return nil }
            if let value = defaults.object(forKey: "lastValidationResult") as? Bool, !value { return .invalidated }
            return defaults.bool(forKey: "announcements.deactivated") ? .deactivated : .free
        }
    }

    func computeState() -> LicenseState {
        missingValidation = false
        #if DEBUG
        if let preview {
            switch preview {
            case .pro: return .pro
            case .trial: return trialState()
            }
        }
        #endif
        do {
            if recoveryPending {
                // Any refresh can be the first successful read after login. Keep the
                // write barrier only if a managed operation still needs recovery.
                let journal = try LicenseJournal.read(keychain)
                guard try journal.canRead(keychain) else { return .unavailable }
                recoveryPending = journal.pending
            }
            guard let key = try keychain.read(account: Self.keychainKeyAccount) else {
                lastKnownVariant = nil
                return trialState()
            }
            guard !key.isEmpty else { return .unavailable }
            guard let stored = defaults.object(forKey: "lastValidationResult") else {
                missingValidation = true
                return .trialExpired
            }
            guard let flag = stored as? NSNumber, CFGetTypeID(flag) == CFBooleanGetTypeID() else { return .unavailable }
            guard flag.boolValue else { return .trialExpired }
            let variant = try keychain.read(account: Self.keychainVariantAccount)
            return paidState(variant: variant)
        } catch {
            return .unavailable
        }
    }

    private func paidState(variant: String?) -> LicenseState {
        lastKnownVariant = variant
        if let variant, !Self.lifetimeVariants.contains(variant), let cutoff = versionLimits[variant],
           currentAppVersion().compare(cutoff, options: .numeric) == .orderedDescending {
            return .proExpired
        }
        return .pro
    }

    private func trialState() -> LicenseState {
        switch trialStart {
        case .absent: return .trialNotStarted
        case .unknown: return .unavailable
        case .present(let start):
            guard let days = elapsedDays(since: start) else { return .unavailable }
            return .trial(afterDays: days)
        }
    }

    struct Instance: Equatable, Codable {
        let key: String
        let id: String
    }

    struct SavedFields: Equatable {
        let key: String?
        let id: String?
        let variant: String?

        init(from store: Keychain) throws {
            key = try store.read(account: keychainKeyAccount)
            id = try store.read(account: keychainInstanceAccount)
            variant = try store.read(account: keychainVariantAccount)
        }

        var instance: Instance? {
            guard let key, !key.isEmpty, let id, !id.isEmpty else { return nil }
            return Instance(key: key, id: id)
        }

        func replace(in store: Keychain, with next: Instance?, variant newVariant: String?) throws {
            typealias Edit = (account: String, previous: String?, value: String?)
            let license: Edit = (keychainKeyAccount, key, next?.key)
            let fields: [Edit] = [(keychainInstanceAccount, id, next?.id), (keychainVariantAccount, variant, newVariant)]
            let edits = key == nil ? [license] + fields : fields + [license]
            func write(_ value: String?, to account: String) -> OSStatus {
                if let value { return store.setValue(value, account: account) }
                return store.remove(account: account)
            }
            var applied = [Edit]()
            for edit in edits where edit.previous != edit.value {
                let status = write(edit.value, to: edit.account)
                guard status == errSecSuccess else {
                    var rollbackFailure: LicenseAPIError?
                    for undo in applied.reversed() {
                        let restored = write(undo.previous, to: undo.account)
                        if restored != errSecSuccess {
                            rollbackFailure = .keychainWriteFailed(account: undo.account, status: restored)
                        }
                    }
                    if let rollbackFailure { throw IncompleteRestore(cause: rollbackFailure) }
                    throw LicenseAPIError.keychainWriteFailed(account: edit.account, status: status)
                }
                applied.append(edit)
            }
        }
    }

    private struct IncompleteRestore: Error {
        let cause: LicenseAPIError
    }

    enum ChangeInterruption: LocalizedError {
        case notStarted
        case stateChanged

        var errorDescription: String? { NSLocalizedString("Try again", comment: "") }
    }

    enum Change {
        case activate(String, ActivateResult)
        case deactivate
        case releasedOtherInstance
    }

    typealias Completion = (Result<Void, Error>) -> Void

    var isChangingLicense: Bool {
        switch request {
        case .changing, .committing: true
        case .idle, .validating: false
        }
    }

    func activate(_ licenseKey: String, completion: @escaping Completion) {
        guard !licenseKey.isEmpty else { completion(.failure(LicenseAPIError.invalidKey)); return }
        change(completion) { _, accept in
            api.activate(licenseKey) { accept($0.map { .activate(licenseKey, $0) }) }
        }
    }

    func deactivate(completion: @escaping Completion) {
        change(completion) { fields, accept in
            guard let instance = fields.instance else { accept(.failure(LicenseAPIError.invalidKey)); return }
            api.deactivate(instance.key, instanceId: instance.id) { accept($0.map { .deactivate }) }
        }
    }

    func deactivateInstance(licenseKey: String, instanceId: String, completion: @escaping Completion) {
        guard !licenseKey.isEmpty, !instanceId.isEmpty else { completion(.failure(LicenseAPIError.invalidKey)); return }
        change(completion) { _, accept in
            api.deactivate(licenseKey, instanceId: instanceId) { accept($0.map { .releasedOtherInstance }) }
        }
    }

    private func change(_ completion: @escaping Completion,
                        start: (SavedFields, @escaping (Result<Change, Error>) -> Void) -> Void) {
        precondition(Thread.isMainThread)
        guard !recoveryPending, !isMocked, !isChangingLicense else { completion(.failure(ChangeInterruption.notStarted)); return }
        let fields: SavedFields
        do {
            fields = try SavedFields(from: keychain)
        } catch {
            completion(.failure(error))
            return
        }
        let id = UUID()
        request = .changing(id)
        start(fields) { [weak self] answer in
            precondition(Thread.isMainThread)
            guard let self, self.request == .changing(id) else { return }
            request = .committing
            let result = Result {
                let change = try answer.get()
                guard !self.isMocked, try SavedFields(from: self.keychain) == fields else { throw ChangeInterruption.stateChanged }
                try self.commit(change, replacing: fields)
            }
            request = .idle
            completion(result)
        }
    }

    func commit(_ change: Change, replacing fields: SavedFields) throws {
        switch change {
        case .releasedOtherInstance: return
        case .activate(let key, let response):
            guard !response.instanceId.isEmpty else { throw LicenseAPIError.invalidResponse(debugInfo: "missing instance_id") }
            let instance = Instance(key: key, id: response.instanceId)
            do {
                try fields.replace(in: keychain, with: instance, variant: response.variantId)
            } catch let failure as IncompleteRestore {
                clearValidation()
                publish(.unavailable)
                throw failure.cause
            }
            recordValidation(true)
            let email = response.customerEmail
            defaults.set(email?.isEmpty == false ? email : nil, forKey: Self.customerEmailKey)
            let next = paidState(variant: response.variantId)
            let firstUnlock = next == .pro && state != .pro
            if firstUnlock { onBeforeProUnlock() }
            publish(next, notify: true)
            if firstUnlock { onActivationSucceeded() }
        case .deactivate:
            clearValidation()
            do {
                try fields.replace(in: keychain, with: nil, variant: nil)
                defaults.set(true, forKey: "announcements.deactivated")
            } catch {
                missingValidation = true
                publish(.trialExpired)
                throw (error as? IncompleteRestore)?.cause ?? error
            }
            refresh()
        }
    }

    func clearValidation() {
        lastKnownVariant = nil
        for key in ["lastValidation", "lastValidationResult", Self.customerEmailKey] { defaults.removeObject(forKey: key) }
    }

    private func recordValidation(_ valid: Bool) {
        let now = clock.now
        if now.isValidPersistedDate { defaults.set(now.timeIntervalSince1970, forKey: "lastValidation") }
        if valid { defaults.removeObject(forKey: "announcements.deactivated") }
        defaults.set(valid, forKey: "lastValidationResult")
    }

    func applyValidation(_ response: ValidateResult, to saved: SavedFields) throws {
        if response.valid, let variant = response.variantId, variant != saved.variant {
            let status = keychain.setValue(variant, account: Self.keychainVariantAccount)
            guard status == errSecSuccess else {
                throw LicenseAPIError.keychainWriteFailed(account: Self.keychainVariantAccount, status: status)
            }
        }
        recordValidation(response.valid)
        refresh()
    }

    func scheduleAsyncRevalidationIfNeeded() {
        guard !isMocked else { return }
        if let last = Lookup<Date>(unixSeconds: defaults.object(forKey: "lastValidation")).value,
           clock.now.timeIntervalSince(last) < Self.revalidationInterval { return }
        revalidateWithServer()
    }

    func revalidateWithServer() {
        precondition(Thread.isMainThread)
        guard !recoveryPending, !isMocked, request == .idle, let saved = try? SavedFields(from: keychain),
              let instance = saved.instance else { return }
        let id = UUID()
        request = .validating(id)
        api.validate(instance.key, instanceId: instance.id) { [weak self] result in
            precondition(Thread.isMainThread)
            guard let self, self.request == .validating(id) else { return }
            self.request = .idle
            guard !self.isMocked, case .success(let response) = result,
                  let current = try? SavedFields(from: self.keychain), current == saved else { return }
            try? self.applyValidation(response, to: saved)
        }
    }

    #if DEBUG
    func mockTrialDay(_ day: Int) {
        preview = .trial(clock.now.addingTimeInterval((1 - Double(day)) * 86400))
        lastKnownVariant = nil
        refresh(notify: true)
    }

    func mockProUser() {
        preview = .pro
        lastKnownVariant = nil
        onBeforeProUnlock()
        refresh(notify: true)
    }
    #endif
}
