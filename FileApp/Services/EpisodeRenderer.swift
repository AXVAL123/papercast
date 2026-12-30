import AVFoundation
import Foundation
import Observation
import SwiftData
#if os(iOS)
import UIKit
#endif

/// Writes mono Float32 PCM samples directly into a single hardware AAC-encoded `.m4a` file.
/// Tracks exact cumulative frame counts so chunk timings never need `AVURLAsset` duration probing.
actor EpisodeAudioWriter {
    private var audioFile: AVAudioFile?
    private var sampleRate: Double = 24_000
    private var segmentFrames: Int64 = 0
    private var outputURL: URL?

    func open(url: URL, sampleRate: Double) throws {
        close()
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path()) {
            try FileManager.default.removeItem(at: url)
        }

        let settings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: 1,
            AVEncoderBitRateKey: 64_000,
            AVEncoderAudioQualityKey: AVAudioQuality.high.rawValue
        ]

        let file = try AVAudioFile(
            forWriting: url,
            settings: settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        self.audioFile = file
        self.sampleRate = sampleRate
        self.segmentFrames = 0
        self.outputURL = url
    }

    /// Appends mono Float32 PCM samples, returning the exact written frame count at the writer's sample rate.
    func append(samples: [Float], sampleRate incomingRate: Double) throws -> (framesWritten: Int64, sampleRate: Double) {
        guard let audioFile, !samples.isEmpty else {
            throw TTSEngineError.audioWriteFailed("Audio writer is not open or received empty samples.")
        }

        guard let sourceFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: incomingRate,
            channels: 1,
            interleaved: false
        ) else {
            throw TTSEngineError.audioWriteFailed("Could not create PCM format for sample rate \(incomingRate).")
        }

        let totalCount = samples.count
        let chunkStep = 65_536
        var offset = 0
        var totalWritten: Int64 = 0

        let needsResample = abs(incomingRate - self.sampleRate) > 1.0
        let converter: AVAudioConverter?
        if needsResample {
            converter = AVAudioConverter(from: sourceFormat, to: audioFile.processingFormat)
        } else {
            converter = nil
        }

        while offset < totalCount {
            let count = min(chunkStep, totalCount - offset)
            guard let pcmBuffer = AVAudioPCMBuffer(
                pcmFormat: sourceFormat,
                frameCapacity: AVAudioFrameCount(count)
            ) else {
                throw TTSEngineError.audioWriteFailed("Could not allocate PCM write buffer.")
            }
            pcmBuffer.frameLength = AVAudioFrameCount(count)

            if let dst = pcmBuffer.floatChannelData?[0] {
                samples.withUnsafeBufferPointer { src in
                    if let base = src.baseAddress {
                        dst.update(from: base.advanced(by: offset), count: count)
                    }
                }
            }

            if let converter {
                let ratio = self.sampleRate / incomingRate
                let estimatedCapacity = AVAudioFrameCount((Double(count) * ratio).rounded(.up)) + 64
                guard let converted = AVAudioPCMBuffer(
                    pcmFormat: audioFile.processingFormat,
                    frameCapacity: estimatedCapacity
                ) else {
                    throw TTSEngineError.audioWriteFailed("Could not allocate resampled PCM buffer.")
                }

                let state = ConverterInputBox(buffer: pcmBuffer)
                var conversionError: NSError?
                converter.convert(to: converted, error: &conversionError) { _, outStatus in
                    if let next = state.take() {
                        outStatus.pointee = .haveData
                        return next
                    }
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if let conversionError {
                    throw TTSEngineError.audioWriteFailed(conversionError.localizedDescription)
                }
                if converted.frameLength > 0 {
                    try audioFile.write(from: converted)
                    totalWritten += Int64(converted.frameLength)
                }
            } else {
                try audioFile.write(from: pcmBuffer)
                totalWritten += Int64(count)
            }

            offset += count
        }

        segmentFrames += totalWritten
        return (totalWritten, self.sampleRate)
    }

    func close() {
        audioFile = nil
        outputURL = nil
    }

    /// Stream-copy passthrough concatenation used ONLY when a render resumed across multiple AAC segments.
    /// Does NOT re-encode audio (completes in milliseconds).
    static func passthroughConcatenate(
        documentID: UUID,
        segmentFilenames: [String],
        title: String,
        author: String
    ) async throws -> String {
        guard let first = segmentFilenames.first else {
            throw TTSEngineError.audioWriteFailed("No audio segments to finalize.")
        }

        let finalFilename = "episode.m4a"
        let finalURL = AppFileStore.audioURL(for: documentID)

        // Single uninterrupted segment: already in place at `episode.m4a` (zero merge work!).
        if segmentFilenames.count == 1 {
            if first != finalFilename {
                let sourceURL = AppFileStore.segmentURL(for: documentID, filename: first)
                if FileManager.default.fileExists(atPath: finalURL.path()) {
                    try FileManager.default.removeItem(at: finalURL)
                }
                try FileManager.default.moveItem(at: sourceURL, to: finalURL)
            }
            return AppFileStore.relativeAudioPath(for: documentID)
        }

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(
            withMediaType: .audio,
            preferredTrackID: kCMPersistentTrackID_Invalid
        ) else {
            throw TTSEngineError.audioWriteFailed("Could not create passthrough composition track.")
        }

        var cursor = CMTime.zero
        for name in segmentFilenames {
            try Task.checkCancellation()
            let segURL = AppFileStore.segmentURL(for: documentID, filename: name)
            guard FileManager.default.fileExists(atPath: segURL.path()) else { continue }
            let asset = AVURLAsset(url: segURL)
            let duration = try await asset.load(.duration)
            guard duration.isValid, !duration.isIndefinite, duration.seconds > 0 else { continue }
            let tracks = try await asset.loadTracks(withMediaType: .audio)
            guard let srcTrack = tracks.first else { continue }
            try track.insertTimeRange(CMTimeRange(start: .zero, duration: duration), of: srcTrack, at: cursor)
            cursor = CMTimeAdd(cursor, duration)
        }

        let tempMergedURL = AppFileStore.segmentURL(for: documentID, filename: "episode.merging.m4a")
        let fm = FileManager.default
        if fm.fileExists(atPath: tempMergedURL.path()) {
            try fm.removeItem(at: tempMergedURL)
        }

        guard let exportSession = AVAssetExportSession(
            asset: composition,
            presetName: AVAssetExportPresetPassthrough
        ) else {
            throw TTSEngineError.audioWriteFailed("Could not initialize passthrough export session.")
        }

        var metadata: [AVMetadataItem] = []
        let titleItem = AVMutableMetadataItem()
        titleItem.identifier = .commonIdentifierTitle
        titleItem.value = title as NSString
        metadata.append(titleItem)
        if !author.isEmpty {
            let artistItem = AVMutableMetadataItem()
            artistItem.identifier = .commonIdentifierArtist
            artistItem.value = author as NSString
            metadata.append(artistItem)
        }
        exportSession.metadata = metadata

        try await exportSession.export(to: tempMergedURL, as: .m4a)

        if fm.fileExists(atPath: finalURL.path()) {
            try fm.removeItem(at: finalURL)
        }
        try fm.moveItem(at: tempMergedURL, to: finalURL)

        for name in segmentFilenames where name != finalFilename {
            let segURL = AppFileStore.segmentURL(for: documentID, filename: name)
            try? fm.removeItem(at: segURL)
        }

        return AppFileStore.relativeAudioPath(for: documentID)
    }
}

