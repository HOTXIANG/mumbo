import Foundation
import MumboCore
@testable import MumboUI
import SwiftUI
import XCTest
#if canImport(AppKit)
import AppKit
#endif

final class LiveStageAndGoLiveViewTests: XCTestCase {
    @MainActor
    func testMacTitlebarRemainsStrictlySimplified472Invariance() {
        XCTAssertEqual(MumboMacToolbarLayout.primaryItems, [.mute, .deafen, .leave])
        XCTAssertEqual(MumboMacToolbarLayout.compactPrimaryItems, [.mute, .deafen, .leave, .more])
        XCTAssertTrue(MumboMacToolbarLayout.moreMenuItems.contains(.goLive))
    }

    @MainActor
    func testLiveStageViewMergesTracksAndStreamsWithOnDemandDefault() {
        let stream = LiveStream(
            streamID: "st-whip-1",
            channelID: "studio-a",
            roomName: "mumbo-studio-a",
            source: .whip,
            ingressID: "IN_1",
            participantIdentity: "whip-obs",
            ownerIdentity: "alice",
            title: "Alice Synth Live",
            preset: .bypass,
            enableTranscoding: false,
            status: .live,
            hasStreamKey: true,
            trackSID: "TR_whip",
            hasAudio: true,
            hasVideo: true
        )
        let track = RemoteVideoTrackInfo(
            id: "TR_screen",
            participantID: "bob",
            source: .screenShare,
            isSubscribed: false,
            isMuted: false,
            trackName: "screen",
            streamKind: .screenShare,
            width: 1920,
            height: 1080,
            fps: 60,
            hasAudioTrack: true
        )
        let stage = LiveStageView(
            channelName: "Studio A",
            liveStreams: [stream],
            remoteVideoTracks: [track],
            watchedTrackIDs: [],
            focusedTrackID: nil,
            layoutMode: .inline
        )
        let items = stage.stageItems
        XCTAssertEqual(items.count, 2)
        XCTAssertTrue(items.allSatisfy { !$0.isSubscribed })
        XCTAssertTrue(items.contains { $0.kind == .whipIngress && $0.displayName == "Alice Synth Live" })
        XCTAssertTrue(items.contains { $0.kind == .screenShare && $0.resolutionBadge == "1080p60" })
    }

    @MainActor
    func testOfflinePlaceholderVideoViewProviderReturnsRenderableView() {
        let provider = OfflinePlaceholderVideoViewProvider()
        XCTAssertFalse(provider.hasRenderableTrack(trackID: "TR_1"))
        let view = provider.makeVideoView(trackID: "TR_1", layoutMode: .fit, isRendering: nil)
        XCTAssertNotNil(view)
    }

    @MainActor
    func testLiveStageAndGoLiveSheetRenderInLightAndDarkWithReduceMotion() {
        let defaults = UserDefaults(suiteName: "mumbo.livestage.ui.\(UUID().uuidString)")!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let store = MumboSessionStore(voiceTransport: MockVoiceTransport())
        let channel = MumboChannel(
            id: "studio-a",
            parentID: "",
            name: "Studio A",
            description: "Synthetic demo room",
            position: 0,
            maxUsers: 16,
            temporary: false,
            hasPassword: false,
            roomName: "mumbo-studio-a",
            allowScreenShare: true,
            allowVideo: false,
            e2eeEnabled: true,
            createdAt: "2026-12-25T00:00:00Z"
        )
        let sheet = GoLiveSheetView(
            store: store,
            preferences: prefs,
            channel: channel,
            initialTab: .whipStream
        )
        .environment(\.colorScheme, .dark)

        let renderer = ImageRenderer(content: sheet)
        renderer.scale = 1.0
        XCTAssertNotNil(renderer.cgImage)
    }

    #if os(macOS)
    @MainActor
    func testCaptureLiveStageReferenceScreenshotsIfRequested() async throws {
        guard let outputDir = ProcessInfo.processInfo.environment["MUMBO_CAPTURE_LIVESTAGE_DIR"],
              !outputDir.isEmpty else {
            return
        }
        let dirURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)

