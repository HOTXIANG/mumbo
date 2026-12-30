import Foundation
@testable import MumboCore
import XCTest

final class MumboStartupCrashGuardTests: XCTestCase {
    private var defaultsSuites: [String] = []
    private var tempDirs: [URL] = []

    override func tearDown() {
        for suite in defaultsSuites {
            UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
        }
        defaultsSuites.removeAll()
        for dir in tempDirs {
            try? FileManager.default.removeItem(at: dir)
        }
        tempDirs.removeAll()
        super.tearDown()
    }

    private func makeDefaults() -> UserDefaults {
        let suite = "com.mumbo.tests.crashguard.\(UUID().uuidString)"
        defaultsSuites.append(suite)
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return defaults
    }

    private final class TestClock: @unchecked Sendable {
        private let lock = NSLock()
        private var current: Date

        init(_ start: Date = Date(timeIntervalSince1970: 1_700_000_000)) {
            self.current = start
        }

        func now() -> Date {
            lock.lock()
            defer { lock.unlock() }
            return current
        }

        func advance(by seconds: TimeInterval) {
            lock.lock()
            current = current.addingTimeInterval(seconds)
            lock.unlock()
        }
    }

    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("mumbo-crash-breadcrumb-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        tempDirs.append(dir)
        return dir
    }

    // MARK: - Startup Crash-Loop Guard

    func testTwoUncleanExitsWithin15SecondsTriggerSafeMode() {
        let defaults = makeDefaults()
        let clock = TestClock()
        let guardStore = MumboStartupCrashGuard(
            userDefaults: defaults,
            nowProvider: { clock.now() },
            uncleanExitThreshold: 2,
            stabilityWindowSeconds: 15
        )

        // Launch 1 starts clean.
        let s1 = guardStore.recordLaunch()
        XCTAssertFalse(s1.shouldEnterSafeMode)
        XCTAssertEqual(s1.uncleanExitCount, 0)
        XCTAssertTrue(s1.preservesKeychainCredentials)

        // Unclean exit after 4 s -> Launch 2 counts 1 unclean exit (still below threshold).
        clock.advance(by: 4)
        let s2 = guardStore.recordLaunch()
        XCTAssertFalse(s2.shouldEnterSafeMode)
        XCTAssertEqual(s2.uncleanExitCount, 1)
        XCTAssertEqual(s2.lastUncleanLaunchAgeSeconds, 4)

        // Second unclean exit after 6 s -> Launch 3 enters Safe Mode!
        clock.advance(by: 6)
        let s3 = guardStore.recordLaunch()
        XCTAssertTrue(s3.shouldEnterSafeMode)
        XCTAssertEqual(s3.uncleanExitCount, 2)
        XCTAssertEqual(s3.threshold, 2)
        XCTAssertEqual(s3.lastUncleanLaunchAgeSeconds, 6)
        XCTAssertTrue(s3.preservesKeychainCredentials)
    }

    func testStabilityWindowAndCleanTerminationResetUncleanCount() {
        let defaults = makeDefaults()
        let clock = TestClock()
        let guardStore = MumboStartupCrashGuard(
            userDefaults: defaults,
            nowProvider: { clock.now() }
        )

        _ = guardStore.recordLaunch()
        clock.advance(by: 5)
        let s2 = guardStore.recordLaunch()
        XCTAssertEqual(s2.uncleanExitCount, 1)
        XCTAssertFalse(s2.shouldEnterSafeMode)

        // Staying alive past 15 s resets counter.
        guardStore.markLaunchStabilized()
        XCTAssertEqual(guardStore.currentUncleanExitCount, 0)

        clock.advance(by: 2)
        let s3 = guardStore.recordLaunch()
        XCTAssertEqual(s3.uncleanExitCount, 0)
        XCTAssertFalse(s3.shouldEnterSafeMode)

        // Elapsed >= 15 s before next launch also resets counter.
        clock.advance(by: 15)
        let s4 = guardStore.recordLaunch()
        XCTAssertEqual(s4.uncleanExitCount, 0)
        XCTAssertFalse(s4.shouldEnterSafeMode)

        // Clean termination resets an accumulated counter.
        clock.advance(by: 3)
        let s5 = guardStore.recordLaunch()
        XCTAssertEqual(s5.uncleanExitCount, 1)
        guardStore.recordCleanTermination()
        XCTAssertEqual(guardStore.currentUncleanExitCount, 0)

        clock.advance(by: 2)
        let s6 = guardStore.recordLaunch()
        XCTAssertEqual(s6.uncleanExitCount, 0)
        XCTAssertFalse(s6.shouldEnterSafeMode)
    }

