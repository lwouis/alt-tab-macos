import Foundation

struct MatchResult: Equatable {
    fileprivate static let bandWidth = 200
    let score: Int
    let span: Range<Int>
    var tier: Int { 6 - score / Self.bandWidth }
    fileprivate let initials: [Int]
    var subspans: [Range<Int>] { initials.isEmpty ? [span] : initials.map { $0..<($0 + 1) } }
}

private struct IndexedSearchText {
    let original: [Character]
    private(set) var letters = [Character]()
    private(set) var words = [Range<Int>]()
    private(set) var parts = [Range<Int>]()
    private var offsets = [Int]()

    func offset(_ i: Int) -> Int { offsets.isEmpty ? i : offsets[i] }

    init(_ text: String) {
        original = Array(text)
        var word: Int?, part: Int?, wasLetter = false, lower = false, split = false
        letters.reserveCapacity(original.count)
        func finish(_ start: inout Int?, into spans: inout [Range<Int>]) {
            if let first = start { spans.append(first..<letters.count); start = nil }
        }
        for (index, c) in original.enumerated() {
            let byte = c.asciiValue
            if byte.map({ $0 == 32 || (9...13).contains($0) }) ?? c.unicodeScalars.allSatisfy(CharacterSet.whitespacesAndNewlines.contains) {
                wasLetter = false
                continue
            }
            let alnum = Self.alnum(c)
            var hard = alnum && !wasLetter
            var soft = hard || (alnum && lower && (byte.map { (65...90).contains($0) } ?? c.unicodeScalars.allSatisfy(CharacterSet.uppercaseLetters.contains)))
            wasLetter = alnum
            lower = byte.map { (97...122).contains($0) } ?? c.unicodeScalars.allSatisfy(CharacterSet.lowercaseLetters.contains)
            func append(_ folded: Character) {
                let separator = !Self.alnum(folded)
                if soft && !hard && !split {
                    (parts, part, split) = (words, word, true)
                }
                if hard || separator { finish(&word, into: &words) }
                if split && (soft || separator) { finish(&part, into: &parts) }
                if hard { word = letters.count }
                if split && soft { part = letters.count }
                (hard, soft) = (false, false)
                if index != letters.count || !offsets.isEmpty {
                    if offsets.isEmpty {
                        offsets.reserveCapacity(original.count)
                        offsets.append(contentsOf: letters.indices)
                    }
                    offsets.append(index)
                }
                letters.append(folded)
            }
            if let byte { append((65...90).contains(byte) ? Character(UnicodeScalar(byte + 32)) : c) }
            else { String(c).folding(options: [.diacriticInsensitive, .caseInsensitive], locale: nil).forEach(append) }
        }
        finish(&word, into: &words)
        if split { finish(&part, into: &parts) } else { parts = words }
    }

    static func alnum(_ c: Character) -> Bool {
        guard let byte = c.asciiValue else { return c.unicodeScalars.allSatisfy(CharacterSet.alphanumerics.contains) }
        return (48...57).contains(byte) || (97...122).contains(byte | 32)
    }
}

struct SearchQuery {
    static let empty = SearchQuery("")
    let raw: String
    fileprivate let pattern: IndexedSearchText
    fileprivate let smart: Bool
    var isEmpty: Bool { pattern.letters.isEmpty }

    init(_ text: String) {
        raw = text
        pattern = IndexedSearchText(text)
        smart = pattern.original.contains(where: \.isUppercase)
    }

    func equivalent(to other: SearchQuery) -> Bool { pattern.letters == other.pattern.letters }
}

struct SearchFieldIndex {
    private struct Entry {
        let text: String
        let prepared: IndexedSearchText
        let query: String
        let result: MatchResult?
    }

    private var last: Entry?

    mutating func match(_ query: SearchQuery, in text: String) -> MatchResult? {
        guard !query.isEmpty, !text.isEmpty else { return nil }
        let target: IndexedSearchText
        if let last, last.text == text {
            if last.query == query.raw { return last.result }
            target = last.prepared
        } else {
            target = IndexedSearchText(text)
        }
        let result = WindowSearch.tierMatch(query: query, in: target)
        last = Entry(text: text, prepared: target, query: query.raw, result: result)
        return result
    }
}

struct WindowMatch {
    let app: MatchResult?
    let title: MatchResult?
    var relevance: Double { max(Double(app?.score ?? 0) * 1.02, Double(title?.score ?? 0)) }
}

