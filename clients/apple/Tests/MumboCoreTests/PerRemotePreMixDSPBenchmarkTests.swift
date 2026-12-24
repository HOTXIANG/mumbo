import Darwin
import Foundation
@testable import MumboCore
import XCTest

// MARK: - Offline Pre-Mix PCM DSP & Pre-Fader Sidechain Prototype (Issue #215)
//
// Zero LiveKit, zero SwiftUI, zero AVFoundation imports.
// Prototypes and benchmarks:
// - Option A: 8 concurrent remote tracks with per-track pre-mix DSP (gain + 2-band biquad EQ
//   + feed-forward compressor) driven by a lock-free pre-fader sidechain envelope pool, summed
//   into a stereo Master Bus.
// - Option B: Single post-mix Master Bus DSP pass with `input -> masterBus` sidechain ducking.
// - Lock-free hot-swap / churn safety via `MumboLockFreeSnapshotSlot` hazard pointers and
//   click-free attach/detach gain ramping.

private struct PrototypeBiquadCoeffs: Sendable {
    var b0: Float = 1.0
    var b1: Float = 0.0
    var b2: Float = 0.0
    var a1: Float = 0.0
    var a2: Float = 0.0

    static func highPass(sampleRate: Float, frequency: Float, q: Float = 0.70710678) -> PrototypeBiquadCoeffs {
        let omega = 2.0 * Float.pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)
        let a0 = 1.0 + alpha
        return PrototypeBiquadCoeffs(
            b0: ((1.0 + cosW) * 0.5) / a0,
            b1: (-(1.0 + cosW)) / a0,
            b2: ((1.0 + cosW) * 0.5) / a0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha) / a0
        )
    }

    static func peakingEQ(
        sampleRate: Float,
        frequency: Float,
        gainDB: Float,
        q: Float = 1.0
    ) -> PrototypeBiquadCoeffs {
        let amp = powf(10.0, gainDB / 40.0)
        let omega = 2.0 * Float.pi * frequency / sampleRate
        let sinW = sin(omega)
        let cosW = cos(omega)
        let alpha = sinW / (2.0 * q)
        let a0 = 1.0 + alpha / amp
        return PrototypeBiquadCoeffs(
            b0: (1.0 + alpha * amp) / a0,
            b1: (-2.0 * cosW) / a0,
            b2: (1.0 - alpha * amp) / a0,
            a1: (-2.0 * cosW) / a0,
            a2: (1.0 - alpha / amp) / a0
        )
    }
}

private struct PrototypeBiquadState {
    var z1: Float = 0.0
    var z2: Float = 0.0

    @inline(__always)
    mutating func process(_ x: Float, coeffs c: PrototypeBiquadCoeffs) -> Float {
        let y = c.b0 * x + z1
        z1 = c.b1 * x - c.a1 * y + z2
        z2 = c.b2 * x - c.a2 * y
        return y
    }
}

/// Fixed-capacity lock-free pre-fader sidechain envelope pool (no locks, no heap allocation).
/// Slot `0` represents local `input` mic; slots `1..8` represent up to 8 remote tracks.
private final class PrototypeSidechainPool: @unchecked Sendable {
    static let maxSlots = 9 // 0 = local input, 1...8 = remote tracks

    private let rmsBits: UnsafeMutablePointer<Int32>

    init() {
        rmsBits = .allocate(capacity: Self.maxSlots)
        rmsBits.initialize(repeating: 0, count: Self.maxSlots)
    }

    deinit {
        rmsBits.deinitialize(count: Self.maxSlots)
        rmsBits.deallocate()
    }

    @inline(__always)
    func publishEnvelope(_ rms: Float, slot: Int) {
        guard slot >= 0, slot < Self.maxSlots else { return }
        MumboLockFreeAtomics.storeFloat(max(0.0, min(1.0, rms.isFinite ? rms : 0.0)), to: rmsBits.advanced(by: slot))
    }

    @inline(__always)
    func loadEnvelope(slot: Int) -> Float {
        guard slot >= 0, slot < Self.maxSlots else { return 0.0 }
        return MumboLockFreeAtomics.loadFloat(rmsBits.advanced(by: slot))
    }
}

