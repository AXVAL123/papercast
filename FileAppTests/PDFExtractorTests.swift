import CoreGraphics
import Foundation
import PDFKit
import Testing
#if os(iOS)
import UIKit
#endif
@testable import FileApp

@Suite("PDFExtractor Tests")
struct PDFExtractorTests {
    @Test("Rejoins German and English hyphenated words across line breaks")
    func rejoinsHyphenatedWords() {
        let input = """
        Dies ist eine wichtige Ent-
        scheidung für die Zu-
        kunft. Also check the in-
        formation and soft\u{00AD}
        hyphenation and E-
        Mail settings.
        """

        let cleaned = PDFExtractor.cleanExtractedText(input)
        #expect(cleaned.contains("Entscheidung"))
        #expect(cleaned.contains("Zukunft"))
        #expect(cleaned.contains("information"))
        #expect(cleaned.contains("softhyphenation"))
        #expect(cleaned.contains("E-Mail"))
    }

    @Test("Collapses stray line breaks while preserving paragraph boundaries")
    func collapsesStrayLineBreaksAndPreservesParagraphs() {
        let input = "First line of\nparagraph one\t\twith   extra\u{00A0}spaces.\n\nSecond paragraph\ncontinues here."
        let cleaned = PDFExtractor.cleanExtractedText(input)

        let paragraphs = cleaned.components(separatedBy: "\n\n")
        #expect(paragraphs.count == 2)
        #expect(paragraphs[0] == "First line of paragraph one with extra spaces.")
        #expect(paragraphs[1] == "Second paragraph continues here.")
    }

    @Test("Filters out headers, footers, and page numbers via bounding box heuristics")
    func filtersHeadersFootersAndPageNumbers() {
        let pageBounds = CGRect(x: 0, y: 0, width: 600, height: 1000)
        // In PDF coordinates, y=1000 is the top and y=0 is the bottom.
        let blocks: [PDFLineBlock] = [
            PDFLineBlock(text: "Running Header Title", bounds: CGRect(x: 50, y: 940, width: 300, height: 18)), // top 6% -> drop
            PDFLineBlock(text: "12", bounds: CGRect(x: 280, y: 895, width: 30, height: 14)),                  // near top + page number -> drop
            PDFLineBlock(text: "Main body sentence one.", bounds: CGRect(x: 50, y: 780, width: 450, height: 18)), // keep
            PDFLineBlock(text: "Main body sentence two.", bounds: CGRect(x: 50, y: 500, width: 450, height: 18)), // keep
            PDFLineBlock(text: "Seite 12 von 48", bounds: CGRect(x: 240, y: 95, width: 120, height: 14)),     // near bottom + page number -> drop
            PDFLineBlock(text: "Confidential Footer", bounds: CGRect(x: 50, y: 30, width: 200, height: 16))   // bottom 3% -> drop
        ]

        let extractor = PDFExtractor(configuration: .init(headerCropFraction: 0.08, footerCropFraction: 0.08))
        let kept = extractor.filterHeadersFootersAndPageNumbers(blocks: blocks, pageBounds: pageBounds)

        #expect(kept.map(\.text) == ["Main body sentence one.", "Main body sentence two."])
    }

    @Test("Respects custom header and footer crop fraction")
    func respectsCustomCropFraction() {
        let pageBounds = CGRect(x: 0, y: 0, width: 600, height: 1000)
        let blocks: [PDFLineBlock] = [
            PDFLineBlock(text: "Top Margin Line", bounds: CGRect(x: 50, y: 940, width: 200, height: 16)),
            PDFLineBlock(text: "Middle Content", bounds: CGRect(x: 50, y: 500, width: 200, height: 16))
        ]

        let noCrop = PDFExtractor(configuration: .init(headerCropFraction: 0.0, footerCropFraction: 0.0))
        #expect(noCrop.filterHeadersFootersAndPageNumbers(blocks: blocks, pageBounds: pageBounds).count == 2)

        let strictCrop = PDFExtractor(configuration: .init(headerCropFraction: 0.10, footerCropFraction: 0.10))
        #expect(strictCrop.filterHeadersFootersAndPageNumbers(blocks: blocks, pageBounds: pageBounds).map(\.text) == ["Middle Content"])
    }

