import Foundation
import CryptoKit
import ImageIO

struct Announcement: Codable, Equatable {
    enum Audience: String, Codable, CaseIterable { case free, trial, pro, proExpired, deactivated, invalidated }
    enum Header: String, Codable { case leading, centered }
    enum Layout: String, Codable { case popover, window }
    enum Art: String, Codable {
        case friends, clipboard, search, stack, lock, play, gift, news

        var symbol: String {
            switch self {
            case .friends: return "person.2.fill"
            case .clipboard: return "doc.on.clipboard.fill"
            case .search: return "magnifyingglass"
            case .stack: return "square.stack.3d.up.fill"
            case .lock: return "lock.fill"
            case .play: return "play.circle.fill"
            case .gift: return "gift.fill"
            case .news: return "megaphone.fill"
            }
        }
    }

    enum Destination: Codable, Equatable {
        case referral, paste, demo, pricing, support
        case news(String)

        init?(rawValue: String) {
            switch rawValue {
            case "referral": self = .referral
            case "paste": self = .paste
            case "demo": self = .demo
            case "pricing": self = .pricing
            case "support": self = .support
            default:
                guard rawValue.range(of: #"^news/[a-z0-9][a-z0-9-]{0,47}\z"#, options: .regularExpression) != nil else { return nil }
                self = .news(String(rawValue.dropFirst(5)))
            }
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.singleValueContainer()
            guard let value = try Self(rawValue: container.decode(String.self)) else {
                throw DecodingError.dataCorruptedError(in: container, debugDescription: "Invalid destination")
            }
            self = value
        }

        func encode(to encoder: Encoder) throws {
            var container = encoder.singleValueContainer()
            try container.encode(rawValue)
        }

        var rawValue: String {
            switch self {
            case .paste: return "paste"
            case .demo: return "demo"
            default: return String(path.dropFirst())
            }
        }

        var path: String {
            switch self {
            case .referral: return "/referral"
            case .paste: return "/alt-paste"
            case .demo: return "/alt-paste/video"
            case .pricing: return "/pricing"
            case .support: return "/support"
            case let .news(slug): return "/news/" + slug
            }
        }
    }

    struct Size: Codable, Equatable {
        let width: Int
        let height: Int

        func valid(for layout: Layout) -> Bool {
            switch layout {
            case .popover: return (340...560).contains(width) && (240...620).contains(height)
            case .window: return (400...960).contains(width) && (280...760).contains(height)
            }
        }
    }

    enum Face: String, Codable { case system, rounded, serif, mono, georgia, avenir }
    enum Alignment: String, Codable { case left, center, right }
    struct Action: Codable, Equatable {
        let label: String
        let destination: Destination
    }

    // One level only. Swift's tagged enum encodes exactly one kind per block.
    enum Block: Codable, Equatable {
        case text(value: String, size: Int?, face: Face?, align: Alignment?)
        case bullets(items: [String], size: Int?)
        case table(columns: [String], rows: [[String]])
        case buttons(items: [Action], align: Alignment?)

        var valid: Bool {
            switch self {
            case let .text(value, size, _, _):
                return plain(value, limit: 600) && (11...32).contains(size ?? 15)
            case let .bullets(items, size):
                return (1...8).contains(items.count) && items.allSatisfy { plain($0, limit: 160) }
                    && (11...22).contains(size ?? 14)
            case let .table(columns, rows):
                return (2...4).contains(columns.count) && columns.allSatisfy { plain($0, limit: 32) }
                    && (1...8).contains(rows.count) && rows.allSatisfy { row in
                        row.count == columns.count && row.allSatisfy { plain($0, limit: 64) }
                    }
            case let .buttons(items, _):
                return (1...2).contains(items.count) && items.allSatisfy { plain($0.label, limit: 32) }
            }
        }

        var hasButtons: Bool {
            if case .buttons = self { return true }
            return false
        }
    }

    // A newer block kind falls back to the full plain body, never a partial offer.
    struct Blocks: Codable, Equatable {
        let items: [Block]?
        init(_ items: [Block]) { self.items = items }
        init(from decoder: Decoder) throws {
            items = try? [Block](from: decoder)
        }
        func encode(to encoder: Encoder) throws {
            try items.encode(to: encoder)
        }
    }

