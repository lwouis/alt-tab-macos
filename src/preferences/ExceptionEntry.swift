import Foundation

enum ExceptionHidePreference: String, CaseIterable, Codable {
    case none = "0"
    case always = "1"
    case whenNoOpenWindow = "2"
    case windowTitleContains = "3"
    case windowTitleDoesNotContain = "4"
}

enum ExceptionIgnorePreference: String, CaseIterable, Codable {
    case none = "0"
    case always = "1"
    case whenFullscreen = "2"
}

struct ExceptionEntry: Codable {
    var bundleIdentifier: String
    var hide: ExceptionHidePreference
    var ignore: ExceptionIgnorePreference
    var windowTitleContains: [String]?

    init(bundleIdentifier: String, hide: ExceptionHidePreference, ignore: ExceptionIgnorePreference, windowTitleContains: [String]? = nil) {
        self.bundleIdentifier = bundleIdentifier
        self.hide = hide
        self.ignore = ignore
        self.windowTitleContains = windowTitleContains
    }

    private enum CodingKeys: String, CodingKey {
        case bundleIdentifier, hide, ignore, windowTitleContains, windowTitleDoesNotContain
    }

    // 11.10.2 resets the entire exceptions list if any hide value is unknown.
    // It can safely ignore the inverse filter when its fallback is "Don't hide".
    func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(bundleIdentifier, forKey: .bundleIdentifier)
        try c.encode(ignore, forKey: .ignore)
        try c.encodeIfPresent(windowTitleContains, forKey: .windowTitleContains)
        if hide == .windowTitleDoesNotContain {
            try c.encode(ExceptionHidePreference.none, forKey: .hide)
            try c.encode(true, forKey: .windowTitleDoesNotContain)
        } else {
            try c.encode(hide, forKey: .hide)
        }
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.bundleIdentifier = try c.decode(String.self, forKey: .bundleIdentifier)
        self.hide = try c.decode(ExceptionHidePreference.self, forKey: .hide)
        if hide == .none, try c.decodeIfPresent(Bool.self, forKey: .windowTitleDoesNotContain) == true {
            hide = .windowTitleDoesNotContain
        }
        self.ignore = try c.decode(ExceptionIgnorePreference.self, forKey: .ignore)
        if let array = try? c.decode([String].self, forKey: .windowTitleContains) {
            self.windowTitleContains = array.isEmpty ? nil : array
        } else if let string = try? c.decode(String.self, forKey: .windowTitleContains), !string.isEmpty {
            self.windowTitleContains = [string]
        } else {
            self.windowTitleContains = nil
        }
    }
}
