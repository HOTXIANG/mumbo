import { useRef } from "preact/hooks";
import logoDarkGlass from "../assets/logo-dark-glass.png";
import logoPurpleGlass from "../assets/logo-purple-glass.png";
import type { ThemePreference, WebAppViewState } from "./state.ts";
import { IconLink, IconMoon, IconServer, IconSun } from "./Icons.tsx";
import { ScrollEdgeOverlays, useScrollEdges } from "./useScrollEdges.tsx";

interface WelcomeViewProps {
  state: WebAppViewState;
  onServerUrlChange: (url: string) => void;
  onDisplayNameChange: (name: string) => void;
  onIdentityChange: (identity: string) => void;
  onCycleTheme: () => void;
  onConnect: () => void;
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
  onCycleTheme,
  onConnect,
}: WelcomeViewProps) {
  const sidebarRef = useRef<HTMLElement | null>(null);
  const { edges: sidebarEdges } = useScrollEdges(sidebarRef, {
    hasContent: true,
    deps: [state.inviteChannelId, state.serverError],
  });

  const handleSubmit = (event: Event) => {
    event.preventDefault();
    onConnect();
  };

  return (
    <div class="welcome-shell">
      <div class="scroll-edge-host welcome-sidebar-host">
        <aside ref={sidebarRef} class="welcome-sidebar">
        <div class="welcome-topbar">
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

        <img
          src={logoPurpleGlass}
          alt="Mumbo"
          class="welcome-logo logo-for-light"
          width={120}
          height={120}
        />
        <img
          src={logoDarkGlass}
          alt="Mumbo"
          class="welcome-logo logo-for-dark"
          width={120}
          height={120}
        />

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
              autoComplete="username"
            />
          </div>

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
            {state.serverConnecting ? "Connecting..." : "Connect to Server"}
          </button>

          <p class="welcome-hint">
            Microphone stays inactive until you explicitly join a voice channel.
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
  );
}