nonisolated private final class ConverterInputBox: @unchecked Sendable {
    private var buffer: AVAudioPCMBuffer?
    init(buffer: AVAudioPCMBuffer) { self.buffer = buffer }
    func take() -> AVAudioPCMBuffer? {
        defer { buffer = nil }
        return buffer
    }
}

/// Optional zero-amplitude audio keep-alive so background rendering can continue briefly
/// when the screen locks, mixed cleanly with `.mixWithOthers` so other apps aren't interrupted.
@MainActor
private final class SilentBackgroundKeepAlive {
    private var engine: AVAudioEngine?
    private var playerNode: AVAudioPlayerNode?
    private var isRunning = false

    func startIfNeeded(skipBecausePlaybackActive: Bool) {
        #if os(iOS)
        guard !isRunning, !skipBecausePlaybackActive else { return }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [.mixWithOthers])
            try session.setActive(true)

            let audioEngine = AVAudioEngine()
            let node = AVAudioPlayerNode()
            guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 24_000, channels: 1, interleaved: false),
                  let silence = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 24_000) else {
                return
            }
            silence.frameLength = 24_000 // Zero-initialized buffer = pure silence.

            audioEngine.attach(node)
            audioEngine.connect(node, to: audioEngine.mainMixerNode, format: format)
            try audioEngine.start()
            node.scheduleBuffer(silence, at: nil, options: [.loops], completionHandler: nil)
            node.play()

            self.engine = audioEngine
            self.playerNode = node
            self.isRunning = true
        } catch {
            #if DEBUG
            print("[EpisodeRenderer] Silent keep-alive failed to start: \(error.localizedDescription)")
            #endif
            stop()
        }
        #endif
    }

    func stop() {
        #if os(iOS)
        playerNode?.stop()
        engine?.stop()
        playerNode = nil
        engine = nil
        isRunning = false
        #endif
    }
}

