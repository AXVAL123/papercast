import Foundation
import Observation

@Observable
@MainActor
final class AppSettings {
    private enum Keys {
        static let headerFooterCropPercent = "settings.headerFooterCropPercent"
        static let playbackRate = "settings.playbackRate"
        static let readerUseSerifFont = "settings.readerUseSerifFont"
        static let readerFontSize = "settings.readerFontSize"
        static let readerFocusMode = "settings.readerFocusMode"
    }

    private let defaults: UserDefaults

    /// Fraction of page height cropped from top and bottom (0.0 ... 0.20, default 0.08).
    var headerFooterCropPercent: Double {
        didSet { defaults.set(headerFooterCropPercent, forKey: Keys.headerFooterCropPercent) }
    }

    var playbackRate: Float {
        didSet { defaults.set(playbackRate, forKey: Keys.playbackRate) }
    }

    var readerUseSerifFont: Bool {
        didSet { defaults.set(readerUseSerifFont, forKey: Keys.readerUseSerifFont) }
    }

    var readerFontSize: Double {
        didSet { defaults.set(min(30.0, max(15.0, readerFontSize)), forKey: Keys.readerFontSize) }
    }

    var readerFocusMode: Bool {
        didSet { defaults.set(readerFocusMode, forKey: Keys.readerFocusMode) }
    }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults

        // Legacy keys (e.g. `settings.selectedEngine`, `settings.languageOverride`,
        // `settings.systemVoiceIdentifier`, `settings.phononVoiceName`) are intentionally ignored.

        if defaults.object(forKey: Keys.headerFooterCropPercent) != nil {
            self.headerFooterCropPercent = min(0.20, max(0.0, defaults.double(forKey: Keys.headerFooterCropPercent)))
        } else {
            self.headerFooterCropPercent = 0.08
        }

        if defaults.object(forKey: Keys.playbackRate) != nil {
            self.playbackRate = defaults.float(forKey: Keys.playbackRate)
        } else {
            self.playbackRate = 1.0
        }

        if defaults.object(forKey: Keys.readerUseSerifFont) != nil {
            self.readerUseSerifFont = defaults.bool(forKey: Keys.readerUseSerifFont)
        } else {
            self.readerUseSerifFont = true
        }

        if defaults.object(forKey: Keys.readerFontSize) != nil {
            self.readerFontSize = min(30.0, max(15.0, defaults.double(forKey: Keys.readerFontSize)))
        } else {
            self.readerFontSize = 20.0
        }

        if defaults.object(forKey: Keys.readerFocusMode) != nil {
            self.readerFocusMode = defaults.bool(forKey: Keys.readerFocusMode)
        } else {
            self.readerFocusMode = true
        }
    }
}
