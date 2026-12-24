import Foundation

/// Native Swift MCP (`2025-03-26`) server exposing the canonical Mumbo client
/// debug bridge for macOS/iOS development and offline AI-agent verification.
@MainActor
public final class MumboClientMCPServer {
    public let session: MumboSessionController
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    public init(session: MumboSessionController) {
        self.session = session
    }

    /// Processes a single JSON-RPC 2.0 request, notification, or batch JSON payload.
    /// Returns `nil` when the input contains only notifications.
    public func handleJSON(_ data: Data) async -> Data? {
        guard let parsed = try? decoder.decode(JSONValue.self, from: data) else {
            return encodeResponse(
                MCPResponse(
                    id: .null,
                    error: MCPError(code: MCPConstants.parseErrorCode, message: "invalid JSON payload")
                )
            )
        }

        if case let .array(batch) = parsed {
            guard !batch.isEmpty else {
                return encodeResponse(
                    MCPResponse(
                        id: .null,
                        error: MCPError(code: MCPConstants.invalidRequestCode, message: "empty JSON-RPC batch")
                    )
                )
            }
            var responses: [MCPResponse] = []
            for item in batch {
                if let resp = await handleValue(item) {
                    responses.append(resp)
                }
            }
            guard !responses.isEmpty else { return nil }
            return try? encoder.encode(responses)
        }

        guard let response = await handleValue(parsed) else {
            return nil
        }
        return encodeResponse(response)
    }

    private func handleValue(_ value: JSONValue) async -> MCPResponse? {
        guard let obj = value.objectValue else {
            return MCPResponse(
                id: .null,
                error: MCPError(code: MCPConstants.invalidRequestCode, message: "JSON-RPC request must be an object")
            )
        }

        let explicitID = obj["id"]
        let isNotification = explicitID == nil
        let replyID = explicitID ?? .null

        let jsonrpc = obj["jsonrpc"]?.stringValue ?? ""
        let method = obj["method"]?.stringValue ?? ""
        guard jsonrpc == MCPConstants.jsonRPCVersion, !method.isEmpty else {
            if isNotification { return nil }
            return MCPResponse(
                id: replyID,
                error: MCPError(code: MCPConstants.invalidRequestCode, message: "invalid JSON-RPC 2.0 request")
            )
        }

        if method.hasPrefix("notifications/") || isNotification {
            return nil
        }

        let params = obj["params"]?.objectValue ?? [:]
        switch await dispatch(method: method, params: params) {
        case let .success(result):
            return MCPResponse(id: replyID, result: result)
        case let .failure(err):
            return MCPResponse(id: replyID, error: err)
        }
    }

    private enum DispatchResult {
        case success(JSONValue)
        case failure(MCPError)
    }

    private func dispatch(method: String, params: [String: JSONValue]) async -> DispatchResult {
        switch method {
        case "initialize":
            return .success(.object([
                "protocolVersion": .string(MCPConstants.protocolVersion),
                "capabilities": .object([
                    "tools": .object([:]),
                    "resources": .object([:]),
                    "prompts": .object([:])
                ]),
                "serverInfo": .object([
                    "name": .string("mumbo-apple-mcp"),
                    "version": .string("0.1.0")
                ]),
                "instructions": .string("Use these tools to inspect and debug the Mumbo Apple client session, channel tree, mock participants, audio state, and events.")
            ]))

        case "ping":
            return .success(.object([:]))

        case "tools/list":
            let defs = toolDefinitions()
            guard let encoded = try? JSONValue.fromEncodable(defs) else {
                return .failure(MCPError(code: MCPConstants.internalErrorCode, message: "failed to encode tools"))
            }
            return .success(.object(["tools": encoded]))

        case "tools/call":
            guard let name = params["name"]?.stringValue else {
                return .failure(MCPError(code: MCPConstants.invalidParamsCode, message: "tools/call requires 'name'"))
            }
            let args = params["arguments"]?.objectValue ?? [:]
            return await callTool(name: name, args: args)

        case "resources/list":
            let defs = resourceDefinitions()
            guard let encoded = try? JSONValue.fromEncodable(defs) else {
                return .failure(MCPError(code: MCPConstants.internalErrorCode, message: "failed to encode resources"))
            }
            return .success(.object(["resources": encoded]))

        case "resources/read":
            guard let uri = params["uri"]?.stringValue else {
                return .failure(MCPError(code: MCPConstants.invalidParamsCode, message: "resources/read requires 'uri'"))
            }
            switch readResource(uri: uri) {
            case let .success(text):
                return .success(.object([
                    "contents": .array([
                        .object([
                            "uri": .string(uri),
                            "mimeType": .string("application/json"),
                            "text": .string(text)
                        ])
                    ])
                ]))
            case let .failure(err):
                return .failure(err)
            }

        case "prompts/list":
            let defs = promptDefinitions()
            guard let encoded = try? JSONValue.fromEncodable(defs) else {
                return .failure(MCPError(code: MCPConstants.internalErrorCode, message: "failed to encode prompts"))
            }
            return .success(.object(["prompts": encoded]))

        case "prompts/get":
            guard let name = params["name"]?.stringValue else {
                return .failure(MCPError(code: MCPConstants.invalidParamsCode, message: "prompts/get requires 'name'"))
            }
            let args = params["arguments"]?.objectValue ?? [:]
            return getPrompt(name: name, args: args)

        default:
            return .failure(MCPError(code: MCPConstants.methodNotFoundCode, message: "method not found: \(method)"))
        }
    }

