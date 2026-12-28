import Combine
import Darwin
import Foundation
@testable import MumboCore
import XCTest

final class PerRemoteAudioDSPAndChannelMappingTests: XCTestCase {
    private static let timebase: mach_timebase_info_data_t = {
        var info = mach_timebase_info_data_t()
        mach_timebase_info(&info)
        return info
    }()

    @inline(__always)
    private static func nowNanoseconds() -> UInt64 {
        let ticks = mach_absolute_time()
        return (ticks &* UInt64(timebase.numer)) / UInt64(timebase.denom)
    }

    // MARK: - Custom Audio I/O & AEC/ERLE Gate

    func testCustomRendererDefaultsOffAndSyntheticReportCannotUnlockGate() {
        XCTAssertFalse(MumboCustomAudioIOGate.defaultCustomRendererEnabled)

        let syntheticReport = MumboAECERLEReport(
            label: "offline-synthetic",
            hardwareDeviceVerified: false,
            erleDB: 28.0,
            doubleTalkClipRatio: 0.0,
            howlingDetected: false,
            latency: MumboLatencySummary(
                sampleCount: 100,
                minUs: 30,
                meanUs: 50,
                p50Us: 48,
                p95Us: 65,
                p99Us: 80,
                maxUs: 120
            )
        )
        let verdict = MumboCustomAudioIOGate.evaluate(report: syntheticReport)
        XCTAssertFalse(verdict.passed)
        XCTAssertFalse(verdict.allowDefaultCustomRenderer)
        XCTAssertTrue(verdict.failureReasons.contains { $0.localizedCaseInsensitiveContains("pending") })
    }

    func testAECERLEGateEvaluatesThresholdsStrictly() {
        let passingHardware = MumboAECERLEReport(
            label: "macOS+iOS-hardware-rig",
            hardwareDeviceVerified: true,
            erleDB: 19.5,
            doubleTalkClipRatio: 0.002,
            howlingDetected: false,
            latency: MumboLatencySummary(
                sampleCount: 2_000,
                minUs: 25,
                meanUs: 52,
                p50Us: 49,
                p95Us: 68,
                p99Us: 92,
                maxUs: 220
            )
        )
        XCTAssertTrue(MumboCustomAudioIOGate.evaluate(report: passingHardware).allowDefaultCustomRenderer)

        let lowERLE = MumboAECERLEReport(
            label: "low-erle",
            hardwareDeviceVerified: true,
            erleDB: 8.0,
            doubleTalkClipRatio: 0.0,
            howlingDetected: false,
            latency: passingHardware.latency
        )
        XCTAssertFalse(MumboCustomAudioIOGate.evaluate(report: lowERLE).passed)

        let howling = MumboAECERLEReport(
            label: "howling",
            hardwareDeviceVerified: true,
            erleDB: 22.0,
            doubleTalkClipRatio: 0.0,
            howlingDetected: true,
            latency: passingHardware.latency
        )
        XCTAssertFalse(MumboCustomAudioIOGate.evaluate(report: howling).passed)

        let p99Overrun = MumboAECERLEReport(
            label: "p99-overrun",
            hardwareDeviceVerified: true,
            erleDB: 22.0,
            doubleTalkClipRatio: 0.0,
            howlingDetected: false,
            latency: MumboLatencySummary(
                sampleCount: 2_000,
                minUs: 100,
                meanUs: 1_200,
                p50Us: 900,
                p95Us: 2_100,
                p99Us: 3_100,
                maxUs: 6_500
            )
        )
        XCTAssertFalse(MumboCustomAudioIOGate.evaluate(report: p99Overrun).passed)
    }

    func testAECERLEHarnessMetricsAndHowlingDetection() {
        let count = 4_800
        let farEnd = (0..<count).map { i in
            0.4 * sinf(2.0 * Float.pi * 440.0 * Float(i) / 48_000.0)
        }
        let echo = MumboAECERLEHarness.simulateEchoPath(farEnd: farEnd, delaySamples: 120, attenuation: 0.5)
        let wellCancelled = echo.map { $0 * 0.08 } // ~21.9 dB attenuation
        let uncancelled = echo

        XCTAssertGreaterThan(MumboAECERLEHarness.computeERLEdB(echoSignal: echo, residualSignal: wellCancelled), 20.0)
        XCTAssertEqual(MumboAECERLEHarness.computeERLEdB(echoSignal: echo, residualSignal: uncancelled), 0.0, accuracy: 0.05)

        // Howling runaway growth detection
        var runaway = [Float](repeating: 0.0, count: 480 * 8)
        for i in 0..<runaway.count {
            let amp = 0.04 * powf(1.35, Float(i / 480))
            runaway[i] = min(1.0, amp) * sinf(2.0 * Float.pi * 1_200.0 * Float(i) / 48_000.0)
        }
        XCTAssertTrue(MumboAECERLEHarness.detectHowling(samples: runaway, blockSize: 480))
        XCTAssertFalse(MumboAECERLEHarness.detectHowling(samples: wellCancelled, blockSize: 480))

        // Clipping ratio
        let clipInput: [Float] = [0.1, -0.5, 0.995, -1.0, Float.nan, 0.2]
        XCTAssertEqual(MumboAECERLEHarness.computeClippingRatio(samples: clipInput), 0.5, accuracy: 0.0001)
    }

