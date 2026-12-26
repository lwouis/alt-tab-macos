import Cocoa

fileprivate struct SettingsSearchToken {
    let normalized: [Character]
    let normalizedToOriginal: [Int]
}

enum SettingsSearch {
    private struct TokenMatch {
        let score: Double
        let ranges: [Range<Int>]
    }

    final class Query {
        private let terms: [[Character]]
        private let threshold: Double
        private var matches = [String: [Range<Int>]]()
        var isEmpty: Bool { terms.isEmpty }

        init(_ text: String) {
            terms = tokens(text).map(\.normalized)
            threshold = minimumScore(terms.map(\.count).max() ?? 0)
        }

        func ranges(in text: String) -> [Range<Int>] {
            guard !isEmpty else { return [] }
            if let result = matches[text] { return result }
            let result = compute(in: text)
            matches[text] = result
            return result
        }

        private func compute(in text: String) -> [Range<Int>] {
            let words = tokens(text)
            guard !words.isEmpty else { return [] }
            var score = 0.0
            var ranges = [Range<Int>]()
            for term in terms {
                guard let match = bestMatch(for: term, in: words) else { return [] }
                score += match.score
                ranges.append(contentsOf: match.ranges)
            }
            guard score / Double(terms.count) >= threshold else { return [] }
            if terms.count > 1 && ranges.count > 1 {
                return mergeRangesAcrossSeparators(ranges, in: Array(text))
            }
            return mergeRanges(ranges)
        }
    }

    private static func bestMatch(for queryToken: [Character], in textTokens: [SettingsSearchToken]) -> TokenMatch? {
        var best: TokenMatch?
        for token in textTokens {
            guard let candidate = scoreTokenMatch(queryToken, token) else { continue }
            if candidate.score == 1 { return candidate }
            if let best, candidate.score <= best.score { continue }
            best = candidate
        }
        return best
    }

    private static func scoreTokenMatch(_ query: [Character], _ token: SettingsSearchToken) -> TokenMatch? {
        let tokenChars = token.normalized
        let queryLength = query.count
        let tokenLength = tokenChars.count
        guard queryLength > 0, tokenLength > 0 else { return nil }
        if queryLength <= 2 {
            guard let exactRange = firstExactRange(of: query, in: tokenChars) else { return nil }
            return TokenMatch(score: 1, ranges: [originalRange(from: exactRange, using: token)])
        }
        let maxLength = max(queryLength, tokenLength)
        let minLength = min(queryLength, tokenLength)
        let minimum = minimumScore(queryLength)
        let prefixLength = commonPrefixLength(query, tokenChars)
        let prefixScore = Double(prefixLength) / Double(minLength)
        let bestDistanceScore = 1 - Double(maxLength - minLength) / Double(maxLength)
        let bestScore = bestDistanceScore * 0.64 + prefixScore * 0.23 + 0.13
        if let exactRange = firstExactRange(of: query, in: tokenChars) {
            let extra = Double(tokenLength - queryLength)
            var score = max(bestScore, 0.86 - extra * 0.01)
            if exactRange.lowerBound == 0 { score = max(score, 0.92 - extra * 0.015) }
            guard score >= minimum else { return nil }
            return TokenMatch(score: score, ranges: [originalRange(from: exactRange, using: token)])
        }
        let required = minimumLcsLength(queryLength)
        guard bestScore >= minimum, tokenLength >= required else { return nil }
        let distance = damerauLevenshteinDistance(query, tokenChars)
        let distanceScore = 1 - Double(distance) / Double(maxLength)
        let partial = distanceScore * 0.64 + prefixScore * 0.23
        guard partial + 0.13 >= minimum else { return nil }
        let lcsIndexes = lcsTokenIndexes(query, tokenChars)
        guard lcsIndexes.count >= required else { return nil }
        let score = partial + Double(lcsIndexes.count) / Double(queryLength) * 0.13
        guard score >= minimum else { return nil }
        let ranges = originalRanges(from: lcsIndexes, using: token)
        guard !ranges.isEmpty else { return nil }
        return TokenMatch(score: score, ranges: ranges)
    }

    private static func minimumScore(_ queryLength: Int) -> Double {
        switch queryLength {
        case 0...2: return 1
        case 3: return 0.74
        case 4: return 0.68
        case 5: return 0.64
        case 6...7: return 0.60
        default: return 0.56
        }
    }

    private static func minimumLcsLength(_ queryLength: Int) -> Int {
        if queryLength <= 2 { return queryLength }
        if queryLength == 3 { return 2 }
        if queryLength <= 5 { return Int(ceil(Double(queryLength) * 0.6)) }
        return Int(ceil(Double(queryLength) * 0.55))
    }

    private static func mergeRanges(_ ranges: [Range<Int>]) -> [Range<Int>] {
        mergeRanges(ranges) { _, _ in false }
    }

    private static func mergeRangesAcrossSeparators(_ ranges: [Range<Int>], in textCharacters: [Character]) -> [Range<Int>] {
        mergeRanges(ranges) {
            onlySeparatorsBetween($0, $1, in: textCharacters)
        }
    }

    private static func mergeRanges(_ ranges: [Range<Int>], _ shouldMergeGap: (Int, Int) -> Bool) -> [Range<Int>] {
        if ranges.isEmpty { return [] }
        let sorted = ranges.sorted {
            if $0.lowerBound == $1.lowerBound {
                return $0.upperBound < $1.upperBound
            }
            return $0.lowerBound < $1.lowerBound
        }
        var merged = [sorted[0]]
        sorted.dropFirst().forEach { range in
            let lastIndex = merged.count - 1
            let lastRange = merged[lastIndex]
            if range.lowerBound <= lastRange.upperBound || shouldMergeGap(lastRange.upperBound, range.lowerBound) {
                merged[lastIndex] = lastRange.lowerBound..<max(lastRange.upperBound, range.upperBound)
            } else {
                merged.append(range)
            }
        }
        return merged
    }

