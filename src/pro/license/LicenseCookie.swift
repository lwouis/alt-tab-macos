import Foundation

// Sparkle receives an appcast tailored to the license tier.
func syncLicenseCookie(state: LicenseState) {
    #if DEBUG
    if QaLifecycle.enabled { return }
    #endif
    guard let host = URL(string: Endpoints.website)?.host else { return }
    let value: String
    switch state {
    case .pro: value = "pro"
    case .proExpired: value = "proExpired"
    default: value = ""
    }
    let cookie = HTTPCookie(properties: [
        .name: "license",
        .value: value,
        .domain: "." + host,
        .path: "/",
        .expires: Date.distantFuture,
        .secure: true,
    ])
    if let cookie { HTTPCookieStorage.shared.setCookie(cookie) }
}
