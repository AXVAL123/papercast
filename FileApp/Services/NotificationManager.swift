import Foundation
import Observation
import UserNotifications
#if os(iOS)
import UIKit
#endif

/// Manages local user notifications for episode completion, background pause alerts,
/// permission status tracking, and tap routing directly to `PlayerView`.
///
/// All `UNUserNotificationCenter` calls use `nonisolated static` completion-handler APIs
/// (never Swift Concurrency `async` bridges) to prevent `unsafeForcedSync` warnings
/// and `@MainActor` isolation crashes on XPC background queues.
@Observable
@MainActor
final class NotificationManager: NSObject, UNUserNotificationCenterDelegate {
    static let shared = NotificationManager()

    /// Set when the user taps a notification carrying a `documentID` in `userInfo`.
    /// Consumed by `LibraryView` to open `PlayerView` for that episode.
    var pendingDocumentID: UUID?

    /// Cached notification permission status for Settings UI.
    var authorizationStatus: UNAuthorizationStatus = .notDetermined

    /// Tracks the document currently visible inside `PlayerView` so completion alerts
    /// are suppressed only when the user is already actively looking at that exact episode.
    @ObservationIgnored var activeForegroundDocumentID: UUID?

    @ObservationIgnored private var isConfigured = false
    private nonisolated static let documentIDUserInfoKey = "documentID"

    private override init() {
        super.init()
    }

    /// Assigns the strongly retained singleton as `UNUserNotificationCenter.current().delegate`.
    /// Call during app launch in `MyApp.init()`.
    func configure() {
        guard !isConfigured else { return }
        isConfigured = true
        UNUserNotificationCenter.current().delegate = NotificationManager.shared
        #if DEBUG
        print("[NotificationManager] Delegate assigned to NotificationManager.shared at launch.")
        #endif
        refreshAuthorizationStatus()
    }

