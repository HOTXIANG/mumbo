import type { PresenceParticipant } from "../index.ts";
import type { ParticipantAudioPreference } from "./state.ts";
import { VOLUME_MAX, VOLUME_MIN, snapVolumeGain } from "./state.ts";
import { IconClose } from "./Icons.tsx";

interface ParticipantAudioModalProps {
  participant: PresenceParticipant;
  preference: ParticipantAudioPreference;
  canMove?: boolean;
  onMoveToChannel?: () => void;
  onChange: (partial: { gain?: number; muted?: boolean }) => void;
  onReset: () => void;
  onClose: () => void;
}

export function ParticipantAudioModal({
  participant,
  preference,
  canMove = false,
  onMoveToChannel,
  onChange,
  onReset,
  onClose,
}: ParticipantAudioModalProps) {
  const pct = Math.round(preference.gain * 100);

  return (
    <div class="modal-backdrop" role="dialog" aria-modal="true" aria-label="User Audio Settings" onClick={onClose}>
      <div class="glass-modal" onClick={(e) => e.stopPropagation()}>
        <div class="modal-header">
          <h3>{participant.display_name || participant.identity}</h3>
          <button type="button" class="btn-ghost" onClick={onClose} aria-label="Close">
            <IconClose />
          </button>
        </div>

        <div class="field-group">
          <label for="mumbo-user-gain">
            Local Volume ({pct}%{pct === 100 ? " · default" : ""})
          </label>
          <div class="slider-row">
            <input
              id="mumbo-user-gain"
              class="volume-slider-tickless"
              type="range"
              min={VOLUME_MIN}
              max={VOLUME_MAX}
              step={0.01}
              value={preference.gain}
              onInput={(e) => {
                const val = Number((e.currentTarget as HTMLInputElement).value);
                const rounded = Math.round(val * 100) / 100;
                onChange({ gain: snapVolumeGain(rounded) });
              }}
            />
          </div>
          <span class="welcome-hint" style={{ textAlign: "left" }}>
            Snaps magnetically to 100% within ±2.5%. Range: 0%–200%.
          </span>
        </div>

        <label style={{ display: "flex", alignItems: "center", gap: "8px", cursor: "pointer" }}>
          <input
            type="checkbox"
            checked={preference.muted}
            onChange={(e) => onChange({ muted: (e.currentTarget as HTMLInputElement).checked })}
          />
          <span>Mute locally for me</span>
        </label>

        {canMove && onMoveToChannel && (
          <button
            type="button"
            class="btn-glass-pill"
            aria-label={`Move ${participant.display_name || participant.identity} to channel`}
            onClick={() => {
              onClose();
              onMoveToChannel();
            }}
          >
            Move to Channel…
          </button>
        )}

        <div style={{ display: "flex", justifyContent: "space-between", gap: "8px" }}>
          <button type="button" class="btn-glass-pill" onClick={onReset}>
            Reset Default
          </button>
          <button type="button" class="btn-primary" onClick={onClose}>
            Done
          </button>
        </div>
      </div>
    </div>
  );
}
