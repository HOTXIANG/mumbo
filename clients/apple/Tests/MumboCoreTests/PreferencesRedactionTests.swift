import Foundation
import XCTest
@testable import MumboCore

final class PreferencesRedactionTests: XCTestCase {
    // Clearly synthetic secret fixtures (never real credentials).
    private static let fakeJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJwcmVmcy10ZXN0IiwiZXhwIjoxOTk5OTk5OTk5fQ.cHJlZnMtdGVzdC1zaWduYXR1cmU"
    private static let fakeRefreshToken = "fake-refresh-token-value-12345"
    private static let fakeAccessToken = "fake-access-token-value-67890"
    private static let fakePassword = "fake-password-secret-987"
    private static let fakeChannelPassword = "fake-channel-pass-654"
    private static let fakeClientSecret = "fake-client-secret-321"
    private static let fakeBasicAuth = "ZmFrZVVzZXI6ZmFrZVBhc3M="

    private var suiteName: String!
    private var defaults: UserDefaults!

    override func setUp() {
        super.setUp()
        suiteName = "com.mumbo.prefs.redaction.tests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suiteName)!
    }

    override func tearDown() {
        if let name = suiteName {
            defaults.removePersistentDomain(forName: name)
        }
        defaults = nil
        suiteName = nil
        super.tearDown()
    }

    @MainActor
    func testNotificationPreferencesPersistAndResetLocally() {
        let store = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(store.notificationsEnabled)
        XCTAssertEqual(store.notificationPreferences, .defaults)
        XCTAssertTrue(store.notificationPreferences.hasAnyEnabled)

        store.notificationsEnabled = true
        store.notificationPreferences.userJoinedChannel = false
        store.notificationPreferences.userJoinedServer = true
        store.notificationPreferences.directMessage = false
        store.notificationPreferences.mutedOrDeafenedByAdmin = false

        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertTrue(reloaded.notificationsEnabled)
        XCTAssertFalse(reloaded.notificationPreferences.userJoinedChannel)
        XCTAssertTrue(reloaded.notificationPreferences.userJoinedServer)
        XCTAssertFalse(reloaded.notificationPreferences.directMessage)
        XCTAssertFalse(reloaded.notificationPreferences.mutedOrDeafenedByAdmin)
        XCTAssertTrue(reloaded.notificationPreferences.channelMessage)
        XCTAssertTrue(reloaded.notificationPreferences.serverDisconnected)

        reloaded.resetNotificationPreferences()
        XCTAssertEqual(reloaded.notificationPreferences, .defaults)

        let afterReset = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(afterReset.notificationPreferences, .defaults)
    }

    @MainActor
    func testShowHiddenChannelsPersistsLocally() {
        let store = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(store.showHiddenChannels)

        store.showHiddenChannels = true
        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertTrue(reloaded.showHiddenChannels)

        reloaded.showHiddenChannels = false
        let reloadedAgain = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertFalse(reloadedAgain.showHiddenChannels)
    }

    @MainActor
    func testLoggingPreferencesPersistCategoryOverridesAndResetToDefaults() {
        let store = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(store.defaultLogLevel, .info)
        XCTAssertTrue(store.logCategoryOverrides.isEmpty)

        store.defaultLogLevel = .warning
        store.setLogCategoryOverride(.verbose, for: .audio)
        store.setLogCategoryOverride(.error, for: .network)

        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.defaultLogLevel, .warning)
        XCTAssertEqual(reloaded.logCategoryOverrides[.audio], .verbose)
        XCTAssertEqual(reloaded.logCategoryOverrides[.network], .error)
        XCTAssertNil(reloaded.logCategoryOverrides[.ui])
        XCTAssertEqual(reloaded.effectiveLogLevel(for: .audio), .verbose)
        XCTAssertEqual(reloaded.effectiveLogLevel(for: .ui), .warning)

        // Environment variables still take precedence over persisted local preferences.
        XCTAssertEqual(
            reloaded.effectiveLogLevel(
                for: .audio,
                environment: ["MUMBO_LOG_CATEGORY_AUDIO": "error"]
            ),
            .error
        )

        // Removing a single category override restores fallback to defaultLogLevel.
        reloaded.setLogCategoryOverride(nil, for: .audio)
        XCTAssertNil(reloaded.logCategoryOverrides[.audio])
        XCTAssertEqual(reloaded.effectiveLogLevel(for: .audio), .warning)

        // Resetting restores defaultLevel = .info and clears all category overrides.
        reloaded.resetLoggingPreferences()
        XCTAssertEqual(reloaded.defaultLogLevel, .info)
        XCTAssertTrue(reloaded.logCategoryOverrides.isEmpty)