/// Immutable per-remote DSP parameter snapshot published via `MumboLockFreeSnapshotSlot`.
private final class PrototypeRemoteTrackConfig {
    let trackID: String
    let gain: Float
    let hpfCoeffs: PrototypeBiquadCoeffs
    let peakCoeffs: PrototypeBiquadCoeffs
    let thresholdLinear: Float
    let ratio: Float
    let sidechainSourceSlot: Int // -1 = disabled, 0 = local input, 1..8 = remote track
    let targetActive: Bool

    init(
        trackID: String,
        gain: Float = 1.0,
        hpfCoeffs: PrototypeBiquadCoeffs,
        peakCoeffs: PrototypeBiquadCoeffs,
        thresholdLinear: Float = 0.08,
        ratio: Float = 4.0,
        sidechainSourceSlot: Int = -1,
        targetActive: Bool = true
    ) {
        self.trackID = trackID
        self.gain = gain
        self.hpfCoeffs = hpfCoeffs
        self.peakCoeffs = peakCoeffs
        self.thresholdLinear = max(0.001, thresholdLinear)
        self.ratio = max(1.0, ratio)
        self.sidechainSourceSlot = sidechainSourceSlot
        self.targetActive = targetActive
    }
}

/// Stateful per-track DSP engine owned exclusively by the real-time audio thread.
/// Performs zero heap allocations and zero locks inside `processBlock`.
private final class PrototypeDSPProcessorState {
    private let sampleRate: Float
    private let attackCoeff: Float
    private let releaseCoeff: Float
    private let rampStep: Float

    private var hpfL = PrototypeBiquadState()
    private var hpfR = PrototypeBiquadState()
    private var peakL = PrototypeBiquadState()
    private var peakR = PrototypeBiquadState()
    private var env: Float = 0.0
    private(set) var currentGainRamp: Float = 1.0
    private(set) var lastDuckGain: Float = 1.0

    init(sampleRate: Float = 48_000, rampFrames: Int = 128, startActive: Bool = true) {
        self.sampleRate = sampleRate
        self.attackCoeff = expf(-1.0 / (0.005 * sampleRate))
        self.releaseCoeff = expf(-1.0 / (0.080 * sampleRate))
        self.rampStep = 1.0 / Float(max(1, rampFrames))
        self.currentGainRamp = startActive ? 1.0 : 0.0
    }

    @inline(__always)
    func processBlock(
        left: UnsafeMutablePointer<Float>,
        right: UnsafeMutablePointer<Float>,
        frameCount: Int,
        config: PrototypeRemoteTrackConfig,
        sidechainSlot: Int,
        ownEnvelopeSlot: Int,
        sidechainPool: PrototypeSidechainPool
    ) {
        guard frameCount > 0 else { return }

        // 1. Pre-fader RMS envelope detection for own track (publishes into pool).
        var preSumSq: Float = 0.0
        for i in 0..<frameCount {
            let l = MumboAudioDSPHelpers.sanitizeUnitSample(left[i])
            let r = MumboAudioDSPHelpers.sanitizeUnitSample(right[i])
            preSumSq += 0.5 * (l * l + r * r)
        }
        let preRMS = sqrtf(preSumSq / Float(frameCount))
        if ownEnvelopeSlot >= 0 {
            sidechainPool.publishEnvelope(preRMS, slot: ownEnvelopeSlot)
        }

        // 2. Sidechain detector source: external pre-fader envelope if routed, else own signal.
        let externalRMS = sidechainSlot >= 0 ? sidechainPool.loadEnvelope(slot: sidechainSlot) : preRMS
        let targetRamp: Float = config.targetActive ? 1.0 : 0.0
        let slope = (1.0 - 1.0 / config.ratio)
        let threshold = config.thresholdLinear
        let gain = config.gain
        let hpfC = config.hpfCoeffs
        let peakC = config.peakCoeffs
        let atk = attackCoeff
        let rel = releaseCoeff
        let rStep = rampStep

        var localEnv = env
        var localRamp = currentGainRamp
        var minCompGain: Float = 1.0

        for i in 0..<frameCount {
            // Envelope follower smoothed per sample for click-free ducking / compression.
            let coeff = externalRMS > localEnv ? atk : rel
            localEnv = coeff * localEnv + (1.0 - coeff) * externalRMS

            let compGain: Float
            if localEnv > threshold {
                let overRatio = localEnv / threshold
                compGain = powf(overRatio, -slope)
            } else {
                compGain = 1.0
            }
            if compGain < minCompGain {
                minCompGain = compGain
            }

            // Smooth attach/detach fade ramp (prevents pop/click on track churn).
            if localRamp < targetRamp {
                localRamp = min(targetRamp, localRamp + rStep)
            } else if localRamp > targetRamp {
                localRamp = max(targetRamp, localRamp - rStep)
            }

            let totalGain = gain * compGain * localRamp

            let inL = MumboAudioDSPHelpers.sanitizeUnitSample(left[i])
            let inR = MumboAudioDSPHelpers.sanitizeUnitSample(right[i])

            let eqL = peakL.process(hpfL.process(inL, coeffs: hpfC), coeffs: peakC)
            let eqR = peakR.process(hpfR.process(inR, coeffs: hpfC), coeffs: peakC)

            left[i] = MumboAudioDSPHelpers.sanitizeUnitSample(eqL * totalGain)
            right[i] = MumboAudioDSPHelpers.sanitizeUnitSample(eqR * totalGain)
        }

        env = localEnv
        currentGainRamp = localRamp
        lastDuckGain = minCompGain
    }
}

