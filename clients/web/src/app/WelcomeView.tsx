import { useEffect, useRef, useState } from "preact/hooks";
import {
  WEB_SESSION_MEMORY_NOTICE,
  classifyLatencyTone,
  formatServerUserCountAriaLabel,
  formatServerUserCountLabel,
  isServerCapacityFull,
  normalizePreconnectServerUrl,
  preferredDisplayLabel,
  preferredHandle,
} from "./state.ts";
import type { PreconnectAuthMode, ThemePreference, WebAppViewState } from "./state.ts";
import {
  IconLink,
  IconMoon,
  IconRefresh,
  IconServer,
  IconShieldCheck,
  IconSun,
  IconUsers,
} from "./Icons.tsx";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";

interface WelcomeViewProps {
  state: WebAppViewState;
  onServerUrlChange: (url: string) => void;
  onDisplayNameChange: (name: string) => void;
  onIdentityChange: (identity: string) => void;
  onAuthModeChange?: (mode: PreconnectAuthMode) => void;
  onKeepSignedInChange?: (enabled: boolean) => void;
  onCycleTheme: () => void;
  onRefreshStatus: () => void;
  onConnect: () => void;
  onConnectAccount?: (credentials: {
    username: string;
    password: string;
    displayName?: string;
    keepSignedIn: boolean;
  }) => void;
  onSignOutRestoredSession?: () => void;
}

function themeLabel(theme: ThemePreference): string {
  switch (theme) {
    case "light":
      return "Light";
    case "dark":
      return "Dark";
    default:
      return "Auto";
  }
}

