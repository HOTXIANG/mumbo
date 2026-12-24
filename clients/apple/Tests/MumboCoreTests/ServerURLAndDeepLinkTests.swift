import Foundation
import XCTest
@testable import MumboCore

final class ServerURLAndDeepLinkTests: XCTestCase {
    private let sentinelSecret = "super-secret-value-9f8e7d6c"
    private let sentinelJWT = "eyJhbGciOiJIUzI1NiJ9.secret-payload-body.signature-xyz"

    // MARK: - MumboServerURLNormalizer

    func testNormalizerCanonicalizesEquivalentURLs() throws {
        let variants = [
            "https://mumbo.example.com",
            "https://mumbo.example.com/",
            "https://mumbo.example.com///",
            "https://Mumbo.Example.COM:443/",
            "  https://MUMBO.example.com:443/?foo=bar#frag  "
        ]
        for raw in variants {
            XCTAssertEqual(
                try MumboServerURLNormalizer.canonicalKey(raw),
                "https://mumbo.example.com",
                "Failed for input: \(raw)"
            )
            XCTAssertEqual(
                try MumboServerURLNormalizer.normalize(raw).absoluteString,
                "https://mumbo.example.com"
            )
        }

        XCTAssertEqual(
            try MumboServerURLNormalizer.canonicalKey("HTTP://MUMBO.EXAMPLE.COM:80/"),
            "http://mumbo.example.com"
        )
    }

    func testNormalizerPreservesNonDefaultPortsPathPrefixesAndIPv6() throws {
        XCTAssertEqual(
            try MumboServerURLNormalizer.canonicalKey("https://mumbo.example.com:8443/Proxy/Team/?a=1#top"),
            "https://mumbo.example.com:8443/Proxy/Team"
        )
        XCTAssertEqual(
            try MumboServerURLNormalizer.canonicalKey("http://mumbo.example.com:8080/mumbo/"),
            "http://mumbo.example.com:8080/mumbo"
        )
        // Cross-scheme ports are non-default and must be kept.
        XCTAssertEqual(
            try MumboServerURLNormalizer.canonicalKey("http://mumbo.example.com:443"),
            "http://mumbo.example.com:443"
        )
        XCTAssertEqual(
            try MumboServerURLNormalizer.canonicalKey("https://mumbo.example.com:80"),
            "https://mumbo.example.com:80"
        )
        // IPv6 host normalization.
        XCTAssertEqual(
            try MumboServerURLNormalizer.canonicalKey("http://[::1]:80/api/"),
            "http://[::1]/api"
        )
        XCTAssertEqual(
            try MumboServerURLNormalizer.canonicalKey("https://[2001:DB8::1]:8443/voice/"),
            "https://[2001:db8::1]:8443/voice"
        )
    }

    func testNormalizerRejectsInvalidSchemesMissingHostsAndUserInfoWithoutLeaking() {
        XCTAssertThrowsError(try MumboServerURLNormalizer.canonicalKey("   ")) { error in
            XCTAssertEqual(error as? MumboServerURLNormalizationError, .emptyURL)
        }
        XCTAssertThrowsError(try MumboServerURLNormalizer.canonicalKey("ws://mumbo.example.com")) { error in
            XCTAssertEqual(error as? MumboServerURLNormalizationError, .unsupportedScheme)
        }
        XCTAssertThrowsError(try MumboServerURLNormalizer.canonicalKey("ftp://mumbo.example.com")) { error in
            XCTAssertEqual(error as? MumboServerURLNormalizationError, .unsupportedScheme)
        }
        XCTAssertThrowsError(try MumboServerURLNormalizer.canonicalKey("mumbo.example.com")) { error in
            XCTAssertEqual(error as? MumboServerURLNormalizationError, .unsupportedScheme)
        }
        XCTAssertThrowsError(try MumboServerURLNormalizer.canonicalKey("https://")) { error in
            XCTAssertEqual(error as? MumboServerURLNormalizationError, .missingHost)
        }
        XCTAssertThrowsError(try MumboServerURLNormalizer.canonicalKey("https:///proxy")) { error in
            XCTAssertEqual(error as? MumboServerURLNormalizationError, .missingHost)
        }
        XCTAssertThrowsError(try MumboServerURLNormalizer.canonicalKey("https://mumbo.example.com:0")) { error in
            XCTAssertEqual(error as? MumboServerURLNormalizationError, .invalidPort)
        }

        let userInfoInputs = [
            "https://alice:\(sentinelSecret)@mumbo.example.com",
            "https://\(sentinelSecret)@mumbo.example.com",
            "https://:\(sentinelSecret)@mumbo.example.com",
            "https://@mumbo.example.com"
        ]
        for input in userInfoInputs {
            XCTAssertThrowsError(try MumboServerURLNormalizer.canonicalKey(input)) { error in
                XCTAssertEqual(error as? MumboServerURLNormalizationError, .embeddedUserInfo)
                XCTAssertFalse(error.localizedDescription.contains(sentinelSecret))
            }
        }
    }

