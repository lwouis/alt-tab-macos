import Foundation
import IOKit

enum MachineFingerprint {
    private static let keychainAccount = "machineFingerprint"

    static func get(keychain: Keychain, hardware: () -> String? = platformUUID) throws -> String {
        if let identifier = hardware(), !identifier.isEmpty { return identifier }
        if let stored = try keychain.read(account: keychainAccount) { return stored }
        let generated = UUID().uuidString
        let status = keychain.insertValue(generated, account: keychainAccount)
        if status == errSecDuplicateItem, let existing = try keychain.read(account: keychainAccount) { return existing }
        guard status == errSecSuccess else {
            throw LicenseAPIError.keychainWriteFailed(account: keychainAccount, status: status)
        }
        return generated
    }

    private static func platformUUID() -> String? {
        let service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPlatformExpertDevice"))
        guard service != 0 else { return nil }
        defer { IOObjectRelease(service) }
        return IORegistryEntryCreateCFProperty(service, kIOPlatformUUIDKey as CFString, nil, 0)?.takeRetainedValue() as? String
    }
}
