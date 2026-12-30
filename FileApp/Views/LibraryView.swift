import SwiftData
import SwiftUI
import UniformTypeIdentifiers

struct LibraryView: View {
    @Environment(\.modelContext) private var modelContext
    @Query(sort: \AudioDocument.createdAt, order: .reverse) private var documents: [AudioDocument]

    let settings: AppSettings
    let renderer: EpisodeRenderer
    let player: PodcastAudioPlayer

    private let notificationManager = NotificationManager.shared

    @State private var isShowingImporter = false
    @State private var isShowingSettings = false
    @State private var presentedDocument: AudioDocument?
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Group {
                if documents.isEmpty {
                    emptyStateView
                } else {
                    documentListView
                }
            }
            .navigationTitle("Library")
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        isShowingSettings = true
                    } label: {
                        Image(systemName: "gearshape")
                    }
                    .accessibilityLabel("Settings")
                }

                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        isShowingImporter = true
                    } label: {
                        Image(systemName: "doc.badge.plus")
                    }
                    .accessibilityLabel("Import PDF")
                }
            }
            .safeAreaInset(edge: .bottom) {
                if let activeDoc = player.activeDocument, activeDoc.isPlayable {
                    miniPlayerBar(for: activeDoc)
                        .transition(.move(edge: .bottom).combined(with: .opacity))
                }
            }
            .fileImporter(
                isPresented: $isShowingImporter,
                allowedContentTypes: [.pdf],
                allowsMultipleSelection: false
            ) { result in
                handleImport(result)
            }
            .sheet(isPresented: $isShowingSettings) {
                SettingsView(settings: settings, renderer: renderer, player: player)
            }
            .sheet(item: $presentedDocument) { doc in
                PlayerView(document: doc, player: player, renderer: renderer, settings: settings)
            }
            .alert("Import Error", isPresented: Binding(
                get: { errorMessage != nil },
                set: { if !$0 { errorMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(errorMessage ?? "")
            }
            .onChange(of: notificationManager.pendingDocumentID, initial: true) { _, _ in
                routePendingNotificationIfNeeded()
            }
            .onChange(of: documents.count) { _, _ in
                routePendingNotificationIfNeeded()
            }
        }
        .animation(.spring(response: 0.32, dampingFraction: 0.86), value: player.activeDocument?.id)
    }

    private var emptyStateView: some View {
        ContentUnavailableView {
            Label("No Podcast Episodes", systemImage: "waveform.and.magnifyingglass")
        } description: {
            Text("Import a PDF document to turn it into an offline, AI-narrated podcast episode.")
        } actions: {
            Button {
                isShowingImporter = true
            } label: {
                Label("Import PDF", systemImage: "doc.badge.plus")
                    .font(.headline)
                    .padding(.horizontal, 8)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    private var documentListView: some View {
        List {
            ForEach(documents) { document in
                let isRenderingThis = renderer.isRendering(documentID: document.id)
                let liveRendered = isRenderingThis ? renderer.renderedChunkCount : document.renderedChunkCount
                let liveTotal = isRenderingThis ? renderer.totalChunkCount : document.totalChunkCount
                let liveProgress = renderer.progressFraction(for: document)

                DocumentRowView(
                    document: document,
                    isActive: player.activeDocument?.id == document.id,
                    isPlaying: player.activeDocument?.id == document.id && player.isPlaying,
                    isRendering: isRenderingThis,
                    renderedCount: liveRendered,
                    totalCount: liveTotal,
                    progress: liveProgress,
                    onTap: { handleRowTap(document) },
                    onPrimaryAction: { handlePrimaryAction(document) }
                )
                .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                    Button(role: .destructive) {
                        deleteDocument(document)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
                .swipeActions(edge: .leading, allowsFullSwipe: false) {
                    Button {
                        reRenderDocument(document)
                    } label: {
                        Label("Re-render", systemImage: "arrow.clockwise")
                    }
                    .tint(.blue)
                }
                .contextMenu {
                    if document.isPlayable {
                        Button {
                            openPlayerAndPlay(document)
                        } label: {
                            Label("Play Episode", systemImage: "play.fill")
                        }
                    } else if isRenderingThis {
                        Button {
                            renderer.pauseRendering(for: document, modelContext: modelContext)
                        } label: {
                            Label("Pause Generation", systemImage: "pause.circle")
                        }
                    } else {
                        Button {
                            renderer.startRendering(document: document, modelContext: modelContext, settings: settings)
                        } label: {
                            Label("Resume Generation", systemImage: "arrow.down.circle")
                        }
                    }

                    Button {
                        reRenderDocument(document)
                    } label: {
                        Label("Re-render with Current Settings", systemImage: "arrow.clockwise")
                    }

                    Divider()

                    Button(role: .destructive) {
                        deleteDocument(document)
                    } label: {
                        Label("Delete", systemImage: "trash")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }

    private func miniPlayerBar(for document: AudioDocument) -> some View {
        Button {
            presentedDocument = document
        } label: {
            VStack(spacing: 0) {
                MiniPlayerProgressBar(clock: player.clock)

                HStack(spacing: 12) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(Color.accentColor.gradient)
                            .frame(width: 42, height: 42)
                        Image(systemName: "waveform")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.white)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        Text(document.title)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)

                        HStack(spacing: 6) {
                            Text("Page \(player.currentPageNumber)")
                            Text(verbatim: "•")
                            MiniPlayerTimeLabel(clock: player.clock)
                        }
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }

                    Spacer(minLength: 4)

                    Button {
                        player.togglePlayPause()
                    } label: {
                        Image(systemName: player.isPlaying ? "pause.fill" : "play.fill")
                            .font(.title3)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(player.isPlaying ? "Pause" : "Play")

                    Button {
                        player.skip(by: 15)
                    } label: {
                        Image(systemName: "goforward.15")
                            .font(.title3)
                            .frame(width: 36, height: 36)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Skip forward 15 seconds")
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 10)
            }
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
            )
            .shadow(color: .black.opacity(0.08), radius: 10, y: 4)
            .padding(.horizontal, 12)
            .padding(.bottom, 6)
        }
        .buttonStyle(.plain)
    }

    // MARK: - Actions

    private func handleImport(_ result: Result<[URL], Error>) {
        switch result {
        case .success(let urls):
            guard let url = urls.first else { return }
            notificationManager.requestAuthorizationIfNeededInBackground()
            Task { @MainActor in
                do {
                    _ = try await renderer.importAndRender(
                        from: url,
                        modelContext: modelContext,
                        settings: settings
                    )
                } catch {
                    errorMessage = error.localizedDescription
                }
            }
        case .failure(let error):
            errorMessage = error.localizedDescription
        }
    }

    private func handleRowTap(_ document: AudioDocument) {
        if document.isPlayable {
            openPlayerAndPlay(document, preservePauseIfAlreadyActive: true)
        } else {
            if !renderer.isRendering(documentID: document.id) && document.renderStatus == .pending {
                renderer.startRendering(document: document, modelContext: modelContext, settings: settings)
            }
            presentedDocument = document
        }
    }

    private func handlePrimaryAction(_ document: AudioDocument) {
        if document.isPlayable {
            openPlayerAndPlay(document)
        } else if renderer.isRendering(documentID: document.id) {
            renderer.pauseRendering(for: document, modelContext: modelContext)
        } else {
            renderer.startRendering(document: document, modelContext: modelContext, settings: settings)
            presentedDocument = document
        }
    }

    private func openPlayerAndPlay(_ document: AudioDocument, preservePauseIfAlreadyActive: Bool = false) {
        guard document.isPlayable else { return }
        if player.activeDocument?.id != document.id {
            player.loadAndPlay(document: document)
        } else if !player.isPlaying && !preservePauseIfAlreadyActive {
            player.play()
        }
        presentedDocument = document
    }

    private func reRenderDocument(_ document: AudioDocument) {
        if player.activeDocument?.id == document.id {
            player.stop()
        }
        Task { @MainActor in
            await renderer.reRender(document: document, modelContext: modelContext, settings: settings)
        }
    }

    private func routePendingNotificationIfNeeded() {
        guard let targetID = notificationManager.pendingDocumentID else { return }
        if let doc = documents.first(where: { $0.id == targetID }) {
            _ = notificationManager.consumePendingDocumentID()
            if doc.isPlayable {
                openPlayerAndPlay(doc, preservePauseIfAlreadyActive: true)
            } else {
                presentedDocument = doc
            }
            return
        }

        // Fallback fetch directly from SwiftData in case @Query hasn't refreshed yet.
        let descriptor = FetchDescriptor<AudioDocument>(predicate: #Predicate { $0.id == targetID })
        if let doc = try? modelContext.fetch(descriptor).first {
            _ = notificationManager.consumePendingDocumentID()
            if doc.isPlayable {
                openPlayerAndPlay(doc, preservePauseIfAlreadyActive: true)
            } else {
                presentedDocument = doc
            }
        }
    }

    /// Zero-lag deletion: cancel render, stop player, remove single SwiftData record immediately
    /// for 120 fps swipe animation, then remove `Documents/Episodes/<id>/` off `@MainActor`.
    private func deleteDocument(_ document: AudioDocument) {
        let docID = document.id
        let episodeFolderURL = AppFileStore.episodeDirectoryURL(for: docID)

        renderer.cancelForDeletion(documentID: docID)
        if player.activeDocument?.id == docID {
            player.stop()
        }
        if presentedDocument?.id == docID {
            presentedDocument = nil
        }

        modelContext.delete(document)
        try? modelContext.save()

        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: episodeFolderURL)
        }
    }
}

// MARK: - Isolated Mini-Player Clock Views

private struct MiniPlayerProgressBar: View {
    let clock: PlaybackClock

    var body: some View {
        ProgressView(value: clock.duration > 0 ? min(1, max(0, clock.currentTime / clock.duration)) : 0)
            .tint(.accentColor)
            .scaleEffect(x: 1, y: 0.6, anchor: .center)
    }
}

private struct MiniPlayerTimeLabel: View {
    let clock: PlaybackClock

    var body: some View {
        Text(verbatim: "\(FormattingHelpers.formatDuration(clock.currentTime)) / \(FormattingHelpers.formatDuration(clock.duration))")
            .monospacedDigit()
    }
}

// MARK: - Document Row

private struct DocumentRowView: View {
    let document: AudioDocument
    let isActive: Bool
    let isPlaying: Bool
    let isRendering: Bool
    let renderedCount: Int
    let totalCount: Int
    let progress: Double
    let onTap: () -> Void
    let onPrimaryAction: () -> Void

    var body: some View {
        HStack(spacing: 14) {
            ZStack(alignment: .bottomTrailing) {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(isActive ? Color.accentColor.gradient : Color.blue.opacity(0.14).gradient)
                    .frame(width: 52, height: 52)
                    .overlay {
                        Image(systemName: isPlaying ? "waveform" : "doc.text.fill")
                            .font(.title3)
                            .foregroundStyle(isActive ? Color.white : Color.accentColor)
                    }

                Text(verbatim: document.languageCode.uppercased())
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1.5)
                    .background(Color.black.opacity(0.68), in: Capsule())
                    .offset(x: 4, y: 4)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text(verbatim: document.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                    .lineLimit(2)

                HStack(spacing: 6) {
                    statusLabel
                    if document.totalDuration > 0 && document.isPlayable {
                        Text(verbatim: "•")
                        Text(verbatim: FormattingHelpers.formatDuration(document.totalDuration))
                            .monospacedDigit()
                    }
                    if document.pageCount > 0 {
                        Text(verbatim: "•")
                        Text("\(document.pageCount) p")
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)

                if !document.isPlayable && totalCount > 0 {
                    ProgressView(value: progress)
                        .tint(document.renderStatus == .failed ? .red : .orange)
                } else if document.playbackProgress > 0 {
                    ProgressView(value: document.playbackProgress)
                        .tint(.accentColor)
                }

                if let error = document.lastErrorMessage, document.renderStatus == .failed {
                    Text(verbatim: error)
                        .font(.caption2)
                        .foregroundStyle(.red)
                        .lineLimit(2)
                }
            }

            Spacer(minLength: 4)

            Button(action: onPrimaryAction) {
                Image(systemName: trailingIconName)
                    .font(.title2)
                    .foregroundStyle(trailingIconColor)
                    .frame(width: 34, height: 34)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(trailingAccessibilityLabel)
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
        .onTapGesture(perform: onTap)
    }

    @ViewBuilder
    private var statusLabel: some View {
        switch document.renderStatus {
        case .completed:
            Text(document.engineUsedRaw == TTSEngineKind.phonon.rawValue ? "Neural" : "Ready")
                .foregroundStyle(.green)
        case .rendering:
            if totalCount > 0 {
                Text("\(renderedCount)/\(totalCount) (\(FormattingHelpers.formatPercent(progress)))")
                    .foregroundStyle(.orange)
                    .monospacedDigit()
            } else {
                Text("Preparing…")
                    .foregroundStyle(.orange)
            }
        case .extracting:
            Text("Analyzing PDF…")
                .foregroundStyle(.orange)
        case .finalizing:
            Text("Finalizing…")
                .foregroundStyle(.orange)
        case .paused:
            if totalCount > 0 {
                Text("Paused \(renderedCount)/\(totalCount) (\(FormattingHelpers.formatPercent(progress)))")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            } else {
                Text("Paused")
                    .foregroundStyle(.secondary)
            }
        case .failed:
            Text("Failed")
                .foregroundStyle(.red)
        case .pending:
            Text("Queued")
                .foregroundStyle(.secondary)
        }
    }

    private var trailingIconName: String {
        if document.isPlayable {
            return isPlaying ? "pause.circle.fill" : "play.circle.fill"
        }
        if isRendering {
            return "pause.circle.fill"
        }
        if document.renderStatus == .failed {
            return "arrow.clockwise.circle.fill"
        }
        return "arrow.down.circle.fill"
    }

    private var trailingAccessibilityLabel: LocalizedStringKey {
        if document.isPlayable {
            return isPlaying ? "Pause" : "Play Episode"
        }
        if isRendering {
            return "Pause Generation"
        }
        if document.renderStatus == .failed {
            return "Retry Generation"
        }
        return "Resume Generation"
    }

    private var trailingIconColor: Color {
        if document.isPlayable {
            return .accentColor
        }
        if document.renderStatus == .failed {
            return .red
        }
        return .orange
    }
}
