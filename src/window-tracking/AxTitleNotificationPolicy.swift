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
    private(set) var serverRevision: UInt64 = 0

    var needsServerTitle: Bool {
        read.isKnown && read.value?.isEmpty != false
    }

    // A reply from the panel's opening must not replace a later rename, even after an A–B–A change.
    mutating func serverTitle(_ title: String, since start: UInt64) -> String? {
        guard start == revision, needsServerTitle, !title.isEmpty else { return nil }
        let name = WindowTitle.singleLine(title)
        guard !name.isEmpty else { return nil }
        serverRevision &+= 1
        return name
    }

    // Chrome web apps accept a title subscription but only publish the name through WindowServer.
    func coveredByPush(_ appDeliversTitles: Bool) -> Bool {
        guard appDeliversTitles, case .present(let title) = read else { return false }
        return !title.isEmpty
    }

    @discardableResult
    mutating func record(_ answer: Lookup<String>, since start: UInt64? = nil, serverAtRead: UInt64? = nil) -> Bool {
        if let start, start != revision { return false }
        revision &+= 1
        read = answer
        // A fresh AX name wins. An empty answer may carry a fallback sampled before the batch.
        if let serverAtRead, serverAtRead != serverRevision, answer.value?.isEmpty != false { return false }
        return answer.isKnown
    }
}
