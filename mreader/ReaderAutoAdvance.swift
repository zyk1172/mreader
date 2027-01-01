import SwiftUI
import UIKit

nonisolated enum ReaderAutoAdvancePolicy {
    static let scrollSecondsKey = "reader_auto_scroll_seconds_per_screen"
    static let pageSecondsKey = "reader_auto_page_turn_seconds"
    static let defaultScrollSeconds = 12.0
    static let defaultPageSeconds = 8.0
    static let scrollSecondsRange = 3.0...60.0
    static let pageSecondsRange = 2.0...60.0

    static func scrollSeconds(_ value: Double) -> Double {
        guard value.isFinite else { return defaultScrollSeconds }
        return min(max(value, scrollSecondsRange.lowerBound), scrollSecondsRange.upperBound)
    }

    static func pageSeconds(_ value: Double) -> Double {
        guard value.isFinite else { return defaultPageSeconds }
        return min(max(value, pageSecondsRange.lowerBound), pageSecondsRange.upperBound)
    }

    static func scrollDistance(viewportHeight: CGFloat, elapsed: TimeInterval, secondsPerScreen: Double) -> CGFloat {
        // Ignore the excess time after a hitch so resuming does not skip content.
        viewportHeight * min(max(elapsed, 0), 1.0 / 24) / scrollSeconds(secondsPerScreen)
    }

    static func nextPageIndex(from index: Int, pageCount: Int, isDoublePage: Bool) -> Int? {
        guard (0..<max(pageCount, 0)).contains(index) else { return nil }
        let lastVisible = ReaderProgressPolicy.furthestVisiblePageIndex(
            from: index, pageCount: pageCount, isDoublePage: isDoublePage
        )
        let next = lastVisible + 1
        return next < pageCount ? next : nil
    }
}

struct ReaderAutoPageTurnSchedule: Equatable {
    let currentIndex: Int
    let nextIndex: Int
    let seconds: Double
}

@MainActor
final class ReaderAutoScrollDriver {
    private weak var scrollView: UIScrollView?
    private var displayLink: CADisplayLink?
    private var timer: Timer?
    private var lastFrameTime: CFTimeInterval?
    private var bottomReachedAt: CFTimeInterval?
    private var preciseOffset: CGFloat?
    private var lastAppliedOffset: CGFloat?
    private var secondsPerScreen = ReaderAutoAdvancePolicy.defaultScrollSeconds
    private var onStop: (() -> Void)?