    func testResidualEchoSuppressorAchievesGateERLEWithNoHowlingAndPreservesDoubleTalk() {
        let blockSize = 480
        let totalBlocks = 20
        let totalSamples = blockSize * totalBlocks

        // Broadband speech-like pseudo-random excitation so lag estimation & FIR identification are realistic.
        var lfsr: UInt32 = 0xACE1
        func nextWhiteSample() -> Float {
            let bit = ((lfsr >> 0) ^ (lfsr >> 2) ^ (lfsr >> 3) ^ (lfsr >> 5)) & 1
            lfsr = (lfsr >> 1) | (bit << 15)
            return (Float(lfsr & 0xFFFF) / 32_768.0) - 1.0
        }

        let farEnd: [Float] = (0..<totalSamples).map { i in
            let envelope = 0.55 + 0.35 * sinf(2.0 * Float.pi * 3.0 * Float(i) / 48_000.0)
            return envelope * 0.45 * nextWhiteSample()
        }
        let echo = MumboAECERLEHarness.simulateEchoPath(farEnd: farEnd, delaySamples: 120, attenuation: 0.45)

        let suppressor = MumboResidualEchoSuppressor()
        var residualOutput = echo

        // Phase 1: Pure echo-path cancellation block-by-block.
        for block in 0..<totalBlocks {
            let start = block * blockSize
            let end = start + blockSize
            var farBlock = Array(farEnd[start..<end])
            var micBlock = Array(residualOutput[start..<end])

            farBlock.withUnsafeBufferPointer { farPtr in
                micBlock.withUnsafeMutableBufferPointer { micPtr in
                    var chPtr = micPtr.baseAddress!
                    withUnsafePointer(to: &chPtr) { chList in
                        suppressor.processInPlace(
                            channels: chList,
                            channelCount: 1,
                            frameCount: blockSize,
                            farEndMono: farPtr.baseAddress,
                            farEndFrameCount: blockSize,
                            sampleScale: 1.0,
                            farEndSampleScale: 1.0
                        )
                    }
                }
            }
            residualOutput.replaceSubrange(start..<end, with: micBlock)
        }

        // Measure steady-state ERLE on second half after adaptive filter convergence.
        let steadyStart = totalSamples / 2
        let steadyEcho = Array(echo[steadyStart..<totalSamples])
        let steadyResidual = Array(residualOutput[steadyStart..<totalSamples])
        let measuredERLE = MumboAECERLEHarness.computeERLEdB(echoSignal: steadyEcho, residualSignal: steadyResidual)
        let clipRatio = MumboAECERLEHarness.computeClippingRatio(samples: residualOutput)
        let howling = MumboAECERLEHarness.detectHowling(samples: residualOutput, blockSize: blockSize)

        XCTAssertGreaterThanOrEqual(measuredERLE, MumboCustomAudioIOGate.requiredMinimumERLEdB)
        XCTAssertLessThanOrEqual(clipRatio, MumboCustomAudioIOGate.maxAllowedDoubleTalkClipRatio)
        XCTAssertFalse(howling)

        let telemetry = suppressor.telemetrySnapshot()
        XCTAssertTrue(telemetry.farEndReferenceActive)
        XCTAssertTrue(telemetry.residualFallbackActive)
        XCTAssertGreaterThanOrEqual(telemetry.erleDB, MumboCustomAudioIOGate.requiredMinimumERLEdB)
        XCTAssertLessThanOrEqual(telemetry.doubleTalkClipRatio, MumboCustomAudioIOGate.maxAllowedDoubleTalkClipRatio)
        XCTAssertFalse(telemetry.howlingDetected)
        XCTAssertFalse(telemetry.hardwareDeviceVerified)
        XCTAssertTrue(telemetry.isSyntheticOrPostAPM)

        // Gate check: synthetic telemetry MUST NEVER unlock default custom renderer.
        let latency = MumboLatencySummary(
            sampleCount: 100,
            minUs: 20,
            meanUs: 45,
            p50Us: 42,
            p95Us: 60,
            p99Us: 75,
            maxUs: 120
        )
        let report = MumboAECERLEHarness.makeReport(
            label: "synthetic-residual-aec",
            telemetry: telemetry,
            latency: latency
        )
        let verdict = MumboCustomAudioIOGate.evaluate(report: report)
        XCTAssertFalse(verdict.allowDefaultCustomRenderer)
        XCTAssertFalse(MumboCustomAudioIOGate.defaultCustomRendererEnabled)

        // Phase 2: Simulated double-talk (simultaneous near-end speech + far-end echo).
        let doubleTalkBlocks = 10
        let dtSamples = blockSize * doubleTalkBlocks
        let dtFar: [Float] = (0..<dtSamples).map { i in
            0.35 * sinf(2.0 * Float.pi * 520.0 * Float(i) / 48_000.0) + 0.15 * nextWhiteSample()
        }
        let dtEcho = MumboAECERLEHarness.simulateEchoPath(farEnd: dtFar, delaySamples: 120, attenuation: 0.35)
        let nearEnd: [Float] = (0..<dtSamples).map { i in
            0.50 * sinf(2.0 * Float.pi * 1_100.0 * Float(i) / 48_000.0)
        }
        var dtOutput = (0..<dtSamples).map { dtEcho[$0] + nearEnd[$0] }

        for block in 0..<doubleTalkBlocks {
            let start = block * blockSize
            let end = start + blockSize
            var farBlock = Array(dtFar[start..<end])
            var micBlock = Array(dtOutput[start..<end])

            farBlock.withUnsafeBufferPointer { farPtr in
                micBlock.withUnsafeMutableBufferPointer { micPtr in
                    var chPtr = micPtr.baseAddress!
                    withUnsafePointer(to: &chPtr) { chList in
                        suppressor.processInPlace(
                            channels: chList,
                            channelCount: 1,
                            frameCount: blockSize,
                            farEndMono: farPtr.baseAddress,
                            farEndFrameCount: blockSize,
                            sampleScale: 1.0,
                            farEndSampleScale: 1.0
                        )
                    }
                }
            }
            dtOutput.replaceSubrange(start..<end, with: micBlock)
        }

        let dtClipRatio = MumboAECERLEHarness.computeClippingRatio(samples: dtOutput)
        let dtHowling = MumboAECERLEHarness.detectHowling(samples: dtOutput, blockSize: blockSize)
        XCTAssertLessThanOrEqual(dtClipRatio, MumboCustomAudioIOGate.maxAllowedDoubleTalkClipRatio)
        XCTAssertFalse(dtHowling)

        // Confirm near-end speech energy is meaningfully preserved during double-talk.
        let nearEndRMS = sqrt(nearEnd.reduce(0.0) { $0 + Double($1 * $1) } / Double(dtSamples))
        let dtOutRMS = sqrt(dtOutput.reduce(0.0) { $0 + Double($1 * $1) } / Double(dtSamples))
        XCTAssertGreaterThan(dtOutRMS, nearEndRMS * 0.5)
    }