    private static func onlySeparatorsBetween(_ start: Int, _ end: Int, in textCharacters: [Character]) -> Bool {
        guard start < end else { return true }
        guard start >= 0, end <= textCharacters.count else { return false }
        for index in start..<end {
            if !normalizedCharacters(textCharacters[index]).isEmpty { return false }
        }
        return true
    }

    private static func firstExactRange(of query: [Character], in token: [Character]) -> Range<Int>? {
        if query.isEmpty || query.count > token.count { return nil }
        for start in 0...(token.count - query.count) {
            if token[start...].starts(with: query) {
                return start..<(start + query.count)
            }
        }
        return nil
    }

    private static func commonPrefixLength(_ lhs: [Character], _ rhs: [Character]) -> Int {
        let commonLength = min(lhs.count, rhs.count)
        if commonLength == 0 { return 0 }
        for i in 0..<commonLength where lhs[i] != rhs[i] {
            return i
        }
        return commonLength
    }

    private static func damerauLevenshteinDistance(_ lhs: [Character], _ rhs: [Character]) -> Int {
        let n = lhs.count
        let m = rhs.count
        if n == 0 { return m }
        if m == 0 { return n }
        var previous = Array(0...m)
        var twoBack = [Int](repeating: 0, count: m + 1)
        var row = twoBack
        for i in 1...n {
            row[0] = i
            for j in 1...m {
                let cost = lhs[i - 1] == rhs[j - 1] ? 0 : 1
                row[j] = min(previous[j] + 1, row[j - 1] + 1, previous[j - 1] + cost)
                if i > 1, j > 1, lhs[i - 1] == rhs[j - 2], lhs[i - 2] == rhs[j - 1] {
                    row[j] = min(row[j], twoBack[j - 2] + 1)
                }
            }
            swap(&twoBack, &previous)
            swap(&row, &previous)
        }
        return previous[m]
    }

    private static func lcsTokenIndexes(_ query: [Character], _ token: [Character]) -> [Int] {
        let n = query.count
        let m = token.count
        if n == 0 || m == 0 { return [] }
        var dp = Array(repeating: Array(repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                if query[i] == token[j] {
                    dp[i][j] = 1 + dp[i + 1][j + 1]
                } else {
                    dp[i][j] = max(dp[i + 1][j], dp[i][j + 1])
                }
            }
        }
        var i = 0
        var j = 0
        var matchedIndexes = [Int]()
        while i < n && j < m {
            if query[i] == token[j] {
                matchedIndexes.append(j)
                i += 1
                j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                i += 1
            } else {
                j += 1
            }
        }
        return matchedIndexes
    }

    private static func originalRange(from normalizedRange: Range<Int>, using token: SettingsSearchToken) -> Range<Int> {
        let start = token.normalizedToOriginal[normalizedRange.lowerBound]
        let end = token.normalizedToOriginal[normalizedRange.upperBound - 1] + 1
        return start..<end
    }

    private static func originalRanges(from normalizedIndexes: [Int], using token: SettingsSearchToken) -> [Range<Int>] {
        if normalizedIndexes.isEmpty { return [] }
        var ranges = [Range<Int>]()
        var runStart = normalizedIndexes[0]
        var runEnd = normalizedIndexes[0]
        normalizedIndexes.dropFirst().forEach { index in
            if index == runEnd + 1 {
                runEnd = index
            } else {
                ranges.append(originalRange(from: runStart..<(runEnd + 1), using: token))
                runStart = index
                runEnd = index
            }
        }
        ranges.append(originalRange(from: runStart..<(runEnd + 1), using: token))
        return mergeRanges(ranges)
    }

    private static func tokens(_ text: String) -> [SettingsSearchToken] {
        var tokens = [SettingsSearchToken]()
        var normalized = [Character]()
        var normalizedToOriginal = [Int]()
        func flushCurrentToken() {
            guard !normalized.isEmpty else { return }
            tokens.append(SettingsSearchToken(normalized: normalized, normalizedToOriginal: normalizedToOriginal))
            normalized.removeAll(keepingCapacity: true)
            normalizedToOriginal.removeAll(keepingCapacity: true)
        }
        for (originalIndex, character) in text.enumerated() {
            let normalizedChars = normalizedCharacters(character)
            if normalizedChars.isEmpty {
                flushCurrentToken()
                continue
            }
            normalizedChars.forEach {
                normalized.append($0)
                normalizedToOriginal.append(originalIndex)
            }
        }
        flushCurrentToken()
        return tokens
    }

    private static func normalizedCharacters(_ character: Character) -> [Character] {
        if let ascii = character.asciiValue {
            switch ascii {
            case 65...90: return [Character(UnicodeScalar(ascii + 32))]
            case 97...122, 48...57: return [character]
            case 32...126: return []
            default: break
            }
        }
        let folded = String(character).folding(options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive], locale: nil).lowercased()
        var chars = [Character]()
        folded.unicodeScalars.forEach {
            if isSearchScalar($0) {
                chars.append(Character(String($0)))
            }
        }
        return chars
    }

    private static func isSearchScalar(_ scalar: UnicodeScalar) -> Bool {
        if CharacterSet.whitespacesAndNewlines.contains(scalar) { return false }
        if CharacterSet.punctuationCharacters.contains(scalar) { return false }
        if CharacterSet.symbols.contains(scalar) { return false }
        return true
    }
}
