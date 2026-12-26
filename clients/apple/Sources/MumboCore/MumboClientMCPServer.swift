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
                if let deafened = args["deafened"]?.boolValue {
                    try await session.setDeafened(deafened)
                }
                if let muted = args["muted"]?.boolValue {
                    try await session.setMuted(session.isDeafened ? true : muted)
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

        case "get_audio_health":
            toolResult = .json(session.audioHealthJSON())

        case "query_diagnostics_logs":
            let rawLevel = args["level"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var minLevel: MumboLogLevel?
            if !rawLevel.isEmpty {
                guard let parsedLevel = MumboLogLevel(parsing: rawLevel) else {
                    return wrapToolResult(.error("invalid level: expected one of verbose, debug, info, warning, error"))
                }
                minLevel = parsedLevel
            }
            let rawCategory = args["category"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var category: MumboLogCategory?
            if !rawCategory.isEmpty {
                guard let parsedCategory = MumboLogCategory(parsing: rawCategory) else {
                    return wrapToolResult(.error("invalid category: expected one of session, transport, audio, rack, network, ui, mcp, security"))
                }
                category = parsedCategory
            }
            let requested = args["limit"]?.intValue ?? 50
            let limit = max(1, min(requested, MumboSessionController.maxEventLogCapacity))
            let entries = session.diagnosticsLogBuffer.entries(
                minLevel: minLevel,
                category: category,
                limit: limit
            ).map(Self.redactDiagnosticsEntryForMCP)
            let encodedEntries = (try? JSONValue.fromEncodable(entries)) ?? .array([])
            toolResult = .json(.object([
                "count": .int(entries.count),
                "total_buffered": .int(session.diagnosticsLogBuffer.count),
                "filters": .object([
                    "level": minLevel.map { .string($0.label) } ?? .null,
                    "category": category.map { .string($0.rawValue) } ?? .null,
                    "limit": .int(limit)
                ]),
                "entries": encodedEntries
            ]))

        case "client_set_transmit_mode":
            guard let mode = args["transmit_mode"]?.stringValue?.trimmingCharacters(in: .whitespaces),
                  mode == "vad" || mode == "ptt"
            else {
                return wrapToolResult(.error("transmit_mode must be 'vad' or 'ptt'"))
            }
            session.setTransmitMode(mode, transmitting: args["transmitting"]?.boolValue)
            toolResult = .json(.object([
                "transmit_mode": .string(session.transmitMode),
                "is_transmitting": .bool(session.isTransmitting)
            ]))

        case "client_send_chat":
            guard let text = args["text"]?.stringValue?.trimmingCharacters(in: .whitespaces), !text.isEmpty else {
                return wrapToolResult(.error("text is required"))
            }
            let mode = args["transport_mode"]?.stringValue ?? "text_stream"
            guard mode == "text_stream" || mode == "legacy" else {
                return wrapToolResult(.error("transport_mode must be 'text_stream' or 'legacy'"))
            }
            let msg = session.sendChat(
                channelID: args["channel_id"]?.stringValue,
                text: text,
                sender: args["sender"]?.stringValue,
                transportMode: mode
            )
            toolResult = .json(.object(msg))

        case "client_list_chat":
            let filter = args["channel_id"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? ""
            let limit = max(1, min(args["limit"]?.intValue ?? 50, MumboSessionController.maxEventLogCapacity))
            let filtered = session.chatMessages.filter { filter.isEmpty || $0["channel_id"]?.stringValue == filter }
            let slice = Array(filtered.suffix(limit))
            toolResult = .json(.object([
                "count": .int(slice.count),
                "messages": .array(slice.map(JSONValue.object))
            ]))

        case "client_set_participant_audio":
            guard let pid = args["participant_id"]?.stringValue?.trimmingCharacters(in: .whitespaces), !pid.isEmpty else {
                return wrapToolResult(.error("participant_id is required"))
            }
            let vol: Double? = {
                if case let .double(d) = args["local_volume"] { return d }
                if case let .int(i) = args["local_volume"] { return Double(i) }
                return nil
            }()
            let updated = session.setParticipantAudio(
                participantID: pid,
                localMuted: args["local_muted"]?.boolValue,
                localVolume: vol
            )
            toolResult = .json(.object(updated))

        case "client_list_audio_devices":
            toolResult = .json(session.audioStateJSON())

        case "client_select_audio_device":
            guard let kind = args["kind"]?.stringValue,
                  let deviceID = args["device_id"]?.stringValue,
                  session.selectAudioDevice(kind: kind, deviceID: deviceID)
            else {
                return wrapToolResult(.error("invalid audio device kind or device_id"))
            }
            toolResult = .json(.object([
                "kind": .string(kind),
                "selected_device_id": .string(deviceID)
            ]))

        case "client_manage_bookmarks":
            let action = args["action"]?.stringValue ?? ""
            switch action {
            case "list":
                toolResult = .json(.object([
                    "count": .int(session.bookmarks.count),
                    "bookmarks": .array(session.bookmarks.map(JSONValue.object))
                ]))
            case "add":
                guard let baseURL = args["base_url"]?.stringValue, !baseURL.isEmpty,
                      let identity = args["identity"]?.stringValue, !identity.isEmpty
                else {
                    return wrapToolResult(.error("base_url and identity are required"))
                }
                let bm = session.addBookmark(
                    id: args["id"]?.stringValue,
                    name: args["name"]?.stringValue,
                    baseURL: baseURL,
                    identity: identity,
                    displayName: args["display_name"]?.stringValue
                )
                toolResult = .json(.object([
                    "bookmark": .object(bm),
                    "count": .int(session.bookmarks.count)
                ]))
            case "remove":
                guard let id = args["id"]?.stringValue, !id.isEmpty else {
                    return wrapToolResult(.error("id is required"))
                }
                let removed = session.removeBookmark(id: id)
                toolResult = .json(.object([
                    "removed": .bool(removed),
                    "id": .string(id),
                    "count": .int(session.bookmarks.count)
                ]))
            default:
                toolResult = .error("action must be 'list', 'add', or 'remove'")
            }

        case "client_simulate_rpc":
            let method = args["method"]?.stringValue?.trimmingCharacters(in: .whitespaces) ?? ""
            if method.hasPrefix("lk.rpc") {
                return wrapToolResult(.error("reserved lk.rpc prefix is forbidden"))
            }
            guard method.hasPrefix("mumbo.rpc."), method.count > "mumbo.rpc.".count else {
                return wrapToolResult(.error("method must start with 'mumbo.rpc.'"))
            }
            if let target = args["target_channel_id"]?.stringValue, !target.isEmpty {
                session.selectChannel(id: target)
            }
            session.recordEvent(
                type: "rpc_simulated",
                summary: method,
                data: ["method": .string(method)]
            )
            toolResult = .json(.object([
                "accepted": .bool(true),
                "method": .string(method),
                "selected_channel_id": session.selectedChannelID.map(JSONValue.string) ?? .null
            ]))

        case "client_get_audio_rack" where session.audioRackAdapter != nil:
            toolResult = .json(session.audioRackAdapter!.audioRackSnapshotJSON())

        case "client_configure_audio_rack" where session.audioRackAdapter != nil:
            do {
                let val = try session.audioRackAdapter!.configureAudioRack(args: args)
                toolResult = .json(val)
            } catch {
                toolResult = .error(error.localizedDescription)
            }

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
        case "mumbo-client://chat":
            return .success(
                JSONValue.object([
                    "count": .int(session.chatMessages.count),
                    "messages": .array(session.chatMessages.map(JSONValue.object))
                ]).prettyJSONString()
            )
        case "mumbo-client://audio":
            return .success(session.audioStateJSON().prettyJSONString())
        case "mumbo-client://audio-health":
            return .success(session.audioHealthJSON().prettyJSONString())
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
            ),
            MCPTool(
                name: "client_set_transmit_mode",
                description: "Set transmit mode ('vad' or 'ptt') and optional PTT transmitting state.",
                inputSchema: .object([
                    "type": .string("object"),
                    "required": .array([.string("transmit_mode")]),
                    "properties": .object([
                        "transmit_mode": .object(["type": .string("string"), "enum": .array([.string("vad"), .string("ptt")])]),
                        "transmitting": .object(["type": .string("boolean")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_send_chat",
                description: "Send a text chat message over mumbo.text.chat or legacy transport mode.",
                inputSchema: .object([
                    "type": .string("object"),
                    "required": .array([.string("text")]),
                    "properties": .object([
                        "channel_id": .object(["type": .string("string")]),
                        "text": .object(["type": .string("string")]),
                        "sender": .object(["type": .string("string")]),
                        "transport_mode": .object(["type": .string("string"), "enum": .array([.string("text_stream"), .string("legacy")])])
                    ])
                ])
            ),
            MCPTool(
                name: "client_list_chat",
                description: "List cached chat messages optionally filtered by channel_id and limit.",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "channel_id": .object(["type": .string("string")]),
                        "limit": .object(["type": .string("integer")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_set_participant_audio",
                description: "Configure local mute and/or local volume (clamped 0.0..2.0) for a participant.",
                inputSchema: .object([
                    "type": .string("object"),
                    "required": .array([.string("participant_id")]),
                    "properties": .object([
                        "participant_id": .object(["type": .string("string")]),
                        "local_muted": .object(["type": .string("boolean")]),
                        "local_volume": .object(["type": .string("number")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_list_audio_devices",
                description: "List available audio input/output devices and currently selected device IDs.",
                inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
            ),
            MCPTool(
                name: "client_select_audio_device",
                description: "Select active input or output audio device by device_id.",
                inputSchema: .object([
                    "type": .string("object"),
                    "required": .array([.string("kind"), .string("device_id")]),
                    "properties": .object([
                        "kind": .object(["type": .string("string"), "enum": .array([.string("input"), .string("output")])]),
                        "device_id": .object(["type": .string("string")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_manage_bookmarks",
                description: "List, add, or remove saved server bookmarks.",
                inputSchema: .object([
                    "type": .string("object"),
                    "required": .array([.string("action")]),
                    "properties": .object([
                        "action": .object(["type": .string("string"), "enum": .array([.string("list"), .string("add"), .string("remove")])]),
                        "id": .object(["type": .string("string")]),
                        "name": .object(["type": .string("string")]),
                        "base_url": .object(["type": .string("string")]),
                        "identity": .object(["type": .string("string")]),
                        "display_name": .object(["type": .string("string")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_simulate_rpc",
                description: "Simulate a participant RPC call (requires mumbo.rpc.* prefix; rejects reserved lk.rpc* prefix).",
                inputSchema: .object([
                    "type": .string("object"),
                    "required": .array([.string("method"), .string("payload")]),
                    "properties": .object([
                        "method": .object(["type": .string("string")]),
                        "payload": .object(["type": .string("string")]),
                        "source_identity": .object(["type": .string("string")]),
                        "target_channel_id": .object(["type": .string("string")])
                    ])
                ])
            ),
            MCPTool(
                name: "get_audio_health",
                description: "Read the client's strictly redacted audio health snapshot (5s watchdog stall state, recovery backoff status, bidirectional input/output callback latency histogram with P95/P99 microseconds, and per-phase join timing breakdown). Read-only, loopback/debug-only, and strictly redacted: never exposes raw IPs, JWTs, passwords, secrets, or audio samples.",
                inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
            ),
            MCPTool(
                name: "query_diagnostics_logs",
                description: "Query the client's bounded, strictly redacted structured diagnostics log ring buffer. Supports filtering by minimum level, category, and limit (clamped 1..256, default 50). Never exposes raw IPs, JWTs, passwords, secrets, Bearer tokens, or audio samples.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "level": .object([
                            "type": .string("string"),
                            "enum": .array([.string("verbose"), .string("debug"), .string("info"), .string("warning"), .string("error")])
                        ]),
                        "category": .object([
                            "type": .string("string"),
                            "enum": .array([
                                .string("session"), .string("transport"), .string("audio"), .string("rack"),
                                .string("network"), .string("ui"), .string("mcp"), .string("security")
                            ])
                        ]),
                        "limit": .object([
                            "type": .string("integer"),
                            "minimum": .int(1),
                            "maximum": .int(MumboSessionController.maxEventLogCapacity),
                            "default": .int(50)
                        ])
                    ])
                ])
            )
        ]

        if session.audioRackAdapter != nil {
            tools.append(MCPTool(
                name: "client_get_audio_rack",
                description: "Read Apple DAW audio plugin rack state (tracks, plugins, safe mode).",
                inputSchema: .object(["type": .string("object"), "additionalProperties": .bool(false), "properties": .object([:])])
            ))
            tools.append(MCPTool(
                name: "client_configure_audio_rack",
                description: "Configure Apple DAW audio plugin rack (safe mode, plugin bypass, stage gain).",
                inputSchema: .object([
                    "type": .string("object"),
                    "properties": .object([
                        "safe_mode": .object(["type": .string("boolean")]),
                        "track_key": .object(["type": .string("string")]),
                        "plugin_id": .object(["type": .string("string")]),
                        "bypassed": .object(["type": .string("boolean")]),
                        "stage_gain": .object(["type": .string("number")])
                    ])
                ])
            ))
        }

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
            ),
            MCPResource(uri: "mumbo-client://chat", name: "Client Chat Messages"),
            MCPResource(uri: "mumbo-client://audio", name: "Client Audio Devices & Mode"),
            MCPResource(
                uri: "mumbo-client://audio-health",
                name: "Client Audio Health",
                description: "Redacted 5s audio watchdog state, bidirectional P95/P99 callback latency histogram, and per-phase join timing breakdown without raw IPs, JWTs, passwords, secrets, or audio samples."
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

    private static let extraSensitiveKeys: Set<String> = [
        "pcm",
        "audio_samples",
        "samples",
        "raw_audio",
        "ip",
        "client_ip",
        "remote_ip",
        "candidate_ip",
        "turn_credential"
    ]

    private static let extraKVSecretRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?i)(?<![A-Za-z0-9_])(turn[_-]credential|audio[_-]samples|raw[_-]audio|pcm)(\s*=\s*)("[^"]*"|'[^']*'|\[[^\]]*\]|[^\s&,;"'<>\]\)]+)"#,
            options: []
        )
    }()

    private static let extraColonSecretRegex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?i)(?<![A-Za-z0-9_])(["']?(?:turn[_-]credential|audio[_-]samples|raw[_-]audio|pcm)["']?)(\s*:\s*)("[^"]*"|'[^']*'|\[[^\]]*\]|[^\s&,;"'<>\]\)]+)"#,
            options: []
        )
    }()

    private static let ipv4Regex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?<![\d.])(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?![\d.])"#,
            options: []
        )
    }()

    private static let ipv6Regex: NSRegularExpression = {
        try! NSRegularExpression(
            pattern: #"(?<![A-Za-z0-9:])(?:(?:(?:[0-9a-fA-F]{1,4}:){6}|::(?:[0-9a-fA-F]{1,4}:){0,5}|(?:[0-9a-fA-F]{1,4}:){1,4}:(?:[0-9a-fA-F]{1,4}:){0,4})(?:(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)\.){3}(?:25[0-5]|2[0-4]\d|1\d\d|[1-9]?\d)(?!\d)|(?:[0-9a-fA-F]{1,4}:){7}[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:){1,7}:|:(?::[0-9a-fA-F]{1,4}){1,7}|(?:[0-9a-fA-F]{1,4}:){1,6}:[0-9a-fA-F]{1,4}|(?:[0-9a-fA-F]{1,4}:){1,5}(?::[0-9a-fA-F]{1,4}){1,2}|(?:[0-9a-fA-F]{1,4}:){1,4}(?::[0-9a-fA-F]{1,4}){1,3}|(?:[0-9a-fA-F]{1,4}:){1,3}(?::[0-9a-fA-F]{1,4}){1,4}|(?:[0-9a-fA-F]{1,4}:){1,2}(?::[0-9a-fA-F]{1,4}){1,5}|[0-9a-fA-F]{1,4}:(?:(?::[0-9a-fA-F]{1,4}){1,6}))(?:%[A-Za-z0-9_.-]+)?(?![A-Za-z0-9:])"#,
            options: []
        )
    }()

    private static func replaceKVSecrets(in text: String, regex: NSRegularExpression) -> String {
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        let mutable = NSMutableString(string: text)
        for match in matches.reversed() {
            guard match.numberOfRanges >= 4 else { continue }
            let valueRange = match.range(at: 3)
            let rawValue = nsText.substring(with: valueRange)
            let replacement: String
            if rawValue.count >= 2, rawValue.hasPrefix("\""), rawValue.hasSuffix("\"") {
                replacement = "\"\(MumboLogRedactor.redactedValue)\""
            } else if rawValue.count >= 2, rawValue.hasPrefix("'"), rawValue.hasSuffix("'") {
                replacement = "'\(MumboLogRedactor.redactedValue)'"
            } else {
                replacement = MumboLogRedactor.redactedValue
            }
            mutable.replaceCharacters(in: valueRange, with: replacement)
        }
        return mutable as String
    }

    public static func redactDiagnosticsTextForMCP(_ text: String) -> String {
        guard !text.isEmpty else { return text }
        var out = MumboLogRedactor.redactMessage(text)
        out = replaceKVSecrets(in: out, regex: extraKVSecretRegex)
        out = replaceKVSecrets(in: out, regex: extraColonSecretRegex)
        // Run IPv6 (incl. IPv4-mapped ::ffff:x.x.x.x and %zone) before IPv4.
        out = ipv6Regex.stringByReplacingMatches(
            in: out,
            options: [],
            range: NSRange(location: 0, length: (out as NSString).length),
            withTemplate: "<redacted-ip>"
        )
        out = ipv4Regex.stringByReplacingMatches(
            in: out,
            options: [],
            range: NSRange(location: 0, length: (out as NSString).length),
            withTemplate: "<redacted-ip>"
        )
        return out
    }

    public static func redactDiagnosticsMetadataForMCP(_ metadata: [String: String]) -> [String: String] {
        guard !metadata.isEmpty else { return [:] }
        var safeMeta: [String: String] = [:]
        safeMeta.reserveCapacity(metadata.count)
        for (key, value) in metadata {
            let norm = key.trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
                .replacingOccurrences(of: "-", with: "_")
            if MumboLogRedactor.isSensitiveKey(key) || extraSensitiveKeys.contains(norm) {
                safeMeta[key] = MumboLogRedactor.redactedValue
            } else {
                safeMeta[key] = redactDiagnosticsTextForMCP(value)
            }
        }
        return safeMeta
    }

    private static func redactDiagnosticsEntryForMCP(_ entry: MumboLogEntry) -> MumboLogEntry {
        MumboLogEntry(
            sequenceID: entry.sequenceID,
            timestampISO8601: entry.timestampISO8601,
            level: entry.level,
            category: entry.category,
            message: redactDiagnosticsTextForMCP(entry.message),
            metadata: redactDiagnosticsMetadataForMCP(entry.metadata)
        )
    }
}
