import Foundation
import XCTest
@testable import MumboCore

final class MutedLocalMonitorMeterTests: XCTestCase {
    private func runGateFrame(
        _ gate: MumboInStreamAudioGate,
        samples: inout [Float],
        sampleRateHz: Int = 48_000,
        sampleScale: Float = MumboAudioDSPHelpers.int16ToUnit
    ) -> Bool {
        samples.withUnsafeMutableBufferPointer { buf in
            var ptrs: [UnsafeMutablePointer<Float>] = [buf.baseAddress!]
            return ptrs.withUnsafeMutableBufferPointer { table in
                gate.processInPlace(
                    channels: table.baseAddress!,
                    channelCount: 1,
                    frameCount: buf.count,
                    sampleRateHz: sampleRateHz,
                    sampleScale: sampleScale
                )
            }
        }
    }

    func testGateExposesPreMuteInputWhileZeroingUplinkPCMAndRawInputWhenSelfMuted() {
        let gate = MumboInStreamAudioGate(mode: .continuous, blankingSeconds: 0.0)
        gate.setSelfMuted(true)

        let frames = 480
        var samples = [Float](repeating: 0.4 * 32_768.0, count: frames)
        let passed = runGateFrame(gate, samples: &samples)

        XCTAssertFalse(passed)
        XCTAssertTrue(samples.allSatisfy { $0 == 0.0 }, "Zero PCM audio may leave the gate while self-muted")

        let snap = gate.meterSnapshot()
        XCTAssertFalse(snap.isGateOpen)
        XCTAssertEqual(snap.rawInputRMS, 0.0)
        XCTAssertEqual(snap.rawInputPeak, 0.0)
        XCTAssertEqual(snap.outputRMS, 0.0)
        XCTAssertEqual(snap.outputPeak, 0.0)
        XCTAssertEqual(snap.preMuteInputRMS, 0.4, accuracy: 0.005)
        XCTAssertEqual(snap.preMuteInputPeak, 0.4, accuracy: 0.005)
    }

    func testGateExposesPreMuteInputWhileZeroingUplinkPCMAndRawInputWhenDeafened() {
        let gate = MumboInStreamAudioGate(mode: .vad, blankingSeconds: 0.0)
        gate.setDeafened(true)

        let frames = 480
        var samples = [Float](repeating: 0.5 * 32_768.0, count: frames)
        let passed = runGateFrame(gate, samples: &samples)

        XCTAssertFalse(passed)
        XCTAssertTrue(samples.allSatisfy { $0 == 0.0 }, "Zero PCM audio may leave the gate while deafened")

        let snap = gate.meterSnapshot()
        XCTAssertFalse(snap.isGateOpen)
        XCTAssertEqual(snap.rawInputRMS, 0.0)
        XCTAssertEqual(snap.rawInputPeak, 0.0)
        XCTAssertEqual(snap.outputRMS, 0.0)
        XCTAssertEqual(snap.outputPeak, 0.0)
        XCTAssertEqual(snap.preMuteInputRMS, 0.5, accuracy: 0.005)
        XCTAssertEqual(snap.preMuteInputPeak, 0.5, accuracy: 0.005)
    }

    func testGateExposesPreMuteInputWhilePTTIdleAndZeroesOutput() {
        let gate = MumboInStreamAudioGate(mode: .ptt, blankingSeconds: 0.0)
        gate.setSelfMuted(true)
        gate.setPTTActive(false)

        let frames = 480
        var samples = [Float](repeating: 0.25 * 32_768.0, count: frames)
        let passed = runGateFrame(gate, samples: &samples)

        XCTAssertFalse(passed)
        XCTAssertTrue(samples.allSatisfy { $0 == 0.0 })

        let snap = gate.meterSnapshot()
        XCTAssertFalse(snap.isGateOpen)
        XCTAssertEqual(snap.rawInputRMS, 0.0)
        XCTAssertEqual(snap.rawInputPeak, 0.0)
        XCTAssertEqual(snap.preMuteInputRMS, 0.25, accuracy: 0.005)
        XCTAssertEqual(snap.preMuteInputPeak, 0.25, accuracy: 0.005)
    }