export function WelcomeView({
  state,
  onServerUrlChange,
  onDisplayNameChange,
  onIdentityChange,
  onAuthModeChange,
  onKeepSignedInChange,
  onCycleTheme,
  onRefreshStatus,
  onConnect,
  onConnectAccount,
  onSignOutRestoredSession,
}: WelcomeViewProps) {
  const [accountUsername, setAccountUsername] = useState("");
  const [accountPassword, setAccountPassword] = useState("");
  const passwordInputRef = useRef<HTMLInputElement | null>(null);

  const authMode: PreconnectAuthMode = state.preconnectAuthMode;
  const restored = state.restoredAccountSummary;
  const hasRestoredSession = restored !== null;
  const restoredDisplayLabel = restored
    ? preferredDisplayLabel({
        displayName: restored.display_name,
        username: restored.username,
        userId: restored.user_id,
        isGuest: restored.is_guest,
      })
    : "";
  const restoredHandle = restored ? preferredHandle(restored.username) : null;

  const clearAccountPassword = () => {
    setAccountPassword("");
    if (passwordInputRef.current) {
      passwordInputRef.current.value = "";
    }
  };

  useEffect(() => {
    return () => {
      setAccountPassword("");
      if (passwordInputRef.current) {
        passwordInputRef.current.value = "";
      }
    };
  }, []);

  const normalizedUrl = normalizePreconnectServerUrl(state.serverUrl);
  const status =
    state.preconnectStatus && normalizedUrl && state.preconnectStatus.url === normalizedUrl
      ? state.preconnectStatus
      : null;
  const userCountLabel =
    status && !status.failed
      ? formatServerUserCountLabel(status.activeUsers, status.maxUsers)
      : null;
  const userCountAria =
    status && !status.failed
      ? formatServerUserCountAriaLabel(status.activeUsers, status.maxUsers)
      : null;
  const isFull =
    status && !status.failed ? isServerCapacityFull(status.activeUsers, status.maxUsers) : false;
  const rttTone = status && !status.failed ? classifyLatencyTone(status.rttMs) : "unknown";
  const hasStatusRtt = status?.rttMs !== null && status?.rttMs !== undefined;
  const showInitialChecking = Boolean(status?.probing && !status?.failed && !hasStatusRtt);
  const statusLayoutKey = status
    ? `${status.failed ? (status.rateLimited ? "rl" : "fail") : hasStatusRtt ? "rtt" : showInitialChecking ? "chk" : "idle"}:${userCountLabel ?? ""}`
    : "none";

  const sidebarRef = useRef<HTMLElement | null>(null);
  const { edges: sidebarEdges } = useScrollEdges(sidebarRef, {
    hasContent: true,
    deps: [
      state.inviteChannelId,
      state.serverError,
      statusLayoutKey,
      authMode,
      hasRestoredSession,
    ],
  });

  const handleModeSwitch = (nextMode: PreconnectAuthMode) => {
    if (nextMode === authMode || state.serverConnecting) return;
    clearAccountPassword();
    onAuthModeChange?.(nextMode);
  };

  const handleSubmit = (event: Event) => {
    event.preventDefault();
    const wantsNewAccountLogin =
      authMode === "account" &&
      (!hasRestoredSession || accountUsername.trim().length > 0 || accountPassword.length > 0);
    if (wantsNewAccountLogin) {
      const submittedUsername = accountUsername.trim();
      const submittedPassword = accountPassword;
      const submittedDisplayName = state.displayName.trim() || undefined;
      // Clear raw password input strictly before any async network I/O.
      clearAccountPassword();
      onConnectAccount?.({
        username: submittedUsername,
        password: submittedPassword,
        displayName: submittedDisplayName,
        keepSignedIn: state.keepSignedInThisSession,
      });
      return;
    }
    clearAccountPassword();
    onConnect();
  };

  const submitLabel = state.serverConnecting
    ? "Connecting..."
    : hasRestoredSession &&
        !(authMode === "account" && (accountUsername.trim().length > 0 || accountPassword.length > 0))
      ? `Continue as ${restoredDisplayLabel}`
      : authMode === "account"
        ? "Sign In & Connect"
        : "Connect to Server";

  return (
    <div class="app-shell">
      <header class="app-toolbar" data-glass-surface="static-chrome" data-glass-role="toolbar">
        <div class="toolbar-left">
          <span class="toolbar-title">Mumbo</span>
        </div>
        <div class="toolbar-right">
          <button
            type="button"
            class="btn-glass-pill"
            onClick={onCycleTheme}
            title="Switch appearance (System / Light / Dark)"
            aria-label={`Appearance: ${themeLabel(state.theme)}`}
          >
            {state.theme === "dark" ? <IconMoon /> : <IconSun />}
            <span>{themeLabel(state.theme)}</span>
          </button>
        </div>
      </header>
      <div class="split-body welcome-shell">
      <div class="scroll-edge-host welcome-sidebar-host">
        <aside ref={sidebarRef} class="welcome-sidebar">
        <div class="welcome-heading">
          <h1>Join a Server</h1>
          <p>Zero-install browser voice client for Mumbo</p>
        </div>

        <form class="welcome-card" onSubmit={handleSubmit}>
          {state.inviteChannelId && (
            <div class="invite-banner" role="status">
              <IconLink />
              <span>
                Invite target:{" "}
                <strong>{state.inviteChannelName || state.inviteChannelId}</strong>
              </span>
            </div>
          )}

          <div class="field-group">
            <label for="mumbo-server-url">Control Plane URL</label>
            <input
              id="mumbo-server-url"
              type="url"
              class="glass-input"
              value={state.serverUrl}
              onInput={(e) => onServerUrlChange((e.currentTarget as HTMLInputElement).value)}
              placeholder="http://127.0.0.1:8080"
              required
              autoComplete="url"
            />
          </div>

          <div class="welcome-status-row" aria-live="polite">
            <div class="welcome-status-pills">
              {userCountLabel !== null && (
                <span
                  class={`server-users-pill${isFull ? " server-users-full" : ""}`}
                  aria-label={userCountAria ?? undefined}
                >
                  <IconUsers size={11} />
                  <span>{userCountLabel}</span>
                </span>
              )}
              {status?.failed ? (
                <span
                  class={`rtt-dot ${status.rateLimited ? "warn tone-warn" : "bad tone-bad"}`}
                  title={
                    status.rateLimited
                      ? "Too many status requests; polling paused briefly."
                      : undefined
                  }
                >
                  {status.rateLimited ? "Rate limited" : "Offline"}
                </span>
              ) : hasStatusRtt ? (
                <span class={`rtt-dot ${rttTone}`}>{status.rttMs} ms</span>
              ) : showInitialChecking ? (
                <span class="welcome-status-text">Checking…</span>
              ) : null}
            </div>
            <button
              type="button"
              class={`btn-ghost welcome-refresh-btn${status?.probing ? " is-probing" : ""}`}
              onClick={onRefreshStatus}
              disabled={!normalizedUrl || state.serverConnecting}
              aria-label="Refresh server status"
              title="Refresh server status"
            >
              <IconRefresh size={13} />
            </button>
          </div>

          {hasRestoredSession && (
            <div class="welcome-restored-session" role="status">
              <div class="welcome-restored-identity">
                <IconShieldCheck size={14} />
                <div class="welcome-restored-copy">
                  <span class="welcome-restored-title">
                    Signed in as <strong>{restoredDisplayLabel}</strong>
                  </span>
                  {restoredHandle && restoredHandle !== restoredDisplayLabel && (
                    <span class="welcome-restored-handle">@{restoredHandle}</span>
                  )}
                </div>
              </div>
              <button
                type="button"
                class="btn-ghost welcome-signout-btn"
                disabled={state.serverConnecting}
                onClick={() => {
                  clearAccountPassword();
                  onSignOutRestoredSession?.();
                }}
              >
                Sign Out &amp; Clear Session
              </button>
            </div>
          )}

          <div
            class="prefs-segmented welcome-auth-mode"
            role="tablist"
            aria-label="Connection Mode"
          >
            <button
              type="button"
              role="tab"
              aria-selected={authMode === "guest"}
              disabled={state.serverConnecting}
              class={`prefs-seg-btn${authMode === "guest" ? " active" : ""}`}
              onClick={() => handleModeSwitch("guest")}
            >
              Guest
            </button>
            <button
              type="button"
              role="tab"
              aria-selected={authMode === "account"}
              disabled={state.serverConnecting}
              class={`prefs-seg-btn${authMode === "account" ? " active" : ""}`}
              onClick={() => handleModeSwitch("account")}
            >
              Account
            </button>
          </div>

          {authMode === "account" ? (
            <>
              <div class="field-group">
                <label for="mumbo-account-username">Username</label>
                <input
                  id="mumbo-account-username"
                  name="username"
                  type="text"
                  class="glass-input"
                  value={accountUsername}
                  onInput={(e) => setAccountUsername((e.currentTarget as HTMLInputElement).value)}
                  placeholder="alice"
                  maxLength={64}
                  autoComplete="username"
                  autoCapitalize="none"
                  spellcheck={false}
                  required={!hasRestoredSession}
                  disabled={state.serverConnecting}
                />
              </div>

              <div class="field-group">
                <label for="mumbo-account-password">Password</label>
                <input
                  id="mumbo-account-password"
                  ref={passwordInputRef}
                  name="password"
                  type="password"
                  class="glass-input"
                  value={accountPassword}
                  onInput={(e) => setAccountPassword((e.currentTarget as HTMLInputElement).value)}
                  placeholder="Password"
                  autoComplete="current-password"
                  required={!hasRestoredSession}
                  disabled={state.serverConnecting}
                />
              </div>

              <div class="field-group">
                <label for="mumbo-account-display-name">Display Name (optional)</label>
                <input
                  id="mumbo-account-display-name"
                  name="display_name"
                  type="text"
                  class="glass-input"
                  value={state.displayName}
                  onInput={(e) => onDisplayNameChange((e.currentTarget as HTMLInputElement).value)}
                  placeholder="Shown to other members"
                  maxLength={64}
                  autoComplete="nickname"
                  disabled={state.serverConnecting}
                />
              </div>
            </>
          ) : (
            <>
              <div class="field-group">
                <label for="mumbo-display-name">Display Name</label>
                <input
                  id="mumbo-display-name"
                  type="text"
                  class="glass-input"
                  value={state.displayName}
                  onInput={(e) => onDisplayNameChange((e.currentTarget as HTMLInputElement).value)}
                  placeholder="Web Guest"
                  maxLength={64}
                  autoComplete="nickname"
                  disabled={state.serverConnecting}
                />
              </div>

              <div class="field-group">
                <label for="mumbo-identity">Identity (optional)</label>
                <input
                  id="mumbo-identity"
                  type="text"
                  class="glass-input"
                  value={state.identity}
                  onInput={(e) => onIdentityChange((e.currentTarget as HTMLInputElement).value)}
                  placeholder="auto-generated from display name"
                  maxLength={64}
                  autoComplete="off"
                  disabled={state.serverConnecting}
                />
              </div>
            </>
          )}

          {(authMode === "account" || hasRestoredSession) && (
            <label class="welcome-keep-signed-in" for="mumbo-keep-signed-in">
              <input
                id="mumbo-keep-signed-in"
                type="checkbox"
                checked={state.keepSignedInThisSession}
                disabled={state.serverConnecting}
                onChange={(e) =>
                  onKeepSignedInChange?.((e.currentTarget as HTMLInputElement).checked)
                }
              />
              <span>Keep me signed in (this session)</span>
            </label>
          )}

          {state.serverError && (
            <div class="error-inline" role="alert">
              {state.serverError}
            </div>
          )}

          <button
            type="submit"
            class="btn-primary"
            disabled={state.serverConnecting}
          >
            {submitLabel}
          </button>

          <p class="welcome-hint">
            Microphone stays inactive until you explicitly join a voice channel.{" "}
            {hasRestoredSession && authMode === "guest"
              ? `Connecting will resume ${restoredDisplayLabel}; click Sign Out & Clear Session above to join as Guest. `
              : ""}
            {authMode === "account" || hasRestoredSession ? WEB_SESSION_MEMORY_NOTICE : ""}
          </p>
        </form>
        </aside>
        <ScrollEdgeOverlays edges={sidebarEdges} />
      </div>

      <main class="welcome-detail">
        <IconServer size={40} />
        <h2>No Server Connected</h2>
        <p>
          Enter a Mumbo control-plane URL or open a safe invite link to browse
          channels, inspect live presence, and join encrypted voice rooms.
        </p>
      </main>
      </div>
    </div>
  );
}
