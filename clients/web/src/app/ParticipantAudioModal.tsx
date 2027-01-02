import type { DownlinkAudioMode, PresenceParticipant } from "../index.ts";
import type { DownlinkAudioMixState, ParticipantAudioPreference } from "./state.ts";
import {
  SERVER_MIX_VOLUME_MAX,
  VOLUME_MIN,
  resolvePerUserAudioMixControlState,
  snapVolumeGain,
} from "./state.ts";
import { PerUserAudioMixSection } from "./AudioMixUI.tsx";
import { IconClose } from "./Icons.tsx";

interface ParticipantAudioModalProps {
  participant: PresenceParticipant;
  preference: ParticipantAudioPreference;
  audioMix: DownlinkAudioMixState;
  preferredDownlinkMode: DownlinkAudioMode;
  isE2EEChannel: boolean;
  isConnectedToServer: boolean;
  serverSupportsAudioMix: boolean;
  isInVoiceChannel: boolean;
  canMove?: boolean;
  onMoveToChannel?: () => void;
  onChange: (partial: { gain?: number; muted?: boolean; split?: boolean }) => void;
  onSwitchToServerMixed: () => void;
  onReset: () => void;
  onClose: () => void;
}

export function ParticipantAudioModal({
  participant,
  preference,
  audioMix,
  preferredDownlinkMode,
  isE2EEChannel,
  isConnectedToServer,
  serverSupportsAudioMix,
  isInVoiceChannel,
  canMove = false,
  onMoveToChannel,
  onChange,
  onSwitchToServerMixed,
  onReset,
  onClose,
}: ParticipantAudioModalProps) {
  const pct = Math.round(preference.gain * 100);
  const control = resolvePerUserAudioMixControlState({
    participantIdentity: participant.identity,
    preference,
    audioMix,
    preferredMode: preferredDownlinkMode,
    isE2EEChannel,
    isConnectedToServer,
    serverSupportsAudioMix,
    isInVoiceChannel,
  });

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
            Local Volume (
            <span class={`mono-val${pct > 100 ? " tone-warn" : ""}`}>{pct}%</span>
            {pct === 100 ? " · default" : ""})
          </label>
          <div class="slider-row">
            <input
              id="mumbo-user-gain"
              class="volume-slider-tickless"
              type="range"
              min={VOLUME_MIN}
              max={SERVER_MIX_VOLUME_MAX}
              step={0.01}
              value={preference.gain}
              onInput={(e) => {
                const val = Number((e.currentTarget as HTMLInputElement).value);
                const rounded = Math.round(val * 100) / 100;
                onChange({ gain: snapVolumeGain(rounded, SERVER_MIX_VOLUME_MAX) });
              }}
            />
          </div>
          <span class="welcome-hint" style={{ textAlign: "left" }}>
            Snaps magnetically to 100% within ±2.5%. Range: 0%–300%.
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

        <hr class="audio-mix-divider" />

        <PerUserAudioMixSection
          control={control}
          onSetManualSplit={(split) => onChange({ split })}
          onSwitchToServerMixed={onSwitchToServerMixed}
        />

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