    func testGateSanitizesNonFiniteSamplesInPreMuteMonitorWhenMuted() {
        let gate = MumboInStreamAudioGate(mode: .continuous, blankingSeconds: 0.0)
        gate.setSelfMuted(true)

        var samples: [Float] = [Float.nan, Float.infinity, -Float.infinity, 0.0]
        let passed = runGateFrame(gate, samples: &samples)

        XCTAssertFalse(passed)
        XCTAssertTrue(samples.allSatisfy { $0 == 0.0 })

        let snap = gate.meterSnapshot()
        XCTAssertTrue(snap.preMuteInputRMS.isFinite)
        XCTAssertTrue(snap.preMuteInputPeak.isFinite)
        XCTAssertEqual(snap.preMuteInputRMS, 0.0)
        XCTAssertEqual(snap.preMuteInputPeak, 0.0)
    }

    @MainActor
    func testSessionStoreSeparatesMonitorLevelFromSuppressedUplinkLevel() async throws {
        let suiteName = "com.mumbo.muted-local-monitor.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suiteName)!
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let transport = MockVoiceTransport()
        let store = MumboSessionStore(voiceTransport: transport, userDefaults: defaults)

        transport.isLocalInputCaptureActive = true
        transport.participants = [
            MumboParticipant(
                id: "local",
                displayName: "Local",
                channelID: "ch-1",
                isMuted: true,
                talkingState: .passive,
                isSelf: true,
                audioLevel: 0.0
            )
        ]

        // 1. Self-muted in call
        try await transport.setMuted(true)
        transport.localAudioLevel = 0.7
        transport.localInputMonitorLevel = 0.62
        transport.onStateChange?()

        XCTAssertTrue(store.isMuted)
        XCTAssertEqual(store.localAudioLevel, 0.0)
        XCTAssertEqual(store.localInputMonitorLevel, 0.62, accuracy: 0.0001)
        XCTAssertEqual(
            store.localInputMonitorDBFS,
            MumboAudioDSPHelpers.normalizedToDBFS(0.62),
            accuracy: 0.001
        )
        XCTAssertTrue(store.isLocalInputCaptureActive)
        XCTAssertEqual(store.liveParticipants.first?.talkingState, .passive)

        // 2. Deafened in call
        try await transport.setDeafened(true)
        transport.isLocalInputCaptureActive = false
        transport.localInputMonitorLevel = 0.45
        transport.onStateChange?()

        XCTAssertTrue(store.isDeafened)
        XCTAssertEqual(store.localAudioLevel, 0.0)
        XCTAssertEqual(store.localInputMonitorLevel, 0.45, accuracy: 0.0001)
        XCTAssertFalse(store.isLocalInputCaptureActive)

        // 3. Server-muted / server-deafened
        transport.setServerModerationState(muted: true, deafened: false)
        transport.localInputMonitorLevel = 0.33
        transport.onStateChange?()

        XCTAssertTrue(store.isServerMuted)
        XCTAssertEqual(store.localAudioLevel, 0.0)
        XCTAssertEqual(store.localInputMonitorLevel, 0.33, accuracy: 0.0001)

        // 4. PTT mode idle
        transport.setServerModerationState(muted: false, deafened: false)
        try await transport.setDeafened(false)
        store.transmitMode = .ptt
        transport.localAudioLevel = 0.55
        transport.localInputMonitorLevel = 0.51
        transport.isLocalInputCaptureActive = true
        transport.onStateChange?()

        XCTAssertTrue(store.isMuted)
        XCTAssertEqual(store.localAudioLevel, 0.0)
        XCTAssertEqual(store.localInputMonitorLevel, 0.51, accuracy: 0.0001)

        // 5. Disconnect resets both uplink and pre-mute monitor levels to 0.0 / -60 dBFS (-∞ display).
        await store.disconnectFromServer()
        XCTAssertEqual(store.localAudioLevel, 0.0)
        XCTAssertEqual(store.localInputMonitorLevel, 0.0)
        XCTAssertEqual(store.localInputMonitorDBFS, MumboAudioDSPHelpers.meterFloorDBFS)
        XCTAssertEqual(
            MumboAudioDSPHelpers.formattedDBFS(fromNormalized: store.localInputMonitorLevel, showInfinityAtFloor: true),
            "-∞ dBFS"
        )
        XCTAssertFalse(store.isLocalInputCaptureActive)
    }

    @MainActor
    func testMockTransportSimulateDisconnectResetsMonitorLevel() {
        let transport = MockVoiceTransport()
        transport.localAudioLevel = 0.4
        transport.localInputMonitorLevel = 0.6

        XCTAssertTrue(transport.simulateDisconnect(reason: .userInitiated))
        XCTAssertEqual(transport.localAudioLevel, 0.0)
        XCTAssertEqual(transport.localInputMonitorLevel, 0.0)
    }
}
