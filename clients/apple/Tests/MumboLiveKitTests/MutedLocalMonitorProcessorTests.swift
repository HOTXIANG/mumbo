import MumboCore
import XCTest
@testable import MumboLiveKit

final class MutedLocalMonitorProcessorTests: XCTestCase {
    func testProcessorInputMonitorSnapshotStartsEmptyAndClearsOnResetMeter() {
        let chain = MumboAudioUnitDSPChain(trackKey: MumboTrackKey.input.rawKey)
        let gate = MumboInStreamAudioGate(mode: .vad, blankingSeconds: 0.0)
        let processor = LiveKitAudioRackProcessor(
            trackKey: MumboTrackKey.input.rawKey,
            chain: chain,
            audioGate: gate
        )

        let initial = processor.inputMonitorLevelSnapshot()
        XCTAssertEqual(initial.rms, 0.0)
        XCTAssertEqual(initial.peak, 0.0)
        XCTAssertFalse(initial.hasProcessedFrames)

        processor.resetMeter()
        let reset = processor.inputMonitorLevelSnapshot()
        XCTAssertEqual(reset.rms, 0.0)
        XCTAssertEqual(reset.peak, 0.0)
        XCTAssertFalse(reset.hasProcessedFrames)
    }

    @MainActor
    func testLiveKitVoiceTransportExposesMonitorPropertiesAndResetsOnDisconnect() async {
        let transport = LiveKitVoiceTransport()
        XCTAssertEqual(transport.localAudioLevel, 0.0)
        XCTAssertEqual(transport.localInputMonitorLevel, 0.0)
        XCTAssertEqual(transport.localInputMonitorDBFS, MumboAudioDSPHelpers.meterFloorDBFS)
        XCTAssertFalse(transport.isLocalInputCaptureActive)

        await transport.disconnect()
        XCTAssertEqual(transport.localAudioLevel, 0.0)
        XCTAssertEqual(transport.localInputMonitorLevel, 0.0)
        XCTAssertEqual(transport.localInputMonitorDBFS, MumboAudioDSPHelpers.meterFloorDBFS)
        XCTAssertFalse(transport.isLocalInputCaptureActive)
    }
}
