import SwiftUI

private struct OnboardingSlide: Identifiable {
    let id: Int
    let symbol: String
    let tint: Color
    let title: LocalizedStringKey
    let body: LocalizedStringKey
}

/// Concise 4-slide localized onboarding sheet shown automatically on first launch
/// and accessible anytime from Settings.
struct OnboardingView: View {
    @Environment(\.dismiss) private var dismiss

    let onFinish: () -> Void

    @State private var currentPage = 0
    @State private var presentedLegalDocument: LegalDocumentKind?

    private let slides: [OnboardingSlide] = [
        OnboardingSlide(
            id: 0,
            symbol: "waveform.circle.fill",
            tint: .accentColor,
            title: "Welcome to PaperCast",
            body: "Listen to PDFs as your personal podcast – 100% local and private on your iPhone."
        ),
        OnboardingSlide(
            id: 1,
            symbol: "doc.badge.plus",
            tint: .indigo,
            title: "Import & Pre-Render",
            body: "Import PDFs from Files or Safari. PaperCast prepares the audio entirely offline and notifies you when it's ready."
        ),
        OnboardingSlide(
            id: 2,
            symbol: "text.viewfinder",
            tint: .blue,
            title: "Live PDF & Text Mode",
            body: "Read along with live PDF highlighting, tap any paragraph to jump, or switch to text mode."
        ),
        OnboardingSlide(
            id: 3,
            symbol: "headphones.circle.fill",
            tint: .teal,
            title: "Listen Like a Podcast",
            body: "Control playback like a podcast on the lock screen, via headphones, with adjustable speed and sleep timer."
        )
    ]

    private var isLastSlide: Bool {
        currentPage == slides.count - 1
    }

    var body: some View {
        NavigationStack {
            VStack(spacing: 0) {
                TabView(selection: $currentPage) {
                    ForEach(slides) { slide in
                        slideCard(for: slide)
                            .tag(slide.id)
                    }
                }
                .tabViewStyle(.page(indexDisplayMode: .always))
                .indexViewStyle(.page(backgroundDisplayMode: .always))

                VStack(spacing: 12) {
                    if isLastSlide {
                        legalLinksRow
                            .transition(.opacity.combined(with: .move(edge: .bottom)))
                    }

                    Button {
                        handlePrimaryButton()
                    } label: {
                        Text(isLastSlide ? "Get Started" : "Continue")
                            .font(.headline)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 14)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                }
                .padding(.horizontal, 24)
                .padding(.top, 8)
                .padding(.bottom, 24)
                .animation(.easeInOut(duration: 0.22), value: isLastSlide)
            }
            .background(Color(.systemGroupedBackground).ignoresSafeArea())
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Skip") {
                        completeOnboarding(requestNotifications: false)
                    }
                    .foregroundStyle(.secondary)
                }
            }
            .sheet(item: $presentedLegalDocument) { kind in
                NavigationStack {
                    LegalDocumentView(kind: kind, showsDoneButton: true)
                }
            }
        }
        .presentationDragIndicator(.visible)
        .interactiveDismissDisabled(false)
    }

    private var legalLinksRow: some View {
        HStack(spacing: 8) {
            Button("Privacy Policy") {
                presentedLegalDocument = .privacyPolicy
            }
            Text(verbatim: "•")
                .foregroundStyle(.tertiary)
            Button("Terms of Service") {
                presentedLegalDocument = .termsOfService
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
        .buttonStyle(.plain)
        .padding(.bottom, 2)
    }

    private func slideCard(for slide: OnboardingSlide) -> some View {
        VStack(spacing: 24) {
            Spacer()

            ZStack {
                Circle()
                    .fill(slide.tint.opacity(0.14).gradient)
                    .frame(width: 112, height: 112)

                Image(systemName: slide.symbol)
                    .font(.system(size: 50, weight: .semibold))
                    .symbolRenderingMode(.hierarchical)
                    .foregroundStyle(slide.tint)
            }

            VStack(spacing: 12) {
                Text(slide.title)
                    .font(.title2.weight(.bold))
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.primary)

                Text(slide.body)
                    .font(.body)
                    .multilineTextAlignment(.center)
                    .foregroundStyle(.secondary)
                    .lineSpacing(4)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 24)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .fill(Color(.secondarySystemGroupedBackground))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 22, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
            )
            .padding(.horizontal, 20)

            Spacer()
            Spacer(minLength: 20)
        }
    }

    private func handlePrimaryButton() {
        if isLastSlide {
            completeOnboarding(requestNotifications: true)
        } else {
            withAnimation(.easeInOut(duration: 0.28)) {
                currentPage += 1
            }
        }
    }

    private func completeOnboarding(requestNotifications: Bool) {
        if requestNotifications {
            NotificationManager.shared.requestAuthorizationIfNeededInBackground()
        }
        onFinish()
        dismiss()
    }
}

#Preview {
    OnboardingView(onFinish: {})
}
