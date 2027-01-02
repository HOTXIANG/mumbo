/**
 * Pure, zero-dependency UI state models and formatting helpers for Mumbo Web.
 * Aligned with docs/ui-reference/neomumble/design-tokens.md and screens-catalog.md.
 *
 * Compatible with TypeScript `strict: true` + `verbatimModuleSyntax: true`
 * and Node 22+/24+ native type stripping.
 */

import type {
  AccountAuthMode,
  Attachment,
  AudioMixFallbackReason,
  AuthSessionRequest,
  AuthUser,
  Channel,
  ChannelMessageDTO,
  ChannelNode,
  DirectConversation,
  DirectReadCursor,
  DownlinkAudioMode,
  LiveStream,
  LiveStreamPreset,
  MediaConnectionQuality,
  MediaNodeHealthStatus,
  MediaNodeSummary,
  MediaQoSSnapshot,
  MessageReactionsUpdatedPayload,
  OriginalDownloadState,
  PeerReadReceipt,
  PresenceParticipant,
  PublicEvent,
  ReactionSummary,
  ReadCursor,
  ReadCursorUpdatedPayload,
  ScreenSharePreset,
  ServerInfo,
  SplitStreamRoomStatus,
  TypingUpdatedPayload,
  VideoQoSSnapshot,
  WebConnectionState,
} from "../index.ts";
import {
  AUDIO_MIX_MAX_VOLUME,
  DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE,
  DIRECT_MESSAGE_SIGN_IN_REQUIRED_REASON,
  MAX_REACTIONS_PER_MESSAGE,
  QUICK_REACTION_EMOJIS,
  isMixerServiceIdentity,
  isValidAudioMixSpeakerKey,
  isValidReactionEmoji,
  normalizeAuthMode,
  normalizeAuthUsername,
  normalizeDownlinkAudioMode,
  redactSecretsFromError,
  sanitizeLiveStream,
  sanitizeReactionSummaries,
  validateAttachmentIds,
  validateAuthRegistrationPassword,
  validateAuthUsername,
} from "../index.ts";
import { INITIAL_DOWNLINK_AUDIO_MIX_STATE } from "./audio-mix-coordinator.ts";
import type { DownlinkAudioMixState } from "./audio-mix-coordinator.ts";
export { INITIAL_DOWNLINK_AUDIO_MIX_STATE };
export type { DownlinkAudioMixState };
import { sanitizeMentionIdentities } from "../attachments.ts";
import type { WebTransmitMode } from "../session.ts";
import { buildChannelTree, filterChannelTree } from "../index.ts";
import {
  DEFAULT_VOICE_BITRATE_BPS,
  clampBitrateBps,
} from "../livekit-transport.ts";
import {
  TYPING_UI_TOKENS,
  bubbleShowsTail,
  computeBubblePosition,
  resolveMessageCopyAction,
  resolveMessageTails,
  formatTimeSeparatorLabel,
  shouldInsertTimeSeparator,
} from "./imessage.ts";
import type { BubblePosition, MessageCopyAction } from "./imessage.ts";
import { INITIAL_LOOPBACK_STATE } from "../loopback.ts";
import type { LoopbackStateSnapshot } from "../loopback.ts";
import { createInitialWebUpdateState, getRuntimeWebVersion } from "../update-checker.ts";
import type { WebUpdateCheckState } from "../update-checker.ts";

export type ThemePreference = "system" | "light" | "dark";
export type LatencyTone = "good" | "warn" | "bad" | "unknown";
export type ToastTone = "info" | "success" | "error";
export type CompactPane = "channels" | "chat";
export type WorkspacePage = "channels" | "mixer";
export type PreferencesTab = "general" | "account" | "audio" | "about";
export type ToastActionKind = "open_account_auth";

/**
 * Strictly redacted account summary exposed in `WebAppViewState` and UI components.
 * Volatile auth tokens (`access_token`, `refresh_token`) MUST NEVER be placed here.
 */
export interface AccountSummary {
  user_id: string;
  display_name: string;
  username?: string;
  provider: string;
  auth_method: string;
  is_guest: boolean;
}

export const WEB_SESSION_MEMORY_NOTICE =
  'Web sessions stay in memory by default for this tab. Opt in to "Keep me signed in (this session)" to persist session tokens in sessionStorage for this tab only (never localStorage, never passwords).';

export const SESSION_AUTH_STORAGE_KEY = "mumbo.web.authSession.v1";
export const AUTH_TOKEN_REFRESH_LEEWAY_MS = 60_000;

export type PreconnectAuthMode = "guest" | "account";

export interface PreferredDisplayLabelInput {
  displayName?: string | null;
  username?: string | null;
  userId?: string | null;
  isGuest?: boolean;
}

export function isInternalUserId(value: string | null | undefined): boolean {
  if (typeof value !== "string") return false;
  return value.trim().toLowerCase().startsWith("usr_");
}

function normalizeDisplayHandle(raw: string | null | undefined): string {
  if (typeof raw !== "string") return "";
  return raw.trim().replace(/^@+/, "");
}

/**
 * Human-readable display label precedence matching Apple
 * `MumboResolvedIdentitySummary.resolveDisplayLabel`:
 * 1. Non-empty `displayName` not starting with `usr_`
 * 2. Non-empty `username` (stripping duplicate leading `@`)
 * 3. Non-empty non-`usr_` `userId` strictly for Guests (`"Guest"` if empty/`usr_`)
 * 4. `"Member"` fallback for non-guest accounts
 */
export function preferredDisplayLabel(input: PreferredDisplayLabelInput): string {
  const cleanDisplayName =
    typeof input.displayName === "string" ? input.displayName.trim() : "";
  if (cleanDisplayName.length > 0 && !isInternalUserId(cleanDisplayName)) {
    return cleanDisplayName;
  }
  const cleanUsername = normalizeDisplayHandle(input.username);
  if (cleanUsername.length > 0 && !isInternalUserId(cleanUsername)) {
    return cleanUsername;
  }
  if (input.isGuest === true) {
    const cleanUserId = typeof input.userId === "string" ? input.userId.trim() : "";
    if (cleanUserId.length > 0 && !isInternalUserId(cleanUserId)) {
      return cleanUserId;
    }
    return "Guest";
  }
  return "Member";
}

/**
 * Displayable handle without leading `@`, or `null` when absent or an internal `usr_...` ID.
 */
export function preferredHandle(
  username?: string | null,
  fallbackId?: string | null,
): string | null {
  const cleanUsername = normalizeDisplayHandle(username);
  if (cleanUsername.length > 0 && !isInternalUserId(cleanUsername)) {
    return cleanUsername;
  }
  const cleanFallback = normalizeDisplayHandle(fallbackId);
  if (cleanFallback.length > 0 && !isInternalUserId(cleanFallback)) {
    return cleanFallback;
  }
  return null;
}

export function buildAccountSummary(user: AuthUser, authMethod: string): AccountSummary {
  const normalizedMethod = authMethod.trim().toLowerCase();
  const normalizedProvider = user.provider.trim().toLowerCase();
  const trimmedUsername = typeof user.username === "string" ? user.username.trim() : "";
  const isGuest = normalizedProvider === "guest" || normalizedMethod === "guest";
  return {
    user_id: user.user_id.trim(),
    display_name: preferredDisplayLabel({
      displayName: user.display_name,
      username: trimmedUsername,
      userId: user.user_id,
      isGuest,
    }),
    ...(trimmedUsername.length > 0 ? { username: trimmedUsername } : {}),
    provider: normalizedProvider || "guest",
    auth_method: normalizedMethod || normalizedProvider || "guest",
    is_guest: isGuest,
  };
}

export interface PersistedAuthSessionRecord {
  version: 1;
  canonical_server_url: string;
  user: AuthUser;
  access_token: string;
  access_expires_at: string;
  refresh_token: string;
  refresh_expires_at: string;
  family_id: string;
  auth_method: string;
}

interface PersistedAuthSessionStore {
  version: 1;
  sessions: Record<string, PersistedAuthSessionRecord>;
}

const FORBIDDEN_PERSISTED_SECRET_KEYS = new Set([
  "password",
  "rawpassword",
  "raw_password",
  "passphrase",
  "invitecode",
  "invite_code",
  "streamkey",
  "stream_key",
  "whipurl",
  "whip_url",
  "admintoken",
  "admin_token",
  "adminbearertoken",
  "admin_bearer_token",
]);

const EXPORT_STRIPPED_SECRET_KEYS = new Set([
  ...FORBIDDEN_PERSISTED_SECRET_KEYS,
  "accesstoken",
  "access_token",
  "refreshtoken",
  "refresh_token",
  "token",
  "jwt",
  "authorization",
  "secret",
]);

export interface ServerBookmarkProfile {
  serverUrl: string;
  label?: string;
  authMode: PreconnectAuthMode;
  savedUsername?: string;
  keepSignedIn: boolean;
}

function canonicalizeAuthSessionServerUrl(rawUrl: string): string {
  return (
    normalizePreconnectServerUrl(rawUrl) ??
    rawUrl.trim().replace(/\/+$/, "").toLowerCase()
  );
}

function containsForbiddenKey(
  value: unknown,
  forbiddenKeys: ReadonlySet<string>,
  seen = new WeakSet<object>(),
): boolean {
  if (!value || typeof value !== "object") return false;
  if (seen.has(value)) return false;
  seen.add(value);
  if (Array.isArray(value)) {
    return value.some((item) => containsForbiddenKey(item, forbiddenKeys, seen));
  }
  for (const [key, entry] of Object.entries(value as Record<string, unknown>)) {
    if (forbiddenKeys.has(key.toLowerCase())) return true;
    if (containsForbiddenKey(entry, forbiddenKeys, seen)) return true;
  }
  return false;
}

function sanitizePersistedAuthUser(raw: unknown): AuthUser | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  if (containsForbiddenKey(raw, FORBIDDEN_PERSISTED_SECRET_KEYS)) return null;
  const candidate = raw as Record<string, unknown>;
  if (
    typeof candidate.user_id !== "string" ||
    candidate.user_id.trim().length === 0 ||
    typeof candidate.display_name !== "string" ||
    typeof candidate.provider !== "string" ||
    typeof candidate.created_at !== "string" ||
    typeof candidate.updated_at !== "string" ||
    typeof candidate.last_seen_at !== "string"
  ) {
    return null;
  }
  const username =
    typeof candidate.username === "string" && candidate.username.trim().length > 0
      ? candidate.username.trim()
      : undefined;
  return {
    user_id: candidate.user_id.trim(),
    display_name: candidate.display_name,
    ...(username ? { username } : {}),
    provider: candidate.provider.trim(),
    created_at: candidate.created_at,
    updated_at: candidate.updated_at,
    last_seen_at: candidate.last_seen_at,
  };
}

function sanitizePersistedSessionRecord(
  raw: unknown,
  expectedCanonicalUrl: string,
): PersistedAuthSessionRecord | null {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
  if (containsForbiddenKey(raw, FORBIDDEN_PERSISTED_SECRET_KEYS)) return null;
  const candidate = raw as Record<string, unknown>;
  if (candidate.version !== 1) return null;
  if (
    typeof candidate.canonical_server_url !== "string" ||
    canonicalizeAuthSessionServerUrl(candidate.canonical_server_url) !== expectedCanonicalUrl ||
    typeof candidate.access_token !== "string" ||
    typeof candidate.access_expires_at !== "string" ||
    typeof candidate.refresh_token !== "string" ||
    candidate.refresh_token.trim().length === 0 ||
    typeof candidate.refresh_expires_at !== "string" ||
    typeof candidate.family_id !== "string" ||
    typeof candidate.auth_method !== "string"
  ) {
    return null;
  }
  const user = sanitizePersistedAuthUser(candidate.user);
  if (!user) return null;
  const summary = buildAccountSummary(user, candidate.auth_method);
  if (summary.is_guest) return null;
  return {
    version: 1,
    canonical_server_url: expectedCanonicalUrl,
    user,
    access_token: candidate.access_token,
    access_expires_at: candidate.access_expires_at,
    refresh_token: candidate.refresh_token,
    refresh_expires_at: candidate.refresh_expires_at,
    family_id: candidate.family_id,
    auth_method: candidate.auth_method,
  };
}

function resolveDefaultSessionStorage(): StorageLike | null {
  try {
    const ss = (globalThis as { sessionStorage?: StorageLike }).sessionStorage;
    if (ss && typeof ss.getItem === "function" && typeof ss.setItem === "function") {
      return ss;
    }
  } catch {
    // Ignore storage access errors in restricted environments.
  }
  return null;
}

function readPersistedAuthStore(storage: StorageLike | null): PersistedAuthSessionStore {
  if (!storage) return { version: 1, sessions: {} };
  let raw: string | null = null;
  try {
    raw = storage.getItem(SESSION_AUTH_STORAGE_KEY);
  } catch {
    return { version: 1, sessions: {} };
  }
  if (!raw || raw.trim().length === 0) return { version: 1, sessions: {} };
  let dirty = false;
  try {
    const parsed = JSON.parse(raw) as Partial<PersistedAuthSessionStore>;
    if (!parsed || typeof parsed !== "object" || parsed.version !== 1) {
      writePersistedAuthStore({ version: 1, sessions: {} }, storage);
      return { version: 1, sessions: {} };
    }
    if (!parsed.sessions || typeof parsed.sessions !== "object" || Array.isArray(parsed.sessions)) {
      writePersistedAuthStore({ version: 1, sessions: {} }, storage);
      return { version: 1, sessions: {} };
    }
    const clean: Record<string, PersistedAuthSessionRecord> = {};
    for (const [key, value] of Object.entries(parsed.sessions)) {
      const canonical = canonicalizeAuthSessionServerUrl(key);
      if (!canonical) {
        dirty = true;
        continue;
      }
      if (canonical !== key) {
        dirty = true;
      }
      const sanitized = sanitizePersistedSessionRecord(value, canonical);
      if (sanitized) {
        clean[canonical] = sanitized;
      } else {
        dirty = true;
      }
    }
    const result = { version: 1 as const, sessions: clean };
    if (dirty) {
      writePersistedAuthStore(result, storage);
    }
    return result;
  } catch {
    writePersistedAuthStore({ version: 1, sessions: {} }, storage);
    return { version: 1, sessions: {} };
  }
}

function writePersistedAuthStore(
  store: PersistedAuthSessionStore,
  storage: StorageLike | null,
): void {
  if (!storage) return;
  const keys = Object.keys(store.sessions);
  try {
    if (keys.length === 0) {
      if (typeof storage.removeItem === "function") {
        storage.removeItem(SESSION_AUTH_STORAGE_KEY);
      } else {
        storage.setItem(SESSION_AUTH_STORAGE_KEY, JSON.stringify({ version: 1, sessions: {} }));
      }
      return;
    }
    storage.setItem(
      SESSION_AUTH_STORAGE_KEY,
      JSON.stringify({ version: 1, sessions: store.sessions }),
    );
  } catch {
    // Ignore quota / restricted storage errors.
  }
}

/**
 * Loads an opted-in session record strictly from `sessionStorage` for the given canonical server URL.
 * Returns `null` if absent, guest, malformed, or containing forbidden secret fields.
 */
export function loadPersistedAuthSession(
  rawServerUrl: string,
  storage: StorageLike | null = resolveDefaultSessionStorage(),
): PersistedAuthSessionRecord | null {
  const canonical = canonicalizeAuthSessionServerUrl(rawServerUrl);
  if (!canonical || !storage) return null;
  const store = readPersistedAuthStore(storage);
  return store.sessions[canonical] ?? null;
}

/**
 * Persists an opted-in non-guest session record strictly to `sessionStorage` (never `localStorage`,
 * never raw passwords), rebuilding the object from explicit allowlisted fields only.
 */
export function savePersistedAuthSession(
  record: Omit<PersistedAuthSessionRecord, "version" | "canonical_server_url"> & {
    canonical_server_url: string;
  },
  storage: StorageLike | null = resolveDefaultSessionStorage(),
): boolean {
  const canonical = canonicalizeAuthSessionServerUrl(record.canonical_server_url);
  if (!canonical || !storage) return false;
  const sanitized = sanitizePersistedSessionRecord(
    {
      version: 1,
      canonical_server_url: canonical,
      user: {
        user_id: record.user.user_id,
        display_name: record.user.display_name,
        ...(typeof record.user.username === "string" && record.user.username.trim().length > 0
          ? { username: record.user.username.trim() }
          : {}),
        provider: record.user.provider,
        created_at: record.user.created_at,
        updated_at: record.user.updated_at,
        last_seen_at: record.user.last_seen_at,
      },
      access_token: record.access_token,
      access_expires_at: record.access_expires_at,
      refresh_token: record.refresh_token,
      refresh_expires_at: record.refresh_expires_at,
      family_id: record.family_id,
      auth_method: record.auth_method,
    },
    canonical,
  );
  if (!sanitized) return false;
  const store = readPersistedAuthStore(storage);
  store.sessions[canonical] = sanitized;
  writePersistedAuthStore(store, storage);
  return true;
}

/**
 * Removes any persisted `sessionStorage` session entry for the given canonical server URL,
 * and scrubs malformed/tampered entries so forbidden data cannot linger.
 */
export function clearPersistedAuthSession(
  rawServerUrl: string,
  storage: StorageLike | null = resolveDefaultSessionStorage(),
): void {
  const canonical = canonicalizeAuthSessionServerUrl(rawServerUrl);
  if (!canonical || !storage) return;
  let hadRawEntry = false;
  try {
    hadRawEntry = Boolean(storage.getItem(SESSION_AUTH_STORAGE_KEY));
  } catch {
    return;
  }
  const store = readPersistedAuthStore(storage);
  const hadKey = canonical in store.sessions;
  if (hadKey) {
    delete store.sessions[canonical];
  }
  if (hadKey || (hadRawEntry && Object.keys(store.sessions).length === 0)) {
    writePersistedAuthStore(store, storage);
  }
}

/**
 * Returns true when `accessToken` is missing, empty, unparseable, expired, or within `<= leewayMs` (60s).
 */
export function isAuthTokenExpiringSoon(
  accessToken: string | null | undefined,
  accessExpiresAt: string | null | undefined,
  nowMs: number = Date.now(),
  leewayMs: number = AUTH_TOKEN_REFRESH_LEEWAY_MS,
): boolean {
  if (typeof accessToken !== "string" || accessToken.trim().length === 0) return true;
  if (typeof accessExpiresAt !== "string" || accessExpiresAt.trim().length === 0) return true;
  const expiresAtMs = Date.parse(accessExpiresAt);
  if (!Number.isFinite(expiresAtMs)) return true;
  return expiresAtMs - nowMs <= leewayMs;
}

/**
 * Recursively strips passwords, tokens, passphrases, invite codes, and WHIP secrets
 * for bookmark/profile JSON export, and forces `keepSignedIn` / `rememberPassword` to `false`.
 */
export function stripSecretsForExport<T>(value: T, seen = new WeakSet<object>()): T {
  if (!value || typeof value !== "object") return value;
  if (seen.has(value)) return value;
  seen.add(value);
  if (Array.isArray(value)) {
    return value.map((item) => stripSecretsForExport(item, seen)) as unknown as T;
  }
  const output: Record<string, unknown> = {};
  for (const [key, entry] of Object.entries(value as Record<string, unknown>)) {
    const lowered = key.toLowerCase();
    if (EXPORT_STRIPPED_SECRET_KEYS.has(lowered)) {
      continue;
    }
    if (lowered === "keepsignedin" || lowered === "keep_signed_in" || lowered === "rememberpassword" || lowered === "remember_password") {
      output[key] = false;
      continue;
    }
    output[key] = stripSecretsForExport(entry, seen);
  }
  return output as T;
}

export function isSignedInToAccount(
  accountSummary: Pick<AccountSummary, "user_id" | "is_guest"> | null | undefined,
): boolean {
  return Boolean(accountSummary && !accountSummary.is_guest && accountSummary.user_id.trim().length > 0);
}

export interface EffectiveLocalIdentityInput {
  activeJoinTokenIdentity?: string | null;
  accountSummary?: Pick<AccountSummary, "user_id" | "is_guest"> | null;
  identity?: string | null;
  hasActiveJoinToken?: boolean;
}

/**
 * Authoritative local identity precedence matching Apple `MumboSessionStore.effectiveLocalIdentity`:
 * 1. Server-confirmed `activeJoinTokenIdentity` (only when bound to an active join token)
 * 2. Signed-in non-guest `accountSummary.user_id`
 * 3. Guest fallback `state.identity`
 */
export function resolveEffectiveLocalIdentity(input: EffectiveLocalIdentityInput): string {
  const tokenId =
    typeof input.activeJoinTokenIdentity === "string"
      ? input.activeJoinTokenIdentity.trim()
      : "";
  if (input.hasActiveJoinToken !== false && tokenId.length > 0) {
    return tokenId;
  }
  const accountId =
    input.accountSummary && !input.accountSummary.is_guest
      ? input.accountSummary.user_id.trim()
      : "";
  if (accountId.length > 0) {
    return accountId;
  }
  return typeof input.identity === "string" ? input.identity.trim() : "";
}

export function effectiveLocalIdentityFromState(
  state: Pick<WebAppViewState, "activeJoinTokenIdentity" | "accountSummary" | "identity">,
): string {
  return resolveEffectiveLocalIdentity({
    activeJoinTokenIdentity: state.activeJoinTokenIdentity,
    accountSummary: state.accountSummary,
    identity: state.identity,
    hasActiveJoinToken: Boolean(state.activeJoinTokenIdentity?.trim()),
  });
}

export function getAvailableAccountAuthModes(
  serverInfo?: Pick<ServerInfo, "auth_mode" | "allow_local_accounts"> | null,
): AccountAuthMode[] {
  const mode = normalizeAuthMode(serverInfo);
  if (serverInfo?.allow_local_accounts === false) {
    return mode === "passphrase" ? ["passphrase", "invite"] : ["invite", "passphrase"];
  }
  return ["local_login", "local_register", "invite", "passphrase"];
}

export function getDefaultAccountAuthMode(
  serverInfo?: Pick<ServerInfo, "auth_mode" | "allow_local_accounts"> | null,
): AccountAuthMode {
  const available = getAvailableAccountAuthModes(serverInfo);
  const mode = normalizeAuthMode(serverInfo);
  if (serverInfo?.allow_local_accounts === false) {
    return available[0] ?? "invite";
  }
  if (mode === "invite_only" && available.includes("invite")) {
    return "invite";
  }
  if (mode === "passphrase" && available.includes("passphrase")) {
    return "passphrase";
  }
  return available[0] ?? "local_login";
}

export function getAccountAuthModeTitle(mode: AccountAuthMode): string {
  switch (mode) {
    case "local_login":
      return "Sign In";
    case "local_register":
      return "Create Account";
    case "invite":
      return "Invite Code";
    case "passphrase":
      return "Passphrase";
  }
}

export function getAccountAuthSubmitTitle(mode: AccountAuthMode): string {
  switch (mode) {
    case "local_login":
      return "Sign In";
    case "local_register":
      return "Create Account";
    case "invite":
      return "Redeem Invite";
    case "passphrase":
      return "Continue";
  }
}

export function requiresInviteOnRegister(
  serverInfo?: Pick<ServerInfo, "auth_mode"> | null,
): boolean {
  return normalizeAuthMode(serverInfo) === "invite_only";
}

export function requiresPassphraseOnRegister(
  serverInfo?: Pick<ServerInfo, "auth_mode"> | null,
): boolean {
  return normalizeAuthMode(serverInfo) === "passphrase";
}

export function getLocalAccountsDisabledNotice(
  serverInfo?: Pick<ServerInfo, "auth_mode"> | null,
): string {
  switch (normalizeAuthMode(serverInfo)) {
    case "invite_only":
      return "Local accounts are disabled on this server. Redeem an invite code to sign in.";
    case "passphrase":
      return "Local accounts are disabled on this server. Enter the server passphrase to sign in.";
    default:
      return "Local accounts are disabled on this server. Use an invite code or server passphrase instead.";
  }
}

export interface AccountAuthFormInput {
  mode: AccountAuthMode;
  serverInfo?: Pick<ServerInfo, "auth_mode" | "allow_local_accounts"> | null;
  username: string;
  password: string;
  displayName: string;
  inviteCode: string;
  passphrase: string;
}

export function canSubmitAccountAuthForm(input: AccountAuthFormInput): boolean {
  const cleanInvite = input.inviteCode.trim();
  const cleanPassphrase = input.passphrase.trim();
  const localDisabled = input.serverInfo?.allow_local_accounts === false;
  switch (input.mode) {
    case "local_login":
      if (localDisabled) return false;
      return normalizeAuthUsername(input.username).length > 0 && input.password.length > 0;
    case "local_register":
      if (localDisabled) return false;
      if (validateAuthUsername(input.username) !== null) return false;
      if (validateAuthRegistrationPassword(input.password) !== null) return false;
      if (requiresInviteOnRegister(input.serverInfo) && !cleanInvite) return false;
      if (requiresPassphraseOnRegister(input.serverInfo) && !cleanPassphrase) return false;
      return true;
    case "invite":
      return cleanInvite.length > 0;
    case "passphrase":
      return cleanPassphrase.length > 0;
  }
}

export function buildAccountAuthRequest(input: AccountAuthFormInput): AuthSessionRequest {
  const cleanDisplayName = input.displayName.trim();
  const cleanUsername = normalizeAuthUsername(input.username);
  const cleanInvite = input.inviteCode.trim();
  const cleanPassphrase = input.passphrase.trim();
  const optionalDisplay = cleanDisplayName.length > 0 ? { display_name: cleanDisplayName } : {};

  switch (input.mode) {
    case "local_login":
      return {
        mode: "local_login",
        username: cleanUsername,
        password: input.password,
        ...optionalDisplay,
      };
    case "local_register":
      return {
        mode: "local_register",
        username: cleanUsername,
        password: input.password,
        ...(requiresInviteOnRegister(input.serverInfo) && cleanInvite ? { invite_code: cleanInvite } : {}),
        ...(requiresPassphraseOnRegister(input.serverInfo) && cleanPassphrase
          ? { passphrase: cleanPassphrase }
          : {}),
        ...optionalDisplay,
      };
    case "invite":
      return {
        mode: "invite",
        invite_code: cleanInvite,
        ...optionalDisplay,
      };
    case "passphrase":
      return {
        mode: "passphrase",
        passphrase: cleanPassphrase,
        ...optionalDisplay,
      };
  }
}

export function shouldShowGuestDirectMessageBanner(
  state: Pick<
    WebAppViewState,
    "activeDirectPeer" | "accountSummary" | "serverInfo" | "directMessageRequiresAccount" | "directMessagesByPeer"
  >,
): boolean {
  const peer = state.activeDirectPeer?.trim() ?? "";
  if (!peer) return false;
  if (isSignedInToAccount(state.accountSummary)) return false;
  if (state.serverInfo?.guest_direct_messages === false) return true;
  if (state.directMessageRequiresAccount) return true;
  const thread = state.directMessagesByPeer[peer] ?? [];
  return thread.some(
    (entry) =>
      entry.status === "failed" &&
      (entry.errorMessage === DIRECT_MESSAGE_SIGN_IN_REQUIRED_REASON ||
        entry.errorMessage === DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE),
  );
}
export type FixedMixerTrackId = "in" | "mon" | "m1" | "m2";
export type RemoteUserMixerTrackId = `remoteUser:${string}`;
export type MixerTrackId = FixedMixerTrackId | RemoteUserMixerTrackId;

export function remoteUserMixerTrackId(identity: string): RemoteUserMixerTrackId {
  return `remoteUser:${identity}`;
}

export function parseRemoteUserMixerTrackId(trackId: MixerTrackId | string): string | null {
  if (!trackId.startsWith("remoteUser:")) return null;
  const id = trackId.slice("remoteUser:".length).trim();
  return id.length > 0 ? id : null;
}

export type RemoteUserFxKind = "vocal_eq" | "compressor" | "de_esser" | "noise_gate";

export interface RemoteUserFxPlugin {
  id: string;
  kind: RemoteUserFxKind;
  name: string;
  enabled: boolean;
}

export const REMOTE_USER_FX_CATALOG: readonly Readonly<{
  kind: RemoteUserFxKind;
  name: string;
}>[] = Object.freeze([
  { kind: "vocal_eq", name: "Vocal EQ" },
  { kind: "compressor", name: "Vocal Compressor" },
  { kind: "de_esser", name: "Vocal De-Esser" },
  { kind: "noise_gate", name: "Noise Gate" },
]);
export type ChatDeliveryStatus = "sent" | "pending" | "failed";
export type PendingAttachmentStatus = "compressing" | "uploading" | "uploaded" | "failed";
export type ChannelSwitchPhase =
  | "idle"
  | "requesting_token"
  | "connecting_media"
  | "finalizing"
  | "ready"
  | "failed";

export type GoLiveTab = "screen_share" | "whip";

export interface LiveChannelConfig {
  e2eeEnabled: boolean;
  whipAvailable: boolean;
  maxConcurrentStreams: number;
  voiceNodeId?: string;
  streamNodeId?: string;
  streamNodeRegion?: string;
  streamSplit?: boolean;
}

/**
 * Formats the compact static badge label replicating Apple `SplitNodeRoutingBadge`
 * (`docs/ui-reference/distributed-media-nodes/README.md`).
 */
export function formatSplitNodeBadgeLabel(streamNodeRegion?: string | null): string {
  const region = typeof streamNodeRegion === "string" ? streamNodeRegion.trim() : "";
  return region ? `Stream · ${region}` : "Split Live";
}

export function formatMediaNodeHealthLabel(status: MediaNodeHealthStatus): string {
  switch (status) {
    case "healthy":
      return "Healthy";
    case "degraded":
      return "Degraded";
    case "unhealthy":
      return "Unhealthy";
    default:
      return "Unknown";
  }
}

export function formatMediaNodeOptionLabel(node: Pick<MediaNodeSummary, "name" | "region">): string {
  const region = typeof node.region === "string" ? node.region.trim() : "";
  return region ? `${node.name} · ${region}` : node.name;
}

export interface StreamAudioState {
  volume: number;
  muted: boolean;
}

/**
 * Volatile-only WHIP session state held strictly in memory.
 * MUST NEVER be written to localStorage, sessionStorage, IndexedDB, logs, toasts, or MCP.
 */
export interface EphemeralWhipSession {
  ingressId: string;
  channelId: string;
  title: string;
  preset: LiveStreamPreset;
  whipUrl: string;
  streamKey: string;
  idleExpiresAt: string;
}

export const DEFAULT_MAX_CONCURRENT_STREAMS = 2;

export interface ChannelSwitchState {
  generation: number;
  targetChannelId: string | null;
  targetChannelName: string | null;
  phase: ChannelSwitchPhase;
  progress: number;
  errorMessage: string | null;
}

export const CHANNEL_SWITCH_ERROR_MAX_LEN = 240;

export const INITIAL_CHANNEL_SWITCH_STATE: Readonly<ChannelSwitchState> = Object.freeze({
  generation: 0,
  targetChannelId: null,
  targetChannelName: null,
  phase: "idle",
  progress: 0,
  errorMessage: null,
});

/**
 * Channel switch progress milestones, matching Apple `MumboSessionStore`. The
 * media handshake reports no progress of its own, so the bar steps through
 * `connectingSteps` until the room is connected.
 */
export const CHANNEL_SWITCH_PROGRESS = Object.freeze({
  requestingToken: 0.15,
  tokenReady: 0.28,
  preflightReady: 0.4,
  connectingMedia: 0.5,
  connectingSteps: Object.freeze([0.57, 0.64, 0.7, 0.76, 0.81, 0.85, 0.88, 0.9, 0.92, 0.93] as const),
  connectingStepIntervalMs: 110,
  finalizing: 0.96,
  ready: 1,
});

export function areChannelSwitchStatesEqual(
  a: ChannelSwitchState,
  b: ChannelSwitchState,
): boolean {
  return (
    a.generation === b.generation &&
    a.targetChannelId === b.targetChannelId &&
    a.targetChannelName === b.targetChannelName &&
    a.phase === b.phase &&
    Object.is(a.progress, b.progress) &&
    a.errorMessage === b.errorMessage
  );
}