@Observable
@MainActor
final class EpisodeRenderer {
    /// Currently rendering document ID (nil when idle).
    private(set) var activeDocumentID: UUID?
    /// Batched UI progress updated at most ~4 Hz (every 0.25s).
    private(set) var renderedChunkCount: Int = 0
    private(set) var totalChunkCount: Int = 0
    private(set) var currentChunkProgress: Double = 0
    private(set) var estimatedSecondsRemaining: TimeInterval?
    private(set) var statusMessage: String?

    /// Invoked once an episode finishes full pre-rendering (`renderStatus == .completed`).
    var onEpisodeCompleted: ((UUID) -> Void)?
    /// Returns true if `PodcastAudioPlayer` is actively playing audio right now.
    var isPlaybackActiveProvider: (() -> Bool)?

    /// Single warm Phonon engine instance reused across the entire render job and across episodes.
    @ObservationIgnored private let phononEngine = PhononTTSEngine()
    @ObservationIgnored private let audioWriter = EpisodeAudioWriter()
    @ObservationIgnored private let keepAlive = SilentBackgroundKeepAlive()

    @ObservationIgnored private var renderTask: Task<Void, Never>?
    @ObservationIgnored private var autoResumeDocumentID: UUID?
    @ObservationIgnored private var deletedDocumentIDs: Set<UUID> = []
    @ObservationIgnored private var isAppInBackground = false
    @ObservationIgnored private var lastUIUpdateUptime: TimeInterval = 0

    #if os(iOS)
    @ObservationIgnored private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid
    #endif

    /// Minimum interval between UI progress publishes (~4 Hz).
    private static let uiProgressBatchInterval: TimeInterval = 0.25

    init() {}

    func isRendering(documentID: UUID) -> Bool {
        activeDocumentID == documentID && renderTask != nil
    }

    func progressFraction(for document: AudioDocument) -> Double {
        let total = isRendering(documentID: document.id) ? totalChunkCount : document.totalChunkCount
        let rendered = isRendering(documentID: document.id) ? renderedChunkCount : document.renderedChunkCount
        guard total > 0 else { return document.renderStatus == .completed ? 1.0 : 0.0 }
        let partial = isRendering(documentID: document.id) ? currentChunkProgress : 0
        return min(1.0, max(0.0, (Double(rendered) + partial) / Double(total)))
    }

