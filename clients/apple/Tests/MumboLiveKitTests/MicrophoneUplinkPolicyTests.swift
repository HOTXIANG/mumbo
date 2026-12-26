import XCTest
@testable import MumboLiveKit

final class MicrophoneUplinkPolicyTests: XCTestCase {
    private func sample(
        _ index: Int,
        loss: Double = 0.08,
        rtt: Double = 0.16,
        sent: UInt64? = nil,
        ageUs: Double = 200_000,
        stream: String = "mic"
    ) -> MicrophoneUplinkPolicy.Report {
        let time = Double(index) * 3_000_000
        return .init(
            streamID: stream,
            sent: sent ?? UInt64(index * 150),
            polledAtUs: time + ageUs,
            receivedAtUs: time,
            loss: loss,
            rttSeconds: rtt
        )
    }

    func testOnlyDistinctReportsWithBothLossAndExcessDelayCutTheLimit() {
        var policy = MicrophoneUplinkPolicy()
        policy.observe(sample(1, loss: 0, rtt: 0.05), ceiling: 128_000, nowNs: 1)
        policy.observe(sample(2, rtt: 0.05), ceiling: 128_000, nowNs: 2)
        policy.observe(sample(3, rtt: 0.05), ceiling: 128_000, nowNs: 3)
        policy.observe(sample(4, loss: 0), ceiling: 128_000, nowNs: 4)
        policy.observe(sample(5, loss: 0), ceiling: 128_000, nowNs: 5)
        policy.observe(sample(6), ceiling: 128_000, nowNs: 6)
        policy.observe(sample(6, sent: 1_000, ageUs: 2_000_000), ceiling: 128_000, nowNs: 7)
        policy.observe(sample(5), ceiling: 128_000, nowNs: 8)
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 8), 128_000)
        policy.observe(sample(7), ceiling: 128_000, nowNs: 9)
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 9), 64_000)
        XCTAssertEqual(policy.limitBps(ceiling: 48_000, nowNs: 9), 48_000)
    }

    func testSparseTrafficChangedSenderOrInvalidReportBreaksStreak() {
        for invalid in [
            sample(3, sent: 301), sample(3, sent: 1), sample(3, stream: "other"),
            sample(3, loss: .nan), sample(3, rtt: .infinity), sample(3, loss: 1.5),
            sample(3, ageUs: -1), sample(3, ageUs: 15_000_001), sample(8)
        ] {
            var policy = MicrophoneUplinkPolicy()
            policy.observe(sample(1, loss: 0, rtt: 0.05), ceiling: 128_000, nowNs: 1)
            policy.observe(sample(2), ceiling: 128_000, nowNs: 2)
            policy.observe(invalid, ceiling: 128_000, nowNs: 3)
            policy.observe(sample(9), ceiling: 128_000, nowNs: 4)
            XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 4), 128_000)
        }
    }

    func testPlaceholderRTTAndClosedGateCannotCreateAnArtificialBaseline() {
        var policy = MicrophoneUplinkPolicy()
        policy.observe(sample(1, loss: 0, rtt: 0), ceiling: 128_000, nowNs: 1)
        policy.observe(sample(2), ceiling: 128_000, nowNs: 2)
        policy.observe(sample(3), ceiling: 128_000, nowNs: 3)
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 3), 128_000)
        policy.observe(sample(4, loss: 0, rtt: 0.05), ceiling: 128_000, nowNs: 4)
        policy.observe(sample(5), ceiling: 128_000, nowNs: 5)
        policy.resetFeedback()
        policy.observe(sample(6), ceiling: 128_000, nowNs: 6)
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 6), 128_000)
    }

    func testRepeatedCutsReachSpeechFloorAndFourHealthyReportsRecoverOneStep() {
        var policy = MicrophoneUplinkPolicy()
        policy.observe(sample(1, loss: 0, rtt: 0.05), ceiling: 128_000, nowNs: 1)
        for index in 2...9 {
            policy.observe(sample(index), ceiling: 128_000, nowNs: UInt64(index))
        }
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 9), 16_000)
        XCTAssertEqual(policy.limitBps(ceiling: 12_000, nowNs: 9), 12_000)
        for index in 10...12 {
            policy.observe(sample(index, loss: 0.01, rtt: 0.06), ceiling: 128_000, nowNs: UInt64(index))
        }
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 12), 16_000)
        policy.observe(sample(13, loss: 0.01, rtt: 0.06), ceiling: 128_000, nowNs: 13)
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 13), 24_000)
        for index in 14...33 {
            policy.observe(sample(index, loss: 0, rtt: 0.05), ceiling: 128_000, nowNs: UInt64(index))
        }
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 33), 128_000)
    }

    func testOnlyRecentLimitSurvivesWarmPublicationAndFeedbackAlwaysRestarts() {
        var policy = MicrophoneUplinkPolicy()
        policy.observe(sample(1, loss: 0, rtt: 0.05), ceiling: 128_000, nowNs: 1)
        policy.observe(sample(2), ceiling: 128_000, nowNs: 2)
        policy.observe(sample(3), ceiling: 128_000, nowNs: 3)
        policy.observe(sample(4), ceiling: 128_000, nowNs: 4)
        policy.beginPublication(samePath: true)
        policy.observe(sample(5), ceiling: 128_000, nowNs: 5)
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 5), 64_000)
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 60_000_000_003), 128_000)
        policy.beginPublication(samePath: false)
        XCTAssertEqual(policy.limitBps(ceiling: 128_000, nowNs: 6), 128_000)
    }
}
