import CoreGraphics
import Testing
@testable import mreader

struct ReaderAutoAdvanceTests {
    @Test(arguments: [30, 60, 120])
    func scrollingCoversOneScreenAtDifferentRefreshRates(framesPerSecond: Int) {
        let secondsPerScreen = 3.0
        let movement = ReaderAutoAdvancePolicy.scrollDistance(
            viewportHeight: 800, elapsed: 1 / Double(framesPerSecond), secondsPerScreen: secondsPerScreen
        )
        let distance = movement * CGFloat(Double(framesPerSecond) * secondsPerScreen)
        #expect(abs(distance - 800) < 0.001)
    }

    @Test
    func scrollSpeedRespondsToElapsedTimeWithoutCatchingUpAfterALongStall() {
        let normal = ReaderAutoAdvancePolicy.scrollDistance(viewportHeight: 800, elapsed: 1.0 / 120, secondsPerScreen: 6)
        let skippedFrame = ReaderAutoAdvancePolicy.scrollDistance(viewportHeight: 800, elapsed: 1.0 / 60, secondsPerScreen: 6)
        let faster = ReaderAutoAdvancePolicy.scrollDistance(viewportHeight: 800, elapsed: 1.0 / 120, secondsPerScreen: 3)
        let afterStall = ReaderAutoAdvancePolicy.scrollDistance(viewportHeight: 800, elapsed: 2, secondsPerScreen: 6)
        #expect(abs(skippedFrame - 2 * normal) < 0.001)
        #expect(abs(faster - 2 * normal) < 0.001)
        #expect(afterStall < 6)
    }

    @Test
    func pageTurnsRespectSpreadBoundariesAndStopAtTheEnd() {
        #expect(ReaderAutoAdvancePolicy.nextPageIndex(from: 0, pageCount: 5, isDoublePage: false) == 1)
        #expect(ReaderAutoAdvancePolicy.nextPageIndex(from: 1, pageCount: 5, isDoublePage: true) == 2)
        #expect(ReaderAutoAdvancePolicy.nextPageIndex(from: 2, pageCount: 5, isDoublePage: true) == 4)
        #expect(ReaderAutoAdvancePolicy.nextPageIndex(from: 4, pageCount: 5, isDoublePage: true) == nil)
        #expect(ReaderAutoAdvancePolicy.nextPageIndex(from: 2, pageCount: 4, isDoublePage: true) == nil)
        #expect(ReaderAutoAdvancePolicy.nextPageIndex(from: 4, pageCount: 5, isDoublePage: false) == nil)
        #expect(ReaderAutoAdvancePolicy.nextPageIndex(from: 0, pageCount: 0, isDoublePage: false) == nil)
    }

    @Test
    func persistedIntervalsAreBoundedAndIndependent() {
        #expect(ReaderAutoAdvancePolicy.scrollSeconds(1) == 3)
        #expect(ReaderAutoAdvancePolicy.pageSeconds(1) == 2)
        #expect(ReaderAutoAdvancePolicy.scrollSeconds(90) == 60)
        #expect(ReaderAutoAdvancePolicy.pageSeconds(.infinity) == ReaderAutoAdvancePolicy.defaultPageSeconds)
    }
}
