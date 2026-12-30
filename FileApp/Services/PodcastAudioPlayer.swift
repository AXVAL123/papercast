import AVFoundation
import Foundation
import MediaPlayer
import Observation
import SwiftData
#if os(iOS)
import UIKit
#endif

nonisolated enum SleepTimerOption: String, CaseIterable, Identifiable, Sendable {
    case off
    case minutes15
    case minutes30
    case endOfChapter

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .off: String(localized: "Off")
        case .minutes15: String(localized: "15 minutes")
        case .minutes30: String(localized: "30 minutes")
        case .endOfChapter: String(localized: "End of page")
        }
    }

    var shortLabel: String {
        switch self {
        case .off: String(localized: "Sleep")
        case .minutes15: String(localized: "15m")
        case .minutes30: String(localized: "30m")
        case .endOfChapter: String(localized: "Page")
        }
    }
}

/// Isolated observable clock for playback scrubbers & time labels (throttled to ~5 Hz).
/// Keeping this separate prevents `PlayerView`, `LivePDFView`, and `LibraryView`
/// from rebuilding on every periodic time tick.
@Observable
@MainActor
final class PlaybackClock {
    var currentTime: TimeInterval = 0
    var duration: TimeInterval = 0
}

/// Single-file (`episode.m4a`) audio player driven by `chunks.json` timelines.
/// Playback is strictly enabled only after an episode completes full pre-rendering.
@Observable
@MainActor
final class PodcastAudioPlayer {
    static let availableRates: [Float] = [0.75, 1.0, 1.25, 1.5, 1.75, 2.0]

    /// Separate throttled clock (~5 Hz) observed only by scrubber/time child views.
    let clock = PlaybackClock()

    private(set) var activeDocument: AudioDocument?
    private(set) var isPlaying = false
    private(set) var duration: TimeInterval = 0
    private(set) var currentChunkIndex: Int = 0
    private(set) var currentPageNumber: Int = 1

    /// Published word state — mutated ONLY when the spoken word actually changes (~2–3 Hz).
    private(set) var activeWordIndex: Int?
    private(set) var activeWordText: String?
    private(set) var activeWordStartFraction: Double = 0

    private(set) var playbackRate: Float = 1.0
    private(set) var sleepTimerOption: SleepTimerOption = .off
    private(set) var remainingSleepSeconds: TimeInterval?

    /// Non-observed live playback timing updated on the periodic observer without firing SwiftUI rebuilds.
    @ObservationIgnored private var rawCurrentTime: TimeInterval = 0
    @ObservationIgnored private var rawActiveChunkElapsed: TimeInterval = 0
    @ObservationIgnored private var lastClockPublishUptime: TimeInterval = 0

    /// Cached timeline chunks loaded asynchronously from `chunks.json`.
    @ObservationIgnored private var cachedChunks: [ChunkRecord] = []
    @ObservationIgnored private var cachedChunksByIndex: [Int: Int] = [:]
    @ObservationIgnored private var cachedWordChunkIndex: Int = -1
    @ObservationIgnored private var cachedWordSpans: [WordTimingModel.WordSpan] = []

    @ObservationIgnored private var player = AVPlayer()
    @ObservationIgnored private var mediaLoadGeneration: Int = 0
    @ObservationIgnored private var timeObserverToken: Any?
    @ObservationIgnored private var itemEndObserver: NSObjectProtocol?
    @ObservationIgnored private var interruptionObserver: NSObjectProtocol?
    @ObservationIgnored private var sleepTimerTask: Task<Void, Never>?
    @ObservationIgnored private var chapterEndPageNumber: Int?
    @ObservationIgnored private var lastSavedTime: TimeInterval = -1
    @ObservationIgnored private var modelContext: ModelContext?
    @ObservationIgnored private var settings: AppSettings?
    @ObservationIgnored private var cachedArtworkTitle: String?
    @ObservationIgnored private var cachedArtwork: MPMediaItemArtwork?
    @ObservationIgnored private var artworkTask: Task<Void, Never>?

    var currentTime: TimeInterval { rawCurrentTime }

    /// Scrubber / clock update interval (~5 Hz).
    private static let clockPublishInterval: TimeInterval = 0.20

