import Foundation
import XCTest
@testable import MumboCore

private final class StubURLProtocol: URLProtocol, @unchecked Sendable {
    static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badURL))
            return
        }
        do {
            let (response, data) = try handler(request)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

final class MumboCoreTests: XCTestCase {
    private func makeStubClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubURLProtocol.self]
        let session = URLSession(configuration: config)
        return MumboAPIClient(baseURL: URL(string: "https://mumbo.example.com")!, session: session)
    }

    private func httpResponse(for request: URLRequest, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: request.url!,
            statusCode: status,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    func testDecodeServerInfoJSON() throws {
        let json = """
        {
          "name": "Mumbo",
          "version": "0.1.0",
          "protocol_version": "1",
          "livekit_url": "ws://localhost:7880",
          "root_channel_id": "root",
          "channel_count": 3
        }
        """.data(using: .utf8)!

        let info = try JSONDecoder().decode(MumboServerInfo.self, from: json)
        XCTAssertEqual(info.name, "Mumbo")
        XCTAssertEqual(info.protocolVersion, "1")
        XCTAssertEqual(info.livekitURL, "ws://localhost:7880")
        XCTAssertEqual(info.rootChannelID, "root")
        XCTAssertEqual(info.channelCount, 3)
    }

    func testDecodeJoinTokenResponseJSON() throws {
        let json = """
        {
          "url": "ws://localhost:7880",
          "token": "eyJhbGciOiJIUzI1NiJ9.test.sig",
          "channel_id": "root",
          "room_name": "mumbo-root",
          "identity": "alice",
          "display_name": "Alice",
          "expires_at": "2026-12-25T00:00:00Z"
        }
        """.data(using: .utf8)!

        let token = try JSONDecoder().decode(JoinTokenResponse.self, from: json)
        XCTAssertEqual(token.channelID, "root")
        XCTAssertEqual(token.roomName, "mumbo-root")
        XCTAssertEqual(token.identity, "alice")
        XCTAssertEqual(token.displayName, "Alice")
    }

    func testBuildChannelTreeHierarchyAndSorting() {
        let channels = [
            MumboChannel(id: "music", parentID: "root", name: "Music", position: 2, roomName: "mumbo-music", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "general", parentID: "root", name: "General", position: 1, roomName: "mumbo-general", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "lofi", parentID: "music", name: "Lo-Fi", position: 0, roomName: "mumbo-lofi", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z"),
            MumboChannel(id: "orphan", parentID: "missing", name: "Orphan", position: 1, roomName: "mumbo-orphan", createdAt: "2026-01-01T00:00:00Z")
        ]

        let tree = MumboChannelNode.buildTree(from: channels)
        XCTAssertEqual(tree.map(\.id), ["root", "orphan"])
        XCTAssertEqual(tree[0].children.map(\.id), ["general", "music"])
        XCTAssertEqual(tree[0].children[1].children.map(\.id), ["lofi"])

        let flat = MumboChannelNode.flatten(tree)
        XCTAssertEqual(flat.map(\.channel.id), ["root", "general", "music", "lofi", "orphan"])
        XCTAssertEqual(flat.map(\.depth), [0, 1, 1, 2, 0])
    }

    func testAPIClientListChannelsAndRequestToken() async throws {
        let client = makeStubClient()

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/channels")
            let body = """
            {"channels":[{"id":"root","parent_id":null,"name":"Root","description":"Main","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"}]}
            """.data(using: .utf8)!
            return (self.httpResponse(for: request, status: 200), body)
        }
        let channels = try await client.listChannels()
        XCTAssertEqual(channels.count, 1)
        XCTAssertEqual(channels[0].roomName, "mumbo-root")

        StubURLProtocol.handler = { request in
            XCTAssertEqual(request.httpMethod, "POST")
            XCTAssertEqual(request.url?.path, "/api/v1/channels/root/token")
            let body = """
            {"url":"ws://localhost:7880","token":"tok","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
            """.data(using: .utf8)!
            return (self.httpResponse(for: request, status: 200), body)
        }
        let join = try await client.requestJoinToken(
            channelID: "root",
            request: JoinTokenRequest(identity: "alice", displayName: "Alice")
        )
        XCTAssertEqual(join.token, "tok")
    }

    func testAPIClientSurfacesErrorEnvelope() async {
        let client = makeStubClient()
        StubURLProtocol.handler = { request in
            let body = """
            {"error":{"code":"cannot_delete_root","message":"root channel cannot be deleted"}}
            """.data(using: .utf8)!
            return (self.httpResponse(for: request, status: 400), body)
        }

        do {
            try await client.deleteChannel(id: "root")
            XCTFail("Expected MumboAPIError.httpError")
        } catch let MumboAPIError.httpError(statusCode, code, message) {
            XCTAssertEqual(statusCode, 400)
            XCTAssertEqual(code, "cannot_delete_root")
            XCTAssertEqual(message, "root channel cannot be deleted")
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    @MainActor
    func testMockVoiceTransportLifecycle() async throws {
        let transport = MockVoiceTransport()
        let join = JoinTokenResponse(
            url: "ws://localhost:7880",
            token: "jwt",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T00:00:00Z"
        )

        try await transport.connect(using: join)
        XCTAssertEqual(transport.connectionState, .connected(roomName: "mumbo-root"))
        XCTAssertEqual(transport.lastJoinToken, join)

        try await transport.setDeafened(true)
        XCTAssertTrue(transport.isDeafened)
        XCTAssertTrue(transport.isMuted)

        await transport.disconnect()
        XCTAssertEqual(transport.connectionState, .disconnected)
        XCTAssertNil(transport.lastJoinToken)
    }
}
