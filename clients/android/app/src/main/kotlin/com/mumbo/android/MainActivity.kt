package com.mumbo.android

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.projection.MediaProjectionManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.widget.Toast
import androidx.activity.ComponentActivity
import androidx.activity.compose.setContent
import androidx.activity.enableEdgeToEdge
import androidx.activity.result.PickVisualMediaRequest
import androidx.activity.result.contract.ActivityResultContracts
import androidx.activity.viewModels
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.core.content.ContextCompat
import androidx.core.content.FileProvider
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.lifecycle.lifecycleScope
import com.mumbo.android.ui.MumboTheme
import com.mumbo.android.update.ApkInstallLaunchResult
import com.mumbo.core.network.AppUpdateDefaults
import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.Channel
import com.mumbo.core.network.DiagnosticBundleDefaults
import com.mumbo.core.network.StartupCrashGuardDefaults
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceForegroundService
import com.mumbo.core.voice.VoiceNotificationActionListener
import com.mumbo.feature.channels.AndroidImageCompressor
import com.mumbo.feature.channels.ChannelSessionViewModel
import com.mumbo.feature.channels.ReadReceiptPolicy
import com.mumbo.feature.channels.camera.Camera2LivePhotoController
import com.mumbo.feature.channels.camera.CameraTempFilePolicy
import com.mumbo.feature.channels.ui.ChannelTreeScreen
import com.mumbo.feature.channels.ui.IMessageChatPresentation
import com.mumbo.feature.channels.ui.MobileCameraOverlay
import com.mumbo.feature.channels.ui.PasteClassification
import com.mumbo.feature.channels.ui.SafeModeRecoverySheet
import com.mumbo.feature.channels.ui.SafeModeRecoveryUiState
import com.mumbo.feature.channels.ui.ServerListScreen
import com.mumbo.feature.channels.ui.SessionScreenTransition
import com.mumbo.feature.channels.ui.UpdateSheetPolicy
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

class MainActivity : ComponentActivity() {

    private val viewModel: ChannelSessionViewModel by viewModels {
        val app = application as MumboApplication
        val (versionName, versionCode) = readInstalledAppVersion()
        val preferredAbi = Build.SUPPORTED_ABIS.firstOrNull() ?: "arm64-v8a"
        ChannelSessionViewModel.factory(
            voiceTransport = app.voiceTransport,
            appUpdateService = app.appUpdateService,
            currentVersionName = versionName,
            currentVersionCode = versionCode,
            preferredAbi = preferredAbi,
            updatesCacheDir = app.apkInstallHelper.updatesCacheDir,
            sessionCredentialStore = app.sessionCredentialStore,
            audioMixPreferencesStore = app.audioMixPreferencesStore,
        )
    }

    private var pendingJoinChannel: Channel? = null
    private var pendingProjectionGrant: android.content.Intent? = null
    private var notificationActionListener: VoiceNotificationActionListener? = null
    private var projectionStartedListener: (() -> Unit)? = null
    private var showCameraOverlay by mutableStateOf(false)
    private var cameraPermissionGranted by mutableStateOf(false)
    private var cameraPermissionDenied by mutableStateOf(false)
    private var micPermissionGranted by mutableStateOf(false)
    private var safeModeState by mutableStateOf(SafeModeRecoveryUiState())

    private val exportDiagnosticsLauncher = registerForActivityResult(
        ActivityResultContracts.CreateDocument("application/json"),
    ) { uri ->
        if (uri == null) return@registerForActivityResult
        lifecycleScope.launch {
            val saved = withContext(Dispatchers.IO) {
                runCatching {
                    val bundleJson = buildCurrentDiagnosticsBundleJson()
                    contentResolver.openOutputStream(uri)?.use { out ->
                        out.write(bundleJson.toByteArray(Charsets.UTF_8))
                        out.flush()
                    } ?: error("Unable to open destination document.")
                }.isSuccess
            }
            val msgRes = if (saved) {
                R.string.diagnostics_export_success
            } else {
                R.string.diagnostics_export_failed
            }
            Toast.makeText(this@MainActivity, getString(msgRes), Toast.LENGTH_SHORT).show()
        }
    }

