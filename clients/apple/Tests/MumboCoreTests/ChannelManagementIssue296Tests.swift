import Foundation
import XCTest
@testable import MumboCore

private final class Issue296MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest, Data) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let bodyData = Self.readBody(from: request)
        do {
            let (response, data) = try handler(request, bodyData)
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(from request: URLRequest) -> Data {
        if let httpBody = request.httpBody {
            return httpBody
        }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return data
    }
}

final class ChannelManagementIssue296Tests: XCTestCase {
    private func makeChannel(
        id: String,
        parentID: String? = "root",
        name: String,
        description: String = "",
        position: Int = 0,
        maxUsers: Int = 0,
        temporary: Bool = false,
        hasPassword: Bool = false,
        myPermissions: EffectivePermissions? = nil
    ) -> MumboChannel {
        MumboChannel(
            id: id,
            parentID: parentID,
            name: name,
            description: description,
            position: position,
            maxUsers: maxUsers,
            temporary: temporary,
            hasPassword: hasPassword,
            roomName: "mumbo-\(id)",
            createdAt: "2026-12-24T12:00:00Z",
            myPermissions: myPermissions
        )
    }

    private func makeMockClient(baseURL: String = "http://127.0.0.1:8080") -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Issue296MockURLProtocol.self]
        let session = URLSession(configuration: config)
        return MumboAPIClient(baseURL: URL(string: baseURL)!, session: session)
    }

    private func httpResponse(url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    override func tearDown() {
        Issue296MockURLProtocol.handler = nil
        super.tearDown()
    }

    // MARK: - Diff-Only PATCH & Validation

    func testUpdateChannelDiffIsEmptyWhenNothingChanges() throws {
        let root = makeChannel(id: "root", parentID: nil, name: "Root")
        let general = makeChannel(id: "general", parentID: "root", name: "General", description: "Chat", position: 1, maxUsers: 8, temporary: true, hasPassword: true)

        let diff = try UpdateChannelRequest.diff(
            original: general,
            allChannels: [root, general],
            rootChannelID: "root",
            name: "General",
            description: "Chat",
            position: 1,
            maxUsers: 8,
            parentID: "root",
            temporary: true,
            passwordAction: .keep
        )
        XCTAssertTrue(diff.isEmpty)
    }

    func testUpdateChannelDiffContainsOnlyModifiedFields() throws {
        let root = makeChannel(id: "root", parentID: nil, name: "Root")
        let lounge = makeChannel(id: "lounge", parentID: "root", name: "Lounge")
        let music = makeChannel(id: "music", parentID: "root", name: "Music", description: "Old", position: 2, hasPassword: true)

        let diff = try UpdateChannelRequest.diff(
            original: music,
            allChannels: [root, lounge, music],
            rootChannelID: "root",
            name: "Music",
            description: "New desc",
            position: 2,
            maxUsers: 0,
            parentID: "lounge",
            temporary: true,
            passwordAction: .clear
        )
        XCTAssertFalse(diff.isEmpty)

        let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(diff)) as? [String: Any]
        XCTAssertEqual(json?["description"] as? String, "New desc")
        XCTAssertEqual(json?["parent_id"] as? String, "lounge")
        XCTAssertEqual(json?["temporary"] as? Bool, true)
        XCTAssertEqual(json?["clear_password"] as? Bool, true)
        XCTAssertNil(json?["name"])
        XCTAssertNil(json?["position"])
        XCTAssertNil(json?["max_users"])
        XCTAssertNil(json?["password"])
    }

    func testUpdateChannelDiffProtectsRootAndRejectsCycles() {
        let root = makeChannel(id: "root", parentID: nil, name: "Root")
        let parent = makeChannel(id: "parent", parentID: "root", name: "Parent")
        let child = makeChannel(id: "child", parentID: "parent", name: "Child")
        let all = [root, parent, child]

        XCTAssertThrowsError(
            try UpdateChannelRequest.diff(
                original: root,
                allChannels: all,
                rootChannelID: "root",
                name: "Renamed Root",
                description: "",
                position: 0,
                maxUsers: 0,
                parentID: nil,
                temporary: false,
                passwordAction: .keep
            )
        ) { error in
            XCTAssertEqual(error as? MumboChannelEditValidationError, .rootCannotBeRenamed)
        }

        XCTAssertThrowsError(
            try UpdateChannelRequest.diff(
                original: root,
                allChannels: all,
                rootChannelID: "root",
                name: "Root",
                description: "",
                position: 0,
                maxUsers: 0,
                parentID: "parent",
                temporary: false,
                passwordAction: .keep
            )
        ) { error in
            XCTAssertEqual(error as? MumboChannelEditValidationError, .rootCannotBeMoved)
        }

        // Self-parenting rejected.
        XCTAssertThrowsError(
            try UpdateChannelRequest.diff(
                original: parent,
                allChannels: all,
                rootChannelID: "root",
                name: "Parent",
                description: "",
                position: 0,
                maxUsers: 0,
                parentID: "parent",
                temporary: false,
                passwordAction: .keep
            )
        ) { error in
            XCTAssertEqual(error as? MumboChannelEditValidationError, .cycleDetected)
        }

        // Descendant-parenting rejected.
        XCTAssertThrowsError(
            try UpdateChannelRequest.diff(
                original: parent,
                allChannels: all,
                rootChannelID: "root",
                name: "Parent",
                description: "",
                position: 0,
                maxUsers: 0,
                parentID: "child",
                temporary: false,
                passwordAction: .keep
            )
        ) { error in
            XCTAssertEqual(error as? MumboChannelEditValidationError, .cycleDetected)
        }
    }

    func testPasswordActionRedactsSecretInDescriptions() {
        let secret = "super-secret-channel-pw-123"
        let action = MumboChannelPasswordAction.set(secret)
        XCTAssertFalse(String(describing: action).contains(secret))
        XCTAssertFalse(String(reflecting: action).contains(secret))
        XCTAssertEqual(action.description, "set(<redacted>)")
    }

    func testEligibleParentsExcludesSelfAndDescendantsEvenWithCycle() {
        let root = makeChannel(id: "root", parentID: nil, name: "Root")
        let a = makeChannel(id: "a", parentID: "root", name: "A")
        let b = makeChannel(id: "b", parentID: "a", name: "B")
        let c = makeChannel(id: "c", parentID: "b", name: "C")
        let other = makeChannel(id: "other", parentID: "root", name: "Other")

        let eligible = MumboChannelNode.eligibleParents(for: "a", in: [root, a, b, c, other])
        XCTAssertEqual(eligible.map(\.id), ["root", "other"])
        XCTAssertEqual(MumboChannelNode.channelPath(for: "c", in: [root, a, b, c, other]), "Root / A / B / C")
    }

    // MARK: - 3-State Lock Badges

    func testThreeStateLockBadgeClassification() {
        let open = makeChannel(id: "open", name: "Open")
        let locked = makeChannel(id: "locked", name: "Locked", hasPassword: true)
        let restricted = makeChannel(
            id: "restricted",
            name: "Restricted",
            hasPassword: true,
            myPermissions: EffectivePermissions(enter: false)
        )

        XCTAssertEqual(open.lockState, .open)
        XCTAssertEqual(locked.lockState, .passwordProtected)
        XCTAssertEqual(restricted.lockState, .restricted)
    }

    // MARK: - Password Prompt Guard & Update Flow

    @MainActor
    func testPasswordPromptTriggersOnUserJoinAndNeverOnBackgroundOrACL() async {
        let suiteName = "mumbo.test.issue296.pw.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let root = makeChannel(id: "root", parentID: nil, name: "Root")
        let vault = makeChannel(id: "vault", parentID: "root", name: "Vault", hasPassword: true)
        let denied = makeChannel(id: "denied", parentID: "root", name: "Denied", myPermissions: EffectivePermissions(enter: false))
        let correctPassword = "correct-horse-battery"
        let wrongPassword = "wrong-pw-must-not-leak"

        let channelsJSON = try! JSONEncoder().encode(ChannelsResponse(channels: [root, vault, denied]))
        let serverInfoJSON = try! JSONEncoder().encode(
            MumboServerInfo(name: "Test", version: "1", protocolVersion: "1", livekitURL: "ws://localhost:7880", rootChannelID: "root", channelCount: 3)
        )
        let presenceJSON = try! JSONEncoder().encode(PresenceResponse(participants: []))

        let client = makeMockClient()
        let store = MumboSessionStore(
            userDefaults: defaults,
            presencePollInterval: .seconds(3600),
            eventStreamFactory: { _, _ in AsyncThrowingStream { $0.finish() } },
            apiClientFactory: { _ in client }
        )

        Issue296MockURLProtocol.handler = { request, body in
            let path = request.url?.path ?? ""
            if path == "/api/v1/server" {
                return (self.httpResponse(url: request.url!, status: 200), serverInfoJSON)
            }
            if path == "/api/v1/channels" {
                return (self.httpResponse(url: request.url!, status: 200), channelsJSON)
            }
            if path == "/api/v1/presence" {
                return (self.httpResponse(url: request.url!, status: 200), presenceJSON)
            }
            if path == "/api/v1/channels/vault/token" {
                let obj = (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:]
                let pw = obj["password"] as? String
                if pw == nil || pw?.isEmpty == true {
                    let err = #"{"error":{"code":"channel_password_required","message":"password required"}}"#.data(using: .utf8)!
                    return (self.httpResponse(url: request.url!, status: 403), err)
                }
                if pw != correctPassword {
                    let err = #"{"error":{"code":"invalid_channel_password","message":"invalid password"}}"#.data(using: .utf8)!
                    return (self.httpResponse(url: request.url!, status: 401), err)
                }
                let ok = try! JSONEncoder().encode(
                    JoinTokenResponse(url: "ws://localhost:7880", token: "jwt", channelID: "vault", roomName: "mumbo-vault", identity: "alice", displayName: "Alice", expiresAt: "2030-01-01T00:00:00Z")
                )
                return (self.httpResponse(url: request.url!, status: 200), ok)
            }
            if path == "/api/v1/channels/denied/token" {
                let err = #"{"error":{"code":"permission_denied","message":"channel enter permission denied by ACL"}}"#.data(using: .utf8)!
                return (self.httpResponse(url: request.url!, status: 403), err)
            }
            let ok = #"{"error":{"code":"not_found","message":"not found"}}"#.data(using: .utf8)!
            return (self.httpResponse(url: request.url!, status: 404), ok)
        }

        await store.connect(
            to: MumboServerBookmark(name: "Test", baseURLString: "http://127.0.0.1:8080", identity: "alice", displayName: "Alice"),
            autoJoinRoot: false
        )

        // 1. Background / non-user-initiated join MUST NOT open password prompt.
        await store.joinChannel(vault, isUserInitiated: false)
        XCTAssertNil(store.pendingPasswordPrompt)

        // 2. ACL 403 permission_denied MUST NOT open password prompt.
        await store.joinChannel(denied, isUserInitiated: true)
        XCTAssertNil(store.pendingPasswordPrompt)

        // 3. User-initiated join to password channel opens prompt.
        await store.joinChannel(vault, isUserInitiated: true)
        XCTAssertEqual(store.pendingPasswordPrompt?.channel.id, "vault")
        XCTAssertFalse(store.pendingPasswordPrompt?.isRetry ?? true)

        // 4. Wrong password (401) keeps prompt open with retry error and never echoes password.
        let wrongSuccess = await store.submitPendingChannelPassword(wrongPassword)
        XCTAssertFalse(wrongSuccess)
        XCTAssertEqual(store.pendingPasswordPrompt?.channel.id, "vault")
        XCTAssertTrue(store.pendingPasswordPrompt?.isRetry ?? false)
        XCTAssertFalse(store.pendingPasswordPrompt?.errorMessage?.contains(wrongPassword) ?? false)

        // 5. Correct password joins and clears prompt.
        let okSuccess = await store.submitPendingChannelPassword(correctPassword)
        XCTAssertTrue(okSuccess)
        XCTAssertNil(store.pendingPasswordPrompt)
        XCTAssertEqual(store.activeChannelID, "vault")
        XCTAssertFalse(store.toast?.message.contains(correctPassword) ?? false)

        await store.disconnectFromServer()
    }

    // MARK: - Server-URL-Scoped Pin & Hide + Parity with Rust `mumbo-core`

    @MainActor
    func testCanonicalServerURLScopesPinAndHideWithoutHostCollision() {
        let suiteName = "mumbo.test.issue296.pin.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let serverA = "https://voice.example.com:8443/team-a"
        let serverAEq = "HTTPS://VOICE.EXAMPLE.COM:8443/team-a/"
        let serverB = "https://voice.example.com:8443/team-b"
        let serverC = "https://voice.example.com:9443/team-a"

        prefs.setChannelPinned(serverURL: serverA, channelID: "music", pinned: true)
        prefs.setChannelHidden(serverURL: serverA, channelID: "secret", hidden: true)
        prefs.setChannelPinned(serverURL: serverB, channelID: "ops", pinned: true)

        // Equivalent URL matches.
        XCTAssertTrue(prefs.isChannelPinned(serverURL: serverAEq, channelID: "music"))
        XCTAssertTrue(prefs.isChannelHidden(serverURL: serverAEq, channelID: "secret"))

        // Different path or port on same host MUST NOT collide.
        XCTAssertFalse(prefs.isChannelPinned(serverURL: serverB, channelID: "music"))
        XCTAssertFalse(prefs.isChannelHidden(serverURL: serverB, channelID: "secret"))
        XCTAssertTrue(prefs.isChannelPinned(serverURL: serverB, channelID: "ops"))
        XCTAssertFalse(prefs.isChannelPinned(serverURL: serverC, channelID: "music"))

        // Reloading from UserDefaults preserves exact canonical keys.
        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertTrue(reloaded.isChannelPinned(serverURL: serverA, channelID: "music"))
        XCTAssertTrue(reloaded.isChannelHidden(serverURL: serverA, channelID: "secret"))
        XCTAssertTrue(reloaded.isChannelPinned(serverURL: serverB, channelID: "ops"))
        XCTAssertEqual(Set(reloaded.channelDisplayPreferencesByServer.keys), [serverA, serverB])
    }

    func testOrderWithPinAndHideMatchesRustParityFixture() {
        let channels = [
            makeChannel(id: "root", parentID: nil, name: "Root", position: 0),
            makeChannel(id: "general", parentID: "root", name: "General", position: 1),
            makeChannel(id: "music", parentID: "root", name: "Music", position: 2),
            makeChannel(id: "lofi", parentID: "music", name: "Lo-Fi", position: 0),
            makeChannel(id: "secret", parentID: "root", name: "Secret", position: 3),
            makeChannel(id: "secret-sub", parentID: "secret", name: "Secret Sub", position: 0),
            makeChannel(id: "alpha-pin", parentID: "root", name: "Alpha Pin", position: 2),
            makeChannel(id: "b-pin", parentID: "root", name: "alpha pin", position: 2),
        ]
        let pinned: Set<String> = ["music", "alpha-pin", "b-pin", "secret"]
        let hidden: Set<String> = ["secret"]

        let sections = MumboChannelNode.orderWithPinAndHide(
            channels: channels,
            pinnedIDs: pinned,
            hiddenIDs: hidden,
            showHidden: false
        )
        XCTAssertEqual(sections.pinned.map(\.id), ["alpha-pin", "b-pin", "music"])
        XCTAssertEqual(
            MumboChannelNode.flatten(sections.tree).map { "\($0.channel.id):\($0.depth)" },
            ["root:0", "lofi:1", "general:1"]
        )

        let withHidden = MumboChannelNode.orderWithPinAndHide(
            channels: channels,
            pinnedIDs: pinned,
            hiddenIDs: hidden,
            showHidden: true
        )
        XCTAssertEqual(withHidden.pinned.map(\.id), ["alpha-pin", "b-pin", "music", "secret"])
        XCTAssertEqual(
            MumboChannelNode.flatten(withHidden.tree).map(\.channel.id),
            ["root", "lofi", "secret-sub", "general"]
        )

        // Zero duplicates across pinned + tree.
        let allIDs = withHidden.pinned.map(\.id) + MumboChannelNode.flatten(withHidden.tree).map(\.channel.id)
        XCTAssertEqual(allIDs.count, Set(allIDs).count)
    }

    // MARK: - Restricted Markdown Safety

    func testRestrictedMarkdownEscapesHTMLAndBlocksUnsafeSchemes() {
        let raw = """
        # Welcome **Team**
        - Safe [Docs](https://mumbo.example/docs)
        - Bad [Click](javascript:alert(1))
        - Raw <script>alert('xss')</script> and <img src=x onerror=alert(1)>
        > Use `mumbo://voice.example`
        """
        let blocks = MumboRestrictedMarkdown.parse(raw)
        XCTAssertEqual(blocks.count, 5)

        // First block is heading with "Welcome " + bold "Team".
        XCTAssertEqual(blocks[0], .heading(level: 1, runs: [.text("Welcome "), .bold("Team")]))

        // Safe link preserved.
        XCTAssertEqual(
            blocks[1],
            .bullet(runs: [.text("Safe "), .link(label: "Docs", url: URL(string: "https://mumbo.example/docs")!)])
        )

        // Unsafe javascript: link downgraded to plain text label only.
        XCTAssertEqual(blocks[2], .bullet(runs: [.text("Bad Click")]))

        // Raw HTML remains literal escaped plain text.
        XCTAssertEqual(blocks[3], .bullet(runs: [.text("Raw <script>alert('xss')</script> and <img src=x onerror=alert(1)>")]))

        // Quote with inline code preserved.
        XCTAssertEqual(blocks[4], .quote(runs: [.text("Use "), .code("mumbo://voice.example")]))

        XCTAssertNil(MumboRestrictedMarkdown.sanitizeURL("data:text/html,<script>alert(1)</script>"))
        XCTAssertNil(MumboRestrictedMarkdown.sanitizeURL("file:///etc/passwd"))
        XCTAssertNotNil(MumboRestrictedMarkdown.sanitizeURL("https://example.com"))
        XCTAssertNotNil(MumboRestrictedMarkdown.sanitizeURL("mumbo://host/channel"))
    }
}
