import Cocoa

enum AxTitleVerdict: Equatable {
    case apply(String)
    case ignoreUnknownRole
    case ignoreNotTheWindow
    case ignoreNoTitle
}

// AXTitleChanged can name a descendant even when the subscription is on the application.
// Its containing window number alone cannot establish ownership of the title.
enum AxTitleNotificationPolicy {
    static func verdict(role: String?, title: String?) -> AxTitleVerdict {
        guard let role else { return .ignoreUnknownRole }
        guard role == kAXWindowRole else { return .ignoreNotTheWindow }
        guard let title else { return .ignoreNoTitle }
        return .apply(title)
    }
}

struct WindowTitleEvidence {
    private(set) var revision: UInt64 = 0
    private(set) var read = Lookup<String>.unknown

    // Chrome web apps accept a title subscription but only publish the name through WindowServer.
    func coveredByPush(_ appDeliversTitles: Bool) -> Bool {
        guard appDeliversTitles, case .present(let title) = read else { return false }
        return !title.isEmpty
    }

    @discardableResult
    mutating func record(_ answer: Lookup<String>, since start: UInt64? = nil) -> Bool {
        if let start, start != revision { return false }
        revision &+= 1
        read = answer
        return answer.isKnown
    }
}
