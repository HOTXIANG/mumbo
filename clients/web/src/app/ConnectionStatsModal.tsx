import {
  AUDIO_MIX_UI_COPY,
  formatDownlinkAudioStats,
  formatQoSRows,
} from "./state.ts";
import type { WebAppViewState } from "./state.ts";
import { IconClose, IconCopy, IconLock } from "./Icons.tsx";

interface ConnectionStatsModalProps {
  state: WebAppViewState;
  inviteUrl: string | null;
  onRefreshQoS: () => void;
  onCopyInvite: () => void;
  onClose: () => void;
}

export function ConnectionStatsModal({
  state,
  inviteUrl,
  onRefreshQoS,
  onCopyInvite,
  onClose,
}: ConnectionStatsModalProps) {
  const rows = formatQoSRows(state.qos);
  const downlinkStats = formatDownlinkAudioStats(state.audioMix);

  return (
    <div class="modal-backdrop" role="dialog" aria-modal="true" aria-label="Connection Statistics" onClick={onClose}>
      <div class="glass-modal" onClick={(e) => e.stopPropagation()}>
        <div class="modal-header">
          <h3>Connection Stats</h3>
          <button type="button" class="btn-ghost" onClick={onClose} aria-label="Close">
            <IconClose />
          </button>
        </div>

        <div class="qos-grid">
          <div
            class="qos-cell qos-cell-wide"
            aria-label={
              downlinkStats.reasonLabel
                ? `${AUDIO_MIX_UI_COPY.downlinkAudioTitle}: ${downlinkStats.primary}, ${downlinkStats.reasonLabel}`
                : `${AUDIO_MIX_UI_COPY.downlinkAudioTitle}: ${downlinkStats.primary}`
            }
          >
            <span class="qos-label">{AUDIO_MIX_UI_COPY.downlinkAudioTitle}</span>
            <div class="qos-downlink-values">
              <span class="qos-value mono-val">{downlinkStats.primary}</span>
              {downlinkStats.reasonLabel && (
                <span
                  class={`qos-downlink-reason${
                    downlinkStats.reasonTone === "orange" ? " tone-warn" : ""
                  }`}
                >
                  {downlinkStats.reasonLabel}
                </span>
              )}
            </div>
          </div>
          {rows.map((row) => (
            <div key={row.label} class="qos-cell">
              <span class="qos-label">{row.label}</span>
              <span
                class={`qos-value${
                  row.tone === "good"
                    ? " tone-good"
                    : row.tone === "warn"
                      ? " tone-warn"
                      : row.tone === "bad"
                        ? " tone-bad"
                        : ""
                }`}
              >
                {row.value}
              </span>
            </div>
          ))}
        </div>

        <div class="channels-footer" style={{ borderRadius: "12px", border: "1px solid var(--border-subtle)" }}>
          <span>
            {state.e2eeEnabled ? (
              <span class="tone-good">
                <IconLock /> SFrame E2EE Active
              </span>
            ) : (
              "Transport Encryption: DTLS/SRTP"
            )}
          </span>
          <span>{state.isRecording ? "Recording" : "Not Recording"}</span>
        </div>

        {inviteUrl && (
          <div class="field-group">
            <label for="mumbo-invite-link">Safe Invite Link (token-free)</label>
            <div class="invite-box">
              <input
                id="mumbo-invite-link"
                type="text"
                class="glass-input"
                value={inviteUrl}
                readOnly
                onFocus={(e) => (e.currentTarget as HTMLInputElement).select()}
              />
              <button type="button" class="btn-glass-pill" onClick={onCopyInvite}>
                <IconCopy />
                <span>Copy</span>
              </button>
            </div>
          </div>
        )}

        <div style={{ display: "flex", justifyContent: "flex-end", gap: "8px" }}>
          <button
            type="button"
            class="btn-glass-pill"
            disabled={state.connectionState.status !== "connected"}
            onClick={onRefreshQoS}
          >
            Refresh Stats
          </button>
          <button type="button" class="btn-primary" onClick={onClose}>
            Done
          </button>
        </div>
      </div>
    </div>
  );
}
