import Testing
@testable import mreader

@MainActor
struct StartupPresentationTests {
    @Test func launchCoverCanEndAsSoonAsShelfIsReady() {
        #expect(
            StartupRootView.minimumCoverDurationNanoseconds
                == LaunchExperienceMetrics.minimumDisplayDurationNanoseconds
        )
        #expect(StartupRootView.minimumCoverDurationNanoseconds == 0)
    }
}
