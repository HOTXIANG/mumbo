import Foundation
import LiveKit
import MumboCore
import XCTest
@testable import MumboLiveKit

@MainActor
private final class MockAlwaysPreparedDriver: AudioEngineAlwaysPreparedDriver {
    struct Call: Equatable {
        let enabled: Bool
        let options: AudioProcessingOptions?
    }

    var isRecordingAlwaysPreparedMode: Bool = false
    var isPlatformVoiceProcessingAllowed: Bool = true
    var platformPolicyCalls: [Bool] = []
    var eventOrder: [String] = []
    var backendStatusToReturn: AudioProcessingBackendStatus?
    var calls: [Call] = []
    var setEnabledError: Error?
    var onBeforeSetMode: ((Bool) async -> Void)?

    func setRecordingAlwaysPreparedMode(
        _ enabled: Bool,
        audioProcessingOptions: AudioProcessingOptions?
    ) async throws {
        if let onBeforeSetMode {
            await onBeforeSetMode(enabled)
        }
        calls.append(Call(enabled: enabled, options: audioProcessingOptions))
        eventOrder.append("alwaysPrepared:\(enabled)")
        if enabled, let setEnabledError {
            throw setEnabledError
        }
        isRecordingAlwaysPreparedMode = enabled
    }

    func setPlatformVoiceProcessingAllowed(_ allowed: Bool) async throws {
        platformPolicyCalls.append(allowed)
        eventOrder.append("platformAllowed:\(allowed)")
        isPlatformVoiceProcessingAllowed = allowed
    }

    func readAudioProcessingBackendStatus() -> AudioProcessingBackendStatus? {
        backendStatusToReturn
    }
}

private final class MockNCProvider: NoiseCancellationProvider, @unchecked Sendable {
    let providerID: String
    let displayName: String
    let isCloudOnly: Bool
    let isAvailable: Bool

    init(
        providerID: String = "mumbo.test.nc",
        displayName: String = "Mock NC",
        isCloudOnly: Bool = false,
        isAvailable: Bool = true
    ) {
        self.providerID = providerID
        self.displayName = displayName
        self.isCloudOnly = isCloudOnly
        self.isAvailable = isAvailable
    }

    func prepare(sampleRateHz: Int, channels: Int) throws {}

    func processInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int
    ) {}

    func reset() {}
}

private func countNCWrapperDepth(_ delegate: (any AudioCustomProcessingDelegate)?) -> Int {
    var depth = 0
    var current = delegate
    while let nc = current as? LiveKitNoiseCancellationProcessor {
        depth += 1
        current = nc.downstream
    }
    return depth
}

@MainActor
final class AudioEngineWarmSwitchTests: XCTestCase {
    func testColdConnectWithMicEligibleEnablesOnce() async {
        let driver = MockAlwaysPreparedDriver()
        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
        let config = AudioProcessingConfig.preset(.voice)

        coordinator.beginGeneration(1)
        let action = await coordinator.prepareIfNeeded(
            generation: 1,
            shouldEnableMic: true,
            config: config,
            isWarmSwitch: false
        )

        XCTAssertEqual(action, .enabled)
        XCTAssertTrue(coordinator.isAlwaysPreparedEnabled)
        XCTAssertTrue(driver.isRecordingAlwaysPreparedMode)
        XCTAssertEqual(coordinator.preparedProcessingConfig, config)
        XCTAssertEqual(coordinator.enableCount, 1)
        XCTAssertEqual(coordinator.disableCount, 0)
        XCTAssertEqual(coordinator.restartCount, 0)
        XCTAssertEqual(driver.calls.count, 1)
        XCTAssertEqual(driver.calls.first?.enabled, true)
        XCTAssertEqual(
            driver.calls.first?.options,
            LiveKitAudioProfileMapper.makeAudioProcessingOptions(from: config)
        )
    }

    func testColdConnectWithMicIneligibleStaysDisabled() async {
        let driver = MockAlwaysPreparedDriver()
        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)

        coordinator.beginGeneration(1)
        let action = await coordinator.prepareIfNeeded(
            generation: 1,
            shouldEnableMic: false,
            config: .preset(.voice),
            isWarmSwitch: false
        )