    private static func plain(_ value: String, limit: Int) -> Bool {
        !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty &&
            value.unicodeScalars.count <= limit &&
            value.rangeOfCharacter(from: .controlCharacters.union(.newlines)) == nil
    }

    struct Page: Codable, Equatable {
        let art: Art
        let title: String
        let body: String
        let link: Destination?
        var cta: String?
        var mediaAfter: Int?
        var image: String?
        var emphasis: String?
        var mediaHeight: Int?

        var blocks: Blocks?
        var headingSize: Int?
        var headingAlign: Alignment?

        var valid: Bool {
            if let cta, link == nil || !plain(cta, limit: 48) { return false }
            if let mediaAfter, (blocks == nil || blocks?.items != nil) && !(0...(blocks?.items?.count ?? 1)).contains(mediaAfter) { return false }
            if let image, image.utf8.count != 64 || !image.utf8.allSatisfy({ (48...57).contains($0) || (97...102).contains($0) }) { return false }
            if let emphasis, !plain(emphasis, limit: 80) || !body.contains(emphasis) { return false }
            if let mediaHeight {
                guard (48...360).contains(mediaHeight) || (mediaHeight == 0 && image == nil) else { return false }
            }
            if let headingSize, !(16...36).contains(headingSize) { return false }
            if let items = blocks?.items {
                guard (1...6).contains(items.count), items.allSatisfy(\.valid),
                      items.filter(\.hasButtons).count <= 1 else { return false }
            }
            return plain(title, limit: 64) && plain(body, limit: 240)
        }
    }

    let id: String
    let topic: String
    let audiences: [String]
    let language: String
    let layout: Layout
    let pages: [Page]
    var requires: [String]?
    var size: Size?
    var header: Header?

    var valid: Bool {
        for slug in [id, topic, language] {
            guard (1...48).contains(slug.utf8.count), slug.utf8.allSatisfy({
                (97...122).contains($0) || (48...57).contains($0) || $0 == 45
            }) else { return false }
        }
        if let size, !size.valid(for: layout) { return false }
        return !audiences.isEmpty && (1...5).contains(pages.count) && pages.allSatisfy(\.valid)
    }

    func matches(_ audience: Audience, language: String) -> Bool {
        (requires ?? []).isEmpty && audiences.contains(audience.rawValue) && self.language == language
    }
}

struct AnnouncementRequest: Codable, Equatable {
    let id: String
    let language: String
    let audience: Announcement.Audience

    static func validID(_ value: String) -> Bool {
        value.utf8.count == 32 && value.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    var httpRequest: URLRequest? {
        guard Self.validID(id), language.range(of: "^[a-z]{2,3}(-[a-z]{2,4})?$", options: .regularExpression) != nil,
              var components = URLComponents(string: "https://alt-tab.app/announcements/v1/" + id) else { return nil }
        components.queryItems = [URLQueryItem(name: "lang", value: language)]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url)
        request.setValue(audience.rawValue, forHTTPHeaderField: "AltTab-Audience")
        return request
    }
}

struct AnnouncementFile: Codable {
    static let maxBytes = 65536
    static let domain = Data("AltTab announcement v1\0".utf8)
    static let day = 86400
    static let week = 7 * day
    static let retireAt = 1861920000
    let issued: Int
    let expires: Int
    let announcement: Announcement
    var showFrom: Int?
    var ideal: Int?
    var schedule: AnnouncementSchedule {
        AnnouncementSchedule(id: announcement.id, earliest: earliest, preferred: preferred,
                             expires: expires, audiences: announcement.audiences)
    }

    var earliest: Int { showFrom ?? ideal ?? issued }
    var preferred: Int { ideal ?? earliest }

    func eligible(now: Int, moment: AnnouncementMoment) -> Bool {
        schedule.eligible(now: now, moment: moment)
    }

