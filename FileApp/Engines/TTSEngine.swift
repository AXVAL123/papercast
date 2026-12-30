import Foundation

nonisolated enum TTSEngineKind: String, CaseIterable, Identifiable, Codable, Sendable {
    case phonon

    var id: String { rawValue }

    var displayName: String {
        switch self {
        case .phonon: String(localized: "Phonon Neural (Core ML)")
        }
    }

    var shortName: String {
        switch self {
        case .phonon: String(localized: "Phonon")
        }
    }
}

nonisolated struct TTSVoice: Identifiable, Hashable, Sendable {
    let id: String
    let name: String
    let languageCode: String
    let qualityDescription: String
}

nonisolated struct TTSSynthesisRequest: Sendable {
    let text: String
    let languageCode: String
    let voiceIdentifier: String?
    let outputURL: URL
}

nonisolated struct TTSSynthesisResult: Sendable {
    let fileURL: URL
    let duration: TimeInterval
}

nonisolated struct TTSPCMRequest: Sendable {
    let text: String
    let languageCode: String
    let voiceIdentifier: String?
}

nonisolated struct TTSPCMResult: Sendable {
    let samples: [Float]
    let sampleRate: Double

    var frameCount: Int64 { Int64(samples.count) }
    var duration: TimeInterval {
        sampleRate > 0 ? Double(samples.count) / sampleRate : 0
    }
}

nonisolated enum TTSEngineError: LocalizedError, Sendable {
    case cancelled
    case emptyText
    case synthesizerFailed(String)
    case neuralPackageUnavailable
    case neuralModelNotInstalled(String)
    case audioWriteFailed(String)

    var errorDescription: String? {
        switch self {
        case .cancelled:
            String(localized: "Speech synthesis was cancelled.")
        case .emptyText:
            String(localized: "Cannot synthesize empty text.")
        case .synthesizerFailed(let reason):
            String(localized: "Speech synthesis failed: \(reason)")
        case .neuralPackageUnavailable:
            String(localized: "The Phonon neural speech engine is unavailable in this build. Please reinstall the app.")
        case .neuralModelNotInstalled:
            String(localized: "The required Phonon neural speech model is missing from this build. Please reinstall the app.")
        case .audioWriteFailed(let reason):
            String(localized: "Failed to write synthesized audio: \(reason)")
        }
    }
}

/// On-device text-to-speech backend interface.
nonisolated protocol TTSEngine: Sendable {
    var kind: TTSEngineKind { get }
    var preferredFileExtension: String { get }

    /// Synthesizes text into mono Float32 PCM samples directly in memory (zero temp chunk files).
    func synthesizePCM(
        _ request: TTSPCMRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> TTSPCMResult

    /// Synthesizes text into `request.outputURL`, optionally reporting progress in `0.0...1.0`.
    func synthesize(
        _ request: TTSSynthesisRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> TTSSynthesisResult
}
