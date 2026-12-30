import Foundation

/// Pure Foundation model that maps a chunk's text and elapsed fraction (`0.0...1.0`)
/// to per-word timing spans weighted by character length and punctuation pauses
/// for `PhononTTSEngine`.
nonisolated enum WordTimingModel {
    struct WordSpan: Equatable, Sendable {
        let range: Range<String.Index>
        let startFraction: Double
        let endFraction: Double
        let weight: Double
        let text: String
    }

    /// Computes normalized `[0, 1]` timing spans for every word in `text`.
    static func computeSpans(for text: String) -> [WordSpan] {
        guard !text.isEmpty else { return [] }

        var rawTokens: [(range: Range<String.Index>, weight: Double, text: String)] = []
        var index = text.startIndex

        while index < text.endIndex {
            // Skip leading whitespace.
            while index < text.endIndex, text[index].isWhitespace {
                index = text.index(after: index)
            }
            guard index < text.endIndex else { break }

            // Collect contiguous non-whitespace characters as one word token.
            let tokenStart = index
            while index < text.endIndex, !text[index].isWhitespace {
                index = text.index(after: index)
            }
            let tokenEnd = index

            // Inspect trailing whitespace for newline pause bonus.
            var hasNewlineAfter = false
            var lookahead = index
            while lookahead < text.endIndex, text[lookahead].isWhitespace {
                if text[lookahead].isNewline {
                    hasNewlineAfter = true
                }
                lookahead = text.index(after: lookahead)
            }

            let rawWord = String(text[tokenStart..<tokenEnd])
            let weight = speechWeight(for: rawWord, followedByNewline: hasNewlineAfter)
            rawTokens.append((range: tokenStart..<tokenEnd, weight: weight, text: rawWord))
        }

        guard !rawTokens.isEmpty else { return [] }

        let totalWeight = rawTokens.reduce(0.0) { $0 + $1.weight }
        guard totalWeight > 0 else { return [] }

        var spans: [WordSpan] = []
        spans.reserveCapacity(rawTokens.count)

        var cursor = 0.0
        for (offset, token) in rawTokens.enumerated() {
            let start = cursor / totalWeight
            cursor += token.weight
            let end = (offset == rawTokens.count - 1) ? 1.0 : (cursor / totalWeight)
            spans.append(
                WordSpan(
                    range: token.range,
                    startFraction: start,
                    endFraction: max(start, end),
                    weight: token.weight,
                    text: token.text
                )
            )
        }

        return spans
    }

    /// Returns the index of the word span spoken at `progress` (`0.0...1.0`).
    static func activeSpanIndex(in spans: [WordSpan], at progress: Double) -> Int? {
        guard !spans.isEmpty else { return nil }
        let clamped = min(1.0, max(0.0, progress))

        var low = 0
        var high = spans.count - 1

        while low <= high {
            let mid = (low + high) / 2
            let span = spans[mid]
            if clamped < span.startFraction {
                high = mid - 1
            } else if clamped >= span.endFraction && mid < spans.count - 1 {
                low = mid + 1
            } else {
                return mid
            }
        }

        return max(0, min(spans.count - 1, low))
    }

    /// Estimates relative spoken duration weight for a token using its length and punctuation pauses.
    private static func speechWeight(for token: String, followedByNewline: Bool) -> Double {
        var coreCharacterCount = 0
        var digitCount = 0
        var pauseBonus = 0.0

        for character in token {
            if character.isNumber {
                digitCount += 1
                coreCharacterCount += 1
            } else if character.isLetter {
                coreCharacterCount += 1
            }
        }

        // Trailing punctuation introduces natural breath/cadence pauses.
        if let trailing = token.last {
            switch trailing {
            case ".", "!", "?":
                pauseBonus += 4.2
            case ";", ":":
                pauseBonus += 3.0
            case ",":
                pauseBonus += 2.2
            case "–", "—", "-":
                pauseBonus += 1.6
            case "\"", "'", "”", "“", "„", ")", "]":
                // Check character before closing quote/paren (e.g. `word."` or `Wort,“`).
                let prefix = token.dropLast()
                if let inner = prefix.last {
                    switch inner {
                    case ".", "!", "?": pauseBonus += 4.2
                    case ";", ":": pauseBonus += 3.0
                    case ",": pauseBonus += 2.2
                    default: break
                    }
                }
            default:
                break
            }
        }

        if followedByNewline {
            pauseBonus += 3.5
        }

        // Spoken digits generally take longer per glyph than letters.
        let baseLength = max(1.2, Double(coreCharacterCount) + Double(digitCount) * 0.8)
        return baseLength + pauseBonus
    }
}
