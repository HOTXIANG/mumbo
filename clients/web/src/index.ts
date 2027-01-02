/**
 * Mumbo Web client protocol types and minimal control-plane client.
 * Mirrors protocol/openapi.yaml 1:1. Zero runtime dependencies.
 */

import {
  MAX_LIVE_VIDEO_BYTES,
  isAllowedAttachmentMimeType,
  isAllowedLiveVideoMimeType,
  isValidAttachmentId,
  isValidReactionEmoji,
  normalizeMimeType,
  redactSecretsFromError,
  sanitizeMentionIdentities,
  sanitizeUploadFilename,
  validateAttachmentIds,
} from "./attachments.ts";
import type {
  Attachment,
  AttachmentDownloadResult,
  AttachmentVariant,
  ChannelMessageDTO,
  MessageDeleteResponse,
  MessageMutationResponse,
  MessageReactionResponse,
  SendChannelMessageRequest,
  UpdateMessageRequest,
} from "./attachments.ts";
import { sanitizeLiveStream } from "./events.ts";

export type LiveStreamSource = "screen_share" | "whip";

export type LiveStreamPreset = "bypass" | "720p30" | "1080p60";

export type LiveStreamStatus = "pending" | "buffering" | "live" | "ending" | "error";

export type ScreenSharePreset = "720p30" | "1080p60" | "source";

/**
 * Sanitized channel live stream summary matching `ChannelLiveStream` in
 * `protocol/openapi.yaml`. Strictly omits `stream_key` and `whip_url`.
 */
export interface LiveStream {
  stream_id: string;
  channel_id: string;
  room_name: string;
  source: LiveStreamSource;
  ingress_id?: string;
  participant_identity: string;
  owner_identity?: string;
  title?: string;
  preset?: LiveStreamPreset;
  enable_transcoding?: boolean;
  status: LiveStreamStatus;
  has_stream_key?: boolean;
  track_sid?: string;
  has_audio: boolean;
  has_video: boolean;
  started_at?: string;
  updated_at?: string;
}

/**
 * Response payload from `GET /api/v1/channels/{id}/live`.
 * Strictly omits `stream_key` and `whip_url`.
 */
export interface ChannelLiveResponse {
  channel_id: string;
  room_name: string;
  voice_node_id?: string;
  stream_node_id?: string;
  stream_node_region?: string;
  stream_split?: boolean;
  e2ee_enabled: boolean;
  whip_available: boolean;
  max_concurrent_streams: number;
  active_count: number;
  streams: LiveStream[];
}

export interface CreateWhipIngressRequest {
  title?: string;
  preset?: LiveStreamPreset;
  password?: string;
}

/**
 * Ephemeral one-time response payload from `POST /api/v1/channels/{id}/live/whip`.
 * `stream_key` MUST stay strictly in volatile memory and never be persisted or logged.
 */
export interface CreateWhipIngressResponse {
  ingress_id: string;
  channel_id: string;
  room_name: string;
  stream_node_id?: string;
  stream_node_region?: string;
  participant_identity: string;
  owner_identity: string;
  title: string;
  preset: LiveStreamPreset;
  enable_transcoding: boolean;
  whip_url: string;
  stream_key: string;
  has_stream_key: boolean;
  status: string;
  created_at: string;
  idle_expires_at?: string;
}

export type MediaNodeCapability = "voice" | "stream";

export type MediaNodeHealthStatus = "unknown" | "healthy" | "degraded" | "unhealthy";

/**
 * Redacted Media Node summary matching `MediaNode` in `protocol/openapi.yaml`.
 * Strictly omits `api_key` and `api_secret`.
 */
export interface MediaNodeSummary {
  id: string;
  name: string;
  region?: string;
  ws_url?: string;
  capabilities: MediaNodeCapability[];
  enabled: boolean;
  is_default: boolean;
  priority?: number;
  max_rooms?: number;
  health_status: MediaNodeHealthStatus;
  health_latency_ms?: number;
  last_probe_at?: string;
  voice_channel_count?: number;
  stream_channel_count?: number;
}

export type LiveStreamTokenRole = "viewer" | "broadcaster";

export interface LiveStreamTokenRequest {
  role?: LiveStreamTokenRole;
}

/**
 * Response payload from `POST /api/v1/channels/{id}/live/token`.
 * `token` is sensitive and must remain strictly in volatile memory (never logged or stored in UI state).
 */
export interface LiveStreamTokenResponse {
  url: string;
  token: string;
  channel_id: string;
  room_name: string;
  stream_node_id: string;
  stream_node_region?: string;
  role: LiveStreamTokenRole;
  identity: string;
  display_name: string;
  expires_at: string;
  token_ttl_seconds?: number;
  server_time?: string;
}

/**
 * Request payload for `PATCH /api/v1/channels/{id}` and `PATCH /api/v1/admin/channels/{id}`.
 * Pass empty string `""` for `voice_node_id` / `stream_node_id` to clear back to default.
 */
export interface UpdateChannelRequest {
  parent_id?: string;
  name?: string;
  description?: string;
  position?: number;
  max_users?: number;
  temporary?: boolean;
  password?: string;
  clear_password?: boolean;
  audio_profile?: ChannelAudioProfile;
  e2ee_enabled?: boolean;
  allow_screen_share?: boolean;
  allow_video?: boolean;
  voice_node_id?: string;
  stream_node_id?: string;
}

export interface DeleteWhipIngressResponse {
  ingress_id: string;
  channel_id: string;
  room_name: string;
  deleted: boolean;
}

export interface HealthResponse {
  status: string;
}

export interface PublicStatusResponse {
  status: string;
  version: string;
  channel_count: number;
  active_users?: number | null;
  max_users?: number | null;
  allow_anonymous: boolean;
  server_loopback_enabled?: boolean;
  server_time: string;
}

export interface RetentionPolicyInfo {
  message_retention_seconds: number;
  attachment_retention_seconds: number;
  max_retention_seconds: number;
}

export const DEFAULT_AUDIO_MIXER_IDENTITY = "mumbo-mixer";
export const DEFAULT_AUDIO_MIX_TRACK_PREFIX = "mumbo-mix:";
export const DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ = 48_000;
export const DEFAULT_AUDIO_MIX_CHANNELS = 2;
export const AUDIO_MIX_MIN_VOLUME = 0.0;
export const AUDIO_MIX_MAX_VOLUME = 3.0;
export const AUDIO_MIX_MAX_SPEAKERS = 128;

export type DownlinkAudioMode = "mixed" | "direct";

export type AudioMixFallbackReason =
  | "default"
  | "e2ee"
  | "mixer_unavailable"
  | "client_override"
  | (string & {});

export type AudioMixSyncState = "applied" | "pending" | "unavailable" | (string & {});

export interface ServerCapabilities {
  server_audio_mix?: boolean;
  default_downlink_audio_mode?: DownlinkAudioMode;
}

export interface TokenAudioMixConfig {
  mode: DownlinkAudioMode;
  reason: AudioMixFallbackReason;
  mixer_identity: string;
  mix_track_name: string;
  sample_rate_hz: number;
  channels: number;
}

export interface SpeakerMixPreference {
  volume: number;
  muted: boolean;
  split: boolean;
}

export interface SpeakerMixPreferenceUpdate {
  volume?: number;
  muted?: boolean;
  split?: boolean;
}

export interface AudioMixPreferences {
  channel_id: string;
  room_name: string;
  listener_identity: string;
  mode: DownlinkAudioMode;
  reason: AudioMixFallbackReason;
  preferred_mode?: DownlinkAudioMode;
  mixer_identity: string;
  mix_track_name: string;
  sample_rate_hz: number;
  channels: number;
  speakers: Record<string, SpeakerMixPreference>;
  revision: number;
  applied_revision: number;
  sync_state: AudioMixSyncState;
  updated_at?: string;
}

export interface UpdateAudioMixPreferencesRequest {
  identity?: string;
  mode?: DownlinkAudioMode;
  speakers?: Record<string, SpeakerMixPreferenceUpdate>;
}

const AUDIO_MIX_CONTROL_CHAR_RE = /[\u0000-\u001F\u007F]/;

export function normalizeDownlinkAudioMode(raw: unknown): DownlinkAudioMode {
  return typeof raw === "string" && raw.trim() === "mixed" ? "mixed" : "direct";
}

export function normalizeAudioMixFallbackReason(raw: unknown): AudioMixFallbackReason {
  if (typeof raw !== "string") return "mixer_unavailable";
  const trimmed = raw.trim();
  return trimmed.length > 0 ? trimmed : "mixer_unavailable";
}

export function normalizeAudioMixSyncState(raw: unknown): AudioMixSyncState {
  if (typeof raw !== "string") return "unavailable";
  const trimmed = raw.trim();
  return trimmed.length > 0 ? trimmed : "unavailable";
}

export function clampAudioMixVolume(raw: number): number {
  if (!Number.isFinite(raw)) return 1.0;
  return Math.max(AUDIO_MIX_MIN_VOLUME, Math.min(AUDIO_MIX_MAX_VOLUME, raw));
}

export function buildDefaultMixTrackName(listenerIdentity: string): string {
  const trimmed = listenerIdentity.trim();
  return trimmed.length > 0 ? `${DEFAULT_AUDIO_MIX_TRACK_PREFIX}${trimmed}` : "";
}

/**
 * Exact case-sensitive identity check matching `LiveKitAudioMixPolicy.isMixerServiceParticipant`
 * against the effective mixer identity (default `"mumbo-mixer"`).
 */
export function isMixerServiceIdentity(
  identity: string | null | undefined,
  mixerIdentity: string = DEFAULT_AUDIO_MIXER_IDENTITY,
): boolean {
  if (typeof identity !== "string" || identity.length === 0) return false;
  const trimmedMixer = mixerIdentity.trim();
  const effectiveMixer = trimmedMixer.length > 0 ? trimmedMixer : DEFAULT_AUDIO_MIXER_IDENTITY;
  return identity === effectiveMixer;
}

/**
 * Validates a remote speaker key for ADR-0009 `PUT /api/v1/channels/{id}/audio-mix/preferences`.
 * Rejects empty keys, leading/trailing whitespace, control characters, >128 UTF-8 bytes,
 * and the reserved `mumbo-mixer` identity.
 */
export function isValidAudioMixSpeakerKey(
  key: string,
  mixerIdentity: string = DEFAULT_AUDIO_MIXER_IDENTITY,
): boolean {
  if (typeof key !== "string" || key.length === 0) return false;
  if (key.trim() !== key) return false;
  if (AUDIO_MIX_CONTROL_CHAR_RE.test(key)) return false;
  const bytes = new TextEncoder().encode(key).byteLength;
  if (bytes < 1 || bytes > 128) return false;
  if (key.toLowerCase() === DEFAULT_AUDIO_MIXER_IDENTITY) return false;
  if (isMixerServiceIdentity(key, mixerIdentity)) return false;
  return true;
}

export function normalizeServerCapabilities(raw: unknown): ServerCapabilities | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const obj = raw as Record<string, unknown>;
  const out: ServerCapabilities = {};
  if (typeof obj.server_audio_mix === "boolean") {
    out.server_audio_mix = obj.server_audio_mix;
  }
  if (typeof obj.default_downlink_audio_mode === "string") {
    out.default_downlink_audio_mode = normalizeDownlinkAudioMode(obj.default_downlink_audio_mode);
  }
  return out;
}

export function normalizeTokenAudioMixConfig(
  raw: unknown,
  listenerIdentity?: string,
): TokenAudioMixConfig | undefined {
  if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
  const obj = raw as Record<string, unknown>;
  const mode = normalizeDownlinkAudioMode(obj.mode);
  const reason = normalizeAudioMixFallbackReason(obj.reason);
  const rawMixer = typeof obj.mixer_identity === "string" ? obj.mixer_identity.trim() : "";
  const mixer_identity = rawMixer.length > 0 ? rawMixer : DEFAULT_AUDIO_MIXER_IDENTITY;
  const rawTrack = typeof obj.mix_track_name === "string" ? obj.mix_track_name.trim() : "";
  const mix_track_name =
    rawTrack.length > 0 ? rawTrack : buildDefaultMixTrackName(listenerIdentity ?? "");
  const sample_rate_hz =
    typeof obj.sample_rate_hz === "number" &&
    Number.isFinite(obj.sample_rate_hz) &&
    obj.sample_rate_hz > 0
      ? Math.floor(obj.sample_rate_hz)
      : DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ;
  const channels =
    typeof obj.channels === "number" && Number.isFinite(obj.channels) && obj.channels > 0
      ? Math.floor(obj.channels)
      : DEFAULT_AUDIO_MIX_CHANNELS;
  return {
    mode,
    reason,
    mixer_identity,
    mix_track_name,
    sample_rate_hz,
    channels,
  };
}