    func accepts(_ request: AnnouncementRequest, now: Int) -> Bool {
        let base = String(request.language.prefix { $0 != "-" })
        return issued > 0 && issued <= earliest && earliest <= preferred && preferred < expires &&
            issued <= now && now < expires && expires <= Self.retireAt &&
            expires - issued <= 45 * Self.day && announcement.valid &&
            AnnouncementRequest.validID(request.id) && announcement.id == request.id &&
            (announcement.matches(request.audience, language: request.language) ||
             announcement.matches(request.audience, language: base))
    }

    static func verify(_ bytes: Data, key: Data, request: AnnouncementRequest, now: Int) -> Self? {
        guard bytes.count > 64, bytes.count <= maxBytes,
              let pin = try? Curve25519.Signing.PublicKey(rawRepresentation: key) else { return nil }
        let payload = bytes.dropFirst(64)
        guard pin.isValidSignature(bytes.prefix(64), for: domain + payload),
              let file = try? JSONDecoder().decode(Self.self, from: payload),
              file.accepts(request, now: now) else { return nil }
        return file
    }
}

// The feed carries a small signed schedule. No user profile leaves the device on discovery.
struct AnnouncementSchedule: Codable, Equatable {
    static let domain = Data("AltTab schedule v1\0".utf8)
    let id: String
    let earliest: Int
    let preferred: Int
    let expires: Int
    let audiences: [String]

    // A localized variant can address only part of the advertised audience.
    func permits(_ variant: AnnouncementSchedule) -> Bool {
        id == variant.id && earliest == variant.earliest && preferred == variant.preferred &&
            expires == variant.expires && !variant.audiences.isEmpty &&
            variant.audiences.allSatisfy(audiences.contains)
    }

    static func verify(_ encoded: String?, key: Data, now: Int) -> Self? {
        guard let encoded, encoded.utf8.count <= 1024, let data = Data(base64Encoded: encoded),
              data.count > 64, let pin = try? Curve25519.Signing.PublicKey(rawRepresentation: key),
              pin.isValidSignature(data.prefix(64), for: domain + data.dropFirst(64)),
              let value = try? JSONDecoder().decode(Self.self, from: data.dropFirst(64)),
              !value.audiences.isEmpty, Set(value.audiences).count == value.audiences.count,
              AnnouncementRequest.validID(value.id), value.earliest > 0, value.earliest <= value.preferred,
              value.preferred < value.expires, value.expires <= AnnouncementFile.retireAt,
              now > 0, value.expires > now, value.expires - min(value.earliest, now) <= 45 * AnnouncementFile.day
        else { return nil }
        return value
    }

    func eligible(now: Int, moment: AnnouncementMoment, offset: Int = 0, calendar: Calendar = .current) -> Bool {
        guard now >= earliest, now < expires, moment.quiet, open(now, moment) else { return false }
        // Spread the actual local opening (including relaxed hours), even if the
        // signed date began at midnight. Keep both closing times absolute.
        let delay = min(max(0, offset), 3600, (expires - earliest) / 10, expires - now)
        guard delay > 0 else { return true }
        let earlier = now - delay
        guard earlier >= earliest else { return false }
        let hour = calendar.component(.hour, from: Date(timeIntervalSince1970: Double(earlier)))
        return open(earlier, AnnouncementMoment(age: earlier - preferred, hour: hour,
                    session: moment.session, stable: moment.stable, idle: moment.idle))
    }

    private func open(_ now: Int, _ moment: AnnouncementMoment) -> Bool {
        if now < preferred { return moment.stable >= 90 && moment.idle >= 10 && moment.preferredHours }
        return expires - now <= 6 * 3600 || moment.allowed
    }
}

struct AnnouncementHistory: Codable {
    var pending: String?
    private(set) var offset: Int?
    private var attempts = [Int]()
    private var displayed = [String: Int]()
    private var declined: String?
    private var declinedUntil: [String: Int]?

    private func suppressed(_ id: String) -> Bool {
        displayed[id] != nil || declinedUntil?[id] != nil || declined == id
    }

    mutating func observe(_ encoded: String?, schedule: AnnouncementSchedule?) {
        guard let schedule, !suppressed(schedule.id) else {
            pending = nil
            return
        }
        if pending != encoded || offset == nil { offset = Int.random(in: 0..<3600) }
        pending = encoded
    }

