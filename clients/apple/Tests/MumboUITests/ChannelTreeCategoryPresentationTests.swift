import MumboCore
import SwiftUI
import XCTest
@testable import MumboUI

final class ChannelTreeCategoryPresentationTests: XCTestCase {
    // MARK: - Helpers

    private func makeChannel(
        id: String,
        parentID: String? = "root",
        name: String,
        position: Int = 0,
        hasPassword: Bool = false,
        enter: Bool? = true,
        traverse: Bool = true
    ) -> MumboChannel {
        let perms = enter.map { EffectivePermissions(traverse: traverse, enter: $0) }
        return MumboChannel(
            id: id,
            parentID: parentID,
            name: name,
            position: position,
            hasPassword: hasPassword,
            roomName: "mumbo-\(id)",
            createdAt: "2026-01-01T00:00:00Z",
            myPermissions: perms
        )
    }

    // MARK: - Presentation Kind Classification

    func testPresentationKindClassifiesAllFourNodeTypes() {
        let open = makeChannel(id: "lobby", name: "Lobby", hasPassword: false, enter: true)
        let password = makeChannel(id: "vip", name: "VIP Lounge", hasPassword: true, enter: true)
        let restricted = makeChannel(id: "ops-cat", name: "Operations", hasPassword: false, enter: false, traverse: true)
        let restrictedWithPassword = makeChannel(
            id: "sec-cat",
            name: "Security",
            hasPassword: true,
            enter: false,
            traverse: true
        )
        let nilPerms = makeChannel(id: "default", name: "Default", hasPassword: false, enter: nil)

        // Open channel stays .channel whether leaf or parent.
        XCTAssertEqual(open.presentationKind(hasChildren: false), .channel)
        XCTAssertEqual(open.presentationKind(hasChildren: true), .channel)
        XCTAssertTrue(open.isEnterable)

        // Password channel stays .passwordChannel whether leaf or parent.
        XCTAssertEqual(password.presentationKind(hasChildren: false), .passwordChannel)
        XCTAssertEqual(password.presentationKind(hasChildren: true), .passwordChannel)
        XCTAssertTrue(password.isEnterable)

        // Missing permissions remain enterable to avoid false lockouts.
        XCTAssertEqual(nilPerms.presentationKind(hasChildren: false), .channel)
        XCTAssertEqual(nilPerms.presentationKind(hasChildren: true), .channel)
        XCTAssertTrue(nilPerms.isEnterable)

        // Non-enterable nodes split into categoryFolder (with children) vs restrictedChannel (leaf).
        XCTAssertEqual(restricted.presentationKind(hasChildren: true), .categoryFolder)
        XCTAssertEqual(restricted.presentationKind(hasChildren: false), .restrictedChannel)
        XCTAssertFalse(restricted.isEnterable)

        // Restricted ACL takes precedence over password flag.
        XCTAssertEqual(restrictedWithPassword.presentationKind(hasChildren: true), .categoryFolder)
        XCTAssertEqual(restrictedWithPassword.presentationKind(hasChildren: false), .restrictedChannel)
        XCTAssertFalse(restrictedWithPassword.isEnterable)

        // Tree node convenience properties derive from children presence.
        let child = makeChannel(id: "briefing", parentID: "ops-cat", name: "Briefing")
        let folderNode = MumboChannelNode(channel: restricted, children: [MumboChannelNode(channel: child)])
        let leafNode = MumboChannelNode(channel: restricted, children: [])
        let openParentNode = MumboChannelNode(channel: open, children: [MumboChannelNode(channel: child)])

        XCTAssertEqual(folderNode.presentationKind, .categoryFolder)
        XCTAssertFalse(folderNode.isEnterable)
        XCTAssertTrue(folderNode.presentationKind.isCategoryFolder)
        XCTAssertFalse(folderNode.presentationKind.showsJoinAction)

        XCTAssertEqual(leafNode.presentationKind, .restrictedChannel)
        XCTAssertFalse(leafNode.isEnterable)
        XCTAssertFalse(leafNode.presentationKind.isCategoryFolder)
        XCTAssertFalse(leafNode.presentationKind.showsJoinAction)

        XCTAssertEqual(openParentNode.presentationKind, .channel)
        XCTAssertTrue(openParentNode.isEnterable)
        XCTAssertFalse(openParentNode.presentationKind.isCategoryFolder)
        XCTAssertTrue(openParentNode.presentationKind.showsJoinAction)
    }

