import CoreGraphics
import Foundation
import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

final class Issue1059MotionTokensAndPolishTests: XCTestCase {
    // MARK: - 1. Centralized Motion Tokens & Deterministic Parameters

    func testAllSixCanonicalMotionTokensExistWithDeterministicParameters() {
        XCTAssertEqual(MumboMotionTokenKind.allCases.count, 6)
        XCTAssertEqual(MumboMotionTokens.allSpecs.count, 6)
        XCTAssertEqual(
            Set(MumboMotionTokens.allSpecs.map(\.kind)),
            Set(MumboMotionTokenKind.allCases)
        )

        // Exact spring parameters.
        XCTAssertEqual(
            MumboMotionTokens.floatingControlAppearSpec.normalCurve,
            .spring(response: 0.28, dampingFraction: 0.82, blendDuration: 0.0)
        )
        XCTAssertEqual(MumboMotionTokens.floatingControlAppearSpec.reducedMotionDuration, 0.14)

        XCTAssertEqual(
            MumboMotionTokens.bannerSlideSpec.normalCurve,
            .spring(response: 0.28, dampingFraction: 0.86, blendDuration: 0.0)
        )
        XCTAssertEqual(MumboMotionTokens.bannerSlideSpec.reducedMotionDuration, 0.14)

        XCTAssertEqual(
            MumboMotionTokens.badgePopSpec.normalCurve,
            .spring(response: 0.26, dampingFraction: 0.72, blendDuration: 0.0)
        )
        XCTAssertEqual(MumboMotionTokens.badgePopSpec.reducedMotionDuration, 0.12)

        XCTAssertEqual(
            MumboMotionTokens.interactivePressSpec.normalCurve,
            .spring(response: 0.20, dampingFraction: 0.86, blendDuration: 0.0)
        )
        XCTAssertEqual(MumboMotionTokens.interactivePressSpec.reducedMotionDuration, 0.10)

        // Exact eased curve parameters.
        XCTAssertEqual(
            MumboMotionTokens.selectionHighlightSpec.normalCurve,
            .easeInOut(duration: 0.22)
        )
        XCTAssertEqual(MumboMotionTokens.selectionHighlightSpec.reducedMotionDuration, 0.12)

        XCTAssertEqual(
            MumboMotionTokens.stateCrossfadeSpec.normalCurve,
            .easeInOut(duration: 0.18)
        )
        XCTAssertEqual(MumboMotionTokens.stateCrossfadeSpec.reducedMotionDuration, 0.12)
    }

