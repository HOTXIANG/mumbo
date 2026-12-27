import { useEffect, useState } from "preact/hooks";
import type { WebUpdateCheckState } from "../update-checker.ts";
import { getUpdateUiLabels, shouldShowUpdatePrompt } from "../update-checker.ts";
import { detectPreferredLocale } from "./state.ts";
import { IconAlert, IconClose, IconRefresh } from "./Icons.tsx";

export interface UpdatePromptPillProps {
  update: WebUpdateCheckState;
  inVoice: boolean;
  onReload: (confirmedActiveCall: boolean) => void;
  onDismiss: (version: string) => void;
}

/**
 * Non-intrusive static floating Liquid Glass pill notifying the user when a newer
 * Web bundle is available. Never triggers automatic page reloads; when `inVoice` is
 * true, clicking Reload opens an inline confirmation step before leaving the call.
 */
export function UpdatePromptPill({
  update,
  inVoice,
  onReload,
  onDismiss,
}: UpdatePromptPillProps) {
  const [confirmingVoiceLeave, setConfirmingVoiceLeave] = useState(false);

  useEffect(() => {
    if (!inVoice && confirmingVoiceLeave) {
      setConfirmingVoiceLeave(false);
    }
  }, [inVoice, confirmingVoiceLeave]);

  useEffect(() => {
    if (!confirmingVoiceLeave) return;
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        setConfirmingVoiceLeave(false);
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [confirmingVoiceLeave]);

  if (!shouldShowUpdatePrompt(update) || !update.latestVersion) {
    return null;
  }

  const targetVersion = update.latestVersion;
  const labels = getUpdateUiLabels(detectPreferredLocale());
  const channel = update.latestChannel ?? update.channel;
  const channelLabel = channel === "preview" ? labels.channelPreview : labels.channelStable;

  const handleReloadClick = () => {
    if (inVoice) {
      setConfirmingVoiceLeave(true);
      return;
    }
    onReload(false);
  };

  const handleConfirmVoiceReload = () => {
    setConfirmingVoiceLeave(false);
    onReload(true);
  };

  const handleDismiss = () => {
    setConfirmingVoiceLeave(false);
    onDismiss(targetVersion);
  };

  return (
    <div class="update-prompt-anchor" role="region" aria-label={labels.updatesSectionTitle}>
      <div
        class={`update-prompt-pill${confirmingVoiceLeave ? " confirming" : ""}`}
        role="status"
        aria-live="polite"
        data-glass-surface="static-chrome"
        data-glass-role="popover"
      >
        <div class="update-prompt-main">
          <span class="update-prompt-icon" aria-hidden="true">
            {confirmingVoiceLeave ? <IconAlert size={15} /> : <IconRefresh size={14} />}
          </span>

          <div class="update-prompt-copy">
            <div class="update-prompt-title-row">
              <strong>
                {update.updateRequired ? labels.promptRequiredVersion : labels.promptNewVersion}
              </strong>
              <span class={`update-channel-badge ${channel}`}>{channelLabel}</span>
            </div>
            <span class="update-prompt-delta mono-val">
              {update.currentVersion} → {targetVersion}
            </span>
          </div>

          <div class="update-prompt-actions">
            {!confirmingVoiceLeave && (
              <button
                type="button"
                class="update-prompt-reload-btn"
                onClick={handleReloadClick}
              >
                {labels.promptReload}
              </button>
            )}
            <button
              type="button"
              class="btn-ghost update-prompt-dismiss-btn"
              onClick={handleDismiss}
              aria-label={labels.promptDismissAria}
              title={labels.promptDismiss}
            >
              <IconClose size={13} />
            </button>
          </div>
        </div>

        {confirmingVoiceLeave && (
          <div class="update-deferral-banner" role="alert">
            <span class="update-deferral-text">{labels.activeCallDeferralBanner}</span>
            <div class="update-deferral-actions">
              <button
                type="button"
                class="update-deferral-later-btn"
                onClick={() => setConfirmingVoiceLeave(false)}
              >
                {labels.activeCallLater}
              </button>
              <button
                type="button"
                class="update-deferral-confirm-btn"
                onClick={handleConfirmVoiceReload}
              >
                {labels.activeCallReloadConfirm}
              </button>
            </div>
          </div>
        )}
      </div>
    </div>
  );
}