export function normalizeAudioMixPreferences(
  raw: unknown,
  fallbackChannelId = "",
): AudioMixPreferences {
  const obj = raw && typeof raw === "object" && !Array.isArray(raw)
    ? (raw as Record<string, unknown>)
    : {};
  const listener_identity =
    typeof obj.listener_identity === "string" ? obj.listener_identity.trim() : "";
  const rawMixer = typeof obj.mixer_identity === "string" ? obj.mixer_identity.trim() : "";
  const mixer_identity = rawMixer.length > 0 ? rawMixer : DEFAULT_AUDIO_MIXER_IDENTITY;
  const rawTrack = typeof obj.mix_track_name === "string" ? obj.mix_track_name.trim() : "";
  const mix_track_name =
    rawTrack.length > 0 ? rawTrack : buildDefaultMixTrackName(listener_identity);
  const speakers: Record<string, SpeakerMixPreference> = {};
  if (obj.speakers && typeof obj.speakers === "object" && !Array.isArray(obj.speakers)) {
    for (const [key, val] of Object.entries(obj.speakers as Record<string, unknown>)) {
      if (!isValidAudioMixSpeakerKey(key, mixer_identity)) continue;
      if (!val || typeof val !== "object" || Array.isArray(val)) continue;
      const entry = val as Record<string, unknown>;
      speakers[key] = {
        volume: clampAudioMixVolume(typeof entry.volume === "number" ? entry.volume : 1.0),
        muted: entry.muted === true,
        split: entry.split === true,
      };
    }
  }
  const revision =
    typeof obj.revision === "number" && Number.isFinite(obj.revision) && obj.revision >= 0
      ? Math.floor(obj.revision)
      : 0;
  const applied_revision =
    typeof obj.applied_revision === "number" &&
    Number.isFinite(obj.applied_revision) &&
    obj.applied_revision >= 0
      ? Math.floor(obj.applied_revision)
      : 0;
  const out: AudioMixPreferences = {
    channel_id:
      typeof obj.channel_id === "string" && obj.channel_id.trim().length > 0
        ? obj.channel_id.trim()
        : fallbackChannelId,
    room_name: typeof obj.room_name === "string" ? obj.room_name.trim() : "",
    listener_identity,
    mode: normalizeDownlinkAudioMode(obj.mode),
    reason: normalizeAudioMixFallbackReason(obj.reason),
    mixer_identity,
    mix_track_name,
    sample_rate_hz:
      typeof obj.sample_rate_hz === "number" &&
      Number.isFinite(obj.sample_rate_hz) &&
      obj.sample_rate_hz > 0
        ? Math.floor(obj.sample_rate_hz)
        : DEFAULT_AUDIO_MIX_SAMPLE_RATE_HZ,
    channels:
      typeof obj.channels === "number" && Number.isFinite(obj.channels) && obj.channels > 0
        ? Math.floor(obj.channels)
        : DEFAULT_AUDIO_MIX_CHANNELS,
    speakers,
    revision,
    applied_revision,
    sync_state: normalizeAudioMixSyncState(obj.sync_state),
  };
  if (typeof obj.preferred_mode === "string" && obj.preferred_mode.trim().length > 0) {
    out.preferred_mode = normalizeDownlinkAudioMode(obj.preferred_mode);
  }
  if (typeof obj.updated_at === "string" && obj.updated_at.trim().length > 0) {
    out.updated_at = obj.updated_at;
  }
  return out;
}

export function isAudioMixEndpointUnavailableError(err: unknown): boolean {
  if (!(err instanceof MumboAPIError)) return false;
  if (err.status === 404 || err.status === 501) return true;
  const code = err.code.trim().toLowerCase();
  return code === "not_found" || code === "not_implemented" || code === "mixer_disabled";
}

export function isAudioMixE2EEForbiddenError(err: unknown): boolean {
  if (!(err instanceof MumboAPIError)) return false;
  if (err.status !== 409) return false;
  const code = err.code.trim().toLowerCase();
  return code === "e2ee_mix_forbidden" || code === "e2ee_room_forbidden";
}

export interface ServerInfo {
  name: string;
  version: string;
  protocol_version: string;
  livekit_url?: string;
  root_channel_id: string;
  channel_count: number;
  mcp_endpoint?: string;
  server_loopback_enabled?: boolean;
  /** Optional for older servers (`undefined` preserved vs explicit mode). */
  auth_mode?: string;
  /** Optional for older servers (`undefined` preserved vs explicit `false`). */
  allow_local_accounts?: boolean;
  /** Optional for older servers (`undefined` preserved vs explicit `false`). */
  guest_direct_messages?: boolean;
  /** Optional for older servers (`undefined` preserved vs explicit `false`). */
  admin_api_available?: boolean;
  retention_policy?: RetentionPolicyInfo;
  /** Optional for older servers (`undefined` preserved vs explicit capability flags). */
  capabilities?: ServerCapabilities;
}

export type AuthIdentityProvider = "guest" | "passphrase" | "invite" | "local" | "oidc" | "passkey";

export interface AuthExternalIdentity {
  provider: string;
  subject: string;
  issuer?: string;
  verified_at?: string;
}

export interface AuthUser {
  user_id: string;
  display_name: string;
  username?: string;
  provider: AuthIdentityProvider | string;
  external_identities?: AuthExternalIdentity[];
  created_at: string;
  updated_at: string;
  last_seen_at: string;
}

export type AccountAuthMode = "local_login" | "local_register" | "invite" | "passphrase";

export type AuthSessionRequestMode =
  | "guest"
  | "passphrase"
  | "invite"
  | "local_register"
  | "local_login"
  | "oidc"
  | "passkey";

export interface AuthSessionRequest {
  mode?: AuthSessionRequestMode | string;
  display_name?: string;
  passphrase?: string;
  invite_code?: string;
  username?: string;
  password?: string;
}

export interface AuthSessionResponse {
  user: AuthUser;
  access_token: string;
  access_expires_at: string;
  refresh_token: string;
  refresh_expires_at: string;
  family_id: string;
  auth_method: string;
}

export interface AuthRefreshRequest {
  refresh_token: string;
}

export interface AuthLogoutRequest {
  refresh_token?: string;
}

export interface AuthMeResponse {
  user: AuthUser;
  family_id: string;
  access_expires_at: string;
  auth_method: string;
}

export const AUTH_MIN_USERNAME_LENGTH = 3;
export const AUTH_MAX_USERNAME_LENGTH = 64;
export const AUTH_MIN_PASSWORD_LENGTH = 8;
export const AUTH_MAX_PASSWORD_LENGTH = 128;

export const DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE =
  "Direct messages require a signed-in account.";
export const DIRECT_MESSAGE_SIGN_IN_REQUIRED_REASON = "Sign in required";

export function normalizeAuthMode(
  serverInfo?: Pick<ServerInfo, "auth_mode"> | null,
): string | null {
  const raw = typeof serverInfo?.auth_mode === "string" ? serverInfo.auth_mode.trim().toLowerCase() : "";
  return raw.length > 0 ? raw : null;
}

export function normalizeAuthUsername(raw: string): string {
  return raw.trim().toLowerCase();
}

/**
 * Client-side username validation matching `server/internal/auth/service.go`.
 */
export function validateAuthUsername(raw: string): string | null {
  const normalized = normalizeAuthUsername(raw);
  if (normalized.length < AUTH_MIN_USERNAME_LENGTH) {
    return "Username must be at least 3 characters.";
  }
  if (normalized.length > AUTH_MAX_USERNAME_LENGTH) {
    return "Username must be 64 characters or fewer.";
  }
  if (!/^[a-z0-9_.-]+$/.test(normalized)) {
    return "Username may only contain letters, numbers, '_', '-', and '.'.";
  }
  return null;
}

/**
 * Client-side password validation matching `server/internal/auth/service.go`.
 */
export function validateAuthRegistrationPassword(raw: string): string | null {
  if (raw.length < AUTH_MIN_PASSWORD_LENGTH) {
    return "Password must be at least 8 characters.";
  }
  if (raw.length > AUTH_MAX_PASSWORD_LENGTH) {
    return "Password must be 128 characters or fewer.";
  }
  return null;
}

export function isDirectMessageAccountRequiredError(err: unknown): boolean {
  return err instanceof MumboAPIError && err.status === 403 && err.code === "account_required";
}

/**
 * Maps auth API errors to static, secret-free user-facing copy.
 * Never echoes passwords, passphrases, invite codes, tokens, or raw server internals.
 */
export function mapAccountAuthErrorMessage(err: unknown): string {
  if (!(err instanceof MumboAPIError)) {
    return "Unable to reach the server. Please check your connection and try again.";
  }
  const code = err.code.trim().toLowerCase();
  switch (code) {
    case "invalid_credentials":
      return "Invalid username or password.";
    case "username_taken":
      return "That username is already taken.";
    case "invalid_invite":
      return "The invite code is invalid.";
    case "invite_required":
      return "An invite code is required for this server.";
    case "invite_expired":
      return "This invite code has expired.";
    case "invite_revoked":
      return "This invite code has been revoked.";
    case "invite_exhausted":
      return "This invite code has reached its usage limit.";
    case "local_accounts_disabled":
      return "Local accounts are disabled on this server.";
    case "passphrase_required":
      return "A server passphrase is required.";
    case "invalid_passphrase":
      return "The server passphrase is incorrect.";
    case "invalid_request":
    case "invalid_input":
      return "Please check your details and try again.";
    case "refresh_token_reused":
    case "session_revoked":
      return "Your session was revoked. Please sign in again.";
    case "refresh_token_expired":
    case "invalid_refresh_token":
    case "unauthorized":
      return "Your session has expired. Please sign in again.";
    case "rate_limited":
      return "Too many attempts. Please wait and try again.";
    case "auth_unavailable":
      return "Account sign-in is unavailable on this server.";
    case "federation_not_implemented":
      return "External sign-in is not available on this server.";
    default:
      if (err.status === 429) {
        return "Too many attempts. Please wait and try again.";
      }
      if (err.status === 401) {
        return "Authentication failed. Please check your credentials and try again.";
      }
      if (err.status === 403) {
        return "Access denied by server policy.";
      }
      return "Unable to complete sign-in. Please try again.";
  }
}

export type E2EEMode = "none" | "sframe_shared_key" | "sframe_ratchet";

export type ChannelAudioProfile = "voice" | "low_bandwidth" | "music_hifi";

export type NoiseCancellationMode = "none" | "webrtc_ns" | "plugin_optional";

export interface AudioProfilePreset {
  profile: ChannelAudioProfile;
  max_bitrate_bps: number;
  stereo: boolean;
  dtx: boolean;
  red: boolean;
  in_band_fec: boolean;
  sample_rate_hz: 48000;
  recommended_aec: boolean;
  recommended_ns: boolean;
  recommended_agc: boolean;
  noise_cancellation_mode: NoiseCancellationMode;
}

/** Mirrors `EffectivePermissions` in `protocol/openapi.yaml` 1:1. */
export interface EffectivePermissions {
  traverse: boolean;
  enter: boolean;
  speak: boolean;
  text_message: boolean;
  screen_share: boolean;
  screen_share_audio: boolean;
  camera: boolean;
  write_acl: boolean;
  /** Optional for older servers; defaults to `false` when omitted. */
  move?: boolean;
  /** Optional for older servers; may delete other users' channel messages (never DMs). */
  manage_messages?: boolean;
  /** Optional for older servers; may create invite links for the channel. */
  create_invite?: boolean;
}

/** Normalizes server permissions so missing `move` strictly defaults to `false`. */
export function hasEffectiveMovePermission(
  permissions: Partial<EffectivePermissions> | null | undefined,
): boolean {
  return permissions?.move === true;
}

/** Mirrors `MoveChannelParticipantRequest` in `protocol/openapi.yaml` 1:1. */
export interface MoveChannelParticipantRequest {
  target_channel_id: string;
  reason?: string;
  password?: string;
}

/** Mirrors `AdminMoveRequest` in `protocol/openapi.yaml` 1:1. */
export interface AdminMoveRequest {
  target_channel_id: string;
  reason?: string;
}

/** Mirrors `AdminModerationResponse` for `action=move` in `protocol/openapi.yaml` 1:1. */
export interface MoveChannelParticipantResponse {
  room_name: string;
  identity: string;
  action: "kick" | "mute" | "deafen" | "move";
  reason?: string;
  ok: boolean;
  target_channel_id?: string;
  destination_room?: string;
  move_mode?: "sfu_move" | "rpc_switch";
  request_id?: string;
}

export interface Channel {
  id: string;
  parent_id: string | null;
  name: string;
  description: string;
  position: number;
  max_users: number;
  audio_profile?: ChannelAudioProfile;
  allow_screen_share?: boolean;
  allow_video?: boolean;
  room_name: string;
  voice_node_id?: string;
  voice_node_region?: string;
  stream_node_id?: string;
  stream_node_region?: string;
  stream_split?: boolean;
  e2ee_enabled?: boolean;
  e2ee_mode?: E2EEMode;
  created_at: string;
  my_permissions?: EffectivePermissions;
  unread_count?: number;
  last_read_message_id?: string;
}

/** Mirrors `ReadCursor` in `protocol/openapi.yaml` 1:1. */
export interface ReadCursor {
  identity: string;
  channel_id: string;
  last_read_message_id: string;
  last_read_seq?: number;
  unread_count: number;
  updated_at: string;
  display_name?: string;
  has_avatar?: boolean;
  avatar_etag?: string;
}

/** Mirrors `ChannelReadCursorsResponse` in `protocol/openapi.yaml` 1:1. */
export interface ChannelReadCursorsResponse {
  channel_id: string;
  read_cursors: ReadCursor[];
  total_readers: number;
}

/** Mirrors `DirectReadCursor` in `protocol/openapi.yaml` 1:1. */
export interface DirectReadCursor {
  identity: string;
  peer_identity: string;
  last_read_message_id: string;
  last_read_seq?: number;
  unread_count: number;
  updated_at?: string;
}

/**
 * Mirrors `PeerReadReceipt` in `protocol/openapi.yaml` 1:1.
 * Intentionally omits `unread_count` to preserve DM privacy isolation.
 */
export interface PeerReadReceipt {
  identity: string;
  last_read_message_id: string;
  last_read_seq?: number;
  updated_at?: string;
  display_name?: string;
  has_avatar?: boolean;
  avatar_etag?: string;
}

/** Mirrors `DirectReadCursorResponse` in `protocol/openapi.yaml` 1:1. */
export interface DirectReadCursorResponse {
  peer_identity: string;
  self_cursor: DirectReadCursor;
  peer_cursor?: PeerReadReceipt;
}

/** Mirrors `SetReadCursorRequest` in `protocol/openapi.yaml` 1:1. */
export interface SetReadCursorRequest {
  identity?: string;
  last_read_message_id: string;
}

/** Mirrors `MessageListResponse` in `protocol/openapi.yaml` 1:1. */
export interface MessageListResponse {
  messages: ChannelMessageDTO[];
  next_cursor?: string;
  has_more: boolean;
  read_cursor?: ReadCursor;
  read_cursors?: ReadCursor[];
}

/** Mirrors `DirectConversation` in `protocol/openapi.yaml` 1:1. */
export interface DirectConversation {
  peer_identity: string;
  peer_display_name?: string;
  peer_has_avatar?: boolean;
  peer_avatar_etag?: string;
  last_message_id: string;
  last_message_seq: number;
  last_message_preview: string;
  last_message_sender_identity: string;
  last_message_at: string;
  unread_count: number;
}

/** Mirrors `DirectConversationListResponse` in `protocol/openapi.yaml` 1:1. */
export interface DirectConversationListResponse {
  conversations: DirectConversation[];
}

