package com.mumbo.feature.channels

import android.content.Intent
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import com.mumbo.core.network.AttachmentCache
import com.mumbo.core.network.AttachmentDownloadResult
import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.Channel
import com.mumbo.core.network.CreateChannelRequest
import com.mumbo.core.network.CreateMessageRequest
import com.mumbo.core.network.CreateTokenRequest
import com.mumbo.core.network.CreateWhipIngressRequest
import com.mumbo.core.network.LiveStream
import com.mumbo.core.network.LiveStreamPreset
import com.mumbo.core.network.MumboApiClient
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.isValidAttachmentId
import com.mumbo.core.voice.ChannelSwitchPhase
import com.mumbo.core.voice.ChannelSwitchStatus
import com.mumbo.core.voice.E2EEConfig
import com.mumbo.core.voice.ScreenSharePreset
import com.mumbo.core.voice.StreamAudioOverride
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceForegroundService
import com.mumbo.core.voice.VoiceTransport
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.UUID

class ChannelSessionViewModel(
    private val voiceTransport: VoiceTransport,
    private val apiClientFactory: (ServerBookmark) -> MumboControlPlaneClient = { bookmark ->
        MumboApiClient(baseUrl = bookmark.baseUrl)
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
) : ViewModel() {

    private data class PendingUploadSource(
        val rawBytes: ByteArray,
        val displayName: String,
        val mimeType: String?,
    )

    private val _uiState = MutableStateFlow(ChannelSessionUiState(bookmarks = initialBookmarks))
    val uiState: StateFlow<ChannelSessionUiState> = _uiState.asStateFlow()

    private var apiClient: MumboControlPlaneClient? = null
    // Strictly private in-memory bearer token; never expose in UI state, logs, or cache keys.
    private var activeJoinToken: String? = null
    private val pendingUploadSources = mutableMapOf<String, PendingUploadSource>()
    private val attachmentUploadJobs = mutableMapOf<String, Job>()
    private var sseJob: Job? = null
    private var pollingJob: Job? = null
    private var channelSwitchGen: Long = 0L
    private var channelSwitchJob: Job? = null
    private var whipRequestGen: Long = 0L
    private var lastEventId: String? = null
    private var muteBeforePtt: Boolean = false

    init {
        viewModelScope.launch {
            voiceTransport.state.collect { snapshot ->
                var disconnectedFromActive = false
                var previousSubscribed = emptySet<String>()
                _uiState.update { current ->
                    val suppressDisconnect = current.switchStatus.isActive || current.switchStatus.isFailed
                    disconnectedFromActive = !suppressDisconnect && when (snapshot.connectionState) {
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
                    current.copy(
                        connectionState = snapshot.connectionState,
                        mediaQoS = snapshot.mediaQoS,
                        isMuted = snapshot.isMuted,
                        isDeafened = snapshot.isDeafened,
                        isScreenSharing = snapshot.isScreenSharing,
                        isRecording = snapshot.isRecording,
                        e2eeEnabled = snapshot.e2eeEnabled,
                        availableAudioDevices = snapshot.availableAudioDevices,
                        selectedAudioDeviceId = snapshot.selectedAudioDeviceId,
                        voiceParticipants = snapshot.participants,
                        liveVideoTracks = snapshot.liveVideoTracks,
                        videoQoSByTrackSid = snapshot.videoQoSByTrackSid,
                        screenSharePreset = snapshot.screenSharePreset,
                        activeChannelId = nextActiveChannelId,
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
                    )
                }
                if (disconnectedFromActive) {
                    whipRequestGen += 1L
                    unsubscribeStreams(previousSubscribed)
                    cancelAllAttachmentUploads()
                    clearSensitiveAttachmentState()
                }
            }
        }
    }

    fun addBookmark(
        name: String,
        baseUrl: String,
        identity: String,
        displayName: String,
    ) {
        val cleanUrl = baseUrl.trim()
        val cleanIdentity = identity.trim()
        if (cleanUrl.isEmpty() || cleanIdentity.isEmpty()) {
            showFeedback(FeedbackType.Error, "Server URL and identity are required.")
            return
        }
        val bookmark = ServerBookmark(
            id = UUID.randomUUID().toString(),
            name = name.trim().ifEmpty { cleanUrl },
            baseUrl = cleanUrl,
            identity = cleanIdentity,
            displayName = displayName.trim().ifEmpty { cleanIdentity },
        )
        _uiState.update { it.copy(bookmarks = it.bookmarks + bookmark) }
        showFeedback(FeedbackType.Success, "Saved server ${bookmark.name}.")
    }

    fun removeBookmark(bookmarkId: String) {
        _uiState.update { current ->
            val remaining = current.bookmarks.filterNot { it.id == bookmarkId }
            current.copy(bookmarks = remaining)
        }
    }

    fun connectToServer(bookmark: ServerBookmark) {
        val hadActiveVoice = _uiState.value.activeChannelId != null ||
            _uiState.value.connectionState is VoiceConnectionState.Connected ||
            _uiState.value.switchStatus.isActive
        cancelActiveSwitch(resetStatus = true)
        clearLiveStageState(clearCatalog = true)
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        viewModelScope.launch {
            if (hadActiveVoice) {
                voiceTransport.disconnect()
            }
            _uiState.update {
                it.copy(
                    isLoading = true,
                    activeBookmark = bookmark,
                    activeChannelId = null,
                    pendingAttachments = emptyList(),
                    attachmentMetadataById = emptyMap(),
                    switchStatus = ChannelSwitchStatus(generation = channelSwitchGen),
                    feedback = null,
                )
            }
            val result = runCatching {
                val client = apiClientFactory(bookmark)
                apiClient = client
                client.healthz()
                val serverInfo = client.getServerInfo()
                val channels = client.listChannels()
                val presence = runCatching { client.listPresence() }.getOrDefault(emptyList())
                Triple(serverInfo, channels, presence)
            }
            result.onSuccess { (serverInfo, channels, presence) ->
                _uiState.update { current ->
                    val selected = current.selectedChannelId?.takeIf { id ->
                        channels.any { it.id == id }
                    } ?: serverInfo.rootChannelId.takeIf { id ->
                        channels.any { it.id == id }
                    } ?: channels.firstOrNull()?.id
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
                    current.copy(
                        serverInfo = serverInfo,
                        channels = channels,
                        presenceParticipants = presence,
                        selectedChannelId = selected,
                        chatMessagesByChannel = nextMessages,
                        isLoading = false,
                    )
                }
                startEventSync(apiClient ?: return@onSuccess)
            }.onFailure { err ->
                apiClient = null
                _uiState.update {
                    it.copy(
                        activeBookmark = null,
                        serverInfo = null,
                        channels = emptyList(),
                        presenceParticipants = emptyList(),
                        isLoading = false,
                        feedback = FeedbackMessage(
                            FeedbackType.Error,
                            err.message ?: "Failed to connect to server",
                        ),
                    )
                }
            }
        }
    }

    fun disconnectFromServer() {
        cancelActiveSwitch(resetStatus = true)
        stopEventSync()
        releasePtt()
        clearLiveStageState(clearCatalog = true)
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        viewModelScope.launch {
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
                    mediaQoS = null,
                    chatMessagesByChannel = emptyMap(),
                    pendingAttachments = emptyList(),
                    attachmentMetadataById = emptyMap(),
                    activeTab = ChannelTab.CHANNELS,
                    isPttPressed = false,
                    isScreenSharing = false,
                    isRecording = false,
                    e2eeEnabled = false,
                    isRefreshingChannels = false,
                    switchStatus = ChannelSwitchStatus(generation = channelSwitchGen),
                    availableAudioDevices = emptyList(),
                    selectedAudioDeviceId = null,
                    liveStreamsByChannel = emptyMap(),
                    liveConfigByChannel = emptyMap(),
                    liveVideoTracks = emptyList(),
                    videoQoSByTrackSid = emptyMap(),
                )
            }
        }
    }

    fun refreshChannels() {
        val client = apiClient ?: return
        viewModelScope.launch {
            _uiState.update { it.copy(isRefreshingChannels = true) }
            runCatching {
                val channels = client.listChannels()
                val presence = runCatching { client.listPresence() }.getOrDefault(emptyList())
                channels to presence
            }.onSuccess { (channels, presence) ->
                _uiState.update {
                    it.copy(
                        channels = channels,
                        presenceParticipants = presence,
                        isRefreshingChannels = false,
                    )
                }
            }.onFailure { err ->
                _uiState.update { it.copy(isRefreshingChannels = false) }
                showFeedback(FeedbackType.Error, err.message ?: "Failed to refresh channels")
            }
        }
    }

    fun selectChannel(channelId: String) {
        _uiState.update { it.copy(selectedChannelId = channelId) }
    }

    fun updateSearchQuery(query: String) {
        _uiState.update { it.copy(searchQuery = query) }
    }

    fun dismissChannelSwitch() {
        val current = _uiState.value.switchStatus
        if (current.isFailed) {
            _uiState.update {
                it.copy(switchStatus = ChannelSwitchStatus(generation = channelSwitchGen))
            }
        }
    }

    fun retryChannelSwitch() {
        val targetId = _uiState.value.switchStatus.targetChannelId ?: return
        val target = _uiState.value.channels.firstOrNull { it.id == targetId } ?: return
        joinChannel(target)
    }

    fun joinChannel(channel: Channel) {
        val client = apiClient ?: run {
            showFeedback(FeedbackType.Error, "Connect to a server before joining a channel.")
            return
        }
        val bookmark = _uiState.value.activeBookmark ?: return
        // Ignore duplicate tap for the exact channel already in flight; other channels supersede (latest-wins).
        if (_uiState.value.switchStatus.isTargeting(channel.id)) return

        channelSwitchGen += 1L
        val gen = channelSwitchGen
        channelSwitchJob?.cancel()
        channelSwitchJob = null
        voiceTransport.cancelChannelSwitch()

        // 0ms optimistic target highlight while keeping previous activeChannelId intact until commit.
        _uiState.update {
            it.copy(
                selectedChannelId = channel.id,
                switchStatus = ChannelSwitchStatus(
                    generation = gen,
                    targetChannelId = channel.id,
                    targetChannelName = channel.name,
                    phase = ChannelSwitchPhase.REQUESTING_TOKEN,
                    progress = ChannelSwitchPhase.REQUESTING_TOKEN.defaultProgress,
                ),
                feedback = null,
            )
        }

        channelSwitchJob = viewModelScope.launch {
            var pendingToken: String? = null
            try {
                val joinToken = client.createChannelToken(
                    channelId = channel.id,
                    request = CreateTokenRequest(
                        identity = bookmark.identity,
                        displayName = bookmark.displayName,
                    ),
                )
                pendingToken = joinToken.token
                if (gen != channelSwitchGen) return@launch

                _uiState.update { current ->
                    if (gen != channelSwitchGen) return@update current
                    current.copy(
                        switchStatus = ChannelSwitchStatus(
                            generation = gen,
                            targetChannelId = channel.id,
                            targetChannelName = channel.name,
                            phase = ChannelSwitchPhase.CONNECTING_MEDIA,
                            progress = ChannelSwitchPhase.CONNECTING_MEDIA.defaultProgress,
                        ),
                    )
                }

                voiceTransport.connect(joinToken)
                if (gen != channelSwitchGen) return@launch

                _uiState.update { current ->
                    if (gen != channelSwitchGen) return@update current
                    current.copy(
                        switchStatus = ChannelSwitchStatus(
                            generation = gen,
                            targetChannelId = channel.id,
                            targetChannelName = channel.name,
                            phase = ChannelSwitchPhase.FINALIZING,
                            progress = ChannelSwitchPhase.FINALIZING.defaultProgress,
                        ),
                    )
                }

                // Clear prior room's uploads, attachment cache, watched video, and any ephemeral WHIP secret as the new room commits.
                clearLiveStageState(clearCatalog = false)
                cancelAllAttachmentUploads()
                clearSensitiveAttachmentState()
                activeJoinToken = joinToken.token

                if (_uiState.value.transmitMode == TransmitMode.PTT && !_uiState.value.isPttPressed) {
                    voiceTransport.setMuted(true)
                    if (gen != channelSwitchGen) return@launch
                }

                _uiState.update { current ->
                    if (gen != channelSwitchGen) return@update current
                    val nextMsgs = appendSystemMessage(
                        existing = current.chatMessagesByChannel,
                        channelId = channel.id,
                        body = "Joined #${channel.name}",
                    )
                    current.copy(
                        activeChannelId = channel.id,
                        selectedChannelId = channel.id,
                        chatMessagesByChannel = nextMsgs,
                        switchStatus = ChannelSwitchStatus(
                            generation = gen,
                            targetChannelId = channel.id,
                            targetChannelName = channel.name,
                            phase = ChannelSwitchPhase.READY,
                            progress = 1f,
                        ),
                    )
                }
                _uiState.update { current ->
                    if (gen != channelSwitchGen) return@update current
                    current.copy(switchStatus = ChannelSwitchStatus(generation = gen))
                }
                refreshChannelLive(channel.id)
                showFeedback(FeedbackType.Success, "Joined ${channel.name}.")
            } catch (cancel: CancellationException) {
                if (gen != channelSwitchGen) {
                    return@launch
                }
                throw cancel
            } catch (err: Throwable) {
                if (gen != channelSwitchGen) return@launch
                if (_uiState.value.activeChannelId == null) {
                    clearSensitiveAttachmentState()
                }
                val safeMessage = redactToken(
                    err.message ?: "Failed to join ${channel.name}",
                    pendingToken,
                )
                _uiState.update { current ->
                    if (gen != channelSwitchGen) return@update current
                    current.copy(
                        switchStatus = ChannelSwitchStatus(
                            generation = gen,
                            targetChannelId = channel.id,
                            targetChannelName = channel.name,
                            phase = ChannelSwitchPhase.FAILED,
                            progress = current.switchStatus.clampedProgress,
                            errorMessage = safeMessage,
                        ),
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
        cancelActiveSwitch(resetStatus = true)
        releasePtt()
        clearLiveStageState(clearCatalog = false)
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        viewModelScope.launch {
            if (_uiState.value.isScreenSharing) {
                runCatching { voiceTransport.stopScreenShare() }
            }
            voiceTransport.disconnect()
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
                    isPttPressed = false,
                    mediaQoS = null,
                    pendingAttachments = emptyList(),
                    switchStatus = ChannelSwitchStatus(generation = channelSwitchGen),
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
    ) {
        val client = apiClient ?: return
        val cleanName = name.trim()
        if (cleanName.isEmpty()) {
            showFeedback(FeedbackType.Error, "Channel name must not be empty.")
            return
        }
        viewModelScope.launch {
            runCatching {
                client.createChannel(
                    CreateChannelRequest(
                        parentId = parentId.ifBlank { "root" },
                        name = cleanName,
                        description = description.trim(),
                        position = position.coerceAtLeast(0),
                        maxUsers = maxUsers.coerceAtLeast(0),
                    ),
                )
            }.onSuccess { created ->
                refreshChannels()
                showFeedback(FeedbackType.Success, "Created channel ${created.name}.")
            }.onFailure { err ->
                showFeedback(FeedbackType.Error, err.message ?: "Failed to create channel")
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
                val isDeletingSwitchTarget = _uiState.value.switchStatus.targetChannelId == channelId
                if (isDeletingActive || isDeletingSwitchTarget) {
                    cancelActiveSwitch(resetStatus = true)
                }
                if (isDeletingActive) {
                    releasePtt()
                    clearLiveStageState(clearCatalog = false)
                    cancelAllAttachmentUploads()
                    clearSensitiveAttachmentState()
                    voiceTransport.disconnect()
                    _uiState.update {
                        it.copy(
                            activeChannelId = null,
                            mediaQoS = null,
                            pendingAttachments = emptyList(),
                            switchStatus = ChannelSwitchStatus(generation = channelSwitchGen),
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
            runCatching { voiceTransport.setMuted(next) }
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
        _uiState.update { it.copy(activeTab = tab) }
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

    fun removePendingAttachment(localId: String) {
        attachmentUploadJobs.remove(localId)?.cancel()
        pendingUploadSources.remove(localId)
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

    suspend fun loadAttachmentBytes(
        attachmentId: String,
        variant: AttachmentVariant = AttachmentVariant.THUMB,
    ): ByteArray {
        require(isValidAttachmentId(attachmentId)) { "Invalid attachment ID" }
        val bookmark = _uiState.value.activeBookmark
        val serverUrl = bookmark?.baseUrl.orEmpty()
        val identity = bookmark?.identity.orEmpty()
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
                    result.bytes
                }
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (netErr: MumboApiException.NetworkError) {
            cached?.bytes ?: throw netErr
        }
    }

    fun sendChatMessage(rawBody: String) {
        val body = rawBody.trim()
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

        val channelId = state.currentChatChannelId ?: return
        val senderId = state.activeBookmark?.identity ?: "local"
        val senderName = state.activeBookmark?.displayName ?: "You"
        val clientMsgId = UUID.randomUUID().toString()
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
        )
        val sentLocalIds = readyAttachments.map { it.localId }.toSet()
        sentLocalIds.forEach { pendingUploadSources.remove(it) }
        _uiState.update { current ->
            val updated = current.chatMessagesByChannel[channelId].orEmpty() + message
            current.copy(
                chatMessagesByChannel = current.chatMessagesByChannel + (channelId to updated),
                pendingAttachments = current.pendingAttachments.filterNot { it.localId in sentLocalIds },
            )
        }

        val client = apiClient
        val token = activeJoinToken
        if (client != null && !token.isNullOrBlank()) {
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
                            attachmentIds = attachmentIds,
                        ),
                    )
                }.onFailure { err ->
                    if (err is CancellationException) throw err
                    if (err is UnsupportedOperationException) return@onFailure
                    if (err is MumboApiException.HttpError &&
                        (err.statusCode == 404 || err.statusCode == 405)
                    ) {
                        return@onFailure
                    }
                    showFeedback(
                        FeedbackType.Error,
                        redactToken(err.message ?: "Failed to sync message to server.", token),
                    )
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

    fun setUserVolume(userId: String, rawVolume: Float) {
        if (userId.isBlank()) return
        val snapped = UserAudioOverride.snapVolume(rawVolume)
        _uiState.update { current ->
            val existing = current.userAudioOverride(userId)
            val next = existing.copy(volume = snapped)
            val nextMap = if (next.isDefault) {
                current.userAudioOverrides - userId
            } else {
                current.userAudioOverrides + (userId to next)
            }
            current.copy(userAudioOverrides = nextMap)
        }
    }

    fun setUserLocallyMuted(userId: String, muted: Boolean) {
        if (userId.isBlank()) return
        _uiState.update { current ->
            val existing = current.userAudioOverride(userId)
            val next = existing.copy(isLocallyMuted = muted)
            val nextMap = if (next.isDefault) {
                current.userAudioOverrides - userId
            } else {
                current.userAudioOverrides + (userId to next)
            }
            current.copy(userAudioOverrides = nextMap)
        }
    }

    fun resetUserAudio(userId: String) {
        _uiState.update { current ->
            current.copy(userAudioOverrides = current.userAudioOverrides - userId)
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
     */
    fun startScreenShareWithGrant(permissionResultData: Intent) {
        val preset = _uiState.value.screenSharePreset
        viewModelScope.launch {
            runCatching {
                voiceTransport.startScreenShare(
                    permissionResultData = permissionResultData,
                    preset = preset,
                )
            }.onSuccess { started ->
                if (!started) {
                    VoiceForegroundService.screenShareGuard.reset()
                    showFeedback(FeedbackType.Error, "Join a voice channel before sharing your screen.")
                } else {
                    _uiState.value.activeChannelId?.let { refreshChannelLive(it) }
                }
            }.onFailure { err ->
                if (err is CancellationException) throw err
                VoiceForegroundService.screenShareGuard.reset()
                showFeedback(
                    FeedbackType.Error,
                    redactToken(err.message ?: "Unable to start screen share."),
                )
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
        val state = _uiState.value
        val stream = state.currentChannelLiveStreams.firstOrNull { it.streamId == streamId } ?: return
        val maxConcurrent = state.maxConcurrentLiveStreams
        val nextSubscribed = state.subscribedStreamIds.toMutableSet()
        var evictedStreamId: String? = null
        if (streamId !in nextSubscribed && nextSubscribed.size >= maxConcurrent) {
            evictedStreamId = nextSubscribed.firstOrNull { it != state.watchedStreamId }
                ?: nextSubscribed.firstOrNull()
            evictedStreamId?.let { nextSubscribed.remove(it) }
        }
        nextSubscribed.add(streamId)

        _uiState.update {
            it.copy(
                watchedStreamId = streamId,
                subscribedStreamIds = nextSubscribed,
            )
        }
        evictedStreamId?.let { evictedId ->
            resolveTrackSid(evictedId)?.let { voiceTransport.setVideoTrackSubscribed(it, false) }
        }
        resolveTrackSid(stream)?.let { voiceTransport.setVideoTrackSubscribed(it, true) }
    }

    fun stopWatchingStream(streamId: String? = _uiState.value.watchedStreamId) {
        val targetId = streamId ?: return
        val trackSid = resolveTrackSid(targetId)
        _uiState.update { current ->
            val nextSubscribed = current.subscribedStreamIds - targetId
            val nextWatched = if (current.watchedStreamId == targetId) {
                nextSubscribed.firstOrNull()
            } else {
                current.watchedStreamId
            }
            current.copy(
                watchedStreamId = nextWatched,
                subscribedStreamIds = nextSubscribed,
            )
        }
        trackSid?.let { voiceTransport.setVideoTrackSubscribed(it, false) }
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
            .onFailure { err ->
                showFeedback(FeedbackType.Error, err.message ?: "Invalid E2EE configuration")
            }
    }

    fun rotateE2EEKey(): Int? = voiceTransport.rotateE2EEKey()

    override fun onCleared() {
        cancelActiveSwitch(resetStatus = false)
        stopEventSync()
        clearLiveStageState(clearCatalog = true)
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
                val uploaded = client.uploadAttachment(
                    joinToken = token,
                    bytes = compressed.bytes,
                    filename = compressed.filename,
                    mimeType = compressed.mimeType,
                    channelId = _uiState.value.currentChatChannelId,
                )
                pendingUploadSources.remove(localId)
                _uiState.update { current ->
                    current.copy(
                        pendingAttachments = current.pendingAttachments.map { item ->
                            if (item.localId == localId) {
                                item.copy(
                                    status = PendingAttachmentStatus.Ready,
                                    attachmentId = uploaded.id,
                                    errorMessage = null,
                                )
                            } else {
                                item
                            }
                        },
                        attachmentMetadataById = current.attachmentMetadataById + (uploaded.id to uploaded),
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
        pendingUploadSources.clear()
    }

    private fun cancelActiveSwitch(resetStatus: Boolean = true) {
        channelSwitchGen += 1L
        val nextGen = channelSwitchGen
        channelSwitchJob?.cancel()
        channelSwitchJob = null
        voiceTransport.cancelChannelSwitch()
        if (resetStatus) {
            _uiState.update {
                it.copy(switchStatus = ChannelSwitchStatus(generation = nextGen))
            }
        }
    }

    private fun clearSensitiveAttachmentState() {
        activeJoinToken = null
        attachmentCache.clear()
    }

    private fun wipeEphemeralWhipSession() {
        _uiState.value.ephemeralWhipSession?.wipe()
        _uiState.update { it.copy(ephemeralWhipSession = null) }
    }

    private fun clearLiveStageState(clearCatalog: Boolean) {
        whipRequestGen += 1L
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
        return ChannelSwitchStatus.sanitizeErrorMessage(cleaned, explicitToken)
    }

    private fun startEventSync(client: MumboControlPlaneClient) {
        stopEventSync()
        sseJob = viewModelScope.launch {
            try {
                client.streamEvents(lastEventId = lastEventId).collect { event ->
                    lastEventId = event.id.toString()
                    applyPublicEvent(event)
                }
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Throwable) {
                startPollingFallback(client)
            }
        }
    }

    private fun startPollingFallback(client: MumboControlPlaneClient) {
        if (pollingJob?.isActive == true) return
        pollingJob = viewModelScope.launch {
            while (isActive && apiClient === client) {
                delay(PRESENCE_POLL_INTERVAL_MS)
                val presence = runCatching { client.listPresence() }.getOrNull()
                if (presence != null) {
                    _uiState.update { it.copy(presenceParticipants = presence) }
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
                    releasePtt()
                    clearLiveStageState(clearCatalog = false)
                    cancelAllAttachmentUploads()
                    clearSensitiveAttachmentState()
                }
                _uiState.update { current ->
                    current.copy(
                        channels = current.channels.filterNot { it.id == deletedId },
                        presenceParticipants = current.presenceParticipants.filterNot { it.channelId == deletedId },
                        liveStreamsByChannel = current.liveStreamsByChannel - deletedId,
                        liveConfigByChannel = current.liveConfigByChannel - deletedId,
                        activeChannelId = if (isDeletingActive) null else current.activeChannelId,
                        mediaQoS = if (isDeletingActive) null else current.mediaQoS,
                        pendingAttachments = if (isDeletingActive) emptyList() else current.pendingAttachments,
                    )
                }
                if (isDeletingActive) {
                    viewModelScope.launch {
                        runCatching { voiceTransport.disconnect() }
                    }
                }
            }

            PublicEvent.TYPE_PRESENCE_UPDATED -> {
                val nextParticipants = event.participants ?: return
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

    private fun showFeedback(type: FeedbackType, message: String) {
        _uiState.update { it.copy(feedback = FeedbackMessage(type, message)) }
    }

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

        fun factory(
            voiceTransport: VoiceTransport,
            apiClientFactory: (ServerBookmark) -> MumboControlPlaneClient = { bookmark ->
                MumboApiClient(baseUrl = bookmark.baseUrl)
            },
        ): ViewModelProvider.Factory = object : ViewModelProvider.Factory {
            @Suppress("UNCHECKED_CAST")
            override fun <T : ViewModel> create(modelClass: Class<T>): T {
                require(modelClass.isAssignableFrom(ChannelSessionViewModel::class.java)) {
                    "Unsupported ViewModel class: ${modelClass.name}"
                }
                return ChannelSessionViewModel(
                    voiceTransport = voiceTransport,
                    apiClientFactory = apiClientFactory,
                ) as T
            }
        }
    }
}
