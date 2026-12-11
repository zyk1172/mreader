import Combine
import SwiftUI

/// Geometry matching LaunchScreen.storyboard, plus the SwiftUI reveal timing.
nonisolated enum LaunchExperienceMetrics {
    static let backgroundColorName = "LaunchBackground"
    static let glyphImageName = "LaunchGlyph"
    static let artworkVerticalRatio: CGFloat = 0.40
    static let artworkPointSize: CGFloat = 108
    static let brandBottomPadding: CGFloat = 28
    static let labelSpacing: CGFloat = 5
    static let expandedScale: CGFloat = 1.28
    static let revealDuration: Double = 0.34
    static let reducedMotionFadeDuration: Double = 0.16
    static let overlayAccessibilityIdentifier = "mreader.launch.overlay"

    static func revealAnimation(reduceMotion: Bool) -> Animation {
        if reduceMotion {
            return .easeOut(duration: reducedMotionFadeDuration)
        }
        return .timingCurve(0.32, 0, 0.48, 1, duration: revealDuration)
    }
}

nonisolated enum LaunchPhase: Equatable {
    case launching
    case revealing
    case ready

    var showsOverlay: Bool { self != .ready }
    var overlayOpacity: Double { self == .launching ? 1 : 0 }

    func overlayScale(reduceMotion: Bool) -> CGFloat {
        self == .revealing && !reduceMotion ? LaunchExperienceMetrics.expandedScale : 1
    }
}

nonisolated enum LaunchExperienceCopy {
    static let brandLine = NSLocalizedString("mainLabel.text", tableName: "LaunchScreen", comment: "Launch headline")
    static let capabilitiesLine = NSLocalizedString("capabilitiesLabel.text", tableName: "LaunchScreen", comment: "Launch subtitle")
}

/// Holds the cover until the local shelf is ready and the reveal has finished.
@MainActor
final class AppLaunchState: ObservableObject {
    @Published private(set) var phase: LaunchPhase = .launching

    func start(animation: Animation?, prepare: @MainActor () async -> Void) async {
        guard phase == .launching, !Task.isCancelled else { return }
        await prepare()
        // A replacement view task may have finished preparing the same shelf.
        guard phase == .launching, !Task.isCancelled else { return }

        withAnimation(animation, completionCriteria: .removed) {
            phase = .revealing
        } completion: {
            self.phase = .ready
        }
    }
}

struct LaunchOverlayView: View {
    let phase: LaunchPhase
    let reduceMotion: Bool

    var body: some View {
        GeometryReader { proxy in
            ZStack {
                Color(LaunchExperienceMetrics.backgroundColorName)

                Image(LaunchExperienceMetrics.glyphImageName)
                    .resizable()
                    .scaledToFit()
                    .frame(
                        width: LaunchExperienceMetrics.artworkPointSize,
                        height: LaunchExperienceMetrics.artworkPointSize
                    )
                    .position(
                        x: proxy.size.width * 0.5,
                        y: proxy.size.height * LaunchExperienceMetrics.artworkVerticalRatio
                    )
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
            .scaleEffect(
                phase.overlayScale(reduceMotion: reduceMotion),
                anchor: UnitPoint(x: 0.5, y: LaunchExperienceMetrics.artworkVerticalRatio)
            )
            .overlay(alignment: .bottom) {
                VStack(spacing: LaunchExperienceMetrics.labelSpacing) {
                    Text(verbatim: LaunchExperienceCopy.brandLine)
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color(red: 0.118, green: 0.145, blue: 0.188))
                        .lineLimit(1)
                        .minimumScaleFactor(0.78)

                    Text(verbatim: LaunchExperienceCopy.capabilitiesLine)
                        .font(.system(size: 14, weight: .medium))
                        .foregroundStyle(Color(red: 0.400, green: 0.447, blue: 0.518))
                        .lineLimit(1)
                        .minimumScaleFactor(0.62)
                }
                .padding(.horizontal, 24)
                // Keep the copy at a fixed distance from the full-screen bottom
                // edge during the handoff from the system launch storyboard.
                .padding(.bottom, LaunchExperienceMetrics.brandBottomPadding)
            }
            .clipped()
        }
        .ignoresSafeArea()
        .opacity(phase.overlayOpacity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(LaunchExperienceMetrics.overlayAccessibilityIdentifier)
    }
}