    func testVoiceEnhancementRuntimeStateDecodesLegacyJSONWithoutAECTelemetry() throws {
        let legacyJSON = """
        {
          "configuredTier": "studio_ai",
          "activeTier": "standard",
          "fallbackReason": "rtf_budget_exceeded",
          "rtfEstimate": 0.72,
          "isBypassedForHiRes": false,
          "activeFallbackTier": "standard",
          "statusMessage": "Legacy payload"
        }
        """
        let decoded = try JSONDecoder().decode(VoiceEnhancementRuntimeState.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.configuredTier, .studioAI)
        XCTAssertEqual(decoded.activeTier, .standard)
        XCTAssertEqual(decoded.fallbackReason, .rtfBudgetExceeded)
        XCTAssertNil(decoded.aecTelemetry)
        XCTAssertTrue(decoded.isDegraded)

        let telemetry = VoiceEnhancementAECTelemetry(
            erleDB: 22.5,
            doubleTalkClipRatio: 0.001,
            howlingDetected: false,
            residualFallbackActive: true,
            farEndReferenceActive: true,
            hardwareDeviceVerified: false
        )
        let roundTripped = try JSONDecoder().decode(
            VoiceEnhancementRuntimeState.self,
            from: JSONEncoder().encode(
                VoiceEnhancementRuntimeState(
                    configuredTier: .standard,
                    activeTier: .standard,
                    fallbackReason: .residualEchoFallback,
                    aecTelemetry: telemetry
                )
            )
        )
        XCTAssertEqual(roundTripped.aecTelemetry, telemetry)
        XCTAssertEqual(roundTripped.fallbackReason, .residualEchoFallback)
        XCTAssertFalse(roundTripped.isDegraded)
    }

    // MARK: - Multichannel Input Channel Mapping & Clamping

    func testChannelMappingClampsOnDeviceChannelCountDrop() {
        let mapping = MumboInputChannelMapping(
            mode: .stereoPair,
            monoChannel: 7,
            stereoLeftChannel: 5,
            stereoRightChannel: 8
        )

        let eightCh = mapping.clamped(forDeviceChannelCount: 8)
        XCTAssertEqual(eightCh.monoChannel, 7)
        XCTAssertEqual(eightCh.stereoLeftChannel, 5)
        XCTAssertEqual(eightCh.stereoRightChannel, 8)

        let twoCh = mapping.clamped(forDeviceChannelCount: 2)
        XCTAssertEqual(twoCh.monoChannel, 2)
        XCTAssertEqual(twoCh.stereoLeftChannel, 2)
        XCTAssertEqual(twoCh.stereoRightChannel, 2)

        let oneCh = mapping.clamped(forDeviceChannelCount: 1)
        XCTAssertEqual(oneCh.monoChannel, 1)
        XCTAssertEqual(oneCh.stereoLeftChannel, 1)
        XCTAssertEqual(oneCh.stereoRightChannel, 1)

        // Zero / negative device channel count must never crash or produce < 1 index.
        let zeroCh = mapping.clamped(forDeviceChannelCount: 0)
        XCTAssertEqual(zeroCh.monoChannel, 1)
        XCTAssertEqual(zeroCh.stereoLeftChannel, 1)
        XCTAssertEqual(zeroCh.stereoRightChannel, 1)

        let extreme = MumboInputChannelMapping(
            mode: .stereoPair,
            monoChannel: Int.max,
            stereoLeftChannel: -42,
            stereoRightChannel: 0
        )
        XCTAssertEqual(extreme.clamped(forDeviceChannelCount: 4).monoChannel, 4)
        XCTAssertEqual(extreme.clamped(forDeviceChannelCount: 4).stereoLeftChannel, 1)
        XCTAssertEqual(extreme.clamped(forDeviceChannelCount: 4).stereoRightChannel, 1)

        // Safe zero-based resolution even when caller drops from 8ch -> 1ch abruptly.
        let resolvedOne = mapping.resolvedZeroBasedIndices(forSourceChannelCount: 1)
        XCTAssertEqual(resolvedOne.left, 0)
        XCTAssertEqual(resolvedOne.right, 0)
    }

    func testChannelMappingRealTimeApplyMonoSwappedPairAndChannelDrop() {
        let frames = 16
        let ch0 = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let ch1 = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let ch2 = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let ch3 = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let ptrs = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 4)
        defer {
            ch0.deallocate()
            ch1.deallocate()
            ch2.deallocate()
            ch3.deallocate()
            ptrs.deallocate()
        }
        ptrs[0] = ch0
        ptrs[1] = ch1
        ptrs[2] = ch2
        ptrs[3] = ch3

        func resetBuffers() {
            for i in 0..<frames {
                ch0[i] = 0.1
                ch1[i] = 0.2
                ch2[i] = 0.3
                ch3[i] = 0.4
            }
        }

        // 1. Mono channel 3 selected on 4-channel buffer -> ch0 & ch1 receive 0.3.
        resetBuffers()
        let mono3 = MumboInputChannelMapping(mode: .mono, monoChannel: 3)
        mono3.applyInPlaceNonInterleaved(channels: ptrs, sourceChannelCount: 4, frameCount: frames)
        XCTAssertEqual(ch0[0], 0.3, accuracy: 0.0001)
        XCTAssertEqual(ch1[0], 0.3, accuracy: 0.0001)

        // 2. Swapped stereo pair (L=2, R=1) does not alias/overwrite R with L.
        resetBuffers()
        let swapped = MumboInputChannelMapping(mode: .stereoPair, stereoLeftChannel: 2, stereoRightChannel: 1)
        swapped.applyInPlaceNonInterleaved(channels: ptrs, sourceChannelCount: 2, frameCount: frames)
        XCTAssertEqual(ch0[0], 0.2, accuracy: 0.0001)
        XCTAssertEqual(ch1[0], 0.1, accuracy: 0.0001)

