import PDFKit
import SwiftUI
#if os(iOS)
import UIKit

/// Transfers a newly created `PDFDocument` from a `.utility` background task to `@MainActor`
/// with exclusive ownership (never shared across threads after transfer).
nonisolated private final class PDFDocumentTransferBox: @unchecked Sendable {
    let document: PDFDocument

    init(_ document: PDFDocument) {
        self.document = document
    }
}

/// Precomputed per-page highlight lookup data (`Sendable` value struct).
nonisolated private struct CachedPageIndex: Sendable {
    let normalizedPage: PDFHighlightMatcher.NormalizedText
    let mappedRanges: [Int: (rawRange: NSRange, normalizedRange: Range<Int>)]
}

/// Background actor that extracts `page.string`, normalizes hyphenation/whitespace, and maps
/// chunk `NSRange`s strictly off `@MainActor` using its own private `PDFDocument` instance.
private actor PDFPageTextIndexer {
    private var loadedURL: URL?
    private var privateDocument: PDFDocument?
    private var cachedPages: [Int: CachedPageIndex] = [:]

    func reset(for url: URL) {
        if loadedURL != url {
            loadedURL = url
            privateDocument = nil
            cachedPages.removeAll()
        }
    }

    func indexPage(
        url: URL,
        pageNumber: Int,
        chunks: [PDFHighlightMatcher.ChunkLookup]
    ) -> CachedPageIndex? {
        if loadedURL != url {
            loadedURL = url
            privateDocument = nil
            cachedPages.removeAll()
        }
        if let existing = cachedPages[pageNumber] {
            return existing
        }
        if privateDocument == nil {
            privateDocument = PDFDocument(url: url)
        }
        guard let doc = privateDocument else { return nil }
        let pageIndex = pageNumber - 1
        guard pageIndex >= 0, pageIndex < doc.pageCount,
              let page = doc.page(at: pageIndex) else {
            return nil
        }
        let rawText = page.string ?? ""
        let normalized = PDFHighlightMatcher.normalize(rawText)
        let mapped = PDFHighlightMatcher.mapChunksOnPage(chunks, normalizedPage: normalized)
        let result = CachedPageIndex(normalizedPage: normalized, mappedRanges: mapped)
        cachedPages[pageNumber] = result
        return result
    }

    func invalidateMappings() {
        cachedPages.removeAll()
    }
}

/// Thin `PDFView` subclass that notifies its coordinator on the first non-empty layout pass
/// so initial blue highlights and scrolling never get lost when `bounds` starts empty.
private final class ObservablePDFView: PDFView {
    var onLayoutWithValidBounds: (() -> Void)?
    private var didReportValidBounds = false

    func resetValidBoundsNotification() {
        didReportValidBounds = false
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        if !didReportValidBounds && bounds.width > 40 && bounds.height > 40 {
            didReportValidBounds = true
            onLayoutWithValidBounds?()
        }
    }
}

