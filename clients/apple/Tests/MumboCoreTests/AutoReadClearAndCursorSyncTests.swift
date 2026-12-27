import Foundation
import Testing
@testable import MumboCore

private final class AutoReadMockURLProtocol: URLProtocol, @unchecked Sendable {
    struct RecordedRequest: Sendable {
        let method: String
        let path: String
        let query: String?
        let body: Data?

        func jsonDictionary() -> [String: Any]? {
            guard let body else { return nil }
            return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        }
    }

    private static let lock = NSLock()
    private static var handler: ((URLRequest) throws -> (HTTPURLResponse, Data))?
    private static var recorded: [RecordedRequest] = []

    static func install(handler: @escaping (URLRequest) throws -> (HTTPURLResponse, Data)) {
        lock.lock()
        self.handler = handler
        self.recorded = []
        lock.unlock()
    }

    static func clearRecorded() {
        lock.lock()
        self.recorded = []
        lock.unlock()
    }

    static func reset() {
        lock.lock()
        self.handler = nil
        self.recorded = []
        lock.unlock()
    }

    static func requests() -> [RecordedRequest] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    private static func readBody(from request: URLRequest) -> Data? {
        if let httpBody = request.httpBody {
            return httpBody
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data.isEmpty ? nil : data
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let req = request
        let rec = RecordedRequest(
            method: req.httpMethod ?? "GET",
            path: req.url?.path ?? "",
            query: req.url?.query,
            body: Self.readBody(from: req)
        )
        Self.lock.lock()
        Self.recorded.append(rec)
        let activeHandler = Self.handler
        Self.lock.unlock()

        guard let activeHandler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        DispatchQueue.global(qos: .userInitiated).async { [self] in
            do {
                let (response, data) = try activeHandler(req)
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch {
                client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }

    override func stopLoading() {}
}

private final class AutoReadStreamBox: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation?
    private var tokens: [String?] = []

    func set(_ continuation: AsyncThrowingStream<MumboServerEvent, Error>.Continuation, token: String?) {
        lock.withLock {
            self.continuation = continuation
            self.tokens.append(token)
        }
    }

    func hasToken(_ token: String?) -> Bool {
        lock.withLock { tokens.contains(token) }
    }

    func yield(_ event: MumboServerEvent) {
        lock.withLock { _ = continuation?.yield(event) }
    }

    func finish() {
        let existing = lock.withLock {
            let current = continuation
            continuation = nil
            return current
        }
        existing?.finish()
    }
}

private func makeAutoReadClient(baseURL: URL = URL(string: "https://autoread.example.test")!) -> MumboAPIClient {
    let config = URLSessionConfiguration.ephemeral
    config.protocolClasses = [AutoReadMockURLProtocol.self]
    return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
}

private func waitForCondition(
    timeout: Duration = .seconds(3),
    interval: Duration = .milliseconds(5),
    _ condition: @MainActor () -> Bool
) async -> Bool {
    let clock = ContinuousClock()
    let deadline = clock.now.advanced(by: timeout)
    while clock.now < deadline {
        if await condition() {
            return true
        }
        try? await Task.sleep(for: interval)
    }
    return await condition()
}

private func makeHTTPResponse(url: URL, json: String) -> (HTTPURLResponse, Data) {
    let resp = HTTPURLResponse(
        url: url,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["Content-Type": "application/json"]
    )!
    return (resp, Data(json.utf8))
}

private func jsonString<T: Encodable>(_ value: T) -> String {
    let encoder = JSONEncoder()
    guard let data = try? encoder.encode(value),
          let str = String(data: data, encoding: .utf8) else {
        return "{}"
    }
    return str
}

private func readCursorPUTs(path: String) -> [String] {
    AutoReadMockURLProtocol.requests()
        .filter { $0.method == "PUT" && $0.path == path }
        .compactMap { $0.jsonDictionary()?["last_read_message_id"] as? String }
}

private func makeChannelMessage(
    id: String,
    seq: UInt64,
    clientMsgID: String? = nil,
    channelID: String = "root",
    sender: String = "bob",
    body: String = "hello"
) -> MumboMessage {
    MumboMessage(
        id: id,
        seq: seq,
        clientMsgID: clientMsgID ?? "c-\(id)",
        scope: .channel,
        channelID: channelID,
        senderIdentity: sender,
        senderDisplayName: sender.capitalized,
        body: body,
        format: .plain,
        createdAt: String(format: "2026-12-27T01:00:%02lluZ", seq % 60)
    )
}

private func makeDirectMessage(
    id: String,
    seq: UInt64,
    clientMsgID: String? = nil,
    sender: String = "alice",
    recipient: String = "me",
    body: String = "dm hello"
) -> MumboMessage {
    MumboMessage(
        id: id,
        seq: seq,
        clientMsgID: clientMsgID ?? "dmc-\(id)",
        scope: .direct,
        senderIdentity: sender,
        senderDisplayName: sender.capitalized,
        recipientIdentity: recipient,
        body: body,
        format: .plain,
        createdAt: String(format: "2026-12-27T02:00:%02lluZ", seq % 60)
    )
}

@MainActor
private func makeConnectedStore(
    streamBox: AutoReadStreamBox
) async -> (MumboSessionStore, String) {
    let suite = "AutoReadClearAndCursorSyncTests.\(UUID().uuidString)"
    let defaults = UserDefaults(suiteName: suite)!
    let store = MumboSessionStore(
        voiceTransport: MockVoiceTransport(),
        userDefaults: defaults,
        credentialStore: MumboInMemoryCredentialStore(),
        presencePollInterval: .seconds(60),
        readCursorDebounceDuration: .milliseconds(20),
        authenticatedEventStreamFactory: { _, _, bearerToken in
            AsyncThrowingStream { continuation in streamBox.set(continuation, token: bearerToken) }
        },
        apiClientFactory: { makeAutoReadClient(baseURL: $0) }
    )
    let bookmark = MumboServerBookmark(
        name: "Demo",
        baseURLString: "https://autoread.example.test",
        identity: "me",
        displayName: "Me"
    )
    await store.connect(to: bookmark, autoJoinRoot: false)
    store.setActiveJoinToken("tok-autoread")
    _ = await waitForCondition { streamBox.hasToken("tok-autoread") }
    return (store, suite)
}

@Suite("Auto-clear unread counts and monotonic read-cursor sync (#862)", .serialized)
struct AutoReadClearAndCursorSyncTests {
    @Test("Scenario 1: Opening a channel or DM clears unread and schedules PUT /read-cursor without composer click")
    @MainActor
    func openChannelAndDMAutoClearsAndAdvancesCursor() async throws {
        defer { AutoReadMockURLProtocol.reset() }
        let streamBox = AutoReadStreamBox()
        defer { streamBox.finish() }

        AutoReadMockURLProtocol.install { req in
            let url = req.url!
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                return makeHTTPResponse(url: url, json: #"{"server_id":"srv-1","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#)
            case ("GET", "/api/v1/channels"):
                return makeHTTPResponse(url: url, json: #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-27T00:00:00Z","unread_count":2,"last_read_message_id":"m-1"},{"id":"dev","parent_id":"root","name":"Dev","description":"","position":1,"max_users":0,"room_name":"mumbo-dev","created_at":"2026-12-27T00:00:00Z","unread_count":1,"last_read_message_id":"d-0"}]}"#)
            case ("GET", "/api/v1/presence"):
                return makeHTTPResponse(url: url, json: #"{"participants":[]}"#)
            case ("GET", "/api/v1/channels/root/messages"):
                let payload = MessageListResponse(
                    messages: [makeChannelMessage(id: "m-2", seq: 2), makeChannelMessage(id: "m-1", seq: 1)],
                    nextCursor: nil,
                    hasMore: false
                )
                return makeHTTPResponse(url: url, json: jsonString(payload))
            case ("PUT", "/api/v1/channels/root/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"identity":"me","channel_id":"root","last_read_message_id":"m-2","last_read_seq":2,"unread_count":0,"updated_at":"2026-12-27T01:05:00Z"}"#)
            case ("GET", "/api/v1/direct-messages/alice"):
                let payload = DirectMessageListResponse(
                    messages: [makeDirectMessage(id: "dm-3", seq: 3), makeDirectMessage(id: "dm-2", seq: 2)],
                    nextCursor: nil,
                    hasMore: false
                )
                return makeHTTPResponse(url: url, json: jsonString(payload))
            case ("PUT", "/api/v1/direct-messages/alice/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"peer_identity":"alice","self_cursor":{"identity":"me","peer_identity":"alice","last_read_message_id":"dm-3","last_read_seq":3,"unread_count":0},"peer_cursor":{"identity":"alice","last_read_message_id":"dm-2","last_read_seq":2}}"#)
            default:
                return makeHTTPResponse(url: url, json: #"{}"#)
            }
        }

        let (store, suite) = await makeConnectedStore(streamBox: streamBox)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        var readChannels: [String] = []
        var readPeers: [String] = []
        store.onChannelConversationRead = { readChannels.append($0) }
        store.onDirectConversationRead = { readPeers.append($0) }

        // Hydrate unfocused channel & DM first so messages are already in memory when opened.
        #expect(store.unreadCount(forChannel: "root") == 2)
        _ = await store.loadChannelHistory(channelID: "root")
        _ = await store.loadDirectMessages(peerIdentity: "alice")
        AutoReadMockURLProtocol.clearRecorded()

        // Opening the unread channel clears unread and fires PUT /read-cursor.
        store.setApplicationActive(true)
        store.setFocusedChannel("root")
        #expect(store.unreadCount(forChannel: "root") == 0)
        #expect(readChannels == ["root"])
        let channelPutSent = await waitForCondition {
            readCursorPUTs(path: "/api/v1/channels/root/read-cursor") == ["m-2"]
        }
        #expect(channelPutSent)

        // Opening the DM clears unread and fires PUT /direct-messages/alice/read-cursor.
        store.setFocusedDirectPeer("alice")
        #expect(store.unreadCount(forDirectPeer: "alice") == 0)
        #expect(readPeers == ["alice"])
        let dmPutSent = await waitForCondition {
            readCursorPUTs(path: "/api/v1/direct-messages/alice/read-cursor") == ["dm-3"]
        }
        #expect(dmPutSent)
    }

    @Test("Scenario 2: Regaining window focus clears unread and advances cursor for focused channel and DM")
    @MainActor
    func focusRegainClearsUnreadAndAdvancesCursor() async throws {
        defer { AutoReadMockURLProtocol.reset() }
        let streamBox = AutoReadStreamBox()
        defer { streamBox.finish() }

        AutoReadMockURLProtocol.install { req in
            let url = req.url!
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                return makeHTTPResponse(url: url, json: #"{"server_id":"srv-2","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#)
            case ("GET", "/api/v1/channels"):
                return makeHTTPResponse(url: url, json: #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-27T00:00:00Z","unread_count":0}]}"#)
            case ("GET", "/api/v1/presence"):
                return makeHTTPResponse(url: url, json: #"{"participants":[]}"#)
            case ("PUT", "/api/v1/channels/root/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"identity":"me","channel_id":"root","last_read_message_id":"m-10","last_read_seq":10,"unread_count":0,"updated_at":"2026-12-27T01:05:00Z"}"#)
            case ("PUT", "/api/v1/direct-messages/alice/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"peer_identity":"alice","self_cursor":{"identity":"me","peer_identity":"alice","last_read_message_id":"dm-11","last_read_seq":11,"unread_count":0}}"#)
            default:
                return makeHTTPResponse(url: url, json: #"{}"#)
            }
        }

        let (store, suite) = await makeConnectedStore(streamBox: streamBox)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        store.setFocusedChannel("root")
        store.setApplicationActive(false)

        streamBox.yield(MumboServerEvent(
            id: 20,
            type: "message_created",
            channelID: "root",
            message: makeChannelMessage(id: "m-10", seq: 10, body: "while backgrounded")
        ))
        let bgUnread = await waitForCondition { store.unreadCount(forChannel: "root") == 1 }
        #expect(bgUnread)
        try await Task.sleep(for: .milliseconds(60))
        #expect(readCursorPUTs(path: "/api/v1/channels/root/read-cursor").isEmpty)

        // Regaining focus clears channel unread and sends PUT /read-cursor.
        store.setApplicationActive(true)
        #expect(store.unreadCount(forChannel: "root") == 0)
        let chAdvanced = await waitForCondition {
            readCursorPUTs(path: "/api/v1/channels/root/read-cursor") == ["m-10"]
        }
        #expect(chAdvanced)

        // Same flow for focused DM.
        store.setFocusedDirectPeer("alice")
        store.setApplicationActive(false)
        streamBox.yield(MumboServerEvent(
            id: 0,
            type: "direct_message_created",
            message: makeDirectMessage(id: "dm-11", seq: 11, body: "dm while away")
        ))
        let dmBgUnread = await waitForCondition { store.unreadCount(forDirectPeer: "alice") == 1 }
        #expect(dmBgUnread)
        try await Task.sleep(for: .milliseconds(60))
        #expect(readCursorPUTs(path: "/api/v1/direct-messages/alice/read-cursor").isEmpty)

        store.setApplicationActive(true)
        #expect(store.unreadCount(forDirectPeer: "alice") == 0)
        let dmAdvanced = await waitForCondition {
            readCursorPUTs(path: "/api/v1/direct-messages/alice/read-cursor") == ["dm-11"]
        }
        #expect(dmAdvanced)
    }

    @Test("Scenario 3: History load >5 messages and count-unchanged serverMessageID reconciliation advance cursor")
    @MainActor
    func historyLoadOverFiveAndCountUnchangedReconciliation() async throws {
        defer { AutoReadMockURLProtocol.reset() }
        let streamBox = AutoReadStreamBox()
        defer { streamBox.finish() }

        final class PhaseBox: @unchecked Sendable {
            private let lock = NSLock()
            var stage: Int = 0
            var capturedClientMsgID: String = "client-rec-9"
            func get() -> Int { lock.withLock { stage } }
            func set(_ v: Int) { lock.withLock { stage = v } }
            func getClientMsgID() -> String { lock.withLock { capturedClientMsgID } }
            func setClientMsgID(_ v: String) { lock.withLock { capturedClientMsgID = v } }
        }
        let phase = PhaseBox()

        AutoReadMockURLProtocol.install { req in
            let url = req.url!
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                return makeHTTPResponse(url: url, json: #"{"server_id":"srv-3","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":2}"#)
            case ("GET", "/api/v1/channels"):
                return makeHTTPResponse(url: url, json: #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-27T00:00:00Z","unread_count":0},{"id":"reconcile","parent_id":"root","name":"Reconcile","description":"","position":1,"max_users":0,"room_name":"mumbo-rec","created_at":"2026-12-27T00:00:00Z","unread_count":0}]}"#)
            case ("GET", "/api/v1/presence"):
                return makeHTTPResponse(url: url, json: #"{"participants":[]}"#)
            case ("GET", "/api/v1/channels/root/messages"):
                let before = URLComponents(url: url, resolvingAgainstBaseURL: false)?
                    .queryItems?.first(where: { $0.name == "before" })?.value
                if before != nil {
                    let older = MessageListResponse(
                        messages: [makeChannelMessage(id: "m-0", seq: 0, body: "older")],
                        nextCursor: nil,
                        hasMore: false
                    )
                    return makeHTTPResponse(url: url, json: jsonString(older))
                }
                if phase.get() == 0 {
                    let initial = MessageListResponse(
                        messages: [makeChannelMessage(id: "m-1", seq: 1)],
                        nextCursor: "c1",
                        hasMore: true
                    )
                    return makeHTTPResponse(url: url, json: jsonString(initial))
                }
                // Batch of 8 messages (delta = 7 > 5) with stale read_cursor unread_count = 7.
                let batch = (1...8).reversed().map { makeChannelMessage(id: "m-\($0)", seq: UInt64($0)) }
                let resp = MessageListResponse(
                    messages: batch,
                    nextCursor: "c1",
                    hasMore: true,
                    readCursor: MumboReadCursor(
                        identity: "me",
                        channelID: "root",
                        lastReadMessageID: "m-1",
                        lastReadSeq: 1,
                        unreadCount: 7,
                        updatedAt: "2026-12-27T01:00:00Z"
                    )
                )
                return makeHTTPResponse(url: url, json: jsonString(resp))
            case ("PUT", "/api/v1/channels/root/read-cursor"):
                let body = AutoReadMockURLProtocol.requests().last { $0.method == "PUT" && $0.path == "/api/v1/channels/root/read-cursor" }?.jsonDictionary()
                let id = (body?["last_read_message_id"] as? String) ?? "m-8"
                let seq = Int(id.split(separator: "-").last ?? "8") ?? 8
                return makeHTTPResponse(url: url, json: #"{"identity":"me","channel_id":"root","last_read_message_id":"\#(id)","last_read_seq":\#(seq),"unread_count":0,"updated_at":"2026-12-27T01:05:00Z"}"#)
            case ("GET", "/api/v1/direct-messages/alice"):
                let batch = (1...7).reversed().map { makeDirectMessage(id: "dm-\($0)", seq: UInt64($0)) }
                let resp = DirectMessageListResponse(
                    messages: batch,
                    nextCursor: nil,
                    hasMore: false,
                    selfCursor: MumboDirectReadCursor(
                        identity: "me",
                        peerIdentity: "alice",
                        lastReadMessageID: "dm-1",
                        lastReadSeq: 1,
                        unreadCount: 6
                    )
                )
                return makeHTTPResponse(url: url, json: jsonString(resp))
            case ("PUT", "/api/v1/direct-messages/alice/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"peer_identity":"alice","self_cursor":{"identity":"me","peer_identity":"alice","last_read_message_id":"dm-7","last_read_seq":7,"unread_count":0}}"#)
            case ("POST", "/api/v1/channels/reconcile/messages"):
                let body = AutoReadMockURLProtocol.requests().last { $0.method == "POST" && $0.path == "/api/v1/channels/reconcile/messages" }?.jsonDictionary()
                if let cid = body?["client_msg_id"] as? String {
                    phase.setClientMsgID(cid)
                }
                let resp = HTTPURLResponse(url: url, statusCode: 500, httpVersion: nil, headerFields: ["Content-Type": "application/json"])!
                return (resp, Data(#"{"error":"transient"}"#.utf8))
            case ("GET", "/api/v1/channels/reconcile/messages"):
                let cid = phase.getClientMsgID()
                let resp = MessageListResponse(
                    messages: [makeChannelMessage(id: "rec-9", seq: 9, clientMsgID: cid, channelID: "reconcile", sender: "me", body: "mine")],
                    nextCursor: nil,
                    hasMore: false
                )
                return makeHTTPResponse(url: url, json: jsonString(resp))
            case ("PUT", "/api/v1/channels/reconcile/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"identity":"me","channel_id":"reconcile","last_read_message_id":"rec-9","last_read_seq":9,"unread_count":0,"updated_at":"2026-12-27T01:06:00Z"}"#)
            default:
                return makeHTTPResponse(url: url, json: #"{}"#)
            }
        }

        let (store, suite) = await makeConnectedStore(streamBox: streamBox)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        store.setApplicationActive(true)
        store.setFocusedChannel("root")

        // Initial load has 1 message (m-1).
        #expect(await store.loadChannelHistory(channelID: "root", loadMore: false))
        let initialPut = await waitForCondition {
            readCursorPUTs(path: "/api/v1/channels/root/read-cursor") == ["m-1"]
        }
        #expect(initialPut)

        // Second non-loadMore hydrate brings 8 messages (delta = 7 > 5) with stale unread_count = 7.
        phase.set(1)
        #expect(await store.loadChannelHistory(channelID: "root", loadMore: false))
        #expect(store.chatMessages(for: "root").count == 8)
        #expect(store.unreadCount(forChannel: "root") == 0)
        let advancedPastFive = await waitForCondition {
            readCursorPUTs(path: "/api/v1/channels/root/read-cursor").last == "m-8"
        }
        #expect(advancedPastFive)

        // DM non-loadMore hydrate with 7 messages keeps unread at 0 and advances to dm-7.
        store.setFocusedDirectPeer("alice")
        #expect(await store.loadDirectMessages(peerIdentity: "alice", loadMore: false))
        #expect(store.unreadCount(forDirectPeer: "alice") == 0)
        let dmAdvanced = await waitForCondition {
            readCursorPUTs(path: "/api/v1/direct-messages/alice/read-cursor") == ["dm-7"]
        }
        #expect(dmAdvanced)

        // Count-unchanged serverMessageID reconciliation (optimistic/failed count == 1 -> reconciled count == 1).
        store.setFocusedDirectPeer(nil)
        store.setFocusedChannel("reconcile")
        let sendOK = await store.sendChatMessage("mine", channelID: "reconcile")
        #expect(!sendOK)
        #expect(store.chatMessages(for: "reconcile").count == 1)
        #expect(store.chatMessages(for: "reconcile").first?.serverMessageID == nil)
        try await Task.sleep(for: .milliseconds(50))
        #expect(readCursorPUTs(path: "/api/v1/channels/reconcile/read-cursor").isEmpty)

        #expect(await store.loadChannelHistory(channelID: "reconcile", loadMore: false))
        #expect(store.chatMessages(for: "reconcile").count == 1)
        #expect(store.chatMessages(for: "reconcile").first?.serverMessageID == "rec-9")
        let recPut = await waitForCondition {
            readCursorPUTs(path: "/api/v1/channels/reconcile/read-cursor") == ["rec-9"]
        }
        #expect(recPut)

        // Helper prefers highest positive seq and ignores messages without serverMessageID.
        let picked = MumboSessionStore.latestReadableMessage(in: [
            MumboChatMessage(clientMsgID: "a", serverMessageID: "s-2", seq: 2, senderID: "bob", senderName: "Bob", channelID: "root", body: "two"),
            MumboChatMessage(clientMsgID: "b", serverMessageID: "s-9", seq: 9, senderID: "bob", senderName: "Bob", channelID: "root", body: "nine"),
            MumboChatMessage(clientMsgID: "c", serverMessageID: nil, seq: nil, senderID: "bob", senderName: "Bob", channelID: "root", body: "pending")
        ])
        #expect(picked?.serverMessageID == "s-9")
        #expect(picked?.seq == 9)
    }

    @Test("Scenario 4: Non-replayed live SSE arrival advances read cursor and keeps unread at 0; replay is ignored")
    @MainActor
    func liveSSEArrivalAdvancesCursorAndReplayIsIgnored() async throws {
        defer { AutoReadMockURLProtocol.reset() }
        let streamBox = AutoReadStreamBox()
        defer { streamBox.finish() }

        AutoReadMockURLProtocol.install { req in
            let url = req.url!
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                return makeHTTPResponse(url: url, json: #"{"server_id":"srv-4","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#)
            case ("GET", "/api/v1/channels"):
                return makeHTTPResponse(url: url, json: #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-27T00:00:00Z","unread_count":0}]}"#)
            case ("GET", "/api/v1/presence"):
                return makeHTTPResponse(url: url, json: #"{"participants":[]}"#)
            case ("PUT", "/api/v1/channels/root/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"identity":"me","channel_id":"root","last_read_message_id":"m-live-1","last_read_seq":5,"unread_count":0,"updated_at":"2026-12-27T01:10:00Z"}"#)
            case ("PUT", "/api/v1/direct-messages/alice/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"peer_identity":"alice","self_cursor":{"identity":"me","peer_identity":"alice","last_read_message_id":"dm-live-1","last_read_seq":6,"unread_count":0}}"#)
            default:
                return makeHTTPResponse(url: url, json: #"{}"#)
            }
        }

        let (store, suite) = await makeConnectedStore(streamBox: streamBox)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        store.setApplicationActive(true)
        store.setFocusedChannel("root")

        streamBox.yield(MumboServerEvent(
            id: 50,
            type: "message_created",
            channelID: "root",
            message: makeChannelMessage(id: "m-live-1", seq: 5, body: "live channel msg")
        ))
        let chPut = await waitForCondition {
            readCursorPUTs(path: "/api/v1/channels/root/read-cursor") == ["m-live-1"]
        }
        #expect(chPut)
        #expect(store.unreadCount(forChannel: "root") == 0)

        // Replayed event (id <= 50) must NOT advance cursor.
        streamBox.yield(MumboServerEvent(
            id: 40,
            type: "message_created",
            channelID: "root",
            message: makeChannelMessage(id: "m-replayed-99", seq: 99, body: "replayed msg")
        ))
        try await Task.sleep(for: .milliseconds(80))
        #expect(readCursorPUTs(path: "/api/v1/channels/root/read-cursor") == ["m-live-1"])

        // Live DM SSE arrival advances DM cursor and keeps unread at 0.
        store.setFocusedDirectPeer("alice")
        streamBox.yield(MumboServerEvent(
            id: 0,
            type: "direct_message_created",
            message: makeDirectMessage(id: "dm-live-1", seq: 6, body: "live dm")
        ))
        let dmPut = await waitForCondition {
            readCursorPUTs(path: "/api/v1/direct-messages/alice/read-cursor") == ["dm-live-1"]
        }
        #expect(dmPut)
        #expect(store.unreadCount(forDirectPeer: "alice") == 0)
    }

    @Test("Scenario 5: Background polls do not resurrect focused active pinned unread counts, but surface when inactive or scrolled up")
    @MainActor
    func backgroundPollsRespectAutoReadEligibility() async throws {
        defer { AutoReadMockURLProtocol.reset() }
        let streamBox = AutoReadStreamBox()
        defer { streamBox.finish() }

        AutoReadMockURLProtocol.install { req in
            let url = req.url!
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                return makeHTTPResponse(url: url, json: #"{"server_id":"srv-5","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#)
            case ("GET", "/api/v1/channels"):
                return makeHTTPResponse(url: url, json: #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-27T00:00:00Z","unread_count":5,"last_read_message_id":"m-1"}]}"#)
            case ("GET", "/api/v1/presence"):
                return makeHTTPResponse(url: url, json: #"{"participants":[]}"#)
            case ("GET", "/api/v1/direct-messages"):
                return makeHTTPResponse(url: url, json: #"{"conversations":[{"peer_identity":"alice","peer_display_name":"Alice","last_message_id":"dm-5","last_message_seq":5,"last_message_preview":"hi","last_message_sender_identity":"alice","last_message_at":"2026-12-27T02:00:05Z","unread_count":4}]}"#)
            default:
                return makeHTTPResponse(url: url, json: #"{}"#)
            }
        }

        let (store, suite) = await makeConnectedStore(streamBox: streamBox)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        store.setApplicationActive(true)
        store.setFocusedChannel("root")
        #expect(store.unreadCount(forChannel: "root") == 0)

        // Focused + active + pinned channel: poll must NOT resurrect badge.
        await store.refreshChannelsAndPresence()
        #expect(store.unreadCount(forChannel: "root") == 0)

        // Focused + active + pinned DM: poll must NOT resurrect badge.
        store.setFocusedDirectPeer("alice")
        _ = await store.refreshDirectConversations()
        #expect(store.unreadCount(forDirectPeer: "alice") == 0)
        #expect(store.directConversations.first?.unreadCount == 0)

        // Scrolled up on focused DM: poll DOES surface unread count.
        store.setFocusedConversationPinnedToBottom(false)
        _ = await store.refreshDirectConversations()
        #expect(store.unreadCount(forDirectPeer: "alice") == 4)
        #expect(store.directConversations.first?.unreadCount == 4)

        // Backgrounded on focused channel: poll DOES surface unread count.
        store.setFocusedDirectPeer(nil)
        store.setApplicationActive(false)
        await store.refreshChannelsAndPresence()
        #expect(store.unreadCount(forChannel: "root") == 5)

        // Scrolled up on focused active channel: poll DOES surface unread count.
        store.setFocusedConversationPinnedToBottom(false)
        store.setApplicationActive(true)
        await store.refreshChannelsAndPresence()
        #expect(store.unreadCount(forChannel: "root") == 5)
    }

    @Test("Scenario 6: Scrolled-up and background states suppress auto-clear and read cursor updates until eligible")
    @MainActor
    func scrolledUpAndBackgroundSuppressAutoRead() async throws {
        defer { AutoReadMockURLProtocol.reset() }
        let streamBox = AutoReadStreamBox()
        defer { streamBox.finish() }

        AutoReadMockURLProtocol.install { req in
            let url = req.url!
            switch (req.httpMethod, url.path) {
            case ("GET", "/api/v1/server"):
                return makeHTTPResponse(url: url, json: #"{"server_id":"srv-6","name":"Demo","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#)
            case ("GET", "/api/v1/channels"):
                return makeHTTPResponse(url: url, json: #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-27T00:00:00Z","unread_count":3,"last_read_message_id":"m-1"}]}"#)
            case ("GET", "/api/v1/presence"):
                return makeHTTPResponse(url: url, json: #"{"participants":[]}"#)
            case ("GET", "/api/v1/channels/root/messages"):
                let resp = MessageListResponse(
                    messages: [makeChannelMessage(id: "m-4", seq: 4), makeChannelMessage(id: "m-3", seq: 3)],
                    nextCursor: "c-older",
                    hasMore: true,
                    readCursor: MumboReadCursor(
                        identity: "me",
                        channelID: "root",
                        lastReadMessageID: "m-1",
                        lastReadSeq: 1,
                        unreadCount: 3,
                        updatedAt: "2026-12-27T01:00:00Z"
                    )
                )
                return makeHTTPResponse(url: url, json: jsonString(resp))
            case ("PUT", "/api/v1/channels/root/read-cursor"):
                return makeHTTPResponse(url: url, json: #"{"identity":"me","channel_id":"root","last_read_message_id":"m-5","last_read_seq":5,"unread_count":0,"updated_at":"2026-12-27T01:15:00Z"}"#)
            default:
                return makeHTTPResponse(url: url, json: #"{}"#)
            }
        }

        let (store, suite) = await makeConnectedStore(streamBox: streamBox)
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        // Backgrounded: focusing channel and loading history must NOT clear unread or PUT cursor.
        store.setApplicationActive(false)
        store.setFocusedChannel("root")
        #expect(store.unreadCount(forChannel: "root") == 3)
        #expect(await store.loadChannelHistory(channelID: "root", loadMore: false))
        try await Task.sleep(for: .milliseconds(60))
        #expect(store.unreadCount(forChannel: "root") == 3)
        #expect(readCursorPUTs(path: "/api/v1/channels/root/read-cursor").isEmpty)

        // Scrolled up while active: regaining focus, re-focusing same channel, history load, and live SSE must NOT clear or PUT cursor.
        store.setFocusedConversationPinnedToBottom(false)
        store.setApplicationActive(true)
        store.setFocusedChannel("root")
        #expect(await store.loadChannelHistory(channelID: "root", loadMore: false))
        #expect(await store.loadChannelHistory(channelID: "root", loadMore: true))
        streamBox.yield(MumboServerEvent(
            id: 60,
            type: "message_created",
            channelID: "root",
            message: makeChannelMessage(id: "m-5", seq: 5, body: "arrived while scrolled up")
        ))
        let incrementedWhileScrolledUp = await waitForCondition {
            store.unreadCount(forChannel: "root") == 4
        }
        #expect(incrementedWhileScrolledUp)
        try await Task.sleep(for: .milliseconds(60))
        #expect(readCursorPUTs(path: "/api/v1/channels/root/read-cursor").isEmpty)

        // Returning to bottom clears unread and immediately schedules PUT for latest message (m-5).
        store.setFocusedConversationPinnedToBottom(true)
        #expect(store.unreadCount(forChannel: "root") == 0)
        let advancedOnReturnToBottom = await waitForCondition {
            readCursorPUTs(path: "/api/v1/channels/root/read-cursor") == ["m-5"]
        }
        #expect(advancedOnReturnToBottom)
    }
}