        // 3. Channel drop: stereo pair (5, 6) applied to 2ch buffer clamps safely to ch2 (index 1) -> no crash/NaN.
        resetBuffers()
        ch1[0] = Float.nan
        let dropped = MumboInputChannelMapping(mode: .stereoPair, stereoLeftChannel: 5, stereoRightChannel: 6)
        dropped.applyInPlaceNonInterleaved(channels: ptrs, sourceChannelCount: 2, frameCount: frames)
        XCTAssertEqual(ch0[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(ch1[0], 0.0, accuracy: 0.0001)
        XCTAssertEqual(ch0[1], 0.2, accuracy: 0.0001)
        XCTAssertEqual(ch1[1], 0.2, accuracy: 0.0001)
    }

    @MainActor
    func testPreferencesPersistsAndClampsInputChannelMapping() {
        let suiteName = "mumbo.tests.channelMap.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let store = MumboPreferencesStore(userDefaults: defaults)
        store.inputChannelMapping = MumboInputChannelMapping(
            mode: .stereoPair,
            monoChannel: 6,
            stereoLeftChannel: 5,
            stereoRightChannel: 6
        )

        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.inputChannelMapping.mode, .stereoPair)
        XCTAssertEqual(reloaded.inputChannelMapping.stereoLeftChannel, 5)
        XCTAssertEqual(reloaded.inputChannelMapping.stereoRightChannel, 6)

        reloaded.clampInputChannelMapping(forDeviceChannelCount: 2)
        XCTAssertEqual(reloaded.inputChannelMapping.monoChannel, 2)
        XCTAssertEqual(reloaded.inputChannelMapping.stereoLeftChannel, 2)
        XCTAssertEqual(reloaded.inputChannelMapping.stereoRightChannel, 2)

        // Corrupt persisted payload falls back safely to default.
        defaults.set(Data("{invalid".utf8), forKey: "mumbo.prefs.inputChannelMapping.v1")
        let recovered = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(recovered.inputChannelMapping, .default)
    }

    // MARK: - Per-Remote Built-In DSP Pool (<= 8 tracks, ramping, Safe Mode, zero-lock churn)

    func testPerRemoteDSPPoolEnforcesEightTrackCap() {
        let pool = MumboPerRemoteDSPTrackPool(maxTracks: 8)
        for i in 0..<8 {
            let slot = pool.assignOrUpdateTrack(
                identity: "user-\(i)",
                params: MumboPerRemoteTrackParams(identity: "user-\(i)", gain: 1.0)
            )
            XCTAssertNotNil(slot)
        }
        XCTAssertEqual(pool.activeTrackCount, 8)

        // 9th distinct participant rejected cleanly without crash.
        XCTAssertNil(
            pool.assignOrUpdateTrack(
                identity: "user-8",
                params: MumboPerRemoteTrackParams(identity: "user-8", gain: 1.0)
            )
        )
        XCTAssertEqual(pool.activeTrackCount, 8)

        // Removing one frees its slot for reuse.
        XCTAssertTrue(pool.removeTrack(identity: "user-3"))
        XCTAssertEqual(pool.activeTrackCount, 7)
        XCTAssertNotNil(
            pool.assignOrUpdateTrack(
                identity: "user-8",
                params: MumboPerRemoteTrackParams(identity: "user-8", gain: 1.0)
            )
        )
        XCTAssertEqual(pool.activeTrackCount, 8)
    }

    func testPerRemoteJoinAndLeaveRampingIsClickFree() {
        let frames = 480
        let pool = MumboPerRemoteDSPTrackPool(maxTracks: 8, sampleRateHz: 48_000.0, rampFrames: 128)
        guard let slot = pool.assignOrUpdateTrack(
            identity: "alice",
            params: MumboPerRemoteTrackParams(
                identity: "alice",
                gain: 1.0,
                bypassed: true, // isolate ramp envelope
                sidechainSourceSlot: -1,
                targetActive: true
            )
        ) else {
            return XCTFail("Expected slot assignment")
        }

        // Join ramp: 0.0 -> 1.0 over 128 frames with max sample step < 0.02.
        var joinL = [Float](repeating: 0.5, count: frames)
        var joinR = [Float](repeating: 0.5, count: frames)
        joinL.withUnsafeMutableBufferPointer { lPtr in
            joinR.withUnsafeMutableBufferPointer { rPtr in
                pool.processTrackInPlace(slotIndex: slot, left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: frames)
            }
        }
        var maxJoinStep: Float = 0.0
        for i in 1..<frames {
            maxJoinStep = max(maxJoinStep, abs(joinL[i] - joinL[i - 1]))
        }
        XCTAssertLessThan(maxJoinStep, 0.02)
        XCTAssertEqual(pool.currentGainRamp(slotIndex: slot), 1.0, accuracy: 0.0001)
        XCTAssertEqual(joinL.last ?? 0.0, 0.5, accuracy: 0.001)

        // Leave ramp: 1.0 -> 0.0 over 128 frames with max sample step < 0.02.
        XCTAssertTrue(pool.removeTrack(identity: "alice"))
        var leaveL = [Float](repeating: 0.5, count: frames)
        var leaveR = [Float](repeating: 0.5, count: frames)
        leaveL.withUnsafeMutableBufferPointer { lPtr in
            leaveR.withUnsafeMutableBufferPointer { rPtr in
                pool.processTrackInPlace(slotIndex: slot, left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: frames)
            }
        }
        var maxLeaveStep: Float = 0.0
        for i in 1..<frames {
            maxLeaveStep = max(maxLeaveStep, abs(leaveL[i] - leaveL[i - 1]))
        }
        XCTAssertLessThan(maxLeaveStep, 0.02)
        XCTAssertEqual(pool.currentGainRamp(slotIndex: slot), 0.0, accuracy: 0.0001)
        XCTAssertEqual(leaveL.last ?? 1.0, 0.0, accuracy: 0.001)
    }