    @Test("Recognizes English and German page number patterns")
    func recognizesPageNumbers() {
        #expect(PDFExtractor.isLikelyPageNumber("1"))
        #expect(PDFExtractor.isLikelyPageNumber("42"))
        #expect(PDFExtractor.isLikelyPageNumber("- 7 -"))
        #expect(PDFExtractor.isLikelyPageNumber("Page 3 of 10"))
        #expect(PDFExtractor.isLikelyPageNumber("Seite 4 von 20"))
        #expect(PDFExtractor.isLikelyPageNumber("3 / 10"))

        #expect(!PDFExtractor.isLikelyPageNumber("Chapter 3 explains PDFs."))
        #expect(!PDFExtractor.isLikelyPageNumber("2026 was a great year for local AI."))
    }

    @Test("Chunks cleaned text into larger Phonon-friendly chunks without dropping content")
    func chunksTextNaturally() {
        let sentences = [
            "On-device speech synthesis brings fast, private audio narration directly to your iPhone.",
            "Unlike cloud services, your documents never leave the device and require no internet connection.",
            "By splitting chapters into larger chunks, Phonon runs fewer model invocations with better prosody.",
            "German abbreviations like z. B. Dr. Müller bleiben dabei sauber innerhalb desselben Satzes erhalten.",
            "When you lock your screen, AVPlayer keeps playing smoothly over AirPods with full lock screen controls.",
            "You can adjust playback speed or jump back fifteen seconds whenever you want to review an important idea.",
            "Pre-rendering the entire episode into one hardware AAC file guarantees smooth playback with zero CPU load."
        ]
        let text = sentences.joined(separator: " ")

        let extractor = PDFExtractor()
        #expect(extractor.configuration.targetMinChunkCharacters == 380)
        #expect(extractor.configuration.targetMaxChunkCharacters == 500)
        #expect(extractor.configuration.hardMaxChunkCharacters == 520)

        let chunks = extractor.chunkText(text)

        #expect(chunks.count >= 2)
        for chunk in chunks {
            #expect(!chunk.isEmpty)
            #expect(chunk.count <= 520)
        }
        let joined = chunks.joined(separator: " ")
        #expect(joined.contains("z. B. Dr. Müller"))
        #expect(joined.contains("fifteen seconds"))
    }

    @Test("Default chunker packs paragraph into ~380-500 char chunks capped at 520")
    func defaultChunkingRespectsBalancedBounds() {
        let sentences = [
            "First sentence introduces the topic with enough context so prosody flows naturally across clauses.",
            "Second sentence expands on the architecture and explains why fewer model invocations improve speed.",
            "Third sentence highlights that direct hardware AAC writing avoids temporary per-chunk files.",
            "Fourth sentence completes the first long window comfortably below the Phonon context limit.",
            "Fifth sentence begins the second chunk cleanly with clear sentence boundaries preserved.",
            "Sixth sentence concludes the paragraph so every word is retained without truncation."
        ]
        let chunks = PDFExtractor().chunkText(sentences.joined(separator: " "))

        #expect(chunks.count == 2)
        #expect(chunks[0].count <= 520)
        #expect(chunks[1].count <= 520)
    }

    @Test("Merges fragmented runs on the same baseline and keeps 1.5x spaced lines in one paragraph")
    func mergesSameLineRunsAndSpacedParagraphLines() {
        let blocks: [PDFLineBlock] = [
            PDFLineBlock(text: "Dies ist", bounds: CGRect(x: 50, y: 700, width: 60, height: 12)),
            PDFLineBlock(text: "ein Satz", bounds: CGRect(x: 115, y: 700, width: 60, height: 12)),
            PDFLineBlock(text: "mit Zeilenabstand.", bounds: CGRect(x: 50, y: 678, width: 120, height: 12)), // gap = 10pt (< 1.15 * 12)
            PDFLineBlock(text: "Neuer Absatz.", bounds: CGRect(x: 50, y: 640, width: 100, height: 12)) // gap = 26pt (> 1.15 * 12)
        ]

        let assembled = PDFExtractor().assembleParagraphs(from: blocks)
        let cleaned = PDFExtractor.cleanExtractedText(assembled)
        let paragraphs = cleaned.components(separatedBy: "\n\n")

        #expect(paragraphs.count == 2)
        #expect(paragraphs[0] == "Dies ist ein Satz mit Zeilenabstand.")
        #expect(paragraphs[1] == "Neuer Absatz.")
    }