    func start(in scrollView: UIScrollView, secondsPerScreen: Double, onStop: @escaping () -> Void) {
        self.secondsPerScreen = secondsPerScreen
        self.onStop = onStop
        if self.scrollView === scrollView, displayLink != nil || timer != nil { return }

        invalidateFrameSources()
        self.scrollView = scrollView
        resetFrameState()
        let target = TickTarget(driver: self)
        let link = CADisplayLink(target: target, selector: #selector(TickTarget.displayTick(_:)))
        displayLink = link
        link.add(to: .main, forMode: .common)

        // On a display that never delivers its first callback, keep the reader
        // usable by measuring elapsed time with a main-run-loop timer instead.
        let watchdog = Timer(
            timeInterval: 0.25, target: target, selector: #selector(TickTarget.startFallback(_:)),
            userInfo: nil, repeats: false
        )
        timer = watchdog
        RunLoop.main.add(watchdog, forMode: .common)
    }

    func stop() {
        invalidateFrameSources()
        scrollView = nil
        onStop = nil
        resetFrameState()
    }

    private func invalidateFrameSources() {
        displayLink?.invalidate()
        displayLink = nil
        timer?.invalidate()
        timer = nil
    }

    private func advanceFromDisplay(_ link: CADisplayLink) {
        timer?.invalidate()
        timer = nil
        advance(at: link.targetTimestamp)
    }

    private func startFallback(target: TickTarget) {
        invalidateFrameSources()
        let fallback = Timer(
            timeInterval: 1.0 / 60, target: target, selector: #selector(TickTarget.timerTick(_:)),
            userInfo: nil, repeats: true
        )
        timer = fallback
        RunLoop.main.add(fallback, forMode: .common)
    }

    private func resetFrameState() {
        lastFrameTime = nil
        bottomReachedAt = nil
        preciseOffset = nil
        lastAppliedOffset = nil
    }

    private func finish() {
        let callback = onStop
        stop()
        callback?()
    }

    private func advance(at frameTime: CFTimeInterval) {
        guard let scrollView, scrollView.window != nil else {
            finish()
            return
        }
        guard !scrollView.isDragging else {
            finish()
            return
        }
        guard !scrollView.isDecelerating, scrollView.bounds.height > 1, scrollView.contentSize.height > 0 else {
            resetFrameState()
            return
        }

        let elapsed = lastFrameTime.map { frameTime - $0 } ?? 0
        lastFrameTime = frameTime
        let inset = scrollView.adjustedContentInset
        let minimum = -inset.top
        let maximum = max(minimum, scrollView.contentSize.height - scrollView.bounds.height + inset.bottom)
        let visibleHeight = max(1, scrollView.bounds.height - inset.top - inset.bottom)
        let current = scrollView.contentOffset
        // Keep subpixel movement between frames, even if UIKit rounds the actual offset.
        let origin = lastAppliedOffset == current.y ? preciseOffset ?? current.y : current.y
        let distance = ReaderAutoAdvancePolicy.scrollDistance(
            viewportHeight: visibleHeight, elapsed: elapsed, secondsPerScreen: secondsPerScreen
        )
        let next = min(max(origin + distance, minimum), maximum)
        preciseOffset = next
        if next != current.y {
            scrollView.setContentOffset(CGPoint(x: current.x, y: next), animated: false)
        }
        lastAppliedOffset = scrollView.contentOffset.y

        // Give the lazy layout time to refine its height near the end of the book.
        if next < maximum {
            bottomReachedAt = nil
        } else if let bottomReachedAt {
            if frameTime - bottomReachedAt >= 0.15 { finish() }
        } else {
            bottomReachedAt = frameTime
        }
    }

    private final class TickTarget: NSObject {
        weak var driver: ReaderAutoScrollDriver?

        init(driver: ReaderAutoScrollDriver) {
            self.driver = driver
        }

        @objc func displayTick(_ link: CADisplayLink) {
            guard let driver else {
                link.invalidate()
                return
            }
            driver.advanceFromDisplay(link)
        }

        @objc func startFallback(_: Timer) {
            driver?.startFallback(target: self)
        }

        @objc func timerTick(_ timer: Timer) {
            guard let driver else {
                timer.invalidate()
                return
            }
            driver.advance(at: CACurrentMediaTime())
        }
    }
}

struct ReaderAutoAdvanceControls: View {
    let title: String
    let intervalLabel: String
    let range: ClosedRange<Double>
    @Binding var seconds: Double
    let isRunning: Bool
    let canStart: Bool
    let onToggle: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(title)
                .font(.headline)

            Text(intervalLabel.localizedFormat(Int(seconds.rounded())))
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.secondary)

            Slider(value: $seconds, in: range, step: 1)
                .accessibilityLabel(title)
                .accessibilityValue(intervalLabel.localizedFormat(Int(seconds.rounded())))
                .accessibilityIdentifier("mreader.reader.autoAdvance.interval")

            Button(action: onToggle) {
                Label(
                    (isRunning ? "reader.autoAdvance.pause" : "reader.autoAdvance.start").localized,
                    systemImage: isRunning ? "pause.fill" : "play.fill"
                )
                .frame(maxWidth: .infinity, minHeight: 32)
            }
            .buttonStyle(.borderedProminent)
            .disabled(!isRunning && !canStart)
            .accessibilityIdentifier("mreader.reader.autoAdvance.toggle")
        }
        .frame(idealWidth: 240)
        .padding(16)
    }
}