    func testRecentServerIDDeduplicatesEquivalentURLsAndSeparatesPathsAndPorts() {
        let idA = MumboServerURLNormalizer.recentServerID(
            identity: "  alice  ",
            baseURLString: "https://Mumbo.Example.com:443/"
        )
        let idB = MumboServerURLNormalizer.recentServerID(
            identity: "alice",
            baseURLString: "https://mumbo.example.com"
        )
        XCTAssertEqual(idA, idB)
        XCTAssertEqual(idA, "alice@https://mumbo.example.com")

        let idPath = MumboServerURLNormalizer.recentServerID(
            identity: "alice",
            baseURLString: "https://mumbo.example.com/team-a/"
        )
        let idPort = MumboServerURLNormalizer.recentServerID(
            identity: "alice",
            baseURLString: "https://mumbo.example.com:8443"
        )
        XCTAssertNotEqual(idA, idPath)
        XCTAssertNotEqual(idA, idPort)
        XCTAssertNotEqual(idPath, idPort)

        let idUserInfo = MumboServerURLNormalizer.recentServerID(
            identity: "alice",
            baseURLString: "https://alice:\(sentinelSecret)@mumbo.example.com"
        )
        XCTAssertEqual(idUserInfo, "alice@<invalid-userinfo>")
        XCTAssertFalse(idUserInfo.contains(sentinelSecret))

        let leakingFailureInputs = [
            "ws://alice:\(sentinelSecret)@mumbo.example.com",
            "https://alice:\(sentinelSecret)@bad host",
            "https://mumbo.example.com:0/?token=\(sentinelSecret)"
        ]
        for input in leakingFailureInputs {
            let derived = MumboServerURLNormalizer.recentServerID(identity: "alice", baseURLString: input)
            XCTAssertEqual(derived, "alice@<invalid-url>", "Unexpected fallback for input: \(input)")
            XCTAssertFalse(derived.contains(sentinelSecret), "Secret leaked for input: \(input)")
        }
    }

    // MARK: - MumboDeepLink

    func testDeepLinkParsesQueryServerAndHostPathForms() throws {
        let queryLink = try MumboDeepLink.parse(
            "mumbo://connect?server=https%3A%2F%2FMumbo.Example.com%3A8443%2Fproxy%2F&channel_id=team&channel_path=Voice%2FSquad&display_name=Alice"
        )
        XCTAssertEqual(queryLink.canonicalServerURL, "https://mumbo.example.com:8443/proxy")
        XCTAssertEqual(queryLink.serverURL.absoluteString, "https://mumbo.example.com:8443/proxy")
        XCTAssertEqual(queryLink.channelID, "team")
        XCTAssertEqual(queryLink.channelPath, "Voice/Squad")
        XCTAssertEqual(queryLink.displayName, "Alice")

        let hostLink = try MumboDeepLink.parse(
            "MUMBO://Mumbo.Example.com:443/mumbo/?channel_id=root"
        )
        XCTAssertEqual(hostLink.canonicalServerURL, "https://mumbo.example.com/mumbo")
        XCTAssertEqual(hostLink.channelID, "root")
        XCTAssertNil(hostLink.channelPath)
        XCTAssertNil(hostLink.displayName)

        let ipv6Link = try MumboDeepLink.parse("mumbo://[::1]:8443/api/?display_name=Bob")
        XCTAssertEqual(ipv6Link.canonicalServerURL, "https://[::1]:8443/api")
        XCTAssertEqual(ipv6Link.displayName, "Bob")
    }

