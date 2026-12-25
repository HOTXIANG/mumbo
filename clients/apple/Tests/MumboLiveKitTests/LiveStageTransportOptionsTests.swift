import MumboCore
@testable import MumboLiveKit
import XCTest

final class LiveStageTransportOptionsTests: XCTestCase {
    @MainActor
    func testMakeConnectOptionsDisablesAutoSubscribeForOnDemandVideo() {
        let options = LiveKitVoiceTransport.makeConnectOptions(from: .default)
        XCTAssertFalse(options.autoSubscribe)

        let loopbackSubOptions = LiveKitVoiceTransport.makeConnectOptions(from: .default, autoSubscribe: true)
        XCTAssertTrue(loopbackSubOptions.autoSubscribe)
    }
}