    func testPerRemoteSafeModeFallbackBypassesDSPImmediately() {
        let frames = 256
        let pool = MumboPerRemoteDSPTrackPool(maxTracks: 8)
        guard let slot = pool.assignOrUpdateTrack(
            identity: "bob",
            params: MumboPerRemoteTrackParams(
                identity: "bob",
                gain: 0.1,
                bypassed: false,
                hpfHz: 200.0,
                midGainDB: 6.0,
                sidechainSourceSlot: 0,
                duckerThresholdLinear: 0.02,
                duckerRatio: 8.0,
                targetActive: true
            )
        ) else {
            return XCTFail("Expected slot")
        }

        let input = (0..<frames).map { i in 0.4 * sinf(2.0 * Float.pi * 300.0 * Float(i) / 48_000.0) }
        pool.setSafeMode(true)
        XCTAssertTrue(pool.isSafeModeEnabled)

        var safeL = input
        var safeR = input
        safeL.withUnsafeMutableBufferPointer { lPtr in
            safeR.withUnsafeMutableBufferPointer { rPtr in
                pool.processTrackInPlace(slotIndex: slot, left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: frames)
            }
        }
        for i in 0..<frames {
            XCTAssertEqual(safeL[i], input[i], accuracy: 0.000_001)
            XCTAssertEqual(safeR[i], input[i], accuracy: 0.000_001)
        }
        XCTAssertEqual(pool.lastDuckGain(slotIndex: slot), 1.0, accuracy: 0.0001)
    }

    func testPerRemoteConcurrentChurnAndP99LatencyReport() {
        let frames = 480
        let pool = MumboPerRemoteDSPTrackPool(maxTracks: 8, sampleRateHz: 48_000.0, rampFrames: 128)
        for i in 0..<8 {
            _ = pool.assignOrUpdateTrack(
                identity: "speaker-\(i)",
                params: MumboPerRemoteTrackParams(
                    identity: "speaker-\(i)",
                    gain: 0.85,
                    hpfHz: 80.0,
                    midFreqHz: 3_000.0,
                    midGainDB: 2.5,
                    sidechainSourceSlot: 0,
                    duckerThresholdLinear: 0.06,
                    duckerRatio: 4.0,
                    targetActive: true
                )
            )
        }

        let workL = (0..<8).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
        let workR = (0..<8).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
        let ptrsL = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 8)
        let ptrsR = UnsafeMutablePointer<UnsafeMutablePointer<Float>>.allocate(capacity: 8)
        let mixL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let mixR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer {
            for i in 0..<8 {
                workL[i].deallocate()
                workR[i].deallocate()
            }
            ptrsL.deallocate()
            ptrsR.deallocate()
            mixL.deallocate()
            mixR.deallocate()
        }
        for i in 0..<8 {
            ptrsL[i] = workL[i]
            ptrsR[i] = workR[i]
        }

        let warmup = 100
        let measure = 1_000
        var samplesNs = [UInt64](repeating: 0, count: measure)
        for iter in 0..<(warmup + measure) {
            pool.setLocalInputPreFaderRMS((iter % 10 < 5) ? 0.30 : 0.0)
            for i in 0..<8 {
                for f in 0..<frames {
                    let s = 0.2 * sinf(2.0 * Float.pi * Float(180 + i * 90) * Float(f) / 48_000.0)
                    workL[i][f] = s
                    workR[i][f] = s
                }
            }
            let t0 = Self.nowNanoseconds()
            pool.processMix(
                trackLeft: ptrsL,
                trackRight: ptrsR,
                trackCount: 8,
                frameCount: frames,
                outputLeft: mixL,
                outputRight: mixR
            )
            let t1 = Self.nowNanoseconds()
            if iter >= warmup {
                samplesNs[iter - warmup] = t1 &- t0
            }
        }
        XCTAssertFalse(MumboAudioDSPHelpers.hasNonFiniteSample(mixL, count: frames))
        XCTAssertFalse(MumboAudioDSPHelpers.hasNonFiniteSample(mixR, count: frames))

        let summary = MumboLatencySummary.compute(nanoseconds: &samplesNs)
        #if DEBUG
        let cfg = "debug"
        #else
        let cfg = "release"
        #endif
        print(
            String(
                format: "[BENCH-319][%@] PerRemotePool(8x built-in DSP+sidechain+mix @ 48kHz/480f): mean=%.2fµs p50=%.2fµs p95=%.2fµs p99=%.2fµs max=%.2fµs (p99=%.2f%% of 10ms budget)",
                cfg, summary.meanUs, summary.p50Us, summary.p95Us, summary.p99Us, summary.maxUs, summary.p99BudgetPercent()
            )
        )

