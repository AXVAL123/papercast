import Foundation

/// Pure, Foundation-only text matcher that maps cleaned `TextChunk` strings (and individual
/// spoken words inside them) back to exact UTF-16 `NSRange`s on a raw `PDFPage.string`.
///
/// Handles German & English line-break hyphenation (`Ent-\nscheidung` -> `Entscheidung`),
/// soft hyphens (`\u{00AD}`), uppercase hyphenated compounds (`E-\nMail` -> `E-Mail`),
/// and collapsed whitespace while maintaining a full offset map back to the raw page text.
nonisolated enum PDFHighlightMatcher {
    /// UTF-16 offset span in the original raw `PDFPage.string`.
    struct RawSpan: Equatable, Sendable {
        let utf16Start: Int
        let utf16End: Int
    }

    /// Normalized representation of a text string paired with a UTF-16 index map.
    struct NormalizedText: Equatable, Sendable {
        let characters: [Character]
        let rawSpans: [RawSpan]
        let text: String

        var isEmpty: Bool { characters.isEmpty }
    }

    /// Lightweight value input describing a chunk for page matching without coupling to SwiftData.
    struct ChunkLookup: Equatable, Hashable, Sendable {
        let index: Int
        let pageNumber: Int
        let text: String
    }

    /// Normalizes raw PDF text using the same rules as `PDFExtractor.cleanExtractedText`
    /// while preserving exact UTF-16 spans into `raw` for every emitted character.
    static func normalize(_ raw: String) -> NormalizedText {
        guard !raw.isEmpty else {
            return NormalizedText(characters: [], rawSpans: [], text: "")
        }

        // Convert to UTF-16 indexable characters with their exact (utf16Start, utf16End) offsets.
        struct IndexedChar {
            let char: Character
            let utf16Start: Int
            let utf16End: Int
        }

        var indexed: [IndexedChar] = []
        indexed.reserveCapacity(raw.utf16.count)

        var utf16Cursor = 0
        for ch in raw {
            let unitCount = ch.utf16.count
            let nextCursor = utf16Cursor + unitCount
            let normalizedChar: Character
            switch ch {
            case "\r\n", "\r":
                normalizedChar = "\n"
            case "\u{00A0}":
                normalizedChar = " "
            case "\u{200B}":
                utf16Cursor = nextCursor
                continue
            default:
                normalizedChar = ch
            }
            indexed.append(IndexedChar(char: normalizedChar, utf16Start: utf16Cursor, utf16End: nextCursor))
            utf16Cursor = nextCursor
        }

        var outChars: [Character] = []
        var outSpans: [RawSpan] = []
        outChars.reserveCapacity(indexed.count)
        outSpans.reserveCapacity(indexed.count)

        var pendingSpaceSpan: RawSpan?
        var i = 0

        func emitSpaceIfNeeded() {
            guard let spaceSpan = pendingSpaceSpan else { return }
            pendingSpaceSpan = nil
            if !outChars.isEmpty, outChars.last != " " {
                outChars.append(" ")
                outSpans.append(spaceSpan)
            }
        }

        while i < indexed.count {
            let current = indexed[i]

            // 1. Drop soft hyphens (and any horizontal whitespace + newline + whitespace after them).
            if current.char == "\u{00AD}" {
                var j = i + 1
                while j < indexed.count && (indexed[j].char == " " || indexed[j].char == "\t") {
                    j += 1
                }
                if j < indexed.count && indexed[j].char == "\n" {
                    j += 1
                    while j < indexed.count && (indexed[j].char == " " || indexed[j].char == "\t") {
                        j += 1
                    }
                    i = j
                } else {
                    i += 1
                }
                continue
            }

            // 2. Collapse hyphen across line breaks: `letter-[ \t]*\n[ \t]*letter`.
            if current.char == "-",
               let prev = outChars.last, prev.isLetter,
               pendingSpaceSpan == nil {
                var j = i + 1
                while j < indexed.count && (indexed[j].char == " " || indexed[j].char == "\t") {
                    j += 1
                }
                if j < indexed.count && indexed[j].char == "\n" {
                    var newlineCount = 0
                    while j < indexed.count && indexed[j].char == "\n" {
                        newlineCount += 1
                        j += 1
                    }
                    while j < indexed.count && (indexed[j].char == " " || indexed[j].char == "\t") {
                        j += 1
                    }
                    if newlineCount == 1, j < indexed.count, indexed[j].char.isLetter {
                        if indexed[j].char.isLowercase {
                            // e.g. `Ent-\nscheidung` -> `Entscheidung` (drop hyphen & line break)
                            i = j
                            continue
                        } else {
                            // e.g. `E-\nMail` -> `E-Mail` (keep hyphen, drop line break)
                            outChars.append("-")
                            outSpans.append(RawSpan(utf16Start: current.utf16Start, utf16End: current.utf16End))
                            i = j
                            continue
                        }
                    }
                }
            }

            // 3. Collapse all whitespace runs into a single ASCII space.
            if current.char.isWhitespace {
                let span = RawSpan(utf16Start: current.utf16Start, utf16End: current.utf16End)
                if let existing = pendingSpaceSpan {
                    pendingSpaceSpan = RawSpan(utf16Start: existing.utf16Start, utf16End: span.utf16End)
                } else {
                    pendingSpaceSpan = span
                }
                i += 1
                continue
            }

            emitSpaceIfNeeded()
            outChars.append(current.char)
            outSpans.append(RawSpan(utf16Start: current.utf16Start, utf16End: current.utf16End))
            i += 1
        }

        return NormalizedText(
            characters: outChars,
            rawSpans: outSpans,
            text: String(outChars)
        )
    }

    /// Finds the exact UTF-16 `NSRange` for `chunkText` inside a normalized page.
    /// Returns both the raw `NSRange` and the normalized character offset range for fast word lookups.
    static func matchChunk(
        _ chunkText: String,
        in normalizedPage: NormalizedText,
        startingAtUTF16Offset minUTF16Offset: Int = 0
    ) -> (rawRange: NSRange, normalizedRange: Range<Int>)? {
        let normalizedChunk = normalize(chunkText)
        guard !normalizedChunk.isEmpty, !normalizedPage.isEmpty else { return nil }

        let startIndex = normalizedIndex(forUTF16Offset: minUTF16Offset, in: normalizedPage)

        // Strategy 1: Exact substring match from `startIndex` onward (preserves reading order for repeats).
        if let found = findSubsequence(normalizedChunk.characters, in: normalizedPage.characters, from: startIndex) {
            return (rawRange(for: found, in: normalizedPage), found)
        }

        // Strategy 2: Exact match anywhere on the page.
        if startIndex > 0,
           let found = findSubsequence(normalizedChunk.characters, in: normalizedPage.characters, from: 0) {
            return (rawRange(for: found, in: normalizedPage), found)
        }

        // Strategy 3: Case-insensitive exact match.
        let lowerPage = normalizedPage.characters.map { $0.lowercased().first ?? $0 }
        let lowerChunk = normalizedChunk.characters.map { $0.lowercased().first ?? $0 }
        if let found = findSubsequence(lowerChunk, in: lowerPage, from: startIndex)
            ?? findSubsequence(lowerChunk, in: lowerPage, from: 0) {
            return (rawRange(for: found, in: normalizedPage), found)
        }

        // Strategy 4: Leading + trailing anchor match (survives stripped footers/page numbers mid-chunk).
        let words = normalizedChunk.text.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return nil }

        let leadAnchor = Array(words.prefix(min(4, words.count)).joined(separator: " ").lowercased())
        let tailAnchor = Array(words.suffix(min(3, words.count)).joined(separator: " ").lowercased())

        if let leadFound = findSubsequence(leadAnchor, in: lowerPage, from: startIndex)
            ?? findSubsequence(leadAnchor, in: lowerPage, from: 0) {
            if let tailFound = findSubsequence(tailAnchor, in: lowerPage, from: leadFound.lowerBound),
               tailFound.upperBound - leadFound.lowerBound <= normalizedChunk.characters.count + 160 {
                let combined = leadFound.lowerBound..<tailFound.upperBound
                return (rawRange(for: combined, in: normalizedPage), combined)
            }
            let clampedUpper = min(normalizedPage.characters.count, leadFound.lowerBound + normalizedChunk.characters.count)
            let fallbackRange = leadFound.lowerBound..<clampedUpper
            return (rawRange(for: fallbackRange, in: normalizedPage), fallbackRange)
        }

        // Strategy 5: Single first-word fallback if unique/short chunk.
        if let firstWord = words.first, firstWord.count >= 4 {
            let token = Array(firstWord.lowercased())
            if let found = findSubsequence(token, in: lowerPage, from: startIndex)
                ?? findSubsequence(token, in: lowerPage, from: 0) {
                return (rawRange(for: found, in: normalizedPage), found)
            }
        }

        return nil
    }

    /// Maps a `WordTimingModel.WordSpan` inside `chunkText` to an exact UTF-16 `NSRange` on the raw PDF page.
    static func matchWord(
        _ wordSpan: WordTimingModel.WordSpan,
        inChunkRange chunkNormRange: Range<Int>,
        normalizedPage: NormalizedText
    ) -> NSRange? {
        let normalizedWord = normalize(wordSpan.text)
        guard !normalizedWord.isEmpty,
              chunkNormRange.lowerBound >= 0,
              chunkNormRange.upperBound <= normalizedPage.characters.count,
              chunkNormRange.lowerBound < chunkNormRange.upperBound else {
            return nil
        }

        // Slice strictly inside the matched chunk range so identical words elsewhere on the page never match.
        let slice = Array(normalizedPage.characters[chunkNormRange])
        if let local = findSubsequence(normalizedWord.characters, in: slice, from: 0) {
            let global = (chunkNormRange.lowerBound + local.lowerBound)..<(chunkNormRange.lowerBound + local.upperBound)
            return rawRange(for: global, in: normalizedPage)
        }

        // Try stripped punctuation fallback (e.g. quote style mismatch).
        let strippedWord = normalizedWord.characters.filter { $0.isLetter || $0.isNumber }
        guard !strippedWord.isEmpty else { return nil }
        let lowerSlice = slice.map { $0.lowercased().first ?? $0 }
        let lowerToken = strippedWord.map { $0.lowercased().first ?? $0 }
        if let local = findSubsequence(lowerToken, in: lowerSlice, from: 0) {
            let global = (chunkNormRange.lowerBound + local.lowerBound)..<(chunkNormRange.lowerBound + local.upperBound)
            return rawRange(for: global, in: normalizedPage)
        }

        return nil
    }

    /// More accurate overload when the exact word appears multiple times in the same chunk:
    /// searches starting near the word's proportional position inside the chunk.
    static func matchWord(
        _ wordText: String,
        expectedStartFraction: Double,
        inChunkRange chunkNormRange: Range<Int>,
        normalizedPage: NormalizedText
    ) -> NSRange? {
        let normalizedWord = normalize(wordText)
        guard !normalizedWord.isEmpty,
              chunkNormRange.lowerBound >= 0,
              chunkNormRange.upperBound <= normalizedPage.characters.count,
              chunkNormRange.lowerBound < chunkNormRange.upperBound else {
            return nil
        }

        let sliceCount = chunkNormRange.count
        let slice = Array(normalizedPage.characters[chunkNormRange])
        let expectedLocalOffset = Int((min(1.0, max(0.0, expectedStartFraction)) * Double(sliceCount)).rounded())
        let backstep = max(12, normalizedWord.characters.count * 2)
        let searchStart = max(0, min(sliceCount - 1, expectedLocalOffset - backstep))

        if let local = findClosestSubsequence(normalizedWord.characters, in: slice, around: expectedLocalOffset, minSearchStart: searchStart) {
            let global = (chunkNormRange.lowerBound + local.lowerBound)..<(chunkNormRange.lowerBound + local.upperBound)
            return rawRange(for: global, in: normalizedPage)
        }

        let strippedWord = normalizedWord.characters.filter { $0.isLetter || $0.isNumber }
        if !strippedWord.isEmpty {
            let lowerSlice = slice.map { $0.lowercased().first ?? $0 }
            let lowerToken = strippedWord.map { $0.lowercased().first ?? $0 }
            if let local = findClosestSubsequence(lowerToken, in: lowerSlice, around: expectedLocalOffset, minSearchStart: 0) {
                let global = (chunkNormRange.lowerBound + local.lowerBound)..<(chunkNormRange.lowerBound + local.upperBound)
                return rawRange(for: global, in: normalizedPage)
            }
        }

        return nil
    }

    /// Maps every chunk on a page to its ordered `NSRange` on `rawPageString`.
    static func mapChunksOnPage(
        _ chunks: [ChunkLookup],
        normalizedPage: NormalizedText
    ) -> [Int: (rawRange: NSRange, normalizedRange: Range<Int>)] {
        var result: [Int: (rawRange: NSRange, normalizedRange: Range<Int>)] = [:]
        var cursorUTF16 = 0

        for chunk in chunks.sorted(by: { $0.index < $1.index }) {
            guard let match = matchChunk(chunk.text, in: normalizedPage, startingAtUTF16Offset: cursorUTF16) else {
                continue
            }
            result[chunk.index] = match
            cursorUTF16 = max(cursorUTF16, match.rawRange.location + match.rawRange.length)
        }

        return result
    }

    /// Finds the chunk index corresponding to a tapped UTF-16 `characterIndex` on a PDF page.
    /// Falls back to the nearest chunk range on that page if the user tapped slightly outside text bounds.
    static func findChunkIndex(
        forCharacterIndex characterIndex: Int,
        in mappedRanges: [Int: (rawRange: NSRange, normalizedRange: Range<Int>)]
    ) -> Int? {
        guard !mappedRanges.isEmpty, characterIndex >= 0 else { return nil }

        // Exact containment match first.
        if let exact = mappedRanges.first(where: { _, value in
            let range = value.rawRange
            return characterIndex >= range.location && characterIndex < range.location + range.length
        }) {
            return exact.key
        }

        // Nearest range within a reasonable tolerance (handles inter-line/margin taps).
        let nearest = mappedRanges.min { lhs, rhs in
            distance(from: characterIndex, to: lhs.value.rawRange) < distance(from: characterIndex, to: rhs.value.rawRange)
        }

        guard let nearest else { return nil }
        let dist = distance(from: characterIndex, to: nearest.value.rawRange)
        return dist <= 120 ? nearest.key : nil
    }

    // MARK: - Private Helpers

    private static func distance(from point: Int, to range: NSRange) -> Int {
        let start = range.location
        let end = range.location + range.length
        if point < start { return start - point }
        if point >= end { return point - end + 1 }
        return 0
    }

    private static func rawRange(for normalizedRange: Range<Int>, in page: NormalizedText) -> NSRange {
        guard !normalizedRange.isEmpty,
              normalizedRange.lowerBound >= 0,
              normalizedRange.upperBound <= page.rawSpans.count else {
            return NSRange(location: NSNotFound, length: 0)
        }
        let start = page.rawSpans[normalizedRange.lowerBound].utf16Start
        let end = page.rawSpans[normalizedRange.upperBound - 1].utf16End
        return NSRange(location: start, length: max(0, end - start))
    }

    private static func normalizedIndex(forUTF16Offset offset: Int, in page: NormalizedText) -> Int {
        guard offset > 0 else { return 0 }
        if let idx = page.rawSpans.firstIndex(where: { $0.utf16Start >= offset }) {
            return idx
        }
        return 0
    }

    private static func findSubsequence<T: Equatable>(
        _ needle: [T],
        in haystack: [T],
        from startIndex: Int
    ) -> Range<Int>? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let start = max(0, min(startIndex, haystack.count - needle.count))
        let maxStart = haystack.count - needle.count

        for i in start...maxStart {
            var matched = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched {
                return i..<(i + needle.count)
            }
        }
        return nil
    }

    private static func findClosestSubsequence(
        _ needle: [Character],
        in haystack: [Character],
        around targetIndex: Int,
        minSearchStart: Int
    ) -> Range<Int>? {
        guard !needle.isEmpty, haystack.count >= needle.count else { return nil }
        let start = max(0, min(minSearchStart, haystack.count - needle.count))
        let maxStart = haystack.count - needle.count

        var bestBoundaryRange: Range<Int>?
        var bestBoundaryDistance = Int.max
        var bestFallbackRange: Range<Int>?
        var bestFallbackDistance = Int.max

        for i in start...maxStart {
            var matched = true
            for j in 0..<needle.count {
                if haystack[i + j] != needle[j] {
                    matched = false
                    break
                }
            }
            if matched {
                let end = i + needle.count
                let leftOK = (i == 0) || !haystack[i - 1].isLetter
                let rightOK = (end == haystack.count) || !haystack[end].isLetter
                let d = abs(i - targetIndex)

                if leftOK && rightOK {
                    if d < bestBoundaryDistance {
                        bestBoundaryDistance = d
                        bestBoundaryRange = i..<end
                    }
                } else if d < bestFallbackDistance {
                    bestFallbackDistance = d
                    bestFallbackRange = i..<end
                }
            }
        }

        if let bestBoundaryRange {
            return bestBoundaryRange
        }
        if let bestFallbackRange {
            return bestFallbackRange
        }

        // Fall back to full slice if window started past the match.
        if start > 0 {
            return findClosestSubsequence(needle, in: haystack, around: targetIndex, minSearchStart: 0)
        }
        return nil
    }
}