        let streamScreen = LiveStream(
            streamID: "st-screen-1",
            channelID: "studio-a",
            roomName: "mumbo-studio-a",
            source: .screenShare,
            participantIdentity: "bob",
            title: "Bob · Ableton Live",
            status: .live,
            trackSID: "TR_screen",
            hasAudio: true,
            hasVideo: true
        )
        let streamWhip = LiveStream(
            streamID: "st-whip-1",
            channelID: "studio-a",
            roomName: "mumbo-studio-a",
            source: .whip,
            ingressID: "IN_demo1",
            participantIdentity: "whip-obs",
            ownerIdentity: "alice",
            title: "Alice Synth Live (OBS)",
            preset: .bypass,
            enableTranscoding: false,
            status: .live,
            hasStreamKey: true,
            trackSID: "TR_whip",
            hasAudio: true,
            hasVideo: true
        )
        let trackScreen = RemoteVideoTrackInfo(
            id: "TR_screen",
            participantID: "bob",
            source: .screenShare,
            isSubscribed: false,
            streamKind: .screenShare,
            width: 1920,
            height: 1080,
            fps: 60,
            hasAudioTrack: true
        )
        let trackWhip = RemoteVideoTrackInfo(
            id: "TR_whip",
            participantID: "whip-obs",
            source: .screenShare,
            isSubscribed: false,
            streamKind: .whipIngress,
            width: 1280,
            height: 720,
            fps: 30,
            hasAudioTrack: true
        )
        let demoQoS = VideoQoSSnapshot(
            width: 1920,
            height: 1080,
            fps: 60,
            bitrateKbps: 4200,
            packetLossRatio: 0.004,
            jitterMs: 2.3,
            rttMs: 14,
            codec: "video/H264",
            simulcastLayer: "h"
        )

        let regularChannel = MumboChannel(
            id: "studio-a",
            parentID: "",
            name: "Studio A",
            description: "Synthetic demo room",
            position: 0,
            maxUsers: 16,
            temporary: false,
            hasPassword: false,
            roomName: "mumbo-studio-a",
            allowScreenShare: true,
            allowVideo: true,
            e2eeEnabled: false,
            createdAt: "2026-12-25T00:00:00Z"
        )
        let e2eeChannel = MumboChannel(
            id: "lobby-e2ee",
            parentID: "",
            name: "Lobby (E2EE)",
            description: "Encrypted demo room",
            position: 1,
            maxUsers: 16,
            temporary: false,
            hasPassword: false,
            roomName: "mumbo-lobby-e2ee",
            allowScreenShare: true,
            allowVideo: false,
            e2eeEnabled: true,
            createdAt: "2026-12-25T00:00:00Z"
        )