    func testAllMotionTokensHaveNonZeroTimingsAndDeterministicReduceMotionFallbacks() {
        for kind in MumboMotionTokenKind.allCases {
            let spec = MumboMotionTokens.spec(for: kind)
            XCTAssertGreaterThan(spec.nominalDuration, 0, "\(kind.rawValue) must have non-zero normal duration")
            XCTAssertLessThanOrEqual(spec.nominalDuration, 0.40, "\(kind.rawValue) should remain snappy per Apple HIG")
            XCTAssertGreaterThan(spec.reducedMotionDuration, 0, "\(kind.rawValue) must have non-zero Reduce Motion fade duration")
            XCTAssertLessThanOrEqual(spec.reducedMotionDuration, 0.15, "\(kind.rawValue) Reduce Motion fade must stay <= 0.15s")
            XCTAssertLessThanOrEqual(
                spec.reducedMotionDuration,
                spec.nominalDuration,
                "\(kind.rawValue) Reduce Motion duration should not exceed normal timing"
            )
            XCTAssertFalse(
                spec.allowsSpatialDisplacementUnderReduceMotion,
                "\(kind.rawValue) must forbid spatial displacement under Reduce Motion"
            )

            // Determinism across repeated calls.
            let normalA = MumboMotionTokens.animation(for: kind, reduceMotion: false)
            let normalB = MumboMotionTokens.animation(for: kind, reduceMotion: false)
            let reducedA = MumboMotionTokens.animation(for: kind, reduceMotion: true)
            let reducedB = MumboMotionTokens.animation(for: kind, reduceMotion: true)

            XCTAssertEqual(normalA, normalB, "\(kind.rawValue) normal animation must be deterministic")
            XCTAssertEqual(reducedA, reducedB, "\(kind.rawValue) reduced animation must be deterministic")
            XCTAssertNotEqual(normalA, reducedA, "\(kind.rawValue) Reduce Motion must select deterministic fallback curve")

            // Direct named accessors match spec lookup.
            switch kind {
            case .floatingControlAppear:
                XCTAssertEqual(MumboMotionTokens.floatingControlAppear(reduceMotion: false), normalA)
                XCTAssertEqual(MumboMotionTokens.floatingControlAppear(reduceMotion: true), reducedA)
            case .bannerSlide:
                XCTAssertEqual(MumboMotionTokens.bannerSlide(reduceMotion: false), normalA)
                XCTAssertEqual(MumboMotionTokens.bannerSlide(reduceMotion: true), reducedA)
            case .badgePop:
                XCTAssertEqual(MumboMotionTokens.badgePop(reduceMotion: false), normalA)
                XCTAssertEqual(MumboMotionTokens.badgePop(reduceMotion: true), reducedA)
            case .interactivePress:
                XCTAssertEqual(MumboMotionTokens.interactivePress(reduceMotion: false), normalA)
                XCTAssertEqual(MumboMotionTokens.interactivePress(reduceMotion: true), reducedA)
            case .selectionHighlight:
                XCTAssertEqual(MumboMotionTokens.selectionHighlight(reduceMotion: false), normalA)
                XCTAssertEqual(MumboMotionTokens.selectionHighlight(reduceMotion: true), reducedA)
            case .stateCrossfade:
                XCTAssertEqual(MumboMotionTokens.stateCrossfade(reduceMotion: false), normalA)
                XCTAssertEqual(MumboMotionTokens.stateCrossfade(reduceMotion: true), reducedA)
            }

            // Optional spatial displacement animation is nil under Reduce Motion.
            XCTAssertNotNil(MumboMotionTokens.spatialDisplacementAnimation(for: kind, reduceMotion: false))
            XCTAssertNil(MumboMotionTokens.spatialDisplacementAnimation(for: kind, reduceMotion: true))
        }
    }

    func testReduceMotionZeroesAllSpatialDisplacementsAndNeutralizesScale() {
        XCTAssertEqual(MumboMotionTokens.floatingControlEntryScale(reduceMotion: false), 0.85)
        XCTAssertEqual(MumboMotionTokens.floatingControlEntryScale(reduceMotion: true), 1.0)

        XCTAssertEqual(MumboMotionTokens.floatingControlEntryOffsetY(reduceMotion: false), 8.0)
        XCTAssertEqual(MumboMotionTokens.floatingControlEntryOffsetY(reduceMotion: true), 0.0)

        XCTAssertEqual(MumboMotionTokens.attachmentTileEntryScale(reduceMotion: false), 0.88)
        XCTAssertEqual(MumboMotionTokens.attachmentTileEntryScale(reduceMotion: true), 1.0)

        XCTAssertEqual(MumboMotionTokens.pressScale(isPressed: true, reduceMotion: false), 0.94)
        XCTAssertEqual(MumboMotionTokens.pressScale(isPressed: true, reduceMotion: true), 1.0)
        XCTAssertEqual(MumboMotionTokens.pressScale(isPressed: false, reduceMotion: false), 1.0)
        XCTAssertEqual(MumboMotionTokens.pressScale(isPressed: false, reduceMotion: true), 1.0)

        XCTAssertEqual(MumboMotionTokens.disclosureChevronDegrees(isExpanded: false), 0.0)
        XCTAssertEqual(MumboMotionTokens.disclosureChevronDegrees(isExpanded: true), 90.0)
    }

    // MARK: - 2. Offline Component Render Smoke Under Normal & Reduce Motion