private struct LatencySummary {
    let minUs: Double
    let p50Us: Double
    let p95Us: Double
    let p99Us: Double
    let maxUs: Double
    let meanUs: Double

    static func compute(samplesNs: inout [UInt64]) -> LatencySummary {
        precondition(!samplesNs.isEmpty)
        samplesNs.sort()
        let count = samplesNs.count
        var sum: Double = 0
        for v in samplesNs {
            sum += Double(v)
        }
        func percentile(_ p: Double) -> Double {
            let idx = min(count - 1, max(0, Int(Double(count - 1) * p)))
            return Double(samplesNs[idx]) / 1_000.0
        }
        return LatencySummary(
            minUs: Double(samplesNs[0]) / 1_000.0,
            p50Us: percentile(0.50),
            p95Us: percentile(0.95),
            p99Us: percentile(0.99),
            maxUs: Double(samplesNs[count - 1]) / 1_000.0,
            meanUs: (sum / Double(count)) / 1_000.0
        )
    }
}

final class PerRemotePreMixDSPBenchmarkTests: XCTestCase {
    private static let sampleRate: Float = 48_000.0
    private static let framesPerBlock = 480 // 10 ms @ 48 kHz
    private static let blockBudgetUs: Double = 10_000.0
    private static let remoteSpeakerCount = 8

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

    private func makeSineBuffer(frequency: Float, amplitude: Float, frames: Int, phaseOffset: Float = 0.0) -> [Float] {
        var buf = [Float](repeating: 0, count: frames)
        for i in 0..<frames {
            buf[i] = amplitude * sinf(2.0 * Float.pi * frequency * Float(i) / Self.sampleRate + phaseOffset)
        }
        return buf
    }