    private func callTool(name: String, args: [String: JSONValue]) async -> DispatchResult {
        let toolResult: MCPToolResult

        switch name {
        case "client_get_state":
            toolResult = .json(session.stateSnapshotJSON())

        case "client_get_channel_tree":
            let nodes = MumboChannelNode.buildTree(from: session.channels)
            toolResult = .json(.object([
                "channel_count": .int(session.channels.count),
                "tree": encodeChannelNodes(nodes)
            ]))

        case "client_select_channel":
            guard let channelID = args["channel_id"]?.stringValue?.trimmingCharacters(in: .whitespaces),
                  !channelID.isEmpty
            else {
                return wrapToolResult(.error("channel_id is required"))
            }
            guard session.selectChannel(id: channelID) else {
                return wrapToolResult(.error("unknown channel_id: \(channelID)"))
            }
            toolResult = .json(.object(["selected_channel_id": .string(channelID)]))

        case "client_connect":
            guard let channelID = args["channel_id"]?.stringValue, !channelID.isEmpty,
                  let roomName = args["room_name"]?.stringValue, !roomName.isEmpty,
                  let url = args["url"]?.stringValue, !url.isEmpty,
                  let token = args["token"]?.stringValue, !token.isEmpty,
                  let identity = args["identity"]?.stringValue, !identity.isEmpty
            else {
                return wrapToolResult(.error("channel_id, room_name, url, token, and identity are required"))
            }
            let displayName = args["display_name"]?.stringValue ?? identity
            let join = JoinTokenResponse(
                url: url,
                token: token,
                channelID: channelID,
                roomName: roomName,
                identity: identity,
                displayName: displayName.isEmpty ? identity : displayName,
                expiresAt: ISO8601DateFormatter().string(from: Date().addingTimeInterval(3600))
            )
            do {
                try await session.connect(using: join)
                toolResult = .json(session.stateSnapshotJSON())
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_disconnect":
            await session.disconnect()
            toolResult = .json(session.stateSnapshotJSON())

        case "client_set_audio_state":
            do {
                if let muted = args["muted"]?.boolValue {
                    try await session.setMuted(muted)
                }
                if let deafened = args["deafened"]?.boolValue {
                    try await session.setDeafened(deafened)
                }
                toolResult = .json(.object([
                    "is_muted": .bool(session.isMuted),
                    "is_deafened": .bool(session.isDeafened)
                ]))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_list_participants":
            let filter = args["channel_id"]?.stringValue
            let filtered = session.participants.filter { p in
                guard let filter, !filter.isEmpty else { return true }
                return p.channelID == filter
            }
            let encoded = (try? JSONValue.fromEncodable(filtered)) ?? .array([])
            toolResult = .json(.object([
                "count": .int(filtered.count),
                "participants": encoded
            ]))

        case "client_list_events":
            let requested = args["limit"]?.intValue ?? 50
            let limit = max(1, min(requested, MumboSessionController.maxEventLogCapacity))
            let tail = Array(session.eventLog.suffix(limit))
            let encoded = (try? JSONValue.fromEncodable(tail)) ?? .array([])
            toolResult = .json(.object([
                "count": .int(tail.count),
                "events": encoded
            ]))

        case "client_sync_channels":
            guard let rawChannels = args["channels"]?.arrayValue else {
                return wrapToolResult(.error("channels array is required"))
            }
            var parsed: [MumboChannel] = []
            for item in rawChannels {
                guard let obj = item.objectValue,
                      let id = obj["id"]?.stringValue,
                      let name = obj["name"]?.stringValue,
                      let roomName = obj["room_name"]?.stringValue
                else {
                    return wrapToolResult(.error("each channel requires id, name, and room_name"))
                }
                let parentID: String? = {
                    guard let val = obj["parent_id"], val != .null else { return nil }
                    return val.stringValue
                }()
                parsed.append(
                    MumboChannel(
                        id: id,
                        parentID: parentID,
                        name: name,
                        description: obj["description"]?.stringValue ?? "",
                        position: obj["position"]?.intValue ?? 0,
                        maxUsers: obj["max_users"]?.intValue ?? 0,
                        roomName: roomName,
                        createdAt: obj["created_at"]?.stringValue ?? ""
                    )
                )
            }
            session.syncChannels(parsed)
            let tree = MumboChannelNode.buildTree(from: parsed)
            toolResult = .json(.object([
                "synced": .bool(true),
                "channel_count": .int(parsed.count),
                "tree": encodeChannelNodes(tree)
            ]))

        case "client_simulate_participant":
            guard let action = args["action"]?.stringValue,
                  let id = args["id"]?.stringValue, !id.isEmpty
            else {
                return wrapToolResult(.error("action and id are required"))
            }
            switch action {
            case "remove":
                let removed = session.removeParticipant(id: id)
                toolResult = .json(.object([
                    "action": .string("remove"),
                    "id": .string(id),
                    "removed": .bool(removed),
                    "participant_count": .int(session.participants.count)
                ]))
            case "upsert":
                let displayName = args["display_name"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? id
                let channelID = args["channel_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 }
                    ?? session.selectedChannelID
                    ?? "root"
                let isDeafened = args["is_deafened"]?.boolValue ?? false
                let isMuted = (args["is_muted"]?.boolValue ?? false) || isDeafened
                let talking: MumboTalkingState = args["talking_state"]?.stringValue == "talking" ? .talking : .passive
                let participant = MumboParticipant(
                    id: id,
                    displayName: displayName,
                    channelID: channelID,
                    isMuted: isMuted,
                    isDeafened: isDeafened,
                    talkingState: talking
                )
                session.upsertParticipant(participant)
                let encoded = (try? JSONValue.fromEncodable(participant)) ?? .null
                toolResult = .json(.object([
                    "action": .string("upsert"),
                    "participant": encoded,
                    "participant_count": .int(session.participants.count)
                ]))
            default:
                toolResult = .error("action must be 'upsert' or 'remove'")
            }

        case "get_media_qos":
            let qos = await session.fetchMediaQoS()
            let qosJSON: JSONValue = qos.flatMap { try? JSONValue.fromEncodable($0) } ?? .null
            toolResult = .json(.object([
                "available": .bool(qos != nil),
                "connection_state": session.connectionStateJSON(),
                "qos": qosJSON
            ]))

        case "client_refresh_from_server" where session.apiClient != nil:
            do {
                try await session.refreshFromServer()
                toolResult = .json(session.stateSnapshotJSON())
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_join_channel" where session.apiClient != nil:
            guard let channelID = args["channel_id"]?.stringValue, !channelID.isEmpty,
                  let identity = args["identity"]?.stringValue, !identity.isEmpty
            else {
                return wrapToolResult(.error("channel_id and identity are required"))
            }
            let displayName = args["display_name"]?.stringValue ?? ""
            let metadata = args["metadata"]?.stringValue ?? ""
            do {
                let join = try await session.joinChannel(
                    id: channelID,
                    identity: identity,
                    displayName: displayName,
                    metadata: metadata
                )
                toolResult = .json(.object([
                    "connected": .bool(true),
                    "channel_id": .string(join.channelID),
                    "room_name": .string(join.roomName),
                    "identity": .string(join.identity),
                    "url": .string(join.url)
                ]))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        default:
            return .failure(MCPError(code: MCPConstants.methodNotFoundCode, message: "unknown tool: \(name)"))
        }

        return wrapToolResult(toolResult)
    }

    private func wrapToolResult(_ result: MCPToolResult) -> DispatchResult {
        guard let encoded = try? JSONValue.fromEncodable(result) else {
            return .failure(MCPError(code: MCPConstants.internalErrorCode, message: "failed to encode tool result"))
        }
        return .success(encoded)
    }

    private enum ResourceResult {
        case success(String)
        case failure(MCPError)
    }

    private func readResource(uri: String) -> ResourceResult {
        switch uri {
        case "mumbo-client://state":
            return .success(session.stateSnapshotJSON().prettyJSONString())
        case "mumbo-client://channels":
            let channelsJSON = (try? JSONValue.fromEncodable(session.channels)) ?? .array([])
            let treeJSON = encodeChannelNodes(MumboChannelNode.buildTree(from: session.channels))
            return .success(
                JSONValue.object([
                    "channels": channelsJSON,
                    "tree": treeJSON
                ]).prettyJSONString()
            )
        case "mumbo-client://participants":
            let items = (try? JSONValue.fromEncodable(session.participants)) ?? .array([])
            return .success(
                JSONValue.object([
                    "count": .int(session.participants.count),
                    "participants": items
                ]).prettyJSONString()
            )
        case "mumbo-client://events":
            let items = (try? JSONValue.fromEncodable(session.eventLog)) ?? .array([])
            return .success(
                JSONValue.object([
                    "count": .int(session.eventLog.count),
                    "events": items
                ]).prettyJSONString()
            )
        case "mumbo-client://media-qos":
            let qos = session.currentMediaQoS
            let qosJSON: JSONValue = qos.flatMap { try? JSONValue.fromEncodable($0) } ?? .null
            return .success(
                JSONValue.object([
                    "available": .bool(qos != nil),
                    "connection_state": session.connectionStateJSON(),
                    "qos": qosJSON
                ]).prettyJSONString()
            )
        default:
            return .failure(MCPError(code: MCPConstants.invalidParamsCode, message: "unknown resource: \(uri)"))
        }
    }

    private func getPrompt(name: String, args: [String: JSONValue]) -> DispatchResult {
        switch name {
        case "diagnose_client_session":
            return .success(.object([
                "description": .string("Diagnose the current Mumbo Apple client session."),
                "messages": .array([
                    .object([
                        "role": .string("user"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string("Call client_get_state, client_list_participants, and client_list_events. Summarize connection health, mute/deafen state, active channel, and any unexpected transitions.")
                        ])
                    ])
                ])
            ]))
        case "verify_channel_tree_ui":
            let channelID = args["channel_id"]?.stringValue.flatMap { $0.isEmpty ? nil : $0 } ?? "root"
            return .success(.object([
                "description": .string("Verify channel tree hierarchy and participant UI offline."),
                "messages": .array([
                    .object([
                        "role": .string("user"),
                        "content": .object([
                            "type": .string("text"),
                            "text": .string("Call client_get_channel_tree, client_select_channel(channel_id=\"\(channelID)\"), client_simulate_participant to add a talking mock user in \"\(channelID)\", and verify client_list_participants reflects the update cleanly.")
                        ])
                    ])
                ])
            ]))
        default:
            return .failure(MCPError(code: MCPConstants.invalidParamsCode, message: "unknown prompt: \(name)"))
        }
    }

    private func encodeChannelNodes(_ nodes: [MumboChannelNode]) -> JSONValue {
        .array(nodes.map { node in
            let ch = (try? JSONValue.fromEncodable(node.channel)) ?? .null
            return .object([
                "channel": ch,
                "children": encodeChannelNodes(node.children)
            ])
        })
    }

    private func toolDefinitions() -> [MCPTool] {
        var tools: [MCPTool] = [
            MCPTool(
                name: "client_get_state",
                description: "Return a snapshot of platform, server URL, connection state, selected channel, identity, mute/deafen flags, and counts.",
                inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
            ),
            MCPTool(
                name: "client_get_channel_tree",
                description: "Return the hierarchical channel tree built from the client's cached channels.",
                inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
            ),
            MCPTool(
                name: "client_select_channel",
                description: "Select a channel in the client state by channel_id. Returns isError=true when channels are synced and do not contain channel_id; when zero channels are synced, any non-empty channel_id is accepted.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("channel_id")]),
                    "properties": .object(["channel_id": .object(["type": .string("string"), "minLength": .int(1)])])
                ])
            ),
            MCPTool(
                name: "client_connect",
                description: "Connect the client's voice transport using explicit join token parameters.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("channel_id"), .string("room_name"), .string("url"), .string("token"), .string("identity")]),
                    "properties": .object([
                        "channel_id": .object(["type": .string("string"), "minLength": .int(1)]),
                        "room_name": .object(["type": .string("string"), "minLength": .int(1)]),
                        "url": .object(["type": .string("string"), "minLength": .int(1)]),
                        "token": .object(["type": .string("string"), "minLength": .int(1)]),
                        "identity": .object(["type": .string("string"), "minLength": .int(1)]),
                        "display_name": .object(["type": .string("string")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_disconnect",
                description: "Disconnect the client's active voice transport session.",
                inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
            ),
            MCPTool(
                name: "client_set_audio_state",
                description: "Update mute and/or deafen state (enforcing deafened=true implies muted=true).",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "muted": .object(["type": .string("boolean")]),
                        "deafened": .object(["type": .string("boolean")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_list_participants",
                description: "List participants currently tracked by the client, optionally filtered by channel_id.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object(["channel_id": .object(["type": .string("string")])])
                ])
            ),
            MCPTool(
                name: "client_list_events",
                description: "Read recent client debug events.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "limit": .object([
                            "type": .string("integer"),
                            "minimum": .int(1),
                            "maximum": .int(MumboSessionController.maxEventLogCapacity),
                            "default": .int(50)
                        ])
                    ])
                ])
            ),
            MCPTool(
                name: "client_sync_channels",
                description: "Replace the client's cached channel list for offline UI and tree debugging.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("channels")]),
                    "properties": .object([
                        "channels": .object([
                            "type": .string("array"),
                            "items": .object([
                                "type": .string("object"),
                                "required": .array([.string("id"), .string("name"), .string("room_name")]),
                                "properties": .object([
                                    "id": .object(["type": .string("string")]),
                                    "parent_id": .object(["type": .array([.string("string"), .string("null")])]),
                                    "name": .object(["type": .string("string")]),
                                    "description": .object(["type": .string("string")]),
                                    "position": .object(["type": .string("integer")]),
                                    "max_users": .object(["type": .string("integer")]),
                                    "room_name": .object(["type": .string("string")]),
                                    "created_at": .object(["type": .string("string")])
                                ])
                            ])
                        ])
                    ])
                ])
            ),
            MCPTool(
                name: "client_simulate_participant",
                description: "Upsert or remove a mock participant for offline UI, speaking indicator, and presence debugging.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("action"), .string("id")]),
                    "properties": .object([
                        "action": .object(["type": .string("string"), "enum": .array([.string("upsert"), .string("remove")])]),
                        "id": .object(["type": .string("string"), "minLength": .int(1)]),
                        "display_name": .object(["type": .string("string")]),
                        "channel_id": .object(["type": .string("string")]),
                        "is_muted": .object(["type": .string("boolean")]),
                        "is_deafened": .object(["type": .string("boolean")]),
                        "talking_state": .object(["type": .string("string"), "enum": .array([.string("passive"), .string("talking")])])
                    ])
                ])
            ),
            MCPTool(
                name: "get_media_qos",
                description: "Read the client's standardized MediaQoSSnapshot (connection quality, RTT, jitter, packet loss ratio, bitrate, audio codec, transport type, ICE state, updated_at). Read-only, loopback/debug-only, and strictly redacted: never exposes candidate IPs, TURN credentials, or room JWTs.",
                inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
            )
        ]

        if session.apiClient != nil {
            tools.append(MCPTool(
                name: "client_refresh_from_server",
                description: "Fetch server metadata and channels from the attached MumboAPIClient.",
                inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
            ))
            tools.append(MCPTool(
                name: "client_join_channel",
                description: "Request a LiveKit join token from MumboAPIClient and connect VoiceTransport.",
                inputSchema: .object([
                    "type": .string("object"),
                    "required": .array([.string("channel_id"), .string("identity")]),
                    "properties": .object([
                        "channel_id": .object(["type": .string("string")]),
                        "identity": .object(["type": .string("string")]),
                        "display_name": .object(["type": .string("string")]),
                        "metadata": .object(["type": .string("string")])
                    ])
                ])
            ))
        }

        return tools
    }

    private func resourceDefinitions() -> [MCPResource] {
        [
            MCPResource(uri: "mumbo-client://state", name: "Client Session State"),
            MCPResource(uri: "mumbo-client://channels", name: "Client Channel Tree"),
            MCPResource(uri: "mumbo-client://participants", name: "Client Participants"),
            MCPResource(uri: "mumbo-client://events", name: "Client Debug Events"),
            MCPResource(
                uri: "mumbo-client://media-qos",
                name: "Client Media QoS",
                description: "Aggregated client media QoS snapshot without candidate IPs, TURN credentials, or room JWTs."
            )
        ]
    }

    private func promptDefinitions() -> [MCPPrompt] {
        [
            MCPPrompt(
                name: "diagnose_client_session",
                description: "Inspect client connection state, audio mute/deafen state, participants, and recent events."
            ),
            MCPPrompt(
                name: "verify_channel_tree_ui",
                description: "Validate channel tree hierarchy, sorting, and mock participant rendering offline.",
                arguments: [
                    MCPPromptArgument(name: "channel_id", description: "Optional channel ID to focus on.", required: false)
                ]
            )
        ]
    }

    private func encodeResponse(_ response: MCPResponse) -> Data? {
        try? encoder.encode(response)
    }
}