    @Test("Keeps German and English abbreviations and ordinals intact without splitting sentences")
    func handlesGermanAndEnglishAbbreviationsAndOrdinals() {
        let sample = "1. Einleitung: Vgl. z.B. Art. 1 Abs. 2 Nr. 3 Rn. 14 S. 5 f. bzw. ff. Prof. Dr. Müller u.a. (etc., e.g., i.e., vs. BGH). Am 2. Tag folgt ein klarer Abschluss."
        let sentences = PDFExtractor.splitIntoSentences(sample)

        #expect(sentences.count == 2)
        #expect(sentences[0].contains("z.B. Art. 1 Abs. 2 Nr. 3 Rn. 14 S. 5 f. bzw. ff."))
        #expect(sentences[0].contains("Prof. Dr. Müller u.a."))
        #expect(sentences[1].contains("Am 2. Tag folgt"))
    }

    @Test("Realistic 9-page ~25,000-char German/English text produces 50-90 chunks, never 1,000+")
    func realisticNinePageDocumentChunksCompactly() {
        let pageTemplate = """
        1. Einführung und rechtlicher Hintergrund
        Die Ent-
        scheidung über den Einsatz lokaler Sprachmodelle erfordert eine sorgfältige Ab-
        wägung, vgl. z. B. Art. 1 Abs. 2 Nr. 3 Rn. 14 S. 5 f. bzw. ff. sowie die Hinweise von Prof. Dr. Weber u.a.
        In der Praxis zeigt sich, dass kurze Absätze und zahlreiche Abkürzungen (z.B., etc., e.g., i.e., vs. cloud)
        häufig zu unnötig vielen Mini-Segmenten führen, wenn der Text nicht sauber bereinigt und zusammengefasst wird.

        • • •

        2. Technische Umsetzung auf dem Gerät
        By combining consecutive sentences and short paragraphs into balanced chunks of roughly 380 to 500 characters,
        on-device synthesis runs dramatically faster with more natural prosody.

        Seite 1 von 9

        In modern document pipelines, hyphenated words like pro-
        cessing and multi-line layouts must be normalized before tokenization begins.
        Die 2. Regel lautet: Einzelne Zeilenumbrüche innerhalb eines Absatzes werden durch Leerzeichen ersetzt,
        während echte Gedankenabschnitte nur bei ausreichender Blocklänge getrennt werden.

        —

        3. Zusammenfassung und Ausblick
        Gemäß Abs. 4 Nr. 1 S. 2 ff. gilt dies sowohl für deutsche als auch für englische Fachtexte.
        For example, e.g. legal briefs, technical papers, and lecture notes often exceed twenty-five thousand characters
        across nine pages without losing clarity when packed greedily below 520 characters per chunk.
        Dies senkt die Anzahl der Modellaufrufe massiv, schont den Akku und verkürzt die Wartezeit erheblich.

        4. Messergebnisse und Qualitätskontrolle
        Vgl. hierzu die Versuchsreihen Nr. 7, Nr. 8 bzw. Nr. 9 (u.a. mit Dr. Klein und Prof. Lang).
        Each chunk stays comfortably below the model frame limit, ensuring reliable completion even for dense legal citations.
        Die Wort-Timing-Zuordnung bleibt exakt, weil jede einzelne Datei sequenziell und ohne Neu-Kodierung geschrieben wird.
        Darüber hinaus sorgen automatische Hintergrund-Fortsetzung und lokale Benachrichtigungen für ein zuverlässiges Erlebnis.

        5. Abschlussbemerkung
        Abschließend lässt sich festhalten, dass z. B. neun Seiten Fließtext mit etwa dreitausend Zeichen pro Seite
        in rund sechs bis neun kompakte Abschnitte je Seite aufgeteilt werden.
        Thus the full nine-page document compiles into roughly sixty chunks instead of over one thousand fragments.
        """

        // Build 9 pages (~25,000 characters total).
        var totalChars = 0
        var totalChunks: [String] = []
        let extractor = PDFExtractor()

        for page in 1...9 {
            let pageText = pageTemplate.replacingOccurrences(of: "Seite 1 von 9", with: "Seite \(page) von 9")
            let cleaned = PDFExtractor.cleanExtractedText(pageText)
            totalChars += cleaned.count
            totalChunks.append(contentsOf: extractor.chunkText(cleaned))
        }

        #expect(totalChars >= 20_000 && totalChars <= 30_000)
        #expect(totalChunks.count >= 50 && totalChunks.count <= 90)
        #expect(totalChunks.count < 120)

        for chunk in totalChunks {
            #expect(!chunk.isEmpty)
            #expect(chunk.count <= 520)
            #expect(!chunk.contains("• • •"))
            #expect(!chunk.contains("Ent-\nscheidung"))
        }

        let combined = totalChunks.joined(separator: " ")
        #expect(combined.contains("Entscheidung"))
        #expect(combined.contains("processing"))
        #expect(combined.contains("z. B. Art. 1 Abs. 2 Nr. 3 Rn. 14 S. 5 f. bzw. ff."))
        #expect(!combined.contains("Seite 3 von 9"))
    }