enum WindowSearch {
    private enum Alignment: Int { case substring = 2, word, prefix, exact }
    private enum Hit {
        case aligned(Alignment), initials([Int]), correction(penalty: Int)
    }

    static func tierMatch(query: SearchQuery, text: String) -> MatchResult? { tierMatch(query: query, in: IndexedSearchText(text)) }

    fileprivate static func tierMatch(query: SearchQuery, in target: IndexedSearchText) -> MatchResult? {
        let q = query.pattern, needle = q.letters, letters = target.letters, n = needle.count, m = letters.count
        guard n > 0 && m > 0 else { return nil }
        func hit(_ hit: Hit, _ span: Range<Int>) -> MatchResult {
            let band: Int, marks: [Int], adjustment: Int
            switch hit {
            case .aligned(let quality): (band, marks, adjustment) = (quality.rawValue, [], 0)
            case .initials(let offsets): (band, marks, adjustment) = (1, offsets, 0)
            case .correction(let penalty): (band, marks, adjustment) = (0, [], 100 - penalty)
            }
            let start = span.lowerBound, end = span.upperBound
            let boundary = start == 0 || target.parts.contains { $0.lowerBound == start }
            var bonus = max(0, 60 - start) + (boundary ? 15 : 0) + min(30, (60 * n + m) / (2 * m))
            if case .aligned = hit, boundary, (end == m || !IndexedSearchText.alnum(letters[end]) || target.parts.contains { $0.lowerBound == end }) { bonus += 10 }
            if query.smart && band > 0 {
                var exact = 0
                for i in needle.indices where !marks.isEmpty || i == 0 || q.offset(i - 1) != q.offset(i) {
                    let pos = marks.isEmpty ? start + i : marks[i]
                    if q.original[q.offset(i)] == target.original[target.offset(pos)] { exact += 1 }
                    if exact == 6 { break }
                }
                bonus += exact * 5
            }
            let score = band * MatchResult.bandWidth + min(MatchResult.bandWidth - 1, bonus + adjustment)
            let original = target.offset(start)..<(target.offset(end - 1) + 1)
            return MatchResult(score: score, span: original, initials: marks.map { target.offset($0) })
        }

        if letters.starts(with: needle) { return hit(.aligned(n == m ? .exact : .prefix), 0..<n) }
        if n <= m {
            for part in target.parts where part.count >= n && part.lowerBound > 0 {
                if letters[part].starts(with: needle) { return hit(.aligned(.word), part.prefix(n)) }
            }
            for start in 0...(m - n) where letters[start] == needle[0] {
                if letters[start...].starts(with: needle) { return hit(.aligned(.substring), start..<(start + n)) }
            }
            if target.parts.count >= n {
                var initials = [Int](), rest = needle.makeIterator()
                var next = rest.next()
                for part in target.parts where next == letters[part.lowerBound] {
                    initials.append(part.lowerBound)
                    next = rest.next()
                    if next == nil { return hit(.initials(initials), initials[0]..<(part.lowerBound + 1)) }
                }
            }
        }
        guard n >= 3 else { return nil }
        let tolerance = n < 10 ? 1 : 2
        var best: MatchResult?, scratch = [Int]()
        for word in target.words where word.count >= n - tolerance {
            distances(needle, letters[word].prefix(n + tolerance), tolerance, &scratch) { length, edits in
                let penalty = edits * 25 + min(30, (word.count - length) * 5)
                let candidate = hit(.correction(penalty: penalty), word.prefix(length))
                if candidate.score > (best?.score ?? 0) { best = candidate }
            }
        }
        return best
    }

    static func damerauLevenshtein(_ a: [Character], _ b: [Character], k: Int) -> Int? {
        guard abs(a.count - b.count) <= k else { return nil }
        if a.isEmpty || b.isEmpty { return max(a.count, b.count) }
        var result: Int?, scratch = [Int]()
        distances(a, b[...], min(k, max(a.count, b.count)), &scratch) { if $0 == b.count { result = $1 } }
        return result
    }

