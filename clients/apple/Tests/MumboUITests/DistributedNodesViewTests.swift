import SwiftUI
import XCTest
@testable import MumboCore
@testable import MumboUI

final class DistributedNodesViewTests: XCTestCase {
    private static let syntheticNodes: [AdminMediaNode] = [
        AdminMediaNode(
            id: "voice-us-west",
            name: "US West Voice",
            region: "us-west",
            wsURL: "wss://voice-us.example.invalid",
            capabilities: [.voice, .stream],
            enabled: true,
            isDefault: true,
            healthStatus: .healthy,
            healthLatencyMs: 18
        ),
        AdminMediaNode(
            id: "egress-eu-central",
            name: "EU Central Egress",
            region: "eu-central",
            wsURL: "wss://egress-eu.example.invalid",
            capabilities: [.stream],
            enabled: true,
            isDefault: false,
            healthStatus: .healthy,
            healthLatencyMs: 32
        ),
        AdminMediaNode(
            id: "voice-ap-east",
            name: "AP East Voice",
            region: "ap-east",
            wsURL: "wss://voice-ap.example.invalid",
            capabilities: [.voice],
            enabled: true,
            isDefault: false,
            healthStatus: .degraded,
            healthLatencyMs: 112
        )
    ]

    private static let syntheticChannel = MumboChannel(
        id: "stage",
        parentID: "root",
        name: "Broadcast Stage",
        description: "Multi-node voice and isolated WHIP egress stage.",
        position: 2,
        maxUsers: 50,
        roomName: "mumbo-stage",
        allowScreenShare: true,
        allowVideo: false,
        createdAt: "2026-12-27T00:00:00Z",
        voiceNodeID: "voice-us-west",
        streamNodeID: "egress-eu-central"
    )

    private static let syntheticRoot = MumboChannel(
        id: "root",
        parentID: nil,
        name: "Mumbo HQ",
        roomName: "mumbo-root",
        createdAt: "2026-12-27T00:00:00Z"
    )

    @MainActor
    func testChannelEditSheetBackwardCompatibilityAndSplitStageBadges() {
        let editSheetAdmin = ChannelEditSheet(
            channel: Self.syntheticChannel,
            allChannels: [Self.syntheticRoot, Self.syntheticChannel],
            availableMediaNodes: Self.syntheticNodes,
            canEditMediaNodes: true
        ) { _, _ in true }
        XCTAssertNotNil(editSheetAdmin.body)

        let editSheetLegacy = ChannelEditSheet(
            channel: Self.syntheticChannel,
            allChannels: [Self.syntheticRoot, Self.syntheticChannel]
        ) { _, _ in true }
        XCTAssertNotNil(editSheetLegacy.body)

        let badge = SplitNodeRoutingBadge(label: "Stream · eu-central")
        XCTAssertNotNil(badge.body)

        let errorStage = LiveStageView(
            channelName: "Broadcast Stage",
            liveStreams: [],
            remoteVideoTracks: [],
            watchedTrackIDs: [],
            focusedTrackID: nil,
            layoutMode: .inline,
            splitNodeBadgeLabel: "Stream · eu-central",
            splitStreamErrorMessage: "Unable to reach egress-eu.example.invalid.",
            onRetrySplitStream: {}
        )
        XCTAssertNotNil(errorStage.body)
    }

    #if os(macOS)
    @MainActor
    func testCaptureDistributedMediaNodesReferenceScreenshots() throws {
        guard ProcessInfo.processInfo.environment["MUMBO_CAPTURE_DISTRIBUTED_NODES_REFS"] == "1" else {
            throw XCTSkip("Set MUMBO_CAPTURE_DISTRIBUTED_NODES_REFS=1 to capture focused WindowServer reference screenshots.")
        }

        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .deletingLastPathComponent()
        let outDir = repoRoot
            .appendingPathComponent("docs/ui-reference/distributed-media-nodes/screenshots")
        try FileManager.default.createDirectory(at: outDir, withIntermediateDirectories: true)

        let harness = MacReferenceScreenshotHarness()

        let editSheetView = ChannelEditSheet(
            channel: Self.syntheticChannel,
            allChannels: [Self.syntheticRoot, Self.syntheticChannel],
            availableMediaNodes: Self.syntheticNodes,
            canEditMediaNodes: true
        ) { _, _ in true }

        let syntheticStreams = [
            LiveStream(
                streamID: "stream-1",
                channelID: "stage",
                roomName: "mumbo-live-stage",
                source: .whip,
                participantIdentity: "whip-obs-main",
                ownerIdentity: "alice",
                title: "Keynote Feed (OBS)",
                preset: .p1080_60,
                enableTranscoding: false,
                status: .live,
                hasStreamKey: false,
                trackSID: "TR_live_1",
                hasAudio: true,
                hasVideo: true,
                startedAt: "2026-12-27T05:00:00Z",
                updatedAt: "2026-12-27T05:01:00Z"
            )
        ]

        let liveStageSplitView = LiveStageView(
            channelName: "Broadcast Stage",
            liveStreams: syntheticStreams,
            remoteVideoTracks: [
                RemoteVideoTrackInfo(
                    id: "TR_live_1",
                    participantID: "whip-obs-main",
                    source: .screenShare,
                    isSubscribed: false,
                    isMuted: false,
                    trackName: "Keynote Feed",
                    streamKind: .whipIngress,
                    width: 1920,
                    height: 1080,
                    fps: 60,
                    hasAudioTrack: true,
                    audioTrackID: "TR_audio_1"
                )
            ],
            watchedTrackIDs: [],
            focusedTrackID: nil,
            layoutMode: .inline,
            maxConcurrentStreams: 2,
            splitNodeBadgeLabel: "Stream · eu-central"
        )
        .padding(16)

        let liveStageErrorView = LiveStageView(
            channelName: "Broadcast Stage",
            liveStreams: [],
            remoteVideoTracks: [],
            watchedTrackIDs: [],
            focusedTrackID: nil,
            layoutMode: .inline,
            splitNodeBadgeLabel: "Stream · eu-central",
            splitStreamErrorMessage: "Connection to wss://egress-eu.example.invalid timed out.",
            onRetrySplitStream: {}
        )
        .padding(16)

        for scheme: ColorScheme in [.light, .dark] {
            let suffix = scheme == .dark ? "dark" : "light"
            try harness.capture(
                editSheetView,
                to: outDir.appendingPathComponent("channel-edit-nodes-\(suffix).png"),
                options: MacReferenceCaptureOptions(
                    size: NSSize(width: 520, height: 780),
                    scheme: scheme,
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    allowUnfocusedState: false,
                    syntheticBackdrop: nil
                )
            )
            try harness.capture(
                liveStageSplitView,
                to: outDir.appendingPathComponent("live-stage-split-badge-\(suffix).png"),
                options: MacReferenceCaptureOptions(
                    size: NSSize(width: 680, height: 180),
                    scheme: scheme,
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    allowUnfocusedState: false,
                    syntheticBackdrop: nil
                )
            )
            try harness.capture(
                liveStageErrorView,
                to: outDir.appendingPathComponent("live-stage-stream-error-\(suffix).png"),
                options: MacReferenceCaptureOptions(
                    size: NSSize(width: 680, height: 140),
                    scheme: scheme,
                    styleMask: [.titled, .closable, .fullSizeContentView],
                    allowUnfocusedState: false,
                    syntheticBackdrop: nil
                )
            )
        }
    }
    #endif
}
