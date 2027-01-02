import Foundation
import XCTest
@testable import MumboCore

final class StructuralParticipantsTelemetryTests: XCTestCase {
    private final class StubURLProtocol: URLProtocol {
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

        override func startLoading() {
            let path = request.url?.path ?? ""
            let body: String
            switch path {
            case "/api/v1/server":
                body = #"{"name":"Studio","version":"1.0.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"server_id":"srv-struct"}"#
            case "/api/v1/channels":
                body = #"{"channels":[{"id":"root","name":"Lobby","description":"","position":0,"max_users":0,"temporary":false,"room_name":"mumbo-root","created_at":"2026-12-31T00:00:00Z"}]}"#
            case "/api/v1/presence":
                body = #"{"participants":[]}"#
            case "/api/v1/channels/root/token":
                body = #"{"url":"ws://127.0.0.1:7880","token":"jwt-structural-test","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-31T01:00:00Z"}"#
            case "/api/v1/direct-messages":
                body = #"{"conversations":[]}"#
            default:
                body = #"{"messages":[],"has_more":false}"#
            }
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Data(body.utf8))
            client?.urlProtocolDidFinishLoading(self)
        }

        override func stopLoading() {}
    }

    private func makeDefaults() -> UserDefaults {
        let suiteName = "mumbo.structural.participants.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defaults.removePersistentDomain(forName: suiteName)
        return defaults
    }

    @MainActor
    func testStructuralParticipantsByChannelStripsTelemetryWhileParticipantsByChannelStaysLive() async throws {
        let defaults = makeDefaults()
        let transport = MockVoiceTransport()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            credentialStore: MumboInMemoryCredentialStore(),
            preferences: MumboPreferencesStore(userDefaults: defaults),
            presencePollInterval: .seconds(3600),
            serverLatencyPollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.onTermination = { _ in }
                }
            },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: session) }
        )

        let bookmark = MumboServerBookmark(
            name: "Studio",
            baseURLString: "https://studio.example.test",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: true)
        XCTAssertEqual(store.activeChannelID, "root")

        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                talkingState: .talking,
                isSelf: true,
                audioLevel: 0.72,
                isPrioritySpeaker: true
            ),
            MumboParticipant(
                id: "bob",
                displayName: "Bob",
                channelID: "root",
                isMuted: true,
                talkingState: .talking,
                isSelf: false,
                audioLevel: 0.40
            )
        ]

        // MCP / snapshot callers using `participantsByChannel` continue to see point-in-time talking state.
        let snapshotAlice = try XCTUnwrap(store.participantsByChannel["root"]?.first(where: { $0.id == "alice" }))
        XCTAssertEqual(snapshotAlice.talkingState, .talking)
        XCTAssertEqual(snapshotAlice.audioLevel, 0.72, accuracy: 0.001)

        // Sidebar structural map strips volatile telemetry while preserving all structural metadata.
        let structuralAlice = try XCTUnwrap(store.structuralParticipantsByChannel["root"]?.first(where: { $0.id == "alice" }))
        XCTAssertEqual(structuralAlice.talkingState, .passive)
        XCTAssertEqual(structuralAlice.audioLevel, 0.0, accuracy: 0.0001)
        XCTAssertTrue(structuralAlice.isSelf)
        XCTAssertTrue(structuralAlice.isPrioritySpeaker)

        let structuralBob = try XCTUnwrap(store.structuralParticipantsByChannel["root"]?.first(where: { $0.id == "bob" }))
        XCTAssertEqual(structuralBob.talkingState, .passive)
        XCTAssertEqual(structuralBob.audioLevel, 0.0, accuracy: 0.0001)
        XCTAssertTrue(structuralBob.isMuted)

        // Leaf telemetry store drives live speaking state independently.
        XCTAssertTrue(store.audioTelemetry.isSpeaking("alice"))
        XCTAssertTrue(store.trayInput.isTalking)

        // Stopping speaking in audioTelemetry clears speaking immediately without mutating structural snapshots.
        transport.participants = [
            MumboParticipant(
                id: "alice",
                displayName: "Alice",
                channelID: "root",
                talkingState: .passive,
                isSelf: true,
                audioLevel: 0.0,
                isPrioritySpeaker: true
            ),
            MumboParticipant(
                id: "bob",
                displayName: "Bob",
                channelID: "root",
                isMuted: true,
                talkingState: .passive,
                isSelf: false,
                audioLevel: 0.0
            )
        ]
        XCTAssertFalse(store.audioTelemetry.isSpeaking("alice"))
        XCTAssertFalse(store.trayInput.isTalking)
        XCTAssertEqual(MumboTrayStatusReducer.resolveState(from: store.trayInput), .idle)
    }
}
