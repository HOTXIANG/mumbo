import Foundation
import XCTest
@testable import MumboCore

final class AudioMeteringTests: XCTestCase {
    func testComputeLevelsNonInterleavedExactRMSPeakAndSanitization() {
        let frames = 480
        var left = (0..<frames).map { i -> Float in
            let phase = (2.0 * Float.pi * Float(i)) / Float(frames)
            return sin(phase) * 0.5 * 32_768.0
        }
        var right = left

        left.withUnsafeMutableBufferPointer { lBuf in
            right.withUnsafeMutableBufferPointer { rBuf in
                var ptrs: [UnsafeMutablePointer<Float>] = [lBuf.baseAddress!, rBuf.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { table in
                    let levels = MumboAudioDSPHelpers.computeLevelsNonInterleaved(
                        from: table.baseAddress!,
                        channelCount: 2,
                        frameOffset: 0,
                        frameCount: frames,
                        scale: MumboAudioDSPHelpers.int16ToUnit
                    )
                    let expectedRMS = 0.5 / Float(2.0).squareRoot()
                    XCTAssertEqual(levels.rms, expectedRMS, accuracy: 0.005)
                    XCTAssertEqual(levels.peak, 0.5, accuracy: 0.005)
                }
            }
        }

        var noisy: [Float] = [.nan, .infinity, -.infinity, 0.25 * 32_768.0, -0.5 * 32_768.0]
        noisy.withUnsafeMutableBufferPointer { buf in
            let sampleCount = buf.count
            var ptrs: [UnsafeMutablePointer<Float>] = [buf.baseAddress!]
            ptrs.withUnsafeMutableBufferPointer { table in
                let levels = MumboAudioDSPHelpers.computeLevelsNonInterleaved(
                    from: table.baseAddress!,
                    channelCount: 1,
                    frameOffset: 0,
                    frameCount: sampleCount,
                    scale: MumboAudioDSPHelpers.int16ToUnit
                )
                XCTAssertTrue(levels.rms.isFinite)
                XCTAssertTrue(levels.peak.isFinite)
                XCTAssertEqual(levels.peak, 0.5, accuracy: 0.001)
                XCTAssertGreaterThan(levels.rms, 0.0)
            }
        }
    }

    func testDisplayMeterLevelCombinesRMSAndPeakSafely() {
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.0, peak: 0.0), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: .nan, peak: .infinity), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.4, peak: 0.5), 0.4, accuracy: 0.0001)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.12, peak: 0.5), 0.3, accuracy: 0.0001)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 1.5, peak: 2.0), 1.0, accuracy: 0.0001)
    }

    func testSmootherFastAttackSmoothReleaseAndSilenceDeadband() {
        var smoother = MumboAudioLevelSmoother(ballistics: .local)
        let dt = 1.0 / 30.0 // 30 FPS

        // Steady silence must not emit redundant UI updates.
        for _ in 0..<20 {
            let res = smoother.update(rawLevel: 0.004, deltaTimeSeconds: dt, isHardMuted: false)
            XCTAssertEqual(res.level, 0.0)
            XCTAssertFalse(res.isTalking)
            XCTAssertFalse(res.levelChanged)
            XCTAssertFalse(res.talkingChanged)
        }

        // Fast attack: rises rapidly on speech onset.
        let onset = smoother.update(rawLevel: 0.6, deltaTimeSeconds: dt, isHardMuted: false)
        XCTAssertTrue(onset.levelChanged)
        XCTAssertGreaterThan(onset.level, 0.45)
        XCTAssertTrue(onset.isTalking)
        XCTAssertTrue(onset.talkingChanged)

        // Smooth release: decays monotonically instead of teleporting to 0.
        var previous = onset.level
        var settled = false
        for _ in 0..<30 {
            let tick = smoother.update(rawLevel: 0.0, deltaTimeSeconds: dt, isHardMuted: false)
            XCTAssertLessThanOrEqual(tick.level, previous)
            previous = tick.level
            if tick.level == 0.0 && !tick.isTalking {
                settled = true
                break
            }
        }
        XCTAssertTrue(settled, "Expected smoother level and talking state to settle cleanly to 0.0/false within 1s")

        // After settling at 0.0, subsequent silence emits zero updates.
        let quiet = smoother.update(rawLevel: 0.0, deltaTimeSeconds: dt, isHardMuted: false)
        XCTAssertEqual(quiet.level, 0.0)
        XCTAssertFalse(quiet.isTalking)
        XCTAssertFalse(quiet.levelChanged)
        XCTAssertFalse(quiet.talkingChanged)
    }

    func testSmootherHardMuteImmediatelyZeroesAndSuppressesTalking() {
        var smoother = MumboAudioLevelSmoother(ballistics: .local)
        let dt = 0.033

        let active = smoother.update(
            rawLevel: 0.75,
            deltaTimeSeconds: dt,
            isHardMuted: false,
            externalSpeaking: true,
            gateOpen: true
        )
        XCTAssertGreaterThan(active.level, 0.5)
        XCTAssertTrue(active.isTalking)

        // Even with maximum raw signal, externalSpeaking, and gateOpen, hard mute forces 0.0 and passive.
        let muted = smoother.update(
            rawLevel: 1.0,
            deltaTimeSeconds: dt,
            isHardMuted: true,
            externalSpeaking: true,
            gateOpen: true
        )
        XCTAssertEqual(muted.level, 0.0)
        XCTAssertFalse(muted.isTalking)
        XCTAssertTrue(muted.levelChanged)
        XCTAssertTrue(muted.talkingChanged)

        // Staying muted produces no redundant refreshes.
        let stillMuted = smoother.update(
            rawLevel: 1.0,
            deltaTimeSeconds: dt,
            isHardMuted: true,
            externalSpeaking: true,
            gateOpen: true
        )
        XCTAssertEqual(stillMuted.level, 0.0)
        XCTAssertFalse(stillMuted.isTalking)
        XCTAssertFalse(stillMuted.levelChanged)
        XCTAssertFalse(stillMuted.talkingChanged)
    }

    func testSmootherFastTalkingStateHysteresisAndHold() {
        var smoother = MumboAudioLevelSmoother(
            ballistics: MumboAudioLevelBallistics(
                tauAttackSeconds: 0.005,
                tauReleaseSeconds: 0.020,
                silenceEpsilon: 0.01,
                publishEpsilon: 0.01,
                talkingOnThreshold: 0.10,
                talkingOffThreshold: 0.05,
                talkingHoldSeconds: 0.12
            )
        )
        let dt = 0.04 // 25 FPS

        // Below onset threshold stays passive.
        XCTAssertFalse(smoother.update(rawLevel: 0.08, deltaTimeSeconds: dt, isHardMuted: false).isTalking)

        // Crossing onset lights up immediately.
        let started = smoother.update(rawLevel: 0.25, deltaTimeSeconds: dt, isHardMuted: false)
        XCTAssertTrue(started.isTalking)
        XCTAssertTrue(started.talkingChanged)

        // Brief silence stays lit within hold window (no flicker).
        XCTAssertTrue(smoother.update(rawLevel: 0.0, deltaTimeSeconds: dt, isHardMuted: false).isTalking)

        // After hold expires, extinguishes promptly.
        var turnedOff = false
        for _ in 0..<8 {
            let res = smoother.update(rawLevel: 0.0, deltaTimeSeconds: dt, isHardMuted: false)
            if !res.isTalking {
                turnedOff = true
                XCTAssertTrue(res.talkingChanged)
                break
            }
        }
        XCTAssertTrue(turnedOff)
    }

    func testRemoteSpeakingFusionFastPathAndSilenceExtinguish() {
        // Single eligible remote: decoded PCM mix drives immediate light-up even when ActiveSpeakersChanged is false.
        let fastOnset = MumboAudioLevelSmoother.fuseRemoteInput(
            activeSpeakerFlag: false,
            remoteAudioLevel: 0.0,
            mixOutputLevel: 0.35,
            isMixProcessorActive: true,
            isSingleEligibleRemote: true,
            mixSilenceSeconds: 0.0,
            canExtinguishFromMixSilence: true,
            holdSeconds: 0.18,
            isHardMuted: false
        )
        XCTAssertEqual(fastOnset.rawLevel, 0.35, accuracy: 0.0001)
        XCTAssertFalse(fastOnset.externalSpeaking)

        // Multi-speaker room: do NOT falsely attribute mixed output audio to every remote participant.
        let multiSpeaker = MumboAudioLevelSmoother.fuseRemoteInput(
            activeSpeakerFlag: false,
            remoteAudioLevel: 0.0,
            mixOutputLevel: 0.45,
            isMixProcessorActive: true,
            isSingleEligibleRemote: false,
            mixSilenceSeconds: 0.0,
            canExtinguishFromMixSilence: true,
            holdSeconds: 0.18,
            isHardMuted: false
        )
        XCTAssertEqual(multiSpeaker.rawLevel, 0.0)
        XCTAssertFalse(multiSpeaker.externalSpeaking)

        // Stale ActiveSpeakersChanged flag extinguished once mix has been silent past hold window.
        let extinguished = MumboAudioLevelSmoother.fuseRemoteInput(
            activeSpeakerFlag: true,
            remoteAudioLevel: 0.25,
            mixOutputLevel: 0.0,
            isMixProcessorActive: true,
            isSingleEligibleRemote: false,
            mixSilenceSeconds: 0.22,
            canExtinguishFromMixSilence: true,
            holdSeconds: 0.18,
            isHardMuted: false
        )
        XCTAssertEqual(extinguished.rawLevel, 0.0)
        XCTAssertFalse(extinguished.externalSpeaking)

        // Hard-muted remote is always suppressed even with live signaling and mix audio.
        let mutedRemote = MumboAudioLevelSmoother.fuseRemoteInput(
            activeSpeakerFlag: true,
            remoteAudioLevel: 0.9,
            mixOutputLevel: 0.9,
            isMixProcessorActive: true,
            isSingleEligibleRemote: true,
            mixSilenceSeconds: 0.0,
            canExtinguishFromMixSilence: true,
            holdSeconds: 0.18,
            isHardMuted: true
        )
        XCTAssertEqual(mutedRemote.rawLevel, 0.0)
        XCTAssertFalse(mutedRemote.externalSpeaking)
    }

    func testLockFreeMeterStorageConcurrentReadsAndWrites() {
        let storage = MumboAtomicMeterStorage(sampleRateHz: 48_000, bufferFrames: 480)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "test.metering.concurrent", attributes: .concurrent)

        for writer in 0..<2 {
            group.enter()
            queue.async {
                for i in 0..<2_000 {
                    let v = Float((i + writer * 7) % 100) / 100.0
                    storage.updateFromAudioThread(rms: v, peak: min(1.0, v * 1.2), frameCount: 480, activePlugins: i % 3)
                }
                group.leave()
            }
        }

        group.enter()
        queue.async {
            for _ in 0..<2_000 {
                let snap = storage.snapshot()
                XCTAssertTrue(snap.rms.isFinite)
                XCTAssertTrue(snap.peak.isFinite)
                XCTAssertGreaterThanOrEqual(snap.rms, 0.0)
                XCTAssertLessThanOrEqual(snap.rms, 1.0)
                XCTAssertGreaterThanOrEqual(snap.peak, 0.0)
                XCTAssertLessThanOrEqual(snap.peak, 1.0)
            }
            group.leave()
        }

        group.wait()
        storage.resetLevels()
        let finalSnap = storage.snapshot()
        XCTAssertEqual(finalSnap.rms, 0.0)
        XCTAssertEqual(finalSnap.peak, 0.0)
    }

    func testInStreamAudioGateMuteDeafenAndServerMuteZeroesLevels() {
        let gate = MumboInStreamAudioGate(mode: .vad)
        let frames = 480
        var samples = (0..<frames).map { _ -> Float in 0.5 * 32_768.0 }

        func runFrame() -> Bool {
            samples.withUnsafeMutableBufferPointer { buf in
                var ptrs: [UnsafeMutablePointer<Float>] = [buf.baseAddress!]
                return ptrs.withUnsafeMutableBufferPointer { table in
                    gate.processInPlace(
                        channels: table.baseAddress!,
                        channelCount: 1,
                        frameCount: frames,
                        sampleRateHz: 48_000,
                        sampleScale: MumboAudioDSPHelpers.int16ToUnit
                    )
                }
            }
        }

        // Unmuted loud frames open VAD gate after attack frames and expose live RMS/peak.
        // Refill each frame because the closed attack frame zeroes the input buffer in place.
        _ = runFrame()
        samples = (0..<frames).map { _ -> Float in 0.5 * 32_768.0 }
        let open = runFrame()
        XCTAssertTrue(open)
        let liveSnap = gate.meterSnapshot()
        XCTAssertGreaterThan(liveSnap.rawInputRMS, 0.45)
        XCTAssertGreaterThan(liveSnap.rawInputPeak, 0.45)
        XCTAssertTrue(liveSnap.isGateOpen)

        // Mute zeroes buffers and telemetry immediately.
        gate.setSelfMuted(true)
        samples = (0..<frames).map { _ -> Float in 0.5 * 32_768.0 }
        XCTAssertFalse(runFrame())
        let mutedSnap = gate.meterSnapshot()
        XCTAssertEqual(mutedSnap.rawInputRMS, 0.0)
        XCTAssertEqual(mutedSnap.rawInputPeak, 0.0)
        XCTAssertEqual(mutedSnap.outputRMS, 0.0)
        XCTAssertFalse(mutedSnap.isGateOpen)
        XCTAssertTrue(samples.allSatisfy { $0 == 0.0 })

        // Deafen overrides unmute and keeps telemetry zeroed.
        gate.setDeafened(true)
        gate.setSelfMuted(false)
        samples = (0..<frames).map { _ -> Float in 0.5 * 32_768.0 }
        XCTAssertFalse(runFrame())
        let deafenedSnap = gate.meterSnapshot()
        XCTAssertEqual(deafenedSnap.rawInputRMS, 0.0)
        XCTAssertEqual(deafenedSnap.rawInputPeak, 0.0)
        XCTAssertFalse(deafenedSnap.isGateOpen)
    }

    @MainActor
    func testSwitchFromVADToPTTWhileUnmutedZeroesLevelAndGateTelemetry() {
        let transport = MockVoiceTransport()
        transport.localAudioLevel = 0.65
        let store = MumboSessionStore(voiceTransport: transport)
        store.transmitMode = .vad
        XCTAssertFalse(store.isMuted)

        // Switching mid-call from unmuted .vad -> .ptt must immediately mute & zero local meter.
        store.transmitMode = .ptt
        XCTAssertTrue(store.isMuted)
        XCTAssertEqual(store.localAudioLevel, 0.0)

        // In-stream gate switched to .ptt while inactive + muted zeroes buffers & telemetry.
        let gate = MumboInStreamAudioGate(mode: .vad)
        let frames = 480
        var samples = (0..<frames).map { _ -> Float in 0.6 * 32_768.0 }
        func runFrame() -> Bool {
            samples.withUnsafeMutableBufferPointer { buf in
                var ptrs: [UnsafeMutablePointer<Float>] = [buf.baseAddress!]
                return ptrs.withUnsafeMutableBufferPointer { table in
                    gate.processInPlace(
                        channels: table.baseAddress!,
                        channelCount: 1,
                        frameCount: frames,
                        sampleRateHz: 48_000,
                        sampleScale: MumboAudioDSPHelpers.int16ToUnit
                    )
                }
            }
        }
        _ = runFrame()
        samples = (0..<frames).map { _ -> Float in 0.6 * 32_768.0 }
        XCTAssertTrue(runFrame())
        XCTAssertGreaterThan(gate.meterSnapshot().rawInputRMS, 0.5)

        gate.setPTTActive(false)
        gate.setSelfMuted(true)
        gate.setMode(.ptt, blankingSeconds: 0.0)
        samples = (0..<frames).map { _ -> Float in 0.6 * 32_768.0 }
        XCTAssertFalse(runFrame())
        let snap = gate.meterSnapshot()
        XCTAssertEqual(snap.rawInputRMS, 0.0)
        XCTAssertEqual(snap.rawInputPeak, 0.0)
        XCTAssertEqual(snap.outputRMS, 0.0)
        XCTAssertFalse(snap.isGateOpen)
        XCTAssertTrue(samples.allSatisfy { $0 == 0.0 })
    }
}
