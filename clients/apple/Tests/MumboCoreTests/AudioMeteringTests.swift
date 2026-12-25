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
        // Silence, negative, and non-finite inputs sanitize safely to 0.0.
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.0, peak: 0.0), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: -0.5, peak: -1.0), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: .nan, peak: .infinity), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: .nan, peak: -.infinity), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: .infinity, peak: 0.0), 0.0)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.001, peak: 0.001), 0.0, accuracy: 0.001) // -60 dBFS
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.0001, peak: 0.0), 0.0) // -80 dBFS clamps to 0.0

        // Standard logarithmic dBFS points over [-60 dBFS, 0 dBFS] -> [0.0, 1.0].
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 1.0, peak: 1.0), 1.0, accuracy: 0.0001) // 0 dBFS
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.5011872, peak: 0.5011872), 0.90, accuracy: 0.001) // -6 dBFS
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.10, peak: 0.10), 2.0 / 3.0, accuracy: 0.001) // -20 dBFS
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.01, peak: 0.01), 1.0 / 3.0, accuracy: 0.001) // -40 dBFS

        // Uses max(rms, peak) without the legacy 0.6 peak penalty.
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 0.10, peak: 0.5011872), 0.90, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.displayMeterLevel(rms: 1.5, peak: 2.0), 1.0, accuracy: 0.0001)

        // Round-trip helpers and formatting.
        XCTAssertEqual(MumboAudioDSPHelpers.normalizedToDBFS(0.0), -60.0, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.normalizedToDBFS(0.25), -45.0, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.normalizedToDBFS(0.50), -30.0, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.normalizedToDBFS(1.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.normalizedToDBFS(.nan), -60.0, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.dbfsToNormalized(-60.0), 0.0, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.dbfsToNormalized(-45.0), 0.25, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.dbfsToNormalized(-30.0), 0.50, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.dbfsToNormalized(0.0), 1.0, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.dbfsToNormalized(.nan), 0.0, accuracy: 0.001)
        XCTAssertEqual(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: 0.0, showInfinityAtFloor: true), "-∞ dBFS")
        XCTAssertEqual(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: 0.0), "-60 dBFS")
        XCTAssertEqual(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: 0.25), "-45 dBFS")
        XCTAssertEqual(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: 0.50), "-30 dBFS")
        XCTAssertEqual(MumboAudioDSPHelpers.formattedDBFS(fromNormalized: 1.0), "0 dBFS")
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

    func testLocalTalkingStateResolverTruthTable() {
        func resolve(
            mediaPlaneState: MediaPlaneState = .connected,
            isMicrophoneEnabled: Bool = true,
            isChannelUplinkPaused: Bool = false,
            loopbackMode: MumboLoopbackMode = .off,
            isLocallyMuted: Bool = false,
            isLocallyDeafened: Bool = false,
            isServerMuted: Bool = false,
            isServerDeafened: Bool = false,
            transmitMode: MumboTransmitMode = .vad,
            isPTTActive: Bool = false,
            isProcessorActive: Bool = true,
            isGateOpen: Bool = true
        ) -> MumboTalkingState {
            MumboLocalTalkingStateResolver.resolve(
                mediaPlaneState: mediaPlaneState,
                isMicrophoneEnabled: isMicrophoneEnabled,
                isChannelUplinkPaused: isChannelUplinkPaused,
                loopbackMode: loopbackMode,
                isLocallyMuted: isLocallyMuted,
                isLocallyDeafened: isLocallyDeafened,
                isServerMuted: isServerMuted,
                isServerDeafened: isServerDeafened,
                transmitMode: transmitMode,
                isPTTActive: isPTTActive,
                isProcessorActive: isProcessorActive,
                isGateOpen: isGateOpen
            )
        }

        // VAD mode: strictly gated on processor active + isGateOpen.
        XCTAssertEqual(resolve(transmitMode: .vad, isGateOpen: false), .passive)
        XCTAssertEqual(resolve(transmitMode: .vad, isGateOpen: true), .talking)
        XCTAssertEqual(resolve(transmitMode: .vad, isProcessorActive: false, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(transmitMode: .vad, isProcessorActive: false, isGateOpen: false), .passive)

        // PTT mode: strictly gated on isPTTActive && processor active && isGateOpen.
        XCTAssertEqual(resolve(transmitMode: .ptt, isPTTActive: false, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(transmitMode: .ptt, isPTTActive: true, isGateOpen: false), .passive)
        XCTAssertEqual(resolve(transmitMode: .ptt, isPTTActive: true, isProcessorActive: false, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(transmitMode: .ptt, isPTTActive: true, isGateOpen: true), .talking)

        // Continuous mode: strict gate when processor is active; unmuted+micEnabled fallback only when bypassed/inactive.
        XCTAssertEqual(resolve(transmitMode: .continuous, isProcessorActive: true, isGateOpen: false), .passive)
        XCTAssertEqual(resolve(transmitMode: .continuous, isProcessorActive: true, isGateOpen: true), .talking)
        XCTAssertEqual(resolve(transmitMode: .continuous, isProcessorActive: false, isGateOpen: false), .talking)
        XCTAssertEqual(resolve(isLocallyMuted: true, transmitMode: .continuous, isProcessorActive: false, isGateOpen: false), .passive)
        XCTAssertEqual(resolve(isMicrophoneEnabled: false, transmitMode: .continuous, isProcessorActive: false, isGateOpen: false), .passive)

        // Mute/deafen suppression (local and server) forces .passive across all modes even with open gate.
        for mode in MumboTransmitMode.allCases {
            XCTAssertEqual(resolve(isLocallyMuted: true, transmitMode: mode, isPTTActive: true, isGateOpen: true), .passive)
            XCTAssertEqual(resolve(isLocallyDeafened: true, transmitMode: mode, isPTTActive: true, isGateOpen: true), .passive)
            XCTAssertEqual(resolve(isServerMuted: true, transmitMode: mode, isPTTActive: true, isGateOpen: true), .passive)
            XCTAssertEqual(resolve(isServerDeafened: true, transmitMode: mode, isPTTActive: true, isGateOpen: true), .passive)
        }

        // Loopback, uplink pause, disconnected/reconnecting, and disabled mic force .passive.
        XCTAssertEqual(resolve(loopbackMode: .local, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(loopbackMode: .server, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(isChannelUplinkPaused: true, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(isMicrophoneEnabled: false, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(mediaPlaneState: .disconnected, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(mediaPlaneState: .connecting, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(mediaPlaneState: .sdkReconnecting, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(mediaPlaneState: .refreshingToken, isGateOpen: true), .passive)
        XCTAssertEqual(resolve(mediaPlaneState: .reconnecting(attempt: 1, nextRetryAt: nil), isGateOpen: true), .passive)
    }

    func testLocalTalkingStateDecoupledFromPreVADMicMeterAndFollowsHoldExpiry() {
        let vadConfig = MumboVADConfiguration(
            lowerThreshold: 0.25, // -45 dBFS
            upperThreshold: 0.50, // -30 dBFS
            holdDurationSeconds: 0.02, // 20 ms hold = 2 frames of 10 ms at 48 kHz
            minAttackSamples: 2
        )
        let gate = MumboInStreamAudioGate(mode: .vad, vadConfiguration: vadConfig, blankingSeconds: 0.0)
        let frames = 480 // 10 ms @ 48 kHz
        let sampleRate = 48_000

        func run(amplitude: Float) -> MumboAudioGateMeterSnapshot {
            var buf = [Float](repeating: amplitude * 32_768.0, count: frames)
            buf.withUnsafeMutableBufferPointer { raw in
                var ptrs: [UnsafeMutablePointer<Float>] = [raw.baseAddress!]
                ptrs.withUnsafeMutableBufferPointer { table in
                    _ = gate.processInPlace(
                        channels: table.baseAddress!,
                        channelCount: 1,
                        frameCount: frames,
                        sampleRateHz: sampleRate,
                        sampleScale: MumboAudioDSPHelpers.int16ToUnit
                    )
                }
            }
            return gate.meterSnapshot()
        }

        func talkingState(for snap: MumboAudioGateMeterSnapshot) -> MumboTalkingState {
            MumboLocalTalkingStateResolver.resolve(
                mediaPlaneState: .connected,
                isMicrophoneEnabled: true,
                isChannelUplinkPaused: false,
                loopbackMode: .off,
                isLocallyMuted: false,
                isLocallyDeafened: false,
                isServerMuted: false,
                isServerDeafened: false,
                transmitMode: .vad,
                isPTTActive: false,
                isProcessorActive: true,
                isGateOpen: snap.isGateOpen
            )
        }

        // Pre-VAD signal at -36 dBFS (amplitude ~0.01585 -> normalized 0.40):
        // meter level exceeds talkingOnThreshold (0.045), yet stays below upperThreshold (0.50 / -30 dBFS),
        // so gate remains closed and avatar talkingState must remain .passive.
        let subThresholdAmp = powf(10.0, -36.0 / 20.0)
        let subThreshold = run(amplitude: subThresholdAmp)
        let subThresholdMeter = MumboAudioDSPHelpers.displayMeterLevel(
            rms: subThreshold.rawInputRMS,
            peak: subThreshold.rawInputPeak
        )
        XCTAssertEqual(subThresholdMeter, 0.40, accuracy: 0.005)
        XCTAssertGreaterThan(subThresholdMeter, MumboAudioLevelBallistics.local.talkingOnThreshold)
        XCTAssertEqual(subThreshold.outputRMS, 0.0)
        XCTAssertFalse(subThreshold.isGateOpen)
        XCTAssertEqual(talkingState(for: subThreshold), .passive)

        // First attack frame above upperThreshold (-20 dBFS -> normalized 0.667): gate still closed -> .passive.
        let attack1 = run(amplitude: 0.10)
        XCTAssertFalse(attack1.isGateOpen)
        XCTAssertEqual(talkingState(for: attack1), .passive)

        // Second attack frame opens gate -> .talking.
        let opened = run(amplitude: 0.10)
        XCTAssertTrue(opened.isGateOpen)
        XCTAssertGreaterThan(opened.outputRMS, 0.09)
        XCTAssertEqual(talkingState(for: opened), .talking)

        // Silence inside 20 ms hold window: gate stays open -> .talking.
        let hold1 = run(amplitude: 0.0)
        XCTAssertTrue(hold1.isGateOpen)
        XCTAssertEqual(talkingState(for: hold1), .talking)

        // Hold expiry closes gate -> immediately .passive.
        let expired = run(amplitude: 0.0)
        XCTAssertFalse(expired.isGateOpen)
        XCTAssertEqual(expired.outputRMS, 0.0)
        XCTAssertEqual(talkingState(for: expired), .passive)
    }
}
