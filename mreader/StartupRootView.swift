import SwiftUI

/// Keeps the real shelf alive behind the branded launch overlay so startup work can
/// progress without exposing intermediate NavigationStack/TabView layout states.
struct StartupRootView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @StateObject private var library = ComicLibraryStore()
    @StateObject private var launchState = AppLaunchState()

    var body: some View {
        ZStack {
            Color(LaunchExperienceMetrics.backgroundColorName)
                .ignoresSafeArea()

            ContentView(library: library)
                // Short shelf/statistics pages use pull-to-refresh ScrollViews. Let
                // SwiftUI bounce only when content actually exceeds the viewport so
                // dragging a short page cannot reveal a screenful of empty space.
                .scrollBounceBehavior(.basedOnSize)
                .transaction { transaction in
                    if launchState.phase.showsOverlay {
                        transaction.animation = nil
                        transaction.disablesAnimations = true
                    }
                }
                .allowsHitTesting(!launchState.phase.showsOverlay)
                .accessibilityHidden(launchState.phase.showsOverlay)

            if launchState.phase.showsOverlay {
                LaunchOverlayView(phase: launchState.phase, reduceMotion: reduceMotion)
                    .zIndex(1)
            }
        }
        .task(id: reduceMotion) {
            await launchState.start(animation: LaunchExperienceMetrics.revealAnimation(reduceMotion: reduceMotion)) {
                await library.waitUntilLoaded()
            }
        }
    }
}
