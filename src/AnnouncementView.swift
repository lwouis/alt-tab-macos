import Cocoa
import ImageIO

final class AnnouncementView: NSView {
    private var wheel: CGFloat = 0
    private var lastMove: TimeInterval = 0

    private let mascot: NSImage?
    private let laterTitle: String
    private let images: [String: CGImage]
    private let announcement: Announcement
    private let finish: (Announcement.Destination?) -> Void
    private var index = 0

    init(_ announcement: Announcement, maximum: NSSize = NSSize(width: 960, height: 760),
         images: [String: CGImage] = [:], mascot: NSImage? = nil, laterTitle: String? = nil,
         finish: @escaping (Announcement.Destination?) -> Void) {
        self.mascot = mascot ?? NSImage(named: "pro-rabbit")
        self.laterTitle = laterTitle ?? NSLocalizedString("Not now", comment: "Dismiss the one-time late Pro reminder")
        self.images = images
        self.announcement = announcement
        self.finish = finish
        let compact = announcement.layout == .popover
        let height = announcement.pages.map { $0.mediaHeight ?? (compact ? 74 : 152) }.max()
        let wide = announcement.pages.contains { $0.image != nil }
        let width = CGFloat(announcement.size?.width ?? (compact ? 380 : (wide ? 608 : 504)))
        let requested = CGFloat(announcement.size?.height ?? ((height ?? 152) + (compact ? 255 : 316)))
        super.init(frame: NSRect(x: 0, y: 0, width: min(width, maximum.width), height: min(requested, maximum.height)))
        if fits { render() }
    }

    required init?(coder: NSCoder) { nil }
    override var isFlipped: Bool { true }

    var fits: Bool {
        announcement.valid && bounds.width >= 340 && bounds.height >= 240
    }

    var controlsFit: Bool {
        func check(_ view: NSView) -> Bool {
            if let button = view as? NSButton {
                guard button.frame.minX >= 0, button.frame.maxX <= (button.superview?.bounds.width ?? 0) + 1 else { return false }
                if button.bezelStyle == .regularSquare {
                    let measured = button.cell?.cellSize(forBounds: button.bounds) ?? .zero
                    return measured.height <= button.bounds.height && measured.width <= button.bounds.width + 1
                }
                if button.isBordered && button.intrinsicContentSize.width > button.bounds.width + 1 { return false }
            }
            if let scroll = view as? NSScrollView, let body = scroll.documentView { return check(body) }
            return view.subviews.allSatisfy(check)
        }
        return fits && check(self)
    }

    private func render() {
        subviews.forEach { $0.removeFromSuperview() }
        let page = announcement.pages[index]
        let compact = announcement.layout == .popover
        let width = bounds.width
        let inset: CGFloat = compact ? 22 : 28
        let availableWidth = width - 2 * inset
        let top: CGFloat = compact ? 20 : (announcement.header == .centered ? 12 : 36)
        let bottom = footer(page, width: availableWidth, inset: inset)
        let available = bottom - top - 12
        let media = illustration(page, width: availableWidth, compact: compact)
        let body = AnnouncementBody(page: page, width: availableWidth, compact: compact,
                                    header: announcement.header ?? .leading, mascot: mascot, media: media, navigation: navigation(width: availableWidth)) { [weak self] in
            self?.finish($0)
        }
        if body.frame.height <= available {
            body.frame.origin = NSPoint(x: inset, y: top + floor((available - body.frame.height) / 2))
            addSubview(body)
        } else {
            let scroll = NSScrollView(frame: NSRect(x: inset, y: top, width: availableWidth + 18, height: available))
            scroll.drawsBackground = false
            scroll.hasVerticalScroller = true
            scroll.autohidesScrollers = true
            scroll.documentView = body
            addSubview(scroll)
        }
    }

    private func footer(_ page: Announcement.Page, width: CGFloat, inset: CGFloat) -> CGFloat {
        let later = NotAdvisedButton(laterTitle)
        later.translatesAutoresizingMaskIntoConstraints = true
        later.target = self
        later.action = #selector(dismiss)
        later.keyEquivalent = "\u{1b}"
        later.sizeToFit()
        later.frame.size.width += 8
        later.frame.size.height = 32
        var y = bounds.height - 52
        var right = width + inset
        if let link = page.link {
            let action = AnnouncementBody.actionButton(page.cta ?? "alt-tab.app", width: width,
                                                       target: self, action: #selector(openSite), primary: true)
            action.identifier = NSUserInterfaceItemIdentifier("primary")
            action.bezelColor = .controlAccentColor
            action.toolTip = "https://alt-tab.app" + link.path
            right -= action.frame.width
            y -= max(0, action.frame.height - 32)
            action.frame.origin = NSPoint(x: right, y: y)
            addSubview(action)
            right -= 12
            if right - inset < later.frame.width {
                right = width + inset
                y -= 34
            }
        }
        later.frame.origin = NSPoint(x: right - later.frame.width, y: y + 1)
        addSubview(later)
        return y
    }

    private func navigation(width: CGFloat) -> NSView? {
        guard announcement.pages.count > 1 else { return nil }
        let strip = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 28))
        let middle = floor(width / 2)
        for previous in [true, false] {
            let button = NSButton(title: previous ? "‹" : "›", target: self, action: previous ? #selector(back) : #selector(forwardPage))
            button.isBordered = false
            button.font = .systemFont(ofSize: 20)
            button.frame = NSRect(x: middle + (previous ? -58 : 26), y: 0, width: 32, height: 28)
            button.isEnabled = previous ? index > 0 : index + 1 < announcement.pages.count
            strip.addSubview(button)
        }
        let count = NSTextField(labelWithString: "\(index + 1) / \(announcement.pages.count)")
        count.textColor = .secondaryLabelColor
        count.alignment = .center
        count.frame = NSRect(x: middle - 26, y: 5, width: 52, height: 18)
        strip.addSubview(count)
        return strip
    }