    func testEightSpeakerPreMixDSPAndSidechainBenchmark() {
        let frames = Self.framesPerBlock
        let speakerCount = Self.remoteSpeakerCount
        let warmupIterations = 200
        let measureIterations = 2_000

        let pool = PrototypeSidechainPool()
        let hpf = PrototypeBiquadCoeffs.highPass(sampleRate: Self.sampleRate, frequency: 80.0)
        let peak = PrototypeBiquadCoeffs.peakingEQ(sampleRate: Self.sampleRate, frequency: 3_000.0, gainDB: 3.0, q: 1.2)

        // Pre-allocate 8 immutable configs (each ducked by slot 0 = local input mic)
        // plus 8 hazard-pointer slots (zero locks on reader path).
        let configSlots = (0..<speakerCount).map { idx in
            MumboLockFreeSnapshotSlot<PrototypeRemoteTrackConfig>(
                initial: PrototypeRemoteTrackConfig(
                    trackID: "remote:user-\(idx)",
                    gain: 0.9,
                    hpfCoeffs: hpf,
                    peakCoeffs: peak,
                    thresholdLinear: 0.08,
                    ratio: 4.0,
                    sidechainSourceSlot: 0,
                    targetActive: true
                )
            )
        }
        let trackStates = (0..<speakerCount).map { _ in
            PrototypeDSPProcessorState(sampleRate: Self.sampleRate, rampFrames: 128, startActive: true)
        }

        // Pre-allocate master bus state for Option B baseline.
        let masterConfigSlot = MumboLockFreeSnapshotSlot<PrototypeRemoteTrackConfig>(
            initial: PrototypeRemoteTrackConfig(
                trackID: "masterBus1",
                gain: 0.9,
                hpfCoeffs: hpf,
                peakCoeffs: peak,
                thresholdLinear: 0.08,
                ratio: 4.0,
                sidechainSourceSlot: 0,
                targetActive: true
            )
        )
        let masterState = PrototypeDSPProcessorState(sampleRate: Self.sampleRate, rampFrames: 128, startActive: true)

        // Synthetic immutable input signals (8 speakers at distinct voice frequencies + local mic).
        let sourceLeft: [[Float]] = (0..<speakerCount).map { idx in
            makeSineBuffer(frequency: 180.0 + Float(idx) * 95.0, amplitude: 0.25, frames: frames)
        }
        let sourceRight: [[Float]] = (0..<speakerCount).map { idx in
            makeSineBuffer(frequency: 180.0 + Float(idx) * 95.0, amplitude: 0.25, frames: frames, phaseOffset: 0.35)
        }
        let localMicLeft = makeSineBuffer(frequency: 240.0, amplitude: 0.35, frames: frames)
        let localMicRight = localMicLeft

        // Pre-allocated scratch buffers (zero heap allocation in callback loop).
        let workL = (0..<speakerCount).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
        let workR = (0..<speakerCount).map { _ in UnsafeMutablePointer<Float>.allocate(capacity: frames) }
        let mixOutL = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        let mixOutR = UnsafeMutablePointer<Float>.allocate(capacity: frames)
        defer {
            for idx in 0..<speakerCount {
                workL[idx].deallocate()
                workR[idx].deallocate()
            }
            mixOutL.deallocate()
            mixOutR.deallocate()
        }

        var optionASamplesNs = [UInt64](repeating: 0, count: measureIterations)
        var optionBSamplesNs = [UInt64](repeating: 0, count: measureIterations)

        // Measure Option A: 8 per-remote pre-mix DSP chains + pre-fader sidechain + stereo mix + Int16 pack.
        for iter in 0..<(warmupIterations + measureIterations) {
            // Simulate local mic publishing pre-fader envelope into slot 0 before render pass.
            let micEnergy: Float = (iter % 10 < 5) ? 0.28 : 0.0
            pool.publishEnvelope(micEnergy, slot: 0)

            for idx in 0..<speakerCount {
                _ = sourceLeft[idx].withUnsafeBufferPointer { src in
                    memcpy(workL[idx], src.baseAddress!, frames * MemoryLayout<Float>.size)
                }
                _ = sourceRight[idx].withUnsafeBufferPointer { src in
                    memcpy(workR[idx], src.baseAddress!, frames * MemoryLayout<Float>.size)
                }
            }

            let t0 = Self.nowNanoseconds()
            memset(mixOutL, 0, frames * MemoryLayout<Float>.size)
            memset(mixOutR, 0, frames * MemoryLayout<Float>.size)

            for idx in 0..<speakerCount {
                let dstL = workL[idx]
                let dstR = workR[idx]
                let state = trackStates[idx]
                configSlots[idx].withCurrentSnapshot { config in
                    guard let config else { return }
                    state.processBlock(
                        left: dstL,
                        right: dstR,
                        frameCount: frames,
                        config: config,
                        sidechainSlot: config.sidechainSourceSlot,
                        ownEnvelopeSlot: idx + 1,
                        sidechainPool: pool
                    )
                }
                for f in 0..<frames {
                    mixOutL[f] += dstL[f]
                    mixOutR[f] += dstR[f]
                }
            }

            for f in 0..<frames {
                mixOutL[f] = MumboAudioDSPHelpers.sanitizeUnitSample(mixOutL[f]) * MumboAudioDSPHelpers.unitToInt16
                mixOutR[f] = MumboAudioDSPHelpers.sanitizeUnitSample(mixOutR[f]) * MumboAudioDSPHelpers.unitToInt16
            }
            let t1 = Self.nowNanoseconds()

            if iter >= warmupIterations {
                optionASamplesNs[iter - warmupIterations] = t1 &- t0
            }
        }

        // Verify output buffer has zero NaN/±Inf.
        XCTAssertFalse(MumboAudioDSPHelpers.hasNonFiniteSample(mixOutL, count: frames))
        XCTAssertFalse(MumboAudioDSPHelpers.hasNonFiniteSample(mixOutR, count: frames))

        // Measure Option B: pre-mixed stereo buffer + single post-mix Master Bus DSP + input sidechain.
        for iter in 0..<(warmupIterations + measureIterations) {
            let micEnergy: Float = (iter % 10 < 5) ? 0.28 : 0.0
            pool.publishEnvelope(micEnergy, slot: 0)

            // Pre-mix represents WebRTC's built-in audio mixer output arriving at renderPreProcessingDelegate.
            for f in 0..<frames {
                mixOutL[f] = localMicLeft[f] * 0.5
                mixOutR[f] = localMicRight[f] * 0.5
            }

            let t0 = Self.nowNanoseconds()
            masterConfigSlot.withCurrentSnapshot { config in
                guard let config else { return }
                masterState.processBlock(
                    left: mixOutL,
                    right: mixOutR,
                    frameCount: frames,
                    config: config,
                    sidechainSlot: config.sidechainSourceSlot,
                    ownEnvelopeSlot: -1,
                    sidechainPool: pool
                )
            }
            for f in 0..<frames {
                mixOutL[f] = MumboAudioDSPHelpers.sanitizeUnitSample(mixOutL[f]) * MumboAudioDSPHelpers.unitToInt16
                mixOutR[f] = MumboAudioDSPHelpers.sanitizeUnitSample(mixOutR[f]) * MumboAudioDSPHelpers.unitToInt16
            }
            let t1 = Self.nowNanoseconds()

            if iter >= warmupIterations {
                optionBSamplesNs[iter - warmupIterations] = t1 &- t0
            }
        }

        XCTAssertFalse(MumboAudioDSPHelpers.hasNonFiniteSample(mixOutL, count: frames))
        XCTAssertFalse(MumboAudioDSPHelpers.hasNonFiniteSample(mixOutR, count: frames))

        let statsA = LatencySummary.compute(samplesNs: &optionASamplesNs)
        let statsB = LatencySummary.compute(samplesNs: &optionBSamplesNs)

        let pctA99 = (statsA.p99Us / Self.blockBudgetUs) * 100.0
        let pctB99 = (statsB.p99Us / Self.blockBudgetUs) * 100.0

        #if DEBUG
        let buildConfig = "debug"
        #else
        let buildConfig = "release"
        #endif

        print(
            String(
                format: "[BENCH-215][%@] OptionA(8x remote DSP+sidechain+mix @ 48kHz/480f): mean=%.2fµs p50=%.2fµs p95=%.2fµs p99=%.2fµs max=%.2fµs (p99=%.2f%% of 10ms budget)",
                buildConfig, statsA.meanUs, statsA.p50Us, statsA.p95Us, statsA.p99Us, statsA.maxUs, pctA99
            )
        )
        print(
            String(
                format: "[BENCH-215][%@] OptionB(1x masterBus DSP+input sidechain @ 48kHz/480f): mean=%.2fµs p50=%.2fµs p95=%.2fµs p99=%.2fµs max=%.2fµs (p99=%.2f%% of 10ms budget)",
                buildConfig, statsB.meanUs, statsB.p50Us, statsB.p95Us, statsB.p99Us, statsB.maxUs, pctB99
            )
        )

        XCTAssertGreaterThan(statsA.p50Us, 0.0)
        XCTAssertGreaterThanOrEqual(statsA.p99Us, statsA.p50Us)
        XCTAssertGreaterThan(statsB.p50Us, 0.0)
        XCTAssertGreaterThanOrEqual(statsB.p99Us, statsB.p50Us)
    }

