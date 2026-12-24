import Foundation
import XCTest
@testable import MumboCore

private final class MCPStubURLProtocol: URLProtocol, @unchecked Sendable {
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

final class MumboMCPTests: XCTestCase {
    private func makeStubAPIClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPStubURLProtocol.self]
        return MumboAPIClient(
            baseURL: URL(string: "http://127.0.0.1:8080")!,
            session: URLSession(configuration: config)
        )
    }

    func testServerInfoOptionalMCPEndpointDecoding() throws {
        let withMCP = """
        {
          "name": "Mumbo",
          "version": "0.1.0",
          "protocol_version": "1",
          "livekit_url": "ws://localhost:7880",
          "root_channel_id": "root",
          "channel_count": 2,
          "mcp_endpoint": "/mcp"
        }
        """.data(using: .utf8)!
        let infoWith = try JSONDecoder().decode(MumboServerInfo.self, from: withMCP)
        XCTAssertEqual(infoWith.mcpEndpoint, "/mcp")

        let withoutMCP = """
        {
          "name": "Mumbo",
          "version": "0.1.0",
          "protocol_version": "1",
          "livekit_url": "ws://localhost:7880",
          "root_channel_id": "root",
          "channel_count": 1
        }
        """.data(using: .utf8)!
        let infoWithout = try JSONDecoder().decode(MumboServerInfo.self, from: withoutMCP)
        XCTAssertNil(infoWithout.mcpEndpoint)
    }

    @MainActor
    private func sendRPC(_ server: MumboClientMCPServer, _ json: String) async -> JSONValue? {
        guard let out = await server.handleJSON(Data(json.utf8)) else {
            return nil
        }
        return try? JSONDecoder().decode(JSONValue.self, from: out)
    }

    @MainActor
    func testClientMCPServerToolsResourcesAndPrompts() async {
        let apiClient = makeStubAPIClient()
        MCPStubURLProtocol.handler = { req in
            let response = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            switch req.url?.path {
            case "/api/v1/server":
                let body = """
                {"name":"Mumbo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1,"mcp_endpoint":"/mcp"}
                """.data(using: .utf8)!
                return (response, body)
            case "/api/v1/channels":
                let body = """
                {"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"}]}
                """.data(using: .utf8)!
                return (response, body)
            case "/api/v1/channels/root/token":
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"jwt-secret","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (response, body)
            default:
                throw URLError(.fileDoesNotExist)
            }
        }

        let transport = MockVoiceTransport()
        let session = MumboSessionController(platform: "macos", apiClient: apiClient, transport: transport)
        let server = MumboClientMCPServer(session: session)

        // Initialize + notification.
        let initResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#)
        XCTAssertEqual(initResp?.objectValue?["result"]?.objectValue?["protocolVersion"]?.stringValue, MCPConstants.protocolVersion)
        let notifResp = await sendRPC(server, #"{"jsonrpc":"2.0","method":"notifications/initialized"}"#)
        XCTAssertNil(notifResp)

        // Tools list includes 19 canonical + 2 connected tools = 21.
        let toolsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let toolsCount = toolsResp?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?.count
        XCTAssertEqual(toolsCount, 21)

        // Disconnected get_media_qos returns available=false and qos=null without fabricating metrics.
        let disconnectedQoS = await sendRPC(server, #"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"get_media_qos","arguments":{}}}"#)
        let disconnectedStructured = disconnectedQoS?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(disconnectedStructured?["available"]?.boolValue, false)
        XCTAssertEqual(disconnectedStructured?["qos"], .null)

        // Connected refresh & join channel.
        let refresh = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"client_refresh_from_server","arguments":{}}}"#)
        XCTAssertEqual(refresh?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["channel_count"]?.intValue, 1)

        let joined = await sendRPC(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"client_join_channel","arguments":{"channel_id":"root","identity":"alice"}}}"#)
        XCTAssertEqual(joined?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["room_name"]?.stringValue, "mumbo-root")

        // Deafen implies muted.
        let audio = await sendRPC(server, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"muted":false,"deafened":true}}}"#)
        XCTAssertEqual(audio?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["is_deafened"]?.boolValue, true)
        XCTAssertEqual(audio?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["is_muted"]?.boolValue, true)

        // Sync channels, select, simulate participant, list, remove.
        let _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"client_sync_channels","arguments":{"channels":[{"id":"root","parent_id":null,"name":"Root","room_name":"mumbo-root"},{"id":"lab","parent_id":"root","name":"Lab","position":1,"room_name":"mumbo-lab"}]}}}"#)
        let _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"client_select_channel","arguments":{"channel_id":"lab"}}}"#)
        let _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"client_simulate_participant","arguments":{"action":"upsert","id":"bob","display_name":"Bob","channel_id":"lab","talking_state":"talking"}}}"#)
        let parts = await sendRPC(server, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"client_list_participants","arguments":{"channel_id":"lab"}}}"#)
        XCTAssertEqual(parts?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["count"]?.intValue, 1)
        let _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"client_simulate_participant","arguments":{"action":"remove","id":"bob"}}}"#)

        // Ensure event log does not leak raw JWT.
        let events = await sendRPC(server, #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"client_list_events","arguments":{"limit":50}}}"#)
        let eventsText = events?.prettyJSONString() ?? ""
        XCTAssertFalse(eventsText.contains("jwt-secret"))

        // Connected get_media_qos returns sanitized snapshot without raw JWTs, IPs, or TURN credentials.
        let connectedQoS = await sendRPC(server, #"{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"get_media_qos","arguments":{}}}"#)
        let connectedStructured = connectedQoS?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(connectedStructured?["available"]?.boolValue, true)
        let qosObj = connectedStructured?["qos"]?.objectValue
        XCTAssertEqual(qosObj?["transport_type"]?.stringValue, "udp")
        XCTAssertEqual(qosObj?["ice_state"]?.stringValue, "connected")
        XCTAssertEqual(qosObj?["connection_quality"]?.stringValue, "excellent")
        let qosText = connectedQoS?.prettyJSONString() ?? ""
        XCTAssertFalse(qosText.contains("jwt-secret"))
        XCTAssertFalse(qosText.contains("127.0.0.1"))
        XCTAssertFalse(qosText.lowercased().contains("password"))
        XCTAssertFalse(qosText.lowercased().contains("credential"))

        // Extended canonical tools: PTT, chat, local participant audio, devices, bookmarks, RPC.
        let ptt = await sendRPC(server, #"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"client_set_transmit_mode","arguments":{"transmit_mode":"ptt","transmitting":true}}}"#)
        XCTAssertEqual(ptt?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["is_transmitting"]?.boolValue, true)

        let chat = await sendRPC(server, #"{"jsonrpc":"2.0","id":21,"method":"tools/call","params":{"name":"client_send_chat","arguments":{"channel_id":"lab","text":"hi apple","transport_mode":"text_stream"}}}"#)
        XCTAssertEqual(chat?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["text"]?.stringValue, "hi apple")
        let chatList = await sendRPC(server, #"{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"client_list_chat","arguments":{"channel_id":"lab"}}}"#)
        XCTAssertEqual(chatList?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["count"]?.intValue, 1)

        let pa = await sendRPC(server, #"{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"client_set_participant_audio","arguments":{"participant_id":"bob","local_muted":true,"local_volume":3.0}}}"#)
        XCTAssertEqual(pa?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["local_muted"]?.boolValue, true)

        let devSel = await sendRPC(server, #"{"jsonrpc":"2.0","id":24,"method":"tools/call","params":{"name":"client_select_audio_device","arguments":{"kind":"input","device_id":"loopback-input"}}}"#)
        XCTAssertEqual(devSel?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["selected_device_id"]?.stringValue, "loopback-input")

        let bmAdd = await sendRPC(server, #"{"jsonrpc":"2.0","id":25,"method":"tools/call","params":{"name":"client_manage_bookmarks","arguments":{"action":"add","id":"bm1","base_url":"http://127.0.0.1:8080","identity":"alice"}}}"#)
        XCTAssertEqual(bmAdd?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["count"]?.intValue, 1)

        let badRPC = await sendRPC(server, #"{"jsonrpc":"2.0","id":26,"method":"tools/call","params":{"name":"client_simulate_rpc","arguments":{"method":"lk.rpc.nope","payload":"{}"}}}"#)
        XCTAssertEqual(badRPC?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)
        let okRPC = await sendRPC(server, #"{"jsonrpc":"2.0","id":27,"method":"tools/call","params":{"name":"client_simulate_rpc","arguments":{"method":"mumbo.rpc.ping","payload":"{}"}}}"#)
        XCTAssertEqual(okRPC?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["accepted"]?.boolValue, true)

        // Resources & prompts.
        for uri in ["mumbo-client://state", "mumbo-client://channels", "mumbo-client://participants", "mumbo-client://events", "mumbo-client://media-qos", "mumbo-client://chat", "mumbo-client://audio"] {
            let rr = await sendRPC(server, "{\"jsonrpc\":\"2.0\",\"id\":12,\"method\":\"resources/read\",\"params\":{\"uri\":\"\(uri)\"}}")
            XCTAssertNil(rr?.objectValue?["error"])
        }
        for name in ["diagnose_client_session", "verify_channel_tree_ui"] {
            let pr = await sendRPC(server, "{\"jsonrpc\":\"2.0\",\"id\":13,\"method\":\"prompts/get\",\"params\":{\"name\":\"\(name)\"}}")
            XCTAssertNil(pr?.objectValue?["error"])
        }

        // Disconnect clears media QoS availability.
        let disc = await sendRPC(server, #"{"jsonrpc":"2.0","id":14,"method":"tools/call","params":{"name":"client_disconnect","arguments":{}}}"#)
        XCTAssertEqual(disc?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["connection_state"]?.objectValue?["status"]?.stringValue, "disconnected")
        let afterDiscQoS = await sendRPC(server, #"{"jsonrpc":"2.0","id":22,"method":"tools/call","params":{"name":"get_media_qos","arguments":{}}}"#)
        XCTAssertEqual(afterDiscQoS?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["available"]?.boolValue, false)
    }

    #if canImport(Network)
    func testLoopbackHTTPBridgeEndToEnd() async throws {
        let server = await MainActor.run {
            let session = MumboSessionController(platform: "macos", transport: MockVoiceTransport())
            return MumboClientMCPServer(session: session)
        }
        let bridge = MumboClientMCPHTTPBridge(server: server, port: 0)
        let port = try await bridge.start()
        defer { bridge.stop() }

        XCTAssertGreaterThan(port, 0)
        let url = URL(string: "http://127.0.0.1:\(port)/mcp")!

        // POST initialize.
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{}}"#.utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        let http = try XCTUnwrap(resp as? HTTPURLResponse)
        XCTAssertEqual(http.statusCode, 200)
        XCTAssertNotNil(http.value(forHTTPHeaderField: "Mcp-Session-Id"))
        let bodyText = String(data: data, encoding: .utf8) ?? ""
        XCTAssertTrue(bodyText.contains("mumbo-apple-mcp"))

        // POST tools/call.
        req.httpBody = Data(#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}"#.utf8)
        let (stateData, stateResp) = try await URLSession.shared.data(for: req)
        XCTAssertEqual((stateResp as? HTTPURLResponse)?.statusCode, 200)
        XCTAssertTrue((String(data: stateData, encoding: .utf8) ?? "").contains("macos"))

        // DELETE close session.
        var delReq = URLRequest(url: url)
        delReq.httpMethod = "DELETE"
        let (_, delResp) = try await URLSession.shared.data(for: delReq)
        XCTAssertEqual((delResp as? HTTPURLResponse)?.statusCode, 204)
    }
    #endif

    @MainActor
    func testAudioRackAdapterOptionalTools() async {
        final class FakeAudioRackAdapter: MumboAudioRackMCPAdapter {
            var safeMode = false
            var bypassed = false
            var stageGain = 1.0

            func audioRackSnapshotJSON() -> JSONValue {
                .object([
                    "safe_mode": .bool(safeMode),
                    "bypassed": .bool(bypassed),
                    "stage_gain": .double(stageGain)
                ])
            }

            func configureAudioRack(args: [String: JSONValue]) throws -> JSONValue {
                if let sm = args["safe_mode"]?.boolValue { safeMode = sm }
                if let bp = args["bypassed"]?.boolValue { bypassed = bp }
                if case let .double(g) = args["stage_gain"] { stageGain = g }
                return audioRackSnapshotJSON()
            }
        }

        let session = MumboSessionController(platform: "macos", transport: MockVoiceTransport())
        let adapter = FakeAudioRackAdapter()
        session.audioRackAdapter = adapter
        let server = MumboClientMCPServer(session: session)

        let toolsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        XCTAssertEqual(toolsResp?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?.count, 21)

        let getResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_get_audio_rack","arguments":{}}}"#)
        XCTAssertEqual(getResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["safe_mode"]?.boolValue, false)

        let cfgResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"client_configure_audio_rack","arguments":{"safe_mode":true,"bypassed":true,"stage_gain":0.75}}}"#)
        let sc = cfgResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(sc?["safe_mode"]?.boolValue, true)
        XCTAssertEqual(sc?["bypassed"]?.boolValue, true)
        XCTAssertEqual(sc?["stage_gain"], .double(0.75))
    }
}
