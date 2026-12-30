import SwiftUI

enum LegalDocumentKind: String, CaseIterable, Identifiable {
    case privacyPolicy
    case termsOfService
    case legalNotice
    case licenses

    var id: String { rawValue }

    var title: LocalizedStringKey {
        switch self {
        case .privacyPolicy: "Privacy Policy"
        case .termsOfService: "Terms of Service"
        case .legalNotice: "Legal Notice"
        case .licenses: "Open-Source & Model Licenses"
        }
    }

    var systemImage: String {
        switch self {
        case .privacyPolicy: "hand.raised.fill"
        case .termsOfService: "doc.text.fill"
        case .legalNotice: "building.2.fill"
        case .licenses: "scroll.fill"
        }
    }

    var tint: Color {
        switch self {
        case .privacyPolicy: .green
        case .termsOfService: .blue
        case .legalNotice: .indigo
        case .licenses: .orange
        }
    }
}

/// Reusable Settings section linking to all four EU/GDPR legal pages.
struct LegalSectionView: View {
    var body: some View {
        Section {
            ForEach(LegalDocumentKind.allCases) { kind in
                NavigationLink {
                    LegalDocumentView(kind: kind)
                } label: {
                    Label {
                        Text(kind.title)
                    } icon: {
                        Image(systemName: kind.systemImage)
                            .foregroundStyle(kind.tint)
                    }
                }
            }
        } header: {
            Text("Legal & Privacy")
        } footer: {
            Text("Last updated: \(LegalConfig.formattedLastUpdatedDate)")
        }
    }
}

/// Scrollable, localized legal document view supporting both NavigationLink push and sheet presentation.
struct LegalDocumentView: View {
    @Environment(\.dismiss) private var dismiss

    let kind: LegalDocumentKind
    var showsDoneButton = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                headerCard

                switch kind {
                case .privacyPolicy:
                    privacyPolicyContent
                case .termsOfService:
                    termsOfServiceContent
                case .legalNotice:
                    legalNoticeContent
                case .licenses:
                    licensesContent
                }