    func updateScenePhase(isBackground: Bool, modelContext: ModelContext, settings: AppSettings) {
        isAppInBackground = isBackground
        if isBackground {
            if renderTask != nil {
                // Ensure both silent audio keep-alive and UIBackgroundTask are active when leaving foreground.
                setRenderPowerManagement(active: true)
            }
            return
        }
        if let resumeID = autoResumeDocumentID, renderTask == nil {
            autoResumeDocumentID = nil
            let descriptor = FetchDescriptor<AudioDocument>(predicate: #Predicate { $0.id == resumeID })
            if let doc = try? modelContext.fetch(descriptor).first, doc.renderStatus != .completed {
                startRendering(document: doc, modelContext: modelContext, settings: settings)
            }
        }
    }

    /// Imports a PDF into `Documents/Episodes/<id>/source.pdf` and immediately starts full pre-rendering.
    @discardableResult
    func importAndRender(
        from sourceURL: URL,
        modelContext: ModelContext,
        settings: AppSettings
    ) async throws -> AudioDocument {
        let documentID = UUID()
        let relativePDFPath = try await AppFileStore.shared.importPDF(from: sourceURL, documentID: documentID)
        let fallbackTitle = sourceURL.deletingPathExtension().lastPathComponent
        let document = AudioDocument(
            id: documentID,
            title: fallbackTitle.isEmpty ? String(localized: "Untitled Document") : fallbackTitle,
            pdfFilePath: relativePDFPath,
            chunksFilePath: AppFileStore.relativeChunksPath(for: documentID),
            languageCode: PDFExtractor.preferredSystemTTSLanguageCode(),
            renderStatus: .pending
        )

        modelContext.insert(document)
        try modelContext.save()

        startRendering(document: document, modelContext: modelContext, settings: settings)
        return document
    }

    /// Starts or resumes serial, single-file hardware AAC rendering strictly off `@MainActor`.
    func startRendering(
        document: AudioDocument,
        modelContext: ModelContext,
        settings: AppSettings
    ) {
        guard document.renderStatus != .completed else { return }

        // If another document is actively rendering, pause it gracefully first.
        if let activeID = activeDocumentID, activeID != document.id {
            cancelActiveTask()
            let descriptor = FetchDescriptor<AudioDocument>(predicate: #Predicate { $0.id == activeID })
            if let previous = try? modelContext.fetch(descriptor).first, previous.renderStatus.isActive {
                previous.renderStatus = .paused
                try? modelContext.save()
            }
        } else if activeDocumentID == document.id, renderTask != nil {
            return
        }

        // Fail fast with a clear localized error if the Phonon package or bundled `Models` folder is missing.
        let modelStatus = PhononTTSEngine.inspectStatus()
        guard modelStatus.isModuleLinked else {
            document.renderStatus = .failed
            document.lastErrorMessage = TTSEngineError.neuralPackageUnavailable.localizedDescription
            try? modelContext.save()
            return
        }
        guard modelStatus.isModelInstalled else {
            document.renderStatus = .failed
            document.lastErrorMessage = TTSEngineError.neuralModelNotInstalled(modelStatus.detailMessage).localizedDescription
            try? modelContext.save()
            return
        }

        let docID = document.id
        let headerFooterCrop = settings.headerFooterCropPercent

        activeDocumentID = docID
        autoResumeDocumentID = nil
        renderedChunkCount = document.renderedChunkCount
        totalChunkCount = document.totalChunkCount
        currentChunkProgress = 0
        estimatedSecondsRemaining = nil
        lastUIUpdateUptime = 0
        document.lastErrorMessage = nil
        document.engineUsedRaw = TTSEngineKind.phonon.rawValue

        NotificationManager.shared.requestAuthorizationIfNeededInBackground()
        setRenderPowerManagement(active: true)

        renderTask = Task { @MainActor [weak self] in
            guard let self else { return }
            let writer = self.audioWriter
            let engine = self.phononEngine

            var timeline: EpisodeTimeline?
            var didPauseForBackground = false

            defer {
                Task { await writer.close() }
                self.deletedDocumentIDs.remove(docID)
                if self.activeDocumentID == docID {
                    self.setRenderPowerManagement(active: false)
                    self.renderTask = nil
                    self.activeDocumentID = nil
                    self.currentChunkProgress = 0
                    self.estimatedSecondsRemaining = nil
                    if !didPauseForBackground {
                        self.statusMessage = nil
                    }
                }
            }

            do {
                // Step 1: Load existing `chunks.json` OR extract PDF text once off @MainActor at .utility QoS.
                var loadedTimeline = await AppFileStore.shared.loadTimeline(documentID: docID)
                if loadedTimeline == nil || loadedTimeline?.chunks.isEmpty == true {
                    document.renderStatus = .extracting
                    self.statusMessage = String(localized: "Analyzing PDF…")
                    try? modelContext.save()

                    let pdfURL = AppFileStore.url(forRelativePath: document.pdfFilePath)
                    let fallbackTitle = document.title
                    let config = PDFExtractor.Configuration(
                        headerCropFraction: headerFooterCrop,
                        footerCropFraction: headerFooterCrop
                    )

                    let extraction = try await Self.runDetachedUtility {
                        let extractor = PDFExtractor(configuration: config)
                        return try extractor.extract(
                            from: pdfURL,
                            fallbackTitle: fallbackTitle
                        )
                    }

                    try Task.checkCancellation()

                    let records = extraction.chunks.map {
                        ChunkRecord(index: $0.index, pageNumber: $0.pageNumber, text: $0.text)
                    }
                    let freshTimeline = EpisodeTimeline(
                        documentID: docID,
                        sampleRate: 24_000,
                        totalFrames: 0,
                        audioSegments: [],
                        chunks: records
                    )
                    try await AppFileStore.shared.saveTimeline(freshTimeline, documentID: docID)
                    loadedTimeline = freshTimeline

                    document.title = extraction.title
                    document.author = extraction.author
                    document.pageCount = extraction.pageCount
                    document.languageCode = extraction.detectedLanguageCode
                    document.chunksFilePath = AppFileStore.relativeChunksPath(for: docID)
                    document.totalChunkCount = records.count
                    document.renderedChunkCount = 0
                    document.renderStatus = .rendering
                    try? modelContext.save()
                } else {
                    document.renderStatus = .rendering
                    try? modelContext.save()
                }

                guard var currentTimeline = loadedTimeline else {
                    throw PDFExtractorError.noReadableText
                }
                timeline = currentTimeline

                let total = currentTimeline.chunks.count
                var completedCount = currentTimeline.renderedChunkCount

                // Validate segment files exist on disk before resuming.
                let validSegments = currentTimeline.audioSegments.filter {
                    FileManager.default.fileExists(atPath: AppFileStore.segmentURL(for: docID, filename: $0).path())
                }
                if validSegments.count != currentTimeline.audioSegments.count || (completedCount > 0 && validSegments.isEmpty) {
                    // Restart cleanly if audio file was externally deleted.
                    currentTimeline.audioSegments = []
                    currentTimeline.totalFrames = 0
                    for i in currentTimeline.chunks.indices {
                        currentTimeline.chunks[i].isRendered = false
                        currentTimeline.chunks[i].startTime = 0
                        currentTimeline.chunks[i].duration = 0
                    }
                    completedCount = 0
                } else {
                    currentTimeline.audioSegments = validSegments
                }
                timeline = currentTimeline

                self.publishProgress(
                    rendered: completedCount,
                    total: total,
                    chunkProgress: 0,
                    eta: nil,
                    message: String(localized: "Generating audio…"),
                    force: true
                )

                // Find remaining chunks in sequential order.
                let pendingIndices = currentTimeline.chunks.indices.filter { !currentTimeline.chunks[$0].isRendered }

                if !pendingIndices.isEmpty {
                    let segmentFilename = currentTimeline.audioSegments.isEmpty
                        ? "episode.m4a"
                        : "episode.part\(currentTimeline.audioSegments.count).m4a"
                    let segmentURL = AppFileStore.segmentURL(for: docID, filename: segmentFilename)
                    var writerIsOpen = false
                    var rollingSecondsPerChunk: Double?
                    let docLanguage = document.languageCode

                    for (step, arrayIndex) in pendingIndices.enumerated() {
                        try Task.checkCancellation()

                        let chunk = currentTimeline.chunks[arrayIndex]
                        let chunkStartUptime = ProcessInfo.processInfo.systemUptime

                        let completedSnapshot = completedCount
                        let progressCallback: @Sendable (Double) -> Void = { [weak self] progress in
                            Task { @MainActor [weak self] in
                                guard let self else { return }
                                self.publishProgress(
                                    rendered: completedSnapshot,
                                    total: total,
                                    chunkProgress: progress,
                                    eta: self.estimatedSecondsRemaining,
                                    message: String(localized: "Section \(completedSnapshot + 1) of \(total)"),
                                    force: false
                                )
                            }
                        }

                        let request = TTSPCMRequest(
                            text: chunk.text,
                            languageCode: docLanguage,
                            voiceIdentifier: nil
                        )

                        // Synthesize directly to mono Float32 PCM at .utility QoS (single warm Phonon instance!).
                        let pcmResult: TTSPCMResult
                        do {
                            pcmResult = try await Self.runDetachedUtility {
                                try await engine.synthesizePCM(request, onProgress: progressCallback)
                            }
                        } catch {
                            // Gracefully pause on Core ML / Metal background restriction and auto-resume on foreground.
                            if Self.isBackgroundExecutionError(error, isAppInBackground: self.isAppInBackground) {
                                await writer.close()
                                timeline = currentTimeline
                                try? await AppFileStore.shared.saveTimeline(currentTimeline, documentID: docID)

                                document.renderedChunkCount = currentTimeline.renderedChunkCount
                                document.totalChunkCount = total
                                document.totalDuration = currentTimeline.totalDuration
                                document.renderStatus = .paused
                                document.lastErrorMessage = nil
                                try? modelContext.save()

                                self.autoResumeDocumentID = docID
                                didPauseForBackground = true
                                self.statusMessage = String(localized: "Paused in background — resumes when reopened")
                                NotificationManager.shared.scheduleRenderPausedNotification(
                                    documentID: docID,
                                    title: document.title
                                )
                                return
                            }
                            throw error
                        }

                        try Task.checkCancellation()

                        // Open hardware AAC AVAudioFile on the first chunk using the engine's exact sample rate.
                        if !writerIsOpen {
                            let targetRate = currentTimeline.totalFrames > 0 ? currentTimeline.sampleRate : pcmResult.sampleRate
                            try await writer.open(url: segmentURL, sampleRate: targetRate)
                            if currentTimeline.totalFrames == 0 {
                                currentTimeline.sampleRate = targetRate
                            }
                            writerIsOpen = true
                            currentTimeline.audioSegments.append(segmentFilename)
                        }

                        // Write PCM samples directly into the single hardware AAC file & compute exact timing from frame count.
                        let writeInfo = try await writer.append(samples: pcmResult.samples, sampleRate: pcmResult.sampleRate)
                        let exactStartTime = currentTimeline.totalFrames > 0
                            ? Double(currentTimeline.totalFrames) / writeInfo.sampleRate
                            : 0
                        let exactDuration = Double(writeInfo.framesWritten) / writeInfo.sampleRate

                        currentTimeline.totalFrames += writeInfo.framesWritten
                        currentTimeline.sampleRate = writeInfo.sampleRate
                        currentTimeline.chunks[arrayIndex].startTime = exactStartTime
                        currentTimeline.chunks[arrayIndex].duration = exactDuration
                        currentTimeline.chunks[arrayIndex].isRendered = true
                        completedCount += 1
                        timeline = currentTimeline

                        // Rolling ETA estimation based on actual chunk render times.
                        let elapsed = max(0.05, ProcessInfo.processInfo.systemUptime - chunkStartUptime)
                        if let prev = rollingSecondsPerChunk {
                            rollingSecondsPerChunk = prev * 0.65 + elapsed * 0.35
                        } else {
                            rollingSecondsPerChunk = elapsed
                        }
                        let remainingCount = pendingIndices.count - (step + 1)
                        let eta = rollingSecondsPerChunk.map { $0 * Double(remainingCount) }

                        self.publishProgress(
                            rendered: completedCount,
                            total: total,
                            chunkProgress: 0,
                            eta: eta,
                            message: String(localized: "Section \(completedCount) of \(total)"),
                            force: false
                        )
                    }

                    // Close the AAC writer cleanly so the file header & moov atom are finalized.
                    await writer.close()
                }

                try Task.checkCancellation()

                // Step 2: Finalize single episode.m4a (no-op for uninterrupted renders; stream-copy passthrough if resumed).
                document.renderStatus = .finalizing
                self.statusMessage = String(localized: "Finalizing episode…")
                try? modelContext.save()

                let finalSegments = currentTimeline.audioSegments
                let docTitle = document.title
                let docAuthor = document.author
                let finalRelativePath = try await Self.runDetachedUtility {
                    try await EpisodeAudioWriter.passthroughConcatenate(
                        documentID: docID,
                        segmentFilenames: finalSegments,
                        title: docTitle,
                        author: docAuthor
                    )
                }

                currentTimeline.audioSegments = ["episode.m4a"]
                timeline = currentTimeline
                try await AppFileStore.shared.saveTimeline(currentTimeline, documentID: docID)

                // Single final SwiftData write marking the episode completed and playable.
                document.episodeAudioPath = finalRelativePath
                document.chunksFilePath = AppFileStore.relativeChunksPath(for: docID)
                document.totalDuration = currentTimeline.totalDuration
                document.renderedChunkCount = currentTimeline.renderedChunkCount
                document.totalChunkCount = total
                document.renderStatus = .completed
                document.lastErrorMessage = nil
                try? modelContext.save()

                self.publishProgress(
                    rendered: total,
                    total: total,
                    chunkProgress: 0,
                    eta: 0,
                    message: String(localized: "Done"),
                    force: true
                )
                NotificationManager.shared.scheduleEpisodeReadyNotification(
                    documentID: docID,
                    title: docTitle,
                    duration: currentTimeline.totalDuration
                )
                self.onEpisodeCompleted?(docID)
            } catch is CancellationError {
                await writer.close()
                guard !self.deletedDocumentIDs.contains(docID) else { return }
                if let partial = timeline {
                    try? await AppFileStore.shared.saveTimeline(partial, documentID: docID)
                    document.renderedChunkCount = partial.renderedChunkCount
                    document.totalChunkCount = partial.chunks.count
                    document.totalDuration = partial.totalDuration
                }
                if document.renderStatus != .completed {
                    document.renderStatus = .paused
                    try? modelContext.save()
                }
            } catch TTSEngineError.cancelled {
                await writer.close()
                guard !self.deletedDocumentIDs.contains(docID) else { return }
                if let partial = timeline {
                    try? await AppFileStore.shared.saveTimeline(partial, documentID: docID)
                    document.renderedChunkCount = partial.renderedChunkCount
                    document.totalChunkCount = partial.chunks.count
                    document.totalDuration = partial.totalDuration
                }
                if document.renderStatus != .completed {
                    document.renderStatus = .paused
                    try? modelContext.save()
                }
            } catch {
                await writer.close()
                guard !self.deletedDocumentIDs.contains(docID) else { return }
                if let partial = timeline {
                    try? await AppFileStore.shared.saveTimeline(partial, documentID: docID)
                    document.renderedChunkCount = partial.renderedChunkCount
                    document.totalChunkCount = partial.chunks.count
                    document.totalDuration = partial.totalDuration
                }
                if document.renderStatus != .completed {
                    document.renderStatus = .failed
                    document.lastErrorMessage = error.localizedDescription
                    try? modelContext.save()
                }
            }
        }
    }

    func pauseRendering(for document: AudioDocument, modelContext: ModelContext) {
        autoResumeDocumentID = nil
        if activeDocumentID == document.id {
            cancelActiveTask()
        }
        if document.renderStatus != .completed {
            document.renderStatus = .paused
            try? modelContext.save()
        }
    }

    func cancelRendering(for document: AudioDocument, modelContext: ModelContext) {
        pauseRendering(for: document, modelContext: modelContext)
    }

    /// Immediately aborts any active render for a document being deleted (zero wait).
    func cancelForDeletion(documentID: UUID) {
        if autoResumeDocumentID == documentID {
            autoResumeDocumentID = nil
        }
        if activeDocumentID == documentID {
            deletedDocumentIDs.insert(documentID)
            cancelActiveTask()
            setRenderPowerManagement(active: false)
            activeDocumentID = nil
            statusMessage = nil
        }
    }

    /// Deletes generated audio & timeline JSON while keeping `source.pdf`, then restarts full rendering.
    func reRender(
        document: AudioDocument,
        modelContext: ModelContext,
        settings: AppSettings
    ) async {
        let docID = document.id
        if activeDocumentID == docID {
            cancelActiveTask()
        }
        autoResumeDocumentID = nil

        await AppFileStore.shared.deleteAudioFiles(for: docID)

        document.episodeAudioPath = nil
        document.renderedChunkCount = 0
        document.totalChunkCount = 0
        document.totalDuration = 0
        document.lastPlaybackTime = 0
        document.renderStatus = .pending
        document.lastErrorMessage = nil
        try? modelContext.save()

        startRendering(document: document, modelContext: modelContext, settings: settings)
    }

    /// Clears all rendered episodes across the app while keeping imported `source.pdf` files intact.
    func clearAudioCache(modelContext: ModelContext) async throws {
        cancelActiveTask()
        autoResumeDocumentID = nil
        await AppFileStore.shared.clearAllAudioCache()

        let descriptor = FetchDescriptor<AudioDocument>()
        let documents = try modelContext.fetch(descriptor)
        for doc in documents {
            doc.episodeAudioPath = nil
            doc.renderedChunkCount = 0
            doc.totalChunkCount = 0
            doc.totalDuration = 0
            doc.lastPlaybackTime = 0
            doc.renderStatus = .pending
            doc.lastErrorMessage = nil
        }
        try modelContext.save()
    }

    // MARK: - Throttled Progress & Resilience Helpers

    private func publishProgress(
        rendered: Int,
        total: Int,
        chunkProgress: Double,
        eta: TimeInterval?,
        message: String?,
        force: Bool
    ) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force && (now - lastUIUpdateUptime) < Self.uiProgressBatchInterval {
            return
        }
        lastUIUpdateUptime = now
        if renderedChunkCount != rendered { renderedChunkCount = rendered }
        if totalChunkCount != total { totalChunkCount = total }
        let clamped = min(1.0, max(0.0, chunkProgress))
        if abs(currentChunkProgress - clamped) > 0.01 || force {
            currentChunkProgress = clamped
        }
        estimatedSecondsRemaining = eta
        if let message { statusMessage = message }
    }

    private func setRenderPowerManagement(active: Bool) {
        #if os(iOS)
        UIApplication.shared.isIdleTimerDisabled = active
        if active {
            beginBackgroundTaskIfNeeded()
            let playbackActive = isPlaybackActiveProvider?() ?? false
            keepAlive.startIfNeeded(skipBecausePlaybackActive: playbackActive)
        } else {
            keepAlive.stop()
            endBackgroundTaskIfNeeded()
        }
        #endif
    }

    nonisolated private static func isBackgroundExecutionError(_ error: Error, isAppInBackground: Bool) -> Bool {
        if isAppInBackground {
            return true
        }
        let lower = error.localizedDescription.lowercased()
        let keywords = [
            "background",
            "gpu",
            "metal",
            "command buffer",
            "not permitted",
            "execution not allowed",
            "coreml",
            "e5rt",
            "espresso",
            "insufficient permission"
        ]
        return keywords.contains { lower.contains($0) }
    }

    /// Runs `operation` strictly on a detached `.utility` QoS task (no `@MainActor` priority escalation)
    /// while propagating structured task cancellation.
    nonisolated private static func runDetachedUtility<T: Sendable>(
        _ operation: @Sendable @escaping () async throws -> T
    ) async throws -> T {
        let worker = Task.detached(priority: .utility) {
            try await operation()
        }
        return try await withTaskCancellationHandler {
            try await worker.value
        } onCancel: {
            worker.cancel()
        }
    }

    private func cancelActiveTask() {
        renderTask?.cancel()
        renderTask = nil
    }

    private func beginBackgroundTaskIfNeeded() {
        #if os(iOS)
        guard backgroundTaskID == .invalid else { return }
        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "EpisodeRendering") { [weak self] in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.autoResumeDocumentID = self.activeDocumentID
                self.cancelActiveTask()
                self.setRenderPowerManagement(active: false)
            }
        }
        #endif
    }

    private func endBackgroundTaskIfNeeded() {
        #if os(iOS)
        guard backgroundTaskID != .invalid else { return }
        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
        #endif
    }
}
