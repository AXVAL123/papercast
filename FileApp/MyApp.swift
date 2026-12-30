import SwiftData
import SwiftUI
import UserNotifications

@main
struct MyApp: App {
    /// Strongly retained reference so `UNUserNotificationCenter.current().delegate` (which is weak)
    /// stays alive for the entire app lifetime.
    private let notificationManager = NotificationManager.shared

    init() {
        UNUserNotificationCenter.current().delegate = NotificationManager.shared
        NotificationManager.shared.configure()
    }

    var sharedModelContainer: ModelContainer = {
        let schema = Schema([AudioDocument.self])
        let configuration = ModelConfiguration(schema: schema, isStoredInMemoryOnly: false)
        do {
            return try ModelContainer(for: schema, configurations: [configuration])
        } catch {
            // Safely reset stale dev store if an older schema (with TextChunk relationship) exists.
            let storeURL = configuration.url
            let fm = FileManager.default
            for suffix in ["", "-shm", "-wal"] {
                let candidate = URL(fileURLWithPath: storeURL.path() + suffix)
                try? fm.removeItem(at: candidate)
            }
            if let recreated = try? ModelContainer(for: schema, configurations: [configuration]) {
                return recreated
            }

            let fallbackConfig = ModelConfiguration(schema: schema, isStoredInMemoryOnly: true)
            do {
                return try ModelContainer(for: schema, configurations: [fallbackConfig])
            } catch {
                preconditionFailure("Could not initialize SwiftData ModelContainer: \(error)")
            }
        }
    }()

    var body: some Scene {
        WindowGroup {
            ContentView()
        }
        .modelContainer(sharedModelContainer)
    }
}