export function getActiveSwitchingChannelId(sw: ChannelSwitchState): string | null {
  if (
    sw.phase === "requesting_token" ||
    sw.phase === "connecting_media" ||
    sw.phase === "finalizing"
  ) {
    return sw.targetChannelId;
  }
  return null;
}

export function formatChannelSwitchPhaseLabel(phase: ChannelSwitchPhase): string {
  switch (phase) {
    case "requesting_token":
      return "Preparing…";
    case "connecting_media":
      return "Connecting…";
    case "finalizing":
      return "Finalizing…";
    case "ready":
      return "Connected";
    case "failed":
      return "Switch failed";
    default:
      return "";
  }
}

export function sanitizeSwitchErrorMessage(
  raw: string,
  secrets: readonly (string | null | undefined)[] = [],
): string {
  const redacted = redactSecretsFromError(raw, secrets)
    .replace(/[\r\n\t]+/g, " ")
    .replace(/\s{2,}/g, " ")
    .trim();
  const fallback = redacted.length > 0 ? redacted : "Unable to switch channel.";
  return fallback.length > CHANNEL_SWITCH_ERROR_MAX_LEN
    ? `${fallback.slice(0, CHANNEL_SWITCH_ERROR_MAX_LEN - 1)}…`
    : fallback;
}

export interface PendingAttachmentState {
  localId: string;
  channelId: string;
  filename: string;
  mimeType: string;
  previewUrl: string;
  status: PendingAttachmentStatus;
  progress: number;
  attachment?: Attachment;
  errorMessage?: string;
}

export interface AudioDeviceOption {
  deviceId: string;
  label: string;
  kind: "audioinput" | "audiooutput";
  isDefault?: boolean;
}

/**
 * Stable `<select>` sentinel representing the OS system default audio route.
 * Mirrors Apple `MumboAudioDevice.systemDefaultID`.
 */
export const SYSTEM_DEFAULT_DEVICE_ID = "__mumbo_system_default__";

export function isSystemDefaultDeviceId(id: string | null | undefined): boolean {
  if (!id) return true;
  const trimmed = id.trim();
  return trimmed.length === 0 || trimmed === SYSTEM_DEFAULT_DEVICE_ID;
}

/**
 * Returns the concrete `<select>` value for a stored/selected device ID.
 * Always matches either an available device ID or `SYSTEM_DEFAULT_DEVICE_ID`,
 * guaranteeing audio pickers never render blank when devices disappear.
 */
export function audioDevicePickerSelection(
  selectedId: string | null | undefined,
  devices: readonly AudioDeviceOption[],
): string {
  if (isSystemDefaultDeviceId(selectedId)) return SYSTEM_DEFAULT_DEVICE_ID;
  const target = selectedId!.trim();
  return devices.some((d) => d.deviceId === target) ? target : SYSTEM_DEFAULT_DEVICE_ID;
}

/**
 * Normalizes a persisted/selected device ID against currently available devices,
 * falling back to `null` (System Default) if missing or unplugged.
 */
export function resolveSelectedDeviceId(
  selectedId: string | null | undefined,
  devices: readonly AudioDeviceOption[],
): string | null {
  if (isSystemDefaultDeviceId(selectedId)) return null;
  const target = selectedId!.trim();
  return devices.some((d) => d.deviceId === target) ? target : null;
}

/**
 * Display label for the top "System Default" picker option, appending the active
 * OS default device label when available.
 */
export function systemDefaultDeviceLabel(devices: readonly AudioDeviceOption[]): string {
  const defaultDev = devices.find((d) => d.isDefault || d.deviceId === "default");
  if (!defaultDev) return "System Default";
  const trimmed = defaultDev.label.trim();
  const lowered = trimmed.toLowerCase();
  if (!trimmed || lowered === "default" || lowered === "system default") {
    return "System Default";
  }
  return `System Default (${trimmed})`;
}

export interface AudioPreferencesState {
  inputDeviceId: string | null;
  outputDeviceId: string | null;
  inputGain: number;
  vadLowerThreshold: number;
  vadUpperThreshold: number;
  vadSilenceHoldMs: number;
  outputVolume: number;
  audioBitrateBps: number;
  hiResAudioEnabled: boolean;
  autoGainControlEnabled: boolean;
  downlinkAudioMode: DownlinkAudioMode;
  vadThresholdScaleVersion: number;
}

export interface StorageLike {
  getItem(key: string): string | null;
  setItem(key: string, value: string): void;
  removeItem?(key: string): void;
}

export interface LocalMicPreviewState {
  status: "idle" | "starting" | "active" | "denied" | "error" | "suspended";
  active: boolean;
  rms: number;
  peak: number;
  level: number;
  gateOpen: boolean;
  permissionError: string | null;
  inputDevices: AudioDeviceOption[];
  outputDevices: AudioDeviceOption[];
}

export interface MixerTrackState {
  id: MixerTrackId;
  badge: string;
  name: string;
  role: string;
  sendRoute: string;
  gain: number;
  muted: boolean;
  bypassed: boolean;
  participantIdentity?: string;
  audioMixRoute?: "server_mix" | "split_track";
  splitPending?: boolean;
  hasLocalFx?: boolean;
}

export interface ToastNotice {
  id: string;
  tone: ToastTone;
  title: string;
  detail?: string;
  createdAtMs: number;
  durationMs: number;
  actionLabel?: string;
  actionKind?: ToastActionKind;
}

export interface ChatMessageEntry {
  id: string;
  channelId: string;
  kind: "chat" | "system";
  senderId: string;
  senderName: string;
  body: string;
  attachmentIds?: string[];
  mentionIdentities?: string[];
  mentionAll?: boolean;
  sentAtIso: string;
  editedAt?: string;
  deletedAt?: string;
  replyToId?: string;
  reactions?: ReactionSummary[];
  status: ChatDeliveryStatus;
  errorMessage?: string;
  variant?: "friend" | "pm";
  seq?: number;
  clientMsgId?: string;
  recipientIdentity?: string;
}

export interface ChatMessageGroupItem {
  entry: ChatMessageEntry;
  showTimestamp: boolean;
  timeLabel: string;
  position: BubblePosition;
  showsTail: boolean;
  effectiveShowsTail: boolean;
  isLatestSentOutgoing: boolean;
}

export interface ChatMessageGroup {
  key: string;
  kind: "chat" | "system";
  senderId: string;
  senderName: string;
  isSelf: boolean;
  timeSeparatorLabel: string | null;
  items: ChatMessageGroupItem[];
}

export interface ParticipantAudioPreference {
  gain: number;
  muted: boolean;
  /** Persisted per-(server, remote_user) manual split preference (`Independent Track` vs `Server Mix`). */
  split?: boolean;
  /** `true` when at least one enabled local FX plugin is attached to `remoteUser:<id>`. */
  hasLocalFx?: boolean;
}

export interface PreconnectServerStatus {
  url: string;
  rttMs: number | null;
  activeUsers: number | null;
  maxUsers: number | null;
  probing: boolean;
  failed: boolean;
  rateLimited: boolean;
}

export interface WebAppViewState {
  theme: ThemePreference;
  serverUrl: string;
  displayName: string;
  identity: string;
  activeJoinTokenIdentity: string | null;
  accountSummary: AccountSummary | null;
  restoredAccountSummary: AccountSummary | null;
  preconnectAuthMode: PreconnectAuthMode;
  keepSignedInThisSession: boolean;
  directMessageRequiresAccount: boolean;
  accountAuthModalOpen: boolean;
  accountAuthInitialMode: AccountAuthMode | null;
  inviteChannelId: string | null;
  inviteChannelName: string | null;
  serverInfo: ServerInfo | null;
  serverRttMs: number | null;
  preconnectStatus: PreconnectServerStatus | null;
  eventStreamState: "idle" | "connecting" | "open" | "reconnecting" | "closed";
  serverConnected: boolean;
  serverConnecting: boolean;
  serverError: string | null;
  channels: Channel[];
  participants: PresenceParticipant[];
  selectedChannelId: string | null;
  joinedChannelId: string | null;
  joinedRoomName: string | null;
  channelSwitch: ChannelSwitchState;
  connectionState: WebConnectionState;
  isMuted: boolean;
  isDeafened: boolean;
  transmitMode: WebTransmitMode;
  isPttPressed: boolean;
  isRecording: boolean;
  e2eeEnabled: boolean;
  connectionQuality: MediaConnectionQuality;
  activeSpeakerIds: string[];
  isLocalSpeaking: boolean;
  localGateOpen: boolean;
  isLocalProcessorActive: boolean;
  qos: MediaQoSSnapshot | null;
  channelQuery: string;
  collapsedChannelIds: string[];
  messagesByChannel: Record<string, ChatMessageEntry[]>;
  directMessagesByPeer: Record<string, ChatMessageEntry[]>;
  directConversations: DirectConversation[];
  activeDirectPeer: string | null;
  activeDirectPeerDisplayName: string | null;
  directSectionCollapsed: boolean;
  readCursorsByChannel: Record<string, ReadCursor[]>;
  directReadCursorsByPeer: Record<string, DirectReadCursor>;
  directPeerReceiptsByPeer: Record<string, PeerReadReceipt>;
  unreadCountByChannel: Record<string, number>;
  mentionUnreadCountByChannel: Record<string, number>;
  unreadCountByPeer: Record<string, number>;
  ignoredIdentities: string[];
  notifyChatMention: boolean;
  socialAliasesByIdentity?: Record<string, string>;
  typingParticipantsByChannel?: Record<string, string[]>;
  typingByChannel?: Record<string, TypingParticipantEntry[]>;
  typingByDirectPeer?: Record<string, TypingParticipantEntry[]>;
  attachmentsById: Record<string, Attachment>;
  originalDownloadStatesById: Record<string, OriginalDownloadState>;
  attachmentCacheEpoch: number;
  pendingAttachmentsByChannel: Record<string, PendingAttachmentState[]>;
  participantAudio: Record<string, ParticipantAudioPreference>;
  audioMix: DownlinkAudioMixState;
  remoteUserFxByIdentity: Record<string, RemoteUserFxPlugin[]>;
  workspacePage: WorkspacePage;
  preferencesOpen: boolean;
  preferencesTab: PreferencesTab;
  selectedMixerTrackId: MixerTrackId;
  audioPrefs: AudioPreferencesState;
  localMicPreview: LocalMicPreviewState;
  mixerTracks: MixerTrackState[];
  loopback: LoopbackStateSnapshot;
  liveStreamsByChannel: Record<string, LiveStream[]>;
  liveConfigByChannel: Record<string, LiveChannelConfig>;
  canModerateParticipants: boolean;
  activeVoiceNodeId: string | null;
  activeVoiceNodeRegion: string | null;
  activeStreamNodeId: string | null;
  activeStreamNodeRegion: string | null;
  activeLiveRoomName: string | null;
  isStreamRoomSplit: boolean;
  splitStreamStatus: SplitStreamRoomStatus;
  splitStreamError: string | null;
  mediaNodes: MediaNodeSummary[];
  mediaNodesLoading: boolean;
  mediaNodesError: string | null;
  watchedStreamId: string | null;
  subscribedStreamIds: string[];
  autoWatchLive: boolean;
  isScreenSharing: boolean;
  screenSharePreset: ScreenSharePreset;
  screenShareAudioEnabled: boolean;
  streamAudioById: Record<string, StreamAudioState>;
  goLiveModalOpen: boolean;
  goLiveTab: GoLiveTab;
  ephemeralWhipSession: EphemeralWhipSession | null;
  videoQosByTrackSid: Record<string, VideoQoSSnapshot>;
  update: WebUpdateCheckState;
  toasts: ToastNotice[];
}

export const SPLIT_DEACTIVATE_WIDTH_PX = 602;
export const SPLIT_ACTIVATE_WIDTH_PX = 626;
export const MIXER_SIDEBAR_BREAKPOINT_PX = 680;
export const CHAT_AUTO_SCROLL_THRESHOLD_PX = 24;
export const CHAT_SCROLL_TO_BOTTOM_REVEAL_THRESHOLD_PX = 120;
/** Allowance for the newest row before the reveal threshold starts counting. */
export const CHAT_LATEST_ROW_ALLOWANCE_PX = 32;
export const CHAT_SCROLL_TO_BOTTOM_HIDE_THRESHOLD_PX = CHAT_AUTO_SCROLL_THRESHOLD_PX;
export const CHAT_SCROLL_TO_BOTTOM_SHOW_THRESHOLD_PX =
  CHAT_LATEST_ROW_ALLOWANCE_PX + CHAT_SCROLL_TO_BOTTOM_REVEAL_THRESHOLD_PX;
/** Mirrors Apple `MumboChatStyle.autoFoldMessageWindow` / `autoFoldIdleDelaySeconds`. */
export const CHAT_AUTO_FOLD_MESSAGE_WINDOW = 50;
export const CHAT_AUTO_FOLD_IDLE_DELAY_MS = 15_000;

export interface ScrollViewportMetrics {
  scrollHeight: number;
  scrollTop: number;
  clientHeight: number;
}

/**
 * Computes quantized whole-pixel distance from the bottom of a scroll container.
 * Returns `0` when inputs are non-finite, unmeasured, or content fits cleanly
 * inside the visible viewport (`scrollHeight <= clientHeight + 1`).
 */
export function computeScrollDistanceFromBottom(metrics: ScrollViewportMetrics): number {
  const { scrollHeight, scrollTop, clientHeight } = metrics;
  if (
    !Number.isFinite(scrollHeight) ||
    !Number.isFinite(scrollTop) ||
    !Number.isFinite(clientHeight) ||
    scrollHeight <= 0 ||
    clientHeight <= 0
  ) {
    return 0;
  }
  if (scrollHeight <= clientHeight + 1) {
    return 0;
  }
  const raw = Math.max(0, scrollHeight - scrollTop - clientHeight);
  const rounded = Math.round(raw);
  return rounded === 0 ? 0 : rounded;
}

export interface ResolveScrollToBottomOptions {
  /** Whether the jump-to-bottom button was already visible (enables deadband hysteresis). */
  currentlyShowing?: boolean;
  /** Whether the active timeline has at least one message. */
  hasMessages?: boolean;
  /** Whether the entire timeline fits inside the viewport without overflow. */
  contentFitsInViewport?: boolean;
  /** Override distance at/above which the button reveals (default `152 px`). */
  showThresholdPx?: number;
  /** Override distance at/below which the button hides (default `24 px`). */
  hideThresholdPx?: number;
}

/**
 * Bottom-lock and jump-to-latest visibility for a timeline scroll position
 * with explicit show/hide hysteresis matching Apple `MumboScrollBottomPolicy`.
 * - Empty timelines or content that fits within the viewport always auto-hide.
 * - While a programmatic jump to latest is animating, stays locked and hidden.
 * - `distance <= hideThreshold` hides immediately.
 * - `distance >= showThreshold` reveals the button.
 * - Distances inside `(hideThreshold, showThreshold)` preserve `currentlyShowing`.
 */
export function resolveScrollToBottomState(
  distancePx: number,
  isJumpingToLatest = false,
  options?: ResolveScrollToBottomOptions,
): { locked: boolean; showButton: boolean } {
  if (isJumpingToLatest) return { locked: true, showButton: false };
  if (options?.hasMessages === false || options?.contentFitsInViewport === true) {
    return { locked: true, showButton: false };
  }
  const safeDistance = Number.isFinite(distancePx) ? Math.max(0, distancePx) : 0;
  const hideThreshold =
    typeof options?.hideThresholdPx === "number" && Number.isFinite(options.hideThresholdPx)
      ? Math.max(0, options.hideThresholdPx)
      : CHAT_SCROLL_TO_BOTTOM_HIDE_THRESHOLD_PX;
  const showThreshold =
    typeof options?.showThresholdPx === "number" && Number.isFinite(options.showThresholdPx)
      ? Math.max(hideThreshold, options.showThresholdPx)
      : CHAT_SCROLL_TO_BOTTOM_SHOW_THRESHOLD_PX;
  const locked = safeDistance <= CHAT_AUTO_SCROLL_THRESHOLD_PX;
  let showButton: boolean;
  if (safeDistance <= hideThreshold) {
    showButton = false;
  } else if (safeDistance >= showThreshold) {
    showButton = true;
  } else {
    showButton = options?.currentlyShowing === true;
  }
  return { locked, showButton };
}

/** Whether centering a message in a timeline scrolls up far enough to unlock it from the bottom. */
export function centeringLeavesBottom(
  target: { top: number; height: number },
  container: { top: number; height: number },
  scrollTop: number,
): boolean {
  const scrollUpPx = container.top + container.height / 2 - (target.top + target.height / 2);
  return Math.min(scrollUpPx, scrollTop) > CHAT_AUTO_SCROLL_THRESHOLD_PX;
}

/** Splits the loaded timeline into folded older messages and the visible tail. */
export function foldTimelineEntries<T>(
  entries: readonly T[],
  windowLimit: number,
): { visible: readonly T[]; foldedCount: number } {
  const foldedCount = Math.max(0, entries.length - Math.max(1, windowLimit));
  return { visible: foldedCount > 0 ? entries.slice(foldedCount) : entries, foldedCount };
}

export function shouldScheduleAutoFold(options: {
  isLockedToBottom: boolean;
  isQuickLookOpen: boolean;
  windowLimit: number;
  entryCount: number;
}): boolean {
  return (
    options.isLockedToBottom &&
    !options.isQuickLookOpen &&
    options.windowLimit > CHAT_AUTO_FOLD_MESSAGE_WINDOW &&
    options.entryCount > CHAT_AUTO_FOLD_MESSAGE_WINDOW
  );
}
export const TOOLBAR_PILL_ORDER = Object.freeze(["deafen", "mute", "leave"] as const);
export const TOOLBAR_PILL_METRICS = Object.freeze({
  heightPx: 36,
  radiusPx: 18,
  slotWidthPx: 36,
  gapPx: 0,
});
export const CHAT_IMAGE_MAX_WIDTH_PX = 280;
export const CHAT_IMAGE_MAX_HEIGHT_PX = 240;
export const CHAT_IMAGE_FALLBACK_WIDTH_PX = 200;
export const CHAT_IMAGE_FALLBACK_HEIGHT_PX = 150;
export const CHAT_PENDING_IMAGE_MAX_WIDTH_PX = 84;
export const CHAT_PENDING_IMAGE_MAX_HEIGHT_PX = 58;
export const CHAT_IMAGE_MIN_TAP_PX = 44;
export const CHAT_OPTIMISTIC_TIMEOUT_MS = 15_000;
export const VOLUME_SNAP_TARGET = 1.0;
export const VOLUME_SNAP_TOLERANCE = 0.025;
export const VOLUME_MIN = 0.0;
export const VOLUME_MAX = 2.0;
export const SERVER_MIX_VOLUME_MAX = AUDIO_MIX_MAX_VOLUME;
export const VAD_MIN_GAP = 0.02;
export const VAD_HOLD_MIN_MS = 0;
export const VAD_HOLD_MAX_MS = 300;
export const TOAST_SYSTEM_DURATION_MS = 3_000;
export const TOAST_CHAT_DURATION_MS = 6_000;

/**
 * Logarithmic dBFS metering & VAD scaling constants matching Apple `MumboAudioDSPHelpers`:
 * `[-60.0 dBFS, 0.0 dBFS] -> [0.0, 1.0]` (`0 dBFS -> 100%`).
 */
export const METER_FLOOR_DBFS = -60.0;
export const METER_CEILING_DBFS = 0.0;
export const MIN_LOG_AMPLITUDE = 1e-6;
/** Version marker for persisted VAD thresholds (`2` = log `[-60, 0] dBFS` scale). */
export const VAD_THRESHOLD_SCALE_VERSION = 2;
/** Default lower ("Silence Below") threshold: `-45 dBFS`. */
export const DEFAULT_VAD_LOWER_THRESHOLD = 0.25;
/** Default upper ("Speech Above") threshold: `-30 dBFS`. */
export const DEFAULT_VAD_UPPER_THRESHOLD = 0.50;
export const AUDIO_PREFS_STORAGE_KEY = "mumbo.web.audioPrefs.v1";
export const PARTICIPANT_AUDIO_PREFS_STORAGE_KEY = "mumbo.web.participantAudioPrefs.v1";

/**
 * Converts a normalized `[0.0, 1.0]` meter/VAD level to dBFS in `[-60.0, 0.0]`.
 * Non-finite inputs sanitize safely to `-60.0 dBFS`.
 */
export function normalizedToDbfs(normalized: number): number {
  if (!Number.isFinite(normalized)) return METER_FLOOR_DBFS;
  const clamped = Math.max(0, Math.min(1, normalized));
  return METER_FLOOR_DBFS + clamped * (METER_CEILING_DBFS - METER_FLOOR_DBFS);
}

/**
 * Converts a dBFS value in `[-60.0, 0.0]` to the normalized `[0.0, 1.0]` scale.
 * Non-finite inputs sanitize safely to `0.0`.
 */
export function dbfsToNormalized(dbfs: number): number {
  if (!Number.isFinite(dbfs)) return 0;
  return Math.max(
    0,
    Math.min(1, (dbfs - METER_FLOOR_DBFS) / (METER_CEILING_DBFS - METER_FLOOR_DBFS)),
  );
}

/**
 * Converts a linear amplitude (`[0.0, 1.0]`) onto the normalized logarithmic dBFS
 * scale covering `[-60.0 dBFS, 0.0 dBFS]`.
 */
export function amplitudeToNormalizedDbfs(amplitude: number): number {
  if (!Number.isFinite(amplitude) || amplitude <= 0) return 0;
  const clamped = Math.max(MIN_LOG_AMPLITUDE, Math.min(1, amplitude));
  const dbfs = 20 * Math.log10(clamped);
  return dbfsToNormalized(dbfs);
}

/**
 * Combines linear RMS and peak amplitudes into a responsive logarithmic dBFS
 * display meter value in `[0.0, 1.0]`.
 */
export function displayMeterLevelDbfs(rms: number, peak: number): number {
  const safeRms = Number.isFinite(rms) ? Math.max(0, Math.min(1, rms)) : 0;
  const safePeak = Number.isFinite(peak) ? Math.max(0, Math.min(1, peak)) : 0;
  return amplitudeToNormalizedDbfs(Math.max(safeRms, safePeak));
}

/**
 * Formats a normalized `[0.0, 1.0]` meter or VAD threshold level as dBFS.
 */
export function formattedDbfs(
  normalized: number,
  options: { showInfinityAtFloor?: boolean } = {},
): string {
  const clamped = Number.isFinite(normalized) ? Math.max(0, Math.min(1, normalized)) : 0;
  if (options.showInfinityAtFloor && clamped <= 0) {
    return "-∞ dBFS";
  }
  const db = Math.round(normalizedToDbfs(clamped));
  return `${db === 0 ? 0 : db} dBFS`;
}

export const DEFAULT_AUDIO_PREFERENCES: Readonly<AudioPreferencesState> = Object.freeze({
  inputDeviceId: null,
  outputDeviceId: null,
  inputGain: 1.0,
  vadLowerThreshold: DEFAULT_VAD_LOWER_THRESHOLD,
  vadUpperThreshold: DEFAULT_VAD_UPPER_THRESHOLD,
  vadSilenceHoldMs: 120,
  outputVolume: 1.0,
  audioBitrateBps: DEFAULT_VOICE_BITRATE_BPS,
  hiResAudioEnabled: false,
  autoGainControlEnabled: true,
  downlinkAudioMode: "mixed",
  vadThresholdScaleVersion: VAD_THRESHOLD_SCALE_VERSION,
});

function resolveDefaultStorage(): StorageLike | null {
  try {
    const ls = (globalThis as { localStorage?: StorageLike }).localStorage;
    if (ls && typeof ls.getItem === "function" && typeof ls.setItem === "function") {
      return ls;
    }
  } catch {
    // Ignore storage access errors in restricted environments.
  }
  return null;
}

/**
 * Loads persisted audio preferences and migrates legacy unversioned linear VAD
 * thresholds cleanly to the logarithmic `[-60, 0] dBFS` defaults (`-45 / -30 dBFS`).
 */
export function loadAudioPreferences(
  storage: StorageLike | null = resolveDefaultStorage(),
): AudioPreferencesState {
  if (!storage) return { ...DEFAULT_AUDIO_PREFERENCES };
  let raw: string | null = null;
  try {
    raw = storage.getItem(AUDIO_PREFS_STORAGE_KEY);
  } catch {
    return { ...DEFAULT_AUDIO_PREFERENCES };
  }
  if (!raw) return { ...DEFAULT_AUDIO_PREFERENCES };

  try {
    const parsed = JSON.parse(raw) as Partial<AudioPreferencesState>;
    const savedVersion =
      typeof parsed.vadThresholdScaleVersion === "number" &&
      Number.isFinite(parsed.vadThresholdScaleVersion)
        ? parsed.vadThresholdScaleVersion
        : 0;
    const hadLegacyThresholds =
      typeof parsed.vadLowerThreshold === "number" ||
      typeof parsed.vadUpperThreshold === "number";

    let vadLowerThreshold = DEFAULT_AUDIO_PREFERENCES.vadLowerThreshold;
    let vadUpperThreshold = DEFAULT_AUDIO_PREFERENCES.vadUpperThreshold;
    let needsSave = false;

    if (savedVersion < VAD_THRESHOLD_SCALE_VERSION) {
      vadLowerThreshold = DEFAULT_VAD_LOWER_THRESHOLD;
      vadUpperThreshold = DEFAULT_VAD_UPPER_THRESHOLD;
      needsSave = hadLegacyThresholds;
    } else {
      const clamped = clampVadThresholds(
        typeof parsed.vadLowerThreshold === "number"
          ? parsed.vadLowerThreshold
          : DEFAULT_VAD_LOWER_THRESHOLD,
        typeof parsed.vadUpperThreshold === "number"
          ? parsed.vadUpperThreshold
          : DEFAULT_VAD_UPPER_THRESHOLD,
      );
      vadLowerThreshold = clamped.lower;
      vadUpperThreshold = clamped.upper;
    }

    const inputDeviceId = isSystemDefaultDeviceId(parsed.inputDeviceId)
      ? null
      : parsed.inputDeviceId!.trim();
    const outputDeviceId = isSystemDefaultDeviceId(parsed.outputDeviceId)
      ? null
      : parsed.outputDeviceId!.trim();

    const loaded: AudioPreferencesState = {
      inputDeviceId,
      outputDeviceId,
      inputGain: snapVolumeGain(
        typeof parsed.inputGain === "number" ? parsed.inputGain : DEFAULT_AUDIO_PREFERENCES.inputGain,
      ),
      vadLowerThreshold,
      vadUpperThreshold,
      vadSilenceHoldMs: clampSilenceHoldMs(
        typeof parsed.vadSilenceHoldMs === "number"
          ? parsed.vadSilenceHoldMs
          : DEFAULT_AUDIO_PREFERENCES.vadSilenceHoldMs,
      ),
      outputVolume: snapVolumeGain(
        typeof parsed.outputVolume === "number"
          ? parsed.outputVolume
          : DEFAULT_AUDIO_PREFERENCES.outputVolume,
      ),
      audioBitrateBps: clampBitrateBps(
        typeof parsed.audioBitrateBps === "number"
          ? parsed.audioBitrateBps
          : DEFAULT_VOICE_BITRATE_BPS,
      ),
      hiResAudioEnabled:
        typeof parsed.hiResAudioEnabled === "boolean" ? parsed.hiResAudioEnabled : false,
      autoGainControlEnabled:
        typeof parsed.autoGainControlEnabled === "boolean" ? parsed.autoGainControlEnabled : true,
      downlinkAudioMode:
        parsed.downlinkAudioMode === "direct" ? "direct" : "mixed",
      vadThresholdScaleVersion: VAD_THRESHOLD_SCALE_VERSION,
    };

    if (needsSave) {
      saveAudioPreferences(loaded, storage);
    }
    return loaded;
  } catch {
    return { ...DEFAULT_AUDIO_PREFERENCES };
  }
}

export function saveAudioPreferences(
  prefs: AudioPreferencesState,
  storage: StorageLike | null = resolveDefaultStorage(),
): void {
  if (!storage) return;
  try {
    const normalized: AudioPreferencesState = {
      ...prefs,
      audioBitrateBps: clampBitrateBps(prefs.audioBitrateBps),
      downlinkAudioMode: prefs.downlinkAudioMode === "direct" ? "direct" : "mixed",
      vadThresholdScaleVersion: VAD_THRESHOLD_SCALE_VERSION,
    };
    storage.setItem(AUDIO_PREFS_STORAGE_KEY, JSON.stringify(normalized));
  } catch {
    // Ignore quota / restricted storage errors.
  }
}

interface PersistedParticipantAudioEntry {
  gain: number;
  muted: boolean;
  split?: boolean;
}

export function normalizeServerPreferenceScopeKey(serverUrl: string | null | undefined): string {
  const normalized = normalizePreconnectServerUrl(serverUrl);
  if (normalized) return normalized;
  return typeof serverUrl === "string" ? serverUrl.trim().toLowerCase().replace(/\/+$/, "") : "";
}

/**
 * Loads persisted per-`(server, remote_user)` volume (`0.0..3.0`), local mute,
 * and manual split choices across channels and reconnects.
 */
export function loadPersistedParticipantAudioMap(
  serverUrl: string,
  storage: StorageLike | null = resolveDefaultStorage(),
): Record<string, ParticipantAudioPreference> {
  const scopeKey = normalizeServerPreferenceScopeKey(serverUrl);
  if (!storage || !scopeKey) return {};
  let raw: string | null = null;
  try {
    raw = storage.getItem(PARTICIPANT_AUDIO_PREFS_STORAGE_KEY);
  } catch {
    return {};
  }
  if (!raw) return {};

  try {
    const parsed = JSON.parse(raw) as Record<string, unknown>;
    if (!parsed || typeof parsed !== "object" || Array.isArray(parsed)) return {};
    const scoped = parsed[scopeKey];
    if (!scoped || typeof scoped !== "object" || Array.isArray(scoped)) return {};
    const out: Record<string, ParticipantAudioPreference> = {};
    for (const [identity, entryRaw] of Object.entries(scoped as Record<string, unknown>)) {
      if (!isValidAudioMixSpeakerKey(identity)) continue;
      if (!entryRaw || typeof entryRaw !== "object" || Array.isArray(entryRaw)) continue;
      const entry = entryRaw as Record<string, unknown>;
      const gain = snapParticipantVolumeGain(
        typeof entry.gain === "number" ? entry.gain : 1.0,
      );
      const muted = entry.muted === true;
      const split = entry.split === true;
      if (!muted && !split && Math.abs(gain - 1.0) < 1e-6) continue;
      out[identity] = {
        gain,
        muted,
        ...(split ? { split: true } : {}),
      };
    }
    return out;
  } catch {
    return {};
  }
}

/**
 * Persists per-`(server, remote_user)` volume, mute, and manual split preferences
 * (never persisting volatile tokens or `mumbo-mixer`).
 */
export function savePersistedParticipantAudioMap(
  serverUrl: string,
  map: Readonly<Record<string, ParticipantAudioPreference>>,
  storage: StorageLike | null = resolveDefaultStorage(),
): void {
  const scopeKey = normalizeServerPreferenceScopeKey(serverUrl);
  if (!storage || !scopeKey) return;
  try {
    let root: Record<string, Record<string, PersistedParticipantAudioEntry>> = {};
    const existingRaw = storage.getItem(PARTICIPANT_AUDIO_PREFS_STORAGE_KEY);
    if (existingRaw) {
      const parsed = JSON.parse(existingRaw) as unknown;
      if (parsed && typeof parsed === "object" && !Array.isArray(parsed)) {
        root = parsed as Record<string, Record<string, PersistedParticipantAudioEntry>>;
      }
    }
    const nextScoped: Record<string, PersistedParticipantAudioEntry> = {};
    for (const [identity, pref] of Object.entries(map)) {
      if (!isValidAudioMixSpeakerKey(identity)) continue;
      const gain = snapParticipantVolumeGain(pref.gain);
      const muted = Boolean(pref.muted);
      const split = pref.split === true;
      if (!muted && !split && Math.abs(gain - 1.0) < 1e-6) continue;
      nextScoped[identity] = {
        gain,
        muted,
        ...(split ? { split: true } : {}),
      };
    }
    if (Object.keys(nextScoped).length === 0) {
      delete root[scopeKey];
    } else {
      root[scopeKey] = nextScoped;
    }
    storage.setItem(PARTICIPANT_AUDIO_PREFS_STORAGE_KEY, JSON.stringify(root));
  } catch {
    // Ignore quota / restricted storage errors.
  }
}