    // MARK: - Visual Presentation Tokens

    func testRowPresentationTokensDistinguishNonEnterableNodesFromChannels() {
        let open = MumboChannelRowPresentation.resolve(for: .channel)
        XCTAssertEqual(open.leadingSystemImage, "number")
        XCTAssertFalse(open.usesSecondaryTitle)
        XCTAssertTrue(open.usesGlassRowWhenUnselected)
        XCTAssertFalse(open.showsTrailingPasswordBadge)
        XCTAssertFalse(open.showsTrailingRestrictedBadge)
        XCTAssertTrue(open.showsJoinMenuAction)
        XCTAssertEqual(open.restingRowOpacity, 1.0, accuracy: 0.001)

        let password = MumboChannelRowPresentation.resolve(for: .passwordChannel)
        XCTAssertEqual(password.leadingSystemImage, "number")
        XCTAssertFalse(password.usesSecondaryTitle)
        XCTAssertTrue(password.usesGlassRowWhenUnselected)
        XCTAssertTrue(password.showsTrailingPasswordBadge)
        XCTAssertFalse(password.showsTrailingRestrictedBadge)
        XCTAssertTrue(password.showsJoinMenuAction)

        let folderExpanded = MumboChannelRowPresentation.resolve(for: .categoryFolder, isCollapsed: false)
        let folderCollapsed = MumboChannelRowPresentation.resolve(for: .categoryFolder, isCollapsed: true)
        XCTAssertEqual(folderExpanded.leadingSystemImage, "folder")
        XCTAssertEqual(folderCollapsed.leadingSystemImage, "folder.fill")
        XCTAssertNotEqual(folderExpanded.leadingSystemImage, "number")
        XCTAssertTrue(folderExpanded.usesSecondaryTitle)
        XCTAssertEqual(folderExpanded.titleWeight, .semibold)
        XCTAssertLessThan(folderExpanded.titleFontSizeDelta, 0)
        XCTAssertFalse(folderExpanded.usesGlassRowWhenUnselected)
        XCTAssertFalse(folderExpanded.showsTrailingRestrictedBadge)
        XCTAssertFalse(folderExpanded.showsJoinMenuAction)
        XCTAssertGreaterThan(folderExpanded.topPadding, 0)

        let restrictedLeaf = MumboChannelRowPresentation.resolve(for: .restrictedChannel)
        XCTAssertEqual(restrictedLeaf.leadingSystemImage, "lock.slash")
        XCTAssertNotEqual(restrictedLeaf.leadingSystemImage, "number")
        XCTAssertTrue(restrictedLeaf.usesSecondaryTitle)
        XCTAssertEqual(restrictedLeaf.titleWeight, .regular)
        XCTAssertFalse(restrictedLeaf.usesGlassRowWhenUnselected)
        XCTAssertFalse(restrictedLeaf.showsTrailingRestrictedBadge)
        XCTAssertFalse(restrictedLeaf.showsJoinMenuAction)
        XCTAssertLessThan(restrictedLeaf.restingRowOpacity, 1.0)
    }

    // MARK: - Tap & Double-Click Interaction Gating

