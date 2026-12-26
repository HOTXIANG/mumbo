import type { RTCStatsReportLike } from "./livekit-transport.ts";

export type MicrophoneSender = Pick<RTCRtpSender, "getParameters" | "setParameters">;

interface Feedback {
  stream: string;
  time: number;
  sent: number;
  loss: number;
  rtt: number;
}

// An RTCP receiver report can span several 3 s polls. Use its receipt time,
// not the timestamp of the local stats query, to count distinct observations.
const MAX_REPORT_GAP_MS = 15_000;
const SPEECH_FLOOR_BPS = 16_000;

function microphoneFeedback(report: RTCStatsReportLike): Feedback | undefined {
  const stats = [...report.values()];
  const out = stats.find(s => s.type === "outbound-rtp" && (s.kind ?? s.mediaType) === "audio");
  if (!out || typeof out.remoteId !== "string" || typeof out.id !== "string") return;
  const remote = stats.find(s => s.type === "remote-inbound-rtp" && s.id === out.remoteId);
  if (!remote || (remote.localId !== undefined && remote.localId !== out.id) ||
      (remote.kind !== undefined && remote.kind !== "audio")) return;
  const { timestamp: time, fractionLost: loss, roundTripTime: rtt } = remote;
  const { timestamp: now, packetsSent: sent } = out;
  if (
    typeof time !== "number" || !Number.isFinite(time) ||
    typeof now !== "number" || !Number.isFinite(now) || now < time || now - time > MAX_REPORT_GAP_MS ||
    typeof sent !== "number" || !Number.isSafeInteger(sent) || sent < 0 ||
    typeof loss !== "number" || !Number.isFinite(loss) || loss < 0 || loss > 1 ||
    typeof rtt !== "number" || !Number.isFinite(rtt) || rtt < 0
  ) return;
  return { stream: out.id, time, sent, loss, rtt };
}

/** One microphone sender. The browser still controls the actual send rate. */
export class MicrophoneUplink {
  readonly sender: MicrophoneSender;
  private previous?: Feedback;
  private recent: Feedback[] = [];
  private congested = 0;
  private healthy = 0;
  private reducedTo?: number;
  private externalLimit = Infinity;
  private lastApplied: number;

  constructor(sender: MicrophoneSender, publishedBps: number) {
    this.sender = sender;
    this.lastApplied = publishedBps;
  }

  // Keep ownership of a temporary cap if LiveKit reuses the sender after a pause.
  resetFeedback(): void {
    this.previous = undefined;
    this.recent = [];
    this.congested = this.healthy = 0;
  }

  private observe(report: RTCStatsReportLike): "cut" | "recover" | undefined {
    const sample = microphoneFeedback(report);
    if (!sample) {
      this.resetFeedback();
      return;
    }
    const prev = this.previous;
    if (prev && prev.stream === sample.stream && sample.time <= prev.time) return;
    this.previous = sample;
    if (!prev || sample.stream !== prev.stream || sample.time - prev.time > MAX_REPORT_GAP_MS ||
        sample.sent - prev.sent < 20) {
      // A new SSRC, a suspended tab or sparse DTX traffic needs a fresh baseline.
      this.recent = [sample];
      this.congested = this.healthy = 0;
      return;
    }

    this.recent = this.recent.filter(s => sample.time - s.time <= 60_000);
    this.recent.push(sample);
    const baseline = Math.min(...this.recent.map(s => s.rtt));
    const excess = sample.rtt - baseline;
    this.congested = sample.loss >= 0.05 && excess >= 0.060 ? this.congested + 1 : 0;
    this.healthy = sample.loss <= 0.02 && excess <= 0.030 ? this.healthy + 1 : 0;
    if (this.congested >= 2) {
      this.congested = 0;
      return "cut";
    }
    if (this.healthy >= 4 && this.reducedTo !== undefined) {
      this.healthy = 0;
      return "recover";
    }
  }

  async update(ceiling: number, adaptive: boolean, report?: RTCStatsReportLike): Promise<void> {
    const action = adaptive && report ? this.observe(report) : undefined;
    if (!adaptive || !report) this.resetFeedback();
    const params = this.sender.getParameters();
    if (params.encodings.length !== 1) return;
    const encoding = params.encodings[0];
    if (encoding.active === false) return;
    const current = encoding.maxBitrate;
    if (current === undefined && this.lastApplied === ceiling && !action) return;
    if (current !== this.lastApplied && current !== ceiling) {
      // The SDK or another writer may impose a tighter ceiling mid-call.
      this.externalLimit = current ?? Infinity;
      this.reducedTo = undefined;
    }
    const maximum = Math.min(ceiling, this.externalLimit);
    let target = Math.min(maximum, adaptive ? this.reducedTo ?? Infinity : Infinity);
    if (action === "cut") {
      target = Math.min(maximum, Math.max(SPEECH_FLOOR_BPS, Math.floor(target / 2)));
    } else if (action === "recover") {
      target = Math.min(maximum, Math.ceil(target * 1.5));
    }
    if (target !== current) {
      // Read/modify/write in the same task to preserve the WebRTC transaction ID.
      encoding.maxBitrate = target;
      await this.sender.setParameters(params);
    }
    this.lastApplied = target;
    this.reducedTo = target < maximum ? target : undefined;
  }
}
