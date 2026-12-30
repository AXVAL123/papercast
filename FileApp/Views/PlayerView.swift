import SwiftData
import SwiftUI

enum ReaderDisplayMode: String, CaseIterable, Identifiable {
    case pdf
    case text

    var id: String { rawValue }

    var label: LocalizedStringKey {
        switch self {
        case .pdf: "PDF"
        case .text: "Text"
        }
    }
}

struct PlayerView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext

    let document: AudioDocument
    let player: PodcastAudioPlayer
    let renderer: EpisodeRenderer
    let settings: AppSettings

    @State private var displayMode: ReaderDisplayMode = .pdf
    @State private var autoFollow = true
    @State private var snapTrigger = 0
    @State private var isShowingPageJumpSheet = false
    @State private var isPDFDocumentLoading = true
    @State private var didTransitionFromPreparation = false

    // Timeline loaded asynchronously from `Documents/Episodes/<id>/chunks.json`.
    @State private var timelineChunks: [ChunkRecord] = []
    @State private var chunkLookups: [PDFHighlightMatcher.ChunkLookup] = []
    @State private var chunkPositions: [Int: Int] = [:]
    @State private var pageSummaries: [PageSummary] = []
    @State private var chunksVersion: Int = 0
    @State private var isLoadingTimeline = false

    // Word spans cache for Text mode.
    @State private var cachedWordChunkIndex: Int = -1
    @State private var cachedWordSpans: [WordTimingModel.WordSpan] = []

    /// Extra bottom clearance so the floating `.ultraThinMaterial` playback bar never obscures content.
    private static let floatingBarBottomInset: CGFloat = 200

    private var pdfURL: URL {
        AppFileStore.url(forRelativePath: document.pdfFilePath)
    }

    private var isActiveInPlayer: Bool {
        player.activeDocument?.id == document.id
    }

    private var activeChunkIndex: Int {
        if isActiveInPlayer {
            return player.currentChunkIndex
        }
        return timelineChunks.first?.index ?? 0
    }

    private var activeWordIndex: Int? {
        isActiveInPlayer ? player.activeWordIndex : nil
    }

    private var activeWordText: String? {
        isActiveInPlayer ? player.activeWordText : nil
    }

    private var activeWordStartFraction: Double {
        isActiveInPlayer ? player.activeWordStartFraction : 0
    }

    private var currentPageNumber: Int {
        if isActiveInPlayer {
            return player.currentPageNumber
        }
        return timelineChunks.first?.pageNumber ?? 1
    }

    private var activeChunk: ChunkRecord? {
        guard let pos = chunkPositions[activeChunkIndex], timelineChunks.indices.contains(pos) else {
            return nil
        }
        return timelineChunks[pos]
    }

    private var activeChunkDisplayNumber: Int {
        guard !timelineChunks.isEmpty else { return 0 }
        if let pos = chunkPositions[activeChunkIndex] {
            return pos + 1
        }
        return 1
    }

    private var readerFont: Font {
        .system(
            size: settings.readerFontSize,
            design: settings.readerUseSerifFont ? .serif : .default
        )
    }

    var body: some View {
        NavigationStack {
            Group {
                if document.isPlayable {
                    completedPlayerBody
                } else {
                    preparationView
                }
            }
            .background(readerBackgroundColor.ignoresSafeArea())
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                if document.isPlayable {
                    ToolbarItem(placement: .topBarLeading) {
                        Button {
                            isShowingPageJumpSheet = true
                        } label: {
                            Image(systemName: "list.bullet.rectangle")
                        }
                        .accessibilityLabel("Pages")
                        .disabled(pageSummaries.isEmpty)
                    }

                    ToolbarItem(placement: .principal) {
                        Picker("View mode", selection: $displayMode) {
                            ForEach(ReaderDisplayMode.allCases) { mode in
                                Text(mode.label).tag(mode)
                            }
                        }
                        .pickerStyle(.segmented)
                        .frame(width: 150)
                    }
                } else {
                    ToolbarItem(placement: .principal) {
                        Text("Preparing Episode")
                            .font(.headline)
                    }
                }

                ToolbarItemGroup(placement: .topBarTrailing) {
                    if document.isPlayable && displayMode == .text {
                        typographyMenu
                    }

                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .sheet(isPresented: $isShowingPageJumpSheet) {
                PageJumpSheet(
                    pages: pageSummaries,
                    currentPageNumber: currentPageNumber,
                    documentTitle: document.title,
                    onSelectPage: { summary in
                        isShowingPageJumpSheet = false
                        autoFollow = true
                        snapTrigger += 1
                        handleChunkTap(summary.firstChunk)
                    }
                )
            }
        }
        .presentationDragIndicator(.visible)
        .task(id: "\(document.id.uuidString)-\(document.isPlayable)") {
            if document.isPlayable {
                await loadTimelineIfNeeded()
                if didTransitionFromPreparation {
                    didTransitionFromPreparation = false
                    player.loadAndPlay(
                        document: document,
                        startTime: document.lastPlaybackTime > 0 ? document.lastPlaybackTime : 0,
                        preloadedChunks: timelineChunks
                    )
                }
            } else {
                didTransitionFromPreparation = true
            }
        }
        .onChange(of: activeChunkIndex) { _, _ in
            refreshWordSpanCache(for: activeChunk)
        }
        .onChange(of: displayMode) { _, _ in
            autoFollow = true
            snapTrigger += 1
        }
        .onAppear {
            NotificationManager.shared.activeForegroundDocumentID = document.id
        }
        .onChange(of: document.id) { _, newID in
            NotificationManager.shared.activeForegroundDocumentID = newID
        }
        .onDisappear {
            if NotificationManager.shared.activeForegroundDocumentID == document.id {
                NotificationManager.shared.activeForegroundDocumentID = nil
            }
        }
        .animation(.spring(response: 0.30, dampingFraction: 0.84), value: autoFollow)
        .animation(.easeInOut(duration: 0.25), value: document.isPlayable)
    }

    // MARK: - Preparation View (Strict Pre-Render Mode)

    private var preparationView: some View {
        let isRenderingThis = renderer.isRendering(documentID: document.id)
        let rendered = isRenderingThis ? renderer.renderedChunkCount : document.renderedChunkCount
        let total = isRenderingThis ? renderer.totalChunkCount : document.totalChunkCount
        let fraction = renderer.progressFraction(for: document)
        let eta = isRenderingThis ? renderer.estimatedSecondsRemaining : nil

        return VStack(spacing: 26) {
            Spacer()

            ZStack {
                Circle()
                    .stroke(Color.primary.opacity(0.08), lineWidth: 10)
                    .frame(width: 112, height: 112)

                Circle()
                    .trim(from: 0, to: CGFloat(fraction))
                    .stroke(
                        document.renderStatus == .failed ? Color.red : Color.accentColor,
                        style: StrokeStyle(lineWidth: 10, lineCap: .round)
                    )
                    .rotationEffect(.degrees(-90))
                    .frame(width: 112, height: 112)
                    .animation(.easeInOut(duration: 0.25), value: fraction)

                if document.renderStatus == .failed {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 32))
                        .foregroundStyle(.red)
                } else {
                    Text(verbatim: FormattingHelpers.formatPercent(fraction))
                        .font(.title2.weight(.bold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
            }

            VStack(spacing: 8) {
                Text(verbatim: document.title)
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)

                if document.pageCount > 0 {
                    Text("\(document.pageCount) pages • \(document.languageDisplayName)")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 12)

            VStack(spacing: 10) {
                ProgressView(value: fraction)
                    .tint(document.renderStatus == .failed ? .red : .accentColor)

                HStack {
                    if total > 0 {
                        Text("\(rendered) / \(total) sections")
                    } else {
                        Text(verbatim: document.renderStatus.displayName)
                    }
                    Spacer()
                    if let eta, eta > 0, isRenderingThis {
                        Text("Approx. \(FormattingHelpers.formatDuration(eta)) remaining")
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)

                if let statusMsg = isRenderingThis ? renderer.statusMessage : document.lastErrorMessage ?? renderer.statusMessage {
                    Text(verbatim: statusMsg)
                        .font(.caption)
                        .foregroundStyle(document.renderStatus == .failed ? .red : .secondary)
                        .multilineTextAlignment(.center)
                }
            }
            .padding(18)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )

            HStack(spacing: 14) {
                if isRenderingThis {
                    Button {
                        renderer.pauseRendering(for: document, modelContext: modelContext)
                    } label: {
                        Label("Pause", systemImage: "pause.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button(role: .destructive) {
                        renderer.cancelRendering(for: document, modelContext: modelContext)
                        dismiss()
                    } label: {
                        Text("Cancel")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                } else {
                    Button {
                        renderer.startRendering(document: document, modelContext: modelContext, settings: settings)
                    } label: {
                        Label(rendered > 0 ? "Resume" : "Start Rendering", systemImage: "play.fill")
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button("Close") {
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }

            Spacer()

            Text("Playback starts automatically as soon as the entire episode finishes rendering into a single `.m4a` file.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 16)
                .padding(.bottom, 12)
        }
        .padding(.horizontal, 24)
    }

    // MARK: - Completed Live PDF Player

    private var completedPlayerBody: some View {
        ZStack(alignment: .bottom) {
            contentBody

            VStack(spacing: 10) {
                if !autoFollow {
                    returnToAudioButton
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }

                floatingPlayerBar
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 10)
        }
    }

    @ViewBuilder
    private var contentBody: some View {
        switch displayMode {
        case .pdf:
            pdfReaderView
        case .text:
            textReaderCanvas
        }
    }

    private var readerBackgroundColor: Color {
        #if os(iOS)
        Color(uiColor: .systemBackground)
        #else
        Color.clear
        #endif
    }

    // MARK: - Live PDF Mode

    @ViewBuilder
    private var pdfReaderView: some View {
        #if os(iOS)
        ZStack(alignment: .top) {
            LivePDFView(
                documentID: document.id,
                pdfURL: pdfURL,
                chunks: chunkLookups,
                chunksVersion: chunksVersion,
                activeChunkIndex: activeChunkIndex,
                activeWordIndex: activeWordIndex,
                activeWordText: activeWordText,
                activeWordStartFraction: activeWordStartFraction,
                autoFollow: autoFollow,
                snapTrigger: snapTrigger,
                bottomContentInset: Self.floatingBarBottomInset,
                onDocumentLoaded: { loaded in
                    if isPDFDocumentLoading == loaded {
                        isPDFDocumentLoading = !loaded
                    }
                },
                onUserInteracted: {
                    if autoFollow {
                        autoFollow = false
                    }
                },
                onSelectChunk: { tappedIndex in
                    if let pos = chunkPositions[tappedIndex], timelineChunks.indices.contains(pos) {
                        autoFollow = true
                        snapTrigger += 1
                        handleChunkTap(timelineChunks[pos])
                    }
                }
            )
            .ignoresSafeArea(edges: .bottom)

            if isPDFDocumentLoading || isLoadingTimeline {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                    Text("Loading PDF…")
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
                .background(.regularMaterial, in: Capsule())
                .shadow(color: .black.opacity(0.08), radius: 6, y: 2)
                .padding(.top, 8)
            }
        }
        #else
        textReaderCanvas
        #endif
    }

    // MARK: - Reflowed Text Mode

    private var textReaderCanvas: some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 14) {
                    if timelineChunks.isEmpty {
                        ContentUnavailableView(
                            "Loading Transcript",
                            systemImage: "doc.text.magnifyingglass",
                            description: Text("Loading section timestamps…")
                        )
                        .padding(.top, 60)
                    } else {
                        ForEach(Array(timelineChunks.enumerated()), id: \.element.id) { position, chunk in
                            if position == 0 || timelineChunks[position - 1].pageNumber != chunk.pageNumber {
                                pageDivider(pageNumber: chunk.pageNumber, isFirst: position == 0)
                            }

                            let isCurrent = chunk.index == activeChunkIndex
                            let wordSpans = isCurrent ? spansForChunk(chunk) : []
                            let currentWordIdx: Int? = isCurrent ? activeWordIndex : nil

                            LiveReaderChunkView(
                                chunk: chunk,
                                isCurrent: isCurrent,
                                isFocusModeEnabled: settings.readerFocusMode,
                                readerFont: readerFont,
                                lineSpacing: settings.readerFontSize * 0.44,
                                wordSpans: wordSpans,
                                activeWordIndex: currentWordIdx,
                                onTap: {
                                    autoFollow = true
                                    snapTrigger += 1
                                    handleChunkTap(chunk)
                                }
                            )
                            .id(chunk.index)
                        }
                    }
                }
                .padding(.horizontal, 20)
                .padding(.top, 10)
                .padding(.bottom, Self.floatingBarBottomInset + 16)
            }
            .onScrollPhaseChange { _, newPhase in
                if newPhase == .interacting && autoFollow {
                    autoFollow = false
                }
            }
            .onAppear {
                refreshWordSpanCache(for: activeChunk)
                proxy.scrollTo(activeChunkIndex, anchor: .center)
            }
            .onChange(of: activeChunkIndex) { _, newIndex in
                refreshWordSpanCache(for: activeChunk)
                guard autoFollow else { return }
                withAnimation(.easeInOut(duration: 0.35)) {
                    proxy.scrollTo(newIndex, anchor: .center)
                }
            }
            .onChange(of: snapTrigger) { _, _ in
                withAnimation(.easeInOut(duration: 0.32)) {
                    proxy.scrollTo(activeChunkIndex, anchor: .center)
                }
            }
        }
    }

    private func pageDivider(pageNumber: Int, isFirst: Bool) -> some View {
        HStack(spacing: 10) {
            Rectangle()
                .fill(Color.secondary.opacity(0.22))
                .frame(height: 1)

            Text("PAGE \(pageNumber)")
                .font(.caption2.weight(.semibold))
                .tracking(1.2)
                .foregroundStyle(.secondary)
                .fixedSize()

            Rectangle()
                .fill(Color.secondary.opacity(0.22))
                .frame(height: 1)
        }
        .padding(.top, isFirst ? 2 : 18)
        .padding(.bottom, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Page \(pageNumber)")
    }

    // MARK: - Return to Audio Pill

    private var returnToAudioButton: some View {
        Button {
            autoFollow = true
            snapTrigger += 1
        } label: {
            Label("Return to Audio", systemImage: "arrow.down.to.line")
                .font(.subheadline.weight(.semibold))
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
        }
        .buttonStyle(.borderedProminent)
        .buttonBorderShape(.capsule)
        .shadow(color: .black.opacity(0.20), radius: 10, y: 4)
    }

    // MARK: - Floating Compact Player Bar

    private var floatingPlayerBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 8) {
                Button {
                    isShowingPageJumpSheet = true
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "doc.text")
                        Text("Page \(currentPageNumber)/\(max(document.pageCount, pageSummaries.count, 1))")
                    }
                    .foregroundStyle(.primary.opacity(0.85))
                }
                .buttonStyle(.plain)
                .disabled(pageSummaries.isEmpty)

                if !timelineChunks.isEmpty {
                    Text(verbatim: "•")
                    Text(verbatim: "\(activeChunkDisplayNumber)/\(timelineChunks.count)")
                }

                Spacer()

                if isActiveInPlayer, let remainingSleep = player.remainingSleepSeconds {
                    Label {
                        Text(verbatim: FormattingHelpers.formatDuration(remainingSleep))
                    } icon: {
                        Image(systemName: "moon.zzz.fill")
                    }
                    .foregroundStyle(.indigo)
                } else {
                    Text(verbatim: document.title)
                        .lineLimit(1)
                        .truncationMode(.tail)
                }
            }
            .font(.caption.monospacedDigit())
            .foregroundStyle(.secondary)

            PlaybackScrubberView(
                clock: player.clock,
                isActiveInPlayer: isActiveInPlayer,
                isEnabled: isActiveInPlayer && document.isPlayable,
                fallbackTime: document.lastPlaybackTime,
                fallbackDuration: max(document.totalDuration, 0.01),
                onSeek: { newTime in
                    player.seek(to: newTime)
                }
            )

            HStack(spacing: 0) {
                Menu {
                    ForEach(PodcastAudioPlayer.availableRates, id: \.self) { rate in
                        Button {
                            player.setPlaybackRate(rate)
                        } label: {
                            HStack {
                                Text(verbatim: FormattingHelpers.formatRate(rate))
                                if abs(player.playbackRate - rate) < 0.01 {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Text(verbatim: FormattingHelpers.formatRate(player.playbackRate))
                        .font(.caption.weight(.bold).monospacedDigit())
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(Color.primary.opacity(0.08), in: Capsule())
                        .foregroundStyle(.primary)
                }
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Playback speed")

                Button {
                    if isActiveInPlayer {
                        player.skip(by: -15)
                    }
                } label: {
                    Image(systemName: "gobackward.15")
                        .font(.title3.weight(.medium))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .disabled(!isActiveInPlayer)
                .accessibilityLabel("Skip back 15 seconds")

                Button {
                    handleMainPlayPauseTap()
                } label: {
                    Image(systemName: (isActiveInPlayer && player.isPlaying) ? "pause.circle.fill" : "play.circle.fill")
                        .font(.system(size: 50))
                        .symbolRenderingMode(.hierarchical)
                        .foregroundStyle(Color.accentColor)
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .accessibilityLabel((isActiveInPlayer && player.isPlaying) ? "Pause" : "Play")

                Button {
                    if isActiveInPlayer {
                        player.skip(by: 15)
                    }
                } label: {
                    Image(systemName: "goforward.15")
                        .font(.title3.weight(.medium))
                }
                .buttonStyle(.plain)
                .frame(maxWidth: .infinity)
                .disabled(!isActiveInPlayer)
                .accessibilityLabel("Skip forward 15 seconds")

                Menu {
                    ForEach(SleepTimerOption.allCases) { option in
                        Button {
                            player.setSleepTimer(option)
                        } label: {
                            HStack {
                                Text(verbatim: option.displayName)
                                if player.sleepTimerOption == option {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    Image(systemName: player.sleepTimerOption == .off ? "moon" : "moon.zzz.fill")
                        .font(.body.weight(.medium))
                        .foregroundStyle(player.sleepTimerOption == .off ? Color.primary : Color.indigo)
                }
                .frame(maxWidth: .infinity)
                .accessibilityLabel("Sleep timer")
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 12)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 24, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.10), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.16), radius: 18, y: 6)
    }

    // MARK: - Typography Menu

    private var typographyMenu: some View {
        Menu {
            Section("Font") {
                Button {
                    settings.readerUseSerifFont = true
                } label: {
                    HStack {
                        Text("Serif (Book)")
                        if settings.readerUseSerifFont {
                            Image(systemName: "checkmark")
                        }
                    }
                }

                Button {
                    settings.readerUseSerifFont = false
                } label: {
                    HStack {
                        Text("Sans-Serif")
                        if !settings.readerUseSerifFont {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }

            Section("Text Size (\(Int(settings.readerFontSize)) pt)") {
                Button {
                    settings.readerFontSize = min(30, settings.readerFontSize + 2)
                } label: {
                    Label("Larger Text", systemImage: "textformat.size.larger")
                }
                .disabled(settings.readerFontSize >= 30)

                Button {
                    settings.readerFontSize = max(15, settings.readerFontSize - 2)
                } label: {
                    Label("Smaller Text", systemImage: "textformat.size.smaller")
                }
                .disabled(settings.readerFontSize <= 15)
            }

            Section {
                Toggle("Focus Mode", isOn: Binding(
                    get: { settings.readerFocusMode },
                    set: { settings.readerFocusMode = $0 }
                ))
            }
        } label: {
            Image(systemName: "textformat.size")
        }
        .accessibilityLabel("Reading appearance")
    }

    // MARK: - Actions & Timeline Loading

    private func handleMainPlayPauseTap() {
        guard document.isPlayable else { return }
        if isActiveInPlayer {
            player.togglePlayPause()
        } else {
            player.loadAndPlay(document: document, preloadedChunks: timelineChunks.isEmpty ? nil : timelineChunks)
        }
    }

    private func handleChunkTap(_ chunk: ChunkRecord) {
        guard document.isPlayable else { return }
        if isActiveInPlayer {
            player.jumpToChunk(chunk)
        } else {
            player.loadAndPlay(document: document, startTime: chunk.startTime, preloadedChunks: timelineChunks)
        }
    }

    private func loadTimelineIfNeeded() async {
        guard !isLoadingTimeline else { return }
        isLoadingTimeline = true
        let docID = document.id
        let timeline = await AppFileStore.shared.loadTimeline(documentID: docID)
        isLoadingTimeline = false

        guard let timeline else { return }
        let sorted = timeline.chunks.sorted { $0.index < $1.index }

        var lookups: [PDFHighlightMatcher.ChunkLookup] = []
        lookups.reserveCapacity(sorted.count)
        var positions: [Int: Int] = [:]
        positions.reserveCapacity(sorted.count)
        var grouped: [Int: [ChunkRecord]] = [:]

        for (pos, chunk) in sorted.enumerated() {
            lookups.append(PDFHighlightMatcher.ChunkLookup(index: chunk.index, pageNumber: chunk.pageNumber, text: chunk.text))
            positions[chunk.index] = pos
            grouped[chunk.pageNumber, default: []].append(chunk)
        }

        let summaries = grouped.keys.sorted().compactMap { pageNumber -> PageSummary? in
            guard let pageChunks = grouped[pageNumber], let first = pageChunks.first else { return nil }
            return PageSummary(
                pageNumber: pageNumber,
                firstChunk: first,
                previewText: first.text,
                totalChunks: pageChunks.count
            )
        }

        timelineChunks = sorted
        chunkLookups = lookups
        chunkPositions = positions
        pageSummaries = summaries
        chunksVersion &+= 1
        refreshWordSpanCache(for: activeChunk)
    }

    private func refreshWordSpanCache(for chunk: ChunkRecord?) {
        guard let chunk else {
            cachedWordChunkIndex = -1
            cachedWordSpans = []
            return
        }
        if cachedWordChunkIndex != chunk.index {
            cachedWordChunkIndex = chunk.index
            cachedWordSpans = WordTimingModel.computeSpans(for: chunk.text)
        }
    }

    private func spansForChunk(_ chunk: ChunkRecord) -> [WordTimingModel.WordSpan] {
        if cachedWordChunkIndex == chunk.index {
            return cachedWordSpans
        }
        return WordTimingModel.computeSpans(for: chunk.text)
    }
}

// MARK: - Isolated Scrubber Child View (Prevents Parent Rebuilds on Clock Ticks)

private struct PlaybackScrubberView: View {
    let clock: PlaybackClock
    let isActiveInPlayer: Bool
    let isEnabled: Bool
    let fallbackTime: TimeInterval
    let fallbackDuration: TimeInterval
    let onSeek: (TimeInterval) -> Void

    @State private var isScrubbing = false
    @State private var scrubValue: TimeInterval = 0

    private var totalDuration: TimeInterval {
        if isActiveInPlayer {
            return max(clock.duration, fallbackDuration, 0.01)
        }
        return max(fallbackDuration, 0.01)
    }

    private var displayedTime: TimeInterval {
        if isScrubbing { return scrubValue }
        return isActiveInPlayer ? clock.currentTime : fallbackTime
    }

    var body: some View {
        VStack(spacing: 2) {
            Slider(
                value: Binding(
                    get: { min(max(0, displayedTime), totalDuration) },
                    set: { scrubValue = $0 }
                ),
                in: 0...totalDuration,
                onEditingChanged: { editing in
                    isScrubbing = editing
                    if !editing && isEnabled {
                        onSeek(scrubValue)
                    }
                }
            )
            .tint(.accentColor)
            .disabled(!isEnabled)

            HStack {
                Text(verbatim: FormattingHelpers.formatDuration(displayedTime))
                Spacer()
                Text(verbatim: "-\(FormattingHelpers.formatDuration(max(0, totalDuration - displayedTime)))")
            }
            .font(.caption2.monospacedDigit())
            .foregroundStyle(.secondary)
        }
    }
}

// MARK: - Reflowed Text Chunk Row

private struct LiveReaderChunkView: View {
    let chunk: ChunkRecord
    let isCurrent: Bool
    let isFocusModeEnabled: Bool
    let readerFont: Font
    let lineSpacing: CGFloat
    let wordSpans: [WordTimingModel.WordSpan]
    let activeWordIndex: Int?
    let onTap: () -> Void

    private var inactiveOpacity: Double {
        isFocusModeEnabled ? 0.42 : 0.72
    }

    var body: some View {
        Button(action: onTap) {
            HStack(alignment: .top, spacing: 10) {
                RoundedRectangle(cornerRadius: 2, style: .continuous)
                    .fill(isCurrent ? Color.accentColor : Color.clear)
                    .frame(width: 3)
                    .padding(.vertical, 3)

                if isCurrent && !wordSpans.isEmpty {
                    Text(highlightedAttributedText)
                        .font(readerFont)
                        .lineSpacing(lineSpacing)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                } else {
                    Text(verbatim: chunk.text)
                        .font(readerFont)
                        .foregroundStyle(Color.primary.opacity(isCurrent ? 1.0 : inactiveOpacity))
                        .lineSpacing(lineSpacing)
                        .multilineTextAlignment(.leading)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                RoundedRectangle(cornerRadius: 16, style: .continuous)
                    .fill(isCurrent ? Color.accentColor.opacity(0.10) : Color.clear)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private var highlightedAttributedText: AttributedString {
        var attributed = AttributedString(chunk.text)
        attributed.foregroundColor = Color.primary

        guard let activeWordIndex,
              wordSpans.indices.contains(activeWordIndex) else {
            return attributed
        }

        let span = wordSpans[activeWordIndex]
        if let lower = AttributedString.Index(span.range.lowerBound, within: attributed),
           let upper = AttributedString.Index(span.range.upperBound, within: attributed) {
            attributed[lower..<upper].backgroundColor = Color.accentColor.opacity(0.28)
            attributed[lower..<upper].foregroundColor = Color.primary
        }

        return attributed
    }
}

// MARK: - Page Jump Sheet

private struct PageSummary: Identifiable {
    let pageNumber: Int
    let firstChunk: ChunkRecord
    let previewText: String
    let totalChunks: Int

    var id: Int { pageNumber }
}

private struct PageJumpSheet: View {
    @Environment(\.dismiss) private var dismiss

    let pages: [PageSummary]
    let currentPageNumber: Int
    let documentTitle: String
    let onSelectPage: (PageSummary) -> Void

    var body: some View {
        NavigationStack {
            List(pages) { page in
                Button {
                    onSelectPage(page)
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        ZStack {
                            RoundedRectangle(cornerRadius: 10, style: .continuous)
                                .fill(page.pageNumber == currentPageNumber ? Color.accentColor : Color.secondary.opacity(0.14))
                                .frame(width: 44, height: 44)
                            Text(verbatim: "\(page.pageNumber)")
                                .font(.headline.monospacedDigit())
                                .foregroundStyle(page.pageNumber == currentPageNumber ? Color.white : Color.primary)
                        }

                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text("Page \(page.pageNumber)")
                                    .font(.subheadline.weight(.semibold))
                                    .foregroundStyle(.primary)
                                Spacer()
                                Text("\(page.totalChunks) sections")
                                    .font(.caption2.monospacedDigit())
                                    .foregroundStyle(.secondary)
                            }

                            Text(verbatim: page.previewText)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                        }
                    }
                    .padding(.vertical, 3)
                }
                .buttonStyle(.plain)
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Jump to Page")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Close") {
                        dismiss()
                    }
                }
            }
        }
        .presentationDetents([.medium, .large])
        .presentationDragIndicator(.visible)
    }
}