    mutating func decline(_ schedule: AnnouncementSchedule, now: Int) {
        // Several campaigns can still be valid when the feed returns to an older one.
        // Keep the legacy single refusal above, plus at most 45 days of budgeted requests.
        var active = (declinedUntil ?? [:]).filter { $0.value > now }
        if schedule.expires > now { active[schedule.id] = schedule.expires }
        declinedUntil = active
        pending = nil
    }

    // Each display occupies one of two slots for exactly seven rolling days.
    private var nextSlot: Int {
        let dates = displayed.values.sorted(by: >)
        guard dates.count >= 2 else { return 0 }
        return min(dates[1], AnnouncementFile.retireAt) + AnnouncementFile.week
    }

    func allowsDailyException(lastMessage: Date?, now: Int) -> Bool {
        guard let lastMessage, let latest = displayed.values.max(), latest <= now, now >= nextSlot else { return false }
        return lastMessage == Date(timeIntervalSince1970: Double(latest))
    }

    func firstOpportunity(for schedule: AnnouncementSchedule) -> Int {
        guard displayed.values.allSatisfy({ $0 > 0 && $0 <= AnnouncementFile.retireAt }),
              attempts.allSatisfy({ $0 > 0 && $0 <= AnnouncementFile.retireAt }) else { return AnnouncementFile.retireAt }
        let retry = (attempts.max() ?? 0) + 900
        let budget = attempts.count >= 3 ? (attempts.min() ?? 0) + AnnouncementFile.day : 0
        return max(schedule.earliest, nextSlot, retry, budget)
    }

    mutating func beginRequest(_ schedule: AnnouncementSchedule, audience: Announcement.Audience, now: Int) -> Bool {
        // A local mismatch is temporary. Keep the ticket and the full request budget.
        guard schedule.audiences.contains(audience.rawValue) else { return false }
        attempts.removeAll { $0 <= now - AnnouncementFile.day }
        guard pending != nil, !suppressed(schedule.id), now >= firstOpportunity(for: schedule),
              now < schedule.expires, attempts.count < 3 else { return false }
        attempts.append(now)
        return true
    }

    func hidden(_ item: Announcement) -> Bool {
        suppressed(item.id)
    }

    mutating func reserve(_ item: Announcement, now: Int) -> Bool {
        guard now > 0, now < AnnouncementFile.retireAt,
              displayed.values.allSatisfy({ $0 > 0 && $0 <= now }), now >= nextSlot else { return false }
        displayed = displayed.filter { now - $0.value < 90 * AnnouncementFile.day }
        guard !hidden(item) else { return false }
        pending = nil
        displayed[item.id] = now
        return true
    }
}

struct AnnouncementMoment {
    let age: Int
    let hour: Int
    let session: TimeInterval
    let stable: TimeInterval
    let idle: TimeInterval

    var quiet: Bool { session >= 300 && stable >= 30 && idle >= 4 && idle <= 90 }

    var preferredHours: Bool { (10..<12).contains(hour) || (14..<17).contains(hour) }

    var allowed: Bool {
        guard age >= 0, quiet else { return false }
        if age >= 3 * AnnouncementFile.day { return true }
        if age >= AnnouncementFile.day { return (8..<21).contains(hour) }
        return preferredHours
    }
}

enum AnnouncementImage {
    static let limit = 8 * 1024 * 1024

    static func fingerprint(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    static func decode(_ data: Data, digest: String) -> CGImage? {
        guard data.count <= limit, fingerprint(data) == digest,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let type = CGImageSourceGetType(source) as String?,
              ["public.png", "public.jpeg", "public.heic", "org.webmproject.webp", "com.compuserve.gif"].contains(type),
              let info = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = info[kCGImagePropertyPixelWidth] as? Int, let h = info[kCGImagePropertyPixelHeight] as? Int,
              w > 0, h > 0, w <= 40_000_000 / h else { return nil }
        let options: [CFString: Any] = [kCGImageSourceCreateThumbnailFromImageAlways: true,
                                       kCGImageSourceCreateThumbnailWithTransform: true,
                                       kCGImageSourceShouldCacheImmediately: true,
                                       kCGImageSourceThumbnailMaxPixelSize: 1600]
        return CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
    }
}