    /// Refreshes the cached `UNAuthorizationStatus` and logs detailed notification settings in Debug builds.
    func refreshAuthorizationStatus(completion: (@MainActor (UNAuthorizationStatus) -> Void)? = nil) {
        Self.fetchSettings { status, summary in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NotificationManager.shared.authorizationStatus = status
                    #if DEBUG
                    print("[NotificationManager] Settings: \(summary)")
                    #else
                    _ = summary
                    #endif
                    completion?(status)
                }
            }
        }
    }

    /// Requests `.alert`, `.sound`, and `.badge` permission whenever status is `.notDetermined`.
    func requestAuthorizationIfNeeded(completion: (@MainActor (UNAuthorizationStatus) -> Void)? = nil) {
        Self.fetchSettings { currentStatus, summary in
            guard currentStatus == .notDetermined else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        NotificationManager.shared.authorizationStatus = currentStatus
                        #if DEBUG
                        print("[NotificationManager] Skipping authorization request; current settings: \(summary)")
                        #else
                        _ = summary
                        #endif
                        completion?(currentStatus)
                    }
                }
                return
            }

            UNUserNotificationCenter.current().requestAuthorization(options: [.alert, .sound, .badge]) { granted, error in
                #if DEBUG
                if let error {
                    print("[NotificationManager] Authorization request error: \(error.localizedDescription)")
                } else {
                    print("[NotificationManager] Authorization prompt completed: granted=\(granted)")
                }
                #else
                _ = granted
                _ = error
                #endif
                Self.fetchSettings { updatedStatus, updatedSummary in
                    DispatchQueue.main.async {
                        MainActor.assumeIsolated {
                            NotificationManager.shared.authorizationStatus = updatedStatus
                            #if DEBUG
                            print("[NotificationManager] Updated settings: \(updatedSummary)")
                            #else
                            _ = updatedSummary
                            #endif
                            completion?(updatedStatus)
                        }
                    }
                }
            }
        }
    }

    /// Fire-and-forget convenience wrapper for SwiftUI action closures.
    func requestAuthorizationIfNeededInBackground() {
        requestAuthorizationIfNeeded(completion: nil)
    }

    /// Always schedules an immediate local completion notification (`trigger: nil`),
    /// UNLESS the user is already actively inside `PlayerView` for that exact document in the foreground.
    func scheduleEpisodeReadyNotification(documentID: UUID, title: String, duration: TimeInterval) {
        #if os(iOS)
        let isViewingExactEpisodeInForeground =
            UIApplication.shared.applicationState == .active
            && activeForegroundDocumentID == documentID
        if isViewingExactEpisodeInForeground {
            #if DEBUG
            print("[NotificationManager] Suppressing ready notification; user is actively viewing \(documentID) in foreground.")
            #endif
            return
        }
        #endif

        _ = duration
        let identifier = "episode-ready-\(documentID.uuidString)"
        let docIDString = documentID.uuidString
        let notificationTitle = String(localized: "Podcast ready")
        let notificationBody = String(localized: "\u{201C}\(title)\u{201D} is ready to listen.")

        Self.fetchSettings { status, summary in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NotificationManager.shared.authorizationStatus = status
                }
            }
            guard status == .authorized || status == .provisional || status == .ephemeral else {
                #if DEBUG
                print("[NotificationManager] Cannot deliver episode-ready notification; settings: \(summary)")
                #else
                _ = summary
                #endif
                return
            }

            let content = UNMutableNotificationContent()
            content.title = notificationTitle
            content.body = notificationBody
            content.sound = .default
            content.interruptionLevel = .active
            content.userInfo = [Self.documentIDUserInfoKey: docIDString]

            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            Self.addRequest(request, label: "episode-ready")
        }
    }

    /// Schedules a brief non-intrusive notification when background rendering pauses due to GPU/Core ML restrictions.
    func scheduleRenderPausedNotification(documentID: UUID, title: String) {
        #if os(iOS)
        guard UIApplication.shared.applicationState != .active else { return }
        #endif

        let identifier = "episode-paused-\(documentID.uuidString)"
        let docIDString = documentID.uuidString
        let notificationTitle = String(localized: "Generation paused")
        let notificationBody = String(localized: "\(title) will resume as soon as you reopen the app.")

        Self.fetchSettings { status, summary in
            DispatchQueue.main.async {
                MainActor.assumeIsolated {
                    NotificationManager.shared.authorizationStatus = status
                }
            }
            guard status == .authorized || status == .provisional || status == .ephemeral else {
                #if DEBUG
                print("[NotificationManager] Cannot deliver paused notification; settings: \(summary)")
                #else
                _ = summary
                #endif
                return
            }

            let content = UNMutableNotificationContent()
            content.title = notificationTitle
            content.body = notificationBody
            content.sound = nil
            content.userInfo = [Self.documentIDUserInfoKey: docIDString]

            let request = UNNotificationRequest(identifier: identifier, content: content, trigger: nil)
            Self.addRequest(request, label: "episode-paused")
        }
    }

    #if DEBUG
    /// Schedules a 3-second test notification with a unique UUID identifier and logs
    /// full `UNNotificationSettings` plus pending request count for delivery diagnostics.
    func scheduleTestNotification(completion: @escaping @MainActor (String) -> Void) {
        requestAuthorizationIfNeeded { status in
            guard status == .authorized || status == .provisional || status == .ephemeral else {
                completion(String(localized: "Notifications are disabled (\(Self.statusLabel(status))). Please enable them in iOS Settings."))
                return
            }

            let uniqueID = "test-notification-\(UUID().uuidString)"
            let testTitle = String(localized: "Test Notification")
            let testBody = String(localized: "Completion alerts work reliably — even on the lock screen.")
            Self.enqueueTestNotification(
                identifier: uniqueID,
                title: testTitle,
                body: testBody
            ) { errorMessage, pendingCount in
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        if let errorMessage {
                            completion(String(localized: "Failed to schedule notification: \(errorMessage)"))
                        } else {
                            completion(String(localized: "Test notification scheduled in 3 seconds (pending: \(pendingCount)). You can lock your iPhone now."))
                        }
                    }
                }
            }
        }
    }
    #endif

    func consumePendingDocumentID() -> UUID? {
        defer { pendingDocumentID = nil }
        return pendingDocumentID
    }

    private func handleNotificationTap(documentIDString: String) {
        if let id = UUID(uuidString: documentIDString) {
            pendingDocumentID = id
        }
    }

    // MARK: - Nonisolated UserNotifications Helpers

    nonisolated private static func fetchSettings(
        completion: @escaping @Sendable (UNAuthorizationStatus, String) -> Void
    ) {
        UNUserNotificationCenter.current().getNotificationSettings { settings in
            let status = settings.authorizationStatus
            #if DEBUG
            let summary =
                "authorizationStatus=\(debugStatusLabel(status)) (\(status.rawValue)), " +
                "alertSetting=\(settingLabel(settings.alertSetting)), " +
                "lockScreenSetting=\(settingLabel(settings.lockScreenSetting)), " +
                "alertStyle=\(alertStyleLabel(settings.alertStyle)), " +
                "soundSetting=\(settingLabel(settings.soundSetting)), " +
                "notificationCenterSetting=\(settingLabel(settings.notificationCenterSetting))"
            #else
            let summary = ""
            #endif
            completion(status, summary)
        }
    }

    nonisolated private static func addRequest(_ request: UNNotificationRequest, label: String) {
        #if DEBUG
        let identifier = request.identifier
        #endif
        UNUserNotificationCenter.current().add(request) { error in
            #if DEBUG
            if let error {
                print("[NotificationManager] Failed to add \(label) (\(identifier)): \(error.localizedDescription)")
            } else {
                UNUserNotificationCenter.current().getPendingNotificationRequests { pending in
                    print("[NotificationManager] Added \(label) (\(identifier)); pendingCount=\(pending.count)")
                }
            }
            #else
            _ = error
            _ = label
            #endif
        }
    }

    #if DEBUG
    nonisolated private static func enqueueTestNotification(
        identifier: String,
        title: String,
        body: String,
        completion: @escaping @Sendable (String?, Int) -> Void
    ) {
        let content = UNMutableNotificationContent()
        content.title = title
        content.body = body
        content.sound = .default
        content.interruptionLevel = .active

        let trigger = UNTimeIntervalNotificationTrigger(timeInterval: 3.0, repeats: false)
        let request = UNNotificationRequest(identifier: identifier, content: content, trigger: trigger)

        UNUserNotificationCenter.current().add(request) { error in
            if let error {
                print("[NotificationManager] Failed to schedule test notification (\(identifier)): \(error.localizedDescription)")
                completion(error.localizedDescription, 0)
                return
            }

            UNUserNotificationCenter.current().getPendingNotificationRequests { requests in
                let count = requests.count
                let containsID = requests.contains { $0.identifier == identifier }
                print("[NotificationManager] Scheduled 3s test notification (\(identifier)); pendingCount=\(count), foundInPending=\(containsID)")
                completion(nil, count)
            }
        }
    }
    #endif

    // MARK: - Formatting Helpers

    nonisolated static func statusLabel(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: String(localized: "Not asked")
        case .denied: String(localized: "Denied")
        case .authorized: String(localized: "Allowed")
        case .provisional: String(localized: "Provisional")
        case .ephemeral: String(localized: "Temporary")
        @unknown default: String(localized: "Unknown")
        }
    }

    #if DEBUG
    nonisolated private static func debugStatusLabel(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: "notDetermined"
        case .denied: "denied"
        case .authorized: "authorized"
        case .provisional: "provisional"
        case .ephemeral: "ephemeral"
        @unknown default: "unknown(\(status.rawValue))"
        }
    }

    nonisolated private static func settingLabel(_ setting: UNNotificationSetting) -> String {
        switch setting {
        case .notSupported: "notSupported"
        case .disabled: "disabled"
        case .enabled: "enabled"
        @unknown default: "unknown(\(setting.rawValue))"
        }
    }

    nonisolated private static func alertStyleLabel(_ style: UNAlertStyle) -> String {
        switch style {
        case .none: "none"
        case .banner: "banner"
        case .alert: "alert"
        @unknown default: "unknown(\(style.rawValue))"
        }
    }
    #endif

    // MARK: - UNUserNotificationCenterDelegate (Completion-Handler Only, Strictly Nonisolated)

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping @Sendable (UNNotificationPresentationOptions) -> Void
    ) {
        #if DEBUG
        print("[NotificationManager] willPresent: \(notification.request.identifier)")
        #endif
        completionHandler([.banner, .sound, .list])
    }

    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping @Sendable () -> Void
    ) {
        let userInfo = response.notification.request.content.userInfo
        let documentIDString = userInfo[Self.documentIDUserInfoKey] as? String
        if let documentIDString {
            Task { @MainActor in
                NotificationManager.shared.handleNotificationTap(documentIDString: documentIDString)
            }
        }
        completionHandler()
    }
}
