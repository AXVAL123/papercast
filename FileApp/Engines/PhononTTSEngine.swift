import AVFoundation
import Foundation

#if canImport(PhononTTS)
import PhononTTS
#endif

nonisolated struct PhononModelStatus: Sendable {
    let isModuleLinked: Bool
    let isModelInstalled: Bool
    let modelLocationDescription: String
    let badgeText: String
    let detailMessage: String
}

/// On-device neural TTS adapter for `PhononTTS` (`https://github.com/gradium-ai/xn-ptts.git`, product `ptts`).
/// Compiles cleanly even before the Swift package and Core ML `Models` folder are added.
actor PhononTTSEngine: TTSEngine {
    nonisolated let kind: TTSEngineKind = .phonon
    nonisolated let preferredFileExtension: String = "caf"

    #if canImport(PhononTTS)
    private var loadedPhonon: Phonon?
    private var loadedLanguageCode: String?
    private var loadedVoice: String?
    #endif

    init() {}

    /// Inspects whether the `PhononTTS` module is linked and whether a Core ML `Models` bundle is present
    /// in the app bundle or `Application Support/Models` (or `PhononModels.defaultDirectory`).
    nonisolated static func inspectStatus() -> PhononModelStatus {
        let appSupportModels = URL.applicationSupportDirectory.appending(path: "Models", directoryHint: .isDirectory)
        let bundledModels = Bundle.main.url(forResource: "Models", withExtension: nil)
        let hasAppSupport = hasModelBundle(at: appSupportModels)
        let hasBundled = bundledModels.map { hasModelBundle(at: $0) } ?? false

        #if canImport(PhononTTS)
        let hasDefaultPhonon = PhononModels.isInstalled(at: PhononModels.defaultDirectory)
        if hasDefaultPhonon || hasAppSupport || hasBundled {
            let location: String
            if hasDefaultPhonon {
                location = "Application Support/PhononTTS/models"
            } else if hasAppSupport {
                location = "Application Support/Models"
            } else {
                location = "App Bundle/Models"
            }
            return PhononModelStatus(
                isModuleLinked: true,
                isModelInstalled: true,
                modelLocationDescription: location,
                badgeText: "Installed",
                detailMessage: "Core ML neural model found at \(location)."
            )
        } else {
            return PhononModelStatus(
                isModuleLinked: true,
                isModelInstalled: false,
                modelLocationDescription: "Not found",
                badgeText: "Model Missing",
                detailMessage: "Add the exported Core ML `Models` folder to the app bundle or `Application Support/Models`."
            )
        }
        #else
        if hasAppSupport || hasBundled {
            let location = hasAppSupport ? "Application Support/Models" : "App Bundle/Models"
            return PhononModelStatus(
                isModuleLinked: false,
                isModelInstalled: true,
                modelLocationDescription: location,
                badgeText: "Package Missing",
                detailMessage: "Model folder found at \(location), but the `ptts` package (xn-ptts) is not yet added in Xcode."
            )
        } else {
            return PhononModelStatus(
                isModuleLinked: false,
                isModelInstalled: false,
                modelLocationDescription: "Not installed",
                badgeText: "Not Installed",
                detailMessage: "Add `https://github.com/gradium-ai/xn-ptts.git` (product `ptts`) and a Core ML `Models` bundle."
            )
        }
        #endif
    }

    nonisolated private static func hasModelBundle(at directory: URL) -> Bool {
        let fm = FileManager.default
        let manifestURL = directory.appending(path: "bundle.json")
        return fm.fileExists(atPath: manifestURL.path())
    }

    nonisolated static func availableVoices() -> [TTSVoice] {
        // Voices come dynamically from the loaded model folder (`tts.voices`).
        []
    }

    func synthesizePCM(
        _ request: TTSPCMRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> TTSPCMResult {
        #if canImport(PhononTTS)
        let text = request.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw TTSEngineError.emptyText
        }

        let targetLangCode = request.languageCode.lowercased().hasPrefix("de") ? "de" : "en"
        let phonon = try await ensureLoaded(languageCode: targetLangCode, voiceName: request.voiceIdentifier)

        var allSamples: [Float] = []
        var chunkCount = 0

        for try await pcmChunk in phonon.stream(text) {
            try Task.checkCancellation()
            allSamples.append(contentsOf: pcmChunk)
            chunkCount += 1
            onProgress?(min(0.95, Double(chunkCount) / 25.0))
        }

        guard !allSamples.isEmpty else {
            throw TTSEngineError.synthesizerFailed("Phonon generated no audio samples.")
        }

        onProgress?(1.0)
        return TTSPCMResult(samples: allSamples, sampleRate: Phonon.sampleRate)
        #else
        throw TTSEngineError.neuralPackageUnavailable
        #endif
    }

    func synthesize(
        _ request: TTSSynthesisRequest,
        onProgress: (@Sendable (Double) -> Void)?
    ) async throws -> TTSSynthesisResult {
        #if canImport(PhononTTS)
        let pcm = try await synthesizePCM(
            TTSPCMRequest(
                text: request.text,
                languageCode: request.languageCode,
                voiceIdentifier: request.voiceIdentifier
            ),
            onProgress: onProgress
        )

        let duration = try Self.writePCM(
            samples: pcm.samples,
            sampleRate: pcm.sampleRate,
            to: request.outputURL
        )
        return TTSSynthesisResult(fileURL: request.outputURL, duration: duration)
        #else
        throw TTSEngineError.neuralPackageUnavailable
        #endif
    }

    #if canImport(PhononTTS)
    private func resolveInstalledModelDirectory() throws -> URL {
        if PhononModels.isInstalled(at: PhononModels.defaultDirectory) {
            return PhononModels.defaultDirectory
        }
        let appSupportModels = URL.applicationSupportDirectory.appending(path: "Models", directoryHint: .isDirectory)
        if Self.hasModelBundle(at: appSupportModels) {
            return try PhononModels.install(bundled: appSupportModels)
        }
        if let bundled = Bundle.main.url(forResource: "Models", withExtension: nil),
           Self.hasModelBundle(at: bundled) {
            return try PhononModels.install(bundled: bundled)
        }
        throw TTSEngineError.neuralModelNotInstalled("No `Models` bundle with `bundle.json` found.")
    }

    private func ensureLoaded(languageCode: String, voiceName: String?) async throws -> Phonon {
        // `Language` in PhononTTS is String-backed (e.g. "en", "de").
        // Verify nested vs top-level `Language` when `ptts` package is added.
        let language = Language(rawValue: languageCode) ?? .none

        if let existing = loadedPhonon {
            if loadedLanguageCode != languageCode {
                try await existing.setLanguage(language)
                loadedLanguageCode = languageCode
            }
            if let voiceName, !voiceName.isEmpty, voiceName != loadedVoice, existing.voices.contains(voiceName) {
                try await existing.setVoice(voiceName)
                loadedVoice = voiceName
            }
            return existing
        }

        let modelDir = try resolveInstalledModelDirectory()
        let instance = try await Phonon.load(models: modelDir, language: language)
        if let voiceName, !voiceName.isEmpty, instance.voices.contains(voiceName) {
            try await instance.setVoice(voiceName)
            loadedVoice = voiceName
        } else {
            loadedVoice = instance.voice
        }
        loadedLanguageCode = languageCode
        loadedPhonon = instance
        return instance
    }

    nonisolated private static func writePCM(samples: [Float], sampleRate: Double, to url: URL) throws -> TimeInterval {
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate, channels: 1, interleaved: false) else {
            throw TTSEngineError.audioWriteFailed("Could not create 24 kHz mono Float32 audio format.")
        }
        let frameCount = AVAudioFrameCount(samples.count)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCount) else {
            throw TTSEngineError.audioWriteFailed("Could not allocate PCM buffer.")
        }
        buffer.frameLength = frameCount

        if let channelData = buffer.floatChannelData?[0] {
            samples.withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    channelData.update(from: base, count: samples.count)
                }
            }
        }

        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        if FileManager.default.fileExists(atPath: url.path()) {
            try FileManager.default.removeItem(at: url)
        }

        let file = try AVAudioFile(
            forWriting: url,
            settings: format.settings,
            commonFormat: .pcmFormatFloat32,
            interleaved: false
        )
        try file.write(from: buffer)
        return Double(samples.count) / sampleRate
    }
    #endif
}
