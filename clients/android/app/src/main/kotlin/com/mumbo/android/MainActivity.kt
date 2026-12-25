package com.mumbo.android

import android.Manifest
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.core.content.ContextCompat
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import com.mumbo.android.ui.MumboTheme
import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.Channel
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceForegroundService
import com.mumbo.core.voice.VoiceNotificationActionListener
import com.mumbo.feature.channels.AndroidImageCompressor
import com.mumbo.feature.channels.ChannelSessionViewModel
import com.mumbo.feature.channels.ui.ChannelTreeScreen
import com.mumbo.feature.channels.ui.ServerListScreen
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.launch

class MainActivity : ComponentActivity() {

    private val viewModel: ChannelSessionViewModel by viewModels {
        val app = application as MumboApplication
        ChannelSessionViewModel.factory(voiceTransport = app.voiceTransport)
    }

    private var pendingJoinChannel: Channel? = null
    private var notificationActionListener: VoiceNotificationActionListener? = null

    private val permissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { grants ->
        val micGranted = grants[Manifest.permission.RECORD_AUDIO] == true
        val target = pendingJoinChannel
        pendingJoinChannel = null
        if (micGranted && target != null) {
            viewModel.joinChannel(target)
        }
    }

    // Uses Android's system PickVisualMedia photo picker (no broad storage permission required).
    private val pickImagesLauncher = registerForActivityResult(
        ActivityResultContracts.PickMultipleVisualMedia(AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE),
    ) { uris ->
        if (uris.isEmpty()) return@registerForActivityResult
        lifecycleScope.launch {
            for (uri in uris) {
                try {
                    val source = AndroidImageCompressor.readUriBytes(contentResolver, uri)
                    viewModel.addPendingImage(
                        rawBytes = source.bytes,
                        displayName = source.displayName,
                        mimeType = source.mimeType,
                    )
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (err: Throwable) {
                    viewModel.reportAttachmentError(err.message ?: "Unable to read selected image.")
                }
            }
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()

        val listener = object : VoiceNotificationActionListener {
            override fun onToggleMute() = viewModel.toggleMute()
            override fun onToggleDeafen() = viewModel.toggleDeafen()
            override fun onDisconnect() = viewModel.leaveChannel()
        }
        notificationActionListener = listener
        VoiceForegroundService.actionListener = listener

        setContent {
            MumboTheme {
                val state by viewModel.uiState.collectAsStateWithLifecycle()

                LaunchedEffect(state.connectionState, state.isMuted, state.isDeafened) {
                    when (val conn = state.connectionState) {
                        is VoiceConnectionState.Connected -> {
                            VoiceForegroundService.startOrUpdate(
                                context = this@MainActivity,
                                roomName = conn.roomName,
                                isMuted = state.isMuted,
                                isDeafened = state.isDeafened,
                            )
                        }

                        is VoiceConnectionState.Disconnected,
                        is VoiceConnectionState.Failed,
                        -> VoiceForegroundService.stop(this@MainActivity)

                        is VoiceConnectionState.Connecting -> Unit
                    }
                }

                if (state.activeBookmark == null) {
                    ServerListScreen(
                        state = state,
                        onConnectServer = viewModel::connectToServer,
                        onAddServer = viewModel::addBookmark,
                        onRemoveServer = viewModel::removeBookmark,
                        onDismissFeedback = viewModel::dismissFeedback,
                        onTransmitModeChange = viewModel::setTransmitMode,
                        onVadModeChange = viewModel::updateVadDetectionMode,
                        onVadThresholdsChange = viewModel::updateVadThresholds,
                        onSilenceHoldChange = viewModel::updateSilenceHoldMs,
                        onMicVolumeChange = viewModel::updateMicVolume,
                        onStereoInputChange = viewModel::setStereoInput,
                        onSelectAudioDevice = viewModel::selectAudioDevice,
                    )
                } else {
                    ChannelTreeScreen(
                        state = state,
                        onBack = viewModel::disconnectFromServer,
                        onRefresh = viewModel::refreshChannels,
                        onSearchQueryChange = viewModel::updateSearchQuery,
                        onRequestJoinChannel = ::requestJoinChannelWithPermission,
                        onLeaveChannel = viewModel::leaveChannel,
                        onRetryChannelSwitch = viewModel::retryChannelSwitch,
                        onDismissChannelSwitch = viewModel::dismissChannelSwitch,
                        onCreateChannel = { parentId, name, description ->
                            viewModel.createChannel(
                                parentId = parentId,
                                name = name,
                                description = description,
                            )
                        },
                        onDeleteChannel = viewModel::deleteChannel,
                        onToggleMute = viewModel::toggleMute,
                        onToggleDeafen = viewModel::toggleDeafen,
                        onTransmitModeChange = viewModel::setTransmitMode,
                        onPttPressedChange = viewModel::setPttPressed,
                        onSelectAudioDevice = viewModel::selectAudioDevice,
                        onSelectTab = viewModel::setActiveTab,
                        onSendChatMessage = viewModel::sendChatMessage,
                        onPickImages = {
                            pickImagesLauncher.launch(
                                PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly),
                            )
                        },
                        onRemovePendingAttachment = viewModel::removePendingAttachment,
                        onRetryPendingAttachment = viewModel::retryPendingAttachment,
                        loadAttachmentBytes = viewModel::loadAttachmentBytes,
                        onDismissFeedback = viewModel::dismissFeedback,
                        onVadModeChange = viewModel::updateVadDetectionMode,
                        onVadThresholdsChange = viewModel::updateVadThresholds,
                        onSilenceHoldChange = viewModel::updateSilenceHoldMs,
                        onMicVolumeChange = viewModel::updateMicVolume,
                        onStereoInputChange = viewModel::setStereoInput,
                        onUserVolumeChange = viewModel::setUserVolume,
                        onUserLocalMuteChange = viewModel::setUserLocallyMuted,
                        onResetUserAudio = viewModel::resetUserAudio,
                    )
                }
            }
        }
    }

    override fun onPause() {
        viewModel.releasePtt()
        super.onPause()
    }

    override fun onStop() {
        viewModel.releasePtt()
        super.onStop()
    }

    override fun onDestroy() {
        viewModel.releasePtt()
        if (VoiceForegroundService.actionListener === notificationActionListener) {
            VoiceForegroundService.actionListener = null
        }
        notificationActionListener = null
        super.onDestroy()
    }

    private fun requestJoinChannelWithPermission(channel: Channel) {
        val hasMic = ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (hasMic) {
            viewModel.joinChannel(channel)
            return
        }

        val requested = buildList {
            add(Manifest.permission.RECORD_AUDIO)
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                add(Manifest.permission.POST_NOTIFICATIONS)
            }
        }
        pendingJoinChannel = channel
        permissionLauncher.launch(requested.toTypedArray())
    }
}