    func testCorruptUserDefaultsDegradesSafelyWithoutTrapping() {
        let defaults = makeDefaults()
        defaults.set("not-an-int", forKey: MumboStartupCrashGuard.defaultUncleanExitCountKey)
        defaults.set("not-a-bool", forKey: MumboStartupCrashGuard.defaultPendingLaunchKey)
        defaults.set(Double.nan, forKey: MumboStartupCrashGuard.defaultLaunchTimestampKey)

        let guardStore = MumboStartupCrashGuard(
            userDefaults: defaults,
            nowProvider: { Date(timeIntervalSince1970: 1_700_000_000) }
        )
        let snapshot = guardStore.recordLaunch()
        XCTAssertFalse(snapshot.shouldEnterSafeMode)
        XCTAssertEqual(snapshot.uncleanExitCount, 0)

        // Negative integer & boolean masquerading as NSNumber.
        defaults.set(-42, forKey: MumboStartupCrashGuard.defaultUncleanExitCountKey)
        defaults.set(true, forKey: MumboStartupCrashGuard.defaultLaunchTimestampKey)
        defaults.set(true, forKey: MumboStartupCrashGuard.defaultPendingLaunchKey)
        let snapshot2 = guardStore.recordLaunch()
        XCTAssertFalse(snapshot2.shouldEnterSafeMode)
        XCTAssertEqual(snapshot2.uncleanExitCount, 0)

        // Finite Doubles exceeding Int.max must clamp safely without floating-point conversion trap.
        for hugeValue in [1e20, Double.greatestFiniteMagnitude] {
            defaults.set(hugeValue, forKey: MumboStartupCrashGuard.defaultUncleanExitCountKey)
            XCTAssertEqual(guardStore.currentUncleanExitCount, 1_000)

            defaults.set(true, forKey: MumboStartupCrashGuard.defaultPendingLaunchKey)
            defaults.set(Date(timeIntervalSince1970: 1_699_999_995).timeIntervalSince1970, forKey: MumboStartupCrashGuard.defaultLaunchTimestampKey)
            let snapshotHuge = guardStore.recordLaunch()
            XCTAssertEqual(snapshotHuge.uncleanExitCount, 1_000)
            XCTAssertTrue(snapshotHuge.shouldEnterSafeMode)
        }
    }