    @MainActor
    func testAnimatedComponentsRenderCleanlyOffline() {
        let transitions: [AnyTransition] = [
            MumboMotionTokens.floatingControlTransition(reduceMotion: false),
            MumboMotionTokens.floatingControlTransition(reduceMotion: true),
            MumboMotionTokens.bannerSlideTransition(edge: .bottom, reduceMotion: false),
            MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: true),
            MumboMotionTokens.badgePopTransition(reduceMotion: false),
            MumboMotionTokens.badgePopTransition(reduceMotion: true),
            MumboMotionTokens.attachmentTileTransition(reduceMotion: false),
            MumboMotionTokens.attachmentTileTransition(reduceMotion: true),
            MumboMotionTokens.typingIndicatorTransition(reduceMotion: false),
            MumboMotionTokens.typingIndicatorTransition(reduceMotion: true),
            MumboMotionTokens.toolbarControlTransition(reduceMotion: false),
            MumboMotionTokens.toolbarControlTransition(reduceMotion: true),
            MumboMotionTokens.disclosureTransition(reduceMotion: false),
            MumboMotionTokens.disclosureTransition(reduceMotion: true)
        ]
        XCTAssertEqual(transitions.count, 14)

        let stack = VStack(alignment: .leading, spacing: 8) {
            MumboReactionPillsView(
                reactions: [
                    MumboReactionSummary(emoji: "👍", count: 3, reactedByMe: true),
                    MumboReactionSummary(emoji: "🔥", count: 1, reactedByMe: false)
                ],
                alignment: .leading,
                onToggle: { _ in },
                onAddReaction: {}
            )
            HStack(spacing: 8) {
                MumboDirectMessageBadgeView(count: 12)
                MumboMentionBadgeView(count: 2)
                LiveStreamChannelBadge(count: 2)
                MumboAudioMixRouteBadge(kind: .serverMix)
                MumboAudioMixRouteBadge(kind: .splitTrackLocalFX)
            }
            ToastView(toast: MumboToast(type: .success, message: "Connected"))
            Button("Press") {}
                .buttonStyle(MumboInteractivePressButtonStyle())
        }
        .padding(12)
        .frame(width: 360)

