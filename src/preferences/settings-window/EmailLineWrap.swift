import Cocoa

// NSButtonCell wraps or truncates, but a long address needs both within a fixed number of lines.
enum EmailLineWrap {
    struct Result {
        let lines: [String]
        let isTruncated: Bool
    }

    private static let separators = Set<Character>("@.-_+")
    private static let atFillRatio = CGFloat(0.45)
    private static let separatorFillRatio = CGFloat(0.55)

    static func wrap(_ email: String, font: NSFont, maxWidth: CGFloat, maxLines: Int) -> Result {
        guard !email.isEmpty, maxWidth > 0, maxLines > 0 else { return Result(lines: [], isTruncated: !email.isEmpty) }
        var lines = [String]()
        var rest = Substring(email)
        while !rest.isEmpty && lines.count < maxLines {
            guard width(rest, font) > maxWidth else {
                lines.append(String(rest))
                rest = ""
                break
            }
            let cut = breakIndex(rest, font, maxWidth)
            lines.append(String(rest[..<cut]))
            rest = rest[cut...]
        }
        guard !rest.isEmpty, let last = lines.last else { return Result(lines: lines, isTruncated: false) }
        lines[lines.count - 1] = ellipsized(last, font, maxWidth)
        return Result(lines: lines, isTruncated: true)
    }

    static func fit(_ email: String, baseFont: NSFont, maxWidth: CGFloat, minSize: CGFloat, maxLines: Int) -> (font: NSFont, layout: Result) {
        let base = wrap(email, font: baseFont, maxWidth: maxWidth, maxLines: maxLines)
        guard base.lines.count > 1, minSize > 0 else { return (baseFont, base) }
        var size = baseFont.pointSize - 0.5
        while size >= minSize {
            let font = NSFont(descriptor: baseFont.fontDescriptor, size: size) ?? baseFont
            let layout = wrap(email, font: font, maxWidth: maxWidth, maxLines: maxLines)
            if layout.lines.count < base.lines.count { return (font, layout) }
            size -= 0.5
        }
        return (baseFont, base)
    }

    private static func breakIndex(_ text: Substring, _ font: NSFont, _ maxWidth: CGFloat) -> String.Index {
        let end = longestFittingPrefix(text, font, maxWidth)
        if let at = text.firstIndex(of: "@"), at < end {
            let afterAt = text.index(after: at)
            if width(text[..<afterAt], font) >= maxWidth * atFillRatio { return afterAt }
        }
        var i = text.index(before: end)
        while i > text.startIndex {
            if separators.contains(text[i]) {
                let afterSeparator = text.index(after: i)
                return width(text[..<afterSeparator], font) >= maxWidth * separatorFillRatio ? afterSeparator : end
            }
            i = text.index(before: i)
        }
        return end
    }

    private static func longestFittingPrefix(_ text: Substring, _ font: NSFont, _ maxWidth: CGFloat) -> String.Index {
        var end = text.index(after: text.startIndex)
        var i = end
        while i < text.endIndex {
            let next = text.index(after: i)
            guard width(text[..<next], font) <= maxWidth else { break }
            end = next
            i = next
        }
        return end
    }

    private static func ellipsized(_ line: String, _ font: NSFont, _ maxWidth: CGFloat) -> String {
        var line = line
        while !line.isEmpty && width(Substring(line + "…"), font) > maxWidth {
            line.removeLast()
        }
        return line + "…"
    }

    private static func width(_ text: Substring, _ font: NSFont) -> CGFloat {
        (String(text) as NSString).size(withAttributes: [.font: font]).width
    }
}
