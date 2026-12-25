import type { LoopbackMode, LoopbackStateSnapshot } from "../loopback.ts";
import { clampLoopbackGain } from "../loopback.ts";
import { IconClose, IconMicOff, IconSpeaker, IconSpeakerOff } from "./Icons.tsx";

interface LoopbackBannerProps {
  loopback: LoopbackStateSnapshot;
  onStop: () => void;
}

export function LoopbackBanner({ loopback, onStop }: LoopbackBannerProps) {
  if (loopback.mode === "off") return null;
  const isServer = loopback.mode === "server";
  const rttMs = loopback.telemetry?.rtt_ms;

  return (
    <div
      class={`loopback-banner ${isServer ? "server" : "local"}`}
      role="status"
      aria-label={`${isServer ? "Server" : "Local"} Audio Loopback Active. Not transmitting to channel.`}
    >
      <div class="loopback-banner-left">
        <span class="loopback-banner-dot" aria-hidden="true" />
        <div class="loopback-banner-copy">
          <strong>
            {isServer ? "Server Audio Loopback Active" : "Local Audio Loopback Active"}
          </strong>
          <span>
            {isServer
              ? "Not transmitting to channel · Private SFU round-trip"
              : "Not transmitting to channel · Local device monitor"}
          </span>
        </div>
      </div>

      <div class="loopback-banner-right">
        {isServer && (
          <span class="loopback-rtt-pill">
            {rttMs !== null && rttMs !== undefined ? `${rttMs} ms RTT` : "— ms RTT"}
          </span>
        )}
        <button
          type="button"
          class="loopback-banner-stop"
          aria-label="Stop audio loopback"
          onClick={onStop}
        >
          Stop
        </button>
      </div>
    </div>
  );
}

interface LoopbackPanelProps {
  loopback: LoopbackStateSnapshot;
  isDeafened: boolean;
  serverDisabledReason: string | null;
  onSelectMode: (mode: LoopbackMode) => void;
  onGainChange: (gain: number) => void;
  onStop: () => void;
  onClose?: () => void;
  embedded?: boolean;
}

export function LoopbackPanel({
  loopback,
  isDeafened,
  serverDisabledReason,
  onSelectMode,
  onGainChange,
  onStop,
  onClose,
  embedded = false,
}: LoopbackPanelProps) {
  const isActive = loopback.mode !== "off";
  const isServer = loopback.mode === "server";
  const gain = clampLoopbackGain(loopback.gain);
  const gainPct = Math.round(gain * 100);
  const level = !isActive || isDeafened ? 0 : Math.min(1, Math.max(0, loopback.audioLevel));
  const levelPct = Math.round(level * 100);

  return (
    <section
      class={embedded ? "loopback-embedded" : "loopback-card"}
      aria-label="Audio Loopback Test"
    >
      {!embedded && (
        <div class="loopback-card-header">
          <strong>Audio Loopback Test</strong>
          {onClose && (
            <button
              type="button"
              class="btn-ghost"
              aria-label="Close loopback panel"
              onClick={onClose}
            >
              <IconClose size={13} />
            </button>
          )}
        </div>
      )}

      <div class="loopback-segmented" role="group" aria-label="Loopback mode selector">
        <button
          type="button"
          class={`loopback-seg-btn${loopback.mode === "off" ? " active-off" : ""}`}
          aria-label="Loopback mode Off"
          aria-pressed={loopback.mode === "off"}
          onClick={() => onSelectMode("off")}
        >
          <IconMicOff size={12} />
          <span>Off</span>
        </button>
        <button
          type="button"
          class={`loopback-seg-btn${loopback.mode === "local" ? " active-local" : ""}`}
          aria-label="Loopback mode Local"
          aria-pressed={loopback.mode === "local"}
          onClick={() => onSelectMode("local")}
        >
          <span>Local</span>
        </button>
        <button
          type="button"
          class={`loopback-seg-btn${loopback.mode === "server" ? " active-server" : ""}`}
          disabled={serverDisabledReason !== null}
          title={serverDisabledReason ?? undefined}
          aria-label="Loopback mode Server"
          aria-pressed={loopback.mode === "server"}
          onClick={() => onSelectMode("server")}
        >
          <span>Server</span>
        </button>
      </div>

      {isActive && (
        <div class={`loopback-paused-row ${isServer ? "server" : "local"}`}>
          <span>Not transmitting — normal channel uplink paused</span>
          <button type="button" class="loopback-mini-stop" onClick={onStop}>
            Stop
          </button>
        </div>
      )}

      {serverDisabledReason && (
        <p class="loopback-disabled-reason">{serverDisabledReason}</p>
      )}

      <div class="loopback-meter-row">
        <div class="loopback-meter-track" aria-hidden="true">
          <div class="loopback-meter-fill" style={{ width: `${levelPct}%` }} />
        </div>
        <span class="loopback-mono-val">{levelPct}%</span>
      </div>

      <div class="loopback-volume-row">
        <span class={`loopback-vol-icon${isDeafened ? " muted" : ""}`}>
          {isDeafened ? <IconSpeakerOff size={13} /> : <IconSpeaker size={13} />}
        </span>
        <input
          type="range"
          min={0}
          max={1}
          step={0.01}
          value={gain}
          aria-label="Loopback Volume"
          aria-valuetext={`${gainPct} percent`}
          onInput={(e) => onGainChange(Number((e.currentTarget as HTMLInputElement).value))}
        />
        <span class="loopback-mono-val">{gainPct}%</span>
      </div>

      {isDeafened && (
        <p class="loopback-deafen-warning">
          Muted while deafened — loopback playback is silenced.
        </p>
      )}

      {loopback.error && (
        <p class="loopback-deafen-warning">{loopback.error}</p>
      )}

      <div class="loopback-warning-card">
        <strong>Use Headphones to Avoid Feedback</strong>
        <span>
          Loopback plays your microphone back immediately. Using open speakers can cause loud
          acoustic howling.
        </span>
      </div>

      {isServer && (
        <div class="loopback-telemetry-card">
          <div class="loopback-telemetry-header">
            <strong>SFU Round-Trip Telemetry</strong>
            {loopback.telemetry?.audio_profile && (
              <span class="loopback-profile-pill">{loopback.telemetry.audio_profile}</span>
            )}
          </div>
          <div class="loopback-telemetry-grid">
            <div class="loopback-metric-cell">
              <span>RTT</span>
              <strong>
                {loopback.telemetry?.rtt_ms !== null && loopback.telemetry?.rtt_ms !== undefined
                  ? `${loopback.telemetry.rtt_ms} ms`
                  : "—"}
              </strong>
            </div>
            <div class="loopback-metric-cell">
              <span>Jitter</span>
              <strong>
                {loopback.telemetry?.jitter_ms !== null &&
                loopback.telemetry?.jitter_ms !== undefined
                  ? `${loopback.telemetry.jitter_ms.toFixed(1)} ms`
                  : "—"}
              </strong>
            </div>
            <div class="loopback-metric-cell">
              <span>Loss</span>
              <strong>
                {loopback.telemetry?.packet_loss_pct !== null &&
                loopback.telemetry?.packet_loss_pct !== undefined
                  ? `${loopback.telemetry.packet_loss_pct.toFixed(1)}%`
                  : "—"}
              </strong>
            </div>
            <div class="loopback-metric-cell">
              <span>Codec</span>
              <strong>{loopback.telemetry?.audio_codec ?? "opus"}</strong>
            </div>
          </div>
        </div>
      )}
    </section>
  );
}
