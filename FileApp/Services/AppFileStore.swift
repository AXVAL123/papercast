import Foundation

nonisolated struct StorageUsage: Sendable {
    let pdfBytes: Int64
    let audioBytes: Int64

    var totalBytes: Int64 { pdfBytes + audioBytes }
}

nonisolated enum AppFileStoreError: LocalizedError {
    case couldNotAccessSecurityScopedResource
    case invalidPDFFile

    var errorDescription: String? {
        switch self {
        case .couldNotAccessSecurityScopedResource:
            String(localized: "Unable to access the selected PDF file.")
        case .invalidPDFFile:
            String(localized: "The selected file is not a valid PDF document.")
        }
    }
}

/// Manages sandboxed per-episode storage under `Documents/Episodes/<documentID>/`:
/// - `source.pdf`
/// - `episode.m4a` (single hardware AAC-encoded audio file)
/// - `chunks.json` (Codable `EpisodeTimeline`)
///
/// Persisting relative paths keeps links valid across container UUID changes and allows
/// instant, single-folder async deletion off `@MainActor`.
actor AppFileStore {
    static let shared = AppFileStore()

    nonisolated static var documentsDirectory: URL {
        URL.documentsDirectory
    }

    nonisolated static var episodesDirectory: URL {
        documentsDirectory.appending(path: "Episodes", directoryHint: .isDirectory)
    }

    nonisolated static func url(forRelativePath relativePath: String) -> URL {
        documentsDirectory.appending(path: relativePath)
    }

    nonisolated static func relativeEpisodeDirectory(for documentID: UUID) -> String {
        "Episodes/\(documentID.uuidString)"
    }

    nonisolated static func relativePDFPath(for documentID: UUID) -> String {
        "\(relativeEpisodeDirectory(for: documentID))/source.pdf"
    }

    nonisolated static func relativeAudioPath(for documentID: UUID) -> String {
        "\(relativeEpisodeDirectory(for: documentID))/episode.m4a"
    }

    nonisolated static func relativeChunksPath(for documentID: UUID) -> String {
        "\(relativeEpisodeDirectory(for: documentID))/chunks.json"
    }

    nonisolated static func episodeDirectoryURL(for documentID: UUID) -> URL {
        episodesDirectory.appending(path: documentID.uuidString, directoryHint: .isDirectory)
    }

    nonisolated static func pdfURL(for documentID: UUID) -> URL {
        episodeDirectoryURL(for: documentID).appending(path: "source.pdf")
    }

    nonisolated static func audioURL(for documentID: UUID) -> URL {
        episodeDirectoryURL(for: documentID).appending(path: "episode.m4a")
    }

    nonisolated static func chunksURL(for documentID: UUID) -> URL {
        episodeDirectoryURL(for: documentID).appending(path: "chunks.json")
    }

    nonisolated static func segmentURL(for documentID: UUID, filename: String) -> URL {
        episodeDirectoryURL(for: documentID).appending(path: filename)
    }

    func ensureEpisodeDirectory(for documentID: UUID) throws -> URL {
        let dir = Self.episodeDirectoryURL(for: documentID)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    /// Copies a security-scoped PDF URL into `Documents/Episodes/<documentID>/source.pdf`.
    func importPDF(from sourceURL: URL, documentID: UUID) throws -> String {
        _ = try ensureEpisodeDirectory(for: documentID)

        let didStartAccessing = sourceURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                sourceURL.stopAccessingSecurityScopedResource()
            }
        }

        let relativePath = Self.relativePDFPath(for: documentID)
        let destinationURL = Self.url(forRelativePath: relativePath)
        let fm = FileManager.default

        if fm.fileExists(atPath: destinationURL.path()) {
            try fm.removeItem(at: destinationURL)
        }

        do {
            try fm.copyItem(at: sourceURL, to: destinationURL)
        } catch {
            // Fall back to Data copy if cross-provider copy fails (e.g. iCloud Drive).
            let data = try Data(contentsOf: sourceURL)
            guard !data.isEmpty else { throw AppFileStoreError.invalidPDFFile }
            try data.write(to: destinationURL, options: .atomic)
        }

        return relativePath
    }

    /// Loads `chunks.json` off `@MainActor`.
    func loadTimeline(documentID: UUID) -> EpisodeTimeline? {
        let url = Self.chunksURL(for: documentID)
        guard FileManager.default.fileExists(atPath: url.path()),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(EpisodeTimeline.self, from: data)
    }

    /// Atomically persists `chunks.json` off `@MainActor`.
    func saveTimeline(_ timeline: EpisodeTimeline, documentID: UUID) throws {
        _ = try ensureEpisodeDirectory(for: documentID)
        let url = Self.chunksURL(for: documentID)
        let encoder = JSONEncoder()
        let data = try encoder.encode(timeline)
        try data.write(to: url, options: .atomic)
    }

    func fileExists(relativePath: String) -> Bool {
        FileManager.default.fileExists(atPath: Self.url(forRelativePath: relativePath).path())
    }

    /// Deletes only generated audio and timeline metadata while keeping `source.pdf`.
    func deleteAudioFiles(for documentID: UUID) {
        let fm = FileManager.default
        let dir = Self.episodeDirectoryURL(for: documentID)
        guard let contents = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
            return
        }
        for fileURL in contents where fileURL.lastPathComponent != "source.pdf" {
            try? fm.removeItem(at: fileURL)
        }
    }

    /// Deletes generated audio and timeline metadata across all episodes while keeping `source.pdf` files.
    func clearAllAudioCache() {
        let fm = FileManager.default
        guard let episodeDirs = try? fm.contentsOfDirectory(
            at: Self.episodesDirectory,
            includingPropertiesForKeys: [.isDirectoryKey],
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for dir in episodeDirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else {
                continue
            }
            for fileURL in files where fileURL.lastPathComponent != "source.pdf" {
                try? fm.removeItem(at: fileURL)
            }
        }
    }

    func storageUsage() -> StorageUsage {
        let fm = FileManager.default
        var pdfBytes: Int64 = 0
        var audioBytes: Int64 = 0

        guard let enumerator = fm.enumerator(
            at: Self.episodesDirectory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return StorageUsage(pdfBytes: 0, audioBytes: 0)
        }

        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize else {
                continue
            }
            if fileURL.lastPathComponent == "source.pdf" {
                pdfBytes += Int64(size)
            } else {
                audioBytes += Int64(size)
            }
        }

        return StorageUsage(pdfBytes: pdfBytes, audioBytes: audioBytes)
    }
}
