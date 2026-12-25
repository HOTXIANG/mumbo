import MumboCore
@testable import MumboLiveKit
import XCTest

final class LiveStageTransportOptionsTests: XCTestCase {
    @MainActor
    func testMakeConnectOptionsDisablesAutoSubscribeForOnDemandVideo() {
        let options = LiveKitVoiceTransport.makeConnectOptions(from: .default)
        XCTAssertFalse(options.autoSubscribe)
    }
}
