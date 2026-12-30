import CoreGraphics
import Foundation
import PDFKit
import Testing
#if os(iOS)
import UIKit
#endif
@testable import FileApp

@Suite("PDFHighlightMatcher Tests")
struct PDFHighlightMatcherTests {
    @Test("Maps German hyphenated words, soft hyphens, and uppercase compounds back to raw UTF-16 ranges")
    func mapsHyphenatedGermanWordsToExactRawRanges() {
        let rawPage = "Dies ist eine wichtige Ent-\nscheidung über soft\u{00AD}\nhyphenation und E-\nMail Einstellungen."
        let nsRaw = rawPage as NSString
        let normalized = PDFHighlightMatcher.normalize(rawPage)

        #expect(normalized.text == "Dies ist eine wichtige Entscheidung über softhyphenation und E-Mail Einstellungen.")

        let decisionMatch = PDFHighlightMatcher.matchChunk("Entscheidung", in: normalized)
        #expect(decisionMatch != nil)
        if let decisionMatch {
            #expect(nsRaw.substring(with: decisionMatch.rawRange) == "Ent-\nscheidung")
        }

        let softHyphenMatch = PDFHighlightMatcher.matchChunk("softhyphenation", in: normalized)
        #expect(softHyphenMatch != nil)
        if let softHyphenMatch {
            #expect(nsRaw.substring(with: softHyphenMatch.rawRange) == "soft\u{00AD}\nhyphenation")
        }

        let emailMatch = PDFHighlightMatcher.matchChunk("E-Mail", in: normalized)
        #expect(emailMatch != nil)
        if let emailMatch {
            #expect(nsRaw.substring(with: emailMatch.rawRange) == "E-\nMail")
        }
    }

    @Test("Matches multi-line chunks with collapsed whitespace and stray line breaks")
    func matchesMultiLineChunkWithCollapsedWhitespace() {
        let rawPage = """
        Header Text

        Erste Zeile eines Absatzes
        mit   mehreren\t\tLeerzeichen\u{00A0}und
        einem Umbruch vor dem Ende.

        Nächster Absatz.
        """
        let nsRaw = rawPage as NSString
        let normalized = PDFHighlightMatcher.normalize(rawPage)
        let cleanedChunk = "Erste Zeile eines Absatzes mit mehreren Leerzeichen und einem Umbruch vor dem Ende."

        let match = PDFHighlightMatcher.matchChunk(cleanedChunk, in: normalized)
        #expect(match != nil)
        if let match {
            let sliced = nsRaw.substring(with: match.rawRange)
            #expect(sliced.hasPrefix("Erste Zeile"))
            #expect(sliced.hasSuffix("Ende."))
            #expect(sliced.contains("\n"))
            #expect(sliced.contains("\t\t"))
        }
    }

    @Test("Prefers whole-word boundaries and handles hyphenated words inside a chunk")
    func matchesWordWithBoundaryPreferenceAndHyphenation() {
        let rawPage = "Dies ist eine kleine Ent-\nscheidung in einem kurzen Satz."
        let nsRaw = rawPage as NSString
        let normalized = PDFHighlightMatcher.normalize(rawPage)
        let cleanedChunk = "Dies ist eine kleine Entscheidung in einem kurzen Satz."

        guard let chunkMatch = PDFHighlightMatcher.matchChunk(cleanedChunk, in: normalized) else {
            Issue.record("Expected chunk match to succeed")
            return
        }

        // "in" appears inside "eine" and "kleine", and standalone as "in".
        let inRange = PDFHighlightMatcher.matchWord(
            "in",
            expectedStartFraction: 0.25,
            inChunkRange: chunkMatch.normalizedRange,
            normalizedPage: normalized
        )
        #expect(inRange != nil)
        if let inRange {
            #expect(nsRaw.substring(with: inRange) == "in")
            let expectedStandaloneLocation = nsRaw.range(of: " in ").location + 1
            #expect(inRange.location == expectedStandaloneLocation)
        }

        // Hyphenated word inside the chunk maps across the raw hyphen + newline.
        let hyphenRange = PDFHighlightMatcher.matchWord(
            "Entscheidung",
            expectedStartFraction: 0.45,
            inChunkRange: chunkMatch.normalizedRange,
            normalizedPage: normalized
        )
        #expect(hyphenRange != nil)
        if let hyphenRange {
            #expect(nsRaw.substring(with: hyphenRange) == "Ent-\nscheidung")
        }
    }