/** Mirrors `DirectMessageListResponse` in `protocol/openapi.yaml` 1:1. */
export interface DirectMessageListResponse {
  messages: ChannelMessageDTO[];
  next_cursor?: string;
  has_more: boolean;
  self_cursor?: DirectReadCursor;
  peer_cursor?: PeerReadReceipt;
}

/**
 * Mirrors `ReadCursorUpdatedPayload` in `protocol/openapi.yaml` 1:1.
 * Intentionally omits `unread_count`.
 */
export interface ReadCursorUpdatedPayload {
  scope: "channel" | "direct";
  identity: string;
  channel_id?: string;
  peer_identity?: string;
  last_read_message_id: string;
  last_read_seq?: number;
  updated_at: string;
  display_name?: string;
  has_avatar?: boolean;
  avatar_etag?: string;
}

/** Mirrors `SetTypingRequest` in `protocol/openapi.yaml` 1:1. */
export interface SetTypingRequest {
  is_typing?: boolean;
}

/** Mirrors `TypingStatusResponse` in `protocol/openapi.yaml` 1:1. */
export interface TypingStatusResponse {
  scope: "channel" | "direct";
  channel_id?: string;
  peer_identity?: string;
  identity: string;
  is_typing: boolean;
  expires_at?: string;
}

/** Mirrors `TypingUpdatedPayload` in `protocol/openapi.yaml` 1:1. */
export interface TypingUpdatedPayload {
  scope: "channel" | "direct";
  identity: string;
  channel_id?: string;
  peer_identity?: string;
  is_typing: boolean;
  expires_at?: string;
  updated_at: string;
  display_name?: string;
  has_avatar?: boolean;
  avatar_etag?: string;
}

/** Mirrors `TypingUpdatedEvent` in `protocol/openapi.yaml` 1:1. */
export interface TypingUpdatedEvent {
  id: 0;
  timestamp: string;
  type: "typing_updated";
  channel_id?: string;
  room_name?: string;
  identity?: string;
  typing: TypingUpdatedPayload;
}

/** Mirrors `ReadCursorUpdatedEvent` in `protocol/openapi.yaml` 1:1. */
export interface ReadCursorUpdatedEvent {
  id: number;
  timestamp: string;
  type: "read_cursor_updated";
  channel_id?: string;
  room_name?: string;
  identity?: string;
  read_cursor: ReadCursorUpdatedPayload;
}

export interface ChannelsResponse {
  channels: Channel[];
}

export interface CreateChannelRequest {
  parent_id: string;
  name: string;
  description?: string;
  position?: number;
  max_users?: number;
  audio_profile?: ChannelAudioProfile;
  allow_screen_share?: boolean;
  allow_video?: boolean;
  e2ee_enabled?: boolean;
  e2ee_mode?: E2EEMode;
  voice_node_id?: string;
  stream_node_id?: string;
}

export interface JoinTokenRequest {
  identity: string;
  display_name?: string;
  metadata?: string;
  /** Explicit ADR-0009 downlink audio preference (`"mixed"` or `"direct"`). */
  preferred_audio_mix_mode?: DownlinkAudioMode;
}

export interface RefreshJoinTokenRequest {
  identity: string;
  display_name?: string;
  metadata?: string;
  password?: string;
  attributes?: Record<string, string>;
  /** Previously issued join JWT bound to the same identity and channel room (never logged). */
  previous_token?: string;
  /** Explicit ADR-0009 downlink audio preference (`"mixed"` or `"direct"`). */
  preferred_audio_mix_mode?: DownlinkAudioMode;
}

export interface JoinTokenServerTiming {
  acl_ms?: number;
  conflict_ms?: number;
  mint_ms?: number;
}

const SERVER_TIMING_DURATION_RE = /^\d+(?:\.\d+)?$/;

/**
 * Parses the privacy-safe `Server-Timing` header emitted by `POST /api/v1/channels/{id}/token`
 * into numeric millisecond fields only. Unknown metrics, descriptions, negative numbers,
 * non-finite values, and raw header text are strictly ignored.
 */
export function parseServerTimingHeader(
  headerValue: string | null | undefined,
): JoinTokenServerTiming | undefined {
  if (typeof headerValue !== "string" || headerValue.trim().length === 0) {
    return undefined;
  }
  const result: JoinTokenServerTiming = {};
  let found = false;
  for (const rawEntry of headerValue.split(",")) {
    const parts = rawEntry.split(";");
    const name = parts[0]?.trim().toLowerCase();
    if (name !== "acl" && name !== "conflict" && name !== "mint") {
      continue;
    }
    let dur: number | undefined;
    for (let i = 1; i < parts.length; i += 1) {
      const param = parts[i].trim();
      const eq = param.indexOf("=");
      if (eq <= 0) continue;
      const key = param.slice(0, eq).trim().toLowerCase();
      if (key !== "dur") continue;
      const rawVal = param.slice(eq + 1).trim();
      if (!SERVER_TIMING_DURATION_RE.test(rawVal)) continue;
      const parsed = Number(rawVal);
      if (Number.isFinite(parsed) && parsed >= 0) {
        dur = parsed;
        break;
      }
    }
    if (dur === undefined) continue;
    if (name === "acl") result.acl_ms = dur;
    else if (name === "conflict") result.conflict_ms = dur;
    else if (name === "mint") result.mint_ms = dur;
    found = true;
  }
  return found ? result : undefined;
}

export interface JoinTokenResponse {
  url: string;
  token: string;
  channel_id: string;
  room_name: string;
  identity: string;
  display_name: string;
  audio_profile?: ChannelAudioProfile;
  audio_preset?: AudioProfilePreset;
  audio_mix?: TokenAudioMixConfig;
  e2ee_enabled?: boolean;
  e2ee_mode?: E2EEMode;
  voice_node_id?: string;
  voice_node_region?: string;
  stream_node_id?: string;
  stream_node_region?: string;
  stream_split?: boolean;
  live_room_name?: string;
  expires_at: string;
  token_ttl_seconds?: number;
  server_time?: string;
  server_timing?: JoinTokenServerTiming;
}

export interface PresenceParticipant {
  identity: string;
  display_name: string;
  channel_id: string;
  room_name: string;
  is_muted: boolean;
  metadata?: string;
  attributes?: Record<string, string>;
  avatar_url?: string;
  hidden?: boolean;
  agent?: boolean;
  recorder?: boolean;
  joined_at: string;
}

export interface PresenceResponse {
  participants: PresenceParticipant[];
}

export interface APIErrorEnvelope {
  error: {
    code: string;
    message: string;
  };
}

export interface ChannelNode {
  channel: Channel;
  children: ChannelNode[];
}

export interface FlatChannelRow {
  channel: Channel;
  depth: number;
}

export class MumboAPIError extends Error {
  readonly status: number;
  readonly code: string;
  readonly retryAfterSeconds?: number;

  constructor(status: number, code: string, message: string, retryAfterSeconds?: number) {
    super(message);
    this.name = "MumboAPIError";
    this.status = status;
    this.code = code;
    if (typeof retryAfterSeconds === "number" && Number.isFinite(retryAfterSeconds)) {
      this.retryAfterSeconds = retryAfterSeconds;
    }
  }
}

/**
 * Builds a deterministic hierarchical channel tree sorted by `(position, lower(name), id)`.
 * Channels whose `parent_id` is null or missing from `channels` become top-level roots.
 * Cyclic parent graphs (including self-parenting) are not dropped: after building normal
 * roots, remaining unplaced cycle members are deterministically promoted as fallback roots
 * in `(position, lower(name), id)` order without duplicating channel IDs.
 */
export function buildChannelTree(channels: Channel[]): ChannelNode[] {
  const byParent = new Map<string | null, Channel[]>();
  const knownIds = new Set(channels.map((ch) => ch.id));

  for (const ch of channels) {
    const parentKey = ch.parent_id !== null && knownIds.has(ch.parent_id) ? ch.parent_id : null;
    const bucket = byParent.get(parentKey) ?? [];
    bucket.push(ch);
    byParent.set(parentKey, bucket);
  }

  const compare = (a: Channel, b: Channel): number => {
    if (a.position !== b.position) {
      return a.position - b.position;
    }
    const aName = a.name.toLowerCase();
    const bName = b.name.toLowerCase();
    if (aName !== bName) {
      return aName < bName ? -1 : 1;
    }
    if (a.id !== b.id) {
      return a.id < b.id ? -1 : 1;
    }
    return 0;
  };

  const placed = new Set<string>();
  const buildSubtree = (channel: Channel): ChannelNode | null => {
    if (placed.has(channel.id)) {
      return null;
    }
    placed.add(channel.id);
    return {
      channel,
      children: build(channel.id),
    };
  };
  const build = (parentId: string | null): ChannelNode[] => {
    const children = (byParent.get(parentId) ?? []).slice().sort(compare);
    const nodes: ChannelNode[] = [];
    for (const channel of children) {
      const node = buildSubtree(channel);
      if (node !== null) {
        nodes.push(node);
      }
    }
    return nodes;
  };

  const roots = build(null);
  const remaining = channels.filter((ch) => !placed.has(ch.id)).sort(compare);
  for (const channel of remaining) {
    const node = buildSubtree(channel);
    if (node !== null) {
      roots.push(node);
    }
  }
  return roots;
}

export function filterChannelTree(
  nodes: ChannelNode[],
  query: string,
  participantTermsByChannel: Readonly<Record<string, readonly string[]>> = {},
): ChannelNode[] {
  const trimmed = query.trim();
  if (trimmed.length === 0) {
    return nodes;
  }
  const needle = trimmed.toLowerCase();

  const filterNode = (node: ChannelNode): ChannelNode | null => {
    const filteredChildren: ChannelNode[] = [];
    for (const child of node.children) {
      const kept = filterNode(child);
      if (kept !== null) {
        filteredChildren.push(kept);
      }
    }

    const channelMatches =
      node.channel.name.toLowerCase().includes(needle) ||
      node.channel.description.toLowerCase().includes(needle);
    const participantTerms = participantTermsByChannel[node.channel.id] ?? [];
    const participantMatches = participantTerms.some((term) => term.toLowerCase().includes(needle));

    if (channelMatches || participantMatches || filteredChildren.length > 0) {
      return {
        channel: node.channel,
        children: filteredChildren,
      };
    }
    return null;
  };

  const result: ChannelNode[] = [];
  for (const node of nodes) {
    const kept = filterNode(node);
    if (kept !== null) {
      result.push(kept);
    }
  }
  return result;
}

export function flattenChannelTree(nodes: ChannelNode[], startDepth = 0): FlatChannelRow[] {
  const rows: FlatChannelRow[] = [];
  const visit = (list: ChannelNode[], depth: number): void => {
    for (const node of list) {
      rows.push({ channel: node.channel, depth });
      if (node.children.length > 0) {
        visit(node.children, depth + 1);
      }
    }
  };
  visit(nodes, startDepth);
  return rows;
}

function decodeJwtSubjectClaim(token: string): string | null {
  try {
    const parts = token.split(".");
    if (parts.length !== 3 || !parts[1]) return null;
    const base64 = parts[1].replace(/-/g, "+").replace(/_/g, "/");
    const padded = base64 + "=".repeat((4 - (base64.length % 4)) % 4);
    if (typeof atob !== "function") return null;
    const json = atob(padded);
    const parsed = JSON.parse(json) as { sub?: unknown };
    return typeof parsed.sub === "string" && parsed.sub.trim().length > 0
      ? parsed.sub.trim()
      : null;
  } catch {
    return null;
  }
}

export function isStreamNotSplitError(err: unknown): boolean {
  return err instanceof MumboAPIError && err.status === 409 && err.code === "stream_not_split";
}

/**
 * Extracts a normalized `scheme//host[:port]` origin for LiveKit / media URL comparison.
 * Strips path, query string, fragment, and userinfo. Returns `null` on invalid URLs.
 */
export function extractMediaOrigin(rawUrl: string | null | undefined): string | null {
  if (typeof rawUrl !== "string") return null;
  const trimmed = rawUrl.trim();
  if (!trimmed) return null;
  try {
    const parsed = new URL(trimmed);
    const protocol = parsed.protocol.toLowerCase();
    if (protocol !== "ws:" && protocol !== "wss:" && protocol !== "http:" && protocol !== "https:") {
      return null;
    }
    if (!parsed.hostname) return null;
    const host = parsed.hostname.toLowerCase();
    const isDefaultPort =
      !parsed.port ||
      ((protocol === "ws:" || protocol === "http:") && parsed.port === "80") ||
      ((protocol === "wss:" || protocol === "https:") && parsed.port === "443");
    const portSuffix = isDefaultPort ? "" : `:${parsed.port}`;
    return `${protocol}//${host}${portSuffix}`;
  } catch {
    return null;
  }
}

/**
 * Strips userinfo, query parameters, and fragments from a URL before displaying or logging.
 */
export function redactMediaUrl(rawUrl: string): string {
  try {
    const parsed = new URL(rawUrl);
    const protocol = parsed.protocol.toLowerCase();
    if (!parsed.hostname) return "[REDACTED_URL]";
    const portSuffix = parsed.port ? `:${parsed.port}` : "";
    const path = parsed.pathname && parsed.pathname !== "/" ? parsed.pathname : "";
    return `${protocol}//${parsed.hostname}${portSuffix}${path}`;
  } catch {
    return "[REDACTED_URL]";
  }
}

/**
 * Sanitizes transport / API error text so raw JWTs, Bearer tokens, and URL query strings
 * never appear in UI banners, toasts, or logs.
 */
export function redactMediaErrorMessage(
  raw: string,
  secrets: readonly (string | null | undefined)[] = [],
): string {
  let sanitized = raw.replace(/(?:wss?|https?):\/\/[^\s"'<>)]+/gi, (match) => {
    const trailing = match.match(/[.,;!?]+$/)?.[0] ?? "";
    const core = trailing ? match.slice(0, -trailing.length) : match;
    return `${redactMediaUrl(core)}${trailing}`;
  });
  sanitized = redactSecretsFromError(sanitized, secrets);
  return sanitized;
}

export class MumboAPIClient {
  private readonly baseUrl: string;
  private readonly fetchImpl: typeof fetch;