    private static func distances(_ a: [Character], _ b: ArraySlice<Character>, _ k: Int, _ cells: inout [Int],
                                  emit: (Int, Int) -> Void) {
        let first = b.startIndex, width = b.count + 1
        // A transposition reaches two rows back. The same three rows score all admissible prefixes.
        if cells.count < 3 * width { cells = Array(repeating: 0, count: 3 * width) }
        var prior = 2 * width, above = 0, row = width
        for j in 0..<width { cells[j] = j }
        for i in 1...a.count {
            cells[row] = i
            let low = max(1, i - k), high = min(b.count, i + k)
            if low > 1 { cells[row + low - 1] = k + 1 }
            if high < b.count { cells[row + high + 1] = k + 1 }
            var minimum = k + 1
            for j in low...high {
                let left = row + j - 1, top = above + j
                let diagonal = cells[top - 1] + (a[i - 1] == b[first + j - 1] ? 0 : 1)
                var cost = min(diagonal, 1 + min(cells[top], cells[left]))
                if i > 1 && j > 1 && a[i - 2] == b[first + j - 1] && a[i - 1] == b[first + j - 2] {
                    cost = min(cost, cells[prior + j - 2] + 1)
                }
                cells[left + 1] = cost
                minimum = min(minimum, cost)
            }
            if minimum > k { return }
            (prior, above, row) = (above, row, prior)
        }
        for j in max(1, a.count - k)...b.count where cells[above + j] <= k { emit(j, cells[above + j]) }
    }
}

struct TileTitle {
    private enum Source {
        case application, window, identical
        case combined(window: String)
    }
    let text: String
    private let source: Source

    init(_ style: ShowTitlesPreference, app: String?, window: String) {
        switch style {
        case .appName:
            text = app ?? ""
            source = .application
        case .windowTitle:
            text = window
            source = .window
        case .appNameAndWindowTitle:
            guard let app else {
                text = window
                source = .window
                return
            }
            if app == window {
                text = app
                source = .identical
            } else {
                text = app + " - " + window
                source = .combined(window: window)
            }
        }
    }

    func spans(_ match: WindowMatch) -> [Range<Int>] {
        switch source {
        case .application: return [match.app?.span].compactMap { $0 }
        case .window: return [match.title?.span].compactMap { $0 }
        case .identical: return [match.app?.span, match.title?.span].compactMap { $0 }
        case .combined(let title):
            let shifted = match.title.map {
                let offset = text.count - title.count
                return ($0.span.lowerBound + offset)..<($0.span.upperBound + offset)
            }
            return [match.app?.span, shifted].compactMap { $0 }
        }
    }
}

struct TruncatedTitle {
    enum Edge { case head, middle, tail }
    let text: String
    private let count: Int
    private let omitted: Range<Int>?
    private let offsets: [Int]

    init(_ title: String, width: CGFloat, edge: Edge, measure: (String) -> CGFloat) {
        guard width.isFinite, width > 0, !title.isEmpty else {
            text = ""
            count = 0
            omitted = nil
            offsets = [0]
            return
        }
        let chars = Array(title)
        let length = chars.count
        count = length
        let gap: Range<Int>?
        if measure(title) <= width {
            text = title
            gap = nil
        } else {
            func cut(keeping kept: Int) -> Range<Int> {
                let left = switch edge {
                case .head: 0
                case .middle: min(kept, (length + 1) / 2 - (length - kept) / 2)
                case .tail: kept
                }
                return left..<(length - (kept - left))
            }
            func display(_ range: Range<Int>) -> String {
                String(chars[..<range.lowerBound]) + "…" + String(chars[range.upperBound...])
            }
            var low = 0
            var high = measure("…") > width ? 0 : length
            while low < high {
                let mid = (low + high + 1) / 2
                if measure(display(cut(keeping: mid))) <= width { low = mid }
                else { high = mid - 1 }
            }
            let hidden = cut(keeping: low)
            text = display(hidden)
            gap = hidden
        }
        omitted = gap
        // A combining mark can merge with the ellipsis. Keep UTF-16 boundaries per piece before concatenation.
        var ends = [0], offset = 0
        ends.reserveCapacity(length - (gap?.count ?? 0) + 2)
        for char in chars[..<(gap?.lowerBound ?? length)] {
            offset += char.utf16.count
            ends.append(offset)
        }
        if let gap {
            offset += 1
            ends.append(offset)
            for char in chars[gap.upperBound...] {
                offset += char.utf16.count
                ends.append(offset)
            }
        }
        offsets = ends
    }

    private func position(_ index: Int) -> Int {
        guard let omitted, index >= omitted.lowerBound else { return index }
        if index < omitted.upperBound { return omitted.lowerBound }
        return index - omitted.count + 1
    }

    func highlights(_ spans: [Range<Int>]) -> [NSRange] {
        spans.compactMap { span in
            let part = span.clamped(to: 0..<count)
            guard !part.isEmpty else { return nil }
            let start = offsets[position(part.lowerBound)]
            let end = offsets[position(part.upperBound - 1) + 1]
            return NSRange(location: start, length: end - start)
        }
    }
}
