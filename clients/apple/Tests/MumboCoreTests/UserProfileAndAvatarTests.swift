import Foundation
import XCTest
@testable import MumboCore

private final class Issue327MockURLProtocol: URLProtocol, @unchecked Sendable {
    nonisolated(unsafe) static var handler: ((URLRequest, Data) throws -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let body = Self.readBody(from: request)
        do {
            let (response, data) = try handler(request, body)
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

@MainActor
final class UserProfileAndAvatarTests: XCTestCase {
    private let baseURL = URL(string: "http://127.0.0.1:8090")!
    private var tempDirs: [URL] = []

    override func tearDown() {
        Issue327MockURLProtocol.handler = nil
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeTempDir() -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-profile-test-\(UUID().uuidString.lowercased())", isDirectory: true)
        tempDirs.append(dir)
        return dir
    }

    private func makeMockClient() -> MumboAPIClient {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Issue327MockURLProtocol.self]
        return MumboAPIClient(baseURL: baseURL, session: URLSession(configuration: config))
    }

    private func makeStore() -> (MumboSessionStore, String, MumboAvatarCache) {
        let suite = "mumbo.test.issue327.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        let prefs = MumboPreferencesStore(userDefaults: defaults)
        let client = makeMockClient()
        let cache = MumboAvatarCache(diskDirectory: makeTempDir())
        let store = MumboSessionStore(
            voiceTransport: MockVoiceTransport(),
            preferences: prefs,
            apiClientFactory: { _ in client },
            avatarCache: cache
        )
        return (store, suite, cache)
    }

    private func httpResponse(url: URL, status: Int, headers: [String: String] = ["Content-Type": "application/json"]) -> HTTPURLResponse {
        HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: headers)!
    }

    private func connectAndJoin(
        store: MumboSessionStore,
        identity: String = "alice",
        displayName: String = "Alice",
        token: String = "secret-join-jwt-327"
    ) async {
        Issue327MockURLProtocol.handler = { req, _ in
            let path = req.url?.path ?? ""
            if path.hasSuffix("/api/v1/server") {
                let json = #"{"name":"Test","version":"0.1.0","protocol_version":"1","livekit_url":"ws://localhost:7880","root_channel_id":"root","channel_count":1}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/channels") {
                let json = #"{"channels":[{"id":"root","parent_id":null,"name":"Root","description":"","position":0,"max_users":0,"room_name":"mumbo-root","created_at":"2026-12-25T00:00:00Z"}]}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/presence") {
                let json = """
                {"participants":[{"identity":"\(identity)","display_name":"\(displayName)","channel_id":"root","room_name":"mumbo-root","is_muted":false,"joined_at":"2026-12-25T00:00:00Z"}]}
                """
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/channels/root/token") {
                let json = """
                {"url":"ws://localhost:7880","token":"\(token)","channel_id":"root","room_name":"mumbo-root","identity":"\(identity)","display_name":"\(displayName)","expires_at":"2026-12-25T01:00:00Z"}
                """
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if path.hasSuffix("/api/v1/events") {
                return (self.httpResponse(url: req.url!, status: 404), Data(#"{"error":{"code":"not_found","message":"no sse"}}"#.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 200), Data("{}".utf8))
        }
        let bookmark = MumboServerBookmark(
            name: "Test",
            baseURLString: baseURL.absoluteString,
            identity: identity,
            displayName: displayName
        )
        await store.connect(to: bookmark, autoJoinRoot: true)
    }

    // MARK: - DTO & Validation

    func testUserProfileDTODecodesExactServerContract() throws {
        let json = """
        {
          "user_id": "alice",
          "display_name": "Alice Smith",
          "bio": "Hello **world**! https://mumbo.example",
          "has_avatar": true,
          "avatar_etag": "abcdef0123456789",
          "avatar_mime_type": "image/jpeg",
          "avatar_size_bytes": 4096,
          "updated_at": "2026-12-25T01:02:03Z"
        }
        """
        let profile = try JSONDecoder().decode(MumboUserProfile.self, from: Data(json.utf8))
        XCTAssertEqual(profile.userID, "alice")
        XCTAssertEqual(profile.displayName, "Alice Smith")
        XCTAssertTrue(profile.hasAvatar)
        XCTAssertEqual(profile.avatarETag, "abcdef0123456789")
        XCTAssertEqual(profile.avatarMIMEType, "image/jpeg")
        XCTAssertEqual(profile.avatarSizeBytes, 4096)
    }

    func testProfileValidationEnforcesBioBytesAndRejectsHTMLAndUnsafeSchemes() throws {
        // Valid Markdown passes.
        let valid = try MumboProfileValidation.validateBio("**Hi** `code` [docs](https://example.com)")
        XCTAssertEqual(valid, "**Hi** `code` [docs](https://example.com)")

        // Empty bio is allowed (clears bio).
        XCTAssertEqual(try MumboProfileValidation.validateBio(""), "")

        // Multibyte UTF-8 bio exceeding 2048 bytes fails even when character count < 2048.
        let cjk = String(repeating: "你", count: 700) // 2100 UTF-8 bytes
        XCTAssertThrowsError(try MumboProfileValidation.validateBio(cjk)) { error in
            XCTAssertEqual(error as? MumboProfileValidationError, .bioTooLarge(maxBytes: 2048, actualBytes: 2100))
        }

        // Raw HTML rejected.
        XCTAssertThrowsError(try MumboProfileValidation.validateBio("<script>alert(1)</script>")) { error in
            XCTAssertEqual(error as? MumboProfileValidationError, .disallowedRawHTML(field: "bio"))
        }

        // Dangerous URI schemes rejected.
        XCTAssertThrowsError(try MumboProfileValidation.validateBio("click javascript:alert(1)")) { error in
            XCTAssertEqual(error as? MumboProfileValidationError, .disallowedURIScheme(field: "bio"))
        }
        XCTAssertThrowsError(try MumboProfileValidation.validateBio("data:text/html,<svg/onload=alert(1)>")) { error in
            XCTAssertEqual(error as? MumboProfileValidationError, .disallowedRawHTML(field: "bio"))
        }

        // Path traversal / slash in user ID rejected.
        XCTAssertThrowsError(try MumboProfileValidation.validateUserID("../admin"))
        XCTAssertThrowsError(try MumboProfileValidation.validateUserID("a/b"))
        XCTAssertThrowsError(try MumboProfileValidation.validateUserID(".."))
    }

    // MARK: - API Client

    func testAPIClientRedactsBearerTokensAndFailsClosedWhenEmpty() async {
        let client = makeMockClient()
        do {
            _ = try await client.fetchUserProfile(userID: "alice", bearerToken: "   ")
            XCTFail("Expected 401 when bearer token is empty")
        } catch let MumboAPIError.httpError(code, _, _) {
            XCTAssertEqual(code, 401)
        } catch {
            XCTFail("Unexpected error: \(error)")
        }

        let secretToken = "ultra-secret-jwt-token-999"
        Issue327MockURLProtocol.handler = { req, _ in
            let body = #"{"error":{"code":"forbidden","message":"bad token \#(secretToken)"}}"#
            return (self.httpResponse(url: req.url!, status: 403), Data(body.utf8))
        }
        do {
            _ = try await client.adminResetUserBio(userID: "bob", reason: "spam", adminBearerToken: secretToken)
            XCTFail("Expected 403")
        } catch let MumboAPIError.httpError(code, _, message) {
            XCTAssertEqual(code, 403)
            XCTAssertFalse(message.contains(secretToken))
            XCTAssertTrue(message.contains("[redacted]"))
        } catch {
            XCTFail("Unexpected error: \(error)")
        }
    }

    func testAPIClientAvatarUploadConditionalGetDeleteAndAdminReset() async throws {
        let client = makeMockClient()
        let fakeJPEG = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10])
        var seenMethodsAndPaths: [String] = []
        var seenIfNoneMatch: String?
        var seenContentType: String?
        var seenAdminBody: Data?

        Issue327MockURLProtocol.handler = { req, body in
            let path = req.url?.path ?? ""
            seenMethodsAndPaths.append("\(req.httpMethod ?? "") \(path)")
            if req.httpMethod == "PUT" && path == "/api/v1/users/alice/avatar" {
                seenContentType = req.value(forHTTPHeaderField: "Content-Type")
                XCTAssertEqual(body, fakeJPEG)
                let json = #"{"user_id":"alice","content_type":"image/jpeg","etag":"\"etag-v1\"","size_bytes":6,"updated_at":"2026-12-25T01:00:00Z"}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if req.httpMethod == "GET" && path == "/api/v1/users/alice/avatar" {
                seenIfNoneMatch = req.value(forHTTPHeaderField: "If-None-Match")
                if seenIfNoneMatch == "\"etag-v1\"" {
                    return (self.httpResponse(url: req.url!, status: 304, headers: ["ETag": "\"etag-v1\""]), Data())
                }
                return (self.httpResponse(url: req.url!, status: 200, headers: ["Content-Type": "image/jpeg", "ETag": "\"etag-v1\""]), fakeJPEG)
            }
            if req.httpMethod == "DELETE" && path == "/api/v1/users/alice/avatar" {
                return (self.httpResponse(url: req.url!, status: 204), Data())
            }
            if req.httpMethod == "DELETE" && path == "/api/v1/admin/users/bob/bio" {
                seenAdminBody = body
                let json = #"{"user_id":"bob","had_bio":true,"profile":{"user_id":"bob","bio":"","has_avatar":false}}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 404), Data("{}".utf8))
        }

        // CRLF header injection in Content-Type is rejected outright (fail-closed),
        // both before and after a `;` parameter separator.
        for badMIME in ["image/jpeg\r\nX-Injected: 1", "image/jpeg;\r\nX-Injected: 1"] {
            do {
                _ = try await client.uploadUserAvatar(
                    userID: "alice",
                    data: fakeJPEG,
                    contentType: badMIME,
                    bearerToken: "tok"
                )
                XCTFail("Expected CRLF-injected MIME type to be rejected: \(badMIME)")
            } catch let error as MumboProfileValidationError {
                if case .unsupportedAvatarMIMEType = error {
                    // expected
                } else {
                    XCTFail("Unexpected validation error: \(error)")
                }
            }
        }

        let uploaded = try await client.uploadUserAvatar(
            userID: "alice",
            data: fakeJPEG,
            contentType: "image/jpeg; charset=binary",
            bearerToken: "tok"
        )
        XCTAssertEqual(uploaded.eTag, "\"etag-v1\"")
        XCTAssertEqual(seenContentType, "image/jpeg")

        let fresh = try await client.downloadUserAvatar(userID: "alice", bearerToken: "tok")
        XCTAssertEqual(fresh, .data(fakeJPEG, mimeType: "image/jpeg", eTag: "\"etag-v1\""))

        let revalidated = try await client.downloadUserAvatar(userID: "alice", bearerToken: "tok", ifNoneMatch: "\"etag-v1\"")
        XCTAssertEqual(revalidated, .notModified)

        try await client.deleteUserAvatar(userID: "alice", bearerToken: "tok")

        let reset = try await client.adminResetUserBio(userID: "bob", reason: "policy", adminBearerToken: "mod-tok")
        XCTAssertEqual(reset.userID, "bob")
        XCTAssertTrue(reset.hadBio)
        XCTAssertEqual(reset.profile.bio, "")
        XCTAssertNotNil(seenAdminBody)
        XCTAssertEqual(String(data: seenAdminBody!, encoding: .utf8), #"{"reason":"policy"}"#)

        XCTAssertEqual(seenMethodsAndPaths, [
            "PUT /api/v1/users/alice/avatar",
            "GET /api/v1/users/alice/avatar",
            "GET /api/v1/users/alice/avatar",
            "DELETE /api/v1/users/alice/avatar",
            "DELETE /api/v1/admin/users/bob/bio"
        ])
    }

    // MARK: - Disk + Memory ETag Cache & Isolation

    func testAvatarCachePersistsToDiskAndIsolatesByScopedDigest() {
        let dir = makeTempDir()
        let cache = MumboAvatarCache(diskDirectory: dir)
        let bytesA = Data([1, 2, 3, 4])
        let bytesB = Data([5, 6, 7, 8])

        // Length-prefixed digest prevents delimiter collisions.
        XCTAssertNotEqual(
            MumboAvatarCache.scopedDigest(serverKey: "a|b", identity: "c", targetUserID: "u"),
            MumboAvatarCache.scopedDigest(serverKey: "a", identity: "b|c", targetUserID: "u")
        )

        cache.set(targetUserID: "bob", data: bytesA, mimeType: "image/jpeg", eTag: "etag-a", serverKey: "srv1", identity: "alice")
        cache.set(targetUserID: "bob", data: bytesB, mimeType: "image/jpeg", eTag: "etag-b", serverKey: "srv1", identity: "carol")

        // Evict memory to prove disk fallback works with preserved ETag.
        cache.clearMemoryOnly()
        XCTAssertEqual(cache.cachedMemoryByteCount(), 0)
        XCTAssertGreaterThan(cache.cachedDiskByteCount(), 0)

        let hitA = cache.get(targetUserID: "bob", serverKey: "srv1", identity: "alice")
        XCTAssertEqual(hitA?.data, bytesA)
        XCTAssertEqual(hitA?.eTag, "\"etag-a\"")

        let hitB = cache.get(targetUserID: "bob", serverKey: "srv1", identity: "carol")
        XCTAssertEqual(hitB?.data, bytesB)
        XCTAssertEqual(hitB?.eTag, "\"etag-b\"")

        cache.clearAll()
        XCTAssertEqual(cache.cachedDiskByteCount(), 0)
        XCTAssertNil(cache.get(targetUserID: "bob", serverKey: "srv1", identity: "alice"))
    }

    // MARK: - SessionStore Integration

    func testSessionStoreRevalidatesAvatarWithETagAndClearsOnSameServerIdentitySwitch() async throws {
        let (store, suite, cache) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        await connectAndJoin(store: store, identity: "alice", displayName: "Alice", token: "tok-alice")

        let avatarBytes = Data([0xFF, 0xD8, 0xFF, 0xE0, 0xAA, 0xBB])
        var getAvatarCalls = 0
        var lastIfNoneMatch: String?

        Issue327MockURLProtocol.handler = { req, _ in
            if req.httpMethod == "GET" && req.url?.path == "/api/v1/users/bob/avatar" {
                getAvatarCalls += 1
                lastIfNoneMatch = req.value(forHTTPHeaderField: "If-None-Match")
                if lastIfNoneMatch == "\"sha-bob-1\"" {
                    return (self.httpResponse(url: req.url!, status: 304, headers: ["ETag": "\"sha-bob-1\""]), Data())
                }
                return (
                    self.httpResponse(
                        url: req.url!,
                        status: 200,
                        headers: ["Content-Type": "image/jpeg", "ETag": "\"sha-bob-1\""]
                    ),
                    avatarBytes
                )
            }
            if req.httpMethod == "GET" && req.url?.path == "/api/v1/users/bob/profile" {
                let json = #"{"user_id":"bob","display_name":"Bob","bio":"Hi","has_avatar":true,"avatar_etag":"sha-bob-1"}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 404), Data("{}".utf8))
        }

        // First load fetches 200 and stores in memory + disk cache.
        let first = try await store.loadUserAvatarData(userID: "bob")
        XCTAssertEqual(first, avatarBytes)
        XCTAssertEqual(getAvatarCalls, 1)
        XCTAssertNil(lastIfNoneMatch)

        // Second load without knownETag sends If-None-Match and receives 304.
        let second = try await store.loadUserAvatarData(userID: "bob")
        XCTAssertEqual(second, avatarBytes)
        XCTAssertEqual(getAvatarCalls, 2)
        XCTAssertEqual(lastIfNoneMatch, "\"sha-bob-1\"")

        // Third load with matching knownETag skips the network entirely.
        let third = try await store.loadUserAvatarData(userID: "bob", knownETag: "sha-bob-1")
        XCTAssertEqual(third, avatarBytes)
        XCTAssertEqual(getAvatarCalls, 2)

        _ = try await store.fetchUserProfile(userID: "bob")
        XCTAssertNotNil(store.userProfilesByID["bob"])
        XCTAssertGreaterThan(cache.cachedDiskByteCount(), 0)

        // Switching identity on the SAME server clears profiles, avatar versions, and disk+memory cache.
        let genBeforeSwitch = store.sessionScopeGeneration
        await connectAndJoin(store: store, identity: "carol", displayName: "Carol", token: "tok-carol")
        XCTAssertGreaterThan(store.sessionScopeGeneration, genBeforeSwitch)
        XCTAssertTrue(store.userProfilesByID.isEmpty)
        XCTAssertTrue(store.avatarVersionsByID.isEmpty)
        XCTAssertEqual(cache.cachedMemoryByteCount(), 0)
        XCTAssertEqual(cache.cachedDiskByteCount(), 0)
    }

    func testModeratorBioResetOnlyTargetsSpecifiedUser() async throws {
        let (store, suite, _) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        await connectAndJoin(store: store, identity: "alice", displayName: "Alice", token: "tok-alice")

        Issue327MockURLProtocol.handler = { req, _ in
            if req.httpMethod == "GET" && req.url?.path == "/api/v1/users/alice/profile" {
                let json = #"{"user_id":"alice","display_name":"Alice","bio":"Alice bio","has_avatar":false}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if req.httpMethod == "DELETE" && req.url?.path == "/api/v1/admin/users/bob/bio" {
                XCTAssertEqual(req.value(forHTTPHeaderField: "Authorization"), "Bearer mod-secret-token")
                let json = #"{"user_id":"bob","had_bio":true,"profile":{"user_id":"bob","display_name":"Bob","bio":"","has_avatar":false}}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            return (self.httpResponse(url: req.url!, status: 404), Data("{}".utf8))
        }

        _ = try await store.fetchUserProfile(userID: "alice")
        let res = try await store.resetUserBioAsModerator(
            userID: "bob",
            reason: "inappropriate",
            adminBearerToken: "mod-secret-token"
        )
        XCTAssertEqual(res.userID, "bob")
        XCTAssertEqual(store.userProfilesByID["bob"]?.bio, "")
        // Caller's own bio remains completely intact.
        XCTAssertEqual(store.userProfilesByID["alice"]?.bio, "Alice bio")
    }

    func testUploadAndDeleteSelfAvatarUpdateCacheAndProfile() async throws {
        let (store, suite, cache) = makeStore()
        defer { UserDefaults.standard.removePersistentDomain(forName: suite) }

        await connectAndJoin(store: store, identity: "alice", displayName: "Alice", token: "tok-alice")
        let jpeg = Data([0xFF, 0xD8, 0xFF, 0xE0, 0x11, 0x22])

        Issue327MockURLProtocol.handler = { req, _ in
            if req.httpMethod == "PUT" && req.url?.path == "/api/v1/users/alice/avatar" {
                let json = #"{"user_id":"alice","content_type":"image/jpeg","etag":"\"etag-up-1\"","size_bytes":6,"updated_at":"2026-12-25T02:00:00Z"}"#
                return (self.httpResponse(url: req.url!, status: 200), Data(json.utf8))
            }
            if req.httpMethod == "DELETE" && req.url?.path == "/api/v1/users/alice/avatar" {
                return (self.httpResponse(url: req.url!, status: 204), Data())
            }
            return (self.httpResponse(url: req.url!, status: 404), Data("{}".utf8))
        }

        let uploaded = try await store.uploadSelfAvatar(data: jpeg, contentType: "image/jpeg")
        XCTAssertEqual(uploaded.eTag, "\"etag-up-1\"")
        XCTAssertEqual(store.avatarVersionsByID["alice"], "\"etag-up-1\"")
        XCTAssertEqual(store.userProfilesByID["alice"]?.hasAvatar, true)
        XCTAssertGreaterThan(cache.cachedDiskByteCount(), 0)

        try await store.deleteSelfAvatar()
        XCTAssertNil(store.avatarVersionsByID["alice"])
        XCTAssertEqual(store.userProfilesByID["alice"]?.hasAvatar, false)
        XCTAssertEqual(cache.cachedDiskByteCount(), 0)
    }
}
