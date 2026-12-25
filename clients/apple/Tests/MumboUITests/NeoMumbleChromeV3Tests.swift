import CoreGraphics
import Foundation
import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

final class NeoMumbleChromeV3Tests: XCTestCase {
    // MARK: - Concentric Chat Header Pill Geometry

    func testChatHeaderMetricsConcentricityAcrossDynamicTypeSizes() {
        let heights: [CGFloat] = [20, 24, 28, 36, 44]
        let padding: CGFloat = MumboChatHeaderMetrics.defaultAvatarInset

        for height in heights {
            let m = MumboChatHeaderMetrics.resolve(contentHeight: height, padding: padding)
            XCTAssertEqual(m.capsuleHeight, height, accuracy: 0.0001)
            XCTAssertEqual(m.capsuleRadius, height / 2, accuracy: 0.0001)
            XCTAssertEqual(m.avatarDiameter, height - (2 * padding), accuracy: 0.0001)
            XCTAssertEqual(m.avatarRadius, m.capsuleRadius - padding, accuracy: 0.0001)
            XCTAssertEqual(m.avatarInset, padding, accuracy: 0.0001)
            XCTAssertEqual(m.avatarCenter.x, m.capsuleRadius, accuracy: 0.0001)
            XCTAssertEqual(m.avatarCenter.y, m.capsuleRadius, accuracy: 0.0001)

            // Equal leading, top, and bottom inset guarantees exact concentric circle alignment.
            let computedCenterX = m.avatarInset + (m.avatarDiameter / 2)
            let computedCenterY = m.avatarInset + (m.avatarDiameter / 2)
            XCTAssertEqual(computedCenterX, m.capsuleRadius, accuracy: 0.0001)
            XCTAssertEqual(computedCenterY, m.capsuleRadius, accuracy: 0.0001)
        }
    }

    // MARK: - Talking Avatar Glow & Missing-Avatar Fallback Tokens

    func testTalkingAvatarTokensAndBarePlaceholderOptIn() {
        XCTAssertTrue(MumboTalkingAvatarStyle.usesBarePlaceholder)
        XCTAssertFalse(MumboTalkingAvatarStyle.rendersFullRowTalkingBackground)
        XCTAssertFalse(MumboTalkingAvatarStyle.rendersFullRowTalkingBorder)
        XCTAssertEqual(MumboTalkingAvatarStyle.ringLineWidth, 1.75, accuracy: 0.001)
        XCTAssertEqual(MumboTalkingAvatarStyle.silhouetteGlowOpacity, 0.72, accuracy: 0.001)
        XCTAssertEqual(MumboTalkingAvatarStyle.avatarRingGlowOpacity, 0.68, accuracy: 0.001)
        XCTAssertEqual(MumboTalkingAvatarStyle.glowRadius, 5.0, accuracy: 0.001)

        // Default MumboAvatarView preserves circular placeholder for profile inspector & settings.
        let standard = MumboAvatarView(userID: "u1", displayName: "Maya")
        XCTAssertFalse(standard.usesBarePlaceholder)

        // ChannelTreeView opts into bare person.fill silhouette with no background circle.
        let bare = MumboAvatarView(
            userID: "u1",
            displayName: "Maya",
            isTalking: true,
            usesBarePlaceholder: true
        )
        XCTAssertTrue(bare.usesBarePlaceholder)
        XCTAssertTrue(bare.isTalking)
    }

    // MARK: - Drag-and-Drop Participant Payload & Same-Channel Rejection

    func testDraggedParticipantRoundTripAndDropValidation() throws {
        let payload = MumboDraggedParticipant(participantID: "bob", sourceChannelID: "lobby")
        let encoded = try JSONEncoder().encode(payload)
        let decoded = try JSONDecoder().decode(MumboDraggedParticipant.self, from: encoded)
        XCTAssertEqual(decoded, payload)

        // Same-channel drop is rejected.
        XCTAssertFalse(decoded.canDrop(onto: "lobby"))
        // Cross-channel drop is allowed.
        XCTAssertTrue(decoded.canDrop(onto: "ops"))

        // Empty identifiers are rejected.
        XCTAssertFalse(MumboDraggedParticipant(participantID: "", sourceChannelID: "lobby").canDrop(onto: "ops"))
        XCTAssertFalse(MumboDraggedParticipant(participantID: "bob", sourceChannelID: "").canDrop(onto: "ops"))
    }

    // MARK: - Sidebar Pull-to-Reveal Search State Machine

    func testSidebarSearchStateMachine() {
        var state = SidebarSearchState()
        XCTAssertFalse(state.shouldShowBar)

        // Sub-threshold pull keeps search bar hidden.
        state.handlePullOffset(SidebarSearchState.pullRevealThreshold - 1)
        XCTAssertFalse(state.shouldShowBar)

        // Reaching pull threshold reveals search bar.
        state.handlePullOffset(SidebarSearchState.pullRevealThreshold)
        XCTAssertTrue(state.shouldShowBar)
        XCTAssertFalse(state.isFocused)

        // Losing focus while empty collapses search bar back to zero height.
        state.handleFocusChanged(false)
        XCTAssertFalse(state.shouldShowBar)

        // Cmd+F reveals and focuses search bar.
        state.handleKeyboardFocusInvoke()
        XCTAssertTrue(state.shouldShowBar)
        XCTAssertTrue(state.isFocused)

        // Non-empty query keeps search bar pinned even when unfocused.
        state.handleQueryChanged("ops")
        state.handleFocusChanged(false)
        XCTAssertTrue(state.shouldShowBar)

        // Clearing query while unfocused collapses cleanly.
        state.handleQueryChanged("")
        XCTAssertFalse(state.shouldShowBar)

        // Explicit clearAndDismiss resets all fields.
        state.handleKeyboardFocusInvoke()
        state.handleQueryChanged("studio")
        state.clearAndDismiss()
        XCTAssertFalse(state.isRevealed)
        XCTAssertFalse(state.isFocused)
        XCTAssertEqual(state.query, "")
        XCTAssertFalse(state.shouldShowBar)
    }

    // MARK: - #472 Minimal Titlebar Preservation & Icon-Only Hangup

    func testMacToolbarLayoutPreservesThreeButtonMinimalChrome() {
        XCTAssertEqual(MumboMacToolbarLayout.primaryItems, [.mute, .deafen, .leave])
        XCTAssertEqual(MumboMacToolbarLayout.visiblePrimaryItems(isVoiceActive: false), [.mute, .deafen])
        XCTAssertEqual(MumboMacToolbarLayout.visiblePrimaryItems(isVoiceActive: true), [.mute, .deafen, .leave])
        XCTAssertEqual(MumboMacToolbarLayout.visibleCompactPrimaryItems(isVoiceActive: true), [.mute, .deafen, .leave, .more])
    }

    func testIconOnlyHangupRemovesRedCapsuleBackground() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/MumboUI/MumboRootView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)
        XCTAssertTrue(source.contains("phone.down.fill"))
        XCTAssertFalse(source.contains(".background(Color.red, in: Capsule())"))
        XCTAssertTrue(source.contains(".accessibilityLabel(\"Leave Voice Channel\")"))
    }
}
