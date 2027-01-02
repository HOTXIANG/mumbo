import { useEffect, useRef, useState } from "preact/hooks";
import {
  SUPPORTED_BITRATE_TIERS_BPS,
  clampBitrateBps,
  formatBitrateTierLabel,
} from "../livekit-transport.ts";
import type { DownlinkAudioMode } from "../index.ts";
import type { LoopbackMode } from "../loopback.ts";
import type { WebTransmitMode } from "../session.ts";
import type { UpdateChannel } from "../update-checker.ts";
import {
  formatRelativeUpdateCheckTime,
  getUpdateUiLabels,
} from "../update-checker.ts";
import type {
  LocalMicPreviewState,
  PreferencesTab,
  ThemePreference,
  WebAppViewState,
} from "./state.ts";
import {
  AUDIO_MIX_UI_COPY,
  SYSTEM_DEFAULT_DEVICE_ID,
  VAD_HOLD_MAX_MS,
  VAD_HOLD_MIN_MS,
  VOLUME_MAX,
  VOLUME_MIN,
  WEB_SESSION_MEMORY_NOTICE,
  audioDevicePickerSelection,
  detectPreferredLocale,
  formattedDbfs,
  getMentionLabels,
  isSignedInToAccount,
  preferredDisplayLabel,
  preferredHandle,
  resolveDownlinkAudioPickerState,
  systemDefaultDeviceLabel,
} from "./state.ts";
import { AudioMixDisabledLeadingIcon } from "./AudioMixUI.tsx";
import { AudioMeterBar } from "./AudioMeterBar.tsx";
import { LoopbackPanel } from "./LoopbackPanel.tsx";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";
import {
  buildRedactedDiagnosticBundle,
  downloadRedactedDiagnosticBundle,
  getDiagnosticUiLabels,
  serializeRedactedDiagnosticBundle,
} from "../diagnostics.ts";
import {
  IconAlert,
  IconClose,
  IconDownload,
  IconInfo,
  IconLock,
  IconMoon,
  IconRefresh,
  IconSettings,
  IconShieldCheck,
  IconSliders,
  IconSun,
  IconUser,
  IconWaveform,
} from "./Icons.tsx";

interface PreferencesModalProps {
  state: WebAppViewState;
  getLocalMicPreviewState?: () => LocalMicPreviewState;
  subscribeLocalMicPreview?: (listener: (preview: LocalMicPreviewState) => void) => () => void;
  subscribeServerRtt?: (listener: (rttMs: number | null) => void) => () => void;
  serverLoopbackDisabledReason: string | null;
  onSelectTab: (tab: PreferencesTab) => void;
  onThemeChange: (theme: ThemePreference) => void;
  onInputDeviceChange: (deviceId: string | null) => void;
  onOutputDeviceChange: (deviceId: string | null) => void;
  onInputGainChange: (gain: number) => void;
  onVadThresholdsChange: (lower: number, upper: number) => void;
  onVadSilenceHoldChange: (holdMs: number) => void;
  onTransmitModeChange: (mode: WebTransmitMode) => void;
  onOutputVolumeChange: (volume: number) => void;
  onAudioBitrateChange: (bitrateBps: number) => void;
  onHiResAudioChange: (enabled: boolean) => void;
  onAutoGainControlChange: (enabled: boolean) => void;
  onDownlinkAudioModeChange?: (mode: DownlinkAudioMode) => void;
  onNotifyChatMentionChange?: (enabled: boolean) => void;
  onLoopbackModeChange: (mode: LoopbackMode) => void;
  onLoopbackGainChange: (gain: number) => void;
  onLoopbackStop: () => void;
  onOpenMixer: () => void;
  onOpenAccountAuth?: () => void;
  onSignOutAccount?: () => void;
  onKeepSignedInChange?: (enabled: boolean) => void;
  onCheckForUpdates?: () => void;
  onUpdateChannelChange?: (channel: UpdateChannel) => void;
  onCustomManifestUrlApply?: (
    url: string,
  ) => { ok: true; url: string } | { ok: false; message: string };
  onAutoCheckForUpdatesChange?: (enabled: boolean) => void;
  onClearDismissedUpdate?: () => void;
  onReloadForUpdate?: (confirmedActiveCall: boolean) => void;
  onClose: () => void;
}

function previewStatusLabel(
  isMutedOrDeaf: boolean,
  preview: LocalMicPreviewState,
): string {
  if (isMutedOrDeaf && preview.active) {
    return "Muted · Local preview only";
  }
  if (isMutedOrDeaf) return "Muted";
  switch (preview.status) {
    case "active":
      return preview.gateOpen ? "Live input · Gate open" : "Live input";
    case "starting":
      return "Opening microphone…";
    case "denied":
      return "Permission denied";
    case "error":
      return "Mic unavailable";
    case "suspended":
      return "Active voice call";
    default:
      return "Standby";
  }
}

function LiveControlRttValue({
  initialRttMs,
  subscribeServerRtt,
}: {
  initialRttMs: number | null;
  subscribeServerRtt?: (listener: (rttMs: number | null) => void) => () => void;
}) {
  const [liveRttMs, setLiveRttMs] = useState<number | null>(initialRttMs);

  useEffect(() => {
    if (!subscribeServerRtt) {
      setLiveRttMs(initialRttMs);
      return;
    }
    return subscribeServerRtt(setLiveRttMs);
  }, [subscribeServerRtt, initialRttMs]);

  const displayedRttMs = subscribeServerRtt ? liveRttMs : initialRttMs;
  return (
    <span class="mono-val">
      {displayedRttMs !== null ? `${displayedRttMs} ms` : "—"}
    </span>
  );
}