/// True live `PDFKit.PDFView` wrapper with async off-main loading, cached per-page matching,
/// O(1) highlight diffing (only updates when `(chunkIndex, wordIndex)` changes),
/// smooth non-jittery auto-scroll, manual pan/zoom detection, and tap-to-seek.
@MainActor
struct LivePDFView: UIViewRepresentable {
    let documentID: UUID
    let pdfURL: URL
    let chunks: [PDFHighlightMatcher.ChunkLookup]
    let chunksVersion: Int
    let activeChunkIndex: Int
    let activeWordIndex: Int?
    let activeWordText: String?
    let activeWordStartFraction: Double
    let autoFollow: Bool
    let snapTrigger: Int
    let bottomContentInset: CGFloat
    let onDocumentLoaded: (Bool) -> Void
    let onUserInteracted: () -> Void
    let onSelectChunk: (Int) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(parent: self)
    }

    func makeUIView(context: Context) -> PDFView {
        let pdfView = ObservablePDFView()
        pdfView.autoScales = true
        pdfView.displayMode = .singlePageContinuous
        pdfView.displayDirection = .vertical
        pdfView.pageShadowsEnabled = true
        pdfView.pageBreakMargins = UIEdgeInsets(top: 12, left: 10, bottom: 12, right: 10)
        pdfView.backgroundColor = .systemGroupedBackground

        let coordinator = context.coordinator
        pdfView.onLayoutWithValidBounds = { [weak coordinator, weak pdfView] in
            guard let coordinator, let pdfView else { return }
            Task { @MainActor in
                coordinator.handleFirstValidLayout(in: pdfView)
            }
        }

        let tapGesture = UITapGestureRecognizer(
            target: coordinator,
            action: #selector(Coordinator.handleTap(_:))
        )
        tapGesture.numberOfTapsRequired = 1
        tapGesture.numberOfTouchesRequired = 1
        tapGesture.cancelsTouchesInView = false
        tapGesture.delegate = coordinator
        pdfView.addGestureRecognizer(tapGesture)

        coordinator.attach(to: pdfView)
        coordinator.update(with: self, in: pdfView)
        return pdfView
    }

    func updateUIView(_ pdfView: PDFView, context: Context) {
        context.coordinator.parent = self
        context.coordinator.attachGestureObserversIfNeeded(in: pdfView)
        context.coordinator.update(with: self, in: pdfView)
    }

    // MARK: - Coordinator

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var parent: LivePDFView

        private weak var pdfView: PDFView?
        private weak var observedScrollView: UIScrollView?
        private var loadedDocumentID: UUID?
        private var loadedPDFURL: URL?
        private var cachedChunksVersion: Int = -1
        private var isDocumentReady = false

        private let pageIndexer = PDFPageTextIndexer()
        private var documentLoadTask: Task<Void, Never>?
        private var pageIndexTasks: [Int: Task<Void, Never>] = [:]
        private var prefetchTasks: Set<Int> = []

        // Per-page & per-chunk caches so word updates are O(1).
        private var chunksByIndex: [Int: PDFHighlightMatcher.ChunkLookup] = [:]
        private var chunksByPage: [Int: [PDFHighlightMatcher.ChunkLookup]] = [:]
        private var pageIndexCache: [Int: CachedPageIndex] = [:]
        private var wordRangesByChunk: [Int: [Int: NSRange]] = [:]

        // Highlight & scroll diff guards.
        private var hasAppliedHighlightForCurrentDocument = false
        private var lastRenderedChunkIndex: Int?
        private var lastRenderedWordIndex: Int?
        private var lastRenderedChunkSelection: PDFSelection?
        private var lastAutoScrolledChunkIndex: Int?
        private var lastSnapTrigger: Int = 0
        private var lastAppliedBottomInset: CGFloat = -1
        private var didPerformInitialScroll = false
        private var needsHighlightAfterLayout = false
        private var isProgrammaticScroll = false
        private var programmaticScrollResetTask: Task<Void, Never>?

        private static let chunkHighlightColor = UIColor.systemBlue.withAlphaComponent(0.18)
        private static let wordHighlightColor = UIColor.systemBlue.withAlphaComponent(0.45)

        init(parent: LivePDFView) {
            self.parent = parent
        }

        deinit {
            programmaticScrollResetTask?.cancel()
            documentLoadTask?.cancel()
            for task in pageIndexTasks.values {
                task.cancel()
            }
        }

        func attach(to pdfView: PDFView) {
            self.pdfView = pdfView
            attachGestureObserversIfNeeded(in: pdfView)
        }

        func attachGestureObserversIfNeeded(in pdfView: PDFView) {
            if observedScrollView != nil {
                return
            }
            guard let scrollView = findInternalScrollView(in: pdfView) else {
                return
            }
            observedScrollView = scrollView
            scrollView.panGestureRecognizer.addTarget(self, action: #selector(handleUserScrollGesture(_:)))
            if let pinch = scrollView.pinchGestureRecognizer {
                pinch.addTarget(self, action: #selector(handleUserScrollGesture(_:)))
            }
        }

        /// Re-applies the current highlight and initial scroll once `PDFView` gets its first non-empty bounds.
        func handleFirstValidLayout(in pdfView: PDFView) {
            guard isDocumentReady, pdfView.document != nil else {
                needsHighlightAfterLayout = true
                return
            }
            needsHighlightAfterLayout = false
            hasAppliedHighlightForCurrentDocument = false
            didPerformInitialScroll = false
            lastRenderedChunkIndex = nil
            lastRenderedWordIndex = nil
            lastRenderedChunkSelection = nil

            updateHighlightAndScroll(
                activeChunkIndex: parent.activeChunkIndex,
                activeWordIndex: parent.activeWordIndex,
                activeWordText: parent.activeWordText,
                activeWordStartFraction: parent.activeWordStartFraction,
                autoFollow: parent.autoFollow,
                snapTrigger: parent.snapTrigger,
                in: pdfView
            )
        }

        func update(with view: LivePDFView, in pdfView: PDFView) {
            let needsChunkRebuild = (cachedChunksVersion != view.chunksVersion) || (loadedDocumentID != view.documentID)
            if needsChunkRebuild {
                cachedChunksVersion = view.chunksVersion
                chunksByIndex = Dictionary(uniqueKeysWithValues: view.chunks.map { ($0.index, $0) })
                chunksByPage = Dictionary(grouping: view.chunks, by: \.pageNumber)
                pageIndexCache.removeAll()
                wordRangesByChunk.removeAll()
                resetAppliedHighlightState()
                let indexer = pageIndexer
                Task.detached(priority: .utility) {
                    await indexer.invalidateMappings()
                }
            }

            let needsDocumentReload = (loadedDocumentID != view.documentID) || (loadedPDFURL != view.pdfURL)
            if needsDocumentReload {
                loadDocumentAsync(
                    documentID: view.documentID,
                    pdfURL: view.pdfURL,
                    initialChunkIndex: view.activeChunkIndex,
                    in: pdfView
                )
            }

            applyBottomInset(view.bottomContentInset, in: pdfView)

            // Never record or apply highlights before the PDFDocument is actually mounted on pdfView.
            guard isDocumentReady, pdfView.document != nil else { return }

            updateHighlightAndScroll(
                activeChunkIndex: view.activeChunkIndex,
                activeWordIndex: view.activeWordIndex,
                activeWordText: view.activeWordText,
                activeWordStartFraction: view.activeWordStartFraction,
                autoFollow: view.autoFollow,
                snapTrigger: view.snapTrigger,
                in: pdfView
            )
        }

        private func resetAppliedHighlightState() {
            hasAppliedHighlightForCurrentDocument = false
            lastRenderedChunkIndex = nil
            lastRenderedWordIndex = nil
            lastRenderedChunkSelection = nil
        }

        // MARK: - Async Off-Main Document & Page Loading

        private func loadDocumentAsync(
            documentID: UUID,
            pdfURL: URL,
            initialChunkIndex: Int,
            in pdfView: PDFView
        ) {
            documentLoadTask?.cancel()
            for task in pageIndexTasks.values {
                task.cancel()
            }
            pageIndexTasks.removeAll()
            prefetchTasks.removeAll()

            loadedDocumentID = documentID
            loadedPDFURL = pdfURL
            isDocumentReady = false
            pageIndexCache.removeAll()
            wordRangesByChunk.removeAll()
            resetAppliedHighlightState()
            lastAutoScrolledChunkIndex = nil
            didPerformInitialScroll = false
            needsHighlightAfterLayout = pdfView.bounds.width <= 40 || pdfView.bounds.height <= 40
            (pdfView as? ObservablePDFView)?.resetValidBoundsNotification()

            parent.onDocumentLoaded(false)

            let initialPageNumber = chunksByIndex[initialChunkIndex]?.pageNumber ?? 1
            let initialPageChunks = chunksByPage[initialPageNumber] ?? []

            documentLoadTask = Task { @MainActor [weak self, weak pdfView] in
                let loadedResult: (PDFDocumentTransferBox, CachedPageIndex?)? = await Task.detached(priority: .utility) {
                    guard let doc = PDFDocument(url: pdfURL) else { return nil }
                    var initialCache: CachedPageIndex?
                    // Only pre-index if chunks are already available; otherwise avoid caching an empty lookup map.
                    if !initialPageChunks.isEmpty {
                        let pageIndex = initialPageNumber - 1
                        if pageIndex >= 0, pageIndex < doc.pageCount, let page = doc.page(at: pageIndex) {
                            let raw = page.string ?? ""
                            let normalized = PDFHighlightMatcher.normalize(raw)
                            let mapped = PDFHighlightMatcher.mapChunksOnPage(initialPageChunks, normalizedPage: normalized)
                            initialCache = CachedPageIndex(normalizedPage: normalized, mappedRanges: mapped)
                        }
                    }
                    return (PDFDocumentTransferBox(doc), initialCache)
                }.value

                guard let self, let pdfView, !Task.isCancelled else { return }
                guard self.loadedDocumentID == documentID, self.loadedPDFURL == pdfURL else { return }

                if let (box, initialCache) = loadedResult {
                    pdfView.document = box.document
                    pdfView.autoScales = true
                    self.attachGestureObserversIfNeeded(in: pdfView)
                    self.applyBottomInset(self.parent.bottomContentInset, in: pdfView)

                    if let initialCache {
                        self.pageIndexCache[initialPageNumber] = initialCache
                    }
                    self.isDocumentReady = true
                    self.resetAppliedHighlightState()
                    self.didPerformInitialScroll = false
                    self.parent.onDocumentLoaded(true)

                    if pdfView.bounds.width <= 40 || pdfView.bounds.height <= 40 {
                        self.needsHighlightAfterLayout = true
                    }

                    // Immediately apply initial blue highlight & scroll for the current chunk/word.
                    self.updateHighlightAndScroll(
                        activeChunkIndex: self.parent.activeChunkIndex,
                        activeWordIndex: self.parent.activeWordIndex,
                        activeWordText: self.parent.activeWordText,
                        activeWordStartFraction: self.parent.activeWordStartFraction,
                        autoFollow: self.parent.autoFollow,
                        snapTrigger: self.parent.snapTrigger,
                        in: pdfView
                    )
                    self.prefetchAdjacentPageIfNeeded(after: initialPageNumber, pageCount: box.document.pageCount)
                } else {
                    self.isDocumentReady = false
                    self.parent.onDocumentLoaded(true)
                }
            }
        }

        private func schedulePageIndexIfNeeded(pageNumber: Int, pageCount: Int) {
            guard pageNumber >= 1, pageNumber <= pageCount else { return }
            if pageIndexCache[pageNumber] != nil || pageIndexTasks[pageNumber] != nil {
                return
            }
            guard let url = loadedPDFURL else { return }
            let pageChunks = chunksByPage[pageNumber] ?? []
            guard !pageChunks.isEmpty else { return }
            let indexer = pageIndexer

            pageIndexTasks[pageNumber] = Task { @MainActor [weak self] in
                let result = await Task.detached(priority: .utility) {
                    await indexer.indexPage(url: url, pageNumber: pageNumber, chunks: pageChunks)
                }.value

                guard let self, !Task.isCancelled else { return }
                self.pageIndexTasks.removeValue(forKey: pageNumber)
                guard self.loadedPDFURL == url, let result else { return }

                self.pageIndexCache[pageNumber] = result

                // If the active chunk is on this page and wasn't highlighted yet, apply highlight immediately.
                if let pdfView = self.pdfView,
                   pdfView.document != nil,
                   let activeChunk = self.chunksByIndex[self.parent.activeChunkIndex],
                   activeChunk.pageNumber == pageNumber {
                    self.resetAppliedHighlightState()
                    self.updateHighlightAndScroll(
                        activeChunkIndex: self.parent.activeChunkIndex,
                        activeWordIndex: self.parent.activeWordIndex,
                        activeWordText: self.parent.activeWordText,
                        activeWordStartFraction: self.parent.activeWordStartFraction,
                        autoFollow: self.parent.autoFollow,
                        snapTrigger: self.parent.snapTrigger,
                        in: pdfView
                    )
                }
            }
        }

        private func prefetchAdjacentPageIfNeeded(after pageNumber: Int, pageCount: Int) {
            let nextPage = pageNumber + 1
            if nextPage <= pageCount && !prefetchTasks.contains(nextPage) {
                prefetchTasks.insert(nextPage)
                schedulePageIndexIfNeeded(pageNumber: nextPage, pageCount: pageCount)
            }
        }

        // MARK: - Highlighting & Smooth Auto-Scroll

        private func applyBottomInset(_ bottomInset: CGFloat, in pdfView: PDFView) {
            guard let scrollView = observedScrollView ?? findInternalScrollView(in: pdfView) else { return }
            observedScrollView = scrollView
            guard abs(lastAppliedBottomInset - bottomInset) > 0.5 else { return }
            lastAppliedBottomInset = bottomInset

            var contentInset = scrollView.contentInset
            contentInset.bottom = bottomInset
            scrollView.contentInset = contentInset

            var indicatorInset = scrollView.verticalScrollIndicatorInsets
            indicatorInset.bottom = bottomInset
            scrollView.verticalScrollIndicatorInsets = indicatorInset
        }

        private func updateHighlightAndScroll(
            activeChunkIndex: Int,
            activeWordIndex: Int?,
            activeWordText: String?,
            activeWordStartFraction: Double,
            autoFollow: Bool,
            snapTrigger: Int,
            in pdfView: PDFView
        ) {
            guard let pdfDocument = pdfView.document else {
                // Never mark a chunk/word as applied while pdfView.document is nil.
                resetAppliedHighlightState()
                return
            }

            let shouldForceSnap = (snapTrigger != lastSnapTrigger)
            let isSameHighlight = hasAppliedHighlightForCurrentDocument
                && (lastRenderedChunkIndex == activeChunkIndex)
                && (lastRenderedWordIndex == activeWordIndex)

            // Fast O(1) early exit — zero PDFKit work if highlight, document flag, and scroll are up to date.
            if isSameHighlight && !shouldForceSnap && didPerformInitialScroll && !needsHighlightAfterLayout {
                return
            }

            guard let chunk = chunksByIndex[activeChunkIndex] else {
                if hasAppliedHighlightForCurrentDocument || lastRenderedChunkIndex != nil {
                    pdfView.highlightedSelections = nil
                    resetAppliedHighlightState()
                }
                return
            }

            let pageIndex = chunk.pageNumber - 1
            guard pageIndex >= 0, pageIndex < pdfDocument.pageCount,
                  let page = pdfDocument.page(at: pageIndex) else {
                return
            }

            // Use cached per-page index if available; otherwise compute asynchronously off @MainActor.
            guard let cachedPage = pageIndexCache[chunk.pageNumber] else {
                schedulePageIndexIfNeeded(pageNumber: chunk.pageNumber, pageCount: pdfDocument.pageCount)
                if shouldForceSnap {
                    lastSnapTrigger = snapTrigger
                }
                // Still scroll smoothly to the page while text indexing finishes in background.
                if autoFollow
                    && pdfView.bounds.height > 40
                    && (shouldForceSnap || lastAutoScrolledChunkIndex != chunk.index || !didPerformInitialScroll) {
                    scrollToRectIfNeeded(
                        page.bounds(for: .cropBox),
                        on: page,
                        in: pdfView,
                        forceCenter: shouldForceSnap || !didPerformInitialScroll
                    )
                    lastAutoScrolledChunkIndex = chunk.index
                    didPerformInitialScroll = true
                }
                return
            }

            guard let chunkMatch = cachedPage.mappedRanges[chunk.index] else {
                if lastRenderedChunkIndex != chunk.index {
                    pdfView.highlightedSelections = nil
                    resetAppliedHighlightState()
                }
                return
            }

            // Update PDF highlights whenever `(chunkIndex, wordIndex)` changes or highlight wasn't applied yet.
            if !isSameHighlight || needsHighlightAfterLayout {
                let isNewChunk = (lastRenderedChunkIndex != chunk.index)
                let chunkSelection: PDFSelection?
                if isNewChunk || lastRenderedChunkSelection == nil {
                    let selection = page.selection(for: chunkMatch.rawRange)
                    selection?.color = Self.chunkHighlightColor
                    chunkSelection = selection
                    lastRenderedChunkSelection = selection
                } else {
                    chunkSelection = lastRenderedChunkSelection
                }

                var selections: [PDFSelection] = []
                if let chunkSelection {
                    selections.append(chunkSelection)
                }

                if let activeWordIndex, let activeWordText {
                    let wordRange = cachedOrMatchedWordRange(
                        chunkIndex: chunk.index,
                        wordIndex: activeWordIndex,
                        wordText: activeWordText,
                        expectedStartFraction: activeWordStartFraction,
                        chunkNormRange: chunkMatch.normalizedRange,
                        normalizedPage: cachedPage.normalizedPage
                    )
                    if let wordRange, let wordSelection = page.selection(for: wordRange) {
                        wordSelection.color = Self.wordHighlightColor
                        selections.append(wordSelection)
                    }
                }

                pdfView.highlightedSelections = selections.isEmpty ? nil : selections
                // Record as applied ONLY after a non-empty highlight selection is actually placed on pdfView.
                if !selections.isEmpty {
                    hasAppliedHighlightForCurrentDocument = true
                    lastRenderedChunkIndex = chunk.index
                    lastRenderedWordIndex = activeWordIndex
                    if pdfView.bounds.width > 40 && pdfView.bounds.height > 40 {
                        needsHighlightAfterLayout = false
                    }
                }
            }

            // Prefetch next page index quietly in the background.
            prefetchAdjacentPageIfNeeded(after: chunk.pageNumber, pageCount: pdfDocument.pageCount)

            if shouldForceSnap {
                lastSnapTrigger = snapTrigger
            }

            let isNewScrollChunk = (lastAutoScrolledChunkIndex != chunk.index)
            if autoFollow
                && pdfView.bounds.height > 40
                && (shouldForceSnap || isNewScrollChunk || !didPerformInitialScroll) {
                let selectionForBounds = lastRenderedChunkSelection ?? page.selection(for: chunkMatch.rawRange)
                let rect = selectionForBounds?.bounds(for: page) ?? page.bounds(for: .cropBox)
                let forceCenter = shouldForceSnap || !didPerformInitialScroll

                scrollToRectIfNeeded(
                    rect,
                    on: page,
                    in: pdfView,
                    forceCenter: forceCenter
                )
                lastAutoScrolledChunkIndex = chunk.index
                didPerformInitialScroll = true
            }
        }

        private func cachedOrMatchedWordRange(
            chunkIndex: Int,
            wordIndex: Int,
            wordText: String,
            expectedStartFraction: Double,
            chunkNormRange: Range<Int>,
            normalizedPage: PDFHighlightMatcher.NormalizedText
        ) -> NSRange? {
            if let cached = wordRangesByChunk[chunkIndex]?[wordIndex] {
                return cached
            }
            guard let matched = PDFHighlightMatcher.matchWord(
                wordText,
                expectedStartFraction: expectedStartFraction,
                inChunkRange: chunkNormRange,
                normalizedPage: normalizedPage
            ) else {
                return nil
            }
            wordRangesByChunk[chunkIndex, default: [:]][wordIndex] = matched
            return matched
        }

        // MARK: - Gesture Handlers

        @objc func handleUserScrollGesture(_ recognizer: UIGestureRecognizer) {
            guard recognizer.state == .began || recognizer.state == .changed else { return }
            guard !isProgrammaticScroll else { return }
            if parent.autoFollow {
                parent.onUserInteracted()
            }
        }

        @objc func handleTap(_ recognizer: UITapGestureRecognizer) {
            guard recognizer.state == .ended,
                  let pdfView,
                  let pdfDocument = pdfView.document else {
                return
            }

            let viewPoint = recognizer.location(in: pdfView)
            guard let page = pdfView.page(for: viewPoint, nearest: false) else { return }
            let pageIndex = pdfDocument.index(for: page)
            guard pageIndex != NSNotFound else { return }
            let pageNumber = pageIndex + 1

            let pagePoint = pdfView.convert(viewPoint, to: page)
            let charIndex = page.characterIndex(at: pagePoint)
            guard charIndex != NSNotFound else { return }

            let cachedPage: CachedPageIndex
            if let existing = pageIndexCache[pageNumber] {
                cachedPage = existing
            } else {
                // Only compute inline on an explicit user tap if the page wasn't prefetched yet.
                let raw = page.string ?? ""
                let normalized = PDFHighlightMatcher.normalize(raw)
                let mapped = PDFHighlightMatcher.mapChunksOnPage(chunksByPage[pageNumber] ?? [], normalizedPage: normalized)
                let computed = CachedPageIndex(normalizedPage: normalized, mappedRanges: mapped)
                pageIndexCache[pageNumber] = computed
                cachedPage = computed
            }

            if let chunkIndex = PDFHighlightMatcher.findChunkIndex(forCharacterIndex: charIndex, in: cachedPage.mappedRanges) {
                parent.onSelectChunk(chunkIndex)
            }
        }

        nonisolated func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            true
        }

        // MARK: - Smooth Viewport Scrolling

        private func scrollToRectIfNeeded(
            _ pageRect: CGRect,
            on page: PDFPage,
            in pdfView: PDFView,
            forceCenter: Bool
        ) {
            guard pageRect.isFinite, !pageRect.isEmpty else { return }

            let viewBounds = pdfView.bounds
            guard viewBounds.height > 40 else { return }
            let effectiveHeight = max(120, viewBounds.height - lastAppliedBottomInset)
            let rectInView = pdfView.convert(pageRect, from: page)

            // Middle 60% band of the unobstructed viewport (20% top, 20% bottom).
            let safeTop = effectiveHeight * 0.20
            let safeBottom = effectiveHeight * 0.80
            let isComfortablyVisible = rectInView.minY >= safeTop && rectInView.maxY <= safeBottom

            if !forceCenter && isComfortablyVisible {
                return
            }

            markProgrammaticScroll()

            if let scrollView = observedScrollView ?? findInternalScrollView(in: pdfView) {
                observedScrollView = scrollView
                let rectInScroll = scrollView.convert(rectInView, from: pdfView)
                let targetOffsetY = rectInScroll.midY - (effectiveHeight * 0.42)
                let minY = -scrollView.adjustedContentInset.top
                let maxY = max(minY, scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom)
                let clampedY = min(maxY, max(minY, targetOffsetY))
                let targetOffset = CGPoint(x: scrollView.contentOffset.x, y: clampedY)
                scrollView.setContentOffset(targetOffset, animated: true)
            } else {
                let padded = pageRect.insetBy(dx: -16, dy: -60)
                pdfView.go(to: padded, on: page)
            }
        }

        private func markProgrammaticScroll() {
            isProgrammaticScroll = true
            programmaticScrollResetTask?.cancel()
            programmaticScrollResetTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .milliseconds(550))
                guard !Task.isCancelled else { return }
                self?.isProgrammaticScroll = false
            }
        }

        private func findInternalScrollView(in view: UIView) -> UIScrollView? {
            if let scrollView = view as? UIScrollView {
                return scrollView
            }
            for subview in view.subviews {
                if let found = findInternalScrollView(in: subview) {
                    return found
                }
            }
            return nil
        }
    }
}

private extension CGRect {
    var isFinite: Bool {
        origin.x.isFinite && origin.y.isFinite && size.width.isFinite && size.height.isFinite
    }
}
#endif