    @Test("Preserves reading order for repeated chunks via startingAtUTF16Offset")
    func preservesReadingOrderForRepeatedChunks() {
        let rawPage = "Wichtiger Hinweis. Text dazwischen. Wichtiger Hinweis."
        let nsRaw = rawPage as NSString
        let normalized = PDFHighlightMatcher.normalize(rawPage)

        let chunks: [PDFHighlightMatcher.ChunkLookup] = [
            .init(index: 0, pageNumber: 1, text: "Wichtiger Hinweis."),
            .init(index: 1, pageNumber: 1, text: "Text dazwischen."),
            .init(index: 2, pageNumber: 1, text: "Wichtiger Hinweis.")
        ]

        let mapped = PDFHighlightMatcher.mapChunksOnPage(chunks, normalizedPage: normalized)
        #expect(mapped.count == 3)

        if let first = mapped[0], let third = mapped[2] {
            #expect(third.rawRange.location > first.rawRange.location)
            #expect(nsRaw.substring(with: first.rawRange) == "Wichtiger Hinweis.")
            #expect(nsRaw.substring(with: third.rawRange) == "Wichtiger Hinweis.")
        } else {
            Issue.record("Expected both repeated chunks to map")
        }
    }

    @Test("Maps tapped character index to exact chunk and falls back within margin tolerance")
    func findsChunkIndexForCharacterIndex() {
        let rawPage = "Erster Abschnitt. Zweiter Abschnitt."
        let normalized = PDFHighlightMatcher.normalize(rawPage)
        let chunks: [PDFHighlightMatcher.ChunkLookup] = [
            .init(index: 0, pageNumber: 1, text: "Erster Abschnitt."),
            .init(index: 1, pageNumber: 1, text: "Zweiter Abschnitt.")
        ]
        let mapped = PDFHighlightMatcher.mapChunksOnPage(chunks, normalizedPage: normalized)

        // Exact hit inside first and second chunks.
        #expect(PDFHighlightMatcher.findChunkIndex(forCharacterIndex: 3, in: mapped) == 0)
        #expect(PDFHighlightMatcher.findChunkIndex(forCharacterIndex: 22, in: mapped) == 1)

        // Tap just beyond the end of the last chunk (within 120 UTF-16 units) snaps to nearest.
        #expect(PDFHighlightMatcher.findChunkIndex(forCharacterIndex: 60, in: mapped) == 1)

        // Tap far outside tolerance returns nil.
        #expect(PDFHighlightMatcher.findChunkIndex(forCharacterIndex: 500, in: mapped) == nil)
    }

    @Test("Handles multi-byte emoji UTF-16 offsets accurately")
    func handlesUTF16SurrogatePairs() {
        let rawPage = "Intro 😀\nDies ist eine Ent-\nscheidung."
        let nsRaw = rawPage as NSString
        let normalized = PDFHighlightMatcher.normalize(rawPage)

        let match = PDFHighlightMatcher.matchChunk("Entscheidung.", in: normalized)
        #expect(match != nil)
        if let match {
            #expect(nsRaw.substring(with: match.rawRange) == "Ent-\nscheidung.")
        }
    }

    #if os(iOS)
    @Test("Produces valid non-nil PDFSelection on an in-memory PDFPage")
    func createsValidPDFSelectionOnInMemoryPage() throws {
        let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)

        let pdfData = renderer.pdfData { context in
            let bodyAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 16)]
            context.beginPage()
            NSString(string: "Dies ist eine wichtige Ent-\nscheidung für unser lokales Projekt.")
                .draw(in: CGRect(x: 48, y: 120, width: 516, height: 200), withAttributes: bodyAttrs)
        }

        let document = try #require(PDFDocument(data: pdfData))
        let page = try #require(document.page(at: 0))
        let rawText = try #require(page.string)
        let normalized = PDFHighlightMatcher.normalize(rawText)

        let chunkMatch = try #require(
            PDFHighlightMatcher.matchChunk("Dies ist eine wichtige Entscheidung für unser lokales Projekt.", in: normalized)
        )
        let selection = try #require(page.selection(for: chunkMatch.rawRange))
        let selectedText = selection.string ?? ""
        #expect(selectedText.contains("wichtige"))
        #expect(selectedText.contains("Projekt"))

        let wordRange = try #require(
            PDFHighlightMatcher.matchWord(
                "Entscheidung",
                expectedStartFraction: 0.4,
                inChunkRange: chunkMatch.normalizedRange,
                normalizedPage: normalized
            )
        )
        let wordSelection = try #require(page.selection(for: wordRange))
        #expect((wordSelection.string ?? "").contains("Ent"))
    }
    #endif
}
