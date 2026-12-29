import CoreGraphics
import XCTest
@testable import MumboUI
#if os(iOS)
import UIKit
#endif

/// Offline checks for the iOS / iPadOS chrome and chat parity rules (#702).
final class AdaptiveWorkspaceParityTests: XCTestCase {
    // MARK: - Split view

    func testRegularWidthKeepsSplitViewAcrossLogout() {
        for page in [MumboWorkspacePage.audioMixer, .channels] {
            for connected in [true, false] {
                XCTAssertEqual(
                    MumboAdaptiveWorkspaceLayout.root(isConnected: connected, isRegularWidth: true, activePage: page),
                    .splitView
                )
            }
        }
    }

    func testCompactWidthShowsWelcomeUntilConnected() {
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.root(isConnected: false, isRegularWidth: false, activePage: .channels),
            .compactWelcome
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.root(isConnected: false, isRegularWidth: false, activePage: .audioMixer),
            .audioMixer
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.root(isConnected: true, isRegularWidth: false, activePage: .channels),
            .splitView
        )
    }

    func testDetailColumnContent() {
        XCTAssertEqual(MumboAdaptiveWorkspaceLayout.detail(isConnected: true, activePage: .channels), .conversation)
        XCTAssertEqual(MumboAdaptiveWorkspaceLayout.detail(isConnected: false, activePage: .channels), .welcome)
        XCTAssertEqual(MumboAdaptiveWorkspaceLayout.detail(isConnected: true, activePage: .audioMixer), .audioMixer)
        XCTAssertEqual(MumboAdaptiveWorkspaceLayout.detail(isConnected: false, activePage: .audioMixer), .audioMixer)
    }

    func testDetailToolbarSuppressesWelcomeButtonsOverDisconnectedAudioMixer() {
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: false, isRegularWidth: true, activePage: .channels),
            .welcome
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: false, isRegularWidth: true, activePage: .audioMixer),
            .none
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: false, isRegularWidth: false, activePage: .channels),
            .welcome
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: false, isRegularWidth: false, activePage: .audioMixer),
            .none
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: true, isRegularWidth: true, activePage: .channels),
            .audioControls
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: true, isRegularWidth: true, activePage: .audioMixer),
            .audioControls
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: true, isRegularWidth: false, activePage: .channels),
            .none
        )
        XCTAssertEqual(
            MumboAdaptiveWorkspaceLayout.detailToolbar(isConnected: true, isRegularWidth: false, activePage: .audioMixer),
            .none
        )
    }

    // MARK: - Toolbar pill

    func testAudioPillFollowsTheVisibleColumnAndStaysConcentric() {
        XCTAssertEqual(MumboMacToolbarLayout.hostColumn(isRegularWidth: true), .detail)
        XCTAssertEqual(MumboMacToolbarLayout.hostColumn(isRegularWidth: false), .sidebar)
        XCTAssertEqual(MumboMacToolbarLayout.pillHeight, 36)
        XCTAssertEqual(MumboMacToolbarLayout.pillRadius, MumboMacToolbarLayout.pillHeight / 2)
        XCTAssertEqual(MumboMacToolbarLayout.buttonSlotWidth, MumboMacToolbarLayout.pillHeight)
    }

    // MARK: - Sidebar search

    func testSearchPullCooldownRejectsRapidToggles() {
        XCTAssertFalse(SidebarSearchState.allowsTransition(now: 10.27, lastTransition: 10))
        XCTAssertTrue(SidebarSearchState.allowsTransition(now: 10.5, lastTransition: 10))
    }

    // MARK: - Hover timestamp

    func testHoverTimestampYieldsToSwipeReveal() {
        XCTAssertTrue(MessageHoverTimestampPolicy.showsTimestamp(isHoveringRow: true, swipeRevealProgress: 0))
        XCTAssertFalse(MessageHoverTimestampPolicy.showsTimestamp(isHoveringRow: true, swipeRevealProgress: 0.05))
        XCTAssertFalse(MessageHoverTimestampPolicy.showsTimestamp(isHoveringRow: false, swipeRevealProgress: 0))
        XCTAssertEqual(MessageHoverTimestampPolicy.dwellNanoseconds, 80_000_000)
        XCTAssertEqual(MessageHoverTimestampPolicy.hoveredBubbleWidthFraction, 0.90)
    }

    func testHoverTimestampClearsPendingAndActiveStateOnDisappear() {
        let rowA = UUID()
        let rowB = UUID()

        let pendingCleared = MessageHoverTimestampPolicy.clearOnDisappear(
            hoveredID: rowB,
            pendingID: rowA,
            disappearingID: rowA
        )
        XCTAssertEqual(pendingCleared.hoveredID, rowB)
        XCTAssertNil(pendingCleared.pendingID)
        XCTAssertTrue(pendingCleared.cancelTask)

        let activeCleared = MessageHoverTimestampPolicy.clearOnDisappear(
            hoveredID: rowA,
            pendingID: rowB,
            disappearingID: rowA
        )
        XCTAssertNil(activeCleared.hoveredID)
        XCTAssertEqual(activeCleared.pendingID, rowB)
        XCTAssertFalse(activeCleared.cancelTask)

        let untouched = MessageHoverTimestampPolicy.clearOnDisappear(
            hoveredID: rowB,
            pendingID: rowB,
            disappearingID: rowA
        )
        XCTAssertEqual(untouched.hoveredID, rowB)
        XCTAssertEqual(untouched.pendingID, rowB)
        XCTAssertFalse(untouched.cancelTask)
    }

    // MARK: - Stable row heights

    @MainActor
    func testPhotoStackPresentationSurvivesRowRecycling() {
        let cache = MumboPhotoStackPresentationCache(maxEntries: 2)
        cache.record(IMessagePhotoStackState(count: 3, initialIndex: 2, initialMode: .grid), for: ["a", "b", "c"])
        XCTAssertEqual(cache.state(for: ["a", "b", "c"])?.mode, .grid)
        XCTAssertEqual(cache.state(for: ["a", "b", "c"])?.activeIndex, 2)
        XCTAssertNil(cache.state(for: ["a", "b"]))

        cache.record(IMessagePhotoStackState(count: 1), for: ["single"])
        XCTAssertNil(cache.state(for: ["single"]))

        cache.record(IMessagePhotoStackState(count: 2), for: ["d", "e"])
        cache.record(IMessagePhotoStackState(count: 2), for: ["f", "g"])
        XCTAssertNil(cache.state(for: ["a", "b", "c"]))

        cache.clearAll()
        XCTAssertNil(cache.state(for: ["f", "g"]))
    }

    #if os(iOS)
    @MainActor
    func testDimensionCacheSurvivesMemoryWarning() async throws {
        let cache = MumboAttachmentDimensionCache(maxEntries: 2)
        cache.record(CGSize(width: 100, height: 80), for: "a")
        NotificationCenter.default.post(name: UIApplication.didReceiveMemoryWarningNotification, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertEqual(cache.size(for: "a"), CGSize(width: 100, height: 80))
    }
    #endif

    // MARK: - Quick Look transition

    func testSingleImageSourceFrameMatchesFittedPhoto() {
        let container = CGRect(x: 10, y: 20, width: 200, height: 200)
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.sourceFrame(
                container: container,
                pixelSize: CGSize(width: 400, height: 200),
                fillsContainer: false
            ),
            CGRect(x: 10, y: 70, width: 200, height: 100)
        )
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.sourceFrame(
                container: container,
                pixelSize: CGSize(width: 400, height: 200),
                fillsContainer: true
            ),
            container
        )
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.sourceFrame(container: container, pixelSize: nil, fillsContainer: false),
            container
        )
    }

    func testFilledCardShowsCentredCrop() {
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.visibleCrop(
                imageSize: CGSize(width: 400, height: 200),
                cardSize: CGSize(width: 100, height: 100)
            ),
            CGRect(x: 100, y: 0, width: 200, height: 200)
        )
        XCTAssertEqual(
            MumboQuickLookTransitionGeometry.visibleCrop(imageSize: CGSize(width: 400, height: 200), cardSize: .zero),
            CGRect(x: 0, y: 0, width: 400, height: 200)
        )
        XCTAssertFalse(
            MumboQuickLookTransitionGeometry.needsCrop(
                cropSize: CGSize(width: 199.9999999, height: 100),
                imageSize: CGSize(width: 200, height: 100)
            )
        )
        XCTAssertTrue(
            MumboQuickLookTransitionGeometry.needsCrop(
                cropSize: CGSize(width: 180, height: 100),
                imageSize: CGSize(width: 200, height: 100)
            )
        )
    }

    func testCapturedFrameIsOnlyUsedWhileTheWindowSizeIsUnchanged() {
        let live = CGRect(x: 1, y: 2, width: 30, height: 40)
        let captured = CGRect(x: 5, y: 6, width: 70, height: 80)
        let size = CGSize(width: 1024, height: 768)
        func container(live: CGRect, captured: CGRect?, windowSize: CGSize) -> CGRect? {
            MumboQuickLookTransitionGeometry.container(
                live: live,
                captured: captured,
                windowSize: windowSize,
                capturedWindowSize: size
            )
        }
        XCTAssertEqual(container(live: live, captured: captured, windowSize: size), live)
        XCTAssertEqual(container(live: .zero, captured: captured, windowSize: size), captured)
        XCTAssertNil(container(live: .zero, captured: captured, windowSize: CGSize(width: 507, height: 768)))
        XCTAssertNil(container(live: .zero, captured: nil, windowSize: size))
    }
}
