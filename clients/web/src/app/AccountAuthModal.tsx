import { useEffect, useMemo, useRef, useState } from "preact/hooks";
import type { AccountAuthMode, AuthSessionRequest } from "../index.ts";
import {
  mapAccountAuthErrorMessage,
  validateAuthRegistrationPassword,
  validateAuthUsername,
} from "../index.ts";
import {
  WEB_SESSION_MEMORY_NOTICE,
  buildAccountAuthRequest,
  canSubmitAccountAuthForm,
  getAccountAuthModeTitle,
  getAccountAuthSubmitTitle,
  getAvailableAccountAuthModes,
  getDefaultAccountAuthMode,
  getLocalAccountsDisabledNotice,
  requiresInviteOnRegister,
  requiresPassphraseOnRegister,
} from "./state.ts";
import type { AccountSummary, WebAppViewState } from "./state.ts";
import { IconAlert, IconClose, IconInfo, IconLock } from "./Icons.tsx";

interface AccountAuthModalProps {
  state: WebAppViewState;
  initialMode?: AccountAuthMode | null;
  onAuthenticate: (request: AuthSessionRequest) => Promise<AccountSummary>;
  onClose: () => void;
}

/**
 * Capability-gated Account Sign-In, Create Account, Invite Code, and Server Passphrase modal.
 * Replicates Apple `AccountAuthSheet` (`docs/ui-reference/account-auth-and-dm-access/README.md`)
 * with zero external CDNs, strict in-memory session disclosure, and immediate secret clearing.
 */
