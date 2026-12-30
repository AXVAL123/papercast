import SwiftData
import SwiftUI

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(\.scenePhase) private var scenePhase

    @AppStorage("hasCompletedOnboarding") private var hasCompletedOnboarding = false

    @State private var settings = AppSettings()
    @State private var renderer = EpisodeRenderer()
    @State private var player = PodcastAudioPlayer()
    @State private var isShowingOnboarding = false

    var body: some View {
        LibraryView(
            settings: settings,
            renderer: renderer,
            player: player
        )
        .onAppear {
            player.configure(modelContext: modelContext, settings: settings)
            let activePlayer = player
            renderer.isPlaybackActiveProvider = { [weak activePlayer] in
                activePlayer?.isPlaying ?? false
            }
            renderer.onEpisodeCompleted = { _ in
                // Completed episodes transition seamlessly inside PlayerView when open,
                // or become immediately playable in LibraryView.
            }
            if !hasCompletedOnboarding {
                isShowingOnboarding = true
            }
        }
        .sheet(isPresented: $isShowingOnboarding, onDismiss: {
            hasCompletedOnboarding = true
        }) {
            OnboardingView {
                hasCompletedOnboarding = true
            }
        }
        .onChange(of: scenePhase) { _, newPhase in
            switch newPhase {
            case .active:
                renderer.updateScenePhase(isBackground: false, modelContext: modelContext, settings: settings)
            case .background:
                player.savePlaybackPosition(force: true)
                renderer.updateScenePhase(isBackground: true, modelContext: modelContext, settings: settings)
            case .inactive:
                player.savePlaybackPosition(force: true)
            @unknown default:
                break
            }
        }
    }
}

#Preview {
    ContentView()
        .modelContainer(for: [AudioDocument.self], inMemory: true)
}