export const INITIAL_LOCAL_MIC_PREVIEW_STATE: Readonly<LocalMicPreviewState> = Object.freeze({
  status: "idle",
  active: false,
  rms: 0,
  peak: 0,
  level: 0,
  gateOpen: false,
  permissionError: null,
  inputDevices: [],
  outputDevices: [],
});

export const DEFAULT_MIXER_TRACKS: readonly MixerTrackState[] = Object.freeze([
  {
    id: "in",
    badge: "IN",
    name: "Input",
    role: "Local microphone capture",
    sendRoute: "IN → MON · M1 · M2",
    gain: 1.0,
    muted: false,
    bypassed: false,
  },
  {
    id: "mon",
    badge: "MON",
    name: "Monitor",
    role: "Local headphone monitor bus",
    sendRoute: "MON → Local Output",
    gain: 1.0,
    muted: false,
    bypassed: false,
  },
  {
    id: "m1",
    badge: "M1",
    name: "Main Mix",
    role: "Primary voice processing bus",
    sendRoute: "M1 → Main Bus",
    gain: 1.0,
    muted: false,
    bypassed: false,
  },
  {
    id: "m2",
    badge: "M2",
    name: "Aux Mix",
    role: "Secondary auxiliary bus",
    sendRoute: "M2 → Aux Bus",
    gain: 1.0,
    muted: false,
    bypassed: false,
  },
]);

export function clampVadThresholds(
  rawLower: number,
  rawUpper: number,
): { lower: number; upper: number } {
  const lowerBase = Number.isFinite(rawLower) ? rawLower : DEFAULT_AUDIO_PREFERENCES.vadLowerThreshold;
  const upperBase = Number.isFinite(rawUpper) ? rawUpper : DEFAULT_AUDIO_PREFERENCES.vadUpperThreshold;
  const lower = Math.max(0, Math.min(1 - VAD_MIN_GAP, Math.round(lowerBase * 100) / 100));
  const minUpper = Math.round((lower + VAD_MIN_GAP) * 100) / 100;
  const upper = Math.max(minUpper, Math.min(1, Math.round(upperBase * 100) / 100));
  return { lower, upper };
}

export function clampSilenceHoldMs(rawMs: number): number {
  if (!Number.isFinite(rawMs)) return DEFAULT_AUDIO_PREFERENCES.vadSilenceHoldMs;
  const clamped = Math.max(VAD_HOLD_MIN_MS, Math.min(VAD_HOLD_MAX_MS, rawMs));
  return Math.round(clamped / 10) * 10;
}

export function computeMixerTrackDisplayLevel(
  track: Pick<MixerTrackState, "gain" | "muted" | "bypassed">,
  inputLevel: number,
): number {
  if (track.muted || !Number.isFinite(inputLevel) || inputLevel <= 0) return 0;
  const effectiveGain = track.bypassed ? 1 : snapVolumeGain(track.gain);
  return Math.max(0, Math.min(1, Math.round(inputLevel * effectiveGain * 1000) / 1000));
}

export const INITIAL_WEB_APP_STATE: WebAppViewState = {
  theme: "system",
  serverUrl: "http://127.0.0.1:8080",
  displayName: "",
  identity: "",
  activeJoinTokenIdentity: null,
  accountSummary: null,
  restoredAccountSummary: null,
  preconnectAuthMode: "guest",
  keepSignedInThisSession: false,
  directMessageRequiresAccount: false,
  accountAuthModalOpen: false,
  accountAuthInitialMode: null,
  inviteChannelId: null,
  inviteChannelName: null,
  serverInfo: null,
  serverRttMs: null,
  preconnectStatus: null,
  eventStreamState: "idle",
  serverConnected: false,
  serverConnecting: false,
  serverError: null,
  channels: [],
  participants: [],
  selectedChannelId: null,
  joinedChannelId: null,
  joinedRoomName: null,
  channelSwitch: { ...INITIAL_CHANNEL_SWITCH_STATE },
  connectionState: { status: "disconnected" },
  isMuted: false,
  isDeafened: false,
  transmitMode: "vad",
  isPttPressed: false,
  isRecording: false,
  e2eeEnabled: false,
  connectionQuality: "unknown",
  activeSpeakerIds: [],
  isLocalSpeaking: false,
  localGateOpen: false,
  isLocalProcessorActive: true,
  qos: null,
  channelQuery: "",
  collapsedChannelIds: [],
  messagesByChannel: {},
  directMessagesByPeer: {},
  directConversations: [],
  activeDirectPeer: null,
  activeDirectPeerDisplayName: null,
  directSectionCollapsed: false,
  readCursorsByChannel: {},
  directReadCursorsByPeer: {},
  directPeerReceiptsByPeer: {},
  unreadCountByChannel: {},
  mentionUnreadCountByChannel: {},
  unreadCountByPeer: {},
  ignoredIdentities: [],
  notifyChatMention: true,
  typingByChannel: {},
  typingByDirectPeer: {},
  attachmentsById: {},
  originalDownloadStatesById: {},
  attachmentCacheEpoch: 0,
  pendingAttachmentsByChannel: {},
  participantAudio: {},
  audioMix: { ...INITIAL_DOWNLINK_AUDIO_MIX_STATE },
  remoteUserFxByIdentity: {},
  workspacePage: "channels",
  preferencesOpen: false,
  preferencesTab: "general",
  selectedMixerTrackId: "in",
  audioPrefs: { ...DEFAULT_AUDIO_PREFERENCES },
  localMicPreview: { ...INITIAL_LOCAL_MIC_PREVIEW_STATE, inputDevices: [], outputDevices: [] },
  mixerTracks: DEFAULT_MIXER_TRACKS.map((t) => ({ ...t })),
  loopback: { ...INITIAL_LOOPBACK_STATE },
  liveStreamsByChannel: {},
  liveConfigByChannel: {},
  canModerateParticipants: false,
  activeVoiceNodeId: null,
  activeVoiceNodeRegion: null,
  activeStreamNodeId: null,
  activeStreamNodeRegion: null,
  activeLiveRoomName: null,
  isStreamRoomSplit: false,
  splitStreamStatus: "disconnected",
  splitStreamError: null,
  mediaNodes: [],
  mediaNodesLoading: false,
  mediaNodesError: null,
  watchedStreamId: null,
  subscribedStreamIds: [],
  autoWatchLive: false,
  isScreenSharing: false,
  screenSharePreset: "1080p60",
  screenShareAudioEnabled: false,
  streamAudioById: {},
  goLiveModalOpen: false,
  goLiveTab: "screen_share",
  ephemeralWhipSession: null,
  videoQosByTrackSid: {},
  update: createInitialWebUpdateState(getRuntimeWebVersion()),
  toasts: [],
};

/**
 * Classifies RTT latency per docs/ui-reference/neomumble/design-tokens.md §3.2:
 * green <= 125ms, yellow 126-250ms, red > 250ms.
 */
export function classifyLatencyTone(rttMs: number | null | undefined): LatencyTone {
  if (typeof rttMs !== "number" || !Number.isFinite(rttMs) || rttMs < 0) {
    return "unknown";
  }
  if (rttMs <= 125) return "good";
  if (rttMs <= 250) return "warn";
  return "bad";
}

export function isChannelFull(channel: Pick<Channel, "max_users">, userCount: number): boolean {
  return channel.max_users > 0 && userCount >= channel.max_users;
}

/**
 * Canonicalizes a server URL for pre-connect status probing per
 * docs/ui-reference/welcome-server-status/README.md §5.2:
 * lowercase scheme/host, strip default ports (80/443), trim trailing slashes,
 * preserve non-default ports and path prefixes, reject non-http(s) / missing host /
 * embedded userinfo, and strip query strings & fragments.
 */
export function normalizePreconnectServerUrl(rawUrl: string | null | undefined): string | null {
  if (typeof rawUrl !== "string") return null;
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;
  let parsed: URL;
  try {
    parsed = new URL(trimmed);
  } catch {
    return null;
  }
  const protocol = parsed.protocol.toLowerCase();
  if (protocol !== "http:" && protocol !== "https:") return null;
  if (!parsed.hostname) return null;
  if (parsed.username || parsed.password) return null;
  const isDefaultPort =
    !parsed.port ||
    (protocol === "http:" && parsed.port === "80") ||
    (protocol === "https:" && parsed.port === "443");
  const portSuffix = isDefaultPort ? "" : `:${parsed.port}`;
  const path = parsed.pathname.replace(/\/+$/, "");
  return `${protocol}//${parsed.hostname.toLowerCase()}${portSuffix}${path}`;
}

/**
 * Formats the pre-connect server online user count pill matching Apple
 * `MumboPublicStatus.formattedOnlineUsersBadge`:
 * returns `null` when `activeUsers` is absent (never fabricates `"0"`),
 * `"0"` when `activeUsers === 0` and unlimited, `"N"` when `maxUsers <= 0`,
 * and `"N/Max"` when `maxUsers > 0`.
 */
export function formatServerUserCountLabel(
  activeUsers: number | null | undefined,
  maxUsers: number | null | undefined,
): string | null {
  if (typeof activeUsers !== "number" || !Number.isFinite(activeUsers)) {
    return null;
  }
  const safe = Math.max(0, Math.floor(activeUsers));
  if (typeof maxUsers === "number" && Number.isFinite(maxUsers)) {
    const safeMax = Math.floor(maxUsers);
    if (safeMax > 0) {
      return `${safe}/${safeMax}`;
    }
  }
  return `${safe}`;
}

/**
 * Accessible label matching Apple `MumboPublicStatus.formattedOnlineUsersAccessibilityLabel`.
 */
export function formatServerUserCountAriaLabel(
  activeUsers: number | null | undefined,
  maxUsers: number | null | undefined,
): string | null {
  if (typeof activeUsers !== "number" || !Number.isFinite(activeUsers)) {
    return null;
  }
  const safe = Math.max(0, Math.floor(activeUsers));
  if (typeof maxUsers === "number" && Number.isFinite(maxUsers)) {
    const safeMax = Math.floor(maxUsers);
    if (safeMax > 0) {
      return `${safe} of ${safeMax} online`;
    }
  }
  return `${safe} online`;
}

/**
 * Returns `true` only when server reports finite capacity (`maxUsers > 0`)
 * and `activeUsers >= maxUsers`. Unlimited servers are never marked full.
 */
export function isServerCapacityFull(
  activeUsers: number | null | undefined,
  maxUsers: number | null | undefined,
): boolean {
  if (
    typeof activeUsers !== "number" ||
    !Number.isFinite(activeUsers) ||
    typeof maxUsers !== "number" ||
    !Number.isFinite(maxUsers)
  ) {
    return false;
  }
  const safeMax = Math.floor(maxUsers);
  if (safeMax <= 0) return false;
  return Math.max(0, Math.floor(activeUsers)) >= safeMax;
}

/**
 * Applies the NeoMumble magnetic snap at 100% gain (|v - 1.0| <= 0.025 -> 1.0)
 * while clamping to livekit-transport.ts RemoteTrackAudioMixer bounds [0.0, 2.0] by default.
 * Pass `maxGain = SERVER_MIX_VOLUME_MAX` (3.0) for server-mixed per-participant gain.
 */
export function snapVolumeGain(raw: number, maxGain = VOLUME_MAX): number {
  if (!Number.isFinite(raw)) return VOLUME_SNAP_TARGET;
  const effectiveMax = Number.isFinite(maxGain) && maxGain >= VOLUME_MIN ? maxGain : VOLUME_MAX;
  const clamped = Math.max(VOLUME_MIN, Math.min(effectiveMax, raw));
  if (Math.abs(clamped - VOLUME_SNAP_TARGET) <= VOLUME_SNAP_TOLERANCE) {
    return VOLUME_SNAP_TARGET;
  }
  return Math.round(clamped * 100) / 100;
}

/**
 * Snaps per-participant volume with magnetic 100% detent and server-mixed `0.0..3.0` bounds.
 */
export function snapParticipantVolumeGain(
  raw: number,
  maxGain = SERVER_MIX_VOLUME_MAX,
): number {
  return snapVolumeGain(raw, maxGain);
}

export type DownlinkAudioPickerDisabledReason =
  | "e2ee"
  | "server_unsupported"
  | "mixer_unavailable";

export interface DownlinkAudioPickerViewState {
  isEnabled: boolean;
  displayMode: DownlinkAudioMode;
  disabledReason: DownlinkAudioPickerDisabledReason | null;
  footnote: string;
  isModeSwitchInFlight: boolean;
}

export const AUDIO_MIX_UI_COPY = Object.freeze({
  downlinkAudioTitle: "Downlink Audio",
  downlinkAudioModeLabel: "Downlink Audio Mode",
  serverMixedOption: "Server Mixed (Default)",
  directPerUserOption: "Direct Per-User",
  serverMixBadge: "Server Mix",
  splitTrackBadge: "Split Track · Local FX",
  independentTrackOption: "Independent Track",
  splitTrackAction: "Split Track",
  returnToServerMixAction: "Return to Server Mix",
  switchToServerMixedAction: "Switch to Server Mixed",
  perUserRoutingLabel: "Per-User Audio Routing",
  autoSplitFxCaption: "Split from server mix to apply local effects",
  directClientOverrideHint:
    "Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users.",
  e2eeFootnote: "End-to-end encrypted channels always use Direct Per-User audio.",
  serverUnsupportedFootnote: "This server does not advertise server-side audio mixing.",
  mixerUnavailableFootnote:
    "Server mixer is currently unavailable. Falling back to Direct Per-User audio.",
  mixedEnabledFootnote:
    "Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out.",
  directEnabledFootnote:
    "Subscribes to each remote speaker independently. Switches live in-room without reconnecting.",
  disableLocalFxToReturnFootnote:
    "Disable or remove local effects to return to Server Mix.",
  trackInServerMixFxNote:
    "Track is in Server Mix — local effects apply once split out.",
  switchingDownlinkModeLabel: "Switching downlink mode…",
  remoteUsersSectionLabel: "Remote Users",
});

/**
 * Resolves the Preferences -> Audio `Downlink Audio Mode` picker state strictly in the
 * 5-row precedence order documented in `docs/ui-reference/server-mixed-audio-splitout/README.md` §3.1.
 */
export function resolveDownlinkAudioPickerState(input: {
  preferredMode: DownlinkAudioMode;
  audioMix: DownlinkAudioMixState;
  isE2EEChannel: boolean;
  isConnectedToServer: boolean;
  serverSupportsAudioMix: boolean;
  isInVoiceChannel: boolean;
}): DownlinkAudioPickerViewState {
  const {
    preferredMode,
    audioMix,
    isE2EEChannel,
    isConnectedToServer,
    serverSupportsAudioMix,
    isInVoiceChannel,
  } = input;

  if (isE2EEChannel || audioMix.isE2EEChannel || audioMix.reason === "e2ee") {
    return {
      isEnabled: false,
      displayMode: "direct",
      disabledReason: "e2ee",
      footnote: AUDIO_MIX_UI_COPY.e2eeFootnote,
      isModeSwitchInFlight: false,
    };
  }

  if (isConnectedToServer && !serverSupportsAudioMix && !audioMix.serverSupportsAudioMix) {
    return {
      isEnabled: false,
      displayMode: "direct",
      disabledReason: "server_unsupported",
      footnote: AUDIO_MIX_UI_COPY.serverUnsupportedFootnote,
      isModeSwitchInFlight: false,
    };
  }

  if (isInVoiceChannel && (!audioMix.isMixerHealthy || audioMix.reason === "mixer_unavailable")) {
    return {
      isEnabled: false,
      displayMode: "direct",
      disabledReason: "mixer_unavailable",
      footnote: AUDIO_MIX_UI_COPY.mixerUnavailableFootnote,
      isModeSwitchInFlight: false,
    };
  }

  const normalizedMode = normalizeDownlinkAudioMode(preferredMode);
  return {
    isEnabled: true,
    displayMode: normalizedMode,
    disabledReason: null,
    footnote:
      normalizedMode === "mixed"
        ? AUDIO_MIX_UI_COPY.mixedEnabledFootnote
        : AUDIO_MIX_UI_COPY.directEnabledFootnote,
    isModeSwitchInFlight: audioMix.isModeSwitchInFlight,
  };
}

export type PerUserAudioMixInteractionMode =
  | "active_mixed"
  | "direct_client_override"
  | "disabled";

export interface PerUserAudioMixControlState {
  interactionMode: PerUserAudioMixInteractionMode;
  badgeKind: "server_mix" | "split_track";
  badgeLabel: string;
  isPending: boolean;
  isSplitActive: boolean;
  isManualSplit: boolean;
  hasLocalFx: boolean;
  canToggleSplit: boolean;
  toggleLabel: string;
  disabledReason: DownlinkAudioPickerDisabledReason | null;
  footnote: string | null;
  scopedError: string | null;
  showAutoSplitFxCaption: boolean;
  showSwitchToServerMixedAction: boolean;
}

/**
 * Resolves per-user audio-mix controls for `ParticipantAudioModal` and `AudioMixerPage`,
 * matching Apple's `MumboPerUserAudioMixControlState` (§3.2 of the UI reference).
 *
 * Crucially: on non-E2EE, mixer-capable channels where the user's own default is
 * `Direct Per-User` (`client_override`), the persisted per-user choice remains editable
 * alongside the explanatory hint and one-click `Switch to Server Mixed` button.
 */
export function resolvePerUserAudioMixControlState(input: {
  participantIdentity: string;
  preference: ParticipantAudioPreference | undefined;
  audioMix: DownlinkAudioMixState;
  preferredMode: DownlinkAudioMode;
  isE2EEChannel: boolean;
  isConnectedToServer: boolean;
  serverSupportsAudioMix: boolean;
  isInVoiceChannel: boolean;
}): PerUserAudioMixControlState {
  const {
    participantIdentity,
    preference,
    audioMix,
    preferredMode,
    isE2EEChannel,
    isConnectedToServer,
    serverSupportsAudioMix,
    isInVoiceChannel,
  } = input;

  const isManualSplit = preference?.split === true;
  const hasLocalFx = preference?.hasLocalFx === true;
  const isSplitFromCoordinator = audioMix.splitIdentities.includes(participantIdentity);
  const isPendingSpeaker = audioMix.pendingSplitIdentities.includes(participantIdentity);
  const scopedError = audioMix.failedSplitIdentities[participantIdentity] ?? null;

  // Hard-disabled conditions (ONLY E2EE / legacy server / unhealthy mixer).
  if (isE2EEChannel || audioMix.isE2EEChannel || audioMix.reason === "e2ee") {
    return {
      interactionMode: "disabled",
      badgeKind: "split_track",
      badgeLabel: AUDIO_MIX_UI_COPY.splitTrackBadge,
      isPending: false,
      isSplitActive: true,
      isManualSplit,
      hasLocalFx,
      canToggleSplit: false,
      toggleLabel: AUDIO_MIX_UI_COPY.splitTrackAction,
      disabledReason: "e2ee",
      footnote: AUDIO_MIX_UI_COPY.e2eeFootnote,
      scopedError: null,
      showAutoSplitFxCaption: false,
      showSwitchToServerMixedAction: false,
    };
  }

  if (isConnectedToServer && !serverSupportsAudioMix && !audioMix.serverSupportsAudioMix) {
    return {
      interactionMode: "disabled",
      badgeKind: "split_track",
      badgeLabel: AUDIO_MIX_UI_COPY.splitTrackBadge,
      isPending: false,
      isSplitActive: true,
      isManualSplit,
      hasLocalFx,
      canToggleSplit: false,
      toggleLabel: AUDIO_MIX_UI_COPY.splitTrackAction,
      disabledReason: "server_unsupported",
      footnote: AUDIO_MIX_UI_COPY.serverUnsupportedFootnote,
      scopedError: null,
      showAutoSplitFxCaption: false,
      showSwitchToServerMixedAction: false,
    };
  }

  if (isInVoiceChannel && (!audioMix.isMixerHealthy || audioMix.reason === "mixer_unavailable")) {
    return {
      interactionMode: "disabled",
      badgeKind: "split_track",
      badgeLabel: AUDIO_MIX_UI_COPY.splitTrackBadge,
      isPending: false,
      isSplitActive: true,
      isManualSplit,
      hasLocalFx,
      canToggleSplit: false,
      toggleLabel: AUDIO_MIX_UI_COPY.splitTrackAction,
      disabledReason: "mixer_unavailable",
      footnote: AUDIO_MIX_UI_COPY.mixerUnavailableFootnote,
      scopedError: null,
      showAutoSplitFxCaption: false,
      showSwitchToServerMixedAction: false,
    };
  }

  // Active Server Mixed mode.
  if (audioMix.effectiveMode === "mixed") {
    const isSplit = !isInVoiceChannel
      ? isManualSplit || hasLocalFx
      : isSplitFromCoordinator;
    const lockedByLocalFx = isSplit && hasLocalFx && !isManualSplit;
    const wantsReturnBlockedByFx = isSplit && hasLocalFx;
    return {
      interactionMode: "active_mixed",
      badgeKind: isSplit ? "split_track" : "server_mix",
      badgeLabel: isSplit ? AUDIO_MIX_UI_COPY.splitTrackBadge : AUDIO_MIX_UI_COPY.serverMixBadge,
      isPending: isPendingSpeaker,
      isSplitActive: isSplit,
      isManualSplit,
      hasLocalFx,
      canToggleSplit: !isPendingSpeaker && !(isSplit && wantsReturnBlockedByFx),
      toggleLabel: isSplit
        ? AUDIO_MIX_UI_COPY.returnToServerMixAction
        : AUDIO_MIX_UI_COPY.splitTrackAction,
      disabledReason: null,
      footnote: wantsReturnBlockedByFx
        ? AUDIO_MIX_UI_COPY.disableLocalFxToReturnFootnote
        : null,
      scopedError,
      showAutoSplitFxCaption: lockedByLocalFx || (isSplit && hasLocalFx),
      showSwitchToServerMixedAction: false,
    };
  }

  // Non-E2EE, mixer-capable channel currently in Direct Per-User (client_override):
  // keep persisted per-user choice editable + explanatory hint + one-click hot-switch.
  const isClientDirect =
    audioMix.reason === "client_override" ||
    normalizeDownlinkAudioMode(preferredMode) === "direct";
  if (isClientDirect) {
    return {
      interactionMode: "direct_client_override",
      badgeKind: "split_track",
      badgeLabel: AUDIO_MIX_UI_COPY.splitTrackBadge,
      isPending: audioMix.isModeSwitchInFlight,
      isSplitActive: true,
      isManualSplit,
      hasLocalFx,
      canToggleSplit: true,
      toggleLabel: isManualSplit
        ? AUDIO_MIX_UI_COPY.independentTrackOption
        : AUDIO_MIX_UI_COPY.serverMixBadge,
      disabledReason: null,
      footnote: AUDIO_MIX_UI_COPY.directClientOverrideHint,
      scopedError,
      showAutoSplitFxCaption: false,
      showSwitchToServerMixedAction: true,
    };
  }

  return {
    interactionMode: "disabled",
    badgeKind: "split_track",
    badgeLabel: AUDIO_MIX_UI_COPY.splitTrackBadge,
    isPending: false,
    isSplitActive: true,
    isManualSplit,
    hasLocalFx,
    canToggleSplit: false,
    toggleLabel: AUDIO_MIX_UI_COPY.splitTrackAction,
    disabledReason: "mixer_unavailable",
    footnote: AUDIO_MIX_UI_COPY.mixerUnavailableFootnote,
    scopedError: null,
    showAutoSplitFxCaption: false,
    showSwitchToServerMixedAction: false,
  };
}

export interface FormattedDownlinkAudioStats {
  primary: string;
  reasonLabel: string | null;
  reasonTone: "orange" | "secondary" | null;
}

/**
 * Formats live Connection Stats downlink audio readout matching Apple's
 * `MumboAudioMixStatsFormatter` (`docs/ui-reference/server-mixed-audio-splitout/README.md` §3.4).
 */
export function formatDownlinkAudioStats(
  audioMix: Pick<
    DownlinkAudioMixState,
    "effectiveMode" | "splitCount" | "directTrackCount" | "reason"
  >,
): FormattedDownlinkAudioStats {
  if (audioMix.effectiveMode === "mixed") {
    const safeSplit = Math.max(0, Math.floor(audioMix.splitCount));
    return {
      primary: `Mixed: 1 track (+${safeSplit} split)`,
      reasonLabel: null,
      reasonTone: null,
    };
  }

  const safeDirect = Math.max(0, Math.floor(audioMix.directTrackCount));
  const primary =
    safeDirect === 1 ? "Direct: 1 track" : `Direct: ${safeDirect} tracks`;

  const reason: AudioMixFallbackReason = audioMix.reason;
  switch (reason) {
    case "e2ee":
      return { primary, reasonLabel: "E2EE", reasonTone: "secondary" };
    case "mixer_unavailable":
      return { primary, reasonLabel: "Mixer Unavailable", reasonTone: "orange" };
    case "client_override":
      return { primary, reasonLabel: "Client Override", reasonTone: "secondary" };
    case "default":
      return { primary, reasonLabel: null, reasonTone: null };
    default: {
      const trimmed = typeof reason === "string" ? reason.trim() : "";
      return trimmed.length > 0
        ? { primary, reasonLabel: trimmed, reasonTone: "secondary" }
        : { primary, reasonLabel: null, reasonTone: null };
    }
  }
}

/**
 * Computes next split-view mode with hysteresis from ChannelView.swift:
 * deactivate below 602px, activate above 626px.
 */
export function computeSplitViewEnabled(widthPx: number, currentlySplit: boolean): boolean {
  if (!Number.isFinite(widthPx)) return currentlySplit;
  if (currentlySplit) {
    return widthPx >= SPLIT_DEACTIVATE_WIDTH_PX;
  }
  return widthPx > SPLIT_ACTIVATE_WIDTH_PX;
}

export function sanitizeIdentity(displayName: string, fallbackPrefix = "guest"): string {
  const cleaned = displayName
    .trim()
    .toLowerCase()
    .replace(/[^a-z0-9._-]+/g, "-")
    .replace(/^-+|-+$/g, "")
    .slice(0, 32);
  if (cleaned.length > 0) return cleaned;
  return `${fallbackPrefix}-${Math.random().toString(36).slice(2, 7)}`;
}

export function buildParticipantMapByChannel(
  participants: readonly PresenceParticipant[],
): Record<string, PresenceParticipant[]> {
  const map: Record<string, PresenceParticipant[]> = {};
  for (const participant of participants) {
    if (participant.hidden || isMixerServiceIdentity(participant.identity)) continue;
    const list = map[participant.channel_id] ?? [];
    list.push(participant);
    map[participant.channel_id] = list;
  }
  for (const list of Object.values(map)) {
    list.sort((a, b) => {
      const aName = (a.display_name || a.identity).toLowerCase();
      const bName = (b.display_name || b.identity).toLowerCase();
      if (aName !== bName) return aName < bName ? -1 : 1;
      return a.identity.localeCompare(b.identity);
    });
  }
  return map;
}

export function buildFilteredChannelTree(
  channels: Channel[],
  participants: readonly PresenceParticipant[],
  query: string,
): ChannelNode[] {
  const tree = buildChannelTree(channels);
  if (query.trim().length === 0) return tree;
  const termsByChannel: Record<string, string[]> = {};
  for (const participant of participants) {
    if (participant.hidden || isMixerServiceIdentity(participant.identity)) continue;
    const terms = termsByChannel[participant.channel_id] ?? [];
    terms.push(participant.display_name, participant.identity);
    termsByChannel[participant.channel_id] = terms;
  }
  return filterChannelTree(tree, query, termsByChannel);
}

/**
 * Checks whether a live stream is currently active/viewable in the channel tree badge & stage.
 */
export function isLiveStreamActive(stream: Pick<LiveStream, "status">): boolean {
  return stream.status === "live" || stream.status === "buffering";
}

/**
 * Returns active live streams (`status === "live" || "buffering"`) for a channel.
 */
export function getActiveLiveStreams(
  streams: readonly LiveStream[] | undefined,
): LiveStream[] {
  if (!streams || streams.length === 0) return [];
  return streams.filter(isLiveStreamActive);
}

/**
 * Returns the configured concurrency limit for a channel (minimum 1, default 2).
 */
export function getChannelMaxConcurrentStreams(
  config: LiveChannelConfig | undefined,
): number {
  const n = config?.maxConcurrentStreams;
  return typeof n === "number" && Number.isFinite(n) && n >= 1
    ? Math.floor(n)
    : DEFAULT_MAX_CONCURRENT_STREAMS;
}

/**
 * Zeroes secret fields on an ephemeral WHIP session object before discarding references.
 */
export function wipeEphemeralWhipSession(
  session: EphemeralWhipSession | null | undefined,
): null {
  if (session) {
    session.streamKey = "";
    session.whipUrl = "";
  }
  return null;
}

export function formatLivePresetLabel(preset: LiveStreamPreset | ScreenSharePreset | undefined): string {
  switch (preset) {
    case "bypass":
      return "Bypass";
    case "720p30":
      return "720p30";
    case "1080p60":
      return "1080p60";
    case "source":
      return "Source";
    default:
      return "Live";
  }
}

export function formatLiveStreamSourceTag(source: LiveStream["source"]): string {
  return source === "whip" ? "WHIP" : "SCREEN";
}

export const LIVE_STREAM_ERROR_MESSAGES: Readonly<Record<string, string>> = Object.freeze({
  e2ee_ingress_forbidden:
    "WHIP ingest is disabled on end-to-end encrypted channels. Use Quick Share instead.",
  live_stream_limit_reached:
    "This channel has reached its maximum number of concurrent live streams.",
  screen_share_forbidden:
    "You do not have permission to broadcast or share your screen in this channel.",
  channel_password_required:
    "This channel is password-protected. Enter the channel password to create a WHIP endpoint.",
  invalid_channel_password:
    "Incorrect channel password. Please double-check and try again.",
  ingress_unavailable:
    "WHIP ingest service is temporarily unavailable on this server.",
  ingress_error:
    "The live media server could not create or remove the WHIP endpoint.",
  invalid_live_preset:
    "Unsupported streaming quality preset selected.",
  invalid_channel_id:
    "Invalid channel identifier.",
  invalid_ingress_id:
    "Invalid WHIP ingress identifier.",
  invalid_request:
    "Invalid live stream request. Check title length (max 128 characters) and preset.",
  unauthorized:
    "Join the voice channel first to manage live streams.",
  forbidden:
    "You are not authorized to perform this live stream action.",
  channel_not_found:
    "The target channel no longer exists.",
  ingress_not_found:
    "The WHIP stream endpoint was not found in this channel.",
});

export function formatLiveStreamError(
  code: string | undefined,
  fallbackMessage?: string,
  secrets: readonly (string | null | undefined)[] = [],
): string {
  if (code && code in LIVE_STREAM_ERROR_MESSAGES) {
    return LIVE_STREAM_ERROR_MESSAGES[code];
  }
  const safeFallback = redactSecretsFromError(
    fallbackMessage ?? "Live stream request failed.",
    secrets,
  );
  return safeFallback || "Live stream request failed.";
}

/**
 * Applies a sanitized `live_stream_*` SSE event to the per-channel live streams map.
 */
