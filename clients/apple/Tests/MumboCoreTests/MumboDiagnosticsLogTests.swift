import Foundation
import XCTest
@testable import MumboCore

final class MumboDiagnosticsLogTests: XCTestCase {
    // Clearly synthetic secret fixtures (never real credentials).
    private static let fakeJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJmYWtlLXVzZXIiLCJyb29tIjoibXVtYm8tZGV2In0.ZmFrZS1zaWduYXR1cmU"
    private static let fakeBearer = "fake-opaque-bearer-token-999"
    private static let fakePassword = "fake-password-fixture-42"
    private static let fakeSecret = "fake-secret-fixture-77"
    private static let fakeAPIKey = "fake-api-key-fixture-11"
    private static let fakeMCPAuth = "fake-mcp-auth-fixture-88"
    private static let fakeLiveKitSecret = "fake-livekit-secret-fixture-55"

    func testLogLevelOrderingAndCaseInsensitiveParsing() throws {
        let ordered = MumboLogLevel.allCases
        XCTAssertEqual(ordered, [.verbose, .debug, .info, .warning, .error])
        for i in 0..<(ordered.count - 1) {
            XCTAssertLessThan(ordered[i], ordered[i + 1])
        }

        XCTAssertEqual(MumboLogLevel(parsing: "VERBOSE"), .verbose)
        XCTAssertEqual(MumboLogLevel(parsing: " Debug "), .debug)
        XCTAssertEqual(MumboLogLevel(parsing: "iNfO"), .info)
        XCTAssertEqual(MumboLogLevel(parsing: "WARNING\n"), .warning)
        XCTAssertEqual(MumboLogLevel(parsing: "error"), .error)

        XCTAssertNil(MumboLogLevel(parsing: ""))
        XCTAssertNil(MumboLogLevel(parsing: "trace"))
        XCTAssertNil(MumboLogLevel(parsing: "warn"))
        XCTAssertNil(MumboLogLevel(parsing: "fatal"))

        let encoded = try JSONEncoder().encode(MumboLogLevel.warning)
        XCTAssertEqual(String(data: encoded, encoding: .utf8), "\"warning\"")
        let decoded = try JSONDecoder().decode(MumboLogLevel.self, from: Data("\"WARNING\"".utf8))
        XCTAssertEqual(decoded, .warning)
        XCTAssertThrowsError(try JSONDecoder().decode(MumboLogLevel.self, from: Data("\"nope\"".utf8)))
    }

    func testPolicyPrecedenceEnvironmentOverLocalOverDefault() {
        let policy = MumboLogPolicy(
            defaultLevel: .info,
            localDefaultLevel: .debug,
            localCategoryOverrides: [
                .audio: .verbose,
                .network: .warning,
                .ui: .error
            ],
            environment: [
                "MUMBO_LOG_LEVEL": " warning ",
                "MUMBO_LOG_CATEGORY_AUDIO": "ERROR",
                "MUMBO_LOG_CATEGORY_SESSION": "invalid-value"
            ]
        )

        // Env per-category overrides env global and local per-category.
        XCTAssertEqual(policy.effectiveLevel(for: .audio), .error)
        // Invalid env per-category falls back to valid env global.
        XCTAssertEqual(policy.effectiveLevel(for: .session), .warning)
        // Env global overrides local default and local per-category.
        XCTAssertEqual(policy.effectiveLevel(for: .ui), .warning)
        XCTAssertEqual(policy.effectiveLevel(for: .transport), .warning)
        XCTAssertFalse(policy.shouldLog(level: .info, category: .transport))
        XCTAssertTrue(policy.shouldLog(level: .warning, category: .transport))

        // Without env overrides, local category overrides local default.
        let localOnly = MumboLogPolicy(
            defaultLevel: .error,
            localDefaultLevel: .info,
            localCategoryOverrides: [.rack: .debug],
            environment: ["MUMBO_LOG_LEVEL": "bogus"]
        )
        XCTAssertEqual(localOnly.effectiveLevel(for: .rack), .debug)
        XCTAssertEqual(localOnly.effectiveLevel(for: .mcp), .info)

        // Without env or local overrides, falls back to defaultLevel.
        let defaultOnly = MumboLogPolicy(defaultLevel: .warning, environment: [:])
        for category in MumboLogCategory.allCases {
            XCTAssertEqual(defaultOnly.effectiveLevel(for: category), .warning)
        }
    }

