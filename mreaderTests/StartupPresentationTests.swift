import Foundation
import Testing
@testable import mreader

@MainActor
struct StartupPresentationTests {
    @Test func coverExpandsOnlyDuringRevealWithMotionEnabled() {
        #expect(LaunchPhase.launching.overlayScale(reduceMotion: false) == 1)
        #expect(LaunchPhase.revealing.overlayScale(reduceMotion: false) == 1.28)
        #expect(LaunchPhase.revealing.overlayScale(reduceMotion: true) == 1)
    }

    @Test func shelfRemainsGatedUntilTheRevealFinishes() {
        #expect(LaunchPhase.revealing.showsOverlay)
        #expect(LaunchPhase.revealing.overlayOpacity == 0)
        #expect(!LaunchPhase.ready.showsOverlay)
    }
}
