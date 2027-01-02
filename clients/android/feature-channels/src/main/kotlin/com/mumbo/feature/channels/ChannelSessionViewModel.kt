package com.mumbo.feature.channels

import android.content.Intent
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.mumbo.core.network.AccountAuthErrorMapper
import com.mumbo.core.network.AccountAuthMode
import com.mumbo.core.network.AccountAuthValidation
import com.mumbo.core.network.AdminMoveRequest
import com.mumbo.core.network.AppUpdateDefaults
import com.mumbo.core.network.AppUpdateException
import com.mumbo.core.network.AppUpdateManifestValidator
import com.mumbo.core.network.AppUpdateService
import com.mumbo.core.network.AttachmentCache
import com.mumbo.core.network.AttachmentDownloadResult
import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.AudioMixPreferences
import com.mumbo.core.network.AudioMixPreferencesUpdate
import com.mumbo.core.network.AudioMixReason
import com.mumbo.core.network.AuthRefreshRequest
import com.mumbo.core.network.AuthSessionRequest
import com.mumbo.core.network.BookmarkAuthMode
import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateMessageRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.CreateWhipIngressRequest
import com.mumbo.core.network.DirectConversation
import com.mumbo.core.network.DirectReadCursor
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.network.InMemorySessionCredentialStore
import com.mumbo.core.network.JoinTokenResponse
import com.mumbo.core.network.JoinTokenResult
import com.mumbo.core.network.LiveStream
import com.mumbo.core.network.LiveStreamPreset
import com.mumbo.core.network.LiveStreamTokenRequest
import com.mumbo.core.network.LiveStreamTokenRole
import com.mumbo.core.network.MediaNodeSummary
import com.mumbo.core.network.MessageDto
import com.mumbo.core.network.MoveChannelParticipantRequest
import com.mumbo.core.network.MumboApiClient
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.OriginalDownloadState
import com.mumbo.core.network.PeerReadReceipt
import com.mumbo.core.network.PresenceParticipant
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ReadCursorDto
import com.mumbo.core.network.ReadCursorUpdatedPayload
import com.mumbo.core.network.RefreshTokenRequest
import com.mumbo.core.network.SavedIdentitySummary
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.ServerInfo
import com.mumbo.core.network.SessionCredentialStore
import com.mumbo.core.network.SessionCredentialStoreUnavailableException
import com.mumbo.core.network.SetReadCursorRequest
import com.mumbo.core.network.StoredAuthSession
import com.mumbo.core.network.TypingUpdatedPayload
import com.mumbo.core.network.UpdateChannel
import com.mumbo.core.network.UpdateChannelRequest
import com.mumbo.core.network.UpdateCheckResult
import com.mumbo.core.network.UpdateMessageRequest
import com.mumbo.core.network.UserProfile
import com.mumbo.core.network.canonicalAuthServerUrl
import com.mumbo.core.network.isValidAttachmentId
import com.mumbo.core.network.parseIsoUtcMillis
import com.mumbo.core.network.preferredDisplayLabel
import com.mumbo.core.network.redactSensitiveMediaText
import com.mumbo.feature.channels.camera.CameraTempFilePolicy
import com.mumbo.feature.channels.camera.MobileCameraCopy
import com.mumbo.feature.channels.camera.MobileCameraTokens
import com.mumbo.feature.channels.ui.UpdateInstallPhase
import com.mumbo.feature.channels.ui.UpdateSheetPolicy
import com.mumbo.feature.channels.ui.UpdateUiState
import com.mumbo.core.voice.AudioMixSubscriptionRouter
import com.mumbo.core.voice.ChannelSwitchPhase
import com.mumbo.core.voice.ChannelSwitchProgress
import com.mumbo.core.voice.ChannelSwitchStatus
import com.mumbo.core.voice.DownlinkAudioRouting
import com.mumbo.core.voice.DownlinkAudioStatus
import com.mumbo.core.voice.E2EEConfig
import com.mumbo.core.voice.JoinTimingDiagnostics
import com.mumbo.core.voice.ParticipantLocalAudioPref
import com.mumbo.core.voice.ScreenSharePreset
import com.mumbo.core.voice.SplitStreamRoomState
import com.mumbo.core.voice.SplitStreamRoutingDecision
import com.mumbo.core.voice.SplitStreamStatus
import com.mumbo.core.voice.StreamAudioOverride
import com.mumbo.core.voice.TalkingState
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceForegroundService
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.core.voice.VoiceSessionSnapshot
import com.mumbo.core.voice.VoiceTransport
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.async
import kotlinx.coroutines.coroutineScope
import kotlinx.coroutines.currentCoroutineContext
import kotlinx.coroutines.delay
import kotlinx.coroutines.joinAll
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

class ChannelSessionViewModel(
    private val voiceTransport: VoiceTransport,
    private val apiClientFactory: (ServerBookmark) -> MumboControlPlaneClient = { bookmark ->
        MumboApiClient(
            baseUrl = bookmark.baseUrl,
            client = MumboApiClient.sharedHttpClient(),
        )
    },
    initialBookmarks: List<ServerBookmark> = listOf(ServerBookmark.LOCAL_DEV_DEFAULT),
    private val attachmentCache: AttachmentCache = AttachmentCache(),
    private val imageCompressor: suspend (
        rawBytes: ByteArray,
        displayName: String,
        mimeType: String?,
    ) -> CompressedImageResult = { rawBytes, displayName, mimeType ->
        AndroidImageCompressor.compress(
            rawBytes = rawBytes,
            filename = displayName,
            mimeTypeHint = mimeType,
        )
    },
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val typingClockMs: () -> Long = { System.currentTimeMillis() },
    private val appUpdateService: AppUpdateService? = null,
    currentVersionName: String = "0.1.0",
    currentVersionCode: Long = 1L,
    private val preferredAbi: String = "arm64-v8a",
    private val updatesCacheDir: File? = null,
    private val statusNanoClock: () -> Long = { System.nanoTime() },
    private val statusWallClockMs: () -> Long = { System.currentTimeMillis() },
    private val serverRttRefreshIntervalMs: Long = SERVER_RTT_REFRESH_INTERVAL_MS,
    private val serverStatusRefreshIntervalMs: Long = SERVER_STATUS_REFRESH_INTERVAL_MS,
    private val sessionCredentialStore: SessionCredentialStore = InMemorySessionCredentialStore(),
    private val authWallClockMs: () -> Long = { System.currentTimeMillis() },
    private val updateAutoCheckIntervalMs: Long = AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS,
    private val updateClockMs: () -> Long = { System.currentTimeMillis() },
    private val audioMixPreferencesStore: AudioMixPreferencesStore = InMemoryAudioMixPreferencesStore(),
    audioMixVolumeDebounceMs: Long = AudioMixCoordinator.DEFAULT_VOLUME_DEBOUNCE_MS,
    audioMixSpeakerAckTimeoutMs: Long = AudioMixCoordinator.DEFAULT_SPEAKER_ACK_TIMEOUT_MS,
    audioMixModeSwitchTimeoutMs: Long = AudioMixCoordinator.DEFAULT_MODE_SWITCH_TIMEOUT_MS,
    audioMixTrackMissingGraceMs: Long = AudioMixCoordinator.DEFAULT_MIX_TRACK_MISSING_GRACE_MS,
    audioMixAckPollIntervalMs: Long = AudioMixCoordinator.DEFAULT_ACK_POLL_INTERVAL_MS,
) : ViewModel() {

    private sealed interface AuthRestoreOutcome {
        data object None : AuthRestoreOutcome
        data object Locked : AuthRestoreOutcome
        data class Restored(
            val session: StoredAuthSession,
            val saveWarning: String? = null,
            val didMutateStoredSession: Boolean = false,
        ) : AuthRestoreOutcome
        data class NeedsReauth(
            val message: String,
            val requiresPasswordPrompt: Boolean = false,
            val didMutateStoredSession: Boolean = false,
        ) : AuthRestoreOutcome
    }

    private data class PreviousAuthContext(
        val bookmark: ServerBookmark?,
        val serverInfo: ServerInfo?,
        val channels: List<Channel>,
        val presenceParticipants: List<PresenceParticipant>,
        val selectedChannelId: String?,
        val activeAuthSession: StoredAuthSession?,
        val activeAuthAccount: ResolvedAccountSummary?,
        val isAuthSessionLocked: Boolean,
        val apiClient: MumboControlPlaneClient?,
        val serverKey: String?,
    )

    private data class SpeculativeTokenEntry(
        val serverScopeGeneration: Long,
        val channelId: String,
        val identity: String,
        val preferredAudioMixMode: DownlinkAudioMode,
        val result: JoinTokenResult,
        val fetchedAtNanoTime: Long,
    )

    private data class PendingUploadSource(
        val rawBytes: ByteArray,
        val displayName: String,
        val mimeType: String?,
        val liveVideoTempFile: File? = null,
        val isLivePhoto: Boolean = false,
        val captureDir: File? = null,
    )

    private data class SessionScope(
        val generation: Long,
        val serverKey: String,
        val identity: String,
        val joinToken: String?,
    )

    private val _uiState = MutableStateFlow(
        ChannelSessionUiState(
            bookmarks = initialBookmarks,
            audioSettings = AudioSettingsState(
                downlinkAudioMode = audioMixPreferencesStore.loadPreferredDownlinkMode(),
            ),
            updateState = UpdateUiState(
                currentVersion = currentVersionName,
                currentVersionCode = currentVersionCode,
            ),
        ),
    )
    val uiState: StateFlow<ChannelSessionUiState> = _uiState.asStateFlow()

    /** High-frequency local microphone monitor telemetry isolated from [uiState]. */
    private val _localInputMonitor = MutableStateFlow(LocalInputMonitorState())
    val localInputMonitor: StateFlow<LocalInputMonitorState> = _localInputMonitor.asStateFlow()

    /** Distinct-until-changed active speaker ID set isolated from [uiState]. */
    private val _speakingState = MutableStateFlow(SpeakingState())
    val speakingState: StateFlow<SpeakingState> = _speakingState.asStateFlow()

    /** Isolated channel-switch transition progress state so progress ticks never emit on [uiState]. */
    private val _channelSwitchState = MutableStateFlow(ChannelSwitchUiState())
    val channelSwitchState: StateFlow<ChannelSwitchUiState> = _channelSwitchState.asStateFlow()

    /**
     * Live `1 s` control-plane HTTP `/healthz` RTT (ms) isolated from [uiState] so `1 Hz`
     * ticks only recompose the leaf `ServerRttBadge` inside `NeoChannelTopBar`.
     */
    private val _inChannelServerRttMs = MutableStateFlow<Long?>(null)
    val inChannelServerRttMs: StateFlow<Long?> = _inChannelServerRttMs.asStateFlow()

    /** Per-attachment eager `.original` download states driven by [attachmentCache]. */
    val originalDownloadStates: StateFlow<Map<String, OriginalDownloadState>> =
        attachmentCache.originalStatesFlow

    private var apiClient: MumboControlPlaneClient? = null
    // Strictly private in-memory bearer tokens; never expose in UI state, logs, or cache keys.
    private var activeJoinToken: String? = null
    private var activeJoinTokenIdentity: String? = null
    private var activeAuthSession: StoredAuthSession? = null
    @Volatile
    private var authSessionGeneration: Long = 0L
    @Volatile
    private var connectGeneration: Long = 0L
    private var inFlightConnectCanonicalUrl: String? = null
    private var adminBearerToken: String? = null
    @Volatile
    private var sessionScopeGeneration: Long = 0L
    private var eventSequenceApplied: Long = 0L
    private var directConversationsMutationGeneration: Long = 0L
    private val channelReadCursorJobs = mutableMapOf<String, Job>()
    private val directReadCursorJobs = mutableMapOf<String, Job>()
    private val lastReportedChannelCursorByChannel = mutableMapOf<String, Pair<String, Long?>>()
    private val lastReportedDirectCursorByPeer = mutableMapOf<String, Pair<String, Long?>>()
    private val typingTracker = TypingIndicatorTracker(nowMs = typingClockMs)
    private var typingExpiryJob: Job? = null
    private val typingComposerEmitter: TypingComposerEmitter by lazy {
        TypingComposerEmitter(
            scope = viewModelScope,
            nowMs = typingClockMs,
            sendTyping = { target, isTyping -> sendComposerTyping(target, isTyping) },
        )
    }
    private val pendingUploadSources = mutableMapOf<String, PendingUploadSource>()
    private val attachmentUploadJobs = mutableMapOf<String, Job>()
    private var sseJob: Job? = null
    private var pollingJob: Job? = null
    private var channelSwitchGen: Long = 0L
    private var channelSwitchJob: Job? = null
    private var postJoinRefreshJob: Job? = null
    private var sfuPrewarmJob: Job? = null
    private var speculativeTokenEntry: SpeculativeTokenEntry? = null
    private var lastServerConnectMs: Double? = null
    private var lastSeenMicPublishError: String? = null
    private var lastNormalizedTransportSnapshot: VoiceSessionSnapshot? = null
    private var whipRequestGen: Long = 0L
    private var activeVoiceNodeUrl: String? = null
    private var activeLiveTokenRole: LiveStreamTokenRole? = null
    private var splitStreamGen: Long = 0L
    private var splitStreamJob: Job? = null
    private val pendingSplitVideoTrackSids: MutableSet<String> = linkedSetOf()
    private var lastEventId: String? = null
    private var muteBeforePtt: Boolean = false
    private var updateCheckJob: Job? = null
    private var updatePeriodicJob: Job? = null
    private var updateDownloadJob: Job? = null
    // Pre-connect server status & RTT probe coordinator state (isolated from voice/auth state).
    private val serverStatusGenerationByUrl = mutableMapOf<String, Long>()
    private val serverStatusInFlightJobs = mutableMapOf<String, Job>()
    private val serverRttGenerationByUrl = mutableMapOf<String, Long>()
    private val serverRttInFlightJobs = mutableMapOf<String, Job>()
    private val serverStatusBackoffUntilMs = mutableMapOf<String, Long>()
    private val serverStatusLastRecoveryRefreshMs = mutableMapOf<String, Long>()
    private val serverStatusPendingRecoveryUrls = mutableSetOf<String>()
    private var serverStatusPeriodicJob: Job? = null
    private var serverRttPeriodicJob: Job? = null
    private var quickConnectDebounceJob: Job? = null
    private var lastQuickConnectNormalizedUrl: String? = null
    private var isServerHubForeground: Boolean = false
    private var serverHubSessionGeneration: Long = 0L

    // In-channel control-plane `1 s` `/healthz` RTT polling state.
    private var isAppForeground: Boolean = false
    private var inChannelRttJob: Job? = null
    private var inChannelRttPollGeneration: Long = 0L

    // Proactive join token refresh & ADR-0009 downlink audio-mix coordinator.
    private var joinTokenRefreshJob: Job? = null
    private var hasPendingPreJoinE2EEConfig: Boolean = false
    internal val audioMixCoordinator: AudioMixCoordinator = AudioMixCoordinator(
        scope = viewModelScope,
        transportDriver = object : AudioMixTransportDriver {
            override fun applyDownlinkAudioRouting(routing: DownlinkAudioRouting) {
                voiceTransport.applyDownlinkAudioRouting(routing)
            }

            override fun prepareLocalFoldUnsubscribe(identity: String, onComplete: () -> Unit) {
                voiceTransport.prepareLocalFoldUnsubscribe(identity, onComplete)
            }
        },
        volumeDebounceMs = audioMixVolumeDebounceMs,
        speakerAckTimeoutMs = audioMixSpeakerAckTimeoutMs,
        modeSwitchTimeoutMs = audioMixModeSwitchTimeoutMs,
        mixTrackMissingGraceMs = audioMixTrackMissingGraceMs,
        ackPollIntervalMs = audioMixAckPollIntervalMs,
    )

    init {
        audioMixCoordinator.onStatusChange = { status ->
            syncDownlinkAudioStatusToUiState(status)
        }
        voiceTransport.setDownlinkAudioEventListener { event ->
            audioMixCoordinator.handleTransportEvent(event)
        }
        hydrateSavedIdentities()
        viewModelScope.launch {
            voiceTransport.state.collect { snapshot ->
                val normalizedSnapshot = normalizeSnapshotForUiState(snapshot)
                val previousNormalized = lastNormalizedTransportSnapshot
                val incomingMicError = snapshot.micPublishError

                // Fast path: high-frequency monitor ticks, speaking-state pulses, and transport
                // switch progress updates never touch `_uiState` so root screens and LazyColumns stay idle.
                if (previousNormalized != null &&
                    normalizedSnapshot == previousNormalized &&
                    incomingMicError == lastSeenMicPublishError
                ) {
                    updateLocalInputMonitor(snapshot.localInputMonitorLevel, snapshot.localInputMonitorDbfs)
                    updateSpeakingState(snapshot.participants, _uiState.value.effectiveLocalIdentity)
                    mergeTransportSwitchTimingIfReady(snapshot)
                    return@collect
                }
                lastNormalizedTransportSnapshot = normalizedSnapshot

                var disconnectedFromActive = false
                var previousSubscribed = emptySet<String>()
                var newMicPublishError: String? = null
                val activeSwitchStatus = _channelSwitchState.value.status
                _uiState.update { current ->
                    val suppressDisconnect = activeSwitchStatus.isActive || activeSwitchStatus.isFailed
                    disconnectedFromActive = !suppressDisconnect && when (normalizedSnapshot.connectionState) {
                        is VoiceConnectionState.Disconnected,
                        is VoiceConnectionState.Failed,
                        -> current.connectionState is VoiceConnectionState.Connected

                        else -> false
                    }
                    if (disconnectedFromActive) {
                        previousSubscribed = current.subscribedStreamIds
                        current.ephemeralWhipSession?.wipe()
                    }
                    val nextActiveChannelId = if (disconnectedFromActive) {
                        null
                    } else {
                        current.activeChannelId
                    }
                    val transportSplit = normalizedSnapshot.splitStreamState
                    val matchesCurrentLiveRoom = transportSplit.liveRoomName == null ||
                        current.activeLiveRoomName == null ||
                        transportSplit.liveRoomName == current.activeLiveRoomName
                    val nextSplitError = when {
                        disconnectedFromActive -> null
                        transportSplit.status == SplitStreamStatus.CONNECTED && matchesCurrentLiveRoom -> null
                        transportSplit.status == SplitStreamStatus.FAILED && matchesCurrentLiveRoom -> {
                            val rawMsg = transportSplit.errorMessage?.trim().orEmpty()
                            redactToken(rawMsg.ifEmpty { "Live-Stream node disconnected." })
                        }
                        else -> current.splitStreamError
                    }
                    val nextSplitState = when {
                        disconnectedFromActive -> SplitStreamRoomState.DISCONNECTED
                        !matchesCurrentLiveRoom && current.splitStreamError != null -> current.splitStreamState
                        current.splitStreamError == null ||
                            transportSplit.status == SplitStreamStatus.CONNECTED ||
                            transportSplit.status == SplitStreamStatus.FAILED -> transportSplit
                        else -> current.splitStreamState
                    }
                    current.copy(
                        connectionState = normalizedSnapshot.connectionState,
                        mediaQoS = normalizedSnapshot.mediaQoS,
                        isMuted = normalizedSnapshot.isMuted,
                        isDeafened = normalizedSnapshot.isDeafened,
                        isScreenSharing = normalizedSnapshot.isScreenSharing,
                        isRecording = normalizedSnapshot.isRecording,
                        e2eeEnabled = normalizedSnapshot.e2eeEnabled,
                        availableAudioDevices = normalizedSnapshot.availableAudioDevices,
                        selectedAudioDeviceId = normalizedSnapshot.selectedAudioDeviceId,
                        voiceParticipants = normalizedSnapshot.participants.filterNot { p ->
                            AudioMixSubscriptionRouter.isMixerServiceParticipant(
                                identity = p.id,
                                mixerIdentity = current.downlinkAudioStatus.mixerIdentity,
                            )
                        },
                        liveVideoTracks = normalizedSnapshot.liveVideoTracks,
                        videoQoSByTrackSid = normalizedSnapshot.videoQoSByTrackSid,
                        screenSharePreset = normalizedSnapshot.screenSharePreset,
                        splitStreamState = nextSplitState,
                        splitStreamError = nextSplitError,
                        activeVoiceNodeId = if (disconnectedFromActive) null else current.activeVoiceNodeId,
                        activeVoiceNodeRegion = if (disconnectedFromActive) null else current.activeVoiceNodeRegion,
                        activeStreamNodeId = if (disconnectedFromActive) null else current.activeStreamNodeId,
                        activeStreamNodeRegion = if (disconnectedFromActive) null else current.activeStreamNodeRegion,
                        activeLiveRoomName = if (disconnectedFromActive) null else current.activeLiveRoomName,
                        isStreamRoomSplit = if (disconnectedFromActive) false else current.isStreamRoomSplit,
                        activeChannelId = nextActiveChannelId,
                        isActiveChannelE2EE = if (disconnectedFromActive) false else current.isActiveChannelE2EE,
                        pendingAttachments = if (disconnectedFromActive) {
                            emptyList()
                        } else {
                            current.pendingAttachments
                        },
                        watchedStreamId = if (disconnectedFromActive) null else current.watchedStreamId,
                        subscribedStreamIds = if (disconnectedFromActive) emptySet() else current.subscribedStreamIds,
                        streamAudioOverrides = if (disconnectedFromActive) emptyMap() else current.streamAudioOverrides,
                        showGoLiveSheet = if (disconnectedFromActive) false else current.showGoLiveSheet,
                        isCreatingWhip = if (disconnectedFromActive) false else current.isCreatingWhip,
                        isStoppingWhip = if (disconnectedFromActive) false else current.isStoppingWhip,
                        goLiveError = if (disconnectedFromActive) null else current.goLiveError,
                        ephemeralWhipSession = if (disconnectedFromActive) null else current.ephemeralWhipSession,
                        directUnreadCountsByPeer = if (disconnectedFromActive) emptyMap() else current.directUnreadCountsByPeer,
                        directSelfCursorsByPeer = if (disconnectedFromActive) emptyMap() else current.directSelfCursorsByPeer,
                        directPeerReceiptsByPeer = if (disconnectedFromActive) emptyMap() else current.directPeerReceiptsByPeer,
                        directConversations = if (disconnectedFromActive) emptyList() else current.directConversations,
                        directMessagesByPeer = if (disconnectedFromActive) emptyMap() else current.directMessagesByPeer,
                        activeDirectPeer = if (disconnectedFromActive) null else current.activeDirectPeer,
                        activeDirectPeerDisplayName = if (disconnectedFromActive) null else current.activeDirectPeerDisplayName,
                        mentionUnreadCountsByChannel = if (disconnectedFromActive) emptyMap() else current.mentionUnreadCountsByChannel,
                        typingByChannel = if (disconnectedFromActive) emptyMap() else current.typingByChannel,
                        typingByDirectPeer = if (disconnectedFromActive) emptyMap() else current.typingByDirectPeer,
                    )
                }
                if (disconnectedFromActive) {
                    _localInputMonitor.value = LocalInputMonitorState()
                    _speakingState.value = SpeakingState()
                } else {
                    updateLocalInputMonitor(snapshot.localInputMonitorLevel, snapshot.localInputMonitorDbfs)
                    updateSpeakingState(snapshot.participants, _uiState.value.effectiveLocalIdentity)
                    mergeTransportSwitchTimingIfReady(snapshot)
                }
                newMicPublishError = if (incomingMicError == null) {
                    lastSeenMicPublishError = null
                    null
                } else if (incomingMicError != lastSeenMicPublishError && !disconnectedFromActive) {
                    lastSeenMicPublishError = incomingMicError
                    incomingMicError
                } else {
                    null
                }
                if (disconnectedFromActive) {
                    whipRequestGen += 1L
                    activeVoiceNodeUrl = null
                    resetAudioMixSessionState(resetServerCapabilities = false)
                    clearSplitStreamSessionState()
                    viewModelScope.launch {
                        runCatching { voiceTransport.disconnectSplitStreamRoom() }
                    }
                    unsubscribeStreams(previousSubscribed)
                    cancelAllAttachmentUploads()
                    clearDirectReadState()
                    clearAllTypingState(emitStop = false)
                    clearSensitiveAttachmentState()
                    // Restart SSE without stale Bearer join token so DM receipts stop immediately.
                    apiClient?.let { startEventSync(it) }
                }
                newMicPublishError?.let { micErr ->
                    showFeedback(FeedbackType.Error, micErr)
                }
            }
        }
    }

    /**
     * Passively hydrates strictly secret-free saved identity badges for all known server URLs.
     * Zero auth prompts, zero auth network requests, and zero microphone/audio initialization.
     */
    fun hydrateSavedIdentities() {
        val state = _uiState.value
        val knownUrls = buildList {
            state.bookmarks.forEach { add(it.baseUrl) }
            state.recentBookmarks.forEach { add(it.baseUrl) }
            state.activeBookmark?.let { add(it.baseUrl) }
        }
        viewModelScope.launch(ioDispatcher) {
            val summaries = runCatching {
                sessionCredentialStore.loadSavedIdentitySummaries(knownUrls)
            }.getOrDefault(emptyMap())
            _uiState.update { current ->
                if (current.savedIdentitiesByUrl == summaries) {
                    current
                } else {
                    current.copy(savedIdentitiesByUrl = summaries)
                }
            }
        }
    }

    private fun hasOptedInBookmarkForServer(
        canonicalServerKey: String,
        excludingBookmarkId: String? = null,
        ownerUsername: String? = null,
    ): Boolean {
        val normalizedOwner = ownerUsername
            ?.let(AccountAuthValidation::normalizedUsername)
            ?.takeIf { it.isNotEmpty() }
        return _uiState.value.bookmarks.any { bm ->
            bm.id != excludingBookmarkId &&
                canonicalAuthServerUrl(bm.baseUrl) == canonicalServerKey &&
                bm.authMode == BookmarkAuthMode.ACCOUNT &&
                bm.rememberPassword &&
                (normalizedOwner == null || bm.normalizedSavedUsername == normalizedOwner)
        }
    }

    suspend fun cleanupOrphanedAccountPassword(canonicalServerKey: String) {
        val owner = withContext(ioDispatcher) {
            runCatching { sessionCredentialStore.loadSavedPasswordUsername(canonicalServerKey) }.getOrNull()
        }
        if (!hasOptedInBookmarkForServer(canonicalServerKey, ownerUsername = owner)) {
            withContext(ioDispatcher) {
                sessionCredentialStore.clearPassword(canonicalServerKey)
            }
        }
    }

    private fun updateBookmarkRememberFlagsOnSave(
        canonicalServerKey: String,
        normalizedUsername: String,
    ) {
        _uiState.update { current ->
            var changed = false
            val updatedBookmarks = current.bookmarks.map { bm ->
                if (canonicalAuthServerUrl(bm.baseUrl) != canonicalServerKey || bm.authMode != BookmarkAuthMode.ACCOUNT) {
                    bm
                } else if (bm.normalizedSavedUsername == normalizedUsername) {
                    if (bm.rememberPassword) bm else {
                        changed = true
                        bm.copy(rememberPassword = true)
                    }
                } else if (bm.rememberPassword) {
                    // Single encrypted password slot per canonical URL: clear other users' flags on overwrite.
                    changed = true
                    bm.copy(rememberPassword = false)
                } else {
                    bm
                }
            }
            if (changed) current.copy(bookmarks = updatedBookmarks) else current
        }
    }

    private fun clearMatchingBookmarkRememberFlags(
        canonicalServerKey: String,
        normalizedUsername: String? = null,
    ) {
        _uiState.update { current ->
            var changed = false
            val updatedBookmarks = current.bookmarks.map { bm ->
                if (canonicalAuthServerUrl(bm.baseUrl) != canonicalServerKey) {
                    bm
                } else if (normalizedUsername == null || bm.normalizedSavedUsername == normalizedUsername) {
                    if (!bm.rememberPassword) bm else {
                        changed = true
                        bm.copy(rememberPassword = false)
                    }
                } else {
                    bm
                }
            }
            if (changed) current.copy(bookmarks = updatedBookmarks) else current
        }
    }

    fun setBookmarkRememberPassword(bookmarkId: String, remember: Boolean) {
        val target = _uiState.value.bookmarks.firstOrNull { it.id == bookmarkId } ?: return
        if (target.authMode != BookmarkAuthMode.ACCOUNT) return
        val canonicalKey = canonicalAuthServerUrl(target.baseUrl)
        _uiState.update { current ->
            current.copy(
                bookmarks = current.bookmarks.map { bm ->
                    if (bm.id == bookmarkId) bm.copy(rememberPassword = remember) else bm
                },
            )
        }
        if (!remember && canonicalKey != null) {
            viewModelScope.launch {
                cleanupOrphanedAccountPassword(canonicalKey)
                hydrateSavedIdentities()
            }
        }
    }

    fun exportBookmarksJson(): String = ServerBookmark.exportBookmarksJson(_uiState.value.bookmarks)

    fun importBookmarksJson(
        rawJson: String,
        replaceExisting: Boolean = false,
    ): Result<List<ServerBookmark>> {
        val imported = try {
            ServerBookmark.importBookmarksJson(rawJson)
        } catch (err: Throwable) {
            return Result.failure(err)
        }
        val affectedUrls = linkedSetOf<String>()
        _uiState.update { current ->
            val nextBookmarks = if (replaceExisting) {
                current.bookmarks.forEach { bm ->
                    if (bm.effectiveRememberPassword) {
                        canonicalAuthServerUrl(bm.baseUrl)?.let(affectedUrls::add)
                    }
                }
                imported
            } else {
                val incomingById = imported.associateBy { it.id }
                current.bookmarks.forEach { existing ->
                    if (existing.id in incomingById && existing.effectiveRememberPassword) {
                        canonicalAuthServerUrl(existing.baseUrl)?.let(affectedUrls::add)
                    }
                }
                val merged = LinkedHashMap<String, ServerBookmark>()
                current.bookmarks.forEach { merged[it.id] = it }
                imported.forEach { merged[it.id] = it }
                merged.values.toList()
            }
            current.copy(bookmarks = nextBookmarks)
        }
        if (affectedUrls.isNotEmpty()) {
            viewModelScope.launch {
                affectedUrls.forEach { cleanupOrphanedAccountPassword(it) }
                hydrateSavedIdentities()
            }
        } else {
            hydrateSavedIdentities()
        }
        return Result.success(imported)
    }

    fun submitAccountPasswordPrompt(password: String, rememberPassword: Boolean) {
        val target = _uiState.value.pendingAccountPasswordPrompt ?: return
        _uiState.update {
            it.copy(
                pendingAccountPasswordPrompt = null,
                accountPasswordPromptError = null,
            )
        }
        if (password.isEmpty()) {
            _uiState.update {
                it.copy(
                    pendingAccountPasswordPrompt = target,
                    accountPasswordPromptError = "Please enter your account password to sign in.",
                )
            }
            return
        }
        connectToServer(
            bookmark = target,
            accountPassword = password,
            rememberPassword = rememberPassword,
        )
    }

    fun dismissAccountPasswordPrompt() {
        _uiState.update {
            it.copy(
                pendingAccountPasswordPrompt = null,
                accountPasswordPromptError = null,
            )
        }
    }

    fun addBookmark(
        name: String,
        baseUrl: String,
        identity: String,
        displayName: String,
        authMode: BookmarkAuthMode = BookmarkAuthMode.GUEST,
        savedUsername: String? = null,
        rememberPassword: Boolean = false,
        accountPassword: String? = null,
    ) {
        val cleanUrl = baseUrl.trim()
        val canonicalKey = canonicalAuthServerUrl(cleanUrl)
        if (cleanUrl.isEmpty() || canonicalKey == null) {
            showFeedback(FeedbackType.Error, "A valid server URL is required.")
            return
        }
        val normalizedUser = savedUsername
            ?.let(AccountAuthValidation::normalizedUsername)
            ?.takeIf { it.isNotEmpty() }
        val bookmark = if (authMode == BookmarkAuthMode.ACCOUNT) {
            if (normalizedUser == null) {
                showFeedback(FeedbackType.Error, "Username is required for an Account bookmark.")
                return
            }
            val cleanDisplay = displayName.trim()
                .takeIf { it.isNotEmpty() && !it.startsWith("usr_") }
                ?: normalizedUser
            ServerBookmark(
                id = UUID.randomUUID().toString(),
                name = name.trim().ifEmpty { cleanUrl },
                baseUrl = cleanUrl,
                identity = normalizedUser,
                displayName = cleanDisplay,
                authMode = BookmarkAuthMode.ACCOUNT,
                savedUsername = normalizedUser,
                rememberPassword = rememberPassword,
            )
        } else {
            val cleanIdentity = identity.trim()
            if (cleanIdentity.isEmpty()) {
                showFeedback(FeedbackType.Error, "Server URL and identity are required.")
                return
            }
            ServerBookmark(
                id = UUID.randomUUID().toString(),
                name = name.trim().ifEmpty { cleanUrl },
                baseUrl = cleanUrl,
                identity = cleanIdentity,
                displayName = displayName.trim().ifEmpty { cleanIdentity },
                authMode = BookmarkAuthMode.GUEST,
                savedUsername = null,
                rememberPassword = false,
            )
        }
        _uiState.update { it.copy(bookmarks = it.bookmarks + bookmark) }
        if (authMode == BookmarkAuthMode.ACCOUNT && normalizedUser != null) {
            viewModelScope.launch {
                if (rememberPassword && !accountPassword.isNullOrEmpty()) {
                    val savedOk = try {
                        withContext(ioDispatcher) {
                            sessionCredentialStore.savePassword(canonicalKey, normalizedUser, accountPassword)
                        }
                        true
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (_: SessionCredentialStoreUnavailableException) {
                        false
                    }
                    if (savedOk) {
                        updateBookmarkRememberFlagsOnSave(canonicalKey, normalizedUser)
                        showFeedback(FeedbackType.Success, "Saved server ${bookmark.name}.")
                    } else {
                        _uiState.update { current ->
                            current.copy(
                                bookmarks = current.bookmarks.map { bm ->
                                    if (bm.id == bookmark.id) bm.copy(rememberPassword = false) else bm
                                },
                            )
                        }
                        showFeedback(
                            FeedbackType.Info,
                            "Saved server ${bookmark.name}, but couldn't save password to Android Keystore.",
                        )
                    }
                } else {
                    if (!rememberPassword) {
                        cleanupOrphanedAccountPassword(canonicalKey)
                    }
                    showFeedback(FeedbackType.Success, "Saved server ${bookmark.name}.")
                }
                hydrateSavedIdentities()
            }
        } else {
            showFeedback(FeedbackType.Success, "Saved server ${bookmark.name}.")
            hydrateSavedIdentities()
        }
        if (isServerHubForeground && _uiState.value.activeBookmark == null) {
            normalizeServerStatusUrl(bookmark.baseUrl)?.let { normalized ->
                launchServerStatusProbe(normalized, force = false)
            }
        }
    }

    fun removeBookmark(bookmarkId: String) {
        var removedBookmark: ServerBookmark? = null
        var removedUrl: String? = null
        _uiState.update { current ->
            val removed = current.bookmarks.firstOrNull { it.id == bookmarkId }
            removedBookmark = removed
            removedUrl = removed?.baseUrl?.let(::normalizeServerStatusUrl)
            val remaining = current.bookmarks.filterNot { it.id == bookmarkId }
            val targetUrl = removedUrl
            val stillReferenced = targetUrl != null && (
                remaining.any { normalizeServerStatusUrl(it.baseUrl) == targetUrl } ||
                    current.recentBookmarks.any { normalizeServerStatusUrl(it.baseUrl) == targetUrl } ||
                    lastQuickConnectNormalizedUrl == targetUrl
                )
            val nextStatuses = if (targetUrl != null && !stillReferenced) {
                current.serverStatusByUrl - targetUrl
            } else {
                current.serverStatusByUrl
            }
            current.copy(
                bookmarks = remaining,
                serverStatusByUrl = nextStatuses,
            )
        }
        val targetUrl = removedUrl
        if (targetUrl != null) {
            val state = _uiState.value
            val stillReferenced = state.bookmarks.any { normalizeServerStatusUrl(it.baseUrl) == targetUrl } ||
                state.recentBookmarks.any { normalizeServerStatusUrl(it.baseUrl) == targetUrl } ||
                lastQuickConnectNormalizedUrl == targetUrl
            if (!stillReferenced) {
                clearUnreferencedServerProbeState(targetUrl)
            }
        }
        val removed = removedBookmark
        val canonicalKey = removed?.baseUrl?.let(::canonicalAuthServerUrl)
        if (removed?.effectiveRememberPassword == true && canonicalKey != null) {
            viewModelScope.launch {
                cleanupOrphanedAccountPassword(canonicalKey)
                hydrateSavedIdentities()
            }
        } else {
            hydrateSavedIdentities()
        }
    }

    private fun isServerStatusUrlReferenced(normalized: String): Boolean {
        val state = _uiState.value
        return state.bookmarks.any { normalizeServerStatusUrl(it.baseUrl) == normalized } ||
            state.recentBookmarks.any { normalizeServerStatusUrl(it.baseUrl) == normalized } ||
            lastQuickConnectNormalizedUrl == normalized
    }

    private fun collectServerStatusUrls(extraUrls: List<String> = emptyList()): Set<String> {
        val state = _uiState.value
        val uniqueUrls = LinkedHashSet<String>()
        for (bookmark in state.bookmarks) {
            normalizeServerStatusUrl(bookmark.baseUrl)?.let(uniqueUrls::add)
        }
        for (recent in state.recentBookmarks) {
            normalizeServerStatusUrl(recent.baseUrl)?.let(uniqueUrls::add)
        }
        for (extra in extraUrls) {
            normalizeServerStatusUrl(extra)?.let(uniqueUrls::add)
        }
        lastQuickConnectNormalizedUrl?.let(uniqueUrls::add)
        return uniqueUrls
    }

    private fun clearUnreferencedServerProbeState(normalized: String) {
        serverStatusInFlightJobs.remove(normalized)?.cancel()
        serverStatusGenerationByUrl[normalized] = (serverStatusGenerationByUrl[normalized] ?: 0L) + 1L
        serverRttInFlightJobs.remove(normalized)?.cancel()
        serverRttGenerationByUrl[normalized] = (serverRttGenerationByUrl[normalized] ?: 0L) + 1L
        serverStatusLastRecoveryRefreshMs.remove(normalized)
        serverStatusPendingRecoveryUrls.remove(normalized)
    }

    /**
     * Triggers deduplicated anonymous `GET /api/v1/status` probes across saved bookmarks,
     * in-memory recent connections, [extraUrls], and the active Quick Connect URL.
     * Never touches `voiceTransport`, microphone hardware, or auth tokens.
     */
    fun refreshServerStatuses(
        extraUrls: List<String> = emptyList(),
        force: Boolean = true,
    ) {
        if (_uiState.value.activeBookmark != null) return
        val uniqueUrls = collectServerStatusUrls(extraUrls)
        for (url in uniqueUrls) {
            launchServerStatusProbe(url, force = force)
        }
    }

    /**
     * Debounces Quick Connect URL edits (`350 ms`) and probes valid `http://`/`https://`
     * endpoints without embedded userinfo. Cancels superseded Quick Connect probes and
     * clears unreferenced stale URL snapshots immediately when the URL changes.
     */
    fun probeQuickConnectUrl(rawUrl: String) {
        if (_uiState.value.activeBookmark != null) return
        quickConnectDebounceJob?.cancel()
        quickConnectDebounceJob = null

        val normalized = normalizeServerStatusUrl(rawUrl)
        val previous = lastQuickConnectNormalizedUrl
        if (previous != null && previous != normalized) {
            val state = _uiState.value
            val stillReferenced = state.bookmarks.any { normalizeServerStatusUrl(it.baseUrl) == previous } ||
                state.recentBookmarks.any { normalizeServerStatusUrl(it.baseUrl) == previous }
            if (!stillReferenced) {
                clearUnreferencedServerProbeState(previous)
                _uiState.update { current ->
                    if (previous in current.serverStatusByUrl) {
                        current.copy(serverStatusByUrl = current.serverStatusByUrl - previous)
                    } else {
                        current
                    }
                }
            }
        }
        lastQuickConnectNormalizedUrl = normalized
        if (normalized == null) return

        val hubGen = serverHubSessionGeneration
        quickConnectDebounceJob = viewModelScope.launch {
            delay(QUICK_CONNECT_DEBOUNCE_MS)
            if (_uiState.value.activeBookmark != null ||
                lastQuickConnectNormalizedUrl != normalized ||
                serverHubSessionGeneration != hubGen
            ) {
                return@launch
            }
            launchServerStatusProbe(normalized, force = false)
        }
    }

    /**
     * Manages the two-tier foreground refresh loops for the disconnected Server List hub:
     * a `30 s` `GET /api/v1/status` user-count loop and a separate serial wait-after-complete
     * `1 s` `GET /healthz` RTT loop. Cancels immediately when backgrounded, connecting, or cleared.
     */
    fun setServerHubForeground(active: Boolean) {
        val wasActive = isServerHubForeground
        isServerHubForeground = active
        if (!active || _uiState.value.activeBookmark != null) {
            cancelServerStatusProbing()
            return
        }
        if (wasActive && serverStatusPeriodicJob?.isActive == true && serverRttPeriodicJob?.isActive == true) {
            return
        }
        restartServerStatusPeriodicRefresh()
        restartServerRttPeriodicRefresh()
    }

    /**
     * Tracks app foreground visibility (`ON_RESUME` vs `ON_PAUSE`/`ON_STOP`) for the
     * connected-workspace `1 s` control-plane `GET /healthz` RTT loop.
     */
    fun setAppForeground(active: Boolean) {
        if (isAppForeground == active) return
        isAppForeground = active
        if (!active) {
            cancelInChannelRttPolling(clearValue = false)
            return
        }
        if (_uiState.value.activeBookmark != null && apiClient != null && !_uiState.value.isLoading) {
            restartInChannelRttPolling(probeImmediately = true)
        }
    }

    private fun restartServerStatusPeriodicRefresh() {
        serverStatusPeriodicJob?.cancel()
        serverStatusPeriodicJob = null
        if (!isServerHubForeground || _uiState.value.activeBookmark != null) return
        val hubGen = serverHubSessionGeneration
        serverStatusPeriodicJob = viewModelScope.launch {
            refreshServerStatuses(force = false)
            while (isActive &&
                isServerHubForeground &&
                _uiState.value.activeBookmark == null &&
                serverHubSessionGeneration == hubGen
            ) {
                delay(serverStatusRefreshIntervalMs)
                if (!isServerHubForeground ||
                    _uiState.value.activeBookmark != null ||
                    serverHubSessionGeneration != hubGen
                ) {
                    break
                }
                refreshServerStatuses(force = false)
            }
        }
    }

    private fun restartServerRttPeriodicRefresh() {
        serverRttPeriodicJob?.cancel()
        serverRttPeriodicJob = null
        if (!isServerHubForeground || _uiState.value.activeBookmark != null) return
        val hubGen = serverHubSessionGeneration
        serverRttPeriodicJob = viewModelScope.launch {
            while (isActive &&
                isServerHubForeground &&
                _uiState.value.activeBookmark == null &&
                serverHubSessionGeneration == hubGen
            ) {
                // Sleep after the initial `/api/v1/status` kick-off and after every finished cycle
                // so ticks are strictly serial (wait-after-complete) with zero overlapping cycles.
                delay(serverRttRefreshIntervalMs)
                if (!isActive ||
                    !isServerHubForeground ||
                    _uiState.value.activeBookmark != null ||
                    serverHubSessionGeneration != hubGen
                ) {
                    break
                }
                probeServerHealthOnce(hubGen)
            }
        }
    }

    private suspend fun probeServerHealthOnce(hubGen: Long) {
        val urls = collectServerStatusUrls().filter { url ->
            serverStatusInFlightJobs[url]?.isActive != true &&
                serverRttInFlightJobs[url]?.isActive != true
        }
        if (urls.isEmpty()) return
        coroutineScope {
            urls.map { url ->
                launch {
                    probeSingleServerHealth(url, hubGen)
                }
            }.joinAll()
        }
    }

    private suspend fun probeSingleServerHealth(url: String, hubGen: Long) {
        val currentJob = currentCoroutineContext()[Job]
        val statusGen = serverStatusGenerationByUrl[url] ?: 0L
        val nextRttGen = (serverRttGenerationByUrl[url] ?: 0L) + 1L
        serverRttGenerationByUrl[url] = nextRttGen
        if (currentJob != null) {
            serverRttInFlightJobs[url] = currentJob
        }
        val probeBookmark = ServerBookmark(
            id = "health-probe:$url",
            name = url,
            baseUrl = url,
            identity = "",
            displayName = "",
        )
        try {
            val startNs = statusNanoClock()
            val result = try {
                withContext(ioDispatcher) {
                    apiClientFactory(probeBookmark).healthzProbe()
                }
                Result.success(((statusNanoClock() - startNs).coerceAtLeast(0L)) / 1_000_000L)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                Result.failure(err)
            }
            if (serverRttGenerationByUrl[url] != nextRttGen ||
                (serverStatusGenerationByUrl[url] ?: 0L) != statusGen ||
                serverStatusInFlightJobs[url]?.isActive == true ||
                serverHubSessionGeneration != hubGen ||
                _uiState.value.activeBookmark != null ||
                !isServerStatusUrlReferenced(url)
            ) {
                return
            }
            result.onSuccess { elapsedMs ->
                val existing = _uiState.value.serverStatusByUrl[url]
                val wasOffline = existing?.failed == true
                val hasPendingRecovery = url in serverStatusPendingRecoveryUrls
                // Preserve cached activeUsers/maxUsers across silent /healthz ticks; never fabricate 0.
                _uiState.update { current ->
                    val currentExisting = current.serverStatusByUrl[url]
                    val merged = ServerStatusProbeSnapshot(
                        rttMs = elapsedMs,
                        activeUsers = currentExisting?.activeUsers,
                        maxUsers = currentExisting?.maxUsers,
                        isProbing = false,
                        failed = false,
                    )
                    if (currentExisting == merged) {
                        current
                    } else {
                        current.copy(serverStatusByUrl = current.serverStatusByUrl + (url to merged))
                    }
                }
                if (wasOffline || hasPendingRecovery) {
                    maybeTriggerRecoveryStatusRefresh(url)
                }
            }.onFailure {
                serverStatusPendingRecoveryUrls.remove(url)
                val failedSnapshot = ServerStatusProbeSnapshot(isProbing = false, failed = true)
                _uiState.update { current ->
                    if (current.serverStatusByUrl[url] == failedSnapshot) {
                        current
                    } else {
                        current.copy(serverStatusByUrl = current.serverStatusByUrl + (url to failedSnapshot))
                    }
                }
            }
        } finally {
            if (serverRttGenerationByUrl[url] == nextRttGen) {
                serverRttInFlightJobs.remove(url)
            }
        }
    }

    private fun maybeTriggerRecoveryStatusRefresh(url: String) {
        if (serverStatusInFlightJobs[url]?.isActive == true) return
        val nowMs = statusWallClockMs()
        val backoffUntil = serverStatusBackoffUntilMs[url]
        if (backoffUntil != null) {
            if (nowMs < backoffUntil) {
                serverStatusPendingRecoveryUrls.add(url)
                return
            }
            serverStatusBackoffUntilMs.remove(url)
        }
        val lastRecoveryMs = serverStatusLastRecoveryRefreshMs[url]
        if (lastRecoveryMs != null && (nowMs - lastRecoveryMs) < SERVER_STATUS_RECOVERY_COOLDOWN_MS) {
            serverStatusPendingRecoveryUrls.add(url)
            return
        }
        serverStatusPendingRecoveryUrls.remove(url)
        serverStatusLastRecoveryRefreshMs[url] = nowMs
        launchServerStatusProbe(url, force = false)
    }

    private fun restartInChannelRttPolling(probeImmediately: Boolean) {
        cancelInChannelRttPolling(clearValue = false)
        val client = apiClient ?: return
        if (!isAppForeground || _uiState.value.activeBookmark == null || _uiState.value.isLoading) {
            return
        }
        val scopeGen = sessionScopeGeneration
        val pollGen = inChannelRttPollGeneration
        inChannelRttJob = viewModelScope.launch {
            if (probeImmediately) {
                probeInChannelRttOnce(client, scopeGen, pollGen)
            }
            while (isActive &&
                isAppForeground &&
                _uiState.value.activeBookmark != null &&
                !_uiState.value.isLoading &&
                apiClient === client &&
                sessionScopeGeneration == scopeGen &&
                inChannelRttPollGeneration == pollGen
            ) {
                delay(serverRttRefreshIntervalMs)
                if (!isActive ||
                    !isAppForeground ||
                    _uiState.value.activeBookmark == null ||
                    _uiState.value.isLoading ||
                    apiClient !== client ||
                    sessionScopeGeneration != scopeGen ||
                    inChannelRttPollGeneration != pollGen
                ) {
                    break
                }
                probeInChannelRttOnce(client, scopeGen, pollGen)
            }
        }
    }

    private suspend fun probeInChannelRttOnce(
        client: MumboControlPlaneClient,
        scopeGen: Long,
        pollGen: Long,
    ) {
        val startNs = statusNanoClock()
        val measuredRttMs: Long? = try {
            withContext(ioDispatcher) {
                client.healthzProbe()
            }
            ((statusNanoClock() - startNs).coerceAtLeast(0L)) / 1_000_000L
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Throwable) {
            null
        }
        if (sessionScopeGeneration != scopeGen ||
            inChannelRttPollGeneration != pollGen ||
            apiClient !== client ||
            _uiState.value.activeBookmark == null ||
            !isAppForeground
        ) {
            return
        }
        _inChannelServerRttMs.value = measuredRttMs
    }

    private fun cancelInChannelRttPolling(clearValue: Boolean) {
        inChannelRttPollGeneration += 1L
        inChannelRttJob?.cancel()
        inChannelRttJob = null
        if (clearValue) {
            _inChannelServerRttMs.value = null
        }
    }

    private fun cancelServerStatusProbing() {
        serverHubSessionGeneration += 1L
        serverStatusPeriodicJob?.cancel()
        serverStatusPeriodicJob = null
        serverRttPeriodicJob?.cancel()
        serverRttPeriodicJob = null
        quickConnectDebounceJob?.cancel()
        quickConnectDebounceJob = null
        val statusJobs = serverStatusInFlightJobs.values.toList()
        serverStatusInFlightJobs.clear()
        val rttJobs = serverRttInFlightJobs.values.toList()
        serverRttInFlightJobs.clear()
        for (url in serverStatusGenerationByUrl.keys.toList()) {
            serverStatusGenerationByUrl[url] = (serverStatusGenerationByUrl[url] ?: 0L) + 1L
        }
        for (url in serverRttGenerationByUrl.keys.toList()) {
            serverRttGenerationByUrl[url] = (serverRttGenerationByUrl[url] ?: 0L) + 1L
        }
        for (job in statusJobs) {
            job.cancel()
        }
        for (job in rttJobs) {
            job.cancel()
        }
        _uiState.update { current ->
            if (current.serverStatusByUrl.values.none { it.isProbing }) {
                current
            } else {
                current.copy(
                    serverStatusByUrl = current.serverStatusByUrl.mapValues { (_, snap) ->
                        if (snap.isProbing) snap.copy(isProbing = false) else snap
                    },
                )
            }
        }
    }

    private fun launchServerStatusProbe(normalized: String, force: Boolean) {
        val nowMs = statusWallClockMs()
        val backoffUntil = serverStatusBackoffUntilMs[normalized]
        if (backoffUntil != null) {
            if (nowMs < backoffUntil) return
            serverStatusBackoffUntilMs.remove(normalized)
        }
        if (!force && serverStatusInFlightJobs[normalized]?.isActive == true) {
            return
        }
        val previousJob = serverStatusInFlightJobs.remove(normalized)
        val nextGen = (serverStatusGenerationByUrl[normalized] ?: 0L) + 1L
        serverStatusGenerationByUrl[normalized] = nextGen
        previousJob?.cancel()

        val hubGen = serverHubSessionGeneration
        val shouldShowSpinner = force || _uiState.value.serverStatusByUrl[normalized]?.let { existing ->
            existing.rttMs == null && !existing.failed
        } != false
        if (shouldShowSpinner) {
            _uiState.update { current ->
                val existing = current.serverStatusByUrl[normalized]
                val nextSnapshot = existing?.copy(isProbing = true, failed = false)
                    ?: ServerStatusProbeSnapshot(isProbing = true)
                current.copy(serverStatusByUrl = current.serverStatusByUrl + (normalized to nextSnapshot))
            }
        }

        val probeBookmark = ServerBookmark(
            id = "status-probe:$normalized",
            name = normalized,
            baseUrl = normalized,
            identity = "",
            displayName = "",
        )
        val job = viewModelScope.launch {
            try {
                val startNs = statusNanoClock()
                val result = try {
                    val response = withContext(ioDispatcher) {
                        apiClientFactory(probeBookmark).getPublicStatus()
                    }
                    Result.success(response)
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (err: Throwable) {
                    Result.failure(err)
                }
                val elapsedMs = ((statusNanoClock() - startNs).coerceAtLeast(0L)) / 1_000_000L
                if (serverStatusGenerationByUrl[normalized] != nextGen ||
                    serverHubSessionGeneration != hubGen ||
                    _uiState.value.activeBookmark != null
                ) {
                    return@launch
                }
                result.onSuccess { status ->
                    serverStatusBackoffUntilMs.remove(normalized)
                    serverStatusPendingRecoveryUrls.remove(normalized)
                    _uiState.update { current ->
                        current.copy(
                            serverStatusByUrl = current.serverStatusByUrl + (
                                normalized to ServerStatusProbeSnapshot(
                                    rttMs = elapsedMs,
                                    activeUsers = status.activeUsers,
                                    maxUsers = status.maxUsers,
                                    isProbing = false,
                                    failed = false,
                                )
                                ),
                        )
                    }
                }.onFailure { err ->
                    if (err is MumboApiException.HttpError && err.statusCode == 429) {
                        serverStatusBackoffUntilMs[normalized] =
                            statusWallClockMs() + STATUS_RATE_LIMIT_BACKOFF_MS
                        _uiState.update { current ->
                            val existing = current.serverStatusByUrl[normalized]
                            val nextSnapshot = if (existing?.rttMs != null) {
                                existing.copy(isProbing = false)
                            } else {
                                ServerStatusProbeSnapshot(isProbing = false, failed = true)
                            }
                            current.copy(
                                serverStatusByUrl = current.serverStatusByUrl + (normalized to nextSnapshot),
                            )
                        }
                    } else {
                        serverStatusPendingRecoveryUrls.remove(normalized)
                        _uiState.update { current ->
                            current.copy(
                                serverStatusByUrl = current.serverStatusByUrl + (
                                    normalized to ServerStatusProbeSnapshot(
                                        isProbing = false,
                                        failed = true,
                                    )
                                    ),
                            )
                        }
                    }
                }
            } finally {
                if (serverStatusGenerationByUrl[normalized] == nextGen) {
                    serverStatusInFlightJobs.remove(normalized)
                }
            }
        }
        if (job.isActive) {
            serverStatusInFlightJobs[normalized] = job
        }
    }

    private fun appendRecentBookmark(
        existing: List<ServerBookmark>,
        bookmark: ServerBookmark,
    ): List<ServerBookmark> {
        val targetKey = normalizeServerStatusUrl(bookmark.baseUrl)
            ?: bookmark.baseUrl.trim().trimEnd('/').lowercase(Locale.US)
        if (targetKey.isEmpty()) return existing
        val filtered = existing.filterNot { item ->
            val key = normalizeServerStatusUrl(item.baseUrl)
                ?: item.baseUrl.trim().trimEnd('/').lowercase(Locale.US)
            key == targetKey
        }
        return (listOf(bookmark) + filtered).take(MAX_RECENT_BOOKMARKS)
    }

    fun connectToServer(
        bookmark: ServerBookmark,
        autoJoinChannelId: String? = null,
        accountPassword: String? = null,
        rememberPassword: Boolean? = null,
    ) {
        val canonicalServerKey = canonicalAuthServerUrl(bookmark.baseUrl)
        val isAccountMode = bookmark.authMode == BookmarkAuthMode.ACCOUNT
        val expectedAccountUsername = if (isAccountMode) {
            bookmark.normalizedSavedUsername
        } else {
            null
        }
        if (isAccountMode && (canonicalServerKey == null || expectedAccountUsername == null)) {
            _uiState.update {
                it.copy(
                    isLoading = false,
                    feedback = FeedbackMessage(
                        FeedbackType.Error,
                        if (canonicalServerKey == null) "Invalid server address." else "Enter your username.",
                    ),
                )
            }
            return
        }

        val currentState = _uiState.value
        val previousServerKey = currentState.activeBookmark?.baseUrl?.let(::canonicalAuthServerUrl)
        val previousContext = if (currentState.activeBookmark != null) {
            PreviousAuthContext(
                bookmark = currentState.activeBookmark,
                serverInfo = currentState.serverInfo,
                channels = currentState.channels,
                presenceParticipants = currentState.presenceParticipants,
                selectedChannelId = currentState.selectedChannelId,
                activeAuthSession = activeAuthSession,
                activeAuthAccount = currentState.activeAuthAccount,
                isAuthSessionLocked = currentState.isAuthSessionLocked,
                apiClient = apiClient,
                serverKey = previousServerKey,
            )
        } else {
            null
        }

        val hadActiveVoice = currentState.activeChannelId != null ||
            currentState.connectionState is VoiceConnectionState.Connected ||
            _channelSwitchState.value.isActive
        cancelServerStatusProbing()
        advanceSessionScope()
        authSessionGeneration += 1L
        connectGeneration += 1L
        val myConnectGen = connectGeneration
        val connectGen = sessionScopeGeneration
        val authGenAtConnect = authSessionGeneration
        inFlightConnectCanonicalUrl = canonicalServerKey
        activeAuthSession = null
        activeJoinTokenIdentity = null
        stopEventSync()
        cancelActiveSwitch(resetStatus = true)
        resetAudioMixSessionState(resetServerCapabilities = true)
        adminBearerToken = null
        activeVoiceNodeUrl = null
        _localInputMonitor.value = LocalInputMonitorState()
        _speakingState.value = SpeakingState()
        clearLiveStageState(clearCatalog = true)
        clearAllReadReceiptState()
        clearAllTypingState(emitStop = false)
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        val cleanAutoJoinId = autoJoinChannelId?.trim()?.takeIf { it.isNotEmpty() }
        // In Account mode, stay on ServerListScreen until auth finishes (zero Guest flash).
        val pendingBookmark = if (isAccountMode && previousContext == null) null else bookmark
        _uiState.update {
            it.copy(
                isLoading = true,
                activeBookmark = if (isAccountMode) pendingBookmark else bookmark,
                pendingAccountPasswordPrompt = null,
                accountPasswordPromptError = null,
                feedback = null,
            )
        }
        viewModelScope.launch {
            var didMutateSameServerSession = false
            try {
                if (hadActiveVoice) {
                    voiceTransport.disconnect()
                }
                if (!isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) return@launch
                _uiState.update {
                    it.copy(
                        isLoading = true,
                        activeBookmark = if (isAccountMode) pendingBookmark else bookmark,
                        recentBookmarks = if (isAccountMode) it.recentBookmarks else appendRecentBookmark(it.recentBookmarks, bookmark),
                        activeChannelId = null,
                        isActiveChannelE2EE = false,
                        downlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
                        userAudioOverrides = emptyMap(),
                        canModerateParticipants = false,
                        isMovingParticipant = false,
                        pendingMovePasswordPrompt = null,
                        mediaNodes = emptyList(),
                        isLoadingMediaNodes = false,
                        pendingAttachments = emptyList(),
                        attachmentMetadataById = emptyMap(),
                        unreadCountsByChannel = emptyMap(),
                        channelReadCursorsByChannel = emptyMap(),
                        directUnreadCountsByPeer = emptyMap(),
                        directSelfCursorsByPeer = emptyMap(),
                        directPeerReceiptsByPeer = emptyMap(),
                        directConversations = emptyList(),
                        directMessagesByPeer = emptyMap(),
                        activeDirectPeer = null,
                        activeDirectPeerDisplayName = null,
                        mentionUnreadCountsByChannel = emptyMap(),
                        typingByChannel = emptyMap(),
                        typingByDirectPeer = emptyMap(),
                        activeAuthAccount = null,
                        activeJoinTokenIdentity = null,
                        isAuthSessionLocked = false,
                        isAccountAuthSheetVisible = false,
                        isAuthenticatingAccount = false,
                        accountAuthError = null,
                        directMessageRequiresAccount = false,
                        feedback = null,
                    )
                }
                val connectStartNs = System.nanoTime()
                val result = try {
                    val client = apiClientFactory(bookmark)
                    apiClient = client
                    // Peek credential store once before choosing fan-out path:
                    // - Guest with no stored non-guest session keeps full 4-way concurrent fan-out.
                    // - Account mode, stored non-guest session, or locked store resolves auth strictly
                    //   before listChannels / speculative token minting (zero Guest flash / double-join).
                    var preloadStoreLocked = false
                    val preloadedNonGuestSession = if (!isAccountMode && canonicalServerKey != null) {
                        try {
                            withContext(ioDispatcher) {
                                sessionCredentialStore.load(canonicalServerKey)
                            }?.takeIf { !it.isGuest }
                        } catch (cancel: CancellationException) {
                            throw cancel
                        } catch (_: SessionCredentialStoreUnavailableException) {
                            preloadStoreLocked = true
                            null
                        }
                    } else {
                        null
                    }
                    if (!isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) {
                        throw CancellationException("Connect superseded")
                    }
                    val hasPendingNonGuestAuth = isAccountMode || preloadStoreLocked || preloadedNonGuestSession != null
                    val fanOut = coroutineScope {
                        val healthDeferred = async {
                            val startNs = statusNanoClock()
                            client.healthzProbe()
                            ((statusNanoClock() - startNs).coerceAtLeast(0L)) / 1_000_000L
                        }
                        val info: ServerInfo
                        val authRestore: AuthRestoreOutcome
                        val channelsDeferred: kotlinx.coroutines.Deferred<List<Channel>>
                        val presenceDeferred: kotlinx.coroutines.Deferred<List<PresenceParticipant>>

                        if (!hasPendingNonGuestAuth) {
                            val serverInfoDeferred = async { client.getServerInfo() }
                            channelsDeferred = async { client.listChannels(bearerToken = null) }
                            presenceDeferred = async {
                                try {
                                    client.listPresence()
                                } catch (cancel: CancellationException) {
                                    throw cancel
                                } catch (_: Throwable) {
                                    emptyList()
                                }
                            }
                            info = serverInfoDeferred.await()
                            if (!isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) {
                                throw CancellationException("Connect superseded")
                            }
                            if (info.livekitUrl.isNotBlank()) {
                                sfuPrewarmJob?.cancel()
                                sfuPrewarmJob = viewModelScope.launch(ioDispatcher) {
                                    try {
                                        if (isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) {
                                            client.prewarmSfuHost(info.livekitUrl)
                                        }
                                    } catch (cancel: CancellationException) {
                                        throw cancel
                                    } catch (_: Throwable) {
                                        // Best-effort DNS/TLS pre-warm never blocks or fails connect.
                                    }
                                }
                            }
                            authRestore = AuthRestoreOutcome.None
                        } else {
                            info = client.getServerInfo()
                            if (!isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) {
                                throw CancellationException("Connect superseded")
                            }
                            if (info.livekitUrl.isNotBlank()) {
                                sfuPrewarmJob?.cancel()
                                sfuPrewarmJob = viewModelScope.launch(ioDispatcher) {
                                    try {
                                        if (isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) {
                                            client.prewarmSfuHost(info.livekitUrl)
                                        }
                                    } catch (cancel: CancellationException) {
                                        throw cancel
                                    } catch (_: Throwable) {
                                        // Best-effort DNS/TLS pre-warm never blocks or fails connect.
                                    }
                                }
                            }

                            // Resolve auth strictly BEFORE listChannels/speculative token minting (zero Guest flash / double-join).
                            authRestore = when {
                                canonicalServerKey == null -> AuthRestoreOutcome.None
                                preloadStoreLocked -> AuthRestoreOutcome.Locked
                                isAccountMode && !accountPassword.isNullOrEmpty() -> {
                                    if (info.areLocalAccountsExplicitlyDisabled) {
                                        AuthRestoreOutcome.NeedsReauth(
                                            message = "Local accounts are disabled on this server.",
                                            requiresPasswordPrompt = false,
                                        )
                                    } else {
                                        performPreConnectAccountLogin(
                                            client = client,
                                            bookmark = bookmark,
                                            canonicalServerKey = canonicalServerKey,
                                            normalizedUsername = expectedAccountUsername!!,
                                            password = accountPassword,
                                            rememberPassword = rememberPassword,
                                            expectedConnectGen = myConnectGen,
                                            expectedAuthGen = authGenAtConnect,
                                            expectedScopeGen = connectGen,
                                        )
                                    }
                                }
                                else -> restoreAuthSessionForConnect(
                                    client = client,
                                    canonicalServerKey = canonicalServerKey,
                                    serverInfo = info,
                                    expectedUsername = expectedAccountUsername,
                                    requireNonGuest = isAccountMode,
                                    explicitRememberPassword = if (isAccountMode) rememberPassword else null,
                                    displayNameHint = bookmark.displayName,
                                    expectedConnectGen = myConnectGen,
                                    expectedAuthGen = authGenAtConnect,
                                    expectedScopeGen = connectGen,
                                )
                            }
                            if (!isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) {
                                throw CancellationException("Connect superseded")
                            }
                            if (authRestore is AuthRestoreOutcome.Restored && authRestore.didMutateStoredSession) {
                                didMutateSameServerSession = true
                            } else if (authRestore is AuthRestoreOutcome.NeedsReauth && authRestore.didMutateStoredSession) {
                                didMutateSameServerSession = true
                            }

                            // In Account mode, missing credentials open ephemeral prompt instead of Guest downgrade.
                            if (isAccountMode && authRestore is AuthRestoreOutcome.None) {
                                healthDeferred.cancel()
                                return@coroutineScope ConnectOutcome.NeedsPasswordPrompt(bookmark, null)
                            }
                            if (authRestore is AuthRestoreOutcome.NeedsReauth) {
                                healthDeferred.cancel()
                                return@coroutineScope ConnectOutcome.NeedsPasswordPrompt(
                                    bookmark = if (authRestore.requiresPasswordPrompt) bookmark else null,
                                    errorMessage = authRestore.message,
                                )
                            }

                            val restoredBearer = (authRestore as? AuthRestoreOutcome.Restored)?.session?.accessToken
                            channelsDeferred = async {
                                client.listChannels(bearerToken = restoredBearer)
                            }
                            presenceDeferred = async {
                                try {
                                    client.listPresence()
                                } catch (cancel: CancellationException) {
                                    throw cancel
                                } catch (_: Throwable) {
                                    emptyList()
                                }
                            }
                        }

                        val restoredSession = (authRestore as? AuthRestoreOutcome.Restored)?.session
                        val specIdentity = when (authRestore) {
                            is AuthRestoreOutcome.Restored -> authRestore.session.user.userId
                            AuthRestoreOutcome.Locked -> null
                            AuthRestoreOutcome.None -> bookmark.identity
                            is AuthRestoreOutcome.NeedsReauth -> null
                        }
                        val specToken = if (cleanAutoJoinId != null && specIdentity != null) {
                            val specDisplayName = when (authRestore) {
                                is AuthRestoreOutcome.Restored -> preferredDisplayLabel(
                                    displayName = authRestore.session.user.displayName,
                                    username = authRestore.session.user.username,
                                    userId = authRestore.session.user.userId,
                                    isGuest = authRestore.session.isGuest,
                                )
                                else -> preferredDisplayLabel(
                                    displayName = bookmark.displayName,
                                    username = bookmark.savedUsername,
                                    userId = bookmark.identity,
                                    isGuest = true,
                                )
                            }
                            val specBearer = restoredSession?.accessToken
                            val specPreferredMode = currentPreferredDownlinkAudioMode()
                            try {
                                client.createChannelTokenWithTiming(
                                    channelId = cleanAutoJoinId,
                                    request = CreateTokenRequest(
                                        identity = specIdentity,
                                        displayName = specDisplayName,
                                        preferredAudioMixMode = specPreferredMode,
                                    ),
                                    bearerToken = specBearer,
                                ) to specPreferredMode
                            } catch (cancel: CancellationException) {
                                throw cancel
                            } catch (_: Throwable) {
                                // Graceful fallback if target is deleted, password-gated, or unauthorized.
                                null
                            }
                        } else {
                            null
                        }
                        val initialHealthRttMs = healthDeferred.await()
                        val loadedChannels = channelsDeferred.await()
                        val loadedPresence = presenceDeferred.await()
                        if (!isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) {
                            throw CancellationException("Connect superseded")
                        }
                        ConnectOutcome.Ready(
                            ConnectFanOutResult(
                                serverInfo = info,
                                channels = loadedChannels,
                                presence = loadedPresence,
                                speculativeToken = specToken?.first,
                                speculativeIdentity = specIdentity,
                                speculativePreferredAudioMixMode = specToken?.second,
                                authRestore = authRestore,
                                initialHealthRttMs = initialHealthRttMs,
                            ),
                        )
                    }
                    Result.success(fanOut)
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (err: Throwable) {
                    Result.failure(err)
                }
                if (!isConnectStillCurrent(myConnectGen, connectGen, authGenAtConnect)) return@launch
                val serverConnectMs = elapsedMsSince(connectStartNs)
                result.onSuccess { outcome ->
                    when (outcome) {
                        is ConnectOutcome.NeedsPasswordPrompt -> {
                            restorePreviousAuthContextOrClear(
                                previous = previousContext,
                                targetCanonicalUrl = canonicalServerKey,
                                didMutateSameServerSession = didMutateSameServerSession,
                                errorMessage = outcome.errorMessage,
                                promptBookmark = outcome.bookmark,
                                feedbackAction = if (outcome.bookmark == null && outcome.errorMessage != null && !isAccountMode) {
                                    FeedbackAction.OPEN_ACCOUNT_AUTH
                                } else {
                                    null
                                },
                                feedbackActionLabel = if (outcome.bookmark == null && outcome.errorMessage != null && !isAccountMode) {
                                    "Sign In"
                                } else {
                                    null
                                },
                            )
                            hydrateSavedIdentities()
                        }

                        is ConnectOutcome.Ready -> {
                            val fanOut = outcome.result
                            val serverInfo = fanOut.serverInfo
                            val channels = fanOut.channels
                            val presence = fanOut.presence.filterNot {
                                AudioMixSubscriptionRouter.isMixerServiceParticipant(it.identity)
                            }
                            lastServerConnectMs = serverConnectMs
                            val restoredOutcome = fanOut.authRestore as? AuthRestoreOutcome.Restored
                            val restoredSession = restoredOutcome?.session
                            val isAuthLocked = fanOut.authRestore is AuthRestoreOutcome.Locked
                            activeAuthSession = restoredSession
                            val validSpeculative = fanOut.speculativeToken?.takeIf {
                                cleanAutoJoinId != null &&
                                    fanOut.speculativeIdentity != null &&
                                    fanOut.speculativePreferredAudioMixMode != null &&
                                    channels.any { ch -> ch.id == cleanAutoJoinId }
                            }
                            speculativeTokenEntry = if (
                                validSpeculative != null &&
                                cleanAutoJoinId != null &&
                                fanOut.speculativeIdentity != null &&
                                fanOut.speculativePreferredAudioMixMode != null
                            ) {
                                SpeculativeTokenEntry(
                                    serverScopeGeneration = connectGen,
                                    channelId = cleanAutoJoinId,
                                    identity = fanOut.speculativeIdentity,
                                    preferredAudioMixMode = fanOut.speculativePreferredAudioMixMode,
                                    result = validSpeculative,
                                    fetchedAtNanoTime = System.nanoTime(),
                                )
                            } else {
                                null
                            }
                            val persistedOverrides = audioMixPreferencesStore.loadUserAudioOverrides(bookmark.baseUrl)
                            audioMixCoordinator.updateServerCapabilities(serverInfo.supportsServerAudioMix)
                            audioMixCoordinator.setDisconnectedPreferenceState(
                                userPreferredMode = currentPreferredDownlinkAudioMode(),
                                manualSplitIdentities = persistedOverrides
                                    .filterValues { it.isSplit }
                                    .keys,
                            )
                            voiceTransport.setParticipantAudioPreferences(
                                persistedOverrides.mapValues { (_, pref) ->
                                    ParticipantLocalAudioPref(
                                        volume = pref.volume,
                                        isLocallyMuted = pref.isLocallyMuted,
                                    )
                                },
                            )
                            var initialChannelId: String? = null
                            _uiState.update { current ->
                                val selected = current.selectedChannelId?.takeIf { id ->
                                    channels.any { it.id == id }
                                } ?: serverInfo.rootChannelId.takeIf { id ->
                                    channels.any { it.id == id }
                                } ?: channels.firstOrNull()?.id
                                initialChannelId = selected
                                val welcomeChannelId = selected ?: serverInfo.rootChannelId
                                val existingMessages = current.chatMessagesByChannel[welcomeChannelId].orEmpty()
                                val nextMessages = if (existingMessages.isEmpty()) {
                                    current.chatMessagesByChannel + (
                                        welcomeChannelId to listOf(
                                            ChannelChatMessage(
                                                id = "system-welcome-$welcomeChannelId",
                                                channelId = welcomeChannelId,
                                                senderId = "system",
                                                senderName = "System",
                                                body = "Welcome to ${serverInfo.name}. Room chat is ready.",
                                                timestampLabel = formatTimestamp(),
                                                isSystem = true,
                                                timestampEpochMs = System.currentTimeMillis(),
                                            ),
                                        )
                                        )
                                } else {
                                    current.chatMessagesByChannel
                                }
                                val nextUnread = mergeAuthoritativeChannelUnread(current.unreadCountsByChannel, channels)
                                current.copy(
                                    activeBookmark = bookmark,
                                    recentBookmarks = appendRecentBookmark(current.recentBookmarks, bookmark),
                                    serverInfo = serverInfo,
                                    channels = channels,
                                    presenceParticipants = presence,
                                    selectedChannelId = selected,
                                    userAudioOverrides = persistedOverrides,
                                    downlinkAudioStatus = audioMixCoordinator.currentStatus,
                                    isActiveChannelE2EE = false,
                                    chatMessagesByChannel = nextMessages,
                                    unreadCountsByChannel = nextUnread,
                                    activeAuthAccount = restoredSession?.let { authSummaryFrom(it) },
                                    isAuthSessionLocked = isAuthLocked,
                                    isLoading = false,
                                    feedback = restoredOutcome?.saveWarning?.let {
                                        FeedbackMessage(FeedbackType.Info, it)
                                    } ?: current.feedback,
                                )
                            }
                            hydrateSavedIdentities()
                            val client = apiClient ?: return@onSuccess
                            _inChannelServerRttMs.value = fanOut.initialHealthRttMs
                            restartInChannelRttPolling(probeImmediately = false)
                            startEventSync(client)
                            initialChannelId?.let { loadChannelHistory(it) }
                        }
                    }
                }.onFailure { err ->
                    val safeMsg = if (isAccountMode) {
                        AccountAuthErrorMapper.userMessage(err)
                    } else {
                        err.message ?: "Failed to connect to server"
                    }
                    restorePreviousAuthContextOrClear(
                        previous = previousContext,
                        targetCanonicalUrl = canonicalServerKey,
                        didMutateSameServerSession = didMutateSameServerSession,
                        errorMessage = safeMsg,
                        promptBookmark = null,
                    )
                    hydrateSavedIdentities()
                }
            } finally {
                if (connectGeneration == myConnectGen) {
                    inFlightConnectCanonicalUrl = null
                    _uiState.update { current ->
                        if (current.isLoading) current.copy(isLoading = false) else current
                    }
                }
            }
        }
    }

    private sealed interface ConnectOutcome {
        data class Ready(val result: ConnectFanOutResult) : ConnectOutcome
        data class NeedsPasswordPrompt(
            val bookmark: ServerBookmark?,
            val errorMessage: String?,
        ) : ConnectOutcome
    }

    private fun isConnectStillCurrent(
        expectedConnectGen: Long,
        expectedScopeGen: Long,
        expectedAuthGen: Long,
    ): Boolean =
        connectGeneration == expectedConnectGen &&
            sessionScopeGeneration == expectedScopeGen &&
            authSessionGeneration == expectedAuthGen

    private fun restorePreviousAuthContextOrClear(
        previous: PreviousAuthContext?,
        targetCanonicalUrl: String?,
        didMutateSameServerSession: Boolean,
        errorMessage: String?,
        promptBookmark: ServerBookmark?,
        feedbackAction: FeedbackAction? = null,
        feedbackActionLabel: String? = null,
    ) {
        sfuPrewarmJob?.cancel()
        sfuPrewarmJob = null
        speculativeTokenEntry = null
        lastServerConnectMs = null
        cancelInChannelRttPolling(clearValue = true)
        val shouldRestorePrevious = previous?.bookmark != null &&
            (previous.serverKey != targetCanonicalUrl || !didMutateSameServerSession)
        if (shouldRestorePrevious && previous != null) {
            apiClient = previous.apiClient
            activeAuthSession = previous.activeAuthSession
            val restoredOverrides = audioMixPreferencesStore.loadUserAudioOverrides(previous.bookmark.baseUrl)
            audioMixCoordinator.updateServerCapabilities(
                previous.serverInfo?.supportsServerAudioMix == true,
            )
            audioMixCoordinator.setDisconnectedPreferenceState(
                userPreferredMode = currentPreferredDownlinkAudioMode(),
                manualSplitIdentities = restoredOverrides.filterValues { it.isSplit }.keys,
            )
            _uiState.update {
                it.copy(
                    activeBookmark = previous.bookmark,
                    serverInfo = previous.serverInfo,
                    channels = previous.channels,
                    presenceParticipants = previous.presenceParticipants,
                    selectedChannelId = previous.selectedChannelId,
                    userAudioOverrides = restoredOverrides,
                    downlinkAudioStatus = audioMixCoordinator.currentStatus,
                    activeAuthAccount = previous.activeAuthAccount,
                    isAuthSessionLocked = previous.isAuthSessionLocked,
                    isLoading = false,
                    pendingAccountPasswordPrompt = promptBookmark,
                    accountPasswordPromptError = null,
                    feedback = errorMessage?.let { msg ->
                        FeedbackMessage(FeedbackType.Error, msg, feedbackAction, feedbackActionLabel)
                    },
                )
            }
        } else {
            apiClient = null
            activeAuthSession = null
            _uiState.update {
                it.copy(
                    activeBookmark = null,
                    serverInfo = null,
                    channels = emptyList(),
                    presenceParticipants = emptyList(),
                    activeAuthAccount = null,
                    isAuthSessionLocked = false,
                    isLoading = false,
                    pendingAccountPasswordPrompt = promptBookmark,
                    accountPasswordPromptError = null,
                    feedback = errorMessage?.let { msg ->
                        FeedbackMessage(FeedbackType.Error, msg, feedbackAction, feedbackActionLabel)
                    },
                )
            }
        }
    }

    private suspend fun performPreConnectAccountLogin(
        client: MumboControlPlaneClient,
        bookmark: ServerBookmark,
        canonicalServerKey: String,
        normalizedUsername: String,
        password: String,
        rememberPassword: Boolean?,
        expectedConnectGen: Long,
        expectedAuthGen: Long,
        expectedScopeGen: Long,
    ): AuthRestoreOutcome {
        val cleanDisplayName = bookmark.displayName.trim()
            .takeIf { it.isNotEmpty() && !it.startsWith("usr_") && it != normalizedUsername }
        val response = client.createAuthSession(
            AuthSessionRequest(
                mode = AccountAuthMode.LOCAL_LOGIN.wireValue,
                displayName = cleanDisplayName,
                username = normalizedUsername,
                password = password,
            ),
        )
        if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
            throw CancellationException("Connect superseded")
        }
        val stored = StoredAuthSession(
            serverUrl = canonicalServerKey,
            user = response.user,
            accessToken = response.accessToken,
            accessExpiresAt = response.accessExpiresAt,
            refreshToken = response.refreshToken,
            refreshExpiresAt = response.refreshExpiresAt,
            familyId = response.familyId,
            authMethod = response.authMethod,
        )
        var warning: String? = null
        try {
            withContext(ioDispatcher) {
                if (isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                    sessionCredentialStore.save(stored)
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: SessionCredentialStoreUnavailableException) {
            warning = "Signed in for this session, but couldn't save login to Android Keystore."
        }
        if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
            throw CancellationException("Connect superseded")
        }
        val actualUsername = AccountAuthValidation.normalizedUsername(stored.user.username)
            .ifEmpty { normalizedUsername }
        when (rememberPassword) {
            true -> {
                val savedPwOk = try {
                    withContext(ioDispatcher) {
                        if (isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                            sessionCredentialStore.savePassword(canonicalServerKey, actualUsername, password)
                        }
                    }
                    true
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: SessionCredentialStoreUnavailableException) {
                    false
                }
                if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                    throw CancellationException("Connect superseded")
                }
                if (savedPwOk) {
                    updateBookmarkRememberFlagsOnSave(canonicalServerKey, actualUsername)
                } else {
                    warning = "Signed in for this session, but couldn't save password to Android Keystore."
                }
            }
            false -> {
                clearMatchingBookmarkRememberFlags(canonicalServerKey, actualUsername)
                cleanupOrphanedAccountPassword(canonicalServerKey)
            }
            null -> Unit
        }
        return AuthRestoreOutcome.Restored(
            session = stored,
            saveWarning = warning,
            didMutateStoredSession = true,
        )
    }

    fun disconnectFromServer() {
        val stopTarget = typingComposerEmitter.currentActiveTarget
        val stopClient = apiClient
        val stopScope = captureScope()
        val stopToken = stopScope?.joinToken?.takeIf { it.isNotBlank() }
        val stopSelf = stopScope?.identity
        clearAllTypingState(emitStop = false)
        if (stopTarget != null && stopClient != null && stopToken != null) {
            viewModelScope.launch {
                try {
                    if (stopTarget.isDirect) {
                        stopClient.setDirectTyping(
                            peerIdentity = stopTarget.targetId,
                            isTyping = false,
                            bearerToken = stopToken,
                            selfIdentity = stopSelf,
                        )
                    } else {
                        stopClient.setChannelTyping(
                            channelId = stopTarget.targetId,
                            isTyping = false,
                            bearerToken = stopToken,
                        )
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: Throwable) {
                    // Best-effort stop on disconnect; never log DM typing state.
                }
            }
        }
        advanceSessionScope()
        authSessionGeneration += 1L
        connectGeneration += 1L
        inFlightConnectCanonicalUrl = null
        activeAuthSession = null
        activeJoinTokenIdentity = null
        cancelActiveSwitch(resetStatus = true)
        resetAudioMixSessionState(resetServerCapabilities = true)
        stopEventSync()
        releasePtt()
        adminBearerToken = null
        activeVoiceNodeUrl = null
        // Immediately reset isLoading synchronously before any await so UI never locks up.
        _uiState.update { it.copy(isLoading = false) }
        voiceTransport.setLocalInputMonitorEnabled(false)
        _localInputMonitor.value = LocalInputMonitorState()
        _speakingState.value = SpeakingState()
        clearLiveStageState(clearCatalog = true, teardownSplit = false)
        clearSplitStreamSessionState()
        clearAllReadReceiptState()
        clearAllTypingState(emitStop = false)
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        viewModelScope.launch {
            runCatching { voiceTransport.disconnectSplitStreamRoom() }
            voiceTransport.disconnect()
            apiClient = null
            _uiState.update {
                it.copy(
                    activeBookmark = null,
                    serverInfo = null,
                    channels = emptyList(),
                    presenceParticipants = emptyList(),
                    selectedChannelId = null,
                    activeChannelId = null,
                    searchQuery = "",
                    canModerateParticipants = false,
                    isMovingParticipant = false,
                    pendingMovePasswordPrompt = null,
                    mediaNodes = emptyList(),
                    isLoadingMediaNodes = false,
                    mediaQoS = null,
                    chatMessagesByChannel = emptyMap(),
                    pendingAttachments = emptyList(),
                    attachmentMetadataById = emptyMap(),
                    unreadCountsByChannel = emptyMap(),
                    channelReadCursorsByChannel = emptyMap(),
                    directUnreadCountsByPeer = emptyMap(),
                    directSelfCursorsByPeer = emptyMap(),
                    directPeerReceiptsByPeer = emptyMap(),
                    directConversations = emptyList(),
                    directMessagesByPeer = emptyMap(),
                    activeDirectPeer = null,
                    activeDirectPeerDisplayName = null,
                    mentionUnreadCountsByChannel = emptyMap(),
                    typingByChannel = emptyMap(),
                    typingByDirectPeer = emptyMap(),
                    localInputMonitorLevel = 0f,
                    localInputMonitorDbfs = -60f,
                    activeTab = ChannelTab.CHANNELS,
                    isPttPressed = false,
                    isScreenSharing = false,
                    isRecording = false,
                    e2eeEnabled = false,
                    isActiveChannelE2EE = false,
                    downlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
                    userAudioOverrides = emptyMap(),
                    isRefreshingChannels = false,
                    availableAudioDevices = emptyList(),
                    selectedAudioDeviceId = null,
                    liveStreamsByChannel = emptyMap(),
                    liveConfigByChannel = emptyMap(),
                    liveVideoTracks = emptyList(),
                    videoQoSByTrackSid = emptyMap(),
                    activeAuthAccount = null,
                    activeJoinTokenIdentity = null,
                    isAuthSessionLocked = false,
                    isAccountAuthSheetVisible = false,
                    isAuthenticatingAccount = false,
                    accountAuthError = null,
                    directMessageRequiresAccount = false,
                )
            }
            if (isServerHubForeground && _uiState.value.activeBookmark == null) {
                restartServerStatusPeriodicRefresh()
            }
            hydrateSavedIdentities()
        }
    }

    fun refreshChannels() {
        val client = apiClient ?: return
        val scope = captureScope() ?: return
        val eventSeqAtStart = eventSequenceApplied
        viewModelScope.launch {
            _uiState.update { it.copy(isRefreshingChannels = true) }
            runCatching {
                val channels = client.listChannels(bearerToken = scope.joinToken)
                val presence = runCatching { client.listPresence() }.getOrDefault(emptyList())
                channels to presence
            }.onSuccess { (channels, presence) ->
                if (!isScopeValid(scope, matchJoinToken = true)) {
                    if (isScopeValid(scope)) {
                        _uiState.update { it.copy(isRefreshingChannels = false) }
                    }
                    return@onSuccess
                }
                val canOverwriteUnread = eventSequenceApplied == eventSeqAtStart
                _uiState.update { current ->
                    current.copy(
                        channels = channels,
                        presenceParticipants = presence,
                        unreadCountsByChannel = if (canOverwriteUnread) {
                            mergeAuthoritativeChannelUnread(current.unreadCountsByChannel, channels)
                        } else {
                            current.unreadCountsByChannel
                        },
                        isRefreshingChannels = false,
                    )
                }
            }.onFailure { err ->
                if (!isScopeValid(scope, matchJoinToken = true)) {
                    if (isScopeValid(scope)) {
                        _uiState.update { it.copy(isRefreshingChannels = false) }
                    }
                    return@onFailure
                }
                _uiState.update { it.copy(isRefreshingChannels = false) }
                showFeedback(
                    FeedbackType.Error,
                    redactToken(err.message ?: "Failed to refresh channels", scope.joinToken),
                )
            }
        }
    }

    fun selectChannel(channelId: String) {
        val previous = _uiState.value.selectedChannelId
        if (channelId != previous || _uiState.value.isViewingDirectMessage) {
            typingComposerEmitter.stop()
        }
        _uiState.update { current ->
            val clearMentions = current.activeTab == ChannelTab.MESSAGES && !current.isViewingDirectMessage
            current.copy(
                selectedChannelId = channelId,
                activeDirectPeer = null,
                activeDirectPeerDisplayName = null,
                mentionUnreadCountsByChannel = if (clearMentions) {
                    current.mentionUnreadCountsByChannel - channelId
                } else {
                    current.mentionUnreadCountsByChannel
                },
            )
        }
        if (channelId != previous || _uiState.value.chatMessagesByChannel[channelId].orEmpty().none { !it.isSystem }) {
            loadChannelHistory(channelId)
        }
        if (!activeJoinToken.isNullOrBlank()) {
            refreshChannelReadCursors(channelId)
        }
    }

    fun updateSearchQuery(query: String) {
        _uiState.update { it.copy(searchQuery = query) }
    }

    /**
     * Configures optional in-memory moderator credentials for admin move fallback.
     * The raw token is never exposed in UI state, logs, or persistence.
     */
    fun setModeratorCredentials(adminBearerToken: String?) {
        val clean = adminBearerToken?.trim()?.takeIf { it.isNotEmpty() }
        this.adminBearerToken = clean
        _uiState.update {
            it.copy(
                canModerateParticipants = clean != null,
                mediaNodes = if (clean == null) emptyList() else it.mediaNodes,
                isLoadingMediaNodes = if (clean == null) false else it.isLoadingMediaNodes,
            )
        }
        if (clean != null) {
            refreshMediaNodes()
        }
    }

    fun refreshMediaNodes() {
        val client = apiClient ?: return
        val adminToken = adminBearerToken?.trim()?.takeIf { it.isNotEmpty() } ?: return
        val scopeGen = sessionScopeGeneration
        _uiState.update { it.copy(isLoadingMediaNodes = true) }
        viewModelScope.launch {
            try {
                val nodes = client.listMediaNodes(adminBearerToken = adminToken)
                if (sessionScopeGeneration != scopeGen) return@launch
                _uiState.update {
                    it.copy(
                        mediaNodes = nodes,
                        isLoadingMediaNodes = false,
                    )
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if (sessionScopeGeneration != scopeGen) return@launch
                _uiState.update { it.copy(isLoadingMediaNodes = false) }
                if (err is UnsupportedOperationException) return@launch
                showFeedback(
                    FeedbackType.Error,
                    "Failed to load media nodes: ${redactToken(err.message ?: "Request failed", adminToken)}",
                )
            }
        }
    }

    fun dismissMovePasswordPrompt() {
        _uiState.update { it.copy(pendingMovePasswordPrompt = null) }
    }

    fun submitMovePassword(password: String) {
        val prompt = _uiState.value.pendingMovePasswordPrompt ?: return
        _uiState.update { it.copy(pendingMovePasswordPrompt = null) }
        moveParticipant(
            sourceChannelId = prompt.participant.channelId,
            targetChannelId = prompt.targetChannel.id,
            identity = prompt.participant.id,
            reason = prompt.reason,
            password = password,
        )
    }

    /**
     * Moves [identity] from [sourceChannelId] to [targetChannelId].
     * - Self moves route directly through [joinChannel].
     * - Peer moves call ACL-authorized `POST /api/v1/channels/{id}/participants/{identity}/move`
     *   with `Authorization: Bearer <joinJwt>` header-only auth.
     * - When `canModerateParticipants` is true and (`activeJoinToken` is absent or ACL move
     *   returns `403 move_permission_denied`), falls back cleanly to the admin move endpoint
     *   with zero error flash.
     * - Full 4-field scope checks (`generation`, `serverKey`, `identity`, `joinToken`) guard
     *   every async await so stale responses are dropped without mutating state.
     */
    fun moveParticipant(
        sourceChannelId: String,
        targetChannelId: String,
        identity: String,
        reason: String? = null,
        password: String? = null,
    ) {
        if (sourceChannelId == targetChannelId) return
        val client = apiClient ?: run {
            showFeedback(FeedbackType.Error, "Not connected to a server.")
            return
        }
        val stateSnapshot = _uiState.value
        val targetChannel = stateSnapshot.channels.firstOrNull { it.id == targetChannelId } ?: run {
            showFeedback(FeedbackType.Error, "Target channel was not found.")
            return
        }
        val bookmark = stateSnapshot.activeBookmark ?: return
        val localIdentity = stateSnapshot.effectiveLocalIdentity ?: bookmark.identity
        if (identity == localIdentity) {
            if (stateSnapshot.pendingMovePasswordPrompt?.participant?.id == identity) {
                _uiState.update { it.copy(pendingMovePasswordPrompt = null) }
            }
            joinChannel(targetChannel)
            return
        }
        val scope = captureScope() ?: return
        val participant = stateSnapshot.participantsByChannel[sourceChannelId]
            ?.firstOrNull { it.id == identity }
            ?: VoiceParticipant(
                id = identity,
                displayName = identity,
                channelId = sourceChannelId,
            )
        val sourceRoomName = stateSnapshot.channels
            .firstOrNull { it.id == sourceChannelId }
            ?.roomName
            ?.trim()
            ?.takeIf { it.isNotEmpty() }
        val canModerate = stateSnapshot.canModerateParticipants
        val modToken = adminBearerToken?.trim()?.takeIf { it.isNotEmpty() }
        val joinToken = scope.joinToken

        if (joinToken == null) {
            if (canModerate && modToken != null && sourceRoomName != null) {
                launchAdminMoveFallback(
                    client = client,
                    scope = scope,
                    sourceRoomName = sourceRoomName,
                    participant = participant,
                    targetChannel = targetChannel,
                    reason = reason,
                    adminToken = modToken,
                )
            } else {
                showFeedback(FeedbackType.Error, "Join a voice channel before moving participants.")
            }
            return
        }

        _uiState.update { it.copy(isMovingParticipant = true) }
        viewModelScope.launch {
            try {
                client.moveChannelParticipant(
                    sourceChannelId = sourceChannelId,
                    identity = identity,
                    request = MoveChannelParticipantRequest(
                        targetChannelId = targetChannelId,
                        reason = reason,
                        password = password,
                    ),
                    joinJwt = joinToken,
                )
                if (!isScopeValid(scope, matchJoinToken = true)) return@launch
                _uiState.update { current ->
                    val nextPrompt = current.pendingMovePasswordPrompt?.takeUnless { prompt ->
                        prompt.participant.id == identity && prompt.targetChannel.id == targetChannelId
                    }
                    current.copy(
                        isMovingParticipant = false,
                        pendingMovePasswordPrompt = nextPrompt,
                    )
                }
                refreshChannelsAndPresenceAfterMove(client, scope)
                if (!isScopeValid(scope, matchJoinToken = true)) return@launch
                showFeedback(
                    FeedbackType.Success,
                    "Moved ${participant.displayName} to ${targetChannel.name}",
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if (!isScopeValid(scope, matchJoinToken = true)) return@launch
                if (err is MumboApiException.HttpError &&
                    err.statusCode == 403 &&
                    err.code == "move_permission_denied" &&
                    canModerate &&
                    modToken != null &&
                    sourceRoomName != null
                ) {
                    performAdminMoveFallback(
                        client = client,
                        scope = scope,
                        sourceRoomName = sourceRoomName,
                        participant = participant,
                        targetChannel = targetChannel,
                        reason = reason,
                        adminToken = modToken,
                    )
                    return@launch
                }
                _uiState.update { it.copy(isMovingParticipant = false) }
                if (err is MumboApiException.HttpError &&
                    err.statusCode == 403 &&
                    (err.code == "channel_password_required" || err.code == "invalid_channel_password")
                ) {
                    val isRetry = err.code == "invalid_channel_password"
                    val promptError = if (isRetry) {
                        "Incorrect target channel password. Please try again."
                    } else {
                        null
                    }
                    _uiState.update {
                        it.copy(
                            pendingMovePasswordPrompt = MovePasswordPromptState(
                                participant = participant,
                                targetChannel = targetChannel,
                                reason = reason,
                                errorMessage = promptError,
                                isRetry = isRetry,
                            ),
                        )
                    }
                    return@launch
                }
                showFeedback(
                    FeedbackType.Error,
                    describeMoveError(err, explicitSecret = password, joinToken = joinToken),
                )
            }
        }
    }

    private fun launchAdminMoveFallback(
        client: MumboControlPlaneClient,
        scope: SessionScope,
        sourceRoomName: String,
        participant: VoiceParticipant,
        targetChannel: Channel,
        reason: String?,
        adminToken: String,
    ) {
        _uiState.update { it.copy(isMovingParticipant = true) }
        viewModelScope.launch {
            performAdminMoveFallback(
                client = client,
                scope = scope,
                sourceRoomName = sourceRoomName,
                participant = participant,
                targetChannel = targetChannel,
                reason = reason,
                adminToken = adminToken,
            )
        }
    }

    private suspend fun performAdminMoveFallback(
        client: MumboControlPlaneClient,
        scope: SessionScope,
        sourceRoomName: String,
        participant: VoiceParticipant,
        targetChannel: Channel,
        reason: String?,
        adminToken: String,
    ) {
        try {
            client.adminMoveParticipant(
                roomName = sourceRoomName,
                identity = participant.id,
                request = AdminMoveRequest(
                    targetChannelId = targetChannel.id,
                    reason = reason,
                ),
                adminBearerToken = adminToken,
            )
            if (!isScopeValid(scope, matchJoinToken = true)) return
            _uiState.update { current ->
                val nextPrompt = current.pendingMovePasswordPrompt?.takeUnless { prompt ->
                    prompt.participant.id == participant.id && prompt.targetChannel.id == targetChannel.id
                }
                current.copy(
                    isMovingParticipant = false,
                    pendingMovePasswordPrompt = nextPrompt,
                )
            }
            refreshChannelsAndPresenceAfterMove(client, scope)
            if (!isScopeValid(scope, matchJoinToken = true)) return
            showFeedback(
                FeedbackType.Success,
                "Moved ${participant.displayName} to ${targetChannel.name}",
            )
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (err: Throwable) {
            if (!isScopeValid(scope, matchJoinToken = true)) return
            _uiState.update { it.copy(isMovingParticipant = false) }
            showFeedback(
                FeedbackType.Error,
                describeMoveError(err, explicitSecret = adminToken, joinToken = scope.joinToken),
            )
        }
    }

    private suspend fun refreshChannelsAndPresenceAfterMove(
        client: MumboControlPlaneClient,
        scope: SessionScope,
    ) {
        val eventSeqAtStart = eventSequenceApplied
        runCatching {
            val channels = client.listChannels(bearerToken = scope.joinToken)
            val presence = runCatching { client.listPresence() }.getOrDefault(emptyList())
            channels to presence
        }.onSuccess { (channels, presence) ->
            if (!isScopeValid(scope, matchJoinToken = true)) return@onSuccess
            val canOverwriteUnread = eventSequenceApplied == eventSeqAtStart
            _uiState.update { current ->
                current.copy(
                    channels = channels,
                    presenceParticipants = presence,
                    unreadCountsByChannel = if (canOverwriteUnread) {
                        mergeAuthoritativeChannelUnread(current.unreadCountsByChannel, channels)
                    } else {
                        current.unreadCountsByChannel
                    },
                )
            }
        }
    }

    fun dismissChannelSwitch() {
        val current = _channelSwitchState.value.status
        if (current.isFailed) {
            setChannelSwitchStatus(ChannelSwitchStatus(generation = channelSwitchGen))
        }
    }

    private fun advanceChannelSwitch(
        generation: Long,
        phase: ChannelSwitchPhase,
        progress: Float,
        timing: JoinTimingDiagnostics? = _channelSwitchState.value.timing,
    ) {
        updateChannelSwitchStatus { current ->
            if (generation != channelSwitchGen) return@updateChannelSwitchStatus current
            current.advance(generation, phase, progress, timing)
        }
    }

    fun retryChannelSwitch() {
        val targetId = _channelSwitchState.value.targetChannelId ?: return
        val target = _uiState.value.channels.firstOrNull { it.id == targetId } ?: return
        joinChannel(target)
    }

    fun joinChannel(channel: Channel) {
        val client = apiClient ?: run {
            showFeedback(FeedbackType.Error, "Connect to a server before joining a channel.")
            return
        }
        val bookmark = _uiState.value.activeBookmark ?: return
        if (_uiState.value.isAuthSessionLocked) {
            _uiState.update { it.copy(isAccountAuthSheetVisible = true) }
            showFeedback(
                FeedbackType.Info,
                "Sign in to unlock your saved account session.",
                FeedbackAction.OPEN_ACCOUNT_AUTH,
                "Sign In",
            )
            return
        }
        // Ignore duplicate tap for the exact channel already in flight; other channels supersede (latest-wins).
        if (_channelSwitchState.value.isTargeting(channel.id)) return

        channelSwitchGen += 1L
        val gen = channelSwitchGen
        channelSwitchJob?.cancel()
        channelSwitchJob = null
        cancelJoinTokenRefresh()
        cancelPostJoinRefresh()
        voiceTransport.cancelChannelSwitch()

        // 0ms optimistic target highlight while keeping previous activeChannelId intact until commit.
        setChannelSwitchStatus(
            ChannelSwitchStatus(
                generation = gen,
                targetChannelId = channel.id,
                targetChannelName = channel.name,
                phase = ChannelSwitchPhase.REQUESTING_TOKEN,
                progress = ChannelSwitchPhase.REQUESTING_TOKEN.defaultProgress,
            ),
        )
        _uiState.update { current ->
            if (current.selectedChannelId == channel.id && current.feedback == null) {
                current
            } else {
                current.copy(
                    selectedChannelId = channel.id,
                    feedback = null,
                )
            }
        }

        channelSwitchJob = viewModelScope.launch {
            val joinStartNs = System.nanoTime()
            val scopeGenAtJoin = sessionScopeGeneration
            val authGenAtJoin = authSessionGeneration
            val signedInSession = activeAuthSession?.takeIf { it.isSignedInAccount }
            val mintIdentity = signedInSession?.user?.userId ?: bookmark.identity
            val mintDisplayName = signedInSession?.let {
                preferredDisplayLabel(
                    displayName = it.user.displayName,
                    username = it.user.username,
                    userId = it.user.userId,
                    isGuest = false,
                )
            } ?: preferredDisplayLabel(
                displayName = bookmark.displayName,
                username = bookmark.savedUsername,
                userId = bookmark.identity,
                isGuest = true,
            )
            val mintBearerToken = signedInSession?.accessToken
            val serverConnectMsForJoin = lastServerConnectMs
            var pendingToken: String? = null
            var didStageAudioMixForConnect = false
            var didAttemptTransportConnect = false
            try {
                // Always read the latest persisted downlink audio preference right before token mint.
                val requestedDownlinkMode = currentPreferredDownlinkAudioMode()
                val tokenResult = consumeSpeculativeToken(
                    serverScopeGeneration = scopeGenAtJoin,
                    channelId = channel.id,
                    identity = mintIdentity,
                    expectedPreferredMode = requestedDownlinkMode,
                ) ?: client.createChannelTokenWithTiming(
                    channelId = channel.id,
                    request = CreateTokenRequest(
                        identity = mintIdentity,
                        displayName = mintDisplayName,
                        preferredAudioMixMode = requestedDownlinkMode,
                    ),
                    bearerToken = mintBearerToken,
                )
                val joinToken = tokenResult.token
                pendingToken = joinToken.token
                if (gen != channelSwitchGen || sessionScopeGeneration != scopeGenAtJoin || authSessionGeneration != authGenAtJoin) return@launch
                advanceChannelSwitch(gen, ChannelSwitchPhase.REQUESTING_TOKEN, ChannelSwitchProgress.TOKEN_RECEIVED)

                val tokenTiming = JoinTimingDiagnostics(
                    serverConnectMs = serverConnectMsForJoin,
                    tokenMintMs = tokenResult.tokenMintMs,
                    serverAclMs = tokenResult.serverTiming?.aclMs,
                    serverConflictMs = tokenResult.serverTiming?.conflictMs,
                    serverMintMs = tokenResult.serverTiming?.mintMs,
                )
                advanceChannelSwitch(gen, ChannelSwitchPhase.REQUESTING_TOKEN, ChannelSwitchProgress.TRANSPORT_READY)

                // Hydrate persisted per-(server, remote_user) overrides and configure selective
                // subscription routing BEFORE voiceTransport.connect so autoSubscribe=false only
                // subscribes the listener's own mix track (and never raw tracks) in Mixed mode.
                val hydratedOverrides = mergePersistedOverridesForServer(bookmark.baseUrl)
                voiceTransport.setParticipantAudioPreferences(
                    hydratedOverrides.mapValues { (_, pref) ->
                        ParticipantLocalAudioPref(
                            volume = pref.volume,
                            isLocallyMuted = pref.isLocallyMuted,
                        )
                    },
                )
                val isReplacingActiveRoom = _uiState.value.activeChannelId != null ||
                    voiceTransport.state.value.connectionState is VoiceConnectionState.Connected
                val preConnectLocalE2EE = !isReplacingActiveRoom &&
                    (hasPendingPreJoinE2EEConfig || voiceTransport.hasPendingE2EEConfig)
                var channelIsE2EE = joinToken.isE2EEChannel ||
                    channel.isE2EEChannel ||
                    preConnectLocalE2EE
                val listenerId = joinToken.identity.ifBlank { mintIdentity }
                didStageAudioMixForConnect = true
                val initialRouting = audioMixCoordinator.configureForChannelJoin(
                    channelId = channel.id,
                    listenerIdentity = listenerId,
                    audioMix = joinToken.audioMix,
                    isE2EE = channelIsE2EE,
                    serverSupportsAudioMix = _uiState.value.serverInfo?.supportsServerAudioMix == true ||
                        joinToken.audioMix != null,
                    userPreferredMode = currentPreferredDownlinkAudioMode(),
                    persistedManualSplits = hydratedOverrides.filterValues { it.isSplit }.keys,
                    persistedAudioPreferences = hydratedOverrides,
                    enabledFxIdentities = hydratedOverrides.filterValues { it.hasLocalFx }.keys,
                    emitStatus = false,
                )
                voiceTransport.applyDownlinkAudioRouting(initialRouting, reconcileActiveRoom = false)

                advanceChannelSwitch(
                    generation = gen,
                    phase = ChannelSwitchPhase.CONNECTING_MEDIA,
                    progress = ChannelSwitchProgress.CONNECT_STARTED,
                    timing = tokenTiming,
                )

                // Glide through intermediate milestones while the media handshake is opaque.
                val progressTicker = launch {
                    for (milestone in ChannelSwitchProgress.CONNECT_MILESTONES) {
                        delay(ChannelSwitchProgress.CONNECT_TICK_MS)
                        advanceChannelSwitch(gen, ChannelSwitchPhase.CONNECTING_MEDIA, milestone)
                    }
                }
                try {
                    didAttemptTransportConnect = true
                    hasPendingPreJoinE2EEConfig = false
                    voiceTransport.connect(joinToken)
                } finally {
                    progressTicker.cancel()
                }
                if (gen != channelSwitchGen || sessionScopeGeneration != scopeGenAtJoin || authSessionGeneration != authGenAtJoin) return@launch
                if (!channelIsE2EE && voiceTransport.state.value.e2eeEnabled) {
                    channelIsE2EE = true
                    audioMixCoordinator.handleE2EEActivated()
                }
                val transportTiming = voiceTransport.state.value.switchStatus.timing
                val timeToEnterMs = elapsedMsSince(joinStartNs)
                val mergedTiming = mergeJoinTiming(
                    tokenTiming = tokenTiming,
                    transportTiming = transportTiming,
                    fallbackTimeToEnterMs = timeToEnterMs,
                )
                lastServerConnectMs = null

                advanceChannelSwitch(
                    generation = gen,
                    phase = ChannelSwitchPhase.FINALIZING,
                    progress = ChannelSwitchProgress.MEDIA_CONNECTED,
                    timing = mergedTiming,
                )

                val previousSplitState = _uiState.value
                val previousStreamSplit = previousSplitState.isStreamRoomSplit
                val previousStreamNodeId = previousSplitState.activeStreamNodeId
                val previousLiveRoomName = previousSplitState.activeLiveRoomName
                val previousSplitConnected = previousSplitState.splitStreamState.isConnected ||
                    voiceTransport.state.value.splitStreamState.isConnected
                val previousVoiceUrl = activeVoiceNodeUrl ?: voiceTransport.activeVoiceServerUrl
                val routingDecision = SplitStreamRoutingDecision.evaluate(
                    activeVoiceUrl = previousVoiceUrl,
                    nextVoiceUrl = joinToken.url,
                    previousStreamSplit = previousStreamSplit,
                    previousStreamNodeId = previousStreamNodeId,
                    previousLiveRoomName = previousLiveRoomName,
                    previousStreamConnected = previousSplitConnected,
                    nextStreamSplit = joinToken.isStreamSplit,
                    nextStreamNodeId = joinToken.streamNodeId,
                    nextLiveRoomName = joinToken.effectiveLiveRoomName,
                )

                // Clear prior room's uploads, attachment cache, watched video, and any ephemeral WHIP secret as the new room commits.
                clearLiveStageState(clearCatalog = false, teardownSplit = false)
                clearDirectReadState()
                cancelAllAttachmentUploads()
                clearSensitiveAttachmentState()
                setActiveJoinTokenBinding(
                    token = joinToken.token,
                    identity = joinToken.identity.ifBlank { mintIdentity },
                )
                activeVoiceNodeUrl = joinToken.url

                if (_uiState.value.transmitMode == TransmitMode.PTT && !_uiState.value.isPttPressed) {
                    voiceTransport.setMuted(true)
                    if (gen != channelSwitchGen) return@launch
                }

                val targetLiveRoom = joinToken.effectiveLiveRoomName
                var committed = false
                _uiState.update { current ->
                    if (gen != channelSwitchGen) return@update current
                    committed = true
                    val nextMsgs = appendSystemMessage(
                        existing = current.chatMessagesByChannel,
                        channelId = channel.id,
                        body = "Joined #${channel.name}",
                    )
                    current.copy(
                        activeChannelId = channel.id,
                        selectedChannelId = channel.id,
                        isActiveChannelE2EE = channelIsE2EE,
                        userAudioOverrides = hydratedOverrides,
                        downlinkAudioStatus = audioMixCoordinator.currentStatus,
                        activeVoiceNodeId = joinToken.voiceNodeId,
                        activeVoiceNodeRegion = joinToken.voiceNodeRegion,
                        activeStreamNodeId = joinToken.streamNodeId,
                        activeStreamNodeRegion = joinToken.streamNodeRegion,
                        activeLiveRoomName = targetLiveRoom,
                        isStreamRoomSplit = joinToken.isStreamSplit,
                        activeDirectPeer = null,
                        activeDirectPeerDisplayName = null,
                        directConversations = emptyList(),
                        directMessagesByPeer = emptyMap(),
                        directUnreadCountsByPeer = emptyMap(),
                        directSelfCursorsByPeer = emptyMap(),
                        directPeerReceiptsByPeer = emptyMap(),
                        mentionUnreadCountsByChannel = current.mentionUnreadCountsByChannel - channel.id,
                        chatMessagesByChannel = nextMsgs,
                    )
                }
                if (!committed || gen != channelSwitchGen) return@launch
                setChannelSwitchStatus(
                    ChannelSwitchStatus(
                        generation = gen,
                        targetChannelId = channel.id,
                        targetChannelName = channel.name,
                        phase = ChannelSwitchPhase.READY,
                        progress = 1f,
                        timing = mergedTiming,
                    ),
                )
                if (gen != channelSwitchGen) return@launch
                setChannelSwitchStatus(
                    ChannelSwitchStatus(
                        generation = gen,
                        timing = mergedTiming,
                    ),
                )
                if (joinToken.isStreamSplit) {
                    if (routingDecision.shouldDisconnectSecondaryStreamRoom) {
                        runCatching { voiceTransport.disconnectSplitStreamRoom() }
                    }
                    if (routingDecision.shouldConnectSecondaryStreamRoom) {
                        scheduleSplitStreamRoomConnect(
                            channelId = channel.id,
                            voiceToken = joinToken.token,
                            role = LiveStreamTokenRole.VIEWER,
                            expectedSwitchGeneration = gen,
                        )
                    }
                } else if (previousStreamSplit || voiceTransport.isStreamSplitActive) {
                    teardownSplitStreamRoom()
                }
                val dmMutationGenAtJoin = directConversationsMutationGeneration
                // Wire authenticated audio-mix preference sync and hydrate persisted overrides/splits.
                audioMixCoordinator.setServerSync(createAudioMixServerSync(client))
                val initialRemoteIds = voiceTransport.state.value.participants
                    .asSequence()
                    .map { it.id }
                    .filter { id ->
                        id.isNotBlank() &&
                            id != listenerId &&
                            !AudioMixSubscriptionRouter.isMixerServiceParticipant(
                                id,
                                audioMixCoordinator.currentStatus.mixerIdentity,
                            )
                    }
                    .toSet()
                audioMixCoordinator.hydrateAfterChannelJoin(remoteIdentities = initialRemoteIds)
                scheduleJoinTokenRefresh(
                    channel = channel,
                    joinToken = joinToken,
                    expectedSwitchGen = gen,
                    expectedScopeGen = scopeGenAtJoin,
                    expectedAuthGen = authGenAtJoin,
                )
                // Restart SSE with rotated join token via Authorization: Bearer header only.
                startEventSync(client)
                loadChannelHistory(channel.id)
                schedulePostJoinRefreshes(
                    channelId = channel.id,
                    expectedSwitchGen = gen,
                    expectedScopeGen = scopeGenAtJoin,
                    expectedAuthGen = authGenAtJoin,
                    dmMutationGenAtJoin = dmMutationGenAtJoin,
                )
                showFeedback(FeedbackType.Success, "Joined ${channel.name}.")
            } catch (cancel: CancellationException) {
                if (gen != channelSwitchGen) {
                    return@launch
                }
                if (didStageAudioMixForConnect && _uiState.value.activeChannelId == null) {
                    resetAudioMixSessionState(
                        resetServerCapabilities = false,
                        clearE2EE = didAttemptTransportConnect,
                    )
                    voiceTransport.applyDownlinkAudioRouting(DownlinkAudioRouting.DEFAULT_DIRECT)
                }
                throw cancel
            } catch (err: Throwable) {
                if (gen != channelSwitchGen) return@launch
                val currentActiveChannelId = _uiState.value.activeChannelId
                if (currentActiveChannelId == null) {
                    clearSensitiveAttachmentState()
                }
                val connectionState = voiceTransport.state.value.connectionState
                val lostVoiceConnection = connectionState is VoiceConnectionState.Disconnected ||
                    connectionState is VoiceConnectionState.Failed
                if ((currentActiveChannelId == null && didStageAudioMixForConnect) ||
                    (currentActiveChannelId != null && lostVoiceConnection)
                ) {
                    resetAudioMixSessionState(
                        resetServerCapabilities = false,
                        clearE2EE = didAttemptTransportConnect || currentActiveChannelId != null,
                    )
                    voiceTransport.applyDownlinkAudioRouting(DownlinkAudioRouting.DEFAULT_DIRECT)
                    _uiState.update { it.copy(isActiveChannelE2EE = false) }
                }
                val safeMessage = redactToken(
                    err.message ?: "Failed to join ${channel.name}",
                    pendingToken,
                )
                updateChannelSwitchStatus { current ->
                    if (gen != channelSwitchGen) return@updateChannelSwitchStatus current
                    ChannelSwitchStatus(
                        generation = gen,
                        targetChannelId = channel.id,
                        targetChannelName = channel.name,
                        phase = ChannelSwitchPhase.FAILED,
                        progress = current.clampedProgress,
                        errorMessage = safeMessage,
                    )
                }
            } finally {
                if (gen == channelSwitchGen) {
                    channelSwitchJob = null
                }
            }
        }
    }

    fun leaveChannel() {
        val prevChannel = _uiState.value.activeChannel
        speculativeTokenEntry = null
        cancelActiveSwitch(resetStatus = true)
        val expectedSwitchGen = channelSwitchGen
        val expectedScopeGen = sessionScopeGeneration
        resetAudioMixSessionState(resetServerCapabilities = false)
        releasePtt()
        clearLiveStageState(clearCatalog = false, teardownSplit = false)
        clearSplitStreamSessionState()
        clearDirectReadState()
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        // Restart SSE immediately without stale Bearer token so DM receipts cease.
        activeVoiceNodeUrl = null
        apiClient?.let { startEventSync(it) }
        viewModelScope.launch {
            if (_uiState.value.isScreenSharing) {
                runCatching { voiceTransport.stopScreenShare() }
            }
            if (channelSwitchGen != expectedSwitchGen || sessionScopeGeneration != expectedScopeGen) {
                return@launch
            }
            runCatching { voiceTransport.disconnectSplitStreamRoom() }
            voiceTransport.disconnect()
            if (channelSwitchGen != expectedSwitchGen || sessionScopeGeneration != expectedScopeGen) {
                return@launch
            }
            _uiState.update { current ->
                val nextMsgs = if (prevChannel != null) {
                    appendSystemMessage(
                        existing = current.chatMessagesByChannel,
                        channelId = prevChannel.id,
                        body = "Left #${prevChannel.name}",
                    )
                } else {
                    current.chatMessagesByChannel
                }
                current.copy(
                    activeChannelId = null,
                    isActiveChannelE2EE = false,
                    downlinkAudioStatus = audioMixCoordinator.currentStatus,
                    isPttPressed = false,
                    isMovingParticipant = false,
                    pendingMovePasswordPrompt = null,
                    mediaQoS = null,
                    pendingAttachments = emptyList(),
                    directUnreadCountsByPeer = emptyMap(),
                    directSelfCursorsByPeer = emptyMap(),
                    directPeerReceiptsByPeer = emptyMap(),
                    directConversations = emptyList(),
                    directMessagesByPeer = emptyMap(),
                    activeDirectPeer = null,
                    activeDirectPeerDisplayName = null,
                    mentionUnreadCountsByChannel = emptyMap(),
                    typingByChannel = emptyMap(),
                    typingByDirectPeer = emptyMap(),
                    chatMessagesByChannel = nextMsgs,
                )
            }
            refreshChannels()
        }
    }

    fun createChannel(
        parentId: String,
        name: String,
        description: String = "",
        position: Int = 0,
        maxUsers: Int = 0,
        voiceNodeId: String? = null,
        streamNodeId: String? = null,
    ) {
        val client = apiClient ?: return
        val cleanName = name.trim()
        if (cleanName.isEmpty()) {
            showFeedback(FeedbackType.Error, "Channel name must not be empty.")
            return
        }
        val cleanVoiceNode = voiceNodeId?.trim()?.takeIf { it.isNotEmpty() }
        val cleanStreamNode = streamNodeId?.trim()?.takeIf { it.isNotEmpty() }
        viewModelScope.launch {
            runCatching {
                client.createChannel(
                    CreateChannelRequest(
                        parentId = parentId.ifBlank { "root" },
                        name = cleanName,
                        description = description.trim(),
                        position = position.coerceAtLeast(0),
                        maxUsers = maxUsers.coerceAtLeast(0),
                        voiceNodeId = cleanVoiceNode,
                        streamNodeId = cleanStreamNode,
                    ),
                )
            }.onSuccess { created ->
                refreshChannels()
                showFeedback(FeedbackType.Success, "Created channel ${created.name}.")
            }.onFailure { err ->
                showFeedback(FeedbackType.Error, redactToken(err.message ?: "Failed to create channel"))
            }
        }
    }

    fun deleteChannel(channelId: String) {
        val client = apiClient ?: return
        viewModelScope.launch {
            runCatching {
                client.deleteChannel(channelId)
            }.onSuccess {
                val isDeletingActive = _uiState.value.activeChannelId == channelId
                val isDeletingSwitchTarget = _channelSwitchState.value.targetChannelId == channelId
                if (isDeletingActive || isDeletingSwitchTarget) {
                    cancelActiveSwitch(resetStatus = true)
                }
                if (isDeletingActive) {
                    activeVoiceNodeUrl = null
                    resetAudioMixSessionState(resetServerCapabilities = false)
                    releasePtt()
                    clearLiveStageState(clearCatalog = false)
                    cancelAllAttachmentUploads()
                    clearSensitiveAttachmentState()
                    voiceTransport.disconnect()
                    _uiState.update {
                        it.copy(
                            activeChannelId = null,
                            isActiveChannelE2EE = false,
                            downlinkAudioStatus = audioMixCoordinator.currentStatus,
                            mediaQoS = null,
                            pendingAttachments = emptyList(),
                            liveStreamsByChannel = it.liveStreamsByChannel - channelId,
                            liveConfigByChannel = it.liveConfigByChannel - channelId,
                        )
                    }
                } else {
                    _uiState.update {
                        it.copy(
                            liveStreamsByChannel = it.liveStreamsByChannel - channelId,
                            liveConfigByChannel = it.liveConfigByChannel - channelId,
                        )
                    }
                }
                refreshChannels()
                showFeedback(FeedbackType.Info, "Channel deleted.")
            }.onFailure { err ->
                showFeedback(FeedbackType.Error, err.message ?: "Failed to delete channel")
            }
        }
    }

    fun toggleMute() {
        val next = !_uiState.value.isMuted
        viewModelScope.launch {
            runCatching {
                if (_uiState.value.transmitMode == TransmitMode.PTT) voiceTransport.setMuted(next)
                else voiceTransport.setUserMuted(next)
            }
                .onFailure { err ->
                    showFeedback(FeedbackType.Error, err.message ?: "Failed to update mute state")
                }
        }
    }

    fun toggleDeafen() {
        val next = !_uiState.value.isDeafened
        viewModelScope.launch {
            runCatching { voiceTransport.setDeafened(next) }
                .onFailure { err ->
                    showFeedback(FeedbackType.Error, err.message ?: "Failed to update deafen state")
                }
        }
    }

    fun setTransmitMode(mode: TransmitMode) {
        if (_uiState.value.transmitMode == mode) return
        _uiState.update { it.copy(transmitMode = mode, isPttPressed = false) }
        viewModelScope.launch {
            if (mode == TransmitMode.PTT) {
                muteBeforePtt = _uiState.value.isMuted
                voiceTransport.setMuted(true)
            } else if (!_uiState.value.isDeafened) {
                voiceTransport.setMuted(muteBeforePtt)
            }
        }
    }

    fun setPttPressed(pressed: Boolean) {
        if (_uiState.value.transmitMode != TransmitMode.PTT) return
        if (_uiState.value.isPttPressed == pressed) return
        _uiState.update { it.copy(isPttPressed = pressed) }
        viewModelScope.launch {
            if (!_uiState.value.isDeafened) {
                voiceTransport.setMuted(!pressed)
            }
        }
    }

    /**
     * Immediately releases Push-to-Talk transmission (safe and idempotent).
     * Invoked on lifecycle pause/stop, composable dispose, or disconnect.
     */
    fun releasePtt() {
        if (!_uiState.value.isPttPressed) return
        _uiState.update { it.copy(isPttPressed = false) }
        if (_uiState.value.transmitMode == TransmitMode.PTT && !_uiState.value.isDeafened) {
            viewModelScope.launch {
                voiceTransport.setMuted(true)
            }
        }
    }

    fun setActiveTab(tab: ChannelTab) {
        _uiState.update { current ->
            val clearMentionsFor = if (tab == ChannelTab.MESSAGES && !current.isViewingDirectMessage) {
                current.currentChatChannelId
            } else {
                null
            }
            current.copy(
                activeTab = tab,
                mentionUnreadCountsByChannel = if (clearMentionsFor != null) {
                    current.mentionUnreadCountsByChannel - clearMentionsFor
                } else {
                    current.mentionUnreadCountsByChannel
                },
            )
        }
    }

    fun setNotifyChatMention(enabled: Boolean) {
        _uiState.update { it.copy(notifyChatMention = enabled) }
    }

    fun toggleDmSectionExpanded() {
        _uiState.update { it.copy(isDmSectionExpanded = !it.isDmSectionExpanded) }
    }

    fun toggleIgnoreUser(identity: String) {
        val clean = identity.trim()
        if (clean.isEmpty()) return
        val self = _uiState.value.effectiveLocalIdentity.orEmpty()
        if (self.isNotEmpty() && clean == self) return
        _uiState.update { current ->
            val nextIgnored = if (clean in current.ignoredIdentities) {
                current.ignoredIdentities - clean
            } else {
                current.ignoredIdentities + clean
            }
            current.copy(ignoredIdentities = nextIgnored)
        }
    }

    fun openDirectConversation(peerIdentity: String, displayName: String? = null) {
        val cleanPeer = peerIdentity.trim()
        if (cleanPeer.isEmpty()) return
        val self = _uiState.value.effectiveLocalIdentity.orEmpty()
        if (self.isNotEmpty() && cleanPeer == self) return
        typingComposerEmitter.stop()
        val resolvedName = displayName?.trim()?.takeIf { it.isNotEmpty() }
            ?: _uiState.value.resolvedDirectPeerDisplayName(cleanPeer)
        _uiState.update { current ->
            current.copy(
                activeDirectPeer = cleanPeer,
                activeDirectPeerDisplayName = resolvedName,
                activeTab = ChannelTab.MESSAGES,
            )
        }
        loadDirectMessages(cleanPeer)
    }

    /**
     * Closes the active 1:1 DM view and returns to the current channel without touching
     * LiveKit voice transport.
     */
    fun closeDirectConversation() {
        typingComposerEmitter.stop()
        _uiState.update { current ->
            val chId = current.currentChatChannelId
            current.copy(
                activeDirectPeer = null,
                activeDirectPeerDisplayName = null,
                mentionUnreadCountsByChannel = if (chId != null) {
                    current.mentionUnreadCountsByChannel - chId
                } else {
                    current.mentionUnreadCountsByChannel
                },
            )
        }
    }

    fun loadDirectConversations(limit: Int = 50) {
        loadDirectConversationsInternal(
            limit = limit,
            baselineMutationGeneration = directConversationsMutationGeneration,
        )
    }

    private fun loadDirectConversationsInternal(
        limit: Int = 50,
        baselineMutationGeneration: Long,
    ) {
        val client = apiClient ?: return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        val boundedLimit = limit.coerceIn(1, 100)
        viewModelScope.launch {
            try {
                val response = client.listDirectConversations(
                    bearerToken = token,
                    limit = boundedLimit,
                )
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
                val mutationChanged = directConversationsMutationGeneration != baselineMutationGeneration
                _uiState.update { current ->
                    val mergedConversations = MentionsAndDmPolicy.mergeDirectConversations(
                        existing = current.directConversations,
                        incoming = response.conversations,
                        mutationGenerationChanged = mutationChanged,
                    )
                    val nextUnreadMap = if (!mutationChanged) {
                        val map = LinkedHashMap<String, Int>(current.directUnreadCountsByPeer)
                        for (conv in mergedConversations) {
                            map[conv.peerIdentity] = if (current.activeDirectPeer == conv.peerIdentity) {
                                0
                            } else {
                                conv.unreadCount.coerceAtLeast(0)
                            }
                        }
                        map
                    } else {
                        current.directUnreadCountsByPeer
                    }
                    current.copy(
                        directConversations = mergedConversations,
                        directUnreadCountsByPeer = nextUnreadMap,
                    )
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if ((err as? MumboApiException.HttpError)?.isAccountRequired == true &&
                    isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)
                ) {
                    _uiState.update { it.copy(directMessageRequiresAccount = true) }
                }
                // Silent fail-safe; never log DM inbox, peer identities, or tokens.
            }
        }
    }

    fun addPendingImage(
        rawBytes: ByteArray,
        displayName: String,
        mimeType: String? = null,
    ) {
        if (rawBytes.isEmpty()) {
            showFeedback(FeedbackType.Error, "Selected image is empty.")
            return
        }
        val currentPending = _uiState.value.pendingAttachments
        if (currentPending.size >= AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE) {
            showFeedback(
                FeedbackType.Error,
                "Maximum ${AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE} images per message.",
            )
            return
        }
        val localId = UUID.randomUUID().toString()
        val safeName = displayName.trim().ifEmpty { "image.jpg" }
        pendingUploadSources[localId] = PendingUploadSource(
            rawBytes = rawBytes,
            displayName = safeName,
            mimeType = mimeType,
        )
        _uiState.update { current ->
            current.copy(
                pendingAttachments = current.pendingAttachments + PendingAttachment(
                    localId = localId,
                    displayName = safeName,
                    status = PendingAttachmentStatus.Compressing,
                ),
            )
        }
        startPendingAttachmentUpload(localId)
    }

    /**
     * Stages a camera-captured still JPEG (and optional companion Live Photo MP4 inside
     * `cacheDir/camera-capture/`) for upload in either Channel Chat or Direct Messages.
     * Deletes [liveVideoFile] deterministically if validation or attachment limits reject it.
     */
    fun stageCapturedPhoto(
        stillBytes: ByteArray,
        displayName: String = "IMG_${System.currentTimeMillis()}.jpg",
        mimeType: String = "image/jpeg",
        liveVideoFile: File? = null,
        isLivePhoto: Boolean = false,
        captureDir: File? = null,
    ) {
        val resolvedCaptureDir = captureDir ?: resolveCameraCaptureDir(liveVideoFile)
        if (stillBytes.isEmpty()) {
            CameraTempFilePolicy.deleteIfInsideCaptureDirectory(liveVideoFile, resolvedCaptureDir)
            showFeedback(FeedbackType.Error, "Captured photo is empty.")
            return
        }
        val currentPending = _uiState.value.pendingAttachments
        if (currentPending.size >= AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE) {
            CameraTempFilePolicy.deleteIfInsideCaptureDirectory(liveVideoFile, resolvedCaptureDir)
            showFeedback(
                FeedbackType.Error,
                "Maximum ${AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE} images per message.",
            )
            return
        }
        val validLiveFile = if (isLivePhoto &&
            CameraTempFilePolicy.isValidCompanionVideo(liveVideoFile)
        ) {
            liveVideoFile
        } else {
            CameraTempFilePolicy.deleteIfInsideCaptureDirectory(liveVideoFile, resolvedCaptureDir)
            null
        }
        val effectiveIsLivePhoto = isLivePhoto && validLiveFile != null
        val localId = UUID.randomUUID().toString()
        val safeName = displayName.trim().ifEmpty { "IMG_${System.currentTimeMillis()}.jpg" }
        val safeMime = mimeType.trim().ifEmpty { "image/jpeg" }
        pendingUploadSources[localId] = PendingUploadSource(
            rawBytes = stillBytes,
            displayName = safeName,
            mimeType = safeMime,
            liveVideoTempFile = validLiveFile,
            isLivePhoto = effectiveIsLivePhoto,
            captureDir = resolvedCaptureDir,
        )
        _uiState.update { current ->
            current.copy(
                pendingAttachments = current.pendingAttachments + PendingAttachment(
                    localId = localId,
                    displayName = safeName,
                    status = PendingAttachmentStatus.Compressing,
                    isLivePhoto = effectiveIsLivePhoto,
                    liveVideoTempPath = validLiveFile?.absolutePath,
                ),
            )
        }
        startPendingAttachmentUpload(localId)
    }

    fun removePendingAttachment(localId: String) {
        attachmentUploadJobs.remove(localId)?.cancel()
        val removed = pendingUploadSources.remove(localId)
        deletePendingLiveVideoTemp(removed)
        _uiState.update { current ->
            current.copy(
                pendingAttachments = current.pendingAttachments.filterNot { it.localId == localId },
            )
        }
    }

    fun retryPendingAttachment(localId: String) {
        val existing = _uiState.value.pendingAttachments.firstOrNull { it.localId == localId } ?: return
        if (existing.status == PendingAttachmentStatus.Ready ||
            existing.status == PendingAttachmentStatus.Compressing ||
            existing.status == PendingAttachmentStatus.Uploading
        ) {
            return
        }
        if (!pendingUploadSources.containsKey(localId)) {
            showFeedback(FeedbackType.Error, "Original image data is no longer available to retry.")
            return
        }
        updatePendingAttachment(localId) {
            it.copy(
                status = PendingAttachmentStatus.Compressing,
                errorMessage = null,
            )
        }
        startPendingAttachmentUpload(localId)
    }

    fun reportAttachmentError(message: String) {
        showFeedback(FeedbackType.Error, message.ifBlank { "Unable to load selected image." })
    }

    /** Loads the public profile shown by the profile inspector. */
    suspend fun loadUserProfile(userId: String): UserProfile {
        val client = apiClient
        val token = activeJoinToken
        if (client == null || token.isNullOrBlank()) {
            throw IllegalStateException("Join a voice channel to load this profile.")
        }
        return try {
            client.getUserProfile(token, userId)
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (err: Exception) {
            throw IllegalStateException(redactToken(err.message ?: "Unable to load profile.", token))
        }
    }

    /** Avatar bytes, or null without an avatar or an active join token. */
    suspend fun loadUserAvatar(userId: String): ByteArray? {
        val client = apiClient ?: return null
        val token = activeJoinToken?.takeIf { it.isNotBlank() } ?: return null
        return client.getUserAvatar(token, userId)
    }

    suspend fun loadAttachmentBytes(
        attachmentId: String,
        variant: AttachmentVariant = AttachmentVariant.THUMB,
    ): ByteArray {
        require(isValidAttachmentId(attachmentId)) { "Invalid attachment ID" }
        val bookmark = _uiState.value.activeBookmark
        val serverUrl = bookmark?.baseUrl.orEmpty()
        val identity = _uiState.value.effectiveLocalIdentity.orEmpty()
        if (variant == AttachmentVariant.ORIGINAL) {
            val localFile = attachmentCache.cachedOriginalFile(attachmentId)
            if (localFile != null) {
                val diskBytes = withContext(Dispatchers.IO) {
                    runCatching { localFile.readBytes() }.getOrNull()
                }
                if (diskBytes != null && diskBytes.isNotEmpty()) {
                    return diskBytes
                }
            }
        }
        val cached = attachmentCache.get(attachmentId, variant, serverUrl, identity)
        val client = apiClient
        val token = activeJoinToken
        if (client == null || token.isNullOrBlank()) {
            return cached?.bytes
                ?: throw IllegalStateException("Join a voice channel to view image attachments.")
        }
        return try {
            when (
                val result = client.downloadAttachment(
                    joinToken = token,
                    attachmentId = attachmentId,
                    variant = variant,
                    ifNoneMatch = cached?.eTag,
                )
            ) {
                is AttachmentDownloadResult.NotModified -> {
                    cached?.bytes
                        ?: throw IllegalStateException("Cached attachment missing after 304 response.")
                }

                is AttachmentDownloadResult.Data -> {
                    attachmentCache.put(
                        attachmentId = attachmentId,
                        variant = variant,
                        bytes = result.bytes,
                        mimeType = result.mimeType,
                        eTag = result.eTag,
                        serverUrl = serverUrl,
                        identity = identity,
                    )
                    if (variant == AttachmentVariant.ORIGINAL) {
                        withContext(Dispatchers.IO) {
                            attachmentCache.storeOriginalFile(
                                attachmentId = attachmentId,
                                bytes = result.bytes,
                                mimeType = result.mimeType,
                                eTag = result.eTag,
                                serverUrl = serverUrl,
                                identity = identity,
                            )
                        }
                    }
                    result.bytes
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (httpErr: MumboApiException.HttpError) {
            if (httpErr.isAttachmentExpired) {
                // Terminal 410 Gone: evict stale caches and never emit an error toast.
                attachmentCache.markExpired(attachmentId, serverUrl, identity)
            }
            throw httpErr
        } catch (netErr: MumboApiException.NetworkError) {
            cached?.bytes ?: throw netErr
        }
    }

    /**
     * Marks [attachmentId] as terminally expired (`410 Gone` / `attachment_expired`), evicting all
     * cached variants from memory and `0700`/`0600` disk cache without emitting error toasts.
     */
    fun markAttachmentExpired(attachmentId: String) {
        if (!isValidAttachmentId(attachmentId)) return
        val bookmark = _uiState.value.activeBookmark
        attachmentCache.markExpired(
            attachmentId = attachmentId,
            serverUrl = bookmark?.baseUrl.orEmpty(),
            identity = _uiState.value.effectiveLocalIdentity.orEmpty(),
        )
    }

    /**
     * Downloads (or returns cached `0600`) Live Photo companion video via `variant=live_video`.
     * Fails closed for encrypted/E2EE attachments and returns `null` on `410 Gone` (`attachment_expired`)
     * without logging DM attachment IDs, peer identities, URLs, or bearer tokens.
     */
    suspend fun loadLiveVideoFile(attachmentId: String): File? {
        if (!isValidAttachmentId(attachmentId)) return null
        if (_uiState.value.isCurrentChannelE2EE) return null
        if (_uiState.value.attachmentMetadataById[attachmentId]?.encrypted == true) return null
        if (attachmentCache.originalState(attachmentId) is OriginalDownloadState.Expired) return null

        val scope = captureScope() ?: return null
        attachmentCache.cachedLiveVideoFile(attachmentId, scope.serverKey, scope.identity)?.let {
            return it
        }
        val bytes = loadLiveVideoBytes(attachmentId, rangeHeader = null) ?: return null
        if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return null
        val mimeType = _uiState.value.attachmentMetadataById[attachmentId]?.liveVideoMimeType
            ?.takeIf { it in AttachmentUploadLimits.ALLOWED_LIVE_VIDEO_MIME_TYPES }
            ?: "video/mp4"
        return withContext(Dispatchers.IO) {
            attachmentCache.storeLiveVideoFile(
                attachmentId = attachmentId,
                bytes = bytes,
                mimeType = mimeType,
                eTag = null,
                serverUrl = scope.serverKey,
                identity = scope.identity,
            )
        }
    }

    /**
     * Fetches Live Photo companion video bytes for `variant=live_video` with optional HTTP `Range`
     * header support (`206 Partial Content`). Returns `null` on E2EE/encrypted media, `410 Gone`
     * (transitioning cache state to terminal `Expired`), or non-cancellation errors without logging.
     */
    suspend fun loadLiveVideoBytes(
        attachmentId: String,
        rangeHeader: String? = null,
    ): ByteArray? {
        if (!isValidAttachmentId(attachmentId)) return null
        if (_uiState.value.isCurrentChannelE2EE) return null
        if (_uiState.value.attachmentMetadataById[attachmentId]?.encrypted == true) return null
        if (attachmentCache.originalState(attachmentId) is OriginalDownloadState.Expired) return null

        val scope = captureScope() ?: return null
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return null
        val client = apiClient ?: return null
        return try {
            when (
                val result = client.downloadAttachment(
                    joinToken = token,
                    attachmentId = attachmentId,
                    variant = AttachmentVariant.LIVE_VIDEO,
                    ifNoneMatch = null,
                    rangeHeader = rangeHeader,
                )
            ) {
                is AttachmentDownloadResult.Data -> {
                    if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) null
                    else result.bytes
                }

                is AttachmentDownloadResult.NotModified -> null
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (httpErr: MumboApiException.HttpError) {
            if (httpErr.isAttachmentExpired) {
                attachmentCache.markExpired(attachmentId, scope.serverKey, scope.identity)
            }
            null
        } catch (_: Throwable) {
            null
        }
    }

    fun originalDownloadState(attachmentId: String): OriginalDownloadState =
        attachmentCache.originalState(attachmentId)

    fun canOpenOriginal(attachmentId: String): Boolean =
        attachmentCache.canOpenOriginal(attachmentId)

    /**
     * Enqueues bounded, deduplicated background `.original` downloads (caller supplies newest-first).
     * Passive re-renders never auto-retry failed entries.
     */
    fun enqueueEagerOriginals(attachmentIds: List<String>) {
        if (attachmentIds.isEmpty()) return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        val client = apiClient ?: return
        val validIds = attachmentIds.filter {
            isValidAttachmentId(it) &&
                attachmentCache.originalState(it) !is OriginalDownloadState.Expired
        }
        if (validIds.isEmpty()) return
        attachmentCache.enqueueEagerOriginals(
            attachmentIds = validIds,
            serverUrl = scope.serverKey,
            identity = scope.identity,
        ) { attId ->
            loadOriginalEntryForEagerQueue(attId, scope, token, client)
        }
    }

    /** Enqueues a single `.original` download when an `Idle` / LRU-evicted card is tapped. */
    fun enqueueOriginalDownload(attachmentId: String) {
        if (!isValidAttachmentId(attachmentId)) return
        enqueueEagerOriginals(listOf(attachmentId))
    }

    /** Explicitly retries a failed (or idle) `.original` download at the front of the queue. */
    fun retryOriginalDownload(attachmentId: String) {
        if (!isValidAttachmentId(attachmentId)) return
        if (attachmentCache.originalState(attachmentId) is OriginalDownloadState.Expired) return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        val client = apiClient ?: return
        attachmentCache.retryOriginal(
            attachmentId = attachmentId,
            serverUrl = scope.serverKey,
            identity = scope.identity,
        ) { attId ->
            loadOriginalEntryForEagerQueue(attId, scope, token, client)
        }
    }

    private suspend fun loadOriginalEntryForEagerQueue(
        attachmentId: String,
        scope: SessionScope,
        token: String,
        client: MumboControlPlaneClient,
    ): AttachmentCache.CacheEntry? {
        if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) {
            throw CancellationException("Session scope invalidated")
        }
        return try {
            when (
                val result = client.downloadAttachment(
                    joinToken = token,
                    attachmentId = attachmentId,
                    variant = AttachmentVariant.ORIGINAL,
                    ifNoneMatch = null,
                )
            ) {
                is AttachmentDownloadResult.Data -> {
                    if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) {
                        throw CancellationException("Session scope invalidated")
                    }
                    AttachmentCache.CacheEntry(result.bytes, result.mimeType, result.eTag)
                }

                is AttachmentDownloadResult.NotModified -> null
            }
        } catch (httpErr: MumboApiException.HttpError) {
            if (httpErr.isAttachmentExpired) {
                attachmentCache.markExpired(attachmentId, scope.serverKey, scope.identity)
            }
            throw httpErr
        }
    }

    fun setLocalInputMonitorEnabled(enabled: Boolean) {
        voiceTransport.setLocalInputMonitorEnabled(enabled)
        if (!enabled) {
            _localInputMonitor.value = LocalInputMonitorState()
        }
    }

    /**
     * Prefetches `AttachmentVariant.ORIGINAL` into the scoped [attachmentCache] before launching
     * the fullscreen gallery so opening avoids two-stage flicker and aspect-ratio jumps.
     */
    suspend fun prefetchAttachmentOriginal(attachmentId: String): ByteArray? {
        if (!isValidAttachmentId(attachmentId)) return null
        val scope = captureScope() ?: return null
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return null
        val client = apiClient ?: return null
        return try {
            val entry = attachmentCache.prefetch(
                attachmentId = attachmentId,
                variant = AttachmentVariant.ORIGINAL,
                serverUrl = scope.serverKey,
                identity = scope.identity,
            ) {
                if (!isScopeValid(scope, requireJoinToken = true)) return@prefetch null
                when (
                    val result = client.downloadAttachment(
                        joinToken = token,
                        attachmentId = attachmentId,
                        variant = AttachmentVariant.ORIGINAL,
                        ifNoneMatch = null,
                    )
                ) {
                    is AttachmentDownloadResult.Data -> {
                        if (!isScopeValid(scope, requireJoinToken = true)) null
                        else AttachmentCache.CacheEntry(result.bytes, result.mimeType, result.eTag)
                    }
                    is AttachmentDownloadResult.NotModified -> null
                }
            }
            if (!isScopeValid(scope, requireJoinToken = true)) null else entry?.bytes
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (httpErr: MumboApiException.HttpError) {
            if (httpErr.isAttachmentExpired) {
                attachmentCache.markExpired(attachmentId, scope.serverKey, scope.identity)
            }
            null
        } catch (_: Throwable) {
            null
        }
    }

    fun loadChannelHistory(
        channelId: String,
        before: String? = null,
        limit: Int = 50,
    ) {
        if (channelId.isBlank()) return
        val client = apiClient ?: return
        val scope = captureScope() ?: return
        val eventSeqAtStart = eventSequenceApplied
        viewModelScope.launch {
            runCatching {
                client.listChannelMessages(
                    channelId = channelId,
                    before = before,
                    limit = limit,
                    joinToken = scope.joinToken,
                )
            }.onSuccess { response ->
                if (!isScopeValid(scope, matchJoinToken = true)) return@onSuccess
                val converted = response.messages
                    .filter { dto -> dto.scope != "direct" && dto.recipientIdentity.isNullOrBlank() }
                    .map { dto ->
                        messageDtoToUi(dto, defaultChannelId = channelId, localIdentity = scope.identity)
                    }
                val selfCursor = response.readCursor
                val incomingCursors = buildList {
                    if (selfCursor != null) add(selfCursor)
                    response.readCursors?.let { addAll(it) }
                }
                recordReportedChannelCursor(channelId, incomingCursors, scope.identity)
                val canOverwriteUnread = eventSequenceApplied == eventSeqAtStart
                _uiState.update { current ->
                    val existing = current.chatMessagesByChannel[channelId].orEmpty()
                    val merged = ReadReceiptPolicy.mergeChannelMessages(existing, converted)
                    val nextCursors = mergeChannelReadCursorsMap(
                        existing = current.channelReadCursorsByChannel,
                        channelId = channelId,
                        incoming = incomingCursors,
                    )
                    val nextUnread = if (canOverwriteUnread && selfCursor != null) {
                        current.unreadCountsByChannel + (channelId to selfCursor.unreadCount.coerceAtLeast(0))
                    } else {
                        current.unreadCountsByChannel
                    }
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (channelId to merged),
                        channelReadCursorsByChannel = nextCursors,
                        unreadCountsByChannel = nextUnread,
                    )
                }
                // Eagerly enqueue `.original` downloads newest-first on timeline load.
                val newestFirstIds = response.messages
                    .sortedByDescending { it.seq }
                    .flatMap { it.attachmentIds }
                if (newestFirstIds.isNotEmpty()) {
                    enqueueEagerOriginals(newestFirstIds)
                }
                if (canOverwriteUnread && !scope.joinToken.isNullOrBlank()) {
                    val latestServerMsg = response.messages.maxByOrNull { it.seq }
                    if (latestServerMsg != null && _uiState.value.currentChatChannelId == channelId) {
                        scheduleChannelReadCursor(channelId, latestServerMsg.id, latestServerMsg.seq)
                    }
                } else if (!scope.joinToken.isNullOrBlank() && _uiState.value.currentChatChannelId == channelId) {
                    val latestServerMsg = response.messages.maxByOrNull { it.seq }
                    if (latestServerMsg != null) {
                        scheduleChannelReadCursor(channelId, latestServerMsg.id, latestServerMsg.seq)
                    }
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                if (err is UnsupportedOperationException) return@onFailure
                if (err is MumboApiException.HttpError && (err.statusCode == 404 || err.statusCode == 405)) {
                    return@onFailure
                }
            }
        }
    }

    /**
     * Reports the latest visible sent server message in [channelId] as read when joined.
     * Safe to call on `isJoined` `false -> true` transitions or re-joining an already-selected
     * channel (idempotent via monotonic [ReadReceiptPolicy.shouldAdvance]).
     */
    fun reportLatestChannelReadIfVisible(channelId: String? = _uiState.value.currentChatChannelId) {
        val targetId = channelId?.trim()?.takeIf { it.isNotEmpty() } ?: return
        val scope = captureScope() ?: return
        if (scope.joinToken.isNullOrBlank()) return
        val latestSent = _uiState.value.chatMessagesByChannel[targetId]
            .orEmpty()
            .filter { !it.isSystem && it.deliveryState == MessageDeliveryState.SENT && it.id.isNotBlank() }
            .maxWithOrNull(compareBy<ChannelChatMessage>({ if (it.seq > 0L) it.seq else 0L }, { it.timestampEpochMs }))
            ?: return
        _uiState.update { current ->
            current.copy(
                mentionUnreadCountsByChannel = current.mentionUnreadCountsByChannel - targetId,
            )
        }
        scheduleChannelReadCursor(targetId, latestSent.id, latestSent.seq.takeIf { it > 0L })
    }

    fun refreshChannelReadCursors(channelId: String) {
        if (channelId.isBlank()) return
        val client = apiClient ?: return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        viewModelScope.launch {
            runCatching {
                client.getChannelReadCursors(channelId = channelId, bearerToken = token)
            }.onSuccess { response ->
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onSuccess
                recordReportedChannelCursor(channelId, response.readCursors, scope.identity)
                _uiState.update { current ->
                    current.copy(
                        channelReadCursorsByChannel = mergeChannelReadCursorsMap(
                            existing = current.channelReadCursorsByChannel,
                            channelId = channelId,
                            incoming = response.readCursors,
                        ),
                    )
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onFailure
            }
        }
    }

    fun scheduleChannelReadCursor(channelId: String, messageId: String, messageSeq: Long? = null) {
        if (channelId.isBlank() || messageId.isBlank()) return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        val client = apiClient ?: return
        val currentReported = lastReportedChannelCursorByChannel[channelId]
        if (!ReadReceiptPolicy.shouldAdvance(currentReported?.first, currentReported?.second, messageId, messageSeq)) {
            return
        }
        channelReadCursorJobs.remove(channelId)?.cancel()
        channelReadCursorJobs[channelId] = viewModelScope.launch {
            delay(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS)
            if (!isScopeValid(scope, requireJoinToken = true)) return@launch
            val latestReported = lastReportedChannelCursorByChannel[channelId]
            if (!ReadReceiptPolicy.shouldAdvance(latestReported?.first, latestReported?.second, messageId, messageSeq)) {
                return@launch
            }
            val eventSeqAtStart = eventSequenceApplied
            runCatching {
                client.putChannelReadCursor(
                    channelId = channelId,
                    request = SetReadCursorRequest(lastReadMessageId = messageId),
                    bearerToken = token,
                )
            }.onSuccess { cursor ->
                if (!isScopeValid(scope, requireJoinToken = true)) return@onSuccess
                val canOverwriteUnread = eventSequenceApplied == eventSeqAtStart
                // Advance eventSequenceApplied so earlier in-flight history/channel refreshes
                // cannot revert this acknowledged unread count back to a stale value.
                eventSequenceApplied += 1L
                val curReported = lastReportedChannelCursorByChannel[channelId]
                if (ReadReceiptPolicy.shouldAdvance(curReported?.first, curReported?.second, cursor.lastReadMessageId, cursor.lastReadSeq)) {
                    lastReportedChannelCursorByChannel[channelId] = cursor.lastReadMessageId to cursor.lastReadSeq
                }
                _uiState.update { current ->
                    current.copy(
                        channelReadCursorsByChannel = mergeChannelReadCursorsMap(
                            existing = current.channelReadCursorsByChannel,
                            channelId = channelId,
                            incoming = listOf(cursor),
                        ),
                        unreadCountsByChannel = if (canOverwriteUnread) {
                            current.unreadCountsByChannel + (channelId to cursor.unreadCount.coerceAtLeast(0))
                        } else {
                            current.unreadCountsByChannel
                        },
                    )
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
            }
        }
    }

    fun loadDirectMessages(peerIdentity: String, before: String? = null, limit: Int = 50) {
        val cleanPeer = peerIdentity.trim()
        if (cleanPeer.isEmpty()) return
        val client = apiClient ?: return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        val eventSeqAtStart = eventSequenceApplied
        viewModelScope.launch {
            try {
                val response = client.listDirectMessages(
                    peerIdentity = cleanPeer,
                    before = before,
                    limit = limit,
                    bearerToken = token,
                )
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
                val converted = response.messages
                    .filter { dto -> MentionsAndDmPolicy.isAuthorizedDirectMessageEvent(dto, scope.identity) }
                    .map { dto ->
                        messageDtoToUi(
                            dto = dto,
                            defaultChannelId = cleanPeer,
                            localIdentity = scope.identity,
                            forceDirect = true,
                        )
                    }
                val canOverwriteUnread = eventSequenceApplied == eventSeqAtStart
                if (canOverwriteUnread) {
                    eventSequenceApplied += 1L
                }
                _uiState.update { current ->
                    val existing = current.directMessagesByPeer[cleanPeer].orEmpty()
                    val merged = ReadReceiptPolicy.mergeChannelMessages(existing, converted)
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to merged),
                    )
                }
                applyDirectCursorState(
                    peerIdentity = cleanPeer,
                    selfCursor = response.selfCursor,
                    peerCursor = response.peerCursor,
                    canOverwriteUnread = canOverwriteUnread,
                )
                val latestServerMsg = response.messages
                    .filter { dto -> MentionsAndDmPolicy.isAuthorizedDirectMessageEvent(dto, scope.identity) }
                    .maxByOrNull { it.seq }
                if (latestServerMsg != null && _uiState.value.activeDirectPeer == cleanPeer) {
                    scheduleDirectReadCursor(cleanPeer, latestServerMsg.id, latestServerMsg.seq.takeIf { it > 0L })
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if ((err as? MumboApiException.HttpError)?.isAccountRequired == true &&
                    isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)
                ) {
                    _uiState.update { it.copy(directMessageRequiresAccount = true) }
                }
                // Silent fail-safe; never log DM bodies, peers, cursors, or receipts.
            }
        }
    }

    fun refreshDirectReadCursor(peerIdentity: String) {
        val cleanPeer = peerIdentity.trim()
        if (cleanPeer.isEmpty()) return
        val client = apiClient ?: return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        val eventSeqAtStart = eventSequenceApplied
        viewModelScope.launch {
            try {
                val response = client.getDirectReadCursor(peerIdentity = cleanPeer, bearerToken = token)
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
                val canOverwriteUnread = eventSequenceApplied == eventSeqAtStart
                if (canOverwriteUnread) {
                    eventSequenceApplied += 1L
                }
                applyDirectCursorState(
                    peerIdentity = cleanPeer,
                    selfCursor = response.selfCursor,
                    peerCursor = response.peerCursor,
                    canOverwriteUnread = canOverwriteUnread,
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Throwable) {
                // Silent fail-safe; never log DM cursors or receipts.
            }
        }
    }

    fun scheduleDirectReadCursor(peerIdentity: String, messageId: String, messageSeq: Long? = null) {
        val cleanPeer = peerIdentity.trim()
        if (cleanPeer.isEmpty() || messageId.isBlank()) return
        val client = apiClient ?: return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        val currentReported = lastReportedDirectCursorByPeer[cleanPeer]
        if (!ReadReceiptPolicy.shouldAdvance(currentReported?.first, currentReported?.second, messageId, messageSeq)) {
            return
        }
        directReadCursorJobs.remove(cleanPeer)?.cancel()
        directReadCursorJobs[cleanPeer] = viewModelScope.launch {
            delay(ReadReceiptPolicy.READ_CURSOR_DEBOUNCE_MS)
            if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
            val latestReported = lastReportedDirectCursorByPeer[cleanPeer]
            if (!ReadReceiptPolicy.shouldAdvance(latestReported?.first, latestReported?.second, messageId, messageSeq)) {
                return@launch
            }
            val eventSeqAtStart = eventSequenceApplied
            try {
                val response = client.putDirectReadCursor(
                    peerIdentity = cleanPeer,
                    request = SetReadCursorRequest(lastReadMessageId = messageId),
                    bearerToken = token,
                )
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
                val canOverwriteUnread = eventSequenceApplied == eventSeqAtStart
                if (canOverwriteUnread) {
                    eventSequenceApplied += 1L
                }
                applyDirectCursorState(
                    peerIdentity = cleanPeer,
                    selfCursor = response.selfCursor,
                    peerCursor = response.peerCursor,
                    canOverwriteUnread = canOverwriteUnread,
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Throwable) {
                // Silent fail-safe; never log DM cursors or receipts.
            }
        }
    }

    fun sendDirectMessage(
        rawBody: String,
        mentionIdentities: List<String> = emptyList(),
        replyToId: String? = null,
    ) {
        val body = rawBody.trim()
        val cleanReplyToId = replyToId?.trim()?.takeIf { it.isNotEmpty() }
        val state = _uiState.value
        val peer = state.activeDirectPeer?.trim()?.takeIf { it.isNotEmpty() } ?: return
        val self = state.effectiveLocalIdentity.orEmpty()
        if (self.isNotEmpty() && peer == self) return
        val hasInFlight = state.pendingAttachments.any {
            it.status == PendingAttachmentStatus.Compressing ||
                it.status == PendingAttachmentStatus.Uploading
        }
        if (hasInFlight) {
            showFeedback(FeedbackType.Info, "Wait for image uploads to finish before sending.")
            return
        }
        val readyAttachments = state.pendingAttachments.filter {
            it.status == PendingAttachmentStatus.Ready && !it.attachmentId.isNullOrBlank()
        }
        val attachmentIds = readyAttachments
            .mapNotNull { it.attachmentId }
            .take(AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE)
        if (body.isEmpty() && attachmentIds.isEmpty()) return
        typingComposerEmitter.stop()

        // Strictly forbid mention_all on direct messages.
        val (safeMentions, _) = MentionsAndDmPolicy.extractSubmittedMentions(
            body = body,
            selectedIdentities = mentionIdentities,
            isDirectMessage = true,
        )
        val senderId = self.ifEmpty { "local" }
        val senderName = state.effectiveLocalDisplayName
        val clientMsgId = UUID.randomUUID().toString()
        val nowMs = System.currentTimeMillis()
        val nowIso = formatIsoUtc(nowMs)
        val client = apiClient
        val scope = captureScope()
        val token = scope?.joinToken?.takeIf { it.isNotBlank() }
        val hasServerSync = client != null && token != null && scope != null

        val optimisticMsg = ChannelChatMessage(
            id = clientMsgId,
            channelId = peer,
            senderId = senderId,
            senderName = senderName,
            body = body,
            timestampLabel = formatTimestamp(),
            isLocal = true,
            isSystem = false,
            attachmentIds = attachmentIds,
            timestampEpochMs = nowMs,
            deliveryState = if (hasServerSync) MessageDeliveryState.SENDING else MessageDeliveryState.SENT,
            clientMsgId = clientMsgId,
            mentionIdentities = safeMentions,
            mentionAll = false,
            replyToId = cleanReplyToId,
        )
        val sentLocalIds = readyAttachments.map { it.localId }.toSet()
        sentLocalIds.forEach { id ->
            deletePendingLiveVideoTemp(pendingUploadSources.remove(id))
        }
        val preview = MentionsAndDmPolicy.formatDirectMessagePreview(body, attachmentIds.size)
        directConversationsMutationGeneration += 1L
        _uiState.update { current ->
            val updatedThread = current.directMessagesByPeer[peer].orEmpty() + optimisticMsg
            val updatedConversations = upsertDirectConversationRow(
                existing = current.directConversations,
                peerIdentity = peer,
                peerDisplayName = current.resolvedDirectPeerDisplayName(peer),
                messageId = clientMsgId,
                messageSeq = 0L,
                preview = preview,
                senderIdentity = senderId,
                createdAt = nowIso,
                incrementUnread = false,
                clearUnread = true,
            )
            current.copy(
                directMessagesByPeer = current.directMessagesByPeer + (peer to updatedThread),
                directConversations = updatedConversations,
                directUnreadCountsByPeer = current.directUnreadCountsByPeer + (peer to 0),
                pendingAttachments = current.pendingAttachments.filterNot { it.localId in sentLocalIds },
            )
        }

        if (hasServerSync && client != null && token != null && scope != null) {
            viewModelScope.launch {
                try {
                    val response = client.sendDirectMessage(
                        peerIdentity = peer,
                        request = CreateMessageRequest(
                            clientMsgId = clientMsgId,
                            senderIdentity = senderId,
                            senderDisplayName = senderName,
                            body = body,
                            format = "plain",
                            replyToId = cleanReplyToId,
                            attachmentIds = attachmentIds,
                            mentionIdentities = safeMentions,
                            mentionAll = false,
                        ),
                        bearerToken = token,
                    )
                    if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
                    val confirmed = messageDtoToUi(
                        dto = response.message,
                        defaultChannelId = peer,
                        localIdentity = scope.identity,
                        forceDirect = true,
                    ).copy(
                        isLocal = true,
                        deliveryState = MessageDeliveryState.SENT,
                        mentionAll = false,
                    )
                    directConversationsMutationGeneration += 1L
                    _uiState.update { current ->
                        val merged = ReadReceiptPolicy.mergeChannelMessages(
                            existing = current.directMessagesByPeer[peer].orEmpty(),
                            incoming = listOf(confirmed),
                        )
                        val updatedConversations = upsertDirectConversationRow(
                            existing = current.directConversations,
                            peerIdentity = peer,
                            peerDisplayName = current.resolvedDirectPeerDisplayName(peer),
                            messageId = confirmed.id,
                            messageSeq = confirmed.seq,
                            preview = MentionsAndDmPolicy.formatDirectMessagePreview(
                                confirmed.body,
                                confirmed.attachmentIds.size,
                            ),
                            senderIdentity = confirmed.senderId,
                            createdAt = response.message.createdAt.ifBlank { nowIso },
                            incrementUnread = false,
                            clearUnread = true,
                        )
                        current.copy(
                            directMessagesByPeer = current.directMessagesByPeer + (peer to merged),
                            directConversations = updatedConversations,
                        )
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (err: Throwable) {
                    if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
                    val isAccountRequired = (err as? MumboApiException.HttpError)?.isAccountRequired == true
                    if (isAccountRequired) {
                        _uiState.update { it.copy(directMessageRequiresAccount = true) }
                        markLocalDirectMessageState(
                            peerIdentity = peer,
                            clientMsgId = clientMsgId,
                            state = MessageDeliveryState.FAILED,
                            error = MentionsAndDmPolicy.ACCOUNT_REQUIRED_DM_ERROR,
                        )
                        showFeedback(
                            FeedbackType.Error,
                            MentionsAndDmPolicy.ACCOUNT_REQUIRED_DM_ERROR,
                            FeedbackAction.OPEN_ACCOUNT_AUTH,
                            "Sign In",
                        )
                    } else {
                        // Generic non-leaky error string: never log or surface DM bodies/peers/tokens.
                        markLocalDirectMessageState(
                            peerIdentity = peer,
                            clientMsgId = clientMsgId,
                            state = MessageDeliveryState.FAILED,
                            error = MentionsAndDmPolicy.GENERIC_DM_SEND_ERROR,
                        )
                        showFeedback(FeedbackType.Error, MentionsAndDmPolicy.GENERIC_DM_SEND_ERROR)
                    }
                }
            }
        }
    }

    fun editChannelMessage(
        channelId: String,
        messageId: String,
        rawBody: String,
        mentionIdentities: List<String> = emptyList(),
        mentionAll: Boolean = false,
        onResult: ((success: Boolean, isDeletedConflict: Boolean) -> Unit)? = null,
    ) {
        val cleanChannelId = channelId.trim()
        val cleanMessageId = messageId.trim()
        val body = rawBody.trim()
        if (cleanChannelId.isEmpty() || cleanMessageId.isEmpty() || body.isEmpty()) return
        val state = _uiState.value
        val localIdentity = state.effectiveLocalIdentity
        val previous = state.chatMessagesByChannel[cleanChannelId]
            ?.firstOrNull { it.id == cleanMessageId }
            ?: return
        if (!MentionsAndDmPolicy.canEditMessage(previous, localIdentity)) return
        if (!MentionsAndDmPolicy.shouldSubmitMessageEdit(body, previous.body)) {
            onResult?.invoke(true, false)
            return
        }
        val (validatedMentions, validatedMentionAll) = MentionsAndDmPolicy.extractSubmittedMentions(
            body = body,
            selectedIdentities = mentionIdentities,
            isDirectMessage = false,
        )
        val optimistic = previous.copy(
            body = body,
            mentionIdentities = validatedMentions,
            mentionAll = validatedMentionAll,
        )
        _uiState.update { current ->
            val updated = current.chatMessagesByChannel[cleanChannelId].orEmpty().map { msg ->
                if (msg.id == cleanMessageId) optimistic else msg
            }
            current.copy(
                chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to updated),
            )
        }

        val client = apiClient
        val scope = captureScope()
        val token = scope?.joinToken?.takeIf { it.isNotBlank() }
        if (client == null || token == null || scope == null) {
            onResult?.invoke(true, false)
            return
        }

        viewModelScope.launch {
            val request = UpdateMessageRequest(
                body = body,
                mentionIdentities = validatedMentions,
                mentionAll = validatedMentionAll,
            )
            runCatching {
                client.updateChannelMessage(
                    channelId = cleanChannelId,
                    messageId = cleanMessageId,
                    request = request,
                    joinToken = token,
                )
            }.onSuccess { response ->
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onSuccess
                val confirmed = messageDtoToUi(
                    dto = response.message,
                    defaultChannelId = cleanChannelId,
                    localIdentity = scope.identity,
                ).copy(
                    isLocal = previous.isLocal || response.message.senderIdentity == scope.identity,
                    deliveryState = MessageDeliveryState.SENT,
                    deliveryError = null,
                )
                _uiState.update { current ->
                    val existing = current.chatMessagesByChannel[cleanChannelId].orEmpty()
                    val updated = if (existing.any { it.id == confirmed.id }) {
                        existing.map { msg -> if (msg.id == confirmed.id) confirmed else msg }
                    } else {
                        ReadReceiptPolicy.mergeChannelMessages(existing, listOf(confirmed))
                    }
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to updated),
                    )
                }
                onResult?.invoke(true, false)
            }.onFailure { err ->
                if (err is CancellationException) throw err
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onFailure
                _uiState.update { current ->
                    val existing = current.chatMessagesByChannel[cleanChannelId].orEmpty()
                    val restored = existing.map { msg ->
                        if (msg.id == cleanMessageId) previous else msg
                    }
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to restored),
                    )
                }
                val isDeletedConflict = err is MumboApiException.HttpError && err.isMessageDeleted
                val isChinese = ReadReceiptPolicy.isChineseLocale()
                if (isDeletedConflict) {
                    loadChannelHistory(cleanChannelId)
                    showFeedback(
                        FeedbackType.Error,
                        if (isChinese) "消息已删除，无法编辑。" else "Message was deleted and cannot be edited.",
                    )
                } else {
                    val safeErr = redactToken(
                        err.message ?: if (isChinese) "编辑消息失败。" else "Failed to edit message.",
                        token,
                    )
                    showFeedback(FeedbackType.Error, safeErr)
                }
                onResult?.invoke(false, isDeletedConflict)
            }
        }
    }

    fun editDirectMessage(
        peerIdentity: String,
        messageId: String,
        rawBody: String,
        mentionIdentities: List<String> = emptyList(),
        onResult: ((success: Boolean, isDeletedConflict: Boolean) -> Unit)? = null,
    ) {
        val cleanPeer = peerIdentity.trim()
        val cleanMessageId = messageId.trim()
        val body = rawBody.trim()
        if (cleanPeer.isEmpty() || cleanMessageId.isEmpty() || body.isEmpty()) return
        val state = _uiState.value
        val localIdentity = state.effectiveLocalIdentity
        val previous = state.directMessagesByPeer[cleanPeer]
            ?.firstOrNull { it.id == cleanMessageId }
            ?: return
        if (!MentionsAndDmPolicy.canEditMessage(previous, localIdentity)) return
        if (!MentionsAndDmPolicy.shouldSubmitMessageEdit(body, previous.body)) {
            onResult?.invoke(true, false)
            return
        }
        val (safeMentions, _) = MentionsAndDmPolicy.extractSubmittedMentions(
            body = body,
            selectedIdentities = mentionIdentities,
            isDirectMessage = true,
        )
        val optimistic = previous.copy(
            body = body,
            mentionIdentities = safeMentions,
            mentionAll = false,
        )
        val previousConversation = state.directConversations.firstOrNull { it.peerIdentity == cleanPeer }
        val optimisticPreview = MentionsAndDmPolicy.formatDirectMessagePreview(body, previous.attachmentIds.size)
        _uiState.update { current ->
            val updatedThread = current.directMessagesByPeer[cleanPeer].orEmpty().map { msg ->
                if (msg.id == cleanMessageId) optimistic else msg
            }
            val updatedConversations = current.directConversations.map { conv ->
                if (conv.peerIdentity == cleanPeer && conv.lastMessageId == cleanMessageId) {
                    conv.copy(lastMessagePreview = optimisticPreview)
                } else {
                    conv
                }
            }
            current.copy(
                directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to updatedThread),
                directConversations = updatedConversations,
            )
        }

        val client = apiClient
        val scope = captureScope()
        val token = scope?.joinToken?.takeIf { it.isNotBlank() }
        if (client == null || token == null || scope == null) {
            onResult?.invoke(true, false)
            return
        }

        viewModelScope.launch {
            try {
                val response = client.updateDirectMessage(
                    peerIdentity = cleanPeer,
                    messageId = cleanMessageId,
                    request = UpdateMessageRequest(
                        body = body,
                        mentionIdentities = safeMentions,
                        mentionAll = null,
                    ),
                    bearerToken = token,
                )
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
                val confirmed = messageDtoToUi(
                    dto = response.message,
                    defaultChannelId = cleanPeer,
                    localIdentity = scope.identity,
                    forceDirect = true,
                ).copy(
                    isLocal = previous.isLocal || response.message.senderIdentity == scope.identity,
                    deliveryState = MessageDeliveryState.SENT,
                    deliveryError = null,
                    mentionAll = false,
                )
                val confirmedPreview = MentionsAndDmPolicy.formatDirectMessagePreview(
                    confirmed.body,
                    confirmed.attachmentIds.size,
                )
                _uiState.update { current ->
                    val existing = current.directMessagesByPeer[cleanPeer].orEmpty()
                    val updatedThread = if (existing.any { it.id == confirmed.id }) {
                        existing.map { msg -> if (msg.id == confirmed.id) confirmed else msg }
                    } else {
                        ReadReceiptPolicy.mergeChannelMessages(existing, listOf(confirmed))
                    }
                    val updatedConversations = current.directConversations.map { conv ->
                        if (conv.peerIdentity == cleanPeer && conv.lastMessageId == confirmed.id) {
                            conv.copy(lastMessagePreview = confirmedPreview)
                        } else {
                            conv
                        }
                    }
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to updatedThread),
                        directConversations = updatedConversations,
                    )
                }
                onResult?.invoke(true, false)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@launch
                _uiState.update { current ->
                    val restoredThread = current.directMessagesByPeer[cleanPeer].orEmpty().map { msg ->
                        if (msg.id == cleanMessageId) previous else msg
                    }
                    val restoredConversations = if (previousConversation != null) {
                        current.directConversations.map { conv ->
                            if (conv.peerIdentity == cleanPeer && conv.lastMessageId == cleanMessageId) {
                                conv.copy(lastMessagePreview = previousConversation.lastMessagePreview)
                            } else {
                                conv
                            }
                        }
                    } else {
                        current.directConversations
                    }
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to restoredThread),
                        directConversations = restoredConversations,
                    )
                }
                val isDeletedConflict = err is MumboApiException.HttpError && err.isMessageDeleted
                val isChinese = ReadReceiptPolicy.isChineseLocale()
                if (isDeletedConflict) {
                    loadDirectMessages(cleanPeer)
                    showFeedback(
                        FeedbackType.Error,
                        if (isChinese) "消息已删除，无法编辑。" else "Message was deleted and cannot be edited.",
                    )
                } else {
                    // Generic non-leaky error string: never log or surface DM bodies/peers/tokens.
                    showFeedback(
                        FeedbackType.Error,
                        if (isChinese) "无法编辑私信。" else "Direct message could not be edited.",
                    )
                }
                onResult?.invoke(false, isDeletedConflict)
            }
        }
    }

    fun toggleChannelMessageReaction(
        channelId: String,
        messageId: String,
        emoji: String,
    ) {
        val cleanChannelId = channelId.trim()
        val cleanMessageId = messageId.trim()
        val cleanEmoji = emoji.trim()
        if (cleanChannelId.isEmpty() || cleanMessageId.isEmpty() || !MessageActionPolicy.isValidEmojiCandidate(cleanEmoji)) {
            return
        }
        val state = _uiState.value
        val previous = state.chatMessagesByChannel[cleanChannelId]
            ?.firstOrNull { it.id == cleanMessageId }
            ?: return
        if (!MessageActionPolicy.canReactToMessage(previous)) return
        val (optimisticReactions, shouldAdd) = MessageActionPolicy.applyOptimisticReactionToggle(
            reactions = previous.reactions,
            emoji = cleanEmoji,
        )
        if (optimisticReactions == previous.reactions) return
        _uiState.update { current ->
            val updated = current.chatMessagesByChannel[cleanChannelId].orEmpty().map { msg ->
                if (msg.id == cleanMessageId) msg.copy(reactions = optimisticReactions) else msg
            }
            current.copy(
                chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to updated),
            )
        }

        val client = apiClient
        val scope = captureScope()
        val token = scope?.joinToken?.takeIf { it.isNotBlank() }
        if (client == null || token == null || scope == null) return

        viewModelScope.launch {
            runCatching {
                if (shouldAdd) {
                    client.addChannelMessageReaction(
                        channelId = cleanChannelId,
                        messageId = cleanMessageId,
                        emoji = cleanEmoji,
                        joinToken = token,
                    )
                } else {
                    client.removeChannelMessageReaction(
                        channelId = cleanChannelId,
                        messageId = cleanMessageId,
                        emoji = cleanEmoji,
                        joinToken = token,
                    )
                }
            }.onSuccess { response ->
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onSuccess
                _uiState.update { current ->
                    val updated = current.chatMessagesByChannel[cleanChannelId].orEmpty().map { msg ->
                        if (msg.id == cleanMessageId && msg.deletedAt.isNullOrBlank()) {
                            msg.copy(reactions = response.reactions)
                        } else {
                            msg
                        }
                    }
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to updated),
                    )
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onFailure
                if (err is UnsupportedOperationException) return@onFailure
                _uiState.update { current ->
                    val restored = current.chatMessagesByChannel[cleanChannelId].orEmpty().map { msg ->
                        if (msg.id == cleanMessageId) msg.copy(reactions = previous.reactions) else msg
                    }
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to restored),
                    )
                }
                val isChinese = ReadReceiptPolicy.isChineseLocale()
                val safeErr = redactToken(
                    err.message ?: if (isChinese) "更新表情回应失败。" else "Failed to update reaction.",
                    token,
                )
                showFeedback(FeedbackType.Error, safeErr)
            }
        }
    }

    fun toggleDirectMessageReaction(
        peerIdentity: String,
        messageId: String,
        emoji: String,
    ) {
        val cleanPeer = peerIdentity.trim()
        val cleanMessageId = messageId.trim()
        val cleanEmoji = emoji.trim()
        if (cleanPeer.isEmpty() || cleanMessageId.isEmpty() || !MessageActionPolicy.isValidEmojiCandidate(cleanEmoji)) {
            return
        }
        val state = _uiState.value
        val previous = state.directMessagesByPeer[cleanPeer]
            ?.firstOrNull { it.id == cleanMessageId }
            ?: return
        if (!MessageActionPolicy.canReactToMessage(previous)) return
        val (optimisticReactions, shouldAdd) = MessageActionPolicy.applyOptimisticReactionToggle(
            reactions = previous.reactions,
            emoji = cleanEmoji,
        )
        if (optimisticReactions == previous.reactions) return
        _uiState.update { current ->
            val updated = current.directMessagesByPeer[cleanPeer].orEmpty().map { msg ->
                if (msg.id == cleanMessageId) msg.copy(reactions = optimisticReactions) else msg
            }
            current.copy(
                directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to updated),
            )
        }

        val client = apiClient
        val scope = captureScope()
        val token = scope?.joinToken?.takeIf { it.isNotBlank() }
        if (client == null || token == null || scope == null) return

        viewModelScope.launch {
            runCatching {
                if (shouldAdd) {
                    client.addDirectMessageReaction(
                        peerIdentity = cleanPeer,
                        messageId = cleanMessageId,
                        emoji = cleanEmoji,
                        bearerToken = token,
                    )
                } else {
                    client.removeDirectMessageReaction(
                        peerIdentity = cleanPeer,
                        messageId = cleanMessageId,
                        emoji = cleanEmoji,
                        bearerToken = token,
                    )
                }
            }.onSuccess { response ->
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onSuccess
                _uiState.update { current ->
                    val updated = current.directMessagesByPeer[cleanPeer].orEmpty().map { msg ->
                        if (msg.id == cleanMessageId && msg.deletedAt.isNullOrBlank()) {
                            msg.copy(reactions = response.reactions)
                        } else {
                            msg
                        }
                    }
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to updated),
                    )
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onFailure
                if (err is UnsupportedOperationException) return@onFailure
                _uiState.update { current ->
                    val restored = current.directMessagesByPeer[cleanPeer].orEmpty().map { msg ->
                        if (msg.id == cleanMessageId) msg.copy(reactions = previous.reactions) else msg
                    }
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to restored),
                    )
                }
                val isChinese = ReadReceiptPolicy.isChineseLocale()
                showFeedback(
                    FeedbackType.Error,
                    if (isChinese) "无法更新私信表情回应。" else "Direct message reaction could not be updated.",
                )
            }
        }
    }

    fun deleteChannelMessage(
        channelId: String,
        messageId: String,
    ) {
        val cleanChannelId = channelId.trim()
        val cleanMessageId = messageId.trim()
        if (cleanChannelId.isEmpty() || cleanMessageId.isEmpty()) return
        val state = _uiState.value
        val previous = state.chatMessagesByChannel[cleanChannelId]
            ?.firstOrNull { it.id == cleanMessageId }
            ?: return
        val canManage = state.channels.firstOrNull { it.id == cleanChannelId }?.myPermissions?.manageMessages == true
        if (!MessageActionPolicy.canDeleteMessage(
                message = previous,
                localIdentity = state.effectiveLocalIdentity,
                canManageChannelMessages = canManage,
                isDirectChat = false,
            )
        ) {
            return
        }
        val optimisticTombstone = previous.copy(
            body = "",
            attachmentIds = emptyList(),
            mentionIdentities = emptyList(),
            mentionAll = false,
            reactions = emptyList(),
            deletedAt = formatIsoUtc(System.currentTimeMillis()),
        )
        _uiState.update { current ->
            val updated = current.chatMessagesByChannel[cleanChannelId].orEmpty().map { msg ->
                if (msg.id == cleanMessageId) optimisticTombstone else msg
            }
            current.copy(
                chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to updated),
            )
        }

        val client = apiClient
        val scope = captureScope()
        val token = scope?.joinToken?.takeIf { it.isNotBlank() }
        if (client == null || token == null || scope == null) return

        viewModelScope.launch {
            runCatching {
                client.deleteChannelMessage(
                    channelId = cleanChannelId,
                    messageId = cleanMessageId,
                    joinToken = token,
                )
            }.onSuccess { response ->
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onSuccess
                val confirmed = messageDtoToUi(
                    dto = response.message,
                    defaultChannelId = cleanChannelId,
                    localIdentity = scope.identity,
                ).copy(
                    isLocal = previous.isLocal || response.message.senderIdentity == scope.identity,
                    deliveryState = MessageDeliveryState.SENT,
                    reactions = emptyList(),
                )
                _uiState.update { current ->
                    val existing = current.chatMessagesByChannel[cleanChannelId].orEmpty()
                    val merged = ReadReceiptPolicy.mergeChannelMessages(existing, listOf(confirmed))
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to merged),
                    )
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onFailure
                if (err is UnsupportedOperationException) return@onFailure
                _uiState.update { current ->
                    val restored = current.chatMessagesByChannel[cleanChannelId].orEmpty().map { msg ->
                        if (msg.id == cleanMessageId) previous else msg
                    }
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (cleanChannelId to restored),
                    )
                }
                val isChinese = ReadReceiptPolicy.isChineseLocale()
                val safeErr = redactToken(
                    err.message ?: if (isChinese) "删除消息失败。" else "Failed to delete message.",
                    token,
                )
                showFeedback(FeedbackType.Error, safeErr)
            }
        }
    }

    fun deleteDirectMessage(
        peerIdentity: String,
        messageId: String,
    ) {
        val cleanPeer = peerIdentity.trim()
        val cleanMessageId = messageId.trim()
        if (cleanPeer.isEmpty() || cleanMessageId.isEmpty()) return
        val state = _uiState.value
        val previous = state.directMessagesByPeer[cleanPeer]
            ?.firstOrNull { it.id == cleanMessageId }
            ?: return
        if (!MessageActionPolicy.canDeleteMessage(
                message = previous,
                localIdentity = state.effectiveLocalIdentity,
                canManageChannelMessages = false,
                isDirectChat = true,
            )
        ) {
            return
        }
        val previousConversation = state.directConversations.firstOrNull { it.peerIdentity == cleanPeer }
        val deletedPreview = MessageActionPolicy.deletedTombstoneLabel(ReadReceiptPolicy.isChineseLocale())
        val optimisticTombstone = previous.copy(
            body = "",
            attachmentIds = emptyList(),
            mentionIdentities = emptyList(),
            mentionAll = false,
            reactions = emptyList(),
            deletedAt = formatIsoUtc(System.currentTimeMillis()),
        )
        _uiState.update { current ->
            val updatedThread = current.directMessagesByPeer[cleanPeer].orEmpty().map { msg ->
                if (msg.id == cleanMessageId) optimisticTombstone else msg
            }
            val updatedConversations = current.directConversations.map { conv ->
                if (conv.peerIdentity == cleanPeer && conv.lastMessageId == cleanMessageId) {
                    conv.copy(lastMessagePreview = deletedPreview)
                } else {
                    conv
                }
            }
            current.copy(
                directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to updatedThread),
                directConversations = updatedConversations,
            )
        }

        val client = apiClient
        val scope = captureScope()
        val token = scope?.joinToken?.takeIf { it.isNotBlank() }
        if (client == null || token == null || scope == null) return

        viewModelScope.launch {
            runCatching {
                client.deleteDirectMessage(
                    peerIdentity = cleanPeer,
                    messageId = cleanMessageId,
                    bearerToken = token,
                )
            }.onSuccess { response ->
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onSuccess
                val confirmed = messageDtoToUi(
                    dto = response.message,
                    defaultChannelId = cleanPeer,
                    localIdentity = scope.identity,
                    forceDirect = true,
                ).copy(
                    isLocal = previous.isLocal || response.message.senderIdentity == scope.identity,
                    deliveryState = MessageDeliveryState.SENT,
                    reactions = emptyList(),
                )
                _uiState.update { current ->
                    val existing = current.directMessagesByPeer[cleanPeer].orEmpty()
                    val merged = ReadReceiptPolicy.mergeChannelMessages(existing, listOf(confirmed))
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to merged),
                    )
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                if (!isScopeValid(scope, requireJoinToken = true, matchJoinToken = true)) return@onFailure
                if (err is UnsupportedOperationException) return@onFailure
                _uiState.update { current ->
                    val restoredThread = current.directMessagesByPeer[cleanPeer].orEmpty().map { msg ->
                        if (msg.id == cleanMessageId) previous else msg
                    }
                    val restoredConversations = if (previousConversation != null) {
                        current.directConversations.map { conv ->
                            if (conv.peerIdentity == cleanPeer && conv.lastMessageId == cleanMessageId) {
                                conv.copy(lastMessagePreview = previousConversation.lastMessagePreview)
                            } else {
                                conv
                            }
                        }
                    } else {
                        current.directConversations
                    }
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (cleanPeer to restoredThread),
                        directConversations = restoredConversations,
                    )
                }
                val isChinese = ReadReceiptPolicy.isChineseLocale()
                showFeedback(
                    FeedbackType.Error,
                    if (isChinese) "无法删除私信。" else "Direct message could not be deleted.",
                )
            }
        }
    }

    fun sendChatMessage(
        rawBody: String,
        mentionIdentities: List<String> = emptyList(),
        mentionAll: Boolean = false,
        replyToId: String? = null,
    ) {
        val body = rawBody.trim()
        val cleanReplyToId = replyToId?.trim()?.takeIf { it.isNotEmpty() }
        val state = _uiState.value
        val hasInFlight = state.pendingAttachments.any {
            it.status == PendingAttachmentStatus.Compressing ||
                it.status == PendingAttachmentStatus.Uploading
        }
        if (hasInFlight) {
            showFeedback(FeedbackType.Info, "Wait for image uploads to finish before sending.")
            return
        }
        val readyAttachments = state.pendingAttachments.filter {
            it.status == PendingAttachmentStatus.Ready && !it.attachmentId.isNullOrBlank()
        }
        val attachmentIds = readyAttachments
            .mapNotNull { it.attachmentId }
            .take(AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE)
        if (body.isEmpty() && attachmentIds.isEmpty()) return
        typingComposerEmitter.stop()

        val channelId = state.currentChatChannelId ?: return
        val senderId = state.effectiveLocalIdentity ?: "local"
        val senderName = state.effectiveLocalDisplayName
        val clientMsgId = UUID.randomUUID().toString()
        val client = apiClient
        val token = activeJoinToken
        val hasServerSync = client != null && !token.isNullOrBlank()
        val (validatedMentions, validatedMentionAll) = MentionsAndDmPolicy.extractSubmittedMentions(
            body = body,
            selectedIdentities = mentionIdentities,
            isDirectMessage = false,
        )
        // Gate mention_all strictly on @all / @所有人 presence in body (prevents phantom @all).
        val effectiveMentionAll = validatedMentionAll
        val message = ChannelChatMessage(
            id = clientMsgId,
            channelId = channelId,
            senderId = senderId,
            senderName = senderName,
            body = body,
            timestampLabel = formatTimestamp(),
            isLocal = true,
            isSystem = false,
            attachmentIds = attachmentIds,
            timestampEpochMs = System.currentTimeMillis(),
            deliveryState = if (hasServerSync) MessageDeliveryState.SENDING else MessageDeliveryState.SENT,
            clientMsgId = clientMsgId,
            mentionIdentities = validatedMentions,
            mentionAll = effectiveMentionAll,
            replyToId = cleanReplyToId,
        )
        val sentLocalIds = readyAttachments.map { it.localId }.toSet()
        sentLocalIds.forEach { id ->
            deletePendingLiveVideoTemp(pendingUploadSources.remove(id))
        }
        _uiState.update { current ->
            val updated = current.chatMessagesByChannel[channelId].orEmpty() + message
            current.copy(
                chatMessagesByChannel = current.chatMessagesByChannel + (channelId to updated),
                pendingAttachments = current.pendingAttachments.filterNot { it.localId in sentLocalIds },
            )
        }

        val scope = captureScope()
        if (hasServerSync && client != null && token != null && scope != null) {
            viewModelScope.launch {
                runCatching {
                    client.sendChannelMessage(
                        joinToken = token,
                        channelId = channelId,
                        request = CreateMessageRequest(
                            clientMsgId = clientMsgId,
                            senderIdentity = senderId,
                            senderDisplayName = senderName,
                            body = body,
                            format = "plain",
                            replyToId = cleanReplyToId,
                            attachmentIds = attachmentIds,
                            mentionIdentities = validatedMentions,
                            mentionAll = effectiveMentionAll,
                        ),
                    )
                }.onSuccess { response ->
                    if (!isScopeValid(scope)) return@onSuccess
                    val confirmed = messageDtoToUi(
                        response.message,
                        defaultChannelId = channelId,
                        localIdentity = scope.identity,
                    ).copy(
                        isLocal = true,
                        deliveryState = MessageDeliveryState.SENT,
                    )
                    _uiState.update { current ->
                        val merged = ReadReceiptPolicy.mergeChannelMessages(
                            existing = current.chatMessagesByChannel[channelId].orEmpty(),
                            incoming = listOf(confirmed),
                        )
                        current.copy(
                            chatMessagesByChannel = current.chatMessagesByChannel + (channelId to merged),
                        )
                    }
                }.onFailure { err ->
                    if (err is CancellationException) throw err
                    if (err is UnsupportedOperationException) {
                        markLocalMessageState(channelId, clientMsgId, MessageDeliveryState.SENT, null)
                        return@onFailure
                    }
                    if (err is MumboApiException.HttpError &&
                        (err.statusCode == 404 || err.statusCode == 405)
                    ) {
                        markLocalMessageState(channelId, clientMsgId, MessageDeliveryState.SENT, null)
                        return@onFailure
                    }
                    val safeErr = redactToken(err.message ?: "Failed to sync message to server.", token)
                    markLocalMessageState(channelId, clientMsgId, MessageDeliveryState.FAILED, safeErr)
                    showFeedback(FeedbackType.Error, safeErr)
                }
            }
        }
    }

    fun updateVadDetectionMode(mode: VadDetectionMode) {
        _uiState.update { it.copy(audioSettings = it.audioSettings.copy(detectionMode = mode)) }
    }

    fun updateVadThresholds(lower: Float, upper: Float) {
        _uiState.update { current ->
            current.copy(
                audioSettings = current.audioSettings.withClampedThresholds(lower, upper),
            )
        }
    }

    fun updateSilenceHoldMs(holdMs: Int) {
        val clamped = holdMs.coerceIn(
            AudioSettingsState.MIN_SILENCE_HOLD_MS,
            AudioSettingsState.MAX_SILENCE_HOLD_MS,
        )
        _uiState.update { it.copy(audioSettings = it.audioSettings.copy(silenceHoldMs = clamped)) }
    }

    fun updateMicVolume(volume: Float) {
        val clamped = volume.coerceIn(
            AudioSettingsState.MIN_MIC_VOLUME,
            AudioSettingsState.MAX_MIC_VOLUME,
        )
        _uiState.update { it.copy(audioSettings = it.audioSettings.copy(micVolume = clamped)) }
    }

    fun setStereoInput(enabled: Boolean) {
        _uiState.update { it.copy(audioSettings = it.audioSettings.copy(stereoInput = enabled)) }
    }

    /**
     * Updates the user's persisted downlink audio mode preference (`Server Mixed (Default)` vs
     * `Direct Per-User`) and performs a live in-room hot-switch via
     * `PUT /api/v1/channels/{id}/audio-mix/preferences` without reconnecting or re-minting tokens.
     */
    fun setDownlinkAudioMode(mode: DownlinkAudioMode) {
        audioMixPreferencesStore.savePreferredDownlinkMode(mode)
        speculativeTokenEntry = null
        _uiState.update { current ->
            if (current.audioSettings.downlinkAudioMode == mode) {
                current
            } else {
                current.copy(audioSettings = current.audioSettings.copy(downlinkAudioMode = mode))
            }
        }
        audioMixCoordinator.requestModeSwitch(mode)
    }

    fun setUserVolume(userId: String, rawVolume: Float) {
        val cleanId = userId.trim()
        if (cleanId.isEmpty() || AudioMixSubscriptionRouter.isMixerServiceParticipant(cleanId)) return
        val snapped = UserAudioOverride.snapVolume(rawVolume)
        var updatedOverride = UserAudioOverride(volume = snapped)
        _uiState.update { current ->
            val existing = current.userAudioOverride(cleanId)
            val next = existing.copy(volume = snapped)
            updatedOverride = next
            val nextMap = if (next.isDefault) {
                current.userAudioOverrides - cleanId
            } else {
                current.userAudioOverrides + (cleanId to next)
            }
            current.copy(userAudioOverrides = nextMap)
        }
        persistUserAudioOverride(cleanId, updatedOverride)
        voiceTransport.setParticipantAudioPreference(
            participantId = cleanId,
            volume = updatedOverride.volume,
            isLocallyMuted = updatedOverride.isLocallyMuted,
        )
        audioMixCoordinator.setSpeakerVolume(cleanId, updatedOverride.volume)
    }

    fun setUserLocallyMuted(userId: String, muted: Boolean) {
        val cleanId = userId.trim()
        if (cleanId.isEmpty() || AudioMixSubscriptionRouter.isMixerServiceParticipant(cleanId)) return
        var updatedOverride = UserAudioOverride(isLocallyMuted = muted)
        _uiState.update { current ->
            val existing = current.userAudioOverride(cleanId)
            val next = existing.copy(isLocallyMuted = muted)
            updatedOverride = next
            val nextMap = if (next.isDefault) {
                current.userAudioOverrides - cleanId
            } else {
                current.userAudioOverrides + (cleanId to next)
            }
            current.copy(userAudioOverrides = nextMap)
        }
        persistUserAudioOverride(cleanId, updatedOverride)
        voiceTransport.setParticipantAudioPreference(
            participantId = cleanId,
            volume = updatedOverride.volume,
            isLocallyMuted = updatedOverride.isLocallyMuted,
        )
        audioMixCoordinator.setSpeakerMuted(cleanId, updatedOverride.isLocallyMuted)
    }

    fun resetUserAudio(userId: String) {
        val cleanId = userId.trim()
        if (cleanId.isEmpty()) return
        var updatedOverride = UserAudioOverride()
        _uiState.update { current ->
            val existing = current.userAudioOverride(cleanId)
            val next = existing.copy(
                volume = UserAudioOverride.DEFAULT_VOLUME,
                isLocallyMuted = false,
            )
            updatedOverride = next
            val nextMap = if (next.isDefault) {
                current.userAudioOverrides - cleanId
            } else {
                current.userAudioOverrides + (cleanId to next)
            }
            current.copy(userAudioOverrides = nextMap)
        }
        persistUserAudioOverride(cleanId, updatedOverride)
        voiceTransport.setParticipantAudioPreference(
            participantId = cleanId,
            volume = UserAudioOverride.DEFAULT_VOLUME,
            isLocallyMuted = false,
        )
        audioMixCoordinator.resetSpeakerAudio(cleanId)
    }

    /**
     * Toggles per-`(server, remote_user)` manual split-out (`Independent Track` vs `Server Mix`).
     * Persists across channels/reconnects, stays editable even while in non-E2EE `Direct Per-User`
     * mode, and enforces anti-double-audio split/re-fold sequencing when in `Mixed` mode.
     */
    fun setUserSplitTrack(userId: String, split: Boolean) {
        val cleanId = userId.trim()
        if (cleanId.isEmpty() || AudioMixSubscriptionRouter.isMixerServiceParticipant(cleanId)) return
        var updatedOverride = UserAudioOverride(isSplit = split)
        _uiState.update { current ->
            val existing = current.userAudioOverride(cleanId)
            val effectiveSplit = split || existing.hasLocalFx
            val next = existing.copy(
                isSplit = split,
                routingStatus = if (effectiveSplit || current.downlinkAudioStatus.mode == DownlinkAudioMode.Direct) {
                    UserAudioRoutingStatus.SplitLocalFx
                } else {
                    UserAudioRoutingStatus.ServerMix
                },
            )
            updatedOverride = next
            val nextMap = if (next.isDefault) {
                current.userAudioOverrides - cleanId
            } else {
                current.userAudioOverrides + (cleanId to next)
            }
            current.copy(userAudioOverrides = nextMap)
        }
        persistUserAudioOverride(cleanId, updatedOverride)
        audioMixCoordinator.setManualSplit(cleanId, split)
    }

    /**
     * Extensible per-user local FX auto-split hook: enabling local FX on [userId] automatically
     * splits that speaker out of the server mix; clearing FX automatically re-folds them when
     * manual split is off.
     */
    fun setUserLocalFxActive(userId: String, hasLocalFx: Boolean) {
        val cleanId = userId.trim()
        if (cleanId.isEmpty() || AudioMixSubscriptionRouter.isMixerServiceParticipant(cleanId)) return
        _uiState.update { current ->
            val existing = current.userAudioOverride(cleanId)
            val next = existing.copy(
                hasLocalFx = hasLocalFx,
                routingStatus = if (hasLocalFx || existing.isSplit || current.downlinkAudioStatus.mode == DownlinkAudioMode.Direct) {
                    UserAudioRoutingStatus.SplitLocalFx
                } else {
                    UserAudioRoutingStatus.ServerMix
                },
            )
            val nextMap = if (next.isDefault) {
                current.userAudioOverrides - cleanId
            } else {
                current.userAudioOverrides + (cleanId to next)
            }
            current.copy(userAudioOverrides = nextMap)
        }
        audioMixCoordinator.setUserLocalFxEnabled(cleanId, hasLocalFx)
    }

    fun resetAllServerAudioMixPreferences() {
        audioMixCoordinator.resetServerPreferences()
    }

    private fun currentPreferredDownlinkAudioMode(): DownlinkAudioMode =
        _uiState.value.audioSettings.downlinkAudioMode

    private fun persistUserAudioOverride(userId: String, override: UserAudioOverride) {
        val serverUrl = _uiState.value.activeBookmark?.baseUrl ?: return
        if (override.volume == UserAudioOverride.DEFAULT_VOLUME &&
            !override.isLocallyMuted &&
            !override.isSplit
        ) {
            audioMixPreferencesStore.clearUserAudioOverride(serverUrl, userId)
        } else {
            audioMixPreferencesStore.saveUserAudioOverride(serverUrl, userId, override)
        }
    }

    private fun mergePersistedOverridesForServer(serverUrl: String): Map<String, UserAudioOverride> {
        val persisted = audioMixPreferencesStore.loadUserAudioOverrides(serverUrl)
        val current = _uiState.value.userAudioOverrides
        val merged = LinkedHashMap<String, UserAudioOverride>(persisted)
        for ((id, cur) in current) {
            val base = merged[id]
            val combined = if (base != null) {
                base.copy(hasLocalFx = cur.hasLocalFx)
            } else if (cur.hasLocalFx) {
                cur
            } else {
                null
            }
            if (combined != null && !combined.isDefault) {
                merged[id] = combined
            }
        }
        return merged
    }

    private fun syncDownlinkAudioStatusToUiState(status: DownlinkAudioStatus) {
        _uiState.update { current ->
            val updatedOverrides = if (current.userAudioOverrides.isEmpty()) {
                current.userAudioOverrides
            } else {
                current.userAudioOverrides.mapValues { (userId, override) ->
                    val nextRoute = when {
                        status.mode == DownlinkAudioMode.Direct -> UserAudioRoutingStatus.SplitLocalFx
                        userId in status.splitIdentities -> UserAudioRoutingStatus.SplitLocalFx
                        else -> UserAudioRoutingStatus.ServerMix
                    }
                    if (override.routingStatus == nextRoute) override else override.copy(routingStatus = nextRoute)
                }
            }
            if (current.downlinkAudioStatus == status &&
                current.userAudioOverrides == updatedOverrides &&
                (current.isActiveChannelE2EE == status.isE2EEChannel || !status.isE2EEChannel)
            ) {
                current
            } else {
                current.copy(
                    downlinkAudioStatus = status,
                    userAudioOverrides = updatedOverrides,
                    isActiveChannelE2EE = if (status.isE2EEChannel) true else current.isActiveChannelE2EE,
                )
            }
        }
    }

    private fun createAudioMixServerSync(client: MumboControlPlaneClient): AudioMixServerSync =
        object : AudioMixServerSync {
            override suspend fun getPreferences(channelId: String): AudioMixPreferences? {
                val token = activeJoinToken?.trim()?.takeIf { it.isNotEmpty() }
                    ?: throw MumboApiException.HttpError(401, "unauthorized", "Missing join token")
                return client.getAudioMixPreferences(channelId = channelId, joinToken = token)
            }

            override suspend fun putPreferences(
                channelId: String,
                update: AudioMixPreferencesUpdate,
            ): AudioMixPreferences? {
                val token = activeJoinToken?.trim()?.takeIf { it.isNotEmpty() }
                    ?: throw MumboApiException.HttpError(401, "unauthorized", "Missing join token")
                return client.putAudioMixPreferences(
                    channelId = channelId,
                    joinToken = token,
                    request = update,
                )
            }

            override suspend fun deletePreferences(channelId: String): AudioMixPreferences? {
                val token = activeJoinToken?.trim()?.takeIf { it.isNotEmpty() }
                    ?: throw MumboApiException.HttpError(401, "unauthorized", "Missing join token")
                return client.deleteAudioMixPreferences(channelId = channelId, joinToken = token)
            }
        }

    private fun cancelJoinTokenRefresh() {
        joinTokenRefreshJob?.cancel()
        joinTokenRefreshJob = null
    }

    private fun resetAudioMixSessionState(
        resetServerCapabilities: Boolean = false,
        clearE2EE: Boolean = true,
    ) {
        cancelJoinTokenRefresh()
        if (clearE2EE) {
            hasPendingPreJoinE2EEConfig = false
            runCatching { voiceTransport.configureE2EE(null) }
        }
        audioMixCoordinator.setServerSync(null)
        if (resetServerCapabilities) {
            audioMixCoordinator.updateServerCapabilities(false)
        }
        audioMixCoordinator.handleRoomDisconnected()
    }

    private fun computeJoinTokenRefreshDelayMs(joinToken: JoinTokenResponse): Long? {
        val ttlSeconds = joinToken.tokenTtlSeconds?.takeIf { it > 0L } ?: return null
        val ttlMs = ttlSeconds * 1_000L
        val targetMs = (ttlMs * 4L) / 5L
        return targetMs.coerceAtLeast(MIN_JOIN_TOKEN_REFRESH_DELAY_MS)
    }

    private fun scheduleJoinTokenRefresh(
        channel: Channel,
        joinToken: JoinTokenResponse,
        expectedSwitchGen: Long,
        expectedScopeGen: Long,
        expectedAuthGen: Long,
    ) {
        cancelJoinTokenRefresh()
        val delayMs = computeJoinTokenRefreshDelayMs(joinToken) ?: return
        joinTokenRefreshJob = viewModelScope.launch {
            delay(delayMs)
            if (channelSwitchGen != expectedSwitchGen ||
                sessionScopeGeneration != expectedScopeGen ||
                authSessionGeneration != expectedAuthGen ||
                _uiState.value.activeChannelId != channel.id
            ) {
                return@launch
            }
            val refreshed = performActiveJoinTokenRefresh(
                channel = channel,
                expectedSwitchGen = expectedSwitchGen,
                expectedScopeGen = expectedScopeGen,
                expectedAuthGen = expectedAuthGen,
            )
            if (refreshed != null &&
                channelSwitchGen == expectedSwitchGen &&
                sessionScopeGeneration == expectedScopeGen &&
                authSessionGeneration == expectedAuthGen &&
                _uiState.value.activeChannelId == channel.id
            ) {
                scheduleJoinTokenRefresh(
                    channel = channel,
                    joinToken = refreshed,
                    expectedSwitchGen = expectedSwitchGen,
                    expectedScopeGen = expectedScopeGen,
                    expectedAuthGen = expectedAuthGen,
                )
            }
        }
    }

    /**
     * Refreshes the active channel's join token, ALWAYS reading the latest user
     * `preferred_audio_mix_mode` dynamically at request time (never frozen before `delay`).
     */
    internal suspend fun refreshActiveJoinTokenNow(): JoinTokenResponse? {
        val channel = _uiState.value.activeChannel ?: return null
        return performActiveJoinTokenRefresh(
            channel = channel,
            expectedSwitchGen = channelSwitchGen,
            expectedScopeGen = sessionScopeGeneration,
            expectedAuthGen = authSessionGeneration,
        )
    }

    private suspend fun performActiveJoinTokenRefresh(
        channel: Channel,
        expectedSwitchGen: Long,
        expectedScopeGen: Long,
        expectedAuthGen: Long,
    ): JoinTokenResponse? {
        val client = apiClient ?: return null
        val bookmark = _uiState.value.activeBookmark ?: return null
        val signedIn = activeAuthSession?.takeIf { it.isSignedInAccount }
        val identity = activeJoinTokenIdentity ?: signedIn?.user?.userId ?: bookmark.identity
        val displayName = signedIn?.let {
            preferredDisplayLabel(
                displayName = it.user.displayName,
                username = it.user.username,
                userId = it.user.userId,
                isGuest = false,
            )
        } ?: preferredDisplayLabel(
            displayName = bookmark.displayName,
            username = bookmark.savedUsername,
            userId = bookmark.identity,
            isGuest = true,
        )
        // CRITICAL: read the latest preference dynamically right before dispatching the refresh request.
        val latestPreferredMode = currentPreferredDownlinkAudioMode()
        val currentToken = activeJoinToken
        return try {
            val refreshed = client.refreshChannelToken(
                channelId = channel.id,
                request = RefreshTokenRequest(
                    identity = identity,
                    displayName = displayName,
                    previousToken = currentToken,
                    preferredAudioMixMode = latestPreferredMode,
                ),
                bearerToken = signedIn?.accessToken,
            )
            if (channelSwitchGen != expectedSwitchGen ||
                sessionScopeGeneration != expectedScopeGen ||
                authSessionGeneration != expectedAuthGen ||
                _uiState.value.activeChannelId != channel.id
            ) {
                return null
            }
            setActiveJoinTokenBinding(
                token = refreshed.token,
                identity = refreshed.identity.ifBlank { identity },
            )
            if (refreshed.isE2EEChannel || refreshed.audioMix?.reason == AudioMixReason.E2EE) {
                audioMixCoordinator.handleE2EEActivated()
            }
            refreshed
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Throwable) {
            null
        }
    }

    fun dismissFeedback() {
        _uiState.update { it.copy(feedback = null) }
    }

    fun selectAudioDevice(deviceId: String) {
        voiceTransport.selectAudioDevice(deviceId)
    }

    fun setForceHandleAudioRouting(enabled: Boolean) {
        voiceTransport.setForceHandleAudioRouting(enabled)
    }

    fun stopScreenShare() {
        viewModelScope.launch {
            runCatching { voiceTransport.stopScreenShare() }
                .onSuccess {
                    _uiState.value.activeChannelId?.let { refreshChannelLive(it) }
                }
                .onFailure { err ->
                    showFeedback(FeedbackType.Error, err.message ?: "Failed to stop screen share")
                }
        }
    }

    /**
     * Step 3 of Android 14+ MediaProjection flow: invokes [VoiceTransport.startScreenShare]
     * strictly after [VoiceForegroundService.screenShareGuard] recorded authorization and FGS startup.
     * On split channels, upgrades the Node B Live-Stream room token to `broadcaster` first
     * (falling back cleanly to the primary Voice room on `409 stream_not_split`).
     */
    fun startScreenShareWithGrant(permissionResultData: Intent) {
        val preset = _uiState.value.screenSharePreset
        val expectedSwitchGen = channelSwitchGen
        val expectedChannelId = _uiState.value.activeChannelId
        viewModelScope.launch {
            try {
                if (_uiState.value.isStreamRoomSplit && activeLiveTokenRole != LiveStreamTokenRole.BROADCASTER) {
                    val upgraded = ensureSplitStreamBroadcasterConnection(
                        expectedSwitchGeneration = expectedSwitchGen,
                        expectedChannelId = expectedChannelId,
                    )
                    if (expectedSwitchGen != channelSwitchGen || _uiState.value.activeChannelId != expectedChannelId) {
                        VoiceForegroundService.screenShareGuard.reset()
                        return@launch
                    }
                    if (!upgraded) {
                        // Server reported 409 stream_not_split; fall back to unsplit primary room.
                        teardownSplitStreamRoom()
                    }
                }
                val started = voiceTransport.startScreenShare(
                    permissionResultData = permissionResultData,
                    preset = preset,
                )
                if (!started) {
                    VoiceForegroundService.screenShareGuard.reset()
                    showFeedback(FeedbackType.Error, "Join a voice channel before sharing your screen.")
                } else {
                    _uiState.value.activeChannelId?.let { refreshChannelLive(it) }
                }
            } catch (cancel: CancellationException) {
                VoiceForegroundService.screenShareGuard.reset()
                throw cancel
            } catch (err: Throwable) {
                VoiceForegroundService.screenShareGuard.reset()
                val sanitized = redactToken(err.message ?: "Unable to start screen share.")
                if (_uiState.value.isStreamRoomSplit && _uiState.value.splitStreamState.status == SplitStreamStatus.FAILED) {
                    _uiState.update { it.copy(splitStreamError = sanitized) }
                }
                showFeedback(FeedbackType.Error, sanitized)
            }
        }
    }

    fun setScreenSharePreset(preset: ScreenSharePreset) {
        voiceTransport.setPreferredScreenSharePreset(preset)
        _uiState.update { it.copy(screenSharePreset = preset) }
    }

    fun onScreenShareError(message: String) {
        VoiceForegroundService.screenShareGuard.reset()
        showFeedback(FeedbackType.Error, message)
    }

    // --- LiveStage & WHIP actions ---

    fun refreshChannelLive(channelId: String? = _uiState.value.activeChannelId ?: _uiState.value.selectedChannelId) {
        val targetId = channelId?.takeIf { it.isNotBlank() } ?: return
        val client = apiClient ?: return
        val token = activeJoinToken
        viewModelScope.launch {
            runCatching {
                client.listChannelLiveStreams(channelId = targetId, bearerToken = token)
            }.onSuccess { response ->
                val activeStreams = response.streams.filter { it.isActive }
                val config = ChannelLiveConfig(
                    channelId = response.channelId,
                    roomName = response.roomName,
                    voiceNodeId = response.voiceNodeId,
                    streamNodeId = response.streamNodeId,
                    streamNodeRegion = response.streamNodeRegion,
                    streamSplit = response.streamSplit,
                    e2eeEnabled = response.e2eeEnabled,
                    whipAvailable = response.whipAvailable,
                    maxConcurrentStreams = response.maxConcurrentStreams,
                    activeCount = response.activeCount,
                )
                var removedSids = emptySet<String>()
                var autoWatchTargets = emptyList<LiveStream>()
                var resubscribeSids = emptyList<String>()
                _uiState.update { current ->
                    val previousTrackSids = current.liveStreamsByChannel[targetId].orEmpty()
                        .associate { it.streamId to it.trackSid }
                    val validIds = activeStreams.map { it.streamId }.toSet()
                    val staleSubscribed = current.subscribedStreamIds.filterNot { it in validIds }.toSet()
                    removedSids = staleSubscribed
                    val remainingSubscribed = current.subscribedStreamIds - staleSubscribed
                    resubscribeSids = activeStreams.mapNotNull { stream ->
                        val newSid = stream.trackSid?.takeIf { it.isNotBlank() }
                        val oldSid = previousTrackSids[stream.streamId]?.takeIf { it.isNotBlank() }
                        if (stream.streamId in remainingSubscribed && newSid != null && newSid != oldSid) {
                            newSid
                        } else {
                            null
                        }
                    }
                    val nextWatched = current.watchedStreamId?.takeIf { it in validIds }
                        ?: remainingSubscribed.firstOrNull()
                    if (current.autoWatchLive && current.activeChannelId == targetId && remainingSubscribed.isEmpty()) {
                        autoWatchTargets = activeStreams.take(config.safeMaxConcurrentStreams)
                    }
                    current.copy(
                        liveStreamsByChannel = current.liveStreamsByChannel + (targetId to activeStreams),
                        liveConfigByChannel = current.liveConfigByChannel + (targetId to config),
                        watchedStreamId = nextWatched,
                        subscribedStreamIds = remainingSubscribed,
                    )
                }
                unsubscribeStreams(removedSids)
                resubscribeSids.forEach { voiceTransport.setVideoTrackSubscribed(it, true) }
                autoWatchTargets.forEach { watchStream(it.streamId) }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                if (err is UnsupportedOperationException) return@onFailure
                if (err is MumboApiException.HttpError && (err.statusCode == 404 || err.statusCode == 405)) {
                    return@onFailure
                }
            }
        }
    }

    fun watchStream(streamId: String) {
        watchStreamInternal(streamId = streamId, targetChannelId = null)
    }

    /**
     * User-initiated "Watch Live" from a channel row context menu (`mobile-compact-navigation`).
     * Switches to [ChannelTab.MESSAGES], dismisses any active 1:1 DM, selects [channelId]
     * (preserving [ChannelSessionUiState.activeChannelId] when already joined), and watches
     * [streamId] (or the channel's first active stream) without silently failing when
     * [channelId] differs from [ChannelSessionUiState.activeChannelId].
     */
    fun watchStreamFromChannelRow(
        channelId: String,
        streamId: String? = null,
    ) {
        val cleanChannelId = channelId.trim()
        if (cleanChannelId.isEmpty()) return
        val current = _uiState.value
        val targetStreamId = streamId?.trim()?.takeIf { it.isNotEmpty() }
            ?: current.liveStreamsByChannel[cleanChannelId]
                ?.firstOrNull { it.isActive }
                ?.streamId
        if (current.isViewingDirectMessage || cleanChannelId != current.selectedChannelId) {
            typingComposerEmitter.stop()
        }
        _uiState.update { state ->
            val visibleChatChannelId = state.activeChannelId ?: cleanChannelId
            state.copy(
                selectedChannelId = cleanChannelId,
                activeTab = ChannelTab.MESSAGES,
                activeDirectPeer = null,
                activeDirectPeerDisplayName = null,
                mentionUnreadCountsByChannel = if (visibleChatChannelId == cleanChannelId) {
                    state.mentionUnreadCountsByChannel - cleanChannelId
                } else {
                    state.mentionUnreadCountsByChannel
                },
            )
        }
        if (targetStreamId != null) {
            watchStreamInternal(streamId = targetStreamId, targetChannelId = cleanChannelId)
        }
    }

    private fun watchStreamInternal(
        streamId: String,
        targetChannelId: String?,
    ) {
        val state = _uiState.value
        val stream = if (targetChannelId != null) {
            state.liveStreamsByChannel[targetChannelId]?.firstOrNull { it.isActive && it.streamId == streamId }
                ?: state.currentChannelLiveStreams.firstOrNull { it.streamId == streamId }
        } else {
            state.currentChannelLiveStreams.firstOrNull { it.streamId == streamId }
        } ?: return
        val maxConcurrent = state.maxConcurrentLiveStreams
        val nextSubscribed = state.subscribedStreamIds.toMutableSet()
        var evictedStreamId: String? = null
        if (streamId !in nextSubscribed && nextSubscribed.size >= maxConcurrent) {
            evictedStreamId = nextSubscribed.firstOrNull { it != state.watchedStreamId }
                ?: nextSubscribed.firstOrNull()
            evictedStreamId?.let { nextSubscribed.remove(it) }
        }
        nextSubscribed.add(streamId)

        val splitNeedsReconnect = state.isStreamRoomSplit &&
            state.splitStreamState.status != SplitStreamStatus.CONNECTED

        _uiState.update {
            it.copy(
                watchedStreamId = streamId,
                subscribedStreamIds = nextSubscribed,
            )
        }
        evictedStreamId?.let { evictedId ->
            resolveTrackSid(evictedId)?.let { sid ->
                pendingSplitVideoTrackSids.remove(sid)
                voiceTransport.setVideoTrackSubscribed(sid, false)
            }
        }
        val targetTrackSid = resolveTrackSid(stream)
        if (splitNeedsReconnect) {
            // Defer subscription until Node B connects so secondary SIDs never leak into primary Voice.
            targetTrackSid?.let { pendingSplitVideoTrackSids.add(it) }
            if (state.splitStreamState.status != SplitStreamStatus.CONNECTING) {
                retrySplitStreamConnection()
            }
        } else {
            targetTrackSid?.let { voiceTransport.setVideoTrackSubscribed(it, true) }
        }
    }

    fun stopWatchingStream(streamId: String? = _uiState.value.watchedStreamId) {
        val targetId = streamId ?: return
        val trackSid = resolveTrackSid(targetId)
        trackSid?.let { pendingSplitVideoTrackSids.remove(it) }
        var shouldReleaseIdleSplitRoom = false
        _uiState.update { current ->
            val nextSubscribed = current.subscribedStreamIds - targetId
            val nextWatched = if (current.watchedStreamId == targetId) {
                nextSubscribed.firstOrNull()
            } else {
                current.watchedStreamId
            }
            shouldReleaseIdleSplitRoom = current.isStreamRoomSplit &&
                nextSubscribed.isEmpty() &&
                !current.isScreenSharing &&
                (current.splitStreamState.isConnected || current.splitStreamState.status == SplitStreamStatus.CONNECTING)
            current.copy(
                watchedStreamId = nextWatched,
                subscribedStreamIds = nextSubscribed,
            )
        }
        trackSid?.let { voiceTransport.setVideoTrackSubscribed(it, false) }
        if (shouldReleaseIdleSplitRoom) {
            pendingSplitVideoTrackSids.clear()
            splitStreamJob?.cancel()
            splitStreamJob = null
            splitStreamGen += 1L
            activeLiveTokenRole = null
            viewModelScope.launch {
                runCatching { voiceTransport.disconnectSplitStreamRoom() }
            }
        }
    }

    /** Retries connecting the secondary Live-Stream room on Node B without disturbing primary Voice. */
    fun retrySplitStreamConnection() {
        val state = _uiState.value
        if (!state.isStreamRoomSplit) return
        val channelId = state.activeChannelId ?: return
        val voiceToken = activeJoinToken?.takeIf { it.isNotBlank() } ?: return
        _uiState.update { it.copy(splitStreamError = null) }
        scheduleSplitStreamRoomConnect(
            channelId = channelId,
            voiceToken = voiceToken,
            role = activeLiveTokenRole ?: LiveStreamTokenRole.VIEWER,
            expectedSwitchGeneration = channelSwitchGen,
        )
    }

    fun setStreamAudio(streamId: String, volume: Float, muted: Boolean) {
        val clamped = volume.coerceIn(StreamAudioOverride.MIN_VOLUME, StreamAudioOverride.MAX_VOLUME)
        _uiState.update { current ->
            current.copy(
                streamAudioOverrides = current.streamAudioOverrides + (
                    streamId to StreamAudioOverride(volume = clamped, isMuted = muted)
                    ),
            )
        }
        resolveTrackSid(streamId)?.let { sid ->
            voiceTransport.setStreamAudioVolume(sid, clamped)
            voiceTransport.setStreamAudioMuted(sid, muted)
        }
    }

    fun setStreamAudioVolume(streamId: String, volume: Float) {
        val currentMuted = _uiState.value.streamAudioOverride(streamId).isMuted
        setStreamAudio(streamId = streamId, volume = volume, muted = currentMuted)
    }

    fun setStreamAudioMuted(streamId: String, muted: Boolean) {
        val currentVolume = _uiState.value.streamAudioOverride(streamId).volume
        setStreamAudio(streamId = streamId, volume = currentVolume, muted = muted)
    }

    fun setAutoWatchLive(enabled: Boolean) {
        _uiState.update { it.copy(autoWatchLive = enabled) }
        if (enabled) {
            val state = _uiState.value
            val maxConcurrent = state.maxConcurrentLiveStreams
            state.currentChannelLiveStreams
                .take(maxConcurrent)
                .forEach { watchStream(it.streamId) }
        }
    }

    fun openGoLiveSheet(initialTab: GoLiveTab = GoLiveTab.SCREEN_SHARE) {
        _uiState.update {
            it.copy(
                showGoLiveSheet = true,
                goLiveTab = initialTab,
                goLiveError = null,
            )
        }
        _uiState.value.activeChannelId?.let { refreshChannelLive(it) }
    }

    fun setGoLiveTab(tab: GoLiveTab) {
        _uiState.update { it.copy(goLiveTab = tab, goLiveError = null) }
    }

    fun closeGoLiveSheet() {
        whipRequestGen += 1L
        wipeEphemeralWhipSession()
        _uiState.update {
            it.copy(
                showGoLiveSheet = false,
                isCreatingWhip = false,
                isStoppingWhip = false,
                goLiveError = null,
            )
        }
    }

    fun markWhipStreamKeyCopied() {
        _uiState.update { current ->
            val session = current.ephemeralWhipSession ?: return@update current
            current.copy(ephemeralWhipSession = session.copyWithCopiedFlag())
        }
    }

    fun createWhipIngress(
        title: String? = null,
        preset: LiveStreamPreset = LiveStreamPreset.BYPASS,
        password: String? = null,
    ) {
        val state = _uiState.value
        val channelId = state.activeChannelId ?: run {
            _uiState.update { it.copy(goLiveError = "Join a voice channel before creating a WHIP endpoint.") }
            return
        }
        if (state.isCurrentChannelE2EE) {
            _uiState.update {
                it.copy(
                    goLiveError = "WHIP ingest is unavailable in end-to-end encrypted channels. Use Screen Share instead.",
                )
            }
            return
        }
        val client = apiClient ?: run {
            _uiState.update { it.copy(goLiveError = "Connect to a server first.") }
            return
        }
        val token = activeJoinToken?.takeIf { it.isNotBlank() } ?: run {
            _uiState.update { it.copy(goLiveError = "Voice session authorization expired. Rejoin the channel.") }
            return
        }
        val trimmedTitle = title?.trim()?.takeIf { it.isNotEmpty() }
        if (trimmedTitle != null && trimmedTitle.codePointCount(0, trimmedTitle.length) > CreateWhipIngressRequest.MAX_TITLE_CODE_POINTS) {
            _uiState.update {
                it.copy(goLiveError = "Stream title must be at most ${CreateWhipIngressRequest.MAX_TITLE_CODE_POINTS} characters.")
            }
            return
        }

        whipRequestGen += 1L
        val reqGen = whipRequestGen
        wipeEphemeralWhipSession()
        _uiState.update {
            it.copy(
                isCreatingWhip = true,
                goLiveError = null,
            )
        }

        viewModelScope.launch {
            val cleanPassword = password?.takeIf { it.isNotEmpty() }
            try {
                val response = client.createWhipIngress(
                    channelId = channelId,
                    bearerToken = token,
                    request = CreateWhipIngressRequest(
                        title = trimmedTitle,
                        preset = preset,
                        password = cleanPassword,
                    ),
                )
                val session = EphemeralWhipSession.fromResponse(response)
                // If sheet closed, channel changed, or ViewModel cleared mid-flight, zeroize immediately.
                if (reqGen != whipRequestGen ||
                    _uiState.value.activeChannelId != channelId ||
                    !_uiState.value.showGoLiveSheet
                ) {
                    session.wipe()
                    return@launch
                }
                _uiState.update {
                    it.copy(
                        isCreatingWhip = false,
                        goLiveError = null,
                        ephemeralWhipSession = session,
                    )
                }
                refreshChannelLive(channelId)
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if (reqGen != whipRequestGen) return@launch
                val message = mapLiveStreamError(err, explicitSecrets = listOfNotNull(token, cleanPassword))
                _uiState.update {
                    it.copy(
                        isCreatingWhip = false,
                        goLiveError = message,
                    )
                }
            }
        }
    }

    fun resetWhipIngress(
        title: String? = null,
        preset: LiveStreamPreset = LiveStreamPreset.BYPASS,
        password: String? = null,
    ) {
        val existing = _uiState.value.ephemeralWhipSession
        val existingIngressId = existing?.ingressId
        val existingChannelId = existing?.channelId ?: _uiState.value.activeChannelId
        val client = apiClient
        val token = activeJoinToken
        wipeEphemeralWhipSession()
        if (existingIngressId != null && existingChannelId != null && client != null && !token.isNullOrBlank()) {
            whipRequestGen += 1L
            val reqGen = whipRequestGen
            _uiState.update { it.copy(isCreatingWhip = true, goLiveError = null) }
            viewModelScope.launch {
                runCatching {
                    client.deleteWhipIngress(
                        channelId = existingChannelId,
                        bearerToken = token,
                        ingressId = existingIngressId,
                    )
                }
                if (reqGen != whipRequestGen) return@launch
                createWhipIngress(title = title, preset = preset, password = password)
            }
        } else {
            createWhipIngress(title = title, preset = preset, password = password)
        }
    }

    fun stopWhipIngress() {
        val existing = _uiState.value.ephemeralWhipSession ?: return
        val ingressId = existing.ingressId
        val channelId = existing.channelId
        val client = apiClient
        val token = activeJoinToken
        whipRequestGen += 1L
        wipeEphemeralWhipSession()
        if (client == null || token.isNullOrBlank()) {
            return
        }
        _uiState.update { it.copy(isStoppingWhip = true, goLiveError = null) }
        viewModelScope.launch {
            runCatching {
                client.deleteWhipIngress(
                    channelId = channelId,
                    bearerToken = token,
                    ingressId = ingressId,
                )
            }.onSuccess {
                _uiState.update { it.copy(isStoppingWhip = false) }
                refreshChannelLive(channelId)
            }.onFailure { err ->
                if (err is CancellationException) throw err
                val message = mapLiveStreamError(err, explicitSecrets = listOfNotNull(token))
                _uiState.update { it.copy(isStoppingWhip = false, goLiveError = message) }
            }
        }
    }

    fun configureE2EE(config: E2EEConfig?) {
        runCatching { voiceTransport.configureE2EE(config) }
            .onSuccess {
                val isInActiveRoom = _uiState.value.activeChannelId != null ||
                    voiceTransport.state.value.connectionState is VoiceConnectionState.Connected
                if (config != null) {
                    if (isInActiveRoom) {
                        hasPendingPreJoinE2EEConfig = false
                        _uiState.update { it.copy(isActiveChannelE2EE = true) }
                        audioMixCoordinator.handleE2EEActivated()
                    } else {
                        hasPendingPreJoinE2EEConfig = true
                    }
                } else {
                    hasPendingPreJoinE2EEConfig = false
                    if (!isInActiveRoom) {
                        _uiState.update { it.copy(isActiveChannelE2EE = false) }
                    }
                }
            }
            .onFailure { err ->
                showFeedback(FeedbackType.Error, err.message ?: "Invalid E2EE configuration")
            }
    }

    fun rotateE2EEKey(): Int? = voiceTransport.rotateE2EEKey()

    override fun onCleared() {
        isServerHubForeground = false
        stopPeriodicUpdateChecks()
        updateCheckJob?.cancel()
        updateDownloadJob?.cancel()
        cancelServerStatusProbing()
        advanceSessionScope()
        cancelActiveSwitch(resetStatus = false)
        resetAudioMixSessionState(resetServerCapabilities = false)
        voiceTransport.setDownlinkAudioEventListener(null)
        stopEventSync()
        activeVoiceNodeUrl = null
        voiceTransport.setLocalInputMonitorEnabled(false)
        _localInputMonitor.value = LocalInputMonitorState()
        _speakingState.value = SpeakingState()
        clearLiveStageState(clearCatalog = true)
        clearAllReadReceiptState()
        clearAllTypingState(emitStop = false)
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        super.onCleared()
    }

    private fun startPendingAttachmentUpload(localId: String) {
        val source = pendingUploadSources[localId] ?: return
        attachmentUploadJobs.remove(localId)?.cancel()
        val job = viewModelScope.launch {
            var requestToken: String? = null
            try {
                val compressed = imageCompressor(source.rawBytes, source.displayName, source.mimeType)
                updatePendingAttachment(localId) {
                    it.copy(
                        displayName = compressed.filename,
                        status = PendingAttachmentStatus.Uploading,
                        previewBytes = compressed.previewBytes,
                        errorMessage = null,
                    )
                }
                val client = apiClient
                val token = activeJoinToken
                requestToken = token
                if (client == null || token.isNullOrBlank()) {
                    updatePendingAttachment(localId) {
                        it.copy(
                            status = PendingAttachmentStatus.Failed,
                            errorMessage = "Join a voice channel before uploading images.",
                        )
                    }
                    return@launch
                }
                val snapshotState = _uiState.value
                val targetDirectPeer = snapshotState.activeDirectPeer?.trim()?.takeIf { it.isNotEmpty() }
                val targetChannelId = if (targetDirectPeer == null) snapshotState.currentChatChannelId else null
                val uploaded = client.uploadAttachment(
                    joinToken = token,
                    bytes = compressed.bytes,
                    filename = compressed.filename,
                    mimeType = compressed.mimeType,
                    channelId = targetChannelId,
                    recipientIdentity = targetDirectPeer,
                )
                val liveFile = source.liveVideoTempFile
                var finalAttachment = uploaded
                var finalIsLivePhoto = false
                var liveWarning: String? = null
                if (source.isLivePhoto && liveFile != null) {
                    try {
                        val mp4Bytes = withContext(ioDispatcher) {
                            if (CameraTempFilePolicy.isValidCompanionVideo(liveFile)) {
                                liveFile.readBytes()
                            } else {
                                null
                            }
                        }
                        if (mp4Bytes == null || mp4Bytes.isEmpty() ||
                            mp4Bytes.size > AttachmentUploadLimits.MAX_LIVE_VIDEO_BYTES
                        ) {
                            throw IllegalArgumentException(
                                "Companion Live Photo video is invalid or exceeds size limit.",
                            )
                        }
                        val liveFilename = compressed.filename.substringBeforeLast('.', "live") + ".mp4"
                        val withLive = client.uploadAttachmentLiveVideo(
                            joinToken = token,
                            attachmentId = uploaded.id,
                            bytes = mp4Bytes,
                            filename = liveFilename,
                            mimeType = "video/mp4",
                        )
                        finalAttachment = withLive
                        finalIsLivePhoto = withLive.isLivePhoto
                        val scope = captureScope()
                        if (scope != null && !withLive.encrypted) {
                            withContext(ioDispatcher) {
                                runCatching {
                                    attachmentCache.storeLiveVideoFile(
                                        attachmentId = withLive.id,
                                        bytes = mp4Bytes,
                                        mimeType = "video/mp4",
                                        eTag = withLive.liveVideoEtag,
                                        serverUrl = scope.serverKey,
                                        identity = scope.identity,
                                    )
                                }
                            }
                        }
                    } catch (cancel: CancellationException) {
                        throw cancel
                    } catch (_: Throwable) {
                        // Partial failure: keep uploaded still Ready and sendable.
                        finalAttachment = uploaded
                        finalIsLivePhoto = false
                        liveWarning = MobileCameraCopy.livePhotoStripWarning(
                            ReadReceiptPolicy.isChineseLocale(),
                        )
                        showFeedback(FeedbackType.Info, liveWarning)
                    } finally {
                        deletePendingLiveVideoTemp(source)
                    }
                } else {
                    deletePendingLiveVideoTemp(source)
                }
                pendingUploadSources.remove(localId)
                _uiState.update { current ->
                    current.copy(
                        pendingAttachments = current.pendingAttachments.map { item ->
                            if (item.localId == localId) {
                                item.copy(
                                    status = PendingAttachmentStatus.Ready,
                                    attachmentId = finalAttachment.id,
                                    errorMessage = null,
                                    isLivePhoto = finalIsLivePhoto,
                                    liveVideoTempPath = null,
                                    livePhotoWarning = liveWarning,
                                )
                            } else {
                                item
                            }
                        },
                        attachmentMetadataById = current.attachmentMetadataById + (finalAttachment.id to finalAttachment),
                    )
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                updatePendingAttachment(localId) {
                    it.copy(
                        status = PendingAttachmentStatus.Failed,
                        errorMessage = redactToken(err.message ?: "Image upload failed.", requestToken),
                    )
                }
            } finally {
                attachmentUploadJobs.remove(localId)
            }
        }
        attachmentUploadJobs[localId] = job
    }

    private fun updatePendingAttachment(
        localId: String,
        transform: (PendingAttachment) -> PendingAttachment,
    ) {
        _uiState.update { current ->
            current.copy(
                pendingAttachments = current.pendingAttachments.map { item ->
                    if (item.localId == localId) transform(item) else item
                },
            )
        }
    }

    private fun cancelAllAttachmentUploads() {
        attachmentUploadJobs.values.forEach { it.cancel() }
        attachmentUploadJobs.clear()
        val remaining = pendingUploadSources.values.toList()
        pendingUploadSources.clear()
        remaining.forEach { deletePendingLiveVideoTemp(it) }
    }

    private fun resolveCameraCaptureDir(liveVideoFile: File?): File? =
        liveVideoFile?.parentFile?.takeIf {
            it.name == MobileCameraTokens.CAMERA_CAPTURE_DIR_NAME
        }

    private fun deletePendingLiveVideoTemp(source: PendingUploadSource?) {
        val file = source?.liveVideoTempFile ?: return
        val dir = source.captureDir ?: resolveCameraCaptureDir(file)
        CameraTempFilePolicy.deleteIfInsideCaptureDirectory(file, dir)
    }

    private fun cancelPostJoinRefresh() {
        postJoinRefreshJob?.cancel()
        postJoinRefreshJob = null
    }

    private fun schedulePostJoinRefreshes(
        channelId: String,
        expectedSwitchGen: Long,
        expectedScopeGen: Long,
        expectedAuthGen: Long,
        dmMutationGenAtJoin: Long,
    ) {
        cancelPostJoinRefresh()
        postJoinRefreshJob = viewModelScope.launch {
            try {
                delay(POST_JOIN_REFRESH_DELAY_MS)
                if (
                    expectedSwitchGen != channelSwitchGen ||
                    expectedScopeGen != sessionScopeGeneration ||
                    expectedAuthGen != authSessionGeneration ||
                    _uiState.value.activeChannelId != channelId
                ) {
                    return@launch
                }
                refreshChannelReadCursors(channelId)
                reportLatestChannelReadIfVisible(channelId)
                loadDirectConversationsInternal(baselineMutationGeneration = dmMutationGenAtJoin)
                refreshChannels()
                refreshChannelLive(channelId)
            } finally {
                if (expectedSwitchGen == channelSwitchGen) {
                    postJoinRefreshJob = null
                }
            }
        }
    }

    private fun setChannelSwitchStatus(next: ChannelSwitchStatus) {
        val nextState = ChannelSwitchUiState(next)
        if (_channelSwitchState.value != nextState) {
            _channelSwitchState.value = nextState
        }
    }

    private fun updateChannelSwitchStatus(transform: (ChannelSwitchStatus) -> ChannelSwitchStatus) {
        _channelSwitchState.update { current ->
            val next = transform(current.status)
            if (next == current.status) current else ChannelSwitchUiState(next)
        }
    }

    private fun mergeTransportSwitchTimingIfReady(snapshot: VoiceSessionSnapshot) {
        val transportTiming = snapshot.switchStatus.timing ?: return
        if (snapshot.switchStatus.phase != ChannelSwitchPhase.READY) return
        updateChannelSwitchStatus { current ->
            val currentTiming = current.timing
            if (current.phase == ChannelSwitchPhase.IDLE && currentTiming != null) {
                val merged = mergeJoinTiming(
                    tokenTiming = currentTiming,
                    transportTiming = transportTiming,
                    fallbackTimeToEnterMs = currentTiming.timeToEnterMs,
                )
                if (merged == currentTiming) current else current.copy(timing = merged)
            } else {
                current
            }
        }
    }

    private fun cancelActiveSwitch(resetStatus: Boolean = true) {
        channelSwitchGen += 1L
        val nextGen = channelSwitchGen
        channelSwitchJob?.cancel()
        channelSwitchJob = null
        cancelJoinTokenRefresh()
        cancelPostJoinRefresh()
        voiceTransport.cancelChannelSwitch()
        if (resetStatus) {
            setChannelSwitchStatus(ChannelSwitchStatus(generation = nextGen))
        }
    }

    private fun clearSensitiveAttachmentState() {
        clearActiveJoinTokenBinding()
        attachmentCache.clear()
        SharedBitmapCacheRegistry.clearAll()
    }

    private fun updateLocalInputMonitor(level: Float, dbfs: Float) {
        val safeLevel = if (level.isFinite()) level.coerceIn(0f, 1f) else 0f
        val safeDbfs = if (dbfs.isFinite()) dbfs.coerceIn(-60f, 0f) else -60f
        val next = LocalInputMonitorState(level = safeLevel, dbfs = safeDbfs)
        if (_localInputMonitor.value != next) {
            _localInputMonitor.value = next
        }
    }

    private fun updateSpeakingState(participants: List<VoiceParticipant>, localIdentity: String?) {
        val activeIds = buildSet {
            for (participant in participants) {
                if (participant.talkingState == TalkingState.Talking) {
                    add(participant.id)
                }
            }
        }
        val cleanLocal = localIdentity?.trim()
        val isLocal = !cleanLocal.isNullOrEmpty() && cleanLocal in activeIds
        val next = SpeakingState(
            activeSpeakerIds = activeIds,
            isLocalSpeaking = isLocal,
        )
        if (_speakingState.value != next) {
            _speakingState.value = next
        }
    }

    private fun normalizeSnapshotForUiState(snapshot: VoiceSessionSnapshot): VoiceSessionSnapshot {
        val needsParticipantNormalize = snapshot.participants.any { it.talkingState != TalkingState.Passive }
        val needsSwitchNormalize = snapshot.switchStatus != DEFAULT_CHANNEL_SWITCH_STATUS
        return if (
            snapshot.localInputMonitorLevel == 0f &&
            snapshot.localInputMonitorDbfs == -60f &&
            !needsParticipantNormalize &&
            !needsSwitchNormalize
        ) {
            snapshot
        } else {
            snapshot.copy(
                localInputMonitorLevel = 0f,
                localInputMonitorDbfs = -60f,
                participants = if (needsParticipantNormalize) {
                    snapshot.participants.map { p ->
                        if (p.talkingState == TalkingState.Passive) p else p.copy(talkingState = TalkingState.Passive)
                    }
                } else {
                    snapshot.participants
                },
                switchStatus = if (needsSwitchNormalize) DEFAULT_CHANNEL_SWITCH_STATUS else snapshot.switchStatus,
            )
        }
    }

    private fun wipeEphemeralWhipSession() {
        _uiState.value.ephemeralWhipSession?.wipe()
        _uiState.update { it.copy(ephemeralWhipSession = null) }
    }

    private fun clearLiveStageState(clearCatalog: Boolean, teardownSplit: Boolean = true) {
        whipRequestGen += 1L
        pendingSplitVideoTrackSids.clear()
        if (teardownSplit) {
            clearSplitStreamSessionState()
            viewModelScope.launch {
                runCatching { voiceTransport.disconnectSplitStreamRoom() }
            }
        }
        val subscribedSnapshot = _uiState.value.subscribedStreamIds
        _uiState.value.ephemeralWhipSession?.wipe()
        unsubscribeStreams(subscribedSnapshot)
        _uiState.update { current ->
            current.copy(
                watchedStreamId = null,
                subscribedStreamIds = emptySet(),
                streamAudioOverrides = emptyMap(),
                showGoLiveSheet = false,
                isCreatingWhip = false,
                isStoppingWhip = false,
                goLiveError = null,
                ephemeralWhipSession = null,
                liveStreamsByChannel = if (clearCatalog) emptyMap() else current.liveStreamsByChannel,
                liveConfigByChannel = if (clearCatalog) emptyMap() else current.liveConfigByChannel,
            )
        }
    }

    private fun scheduleSplitStreamRoomConnect(
        channelId: String,
        voiceToken: String,
        role: LiveStreamTokenRole,
        expectedSwitchGeneration: Long,
    ) {
        splitStreamJob?.cancel()
        splitStreamGen += 1L
        val expectedSplitGen = splitStreamGen
        _uiState.update { current ->
            current.copy(
                splitStreamError = null,
                splitStreamState = SplitStreamRoomState(
                    status = SplitStreamStatus.CONNECTING,
                    streamNodeId = current.activeStreamNodeId,
                    streamNodeRegion = current.activeStreamNodeRegion,
                    liveRoomName = current.activeLiveRoomName,
                ),
            )
        }
        splitStreamJob = viewModelScope.launch {
            connectSplitStreamRoomNow(
                channelId = channelId,
                voiceToken = voiceToken,
                role = role,
                expectedSwitchGeneration = expectedSwitchGeneration,
                expectedSplitGeneration = expectedSplitGen,
            )
        }
    }

    private suspend fun connectSplitStreamRoomNow(
        channelId: String,
        voiceToken: String,
        role: LiveStreamTokenRole,
        expectedSwitchGeneration: Long,
        expectedSplitGeneration: Long,
    ) {
        val client = apiClient ?: return
        try {
            val liveToken = client.requestLiveStreamToken(
                channelId = channelId,
                bearerToken = voiceToken,
                request = LiveStreamTokenRequest(role = role),
            )
            if (!isSplitConnectStillValid(expectedSwitchGeneration, expectedSplitGeneration, channelId)) {
                return
            }
            _uiState.update { current ->
                current.copy(
                    activeStreamNodeId = liveToken.streamNodeId,
                    activeStreamNodeRegion = liveToken.streamNodeRegion,
                    activeLiveRoomName = liveToken.roomName,
                )
            }
            voiceTransport.connectSplitStreamRoom(liveToken)
            if (!isSplitConnectStillValid(expectedSwitchGeneration, expectedSplitGeneration, channelId)) {
                runCatching { voiceTransport.disconnectSplitStreamRoom() }
                return
            }
            activeLiveTokenRole = liveToken.role
            _uiState.update { current ->
                current.copy(
                    splitStreamError = null,
                    splitStreamState = voiceTransport.state.value.splitStreamState,
                )
            }
            flushPendingSplitVideoSubscriptions()
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (err: MumboApiException.HttpError) {
            if (err.isStreamNotSplit) {
                if (expectedSwitchGeneration == channelSwitchGen && expectedSplitGeneration == splitStreamGen) {
                    teardownSplitStreamRoom()
                }
                return
            }
            if (!isSplitConnectStillValid(expectedSwitchGeneration, expectedSplitGeneration, channelId)) {
                return
            }
            runCatching { voiceTransport.disconnectSplitStreamRoom() }
            val safeError = redactToken(err.detailMessage.ifBlank { err.message ?: "Live-Stream node unavailable." }, voiceToken)
            _uiState.update { current ->
                current.copy(
                    splitStreamError = safeError,
                    splitStreamState = SplitStreamRoomState(
                        status = SplitStreamStatus.FAILED,
                        streamNodeId = current.activeStreamNodeId,
                        streamNodeRegion = current.activeStreamNodeRegion,
                        liveRoomName = current.activeLiveRoomName,
                        errorMessage = safeError,
                    ),
                )
            }
        } catch (err: Throwable) {
            if (!isSplitConnectStillValid(expectedSwitchGeneration, expectedSplitGeneration, channelId)) {
                return
            }
            runCatching { voiceTransport.disconnectSplitStreamRoom() }
            // Volatile failure isolation: keep primary Voice connected on Node A.
            val safeError = redactToken(err.message ?: "Live-Stream node unavailable.", voiceToken)
            _uiState.update { current ->
                current.copy(
                    splitStreamError = safeError,
                    splitStreamState = SplitStreamRoomState(
                        status = SplitStreamStatus.FAILED,
                        streamNodeId = current.activeStreamNodeId,
                        streamNodeRegion = current.activeStreamNodeRegion,
                        liveRoomName = current.activeLiveRoomName,
                        errorMessage = safeError,
                    ),
                )
            }
        }
    }

    private fun flushPendingSplitVideoSubscriptions() {
        val state = _uiState.value
        val toSubscribe = linkedSetOf<String>()
        toSubscribe.addAll(pendingSplitVideoTrackSids)
        pendingSplitVideoTrackSids.clear()
        for (streamId in state.subscribedStreamIds) {
            resolveTrackSid(streamId)?.let { toSubscribe.add(it) }
        }
        toSubscribe.forEach { sid ->
            voiceTransport.setVideoTrackSubscribed(sid, true)
        }
    }

    private suspend fun ensureSplitStreamBroadcasterConnection(
        expectedSwitchGeneration: Long,
        expectedChannelId: String?,
    ): Boolean {
        val client = apiClient ?: throw IllegalStateException("Not connected to a server.")
        val channelId = expectedChannelId ?: throw IllegalStateException("Join a voice channel before sharing your screen.")
        val voiceToken = activeJoinToken?.takeIf { it.isNotBlank() }
            ?: throw IllegalStateException("Join a voice channel before sharing your screen.")
        splitStreamJob?.cancel()
        splitStreamJob = null
        splitStreamGen += 1L
        val expectedSplitGen = splitStreamGen
        return try {
            val liveToken = client.requestLiveStreamToken(
                channelId = channelId,
                bearerToken = voiceToken,
                request = LiveStreamTokenRequest(role = LiveStreamTokenRole.BROADCASTER),
            )
            if (!isSplitConnectStillValid(expectedSwitchGeneration, expectedSplitGen, channelId)) {
                throw CancellationException("Channel changed during broadcaster token upgrade")
            }
            _uiState.update { current ->
                current.copy(
                    activeStreamNodeId = liveToken.streamNodeId,
                    activeStreamNodeRegion = liveToken.streamNodeRegion,
                    activeLiveRoomName = liveToken.roomName,
                )
            }
            voiceTransport.connectSplitStreamRoom(liveToken)
            if (!isSplitConnectStillValid(expectedSwitchGeneration, expectedSplitGen, channelId) ||
                !voiceTransport.state.value.splitStreamState.isConnected
            ) {
                runCatching { voiceTransport.disconnectSplitStreamRoom() }
                throw CancellationException("Channel changed during split stream reconnect")
            }
            activeLiveTokenRole = LiveStreamTokenRole.BROADCASTER
            _uiState.update { current ->
                current.copy(
                    splitStreamError = null,
                    splitStreamState = voiceTransport.state.value.splitStreamState,
                )
            }
            flushPendingSplitVideoSubscriptions()
            true
        } catch (err: MumboApiException.HttpError) {
            if (err.isStreamNotSplit) {
                false
            } else {
                throw err
            }
        }
    }

    private fun isSplitConnectStillValid(
        expectedSwitchGeneration: Long,
        expectedSplitGeneration: Long,
        channelId: String,
    ): Boolean {
        val state = _uiState.value
        return expectedSwitchGeneration == channelSwitchGen &&
            expectedSplitGeneration == splitStreamGen &&
            state.activeChannelId == channelId &&
            state.connectionState is VoiceConnectionState.Connected
    }

    private suspend fun teardownSplitStreamRoom() {
        clearSplitStreamSessionState()
        runCatching { voiceTransport.disconnectSplitStreamRoom() }
    }

    private fun clearSplitStreamSessionState() {
        pendingSplitVideoTrackSids.clear()
        splitStreamJob?.cancel()
        splitStreamJob = null
        splitStreamGen += 1L
        activeLiveTokenRole = null
        _uiState.update { current ->
            current.copy(
                activeVoiceNodeId = null,
                activeVoiceNodeRegion = null,
                activeStreamNodeId = null,
                activeStreamNodeRegion = null,
                activeLiveRoomName = null,
                isStreamRoomSplit = false,
                splitStreamState = SplitStreamRoomState.DISCONNECTED,
                splitStreamError = null,
            )
        }
    }

    private fun unsubscribeStreams(streamIds: Set<String>) {
        if (streamIds.isEmpty()) return
        for (streamId in streamIds) {
            resolveTrackSid(streamId)?.let { sid ->
                voiceTransport.setVideoTrackSubscribed(sid, false)
            }
        }
    }

    private fun resolveTrackSid(streamId: String): String? {
        val state = _uiState.value
        val stream = state.liveStreamsByChannel.values
            .asSequence()
            .flatten()
            .firstOrNull { it.streamId == streamId }
            ?: return null
        return resolveTrackSid(stream)
    }

    private fun resolveTrackSid(stream: LiveStream): String? {
        val explicit = stream.trackSid?.takeIf { it.isNotBlank() }
        if (explicit != null) return explicit
        return _uiState.value.liveVideoTracks
            .firstOrNull { it.participantIdentity == stream.participantIdentity }
            ?.trackSid
    }

    private fun mapLiveStreamError(
        error: Throwable,
        explicitSecrets: List<String> = emptyList(),
    ): String {
        if (error is MumboApiException.HttpError) {
            return when (error.statusCode to error.code) {
                400 to "invalid_channel_id" -> "Invalid channel identifier."
                400 to "invalid_ingress_id" -> "Invalid WHIP ingress identifier."
                400 to "invalid_live_preset" -> "Unsupported WHIP quality preset. Choose Bypass, 720p30, or 1080p60."
                400 to "invalid_request" -> "Invalid live stream request. Verify your stream title (max 128 characters) and preset."
                401 to "unauthorized" -> "Voice session authorization expired. Rejoin the channel and try again."
                403 to "screen_share_forbidden" -> "You do not have permission to broadcast in this channel."
                403 to "channel_password_required" -> "Enter the channel password to create a WHIP stream key."
                403 to "invalid_channel_password" -> "Incorrect channel password. Please try again."
                403 to "forbidden" -> "You are not permitted to manage this WHIP stream."
                404 to "channel_not_found" -> "This channel is no longer available."
                404 to "ingress_not_found" -> "The WHIP stream session was already removed."
                409 to "e2ee_ingress_forbidden" -> "WHIP ingest is unavailable in end-to-end encrypted channels. Use Screen Share instead."
                409 to "live_stream_limit_reached" -> "This channel has reached its maximum number of concurrent live streams."
                502 to "ingress_error" -> "The streaming ingress service reported an error. Please try again."
                503 to "ingress_unavailable" -> "WHIP streaming is currently unavailable on this server."
                else -> redactSecrets(error.detailMessage.ifBlank { "Live stream operation failed (HTTP ${error.statusCode})." }, explicitSecrets)
            }
        }
        return redactSecrets(error.message ?: "Live stream operation failed.", explicitSecrets)
    }

    private fun redactSecrets(raw: String, explicitSecrets: List<String>): String {
        var cleaned = raw
        val currentToken = activeJoinToken?.trim()
        if (!currentToken.isNullOrEmpty()) {
            cleaned = cleaned.replace(currentToken, "<redacted>")
        }
        for (secret in explicitSecrets) {
            val trimmed = secret.trim()
            if (trimmed.isNotEmpty()) {
                cleaned = cleaned.replace(trimmed, "<redacted>")
            }
        }
        return ChannelSwitchStatus.sanitizeErrorMessage(cleaned)
    }

    private fun redactToken(raw: String, explicitToken: String? = null): String {
        var cleaned = raw
        val currentToken = activeJoinToken?.trim()
        if (!currentToken.isNullOrEmpty()) {
            cleaned = cleaned.replace(currentToken, "<redacted>")
        }
        cleaned = redactSensitiveMediaText(cleaned, explicitToken)
        return ChannelSwitchStatus.sanitizeErrorMessage(cleaned, explicitToken)
    }

    private fun startEventSync(client: MumboControlPlaneClient) {
        stopEventSync()
        val scope = captureScope() ?: return
        sseJob = viewModelScope.launch {
            try {
                client.streamEvents(
                    lastEventId = lastEventId,
                    bearerToken = scope.joinToken,
                ).collect { event ->
                    if (!isScopeValid(scope)) return@collect
                    if (MentionsAndDmPolicy.shouldAdvancePublicEventId(
                            eventType = event.type,
                            readCursorScope = event.readCursor?.scope ?: event.reaction?.scope,
                            frameId = null,
                            eventId = event.id,
                        )
                    ) {
                        lastEventId = event.id.toString()
                    }
                    applyPublicEvent(event)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Throwable) {
                if (!isScopeValid(scope)) return@launch
                _uiState.value.currentChatChannelId?.let { loadChannelHistory(it) }
                _uiState.value.activeDirectPeer?.trim()?.takeIf { it.isNotEmpty() }?.let {
                    loadDirectMessages(it)
                }
                startPollingFallback(client)
            }
        }
    }

    private fun startPollingFallback(client: MumboControlPlaneClient) {
        if (pollingJob?.isActive == true) return
        val scope = captureScope() ?: return
        pollingJob = viewModelScope.launch {
            while (isActive && apiClient === client && isScopeValid(scope)) {
                delay(PRESENCE_POLL_INTERVAL_MS)
                if (!isScopeValid(scope)) break
                val presence = runCatching { client.listPresence() }.getOrNull()
                if (presence != null && isScopeValid(scope)) {
                    _uiState.update { it.copy(presenceParticipants = presence) }
                }
                val chatChannel = _uiState.value.currentChatChannelId
                if (chatChannel != null && isScopeValid(scope)) {
                    loadChannelHistory(chatChannel)
                }
                val activePeer = _uiState.value.activeDirectPeer?.trim()?.takeIf { it.isNotEmpty() }
                if (activePeer != null && isScopeValid(scope)) {
                    loadDirectMessages(activePeer)
                }
            }
        }
    }

    private fun stopEventSync() {
        sseJob?.cancel()
        sseJob = null
        pollingJob?.cancel()
        pollingJob = null
        lastEventId = null
    }

    private fun applyPublicEvent(event: PublicEvent) {
        when (event.type) {
            PublicEvent.TYPE_CHANNEL_CREATED,
            PublicEvent.TYPE_CHANNEL_UPDATED,
            -> {
                val updated = event.channel ?: return
                _uiState.update { current ->
                    val existingIndex = current.channels.indexOfFirst { it.id == updated.id }
                    val nextChannels = if (existingIndex >= 0) {
                        current.channels.toMutableList().apply { set(existingIndex, updated) }
                    } else {
                        current.channels + updated
                    }
                    current.copy(channels = nextChannels)
                }
            }

            PublicEvent.TYPE_CHANNEL_DELETED -> {
                val deletedId = event.channelId ?: event.channel?.id ?: return
                val isDeletingActive = _uiState.value.activeChannelId == deletedId
                if (isDeletingActive) {
                    cancelActiveSwitch(resetStatus = true)
                    resetAudioMixSessionState(resetServerCapabilities = false)
                    releasePtt()
                    clearLiveStageState(clearCatalog = false)
                    clearDirectReadState()
                    cancelAllAttachmentUploads()
                    clearSensitiveAttachmentState()
                }
                channelReadCursorJobs.remove(deletedId)?.cancel()
                lastReportedChannelCursorByChannel.remove(deletedId)
                _uiState.update { current ->
                    current.copy(
                        channels = current.channels.filterNot { it.id == deletedId },
                        presenceParticipants = current.presenceParticipants.filterNot { it.channelId == deletedId },
                        liveStreamsByChannel = current.liveStreamsByChannel - deletedId,
                        liveConfigByChannel = current.liveConfigByChannel - deletedId,
                        unreadCountsByChannel = current.unreadCountsByChannel - deletedId,
                        channelReadCursorsByChannel = current.channelReadCursorsByChannel - deletedId,
                        directUnreadCountsByPeer = if (isDeletingActive) emptyMap() else current.directUnreadCountsByPeer,
                        directSelfCursorsByPeer = if (isDeletingActive) emptyMap() else current.directSelfCursorsByPeer,
                        directPeerReceiptsByPeer = if (isDeletingActive) emptyMap() else current.directPeerReceiptsByPeer,
                        directConversations = if (isDeletingActive) emptyList() else current.directConversations,
                        directMessagesByPeer = if (isDeletingActive) emptyMap() else current.directMessagesByPeer,
                        activeDirectPeer = if (isDeletingActive) null else current.activeDirectPeer,
                        activeDirectPeerDisplayName = if (isDeletingActive) null else current.activeDirectPeerDisplayName,
                        mentionUnreadCountsByChannel = current.mentionUnreadCountsByChannel - deletedId,
                        activeChannelId = if (isDeletingActive) null else current.activeChannelId,
                        isActiveChannelE2EE = if (isDeletingActive) false else current.isActiveChannelE2EE,
                        downlinkAudioStatus = if (isDeletingActive) audioMixCoordinator.currentStatus else current.downlinkAudioStatus,
                        mediaQoS = if (isDeletingActive) null else current.mediaQoS,
                        pendingAttachments = if (isDeletingActive) emptyList() else current.pendingAttachments,
                    )
                }
                if (isDeletingActive) {
                    apiClient?.let { startEventSync(it) }
                    viewModelScope.launch {
                        runCatching { voiceTransport.disconnect() }
                    }
                }
            }

            PublicEvent.TYPE_PRESENCE_UPDATED -> {
                val rawParticipants = event.participants ?: return
                val nextParticipants = rawParticipants.filterNot {
                    AudioMixSubscriptionRouter.isMixerServiceParticipant(
                        identity = it.identity,
                        mixerIdentity = _uiState.value.downlinkAudioStatus.mixerIdentity,
                    )
                }
                eventSequenceApplied += 1L
                val targetChannelId = event.channelId
                _uiState.update { current ->
                    val merged = if (targetChannelId.isNullOrBlank()) {
                        nextParticipants
                    } else {
                        current.presenceParticipants.filterNot { it.channelId == targetChannelId } + nextParticipants
                    }
                    current.copy(presenceParticipants = merged)
                }
            }

            PublicEvent.TYPE_MESSAGE_CREATED -> {
                val dto = event.message ?: return
                if (dto.scope == "direct" || !dto.recipientIdentity.isNullOrBlank()) return
                eventSequenceApplied += 1L
                val targetChannelId = event.channelId?.takeIf { it.isNotBlank() }
                    ?: dto.channelId.ifBlank { _uiState.value.currentChatChannelId ?: return }
                val localIdentity = _uiState.value.effectiveLocalIdentity
                val converted = messageDtoToUi(dto, defaultChannelId = targetChannelId, localIdentity = localIdentity)
                val isFromSelf = !localIdentity.isNullOrBlank() && dto.senderIdentity == localIdentity
                val isCurrentlyViewed = _uiState.value.currentChatChannelId == targetChannelId &&
                    _uiState.value.activeTab == ChannelTab.MESSAGES &&
                    !_uiState.value.isViewingDirectMessage
                var shouldAlertMention = false
                _uiState.update { current ->
                    val existing = current.chatMessagesByChannel[targetChannelId].orEmpty()
                    val alreadyPresent = existing.any {
                        it.id == converted.id ||
                            (converted.clientMsgId.isNotBlank() &&
                                (it.clientMsgId == converted.clientMsgId || it.id == converted.clientMsgId))
                    }
                    val merged = ReadReceiptPolicy.mergeChannelMessages(existing, listOf(converted))
                    val nextUnread = if (!alreadyPresent && !isFromSelf && !isCurrentlyViewed) {
                        val prevCount = current.unreadCountsByChannel[targetChannelId] ?: 0
                        current.unreadCountsByChannel + (targetChannelId to (prevCount + 1))
                    } else {
                        current.unreadCountsByChannel
                    }
                    val isMentionForSelf = !alreadyPresent &&
                        MentionsAndDmPolicy.isMessageMentioningUser(
                            message = converted,
                            localIdentity = localIdentity,
                            ignoredIdentities = current.ignoredIdentities,
                            isDirectMessage = false,
                        )
                    val nextMentionUnread = if (isMentionForSelf && !isCurrentlyViewed) {
                        val prevMentions = current.mentionUnreadCountsByChannel[targetChannelId] ?: 0
                        current.mentionUnreadCountsByChannel + (targetChannelId to (prevMentions + 1))
                    } else {
                        current.mentionUnreadCountsByChannel
                    }
                    if (isMentionForSelf && !isCurrentlyViewed && current.notifyChatMention) {
                        shouldAlertMention = true
                    }
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (targetChannelId to merged),
                        unreadCountsByChannel = nextUnread,
                        mentionUnreadCountsByChannel = nextMentionUnread,
                    )
                }
                if (converted.attachmentIds.isNotEmpty()) {
                    enqueueEagerOriginals(converted.attachmentIds)
                }
                if (typingTracker.clearSenderOnChannelMessage(targetChannelId, dto.senderIdentity)) {
                    syncTypingState()
                }
                if (isCurrentlyViewed && !isFromSelf && !activeJoinToken.isNullOrBlank()) {
                    scheduleChannelReadCursor(targetChannelId, converted.id, converted.seq)
                }
                if (shouldAlertMention) {
                    val channelLabel = _uiState.value.channels.firstOrNull { it.id == targetChannelId }?.name
                    val mentionLabel = if (!channelLabel.isNullOrBlank()) {
                        "${converted.senderName} mentioned you in #$channelLabel"
                    } else {
                        "${converted.senderName} mentioned you"
                    }
                    showFeedback(FeedbackType.Info, mentionLabel)
                }
            }

            PublicEvent.TYPE_MESSAGE_UPDATED,
            PublicEvent.TYPE_MESSAGE_EDITED,
            PublicEvent.TYPE_MESSAGE_DELETED,
            -> {
                val dto = event.message ?: return
                if (dto.scope == "direct" || !dto.recipientIdentity.isNullOrBlank()) return
                val targetChannelId = event.channelId?.takeIf { it.isNotBlank() }
                    ?: dto.channelId.ifBlank { _uiState.value.currentChatChannelId ?: return }
                val localIdentity = _uiState.value.effectiveLocalIdentity
                val converted = messageDtoToUi(dto, defaultChannelId = targetChannelId, localIdentity = localIdentity)
                _uiState.update { current ->
                    val existing = current.chatMessagesByChannel[targetChannelId].orEmpty()
                    val alreadyPresent = existing.any {
                        it.id == converted.id ||
                            (converted.clientMsgId.isNotBlank() &&
                                (it.clientMsgId == converted.clientMsgId || it.id == converted.clientMsgId))
                    }
                    if (!alreadyPresent) return@update current
                    val merged = ReadReceiptPolicy.mergeChannelMessages(existing, listOf(converted))
                    current.copy(
                        chatMessagesByChannel = current.chatMessagesByChannel + (targetChannelId to merged),
                    )
                }
            }

            PublicEvent.TYPE_DIRECT_MESSAGE_UPDATED,
            PublicEvent.TYPE_DIRECT_MESSAGE_EDITED,
            PublicEvent.TYPE_DIRECT_MESSAGE_DELETED,
            -> {
                val dto = event.message ?: return
                val localIdentity = _uiState.value.effectiveLocalIdentity
                // Fail closed: silently drop unauthorized third-party events without logging.
                val peerIdentity = MentionsAndDmPolicy.resolveDirectPeerIdentity(dto, localIdentity) ?: return
                val converted = messageDtoToUi(
                    dto = dto,
                    defaultChannelId = peerIdentity,
                    localIdentity = localIdentity,
                    forceDirect = true,
                )
                val isDeleted = !converted.deletedAt.isNullOrBlank()
                val preview = if (isDeleted) {
                    MessageActionPolicy.deletedTombstoneLabel(ReadReceiptPolicy.isChineseLocale())
                } else {
                    MentionsAndDmPolicy.formatDirectMessagePreview(
                        body = converted.body,
                        attachmentCount = converted.attachmentIds.size,
                    )
                }
                _uiState.update { current ->
                    val existing = current.directMessagesByPeer[peerIdentity].orEmpty()
                    val alreadyPresent = existing.any {
                        it.id == converted.id ||
                            (converted.clientMsgId.isNotBlank() &&
                                (it.clientMsgId == converted.clientMsgId || it.id == converted.clientMsgId))
                    }
                    if (!alreadyPresent) return@update current
                    val merged = ReadReceiptPolicy.mergeChannelMessages(existing, listOf(converted))
                    val updatedConversations = current.directConversations.map { conv ->
                        if (conv.peerIdentity == peerIdentity && conv.lastMessageId == converted.id) {
                            conv.copy(lastMessagePreview = preview)
                        } else {
                            conv
                        }
                    }
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (peerIdentity to merged),
                        directConversations = updatedConversations,
                    )
                }
            }

            PublicEvent.TYPE_MESSAGE_REACTIONS_UPDATED -> {
                val payload = event.reaction ?: return
                val localIdentity = _uiState.value.effectiveLocalIdentity
                if (payload.scope == "direct") {
                    val peerIdentity = MessageActionPolicy.resolveDirectReactionPeerIdentity(payload, localIdentity) ?: return
                    _uiState.update { current ->
                        val existing = current.directMessagesByPeer[peerIdentity].orEmpty()
                        if (existing.none { it.id == payload.messageId }) return@update current
                        val updated = existing.map { msg ->
                            if (msg.id == payload.messageId && msg.deletedAt.isNullOrBlank()) {
                                msg.copy(
                                    reactions = MessageActionPolicy.applyReactionUpdatedEvent(
                                        reactions = msg.reactions,
                                        payload = payload,
                                        localIdentity = localIdentity,
                                    ),
                                )
                            } else {
                                msg
                            }
                        }
                        current.copy(
                            directMessagesByPeer = current.directMessagesByPeer + (peerIdentity to updated),
                        )
                    }
                } else {
                    val targetChannelId = payload.channelId?.takeIf { it.isNotBlank() }
                        ?: event.channelId?.takeIf { it.isNotBlank() }
                        ?: _uiState.value.currentChatChannelId
                        ?: return
                    _uiState.update { current ->
                        val existing = current.chatMessagesByChannel[targetChannelId].orEmpty()
                        if (existing.none { it.id == payload.messageId }) return@update current
                        val updated = existing.map { msg ->
                            if (msg.id == payload.messageId && msg.deletedAt.isNullOrBlank()) {
                                msg.copy(
                                    reactions = MessageActionPolicy.applyReactionUpdatedEvent(
                                        reactions = msg.reactions,
                                        payload = payload,
                                        localIdentity = localIdentity,
                                    ),
                                )
                            } else {
                                msg
                            }
                        }
                        current.copy(
                            chatMessagesByChannel = current.chatMessagesByChannel + (targetChannelId to updated),
                        )
                    }
                }
            }

            PublicEvent.TYPE_DIRECT_MESSAGE_CREATED -> {
                val dto = event.message ?: return
                val localIdentity = _uiState.value.effectiveLocalIdentity
                // Fail closed: silently drop unauthorized third-party events without logging.
                val peerIdentity = MentionsAndDmPolicy.resolveDirectPeerIdentity(dto, localIdentity) ?: return
                val converted = messageDtoToUi(
                    dto = dto,
                    defaultChannelId = peerIdentity,
                    localIdentity = localIdentity,
                    forceDirect = true,
                )
                val isFromSelf = !localIdentity.isNullOrBlank() && dto.senderIdentity.trim() == localIdentity.trim()
                val isIgnoredSender = !isFromSelf && dto.senderIdentity.trim() in _uiState.value.ignoredIdentities
                val isCurrentlyViewed = _uiState.value.activeDirectPeer == peerIdentity &&
                    _uiState.value.activeTab == ChannelTab.MESSAGES
                val preview = MentionsAndDmPolicy.formatDirectMessagePreview(
                    body = converted.body,
                    attachmentCount = converted.attachmentIds.size,
                )
                eventSequenceApplied += 1L
                directConversationsMutationGeneration += 1L
                _uiState.update { current ->
                    val existing = current.directMessagesByPeer[peerIdentity].orEmpty()
                    val alreadyPresent = existing.any {
                        it.id == converted.id ||
                            (converted.clientMsgId.isNotBlank() &&
                                (it.clientMsgId == converted.clientMsgId || it.id == converted.clientMsgId))
                    }
                    val merged = ReadReceiptPolicy.mergeChannelMessages(existing, listOf(converted))
                    val shouldIncrementUnread = !alreadyPresent && !isFromSelf && !isCurrentlyViewed && !isIgnoredSender
                    val peerName = if (!isFromSelf && dto.senderDisplayName.isNotBlank()) {
                        dto.senderDisplayName
                    } else {
                        current.resolvedDirectPeerDisplayName(peerIdentity)
                    }
                    val updatedConversations = if (!isIgnoredSender) {
                        upsertDirectConversationRow(
                            existing = current.directConversations,
                            peerIdentity = peerIdentity,
                            peerDisplayName = peerName,
                            messageId = converted.id,
                            messageSeq = converted.seq,
                            preview = preview,
                            senderIdentity = converted.senderId,
                            createdAt = dto.createdAt.ifBlank { formatIsoUtc(converted.timestampEpochMs) },
                            incrementUnread = shouldIncrementUnread,
                            clearUnread = isCurrentlyViewed,
                        )
                    } else {
                        current.directConversations
                    }
                    val nextUnreadMap = when {
                        isCurrentlyViewed -> current.directUnreadCountsByPeer + (peerIdentity to 0)
                        shouldIncrementUnread -> {
                            val prev = current.unreadCountForDirectPeer(peerIdentity)
                            current.directUnreadCountsByPeer + (peerIdentity to (prev + 1))
                        }
                        else -> current.directUnreadCountsByPeer
                    }
                    current.copy(
                        directMessagesByPeer = current.directMessagesByPeer + (peerIdentity to merged),
                        directConversations = updatedConversations,
                        directUnreadCountsByPeer = nextUnreadMap,
                    )
                }
                if (typingTracker.clearSenderOnDirectMessage(peerIdentity, dto.senderIdentity)) {
                    syncTypingState()
                }
                if (isCurrentlyViewed && !isFromSelf && !isIgnoredSender && !activeJoinToken.isNullOrBlank()) {
                    scheduleDirectReadCursor(peerIdentity, converted.id, converted.seq.takeIf { it > 0L })
                }
            }

            PublicEvent.TYPE_READ_CURSOR_UPDATED -> {
                val payload = event.readCursor ?: return
                eventSequenceApplied += 1L
                applyReadCursorUpdatedEvent(event, payload)
            }

            PublicEvent.TYPE_TYPING_UPDATED -> {
                val payload = event.typing ?: return
                // Never advance eventSequenceApplied or lastEventId for ephemeral typing events.
                applyTypingUpdatedEvent(event, payload)
            }

            PublicEvent.TYPE_LIVE_STREAM_STARTED,
            PublicEvent.TYPE_LIVE_STREAM_UPDATED,
            -> {
                val stream = event.liveStream ?: return
                val channelId = event.channelId ?: stream.channelId
                var shouldAutoWatch = false
                _uiState.update { current ->
                    val existing = current.liveStreamsByChannel[channelId].orEmpty()
                    val updated = if (existing.any { it.streamId == stream.streamId }) {
                        existing.map { if (it.streamId == stream.streamId) stream else it }
                    } else {
                        existing + stream
                    }.filter { it.isActive }
                    val existingConfig = current.liveConfigByChannel[channelId]
                    val nextConfigs = if (existingConfig != null) {
                        current.liveConfigByChannel + (channelId to existingConfig.copy(activeCount = updated.size))
                    } else {
                        current.liveConfigByChannel
                    }
                    val maxConcurrent = existingConfig?.safeMaxConcurrentStreams ?: current.maxConcurrentLiveStreams
                    shouldAutoWatch = current.autoWatchLive &&
                        current.activeChannelId == channelId &&
                        stream.isActive &&
                        stream.streamId !in current.subscribedStreamIds &&
                        current.subscribedStreamIds.size < maxConcurrent
                    current.copy(
                        liveStreamsByChannel = current.liveStreamsByChannel + (channelId to updated),
                        liveConfigByChannel = nextConfigs,
                    )
                }
                if (shouldAutoWatch) {
                    watchStream(stream.streamId)
                }
            }

            PublicEvent.TYPE_LIVE_STREAM_ENDED -> {
                val stream = event.liveStream ?: return
                val channelId = event.channelId ?: stream.channelId
                val trackSid = resolveTrackSid(stream)
                var wasSubscribed = false
                _uiState.update { current ->
                    val updated = current.liveStreamsByChannel[channelId].orEmpty()
                        .filterNot { it.streamId == stream.streamId }
                    val existingConfig = current.liveConfigByChannel[channelId]
                    val nextConfigs = if (existingConfig != null) {
                        current.liveConfigByChannel + (channelId to existingConfig.copy(activeCount = updated.size))
                    } else {
                        current.liveConfigByChannel
                    }
                    wasSubscribed = stream.streamId in current.subscribedStreamIds
                    val nextSubscribed = current.subscribedStreamIds - stream.streamId
                    val nextWatched = if (current.watchedStreamId == stream.streamId) {
                        nextSubscribed.firstOrNull()
                    } else {
                        current.watchedStreamId
                    }
                    current.copy(
                        liveStreamsByChannel = current.liveStreamsByChannel + (channelId to updated),
                        liveConfigByChannel = nextConfigs,
                        watchedStreamId = nextWatched,
                        subscribedStreamIds = nextSubscribed,
                        streamAudioOverrides = current.streamAudioOverrides - stream.streamId,
                    )
                }
                if (wasSubscribed) {
                    trackSid?.let { voiceTransport.setVideoTrackSubscribed(it, false) }
                }
            }
        }
    }

    private fun advanceSessionScope() {
        sessionScopeGeneration += 1L
        eventSequenceApplied = 0L
        cancelInChannelRttPolling(clearValue = true)
        sfuPrewarmJob?.cancel()
        sfuPrewarmJob = null
        speculativeTokenEntry = null
        lastServerConnectMs = null
        lastSeenMicPublishError = null
        lastNormalizedTransportSnapshot = null
    }

    private fun consumeSpeculativeToken(
        serverScopeGeneration: Long,
        channelId: String,
        identity: String,
        expectedPreferredMode: DownlinkAudioMode,
    ): JoinTokenResult? {
        val entry = speculativeTokenEntry
        speculativeTokenEntry = null
        if (entry == null) return null
        if (entry.serverScopeGeneration != serverScopeGeneration) return null
        if (entry.channelId != channelId || entry.identity != identity) return null
        if (entry.preferredAudioMixMode != expectedPreferredMode) return null
        val ageNs = (System.nanoTime() - entry.fetchedAtNanoTime).coerceAtLeast(0L)
        if (ageNs > SPECULATIVE_TOKEN_MAX_AGE_NS) return null
        return entry.result
    }

    private data class ConnectFanOutResult(
        val serverInfo: com.mumbo.core.network.ServerInfo,
        val channels: List<Channel>,
        val presence: List<com.mumbo.core.network.PresenceParticipant>,
        val speculativeToken: JoinTokenResult?,
        val speculativeIdentity: String? = null,
        val speculativePreferredAudioMixMode: DownlinkAudioMode? = null,
        val authRestore: AuthRestoreOutcome = AuthRestoreOutcome.None,
        val initialHealthRttMs: Long,
    )

    private fun captureScope(): SessionScope? {
        val state = _uiState.value
        val bookmark = state.activeBookmark ?: return null
        val serverKey = bookmark.baseUrl.trim().trimEnd('/').lowercase(Locale.US)
        val identity = state.effectiveLocalIdentity.orEmpty()
        if (serverKey.isEmpty() || identity.isEmpty()) return null
        return SessionScope(
            generation = sessionScopeGeneration,
            serverKey = serverKey,
            identity = identity,
            joinToken = activeJoinToken?.trim()?.takeIf { it.isNotEmpty() },
        )
    }

    private fun isScopeValid(
        scope: SessionScope,
        requireJoinToken: Boolean = false,
        matchJoinToken: Boolean = false,
    ): Boolean {
        if (sessionScopeGeneration != scope.generation) return false
        val state = _uiState.value
        val bookmark = state.activeBookmark ?: return false
        val currentServerKey = bookmark.baseUrl.trim().trimEnd('/').lowercase(Locale.US)
        val currentIdentity = state.effectiveLocalIdentity.orEmpty()
        if (currentServerKey != scope.serverKey || currentIdentity != scope.identity) return false
        if (requireJoinToken) {
            val currentToken = activeJoinToken?.trim()?.takeIf { it.isNotEmpty() } ?: return false
            if (currentToken != scope.joinToken) return false
        } else if (matchJoinToken) {
            val currentToken = activeJoinToken?.trim()?.takeIf { it.isNotEmpty() }
            if (currentToken != scope.joinToken) return false
        }
        return true
    }

    private fun clearDirectReadState() {
        directReadCursorJobs.values.forEach { it.cancel() }
        directReadCursorJobs.clear()
        lastReportedDirectCursorByPeer.clear()
        directConversationsMutationGeneration += 1L
    }

    private fun clearAllReadReceiptState() {
        channelReadCursorJobs.values.forEach { it.cancel() }
        channelReadCursorJobs.clear()
        lastReportedChannelCursorByChannel.clear()
        clearDirectReadState()
    }

    /**
     * Reports composer draft typing changes to [TypingComposerEmitter].
     * Emits immediate `true` on first non-empty edit, `3s` heartbeat while actively edited,
     * and immediate `false` on empty, blur, switch, or `4s` idle.
     */
    fun onComposerTypingChanged(
        text: String,
        isDirect: Boolean,
        targetId: String?,
        isFocused: Boolean = true,
    ) {
        typingComposerEmitter.onTextChanged(
            text = text,
            isDirect = isDirect,
            targetId = targetId,
            isFocused = isFocused,
        )
    }

    /** Immediately stops any active composer typing indicator (no-op if inactive). */
    fun onComposerTypingStopped() {
        typingComposerEmitter.stop()
    }

    private suspend fun sendComposerTyping(target: TypingTarget, isTyping: Boolean) {
        val client = apiClient ?: return
        val scope = captureScope() ?: return
        val token = scope.joinToken?.takeIf { it.isNotBlank() } ?: return
        if (target.isDirect) {
            if (target.targetId == scope.identity) return
            client.setDirectTyping(
                peerIdentity = target.targetId,
                isTyping = isTyping,
                bearerToken = token,
                selfIdentity = scope.identity,
            )
        } else {
            client.setChannelTyping(
                channelId = target.targetId,
                isTyping = isTyping,
                bearerToken = token,
            )
        }
    }

    private fun applyTypingUpdatedEvent(event: PublicEvent, payload: TypingUpdatedPayload) {
        val state = _uiState.value
        val selfIdentity = state.effectiveLocalIdentity
        val channelId = (payload.channelId ?: event.channelId).orEmpty().trim()
        val directPeerKey = if (payload.scope == "direct") {
            TypingIndicatorPolicy.resolveDirectPeerIdentity(payload, selfIdentity) ?: return
        } else {
            null
        }
        val historyNames = when {
            directPeerKey != null -> ReadReceiptPolicy.historySenderNames(
                state.directMessagesByPeer[directPeerKey].orEmpty(),
            )
            channelId.isNotEmpty() -> state.historySenderNamesForChannel(channelId)
            else -> emptyMap()
        }
        val channelMembers = if (directPeerKey == null && channelId.isNotEmpty()) {
            state.channelParticipantsForReadReceipts(channelId)
        } else {
            emptyList()
        }
        val changed = typingTracker.applyEvent(
            eventChannelId = event.channelId,
            payload = payload,
            selfIdentity = selfIdentity,
            ignoredIdentities = state.ignoredIdentities,
            socialAliases = emptyMap(),
            presenceParticipants = state.presenceParticipants,
            channelParticipants = channelMembers,
            historySenderNames = historyNames,
        )
        if (changed) {
            syncTypingState()
        }
    }

    private fun syncTypingState() {
        val ignored = _uiState.value.ignoredIdentities
        val nextChannels = typingTracker.allChannelSnapshots(ignoredIdentities = ignored)
        val nextDirect = typingTracker.allDirectSnapshots(ignoredIdentities = ignored)
        _uiState.update { current ->
            if (current.typingByChannel == nextChannels && current.typingByDirectPeer == nextDirect) {
                current
            } else {
                current.copy(
                    typingByChannel = nextChannels,
                    typingByDirectPeer = nextDirect,
                )
            }
        }
        rescheduleTypingExpiryJob()
    }

    private fun rescheduleTypingExpiryJob() {
        typingExpiryJob?.cancel()
        typingExpiryJob = null
        val earliest = typingTracker.earliestExpiryMs() ?: return
        val delayMs = (earliest - typingClockMs()).coerceAtLeast(0L)
        typingExpiryJob = viewModelScope.launch {
            delay(delayMs)
            val pruned = typingTracker.pruneExpired(typingClockMs())
            if (pruned || typingTracker.earliestExpiryMs() != null) {
                syncTypingState()
            }
        }
    }

    private fun clearAllTypingState(emitStop: Boolean) {
        if (emitStop) {
            typingComposerEmitter.stop()
        } else {
            typingComposerEmitter.cancel()
        }
        typingExpiryJob?.cancel()
        typingExpiryJob = null
        typingTracker.clearAll()
    }

    private fun mergeAuthoritativeChannelUnread(
        existing: Map<String, Int>,
        channels: List<Channel>,
    ): Map<String, Int> {
        var next: MutableMap<String, Int>? = null
        for (channel in channels) {
            val count = channel.unreadCount ?: continue
            val map = next ?: existing.toMutableMap().also { next = it }
            map[channel.id] = count.coerceAtLeast(0)
        }
        return next ?: existing
    }

    private fun recordReportedChannelCursor(
        channelId: String,
        incoming: List<ReadCursorDto>,
        localIdentity: String?,
    ) {
        val selfId = localIdentity?.trim()?.takeIf { it.isNotEmpty() } ?: return
        val selfCursor = incoming.firstOrNull { it.identity.trim() == selfId } ?: return
        if (selfCursor.lastReadMessageId.isBlank()) return
        val cur = lastReportedChannelCursorByChannel[channelId]
        if (ReadReceiptPolicy.shouldAdvance(cur?.first, cur?.second, selfCursor.lastReadMessageId, selfCursor.lastReadSeq)) {
            lastReportedChannelCursorByChannel[channelId] = selfCursor.lastReadMessageId to selfCursor.lastReadSeq
        }
    }

    private fun mergeChannelReadCursorsMap(
        existing: Map<String, List<ReadCursorDto>>,
        channelId: String,
        incoming: List<ReadCursorDto>,
    ): Map<String, List<ReadCursorDto>> {
        if (incoming.isEmpty()) return existing
        val byReader = LinkedHashMap<String, ReadCursorDto>()
        existing[channelId].orEmpty().forEach { cursor ->
            byReader[cursor.identity] = cursor
        }
        var changed = false
        for (cursor in incoming) {
            val reader = cursor.identity.trim()
            if (reader.isEmpty() || cursor.lastReadMessageId.isBlank()) continue
            val current = byReader[reader]
            if (current == null) {
                val cleanedEtag = if (cursor.hasAvatar == false) null else ReadReceiptPolicy.nonEmptyTrimmed(cursor.avatarEtag)
                byReader[reader] = cursor.copy(
                    identity = reader,
                    displayName = ReadReceiptPolicy.nonEmptyTrimmed(cursor.displayName),
                    avatarEtag = cleanedEtag,
                )
                changed = true
                continue
            }
            val meta = ReadReceiptPolicy.mergedMetadata(
                existingDisplayName = current.displayName,
                existingHasAvatar = current.hasAvatar,
                existingAvatarEtag = current.avatarEtag,
                incomingDisplayName = cursor.displayName,
                incomingHasAvatar = cursor.hasAvatar,
                incomingAvatarEtag = cursor.avatarEtag,
            )
            val advances = ReadReceiptPolicy.shouldAdvance(
                currentMessageId = current.lastReadMessageId,
                currentSeq = current.lastReadSeq,
                candidateMessageId = cursor.lastReadMessageId,
                candidateSeq = cursor.lastReadSeq,
            )
            val sameMessage = cursor.lastReadMessageId == current.lastReadMessageId
            val fresherTimestamp = ReadReceiptPolicy.isNewerTimestamp(cursor.updatedAt, current.updatedAt)
            val metadataChanged = meta.displayName != current.displayName ||
                meta.hasAvatar != current.hasAvatar ||
                meta.avatarEtag != current.avatarEtag
            val unreadChanged = sameMessage && cursor.unreadCount != current.unreadCount
            if (advances) {
                byReader[reader] = cursor.copy(
                    identity = reader,
                    displayName = meta.displayName,
                    hasAvatar = meta.hasAvatar,
                    avatarEtag = meta.avatarEtag,
                )
                changed = true
            } else if (metadataChanged || unreadChanged || (sameMessage && fresherTimestamp)) {
                byReader[reader] = current.copy(
                    unreadCount = if (sameMessage) cursor.unreadCount else current.unreadCount,
                    updatedAt = if (sameMessage && fresherTimestamp) cursor.updatedAt else current.updatedAt,
                    displayName = meta.displayName,
                    hasAvatar = meta.hasAvatar,
                    avatarEtag = meta.avatarEtag,
                )
                changed = true
            }
        }
        if (!changed) return existing
        val sorted = byReader.values.sortedWith(
            compareByDescending<ReadCursorDto> { ReadReceiptPolicy.parseIsoTimestampMillis(it.updatedAt) }
                .thenByDescending { it.updatedAt }
                .thenBy { (it.displayName ?: it.identity).lowercase(Locale.ROOT) }
                .thenBy { it.identity },
        )
        return existing + (channelId to sorted)
    }

    private fun applyDirectCursorState(
        peerIdentity: String,
        selfCursor: DirectReadCursor?,
        peerCursor: PeerReadReceipt?,
        canOverwriteUnread: Boolean,
    ) {
        if (selfCursor != null && selfCursor.lastReadMessageId.isNotBlank()) {
            val cur = lastReportedDirectCursorByPeer[peerIdentity]
            if (ReadReceiptPolicy.shouldAdvance(cur?.first, cur?.second, selfCursor.lastReadMessageId, selfCursor.lastReadSeq)) {
                lastReportedDirectCursorByPeer[peerIdentity] = selfCursor.lastReadMessageId to selfCursor.lastReadSeq
            }
        }
        _uiState.update { current ->
            var nextSelfMap = current.directSelfCursorsByPeer
            var nextUnreadMap = current.directUnreadCountsByPeer
            var nextPeerMap = current.directPeerReceiptsByPeer

            if (selfCursor != null) {
                val existingSelf = current.directSelfCursorsByPeer[peerIdentity]
                val shouldAdvanceSelf = existingSelf == null || ReadReceiptPolicy.shouldAdvance(
                    currentMessageId = existingSelf.lastReadMessageId,
                    currentSeq = existingSelf.lastReadSeq,
                    candidateMessageId = selfCursor.lastReadMessageId,
                    candidateSeq = selfCursor.lastReadSeq,
                )
                val unreadChangedSameCursor = existingSelf != null &&
                    existingSelf.lastReadMessageId == selfCursor.lastReadMessageId &&
                    existingSelf.unreadCount != selfCursor.unreadCount
                if (shouldAdvanceSelf) {
                    nextSelfMap = current.directSelfCursorsByPeer + (peerIdentity to selfCursor)
                    if (canOverwriteUnread) {
                        nextUnreadMap = current.directUnreadCountsByPeer + (peerIdentity to selfCursor.unreadCount.coerceAtLeast(0))
                    }
                } else if (canOverwriteUnread && unreadChangedSameCursor) {
                    // Authoritative server unread_count may increase when new incoming DMs arrive
                    // without advancing self_cursor.last_read_message_id.
                    // Preserve any existing non-null lastReadSeq if the partial response omits it.
                    val preservedSeq = selfCursor.lastReadSeq ?: existingSelf?.lastReadSeq
                    val mergedSelf = if (preservedSeq != selfCursor.lastReadSeq) {
                        selfCursor.copy(lastReadSeq = preservedSeq)
                    } else {
                        selfCursor
                    }
                    nextSelfMap = current.directSelfCursorsByPeer + (peerIdentity to mergedSelf)
                    nextUnreadMap = current.directUnreadCountsByPeer + (peerIdentity to mergedSelf.unreadCount.coerceAtLeast(0))
                }
            }

            if (peerCursor != null && peerCursor.lastReadMessageId.isNotBlank()) {
                val existingPeer = current.directPeerReceiptsByPeer[peerIdentity]
                if (existingPeer == null) {
                    val cleanedEtag = if (peerCursor.hasAvatar == false) {
                        null
                    } else {
                        ReadReceiptPolicy.nonEmptyTrimmed(peerCursor.avatarEtag)
                    }
                    nextPeerMap = current.directPeerReceiptsByPeer + (
                        peerIdentity to peerCursor.copy(
                            displayName = ReadReceiptPolicy.nonEmptyTrimmed(peerCursor.displayName),
                            avatarEtag = cleanedEtag,
                        )
                        )
                } else {
                    val meta = ReadReceiptPolicy.mergedMetadata(
                        existingDisplayName = existingPeer.displayName,
                        existingHasAvatar = existingPeer.hasAvatar,
                        existingAvatarEtag = existingPeer.avatarEtag,
                        incomingDisplayName = peerCursor.displayName,
                        incomingHasAvatar = peerCursor.hasAvatar,
                        incomingAvatarEtag = peerCursor.avatarEtag,
                    )
                    val advances = ReadReceiptPolicy.shouldAdvance(
                        currentMessageId = existingPeer.lastReadMessageId,
                        currentSeq = existingPeer.lastReadSeq,
                        candidateMessageId = peerCursor.lastReadMessageId,
                        candidateSeq = peerCursor.lastReadSeq,
                    )
                    val sameMessage = peerCursor.lastReadMessageId == existingPeer.lastReadMessageId
                    val fresherTimestamp = ReadReceiptPolicy.isNewerTimestamp(peerCursor.updatedAt, existingPeer.updatedAt)
                    val metadataChanged = meta.displayName != existingPeer.displayName ||
                        meta.hasAvatar != existingPeer.hasAvatar ||
                        meta.avatarEtag != existingPeer.avatarEtag
                    if (advances) {
                        nextPeerMap = current.directPeerReceiptsByPeer + (
                            peerIdentity to peerCursor.copy(
                                displayName = meta.displayName,
                                hasAvatar = meta.hasAvatar,
                                avatarEtag = meta.avatarEtag,
                            )
                            )
                    } else if (metadataChanged || (sameMessage && fresherTimestamp)) {
                        nextPeerMap = current.directPeerReceiptsByPeer + (
                            peerIdentity to existingPeer.copy(
                                updatedAt = if (sameMessage && fresherTimestamp) peerCursor.updatedAt else existingPeer.updatedAt,
                                displayName = meta.displayName,
                                hasAvatar = meta.hasAvatar,
                                avatarEtag = meta.avatarEtag,
                            )
                            )
                    }
                }
            }

            current.copy(
                directSelfCursorsByPeer = nextSelfMap,
                directUnreadCountsByPeer = nextUnreadMap,
                directPeerReceiptsByPeer = nextPeerMap,
            )
        }
    }

    private fun applyReadCursorUpdatedEvent(event: PublicEvent, payload: ReadCursorUpdatedPayload) {
        when (payload.scope) {
            "channel" -> {
                val channelId = (payload.channelId ?: event.channelId).orEmpty().trim()
                if (channelId.isEmpty() || payload.identity.isBlank() || payload.lastReadMessageId.isBlank()) return
                val existingUnread = _uiState.value.channelReadCursorsByChannel[channelId]
                    ?.firstOrNull { it.identity == payload.identity }
                    ?.unreadCount
                    ?: 0
                val cursor = ReadCursorDto(
                    identity = payload.identity,
                    channelId = channelId,
                    lastReadMessageId = payload.lastReadMessageId,
                    lastReadSeq = payload.lastReadSeq,
                    unreadCount = existingUnread,
                    updatedAt = payload.updatedAt,
                    displayName = payload.displayName,
                    hasAvatar = payload.hasAvatar,
                    avatarEtag = payload.avatarEtag,
                )
                recordReportedChannelCursor(channelId, listOf(cursor), _uiState.value.effectiveLocalIdentity)
                _uiState.update { current ->
                    current.copy(
                        channelReadCursorsByChannel = mergeChannelReadCursorsMap(
                            existing = current.channelReadCursorsByChannel,
                            channelId = channelId,
                            incoming = listOf(cursor),
                        ),
                    )
                }
            }

            "direct" -> {
                val localIdentity = _uiState.value.effectiveLocalIdentity
                // Fail closed: reject any DM read cursor event unless localIdentity is a participant.
                if (!ReadReceiptPolicy.isAuthorizedDirectEvent(payload, localIdentity)) return
                val local = localIdentity!!.trim()
                val peerField = payload.peerIdentity!!.trim()
                if (payload.identity == local) {
                    val existing = _uiState.value.directSelfCursorsByPeer[peerField]
                    val updatedSelf = DirectReadCursor(
                        identity = local,
                        peerIdentity = peerField,
                        lastReadMessageId = payload.lastReadMessageId,
                        lastReadSeq = payload.lastReadSeq,
                        unreadCount = existing?.unreadCount ?: 0,
                        updatedAt = payload.updatedAt,
                    )
                    applyDirectCursorState(
                        peerIdentity = peerField,
                        selfCursor = updatedSelf,
                        peerCursor = null,
                        canOverwriteUnread = false,
                    )
                } else {
                    val receipt = PeerReadReceipt(
                        identity = payload.identity,
                        lastReadMessageId = payload.lastReadMessageId,
                        lastReadSeq = payload.lastReadSeq,
                        updatedAt = payload.updatedAt,
                        displayName = payload.displayName,
                        hasAvatar = payload.hasAvatar,
                        avatarEtag = payload.avatarEtag,
                    )
                    applyDirectCursorState(
                        peerIdentity = payload.identity,
                        selfCursor = null,
                        peerCursor = receipt,
                        canOverwriteUnread = false,
                    )
                }
            }
        }
    }

    private fun markLocalMessageState(
        channelId: String,
        clientMsgId: String,
        state: MessageDeliveryState,
        error: String?,
    ) {
        _uiState.update { current ->
            val updated = current.chatMessagesByChannel[channelId].orEmpty().map { msg ->
                if (msg.clientMsgId == clientMsgId || msg.id == clientMsgId) {
                    msg.copy(deliveryState = state, deliveryError = error)
                } else {
                    msg
                }
            }
            current.copy(chatMessagesByChannel = current.chatMessagesByChannel + (channelId to updated))
        }
    }

    private fun markLocalDirectMessageState(
        peerIdentity: String,
        clientMsgId: String,
        state: MessageDeliveryState,
        error: String?,
    ) {
        _uiState.update { current ->
            val updated = current.directMessagesByPeer[peerIdentity].orEmpty().map { msg ->
                if (msg.clientMsgId == clientMsgId || msg.id == clientMsgId) {
                    msg.copy(deliveryState = state, deliveryError = error)
                } else {
                    msg
                }
            }
            current.copy(directMessagesByPeer = current.directMessagesByPeer + (peerIdentity to updated))
        }
    }

    private fun upsertDirectConversationRow(
        existing: List<DirectConversation>,
        peerIdentity: String,
        peerDisplayName: String?,
        messageId: String,
        messageSeq: Long,
        preview: String,
        senderIdentity: String,
        createdAt: String,
        incrementUnread: Boolean,
        clearUnread: Boolean,
    ): List<DirectConversation> {
        val prev = existing.firstOrNull { it.peerIdentity == peerIdentity }
        val nextUnread = when {
            clearUnread -> 0
            incrementUnread -> (prev?.unreadCount ?: 0) + 1
            else -> prev?.unreadCount ?: 0
        }
        val row = DirectConversation(
            peerIdentity = peerIdentity,
            peerDisplayName = peerDisplayName?.trim()?.takeIf { it.isNotEmpty() }
                ?: prev?.peerDisplayName,
            peerHasAvatar = prev?.peerHasAvatar,
            peerAvatarEtag = prev?.peerAvatarEtag,
            lastMessageId = messageId,
            lastMessageSeq = if (messageSeq > 0L) messageSeq else (prev?.lastMessageSeq ?: 0L),
            lastMessagePreview = preview,
            lastMessageSenderIdentity = senderIdentity,
            lastMessageAt = createdAt,
            unreadCount = nextUnread,
        )
        val filtered = existing.filterNot { it.peerIdentity == peerIdentity }
        return MentionsAndDmPolicy.sortDirectConversations(filtered + row)
    }

    private fun messageDtoToUi(
        dto: MessageDto,
        defaultChannelId: String,
        localIdentity: String?,
        forceDirect: Boolean = false,
    ): ChannelChatMessage {
        val epochMs = ReadReceiptPolicy.parseIsoTimestampMillis(dto.createdAt)
        val label = if (epochMs > 0L) {
            SimpleDateFormat("HH:mm", Locale.US).format(Date(epochMs))
        } else {
            formatTimestamp()
        }
        val isLocal = !localIdentity.isNullOrBlank() && dto.senderIdentity == localIdentity
        val isDirect = forceDirect || dto.scope == "direct"
        return ChannelChatMessage(
            id = dto.id,
            channelId = dto.channelId.ifBlank { defaultChannelId },
            senderId = dto.senderIdentity,
            senderName = dto.senderDisplayName.ifBlank { dto.senderIdentity },
            body = dto.body,
            timestampLabel = label,
            isLocal = isLocal,
            isSystem = false,
            attachmentIds = dto.attachmentIds,
            timestampEpochMs = epochMs,
            deliveryState = MessageDeliveryState.SENT,
            deliveryError = null,
            seq = dto.seq,
            clientMsgId = dto.clientMsgId,
            mentionIdentities = dto.mentionIdentities,
            mentionAll = if (isDirect) false else dto.mentionAll,
            editedAt = dto.editedAt,
            deletedAt = dto.deletedAt,
            replyToId = dto.replyToId,
            reactions = if (!dto.deletedAt.isNullOrBlank()) emptyList() else dto.reactions,
        )
    }

    private fun formatIsoUtc(epochMs: Long): String {
        val formatter = SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss'Z'", Locale.US)
        formatter.timeZone = java.util.TimeZone.getTimeZone("UTC")
        return formatter.format(Date(if (epochMs > 0L) epochMs else System.currentTimeMillis()))
    }

    private fun showFeedback(
        type: FeedbackType,
        message: String,
        action: FeedbackAction? = null,
        actionLabel: String? = null,
    ) {
        _uiState.update {
            it.copy(
                feedback = FeedbackMessage(
                    type = type,
                    message = message,
                    action = action,
                    actionLabel = actionLabel,
                ),
            )
        }
    }

    // ---- Account Authentication, Session Persistence & Live Re-Mint ----

    fun handleFeedbackAction(action: FeedbackAction) {
        when (action) {
            FeedbackAction.OPEN_ACCOUNT_AUTH -> {
                dismissFeedback()
                openAccountAuthSheet()
            }
        }
    }

    fun openAccountAuthSheet() {
        _uiState.update { it.copy(isAccountAuthSheetVisible = true, accountAuthError = null) }
    }

    fun dismissAccountAuthSheet() {
        _uiState.update { it.copy(isAccountAuthSheetVisible = false, accountAuthError = null) }
    }

    fun clearAccountAuthError() {
        _uiState.update { it.copy(accountAuthError = null) }
    }

    fun authenticateSession(
        request: AuthSessionRequest,
        rememberPassword: Boolean? = null,
    ) {
        val client = apiClient ?: run {
            _uiState.update { it.copy(accountAuthError = "Connect to a server before signing in.") }
            return
        }
        val bookmark = _uiState.value.activeBookmark ?: return
        val serverKey = canonicalAuthServerUrl(bookmark.baseUrl) ?: run {
            _uiState.update { it.copy(accountAuthError = "Invalid server address.") }
            return
        }
        val expectedScopeGen = sessionScopeGeneration
        authSessionGeneration += 1L
        val expectedAuthGen = authSessionGeneration
        _uiState.update {
            it.copy(
                isAuthenticatingAccount = true,
                accountAuthError = null,
            )
        }
        viewModelScope.launch {
            try {
                val response = client.createAuthSession(request)
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                val stored = StoredAuthSession(
                    serverUrl = serverKey,
                    user = response.user,
                    accessToken = response.accessToken,
                    accessExpiresAt = response.accessExpiresAt,
                    refreshToken = response.refreshToken,
                    refreshExpiresAt = response.refreshExpiresAt,
                    familyId = response.familyId,
                    authMethod = response.authMethod,
                )
                var saveWarning: String? = try {
                    withContext(ioDispatcher) {
                        if (isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) {
                            sessionCredentialStore.save(stored)
                        }
                    }
                    null
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: SessionCredentialStoreUnavailableException) {
                    "Signed in for this session, but couldn't save login to Android Keystore."
                }
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                val actualUsername = AccountAuthValidation.normalizedUsername(
                    stored.user.username.ifBlank { request.username.orEmpty() },
                )
                if (request.mode == AccountAuthMode.LOCAL_LOGIN.wireValue && rememberPassword != null) {
                    when (rememberPassword) {
                        true -> {
                            val passwordToSave = request.password.orEmpty()
                            if (actualUsername.isNotEmpty() && passwordToSave.isNotEmpty()) {
                                val savedPwOk = try {
                                    withContext(ioDispatcher) {
                                        if (isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) {
                                            sessionCredentialStore.savePassword(serverKey, actualUsername, passwordToSave)
                                        }
                                    }
                                    true
                                } catch (cancel: CancellationException) {
                                    throw cancel
                                } catch (_: SessionCredentialStoreUnavailableException) {
                                    false
                                }
                                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                                if (savedPwOk) {
                                    updateBookmarkRememberFlagsOnSave(serverKey, actualUsername)
                                } else {
                                    saveWarning = "Signed in for this session, but couldn't save password to Android Keystore."
                                }
                            }
                        }
                        false -> {
                            clearMatchingBookmarkRememberFlags(
                                canonicalServerKey = serverKey,
                                normalizedUsername = actualUsername.takeIf { it.isNotEmpty() },
                            )
                            cleanupOrphanedAccountPassword(serverKey)
                        }
                    }
                }
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                activeAuthSession = stored
                speculativeTokenEntry = null
                val summary = authSummaryFrom(stored)
                _uiState.update {
                    it.copy(
                        activeAuthAccount = summary,
                        isAuthSessionLocked = false,
                        isAuthenticatingAccount = false,
                        isAccountAuthSheetVisible = false,
                        accountAuthError = null,
                        directMessageRequiresAccount = false,
                    )
                }
                hydrateSavedIdentities()
                val activeChannel = _uiState.value.activeChannel
                if (activeChannel != null) {
                    reMintActiveChannelAfterAuthChange(
                        client = client,
                        channel = activeChannel,
                        session = stored,
                        expectedAuthGen = expectedAuthGen,
                        expectedScopeGen = expectedScopeGen,
                        expectedServerKey = serverKey,
                        saveWarning = saveWarning,
                    )
                } else {
                    refreshChannels()
                    if (saveWarning != null) {
                        showFeedback(FeedbackType.Info, saveWarning)
                    } else {
                        showFeedback(FeedbackType.Success, "Signed in as ${summary.preferredDisplayLabel}.")
                    }
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                val safeMessage = AccountAuthErrorMapper.userMessage(err)
                _uiState.update {
                    it.copy(
                        isAuthenticatingAccount = false,
                        accountAuthError = safeMessage,
                    )
                }
            }
        }
    }

    fun refreshAuthSession() {
        val client = apiClient ?: return
        val bookmark = _uiState.value.activeBookmark ?: return
        val serverKey = canonicalAuthServerUrl(bookmark.baseUrl) ?: return
        val stored = activeAuthSession ?: return
        if (stored.refreshToken.isBlank()) return
        val expectedScopeGen = sessionScopeGeneration
        authSessionGeneration += 1L
        val expectedAuthGen = authSessionGeneration
        viewModelScope.launch {
            try {
                val rotated = client.refreshAuthSession(AuthRefreshRequest(refreshToken = stored.refreshToken))
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                val updated = StoredAuthSession(
                    serverUrl = serverKey,
                    user = rotated.user,
                    accessToken = rotated.accessToken,
                    accessExpiresAt = rotated.accessExpiresAt,
                    refreshToken = rotated.refreshToken,
                    refreshExpiresAt = rotated.refreshExpiresAt,
                    familyId = rotated.familyId,
                    authMethod = rotated.authMethod,
                )
                try {
                    withContext(ioDispatcher) {
                        if (isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) {
                            sessionCredentialStore.save(updated)
                        }
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: SessionCredentialStoreUnavailableException) {
                    // Keep in-memory rotated session active; never downgrade to Guest.
                }
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                activeAuthSession = updated
                _uiState.update {
                    it.copy(
                        activeAuthAccount = authSummaryFrom(updated),
                        isAuthSessionLocked = false,
                        directMessageRequiresAccount = false,
                    )
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                if ((err as? MumboApiException.HttpError)?.isAuthSessionInvalid == true) {
                    withContext(ioDispatcher) {
                        if (isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) {
                            sessionCredentialStore.clear(serverKey)
                        }
                    }
                    if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) return@launch
                    activeAuthSession = null
                    clearActiveJoinTokenBinding()
                    _uiState.update {
                        it.copy(
                            activeAuthAccount = null,
                            isAuthSessionLocked = false,
                        )
                    }
                    showFeedback(
                        FeedbackType.Error,
                        "Your session has expired. Please sign in again.",
                        FeedbackAction.OPEN_ACCOUNT_AUTH,
                        "Sign In",
                    )
                }
                // Preserve stored session on transient network/5xx errors without downgrading to Guest.
            }
        }
    }

    fun logoutAuthSession(keepConnectedAsGuest: Boolean = false) {
        val client = apiClient
        val bookmark = _uiState.value.activeBookmark
        val serverKey = bookmark?.baseUrl?.let { canonicalAuthServerUrl(it) }
        val tokenToRevoke = activeAuthSession?.accessToken
        val refreshToRevoke = activeAuthSession?.refreshToken
        val previousChannel = _uiState.value.activeChannel
        val allowGuestStay = keepConnectedAsGuest &&
            _uiState.value.serverInfo?.normalizedAuthMode == "optional"
        val expectedScopeGen = sessionScopeGeneration
        authSessionGeneration += 1L
        connectGeneration += 1L
        inFlightConnectCanonicalUrl = null
        val expectedAuthGen = authSessionGeneration
        activeAuthSession = null
        speculativeTokenEntry = null
        cancelActiveSwitch(resetStatus = true)
        resetAudioMixSessionState(resetServerCapabilities = false)
        clearDirectReadState()
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        _uiState.update {
            it.copy(
                isLoading = false,
                activeAuthAccount = null,
                activeJoinTokenIdentity = null,
                isAuthSessionLocked = false,
                isAccountAuthSheetVisible = false,
                isAuthenticatingAccount = false,
                accountAuthError = null,
                directMessageRequiresAccount = false,
                directConversations = emptyList(),
                directMessagesByPeer = emptyMap(),
                activeDirectPeer = null,
                activeDirectPeerDisplayName = null,
                directUnreadCountsByPeer = emptyMap(),
                directSelfCursorsByPeer = emptyMap(),
                directPeerReceiptsByPeer = emptyMap(),
            )
        }
        if (serverKey != null) {
            clearMatchingBookmarkRememberFlags(serverKey, normalizedUsername = null)
        }
        viewModelScope.launch {
            if (serverKey != null) {
                withContext(ioDispatcher) {
                    if (isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) {
                        sessionCredentialStore.clearAll(serverKey)
                    }
                }
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) {
                    return@launch
                }
                hydrateSavedIdentities()
            }
            if (previousChannel != null) {
                runCatching { voiceTransport.disconnectSplitStreamRoom() }
                voiceTransport.disconnect()
                activeVoiceNodeUrl = null
                _uiState.update {
                    it.copy(
                        activeChannelId = null,
                        isActiveChannelE2EE = false,
                        downlinkAudioStatus = audioMixCoordinator.currentStatus,
                        mediaQoS = null,
                        isScreenSharing = false,
                    )
                }
            }
            try {
                if (client != null && (!tokenToRevoke.isNullOrBlank() || !refreshToRevoke.isNullOrBlank())) {
                    client.logoutAuthSession(
                        bearerToken = tokenToRevoke,
                        refreshToken = refreshToRevoke,
                    )
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Throwable) {
                // Local sign-out always succeeds even if server revoke is unreachable.
            }
            if (serverKey != null && !isAuthGuardValid(expectedAuthGen, expectedScopeGen, serverKey)) {
                return@launch
            }
            if (allowGuestStay && previousChannel != null) {
                joinChannel(previousChannel)
            } else {
                client?.let { startEventSync(it) }
                showFeedback(FeedbackType.Info, "Signed out and cleared credentials.")
            }
        }
    }

    /**
     * Destructive sign-out for a specific saved server row on `ServerListScreen`.
     * Best-effort revokes stored refresh token and clears both session and remembered password.
     * Leaves unrelated in-flight connects to other servers untouched.
     */
    fun logoutServerCredentials(rawServerUrl: String) {
        val serverKey = canonicalAuthServerUrl(rawServerUrl) ?: return
        val activeServerKey = _uiState.value.activeBookmark?.baseUrl?.let(::canonicalAuthServerUrl)
        if (activeServerKey == serverKey) {
            logoutAuthSession(keepConnectedAsGuest = false)
            return
        }
        val cancelInFlightSameServer = inFlightConnectCanonicalUrl == serverKey
        if (cancelInFlightSameServer) {
            connectGeneration += 1L
            authSessionGeneration += 1L
            inFlightConnectCanonicalUrl = null
            _uiState.update { it.copy(isLoading = false) }
        }
        clearMatchingBookmarkRememberFlags(serverKey, normalizedUsername = null)
        viewModelScope.launch {
            val stored = withContext(ioDispatcher) {
                runCatching { sessionCredentialStore.load(serverKey) }.getOrNull()
            }
            withContext(ioDispatcher) {
                sessionCredentialStore.clearAll(serverKey)
            }
            if (stored != null && (stored.accessToken.isNotBlank() || stored.refreshToken.isNotBlank())) {
                try {
                    val tempBookmark = ServerBookmark(
                        id = "logout-temp",
                        name = "Server",
                        baseUrl = serverKey,
                        identity = "",
                        displayName = "",
                    )
                    apiClientFactory(tempBookmark).logoutAuthSession(
                        bearerToken = stored.accessToken.takeIf { it.isNotBlank() },
                        refreshToken = stored.refreshToken.takeIf { it.isNotBlank() },
                    )
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: Throwable) {
                    // Best-effort revoke; local wipe already completed.
                }
            }
            hydrateSavedIdentities()
            showFeedback(FeedbackType.Info, "Signed out and cleared credentials.")
        }
    }

    private fun isAccessTokenExpiringSoon(expiresAt: String, nowEpochMs: Long): Boolean {
        val expiryMs = parseIsoUtcMillis(expiresAt) ?: return true
        return expiryMs <= nowEpochMs + PROACTIVE_REFRESH_LEEWAY_MS
    }

    private fun isPasswordReauthPermitted(
        canonicalServerKey: String,
        targetUsername: String,
        explicitRememberPassword: Boolean?,
    ): Boolean {
        if (explicitRememberPassword == false) return false
        if (explicitRememberPassword == true) return true
        val matchingAccountBookmarks = _uiState.value.bookmarks.filter { bm ->
            canonicalAuthServerUrl(bm.baseUrl) == canonicalServerKey &&
                bm.authMode == BookmarkAuthMode.ACCOUNT &&
                bm.normalizedSavedUsername == targetUsername
        }
        if (matchingAccountBookmarks.isNotEmpty()) {
            return matchingAccountBookmarks.any { it.rememberPassword }
        }
        // Opted-in via AccountAuthSheet without a dedicated Account bookmark (password is wiped on uncheck/logout).
        return true
    }

    private suspend fun tryRememberedPasswordReauth(
        client: MumboControlPlaneClient,
        canonicalServerKey: String,
        serverInfo: ServerInfo?,
        targetUsername: String,
        displayNameHint: String?,
        explicitRememberPassword: Boolean?,
        requireNonGuest: Boolean,
        expectedConnectGen: Long,
        expectedAuthGen: Long,
        expectedScopeGen: Long,
        didMutateStoredSession: Boolean,
    ): AuthRestoreOutcome {
        val normalizedTarget = AccountAuthValidation.normalizedUsername(targetUsername)
        if (normalizedTarget.isEmpty()) {
            return if (didMutateStoredSession) {
                AuthRestoreOutcome.NeedsReauth(
                    message = "Your session expired. Please sign in again.",
                    requiresPasswordPrompt = requireNonGuest,
                    didMutateStoredSession = true,
                )
            } else {
                AuthRestoreOutcome.None
            }
        }
        if (serverInfo?.areLocalAccountsExplicitlyDisabled == true) {
            return AuthRestoreOutcome.NeedsReauth(
                message = "Local accounts are disabled on this server.",
                requiresPasswordPrompt = false,
                didMutateStoredSession = didMutateStoredSession,
            )
        }
        if (!isPasswordReauthPermitted(canonicalServerKey, normalizedTarget, explicitRememberPassword)) {
            return if (didMutateStoredSession) {
                AuthRestoreOutcome.NeedsReauth(
                    message = "Your session expired. Please sign in again.",
                    requiresPasswordPrompt = requireNonGuest,
                    didMutateStoredSession = true,
                )
            } else {
                AuthRestoreOutcome.None
            }
        }
        val savedPassword = try {
            withContext(ioDispatcher) {
                val owner = sessionCredentialStore.loadSavedPasswordUsername(canonicalServerKey)
                if (owner == null || owner != normalizedTarget) {
                    null
                } else {
                    sessionCredentialStore.loadPassword(canonicalServerKey, normalizedTarget)
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: SessionCredentialStoreUnavailableException) {
            return AuthRestoreOutcome.Locked
        } ?: return if (didMutateStoredSession) {
            AuthRestoreOutcome.NeedsReauth(
                message = "Your session expired. Please sign in again.",
                requiresPasswordPrompt = requireNonGuest,
                didMutateStoredSession = true,
            )
        } else {
            AuthRestoreOutcome.None
        }

        if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
            throw CancellationException("Connect superseded")
        }
        val cleanDisplayName = displayNameHint?.trim()
            ?.takeIf { it.isNotEmpty() && !it.startsWith("usr_") && it != normalizedTarget }
        return try {
            val reauth = client.createAuthSession(
                AuthSessionRequest(
                    mode = AccountAuthMode.LOCAL_LOGIN.wireValue,
                    displayName = cleanDisplayName,
                    username = normalizedTarget,
                    password = savedPassword,
                ),
            )
            if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                throw CancellationException("Connect superseded")
            }
            val updated = StoredAuthSession(
                serverUrl = canonicalServerKey,
                user = reauth.user,
                accessToken = reauth.accessToken,
                accessExpiresAt = reauth.accessExpiresAt,
                refreshToken = reauth.refreshToken,
                refreshExpiresAt = reauth.refreshExpiresAt,
                familyId = reauth.familyId,
                authMethod = reauth.authMethod,
            )
            val warning = try {
                withContext(ioDispatcher) {
                    if (isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                        sessionCredentialStore.save(updated)
                    }
                }
                null
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: SessionCredentialStoreUnavailableException) {
                "Signed in for this session, but couldn't save login to Android Keystore."
            }
            if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                throw CancellationException("Connect superseded")
            }
            AuthRestoreOutcome.Restored(
                session = updated,
                saveWarning = warning,
                didMutateStoredSession = true,
            )
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (err: Throwable) {
            if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                throw CancellationException("Connect superseded")
            }
            val httpErr = err as? MumboApiException.HttpError
            if (httpErr == null || httpErr.statusCode >= 500) {
                AuthRestoreOutcome.Locked
            } else {
                AuthRestoreOutcome.NeedsReauth(
                    message = AccountAuthErrorMapper.userMessage(httpErr),
                    requiresPasswordPrompt = requireNonGuest,
                    didMutateStoredSession = didMutateStoredSession,
                )
            }
        }
    }

    private suspend fun restoreAuthSessionForConnect(
        client: MumboControlPlaneClient,
        canonicalServerKey: String,
        serverInfo: ServerInfo?,
        expectedUsername: String?,
        requireNonGuest: Boolean,
        explicitRememberPassword: Boolean?,
        displayNameHint: String?,
        expectedConnectGen: Long,
        expectedAuthGen: Long,
        expectedScopeGen: Long,
    ): AuthRestoreOutcome {
        val stored = try {
            withContext(ioDispatcher) {
                sessionCredentialStore.load(canonicalServerKey)
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: SessionCredentialStoreUnavailableException) {
            return AuthRestoreOutcome.Locked
        }

        if (stored == null || stored.isGuest) {
            return if (expectedUsername != null) {
                tryRememberedPasswordReauth(
                    client = client,
                    canonicalServerKey = canonicalServerKey,
                    serverInfo = serverInfo,
                    targetUsername = expectedUsername,
                    displayNameHint = displayNameHint,
                    explicitRememberPassword = explicitRememberPassword,
                    requireNonGuest = requireNonGuest,
                    expectedConnectGen = expectedConnectGen,
                    expectedAuthGen = expectedAuthGen,
                    expectedScopeGen = expectedScopeGen,
                    didMutateStoredSession = false,
                )
            } else {
                AuthRestoreOutcome.None
            }
        }

        val storedUsername = AccountAuthValidation.normalizedUsername(stored.user.username)
        // Strict cross-account isolation: never reuse another user's cached session for an Account bookmark.
        if (expectedUsername != null && (storedUsername.isEmpty() || storedUsername != expectedUsername)) {
            return tryRememberedPasswordReauth(
                client = client,
                canonicalServerKey = canonicalServerKey,
                serverInfo = serverInfo,
                targetUsername = expectedUsername,
                displayNameHint = displayNameHint,
                explicitRememberPassword = explicitRememberPassword,
                requireNonGuest = requireNonGuest,
                expectedConnectGen = expectedConnectGen,
                expectedAuthGen = expectedAuthGen,
                expectedScopeGen = expectedScopeGen,
                didMutateStoredSession = false,
            )
        }

        val fallbackUsername = expectedUsername ?: storedUsername
        val needsProactiveRefresh = stored.accessToken.isBlank() ||
            isAccessTokenExpiringSoon(stored.accessExpiresAt, authWallClockMs())

        if (needsProactiveRefresh) {
            return refreshOrReauthForConnect(
                client = client,
                stored = stored,
                canonicalServerKey = canonicalServerKey,
                serverInfo = serverInfo,
                targetUsername = fallbackUsername,
                displayNameHint = displayNameHint,
                explicitRememberPassword = explicitRememberPassword,
                requireNonGuest = requireNonGuest,
                expectedConnectGen = expectedConnectGen,
                expectedAuthGen = expectedAuthGen,
                expectedScopeGen = expectedScopeGen,
            )
        }

        return try {
            val me = client.getAuthMe(stored.accessToken)
            if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                return AuthRestoreOutcome.None
            }
            val refreshedMeta = stored.copy(
                user = me.user,
                accessExpiresAt = me.accessExpiresAt,
                familyId = me.familyId,
                authMethod = me.authMethod,
            )
            var didMutate = false
            var warning: String? = null
            if (refreshedMeta != stored) {
                try {
                    withContext(ioDispatcher) {
                        if (isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                            sessionCredentialStore.save(refreshedMeta)
                        }
                    }
                    didMutate = true
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: SessionCredentialStoreUnavailableException) {
                    warning = "Signed in for this session, but couldn't save login to Android Keystore."
                }
                if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                    return AuthRestoreOutcome.None
                }
            }
            if (explicitRememberPassword == false && warning == null && fallbackUsername.isNotEmpty()) {
                clearMatchingBookmarkRememberFlags(canonicalServerKey, fallbackUsername)
                cleanupOrphanedAccountPassword(canonicalServerKey)
            }
            AuthRestoreOutcome.Restored(
                session = refreshedMeta,
                saveWarning = warning,
                didMutateStoredSession = didMutate,
            )
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (err: Throwable) {
            if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                return AuthRestoreOutcome.None
            }
            val httpErr = err as? MumboApiException.HttpError
            if (httpErr?.isAuthSessionInvalid == true) {
                refreshOrReauthForConnect(
                    client = client,
                    stored = stored,
                    canonicalServerKey = canonicalServerKey,
                    serverInfo = serverInfo,
                    targetUsername = fallbackUsername,
                    displayNameHint = displayNameHint,
                    explicitRememberPassword = explicitRememberPassword,
                    requireNonGuest = requireNonGuest,
                    expectedConnectGen = expectedConnectGen,
                    expectedAuthGen = expectedAuthGen,
                    expectedScopeGen = expectedScopeGen,
                )
            } else {
                // Transient outage/5xx: keep stored session locked rather than downgrading to Guest.
                AuthRestoreOutcome.Locked
            }
        }
    }

    private suspend fun refreshOrReauthForConnect(
        client: MumboControlPlaneClient,
        stored: StoredAuthSession,
        canonicalServerKey: String,
        serverInfo: ServerInfo?,
        targetUsername: String,
        displayNameHint: String?,
        explicitRememberPassword: Boolean?,
        requireNonGuest: Boolean,
        expectedConnectGen: Long,
        expectedAuthGen: Long,
        expectedScopeGen: Long,
    ): AuthRestoreOutcome {
        if (stored.refreshToken.isNotBlank()) {
            try {
                val rotated = client.refreshAuthSession(
                    AuthRefreshRequest(refreshToken = stored.refreshToken),
                )
                if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                    return AuthRestoreOutcome.None
                }
                val updated = StoredAuthSession(
                    serverUrl = canonicalServerKey,
                    user = rotated.user,
                    accessToken = rotated.accessToken,
                    accessExpiresAt = rotated.accessExpiresAt,
                    refreshToken = rotated.refreshToken,
                    refreshExpiresAt = rotated.refreshExpiresAt,
                    familyId = rotated.familyId,
                    authMethod = rotated.authMethod,
                )
                var warning: String? = null
                try {
                    withContext(ioDispatcher) {
                        if (isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                            sessionCredentialStore.save(updated)
                        }
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: SessionCredentialStoreUnavailableException) {
                    warning = "Signed in for this session, but couldn't save login to Android Keystore."
                }
                if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                    return AuthRestoreOutcome.None
                }
                if (explicitRememberPassword == false && warning == null && targetUsername.isNotEmpty()) {
                    clearMatchingBookmarkRememberFlags(canonicalServerKey, targetUsername)
                    cleanupOrphanedAccountPassword(canonicalServerKey)
                }
                return AuthRestoreOutcome.Restored(
                    session = updated,
                    saveWarning = warning,
                    didMutateStoredSession = true,
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (refreshErr: Throwable) {
                if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                    return AuthRestoreOutcome.None
                }
                if ((refreshErr as? MumboApiException.HttpError)?.isAuthSessionInvalid == true) {
                    withContext(ioDispatcher) {
                        if (isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                            sessionCredentialStore.clear(canonicalServerKey)
                        }
                    }
                    if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                        return AuthRestoreOutcome.None
                    }
                    return tryRememberedPasswordReauth(
                        client = client,
                        canonicalServerKey = canonicalServerKey,
                        serverInfo = serverInfo,
                        targetUsername = targetUsername,
                        displayNameHint = displayNameHint,
                        explicitRememberPassword = explicitRememberPassword,
                        requireNonGuest = requireNonGuest,
                        expectedConnectGen = expectedConnectGen,
                        expectedAuthGen = expectedAuthGen,
                        expectedScopeGen = expectedScopeGen,
                        didMutateStoredSession = true,
                    )
                } else {
                    // Transient outage/5xx: keep stored session locked rather than downgrading to Guest.
                    return AuthRestoreOutcome.Locked
                }
            }
        }
        // No refresh token available: clear dead session (keep opted-in password for re-auth).
        withContext(ioDispatcher) {
            if (isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
                sessionCredentialStore.clear(canonicalServerKey)
            }
        }
        if (!isConnectStillCurrent(expectedConnectGen, expectedScopeGen, expectedAuthGen)) {
            return AuthRestoreOutcome.None
        }
        return tryRememberedPasswordReauth(
            client = client,
            canonicalServerKey = canonicalServerKey,
            serverInfo = serverInfo,
            targetUsername = targetUsername,
            displayNameHint = displayNameHint,
            explicitRememberPassword = explicitRememberPassword,
            requireNonGuest = requireNonGuest,
            expectedConnectGen = expectedConnectGen,
            expectedAuthGen = expectedAuthGen,
            expectedScopeGen = expectedScopeGen,
            didMutateStoredSession = true,
        )
    }

    private suspend fun reMintActiveChannelAfterAuthChange(
        client: MumboControlPlaneClient,
        channel: Channel,
        session: StoredAuthSession,
        expectedAuthGen: Long,
        expectedScopeGen: Long,
        expectedServerKey: String,
        saveWarning: String?,
    ) {
        val previousIdentity = activeJoinTokenIdentity ?: _uiState.value.activeBookmark?.identity?.trim()
        val activeDirectPeerBefore = _uiState.value.activeDirectPeer?.trim()?.takeIf { it.isNotEmpty() }
        val safeDisplayName = preferredDisplayLabel(
            displayName = session.user.displayName,
            username = session.user.username,
            userId = session.user.userId,
            isGuest = session.isGuest,
        )
        try {
            val tokenResult = client.createChannelTokenWithTiming(
                channelId = channel.id,
                request = CreateTokenRequest(
                    identity = session.user.userId,
                    displayName = safeDisplayName,
                    preferredAudioMixMode = currentPreferredDownlinkAudioMode(),
                ),
                bearerToken = session.accessToken,
            )
            if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, expectedServerKey)) return
            if (_uiState.value.activeChannelId != channel.id) return
            val joinToken = tokenResult.token
            val confirmedIdentity = joinToken.identity.ifBlank { session.user.userId }
            setActiveJoinTokenBinding(joinToken.token, confirmedIdentity)
            activeVoiceNodeUrl = joinToken.url
            if (previousIdentity != confirmedIdentity) {
                val hydratedOverrides = _uiState.value.activeBookmark?.baseUrl?.let {
                    mergePersistedOverridesForServer(it)
                } ?: _uiState.value.userAudioOverrides
                hasPendingPreJoinE2EEConfig = false
                var channelIsE2EE = joinToken.isE2EEChannel || channel.isE2EEChannel
                val initialRouting = audioMixCoordinator.configureForChannelJoin(
                    channelId = channel.id,
                    listenerIdentity = confirmedIdentity,
                    audioMix = joinToken.audioMix,
                    isE2EE = channelIsE2EE,
                    serverSupportsAudioMix = _uiState.value.serverInfo?.supportsServerAudioMix == true ||
                        joinToken.audioMix != null,
                    userPreferredMode = currentPreferredDownlinkAudioMode(),
                    persistedManualSplits = hydratedOverrides.filterValues { it.isSplit }.keys,
                    persistedAudioPreferences = hydratedOverrides,
                    enabledFxIdentities = hydratedOverrides.filterValues { it.hasLocalFx }.keys,
                    emitStatus = false,
                )
                voiceTransport.applyDownlinkAudioRouting(initialRouting, reconcileActiveRoom = false)
                voiceTransport.connect(joinToken)
                if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, expectedServerKey)) return
                if (_uiState.value.activeChannelId != channel.id) return
                if (!channelIsE2EE && voiceTransport.state.value.e2eeEnabled) {
                    channelIsE2EE = true
                    audioMixCoordinator.handleE2EEActivated()
                }
                _uiState.update {
                    it.copy(
                        isActiveChannelE2EE = channelIsE2EE,
                        userAudioOverrides = hydratedOverrides,
                        downlinkAudioStatus = audioMixCoordinator.currentStatus,
                    )
                }
                audioMixCoordinator.setServerSync(createAudioMixServerSync(client))
                val initialRemoteIds = voiceTransport.state.value.participants
                    .asSequence()
                    .map { it.id }
                    .filter { id ->
                        id.isNotBlank() &&
                            id != confirmedIdentity &&
                            !AudioMixSubscriptionRouter.isMixerServiceParticipant(
                                id,
                                audioMixCoordinator.currentStatus.mixerIdentity,
                            )
                    }
                    .toSet()
                audioMixCoordinator.hydrateAfterChannelJoin(remoteIdentities = initialRemoteIds)
            } else if (joinToken.isE2EEChannel || joinToken.audioMix?.reason == AudioMixReason.E2EE) {
                _uiState.update { it.copy(isActiveChannelE2EE = true) }
                audioMixCoordinator.handleE2EEActivated()
            }
            scheduleJoinTokenRefresh(
                channel = channel,
                joinToken = joinToken,
                expectedSwitchGen = channelSwitchGen,
                expectedScopeGen = expectedScopeGen,
                expectedAuthGen = expectedAuthGen,
            )
            startEventSync(client)
            loadChannelHistory(channel.id)
            refreshChannelReadCursors(channel.id)
            refreshChannels()
            loadDirectConversations()
            if (activeDirectPeerBefore != null) {
                loadDirectMessages(activeDirectPeerBefore)
            }
            if (saveWarning != null) {
                showFeedback(FeedbackType.Info, saveWarning)
            } else {
                showFeedback(FeedbackType.Success, "Signed in as $safeDisplayName.")
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Throwable) {
            if (!isAuthGuardValid(expectedAuthGen, expectedScopeGen, expectedServerKey)) return
            // Critical invariant: NEVER reuse a stale Guest join token after re-mint fails.
            clearActiveJoinTokenBinding()
            activeVoiceNodeUrl = null
            resetAudioMixSessionState(resetServerCapabilities = false)
            runCatching { voiceTransport.disconnectSplitStreamRoom() }
            runCatching { voiceTransport.disconnect() }
            _uiState.update {
                it.copy(
                    activeChannelId = null,
                    isActiveChannelE2EE = false,
                    downlinkAudioStatus = audioMixCoordinator.currentStatus,
                    mediaQoS = null,
                    isScreenSharing = false,
                )
            }
            startEventSync(client)
            showFeedback(
                FeedbackType.Error,
                "Signed in, but failed to refresh channel session. Rejoin #${channel.name} to continue.",
            )
        }
    }

    private fun setActiveJoinTokenBinding(token: String, identity: String) {
        val cleanToken = token.trim()
        val cleanIdentity = identity.trim()
        activeJoinToken = cleanToken.takeIf { it.isNotEmpty() }
        activeJoinTokenIdentity = cleanIdentity.takeIf { it.isNotEmpty() }
        _uiState.update { current ->
            if (current.activeJoinTokenIdentity == activeJoinTokenIdentity) {
                current
            } else {
                current.copy(activeJoinTokenIdentity = activeJoinTokenIdentity)
            }
        }
    }

    private fun clearActiveJoinTokenBinding() {
        activeJoinToken = null
        activeJoinTokenIdentity = null
        _uiState.update { current ->
            if (current.activeJoinTokenIdentity == null) {
                current
            } else {
                current.copy(activeJoinTokenIdentity = null)
            }
        }
    }

    private fun isAuthGuardValid(
        expectedAuthGen: Long,
        expectedScopeGen: Long,
        expectedServerKey: String,
    ): Boolean {
        if (authSessionGeneration != expectedAuthGen) return false
        if (sessionScopeGeneration != expectedScopeGen) return false
        val currentServerKey = _uiState.value.activeBookmark?.baseUrl
            ?.let { canonicalAuthServerUrl(it) }
            ?: return false
        return currentServerKey == expectedServerKey
    }

    private fun authSummaryFrom(session: StoredAuthSession): ResolvedAccountSummary =
        ResolvedAccountSummary(
            userId = session.user.userId,
            displayName = preferredDisplayLabel(
                displayName = session.user.displayName,
                username = session.user.username,
                userId = session.user.userId,
                isGuest = session.isGuest,
            ),
            username = session.user.username,
            provider = session.user.provider,
            authMethod = session.authMethod,
            expiresAt = session.accessExpiresAt,
        )

    private fun appendSystemMessage(
        existing: Map<String, List<ChannelChatMessage>>,
        channelId: String,
        body: String,
    ): Map<String, List<ChannelChatMessage>> {
        val currentList = existing[channelId].orEmpty()
        // Deduplicate adjacent identical system events (`screens-catalog.md` §5).
        if (currentList.lastOrNull()?.let { it.isSystem && it.body == body } == true) {
            return existing
        }
        val msg = ChannelChatMessage(
            id = UUID.randomUUID().toString(),
            channelId = channelId,
            senderId = "system",
            senderName = "System",
            body = body,
            timestampLabel = formatTimestamp(),
            isSystem = true,
            timestampEpochMs = System.currentTimeMillis(),
        )
        return existing + (channelId to (currentList + msg))
    }

    private fun formatTimestamp(): String {
        val formatter = SimpleDateFormat("HH:mm", Locale.US)
        return formatter.format(Date())
    }

    companion object {
        private const val PRESENCE_POLL_INTERVAL_MS = 10_000L
        internal const val POST_JOIN_REFRESH_DELAY_MS = 280L
        private val DEFAULT_CHANNEL_SWITCH_STATUS = ChannelSwitchStatus()

        /**
         * Formats an error from `POST /api/v1/channels/{id}/participants/{identity}/move`
         * (or moderator fallback) without exposing passwords, JWTs, or admin tokens.
         */
        fun describeMoveError(
            error: Throwable,
            explicitSecret: String? = null,
            joinToken: String? = null,
        ): String {
            fun clean(raw: String): String {
                var text = raw
                val cleanJoin = joinToken?.trim()
                if (!cleanJoin.isNullOrEmpty()) {
                    text = text.replace(cleanJoin, "<redacted>")
                }
                return ChannelSwitchStatus.sanitizeErrorMessage(text, explicitSecret)
            }

            val http = error as? MumboApiException.HttpError
                ?: return "Move failed: ${clean(error.message ?: "Unexpected error")}"
            return when (http.statusCode to http.code) {
                400 to "invalid_channel_id" -> "Invalid source or target channel."
                400 to "invalid_identity" -> "Invalid participant identity."
                400 to "invalid_reason" -> "Move reason must be 256 characters or fewer."
                400 to "invalid_request" -> if (http.detailMessage.isBlank()) "Invalid move request." else clean(http.detailMessage)
                401 to "unauthorized" -> "Your voice session expired. Rejoin a channel and try again."
                403 to "move_permission_denied" -> "You need Move permission on both the source and target channels."
                403 to "permission_denied" -> "That participant does not have permission to enter the target channel."
                403 to "user_deactivated" -> "That account is deactivated and cannot be moved."
                403 to "channel_password_required" -> "Target channel requires a password."
                403 to "invalid_channel_password" -> "Incorrect target channel password."
                403 to "forbidden" -> if (http.detailMessage.isBlank()) "Move forbidden." else clean(http.detailMessage)
                404 to "channel_not_found" -> "Target channel was not found."
                404 to "participant_not_found" -> "Participant is no longer in the source channel."
                409 to "channel_full" -> "Target channel is full."
                409 to "rpc_switch_rejected" -> "The participant's client rejected the channel switch."
                429 to "rate_limited" -> "Too many move requests. Please wait a moment and try again."
                501 to "livekit_rpc_unsupported" -> "Server does not support moving participants in this mode."
                502 to "livekit_error" -> "Media server error while moving participant."
                503 to "auth_unavailable", 503 to "livekit_unavailable" -> "Server is temporarily unavailable. Please try again."
                504 to "rpc_timeout" -> "Move timed out waiting for the participant's client."
                else -> if (http.detailMessage.isBlank()) {
                    "Move failed (HTTP ${http.statusCode}: ${clean(http.code)})."
                } else {
                    clean(http.detailMessage)
                }
            }
        }

        private const val SPECULATIVE_TOKEN_MAX_AGE_NS = 30_000_000_000L
        internal const val SERVER_STATUS_REFRESH_INTERVAL_MS = 30_000L
        internal const val SERVER_RTT_REFRESH_INTERVAL_MS = 1_000L
        internal const val SERVER_STATUS_RECOVERY_COOLDOWN_MS = 5_000L
        internal const val QUICK_CONNECT_DEBOUNCE_MS = 350L
        internal const val STATUS_RATE_LIMIT_BACKOFF_MS = 60_000L
        internal const val PROACTIVE_REFRESH_LEEWAY_MS = 60_000L
        internal const val MIN_JOIN_TOKEN_REFRESH_DELAY_MS = 10_000L
        private const val MAX_RECENT_BOOKMARKS = 10

        private fun elapsedMsSince(startNs: Long): Double =
            ((System.nanoTime() - startNs).coerceAtLeast(0L)) / 1_000_000.0

        private fun mergeJoinTiming(
            tokenTiming: JoinTimingDiagnostics?,
            transportTiming: JoinTimingDiagnostics?,
            fallbackTimeToEnterMs: Double?,
        ): JoinTimingDiagnostics = JoinTimingDiagnostics(
            serverConnectMs = tokenTiming?.serverConnectMs ?: transportTiming?.serverConnectMs,
            tokenMintMs = tokenTiming?.tokenMintMs ?: transportTiming?.tokenMintMs,
            serverAclMs = tokenTiming?.serverAclMs ?: transportTiming?.serverAclMs,
            serverConflictMs = tokenTiming?.serverConflictMs ?: transportTiming?.serverConflictMs,
            serverMintMs = tokenTiming?.serverMintMs ?: transportTiming?.serverMintMs,
            audioPrepMs = transportTiming?.audioPrepMs ?: tokenTiming?.audioPrepMs,
            roomConnectMs = transportTiming?.roomConnectMs ?: tokenTiming?.roomConnectMs,
            audioSubscribeMs = transportTiming?.audioSubscribeMs ?: tokenTiming?.audioSubscribeMs,
            micPublishMs = transportTiming?.micPublishMs ?: tokenTiming?.micPublishMs,
            timeToEnterMs = fallbackTimeToEnterMs ?: transportTiming?.timeToEnterMs ?: tokenTiming?.timeToEnterMs,
            totalReadyMs = transportTiming?.totalReadyMs ?: tokenTiming?.totalReadyMs,
        )

        fun factory(
            voiceTransport: VoiceTransport,
            apiClientFactory: (ServerBookmark) -> MumboControlPlaneClient = { bookmark ->
                MumboApiClient(
                    baseUrl = bookmark.baseUrl,
                    client = MumboApiClient.sharedHttpClient(),
                )
            },
            appUpdateService: AppUpdateService? = null,
            currentVersionName: String = "0.1.0",
            currentVersionCode: Long = 1L,
            preferredAbi: String = "arm64-v8a",
            updatesCacheDir: File? = null,
            sessionCredentialStore: SessionCredentialStore = InMemorySessionCredentialStore(),
            audioMixPreferencesStore: AudioMixPreferencesStore = InMemoryAudioMixPreferencesStore(),
        ): ViewModelProvider.Factory = object : ViewModelProvider.Factory {
            @Suppress("UNCHECKED_CAST")
            override fun <T : ViewModel> create(modelClass: Class<T>): T {
                require(modelClass.isAssignableFrom(ChannelSessionViewModel::class.java)) {
                    "Unsupported ViewModel class: ${modelClass.name}"
                }
                return ChannelSessionViewModel(
                    voiceTransport = voiceTransport,
                    apiClientFactory = apiClientFactory,
                    appUpdateService = appUpdateService,
                    currentVersionName = currentVersionName,
                    currentVersionCode = currentVersionCode,
                    preferredAbi = preferredAbi,
                    updatesCacheDir = updatesCacheDir,
                    sessionCredentialStore = sessionCredentialStore,
                    audioMixPreferencesStore = audioMixPreferencesStore,
                ) as T
            }
        }
    }

    // ---- In-App APK Updater Actions (ADR 0007, docs/ui-reference/in-app-updates/README.md) ----

    fun openUpdateSheet() {
        _uiState.update { current ->
            current.copy(updateState = current.updateState.copy(isSheetVisible = true))
        }
    }

    fun dismissUpdateSheet() {
        _uiState.update { current ->
            current.copy(updateState = current.updateState.copy(isSheetVisible = false))
        }
    }

    fun setCanRequestPackageInstalls(allowed: Boolean) {
        _uiState.update { current ->
            if (current.updateState.canRequestPackageInstalls == allowed) {
                current
            } else {
                current.copy(
                    updateState = current.updateState.copy(canRequestPackageInstalls = allowed),
                )
            }
        }
    }

    fun setUpdateChannel(channel: UpdateChannel) {
        _uiState.update { current ->
            if (current.updateState.channel == channel) {
                current
            } else {
                current.copy(
                    updateState = current.updateState.copy(
                        channel = channel,
                        errorMessage = null,
                    ),
                )
            }
        }
    }

    fun setAutoCheckUpdatesEnabled(enabled: Boolean) {
        _uiState.update { current ->
            current.copy(
                updateState = current.updateState.copy(autoCheckEnabled = enabled),
            )
        }
    }

    fun applyCustomUpdateManifestUrl(rawUrl: String) {
        val trimmed = rawUrl.trim()
        val validationError = UpdateSheetPolicy.validateCustomManifestUrl(trimmed)
        if (validationError != null) {
            _uiState.update { current ->
                current.copy(
                    updateState = current.updateState.copy(customManifestUrlError = validationError),
                )
            }
            return
        }
        _uiState.update { current ->
            current.copy(
                updateState = current.updateState.copy(
                    customManifestUrl = trimmed,
                    customManifestUrlError = null,
                    errorMessage = null,
                ),
            )
        }
    }

    fun resetCustomUpdateManifestUrl() {
        _uiState.update { current ->
            current.copy(
                updateState = current.updateState.copy(
                    customManifestUrl = "",
                    customManifestUrlError = null,
                ),
            )
        }
    }

    fun skipAvailableUpdate() {
        _uiState.update { current ->
            val u = current.updateState
            val version = u.manifest?.version ?: return@update current
            if (u.isMandatory) return@update current
            current.copy(
                updateState = u.copy(
                    skippedVersion = version,
                    phase = UpdateInstallPhase.IDLE,
                    manifest = null,
                    artifact = null,
                    isMandatory = false,
                    isSheetVisible = false,
                ),
            )
        }
    }

    fun clearSkippedUpdateVersion() {
        _uiState.update { current ->
            current.copy(
                updateState = current.updateState.copy(skippedVersion = null),
            )
        }
    }

    fun reportUpdateInstallError(message: String) {
        val redacted = UpdateSheetPolicy.redactErrorMessage(message)
        _uiState.update { current ->
            current.copy(
                updateState = current.updateState.copy(
                    phase = UpdateInstallPhase.FAILED,
                    errorMessage = redacted,
                    isSheetVisible = true,
                ),
            )
        }
    }

    /**
     * Checks for updates automatically only when auto-check is enabled, no check/download/verify
     * is currently busy, and at least [updateAutoCheckIntervalMs] (`4 h` default) has elapsed
     * since the previous check.
     */
    fun checkForUpdatesIfStale() {
        if (appUpdateService == null) return
        val snapshot = _uiState.value.updateState
        if (snapshot.isBusy) return
        if (!AppUpdateService.shouldRunAutoCheck(
                autoCheckEnabled = snapshot.autoCheckEnabled,
                lastCheckedAtMs = snapshot.lastCheckedAtMs,
                nowMs = updateClockMs(),
                intervalMs = updateAutoCheckIntervalMs,
            )
        ) {
            return
        }
        checkForUpdates(manual = false)
    }

    /**
     * Starts a foreground periodic update-check loop gated by `autoCheckEnabled` and non-overlapping
     * busy checks. Cancelled automatically on `onPause()`/`onStop()` and `onCleared()`.
     */
    fun startPeriodicUpdateChecks(initialDelayMs: Long = 0L) {
        stopPeriodicUpdateChecks()
        if (appUpdateService == null || updateAutoCheckIntervalMs <= 0L) return
        updatePeriodicJob = viewModelScope.launch {
            if (initialDelayMs > 0L) {
                delay(initialDelayMs)
            }
            while (isActive) {
                checkForUpdatesIfStale()
                delay(updateAutoCheckIntervalMs.coerceAtLeast(1L))
            }
        }
    }

    /**
     * Stops the foreground periodic OTA check loop.
     */
    fun stopPeriodicUpdateChecks() {
        updatePeriodicJob?.cancel()
        updatePeriodicJob = null
    }

    fun checkForUpdates(manual: Boolean = true) {
        val service = appUpdateService ?: return
        val snapshot = _uiState.value.updateState
        if (snapshot.isBusy) return

        val customUrl = snapshot.customManifestUrl.trim().ifEmpty { null }
        val validationError = customUrl?.let { UpdateSheetPolicy.validateCustomManifestUrl(it) }
        if (validationError != null) {
            _uiState.update { current ->
                current.copy(
                    updateState = current.updateState.copy(
                        customManifestUrlError = validationError,
                        phase = UpdateInstallPhase.FAILED,
                        errorMessage = validationError,
                    ),
                )
            }
            return
        }

        updateCheckJob?.cancel()
        _uiState.update { current ->
            current.copy(
                updateState = current.updateState.copy(
                    phase = UpdateInstallPhase.CHECKING,
                    errorMessage = null,
                    customManifestUrlError = null,
                    isSheetVisible = if (manual) true else current.updateState.isSheetVisible,
                ),
            )
        }

        updateCheckJob = viewModelScope.launch(ioDispatcher) {
            try {
                val result = service.checkForUpdate(
                    currentVersion = snapshot.currentVersion,
                    channel = snapshot.channel,
                    customManifestUrl = customUrl,
                    preferredAbi = preferredAbi,
                )
                val isVoiceActive = _uiState.value.connectionState is VoiceConnectionState.Connected
                _uiState.update { current ->
                    val u = current.updateState
                    val next = when (result) {
                        is UpdateCheckResult.UpToDate -> u.copy(
                            phase = UpdateInstallPhase.UP_TO_DATE,
                            lastCheckedAtMs = result.checkedAtMs,
                            manifest = null,
                            artifact = null,
                            isMandatory = false,
                            errorMessage = null,
                        )
                        is UpdateCheckResult.NoCompatibleArtifact -> u.copy(
                            phase = UpdateInstallPhase.UP_TO_DATE,
                            lastCheckedAtMs = result.checkedAtMs,
                            manifest = result.manifest,
                            artifact = null,
                            isMandatory = false,
                            errorMessage = null,
                        )
                        is UpdateCheckResult.UpdateAvailable -> {
                            val shouldPrompt = manual || UpdateSheetPolicy.shouldPromptUpdate(
                                manifestVersion = result.manifest.version,
                                currentVersion = result.currentVersion,
                                skippedVersion = u.skippedVersion,
                                isMandatory = result.isMandatory,
                            )
                            if (!shouldPrompt) {
                                u.copy(
                                    phase = UpdateInstallPhase.UP_TO_DATE,
                                    lastCheckedAtMs = result.checkedAtMs,
                                    errorMessage = null,
                                )
                            } else {
                                // Keep background non-mandatory update checks silent during active voice calls;
                                // mandatory updates (min_supported_version) surface immediately without killing audio.
                                val shouldShowSheet = manual || result.isMandatory || !isVoiceActive
                                u.copy(
                                    phase = UpdateInstallPhase.UPDATE_AVAILABLE,
                                    lastCheckedAtMs = result.checkedAtMs,
                                    manifest = result.manifest,
                                    artifact = result.artifact,
                                    isMandatory = result.isMandatory,
                                    downloadProgress = 0f,
                                    bytesReceived = 0L,
                                    totalBytes = result.artifact.sizeBytes ?: 0L,
                                    verifiedApkPath = null,
                                    deferredForActiveCall = isVoiceActive,
                                    errorMessage = null,
                                    isSheetVisible = if (shouldShowSheet) true else u.isSheetVisible,
                                )
                            }
                        }
                    }
                    current.copy(updateState = next)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                val redacted = UpdateSheetPolicy.redactErrorMessage(
                    err.message ?: "Unable to check for updates.",
                )
                _uiState.update { current ->
                    current.copy(
                        updateState = current.updateState.copy(
                            phase = UpdateInstallPhase.FAILED,
                            lastCheckedAtMs = updateClockMs(),
                            errorMessage = redacted,
                        ),
                    )
                }
            }
        }
    }

    fun downloadAvailableUpdate() {
        val service = appUpdateService ?: return
        val cacheDir = updatesCacheDir ?: return
        val snapshot = _uiState.value.updateState
        val artifact = snapshot.artifact ?: return
        if (snapshot.phase == UpdateInstallPhase.DOWNLOADING || snapshot.phase == UpdateInstallPhase.VERIFYING) {
            return
        }

        updateDownloadJob?.cancel()
        val total = artifact.sizeBytes ?: 0L
        _uiState.update { current ->
            current.copy(
                updateState = current.updateState.copy(
                    phase = UpdateInstallPhase.DOWNLOADING,
                    downloadProgress = 0f,
                    bytesReceived = 0L,
                    totalBytes = total,
                    verifiedApkPath = null,
                    errorMessage = null,
                ),
            )
        }

        updateDownloadJob = viewModelScope.launch(ioDispatcher) {
            try {
                val verifiedFile = service.downloadArtifact(
                    artifact = artifact,
                    targetDir = cacheDir,
                    onProgress = { received, expectedTotal ->
                        val ratio = if (expectedTotal > 0L) {
                            (received.toFloat() / expectedTotal.toFloat()).coerceIn(0f, 1f)
                        } else {
                            0f
                        }
                        _uiState.update { current ->
                            current.copy(
                                updateState = current.updateState.copy(
                                    phase = UpdateInstallPhase.DOWNLOADING,
                                    bytesReceived = received,
                                    totalBytes = expectedTotal,
                                    downloadProgress = ratio,
                                ),
                            )
                        }
                    },
                    onVerifying = {
                        _uiState.update { current ->
                            current.copy(
                                updateState = current.updateState.copy(
                                    phase = UpdateInstallPhase.VERIFYING,
                                    downloadProgress = 1f,
                                ),
                            )
                        }
                    },
                )
                val isVoiceActive = _uiState.value.connectionState is VoiceConnectionState.Connected
                _uiState.update { current ->
                    current.copy(
                        updateState = current.updateState.copy(
                            phase = UpdateInstallPhase.READY_TO_INSTALL,
                            downloadProgress = 1f,
                            bytesReceived = total,
                            totalBytes = total,
                            verifiedApkPath = verifiedFile.absolutePath,
                            deferredForActiveCall = isVoiceActive,
                            errorMessage = null,
                        ),
                    )
                }
            } catch (_: CancellationException) {
                _uiState.update { current ->
                    current.copy(
                        updateState = current.updateState.copy(
                            phase = UpdateInstallPhase.UPDATE_AVAILABLE,
                            downloadProgress = 0f,
                            bytesReceived = 0L,
                            verifiedApkPath = null,
                        ),
                    )
                }
            } catch (err: Throwable) {
                val redacted = when (err) {
                    is AppUpdateException -> UpdateSheetPolicy.redactErrorMessage(err.message ?: "Download failed.")
                    else -> UpdateSheetPolicy.redactErrorMessage(err.message ?: "Download failed.")
                }
                _uiState.update { current ->
                    current.copy(
                        updateState = current.updateState.copy(
                            phase = UpdateInstallPhase.FAILED,
                            downloadProgress = 0f,
                            bytesReceived = 0L,
                            verifiedApkPath = null,
                            errorMessage = redacted,
                        ),
                    )
                }
            }
        }
    }

    fun cancelUpdateDownload() {
        updateDownloadJob?.cancel()
        updateDownloadJob = null
    }
}