    func testRingBufferCapacityEvictionFilteringAndMonotonicSequenceIDs() {
        final class TestClock: @unchecked Sendable {
            private let lock = NSLock()
            private let baseDate = Date(timeIntervalSince1970: 1_700_000_000)
            private var tick: TimeInterval = 0

            func next() -> Date {
                lock.lock()
                defer { lock.unlock() }
                tick += 1
                return baseDate.addingTimeInterval(tick)
            }
        }
        let clock = TestClock()
        let buffer = MumboDiagnosticsLogBuffer(
            capacity: 3,
            policy: MumboLogPolicy(defaultLevel: .verbose),
            timestampProvider: { clock.next() }
        )

        XCTAssertEqual(MumboDiagnosticsLogBuffer(capacity: 0).capacity, 1)

        buffer.log(level: .verbose, category: .ui, message: "msg-1")
        buffer.log(level: .debug, category: .audio, message: "msg-2")
        buffer.log(level: .info, category: .audio, message: "msg-3")
        buffer.log(level: .warning, category: .network, message: "msg-4")
        buffer.log(level: .error, category: .audio, message: "msg-5")

        XCTAssertEqual(buffer.count, 3)
        let all = buffer.entries()
        XCTAssertEqual(all.map(\.message), ["msg-3", "msg-4", "msg-5"])
        XCTAssertEqual(all.map(\.sequenceID), [3, 4, 5])

        let minWarn = buffer.entries(minLevel: .warning)
        XCTAssertEqual(minWarn.map(\.message), ["msg-4", "msg-5"])

        let audioOnly = buffer.entries(category: .audio)
        XCTAssertEqual(audioOnly.map(\.message), ["msg-3", "msg-5"])

        let limited = buffer.entries(limit: 2)
        XCTAssertEqual(limited.map(\.message), ["msg-4", "msg-5"])

        let zeroLimited = buffer.entries(limit: 0)
        XCTAssertTrue(zeroLimited.isEmpty)

        buffer.clear()
        XCTAssertEqual(buffer.count, 0)
        XCTAssertTrue(buffer.entries().isEmpty)

        let afterClear = buffer.log(level: .info, category: .session, message: "after-clear")
        XCTAssertEqual(afterClear?.sequenceID, 6)
    }

    func testBufferPolicyFilteringAndResetPolicy() {
        let initialPolicy = MumboLogPolicy(defaultLevel: .warning)
        let buffer = MumboDiagnosticsLogBuffer(capacity: 8, policy: initialPolicy)

        XCTAssertNil(buffer.log(level: .info, category: .session, message: "dropped"))
        XCTAssertEqual(buffer.count, 0)

        buffer.setPolicy(MumboLogPolicy(defaultLevel: .verbose))
        XCTAssertNotNil(buffer.log(level: .verbose, category: .session, message: "kept"))
        XCTAssertEqual(buffer.count, 1)

        buffer.resetPolicy()
        XCTAssertEqual(buffer.policy, initialPolicy)
        XCTAssertNil(buffer.log(level: .debug, category: .session, message: "dropped-again"))
        XCTAssertEqual(buffer.count, 1)
    }