        // Concurrent churn stress check: zero crashes, zero NaN, all hazard pointers reclaimed.
        let stopFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        stopFlag.initialize(to: 0)
        defer {
            stopFlag.deinitialize(count: 1)
            stopFlag.deallocate()
        }
        let started = DispatchSemaphore(value: 0)
        let done = expectation(description: "per-remote churn reader done")
        DispatchQueue.global(qos: .userInteractive).async {
            var bufL = [Float](repeating: 0.2, count: frames)
            var bufR = [Float](repeating: 0.2, count: frames)
            var sawNonFinite = false
            var count = 0
            started.signal()
            while MumboLockFreeAtomics.loadInt32(stopFlag) == 0 || count < 20 {
                let slot = count % 8
                bufL.withUnsafeMutableBufferPointer { lPtr in
                    bufR.withUnsafeMutableBufferPointer { rPtr in
                        pool.processTrackInPlace(slotIndex: slot, left: lPtr.baseAddress!, right: rPtr.baseAddress!, frameCount: frames)
                    }
                }
                if bufL.contains(where: { !$0.isFinite }) || bufR.contains(where: { !$0.isFinite }) {
                    sawNonFinite = true
                }
                count += 1
            }
            XCTAssertFalse(sawNonFinite)
            done.fulfill()
        }
        XCTAssertEqual(started.wait(timeout: .now() + 2.0), .success)
        for round in 0..<160 {
            let id = "speaker-\(round % 8)"
            if round % 5 == 0 {
                _ = pool.removeTrack(identity: id)
            } else {
                _ = pool.assignOrUpdateTrack(
                    identity: id,
                    params: MumboPerRemoteTrackParams(
                        identity: id,
                        gain: 0.9,
                        midGainDB: (round % 2 == 0) ? 2.0 : -1.0,
                        sidechainSourceSlot: (round % 3 == 0) ? 0 : -1,
                        targetActive: true
                    )
                )
            }
            if round % 8 == 0 {
                _ = pool.reclaimRetired()
            }
        }
        MumboLockFreeAtomics.storeInt32(1, to: stopFlag)
        wait(for: [done], timeout: 5.0)
        _ = pool.reclaimRetired()
        XCTAssertEqual(pool.retiredCount(), 0)
    }

    // MARK: - Issue #902: inputChannelMapping Sync Loop Regression Tests

    @MainActor
    func testSessionStoreSyncWithOneChannelMicAndSynchronousOnStateChangeDoesNotRecurse() {
        let suiteName = "mumbo.tests.issue902.reentry.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = MumboPreferencesStore(userDefaults: defaults)
        preferences.inputChannelMapping = .default
        XCTAssertEqual(preferences.inputChannelMapping.stereoRightChannel, 2)

        let oneChannelMic = MumboAudioDevice(
            id: "builtin-mic-1ch",
            name: "Built-in Microphone",
            isDefault: true,
            channelCount: 1
        )
        let spy = ReentrantInputChannelMappingSpyTransport(
            inputDevices: [oneChannelMic],
            selectedInputDeviceID: oneChannelMic.id,
            initialMapping: .default,
            emitStateChangeSynchronously: true
        )

        let store = MumboSessionStore(
            voiceTransport: spy,
            userDefaults: defaults,
            preferences: preferences
        )

        let expectedClamped = MumboInputChannelMapping.default.clamped(forDeviceChannelCount: 1)
        XCTAssertEqual(expectedClamped.stereoRightChannel, 1)
        XCTAssertEqual(store.selectedInputDeviceChannelCount, 1)
        XCTAssertEqual(preferences.inputChannelMapping, expectedClamped)
        XCTAssertEqual(spy.inputChannelMapping, expectedClamped)
        XCTAssertEqual(spy.setInputChannelMappingCalls, [expectedClamped])
        XCTAssertLessThanOrEqual(spy.onStateChangeInvocationCount, 1)

        // Subsequent transport refreshes must stay silent and never trigger redundant mapping updates.
        store.refreshAudioDevices()
        XCTAssertEqual(spy.setInputChannelMappingCalls, [expectedClamped])
        XCTAssertEqual(spy.onStateChangeInvocationCount, 1)

        // Clamped value is persisted cleanly across reloads.
        let reloaded = MumboPreferencesStore(userDefaults: defaults)
        XCTAssertEqual(reloaded.inputChannelMapping, expectedClamped)
    }

    @MainActor
    func testSessionStoreSkipsSetInputChannelMappingWhenTransportAlreadyMatchesClamped() {
        let suiteName = "mumbo.tests.issue902.skip.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = MumboPreferencesStore(userDefaults: defaults)
        preferences.inputChannelMapping = .default

        let oneChannelMic = MumboAudioDevice(
            id: "usb-mono-mic",
            name: "Mono USB Mic",
            isDefault: true,
            channelCount: 1
        )
        let alreadyClamped = MumboInputChannelMapping.default.clamped(forDeviceChannelCount: 1)
        let spy = ReentrantInputChannelMappingSpyTransport(
            inputDevices: [oneChannelMic],
            selectedInputDeviceID: oneChannelMic.id,
            initialMapping: alreadyClamped,
            emitStateChangeSynchronously: true
        )

        let store = MumboSessionStore(
            voiceTransport: spy,
            userDefaults: defaults,
            preferences: preferences
        )

        XCTAssertEqual(store.selectedInputDeviceChannelCount, 1)
        XCTAssertEqual(preferences.inputChannelMapping, alreadyClamped)
        XCTAssertEqual(spy.inputChannelMapping, alreadyClamped)
        XCTAssertTrue(spy.setInputChannelMappingCalls.isEmpty)
        XCTAssertEqual(spy.onStateChangeInvocationCount, 0)
    }

    @MainActor
    func testClampInputChannelMappingCoalescesReentrantCallsAndDropsDuplicateEmissions() {
        let suiteName = "mumbo.tests.issue902.coalesce.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = MumboPreferencesStore(userDefaults: defaults)
        preferences.inputChannelMapping = .default

        var emissions: [MumboInputChannelMapping] = []
        var cancellables = Set<AnyCancellable>()
        preferences.$inputChannelMapping
            .dropFirst()
            .sink { mapping in
                emissions.append(mapping)
                // Re-enter clamp while @Published willSet has not yet committed backing storage.
                preferences.clampInputChannelMapping(forDeviceChannelCount: 1)
            }
            .store(in: &cancellables)

        preferences.clampInputChannelMapping(forDeviceChannelCount: 1)
        XCTAssertEqual(emissions, [MumboInputChannelMapping.default.clamped(forDeviceChannelCount: 1)])
        XCTAssertEqual(preferences.inputChannelMapping.stereoRightChannel, 1)

        // Cascading device channel drop (4 -> 1) triggered re-entrantly during clamp converges cleanly.
        cancellables.removeAll()
        emissions.removeAll()
        preferences.inputChannelMapping = MumboInputChannelMapping(
            mode: .stereoPair,
            monoChannel: 8,
            stereoLeftChannel: 7,
            stereoRightChannel: 8
        )
        var didTriggerNestedDrop = false
        preferences.$inputChannelMapping
            .dropFirst()
            .sink { mapping in
                emissions.append(mapping)
                if !didTriggerNestedDrop {
                    didTriggerNestedDrop = true
                    preferences.clampInputChannelMapping(forDeviceChannelCount: 1)
                }
            }
            .store(in: &cancellables)

        preferences.clampInputChannelMapping(forDeviceChannelCount: 4)
        XCTAssertEqual(
            emissions,
            [
                MumboInputChannelMapping(mode: .stereoPair, monoChannel: 4, stereoLeftChannel: 4, stereoRightChannel: 4),
                MumboInputChannelMapping(mode: .stereoPair, monoChannel: 1, stereoLeftChannel: 1, stereoRightChannel: 1)
            ]
        )
        XCTAssertEqual(
            preferences.inputChannelMapping,
            MumboInputChannelMapping(mode: .stereoPair, monoChannel: 1, stereoLeftChannel: 1, stereoRightChannel: 1)
        )
    }

    @MainActor
    func testObservePreferencesTransmitModeAndShowPTTButtonDoNotReenterWillSetWrite() {
        let suiteName = "mumbo.tests.issue902.siblings.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let preferences = MumboPreferencesStore(userDefaults: defaults)
        let transport = MockVoiceTransport()
        let store = MumboSessionStore(
            voiceTransport: transport,
            userDefaults: defaults,
            preferences: preferences
        )

        var transmitModeEmissions: [MumboTransmitMode] = []
        var showPTTButtonEmissions: [Bool] = []
        var cancellables = Set<AnyCancellable>()
        preferences.$transmitMode
            .dropFirst()
            .sink { transmitModeEmissions.append($0) }
            .store(in: &cancellables)
        preferences.$showPTTButton
            .dropFirst()
            .sink { showPTTButtonEmissions.append($0) }
            .store(in: &cancellables)

        preferences.transmitMode = .ptt
        preferences.showPTTButton = true

        XCTAssertEqual(transmitModeEmissions, [.ptt])
        XCTAssertEqual(showPTTButtonEmissions, [true])
        XCTAssertEqual(store.transmitMode, .ptt)
        XCTAssertEqual(transport.lastTransmitMode, .ptt)
        XCTAssertTrue(store.showPTTButton)
    }
}