    func testSafeModeRecoveryPreservesCredentialsAndCombinesWithAudioRack() throws {
        final class FakeCredentialStore: MumboSecureCredentialStore, @unchecked Sendable {
            private let lock = NSLock()
            private var values: [MumboCredentialKey: Data] = [:]
            func saveSecret(_ value: Data, for key: MumboCredentialKey) throws {
                lock.lock(); values[key] = value; lock.unlock()
            }
            func loadSecret(for key: MumboCredentialKey) throws -> Data? {
                lock.lock(); defer { lock.unlock() }; return values[key]
            }
            func deleteSecret(for key: MumboCredentialKey) throws {
                lock.lock(); values.removeValue(forKey: key); lock.unlock()
            }
            func deleteAllSecrets(forServerURL serverURL: String) throws {
                lock.lock()
                values = values.filter { $0.key.canonicalServerURL != serverURL }
                lock.unlock()
            }
            func listStoredSessionServerURLs() throws -> [String] {
                lock.lock(); defer { lock.unlock() }
                return Array(Set(values.keys.map(\.canonicalServerURL)))
            }
        }

        let creds = FakeCredentialStore()
        let key = try MumboCredentialKey(serverURL: "https://example.invalid", kind: .refreshToken)
        try creds.saveSecret(Data("synthetic-refresh-token".utf8), for: key)

        let defaults = makeDefaults()
        let clock = TestClock()
        let crashGuard = MumboStartupCrashGuard(userDefaults: defaults, nowProvider: { clock.now() })
        _ = crashGuard.recordLaunch()
        clock.advance(by: 2)
        _ = crashGuard.recordLaunch()
        clock.advance(by: 2)
        _ = crashGuard.recordLaunch()

        let rackStore = MumboSafeModeRecoveryStore(
            userDefaults: defaults,
            pendingKey: "test.rack.pending",
            lifecycleKey: "test.rack.lifecycle"
        )
        rackStore.beginVerification(for: ["mic"])
        let combined = crashGuard.makeRecoveryContext(audioRack: rackStore.evaluateStartupRecovery())
        XCTAssertTrue(combined.shouldOfferSafeMode)
        XCTAssertEqual(combined.pendingTrackKeys, ["mic"])
        XCTAssertTrue(combined.preservesKeychainCredentials)

        // Entering safe mode or acknowledging normal launch never touches credential store.
        crashGuard.markSafeModeEntered()
        XCTAssertEqual(crashGuard.currentUncleanExitCount, 0)
        XCTAssertEqual(try creds.loadSecret(for: key), Data("synthetic-refresh-token".utf8))

        crashGuard.acknowledgeAndResetForNormalLaunch()
        XCTAssertEqual(try creds.loadSecret(for: key), Data("synthetic-refresh-token".utf8))
    }

    // MARK: - Crash Breadcrumb Redaction, Truncation, Atomicity & Re-entrancy

    func testCrashBreadcrumbRedactsSecretsTruncatesFramesAndEnforcesByteCap() throws {
        let fakeJWT = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJmYWtlIn0.c2ln"
        let fakeBearer = "fake-bearer-xyz-999"
        let fakePeerID = "peer-secret-42"
        let fakeDMBody = "private hello message"
        let frames = (0..<40).map { idx in
            "frame-\(idx) https://voice.example.invalid/connect?token=query-secret-\(idx)#frag-\(idx) " + String(repeating: "x", count: 180)
        }

        let breadcrumb = MumboCrashBreadcrumb(
            timestampISO8601: "2026-12-30T05:00:00.000Z",
            appVersion: "1.2.3",
            buildNumber: "456",
            platform: "macos",
            osVersion: "macOS 27.3.1",
            exceptionName: "NSInvalidArgumentException",
            reason: "Bearer \(fakeBearer) jwt=\(fakeJWT) peer_id=\(fakePeerID) dm_body=\"\(fakeDMBody)\" https://example.invalid/api?secret=url-secret#anchor",
            callStackSymbols: frames
        )

        let data = try XCTUnwrap(
            MumboCrashBreadcrumb.encodeBounded(breadcrumb, maxBytes: 4_096, maxFrames: 16)
        )
        XCTAssertLessThanOrEqual(data.count, 4_096)

        let jsonString = try XCTUnwrap(String(data: data, encoding: .utf8))
        for forbidden in [fakeJWT, fakeBearer, fakePeerID, fakeDMBody, "query-secret", "url-secret", "anchor"] {
            XCTAssertFalse(jsonString.contains(forbidden), "Leaked secret into breadcrumb: \(forbidden)")
        }

        let decoded = try JSONDecoder().decode(MumboCrashBreadcrumb.self, from: data)
        XCTAssertTrue(decoded.truncated)
        XCTAssertLessThanOrEqual(decoded.callStackSymbols.count, 16)
    }