export function applyLiveStreamEvent(
  liveStreamsByChannel: Readonly<Record<string, LiveStream[]>>,
  event: PublicEvent,
): Record<string, LiveStream[]> {
  if (
    event.type !== "live_stream_started" &&
    event.type !== "live_stream_updated" &&
    event.type !== "live_stream_ended"
  ) {
    return liveStreamsByChannel as Record<string, LiveStream[]>;
  }

  const sanitized = event.live_stream ? sanitizeLiveStream(event.live_stream) : null;
  const channelId = sanitized?.channel_id ?? event.channel_id;
  if (!channelId) {
    return liveStreamsByChannel as Record<string, LiveStream[]>;
  }

  const existing = liveStreamsByChannel[channelId] ?? [];

  if (event.type === "live_stream_ended") {
    const targetStreamId = sanitized?.stream_id;
    if (!targetStreamId) {
      return liveStreamsByChannel as Record<string, LiveStream[]>;
    }
    const nextList = existing.filter((s) => s.stream_id !== targetStreamId);
    if (nextList.length === existing.length) {
      return liveStreamsByChannel as Record<string, LiveStream[]>;
    }
    const nextMap = { ...liveStreamsByChannel };
    if (nextList.length > 0) {
      nextMap[channelId] = nextList;
    } else {
      delete nextMap[channelId];
    }
    return nextMap;
  }

  if (!sanitized) {
    return liveStreamsByChannel as Record<string, LiveStream[]>;
  }

  const idx = existing.findIndex((s) => s.stream_id === sanitized.stream_id);
  const nextList =
    idx >= 0
      ? existing.map((s, i) => (i === idx ? sanitized : s))
      : [...existing, sanitized];

  return {
    ...liveStreamsByChannel,
    [channelId]: nextList,
  };
}

/**
 * Converts a server `ChannelMessageDTO` into a `ChatMessageEntry`.
 */
export function dtoToChatMessageEntry(
  dto: ChannelMessageDTO,
  fallbackChannelId?: string,
): ChatMessageEntry {
  const channelId = dto.channel_id || fallbackChannelId || "";
  const isDirect = dto.scope === "direct";
  const mentions = dto.mention_identities
    ? sanitizeMentionIdentities(dto.mention_identities)
    : [];
  const reactions =
    !dto.deleted_at && Array.isArray(dto.reactions)
      ? sanitizeReactionSummaries(dto.reactions)
      : [];
  return {
    id: dto.id,
    channelId,
    kind: "chat",
    senderId: dto.sender_identity,
    senderName: dto.sender_display_name || dto.sender_identity,
    body: dto.deleted_at ? "" : dto.body,
    ...(!dto.deleted_at && dto.attachment_ids && dto.attachment_ids.length > 0
      ? { attachmentIds: validateAttachmentIds(dto.attachment_ids) }
      : {}),
    ...(!dto.deleted_at && mentions.length > 0 ? { mentionIdentities: mentions } : {}),
    ...(!dto.deleted_at && !isDirect && dto.mention_all === true ? { mentionAll: true } : {}),
    sentAtIso: dto.created_at || new Date().toISOString(),
    ...(!dto.deleted_at && dto.edited_at ? { editedAt: dto.edited_at } : {}),
    ...(dto.deleted_at ? { deletedAt: dto.deleted_at } : {}),
    ...(dto.reply_to_id ? { replyToId: dto.reply_to_id } : {}),
    ...(reactions.length > 0 ? { reactions } : {}),
    status: "sent",
    ...(isDirect ? { variant: "pm" as const } : {}),
    ...(typeof dto.seq === "number" && Number.isFinite(dto.seq) && dto.seq > 0
      ? { seq: Math.floor(dto.seq) }
      : {}),
    ...(dto.client_msg_id ? { clientMsgId: dto.client_msg_id } : {}),
    ...(dto.recipient_identity ? { recipientIdentity: dto.recipient_identity } : {}),
  };
}

/**
 * Merges and deduplicates channel or DM messages by canonical `id` and
 * `clientMsgId` (including matching optimistic client UUIDs against server
 * `client_msg_id`). Orders chronologically (by `seq` when available, else
 * `sentAtIso`).
 */
export function dedupeAndMergeMessages(
  existing: readonly ChatMessageEntry[],
  incoming: readonly ChatMessageEntry[],
  maxEntries = 250,
): ChatMessageEntry[] {
  const merged: ChatMessageEntry[] = [];
  const indexById = new Map<string, number>();
  const indexByClientId = new Map<string, number>();

  const upsert = (entry: ChatMessageEntry): void => {
    const existingIdx =
      indexById.get(entry.id) ??
      (entry.clientMsgId ? indexById.get(entry.clientMsgId) : undefined) ??
      (entry.clientMsgId ? indexByClientId.get(entry.clientMsgId) : undefined) ??
      indexByClientId.get(entry.id);

    if (existingIdx !== undefined) {
      const prev = merged[existingIdx];
      const prevSeq = prev.seq ?? 0;
      const entrySeq = entry.seq ?? 0;
      const sameSeq = entrySeq === prevSeq;
      const entryHasNewerDeletedAt =
        Boolean(entry.deletedAt) &&
        (!prev.deletedAt || compareIsoTimestamps(entry.deletedAt, prev.deletedAt) > 0);
      const entryHasNewerEditedAt =
        Boolean(entry.editedAt) &&
        (!prev.editedAt || compareIsoTimestamps(entry.editedAt, prev.editedAt) > 0);
      const isNewerMutationAtSameSeq = sameSeq && (entryHasNewerDeletedAt || entryHasNewerEditedAt);
      // Preserve authoritative server id/seq and delivered status when merging,
      // while letting newer edits/deletes overwrite stale bodies at equal id & seq.
      const preferNew =
        entrySeq > prevSeq ||
        (prev.status === "pending" && entry.status === "sent") ||
        (prev.status === "failed" && entry.status === "sent") ||
        entry.id !== prev.id ||
        isNewerMutationAtSameSeq;
      const next: ChatMessageEntry = preferNew
        ? {
            ...prev,
            ...entry,
            ...(isNewerMutationAtSameSeq
              ? {
                  mentionIdentities: entry.deletedAt ? undefined : entry.mentionIdentities,
                  mentionAll: entry.deletedAt ? undefined : entry.mentionAll,
                  editedAt: entry.deletedAt ? undefined : (entry.editedAt ?? prev.editedAt),
                  deletedAt: entry.deletedAt ?? prev.deletedAt,
                  reactions: entry.deletedAt ? undefined : (entry.reactions ?? prev.reactions),
                }
              : {
                  reactions: entry.deletedAt ? undefined : (entry.reactions ?? prev.reactions),
                }),
            replyToId: entry.replyToId ?? prev.replyToId,
            attachmentIds:
              entry.deletedAt
                ? undefined
                : entry.attachmentIds && entry.attachmentIds.length > 0
                  ? entry.attachmentIds
                  : prev.attachmentIds,
            clientMsgId: entry.clientMsgId ?? prev.clientMsgId ?? (prev.id !== entry.id ? prev.id : undefined),
            seq: Math.max(prevSeq, entrySeq) || undefined,
          }
        : {
            ...entry,
            ...prev,
            replyToId: prev.replyToId ?? entry.replyToId,
            reactions: prev.deletedAt ? undefined : (prev.reactions ?? entry.reactions),
            attachmentIds:
              prev.deletedAt
                ? undefined
                : prev.attachmentIds && prev.attachmentIds.length > 0
                  ? prev.attachmentIds
                  : entry.attachmentIds,
            clientMsgId: prev.clientMsgId ?? entry.clientMsgId,
            seq: Math.max(prevSeq, entrySeq) || undefined,
          };
      merged[existingIdx] = next;
      indexById.set(prev.id, existingIdx);
      indexById.set(next.id, existingIdx);
      if (prev.clientMsgId) indexByClientId.set(prev.clientMsgId, existingIdx);
      if (next.clientMsgId) indexByClientId.set(next.clientMsgId, existingIdx);
      return;
    }

    const idx = merged.length;
    merged.push(entry);
    indexById.set(entry.id, idx);
    if (entry.clientMsgId) {
      indexByClientId.set(entry.clientMsgId, idx);
    }
  };

  for (const item of existing) upsert(item);
  for (const item of incoming) upsert(item);

  merged.sort((a, b) => {
    const aSeq = a.seq ?? 0;
    const bSeq = b.seq ?? 0;
    if (aSeq > 0 && bSeq > 0 && aSeq !== bSeq) {
      return aSeq - bSeq;
    }
    const aTime = Date.parse(a.sentAtIso);
    const bTime = Date.parse(b.sentAtIso);
    if (Number.isFinite(aTime) && Number.isFinite(bTime) && aTime !== bTime) {
      return aTime - bTime;
    }
    return 0;
  });

  if (merged.length > maxEntries) {
    return merged.slice(merged.length - maxEntries);
  }
  return merged;
}

/**
 * Monotonic cursor advancement rule matching Apple `MumboReadReceiptPolicy.shouldAdvance`.
 */
export function shouldAdvanceReadCursor(
  current: { last_read_message_id?: string | null; last_read_seq?: number | null } | null | undefined,
  candidate: { last_read_message_id: string; last_read_seq?: number | null },
): boolean {
  const nextId = candidate.last_read_message_id.trim();
  if (!nextId) return false;
  if (!current || !current.last_read_message_id) return true;

  const curSeq =
    typeof current.last_read_seq === "number" && Number.isFinite(current.last_read_seq)
      ? current.last_read_seq
      : null;
  const nextSeq =
    typeof candidate.last_read_seq === "number" && Number.isFinite(candidate.last_read_seq)
      ? candidate.last_read_seq
      : null;

  if (curSeq !== null && nextSeq !== null) {
    if (nextSeq > curSeq) return true;
    if (nextSeq < curSeq) return false;
    return false;
  }
  return nextId !== current.last_read_message_id;
}

/**
 * Design tokens for who-read watermark avatar stacks, inline reader summaries,
 * DM receipts, and the interactive Reader Inspector popover.
 * Replicates docs/ui-reference/read-receipts-who-read/README.md §2 1:1.
 */
export const READ_RECEIPT_UI_STYLE = Object.freeze({
  miniAvatarSize: 16,
  miniAvatarOverlap: -4,
  miniAvatarRingWidth: 1.5,
  maxVisibleMiniAvatars: 5,
  overflowCapsuleHeight: 16,
  overflowCapsuleMinWidth: 20,
  overflowCapsuleHorizontalPadding: 4,
  inspectorAvatarSize: 28,
  popoverWidth: 280,
  popoverMaxHeight: 340,
  inspectorHorizontalPadding: 14,
  inspectorVerticalPadding: 12,
  inspectorRowSpacing: 8,
  inspectorSectionSpacing: 12,
});

/**
 * 6-color WCAG AA (>= 4.5:1 with pure white text in both Light & Dark modes)
 * deterministic initial fallback palette matching Apple `MumboAvatarView.initialFallbackColor`.
 */
export const AVATAR_INITIAL_FALLBACK_PALETTE: readonly string[] = Object.freeze([
  "#1E62D0",
  "#2E7D32",
  "#6A1B9A",
  "#B7472A",
  "#00695C",
  "#455A64",
]);

const FNV1A_64_OFFSET = 1469598103934665603n;
const FNV1A_64_PRIME = 1099511628211n;
const FNV1A_64_MASK = 0xffffffffffffffffn;
const UTF8_ENCODER = new TextEncoder();

/**
 * Deterministically maps an identity/seed string to one of the 6 WCAG AA initial
 * fallback colors using the exact 64-bit FNV-1a hash from Apple `UserProfileSupport.swift`.
 */
export function getAvatarInitialFallbackColor(seed: string): string {
  const bytes = UTF8_ENCODER.encode(seed);
  let hash = FNV1A_64_OFFSET;
  for (let i = 0; i < bytes.length; i += 1) {
    hash ^= BigInt(bytes[i]);
    hash = (hash * FNV1A_64_PRIME) & FNV1A_64_MASK;
  }
  const index = Number(hash % BigInt(AVATAR_INITIAL_FALLBACK_PALETTE.length));
  return AVATAR_INITIAL_FALLBACK_PALETTE[index] ?? AVATAR_INITIAL_FALLBACK_PALETTE[0];
}

/**
 * Returns a single uppercase initial character for circular mini/inspector avatars.
 */
export function getAvatarSingleInitial(displayName: string, fallback?: string): string {
  const primary = displayName.trim();
  if (primary.length > 0) {
    const first = Array.from(primary)[0];
    return first ? first.toUpperCase() : "?";
  }
  const fb = (fallback ?? "").trim();
  if (fb.length > 0) {
    const first = Array.from(fb)[0];
    return first ? first.toUpperCase() : "?";
  }
  return "?";
}

function nonEmptyTrimmed(raw: string | null | undefined): string | undefined {
  if (typeof raw !== "string") return undefined;
  const trimmed = raw.trim();
  return trimmed.length > 0 ? trimmed : undefined;
}

/**
 * Non-regressively merges optional reader profile metadata matching Apple
 * `MumboReadReceiptPolicy.mergedMetadata`.
 * - Preserves existing non-empty fields when omitted by partial SSE frames or older servers.
 * - Explicitly clears `avatar_etag` when `incoming.has_avatar === false`.
 */
export function mergeReadReceiptMetadata(
  existing: { display_name?: string; has_avatar?: boolean; avatar_etag?: string } | undefined,
  incoming: { display_name?: string; has_avatar?: boolean; avatar_etag?: string },
): {
  changed: boolean;
  display_name?: string;
  has_avatar?: boolean;
  avatar_etag?: string;
} {
  const prevName = nonEmptyTrimmed(existing?.display_name);
  const prevHas = existing?.has_avatar;
  const prevEtag = nonEmptyTrimmed(existing?.avatar_etag);

  const nextName = nonEmptyTrimmed(incoming.display_name) ?? prevName;
  const nextHas = typeof incoming.has_avatar === "boolean" ? incoming.has_avatar : prevHas;
  const nextEtag =
    incoming.has_avatar === false
      ? undefined
      : (nonEmptyTrimmed(incoming.avatar_etag) ?? prevEtag);

  const changed = nextName !== prevName || nextHas !== prevHas || nextEtag !== prevEtag;
  return {
    changed,
    ...(nextName !== undefined ? { display_name: nextName } : {}),
    ...(nextHas !== undefined ? { has_avatar: nextHas } : {}),
    ...(nextEtag !== undefined ? { avatar_etag: nextEtag } : {}),
  };
}

export interface MessageReaderInfo {
  identity: string;
  displayName: string;
  hasAvatar?: boolean;
  avatarETag?: string;
  readAt?: string;
  lastReadMessageID: string;
  lastReadSeq?: number;
}

export interface ReaderInspectorUnreadParticipant {
  identity: string;
  displayName: string;
}

export interface ReaderInspectorModel {
  readers: MessageReaderInfo[];
  unreadParticipants: ReaderInspectorUnreadParticipant[];
  isDirectMessage: boolean;
  isEmpty: boolean;
}

/**
 * Checks whether a reader cursor covers `(messageId, messageSeq)`.
 */
export function cursorCoversMessage(
  cursor: { last_read_message_id: string; last_read_seq?: number },
  messageId: string,
  messageSeq?: number,
): boolean {
  if (!cursor.last_read_message_id || !messageId) return false;
  if (cursor.last_read_message_id === messageId) return true;
  if (
    typeof messageSeq === "number" &&
    messageSeq > 0 &&
    typeof cursor.last_read_seq === "number" &&
    cursor.last_read_seq > 0
  ) {
    return cursor.last_read_seq >= messageSeq;
  }
  return false;
}

/**
 * Resolves a reader's display name using the exact 5-step fallback chain:
 * 1. Local social alias/note
 * 2. `cursor.display_name`
 * 3. Live presence participant display name
 * 4. History message sender display name
 * 5. Raw `identity`
 */
export function resolveReaderDisplayName(params: {
  identity: string;
  cursorDisplayName?: string | null;
  socialAliases?: Readonly<Record<string, string>>;
  presenceParticipants?: readonly PresenceParticipant[];
  historySenderNames?: Readonly<Record<string, string>>;
}): string {
  const trimmedId = params.identity.trim();
  if (!trimmedId) return "";

  const alias = nonEmptyTrimmed(params.socialAliases?.[trimmedId]);
  if (alias) return alias;

  const fromCursor = nonEmptyTrimmed(params.cursorDisplayName);
  if (fromCursor) return fromCursor;

  const fromPresence = nonEmptyTrimmed(
    params.presenceParticipants?.find((p) => p.identity.trim() === trimmedId)?.display_name,
  );
  if (fromPresence) return fromPresence;

  const fromHistory = nonEmptyTrimmed(params.historySenderNames?.[trimmedId]);
  if (fromHistory) return fromHistory;

  return trimmedId;
}

/**
 * Builds a lookup of non-empty history sender display names keyed by trimmed identity.
 * Later non-system messages take precedence so renamed senders reflect their latest name.
 */
export function buildHistorySenderNames(
  entries: readonly ChatMessageEntry[],
): Record<string, string> {
  const result: Record<string, string> = {};
  for (const entry of entries) {
    if (entry.kind === "system") continue;
    const id = entry.senderId.trim();
    const name = nonEmptyTrimmed(entry.senderName);
    if (id && name) {
      result[id] = name;
    }
  }
  return result;
}

function isNewerIsoTimestamp(candidate: string | undefined, current: string | undefined): boolean {
  const cand = nonEmptyTrimmed(candidate);
  if (!cand) return false;
  const curr = nonEmptyTrimmed(current);
  if (!curr) return true;
  const candMs = Date.parse(cand);
  const currMs = Date.parse(curr);
  if (Number.isFinite(candMs) && Number.isFinite(currMs)) {
    return candMs > currMs;
  }
  return cand > curr;
}

/**
 * Deterministic comparator: `updatedAt` DESC -> `displayName` ASC (case-insensitive) -> `identity` ASC.
 */
export function compareReaders(a: MessageReaderInfo, b: MessageReaderInfo): number {
  const aMs = a.readAt ? Date.parse(a.readAt) : Number.NaN;
  const bMs = b.readAt ? Date.parse(b.readAt) : Number.NaN;
  const aValid = Number.isFinite(aMs);
  const bValid = Number.isFinite(bMs);
  if (aValid && bValid && aMs !== bMs) {
    return bMs - aMs;
  }
  if (aValid !== bValid) {
    return aValid ? -1 : 1;
  }
  const aRaw = a.readAt ?? "";
  const bRaw = b.readAt ?? "";
  if (aRaw !== bRaw) {
    return bRaw.localeCompare(aRaw);
  }
  const nameCmp = a.displayName.localeCompare(b.displayName, undefined, { sensitivity: "base" });
  if (nameCmp !== 0) return nameCmp;
  if (a.displayName !== b.displayName) {
    return a.displayName < b.displayName ? -1 : 1;
  }
  return a.identity.localeCompare(b.identity);
}

/**
 * Returns distinct non-excluded readers whose cursor covers `(messageId, messageSeq)`,
 * sorted deterministically (`updatedAt` DESC -> `displayName` ASC -> `identity` ASC).
 */
export function readersForMessage(params: {
  cursors: readonly ReadCursor[];
  messageId: string;
  messageSeq?: number;
  excludingIdentity?: string | null;
  socialAliases?: Readonly<Record<string, string>>;
  presenceParticipants?: readonly PresenceParticipant[];
  historySenderNames?: Readonly<Record<string, string>>;
}): MessageReaderInfo[] {
  const excluded = nonEmptyTrimmed(params.excludingIdentity);
  const byIdentity = new Map<string, MessageReaderInfo>();
  for (const cursor of params.cursors) {
    const readerId = nonEmptyTrimmed(cursor.identity);
    if (!readerId || readerId === excluded) continue;
    if (!cursorCoversMessage(cursor, params.messageId, params.messageSeq)) continue;
    const displayName = resolveReaderDisplayName({
      identity: readerId,
      cursorDisplayName: cursor.display_name,
      socialAliases: params.socialAliases,
      presenceParticipants: params.presenceParticipants,
      historySenderNames: params.historySenderNames,
    });
    const readAt = nonEmptyTrimmed(cursor.updated_at);
    const info: MessageReaderInfo = {
      identity: readerId,
      displayName,
      ...(typeof cursor.has_avatar === "boolean" ? { hasAvatar: cursor.has_avatar } : {}),
      ...(cursor.has_avatar !== false && nonEmptyTrimmed(cursor.avatar_etag)
        ? { avatarETag: nonEmptyTrimmed(cursor.avatar_etag) }
        : {}),
      ...(readAt ? { readAt } : {}),
      lastReadMessageID: cursor.last_read_message_id,
      ...(typeof cursor.last_read_seq === "number" ? { lastReadSeq: cursor.last_read_seq } : {}),
    };
    const existing = byIdentity.get(readerId);
    if (!existing) {
      byIdentity.set(readerId, info);
      continue;
    }
    const fresher =
      shouldAdvanceReadCursor(
        { last_read_message_id: existing.lastReadMessageID, last_read_seq: existing.lastReadSeq },
        cursor,
      ) ||
      (cursor.last_read_message_id === existing.lastReadMessageID &&
        isNewerIsoTimestamp(info.readAt, existing.readAt));
    if (fresher) {
      byIdentity.set(readerId, info);
    }
  }
  return Array.from(byIdentity.values()).sort(compareReaders);
}

/**
 * Maps each non-excluded reader to the latest visible non-system, non-PM, sent message
 * they did NOT author whose `(id, seq)` is covered by their cursor.
 */
export function computeWatermarkReadersByMessage(params: {
  entries: readonly ChatMessageEntry[];
  cursors: readonly ReadCursor[];
  excludingIdentity?: string | null;
  socialAliases?: Readonly<Record<string, string>>;
  presenceParticipants?: readonly PresenceParticipant[];
  historySenderNames?: Readonly<Record<string, string>>;
}): Record<string, MessageReaderInfo[]> {
  const excluded = nonEmptyTrimmed(params.excludingIdentity);
  const candidates = params.entries.filter(
    (entry) =>
      entry.kind === "chat" &&
      entry.variant !== "pm" &&
      entry.status === "sent" &&
      Boolean(nonEmptyTrimmed(entry.id)),
  );
  if (candidates.length === 0 || params.cursors.length === 0) return {};

  const resolvedHistory = params.historySenderNames ?? buildHistorySenderNames(params.entries);
  const latestByReader = new Map<string, ReadCursor>();
  for (const cursor of params.cursors) {
    const readerId = nonEmptyTrimmed(cursor.identity);
    if (!readerId || readerId === excluded) continue;
    if (!nonEmptyTrimmed(cursor.last_read_message_id)) continue;
    const prev = latestByReader.get(readerId);
    if (!prev) {
      latestByReader.set(readerId, cursor);
      continue;
    }
    const shouldReplace =
      shouldAdvanceReadCursor(prev, cursor) ||
      (cursor.last_read_message_id === prev.last_read_message_id &&
        isNewerIsoTimestamp(cursor.updated_at, prev.updated_at));
    if (shouldReplace) {
      latestByReader.set(readerId, cursor);
    }
  }

  const buckets: Record<string, MessageReaderInfo[]> = {};
  for (const [readerId, cursor] of latestByReader.entries()) {
    let landing: ChatMessageEntry | null = null;
    for (let i = candidates.length - 1; i >= 0; i -= 1) {
      const msg = candidates[i];
      if (msg.senderId.trim() === readerId) continue;
      if (cursorCoversMessage(cursor, msg.id, msg.seq)) {
        landing = msg;
        break;
      }
    }
    if (!landing) continue;
    const displayName = resolveReaderDisplayName({
      identity: readerId,
      cursorDisplayName: cursor.display_name,
      socialAliases: params.socialAliases,
      presenceParticipants: params.presenceParticipants,
      historySenderNames: resolvedHistory,
    });
    const readAt = nonEmptyTrimmed(cursor.updated_at);
    const reader: MessageReaderInfo = {
      identity: readerId,
      displayName,
      ...(typeof cursor.has_avatar === "boolean" ? { hasAvatar: cursor.has_avatar } : {}),
      ...(cursor.has_avatar !== false && nonEmptyTrimmed(cursor.avatar_etag)
        ? { avatarETag: nonEmptyTrimmed(cursor.avatar_etag) }
        : {}),
      ...(readAt ? { readAt } : {}),
      lastReadMessageID: cursor.last_read_message_id,
      ...(typeof cursor.last_read_seq === "number" ? { lastReadSeq: cursor.last_read_seq } : {}),
    };
    const list = buckets[landing.id] ?? [];
    list.push(reader);
    buckets[landing.id] = list;
  }

  for (const key of Object.keys(buckets)) {
    buckets[key].sort(compareReaders);
  }
  return buckets;
}

/**
 * Slices readers into at most `maxVisible` (default 5) mini-avatars plus `+N` overflow.
 */
export function sliceReaderAvatarStack(
  readers: readonly MessageReaderInfo[],
  maxVisible: number = READ_RECEIPT_UI_STYLE.maxVisibleMiniAvatars,
): { visible: MessageReaderInfo[]; overflowCount: number } {
  const cap = Math.max(1, Math.floor(maxVisible));
  if (readers.length <= cap) {
    return { visible: [...readers], overflowCount: 0 };
  }
  return {
    visible: readers.slice(0, cap),
    overflowCount: readers.length - cap,
  };
}

/**
 * Detects whether a locale tag represents Simplified/Traditional Chinese.
 */
export function isChineseLocale(locale?: string | null): boolean {
  const tag = (locale ?? "").trim().toLowerCase();
  return tag === "zh" || tag.startsWith("zh-") || tag.startsWith("zh_");
}

/**
 * Detects preferred UI locale safely in browser or Node test environments.
 */
export function detectPreferredLocale(): string {
  try {
    if (typeof document !== "undefined" && document.documentElement?.lang) {
      return document.documentElement.lang;
    }
    if (typeof navigator !== "undefined" && navigator.language) {
      return navigator.language;
    }
  } catch {
    // Fallback to English in restricted contexts.
  }
  return "en";
}

/**
 * Formats a compact localized inline reader summary matching Apple
 * `MumboReadReceiptPolicy.formatReaderSummary`:
 * - EN: `"Read by Alice"`, `"Read by Alice, Bob"`, `"Read by Alice, Bob +2"`
 * - zh-Hans: `"Alice 已读"`, `"Alice、Bob 已读"`, `"Alice、Bob 等 4 人已读"`
 */
export function formatReaderSummary(
  readers: readonly Pick<MessageReaderInfo, "displayName">[],
  locale: string = "en",
): string {
  if (readers.length === 0) return "";
  const zh = isChineseLocale(locale);
  const first = readers[0].displayName;
  if (readers.length === 1) {
    return zh ? `${first} 已读` : `Read by ${first}`;
  }
  const second = readers[1].displayName;
  if (readers.length === 2) {
    return zh ? `${first}、${second} 已读` : `Read by ${first}, ${second}`;
  }
  if (zh) {
    return `${first}、${second} 等 ${readers.length} 人已读`;
  }
  return `Read by ${first}, ${second} +${readers.length - 2}`;
}

/**
 * Returns localized UI labels matching `docs/ui-reference/read-receipts-who-read/README.md` §5.
 */
export function getReadReceiptLabels(locale: string = "en"): {
  readByMenuItem: string;
  readBySection: (count: number) => string;
  notYetReadSection: (count: number) => string;
  emptyReaders: string;
  readReceiptsLabel: string;
  showsWhoReadHint: string;
  dmRead: string;
  dmReadWithTime: (hhmm: string) => string;
  close: string;
} {
  if (isChineseLocale(locale)) {
    return {
      readByMenuItem: "查看已读人员",
      readBySection: (count) => `已读 (${count})`,
      notYetReadSection: (count) => `频道内未读 (${count})`,
      emptyReaders: "暂无已读人员",
      readReceiptsLabel: "已读回执",
      showsWhoReadHint: "查看已读此消息的人员",
      dmRead: "已读",
      dmReadWithTime: (hhmm) => `已读 · ${hhmm}`,
      close: "关闭",
    };
  }
  return {
    readByMenuItem: "Read by…",
    readBySection: (count) => `Read by (${count})`,
    notYetReadSection: (count) => `Not yet read in channel (${count})`,
    emptyReaders: "No readers yet",
    readReceiptsLabel: "Read receipts",
    showsWhoReadHint: "Shows who has read this message",
    dmRead: "Read",
    dmReadWithTime: (hhmm) => `Read · ${hhmm}`,
    close: "Close",
  };
}

/**
 * Formats an ISO-8601 timestamp string as local `HH:mm`.
 * Returns `null` when absent or unparseable so DM captions render plain `"Read"` without a stray dot.
 */
export function formatReadTimestampHHmm(raw?: string | null): string | null {
  const trimmed = nonEmptyTrimmed(raw);
  if (!trimmed) return null;
  const ms = Date.parse(trimmed);
  if (!Number.isFinite(ms)) return null;
  const date = new Date(ms);
  const h = String(date.getHours()).padStart(2, "0");
  const m = String(date.getMinutes()).padStart(2, "0");
  return `${h}:${m}`;
}

/**
 * Builds the pure Reader Inspector view model for a channel or DM message.
 * DM messages NEVER include `unreadParticipants` ("Not yet read in channel").
 */
export function buildReaderInspectorModel(params: {
  entry: ChatMessageEntry;
  channelReadCursors?: readonly ReadCursor[];
  directPeerReceipt?: PeerReadReceipt | null;
  directPeerDisplayName?: string | null;
  channelParticipants?: readonly PresenceParticipant[];
  presenceParticipants?: readonly PresenceParticipant[];
  localIdentity?: string | null;
  socialAliases?: Readonly<Record<string, string>>;
  historySenderNames?: Readonly<Record<string, string>>;
}): ReaderInspectorModel {
  const senderId = params.entry.senderId.trim();
  const localId = nonEmptyTrimmed(params.localIdentity);
  const messageId = params.entry.id.trim();

  if (params.entry.variant === "pm") {
    const receipt = params.directPeerReceipt;
    if (!messageId || !receipt || !cursorCoversMessage(receipt, messageId, params.entry.seq)) {
      return {
        readers: [],
        unreadParticipants: [],
        isDirectMessage: true,
        isEmpty: true,
      };
    }
    const displayName = resolveReaderDisplayName({
      identity: receipt.identity,
      cursorDisplayName: receipt.display_name ?? params.directPeerDisplayName,
      socialAliases: params.socialAliases,
      presenceParticipants: params.presenceParticipants,
      historySenderNames: params.historySenderNames,
    });
    const readAt = nonEmptyTrimmed(receipt.updated_at);
    const reader: MessageReaderInfo = {
      identity: receipt.identity,
      displayName,
      ...(typeof receipt.has_avatar === "boolean" ? { hasAvatar: receipt.has_avatar } : {}),
      ...(receipt.has_avatar !== false && nonEmptyTrimmed(receipt.avatar_etag)
        ? { avatarETag: nonEmptyTrimmed(receipt.avatar_etag) }
        : {}),
      ...(readAt ? { readAt } : {}),
      lastReadMessageID: receipt.last_read_message_id,
      ...(typeof receipt.last_read_seq === "number" ? { lastReadSeq: receipt.last_read_seq } : {}),
    };
    return {
      readers: [reader],
      unreadParticipants: [],
      isDirectMessage: true,
      isEmpty: false,
    };
  }

  const readers = messageId
    ? readersForMessage({
        cursors: params.channelReadCursors ?? [],
        messageId,
        messageSeq: params.entry.seq,
        excludingIdentity: senderId,
        socialAliases: params.socialAliases,
        presenceParticipants: params.presenceParticipants,
        historySenderNames: params.historySenderNames,
      })
    : [];

  const readerIds = new Set(readers.map((r) => r.identity));
  const seenUnread = new Set<string>();
  const unreadParticipants: ReaderInspectorUnreadParticipant[] = [];
  for (const participant of params.channelParticipants ?? []) {
    if (participant.hidden) continue;
    const pid = nonEmptyTrimmed(participant.identity);
    if (!pid || pid === senderId) continue;
    if (senderId === localId && pid === localId) continue;
    if (readerIds.has(pid) || seenUnread.has(pid)) continue;
    seenUnread.add(pid);
    unreadParticipants.push({
      identity: pid,
      displayName: resolveReaderDisplayName({
        identity: pid,
        cursorDisplayName: participant.display_name,
        socialAliases: params.socialAliases,
        presenceParticipants: params.presenceParticipants,
        historySenderNames: params.historySenderNames,
      }),
    });
  }
  unreadParticipants.sort((a, b) => {
    const nameCmp = a.displayName.localeCompare(b.displayName, undefined, { sensitivity: "base" });
    if (nameCmp !== 0) return nameCmp;
    if (a.displayName !== b.displayName) return a.displayName < b.displayName ? -1 : 1;
    return a.identity.localeCompare(b.identity);
  });

  return {
    readers,
    unreadParticipants,
    isDirectMessage: false,
    isEmpty: readers.length === 0,
  };
}

