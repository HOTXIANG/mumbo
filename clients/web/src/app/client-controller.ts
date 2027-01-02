/**
 * Framework-agnostic browser controller coordinating Mumbo control-plane API,
 * SSE public event stream, LiveKit voice transport, deterministic session
 * controller, chat streams, QoS polling, toasts, and optional MCP debug bridge.
 */

import {
  ATTACHMENT_UPLOAD_LIMITS,
  BoundedAttachmentObjectUrlCache,
  DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS,
  DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE,
  DIRECT_MESSAGE_SIGN_IN_REQUIRED_REASON,
  EagerOriginalDownloadQueue,
  MumboAPIClient,
  MumboAPIError,
  MumboEventStreamClient,
  MumboWebClientMCPBridge,
  MUMBO_REALTIME_TOPICS,
  MUMBO_STREAM_LIMITS,
  buildAttachmentCacheKey,
  clampBitrateBps,
  collectNewestFirstAttachmentIds,
  compressImageBlob,
  generateClientMessageUuid,
  isAllowedAttachmentMimeType,
  isAllowedLiveVideoMimeType,
  isAttachmentExpiredError,
  isDirectMessageAccountRequiredError,
  isAudioMixEndpointUnavailableError,
  isMixerServiceIdentity,
  isStreamNotSplitError,
  isValidAttachmentId,
  isValidAudioMixSpeakerKey,
  isValidReactionEmoji,
  mapAccountAuthErrorMessage,
  redactMediaErrorMessage,
  redactSecretsFromError,
  resolveLocalSpeakingState,
  sanitizeUploadFilename,
  validateAttachmentIds,
} from "../index.ts";
import type {
  AccountAuthMode,
  AttachmentDownloadResult,
  AttachmentVariant,
  AuthMeResponse,
  AuthSessionRequest,
  AuthUser,
  Channel,
  DownlinkAudioMode,
  JoinTokenResponse,
  LiveKitExtendedSnapshot,
  LiveKitRoomFactory,
  LiveKitWebVoiceTransport,
  LiveStream,
  LiveStreamPreset,
  LiveStreamTokenRole,
  MediaNodeSummary,
  MediaQoSSnapshot,
  MumboTextMessagePayload,
  OriginalDownloadState,
  PresenceParticipant,
  PublicEvent,
  ScreenSharePreset,
  SplitStreamRoomState,
  UpdateChannelRequest,
  VideoQoSSnapshot,
} from "../index.ts";
import {
  DualRoomServerLoopbackEngine,
  INITIAL_LOOPBACK_STATE,
  WebAudioLocalLoopbackEngine,
  clampLoopbackGain,
  getServerLoopbackDisabledReason,
} from "../loopback.ts";
import type { LoopbackMode, LoopbackStateSnapshot } from "../loopback.ts";
import {
  MumboWebSessionController,
  buildMumboInviteUrl,
  parseMumboInviteUrl,
} from "../session.ts";
import type { WebTransmitMode, WebVoiceSessionSnapshot } from "../session.ts";
import {
  CHAT_OPTIMISTIC_TIMEOUT_MS,
  DEFAULT_MAX_CONCURRENT_STREAMS,
  DEFAULT_MIXER_TRACKS,
  CHANNEL_SWITCH_PROGRESS,
  INITIAL_CHANNEL_SWITCH_STATE,
  INITIAL_DOWNLINK_AUDIO_MIX_STATE,
  INITIAL_WEB_APP_STATE,
  REMOTE_USER_FX_CATALOG,
  SERVER_MIX_VOLUME_MAX,
  TOAST_CHAT_DURATION_MS,
  TOAST_SYSTEM_DURATION_MS,
  applyOptimisticReactionToggle,
  applyPublicEvent,
  applyReactionUpdatedEvent,
  applyReadCursorUpdatedEvent,
  applyTypingUpdatedEvent,
  areChannelSwitchStatesEqual,
  areSpeakingStatesEqual,
  buildAccountSummary,
  buildHistorySenderNames,
  buildLegacyTypingNamesByChannel,
  clampSilenceHoldMs,
  clampVadThresholds,
  clearTypingForMessage,
  clearMessageTokenCache,
  clearPersistedAuthSession,
  dedupeAndMergeMessages,
  describeMoveError,
  detectPreferredLocale,
  dtoToChatMessageEntry,
  formatLiveStreamError,
  getActiveLiveStreams,
  getChannelMaxConcurrentStreams,
  getMessageActionsLabels,
  getMessageEditLabels,
  getUploadedAttachmentIds,
  hasInFlightPendingAttachments,
  isAuthTokenExpiringSoon,
  isInternalUserId,
  isLocalMicPreviewStructuralChange,
  isMessageDeletableByUser,
  isMessageEditableByUser,
  isSignedInToAccount,
  isSystemDefaultDeviceId,
  isUnchangedMessageEdit,
  loadAudioPreferences,
  loadPersistedAuthSession,
  loadPersistedParticipantAudioMap,
  mergeChannelReadCursors,
  mergeReadReceiptMetadata,
  nextTypingExpiryMs,
  normalizePreconnectServerUrl,
  preferredDisplayLabel,
  pruneExpiredTyping,
  resolveDirectReactionPeerIdentity,
  resolveEffectiveLocalIdentity,
  resolveSelectedDeviceId,
  sanitizeIdentity,
  sanitizeSwitchErrorMessage,
  saveAudioPreferences,
  saveMentionPreferences,
  savePersistedAuthSession,
  savePersistedParticipantAudioMap,
  shouldAdvanceReadCursor,
  shouldFallbackToAdminMove,
  snapParticipantVolumeGain,
  snapVolumeGain,
  wipeEphemeralWhipSession,
  extractMentionsFromBody,
  isMessageMentioningUser,
  loadMentionPreferences,
  sortDirectConversations,
  upsertDirectConversationFromMessage,
} from "./state.ts";
import type {
  MessageDeleteResult,
  MessageEditResult,
  MessageReactionResult,
} from "./state.ts";
import { sanitizeMentionIdentities, sanitizeReactionSummaries } from "../attachments.ts";
import { TypingComposerEmitter } from "./imessage.ts";
import type { TypingStopReason, TypingTarget } from "./imessage.ts";
import type {
  AccountSummary,
  AudioPreferencesState,
  ChannelSwitchState,
  ChatMessageEntry,
  EphemeralWhipSession,
  GoLiveTab,
  LiveChannelConfig,
  LocalMicPreviewState,
  MixerTrackId,
  MixerTrackState,
  ParticipantAudioPreference,
  PendingAttachmentState,
  PreconnectAuthMode,
  PreconnectServerStatus,
  PreferencesTab,
  RemoteUserFxKind,
  RemoteUserFxPlugin,
  SpeakingStateSnapshot,
  StorageLike,
  ThemePreference,
  ToastActionKind,
  ToastNotice,
  ToastTone,
  WebAppViewState,
  WorkspacePage,
} from "./state.ts";
import { LocalMicPreviewController } from "./local-mic-preview.ts";
import type { LocalMicPreviewDeps } from "./local-mic-preview.ts";
import { AudioMixCoordinator } from "./audio-mix-coordinator.ts";
import type { AudioMixTimerScheduler } from "./audio-mix-coordinator.ts";
import {
  DEFAULT_AUTO_CHECK_INTERVAL_MS,
  checkForWebUpdate,
  createInitialWebUpdateState,
  getRuntimeWebVersion,
  isValidUpdateChannel,
  loadUpdatePreferences,
  parseSemVer,
  saveUpdatePreferences,
  shouldRunAutoUpdateCheck,
  validateCustomManifestUrl,
} from "../update-checker.ts";
import type {
  UpdateChannel,
  UpdatePreferences,
  WebUpdateCheckResult,
  WebUpdateCheckState,
} from "../update-checker.ts";

export const PREFERENCES_AUDIO_LEASE = "preferences:audio";
export const AUDIO_MIXER_LEASE = "audio-mixer";

export interface MumboWebClientControllerOptions {
  transport: LiveKitWebVoiceTransport;
  roomFactory?: LiveKitRoomFactory;
  fetchImpl?: typeof fetch;
  attachMcpBridge?: boolean;
  initialHref?: string;
  localMicPreview?: LocalMicPreviewController;
  localMicPreviewDeps?: LocalMicPreviewDeps;
  storage?: StorageLike | null;
  sessionStorage?: StorageLike | null;
  createObjectUrl?: (blob: Blob) => string;
  revokeObjectUrl?: (url: string) => void;
  attachmentCacheMaxBytes?: number;
  attachmentCacheMaxEntries?: number;
  maxConcurrentEagerDownloads?: number;
  readCursorDebounceMs?: number;
  serverRttPollIntervalMs?: number;
  preconnectStatusPollIntervalMs?: number;
  probeTimeoutMs?: number;
  preconnectRecoveryCooldownMs?: number;
  nowMs?: () => number;
  updateFetchImpl?: typeof fetch;
  currentWebVersion?: string;
  reloadPage?: () => void;
  updateNow?: () => Date;
  updateCheckIntervalMs?: number;
  audioMixTiming?: {
    scheduler?: AudioMixTimerScheduler;
    volumeDebounceMs?: number;
    speakerAckTimeoutMs?: number;
    modeSwitchTimeoutMs?: number;
    mixTrackMissingGraceMs?: number;
    ackPollIntervalMs?: number;
  };
}

export interface MoveParticipantResult {
  ok: boolean;
  mode?: "self_join" | "acl_move" | "admin_move";
  passwordRequired?: boolean;
  invalidPassword?: boolean;
  error?: string;
  stale?: boolean;
}

export interface JoinTimingDiagnostics {
  serverConnectMs?: number;
  tokenMintMs?: number;
  serverAclMs?: number;
  serverConflictMs?: number;
  serverMintMs?: number;
  roomConnectMs?: number;
  micPublishMs?: number;
  timeToEnterMs?: number;
  totalReadyMs?: number;
}

export interface AccountLoginCredentials {
  username: string;
  password: string;
  displayName?: string;
  keepSignedIn?: boolean;
}

export interface ConnectToServerOptions {
  /**
   * Optional explicit auto-join target (e.g. saved, invite, or root channel).
   * When set, `connectToServer()` starts a best-effort speculative token fetch
   * without touching the microphone; cold-start idle browsing omits this.
   */
  autoJoinChannelId?: string | null;
  /**
   * Optional pre-connect account credentials (`mode: "local_login"`).
   * Authenticated before any speculative join token, channel list, or join call.
   */
  accountCredentials?: AccountLoginCredentials;
}

const SPECULATIVE_TOKEN_TTL_MS = 10_000;

interface SpeculativeTokenEntry {
  serverConnectGen: number;
  channelId: string;
  identity: string;
  displayName: string;
  bearerToken: string | null;
  preferredAudioMixMode: DownlinkAudioMode;
  createdAtMs: number;
  promise: Promise<JoinTokenResponse | null>;
}

export const DEFAULT_READ_CURSOR_DEBOUNCE_MS = 350;
export const CHANNEL_SWITCH_IDLE_RESET_MS = 280;
export const POST_JOIN_REFRESH_DEFER_MS = 280;
export const PRECONNECT_STATUS_DEBOUNCE_MS = 350;
export const PRECONNECT_STATUS_POLL_INTERVAL_MS = 30_000;
export const PRECONNECT_STATUS_RATE_LIMIT_BACKOFF_MS = 60_000;
export const SERVER_RTT_POLL_INTERVAL_MS = 1_000;
export const SERVER_RTT_PROBE_TIMEOUT_MS = 2_500;
export const PRECONNECT_RECOVERY_STATUS_COOLDOWN_MS = 5_000;

function isAbortError(err: unknown): boolean {
  return (
    typeof err === "object" &&
    err !== null &&
    "name" in err &&
    (err as { name?: unknown }).name === "AbortError"
  );
}

interface ActiveAuthSession {
  user: AuthUser;
  accessToken: string;
  accessExpiresAt: string;
  refreshToken: string;
  refreshExpiresAt: string;
  familyId: string;
  authMethod: string;
  canonicalServerUrl: string;
}

export class MumboWebClientController {
  private readonly transport: LiveKitWebVoiceTransport;
  private readonly session: MumboWebSessionController;
  private readonly fetchImpl: typeof fetch;
  private readonly updateFetchImpl: typeof fetch;
  private readonly reloadPage: () => void;
  private readonly updateNow: () => Date;
  private readonly updateCheckIntervalMs: number;
  private readonly mcpBridge: MumboWebClientMCPBridge;
  private readonly localLoopback: WebAudioLocalLoopbackEngine;
  private readonly serverLoopback: DualRoomServerLoopbackEngine | null;
  private readonly localMicPreview: LocalMicPreviewController;
  private readonly storage: StorageLike | null | undefined;
  private readonly sessionStorage: StorageLike | null | undefined;
  private readonly listeners = new Set<(state: WebAppViewState) => void>();
  private readonly micPreviewListeners = new Set<(preview: LocalMicPreviewState) => void>();
  private readonly speakingListeners = new Set<(speaking: SpeakingStateSnapshot) => void>();
  private readonly serverRttListeners = new Set<(rttMs: number | null) => void>();
  private readonly channelSwitchListeners = new Set<(sw: ChannelSwitchState) => void>();
  private readonly serverRttPollIntervalMs: number;
  private readonly preconnectStatusPollIntervalMs: number;
  private readonly probeTimeoutMs: number;
  private readonly preconnectRecoveryCooldownMs: number;
  private readonly nowMs: () => number;
  private readonly rttNowMs: () => number;
  private lastEmittedSpeakingState: SpeakingStateSnapshot = {
    activeSpeakerIds: [],
    isLocalSpeaking: false,
    localGateOpen: false,
  };
  private readonly toastTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly pendingChatTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly unregisterStreamHandlers: Array<() => void> = [];
  private readonly createObjectUrl: (blob: Blob) => string;
  private readonly revokeObjectUrl: (url: string) => void;
  private readonly attachmentCache: BoundedAttachmentObjectUrlCache;
  private readonly originalDownloadQueue: EagerOriginalDownloadQueue;
  private readonly unsubOriginalDownloads: () => void;
  private attachmentEpoch = 0;
  private readonly pendingUploadBlobs = new Map<
    string,
    { blob: Blob; filename: string; channelId: string }
  >();
  private readonly canceledPendingIds = new Set<string>();
  private readonly inflightAttachmentLoads = new Map<string, Promise<string | null>>();
  private readonly liveVideoConsumerCounts = new Map<string, number>();
  private readonly prefetchedDimensionsById = new Map<string, { width: number; height: number }>();
  private readonly userAvatarCache = new Map<
    string,
    { objectUrl: string | null; eTag: string | null; notFound: boolean; knownETag: string | null }
  >();
  private readonly inflightUserAvatarLoads = new Map<string, Promise<string | null>>();
  private readonly channelReadDebounceTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly directReadDebounceTimers = new Map<string, ReturnType<typeof setTimeout>>();
  private readonly lastReportedChannelCursorByChannel = new Map<
    string,
    { last_read_message_id: string; last_read_seq?: number }
  >();
  private readonly lastReportedDirectCursorByPeer = new Map<
    string,
    { last_read_message_id: string; last_read_seq?: number }
  >();
  private readonly readCursorDebounceMs: number;

  private api: MumboAPIClient | null = null;
  private activeJoinToken: string | null = null;
  private activeJoinTokenIdentity: string | null = null;
  /** Active auth session; persisted strictly to `sessionStorage` only when opted in (never `localStorage`, never raw passwords). */
  private activeAuthSession: ActiveAuthSession | null = null;
  private guestIdentityBeforeSignIn: string | null = null;
  private authOperationGeneration = 0;
  private sessionPersistenceGen = 0;
  private adminBearerToken: string | null = null;
  private activeEventStreamToken: string | null = null;
  private eventStream: MumboEventStreamClient | null = null;
  private sessionScopeGeneration = 0;
  private eventSequenceApplied = 0;
  private directConversationsMutationGeneration = 0;
  private state: WebAppViewState = {
    ...INITIAL_WEB_APP_STATE,
    readCursorsByChannel: {},
    directReadCursorsByPeer: {},
    directPeerReceiptsByPeer: {},
    unreadCountByChannel: {},
    mentionUnreadCountByChannel: {},
    unreadCountByPeer: {},
    directMessagesByPeer: {},
    directConversations: [],
    activeDirectPeer: null,
    activeDirectPeerDisplayName: null,
    directSectionCollapsed: false,
    ignoredIdentities: [],
    notifyChatMention: true,
    typingParticipantsByChannel: {},
    typingByChannel: {},
    typingByDirectPeer: {},
    attachmentsById: {},
    originalDownloadStatesById: {},
    attachmentCacheEpoch: 0,
    pendingAttachmentsByChannel: {},
    audioPrefs: { ...INITIAL_WEB_APP_STATE.audioPrefs },
    localMicPreview: { ...INITIAL_WEB_APP_STATE.localMicPreview, inputDevices: [], outputDevices: [] },
    mixerTracks: DEFAULT_MIXER_TRACKS.map((t) => ({ ...t })),
  };
  private rawActiveSpeakerIds: string[] = [];
  private disposed = false;
  private serverConnectGen = 0;
  private channelSwitchGen = 0;
  private sessionConnectClaimGen = 0;
  private channelSwitchAbort: AbortController | null = null;
  private channelSwitchResetTimer: ReturnType<typeof setTimeout> | null = null;
  private channelSwitchProgressTimer: ReturnType<typeof setInterval> | null = null;
  private postJoinRefreshTimer: ReturnType<typeof setTimeout> | null = null;
  private loopbackGen = 0;
  private nextToastId = 1;
  private nextMsgSeq = 1;
  private nextAttachmentSeq = 1;
  private unsubSession?: () => void;
  private unsubExtended?: () => void;
  private unsubMicPreview?: () => void;
  private unsubVideoTracks?: () => void;
  private unsubSplitStream?: () => void;
  private unsubAudioMixEvents?: () => void;
  private unloadHandler?: () => void;
  private readonly audioMixCoordinator: AudioMixCoordinator;
  private nextRemoteFxSeq = 1;
  private liveRefreshGen = 0;
  private splitStreamGen = 0;
  private activeLiveTokenRole: LiveStreamTokenRole | null = null;
  private joinTiming: JoinTimingDiagnostics | null = null;
  private speculativeToken: SpeculativeTokenEntry | null = null;
  private typingExpiryTimer: ReturnType<typeof setTimeout> | null = null;
  private updateCheckAbort: AbortController | null = null;
  private updateCheckGen = 0;
  private deferredUpdateTimer: ReturnType<typeof setTimeout> | null = null;
  private periodicUpdateTimer: ReturnType<typeof setInterval> | null = null;
  private updateSchedulerStarted = false;
  private preconnectPollingActive = false;
  private preconnectProbeGen = 0;
  private preconnectHealthProbeGen = 0;
  private preconnectStatusLoopGen = 0;
  private preconnectHealthLoopGen = 0;
  private preconnectDebounceTimer: ReturnType<typeof setTimeout> | null = null;
  private preconnectStatusTimer: ReturnType<typeof setTimeout> | null = null;
  private preconnectHealthTimer: ReturnType<typeof setTimeout> | null = null;
  private preconnectAbort: AbortController | null = null;
  private preconnectHealthAbort: AbortController | null = null;
  private preconnectInflightStatusUrl: string | null = null;
  private preconnectInflightHealthUrl: string | null = null;
  private preconnectLastAttemptAtMs: number | null = null;
  private preconnectBackoffUrl: string | null = null;
  private preconnectBackoffUntilMs = 0;
  private readonly preconnectRecoveryCooldownByUrl = new Map<string, number>();
  private readonly preconnectPendingRecoveryUrls = new Set<string>();
  private serverRttLoopGen = 0;
  private serverRttTimer: ReturnType<typeof setTimeout> | null = null;
  private serverRttAbort: AbortController | null = null;
  private serverRttInflight = false;
  private visibilityChangeHandler?: () => void;
  private readonly typingEmitter: TypingComposerEmitter;

  constructor(options: MumboWebClientControllerOptions) {
    this.typingEmitter = new TypingComposerEmitter({
      onEmit: (target, isTyping) => {
        this.dispatchComposerTyping(target, isTyping);
      },
    });
    this.transport = options.transport;
    this.session = new MumboWebSessionController(this.transport, {
      onMediaPublishError: (safeMessage) => {
        if (!this.disposed) {
          this.pushToast("error", "Microphone error", safeMessage);
        }
      },
    });
    this.fetchImpl = options.fetchImpl ?? ((input, init) => globalThis.fetch(input, init));
    this.updateFetchImpl = options.updateFetchImpl ?? this.fetchImpl;
    this.reloadPage =
      options.reloadPage ??
      (() => {
        if (typeof window !== "undefined" && typeof window.location?.reload === "function") {
          window.location.reload();
        }
      });
    this.updateNow = options.updateNow ?? (() => new Date());
    this.updateCheckIntervalMs =
      typeof options.updateCheckIntervalMs === "number" &&
      Number.isFinite(options.updateCheckIntervalMs) &&
      options.updateCheckIntervalMs > 0
        ? options.updateCheckIntervalMs
        : DEFAULT_AUTO_CHECK_INTERVAL_MS;
    this.readCursorDebounceMs = options.readCursorDebounceMs ?? DEFAULT_READ_CURSOR_DEBOUNCE_MS;
    this.serverRttPollIntervalMs =
      typeof options.serverRttPollIntervalMs === "number" &&
      Number.isFinite(options.serverRttPollIntervalMs) &&
      options.serverRttPollIntervalMs >= 0
        ? options.serverRttPollIntervalMs
        : SERVER_RTT_POLL_INTERVAL_MS;
    this.preconnectStatusPollIntervalMs =
      typeof options.preconnectStatusPollIntervalMs === "number" &&
      Number.isFinite(options.preconnectStatusPollIntervalMs) &&
      options.preconnectStatusPollIntervalMs >= 0
        ? options.preconnectStatusPollIntervalMs
        : PRECONNECT_STATUS_POLL_INTERVAL_MS;
    this.probeTimeoutMs =
      typeof options.probeTimeoutMs === "number" &&
      Number.isFinite(options.probeTimeoutMs) &&
      options.probeTimeoutMs > 0
        ? options.probeTimeoutMs
        : SERVER_RTT_PROBE_TIMEOUT_MS;
    this.preconnectRecoveryCooldownMs =
      typeof options.preconnectRecoveryCooldownMs === "number" &&
      Number.isFinite(options.preconnectRecoveryCooldownMs) &&
      options.preconnectRecoveryCooldownMs >= 0
        ? options.preconnectRecoveryCooldownMs
        : PRECONNECT_RECOVERY_STATUS_COOLDOWN_MS;
    this.nowMs = options.nowMs ?? (() => Date.now());
    this.rttNowMs =
      options.nowMs ??
      (() =>
        typeof performance !== "undefined" && typeof performance.now === "function"
          ? performance.now()
          : Date.now());
    this.createObjectUrl =
      options.createObjectUrl ??
      ((blob: Blob) => {
        if (typeof URL !== "undefined" && typeof URL.createObjectURL === "function") {
          return URL.createObjectURL(blob);
        }
        return "";
      });
    this.revokeObjectUrl =
      options.revokeObjectUrl ??
      ((url: string) => {
        if (typeof URL !== "undefined" && typeof URL.revokeObjectURL === "function") {
          URL.revokeObjectURL(url);
        }
      });
    this.attachmentCache = new BoundedAttachmentObjectUrlCache({
      maxBytes: options.attachmentCacheMaxBytes,
      maxEntries: options.attachmentCacheMaxEntries,
      revokeObjectUrl: this.revokeObjectUrl,
      onEvict: (entry) => {
        if (entry.variant === "original") {
          this.originalDownloadQueue.handleCacheEviction(entry.attachmentId, entry.objectUrl);
        }
      },
    });
    this.originalDownloadQueue = new EagerOriginalDownloadQueue({
      maxConcurrent:
        options.maxConcurrentEagerDownloads ?? DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS,
      getCachedUrl: (attachmentId) => {
        if (!isValidAttachmentId(attachmentId)) return null;
        return (
          this.attachmentCache.get({
            serverUrl: this.state.serverUrl,
            identity: this.effectiveLocalIdentity(),
            attachmentId,
            variant: "original",
          })?.objectUrl ?? null
        );
      },
    });
    this.unsubOriginalDownloads = this.originalDownloadQueue.subscribe((change) => {
      if (this.disposed) return;
      const current = this.state.originalDownloadStatesById;
      const existing = current[change.attachmentId];
      if (change.state.status === "idle") {
        if (!existing) return;
        const next = { ...current };
        delete next[change.attachmentId];
        this.patch({ originalDownloadStatesById: next });
        return;
      }
      if (
        existing &&
        existing.status === change.state.status &&
        (existing.status !== "ready" ||
          (change.state.status === "ready" && existing.objectUrl === change.state.objectUrl)) &&
        (existing.status !== "failed" ||
          (change.state.status === "failed" &&
            existing.errorMessage === change.state.errorMessage))
      ) {
        return;
      }
      this.patch({
        originalDownloadStatesById: {
          ...current,
          [change.attachmentId]: change.state,
        },
      });
    });
    this.mcpBridge = new MumboWebClientMCPBridge({ platform: "web" });
    this.localLoopback = new WebAudioLocalLoopbackEngine();
    this.storage = options.storage;
    this.sessionStorage = options.sessionStorage;
    const initialAudioPrefs = loadAudioPreferences(this.storage);
    const initialMentionPrefs = loadMentionPreferences(this.storage);
    const initialUpdatePrefs = loadUpdatePreferences(this.storage);
    const initialWebVersion =
      options.currentWebVersion && parseSemVer(options.currentWebVersion)
        ? options.currentWebVersion
        : getRuntimeWebVersion();
    this.state = {
      ...this.state,
      audioPrefs: initialAudioPrefs,
      audioMix: {
        ...INITIAL_DOWNLINK_AUDIO_MIX_STATE,
        preferredMode: initialAudioPrefs.downlinkAudioMode,
      },
      notifyChatMention: initialMentionPrefs.notifyChatMention,
      ignoredIdentities: initialMentionPrefs.ignoredIdentities,
      update: createInitialWebUpdateState(initialWebVersion, initialUpdatePrefs),
    };
    this.audioMixCoordinator = new AudioMixCoordinator({
      scheduler: options.audioMixTiming?.scheduler,
      volumeDebounceMs: options.audioMixTiming?.volumeDebounceMs,
      speakerAckTimeoutMs: options.audioMixTiming?.speakerAckTimeoutMs,
      modeSwitchTimeoutMs: options.audioMixTiming?.modeSwitchTimeoutMs,
      mixTrackMissingGraceMs: options.audioMixTiming?.mixTrackMissingGraceMs,
      ackPollIntervalMs: options.audioMixTiming?.ackPollIntervalMs,
      serverSync: {
        getPreferences: async (channelId) => {
          const api = this.api;
          const token = this.activeJoinToken;
          if (!api || !token) return null;
          try {
            return await api.getAudioMixPreferences(channelId, token);
          } catch (err) {
            if (isAudioMixEndpointUnavailableError(err)) return null;
            throw err;
          }
        },
        putPreferences: async (channelId, update) => {
          const api = this.api;
          const token = this.activeJoinToken;
          if (!api || !token) return null;
          try {
            return await api.putAudioMixPreferences(channelId, update, token);
          } catch (err) {
            if (isAudioMixEndpointUnavailableError(err)) return null;
            throw err;
          }
        },
        deletePreferences: async (channelId) => {
          const api = this.api;
          const token = this.activeJoinToken;
          if (!api || !token) return null;
          try {
            return await api.deleteAudioMixPreferences(channelId, token);
          } catch (err) {
            if (isAudioMixEndpointUnavailableError(err)) return null;
            throw err;
          }
        },
      },
      transportDriver: {
        applyDownlinkAudioRouting: (directive) =>
          this.transport.applyDownlinkAudioRouting?.(directive),
        prepareLocalFoldUnsubscribe: (identity) =>
          this.transport.prepareLocalFoldUnsubscribe?.(identity) ?? Promise.resolve(),
      },
      onStateChange: (audioMix) => {
        if (!this.disposed) {
          this.patch({ audioMix });
        }
      },
    });
    this.audioMixCoordinator.setDisconnectedPreferenceState({
      userPreferredMode: initialAudioPrefs.downlinkAudioMode,
    });
    this.transport.setGlobalOutputVolume?.(initialAudioPrefs.outputVolume);
    this.localMicPreview =
      options.localMicPreview ?? new LocalMicPreviewController(options.localMicPreviewDeps);
    this.localMicPreview.setInputGain(initialAudioPrefs.inputGain);
    this.localMicPreview.setVadThresholds({
      lower: initialAudioPrefs.vadLowerThreshold,
      upper: initialAudioPrefs.vadUpperThreshold,
      holdMs: initialAudioPrefs.vadSilenceHoldMs,
    });
    if (initialAudioPrefs.inputDeviceId) {
      void this.localMicPreview.setInputDeviceId(initialAudioPrefs.inputDeviceId);
    }
    this.transport.setInputDeviceId?.(initialAudioPrefs.inputDeviceId);
    void this.transport.setAudioQuality?.({
      targetBitrateBps: initialAudioPrefs.audioBitrateBps,
      hiResAudioEnabled: initialAudioPrefs.hiResAudioEnabled,
      autoGainControlEnabled: initialAudioPrefs.autoGainControlEnabled,
    });
    this.serverLoopback = options.roomFactory
      ? new DualRoomServerLoopbackEngine(options.roomFactory, (telemetry) => {
          if (this.state.loopback.mode === "server") {
            this.patchLoopback({ telemetry });
          }
        })
      : null;
    if (typeof window !== "undefined" && typeof window.addEventListener === "function") {
      this.unloadHandler = () => {
        this.wipeEphemeralWhipSession();
        void this.stopLoopback();
        void this.localMicPreview.stopAll();
      };
      window.addEventListener("pagehide", this.unloadHandler);
      window.addEventListener("beforeunload", this.unloadHandler);
    }
    if (typeof document !== "undefined" && typeof document.addEventListener === "function") {
      this.visibilityChangeHandler = () => {
        this.handleVisibilityChange();
      };
      document.addEventListener("visibilitychange", this.visibilityChangeHandler);
    }

    if (options.attachMcpBridge) {
      this.mcpBridge.attachGlobalDebugBridge();
    }

    const href = options.initialHref ?? (typeof window !== "undefined" ? window.location.href : "");
    if (href) {
      const invite = parseMumboInviteUrl(href);
      if (invite) {
        this.state = {
          ...this.state,
          serverUrl: invite.server,
          inviteChannelId: invite.channel,
          inviteChannelName: invite.name ?? null,
          selectedChannelId: invite.channel,
        };
      }
    }
    this.hydrateSavedSessionForCurrentServer();

    this.unsubSession = this.session.subscribe((snap) => {
      this.handleSessionSnapshot(snap);
    });
    this.unsubExtended = this.transport.subscribeExtended((ext) => {
      this.handleExtendedSnapshot(ext);
    });
    if (typeof this.transport.subscribeAudioMixEvents === "function") {
      this.unsubAudioMixEvents = this.transport.subscribeAudioMixEvents((ev) => {
        if (!this.disposed) {
          this.audioMixCoordinator.handleTransportEvent(ev);
        }
      });
    }
    if (typeof this.transport.subscribeVideoTracks === "function") {
      this.unsubVideoTracks = this.transport.subscribeVideoTracks(() => {
        this.syncVideoQosAndAutoWatch();
      });
    }
    if (typeof this.transport.subscribeSplitStreamState === "function") {
      this.unsubSplitStream = this.transport.subscribeSplitStreamState(
        (splitSnap: SplitStreamRoomState) => {
          if (this.disposed) return;
          // Ignore stale secondary room callbacks when not joined to a split channel.
          if (
            !this.state.isStreamRoomSplit ||
            this.state.joinedChannelId === null ||
            this.state.connectionState.status !== "connected"
          ) {
            return;
          }
          if (splitSnap.channel_id && splitSnap.channel_id !== this.state.joinedChannelId) {
            return;
          }
          const redactedErr = splitSnap.error_message
            ? redactMediaErrorMessage(splitSnap.error_message, [this.activeJoinToken])
            : null;
          if (splitSnap.status === "disconnected" || splitSnap.status === "failed") {
            this.activeLiveTokenRole = null;
          }
          this.patch({
            splitStreamStatus: splitSnap.status,
            splitStreamError: splitSnap.status === "failed" ? redactedErr : null,
            ...(splitSnap.stream_node_id ? { activeStreamNodeId: splitSnap.stream_node_id } : {}),
            ...(splitSnap.stream_node_region
              ? { activeStreamNodeRegion: splitSnap.stream_node_region }
              : {}),
            ...(splitSnap.room_name ? { activeLiveRoomName: splitSnap.room_name } : {}),
          });
        },
      );
    }
    this.unsubMicPreview = this.localMicPreview.subscribe((preview) => {
      const prevPreview = this.state.localMicPreview;
      let nextAudioPrefs = this.state.audioPrefs;
      let prefsChanged = false;
      if (
        preview.inputDevices.length > 0 &&
        nextAudioPrefs.inputDeviceId !== null &&
        resolveSelectedDeviceId(nextAudioPrefs.inputDeviceId, preview.inputDevices) === null
      ) {
        nextAudioPrefs = { ...nextAudioPrefs, inputDeviceId: null };
        prefsChanged = true;
        this.transport.setInputDeviceId?.(null);
      }
      if (
        preview.outputDevices.length > 0 &&
        nextAudioPrefs.outputDeviceId !== null &&
        resolveSelectedDeviceId(nextAudioPrefs.outputDeviceId, preview.outputDevices) === null
      ) {
        nextAudioPrefs = { ...nextAudioPrefs, outputDeviceId: null };
        prefsChanged = true;
      }

      const structuralChanged =
        prefsChanged || isLocalMicPreviewStructuralChange(prevPreview, preview);
      if (structuralChanged) {
        if (prefsChanged) {
          saveAudioPreferences(nextAudioPrefs, this.storage);
          this.patch({ localMicPreview: preview, audioPrefs: nextAudioPrefs });
        } else {
          this.patch({ localMicPreview: preview });
        }
      } else {
        // High-frequency rms/peak/level tick: keep controller.getState() fresh
        // without notifying App root / ChatPane subscribers.
        this.state = { ...this.state, localMicPreview: preview };
      }

      for (const listener of this.micPreviewListeners) {
        listener(preview);
      }
    });
  }

  getState(): WebAppViewState {
    return this.state;
  }

  getSessionScopeGeneration(): number {
    return this.sessionScopeGeneration;
  }

  getLocalMicPreviewState(): LocalMicPreviewState {
    return this.state.localMicPreview;
  }

  subscribeLocalMicPreview(listener: (preview: LocalMicPreviewState) => void): () => void {
    this.micPreviewListeners.add(listener);
    listener(this.state.localMicPreview);
    return () => {
      this.micPreviewListeners.delete(listener);
    };
  }

  getSpeakingState(): SpeakingStateSnapshot {
    return {
      activeSpeakerIds: this.state.activeSpeakerIds,
      isLocalSpeaking: this.state.isLocalSpeaking,
      localGateOpen: this.state.localGateOpen,
    };
  }

  subscribeSpeakingState(listener: (speaking: SpeakingStateSnapshot) => void): () => void {
    this.speakingListeners.add(listener);
    listener(this.getSpeakingState());
    return () => {
      this.speakingListeners.delete(listener);
    };
  }

  getServerRttMs(): number | null {
    return this.state.serverRttMs;
  }

  subscribeServerRtt(listener: (rttMs: number | null) => void): () => void {
    this.serverRttListeners.add(listener);
    listener(this.state.serverRttMs);
    return () => {
      this.serverRttListeners.delete(listener);
    };
  }

  getChannelSwitchState(): ChannelSwitchState {
    return this.state.channelSwitch;
  }

  subscribeChannelSwitch(listener: (sw: ChannelSwitchState) => void): () => void {
    this.channelSwitchListeners.add(listener);
    listener(this.state.channelSwitch);
    return () => {
      this.channelSwitchListeners.delete(listener);
    };
  }

  private emitServerRtt(rttMs: number | null): void {
    if (Object.is(this.state.serverRttMs, rttMs)) return;
    // High-frequency 1 Hz RTT tick: update backing state silently without
    // notifying top-level controller.subscribe listeners.
    this.state = { ...this.state, serverRttMs: rttMs };
    for (const listener of this.serverRttListeners) {
      listener(rttMs);
    }
  }

  get lastJoinTiming(): JoinTimingDiagnostics | null {
    return this.getLastJoinTiming();
  }

  getLastJoinTiming(): JoinTimingDiagnostics | null {
    if (!this.joinTiming) return null;
    const out: JoinTimingDiagnostics = { ...this.joinTiming };
    const transportTiming = this.transport.getLastTimingSnapshot?.();
    if (
      transportTiming &&
      typeof transportTiming.roomConnectMs === "number" &&
      Number.isFinite(transportTiming.roomConnectMs) &&
      transportTiming.roomConnectMs >= 0
    ) {
      out.roomConnectMs = transportTiming.roomConnectMs;
    }
    if (
      transportTiming &&
      typeof transportTiming.micPublishMs === "number" &&
      Number.isFinite(transportTiming.micPublishMs) &&
      transportTiming.micPublishMs >= 0
    ) {
      out.micPublishMs = transportTiming.micPublishMs;
    }
    return out;
  }

  subscribe(listener: (state: WebAppViewState) => void): () => void {
    this.listeners.add(listener);
    listener(this.state);
    return () => {
      this.listeners.delete(listener);
    };
  }

  handleQoSUpdate(snapshot: MediaQoSSnapshot): void {
    this.mcpBridge.setMediaQoS(snapshot);
    this.patch({ qos: snapshot, connectionQuality: snapshot.connection_quality });
  }

  setTheme(theme: ThemePreference): void {
    this.patch({ theme });
  }

  openAccountAuthModal(initialMode?: AccountAuthMode): void {
    this.patch({
      accountAuthModalOpen: true,
      accountAuthInitialMode: initialMode ?? null,
    });
  }

  closeAccountAuthModal(): void {
    if (!this.state.accountAuthModalOpen && this.state.accountAuthInitialMode === null) return;
    this.patch({
      accountAuthModalOpen: false,
      accountAuthInitialMode: null,
    });
  }

  private canonicalAuthServerKey(rawUrl: string): string {
    return normalizePreconnectServerUrl(rawUrl) ?? rawUrl.trim().replace(/\/+$/, "").toLowerCase();
  }

  private loadPersistedSessionForUrl(canonicalServerUrl: string): ActiveAuthSession | null {
    const saved = loadPersistedAuthSession(canonicalServerUrl, this.sessionStorage);
    if (!saved) return null;
    return {
      user: saved.user,
      accessToken: saved.access_token,
      accessExpiresAt: saved.access_expires_at,
      refreshToken: saved.refresh_token,
      refreshExpiresAt: saved.refresh_expires_at,
      familyId: saved.family_id,
      authMethod: saved.auth_method,
      canonicalServerUrl: saved.canonical_server_url,
    };
  }

  private persistSessionIfAllowed(
    session: ActiveAuthSession,
    expectedPersistGen: number,
  ): boolean {
    if (
      this.disposed ||
      expectedPersistGen !== this.sessionPersistenceGen ||
      !this.state.keepSignedInThisSession ||
      this.isGuestAuthSession(session)
    ) {
      return false;
    }
    return savePersistedAuthSession(
      {
        canonical_server_url: session.canonicalServerUrl,
        user: session.user,
        access_token: session.accessToken,
        access_expires_at: session.accessExpiresAt,
        refresh_token: session.refreshToken,
        refresh_expires_at: session.refreshExpiresAt,
        family_id: session.familyId,
        auth_method: session.authMethod,
      },
      this.sessionStorage,
    );
  }

  private hydrateSavedSessionForCurrentServer(): void {
    const canonicalServerUrl = this.canonicalAuthServerKey(this.state.serverUrl);
    const saved = canonicalServerUrl ? this.loadPersistedSessionForUrl(canonicalServerUrl) : null;
    const summary = saved ? buildAccountSummary(saved.user, saved.authMethod) : null;
    this.state = {
      ...this.state,
      restoredAccountSummary: summary,
      keepSignedInThisSession: summary !== null,
    };
  }

  setPreconnectAuthMode(mode: PreconnectAuthMode): void {
    if (this.state.preconnectAuthMode === mode) return;
    this.patch({ preconnectAuthMode: mode, serverError: null });
  }

  setKeepSignedInThisSession(enabled: boolean): void {
    const next = Boolean(enabled);
    const persistGen = ++this.sessionPersistenceGen;
    const canonicalServerUrl = this.canonicalAuthServerKey(this.state.serverUrl);
    if (!next) {
      if (canonicalServerUrl) {
        clearPersistedAuthSession(canonicalServerUrl, this.sessionStorage);
      }
      this.patch({
        keepSignedInThisSession: false,
        ...(!this.state.serverConnected ? { restoredAccountSummary: null } : {}),
      });
      return;
    }
    this.patch({ keepSignedInThisSession: true });
    if (this.state.serverConnected) {
      const session = this.getActiveServerScopedAuthSession();
      if (session && !this.isGuestAuthSession(session)) {
        const persisted = this.persistSessionIfAllowed(session, persistGen);
        if (persisted) {
          this.patch({
            restoredAccountSummary: buildAccountSummary(session.user, session.authMethod),
          });
        }
      }
    }
  }

  async connectWithAccount(
    credentials: AccountLoginCredentials,
    rawServerUrl?: string,
    options?: Omit<ConnectToServerOptions, "accountCredentials">,
  ): Promise<boolean> {
    return this.connectToServer(rawServerUrl, {
      ...options,
      accountCredentials: credentials,
    });
  }

  private getActiveServerScopedAuthSession(): ActiveAuthSession | null {
    const session = this.activeAuthSession;
    if (!session) return null;
    if (session.canonicalServerUrl !== this.canonicalAuthServerKey(this.state.serverUrl)) {
      return null;
    }
    return session;
  }

  private isGuestAuthSession(session: ActiveAuthSession): boolean {
    return (
      session.user.provider.trim().toLowerCase() === "guest" ||
      session.authMethod.trim().toLowerCase() === "guest"
    );
  }

  private effectiveLocalIdentity(): string {
    return resolveEffectiveLocalIdentity({
      activeJoinTokenIdentity: this.activeJoinTokenIdentity,
      accountSummary: this.state.accountSummary,
      identity: this.state.identity,
      hasActiveJoinToken: this.activeJoinToken !== null,
    });
  }

  private effectiveLocalDisplayName(): string {
    const summary = this.state.accountSummary;
    if (isSignedInToAccount(summary) && summary) {
      return preferredDisplayLabel({
        displayName: !isInternalUserId(summary.display_name)
          ? summary.display_name
          : this.state.displayName,
        username: summary.username,
        userId: summary.user_id,
        isGuest: false,
      });
    }
    return preferredDisplayLabel({
      displayName: this.state.displayName,
      userId: this.effectiveLocalIdentity() || "local-user",
      isGuest: true,
    });
  }

  private setActiveJoinToken(token: string | null, identity?: string | null): void {
    const normalizedToken = token?.trim() || null;
    const changed = this.activeJoinToken !== normalizedToken;
    this.activeJoinToken = normalizedToken;
    let nextIdentity = this.activeJoinTokenIdentity;
    if (normalizedToken === null) {
      nextIdentity = null;
    } else if (identity !== undefined) {
      nextIdentity = identity?.trim() || null;
    } else if (changed) {
      nextIdentity = null;
    }
    this.activeJoinTokenIdentity = nextIdentity;
    if (this.state.activeJoinTokenIdentity !== nextIdentity) {
      this.patch({ activeJoinTokenIdentity: nextIdentity });
    }
  }

  private clearActiveAuthSession(options?: {
    bumpGeneration?: boolean;
    restoreGuestIdentity?: boolean;
  }): void {
    if (options?.bumpGeneration !== false) {
      this.authOperationGeneration += 1;
    }
    this.activeAuthSession = null;
    const restoredGuestIdentity =
      options?.restoreGuestIdentity && this.guestIdentityBeforeSignIn !== null
        ? this.guestIdentityBeforeSignIn
        : null;
    this.guestIdentityBeforeSignIn = null;
    const partial: Partial<WebAppViewState> = {};
    let needsPatch = false;
    if (this.state.accountSummary !== null) {
      partial.accountSummary = null;
      needsPatch = true;
    }
    if (this.state.directMessageRequiresAccount) {
      partial.directMessageRequiresAccount = false;
      needsPatch = true;
    }
    if (this.state.accountAuthModalOpen || this.state.accountAuthInitialMode !== null) {
      partial.accountAuthModalOpen = false;
      partial.accountAuthInitialMode = null;
      needsPatch = true;
    }
    if (restoredGuestIdentity !== null && this.state.identity !== restoredGuestIdentity) {
      partial.identity = restoredGuestIdentity;
      needsPatch = true;
    }
    if (needsPatch) {
      this.patch(partial);
    }
  }

  /**
   * Authenticates via `POST /api/v1/auth/session` and holds returned tokens strictly in memory.
   * Guarded by `(authOperationGeneration, sessionScopeGeneration, serverUrl, disposed)` so
   * stale responses after server switch, disconnect, logout, or dispose never revive a session.
   * When connected to a channel, immediately re-mints the join token with `Authorization: Bearer`,
   * rebinds SSE/LiveKit, updates `effectiveLocalIdentity`, and reloads DM conversations.
   * If re-mint fails, clears the stale Guest join token binding and never reuses it to refresh DMs.
   */
  async authenticateSession(request: AuthSessionRequest): Promise<AccountSummary> {
    const api = this.api;
    if (!api || !this.state.serverConnected) {
      throw new MumboAPIError(0, "not_connected", "Connect to a Mumbo server first.");
    }
    const expectedAuthGen = ++this.authOperationGeneration;
    const expectedPersistGen = this.sessionPersistenceGen;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const canonicalServerUrl = this.canonicalAuthServerKey(expectedServerUrl);

    const res = await api.createAuthSession(request);
    if (
      this.disposed ||
      expectedAuthGen !== this.authOperationGeneration ||
      expectedScope !== this.sessionScopeGeneration ||
      expectedServerUrl !== this.state.serverUrl ||
      !this.state.serverConnected
    ) {
      throw new MumboAPIError(0, "stale_session", "Session changed before sign-in completed.");
    }

    const summary = buildAccountSummary(res.user, res.auth_method);
    const wasSignedIn = isSignedInToAccount(this.state.accountSummary);
    if (!wasSignedIn && !summary.is_guest && this.guestIdentityBeforeSignIn === null) {
      this.guestIdentityBeforeSignIn = this.state.identity;
    }

    this.activeAuthSession = {
      user: res.user,
      accessToken: res.access_token,
      accessExpiresAt: res.access_expires_at,
      refreshToken: res.refresh_token,
      refreshExpiresAt: res.refresh_expires_at,
      familyId: res.family_id,
      authMethod: res.auth_method,
      canonicalServerUrl,
    };
    const persisted = this.persistSessionIfAllowed(this.activeAuthSession, expectedPersistGen);

    const prevJoinedChannelId = this.state.joinedChannelId;
    const prevJoinToken = this.activeJoinToken;
    const prevJoinTokenIdentity = this.activeJoinTokenIdentity;
    const prevActiveDirectPeer = this.state.activeDirectPeer;
    const prevActiveDirectPeerDisplayName = this.state.activeDirectPeerDisplayName;
    const preservedPeer =
      prevActiveDirectPeer && prevActiveDirectPeer !== res.user.user_id
        ? prevActiveDirectPeer
        : null;
    const preservedPeerName = preservedPeer ? prevActiveDirectPeerDisplayName : null;
    const postAuthScope = ++this.sessionScopeGeneration;
    this.speculativeToken = null;
    this.clearChannelSwitchResetTimer();
    this.clearPostJoinRefreshTimer();
    this.channelSwitchGen += 1;
    this.channelSwitchAbort?.abort();
    this.channelSwitchAbort = null;

    this.clearReadReceiptAndSyncState(false);
    this.patch({
      accountSummary: summary,
      ...(persisted ? { restoredAccountSummary: summary } : {}),
      directMessageRequiresAccount: summary.is_guest
        ? this.state.directMessageRequiresAccount
        : false,
      accountAuthModalOpen: false,
      accountAuthInitialMode: null,
      activeDirectPeer: preservedPeer,
      activeDirectPeerDisplayName: preservedPeerName,
      ...(!summary.is_guest ? { identity: res.user.user_id } : {}),
    });

    const isStillCurrent = () =>
      !this.disposed &&
      expectedAuthGen === this.authOperationGeneration &&
      postAuthScope === this.sessionScopeGeneration &&
      expectedServerUrl === this.state.serverUrl &&
      this.state.serverConnected &&
      this.activeAuthSession?.accessToken === res.access_token;

    if (prevJoinedChannelId) {
      const displayName = summary.is_guest
        ? preferredDisplayLabel({
            displayName: !isInternalUserId(res.user.display_name)
              ? res.user.display_name
              : this.state.displayName,
            username: res.user.username,
            userId: res.user.user_id,
            isGuest: true,
          })
        : preferredDisplayLabel({
            displayName: !isInternalUserId(res.user.display_name)
              ? res.user.display_name
              : this.state.displayName,
            username: res.user.username,
            userId: res.user.user_id,
            isGuest: false,
          });
      let join: JoinTokenResponse;
      try {
        join = await api.requestJoinToken(
          prevJoinedChannelId,
          {
            identity: res.user.user_id,
            display_name: displayName,
            preferred_audio_mix_mode: this.getCurrentPreferredAudioMixMode(),
          },
          res.access_token,
        );
      } catch (err) {
        if (!isStillCurrent()) return summary;
        // Never retain or reuse a stale Guest join token after a failed authenticated re-mint.
        this.audioMixCoordinator.handleRoomDisconnected();
        this.stopEventStream();
        this.clearStreamHandlers();
        this.clearSplitStreamSessionState();
        this.clearAttachmentSessionState(false);
        this.setActiveJoinToken(null);
        this.patch({
          joinedChannelId: null,
          joinedRoomName: null,
          eventStreamState: "closed",
          e2eeEnabled: false,
          activeVoiceNodeId: null,
          activeVoiceNodeRegion: null,
          activeStreamNodeId: null,
          activeStreamNodeRegion: null,
          activeLiveRoomName: null,
          isStreamRoomSplit: false,
          splitStreamStatus: "disconnected",
          splitStreamError: null,
        });
        await this.session.disconnect().catch(() => undefined);
        await this.localMicPreview.resumeFromVoiceCall().catch(() => undefined);
        if (isStillCurrent()) {
          const detail = sanitizeSwitchErrorMessage(
            err instanceof Error ? err.message : "Unable to refresh channel session.",
            [res.access_token, res.refresh_token, prevJoinToken],
          );
          this.pushToast("error", "Channel re-join failed", detail);
        }
        return summary;
      }

      if (!isStillCurrent()) return summary;

      const needsRoomRebind =
        join.token !== prevJoinToken || join.identity !== prevJoinTokenIdentity;
      if (needsRoomRebind) {
        this.clearStreamHandlers();
        await this.cleanupLiveStateForChannelTransition({ stopScreenShare: true });
        if (!isStillCurrent()) return summary;
        this.configureAudioMixForJoin(join);
        this.registerChatStreamHandlers(join.channel_id);
        try {
          await this.session.connect(join);
        } catch (err) {
          this.audioMixCoordinator.handleRoomDisconnected();
          if (!isStillCurrent()) {
            await this.session.disconnect().catch(() => undefined);
            return summary;
          }
          this.stopEventStream();
          this.clearStreamHandlers();
          this.clearSplitStreamSessionState();
          this.clearAttachmentSessionState(false);
          this.setActiveJoinToken(null);
          this.patch({
            joinedChannelId: null,
            joinedRoomName: null,
            eventStreamState: "closed",
            e2eeEnabled: false,
            activeVoiceNodeId: null,
            activeVoiceNodeRegion: null,
            activeStreamNodeId: null,
            activeStreamNodeRegion: null,
            activeLiveRoomName: null,
            isStreamRoomSplit: false,
            splitStreamStatus: "disconnected",
            splitStreamError: null,
          });
          await this.localMicPreview.resumeFromVoiceCall().catch(() => undefined);
          const detail = sanitizeSwitchErrorMessage(
            err instanceof Error ? err.message : "Unable to reconnect voice session.",
            [res.access_token, res.refresh_token, prevJoinToken, join.token],
          );
          this.pushToast("error", "Voice reconnect failed", detail);
          return summary;
        }
        if (!isStillCurrent()) {
          this.audioMixCoordinator.handleRoomDisconnected();
          await this.session.disconnect().catch(() => undefined);
          return summary;
        }
      }

      this.clearAttachmentSessionState(false);
      this.setActiveJoinToken(join.token, join.identity);
      this.hydrateAudioMixAfterJoin(join);
      const isSplit = Boolean(join.stream_split);
      this.patch({
        joinedChannelId: join.channel_id,
        joinedRoomName: join.room_name,
        e2eeEnabled: Boolean(join.e2ee_enabled),
        activeVoiceNodeId: join.voice_node_id?.trim() || null,
        activeVoiceNodeRegion: join.voice_node_region?.trim() || null,
        activeStreamNodeId: join.stream_node_id?.trim() || null,
        activeStreamNodeRegion: join.stream_node_region?.trim() || null,
        activeLiveRoomName: isSplit
          ? join.live_room_name?.trim() || `mumbo-live-${join.channel_id}`
          : null,
        isStreamRoomSplit: isSplit,
        splitStreamStatus: "disconnected",
        splitStreamError: null,
        ...(!summary.is_guest ? { identity: join.identity } : {}),
      });
      this.startEventStream(expectedServerUrl, join.token);
      void this.refreshDirectConversations();
      if (preservedPeer) {
        void this.loadDirectMessages(preservedPeer);
      }
      void this.loadChannelHistory(join.channel_id);
      void this.refreshChannelReadCursors(join.channel_id);
      void this.refreshServerData();
    } else {
      this.setActiveJoinToken(null);
      void this.refreshServerData();
    }

    if (isStillCurrent()) {
      this.pushToast("success", "Signed in", summary.display_name);
    }
    return summary;
  }

  /**
   * Validates the in-memory access token via `GET /api/v1/auth/me` with generation,
   * server URL, and token guards so stale results never resurrect a cleared session.
   */
  async verifyAuthSession(): Promise<AuthMeResponse | null> {
    const api = this.api;
    const session = this.getActiveServerScopedAuthSession();
    if (!api || !session || !this.state.serverConnected) return null;
    const expectedAuthGen = ++this.authOperationGeneration;
    const expectedPersistGen = this.sessionPersistenceGen;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedAccessToken = session.accessToken;
    try {
      const me = await api.getAuthMe(expectedAccessToken);
      if (
        this.disposed ||
        expectedAuthGen !== this.authOperationGeneration ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        this.activeAuthSession?.accessToken !== expectedAccessToken
      ) {
        return null;
      }
      const nextSession: ActiveAuthSession = {
        ...session,
        user: me.user,
        accessExpiresAt: me.access_expires_at,
        familyId: me.family_id,
        authMethod: me.auth_method,
      };
      this.activeAuthSession = nextSession;
      const summary = buildAccountSummary(me.user, me.auth_method);
      const persisted = this.persistSessionIfAllowed(nextSession, expectedPersistGen);
      this.patch({
        accountSummary: summary,
        ...(persisted ? { restoredAccountSummary: summary } : {}),
      });
      return me;
    } catch (err) {
      if (
        this.disposed ||
        expectedAuthGen !== this.authOperationGeneration ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        this.activeAuthSession?.accessToken !== expectedAccessToken
      ) {
        return null;
      }
      if (err instanceof MumboAPIError && (err.status === 401 || err.status === 403)) {
        clearPersistedAuthSession(session.canonicalServerUrl, this.sessionStorage);
        this.clearActiveAuthSession({ bumpGeneration: false, restoreGuestIdentity: true });
        this.patch({ restoredAccountSummary: null, keepSignedInThisSession: false });
      }
      return null;
    }
  }

  /**
   * Rotates the in-memory auth session via `POST /api/v1/auth/refresh` with generation,
   * server URL, and refresh-token guards.
   */
  async refreshAuthSession(): Promise<AccountSummary | null> {
    const api = this.api;
    const session = this.getActiveServerScopedAuthSession();
    if (!api || !session || !this.state.serverConnected) return null;
    const expectedAuthGen = ++this.authOperationGeneration;
    const expectedPersistGen = this.sessionPersistenceGen;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedRefreshToken = session.refreshToken;
    const canonicalServerUrl = session.canonicalServerUrl;
    try {
      const res = await api.refreshAuthSession({ refresh_token: expectedRefreshToken });
      if (
        this.disposed ||
        expectedAuthGen !== this.authOperationGeneration ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        this.activeAuthSession?.refreshToken !== expectedRefreshToken
      ) {
        return null;
      }
      const nextSession: ActiveAuthSession = {
        user: res.user,
        accessToken: res.access_token,
        accessExpiresAt: res.access_expires_at,
        refreshToken: res.refresh_token,
        refreshExpiresAt: res.refresh_expires_at,
        familyId: res.family_id,
        authMethod: res.auth_method,
        canonicalServerUrl,
      };
      this.activeAuthSession = nextSession;
      const persisted = this.persistSessionIfAllowed(nextSession, expectedPersistGen);
      const summary = buildAccountSummary(res.user, res.auth_method);
      this.patch({
        accountSummary: summary,
        ...(persisted ? { restoredAccountSummary: summary } : {}),
      });
      return summary;
    } catch (err) {
      if (
        this.disposed ||
        expectedAuthGen !== this.authOperationGeneration ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        this.activeAuthSession?.refreshToken !== expectedRefreshToken
      ) {
        return null;
      }
      if (err instanceof MumboAPIError && (err.status === 401 || err.status === 403)) {
        clearPersistedAuthSession(canonicalServerUrl, this.sessionStorage);
        this.clearActiveAuthSession({ bumpGeneration: false, restoreGuestIdentity: true });
        this.patch({ restoredAccountSummary: null, keepSignedInThisSession: false });
      }
      return null;
    }
  }

  /**
   * Signs out immediately in memory (bumping generations to discard any in-flight auth/refresh),
   * calls `POST /api/v1/auth/logout` best-effort with captured tokens, disconnects any active
   * account voice session, and restores the prior Guest identity so subsequent Guest joins do
   * not send a reserved `usr_...` identifier.
   */
  async logoutAuthSession(): Promise<void> {
    const serverUrl = this.state.serverUrl;
    const canonicalServerUrl = this.canonicalAuthServerKey(serverUrl);
    const storedSession = canonicalServerUrl
      ? this.loadPersistedSessionForUrl(canonicalServerUrl)
      : null;
    const api = this.api;
    const session = this.activeAuthSession ?? storedSession;
    const hadVoiceChannel = this.state.joinedChannelId !== null;
    const wasServerConnected = this.state.serverConnected;
    const wasServerConnecting = this.state.serverConnecting;
    const expectedAuthGen = ++this.authOperationGeneration;
    this.sessionPersistenceGen += 1;
    this.sessionScopeGeneration += 1;
    if (wasServerConnecting) {
      this.serverConnectGen += 1;
    }
    this.speculativeToken = null;
    this.clearChannelSwitchResetTimer();
    this.clearPostJoinRefreshTimer();
    const hadInflightVoiceConnect = this.sessionConnectClaimGen !== 0;
    this.channelSwitchGen += 1;
    this.sessionConnectClaimGen = 0;
    this.channelSwitchAbort?.abort();
    this.channelSwitchAbort = null;

    if (canonicalServerUrl) {
      clearPersistedAuthSession(canonicalServerUrl, this.sessionStorage);
    }

    if (wasServerConnecting && !wasServerConnected) {
      this.api = null;
    }

    this.stopEventStream();
    this.clearAllTyping(true);
    this.clearReadReceiptAndSyncState(false);
    this.clearAttachmentSessionState(false);
    this.setActiveJoinToken(null);
    this.clearActiveAuthSession({ bumpGeneration: false, restoreGuestIdentity: true });
    this.patch({
      restoredAccountSummary: null,
      keepSignedInThisSession: false,
      ...(wasServerConnecting ? { serverConnecting: false } : {}),
    });
    if (wasServerConnecting && !wasServerConnected) {
      this.startPreconnectStatusPolling({ immediate: false });
    }

    this.audioMixCoordinator.handleRoomDisconnected();
    if (hadVoiceChannel || hadInflightVoiceConnect) {
      await this.stopLoopback();
      await this.cleanupLiveStateForChannelTransition({ stopScreenShare: true });
      await this.teardownSplitStreamRoom();
      this.clearStreamHandlers();
      try {
        await this.session.disconnect();
      } catch {
        // Ignore teardown errors during logout.
      }
      this.mcpBridge.setMediaQoS(null);
      this.rawActiveSpeakerIds = [];
      this.patch({
        joinedChannelId: null,
        joinedRoomName: null,
        eventStreamState: "closed",
        channelSwitch: {
          ...INITIAL_CHANNEL_SWITCH_STATE,
          generation: this.channelSwitchGen,
        },
        e2eeEnabled: false,
        qos: null,
        connectionQuality: "unknown",
        activeSpeakerIds: [],
        isLocalSpeaking: false,
        localGateOpen: false,
        isRecording: false,
        activeVoiceNodeId: null,
        activeVoiceNodeRegion: null,
        activeStreamNodeId: null,
        activeStreamNodeRegion: null,
        activeLiveRoomName: null,
        isStreamRoomSplit: false,
        splitStreamStatus: "disconnected",
        splitStreamError: null,
      });
      await this.localMicPreview.resumeFromVoiceCall().catch(() => undefined);
    }

    const revokeApi =
      api ??
      (session &&
      (session.canonicalServerUrl.startsWith("http://") ||
        session.canonicalServerUrl.startsWith("https://"))
        ? new MumboAPIClient(session.canonicalServerUrl, this.fetchImpl)
        : null);
    if (revokeApi && session) {
      await revokeApi
        .logoutAuthSession(
          session.refreshToken ? { refresh_token: session.refreshToken } : {},
          session.accessToken,
        )
        .catch(() => undefined);
    }

    if (
      !this.disposed &&
      expectedAuthGen === this.authOperationGeneration &&
      this.state.serverUrl === serverUrl
    ) {
      if (wasServerConnected && this.state.serverConnected) {
        if (hadVoiceChannel && serverUrl) {
          this.startEventStream(serverUrl, null);
        }
        this.pushToast("info", "Signed out");
      } else if (session) {
        this.pushToast("info", "Signed out");
      }
    }
  }

  openPreferences(tab: PreferencesTab = "general"): void {
    this.patch({ preferencesOpen: true, preferencesTab: tab });
    this.syncLocalMicPreviewLeases();
    if (tab === "audio") {
      void this.localMicPreview.refreshDevices();
    }
  }

  closePreferences(): void {
    this.patch({ preferencesOpen: false });
    this.syncLocalMicPreviewLeases();
  }

  setPreferencesTab(tab: PreferencesTab): void {
    if (this.state.preferencesTab === tab) return;
    this.patch({ preferencesTab: tab });
    this.syncLocalMicPreviewLeases();
    if (tab === "audio" && this.state.preferencesOpen) {
      void this.localMicPreview.refreshDevices();
    }
  }

  private persistUpdatePreferences(next: WebUpdateCheckState): void {
    const prefs: UpdatePreferences = {
      channel: next.channel,
      autoCheckEnabled: next.autoCheckEnabled,
      customManifestUrl: next.customManifestUrl,
      dismissedVersion: next.dismissedVersion,
      lastCheckedAt: next.lastCheckedAt,
    };
    saveUpdatePreferences(prefs, this.storage);
  }

  private patchUpdate(partial: Partial<WebUpdateCheckState>): WebUpdateCheckState {
    const next: WebUpdateCheckState = {
      ...this.state.update,
      ...partial,
    };
    this.patch({ update: next });
    return next;
  }

  private startPeriodicUpdateChecks(): void {
    this.stopPeriodicUpdateChecks();
    if (this.disposed || !this.state.update.autoCheckEnabled) return;
    this.periodicUpdateTimer = setInterval(() => {
      if (this.disposed || !this.state.update.autoCheckEnabled) {
        this.stopPeriodicUpdateChecks();
        return;
      }
      void this.checkForUpdatesIfStale();
    }, this.updateCheckIntervalMs);
  }

  private stopPeriodicUpdateChecks(): void {
    if (this.periodicUpdateTimer !== null) {
      clearInterval(this.periodicUpdateTimer);
      this.periodicUpdateTimer = null;
    }
  }

  scheduleDeferredUpdateCheck(delayMs = 1500): void {
    if (this.disposed) return;
    this.updateSchedulerStarted = true;
    if (!this.state.update.autoCheckEnabled) return;
    this.startPeriodicUpdateChecks();
    if (this.deferredUpdateTimer !== null) {
      clearTimeout(this.deferredUpdateTimer);
    }
    const safeDelay = Math.max(0, Math.floor(delayMs));
    this.deferredUpdateTimer = setTimeout(() => {
      this.deferredUpdateTimer = null;
      if (this.disposed || !this.state.update.autoCheckEnabled) return;
      void this.checkForUpdates();
    }, safeDelay);
  }

  async checkForUpdatesIfStale(): Promise<WebUpdateCheckResult | null> {
    if (this.disposed) return null;
    if (
      !shouldRunAutoUpdateCheck(
        this.state.update,
        this.updateNow().getTime(),
        this.updateCheckIntervalMs,
      )
    ) {
      return null;
    }
    return this.checkForUpdates();
  }

  async checkForUpdates(): Promise<WebUpdateCheckResult> {
    if (this.deferredUpdateTimer !== null) {
      clearTimeout(this.deferredUpdateTimer);
      this.deferredUpdateTimer = null;
    }
    this.updateCheckAbort?.abort();
    const abortController = new AbortController();
    this.updateCheckAbort = abortController;
    const gen = ++this.updateCheckGen;

    const current = this.state.update;
    this.patchUpdate({ status: "checking", errorMessage: null });

    const result = await checkForWebUpdate({
      currentVersion: current.currentVersion,
      channel: current.channel,
      customManifestUrl: current.customManifestUrl,
      fetchImpl: this.updateFetchImpl,
      signal: abortController.signal,
      now: this.updateNow,
    });

    if (this.disposed || gen !== this.updateCheckGen) {
      return result;
    }
    if (this.updateCheckAbort === abortController) {
      this.updateCheckAbort = null;
    }

    if (result.status === "available") {
      const next = this.patchUpdate({
        status: "available",
        latestVersion: result.manifest.version,
        latestChannel: result.manifest.channel,
        releaseTag: result.manifest.tag,
        releaseNotesUrl: result.manifest.release_notes_url ?? null,
        releaseNotesMarkdown: result.manifest.release_notes_markdown ?? null,
        minSupportedVersion: result.manifest.min_supported_version ?? null,
        updateRequired: result.updateRequired,
        artifact: result.artifact,
        lastCheckedAt: result.checkedAt,
        errorMessage: null,
      });
      this.persistUpdatePreferences(next);
      return result;
    }

    if (result.status === "up_to_date") {
      const next = this.patchUpdate({
        status: "up_to_date",
        latestVersion: result.manifest.version,
        latestChannel: result.manifest.channel,
        releaseTag: result.manifest.tag,
        releaseNotesUrl: result.manifest.release_notes_url ?? null,
        releaseNotesMarkdown: result.manifest.release_notes_markdown ?? null,
        minSupportedVersion: result.manifest.min_supported_version ?? null,
        updateRequired: false,
        artifact: null,
        lastCheckedAt: result.checkedAt,
        errorMessage: null,
      });
      this.persistUpdatePreferences(next);
      return result;
    }

    const next = this.patchUpdate({
      status: "error",
      lastCheckedAt: result.checkedAt,
      errorMessage: result.errorMessage,
    });
    this.persistUpdatePreferences(next);
    return result;
  }

  setUpdateChannel(channel: UpdateChannel): void {
    if (!isValidUpdateChannel(channel)) return;
    if (this.state.update.channel === channel) return;
    this.updateCheckAbort?.abort();
    this.updateCheckAbort = null;
    this.updateCheckGen += 1;
    const next = this.patchUpdate({
      channel,
      status: "idle",
      latestVersion: null,
      latestChannel: null,
      releaseTag: null,
      releaseNotesUrl: null,
      releaseNotesMarkdown: null,
      minSupportedVersion: null,
      updateRequired: false,
      artifact: null,
      errorMessage: null,
    });
    this.persistUpdatePreferences(next);
  }

  setAutoCheckForUpdates(enabled: boolean): void {
    const next = this.patchUpdate({ autoCheckEnabled: Boolean(enabled) });
    this.persistUpdatePreferences(next);
    if (!next.autoCheckEnabled) {
      if (this.deferredUpdateTimer !== null) {
        clearTimeout(this.deferredUpdateTimer);
        this.deferredUpdateTimer = null;
      }
      this.stopPeriodicUpdateChecks();
    } else if (this.updateSchedulerStarted) {
      this.startPeriodicUpdateChecks();
    }
  }

  setCustomUpdateManifestUrl(
    rawUrl: string,
  ): { ok: true; url: string } | { ok: false; message: string } {
    const validated = validateCustomManifestUrl(rawUrl);
    if (!validated.ok) {
      return validated;
    }
    this.updateCheckAbort?.abort();
    this.updateCheckAbort = null;
    this.updateCheckGen += 1;
    const next = this.patchUpdate({
      customManifestUrl: validated.url,
      status: "idle",
      latestVersion: null,
      latestChannel: null,
      releaseTag: null,
      releaseNotesUrl: null,
      releaseNotesMarkdown: null,
      minSupportedVersion: null,
      updateRequired: false,
      artifact: null,
      errorMessage: null,
    });
    this.persistUpdatePreferences(next);
    return { ok: true, url: validated.url };
  }

  dismissUpdatePrompt(version?: string): void {
    if (this.state.update.updateRequired) return;
    const target = version ?? this.state.update.latestVersion;
    if (!target || !parseSemVer(target)) return;
    const next = this.patchUpdate({ dismissedVersion: target });
    this.persistUpdatePreferences(next);
  }

  clearDismissedUpdateVersion(): void {
    if (this.state.update.dismissedVersion === null) return;
    const next = this.patchUpdate({ dismissedVersion: null });
    this.persistUpdatePreferences(next);
  }

  reloadForUpdate(options: { confirmedActiveCall?: boolean } = {}): boolean {
    const inVoice = this.state.connectionState.status === "connected";
    if (inVoice && options.confirmedActiveCall !== true) {
      return false;
    }
    this.wipeEphemeralWhipSession();
    this.reloadPage();
    return true;
  }

  setWorkspacePage(page: WorkspacePage): void {
    if (this.state.workspacePage === page) return;
    this.patch({ workspacePage: page });
    this.syncLocalMicPreviewLeases();
    if (page === "mixer") {
      void this.localMicPreview.refreshDevices();
    }
  }

  toggleMixerPage(): void {
    this.setWorkspacePage(this.state.workspacePage === "mixer" ? "channels" : "mixer");
  }

  selectMixerTrack(trackId: MixerTrackId): void {
    this.patch({ selectedMixerTrackId: trackId });
  }

  updateMixerTrack(
    trackId: MixerTrackId,
    partial: Partial<Pick<MixerTrackState, "gain" | "muted" | "bypassed">>,
  ): void {
    const mixerTracks = this.state.mixerTracks.map((track) => {
      if (track.id !== trackId) return track;
      return {
        ...track,
        gain: partial.gain !== undefined ? snapVolumeGain(partial.gain) : track.gain,
        muted: partial.muted !== undefined ? partial.muted : track.muted,
        bypassed: partial.bypassed !== undefined ? partial.bypassed : track.bypassed,
      };
    });
    this.patch({ mixerTracks });
  }

  resetMixerTracks(): void {
    this.patch({ mixerTracks: DEFAULT_MIXER_TRACKS.map((t) => ({ ...t })) });
  }

  private updateAudioPrefs(partial: Partial<AudioPreferencesState>): AudioPreferencesState {
    const next: AudioPreferencesState = {
      ...this.state.audioPrefs,
      ...partial,
      vadThresholdScaleVersion: this.state.audioPrefs.vadThresholdScaleVersion,
    };
    saveAudioPreferences(next, this.storage);
    this.patch({ audioPrefs: next });
    return next;
  }

  async setInputDeviceId(deviceId: string | null): Promise<void> {
    const normalized = isSystemDefaultDeviceId(deviceId) ? null : deviceId!.trim();
    this.updateAudioPrefs({ inputDeviceId: normalized });
    this.transport.setInputDeviceId?.(normalized);
    await this.localMicPreview.setInputDeviceId(normalized);
  }

  setOutputDeviceId(deviceId: string | null): void {
    const normalized = isSystemDefaultDeviceId(deviceId) ? null : deviceId!.trim();
    this.updateAudioPrefs({ outputDeviceId: normalized });
  }

  setInputGain(rawGain: number): void {
    const inputGain = snapVolumeGain(rawGain);
    this.localMicPreview.setInputGain(inputGain);
    this.updateAudioPrefs({ inputGain });
  }

  setVadThresholds(rawLower: number, rawUpper: number): void {
    const { lower, upper } = clampVadThresholds(rawLower, rawUpper);
    this.localMicPreview.setVadThresholds({ lower, upper });
    this.updateAudioPrefs({
      vadLowerThreshold: lower,
      vadUpperThreshold: upper,
    });
  }

  setVadSilenceHoldMs(rawMs: number): void {
    const vadSilenceHoldMs = clampSilenceHoldMs(rawMs);
    this.localMicPreview.setVadThresholds({ holdMs: vadSilenceHoldMs });
    this.updateAudioPrefs({ vadSilenceHoldMs });
  }

  setOutputVolume(rawVolume: number): void {
    const outputVolume = snapVolumeGain(rawVolume);
    this.transport.setGlobalOutputVolume?.(outputVolume);
    this.updateAudioPrefs({ outputVolume });
  }

  /**
   * Switches preferred downlink audio mode (`"mixed"` <-> `"direct"`), persists
   * the preference, and triggers live in-room hot-switching via
   * `PUT /api/v1/channels/{id}/audio-mix/preferences` (zero reconnect or token re-mint).
   */
  setDownlinkAudioMode(mode: DownlinkAudioMode): void {
    const normalized: DownlinkAudioMode = mode === "direct" ? "direct" : "mixed";
    this.updateAudioPrefs({ downlinkAudioMode: normalized });
    this.audioMixCoordinator.requestModeSwitch(normalized);
  }

  getCurrentPreferredAudioMixMode(): DownlinkAudioMode {
    return this.state.audioPrefs.downlinkAudioMode === "direct" ? "direct" : "mixed";
  }

  /**
   * Refreshes the active channel join token (`POST /api/v1/channels/{id}/token/refresh`),
   * dynamically reading the latest user `downlinkAudioMode` preference right before issuing
   * the request (never freezing an earlier mode before a timer fires).
   * Aligned with `RefreshTokenRequest`: passes required `identity`, `display_name`,
   * `previous_token` (prior join JWT), and optional account session `access_token` in Bearer.
   */
  async refreshActiveJoinToken(): Promise<JoinTokenResponse | null> {
    const api = this.api;
    const channelId = this.state.joinedChannelId;
    const currentToken = this.activeJoinToken;
    if (!api || !channelId || !currentToken || this.disposed) {
      return null;
    }
    const expectedScope = this.sessionScopeGeneration;
    const preferredMode = this.getCurrentPreferredAudioMixMode();
    const authSession = this.getActiveServerScopedAuthSession();
    const isSignedInAccount = Boolean(authSession && !this.isGuestAuthSession(authSession));
    const accountBearer = authSession?.accessToken ?? null;
    const displayName = isSignedInAccount
      ? preferredDisplayLabel({
          displayName: !isInternalUserId(authSession!.user.display_name)
            ? authSession!.user.display_name
            : this.state.displayName,
          username: authSession!.user.username,
          userId: authSession!.user.user_id,
          isGuest: false,
        })
      : this.effectiveLocalDisplayName();
    const identity = isSignedInAccount
      ? authSession!.user.user_id
      : this.effectiveLocalIdentity() || sanitizeIdentity(displayName);
    let refreshed: JoinTokenResponse;
    try {
      refreshed = await api.refreshJoinToken(
        channelId,
        {
          identity,
          display_name: displayName,
          previous_token: currentToken,
          preferred_audio_mix_mode: preferredMode,
        },
        accountBearer,
      );
    } catch (err) {
      if (err instanceof MumboAPIError && err.status === 404) {
        refreshed = await api.requestJoinToken(
          channelId,
          {
            identity,
            display_name: displayName,
            preferred_audio_mix_mode: preferredMode,
          },
          accountBearer,
        );
      } else {
        throw err;
      }
    }
    if (
      this.disposed ||
      expectedScope !== this.sessionScopeGeneration ||
      this.state.joinedChannelId !== channelId
    ) {
      return null;
    }
    this.setActiveJoinToken(refreshed.token, refreshed.identity);
    if (
      refreshed.e2ee_enabled ||
      (refreshed.e2ee_mode !== undefined && refreshed.e2ee_mode !== "none") ||
      refreshed.audio_mix?.reason === "e2ee"
    ) {
      this.audioMixCoordinator.handleE2EEActivated();
    }
    return refreshed;
  }

  setAudioBitrateBps(rawBps: number): void {
    const audioBitrateBps = clampBitrateBps(rawBps);
    const next = this.updateAudioPrefs({ audioBitrateBps });
    void this.transport.setAudioQuality?.({
      targetBitrateBps: next.audioBitrateBps,
      hiResAudioEnabled: next.hiResAudioEnabled,
      autoGainControlEnabled: next.autoGainControlEnabled,
    });
  }

  setHiResAudioEnabled(enabled: boolean): void {
    const next = this.updateAudioPrefs({ hiResAudioEnabled: Boolean(enabled) });
    void this.transport.setAudioQuality?.({
      targetBitrateBps: next.audioBitrateBps,
      hiResAudioEnabled: next.hiResAudioEnabled,
      autoGainControlEnabled: next.autoGainControlEnabled,
    });
  }

  setAutoGainControlEnabled(enabled: boolean): void {
    const next = this.updateAudioPrefs({ autoGainControlEnabled: Boolean(enabled) });
    void this.transport.setAudioQuality?.({
      targetBitrateBps: next.audioBitrateBps,
      hiResAudioEnabled: next.hiResAudioEnabled,
      autoGainControlEnabled: next.autoGainControlEnabled,
    });
  }

  async refreshAudioDevices(): Promise<void> {
    await this.localMicPreview.refreshDevices();
  }

  /**
   * Updates the post-VAD / post-PTT capture gate state and strictly resolves
   * `isLocalSpeaking` via `resolveLocalSpeakingState(...)`.
   */
  setLocalAudioGateState(params: { isGateOpen?: boolean; isProcessorActive?: boolean }): boolean {
    const localGateOpen = params.isGateOpen ?? this.state.localGateOpen;
    const isLocalProcessorActive = params.isProcessorActive ?? this.state.isLocalProcessorActive;
    // Update local fields before notifying transport so any synchronous extended snapshot sees them.
    this.state = {
      ...this.state,
      localGateOpen,
      isLocalProcessorActive,
    };
    this.transport.setLocalAudioGateState?.({
      isGateOpen: localGateOpen,
      isProcessorActive: isLocalProcessorActive,
      loopbackMode: this.state.loopback.mode,
      transmitMode: this.state.transmitMode,
      isPttPressed: this.state.isPttPressed,
    });
    const isLocalSpeaking = this.computeLocalSpeaking({
      localGateOpen,
      isLocalProcessorActive,
    });
    const activeSpeakerIds = this.filterSpeakersForLocalState(
      this.rawActiveSpeakerIds,
      isLocalSpeaking,
    );
    this.patch({
      localGateOpen,
      isLocalProcessorActive,
      isLocalSpeaking,
      activeSpeakerIds,
    });
    return isLocalSpeaking;
  }

  private shouldAllowMutedMicMonitor(): boolean {
    const wantsPrefsAudio = this.state.preferencesOpen && this.state.preferencesTab === "audio";
    const wantsMixer = this.state.workspacePage === "mixer";
    const mutedOrDeafened = this.state.isMuted || this.state.isDeafened;
    return (
      this.state.connectionState.status === "connected" &&
      mutedOrDeafened &&
      (wantsPrefsAudio || wantsMixer)
    );
  }

  private syncLocalMicPreviewLeases(): void {
    const wantsPrefsAudio = this.state.preferencesOpen && this.state.preferencesTab === "audio";
    const wantsMixer = this.state.workspacePage === "mixer";

    if (wantsPrefsAudio) {
      this.localMicPreview.acquire(PREFERENCES_AUDIO_LEASE);
    } else {
      this.localMicPreview.release(PREFERENCES_AUDIO_LEASE);
    }

    if (wantsMixer) {
      this.localMicPreview.acquire(AUDIO_MIXER_LEASE);
    } else {
      this.localMicPreview.release(AUDIO_MIXER_LEASE);
    }

    void this.localMicPreview.setMutedMonitorAllowed(this.shouldAllowMutedMicMonitor());
  }

  setServerUrl(serverUrl: string): void {
    const prevNormalized = normalizePreconnectServerUrl(this.state.serverUrl);
    const nextNormalized = normalizePreconnectServerUrl(serverUrl);
    const urlChanged = prevNormalized !== nextNormalized;

    if (urlChanged || nextNormalized === null) {
      this.cancelPreconnectProbe();
      if (nextNormalized !== this.preconnectBackoffUrl) {
        this.preconnectBackoffUrl = null;
        this.preconnectBackoffUntilMs = 0;
      }
      this.preconnectLastAttemptAtMs = null;
      const saved =
        !this.state.serverConnected && nextNormalized !== null
          ? this.loadPersistedSessionForUrl(nextNormalized)
          : null;
      const restoredAccountSummary = saved
        ? buildAccountSummary(saved.user, saved.authMethod)
        : null;
      this.patch({
        serverUrl,
        serverError: null,
        preconnectStatus: null,
        ...(!this.state.serverConnected
          ? {
              restoredAccountSummary,
              keepSignedInThisSession: restoredAccountSummary !== null,
            }
          : {}),
      });
    } else {
      this.patch({ serverUrl, serverError: null });
    }

    if (
      !this.disposed &&
      !this.state.serverConnected &&
      !this.state.serverConnecting &&
      !this.isDocumentHidden() &&
      nextNormalized !== null &&
      (urlChanged ||
        (this.state.preconnectStatus === null &&
          this.preconnectInflightStatusUrl !== nextNormalized &&
          this.preconnectInflightHealthUrl !== nextNormalized))
    ) {
      this.schedulePreconnectDebounce();
    }
  }

  private isDocumentHidden(): boolean {
    if (typeof document === "undefined") return false;
    return document.hidden === true || document.visibilityState === "hidden";
  }

  private canPollPreconnect(): boolean {
    return (
      !this.disposed &&
      !this.state.serverConnected &&
      !this.state.serverConnecting &&
      !this.isDocumentHidden()
    );
  }

  private canPollServerRtt(): boolean {
    return (
      !this.disposed &&
      this.state.serverConnected &&
      this.api !== null &&
      normalizePreconnectServerUrl(this.state.serverUrl) !== null &&
      !this.isDocumentHidden()
    );
  }

  private runTimedProbe<T>(
    abort: AbortController,
    work: (signal: AbortSignal) => Promise<T>,
  ): { promise: Promise<T>; isTimedOut: () => boolean; clear: () => void } {
    let timedOut = false;
    let settled = false;
    let timeoutTimer: ReturnType<typeof setTimeout> | null = null;
    const onExternalAbort = () => {
      clear();
    };
    const clear = () => {
      if (timeoutTimer !== null) {
        clearTimeout(timeoutTimer);
        timeoutTimer = null;
      }
      abort.signal.removeEventListener("abort", onExternalAbort);
    };
    if (!abort.signal.aborted) {
      abort.signal.addEventListener("abort", onExternalAbort, { once: true });
    }
    const promise = new Promise<T>((resolve, reject) => {
      if (!abort.signal.aborted) {
        timeoutTimer = setTimeout(() => {
          timeoutTimer = null;
          if (settled || abort.signal.aborted) return;
          timedOut = true;
          abort.abort();
          const err = new Error(`Probe timed out after ${this.probeTimeoutMs}ms`);
          err.name = "TimeoutError";
          reject(err);
        }, this.probeTimeoutMs);
      }

      work(abort.signal).then(
        (value) => {
          settled = true;
          clear();
          resolve(value);
        },
        (err) => {
          settled = true;
          clear();
          reject(err);
        },
      );
    });
    return { promise, isTimedOut: () => timedOut, clear };
  }

  private clearPreconnectStatusTimer(): void {
    if (this.preconnectStatusTimer !== null) {
      clearTimeout(this.preconnectStatusTimer);
      this.preconnectStatusTimer = null;
    }
  }

  private clearPreconnectHealthTimer(): void {
    if (this.preconnectHealthTimer !== null) {
      clearTimeout(this.preconnectHealthTimer);
      this.preconnectHealthTimer = null;
    }
  }

  private cancelPreconnectProbe(): void {
    this.preconnectProbeGen += 1;
    this.preconnectHealthProbeGen += 1;
    this.preconnectStatusLoopGen += 1;
    this.preconnectHealthLoopGen += 1;
    if (this.preconnectDebounceTimer !== null) {
      clearTimeout(this.preconnectDebounceTimer);
      this.preconnectDebounceTimer = null;
    }
    this.clearPreconnectStatusTimer();
    this.clearPreconnectHealthTimer();
    this.preconnectAbort?.abort();
    this.preconnectAbort = null;
    this.preconnectInflightStatusUrl = null;
    this.preconnectHealthAbort?.abort();
    this.preconnectHealthAbort = null;
    this.preconnectInflightHealthUrl = null;
    this.preconnectPendingRecoveryUrls.clear();
  }

  private schedulePreconnectDebounce(): void {
    if (this.preconnectDebounceTimer !== null) {
      clearTimeout(this.preconnectDebounceTimer);
    }
    this.preconnectDebounceTimer = setTimeout(() => {
      this.preconnectDebounceTimer = null;
      void this.refreshPreconnectStatus({ silent: false });
    }, PRECONNECT_STATUS_DEBOUNCE_MS);
  }

  private scheduleNextPreconnectStatusTick(loopGen: number, delayMs: number): void {
    this.clearPreconnectStatusTimer();
    if (
      !this.preconnectPollingActive ||
      loopGen !== this.preconnectStatusLoopGen ||
      !this.canPollPreconnect()
    ) {
      return;
    }
    if (normalizePreconnectServerUrl(this.state.serverUrl) === null) {
      return;
    }
    this.preconnectStatusTimer = setTimeout(() => {
      this.preconnectStatusTimer = null;
      if (
        !this.preconnectPollingActive ||
        loopGen !== this.preconnectStatusLoopGen ||
        !this.canPollPreconnect()
      ) {
        return;
      }
      void this.runPreconnectStatusLoopTick(loopGen);
    }, Math.max(0, delayMs));
  }

  private async runPreconnectStatusLoopTick(loopGen: number): Promise<void> {
    try {
      await this.refreshPreconnectStatus({ silent: true });
    } finally {
      if (
        this.preconnectPollingActive &&
        loopGen === this.preconnectStatusLoopGen &&
        this.canPollPreconnect()
      ) {
        this.scheduleNextPreconnectStatusTick(loopGen, this.preconnectStatusPollIntervalMs);
      }
    }
  }

  private scheduleNextPreconnectHealthTick(loopGen: number, delayMs: number): void {
    this.clearPreconnectHealthTimer();
    if (
      !this.preconnectPollingActive ||
      loopGen !== this.preconnectHealthLoopGen ||
      !this.canPollPreconnect()
    ) {
      return;
    }
    if (normalizePreconnectServerUrl(this.state.serverUrl) === null) {
      return;
    }
    this.preconnectHealthTimer = setTimeout(() => {
      this.preconnectHealthTimer = null;
      if (
        !this.preconnectPollingActive ||
        loopGen !== this.preconnectHealthLoopGen ||
        !this.canPollPreconnect()
      ) {
        return;
      }
      void this.runPreconnectHealthLoopTick(loopGen);
    }, Math.max(0, delayMs));
  }

  private async runPreconnectHealthLoopTick(loopGen: number): Promise<void> {
    try {
      await this.probePreconnectHealthzOnce();
    } finally {
      if (
        this.preconnectPollingActive &&
        loopGen === this.preconnectHealthLoopGen &&
        this.canPollPreconnect()
      ) {
        this.scheduleNextPreconnectHealthTick(loopGen, this.serverRttPollIntervalMs);
      }
    }
  }

  private handleVisibilityChange(): void {
    if (this.disposed) return;
    if (this.isDocumentHidden()) {
      this.stopPreconnectStatusPolling();
      this.stopServerRttPolling();
      return;
    }
    if (this.updateSchedulerStarted) {
      void this.checkForUpdatesIfStale();
    }
    if (this.state.serverConnected) {
      this.startServerRttPolling({ immediate: true });
      return;
    }
    if (this.state.serverConnecting) {
      return;
    }
    const normalizedUrl = normalizePreconnectServerUrl(this.state.serverUrl);
    const now = this.nowMs();
    const elapsedMs =
      this.preconnectLastAttemptAtMs === null ? Number.POSITIVE_INFINITY : now - this.preconnectLastAttemptAtMs;
    const stale =
      elapsedMs >= this.preconnectStatusPollIntervalMs ||
      this.state.preconnectStatus === null ||
      this.state.preconnectStatus.url !== normalizedUrl;
    if (stale) {
      this.startPreconnectStatusPolling({ immediate: true });
    } else {
      const remainingStatusMs = Math.max(0, this.preconnectStatusPollIntervalMs - elapsedMs);
      this.startPreconnectStatusPolling({
        immediate: false,
        immediateHealth: true,
        statusDelayMs: remainingStatusMs,
      });
    }
  }

  startPreconnectStatusPolling(options?: {
    immediate?: boolean;
    immediateHealth?: boolean;
    statusDelayMs?: number;
  }): void {
    if (!this.canPollPreconnect()) {
      return;
    }
    const wasActive = this.preconnectPollingActive;
    this.preconnectPollingActive = true;
    const immediateStatus = options?.immediate !== false;
    const immediateHealth = options?.immediateHealth === true;
    const statusDelayMs = options?.statusDelayMs ?? this.preconnectStatusPollIntervalMs;

    if (
      !wasActive ||
      immediateStatus ||
      (this.preconnectStatusTimer === null && this.preconnectInflightStatusUrl === null)
    ) {
      const statusLoopGen = ++this.preconnectStatusLoopGen;
      if (immediateStatus) {
        void this.runPreconnectStatusLoopTick(statusLoopGen);
      } else {
        this.scheduleNextPreconnectStatusTick(statusLoopGen, statusDelayMs);
      }
    }
    if (
      !wasActive ||
      immediateHealth ||
      (this.preconnectHealthTimer === null && this.preconnectInflightHealthUrl === null)
    ) {
      const healthLoopGen = ++this.preconnectHealthLoopGen;
      if (immediateHealth && !immediateStatus) {
        void this.runPreconnectHealthLoopTick(healthLoopGen);
      } else {
        this.scheduleNextPreconnectHealthTick(healthLoopGen, this.serverRttPollIntervalMs);
      }
    }
  }

  stopPreconnectStatusPolling(): void {
    this.preconnectPollingActive = false;
    this.cancelPreconnectProbe();
  }

  private async probePreconnectHealthzOnce(): Promise<void> {
    if (!this.canPollPreconnect()) {
      return;
    }
    const normalizedUrl = normalizePreconnectServerUrl(this.state.serverUrl);
    if (!normalizedUrl) {
      return;
    }
    // Deduplicate canonical URL: skip redundant /healthz when a /healthz or /api/v1/status
    // request is already in flight for the exact same canonical endpoint.
    if (
      this.preconnectInflightHealthUrl === normalizedUrl ||
      this.preconnectInflightStatusUrl === normalizedUrl
    ) {
      return;
    }

    const gen = ++this.preconnectHealthProbeGen;
    this.preconnectHealthAbort?.abort();
    const abort = new AbortController();
    this.preconnectHealthAbort = abort;
    this.preconnectInflightHealthUrl = normalizedUrl;

    const startMs = this.rttNowMs();
    const timed = this.runTimedProbe(abort, (signal) =>
      new MumboAPIClient(normalizedUrl, this.fetchImpl).probeHealthz(signal),
    );

    try {
      await timed.promise;
      if (
        gen !== this.preconnectHealthProbeGen ||
        abort.signal.aborted ||
        !this.canPollPreconnect() ||
        normalizePreconnectServerUrl(this.state.serverUrl) !== normalizedUrl
      ) {
        return;
      }
      const rttMs = Math.max(0, Math.round(this.rttNowMs() - startMs));
      const now = this.nowMs();
      const prev = this.state.preconnectStatus;
      const sameUrl = prev !== null && prev.url === normalizedUrl;
      const wasFailed = sameUrl && prev.failed === true;
      const keepProbing = sameUrl ? prev.probing : false;
      const backoffActive =
        this.preconnectBackoffUrl === normalizedUrl && now < this.preconnectBackoffUntilMs;

      if (backoffActive) {
        const nextStatus: PreconnectServerStatus = {
          url: normalizedUrl,
          rttMs,
          activeUsers: null,
          maxUsers: null,
          probing: keepProbing,
          failed: true,
          rateLimited: true,
        };
        if (
          !sameUrl ||
          prev.rttMs !== nextStatus.rttMs ||
          prev.activeUsers !== nextStatus.activeUsers ||
          prev.maxUsers !== nextStatus.maxUsers ||
          prev.probing !== nextStatus.probing ||
          prev.failed !== nextStatus.failed ||
          prev.rateLimited !== nextStatus.rateLimited
        ) {
          this.patch({ preconnectStatus: nextStatus });
        }
        return;
      }

      const nextStatus: PreconnectServerStatus = {
        url: normalizedUrl,
        rttMs,
        activeUsers: sameUrl && !prev.failed ? prev.activeUsers : null,
        maxUsers: sameUrl && !prev.failed ? prev.maxUsers : null,
        probing: keepProbing,
        failed: false,
        rateLimited: false,
      };
      if (
        !sameUrl ||
        prev.rttMs !== nextStatus.rttMs ||
        prev.activeUsers !== nextStatus.activeUsers ||
        prev.maxUsers !== nextStatus.maxUsers ||
        prev.probing !== nextStatus.probing ||
        prev.failed !== nextStatus.failed ||
        prev.rateLimited !== nextStatus.rateLimited
      ) {
        this.patch({ preconnectStatus: nextStatus });
      }

      if (wasFailed || this.preconnectPendingRecoveryUrls.has(normalizedUrl)) {
        const lastRecoveryAt = this.preconnectRecoveryCooldownByUrl.get(normalizedUrl);
        if (
          lastRecoveryAt === undefined ||
          now - lastRecoveryAt >= this.preconnectRecoveryCooldownMs
        ) {
          this.preconnectPendingRecoveryUrls.delete(normalizedUrl);
          this.preconnectRecoveryCooldownByUrl.set(normalizedUrl, now);
          if (this.preconnectInflightStatusUrl !== normalizedUrl) {
            void this.refreshPreconnectStatus({ silent: true });
          }
        } else {
          this.preconnectPendingRecoveryUrls.add(normalizedUrl);
        }
      }
    } catch (err) {
      if (
        gen !== this.preconnectHealthProbeGen ||
        !this.canPollPreconnect() ||
        normalizePreconnectServerUrl(this.state.serverUrl) !== normalizedUrl ||
        (!timed.isTimedOut() && (abort.signal.aborted || isAbortError(err)))
      ) {
        return;
      }
      const prev = this.state.preconnectStatus;
      const sameUrl = prev !== null && prev.url === normalizedUrl;
      const keepProbing = sameUrl ? prev.probing : false;
      this.preconnectPendingRecoveryUrls.delete(normalizedUrl);
      const rateLimited =
        err instanceof MumboAPIError && err.status === 429
          ? true
          : this.preconnectBackoffUrl === normalizedUrl &&
            this.nowMs() < this.preconnectBackoffUntilMs;
      const nextStatus: PreconnectServerStatus = {
        url: normalizedUrl,
        rttMs: null,
        activeUsers: null,
        maxUsers: null,
        probing: keepProbing,
        failed: true,
        rateLimited,
      };
      if (
        !sameUrl ||
        prev.rttMs !== nextStatus.rttMs ||
        prev.activeUsers !== nextStatus.activeUsers ||
        prev.maxUsers !== nextStatus.maxUsers ||
        prev.probing !== nextStatus.probing ||
        prev.failed !== nextStatus.failed ||
        prev.rateLimited !== nextStatus.rateLimited
      ) {
        this.patch({ preconnectStatus: nextStatus });
      }
    } finally {
      timed.clear();
      if (this.preconnectHealthAbort === abort) {
        this.preconnectHealthAbort = null;
      }
      if (this.preconnectInflightHealthUrl === normalizedUrl && gen === this.preconnectHealthProbeGen) {
        this.preconnectInflightHealthUrl = null;
      }
    }
  }

  async refreshPreconnectStatus(options?: { force?: boolean; silent?: boolean }): Promise<void> {
    const force = options?.force === true;
    const silent = options?.silent === true && !force;
    if (this.disposed || this.state.serverConnected || this.state.serverConnecting) {
      return;
    }
    if (!force && this.isDocumentHidden()) {
      return;
    }

    const normalizedUrl = normalizePreconnectServerUrl(this.state.serverUrl);
    if (!normalizedUrl) {
      this.cancelPreconnectProbe();
      if (this.state.preconnectStatus !== null) {
        this.patch({ preconnectStatus: null });
      }
      return;
    }

    const now = this.nowMs();
    if (
      !force &&
      this.preconnectBackoffUrl === normalizedUrl &&
      now < this.preconnectBackoffUntilMs
    ) {
      return;
    }
    if (!force && this.preconnectInflightStatusUrl === normalizedUrl) {
      return;
    }

    if (this.preconnectDebounceTimer !== null) {
      clearTimeout(this.preconnectDebounceTimer);
      this.preconnectDebounceTimer = null;
    }

    if (force) {
      this.preconnectPendingRecoveryUrls.delete(normalizedUrl);
      this.preconnectHealthProbeGen += 1;
      this.preconnectHealthAbort?.abort();
      this.preconnectHealthAbort = null;
      this.preconnectInflightHealthUrl = null;
    }

    const gen = ++this.preconnectProbeGen;
    this.preconnectAbort?.abort();
    const abort = new AbortController();
    this.preconnectAbort = abort;
    this.preconnectInflightStatusUrl = normalizedUrl;
    this.preconnectLastAttemptAtMs = now;

    const prev = this.state.preconnectStatus;
    const sameUrl = prev !== null && prev.url === normalizedUrl;
    const hasExistingState = sameUrl && (prev.rttMs !== null || prev.failed === true);
    const shouldShowSpinner = force || !silent || !hasExistingState;

    if (shouldShowSpinner) {
      const nextProbingStatus: PreconnectServerStatus = sameUrl
        ? { ...prev, probing: true }
        : {
            url: normalizedUrl,
            rttMs: null,
            activeUsers: null,
            maxUsers: null,
            probing: true,
            failed: false,
            rateLimited: false,
          };
      this.patch({ preconnectStatus: nextProbingStatus });
    }

    const startMs = this.rttNowMs();
    const timed = this.runTimedProbe(abort, (signal) =>
      new MumboAPIClient(normalizedUrl, this.fetchImpl).getPublicStatus(signal),
    );
    try {
      const status = await timed.promise;
      if (
        gen !== this.preconnectProbeGen ||
        abort.signal.aborted ||
        this.disposed ||
        this.state.serverConnected ||
        this.state.serverConnecting
      ) {
        return;
      }
      const rttMs = Math.max(0, Math.round(this.rttNowMs() - startMs));
      const activeUsers =
        typeof status.active_users === "number" &&
        Number.isFinite(status.active_users) &&
        status.active_users >= 0
          ? Math.floor(status.active_users)
          : null;
      const maxUsers =
        typeof status.max_users === "number" &&
        Number.isFinite(status.max_users) &&
        status.max_users >= 0
          ? Math.floor(status.max_users)
          : null;
      if (this.preconnectBackoffUrl === normalizedUrl) {
        this.preconnectBackoffUrl = null;
        this.preconnectBackoffUntilMs = 0;
      }
      this.preconnectPendingRecoveryUrls.delete(normalizedUrl);
      this.patch({
        preconnectStatus: {
          url: normalizedUrl,
          rttMs,
          activeUsers,
          maxUsers,
          probing: false,
          failed: false,
          rateLimited: false,
        },
      });
    } catch (err) {
      if (
        gen !== this.preconnectProbeGen ||
        this.disposed ||
        this.state.serverConnected ||
        this.state.serverConnecting ||
        (!timed.isTimedOut() && (abort.signal.aborted || isAbortError(err)))
      ) {
        return;
      }
      if (err instanceof MumboAPIError && err.status === 429) {
        const retryAfterMs =
          typeof err.retryAfterSeconds === "number" &&
          Number.isFinite(err.retryAfterSeconds) &&
          err.retryAfterSeconds > 0
            ? Math.max(1_000, Math.min(300_000, Math.round(err.retryAfterSeconds * 1_000)))
            : PRECONNECT_STATUS_RATE_LIMIT_BACKOFF_MS;
        this.preconnectBackoffUrl = normalizedUrl;
        this.preconnectBackoffUntilMs = this.nowMs() + retryAfterMs;
        this.patch({
          preconnectStatus: {
            url: normalizedUrl,
            rttMs: null,
            activeUsers: null,
            maxUsers: null,
            probing: false,
            failed: true,
            rateLimited: true,
          },
        });
        return;
      }
      this.patch({
        preconnectStatus: {
          url: normalizedUrl,
          rttMs: null,
          activeUsers: null,
          maxUsers: null,
          probing: false,
          failed: true,
          rateLimited: false,
        },
      });
    } finally {
      timed.clear();
      if (this.preconnectAbort === abort) {
        this.preconnectAbort = null;
      }
      if (this.preconnectInflightStatusUrl === normalizedUrl && gen === this.preconnectProbeGen) {
        this.preconnectInflightStatusUrl = null;
      }
      if (
        gen === this.preconnectProbeGen &&
        this.preconnectPollingActive &&
        this.canPollPreconnect() &&
        normalizePreconnectServerUrl(this.state.serverUrl) === normalizedUrl
      ) {
        this.scheduleNextPreconnectStatusTick(
          this.preconnectStatusLoopGen,
          this.preconnectStatusPollIntervalMs,
        );
        if (this.preconnectHealthTimer === null && this.preconnectInflightHealthUrl === null) {
          this.scheduleNextPreconnectHealthTick(
            this.preconnectHealthLoopGen,
            this.serverRttPollIntervalMs,
          );
        }
      }
    }
  }

  private startServerRttPolling(options?: { immediate?: boolean }): void {
    this.stopServerRttPolling();
    if (!this.canPollServerRtt()) {
      return;
    }
    const api = this.api!;
    const expectedServerUrl = normalizePreconnectServerUrl(this.state.serverUrl)!;
    const loopGen = ++this.serverRttLoopGen;
    const scopeGen = this.sessionScopeGeneration;
    const connectGen = this.serverConnectGen;
    if (options?.immediate) {
      void this.runServerRttTick(loopGen, scopeGen, connectGen, expectedServerUrl, api);
    } else {
      this.scheduleNextServerRttTick(loopGen, scopeGen, connectGen, expectedServerUrl, api);
    }
  }

  private stopServerRttPolling(): void {
    this.serverRttLoopGen += 1;
    if (this.serverRttTimer !== null) {
      clearTimeout(this.serverRttTimer);
      this.serverRttTimer = null;
    }
    this.serverRttAbort?.abort();
    this.serverRttAbort = null;
    this.serverRttInflight = false;
  }

  private scheduleNextServerRttTick(
    loopGen: number,
    scopeGen: number,
    connectGen: number,
    expectedServerUrl: string,
    api: MumboAPIClient,
  ): void {
    if (this.serverRttTimer !== null) {
      clearTimeout(this.serverRttTimer);
      this.serverRttTimer = null;
    }
    if (
      loopGen !== this.serverRttLoopGen ||
      scopeGen !== this.sessionScopeGeneration ||
      connectGen !== this.serverConnectGen ||
      !this.canPollServerRtt() ||
      this.api !== api ||
      normalizePreconnectServerUrl(this.state.serverUrl) !== expectedServerUrl
    ) {
      return;
    }
    this.serverRttTimer = setTimeout(() => {
      this.serverRttTimer = null;
      void this.runServerRttTick(loopGen, scopeGen, connectGen, expectedServerUrl, api);
    }, this.serverRttPollIntervalMs);
  }

  private async runServerRttTick(
    loopGen: number,
    scopeGen: number,
    connectGen: number,
    expectedServerUrl: string,
    api: MumboAPIClient,
  ): Promise<void> {
    const isStale = () =>
      this.disposed ||
      loopGen !== this.serverRttLoopGen ||
      scopeGen !== this.sessionScopeGeneration ||
      connectGen !== this.serverConnectGen ||
      !this.state.serverConnected ||
      this.api !== api ||
      normalizePreconnectServerUrl(this.state.serverUrl) !== expectedServerUrl ||
      this.isDocumentHidden();

    if (isStale() || this.serverRttInflight) {
      return;
    }

    const abort = new AbortController();
    this.serverRttAbort = abort;
    this.serverRttInflight = true;
    const startMs = this.rttNowMs();
    const timed = this.runTimedProbe(abort, (signal) => api.probeHealthz(signal));
    try {
      await timed.promise;
      if (isStale() || abort.signal.aborted) {
        return;
      }
      const rttMs = Math.max(0, Math.round(this.rttNowMs() - startMs));
      this.emitServerRtt(rttMs);
    } catch (err) {
      if (isStale() || (!timed.isTimedOut() && (abort.signal.aborted || isAbortError(err)))) {
        return;
      }
      this.emitServerRtt(null);
    } finally {
      timed.clear();
      if (this.serverRttAbort === abort) {
        this.serverRttAbort = null;
      }
      if (loopGen === this.serverRttLoopGen) {
        this.serverRttInflight = false;
        if (!isStale()) {
          this.scheduleNextServerRttTick(loopGen, scopeGen, connectGen, expectedServerUrl, api);
        }
      }
    }
  }

  setDisplayName(displayName: string): void {
    this.patch({ displayName, serverError: null });
  }

  setIdentity(identity: string): void {
    const changed = identity !== this.state.identity;
    if (changed) {
      this.sessionScopeGeneration += 1;
      this.clearActiveAuthSession({ bumpGeneration: true, restoreGuestIdentity: false });
      this.stopServerRttPolling();
      this.adminBearerToken = null;
      this.clearReadReceiptAndSyncState(true);
      this.clearAttachmentSessionState(true);
      clearMessageTokenCache();
      if (this.activeEventStreamToken !== null) {
        this.stopEventStream();
      }
      this.patch({ identity, serverError: null, canModerateParticipants: false });
      if (this.state.serverConnected) {
        this.startServerRttPolling({ immediate: false });
      }
      return;
    }
    this.patch({ identity, serverError: null });
  }

  setChannelQuery(channelQuery: string): void {
    this.patch({ channelQuery });
  }

  toggleChannelCollapsed(channelId: string): void {
    const exists = this.state.collapsedChannelIds.includes(channelId);
    const collapsedChannelIds = exists
      ? this.state.collapsedChannelIds.filter((id) => id !== channelId)
      : [...this.state.collapsedChannelIds, channelId];
    this.patch({ collapsedChannelIds });
  }

  setNotifyChatMention(enabled: boolean): void {
    const next = Boolean(enabled);
    if (this.state.notifyChatMention === next) return;
    saveMentionPreferences(
      {
        notifyChatMention: next,
        ignoredIdentities: this.state.ignoredIdentities,
      },
      this.storage,
    );
    this.patch({ notifyChatMention: next });
  }

  setUserIgnored(identity: string, ignored: boolean): void {
    const trimmed = identity.trim();
    const selfId = this.effectiveLocalIdentity();
    if (!trimmed || trimmed === selfId) return;
    const current = new Set(this.state.ignoredIdentities);
    if (ignored) {
      current.add(trimmed);
    } else {
      current.delete(trimmed);
    }
    const next = sanitizeMentionIdentities(Array.from(current), 200);
    saveMentionPreferences(
      {
        notifyChatMention: this.state.notifyChatMention,
        ignoredIdentities: next,
      },
      this.storage,
    );
    this.patch({ ignoredIdentities: next });
  }

  toggleDirectSectionCollapsed(): void {
    this.patch({ directSectionCollapsed: !this.state.directSectionCollapsed });
  }

  openDirectMessage(peerIdentity: string, displayName?: string): void {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) return;
    const selfId = this.effectiveLocalIdentity();
    if (selfId && trimmedPeer === selfId) return;
    if (this.state.activeDirectPeer !== trimmedPeer) {
      this.typingEmitter.stop("switch");
    }
    const rawCandidate =
      displayName?.trim() ||
      this.state.directConversations.find((c) => c.peer_identity === trimmedPeer)
        ?.peer_display_name ||
      this.state.participants.find((p) => p.identity === trimmedPeer)?.display_name ||
      "";
    const resolvedName = preferredDisplayLabel({
      displayName: rawCandidate,
      userId: trimmedPeer,
      isGuest: !isInternalUserId(trimmedPeer),
    });

    const nextUnreadByPeer = { ...this.state.unreadCountByPeer, [trimmedPeer]: 0 };
    const nextConversations = this.state.directConversations.map((c) =>
      c.peer_identity === trimmedPeer && c.unread_count !== 0
        ? { ...c, unread_count: 0 }
        : c,
    );
    this.directConversationsMutationGeneration += 1;
    this.patch({
      activeDirectPeer: trimmedPeer,
      activeDirectPeerDisplayName: resolvedName,
      unreadCountByPeer: nextUnreadByPeer,
      directConversations: nextConversations,
      workspacePage: "channels",
    });

    if (this.state.serverConnected && this.activeJoinToken) {
      void this.loadDirectMessages(trimmedPeer);
      const existing = this.state.directMessagesByPeer[trimmedPeer] ?? [];
      if (existing.length > 0) {
        this.enqueueEagerOriginalDownloads(collectNewestFirstAttachmentIds(existing));
        const latest = existing[existing.length - 1];
        if (latest && latest.kind === "chat") {
          this.scheduleMarkDirectRead(trimmedPeer, latest.id, latest.seq);
        }
      }
    }
  }

  closeDirectMessage(): void {
    this.typingEmitter.stop("switch");
    if (this.state.activeDirectPeer === null && this.state.activeDirectPeerDisplayName === null) {
      return;
    }
    this.patch({
      activeDirectPeer: null,
      activeDirectPeerDisplayName: null,
    });
  }

  selectChannel(channelId: string): void {
    const prevChannelId = this.state.selectedChannelId;
    const channelChanged = prevChannelId !== channelId;
    if (channelChanged || this.state.activeDirectPeer !== null) {
      this.typingEmitter.stop("switch");
    }
    if (
      channelChanged &&
      this.state.ephemeralWhipSession &&
      this.state.ephemeralWhipSession.channelId !== channelId
    ) {
      this.wipeEphemeralWhipSession();
    }
    if (prevChannelId && channelChanged) {
      this.clearOriginalDownloadsForChannelSwitch();
    }
    const nextMentionUnread =
      (this.state.mentionUnreadCountByChannel[channelId] ?? 0) > 0
        ? { ...this.state.mentionUnreadCountByChannel, [channelId]: 0 }
        : this.state.mentionUnreadCountByChannel;
    this.patch({
      selectedChannelId: channelId,
      activeDirectPeer: null,
      activeDirectPeerDisplayName: null,
      mentionUnreadCountByChannel: nextMentionUnread,
    });
    this.syncMcpSelection(channelId);
    if (this.state.serverConnected) {
      void this.refreshChannelLive(channelId);
      void this.loadChannelHistory(channelId);
      if (this.activeJoinToken) {
        void this.refreshChannelReadCursors(channelId);
      }
      const existingMsgs = this.state.messagesByChannel[channelId] ?? [];
      if (this.activeJoinToken && existingMsgs.length > 0) {
        this.enqueueEagerOriginalDownloads(collectNewestFirstAttachmentIds(existingMsgs));
      }
      const latest = existingMsgs[existingMsgs.length - 1];
      if (latest && latest.kind === "chat" && this.activeJoinToken) {
        this.scheduleMarkChannelRead(channelId, latest.id, latest.seq);
      }
    }
  }

  dismissToast(id: string): void {
    const timer = this.toastTimers.get(id);
    if (timer) {
      clearTimeout(timer);
      this.toastTimers.delete(id);
    }
    this.patch({ toasts: this.state.toasts.filter((t) => t.id !== id) });
  }

  pushToast(
    tone: ToastTone,
    title: string,
    detail?: string,
    durationMs?: number,
    action?: { actionLabel: string; actionKind: ToastActionKind },
  ): void {
    const id = `toast-${this.nextToastId++}`;
    const timeout = durationMs ?? TOAST_SYSTEM_DURATION_MS;
    const notice: ToastNotice = {
      id,
      tone,
      title,
      detail,
      createdAtMs: Date.now(),
      durationMs: timeout,
      ...(action ? { actionLabel: action.actionLabel, actionKind: action.actionKind } : {}),
    };
    const nextToasts = [...this.state.toasts.slice(-3), notice];
    this.patch({ toasts: nextToasts });
    const timer = setTimeout(() => {
      this.dismissToast(id);
    }, timeout);
    this.toastTimers.set(id, timer);
  }

  async connectToServer(
    rawServerUrl?: string,
    options?: ConnectToServerOptions,
  ): Promise<boolean> {
    const serverUrl = (rawServerUrl ?? this.state.serverUrl).trim().replace(/\/+$/, "");
    let parsed: URL;
    try {
      parsed = new URL(serverUrl);
    } catch {
      this.patch({ serverError: "Enter a valid http:// or https:// Mumbo server URL." });
      return false;
    }
    if (parsed.protocol !== "http:" && parsed.protocol !== "https:") {
      this.patch({ serverError: "Server URL must use http:// or https://." });
      return false;
    }
    if (parsed.username || parsed.password) {
      this.patch({ serverError: "Server URL must not contain embedded credentials." });
      return false;
    }

    this.stopPreconnectStatusPolling();
    this.stopServerRttPolling();
    const gen = ++this.serverConnectGen;
    this.sessionScopeGeneration += 1;
    this.speculativeToken = null;
    this.stopEventStream();
    this.wipeEphemeralWhipSession();
    this.clearActiveAuthSession({ bumpGeneration: true, restoreGuestIdentity: true });
    this.adminBearerToken = null;
    this.clearReadReceiptAndSyncState(true);
    this.clearAttachmentSessionState(true);
    clearMessageTokenCache();
    await this.cleanupLiveStateForChannelTransition({ stopScreenShare: true, clearStreams: true });
    this.audioMixCoordinator.handleRoomDisconnected();
    this.audioMixCoordinator.updateServerCapabilities(false);
    if (this.state.joinedChannelId !== null) {
      try {
        await this.session.disconnect();
      } catch {
        // Ignore teardown errors when switching servers.
      }
    }
    if (gen !== this.serverConnectGen || this.disposed) return false;
    const canonicalServerUrl = this.canonicalAuthServerKey(serverUrl);
    const api = new MumboAPIClient(serverUrl, this.fetchImpl);
    this.api = api;
    const expectedAuthGen = this.authOperationGeneration;
    const expectedPersistGen = this.sessionPersistenceGen;
    const expectedScope = this.sessionScopeGeneration;
    const accountCredentials = options?.accountCredentials;
    const savedSession = accountCredentials
      ? null
      : this.loadPersistedSessionForUrl(canonicalServerUrl);

    this.patch({
      serverUrl,
      serverConnecting: true,
      serverError: null,
      canModerateParticipants: false,
      joinedChannelId: null,
      joinedRoomName: null,
      e2eeEnabled: false,
      audioMix: this.audioMixCoordinator.getState(),
      restoredAccountSummary: savedSession
        ? buildAccountSummary(savedSession.user, savedSession.authMethod)
        : null,
      keepSignedInThisSession: accountCredentials
        ? Boolean(accountCredentials.keepSignedIn)
        : savedSession !== null,
    });

    const isConnectStillCurrent = () =>
      !this.disposed &&
      gen === this.serverConnectGen &&
      expectedAuthGen === this.authOperationGeneration &&
      expectedScope === this.sessionScopeGeneration;

    // Pre-connect Account sign-in or opted-in sessionStorage restore/refresh MUST finish
    // before any speculative join token, channel list, or join call (zero Guest flash / double-join).
    if (accountCredentials) {
      const cleanUsername = accountCredentials.username.trim().toLowerCase();
      const cleanPassword = accountCredentials.password;
      const cleanDisplayName = accountCredentials.displayName?.trim() ?? "";
      if (!cleanUsername || !cleanPassword) {
        this.api = null;
        const persistedForTarget = this.loadPersistedSessionForUrl(canonicalServerUrl);
        this.patch({
          serverConnected: false,
          serverConnecting: false,
          serverError: "Enter your username and password to sign in.",
          restoredAccountSummary: persistedForTarget
            ? buildAccountSummary(persistedForTarget.user, persistedForTarget.authMethod)
            : null,
          keepSignedInThisSession: persistedForTarget !== null,
        });
        this.startPreconnectStatusPolling({ immediate: false });
        return false;
      }
      try {
        const res = await api.createAuthSession({
          mode: "local_login",
          username: cleanUsername,
          password: cleanPassword,
          ...(cleanDisplayName.length > 0 ? { display_name: cleanDisplayName } : {}),
        });
        if (!isConnectStillCurrent()) return false;
        const summary = buildAccountSummary(res.user, res.auth_method);
        if (!summary.is_guest && this.guestIdentityBeforeSignIn === null) {
          this.guestIdentityBeforeSignIn = this.state.identity;
        }
        const nextSession: ActiveAuthSession = {
          user: res.user,
          accessToken: res.access_token,
          accessExpiresAt: res.access_expires_at,
          refreshToken: res.refresh_token,
          refreshExpiresAt: res.refresh_expires_at,
          familyId: res.family_id,
          authMethod: res.auth_method,
          canonicalServerUrl,
        };
        this.activeAuthSession = nextSession;
        let persisted = false;
        if (accountCredentials.keepSignedIn && !summary.is_guest) {
          persisted = this.persistSessionIfAllowed(nextSession, expectedPersistGen);
        } else if (expectedPersistGen === this.sessionPersistenceGen) {
          clearPersistedAuthSession(canonicalServerUrl, this.sessionStorage);
        }
        this.patch({
          accountSummary: summary,
          restoredAccountSummary: persisted ? summary : null,
          ...(!summary.is_guest ? { identity: res.user.user_id } : {}),
        });
      } catch (err) {
        if (!isConnectStillCurrent()) return false;
        this.api = null;
        const persistedForTarget = this.loadPersistedSessionForUrl(canonicalServerUrl);
        const message = mapAccountAuthErrorMessage(err);
        this.patch({
          serverConnected: false,
          serverConnecting: false,
          serverError: message,
          restoredAccountSummary: persistedForTarget
            ? buildAccountSummary(persistedForTarget.user, persistedForTarget.authMethod)
            : null,
          keepSignedInThisSession: persistedForTarget !== null,
        });
        this.startPreconnectStatusPolling({ immediate: false });
        this.pushToast("error", "Sign-in failed", message);
        return false;
      }
    } else if (savedSession) {
      let restoredSession = savedSession;
      if (
        isAuthTokenExpiringSoon(
          savedSession.accessToken,
          savedSession.accessExpiresAt,
          this.nowMs(),
        )
      ) {
        try {
          const refreshed = await api.refreshAuthSession({
            refresh_token: savedSession.refreshToken,
          });
          if (!isConnectStillCurrent()) return false;
          restoredSession = {
            user: refreshed.user,
            accessToken: refreshed.access_token,
            accessExpiresAt: refreshed.access_expires_at,
            refreshToken: refreshed.refresh_token,
            refreshExpiresAt: refreshed.refresh_expires_at,
            familyId: refreshed.family_id,
            authMethod: refreshed.auth_method,
            canonicalServerUrl,
          };
          this.persistSessionIfAllowed(restoredSession, expectedPersistGen);
        } catch (err) {
          if (!isConnectStillCurrent()) return false;
          this.api = null;
          if (err instanceof MumboAPIError && (err.status === 401 || err.status === 403)) {
            clearPersistedAuthSession(canonicalServerUrl, this.sessionStorage);
            this.patch({
              serverConnected: false,
              serverConnecting: false,
              serverError: "Your session expired. Please sign in again.",
              accountSummary: null,
              restoredAccountSummary: null,
              keepSignedInThisSession: false,
              preconnectAuthMode: "account",
            });
            this.startPreconnectStatusPolling({ immediate: false });
            this.pushToast("error", "Session expired", "Please sign in again.");
            return false;
          }
          const detail = sanitizeSwitchErrorMessage(
            err instanceof Error ? err.message : "Unable to refresh your session.",
            [savedSession.accessToken, savedSession.refreshToken],
          );
          this.patch({
            serverConnected: false,
            serverConnecting: false,
            serverError: detail,
          });
          this.startPreconnectStatusPolling({ immediate: false });
          this.pushToast("error", "Session refresh failed", detail);
          return false;
        }
      }
      if (!isConnectStillCurrent()) return false;
      const summary = buildAccountSummary(restoredSession.user, restoredSession.authMethod);
      if (!summary.is_guest && this.guestIdentityBeforeSignIn === null) {
        this.guestIdentityBeforeSignIn = this.state.identity;
      }
      this.activeAuthSession = restoredSession;
      this.patch({
        accountSummary: summary,
        restoredAccountSummary:
          expectedPersistGen === this.sessionPersistenceGen && this.state.keepSignedInThisSession
            ? summary
            : null,
        ...(!summary.is_guest ? { identity: restoredSession.user.user_id } : {}),
      });
    }

    try {
      const startMs = this.rttNowMs();
      const startEventSeq = this.eventSequenceApplied;
      let serverRttMs = 0;

      const healthzPromise = api.probeHealthz().then((res) => {
        serverRttMs = Math.max(0, Math.round(this.rttNowMs() - startMs));
        return res;
      });
      const serverInfoPromise = api.getServerInfo().then((info) => {
        if (
          gen === this.serverConnectGen &&
          expectedScope === this.sessionScopeGeneration &&
          !this.disposed &&
          typeof info.livekit_url === "string" &&
          info.livekit_url.trim().length > 0
        ) {
          // Best-effort LiveKit DNS/TLS/edge pre-warm; never throws or touches microphone.
          void this.transport.prepareConnection?.(info.livekit_url)?.catch?.(() => undefined);
        }
        return info;
      });

      const rawAutoJoinTarget = options?.autoJoinChannelId?.trim() ?? "";
      if (rawAutoJoinTarget.length > 0) {
        const activeSession = this.getActiveServerScopedAuthSession();
        const isSignedIn = Boolean(activeSession && !this.isGuestAuthSession(activeSession));
        const specBearer = activeSession?.accessToken ?? null;
        const specDisplayName = isSignedIn
          ? preferredDisplayLabel({
              displayName: !isInternalUserId(activeSession!.user.display_name)
                ? activeSession!.user.display_name
                : this.state.displayName,
              username: activeSession!.user.username,
              userId: activeSession!.user.user_id,
              isGuest: false,
            })
          : preferredDisplayLabel({
              displayName: this.state.displayName,
              isGuest: true,
              userId: "Web Guest",
            });
        const specIdentity = isSignedIn
          ? activeSession!.user.user_id
          : this.state.identity.trim() || sanitizeIdentity(specDisplayName);
        const specPreferredMode = this.getCurrentPreferredAudioMixMode();
        const specPromise = api
          .requestJoinToken(
            rawAutoJoinTarget,
            {
              identity: specIdentity,
              display_name: specDisplayName,
              preferred_audio_mix_mode: specPreferredMode,
            },
            specBearer,
          )
          .then((join) => {
            if (
              gen === this.serverConnectGen &&
              expectedScope === this.sessionScopeGeneration &&
              !this.disposed
            ) {
              void this.transport
                .prepareConnection?.(join.url, join.token)
                ?.catch?.(() => undefined);
              return join;
            }
            return null;
          })
          .catch(() => null);
        this.speculativeToken = {
          serverConnectGen: gen,
          channelId: rawAutoJoinTarget,
          identity: specIdentity,
          displayName: specDisplayName,
          bearerToken: specBearer,
          preferredAudioMixMode: specPreferredMode,
          createdAtMs: Date.now(),
          promise: specPromise,
        };
      }

      const [, serverInfo, channels, participants] = await Promise.all([
        healthzPromise,
        serverInfoPromise,
        api.listChannels(this.activeJoinToken ?? undefined),
        api.listPresence(),
      ]);
      const serverConnectMs = Math.max(0, Math.round(performance.now() - startMs));
      if (
        gen !== this.serverConnectGen ||
        expectedScope !== this.sessionScopeGeneration ||
        this.disposed
      ) {
        return false;
      }

      this.joinTiming = {
        ...(this.joinTiming ?? {}),
        serverConnectMs,
      };

      const visibleParticipants = participants.filter(
        (p) => !isMixerServiceIdentity(p.identity),
      );
      const persistedParticipantAudio = loadPersistedParticipantAudioMap(
        serverUrl,
        this.storage,
      );
      const hydratedParticipantAudio: Record<string, ParticipantAudioPreference> = {};
      for (const [id, pref] of Object.entries(persistedParticipantAudio)) {
        const hasFx = (this.state.remoteUserFxByIdentity[id] ?? []).some((p) => p.enabled);
        hydratedParticipantAudio[id] = {
          ...pref,
          ...(hasFx ? { hasLocalFx: true } : {}),
        };
        this.transport.setParticipantAudioMix(id, {
          gain: pref.gain,
          muted: pref.muted,
        });
      }
      for (const [id, plugins] of Object.entries(this.state.remoteUserFxByIdentity)) {
        if (plugins.some((p) => p.enabled) && !hydratedParticipantAudio[id]) {
          hydratedParticipantAudio[id] = { gain: 1, muted: false, hasLocalFx: true };
        }
      }
      const persistedManualSplits = new Set<string>(
        Object.entries(hydratedParticipantAudio)
          .filter(([, pref]) => pref.split === true)
          .map(([id]) => id),
      );
      this.audioMixCoordinator.setDisconnectedPreferenceState({
        userPreferredMode: this.getCurrentPreferredAudioMixMode(),
        manualSplitIdentities: persistedManualSplits,
        enabledPluginIdentities: this.collectEnabledRemoteFxIdentities(),
      });
      this.audioMixCoordinator.updateServerCapabilities(
        Boolean(serverInfo.capabilities?.server_audio_mix),
      );

      const selectedChannelId = this.pickInitialChannel(channels);
      const nextUnread =
        this.eventSequenceApplied === startEventSeq
          ? this.extractChannelUnreadCounts(channels, this.state.unreadCountByChannel)
          : this.state.unreadCountByChannel;
      this.patch({
        serverConnected: true,
        serverConnecting: false,
        serverInfo,
        serverRttMs,
        channels,
        participants: visibleParticipants,
        participantAudio: hydratedParticipantAudio,
        audioMix: this.audioMixCoordinator.getState(),
        unreadCountByChannel: nextUnread,
        selectedChannelId,
        serverError: null,
      });

      this.syncMcpChannels(channels);
      if (selectedChannelId) {
        this.syncMcpSelection(selectedChannelId);
        void this.refreshChannelLive(selectedChannelId);
        void this.loadChannelHistory(selectedChannelId);
      }

      this.startEventStream(serverUrl, this.activeJoinToken);
      this.startServerRttPolling({ immediate: false });
      this.pushToast("success", `Connected to ${serverInfo.name}`, `${channels.length} channels`);

      // If opened via invite URL with a target channel, auto-select it cleanly.
      // Cold-start never activates the microphone until the user clicks Join.
      return true;
    } catch (err) {
      if (
        gen !== this.serverConnectGen ||
        expectedAuthGen !== this.authOperationGeneration ||
        expectedScope !== this.sessionScopeGeneration ||
        this.disposed
      ) {
        return false;
      }
      const message = err instanceof Error ? err.message : "Failed to reach Mumbo server";
      const persistedAfterFail = this.loadPersistedSessionForUrl(canonicalServerUrl);
      this.clearActiveAuthSession({ bumpGeneration: true, restoreGuestIdentity: true });
      this.patch({
        serverConnected: false,
        serverConnecting: false,
        serverError: message,
        restoredAccountSummary: persistedAfterFail
          ? buildAccountSummary(persistedAfterFail.user, persistedAfterFail.authMethod)
          : null,
        keepSignedInThisSession: persistedAfterFail !== null,
      });
      this.startPreconnectStatusPolling({ immediate: false });
      this.pushToast("error", "Connection failed", message);
      return false;
    }
  }

  async refreshServerData(): Promise<void> {
    if (!this.api || !this.state.serverConnected) return;
    const gen = this.serverConnectGen;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = this.activeJoinToken;
    const startEventSeq = this.eventSequenceApplied;
    try {
      const startMs = performance.now();
      const [channels, participants] = await Promise.all([
        this.api.listChannels(expectedToken ?? undefined),
        this.api.listPresence(),
      ]);
      if (
        gen !== this.serverConnectGen ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        expectedToken !== this.activeJoinToken ||
        this.disposed ||
        !this.state.serverConnected
      ) {
        return;
      }
      if (this.eventSequenceApplied !== startEventSeq) {
        return;
      }
      const serverRttMs = Math.max(0, Math.round(performance.now() - startMs));
      const visibleParticipants = participants.filter(
        (p) => !isMixerServiceIdentity(p.identity),
      );
      const prevParticipants = this.state.participants;
      const unreadCountByChannel = this.extractChannelUnreadCounts(
        channels,
        this.state.unreadCountByChannel,
      );
      this.patch({
        channels,
        participants: visibleParticipants,
        unreadCountByChannel,
        serverRttMs,
      });
      this.syncCoordinatorParticipantsDiff(prevParticipants, visibleParticipants);
      this.syncMcpChannels(channels);
    } catch (err) {
      if (
        gen !== this.serverConnectGen ||
        expectedScope !== this.sessionScopeGeneration ||
        this.disposed ||
        !this.state.serverConnected
      ) {
        return;
      }
      const message = err instanceof Error ? err.message : "Failed to refresh channels";
      this.pushToast("error", "Sync error", message);
    }
  }

  dismissChannelSwitchError(): void {
    if (this.state.channelSwitch.phase !== "failed") return;
    this.clearChannelSwitchResetTimer();
    this.setChannelSwitchState({
      ...INITIAL_CHANNEL_SWITCH_STATE,
      generation: this.channelSwitchGen,
    });
  }

  async retryChannelSwitch(): Promise<boolean> {
    const targetId = this.state.channelSwitch.targetChannelId;
    if (!targetId) return false;
    return this.joinChannel(targetId);
  }

  async joinChannel(channelId?: string): Promise<boolean> {
    const targetId = channelId ?? this.state.selectedChannelId ?? this.state.inviteChannelId;
    if (!this.api) {
      this.pushToast("error", "Not connected", "Connect to a Mumbo server first.");
      return false;
    }
    if (!targetId) {
      this.pushToast("error", "No channel selected", "Select a channel to join.");
      return false;
    }
    const displayName = this.state.displayName.trim() || "Web Guest";
    const authSession = this.getActiveServerScopedAuthSession();
    const isSignedInAccount = Boolean(authSession && !this.isGuestAuthSession(authSession));
    const joinDisplayName = isSignedInAccount
      ? preferredDisplayLabel({
          displayName: !isInternalUserId(authSession!.user.display_name)
            ? authSession!.user.display_name
            : this.state.displayName,
          username: authSession!.user.username,
          userId: authSession!.user.user_id,
          isGuest: false,
        })
      : preferredDisplayLabel({
          displayName: this.state.displayName,
          isGuest: true,
          userId: "Web Guest",
        });
    const identity = isSignedInAccount
      ? authSession!.user.user_id
      : this.effectiveLocalIdentity() || sanitizeIdentity(displayName);
    const targetChannelName = this.resolveChannelName(targetId);

    this.clearChannelSwitchResetTimer();
    this.clearPostJoinRefreshTimer();
    this.channelSwitchAbort?.abort();
    const abortController = new AbortController();
    this.channelSwitchAbort = abortController;
    const gen = ++this.channelSwitchGen;

    // 0ms optimistic target highlight & phase capsule before any async work suspends.
    this.patch({
      selectedChannelId: targetId,
      displayName,
      identity,
      channelSwitch: {
        generation: gen,
        targetChannelId: targetId,
        targetChannelName,
        phase: "requesting_token",
        progress: CHANNEL_SWITCH_PROGRESS.requestingToken,
        errorMessage: null,
      },
    });

    const isStale = () =>
      gen !== this.channelSwitchGen || abortController.signal.aborted || this.disposed;

    let pendingToken: string | null = null;
    let replacedActiveSession = false;
    const joinStartMs = performance.now();
    try {
      // Overlap local loopback teardown and mic-preview suspension with token acquisition.
      const preflightPromise = (async () => {
        await this.stopLoopback();
        if (isStale()) return;
        await this.localMicPreview.suspendForVoiceCall();
      })();
      const tokenStartMs = performance.now();
      const tokenPromise = this.raceWithAbort(
        this.acquireJoinToken(targetId, identity, joinDisplayName),
        abortController.signal,
      );
      let join: JoinTokenResponse;
      try {
        join = await tokenPromise;
      } catch (tokenErr) {
        await preflightPromise.catch(() => undefined);
        throw tokenErr;
      }
      const tokenMintMs = Math.max(0, Math.round(performance.now() - tokenStartMs));
      this.advanceChannelSwitchProgress(gen, CHANNEL_SWITCH_PROGRESS.tokenReady);
      await preflightPromise;
      if (isStale()) {
        pendingToken = null;
        return false;
      }
      this.advanceChannelSwitchProgress(gen, CHANNEL_SWITCH_PROGRESS.preflightReady);

      const nextTiming: JoinTimingDiagnostics = {
        ...(typeof this.joinTiming?.serverConnectMs === "number"
          ? { serverConnectMs: this.joinTiming.serverConnectMs }
          : {}),
        tokenMintMs,
      };
      if (join.server_timing) {
        if (typeof join.server_timing.acl_ms === "number") {
          nextTiming.serverAclMs = join.server_timing.acl_ms;
        }
        if (typeof join.server_timing.conflict_ms === "number") {
          nextTiming.serverConflictMs = join.server_timing.conflict_ms;
        }
        if (typeof join.server_timing.mint_ms === "number") {
          nextTiming.serverMintMs = join.server_timing.mint_ms;
        }
      }
      this.joinTiming = nextTiming;

      pendingToken = join.token;
      const resolvedName = this.resolveChannelName(join.channel_id);
      this.setChannelSwitchState({
        generation: gen,
        targetChannelId: join.channel_id,
        targetChannelName: resolvedName,
        phase: "connecting_media",
        progress: CHANNEL_SWITCH_PROGRESS.connectingMedia,
        errorMessage: null,
      });
      this.startChannelSwitchProgressSteps(gen);

      this.clearStreamHandlers();
      this.clearAttachmentSessionState(false);
      await this.cleanupLiveStateForChannelTransition({ stopScreenShare: true });
      if (isStale()) return false;
      replacedActiveSession = true;
      this.sessionConnectClaimGen = gen;

      // Configure ADR-0009 downlink audio routing BEFORE session.connect() so
      // autoSubscribe:false routes mumbo-mix:<self> / split tracks cleanly from frame 1.
      this.configureAudioMixForJoin(join);
      if (isStale()) {
        pendingToken = null;
        if (this.sessionConnectClaimGen === gen) {
          this.sessionConnectClaimGen = 0;
          this.audioMixCoordinator.handleRoomDisconnected();
        }
        return false;
      }

      // Register chat stream handlers before session.connect() so LiveKitWebVoiceTransport
      // binds them onto the new room before room.connect() finishes.
      this.registerChatStreamHandlers(join.channel_id);
      await this.session.connect(join);
      if (isStale()) {
        pendingToken = null;
        if (this.sessionConnectClaimGen === gen) {
          this.sessionConnectClaimGen = 0;
          this.audioMixCoordinator.handleRoomDisconnected();
          try {
            if (this.channelSwitchAbort !== null && this.channelSwitchGen > gen) {
              await this.transport.disconnect({ preserveE2EE: true });
            } else {
              await this.session.disconnect();
            }
          } catch {
            // Swallow teardown errors from cancelled switch.
          }
        }
        return false;
      }

      this.stopChannelSwitchProgressSteps();
      const timeToEnterMs = Math.max(0, Math.round(performance.now() - joinStartMs));
      this.setChannelSwitchState({
        generation: gen,
        targetChannelId: join.channel_id,
        targetChannelName: resolvedName,
        phase: "finalizing",
        progress: CHANNEL_SWITCH_PROGRESS.finalizing,
        errorMessage: null,
      });

      // Keep the active join JWT strictly in memory for authenticated attachment,
      // read-receipt, and header-only Bearer SSE requests.
      const prevToken = this.activeJoinToken;
      this.setActiveJoinToken(join.token, join.identity);
      this.hydrateAudioMixAfterJoin(join);
      this.activeLiveTokenRole = null;
      if (this.state.serverUrl && (prevToken !== join.token || !this.eventStream)) {
        this.startEventStream(this.state.serverUrl, join.token);
      }
      if (this.channelSwitchAbort === abortController) {
        this.channelSwitchAbort = null;
      }
      const totalReadyMs = Math.max(0, Math.round(performance.now() - joinStartMs));
      const transportTiming = this.transport.getLastTimingSnapshot?.();
      this.joinTiming = {
        ...this.joinTiming,
        ...(typeof transportTiming?.roomConnectMs === "number"
          ? { roomConnectMs: transportTiming.roomConnectMs }
          : {}),
        ...(typeof transportTiming?.micPublishMs === "number"
          ? { micPublishMs: transportTiming.micPublishMs }
          : {}),
        timeToEnterMs,
        totalReadyMs,
      };
      const isSplit = Boolean(join.stream_split);
      this.patch({
        joinedChannelId: join.channel_id,
        joinedRoomName: join.room_name,
        e2eeEnabled: Boolean(join.e2ee_enabled),
        activeVoiceNodeId: join.voice_node_id?.trim() || null,
        activeVoiceNodeRegion: join.voice_node_region?.trim() || null,
        activeStreamNodeId: join.stream_node_id?.trim() || null,
        activeStreamNodeRegion: join.stream_node_region?.trim() || null,
        activeLiveRoomName: isSplit ? (join.live_room_name?.trim() || `mumbo-live-${join.channel_id}`) : null,
        isStreamRoomSplit: isSplit,
        splitStreamStatus: "disconnected",
        splitStreamError: null,
        channelSwitch: {
          generation: gen,
          targetChannelId: join.channel_id,
          targetChannelName: resolvedName,
          phase: "ready",
          progress: CHANNEL_SWITCH_PROGRESS.ready,
          errorMessage: null,
        },
      });
      this.scheduleChannelSwitchIdleReset(gen);
      this.appendSystemMessage(join.channel_id, `Joined ${resolvedName} as ${join.display_name}`);
      this.pushToast("success", `Joined ${resolvedName}`);
      const existingJoinedMsgs = this.state.messagesByChannel[join.channel_id] ?? [];
      if (existingJoinedMsgs.length > 0) {
        this.enqueueEagerOriginalDownloads(collectNewestFirstAttachmentIds(existingJoinedMsgs));
      }
      void this.loadChannelHistory(join.channel_id);
      this.schedulePostJoinRefreshes(gen, join.channel_id, this.sessionScopeGeneration);
      return true;
    } catch (err) {
      if (isStale()) {
        pendingToken = null;
        if (this.sessionConnectClaimGen === gen) {
          this.sessionConnectClaimGen = 0;
          this.audioMixCoordinator.handleRoomDisconnected();
        }
        return false;
      }
      this.stopChannelSwitchProgressSteps();
      if (this.channelSwitchAbort === abortController) {
        this.channelSwitchAbort = null;
      }
      const tokenToRedact = pendingToken ?? this.activeJoinToken;
      if (replacedActiveSession || !this.state.joinedChannelId) {
        this.stopEventStream();
        this.setActiveJoinToken(null);
      }
      if (replacedActiveSession) {
        this.audioMixCoordinator.handleRoomDisconnected();
        if (this.sessionConnectClaimGen === gen) {
          this.sessionConnectClaimGen = 0;
        }
        this.clearStreamHandlers();
        this.clearSplitStreamSessionState();
        this.patch({
          joinedChannelId: null,
          joinedRoomName: null,
          eventStreamState: "closed",
          e2eeEnabled: false,
        });
        await this.localMicPreview.resumeFromVoiceCall();
      } else if (!this.state.joinedChannelId) {
        this.patch({ eventStreamState: "closed" });
        await this.localMicPreview.resumeFromVoiceCall();
      }
      const message = sanitizeSwitchErrorMessage(
        err instanceof Error ? err.message : "Unable to join channel",
        [tokenToRedact],
      );
      this.setChannelSwitchState({
        generation: gen,
        targetChannelId: targetId,
        targetChannelName,
        phase: "failed",
        progress: this.state.channelSwitch.progress,
        errorMessage: message,
      });
      this.pushToast("error", "Join failed", message);
      return false;
    }
  }

  async leaveChannel(): Promise<void> {
    this.clearChannelSwitchResetTimer();
    this.clearPostJoinRefreshTimer();
    this.channelSwitchGen += 1;
    this.sessionConnectClaimGen = 0;
    this.channelSwitchAbort?.abort();
    this.channelSwitchAbort = null;
    await this.stopLoopback();
    const prevChannelId = this.state.joinedChannelId;
    await this.cleanupLiveStateForChannelTransition({ stopScreenShare: true });
    await this.teardownSplitStreamRoom();
    this.audioMixCoordinator.handleRoomDisconnected();
    this.clearStreamHandlers();
    this.stopEventStream();
    this.clearReadReceiptAndSyncState(false);
    this.clearAttachmentSessionState(false);
    try {
      await this.session.disconnect();
    } catch {
      // Ignore disconnect errors during teardown.
    }
    this.mcpBridge.setMediaQoS(null);
    this.rawActiveSpeakerIds = [];
    this.patch({
      joinedChannelId: null,
      joinedRoomName: null,
      eventStreamState: "closed",
      channelSwitch: {
        ...INITIAL_CHANNEL_SWITCH_STATE,
        generation: this.channelSwitchGen,
      },
      e2eeEnabled: false,
      qos: null,
      connectionQuality: "unknown",
      activeSpeakerIds: [],
      isLocalSpeaking: false,
      localGateOpen: false,
      isRecording: false,
    });
    await this.localMicPreview.resumeFromVoiceCall();
    if (prevChannelId) {
      this.appendSystemMessage(prevChannelId, `Left ${this.resolveChannelName(prevChannelId)}`);
    }
    this.pushToast("info", "Left voice channel");
  }

  async disconnectServer(): Promise<void> {
    this.clearChannelSwitchResetTimer();
    this.clearPostJoinRefreshTimer();
    this.channelSwitchGen += 1;
    this.sessionConnectClaimGen = 0;
    this.channelSwitchAbort?.abort();
    this.channelSwitchAbort = null;
    this.serverConnectGen += 1;
    this.sessionScopeGeneration += 1;
    this.authOperationGeneration += 1;
    this.speculativeToken = null;
    await this.stopLoopback();
    await this.localMicPreview.stopAll();
    this.stopServerRttPolling();
    this.stopEventStream();
    await this.cleanupLiveStateForChannelTransition({ stopScreenShare: true, clearStreams: true });
    await this.teardownSplitStreamRoom();
    this.audioMixCoordinator.handleRoomDisconnected();
    this.audioMixCoordinator.updateServerCapabilities(false);
    this.clearStreamHandlers();
    this.clearAllTyping(true);
    this.clearReadReceiptAndSyncState(true);
    this.clearAttachmentSessionState(true);
    clearMessageTokenCache();
    try {
      await this.session.disconnect();
    } catch {
      // Ignore teardown errors.
    }
    this.api = null;
    const canonicalServerUrl = this.canonicalAuthServerKey(this.state.serverUrl);
    const persisted = canonicalServerUrl
      ? this.loadPersistedSessionForUrl(canonicalServerUrl)
      : null;
    const restoredAccountSummary = persisted
      ? buildAccountSummary(persisted.user, persisted.authMethod)
      : null;
    // Disconnect returns to WelcomeView WITHOUT clearing an opted-in sessionStorage session.
    this.clearActiveAuthSession({ bumpGeneration: true, restoreGuestIdentity: true });
    this.adminBearerToken = null;
    this.mcpBridge.setMediaQoS(null);
    this.rawActiveSpeakerIds = [];
    this.patch({
      serverConnected: false,
      serverConnecting: false,
      serverInfo: null,
      serverRttMs: null,
      preconnectStatus: null,
      restoredAccountSummary,
      keepSignedInThisSession: restoredAccountSummary !== null,
      channels: [],
      participants: [],
      canModerateParticipants: false,
      mediaNodes: [],
      mediaNodesLoading: false,
      mediaNodesError: null,
      joinedChannelId: null,
      joinedRoomName: null,
      channelSwitch: {
        ...INITIAL_CHANNEL_SWITCH_STATE,
        generation: this.channelSwitchGen,
      },
      qos: null,
      activeSpeakerIds: [],
      isLocalSpeaking: false,
      localGateOpen: false,
      workspacePage: "channels",
      preferencesOpen: false,
      isRecording: false,
      e2eeEnabled: false,
      connectionQuality: "unknown",
      eventStreamState: "closed",
    });
    this.startPreconnectStatusPolling({ immediate: false });
  }

  async toggleMuted(): Promise<void> {
    try {
      const next = this.state.isDeafened ? false : !this.state.isMuted;
      if (this.state.isDeafened) {
        this.localLoopback.setMuted(false);
        this.serverLoopback?.setMuted(false);
        await this.session.setDeafened(false);
      }
      await this.session.setMuted(next);
    } catch (err) {
      this.pushToast("error", "Microphone error", err instanceof Error ? err.message : String(err));
    }
  }

  async toggleDeafened(): Promise<void> {
    try {
      const nextDeafened = !this.state.isDeafened;
      this.localLoopback.setMuted(nextDeafened);
      this.serverLoopback?.setMuted(nextDeafened);
      await this.session.setDeafened(nextDeafened);
    } catch (err) {
      this.pushToast("error", "Audio output error", err instanceof Error ? err.message : String(err));
    }
  }

  getServerLoopbackDisabledReason(): string | null {
    return getServerLoopbackDisabledReason(this.state.serverConnected, this.state.serverInfo);
  }

  setLoopbackGain(rawGain: number): void {
    const gain = clampLoopbackGain(rawGain);
    this.localLoopback.setGain(gain);
    this.serverLoopback?.setGain(gain);
    this.patchLoopback({ gain });
  }

  async setLoopbackMode(mode: LoopbackMode): Promise<void> {
    if (mode === "off") {
      await this.stopLoopback();
      return;
    }

    if (mode === "server") {
      const reason = this.getServerLoopbackDisabledReason();
      if (reason) {
        this.patchLoopback({ error: reason });
        this.pushToast("error", "Server loopback unavailable", reason);
        return;
      }
      if (!this.serverLoopback || !this.api) {
        const msg = "Server loopback transport is not configured.";
        this.patchLoopback({ error: msg });
        return;
      }
    }

    const gen = ++this.loopbackGen;
    await this.stopLoopbackInternal(false);
    this.patchLoopback({ error: null });

    // Pause normal room uplink immediately when entering local or server loopback.
    if (this.state.connectionState.status === "connected" && !this.state.isMuted) {
      try {
        await this.session.setMuted(true);
      } catch {
        // Best-effort mute to guarantee zero channel leakage.
      }
    }

    if (mode === "local") {
      try {
        await this.localLoopback.start(this.state.loopback.gain, this.state.isDeafened);
        if (gen !== this.loopbackGen || this.disposed) {
          await this.localLoopback.stop();
          return;
        }
        this.patchLoopback({
          mode: "local",
          uplinkPaused: true,
          activeSessionId: null,
          telemetry: null,
          error: null,
        });
      } catch (err) {
        const msg = err instanceof Error ? err.message : "Failed to start local loopback.";
        this.patchLoopback({
          mode: "off",
          uplinkPaused: false,
          audioLevel: 0,
          error: msg,
        });
        this.pushToast("error", "Loopback error", msg);
      }
      return;
    }

    const api = this.api!;
    const engine = this.serverLoopback!;
    let createdSessionId: string | null = null;
    try {
      const displayName = this.effectiveLocalDisplayName();
      const identity = this.effectiveLocalIdentity() || sanitizeIdentity(displayName);
      const session = await api.createLoopbackSession({
        identity,
        display_name: displayName,
        channel_id: this.state.joinedChannelId ?? this.state.selectedChannelId ?? undefined,
      });
      createdSessionId = session.session_id;

      if (gen !== this.loopbackGen || this.disposed) {
        await api.deleteLoopbackSession(createdSessionId).catch(() => undefined);
        return;
      }

      await engine.start(session, this.state.loopback.gain, this.state.isDeafened);
      if (gen !== this.loopbackGen || this.disposed) {
        await engine.stop();
        await api.deleteLoopbackSession(createdSessionId).catch(() => undefined);
        return;
      }

      this.patchLoopback({
        mode: "server",
        uplinkPaused: true,
        activeSessionId: createdSessionId,
        telemetry: engine.getTelemetry(),
        error: null,
      });
    } catch (err) {
      if (createdSessionId) {
        await api.deleteLoopbackSession(createdSessionId).catch(() => undefined);
      }
      const msg = err instanceof Error ? err.message : "Failed to start server loopback.";
      this.patchLoopback({
        mode: "off",
        uplinkPaused: false,
        audioLevel: 0,
        activeSessionId: null,
        telemetry: null,
        error: msg,
      });
      this.pushToast("error", "Server loopback failed", msg);
    }
  }

  async stopLoopback(): Promise<void> {
    await this.stopLoopbackInternal(true);
  }

  private async stopLoopbackInternal(bumpGen: boolean): Promise<void> {
    if (bumpGen) {
      this.loopbackGen += 1;
    }
    const prevSessionId = this.state.loopback.activeSessionId;
    const api = this.api;

    this.patchLoopback({
      ...INITIAL_LOOPBACK_STATE,
      gain: this.state.loopback.gain,
    });

    await this.localLoopback.stop();
    const engineSessionId = this.serverLoopback ? await this.serverLoopback.stop() : null;
    const sessionToDelete = engineSessionId ?? prevSessionId;
    if (sessionToDelete && api) {
      await api.deleteLoopbackSession(sessionToDelete).catch(() => undefined);
    }
  }

  private patchLoopback(partial: Partial<LoopbackStateSnapshot>): void {
    const loopback = {
      ...this.state.loopback,
      ...partial,
    };
    this.transport.setLocalAudioGateState?.({
      loopbackMode: loopback.mode,
    });
    const isLocalSpeaking = this.computeLocalSpeaking({ loopback });
    const activeSpeakerIds = this.filterSpeakersForLocalState(
      this.rawActiveSpeakerIds,
      isLocalSpeaking,
    );
    this.patch({
      loopback,
      isLocalSpeaking,
      activeSpeakerIds,
    });
  }

  async setTransmitMode(mode: WebTransmitMode): Promise<void> {
    try {
      await this.session.setTransmitMode(mode);
      this.pushToast("info", mode === "ptt" ? "Push-to-Talk enabled" : "Voice Activity enabled");
    } catch (err) {
      this.pushToast("error", "Transmit mode error", err instanceof Error ? err.message : String(err));
    }
  }

  async setPttPressed(pressed: boolean): Promise<void> {
    if (this.state.transmitMode !== "ptt") return;
    if (this.state.isPttPressed === pressed) return;
    try {
      await this.session.setPttPressed(pressed);
    } catch (err) {
      this.pushToast("error", "PTT error", err instanceof Error ? err.message : String(err));
    }
  }

  setParticipantAudio(
    participantId: string,
    partial: { gain?: number; muted?: boolean; split?: boolean },
  ): void {
    const trimmedId = participantId.trim();
    if (!isValidAudioMixSpeakerKey(trimmedId, this.state.audioMix.mixerIdentity)) {
      return;
    }
    const prev = this.state.participantAudio[trimmedId] ?? { gain: 1, muted: false };
    const next: ParticipantAudioPreference = {
      gain:
        partial.gain !== undefined
          ? snapParticipantVolumeGain(partial.gain, SERVER_MIX_VOLUME_MAX)
          : prev.gain,
      muted: partial.muted !== undefined ? Boolean(partial.muted) : prev.muted,
      ...(partial.split !== undefined
        ? partial.split
          ? { split: true }
          : {}
        : prev.split
          ? { split: true }
          : {}),
      ...(prev.hasLocalFx ? { hasLocalFx: true } : {}),
    };

    const nextParticipantAudio = {
      ...this.state.participantAudio,
      [trimmedId]: next,
    };
    savePersistedParticipantAudioMap(this.state.serverUrl, nextParticipantAudio, this.storage);

    // Forward to transport (in Mixed mode for non-split speakers, transport stores the mix
    // for later direct/split restoration without touching unsubscribed raw tracks).
    this.transport.setParticipantAudioMix(trimmedId, {
      gain: next.gain,
      muted: next.muted,
    });
    this.patch({ participantAudio: nextParticipantAudio });

    if (partial.gain !== undefined) {
      this.audioMixCoordinator.setSpeakerVolume(trimmedId, next.gain);
    }
    if (partial.muted !== undefined) {
      this.audioMixCoordinator.setSpeakerMuted(trimmedId, next.muted);
    }
    if (partial.split !== undefined) {
      this.audioMixCoordinator.setManualSplit(trimmedId, partial.split === true);
    }
  }

  setParticipantManualSplit(participantId: string, split: boolean): void {
    this.setParticipantAudio(participantId, { split });
  }

  resetParticipantAudio(participantId: string): void {
    const trimmedId = participantId.trim();
    if (!isValidAudioMixSpeakerKey(trimmedId, this.state.audioMix.mixerIdentity)) {
      return;
    }
    const prev = this.state.participantAudio[trimmedId] ?? { gain: 1, muted: false };
    const next: ParticipantAudioPreference = {
      gain: 1,
      muted: false,
      ...(prev.split ? { split: true } : {}),
      ...(prev.hasLocalFx ? { hasLocalFx: true } : {}),
    };
    const nextParticipantAudio = {
      ...this.state.participantAudio,
      [trimmedId]: next,
    };
    savePersistedParticipantAudioMap(this.state.serverUrl, nextParticipantAudio, this.storage);
    this.transport.setParticipantAudioMix(trimmedId, { gain: 1, muted: false });
    this.patch({ participantAudio: nextParticipantAudio });
    this.audioMixCoordinator.resetSpeakerAudio(trimmedId);
  }

  resetAllAudioMixPreferences(): void {
    this.audioMixCoordinator.resetServerPreferences();
  }

  addRemoteUserFx(participantId: string, kind: RemoteUserFxKind): RemoteUserFxPlugin | null {
    const trimmedId = participantId.trim();
    if (!isValidAudioMixSpeakerKey(trimmedId, this.state.audioMix.mixerIdentity)) {
      return null;
    }
    const catalogEntry = REMOTE_USER_FX_CATALOG.find((item) => item.kind === kind);
    if (!catalogEntry) return null;
    const plugin: RemoteUserFxPlugin = {
      id: `fx-${kind}-${this.nextRemoteFxSeq++}`,
      kind,
      name: catalogEntry.name,
      enabled: true,
    };
    const existing = this.state.remoteUserFxByIdentity[trimmedId] ?? [];
    this.applyRemoteUserFxList(trimmedId, [...existing, plugin]);
    return plugin;
  }

  toggleRemoteUserFx(participantId: string, pluginId: string, enabled?: boolean): void {
    const trimmedId = participantId.trim();
    const existing = this.state.remoteUserFxByIdentity[trimmedId];
    if (!existing || existing.length === 0) return;
    const next = existing.map((plugin) =>
      plugin.id === pluginId
        ? { ...plugin, enabled: enabled !== undefined ? Boolean(enabled) : !plugin.enabled }
        : plugin,
    );
    this.applyRemoteUserFxList(trimmedId, next);
  }

  removeRemoteUserFx(participantId: string, pluginId: string): void {
    const trimmedId = participantId.trim();
    const existing = this.state.remoteUserFxByIdentity[trimmedId];
    if (!existing || existing.length === 0) return;
    this.applyRemoteUserFxList(
      trimmedId,
      existing.filter((plugin) => plugin.id !== pluginId),
    );
  }

  clearRemoteUserFx(participantId: string): void {
    const trimmedId = participantId.trim();
    if (!this.state.remoteUserFxByIdentity[trimmedId]) return;
    this.applyRemoteUserFxList(trimmedId, []);
  }

  private applyRemoteUserFxList(participantId: string, plugins: RemoteUserFxPlugin[]): void {
    const nextMap = { ...this.state.remoteUserFxByIdentity };
    if (plugins.length === 0) {
      delete nextMap[participantId];
    } else {
      nextMap[participantId] = plugins;
    }
    const hasLocalFx = plugins.some((p) => p.enabled);
    const prevPref = this.state.participantAudio[participantId] ?? { gain: 1, muted: false };
    const nextPref: ParticipantAudioPreference = {
      gain: prevPref.gain,
      muted: prevPref.muted,
      ...(prevPref.split ? { split: true } : {}),
      ...(hasLocalFx ? { hasLocalFx: true } : {}),
    };
    const nextParticipantAudio = {
      ...this.state.participantAudio,
      [participantId]: nextPref,
    };
    this.patch({
      remoteUserFxByIdentity: nextMap,
      participantAudio: nextParticipantAudio,
    });
    this.audioMixCoordinator.setEnabledPluginIdentities(
      this.collectEnabledRemoteFxIdentities(nextMap),
    );
  }

  private collectEnabledRemoteFxIdentities(
    fxMap: Readonly<Record<string, RemoteUserFxPlugin[]>> = this.state.remoteUserFxByIdentity,
  ): Set<string> {
    const out = new Set<string>();
    for (const [id, plugins] of Object.entries(fxMap)) {
      if (plugins.some((p) => p.enabled)) {
        out.add(id);
      }
    }
    return out;
  }

  private collectChannelRemoteIdentities(
    channelId: string,
    selfIdentity: string,
    participants: readonly PresenceParticipant[] = this.state.participants,
  ): Set<string> {
    const out = new Set<string>();
    for (const p of participants) {
      if (p.channel_id !== channelId) continue;
      if (p.hidden || isMixerServiceIdentity(p.identity, this.state.audioMix.mixerIdentity)) {
        continue;
      }
      if (selfIdentity && p.identity === selfIdentity) continue;
      out.add(p.identity);
    }
    return out;
  }

  private configureAudioMixForJoin(join: JoinTokenResponse): void {
    const isE2EE =
      Boolean(join.e2ee_enabled) ||
      (join.e2ee_mode !== undefined && join.e2ee_mode !== "none") ||
      join.audio_mix?.reason === "e2ee";
    const e2eeMode = this.transport.getE2EEMetadata?.().mode;
    if (
      !isE2EE &&
      (this.state.e2eeEnabled || (e2eeMode !== undefined && e2eeMode !== "none"))
    ) {
      void this.transport.setE2EEKey({ mode: "none" }).catch(() => undefined);
    }
    const persistedManualSplits = new Set<string>();
    for (const [id, pref] of Object.entries(this.state.participantAudio)) {
      if (pref.split === true) persistedManualSplits.add(id);
    }
    const serverSupportsAudioMix =
      Boolean(this.state.serverInfo?.capabilities?.server_audio_mix) ||
      join.audio_mix?.mode === "mixed";
    const initialRemoteIdentities = this.collectChannelRemoteIdentities(
      join.channel_id,
      join.identity,
    );
    this.audioMixCoordinator.configureForChannelJoin({
      channelId: join.channel_id,
      listenerIdentity: join.identity,
      audioMix: join.audio_mix ?? null,
      isE2EE,
      serverSupportsAudioMix,
      userPreferredMode: this.getCurrentPreferredAudioMixMode(),
      persistedManualSplits,
      persistedAudioPreferences: this.state.participantAudio,
      enabledPluginIdentities: this.collectEnabledRemoteFxIdentities(),
      initialRemoteIdentities,
    });
  }

  private hydrateAudioMixAfterJoin(join: JoinTokenResponse): void {
    const remoteIds = this.collectChannelRemoteIdentities(join.channel_id, join.identity);
    this.audioMixCoordinator.hydrateAfterChannelJoin(remoteIds);
  }

  private syncCoordinatorParticipantsDiff(
    prevParticipants: readonly PresenceParticipant[],
    nextParticipants: readonly PresenceParticipant[],
  ): void {
    const joinedId = this.state.joinedChannelId;
    if (!joinedId) return;
    const selfId = this.effectiveLocalIdentity();
    const prevSet = this.collectChannelRemoteIdentities(joinedId, selfId, prevParticipants);
    const nextSet = this.collectChannelRemoteIdentities(joinedId, selfId, nextParticipants);
    for (const id of nextSet) {
      if (!prevSet.has(id)) {
        this.audioMixCoordinator.handleRemoteParticipantJoined(id);
      }
    }
    for (const id of prevSet) {
      if (!nextSet.has(id)) {
        this.audioMixCoordinator.handleRemoteParticipantLeft(id);
      }
    }
  }

  /**
   * Configures optional moderator/admin session capability for fallback moves.
   * Admin bearer tokens stay strictly in volatile memory and are cleared on disconnect.
   */
  setAdminSession(options: { canModerate: boolean; token?: string | null }): void {
    this.adminBearerToken = options.token?.trim() || null;
    this.patch({ canModerateParticipants: Boolean(options.canModerate) });
  }

  /**
   * Moves a participant from `sourceChannelId` to `targetChannelId`:
   * - Moving self delegates directly to `joinChannel(targetChannelId)`.
   * - Moving another user calls `POST /api/v1/channels/{id}/participants/{identity}/move`
   *   with header-only `Authorization: Bearer <activeJoinToken>`.
   * - Moderator fallback: when `canModerateParticipants` is true and either
   *   `activeJoinToken` is absent OR ACL move returns `403 move_permission_denied`,
   *   falls back cleanly to `adminMoveParticipant` with no error flash.
   * - Captures and validates `(sessionScopeGeneration, serverUrl, identity, activeJoinToken)`
   *   across every async await and catch block.
   */
  async moveParticipant(
    sourceChannelId: string,
    targetChannelId: string,
    identity: string,
    options: { reason?: string; password?: string } = {},
  ): Promise<MoveParticipantResult> {
    const trimmedSource = sourceChannelId.trim();
    const trimmedTarget = targetChannelId.trim();
    const trimmedIdentity = identity.trim();
    if (!trimmedSource || !trimmedTarget || !trimmedIdentity) {
      return { ok: false, error: "Invalid source, target, or participant." };
    }
    if (trimmedSource === trimmedTarget) {
      return { ok: false, error: "Participant is already in that channel." };
    }

    const isSelf = Boolean(this.effectiveLocalIdentity()) && trimmedIdentity === this.effectiveLocalIdentity();
    if (isSelf) {
      const ok = await this.joinChannel(trimmedTarget);
      return ok ? { ok: true, mode: "self_join" } : { ok: false, mode: "self_join" };
    }

    const api = this.api;
    if (!api) {
      const msg = "Not connected to a server.";
      this.pushToast("error", "Move failed", msg);
      return { ok: false, error: msg };
    }

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = this.activeJoinToken;
    const expectedAdminToken = this.adminBearerToken;
    const isSameScope = () =>
      !this.disposed &&
      expectedScope === this.sessionScopeGeneration &&
      expectedServerUrl === this.state.serverUrl &&
      expectedIdentity === this.effectiveLocalIdentity() &&
      expectedToken === this.activeJoinToken;

    const participant = this.state.participants.find((p) => p.identity === trimmedIdentity);
    const displayName = preferredDisplayLabel({
      displayName: participant?.display_name,
      userId: trimmedIdentity,
      isGuest: !isInternalUserId(trimmedIdentity),
    });
    const targetName = this.resolveChannelName(trimmedTarget);
    const sourceChannel = this.state.channels.find((c) => c.id === trimmedSource);
    const sourceRoomName = sourceChannel?.room_name || trimmedSource;
    const trimmedReason = typeof options.reason === "string" ? options.reason.trim() : "";
    const password = typeof options.password === "string" && options.password.length > 0
      ? options.password
      : undefined;
    const secretsToRedact = [expectedToken, expectedAdminToken, password];

    const runAdminMoveFallback = async (): Promise<MoveParticipantResult> => {
      if (!isSameScope() || expectedAdminToken !== this.adminBearerToken) {
        return { ok: false, stale: true };
      }
      try {
        await api.adminMoveParticipant(
          sourceRoomName,
          trimmedIdentity,
          {
            target_channel_id: trimmedTarget,
            ...(trimmedReason ? { reason: trimmedReason } : {}),
          },
          expectedAdminToken,
        );
        if (!isSameScope() || expectedAdminToken !== this.adminBearerToken) {
          return { ok: false, stale: true };
        }
        this.pushToast("success", "Participant moved", `${displayName} → ${targetName}`);
        await this.refreshServerData();
        if (!isSameScope() || expectedAdminToken !== this.adminBearerToken) {
          return { ok: false, stale: true };
        }
        return { ok: true, mode: "admin_move" };
      } catch (adminErr) {
        if (!isSameScope() || expectedAdminToken !== this.adminBearerToken) {
          return { ok: false, stale: true };
        }
        const message = describeMoveError(adminErr, secretsToRedact);
        this.pushToast("error", "Move failed", message);
        return { ok: false, error: message };
      }
    };

    const trimmedToken = expectedToken?.trim() ?? "";
    if (!trimmedToken) {
      if (
        shouldFallbackToAdminMove({
          canModerateParticipants: this.state.canModerateParticipants,
          activeJoinToken: expectedToken,
        })
      ) {
        return runAdminMoveFallback();
      }
      const message = "Join a voice channel before moving participants.";
      this.pushToast("error", "Move failed", message);
      return { ok: false, error: message };
    }

    try {
      await api.moveChannelParticipant(
        trimmedSource,
        trimmedIdentity,
        {
          target_channel_id: trimmedTarget,
          ...(trimmedReason ? { reason: trimmedReason } : {}),
          ...(password ? { password } : {}),
        },
        trimmedToken,
      );
      if (!isSameScope()) {
        return { ok: false, stale: true };
      }
      this.pushToast("success", "Participant moved", `${displayName} → ${targetName}`);
      await this.refreshServerData();
      if (!isSameScope()) {
        return { ok: false, stale: true };
      }
      return { ok: true, mode: "acl_move" };
    } catch (err) {
      if (!isSameScope()) {
        return { ok: false, stale: true };
      }
      if (
        err instanceof MumboAPIError &&
        shouldFallbackToAdminMove({
          canModerateParticipants: this.state.canModerateParticipants,
          activeJoinToken: expectedToken,
          aclError: err,
        })
      ) {
        return runAdminMoveFallback();
      }
      const message = describeMoveError(err, secretsToRedact);
      if (err instanceof MumboAPIError && err.status === 403 && err.code === "channel_password_required") {
        return { ok: false, passwordRequired: true, error: message };
      }
      if (err instanceof MumboAPIError && err.status === 403 && err.code === "invalid_channel_password") {
        return { ok: false, passwordRequired: true, invalidPassword: true, error: message };
      }
      this.pushToast("error", "Move failed", message);
      return { ok: false, error: message };
    }
  }

  async uploadDirectImageAttachment(
    peerIdentity: string,
    fileOrBlob: Blob,
    filename?: string,
  ): Promise<PendingAttachmentState | null> {
    const trimmedPeer = peerIdentity.trim();
    if (!trimmedPeer) return null;
    const scopeKey = `dm:${trimmedPeer}`;
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) {
      this.pushToast("error", "Sign in required", "Join a channel first to send images in direct messages.");
      return null;
    }
    if (!isAllowedAttachmentMimeType(fileOrBlob.type)) {
      this.pushToast("error", "Unsupported image", "Only PNG, JPEG, WebP, and GIF images are allowed.");
      return null;
    }
    const existing = this.state.pendingAttachmentsByChannel[scopeKey] ?? [];
    if (existing.length >= ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage) {
      this.pushToast(
        "error",
        "Attachment limit reached",
        `You can attach up to ${ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage} images per message.`,
      );
      return null;
    }

    const localId = `pending-${Date.now()}-${this.nextAttachmentSeq++}`;
    const safeName = sanitizeUploadFilename(filename ?? "image.jpg");
    const previewUrl = this.safeCreateObjectUrl(fileOrBlob);
    const initial: PendingAttachmentState = {
      localId,
      channelId: scopeKey,
      filename: safeName,
      mimeType: fileOrBlob.type,
      previewUrl,
      status: "compressing",
      progress: 0.15,
    };
    this.pendingUploadBlobs.set(localId, { blob: fileOrBlob, filename: safeName, channelId: scopeKey });
    this.appendPendingAttachment(scopeKey, initial);

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = token;
    const isSameScope = () =>
      !this.disposed &&
      expectedScope === this.sessionScopeGeneration &&
      expectedServerUrl === this.state.serverUrl &&
      expectedIdentity === this.effectiveLocalIdentity() &&
      expectedToken === this.activeJoinToken;

    try {
      const compressed = await compressImageBlob(fileOrBlob, safeName, ATTACHMENT_UPLOAD_LIMITS);
      if (!isSameScope() || this.canceledPendingIds.has(localId)) {
        this.canceledPendingIds.delete(localId);
        return null;
      }
      this.pendingUploadBlobs.set(localId, {
        blob: compressed.blob,
        filename: compressed.filename,
        channelId: scopeKey,
      });
      this.updatePendingAttachment(scopeKey, localId, {
        filename: compressed.filename,
        mimeType: compressed.mimeType,
        status: "uploading",
        progress: 0.55,
      });

      const attachment = await api.uploadAttachment({
        file: compressed.blob,
        filename: compressed.filename,
        recipientIdentity: trimmedPeer,
        token: expectedToken,
      });
      if (!isSameScope() || this.canceledPendingIds.has(localId)) {
        this.canceledPendingIds.delete(localId);
        return null;
      }

      this.pendingUploadBlobs.delete(localId);
      const updated = this.updatePendingAttachment(scopeKey, localId, {
        status: "uploaded",
        progress: 1,
        attachment,
        errorMessage: undefined,
      });
      this.patch({
        attachmentsById: {
          ...this.state.attachmentsById,
          [attachment.id]: attachment,
        },
      });
      return updated;
    } catch {
      if (!isSameScope() || this.canceledPendingIds.has(localId)) {
        this.canceledPendingIds.delete(localId);
        return null;
      }
      const failed = this.updatePendingAttachment(scopeKey, localId, {
        status: "failed",
        progress: 0,
        errorMessage: "Image could not be uploaded.",
      });
      this.pushToast("error", "Upload failed", "Image could not be uploaded.");
      return failed;
    }
  }

  async uploadImageAttachment(
    channelId: string,
    fileOrBlob: Blob,
    filename?: string,
  ): Promise<PendingAttachmentState | null> {
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token || this.state.joinedChannelId !== channelId) {
      this.pushToast("error", "Join channel to attach images", "Image uploads require an active voice session.");
      return null;
    }
    if (!isAllowedAttachmentMimeType(fileOrBlob.type)) {
      this.pushToast("error", "Unsupported image", "Only PNG, JPEG, WebP, and GIF images are allowed.");
      return null;
    }
    const existing = this.state.pendingAttachmentsByChannel[channelId] ?? [];
    if (existing.length >= ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage) {
      this.pushToast(
        "error",
        "Attachment limit reached",
        `You can attach up to ${ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage} images per message.`,
      );
      return null;
    }

    const localId = `pending-${Date.now()}-${this.nextAttachmentSeq++}`;
    const safeName = sanitizeUploadFilename(filename ?? "image.jpg");
    const previewUrl = this.safeCreateObjectUrl(fileOrBlob);
    const initial: PendingAttachmentState = {
      localId,
      channelId,
      filename: safeName,
      mimeType: fileOrBlob.type,
      previewUrl,
      status: "compressing",
      progress: 0.15,
    };
    this.pendingUploadBlobs.set(localId, { blob: fileOrBlob, filename: safeName, channelId });
    this.appendPendingAttachment(channelId, initial);

    try {
      const compressed = await compressImageBlob(fileOrBlob, safeName, ATTACHMENT_UPLOAD_LIMITS);
      if (this.canceledPendingIds.has(localId) || this.disposed) {
        this.canceledPendingIds.delete(localId);
        return null;
      }
      this.pendingUploadBlobs.set(localId, {
        blob: compressed.blob,
        filename: compressed.filename,
        channelId,
      });
      this.updatePendingAttachment(channelId, localId, {
        filename: compressed.filename,
        mimeType: compressed.mimeType,
        status: "uploading",
        progress: 0.55,
      });

      const currentToken = this.activeJoinToken;
      if (!currentToken || !this.api) {
        throw new Error("Voice session ended before upload completed.");
      }

      const attachment = await this.api.uploadAttachment({
        file: compressed.blob,
        filename: compressed.filename,
        channelId,
        token: currentToken,
      });
      if (this.canceledPendingIds.has(localId) || this.disposed) {
        this.canceledPendingIds.delete(localId);
        return null;
      }

      this.pendingUploadBlobs.delete(localId);
      const updated = this.updatePendingAttachment(channelId, localId, {
        status: "uploaded",
        progress: 1,
        attachment,
        errorMessage: undefined,
      });
      this.patch({
        attachmentsById: {
          ...this.state.attachmentsById,
          [attachment.id]: attachment,
        },
      });
      return updated;
    } catch (err) {
      if (this.canceledPendingIds.has(localId) || this.disposed) {
        this.canceledPendingIds.delete(localId);
        return null;
      }
      const message = redactSecretsFromError(
        err instanceof Error ? err.message : "Failed to upload image",
        [this.activeJoinToken],
      );
      const failed = this.updatePendingAttachment(channelId, localId, {
        status: "failed",
        progress: 0,
        errorMessage: message,
      });
      this.pushToast("error", "Upload failed", message);
      return failed;
    }
  }

  async retryPendingAttachment(
    channelId: string,
    localId: string,
  ): Promise<PendingAttachmentState | null> {
    const stored = this.pendingUploadBlobs.get(localId);
    const api = this.api;
    const token = this.activeJoinToken;
    if (!stored || stored.channelId !== channelId || !api || !token) {
      return null;
    }
    this.canceledPendingIds.delete(localId);
    this.updatePendingAttachment(channelId, localId, {
      status: "uploading",
      progress: 0.45,
      errorMessage: undefined,
    });

    try {
      let uploadBlob = stored.blob;
      let uploadName = stored.filename;
      if (uploadBlob.size > ATTACHMENT_UPLOAD_LIMITS.maxUploadBytes) {
        const compressed = await compressImageBlob(uploadBlob, uploadName, ATTACHMENT_UPLOAD_LIMITS);
        uploadBlob = compressed.blob;
        uploadName = compressed.filename;
        this.pendingUploadBlobs.set(localId, { blob: uploadBlob, filename: uploadName, channelId });
      }
      if (this.canceledPendingIds.has(localId) || this.disposed) {
        this.canceledPendingIds.delete(localId);
        return null;
      }

      const isDirectScope = channelId.startsWith("dm:");
      const attachment = await api.uploadAttachment({
        file: uploadBlob,
        filename: uploadName,
        ...(isDirectScope
          ? { recipientIdentity: channelId.slice(3) }
          : { channelId }),
        token,
      });
      if (this.canceledPendingIds.has(localId) || this.disposed) {
        this.canceledPendingIds.delete(localId);
        return null;
      }

      this.pendingUploadBlobs.delete(localId);
      const updated = this.updatePendingAttachment(channelId, localId, {
        status: "uploaded",
        progress: 1,
        attachment,
        errorMessage: undefined,
      });
      this.patch({
        attachmentsById: {
          ...this.state.attachmentsById,
          [attachment.id]: attachment,
        },
      });
      return updated;
    } catch (err) {
      if (this.canceledPendingIds.has(localId) || this.disposed) {
        this.canceledPendingIds.delete(localId);
        return null;
      }
      const message = redactSecretsFromError(
        err instanceof Error ? err.message : "Failed to upload image",
        [this.activeJoinToken],
      );
      return this.updatePendingAttachment(channelId, localId, {
        status: "failed",
        progress: 0,
        errorMessage: message,
      });
    }
  }

  cancelPendingAttachment(channelId: string, localId: string): void {
    this.canceledPendingIds.add(localId);
    this.removePendingAttachment(channelId, localId);
  }

  removePendingAttachment(channelId: string, localId: string): void {
    this.canceledPendingIds.add(localId);
    this.pendingUploadBlobs.delete(localId);
    const list = this.state.pendingAttachmentsByChannel[channelId];
    if (!list) return;
    const target = list.find((item) => item.localId === localId);
    if (target?.previewUrl) {
      this.safeRevokeObjectUrl(target.previewUrl);
    }
    const nextList = list.filter((item) => item.localId !== localId);
    const nextMap = { ...this.state.pendingAttachmentsByChannel };
    if (nextList.length > 0) {
      nextMap[channelId] = nextList;
    } else {
      delete nextMap[channelId];
    }
    this.patch({ pendingAttachmentsByChannel: nextMap });
  }

  async loadAttachmentPreviewUrl(
    attachmentId: string,
    variant: AttachmentVariant = "thumb",
    options?: { forceRevalidate?: boolean; signal?: AbortSignal },
  ): Promise<string | null> {
    try {
      return await this.loadAttachmentPreviewUrlOrThrow(attachmentId, variant, options);
    } catch {
      return null;
    }
  }

  private async loadAttachmentPreviewUrlOrThrow(
    attachmentId: string,
    variant: AttachmentVariant = "thumb",
    options?: { forceRevalidate?: boolean; signal?: AbortSignal },
  ): Promise<string | null> {
    if (!isValidAttachmentId(attachmentId)) return null;
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) return null;

    const scope = {
      serverUrl: this.state.serverUrl,
      identity: this.effectiveLocalIdentity(),
      attachmentId,
      variant,
    };
    if (this.state.originalDownloadStatesById[attachmentId]?.status === "expired") {
      return null;
    }
    if (variant === "live_video" && this.isLiveVideoBlockedByE2EE(attachmentId)) {
      return null;
    }
    const cached = this.attachmentCache.get(scope);
    if (cached && !options?.forceRevalidate) {
      return cached.objectUrl;
    }

    const cacheKey = buildAttachmentCacheKey(scope);
    const existingFlight = this.inflightAttachmentLoads.get(cacheKey);
    if (existingFlight) {
      return existingFlight;
    }

    const expectedEpoch = this.attachmentEpoch;
    let promise: Promise<string | null> | undefined;
    promise = (async (): Promise<string | null> => {
      try {
        const result = await api.downloadAttachment(attachmentId, {
          token,
          variant,
          ifNoneMatch: cached?.eTag ?? null,
          signal: options?.signal,
        });
        // Ensure session/epoch did not change or disconnect while fetch was in flight.
        if (
          this.disposed ||
          this.attachmentEpoch !== expectedEpoch ||
          this.activeJoinToken !== token ||
          this.state.serverUrl !== scope.serverUrl ||
          this.effectiveLocalIdentity() !== scope.identity
        ) {
          return null;
        }
        if (result.status === "not_modified") {
          const refreshed = this.attachmentCache.touchETag(scope, result.eTag);
          if (refreshed) {
            return refreshed.objectUrl;
          }
          // Entry was evicted/revoked while the conditional GET was in flight; re-fetch fresh bytes.
          const fallback = await api.downloadAttachment(attachmentId, {
            token,
            variant,
            signal: options?.signal,
          });
          if (
            this.disposed ||
            this.attachmentEpoch !== expectedEpoch ||
            this.activeJoinToken !== token ||
            this.state.serverUrl !== scope.serverUrl ||
            this.effectiveLocalIdentity() !== scope.identity ||
            fallback.status !== "ok"
          ) {
            return null;
          }
          return this.storeDownloadedAttachment(scope, attachmentId, token, expectedEpoch, fallback);
        }
        if (result.status !== "ok") {
          return null;
        }
        return this.storeDownloadedAttachment(scope, attachmentId, token, expectedEpoch, result);
      } catch (err) {
        if (
          !this.disposed &&
          this.attachmentEpoch === expectedEpoch &&
          this.activeJoinToken === token &&
          this.state.serverUrl === scope.serverUrl &&
          this.effectiveLocalIdentity() === scope.identity &&
          isAttachmentExpiredError(err)
        ) {
          this.markAttachmentExpired(attachmentId);
        }
        throw err;
      } finally {
        if (this.inflightAttachmentLoads.get(cacheKey) === promise) {
          this.inflightAttachmentLoads.delete(cacheKey);
        }
      }
    })();

    this.inflightAttachmentLoads.set(cacheKey, promise);
    return promise;
  }

  private storeDownloadedAttachment(
    scope: { serverUrl: string; identity: string; attachmentId: string; variant: AttachmentVariant },
    attachmentId: string,
    token: string,
    expectedEpoch: number,
    result: Extract<AttachmentDownloadResult, { status: "ok" }>,
  ): string | null {
    if (scope.variant === "live_video" && !isAllowedLiveVideoMimeType(result.mimeType)) {
      return null;
    }
    const blob = result.blob ?? new Blob([result.data], { type: result.mimeType });
    const objectUrl = this.safeCreateObjectUrl(blob);
    if (!objectUrl) {
      return null;
    }
    if (
      this.disposed ||
      this.attachmentEpoch !== expectedEpoch ||
      this.activeJoinToken !== token ||
      this.state.serverUrl !== scope.serverUrl ||
      this.effectiveLocalIdentity() !== scope.identity
    ) {
      this.safeRevokeObjectUrl(objectUrl);
      return null;
    }
    this.attachmentCache.set(scope, {
      objectUrl,
      byteLength: result.data.byteLength,
      mimeType: result.mimeType,
      eTag: result.eTag,
      metadata: this.state.attachmentsById[attachmentId],
    });
    return objectUrl;
  }

  /**
   * Transitions an attachment into terminal `expired` state (`410 Gone` / `attachment_expired`),
   * evicting all cached `blob:` URLs across variants without emitting an error toast.
   */
  markAttachmentExpired(attachmentId: string): void {
    if (!isValidAttachmentId(attachmentId)) return;
    this.liveVideoConsumerCounts.delete(
      buildAttachmentCacheKey({
        serverUrl: this.state.serverUrl,
        identity: this.effectiveLocalIdentity(),
        attachmentId,
        variant: "live_video",
      }),
    );
    this.attachmentCache.deleteAllVariants(this.state.serverUrl, this.effectiveLocalIdentity(), attachmentId);
    this.prefetchedDimensionsById.delete(attachmentId);
    this.originalDownloadQueue.markExpired(attachmentId);
  }

  private isLiveVideoBlockedByE2EE(attachmentId: string): boolean {
    if (this.state.attachmentsById[attachmentId]?.encrypted === true) {
      return true;
    }
    if (this.state.e2eeEnabled) {
      return true;
    }
    const activeChannelId = this.state.selectedChannelId ?? this.state.joinedChannelId;
    if (activeChannelId) {
      const channel = this.state.channels.find((ch) => ch.id === activeChannelId);
      if (channel?.e2ee_enabled) {
        return true;
      }
    }
    return false;
  }

  /**
   * Loads the Live Photo companion video (`variant=live_video`) into the bounded LRU
   * object-URL cache. Fails closed for encrypted/E2EE and expired attachments.
   */
  async loadLiveVideoUrl(
    attachmentId: string,
    options?: { forceRevalidate?: boolean; signal?: AbortSignal },
  ): Promise<string | null> {
    if (this.disposed || !isValidAttachmentId(attachmentId)) return null;
    if (this.state.originalDownloadStatesById[attachmentId]?.status === "expired") return null;
    if (this.isLiveVideoBlockedByE2EE(attachmentId)) return null;
    const cacheKey = buildAttachmentCacheKey({
      serverUrl: this.state.serverUrl,
      identity: this.effectiveLocalIdentity(),
      attachmentId,
      variant: "live_video",
    });
    const expectedEpoch = this.attachmentEpoch;
    this.liveVideoConsumerCounts.set(cacheKey, (this.liveVideoConsumerCounts.get(cacheKey) ?? 0) + 1);
    const url = await this.loadAttachmentPreviewUrl(attachmentId, "live_video", options);
    if (!url) {
      if (this.attachmentEpoch === expectedEpoch) {
        const nextCount = (this.liveVideoConsumerCounts.get(cacheKey) ?? 1) - 1;
        if (nextCount <= 0) {
          this.liveVideoConsumerCounts.delete(cacheKey);
        } else {
          this.liveVideoConsumerCounts.set(cacheKey, nextCount);
        }
      }
      return null;
    }
    if (this.attachmentEpoch !== expectedEpoch) {
      return null;
    }
    return url;
  }

  /**
   * Fetches an HTTP `Range` slice of a Live Photo companion video (`206 Partial Content` or `200`).
   * Never stores partial slices in the full object-URL cache and fails closed on E2EE/expired media.
   */
  async loadLiveVideoRange(
    attachmentId: string,
    range: string,
    options?: { signal?: AbortSignal },
  ): Promise<{
    data: ArrayBuffer;
    mimeType: string;
    contentRange: string | null;
    isPartial: boolean;
  } | null> {
    if (this.disposed || !isValidAttachmentId(attachmentId)) return null;
    const trimmedRange = range.trim();
    if (!trimmedRange) return null;
    if (this.state.originalDownloadStatesById[attachmentId]?.status === "expired") return null;
    if (this.isLiveVideoBlockedByE2EE(attachmentId)) return null;
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) return null;

    const expectedEpoch = this.attachmentEpoch;
    const expectedServer = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    try {
      const result = await api.downloadAttachment(attachmentId, {
        token,
        variant: "live_video",
        range: trimmedRange,
        signal: options?.signal,
      });
      if (
        this.disposed ||
        this.attachmentEpoch !== expectedEpoch ||
        this.activeJoinToken !== token ||
        this.state.serverUrl !== expectedServer ||
        this.effectiveLocalIdentity() !== expectedIdentity ||
        result.status !== "ok"
      ) {
        return null;
      }
      if (!isAllowedLiveVideoMimeType(result.mimeType)) {
        return null;
      }
      return {
        data: result.data,
        mimeType: result.mimeType,
        contentRange: result.contentRange ?? null,
        isPartial: Boolean(result.isPartial),
      };
    } catch (err) {
      if (
        !this.disposed &&
        this.attachmentEpoch === expectedEpoch &&
        this.activeJoinToken === token &&
        this.state.serverUrl === expectedServer &&
        this.effectiveLocalIdentity() === expectedIdentity &&
        isAttachmentExpiredError(err)
      ) {
        this.markAttachmentExpired(attachmentId);
      }
      return null;
    }
  }

  /**
   * Releases one consumer lease on the cached `live_video` object URL for an attachment.
   * Only evicts and revokes the underlying `blob:` URL once the final active consumer releases it.
   */
  releaseLiveVideoUrl(attachmentId: string): void {
    if (!isValidAttachmentId(attachmentId)) return;
    const scope = {
      serverUrl: this.state.serverUrl,
      identity: this.effectiveLocalIdentity(),
      attachmentId,
      variant: "live_video" as const,
    };
    const cacheKey = buildAttachmentCacheKey(scope);
    const current = this.liveVideoConsumerCounts.get(cacheKey);
    if (current === undefined || current <= 0) {
      return;
    }
    if (current > 1) {
      this.liveVideoConsumerCounts.set(cacheKey, current - 1);
      return;
    }
    this.liveVideoConsumerCounts.delete(cacheKey);
    this.attachmentCache.delete(scope);
  }

  async downloadAttachmentFile(
    attachmentId: string,
  ): Promise<{ blob: Blob; filename: string; mimeType: string } | null> {
    if (!isValidAttachmentId(attachmentId)) return null;
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) return null;

    try {
      const result = await api.downloadAttachment(attachmentId, {
        token,
        variant: "original",
      });
      if (result.status !== "ok") return null;
      const blob = result.blob ?? new Blob([result.data], { type: result.mimeType });
      const ext =
        result.mimeType === "image/png"
          ? "png"
          : result.mimeType === "image/webp"
            ? "webp"
            : result.mimeType === "image/gif"
              ? "gif"
              : "jpg";
      return {
        blob,
        filename: sanitizeUploadFilename(`${attachmentId}.${ext}`, ext),
        mimeType: result.mimeType,
      };
    } catch (err) {
      if (isAttachmentExpiredError(err)) {
        this.markAttachmentExpired(attachmentId);
      }
      return null;
    }
  }

  getAttachmentCacheStats(): ReturnType<BoundedAttachmentObjectUrlCache["getStats"]> {
    return this.attachmentCache.getStats();
  }

  getCachedAttachmentUrl(
    attachmentId: string,
    variant: AttachmentVariant = "original",
  ): string | null {
    if (!isValidAttachmentId(attachmentId)) return null;
    const cached = this.attachmentCache.get({
      serverUrl: this.state.serverUrl,
      identity: this.effectiveLocalIdentity(),
      attachmentId,
      variant,
    });
    return cached?.objectUrl ?? null;
  }

  getPrefetchedDimensions(attachmentId: string): { width: number; height: number } | null {
    return this.prefetchedDimensionsById.get(attachmentId) ?? null;
  }

  getOriginalDownloadState(attachmentId: string): OriginalDownloadState {
    return this.originalDownloadQueue.getState(attachmentId);
  }

  enqueueEagerOriginalDownloads(attachmentIds: readonly string[]): void {
    if (this.disposed || !this.api || !this.activeJoinToken) return;
    const validIds = attachmentIds.filter(
      (id) =>
        isValidAttachmentId(id) &&
        this.state.originalDownloadStatesById[id]?.status !== "expired",
    );
    if (validIds.length === 0) return;
    this.originalDownloadQueue.enqueue(validIds, (attachmentId, context) =>
      this.downloadOriginalForQueue(attachmentId, context),
    );
  }

  retryOriginalDownload(attachmentId: string): void {
    if (this.disposed || !this.api || !this.activeJoinToken) return;
    if (!isValidAttachmentId(attachmentId)) return;
    if (this.state.originalDownloadStatesById[attachmentId]?.status === "expired") return;
    this.originalDownloadQueue.retry(attachmentId, (id, context) =>
      this.downloadOriginalForQueue(id, context),
    );
  }

  cancelHoverPrefetch(attachmentId: string): void {
    this.originalDownloadQueue.cancelHoverPrefetch(attachmentId);
  }

  clearOriginalDownloadsForChannelSwitch(): void {
    this.attachmentEpoch += 1;
    this.originalDownloadQueue.clearForChannelSwitch();
    this.inflightAttachmentLoads.clear();
    this.liveVideoConsumerCounts.clear();
    this.prefetchedDimensionsById.clear();
    this.attachmentCache.clearAll();
    this.patch({
      originalDownloadStatesById: {},
      attachmentCacheEpoch: this.attachmentEpoch,
    });
  }

  private async downloadOriginalForQueue(
    attachmentId: string,
    context: { signal: AbortSignal },
  ): Promise<string | null> {
    const url = await this.loadAttachmentPreviewUrlOrThrow(attachmentId, "original", {
      signal: context.signal,
    });
    if (url && !context.signal.aborted) {
      void this.decodeOriginalDimensions(attachmentId, url);
    }
    return url;
  }

  private async decodeOriginalDimensions(attachmentId: string, url: string): Promise<void> {
    if (this.prefetchedDimensionsById.has(attachmentId) || typeof Image !== "function") {
      return;
    }
    const expectedScope = this.sessionScopeGeneration;
    const expectedToken = this.activeJoinToken;
    const expectedEpoch = this.attachmentEpoch;
    await new Promise<void>((resolve) => {
      const img = new Image();
      const done = () => {
        if (
          expectedScope === this.sessionScopeGeneration &&
          expectedToken === this.activeJoinToken &&
          expectedEpoch === this.attachmentEpoch &&
          img.naturalWidth > 0 &&
          img.naturalHeight > 0
        ) {
          this.prefetchedDimensionsById.set(attachmentId, {
            width: img.naturalWidth,
            height: img.naturalHeight,
          });
        }
        resolve();
      };
      img.onload = done;
      img.onerror = () => resolve();
      img.src = url;
      if (typeof img.decode === "function") {
        void img.decode().then(done).catch(() => resolve());
      }
    });
  }

  /**
   * Prefetches the `"original"` image blob into the bounded LRU cache and
   * decodes `naturalWidth` / `naturalHeight` ahead of Quick Look presentation
   * so opening the modal is single-phase with zero flash and zero size jump.
   * Joining an eager download never cancels it on unhover.
   */
  async prefetchAttachmentOriginal(attachmentId: string): Promise<string | null> {
    if (!isValidAttachmentId(attachmentId)) return null;
    this.enqueueEagerOriginalDownloads([attachmentId]);
    const url = await this.loadAttachmentPreviewUrl(attachmentId, "original");
    if (!url) return null;
    await this.decodeOriginalDimensions(attachmentId, url);
    return url;
  }

  // MARK: - Persistent Chat History & Authoritative Read Receipts (#523)

  private extractChannelUnreadCounts(
    channels: readonly Channel[],
    base: Readonly<Record<string, number>>,
  ): Record<string, number> {
    const next: Record<string, number> = { ...base };
    for (const ch of channels) {
      if (typeof ch.unread_count === "number" && Number.isFinite(ch.unread_count)) {
        next[ch.id] = Math.max(0, Math.floor(ch.unread_count));
      }
    }
    return next;
  }

  async loadChannelHistory(
    channelId: string,
    options: { before?: string; limit?: number } = {},
  ): Promise<boolean> {
    const api = this.api;
    if (!api || !channelId.trim()) return false;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = this.activeJoinToken;
    const startEventSeq = this.eventSequenceApplied;
    try {
      const res = await api.listChannelMessages(channelId, {
        before: options.before,
        limit: options.limit ?? 50,
        token: expectedToken ?? undefined,
      });
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        expectedToken !== this.activeJoinToken
      ) {
        return false;
      }

      const incomingEntries = res.messages
        .slice()
        .reverse()
        .map((dto) => dtoToChatMessageEntry(dto, channelId));
      const existingEntries = this.state.messagesByChannel[channelId] ?? [];
      const mergedMessages = dedupeAndMergeMessages(existingEntries, incomingEntries);

      let nextReadCursorsByChannel = this.state.readCursorsByChannel;
      let nextUnreadByChannel = this.state.unreadCountByChannel;
      const isFreshSnapshot = this.eventSequenceApplied === startEventSeq;

      if (res.read_cursor) {
        const currentList = nextReadCursorsByChannel[channelId] ?? [];
        const existingSelf = currentList.find((c) => c.identity === res.read_cursor!.identity);
        const isAdvancingOrInitial =
          !existingSelf || shouldAdvanceReadCursor(existingSelf, res.read_cursor);
        const reportedSelf = this.lastReportedChannelCursorByChannel.get(channelId);
        const notBehindLocalReported =
          !reportedSelf || !shouldAdvanceReadCursor(res.read_cursor, reportedSelf);

        nextReadCursorsByChannel = {
          ...nextReadCursorsByChannel,
          [channelId]: mergeChannelReadCursors(currentList, [res.read_cursor]),
        };

        if (
          isFreshSnapshot &&
          this.state.selectedChannelId !== channelId &&
          isAdvancingOrInitial &&
          notBehindLocalReported
        ) {
          nextUnreadByChannel = {
            ...nextUnreadByChannel,
            [channelId]: Math.max(0, Math.floor(res.read_cursor.unread_count)),
          };
        }
      }

      if (res.read_cursors && res.read_cursors.length > 0) {
        const currentList = nextReadCursorsByChannel[channelId] ?? [];
        nextReadCursorsByChannel = {
          ...nextReadCursorsByChannel,
          [channelId]: mergeChannelReadCursors(currentList, res.read_cursors),
        };
      }

      this.patch({
        messagesByChannel: {
          ...this.state.messagesByChannel,
          [channelId]: mergedMessages,
        },
        readCursorsByChannel: nextReadCursorsByChannel,
        unreadCountByChannel: nextUnreadByChannel,
      });
      if (
        this.activeJoinToken &&
        (channelId === this.state.selectedChannelId || channelId === this.state.joinedChannelId)
      ) {
        this.enqueueEagerOriginalDownloads(collectNewestFirstAttachmentIds(mergedMessages));
        this.reportLatestReadForChannel(channelId);
      }
      return true;
    } catch {
      return false;
    }
  }

  /**
   * Re-fires `scheduleMarkChannelRead` on the latest sent chat message in the channel
   * (used on join-time transitions and post-history hydration).
   */
  reportLatestReadForChannel(channelId: string): void {
    const trimmed = channelId.trim();
    if (!trimmed || !this.activeJoinToken) return;
    const entries = this.state.messagesByChannel[trimmed] ?? [];
    for (let i = entries.length - 1; i >= 0; i -= 1) {
      const msg = entries[i];
      if (msg.kind === "chat" && msg.status === "sent" && msg.id.trim().length > 0) {
        this.scheduleMarkChannelRead(trimmed, msg.id, msg.seq);
        break;
      }
    }
  }

  /**
   * Returns a cached user avatar object URL when present and not invalidated by a new ETag.
   */
  getCachedUserAvatarUrl(userId: string, knownETag?: string): string | null {
    const trimmedId = userId.trim();
    if (!trimmedId) return null;
    const entry = this.userAvatarCache.get(trimmedId);
    if (!entry || entry.notFound || !entry.objectUrl) return null;
    const normalizedKnown = knownETag?.trim() || null;
    if (normalizedKnown && entry.eTag && entry.eTag !== normalizedKnown && entry.knownETag !== normalizedKnown) {
      return null;
    }
    return entry.objectUrl;
  }

  /**
   * Loads a user's avatar via `GET /api/v1/users/{id}/avatar` with header-only
   * `Authorization: Bearer <token>`, ETag revalidation (`If-None-Match`), negative
   * 404 caching, and strict session-scope guards across all async boundaries.
   */
  async loadUserAvatarUrl(userId: string, knownETag?: string): Promise<string | null> {
    const trimmedId = userId.trim();
    const api = this.api;
    if (!trimmedId || !api || this.disposed || !this.activeJoinToken) return null;

    const normalizedKnown = knownETag?.trim() || null;
    const existing = this.userAvatarCache.get(trimmedId);
    if (existing) {
      const etagMatches =
        !normalizedKnown ||
        existing.eTag === normalizedKnown ||
        existing.knownETag === normalizedKnown;
      if (existing.notFound && etagMatches) {
        return null;
      }
      if (existing.objectUrl && etagMatches) {
        return existing.objectUrl;
      }
    }

    const inflightKey = `${this.sessionScopeGeneration}:${trimmedId}:${normalizedKnown ?? ""}`;
    const inflight = this.inflightUserAvatarLoads.get(inflightKey);
    if (inflight) return inflight;

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = this.activeJoinToken;

    const task = (async (): Promise<string | null> => {
      try {
        const res = await api.getUserAvatar(trimmedId, {
          token: expectedToken ?? undefined,
          // Only send If-None-Match when cached bytes actually exist locally;
          // sending a cursor ETag on a cold cache causes a 304 empty body.
          ifNoneMatch: existing?.objectUrl ? (existing.eTag ?? undefined) : undefined,
        });
        if (
          this.disposed ||
          expectedScope !== this.sessionScopeGeneration ||
          expectedServerUrl !== this.state.serverUrl ||
          expectedIdentity !== this.effectiveLocalIdentity() ||
          expectedToken !== this.activeJoinToken
        ) {
          return null;
        }
        if (res.status === "not_found") {
          if (existing?.objectUrl) {
            this.safeRevokeObjectUrl(existing.objectUrl);
          }
          this.userAvatarCache.set(trimmedId, {
            objectUrl: null,
            eTag: null,
            notFound: true,
            knownETag: normalizedKnown,
          });
          return null;
        }
        if (res.status === "not_modified") {
          if (existing?.objectUrl) {
            this.userAvatarCache.set(trimmedId, {
              ...existing,
              eTag: res.eTag ?? existing.eTag,
              knownETag: normalizedKnown ?? existing.knownETag,
            });
            return existing.objectUrl;
          }
          return null;
        }
        const nextUrl = this.createObjectUrl(res.blob);
        if (existing?.objectUrl && existing.objectUrl !== nextUrl) {
          this.safeRevokeObjectUrl(existing.objectUrl);
        }
        this.userAvatarCache.set(trimmedId, {
          objectUrl: nextUrl,
          eTag: res.eTag ?? normalizedKnown,
          notFound: false,
          knownETag: normalizedKnown,
        });
        return nextUrl;
      } catch {
        if (
          this.disposed ||
          expectedScope !== this.sessionScopeGeneration ||
          expectedServerUrl !== this.state.serverUrl ||
          expectedIdentity !== this.effectiveLocalIdentity() ||
          expectedToken !== this.activeJoinToken
        ) {
          return null;
        }
        return existing?.objectUrl ?? null;
      } finally {
        this.inflightUserAvatarLoads.delete(inflightKey);
      }
    })();

    this.inflightUserAvatarLoads.set(inflightKey, task);
    return task;
  }

  private clearUserAvatarCache(): void {
    for (const entry of this.userAvatarCache.values()) {
      if (entry.objectUrl) {
        this.safeRevokeObjectUrl(entry.objectUrl);
      }
    }
    this.userAvatarCache.clear();
    this.inflightUserAvatarLoads.clear();
  }

  async refreshChannelReadCursors(channelId: string): Promise<boolean> {
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token || !channelId.trim()) return false;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const startEventSeq = this.eventSequenceApplied;
    try {
      const res = await api.getChannelReadCursors(channelId, token);
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        token !== this.activeJoinToken ||
        this.eventSequenceApplied !== startEventSeq
      ) {
        return false;
      }
      const existingList = this.state.readCursorsByChannel[channelId] ?? [];
      this.patch({
        readCursorsByChannel: {
          ...this.state.readCursorsByChannel,
          [channelId]: mergeChannelReadCursors(existingList, res.read_cursors),
        },
      });
      return true;
    } catch {
      return false;
    }
  }

  scheduleMarkChannelRead(channelId: string, messageId: string, seq?: number): void {
    const trimmedChannel = channelId.trim();
    const trimmedMsg = messageId.trim();
    if (!trimmedChannel || !trimmedMsg || !this.activeJoinToken) return;
    const lastReported = this.lastReportedChannelCursorByChannel.get(trimmedChannel);
    if (
      lastReported &&
      !shouldAdvanceReadCursor(lastReported, {
        last_read_message_id: trimmedMsg,
        last_read_seq: seq,
      })
    ) {
      return;
    }
    const existingTimer = this.channelReadDebounceTimers.get(trimmedChannel);
    if (existingTimer) clearTimeout(existingTimer);

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = this.activeJoinToken;

    const timer = setTimeout(() => {
      this.channelReadDebounceTimers.delete(trimmedChannel);
      void this.flushChannelReadCursor(
        trimmedChannel,
        trimmedMsg,
        seq,
        expectedScope,
        expectedServerUrl,
        expectedIdentity,
        expectedToken,
      );
    }, this.readCursorDebounceMs);
    this.channelReadDebounceTimers.set(trimmedChannel, timer);
  }

  private async flushChannelReadCursor(
    channelId: string,
    messageId: string,
    seq: number | undefined,
    expectedScope: number,
    expectedServerUrl: string,
    expectedIdentity: string,
    expectedToken: string,
  ): Promise<void> {
    if (
      this.disposed ||
      !this.api ||
      expectedScope !== this.sessionScopeGeneration ||
      expectedServerUrl !== this.state.serverUrl ||
      expectedIdentity !== this.effectiveLocalIdentity() ||
      expectedToken !== this.activeJoinToken
    ) {
      return;
    }
    const startEventSeq = this.eventSequenceApplied;
    const prevReported = this.lastReportedChannelCursorByChannel.get(channelId);
    if (
      prevReported &&
      !shouldAdvanceReadCursor(prevReported, {
        last_read_message_id: messageId,
        last_read_seq: seq,
      })
    ) {
      return;
    }
    try {
      const cursor = await this.api.putChannelReadCursor(
        channelId,
        { last_read_message_id: messageId },
        expectedToken,
      );
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        expectedToken !== this.activeJoinToken
      ) {
        return;
      }
      this.lastReportedChannelCursorByChannel.set(channelId, {
        last_read_message_id: cursor.last_read_message_id,
        last_read_seq: cursor.last_read_seq,
      });
      const existingList = this.state.readCursorsByChannel[channelId] ?? [];
      const nextReadCursorsByChannel = {
        ...this.state.readCursorsByChannel,
        [channelId]: mergeChannelReadCursors(existingList, [cursor]),
      };
      const existingSelf = existingList.find((c) => c.identity === cursor.identity);
      const isAdvancingOrInitial =
        !existingSelf || shouldAdvanceReadCursor(existingSelf, cursor);
      const canOverwriteUnread =
        this.eventSequenceApplied === startEventSeq && isAdvancingOrInitial;
      const nextUnread = canOverwriteUnread
        ? {
            ...this.state.unreadCountByChannel,
            [channelId]: Math.max(0, Math.floor(cursor.unread_count)),
          }
        : this.state.unreadCountByChannel;
      this.patch({
        readCursorsByChannel: nextReadCursorsByChannel,
        unreadCountByChannel: nextUnread,
      });
    } catch {
      // Best-effort monotonic cursor update.
    }
  }

  async refreshDirectConversations(options: { limit?: number } = {}): Promise<boolean> {
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) return false;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const startMutationGen = this.directConversationsMutationGeneration;
    try {
      const res = await api.listDirectConversations({
        token,
        limit: options.limit ?? 50,
      });
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        token !== this.activeJoinToken
      ) {
        return false;
      }
      // Guard against stale in-flight GET overwriting newer live SSE or optimistic DM rows.
      if (this.directConversationsMutationGeneration !== startMutationGen) {
        return false;
      }
      const sorted = sortDirectConversations(res.conversations);
      const nextUnreadByPeer = { ...this.state.unreadCountByPeer };
      for (const conv of sorted) {
        if (this.state.activeDirectPeer === conv.peer_identity) {
          nextUnreadByPeer[conv.peer_identity] = 0;
        } else {
          nextUnreadByPeer[conv.peer_identity] = Math.max(0, Math.floor(conv.unread_count));
        }
      }
      this.patch({
        directConversations: sorted.map((conv) =>
          this.state.activeDirectPeer === conv.peer_identity
            ? { ...conv, unread_count: 0 }
            : conv,
        ),
        unreadCountByPeer: nextUnreadByPeer,
      });
      return true;
    } catch {
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        token !== this.activeJoinToken
      ) {
        return false;
      }
      // Zero logging of DM inbox errors, peer identities, or tokens.
      return false;
    }
  }

  async editChannelMessage(
    channelId: string,
    messageId: string,
    rawBody: string,
    explicitMentions?: { mentionIdentities?: string[]; mentionAll?: boolean },
  ): Promise<MessageEditResult> {
    const trimmedChannelId = channelId.trim();
    const trimmedMessageId = messageId.trim();
    const body = rawBody.trim();
    const labels = getMessageEditLabels(detectPreferredLocale());
    if (!trimmedChannelId || !trimmedMessageId) {
      return { ok: false, error: labels.editFailedTitle };
    }

    const existingList = this.state.messagesByChannel[trimmedChannelId] ?? [];
    const prevEntry = existingList.find((m) => m.id === trimmedMessageId);
    if (!prevEntry) {
      return { ok: false, error: labels.editFailedTitle };
    }
    if (!isMessageEditableByUser(prevEntry, this.effectiveLocalIdentity())) {
      this.pushToast("error", labels.editFailedTitle, labels.editForbiddenDetail);
      return { ok: false, error: labels.editForbiddenDetail, status: 403 };
    }
    if (isUnchangedMessageEdit(prevEntry.body, body)) {
      return { ok: true, unchanged: true };
    }
    const hasAttachments = Boolean(prevEntry.attachmentIds && prevEntry.attachmentIds.length > 0);
    if (!body && !hasAttachments) {
      return { ok: false, error: "Message body cannot be empty.", status: 400 };
    }

    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) {
      this.pushToast("error", labels.editFailedTitle, "Join a channel to edit messages.");
      return { ok: false, error: "Join a channel to edit messages.", status: 401 };
    }

    const knownIds = new Set<string>();
    for (const p of this.state.participants) {
      if (p.identity) knownIds.add(p.identity);
    }
    for (const m of existingList) {
      if (m.senderId) knownIds.add(m.senderId);
    }
    if (prevEntry.mentionIdentities) {
      for (const id of prevEntry.mentionIdentities) knownIds.add(id);
    }

    const extracted = extractMentionsFromBody(body, [...knownIds], false);
    const mentionIdentities =
      explicitMentions?.mentionIdentities !== undefined
        ? sanitizeMentionIdentities(explicitMentions.mentionIdentities)
        : extracted.mentionIdentities;
    const mentionAll =
      explicitMentions?.mentionAll !== undefined
        ? explicitMentions.mentionAll === true
        : extracted.mentionAll;

    const prevMs = prevEntry.editedAt ? Date.parse(prevEntry.editedAt) : NaN;
    const nowMs = Date.now();
    const optimisticEditedAt = new Date(
      Number.isFinite(prevMs) && nowMs <= prevMs ? prevMs + 1 : nowMs,
    ).toISOString();

    const optimisticEntry: ChatMessageEntry = {
      ...prevEntry,
      body,
      editedAt: optimisticEditedAt,
      mentionIdentities: mentionIdentities.length > 0 ? mentionIdentities : undefined,
      mentionAll: mentionAll ? true : undefined,
    };

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();

    this.patch({
      messagesByChannel: {
        ...this.state.messagesByChannel,
        [trimmedChannelId]: existingList.map((m) =>
          m.id === trimmedMessageId ? optimisticEntry : m,
        ),
      },
    });

    try {
      const res = await api.updateChannelMessage(
        trimmedChannelId,
        trimmedMessageId,
        {
          body,
          mention_identities: mentionIdentities,
          mention_all: mentionAll,
        },
        token,
      );
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity()
      ) {
        return { ok: true };
      }
      const canonical = dtoToChatMessageEntry(res.message, trimmedChannelId);
      const currentList = this.state.messagesByChannel[trimmedChannelId] ?? [];
      const merged = dedupeAndMergeMessages(currentList, [canonical]).map((m) =>
        m.id === canonical.id && m.editedAt === optimisticEditedAt
          ? {
              ...m,
              ...canonical,
              mentionIdentities: canonical.mentionIdentities,
              mentionAll: canonical.mentionAll,
              attachmentIds:
                canonical.attachmentIds && canonical.attachmentIds.length > 0
                  ? canonical.attachmentIds
                  : m.attachmentIds,
            }
          : m,
      );
      this.patch({
        messagesByChannel: {
          ...this.state.messagesByChannel,
          [trimmedChannelId]: merged,
        },
      });
      return { ok: true };
    } catch (err) {
      const status = err instanceof MumboAPIError ? err.status : undefined;
      const code = err instanceof MumboAPIError ? err.code : "";
      const isDeleted = status === 409 || code === "message_deleted";
      const detail =
        isDeleted
          ? labels.editDeletedDetail
          : status === 403
            ? labels.editForbiddenDetail
            : status === 413
              ? labels.editTooLargeDetail
              : status === 429
                ? labels.editRateLimitedDetail
                : redactSecretsFromError(
                    err instanceof Error ? err.message : String(err),
                    [token],
                  );
      if (
        !this.disposed &&
        expectedScope === this.sessionScopeGeneration &&
        expectedServerUrl === this.state.serverUrl &&
        expectedIdentity === this.effectiveLocalIdentity()
      ) {
        const currentList = this.state.messagesByChannel[trimmedChannelId] ?? [];
        const rolledBack = currentList.map((m) =>
          m.id === trimmedMessageId && m.editedAt === optimisticEditedAt ? prevEntry : m,
        );
        this.patch({
          messagesByChannel: {
            ...this.state.messagesByChannel,
            [trimmedChannelId]: rolledBack,
          },
        });
        if (isDeleted) {
          void this.loadChannelHistory(trimmedChannelId);
          this.pushToast("error", labels.editDeletedTitle, detail);
        } else {
          this.pushToast("error", labels.editFailedTitle, detail);
        }
      }
      return { ok: false, error: detail, status, deleted: isDeleted };
    }
  }

  async editDirectMessage(
    peerIdentity: string,
    messageId: string,
    rawBody: string,
    explicitMentionIdentities?: string[],
  ): Promise<MessageEditResult> {
    const trimmedPeer = peerIdentity.trim();
    const trimmedMessageId = messageId.trim();
    const body = rawBody.trim();
    const labels = getMessageEditLabels(detectPreferredLocale());
    if (!trimmedPeer || !trimmedMessageId) {
      return { ok: false, error: labels.editFailedTitle };
    }

    const existingList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
    const prevEntry = existingList.find((m) => m.id === trimmedMessageId);
    if (!prevEntry) {
      return { ok: false, error: labels.editFailedTitle };
    }
    if (!isMessageEditableByUser(prevEntry, this.effectiveLocalIdentity())) {
      this.pushToast("error", labels.editFailedTitle, labels.editForbiddenDetail);
      return { ok: false, error: labels.editForbiddenDetail, status: 403 };
    }
    if (isUnchangedMessageEdit(prevEntry.body, body)) {
      return { ok: true, unchanged: true };
    }
    const hasAttachments = Boolean(prevEntry.attachmentIds && prevEntry.attachmentIds.length > 0);
    if (!body && !hasAttachments) {
      return { ok: false, error: "Message body cannot be empty.", status: 400 };
    }

    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) {
      this.pushToast("error", labels.editFailedTitle, "Join a channel to activate direct messaging.");
      return { ok: false, error: "Direct message unavailable.", status: 401 };
    }

    const knownIds = new Set<string>([trimmedPeer]);
    if (this.effectiveLocalIdentity()) knownIds.add(this.effectiveLocalIdentity());
    for (const p of this.state.participants) {
      if (p.identity) knownIds.add(p.identity);
    }
    if (prevEntry.mentionIdentities) {
      for (const id of prevEntry.mentionIdentities) knownIds.add(id);
    }

    const extracted = extractMentionsFromBody(body, [...knownIds], true);
    const mentionIdentities =
      explicitMentionIdentities !== undefined
        ? sanitizeMentionIdentities(explicitMentionIdentities)
        : extracted.mentionIdentities;

    const prevMs = prevEntry.editedAt ? Date.parse(prevEntry.editedAt) : NaN;
    const nowMs = Date.now();
    const optimisticEditedAt = new Date(
      Number.isFinite(prevMs) && nowMs <= prevMs ? prevMs + 1 : nowMs,
    ).toISOString();

    const optimisticEntry: ChatMessageEntry = {
      ...prevEntry,
      body,
      editedAt: optimisticEditedAt,
      mentionIdentities: mentionIdentities.length > 0 ? mentionIdentities : undefined,
      mentionAll: undefined,
    };

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();

    this.patch({
      directMessagesByPeer: {
        ...this.state.directMessagesByPeer,
        [trimmedPeer]: existingList.map((m) =>
          m.id === trimmedMessageId ? optimisticEntry : m,
        ),
      },
    });

    try {
      const res = await api.updateDirectMessage(
        trimmedPeer,
        trimmedMessageId,
        {
          body,
          mention_identities: mentionIdentities,
        },
        token,
      );
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity()
      ) {
        return { ok: true };
      }
      const canonical = dtoToChatMessageEntry({ ...res.message, mention_all: undefined });
      const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
      const merged = dedupeAndMergeMessages(currentList, [canonical]).map((m) =>
        m.id === canonical.id && m.editedAt === optimisticEditedAt
          ? {
              ...m,
              ...canonical,
              mentionIdentities: canonical.mentionIdentities,
              mentionAll: canonical.mentionAll,
              attachmentIds:
                canonical.attachmentIds && canonical.attachmentIds.length > 0
                  ? canonical.attachmentIds
                  : m.attachmentIds,
            }
          : m,
      );
      this.patch({
        directMessagesByPeer: {
          ...this.state.directMessagesByPeer,
          [trimmedPeer]: merged,
        },
      });
      return { ok: true };
    } catch (err) {
      const status = err instanceof MumboAPIError ? err.status : undefined;
      const code = err instanceof MumboAPIError ? err.code : "";
      const isDeleted = status === 409 || code === "message_deleted";
      const detail =
        isDeleted
          ? labels.editDeletedDetail
          : status === 403
            ? labels.editForbiddenDetail
            : status === 413
              ? labels.editTooLargeDetail
              : status === 429
                ? labels.editRateLimitedDetail
                : redactSecretsFromError(
                    err instanceof Error ? err.message : String(err),
                    [token],
                  );
      if (
        !this.disposed &&
        expectedScope === this.sessionScopeGeneration &&
        expectedServerUrl === this.state.serverUrl &&
        expectedIdentity === this.effectiveLocalIdentity()
      ) {
        const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
        const rolledBack = currentList.map((m) =>
          m.id === trimmedMessageId && m.editedAt === optimisticEditedAt ? prevEntry : m,
        );
        this.patch({
          directMessagesByPeer: {
            ...this.state.directMessagesByPeer,
            [trimmedPeer]: rolledBack,
          },
        });
        if (isDeleted) {
          void this.loadDirectMessages(trimmedPeer);
          this.pushToast("error", labels.editDeletedTitle, detail);
        } else {
          this.pushToast("error", labels.editFailedTitle, detail);
        }
      }
      return { ok: false, error: detail, status, deleted: isDeleted };
    }
  }

  async deleteChannelMessage(
    channelId: string,
    messageId: string,
  ): Promise<MessageDeleteResult> {
    const trimmedChannelId = channelId.trim();
    const trimmedMessageId = messageId.trim();
    const labels = getMessageActionsLabels(detectPreferredLocale());
    if (!trimmedChannelId || !trimmedMessageId) {
      return { ok: false, error: labels.deleteFailedTitle };
    }
    const existingList = this.state.messagesByChannel[trimmedChannelId] ?? [];
    const prevEntry = existingList.find((m) => m.id === trimmedMessageId);
    if (!prevEntry) {
      return { ok: false, error: labels.deleteFailedTitle };
    }
    const channelRecord = this.state.channels.find((c) => c.id === trimmedChannelId);
    const canManageChannelMessages = Boolean(channelRecord?.my_permissions?.manage_messages);
    if (
      !isMessageDeletableByUser(prevEntry, this.effectiveLocalIdentity(), {
        isDirectMode: false,
        canManageChannelMessages,
      })
    ) {
      this.pushToast("error", labels.deleteFailedTitle, "You do not have permission to delete this message.");
      return { ok: false, error: "Permission denied", status: 403 };
    }
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) {
      this.pushToast("error", labels.deleteFailedTitle, "Join a channel to delete messages.");
      return { ok: false, error: "Join a channel to delete messages.", status: 401 };
    }

    const optimisticDeletedAt = new Date().toISOString();
    const tombstone: ChatMessageEntry = {
      ...prevEntry,
      body: "",
      attachmentIds: undefined,
      mentionIdentities: undefined,
      mentionAll: undefined,
      editedAt: undefined,
      reactions: undefined,
      deletedAt: optimisticDeletedAt,
    };
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();

    this.patch({
      messagesByChannel: {
        ...this.state.messagesByChannel,
        [trimmedChannelId]: existingList.map((m) => (m.id === trimmedMessageId ? tombstone : m)),
      },
    });

    try {
      const res = await api.deleteChannelMessage(trimmedChannelId, trimmedMessageId, token);
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity()
      ) {
        return { ok: true };
      }
      const canonical = dtoToChatMessageEntry(
        {
          ...res.message,
          deleted_at: res.message.deleted_at || optimisticDeletedAt,
        },
        trimmedChannelId,
      );
      const currentList = this.state.messagesByChannel[trimmedChannelId] ?? [];
      this.patch({
        messagesByChannel: {
          ...this.state.messagesByChannel,
          [trimmedChannelId]: dedupeAndMergeMessages(currentList, [canonical]),
        },
      });
      return { ok: true };
    } catch (err) {
      const status = err instanceof MumboAPIError ? err.status : undefined;
      const detail = redactSecretsFromError(
        err instanceof Error ? err.message : String(err),
        [token],
      );
      if (
        !this.disposed &&
        expectedScope === this.sessionScopeGeneration &&
        expectedServerUrl === this.state.serverUrl &&
        expectedIdentity === this.effectiveLocalIdentity()
      ) {
        const currentList = this.state.messagesByChannel[trimmedChannelId] ?? [];
        this.patch({
          messagesByChannel: {
            ...this.state.messagesByChannel,
            [trimmedChannelId]: currentList.map((m) =>
              m.id === trimmedMessageId && m.deletedAt === optimisticDeletedAt ? prevEntry : m,
            ),
          },
        });
        this.pushToast("error", labels.deleteFailedTitle, detail);
      }
      return { ok: false, error: detail, status };
    }
  }

  async deleteDirectMessage(
    peerIdentity: string,
    messageId: string,
  ): Promise<MessageDeleteResult> {
    const trimmedPeer = peerIdentity.trim();
    const trimmedMessageId = messageId.trim();
    const labels = getMessageActionsLabels(detectPreferredLocale());
    if (!trimmedPeer || !trimmedMessageId) {
      return { ok: false, error: labels.deleteFailedTitle };
    }
    const existingList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
    const prevEntry = existingList.find((m) => m.id === trimmedMessageId);
    if (!prevEntry) {
      return { ok: false, error: labels.deleteFailedTitle };
    }
    if (
      !isMessageDeletableByUser(prevEntry, this.effectiveLocalIdentity(), {
        isDirectMode: true,
        canManageChannelMessages: false,
      })
    ) {
      this.pushToast("error", labels.deleteFailedTitle, "Only the author can delete a direct message.");
      return { ok: false, error: "Permission denied", status: 403 };
    }
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) {
      this.pushToast("error", labels.deleteFailedTitle, "Join a channel to activate direct messaging.");
      return { ok: false, error: "Direct message unavailable.", status: 401 };
    }

    const optimisticDeletedAt = new Date().toISOString();
    const tombstone: ChatMessageEntry = {
      ...prevEntry,
      body: "",
      attachmentIds: undefined,
      mentionIdentities: undefined,
      mentionAll: undefined,
      editedAt: undefined,
      reactions: undefined,
      deletedAt: optimisticDeletedAt,
    };
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();

    this.patch({
      directMessagesByPeer: {
        ...this.state.directMessagesByPeer,
        [trimmedPeer]: existingList.map((m) => (m.id === trimmedMessageId ? tombstone : m)),
      },
    });

    try {
      const res = await api.deleteDirectMessage(trimmedPeer, trimmedMessageId, token);
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity()
      ) {
        return { ok: true };
      }
      const canonical = dtoToChatMessageEntry({
        ...res.message,
        mention_all: undefined,
        deleted_at: res.message.deleted_at || optimisticDeletedAt,
      });
      const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
      this.patch({
        directMessagesByPeer: {
          ...this.state.directMessagesByPeer,
          [trimmedPeer]: dedupeAndMergeMessages(currentList, [canonical]),
        },
      });
      return { ok: true };
    } catch (err) {
      const status = err instanceof MumboAPIError ? err.status : undefined;
      const detail = redactSecretsFromError(
        err instanceof Error ? err.message : String(err),
        [token],
      );
      if (
        !this.disposed &&
        expectedScope === this.sessionScopeGeneration &&
        expectedServerUrl === this.state.serverUrl &&
        expectedIdentity === this.effectiveLocalIdentity()
      ) {
        const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
        this.patch({
          directMessagesByPeer: {
            ...this.state.directMessagesByPeer,
            [trimmedPeer]: currentList.map((m) =>
              m.id === trimmedMessageId && m.deletedAt === optimisticDeletedAt ? prevEntry : m,
            ),
          },
        });
        this.pushToast("error", labels.deleteFailedTitle, detail);
      }
      return { ok: false, error: detail, status };
    }
  }

  async toggleChannelMessageReaction(
    channelId: string,
    messageId: string,
    rawEmoji: string,
  ): Promise<MessageReactionResult> {
    const trimmedChannelId = channelId.trim();
    const trimmedMessageId = messageId.trim();
    const emoji = rawEmoji.trim();
    const labels = getMessageActionsLabels(detectPreferredLocale());
    if (!trimmedChannelId || !trimmedMessageId || !isValidReactionEmoji(emoji)) {
      return { ok: false, error: labels.reactionFailedTitle, status: 400 };
    }
    const existingList = this.state.messagesByChannel[trimmedChannelId] ?? [];
    const prevEntry = existingList.find((m) => m.id === trimmedMessageId);
    if (!prevEntry || prevEntry.deletedAt || prevEntry.status !== "sent") {
      return { ok: false, error: labels.reactionFailedTitle, status: 404 };
    }
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) {
      this.pushToast("error", labels.reactionFailedTitle, "Join a channel to react to messages.");
      return { ok: false, error: "Join a channel to react to messages.", status: 401 };
    }

    const prevReactions = prevEntry.reactions;
    const toggled = applyOptimisticReactionToggle(prevReactions, emoji);
    if (toggled.limitExceeded) {
      this.pushToast("error", labels.reactionFailedTitle, labels.reactionLimitDetail);
      return { ok: false, error: labels.reactionLimitDetail, status: 409 };
    }

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();

    this.patch({
      messagesByChannel: {
        ...this.state.messagesByChannel,
        [trimmedChannelId]: existingList.map((m) =>
          m.id === trimmedMessageId
            ? {
                ...m,
                reactions: toggled.nextReactions.length > 0 ? toggled.nextReactions : undefined,
              }
            : m,
        ),
      },
    });

    try {
      const res =
        toggled.action === "add"
          ? await api.addChannelMessageReaction(trimmedChannelId, trimmedMessageId, emoji, token)
          : await api.removeChannelMessageReaction(trimmedChannelId, trimmedMessageId, emoji, token);
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity()
      ) {
        return { ok: true };
      }
      const canonicalReactions = sanitizeReactionSummaries(res.reactions);
      const currentList = this.state.messagesByChannel[trimmedChannelId] ?? [];
      this.patch({
        messagesByChannel: {
          ...this.state.messagesByChannel,
          [trimmedChannelId]: currentList.map((m) =>
            m.id === trimmedMessageId && !m.deletedAt
              ? {
                  ...m,
                  reactions: canonicalReactions.length > 0 ? canonicalReactions : undefined,
                }
              : m,
          ),
        },
      });
      return { ok: true };
    } catch (err) {
      const status = err instanceof MumboAPIError ? err.status : undefined;
      const code = err instanceof MumboAPIError ? err.code : "";
      const detail =
        status === 409 || code === "reaction_limit_exceeded"
          ? labels.reactionLimitDetail
          : redactSecretsFromError(err instanceof Error ? err.message : String(err), [token]);
      if (
        !this.disposed &&
        expectedScope === this.sessionScopeGeneration &&
        expectedServerUrl === this.state.serverUrl &&
        expectedIdentity === this.effectiveLocalIdentity()
      ) {
        const currentList = this.state.messagesByChannel[trimmedChannelId] ?? [];
        this.patch({
          messagesByChannel: {
            ...this.state.messagesByChannel,
            [trimmedChannelId]: currentList.map((m) =>
              m.id === trimmedMessageId ? { ...m, reactions: prevReactions } : m,
            ),
          },
        });
        this.pushToast("error", labels.reactionFailedTitle, detail);
      }
      return { ok: false, error: detail, status };
    }
  }

  async toggleDirectMessageReaction(
    peerIdentity: string,
    messageId: string,
    rawEmoji: string,
  ): Promise<MessageReactionResult> {
    const trimmedPeer = peerIdentity.trim();
    const trimmedMessageId = messageId.trim();
    const emoji = rawEmoji.trim();
    const labels = getMessageActionsLabels(detectPreferredLocale());
    if (!trimmedPeer || !trimmedMessageId || !isValidReactionEmoji(emoji)) {
      return { ok: false, error: labels.reactionFailedTitle, status: 400 };
    }
    const existingList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
    const prevEntry = existingList.find((m) => m.id === trimmedMessageId);
    if (!prevEntry || prevEntry.deletedAt || prevEntry.status !== "sent") {
      return { ok: false, error: labels.reactionFailedTitle, status: 404 };
    }
    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) {
      this.pushToast("error", labels.reactionFailedTitle, "Join a channel to activate direct messaging.");
      return { ok: false, error: "Direct message unavailable.", status: 401 };
    }

    const prevReactions = prevEntry.reactions;
    const toggled = applyOptimisticReactionToggle(prevReactions, emoji);
    if (toggled.limitExceeded) {
      this.pushToast("error", labels.reactionFailedTitle, labels.reactionLimitDetail);
      return { ok: false, error: labels.reactionLimitDetail, status: 409 };
    }

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();

    this.patch({
      directMessagesByPeer: {
        ...this.state.directMessagesByPeer,
        [trimmedPeer]: existingList.map((m) =>
          m.id === trimmedMessageId
            ? {
                ...m,
                reactions: toggled.nextReactions.length > 0 ? toggled.nextReactions : undefined,
              }
            : m,
        ),
      },
    });

    try {
      const res =
        toggled.action === "add"
          ? await api.addDirectMessageReaction(trimmedPeer, trimmedMessageId, emoji, token)
          : await api.removeDirectMessageReaction(trimmedPeer, trimmedMessageId, emoji, token);
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity()
      ) {
        return { ok: true };
      }
      const canonicalReactions = sanitizeReactionSummaries(res.reactions);
      const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
      this.patch({
        directMessagesByPeer: {
          ...this.state.directMessagesByPeer,
          [trimmedPeer]: currentList.map((m) =>
            m.id === trimmedMessageId && !m.deletedAt
              ? {
                  ...m,
                  reactions: canonicalReactions.length > 0 ? canonicalReactions : undefined,
                }
              : m,
          ),
        },
      });
      return { ok: true };
    } catch (err) {
      const status = err instanceof MumboAPIError ? err.status : undefined;
      const code = err instanceof MumboAPIError ? err.code : "";
      const detail =
        status === 409 || code === "reaction_limit_exceeded"
          ? labels.reactionLimitDetail
          : redactSecretsFromError(err instanceof Error ? err.message : String(err), [token]);
      if (
        !this.disposed &&
        expectedScope === this.sessionScopeGeneration &&
        expectedServerUrl === this.state.serverUrl &&
        expectedIdentity === this.effectiveLocalIdentity()
      ) {
        const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
        this.patch({
          directMessagesByPeer: {
            ...this.state.directMessagesByPeer,
            [trimmedPeer]: currentList.map((m) =>
              m.id === trimmedMessageId ? { ...m, reactions: prevReactions } : m,
            ),
          },
        });
        this.pushToast("error", labels.reactionFailedTitle, detail);
      }
      return { ok: false, error: detail, status };
    }
  }

  async sendDirectMessage(
    peerIdentity: string,
    rawBody: string,
    retryMessageId?: string,
    explicitAttachmentIds?: string[],
    explicitMentionIdentities?: string[],
    replyToId?: string,
  ): Promise<boolean> {
    const trimmedPeer = peerIdentity.trim();
    const body = rawBody.trim();
    if (!trimmedPeer) return false;
    const localSelfId = this.effectiveLocalIdentity();
    if (localSelfId && trimmedPeer === localSelfId) return false;

    const api = this.api;
    const token = this.activeJoinToken;
    if (!api || !token) {
      this.pushToast("error", "Direct message unavailable", "Join a channel to activate direct messaging.");
      return false;
    }

    const scopeKey = `dm:${trimmedPeer}`;
    const pendingForDm = this.state.pendingAttachmentsByChannel[scopeKey] ?? [];
    if (!explicitAttachmentIds && !retryMessageId && hasInFlightPendingAttachments(pendingForDm)) {
      this.pushToast("info", "Uploads in progress", "Wait for image uploads to finish before sending.");
      return false;
    }

    const attachmentIds =
      explicitAttachmentIds !== undefined
        ? validateAttachmentIds(explicitAttachmentIds)
        : retryMessageId
          ? validateAttachmentIds(
              this.state.directMessagesByPeer[trimmedPeer]?.find((m) => m.id === retryMessageId)
                ?.attachmentIds,
            )
          : getUploadedAttachmentIds(pendingForDm);

    if (!body && attachmentIds.length === 0) return false;

    this.typingEmitter.stop("send");
    const mentionIdentities = sanitizeMentionIdentities(explicitMentionIdentities);
    const msgId = retryMessageId ?? generateClientMessageUuid();
    const sentAtIso = new Date().toISOString();
    const senderId = this.effectiveLocalIdentity() || "local-user";
    const senderName = this.effectiveLocalDisplayName();

    const trimmedReplyToId =
      typeof replyToId === "string" && replyToId.trim().length > 0
        ? replyToId.trim()
        : retryMessageId
          ? this.state.directMessagesByPeer[trimmedPeer]?.find((m) => m.id === retryMessageId)
              ?.replyToId
          : undefined;

    const entry: ChatMessageEntry = {
      id: msgId,
      channelId: "",
      kind: "chat",
      senderId,
      senderName,
      recipientIdentity: trimmedPeer,
      body,
      variant: "pm",
      ...(attachmentIds.length > 0 ? { attachmentIds } : {}),
      ...(mentionIdentities.length > 0 ? { mentionIdentities } : {}),
      ...(trimmedReplyToId ? { replyToId: trimmedReplyToId } : {}),
      sentAtIso,
      status: "pending",
      clientMsgId: msgId,
    };

    const existingMsgs = this.state.directMessagesByPeer[trimmedPeer] ?? [];
    const peerDisplayName =
      this.state.activeDirectPeer === trimmedPeer && this.state.activeDirectPeerDisplayName
        ? this.state.activeDirectPeerDisplayName
        : this.state.participants.find((p) => p.identity === trimmedPeer)?.display_name;

    this.directConversationsMutationGeneration += 1;
    this.patch({
      directMessagesByPeer: {
        ...this.state.directMessagesByPeer,
        [trimmedPeer]: dedupeAndMergeMessages(existingMsgs, [entry]),
      },
      directConversations: upsertDirectConversationFromMessage(
        this.state.directConversations,
        entry,
        trimmedPeer,
        {
          localIdentity: this.effectiveLocalIdentity(),
          peerDisplayName,
          incrementUnread: false,
        },
      ),
    });

    if (attachmentIds.length > 0) {
      this.enqueueEagerOriginalDownloads(attachmentIds);
    }

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = token;
    const isSameScope = () =>
      !this.disposed &&
      expectedScope === this.sessionScopeGeneration &&
      expectedServerUrl === this.state.serverUrl &&
      expectedIdentity === this.effectiveLocalIdentity() &&
      expectedToken === this.activeJoinToken;

    try {
      const created = await api.sendDirectMessage(
        trimmedPeer,
        {
          client_msg_id: msgId,
          sender_display_name: senderName,
          body,
          ...(trimmedReplyToId ? { reply_to_id: trimmedReplyToId } : {}),
          ...(attachmentIds.length > 0 ? { attachment_ids: attachmentIds } : {}),
          ...(mentionIdentities.length > 0 ? { mention_identities: mentionIdentities } : {}),
        },
        expectedToken,
      );
      if (!isSameScope()) {
        return false;
      }

      const canonical = dtoToChatMessageEntry({ ...created.message, mention_all: undefined });
      const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
      this.directConversationsMutationGeneration += 1;
      this.patch({
        directMessagesByPeer: {
          ...this.state.directMessagesByPeer,
          [trimmedPeer]: dedupeAndMergeMessages(currentList, [canonical]),
        },
        directConversations: upsertDirectConversationFromMessage(
          this.state.directConversations,
          canonical,
          trimmedPeer,
          {
            localIdentity: this.effectiveLocalIdentity(),
            peerDisplayName,
            incrementUnread: false,
          },
        ),
      });

      if (!explicitAttachmentIds && !retryMessageId && attachmentIds.length > 0) {
        this.clearUploadedPendingAttachments(scopeKey, attachmentIds);
      }
      if (this.state.directMessageRequiresAccount) {
        this.patch({ directMessageRequiresAccount: false });
      }
      return true;
    } catch (err) {
      if (!isSameScope()) {
        return false;
      }
      if (isDirectMessageAccountRequiredError(err)) {
        const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
        const nextList = currentList.map((m) =>
          m.id === msgId || m.clientMsgId === msgId
            ? {
                ...m,
                status: "failed" as const,
                errorMessage: DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE,
              }
            : m,
        );
        this.patch({
          directMessageRequiresAccount: true,
          directMessagesByPeer: {
            ...this.state.directMessagesByPeer,
            [trimmedPeer]: nextList,
          },
        });
        this.pushToast(
          "error",
          DIRECT_MESSAGE_SIGN_IN_REQUIRED_REASON,
          DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE,
          TOAST_CHAT_DURATION_MS,
          {
            actionLabel: "Sign In",
            actionKind: "open_account_auth",
          },
        );
        return false;
      }
      // Generic message only — zero DM content, peer identity, cursor, or token leakage.
      const currentList = this.state.directMessagesByPeer[trimmedPeer] ?? [];
      const nextList = currentList.map((m) =>
        m.id === msgId || m.clientMsgId === msgId
          ? { ...m, status: "failed" as const, errorMessage: "Direct message could not be sent." }
          : m,
      );
      this.patch({
        directMessagesByPeer: {
          ...this.state.directMessagesByPeer,
          [trimmedPeer]: nextList,
        },
      });
      this.pushToast("error", "Direct message failed", "Direct message could not be sent.");
      return false;
    }
  }

  async loadDirectMessages(
    peerIdentity: string,
    options: { before?: string; limit?: number } = {},
  ): Promise<boolean> {
    const api = this.api;
    const token = this.activeJoinToken;
    const trimmedPeer = peerIdentity.trim();
    if (!api || !token || !trimmedPeer) return false;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const startEventSeq = this.eventSequenceApplied;
    try {
      const res = await api.listDirectMessages(trimmedPeer, {
        token,
        before: options.before,
        limit: options.limit ?? 50,
      });
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        token !== this.activeJoinToken
      ) {
        return false;
      }

      const incoming = res.messages
        .slice()
        .reverse()
        .map((dto) => dtoToChatMessageEntry(dto));
      const existing = this.state.directMessagesByPeer[trimmedPeer] ?? [];
      const merged = dedupeAndMergeMessages(existing, incoming);

      const isFreshSnapshot = this.eventSequenceApplied === startEventSeq;
      let nextSelfByPeer = this.state.directReadCursorsByPeer;
      let nextPeerReceipts = this.state.directPeerReceiptsByPeer;
      let nextUnreadByPeer = this.state.unreadCountByPeer;

      if (res.self_cursor) {
        const existingSelf = nextSelfByPeer[trimmedPeer];
        const isAdvancingOrInitial =
          !existingSelf || shouldAdvanceReadCursor(existingSelf, res.self_cursor);
        const reportedSelf = this.lastReportedDirectCursorByPeer.get(trimmedPeer);
        const notBehindLocal =
          !reportedSelf || !shouldAdvanceReadCursor(res.self_cursor, reportedSelf);
        if (isAdvancingOrInitial) {
          nextSelfByPeer = { ...nextSelfByPeer, [trimmedPeer]: res.self_cursor };
        }
        if (isFreshSnapshot && isAdvancingOrInitial && notBehindLocal) {
          nextUnreadByPeer = {
            ...nextUnreadByPeer,
            [trimmedPeer]: Math.max(0, Math.floor(res.self_cursor.unread_count)),
          };
        }
      }

      if (res.peer_cursor) {
        const existingPeer = nextPeerReceipts[trimmedPeer];
        const meta = mergeReadReceiptMetadata(existingPeer, res.peer_cursor);
        if (!existingPeer || shouldAdvanceReadCursor(existingPeer, res.peer_cursor)) {
          const mergedPeer = {
            identity: res.peer_cursor.identity,
            last_read_message_id: res.peer_cursor.last_read_message_id,
            ...(typeof res.peer_cursor.last_read_seq === "number"
              ? { last_read_seq: res.peer_cursor.last_read_seq }
              : {}),
            ...(res.peer_cursor.updated_at || existingPeer?.updated_at
              ? { updated_at: res.peer_cursor.updated_at || existingPeer?.updated_at }
              : {}),
            ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
            ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
            ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
          };
          nextPeerReceipts = { ...nextPeerReceipts, [trimmedPeer]: mergedPeer };
        } else if (meta.changed) {
          const patchedPeer = {
            identity: existingPeer.identity,
            last_read_message_id: existingPeer.last_read_message_id,
            ...(typeof existingPeer.last_read_seq === "number"
              ? { last_read_seq: existingPeer.last_read_seq }
              : {}),
            ...(existingPeer.updated_at ? { updated_at: existingPeer.updated_at } : {}),
            ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
            ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
            ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
          };
          nextPeerReceipts = { ...nextPeerReceipts, [trimmedPeer]: patchedPeer };
        }
      }

      this.patch({
        directMessagesByPeer: {
          ...this.state.directMessagesByPeer,
          [trimmedPeer]: merged,
        },
        directReadCursorsByPeer: nextSelfByPeer,
        directPeerReceiptsByPeer: nextPeerReceipts,
        unreadCountByPeer: nextUnreadByPeer,
      });
      return true;
    } catch {
      return false;
    }
  }

  async refreshDirectReadCursor(peerIdentity: string): Promise<boolean> {
    const api = this.api;
    const token = this.activeJoinToken;
    const trimmedPeer = peerIdentity.trim();
    if (!api || !token || !trimmedPeer) return false;
    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const startEventSeq = this.eventSequenceApplied;
    try {
      const res = await api.getDirectReadCursor(trimmedPeer, token);
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        token !== this.activeJoinToken ||
        this.eventSequenceApplied !== startEventSeq
      ) {
        return false;
      }
      const existingSelf = this.state.directReadCursorsByPeer[trimmedPeer];
      const isAdvancingOrInitial =
        !existingSelf || shouldAdvanceReadCursor(existingSelf, res.self_cursor);
      const nextSelfByPeer = isAdvancingOrInitial
        ? { ...this.state.directReadCursorsByPeer, [trimmedPeer]: res.self_cursor }
        : this.state.directReadCursorsByPeer;
      const nextUnreadByPeer = isAdvancingOrInitial
        ? {
            ...this.state.unreadCountByPeer,
            [trimmedPeer]: Math.max(0, Math.floor(res.self_cursor.unread_count)),
          }
        : this.state.unreadCountByPeer;
      let nextPeerReceipts = this.state.directPeerReceiptsByPeer;
      if (res.peer_cursor) {
        const existingPeer = nextPeerReceipts[trimmedPeer];
        const meta = mergeReadReceiptMetadata(existingPeer, res.peer_cursor);
        if (!existingPeer || shouldAdvanceReadCursor(existingPeer, res.peer_cursor)) {
          nextPeerReceipts = {
            ...nextPeerReceipts,
            [trimmedPeer]: {
              identity: res.peer_cursor.identity,
              last_read_message_id: res.peer_cursor.last_read_message_id,
              ...(typeof res.peer_cursor.last_read_seq === "number"
                ? { last_read_seq: res.peer_cursor.last_read_seq }
                : {}),
              ...(res.peer_cursor.updated_at || existingPeer?.updated_at
                ? { updated_at: res.peer_cursor.updated_at || existingPeer?.updated_at }
                : {}),
              ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
              ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
              ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
            },
          };
        } else if (meta.changed) {
          nextPeerReceipts = {
            ...nextPeerReceipts,
            [trimmedPeer]: {
              identity: existingPeer.identity,
              last_read_message_id: existingPeer.last_read_message_id,
              ...(typeof existingPeer.last_read_seq === "number"
                ? { last_read_seq: existingPeer.last_read_seq }
              : {}),
              ...(existingPeer.updated_at ? { updated_at: existingPeer.updated_at } : {}),
              ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
              ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
              ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
            },
          };
        }
      }
      this.patch({
        directReadCursorsByPeer: nextSelfByPeer,
        directPeerReceiptsByPeer: nextPeerReceipts,
        unreadCountByPeer: nextUnreadByPeer,
      });
      return true;
    } catch {
      return false;
    }
  }

  scheduleMarkDirectRead(peerIdentity: string, messageId: string, seq?: number): void {
    const trimmedPeer = peerIdentity.trim();
    const trimmedMsg = messageId.trim();
    if (!trimmedPeer || !trimmedMsg || !this.activeJoinToken) return;
    const lastReported = this.lastReportedDirectCursorByPeer.get(trimmedPeer);
    if (
      lastReported &&
      !shouldAdvanceReadCursor(lastReported, {
        last_read_message_id: trimmedMsg,
        last_read_seq: seq,
      })
    ) {
      return;
    }
    const existingTimer = this.directReadDebounceTimers.get(trimmedPeer);
    if (existingTimer) clearTimeout(existingTimer);

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = this.activeJoinToken;

    const timer = setTimeout(() => {
      this.directReadDebounceTimers.delete(trimmedPeer);
      void this.flushDirectReadCursor(
        trimmedPeer,
        trimmedMsg,
        seq,
        expectedScope,
        expectedServerUrl,
        expectedIdentity,
        expectedToken,
      );
    }, this.readCursorDebounceMs);
    this.directReadDebounceTimers.set(trimmedPeer, timer);
  }

  private async flushDirectReadCursor(
    peerIdentity: string,
    messageId: string,
    _seq: number | undefined,
    expectedScope: number,
    expectedServerUrl: string,
    expectedIdentity: string,
    expectedToken: string,
  ): Promise<void> {
    if (
      this.disposed ||
      !this.api ||
      expectedScope !== this.sessionScopeGeneration ||
      expectedServerUrl !== this.state.serverUrl ||
      expectedIdentity !== this.effectiveLocalIdentity() ||
      expectedToken !== this.activeJoinToken
    ) {
      return;
    }
    const startEventSeq = this.eventSequenceApplied;
    try {
      const res = await this.api.putDirectReadCursor(
        peerIdentity,
        { last_read_message_id: messageId },
        expectedToken,
      );
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedServerUrl !== this.state.serverUrl ||
        expectedIdentity !== this.effectiveLocalIdentity() ||
        expectedToken !== this.activeJoinToken
      ) {
        return;
      }
      this.lastReportedDirectCursorByPeer.set(peerIdentity, {
        last_read_message_id: res.self_cursor.last_read_message_id,
        last_read_seq: res.self_cursor.last_read_seq,
      });
      const existingSelf = this.state.directReadCursorsByPeer[peerIdentity];
      const isAdvancingOrInitial =
        !existingSelf || shouldAdvanceReadCursor(existingSelf, res.self_cursor);
      const nextSelfByPeer = isAdvancingOrInitial
        ? { ...this.state.directReadCursorsByPeer, [peerIdentity]: res.self_cursor }
        : this.state.directReadCursorsByPeer;
      const nextUnreadByPeer =
        this.eventSequenceApplied === startEventSeq && isAdvancingOrInitial
          ? {
              ...this.state.unreadCountByPeer,
              [peerIdentity]: Math.max(0, Math.floor(res.self_cursor.unread_count)),
            }
          : this.state.unreadCountByPeer;
      let nextPeerReceipts = this.state.directPeerReceiptsByPeer;
      if (res.peer_cursor) {
        const existingPeer = nextPeerReceipts[peerIdentity];
        const meta = mergeReadReceiptMetadata(existingPeer, res.peer_cursor);
        if (!existingPeer || shouldAdvanceReadCursor(existingPeer, res.peer_cursor)) {
          nextPeerReceipts = {
            ...nextPeerReceipts,
            [peerIdentity]: {
              identity: res.peer_cursor.identity,
              last_read_message_id: res.peer_cursor.last_read_message_id,
              ...(typeof res.peer_cursor.last_read_seq === "number"
                ? { last_read_seq: res.peer_cursor.last_read_seq }
                : {}),
              ...(res.peer_cursor.updated_at || existingPeer?.updated_at
                ? { updated_at: res.peer_cursor.updated_at || existingPeer?.updated_at }
                : {}),
              ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
              ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
              ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
            },
          };
        } else if (meta.changed) {
          nextPeerReceipts = {
            ...nextPeerReceipts,
            [peerIdentity]: {
              identity: existingPeer.identity,
              last_read_message_id: existingPeer.last_read_message_id,
              ...(typeof existingPeer.last_read_seq === "number"
                ? { last_read_seq: existingPeer.last_read_seq }
                : {}),
              ...(existingPeer.updated_at ? { updated_at: existingPeer.updated_at } : {}),
              ...(meta.display_name !== undefined ? { display_name: meta.display_name } : {}),
              ...(meta.has_avatar !== undefined ? { has_avatar: meta.has_avatar } : {}),
              ...(meta.avatar_etag !== undefined ? { avatar_etag: meta.avatar_etag } : {}),
            },
          };
        }
      }
      this.patch({
        directReadCursorsByPeer: nextSelfByPeer,
        directPeerReceiptsByPeer: nextPeerReceipts,
        unreadCountByPeer: nextUnreadByPeer,
      });
    } catch {
      // Zero logging of DM cursors or tokens.
    }
  }

  async sendChatMessage(
    rawBody: string,
    retryMessageId?: string,
    explicitAttachmentIds?: string[],
    explicitMentions?: { mentionIdentities?: string[]; mentionAll?: boolean },
    replyToId?: string,
  ): Promise<void> {
    const body = rawBody.trim();
    const channelId = this.state.joinedChannelId ?? this.state.selectedChannelId;
    if (!channelId) return;

    if (this.state.connectionState.status !== "connected" || this.state.joinedChannelId !== channelId) {
      this.pushToast("error", "Join channel to chat", "Room chat streams require an active voice session.");
      return;
    }

    const pendingForChannel = this.state.pendingAttachmentsByChannel[channelId] ?? [];
    if (!explicitAttachmentIds && !retryMessageId && hasInFlightPendingAttachments(pendingForChannel)) {
      this.pushToast("info", "Uploads in progress", "Wait for image uploads to finish before sending.");
      return;
    }

    const attachmentIds =
      explicitAttachmentIds !== undefined
        ? validateAttachmentIds(explicitAttachmentIds)
        : retryMessageId
          ? validateAttachmentIds(
              this.state.messagesByChannel[channelId]?.find((m) => m.id === retryMessageId)
                ?.attachmentIds,
            )
          : getUploadedAttachmentIds(pendingForChannel);

    if (!body && attachmentIds.length === 0) return;

    this.typingEmitter.stop("send");
    const retryEntry = retryMessageId
      ? this.state.messagesByChannel[channelId]?.find((m) => m.id === retryMessageId)
      : undefined;
    const mentionIdentities = explicitMentions?.mentionIdentities
      ? sanitizeMentionIdentities(explicitMentions.mentionIdentities)
      : retryEntry?.mentionIdentities
        ? sanitizeMentionIdentities(retryEntry.mentionIdentities)
        : [];
    const mentionAll =
      explicitMentions?.mentionAll !== undefined
        ? explicitMentions.mentionAll === true
        : retryEntry?.mentionAll === true;
    const trimmedReplyToId =
      typeof replyToId === "string" && replyToId.trim().length > 0
        ? replyToId.trim()
        : retryEntry?.replyToId;

    const msgId = retryMessageId ?? generateClientMessageUuid();
    const sentAtIso = new Date().toISOString();
    const senderId = this.effectiveLocalIdentity() || "local-user";
    const senderName = this.effectiveLocalDisplayName();

    const entry: ChatMessageEntry = {
      id: msgId,
      channelId,
      kind: "chat",
      senderId,
      senderName,
      body,
      attachmentIds: attachmentIds.length > 0 ? attachmentIds : undefined,
      ...(mentionIdentities.length > 0 ? { mentionIdentities } : {}),
      ...(mentionAll ? { mentionAll: true } : {}),
      ...(trimmedReplyToId ? { replyToId: trimmedReplyToId } : {}),
      sentAtIso,
      status: "pending",
    };
    this.upsertMessage(channelId, entry);
    if (attachmentIds.length > 0 && this.activeJoinToken) {
      this.enqueueEagerOriginalDownloads(attachmentIds);
    }

    const timeoutHandle = setTimeout(() => {
      this.pendingChatTimers.delete(msgId);
      this.updateMessageStatus(channelId, msgId, "failed", "Not sent (timed out)");
    }, CHAT_OPTIMISTIC_TIMEOUT_MS);
    this.pendingChatTimers.set(msgId, timeoutHandle);

    const payload: MumboTextMessagePayload = {
      version: MUMBO_STREAM_LIMITS.payloadVersion,
      id: msgId,
      topic: MUMBO_REALTIME_TOPICS.textChat,
      sender_id: senderId,
      sender_name: senderName,
      channel_id: channelId,
      body,
      ...(attachmentIds.length > 0 ? { attachment_ids: attachmentIds } : {}),
      ...(mentionIdentities.length > 0 ? { mention_identities: mentionIdentities } : {}),
      ...(mentionAll ? { mention_all: true } : {}),
      operation: "create",
      generated: false,
      sent_at: sentAtIso,
    };

    const expectedScope = this.sessionScopeGeneration;
    const expectedServerUrl = this.state.serverUrl;
    const expectedIdentity = this.effectiveLocalIdentity();
    const expectedToken = this.activeJoinToken;
    const isSameScope = () =>
      !this.disposed &&
      expectedScope === this.sessionScopeGeneration &&
      expectedServerUrl === this.state.serverUrl &&
      expectedIdentity === this.effectiveLocalIdentity() &&
      expectedToken === this.activeJoinToken;

    try {
      // Bind uploaded attachments via HTTP persistence API so the server orphan cleaner
      // does not expire them. Failures fall back gracefully to LiveKit stream delivery.
      if (this.api && expectedToken && (attachmentIds.length > 0 || body.length > 0)) {
        try {
          const created = await this.api.sendChannelMessage(
            channelId,
            {
              client_msg_id: msgId,
              sender_display_name: senderName,
              body,
              ...(trimmedReplyToId ? { reply_to_id: trimmedReplyToId } : {}),
              ...(attachmentIds.length > 0 ? { attachment_ids: attachmentIds } : {}),
              ...(mentionIdentities.length > 0 ? { mention_identities: mentionIdentities } : {}),
              ...(mentionAll ? { mention_all: true } : {}),
            },
            expectedToken,
          );
          if (!isSameScope()) {
            this.clearPendingChatTimer(msgId);
            return;
          }
          if (created?.message) {
            const canonical = dtoToChatMessageEntry(created.message, channelId);
            const existing = this.state.messagesByChannel[channelId] ?? [];
            this.patch({
              messagesByChannel: {
                ...this.state.messagesByChannel,
                [channelId]: dedupeAndMergeMessages(existing, [canonical]),
              },
            });
          }
        } catch {
          if (!isSameScope()) {
            this.clearPendingChatTimer(msgId);
            return;
          }
          // Keep LiveKit text stream delivery active for real-time peers.
        }
      }

      if (!isSameScope()) {
        this.clearPendingChatTimer(msgId);
        return;
      }

      await this.transport.sendChatMessage(payload);
      this.clearPendingChatTimer(msgId);
      if (!isSameScope()) {
        return;
      }
      this.updateMessageStatus(channelId, msgId, "sent");

      if (!explicitAttachmentIds && !retryMessageId && attachmentIds.length > 0) {
        this.clearUploadedPendingAttachments(channelId, attachmentIds);
      }
    } catch (err) {
      this.clearPendingChatTimer(msgId);
      if (!isSameScope()) {
        return;
      }
      const message = redactSecretsFromError(
        err instanceof Error ? err.message : "Not sent",
        [expectedToken],
      );
      this.updateMessageStatus(channelId, msgId, "failed", message);
    }
  }

  buildCurrentInviteUrl(): string | null {
    const channelId = this.state.selectedChannelId ?? this.state.joinedChannelId;
    if (!this.state.serverUrl || !channelId) return null;
    try {
      const origin = typeof window !== "undefined" ? `${window.location.origin}${window.location.pathname}` : "http://127.0.0.1:5173/";
      return buildMumboInviteUrl(origin, {
        server: this.state.serverUrl,
        channel: channelId,
        name: this.resolveChannelName(channelId),
      });
    } catch {
      return null;
    }
  }

  // MARK: - LiveStage, Screen Share & Ephemeral WHIP Management

  private wipeEphemeralWhipSession(): void {
    if (this.state.ephemeralWhipSession) {
      wipeEphemeralWhipSession(this.state.ephemeralWhipSession);
      this.patch({ ephemeralWhipSession: null });
    }
  }

  private clearSplitStreamSessionState(): void {
    this.splitStreamGen += 1;
    this.activeLiveTokenRole = null;
    this.patch({
      activeVoiceNodeId: null,
      activeVoiceNodeRegion: null,
      activeStreamNodeId: null,
      activeStreamNodeRegion: null,
      activeLiveRoomName: null,
      isStreamRoomSplit: false,
      splitStreamStatus: "disconnected",
      splitStreamError: null,
    });
  }

  private async teardownSplitStreamRoom(): Promise<void> {
    this.clearSplitStreamSessionState();
    await this.transport.disconnectStreamRoom?.().catch(() => undefined);
  }

  private async disconnectSplitStreamConnectionOnly(): Promise<void> {
    this.splitStreamGen += 1;
    this.activeLiveTokenRole = null;
    this.patch({
      splitStreamStatus: "disconnected",
      splitStreamError: null,
    });
    await this.transport.disconnectStreamRoom?.().catch(() => undefined);
  }

  private async ensureSplitStreamConnection(
    channelId: string,
    role: LiveStreamTokenRole,
  ): Promise<{ split: boolean; connected: boolean; stale?: boolean; error?: string }> {
    const api = this.api;
    const voiceToken = this.activeJoinToken;
    if (
      !api ||
      !voiceToken ||
      this.state.joinedChannelId !== channelId ||
      this.state.connectionState.status !== "connected"
    ) {
      return { split: true, connected: false, stale: true };
    }
    if (!this.state.isStreamRoomSplit) {
      return { split: false, connected: false };
    }
    const alreadyConnected = this.transport.isStreamRoomSplit?.() ?? false;
    const roleSatisfied =
      role === "viewer"
        ? this.activeLiveTokenRole === "viewer" || this.activeLiveTokenRole === "broadcaster"
        : this.activeLiveTokenRole === "broadcaster";
    if (alreadyConnected && roleSatisfied) {
      return { split: true, connected: true };
    }

    const splitGen = ++this.splitStreamGen;
    const isStillValid = () =>
      !this.disposed &&
      splitGen === this.splitStreamGen &&
      this.state.joinedChannelId === channelId &&
      this.state.connectionState.status === "connected" &&
      this.state.isStreamRoomSplit;

    this.patch({
      splitStreamStatus: "connecting",
      splitStreamError: null,
    });

    let liveTokenUrl: string | undefined;
    let liveTokenSecret: string | undefined;
    try {
      const liveToken = await api.requestLiveStreamToken(channelId, { role }, voiceToken);
      liveTokenUrl = liveToken.url;
      liveTokenSecret = liveToken.token;
      if (!isStillValid()) {
        return { split: true, connected: false, stale: true };
      }
      this.patch({
        activeStreamNodeId: liveToken.stream_node_id || this.state.activeStreamNodeId,
        activeStreamNodeRegion:
          liveToken.stream_node_region?.trim() || this.state.activeStreamNodeRegion,
        activeLiveRoomName: liveToken.room_name || this.state.activeLiveRoomName,
      });
      await this.transport.connectStreamRoom?.({
        url: liveToken.url,
        token: liveToken.token,
        channel_id: liveToken.channel_id || channelId,
        room_name: liveToken.room_name,
        stream_node_id: liveToken.stream_node_id,
        stream_node_region: liveToken.stream_node_region,
        role: liveToken.role ?? role,
      });
      if (!isStillValid()) {
        // Only tear down if this call is still the newest generation (avoid killing a preempting room).
        if (splitGen === this.splitStreamGen) {
          await this.transport.disconnectStreamRoom?.().catch(() => undefined);
        }
        return { split: true, connected: false, stale: true };
      }
      this.activeLiveTokenRole = liveToken.role ?? role;
      this.patch({
        splitStreamStatus: "connected",
        splitStreamError: null,
      });
      return { split: true, connected: true };
    } catch (err) {
      if (isStreamNotSplitError(err)) {
        if (!isStillValid()) {
          return { split: true, connected: false, stale: true };
        }
        // Clean 409 stream_not_split fallback: keep Voice connected, clear split state, zero error banner.
        this.activeLiveTokenRole = null;
        this.patch({
          isStreamRoomSplit: false,
          activeLiveRoomName: null,
          splitStreamStatus: "disconnected",
          splitStreamError: null,
        });
        await this.transport.disconnectStreamRoom?.().catch(() => undefined);
        return { split: false, connected: false };
      }
      if (!isStillValid()) {
        return { split: true, connected: false, stale: true };
      }
      const rawMessage = err instanceof Error ? err.message : String(err);
      const redacted = redactMediaErrorMessage(rawMessage, [
        voiceToken,
        liveTokenSecret,
        liveTokenUrl && liveTokenUrl.includes("?") ? liveTokenUrl : undefined,
      ]);
      this.activeLiveTokenRole = null;
      this.patch({
        splitStreamStatus: "failed",
        splitStreamError: redacted,
      });
      return { split: true, connected: false, error: redacted };
    }
  }

  async retrySplitStreamConnection(): Promise<boolean> {
    const channelId = this.state.joinedChannelId;
    if (
      !channelId ||
      this.state.connectionState.status !== "connected" ||
      !this.state.isStreamRoomSplit
    ) {
      return false;
    }
    const desiredRole: LiveStreamTokenRole = this.state.isScreenSharing ? "broadcaster" : "viewer";
    const result = await this.ensureSplitStreamConnection(channelId, desiredRole);
    if (!result.connected) {
      return false;
    }
    // Re-subscribe any active watched streams on the recovered Node B room.
    for (const streamId of this.state.subscribedStreamIds) {
      const trackSid = this.resolveTrackSidForStream(streamId);
      if (trackSid) {
        await this.transport.setVideoTrackSubscribed?.(trackSid, true).catch(() => undefined);
      }
    }
    return true;
  }

  async refreshMediaNodes(): Promise<MediaNodeSummary[]> {
    const api = this.api;
    if (!api) return [];
    const expectedScope = this.sessionScopeGeneration;
    const expectedAdminToken = this.adminBearerToken;
    this.patch({ mediaNodesLoading: true, mediaNodesError: null });
    try {
      const items = await api.listMediaNodes(expectedAdminToken);
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedAdminToken !== this.adminBearerToken
      ) {
        return [];
      }
      this.patch({ mediaNodes: items, mediaNodesLoading: false, mediaNodesError: null });
      return items;
    } catch (err) {
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedAdminToken !== this.adminBearerToken
      ) {
        return [];
      }
      const message = redactMediaErrorMessage(
        err instanceof Error ? err.message : "Failed to load media nodes.",
        [expectedAdminToken, this.activeJoinToken],
      );
      this.patch({ mediaNodesLoading: false, mediaNodesError: message });
      return [];
    }
  }

  async updateChannelMediaNodes(
    channelId: string,
    voiceNodeId: string,
    streamNodeId: string,
  ): Promise<{ ok: boolean; error?: string; channel?: Channel }> {
    const api = this.api;
    if (!api) {
      return { ok: false, error: "Not connected to a server." };
    }
    const expectedScope = this.sessionScopeGeneration;
    const expectedAdminToken = this.adminBearerToken;
    const payload: UpdateChannelRequest = {
      voice_node_id: voiceNodeId.trim(),
      stream_node_id: streamNodeId.trim(),
    };
    try {
      const updated = await api.adminUpdateChannel(channelId, payload, expectedAdminToken);
      if (
        this.disposed ||
        expectedScope !== this.sessionScopeGeneration ||
        expectedAdminToken !== this.adminBearerToken
      ) {
        return { ok: false, error: "Session changed." };
      }
      const nextChannels = this.state.channels.map((ch) =>
        ch.id === updated.id ? { ...ch, ...updated } : ch,
      );
      this.patch({ channels: nextChannels });
      this.pushToast("success", "Media nodes updated", updated.name);
      return { ok: true, channel: updated };
    } catch (err) {
      const message = redactMediaErrorMessage(
        err instanceof Error ? err.message : "Failed to update media nodes.",
        [expectedAdminToken, this.activeJoinToken],
      );
      return { ok: false, error: message };
    }
  }

  private async cleanupLiveStateForChannelTransition(options: {
    stopScreenShare: boolean;
    clearStreams?: boolean;
  }): Promise<void> {
    this.liveRefreshGen += 1;
    this.wipeEphemeralWhipSession();
    const prevSubscribed = [...this.state.subscribedStreamIds];
    for (const streamId of prevSubscribed) {
      const trackSid = this.resolveTrackSidForStream(streamId);
      if (trackSid) {
        try {
          await this.transport.setVideoTrackSubscribed?.(trackSid, false);
        } catch {
          // Best-effort unsubscribe during teardown.
        }
      }
    }
    if (options.stopScreenShare && this.state.isScreenSharing) {
      try {
        await this.transport.setScreenShareEnabled?.(false);
      } catch {
        // Best-effort stop screen share during teardown.
      }
    }
    await this.disconnectSplitStreamConnectionOnly();
    const partial: Partial<WebAppViewState> = {
      watchedStreamId: null,
      subscribedStreamIds: [],
      videoQosByTrackSid: {},
      ...(options.stopScreenShare ? { isScreenSharing: false } : {}),
    };
    if (options.clearStreams) {
      partial.liveStreamsByChannel = {};
      partial.liveConfigByChannel = {};
      partial.goLiveModalOpen = false;
      partial.streamAudioById = {};
    }
    this.patch(partial);
  }

  private findStreamById(streamId: string): LiveStream | null {
    for (const list of Object.values(this.state.liveStreamsByChannel)) {
      const match = list.find((s) => s.stream_id === streamId);
      if (match) return match;
    }
    return null;
  }

  private resolveTrackSidForStream(streamId: string): string | null {
    const stream = this.findStreamById(streamId);
    if (stream?.track_sid) return stream.track_sid;
    if (stream && typeof this.transport.getRemoteVideoTracks === "function") {
      const match = this.transport
        .getRemoteVideoTracks()
        .find((t) => t.participantIdentity === stream.participant_identity);
      if (match) return match.trackSid;
    }
    return null;
  }

  private syncTransportWhipIdentities(): void {
    const whipIds: string[] = [];
    for (const list of Object.values(this.state.liveStreamsByChannel)) {
      for (const stream of list) {
        if (stream.source === "whip" && stream.participant_identity) {
          whipIds.push(stream.participant_identity);
        }
      }
    }
    this.transport.setWhipParticipantIdentities?.(whipIds);
  }

  private syncVideoQosAndAutoWatch(): void {
    if (!this.state.autoWatchLive || !this.state.joinedChannelId) return;
    const channelId = this.state.joinedChannelId;
    const streams = getActiveLiveStreams(this.state.liveStreamsByChannel[channelId]);
    const cap = getChannelMaxConcurrentStreams(this.state.liveConfigByChannel[channelId]);
    let count = this.state.subscribedStreamIds.length;
    for (const stream of streams) {
      if (count >= cap) break;
      if (stream.has_video && !this.state.subscribedStreamIds.includes(stream.stream_id)) {
        count += 1;
        void this.watchStream(stream.stream_id);
      }
    }
  }

  async refreshChannelLive(channelId?: string): Promise<void> {
    const targetId = channelId ?? this.state.selectedChannelId ?? this.state.joinedChannelId;
    const api = this.api;
    if (!api || !targetId) return;
    const gen = ++this.liveRefreshGen;
    const serverGen = this.serverConnectGen;
    try {
      const token =
        this.state.joinedChannelId === targetId && this.activeJoinToken
          ? this.activeJoinToken
          : undefined;
      const res = await api.listChannelLiveStreams(targetId, token);
      if (this.disposed || gen !== this.liveRefreshGen || serverGen !== this.serverConnectGen) {
        return;
      }
      const config: LiveChannelConfig = {
        e2eeEnabled: res.e2ee_enabled,
        whipAvailable: res.whip_available,
        maxConcurrentStreams:
          res.max_concurrent_streams >= 1
            ? res.max_concurrent_streams
            : DEFAULT_MAX_CONCURRENT_STREAMS,
        ...(res.voice_node_id ? { voiceNodeId: res.voice_node_id } : {}),
        ...(res.stream_node_id ? { streamNodeId: res.stream_node_id } : {}),
        ...(res.stream_node_region ? { streamNodeRegion: res.stream_node_region } : {}),
        streamSplit: Boolean(res.stream_split),
      };
      this.patch({
        liveStreamsByChannel: {
          ...this.state.liveStreamsByChannel,
          [targetId]: res.streams,
        },
        liveConfigByChannel: {
          ...this.state.liveConfigByChannel,
          [targetId]: config,
        },
      });
      if (targetId === this.state.joinedChannelId && this.state.connectionState.status === "connected") {
        const flippedToUnsplit = this.state.isStreamRoomSplit && !config.streamSplit;
        this.patch({
          ...(config.voiceNodeId ? { activeVoiceNodeId: config.voiceNodeId } : {}),
          ...(config.streamNodeId ? { activeStreamNodeId: config.streamNodeId } : {}),
          ...(config.streamNodeRegion ? { activeStreamNodeRegion: config.streamNodeRegion } : {}),
          isStreamRoomSplit: Boolean(config.streamSplit),
          ...(flippedToUnsplit ? { activeLiveRoomName: null } : {}),
        });
        if (flippedToUnsplit) {
          await this.disconnectSplitStreamConnectionOnly();
        }
      }
      this.syncTransportWhipIdentities();
      if (this.state.autoWatchLive && targetId === this.state.joinedChannelId) {
        this.syncVideoQosAndAutoWatch();
      }
    } catch {
      // Non-fatal: channel live metadata refreshes again on next selection, join, or SSE event.
    }
  }

  async watchStream(streamId: string): Promise<void> {
    const stream = this.findStreamById(streamId);
    const channelId = stream?.channel_id ?? this.state.joinedChannelId ?? this.state.selectedChannelId;
    const cap = channelId
      ? getChannelMaxConcurrentStreams(this.state.liveConfigByChannel[channelId])
      : DEFAULT_MAX_CONCURRENT_STREAMS;

    const already = this.state.subscribedStreamIds.includes(streamId);
    if (!already && this.state.subscribedStreamIds.length >= cap) {
      this.pushToast(
        "error",
        "Watch limit reached",
        `Up to ${cap} concurrent streams can be watched at once.`,
      );
      return;
    }

    const nextSubscribed = already
      ? this.state.subscribedStreamIds
      : [...this.state.subscribedStreamIds, streamId];
    const nextWatched = streamId;
    this.patch({
      subscribedStreamIds: nextSubscribed,
      watchedStreamId: nextWatched,
    });

    if (
      channelId &&
      channelId === this.state.joinedChannelId &&
      this.state.isStreamRoomSplit
    ) {
      const splitRes = await this.ensureSplitStreamConnection(channelId, "viewer");
      if (
        splitRes.stale ||
        this.disposed ||
        this.state.joinedChannelId !== channelId ||
        this.state.connectionState.status !== "connected"
      ) {
        return;
      }
      if (splitRes.split && !splitRes.connected) {
        // Keep primary Voice connected and surface non-destructive retry banner.
        return;
      }
    }

    const trackSid = this.resolveTrackSidForStream(streamId);
    if (trackSid) {
      try {
        await this.transport.setVideoTrackSubscribed?.(trackSid, true);
      } catch (err) {
        this.pushToast(
          "error",
          "Unable to watch stream",
          redactMediaErrorMessage(
            err instanceof Error ? err.message : "Failed to subscribe video track.",
            [this.activeJoinToken],
          ),
        );
      }
    }
    if (stream) {
      const mix = this.state.streamAudioById[streamId] ?? { volume: 1, muted: false };
      this.transport.setStreamAudioMix?.(stream.participant_identity, mix);
      if (trackSid) this.transport.setStreamAudioMix?.(trackSid, mix);
    }
  }

  async stopWatchingStream(streamId?: string): Promise<void> {
    if (!streamId) {
      const toUnsub = [...this.state.subscribedStreamIds];
      this.patch({
        subscribedStreamIds: [],
        watchedStreamId: null,
        videoQosByTrackSid: {},
      });
      for (const id of toUnsub) {
        const trackSid = this.resolveTrackSidForStream(id);
        if (trackSid) {
          await this.transport.setVideoTrackSubscribed?.(trackSid, false).catch(() => undefined);
        }
      }
      if (!this.state.isScreenSharing) {
        await this.disconnectSplitStreamConnectionOnly();
      }
      return;
    }

    const nextSubscribed = this.state.subscribedStreamIds.filter((id) => id !== streamId);
    const nextWatched =
      this.state.watchedStreamId === streamId
        ? (nextSubscribed[0] ?? null)
        : this.state.watchedStreamId;
    const trackSid = this.resolveTrackSidForStream(streamId);
    const nextQos = { ...this.state.videoQosByTrackSid };
    if (trackSid) delete nextQos[trackSid];

    this.patch({
      subscribedStreamIds: nextSubscribed,
      watchedStreamId: nextWatched,
      videoQosByTrackSid: nextQos,
    });
    if (trackSid) {
      await this.transport.setVideoTrackSubscribed?.(trackSid, false).catch(() => undefined);
    }
    if (nextSubscribed.length === 0 && !this.state.isScreenSharing) {
      await this.disconnectSplitStreamConnectionOnly();
    }
  }

  selectActiveStageStream(streamId: string): void {
    if (this.state.subscribedStreamIds.includes(streamId)) {
      this.patch({ watchedStreamId: streamId });
    } else {
      void this.watchStream(streamId);
    }
  }

  setStreamAudio(streamId: string, volume: number, muted: boolean): void {
    const snapped = snapVolumeGain(volume);
    const nextMix = { volume: snapped, muted: Boolean(muted) };
    this.patch({
      streamAudioById: {
        ...this.state.streamAudioById,
        [streamId]: nextMix,
      },
    });
    this.transport.setStreamAudioVolume?.(streamId, snapped);
    this.transport.setStreamAudioMuted?.(streamId, nextMix.muted);
    const stream = this.findStreamById(streamId);
    if (stream) {
      this.transport.setStreamAudioMix?.(stream.participant_identity, nextMix);
      if (stream.track_sid) {
        this.transport.setStreamAudioMix?.(stream.track_sid, nextMix);
      }
    }
  }

  setAutoWatchLive(enabled: boolean): void {
    const next = Boolean(enabled);
    this.transport.setAutoWatchLive?.(next);
    this.patch({ autoWatchLive: next });
    if (next) {
      this.syncVideoQosAndAutoWatch();
    }
  }

  async startScreenShare(
    preset: ScreenSharePreset = this.state.screenSharePreset,
    includeAudio: boolean = this.state.screenShareAudioEnabled,
    showCursor = true,
  ): Promise<boolean> {
    const channelId = this.state.joinedChannelId;
    if (!channelId || this.state.connectionState.status !== "connected") {
      this.pushToast("error", "Join a channel first", "Connect to voice before sharing your screen.");
      return false;
    }
    const channel = this.state.channels.find((c) => c.id === channelId);
    if (channel?.allow_screen_share === false) {
      this.pushToast("error", "Screen share disabled", formatLiveStreamError("screen_share_forbidden"));
      return false;
    }
    if (this.state.isStreamRoomSplit) {
      const splitRes = await this.ensureSplitStreamConnection(channelId, "broadcaster");
      if (
        splitRes.stale ||
        this.disposed ||
        this.state.joinedChannelId !== channelId ||
        this.state.connectionState.status !== "connected"
      ) {
        return false;
      }
      if (splitRes.split && !splitRes.connected) {
        this.pushToast(
          "error",
          "Live-Stream node unavailable",
          splitRes.error ?? "Unable to connect to the Live-Stream node.",
        );
        return false;
      }
    }
    try {
      await this.transport.setScreenShareEnabled?.(true, {
        preset,
        includeAudio,
        showCursor,
      });
      if (
        this.disposed ||
        this.state.joinedChannelId !== channelId ||
        this.state.connectionState.status !== "connected"
      ) {
        await this.transport.setScreenShareEnabled?.(false).catch(() => undefined);
        return false;
      }
      this.patch({
        isScreenSharing: true,
        screenSharePreset: preset,
        screenShareAudioEnabled: includeAudio,
      });
      this.pushToast("success", "Screen sharing started", `${preset}`);
      return true;
    } catch (err) {
      const msg = redactMediaErrorMessage(
        err instanceof Error ? err.message : "Screen sharing was cancelled or unavailable.",
        [this.activeJoinToken],
      );
      this.pushToast("error", "Screen share failed", msg);
      return false;
    }
  }

  async stopScreenShare(): Promise<void> {
    try {
      await this.transport.setScreenShareEnabled?.(false);
    } catch {
      // Best-effort cleanup.
    }
    this.patch({ isScreenSharing: false });
    if (this.state.subscribedStreamIds.length === 0) {
      await this.disconnectSplitStreamConnectionOnly();
    }
  }

  openGoLiveModal(tab?: GoLiveTab): void {
    const nextTab: GoLiveTab = tab ?? "screen_share";
    this.patch({ goLiveModalOpen: true, goLiveTab: nextTab });
    const channelId = this.state.joinedChannelId ?? this.state.selectedChannelId;
    if (channelId && this.api) {
      void this.refreshChannelLive(channelId);
    }
  }

  setGoLiveTab(tab: GoLiveTab): void {
    this.patch({ goLiveTab: tab });
  }

  closeGoLiveModal(): void {
    this.wipeEphemeralWhipSession();
    this.patch({ goLiveModalOpen: false });
  }

  async createWhipIngress(
    title?: string,
    preset: LiveStreamPreset = "bypass",
    password?: string,
  ): Promise<{ ok: boolean; error?: string; code?: string }> {
    const channelId = this.state.joinedChannelId;
    const token = this.activeJoinToken;
    if (!this.api || !channelId || !token) {
      return {
        ok: false,
        code: "unauthorized",
        error: formatLiveStreamError("unauthorized"),
      };
    }

    const channel = this.state.channels.find((c) => c.id === channelId);
    const liveConfig = this.state.liveConfigByChannel[channelId];
    if (channel?.e2ee_enabled || liveConfig?.e2eeEnabled || this.state.e2eeEnabled) {
      return {
        ok: false,
        code: "e2ee_ingress_forbidden",
        error: formatLiveStreamError("e2ee_ingress_forbidden"),
      };
    }

    const api = this.api;
    const serverGen = this.serverConnectGen;
    this.wipeEphemeralWhipSession();
    try {
      const res = await api.createWhipIngress(channelId, token, {
        title,
        preset,
        password,
      });
      // Guard against modal closing, channel changing, server switching, or dispose while in flight.
      // Always send best-effort cleanup DELETE via the captured origin `api` client so a stale
      // join JWT is never sent to a newly connected server.
      if (
        this.disposed ||
        serverGen !== this.serverConnectGen ||
        this.state.joinedChannelId !== channelId ||
        !this.state.goLiveModalOpen
      ) {
        void api.deleteWhipIngress(res.channel_id, token, res.ingress_id).catch(() => undefined);
        return { ok: false, error: "WHIP session discarded because the modal closed or channel changed." };
      }
      const session: EphemeralWhipSession = {
        ingressId: res.ingress_id,
        channelId: res.channel_id,
        title: res.title,
        preset: res.preset,
        whipUrl: res.whip_url,
        streamKey: res.stream_key,
        idleExpiresAt: res.idle_expires_at ?? "",
      };
      this.patch({ ephemeralWhipSession: session });
      void this.refreshChannelLive(channelId);
      return { ok: true };
    } catch (err) {
      const code = err instanceof MumboAPIError ? err.code : undefined;
      const safeError = formatLiveStreamError(
        code,
        err instanceof Error ? err.message : undefined,
        [token, password],
      );
      return { ok: false, code, error: safeError };
    }
  }

  async stopWhipIngress(ingressId: string): Promise<{ ok: boolean; error?: string }> {
    const channelId =
      this.state.ephemeralWhipSession?.channelId ??
      this.state.joinedChannelId ??
      this.state.selectedChannelId;
    const token = this.activeJoinToken;
    const api = this.api;
    const serverGen = this.serverConnectGen;
    this.wipeEphemeralWhipSession();
    if (!api || !channelId || !token) {
      return { ok: false, error: formatLiveStreamError("unauthorized") };
    }
    try {
      await api.deleteWhipIngress(channelId, token, ingressId);
      if (!this.disposed && serverGen === this.serverConnectGen) {
        void this.refreshChannelLive(channelId);
      }
      return { ok: true };
    } catch (err) {
      const code = err instanceof MumboAPIError ? err.code : undefined;
      return {
        ok: false,
        error: formatLiveStreamError(code, err instanceof Error ? err.message : undefined, [token]),
      };
    }
  }

  async resetWhipIngress(
    title?: string,
    preset: LiveStreamPreset = "bypass",
    password?: string,
  ): Promise<{ ok: boolean; error?: string; code?: string }> {
    const prev = this.state.ephemeralWhipSession;
    const serverGen = this.serverConnectGen;
    const channelId = this.state.joinedChannelId;
    if (prev) {
      await this.stopWhipIngress(prev.ingressId);
    }
    if (
      this.disposed ||
      serverGen !== this.serverConnectGen ||
      this.state.joinedChannelId !== channelId ||
      !this.state.goLiveModalOpen
    ) {
      return {
        ok: false,
        error: "WHIP session reset cancelled because the modal closed or channel/server changed.",
      };
    }
    return this.createWhipIngress(title, preset, password);
  }

  attachVideoTrack(trackSid: string, element: HTMLMediaElement): boolean {
    return this.transport.attachVideoTrack?.(trackSid, element) ?? false;
  }

  detachVideoTrack(trackSid: string, element?: HTMLMediaElement): void {
    this.transport.detachVideoTrack?.(trackSid, element);
  }

  resolveStreamTrackSid(streamId: string): string | null {
    return this.resolveTrackSidForStream(streamId);
  }

  async refreshVideoQoS(): Promise<void> {
    if (typeof this.transport.collectVideoQoS !== "function") return;
    try {
      const list = await this.transport.collectVideoQoS();
      const map: Record<string, VideoQoSSnapshot> = {};
      for (const snap of list) {
        if (snap.track_sid) {
          map[snap.track_sid] = snap;
        }
      }
      this.patch({ videoQosByTrackSid: map });
    } catch {
      // Ignore stats polling errors when disconnected.
    }
  }

  dispose(): void {
    this.disposed = true;
    if (
      this.unloadHandler &&
      typeof window !== "undefined" &&
      typeof window.removeEventListener === "function"
    ) {
      window.removeEventListener("pagehide", this.unloadHandler);
      window.removeEventListener("beforeunload", this.unloadHandler);
      this.unloadHandler = undefined;
    }
    if (
      this.visibilityChangeHandler &&
      typeof document !== "undefined" &&
      typeof document.removeEventListener === "function"
    ) {
      document.removeEventListener("visibilitychange", this.visibilityChangeHandler);
      this.visibilityChangeHandler = undefined;
    }
    this.stopPreconnectStatusPolling();
    this.stopServerRttPolling();
    this.preconnectRecoveryCooldownByUrl.clear();
    void this.stopLoopback();
    this.clearChannelSwitchResetTimer();
    this.clearPostJoinRefreshTimer();
    if (this.deferredUpdateTimer !== null) {
      clearTimeout(this.deferredUpdateTimer);
      this.deferredUpdateTimer = null;
    }
    this.stopPeriodicUpdateChecks();
    this.updateCheckAbort?.abort();
    this.updateCheckAbort = null;
    this.updateCheckGen += 1;
    this.channelSwitchGen += 1;
    this.sessionConnectClaimGen = 0;
    this.channelSwitchAbort?.abort();
    this.channelSwitchAbort = null;
    this.speculativeToken = null;
    this.stopEventStream();
    this.wipeEphemeralWhipSession();
    this.clearActiveAuthSession({ bumpGeneration: true, restoreGuestIdentity: false });
    this.clearStreamHandlers();
    this.clearAllTyping(false);
    this.clearReadReceiptAndSyncState(true);
    this.clearAttachmentSessionState(true);
    clearMessageTokenCache();
    this.unsubOriginalDownloads();
    this.unsubSession?.();
    this.unsubExtended?.();
    this.unsubVideoTracks?.();
    this.unsubSplitStream?.();
    this.unsubAudioMixEvents?.();
    this.unsubMicPreview?.();
    this.audioMixCoordinator.dispose();
    this.localMicPreview.dispose();
    this.session.dispose();
    for (const timer of this.toastTimers.values()) clearTimeout(timer);
    this.toastTimers.clear();
    for (const timer of this.pendingChatTimers.values()) clearTimeout(timer);
    this.pendingChatTimers.clear();
    this.listeners.clear();
    this.micPreviewListeners.clear();
    this.speakingListeners.clear();
    this.serverRttListeners.clear();
    this.channelSwitchListeners.clear();
  }

  private pickInitialChannel(channels: readonly Channel[]): string | null {
    if (channels.length === 0) return null;
    if (
      this.state.inviteChannelId &&
      channels.some((c) => c.id === this.state.inviteChannelId)
    ) {
      return this.state.inviteChannelId;
    }
    if (
      this.state.selectedChannelId &&
      channels.some((c) => c.id === this.state.selectedChannelId)
    ) {
      return this.state.selectedChannelId;
    }
    const rootId = this.state.serverInfo?.root_channel_id;
    if (rootId && channels.some((c) => c.id === rootId)) return rootId;
    return channels[0].id;
  }

  private resolveChannelName(channelId: string): string {
    const match = this.state.channels.find((c) => c.id === channelId);
    return match?.name ?? channelId;
  }

  private startEventStream(serverUrl: string, bearerToken: string | null = null): void {
    this.stopEventStream();
    const trimmedToken = bearerToken?.trim() ?? "";
    this.activeEventStreamToken = trimmedToken.length > 0 ? trimmedToken : null;
    try {
      const stream = new MumboEventStreamClient({
        baseUrl: serverUrl,
        bearerToken: this.activeEventStreamToken,
        fetchImpl: this.fetchImpl,
        onEvent: (event) => this.handlePublicEvent(event),
        onLag: () => {
          void this.refreshServerData();
          const activeId = this.state.selectedChannelId ?? this.state.joinedChannelId;
          if (activeId) {
            void this.loadChannelHistory(activeId);
          }
          const activePeer = this.state.activeDirectPeer;
          if (activePeer) {
            void this.loadDirectMessages(activePeer);
          }
        },
        onStateChange: (eventStreamState) => {
          this.patch({ eventStreamState });
        },
      });
      this.eventStream = stream;
      stream.start();
    } catch {
      this.activeEventStreamToken = null;
      this.patch({ eventStreamState: "closed" });
    }
  }

  private stopEventStream(): void {
    this.activeEventStreamToken = null;
    if (this.eventStream) {
      this.eventStream.stop();
      this.eventStream = null;
    }
  }

  private handlePublicEvent(event: PublicEvent): void {
    // Unconditionally advance sequence on every applied SSE event so late HTTP
    // snapshots never clobber fresher server push state.
    this.eventSequenceApplied += 1;

    const prevParticipants = this.state.participants;
    const next = applyPublicEvent(
      this.state.channels,
      prevParticipants,
      event,
      this.state.liveStreamsByChannel,
      this.effectiveLocalIdentity(),
    );
    const activeChannelStillExists =
      this.state.selectedChannelId === null ||
      next.channels.some((c) => c.id === this.state.selectedChannelId);
    const nextLiveMap = next.liveStreamsByChannel ?? this.state.liveStreamsByChannel;

    let nextSubscribed = this.state.subscribedStreamIds;
    let nextWatched = this.state.watchedStreamId;
    let nextMessagesByChannel = this.state.messagesByChannel;
    let nextDirectMessagesByPeer = this.state.directMessagesByPeer;
    let nextDirectConversations = this.state.directConversations;
    let nextReadCursorsByChannel = this.state.readCursorsByChannel;
    let nextDirectReadCursorsByPeer = this.state.directReadCursorsByPeer;
    let nextDirectPeerReceiptsByPeer = this.state.directPeerReceiptsByPeer;
    let nextUnreadByChannel = this.state.unreadCountByChannel;
    let nextMentionUnreadByChannel = this.state.mentionUnreadCountByChannel;
    let nextUnreadByPeer = this.state.unreadCountByPeer;
    let nextTypingByChannel = this.state.typingByChannel ?? {};
    let nextTypingByDirectPeer = this.state.typingByDirectPeer ?? {};
    let typingChanged = false;

    if (event.type === "live_stream_ended" || event.type === "channel_deleted") {
      const survivingStreamIds = new Set<string>();
      for (const list of Object.values(nextLiveMap)) {
        for (const s of list) survivingStreamIds.add(s.stream_id);
      }
      const pruned = this.state.subscribedStreamIds.filter((id) => survivingStreamIds.has(id));
      if (pruned.length !== this.state.subscribedStreamIds.length) {
        nextSubscribed = pruned;
        if (nextWatched && !survivingStreamIds.has(nextWatched)) {
          nextWatched = pruned[0] ?? null;
        }
      }
    }

    if (next.messageCreated) {
      const { channelId, entry } = next.messageCreated;
      const existing = nextMessagesByChannel[channelId] ?? [];
      const alreadyExists = existing.some(
        (m) =>
          m.id === entry.id ||
          (entry.clientMsgId
            ? m.id === entry.clientMsgId || m.clientMsgId === entry.clientMsgId
            : m.clientMsgId === entry.id),
      );
      nextMessagesByChannel = {
        ...nextMessagesByChannel,
        [channelId]: dedupeAndMergeMessages(existing, [entry]),
      };
      this.clearPendingChatTimer(entry.id);
      if (entry.clientMsgId) this.clearPendingChatTimer(entry.clientMsgId);

      const clearedTyping = clearTypingForMessage({
        scope: "channel",
        channelId,
        senderIdentity: entry.senderId,
        typingByChannel: nextTypingByChannel,
        typingByDirectPeer: nextTypingByDirectPeer,
      });
      if (clearedTyping.changed) {
        nextTypingByChannel = clearedTyping.typingByChannel;
        nextTypingByDirectPeer = clearedTyping.typingByDirectPeer;
        typingChanged = true;
      }

      const localIdentity = this.effectiveLocalIdentity();
      const isSelf = Boolean(localIdentity) && entry.senderId === localIdentity;
      const isFocused =
        this.state.activeDirectPeer === null && this.state.selectedChannelId === channelId;
      const isIgnored = this.state.ignoredIdentities.includes(entry.senderId);
      const isMention = isMessageMentioningUser(entry, localIdentity, {
        ignoredIdentities: this.state.ignoredIdentities,
      });

      if (!isSelf && !alreadyExists && !isFocused && !isIgnored) {
        nextUnreadByChannel = {
          ...nextUnreadByChannel,
          [channelId]: (nextUnreadByChannel[channelId] ?? 0) + 1,
        };
        if (isMention) {
          nextMentionUnreadByChannel = {
            ...nextMentionUnreadByChannel,
            [channelId]: (nextMentionUnreadByChannel[channelId] ?? 0) + 1,
          };
          if (this.state.notifyChatMention) {
            const channelName = this.resolveChannelName(channelId);
            const toastBody =
              entry.body ||
              (entry.attachmentIds?.length
                ? `${entry.attachmentIds.length} image attachment${entry.attachmentIds.length > 1 ? "s" : ""}`
                : "Mentioned you");
            this.pushToast(
              "info",
              `${entry.senderName} in #${channelName}`,
              toastBody,
              TOAST_CHAT_DURATION_MS,
            );
          }
        }
      }
    }

    if (next.messageUpdated) {
      const { channelId, entry } = next.messageUpdated;
      const existing = nextMessagesByChannel[channelId] ?? [];
      const exists = existing.some(
        (m) =>
          m.id === entry.id ||
          (entry.clientMsgId
            ? m.id === entry.clientMsgId || m.clientMsgId === entry.clientMsgId
            : m.clientMsgId === entry.id),
      );
      if (exists) {
        nextMessagesByChannel = {
          ...nextMessagesByChannel,
          [channelId]: dedupeAndMergeMessages(existing, [entry]),
        };
      }
      // Strictly never bump unread counts, mention unread counts, or trigger notifications on edit.
    }

    if (next.directMessageUpdated) {
      const { peerIdentity, entry } = next.directMessageUpdated;
      const localIdentity = this.effectiveLocalIdentity();
      const isSelf = Boolean(localIdentity) && entry.senderId === localIdentity;
      const isIgnored = !isSelf && this.state.ignoredIdentities.includes(entry.senderId);
      if (!isIgnored) {
        const existing = nextDirectMessagesByPeer[peerIdentity] ?? [];
        const exists = existing.some(
          (m) =>
            m.id === entry.id ||
            (entry.clientMsgId
              ? m.id === entry.clientMsgId || m.clientMsgId === entry.clientMsgId
              : m.clientMsgId === entry.id),
        );
        if (exists) {
          nextDirectMessagesByPeer = {
            ...nextDirectMessagesByPeer,
            [peerIdentity]: dedupeAndMergeMessages(existing, [entry]),
          };
        }
      }
      // Strictly never bump unread counts, log DM payloads, or trigger notifications on edit.
    }

    if (next.messageDeleted) {
      const { channelId, entry } = next.messageDeleted;
      const existing = nextMessagesByChannel[channelId] ?? [];
      const exists = existing.some(
        (m) =>
          m.id === entry.id ||
          (entry.clientMsgId
            ? m.id === entry.clientMsgId || m.clientMsgId === entry.clientMsgId
            : m.clientMsgId === entry.id),
      );
      if (exists) {
        nextMessagesByChannel = {
          ...nextMessagesByChannel,
          [channelId]: dedupeAndMergeMessages(existing, [entry]),
        };
      }
    }

    if (next.directMessageDeleted) {
      const { peerIdentity, entry } = next.directMessageDeleted;
      const localIdentity = this.effectiveLocalIdentity();
      const isSelf = Boolean(localIdentity) && entry.senderId === localIdentity;
      const isIgnored = !isSelf && this.state.ignoredIdentities.includes(entry.senderId);
      if (!isIgnored) {
        const existing = nextDirectMessagesByPeer[peerIdentity] ?? [];
        const exists = existing.some(
          (m) =>
            m.id === entry.id ||
            (entry.clientMsgId
              ? m.id === entry.clientMsgId || m.clientMsgId === entry.clientMsgId
              : m.clientMsgId === entry.id),
        );
        if (exists) {
          nextDirectMessagesByPeer = {
            ...nextDirectMessagesByPeer,
            [peerIdentity]: dedupeAndMergeMessages(existing, [entry]),
          };
        }
      }
    }

    if (next.messageReactionsUpdated) {
      const payload = next.messageReactionsUpdated;
      const localIdentity = this.effectiveLocalIdentity();
      if (payload.scope === "channel" && payload.channel_id) {
        const existing = nextMessagesByChannel[payload.channel_id] ?? [];
        if (existing.some((m) => m.id === payload.message_id && !m.deletedAt)) {
          nextMessagesByChannel = {
            ...nextMessagesByChannel,
            [payload.channel_id]: existing.map((m) => {
              if (m.id !== payload.message_id || m.deletedAt) return m;
              const updatedReactions = applyReactionUpdatedEvent(
                m.reactions,
                payload,
                localIdentity,
              );
              return {
                ...m,
                reactions: updatedReactions.length > 0 ? updatedReactions : undefined,
              };
            }),
          };
        }
      } else if (payload.scope === "direct") {
        const peerIdentity = resolveDirectReactionPeerIdentity(payload, localIdentity);
        if (peerIdentity) {
          const existing = nextDirectMessagesByPeer[peerIdentity] ?? [];
          if (existing.some((m) => m.id === payload.message_id && !m.deletedAt)) {
            nextDirectMessagesByPeer = {
              ...nextDirectMessagesByPeer,
              [peerIdentity]: existing.map((m) => {
                if (m.id !== payload.message_id || m.deletedAt) return m;
                const updatedReactions = applyReactionUpdatedEvent(
                  m.reactions,
                  payload,
                  localIdentity,
                );
                return {
                  ...m,
                  reactions: updatedReactions.length > 0 ? updatedReactions : undefined,
                };
              }),
            };
          }
        }
      }
    }

    if (next.directMessageCreated) {
      const { peerIdentity, entry } = next.directMessageCreated;
      const localIdentity = this.effectiveLocalIdentity();
      const isSelf = Boolean(localIdentity) && entry.senderId === localIdentity;
      const isIgnored = !isSelf && this.state.ignoredIdentities.includes(entry.senderId);
      const existing = nextDirectMessagesByPeer[peerIdentity] ?? [];
      const alreadyExists = existing.some(
        (m) =>
          m.id === entry.id ||
          (entry.clientMsgId
            ? m.id === entry.clientMsgId || m.clientMsgId === entry.clientMsgId
            : m.clientMsgId === entry.id),
      );
      if (!isIgnored) {
        const clearedDmTyping = clearTypingForMessage({
          scope: "direct",
          peerIdentity,
          senderIdentity: entry.senderId,
          typingByChannel: nextTypingByChannel,
          typingByDirectPeer: nextTypingByDirectPeer,
        });
        if (clearedDmTyping.changed) {
          nextTypingByChannel = clearedDmTyping.typingByChannel;
          nextTypingByDirectPeer = clearedDmTyping.typingByDirectPeer;
          typingChanged = true;
        }
        this.directConversationsMutationGeneration += 1;
        nextDirectMessagesByPeer = {
          ...nextDirectMessagesByPeer,
          [peerIdentity]: dedupeAndMergeMessages(existing, [entry]),
        };
        const isFocusedDm = this.state.activeDirectPeer === peerIdentity;
        const shouldIncrementUnread = !isSelf && !alreadyExists && !isFocusedDm;
        const peerDisplayName =
          next.participants.find((p) => p.identity === peerIdentity)?.display_name ??
          (!isSelf ? entry.senderName : undefined);
        nextDirectConversations = upsertDirectConversationFromMessage(
          nextDirectConversations,
          entry,
          peerIdentity,
          {
            localIdentity: this.effectiveLocalIdentity(),
            peerDisplayName,
            incrementUnread: shouldIncrementUnread,
          },
        );
        if (shouldIncrementUnread) {
          nextUnreadByPeer = {
            ...nextUnreadByPeer,
            [peerIdentity]: (nextUnreadByPeer[peerIdentity] ?? 0) + 1,
          };
        } else if (isFocusedDm && !isSelf) {
          nextUnreadByPeer = {
            ...nextUnreadByPeer,
            [peerIdentity]: 0,
          };
        }
      }
    }

    if (next.readCursorUpdated) {
      const applied = applyReadCursorUpdatedEvent({
        payload: next.readCursorUpdated,
        localIdentity: this.effectiveLocalIdentity(),
        readCursorsByChannel: nextReadCursorsByChannel,
        directReadCursorsByPeer: nextDirectReadCursorsByPeer,
        directPeerReceiptsByPeer: nextDirectPeerReceiptsByPeer,
        unreadCountByChannel: nextUnreadByChannel,
        unreadCountByPeer: nextUnreadByPeer,
      });
      if (applied.applied) {
        nextReadCursorsByChannel = applied.readCursorsByChannel;
        nextDirectReadCursorsByPeer = applied.directReadCursorsByPeer;
        nextDirectPeerReceiptsByPeer = applied.directPeerReceiptsByPeer;
        nextUnreadByChannel = applied.unreadCountByChannel;
        nextUnreadByPeer = applied.unreadCountByPeer;
        if (
          next.readCursorUpdated.scope === "direct" &&
          next.readCursorUpdated.identity === this.effectiveLocalIdentity() &&
          next.readCursorUpdated.peer_identity
        ) {
          const peerId = next.readCursorUpdated.peer_identity;
          const nextPeerUnread = nextUnreadByPeer[peerId] ?? 0;
          this.directConversationsMutationGeneration += 1;
          nextDirectConversations = nextDirectConversations.map((c) =>
            c.peer_identity === peerId ? { ...c, unread_count: nextPeerUnread } : c,
          );
        }
      }
    }

    if (next.typingUpdated) {
      const tp = next.typingUpdated;
      const historyEntries =
        tp.scope === "direct"
          ? (nextDirectMessagesByPeer[tp.identity.trim()] ?? [])
          : (tp.channel_id ? (nextMessagesByChannel[tp.channel_id.trim()] ?? []) : []);
      const appliedTyping = applyTypingUpdatedEvent({
        payload: tp,
        localIdentity: this.effectiveLocalIdentity(),
        ignoredIdentities: this.state.ignoredIdentities,
        typingByChannel: nextTypingByChannel,
        typingByDirectPeer: nextTypingByDirectPeer,
        nowMs: Date.now(),
        socialAliases: this.state.socialAliasesByIdentity,
        presenceParticipants: next.participants,
        historySenderNames: buildHistorySenderNames(historyEntries),
      });
      if (appliedTyping.applied) {
        nextTypingByChannel = appliedTyping.typingByChannel;
        nextTypingByDirectPeer = appliedTyping.typingByDirectPeer;
        typingChanged = true;
      }
    }

    this.patch({
      channels: next.channels,
      participants: next.participants,
      liveStreamsByChannel: nextLiveMap,
      messagesByChannel: nextMessagesByChannel,
      directMessagesByPeer: nextDirectMessagesByPeer,
      directConversations: nextDirectConversations,
      readCursorsByChannel: nextReadCursorsByChannel,
      directReadCursorsByPeer: nextDirectReadCursorsByPeer,
      directPeerReceiptsByPeer: nextDirectPeerReceiptsByPeer,
      unreadCountByChannel: nextUnreadByChannel,
      mentionUnreadCountByChannel: nextMentionUnreadByChannel,
      unreadCountByPeer: nextUnreadByPeer,
      ...(typingChanged
        ? {
            typingByChannel: nextTypingByChannel,
            typingByDirectPeer: nextTypingByDirectPeer,
            typingParticipantsByChannel: buildLegacyTypingNamesByChannel(nextTypingByChannel),
          }
        : {}),
      subscribedStreamIds: nextSubscribed,
      watchedStreamId: nextWatched,
      selectedChannelId: activeChannelStillExists
        ? this.state.selectedChannelId
        : (next.channels[0]?.id ?? null),
    });

    if (typingChanged) {
      this.scheduleNextTypingExpiry();
    }

    if (
      next.directMessageCreated &&
      next.directMessageCreated.entry.attachmentIds &&
      next.directMessageCreated.entry.attachmentIds.length > 0 &&
      this.activeJoinToken &&
      this.state.activeDirectPeer === next.directMessageCreated.peerIdentity &&
      !this.state.ignoredIdentities.includes(next.directMessageCreated.entry.senderId)
    ) {
      this.enqueueEagerOriginalDownloads(next.directMessageCreated.entry.attachmentIds);
    }

    if (
      next.directMessageCreated &&
      next.directMessageCreated.entry.senderId !== this.effectiveLocalIdentity() &&
      this.state.activeDirectPeer === next.directMessageCreated.peerIdentity &&
      this.activeJoinToken &&
      !this.state.ignoredIdentities.includes(next.directMessageCreated.entry.senderId)
    ) {
      this.scheduleMarkDirectRead(
        next.directMessageCreated.peerIdentity,
        next.directMessageCreated.entry.id,
        next.directMessageCreated.entry.seq,
      );
    }

    if (
      next.messageCreated &&
      next.messageCreated.entry.attachmentIds &&
      next.messageCreated.entry.attachmentIds.length > 0 &&
      this.activeJoinToken &&
      (next.messageCreated.channelId === this.state.selectedChannelId ||
        next.messageCreated.channelId === this.state.joinedChannelId)
    ) {
      this.enqueueEagerOriginalDownloads(next.messageCreated.entry.attachmentIds);
    }

    if (
      next.messageCreated &&
      next.messageCreated.entry.senderId !== this.effectiveLocalIdentity() &&
      this.state.activeDirectPeer === null &&
      this.state.selectedChannelId === next.messageCreated.channelId &&
      this.activeJoinToken
    ) {
      this.scheduleMarkChannelRead(
        next.messageCreated.channelId,
        next.messageCreated.entry.id,
        next.messageCreated.entry.seq,
      );
    }

    if (
      event.type === "live_stream_started" ||
      event.type === "live_stream_updated" ||
      event.type === "live_stream_ended"
    ) {
      this.syncTransportWhipIdentities();
      if (
        this.state.autoWatchLive &&
        event.type !== "live_stream_ended" &&
        event.live_stream &&
        event.live_stream.channel_id === this.state.joinedChannelId &&
        event.live_stream.has_video &&
        (event.live_stream.status === "live" || event.live_stream.status === "buffering")
      ) {
        const cfg = this.state.liveConfigByChannel[event.live_stream.channel_id];
        const cap = getChannelMaxConcurrentStreams(cfg);
        if (
          !this.state.subscribedStreamIds.includes(event.live_stream.stream_id) &&
          this.state.subscribedStreamIds.length < cap
        ) {
          void this.watchStream(event.live_stream.stream_id);
        }
      }
    }

    if (
      event.type === "channel_created" ||
      event.type === "channel_updated" ||
      event.type === "channel_deleted"
    ) {
      this.syncMcpChannels(next.channels);
      if (
        event.type === "channel_updated" &&
        event.channel &&
        event.channel.id === this.state.joinedChannelId
      ) {
        const chE2EE =
          event.channel.e2ee_enabled === true ||
          (event.channel.e2ee_mode !== undefined && event.channel.e2ee_mode !== "none");
        if (chE2EE) {
          this.audioMixCoordinator.handleE2EEActivated();
          if (!this.state.e2eeEnabled) {
            this.patch({ e2eeEnabled: true });
          }
        }
      }
    }

    if (event.type === "presence_updated") {
      this.syncCoordinatorParticipantsDiff(prevParticipants, next.participants);
    }
  }

  private computeLocalSpeaking(overrides?: Partial<WebAppViewState>): boolean {
    const s = overrides ? { ...this.state, ...overrides } : this.state;
    return resolveLocalSpeakingState({
      connectionStatus: s.connectionState.status,
      isMicrophoneEnabled: !s.isMuted,
      isChannelUplinkPaused: s.loopback.uplinkPaused,
      loopbackMode: s.loopback.mode,
      isLocallyMuted: s.isMuted,
      isLocallyDeafened: s.isDeafened,
      transmitMode: s.transmitMode,
      isPttActive: s.isPttPressed,
      isProcessorActive: s.isLocalProcessorActive,
      isGateOpen: s.localGateOpen,
    });
  }

  private filterSpeakersForLocalState(
    speakerIds: readonly string[],
    isLocalSpeaking: boolean,
  ): string[] {
    const localId = this.effectiveLocalIdentity();
    const visible = speakerIds.filter(
      (id) => !isMixerServiceIdentity(id, this.state.audioMix.mixerIdentity),
    );
    const filtered = localId
      ? visible.filter((id) => id !== localId)
      : [...visible];
    if (localId && isLocalSpeaking) {
      filtered.push(localId);
    }
    return filtered;
  }

  private handleSessionSnapshot(snap: WebVoiceSessionSnapshot): void {
    this.transport.setLocalAudioGateState?.({
      transmitMode: snap.transmit_mode,
      isPttPressed: snap.is_ptt_pressed,
      loopbackMode: this.state.loopback.mode,
    });
    const nextLocalGateOpen =
      snap.connection_state.status === "disconnected" || snap.is_muted || snap.is_deafened
        ? false
        : this.state.localGateOpen;
    const isSwitchInFlight =
      this.state.channelSwitch.phase === "requesting_token" ||
      this.state.channelSwitch.phase === "connecting_media" ||
      this.state.channelSwitch.phase === "finalizing";
    const preserveJoinedDuringSwitch =
      isSwitchInFlight &&
      this.state.joinedChannelId !== null &&
      snap.connection_state.status !== "connected";
    const nextPartial: Partial<WebAppViewState> = {
      connectionState: snap.connection_state,
      isMuted: snap.is_muted,
      isDeafened: snap.is_deafened,
      transmitMode: snap.transmit_mode,
      isPttPressed: snap.is_ptt_pressed,
      localGateOpen: nextLocalGateOpen,
      joinedChannelId: preserveJoinedDuringSwitch
        ? this.state.joinedChannelId
        : snap.connection_state.status === "disconnected"
          ? null
          : (snap.channel_id ?? this.state.joinedChannelId),
      joinedRoomName: preserveJoinedDuringSwitch
        ? this.state.joinedRoomName
        : snap.connection_state.status === "disconnected"
          ? null
          : (snap.room_name ?? this.state.joinedRoomName),
    };
    const isLocalSpeaking = this.computeLocalSpeaking(nextPartial);
    const activeSpeakerIds = this.filterSpeakersForLocalState(
      this.rawActiveSpeakerIds,
      isLocalSpeaking,
    );
    const isUnexpectedDisconnect =
      snap.connection_state.status === "disconnected" &&
      this.state.ephemeralWhipSession !== null;
    if (isUnexpectedDisconnect) {
      wipeEphemeralWhipSession(this.state.ephemeralWhipSession);
    }
    this.patch({
      ...nextPartial,
      ...(snap.connection_state.status === "disconnected"
        ? {
            ephemeralWhipSession: null,
            isScreenSharing: false,
            subscribedStreamIds: [],
            watchedStreamId: null,
            videoQosByTrackSid: {},
          }
        : {}),
      isLocalSpeaking,
      activeSpeakerIds,
    });
    void this.localMicPreview.setMutedMonitorAllowed(this.shouldAllowMutedMicMonitor());
  }

  private handleExtendedSnapshot(ext: LiveKitExtendedSnapshot): void {
    this.rawActiveSpeakerIds = [...ext.active_speaker_identities];
    const isLocalSpeaking = this.computeLocalSpeaking({
      connectionState: ext.connection_state,
      isMuted: ext.is_muted,
      isDeafened: ext.is_deafened,
      transmitMode: ext.transmit_mode,
      isPttPressed: ext.is_ptt_pressed,
    });
    const activeSpeakerIds = this.filterSpeakersForLocalState(
      this.rawActiveSpeakerIds,
      isLocalSpeaking,
    );
    this.patch({
      isRecording: ext.is_recording,
      isLocalSpeaking,
      activeSpeakerIds,
      connectionQuality: ext.connection_quality,
      e2eeEnabled: ext.e2ee_enabled,
      ...(typeof ext.is_screen_sharing === "boolean"
        ? { isScreenSharing: ext.is_screen_sharing }
        : {}),
    });
    void this.localMicPreview.setMutedMonitorAllowed(this.shouldAllowMutedMicMonitor());
    if (ext.duplicate_identity_kicked) {
      this.pushToast("error", "Disconnected", "Another session joined with your identity.");
    }
  }

  private async acquireJoinToken(
    targetId: string,
    identity: string,
    displayName: string,
  ): Promise<JoinTokenResponse> {
    const authSession = this.getActiveServerScopedAuthSession();
    const bearerToken = authSession?.accessToken ?? null;
    const effectiveIdentity =
      authSession && !this.isGuestAuthSession(authSession)
        ? authSession.user.user_id
        : identity;
    const preferredMode = this.getCurrentPreferredAudioMixMode();
    const spec = this.speculativeToken;
    if (
      spec &&
      spec.serverConnectGen === this.serverConnectGen &&
      spec.channelId === targetId &&
      spec.identity === effectiveIdentity &&
      spec.displayName === displayName &&
      spec.bearerToken === bearerToken &&
      spec.preferredAudioMixMode === preferredMode &&
      Date.now() - spec.createdAtMs <= SPECULATIVE_TOKEN_TTL_MS
    ) {
      this.speculativeToken = null;
      const prefetched = await spec.promise;
      if (prefetched) {
        return prefetched;
      }
    } else if (
      spec &&
      (Date.now() - spec.createdAtMs > SPECULATIVE_TOKEN_TTL_MS ||
        spec.preferredAudioMixMode !== preferredMode)
    ) {
      this.speculativeToken = null;
    }
    return this.api!.requestJoinToken(
      targetId,
      {
        identity: effectiveIdentity,
        display_name: displayName,
        preferred_audio_mix_mode: preferredMode,
      },
      bearerToken,
    );
  }

  private registerChatStreamHandlers(channelId: string): void {
    this.clearStreamHandlers();
    const handleIncoming = async (
      reader: { readAll(): Promise<string>; info?: { id?: string } },
      participantInfo: { identity: string },
    ): Promise<void> => {
      try {
        const raw = await reader.readAll();
        if (!raw) return;
        let body = raw;
        let id = reader.info?.id || `rx-${Date.now()}-${this.nextMsgSeq++}`;
        let sentAtIso = new Date().toISOString();
        let attachmentIds: string[] = [];
        let mentionIdentities: string[] = [];
        let mentionAll = false;
        try {
          const parsed = JSON.parse(raw) as Partial<MumboTextMessagePayload>;
          if (typeof parsed.body === "string") {
            body = parsed.body;
          }
          if (typeof parsed.id === "string" && parsed.id.length > 0) {
            id = parsed.id;
          }
          if (typeof parsed.sent_at === "string" && parsed.sent_at.length > 0) {
            sentAtIso = parsed.sent_at;
          }
          if (Array.isArray(parsed.attachment_ids)) {
            attachmentIds = validateAttachmentIds(parsed.attachment_ids);
          }
          if (Array.isArray(parsed.mention_identities)) {
            mentionIdentities = sanitizeMentionIdentities(parsed.mention_identities);
          }
          if (parsed.mention_all === true) {
            mentionAll = true;
          }
        } catch {
          // Treat plain text payloads cleanly.
        }
        if (!body && attachmentIds.length === 0) return;
        // Always attribute sender using SFU-verified participantInfo.identity.
        const verifiedSenderId = participantInfo.identity || "unknown";
        const participant = this.findParticipant(verifiedSenderId);
        const senderName = preferredDisplayLabel({
          displayName: participant?.display_name,
          userId: verifiedSenderId,
          isGuest: !isInternalUserId(verifiedSenderId),
        });
        const knownIds = this.state.participants.map((p) => p.identity);
        const verifiedMentions = extractMentionsFromBody(body, [...knownIds, ...mentionIdentities], false);
        const finalMentionIds =
          mentionIdentities.length > 0 ? mentionIdentities : verifiedMentions.mentionIdentities;
        const finalMentionAll = mentionAll || verifiedMentions.mentionAll;

        const existingChannelMsgs = this.state.messagesByChannel[channelId] ?? [];
        const alreadyExists = existingChannelMsgs.some((m) => m.id === id || m.clientMsgId === id);
        this.clearPendingChatTimer(id);
        const incomingEntry: ChatMessageEntry = {
          id,
          channelId,
          kind: "chat",
          senderId: verifiedSenderId,
          senderName,
          body,
          attachmentIds: attachmentIds.length > 0 ? attachmentIds : undefined,
          ...(finalMentionIds.length > 0 ? { mentionIdentities: finalMentionIds } : {}),
          ...(finalMentionAll ? { mentionAll: true } : {}),
          sentAtIso,
          status: "sent",
        };
        this.upsertMessage(channelId, incomingEntry);
        if (attachmentIds.length > 0 && this.activeJoinToken) {
          this.enqueueEagerOriginalDownloads(attachmentIds);
        }
        const localIdentity = this.effectiveLocalIdentity();
        const isSelf = verifiedSenderId === localIdentity;
        const isFocused =
          this.state.activeDirectPeer === null && this.state.selectedChannelId === channelId;
        const isIgnored = this.state.ignoredIdentities.includes(verifiedSenderId);
        const isMention = isMessageMentioningUser(incomingEntry, localIdentity, {
          ignoredIdentities: this.state.ignoredIdentities,
        });
        if (!isSelf && !alreadyExists && !isFocused && !isIgnored) {
          if (isMention) {
            this.patch({
              mentionUnreadCountByChannel: {
                ...this.state.mentionUnreadCountByChannel,
                [channelId]: (this.state.mentionUnreadCountByChannel[channelId] ?? 0) + 1,
              },
            });
            if (this.state.notifyChatMention) {
              const toastBody =
                body || `${attachmentIds.length} image attachment${attachmentIds.length > 1 ? "s" : ""}`;
              this.pushToast("info", senderName, toastBody, TOAST_CHAT_DURATION_MS);
            }
          } else {
            const toastBody =
              body || `${attachmentIds.length} image attachment${attachmentIds.length > 1 ? "s" : ""}`;
            this.pushToast("info", senderName, toastBody, TOAST_CHAT_DURATION_MS);
          }
        }
      } catch {
        // Ignore malformed incoming stream frames.
      }
    };

    try {
      this.unregisterStreamHandlers.push(
        this.transport.registerTextStreamHandler(MUMBO_REALTIME_TOPICS.textChat, handleIncoming),
      );
    } catch {
      // Room may not support text streams in minimal test doubles.
    }
    try {
      this.unregisterStreamHandlers.push(
        this.transport.registerTextStreamHandler(MUMBO_REALTIME_TOPICS.legacyChat, handleIncoming),
      );
    } catch {
      // Ignore unsupported legacy registration.
    }
  }

  private clearStreamHandlers(): void {
    while (this.unregisterStreamHandlers.length > 0) {
      const fn = this.unregisterStreamHandlers.pop();
      try {
        fn?.();
      } catch {
        // Ignore cleanup errors.
      }
    }
  }

  private findParticipant(identity: string): PresenceParticipant | undefined {
    return this.state.participants.find((p) => p.identity === identity);
  }

  private appendSystemMessage(channelId: string, body: string): void {
    const entry: ChatMessageEntry = {
      id: `sys-${Date.now()}-${this.nextMsgSeq++}`,
      channelId,
      kind: "system",
      senderId: "system",
      senderName: "System",
      body,
      sentAtIso: new Date().toISOString(),
      status: "sent",
    };
    this.upsertMessage(channelId, entry);
  }

  private upsertMessage(channelId: string, entry: ChatMessageEntry): void {
    const existing = this.state.messagesByChannel[channelId] ?? [];
    const nextList = dedupeAndMergeMessages(existing, [entry], 250);
    this.patch({
      messagesByChannel: {
        ...this.state.messagesByChannel,
        [channelId]: nextList,
      },
    });
  }

  private updateMessageStatus(
    channelId: string,
    msgId: string,
    status: ChatMessageEntry["status"],
    errorMessage?: string,
  ): void {
    const existing = this.state.messagesByChannel[channelId];
    if (!existing) return;
    const nextList = existing.map((m) =>
      m.id === msgId ? { ...m, status, errorMessage } : m,
    );
    this.patch({
      messagesByChannel: {
        ...this.state.messagesByChannel,
        [channelId]: nextList,
      },
    });
  }

  private clearPendingChatTimer(msgId: string): void {
    const timer = this.pendingChatTimers.get(msgId);
    if (timer) {
      clearTimeout(timer);
      this.pendingChatTimers.delete(msgId);
    }
  }

  private safeCreateObjectUrl(blob: Blob): string {
    try {
      return this.createObjectUrl(blob);
    } catch {
      return "";
    }
  }

  private safeRevokeObjectUrl(url: string): void {
    if (!url) return;
    try {
      this.revokeObjectUrl(url);
    } catch {
      // Ignore cleanup errors.
    }
  }

  private appendPendingAttachment(channelId: string, item: PendingAttachmentState): void {
    const existing = this.state.pendingAttachmentsByChannel[channelId] ?? [];
    this.patch({
      pendingAttachmentsByChannel: {
        ...this.state.pendingAttachmentsByChannel,
        [channelId]: [...existing, item],
      },
    });
  }

  private updatePendingAttachment(
    channelId: string,
    localId: string,
    partial: Partial<PendingAttachmentState>,
  ): PendingAttachmentState | null {
    const existing = this.state.pendingAttachmentsByChannel[channelId];
    if (!existing) return null;
    let updatedItem: PendingAttachmentState | null = null;
    const nextList = existing.map((item) => {
      if (item.localId !== localId) return item;
      updatedItem = { ...item, ...partial };
      return updatedItem;
    });
    if (!updatedItem) return null;
    this.patch({
      pendingAttachmentsByChannel: {
        ...this.state.pendingAttachmentsByChannel,
        [channelId]: nextList,
      },
    });
    return updatedItem;
  }

  private clearUploadedPendingAttachments(channelId: string, sentIds: readonly string[]): void {
    const existing = this.state.pendingAttachmentsByChannel[channelId];
    if (!existing) return;
    const sentSet = new Set(sentIds);
    const keep: PendingAttachmentState[] = [];
    for (const item of existing) {
      if (item.status === "uploaded" && item.attachment && sentSet.has(item.attachment.id)) {
        if (item.previewUrl) {
          this.safeRevokeObjectUrl(item.previewUrl);
        }
        this.pendingUploadBlobs.delete(item.localId);
        continue;
      }
      keep.push(item);
    }
    const nextMap = { ...this.state.pendingAttachmentsByChannel };
    if (keep.length > 0) {
      nextMap[channelId] = keep;
    } else {
      delete nextMap[channelId];
    }
    this.patch({ pendingAttachmentsByChannel: nextMap });
  }

  /**
   * Notifies the controller of composer text edits for throttled typing emission.
   */
  notifyComposerTypingChanged(
    text: string,
    isDirect: boolean,
    targetId: string | null,
  ): void {
    const trimmedTarget = targetId?.trim() ?? "";
    if (
      this.disposed ||
      !this.state.serverConnected ||
      !this.activeJoinToken ||
      !trimmedTarget
    ) {
      this.typingEmitter.stop("switch");
      return;
    }
    const selfId = this.effectiveLocalIdentity();
    if (isDirect && selfId && trimmedTarget === selfId) {
      this.typingEmitter.stop("switch");
      return;
    }
    this.typingEmitter.notifyChanged(text, {
      scope: isDirect ? "direct" : "channel",
      id: trimmedTarget,
    });
  }

  /**
   * Immediately stops outbound composer typing emission if active.
   */
  notifyComposerTypingStopped(reason: TypingStopReason = "empty"): void {
    this.typingEmitter.stop(reason);
  }

  private dispatchComposerTyping(target: TypingTarget, isTyping: boolean): void {
    const api = this.api;
    const token = this.activeJoinToken;
    const selfId = this.effectiveLocalIdentity();
    if (this.disposed || !api || !token || !this.state.serverConnected) {
      return;
    }
    if (target.scope === "direct") {
      if (selfId && target.id === selfId) return;
      // Best-effort; swallow offline/429 and never log DM typing failures or peer identity.
      void api.setDirectTyping(target.id, isTyping, token, selfId || undefined).catch(() => {});
      return;
    }
    // Best-effort; swallow offline/429 without breaking chat UX.
    void api.setChannelTyping(target.id, isTyping, token).catch(() => {});
  }

  private scheduleNextTypingExpiry(): void {
    if (this.typingExpiryTimer !== null) {
      clearTimeout(this.typingExpiryTimer);
      this.typingExpiryTimer = null;
    }
    if (this.disposed) return;
    const nextMs = nextTypingExpiryMs(
      this.state.typingByChannel ?? {},
      this.state.typingByDirectPeer ?? {},
    );
    if (nextMs === null) return;
    const delayMs = Math.max(0, nextMs - Date.now());
    this.typingExpiryTimer = setTimeout(() => {
      this.typingExpiryTimer = null;
      if (this.disposed) return;
      const pruned = pruneExpiredTyping(
        this.state.typingByChannel ?? {},
        this.state.typingByDirectPeer ?? {},
        Date.now(),
      );
      if (pruned.changed) {
        this.patch({
          typingByChannel: pruned.typingByChannel,
          typingByDirectPeer: pruned.typingByDirectPeer,
          typingParticipantsByChannel: buildLegacyTypingNamesByChannel(pruned.typingByChannel),
        });
      }
      this.scheduleNextTypingExpiry();
    }, delayMs);
  }

  private clearAllTyping(emitStop: boolean): void {
    if (this.typingExpiryTimer !== null) {
      clearTimeout(this.typingExpiryTimer);
      this.typingExpiryTimer = null;
    }
    if (emitStop) {
      this.typingEmitter.stop("disconnect");
    } else {
      this.typingEmitter.dispose();
    }
    this.patch({
      typingByChannel: {},
      typingByDirectPeer: {},
      typingParticipantsByChannel: {},
    });
  }

  private clearReadReceiptAndSyncState(clearMessages: boolean): void {
    for (const timer of this.channelReadDebounceTimers.values()) {
      clearTimeout(timer);
    }
    this.channelReadDebounceTimers.clear();
    for (const timer of this.directReadDebounceTimers.values()) {
      clearTimeout(timer);
    }
    this.directReadDebounceTimers.clear();
    this.lastReportedChannelCursorByChannel.clear();
    this.lastReportedDirectCursorByPeer.clear();
    if (clearMessages) {
      this.clearUserAvatarCache();
    }

    this.directConversationsMutationGeneration += 1;
    const partial: Partial<WebAppViewState> = {
      readCursorsByChannel: {},
      directReadCursorsByPeer: {},
      directPeerReceiptsByPeer: {},
      unreadCountByPeer: {},
      directMessagesByPeer: {},
      directConversations: [],
      activeDirectPeer: null,
      activeDirectPeerDisplayName: null,
    };
    if (clearMessages) {
      partial.unreadCountByChannel = {};
      partial.mentionUnreadCountByChannel = {};
      partial.messagesByChannel = {};
    }
    this.patch(partial);
  }

  private clearAttachmentSessionState(clearMetadata: boolean): void {
    this.setActiveJoinToken(null);
    this.attachmentEpoch += 1;
    if (clearMetadata) {
      this.originalDownloadQueue.clearForServerSwitch();
    } else {
      this.originalDownloadQueue.clearForChannelSwitch();
    }
    this.inflightAttachmentLoads.clear();
    this.liveVideoConsumerCounts.clear();
    this.prefetchedDimensionsById.clear();
    this.attachmentCache.clearAll();
    if (clearMetadata) {
      this.clearUserAvatarCache();
    }
    for (const list of Object.values(this.state.pendingAttachmentsByChannel)) {
      for (const item of list) {
        this.canceledPendingIds.add(item.localId);
        if (item.previewUrl) {
          this.safeRevokeObjectUrl(item.previewUrl);
        }
      }
    }
    this.pendingUploadBlobs.clear();
    const partial: Partial<WebAppViewState> = {
      pendingAttachmentsByChannel: {},
      originalDownloadStatesById: {},
      attachmentCacheEpoch: this.attachmentEpoch,
    };
    if (clearMetadata) {
      partial.attachmentsById = {};
    }
    this.patch(partial);
  }

  private syncMcpChannels(channels: readonly Channel[]): void {
    try {
      this.mcpBridge.handleRequest({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: {
          name: "client_sync_channels",
          arguments: { channels },
        },
      });
    } catch {
      // Non-fatal debug bridge sync error.
    }
  }

  private syncMcpSelection(channelId: string): void {
    try {
      this.mcpBridge.handleRequest({
        jsonrpc: "2.0",
        id: 1,
        method: "tools/call",
        params: {
          name: "client_select_channel",
          arguments: { channel_id: channelId },
        },
      });
    } catch {
      // Non-fatal debug bridge sync error.
    }
  }

  private setChannelSwitchState(channelSwitch: ChannelSwitchState): void {
    if (areChannelSwitchStatesEqual(this.state.channelSwitch, channelSwitch)) {
      return;
    }
    // Keep controller.getState().channelSwitch fresh without notifying top-level
    // App / ChannelTreePane / ChatPane subscribers on progress ticks or switch phases.
    this.state = { ...this.state, channelSwitch };
    for (const listener of this.channelSwitchListeners) {
      listener(channelSwitch);
    }
  }

  /** Raises progress for the active switch; never lowers it or touches a newer switch. */
  private advanceChannelSwitchProgress(generation: number, progress: number): void {
    const current = this.state.channelSwitch;
    if (
      this.disposed ||
      generation !== this.channelSwitchGen ||
      current.generation !== generation ||
      (current.phase !== "requesting_token" && current.phase !== "connecting_media") ||
      progress <= current.progress
    ) {
      return;
    }
    this.setChannelSwitchState({ ...current, progress });
  }

  private startChannelSwitchProgressSteps(generation: number): void {
    this.stopChannelSwitchProgressSteps();
    let step = 0;
    this.channelSwitchProgressTimer = setInterval(() => {
      const next = CHANNEL_SWITCH_PROGRESS.connectingSteps[step];
      step += 1;
      if (next === undefined || generation !== this.channelSwitchGen || this.disposed) {
        this.stopChannelSwitchProgressSteps();
        return;
      }
      this.advanceChannelSwitchProgress(generation, next);
    }, CHANNEL_SWITCH_PROGRESS.connectingStepIntervalMs);
  }

  private stopChannelSwitchProgressSteps(): void {
    if (this.channelSwitchProgressTimer !== null) {
      clearInterval(this.channelSwitchProgressTimer);
      this.channelSwitchProgressTimer = null;
    }
  }

  private clearPostJoinRefreshTimer(): void {
    if (this.postJoinRefreshTimer !== null) {
      clearTimeout(this.postJoinRefreshTimer);
      this.postJoinRefreshTimer = null;
    }
  }

  private schedulePostJoinRefreshes(
    generation: number,
    joinedChannelId: string,
    scopeGen: number,
  ): void {
    this.clearPostJoinRefreshTimer();
    this.postJoinRefreshTimer = setTimeout(() => {
      this.postJoinRefreshTimer = null;
      if (
        this.disposed ||
        generation !== this.channelSwitchGen ||
        scopeGen !== this.sessionScopeGeneration ||
        !this.api ||
        !this.state.serverConnected ||
        this.state.joinedChannelId !== joinedChannelId
      ) {
        return;
      }
      void this.refreshChannelLive(joinedChannelId);
      void this.refreshChannelReadCursors(joinedChannelId);
      void this.refreshDirectConversations();
      const selectedChannelId = this.state.selectedChannelId;
      if (selectedChannelId && selectedChannelId !== joinedChannelId) {
        void this.refreshChannelReadCursors(selectedChannelId);
      }
      this.reportLatestReadForChannel(joinedChannelId);
      if (selectedChannelId && selectedChannelId !== joinedChannelId) {
        this.reportLatestReadForChannel(selectedChannelId);
      }
    }, POST_JOIN_REFRESH_DEFER_MS);
  }

  private clearChannelSwitchResetTimer(): void {
    this.stopChannelSwitchProgressSteps();
    if (this.channelSwitchResetTimer !== null) {
      clearTimeout(this.channelSwitchResetTimer);
      this.channelSwitchResetTimer = null;
    }
  }

  private scheduleChannelSwitchIdleReset(generation: number): void {
    this.clearChannelSwitchResetTimer();
    this.channelSwitchResetTimer = setTimeout(() => {
      this.channelSwitchResetTimer = null;
      if (this.disposed || generation !== this.channelSwitchGen) return;
      if (this.state.channelSwitch.phase === "ready") {
        this.setChannelSwitchState({
          ...INITIAL_CHANNEL_SWITCH_STATE,
          generation,
        });
      }
    }, CHANNEL_SWITCH_IDLE_RESET_MS);
  }

  private raceWithAbort<T>(promise: Promise<T>, signal: AbortSignal): Promise<T> {
    if (signal.aborted) {
      return Promise.reject(new Error("Channel switch cancelled"));
    }
    return new Promise<T>((resolve, reject) => {
      const onAbort = () => {
        reject(new Error("Channel switch cancelled"));
      };
      signal.addEventListener("abort", onAbort, { once: true });
      promise.then(
        (value) => {
          signal.removeEventListener("abort", onAbort);
          resolve(value);
        },
        (err) => {
          signal.removeEventListener("abort", onAbort);
          reject(err);
        },
      );
    });
  }

  private patch(partial: Partial<WebAppViewState>): void {
    const keys = Object.keys(partial) as Array<keyof WebAppViewState>;
    if (keys.length === 0) return;

    const prevState = this.state;
    const hasChannelSwitch = "channelSwitch" in partial && partial.channelSwitch !== undefined;
    const channelSwitchChanged =
      hasChannelSwitch &&
      !areChannelSwitchStatesEqual(prevState.channelSwitch, partial.channelSwitch!);

    const hasServerRtt = "serverRttMs" in partial;
    const serverRttChanged =
      hasServerRtt && !Object.is(prevState.serverRttMs, partial.serverRttMs);

    const speakingTouched =
      "activeSpeakerIds" in partial ||
      "isLocalSpeaking" in partial ||
      "localGateOpen" in partial;
    const nextSpeaking: SpeakingStateSnapshot = speakingTouched
      ? {
          activeSpeakerIds: partial.activeSpeakerIds ?? prevState.activeSpeakerIds,
          isLocalSpeaking: partial.isLocalSpeaking ?? prevState.isLocalSpeaking,
          localGateOpen: partial.localGateOpen ?? prevState.localGateOpen,
        }
      : this.lastEmittedSpeakingState;
    const speakingChanged =
      speakingTouched &&
      !areSpeakingStatesEqual(this.lastEmittedSpeakingState, nextSpeaking);

    let hasTopLevelChange = false;
    for (const key of keys) {
      if (
        key === "activeSpeakerIds" ||
        key === "isLocalSpeaking" ||
        key === "localGateOpen" ||
        key === "channelSwitch"
      ) {
        continue;
      }
      if (!Object.is(prevState[key], partial[key])) {
        hasTopLevelChange = true;
        break;
      }
    }

    if (!hasTopLevelChange && !channelSwitchChanged && !serverRttChanged && !speakingChanged) {
      return;
    }

    const nextState: WebAppViewState = { ...prevState, ...partial };
    if (hasChannelSwitch && !channelSwitchChanged) {
      nextState.channelSwitch = prevState.channelSwitch;
    }
    this.state = nextState;

    if (speakingChanged) {
      this.lastEmittedSpeakingState = nextSpeaking;
      for (const listener of this.speakingListeners) {
        listener(nextSpeaking);
      }
    }

    if (serverRttChanged) {
      for (const listener of this.serverRttListeners) {
        listener(nextState.serverRttMs);
      }
    }

    if (channelSwitchChanged) {
      for (const listener of this.channelSwitchListeners) {
        listener(nextState.channelSwitch);
      }
    }

    if (hasTopLevelChange) {
      for (const listener of this.listeners) {
        listener(this.state);
      }
    }
  }
}