    func testCrashBreadcrumbWriteLoadDefenseInDepthAndClearLifecycle() throws {
        let dir = try makeTempDir()
        let fileURL = dir.appendingPathComponent("last-crash-breadcrumb.json")
        let recorder = MumboCrashBreadcrumbRecorder(
            fileURL: fileURL,
            appVersion: "1.2.3",
            buildNumber: "456",
            platform: "macos",
            osVersion: "macOS 27.3.1",
            timestampProvider: { Date(timeIntervalSince1970: 1_766_700_000) }
        )

        var chainCalls = 0
        let wrote = recorder.recordException(
            name: "NSRangeException",
            reason: "password=super-secret-fixture dm_body=\"top secret dm\"",
            callStackSymbols: ["0 MumboApp 0x100 main"],
            chainHandler: { chainCalls += 1 }
        )
        XCTAssertTrue(wrote)
        XCTAssertEqual(chainCalls, 1)

        // Verify restrictive 0600 file permissions.
        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let perms = (attrs[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)

        // Write an artificially tainted file directly to confirm defense-in-depth re-redaction on read.
        let tainted = MumboCrashBreadcrumb(
            timestampISO8601: "2026-12-30T05:00:00.000Z",
            appVersion: "1.2.3",
            buildNumber: "456",
            platform: "macos",
            osVersion: "macOS 27.3.1",
            exceptionName: "NSInternalInconsistencyException",
            reason: "peer_id=alice-999 message_body=\"secret text\"",
            callStackSymbols: ["0 MumboApp token=raw-stack-tok"]
        )
        let rawTainted = try JSONEncoder().encode(tainted)
        try rawTainted.write(to: fileURL)

        let loaded = try XCTUnwrap(recorder.loadLatestRedacted())
        XCTAssertFalse(loaded.reason.contains("alice-999"))
        XCTAssertFalse(loaded.reason.contains("secret text"))
        XCTAssertFalse(loaded.callStackSymbols[0].contains("raw-stack-tok"))

        // Clear removes file cleanly.
        recorder.clear()
        XCTAssertNil(recorder.loadLatestRedacted())
    }

    func testCrashBreadcrumbReentrancyGuardBlocksNestedCall() throws {
        let dir = try makeTempDir()
        let fileURL = dir.appendingPathComponent("reentrant.json")
        let recorder = MumboCrashBreadcrumbRecorder(fileURL: fileURL)

        var nestedResult: Bool?
        var outerChainInvoked = false
        let outerResult = recorder.recordException(
            name: "OuterException",
            reason: "outer",
            callStackSymbols: ["0 Outer"],
            chainHandler: {
                outerChainInvoked = true
                nestedResult = recorder.recordException(
                    name: "InnerException",
                    reason: "inner",
                    callStackSymbols: ["0 Inner"]
                )
            }
        )

        XCTAssertTrue(outerResult)
        XCTAssertTrue(outerChainInvoked)
        XCTAssertEqual(nestedResult, false)
        XCTAssertEqual(recorder.loadLatestRedacted()?.exceptionName, "OuterException")
    }

    func testAtomicReentrancyGuardHandlesConcurrentAccessWithoutExclusivityTrap() {
        let guardFlag = MumboAtomicReentrancyGuard()
        let activeCounter = MumboAtomicU32(0)
        let maxObserved = MumboAtomicU32(0)

        DispatchQueue.concurrentPerform(iterations: 200) { _ in
            if guardFlag.tryEnter() {
                let prev = activeCounter.exchangeAcqRel(1)
                if prev > maxObserved.loadAcquire() {
                    maxObserved.storeRelease(prev)
                }
                Thread.sleep(forTimeInterval: 0.000_1)
                activeCounter.storeRelease(0)
                guardFlag.leave()
            }
        }

        XCTAssertEqual(maxObserved.loadAcquire(), 0, "Expected strictly exclusive entry")
        XCTAssertTrue(guardFlag.tryEnter())
        guardFlag.leave()
    }
}