    func testDeepLinkRejectsCredentialsUserInfoAndInvalidInputsWithoutLeaking() {
        let forbiddenKeys = ["token", "JWT", "Password", "secret", "API_KEY", "access_token"]
        for key in forbiddenKeys {
            let outer = "mumbo://connect?server=https://mumbo.example.com&\(key)=\(sentinelJWT)"
            XCTAssertThrowsError(try MumboDeepLink.parse(outer)) { error in
                XCTAssertEqual(
                    error as? MumboDeepLinkError,
                    .forbiddenCredentialParameter(name: key.lowercased())
                )
                XCTAssertFalse(error.localizedDescription.contains(sentinelJWT))
            }

            let nestedServer = "https://mumbo.example.com?\(key)=\(sentinelSecret)"
                .addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
            let nested = "mumbo://connect?server=\(nestedServer)"
            XCTAssertThrowsError(try MumboDeepLink.parse(nested)) { error in
                XCTAssertEqual(
                    error as? MumboDeepLinkError,
                    .forbiddenCredentialParameter(name: key.lowercased())
                )
                XCTAssertFalse(error.localizedDescription.contains(sentinelSecret))
            }

            let fragment = "mumbo://connect?server=https://mumbo.example.com#\(key)=\(sentinelSecret)"
            XCTAssertThrowsError(try MumboDeepLink.parse(fragment)) { error in
                XCTAssertEqual(
                    error as? MumboDeepLinkError,
                    .forbiddenCredentialParameter(name: key.lowercased())
                )
                XCTAssertFalse(error.localizedDescription.contains(sentinelSecret))
            }

            let hashRouterFragments = [
                "mumbo://connect?server=https://mumbo.example.com#/join?\(key)=\(sentinelSecret)",
                "mumbo://connect?server=https://mumbo.example.com#/join?foo=1&\(key)=\(sentinelSecret)"
            ]
            for hashFragment in hashRouterFragments {
                XCTAssertThrowsError(try MumboDeepLink.parse(hashFragment)) { error in
                    XCTAssertEqual(
                        error as? MumboDeepLinkError,
                        .forbiddenCredentialParameter(name: key.lowercased())
                    )
                    XCTAssertFalse(error.localizedDescription.contains(sentinelSecret))
                }
            }
        }

        // Empty credential parameter value must still be rejected.
        XCTAssertThrowsError(try MumboDeepLink.parse("mumbo://connect?server=https://mumbo.example.com&token=")) { error in
            XCTAssertEqual(error as? MumboDeepLinkError, .forbiddenCredentialParameter(name: "token"))
        }

        // Embedded userinfo in outer or nested server URL must be rejected without echoing secrets.
        let outerUserInfo = "mumbo://alice:\(sentinelSecret)@mumbo.example.com"
        XCTAssertThrowsError(try MumboDeepLink.parse(outerUserInfo)) { error in
            XCTAssertEqual(error as? MumboDeepLinkError, .embeddedUserInfo)
            XCTAssertFalse(error.localizedDescription.contains(sentinelSecret))
        }

        let innerUserInfo = "mumbo://connect?server=https://alice:\(sentinelSecret)@mumbo.example.com"
        XCTAssertThrowsError(try MumboDeepLink.parse(innerUserInfo)) { error in
            XCTAssertEqual(error as? MumboDeepLinkError, .embeddedUserInfo)
            XCTAssertFalse(error.localizedDescription.contains(sentinelSecret))
        }

        let emptyUserInfoLinks = [
            "mumbo://@mumbo.example.com",
            "mumbo://connect?server=https://@mumbo.example.com"
        ]
        for link in emptyUserInfoLinks {
            XCTAssertThrowsError(try MumboDeepLink.parse(link)) { error in
                XCTAssertEqual(error as? MumboDeepLinkError, .embeddedUserInfo)
            }
        }

        // Invalid schemes & missing server URL.
        XCTAssertThrowsError(try MumboDeepLink.parse("https://mumbo.example.com")) { error in
            XCTAssertEqual(error as? MumboDeepLinkError, .unsupportedScheme)
        }
        XCTAssertThrowsError(try MumboDeepLink.parse("mumbo://connect")) { error in
            XCTAssertEqual(error as? MumboDeepLinkError, .missingServerURL)
        }
        XCTAssertThrowsError(try MumboDeepLink.parse("mumbo://?channel_id=team")) { error in
            XCTAssertEqual(error as? MumboDeepLinkError, .missingServerURL)
        }
        XCTAssertThrowsError(try MumboDeepLink.parse("mumbo://connect?server=ftp://mumbo.example.com")) { error in
            XCTAssertEqual(error as? MumboDeepLinkError, .invalidServerURL(.unsupportedScheme))
        }
    }

