import Foundation
import SystemConfiguration

struct RemoteLicenseClient: LicenseAPI {
    let baseUrl: String
    let session: URLSession
    let fingerprint: () throws -> String
    let machineName: () -> String?
    let trialStartDate: () -> Date?

    init(baseUrl: String, keychain: Keychain, session: URLSession = .shared,
         fingerprint: (() throws -> String)? = nil,
         machineName: @escaping () -> String? = { SCDynamicStoreCopyComputerName(nil, nil) as String? },
         trialStartDate: @escaping () -> Date? = { LicenseManager.shared.trialStartDate }) {
        self.baseUrl = baseUrl
        self.session = session
        self.fingerprint = fingerprint ?? { try MachineFingerprint.get(keychain: keychain) }
        self.machineName = machineName
        self.trialStartDate = trialStartDate
    }

    private var displayName: String? {
        guard let name = machineName() else { return nil }
        let trimmed = name.components(separatedBy: .controlCharacters).joined().trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : String(trimmed.unicodeScalars.prefix(64))
    }

    private struct Activation: Encodable {
        let license_key: String
        let fingerprint: String
        let machine_name: String?
        // The server takes the earliest local trial start across all machines on the license.
        let trial_started_at: Int?
    }

    private struct Validation: Encodable {
        let license_key: String
        let instance_id: String
        let machine_name: String?
    }

    private struct Deactivation: Encodable {
        let license_key: String
        let instance_id: String
    }

    func activate(_ licenseKey: String, completion: @escaping (Result<ActivateResult, Error>) -> Void) {
        do {
            let fingerprint = try fingerprint()
            let start = trialStartDate().flatMap { Int(exactly: $0.timeIntervalSince1970.rounded(.towardZero)) }
            let body = Activation(license_key: licenseKey, fingerprint: fingerprint, machine_name: displayName, trial_started_at: start)
            post("activate", body) { (result: Result<ActivateResponse, Error>) in
                completion(result.flatMap { $0.decision })
            }
        } catch {
            completion(.failure(error))
        }
    }

    func validate(_ licenseKey: String, instanceId: String, completion: @escaping (Result<ValidateResult, Error>) -> Void) {
        let body = Validation(license_key: licenseKey, instance_id: instanceId, machine_name: displayName)
        post("validate", body) { (result: Result<ValidateResponse, Error>) in
            completion(result.map { ValidateResult(valid: $0.valid, variantId: $0.variant_id) })
        }
    }

    func deactivate(_ licenseKey: String, instanceId: String, completion: @escaping (Result<Void, Error>) -> Void) {
        post("deactivate", Deactivation(license_key: licenseKey, instance_id: instanceId)) { (result: Result<DeactivateResponse, Error>) in
            completion(result.flatMap { $0.deactivated ? .success(()) : .failure(LicenseAPIError.deactivationRejected) })
        }
    }

    private func post<T: Decodable>(_ endpoint: String, _ body: some Encodable,
                                    completion: @escaping (Result<T, Error>) -> Void) {
        guard let url = URL(string: "\(baseUrl)/\(endpoint)"), url.host != nil else {
            completion(.failure(URLError(.badURL)))
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            request.httpBody = try JSONEncoder().encode(body)
        } catch {
            completion(.failure(error))
            return
        }
        Logger.debug { "alt-tab-backend POST \(endpoint)" }
        session.dataTask(with: request) { data, response, error in
            let result: Result<T, Error> = Result {
                if let error { throw error }
                guard let data else { throw LicenseAPIError.noData }
                let status = (response as? HTTPURLResponse)?.statusCode
                // An error response can still have the shape of a license decision.
                if let status, (200..<300).contains(status),
                   let decision = try? JSONDecoder().decode(T.self, from: data) {
                    return decision
                }
                if let message = try? JSONDecoder().decode(ServerError.self, from: data) {
                    throw LicenseAPIError.apiError(message.error)
                }
                let info = "\(endpoint), statusCode=\(status.map(String.init) ?? "nil"), bytes=\(data.count)"
                Logger.error { "alt-tab-backend invalid response: \(info)" }
                throw LicenseAPIError.invalidResponse(debugInfo: info)
            }
            DispatchQueue.main.async { completion(result) }
        }.resume()
    }

    private struct ServerError: Decodable {
        let error: String
    }

    private struct ActivateResponse: Decodable {
        let activated: Bool
        let instance_id: String?
        let variant_id: String?
        let customer_email: String?
        let error: String?
        let instances: [InstanceDTO]?
        let seats: Int?

        var decision: Result<ActivateResult, Error> {
            if activated {
                guard let id = instance_id, !id.isEmpty else {
                    return .failure(LicenseAPIError.invalidResponse(debugInfo: "missing instance_id"))
                }
                return .success(ActivateResult(instanceId: id, variantId: variant_id, customerEmail: customer_email))
            }
            switch error {
            case "invalid_key": return .failure(LicenseAPIError.invalidKey)
            case "seat_limit_exceeded":
                if seats != nil { return .failure(LicenseAPIError.teamSeatLimitExceeded) }
                return .failure(LicenseAPIError.seatLimitExceeded(instances: (instances ?? []).map(\.asActiveInstance)))
            default: return .failure(LicenseAPIError.activationRejected(error ?? "unknown"))
            }
        }
    }

    private struct ValidateResponse: Decodable {
        let valid: Bool
        let variant_id: String?
    }

    private struct DeactivateResponse: Decodable {
        let deactivated: Bool
    }

    private struct InstanceDTO: Decodable {
        let id: String
        let machineName: String?
        let lastSeenAt: Int

        var asActiveInstance: ActiveInstance {
            ActiveInstance(id: id, machineName: machineName, lastSeenAt: Date(timeIntervalSince1970: TimeInterval(lastSeenAt)))
        }
    }
}
