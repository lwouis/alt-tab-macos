import Foundation

// AppKit measures multiline titles (including Telegram posts and pasted shell commands)
// as paragraphs. A single such label can push down the thumbnails in the entire row.
enum WindowTitle {
    private static func isLineBreak(_ scalar: Unicode.Scalar) -> Bool {
        switch scalar.value {
            case 0x0A...0x0D, 0x85, 0x2028, 0x2029: return true
            default: return false
        }
    }

    private static func isHorizontalSpace(_ scalar: Unicode.Scalar) -> Bool {
        scalar == " " || scalar == "\t"
    }

    static func singleLine(_ raw: String) -> String {
        guard raw.unicodeScalars.contains(where: isLineBreak) else { return raw }
        var out = String.UnicodeScalarView()
        out.reserveCapacity(raw.unicodeScalars.count)
        var pendingSeparator = false
        for scalar in raw.unicodeScalars {
            if isLineBreak(scalar) {
                while let last = out.last, isHorizontalSpace(last) { out.removeLast() }
                pendingSeparator = !out.isEmpty
                continue
            }
            if pendingSeparator {
                if isHorizontalSpace(scalar) { continue }
                out.append(" ")
                pendingSeparator = false
            }
            out.append(scalar)
        }
        return String(out)
    }
}
