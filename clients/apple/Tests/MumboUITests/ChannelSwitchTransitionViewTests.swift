import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

@MainActor
final class ChannelSwitchTransitionViewTests: XCTestCase {
    func testStatusTextUsesDisplayNameAndHandlesAllStates() {
        XCTAssertNil(ChannelSwitchPresentation.statusText(for: .idle))
        XCTAssertNil(ChannelSwitchPresentation.phaseLabel(for: .idle))
        XCTAssertNil(ChannelSwitchPresentation.accessibilitySummary(for: .idle))

        let preparing = ChannelSwitchTransition.begin(
            generation: 1,
            sourceChannelID: "root",
            targetChannelID: "lounge",
            targetChannelName: "Voice Lounge"
        )
        XCTAssertEqual(ChannelSwitchPresentation.phaseLabel(for: preparing), "Preparing…")
        XCTAssertEqual(ChannelSwitchPresentation.statusText(for: preparing), "Preparing… Voice Lounge")
        XCTAssertEqual(ChannelSwitchPresentation.accessibilityProgressValue(for: preparing), "15 percent")
        XCTAssertFalse(ChannelSwitchPresentation.statusText(for: preparing)?.contains("mumbo-lounge") ?? false)

        let connecting = preparing.advance(to: .connectingMedia, generation: 1)
        XCTAssertEqual(ChannelSwitchPresentation.phaseLabel(for: connecting), "Connecting…")
        XCTAssertEqual(ChannelSwitchPresentation.accessibilityProgressValue(for: connecting), "55 percent")

        let finalizing = connecting.advance(to: .finalizing, generation: 1)
        XCTAssertEqual(ChannelSwitchPresentation.phaseLabel(for: finalizing), "Finalizing…")
        XCTAssertEqual(ChannelSwitchPresentation.accessibilityProgressValue(for: finalizing), "90 percent")

        let failed = finalizing.fail(message: "Connection timed out", generation: 1)
        XCTAssertEqual(ChannelSwitchPresentation.statusText(for: failed), "Connection timed out")
        XCTAssertEqual(ChannelSwitchPresentation.tintColor(for: failed), .orange)
        XCTAssertNil(ChannelSwitchPresentation.phaseLabel(for: failed))
    }

    func testReduceMotionDisablesShimmerAndSpringMotion() {
        let switching = ChannelSwitchTransition.begin(
            generation: 3,
            sourceChannelID: "a",
            targetChannelID: "b",
            targetChannelName: "Studio"
        )
        XCTAssertTrue(ChannelSwitchPresentation.shouldAnimateShimmer(for: switching, reduceMotion: false))
        XCTAssertFalse(ChannelSwitchPresentation.shouldAnimateShimmer(for: switching, reduceMotion: true))
        XCTAssertFalse(ChannelSwitchPresentation.shouldAnimateShimmer(for: .idle, reduceMotion: false))
        XCTAssertTrue(ChannelSwitchPresentation.shouldUseSpringMotion(reduceMotion: false))
        XCTAssertFalse(ChannelSwitchPresentation.shouldUseSpringMotion(reduceMotion: true))
    }

    func testJoinButtonDisablesOnlyMatchingInFlightTargetOrCoarseLoading() {
        let switchingToB = ChannelSwitchTransition.begin(
            generation: 2,
            sourceChannelID: "a",
            targetChannelID: "b",
            targetChannelName: "Room B"
        )
        XCTAssertTrue(
            ChannelSwitchPresentation.isJoinButtonDisabled(channelID: "b", transition: switchingToB, isLoading: false)
        )
        XCTAssertFalse(
            ChannelSwitchPresentation.isJoinButtonDisabled(channelID: "c", transition: switchingToB, isLoading: false),
            "Superseding clicks to another channel must remain enabled"
        )
        XCTAssertTrue(
            ChannelSwitchPresentation.isJoinButtonDisabled(channelID: "c", transition: .idle, isLoading: true)
        )
        XCTAssertFalse(
            ChannelSwitchPresentation.isJoinButtonDisabled(channelID: "c", transition: .idle, isLoading: false)
        )
    }

    func testViewsInstantiateAndRenderAcrossAllStates() {
        let states: [ChannelSwitchTransition] = [
            .idle,
            ChannelSwitchTransition.begin(generation: 1, sourceChannelID: "a", targetChannelID: "b", targetChannelName: "Lounge"),
            ChannelSwitchTransition.begin(generation: 2, sourceChannelID: "a", targetChannelID: "b", targetChannelName: "Lounge").advance(to: .connectingMedia, generation: 2),
            ChannelSwitchTransition.begin(generation: 3, sourceChannelID: "a", targetChannelID: "b", targetChannelName: "Lounge").advance(to: .finalizing, generation: 3),
            ChannelSwitchTransition.begin(generation: 4, sourceChannelID: "a", targetChannelID: "b", targetChannelName: "Lounge").fail(message: "Unable to connect", generation: 4)
        ]

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            for state in states {
                let container = VStack(spacing: 8) {
                    ChannelSwitchProgressBar(transition: state)
                    ChannelSwitchStatusCapsule(transition: state, onRetry: {}, onDismiss: {})
                    ChannelRowSwitchingIndicator(progress: state.progress)
                }
                .environment(\.colorScheme, scheme)
                .frame(width: 320, height: 80)

                let renderer = ImageRenderer(content: container)
                XCTAssertNotNil(renderer.cgImage, "Expected view hierarchy to render cleanly (scheme=\(scheme), status=\(state.status))")
            }
        }
    }

    func testLeafObserverViewsInstantiateAndRenderAcrossStates() {
        let switchStore = MumboChannelSwitchStore()
        let states: [ChannelSwitchTransition] = [
            .idle,
            ChannelSwitchTransition.begin(generation: 1, sourceChannelID: "a", targetChannelID: "b", targetChannelName: "Lounge"),
            ChannelSwitchTransition.begin(generation: 2, sourceChannelID: "a", targetChannelID: "b", targetChannelName: "Lounge").advance(to: .connectingMedia, progress: 0.78, generation: 2),
            ChannelSwitchTransition.begin(generation: 3, sourceChannelID: "a", targetChannelID: "b", targetChannelName: "Lounge").fail(message: "Unable to connect", generation: 3)
        ]

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            for state in states {
                switchStore.update(state)
                let container = VStack(spacing: 8) {
                    LiveChannelSwitchHeaderOverlay(switchStore: switchStore, onRetry: {}, onDismiss: {})
                    LiveChannelSwitchProgressBar(switchStore: switchStore)
                    LiveChannelSwitchStatusCapsule(switchStore: switchStore, onRetry: {}, onDismiss: {})
                    LiveChannelSwitchRowIndicator(switchStore: switchStore, channelID: "b")
                    LiveChannelSwitchRowIndicator(switchStore: switchStore, channelID: "other")
                }
                .environment(\.colorScheme, scheme)
                .frame(width: 320, height: 100)

                let renderer = ImageRenderer(content: container)
                XCTAssertNotNil(
                    renderer.cgImage,
                    "Expected leaf switch views to render cleanly (scheme=\(scheme), status=\(state.status))"
                )
            }
        }
    }
}