/**
 * Merges channel read cursors monotonically per participant identity.
 * Non-regressively preserves optional reader profile metadata (`display_name`,
 * `has_avatar`, `avatar_etag`) and clears `avatar_etag` when `has_avatar === false`.
 */
export function mergeChannelReadCursors(
  existing: readonly ReadCursor[],
  incoming: readonly ReadCursor[],
): ReadCursor[] {
  const byIdentity = new Map<string, ReadCursor>();
  for (const cursor of existing) {
    byIdentity.set(cursor.identity, cursor);
  }
  for (const cursor of incoming) {
    if (!cursor.identity || !cursor.last_read_message_id) continue;
    const prev = byIdentity.get(cursor.identity);
    if (!prev) {
      const cleaned: ReadCursor = {
        ...cursor,
        ...(nonEmptyTrimmed(cursor.display_name)
          ? { display_name: nonEmptyTrimmed(cursor.display_name) }
          : {}),
        ...(cursor.has_avatar === false
          ? { avatar_etag: undefined }
          : nonEmptyTrimmed(cursor.avatar_etag)
            ? { avatar_etag: nonEmptyTrimmed(cursor.avatar_etag) }
            : {}),
      };
      if (cleaned.has_avatar === false) {
        delete cleaned.avatar_etag;
      }
      byIdentity.set(cursor.identity, cleaned);
      continue;
    }
    const meta = mergeReadReceiptMetadata(prev, cursor);
    const advances = shouldAdvanceReadCursor(prev, cursor);
    const sameWithUnreadChange =
      cursor.last_read_message_id === prev.last_read_message_id &&
      cursor.unread_count !== prev.unread_count;
    if (advances || sameWithUnreadChange) {
      const merged: ReadCursor = {
        ...cursor,
        ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
        ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
        ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
      };
      if (meta.display_name === undefined) delete merged.display_name;
      if (meta.has_avatar === undefined) delete merged.has_avatar;
      if (meta.avatar_etag === undefined) delete merged.avatar_etag;
      byIdentity.set(cursor.identity, merged);
    } else if (meta.changed) {
      const patched: ReadCursor = {
        ...prev,
        ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
        ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
        ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
      };
      if (meta.display_name === undefined) delete patched.display_name;
      if (meta.has_avatar === undefined) delete patched.has_avatar;
      if (meta.avatar_etag === undefined) delete patched.avatar_etag;
      byIdentity.set(cursor.identity, patched);
    }
  }
  return Array.from(byIdentity.values()).sort((a, b) => {
    const aTime = Date.parse(a.updated_at || "");
    const bTime = Date.parse(b.updated_at || "");
    if (Number.isFinite(aTime) && Number.isFinite(bTime) && aTime !== bTime) {
      return bTime - aTime;
    }
    const aName = (a.display_name ?? a.identity).toLowerCase();
    const bName = (b.display_name ?? b.identity).toLowerCase();
    if (aName !== bName) return aName < bName ? -1 : 1;
    return a.identity.localeCompare(b.identity);
  });
}

/**
 * Applies a `read_cursor_updated` SSE event to channel/DM read-receipt maps.
 * Enforces fail-closed DM privacy isolation: `localIdentity` must be non-empty
 * and match either `payload.identity` or `payload.peer_identity`.
 */
export interface TypingParticipantEntry {
  identity: string;
  displayName: string;
  hasAvatar?: boolean;
  avatarETag?: string;
  updatedAt: string;
  expiresAtMs: number;
}

/**
 * Resolves a typer's display name using the exact 5-step fallback chain:
 * 1. Local social alias/note
 * 2. Payload `display_name`
 * 3. Live presence participant display name
 * 4. History message sender display name
 * 5. Raw `identity`
 */
export function resolveTypingDisplayName(params: {
  identity: string;
  payloadDisplayName?: string | null;
  socialAliases?: Readonly<Record<string, string>>;
  presenceParticipants?: readonly PresenceParticipant[];
  historySenderNames?: Readonly<Record<string, string>>;
}): string {
  return resolveReaderDisplayName({
    identity: params.identity,
    cursorDisplayName: params.payloadDisplayName,
    socialAliases: params.socialAliases,
    presenceParticipants: params.presenceParticipants,
    historySenderNames: params.historySenderNames,
  });
}

function resolveTypingExpiryMs(
  expiresAt: string | undefined,
  nowMs: number,
): number | null {
  if (typeof expiresAt === "string" && expiresAt.trim().length > 0) {
    const parsed = Date.parse(expiresAt.trim());
    if (Number.isFinite(parsed)) {
      if (parsed <= nowMs) {
        return null;
      }
      const remaining = Math.min(
        TYPING_UI_TOKENS.maxTtlMs,
        Math.max(TYPING_UI_TOKENS.minTtlMs, parsed - nowMs),
      );
      return nowMs + remaining;
    }
  }
  return nowMs + TYPING_UI_TOKENS.defaultTtlMs;
}

function compareTypingEntries(a: TypingParticipantEntry, b: TypingParticipantEntry): number {
  const aMs = Date.parse(a.updatedAt);
  const bMs = Date.parse(b.updatedAt);
  if (Number.isFinite(aMs) && Number.isFinite(bMs) && aMs !== bMs) {
    return bMs - aMs;
  }
  if (a.updatedAt !== b.updatedAt) {
    return a.updatedAt < b.updatedAt ? 1 : -1;
  }
  const aName = a.displayName.trim() || a.identity;
  const bName = b.displayName.trim() || b.identity;
  const aLower = aName.toLowerCase();
  const bLower = bName.toLowerCase();
  if (aLower !== bLower) {
    return aLower < bLower ? -1 : 1;
  }
  if (aName !== bName) {
    return aName < bName ? -1 : 1;
  }
  if (a.identity !== b.identity) {
    return a.identity < b.identity ? -1 : 1;
  }
  return 0;
}

function pruneTypingBucketMap(
  source: Readonly<Record<string, TypingParticipantEntry[]>>,
  nowMs: number,
): { map: Record<string, TypingParticipantEntry[]>; changed: boolean } {
  const next: Record<string, TypingParticipantEntry[]> = {};
  let changed = false;
  for (const [key, list] of Object.entries(source)) {
    const surviving = list.filter((entry) => entry.expiresAtMs > nowMs);
    if (surviving.length !== list.length) {
      changed = true;
    }
    if (surviving.length > 0) {
      next[key] = surviving;
    } else if (list.length > 0) {
      changed = true;
    }
  }
  return { map: changed ? next : { ...source }, changed };
}

function removeTypingIdentityFromMap(
  map: Record<string, TypingParticipantEntry[]>,
  bucketKey: string,
  identity: string,
): boolean {
  const existing = map[bucketKey];
  if (!existing || existing.length === 0) return false;
  const filtered = existing.filter((entry) => entry.identity !== identity);
  if (filtered.length === existing.length) return false;
  if (filtered.length === 0) {
    delete map[bucketKey];
  } else {
    map[bucketKey] = filtered;
  }
  return true;
}

/**
 * Pure helper applying an ephemeral `typing_updated` payload to channel and DM
 * typing maps with:
 * - Self and ignored-user suppression
 * - Fail-closed bidirectional DM guard
 * - TTL clamping to `[2000, 10000]` ms (rejecting/removing already-expired `expires_at <= nowMs`)
 * - Deterministic sorting (`updatedAt DESC`, display name `ASC`, `identity ASC`)
 */
export function applyTypingUpdatedEvent(params: {
  payload: TypingUpdatedPayload;
  localIdentity: string;
  ignoredIdentities?: readonly string[];
  typingByChannel: Readonly<Record<string, TypingParticipantEntry[]>>;
  typingByDirectPeer: Readonly<Record<string, TypingParticipantEntry[]>>;
  nowMs: number;
  socialAliases?: Readonly<Record<string, string>>;
  presenceParticipants?: readonly PresenceParticipant[];
  historySenderNames?: Readonly<Record<string, string>>;
}): {
  applied: boolean;
  typingByChannel: Record<string, TypingParticipantEntry[]>;
  typingByDirectPeer: Record<string, TypingParticipantEntry[]>;
} {
  const { payload, nowMs } = params;
  const trimmedSelf = params.localIdentity.trim();
  const senderId = payload.identity.trim();
  const ignoredSet = new Set(
    (params.ignoredIdentities ?? []).map((id) => id.trim()).filter(Boolean),
  );
  const isSelfOrIgnored =
    !senderId ||
    (trimmedSelf.length > 0 && senderId === trimmedSelf) ||
    ignoredSet.has(senderId);

  const channelPruned = pruneTypingBucketMap(params.typingByChannel, nowMs);
  const directPruned = pruneTypingBucketMap(params.typingByDirectPeer, nowMs);
  const typingByChannel = channelPruned.map;
  const typingByDirectPeer = directPruned.map;
  let changed = channelPruned.changed || directPruned.changed;

  const buildEntry = (expiresAtMs: number): TypingParticipantEntry => {
    const displayName = resolveTypingDisplayName({
      identity: senderId,
      payloadDisplayName: payload.display_name,
      socialAliases: params.socialAliases,
      presenceParticipants: params.presenceParticipants,
      historySenderNames: params.historySenderNames,
    });
    const entry: TypingParticipantEntry = {
      identity: senderId,
      displayName,
      updatedAt: payload.updated_at || new Date(nowMs).toISOString(),
      expiresAtMs,
    };
    if (typeof payload.has_avatar === "boolean") {
      entry.hasAvatar = payload.has_avatar;
    }
    if (payload.has_avatar !== false && typeof payload.avatar_etag === "string") {
      const etag = payload.avatar_etag.trim();
      if (etag.length > 0) {
        entry.avatarETag = etag;
      }
    }
    return entry;
  };

  if (payload.scope === "channel") {
    const channelId = payload.channel_id?.trim() ?? "";
    if (!channelId || isSelfOrIgnored) {
      return { applied: changed, typingByChannel, typingByDirectPeer };
    }
    if (!payload.is_typing) {
      const removed = removeTypingIdentityFromMap(typingByChannel, channelId, senderId);
      return { applied: changed || removed, typingByChannel, typingByDirectPeer };
    }
    const expiresAtMs = resolveTypingExpiryMs(payload.expires_at, nowMs);
    if (expiresAtMs === null) {
      const removed = removeTypingIdentityFromMap(typingByChannel, channelId, senderId);
      return { applied: changed || removed, typingByChannel, typingByDirectPeer };
    }
    const existing = (typingByChannel[channelId] ?? []).filter((e) => e.identity !== senderId);
    existing.push(buildEntry(expiresAtMs));
    existing.sort(compareTypingEntries);
    typingByChannel[channelId] = existing;
    return { applied: true, typingByChannel, typingByDirectPeer };
  }

  if (payload.scope === "direct") {
    const peerField = payload.peer_identity?.trim() ?? "";
    // Fail-closed bidirectional DM guard.
    if (
      !trimmedSelf ||
      !peerField ||
      (senderId !== trimmedSelf && peerField !== trimmedSelf)
    ) {
      return { applied: changed, typingByChannel, typingByDirectPeer };
    }
    if (isSelfOrIgnored) {
      return { applied: changed, typingByChannel, typingByDirectPeer };
    }
    if (!payload.is_typing) {
      const removed = removeTypingIdentityFromMap(typingByDirectPeer, senderId, senderId);
      return { applied: changed || removed, typingByChannel, typingByDirectPeer };
    }
    const expiresAtMs = resolveTypingExpiryMs(payload.expires_at, nowMs);
    if (expiresAtMs === null) {
      const removed = removeTypingIdentityFromMap(typingByDirectPeer, senderId, senderId);
      return { applied: changed || removed, typingByChannel, typingByDirectPeer };
    }
    const existing = (typingByDirectPeer[senderId] ?? []).filter((e) => e.identity !== senderId);
    existing.push(buildEntry(expiresAtMs));
    existing.sort(compareTypingEntries);
    typingByDirectPeer[senderId] = existing;
    return { applied: true, typingByChannel, typingByDirectPeer };
  }

  return { applied: changed, typingByChannel, typingByDirectPeer };
}

/**
 * Auto-clears the sender's typing indicator when an incoming message arrives.
 */
export function clearTypingForMessage(params: {
  scope: "channel" | "direct";
  channelId?: string;
  peerIdentity?: string;
  senderIdentity: string;
  typingByChannel: Readonly<Record<string, TypingParticipantEntry[]>>;
  typingByDirectPeer: Readonly<Record<string, TypingParticipantEntry[]>>;
}): {
  changed: boolean;
  typingByChannel: Record<string, TypingParticipantEntry[]>;
  typingByDirectPeer: Record<string, TypingParticipantEntry[]>;
} {
  const senderId = params.senderIdentity.trim();
  const typingByChannel = { ...params.typingByChannel };
  const typingByDirectPeer = { ...params.typingByDirectPeer };
  if (!senderId) {
    return { changed: false, typingByChannel, typingByDirectPeer };
  }
  if (params.scope === "channel") {
    const channelId = params.channelId?.trim() ?? "";
    if (!channelId) {
      return { changed: false, typingByChannel, typingByDirectPeer };
    }
    const changed = removeTypingIdentityFromMap(typingByChannel, channelId, senderId);
    return { changed, typingByChannel, typingByDirectPeer };
  }
  const peerKey = params.peerIdentity?.trim() || senderId;
  const changed = removeTypingIdentityFromMap(typingByDirectPeer, peerKey, senderId);
  return { changed, typingByChannel, typingByDirectPeer };
}

/**
 * Prunes all expired typing entries from both channel and DM maps.
 */
export function pruneExpiredTyping(
  typingByChannel: Readonly<Record<string, TypingParticipantEntry[]>>,
  typingByDirectPeer: Readonly<Record<string, TypingParticipantEntry[]>>,
  nowMs: number,
): {
  changed: boolean;
  typingByChannel: Record<string, TypingParticipantEntry[]>;
  typingByDirectPeer: Record<string, TypingParticipantEntry[]>;
} {
  const ch = pruneTypingBucketMap(typingByChannel, nowMs);
  const dm = pruneTypingBucketMap(typingByDirectPeer, nowMs);
  return {
    changed: ch.changed || dm.changed,
    typingByChannel: ch.map,
    typingByDirectPeer: dm.map,
  };
}

/**
 * Returns the earliest expiry timestamp (ms) across all active typing entries,
 * or `null` when no active typers remain.
 */
export function nextTypingExpiryMs(
  typingByChannel: Readonly<Record<string, TypingParticipantEntry[]>>,
  typingByDirectPeer: Readonly<Record<string, TypingParticipantEntry[]>>,
): number | null {
  let earliest: number | null = null;
  for (const list of Object.values(typingByChannel)) {
    for (const entry of list) {
      if (earliest === null || entry.expiresAtMs < earliest) {
        earliest = entry.expiresAtMs;
      }
    }
  }
  for (const list of Object.values(typingByDirectPeer)) {
    for (const entry of list) {
      if (earliest === null || entry.expiresAtMs < earliest) {
        earliest = entry.expiresAtMs;
      }
    }
  }
  return earliest;
}

/**
 * Mirrors typed channel typing entries into legacy `typingParticipantsByChannel`
 * name arrays for backward compatibility.
 */
export function buildLegacyTypingNamesByChannel(
  typingByChannel: Readonly<Record<string, TypingParticipantEntry[]>>,
): Record<string, string[]> {
  const out: Record<string, string[]> = {};
  for (const [channelId, list] of Object.entries(typingByChannel)) {
    if (list.length > 0) {
      out[channelId] = list.map((e) => e.displayName);
    }
  }
  return out;
}

export function applyReadCursorUpdatedEvent(params: {
  payload: ReadCursorUpdatedPayload;
  localIdentity: string;
  readCursorsByChannel: Readonly<Record<string, ReadCursor[]>>;
  directReadCursorsByPeer: Readonly<Record<string, DirectReadCursor>>;
  directPeerReceiptsByPeer: Readonly<Record<string, PeerReadReceipt>>;
  unreadCountByChannel: Readonly<Record<string, number>>;
  unreadCountByPeer: Readonly<Record<string, number>>;
}): {
  applied: boolean;
  readCursorsByChannel: Record<string, ReadCursor[]>;
  directReadCursorsByPeer: Record<string, DirectReadCursor>;
  directPeerReceiptsByPeer: Record<string, PeerReadReceipt>;
  unreadCountByChannel: Record<string, number>;
  unreadCountByPeer: Record<string, number>;
} {
  const { payload, localIdentity } = params;
  const trimmedSelf = localIdentity.trim();
  const readCursorsByChannel = { ...params.readCursorsByChannel };
  const directReadCursorsByPeer = { ...params.directReadCursorsByPeer };
  const directPeerReceiptsByPeer = { ...params.directPeerReceiptsByPeer };
  const unreadCountByChannel = { ...params.unreadCountByChannel };
  const unreadCountByPeer = { ...params.unreadCountByPeer };

  if (!payload.identity || !payload.last_read_message_id) {
    return {
      applied: false,
      readCursorsByChannel,
      directReadCursorsByPeer,
      directPeerReceiptsByPeer,
      unreadCountByChannel,
      unreadCountByPeer,
    };
  }

  if (payload.scope === "channel") {
    const channelId = payload.channel_id?.trim() ?? "";
    if (!channelId) {
      return {
        applied: false,
        readCursorsByChannel,
        directReadCursorsByPeer,
        directPeerReceiptsByPeer,
        unreadCountByChannel,
        unreadCountByPeer,
      };
    }
    const existingList = readCursorsByChannel[channelId] ?? [];
    const existingForUser = existingList.find((c) => c.identity === payload.identity);
    const meta = mergeReadReceiptMetadata(existingForUser, payload);
    const updatedCursor: ReadCursor = {
      identity: payload.identity,
      channel_id: channelId,
      last_read_message_id: payload.last_read_message_id,
      ...(typeof payload.last_read_seq === "number"
        ? { last_read_seq: payload.last_read_seq }
        : {}),
      unread_count: existingForUser?.unread_count ?? 0,
      updated_at: payload.updated_at || existingForUser?.updated_at || "",
      ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
      ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
      ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
    };
    readCursorsByChannel[channelId] = mergeChannelReadCursors(existingList, [updatedCursor]);
    return {
      applied: true,
      readCursorsByChannel,
      directReadCursorsByPeer,
      directPeerReceiptsByPeer,
      unreadCountByChannel,
      unreadCountByPeer,
    };
  }

  // Direct message scope: fail-closed participant check!
  const peerField = payload.peer_identity?.trim() ?? "";
  if (
    !trimmedSelf ||
    !peerField ||
    (payload.identity !== trimmedSelf && peerField !== trimmedSelf)
  ) {
    return {
      applied: false,
      readCursorsByChannel,
      directReadCursorsByPeer,
      directPeerReceiptsByPeer,
      unreadCountByChannel,
      unreadCountByPeer,
    };
  }

  if (payload.identity === trimmedSelf) {
    const existing = directReadCursorsByPeer[peerField];
    if (shouldAdvanceReadCursor(existing, payload)) {
      directReadCursorsByPeer[peerField] = {
        identity: trimmedSelf,
        peer_identity: peerField,
        last_read_message_id: payload.last_read_message_id,
        ...(typeof payload.last_read_seq === "number"
          ? { last_read_seq: payload.last_read_seq }
          : {}),
        unread_count: existing?.unread_count ?? 0,
        updated_at: payload.updated_at || existing?.updated_at,
      };
      return {
        applied: true,
        readCursorsByChannel,
        directReadCursorsByPeer,
        directPeerReceiptsByPeer,
        unreadCountByChannel,
        unreadCountByPeer,
      };
    }
    return {
      applied: false,
      readCursorsByChannel,
      directReadCursorsByPeer,
      directPeerReceiptsByPeer,
      unreadCountByChannel,
      unreadCountByPeer,
    };
  }

  // Peer read receipt (peer_identity === trimmedSelf); intentionally omits unread_count.
  const peerId = payload.identity;
  const existingPeer = directPeerReceiptsByPeer[peerId];
  const peerMeta = mergeReadReceiptMetadata(existingPeer, payload);
  if (shouldAdvanceReadCursor(existingPeer, payload)) {
    directPeerReceiptsByPeer[peerId] = {
      identity: peerId,
      last_read_message_id: payload.last_read_message_id,
      ...(typeof payload.last_read_seq === "number"
        ? { last_read_seq: payload.last_read_seq }
        : {}),
      updated_at: payload.updated_at || existingPeer?.updated_at,
      ...(peerMeta.display_name !== undefined ? { display_name: peerMeta.display_name } : {}),
      ...(peerMeta.has_avatar !== undefined ? { has_avatar: peerMeta.has_avatar } : {}),
      ...(peerMeta.avatar_etag !== undefined ? { avatar_etag: peerMeta.avatar_etag } : {}),
    };
    return {
      applied: true,
      readCursorsByChannel,
      directReadCursorsByPeer,
      directPeerReceiptsByPeer,
      unreadCountByChannel,
      unreadCountByPeer,
    };
  }
  if (existingPeer && peerMeta.changed) {
    const patchedPeer: PeerReadReceipt = {
      identity: existingPeer.identity,
      last_read_message_id: existingPeer.last_read_message_id,
      ...(typeof existingPeer.last_read_seq === "number"
        ? { last_read_seq: existingPeer.last_read_seq }
        : {}),
      ...(existingPeer.updated_at ? { updated_at: existingPeer.updated_at } : {}),
      ...(peerMeta.display_name !== undefined ? { display_name: peerMeta.display_name } : {}),
      ...(peerMeta.has_avatar !== undefined ? { has_avatar: peerMeta.has_avatar } : {}),
      ...(peerMeta.avatar_etag !== undefined ? { avatar_etag: peerMeta.avatar_etag } : {}),
    };
    directPeerReceiptsByPeer[peerId] = patchedPeer;
    return {
      applied: true,
      readCursorsByChannel,
      directReadCursorsByPeer,
      directPeerReceiptsByPeer,
      unreadCountByChannel,
      unreadCountByPeer,
    };
  }
  return {
    applied: false,
    readCursorsByChannel,
    directReadCursorsByPeer,
    directPeerReceiptsByPeer,
    unreadCountByChannel,
    unreadCountByPeer,
  };
}

/**
 * Computes the outgoing delivery/read-receipt caption matching
 * `docs/ui-reference/imessage-chat-v2/` (`Read` for DM, `Read by N` for channel).
 */
export function formatReadReceiptCaption(params: {
  scope: "channel" | "direct";
  status: ChatDeliveryStatus;
  isLatestSentOutgoing: boolean;
  messageId: string;
  messageSeq?: number;
  selfIdentity: string;
  channelCursors?: readonly ReadCursor[];
  peerReceipt?: PeerReadReceipt | null;
  errorMessage?: string;
}): { kind: "sending" | "failed" | "read" | "delivered" | "none"; text: string } {
  if (params.status === "pending") {
    return { kind: "sending", text: "Sending…" };
  }
  if (params.status === "failed") {
    return { kind: "failed", text: params.errorMessage || "Not sent" };
  }
  if (!params.isLatestSentOutgoing) {
    return { kind: "none", text: "" };
  }

  const hasReadMessage = (cursor: { last_read_message_id: string; last_read_seq?: number }): boolean => {
    if (cursor.last_read_message_id === params.messageId) return true;
    if (
      typeof params.messageSeq === "number" &&
      params.messageSeq > 0 &&
      typeof cursor.last_read_seq === "number" &&
      cursor.last_read_seq >= params.messageSeq
    ) {
      return true;
    }
    return false;
  };

  if (params.scope === "direct") {
    if (params.peerReceipt && hasReadMessage(params.peerReceipt)) {
      return { kind: "read", text: "Read" };
    }
    return { kind: "delivered", text: "Delivered" };
  }

  const readers = (params.channelCursors ?? []).filter(
    (c) => c.identity !== params.selfIdentity && hasReadMessage(c),
  );
  if (readers.length > 0) {
    return { kind: "read", text: `Read by ${readers.length}` };
  }
  return { kind: "delivered", text: "Delivered" };
}

/**
 * Applies a public SSE event from GET /api/v1/events to local channels/presence arrays.
 */
export function applyPublicEvent(
  channels: readonly Channel[],
  participants: readonly PresenceParticipant[],
  event: PublicEvent,
  liveStreamsByChannel?: Readonly<Record<string, LiveStream[]>>,
  localIdentity?: string | null,
): {
  channels: Channel[];
  participants: PresenceParticipant[];
  liveStreamsByChannel?: Record<string, LiveStream[]>;
  messageCreated?: { channelId: string; entry: ChatMessageEntry };
  messageUpdated?: { channelId: string; entry: ChatMessageEntry };
  messageDeleted?: { channelId: string; entry: ChatMessageEntry };
  directMessageCreated?: { peerIdentity: string; entry: ChatMessageEntry };
  directMessageUpdated?: { peerIdentity: string; entry: ChatMessageEntry };
  directMessageDeleted?: { peerIdentity: string; entry: ChatMessageEntry };
  messageReactionsUpdated?: MessageReactionsUpdatedPayload;
  readCursorUpdated?: ReadCursorUpdatedPayload;
  typingUpdated?: TypingUpdatedPayload;
  systemNotice?: string;
} {
  switch (event.type) {
    case "channel_created": {
      if (!event.channel) {
        return {
          channels: [...channels],
          participants: [...participants],
          ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        };
      }
      const exists = channels.some((c) => c.id === event.channel!.id);
      const next = exists
        ? channels.map((c) => (c.id === event.channel!.id ? event.channel! : c))
        : [...channels, event.channel];
      return {
        channels: next,
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
      };
    }
    case "channel_updated": {
      if (!event.channel) {
        return {
          channels: [...channels],
          participants: [...participants],
          ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        };
      }
      const exists = channels.some((c) => c.id === event.channel!.id);
      const next = exists
        ? channels.map((c) => (c.id === event.channel!.id ? event.channel! : c))
        : [...channels, event.channel];
      return {
        channels: next,
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
      };
    }
    case "channel_deleted": {
      const targetId = event.channel_id ?? event.channel?.id;
      if (!targetId) {
        return {
          channels: [...channels],
          participants: [...participants],
          ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        };
      }
      let nextLive: Record<string, LiveStream[]> | undefined;
      if (liveStreamsByChannel) {
        nextLive = { ...liveStreamsByChannel };
        delete nextLive[targetId];
      }
      return {
        channels: channels.filter((c) => c.id !== targetId),
        participants: participants.filter((p) => p.channel_id !== targetId),
        ...(nextLive ? { liveStreamsByChannel: nextLive } : {}),
      };
    }
    case "presence_updated": {
      if (Array.isArray(event.participants)) {
        return {
          channels: [...channels],
          participants: event.participants.filter(
            (p) => !isMixerServiceIdentity(p.identity),
          ),
          ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        };
      }
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
      };
    }
    case "live_stream_started":
    case "live_stream_updated":
    case "live_stream_ended": {
      const nextLive = applyLiveStreamEvent(liveStreamsByChannel ?? {}, event);
      return {
        channels: [...channels],
        participants: [...participants],
        liveStreamsByChannel: nextLive,
      };
    }
    case "message_created": {
      const msg = event.message;
      const isDirectLeak =
        !msg ||
        msg.scope === "direct" ||
        (typeof msg.recipient_identity === "string" && msg.recipient_identity.trim().length > 0);
      const channelId = event.channel_id ?? msg?.channel_id ?? "";
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(!isDirectLeak && channelId
          ? { messageCreated: { channelId, entry: dtoToChatMessageEntry(msg, channelId) } }
          : {}),
      };
    }
    case "message_updated": {
      const msg = event.message;
      const isDirectLeak =
        !msg ||
        msg.scope === "direct" ||
        (typeof msg.recipient_identity === "string" && msg.recipient_identity.trim().length > 0);
      const channelId = event.channel_id ?? msg?.channel_id ?? "";
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(!isDirectLeak && channelId
          ? { messageUpdated: { channelId, entry: dtoToChatMessageEntry(msg, channelId) } }
          : {}),
      };
    }
    case "direct_message_created": {
      const msg = event.message;
      const peerIdentity = resolveDirectPeerIdentity(msg, localIdentity);
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(msg && peerIdentity
          ? {
              directMessageCreated: {
                peerIdentity,
                entry: dtoToChatMessageEntry({ ...msg, mention_all: undefined }),
              },
            }
          : {}),
      };
    }
    case "direct_message_updated": {
      const msg = event.message;
      const peerIdentity = resolveDirectPeerIdentity(msg, localIdentity);
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(msg && peerIdentity
          ? {
              directMessageUpdated: {
                peerIdentity,
                entry: dtoToChatMessageEntry({ ...msg, mention_all: undefined }),
              },
            }
          : {}),
      };
    }
    case "message_deleted": {
      const msg = event.message;
      const isDirectLeak =
        !msg ||
        msg.scope === "direct" ||
        (typeof msg.recipient_identity === "string" && msg.recipient_identity.trim().length > 0);
      const channelId = event.channel_id ?? msg?.channel_id ?? "";
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(!isDirectLeak && channelId
          ? {
              messageDeleted: {
                channelId,
                entry: dtoToChatMessageEntry(
                  { ...msg, deleted_at: msg.deleted_at || event.timestamp || new Date().toISOString() },
                  channelId,
                ),
              },
            }
          : {}),
      };
    }
    case "direct_message_deleted": {
      const msg = event.message;
      const peerIdentity = resolveDirectPeerIdentity(msg, localIdentity);
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(msg && peerIdentity
          ? {
              directMessageDeleted: {
                peerIdentity,
                entry: dtoToChatMessageEntry({
                  ...msg,
                  mention_all: undefined,
                  deleted_at: msg.deleted_at || event.timestamp || new Date().toISOString(),
                }),
              },
            }
          : {}),
      };
    }
    case "message_reactions_updated": {
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(event.reaction ? { messageReactionsUpdated: event.reaction } : {}),
      };
    }
    case "read_cursor_updated": {
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(event.read_cursor ? { readCursorUpdated: event.read_cursor } : {}),
      };
    }
    case "typing_updated": {
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
        ...(event.typing ? { typingUpdated: event.typing } : {}),
      };
    }
    default:
      return {
        channels: [...channels],
        participants: [...participants],
        ...(liveStreamsByChannel ? { liveStreamsByChannel: { ...liveStreamsByChannel } } : {}),
      };
  }
}

function formatMinuteKey(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return iso.slice(0, 16);
  const h = String(date.getHours()).padStart(2, "0");
  const m = String(date.getMinutes()).padStart(2, "0");
  return `${date.getFullYear()}-${date.getMonth()}-${date.getDate()} ${h}:${m}`;
}

export function formatShortTime(iso: string): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const h = String(date.getHours()).padStart(2, "0");
  const m = String(date.getMinutes()).padStart(2, "0");
  return `${h}:${m}`;
}

/**
 * Groups consecutive messages from the same sender into visual bubbles and shows
 * timestamps only when crossing a minute boundary or at the end of a group
 * (per screens-catalog.md §5). Adjacent identical system events are deduplicated.
 * Also computes iMessage bubble positions (`single`/`first`/`middle`/`last`),
 * curved tail visibility (suppressed when followed by image attachments in the
 * same message), centered time-separator headers (>= 15 min / day change), and
 * the latest sent outgoing message eligible for a "Delivered" caption.
 */