    // MARK: - MumboDeepLinkAction

    func testDeepLinkActionDistinguishesConnectSwitchAndConfirm() throws {
        let link = try MumboDeepLink.parse(
            "mumbo://connect?server=https://mumbo.example.com:443/&channel_id=team&channel_path=Ops/Team"
        )

        XCTAssertEqual(
            MumboDeepLinkAction.resolveAction(for: link, activeServerURL: nil),
            .connectToServer(link)
        )
        XCTAssertEqual(
            MumboDeepLinkAction.resolveAction(for: link, activeServerURL: "   "),
            .connectToServer(link)
        )
        XCTAssertEqual(
            MumboDeepLinkAction.resolveAction(for: link, activeServerURL: "https://MUMBO.example.com/"),
            .switchChannel(channelID: "team", channelPath: "Ops/Team")
        )
        XCTAssertEqual(
            MumboDeepLinkAction.resolveAction(for: link, activeServerURL: "https://other.example.com:8443/"),
            .confirmServerSwitch(currentServerURL: "https://other.example.com:8443", target: link)
        )
    }

    // MARK: - MumboLatencyTier

    func testLatencyTierBoundaries() {
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: nil), .unreachable)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: -1), .unreachable)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: Int.min), .unreachable)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 0), .good)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 125), .good)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 126), .fair)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 250), .fair)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 251), .poor)
        XCTAssertEqual(MumboLatencyTier.classify(latencyMs: 9999), .poor)
    }

    // MARK: - MumboBookmarkOrdering

    func testBookmarkOrderingIsCaseInsensitiveAndDeterministic() {
        let id1 = UUID(uuidString: "00000000-0000-0000-0000-000000000001")!
        let id2 = UUID(uuidString: "00000000-0000-0000-0000-000000000002")!
        let id3 = UUID(uuidString: "00000000-0000-0000-0000-000000000003")!
        let id4 = UUID(uuidString: "00000000-0000-0000-0000-000000000004")!

        let bookmarks = [
            MumboServerBookmark(id: id4, name: "zulu", baseURLString: "https://z.example.com", identity: "a", displayName: "A"),
            MumboServerBookmark(id: id3, name: "Alpha", baseURLString: "https://b.example.com", identity: "a", displayName: "A"),
            MumboServerBookmark(id: id2, name: "alpha", baseURLString: "https://A.example.com:443/", identity: "a", displayName: "A"),
            MumboServerBookmark(id: id1, name: "ALPHA", baseURLString: "https://a.example.com", identity: "a", displayName: "A")
        ]

        let sorted = MumboBookmarkOrdering.sorted(bookmarks)
        XCTAssertEqual(sorted.map(\.id), [id1, id2, id3, id4])
    }

    // MARK: - MumboServerPingTracker

    func testPingTrackerGuardsAgainstStaleDuplicateCanceledAndURLChangedResponses() {
        var tracker = MumboServerPingTracker()
        let idA = UUID()
        let idB = UUID()

        // First ping replaced by a second ping before completing.
        let gen1 = tracker.beginPing(for: idA, urlKey: "https://a.example.com")
        let gen2 = tracker.beginPing(for: idA, urlKey: "https://a.example.com")
        XCTAssertNotEqual(gen1, gen2)

        XCTAssertFalse(tracker.completePing(id: idA, generation: gen1, latencyMs: 50))
        XCTAssertFalse(tracker.failPing(id: idA, generation: gen1))
        XCTAssertNil(tracker.latencyMs(for: idA))
        XCTAssertFalse(tracker.isFailed(for: idA))

        // Valid completion for gen2 succeeds once; duplicate completion is discarded.
        XCTAssertTrue(tracker.completePing(id: idA, generation: gen2, latencyMs: 42, urlKey: "https://A.EXAMPLE.COM:443/"))
        XCTAssertEqual(tracker.latencyMs(for: idA), 42)
        XCTAssertEqual(tracker.latencyTier(for: idA), .good)
        XCTAssertFalse(tracker.completePing(id: idA, generation: gen2, latencyMs: 999))
        XCTAssertEqual(tracker.latencyMs(for: idA), 42)

        // Editing the URL clears previous latency and rejects mismatched urlKey completions.
        let gen3 = tracker.beginPing(for: idA, urlKey: "https://a-new.example.com")
        XCTAssertNil(tracker.latencyMs(for: idA))
        XCTAssertFalse(tracker.completePing(id: idA, generation: gen3, latencyMs: 10, urlKey: "https://a.example.com"))
        XCTAssertNil(tracker.latencyMs(for: idA))
        XCTAssertTrue(tracker.failPing(id: idA, generation: gen3, urlKey: "https://a-new.example.com"))
        XCTAssertTrue(tracker.isFailed(for: idA))
        XCTAssertEqual(tracker.latencyTier(for: idA), .unreachable)

        // Negative latency records unreachable/failed state.
        let genNeg = tracker.beginPing(for: idA, urlKey: "https://a-new.example.com")
        XCTAssertTrue(tracker.completePing(id: idA, generation: genNeg, latencyMs: -5))
        XCTAssertTrue(tracker.isFailed(for: idA))
        XCTAssertNil(tracker.latencyMs(for: idA))

        // cancel(id:) discards in-flight completion and clears state.
        let genCancel = tracker.beginPing(for: idA, urlKey: "https://a-new.example.com")
        tracker.cancel(id: idA)
        XCTAssertFalse(tracker.completePing(id: idA, generation: genCancel, latencyMs: 20))
        XCTAssertNil(tracker.latencyMs(for: idA))
        XCTAssertFalse(tracker.isFailed(for: idA))

        // cancelAll() discards all in-flight completions.
        let genB = tracker.beginPing(for: idB, urlKey: "https://b.example.com")
        let genA2 = tracker.beginPing(for: idA, urlKey: "https://a-new.example.com")
        tracker.cancelAll()
        XCTAssertFalse(tracker.completePing(id: idB, generation: genB, latencyMs: 15))
        XCTAssertFalse(tracker.failPing(id: idA, generation: genA2))
        XCTAssertTrue(tracker.latenciesByID.isEmpty)
        XCTAssertTrue(tracker.failedIDs.isEmpty)
    }

    // MARK: - MumboWidgetServerSummary

    func testWidgetServerSummaryRoundTripsAndExcludesSensitiveFields() throws {
        let bookmark = MumboServerBookmark(
            id: UUID(uuidString: "11111111-2222-3333-4444-555555555555")!,
            name: "Guild HQ",
            baseURLString: "https://Mumbo.Example.com:443/team/?token=\(sentinelSecret)",
            identity: "secret-identity",
            displayName: "Secret Display Name"
        )

        let summary = try MumboWidgetServerSummary(bookmark: bookmark, isPinned: true)
        XCTAssertEqual(summary.id, bookmark.id)
        XCTAssertEqual(summary.name, "Guild HQ")
        XCTAssertEqual(summary.canonicalURL, "https://mumbo.example.com/team")
        XCTAssertTrue(summary.isPinned)

        let data = try JSONEncoder().encode(summary)
        let jsonObject = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(Set(jsonObject.keys), Set(["id", "name", "canonicalURL", "isPinned"]))

        let jsonString = String(data: data, encoding: .utf8) ?? ""
        XCTAssertFalse(jsonString.contains("secret-identity"))
        XCTAssertFalse(jsonString.contains("Secret Display Name"))
        XCTAssertFalse(jsonString.contains(sentinelSecret))

        let decoded = try JSONDecoder().decode(MumboWidgetServerSummary.self, from: data)
        XCTAssertEqual(decoded, summary)
    }

    // MARK: - Dual-Track Golden Vectors (Synced with Rust mumbo-core & Web)

    func testDualTrackGoldenDeepLinkVectors() throws {
        struct ValidVector {
            let input: String
            let expectedServer: String
            let expectedChannelID: String?
            let expectedInvite: String?
            let expectedDisplayName: String?
        }

        let validVectors: [ValidVector] = [
            ValidVector(
                input: "mumbo://join?server=https%3A%2F%2Fvoice.mumbo.example%3A443%2F&channel=team&invite=inv-123",
                expectedServer: "https://voice.mumbo.example",
                expectedChannelID: "team",
                expectedInvite: "inv-123",
                expectedDisplayName: nil
            ),
            ValidVector(
                input: "mumbo://join?server=https://Mumbo.Example.com:8443/proxy/&channel_id=ops&invite=alpha9",
                expectedServer: "https://mumbo.example.com:8443/proxy",
                expectedChannelID: "ops",
                expectedInvite: "alpha9",
                expectedDisplayName: nil
            ),
            ValidVector(
                input: "https://voice.mumbo.example/join?channel=general&invite=code-42",
                expectedServer: "https://voice.mumbo.example",
                expectedChannelID: "general",
                expectedInvite: "code-42",
                expectedDisplayName: nil
            ),
            ValidVector(
                input: "https://Mumbo.Example.com:443/join/?channel_id=lobby&display_name=Alice",
                expectedServer: "https://mumbo.example.com",
                expectedChannelID: "lobby",
                expectedInvite: nil,
                expectedDisplayName: "Alice"
            ),
            ValidVector(
                input: "https://voice.mumbo.example:8443/team/join?channel=raid&invite=r7",
                expectedServer: "https://voice.mumbo.example:8443/team",
                expectedChannelID: "raid",
                expectedInvite: "r7",
                expectedDisplayName: nil
            ),
            ValidVector(
                input: "http://127.0.0.1:8080/join?channel=root",
                expectedServer: "http://127.0.0.1:8080",
                expectedChannelID: "root",
                expectedInvite: nil,
                expectedDisplayName: nil
            ),
            ValidVector(
                input: "https://voice.mumbo.example/join?channel=primary&channel_id=legacy",
                expectedServer: "https://voice.mumbo.example",
                expectedChannelID: "primary",
                expectedInvite: nil,
                expectedDisplayName: nil
            )
        ]

        for vector in validVectors {
            let parsed = try MumboDeepLink.parse(vector.input)
            XCTAssertEqual(parsed.canonicalServerURL, vector.expectedServer, "server mismatch for \(vector.input)")
            XCTAssertEqual(parsed.channelID, vector.expectedChannelID, "channel mismatch for \(vector.input)")
            XCTAssertEqual(parsed.invite, vector.expectedInvite, "invite mismatch for \(vector.input)")
            XCTAssertEqual(parsed.displayName, vector.expectedDisplayName, "displayName mismatch for \(vector.input)")
        }

        let rejectedVectors: [String] = [
            "mumbo://join?server=https://voice.mumbo.example&channel=team&password=\(sentinelSecret)",
            "mumbo://join?server=https://voice.mumbo.example&channel=team&token=\(sentinelJWT)",
            "mumbo://join?server=https://voice.mumbo.example&channel=team&jwt=\(sentinelJWT)",
            "mumbo://join?server=https://voice.mumbo.example&channel=team&secret=\(sentinelSecret)",
            "https://voice.mumbo.example/join?channel=team&password=\(sentinelSecret)",
            "https://voice.mumbo.example/join?channel=team&token=\(sentinelJWT)",
            "https://voice.mumbo.example/join?channel=team#jwt=\(sentinelJWT)",
            "https://voice.mumbo.example/join?channel=team#/join?%73ecret=\(sentinelSecret)",
            "https://voice.mumbo.example/join?channel=team&refresh_token=\(sentinelSecret)",
            "https://voice.mumbo.example/join?channel=team&api_secret=\(sentinelSecret)",
            "https://voice.mumbo.example/join?channel=team&id_token=\(sentinelJWT)",
            "https://voice.mumbo.example/join?channel=team&client_secret=\(sentinelSecret)",
            "mumbo://user:\(sentinelSecret)@voice.mumbo.example/join?channel=team",
            "https://user:\(sentinelSecret)@voice.mumbo.example/join?channel=team",
            "https://@voice.mumbo.example/join?channel=team",
            "mumbo://join?server=https://user:\(sentinelSecret)@voice.mumbo.example&channel=team",
            "mumbo://join",
            "https://voice.mumbo.example/other?channel=team"
        ]

        for raw in rejectedVectors {
            XCTAssertThrowsError(try MumboDeepLink.parse(raw), "expected rejection for \(raw)") { error in
                XCTAssertFalse(error.localizedDescription.contains(sentinelSecret))
                XCTAssertFalse(error.localizedDescription.contains(sentinelJWT))
            }
        }
    }

    func testMakeJoinURLAndUniversalJoinURLRoundTrip() throws {
        let custom = try MumboDeepLink.makeJoinURL(
            serverURL: "https://Mumbo.Example.com:8443/proxy/",
            channelID: "ops",
            invite: "inv-42"
        )
        let parsedCustom = try MumboDeepLink.parse(custom)
        XCTAssertEqual(parsedCustom.canonicalServerURL, "https://mumbo.example.com:8443/proxy")
        XCTAssertEqual(parsedCustom.channelID, "ops")
        XCTAssertEqual(parsedCustom.invite, "inv-42")
        XCTAssertTrue(custom.absoluteString.hasPrefix("mumbo://join?"))

        let universal = try MumboDeepLink.makeUniversalJoinURL(
            serverURL: "https://Mumbo.Example.com:443/proxy/",
            channelID: "ops",
            invite: "inv-42"
        )
        let parsedUniversal = try MumboDeepLink.parse(universal)
        XCTAssertEqual(parsedUniversal.canonicalServerURL, "https://mumbo.example.com/proxy")
        XCTAssertEqual(parsedUniversal.channelID, "ops")
        XCTAssertEqual(parsedUniversal.invite, "inv-42")
        XCTAssertTrue(universal.absoluteString.hasPrefix("https://mumbo.example.com/proxy/join?"))
    }
}
