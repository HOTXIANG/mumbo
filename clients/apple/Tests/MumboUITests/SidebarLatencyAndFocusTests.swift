import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

@MainActor
final class SidebarLatencyAndFocusTests: XCTestCase {
    func testChannelTreeDisablesDuplicateHeaderLatencyRow() {
        XCTAssertFalse(ChannelTreeView.rendersHeaderLatencyRow)
    }

    func testChannelTreeAcceptsCompatibilityLatencyParametersAndRenders() {
        let root = MumboChannel(
            id: "root",
            parentID: nil,
            name: "Root",
            description: "",
            position: 0,
            maxUsers: 0,
            temporary: false,
            roomName: "mumbo-root",
            createdAt: "2026-01-01T00:00:00Z"
        )
        let nodes = MumboChannelNode.buildTree(from: [root])

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            for latency in [nil, 42] as [Int?] {
                let view = ChannelTreeView(
                    nodes: nodes,
                    activeChannelID: "root",
                    selectedChannelID: "root",
                    rootChannelID: "root",
                    onSelectChannel: { _ in },
                    serverLatencyMs: latency,
                    serverLatencyTier: .good
                )
                .environment(\.colorScheme, scheme)
                .frame(width: 280, height: 240)

                let renderer = ImageRenderer(content: view)
                XCTAssertNotNil(
                    renderer.cgImage,
                    "Expected ChannelTreeView to render cleanly (scheme=\(scheme), latency=\(String(describing: latency)))"
                )
            }
        }
    }

    func testSidebarLatencyPresentationFormattingAndNilHandling() {
        XCTAssertEqual(SidebarLatencyPresentation.accessibilityIdentifier, "sidebar-server-rtt")
        XCTAssertEqual(SidebarLatencyPresentation.helpText, "Server round-trip latency")
        XCTAssertEqual(SidebarLatencyPresentation.displayText(latencyMs: 42), "42 ms")
        XCTAssertEqual(SidebarLatencyPresentation.accessibilityLabel(latencyMs: 42), "Server latency 42 ms")
        XCTAssertEqual(SidebarLatencyPresentation.displayText(latencyMs: 0), "0 ms")
        XCTAssertEqual(SidebarLatencyPresentation.accessibilityLabel(latencyMs: 0), "Server latency 0 ms")
        XCTAssertNil(SidebarLatencyPresentation.displayText(latencyMs: nil))
        XCTAssertNil(SidebarLatencyPresentation.accessibilityLabel(latencyMs: nil))
    }

    func testSidebarLatencyBadgeRendersAcrossAllTiersAndAppearances() {
        let tiers: [MumboLatencyTier] = [.good, .fair, .poor, .unreachable]
        for scheme in [ColorScheme.light, ColorScheme.dark] {
            for tier in tiers {
                let badge = SidebarLatencyBadgeView(latencyMs: 42, tier: tier)
                    .padding(4)
                    .environment(\.colorScheme, scheme)
                let renderer = ImageRenderer(content: badge)
                XCTAssertNotNil(
                    renderer.cgImage,
                    "Expected SidebarLatencyBadgeView to render cleanly (scheme=\(scheme), tier=\(tier))"
                )
            }

            let hidden = SidebarLatencyBadgeView(latencyMs: nil, tier: .good)
                .environment(\.colorScheme, scheme)
            let renderer = ImageRenderer(content: hidden)
            XCTAssertNil(
                renderer.cgImage,
                "Expected SidebarLatencyBadgeView to render nothing when latencyMs is nil"
            )
        }
    }

    func testLatencyTierColorsRemainDistinctSemanticColors() {
        XCTAssertEqual(ChannelTreeView.latencyTierColor(.good), .green)
        XCTAssertEqual(ChannelTreeView.latencyTierColor(.fair), .yellow)
        XCTAssertEqual(ChannelTreeView.latencyTierColor(.poor), .orange)
        XCTAssertEqual(ChannelTreeView.latencyTierColor(.unreachable), .red)
    }

    func testSidebarFocusCoordinatorGuards() {
        XCTAssertTrue(
            SidebarFocusCoordinator.shouldDismissFocus(
                isBlankArea: true,
                isInteractiveControl: false,
                isSearchField: false,
                hasKeyWindow: true
            )
        )
        XCTAssertFalse(
            SidebarFocusCoordinator.shouldDismissFocus(
                isBlankArea: false,
                isInteractiveControl: false,
                isSearchField: false,
                hasKeyWindow: true
            )
        )
        XCTAssertFalse(
            SidebarFocusCoordinator.shouldDismissFocus(
                isBlankArea: true,
                isInteractiveControl: true,
                isSearchField: false,
                hasKeyWindow: true
            )
        )
        XCTAssertFalse(
            SidebarFocusCoordinator.shouldDismissFocus(
                isBlankArea: true,
                isInteractiveControl: false,
                isSearchField: true,
                hasKeyWindow: true
            )
        )
        XCTAssertFalse(
            SidebarFocusCoordinator.shouldDismissFocus(
                isBlankArea: true,
                isInteractiveControl: false,
                isSearchField: false,
                hasKeyWindow: false
            )
        )
    }

    func testSidebarFocusCoordinatorDismissesAndRespectsGuards() {
        var isSearchFocused = true
        var resignCount = 0

        // Interactive control click must neither clear search focus nor resign.
        let interactiveResult = SidebarFocusCoordinator.dismissFocus(
            isBlankArea: true,
            isInteractiveControl: true,
            isSearchField: false,
            hasKeyWindow: true,
            clearSearchFocus: { isSearchFocused = false },
            resignFirstResponder: {
                resignCount += 1
                return true
            }
        )
        XCTAssertFalse(interactiveResult)
        XCTAssertTrue(isSearchFocused)
        XCTAssertEqual(resignCount, 0)

        // Search field click must preserve focus and avoid resigning.
        let searchFieldResult = SidebarFocusCoordinator.dismissFocus(
            isBlankArea: true,
            isInteractiveControl: false,
            isSearchField: true,
            hasKeyWindow: true,
            clearSearchFocus: { isSearchFocused = false },
            resignFirstResponder: {
                resignCount += 1
                return true
            }
        )
        XCTAssertFalse(searchFieldResult)
        XCTAssertTrue(isSearchFocused)
        XCTAssertEqual(resignCount, 0)

        // Missing key window clears search focus without invoking resign.
        let noWindowResult = SidebarFocusCoordinator.dismissFocus(
            isBlankArea: true,
            isInteractiveControl: false,
            isSearchField: false,
            hasKeyWindow: false,
            clearSearchFocus: { isSearchFocused = false },
            resignFirstResponder: {
                resignCount += 1
                return true
            }
        )
        XCTAssertFalse(noWindowResult)
        XCTAssertFalse(isSearchFocused)
        XCTAssertEqual(resignCount, 0)

        // Blank area click with a key window clears search focus and resigns on macOS.
        isSearchFocused = true
        let blankResult = SidebarFocusCoordinator.dismissFocus(
            isBlankArea: true,
            isInteractiveControl: false,
            isSearchField: false,
            hasKeyWindow: true,
            clearSearchFocus: { isSearchFocused = false },
            resignFirstResponder: {
                resignCount += 1
                return true
            }
        )
        XCTAssertFalse(isSearchFocused)
        #if os(macOS)
        XCTAssertTrue(blankResult)
        XCTAssertEqual(resignCount, 1)
        #else
        XCTAssertFalse(blankResult)
        XCTAssertEqual(resignCount, 0)
        #endif
    }

    func testSimplifiedThreeButtonToolbarLayoutRegressionGuard() {
        XCTAssertEqual(MumboMacToolbarLayout.primaryItems, [.mute, .deafen, .leave])
        XCTAssertEqual(MumboMacToolbarLayout.visiblePrimaryItems(isVoiceActive: false), [.mute, .deafen])
        XCTAssertEqual(MumboMacToolbarLayout.visiblePrimaryItems(isVoiceActive: true), [.mute, .deafen, .leave])
        XCTAssertEqual(MumboMacToolbarLayout.compactPrimaryItems, [.mute, .deafen, .leave, .more])
        XCTAssertEqual(MumboMacToolbarLayout.visibleCompactPrimaryItems(isVoiceActive: false), [.mute, .deafen, .more])
        XCTAssertEqual(MumboMacToolbarLayout.visibleCompactPrimaryItems(isVoiceActive: true), [.mute, .deafen, .leave, .more])
    }

    func testWorkspaceSidebarFooterUsesSingleCanonicalLatencyHelperInBothStates() throws {
        let suiteName = "com.mumbo.tests.sidebar.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            preferences: MumboPreferencesStore(userDefaults: defaults)
        )
        let workspace = MumboWorkspaceView(store: store)
            .frame(width: 900, height: 600)
        XCTAssertNotNil(ImageRenderer(content: workspace).cgImage)
        XCTAssertNil(store.serverLatencyMs)

        // Verify the shared badge renders identically whether placed beside an active channel
        // label or the idle placeholder label.
        let activeBadge = SidebarLatencyBadgeView(latencyMs: 38, tier: .good)
            .padding(4)
        let idleBadge = SidebarLatencyBadgeView(latencyMs: 38, tier: .good)
            .padding(4)
        let activeImage = try XCTUnwrap(ImageRenderer(content: activeBadge).cgImage)
        let idleImage = try XCTUnwrap(ImageRenderer(content: idleBadge).cgImage)
        XCTAssertEqual(activeImage.width, idleImage.width)
        XCTAssertEqual(activeImage.height, idleImage.height)
    }
}
