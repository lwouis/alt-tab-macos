import Cocoa

enum AcknowledgmentsTab {
    static func makeContentView(columnWidth: CGFloat) -> NSView {
        let view = NSTextView.makeReadOnlyMarkdownView(columnWidth)
        guard let url = Bundle.main.url(forResource: "acknowledgments", withExtension: "md"),
              var text = try? String(contentsOf: url, encoding: .utf8) else {
            Logger.warning { "Missing acknowledgments" }
            view.isHidden = true
            return view
        }
        if text.last == "\n" { text.removeLast() }
        view.displayMarkdown(text)
        let stack = NSStackView(views: [view])
        stack.orientation = .vertical
        stack.alignment = .leading
        return stack
    }
}