        XCTAssertEqual(action, .unchangedDisabled)
        XCTAssertFalse(coordinator.isAlwaysPreparedEnabled)
        XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
        XCTAssertEqual(coordinator.enableCount, 0)
        XCTAssertEqual(coordinator.disableCount, 0)
        XCTAssertTrue(driver.calls.isEmpty)
    }

    func testFiveConsecutiveWarmSwitchesKeepEngineWarmWithoutRestartsOrRedundantReconfig() async {
        let driver = MockAlwaysPreparedDriver()
        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
        let config = AudioProcessingConfig.preset(.voice)

        // Initial cold connect
        coordinator.beginGeneration(1)
        let initial = await coordinator.prepareIfNeeded(
            generation: 1,
            shouldEnableMic: true,
            config: config,
            isWarmSwitch: false
        )
        XCTAssertEqual(initial, .enabled)

        // 5 consecutive same-server warm switches with unchanged config
        for step in 2...6 {
            let gen = UInt64(step)
            coordinator.beginGeneration(gen)
            let action = await coordinator.prepareIfNeeded(
                generation: gen,
                shouldEnableMic: true,
                config: config,
                isWarmSwitch: true
            )
            XCTAssertEqual(action, .reused)
            XCTAssertTrue(coordinator.isAlwaysPreparedEnabled)
            XCTAssertTrue(driver.isRecordingAlwaysPreparedMode)
            XCTAssertTrue(
                AudioEngineLifecycleCoordinator.shouldReuseCaptureOptions(
                    isWarmSwitch: true,
                    previousConfig: config,
                    nextConfig: config,
                    previousPolicyCeilingBps: 64_000,
                    nextPolicyCeilingBps: 64_000
                )
            )
        }

        XCTAssertEqual(coordinator.enableCount, 1)
        XCTAssertEqual(coordinator.disableCount, 0)
        XCTAssertEqual(coordinator.restartCount, 0)
        XCTAssertEqual(driver.calls.count, 1)
    }

    func testWarmSwitchWithChangedProcessingOptionsReconfiguresWithoutDroppingToFalse() async {
        let driver = MockAlwaysPreparedDriver()
        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
        let voiceConfig = AudioProcessingConfig.preset(.voice)
        let musicConfig = AudioProcessingConfig.preset(.musicHiFi)

        coordinator.beginGeneration(1)
        _ = await coordinator.prepareIfNeeded(
            generation: 1,
            shouldEnableMic: true,
            config: voiceConfig,
            isWarmSwitch: false
        )

        coordinator.beginGeneration(2)
        let action = await coordinator.prepareIfNeeded(
            generation: 2,
            shouldEnableMic: true,
            config: musicConfig,
            isWarmSwitch: true
        )

        XCTAssertEqual(action, .enabled)
        XCTAssertEqual(coordinator.enableCount, 2)
        XCTAssertEqual(coordinator.disableCount, 0)
        XCTAssertEqual(coordinator.restartCount, 1)
        XCTAssertEqual(coordinator.preparedProcessingConfig, musicConfig)
        XCTAssertEqual(driver.calls.map(\.enabled), [true, true])

        XCTAssertFalse(
            AudioEngineLifecycleCoordinator.shouldReuseCaptureOptions(
                isWarmSwitch: true,
                previousConfig: voiceConfig,
                nextConfig: musicConfig,
                previousPolicyCeilingBps: 64_000,
                nextPolicyCeilingBps: 64_000
            )
        )
        XCTAssertFalse(
            AudioEngineLifecycleCoordinator.shouldReuseCaptureOptions(
                isWarmSwitch: true,
                previousConfig: voiceConfig,
                nextConfig: voiceConfig,
                previousPolicyCeilingBps: 64_000,
                nextPolicyCeilingBps: 128_000
            )
        )
        XCTAssertFalse(
            AudioEngineLifecycleCoordinator.shouldReuseCaptureOptions(
                isWarmSwitch: false,
                previousConfig: voiceConfig,
                nextConfig: voiceConfig,
                previousPolicyCeilingBps: 64_000,
                nextPolicyCeilingBps: 64_000
            )
        )
    }

    func testNoiseCancellationPlannerPreventsWrapperNestingAndHandlesProviderSwap() {
        let providerA = MockNCProvider(providerID: "mumbo.nc.a")
        let providerASecondInstance = MockNCProvider(providerID: "mumbo.nc.a")
        let providerB = MockNCProvider(providerID: "mumbo.nc.b")

        var headDelegate: (any AudioCustomProcessingDelegate)?
        var activeNC: LiveKitNoiseCancellationProcessor?

        func apply(provider: MockNCProvider?, eligible: Bool) -> NoiseCancellationAttachmentDecision {
            let decision = NoiseCancellationAttachmentPlanner.decide(
                isEligible: eligible,
                activeProviderObjectID: activeNC.map { ObjectIdentifier($0.provider) },
                desiredProviderObjectID: (eligible ? provider : nil).map { ObjectIdentifier($0) },
                activeProcessorIsInstalledAtHead: activeNC != nil && headDelegate === activeNC
            )
            switch decision {
            case .keepExisting, .none:
                break
            case .detachOnly:
                if let processor = activeNC, headDelegate === processor {
                    headDelegate = processor.downstream
                }
                activeNC = nil
            case .detachAndAttach:
                if let processor = activeNC, headDelegate === processor {
                    headDelegate = processor.downstream
                }
                activeNC = nil
                if let provider, eligible {
                    let next = LiveKitNoiseCancellationProcessor(provider: provider, downstream: headDelegate)
                    activeNC = next
                    headDelegate = next
                }
            case .attach:
                if let provider, eligible {
                    let next = LiveKitNoiseCancellationProcessor(provider: provider, downstream: headDelegate)
                    activeNC = next
                    headDelegate = next
                }
            }
            return decision
        }

        // First attach -> depth 1
        XCTAssertEqual(apply(provider: providerA, eligible: true), .attach)
        XCTAssertEqual(countNCWrapperDepth(headDelegate), 1)

        // 5 warm switches with same provider -> kept in place, depth stays 1
        for _ in 0..<5 {
            XCTAssertEqual(apply(provider: providerA, eligible: true), .keepExisting)
            XCTAssertEqual(countNCWrapperDepth(headDelegate), 1)
        }

        // Swap to a different instance even with identical providerID -> detach & attach, depth stays 1
        XCTAssertEqual(apply(provider: providerASecondInstance, eligible: true), .detachAndAttach)
        XCTAssertEqual(countNCWrapperDepth(headDelegate), 1)

        // Swap to another provider -> detach & attach, depth stays 1
        XCTAssertEqual(apply(provider: providerB, eligible: true), .detachAndAttach)
        XCTAssertEqual(countNCWrapperDepth(headDelegate), 1)

        // Becoming ineligible -> detach only, depth drops to 0
        XCTAssertEqual(apply(provider: providerB, eligible: false), .detachOnly)
        XCTAssertEqual(countNCWrapperDepth(headDelegate), 0)
        XCTAssertNil(headDelegate)
    }

    func testAllExitPathsDisableAlwaysPreparedExactlyOnce() async {
        // 1. Disconnect / leaveChannel
        do {
            let driver = MockAlwaysPreparedDriver()
            let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
            coordinator.beginGeneration(1)
            _ = await coordinator.prepareIfNeeded(generation: 1, shouldEnableMic: true, config: .preset(.voice), isWarmSwitch: false)

            coordinator.beginGeneration(2)
            let d1 = await coordinator.disable(generation: 2, reason: "disconnect")
            let d2 = await coordinator.disable(generation: 2, reason: "disconnect_idempotent")
            XCTAssertEqual(d1, .disabled)
            XCTAssertEqual(d2, .unchangedDisabled)
            XCTAssertFalse(coordinator.isAlwaysPreparedEnabled)
            XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
            XCTAssertEqual(coordinator.disableCount, 1)
        }

        // 2. Cross-server switch without mic eligibility
        do {
            let driver = MockAlwaysPreparedDriver()
            let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
            coordinator.beginGeneration(1)
            _ = await coordinator.prepareIfNeeded(generation: 1, shouldEnableMic: true, config: .preset(.voice), isWarmSwitch: false)

            coordinator.beginGeneration(2)
            let action = await coordinator.prepareIfNeeded(
                generation: 2,
                shouldEnableMic: false,
                config: .preset(.voice),
                isWarmSwitch: false
            )
            XCTAssertEqual(action, .disabled)
            XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
            XCTAssertEqual(coordinator.disableCount, 1)
        }

        // 3. Connection error rollback
        do {
            let driver = MockAlwaysPreparedDriver()
            let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
            coordinator.beginGeneration(1)
            _ = await coordinator.prepareIfNeeded(generation: 1, shouldEnableMic: true, config: .preset(.voice), isWarmSwitch: false)

            let rollback = await coordinator.disable(generation: 1, reason: "connect_error_rollback")
            XCTAssertEqual(rollback, .disabled)
            XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
            XCTAssertEqual(coordinator.disableCount, 1)
        }

        // 4. Unexpected remote disconnect (synchronous scheduleDisable)
        do {
            let driver = MockAlwaysPreparedDriver()
            let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
            coordinator.beginGeneration(1)
            _ = await coordinator.prepareIfNeeded(generation: 1, shouldEnableMic: true, config: .preset(.voice), isWarmSwitch: false)

            coordinator.beginGeneration(2)
            coordinator.scheduleDisable(generation: 2, reason: "remote_disconnect")
            try? await Task.sleep(for: .milliseconds(25))
            XCTAssertFalse(coordinator.isAlwaysPreparedEnabled)
            XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
            XCTAssertEqual(coordinator.disableCount, 1)
        }
    }

    func testStaleGenerationExitNeverDisablesNewerWarmSwitch() async {
        let driver = MockAlwaysPreparedDriver()
        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
        let config = AudioProcessingConfig.preset(.voice)

        // Old room gen 1 enabled alwaysPrepared
        coordinator.beginGeneration(1)
        _ = await coordinator.prepareIfNeeded(generation: 1, shouldEnableMic: true, config: config, isWarmSwitch: false)

        // Newer warm switch gen 2 takes ownership
        coordinator.beginGeneration(2)
        let warmAction = await coordinator.prepareIfNeeded(generation: 2, shouldEnableMic: true, config: config, isWarmSwitch: true)
        XCTAssertEqual(warmAction, .reused)

        // Stale gen 1 exits / fails / triggers remote disconnect
        let staleDisable = await coordinator.disableIfOwned(generation: 1, reason: "superseded_after_room_connect")
        coordinator.scheduleDisable(generation: 1, reason: "stale_remote_disconnect")
        try? await Task.sleep(for: .milliseconds(20))

        XCTAssertEqual(staleDisable, .skippedStaleGeneration)
        XCTAssertTrue(coordinator.isAlwaysPreparedEnabled)
        XCTAssertTrue(driver.isRecordingAlwaysPreparedMode)
        XCTAssertEqual(coordinator.disableCount, 0)
        XCTAssertEqual(driver.calls.map(\.enabled), [true])
    }

    func testDisconnectSupersedingInFlightEnableRollsBackDanglingHardwareState() async {
        let driver = MockAlwaysPreparedDriver()
        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)

        coordinator.beginGeneration(1)
        driver.onBeforeSetMode = { enabled in
            if enabled {
                driver.onBeforeSetMode = nil
                // Simulate user pressing Leave while enable is awaiting in flight.
                coordinator.beginGeneration(2)
                _ = await coordinator.disable(generation: 2, reason: "disconnect_during_enable")
            }
        }

        let action = await coordinator.prepareIfNeeded(
            generation: 1,
            shouldEnableMic: true,
            config: .preset(.voice),
            isWarmSwitch: false
        )

        XCTAssertEqual(action, .skippedStaleGeneration)
        XCTAssertFalse(coordinator.isAlwaysPreparedEnabled)
        XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
    }

    func testDriverErrorFallsBackWithoutThrowingAndSanitizesWarning() async {
        let driver = MockAlwaysPreparedDriver()
        driver.setEnabledError = LiveKitError(.deviceAccessDenied, message: "token=super-secret-jwt-value")
        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)

        var warnings: [String] = []
        coordinator.onWarning = { warnings.append($0) }

        coordinator.beginGeneration(1)
        let action = await coordinator.prepareIfNeeded(
            generation: 1,
            shouldEnableMic: true,
            config: .preset(.voice),
            isWarmSwitch: true
        )

        XCTAssertEqual(action, .fallbackOnError)
        XCTAssertFalse(coordinator.isAlwaysPreparedEnabled)
        XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
        XCTAssertEqual(coordinator.enableCount, 0)
        XCTAssertEqual(warnings.count, 1)
        XCTAssertFalse(warnings[0].contains("super-secret-jwt-value"))
        XCTAssertTrue(warnings[0].contains("LiveKitError(\(LiveKitErrorType.deviceAccessDenied.rawValue))"))
    }

    func testSanitizeErrorDescriptionStripsQuerySecretsFromGenericNSError() {
        let error = NSError(
            domain: "com.mumbo.test",
            code: 42,
            userInfo: [NSLocalizedDescriptionKey: "wss://voice.example.com/rtc?access_token=top-secret-token"]
        )
        let sanitized = AudioEngineLifecycleCoordinator.sanitizeErrorDescription(error)
        XCTAssertEqual(sanitized, "com.mumbo.test(42)")
        XCTAssertFalse(sanitized.contains("top-secret-token"))
        XCTAssertFalse(sanitized.contains("wss://"))
    }

    func testTransportInjectionAndDisconnectTurnsOffAlwaysPrepared() async {
        let driver = MockAlwaysPreparedDriver()
        let transport = LiveKitVoiceTransport(audioEngineAlwaysPreparedDriver: driver)

        transport.audioEngineLifecycle.beginGeneration(1)
        _ = await transport.audioEngineLifecycle.prepareIfNeeded(
            generation: 1,
            shouldEnableMic: true,
            config: .preset(.voice),
            isWarmSwitch: false
        )
        XCTAssertTrue(driver.isRecordingAlwaysPreparedMode)

        await transport.disconnect()
        XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
        XCTAssertFalse(transport.audioEngineLifecycle.isAlwaysPreparedEnabled)
        XCTAssertEqual(transport.audioEngineLifecycle.disableCount, 1)

        // Repeated disconnect stays idempotent.
        await transport.disconnect()
        XCTAssertEqual(transport.audioEngineLifecycle.disableCount, 1)
    }

    func testMonotonicDiagnosticsRedactedSummaryAndRackIsAttachedAccessor() {
        let startNs = mumboMonotonicNowNs()
        let elapsed = AudioEngineLifecycleCoordinator.elapsedMilliseconds(since: startNs, nowNs: startNs + 2_500_000)
        XCTAssertEqual(elapsed, 2.5, accuracy: 0.001)

        let diag = AudioEngineSwitchDiagnostics(
            mode: .warm,
            alwaysPreparedAction: .reused,
            serverConnectMs: 12.30,
            tokenMintMs: 6.40,
            micPermissionMs: 0.80,
            prepareMs: 0.04,
            connectMs: 42.15,
            audioSubscribeMs: 5.10,
            micPublishMs: 3.20,
            timeToEnterMs: 47.25,
            totalMs: 50.45,
            serverTiming: MumboTokenServerTiming(aclMs: 1.5, conflictMs: 0.0, mintMs: 2.4),
            reusedCaptureOptions: true,
            skippedRackAttach: true,
            skippedNCAttach: true
        )
        let summary = diag.redactedSummary()
        XCTAssertTrue(summary.contains("mode=warm"))
        XCTAssertTrue(summary.contains("alwaysPrepared=reused"))
        XCTAssertTrue(summary.contains("serverConnectMs=12.30"))
        XCTAssertTrue(summary.contains("tokenMintMs=6.40"))
        XCTAssertTrue(summary.contains("micPermissionMs=0.80"))
        XCTAssertTrue(summary.contains("audioPrepareMs=0.04"))
        XCTAssertTrue(summary.contains("roomConnectMs=42.15"))
        XCTAssertTrue(summary.contains("audioSubscribeMs=5.10"))
        XCTAssertTrue(summary.contains("micPublishMs=3.20"))
        XCTAssertTrue(summary.contains("timeToEnterMs=47.25"))
        XCTAssertTrue(summary.contains("totalReadyMs=50.45"))
        XCTAssertTrue(summary.contains("serverTimingAclMs=1.50"))
        XCTAssertTrue(summary.contains("serverTimingConflictMs=0.00"))
        XCTAssertTrue(summary.contains("serverTimingMintMs=2.40"))
        XCTAssertTrue(summary.contains("reusedCaptureOptions=true"))
        XCTAssertTrue(summary.contains("skippedRackAttach=true"))
        XCTAssertTrue(summary.contains("skippedNCAttach=true"))
        XCTAssertFalse(summary.contains("token="))
        XCTAssertFalse(summary.contains("secret"))
        XCTAssertFalse(summary.contains("wss://"))

        // Read-only accessor must be safe to query while detached.
        XCTAssertFalse(LiveKitAudioRackBridge.shared.isAttached)
    }

    func testSameGenerationDisableDuringInFlightPrepareRollsBackPrivacyIndicator() async {
        let driver = MockAlwaysPreparedDriver()
        let enableStarted = expectation(description: "enable started")
        var releaseEnable: CheckedContinuation<Void, Never>?

        driver.onBeforeSetMode = { enabled in
            if enabled {
                enableStarted.fulfill()
                await withCheckedContinuation { continuation in
                    releaseEnable = continuation
                }
            }
        }

        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)
        coordinator.beginGeneration(1)

        let prepareTask = Task {
            await coordinator.prepareIfNeeded(
                generation: 1,
                shouldEnableMic: true,
                config: .preset(.voice),
                isWarmSwitch: false
            )
        }

        await fulfillment(of: [enableStarted], timeout: 2.0)

        // Same-generation error rollback runs while setRecordingAlwaysPreparedMode(true) is still in flight.
        _ = await coordinator.disable(generation: 1, reason: "connect_error_rollback")
        driver.onBeforeSetMode = nil
        releaseEnable?.resume()

        let result = await prepareTask.value
        XCTAssertEqual(result, .disabled)
        XCTAssertFalse(coordinator.isAlwaysPreparedEnabled)
        XCTAssertFalse(driver.isRecordingAlwaysPreparedMode)
        XCTAssertEqual(driver.calls.map(\.enabled), [true, false])
    }

    func testSubscribeAudioPublicationsConcurrentlyRunsInParallelAndFiltersAudioOnly() async {
        struct FakePub: Sendable {
            let id: String
            let isAudio: Bool
            let isSubscribed: Bool
        }
        let items = [
            FakePub(id: "a1", isAudio: true, isSubscribed: false),
            FakePub(id: "a2", isAudio: true, isSubscribed: false),
            FakePub(id: "a3", isAudio: true, isSubscribed: true),
            FakePub(id: "v1", isAudio: false, isSubscribed: false)
        ]
        let filtered = LiveKitVoiceTransport.filterUnsubscribedAudioItems(
            items,
            isAudio: \.isAudio,
            isSubscribed: \.isSubscribed
        )
        XCTAssertEqual(filtered.map(\.id), ["a1", "a2"])

        let tracker = ParallelTracker()
        await LiveKitVoiceTransport.subscribeAudioPublicationsConcurrently(filtered) { item in
            await tracker.markEntered(item.id)
            try? await Task.sleep(nanoseconds: 50_000_000)
            await tracker.markExited(item.id)
        }
        let snapshot = await tracker.snapshot()
        XCTAssertEqual(Set(snapshot.entered), Set(["a1", "a2"]))
        XCTAssertEqual(snapshot.maxConcurrency, 2)
    }

    func testPrewarmConnectionSanitizesAndDeduplicatesWithoutTouchingAudioManager() {
        var prewarmed: [String] = []
        let transport = LiveKitVoiceTransport(
            audioEngineAlwaysPreparedDriver: MockAlwaysPreparedDriver(),
            prewarmConnectionHandler: { origin in
                prewarmed.append(origin)
            }
        )
        XCTAssertTrue(transport.overlapAudioPrepareWithRoomConnect)

        // Reject userinfo/credentials and invalid schemes.
        transport.prewarmConnection(url: "wss://user:pass@sfu.example.com:7880/rtc?access_token=jwt")
        transport.prewarmConnection(url: "ftp://sfu.example.com")
        XCTAssertTrue(prewarmed.isEmpty)

        // Valid URL sanitized to scheme://host:port and deduplicated.
        transport.prewarmConnection(url: "wss://sfu.example.com/rtc?access_token=jwt")
        transport.prewarmConnection(url: "wss://sfu.example.com:443/other")
        XCTAssertEqual(prewarmed, ["wss://sfu.example.com:443"])
    }

    func testPlatformVoiceProcessingPolicyLifecycleAndLiveToggle() async {
        let driver = MockAlwaysPreparedDriver()
        let coordinator = AudioEngineLifecycleCoordinator(driver: driver)

        // Never invoked during initialization or while disconnected.
        XCTAssertTrue(driver.platformPolicyCalls.isEmpty)
        XCTAssertNil(coordinator.lastPlatformVoiceProcessingAllowed)

        var nonDuckingConfig = AudioProcessingConfig.preset(.voice)
        nonDuckingConfig.preferNonDuckingVoiceMode = true

        // Cold connect applies setPlatformVoiceProcessingAllowed(false) BEFORE alwaysPrepared(true).
        coordinator.beginGeneration(1)
        let coldAction = await coordinator.prepareIfNeeded(
            generation: 1,
            shouldEnableMic: true,
            config: nonDuckingConfig,
            isWarmSwitch: false
        )
        XCTAssertEqual(coldAction, .enabled)
        XCTAssertEqual(driver.platformPolicyCalls, [false])
        XCTAssertEqual(driver.eventOrder, ["platformAllowed:false", "alwaysPrepared:true"])
        XCTAssertEqual(coordinator.lastPlatformVoiceProcessingAllowed, false)
        XCTAssertEqual(coordinator.platformPolicyUpdateCount, 1)

        // Warm switch with unchanged policy does not call setPlatformVoiceProcessingAllowed again.
        coordinator.beginGeneration(2)
        let warmReused = await coordinator.prepareIfNeeded(
            generation: 2,
            shouldEnableMic: true,
            config: nonDuckingConfig,
            isWarmSwitch: true
        )
        XCTAssertEqual(warmReused, .reused)
        XCTAssertEqual(driver.platformPolicyCalls, [false])
        XCTAssertEqual(coordinator.platformPolicyUpdateCount, 1)

        // User explicitly opts into Apple system VPIO while connected.
        var vpioConfig = nonDuckingConfig
        vpioConfig.preferNonDuckingVoiceMode = false
        coordinator.beginGeneration(3)
        let warmUpdated = await coordinator.prepareIfNeeded(
            generation: 3,
            shouldEnableMic: true,
            config: vpioConfig,
            isWarmSwitch: true
        )
        XCTAssertEqual(warmUpdated, .enabled)
        XCTAssertEqual(driver.platformPolicyCalls, [false, true])
        XCTAssertEqual(coordinator.lastPlatformVoiceProcessingAllowed, true)
        XCTAssertEqual(coordinator.platformPolicyUpdateCount, 2)
        XCTAssertEqual(coordinator.restartCount, 1)

        // Same policy via applyPlatformVoiceProcessingPolicy is a no-op.
        let noop = await coordinator.applyPlatformVoiceProcessingPolicy(
            generation: 3,
            allowPlatformVoiceProcessing: true
        )
        XCTAssertTrue(noop)
        XCTAssertEqual(driver.platformPolicyCalls, [false, true])

        // Stale generation cannot mutate policy.
        let stale = await coordinator.applyPlatformVoiceProcessingPolicy(
            generation: 2,
            allowPlatformVoiceProcessing: false
        )
        XCTAssertFalse(stale)
        XCTAssertEqual(driver.platformPolicyCalls, [false, true])

        // Disconnect clears cached policy without touching platform VPIO driver setter.
        _ = await coordinator.disable(generation: 3, reason: "disconnect")
        XCTAssertNil(coordinator.lastPlatformVoiceProcessingAllowed)
        XCTAssertEqual(driver.platformPolicyCalls, [false, true])

        // Disconnected LiveKitVoiceTransport never touches driver or reports stale backend status.
        let freshDriver = MockAlwaysPreparedDriver()
        let transport = LiveKitVoiceTransport(audioEngineAlwaysPreparedDriver: freshDriver)
        XCTAssertNil(transport.audioProcessingBackendStatus)
        XCTAssertTrue(freshDriver.platformPolicyCalls.isEmpty)
        transport.setAudioQualityPreferences(UserAudioQualityPreferences(preferNonDuckingVoiceMode: false))
        XCTAssertTrue(freshDriver.platformPolicyCalls.isEmpty)
        XCTAssertNil(transport.audioProcessingBackendStatus)
    }
}

private actor ParallelTracker {
    var entered: [String] = []
    var current = 0
    var maxConcurrency = 0

    func markEntered(_ id: String) {
        entered.append(id)
        current += 1
        maxConcurrency = max(maxConcurrency, current)
    }

    func markExited(_ id: String) {
        current -= 1
    }

    func snapshot() -> (entered: [String], maxConcurrency: Int) {
        (entered, maxConcurrency)
    }
}
