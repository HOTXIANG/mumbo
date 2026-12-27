import Foundation
import LiveKit
import MumboCore
import XCTest
@testable import MumboLiveKit

private final class StubNeuralProvider: NoiseCancellationProvider, @unchecked Sendable {
    let providerID = "mumbo.test.neural"
    let displayName = "Stub Neural 3A"
    let isCloudOnly = false
    let isAvailable = true

    private let lock = NSLock()
    private var _processCallCount = 0
    private let gainFactor: Float

    init(gainFactor: Float = 0.5) {
        self.gainFactor = gainFactor
    }

    var processCallCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return _processCallCount
    }

    func prepare(sampleRateHz: Int, channels: Int) throws {}

    func processInPlace(
        channels: UnsafePointer<UnsafeMutablePointer<Float>>,
        channelCount: Int,
        frameCount: Int
    ) {
        lock.lock()
        _processCallCount += 1
        lock.unlock()
        for ch in 0..<channelCount {
            let ptr = channels[ch]
            for i in 0..<frameCount {
                ptr[i] *= gainFactor
            }
        }
    }

    func reset() {}
}

final class VoiceEnhancementRackSlotTests: XCTestCase {
    func testLockFreeSlotSwapAndRTFOverBudgetDegradationCallback() {
        let slot = MumboVoiceEnhancementSlot(rtfThreshold: 0.5, overBudgetHopsToDegrade: 3)
        let provider = StubNeuralProvider(gainFactor: 0.5)

        let lock = NSLock()
        var reportedStates: [VoiceEnhancementRuntimeState] = []
        slot.setRuntimeStateHandler { state in
            lock.lock()
            reportedStates.append(state)
            lock.unlock()
        }

        let initial = slot.updateConfiguration(
            configuredTier: .studioAI,
            profile: .voice,
            hiResAudioEnabled: false,
            voiceProcessingEnabled: true,
            postVADAGCEnabled: false,
            provider: provider,
            hasRequiredModels: true,
            hasLocalVoiceprint: true
        )
        XCTAssertEqual(initial.activeTier, .studioAI)

        // Simulate 7 ms processing on a 10 ms (480 samples @ 48 kHz) frame budget -> RTF = 0.7 > 0.5.
        slot.setSimulatedProcessDurationNs(7_000_000)

        var buffer = Array(repeating: Float(10_000.0), count: 480)
        for _ in 0..<4 {
            buffer = Array(repeating: Float(10_000.0), count: 480)
            buffer.withUnsafeMutableBufferPointer { ptr in
                var chPtr = ptr.baseAddress!
                withUnsafePointer(to: &chPtr) { chList in
                    slot.processInPlace(
                        channels: chList,
                        channelCount: 1,
                        frameCount: 480,
                        sampleRateHz: 48_000,
                        targetSpeechProbability: 0.9
                    )
                }
            }
        }

        // First 3 hops ran provider and tripped RTF watchdog; 4th hop skipped provider in degraded fallback.
        XCTAssertEqual(provider.processCallCount, 3)

        let degradedState = slot.pollRuntimeState()
        XCTAssertTrue(degradedState.isDegraded)
        XCTAssertEqual(degradedState.activeTier, .standard)
        XCTAssertEqual(degradedState.fallbackReason, .rtfBudgetExceeded)
        XCTAssertGreaterThan(degradedState.rtfEstimate, 0.5)

        lock.lock()
        let sawDegradedCallback = reportedStates.contains { $0.fallbackReason == .rtfBudgetExceeded }
        lock.unlock()
        XCTAssertTrue(sawDegradedCallback)

        // Retry clears degraded latch so neural provider can run again.
        slot.setSimulatedProcessDurationNs(1_000_000) // RTF = 0.1
        slot.retryFromDegradedState()
        buffer.withUnsafeMutableBufferPointer { ptr in
            var chPtr = ptr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                slot.processInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: 480,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 0.9
                )
            }
        }
        XCTAssertEqual(provider.processCallCount, 4)
        XCTAssertFalse(slot.currentRuntimeState().isDegraded)
    }

    func testHiResBypassSkipsNeuralProviderAndTargetSpeechAGC() {
        let slot = MumboVoiceEnhancementSlot()
        let provider = StubNeuralProvider(gainFactor: 0.25)

        let state = slot.updateConfiguration(
            configuredTier: .voiceIsolationProTSE,
            profile: .musicHiFi,
            hiResAudioEnabled: true,
            voiceProcessingEnabled: true,
            postVADAGCEnabled: true,
            provider: provider
        )
        XCTAssertTrue(state.isBypassedForHiRes)
        XCTAssertEqual(state.activeTier, .off)
        XCTAssertTrue(slot.targetSpeechAGC.isBypassed)

        var buffer: [Float] = [12_000.0, -12_000.0, 8_000.0, -8_000.0]
        let original = buffer
        buffer.withUnsafeMutableBufferPointer { ptr in
            var chPtr = ptr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                slot.processInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: 4,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 1.0
                )
            }
        }

        XCTAssertEqual(provider.processCallCount, 0)
        XCTAssertEqual(buffer, original)
    }

    func testHybridVPIOCaptureOptionsMappingPreservesPreVADAGCDisabledInvariant() {
        let studioConfig = AudioProcessingConfig.preset(.voice).applyingUserPreferences(
            UserAudioQualityPreferences(
                targetBitrateBps: 128_000,
                hiResAudioEnabled: false,
                voiceProcessingEnabled: true,
                voiceEnhancementTier: .studioAI
            )
        )
        let studioOptions = MumboVoiceEnhancementSlot.hybridVPIOCaptureOptions(from: studioConfig)
        XCTAssertTrue(studioOptions.echoCancellation)
        XCTAssertFalse(studioOptions.autoGainControl)
        XCTAssertFalse(studioOptions.noiseSuppression)

        let standardConfig = AudioProcessingConfig.preset(.voice)
        let standardOptions = MumboVoiceEnhancementSlot.hybridVPIOCaptureOptions(from: standardConfig)
        XCTAssertTrue(standardOptions.echoCancellation)
        XCTAssertFalse(standardOptions.autoGainControl)
        XCTAssertTrue(standardOptions.noiseSuppression)

        let musicConfig = AudioProcessingConfig.preset(.musicHiFi)
        let musicOptions = MumboVoiceEnhancementSlot.hybridVPIOCaptureOptions(from: musicConfig)
        XCTAssertFalse(musicOptions.echoCancellation)
        XCTAssertFalse(musicOptions.autoGainControl)
        XCTAssertFalse(musicOptions.noiseSuppression)
    }

    func testFarEndRingBufferTapAndResidualAECFallbackPublishTelemetry() {
        let farEndRing = MumboLockFreeMonitorRingBuffer(capacityFrames: 8_192, maxChannels: 2)
        let slot = MumboVoiceEnhancementSlot(farEndReferenceRingBuffer: farEndRing)

        let configured = slot.updateConfiguration(
            configuredTier: .standard,
            profile: .voice,
            hiResAudioEnabled: false,
            voiceProcessingEnabled: true,
            postVADAGCEnabled: false,
            provider: nil,
            hasRequiredModels: true,
            hasLocalVoiceprint: false
        )
        XCTAssertEqual(configured.activeTier, .standard)
        XCTAssertTrue(slot.isFarEndReferenceTapEnabled)

        let blockSize = 480
        let totalBlocks = 16
        let totalSamples = blockSize * totalBlocks

        var lfsr: UInt32 = 0xC001
        func nextWhite() -> Float {
            let bit = ((lfsr >> 0) ^ (lfsr >> 2) ^ (lfsr >> 3) ^ (lfsr >> 5)) & 1
            lfsr = (lfsr >> 1) | (bit << 15)
            return (Float(lfsr & 0xFFFF) / 32_768.0) - 1.0
        }

        let farEndUnit: [Float] = (0..<totalSamples).map { i in
            (0.5 + 0.3 * sinf(2.0 * Float.pi * 4.0 * Float(i) / 48_000.0)) * 0.45 * nextWhite()
        }
        let echoUnit = MumboAECERLEHarness.simulateEchoPath(farEnd: farEndUnit, delaySamples: 120, attenuation: 0.45)

        // Feed Int16-scaled buffers matching LiveKit's audio processing delegate contract.
        var processedUnit = echoUnit
        for block in 0..<totalBlocks {
            let start = block * blockSize
            let end = start + blockSize
            var farInt16 = farEndUnit[start..<end].map { $0 * MumboAudioDSPHelpers.unitToInt16 }
            var micInt16 = echoUnit[start..<end].map { $0 * MumboAudioDSPHelpers.unitToInt16 }

            // Simulate renderPreProcessingDelegate writing far-end reference into the SPSC ring.
            farInt16.withUnsafeMutableBufferPointer { farPtr in
                var chPtr = farPtr.baseAddress!
                withUnsafePointer(to: &chPtr) { chList in
                    let written = farEndRing.write(
                        channels: chList,
                        channelCount: 1,
                        frameCount: blockSize,
                        sampleScale: MumboAudioDSPHelpers.int16ToUnit
                    )
                    XCTAssertEqual(written, blockSize)
                }
            }

            // Simulate capturePostProcessingDelegate invoking slot.processInPlace.
            micInt16.withUnsafeMutableBufferPointer { micPtr in
                var chPtr = micPtr.baseAddress!
                withUnsafePointer(to: &chPtr) { chList in
                    slot.processInPlace(
                        channels: chList,
                        channelCount: 1,
                        frameCount: blockSize,
                        sampleRateHz: 48_000,
                        targetSpeechProbability: 0.0,
                        sampleScale: MumboAudioDSPHelpers.int16ToUnit
                    )
                }
            }

            for i in 0..<blockSize {
                processedUnit[start + i] = micInt16[i] * MumboAudioDSPHelpers.int16ToUnit
            }
        }

        let steadyStart = totalSamples / 2
        let steadyERLE = MumboAECERLEHarness.computeERLEdB(
            echoSignal: Array(echoUnit[steadyStart..<totalSamples]),
            residualSignal: Array(processedUnit[steadyStart..<totalSamples])
        )
        XCTAssertGreaterThanOrEqual(steadyERLE, MumboCustomAudioIOGate.requiredMinimumERLEdB)

        let state = slot.pollRuntimeState()
        guard let telemetry = state.aecTelemetry else {
            return XCTFail("Expected non-nil aecTelemetry from pollRuntimeState()")
        }
        XCTAssertTrue(telemetry.farEndReferenceActive)
        XCTAssertTrue(telemetry.residualFallbackActive)
        XCTAssertGreaterThanOrEqual(telemetry.erleDB, MumboCustomAudioIOGate.requiredMinimumERLEdB)
        XCTAssertLessThanOrEqual(telemetry.doubleTalkClipRatio, MumboCustomAudioIOGate.maxAllowedDoubleTalkClipRatio)
        XCTAssertFalse(telemetry.howlingDetected)
        XCTAssertFalse(telemetry.hardwareDeviceVerified)
        XCTAssertEqual(state.fallbackReason, .residualEchoFallback)
    }

    func testOffTierAndHiResModeBypassFarEndTapAndLeavePCMBitIdentical() {
        let farEndRing = MumboLockFreeMonitorRingBuffer(capacityFrames: 4_096, maxChannels: 2)
        let slot = MumboVoiceEnhancementSlot(farEndReferenceRingBuffer: farEndRing)

        // Seed far-end ring buffer to verify bypassed slot neither mutates capture nor consumes tap.
        var farSeed = [Float](repeating: 0.4, count: 64)
        farSeed.withUnsafeMutableBufferPointer { farPtr in
            var chPtr = farPtr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                _ = farEndRing.write(channels: chList, channelCount: 1, frameCount: 64, sampleScale: 1.0)
            }
        }

        // Case 1: .off tier
        _ = slot.updateConfiguration(
            configuredTier: .off,
            profile: .voice,
            hiResAudioEnabled: false,
            voiceProcessingEnabled: true,
            postVADAGCEnabled: true
        )
        XCTAssertFalse(slot.isFarEndReferenceTapEnabled)

        var offBuffer: [Float] = [1000.0, -2500.0, 4096.0, -8192.0]
        let offOriginal = offBuffer
        offBuffer.withUnsafeMutableBufferPointer { ptr in
            var chPtr = ptr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                slot.processInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: 4,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 1.0
                )
            }
        }
        XCTAssertEqual(offBuffer, offOriginal)
        XCTAssertEqual(farEndRing.availableFramesToRead, 64)

        // Case 2: Hi-Res / music_hifi mode
        _ = slot.updateConfiguration(
            configuredTier: .studioAI,
            profile: .musicHiFi,
            hiResAudioEnabled: true,
            voiceProcessingEnabled: true,
            postVADAGCEnabled: true
        )
        XCTAssertFalse(slot.isFarEndReferenceTapEnabled)

        var hiResBuffer: [Float] = [3200.0, -3200.0, 12_345.0, -12_345.0]
        let hiResOriginal = hiResBuffer
        hiResBuffer.withUnsafeMutableBufferPointer { ptr in
            var chPtr = ptr.baseAddress!
            withUnsafePointer(to: &chPtr) { chList in
                slot.processInPlace(
                    channels: chList,
                    channelCount: 1,
                    frameCount: 4,
                    sampleRateHz: 48_000,
                    targetSpeechProbability: 1.0
                )
            }
        }
        XCTAssertEqual(hiResBuffer, hiResOriginal)
        XCTAssertEqual(farEndRing.availableFramesToRead, 64)
        XCTAssertFalse(slot.pollRuntimeState().aecTelemetry?.residualFallbackActive ?? true)
        XCTAssertFalse(slot.pollRuntimeState().aecTelemetry?.hardwareDeviceVerified ?? true)
    }
}