  constructor(baseUrl: string, fetchImpl: typeof fetch = fetch) {
    this.baseUrl = baseUrl.replace(/\/+$/, "");
    this.fetchImpl = fetchImpl;
  }

  async healthz(
    options?: Pick<RequestInit, "cache" | "credentials" | "headers" | "signal">,
  ): Promise<HealthResponse> {
    return this.request<HealthResponse>("GET", "/healthz", undefined, options);
  }

  async probeHealthz(signal?: AbortSignal): Promise<HealthResponse> {
    return this.healthz({
      cache: "no-store",
      credentials: "omit",
      headers: { "Cache-Control": "no-store" },
      ...(signal !== undefined ? { signal } : {}),
    });
  }

  async getPublicStatus(signal?: AbortSignal): Promise<PublicStatusResponse> {
    const requestOptions: Pick<RequestInit, "cache" | "credentials" | "headers" | "signal"> = {
      cache: "no-store",
      credentials: "omit",
      headers: { "Cache-Control": "no-store" },
      ...(signal !== undefined ? { signal } : {}),
    };
    try {
      return await this.request<PublicStatusResponse>(
        "GET",
        "/api/v1/status",
        undefined,
        requestOptions,
      );
    } catch (err) {
      if (err instanceof MumboAPIError && err.status === 404) {
        const health = await this.healthz(requestOptions);
        return {
          status: health.status,
          version: "",
          channel_count: 0,
          allow_anonymous: true,
          server_time: "",
        };
      }
      throw err;
    }
  }

  async getServerInfo(): Promise<ServerInfo> {
    const raw = await this.request<ServerInfo>("GET", "/api/v1/server");
    const capabilities = normalizeServerCapabilities(raw.capabilities);
    if (capabilities !== undefined) {
      return { ...raw, capabilities };
    }
    return raw;
  }

  async listChannels(bearerToken?: string): Promise<Channel[]> {
    const trimmedToken = bearerToken?.trim() ?? "";
    if (!trimmedToken) {
      const res = await this.request<ChannelsResponse>("GET", "/api/v1/channels");
      return res.channels;
    }
    const res = await this.fetchImpl(`${this.baseUrl}/api/v1/channels`, {
      method: "GET",
      headers: {
        Accept: "application/json",
        Authorization: `Bearer ${trimmedToken}`,
      },
      cache: "no-store",
    });
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    const parsed = (await res.json()) as ChannelsResponse;
    return parsed.channels;
  }

