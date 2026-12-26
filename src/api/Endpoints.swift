import Foundation

enum Endpoints {
    static let domain = Bundle.main.object(forInfoDictionaryKey: "Domain") as! String
    static let apiDomain = Bundle.main.object(forInfoDictionaryKey: "ApiDomain") as! String
    static let website = "https://\(domain)"
    static let appcastUrl = "\(website)/appcast.xml"
    static let supportUrl = "\(website)/support"
    static let accountUrl = "\(website)/my-account"
    static let licenseApiBaseUrl = "https://\(apiDomain)/v1/license"
    static let feedbackUrl = "https://\(apiDomain)/v1/feedback"

    static func checkoutUrl(from origin: CheckoutOrigin, trialDay: Int?,
                            arm: LateReminderExperiment.Arm? = nil, website: String = website) -> URL {
        var components = URLComponents(string: "\(website)/pricing")!
        let day = trialDay.map { "\($0)-" } ?? ""
        components.queryItems = [URLQueryItem(name: "via", value: day + origin.rawValue)]
        if let arm { components.queryItems?.append(URLQueryItem(name: "arm", value: arm.rawValue)) }
        return components.url!
    }
}

// The website forwards these codes to checkout. Retired codes, including a5, stay reserved.
enum CheckoutOrigin: String, CaseIterable {
    case fullUpgrade = "a2"
    case hardGate = "a4"
    case day35Final = "a6"
    case settingsUpgradeTab = "a7"
    case menubar = "a8"
    case lateReminder = "a9"
}
