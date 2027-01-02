import {
  AUDIO_MIX_UI_COPY,
} from "./state.ts";
import type {
  DownlinkAudioPickerDisabledReason,
  PerUserAudioMixControlState,
} from "./state.ts";
import {
  IconAlert,
  IconLock,
  IconSliders,
  IconWaveform,
} from "./Icons.tsx";

export interface AudioMixRouteBadgeProps {
  kind: "server_mix" | "split_track";
  isPending?: boolean;
  isOnAccentBackground?: boolean;
}

/**
 * Tier-3 scroll-safe downlink audio route badge replicating Apple's `MumboAudioMixRouteBadge`
 * (`docs/ui-reference/server-mixed-audio-splitout/README.md` §2.1).
 * Strictly uses flat CSS alpha fills + 0.75px hairline borders — zero per-row blur shaders.
 */
export function AudioMixRouteBadge({
  kind,
  isPending = false,
  isOnAccentBackground = false,
}: AudioMixRouteBadgeProps) {
  const isSplit = kind === "split_track";
  const label = isSplit
    ? AUDIO_MIX_UI_COPY.splitTrackBadge
    : AUDIO_MIX_UI_COPY.serverMixBadge;
  const ariaValue = isSplit ? "Split track, local effects" : "Server mix";
  const variantClass = isOnAccentBackground
    ? "on-accent"
    : isSplit
      ? "accent"
      : "neutral";

  return (
    <span
      class={`audio-mix-badge ${variantClass}`}
      data-mix-kind={kind}
      aria-label={`${AUDIO_MIX_UI_COPY.downlinkAudioTitle}: ${ariaValue}`}
    >
      <span key={`${kind}-${isPending ? "pending" : "idle"}`} class="audio-mix-badge-content">
        {isPending ? (
          <span
            class={`audio-mix-mini-spinner${isOnAccentBackground ? " on-accent" : ""}`}
            aria-hidden="true"
          />
        ) : isSplit ? (
          <IconSliders size={11} />
        ) : (
          <IconWaveform size={11} />
        )}
        <span>{label}</span>
      </span>
    </span>
  );
}

export function AudioMixDisabledLeadingIcon({
  reason,
  size = 12,
}: {
  reason: DownlinkAudioPickerDisabledReason;
  size?: number;
}) {
  if (reason === "e2ee") {
    return (
      <span class="audio-mix-reason-icon secondary" aria-hidden="true">
        <IconLock size={size} />
      </span>
    );
  }
  return (
    <span class="audio-mix-reason-icon orange" aria-hidden="true">
      <IconAlert size={size} />
    </span>
  );
}

export interface PerUserAudioMixSectionProps {
  control: PerUserAudioMixControlState;
  onSetManualSplit: (split: boolean) => void;
  onSwitchToServerMixed: () => void;
}

/**
 * Per-user downlink audio routing control section replicating Apple's
 * `MumboPerUserAudioMixSection` (`docs/ui-reference/server-mixed-audio-splitout/README.md` §3.2).
 */
export function PerUserAudioMixSection({
  control,
  onSetManualSplit,
  onSwitchToServerMixed,
}: PerUserAudioMixSectionProps) {
  return (
    <div class="audio-mix-section">
      <div class="audio-mix-section-header">
        <span class="audio-mix-section-title">{AUDIO_MIX_UI_COPY.downlinkAudioTitle}</span>
        <AudioMixRouteBadge
          kind={control.badgeKind}
          isPending={control.isPending}
        />
      </div>

      {control.interactionMode === "active_mixed" && (
        <>
          <button
            type="button"
            class="btn-glass-pill audio-mix-full-btn"
            disabled={!control.canToggleSplit}
            title={control.footnote ?? undefined}
            onClick={() => onSetManualSplit(!control.isSplitActive)}
          >
            {control.isSplitActive ? <IconWaveform size={13} /> : <IconSliders size={13} />}
            <span>{control.toggleLabel}</span>
          </button>

          {control.showAutoSplitFxCaption && (
            <p class="audio-mix-footnote-text">
              {AUDIO_MIX_UI_COPY.autoSplitFxCaption}
            </p>
          )}

          {control.footnote && (
            <p class="audio-mix-footnote-text">{control.footnote}</p>
          )}

          {control.scopedError && (
            <div class="audio-mix-scoped-error" role="alert">
              <IconAlert size={12} />
              <span>{control.scopedError}</span>
            </div>
          )}
        </>
      )}

      {control.interactionMode === "direct_client_override" && (
        <>
          <div
            class="prefs-segmented audio-mix-segmented"
            role="group"
            aria-label={AUDIO_MIX_UI_COPY.perUserRoutingLabel}
          >
            <button
              type="button"
              class={`prefs-seg-btn${!control.isManualSplit ? " active" : ""}`}
              aria-pressed={!control.isManualSplit}
              onClick={() => onSetManualSplit(false)}
            >
              {AUDIO_MIX_UI_COPY.serverMixBadge}
            </button>
            <button
              type="button"
              class={`prefs-seg-btn${control.isManualSplit ? " active" : ""}`}
              aria-pressed={control.isManualSplit}
              onClick={() => onSetManualSplit(true)}
            >
              {AUDIO_MIX_UI_COPY.independentTrackOption}
            </button>
          </div>

          {control.footnote && (
            <p class="audio-mix-footnote-text">{control.footnote}</p>
          )}

          {control.showSwitchToServerMixedAction && (
            <button
              type="button"
              class="btn-primary audio-mix-full-btn"
              disabled={control.isPending}
              onClick={onSwitchToServerMixed}
            >
              <IconWaveform size={13} />
              <span>{AUDIO_MIX_UI_COPY.switchToServerMixedAction}</span>
            </button>
          )}
        </>
      )}

      {control.interactionMode === "disabled" && (
        <>
          <button
            type="button"
            class="btn-glass-pill audio-mix-full-btn"
            disabled
            title={control.footnote ?? undefined}
          >
            <IconSliders size={13} />
            <span>{AUDIO_MIX_UI_COPY.splitTrackAction}</span>
          </button>

          {control.disabledReason && control.footnote && (
            <div class="audio-mix-footnote-row">
              <AudioMixDisabledLeadingIcon reason={control.disabledReason} size={12} />
              <p class="audio-mix-footnote-text">{control.footnote}</p>
            </div>
          )}
        </>
      )}

      <span class="sr-only" aria-live="polite">
        {control.badgeLabel}
      </span>
    </div>
  );
}