    @Test("EpisodeTimeline encodes and decodes exact frame timings")
    func episodeTimelineCodableRoundTrip() throws {
        let docID = UUID()
        let timeline = EpisodeTimeline(
            documentID: docID,
            sampleRate: 24_000,
            totalFrames: 120_000,
            audioSegments: ["episode.m4a"],
            chunks: [
                ChunkRecord(index: 0, pageNumber: 1, text: "First.", startTime: 0, duration: 2.5, isRendered: true),
                ChunkRecord(index: 1, pageNumber: 1, text: "Second.", startTime: 2.5, duration: 2.5, isRendered: true)
            ]
        )

        let data = try JSONEncoder().encode(timeline)
        let decoded = try JSONDecoder().decode(EpisodeTimeline.self, from: data)

        #expect(decoded.documentID == docID)
        #expect(decoded.sampleRate == 24_000)
        #expect(decoded.totalFrames == 120_000)
        #expect(decoded.totalDuration == 5.0)
        #expect(decoded.renderedChunkCount == 2)
        #expect(decoded.audioSegments == ["episode.m4a"])
    }

    @Test("WordTimingModel assigns monotonic spans and punctuation pause weights")
    func wordTimingModelComputesWeightedSpans() {
        let text = "Hallo, Welt! Dies ist ein kurzer Test."
        let spans = WordTimingModel.computeSpans(for: text)

        #expect(spans.count == 7)
        #expect(spans.first?.startFraction == 0.0)
        #expect(spans.last?.endFraction == 1.0)

        // Ensure strictly monotonic non-overlapping fractions.
        for i in 1..<spans.count {
            #expect(spans[i].startFraction >= spans[i - 1].startFraction)
            #expect(spans[i].endFraction >= spans[i].startFraction)
        }

        // "Welt!" has a sentence-ending pause bonus so it outweighs "kurzer" (6 letters, no punctuation).
        let welt = spans.first { $0.text == "Welt!" }
        let kurzer = spans.first { $0.text == "kurzer" }
        #expect(welt != nil && kurzer != nil)
        if let welt, let kurzer {
            #expect(welt.weight > kurzer.weight)
        }

        #expect(WordTimingModel.activeSpanIndex(in: spans, at: 0.0) == 0)
        #expect(WordTimingModel.activeSpanIndex(in: spans, at: 1.0) == spans.count - 1)
    }

    @Test("Detects supported languages automatically and maps system locale fallbacks")
    func detectsLanguages() {
        let german = "Die Entscheidung über das nächste Projekt wird heute gemeinsam im Team getroffen und anschließend dokumentiert."
        let english = "The decision about the upcoming project will be finalized by the engineering team later this afternoon."
        let french = "La décision concernant le prochain projet sera finalisée aujourd'hui par toute l'équipe de développement."
        let spanish = "La decisión sobre el próximo proyecto será finalizada hoy por todo el equipo de ingeniería."
        let portuguese = "A decisão sobre o próximo projeto será concluída hoje por toda a equipe de engenharia."

        #expect(PDFExtractor.detectLanguage(in: german) == "de")
        #expect(PDFExtractor.detectLanguage(in: english) == "en")
        #expect(PDFExtractor.detectLanguage(in: french) == "fr")
        #expect(PDFExtractor.detectLanguage(in: spanish) == "es")
        #expect(PDFExtractor.detectLanguage(in: portuguese) == "pt")

        #expect(PDFExtractor.preferredSystemTTSLanguageCode(locale: Locale(identifier: "de_DE")) == "de")
        #expect(PDFExtractor.preferredSystemTTSLanguageCode(locale: Locale(identifier: "en_US")) == "en")
        #expect(PDFExtractor.preferredSystemTTSLanguageCode(locale: Locale(identifier: "fr_FR")) == "fr")
        #expect(PDFExtractor.preferredSystemTTSLanguageCode(locale: Locale(identifier: "es_ES")) == "es")
        #expect(PDFExtractor.preferredSystemTTSLanguageCode(locale: Locale(identifier: "pt_BR")) == "pt")
        #expect(PDFExtractor.preferredSystemTTSLanguageCode(locale: Locale(identifier: "ja_JP")) == "en")

        #expect(PDFExtractor.detectLanguage(in: "   ", fallback: "de") == "de")
        #expect(PDFExtractor.detectLanguage(in: "12345", fallback: "fr") == "fr")
    }