        XCTAssertNotNil(ImageRenderer(content: stack).cgImage)
    }

    // MARK: - 3. Audited Control Wiring & Red-Line Regression Guards

    func testAuditedControlsUseValueScopedMotionTokensAcrossAppleUI() throws {
        let appleRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let uiRoot = appleRoot.appendingPathComponent("Sources/MumboUI")

        let messagesSource = try String(contentsOf: uiRoot.appendingPathComponent("MessagesView.swift"), encoding: .utf8)
        XCTAssertTrue(messagesSource.contains("showsScrollToBottomButton"))
        XCTAssertTrue(messagesSource.contains("MumboMotionTokens.floatingControlAppear(reduceMotion:"))
        XCTAssertTrue(messagesSource.contains("MumboMotionTokens.floatingControlTransition(reduceMotion:"))
        XCTAssertTrue(messagesSource.contains("MumboMotionTokens.badgePopTransition(reduceMotion:"))
        XCTAssertTrue(messagesSource.contains("MumboMotionTokens.bannerSlide(reduceMotion:"))
        XCTAssertTrue(messagesSource.contains("MumboMotionTokens.attachmentTileTransition(reduceMotion:"))
        XCTAssertTrue(messagesSource.contains("MumboMotionTokens.typingIndicatorTransition(reduceMotion:"))
        XCTAssertTrue(messagesSource.contains("MumboMotionTokens.selectionHighlight(reduceMotion:"))
        XCTAssertTrue(messagesSource.contains("MessagesMacPinnedHeaderOverlay"))
        XCTAssertTrue(messagesSource.contains(".contentTransition(.numericText())"))
        let pinnedOverlayRange = try XCTUnwrap(
            messagesSource.range(of: "private struct MessagesMacPinnedHeaderOverlay")
        )
        let pinnedOverlaySnippet = String(messagesSource[pinnedOverlayRange.lowerBound...])
        let offsetRange = try XCTUnwrap(pinnedOverlaySnippet.range(of: ".offset(y: offsetY)"))
        let idRange = try XCTUnwrap(pinnedOverlaySnippet.range(of: ".id(activeGroupID)"))
        XCTAssertLessThan(
            offsetRange.lowerBound,
            idRange.lowerBound,
            "MessagesMacPinnedHeaderOverlay must bind .offset(y: offsetY) inside the activeGroupID identity branch before .id(activeGroupID) so exiting headers stay frozen at their pushed-out position"
        )

        let actionsSource = try String(contentsOf: uiRoot.appendingPathComponent("MessageActionsUI.swift"), encoding: .utf8)
        XCTAssertTrue(actionsSource.contains("MumboMotionTokens.badgePopTransition(reduceMotion:"))
        XCTAssertTrue(actionsSource.contains("MumboMotionTokens.selectionHighlight(reduceMotion:"))
        XCTAssertTrue(actionsSource.contains(".contentTransition(.numericText())"))

        let rootSource = try String(contentsOf: uiRoot.appendingPathComponent("MumboRootView.swift"), encoding: .utf8)
        XCTAssertTrue(rootSource.contains("MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion)"))
        XCTAssertTrue(rootSource.contains("MumboMotionTokens.bannerSlide(reduceMotion: reduceMotion), value: store.toast?.id"))
        XCTAssertTrue(rootSource.contains("MumboMotionTokens.toolbarControlTransition(reduceMotion: reduceMotion)"))
        XCTAssertTrue(rootSource.contains("MumboMotionTokens.interactivePress(reduceMotion: reduceMotion)"))
        XCTAssertTrue(rootSource.contains("value: store.totalUnreadCount"))
        XCTAssertTrue(rootSource.contains("DetailBannerAnimationState"))

        let treeSource = try String(contentsOf: uiRoot.appendingPathComponent("ChannelTreeView.swift"), encoding: .utf8)
        XCTAssertTrue(treeSource.contains("MumboMotionTokens.disclosureChevronDegrees"))
        XCTAssertTrue(treeSource.contains("MumboMotionTokens.disclosureTransition(reduceMotion:"))
        XCTAssertTrue(treeSource.contains("MumboMotionTokens.badgePop(reduceMotion:"))
        XCTAssertTrue(treeSource.contains("MumboMotionTokens.selectionHighlight(reduceMotion: reduceMotion)"))
        XCTAssertTrue(treeSource.contains(".contentTransition(.numericText())"))

        let dmSource = try String(contentsOf: uiRoot.appendingPathComponent("DirectMessagesUI.swift"), encoding: .utf8)
        XCTAssertTrue(dmSource.contains("MumboMotionTokens.badgePop(reduceMotion:"))
        XCTAssertTrue(dmSource.contains("MumboMotionTokens.disclosureChevronDegrees"))
        XCTAssertTrue(dmSource.contains(".contentTransition(.numericText())"))

        let audioMixSource = try String(contentsOf: uiRoot.appendingPathComponent("AudioMixUI.swift"), encoding: .utf8)
        XCTAssertTrue(audioMixSource.contains("MumboMotionTokens.stateCrossfade(reduceMotion:"))
        XCTAssertTrue(audioMixSource.contains("MumboMotionTokens.bannerSlideTransition(edge: .top, reduceMotion: reduceMotion)"))

        let prefsSource = try String(contentsOf: uiRoot.appendingPathComponent("PreferencesView.swift"), encoding: .utf8)
        XCTAssertTrue(prefsSource.contains("MumboMotionTokens.stateCrossfade(reduceMotion:"))

        let mixerSource = try String(contentsOf: uiRoot.appendingPathComponent("AudioPluginMixerView.swift"), encoding: .utf8)
        XCTAssertTrue(mixerSource.contains("MumboMotionTokens.stateCrossfade(reduceMotion:"))
        XCTAssertTrue(mixerSource.contains("MumboMotionTokens.selectionHighlight(reduceMotion:"))

        // Canonical benchmark doc exists and documents all tokens & target platforms.
        let repoRoot = appleRoot.deletingLastPathComponent().deletingLastPathComponent()
        let benchmarkURL = repoRoot.appendingPathComponent("docs/ui-reference/ui-motion-and-chat-polish/README.md")
        let benchmarkDoc = try String(contentsOf: benchmarkURL, encoding: .utf8)
        for kind in MumboMotionTokenKind.allCases {
            XCTAssertTrue(benchmarkDoc.contains(kind.rawValue), "Benchmark doc must document \(kind.rawValue)")
        }
        XCTAssertTrue(benchmarkDoc.contains("Windows"))
        XCTAssertTrue(benchmarkDoc.contains("Linux"))
        XCTAssertTrue(benchmarkDoc.contains("Android"))
        XCTAssertTrue(benchmarkDoc.contains("Web"))
        XCTAssertTrue(benchmarkDoc.contains("sticky-sender-headers/README.md"))
    }
}
