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
            if let targetChannel = session.channels.first(where: { $0.id == channelID }),
               !targetChannel.isEnterable {
                return wrapToolResult(.error("channel is not enterable"))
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
                let hasPassword = obj["has_password"]?.boolValue
                let myPermissions: EffectivePermissions? = {
                    guard let permObj = obj["my_permissions"]?.objectValue else { return nil }
                    return EffectivePermissions(
                        traverse: permObj["traverse"]?.boolValue ?? true,
                        enter: permObj["enter"]?.boolValue ?? true,
                        speak: permObj["speak"]?.boolValue ?? true,
                        textMessage: permObj["text_message"]?.boolValue ?? true,
                        screenShare: permObj["screen_share"]?.boolValue ?? false,
                        screenShareAudio: permObj["screen_share_audio"]?.boolValue ?? false,
                        camera: permObj["camera"]?.boolValue ?? false,
                        writeACL: permObj["write_acl"]?.boolValue ?? false,
                        move: permObj["move"]?.boolValue ?? false,
                        manageMessages: permObj["manage_messages"]?.boolValue ?? false,
                        createInvite: permObj["create_invite"]?.boolValue ?? false
                    )
                }()
                parsed.append(
                    MumboChannel(
                        id: id,
                        parentID: parentID,
                        name: name,
                        description: obj["description"]?.stringValue ?? "",
                        position: obj["position"]?.intValue ?? 0,
                        maxUsers: obj["max_users"]?.intValue ?? 0,
                        hasPassword: hasPassword,
                        roomName: roomName,
                        createdAt: obj["created_at"]?.stringValue ?? "",
                        myPermissions: myPermissions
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
            let attachmentIDs = Self.stringArrayArg(args["attachment_ids"])
            let mentionIdentities = Self.stringArrayArg(args["mention_identities"])
            let msg = session.sendChat(
                channelID: args["channel_id"]?.stringValue,
                text: text,
                sender: args["sender"]?.stringValue,
                transportMode: mode,
                replyToID: args["reply_to_id"]?.stringValue,
                attachmentIDs: attachmentIDs,
                mentionAll: args["mention_all"]?.boolValue ?? false,
                mentionIdentities: mentionIdentities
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

        case "client_send_dm":
            guard let peerIdentity = args["peer_identity"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !peerIdentity.isEmpty,
                  let text = args["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty
            else {
                return wrapToolResult(.error("peer_identity and text are required"))
            }
            toolResult = .json(session.sendDirectMessage(
                peerIdentity: peerIdentity,
                text: text,
                sender: args["sender"]?.stringValue,
                replyToID: args["reply_to_id"]?.stringValue,
                attachmentIDs: Self.stringArrayArg(args["attachment_ids"])
            ))

        case "client_list_dms":
            let limit = max(1, min(args["limit"]?.intValue ?? 50, 200))
            toolResult = .json(session.listDirectMessages(
                peerIdentity: args["peer_identity"]?.stringValue,
                limit: limit
            ))

        case "client_edit_message":
            guard let scope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let messageID = Self.messageIDArg(args["message_id"]),
                  let text = args["text"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !text.isEmpty
            else {
                return wrapToolResult(.error("scope, message_id, and non-empty text are required"))
            }
            do {
                toolResult = .json(try session.editMessage(
                    scope: scope,
                    messageID: messageID,
                    text: text,
                    channelID: args["channel_id"]?.stringValue,
                    peerIdentity: args["peer_identity"]?.stringValue
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_delete_message":
            guard let scope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let messageID = Self.messageIDArg(args["message_id"])
            else {
                return wrapToolResult(.error("scope and message_id are required"))
            }
            do {
                toolResult = .json(try session.deleteMessage(
                    scope: scope,
                    messageID: messageID,
                    channelID: args["channel_id"]?.stringValue,
                    peerIdentity: args["peer_identity"]?.stringValue
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_toggle_reaction":
            guard let scope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let messageID = Self.messageIDArg(args["message_id"]),
                  let emoji = args["emoji"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !emoji.isEmpty,
                  let action = args["action"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            else {
                return wrapToolResult(.error("scope, message_id, emoji, and action are required"))
            }
            do {
                toolResult = .json(try session.toggleReaction(
                    scope: scope,
                    messageID: messageID,
                    emoji: emoji,
                    action: action,
                    actor: args["actor"]?.stringValue,
                    channelID: args["channel_id"]?.stringValue,
                    peerIdentity: args["peer_identity"]?.stringValue
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_set_typing":
            guard let scope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let targetID = args["target_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !targetID.isEmpty,
                  let isTyping = args["is_typing"]?.boolValue
            else {
                return wrapToolResult(.error("scope, target_id, and is_typing are required"))
            }
            do {
                toolResult = .json(try session.setTyping(
                    scope: scope,
                    targetID: targetID,
                    isTyping: isTyping,
                    identity: args["identity"]?.stringValue
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_mark_read":
            guard let scope = args["scope"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  let targetID = args["target_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !targetID.isEmpty,
                  let lastReadID = Self.messageIDArg(args["last_read_message_id"])
            else {
                return wrapToolResult(.error("scope, target_id, and last_read_message_id are required"))
            }
            do {
                toolResult = .json(try session.markRead(
                    scope: scope,
                    targetID: targetID,
                    lastReadMessageID: lastReadID
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_set_social_relation":
            guard let targetIdentity = args["identity"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !targetIdentity.isEmpty
            else {
                return wrapToolResult(.error("identity is required"))
            }
            let hasAlias = args.keys.contains("alias")
            let aliasVal: String?
            if hasAlias {
                if let raw = args["alias"], raw != .null {
                    guard let s = raw.stringValue else {
                        return wrapToolResult(.error("alias must be a string or null"))
                    }
                    aliasVal = s
                } else {
                    aliasVal = nil
                }
            } else {
                aliasVal = nil
            }
            let hasNote = args.keys.contains("note")
            let noteVal: String?
            if hasNote {
                if let raw = args["note"], raw != .null {
                    guard let s = raw.stringValue else {
                        return wrapToolResult(.error("note must be a string or null"))
                    }
                    noteVal = s
                } else {
                    noteVal = nil
                }
            } else {
                noteVal = nil
            }
            toolResult = .json(session.setSocialRelation(
                identity: targetIdentity,
                isFriend: args["is_friend"]?.boolValue,
                isIgnored: args["is_ignored"]?.boolValue,
                updateAlias: hasAlias,
                alias: aliasVal,
                updateNote: hasNote,
                note: noteVal
            ))

        case "client_set_channel_preference":
            do {
                toolResult = .json(try session.setChannelPreference(
                    channelID: args["channel_id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                    pinned: args["pinned"]?.boolValue,
                    hidden: args["hidden"]?.boolValue,
                    showHiddenChannels: args["show_hidden_channels"]?.boolValue
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_get_voice_ai":
            toolResult = .json(session.voiceAIJSON())

        case "client_set_voice_ai":
            do {
                let duckFactor = Self.doubleArg(args["duck_factor"])
                toolResult = .json(try session.setVoiceAI(
                    tier: args["tier"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                    bvcLevel: args["bvc_level"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                    aecMode: args["aec_mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                    rnnoiseEnabled: args["rnnoise_enabled"]?.boolValue,
                    priorityDuckingEnabled: args["priority_ducking_enabled"]?.boolValue,
                    duckFactor: duckFactor,
                    ttsEnabled: args["tts_enabled"]?.boolValue
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_set_loopback":
            guard let mode = args["mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !mode.isEmpty
            else {
                return wrapToolResult(.error("mode is required"))
            }
            do {
                toolResult = .json(try session.setLoopback(
                    mode: mode,
                    gain: Self.doubleArg(args["gain"])
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_set_live_stage":
            let hasFocused = args.keys.contains("focused_stream_id")
            let focusedVal: String?
            if hasFocused {
                if let raw = args["focused_stream_id"], raw != .null {
                    guard let s = raw.stringValue else {
                        return wrapToolResult(.error("focused_stream_id must be a string or null"))
                    }
                    focusedVal = s
                } else {
                    focusedVal = nil
                }
            } else {
                focusedVal = nil
            }
            var simStream: [String: JSONValue]?
            if let rawSim = args["simulate_stream"], rawSim != .null {
                guard let obj = rawSim.objectValue else {
                    return wrapToolResult(.error("simulate_stream must be an object"))
                }
                simStream = obj
            }
            do {
                toolResult = .json(try session.setLiveStage(
                    layoutMode: args["layout_mode"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                    updateFocusedStreamID: hasFocused,
                    focusedStreamID: focusedVal,
                    simulateStream: simStream
                ))
            } catch {
                toolResult = .error(error.localizedDescription)
            }

        case "client_get_unread_summary":
            toolResult = .json(session.unreadSummaryJSON())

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
        case "mumbo-client://direct-messages":
            return .success(session.directMessagesResourceJSON().prettyJSONString())
        case "mumbo-client://social":
            return .success(session.socialResourceJSON().prettyJSONString())
        case "mumbo-client://voice-ai":
            return .success(session.voiceAIResourceJSON().prettyJSONString())
        case "mumbo-client://live-stage":
            return .success(session.liveStageJSON().prettyJSONString())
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
            let presentationKind = Self.canonicalPresentationKind(node.presentationKind)
            return .object([
                "channel": ch,
                "presentation_kind": .string(presentationKind),
                "is_enterable": .bool(node.isEnterable),
                "children": encodeChannelNodes(node.children)
            ])
        })
    }

    private static func canonicalPresentationKind(_ kind: MumboChannelPresentationKind) -> String {
        switch kind {
        case .channel:
            return "channel"
        case .passwordChannel:
            return "password_channel"
        case .categoryFolder:
            return "category_folder"
        case .restrictedChannel:
            return "restricted_channel"
        }
    }

    private static func stringArrayArg(_ value: JSONValue?) -> [String] {
        guard let arr = value?.arrayValue else { return [] }
        return arr.compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
    }

    private static func messageIDArg(_ value: JSONValue?) -> String? {
        guard let value else { return nil }
        switch value {
        case let .string(s):
            let trimmed = s.trimmingCharacters(in: .whitespacesAndNewlines)
            return trimmed.isEmpty ? nil : trimmed
        case let .int(i):
            return i >= 0 ? String(i) : nil
        default:
            return nil
        }
    }

    private static func doubleArg(_ value: JSONValue?) -> Double? {
        guard let value else { return nil }
        switch value {
        case let .double(d):
            return d
        case let .int(i):
            return Double(i)
        default:
            return nil
        }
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
                                    "has_password": .object(["type": .string("boolean")]),
                                    "my_permissions": .object([
                                        "type": .string("object"),
                                        "properties": .object([
                                            "traverse": .object(["type": .string("boolean")]),
                                            "enter": .object(["type": .string("boolean")]),
                                            "speak": .object(["type": .string("boolean")]),
                                            "text_message": .object(["type": .string("boolean")]),
                                            "screen_share": .object(["type": .string("boolean")]),
                                            "screen_share_audio": .object(["type": .string("boolean")]),
                                            "camera": .object(["type": .string("boolean")]),
                                            "write_acl": .object(["type": .string("boolean")]),
                                            "move": .object(["type": .string("boolean")]),
                                            "manage_messages": .object(["type": .string("boolean")]),
                                            "create_invite": .object(["type": .string("boolean")])
                                        ])
                                    ]),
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
                        "transport_mode": .object(["type": .string("string"), "enum": .array([.string("text_stream"), .string("legacy")])]),
                        "reply_to_id": .object(["type": .string("string")]),
                        "attachment_ids": .object(["type": .string("array"), "items": .object(["type": .string("string")])]),
                        "mention_all": .object(["type": .string("boolean")]),
                        "mention_identities": .object(["type": .string("array"), "items": .object(["type": .string("string")])])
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
            ),
            MCPTool(
                name: "client_send_dm",
                description: "Send a cached 1:1 direct message to a peer identity (never logs message body in events).",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("peer_identity"), .string("text")]),
                    "properties": .object([
                        "peer_identity": .object(["type": .string("string"), "minLength": .int(1)]),
                        "text": .object(["type": .string("string"), "minLength": .int(1)]),
                        "sender": .object(["type": .string("string")]),
                        "reply_to_id": .object(["type": .string("string")]),
                        "attachment_ids": .object(["type": .string("array"), "items": .object(["type": .string("string")])])
                    ])
                ])
            ),
            MCPTool(
                name: "client_list_dms",
                description: "List cached direct-message conversations, or messages within a specific peer conversation.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "peer_identity": .object(["type": .string("string")]),
                        "limit": .object([
                            "type": .string("integer"),
                            "minimum": .int(1),
                            "maximum": .int(200),
                            "default": .int(50)
                        ])
                    ])
                ])
            ),
            MCPTool(
                name: "client_edit_message",
                description: "Edit a cached non-deleted channel or direct message.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("scope"), .string("message_id"), .string("text")]),
                    "properties": .object([
                        "scope": .object(["type": .string("string"), "enum": .array([.string("channel"), .string("direct")])]),
                        "message_id": .object(["type": .array([.string("string"), .string("integer")])]),
                        "text": .object(["type": .string("string"), "minLength": .int(1)]),
                        "channel_id": .object(["type": .string("string")]),
                        "peer_identity": .object(["type": .string("string")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_delete_message",
                description: "Idempotently tombstone a cached channel or direct message.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("scope"), .string("message_id")]),
                    "properties": .object([
                        "scope": .object(["type": .string("string"), "enum": .array([.string("channel"), .string("direct")])]),
                        "message_id": .object(["type": .array([.string("string"), .string("integer")])]),
                        "channel_id": .object(["type": .string("string")]),
                        "peer_identity": .object(["type": .string("string")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_toggle_reaction",
                description: "Idempotently add or remove an emoji reaction on a cached non-deleted message.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("scope"), .string("message_id"), .string("emoji"), .string("action")]),
                    "properties": .object([
                        "scope": .object(["type": .string("string"), "enum": .array([.string("channel"), .string("direct")])]),
                        "message_id": .object(["type": .array([.string("string"), .string("integer")])]),
                        "emoji": .object(["type": .string("string"), "minLength": .int(1)]),
                        "action": .object(["type": .string("string"), "enum": .array([.string("add"), .string("remove")])]),
                        "actor": .object(["type": .string("string")]),
                        "channel_id": .object(["type": .string("string")]),
                        "peer_identity": .object(["type": .string("string")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_set_typing",
                description: "Update active typing indicator state for a channel or direct-message conversation.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("scope"), .string("target_id"), .string("is_typing")]),
                    "properties": .object([
                        "scope": .object(["type": .string("string"), "enum": .array([.string("channel"), .string("direct")])]),
                        "target_id": .object(["type": .string("string"), "minLength": .int(1)]),
                        "is_typing": .object(["type": .string("boolean")]),
                        "identity": .object(["type": .string("string")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_mark_read",
                description: "Monotonically advance the read cursor and recompute unread/mention counters for a channel or direct conversation.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("scope"), .string("target_id"), .string("last_read_message_id")]),
                    "properties": .object([
                        "scope": .object(["type": .string("string"), "enum": .array([.string("channel"), .string("direct")])]),
                        "target_id": .object(["type": .string("string"), "minLength": .int(1)]),
                        "last_read_message_id": .object(["type": .array([.string("string"), .string("integer")])])
                    ])
                ])
            ),
            MCPTool(
                name: "client_set_social_relation",
                description: "Upsert local social preferences (friend, ignored, alias, note) for a participant identity.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("identity")]),
                    "properties": .object([
                        "identity": .object(["type": .string("string"), "minLength": .int(1)]),
                        "is_friend": .object(["type": .string("boolean")]),
                        "is_ignored": .object(["type": .string("boolean")]),
                        "alias": .object(["type": .array([.string("string"), .string("null")])]),
                        "note": .object(["type": .array([.string("string"), .string("null")])])
                    ])
                ])
            ),
            MCPTool(
                name: "client_set_channel_preference",
                description: "Update local pinned/hidden channel preferences and show_hidden_channels flag.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "channel_id": .object(["type": .string("string")]),
                        "pinned": .object(["type": .string("boolean")]),
                        "hidden": .object(["type": .string("boolean")]),
                        "show_hidden_channels": .object(["type": .string("boolean")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_get_voice_ai",
                description: "Read Voice AI, BVC, AEC, RNNoise, priority ducking, and TTS configuration.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([:])
                ])
            ),
            MCPTool(
                name: "client_set_voice_ai",
                description: "Configure Voice AI tier, BVC level, AEC mode, RNNoise, priority ducking (duck_factor clamped 0.0..1.0), and TTS.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "tier": .object(["type": .string("string"), "enum": .array([.string("off"), .string("standard"), .string("enhanced"), .string("ultra")])]),
                        "bvc_level": .object(["type": .string("string"), "enum": .array([.string("off"), .string("low"), .string("medium"), .string("high")])]),
                        "aec_mode": .object(["type": .string("string"), "enum": .array([.string("software_aec3"), .string("system"), .string("off")])]),
                        "rnnoise_enabled": .object(["type": .string("boolean")]),
                        "priority_ducking_enabled": .object(["type": .string("boolean")]),
                        "duck_factor": .object(["type": .string("number"), "minimum": .double(0.0), "maximum": .double(1.0)]),
                        "tts_enabled": .object(["type": .string("boolean")])
                    ])
                ])
            ),
            MCPTool(
                name: "client_set_loopback",
                description: "Configure audio loopback mode ('off', 'local', 'server') and gain (clamped 0.0..2.0).",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "required": .array([.string("mode")]),
                    "properties": .object([
                        "mode": .object(["type": .string("string"), "enum": .array([.string("off"), .string("local"), .string("server")])]),
                        "gain": .object(["type": .string("number"), "minimum": .double(0.0), "maximum": .double(2.0)])
                    ])
                ])
            ),
            MCPTool(
                name: "client_set_live_stage",
                description: "Update Live Stage layout, focused stream, and simulated streams (never stores or returns WHIP stream keys or ingest URLs).",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([
                        "layout_mode": .object(["type": .string("string"), "enum": .array([.string("hidden"), .string("grid"), .string("spotlight")])]),
                        "focused_stream_id": .object(["type": .array([.string("string"), .string("null")])]),
                        "simulate_stream": .object([
                            "type": .string("object"),
                            "required": .array([.string("action"), .string("id")]),
                            "properties": .object([
                                "action": .object(["type": .string("string"), "enum": .array([.string("upsert"), .string("remove")])]),
                                "id": .object(["type": .string("string"), "minLength": .int(1)]),
                                "participant_identity": .object(["type": .string("string")]),
                                "source": .object(["type": .string("string"), "enum": .array([.string("screen_share"), .string("whip")])]),
                                "title": .object(["type": .string("string")]),
                                "status": .object(["type": .string("string"), "enum": .array([.string("live"), .string("pending"), .string("ended")])])
                            ])
                        ])
                    ])
                ])
            ),
            MCPTool(
                name: "client_get_unread_summary",
                description: "Read aggregated unread and mention counts across channels and direct messages.",
                inputSchema: .object([
                    "type": .string("object"),
                    "additionalProperties": .bool(false),
                    "properties": .object([:])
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
            ),
            MCPResource(
                uri: "mumbo-client://direct-messages",
                name: "Client Direct Messages",
                description: "Cached 1:1 direct-message conversations, messages by peer, active DM typers, and total DM count."
            ),
            MCPResource(
                uri: "mumbo-client://social",
                name: "Client Social & Channel Preferences",
                description: "Local participant social relations (friend/ignored/alias/note) and pinned/hidden channel preferences."
            ),
            MCPResource(
                uri: "mumbo-client://voice-ai",
                name: "Client Voice AI & Loopback",
                description: "Voice AI, BVC, AEC, RNNoise, priority ducking, TTS, and loopback status."
            ),
            MCPResource(
                uri: "mumbo-client://live-stage",
                name: "Client Live Stage",
                description: "Sanitized Live Stage layout, focused stream, and active streams (strictly omits WHIP stream keys and ingest URLs)."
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
