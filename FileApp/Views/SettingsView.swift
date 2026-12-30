import SwiftData
import SwiftUI
import UserNotifications
#if os(iOS)
import UIKit
#endif

struct SettingsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @Bindable var settings: AppSettings
    let renderer: EpisodeRenderer
    let player: PodcastAudioPlayer

    private let notificationManager = NotificationManager.shared

    @State private var storageUsage = StorageUsage(pdfBytes: 0, audioBytes: 0)
    @State private var showClearCacheConfirm = false
    @State private var showOnboarding = false
    @State private var statusAlertMessage: String?

    #if DEBUG
    @State private var testNotificationFeedback: String?
    @State private var isSchedulingTestNotification = false
    #endif

    var body: some View {
        NavigationStack {
            Form {
                // MARK: - Notifications
                Section {
                    HStack {
                        Label("Status", systemImage: "bell.badge")
                        Spacer()
                        Text(NotificationManager.statusLabel(notificationManager.authorizationStatus))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(notificationStatusColor)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(notificationStatusColor.opacity(0.14), in: Capsule())
                    }

                    if notificationManager.authorizationStatus == .denied {
                        Button {
                            openSystemSettings()
                        } label: {
                            Label("Open iOS Settings", systemImage: "arrow.up.forward.app")
                        }
                    } else if notificationManager.authorizationStatus == .notDetermined {
                        Button {
                            notificationManager.requestAuthorizationIfNeeded()
                        } label: {
                            Label("Allow Notifications", systemImage: "bell")
                        }
                    }

                    #if DEBUG
                    Button {
                        sendTestNotification()
                    } label: {
                        HStack {
                            Label("Send Test Notification", systemImage: "paperplane")
                            if isSchedulingTestNotification {
                                Spacer()
                                ProgressView()
                                    .controlSize(.small)
                            }
                        }
                    }
                    .disabled(isSchedulingTestNotification)

                    if let testNotificationFeedback {
                        Text(testNotificationFeedback)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    #endif
                } header: {
                    Text("Notifications")
                } footer: {
                    #if DEBUG
                    Text("Sends a test alert in 3 seconds so you can lock your iPhone and verify delivery directly.")
                    #else
                    Text("Receive local alerts on your iPhone when an episode finishes rendering or pauses in the background.")
                    #endif
                }

                // MARK: - PDF Extraction
                Section {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack {
                            Text("Header & Footer Crop")
                            Spacer()
                            Text(FormattingHelpers.formatPercent(settings.headerFooterCropPercent))
                                .font(.subheadline.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        Slider(
                            value: $settings.headerFooterCropPercent,
                            in: 0.0...0.20,
                            step: 0.01
                        )
                    }
                } header: {
                    Text("PDF Extraction")
                } footer: {
                    Text("Text blocks in the top and bottom margin bands of each PDF page are stripped to remove running headers, footers, and page numbers. Changes apply to new imports or when re-rendering an episode.")
                }

                // MARK: - Storage
                Section("Storage") {
                    HStack {
                        Text("Imported PDFs")
                        Spacer()
                        Text(FormattingHelpers.formatByteCount(storageUsage.pdfBytes))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    HStack {
                        Text("Rendered Episodes")
                        Spacer()
                        Text(FormattingHelpers.formatByteCount(storageUsage.audioBytes))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                    }

                    Button(role: .destructive) {
                        showClearCacheConfirm = true
                    } label: {
                        Label("Clear Rendered Audio Cache", systemImage: "trash")
                    }
                    .disabled(storageUsage.audioBytes == 0)
                }

                // MARK: - Help
                Section("Help") {
                    Button {
                        showOnboarding = true
                    } label: {
                        Label("Show Introduction Again", systemImage: "sparkles")
                    }

                    Label("100% On-Device Processing", systemImage: "lock.shield.fill")
                        .foregroundStyle(.green)
                    Text("All PDF parsing, Phonon neural speech synthesis, and episode audio storage run offline on this iPhone with zero cloud APIs.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                // MARK: - Legal & Privacy (EU / GDPR)
                LegalSectionView()
            }
            .navigationTitle("Settings")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
            .task {
                await refreshStorageUsage()
                notificationManager.refreshAuthorizationStatus()
            }
            .onChange(of: scenePhase) { _, newPhase in
                if newPhase == .active {
                    notificationManager.refreshAuthorizationStatus()
                }
            }
            .sheet(isPresented: $showOnboarding) {
                OnboardingView(onFinish: {})
            }
            .confirmationDialog(
                "Clear Rendered Audio Cache?",
                isPresented: $showClearCacheConfirm,
                titleVisibility: .visible
            ) {
                Button("Clear Audio Cache", role: .destructive) {
                    clearCache()
                }
                Button("Cancel", role: .cancel) {}
            } message: {
                Text("All generated audio episodes will be deleted. Your imported PDFs will be kept so you can re-render them anytime.")
            }
            .alert("Storage", isPresented: Binding(
                get: { statusAlertMessage != nil },
                set: { if !$0 { statusAlertMessage = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(statusAlertMessage ?? "")
            }
        }
    }

    private var notificationStatusColor: Color {
        switch notificationManager.authorizationStatus {
        case .authorized, .provisional, .ephemeral: .green
        case .denied: .red
        case .notDetermined: .orange
        @unknown default: .secondary
        }
    }

    #if DEBUG
    private func sendTestNotification() {
        isSchedulingTestNotification = true
        testNotificationFeedback = nil
        notificationManager.scheduleTestNotification { feedback in
            testNotificationFeedback = feedback
            isSchedulingTestNotification = false
        }
    }
    #endif

    private func openSystemSettings() {
        #if os(iOS)
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
        #endif
    }

    private func refreshStorageUsage() async {
        storageUsage = await AppFileStore.shared.storageUsage()
    }

    private func clearCache() {
        player.stop()
        Task { @MainActor in
            do {
                try await renderer.clearAudioCache(modelContext: modelContext)
                await refreshStorageUsage()
            } catch {
                statusAlertMessage = error.localizedDescription
            }
        }
    }
}
