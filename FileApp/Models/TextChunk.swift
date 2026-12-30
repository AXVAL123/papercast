import Foundation

/// Value-type record for a single narration chunk stored in `Documents/Episodes/<id>/chunks.json`.
/// Keeping chunks out of SwiftData eliminates cascade-delete lag and main-thread sorting overhead.
nonisolated struct ChunkRecord: Codable, Identifiable, Equatable, Sendable {
    var index: Int
    var pageNumber: Int
    var text: String
    var startTime: TimeInterval
    var duration: TimeInterval
    var isRendered: Bool

    var id: Int { index }
    var endTime: TimeInterval { startTime + duration }

    init(
        index: Int,
        pageNumber: Int,
        text: String,
        startTime: TimeInterval = 0,
        duration: TimeInterval = 0,
        isRendered: Bool = false
    ) {
        self.index = index
        self.pageNumber = pageNumber
        self.text = text
        self.startTime = startTime
        self.duration = duration
        self.isRendered = isRendered
    }
}

/// Complete episode timeline persisted atomically alongside `source.pdf` and `episode.m4a`.
nonisolated struct EpisodeTimeline: Codable, Sendable {
    var documentID: UUID
    var sampleRate: Double
    var totalFrames: Int64
    /// Relative filenames inside `Documents/Episodes/<id>/` (typically `["episode.m4a"]`).
    var audioSegments: [String]
    var chunks: [ChunkRecord]

    var renderedChunkCount: Int {
        chunks.reduce(0) { $0 + ($1.isRendered ? 1 : 0) }
    }

    var totalDuration: TimeInterval {
        guard sampleRate > 0 else {
            return chunks.reduce(0) { $0 + $1.duration }
        }
        return Double(totalFrames) / sampleRate
    }

    init(
        documentID: UUID,
        sampleRate: Double = 24_000,
        totalFrames: Int64 = 0,
        audioSegments: [String] = [],
        chunks: [ChunkRecord] = []
    ) {
        self.documentID = documentID
        self.sampleRate = sampleRate
        self.totalFrames = totalFrames
        self.audioSegments = audioSegments
        self.chunks = chunks
    }
}