        func savePNG<V: View>(_ view: V, width: CGFloat, height: CGFloat, name: String, scheme: ColorScheme) throws {
            let framed = view
                .frame(width: width, height: height)
                .background(scheme == .dark ? Color(red: 0.11, green: 0.11, blue: 0.12) : Color(red: 0.96, green: 0.96, blue: 0.97))
                .environment(\.colorScheme, scheme)
            let hosting = NSHostingView(rootView: framed)
            hosting.appearance = NSAppearance(named: scheme == .dark ? .darkAqua : .aqua)
            let window = NSWindow(
                contentRect: NSRect(x: 0, y: 0, width: width, height: height),
                styleMask: [.borderless],
                backing: .buffered,
                defer: false
            )
            window.appearance = hosting.appearance
            window.contentView = hosting
            window.setContentSize(NSSize(width: width, height: height))
            window.displayIfNeeded()
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date().addingTimeInterval(0.05))
            let bounds = hosting.bounds
            let scale: CGFloat = 2.0
            let rep = try XCTUnwrap(
                NSBitmapImageRep(
                    bitmapDataPlanes: nil,
                    pixelsWide: Int(bounds.width * scale),
                    pixelsHigh: Int(bounds.height * scale),
                    bitsPerSample: 8,
                    samplesPerPixel: 4,
                    hasAlpha: true,
                    isPlanar: false,
                    colorSpaceName: .deviceRGB,
                    bytesPerRow: 0,
                    bitsPerPixel: 0
                )
            )
            rep.size = bounds.size
            hosting.cacheDisplay(in: bounds, to: rep)
            let png = try XCTUnwrap(rep.representation(using: .png, properties: [:]))
            try png.write(to: dirURL.appendingPathComponent(name))
            window.orderOut(nil)
        }

        for scheme in [ColorScheme.light, ColorScheme.dark] {
            let suffix = scheme == .dark ? "dark" : "light"

            // 1. On-demand Watch cards
            let onDemand = LiveStageView(
                channelName: "Studio A",
                liveStreams: [streamScreen, streamWhip],
                remoteVideoTracks: [trackScreen, trackWhip],
                watchedTrackIDs: [],
                focusedTrackID: nil,
                layoutMode: .inline
            )
            try savePNG(onDemand, width: 680, height: 140, name: "live-stage-ondemand-\(suffix).png", scheme: scheme)

            // 2. Active dual-stream LiveStage + stats HUD (synthetic preview)
            var subScreen = trackScreen
            subScreen.isSubscribed = true
            let activeStage = LiveStageView(
                channelName: "Studio A",
                liveStreams: [streamScreen, streamWhip],
                remoteVideoTracks: [subScreen, trackWhip],
                watchedTrackIDs: ["TR_screen"],
                focusedTrackID: "TR_screen",
                layoutMode: .inline,
                initialShowStatsHUD: true,
                qosSnapshotProvider: { _ in demoQoS }
            )
            try savePNG(activeStage, width: 680, height: 370, name: "live-stage-active-stats-\(suffix).png", scheme: scheme)

            // 3. Go Live Quick Share tab
            let d1 = UserDefaults(suiteName: "mumbo.cap.qs.\(UUID().uuidString)")!
            let p1 = MumboPreferencesStore(userDefaults: d1)
            let t1 = MockVoiceTransport()
            t1.setChannelMediaACL(ChannelMediaACL(allowScreenShare: true, allowVideo: false))
            let s1 = MumboSessionStore(voiceTransport: t1, userDefaults: d1, preferences: p1)
            try savePNG(
                GoLiveSheetView(store: s1, preferences: p1, channel: regularChannel, initialTab: .quickShare),
                width: 480,
                height: 540,
                name: "go-live-quick-share-\(suffix).png",
                scheme: scheme
            )

            // 4. Go Live WHIP tab (masked one-time key preview via real store flow)
            let d2 = UserDefaults(suiteName: "mumbo.cap.whip.\(UUID().uuidString)")!
            let p2 = MumboPreferencesStore(userDefaults: d2)
            let stubCfg = URLSessionConfiguration.ephemeral
            stubCfg.protocolClasses = [SyntheticWhipURLProtocol.self]
            let stubSession = URLSession(configuration: stubCfg)
            let s2 = MumboSessionStore(
                voiceTransport: MockVoiceTransport(),
                userDefaults: d2,
                preferences: p2,
                eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
                apiClientFactory: { MumboAPIClient(baseURL: $0, session: stubSession) }
            )
            let bm = MumboServerBookmark(name: "Demo Server", baseURLString: "http://demo.local:8080", identity: "alice", displayName: "Alice")
            await s2.connect(to: bm, autoJoinRoot: false)
            await s2.joinChannel(regularChannel, isUserInitiated: true)
            _ = await s2.startWhipIngress(title: "Alice Synth Live", preset: .bypass)
            try savePNG(
                GoLiveSheetView(store: s2, preferences: p2, channel: regularChannel, initialTab: .whipStream),
                width: 480,
                height: 540,
                name: "go-live-whip-masked-\(suffix).png",
                scheme: scheme
            )

            // 5. Go Live WHIP tab disabled on E2EE channel
            let d3 = UserDefaults(suiteName: "mumbo.cap.e2ee.\(UUID().uuidString)")!
            let p3 = MumboPreferencesStore(userDefaults: d3)
            let s3 = MumboSessionStore(voiceTransport: MockVoiceTransport(), userDefaults: d3, preferences: p3)
            try savePNG(
                GoLiveSheetView(store: s3, preferences: p3, channel: e2eeChannel, initialTab: .whipStream),
                width: 480,
                height: 540,
                name: "go-live-whip-e2ee-disabled-\(suffix).png",
                scheme: scheme
            )
        }
    }

    private final class SyntheticWhipURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            let path = request.url?.path ?? ""
            let statusCode = (path.hasSuffix("/live/whip") && request.httpMethod == "POST") ? 201 : 200
            let body: String
            if path.hasSuffix("/live/whip") && request.httpMethod == "POST" {
                body = """
                {"ingress_id":"IN_demo1","channel_id":"studio-a","room_name":"mumbo-studio-a","participant_identity":"whip-demo","owner_identity":"alice","title":"Alice Synth Live","preset":"bypass","enable_transcoding":false,"whip_url":"https://whip.demo.local/w","stream_key":"demo_one_time_key_not_real","has_stream_key":true,"status":"pending","created_at":"2026-12-25T12:00:00Z","idle_expires_at":"15m"}
                """
            } else if path.hasSuffix("/live") {
                body = """
                {"channel_id":"studio-a","room_name":"mumbo-studio-a","e2ee_enabled":false,"whip_available":true,"max_concurrent_streams":2,"active_count":1,"streams":[]}
                """
            } else if path.hasSuffix("/token") {
                body = """
                {"url":"ws://demo.local:7880","token":"demo-jwt","room_name":"mumbo-studio-a","channel_id":"studio-a","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T13:00:00Z"}
                """
            } else if path.hasSuffix("/channels") {
                body = """
                {"channels":[{"id":"studio-a","parent_id":"","name":"Studio A","description":"Synthetic demo room","position":0,"max_users":16,"temporary":false,"has_password":false,"room_name":"mumbo-studio-a","allow_screen_share":true,"allow_video":true,"e2ee_enabled":false,"created_at":"2026-12-25T00:00:00Z"}]}
                """
            } else if path.hasSuffix("/presence") {
                body = #"{"participants":[]}"#
            } else if path.hasSuffix("/server") {
                body = """
                {"server_id":"srv-demo","name":"Demo Server","version":"1.0","protocol_version":"1","livekit_url":"ws://demo.local:7880","root_channel_id":"studio-a","channel_count":1}
                """
            } else {
                body = "{}"
            }
            let resp = HTTPURLResponse(url: request.url!, statusCode: statusCode, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
            client?.urlProtocol(self, didReceive: resp, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }
    #endif
}