        let afterReset = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(afterReset.defaultLogLevel, .info)
        XCTAssertTrue(afterReset.logCategoryOverrides.isEmpty)
    }

    @MainActor
    func testCorruptedNotificationAndLoggingDefaultsFallBackSafely() {
        defaults.set(Data("not-valid-json".utf8), forKey: "mumbo.prefs.notificationPreferences.v1")
        defaults.set(Data("{\"unknown_cat\":\"debug\",\"audio\":\"bogus\",\"network\":\"error\"}".utf8), forKey: "mumbo.prefs.logging.categoryOverrides.v1")
        defaults.set("not-a-level", forKey: "mumbo.prefs.logging.defaultLevel")

        let store = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(store.notificationPreferences, .defaults)
        XCTAssertEqual(store.defaultLogLevel, .info)
        XCTAssertEqual(store.logCategoryOverrides, [.network: .error])
    }

    @MainActor
    func testLogBufferIntegratesPreferencesAndResetOverrides() {
        let store = MumboPreferencesStore(userDefaults: defaults)
        store.defaultLogLevel = .warning
        store.setLogCategoryOverride(.debug, for: .audio)

        let buffer = MumboDiagnosticsLogBuffer(
            capacity: 32,
            policy: MumboLogPolicy(defaultLevel: .info)
        )
        buffer.applyLocalPreferences(
            defaultLevel: store.defaultLogLevel,
            categoryOverrides: store.logCategoryOverrides
        )

        // Filtered out by local default (.warning).
        XCTAssertNil(buffer.log(level: .info, category: .session, message: "session info dropped"))
        // Permitted by category override (.debug for .audio).
        XCTAssertNotNil(buffer.log(level: .debug, category: .audio, message: "audio debug kept"))

        buffer.resetLocalPolicyOverrides()
        XCTAssertEqual(buffer.policy.effectiveLevel(for: .session), .info)
        XCTAssertEqual(buffer.policy.effectiveLevel(for: .audio), .info)
        XCTAssertNil(buffer.log(level: .debug, category: .audio, message: "audio debug now dropped"))
        XCTAssertNotNil(buffer.log(level: .info, category: .session, message: "session info now kept"))
    }

    func testPlainTextAndJSONLExportStrictlyRedactSecretsJWTsPasswordsAndRefreshTokens() throws {
        let fixedDate = Date(timeIntervalSince1970: 1_766_600_000)
        let exporter = MumboDiagnosticsExporter(
            platform: "macos",
            appVersion: "1.0.0 (42)",
            timestampProvider: { fixedDate }
        )

        let buffer = MumboDiagnosticsLogBuffer(
            capacity: 16,
            policy: MumboLogPolicy(defaultLevel: .verbose),
            timestampProvider: { fixedDate }
        )

        buffer.log(
            level: .info,
            category: .security,
            message: "Auth header Authorization: Basic \(Self.fakeBasicAuth) url=https://alice:\(Self.fakePassword)@voice.example.com/connect?refresh_token=\(Self.fakeRefreshToken)",
            metadata: [
                "refresh_token": Self.fakeRefreshToken,
                "access_token": Self.fakeAccessToken,
                "channel_password": Self.fakeChannelPassword,
                "client_secret": Self.fakeClientSecret,
                "channel_id": "lobby"
            ]
        )

        buffer.log(
            level: .warning,
            category: .network,
            message: "Token exchange failed jwt=\(Self.fakeJWT) channel_password=\"\(Self.fakeChannelPassword)\" client_secret='\(Self.fakeClientSecret)'",
            metadata: ["identity": "alice", "latency_ms": "18"]
        )

        let plainText = buffer.exportPlainText(exporter: exporter)
        let jsonl = try buffer.exportJSONL(exporter: exporter)

        let forbiddenSecrets = [
            Self.fakeJWT,
            Self.fakeRefreshToken,
            Self.fakeAccessToken,
            Self.fakePassword,
            Self.fakeChannelPassword,
            Self.fakeClientSecret,
            Self.fakeBasicAuth
        ]

        for output in [plainText, jsonl] {
            for secret in forbiddenSecrets {
                XCTAssertFalse(output.contains(secret), "Export leaked secret: \(secret)")
            }
            XCTAssertTrue(output.contains("<redacted>"))
            XCTAssertTrue(output.contains("channel_id"))
            XCTAssertTrue(output.contains("lobby"))
            XCTAssertTrue(output.contains("alice"))
        }

        XCTAssertTrue(plainText.contains("Mumbo Diagnostics Export"))
        XCTAssertTrue(plainText.contains("Platform: macos"))
        XCTAssertTrue(plainText.contains("App Version: 1.0.0 (42)"))
        XCTAssertTrue(plainText.contains("Authorization: Basic <redacted>"))
        XCTAssertTrue(plainText.contains("https://alice:<redacted>@voice.example.com/connect?refresh_token=<redacted>"))
    }
}
