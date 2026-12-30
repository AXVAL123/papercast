import CoreGraphics
import Foundation
import NaturalLanguage
import PDFKit

nonisolated struct ExtractedChunk: Equatable, Sendable {
    let index: Int
    let pageNumber: Int
    let text: String
}

nonisolated struct PDFExtractionResult: Sendable {
    let title: String
    let author: String
    let pageCount: Int
    let detectedLanguageCode: String
    let chunks: [ExtractedChunk]
}

nonisolated struct PDFLineBlock: Equatable, Sendable {
    let text: String
    let bounds: CGRect
}

nonisolated enum PDFExtractorError: LocalizedError {
    case unableToOpenDocument
    case noReadableText

    var errorDescription: String? {
        switch self {
        case .unableToOpenDocument:
            String(localized: "Unable to open the PDF document.")
        case .noReadableText:
            String(localized: "No readable text was found in this PDF. Scanned image-only PDFs are not supported yet.")
        }
    }
}

nonisolated struct PDFExtractor: Sendable {
    struct Configuration: Sendable {
        /// Fraction of page height ignored at the top of each page (0.0...0.25).
        var headerCropFraction: Double = 0.08
        /// Fraction of page height ignored at the bottom of each page (0.0...0.25).
        var footerCropFraction: Double = 0.08
        /// Target minimum characters per chunk before allowing a paragraph-boundary flush.
        var targetMinChunkCharacters: Int = 380
        /// Target maximum characters per chunk when greedily packing sentences.
        var targetMaxChunkCharacters: Int = 500
        /// Hard maximum characters per chunk so Phonon's `max_frames` limit (859) is never exceeded.
        var hardMaxChunkCharacters: Int = 520

        init(
            headerCropFraction: Double = 0.08,
            footerCropFraction: Double = 0.08,
            targetMinChunkCharacters: Int = 380,
            targetMaxChunkCharacters: Int = 500,
            hardMaxChunkCharacters: Int = 520
        ) {
            self.headerCropFraction = min(0.25, max(0.0, headerCropFraction))
            self.footerCropFraction = min(0.25, max(0.0, footerCropFraction))
            self.targetMinChunkCharacters = max(50, targetMinChunkCharacters)
            self.targetMaxChunkCharacters = max(self.targetMinChunkCharacters, targetMaxChunkCharacters)
            self.hardMaxChunkCharacters = max(self.targetMaxChunkCharacters, hardMaxChunkCharacters)
        }
    }

    let configuration: Configuration

    init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    func extract(from url: URL, fallbackTitle: String? = nil) throws -> PDFExtractionResult {
        guard let document = PDFDocument(url: url) else {
            throw PDFExtractorError.unableToOpenDocument
        }
        return try extract(
            from: document,
            fallbackTitle: fallbackTitle ?? url.deletingPathExtension().lastPathComponent
        )
    }

    func extract(from document: PDFDocument, fallbackTitle: String) throws -> PDFExtractionResult {
        let pageCount = document.pageCount
        var allChunks: [ExtractedChunk] = []
        var sampleTextParts: [String] = []

        for pageIndex in 0..<pageCount {
            guard let page = document.page(at: pageIndex) else { continue }
            let pageNumber = pageIndex + 1
            let cleanedPageText = extractCleanText(from: page)
            guard !cleanedPageText.isEmpty else { continue }

            if sampleTextParts.count < 8 {
                sampleTextParts.append(String(cleanedPageText.prefix(600)))
            }

            let pageChunks = chunkText(cleanedPageText)
            for chunkText in pageChunks {
                let trimmed = chunkText.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !trimmed.isEmpty, !Self.isPurePunctuationOrEmpty(trimmed) else { continue }
                allChunks.append(
                    ExtractedChunk(
                        index: allChunks.count,
                        pageNumber: pageNumber,
                        text: trimmed
                    )
                )
            }
        }

        guard !allChunks.isEmpty else {
            throw PDFExtractorError.noReadableText
        }

        #if DEBUG
        print("[PDFExtractor] Extracted \(allChunks.count) chunks from \(pageCount) pages")
        #endif

        let attributes = document.documentAttributes ?? [:]
        let rawTitle = (attributes[PDFDocumentAttribute.titleAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false ? rawTitle : nil) ?? fallbackTitle

        let author = (attributes[PDFDocumentAttribute.authorAttribute] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""

        let languageCode = Self.detectLanguage(in: sampleTextParts.joined(separator: "\n"))

        return PDFExtractionResult(
            title: title,
            author: author,
            pageCount: pageCount,
            detectedLanguageCode: languageCode,
            chunks: allChunks
        )
    }

    // MARK: - Stage 1: Page Text Cleanup

    /// Extracts and cleans readable text from a single `PDFPage`.
    func extractCleanText(from page: PDFPage) -> String {
        let pageBounds = page.bounds(for: .cropBox)
        let fullSelection = page.selection(for: pageBounds)
        let lineSelections = fullSelection?.selectionsByLine() ?? []

        let lineBlocks: [PDFLineBlock] = lineSelections.compactMap { selection in
            guard let text = selection.string else { return nil }
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty, !Self.isPurePunctuationOrEmpty(trimmed) else { return nil }
            return PDFLineBlock(text: trimmed, bounds: selection.bounds(for: page))
        }

        if !lineBlocks.isEmpty {
            let filtered = filterHeadersFootersAndPageNumbers(blocks: lineBlocks, pageBounds: pageBounds)
            let joined = assembleParagraphs(from: filtered)
            return Self.cleanExtractedText(joined)
        }

        // Fallback if selectionsByLine() produced no lines.
        guard let fallback = page.string?.trimmingCharacters(in: .whitespacesAndNewlines), !fallback.isEmpty else {
            return ""
        }
        return Self.cleanExtractedText(fallback)
    }

    /// Filters out text blocks located inside the top header band, bottom footer band,
    /// or matching standalone page-number patterns near the top/bottom margins.
    func filterHeadersFootersAndPageNumbers(blocks: [PDFLineBlock], pageBounds: CGRect) -> [PDFLineBlock] {
        guard pageBounds.height > 0 else { return blocks }

        // In PDF coordinates, minY is bottom and maxY is top.
        let headerCutoffY = pageBounds.maxY - (pageBounds.height * configuration.headerCropFraction)
        let footerCutoffY = pageBounds.minY + (pageBounds.height * configuration.footerCropFraction)

        // Slightly wider band for detecting standalone page numbers like "12" or "Page 3 of 10".
        let pageNumberMargin = max(0.12, max(configuration.headerCropFraction, configuration.footerCropFraction))
        let topNumberCutoffY = pageBounds.maxY - (pageBounds.height * pageNumberMargin)
        let bottomNumberCutoffY = pageBounds.minY + (pageBounds.height * pageNumberMargin)

        return blocks.filter { block in
            let midY = block.bounds.midY
            if configuration.headerCropFraction > 0 && midY >= headerCutoffY {
                return false
            }
            if configuration.footerCropFraction > 0 && midY <= footerCutoffY {
                return false
            }
            let nearEdge = (midY >= topNumberCutoffY || midY <= bottomNumberCutoffY)
            if nearEdge && Self.isLikelyPageNumber(block.text) {
                return false
            }
            return true
        }
    }

    /// Reconstructs reading-order text from PDFKit line selections:
    /// - Merges adjacent fragments on the same visual baseline with a space `" "` (prevents inline run fragmentation).
    /// - Uses `"\n"` for normal line wraps within paragraphs (including 1.5x spaced lines).
    /// - Emits `"\n\n"` only for genuine paragraph gaps or clear multi-column jumps.
    func assembleParagraphs(from blocks: [PDFLineBlock]) -> String {
        guard !blocks.isEmpty else { return "" }

        // Ignore tiny punctuation/superscript boxes so medianHeight reflects body font size.
        let meaningfulHeights = blocks.map(\.bounds.height).filter { $0 >= 4.0 }.sorted()
        let fallbackHeights = blocks.map(\.bounds.height).filter { $0 > 0 }.sorted()
        let heights = meaningfulHeights.isEmpty ? fallbackHeights : meaningfulHeights
        let medianHeight = heights.isEmpty ? 12.0 : heights[heights.count / 2]

        let sameLineTolerance = medianHeight * 0.45
        let paragraphGapThreshold = medianHeight * 1.15

        var output = blocks[0].text
        var previousBounds = blocks[0].bounds

        for block in blocks.dropFirst() {
            // Same visual horizontal baseline (e.g. bold/italic/kerning/table spans emitted separately by PDFKit).
            if abs(block.bounds.midY - previousBounds.midY) <= sameLineTolerance {
                if !output.hasSuffix(" ") && !output.hasSuffix("-") && !block.text.hasPrefix(" ") {
                    output.append(" ")
                }
                output.append(block.text)
                previousBounds = previousBounds.union(block.bounds)
                continue
            }

            // In PDF coordinates, lines progress downward (decreasing y).
            let verticalGap = previousBounds.minY - block.bounds.maxY
            let isColumnJump = block.bounds.minY > previousBounds.maxY + medianHeight * 2.0
                && abs(block.bounds.minX - previousBounds.minX) > medianHeight * 3.0
            let isParagraphBreak = verticalGap > paragraphGapThreshold || isColumnJump

            if isParagraphBreak {
                output.append("\n\n")
            } else {
                output.append("\n")
            }
            output.append(block.text)
            previousBounds = block.bounds
        }

        return output
    }

    /// Cleans hyphenated line breaks, stray newlines inside paragraphs, redundant whitespace,
    /// and pure punctuation or page-number-only fragments.
    static func cleanExtractedText(_ raw: String) -> String {
        guard !raw.isEmpty else { return "" }

        var text = raw
            .replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
            // Normalize non-breaking spaces and zero-width spaces.
            .replacingOccurrences(of: "\u{00A0}", with: " ")
            .replacingOccurrences(of: "\u{200B}", with: "")

        // 1. Remove soft hyphens across line breaks or inline.
        text = text.replacingOccurrences(
            of: "\u{00AD}[ \\t]*\\n[ \\t]*",
            with: "",
            options: .regularExpression
        )
        text = text.replacingOccurrences(of: "\u{00AD}", with: "")

        // 2. Rejoin hyphenated words across line breaks:
        //    - Lowercase continuation (e.g. "Ent-\nscheidung" -> "Entscheidung")
        text = text.replacingOccurrences(
            of: "([\\p{L}])-[ \\t]*\\n[ \\t]*([\\p{Ll}])",
            with: "$1$2",
            options: .regularExpression
        )
        //    - Uppercase continuation (e.g. "E-\nMail" -> "E-Mail")
        text = text.replacingOccurrences(
            of: "([\\p{L}])-[ \\t]*\\n[ \\t]*([\\p{Lu}])",
            with: "$1-$2",
            options: .regularExpression
        )

        // 3. Split on explicit paragraph breaks (2+ newlines), collapse stray single newlines inside paragraphs.
        let paragraphSeparator = #"\n[ \t]*\n+"#
        let normalizedParagraphs = text
            .replacingOccurrences(of: paragraphSeparator, with: "\u{0000}", options: .regularExpression)
            .components(separatedBy: "\u{0000}")
            .map { paragraph -> String in
                paragraph
                    .replacingOccurrences(of: #"\n+"#, with: " ", options: .regularExpression)
                    .replacingOccurrences(of: #"[ \t]{2,}"#, with: " ", options: .regularExpression)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
            }
            .filter { paragraph in
                !paragraph.isEmpty
                    && !isPurePunctuationOrEmpty(paragraph)
                    && !isExplicitPageMarker(paragraph)
            }

        return normalizedParagraphs.joined(separator: "\n\n")
    }

    /// Detects whether a line is a standalone page number marker (English or German).
    static func isLikelyPageNumber(_ line: String) -> Bool {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty, trimmed.count <= 24 else { return false }

        let patterns = [
            #"^\d{1,5}$"#,
            #"^[-–—•·\[\(]*\s*\d{1,5}\s*[-–—•·\]\)]*$"#,
            #"^\d{1,4}\s*/\s*\d{1,4}$"#,
            #"^(?i)(page|seite|p\.?|s\.?)\s*\d{1,4}(\s*(of|von|/)\s*\d{1,4})?$"#
        ]

        return patterns.contains { pattern in
            trimmed.range(of: pattern, options: .regularExpression) != nil
        }
    }

    /// Matches explicit page markers like `"Seite 3 von 9"` or `"Page 2 of 10"` anywhere in a paragraph.
    private static func isExplicitPageMarker(_ text: String) -> Bool {
        guard text.count <= 24 else { return false }
        let pattern = #"^(?i)(page|seite)\s*\d{1,4}(\s*(of|von|/)\s*\d{1,4})?$"#
        return text.range(of: pattern, options: .regularExpression) != nil
    }

    /// Returns true if the fragment is empty or contains no letters/digits (e.g. bullets, rules, dots).
    static func isPurePunctuationOrEmpty(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return true }
        return trimmed.rangeOfCharacter(from: .alphanumerics) == nil
    }

    // MARK: - Stage 2: Greedy Sentence-Aware Chunk Packer

    /// Greedily packs cleaned sentences and short paragraphs into ~380–500 character chunks
    /// (hard cap `hardMaxChunkCharacters`, default 520, so Phonon's `max_frames` is never exceeded).
    func chunkText(_ text: String) -> [String] {
        let paragraphs = text
            .components(separatedBy: "\n\n")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !Self.isPurePunctuationOrEmpty($0) }

        guard !paragraphs.isEmpty else { return [] }

        let targetMin = configuration.targetMinChunkCharacters
        let targetMax = configuration.targetMaxChunkCharacters
        let hardMax = configuration.hardMaxChunkCharacters

        var chunks: [String] = []
        var buffer = ""

        func flushBuffer() {
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty && !Self.isPurePunctuationOrEmpty(trimmed) {
                chunks.append(trimmed)
            }
            buffer = ""
        }

        for paragraph in paragraphs {
            let sentences = Self.splitIntoSentences(paragraph)
            guard !sentences.isEmpty else { continue }

            // Flush at a paragraph boundary ONLY if the current chunk is already in the target range.
            // Short paragraphs and headings stay packed with following text to prevent tiny chunks.
            if !buffer.isEmpty && buffer.count >= targetMin {
                flushBuffer()
            }

            for sentence in sentences {
                let parts: [String]
                if sentence.count > hardMax {
                    parts = Self.splitLongSentence(sentence, maxLength: hardMax)
                } else {
                    parts = [sentence]
                }

                for part in parts {
                    let trimmedPart = part.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmedPart.isEmpty, !Self.isPurePunctuationOrEmpty(trimmedPart) else { continue }

                    if buffer.isEmpty {
                        buffer = trimmedPart
                    } else if buffer.count + 1 + trimmedPart.count <= targetMax {
                        buffer.append(" ")
                        buffer.append(trimmedPart)
                    } else {
                        flushBuffer()
                        buffer = trimmedPart
                    }

                    if buffer.count >= targetMax {
                        flushBuffer()
                    }
                }
            }
        }

        flushBuffer()

        // Merge a tiny trailing chunk (10–60 chars) back into the previous chunk if it stays within the hard cap.
        if chunks.count >= 2,
           let last = chunks.last,
           last.count < 60,
           chunks[chunks.count - 2].count + 1 + last.count <= hardMax {
            chunks[chunks.count - 2] += " " + last
            chunks.removeLast()
        }

        return chunks
    }

    /// Abbreviations (normalized lowercase with internal spaces stripped) that must NOT trigger a sentence break.
    private static let nonBreakingAbbreviations: Set<String> = [
        // German general & academic
        "z.b.", "d.h.", "u.a.", "u.ä.", "u.u.", "usw.", "bzw.", "ca.", "bspw.", "insb.", "evtl.", "ggf.",
        "inkl.", "exkl.", "zzgl.", "mind.", "max.", "dr.", "prof.", "hr.", "fr.", "str.", "tel.", "fax.",
        "hrsg.", "aufl.", "bd.", "jhg.", "anm.", "abb.", "tab.", "kap.", "bearb.",
        // German legal citations
        "vgl.", "abs.", "art.", "nr.", "rn.", "s.", "f.", "ff.", "par.", "lit.", "ziff.", "s.a.", "s.o.",
        "s.u.", "o.ä.", "o.g.", "i.d.r.", "i.s.d.", "i.v.m.", "m.w.n.", "a.a.", "h.m.",
        // English
        "mr.", "mrs.", "ms.", "st.", "etc.", "e.g.", "i.e.", "vs.", "fig.", "no.", "pp.", "ed.", "vol.",
        "ch.", "sec.", "ref.", "al."
    ]

    /// Uses `NLTokenizer` for sentence splitting while keeping common German/English abbreviations
    /// (`z.B.`, `z. B.`, `bzw.`, `vgl.`, `Abs.`, `Art.`, `Nr.`, `Rn.`, `S.`, `f.`, `ff.`, `Dr.`, `Prof.`,
    /// `u.a.`, `etc.`, `e.g.`, `i.e.`, `vs.`), single initials, and ordinals (`1.`, `2.`) intact.
    static func splitIntoSentences(_ text: String) -> [String] {
        let tokenizer = NLTokenizer(unit: .sentence)
        tokenizer.string = text

        var rawSentences: [String] = []
        tokenizer.enumerateTokens(in: text.startIndex..<text.endIndex) { range, _ in
            let sentence = text[range].trimmingCharacters(in: .whitespacesAndNewlines)
            if !sentence.isEmpty && !isPurePunctuationOrEmpty(sentence) {
                rawSentences.append(sentence)
            }
            return true
        }

        // Fallback if NLTokenizer returned nothing.
        if rawSentences.isEmpty {
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            return (!trimmed.isEmpty && !isPurePunctuationOrEmpty(trimmed)) ? [trimmed] : []
        }

        var merged: [String] = []
        for sentence in rawSentences {
            if let last = merged.last, endsWithAbbreviationOrOrdinal(last) {
                merged[merged.count - 1] = "\(last) \(sentence)"
                continue
            }
            merged.append(sentence)
        }

        return merged
    }

    /// Checks whole-token trailing abbreviations (both compact `z.B.` and spaced `z. B.`),
    /// 1–3 digit ordinals (`1.`, `2.`), and single-letter initials (`B.`, `J.`).
    private static func endsWithAbbreviationOrOrdinal(_ text: String) -> Bool {
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasSuffix(".") else { return false }

        let tokens = trimmed.split(whereSeparator: \.isWhitespace)
        guard let lastRaw = tokens.last else { return false }

        let leadingTrim = CharacterSet(charactersIn: "([{\"'„‚“‘«»–—-")
        let lastToken = String(lastRaw)
            .lowercased()
            .trimmingCharacters(in: leadingTrim)

        // Single-token abbreviation check (word-boundary safe: "alles." will NOT match "s.").
        if nonBreakingAbbreviations.contains(lastToken) {
            return true
        }

        // Multi-token spaced abbreviation check (e.g. "z. B.", "d. h.", "u. a.", "i. d. R.").
        if tokens.count >= 2 {
            let lastTwo = (String(tokens[tokens.count - 2]).trimmingCharacters(in: leadingTrim) + String(lastRaw))
                .lowercased()
            if nonBreakingAbbreviations.contains(lastTwo) {
                return true
            }
        }
        if tokens.count >= 3 {
            let lastThree = (
                String(tokens[tokens.count - 3]).trimmingCharacters(in: leadingTrim)
                + String(tokens[tokens.count - 2])
                + String(lastRaw)
            ).lowercased()
            if nonBreakingAbbreviations.contains(lastThree) {
                return true
            }
        }

        // Ordinals of 1-3 digits (e.g. "1.", "2.", "14."), leaving 4-digit years ("2024.") as sentence ends.
        if lastToken.range(of: #"^\d{1,3}\.$"#, options: .regularExpression) != nil {
            return true
        }

        // Single-letter initial (e.g. "B.", "J.").
        if lastToken.range(of: #"^[a-zäöü]\.$"#, options: .regularExpression) != nil {
            return true
        }

        return false
    }

    private static func splitLongSentence(_ sentence: String, maxLength: Int) -> [String] {
        var result: [String] = []
        var remaining = sentence.trimmingCharacters(in: .whitespacesAndNewlines)

        while remaining.count > maxLength {
            let limitIndex = remaining.index(remaining.startIndex, offsetBy: maxLength)
            let searchSlice = remaining[..<limitIndex]

            let splitIndex: String.Index
            if let punctRange = searchSlice.range(of: #"[;:,–—]\s+"#, options: [.regularExpression, .backwards]),
               remaining.distance(from: remaining.startIndex, to: punctRange.upperBound) > maxLength / 3 {
                splitIndex = punctRange.upperBound
            } else if let spaceIndex = searchSlice.lastIndex(of: " "),
                      remaining.distance(from: remaining.startIndex, to: spaceIndex) > maxLength / 3 {
                splitIndex = spaceIndex
            } else {
                splitIndex = limitIndex
            }

            let part = remaining[..<splitIndex].trimmingCharacters(in: .whitespacesAndNewlines)
            if !part.isEmpty {
                result.append(part)
            }
            remaining = remaining[splitIndex...].trimmingCharacters(in: .whitespacesAndNewlines)
        }

        if !remaining.isEmpty {
            result.append(remaining)
        }
        return result
    }

    /// Maps the user's system locale to a Phonon-supported ISO language code (`de`, `en`, `fr`, `es`, `pt`),
    /// defaulting to `"en"`.
    static func preferredSystemTTSLanguageCode(locale: Locale = .current) -> String {
        let supported: Set<String> = ["de", "en", "fr", "es", "pt"]
        if let code = locale.language.languageCode?.identifier.lowercased(), supported.contains(code) {
            return code
        }
        return "en"
    }

    /// Detects the actual document language using `NLLanguageRecognizer`, falling back to
    /// the provided fallback language (or the user's system language) when detection is inconclusive.
    static func detectLanguage(in text: String, fallback: String? = nil) -> String {
        let resolvedFallback = fallback ?? preferredSystemTTSLanguageCode()
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return resolvedFallback }

        let recognizer = NLLanguageRecognizer()
        recognizer.languageConstraints = [.english, .german, .french, .spanish, .portuguese]
        recognizer.processString(trimmed)

        let hypotheses = recognizer.languageHypotheses(withMaximum: 2)
        if let dominant = recognizer.dominantLanguage,
           let confidence = hypotheses[dominant],
           confidence >= 0.45 {
            switch dominant {
            case .german: return "de"
            case .english: return "en"
            case .french: return "fr"
            case .spanish: return "es"
            case .portuguese: return "pt"
            default: break
            }
        }
        return resolvedFallback
    }
}