                Text("Last updated: \(LegalConfig.formattedLastUpdatedDate)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .frame(maxWidth: .infinity, alignment: .center)
                    .padding(.top, 4)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 16)
        }
        .background(Color(.systemGroupedBackground).ignoresSafeArea())
        .navigationTitle(kind.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if showsDoneButton {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private var headerCard: some View {
        HStack(spacing: 14) {
            ZStack {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(kind.tint.opacity(0.15))
                    .frame(width: 44, height: 44)
                Image(systemName: kind.systemImage)
                    .font(.title3.weight(.semibold))
                    .foregroundStyle(kind.tint)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(kind.title)
                    .font(.headline)
                    .foregroundStyle(.primary)
                Text(verbatim: LegalConfig.appName)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            Spacer()
        }
        .padding(14)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    // MARK: - Privacy Policy (GDPR / Art. 13 DSGVO)

    @ViewBuilder
    private var privacyPolicyContent: some View {
        legalSection(
            title: "1. Controller (Art. 13 GDPR)",
            verbatim: "\(LegalConfig.formattedAddressBlock)\n\(String(localized: "Email:")) \(LegalConfig.contactEmail)"
        )

        legalSection(
            title: "2. 100% On-Device Processing",
            body: "All PDF text extraction, Phonon Core ML neural speech synthesis, playback timing calculations, and audio storage take place exclusively inside the local iOS app sandbox on your iPhone. No PDFs, extracted text, generated audio, or usage data are transmitted to external servers. There is no cloud TTS, no analytics, no tracking, and no third-party advertising SDK."
        )

        legalSection(
            title: "3. Local Data Storage",
            body: "The app stores imported PDF files (source.pdf), pre-rendered audio episodes (episode.m4a), and timeline metadata (chunks.json) locally in your app's Documents directory. App preferences (such as playback speed, typography, header/footer crop, and onboarding completion) are stored locally in UserDefaults."
        )

        legalSection(
            title: "4. Local Notifications",
            body: "If you grant notification permission, completion and pause alerts are scheduled exclusively on-device using Apple's local UserNotifications framework. No push tokens or notification contents are sent to the developer or external servers."
        )

        legalSection(
            title: "5. App Store Distribution & Apple Diagnostics",
            body: "This app is distributed via the Apple App Store under the Apple Developer account of \(LegalConfig.appStorePublisherName). If you have opted in to share diagnostics in your iOS device settings (Analytics & Improvements), Apple may provide anonymized and aggregated crash reports and usage diagnostics through App Store Connect. Processing takes place solely for app stability and bug fixing pursuant to Art. 6(1)(a) and (f) GDPR."
        )

        legalSection(
            title: "6. Your Rights (Art. 15–21 GDPR)",
            body: "Under the GDPR you have the right to access, rectification, erasure, restriction of processing, data portability, and objection. Because all app data resides exclusively on your device and is never stored on developer servers, you can exercise erasure directly at any time by deleting individual episodes in the app, clearing the audio cache in Settings, or uninstalling the app."
        )

        legalSection(
            title: "7. Right to Lodge a Complaint (Art. 77 GDPR)",
            body: "You have the right to lodge a complaint with a competent data protection supervisory authority pursuant to Art. 77 GDPR. The supervisory authority competent for the controller's place of residence in Hesse is:"
        )

        legalSection(
            title: "Competent Supervisory Authority",
            verbatim: LegalConfig.supervisoryAuthorityAddressBlock
        )

        if let privacyURL = LegalConfig.privacyPolicyURL {
            externalLinkCard(title: "Online Privacy Policy", url: privacyURL, systemImage: "safari")
        }

        if let supportURL = LegalConfig.supportURL {
            externalLinkCard(title: "Support", url: supportURL, systemImage: "questionmark.circle")
        }
    }

    // MARK: - Terms of Service (German BGB / EU Compliant)

    @ViewBuilder
    private var termsOfServiceContent: some View {
        legalSection(
            title: "1. Scope of the App",
            body: "These Terms of Service govern the use of \(LegalConfig.appName), a free, non-commercial offline iOS application without in-app purchases or subscriptions that converts locally imported PDF documents into spoken audio episodes directly on your device."
        )

        legalSection(
            title: "2. Copyright & User Responsibility",
            body: "You confirm that you hold the necessary copyrights or usage rights for every PDF document you import (for example your own documents or permitted private copies under § 53 UrhG). You are solely responsible for the lawful use of imported content and generated audio files."
        )

        legalSection(
            title: "3. AI Speech Synthesis Notice",
            body: "Audio output is generated synthetically on-device by a local AI model (Phonon). Pronunciation, parsing, or omission errors may occur (for example with complex layouts, tables, citations, or abbreviations). The generated audio is not a substitute for verifying the original document in legal, medical, or safety-critical contexts."
        )

        legalSection(
            title: "4. Liability (§ 309 No. 7 BGB)",
            body: "The provider is liable without limitation under statutory provisions for intent (Vorsatz), gross negligence (grobe Fahrlässigkeit), injury to life, body, or health, fraudulent concealment of defects, expressly assumed guarantees, and mandatory statutory liability under the German Product Liability Act (Produkthaftungsgesetz). In the event of slight negligence (leichte Fahrlässigkeit), liability is limited to the breach of essential contractual obligations (Kardinalpflichten) and to foreseeable, contract-typical damages. Statutory consumer rights remain unaffected."
        )

        legalSection(
            title: "5. Non-Commercial Model Usage",
            body: "The bundled neural TTS model (gradium/phonon-40m-multilingual) is licensed for non-commercial use under CC BY-NC 4.0. Commercial redistribution or commercial use of the bundled model weights is not permitted under this license."
        )

        legalSection(
            title: "6. Governing Law",
            body: "These Terms of Service are governed by the laws of the Federal Republic of Germany, excluding the United Nations Convention on Contracts for the International Sale of Goods (CISG). For consumers residing within the European Union, mandatory consumer protection provisions of the country in which they have their habitual residence remain unaffected (Art. 6(2) Rome I Regulation)."
        )
    }

    // MARK: - Legal Notice / Impressum (§ 5 DDG)

    @ViewBuilder
    private var legalNoticeContent: some View {
        legalSection(
            title: "Provider Information (§ 5 DDG)",
            verbatim: "\(LegalConfig.formattedAddressBlock)\n\(String(localized: "Email:")) \(LegalConfig.contactEmail)"
        )

        legalSection(
            title: "Responsible for Content (§ 18 (2) MStV)",
            verbatim: LegalConfig.formattedAddressBlock
        )

        legalSection(
            title: "App Store Distribution & Support",
            body: "App Store distribution takes place via the Apple Developer account of \(LegalConfig.appStorePublisherName). Development, content, and user support are handled by \(LegalConfig.providerName)."
        )

        legalSection(
            title: "Consumer Dispute Resolution (§ 36 VSBG)",
            body: "We are neither obligated nor willing to participate in dispute resolution proceedings before a consumer arbitration board."
        )

        if let mailURL = LegalConfig.contactMailURL {
            externalLinkCard(title: "Contact by Email", url: mailURL, systemImage: "envelope")
        }

        if let supportURL = LegalConfig.supportURL {
            externalLinkCard(title: "Support", url: supportURL, systemImage: "questionmark.circle")
        }
    }

    // MARK: - Open-Source & Model Licenses

    @ViewBuilder
    private var licensesContent: some View {
        legalSection(
            title: "Phonon TTS Runtime (gradium-ai/xn-ptts)",
            body: "On-device neural text-to-speech runtime by Gradium AI. Source code licensed under MIT OR Apache-2.0."
        )

        if let repoURL = LegalConfig.phononRepoURL {
            externalLinkCard(title: "gradium-ai/xn-ptts on GitHub", url: repoURL, systemImage: "chevron.left.forwardslash.chevron.right")
        }

        legalSection(
            title: "Phonon Model (gradium/phonon-40m-multilingual)",
            body: "Bundled multilingual Core ML neural speech synthesis model weights by Gradium AI, licensed under Creative Commons Attribution-NonCommercial 4.0 International (CC BY-NC 4.0). You may not use this model for commercial purposes."
        )

        if let ccURL = LegalConfig.ccByNcLicenseURL {
            externalLinkCard(title: "CC BY-NC 4.0 License Terms", url: ccURL, systemImage: "link")
        }

        legalSection(
            title: "Apple System Frameworks",
            body: "Built using Apple system frameworks: SwiftUI, SwiftData, PDFKit, AVFoundation, AVFAudio, MediaPlayer, CoreML, NaturalLanguage, and UserNotifications."
        )
    }

    // MARK: - Reusable Card Builders

    private func legalSection(title: LocalizedStringKey, body: LocalizedStringKey) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)

            Text(body)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// Renders publisher and official authority addresses verbatim so they are selectable
    /// and never parsed as Markdown syntax.
    private func legalSection(title: LocalizedStringKey, verbatim: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(title)
                .font(.headline)
                .foregroundStyle(.primary)

            Text(verbatim: verbatim)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .lineSpacing(3)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    private func externalLinkCard(title: LocalizedStringKey, url: URL, systemImage: String) -> some View {
        Link(destination: url) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .foregroundStyle(Color.accentColor)
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(Color.accentColor)
                Spacer()
                Image(systemName: "arrow.up.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(14)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        }
    }
}

#Preview {
    NavigationStack {
        LegalDocumentView(kind: .privacyPolicy)
    }
}