export function groupChatMessages(
  entries: readonly ChatMessageEntry[],
  selfIdentity: string | null,
  now: Date = new Date(),
): ChatMessageGroup[] {
  let latestSentOutgoingId: string | null = null;
  for (let i = entries.length - 1; i >= 0; i -= 1) {
    const e = entries[i];
    if (
      e.kind === "chat" &&
      selfIdentity !== null &&
      e.senderId === selfIdentity &&
      e.status === "sent"
    ) {
      latestSentOutgoingId = e.id;
      break;
    }
  }

  const groups: ChatMessageGroup[] = [];
  let lastTimestampIso: string | null = null;

  for (const entry of entries) {
    if (entry.kind === "system") {
      const prev = groups[groups.length - 1];
      if (prev && prev.kind === "system" && prev.items[0]?.entry.body === entry.body) {
        continue;
      }
      groups.push({
        key: `sys-${entry.id}`,
        kind: "system",
        senderId: "system",
        senderName: "System",
        isSelf: false,
        timeSeparatorLabel: null,
        items: [
          {
            entry,
            showTimestamp: false,
            timeLabel: formatShortTime(entry.sentAtIso),
            position: "single",
            showsTail: false,
            effectiveShowsTail: false,
            isLatestSentOutgoing: false,
          },
        ],
      });
      continue;
    }

    const needsSeparator = shouldInsertTimeSeparator(lastTimestampIso, entry.sentAtIso);
    const prev = groups[groups.length - 1];
    const canAppendToPrev =
      !needsSeparator &&
      prev &&
      prev.kind === "chat" &&
      prev.senderId === entry.senderId &&
      prev.items[0]?.entry.variant === entry.variant &&
      (prev.items[0]?.entry.recipientIdentity ?? "") === (entry.recipientIdentity ?? "");

    const item: ChatMessageGroupItem = {
      entry,
      showTimestamp: false,
      timeLabel: formatShortTime(entry.sentAtIso),
      position: "single",
      showsTail: true,
      effectiveShowsTail: true,
      isLatestSentOutgoing: entry.id === latestSentOutgoingId,
    };

    if (canAppendToPrev) {
      prev.items.push(item);
    } else {
      groups.push({
        key: `grp-${entry.id}`,
        kind: "chat",
        senderId: entry.senderId,
        senderName: entry.senderName,
        isSelf: selfIdentity !== null && entry.senderId === selfIdentity,
        timeSeparatorLabel: needsSeparator ? formatTimeSeparatorLabel(entry.sentAtIso, now) : null,
        items: [item],
      });
    }
    lastTimestampIso = entry.sentAtIso;
  }

  for (const group of groups) {
    if (group.kind !== "chat") continue;
    const count = group.items.length;
    for (let i = 0; i < count; i += 1) {
      const curr = group.items[i];
      const next = group.items[i + 1];
      const position = computeBubblePosition(i, count);
      curr.position = position;
      curr.showsTail = bubbleShowsTail(position);
      curr.effectiveShowsTail = resolveMessageTails(position, curr.entry.body.length > 0).showsTextTail;
      if (!next) {
        curr.showTimestamp = true;
      } else if (formatMinuteKey(curr.entry.sentAtIso) !== formatMinuteKey(next.entry.sentAtIso)) {
        curr.showTimestamp = true;
      }
    }
  }
  return groups;
}

/**
 * Determines whether a chat group shows (and pins while scrolling) its sender
 * ID pill header. Incoming peer groups and legacy inline PM cards in channel
 * view show headers; regular outgoing self bubbles (channel view, dedicated DM
 * threads, and outgoing `friend`-variant messages) and system pills do not.
 */
export function shouldShowChatSenderHeader(
  group: Pick<ChatMessageGroup, "kind" | "isSelf" | "items">,
  isDirectMode: boolean,
): boolean {
  if (group.kind !== "chat") return false;
  if (!isDirectMode && group.items[0]?.entry.variant === "pm") return true;
  return !group.isSelf;
}

export interface TextSegment {
  type: "text" | "link";
  value: string;
}