    func testRedactorScrubsInlinePatternsAndSensitiveMetadata() {
        let rawMessage = [
            "jwt=\(Self.fakeJWT)",
            "Authorization: Bearer \(Self.fakeBearer)",
            "password=\(Self.fakePassword)",
            "secret=\"\(Self.fakeSecret)\"",
            "token='single-quote-fixture'",
            "LIVEKIT_API_SECRET=\(Self.fakeLiveKitSecret)",
            "MUMBO_MCP_AUTH_TOKEN=\(Self.fakeMCPAuth)",
            "api_key=\(Self.fakeAPIKey)",
            "room=mumbo-general",
            "latency_ms=24"
        ].joined(separator: " ")

        let redacted = MumboLogRedactor.redactMessage(rawMessage)
        for secret in [
            Self.fakeJWT,
            Self.fakeBearer,
            Self.fakePassword,
            Self.fakeSecret,
            "single-quote-fixture",
            Self.fakeLiveKitSecret,
            Self.fakeMCPAuth,
            Self.fakeAPIKey
        ] {
            XCTAssertFalse(redacted.contains(secret), "Secret leaked in message: \(secret)")
        }
        XCTAssertTrue(redacted.contains("Authorization: Bearer <redacted>"))
        XCTAssertTrue(redacted.contains("secret=\"<redacted>\""))
        XCTAssertTrue(redacted.contains("token='<redacted>'"))
        XCTAssertTrue(redacted.contains("room=mumbo-general"))
        XCTAssertTrue(redacted.contains("latency_ms=24"))

        // Idempotent when applied twice.
        XCTAssertEqual(MumboLogRedactor.redactMessage(redacted), redacted)

        // Handles emoji / multibyte Unicode safely.
        let unicodeMessage = "🎙️ joined channel-音乐 token=\(Self.fakeBearer) ok=true"
        let unicodeRedacted = MumboLogRedactor.redactMessage(unicodeMessage)
        XCTAssertFalse(unicodeRedacted.contains(Self.fakeBearer))
        XCTAssertTrue(unicodeRedacted.contains("🎙️ joined channel-音乐 token=<redacted> ok=true"))

        // JSON-like fragments inside messages.
        let jsonFragment = "{\"password\": \"\(Self.fakePassword)\", \"channel\": \"general\"}"
        let redactedJSON = MumboLogRedactor.redactMessage(jsonFragment)
        XCTAssertFalse(redactedJSON.contains(Self.fakePassword))
        XCTAssertTrue(redactedJSON.contains("\"password\": \"<redacted>\""))
        XCTAssertTrue(redactedJSON.contains("\"channel\": \"general\""))

        // Sensitive dictionary keys (case-insensitive & hyphen/underscore normalized).
        let rawMetadata: [String: String] = [
            "token": "raw-tok",
            "JWT": Self.fakeJWT,
            "Password": Self.fakePassword,
            "SECRET": Self.fakeSecret,
            "Authorization": "Bearer \(Self.fakeBearer)",
            "api_key": Self.fakeAPIKey,
            "apikey": "raw-apikey",
            "access_token": "raw-access",
            "refresh-token": "raw-refresh",
            "LIVEKIT_API_SECRET": Self.fakeLiveKitSecret,
            "MUMBO_MCP_AUTH_TOKEN": Self.fakeMCPAuth,
            "detail": "seen Bearer \(Self.fakeBearer)",
            "channel_id": "general",
            "token_count": "12",
            "identity": "alice"
        ]
        let sanitizedMeta = MumboLogRedactor.redactMetadata(rawMetadata)
        for key in [
            "token", "JWT", "Password", "SECRET", "Authorization",
            "api_key", "apikey", "access_token", "refresh-token",
            "LIVEKIT_API_SECRET", "MUMBO_MCP_AUTH_TOKEN"
        ] {
            XCTAssertEqual(sanitizedMeta[key], "<redacted>", "Key not redacted: \(key)")
        }
        XCTAssertEqual(sanitizedMeta["detail"], "seen Bearer <redacted>")
        XCTAssertEqual(sanitizedMeta["channel_id"], "general")
        XCTAssertEqual(sanitizedMeta["token_count"], "12")
        XCTAssertEqual(sanitizedMeta["identity"], "alice")
    }

    func testBufferRedactsBeforeStorage() {
        let buffer = MumboDiagnosticsLogBuffer(
            capacity: 10,
            policy: MumboLogPolicy(defaultLevel: .debug)
        )

        let entry = buffer.log(
            level: .info,
            category: .security,
            message: "Connecting with Bearer \(Self.fakeBearer) and jwt \(Self.fakeJWT)",
            metadata: [
                "mumbo_mcp_auth_token": Self.fakeMCPAuth,
                "livekit_api_secret": Self.fakeLiveKitSecret,
                "channel_id": "lobby"
            ]
        )

        XCTAssertNotNil(entry)
        let stored = buffer.entries()
        XCTAssertEqual(stored.count, 1)
        let first = stored[0]
        XCTAssertFalse(first.message.contains(Self.fakeBearer))
        XCTAssertFalse(first.message.contains(Self.fakeJWT))
        XCTAssertEqual(first.metadata["mumbo_mcp_auth_token"], "<redacted>")
        XCTAssertEqual(first.metadata["livekit_api_secret"], "<redacted>")
        XCTAssertEqual(first.metadata["channel_id"], "lobby")
    }

