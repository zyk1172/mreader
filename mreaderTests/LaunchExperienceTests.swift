import Foundation
import Testing
@testable import mreader

@Suite(.serialized)
@MainActor
struct LaunchExperienceTests {
    @Test func firstFrameStartsWithVisibleOverlay() {
        let state = AppLaunchState()

        #expect(state.phase == .launching)
        #expect(state.phase.showsOverlay)
        #expect(state.phase.overlayOpacity == 1)
    }

    @Test func preparationKeepsTheOverlayVisibleUntilTheShelfIsReady() async {
        let state = AppLaunchState()
        await state.start(animation: nil) {
            await Task.yield()
            #expect(state.phase == .launching)
            #expect(state.phase.showsOverlay)
        }

        #expect(state.phase == .ready)
        #expect(!state.phase.showsOverlay)
    }

    @Test func cancelledPreparationCanBeReplacedWithoutReplayingTheReveal() async {
        let state = AppLaunchState()
        await Task { @MainActor in
            await state.start(animation: nil) {
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }.value
        #expect(state.phase == .launching)

        await state.start(animation: nil) {}
        #expect(state.phase == .ready)

        await state.start(animation: nil) {
            Issue.record("A ready scene should not prepare the launch cover again")
        }
        #expect(state.phase == .ready)
    }

    @Test func staticAndSwiftUILaunchStagesShareVisualContract() {
        #expect(LaunchExperienceMetrics.backgroundColorName == "LaunchBackground")
        #expect(LaunchExperienceMetrics.glyphImageName == "LaunchGlyph")
        #expect(LaunchExperienceMetrics.artworkVerticalRatio == 0.40)
        #expect(LaunchExperienceMetrics.artworkPointSize == 108)
        #expect(LaunchExperienceMetrics.brandBottomPadding == 28)
        #expect(LaunchExperienceMetrics.labelSpacing == 5)
    }

    @Test func launchCopyMatchesTheStoryboardResources() {
        let table = "LaunchScreen"
        #expect(LaunchExperienceCopy.brandLine == Bundle.main.localizedString(forKey: "mainLabel.text", value: nil, table: table))
        #expect(LaunchExperienceCopy.capabilitiesLine == Bundle.main.localizedString(forKey: "capabilitiesLabel.text", value: nil, table: table))
        #expect(LaunchExperienceCopy.brandLine.hasPrefix("MReader"))
        #expect(LaunchExperienceCopy.capabilitiesLine.contains("AI"))
    }

    @Test(arguments: [
        (0, 0, StartupRemoteSyncOutcome.noRemoteSources),
        (2, 0, StartupRemoteSyncOutcome.success),
        (2, 1, StartupRemoteSyncOutcome.partialFailure),
        (2, 2, StartupRemoteSyncOutcome.failure),
        (2, 9, StartupRemoteSyncOutcome.failure)
    ])
    func startupRemoteSyncFeedbackMatchesAggregateResult(
        _ input: (Int, Int, StartupRemoteSyncOutcome)
    ) {
        #expect(
            StartupRemoteSyncOutcome.resolve(
                expectedSourceCount: input.0,
                failedSourceCount: input.1
            ) == input.2
        )
    }
}