const SAFE_URL_RE = /https?:\/\/[^\s<>"')]+/g;

/**
 * Splits plain text into literal text and safe `http(s)` link segments so chat
 * bubbles never rely on `dangerouslySetInnerHTML`.
 */
export function tokenizeSafeMessageLinks(text: string): TextSegment[] {
  const segments: TextSegment[] = [];
  let lastIndex = 0;
  SAFE_URL_RE.lastIndex = 0;
  let match: RegExpExecArray | null = SAFE_URL_RE.exec(text);
  while (match !== null) {
    if (match.index > lastIndex) {
      segments.push({ type: "text", value: text.slice(lastIndex, match.index) });
    }
    const rawUrl = match[0];
    try {
      const parsed = new URL(rawUrl);
      if (parsed.protocol === "http:" || parsed.protocol === "https:") {
        segments.push({ type: "link", value: parsed.toString() });
      } else {
        segments.push({ type: "text", value: rawUrl });
      }
    } catch {
      segments.push({ type: "text", value: rawUrl });
    }
    lastIndex = match.index + rawUrl.length;
    match = SAFE_URL_RE.exec(text);
  }
  if (lastIndex < text.length) {
    segments.push({ type: "text", value: text.slice(lastIndex) });
  }
  return segments.length > 0 ? segments : [{ type: "text", value: text }];
}

export interface FormattedQoSRow {
  label: string;
  value: string;
  tone?: LatencyTone;
}

export function formatQoSRows(qos: MediaQoSSnapshot | null): FormattedQoSRow[] {
  if (!qos) {
    return [
      { label: "Quality", value: "Unavailable" },
      { label: "RTT", value: "—" },
      { label: "Jitter", value: "—" },
      { label: "Packet Loss", value: "—" },
      { label: "Bitrate", value: "—" },
      { label: "Codec", value: "—" },
      { label: "Transport", value: "—" },
      { label: "ICE State", value: "—" },
    ];
  }
  const lossPct =
    qos.packet_loss_ratio !== null ? `${(qos.packet_loss_ratio * 100).toFixed(2)}%` : "—";
  return [
    {
      label: "Quality",
      value: qos.connection_quality.charAt(0).toUpperCase() + qos.connection_quality.slice(1),
      tone:
        qos.connection_quality === "excellent" || qos.connection_quality === "good"
          ? "good"
          : qos.connection_quality === "poor"
            ? "warn"
            : qos.connection_quality === "lost"
              ? "bad"
              : "unknown",
    },
    {
      label: "RTT",
      value: qos.rtt_ms !== null ? `${qos.rtt_ms.toFixed(1)} ms` : "—",
      tone: classifyLatencyTone(qos.rtt_ms),
    },
    {
      label: "Jitter",
      value: qos.jitter_ms !== null ? `${qos.jitter_ms.toFixed(1)} ms` : "—",
    },
    {
      label: "Packet Loss",
      value: lossPct,
      tone:
        qos.packet_loss_ratio === null
          ? "unknown"
          : qos.packet_loss_ratio <= 0.01
            ? "good"
            : qos.packet_loss_ratio <= 0.05
              ? "warn"
              : "bad",
    },
    {
      label: "Bitrate",
      value: qos.bitrate_kbps !== null ? `${qos.bitrate_kbps.toFixed(1)} kbps` : "—",
    },
    {
      label: "Codec",
      value: qos.audio_codec ? qos.audio_codec.toUpperCase() : "—",
    },
    {
      label: "Transport",
      value: qos.transport_type.toUpperCase(),
    },
    {
      label: "ICE State",
      value: qos.ice_state.charAt(0).toUpperCase() + qos.ice_state.slice(1),
    },
  ];
}

export function formatAudioProfileBadge(profile: Channel["audio_profile"]): string | null {
  switch (profile) {
    case "music_hifi":
      return "Hi-Fi";
    case "low_bandwidth":
      return "Low BW";
    default:
      return null;
  }
}

export function getInitials(name: string): string {
  const trimmed = name.trim();
  if (!trimmed) return "?";
  const parts = trimmed.split(/\s+/).filter(Boolean);
  if (parts.length >= 2) {
    return `${parts[0][0]}${parts[1][0]}`.toUpperCase();
  }
  return trimmed.slice(0, 2).toUpperCase();
}

export function getUploadedAttachmentIds(
  pending: readonly PendingAttachmentState[],
): string[] {
  const rawIds: string[] = [];
  for (const item of pending) {
    if (item.status === "uploaded" && item.attachment?.id) {
      rawIds.push(item.attachment.id);
    }
  }
  return validateAttachmentIds(rawIds);
}

export function hasInFlightPendingAttachments(
  pending: readonly PendingAttachmentState[],
): boolean {
  return pending.some((item) => item.status === "compressing" || item.status === "uploading");
}

export function canSendComposerDraft(
  draft: string,
  pending: readonly PendingAttachmentState[],
): boolean {
  if (hasInFlightPendingAttachments(pending)) return false;
  if (draft.trim().length > 0) return true;
  return getUploadedAttachmentIds(pending).length > 0;
}

export function collectChannelGalleryAttachmentIds(
  entries: readonly ChatMessageEntry[],
): string[] {
  const rawIds: string[] = [];
  for (const entry of entries) {
    if (entry.attachmentIds && entry.attachmentIds.length > 0) {
      rawIds.push(...entry.attachmentIds);
    }
  }
  return validateAttachmentIds(rawIds, Number.MAX_SAFE_INTEGER);
}

export interface ImagePreviewSize {
  width: number;
  height: number;
}

/**
 * Computes aspect-ratio-preserving bounded dimensions for inline and pending
 * chat image previews, mirroring Apple `MumboImageAspectSizer`.
 * Guards against invalid metadata and never upscales small images past 1×.
 */
const REMEMBERED_IMAGE_SIZE_LIMIT = 512;
const rememberedImageSizes = new Map<string, ImagePreviewSize>();

/** Remembers a decoded image's natural size so its row keeps its height when remounted. */
export function rememberImageSize(attachmentId: string, width: number, height: number): void {
  if (!(width > 0) || !(height > 0)) return;
  rememberedImageSizes.delete(attachmentId);
  rememberedImageSizes.set(attachmentId, { width, height });
  if (rememberedImageSizes.size > REMEMBERED_IMAGE_SIZE_LIMIT) {
    const oldest = rememberedImageSizes.keys().next().value;
    if (oldest !== undefined) rememberedImageSizes.delete(oldest);
  }
}

export function clearRememberedImageSizes(): void {
  rememberedImageSizes.clear();
}

/** Timeline size of a single image: metadata, then remembered size, else null when unknown. */
export function resolveChatImageSize(
  attachmentId: string,
  metadata?: { width?: number; height?: number } | null,
): ImagePreviewSize | null {
  const known = computeImagePreviewSize(metadata?.width, metadata?.height);
  if (known) return known;
  const remembered = rememberedImageSizes.get(attachmentId);
  return remembered ? computeImagePreviewSize(remembered.width, remembered.height) : null;
}

/**
 * Estimated height of a timeline group that has not been laid out yet. Used as
 * its `contain-intrinsic-size` so the scrollbar does not jump when groups with
 * images scroll into view; the browser swaps in the measured height afterwards.
 */
export function estimateChatGroupHeight(
  group: Pick<ChatMessageGroup, "items" | "isSelf" | "timeSeparatorLabel">,
  attachmentsById: Readonly<Record<string, { width?: number; height?: number } | undefined>>,
): number {
  let height = (group.timeSeparatorLabel ? 32 : 0) + (group.isSelf ? 0 : 34);
  for (const { entry } of group.items) {
    const ids = entry.attachmentIds ?? [];
    if (ids.length === 1) {
      const size = resolveChatImageSize(ids[0], attachmentsById[ids[0]]);
      height += (size?.height ?? CHAT_IMAGE_FALLBACK_HEIGHT_PX) + 3;
    } else if (ids.length > 1) {
      height += 216 + 3;
    }
    if (entry.body.length > 0) {
      const lines = entry.body
        .split("\n")
        .reduce((sum, line) => sum + Math.max(1, Math.ceil(line.length / 60)), 0);
      height += 20 + lines * 19 + 2;
    }
  }
  return Math.round(height);
}

export function computeImagePreviewSize(
  naturalWidth: number | null | undefined,
  naturalHeight: number | null | undefined,
  options: {
    maxWidth?: number;
    maxHeight?: number;
    allowUpscale?: boolean;
  } = {},
): ImagePreviewSize | null {
  const maxWidth = options.maxWidth ?? CHAT_IMAGE_MAX_WIDTH_PX;
  const maxHeight = options.maxHeight ?? CHAT_IMAGE_MAX_HEIGHT_PX;
  if (
    typeof naturalWidth !== "number" ||
    typeof naturalHeight !== "number" ||
    !Number.isFinite(naturalWidth) ||
    !Number.isFinite(naturalHeight) ||
    !Number.isFinite(maxWidth) ||
    !Number.isFinite(maxHeight) ||
    naturalWidth <= 0 ||
    naturalHeight <= 0 ||
    maxWidth <= 0 ||
    maxHeight <= 0
  ) {
    return null;
  }

  let scale = Math.min(maxWidth / naturalWidth, maxHeight / naturalHeight);
  if (!options.allowUpscale) {
    scale = Math.min(scale, 1);
  }
  return {
    width: Math.max(1, Math.round(naturalWidth * scale)),
    height: Math.max(1, Math.round(naturalHeight * scale)),
  };
}

// MARK: - NeoMumble Chrome v3 Pure Helpers (#535)

/**
 * Exact concentric geometry for chat sender header pills (`D = H - 2p`).
 * Mirrors Apple `MumboChatHeaderMetrics` in `docs/ui-reference/neomumble-chrome-v3/`.
 */
export interface ConcentricSenderPillMetrics {
  height: number;
  padding: number;
  borderWidth: number;
  innerPadding: number;
  radius: number;
  avatarDiameter: number;
  avatarRadius: number;
  centerX: number;
  centerY: number;
}

export const SENDER_PILL_DEFAULT_HEIGHT_PX = 24;
export const SENDER_PILL_DEFAULT_PADDING_PX = 3;
export const SENDER_PILL_DEFAULT_BORDER_PX = 1;

export function getConcentricSenderPillMetrics(
  heightPx: number = SENDER_PILL_DEFAULT_HEIGHT_PX,
  paddingPx: number = SENDER_PILL_DEFAULT_PADDING_PX,
  borderWidthPx: number = SENDER_PILL_DEFAULT_BORDER_PX,
): ConcentricSenderPillMetrics {
  const borderWidth = Number.isFinite(borderWidthPx) ? Math.max(0, borderWidthPx) : SENDER_PILL_DEFAULT_BORDER_PX;
  const padding = Number.isFinite(paddingPx) ? Math.max(borderWidth, paddingPx) : Math.max(borderWidth, SENDER_PILL_DEFAULT_PADDING_PX);
  const rawHeight = Number.isFinite(heightPx) ? heightPx : SENDER_PILL_DEFAULT_HEIGHT_PX;
  const height = Math.max(rawHeight, 2 * padding + 12);
  const radius = height / 2;
  const avatarDiameter = height - 2 * padding;
  const avatarRadius = radius - padding;
  const innerPadding = Math.max(0, padding - borderWidth);
  return {
    height,
    padding,
    borderWidth,
    innerPadding,
    radius,
    avatarDiameter,
    avatarRadius,
    centerX: radius,
    centerY: radius,
  };
}

/**
 * Hidden-by-default pull-to-reveal capsule sidebar search state machine.
 * Mirrors Apple `SidebarSearchState` & `SidebarSearchPullCooldown` in
 * `docs/ui-reference/apple-native-parity/`.
 */
export const SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX = 28;
export const SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX = 18;
export const SIDEBAR_SEARCH_WHEEL_REVEAL_THRESHOLD_PX = 24;
export const SIDEBAR_SEARCH_COOLDOWN_MS = 280;
export const SIDEBAR_SEARCH_WHEEL_IDLE_RESET_MS = 180;

export interface SidebarSearchState {
  revealed: boolean;
  focused: boolean;
  query: string;
  shouldShowBar: boolean;
  lastTransitionAtMs?: number;
}

export type SidebarSearchAction =
  | { type: "pull"; offsetPx: number; nowMs?: number }
  | { type: "pull_dismiss"; offsetPx: number; nowMs?: number }
  | { type: "shortcut_focus"; nowMs?: number }
  | { type: "focus"; nowMs?: number }
  | { type: "blur"; nowMs?: number }
  | { type: "query_change"; query: string; nowMs?: number }
  | { type: "escape"; nowMs?: number }
  | { type: "blank_tap"; nowMs?: number };

export const INITIAL_SIDEBAR_SEARCH_STATE: Readonly<SidebarSearchState> = Object.freeze({
  revealed: false,
  focused: false,
  query: "",
  shouldShowBar: false,
});

function finalizeSidebarSearchState(
  revealed: boolean,
  focused: boolean,
  query: string,
  lastTransitionAtMs?: number,
): SidebarSearchState {
  const shouldShowBar = revealed || focused || query.trim().length > 0;
  return {
    revealed,
    focused,
    query,
    shouldShowBar,
    ...(typeof lastTransitionAtMs === "number" ? { lastTransitionAtMs } : {}),
  };
}

function canTransitionWithCooldown(
  state: SidebarSearchState,
  nowMs?: number,
): boolean {
  if (typeof nowMs !== "number" || !Number.isFinite(nowMs)) return true;
  if (typeof state.lastTransitionAtMs !== "number" || !Number.isFinite(state.lastTransitionAtMs)) {
    return true;
  }
  return nowMs - state.lastTransitionAtMs >= SIDEBAR_SEARCH_COOLDOWN_MS;
}

export function reduceSidebarSearchState(
  state: SidebarSearchState,
  action: SidebarSearchAction,
): SidebarSearchState {
  switch (action.type) {
    case "pull": {
      const offset = Number.isFinite(action.offsetPx) ? action.offsetPx : 0;
      const hasQuery = state.query.trim().length > 0;
      if (offset >= SIDEBAR_SEARCH_REVEAL_THRESHOLD_PX) {
        if (!state.shouldShowBar && !canTransitionWithCooldown(state, action.nowMs)) {
          return state;
        }
        return finalizeSidebarSearchState(
          true,
          state.focused,
          state.query,
          state.shouldShowBar ? state.lastTransitionAtMs : action.nowMs,
        );
      }
      if (offset <= -SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX && !hasQuery) {
        if (!state.shouldShowBar) return state;
        if (!canTransitionWithCooldown(state, action.nowMs)) return state;
        return finalizeSidebarSearchState(false, false, state.query, action.nowMs);
      }
      return finalizeSidebarSearchState(
        state.revealed,
        state.focused,
        state.query,
        state.lastTransitionAtMs,
      );
    }
    case "pull_dismiss": {
      const offset = Number.isFinite(action.offsetPx) ? action.offsetPx : 0;
      const hasQuery = state.query.trim().length > 0;
      if (offset <= -SIDEBAR_SEARCH_DISMISS_THRESHOLD_PX && !hasQuery && state.shouldShowBar) {
        if (!canTransitionWithCooldown(state, action.nowMs)) return state;
        return finalizeSidebarSearchState(false, false, state.query, action.nowMs);
      }
      return finalizeSidebarSearchState(
        state.revealed,
        state.focused,
        state.query,
        state.lastTransitionAtMs,
      );
    }
    case "shortcut_focus":
      return finalizeSidebarSearchState(true, true, state.query, action.nowMs ?? state.lastTransitionAtMs);
    case "focus":
      return finalizeSidebarSearchState(true, true, state.query, action.nowMs ?? state.lastTransitionAtMs);
    case "blur": {
      const hasQuery = state.query.trim().length > 0;
      return finalizeSidebarSearchState(hasQuery, false, state.query, action.nowMs ?? state.lastTransitionAtMs);
    }
    case "query_change": {
      const nextQuery = action.query;
      const hasQuery = nextQuery.trim().length > 0;
      const nextRevealed = hasQuery ? true : state.revealed || state.focused;
      return finalizeSidebarSearchState(nextRevealed, state.focused, nextQuery, state.lastTransitionAtMs);
    }
    case "escape":
      return finalizeSidebarSearchState(false, false, "", action.nowMs ?? state.lastTransitionAtMs);
    case "blank_tap": {
      const hasQuery = state.query.trim().length > 0;
      return finalizeSidebarSearchState(hasQuery, false, state.query, action.nowMs ?? state.lastTransitionAtMs);
    }
    default:
      return state;
  }
}

/**
 * Sidebar display and interaction classification derived from channel ACL permissions,
 * password flag, and sub-channel presence.
 * Mirrors Apple `MumboChannelPresentationKind` (docs/ui-reference/channel-tree-categories/README.md).
 */
export type ChannelPresentationKind =
  | "channel"
  | "passwordChannel"
  | "categoryFolder"
  | "restrictedChannel";

export type ChannelRowTrigger = "click" | "dblclick" | "enter" | "space";
export type ChannelRowAction = "select" | "join" | "toggle_collapse" | "none";

export type ChannelPresentationInput = Pick<Channel, "my_permissions"> & {
  has_password?: boolean;
};

export interface ChannelRowPresentation {
  kind: ChannelPresentationKind;
  isEnterable: boolean;
  isCategoryFolder: boolean;
  showsJoinAction: boolean;
  usesCardSurfaceWhenUnselected: boolean;
  showsTrailingPasswordBadge: boolean;
  showsTrailingRestrictedBadge: boolean;
  leadingIcon: "hash" | "folder" | "folder-fill" | "lock-slash";
  leadingIconLabel: string;
  restingOpacity: number;
}

/**
 * Returns whether the caller may enter the channel based on evaluated ACL permissions.
 * Missing `my_permissions` defaults to enterable to prevent false lockouts.
 */
export function isChannelEnterable(channel: Pick<Channel, "my_permissions">): boolean {
  return channel.my_permissions?.enter !== false;
}

/**
 * Derives the 4-state sidebar presentation role for a channel tree node.
 * Precedence: restricted (`my_permissions.enter === false`) overrides `has_password === true`.
 */
export function classifyChannelPresentationKind(
  channel: ChannelPresentationInput,
  hasSubChannels: boolean,
): ChannelPresentationKind {
  if (!isChannelEnterable(channel)) {
    return hasSubChannels ? "categoryFolder" : "restrictedChannel";
  }
  if (channel.has_password === true) {
    return "passwordChannel";
  }
  return "channel";
}

/**
 * Resolves visual tokens and menu visibility flags for a channel row.
 */
export function getChannelRowPresentation(
  kind: ChannelPresentationKind,
  isExpanded = true,
): ChannelRowPresentation {
  switch (kind) {
    case "channel":
      return {
        kind,
        isEnterable: true,
        isCategoryFolder: false,
        showsJoinAction: true,
        usesCardSurfaceWhenUnselected: true,
        showsTrailingPasswordBadge: false,
        showsTrailingRestrictedBadge: false,
        leadingIcon: "hash",
        leadingIconLabel: "Channel",
        restingOpacity: 1.0,
      };
    case "passwordChannel":
      return {
        kind,
        isEnterable: true,
        isCategoryFolder: false,
        showsJoinAction: true,
        usesCardSurfaceWhenUnselected: true,
        showsTrailingPasswordBadge: true,
        showsTrailingRestrictedBadge: false,
        leadingIcon: "hash",
        leadingIconLabel: "Password-protected channel",
        restingOpacity: 1.0,
      };
    case "categoryFolder":
      return {
        kind,
        isEnterable: false,
        isCategoryFolder: true,
        showsJoinAction: false,
        usesCardSurfaceWhenUnselected: false,
        showsTrailingPasswordBadge: false,
        showsTrailingRestrictedBadge: false,
        leadingIcon: isExpanded ? "folder" : "folder-fill",
        leadingIconLabel: "Category folder",
        restingOpacity: 1.0,
      };
    case "restrictedChannel":
      return {
        kind,
        isEnterable: false,
        isCategoryFolder: false,
        showsJoinAction: false,
        usesCardSurfaceWhenUnselected: false,
        showsTrailingPasswordBadge: false,
        showsTrailingRestrictedBadge: false,
        leadingIcon: "lock-slash",
        leadingIconLabel: "Restricted channel",
        restingOpacity: 0.78,
      };
  }
}

/**
 * Resolves pointer/keyboard row interaction semantics with non-enterable join gating.
 * Double-clicking or pressing Enter on non-enterable nodes never triggers join.
 */
export function resolveChannelRowAction(
  kind: ChannelPresentationKind,
  trigger: ChannelRowTrigger,
): ChannelRowAction {
  switch (kind) {
    case "categoryFolder":
      if (trigger === "dblclick") return "none";
      return "toggle_collapse";
    case "restrictedChannel":
      if (trigger === "dblclick") return "none";
      return "select";
    case "channel":
    case "passwordChannel":
      if (trigger === "dblclick" || trigger === "enter") return "join";
      return "select";
  }
}

/**
 * Checks whether a channel carries the ACL `move` permission (defaulting strictly to `false`).
 */
export function hasChannelMovePermission(channel: Pick<Channel, "my_permissions"> | undefined): boolean {
  return channel?.my_permissions?.move === true;
}

/**
 * Evaluates whether the local user may move `participantIdentity` from `sourceChannelId`
 * to an optional `targetChannelId` (`#531` + Apple `#532` parity).
 */
export function canMoveParticipant(params: {
  participantIdentity: string;
  selfIdentity: string;
  sourceChannelId: string;
  targetChannelId?: string;
  channels: readonly Channel[];
  canModerateParticipants?: boolean;
}): boolean {
  const {
    participantIdentity,
    selfIdentity,
    sourceChannelId,
    targetChannelId,
    channels,
    canModerateParticipants = false,
  } = params;
  if (!participantIdentity || !sourceChannelId) return false;
  if (targetChannelId !== undefined && targetChannelId === sourceChannelId) return false;

  const isSelf = Boolean(selfIdentity) && participantIdentity === selfIdentity;
  if (isSelf) {
    if (targetChannelId !== undefined) {
      return channels.some((c) => c.id === targetChannelId);
    }
    return channels.some((c) => c.id !== sourceChannelId);
  }

  if (canModerateParticipants) {
    if (targetChannelId !== undefined) {
      return channels.some((c) => c.id === targetChannelId);
    }
    return channels.some((c) => c.id !== sourceChannelId);
  }

  const source = channels.find((c) => c.id === sourceChannelId);
  if (!hasChannelMovePermission(source)) return false;

  if (targetChannelId !== undefined) {
    const target = channels.find((c) => c.id === targetChannelId);
    return hasChannelMovePermission(target);
  }
  return channels.some((c) => c.id !== sourceChannelId && hasChannelMovePermission(c));
}

export type DragMoveResolution =
  | { allowed: true; mode: "self_join" | "peer_move" }
  | {
      allowed: false;
      mode: "none";
      reason: "same_channel" | "not_found" | "unauthorized";
    };

/**
 * Resolves a drag-to-move drop target into `self_join`, `peer_move`, or a clean rejection.
 */
export function resolveParticipantDragMove(params: {
  sourceChannelId: string;
  targetChannelId: string;
  identity: string;
  selfIdentity: string;
  channels: readonly Channel[];
  canModerateParticipants?: boolean;
}): DragMoveResolution {
  const {
    sourceChannelId,
    targetChannelId,
    identity,
    selfIdentity,
    channels,
    canModerateParticipants = false,
  } = params;

  if (!sourceChannelId || !targetChannelId || !identity) {
    return { allowed: false, mode: "none", reason: "not_found" };
  }
  if (sourceChannelId === targetChannelId) {
    return { allowed: false, mode: "none", reason: "same_channel" };
  }
  const sourceExists = channels.some((c) => c.id === sourceChannelId);
  const targetExists = channels.some((c) => c.id === targetChannelId);
  if (!sourceExists || !targetExists) {
    return { allowed: false, mode: "none", reason: "not_found" };
  }
  const isSelf = Boolean(selfIdentity) && identity === selfIdentity;
  if (isSelf) {
    return { allowed: true, mode: "self_join" };
  }
  if (
    canMoveParticipant({
      participantIdentity: identity,
      selfIdentity,
      sourceChannelId,
      targetChannelId,
      channels,
      canModerateParticipants,
    })
  ) {
    return { allowed: true, mode: "peer_move" };
  }
  return { allowed: false, mode: "none", reason: "unauthorized" };
}

/**
 * Validates whether an optional participant `avatar_url` is safe to render in `<img src>`.
 * Permits only relative root paths (`/…`) and `http:` / `https:` URLs (never `javascript:` or `data:`).
 */
export function sanitizeAvatarUrl(raw: string | undefined | null): string | null {
  if (typeof raw !== "string") return null;
  const trimmed = raw.trim();
  if (!trimmed) return null;
  if (trimmed.startsWith("/") && !trimmed.startsWith("//")) {
    return trimmed;
  }
  try {
    const parsed = new URL(trimmed);
    if (parsed.protocol === "https:" || parsed.protocol === "http:") {
      return parsed.toString();
    }
  } catch {
    return null;
  }
  return null;
}

/**
 * Determines whether a peer move should fall back cleanly to the admin move endpoint
 * without flashing an error banner.
 */
export function shouldFallbackToAdminMove(params: {
  canModerateParticipants: boolean;
  activeJoinToken: string | null | undefined;
  aclError?: { status?: number; code?: string } | null;
}): boolean {
  if (!params.canModerateParticipants) return false;
  const hasToken = Boolean(params.activeJoinToken && params.activeJoinToken.trim().length > 0);
  if (!hasToken) return true;
  if (
    params.aclError &&
    params.aclError.status === 403 &&
    params.aclError.code === "move_permission_denied"
  ) {
    return true;
  }
  return false;
}

/**
 * Formats an error from `POST /api/v1/channels/{id}/participants/{identity}/move`
 * or its admin fallback without exposing sensitive credentials or passwords.
 */
export function describeMoveError(
  error: unknown,
  secrets: readonly (string | null | undefined)[] = [],
): string {
  const errObj =
    error && typeof error === "object"
      ? (error as { status?: number; code?: string; message?: string })
      : null;
  const status = typeof errObj?.status === "number" ? errObj.status : undefined;
  const code = typeof errObj?.code === "string" ? errObj.code : "";
  const rawMessage =
    typeof errObj?.message === "string"
      ? errObj.message
      : error instanceof Error
        ? error.message
        : "";
  const safeMessage = redactSecretsFromError(rawMessage, secrets);

  if (status !== undefined) {
    switch (`${status}:${code}`) {
      case "400:invalid_channel_id":
        return "Invalid source or target channel.";
      case "400:invalid_identity":
        return "Invalid participant identity.";
      case "400:invalid_reason":
        return "Move reason must be 256 characters or fewer.";
      case "400:invalid_request":
        return safeMessage || "Invalid move request.";
      case "401:unauthorized":
        return "Your voice session expired. Rejoin a channel and try again.";
      case "403:move_permission_denied":
        return "You need Move permission on both the source and target channels.";
      case "403:permission_denied":
        return "That participant does not have permission to enter the target channel.";
      case "403:user_deactivated":
        return "That account is deactivated and cannot be moved.";
      case "403:channel_password_required":
        return "Target channel requires a password.";
      case "403:invalid_channel_password":
        return "Incorrect target channel password.";
      case "403:forbidden":
        return safeMessage || "Move forbidden.";
      case "404:channel_not_found":
        return "Target channel was not found.";
      case "404:participant_not_found":
        return "Participant is no longer in the source channel.";
      case "409:channel_full":
        return "Target channel is full.";
      case "409:rpc_switch_rejected":
        return "The participant's client rejected the channel switch.";
      case "429:rate_limited":
        return "Too many move requests. Please wait a moment and try again.";
      case "501:livekit_rpc_unsupported":
        return "Server does not support moving participants in this mode.";
      case "502:livekit_error":
        return "Media server error while moving participant.";
      case "503:auth_unavailable":
      case "503:livekit_unavailable":
        return "Server is temporarily unavailable. Please try again.";
      case "504:rpc_timeout":
        return "Move timed out waiting for the participant's client.";
      default:
        return safeMessage || `Move failed (HTTP ${status}${code ? `: ${code}` : ""}).`;
    }
  }
  return safeMessage ? `Move failed: ${safeMessage}` : "Move failed.";
}

// ============================================================================
// Mentions (`@user` / `@all`) & Dedicated 1:1 Direct Messaging (#575)
// Benchmark: docs/ui-reference/mentions-and-direct-messages/README.md
// ============================================================================

export const MENTION_UI_STYLE = Object.freeze({
  popoverCornerRadius: 14,
  popoverRowHeight: 40,
  popoverMaxVisibleRows: 6,
  popoverMaxHeight: 252,
  popoverAvatarSize: 24,
  popoverBottomSpacing: 6,
  pillCornerRadius: 6,
  highlightAccentBarWidth: 3,
  sidebarBadgeSize: 18,
  sidebarBadgeFontSize: 10,
});

export const DIRECT_MESSAGE_UI_STYLE = Object.freeze({
  sectionHeaderHeight: 28,
  rowCornerRadius: 10,
  rowAvatarSize: 32,
  headerAvatarSize: 30,
  headerHeight: 52,
  onlineDotSize: 8,
  badgeSize: 18,
  pickerWidth: 280,
  pickerMaxHeight: 340,
  pickerAvatarSize: 28,
  pickerRowHeight: 44,
  backButtonHeight: 28,
  emptyStateAvatarSize: 56,
});

export const MENTION_PREFS_STORAGE_KEY = "mumbo.web.mention_prefs.v1";

export interface PersistedMentionPreferences {
  notifyChatMention: boolean;
  ignoredIdentities: string[];
}

/**
 * Loads ONLY notification preference (`notifyChatMention`) and `ignoredIdentities`.
 * NEVER reads or persists DM messages, previews, peer lists, or bearer tokens.
 */
export function loadMentionPreferences(
  storage: StorageLike | null = resolveDefaultStorage(),
): PersistedMentionPreferences {
  const defaults: PersistedMentionPreferences = {
    notifyChatMention: true,
    ignoredIdentities: [],
  };
  if (!storage) return defaults;
  let raw: string | null = null;
  try {
    raw = storage.getItem(MENTION_PREFS_STORAGE_KEY);
  } catch {
    return defaults;
  }
  if (!raw) return defaults;
  try {
    const parsed = JSON.parse(raw) as Partial<PersistedMentionPreferences>;
    return {
      notifyChatMention:
        typeof parsed.notifyChatMention === "boolean" ? parsed.notifyChatMention : true,
      ignoredIdentities: Array.isArray(parsed.ignoredIdentities)
        ? sanitizeMentionIdentities(parsed.ignoredIdentities, 200)
        : [],
    };
  } catch {
    return defaults;
  }
}

/**
 * Persists strictly `{ notifyChatMention, ignoredIdentities }` — never DM data or tokens.
 */
export function saveMentionPreferences(
  prefs: PersistedMentionPreferences,
  storage: StorageLike | null = resolveDefaultStorage(),
): void {
  if (!storage) return;
  const payload: PersistedMentionPreferences = {
    notifyChatMention: Boolean(prefs.notifyChatMention),
    ignoredIdentities: sanitizeMentionIdentities(prefs.ignoredIdentities, 200),
  };
  try {
    storage.setItem(MENTION_PREFS_STORAGE_KEY, JSON.stringify(payload));
  } catch {
    // Ignore storage quota / privacy mode errors.
  }
}

export interface MentionLabels {
  allLabel: string;
  allSubtitle: string;
  chatMentionToggle: string;
  eventNotificationsTitle: string;
  suggestionsLabel: string;
  mentionEveryoneAria: string;
  inChannelHint: string;
  unreadMentionsAria: (count: number) => string;
  messageAction: string;
  directMessageAction: string;
  audioAction: string;
  bioLabel: string;
}

export function getMentionLabels(locale: string): MentionLabels {
  const isZh = locale.toLowerCase().startsWith("zh");
  if (isZh) {
    return {
      allLabel: "@所有人",
      allSubtitle: "通知频道内所有人",
      chatMentionToggle: "提及我",
      eventNotificationsTitle: "事件通知",
      suggestionsLabel: "提及建议",
      mentionEveryoneAria: "提及所有人（@所有人）",
      inChannelHint: "当前频道",
      unreadMentionsAria: (count) =>
        count === 1 ? "1 条提及未读" : `${count} 条提及未读`,
      messageAction: "私聊",
      directMessageAction: "私聊",
      audioAction: "音频",
      bioLabel: "简介",
    };
  }
  return {
    allLabel: "@all",
    allSubtitle: "Notify everyone in channel",
    chatMentionToggle: "Chat mention",
    eventNotificationsTitle: "Event Notifications",
    suggestionsLabel: "Mention suggestions",
    mentionEveryoneAria: "Mention everyone (@all)",
    inChannelHint: "In channel",
    unreadMentionsAria: (count) =>
      count === 1 ? "1 unread mention" : `${count} unread mentions`,
    messageAction: "Message",
    directMessageAction: "Direct Message",
    audioAction: "Audio",
    bioLabel: "Bio",
  };
}

export interface DirectMessageLabels {
  sectionTitle: string;
  newDirectMessage: string;
  searchPeoplePlaceholder: string;
  emptyInbox: string;
  noMatchingPeople: string;
  backToChannel: (channelName: string) => string;
  backToChannelHint: string;
  startConversation: (peerName: string) => string;
  privateNotice: (peerName: string) => string;
  dmFooterPrivacy: (peerName: string) => string;
  messagePlaceholder: (peerName: string) => string;
  youPrefix: (preview: string) => string;
  imagePreviewFallback: string;
  online: string;
  offline: string;
  ignored: string;
  ignoreUser: string;
  unignoreUser: string;
  unreadDirectAria: (count: number) => string;
  expandSection: string;
  collapseSection: string;
}

export function getDirectMessageLabels(locale: string): DirectMessageLabels {
  const isZh = locale.toLowerCase().startsWith("zh");
  if (isZh) {
    return {
      sectionTitle: "私信",
      newDirectMessage: "发起私信",
      searchPeoplePlaceholder: "搜索成员…",
      emptyInbox: "暂无私信会话",
      noMatchingPeople: "未找到匹配的成员",
      backToChannel: (channelName) => `返回 #${channelName}`,
      backToChannelHint: "返回频道",
      startConversation: (peerName) => `开始与 ${peerName} 对话`,
      privateNotice: (peerName) => `仅你与 ${peerName} 可见此私信会话。`,
      dmFooterPrivacy: (peerName) => `仅你与 ${peerName} 可见此私信会话，已禁用 @所有人。`,
      messagePlaceholder: (peerName) => `发消息给 ${peerName}`,
      youPrefix: (preview) => `你：${preview}`,
      imagePreviewFallback: "[图片]",
      online: "在线",
      offline: "离线",
      ignored: "已忽略",
      ignoreUser: "忽略此用户",
      unignoreUser: "取消忽略",
      unreadDirectAria: (count) =>
        count === 1 ? "1 条未读私信" : `${count} 条未读私信`,
      expandSection: "展开私信",
      collapseSection: "收起私信",
    };
  }
  return {
    sectionTitle: "Direct Messages",
    newDirectMessage: "New Direct Message",
    searchPeoplePlaceholder: "Search people…",
    emptyInbox: "No direct messages yet",
    noMatchingPeople: "No matching people",
    backToChannel: (channelName) => `Back to #${channelName}`,
    backToChannelHint: "Back to channel",
    startConversation: (peerName) => `Start a conversation with ${peerName}`,
    privateNotice: (peerName) => `Messages are private between you and ${peerName}.`,
    dmFooterPrivacy: (peerName) =>
      `Direct messages are private between you and ${peerName}. @all is disabled.`,
    messagePlaceholder: (peerName) => `Message ${peerName}`,
    youPrefix: (preview) => `You: ${preview}`,
    imagePreviewFallback: "[Image]",
    online: "Online",
    offline: "Offline",
    ignored: "Ignored",
    ignoreUser: "Ignore User",
    unignoreUser: "Unignore User",
    unreadDirectAria: (count) =>
      count === 1 ? "1 unread direct message" : `${count} unread direct messages`,
    expandSection: "Open direct messages",
    collapseSection: "Collapse direct messages",
  };
}

/**
 * Strict fail-closed bidirectional participant authorization check for private
 * `direct_message_created` SSE events.
 */
export function isAuthorizedDirectMessageEvent(
  msg: ChannelMessageDTO | null | undefined,
  localIdentity: string | null | undefined,
): boolean {
  if (!msg || msg.scope !== "direct") return false;
  const local = typeof localIdentity === "string" ? localIdentity.trim() : "";
  const sender = typeof msg.sender_identity === "string" ? msg.sender_identity.trim() : "";
  const recipient =
    typeof msg.recipient_identity === "string" ? msg.recipient_identity.trim() : "";
  if (!local || !sender || !recipient) return false;
  return local === sender || local === recipient;
}

/**
 * Returns the authorized peer identity for a direct message event, or `null`
 * if the event fails bidirectional authorization.
 */
export function resolveDirectPeerIdentity(
  msg: ChannelMessageDTO | null | undefined,
  localIdentity: string | null | undefined,
): string | null {
  if (!isAuthorizedDirectMessageEvent(msg, localIdentity)) return null;
  const local = localIdentity!.trim();
  const sender = msg!.sender_identity.trim();
  const recipient = msg!.recipient_identity!.trim();
  return sender === local ? recipient : sender;
}

function isDisallowedMentionPrefixChar(codePoint: number): boolean {
  // Reject email-like boundaries: ASCII letters, digits, '.', '_', '%', '+'.
  if (codePoint >= 0x30 && codePoint <= 0x39) return true; // 0-9
  if (codePoint >= 0x41 && codePoint <= 0x5a) return true; // A-Z
  if (codePoint >= 0x61 && codePoint <= 0x7a) return true; // a-z
  return codePoint === 0x2e || codePoint === 0x5f || codePoint === 0x25 || codePoint === 0x2b;
}

function isValidMentionStart(text: string, atIndex: number): boolean {
  if (atIndex <= 0) return true;
  // Decode the full Unicode code point immediately before `@` (UTF-16 surrogate safe).
  let prevIdx = atIndex - 1;
  const prevUnit = text.charCodeAt(prevIdx);
  if (prevUnit >= 0xdc00 && prevUnit <= 0xdfff && prevIdx > 0) {
    prevIdx -= 1;
  }
  const cp = text.codePointAt(prevIdx);
  if (cp === undefined) return true;
  return !isDisallowedMentionPrefixChar(cp);
}

function isIdentityContinuationChar(ch: string | undefined): boolean {
  if (!ch) return false;
  return /^[A-Za-z0-9_.-]$/.test(ch);
}

export interface ActiveMentionQuery {
  query: string;
  startIndex: number;
  endIndex: number;
}

/**
 * Extracts an active `@query` ending at `cursorIndex` with UTF-16 surrogate
 * safety. Allows start-of-line, whitespace, punctuation, and CJK boundaries
 * (e.g. `你好@小明`), while strictly rejecting email addresses (`foo@bar`).
 */
export function extractActiveMentionQuery(
  text: string,
  cursorIndex: number,
): ActiveMentionQuery | null {
  if (!text) return null;
  let end = Number.isFinite(cursorIndex)
    ? Math.max(0, Math.min(text.length, Math.floor(cursorIndex)))
    : text.length;
  // Avoid splitting a UTF-16 surrogate pair.
  if (end > 0 && end < text.length) {
    const unit = text.charCodeAt(end);
    if (unit >= 0xdc00 && unit <= 0xdfff) {
      end -= 1;
    }
  }
  const before = text.slice(0, end);
  for (let i = before.length - 1; i >= 0; i -= 1) {
    const ch = before[i];
    if (/\s/.test(ch)) {
      return null;
    }
    if (ch === "@") {
      if (!isValidMentionStart(text, i)) {
        return null;
      }
      const query = before.slice(i + 1);
      if (/\s/.test(query)) return null;
      return { query, startIndex: i, endIndex: end };
    }
  }
  return null;
}

export interface MentionCandidate {
  kind: "all" | "user";
  identity: string;
  displayName: string;
  alias?: string;
  inActiveChannel: boolean;
  isOnline: boolean;
  hasAvatar?: boolean;
  avatarETag?: string;
  avatarUrl?: string;
}

/**
 * Builds ranked mention candidate list from channel/server presence and
 * recent message history senders (excluding self).
 */
export function buildMentionCandidates(params: {
  participants: readonly PresenceParticipant[];
  activeChannelId: string | null;
  historyEntries?: readonly ChatMessageEntry[];
  socialAliases?: Readonly<Record<string, string>>;
  selfIdentity?: string | null;
}): MentionCandidate[] {
  const selfId = params.selfIdentity?.trim() ?? "";
  const byId = new Map<string, MentionCandidate>();

  for (const p of params.participants) {
    const id = p.identity.trim();
    if (!id || id === selfId) continue;
    const inActive = Boolean(params.activeChannelId && p.channel_id === params.activeChannelId);
    const alias = nonEmptyTrimmed(params.socialAliases?.[id]);
    const existing = byId.get(id);
    if (existing) {
      existing.inActiveChannel = existing.inActiveChannel || inActive;
      existing.isOnline = true;
      if (!existing.displayName || existing.displayName === id) {
        existing.displayName = p.display_name?.trim() || id;
      }
      if (alias) existing.alias = alias;
      if (p.avatar_url) existing.avatarUrl = p.avatar_url;
    } else {
      byId.set(id, {
        kind: "user",
        identity: id,
        displayName: p.display_name?.trim() || id,
        ...(alias ? { alias } : {}),
        inActiveChannel: inActive,
        isOnline: true,
        ...(p.avatar_url ? { avatarUrl: p.avatar_url } : {}),
      });
    }
  }

  if (params.historyEntries) {
    for (let i = params.historyEntries.length - 1; i >= 0; i -= 1) {
      const entry: ChatMessageEntry | undefined = params.historyEntries[i];
      if (!entry || entry.kind !== "chat") continue;
      const id = entry.senderId.trim();
      if (!id || id === selfId || byId.has(id)) continue;
      const alias = nonEmptyTrimmed(params.socialAliases?.[id]);
      byId.set(id, {
        kind: "user",
        identity: id,
        displayName: entry.senderName?.trim() || id,
        ...(alias ? { alias } : {}),
        inActiveChannel: false,
        isOnline: false,
      });
    }
  }

  return Array.from(byId.values());
}

/**
 * Filters and ranks mention candidates:
 * 1. `@all` / `@所有人` pinned first when `includeAll === true` (hidden in DM mode).
 * 2. Active channel participants.
 * 3. Online server users.
 * 4. Recent channel history senders.
 * Within each tier, prefix matches rank before substring matches. Self is excluded.
 */
export function filterMentionCandidates(params: {
  candidates: readonly MentionCandidate[];
  query: string;
  includeAll: boolean;
  selfIdentity?: string | null;
  limit?: number;
  allLabel?: string;
}): MentionCandidate[] {
  const selfId = params.selfIdentity?.trim() ?? "";
  const q = params.query.trim().toLowerCase();
  const limit = Math.max(1, params.limit ?? 24);
  const out: MentionCandidate[] = [];

  if (params.includeAll) {
    const allTokens = ["all", "everyone", "所有人"];
    const matchesAll = q.length === 0 || allTokens.some((t) => t.startsWith(q) || t.includes(q));
    if (matchesAll) {
      out.push({
        kind: "all",
        identity: "all",
        displayName: params.allLabel ?? "@all",
        inActiveChannel: true,
        isOnline: true,
      });
    }
  }

  const scored: Array<{ candidate: MentionCandidate; tier: number; matchScore: number }> = [];
  for (const c of params.candidates) {
    if (c.kind === "all") continue;
    const id = c.identity.trim();
    if (!id || id === selfId) continue;
    const idLower = id.toLowerCase();
    const nameLower = c.displayName.toLowerCase();
    const aliasLower = (c.alias ?? "").toLowerCase();

    let matchScore = -1;
    if (q.length === 0) {
      matchScore = 0;
    } else if (
      nameLower.startsWith(q) ||
      idLower.startsWith(q) ||
      (aliasLower.length > 0 && aliasLower.startsWith(q))
    ) {
      matchScore = 0;
    } else if (
      nameLower.includes(q) ||
      idLower.includes(q) ||
      (aliasLower.length > 0 && aliasLower.includes(q))
    ) {
      matchScore = 1;
    } else {
      continue;
    }

    const tier = c.inActiveChannel ? 0 : c.isOnline ? 1 : 2;
    scored.push({ candidate: c, tier, matchScore });
  }

  scored.sort((a, b) => {
    if (a.tier !== b.tier) return a.tier - b.tier;
    if (a.matchScore !== b.matchScore) return a.matchScore - b.matchScore;
    const aName = a.candidate.displayName.toLowerCase();
    const bName = b.candidate.displayName.toLowerCase();
    if (aName !== bName) return aName < bName ? -1 : 1;
    return a.candidate.identity < b.candidate.identity ? -1 : 1;
  });

  for (const item of scored) {
    if (out.length >= limit) break;
    out.push(item.candidate);
  }
  return out;
}

/**
 * Extracts structured mentions that are actually present in `body` to prevent
 * phantom mentions when a user deletes an `@token` before sending.
 * Strictly forces `mentionAll: false` when `isDirectMessage === true`.
 */
export function extractMentionsFromBody(
  body: string,
  knownIdentities: readonly string[],
  isDirectMessage: boolean,
): { mentionIdentities: string[]; mentionAll: boolean } {
  if (!body) {
    return { mentionIdentities: [], mentionAll: false };
  }
  const uniqueKnown = Array.from(new Set(knownIdentities.map((s) => s.trim()).filter(Boolean))).sort(
    (a, b) => b.length - a.length,
  );
  const found: string[] = [];
  const seen = new Set<string>();
  let mentionAll = false;

  for (let i = 0; i < body.length; i += 1) {
    if (body[i] !== "@") continue;
    if (!isValidMentionStart(body, i)) continue;
    const rest = body.slice(i + 1);

    if (!isDirectMessage) {
      if (rest.startsWith("所有人")) {
        mentionAll = true;
        continue;
      }
      if (
        rest.slice(0, 3).toLowerCase() === "all" &&
        !isIdentityContinuationChar(rest[3])
      ) {
        mentionAll = true;
        continue;
      }
    }

    for (const id of uniqueKnown) {
      if (rest.startsWith(id) && !isIdentityContinuationChar(rest[id.length])) {
        if (!seen.has(id)) {
          seen.add(id);
          found.push(id);
        }
        break;
      }
    }
  }

  return {
    mentionIdentities: sanitizeMentionIdentities(found),
    mentionAll: isDirectMessage ? false : mentionAll,
  };
}

export interface MessageMentionToken {
  kind: "text" | "mention_user" | "mention_all";
  raw: string;
  identity?: string;
  label?: string;
}

/**
 * Tokenizes message body into exact literal slices and structured mention pills.
 * Invariant: `tokens.map(t => t.raw).join("") === body`.
 * Uses longest-prefix matching for identities and gates `@all`/`@所有人` strictly
 * by `mentionAll === true`.
 */
export function tokenizeMessageMentions(
  body: string,
  mentionIdentities?: readonly string[],
  mentionAll?: boolean,
  displayNamesByIdentity?: Readonly<Record<string, string>>,
): MessageMentionToken[] {
  if (!body) return [{ kind: "text", raw: "" }];
  const sortedIds = Array.from(
    new Set((mentionIdentities ?? []).map((s) => s.trim()).filter(Boolean)),
  ).sort((a, b) => b.length - a.length);
  const allowAll = mentionAll === true;

  if (sortedIds.length === 0 && !allowAll) {
    return [{ kind: "text", raw: body }];
  }

  const tokens: MessageMentionToken[] = [];
  let cursor = 0;
  let textStart = 0;

  const flushText = (end: number): void => {
    if (end > textStart) {
      tokens.push({ kind: "text", raw: body.slice(textStart, end) });
    }
  };

  while (cursor < body.length) {
    if (body[cursor] === "@" && isValidMentionStart(body, cursor)) {
      const rest = body.slice(cursor + 1);
      if (allowAll) {
        if (rest.startsWith("所有人")) {
          flushText(cursor);
          const raw = body.slice(cursor, cursor + 4);
          tokens.push({ kind: "mention_all", raw, label: raw });
          cursor += raw.length;
          textStart = cursor;
          continue;
        }
        if (
          rest.slice(0, 3).toLowerCase() === "all" &&
          !isIdentityContinuationChar(rest[3])
        ) {
          flushText(cursor);
          const raw = body.slice(cursor, cursor + 4);
          tokens.push({ kind: "mention_all", raw, label: raw });
          cursor += raw.length;
          textStart = cursor;
          continue;
        }
      }

      let matchedId: string | null = null;
      for (const id of sortedIds) {
        if (rest.startsWith(id) && !isIdentityContinuationChar(rest[id.length])) {
          matchedId = id;
          break;
        }
      }
      if (matchedId) {
        flushText(cursor);
        const raw = body.slice(cursor, cursor + 1 + matchedId.length);
        const friendly = nonEmptyTrimmed(displayNamesByIdentity?.[matchedId]);
        tokens.push({
          kind: "mention_user",
          raw,
          identity: matchedId,
          label: friendly ? `@${friendly}` : raw,
        });
        cursor += raw.length;
        textStart = cursor;
        continue;
      }
    }
    cursor += 1;
  }

  flushText(body.length);
  return tokens.length > 0 ? tokens : [{ kind: "text", raw: body }];
}

/**
 * Returns true when an incoming non-system, non-self, non-ignored message
 * mentions `localIdentity` or `@all` (channel scope only; `@all` suppressed on DMs).
 */
export function isMessageMentioningUser(
  entry: Pick<ChatMessageEntry, "kind" | "senderId" | "variant" | "mentionIdentities" | "mentionAll">,
  localIdentity: string | null | undefined,
  options?: { ignoredIdentities?: readonly string[] },
): boolean {
  if (entry.kind !== "chat") return false;
  const local = typeof localIdentity === "string" ? localIdentity.trim() : "";
  if (!local) return false;
  if (entry.senderId === local) return false;
  if (options?.ignoredIdentities?.includes(entry.senderId)) return false;
  if (entry.variant !== "pm" && entry.mentionAll === true) return true;
  if (Array.isArray(entry.mentionIdentities) && entry.mentionIdentities.includes(local)) {
    return true;
  }
  return false;
}

/**
 * Collapses whitespace and truncates DM preview to 120 Unicode code points, or
 * returns `"[Image]"` for attachment-only messages.
 */
export function formatDirectMessagePreview(
  body: string,
  attachmentIds?: readonly string[],
  imageFallback = "[Image]",
): string {
  const collapsed = body.replace(/\s+/g, " ").trim();
  if (!collapsed) {
    return attachmentIds && attachmentIds.length > 0 ? imageFallback : "";
  }
  const chars = Array.from(collapsed);
  if (chars.length <= 120) return collapsed;
  return `${chars.slice(0, 119).join("")}…`;
}

const DM_SHORT_MONTHS = [
  "Jan",
  "Feb",
  "Mar",
  "Apr",
  "May",
  "Jun",
  "Jul",
  "Aug",
  "Sep",
  "Oct",
  "Nov",
  "Dec",
] as const;

/**
 * Compact relative timestamp for sidebar DM rows (`now`, `2m`, `1h`, `1d`).
 */
export function formatRelativeDirectTime(iso: string, now: Date = new Date()): string {
  const date = new Date(iso);
  if (Number.isNaN(date.getTime())) return "";
  const diffSec = Math.max(0, Math.floor((now.getTime() - date.getTime()) / 1000));
  if (diffSec < 60) return "now";
  const diffMin = Math.floor(diffSec / 60);
  if (diffMin < 60) return `${diffMin}m`;
  const diffHr = Math.floor(diffMin / 60);
  if (diffHr < 24) return `${diffHr}h`;
  const diffDay = Math.floor(diffHr / 24);
  if (diffDay < 7) return `${diffDay}d`;
  return `${DM_SHORT_MONTHS[date.getMonth()]} ${date.getDate()}`;
}

export function sortDirectConversations(
  conversations: readonly DirectConversation[],
): DirectConversation[] {
  return [...conversations].sort((a, b) => {
    const at = new Date(a.last_message_at).getTime() || 0;
    const bt = new Date(b.last_message_at).getTime() || 0;
    if (at !== bt) return bt - at;
    if (a.peer_identity !== b.peer_identity) {
      return a.peer_identity < b.peer_identity ? -1 : 1;
    }
    return 0;
  });
}

/**
 * Upserts a DM inbox row from a live SSE or optimistic outgoing message, keeping
 * conversations sorted by `last_message_at` descending then `peer_identity` ascending.
 */
export function upsertDirectConversationFromMessage(
  conversations: readonly DirectConversation[],
  entry: ChatMessageEntry,
  peerIdentity: string,
  options: {
    localIdentity: string | null | undefined;
    peerDisplayName?: string;
    incrementUnread?: boolean;
  },
): DirectConversation[] {
  const peer = peerIdentity.trim();
  if (!peer) return [...conversations];
  const local = options.localIdentity?.trim() ?? "";
  const existing = conversations.find((c) => c.peer_identity === peer);
  const nextPreview = formatDirectMessagePreview(entry.body, entry.attachmentIds);
  const nextSeq = Math.max(existing?.last_message_seq ?? 0, entry.seq ?? 0, 1);
  const existingTime = existing ? new Date(existing.last_message_at).getTime() || 0 : 0;
  const entryTime = new Date(entry.sentAtIso).getTime() || 0;
  const isNewerOrEqual = !existing || entryTime >= existingTime || (entry.seq ?? 0) >= existing.last_message_seq;

  const isIncoming = Boolean(local) && entry.senderId !== local;
  const nextUnread = existing
    ? options.incrementUnread && isIncoming
      ? existing.unread_count + 1
      : existing.unread_count
    : options.incrementUnread && isIncoming
      ? 1
      : 0;

  const updated: DirectConversation = isNewerOrEqual
    ? {
        peer_identity: peer,
        ...(options.peerDisplayName || existing?.peer_display_name
          ? { peer_display_name: options.peerDisplayName || existing?.peer_display_name }
          : {}),
        ...(existing?.peer_has_avatar !== undefined
          ? { peer_has_avatar: existing.peer_has_avatar }
          : {}),
        ...(existing?.peer_avatar_etag ? { peer_avatar_etag: existing.peer_avatar_etag } : {}),
        last_message_id: entry.id,
        last_message_seq: nextSeq,
        last_message_preview: nextPreview,
        last_message_sender_identity: entry.senderId,
        last_message_at: entry.sentAtIso || existing?.last_message_at || new Date().toISOString(),
        unread_count: nextUnread,
      }
    : {
        ...existing,
        ...(options.peerDisplayName && !existing.peer_display_name
          ? { peer_display_name: options.peerDisplayName }
          : {}),
        unread_count: nextUnread,
      };

  const rest = conversations.filter((c) => c.peer_identity !== peer);
  return sortDirectConversations([updated, ...rest]);
}

export function sumDirectUnreadCount(
  conversations: readonly DirectConversation[],
  unreadCountByPeer: Readonly<Record<string, number>> = {},
): number {
  const seen = new Set<string>();
  let total = 0;
  for (const conv of conversations) {
    seen.add(conv.peer_identity);
    total += Math.max(0, unreadCountByPeer[conv.peer_identity] ?? conv.unread_count);
  }
  for (const [peer, count] of Object.entries(unreadCountByPeer)) {
    if (!seen.has(peer) && count > 0) {
      total += count;
    }
  }
  return total;
}

// ============================================================================
// UI Performance Helpers (Issue #640)
// Pure zero-dependency primitives for bounded LRU caching, tokenization memo,
// rAF coalescing, passive scroll options, telemetry isolation, and row diffs.
// ============================================================================

export const PASSIVE_SCROLL_LISTENER_OPTIONS = { passive: true } as const;

export interface RafCoalescerDeps {
  requestFrame?: (cb: (timestamp: number) => void) => number;
  cancelFrame?: (handle: number) => void;
}

export interface RafCoalescer {
  schedule(): void;
  cancel(): void;
  isPending(): boolean;
}

/**
 * Coalesces burst events (e.g. scroll, touchmove, pointermove) into at most
 * one callback per animation frame. Deterministic when fake frame hooks are passed.
 */
export function createRafCoalescer(
  flush: () => void,
  deps?: RafCoalescerDeps,
): RafCoalescer {
  const hasNativeRaf =
    typeof globalThis.requestAnimationFrame === "function" &&
    typeof globalThis.cancelAnimationFrame === "function";
  const requestFrame: (cb: (timestamp: number) => void) => number =
    deps?.requestFrame ??
    (hasNativeRaf
      ? (cb) => globalThis.requestAnimationFrame(cb)
      : (cb) => Number(setTimeout(() => cb(Date.now()), 16)));
  const cancelFrame: (handle: number) => void =
    deps?.cancelFrame ??
    (hasNativeRaf
      ? (handle) => globalThis.cancelAnimationFrame(handle)
      : (handle) => clearTimeout(handle as unknown as ReturnType<typeof setTimeout>));

  let pendingHandle: number | null = null;
  let disposed = false;

  return {
    schedule(): void {
      if (disposed || pendingHandle !== null) return;
      pendingHandle = requestFrame(() => {
        pendingHandle = null;
        if (disposed) return;
        flush();
      });
    },
    cancel(): void {
      if (pendingHandle !== null) {
        const handle = pendingHandle;
        pendingHandle = null;
        cancelFrame(handle);
      }
      disposed = true;
    },
    isPending(): boolean {
      return pendingHandle !== null;
    },
  };
}

/**
 * Deterministic bounded LRU cache using Map insertion order.
 * Clears completely via `clear()` on disconnect/server-switch/session scope change.
 */
export class BoundedLruCache<K, V> {
  private readonly maxSizeLimit: number;
  private readonly entries = new Map<K, V>();
  private hitCount = 0;
  private missCount = 0;

  constructor(maxSize = 512) {
    this.maxSizeLimit = Number.isFinite(maxSize) ? Math.max(1, Math.floor(maxSize)) : 512;
  }

  get maxSize(): number {
    return this.maxSizeLimit;
  }

  get size(): number {
    return this.entries.size;
  }

  get hits(): number {
    return this.hitCount;
  }

  get misses(): number {
    return this.missCount;
  }

  has(key: K): boolean {
    return this.entries.has(key);
  }

  get(key: K): V | undefined {
    if (!this.entries.has(key)) {
      this.missCount += 1;
      return undefined;
    }
    const value = this.entries.get(key) as V;
    // Promote to most-recently-used.
    this.entries.delete(key);
    this.entries.set(key, value);
    this.hitCount += 1;
    return value;
  }

  set(key: K, value: V): void {
    if (this.entries.has(key)) {
      this.entries.delete(key);
      this.entries.set(key, value);
      return;
    }
    while (this.entries.size >= this.maxSizeLimit) {
      const oldestKey = this.entries.keys().next().value;
      if (oldestKey === undefined) break;
      this.entries.delete(oldestKey);
    }
    this.entries.set(key, value);
  }

  delete(key: K): boolean {
    return this.entries.delete(key);
  }

  clear(): void {
    this.entries.clear();
    this.hitCount = 0;
    this.missCount = 0;
  }
}

export const MESSAGE_TOKEN_CACHE_MAX_ENTRIES = 512;

export interface MessageTokenCacheEntry {
  mentionTokens: MessageMentionToken[];
  linkSegmentsByTokenIndex: (TextSegment[] | null)[];
}

function normalizeUniqueMentionIds(mentionIdentities?: readonly string[]): string[] {
  if (!mentionIdentities || mentionIdentities.length === 0) return [];
  const seen = new Set<string>();
  for (const raw of mentionIdentities) {
    const trimmed = raw.trim();
    if (trimmed) seen.add(trimmed);
  }
  return Array.from(seen).sort();
}

/**
 * Builds a compact deterministic signature for only the identities referenced
 * by a message so renaming unrelated participants does not bust cache entries.
 */
export function buildDisplayNameSignature(
  mentionIdentities?: readonly string[],
  displayNamesByIdentity?: Readonly<Record<string, string>>,
): string {
  const ids = normalizeUniqueMentionIds(mentionIdentities);
  if (ids.length === 0 || !displayNamesByIdentity) return "";
  const parts: string[] = [];
  for (const id of ids) {
    const name = nonEmptyTrimmed(displayNamesByIdentity[id]) ?? "";
    parts.push(`${id.length}:${id}=${name.length}:${name}`);
  }
  return parts.join("|");
}

export function buildMessageTokenCacheKey(
  body: string,
  mentionIdentities?: readonly string[],
  mentionAll?: boolean,
  displayNamesByIdentity?: Readonly<Record<string, string>>,
): string {
  const ids = normalizeUniqueMentionIds(mentionIdentities);
  const allFlag = mentionAll === true ? "1" : "0";
  const idsKey = ids.map((id) => `${id.length}:${id}`).join(",");
  const namesKey = buildDisplayNameSignature(ids, displayNamesByIdentity);
  return `${allFlag}|${idsKey}|${namesKey}|${body.length}:${body}`;
}

export function tokenizeMessageWithCache(
  cache: BoundedLruCache<string, MessageTokenCacheEntry>,
  body: string,
  mentionIdentities?: readonly string[],
  mentionAll?: boolean,
  displayNamesByIdentity?: Readonly<Record<string, string>>,
): MessageTokenCacheEntry {
  const key = buildMessageTokenCacheKey(body, mentionIdentities, mentionAll, displayNamesByIdentity);
  const cached = cache.get(key);
  if (cached) return cached;

  const mentionTokens = tokenizeMessageMentions(
    body,
    mentionIdentities,
    mentionAll,
    displayNamesByIdentity,
  );
  const linkSegmentsByTokenIndex: (TextSegment[] | null)[] = mentionTokens.map((tok) =>
    tok.kind === "text" ? tokenizeSafeMessageLinks(tok.raw) : null,
  );
  const entry: MessageTokenCacheEntry = { mentionTokens, linkSegmentsByTokenIndex };
  cache.set(key, entry);
  return entry;
}

export const messageTokenCache = new BoundedLruCache<string, MessageTokenCacheEntry>(
  MESSAGE_TOKEN_CACHE_MAX_ENTRIES,
);

/**
 * Clears cached tokenized message content. MUST be called on disconnect,
 * server switch, identity change, or session scope change to prevent leaking
 * decrypted DM content across sessions.
 */
export function clearMessageTokenCache(): void {
  messageTokenCache.clear();
}

export interface SpeakingStateSnapshot {
  activeSpeakerIds: readonly string[];
  isLocalSpeaking: boolean;
  localGateOpen: boolean;
}

export function areStringArraysEqual(a: readonly string[], b: readonly string[]): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (a[i] !== b[i]) return false;
  }
  return true;
}