    func testExporterProducesValidJSONLAndReadablePlainTextWithoutSecrets() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_766_595_600)
        let exporter = MumboDiagnosticsExporter(
            platform: "macos",
            appVersion: "1.2.3",
            timestampProvider: { fixedDate }
        )

        // Include both a buffered entry and a raw unredacted entry to verify defense-in-depth.
        let unredactedEntry = MumboLogEntry(
            sequenceID: 42,
            timestampISO8601: "2026-12-24T17:00:00.000Z",
            level: .warning,
            category: .network,
            message: "Retry url=ws://127.0.0.1:7880?token=\(Self.fakeBearer)\npassword=\(Self.fakePassword)",
            metadata: [
                "authorization": "Bearer \(Self.fakeJWT)",
                "channel_id": "root"
            ]
        )
        let cleanEntry = MumboLogEntry(
            sequenceID: 43,
            timestampISO8601: "2026-12-24T17:00:01.000Z",
            level: .info,
            category: .session,
            message: "Connected cleanly",
            metadata: ["identity": "alice"]
        )

        let jsonl = try exporter.exportJSONL(entries: [unredactedEntry, cleanEntry])
        let jsonLines = jsonl.split(separator: "\n", omittingEmptySubsequences: true)
        XCTAssertEqual(jsonLines.count, 3)

        let header = try JSONDecoder().decode(
            MumboDiagnosticsHeader.self,
            from: Data(jsonLines[0].utf8)
        )
        XCTAssertEqual(header.platform, "macos")
        XCTAssertEqual(header.appVersion, "1.2.3")
        XCTAssertEqual(header.entryCount, 2)
        XCTAssertFalse(header.exportedAt.isEmpty)

        let exported1 = try JSONDecoder().decode(
            MumboLogEntry.self,
            from: Data(jsonLines[1].utf8)
        )
        let exported2 = try JSONDecoder().decode(
            MumboLogEntry.self,
            from: Data(jsonLines[2].utf8)
        )
        XCTAssertEqual(exported1.sequenceID, 42)
        XCTAssertEqual(exported1.metadata["authorization"], "<redacted>")
        XCTAssertEqual(exported1.metadata["channel_id"], "root")
        XCTAssertEqual(exported2, cleanEntry)

        let plainText = exporter.exportPlainText(entries: [unredactedEntry, cleanEntry])
        XCTAssertTrue(plainText.contains("Platform: macos"))
        XCTAssertTrue(plainText.contains("App Version: 1.2.3"))
        XCTAssertTrue(plainText.contains("Entry Count: 2"))
        XCTAssertTrue(plainText.contains("#42 [2026-12-24T17:00:00.000Z] [WARNING] [network]"))
        XCTAssertTrue(plainText.contains("channel_id=root"))
        XCTAssertTrue(plainText.contains("#43 [2026-12-24T17:00:01.000Z] [INFO] [session] Connected cleanly"))
        // Embedded newline in entry #42 is flattened in plain text.
        XCTAssertEqual(plainText.split(separator: "\n").count, 8)

        for output in [jsonl, plainText] {
            XCTAssertFalse(output.contains(Self.fakeBearer))
            XCTAssertFalse(output.contains(Self.fakeJWT))
            XCTAssertFalse(output.contains(Self.fakePassword))
        }
    }

    func testBuiltInRedactorRegexesCompileAndInvalidPatternReturnsNilWithoutTrapping() {
        XCTAssertTrue(MumboLogRedactor.allBuiltInPatternsCompiled)
        XCTAssertNil(MumboLogRedactor.makeRegex("[unclosed"))
    }

    func testRedactorScrubsPeerIDAndMessageBodiesWhilePreservingAllowedKeys() {
        let rawMessage = [
            "peer_id=peer-abc-123",
            "dm_body=\"hello secret dm\"",
            "message_body='another secret body'",
            "\"body\": \"json body text\"",
            "content=\"inline content text\"",
            "channel_id=lobby",
            "token_count=7",
            "identity=alice"
        ].joined(separator: " ")

        let redacted = MumboLogRedactor.redactMessage(rawMessage)
        for forbidden in ["peer-abc-123", "hello secret dm", "another secret body", "json body text", "inline content text"] {
            XCTAssertFalse(redacted.contains(forbidden), "Sensitive value leaked: \(forbidden)")
        }
        XCTAssertTrue(redacted.contains("channel_id=lobby"))
        XCTAssertTrue(redacted.contains("token_count=7"))
        XCTAssertTrue(redacted.contains("identity=alice"))
        // Idempotent when applied twice.
        XCTAssertEqual(MumboLogRedactor.redactMessage(redacted), redacted)

        let metadata: [String: String] = [
            "peer_id": "peer-xyz-999",
            "dm_body": "private dm payload",
            "message_body": "private chat payload",
            "body": "private generic body",
            "content": "private generic content",
            "channel_id": "general",
            "token_count": "12",
            "identity": "alice"
        ]
        let safeMeta = MumboLogRedactor.redactMetadata(metadata)
        for key in ["peer_id", "dm_body", "message_body", "body", "content"] {
            XCTAssertEqual(safeMeta[key], "<redacted>", "Expected \(key) to be redacted")
        }
        XCTAssertEqual(safeMeta["channel_id"], "general")
        XCTAssertEqual(safeMeta["token_count"], "12")
        XCTAssertEqual(safeMeta["identity"], "alice")
    }

    func testExporterBundleJSONDoubleRedactsMetadataBreadcrumbAndEntries() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_766_595_600)
        let exporter = MumboDiagnosticsExporter(
            platform: "macos",
            appVersion: "1.2.3",
            timestampProvider: { fixedDate }
        )

        let rawEntry = MumboLogEntry(
            sequenceID: 99,
            timestampISO8601: "2026-12-30T05:00:00.000Z",
            level: .error,
            category: .session,
            message: "Failed https://voice.example.invalid/join?token=\(Self.fakeBearer)&sig=raw#frag cookie=\(Self.fakeSecret) dm_body=\"secret dm\" peer_id=peer-55",
            metadata: [
                "cookie": "session=secret-cookie",
                "peer_id": "peer-55",
                "dm_body": "secret dm",
                "channel_id": "voice-1",
                "identity": "alice"
            ]
        )

        let breadcrumb = MumboCrashBreadcrumb(
            timestampISO8601: "2026-12-30T04:59:59.000Z",
            appVersion: "1.2.3",
            buildNumber: "456",
            platform: "macos",
            osVersion: "macOS 27.3.1",
            exceptionName: "NSException",
            reason: "jwt=\(Self.fakeJWT) peer_id=peer-crash",
            callStackSymbols: ["0 MumboApp https://mirror.example.invalid/u?auth=leak#x"]
        )

        let input = MumboDiagnosticsBundleInput(
            buildNumber: "456",
            osVersion: "macOS 27.3.1",
            safeModeActive: true,
            crashLoopCount: 2,
            updateChannel: "stable",
            lastUpdateCheckAt: "2026-12-30T04:00:00.000Z",
            updateStateSummary: "failed(https://mirror.example.invalid/update-manifest.json?token=manifest-leak#top)"
        )

        let json = try exporter.exportBundleJSON(
            entries: [rawEntry],
            metadata: input,
            crashBreadcrumb: breadcrumb
        )

        for forbidden in [
            Self.fakeBearer,
            Self.fakeJWT,
            Self.fakeSecret,
            "secret-cookie",
            "secret dm",
            "peer-55",
            "peer-crash",
            "manifest-leak",
            "auth=leak",
            "sig=raw",
            "#frag",
            "#top"
        ] {
            XCTAssertFalse(json.contains(forbidden), "Bundle leaked forbidden value: \(forbidden)")
        }

        let bundle = try JSONDecoder().decode(MumboDiagnosticsBundle.self, from: Data(json.utf8))
        XCTAssertEqual(bundle.schemaVersion, 1)
        XCTAssertEqual(bundle.metadata.appVersion, "1.2.3")
        XCTAssertEqual(bundle.metadata.buildNumber, "456")
        XCTAssertTrue(bundle.metadata.safeModeActive)
        XCTAssertEqual(bundle.metadata.crashLoopCount, 2)
        XCTAssertEqual(bundle.metadata.updateChannel, "stable")
        XCTAssertTrue(bundle.metadata.hasCrashBreadcrumb)
        XCTAssertEqual(bundle.metadata.entryCount, 1)
        XCTAssertEqual(bundle.entries[0].metadata["channel_id"], "voice-1")
        XCTAssertEqual(bundle.entries[0].metadata["identity"], "alice")
        XCTAssertEqual(bundle.entries[0].metadata["peer_id"], "<redacted>")
        XCTAssertEqual(bundle.entries[0].metadata["cookie"], "<redacted>")
        XCTAssertEqual(bundle.entries[0].metadata["dm_body"], "<redacted>")
        XCTAssertTrue(bundle.metadata.updateStateSummary.contains("https://mirror.example.invalid/update-manifest.json"))
    }
}