export function AccountAuthModal({
  state,
  initialMode = null,
  onAuthenticate,
  onClose,
}: AccountAuthModalProps) {
  const availableModes = useMemo(
    () => getAvailableAccountAuthModes(state.serverInfo),
    [state.serverInfo],
  );
  const defaultMode = useMemo(() => {
    if (initialMode && availableModes.includes(initialMode)) {
      return initialMode;
    }
    return getDefaultAccountAuthMode(state.serverInfo);
  }, [initialMode, availableModes, state.serverInfo]);

  const [selectedMode, setSelectedMode] = useState<AccountAuthMode>(defaultMode);
  const [username, setUsername] = useState("");
  const [password, setPassword] = useState("");
  const [displayName, setDisplayName] = useState("");
  const [inviteCode, setInviteCode] = useState("");
  const [passphrase, setPassphrase] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [errorMessage, setErrorMessage] = useState<string | null>(null);

  const firstInputRef = useRef<HTMLInputElement | null>(null);
  const restoreFocusRef = useRef<HTMLElement | null>(null);
  const mountedRef = useRef(true);

  const clearSecrets = () => {
    setPassword("");
    setInviteCode("");
    setPassphrase("");
  };

  useEffect(() => {
    mountedRef.current = true;
    restoreFocusRef.current =
      typeof document !== "undefined" && document.activeElement instanceof HTMLElement
        ? document.activeElement
        : null;
    const frame =
      typeof requestAnimationFrame === "function"
        ? requestAnimationFrame(() => firstInputRef.current?.focus())
        : null;
    return () => {
      mountedRef.current = false;
      if (frame !== null && typeof cancelAnimationFrame === "function") {
        cancelAnimationFrame(frame);
      }
      setPassword("");
      setInviteCode("");
      setPassphrase("");
      restoreFocusRef.current?.focus?.();
    };
  }, []);

  useEffect(() => {
    if (!availableModes.includes(selectedMode)) {
      clearSecrets();
      setErrorMessage(null);
      setSelectedMode(getDefaultAccountAuthMode(state.serverInfo));
    }
  }, [availableModes, selectedMode, state.serverInfo]);

  const handleClose = () => {
    if (submitting) return;
    clearSecrets();
    setErrorMessage(null);
    onClose();
  };

  useEffect(() => {
    const onKeyDown = (e: KeyboardEvent) => {
      if (e.key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        e.stopImmediatePropagation();
        if (!submitting) {
          clearSecrets();
          setErrorMessage(null);
          onClose();
        }
      }
    };
    window.addEventListener("keydown", onKeyDown, true);
    return () => window.removeEventListener("keydown", onKeyDown, true);
  }, [submitting, onClose]);

  const localDisabled = state.serverInfo?.allow_local_accounts === false;
  const needsInvite = requiresInviteOnRegister(state.serverInfo);
  const needsPassphrase = requiresPassphraseOnRegister(state.serverInfo);

  const usernameError =
    selectedMode === "local_register" && username.length > 0
      ? validateAuthUsername(username)
      : null;
  const passwordError =
    selectedMode === "local_register" && password.length > 0
      ? validateAuthRegistrationPassword(password)
      : null;

  const canSubmit =
    !submitting &&
    state.serverConnected &&
    canSubmitAccountAuthForm({
      mode: selectedMode,
      serverInfo: state.serverInfo,
      username,
      password,
      displayName,
      inviteCode,
      passphrase,
    });

  const handleModeChange = (mode: AccountAuthMode) => {
    if (mode === selectedMode || submitting) return;
    clearSecrets();
    setErrorMessage(null);
    setSelectedMode(mode);
  };

  const handleSubmit = async (e: Event) => {
    e.preventDefault();
    if (!canSubmit) return;
    setErrorMessage(null);
    const request = buildAccountAuthRequest({
      mode: selectedMode,
      serverInfo: state.serverInfo,
      username,
      password,
      displayName,
      inviteCode,
      passphrase,
    });
    // Clear secret inputs strictly before awaiting network I/O.
    clearSecrets();
    setSubmitting(true);
    try {
      await onAuthenticate(request);
      if (!mountedRef.current) return;
      setSubmitting(false);
    } catch (err) {
      if (!mountedRef.current) return;
      setSubmitting(false);
      setErrorMessage(mapAccountAuthErrorMessage(err));
    }
  };

  const submitLabel = getAccountAuthSubmitTitle(selectedMode);

  return (
    <div
      class="modal-backdrop"
      role="dialog"
      aria-modal="true"
      aria-labelledby="account-auth-modal-title"
      onClick={handleClose}
    >
      <div
        class="prefs-modal account-auth-modal"
        data-glass-surface="static-chrome"
        data-glass-role="popover"
        onClick={(e) => e.stopPropagation()}
      >
        <header class="prefs-header">
          <div class="prefs-title">
            <IconLock size={15} />
            <h2 id="account-auth-modal-title">Account</h2>
          </div>
          <button
            type="button"
            class="btn-ghost"
            onClick={handleClose}
            disabled={submitting}
            aria-label="Close account sign-in dialog"
          >
            <IconClose size={14} />
          </button>
        </header>

        <form class="account-auth-body" onSubmit={(e) => void handleSubmit(e)}>
          {localDisabled && (
            <div class="account-auth-notice" role="status" aria-live="polite">
              <IconInfo size={14} />
              <span>{getLocalAccountsDisabledNotice(state.serverInfo)}</span>
            </div>
          )}

          {availableModes.length > 1 && (
            <div class="prefs-segmented account-auth-tabs" role="tablist" aria-label="Authentication Method">
              {availableModes.map((mode) => (
                <button
                  key={mode}
                  type="button"
                  role="tab"
                  aria-selected={selectedMode === mode}
                  disabled={submitting}
                  class={`prefs-seg-btn${selectedMode === mode ? " active" : ""}`}
                  onClick={() => handleModeChange(mode)}
                >
                  <span>{getAccountAuthModeTitle(mode)}</span>
                </button>
              ))}
            </div>
          )}

          {errorMessage && (
            <div class="account-auth-error" role="alert" aria-live="assertive">
              <IconAlert size={14} />
              <span>{errorMessage}</span>
            </div>
          )}

          <div class="prefs-card">
            {(selectedMode === "local_login" || selectedMode === "local_register") && (
              <>
                <label class="account-auth-field" for="account-auth-username">
                  <span>Username</span>
                  <input
                    id="account-auth-username"
                    ref={firstInputRef}
                    type="text"
                    value={username}
                    autoComplete={selectedMode === "local_login" ? "username" : "off"}
                    autoCapitalize="none"
                    spellcheck={false}
                    aria-label="Username"
                    aria-invalid={usernameError ? "true" : undefined}
                    disabled={submitting}
                    onInput={(e) => setUsername((e.currentTarget as HTMLInputElement).value)}
                    placeholder="alice"
                  />
                  {usernameError && (
                    <span class="account-auth-field-error" role="alert">
                      {usernameError}
                    </span>
                  )}
                </label>

                <label class="account-auth-field" for="account-auth-password">
                  <span>Password</span>
                  <input
                    id="account-auth-password"
                    type="password"
                    value={password}
                    autoComplete="off"
                    aria-label="Password"
                    aria-invalid={passwordError ? "true" : undefined}
                    disabled={submitting}
                    onInput={(e) => setPassword((e.currentTarget as HTMLInputElement).value)}
                    placeholder={selectedMode === "local_register" ? "8–128 characters" : "Password"}
                  />
                  {passwordError && (
                    <span class="account-auth-field-error" role="alert">
                      {passwordError}
                    </span>
                  )}
                </label>
              </>
            )}

            {(selectedMode === "invite" || (selectedMode === "local_register" && needsInvite)) && (
              <label class="account-auth-field" for="account-auth-invite">
                <span>Invite Code</span>
                <input
                  id="account-auth-invite"
                  ref={selectedMode === "invite" ? firstInputRef : undefined}
                  type="password"
                  value={inviteCode}
                  autoComplete="off"
                  aria-label="Invite Code"
                  disabled={submitting}
                  onInput={(e) => setInviteCode((e.currentTarget as HTMLInputElement).value)}
                  placeholder="Enter invite code"
                />
              </label>
            )}

            {(selectedMode === "passphrase" ||
              (selectedMode === "local_register" && needsPassphrase)) && (
              <label class="account-auth-field" for="account-auth-passphrase">
                <span>Server Passphrase</span>
                <input
                  id="account-auth-passphrase"
                  ref={selectedMode === "passphrase" ? firstInputRef : undefined}
                  type="password"
                  value={passphrase}
                  autoComplete="off"
                  aria-label="Server Passphrase"
                  disabled={submitting}
                  onInput={(e) => setPassphrase((e.currentTarget as HTMLInputElement).value)}
                  placeholder="Enter server passphrase"
                />
              </label>
            )}

            <label class="account-auth-field" for="account-auth-display-name">
              <span>Display Name (Optional)</span>
              <input
                id="account-auth-display-name"
                type="text"
                value={displayName}
                autoComplete="off"
                aria-label="Display Name (Optional)"
                disabled={submitting}
                onInput={(e) => setDisplayName((e.currentTarget as HTMLInputElement).value)}
                placeholder="Shown to other members"
              />
            </label>
          </div>

          <p class="account-auth-note">
            {selectedMode === "local_register"
              ? "Use 3–64 characters (a–z, 0–9, '_', '-', '.') and a password of 8–128 characters. "
              : ""}
            {WEB_SESSION_MEMORY_NOTICE}
          </p>

          <footer class="account-auth-actions">
            <button
              type="button"
              class="btn-ghost"
              disabled={submitting}
              onClick={handleClose}
            >
              Cancel
            </button>
            <button
              type="submit"
              class="btn-primary"
              disabled={!canSubmit}
              aria-label={submitLabel}
            >
              {submitting ? "Please wait…" : submitLabel}
            </button>
          </footer>
        </form>
      </div>
    </div>
  );
}