/**
 * Order- and duplicate-insensitive comparison for active speaker ID lists.
 */
export function areSpeakerSetsEqual(a: readonly string[], b: readonly string[]): boolean {
  if (a === b) return true;
  const setA = new Set(a);
  const setB = new Set(b);
  if (setA.size !== setB.size) return false;
  for (const id of setA) {
    if (!setB.has(id)) return false;
  }
  return true;
}

export function areSpeakingStatesEqual(
  a: SpeakingStateSnapshot,
  b: SpeakingStateSnapshot,
): boolean {
  if (a === b) return true;
  return (
    a.isLocalSpeaking === b.isLocalSpeaking &&
    a.localGateOpen === b.localGateOpen &&
    areSpeakerSetsEqual(a.activeSpeakerIds, b.activeSpeakerIds)
  );
}

export function areAudioDeviceListsEqual(
  a: readonly AudioDeviceOption[],
  b: readonly AudioDeviceOption[],
): boolean {
  if (a === b) return true;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    const da = a[i];
    const db = b[i];
    if (
      da.deviceId !== db.deviceId ||
      da.label !== db.label ||
      da.kind !== db.kind ||
      Boolean(da.isDefault) !== Boolean(db.isDefault)
    ) {
      return false;
    }
  }
  return true;
}

/**
 * Returns true only when discrete mic-preview state changed.
 * High-frequency `rms`, `peak`, and `level` meter ticks return false so App
 * root and ChatPane never re-render at 20 Hz during calibration.
 */
export function isLocalMicPreviewStructuralChange(
  prev: LocalMicPreviewState,
  next: LocalMicPreviewState,
): boolean {
  if (prev === next) return false;
  return (
    prev.status !== next.status ||
    prev.active !== next.active ||
    prev.permissionError !== next.permissionError ||
    prev.gateOpen !== next.gateOpen ||
    !areAudioDeviceListsEqual(prev.inputDevices, next.inputDevices) ||
    !areAudioDeviceListsEqual(prev.outputDevices, next.outputDevices)
  );
}

export function areParticipantAudioPrefsEqual(
  a: ParticipantAudioPreference | undefined,
  b: ParticipantAudioPreference | undefined,
): boolean {
  if (a === b) return true;
  const gainA = a?.gain ?? 1;
  const gainB = b?.gain ?? 1;
  const mutedA = a?.muted === true;
  const mutedB = b?.muted === true;
  return gainA === gainB && mutedA === mutedB;
}

export interface ParticipantRowComparable {
  channelId: string;
  identity: string;
  displayName: string;
  isSelf: boolean;
  isMuted: boolean;
  avatarUrl?: string;
  isTalking: boolean;
  audioPref?: ParticipantAudioPreference;
  canDragMove: boolean;
  hasFailedAvatar: boolean;
  isDraggingThis: boolean;
  depth: number;
}

export function areParticipantRowPropsEqual(
  prev: ParticipantRowComparable,
  next: ParticipantRowComparable,
): boolean {
  return (
    prev.channelId === next.channelId &&
    prev.identity === next.identity &&
    prev.displayName === next.displayName &&
    prev.isSelf === next.isSelf &&
    prev.isMuted === next.isMuted &&
    prev.avatarUrl === next.avatarUrl &&
    prev.isTalking === next.isTalking &&
    areParticipantAudioPrefsEqual(prev.audioPref, next.audioPref) &&
    prev.canDragMove === next.canDragMove &&
    prev.hasFailedAvatar === next.hasFailedAvatar &&
    prev.isDraggingThis === next.isDraggingThis &&
    prev.depth === next.depth
  );
}

export interface ChannelRowComparable {
  channelId: string;
  name: string;
  description: string;
  maxUsers: number;
  memberCount: number;
  e2eeEnabled: boolean;
  e2eeMode?: string;
  audioProfile?: Channel["audio_profile"];
  presentationKind?: ChannelPresentationKind;
  depth: number;
  hasChildren: boolean;
  isExpanded: boolean;
  isSelected: boolean;
  isCurrent: boolean;
  isSwitching: boolean;
  liveCount: number;
  unreadCount: number;
  mentionUnreadCount: number;
  isDropTarget: boolean;
  isDropDenied: boolean;
}

export function areChannelRowPropsEqual(
  prev: ChannelRowComparable,
  next: ChannelRowComparable,
): boolean {
  return (
    prev.channelId === next.channelId &&
    prev.name === next.name &&
    prev.description === next.description &&
    prev.maxUsers === next.maxUsers &&
    prev.memberCount === next.memberCount &&
    prev.e2eeEnabled === next.e2eeEnabled &&
    prev.e2eeMode === next.e2eeMode &&
    prev.audioProfile === next.audioProfile &&
    (prev.presentationKind ?? "channel") === (next.presentationKind ?? "channel") &&
    prev.depth === next.depth &&
    prev.hasChildren === next.hasChildren &&
    prev.isExpanded === next.isExpanded &&
    prev.isSelected === next.isSelected &&
    prev.isCurrent === next.isCurrent &&
    prev.isSwitching === next.isSwitching &&
    prev.liveCount === next.liveCount &&
    prev.unreadCount === next.unreadCount &&
    prev.mentionUnreadCount === next.mentionUnreadCount &&
    prev.isDropTarget === next.isDropTarget &&
    prev.isDropDenied === next.isDropDenied
  );
}

function areOptionalStringArraysEqual(
  a: readonly string[] | undefined,
  b: readonly string[] | undefined,
): boolean {
  if (a === b) return true;
  if (!a || !b) return false;
  return areStringArraysEqual(a, b);
}

export interface ChatGroupRowComparable {
  group: ChatMessageGroup;
  isDirectMode: boolean;
  selfIdentity: string;
  locale: string;
  cacheEpoch: number;
  retentionSeconds: number | null;
  isVoiceCallActive: boolean;
  isDeafened: boolean;
  ignoredIdentities: readonly string[];
  displayNameByIdentity: Readonly<Record<string, string>>;
  presenceAvatarUrlByIdentity: Readonly<Record<string, string | undefined>>;
  attachmentsById: Readonly<Record<string, Attachment>>;
  originalDownloadStatesById: Readonly<Record<string, OriginalDownloadState>>;
  watermarksByMessageId: Readonly<Record<string, readonly MessageReaderInfo[]>>;
  channelReadCursors: readonly ReadCursor[];
  directPeerReceiptsByPeer: Readonly<Record<string, PeerReadReceipt | null | undefined>>;
  socialAliasesByIdentity?: Readonly<Record<string, string>>;
  participants: readonly PresenceParticipant[];
  historySenderNames: Readonly<Record<string, string>>;
}

function areReactionSummaryArraysEqual(
  a?: readonly ReactionSummary[],
  b?: readonly ReactionSummary[],
): boolean {
  if (a === b) return true;
  if (!a || !b) return (a?.length ?? 0) === 0 && (b?.length ?? 0) === 0;
  if (a.length !== b.length) return false;
  for (let i = 0; i < a.length; i += 1) {
    if (
      a[i].emoji !== b[i].emoji ||
      a[i].count !== b[i].count ||
      a[i].reacted_by_me !== b[i].reacted_by_me
    ) {
      return false;
    }
  }
  return true;
}

function areChatGroupEntriesEqual(prev: ChatMessageGroup, next: ChatMessageGroup): boolean {
  if (prev === next) return true;
  if (
    prev.key !== next.key ||
    prev.kind !== next.kind ||
    prev.senderId !== next.senderId ||
    prev.senderName !== next.senderName ||
    prev.isSelf !== next.isSelf ||
    prev.timeSeparatorLabel !== next.timeSeparatorLabel ||
    prev.items.length !== next.items.length
  ) {
    return false;
  }
  for (let i = 0; i < prev.items.length; i += 1) {
    const a = prev.items[i];
    const b = next.items[i];
    if (
      a.showTimestamp !== b.showTimestamp ||
      a.timeLabel !== b.timeLabel ||
      a.position !== b.position ||
      a.showsTail !== b.showsTail ||
      a.effectiveShowsTail !== b.effectiveShowsTail ||
      a.isLatestSentOutgoing !== b.isLatestSentOutgoing
    ) {
      return false;
    }
    const ea = a.entry;
    const eb = b.entry;
    if (ea === eb) continue;
    if (
      ea.id !== eb.id ||
      ea.channelId !== eb.channelId ||
      ea.kind !== eb.kind ||
      ea.senderId !== eb.senderId ||
      ea.senderName !== eb.senderName ||
      ea.body !== eb.body ||
      ea.sentAtIso !== eb.sentAtIso ||
      ea.editedAt !== eb.editedAt ||
      ea.deletedAt !== eb.deletedAt ||
      ea.replyToId !== eb.replyToId ||
      ea.status !== eb.status ||
      ea.errorMessage !== eb.errorMessage ||
      ea.variant !== eb.variant ||
      ea.seq !== eb.seq ||
      ea.clientMsgId !== eb.clientMsgId ||
      ea.recipientIdentity !== eb.recipientIdentity ||
      ea.mentionAll !== eb.mentionAll ||
      !areOptionalStringArraysEqual(ea.attachmentIds, eb.attachmentIds) ||
      !areOptionalStringArraysEqual(ea.mentionIdentities, eb.mentionIdentities) ||
      !areReactionSummaryArraysEqual(ea.reactions, eb.reactions)
    ) {
      return false;
    }
  }
  return true;
}

/**
 * Pure structural equality comparator for memoized chat message group rows.
 * Only inspects attachments, watermarks, and DM receipts referenced by `group`,
 * so unrelated state changes (activeSpeakerIds, localMicPreview, draft text,
 * or updates to other messages) skip re-rendering unchanged rows.
 */
export function areChatGroupRowPropsEqual(
  prev: ChatGroupRowComparable,
  next: ChatGroupRowComparable,
): boolean {
  if (
    prev.isDirectMode !== next.isDirectMode ||
    prev.selfIdentity !== next.selfIdentity ||
    prev.locale !== next.locale ||
    prev.cacheEpoch !== next.cacheEpoch ||
    prev.retentionSeconds !== next.retentionSeconds ||
    prev.isVoiceCallActive !== next.isVoiceCallActive ||
    prev.isDeafened !== next.isDeafened
  ) {
    return false;
  }
  if (!areChatGroupEntriesEqual(prev.group, next.group)) return false;

  if (prev.displayNameByIdentity !== next.displayNameByIdentity) return false;
  if (prev.presenceAvatarUrlByIdentity !== next.presenceAvatarUrlByIdentity) return false;
  if (prev.socialAliasesByIdentity !== next.socialAliasesByIdentity) return false;
  if (prev.historySenderNames !== next.historySenderNames) return false;
  if (!areStringArraysEqual(prev.ignoredIdentities, next.ignoredIdentities)) return false;

  // Check only attachments referenced by this group.
  if (
    prev.attachmentsById !== next.attachmentsById ||
    prev.originalDownloadStatesById !== next.originalDownloadStatesById
  ) {
    for (const item of next.group.items) {
      const ids = item.entry.attachmentIds;
      if (!ids) continue;
      for (const id of ids) {
        if (prev.attachmentsById[id] !== next.attachmentsById[id]) return false;
        if (prev.originalDownloadStatesById[id] !== next.originalDownloadStatesById[id]) {
          return false;
        }
      }
    }
  }

  // Check only watermarks and receipts relevant to this group.
  if (prev.watermarksByMessageId !== next.watermarksByMessageId) {
    for (const item of next.group.items) {
      const id = item.entry.id;
      if (prev.watermarksByMessageId[id] !== next.watermarksByMessageId[id]) return false;
    }
  }

  const hasPm = next.group.items.some((item) => item.entry.variant === "pm");
  const hasLatestChannelOutgoing = next.group.items.some(
    (item) => item.entry.variant !== "pm" && item.isLatestSentOutgoing,
  );
  if (hasLatestChannelOutgoing && prev.channelReadCursors !== next.channelReadCursors) {
    return false;
  }
  if (hasLatestChannelOutgoing && prev.participants !== next.participants) {
    return false;
  }
  if (hasPm && prev.directPeerReceiptsByPeer !== next.directPeerReceiptsByPeer) {
    for (const item of next.group.items) {
      if (item.entry.variant !== "pm") continue;
      const peerId =
        item.entry.senderId === next.selfIdentity
          ? (item.entry.recipientIdentity ?? "")
          : item.entry.senderId;
      if (!peerId) continue;
      if (prev.directPeerReceiptsByPeer[peerId] !== next.directPeerReceiptsByPeer[peerId]) {
        return false;
      }
    }
  }

  return true;
}

function compareIsoTimestamps(a?: string, b?: string): number {
  if (!a && !b) return 0;
  if (a && !b) return 1;
  if (!a && b) return -1;
  const aMs = Date.parse(a!);
  const bMs = Date.parse(b!);
  if (Number.isFinite(aMs) && Number.isFinite(bMs) && aMs !== bMs) {
    return aMs > bMs ? 1 : -1;
  }
  if (a! === b!) return 0;
  return a! > b! ? 1 : -1;
}

export const MESSAGE_EDIT_UI_STYLE = Object.freeze({
  bannerBarWidth: 2.5,
  bannerCornerRadius: 12,
  bannerHorizontalPadding: 12,
  bannerVerticalPadding: 7,
  highlightDurationMs: 1500,
});

export interface MessageEditLabels {
  editMenuItem: string;
  editedBadge: string;
  editingTitle: string;
  cancelEditAria: string;
  editFailedTitle: string;
  editDeletedTitle: string;
  editDeletedDetail: string;
  editForbiddenDetail: string;
  editTooLargeDetail: string;
  editRateLimitedDetail: string;
}

export function getMessageEditLabels(locale: string = "en"): MessageEditLabels {
  const isZh = locale.toLowerCase().startsWith("zh");
  if (isZh) {
    return {
      editMenuItem: "编辑",
      editedBadge: "(已编辑)",
      editingTitle: "编辑消息",
      cancelEditAria: "取消编辑",
      editFailedTitle: "无法编辑消息",
      editDeletedTitle: "消息已删除",
      editDeletedDetail: "此消息已被删除，无法继续编辑。",
      editForbiddenDetail: "只能编辑自己发送的消息。",
      editTooLargeDetail: "消息长度超过 4096 字节限制。",
      editRateLimitedDetail: "操作过于频繁，请稍后再试。",
    };
  }
  return {
    editMenuItem: "Edit",
    editedBadge: "(edited)",
    editingTitle: "Editing message",
    cancelEditAria: "Cancel edit",
    editFailedTitle: "Could not edit message",
    editDeletedTitle: "Message was deleted",
    editDeletedDetail: "This message was deleted and can no longer be edited.",
    editForbiddenDetail: "You can only edit your own messages.",
    editTooLargeDetail: "Message exceeds the 4096-byte limit.",
    editRateLimitedDetail: "You are editing too quickly. Please wait a moment.",
  };
}

export interface MessageEditResult {
  ok: boolean;
  error?: string;
  status?: number;
  deleted?: boolean;
  unchanged?: boolean;
}

/**
 * Returns whether `entry` is eligible for author-only message editing
 * (context menu or Telegram-style Up-Arrow quick edit) in channels and DMs.
 */
export function isMessageEditableByUser(
  entry: ChatMessageEntry,
  localIdentity: string | null | undefined,
): boolean {
  const selfId = typeof localIdentity === "string" ? localIdentity.trim() : "";
  if (!selfId) return false;
  if (entry.kind !== "chat") return false;
  if (entry.status !== "sent") return false;
  if (entry.senderId !== selfId) return false;
  if (entry.deletedAt) return false;
  if (!entry.id || entry.id.trim().length === 0) return false;
  if (entry.body.trim().length === 0) return false;
  return true;
}

/**
 * Scans `entries` newest-to-oldest and returns the latest own editable message
 * matching the Apple `MumboMessageQuickEditResolver` contract.
 */
export function resolveLatestEditableMessage(
  entries: readonly ChatMessageEntry[],
  localIdentity: string | null | undefined,
): ChatMessageEntry | null {
  for (let i = entries.length - 1; i >= 0; i -= 1) {
    const candidate = entries[i];
    if (isMessageEditableByUser(candidate, localIdentity)) {
      return candidate;
    }
  }
  return null;
}

/**
 * Unchanged trimmed text exits edit mode without issuing a PATCH request.
 */
export function isUnchangedMessageEdit(originalBody: string, nextDraft: string): boolean {
  return originalBody.trim() === nextDraft.trim();
}

export type ComposerQuickEditKeyAction =
  | "ignore"
  | "mention_up"
  | "mention_down"
  | "mention_accept"
  | "mention_dismiss"
  | "edit_last_message"
  | "cancel_edit"
  | "submit"
  | "pass_through";

export interface ComposerQuickEditKeyInput {
  key: string;
  keyCode?: number;
  isComposing?: boolean;
  shiftKey?: boolean;
  altKey?: boolean;
  metaKey?: boolean;
  ctrlKey?: boolean;
  isMentionPopoverOpen: boolean;
  draftLength: number;
  pendingAttachmentCount: number;
  isEditing: boolean;
  isReplying?: boolean;
  canCompose: boolean;
  hasEditableMessage: boolean;
}

/**
 * Resolves composer keyboard actions with strict priority:
 * `IME (isComposing / keyCode 229) > @mention popover > ArrowUp quick edit > normal caret`.
 * Escape dismisses `@mention` first, then cancels active edit mode while keeping focus.
 */
export function resolveComposerQuickEditKeyAction(
  input: ComposerQuickEditKeyInput,
): ComposerQuickEditKeyAction {
  if (input.isComposing || input.keyCode === 229) {
    return "ignore";
  }

  if (input.isMentionPopoverOpen) {
    if (input.key === "ArrowDown") return "mention_down";
    if (input.key === "ArrowUp") return "mention_up";
    if (input.key === "Tab" || (input.key === "Enter" && !input.shiftKey && !input.altKey)) {
      return "mention_accept";
    }
    if (input.key === "Escape") return "mention_dismiss";
  }

  if (input.key === "Escape" && input.isEditing) {
    return "cancel_edit";
  }

  if (
    input.key === "ArrowUp" &&
    !input.shiftKey &&
    !input.altKey &&
    !input.metaKey &&
    !input.ctrlKey &&
    input.canCompose &&
    input.draftLength === 0 &&
    input.pendingAttachmentCount === 0 &&
    !input.isEditing &&
    !input.isReplying &&
    input.hasEditableMessage
  ) {
    return "edit_last_message";
  }

  if (input.key === "Enter" && !input.shiftKey && !input.metaKey && !input.ctrlKey) {
    return "submit";
  }

  return "pass_through";
}

export interface MessageDeleteResult {
  ok: boolean;
  error?: string;
  status?: number;
}

export interface MessageReactionResult {
  ok: boolean;
  error?: string;
  status?: number;
}

export interface MessageActionsLabels {
  addReactionLabel: string;
  moreEmojiLabel: string;
  replyMenuItem: string;
  replyingToTitle: (senderName: string) => string;
  cancelReplyAria: string;
  deleteMenuItem: string;
  deleteConfirmTitle: string;
  deleteConfirmBody: string;
  deleteConfirmButton: string;
  cancelLabel: string;
  deletedTombstoneText: string;
  originalDeletedText: string;
  originalUnavailableText: string;
  copyTextMenuItem: string;
  copyImageMenuItem: string;
  openQuickLookMenuItem: string;
  showAsGridMenuItem: string;
  showAsStackMenuItem: string;
  customEmojiPlaceholder: string;
  customEmojiSubmitLabel: string;
  deleteFailedTitle: string;
  reactionFailedTitle: string;
  reactionLimitDetail: string;
}

export function getMessageActionsLabels(locale?: string): MessageActionsLabels {
  const isZh = typeof locale === "string" && locale.toLowerCase().startsWith("zh");
  if (isZh) {
    return {
      addReactionLabel: "添加反应",
      moreEmojiLabel: "更多表情…",
      replyMenuItem: "回复",
      replyingToTitle: (name) => `正在回复 ${name}`,
      cancelReplyAria: "取消回复",
      deleteMenuItem: "删除",
      deleteConfirmTitle: "删除消息？",
      deleteConfirmBody: "删除后所有人将看到“此消息已删除”占位提示。",
      deleteConfirmButton: "删除",
      cancelLabel: "取消",
      deletedTombstoneText: "此消息已删除",
      originalDeletedText: "原消息已删除",
      originalUnavailableText: "原消息不可用",
      copyTextMenuItem: "复制文本",
      copyImageMenuItem: "复制图片",
      openQuickLookMenuItem: "快速查看",
      showAsGridMenuItem: "网格视图",
      showAsStackMenuItem: "堆叠视图",
      customEmojiPlaceholder: "输入单个表情…",
      customEmojiSubmitLabel: "添加",
      deleteFailedTitle: "删除消息失败",
      reactionFailedTitle: "更新表情反应失败",
      reactionLimitDetail: "每条消息最多添加 20 种不同表情。",
    };
  }
  return {
    addReactionLabel: "Add Reaction",
    moreEmojiLabel: "More Emoji…",
    replyMenuItem: "Reply",
    replyingToTitle: (name) => `Replying to ${name}`,
    cancelReplyAria: "Cancel reply",
    deleteMenuItem: "Delete",
    deleteConfirmTitle: "Delete Message?",
    deleteConfirmBody: "This message will be replaced with a deleted placeholder for everyone.",
    deleteConfirmButton: "Delete",
    cancelLabel: "Cancel",
    deletedTombstoneText: "This message was deleted",
    originalDeletedText: "Original message was deleted",
    originalUnavailableText: "Original message unavailable",
    copyTextMenuItem: "Copy Text",
    copyImageMenuItem: "Copy Image",
    openQuickLookMenuItem: "Open in Quick Look",
    showAsGridMenuItem: "Show as Grid",
    showAsStackMenuItem: "Show as Stack",
    customEmojiPlaceholder: "Custom emoji…",
    customEmojiSubmitLabel: "Add",
    deleteFailedTitle: "Failed to delete message",
    reactionFailedTitle: "Failed to update reaction",
    reactionLimitDetail: "Maximum of 20 distinct emoji reactions per message.",
  };
}

/**
 * Returns whether `entry` can be deleted by `localIdentity`.
 * Author may delete own messages in channels & DMs; `manage_messages` applies
 * strictly to channel messages and NEVER to direct messages.
 */
export function isMessageDeletableByUser(
  entry: Pick<ChatMessageEntry, "id" | "kind" | "status" | "senderId" | "deletedAt" | "variant">,
  localIdentity: string | null | undefined,
  options?: { isDirectMode?: boolean; canManageChannelMessages?: boolean },
): boolean {
  const selfId = typeof localIdentity === "string" ? localIdentity.trim() : "";
  if (!selfId) return false;
  if (entry.kind !== "chat") return false;
  if (entry.status !== "sent") return false;
  if (entry.deletedAt) return false;
  if (!entry.id || entry.id.trim().length === 0) return false;
  if (entry.senderId === selfId) return true;
  const isDirect = options?.isDirectMode === true || entry.variant === "pm";
  if (isDirect) return false;
  return options?.canManageChannelMessages === true;
}

/**
 * Applies an optimistic emoji toggle on a message's reaction list while respecting
 * the 20 distinct emoji cap.
 */
export function applyOptimisticReactionToggle(
  reactions: readonly ReactionSummary[] | undefined,
  rawEmoji: string,
): { nextReactions: ReactionSummary[]; action: "add" | "remove"; limitExceeded?: boolean } {
  const emoji = rawEmoji.trim();
  const list = (reactions ?? []).map((r) => ({ ...r }));
  const idx = list.findIndex((r) => r.emoji === emoji);
  if (idx >= 0) {
    const existing = list[idx];
    if (existing.reacted_by_me) {
      const nextCount = existing.count - 1;
      if (nextCount <= 0) {
        list.splice(idx, 1);
      } else {
        list[idx] = { emoji, count: nextCount, reacted_by_me: false };
      }
      return { nextReactions: list, action: "remove" };
    }
    list[idx] = { emoji, count: existing.count + 1, reacted_by_me: true };
    return { nextReactions: list, action: "add" };
  }
  if (list.length >= MAX_REACTIONS_PER_MESSAGE) {
    return { nextReactions: list, action: "add", limitExceeded: true };
  }
  list.push({ emoji, count: 1, reacted_by_me: true });
  return { nextReactions: list, action: "add" };
}

/**
 * Reconciles an incoming `message_reactions_updated` SSE event into a message's
 * reaction summaries while preserving the viewer's own `reacted_by_me` state
 * when another user is the actor (`actor !== localIdentity`).
 */
export function applyReactionUpdatedEvent(
  reactions: readonly ReactionSummary[] | undefined,
  payload: MessageReactionsUpdatedPayload,
  localIdentity: string | null | undefined,
): ReactionSummary[] {
  const selfId = typeof localIdentity === "string" ? localIdentity.trim() : "";
  const isSelfActor = Boolean(selfId) && payload.actor === selfId;
  const list = (reactions ?? []).map((r) => ({ ...r }));
  const idx = list.findIndex((r) => r.emoji === payload.emoji);
  const nextCount = Math.max(0, Math.floor(payload.count));

  if (nextCount <= 0) {
    if (idx >= 0) {
      list.splice(idx, 1);
    }
    return list;
  }

  if (idx >= 0) {
    const prev = list[idx];
    list[idx] = {
      emoji: payload.emoji,
      count: nextCount,
      reacted_by_me: isSelfActor ? payload.action === "added" : prev.reacted_by_me,
    };
    return list;
  }

  if (!isValidReactionEmoji(payload.emoji)) {
    return list;
  }

  list.push({
    emoji: payload.emoji,
    count: nextCount,
    reacted_by_me: isSelfActor ? payload.action === "added" : false,
  });
  return list;
}

/**
 * Fail-closed DM peer resolution for `message_reactions_updated` (`scope: "direct"`):
 * resolves the conversation peer symmetrically relative to `localIdentity` and
 * rejects third-party events where neither `actor` nor `peer_identity` is local.
 */
export function resolveDirectReactionPeerIdentity(
  payload: MessageReactionsUpdatedPayload,
  localIdentity: string | null | undefined,
): string | null {
  if (payload.scope !== "direct") return null;
  const selfId = typeof localIdentity === "string" ? localIdentity.trim() : "";
  const actor = payload.actor.trim();
  const peer = typeof payload.peer_identity === "string" ? payload.peer_identity.trim() : "";
  if (!selfId || !actor || !peer) return null;
  if (actor === selfId) return peer;
  if (peer === selfId) return actor;
  return null;
}

export type PhotoLayoutToggleAction = "show_as_grid" | "show_as_stack";

export interface UnifiedMessageContextMenuPhotoInput {
  attachmentId: string;
  isExpired: boolean;
  canCopyImage: boolean;
  canOpenQuickLook: boolean;
  layoutToggle: PhotoLayoutToggleAction | null;
}

export interface UnifiedMessageContextMenuInput {
  entry: Pick<
    ChatMessageEntry,
    "id" | "kind" | "status" | "senderId" | "body" | "deletedAt" | "variant" | "attachmentIds"
  >;
  selectedText?: string | null;
  locale?: string;
  selfIdentity?: string | null;
  isDirectMode?: boolean;
  canManageChannelMessages?: boolean;
  hasReactionCallback?: boolean;
  hasReplyCallback?: boolean;
  hasEditCallback?: boolean;
  hasDeleteCallback?: boolean;
  hasReadByAction?: boolean;
  photo?: UnifiedMessageContextMenuPhotoInput | null;
}

export interface UnifiedMessageContextMenuModel {
  copyTextAction: MessageCopyAction;
  quickReactionEmojis: readonly string[];
  showsMoreEmoji: boolean;
  showsReply: boolean;
  showsEdit: boolean;
  showsReadBy: boolean;
  showsDelete: boolean;
  showsCopyImage: boolean;
  showsOpenInQuickLook: boolean;
  layoutToggle: PhotoLayoutToggleAction | null;
  hasMessageActions: boolean;
  hasImageActions: boolean;
}

/**
 * Pure, unit-testable unified context-menu inventory matching Apple's
 * `IMessagePhotoContextMenuItems.resolve` & `MumboMessageBubbleMenuDescriptor`
 * across text bubbles, single images, multi-image stacks, grid tiles, captioned
 * images, and expired images.
 */
export function resolveUnifiedMessageContextMenu(
  input: UnifiedMessageContextMenuInput,
): UnifiedMessageContextMenuModel {
  const { entry, photo } = input;
  const isActionableMessage =
    entry.kind === "chat" &&
    entry.status === "sent" &&
    !entry.deletedAt &&
    Boolean(entry.id && entry.id.trim().length > 0);

  const rawCopyAction = resolveMessageCopyAction({
    body: entry.body,
    deletedAt: entry.deletedAt,
    selectedText: photo ? "" : (input.selectedText ?? ""),
    locale: input.locale,
  });
  // When photo actions are also present alongside non-empty text, label full-body copy as "Copy Text".
  const labels = getMessageActionsLabels(input.locale);
  const copyTextAction: MessageCopyAction =
    photo && rawCopyAction.kind === "copy_message"
      ? { ...rawCopyAction, label: labels.copyTextMenuItem }
      : rawCopyAction;

  const canReact = isActionableMessage && input.hasReactionCallback === true;
  const quickReactionEmojis = canReact ? QUICK_REACTION_EMOJIS : [];
  const showsMoreEmoji = canReact;
  const showsReply = isActionableMessage && input.hasReplyCallback === true;
  const showsEdit =
    isActionableMessage &&
    input.hasEditCallback === true &&
    isMessageEditableByUser(entry as ChatMessageEntry, input.selfIdentity);
  const showsReadBy = isActionableMessage && input.hasReadByAction !== false;
  const showsDelete =
    isActionableMessage &&
    input.hasDeleteCallback === true &&
    isMessageDeletableByUser(entry, input.selfIdentity, {
      isDirectMode: input.isDirectMode,
      canManageChannelMessages: input.canManageChannelMessages,
    });

  const showsCopyImage = Boolean(photo && !photo.isExpired);
  const showsOpenInQuickLook = Boolean(photo && !photo.isExpired && photo.canOpenQuickLook);
  const layoutToggle = photo?.layoutToggle ?? null;

  const hasMessageActions =
    copyTextAction.kind !== "none" ||
    quickReactionEmojis.length > 0 ||
    showsMoreEmoji ||
    showsReply ||
    showsEdit ||
    showsReadBy ||
    showsDelete;
  const hasImageActions = showsCopyImage || showsOpenInQuickLook || layoutToggle !== null;

  return {
    copyTextAction,
    quickReactionEmojis,
    showsMoreEmoji,
    showsReply,
    showsEdit,
    showsReadBy,
    showsDelete,
    showsCopyImage,
    showsOpenInQuickLook,
    layoutToggle,
    hasMessageActions,
    hasImageActions,
  };
}
