package com.mumbo.feature.channels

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
import com.mumbo.core.network.MumboApiClient
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.MumboControlPlaneClient
import com.mumbo.core.network.PublicEvent
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.isValidAttachmentId
import com.mumbo.core.voice.ChannelSwitchPhase
import com.mumbo.core.voice.ChannelSwitchStatus
import com.mumbo.core.voice.E2EEConfig
import com.mumbo.core.voice.VoiceConnectionState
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
    private var lastEventId: String? = null
    private var muteBeforePtt: Boolean = false

    init {
        viewModelScope.launch {
            voiceTransport.state.collect { snapshot ->
                var disconnectedFromActive = false
                _uiState.update { current ->
                    val suppressDisconnect = current.switchStatus.isActive || current.switchStatus.isFailed
                    disconnectedFromActive = !suppressDisconnect && when (snapshot.connectionState) {
                        is VoiceConnectionState.Disconnected,
                        is VoiceConnectionState.Failed,
                        -> current.connectionState is VoiceConnectionState.Connected

                        else -> false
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
                        activeChannelId = nextActiveChannelId,
                        pendingAttachments = if (disconnectedFromActive) {
                            emptyList()
                        } else {
                            current.pendingAttachments
                        },
                    )
                }
                if (disconnectedFromActive) {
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

                // Clear prior room's uploads & attachment cache as the new room commits.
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
        cancelAllAttachmentUploads()
        clearSensitiveAttachmentState()
        viewModelScope.launch {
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
                    cancelAllAttachmentUploads()
                    clearSensitiveAttachmentState()
                    voiceTransport.disconnect()
                    _uiState.update {
                        it.copy(
                            activeChannelId = null,
                            mediaQoS = null,
                            pendingAttachments = emptyList(),
                            switchStatus = ChannelSwitchStatus(generation = channelSwitchGen),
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
                .onFailure { err ->
                    showFeedback(FeedbackType.Error, err.message ?: "Failed to stop screen share")
                }
        }
    }

    fun onScreenShareError(message: String) {
        showFeedback(FeedbackType.Error, message)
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
                _uiState.update { current ->
                    current.copy(
                        channels = current.channels.filterNot { it.id == deletedId },
                        presenceParticipants = current.presenceParticipants.filterNot { it.channelId == deletedId },
                    )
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
