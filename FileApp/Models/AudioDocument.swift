import Foundation
import SwiftData

nonisolated enum RenderStatus: String, Codable, CaseIterable, Sendable {
    case pending
    case extracting
    case rendering
    case paused
    case finalizing
    case completed
    case failed

    var displayName: String {
        switch self {
        case .pending: String(localized: "Queued")
        case .extracting: String(localized: "Analyzing PDF")
        case .rendering: String(localized: "Generating audio")
        case .paused: String(localized: "Paused")
        case .finalizing: String(localized: "Finalizing episode")
        case .completed: String(localized: "Ready")
        case .failed: String(localized: "Failed")
        }
    }

    var isActive: Bool {
        switch self {
        case .extracting, .rendering, .finalizing: true
        default: false
        }
    }
}

/// Lightweight single-record SwiftData entity.
/// Chunk text and timings live in `Documents/Episodes/<id>/chunks.json` for zero-lag deletion.
@Model
final class AudioDocument {
    @Attribute(.unique) var id: UUID
    var title: String
    var author: String
    /// Relative path to `Documents/Episodes/<id>/source.pdf`.
    var pdfFilePath: String
    /// Relative path to `Documents/Episodes/<id>/episode.m4a` once completed.
    var episodeAudioPath: String?
    /// Relative path to `Documents/Episodes/<id>/chunks.json`.
    var chunksFilePath: String?
    /// ISO language code (`"en"`, `"de"`, etc.).
    var languageCode: String
    var createdAt: Date
    var totalDuration: TimeInterval
    var lastPlaybackTime: TimeInterval
    var renderStatusRaw: String
    var renderedChunkCount: Int
    var totalChunkCount: Int
    var pageCount: Int
    var lastErrorMessage: String?
    var engineUsedRaw: String?

    init(
        id: UUID = UUID(),
        title: String,
        author: String = "",
        pdfFilePath: String,
        episodeAudioPath: String? = nil,
        chunksFilePath: String? = nil,
        languageCode: String = "en",
        createdAt: Date = .now,
        totalDuration: TimeInterval = 0,
        lastPlaybackTime: TimeInterval = 0,
        renderStatus: RenderStatus = .pending,
        renderedChunkCount: Int = 0,
        totalChunkCount: Int = 0,
        pageCount: Int = 0,
        lastErrorMessage: String? = nil,
        engineUsedRaw: String? = nil
    ) {
        self.id = id
        self.title = title
        self.author = author
        self.pdfFilePath = pdfFilePath
        self.episodeAudioPath = episodeAudioPath
        self.chunksFilePath = chunksFilePath
        self.languageCode = languageCode
        self.createdAt = createdAt
        self.totalDuration = totalDuration
        self.lastPlaybackTime = lastPlaybackTime
        self.renderStatusRaw = renderStatus.rawValue
        self.renderedChunkCount = renderedChunkCount
        self.totalChunkCount = totalChunkCount
        self.pageCount = pageCount
        self.lastErrorMessage = lastErrorMessage
        self.engineUsedRaw = engineUsedRaw
    }

    var renderStatus: RenderStatus {
        get { RenderStatus(rawValue: renderStatusRaw) ?? .pending }
        set { renderStatusRaw = newValue.rawValue }
    }

    var renderProgress: Double {
        guard totalChunkCount > 0 else { return renderStatus == .completed ? 1.0 : 0.0 }
        return min(1.0, max(0.0, Double(renderedChunkCount) / Double(totalChunkCount)))
    }

    var playbackProgress: Double {
        guard totalDuration > 0 else { return 0.0 }
        return min(1.0, max(0.0, lastPlaybackTime / totalDuration))
    }

    /// Playback is strictly enabled only after the entire episode finishes pre-rendering.
    var isPlayable: Bool {
        renderStatus == .completed && episodeAudioPath != nil
    }

    var languageDisplayName: String {
        Locale.current.localizedString(forLanguageCode: languageCode.lowercased()) ?? languageCode.uppercased()
    }
}