    func testResolveTapGatesJoinForNonEnterableNodesAndPreservesEnterableDoubleClick() {
        let interval: TimeInterval = 0.35

        // Category folder: single and rapid double taps strictly toggle collapse.
        let folderTap1 = MumboChannelRowPresentation.resolveTap(
            kind: .categoryFolder,
            lastTapUptime: 0,
            now: 10.0,
            doubleClickInterval: interval
        )
        XCTAssertEqual(folderTap1, .init(action: .toggleCollapse, nextLastTapUptime: 0))

        let folderTap2 = MumboChannelRowPresentation.resolveTap(
            kind: .categoryFolder,
            lastTapUptime: 10.0,
            now: 10.12,
            doubleClickInterval: interval
        )
        XCTAssertEqual(folderTap2, .init(action: .toggleCollapse, nextLastTapUptime: 0))

        // Restricted leaf: single and rapid double taps strictly select without joining.
        let leafTap1 = MumboChannelRowPresentation.resolveTap(
            kind: .restrictedChannel,
            lastTapUptime: 0,
            now: 20.0,
            doubleClickInterval: interval
        )
        XCTAssertEqual(leafTap1, .init(action: .select, nextLastTapUptime: 0))

        let leafTap2 = MumboChannelRowPresentation.resolveTap(
            kind: .restrictedChannel,
            lastTapUptime: 20.0,
            now: 20.10,
            doubleClickInterval: interval
        )
        XCTAssertEqual(leafTap2, .init(action: .select, nextLastTapUptime: 0))

        // Enterable open & password channels preserve immediate select + double-click join.
        for kind in [MumboChannelPresentationKind.channel, .passwordChannel] {
            let first = MumboChannelRowPresentation.resolveTap(
                kind: kind,
                lastTapUptime: 0,
                now: 30.0,
                doubleClickInterval: interval
            )
            XCTAssertEqual(first, .init(action: .select, nextLastTapUptime: 30.0))

            let doubleClick = MumboChannelRowPresentation.resolveTap(
                kind: kind,
                lastTapUptime: first.nextLastTapUptime,
                now: 30.20,
                doubleClickInterval: interval
            )
            XCTAssertEqual(doubleClick, .init(action: .selectAndJoin, nextLastTapUptime: 0))

            let slowSecond = MumboChannelRowPresentation.resolveTap(
                kind: kind,
                lastTapUptime: 30.0,
                now: 31.0,
                doubleClickInterval: interval
            )
            XCTAssertEqual(slowSecond, .init(action: .select, nextLastTapUptime: 31.0))
        }
    }

    // MARK: - Context Menu & Action Preservation Guard

    func testChannelTreeContextMenuGatesJoinActionAndKeepsManagementItems() throws {
        let sourceURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("Sources/MumboUI/ChannelTreeView.swift")
        let source = try String(contentsOf: sourceURL, encoding: .utf8)

        XCTAssertTrue(source.contains("if presentation.showsJoinMenuAction {"))
        XCTAssertTrue(source.contains("Label(isActive ? \"Rejoin Channel\" : \"Join Channel\""))
        XCTAssertTrue(source.contains("Label(\"Channel Info…\""))
        XCTAssertTrue(source.contains("Label(\"Edit Channel…\""))
        XCTAssertTrue(source.contains("Label(\"Roles & ACL…\""))
        XCTAssertTrue(source.contains("Label(\"Create Sub-channel\""))
        XCTAssertTrue(source.contains("Label(\"Copy Channel Invite Link\""))
        XCTAssertTrue(source.contains("Label(isPinned ? \"Unpin Channel\" : \"Pin Channel\""))
        XCTAssertTrue(source.contains("Label(isHidden ? \"Unhide Channel\" : \"Hide Channel\""))
        XCTAssertTrue(source.contains("Label(\"Delete Channel\""))
    }

    // MARK: - Offline Rendering Smoke

    @MainActor
    func testChannelTreeRendersMixedCategoriesAndChannelsInLightAndDark() {
        let channels: [MumboChannel] = [
            makeChannel(id: "root", parentID: nil, name: "Mumbo HQ", position: 0),
            makeChannel(id: "lobby", parentID: "root", name: "Lobby", position: 1),
            makeChannel(id: "studio", parentID: "root", name: "Studio A", position: 2, hasPassword: true),
            makeChannel(id: "voice-cat", parentID: "root", name: "Voice Lounges", position: 3, enter: false, traverse: true),
            makeChannel(id: "chill", parentID: "voice-cat", name: "Chill Chat", position: 0),
            makeChannel(id: "scrim", parentID: "voice-cat", name: "Scrim Room", position: 1, hasPassword: true),
            makeChannel(id: "sub-cat", parentID: "voice-cat", name: "Archive", position: 2, enter: false, traverse: true),
            makeChannel(id: "archive-1", parentID: "sub-cat", name: "2026 Events", position: 0),
            makeChannel(id: "staff-only", parentID: "root", name: "Staff Only", position: 4, enter: false, traverse: true),
        ]
        let nodes = MumboChannelNode.buildTree(from: channels)

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let view = ChannelTreeView(
                nodes: nodes,
                activeChannelID: "lobby",
                selectedChannelID: "lobby",
                rootChannelID: "root",
                onSelectChannel: { _ in },
                unreadCountsByChannel: ["chill": 3, "scrim": 12]
            )
            .environment(\.colorScheme, scheme)
            .frame(width: 280, height: 420)

            let renderer = ImageRenderer(content: view)
            XCTAssertNotNil(
                renderer.cgImage,
                "Expected mixed ChannelTreeView to render cleanly in \(scheme)"
            )
        }
    }
}
