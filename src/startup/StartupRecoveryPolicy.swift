import Foundation
import CoreGraphics
import Darwin

struct StartupRecoveryRecord: Codable, Equatable {
    private enum Attempt: Int, Codable {
        case first = 1, second, exhausted

        var next: Attempt { self == .first ? .second : .exhausted }
    }

    private enum CodingKeys: String, CodingKey {
        case attempt = "failures"
        case generation
    }

    private let attempt: Attempt
    let generation: UUID

    init(after prior: Self?) {
        attempt = prior?.attempt.next ?? .first
        generation = UUID()
    }

    var failures: Int { attempt.rawValue }
    var retryDelay: TimeInterval? {
        switch attempt {
        case .first: 1
        case .second: 3
        case .exhausted: nil
        }
    }
}

struct StartupRecoveryStore {
    let directory: URL
    private var recordURL: URL { directory.appendingPathComponent("startup-recovery.json") }

    func recordFailure() throws -> StartupRecoveryRecord {
        try locked {
            let record = try StartupRecoveryRecord(after: read())
            try JSONEncoder().encode(record).write(to: recordURL, options: .atomic)
            return record
        }
    }

    func read() throws -> StartupRecoveryRecord? {
        guard try hasRecord() else { return nil }
        return try JSONDecoder().decode(StartupRecoveryRecord.self, from: Data(contentsOf: recordURL))
    }

    func clear(ifUnchanged generation: UUID) throws {
        try locked {
            guard try read()?.generation == generation else { return }
            try removeRecord()
        }
    }

    func retryManually() throws {
        try locked {
            if try hasRecord() { try removeRecord() }
        }
    }

    private func hasRecord() throws -> Bool {
        do {
            let attributes = try FileManager.default.attributesOfItem(atPath: recordURL.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular else { throw CocoaError(.fileReadCorruptFile) }
            return true
        } catch let error as CocoaError where error.code == .fileReadNoSuchFile || error.code == .fileNoSuchFile {
            return false
        }
    }

    private func removeRecord() throws {
        guard unlink(recordURL.path) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }

    // The lock must survive replacement of the JSON file by another process.
    private func locked<T>(_ body: () throws -> T) throws -> T {
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let fd = open(directory.appendingPathComponent("startup-recovery.lock").path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { close(fd) }
        guard flock(fd, LOCK_EX) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        defer { flock(fd, LOCK_UN) }
        return try body()
    }
}

enum RequiredInput: String, CaseIterable {
    case keyboard, escape, mouse, movement, trackpad, trackpadDetect = "trackpad-detect", scroll

    var location: CGEventTapLocation {
        switch self {
        case .keyboard, .mouse, .movement: .cgSessionEventTap
        case .escape, .trackpad, .trackpadDetect, .scroll: .cghidEventTap
        }
    }

    var options: CGEventTapOptions {
        switch self {
        case .keyboard, .movement, .trackpadDetect: .listenOnly
        case .escape, .mouse, .trackpad, .scroll: .defaultTap
        }
    }

    var runLoop: CFRunLoop? {
        switch self {
        case .mouse: CFRunLoopGetMain()
        case .keyboard, .escape, .movement, .scroll: BackgroundWork.inputDevicesThread?.runLoop
        case .trackpad, .trackpadDetect: BackgroundWork.trackpadGesturesThread?.runLoop
        }
    }
    var activeAtLaunch: Bool { self == .keyboard }
}

struct StartupRecoveryPolicy {
    static let stableInterval: TimeInterval = 60

    private enum Phase {
        case waitingForPermissions
        case installing(Set<RequiredInput>)
        case ready(since: TimeInterval)
        case failed(Recovery)
    }
    private enum Recovery { case recording, scheduled, manual, resetting, restarting }
    private var phase = Phase.waitingForPermissions

    var started: Bool { if case .waitingForPermissions = phase { return false }; return true }
    var ready: Bool { if case .ready = phase { return true }; return false }
    var failed: Bool { if case .failed = phase { return true }; return false }
    var restartPending: Bool { if case .failed(.scheduled) = phase { return true }; return false }
    var hasAllInputs: Bool { if case .installing(let remaining) = phase { return remaining.isEmpty }; return ready }

    #if DEBUG
    struct Observation {
        let failures: Int?
        let restartPending: Bool
    }

    func observation(readFailures: () throws -> Int) -> Observation? {
        switch phase {
        case .failed(.recording), .failed(.resetting): return nil
        case .waitingForPermissions, .installing, .ready, .failed(.scheduled), .failed(.manual), .failed(.restarting):
            return Observation(failures: try? readFailures(), restartPending: restartPending)
        }
    }
    #endif

    mutating func beginInstallation() -> Bool {
        guard !started else { return false }
        phase = .installing(Set(RequiredInput.allCases))
        return true
    }

    mutating func installed(_ control: RequiredInput) -> Bool {
        guard case .installing(var remaining) = phase, remaining.remove(control) != nil else { return false }
        phase = .installing(remaining)
        return true
    }

    @discardableResult
    mutating func becameReady(at uptime: TimeInterval) -> Bool {
        guard case .installing(let remaining) = phase, remaining.isEmpty, uptime.isFinite, uptime >= 0 else { return false }
        phase = .ready(since: uptime)
        return true
    }

    func canClear(at uptime: TimeInterval) -> Bool {
        guard case .ready(let since) = phase, uptime.isFinite else { return false }
        return uptime - since >= Self.stableInterval
    }

    mutating func beginFailure() -> Bool {
        guard !failed else { return false }
        phase = .failed(.recording)
        return true
    }

    enum Action: Equatable { case restart(after: TimeInterval), showWindow }

    mutating func recorded(_ record: StartupRecoveryRecord?) -> Action? {
        guard case .failed(.recording) = phase else { return nil }
        guard let delay = record?.retryDelay else {
            phase = .failed(.manual)
            return .showWindow
        }
        phase = .failed(.scheduled)
        return .restart(after: delay)
    }

    mutating func beginManualRetry() -> Bool {
        guard case .failed(.manual) = phase else { return false }
        phase = .failed(.resetting)
        return true
    }

    mutating func didReset(_ success: Bool) -> Bool {
        guard case .failed(.resetting) = phase else { return false }
        phase = .failed(success ? .restarting : .manual)
        return success
    }

    mutating func beginScheduledRestart() -> Bool {
        guard restartPending else { return false }
        phase = .failed(.restarting)
        return true
    }
}
