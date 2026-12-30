import Foundation

/// Centralized legal, publisher, and support configuration for public App Store release.
nonisolated enum LegalConfig {
    static let appName = "PaperCast"
    static let providerName = "Jan Christian Swoboda"
    static let streetAddress = "Rauenthaler Straße 11"
    static let contactEmail = "jan_swoboda@hotmail.com"
    static let appStorePublisherName = "Philipp Storz"

    /// Localized city, postal code, and country string (`Deutschland` in DE, `Germany` in EN).
    static var cityPostalCountry: String {
        String(localized: "65197 Wiesbaden, Germany")
    }

    static let privacyPolicyURLString = "https://jan-swoboda.github.io/papercast/"
    static let supportURLString = "https://jan-swoboda.github.io/papercast/#support"

    static var privacyPolicyURL: URL? {
        validatedHTTPSURL(from: privacyPolicyURLString)
    }

    static var supportURL: URL? {
        validatedHTTPSURL(from: supportURLString)
    }

    static var contactMailURL: URL? {
        guard !contactEmail.isEmpty,
              !contactEmail.contains("["),
              !contactEmail.contains("]") else {
            return nil
        }
        return URL(string: "mailto:\(contactEmail)")
    }

    static let phononRepoURL = URL(string: "https://github.com/gradium-ai/xn-ptts")
    static let ccByNcLicenseURL = URL(string: "https://creativecommons.org/licenses/by-nc/4.0/")

    static let supervisoryAuthorityAddressBlock = """
    Der Hessische Beauftragte für Datenschutz und Informationsfreiheit (HBDI)
    Postfach 3163
    65021 Wiesbaden
    """

    static let lastUpdatedDate: Date = {
        var components = DateComponents()
        components.calendar = Calendar(identifier: .gregorian)
        components.year = 2026
        components.month = 12
        components.day = 30
        return components.date ?? .now
    }()

    static var formattedLastUpdatedDate: String {
        FormattingHelpers.formatDate(lastUpdatedDate)
    }

    static var formattedAddressBlock: String {
        "\(providerName)\n\(streetAddress)\n\(cityPostalCountry)"
    }

    /// Returns a URL only when `rawString` is a real, non-placeholder HTTPS URL with a valid host.
    private static func validatedHTTPSURL(from rawString: String) -> URL? {
        let trimmed = rawString.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains("["),
              !trimmed.contains("]"),
              !trimmed.lowercased().contains("example.com"),
              let url = URL(string: trimmed),
              url.scheme?.lowercased() == "https",
              let host = url.host(),
              !host.isEmpty,
              host.contains(".") else {
            return nil
        }
        return url
    }
}