    private func illustration(_ page: Announcement.Page, width: CGFloat, compact: Bool) -> NSView? {
        let height = CGFloat(page.mediaHeight ?? (compact ? 74 : 152))
        guard height > 0 else { return nil }
        let color: NSColor = page.art == .gift ? .systemOrange : (page.art == .friends ? .systemPurple : .systemTeal)
        let box = NSView(frame: NSRect(x: 0, y: 0, width: width, height: height))
        box.wantsLayer = true
        box.layer?.cornerRadius = 12
        box.layer?.masksToBounds = true
        box.layer?.backgroundColor = color.withAlphaComponent(0.12).cgColor
        let icon = NSImageView(frame: box.bounds)
        icon.image = NSImage(systemSymbolName: page.art.symbol, accessibilityDescription: nil)
        icon.symbolConfiguration = .init(pointSize: min(height * 0.46, compact ? 36 : 66), weight: .medium)
        icon.contentTintColor = color
        box.addSubview(icon)
        if let digest = page.image, let image = images[digest] {
            icon.contentTintColor = nil
            icon.imageScaling = .scaleProportionallyUpOrDown
            icon.image = NSImage(cgImage: image, size: .zero)
        }
        return box
    }

    override func scrollWheel(with event: NSEvent) {
        guard announcement.pages.count > 1, event.momentumPhase.isEmpty else { return }
        if abs(event.scrollingDeltaY) >= abs(event.scrollingDeltaX),
           subviews.contains(where: { $0 is NSScrollView }) { return }
        if event.phase == .began { wheel = 0 }
        guard event.timestamp - lastMove > 0.45 else { return }
        let delta = abs(event.scrollingDeltaX) > abs(event.scrollingDeltaY) ? event.scrollingDeltaX : event.scrollingDeltaY
        wheel += delta * (event.hasPreciseScrollingDeltas ? 1 : 24)
        guard abs(wheel) >= 24 else { return }
        if wheel < 0 { forwardPage() } else { back() }
        lastMove = event.timestamp
        wheel = 0
    }

    @objc private func dismiss() { finish(nil) }
    @objc private func openSite() { finish(announcement.pages[index].link) }
    @objc func back() {
        guard index > 0 else { return }
        index -= 1
        render()
    }
    @objc func forwardPage() {
        guard index + 1 < announcement.pages.count else { return }
        index += 1
        render()
    }
}

final class AnnouncementTransport: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func read(_ digest: String) async throws -> CGImage? {
        guard let url = URL(string: "https://alt-tab.app/announcement-media/" + digest) else { return nil }
        guard let data = try await download(URLRequest(url: url), limit: AnnouncementImage.limit) else { return nil }
        return AnnouncementImage.decode(data, digest: digest)
    }

    func download(_ request: URLRequest, limit: Int) async throws -> Data? {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCredentialStorage = nil
        config.urlCache = nil
        config.timeoutIntervalForResource = 20
        let session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
        defer { session.invalidateAndCancel() }
        let (bytes, response) = try await session.bytes(for: request)
        return try await Self.receive(bytes, response, limit: limit)
    }

    // Only an explicit absence should suppress a campaign after a transport response.
    static func receive<Bytes: AsyncSequence>(_ bytes: Bytes, _ response: URLResponse, limit: Int) async throws -> Data?
        where Bytes.Element == UInt8 {
        guard let http = response as? HTTPURLResponse else { throw URLError(.badServerResponse) }
        if http.statusCode == 204 || http.statusCode == 404 { return nil }
        guard http.statusCode == 200 else { throw URLError(.badServerResponse) }
        guard http.expectedContentLength <= limit else { throw URLError(.dataLengthExceedsMaximum) }
        var data = Data()
        for try await byte in bytes {
            try Task.checkCancellation()
            guard data.count < limit else { throw URLError(.dataLengthExceedsMaximum) }
            data.append(byte)
        }
        try Task.checkCancellation()
        return data
    }
}
