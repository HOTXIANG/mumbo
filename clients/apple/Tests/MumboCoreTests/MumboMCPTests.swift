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

    private static let forbiddenCamelCaseParticipantKeys: Set<String> = [
        "displayName",
        "channelID",
        "isMuted",
        "isDeafened",
        "talkingState",
        "isSelf",
        "isLocalMuted",
        "localVolume",
        "audioLevel",
        "isHidden",
        "isAgent",
        "isRecorder"
    ]

    private func assertSnakeCaseParticipantObject(_ object: [String: JSONValue], file: StaticString = #filePath, line: UInt = #line) {
        let requiredSnakeCaseKeys: Set<String> = [
            "id",
            "display_name",
            "channel_id",
            "is_muted",
            "is_deafened",
            "talking_state",
            "is_self",
            "is_local_muted",
            "local_volume",
            "audio_level"
        ]
        for key in requiredSnakeCaseKeys {
            XCTAssertNotNil(object[key], "Expected snake_case key '\(key)' in participant payload", file: file, line: line)
        }
        for key in Self.forbiddenCamelCaseParticipantKeys {
            XCTAssertNil(object[key], "Unexpected camelCase key '\(key)' in participant payload", file: file, line: line)
        }
    }

    func testMumboParticipantSnakeCaseCodableRoundTrip() throws {
        let full = MumboParticipant(
            id: "bob",
            displayName: "Bob",
            channelID: "lab",
            isMuted: true,
            isDeafened: false,
            talkingState: .talking,
            isSelf: false,
            isLocalMuted: true,
            localVolume: 0.75,
            audioLevel: 0.42,
            attributes: ["role": "mod"],
            isHidden: false,
            isAgent: true,
            isRecorder: false
        )
        let fullData = try JSONEncoder().encode(full)
        let fullJSON = try JSONDecoder().decode(JSONValue.self, from: fullData)
        let fullObject = try XCTUnwrap(fullJSON.objectValue)
        assertSnakeCaseParticipantObject(fullObject)
        XCTAssertEqual(
            Set(fullObject.keys),
            [
                "id",
                "display_name",
                "channel_id",
                "is_muted",
                "is_deafened",
                "talking_state",
                "is_self",
                "is_local_muted",
                "local_volume",
                "audio_level",
                "attributes",
                "is_hidden",
                "is_agent",
                "is_recorder"
            ]
        )
        XCTAssertEqual(fullObject["display_name"]?.stringValue, "Bob")
        XCTAssertEqual(fullObject["channel_id"]?.stringValue, "lab")
        XCTAssertEqual(fullObject["is_muted"]?.boolValue, true)
        XCTAssertEqual(fullObject["is_deafened"]?.boolValue, false)
        XCTAssertEqual(fullObject["talking_state"]?.stringValue, "talking")
        XCTAssertEqual(fullObject["is_self"]?.boolValue, false)
        XCTAssertEqual(fullObject["is_local_muted"]?.boolValue, true)
        XCTAssertEqual(fullObject["is_hidden"]?.boolValue, false)
        XCTAssertEqual(fullObject["is_agent"]?.boolValue, true)
        XCTAssertEqual(fullObject["is_recorder"]?.boolValue, false)

        let decodedFull = try JSONDecoder().decode(MumboParticipant.self, from: fullData)
        XCTAssertEqual(decodedFull, full)

        let minimal = MumboParticipant(id: "alice", displayName: "Alice", channelID: "root")
        let minimalData = try JSONEncoder().encode(minimal)
        let minimalJSON = try JSONDecoder().decode(JSONValue.self, from: minimalData)
        assertSnakeCaseParticipantObject(try XCTUnwrap(minimalJSON.objectValue))
        XCTAssertEqual(try JSONDecoder().decode(MumboParticipant.self, from: minimalData), minimal)
    }

    @MainActor
    func testMCPParticipantPayloadsUseSnakeCaseKeys() async throws {
        let session = MumboSessionController(platform: "macos", transport: MockVoiceTransport())
        let server = MumboClientMCPServer(session: session)

        let simResp = await sendRPC(
            server,
            #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_simulate_participant","arguments":{"action":"upsert","id":"bob","display_name":"Bob","channel_id":"lab","is_muted":false,"is_deafened":true,"talking_state":"talking"}}}"#
        )
        let simParticipant = try XCTUnwrap(
            simResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["participant"]?.objectValue
        )
        assertSnakeCaseParticipantObject(simParticipant)
        XCTAssertEqual(simParticipant["display_name"]?.stringValue, "Bob")
        XCTAssertEqual(simParticipant["channel_id"]?.stringValue, "lab")
        XCTAssertEqual(simParticipant["is_muted"]?.boolValue, true)
        XCTAssertEqual(simParticipant["is_deafened"]?.boolValue, true)
        XCTAssertEqual(simParticipant["talking_state"]?.stringValue, "talking")

        let listResp = await sendRPC(
            server,
            #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_list_participants","arguments":{"channel_id":"lab"}}}"#
        )
        let listItems = try XCTUnwrap(
            listResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["participants"]?.arrayValue
        )
        XCTAssertEqual(listItems.count, 1)
        let listedParticipant = try XCTUnwrap(listItems.first?.objectValue)
        assertSnakeCaseParticipantObject(listedParticipant)
        XCTAssertEqual(listedParticipant["channel_id"]?.stringValue, "lab")

        let resourceResp = await sendRPC(
            server,
            #"{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"mumbo-client://participants"}}"#
        )
        let resourceText = try XCTUnwrap(
            resourceResp?.objectValue?["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue
        )
        let resourceJSON = try JSONDecoder().decode(JSONValue.self, from: Data(resourceText.utf8))
        let resourceItems = try XCTUnwrap(resourceJSON.objectValue?["participants"]?.arrayValue)
        XCTAssertEqual(resourceItems.count, 1)
        let resourceParticipant = try XCTUnwrap(resourceItems.first?.objectValue)
        assertSnakeCaseParticipantObject(resourceParticipant)
        XCTAssertEqual(resourceParticipant["display_name"]?.stringValue, "Bob")
        let decodedFromResource = try JSONDecoder().decode(
            MumboParticipant.self,
            from: JSONEncoder().encode(resourceItems[0])
        )
        XCTAssertEqual(decodedFromResource.id, "bob")
        XCTAssertEqual(decodedFromResource.displayName, "Bob")
        XCTAssertEqual(decodedFromResource.channelID, "lab")
        XCTAssertEqual(decodedFromResource.isMuted, true)
        XCTAssertEqual(decodedFromResource.isDeafened, true)
        XCTAssertEqual(decodedFromResource.talkingState, .talking)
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

        // Tools list includes 35 canonical + 2 connected tools = 37.
        let toolsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/list"}"#)
        let toolsCount = toolsResp?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?.count
        XCTAssertEqual(toolsCount, 37)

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
        for uri in [
            "mumbo-client://state", "mumbo-client://channels", "mumbo-client://participants",
            "mumbo-client://events", "mumbo-client://media-qos", "mumbo-client://chat",
            "mumbo-client://audio", "mumbo-client://audio-health",
            "mumbo-client://direct-messages", "mumbo-client://social",
            "mumbo-client://voice-ai", "mumbo-client://live-stage"
        ] {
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

    @MainActor
    func testClientMCPSelectChannelValidationTimestampAndSchemaParity() async {
        let session = MumboSessionController(platform: "macos", transport: MockVoiceTransport())
        let server = MumboClientMCPServer(session: session)

        // Zero synced channels allows any non-empty channel_id.
        let initialSel = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_select_channel","arguments":{"channel_id":"bootstrap"}}}"#)
        XCTAssertNil(initialSel?.objectValue?["result"]?.objectValue?["isError"])
        XCTAssertEqual(initialSel?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["selected_channel_id"]?.stringValue, "bootstrap")

        // Sync cyclic channels, then unknown channel_id returns isError=true without mutating state.
        let _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_sync_channels","arguments":{"channels":[{"id":"cyc-b","parent_id":"cyc-a","name":"Beta","room_name":"mumbo-cyc-b"},{"id":"cyc-a","parent_id":"cyc-b","name":"Alpha","room_name":"mumbo-cyc-a"}]}}}"#)
        let badSel = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"client_select_channel","arguments":{"channel_id":"does-not-exist-999"}}}"#)
        XCTAssertEqual(badSel?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)
        XCTAssertEqual(session.selectedChannelID, "bootstrap")

        let treeResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"client_get_channel_tree","arguments":{}}}"#)
        let tree = treeResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["tree"]?.arrayValue
        XCTAssertEqual(tree?.first?.objectValue?["channel"]?.objectValue?["id"]?.stringValue, "cyc-a")
        XCTAssertEqual(tree?.first?.objectValue?["children"]?.arrayValue?.first?.objectValue?["channel"]?.objectValue?["id"]?.stringValue, "cyc-b")

        // Event timestamp uses canonical ISO-8601 UTC "timestamp".
        let eventsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"client_list_events","arguments":{"limit":5}}}"#)
        let ev0 = eventsResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["events"]?.arrayValue?.first?.objectValue
        let ts = ev0?["timestamp"]?.stringValue ?? ""
        XCTAssertTrue(ts.contains("T") && ts.hasSuffix("Z"))
        XCTAssertNil(ev0?["timestamp_ms"])

        // tools/list inputSchema parity across the canonical tools.
        let toolsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":6,"method":"tools/list"}"#)
        let tools = toolsResp?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue ?? []
        XCTAssertEqual(tools.count, 35)
        func findTool(_ name: String) -> [String: JSONValue]? {
            tools.first(where: { $0.objectValue?["name"]?.stringValue == name })?.objectValue
        }
        let canonicalToolNames = [
            "client_get_state",
            "client_get_channel_tree",
            "client_select_channel",
            "client_connect",
            "client_disconnect",
            "client_set_audio_state",
            "client_list_participants",
            "client_list_events",
            "client_sync_channels",
            "client_simulate_participant",
            "get_media_qos",
            "get_audio_health",
            "query_diagnostics_logs"
        ]
        for toolName in canonicalToolNames {
            XCTAssertEqual(
                findTool(toolName)?["inputSchema"]?.objectValue?["additionalProperties"]?.boolValue,
                false,
                "Expected additionalProperties=false for \(toolName)"
            )
        }
        XCTAssertEqual(findTool("client_select_channel")?["inputSchema"]?.objectValue?["properties"]?.objectValue?["channel_id"]?.objectValue?["minLength"]?.intValue, 1)
        for field in ["channel_id", "room_name", "url", "token", "identity"] {
            XCTAssertEqual(findTool("client_connect")?["inputSchema"]?.objectValue?["properties"]?.objectValue?[field]?.objectValue?["minLength"]?.intValue, 1)
        }
        XCTAssertEqual(findTool("client_simulate_participant")?["inputSchema"]?.objectValue?["properties"]?.objectValue?["id"]?.objectValue?["minLength"]?.intValue, 1)
        let limitSchema = findTool("client_list_events")?["inputSchema"]?.objectValue?["properties"]?.objectValue?["limit"]?.objectValue
        XCTAssertEqual(limitSchema?["minimum"]?.intValue, 1)
        XCTAssertEqual(limitSchema?["maximum"]?.intValue, 256)
        XCTAssertEqual(limitSchema?["default"]?.intValue, 50)
        let syncItems = findTool("client_sync_channels")?["inputSchema"]?.objectValue?["properties"]?.objectValue?["channels"]?.objectValue?["items"]?.objectValue
        XCTAssertEqual(syncItems?["type"]?.stringValue, "object")
        XCTAssertEqual(syncItems?["required"], .array([.string("id"), .string("name"), .string("room_name")]))
        XCTAssertEqual(syncItems?["properties"]?.objectValue?["parent_id"]?.objectValue?["type"], .array([.string("string"), .string("null")]))

        // resources/list includes description on mumbo-client://media-qos and mumbo-client://audio-health.
        let resResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":7,"method":"resources/list"}"#)
        let resources = resResp?.objectValue?["result"]?.objectValue?["resources"]?.arrayValue ?? []
        XCTAssertEqual(resources.count, 12)
        let mediaQoSRes = resources.first(where: { $0.objectValue?["uri"]?.stringValue == "mumbo-client://media-qos" })?.objectValue
        XCTAssertFalse((mediaQoSRes?["description"]?.stringValue ?? "").isEmpty)
        let audioHealthRes = resources.first(where: { $0.objectValue?["uri"]?.stringValue == "mumbo-client://audio-health" })?.objectValue
        XCTAssertFalse((audioHealthRes?["description"]?.stringValue ?? "").isEmpty)
    }

    @MainActor
    func testAudioHealthAndDiagnosticsLogsFilterAndRedact() async throws {
        let transport = MockVoiceTransport()
        let session = MumboSessionController(
            platform: "macos",
            transport: transport,
            diagnosticsLogBuffer: MumboDiagnosticsLogBuffer(policy: MumboLogPolicy(defaultLevel: .debug))
        )
        let server = MumboClientMCPServer(session: session)

        // Default unavailable audio health returns 5s watchdog threshold and 32-bucket histograms.
        let emptyResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"get_audio_health","arguments":{}}}"#)
        let emptySC = try XCTUnwrap(emptyResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(emptySC["available"]?.boolValue, false)
        XCTAssertEqual(emptySC["watchdog"]?.objectValue?["stall_threshold_ms"]?.intValue, 5_000)
        XCTAssertEqual(emptySC["latency"]?.objectValue?["input"]?.objectValue?["buckets"]?.arrayValue?.count, 32)
        XCTAssertEqual(emptySC["latency"]?.objectValue?["output"]?.objectValue?["buckets"]?.arrayValue?.count, 32)

        // Wire real #343 watchdog & histogram types through MockVoiceTransport.
        let hist = MumboAudioLatencyHistogram(sampleMask: 0)
        hist.recordDurationNs(120_000)
        hist.recordDurationNs(480_000)
        var watchdog = MumboAudioHealthWatchdog()
        watchdog.setActiveCall(true)
        let tracker = MumboAudioCallbackHealthTracker(sampleMask: 0)
        tracker.beginMonitoring(nowUptimeNs: 1_000_000_000)
        let decision = watchdog.evaluate(snapshot: tracker.snapshot(), nowUptimeNs: 6_500_000_000, monitorInput: true)
        guard case let .triggerRecovery(dirs, attempt, _, notifyUser) = decision else {
            return XCTFail("Expected stall triggerRecovery decision")
        }
        XCTAssertTrue(notifyUser)

        let join = JoinTokenResponse(
            url: "ws://127.0.0.1:7880",
            token: "fake-join-jwt",
            channelID: "root",
            roomName: "mumbo-root",
            identity: "alice",
            displayName: "Alice",
            expiresAt: "2026-12-25T00:00:00Z"
        )
        try await session.connect(using: join)
        transport.mockAudioHealth = MumboAudioHealthSnapshot(
            watchdog: MumboAudioWatchdogSnapshot(
                isActive: watchdog.isActiveCall,
                isMonitoring: true,
                stallThresholdMs: watchdog.stallThresholdNs / 1_000_000,
                stalledDirections: Array(dirs),
                backoffAttempt: attempt,
                nextRecoveryAllowedInMs: 1_000,
                alertEmitted: watchdog.didEmitAlertForCurrentEpisode,
                inputMsSinceLastCallback: 5_500,
                outputMsSinceLastCallback: 5_500
            ),
            inputLatency: hist.snapshot(),
            outputLatency: .empty,
            updatedAt: "2026-12-24T22:50:00Z"
        )

        let liveResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"get_audio_health","arguments":{}}}"#)
        let liveSC = try XCTUnwrap(liveResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(liveSC["available"]?.boolValue, true)
        XCTAssertEqual(liveSC["watchdog"]?.objectValue?["backoff_attempt"]?.intValue, 1)
        XCTAssertEqual(liveSC["watchdog"]?.objectValue?["alert_emitted"]?.boolValue, true)
        XCTAssertEqual(liveSC["latency"]?.objectValue?["input"]?.objectValue?["sample_count"]?.intValue, 2)
        XCTAssertEqual(liveSC["latency"]?.objectValue?["input"]?.objectValue?["buckets"]?.arrayValue?.count, 32)
        XCTAssertEqual(liveSC["join_timing"], .null)

        let timingSnapshot = MumboJoinTimingSnapshot(
            mode: "cold",
            alwaysPreparedAction: "enabled",
            serverConnectMs: 18.2,
            tokenMintMs: 9.4,
            micPermissionMs: 1.1,
            audioPrepareMs: 12.0,
            roomConnectMs: 85.0,
            audioSubscribeMs: 6.5,
            micPublishMs: 28.0,
            timeToEnterMs: 112.0,
            totalReadyMs: 140.0,
            serverTimingACLMs: 2.3,
            serverTimingConflictMs: 0.0,
            serverTimingMintMs: 4.5,
            reusedCaptureOptions: false,
            skippedRackAttach: false,
            skippedNCAttach: false
        )
        transport.lastJoinTimingSnapshot = timingSnapshot
        transport.onJoinTimingSnapshot?(timingSnapshot)
        let timedResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"get_audio_health","arguments":{}}}"#)
        let timedSC = try XCTUnwrap(timedResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        let joinTiming = try XCTUnwrap(timedSC["join_timing"]?.objectValue)
        for field in [
            "server_connect_ms", "token_mint_ms", "mic_permission_ms", "audio_prepare_ms",
            "room_connect_ms", "audio_subscribe_ms", "mic_publish_ms", "time_to_enter_ms", "total_ready_ms"
        ] {
            let isNumeric: Bool
            switch joinTiming[field] {
            case .double, .int:
                isNumeric = true
            default:
                isNumeric = false
            }
            XCTAssertTrue(isNumeric, "missing numeric \(field)")
        }
        let timedRaw = timedResp?.prettyJSONString() ?? ""
        XCTAssertFalse(timedRaw.contains("fake-join-jwt"))
        XCTAssertFalse(timedRaw.contains("ws://"))
        XCTAssertFalse(timedRaw.contains("alice"))

        let resourceResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"mumbo-client://audio-health"}}"#)
        let resourceText = try XCTUnwrap(resourceResp?.objectValue?["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        XCTAssertTrue(resourceText.contains("\"stalled_directions\""))
        XCTAssertTrue(resourceText.contains("\"join_timing\""))

        // Diagnostics log filtering & strict redaction (JWT, Bearer, password, secret, turn_credential, audio samples, raw IPv4/IPv6).
        let fakeJWT = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjMifQ.secretSignatureXYZ"
        session.recordDiagnosticsLog(
            level: .warning,
            category: .audio,
            message: "stall from ws://192.168.42.99:7880 ws://[2001:db8::1]:7880 fe80::1%en0 ::ffff:192.0.2.1 Bearer my-bearer-secret password=\"my-pass\" secret=top-secret turn_credential=turn-secret-1 turn_credential: \"turn-secret-2\" audio_samples=[0.1, -0.2, 0.3] jwt=\(fakeJWT)",
            metadata: [
                "token": "raw-tok-123",
                "password": "raw-pw-456",
                "client_ip": "203.0.113.7",
                "audio_samples": "[0.1, -0.2]",
                "room": "mumbo-lab"
            ]
        )
        // Verify buffer does NOT retain raw IPs, turn_credential, or audio_samples in memory.
        let bufferedText = session.diagnosticsLogBuffer.entries().map(\.message).joined(separator: "\n")
        XCTAssertFalse(bufferedText.contains("192.168.42.99"))
        XCTAssertFalse(bufferedText.contains("turn-secret-1"))
        XCTAssertFalse(bufferedText.contains("turn-secret-2"))
        XCTAssertFalse(bufferedText.contains("0.1, -0.2, 0.3"))
        XCTAssertFalse(bufferedText.contains("::ffff:"))
        session.recordDiagnosticsLog(
            level: .error,
            category: .security,
            message: "auth failed from 10.20.30.40"
        )

        let logsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"query_diagnostics_logs","arguments":{"level":"warning","category":"audio","limit":9999}}}"#)
        let rawLogs = logsResp?.prettyJSONString() ?? ""
        for leaked in [
            "192.168.42.99", "2001:db8::1", "fe80::1", "%en0", "::ffff:", "192.0.2.1",
            "203.0.113.7", "10.20.30.40",
            "my-bearer-secret", "my-pass", "top-secret",
            "turn-secret-1", "turn-secret-2", "0.1, -0.2, 0.3", fakeJWT,
            "raw-tok-123", "raw-pw-456", "[0.1, -0.2]", "fake-join-jwt"
        ] {
            XCTAssertFalse(rawLogs.contains(leaked), "Secret/IP leaked: \(leaked)")
        }
        let logsSC = try XCTUnwrap(logsResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(logsSC["count"]?.intValue, 1)
        XCTAssertEqual(logsSC["filters"]?.objectValue?["limit"]?.intValue, 256)
        let entryMeta = logsSC["entries"]?.arrayValue?.first?.objectValue?["metadata"]?.objectValue
        XCTAssertEqual(entryMeta?["room"]?.stringValue, "mumbo-lab")
        XCTAssertEqual(entryMeta?["audio_samples"]?.stringValue, "<redacted>")

        let badFilter = await sendRPC(server, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"query_diagnostics_logs","arguments":{"level":"fatal"}}}"#)
        XCTAssertEqual(badFilter?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)

        await session.disconnect()
        let afterDisc = await sendRPC(server, #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"get_audio_health","arguments":{}}}"#)
        XCTAssertEqual(afterDisc?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["available"]?.boolValue, false)
    }

    @MainActor
    func testClientSetAudioStateEnforcesDeafenedImpliesMutedAcrossCalls() async throws {
        let transport = MockVoiceTransport()
        try await transport.setDeafened(true)
        transport.localAudioLevel = 0.5
        try await transport.setMuted(false)
        XCTAssertTrue(transport.isDeafened)
        XCTAssertTrue(transport.isMuted)
        XCTAssertEqual(transport.localAudioLevel, 0.0)

        let session = MumboSessionController(platform: "macos", transport: MockVoiceTransport())
        let server = MumboClientMCPServer(session: session)

        let deafen = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"deafened":true}}}"#)
        let deafenObj = deafen?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(deafenObj?["is_deafened"]?.boolValue, true)
        XCTAssertEqual(deafenObj?["is_muted"]?.boolValue, true)

        let unmuteWhileDeafened = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"muted":false}}}"#)
        let unmuteObj = unmuteWhileDeafened?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(unmuteObj?["is_deafened"]?.boolValue, true)
        XCTAssertEqual(unmuteObj?["is_muted"]?.boolValue, true)

        let bothConflict = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"deafened":true,"muted":false}}}"#)
        let conflictObj = bothConflict?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(conflictObj?["is_deafened"]?.boolValue, true)
        XCTAssertEqual(conflictObj?["is_muted"]?.boolValue, true)

        let undeafenOnly = await sendRPC(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"deafened":false}}}"#)
        let undeafenObj = undeafenOnly?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(undeafenObj?["is_deafened"]?.boolValue, false)
        XCTAssertEqual(undeafenObj?["is_muted"]?.boolValue, true)

        _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"deafened":true}}}"#)
        let clearBoth = await sendRPC(server, #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"deafened":false,"muted":false}}}"#)
        let clearObj = clearBoth?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(clearObj?["is_deafened"]?.boolValue, false)
        XCTAssertEqual(clearObj?["is_muted"]?.boolValue, false)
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
        XCTAssertEqual(toolsResp?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?.count, 37)

        let getResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_get_audio_rack","arguments":{}}}"#)
        XCTAssertEqual(getResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["safe_mode"]?.boolValue, false)

        let cfgResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"client_configure_audio_rack","arguments":{"safe_mode":true,"bypassed":true,"stage_gain":0.75}}}"#)
        let sc = cfgResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(sc?["safe_mode"]?.boolValue, true)
        XCTAssertEqual(sc?["bypassed"]?.boolValue, true)
        XCTAssertEqual(sc?["stage_gain"], .double(0.75))
    }

    @MainActor
    func testLiveStoreBindingSynchronizesStateAndConnectedTools() async throws {
        let suiteName = "mumbo.mcp.live-store.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        final class StubState: @unchecked Sendable {
            var serverName = "Live Stub"
            var channels: [MumboChannel] = [
                MumboChannel(id: "root", parentID: nil, name: "Root", position: 0, roomName: "mumbo-root", createdAt: "2026-01-01T00:00:00Z"),
                MumboChannel(id: "lab", parentID: "root", name: "Lab", position: 1, roomName: "mumbo-lab", createdAt: "2026-01-01T00:00:00Z")
            ]
        }
        let stubState = StubState()
        let encoder = JSONEncoder()
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPStubURLProtocol.self]
        let stubSession = URLSession(configuration: config)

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
                {"name":"\(stubState.serverName)","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":\(stubState.channels.count),"mcp_endpoint":"/mcp"}
                """.data(using: .utf8)!
                return (response, body)
            case "/api/v1/channels":
                let body = try encoder.encode(ChannelsResponse(channels: stubState.channels))
                return (response, body)
            case "/api/v1/presence":
                return (response, #"{"participants":[]}"#.data(using: .utf8)!)
            case "/api/v1/channels/root/token":
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"jwt-live-secret","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (response, body)
            case "/api/v1/channels/lab/token":
                let body = """
                {"url":"ws://127.0.0.1:7880","token":"jwt-lab-secret","channel_id":"lab","room_name":"mumbo-lab","identity":"guest","display_name":"Guest","expires_at":"2026-12-25T00:00:00Z"}
                """.data(using: .utf8)!
                return (response, body)
            default:
                throw URLError(.fileDoesNotExist)
            }
        }
        defer { MCPStubURLProtocol.handler = nil }

        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            bookmarksStorageKey: "bookmarks",
            recentServersStorageKey: "recents",
            presencePollInterval: .seconds(60),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.finish()
                }
            },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: stubSession) }
        )
        let controller = MumboSessionController(
            platform: "apple",
            apiClient: store.apiClient,
            transport: store.voiceTransport,
            channels: store.channels
        )
        controller.bind(to: store)
        let server = MumboClientMCPServer(session: controller)

        // Initially disconnected: connected tools are hidden and fail gracefully.
        let initialTools = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let initialToolNames = Set(
            (initialTools?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue ?? [])
                .compactMap { $0.objectValue?["name"]?.stringValue }
        )
        XCTAssertEqual(initialToolNames.count, 35)
        XCTAssertFalse(initialToolNames.contains("client_refresh_from_server"))
        XCTAssertFalse(initialToolNames.contains("client_join_channel"))

        let hiddenRefresh = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_refresh_from_server","arguments":{}}}"#)
        XCTAssertEqual(hiddenRefresh?.objectValue?["error"]?.objectValue?["code"]?.intValue, MCPConstants.methodNotFoundCode)
        let hiddenJoin = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"client_join_channel","arguments":{"channel_id":"root","identity":"alice"}}}"#)
        XCTAssertEqual(hiddenJoin?.objectValue?["error"]?.objectValue?["code"]?.intValue, MCPConstants.methodNotFoundCode)

        // Connect store without auto-join: controller updates live without one-shot snapshot lag.
        let bookmark = MumboServerBookmark(
            name: "Stub",
            baseURLString: "http://127.0.0.1:8080",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        XCTAssertEqual(controller.apiClient?.baseURL.absoluteString, "http://127.0.0.1:8080")
        XCTAssertEqual(controller.serverInfo?.name, "Live Stub")
        XCTAssertEqual(controller.channels.map(\.id), ["root", "lab"])
        XCTAssertEqual(controller.identity, "alice")
        XCTAssertNil(controller.selectedChannelID)

        let connectedTools = await sendRPC(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/list"}"#)
        let connectedToolNames = Set(
            (connectedTools?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue ?? [])
                .compactMap { $0.objectValue?["name"]?.stringValue }
        )
        XCTAssertEqual(connectedToolNames.count, 37)
        XCTAssertTrue(connectedToolNames.contains("client_refresh_from_server"))
        XCTAssertTrue(connectedToolNames.contains("client_join_channel"))

        let stateResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}"#)
        let stateObj = stateResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue
        XCTAssertEqual(stateObj?["server_url"]?.stringValue, "http://127.0.0.1:8080")
        XCTAssertEqual(stateObj?["identity"]?.stringValue, "alice")
        XCTAssertEqual(stateObj?["channel_count"]?.intValue, 2)

        // Store joinChannel propagates activeChannelID to controller.
        await store.joinChannel(stubState.channels[0])
        XCTAssertEqual(controller.selectedChannelID, "root")
        XCTAssertEqual(store.activeChannelID, "root")

        // Server mutation refreshed through MCP updates both controller and store.
        stubState.serverName = "Live Stub v2"
        stubState.channels.append(
            MumboChannel(id: "studio", parentID: "root", name: "Studio", position: 2, roomName: "mumbo-studio", createdAt: "2026-01-01T00:00:00Z")
        )
        let refreshed = await sendRPC(server, #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"client_refresh_from_server","arguments":{}}}"#)
        XCTAssertEqual(refreshed?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["channel_count"]?.intValue, 3)
        XCTAssertEqual(controller.serverInfo?.name, "Live Stub v2")
        XCTAssertEqual(store.serverInfo?.name, "Live Stub v2")
        XCTAssertEqual(store.channels.map(\.id), ["root", "lab", "studio"])

        // MCP client_join_channel disconnects previous room and syncs store activeChannelID while preserving custom identity.
        let joined = await sendRPC(server, #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"client_join_channel","arguments":{"channel_id":"lab","identity":"guest","display_name":"Guest"}}}"#)
        XCTAssertEqual(joined?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["room_name"]?.stringValue, "mumbo-lab")
        XCTAssertEqual(transport.disconnectCallCount, 1)
        XCTAssertEqual(store.activeChannelID, "lab")
        XCTAssertEqual(controller.selectedChannelID, "lab")
        XCTAssertEqual(controller.identity, "guest")

        // Event log stays redacted (no JWTs).
        let events = await sendRPC(server, #"{"jsonrpc":"2.0","id":8,"method":"tools/call","params":{"name":"client_list_events","arguments":{"limit":50}}}"#)
        let eventsText = events?.prettyJSONString() ?? ""
        XCTAssertFalse(eventsText.contains("jwt-live-secret"))
        XCTAssertFalse(eventsText.contains("jwt-lab-secret"))

        // Disconnect clears controller state and hides connected tools again.
        await store.disconnectFromServer()
        XCTAssertNil(controller.apiClient)
        XCTAssertNil(controller.serverInfo)
        XCTAssertTrue(controller.channels.isEmpty)
        XCTAssertNil(controller.selectedChannelID)
        XCTAssertNil(controller.identity)

        let postDiscTools = await sendRPC(server, #"{"jsonrpc":"2.0","id":9,"method":"tools/list"}"#)
        XCTAssertEqual(postDiscTools?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue?.count, 35)
    }

    @MainActor
    func testMCPAudioStateSyncsToSessionStoreAndPreservesPreJoinAndUnmuteTransitions() async throws {
        let suiteName = "mumbo.mcp.audio-sync.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [MCPStubURLProtocol.self]
        let stubSession = URLSession(configuration: config)
        MCPStubURLProtocol.handler = { req in
            let response = HTTPURLResponse(
                url: req.url!,
                statusCode: 200,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            switch req.url?.path {
            case "/api/v1/server":
                return (response, #"{"name":"Audio Stub","version":"0.1.0","protocol_version":"1","livekit_url":"ws://127.0.0.1:7880","root_channel_id":"root","channel_count":1}"#.data(using: .utf8)!)
            case "/api/v1/channels":
                return (response, #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-01-01T00:00:00Z"}]}"#.data(using: .utf8)!)
            case "/api/v1/presence":
                return (response, #"{"participants":[]}"#.data(using: .utf8)!)
            case "/api/v1/channels/root/token":
                return (response, #"{"url":"ws://127.0.0.1:7880","token":"jwt-audio-secret","channel_id":"root","room_name":"mumbo-root","identity":"alice","display_name":"Alice","expires_at":"2026-12-25T00:00:00Z"}"#.data(using: .utf8)!)
            default:
                throw URLError(.fileDoesNotExist)
            }
        }
        defer { MCPStubURLProtocol.handler = nil }

        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            bookmarksStorageKey: "bookmarks",
            recentServersStorageKey: "recents",
            presencePollInterval: .seconds(60),
            eventStreamFactory: { _, _ in
                AsyncThrowingStream { continuation in
                    continuation.finish()
                }
            },
            apiClientFactory: { MumboAPIClient(baseURL: $0, session: stubSession) }
        )
        let controller = MumboSessionController(
            platform: "apple",
            apiClient: store.apiClient,
            transport: store.voiceTransport,
            channels: store.channels
        )
        controller.bind(to: store)
        let server = MumboClientMCPServer(session: controller)

        // MCP client_set_audio_state propagates mute and deafen back into MumboSessionStore.
        _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"muted":true}}}"#)
        XCTAssertTrue(store.isMuted)
        XCTAssertFalse(store.isDeafened)

        _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"deafened":true,"muted":false}}}"#)
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isMuted)

        _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"deafened":false}}}"#)
        XCTAssertFalse(store.isDeafened)
        XCTAssertTrue(store.isMuted)

        _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"muted":false}}}"#)
        XCTAssertFalse(store.isDeafened)
        XCTAssertFalse(store.isMuted)

        // Unmuting from deafened via store.toggleMute() must not get reverted by re-entrant syncFromTransport().
        let bookmark = MumboServerBookmark(
            name: "Audio Stub",
            baseURLString: "http://127.0.0.1:8080",
            identity: "alice",
            displayName: "Alice"
        )
        await store.connect(to: bookmark, autoJoinRoot: false)
        store.transmitMode = .ptt
        await store.joinChannel(store.channels[0])
        XCTAssertTrue(store.isMuted)
        XCTAssertTrue(transport.isMuted)

        await store.toggleDeafen()
        XCTAssertTrue(store.isDeafened)
        XCTAssertTrue(store.isMuted)
        XCTAssertTrue(transport.isDeafened)
        XCTAssertTrue(transport.isMuted)

        await store.toggleMute()
        XCTAssertFalse(store.isDeafened)
        XCTAssertFalse(store.isMuted)
        XCTAssertFalse(transport.isDeafened)
        XCTAssertFalse(transport.isMuted)
    }

    @MainActor
    func testCanonicalV2ToolsResourcesPresentationKindsAndRedaction() async throws {
        let session = MumboSessionController(platform: "apple", transport: MockVoiceTransport())
        let server = MumboClientMCPServer(session: session)

        // Exact 35 canonical tools, 12 resources, 2 prompts.
        let toolsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
        let toolNames = Set(
            (toolsResp?.objectValue?["result"]?.objectValue?["tools"]?.arrayValue ?? [])
                .compactMap { $0.objectValue?["name"]?.stringValue }
        )
        XCTAssertEqual(toolNames.count, 35)
        for required in [
            "client_send_dm", "client_list_dms", "client_edit_message", "client_delete_message",
            "client_toggle_reaction", "client_set_typing", "client_mark_read",
            "client_set_social_relation", "client_set_channel_preference",
            "client_get_voice_ai", "client_set_voice_ai", "client_set_loopback",
            "client_set_live_stage", "client_get_unread_summary"
        ] {
            XCTAssertTrue(toolNames.contains(required), "Missing canonical v2 tool \(required)")
        }

        let resResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"resources/list"}"#)
        let resURIs = Set(
            (resResp?.objectValue?["result"]?.objectValue?["resources"]?.arrayValue ?? [])
                .compactMap { $0.objectValue?["uri"]?.stringValue }
        )
        XCTAssertEqual(resURIs.count, 12)
        for uri in [
            "mumbo-client://direct-messages", "mumbo-client://social",
            "mumbo-client://voice-ai", "mumbo-client://live-stage"
        ] {
            XCTAssertTrue(resURIs.contains(uri), "Missing canonical v2 resource \(uri)")
        }

        let promptsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"prompts/list"}"#)
        XCTAssertEqual(promptsResp?.objectValue?["result"]?.objectValue?["prompts"]?.arrayValue?.count, 2)

        // Presentation kinds & is_enterable via MumboChannel.presentationKind(hasChildren:), NO is_category.
        let syncResp = await sendRPC(
            server,
            #"{"jsonrpc":"2.0","id":4,"method":"tools/call","params":{"name":"client_sync_channels","arguments":{"channels":[{"id":"cat","parent_id":null,"name":"Category","room_name":"mumbo-cat","position":0,"my_permissions":{"enter":false}},{"id":"general","parent_id":"cat","name":"General","room_name":"mumbo-general","position":0},{"id":"secret","parent_id":"cat","name":"Secret","room_name":"mumbo-secret","position":1,"has_password":true},{"id":"locked","parent_id":null,"name":"Locked Leaf","room_name":"mumbo-locked","position":1,"my_permissions":{"enter":false}}]}}}"#
        )
        let tree = try XCTUnwrap(
            syncResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["tree"]?.arrayValue
        )
        XCTAssertEqual(tree.count, 2)
        let catNode = try XCTUnwrap(tree[0].objectValue)
        XCTAssertEqual(catNode["presentation_kind"]?.stringValue, "category_folder")
        XCTAssertEqual(catNode["is_enterable"]?.boolValue, false)
        XCTAssertNil(catNode["is_category"])
        let catChildren = try XCTUnwrap(catNode["children"]?.arrayValue)
        XCTAssertEqual(catChildren[0].objectValue?["presentation_kind"]?.stringValue, "channel")
        XCTAssertEqual(catChildren[0].objectValue?["is_enterable"]?.boolValue, true)
        XCTAssertEqual(catChildren[1].objectValue?["presentation_kind"]?.stringValue, "password_channel")
        XCTAssertEqual(catChildren[1].objectValue?["is_enterable"]?.boolValue, true)
        let lockedNode = try XCTUnwrap(tree[1].objectValue)
        XCTAssertEqual(lockedNode["presentation_kind"]?.stringValue, "restricted_channel")
        XCTAssertEqual(lockedNode["is_enterable"]?.boolValue, false)
        XCTAssertNil(lockedNode["is_category"])

        // client_connect rejects non-enterable channels (category_folder & restricted_channel).
        let connectCat = await sendRPC(
            server,
            #"{"jsonrpc":"2.0","id":5,"method":"tools/call","params":{"name":"client_connect","arguments":{"channel_id":"cat","room_name":"mumbo-cat","url":"ws://127.0.0.1:7880","token":"jwt-cat","identity":"alice"}}}"#
        )
        XCTAssertEqual(connectCat?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)
        let connectLocked = await sendRPC(
            server,
            #"{"jsonrpc":"2.0","id":6,"method":"tools/call","params":{"name":"client_connect","arguments":{"channel_id":"locked","room_name":"mumbo-locked","url":"ws://127.0.0.1:7880","token":"jwt-locked","identity":"alice"}}}"#
        )
        XCTAssertEqual(connectLocked?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)

        // Connect to enterable channel.
        let connectOk = await sendRPC(
            server,
            #"{"jsonrpc":"2.0","id":7,"method":"tools/call","params":{"name":"client_connect","arguments":{"channel_id":"general","room_name":"mumbo-general","url":"ws://127.0.0.1:7880","token":"jwt-ok-secret","identity":"alice"}}}"#
        )
        XCTAssertNil(connectOk?.objectValue?["result"]?.objectValue?["isError"])

        // Channel chat with mention creates unread/mention counts when off-channel.
        let secretChatBody = "ULTRA_SECRET_CHANNEL_MSG_XYZ"
        let chSend = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":8,\"method\":\"tools/call\",\"params\":{\"name\":\"client_send_chat\",\"arguments\":{\"channel_id\":\"secret\",\"sender\":\"bob\",\"text\":\"\(secretChatBody)\",\"mention_identities\":[\"alice\"],\"reply_to_id\":\"0\",\"attachment_ids\":[\"att-1\"]}}}"
        )
        let chMsg = try XCTUnwrap(chSend?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(chMsg["scope"]?.stringValue, "channel")
        XCTAssertEqual(chMsg["deleted"]?.boolValue, false)
        XCTAssertEqual(chMsg["attachment_ids"], .array([.string("att-1")]))
        XCTAssertEqual(chMsg["reactions"], .array([]))
        let chMsgID = try XCTUnwrap(chMsg["id"]?.intValue)

        // DMs: reject empty, send, list summary & peer detail, limit clamping, redaction.
        let badDM = await sendRPC(server, #"{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"client_send_dm","arguments":{"peer_identity":"bob","text":""}}}"#)
        XCTAssertEqual(badDM?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)

        let secretDMBody = "PRIVATE_DM_BODY_DO_NOT_LOG_987"
        let dmSend1 = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":10,\"method\":\"tools/call\",\"params\":{\"name\":\"client_send_dm\",\"arguments\":{\"peer_identity\":\"bob\",\"sender\":\"bob\",\"text\":\"\(secretDMBody)\"}}}"
        )
        let dmSC = try XCTUnwrap(dmSend1?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(dmSC["dm_count"]?.intValue, 1)
        let dmID = try XCTUnwrap(dmSC["message"]?.objectValue?["id"]?.stringValue)

        let dmSummary = await sendRPC(server, #"{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"client_list_dms","arguments":{}}}"#)
        XCTAssertEqual(dmSummary?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["count"]?.intValue, 1)

        let dmPeer = await sendRPC(server, #"{"jsonrpc":"2.0","id":12,"method":"tools/call","params":{"name":"client_list_dms","arguments":{"peer_identity":"bob","limit":999}}}"#)
        let dmPeerSC = try XCTUnwrap(dmPeer?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(dmPeerSC["count"]?.intValue, 1)
        XCTAssertEqual(dmPeerSC["unread_count"]?.intValue, 1)

        // Unread summary reflects off-channel mention + DM.
        let unreadResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":13,"method":"tools/call","params":{"name":"client_get_unread_summary","arguments":{}}}"#)
        let unreadSC = try XCTUnwrap(unreadResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(unreadSC["total_unread_count"]?.intValue, 2)
        XCTAssertEqual(unreadSC["total_unread_mention_count"]?.intValue, 1)

        // Edit, reaction, delete (channel + DM).
        let editedBody = "EDITED_SECRET_BODY_456"
        let editResp = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":14,\"method\":\"tools/call\",\"params\":{\"name\":\"client_edit_message\",\"arguments\":{\"scope\":\"direct\",\"peer_identity\":\"bob\",\"message_id\":\"\(dmID)\",\"text\":\"\(editedBody)\"}}}"
        )
        XCTAssertEqual(editResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["message"]?.objectValue?["text"]?.stringValue, editedBody)
        XCTAssertNotNil(editResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["message"]?.objectValue?["edited_at_ms"])

        // Invalid emoji containing '/' rejected.
        let badEmoji = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":15,\"method\":\"tools/call\",\"params\":{\"name\":\"client_toggle_reaction\",\"arguments\":{\"scope\":\"channel\",\"channel_id\":\"secret\",\"message_id\":\(chMsgID),\"emoji\":\"a/b\",\"action\":\"add\"}}}"
        )
        XCTAssertEqual(badEmoji?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)

        _ = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":16,\"method\":\"tools/call\",\"params\":{\"name\":\"client_toggle_reaction\",\"arguments\":{\"scope\":\"channel\",\"channel_id\":\"secret\",\"message_id\":\(chMsgID),\"emoji\":\"👍\",\"action\":\"add\"}}}"
        )
        let reactResp = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":17,\"method\":\"tools/call\",\"params\":{\"name\":\"client_toggle_reaction\",\"arguments\":{\"scope\":\"channel\",\"channel_id\":\"secret\",\"message_id\":\(chMsgID),\"emoji\":\"🎉\",\"action\":\"add\",\"actor\":\"bob\"}}}"
        )
        let reactions = try XCTUnwrap(reactResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["reactions"]?.arrayValue)
        XCTAssertEqual(reactions.count, 2)
        XCTAssertEqual(reactions[0].objectValue?["emoji"]?.stringValue, "🎉")
        XCTAssertEqual(reactions[0].objectValue?["reacted_by_me"]?.boolValue, false)
        XCTAssertEqual(reactions[1].objectValue?["emoji"]?.stringValue, "👍")
        XCTAssertEqual(reactions[1].objectValue?["reacted_by_me"]?.boolValue, true)

        // Delete tombstone clears text & attachments and prevents subsequent edit/reaction.
        let delResp = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":18,\"method\":\"tools/call\",\"params\":{\"name\":\"client_delete_message\",\"arguments\":{\"scope\":\"channel\",\"channel_id\":\"secret\",\"message_id\":\(chMsgID)}}}"
        )
        let delMsg = try XCTUnwrap(delResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["message"]?.objectValue)
        XCTAssertEqual(delMsg["deleted"]?.boolValue, true)
        XCTAssertEqual(delMsg["text"]?.stringValue, "")
        XCTAssertEqual(delMsg["attachment_ids"], .array([]))

        let editDeleted = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":19,\"method\":\"tools/call\",\"params\":{\"name\":\"client_edit_message\",\"arguments\":{\"scope\":\"channel\",\"channel_id\":\"secret\",\"message_id\":\(chMsgID),\"text\":\"nope\"}}}"
        )
        XCTAssertEqual(editDeleted?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)

        // Typing & mark_read.
        let typingResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":20,"method":"tools/call","params":{"name":"client_set_typing","arguments":{"scope":"direct","target_id":"bob","is_typing":true,"identity":"bob"}}}"#)
        XCTAssertEqual(typingResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["active_typers"], .array([.string("bob")]))

        let markDM = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":21,\"method\":\"tools/call\",\"params\":{\"name\":\"client_mark_read\",\"arguments\":{\"scope\":\"direct\",\"target_id\":\"bob\",\"last_read_message_id\":\"\(dmID)\"}}}"
        )
        XCTAssertEqual(markDM?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["unread_count"]?.intValue, 0)

        let markCh = await sendRPC(
            server,
            "{\"jsonrpc\":\"2.0\",\"id\":22,\"method\":\"tools/call\",\"params\":{\"name\":\"client_mark_read\",\"arguments\":{\"scope\":\"channel\",\"target_id\":\"secret\",\"last_read_message_id\":\"\(chMsgID)\"}}}"
        )
        XCTAssertEqual(markCh?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["unread_count"]?.intValue, 0)
        XCTAssertEqual(markCh?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["unread_mention_count"]?.intValue, 0)

        // Social relation & channel preference.
        let socialResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":23,"method":"tools/call","params":{"name":"client_set_social_relation","arguments":{"identity":"eve","is_friend":true,"is_ignored":true,"alias":"Eve","note":"muted note"}}}"#)
        let socialSC = try XCTUnwrap(socialResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(socialSC["is_ignored"]?.boolValue, true)
        XCTAssertTrue(session.ignoredIdentities.contains("eve"))
        let clearNote = await sendRPC(server, #"{"jsonrpc":"2.0","id":24,"method":"tools/call","params":{"name":"client_set_social_relation","arguments":{"identity":"eve","note":""}}}"#)
        XCTAssertNil(clearNote?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["note"])

        let badChanPref = await sendRPC(server, #"{"jsonrpc":"2.0","id":25,"method":"tools/call","params":{"name":"client_set_channel_preference","arguments":{"channel_id":"missing","pinned":true}}}"#)
        XCTAssertEqual(badChanPref?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)
        let okChanPref = await sendRPC(server, #"{"jsonrpc":"2.0","id":26,"method":"tools/call","params":{"name":"client_set_channel_preference","arguments":{"channel_id":"general","pinned":true,"hidden":false,"show_hidden_channels":true}}}"#)
        XCTAssertEqual(okChanPref?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["pinned_channel_ids"], .array([.string("general")]))
        XCTAssertEqual(okChanPref?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue?["show_hidden_channels"]?.boolValue, true)

        // Voice AI defaults, enum validation, duck_factor clamping.
        let voiceDefault = await sendRPC(server, #"{"jsonrpc":"2.0","id":27,"method":"tools/call","params":{"name":"client_get_voice_ai","arguments":{}}}"#)
        let vDef = try XCTUnwrap(voiceDefault?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(vDef["tier"]?.stringValue, "off")
        XCTAssertEqual(vDef["bvc_level"]?.stringValue, "off")
        XCTAssertEqual(vDef["aec_mode"]?.stringValue, "software_aec3")
        XCTAssertEqual(vDef["rnnoise_enabled"]?.boolValue, false)
        XCTAssertEqual(vDef["priority_ducking_enabled"]?.boolValue, false)
        XCTAssertEqual(vDef["duck_factor"], .double(0.35))
        XCTAssertEqual(vDef["tts_enabled"]?.boolValue, false)
        XCTAssertEqual(vDef["runtime_active"]?.boolValue, false)
        XCTAssertEqual(vDef["fallback_reason"], .null)

        let voiceBad = await sendRPC(server, #"{"jsonrpc":"2.0","id":28,"method":"tools/call","params":{"name":"client_set_voice_ai","arguments":{"tier":"bogus"}}}"#)
        XCTAssertEqual(voiceBad?.objectValue?["result"]?.objectValue?["isError"]?.boolValue, true)
        let voiceSet = await sendRPC(server, #"{"jsonrpc":"2.0","id":29,"method":"tools/call","params":{"name":"client_set_voice_ai","arguments":{"tier":"enhanced","bvc_level":"high","duck_factor":2.5,"tts_enabled":true}}}"#)
        let vSet = try XCTUnwrap(voiceSet?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(vSet["tier"]?.stringValue, "enhanced")
        let duckNumeric: Double? = {
            switch vSet["duck_factor"] {
            case let .double(d): return d
            case let .int(i): return Double(i)
            default: return nil
            }
        }()
        XCTAssertEqual(duckNumeric, 1.0)
        XCTAssertEqual(vSet["runtime_active"]?.boolValue, true)
        XCTAssertEqual(vSet["tts_enabled"]?.boolValue, true)

        // Loopback clamping (0.0..2.0) and output_muted mirrors deafened.
        _ = await sendRPC(server, #"{"jsonrpc":"2.0","id":30,"method":"tools/call","params":{"name":"client_set_audio_state","arguments":{"deafened":true}}}"#)
        let lbResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":31,"method":"tools/call","params":{"name":"client_set_loopback","arguments":{"mode":"local","gain":1.75}}}"#)
        let lbSC = try XCTUnwrap(lbResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(lbSC["mode"]?.stringValue, "local")
        XCTAssertEqual(lbSC["gain"], .double(1.75))
        XCTAssertEqual(lbSC["is_active"]?.boolValue, true)
        XCTAssertEqual(lbSC["output_muted"]?.boolValue, true)

        // Live Stage strictly drops any WHIP stream_key / ingest_url.
        let stageResp = await sendRPC(
            server,
            #"{"jsonrpc":"2.0","id":32,"method":"tools/call","params":{"name":"client_set_live_stage","arguments":{"layout_mode":"spotlight","focused_stream_id":"s1","simulate_stream":{"action":"upsert","id":"s1","participant_identity":"bob","source":"whip","title":"OBS Feed","status":"live","stream_key":"SECRET_WHIP_KEY_999","ingest_url":"rtmp://secret.example/live"}}}}"#
        )
        let stageText = stageResp?.prettyJSONString() ?? ""
        XCTAssertFalse(stageText.contains("SECRET_WHIP_KEY_999"))
        XCTAssertFalse(stageText.contains("rtmp://secret.example"))
        let stageSC = try XCTUnwrap(stageResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(stageSC["layout_mode"]?.stringValue, "spotlight")
        XCTAssertEqual(stageSC["stream_count"]?.intValue, 1)

        // Additive client_get_state fields.
        let stateResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":33,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}"#)
        let stateSC = try XCTUnwrap(stateResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(stateSC["dm_count"]?.intValue, 1)
        XCTAssertEqual(stateSC["total_unread_count"]?.intValue, 0)
        XCTAssertEqual(stateSC["total_unread_mention_count"]?.intValue, 0)
        XCTAssertEqual(stateSC["loopback_mode"]?.stringValue, "local")
        XCTAssertEqual(stateSC["stage_layout_mode"]?.stringValue, "spotlight")
        XCTAssertEqual(stateSC["voice_ai_tier"]?.stringValue, "enhanced")

        // Verify all 4 new resources readable and redacted.
        for uri in ["mumbo-client://direct-messages", "mumbo-client://social", "mumbo-client://voice-ai", "mumbo-client://live-stage"] {
            let rr = await sendRPC(server, "{\"jsonrpc\":\"2.0\",\"id\":34,\"method\":\"resources/read\",\"params\":{\"uri\":\"\(uri)\"}}")
            XCTAssertNil(rr?.objectValue?["error"])
            let text = rr?.prettyJSONString() ?? ""
            XCTAssertFalse(text.contains("SECRET_WHIP_KEY_999"))
            XCTAssertFalse(text.contains("rtmp://secret.example"))
            XCTAssertFalse(text.contains("jwt-ok-secret"))
        }

        // Strict redaction check on events & diagnosticsLogBuffer: zero message bodies, JWTs, or WHIP secrets.
        let eventsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":35,"method":"tools/call","params":{"name":"client_list_events","arguments":{"limit":256}}}"#)
        let eventsText = eventsResp?.prettyJSONString() ?? ""
        let logsResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":36,"method":"tools/call","params":{"name":"query_diagnostics_logs","arguments":{"limit":256}}}"#)
        let logsText = logsResp?.prettyJSONString() ?? ""
        for secret in [
            "jwt-cat", "jwt-locked", "jwt-ok-secret",
            secretChatBody, secretDMBody, editedBody,
            "SECRET_WHIP_KEY_999", "rtmp://secret.example"
        ] {
            XCTAssertFalse(eventsText.contains(secret), "Leaked into events: \(secret)")
            XCTAssertFalse(logsText.contains(secret), "Leaked into diagnosticsLogBuffer: \(secret)")
        }
    }

    @MainActor
    func testLiveStoreBindingSyncsPreferencesLiveStageAndVoiceAI() async throws {
        let suiteName = "mumbo.mcp.v2-live.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        prefs.voiceEnhancementTier = .studioAI
        prefs.voiceProcessingEnabled = true
        prefs.nonDuckingVoiceModeEnabled = true
        prefs.prioritySpeakerDuckingEnabled = true
        prefs.prioritySpeakerDuckFactor = 0.25
        prefs.ttsEnabled = true

        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            userDefaults: defaults,
            bookmarksStorageKey: "bookmarks",
            recentServersStorageKey: "recents",
            presencePollInterval: .seconds(60)
        )
        store.stageLayoutMode = .theatre
        store.bindPreferences(prefs)

        let controller = MumboSessionController(
            platform: "apple",
            apiClient: store.apiClient,
            transport: store.voiceTransport,
            channels: store.channels
        )
        controller.bind(to: store, preferences: prefs)
        let server = MumboClientMCPServer(session: controller)

        let voiceResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_get_voice_ai","arguments":{}}}"#)
        let voiceSC = try XCTUnwrap(voiceResp?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(voiceSC["tier"]?.stringValue, "enhanced")
        XCTAssertEqual(voiceSC["bvc_level"]?.stringValue, "low")
        XCTAssertEqual(voiceSC["aec_mode"]?.stringValue, "software_aec3")
        XCTAssertEqual(voiceSC["priority_ducking_enabled"]?.boolValue, true)
        XCTAssertEqual(voiceSC["duck_factor"], .double(0.25))
        XCTAssertEqual(voiceSC["tts_enabled"]?.boolValue, true)
        XCTAssertEqual(voiceSC["runtime_active"]?.boolValue, true)

        // Mutating preferences updates bound controller live.
        prefs.voiceEnhancementTier = .voiceIsolationProTSE
        prefs.ttsEnabled = false
        let voiceUpdated = await sendRPC(server, #"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_get_voice_ai","arguments":{}}}"#)
        let voiceUpSC = try XCTUnwrap(voiceUpdated?.objectValue?["result"]?.objectValue?["structuredContent"]?.objectValue)
        XCTAssertEqual(voiceUpSC["tier"]?.stringValue, "ultra")
        XCTAssertEqual(voiceUpSC["bvc_level"]?.stringValue, "high")
        XCTAssertEqual(voiceUpSC["tts_enabled"]?.boolValue, false)

        // Mutating Live Stage layout mode syncs live.
        let stageInit = await sendRPC(server, #"{"jsonrpc":"2.0","id":3,"method":"resources/read","params":{"uri":"mumbo-client://live-stage"}}"#)
        let stageInitText = try XCTUnwrap(stageInit?.objectValue?["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let stageInitObj = try JSONDecoder().decode(JSONValue.self, from: Data(stageInitText.utf8)).objectValue
        XCTAssertEqual(stageInitObj?["layout_mode"]?.stringValue, "spotlight")
        store.stageLayoutMode = .inline
        let stageInline = await sendRPC(server, #"{"jsonrpc":"2.0","id":4,"method":"resources/read","params":{"uri":"mumbo-client://live-stage"}}"#)
        let stageInlineText = try XCTUnwrap(stageInline?.objectValue?["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let stageInlineObj = try JSONDecoder().decode(JSONValue.self, from: Data(stageInlineText.utf8)).objectValue
        XCTAssertEqual(stageInlineObj?["layout_mode"]?.stringValue, "grid")

        // showHiddenChannels syncs live.
        prefs.showHiddenChannels = true
        let socialResp = await sendRPC(server, #"{"jsonrpc":"2.0","id":5,"method":"resources/read","params":{"uri":"mumbo-client://social"}}"#)
        let socialText = try XCTUnwrap(socialResp?.objectValue?["result"]?.objectValue?["contents"]?.arrayValue?.first?.objectValue?["text"]?.stringValue)
        let socialObj = try JSONDecoder().decode(JSONValue.self, from: Data(socialText.utf8)).objectValue
        XCTAssertEqual(socialObj?["show_hidden_channels"]?.boolValue, true)
    }
}