export function PreferencesModal({
  state,
  getLocalMicPreviewState,
  subscribeLocalMicPreview,
  subscribeServerRtt,
  serverLoopbackDisabledReason,
  onSelectTab,
  onThemeChange,
  onInputDeviceChange,
  onOutputDeviceChange,
  onInputGainChange,
  onVadThresholdsChange,
  onVadSilenceHoldChange,
  onTransmitModeChange,
  onOutputVolumeChange,
  onAudioBitrateChange,
  onHiResAudioChange,
  onAutoGainControlChange,
  onDownlinkAudioModeChange,
  onNotifyChatMentionChange,
  onLoopbackModeChange,
  onLoopbackGainChange,
  onLoopbackStop,
  onOpenMixer,
  onOpenAccountAuth,
  onSignOutAccount,
  onKeepSignedInChange,
  onCheckForUpdates,
  onUpdateChannelChange,
  onCustomManifestUrlApply,
  onAutoCheckForUpdatesChange,
  onClearDismissedUpdate,
  onReloadForUpdate,
  onClose,
}: PreferencesModalProps) {
  const bodyRef = useRef<HTMLDivElement | null>(null);
  const { edges: bodyEdges } = useScrollEdges(bodyRef, {
    hasContent: true,
    deps: [state.preferencesTab],
  });

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        onClose();
      }
    };
    window.addEventListener("keydown", onKeyDown);
    return () => window.removeEventListener("keydown", onKeyDown);
  }, [onClose]);

  const [liveMicPreview, setLiveMicPreview] = useState<LocalMicPreviewState>(() =>
    getLocalMicPreviewState ? getLocalMicPreviewState() : state.localMicPreview,
  );
  const preview = subscribeLocalMicPreview ? liveMicPreview : state.localMicPreview;

  useEffect(() => {
    if (!subscribeLocalMicPreview) return;
    return subscribeLocalMicPreview(setLiveMicPreview);
  }, [subscribeLocalMicPreview]);

  const audio = state.audioPrefs;
  const inputGainPct = Math.round(audio.inputGain * 100);
  const outputVolPct = Math.round(audio.outputVolume * 100);
  const isMutedOrDeaf = state.isMuted || state.isDeafened;
  const showingMutedLocalPreview = isMutedOrDeaf && preview.active;
  const effectiveLevel = showingMutedLocalPreview
    ? preview.level
    : isMutedOrDeaf
      ? 0
      : preview.level;
  const levelPct = Math.round(effectiveLevel * 100);
  const levelDbfs = formattedDbfs(effectiveLevel, { showInfinityAtFloor: true });
  const lowerPct = Math.round(audio.vadLowerThreshold * 100);
  const lowerDbfs = formattedDbfs(audio.vadLowerThreshold);
  const upperPct = Math.round(audio.vadUpperThreshold * 100);
  const upperDbfs = formattedDbfs(audio.vadUpperThreshold);
  const inputPickerValue = audioDevicePickerSelection(audio.inputDeviceId, preview.inputDevices);
  const outputPickerValue = audioDevicePickerSelection(audio.outputDeviceId, preview.outputDevices);
  const inputDefaultLabel = systemDefaultDeviceLabel(preview.inputDevices);
  const outputDefaultLabel = systemDefaultDeviceLabel(preview.outputDevices);
  const bitrateTiers = Array.from(
    new Set([...SUPPORTED_BITRATE_TIERS_BPS, clampBitrateBps(audio.audioBitrateBps)]),
  ).sort((a, b) => a - b);
  const showPermissionBanner =
    preview.status === "denied" || preview.status === "error";
  const locale = detectPreferredLocale();
  const mentionLabels = getMentionLabels(locale);
  const updateLabels = getUpdateUiLabels(locale);
  const diagLabels = getDiagnosticUiLabels(locale);
  const update = state.update;
  const inVoice = state.connectionState.status === "connected";
  const downlinkPicker = resolveDownlinkAudioPickerState({
    preferredMode: audio.downlinkAudioMode,
    audioMix: state.audioMix,
    isE2EEChannel: state.e2eeEnabled,
    isConnectedToServer: state.serverConnected,
    serverSupportsAudioMix: Boolean(state.serverInfo?.capabilities?.server_audio_mix),
    isInVoiceChannel: inVoice,
  });
  const [customUrlDraft, setCustomUrlDraft] = useState(update.customManifestUrl);
  const [customUrlError, setCustomUrlError] = useState<string | null>(null);
  const [confirmingVoiceReload, setConfirmingVoiceReload] = useState(false);
  const [confirmingSignOut, setConfirmingSignOut] = useState(false);
  const [diagExportStatus, setDiagExportStatus] = useState<{
    tone: "ok" | "error";
    message: string;
  } | null>(null);
  const signedInAccount = isSignedInToAccount(state.accountSummary) ? state.accountSummary : null;

  useEffect(() => {
    setCustomUrlDraft(update.customManifestUrl);
    setCustomUrlError(null);
  }, [update.customManifestUrl]);

  useEffect(() => {
    if (!inVoice && confirmingVoiceReload) {
      setConfirmingVoiceReload(false);
    }
  }, [inVoice, confirmingVoiceReload]);

  const relativeLastChecked = formatRelativeUpdateCheckTime(update.lastCheckedAt, locale);
  const updateStatusText = (() => {
    switch (update.status) {
      case "checking":
        return updateLabels.statusChecking;
      case "up_to_date":
        return updateLabels.statusUpToDate;
      case "available":
        if (update.latestVersion) {
          return update.updateRequired
            ? updateLabels.statusRequired(update.latestVersion)
            : updateLabels.statusAvailable(update.latestVersion);
        }
        return updateLabels.statusUpToDate;
      case "error":
        return updateLabels.statusError;
      default:
        return updateLabels.statusIdle;
    }
  })();
  const updateStatusTone =
    update.status === "up_to_date"
      ? "tone-good"
      : update.status === "available"
        ? "tone-accent"
        : update.status === "error"
          ? "tone-error"
          : "tone-muted";
  const activeBadgeChannel = update.latestChannel ?? update.channel;
  const activeBadgeLabel =
    activeBadgeChannel === "preview"
      ? updateLabels.channelPreview
      : updateLabels.channelStable;

  const handleApplyCustomUrl = () => {
    if (!onCustomManifestUrlApply) return;
    const res = onCustomManifestUrlApply(customUrlDraft);
    if (!res.ok) {
      setCustomUrlError(res.message);
      return;
    }
    setCustomUrlDraft(res.url);
    setCustomUrlError(null);
  };

  const handleResetCustomUrl = () => {
    setCustomUrlDraft("");
    setCustomUrlError(null);
    onCustomManifestUrlApply?.("");
  };

  const handleAboutReloadClick = () => {
    if (inVoice) {
      setConfirmingVoiceReload(true);
      return;
    }
    onReloadForUpdate?.(false);
  };

  const handleDownloadDiagnostics = () => {
    const bundle = buildRedactedDiagnosticBundle({
      appVersion: update.currentVersion,
      safeModeActive: false,
      update,
      preferences: {
        theme: state.theme,
        transmitMode: state.transmitMode,
        notifyChatMention: state.notifyChatMention,
        autoCheckEnabled: update.autoCheckEnabled,
        updateChannel: update.channel,
        customManifestUrl: update.customManifestUrl,
      },
    });
    const ok = downloadRedactedDiagnosticBundle(serializeRedactedDiagnosticBundle(bundle));
    setDiagExportStatus({
      tone: ok ? "ok" : "error",
      message: ok ? diagLabels.downloadStartedStatus : diagLabels.downloadFailedStatus,
    });
  };

  return (
    <div
      class="modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-label="Preferences"
      onClick={onClose}
    >
      <div
        class="prefs-modal"
        data-glass-surface="static-chrome"
        data-glass-role="modal"
        onClick={(e) => e.stopPropagation()}
      >
        <header class="prefs-header">
          <div class="prefs-title">
            <IconSettings size={16} />
            <h2>Preferences</h2>
          </div>

          <div class="prefs-tabs" role="tablist" aria-label="Preference categories">
            <button
              type="button"
              role="tab"
              aria-selected={state.preferencesTab === "general"}
              class={`prefs-tab-btn${state.preferencesTab === "general" ? " active" : ""}`}
              onClick={() => onSelectTab("general")}
            >
              <IconSun size={13} />
              <span>General</span>
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={state.preferencesTab === "account"}
              class={`prefs-tab-btn${state.preferencesTab === "account" ? " active" : ""}`}
              onClick={() => onSelectTab("account")}
            >
              {signedInAccount ? <IconShieldCheck size={13} /> : <IconUser size={13} />}
              <span>Account</span>
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={state.preferencesTab === "audio"}
              class={`prefs-tab-btn${state.preferencesTab === "audio" ? " active" : ""}`}
              onClick={() => onSelectTab("audio")}
            >
              <IconSliders size={13} />
              <span>Audio</span>
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={state.preferencesTab === "about"}
              class={`prefs-tab-btn${state.preferencesTab === "about" ? " active" : ""}`}
              onClick={() => onSelectTab("about")}
            >
              <IconInfo size={13} />
              <span>{updateLabels.aboutTab}</span>
            </button>
          </div>

          <button
            type="button"
            class="btn-ghost"
            onClick={onClose}
            aria-label="Close preferences"
          >
            <IconClose size={14} />
          </button>
        </header>

        <div class="scroll-edge-host prefs-body-host">
          <div ref={bodyRef} class="prefs-body">
          {state.preferencesTab === "general" ? (
            <div class="prefs-section-stack" role="tabpanel" aria-label="General preferences">
              <section class="prefs-card">
                <h3 class="prefs-card-title">Appearance</h3>
                <div class="prefs-segmented" role="group" aria-label="Theme selection">
                  {(["system", "light", "dark"] as ThemePreference[]).map((mode) => (
                    <button
                      key={mode}
                      type="button"
                      class={`prefs-seg-btn${state.theme === mode ? " active" : ""}`}
                      aria-pressed={state.theme === mode}
                      onClick={() => onThemeChange(mode)}
                    >
                      {mode === "dark" ? <IconMoon size={12} /> : <IconSun size={12} />}
                      <span>
                        {mode === "system" ? "System" : mode === "light" ? "Light" : "Dark"}
                      </span>
                    </button>
                  ))}
                </div>
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">{mentionLabels.eventNotificationsTitle}</h3>
                <label class="prefs-toggle-row prefs-switch-row" for="prefs-notify-chat-mention">
                  <span>{mentionLabels.chatMentionToggle}</span>
                  <span class="apple-switch">
                    <input
                      id="prefs-notify-chat-mention"
                      type="checkbox"
                      role="switch"
                      checked={state.notifyChatMention}
                      aria-checked={state.notifyChatMention}
                      onChange={(e) =>
                        onNotifyChatMentionChange?.((e.currentTarget as HTMLInputElement).checked)
                      }
                    />
                    <span class="apple-switch-track" aria-hidden="true">
                      <span class="apple-switch-thumb" />
                    </span>
                  </span>
                </label>
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">Connection</h3>
                <div class="prefs-kv-row">
                  <span>Server</span>
                  <strong>{state.serverInfo?.name ?? "Disconnected"}</strong>
                </div>
                <div class="prefs-kv-row">
                  <span>Control Plane</span>
                  <span class="mono-val">{state.serverUrl}</span>
                </div>
                <div class="prefs-kv-row">
                  <span>Control RTT</span>
                  <LiveControlRttValue
                    initialRttMs={state.serverRttMs}
                    subscribeServerRtt={subscribeServerRtt}
                  />
                </div>
                {state.serverInfo?.version && (
                  <div class="prefs-kv-row">
                    <span>Server Version</span>
                    <span class="mono-val">{state.serverInfo.version}</span>
                  </div>
                )}
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">Security &amp; Encryption</h3>
                <div class="prefs-kv-row">
                  <span>Media Encryption</span>
                  <span class={state.e2eeEnabled ? "tone-good" : ""}>
                    {state.e2eeEnabled ? (
                      <>
                        <IconLock size={11} /> SFrame E2EE Active
                      </>
                    ) : (
                      "DTLS/SRTP Transport"
                    )}
                  </span>
                </div>
                <p class="prefs-caption">
                  All audio, VAD, transmit mode, and loopback settings are consolidated in the
                  Audio tab.
                </p>
              </section>
            </div>
          ) : state.preferencesTab === "account" ? (
            <div class="prefs-section-stack" role="tabpanel" aria-label="Account preferences">
              <section class="prefs-card">
                <h3 class="prefs-card-title">Server Account</h3>
                {signedInAccount ? (() => {
                  const accountDisplayLabel = preferredDisplayLabel({
                    displayName: signedInAccount.display_name,
                    username: signedInAccount.username,
                    userId: signedInAccount.user_id,
                    isGuest: false,
                  });
                  const accountHandle = preferredHandle(signedInAccount.username);
                  return (
                  <>
                    <div class="prefs-kv-row">
                      <span>Status</span>
                      <span class="account-badge-signed-in">
                        <IconShieldCheck size={12} /> Signed in
                      </span>
                    </div>
                    <div class="prefs-kv-row">
                      <span>Display Name</span>
                      <strong>{accountDisplayLabel}</strong>
                    </div>
                    {accountHandle && (
                      <div class="prefs-kv-row">
                        <span>Username</span>
                        <span class="mono-val">@{accountHandle}</span>
                      </div>
                    )}
                    <div class="prefs-kv-row">
                      <span>User ID</span>
                      <span class="mono-val">{signedInAccount.user_id}</span>
                    </div>
                    <div class="prefs-kv-row">
                      <span>Method</span>
                      <span class="mono-val">{signedInAccount.auth_method}</span>
                    </div>
                    <label class="prefs-toggle-row prefs-switch-row" for="prefs-keep-signed-in">
                      <span>Keep me signed in (this session)</span>
                      <span class="apple-switch">
                        <input
                          id="prefs-keep-signed-in"
                          type="checkbox"
                          role="switch"
                          checked={state.keepSignedInThisSession}
                          aria-checked={state.keepSignedInThisSession}
                          onChange={(e) =>
                            onKeepSignedInChange?.((e.currentTarget as HTMLInputElement).checked)
                          }
                        />
                        <span class="apple-switch-track" aria-hidden="true">
                          <span class="apple-switch-thumb" />
                        </span>
                      </span>
                    </label>
                    <p class="prefs-caption">{WEB_SESSION_MEMORY_NOTICE}</p>
                    {confirmingSignOut ? (
                      <div class="account-signout-confirm" role="alertdialog" aria-label="Confirm sign out">
                        <span>Sign out and clear this tab&apos;s session?</span>
                        <div class="account-signout-confirm-actions">
                          <button
                            type="button"
                            class="btn-ghost"
                            onClick={() => setConfirmingSignOut(false)}
                          >
                            Cancel
                          </button>
                          <button
                            type="button"
                            class="btn-danger"
                            onClick={() => {
                              setConfirmingSignOut(false);
                              onSignOutAccount?.();
                            }}
                          >
                            Sign Out
                          </button>
                        </div>
                      </div>
                    ) : (
                      <div>
                        <button
                          type="button"
                          class="btn-danger"
                          onClick={() => setConfirmingSignOut(true)}
                          aria-label="Sign Out"
                        >
                          Sign Out
                        </button>
                      </div>
                    )}
                  </>
                  );
                })() : (
                  <>
                    <div class="prefs-kv-row">
                      <span>Status</span>
                      <span class="account-badge-guest">
                        <IconUser size={12} /> Guest session
                      </span>
                    </div>
                    <p class="prefs-caption">{WEB_SESSION_MEMORY_NOTICE}</p>
                    {onOpenAccountAuth && (
                      <div>
                        <button
                          type="button"
                          class="btn-primary"
                          onClick={onOpenAccountAuth}
                          aria-label="Sign In / Create Account"
                        >
                          Sign In / Create Account
                        </button>
                      </div>
                    )}
                  </>
                )}
              </section>
            </div>
          ) : state.preferencesTab === "audio" ? (
            <div class="prefs-section-stack" role="tabpanel" aria-label="Audio preferences">
              {showPermissionBanner && (
                <div class="permission-banner" role="alert">
                  <IconAlert size={15} />
                  <span>
                    {preview.permissionError ??
                      "Microphone access is blocked. You can still adjust thresholds and mixer settings."}
                  </span>
                </div>
              )}

              <section class="prefs-card">
                <h3 class="prefs-card-title">Audio Devices</h3>
                <div class="prefs-form-row">
                  <label for="prefs-input-device">Input Device</label>
                  <select
                    id="prefs-input-device"
                    class="glass-input prefs-select"
                    value={inputPickerValue}
                    onChange={(e) => {
                      const val = (e.currentTarget as HTMLSelectElement).value;
                      onInputDeviceChange(val === SYSTEM_DEFAULT_DEVICE_ID ? null : val);
                    }}
                  >
                    <option value={SYSTEM_DEFAULT_DEVICE_ID}>{inputDefaultLabel}</option>
                    {preview.inputDevices.map((dev) => (
                      <option key={dev.deviceId} value={dev.deviceId}>
                        {dev.isDefault ? `${dev.label} (Default)` : dev.label}
                      </option>
                    ))}
                  </select>
                </div>

                <div class="prefs-form-row">
                  <label for="prefs-output-device">Output Device</label>
                  <select
                    id="prefs-output-device"
                    class="glass-input prefs-select"
                    value={outputPickerValue}
                    onChange={(e) => {
                      const val = (e.currentTarget as HTMLSelectElement).value;
                      onOutputDeviceChange(val === SYSTEM_DEFAULT_DEVICE_ID ? null : val);
                    }}
                  >
                    <option value={SYSTEM_DEFAULT_DEVICE_ID}>{outputDefaultLabel}</option>
                    {preview.outputDevices.map((dev) => (
                      <option key={dev.deviceId} value={dev.deviceId}>
                        {dev.isDefault ? `${dev.label} (Default)` : dev.label}
                      </option>
                    ))}
                  </select>
                </div>

                <div class="prefs-kv-row">
                  <span>Sample Rate</span>
                  <span class="mono-val">48 kHz (locked)</span>
                </div>
              </section>

              <section class="prefs-card">
                <div class="prefs-card-header-row">
                  <h3 class="prefs-card-title">Microphone Meter</h3>
                  <span class="prefs-meter-status">
                    {previewStatusLabel(isMutedOrDeaf, preview)} ·{" "}
                    <span class="mono-val">
                      {levelDbfs} ({levelPct}%)
                    </span>
                  </span>
                </div>

                <AudioMeterBar
                  level={effectiveLevel}
                  lowerThreshold={audio.vadLowerThreshold}
                  upperThreshold={audio.vadUpperThreshold}
                  heightPx={20}
                  muted={isMutedOrDeaf && !showingMutedLocalPreview}
                  gateOpen={preview.gateOpen}
                  label="Microphone live input level"
                />

                {showingMutedLocalPreview && (
                  <p class="prefs-caption prefs-muted-preview-note">
                    Local preview only — muted uplink (not transmitted to channel or played back).
                  </p>
                )}

                <div class="prefs-slider-block">
                  <div class="prefs-slider-header">
                    <label for="prefs-input-gain">Input Mic Gain</label>
                    <div class="prefs-slider-val-row">
                      <span class={`mono-val${inputGainPct === 100 ? " tone-accent" : ""}`}>
                        {inputGainPct}%
                      </span>
                      {inputGainPct !== 100 && (
                        <button
                          type="button"
                          class="prefs-reset-btn"
                          onClick={() => onInputGainChange(1.0)}
                        >
                          100%
                        </button>
                      )}
                    </div>
                  </div>
                  <input
                    id="prefs-input-gain"
                    type="range"
                    min={VOLUME_MIN}
                    max={VOLUME_MAX}
                    step={0.05}
                    value={audio.inputGain}
                    onInput={(e) =>
                      onInputGainChange(Number((e.currentTarget as HTMLInputElement).value))
                    }
                  />
                  {inputGainPct > 100 && (
                    <span class="prefs-caption">
                      Boost above 100% applies soft limiting to prevent digital clipping.
                    </span>
                  )}
                </div>

                <div class="prefs-slider-block">
                  <div class="prefs-slider-header">
                    <label for="prefs-vad-lower">Silence Below</label>
                    <span class="mono-val">
                      {lowerDbfs} ({lowerPct}%)
                    </span>
                  </div>
                  <input
                    id="prefs-vad-lower"
                    type="range"
                    min={0}
                    max={0.95}
                    step={0.01}
                    value={audio.vadLowerThreshold}
                    onInput={(e) =>
                      onVadThresholdsChange(
                        Number((e.currentTarget as HTMLInputElement).value),
                        audio.vadUpperThreshold,
                      )
                    }
                  />
                </div>

                <div class="prefs-slider-block">
                  <div class="prefs-slider-header">
                    <label for="prefs-vad-upper">Speech Above</label>
                    <span class="mono-val">
                      {upperDbfs} ({upperPct}%)
                    </span>
                  </div>
                  <input
                    id="prefs-vad-upper"
                    type="range"
                    min={0.02}
                    max={1}
                    step={0.01}
                    value={audio.vadUpperThreshold}
                    onInput={(e) =>
                      onVadThresholdsChange(
                        audio.vadLowerThreshold,
                        Number((e.currentTarget as HTMLInputElement).value),
                      )
                    }
                  />
                </div>

                <div class="prefs-slider-block">
                  <div class="prefs-slider-header">
                    <label for="prefs-vad-hold">Silence Hold</label>
                    <span class="mono-val">{audio.vadSilenceHoldMs} ms</span>
                  </div>
                  <input
                    id="prefs-vad-hold"
                    type="range"
                    min={VAD_HOLD_MIN_MS}
                    max={VAD_HOLD_MAX_MS}
                    step={10}
                    value={audio.vadSilenceHoldMs}
                    onInput={(e) =>
                      onVadSilenceHoldChange(Number((e.currentTarget as HTMLInputElement).value))
                    }
                  />
                </div>
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">Transmit Mode</h3>
                <div class="prefs-segmented" role="group" aria-label="Transmit mode">
                  <button
                    type="button"
                    class={`prefs-seg-btn${state.transmitMode === "vad" ? " active" : ""}`}
                    aria-pressed={state.transmitMode === "vad"}
                    onClick={() => onTransmitModeChange("vad")}
                  >
                    Voice Activity
                  </button>
                  <button
                    type="button"
                    class={`prefs-seg-btn${state.transmitMode === "ptt" ? " active" : ""}`}
                    aria-pressed={state.transmitMode === "ptt"}
                    onClick={() => onTransmitModeChange("ptt")}
                  >
                    Push to Talk
                  </button>
                </div>
                <p class="prefs-caption">
                  {state.transmitMode === "ptt"
                    ? "Hold Space or the floating PTT button to open the microphone gate."
                    : "Automatically opens transmission when input crosses the Speech Above threshold."}
                </p>
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">Audio Quality</h3>

                <div class="prefs-form-row">
                  <label for="prefs-audio-bitrate">Audio Bitrate</label>
                  <select
                    id="prefs-audio-bitrate"
                    class="glass-input prefs-select"
                    value={String(clampBitrateBps(audio.audioBitrateBps))}
                    onChange={(e) => {
                      const val = Number((e.currentTarget as HTMLSelectElement).value);
                      onAudioBitrateChange(val);
                    }}
                  >
                    {bitrateTiers.map((bps) => (
                      <option key={bps} value={String(bps)}>
                        {formatBitrateTierLabel(bps)}
                      </option>
                    ))}
                  </select>
                </div>

                <label class="prefs-toggle-row" for="prefs-hires-audio">
                  <span>Hi-Res Audio</span>
                  <input
                    id="prefs-hires-audio"
                    type="checkbox"
                    checked={audio.hiResAudioEnabled}
                    onChange={(e) =>
                      onHiResAudioChange((e.currentTarget as HTMLInputElement).checked)
                    }
                  />
                </label>
                <p class="prefs-caption">
                  48 kHz stereo with DTX disabled, RED + in-band FEC enabled, and voice
                  AEC/NS/AGC bypassed for music and studio feeds.
                </p>

                <label
                  class={`prefs-toggle-row${audio.hiResAudioEnabled ? " disabled" : ""}`}
                  for="prefs-post-vad-agc"
                >
                  <span>Auto Gain Control</span>
                  <input
                    id="prefs-post-vad-agc"
                    type="checkbox"
                    checked={audio.autoGainControlEnabled}
                    disabled={audio.hiResAudioEnabled}
                    onChange={(e) =>
                      onAutoGainControlChange((e.currentTarget as HTMLInputElement).checked)
                    }
                  />
                </label>
                <p class="prefs-caption">
                  {audio.hiResAudioEnabled
                    ? "Automatically bypassed in Hi-Res Audio mode to preserve dynamic range."
                    : "Applies speech-only gain leveling after the VAD gate. Pre-VAD capture AGC is always off so speech never pumps during silence."}
                </p>
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">Output</h3>
                <div class="prefs-slider-block">
                  <div class="prefs-slider-header">
                    <label for="prefs-output-volume">Output Volume</label>
                    <div class="prefs-slider-val-row">
                      <span class={`mono-val${outputVolPct === 100 ? " tone-accent" : ""}`}>
                        {outputVolPct}%
                      </span>
                      {outputVolPct !== 100 && (
                        <button
                          type="button"
                          class="prefs-reset-btn"
                          onClick={() => onOutputVolumeChange(1.0)}
                        >
                          Reset
                        </button>
                      )}
                    </div>
                  </div>
                  <input
                    id="prefs-output-volume"
                    type="range"
                    min={VOLUME_MIN}
                    max={VOLUME_MAX}
                    step={0.01}
                    value={audio.outputVolume}
                    onInput={(e) =>
                      onOutputVolumeChange(Number((e.currentTarget as HTMLInputElement).value))
                    }
                  />
                </div>
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">{AUDIO_MIX_UI_COPY.downlinkAudioTitle}</h3>
                <div class="prefs-form-block">
                  <span class="prefs-field-label">
                    {AUDIO_MIX_UI_COPY.downlinkAudioModeLabel}
                  </span>
                  <div
                    class="prefs-segmented"
                    role="group"
                    aria-label={AUDIO_MIX_UI_COPY.downlinkAudioModeLabel}
                  >
                    <button
                      type="button"
                      class={`prefs-seg-btn${downlinkPicker.displayMode === "mixed" ? " active" : ""}`}
                      aria-pressed={downlinkPicker.displayMode === "mixed"}
                      disabled={!downlinkPicker.isEnabled}
                      onClick={() => onDownlinkAudioModeChange?.("mixed")}
                    >
                      {AUDIO_MIX_UI_COPY.serverMixedOption}
                    </button>
                    <button
                      type="button"
                      class={`prefs-seg-btn${downlinkPicker.displayMode === "direct" ? " active" : ""}`}
                      aria-pressed={downlinkPicker.displayMode === "direct"}
                      disabled={!downlinkPicker.isEnabled}
                      onClick={() => onDownlinkAudioModeChange?.("direct")}
                    >
                      {AUDIO_MIX_UI_COPY.directPerUserOption}
                    </button>
                  </div>
                </div>

                {downlinkPicker.isModeSwitchInFlight && (
                  <div class="audio-mix-switching-row" role="status" aria-live="polite">
                    <span class="audio-mix-mini-spinner" aria-hidden="true" />
                    <span>{AUDIO_MIX_UI_COPY.switchingDownlinkModeLabel}</span>
                  </div>
                )}

                <div class="audio-mix-footnote-row">
                  {downlinkPicker.disabledReason && (
                    <AudioMixDisabledLeadingIcon
                      reason={downlinkPicker.disabledReason}
                      size={13}
                    />
                  )}
                  <p class="prefs-caption">{downlinkPicker.footnote}</p>
                </div>
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">Audio Loopback Test</h3>
                <LoopbackPanel
                  embedded
                  loopback={state.loopback}
                  isDeafened={state.isDeafened}
                  serverDisabledReason={serverLoopbackDisabledReason}
                  onSelectMode={onLoopbackModeChange}
                  onGainChange={onLoopbackGainChange}
                  onStop={onLoopbackStop}
                />
              </section>

              <section class="prefs-card">
                <div class="prefs-card-header-row">
                  <div>
                    <h3 class="prefs-card-title">Audio Rack</h3>
                    <p class="prefs-caption">
                      Open the standalone multi-track mixer page for IN, MON, M1, and M2 routing.
                    </p>
                  </div>
                  <button type="button" class="btn-glass-pill" onClick={onOpenMixer}>
                    <IconWaveform size={13} />
                    <span>Open Audio Plugin Mixer…</span>
                  </button>
                </div>
              </section>
            </div>
          ) : (
            <div class="prefs-section-stack" role="tabpanel" aria-label={updateLabels.aboutTab}>
              <section class="prefs-card">
                <h3 class="prefs-card-title">{updateLabels.aboutSectionTitle}</h3>
                <div class="prefs-kv-row">
                  <span>{updateLabels.clientName}</span>
                  <span class={`update-channel-badge ${update.channel}`}>
                    {update.channel === "preview"
                      ? updateLabels.channelPreview
                      : updateLabels.channelStable}
                  </span>
                </div>
                <div class="prefs-kv-row">
                  <span>{updateLabels.currentVersionLabel}</span>
                  <span class="mono-val">{update.currentVersion}</span>
                </div>
                <div class="prefs-kv-row">
                  <span>{updateLabels.licenseLabel}</span>
                  <span class="mono-val">Apache-2.0</span>
                </div>
                <div class="prefs-kv-row">
                  <span>{updateLabels.noticesLabel}</span>
                </div>
                <p class="prefs-caption">{updateLabels.noticesBody}</p>
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">{updateLabels.updatesSectionTitle}</h3>

                <div class="prefs-kv-row">
                  <span>{updateLabels.statusLabel}</span>
                  <span class="update-status-inline">
                    <span class={updateStatusTone}>{updateStatusText}</span>
                    {update.status === "available" && (
                      <span class={`update-channel-badge ${activeBadgeChannel}`}>
                        {activeBadgeLabel}
                      </span>
                    )}
                  </span>
                </div>
                {relativeLastChecked && (
                  <p class="prefs-caption update-last-checked">
                    {updateLabels.lastCheckedPrefix(relativeLastChecked)}
                  </p>
                )}
                {update.status === "error" && update.errorMessage && (
                  <p class="update-error-text" role="alert">
                    {update.errorMessage}
                  </p>
                )}

                <div class="update-action-row">
                  <button
                    type="button"
                    class="btn-primary-pill"
                    disabled={update.status === "checking"}
                    onClick={() => onCheckForUpdates?.()}
                  >
                    <IconRefresh size={13} />
                    <span>
                      {update.status === "checking"
                        ? updateLabels.checkingButton
                        : updateLabels.checkButton}
                    </span>
                  </button>
                  {update.status === "available" && update.latestVersion && (
                    <button
                      type="button"
                      class="btn-glass-pill"
                      onClick={handleAboutReloadClick}
                    >
                      <span>{updateLabels.reloadToUpdateButton}</span>
                    </button>
                  )}
                </div>

                {update.status === "available" && inVoice && !confirmingVoiceReload && (
                  <div class="update-deferral-banner" role="note">
                    <span class="update-deferral-text">{updateLabels.activeCallNotice}</span>
                  </div>
                )}

                {update.status === "available" && inVoice && confirmingVoiceReload && (
                  <div class="update-deferral-banner" role="alert">
                    <span class="update-deferral-text">
                      {updateLabels.activeCallDeferralBanner}
                    </span>
                    <div class="update-deferral-actions">
                      <button
                        type="button"
                        class="update-deferral-later-btn"
                        onClick={() => setConfirmingVoiceReload(false)}
                      >
                        {updateLabels.activeCallLater}
                      </button>
                      <button
                        type="button"
                        class="update-deferral-confirm-btn"
                        onClick={() => {
                          setConfirmingVoiceReload(false);
                          onReloadForUpdate?.(true);
                        }}
                      >
                        {updateLabels.activeCallReloadConfirm}
                      </button>
                    </div>
                  </div>
                )}

                {update.status === "available" && update.releaseNotesMarkdown && (
                  <div class="update-release-notes-wrap">
                    <span class="prefs-caption">{updateLabels.releaseNotesTitle}</span>
                    <pre class="update-release-notes">{update.releaseNotesMarkdown}</pre>
                  </div>
                )}

                <label class="prefs-toggle-row prefs-switch-row" for="prefs-auto-check-updates">
                  <span>{updateLabels.autoCheckLabel}</span>
                  <span class="apple-switch">
                    <input
                      id="prefs-auto-check-updates"
                      type="checkbox"
                      role="switch"
                      checked={update.autoCheckEnabled}
                      aria-checked={update.autoCheckEnabled}
                      onChange={(e) =>
                        onAutoCheckForUpdatesChange?.(
                          (e.currentTarget as HTMLInputElement).checked,
                        )
                      }
                    />
                    <span class="apple-switch-track" aria-hidden="true">
                      <span class="apple-switch-thumb" />
                    </span>
                  </span>
                </label>

                <div class="prefs-form-block">
                  <span class="prefs-field-label">{updateLabels.channelLabel}</span>
                  <div
                    class="prefs-segmented"
                    role="group"
                    aria-label={updateLabels.channelLabel}
                  >
                    {(["stable", "preview"] as UpdateChannel[]).map((ch) => (
                      <button
                        key={ch}
                        type="button"
                        class={`prefs-seg-btn${update.channel === ch ? " active" : ""}`}
                        aria-pressed={update.channel === ch}
                        onClick={() => onUpdateChannelChange?.(ch)}
                      >
                        <span>
                          {ch === "stable"
                            ? updateLabels.channelStable
                            : updateLabels.channelPreview}
                        </span>
                      </button>
                    ))}
                  </div>
                </div>

                <div class="prefs-form-block">
                  <label class="prefs-field-label" for="prefs-custom-manifest-url">
                    {updateLabels.customUrlLabel}
                  </label>
                  <div class="update-url-row">
                    <input
                      id="prefs-custom-manifest-url"
                      type="text"
                      class="glass-input update-url-input"
                      spellcheck={false}
                      autoComplete="off"
                      placeholder={updateLabels.customUrlPlaceholder}
                      value={customUrlDraft}
                      onInput={(e) => {
                        setCustomUrlDraft((e.currentTarget as HTMLInputElement).value);
                        if (customUrlError) setCustomUrlError(null);
                      }}
                    />
                    <button
                      type="button"
                      class="btn-glass-pill"
                      onClick={handleApplyCustomUrl}
                    >
                      {updateLabels.applyButton}
                    </button>
                    {(update.customManifestUrl.length > 0 || customUrlDraft.length > 0) && (
                      <button
                        type="button"
                        class="prefs-reset-btn"
                        onClick={handleResetCustomUrl}
                      >
                        {updateLabels.resetButton}
                      </button>
                    )}
                  </div>
                  <p class="prefs-caption">{updateLabels.customUrlHint}</p>
                  {customUrlError && (
                    <p class="update-error-text" role="alert">
                      {customUrlError}
                    </p>
                  )}
                </div>

                {update.status === "available" && update.updateRequired && (
                  <div class="update-mandatory-banner" role="alert">
                    <span class="update-mandatory-banner-title">
                      {diagLabels.mandatoryBannerTitle}
                    </span>
                    <span class="update-mandatory-note">
                      {update.minSupportedVersion
                        ? `${diagLabels.minSupportedVersionLabel}: ${update.minSupportedVersion} · ${diagLabels.mandatoryCannotSkip}`
                        : diagLabels.mandatoryCannotSkip}
                    </span>
                  </div>
                )}

                {update.dismissedVersion && (
                  <div class="prefs-kv-row">
                    <span>
                      {updateLabels.dismissedVersionLabel}:{" "}
                      <span class="mono-val">{update.dismissedVersion}</span>
                    </span>
                    <button
                      type="button"
                      class="prefs-reset-btn"
                      onClick={() => onClearDismissedUpdate?.()}
                    >
                      {updateLabels.clearButton}
                    </button>
                  </div>
                )}
              </section>

              <section class="prefs-card">
                <h3 class="prefs-card-title">{diagLabels.diagnosticsSectionTitle}</h3>
                <p class="prefs-caption">{diagLabels.diagnosticsDescription}</p>
                <div class="update-action-row">
                  <button
                    type="button"
                    class="btn-glass-pill"
                    onClick={handleDownloadDiagnostics}
                  >
                    <IconDownload size={13} />
                    <span>{diagLabels.downloadDiagnosticsButton}</span>
                  </button>
                </div>
                {diagExportStatus && (
                  <p
                    class={`prefs-caption${diagExportStatus.tone === "error" ? " tone-error" : " tone-good"}`}
                    role={diagExportStatus.tone === "error" ? "alert" : "status"}
                  >
                    {diagExportStatus.message}
                  </p>
                )}
              </section>
            </div>
          )}
          </div>
          <ScrollEdgeOverlays edges={bodyEdges} />
        </div>
      </div>
    </div>
  );
}