    func testPreFaderSidechainDuckingAndRecovery() {
        let frames = Self.framesPerBlock
        let pool = PrototypeSidechainPool()
        let hpf = PrototypeBiquadCoeffs.highPass(sampleRate: Self.sampleRate, frequency: 80.0)
        let peak = PrototypeBiquadCoeffs.peakingEQ(sampleRate: Self.sampleRate, frequency: 2_500.0, gainDB: 0.0)
        let config = PrototypeRemoteTrackConfig(
            trackID: "remote:alice",
            gain: 1.0,
            hpfCoeffs: hpf,
            peakCoeffs: peak,
            thresholdLinear: 0.05,
            ratio: 6.0,
            sidechainSourceSlot: 0,
            targetActive: true
        )
        let state = PrototypeDSPProcessorState(sampleRate: Self.sampleRate, rampFrames: 64, startActive: true)
        let src = makeSineBuffer(frequency: 440.0, amplitude: 0.5, frames: frames)
        var left = src
        var right = src

        // 1. Quiet sidechain key -> unity gain (no ducking).
        pool.publishEnvelope(0.0, slot: 0)
        for _ in 0..<20 {
            left = src
            right = src
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    state.processBlock(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        frameCount: frames,
                        config: config,
                        sidechainSlot: 0,
                        ownEnvelopeSlot: 1,
                        sidechainPool: pool
                    )
                }
            }
        }
        let unityGain = state.lastDuckGain
        XCTAssertEqual(unityGain, 1.0, accuracy: 0.01)

        // 2. Active local mic key (0.5 RMS vs 0.05 threshold, 6:1 ratio -> ~16.7 dB reduction).
        pool.publishEnvelope(0.5, slot: 0)
        for _ in 0..<20 {
            left = src
            right = src
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    state.processBlock(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        frameCount: frames,
                        config: config,
                        sidechainSlot: 0,
                        ownEnvelopeSlot: 1,
                        sidechainPool: pool
                    )
                }
            }
        }
        let duckedGain = state.lastDuckGain
        let attenuationDB = -20.0 * log10f(max(1e-5, duckedGain))
        XCTAssertGreaterThan(attenuationDB, 10.0, "Expected >10 dB ducking attenuation, got \(attenuationDB) dB")

        // 3. Key drops back to silence -> envelope releases cleanly back near unity.
        pool.publishEnvelope(0.0, slot: 0)
        for _ in 0..<80 {
            left = src
            right = src
            left.withUnsafeMutableBufferPointer { lPtr in
                right.withUnsafeMutableBufferPointer { rPtr in
                    state.processBlock(
                        left: lPtr.baseAddress!,
                        right: rPtr.baseAddress!,
                        frameCount: frames,
                        config: config,
                        sidechainSlot: 0,
                        ownEnvelopeSlot: 1,
                        sidechainPool: pool
                    )
                }
            }
        }
        XCTAssertGreaterThan(state.lastDuckGain, 0.90)
    }

    func testLockFreeHotSwapChurnAndClickFreeRamp() {
        let frames = Self.framesPerBlock
        let speakerCount = Self.remoteSpeakerCount
        let pool = PrototypeSidechainPool()
        let hpf = PrototypeBiquadCoeffs.highPass(sampleRate: Self.sampleRate, frequency: 80.0)
        let peak = PrototypeBiquadCoeffs.peakingEQ(sampleRate: Self.sampleRate, frequency: 3_000.0, gainDB: 2.0)

        let slots = (0..<speakerCount).map { idx in
            MumboLockFreeSnapshotSlot<PrototypeRemoteTrackConfig>(
                initial: PrototypeRemoteTrackConfig(
                    trackID: "remote:churn-\(idx)",
                    hpfCoeffs: hpf,
                    peakCoeffs: peak,
                    sidechainSourceSlot: 0,
                    targetActive: true
                )
            )
        }
        let states = (0..<speakerCount).map { _ in
            PrototypeDSPProcessorState(sampleRate: Self.sampleRate, rampFrames: 128, startActive: true)
        }

        // Verify click-free ramp on abrupt detach/re-attach (no full-scale step jump).
        let constSignal = [Float](repeating: 0.5, count: frames)
        var rampL = constSignal
        var rampR = constSignal
        let detachConfig = PrototypeRemoteTrackConfig(
            trackID: "remote:ramp",
            hpfCoeffs: PrototypeBiquadCoeffs(),
            peakCoeffs: PrototypeBiquadCoeffs(),
            thresholdLinear: 1.0,
            ratio: 1.0,
            sidechainSourceSlot: -1,
            targetActive: false
        )
        let rampState = PrototypeDSPProcessorState(sampleRate: Self.sampleRate, rampFrames: 128, startActive: true)
        rampL.withUnsafeMutableBufferPointer { lPtr in
            rampR.withUnsafeMutableBufferPointer { rPtr in
                rampState.processBlock(
                    left: lPtr.baseAddress!,
                    right: rPtr.baseAddress!,
                    frameCount: frames,
                    config: detachConfig,
                    sidechainSlot: -1,
                    ownEnvelopeSlot: -1,
                    sidechainPool: pool
                )
            }
        }
        var maxStep: Float = 0.0
        for i in 1..<frames {
            maxStep = max(maxStep, abs(rampL[i] - rampL[i - 1]))
        }
        XCTAssertLessThan(maxStep, 0.02, "Expected smooth detach ramp without click/pop discontinuity")
        XCTAssertEqual(rampState.currentGainRamp, 0.0, accuracy: 0.0001)

        // Concurrent join/leave/re-subscribe churn: audio thread reads lock-free while control thread publishes.
        let readerStarted = DispatchSemaphore(value: 0)
        let readerDone = expectation(description: "audio thread finished churn")
        let stopFlag = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        let readerBlocks = UnsafeMutablePointer<Int32>.allocate(capacity: 1)
        stopFlag.initialize(to: 0)
        readerBlocks.initialize(to: 0)
        defer {
            stopFlag.deinitialize(count: 1)
            stopFlag.deallocate()
            readerBlocks.deinitialize(count: 1)
            readerBlocks.deallocate()
        }

        DispatchQueue.global(qos: .userInteractive).async {
            var left = [Float](repeating: 0.2, count: frames)
            var right = [Float](repeating: 0.2, count: frames)
            var blocksProcessed: Int32 = 0
            var sawNonFinite = false
            readerStarted.signal()

            while MumboLockFreeAtomics.loadInt32(stopFlag) == 0 || blocksProcessed < 25 {
                pool.publishEnvelope(Float(blocksProcessed % 5) * 0.08, slot: 0)
                for idx in 0..<speakerCount {
                    left.withUnsafeMutableBufferPointer { lPtr in
                        right.withUnsafeMutableBufferPointer { rPtr in
                            slots[idx].withCurrentSnapshot { cfg in
                                guard let cfg else { return }
                                states[idx].processBlock(
                                    left: lPtr.baseAddress!,
                                    right: rPtr.baseAddress!,
                                    frameCount: frames,
                                    config: cfg,
                                    sidechainSlot: cfg.sidechainSourceSlot,
                                    ownEnvelopeSlot: idx + 1,
                                    sidechainPool: pool
                                )
                            }
                        }
                    }
                }
                if left.contains(where: { !$0.isFinite }) || right.contains(where: { !$0.isFinite }) {
                    sawNonFinite = true
                }
                blocksProcessed += 1
                MumboLockFreeAtomics.storeInt32(blocksProcessed, to: readerBlocks)
            }

            XCTAssertFalse(sawNonFinite)
            XCTAssertGreaterThanOrEqual(blocksProcessed, 25)
            readerDone.fulfill()
        }

        XCTAssertEqual(readerStarted.wait(timeout: .now() + 2.0), .success)

        for round in 0..<300 {
            let idx = round % speakerCount
            let isActive = (round % 3) != 0
            let scSlot = isActive ? (round % 2 == 0 ? 0 : -1) : -1
            let dynamicPeak = PrototypeBiquadCoeffs.peakingEQ(
                sampleRate: Self.sampleRate,
                frequency: 1_200.0 + Float((round % 5) * 400),
                gainDB: isActive ? 2.5 : -1.5
            )
            slots[idx].publish(
                PrototypeRemoteTrackConfig(
                    trackID: "remote:churn-\(idx)-\(round)",
                    gain: isActive ? 0.85 : 0.0,
                    hpfCoeffs: hpf,
                    peakCoeffs: dynamicPeak,
                    sidechainSourceSlot: scSlot,
                    targetActive: isActive
                )
            )
            if round % 10 == 0 {
                for slot in slots {
                    _ = slot.reclaimRetired()
                }
            }
        }

        MumboLockFreeAtomics.storeInt32(1, to: stopFlag)
        wait(for: [readerDone], timeout: 5.0)
        for slot in slots {
            _ = slot.reclaimRetired()
            XCTAssertEqual(slot.retiredCount, 0)
        }
    }
}