  async listChannelMessages(
    channelId: string,
    options: { before?: string; limit?: number; token?: string } = {},
  ): Promise<MessageListResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const params = new URLSearchParams();
    if (options.before && options.before.trim().length > 0) {
      params.set("before", options.before.trim());
    }
    if (typeof options.limit === "number" && Number.isFinite(options.limit)) {
      const clamped = Math.max(1, Math.min(100, Math.floor(options.limit)));
      params.set("limit", String(clamped));
    }
    const qs = params.toString();
    const trimmedToken = options.token?.trim() ?? "";
    const headers: Record<string, string> = { Accept: "application/json" };
    if (trimmedToken.length > 0) {
      headers.Authorization = `Bearer ${trimmedToken}`;
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/messages${qs ? `?${qs}` : ""}`,
      {
        method: "GET",
        headers,
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, trimmedToken ? [trimmedToken] : []);
    }
    const raw = (await res.json()) as Partial<MessageListResponse>;
    return {
      messages: Array.isArray(raw.messages) ? raw.messages : [],
      ...(typeof raw.next_cursor === "string" && raw.next_cursor.length > 0
        ? { next_cursor: raw.next_cursor }
        : {}),
      has_more: Boolean(raw.has_more),
      ...(raw.read_cursor ? { read_cursor: raw.read_cursor } : {}),
      ...(Array.isArray(raw.read_cursors) ? { read_cursors: raw.read_cursors } : {}),
    };
  }

  async getChannelReadCursor(channelId: string, token: string): Promise<ReadCursor> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/read-cursor`,
      {
        method: "GET",
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as ReadCursor;
  }

  async putChannelReadCursor(
    channelId: string,
    body: SetReadCursorRequest,
    token: string,
  ): Promise<ReadCursor> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const trimmedMsgId = body.last_read_message_id.trim();
    if (!trimmedMsgId) {
      throw new MumboAPIError(400, "invalid_request", "last_read_message_id is required.");
    }
    const payload: SetReadCursorRequest = { last_read_message_id: trimmedMsgId };
    if (body.identity && body.identity.trim().length > 0) {
      payload.identity = body.identity.trim();
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/read-cursor`,
      {
        method: "PUT",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as ReadCursor;
  }

  async getChannelReadCursors(
    channelId: string,
    token: string,
  ): Promise<ChannelReadCursorsResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/read-cursors`,
      {
        method: "GET",
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    const raw = (await res.json()) as Partial<ChannelReadCursorsResponse>;
    const read_cursors = Array.isArray(raw.read_cursors) ? raw.read_cursors : [];
    return {
      channel_id: typeof raw.channel_id === "string" ? raw.channel_id : trimmedChannelId,
      read_cursors,
      total_readers:
        typeof raw.total_readers === "number" && Number.isFinite(raw.total_readers)
          ? Math.max(0, Math.floor(raw.total_readers))
          : read_cursors.length,
    };
  }

  private sanitizePeerReadReceipt(raw: unknown): PeerReadReceipt | undefined {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) return undefined;
    const obj = raw as Record<string, unknown>;
    const identity = typeof obj.identity === "string" ? obj.identity.trim() : "";
    const last_read_message_id =
      typeof obj.last_read_message_id === "string" ? obj.last_read_message_id.trim() : "";
    if (!identity || !last_read_message_id) return undefined;
    const receipt: PeerReadReceipt = {
      identity,
      last_read_message_id,
    };
    if (
      typeof obj.last_read_seq === "number" &&
      Number.isFinite(obj.last_read_seq) &&
      obj.last_read_seq >= 0
    ) {
      receipt.last_read_seq = Math.floor(obj.last_read_seq);
    }
    if (typeof obj.updated_at === "string" && obj.updated_at.length > 0) {
      receipt.updated_at = obj.updated_at;
    }
    if (typeof obj.display_name === "string") {
      const trimmedName = obj.display_name.trim();
      if (trimmedName.length > 0) {
        receipt.display_name = trimmedName;
      }
    }
    if (typeof obj.has_avatar === "boolean") {
      receipt.has_avatar = obj.has_avatar;
    }
    if (receipt.has_avatar !== false && typeof obj.avatar_etag === "string") {
      const trimmedEtag = obj.avatar_etag.trim();
      if (trimmedEtag.length > 0) {
        receipt.avatar_etag = trimmedEtag;
      }
    }
    return receipt;
  }

  /**
   * Fetches a user's avatar image via `GET /api/v1/users/{id}/avatar` with ETag
   * revalidation and optional header-only `Authorization: Bearer <token>`.
   * Never puts tokens in query strings or logs credentials.
   */
  async getUserAvatar(
    userId: string,
    options: { token?: string; ifNoneMatch?: string | null; signal?: AbortSignal } = {},
  ): Promise<
    | { status: "ok"; blob: Blob; mimeType: string; eTag: string | null }
    | { status: "not_modified"; eTag: string | null }
    | { status: "not_found" }
  > {
    const trimmedUserId = userId.trim();
    if (!trimmedUserId) {
      throw new MumboAPIError(400, "invalid_identity", "User identity is required.");
    }
    const trimmedToken = options.token?.trim() ?? "";
    const headers: Record<string, string> = {};
    if (trimmedToken.length > 0) {
      headers.Authorization = `Bearer ${trimmedToken}`;
    }
    if (options.ifNoneMatch && options.ifNoneMatch.trim().length > 0) {
      headers["If-None-Match"] = options.ifNoneMatch.trim();
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/users/${encodeURIComponent(trimmedUserId)}/avatar`,
      {
        method: "GET",
        headers,
        cache: "no-store",
        signal: options.signal,
      },
    );
    if (res.status === 304) {
      return {
        status: "not_modified",
        eTag: res.headers.get("etag") ?? options.ifNoneMatch ?? null,
      };
    }
    if (res.status === 404) {
      return { status: "not_found" };
    }
    if (!res.ok) {
      throw await this.parseAPIError(res, trimmedToken ? [trimmedToken] : []);
    }
    const data = await res.arrayBuffer();
    const mimeType =
      normalizeMimeType(res.headers.get("content-type") ?? "") || "image/png";
    const blob = new Blob([data], { type: mimeType });
    return {
      status: "ok",
      blob,
      mimeType,
      eTag: res.headers.get("etag"),
    };
  }

  private sanitizeDirectConversation(raw: unknown): DirectConversation | null {
    if (!raw || typeof raw !== "object" || Array.isArray(raw)) return null;
    const obj = raw as Record<string, unknown>;
    const peer_identity = typeof obj.peer_identity === "string" ? obj.peer_identity.trim() : "";
    const last_message_id =
      typeof obj.last_message_id === "string" ? obj.last_message_id.trim() : "";
    const last_message_sender_identity =
      typeof obj.last_message_sender_identity === "string"
        ? obj.last_message_sender_identity.trim()
        : "";
    if (!peer_identity || !last_message_id || !last_message_sender_identity) return null;
    const last_message_seq =
      typeof obj.last_message_seq === "number" &&
      Number.isFinite(obj.last_message_seq) &&
      obj.last_message_seq >= 1
        ? Math.floor(obj.last_message_seq)
        : 1;
    const unread_count =
      typeof obj.unread_count === "number" &&
      Number.isFinite(obj.unread_count) &&
      obj.unread_count >= 0
        ? Math.floor(obj.unread_count)
        : 0;
    const conv: DirectConversation = {
      peer_identity,
      last_message_id,
      last_message_seq,
      last_message_preview:
        typeof obj.last_message_preview === "string" ? obj.last_message_preview : "",
      last_message_sender_identity,
      last_message_at: typeof obj.last_message_at === "string" ? obj.last_message_at : "",
      unread_count,
    };
    if (typeof obj.peer_display_name === "string") {
      const trimmedName = obj.peer_display_name.trim();
      if (trimmedName.length > 0) conv.peer_display_name = trimmedName;
    }
    if (typeof obj.peer_has_avatar === "boolean") {
      conv.peer_has_avatar = obj.peer_has_avatar;
    }
    if (conv.peer_has_avatar !== false && typeof obj.peer_avatar_etag === "string") {
      const trimmedEtag = obj.peer_avatar_etag.trim();
      if (trimmedEtag.length > 0) conv.peer_avatar_etag = trimmedEtag;
    }
    return conv;
  }

  async listDirectConversations(options: {
    token: string;
    limit?: number;
  }): Promise<DirectConversationListResponse> {
    const trimmedToken = options.token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const params = new URLSearchParams();
    if (typeof options.limit === "number" && Number.isFinite(options.limit)) {
      const clamped = Math.max(1, Math.min(100, Math.floor(options.limit)));
      params.set("limit", String(clamped));
    }
    const qs = params.toString();
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages${qs ? `?${qs}` : ""}`,
      {
        method: "GET",
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    const raw = (await res.json()) as Partial<DirectConversationListResponse>;
    const conversations: DirectConversation[] = [];
    if (Array.isArray(raw.conversations)) {
      for (const item of raw.conversations) {
        const sanitized = this.sanitizeDirectConversation(item);
        if (sanitized) conversations.push(sanitized);
      }
    }
    return { conversations };
  }

  async listDirectMessages(
    peerIdentity: string,
    options: { token: string; before?: string; limit?: number },
  ): Promise<DirectMessageListResponse> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) {
      throw new MumboAPIError(400, "invalid_request", "Peer identity is required.");
    }
    const trimmedToken = options.token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const params = new URLSearchParams();
    if (options.before && options.before.trim().length > 0) {
      params.set("before", options.before.trim());
    }
    if (typeof options.limit === "number" && Number.isFinite(options.limit)) {
      const clamped = Math.max(1, Math.min(100, Math.floor(options.limit)));
      params.set("limit", String(clamped));
    }
    const qs = params.toString();
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages/${encodeURIComponent(trimmedPeer)}${qs ? `?${qs}` : ""}`,
      {
        method: "GET",
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    const raw = (await res.json()) as Partial<DirectMessageListResponse>;
    const peer_cursor = this.sanitizePeerReadReceipt(raw.peer_cursor);
    return {
      messages: Array.isArray(raw.messages) ? raw.messages : [],
      ...(typeof raw.next_cursor === "string" && raw.next_cursor.length > 0
        ? { next_cursor: raw.next_cursor }
        : {}),
      has_more: Boolean(raw.has_more),
      ...(raw.self_cursor ? { self_cursor: raw.self_cursor } : {}),
      ...(peer_cursor ? { peer_cursor } : {}),
    };
  }

  async getDirectReadCursor(
    peerIdentity: string,
    token: string,
  ): Promise<DirectReadCursorResponse> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) {
      throw new MumboAPIError(400, "invalid_request", "Peer identity is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages/${encodeURIComponent(trimmedPeer)}/read-cursor`,
      {
        method: "GET",
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    const raw = (await res.json()) as DirectReadCursorResponse;
    const peer_cursor = this.sanitizePeerReadReceipt(raw.peer_cursor);
    return {
      peer_identity: typeof raw.peer_identity === "string" ? raw.peer_identity : trimmedPeer,
      self_cursor: raw.self_cursor,
      ...(peer_cursor ? { peer_cursor } : {}),
    };
  }

  async putDirectReadCursor(
    peerIdentity: string,
    body: SetReadCursorRequest,
    token: string,
  ): Promise<DirectReadCursorResponse> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) {
      throw new MumboAPIError(400, "invalid_request", "Peer identity is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const trimmedMsgId = body.last_read_message_id.trim();
    if (!trimmedMsgId) {
      throw new MumboAPIError(400, "invalid_request", "last_read_message_id is required.");
    }
    const payload: SetReadCursorRequest = { last_read_message_id: trimmedMsgId };
    if (body.identity && body.identity.trim().length > 0) {
      payload.identity = body.identity.trim();
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages/${encodeURIComponent(trimmedPeer)}/read-cursor`,
      {
        method: "PUT",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    const raw = (await res.json()) as DirectReadCursorResponse;
    const peer_cursor = this.sanitizePeerReadReceipt(raw.peer_cursor);
    return {
      peer_identity: typeof raw.peer_identity === "string" ? raw.peer_identity : trimmedPeer,
      self_cursor: raw.self_cursor,
      ...(peer_cursor ? { peer_cursor } : {}),
    };
  }

  /**
   * Broadcasts an ephemeral typing indicator in a channel.
   * Mirrors `POST /api/v1/channels/{id}/typing`.
   */
  async setChannelTyping(
    channelId: string,
    isTyping: boolean,
    bearerToken: string,
  ): Promise<TypingStatusResponse> {
    const trimmedChannel = channelId.trim();
    if (!trimmedChannel) {
      throw new MumboAPIError(400, "invalid_request", "Channel ID is required.");
    }
    const trimmedToken = bearerToken.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const payload: SetTypingRequest = { is_typing: Boolean(isTyping) };
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannel)}/typing`,
      {
        method: "POST",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as TypingStatusResponse;
  }

  /**
   * Sends a strictly private ephemeral typing indicator to a direct-message peer.
   * Mirrors `POST /api/v1/direct-messages/{identity}/typing` with `Cache-Control: no-store`,
   * blank/self validation, and zero logging of peer identity or typing state.
   */
  async setDirectTyping(
    peerIdentity: string,
    isTyping: boolean,
    bearerToken: string,
    selfIdentity?: string,
  ): Promise<TypingStatusResponse> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) {
      throw new MumboAPIError(400, "invalid_identity", "Peer identity is required.");
    }
    const trimmedToken = bearerToken.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const resolvedSelf = (selfIdentity?.trim() || decodeJwtSubjectClaim(trimmedToken) || "");
    if (resolvedSelf && trimmedPeer === resolvedSelf) {
      throw new MumboAPIError(400, "invalid_identity", "Cannot send typing indicator to yourself.");
    }
    const payload: SetTypingRequest = { is_typing: Boolean(isTyping) };
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages/${encodeURIComponent(trimmedPeer)}/typing`,
      {
        method: "POST",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
          "Cache-Control": "no-store",
        },
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken, trimmedPeer]);
    }
    return (await res.json()) as TypingStatusResponse;
  }

  async getChannel(id: string): Promise<Channel> {
    return this.request<Channel>("GET", `/api/v1/channels/${encodeURIComponent(id)}`);
  }

  async createChannel(body: CreateChannelRequest): Promise<Channel> {
    return this.request<Channel>("POST", "/api/v1/channels", body);
  }

  async deleteChannel(id: string): Promise<void> {
    await this.request<void>("DELETE", `/api/v1/channels/${encodeURIComponent(id)}`);
  }

  async createAuthSession(body: AuthSessionRequest): Promise<AuthSessionResponse> {
    const secrets = [body.password, body.passphrase, body.invite_code];
    const res = await this.fetchImpl(`${this.baseUrl}/api/v1/auth/session`, {
      method: "POST",
      headers: {
        Accept: "application/json",
        "Content-Type": "application/json",
        "Cache-Control": "no-store",
      },
      cache: "no-store",
      body: JSON.stringify(body),
    });
    if (!res.ok) {
      throw await this.parseAPIError(res, secrets);
    }
    return (await res.json()) as AuthSessionResponse;
  }

  async refreshAuthSession(body: AuthRefreshRequest): Promise<AuthSessionResponse> {
    const secrets = [body.refresh_token];
    const res = await this.fetchImpl(`${this.baseUrl}/api/v1/auth/refresh`, {
      method: "POST",
      headers: {
        Accept: "application/json",
        "Content-Type": "application/json",
        "Cache-Control": "no-store",
      },
      cache: "no-store",
      body: JSON.stringify(body),
    });
    if (!res.ok) {
      throw await this.parseAPIError(res, secrets);
    }
    return (await res.json()) as AuthSessionResponse;
  }

  async logoutAuthSession(
    body: AuthLogoutRequest = {},
    bearerToken?: string | null,
  ): Promise<void> {
    const trimmedToken = bearerToken?.trim() ?? "";
    const headers: Record<string, string> = {
      Accept: "application/json",
      "Content-Type": "application/json",
      "Cache-Control": "no-store",
    };
    if (trimmedToken.length > 0) {
      headers.Authorization = `Bearer ${trimmedToken}`;
    }
    const secrets = [trimmedToken, body.refresh_token];
    const res = await this.fetchImpl(`${this.baseUrl}/api/v1/auth/logout`, {
      method: "POST",
      headers,
      cache: "no-store",
      body: JSON.stringify(body),
    });
    if (!res.ok) {
      throw await this.parseAPIError(res, secrets);
    }
  }

  async getAuthMe(bearerToken: string): Promise<AuthMeResponse> {
    const trimmedToken = bearerToken.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer session token is required.");
    }
    const res = await this.fetchImpl(`${this.baseUrl}/api/v1/auth/me`, {
      method: "GET",
      headers: {
        Accept: "application/json",
        "Cache-Control": "no-store",
        Authorization: `Bearer ${trimmedToken}`,
      },
      cache: "no-store",
    });
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as AuthMeResponse;
  }

  async requestJoinToken(
    channelId: string,
    body: JoinTokenRequest,
    bearerToken?: string | null,
  ): Promise<JoinTokenResponse> {
    const trimmedBearer = bearerToken?.trim() ?? "";
    const headers: Record<string, string> = {
      "Cache-Control": "no-store",
    };
    if (trimmedBearer.length > 0) {
      headers.Authorization = `Bearer ${trimmedBearer}`;
    }
    const { data, response } = await this.requestWithResponse<JoinTokenResponse>(
      "POST",
      `/api/v1/channels/${encodeURIComponent(channelId)}/token`,
      body,
      {
        headers,
        cache: "no-store",
        secrets: trimmedBearer ? [trimmedBearer] : undefined,
      },
    );
    const serverTiming = parseServerTimingHeader(response.headers.get("Server-Timing"));
    const normalizedAudioMix = normalizeTokenAudioMixConfig(data.audio_mix, data.identity);
    const normalized: JoinTokenResponse = {
      ...data,
      stream_split: Boolean(data.stream_split),
    };
    if (normalizedAudioMix !== undefined) {
      normalized.audio_mix = normalizedAudioMix;
    } else {
      delete normalized.audio_mix;
    }
    if (serverTiming) {
      normalized.server_timing = serverTiming;
    }
    return normalized;
  }

  /**
   * Refreshes an active channel join token (`POST /api/v1/channels/{id}/token/refresh`)
   * aligned 1:1 with `RefreshTokenRequest` in `protocol/openapi.yaml`:
   * - `body.identity` is required and `body.previous_token` carries the prior join JWT.
   * - Optional `bearerToken` carries ONLY an account session `access_token` (never a LiveKit join JWT).
   * - Redacts `bearerToken`, `previous_token`, and `password` from all error messages.
   */
  async refreshJoinToken(
    channelId: string,
    body: RefreshJoinTokenRequest,
    bearerToken?: string | null,
    options?: { signal?: AbortSignal },
  ): Promise<JoinTokenResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedIdentity = typeof body.identity === "string" ? body.identity.trim() : "";
    if (!trimmedIdentity) {
      throw new MumboAPIError(400, "invalid_identity", "Participant identity is required.");
    }
    const payload: RefreshJoinTokenRequest = {
      identity: trimmedIdentity,
    };
    if (typeof body.display_name === "string" && body.display_name.trim().length > 0) {
      payload.display_name = body.display_name.trim();
    }
    if (typeof body.metadata === "string" && body.metadata.length > 0) {
      payload.metadata = body.metadata;
    }
    if (typeof body.password === "string" && body.password.length > 0) {
      payload.password = body.password;
    }
    if (body.attributes !== undefined) {
      payload.attributes = body.attributes;
    }
    const trimmedPrevToken =
      typeof body.previous_token === "string" ? body.previous_token.trim() : "";
    if (trimmedPrevToken.length > 0) {
      payload.previous_token = trimmedPrevToken;
    }
    if (body.preferred_audio_mix_mode !== undefined) {
      if (body.preferred_audio_mix_mode !== "mixed" && body.preferred_audio_mix_mode !== "direct") {
        throw new MumboAPIError(
          400,
          "invalid_audio_mix_mode",
          'preferred_audio_mix_mode must be "mixed" or "direct".',
        );
      }
      payload.preferred_audio_mix_mode = body.preferred_audio_mix_mode;
    }
    const trimmedBearer = bearerToken?.trim() ?? "";
    const headers: Record<string, string> = {
      "Cache-Control": "no-store",
    };
    if (trimmedBearer.length > 0) {
      headers.Authorization = `Bearer ${trimmedBearer}`;
    }
    const secrets = [trimmedBearer, trimmedPrevToken, payload.password].filter(
      (s): s is string => typeof s === "string" && s.length > 0,
    );
    const { data, response } = await this.requestWithResponse<JoinTokenResponse>(
      "POST",
      `/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/token/refresh`,
      payload,
      {
        headers,
        cache: "no-store",
        signal: options?.signal,
        secrets: secrets.length > 0 ? secrets : undefined,
      },
    );
    const serverTiming = parseServerTimingHeader(response.headers.get("Server-Timing"));
    const normalizedAudioMix = normalizeTokenAudioMixConfig(data.audio_mix, data.identity);
    const normalized: JoinTokenResponse = {
      ...data,
      stream_split: Boolean(data.stream_split),
    };
    if (normalizedAudioMix !== undefined) {
      normalized.audio_mix = normalizedAudioMix;
    } else {
      delete normalized.audio_mix;
    }
    if (serverTiming) {
      normalized.server_timing = serverTiming;
    }
    return normalized;
  }

  /**
   * Fetches the authenticated listener's server-mixed downlink audio preferences
   * (`GET /api/v1/channels/{id}/audio-mix/preferences`). Header-only Bearer join JWT.
   */
  async getAudioMixPreferences(
    channelId: string,
    joinToken: string,
    options?: { signal?: AbortSignal },
  ): Promise<AudioMixPreferences> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = joinToken.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/audio-mix/preferences`,
      {
        method: "GET",
        headers: {
          Accept: "application/json",
          "Cache-Control": "no-store",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        signal: options?.signal,
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return normalizeAudioMixPreferences(await res.json(), trimmedChannelId);
  }

  /**
   * Updates the authenticated listener's downlink audio mode and/or per-speaker mix preferences
   * (`PUT /api/v1/channels/{id}/audio-mix/preferences`). Header-only Bearer join JWT.
   */
  async putAudioMixPreferences(
    channelId: string,
    body: UpdateAudioMixPreferencesRequest,
    joinToken: string,
    options?: { signal?: AbortSignal },
  ): Promise<AudioMixPreferences> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = joinToken.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const payload: UpdateAudioMixPreferencesRequest = {};
    if (body.identity !== undefined) {
      const trimmedId = body.identity.trim();
      if (trimmedId.length > 0) {
        payload.identity = trimmedId;
      }
    }
    if (body.mode !== undefined) {
      if (body.mode !== "mixed" && body.mode !== "direct") {
        throw new MumboAPIError(
          400,
          "invalid_audio_mix_mode",
          'mode must be "mixed" or "direct".',
        );
      }
      payload.mode = body.mode;
    }
    if (body.speakers !== undefined) {
      const entries = Object.entries(body.speakers);
      if (entries.length > AUDIO_MIX_MAX_SPEAKERS) {
        throw new MumboAPIError(
          400,
          "invalid_audio_mix_preference",
          `speakers map exceeds ${AUDIO_MIX_MAX_SPEAKERS} entries.`,
        );
      }
      const sanitizedSpeakers: Record<string, SpeakerMixPreferenceUpdate> = {};
      for (const [key, pref] of entries) {
        if (!isValidAudioMixSpeakerKey(key)) {
          throw new MumboAPIError(
            400,
            "invalid_audio_mix_preference",
            "Invalid speaker identity in audio mix preferences.",
          );
        }
        const entry: SpeakerMixPreferenceUpdate = {};
        if (pref.volume !== undefined) {
          if (!Number.isFinite(pref.volume)) {
            throw new MumboAPIError(
              400,
              "invalid_audio_mix_preference",
              "Speaker volume must be a finite number.",
            );
          }
          entry.volume = clampAudioMixVolume(pref.volume);
        }
        if (pref.muted !== undefined) {
          entry.muted = Boolean(pref.muted);
        }
        if (pref.split !== undefined) {
          entry.split = Boolean(pref.split);
        }
        sanitizedSpeakers[key] = entry;
      }
      payload.speakers = sanitizedSpeakers;
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/audio-mix/preferences`,
      {
        method: "PUT",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          "Cache-Control": "no-store",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify(payload),
        signal: options?.signal,
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return normalizeAudioMixPreferences(await res.json(), trimmedChannelId);
  }

  /**
   * Resets the authenticated listener's server-mixed audio preferences to defaults
   * (`DELETE /api/v1/channels/{id}/audio-mix/preferences`). Header-only Bearer join JWT.
   */
  async deleteAudioMixPreferences(
    channelId: string,
    joinToken: string,
    options?: { signal?: AbortSignal },
  ): Promise<AudioMixPreferences> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = joinToken.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/audio-mix/preferences`,
      {
        method: "DELETE",
        headers: {
          Accept: "application/json",
          "Cache-Control": "no-store",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        signal: options?.signal,
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return normalizeAudioMixPreferences(await res.json(), trimmedChannelId);
  }

  /**
   * Mints a scoped LiveKit token for a split channel's isolated Live-Stream room
   * (`POST /api/v1/channels/{id}/live/token`). Authenticates via header-only
   * `Authorization: Bearer <voiceJoinJwt>`. Never logs or echoes tokens.
   */
  async requestLiveStreamToken(
    channelId: string,
    body: LiveStreamTokenRequest,
    voiceJoinJwt: string,
  ): Promise<LiveStreamTokenResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = voiceJoinJwt.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active voice join token is required.");
    }
    const role: LiveStreamTokenRole = body.role === "broadcaster" ? "broadcaster" : "viewer";
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/live/token`,
      {
        method: "POST",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify({ role }),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as LiveStreamTokenResponse;
  }

  /**
   * Fetches redacted media node summaries (`GET /api/v1/admin/nodes`).
   * Uses header-only Bearer admin token when provided; never leaks credentials.
   */
  async listMediaNodes(adminToken?: string | null): Promise<MediaNodeSummary[]> {
    const trimmedAdminToken = adminToken?.trim() ?? "";
    const headers: Record<string, string> = { Accept: "application/json" };
    if (trimmedAdminToken.length > 0) {
      headers.Authorization = `Bearer ${trimmedAdminToken}`;
    }
    const res = await this.fetchImpl(`${this.baseUrl}/api/v1/admin/nodes`, {
      method: "GET",
      headers,
      cache: "no-store",
    });
    if (!res.ok) {
      throw await this.parseAPIError(res, trimmedAdminToken ? [trimmedAdminToken] : []);
    }
    const raw = (await res.json()) as { items?: unknown };
    if (!Array.isArray(raw.items)) return [];
    const out: MediaNodeSummary[] = [];
    for (const item of raw.items) {
      if (!item || typeof item !== "object") continue;
      const obj = item as Record<string, unknown>;
      if (typeof obj.id !== "string" || typeof obj.name !== "string") continue;
      const caps = Array.isArray(obj.capabilities)
        ? obj.capabilities.filter((c): c is MediaNodeCapability => c === "voice" || c === "stream")
        : [];
      const health: MediaNodeHealthStatus =
        obj.health_status === "healthy" ||
        obj.health_status === "degraded" ||
        obj.health_status === "unhealthy"
          ? obj.health_status
          : "unknown";
      out.push({
        id: obj.id,
        name: obj.name,
        ...(typeof obj.region === "string" && obj.region.trim() ? { region: obj.region.trim() } : {}),
        ...(typeof obj.ws_url === "string" && obj.ws_url.trim() ? { ws_url: redactMediaUrl(obj.ws_url.trim()) } : {}),
        capabilities: caps,
        enabled: Boolean(obj.enabled),
        is_default: Boolean(obj.is_default),
        ...(typeof obj.priority === "number" ? { priority: obj.priority } : {}),
        ...(typeof obj.max_rooms === "number" ? { max_rooms: obj.max_rooms } : {}),
        health_status: health,
        ...(typeof obj.health_latency_ms === "number" ? { health_latency_ms: obj.health_latency_ms } : {}),
        ...(typeof obj.last_probe_at === "string" ? { last_probe_at: obj.last_probe_at } : {}),
        ...(typeof obj.voice_channel_count === "number" ? { voice_channel_count: obj.voice_channel_count } : {}),
        ...(typeof obj.stream_channel_count === "number" ? { stream_channel_count: obj.stream_channel_count } : {}),
      });
    }
    return out;
  }

  /**
   * Updates channel metadata (`PATCH /api/v1/channels/{id}`).
   */
  async updateChannel(
    id: string,
    body: UpdateChannelRequest,
    options?: { bearerToken?: string | null },
  ): Promise<Channel> {
    const trimmedId = id.trim();
    if (!trimmedId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = options?.bearerToken?.trim() ?? "";
    const headers: Record<string, string> = {
      Accept: "application/json",
      "Content-Type": "application/json",
    };
    if (trimmedToken.length > 0) {
      headers.Authorization = `Bearer ${trimmedToken}`;
    }
    const secrets = [trimmedToken, body.password];
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedId)}`,
      {
        method: "PATCH",
        headers,
        cache: "no-store",
        body: JSON.stringify(body),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, secrets);
    }
    return (await res.json()) as Channel;
  }

  /**
   * Updates channel metadata including admin-only media node bindings
   * (`PATCH /api/v1/admin/channels/{id}`).
   */
  async adminUpdateChannel(
    id: string,
    body: UpdateChannelRequest,
    adminToken?: string | null,
  ): Promise<Channel> {
    const trimmedId = id.trim();
    if (!trimmedId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = adminToken?.trim() ?? "";
    const headers: Record<string, string> = {
      Accept: "application/json",
      "Content-Type": "application/json",
    };
    if (trimmedToken.length > 0) {
      headers.Authorization = `Bearer ${trimmedToken}`;
    }
    const secrets = [trimmedToken, body.password];
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/admin/channels/${encodeURIComponent(trimmedId)}`,
      {
        method: "PATCH",
        headers,
        cache: "no-store",
        body: JSON.stringify(body),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, secrets);
    }
    return (await res.json()) as Channel;
  }

  async listPresence(): Promise<PresenceParticipant[]> {
    const res = await this.request<PresenceResponse>("GET", "/api/v1/presence");
    return res.participants;
  }

  /**
   * Moves a live participant to another channel using ACL authorization.
   * Authenticates strictly via `Authorization: Bearer <joinJwt>` header
   * (never query string, `X-Mumbo-Identity`, or body identity).
   * Neither `joinJwt` nor `password` is ever logged or echoed in errors.
   */
  async moveChannelParticipant(
    sourceChannelId: string,
    identity: string,
    body: MoveChannelParticipantRequest,
    joinJwt: string,
  ): Promise<MoveChannelParticipantResponse> {
    const trimmedSource = sourceChannelId.trim();
    if (!trimmedSource) {
      throw new MumboAPIError(400, "invalid_channel_id", "Source channel ID is required.");
    }
    const trimmedIdentity = identity.trim();
    if (!trimmedIdentity || Array.from(trimmedIdentity).length > 128) {
      throw new MumboAPIError(400, "invalid_identity", "Valid participant identity is required.");
    }
    const trimmedTarget = body.target_channel_id.trim();
    if (!trimmedTarget) {
      throw new MumboAPIError(400, "invalid_channel_id", "Target channel ID is required.");
    }
    const trimmedToken = joinJwt.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const trimmedReason = typeof body.reason === "string" ? body.reason.trim() : "";
    if (Array.from(trimmedReason).length > 256) {
      throw new MumboAPIError(400, "invalid_reason", "Move reason must be 256 characters or fewer.");
    }

    const payload: MoveChannelParticipantRequest = {
      target_channel_id: trimmedTarget,
    };
    if (trimmedReason.length > 0) {
      payload.reason = trimmedReason;
    }
    const hasPassword = typeof body.password === "string" && body.password.length > 0;
    if (hasPassword) {
      payload.password = body.password;
    }

    const secretsToRedact = [trimmedToken, hasPassword ? body.password : undefined];
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedSource)}/participants/${encodeURIComponent(trimmedIdentity)}/move`,
      {
        method: "POST",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, secretsToRedact);
    }
    return (await res.json()) as MoveChannelParticipantResponse;
  }

  /**
   * Moderator/admin fallback move via `POST /api/v1/admin/rooms/{roomName}/participants/{identity}/move`.
   * Uses header-only Bearer admin token when provided. Never logs tokens.
   */
  async adminMoveParticipant(
    roomName: string,
    identity: string,
    body: AdminMoveRequest,
    adminToken?: string | null,
  ): Promise<MoveChannelParticipantResponse> {
    const trimmedRoom = roomName.trim();
    if (!trimmedRoom) {
      throw new MumboAPIError(400, "invalid_request", "Source room name is required.");
    }
    const trimmedIdentity = identity.trim();
    if (!trimmedIdentity) {
      throw new MumboAPIError(400, "invalid_identity", "Participant identity is required.");
    }
    const trimmedTarget = body.target_channel_id.trim();
    if (!trimmedTarget) {
      throw new MumboAPIError(400, "invalid_channel_id", "Target channel ID is required.");
    }
    const trimmedReason = typeof body.reason === "string" ? body.reason.trim() : "";
    if (Array.from(trimmedReason).length > 256) {
      throw new MumboAPIError(400, "invalid_reason", "Move reason must be 256 characters or fewer.");
    }

    const payload: AdminMoveRequest = {
      target_channel_id: trimmedTarget,
    };
    if (trimmedReason.length > 0) {
      payload.reason = trimmedReason;
    }

    const trimmedAdminToken = adminToken?.trim() ?? "";
    const headers: Record<string, string> = {
      Accept: "application/json",
      "Content-Type": "application/json",
    };
    if (trimmedAdminToken.length > 0) {
      headers.Authorization = `Bearer ${trimmedAdminToken}`;
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/admin/rooms/${encodeURIComponent(trimmedRoom)}/participants/${encodeURIComponent(trimmedIdentity)}/move`,
      {
        method: "POST",
        headers,
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, trimmedAdminToken ? [trimmedAdminToken] : []);
    }
    return (await res.json()) as MoveChannelParticipantResponse;
  }

  async listChannelLiveStreams(
    channelId: string,
    token?: string,
  ): Promise<ChannelLiveResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = token?.trim() ?? "";
    const headers: Record<string, string> = { Accept: "application/json" };
    if (trimmedToken.length > 0) {
      headers.Authorization = `Bearer ${trimmedToken}`;
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/live`,
      {
        method: "GET",
        headers,
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, trimmedToken ? [trimmedToken] : []);
    }
    const raw = (await res.json()) as Partial<ChannelLiveResponse>;
    const streams: LiveStream[] = [];
    if (Array.isArray(raw.streams)) {
      for (const item of raw.streams) {
        const sanitized = sanitizeLiveStream(item);
        if (sanitized) streams.push(sanitized);
      }
    }
    return {
      channel_id: typeof raw.channel_id === "string" ? raw.channel_id : trimmedChannelId,
      room_name: typeof raw.room_name === "string" ? raw.room_name : "",
      ...(typeof raw.voice_node_id === "string" && raw.voice_node_id.trim()
        ? { voice_node_id: raw.voice_node_id.trim() }
        : {}),
      ...(typeof raw.stream_node_id === "string" && raw.stream_node_id.trim()
        ? { stream_node_id: raw.stream_node_id.trim() }
        : {}),
      ...(typeof raw.stream_node_region === "string" && raw.stream_node_region.trim()
        ? { stream_node_region: raw.stream_node_region.trim() }
        : {}),
      stream_split: Boolean(raw.stream_split),
      e2ee_enabled: Boolean(raw.e2ee_enabled),
      whip_available: Boolean(raw.whip_available),
      max_concurrent_streams:
        typeof raw.max_concurrent_streams === "number" && raw.max_concurrent_streams >= 1
          ? Math.floor(raw.max_concurrent_streams)
          : 2,
      active_count:
        typeof raw.active_count === "number" && raw.active_count >= 0
          ? Math.floor(raw.active_count)
          : streams.length,
      streams,
    };
  }

  async createWhipIngress(
    channelId: string,
    token: string,
    body: CreateWhipIngressRequest = {},
  ): Promise<CreateWhipIngressResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const payload: CreateWhipIngressRequest = {
      preset: body.preset ?? "bypass",
    };
    if (typeof body.title === "string" && body.title.trim().length > 0) {
      payload.title = body.title.trim();
    }
    if (typeof body.password === "string" && body.password.length > 0) {
      payload.password = body.password;
    }
    const secretsToRedact = [trimmedToken, payload.password];
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/live/whip`,
      {
        method: "POST",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, secretsToRedact);
    }
    return (await res.json()) as CreateWhipIngressResponse;
  }

  async deleteWhipIngress(
    channelId: string,
    token: string,
    ingressId: string,
  ): Promise<DeleteWhipIngressResponse> {
    const trimmedChannelId = channelId.trim();
    const trimmedIngressId = ingressId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    if (!trimmedIngressId) {
      throw new MumboAPIError(400, "invalid_ingress_id", "Ingress ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/live/whip/${encodeURIComponent(trimmedIngressId)}`,
      {
        method: "DELETE",
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as DeleteWhipIngressResponse;
  }

  async createLoopbackSession(
    body: import("./loopback.ts").CreateLoopbackSessionRequest,
  ): Promise<import("./loopback.ts").LoopbackSessionResponse> {
    return this.request("POST", "/api/v1/loopback/session", body);
  }

  async deleteLoopbackSession(sessionId: string): Promise<void> {
    const trimmed = sessionId.trim();
    if (!trimmed) {
      throw new Error("loopback session_id must not be empty");
    }
    try {
      await this.request<void>("DELETE", `/api/v1/loopback/session/${encodeURIComponent(trimmed)}`);
    } catch (err) {
      if (err instanceof MumboAPIError && err.status === 404) {
        return;
      }
      throw err;
    }
  }

  async uploadAttachment(options: {
    file: Blob;
    filename?: string;
    channelId?: string;
    recipientIdentity?: string;
    token: string;
    signal?: AbortSignal;
  }): Promise<Attachment> {
    const token = options.token.trim();
    if (!token) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    if (options.file.type && !isAllowedAttachmentMimeType(options.file.type)) {
      throw new MumboAPIError(
        415,
        "unsupported_media_type",
        "Unsupported image type. Use PNG, JPEG, WebP, or GIF.",
      );
    }
    const formData = new FormData();
    const safeName = sanitizeUploadFilename(options.filename ?? "image.jpg");
    formData.append("file", options.file, safeName);
    if (options.channelId && options.channelId.trim()) {
      formData.append("channel_id", options.channelId.trim());
    }
    if (options.recipientIdentity && options.recipientIdentity.trim()) {
      formData.append("recipient_identity", options.recipientIdentity.trim());
    }

    const res = await this.fetchImpl(`${this.baseUrl}/api/v1/attachments`, {
      method: "POST",
      headers: {
        Accept: "application/json",
        Authorization: `Bearer ${token}`,
      },
      body: formData,
      signal: options.signal,
    });
    if (!res.ok) {
      throw await this.parseAPIError(res, [token]);
    }
    return (await res.json()) as Attachment;
  }

  async uploadAttachmentLiveVideo(options: {
    attachmentId: string;
    file: Blob;
    token: string;
    signal?: AbortSignal;
  }): Promise<Attachment> {
    if (!isValidAttachmentId(options.attachmentId)) {
      throw new MumboAPIError(400, "invalid_attachment_id", "Invalid attachment ID format.");
    }
    const token = options.token.trim();
    if (!token) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    if (options.file.size > MAX_LIVE_VIDEO_BYTES) {
      throw new MumboAPIError(
        413,
        "attachment_too_large",
        "Live Photo video exceeds the 15 MiB limit.",
      );
    }
    const mimeType = normalizeMimeType(options.file.type ?? "");
    if (!isAllowedLiveVideoMimeType(mimeType)) {
      throw new MumboAPIError(
        415,
        "unsupported_media_type",
        "Unsupported Live Photo video type. Use MP4 or QuickTime MOV.",
      );
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/attachments/${encodeURIComponent(options.attachmentId)}/live-video`,
      {
        method: "PUT",
        headers: {
          Accept: "application/json",
          "Content-Type": mimeType,
          Authorization: `Bearer ${token}`,
        },
        cache: "no-store",
        body: options.file,
        signal: options.signal,
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [token]);
    }
    return (await res.json()) as Attachment;
  }

  async downloadAttachment(
    attachmentId: string,
    options: {
      token: string;
      variant?: AttachmentVariant;
      ifNoneMatch?: string | null;
      range?: string | null;
      signal?: AbortSignal;
    },
  ): Promise<AttachmentDownloadResult> {
    if (!isValidAttachmentId(attachmentId)) {
      throw new MumboAPIError(400, "invalid_attachment_id", "Invalid attachment ID format.");
    }
    const token = options.token.trim();
    if (!token) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const variant: AttachmentVariant =
      options.variant === "thumb" || options.variant === "live_video"
        ? options.variant
        : "original";
    const headers: Record<string, string> = {
      Authorization: `Bearer ${token}`,
    };
    if (options.ifNoneMatch && options.ifNoneMatch.trim().length > 0) {
      headers["If-None-Match"] = options.ifNoneMatch.trim();
    }
    if (options.range && options.range.trim().length > 0) {
      headers.Range = options.range.trim();
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/attachments/${encodeURIComponent(attachmentId)}?variant=${variant}`,
      {
        method: "GET",
        headers,
        cache: "no-store",
        signal: options.signal,
      },
    );

    if (res.status === 304) {
      return {
        status: "not_modified",
        attachmentId,
        variant,
        eTag: res.headers.get("etag") ?? options.ifNoneMatch ?? null,
      };
    }

    if (res.status !== 206 && !res.ok) {
      throw await this.parseAPIError(res, [token]);
    }

    const mimeType =
      normalizeMimeType(res.headers.get("content-type") ?? "") || "application/octet-stream";
    if (variant === "live_video" && !isAllowedLiveVideoMimeType(mimeType)) {
      throw new MumboAPIError(
        415,
        "unsupported_media_type",
        "Unsupported Live Photo video content type.",
      );
    }

    const data = await res.arrayBuffer();
    const blob = typeof Blob !== "undefined" ? new Blob([data], { type: mimeType }) : undefined;
    return {
      status: "ok",
      attachmentId,
      variant,
      data,
      blob,
      mimeType,
      eTag: res.headers.get("etag"),
      isPartial: res.status === 206,
      contentRange: res.headers.get("content-range"),
    };
  }

  async sendChannelMessage(
    channelId: string,
    body: SendChannelMessageRequest,
    token: string,
  ): Promise<MessageMutationResponse> {
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const sanitizedIds = body.attachment_ids
      ? validateAttachmentIds(body.attachment_ids)
      : undefined;
    const sanitizedMentions = body.mention_identities
      ? sanitizeMentionIdentities(body.mention_identities)
      : [];
    const payload: SendChannelMessageRequest = {
      ...body,
    };
    if (sanitizedIds && sanitizedIds.length > 0) {
      payload.attachment_ids = sanitizedIds;
    } else {
      delete payload.attachment_ids;
    }
    if (sanitizedMentions.length > 0) {
      payload.mention_identities = sanitizedMentions;
    } else {
      delete payload.mention_identities;
    }
    if (body.mention_all === true) {
      payload.mention_all = true;
    } else {
      delete payload.mention_all;
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(channelId)}/messages`,
      {
        method: "POST",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as MessageMutationResponse;
  }

  async sendDirectMessage(
    peerIdentity: string,
    body: SendChannelMessageRequest,
    token: string,
  ): Promise<MessageMutationResponse> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) {
      throw new MumboAPIError(400, "invalid_request", "Peer identity is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    if (body.mention_all === true) {
      throw new MumboAPIError(
        400,
        "invalid_message",
        "Direct messages cannot use @all mentions.",
      );
    }
    const sanitizedIds = body.attachment_ids
      ? validateAttachmentIds(body.attachment_ids)
      : undefined;
    const sanitizedMentions = body.mention_identities
      ? sanitizeMentionIdentities(body.mention_identities)
      : [];
    const payload: SendChannelMessageRequest = {
      ...body,
    };
    if (sanitizedIds && sanitizedIds.length > 0) {
      payload.attachment_ids = sanitizedIds;
    } else {
      delete payload.attachment_ids;
    }
    if (sanitizedMentions.length > 0) {
      payload.mention_identities = sanitizedMentions;
    } else {
      delete payload.mention_identities;
    }
    delete payload.mention_all;

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages/${encodeURIComponent(trimmedPeer)}`,
      {
        method: "POST",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as MessageMutationResponse;
  }

  async updateChannelMessage(
    channelId: string,
    messageId: string,
    body: UpdateMessageRequest,
    token: string,
  ): Promise<MessageMutationResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedMessageId = messageId.trim();
    if (!trimmedMessageId) {
      throw new MumboAPIError(400, "invalid_message_id", "Message ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    const payload: UpdateMessageRequest = {
      body: body.body,
    };
    if (body.format !== undefined) {
      payload.format = body.format;
    }
    if (body.mention_identities !== undefined) {
      payload.mention_identities = sanitizeMentionIdentities(body.mention_identities);
    }
    if (body.mention_all !== undefined) {
      payload.mention_all = body.mention_all === true;
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/messages/${encodeURIComponent(trimmedMessageId)}`,
      {
        method: "PATCH",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as MessageMutationResponse;
  }

  async updateDirectMessage(
    peerIdentity: string,
    messageId: string,
    body: UpdateMessageRequest,
    token: string,
  ): Promise<MessageMutationResponse> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) {
      throw new MumboAPIError(400, "invalid_request", "Peer identity is required.");
    }
    const trimmedMessageId = messageId.trim();
    if (!trimmedMessageId) {
      throw new MumboAPIError(400, "invalid_message_id", "Message ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }
    if (body.mention_all === true) {
      throw new MumboAPIError(
        400,
        "invalid_message",
        "Direct messages cannot use @all mentions.",
      );
    }
    const payload: UpdateMessageRequest = {
      body: body.body,
    };
    if (body.format !== undefined) {
      payload.format = body.format;
    }
    if (body.mention_identities !== undefined) {
      payload.mention_identities = sanitizeMentionIdentities(body.mention_identities);
    }
    delete payload.mention_all;

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages/${encodeURIComponent(trimmedPeer)}/messages/${encodeURIComponent(trimmedMessageId)}`,
      {
        method: "PATCH",
        headers: {
          Accept: "application/json",
          "Content-Type": "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
        body: JSON.stringify(payload),
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as MessageMutationResponse;
  }

  async deleteChannelMessage(
    channelId: string,
    messageId: string,
    token: string,
  ): Promise<MessageDeleteResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedMessageId = messageId.trim();
    if (!trimmedMessageId) {
      throw new MumboAPIError(400, "invalid_message_id", "Message ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/messages/${encodeURIComponent(trimmedMessageId)}`,
      {
        method: "DELETE",
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as MessageDeleteResponse;
  }

  async deleteDirectMessage(
    peerIdentity: string,
    messageId: string,
    token: string,
  ): Promise<MessageDeleteResponse> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) {
      throw new MumboAPIError(400, "invalid_request", "Peer identity is required.");
    }
    const trimmedMessageId = messageId.trim();
    if (!trimmedMessageId) {
      throw new MumboAPIError(400, "invalid_message_id", "Message ID is required.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages/${encodeURIComponent(trimmedPeer)}/messages/${encodeURIComponent(trimmedMessageId)}`,
      {
        method: "DELETE",
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as MessageDeleteResponse;
  }

  async addChannelMessageReaction(
    channelId: string,
    messageId: string,
    emoji: string,
    token: string,
  ): Promise<MessageReactionResponse> {
    return this.mutateChannelMessageReaction("PUT", channelId, messageId, emoji, token);
  }

  async removeChannelMessageReaction(
    channelId: string,
    messageId: string,
    emoji: string,
    token: string,
  ): Promise<MessageReactionResponse> {
    return this.mutateChannelMessageReaction("DELETE", channelId, messageId, emoji, token);
  }

  async addDirectMessageReaction(
    peerIdentity: string,
    messageId: string,
    emoji: string,
    token: string,
  ): Promise<MessageReactionResponse> {
    return this.mutateDirectMessageReaction("PUT", peerIdentity, messageId, emoji, token);
  }

  async removeDirectMessageReaction(
    peerIdentity: string,
    messageId: string,
    emoji: string,
    token: string,
  ): Promise<MessageReactionResponse> {
    return this.mutateDirectMessageReaction("DELETE", peerIdentity, messageId, emoji, token);
  }

  private async mutateChannelMessageReaction(
    method: "PUT" | "DELETE",
    channelId: string,
    messageId: string,
    emoji: string,
    token: string,
  ): Promise<MessageReactionResponse> {
    const trimmedChannelId = channelId.trim();
    if (!trimmedChannelId) {
      throw new MumboAPIError(400, "invalid_channel_id", "Channel ID is required.");
    }
    const trimmedMessageId = messageId.trim();
    if (!trimmedMessageId) {
      throw new MumboAPIError(400, "invalid_message_id", "Message ID is required.");
    }
    const trimmedEmoji = emoji.trim();
    if (!isValidReactionEmoji(trimmedEmoji)) {
      throw new MumboAPIError(400, "invalid_emoji", "Reaction must be a single Unicode emoji.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/channels/${encodeURIComponent(trimmedChannelId)}/messages/${encodeURIComponent(trimmedMessageId)}/reactions/${encodeURIComponent(trimmedEmoji)}`,
      {
        method,
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as MessageReactionResponse;
  }

  private async mutateDirectMessageReaction(
    method: "PUT" | "DELETE",
    peerIdentity: string,
    messageId: string,
    emoji: string,
    token: string,
  ): Promise<MessageReactionResponse> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) {
      throw new MumboAPIError(400, "invalid_request", "Peer identity is required.");
    }
    const trimmedMessageId = messageId.trim();
    if (!trimmedMessageId) {
      throw new MumboAPIError(400, "invalid_message_id", "Message ID is required.");
    }
    const trimmedEmoji = emoji.trim();
    if (!isValidReactionEmoji(trimmedEmoji)) {
      throw new MumboAPIError(400, "invalid_emoji", "Reaction must be a single Unicode emoji.");
    }
    const trimmedToken = token.trim();
    if (!trimmedToken) {
      throw new MumboAPIError(401, "unauthorized", "Active bearer join token is required.");
    }

    const res = await this.fetchImpl(
      `${this.baseUrl}/api/v1/direct-messages/${encodeURIComponent(trimmedPeer)}/messages/${encodeURIComponent(trimmedMessageId)}/reactions/${encodeURIComponent(trimmedEmoji)}`,
      {
        method,
        headers: {
          Accept: "application/json",
          Authorization: `Bearer ${trimmedToken}`,
        },
        cache: "no-store",
      },
    );
    if (!res.ok) {
      throw await this.parseAPIError(res, [trimmedToken]);
    }
    return (await res.json()) as MessageReactionResponse;
  }

  private async parseAPIError(
    res: Response,
    secrets: readonly (string | null | undefined)[] = [],
  ): Promise<MumboAPIError> {
    let code = "http_error";
    let message = `HTTP ${res.status}`;
    let retryAfterSeconds: number | undefined;
    if (res.status === 429) {
      const rawRetryAfter = res.headers?.get("retry-after")?.trim();
      if (rawRetryAfter && /^\d+$/.test(rawRetryAfter)) {
        const parsedSeconds = Number.parseInt(rawRetryAfter, 10);
        if (Number.isFinite(parsedSeconds) && parsedSeconds >= 1) {
          retryAfterSeconds = parsedSeconds;
        }
      }
    }
    try {
      const parsed = (await res.json()) as Partial<APIErrorEnvelope>;
      if (parsed.error?.code) code = redactSecretsFromError(parsed.error.code, secrets);
      if (parsed.error?.message) message = redactSecretsFromError(parsed.error.message, secrets);
    } catch {
      // Fallback to HTTP status message when response body is not JSON.
    }
    return new MumboAPIError(res.status, code, message, retryAfterSeconds);
  }

  private async request<T>(
    method: string,
    path: string,
    body?: unknown,
    options?: Pick<RequestInit, "cache" | "credentials" | "headers" | "signal"> & {
      secrets?: readonly (string | null | undefined)[];
    },
  ): Promise<T> {
    const { data } = await this.requestWithResponse<T>(method, path, body, options);
    return data;
  }

  private async requestWithResponse<T>(
    method: string,
    path: string,
    body?: unknown,
    options?: Pick<RequestInit, "cache" | "credentials" | "headers" | "signal"> & {
      secrets?: readonly (string | null | undefined)[];
    },
  ): Promise<{ data: T; response: Response }> {
    const headers: Record<string, string> = { Accept: "application/json" };
    if (options?.headers) {
      if (options.headers instanceof Headers) {
        options.headers.forEach((value, key) => {
          headers[key] = value;
        });
      } else if (Array.isArray(options.headers)) {
        for (const [key, value] of options.headers) {
          headers[key] = value;
        }
      } else {
        Object.assign(headers, options.headers);
      }
    }
    const init: RequestInit = {
      method,
      headers,
      ...(options?.cache !== undefined ? { cache: options.cache } : {}),
      ...(options?.credentials !== undefined ? { credentials: options.credentials } : {}),
      ...(options?.signal !== undefined ? { signal: options.signal } : {}),
    };

    if (body !== undefined) {
      headers["Content-Type"] = "application/json";
      init.body = JSON.stringify(body);
    }

    const res = await this.fetchImpl(`${this.baseUrl}${path}`, init);
    if (!res.ok) {
      throw await this.parseAPIError(res, options?.secrets ?? []);
    }

    if (res.status === 204) {
      return { data: undefined as T, response: res };
    }

    return { data: (await res.json()) as T, response: res };
  }
}

export {
  JSONRPC_VERSION,
  MCP_PROTOCOL_VERSION,
  MumboServerMCPClient,
  MumboWebClientMCPBridge,
} from "./mcp.ts";
export type {
  AudioDirection,
  AudioHealthSnapshot,
  AudioLatencyHistogramSnapshot,
  AudioWatchdogSnapshot,
  DiagnosticsLogCategory,
  DiagnosticsLogEntry,
  DiagnosticsLogLevel,
  JsonRpcError,
  JsonRpcId,
  JsonRpcRequest,
  JsonRpcResponse,
  McpContentBlock,
  McpInitializeResult,
  McpPromptArgument,
  McpPromptDefinition,
  McpResourceDefinition,
  McpToolDefinition,
  McpToolResult,
  MediaConnectionQuality,
  MediaICEState,
  MediaQoSSnapshot,
  MediaTransportType,
  MumboServerMCPClientOptions,
  TalkingState,
  WebClientDebugEvent,
  WebClientDebugState,
  WebConnectionState,
  WebParticipant,
} from "./mcp.ts";

/**
 * Standardized LiveKit Text/Byte Streams, Data Tracks, and Participant RPC
 * topic names and limits aligned 1:1 with protocol/openapi.yaml.
 * Legacy "mumbo.chat" remains read-compatible during migration.
 */
export const MUMBO_REALTIME_TOPICS = {
  legacyChat: "mumbo.chat",
  textPrefix: "mumbo.text.",
  textChat: "mumbo.text.chat",
  textTyping: "mumbo.text.typing",
  textCaption: "mumbo.text.caption",
  bytesPrefix: "mumbo.bytes.",
  bytesAttachment: "mumbo.bytes.attachment",
  bytesPreset: "mumbo.bytes.preset",
  telemetryPrefix: "mumbo.telemetry.",
  telemetryAudioLevel: "mumbo.telemetry.audio_level",
  telemetrySpatial: "mumbo.telemetry.spatial",
  telemetryState: "mumbo.telemetry.state",
  rpcPrefix: "mumbo.rpc.",
  rpcPing: "mumbo.rpc.ping",
  rpcChannelSync: "mumbo.rpc.channel_sync",
  rpcPresetRequest: "mumbo.rpc.preset_request",
  reservedLiveKitRpcPrefix: "lk.rpc",
} as const;

export const MUMBO_STREAM_LIMITS = {
  payloadVersion: 1,
  maxTextBytes: 65_536,
  maxByteStreamBytes: 10_485_760,
  maxDataTrackFrameBytes: 16_384,
  maxRpcPayloadBytes: 65_536,
  maxConcurrentStreams: 16,
  defaultRpcTimeoutSeconds: 15,
  dataNonceBytes: 16,
} as const;

export type MumboChatTransportMode = "legacy" | "text_stream";
export type MumboTextOperation = "create" | "update" | "delete" | "reaction";

export interface MumboTextMessagePayload {
  version: 1;
  id: string;
  topic:
    | typeof MUMBO_REALTIME_TOPICS.textChat
    | typeof MUMBO_REALTIME_TOPICS.textTyping
    | typeof MUMBO_REALTIME_TOPICS.textCaption;
  /** Informational only; receivers MUST replace with SFU-verified participant identity. */
  sender_id?: string;
  /** Informational only; receivers MUST replace with SFU-verified participant name. */
  sender_name?: string;
  /** Informational only; receivers MUST replace with local active channel ID. */
  channel_id?: string;
  body: string;
  attachment_ids?: string[];
  mention_identities?: string[];
  mention_all?: boolean;
  operation: MumboTextOperation;
  generated: boolean;
  sent_at: string;
}

export interface MumboByteStreamMetadata {
  version: 1;
  topic:
    | typeof MUMBO_REALTIME_TOPICS.bytesAttachment
    | typeof MUMBO_REALTIME_TOPICS.bytesPreset;
  name?: string;
  mime_type: string;
  total_bytes?: number;
}

export interface MumboTelemetryFramePayload {
  version: 1;
  topic:
    | typeof MUMBO_REALTIME_TOPICS.telemetryAudioLevel
    | typeof MUMBO_REALTIME_TOPICS.telemetrySpatial
    | typeof MUMBO_REALTIME_TOPICS.telemetryState;
  timestamp_ms: number;
}

export type MumboRpcMethodName =
  | typeof MUMBO_REALTIME_TOPICS.rpcPing
  | typeof MUMBO_REALTIME_TOPICS.rpcChannelSync
  | typeof MUMBO_REALTIME_TOPICS.rpcPresetRequest
  | `mumbo.rpc.${string}`;

export interface MumboRpcEnvelope {
  version: 1;
  method: MumboRpcMethodName;
  payload: string;
}

export function isValidMumboTopic(topic: string): boolean {
  const trimmed = topic.trim();
  if (trimmed.length === 0 || trimmed.length > 256) return false;
  if (trimmed.startsWith(MUMBO_REALTIME_TOPICS.reservedLiveKitRpcPrefix)) return false;
  return (
    trimmed === MUMBO_REALTIME_TOPICS.legacyChat ||
    (trimmed.startsWith(MUMBO_REALTIME_TOPICS.textPrefix) &&
      trimmed.length > MUMBO_REALTIME_TOPICS.textPrefix.length) ||
    (trimmed.startsWith(MUMBO_REALTIME_TOPICS.bytesPrefix) &&
      trimmed.length > MUMBO_REALTIME_TOPICS.bytesPrefix.length) ||
    (trimmed.startsWith(MUMBO_REALTIME_TOPICS.telemetryPrefix) &&
      trimmed.length > MUMBO_REALTIME_TOPICS.telemetryPrefix.length)
  );
}

export function isValidMumboRpcMethod(method: string): boolean {
  const trimmed = method.trim();
  if (trimmed.length <= MUMBO_REALTIME_TOPICS.rpcPrefix.length || trimmed.length > 256) {
    return false;
  }
  if (trimmed.startsWith(MUMBO_REALTIME_TOPICS.reservedLiveKitRpcPrefix)) return false;
  return trimmed.startsWith(MUMBO_REALTIME_TOPICS.rpcPrefix);
}

export {
  MumboEventStreamClient,
  PUBLIC_EVENT_TYPES,
  SseLineParser,
  buildEventsStreamUrl,
  sanitizeLiveStream,
  sanitizeMessageReactionsUpdatedPayload,
  sanitizeReadCursorPayload,
  sanitizeTypingUpdatedPayload,
  shouldAdvancePublicEventID,
} from "./events.ts";
export type {
  EventSourceFactory,
  EventSourceFactoryContext,
  EventSourceLike,
  EventSourceListener,
  EventSourceMessageLike,
  LagEventPayload,
  MumboEventStreamOptions,
  MumboEventStreamState,
  ParsedSseFrame,
  PublicEvent,
  PublicEventType,
} from "./events.ts";

export {
  AudioMixSubscriptionRouter,
  AudioSubscriptionReconcileState,
  DEFAULT_AUDIO_QUALITY_SETTINGS,
  DEFAULT_DIRECT_ROUTING_DIRECTIVE,
  DEFAULT_LIVEKIT_ROOM_OPTIONS,
  DEFAULT_POST_VAD_AGC_CONFIG,
  DEFAULT_SAMPLE_RATE_HZ,
  DEFAULT_VOICE_BITRATE_BPS,
  LiveKitWebVoiceTransport,
  MAX_OPUS_BITRATE_BPS,
  MIN_OPUS_BITRATE_BPS,
  RemoteTrackAudioMixer,
  SUPPORTED_BITRATE_TIERS_BPS,
  aggregateRtcStatsReports,
  aggregateVideoQoSReports,
  buildAudioCaptureDefaults,
  buildAudioPublishDefaults,
  buildLiveKitRoomOptions,
  buildScreenShareCaptureOptions,
  clampBitrateBps,
  createPostVADAGCState,
  effectivePostVADAGCEnabled,
  formatBitrateTierLabel,
  isDuplicateIdentityReason,
  mapLiveKitConnectionQuality,
  processPostVADAGCFrame,
  resolveLocalSpeakingState,
  softLimitSample,
  validateE2EEConfig,
  validateLiveKitPrewarmUrl,
} from "./livekit-transport.ts";
export type {
  AudioMixPublicationDescriptor,
  AudioMixTelemetrySnapshot,
  AudioMixTransportEvent,
  AudioMixVolumeRoute,
  AudioQualitySettings,
  DownlinkAudioRoutingDirective,
  E2EEConfig,
  E2EEKeyDerivation,
  ExternalE2EEKeyProviderLike,
  LiveKitAudioPublishDefaults,
  LiveKitByteStreamReaderLike,
  LiveKitEventHandler,
  LiveKitExtendedSnapshot,
  LiveKitLocalAudioTrackLike,
  LiveKitLocalParticipantLike,
  LiveKitParticipantLike,
  LiveKitRemoteAudioTrackLike,
  LiveKitRemoteVideoTrackLike,
  LiveKitRoomConnectOptions,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LiveKitRoomOptions,
  LiveKitTextStreamReaderLike,
  LiveKitTrackLike,
  LiveKitTrackPublicationLike,
  LiveKitTransportTiming,
  LiveKitWebVoiceTransportOptions,
  LocalSpeakingStateInput,
  PostVADAGCConfig,
  PostVADAGCFrameInput,
  PostVADAGCFrameResult,
  PostVADAGCState,
  RemoteVideoTrackInfo,
  RTCStatsReportLike,
  ScreenSharePublishOptions,
  SplitStreamRoomConnectParams,
  SplitStreamRoomState,
  SplitStreamRoomStatus,
  StreamAudioMixSettings,
  ValidatedE2EEMetadata,
  VideoQoSSnapshot,
  WebAudioContextLike,
  WebAudioGainNodeLike,
  WebAudioMixSettings,
  WebAudioNodeLike,
  WebAudioPannerNodeLike,
} from "./livekit-transport.ts";

export {
  DualRoomServerLoopbackEngine,
  INITIAL_LOOPBACK_STATE,
  LOOPBACK_DEFAULT_GAIN,
  LOOPBACK_MAX_GAIN,
  LOOPBACK_MIN_GAIN,
  WebAudioLocalLoopbackEngine,
  clampLoopbackGain,
  getServerLoopbackDisabledReason,
  redactLoopbackSession,
} from "./loopback.ts";
export type {
  CreateLoopbackSessionRequest,
  LocalLoopbackAudioContextLike,
  LocalLoopbackDeps,
  LocalLoopbackGainNodeLike,
  LocalLoopbackSourceNodeLike,
  LocalLoopbackStreamLike,
  LocalLoopbackTrackLike,
  LoopbackMode,
  LoopbackSessionResponse,
  LoopbackStateSnapshot,
  LoopbackTelemetry,
} from "./loopback.ts";

export {
  ALLOWED_LIVE_VIDEO_MIME_TYPES,
  ATTACHMENT_ID_PATTERN,
  ATTACHMENT_UPLOAD_LIMITS,
  BoundedAttachmentObjectUrlCache,
  DEFAULT_ATTACHMENT_CACHE_MAX_BYTES,
  DEFAULT_ATTACHMENT_CACHE_MAX_ENTRIES,
  DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS,
  EagerOriginalDownloadQueue,
  GALLERY_MAX_ZOOM,
  GALLERY_MIN_ZOOM,
  GALLERY_ZOOM_STEP,
  IDLE_ORIGINAL_DOWNLOAD_STATE,
  MAX_LIVE_VIDEO_BYTES,
  MAX_LIVE_VIDEO_DURATION_MS,
  buildAttachmentCacheKey,
  buildJpegQualitySchedule,
  clampGalleryZoom,
  collectNewestFirstAttachmentIds,
  compressImageBlob,
  computeScaledDimensions,
  detectAnimatedGif,
  evaluateQuickLookOpenGate,
  extensionForAttachmentMime,
  formatAttachmentBytes,
  formatAttachmentDimensions,
  formatOriginalDownloadAriaLabel,
  formatRetentionDuration,
  generateClientMessageUuid,
  getExpiredMediaCopy,
  isAllowedAttachmentMimeType,
  isAllowedLiveVideoMimeType,
  isAttachmentExpiredError,
  isHdrAttachment,
  isLivePhotoAttachment,
  isValidAttachmentId,
  isValidReactionEmoji,
  MAX_REACTION_EMOJI_BYTES,
  MAX_REACTIONS_PER_MESSAGE,
  normalizeCacheServerUrl,
  normalizeMimeType,
  QUICK_REACTION_EMOJIS,
  redactSecretsFromError,
  replaceFilenameExtension,
  resolveLivePhotoAudioPolicy,
  sanitizeOriginalDownloadError,
  sanitizeReactionSummaries,
  sanitizeUploadFilename,
  selectCompressionPlan,
  stepGalleryIndex,
  validateAttachmentIds,
} from "./attachments.ts";
export type {
  AllowedAttachmentMimeType,
  AllowedLiveVideoMimeType,
  Attachment,
  AttachmentCacheScope,
  AttachmentDownloadResult,
  AttachmentUploadLimits,
  AttachmentVariant,
  BoundedAttachmentObjectUrlCacheOptions,
  CachedAttachmentObjectUrlEntry,
  ChannelMessageDTO,
  CompressedImageResult,
  CompressionPlan,
  EagerOriginalDownloadQueueOptions,
  ExpiredMediaCopy,
  ImageCompressionBitmapLike,
  ImageCompressionDeps,
  LivePhotoAudioPolicy,
  LivePhotoAudioPolicyInput,
  MessageDeleteResponse,
  MessageMutationResponse,
  MessageReactionResponse,
  MessageReactionsUpdatedPayload,
  OriginalDownloadLoader,
  OriginalDownloadState,
  OriginalDownloadStateChange,
  QuickLookOpenGate,
  ReactionSummary,
  SendChannelMessageRequest,
  UpdateMessageRequest,
} from "./attachments.ts";

/**
 * Lazily mounts the Vite + Preact web client UI into `container` without
 * introducing runtime Preact or LiveKit imports into zero-dependency Node entrypoints.
 */
export async function mountMumboWebApp(container: HTMLElement): Promise<() => void> {
  const mod = await import("./app/mount.tsx");
  return mod.mountMumboWebApp(container);
}
