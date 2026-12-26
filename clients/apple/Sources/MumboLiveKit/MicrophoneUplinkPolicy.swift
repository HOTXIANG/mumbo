/// A temporary ceiling for the next microphone publication. LiveKit Swift 2.21
/// has no public setter for a running audio sender. Never restart capture to
/// apply this hint, or feed it back into the user's audio preferences.
struct MicrophoneUplinkPolicy {
    struct Report {
        let streamID: String
        let sent: UInt64
        let polledAtUs: Double
        let receivedAtUs: Double
        let loss: Double
        let rttSeconds: Double
    }

    private var previous: Report?
    private var recent: [Report] = []
    private var congested = 0
    private var healthy = 0
    private var pending: (bps: Int, updatedAtNs: UInt64)?

    /// Carry only a short-lived budget across a warm handoff. A new sender
    /// always needs its own packet counters and RTT baseline.
    mutating func beginPublication(samePath: Bool) {
        resetFeedback()
        if !samePath { pending = nil }
    }

    mutating func resetFeedback() {
        previous = nil
        recent.removeAll(keepingCapacity: true)
        congested = 0
        healthy = 0
    }

    func limitBps(ceiling: Int, nowNs: UInt64) -> Int {
        guard let pending, nowNs >= pending.updatedAtNs,
              nowNs - pending.updatedAtNs < 60_000_000_000 else { return ceiling }
        return min(ceiling, pending.bps)
    }

    mutating func observe(_ report: Report, ceiling: Int, nowNs: UInt64) {
        // Both stats timestamps are SDK microseconds. Count each RTCP report
        // once even if several local polls return it.
        let ageUs = report.polledAtUs - report.receivedAtUs
        guard (0...15_000_000).contains(ageUs), (0...1).contains(report.loss),
              report.rttSeconds.isFinite, report.rttSeconds > 0 else {
            resetFeedback()
            return
        }
        let last = previous
        if let last, last.streamID == report.streamID, report.receivedAtUs <= last.receivedAtUs {
            return
        }
        previous = report
        guard let last, last.streamID == report.streamID,
              report.receivedAtUs - last.receivedAtUs <= 15_000_000,
              report.sent >= last.sent, report.sent - last.sent >= 20 else {
            recent = [report]
            congested = 0
            healthy = 0
            return
        }

        recent.removeAll { report.receivedAtUs - $0.receivedAtUs > 60_000_000 }
        recent.append(report)
        let baseline = recent.reduce(report.rttSeconds) { min($0, $1.rttSeconds) }
        let excess = report.rttSeconds - baseline
        congested = report.loss >= 0.05 && excess >= 0.060 ? congested + 1 : 0
        healthy = report.loss <= 0.02 && excess <= 0.030 ? healthy + 1 : 0

        var target = limitBps(ceiling: ceiling, nowNs: nowNs)
        if congested >= 2 {
            target = min(ceiling, max(16_000, target / 2))
            congested = 0
        } else if healthy >= 4 {
            target = min(ceiling, (target * 3 + 1) / 2)
            healthy = 0
        } else {
            return
        }
        pending = target < ceiling ? (target, nowNs) : nil
    }
}
