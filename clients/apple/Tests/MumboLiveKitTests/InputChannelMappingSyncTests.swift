import MumboCore
@testable import MumboLiveKit
import XCTest

final class InputChannelMappingSyncTests: XCTestCase {
    @MainActor
    func testSetInputChannelMappingEmitsOnStateChangeOnlyWhenEffectiveMappingChanges() {
        let transport = LiveKitVoiceTransport()
        var stateChanges = 0
        transport.onStateChange = {
            stateChanges += 1
        }

        // Starts at `.default` (stereoMix, 1, 1, 2); re-applying the same effective mapping is silent.
        transport.setInputChannelMapping(.default)
        XCTAssertEqual(stateChanges, 0)
        XCTAssertEqual(transport.inputChannelMapping, .default)

        // Changing to mono ch 2 changes effective clamped mapping -> emits once.
        let monoCh2 = MumboInputChannelMapping(mode: .mono, monoChannel: 2)
        transport.setInputChannelMapping(monoCh2)
        XCTAssertEqual(stateChanges, 1)
        XCTAssertEqual(transport.inputChannelMapping, monoCh2)

        // Setting the exact same mapping or an out-of-range value that clamps to the same effective
        // mapping (default fallback device channel count = 2) must not emit `onStateChange`.
        transport.setInputChannelMapping(monoCh2)
        transport.setInputChannelMapping(MumboInputChannelMapping(mode: .mono, monoChannel: 8))
        XCTAssertEqual(stateChanges, 1)
        XCTAssertEqual(transport.inputChannelMapping, monoCh2)

        // Restoring `.default` emits once more.
        transport.setInputChannelMapping(.default)
        XCTAssertEqual(stateChanges, 2)
        XCTAssertEqual(transport.inputChannelMapping, .default)
    }
}