@MainActor
private final class ReentrantInputChannelMappingSpyTransport: VoiceTransport {
    private let base = MockVoiceTransport()
    private(set) var inputDevices: [MumboAudioDevice]
    private(set) var selectedInputDeviceID: String?
    private(set) var inputChannelMapping: MumboInputChannelMapping
    private(set) var setInputChannelMappingCalls: [MumboInputChannelMapping] = []
    private(set) var onStateChangeInvocationCount: Int = 0
    private let emitStateChangeSynchronously: Bool

    var onStateChange: (() -> Void)? {
        get { base.onStateChange }
        set { base.onStateChange = newValue }
    }

    init(
        inputDevices: [MumboAudioDevice],
        selectedInputDeviceID: String?,
        initialMapping: MumboInputChannelMapping,
        emitStateChangeSynchronously: Bool
    ) {
        self.inputDevices = inputDevices
        self.selectedInputDeviceID = selectedInputDeviceID
        self.inputChannelMapping = initialMapping
        self.emitStateChangeSynchronously = emitStateChangeSynchronously
    }

    func setInputChannelMapping(_ mapping: MumboInputChannelMapping) {
        setInputChannelMappingCalls.append(mapping)
        let channelCount = selectedInputDeviceID
            .flatMap { id in inputDevices.first(where: { $0.id == id })?.channelCount }
            ?? inputDevices.first(where: \.isDefault)?.channelCount
            ?? 2
        inputChannelMapping = mapping.clamped(forDeviceChannelCount: channelCount)
        if emitStateChangeSynchronously {
            onStateChangeInvocationCount += 1
            onStateChange?()
        }
    }

    var connectionState: VoiceConnectionState { base.connectionState }
    var mediaPlaneState: MediaPlaneState { base.mediaPlaneState }
    var lastDisconnectReason: MumboDisconnectReason? { base.lastDisconnectReason }
    var isMuted: Bool { base.isMuted }
    var isDeafened: Bool { base.isDeafened }
    var isServerMuted: Bool { base.isServerMuted }
    var isServerDeafened: Bool { base.isServerDeafened }
    var localAudioLevel: Float { base.localAudioLevel }
    var localInputMonitorLevel: Float { base.localInputMonitorLevel }
    var localInputMonitorDBFS: Float { base.localInputMonitorDBFS }
    var isLocalInputCaptureActive: Bool { base.isLocalInputCaptureActive }
    var participants: [MumboParticipant] { base.participants }
    var outputDevices: [MumboAudioDevice] { base.outputDevices }
    var selectedOutputDeviceID: String? { base.selectedOutputDeviceID }
    var rackMeterSnapshot: MumboAudioRackMeterSnapshot { base.rackMeterSnapshot }
    var audioProcessingConfig: AudioProcessingConfig { base.audioProcessingConfig }
    var audioProcessingBackendStatus: AudioProcessingBackendStatus? { base.audioProcessingBackendStatus }
    var connectionOptions: VoiceConnectionOptions {
        get { base.connectionOptions }
        set { base.connectionOptions = newValue }
    }
    var videoPublishDefaults: VideoPublishDefaults {
        get { base.videoPublishDefaults }
        set { base.videoPublishDefaults = newValue }
    }
    var channelMediaACL: ChannelMediaACL { base.channelMediaACL }
    var isScreenShareEnabled: Bool { base.isScreenShareEnabled }
    var isCameraEnabled: Bool { base.isCameraEnabled }
    var isRecording: Bool { base.isRecording }
    var screenShareCaptureBackend: ScreenShareCaptureBackend? { base.screenShareCaptureBackend }
    var remoteVideoTracks: [RemoteVideoTrackInfo] { base.remoteVideoTracks }
    var currentMediaQoS: MediaQoSSnapshot? { base.currentMediaQoS }
    var e2eeState: MumboE2EEState { base.e2eeState }
    var e2eeConfiguration: MumboE2EEConfiguration { base.e2eeConfiguration }
    var e2eeKeyIndex: Int32 { base.e2eeKeyIndex }
    var e2eeEpoch: UInt64 { base.e2eeEpoch }
    var onMediaStateChange: (() -> Void)? {
        get { base.onMediaStateChange }
        set { base.onMediaStateChange = newValue }
    }
    var onSDKReconnecting: (() -> Void)? {
        get { base.onSDKReconnecting }
        set { base.onSDKReconnecting = newValue }
    }
    var onSDKReconnected: (() -> Void)? {
        get { base.onSDKReconnected }
        set { base.onSDKReconnected = newValue }
    }
    var onDisconnectedWithReason: ((MumboDisconnectReason) -> Void)? {
        get { base.onDisconnectedWithReason }
        set { base.onDisconnectedWithReason = newValue }
    }
    var onChatMessageReceived: ((MumboChatMessage) -> Void)? {
        get { base.onChatMessageReceived }
        set { base.onChatMessageReceived = newValue }
    }
    var onChannelSwitchRequested: ((ChannelSwitchCommand) -> Void)? {
        get { base.onChannelSwitchRequested }
        set { base.onChannelSwitchRequested = newValue }
    }
    var onTextStreamReceived: ((MumboTextMessage) -> Void)? {
        get { base.onTextStreamReceived }
        set { base.onTextStreamReceived = newValue }
    }
    var onByteStreamReceived: ((MumboByteStreamMessage) -> Void)? {
        get { base.onByteStreamReceived }
        set { base.onByteStreamReceived = newValue }
    }
    var onTelemetryFrameReceived: ((MumboTelemetryFrame) -> Void)? {
        get { base.onTelemetryFrameReceived }
        set { base.onTelemetryFrameReceived = newValue }
    }
    var onE2EEStateChange: ((MumboE2EEState) -> Void)? {
        get { base.onE2EEStateChange }
        set { base.onE2EEStateChange = newValue }
    }
    var onE2EEKeyRotation: ((MumboE2EEKeyRotationEvent) -> Void)? {
        get { base.onE2EEKeyRotation }
        set { base.onE2EEKeyRotation = newValue }
    }
    var onE2EEDecryptionFailure: ((MumboE2EEDecryptionFailureEvent) -> Void)? {
        get { base.onE2EEDecryptionFailure }
        set { base.onE2EEDecryptionFailure = newValue }
    }
    var chatTransportMode: MumboChatTransportMode {
        get { base.chatTransportMode }
        set { base.chatTransportMode = newValue }
    }