    @Test("AppSettings safely ignores legacy engine and language UserDefaults keys")
    @MainActor
    func appSettingsIgnoresLegacyKeys() {
        let suiteName = "FileAppTests.LegacySettings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        defaults.set("system", forKey: "settings.selectedEngine")
        defaults.set("de", forKey: "settings.languageOverride")
        defaults.set("com.apple.voice.compact.en-US.Samantha", forKey: "settings.systemVoiceIdentifier")
        defaults.set("legacy-voice", forKey: "settings.phononVoiceName")
        defaults.set(0.12, forKey: "settings.headerFooterCropPercent")

        let settings = AppSettings(defaults: defaults)
        #expect(settings.headerFooterCropPercent == 0.12)
        #expect(settings.playbackRate == 1.0)
    }

    @Test("Missing Phonon model errors provide clear user-facing copy without system fallback instructions")
    func phononMissingErrorsAreUserFriendly() {
        let missingModel = TTSEngineError.neuralModelNotInstalled("No bundle.json").localizedDescription
        let missingPackage = TTSEngineError.neuralPackageUnavailable.localizedDescription

        #expect(!missingModel.isEmpty)
        #expect(!missingModel.contains("bundle.json"))
        #expect(!missingModel.localizedCaseInsensitiveContains("system voice"))
        #expect(!missingPackage.localizedCaseInsensitiveContains("system voice"))
        #expect(!missingPackage.localizedCaseInsensitiveContains("Xcode"))
    }

    #if os(iOS)
    @Test("Extracts multi-page in-memory PDF stripping headers and footers")
    func extractsInMemoryPDF() throws {
        let pageRect = CGRect(x: 0, y: 0, width: 612, height: 792)
        let renderer = UIGraphicsPDFRenderer(bounds: pageRect)

        let pdfData = renderer.pdfData { context in
            let headerAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 10)]
            let bodyAttrs: [NSAttributedString.Key: Any] = [.font: UIFont.systemFont(ofSize: 14)]

            // Page 1
            context.beginPage()
            NSString(string: "RUNNING HEADER PAGE ONE").draw(at: CGPoint(x: 48, y: 20), withAttributes: headerAttrs)
            NSString(string: "Dies ist eine wichtige Ent-\nscheidung für unser Team. Sie verbessert die Qualität spürbar.")
                .draw(in: CGRect(x: 48, y: 120, width: 516, height: 200), withAttributes: bodyAttrs)
            NSString(string: "Seite 1 von 2").draw(at: CGPoint(x: 260, y: 760), withAttributes: headerAttrs)

            // Page 2
            context.beginPage()
            NSString(string: "RUNNING HEADER PAGE TWO").draw(at: CGPoint(x: 48, y: 20), withAttributes: headerAttrs)
            NSString(string: "Auf der zweiten Seite folgen weitere Details zur lokalen Verarbeitung ohne Cloud.")
                .draw(in: CGRect(x: 48, y: 120, width: 516, height: 200), withAttributes: bodyAttrs)
            NSString(string: "2").draw(at: CGPoint(x: 300, y: 760), withAttributes: headerAttrs)
        }

        let document = try #require(PDFDocument(data: pdfData))
        let extractor = PDFExtractor(configuration: .init(headerCropFraction: 0.08, footerCropFraction: 0.08))
        let result = try extractor.extract(from: document, fallbackTitle: "Test Podcast")

        #expect(result.pageCount == 2)
        #expect(result.detectedLanguageCode == "de")
        #expect(result.chunks.count >= 2)

        let combined = result.chunks.map(\.text).joined(separator: "\n")
        #expect(!combined.contains("RUNNING HEADER"))
        #expect(!combined.contains("Seite 1 von 2"))
        #expect(combined.contains("Entscheidung"))
        #expect(combined.contains("zweiten Seite"))
    }
    #endif
}