    init() {
        player.automaticallyWaitsToMinimizeStalling = false
        setupAudioSession()
        setupRemoteCommands()
        setupObservers()
    }

    func configure(modelContext: ModelContext, settings: AppSettings) {
        self.modelContext = modelContext
        self.settings = settings
        self.playbackRate = settings.playbackRate
    }

    // MARK: - Public Controls

    func loadAndPlay(document: AudioDocument, startTime: TimeInterval? = nil, preloadedChunks: [ChunkRecord]? = nil) {
        guard document.isPlayable, let episodePath = document.episodeAudioPath else { return }

        if activeDocument?.id == document.id && startTime == nil {
            if isPlaying {
                pause()
            } else {
                play()
            }
            return
        }

        savePlaybackPosition(force: true)

        activeDocument = document
        if let preloadedChunks {
            applyChunkCache(preloadedChunks)
        } else {
            cachedChunks = []
            cachedChunksByIndex = [:]
            cachedWordChunkIndex = -1
            cachedWordSpans = []
        }

        let total = max(document.totalDuration, 0.01)
        duration = total
        clock.duration = total

        let targetTime = startTime ?? document.lastPlaybackTime
        let clampedTime = targetTime >= total - 0.5 ? 0 : max(0, targetTime)
        setPlaybackTime(clampedTime, forceClockPublish: true)
        updateChapterBoundaryForCurrentPosition()

        activateAudioSession()
        loadEpisodeMedia(
            documentID: document.id,
            episodeRelativePath: episodePath,
            at: clampedTime,
            autoPlay: true,
            needsTimelineLoad: preloadedChunks == nil
        )
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func play() {
        guard let document = activeDocument, document.isPlayable, let episodePath = document.episodeAudioPath else { return }
        activateAudioSession()

        if player.currentItem == nil {
            loadEpisodeMedia(
                documentID: document.id,
                episodeRelativePath: episodePath,
                at: rawCurrentTime,
                autoPlay: true,
                needsTimelineLoad: cachedChunks.isEmpty
            )
            return
        }

        player.play()
        player.rate = playbackRate
        isPlaying = true
        publishClock(force: true)
        updateNowPlayingInfo()
    }

    func pause() {
        player.pause()
        isPlaying = false
        publishClock(force: true)
        savePlaybackPosition(force: true)
        updateNowPlayingInfo()
    }

    func stop() {
        mediaLoadGeneration += 1
        artworkTask?.cancel()
        artworkTask = nil
        savePlaybackPosition(force: true)
        player.pause()
        player.replaceCurrentItem(with: nil)
        activeDocument = nil
        cachedChunks = []
        cachedChunksByIndex = [:]
        cachedWordChunkIndex = -1
        cachedWordSpans = []
        isPlaying = false
        rawCurrentTime = 0
        rawActiveChunkElapsed = 0
        duration = 0
        clock.currentTime = 0
        clock.duration = 0
        currentChunkIndex = 0
        currentPageNumber = 1
        clearActiveWord()
        clearSleepTimer()
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
    }

    func skip(by delta: TimeInterval) {
        guard activeDocument != nil else { return }
        seek(to: rawCurrentTime + delta)
    }

    func seek(to targetTime: TimeInterval) {
        guard let document = activeDocument else { return }
        let upperBound = max(duration, document.totalDuration)
        let clamped = min(max(0, targetTime), max(0, upperBound))
        setPlaybackTime(clamped, forceClockPublish: true)
        updateActiveChunk(for: clamped, persistOnChange: false)

        if let chunk = cachedChunk(index: currentChunkIndex) {
            rawActiveChunkElapsed = min(max(0, clamped - chunk.startTime), max(chunk.duration, 0))
            updateActiveWord(for: chunk, elapsed: rawActiveChunkElapsed)
        }

        let cmTime = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.savePlaybackPosition(force: true)
                self?.updateNowPlayingInfo()
            }
        }
    }

    func jumpToChunk(_ chunk: ChunkRecord) {
        guard activeDocument != nil else { return }
        seek(to: chunk.startTime)
        if !isPlaying {
            play()
        }
    }

    func setPlaybackRate(_ rate: Float) {
        playbackRate = rate
        settings?.playbackRate = rate
        if isPlaying {
            player.rate = rate
        }
        updateNowPlayingInfo()
    }

    func setSleepTimer(_ option: SleepTimerOption) {
        clearSleepTimer()
        sleepTimerOption = option

        switch option {
        case .off:
            break
        case .minutes15:
            startCountdownSleepTimer(seconds: 15 * 60)
        case .minutes30:
            startCountdownSleepTimer(seconds: 30 * 60)
        case .endOfChapter:
            updateChapterBoundaryForCurrentPosition()
        }
    }

    /// Persists playback time to SwiftData. Called only on pause, stop, seek, chunk transitions, or backgrounding.
    func savePlaybackPosition(force: Bool = false) {
        guard let document = activeDocument else { return }
        if !force && abs(rawCurrentTime - lastSavedTime) < 0.25 {
            return
        }
        document.lastPlaybackTime = rawCurrentTime
        lastSavedTime = rawCurrentTime
        try? modelContext?.save()
    }

    // MARK: - Chunk Timeline Cache (O(log N) Binary Search)

    private func applyChunkCache(_ chunks: [ChunkRecord]) {
        let sorted = chunks.sorted { $0.index < $1.index }
        var lookup: [Int: Int] = [:]
        lookup.reserveCapacity(sorted.count)
        for (pos, chunk) in sorted.enumerated() {
            lookup[chunk.index] = pos
        }
        cachedChunks = sorted
        cachedChunksByIndex = lookup
        cachedWordChunkIndex = -1
        cachedWordSpans = []
    }

    private func cachedChunk(index: Int) -> ChunkRecord? {
        guard let pos = cachedChunksByIndex[index], cachedChunks.indices.contains(pos) else {
            return nil
        }
        return cachedChunks[pos]
    }

    private func findChunkRecord(at time: TimeInterval) -> ChunkRecord? {
        guard !cachedChunks.isEmpty else { return nil }

        // O(1) fast path: still inside current chunk.
        if let current = cachedChunk(index: currentChunkIndex),
           current.duration > 0,
           time >= current.startTime - 0.01,
           time < current.startTime + current.duration - 0.05 {
            return current
        }

        let target = time + 0.05
        var low = 0
        var high = cachedChunks.count - 1
        var best = 0

        while low <= high {
            let mid = (low + high) / 2
            if cachedChunks[mid].startTime <= target {
                best = mid
                low = mid + 1
            } else {
                high = mid - 1
            }
        }
        return cachedChunks[best]
    }

    private func wordSpans(for chunk: ChunkRecord) -> [WordTimingModel.WordSpan] {
        if cachedWordChunkIndex == chunk.index {
            return cachedWordSpans
        }
        let spans = WordTimingModel.computeSpans(for: chunk.text)
        cachedWordChunkIndex = chunk.index
        cachedWordSpans = spans
        return spans
    }

    private func updateActiveWord(for chunk: ChunkRecord, elapsed: TimeInterval) {
        guard chunk.duration > 0 else {
            clearActiveWord()
            return
        }
        let progress = min(1.0, max(0.0, elapsed / chunk.duration))
        let spans = wordSpans(for: chunk)
        let newIndex = WordTimingModel.activeSpanIndex(in: spans, at: progress)

        guard newIndex != activeWordIndex else { return }
        activeWordIndex = newIndex
        if let newIndex, spans.indices.contains(newIndex) {
            let span = spans[newIndex]
            activeWordText = span.text
            activeWordStartFraction = span.startFraction
        } else {
            activeWordText = nil
            activeWordStartFraction = 0
        }
    }

    private func clearActiveWord() {
        if activeWordIndex != nil { activeWordIndex = nil }
        if activeWordText != nil { activeWordText = nil }
        if activeWordStartFraction != 0 { activeWordStartFraction = 0 }
    }

    private func setCurrentChunk(_ chunk: ChunkRecord, persistOnChange: Bool) {
        let didChangeChunk = (currentChunkIndex != chunk.index)
        if didChangeChunk {
            currentChunkIndex = chunk.index
        }
        if currentPageNumber != chunk.pageNumber {
            currentPageNumber = chunk.pageNumber
        }
        if didChangeChunk {
            cachedWordChunkIndex = -1
            clearActiveWord()
            if persistOnChange {
                savePlaybackPosition(force: true)
            }
            updateNowPlayingInfo()
        }
    }

    private func setPlaybackTime(_ newTime: TimeInterval, forceClockPublish: Bool) {
        rawCurrentTime = newTime
        publishClock(force: forceClockPublish)
    }

    private func publishClock(force: Bool) {
        let now = ProcessInfo.processInfo.systemUptime
        if !force && (now - lastClockPublishUptime) < Self.clockPublishInterval {
            return
        }
        lastClockPublishUptime = now
        if abs(clock.currentTime - rawCurrentTime) > 0.01 || force {
            clock.currentTime = rawCurrentTime
        }
    }

    // MARK: - Single-File Episode Loading

    private func loadEpisodeMedia(
        documentID: UUID,
        episodeRelativePath: String,
        at targetTime: TimeInterval,
        autoPlay: Bool,
        needsTimelineLoad: Bool
    ) {
        mediaLoadGeneration += 1
        let generation = mediaLoadGeneration

        Task { @MainActor [weak self] in
            guard let self else { return }
            let exists = await AppFileStore.shared.fileExists(relativePath: episodeRelativePath)
            guard generation == self.mediaLoadGeneration, exists, self.activeDocument?.id == documentID else { return }

            if needsTimelineLoad {
                let timeline = await AppFileStore.shared.loadTimeline(documentID: documentID)
                guard generation == self.mediaLoadGeneration, self.activeDocument?.id == documentID else { return }
                if let timeline {
                    self.applyChunkCache(timeline.chunks)
                    let timelineDuration = max(timeline.totalDuration, self.duration)
                    self.duration = timelineDuration
                    self.clock.duration = timelineDuration
                }
            }

            let url = AppFileStore.url(forRelativePath: episodeRelativePath)
            let item = await Self.preparePlayerItem(url: url)
            guard generation == self.mediaLoadGeneration, self.activeDocument?.id == documentID else { return }

            self.player.replaceCurrentItem(with: item)
            let cmTime = CMTime(seconds: targetTime, preferredTimescale: 600)
            _ = await self.player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
            guard generation == self.mediaLoadGeneration, self.activeDocument?.id == documentID else { return }

            self.updateActiveChunk(for: targetTime, persistOnChange: false)
            if let chunk = self.cachedChunk(index: self.currentChunkIndex) {
                let elapsed = min(max(0, targetTime - chunk.startTime), max(chunk.duration, 0))
                self.rawActiveChunkElapsed = elapsed
                self.updateActiveWord(for: chunk, elapsed: elapsed)
            }

            if autoPlay {
                self.player.play()
                self.player.rate = self.playbackRate
                self.isPlaying = true
            }
            self.publishClock(force: true)
            self.updateNowPlayingInfo()
        }
    }

    nonisolated private static func preparePlayerItem(url: URL) async -> AVPlayerItem {
        await Task.detached(priority: .utility) {
            let asset = AVURLAsset(url: url)
            _ = try? await asset.load(.duration)
            return AVPlayerItem(asset: asset)
        }.value
    }

    private func handleCurrentItemDidFinish() {
        guard let document = activeDocument else { return }
        isPlaying = false
        setPlaybackTime(duration, forceClockPublish: true)
        document.lastPlaybackTime = 0
        lastSavedTime = 0
        try? modelContext?.save()
        clearSleepTimer()
        updateNowPlayingInfo()
    }

    // MARK: - Timing & Sleep Timer

    private func handlePeriodicTimeTick(_ localSeconds: TimeInterval) {
        guard isPlaying, localSeconds.isFinite, localSeconds >= 0 else { return }

        let previousPage = currentPageNumber
        rawCurrentTime = min(max(0, localSeconds), max(duration, localSeconds))

        if let chunk = findChunkRecord(at: rawCurrentTime) {
            setCurrentChunk(chunk, persistOnChange: true)
            rawActiveChunkElapsed = min(max(0, rawCurrentTime - chunk.startTime), max(chunk.duration, 0))
            updateActiveWord(for: chunk, elapsed: rawActiveChunkElapsed)
        }

        publishClock(force: false)

        if sleepTimerOption == .endOfChapter,
           let boundaryPage = chapterEndPageNumber,
           currentPageNumber > boundaryPage,
           previousPage == boundaryPage {
            pause()
            clearSleepTimer()
        }
    }

    private func updateActiveChunk(for time: TimeInterval, persistOnChange: Bool) {
        if let active = findChunkRecord(at: time) {
            setCurrentChunk(active, persistOnChange: persistOnChange)
        }
    }

    private func updateChapterBoundaryForCurrentPosition() {
        chapterEndPageNumber = currentPageNumber
    }

    private func startCountdownSleepTimer(seconds: TimeInterval) {
        remainingSleepSeconds = seconds
        sleepTimerTask = Task { @MainActor [weak self] in
            while let self, !Task.isCancelled {
                try? await Task.sleep(for: .seconds(1))
                guard !Task.isCancelled, let remaining = self.remainingSleepSeconds else { break }
                if remaining <= 1 {
                    self.pause()
                    self.clearSleepTimer()
                    break
                }
                self.remainingSleepSeconds = remaining - 1
            }
        }
    }

    private func clearSleepTimer() {
        sleepTimerTask?.cancel()
        sleepTimerTask = nil
        sleepTimerOption = .off
        remainingSleepSeconds = nil
        chapterEndPageNumber = nil
    }

    // MARK: - AVAudioSession & Remote Commands

    private func setupAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
        } catch {
            // Audio session activation will be retried when playback starts.
        }
        #endif
    }

    private func activateAudioSession() {
        #if os(iOS)
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .spokenAudio, options: [])
            try session.setActive(true)
        } catch {
            // Keep UI responsive even if audio session fails in Simulator.
        }
        #endif
    }

    private func setupObservers() {
        let interval = CMTime(seconds: 0.05, preferredTimescale: 600)
        timeObserverToken = player.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            let seconds = time.seconds
            MainActor.assumeIsolated {
                self?.handlePeriodicTimeTick(seconds)
            }
        }

        itemEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let item = notification.object as? AVPlayerItem else { return }
            Task { @MainActor [weak self] in
                guard let self, self.player.currentItem === item else { return }
                self.handleCurrentItemDidFinish()
            }
        }

        #if os(iOS)
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            let typeValue = notification.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt
            let optionsValue = notification.userInfo?[AVAudioSessionInterruptionOptionKey] as? UInt
            Task { @MainActor [weak self] in
                guard let self, let typeValue,
                      let type = AVAudioSession.InterruptionType(rawValue: typeValue) else { return }
                switch type {
                case .began:
                    self.pause()
                case .ended:
                    if let optionsValue,
                       AVAudioSession.InterruptionOptions(rawValue: optionsValue).contains(.shouldResume) {
                        self.play()
                    }
                @unknown default:
                    break
                }
            }
        }
        #endif
    }

    private func setupRemoteCommands() {
        let center = MPRemoteCommandCenter.shared()

        center.playCommand.isEnabled = true
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.play()
            }
            return .success
        }

        center.pauseCommand.isEnabled = true
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pause()
            }
            return .success
        }

        center.togglePlayPauseCommand.isEnabled = true
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.togglePlayPause()
            }
            return .success
        }

        center.skipForwardCommand.isEnabled = true
        center.skipForwardCommand.preferredIntervals = [15]
        center.skipForwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor [weak self] in
                self?.skip(by: interval)
            }
            return .success
        }

        center.skipBackwardCommand.isEnabled = true
        center.skipBackwardCommand.preferredIntervals = [15]
        center.skipBackwardCommand.addTarget { [weak self] event in
            let interval = (event as? MPSkipIntervalCommandEvent)?.interval ?? 15
            Task { @MainActor [weak self] in
                self?.skip(by: -interval)
            }
            return .success
        }

        center.changePlaybackPositionCommand.isEnabled = true
        center.changePlaybackPositionCommand.addTarget { [weak self] event in
            guard let positionEvent = event as? MPChangePlaybackPositionCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in
                self?.seek(to: positionEvent.positionTime)
            }
            return .success
        }

        center.changePlaybackRateCommand.isEnabled = true
        center.changePlaybackRateCommand.supportedPlaybackRates = Self.availableRates.map { NSNumber(value: $0) }
        center.changePlaybackRateCommand.addTarget { [weak self] event in
            guard let rateEvent = event as? MPChangePlaybackRateCommandEvent else {
                return .commandFailed
            }
            Task { @MainActor [weak self] in
                self?.setPlaybackRate(rateEvent.playbackRate)
            }
            return .success
        }
    }

    private func updateNowPlayingInfo() {
        guard let document = activeDocument else {
            MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
            return
        }

        var subtitleParts: [String] = []
        if !document.author.isEmpty {
            subtitleParts.append(document.author)
        }
        subtitleParts.append(String(localized: "Page \(currentPageNumber) of \(max(document.pageCount, 1))"))

        var info: [String: Any] = [
            MPMediaItemPropertyTitle: document.title,
            MPMediaItemPropertyArtist: subtitleParts.joined(separator: " • "),
            MPMediaItemPropertyAlbumTitle: String(localized: "PDF Podcast (\(document.languageDisplayName))"),
            MPMediaItemPropertyPlaybackDuration: max(duration, document.totalDuration),
            MPNowPlayingInfoPropertyElapsedPlaybackTime: rawCurrentTime,
            MPNowPlayingInfoPropertyPlaybackRate: isPlaying ? playbackRate : 0.0,
            MPNowPlayingInfoPropertyDefaultPlaybackRate: playbackRate
        ]

        if cachedArtworkTitle == document.title, let cachedArtwork {
            info[MPMediaItemPropertyArtwork] = cachedArtwork
        } else {
            scheduleArtworkRender(for: document.title)
        }

        MPNowPlayingInfoCenter.default().nowPlayingInfo = info
    }

    private func scheduleArtworkRender(for title: String) {
        #if os(iOS)
        artworkTask?.cancel()
        artworkTask = Task { @MainActor [weak self] in
            let rendered = await Task.detached(priority: .utility) {
                Self.renderArtworkImage(for: title)
            }.value
            guard let self, !Task.isCancelled else { return }
            let size = CGSize(width: 512, height: 512)
            let artwork = Self.makeMediaItemArtwork(image: rendered, size: size)
            self.cachedArtworkTitle = title
            self.cachedArtwork = artwork
            if self.activeDocument?.title == title {
                self.updateNowPlayingInfo()
            }
        }
        #endif
    }

    #if os(iOS)
    nonisolated private static func renderArtworkImage(for title: String) -> UIImage {
        let size = CGSize(width: 512, height: 512)
        return UIGraphicsImageRenderer(size: size).image { context in
            let colors = [
                UIColor(red: 0.10, green: 0.15, blue: 0.30, alpha: 1.0).cgColor,
                UIColor(red: 0.16, green: 0.34, blue: 0.58, alpha: 1.0).cgColor
            ]
            if let gradient = CGGradient(
                colorsSpace: CGColorSpaceCreateDeviceRGB(),
                colors: colors as CFArray,
                locations: [0.0, 1.0]
            ) {
                context.cgContext.drawLinearGradient(
                    gradient,
                    start: .zero,
                    end: CGPoint(x: size.width, y: size.height),
                    options: []
                )
            }

            if let symbol = UIImage(systemName: "waveform.circle.fill")?
                .withTintColor(UIColor.white.withAlphaComponent(0.92), renderingMode: .alwaysOriginal) {
                let symbolRect = CGRect(x: 156, y: 120, width: 200, height: 200)
                symbol.draw(in: symbolRect)
            }

            let paragraph = NSMutableParagraphStyle()
            paragraph.alignment = .center
            paragraph.lineBreakMode = .byTruncatingTail
            let attrs: [NSAttributedString.Key: Any] = [
                .font: UIFont.systemFont(ofSize: 34, weight: .semibold),
                .foregroundColor: UIColor.white,
                .paragraphStyle: paragraph
            ]
            let textRect = CGRect(x: 40, y: 344, width: 432, height: 112)
            NSString(string: title).draw(in: textRect, withAttributes: attrs)
        }
    }

    /// Builds `MPMediaItemArtwork` outside `@MainActor` isolation because
    /// `MPNowPlayingInfoCenter` invokes the request handler on its internal queue.
    nonisolated private static func makeMediaItemArtwork(image: UIImage, size: CGSize) -> MPMediaItemArtwork {
        MPMediaItemArtwork(boundsSize: size) { _ in image }
    }
    #endif
}