    func connect(using joinToken: JoinTokenResponse) async throws { try await base.connect(using: joinToken) }
    func disconnect() async { await base.disconnect() }
    func configureE2EE(_ configuration: MumboE2EEConfiguration, initialKey: MumboE2EEKeyMaterial?) async throws {
        try await base.configureE2EE(configuration, initialKey: initialKey)
    }
    func rotateE2EEKey(keyData: Data, keyIndex: Int32?) async throws -> MumboE2EEKeyRotationEvent {
        try await base.rotateE2EEKey(keyData: keyData, keyIndex: keyIndex)
    }
    func ratchetE2EEKey(participantIdentity: String?, keyIndex: Int32?) async throws -> MumboE2EEKeyRotationEvent {
        try await base.ratchetE2EEKey(participantIdentity: participantIdentity, keyIndex: keyIndex)
    }
    func clearE2EEKeys() async { await base.clearE2EEKeys() }
    func setMuted(_ muted: Bool) async throws { try await base.setMuted(muted) }
    func setDeafened(_ deafened: Bool) async throws { try await base.setDeafened(deafened) }
    func setChannelMediaACL(_ acl: ChannelMediaACL) { base.setChannelMediaACL(acl) }
    func setScreenShareEnabled(_ enabled: Bool, includeAppAudio: Bool) async throws {
        try await base.setScreenShareEnabled(enabled, includeAppAudio: includeAppAudio)
    }
    func setCameraEnabled(_ enabled: Bool) async throws { try await base.setCameraEnabled(enabled) }
    func setRemoteVideoTrackSubscribed(trackID: String, subscribed: Bool) async throws {
        try await base.setRemoteVideoTrackSubscribed(trackID: trackID, subscribed: subscribed)
    }
    func selectInputDevice(id: String) async throws {
        selectedInputDeviceID = id
        try await base.selectInputDevice(id: id)
    }
    func selectOutputDevice(id: String) async throws { try await base.selectOutputDevice(id: id) }
    func setParticipantVolume(id: String, volume: Double) async { await base.setParticipantVolume(id: id, volume: volume) }
    func setParticipantLocalMuted(id: String, muted: Bool) async { await base.setParticipantLocalMuted(id: id, muted: muted) }
    func setAudioProcessingConfig(_ config: AudioProcessingConfig) async throws {
        try await base.setAudioProcessingConfig(config)
    }
    func setNoiseCancellationProvider(_ provider: (any NoiseCancellationProvider)?) async {
        await base.setNoiseCancellationProvider(provider)
    }
    func sendChatMessage(_ text: String) async throws { try await base.sendChatMessage(text) }
    func sendTextStream(
        _ text: String,
        topic: String,
        operation: MumboTextMessage.Operation,
        generated: Bool,
        destinationIdentities: [String]
    ) async throws {
        try await base.sendTextStream(
            text,
            topic: topic,
            operation: operation,
            generated: generated,
            destinationIdentities: destinationIdentities
        )
    }
    func sendByteStream(
        _ data: Data,
        topic: String,
        name: String?,
        mimeType: String,
        destinationIdentities: [String]
    ) async throws {
        try await base.sendByteStream(
            data,
            topic: topic,
            name: name,
            mimeType: mimeType,
            destinationIdentities: destinationIdentities
        )
    }
    func publishTelemetryFrame(_ payload: Data, trackName: String, timestampMs: UInt64?) async throws {
        try await base.publishTelemetryFrame(payload, trackName: trackName, timestampMs: timestampMs)
    }
    func registerRPCHandler(method: String, handler: @escaping MumboRPCHandler) async throws {
        try await base.registerRPCHandler(method: method, handler: handler)
    }
    func unregisterRPCHandler(method: String) async { await base.unregisterRPCHandler(method: method) }
    func performRPC(
        destinationIdentity: String,
        method: String,
        payload: String,
        responseTimeout: TimeInterval
    ) async throws -> String {
        try await base.performRPC(
            destinationIdentity: destinationIdentity,
            method: method,
            payload: payload,
            responseTimeout: responseTimeout
        )
    }
    func fetchConnectionStats() async -> MumboConnectionStats? { await base.fetchConnectionStats() }
}