    private val cameraPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestMultiplePermissions(),
    ) { grants ->
        val camGranted = grants[Manifest.permission.CAMERA] == true || hasCameraPermission()
        val micGranted = grants[Manifest.permission.RECORD_AUDIO] == true || hasRecordAudioPermission()
        cameraPermissionGranted = camGranted
        cameraPermissionDenied = !camGranted
        micPermissionGranted = micGranted
        showCameraOverlay = true
    }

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

    // Distinct file picker for "Send File" menu action; validates MIME types off the UI thread.
    private val pickFileLauncher = registerForActivityResult(
        ActivityResultContracts.OpenDocument(),
    ) { uri ->
        if (uri == null) return@registerForActivityResult
        lifecycleScope.launch {
            try {
                // Strictly avoid synchronous ContentResolver IPC on the UI thread.
                // Check MIME type off-main BEFORE reading up to 32 MiB of file bytes.
                val quickMime = withContext(Dispatchers.IO) {
                    runCatching { contentResolver.getType(uri) }.getOrNull()
                }
                if (!quickMime.isNullOrBlank() &&
                    !ReadReceiptPolicy.isSupportedFileAttachment("", quickMime)
                ) {
                    viewModel.reportAttachmentError(
                        "Unsupported file type ($quickMime). This server currently accepts PNG, JPEG, WebP, and GIF images.",
                    )
                    return@launch
                }
                val source = AndroidImageCompressor.readUriBytes(contentResolver, uri)
                if (!ReadReceiptPolicy.isSupportedFileAttachment(source.displayName, source.mimeType)) {
                    val mimeLabel = source.mimeType?.takeIf { it.isNotBlank() } ?: "unknown type"
                    viewModel.reportAttachmentError(
                        "Unsupported file type ($mimeLabel). This server currently accepts PNG, JPEG, WebP, and GIF images.",
                    )
                    return@launch
                }
                viewModel.addPendingImage(
                    rawBytes = source.bytes,
                    displayName = source.displayName,
                    mimeType = source.mimeType,
                )
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (err: Throwable) {
                viewModel.reportAttachmentError(err.message ?: "Unable to read selected file.")
            }
        }
    }

    private val screenCaptureLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val data = result.data
        if (result.resultCode != Activity.RESULT_OK || data == null) {
            VoiceForegroundService.screenShareGuard.reset()
            viewModel.onScreenShareError("Screen share permission cancelled.")
            return@registerForActivityResult
        }
        val state = viewModel.uiState.value
        val conn = state.connectionState as? VoiceConnectionState.Connected
        if (conn == null) {
            VoiceForegroundService.screenShareGuard.reset()
            viewModel.onScreenShareError("Join a voice channel before sharing your screen.")
            return@registerForActivityResult
        }
        try {
            // Strict 3-step Android 14+ MediaProjection sequence:
            // 1. Record fresh one-shot authorization grant.
            pendingProjectionGrant = data
            VoiceForegroundService.screenShareGuard.onProjectionAuthorized()
            // 2. Start/upgrade foreground service with FOREGROUND_SERVICE_TYPE_MEDIA_PROJECTION.
            // Step 3 runs from projectionStartedListener once onStartCommand completes FGS upgrade.
            VoiceForegroundService.startForMediaProjection(
                context = this,
                roomName = conn.roomName,
                isMuted = state.isMuted,
                isDeafened = state.isDeafened,
            )
        } catch (sec: SecurityException) {
            pendingProjectionGrant = null
            VoiceForegroundService.screenShareGuard.reset()
            viewModel.onScreenShareError(sec.message ?: "Screen share permission denied by Android.")
        }
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        enableEdgeToEdge()

        val appOnCreate = application as MumboApplication
        val startupSnapshot = appOnCreate.startupCrashGuard.currentSnapshot
        safeModeState = SafeModeRecoveryUiState(
            isVisible = startupSnapshot.shouldEnterSafeMode,
            safeModeActive = appOnCreate.isSafeModeSession || startupSnapshot.safeModeActive,
            uncleanExitCount = startupSnapshot.uncleanExitCount,
            threshold = startupSnapshot.threshold,
            stabilityWindowMs = startupSnapshot.stabilityWindowMs,
            lastCrashBreadcrumb = if (startupSnapshot.shouldEnterSafeMode) {
                appOnCreate.crashBreadcrumbStore.loadRedacted()
            } else {
                null
            },
            preservesKeychainCredentials = startupSnapshot.preservesKeychainCredentials,
        )
        viewModel.setCanRequestPackageInstalls(appOnCreate.apkInstallHelper.canRequestPackageInstalls())
        lifecycleScope.launch(Dispatchers.IO) {
            appOnCreate.apkInstallHelper.cleanupStaleApks(
                keepFileName = viewModel.uiState.value.updateState.verifiedApkPath
                    ?.let { File(it).name },
            )
        }

        val listener = object : VoiceNotificationActionListener {
            override fun onToggleMute() = viewModel.toggleMute()
            override fun onToggleDeafen() = viewModel.toggleDeafen()
            override fun onDisconnect() = viewModel.leaveChannel()
        }
        notificationActionListener = listener
        VoiceForegroundService.actionListener = listener
        val startedListener: () -> Unit = {
            runOnUiThread {
                val grant = pendingProjectionGrant
                pendingProjectionGrant = null
                if (grant != null) {
                    viewModel.startScreenShareWithGrant(grant)
                }
            }
        }
        projectionStartedListener = startedListener
        VoiceForegroundService.mediaProjectionStartedListener = startedListener

        setContent {
            MumboTheme {
                val app = application as MumboApplication
                val state by viewModel.uiState.collectAsStateWithLifecycle()
                val originalStates by viewModel.originalDownloadStates.collectAsStateWithLifecycle()

                LaunchedEffect(safeModeState.isVisible, app.isSafeModeSession) {
                    if (!safeModeState.isVisible && !app.isSafeModeSession) {
                        delay(StartupCrashGuardDefaults.DEFAULT_STABILITY_WINDOW_MS)
                        withContext(Dispatchers.IO) {
                            app.startupCrashGuard.markLaunchStabilized()
                        }
                    }
                }

                val isLocalSpeaking by remember(viewModel) {
                    viewModel.speakingState
                        .map { it.isLocalSpeaking }
                        .distinctUntilChanged()
                }.collectAsStateWithLifecycle(initialValue = false)

                LaunchedEffect(
                    state.connectionState,
                    state.isMuted,
                    state.isDeafened,
                    state.isScreenSharing,
                    isLocalSpeaking,
                ) {
                    when (val conn = state.connectionState) {
                        is VoiceConnectionState.Connected -> {
                            VoiceForegroundService.startOrUpdate(
                                context = this@MainActivity,
                                roomName = conn.roomName,
                                isMuted = state.isMuted,
                                isDeafened = state.isDeafened,
                                isScreenSharing = state.isScreenSharing,
                                isLocalSpeaking = isLocalSpeaking,
                            )
                        }

                        is VoiceConnectionState.Disconnected,
                        is VoiceConnectionState.Failed,
                        -> VoiceForegroundService.stop(this@MainActivity)

                        is VoiceConnectionState.Connecting -> Unit
                    }
                }

                SessionScreenTransition(isConnected = state.activeBookmark != null) { isConnected ->
                    if (!isConnected) {
                        ServerListScreen(
                            state = state,
                            onConnectServer = { bookmark -> viewModel.connectToServer(bookmark) },
                            onAddServer = { name, baseUrl, identity, displayName ->
                                viewModel.addBookmark(name, baseUrl, identity, displayName)
                            },
                            onRemoveServer = viewModel::removeBookmark,
                            onDismissFeedback = viewModel::dismissFeedback,
                            onTransmitModeChange = viewModel::setTransmitMode,
                            onVadModeChange = viewModel::updateVadDetectionMode,
                            onVadThresholdsChange = viewModel::updateVadThresholds,
                            onSilenceHoldChange = viewModel::updateSilenceHoldMs,
                            onMicVolumeChange = viewModel::updateMicVolume,
                            onStereoInputChange = viewModel::setStereoInput,
                            onDownlinkAudioModeChange = viewModel::setDownlinkAudioMode,
                            onSelectAudioDevice = viewModel::selectAudioDevice,
                            onLocalInputMonitorEnabledChange = viewModel::setLocalInputMonitorEnabled,
                            localInputMonitorFlow = viewModel.localInputMonitor,
                            onOpenUpdateSheet = viewModel::openUpdateSheet,
                            onDismissUpdateSheet = viewModel::dismissUpdateSheet,
                            onCheckForUpdates = { viewModel.checkForUpdates(manual = true) },
                            onDownloadUpdate = viewModel::downloadAvailableUpdate,
                            onCancelUpdateDownload = viewModel::cancelUpdateDownload,
                            onInstallUpdate = ::launchVerifiedApkInstall,
                            onSkipUpdateVersion = viewModel::skipAvailableUpdate,
                            onClearSkippedUpdateVersion = viewModel::clearSkippedUpdateVersion,
                            onUpdateChannelChange = viewModel::setUpdateChannel,
                            onAutoCheckUpdatesChange = viewModel::setAutoCheckUpdatesEnabled,
                            onApplyCustomUpdateManifestUrl = viewModel::applyCustomUpdateManifestUrl,
                            onResetCustomUpdateManifestUrl = viewModel::resetCustomUpdateManifestUrl,
                            onOpenUnknownSourcesSettings = ::openUnknownAppSourcesSettings,
                            onExportDiagnostics = ::triggerExportDiagnostics,
                            onShareDiagnostics = ::triggerShareDiagnostics,
                            onRefreshServerStatuses = { viewModel.refreshServerStatuses(force = true) },
                            onQuickConnectUrlChanged = viewModel::probeQuickConnectUrl,
                            onServerHubForegroundChanged = viewModel::setServerHubForeground,
                            onConnectServerWithAuth = { bookmark, password, remember ->
                                viewModel.connectToServer(
                                    bookmark = bookmark,
                                    accountPassword = password,
                                    rememberPassword = remember,
                                )
                            },
                            onAddServerFull = viewModel::addBookmark,
                            onSignOutServer = viewModel::logoutServerCredentials,
                            onSubmitAccountPasswordPrompt = viewModel::submitAccountPasswordPrompt,
                            onDismissAccountPasswordPrompt = viewModel::dismissAccountPasswordPrompt,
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
                            onCreateChannelWithNodes = { parentId, name, description, voiceNodeId, streamNodeId ->
                                viewModel.createChannel(
                                    parentId = parentId,
                                    name = name,
                                    description = description,
                                    voiceNodeId = voiceNodeId,
                                    streamNodeId = streamNodeId,
                                )
                            },
                            onRetrySplitStream = viewModel::retrySplitStreamConnection,
                            onDeleteChannel = viewModel::deleteChannel,
                            onToggleMute = viewModel::toggleMute,
                            onToggleDeafen = viewModel::toggleDeafen,
                            onTransmitModeChange = viewModel::setTransmitMode,
                            onPttPressedChange = viewModel::setPttPressed,
                            onSelectAudioDevice = viewModel::selectAudioDevice,
                            onOpenGoLive = { viewModel.openGoLiveSheet() },
                            onCloseGoLive = viewModel::closeGoLiveSheet,
                            onGoLiveTabChange = viewModel::setGoLiveTab,
                            onScreenSharePresetChange = viewModel::setScreenSharePreset,
                            onRequestScreenShare = ::requestScreenShareCapture,
                            onStopScreenShare = ::stopScreenShareAndDowngradeFgs,
                            onCreateWhipIngress = viewModel::createWhipIngress,
                            onResetWhipIngress = viewModel::resetWhipIngress,
                            onStopWhipIngress = viewModel::stopWhipIngress,
                            onWhipStreamKeyCopied = viewModel::markWhipStreamKeyCopied,
                            onWatchStream = viewModel::watchStream,
                            onWatchChannelStream = viewModel::watchStreamFromChannelRow,
                            onStopWatchingStream = viewModel::stopWatchingStream,
                            onStreamVolumeChange = viewModel::setStreamAudioVolume,
                            onStreamMuteChange = viewModel::setStreamAudioMuted,
                            createVideoRendererView = { ctx -> app.voiceTransport.createVideoRendererView(ctx) },
                            bindVideoRenderer = { sid, view -> app.voiceTransport.bindVideoRenderer(sid, view) },
                            releaseVideoRendererView = { view -> app.voiceTransport.releaseVideoRendererView(view) },
                            onSelectTab = viewModel::setActiveTab,
                            onSendChatMessage = { body -> viewModel.sendChatMessage(body) },
                            onSendChatMessageWithMentions = { body, mentions, mentionAll ->
                                viewModel.sendChatMessage(body, mentions, mentionAll)
                            },
                            onSendChatMessageWithReply = { body, mentions, mentionAll, replyToId ->
                                viewModel.sendChatMessage(body, mentions, mentionAll, replyToId)
                            },
                            onOpenDirectConversation = { peerIdentity, displayName ->
                                viewModel.openDirectConversation(peerIdentity, displayName)
                            },
                            onCloseDirectConversation = viewModel::closeDirectConversation,
                            onSendDirectMessage = { body, mentions ->
                                viewModel.sendDirectMessage(body, mentions)
                            },
                            onSendDirectMessageWithReply = { body, mentions, replyToId ->
                                viewModel.sendDirectMessage(body, mentions, replyToId)
                            },
                            onEditChatMessage = { channelId, messageId, body, mentions, mentionAll, onResult ->
                                viewModel.editChannelMessage(
                                    channelId = channelId,
                                    messageId = messageId,
                                    rawBody = body,
                                    mentionIdentities = mentions,
                                    mentionAll = mentionAll,
                                    onResult = onResult,
                                )
                            },
                            onEditDirectMessage = { peerIdentity, messageId, body, mentions, onResult ->
                                viewModel.editDirectMessage(
                                    peerIdentity = peerIdentity,
                                    messageId = messageId,
                                    rawBody = body,
                                    mentionIdentities = mentions,
                                    onResult = onResult,
                                )
                            },
                            onToggleChannelMessageReaction = viewModel::toggleChannelMessageReaction,
                            onToggleDirectMessageReaction = viewModel::toggleDirectMessageReaction,
                            onDeleteChannelMessage = viewModel::deleteChannelMessage,
                            onDeleteDirectMessage = viewModel::deleteDirectMessage,
                            onToggleDmSectionExpanded = viewModel::toggleDmSectionExpanded,
                            onSetNotifyChatMention = viewModel::setNotifyChatMention,
                            onToggleIgnoreUser = viewModel::toggleIgnoreUser,
                            onComposerTypingChanged = { text, isDirect, targetId, isFocused ->
                                viewModel.onComposerTypingChanged(text, isDirect, targetId, isFocused)
                            },
                            onComposerTypingStopped = viewModel::onComposerTypingStopped,
                            onPickImages = {
                                pickImagesLauncher.launch(
                                    PickVisualMediaRequest(ActivityResultContracts.PickVisualMedia.ImageOnly),
                                )
                            },
                            onPickFile = {
                                pickFileLauncher.launch(arrayOf("*/*"))
                            },
                            onTakePhoto = ::openComposerCamera,
                            onPrefetchOriginal = viewModel::prefetchAttachmentOriginal,
                            originalStatesById = originalStates,
                            onEnqueueEagerOriginals = viewModel::enqueueEagerOriginals,
                            onEnqueueOriginal = viewModel::enqueueOriginalDownload,
                            onRetryOriginal = viewModel::retryOriginalDownload,
                            loadLiveVideoFile = viewModel::loadLiveVideoFile,
                            onAttachmentExpired = viewModel::markAttachmentExpired,
                            onLocalInputMonitorEnabledChange = viewModel::setLocalInputMonitorEnabled,
                            localInputMonitorFlow = viewModel.localInputMonitor,
                            speakingStateFlow = viewModel.speakingState,
                            serverRttMsFlow = viewModel.inChannelServerRttMs,
                            channelSwitchStateFlow = viewModel.channelSwitchState,
                            onReportLatestRead = { viewModel.reportLatestChannelReadIfVisible() },
                            onPasteImage = { uri ->
                                lifecycleScope.launch {
                                    val mimeType = withContext(Dispatchers.IO) {
                                        runCatching { contentResolver.getType(uri) }.getOrNull()
                                    }
                                    when (IMessageChatPresentation.classifyPasteContent(uri.scheme, mimeType)) {
                                        PasteClassification.ALLOW_IMAGE -> {
                                            try {
                                                val source = AndroidImageCompressor.readUriBytes(
                                                    contentResolver = contentResolver,
                                                    uri = uri,
                                                    maxReadBytes = IMessageChatPresentation.MAX_PASTE_BYTES,
                                                )
                                                viewModel.addPendingImage(
                                                    rawBytes = source.bytes,
                                                    displayName = source.displayName,
                                                    mimeType = source.mimeType,
                                                )
                                            } catch (cancel: CancellationException) {
                                                throw cancel
                                            } catch (err: Throwable) {
                                                viewModel.reportAttachmentError(
                                                    err.message ?: "Unable to read pasted image.",
                                                )
                                            }
                                        }

                                        PasteClassification.REJECT_SCHEME -> {
                                            viewModel.reportAttachmentError(
                                                "Only content:// image pastes are supported.",
                                            )
                                        }

                                        PasteClassification.REJECT_UNSUPPORTED_MIME -> {
                                            viewModel.reportAttachmentError(
                                                "Unsupported image format. Paste PNG, JPEG, WebP, or GIF.",
                                            )
                                        }
                                    }
                                }
                            },
                            onPasteError = viewModel::reportAttachmentError,
                            onRemovePendingAttachment = viewModel::removePendingAttachment,
                            onRetryPendingAttachment = viewModel::retryPendingAttachment,
                            loadAttachmentBytes = viewModel::loadAttachmentBytes,
                            loadUserProfile = viewModel::loadUserProfile,
                            loadUserAvatar = viewModel::loadUserAvatar,
                            onDismissFeedback = viewModel::dismissFeedback,
                            onVadModeChange = viewModel::updateVadDetectionMode,
                            onVadThresholdsChange = viewModel::updateVadThresholds,
                            onSilenceHoldChange = viewModel::updateSilenceHoldMs,
                            onMicVolumeChange = viewModel::updateMicVolume,
                            onStereoInputChange = viewModel::setStereoInput,
                            onDownlinkAudioModeChange = viewModel::setDownlinkAudioMode,
                            onUserVolumeChange = viewModel::setUserVolume,
                            onUserLocalMuteChange = viewModel::setUserLocallyMuted,
                            onUserSplitTrackChange = viewModel::setUserSplitTrack,
                            onResetUserAudio = viewModel::resetUserAudio,
                            onMoveParticipant = { sourceChannelId, targetChannelId, identity ->
                                viewModel.moveParticipant(
                                    sourceChannelId = sourceChannelId,
                                    targetChannelId = targetChannelId,
                                    identity = identity,
                                )
                            },
                            onSubmitMovePassword = viewModel::submitMovePassword,
                            onDismissMovePasswordPrompt = viewModel::dismissMovePasswordPrompt,
                            onOpenUpdateSheet = viewModel::openUpdateSheet,
                            onDismissUpdateSheet = viewModel::dismissUpdateSheet,
                            onCheckForUpdates = { viewModel.checkForUpdates(manual = true) },
                            onDownloadUpdate = viewModel::downloadAvailableUpdate,
                            onCancelUpdateDownload = viewModel::cancelUpdateDownload,
                            onInstallUpdate = ::launchVerifiedApkInstall,
                            onSkipUpdateVersion = viewModel::skipAvailableUpdate,
                            onClearSkippedUpdateVersion = viewModel::clearSkippedUpdateVersion,
                            onUpdateChannelChange = viewModel::setUpdateChannel,
                            onAutoCheckUpdatesChange = viewModel::setAutoCheckUpdatesEnabled,
                            onApplyCustomUpdateManifestUrl = viewModel::applyCustomUpdateManifestUrl,
                            onResetCustomUpdateManifestUrl = viewModel::resetCustomUpdateManifestUrl,
                            onOpenUnknownSourcesSettings = ::openUnknownAppSourcesSettings,
                            onExportDiagnostics = ::triggerExportDiagnostics,
                            onShareDiagnostics = ::triggerShareDiagnostics,
                            onOpenAccountAuth = viewModel::openAccountAuthSheet,
                            onDismissAccountAuth = viewModel::dismissAccountAuthSheet,
                            onClearAccountAuthError = viewModel::clearAccountAuthError,
                            onSubmitAccountAuth = { request -> viewModel.authenticateSession(request) },
                            onSubmitAccountAuthWithOptions = { request, remember ->
                                viewModel.authenticateSession(request, remember)
                            },
                            onSignOutAccount = { viewModel.logoutAuthSession(keepConnectedAsGuest = false) },
                            onFeedbackAction = viewModel::handleFeedbackAction,
                        )
                    }
                }

                if (safeModeState.isVisible && !state.updateState.isSheetVisible) {
                    SafeModeRecoverySheet(
                        state = safeModeState,
                        onStartInSafeMode = {
                            app.isSafeModeSession = true
                            lifecycleScope.launch(Dispatchers.IO) {
                                app.startupCrashGuard.markSafeModeEntered()
                            }
                            safeModeState = safeModeState.copy(
                                isVisible = false,
                                safeModeActive = true,
                            )
                        },
                        onExportDiagnostics = ::triggerExportDiagnostics,
                        onShareDiagnostics = ::triggerShareDiagnostics,
                        onCheckForUpdates = {
                            viewModel.checkForUpdates(manual = true)
                        },
                        onContinueNormally = {
                            app.isSafeModeSession = false
                            lifecycleScope.launch(Dispatchers.IO) {
                                app.startupCrashGuard.acknowledgeAndResetForNormalLaunch()
                            }
                            safeModeState = safeModeState.copy(
                                isVisible = false,
                                safeModeActive = false,
                                uncleanExitCount = 0,
                            )
                        },
                        onClearCrashBreadcrumb = {
                            lifecycleScope.launch(Dispatchers.IO) {
                                app.crashBreadcrumbStore.clear()
                            }
                            safeModeState = safeModeState.copy(lastCrashBreadcrumb = null)
                        },
                    )
                }

                if (showCameraOverlay) {
                    val hasCameraHardware = remember(showCameraOverlay) {
                        Camera2LivePhotoController.hasAnyCamera(this@MainActivity)
                    }
                    MobileCameraOverlay(
                        hasCameraPermission = cameraPermissionGranted,
                        isCameraPermissionDenied = cameraPermissionDenied,
                        hasMicPermission = micPermissionGranted,
                        isInVoiceCall = state.connectionState is VoiceConnectionState.Connected,
                        isDeafened = state.isDeafened,
                        hasCameraHardware = hasCameraHardware,
                        onOpenSettings = ::openAppDetailsSettings,
                        onDismiss = { showCameraOverlay = false },
                        onConfirmPhoto = { stillBytes, displayName, liveVideoFile, isLivePhoto ->
                            showCameraOverlay = false
                            viewModel.stageCapturedPhoto(
                                stillBytes = stillBytes,
                                displayName = displayName,
                                mimeType = "image/jpeg",
                                liveVideoFile = liveVideoFile,
                                isLivePhoto = isLivePhoto,
                                captureDir = CameraTempFilePolicy.resolveCaptureDirectory(cacheDir),
                            )
                        },
                    )
                }
            }
        }
    }

    override fun onResume() {
        super.onResume()
        val app = application as MumboApplication
        viewModel.setCanRequestPackageInstalls(app.apkInstallHelper.canRequestPackageInstalls())
        cameraPermissionGranted = hasCameraPermission()
        micPermissionGranted = hasRecordAudioPermission()
        if (cameraPermissionGranted) {
            cameraPermissionDenied = false
        }
        viewModel.setAppForeground(true)
        viewModel.checkForUpdatesIfStale()
        viewModel.startPeriodicUpdateChecks(
            initialDelayMs = AppUpdateDefaults.DEFAULT_AUTO_CHECK_INTERVAL_MS,
        )
    }

    override fun onPause() {
        viewModel.releasePtt()
        viewModel.stopPeriodicUpdateChecks()
        viewModel.setAppForeground(false)
        super.onPause()
    }

    override fun onStop() {
        viewModel.releasePtt()
        viewModel.stopPeriodicUpdateChecks()
        viewModel.setAppForeground(false)
        super.onStop()
    }

    override fun onDestroy() {
        viewModel.releasePtt()
        if (VoiceForegroundService.actionListener === notificationActionListener) {
            VoiceForegroundService.actionListener = null
        }
        if (VoiceForegroundService.mediaProjectionStartedListener === projectionStartedListener) {
            VoiceForegroundService.mediaProjectionStartedListener = null
        }
        pendingProjectionGrant = null
        projectionStartedListener = null
        notificationActionListener = null
        super.onDestroy()
    }

    private fun requestScreenShareCapture() {
        val state = viewModel.uiState.value
        if (state.connectionState !is VoiceConnectionState.Connected || state.activeChannelId == null) {
            viewModel.onScreenShareError("Join a voice channel before sharing your screen.")
            return
        }
        val projectionManager = getSystemService(Context.MEDIA_PROJECTION_SERVICE) as? MediaProjectionManager
        if (projectionManager == null) {
            viewModel.onScreenShareError("Screen capture is unavailable on this device.")
            return
        }
        runCatching {
            screenCaptureLauncher.launch(projectionManager.createScreenCaptureIntent())
        }.onFailure { err ->
            VoiceForegroundService.screenShareGuard.reset()
            viewModel.onScreenShareError(err.message ?: "Unable to launch screen capture prompt.")
        }
    }

    private fun stopScreenShareAndDowngradeFgs() {
        val state = viewModel.uiState.value
        val conn = state.connectionState as? VoiceConnectionState.Connected
        viewModel.stopScreenShare()
        if (conn != null) {
            VoiceForegroundService.stopMediaProjection(
                context = this,
                roomName = conn.roomName,
                isMuted = state.isMuted,
                isDeafened = state.isDeafened,
            )
        } else {
            VoiceForegroundService.screenShareGuard.reset()
        }
    }

    @Suppress("DEPRECATION")
    private fun readInstalledAppVersion(): Pair<String, Long> = runCatching {
        val info = packageManager.getPackageInfo(packageName, 0)
        val versionName = info.versionName?.takeIf { it.isNotBlank() } ?: "0.1.0"
        val versionCode = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            info.longVersionCode
        } else {
            info.versionCode.toLong()
        }
        versionName to versionCode
    }.getOrDefault("0.1.0" to 1L)

    private fun openUnknownAppSourcesSettings() {
        val app = application as MumboApplication
        if (!app.apkInstallHelper.openUnknownAppSourcesSettings(this)) {
            viewModel.reportUpdateInstallError(
                "Unable to open unknown app sources settings on this device.",
            )
        }
    }

    private fun buildCurrentDiagnosticsBundleJson(): String {
        val app = application as MumboApplication
        val updateState = viewModel.uiState.value.updateState
        return app.buildRedactedDiagnosticBundleJson(
            updateStateSummary = updateState.redactedUpdateStateSummary(),
            updateChannel = updateState.channel.wireValue,
            lastUpdateCheckAtMs = updateState.lastCheckedAtMs,
        )
    }

    private fun triggerExportDiagnostics() {
        runCatching {
            exportDiagnosticsLauncher.launch(DiagnosticBundleDefaults.DEFAULT_FILE_NAME)
        }.onFailure {
            Toast.makeText(
                this,
                getString(R.string.diagnostics_export_failed),
                Toast.LENGTH_SHORT,
            ).show()
        }
    }

    private fun triggerShareDiagnostics() {
        val app = application as MumboApplication
        lifecycleScope.launch {
            val shareIntent = withContext(Dispatchers.IO) {
                runCatching {
                    val bundleJson = buildCurrentDiagnosticsBundleJson()
                    val shareFile = app.writeDiagnosticShareFile(bundleJson)
                    val contentUri = FileProvider.getUriForFile(
                        this@MainActivity,
                        app.apkInstallHelper.providerAuthority,
                        shareFile,
                    )
                    Intent(Intent.ACTION_SEND).apply {
                        type = "application/json"
                        putExtra(Intent.EXTRA_STREAM, contentUri)
                        addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    }
                }.getOrNull()
            }
            if (shareIntent == null) {
                Toast.makeText(
                    this@MainActivity,
                    getString(R.string.diagnostics_export_failed),
                    Toast.LENGTH_SHORT,
                ).show()
                return@launch
            }
            runCatching {
                startActivity(
                    Intent.createChooser(
                        shareIntent,
                        getString(R.string.diagnostics_share_title),
                    ),
                )
            }.onFailure {
                Toast.makeText(
                    this@MainActivity,
                    getString(R.string.diagnostics_export_failed),
                    Toast.LENGTH_SHORT,
                ).show()
            }
        }
    }

    private fun launchVerifiedApkInstall(userConfirmedInterruptingCall: Boolean) {
        val app = application as MumboApplication
        val uiState = viewModel.uiState.value
        val updateState = uiState.updateState
        val isVoiceActive = uiState.connectionState is VoiceConnectionState.Connected

        if (!UpdateSheetPolicy.canInstallNow(
                state = updateState,
                isVoiceActive = isVoiceActive,
                userConfirmedInterruptingCall = userConfirmedInterruptingCall,
            )
        ) {
            if (!updateState.canRequestPackageInstalls) {
                openUnknownAppSourcesSettings()
            }
            return
        }

        val apkPath = updateState.verifiedApkPath ?: return
        when (val result = app.apkInstallHelper.launchInstall(this, File(apkPath))) {
            ApkInstallLaunchResult.Launched -> Unit
            ApkInstallLaunchResult.NeedsUnknownSourcesPermission -> {
                viewModel.setCanRequestPackageInstalls(false)
                openUnknownAppSourcesSettings()
            }
            is ApkInstallLaunchResult.Failed -> {
                viewModel.reportUpdateInstallError(result.message)
            }
        }
    }

    private fun hasCameraPermission(): Boolean =
        ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.CAMERA,
        ) == PackageManager.PERMISSION_GRANTED

    private fun hasRecordAudioPermission(): Boolean =
        ContextCompat.checkSelfPermission(
            this,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED

    private fun openComposerCamera() {
        cameraPermissionGranted = hasCameraPermission()
        micPermissionGranted = hasRecordAudioPermission()
        if (!Camera2LivePhotoController.hasAnyCamera(this)) {
            cameraPermissionDenied = false
            showCameraOverlay = true
            return
        }
        if (cameraPermissionGranted) {
            cameraPermissionDenied = false
            showCameraOverlay = true
            return
        }
        val inVoiceCall = viewModel.uiState.value.connectionState is VoiceConnectionState.Connected
        val requested = buildList {
            add(Manifest.permission.CAMERA)
            // Never request microphone permission while an active VoIP call is running;
            // denying RECORD_AUDIO never blocks photo or video-only Live Photo capture.
            if (!inVoiceCall && !micPermissionGranted) {
                add(Manifest.permission.RECORD_AUDIO)
            }
        }
        cameraPermissionLauncher.launch(requested.toTypedArray())
    }

    private fun openAppDetailsSettings() {
        val intent = Intent(
            Settings.ACTION_APPLICATION_DETAILS_SETTINGS,
            Uri.fromParts("package", packageName, null),
        )
        runCatching { startActivity(intent) }.onFailure {
            viewModel.reportAttachmentError("Unable to open app settings on this device.")
        }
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
