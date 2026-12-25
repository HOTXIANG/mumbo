package com.mumbo.feature.channels.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.CallEnd
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.FiberManualRecord
import androidx.compose.material.icons.filled.Headset
import androidx.compose.material.icons.filled.HeadsetOff
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.MicOff
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.filled.NetworkCheck
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.ScreenShare
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.StopScreenShare
import androidx.compose.material.icons.filled.Tag
import androidx.compose.material.icons.filled.Tune
import androidx.compose.material.icons.filled.VolumeOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.Channel
import com.mumbo.core.voice.TalkingState
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.feature.channels.ChannelSessionUiState
import com.mumbo.feature.channels.ChannelTab
import com.mumbo.feature.channels.TransmitMode
import com.mumbo.feature.channels.UserAudioOverride
import com.mumbo.feature.channels.VadDetectionMode
import kotlin.math.abs
import kotlin.math.roundToInt

/**
 * Connected channel tree & room chat screen faithfully replicating:
 * - `docs/ui-reference/neomumble/screenshots/iphone-channels-{light,dark}.png`
 * - `docs/ui-reference/neomumble/screenshots/iphone-messages-{light,dark}.png`
 * - `docs/ui-reference/neomumble/screenshots/ipad-channels-messages-split-{light,dark}.png`
 * - `docs/ui-reference/neomumble/design-tokens.md` §§1, 3, 4, 5.
 */
@Composable
fun ChannelTreeScreen(
    state: ChannelSessionUiState,
    onBack: () -> Unit,
    onRefresh: () -> Unit,
    onSearchQueryChange: (String) -> Unit,
    onRequestJoinChannel: (Channel) -> Unit,
    onLeaveChannel: () -> Unit,
    onCreateChannel: (parentId: String, name: String, description: String) -> Unit,
    onDeleteChannel: (String) -> Unit,
    onToggleMute: () -> Unit,
    onToggleDeafen: () -> Unit,
    onTransmitModeChange: (TransmitMode) -> Unit,
    onPttPressedChange: (Boolean) -> Unit,
    onSelectAudioDevice: (String) -> Unit = {},
    onToggleScreenShare: () -> Unit = {},
    onSelectTab: (ChannelTab) -> Unit = {},
    onSendChatMessage: (String) -> Unit = {},
    onPickImages: () -> Unit = {},
    onRemovePendingAttachment: (String) -> Unit = {},
    onRetryPendingAttachment: (String) -> Unit = {},
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)? = null,
    onDismissFeedback: () -> Unit = {},
    onVadModeChange: (VadDetectionMode) -> Unit = {},
    onVadThresholdsChange: (Float, Float) -> Unit = { _, _ -> },
    onSilenceHoldChange: (Int) -> Unit = {},
    onMicVolumeChange: (Float) -> Unit = {},
    onStereoInputChange: (Boolean) -> Unit = {},
    onUserVolumeChange: (userId: String, volume: Float) -> Unit = { _, _ -> },
    onUserLocalMuteChange: (userId: String, muted: Boolean) -> Unit = { _, _ -> },
    onResetUserAudio: (userId: String) -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val haptics = LocalHapticFeedback.current
    val density = LocalDensity.current

    var showCreateDialog by remember { mutableStateOf(false) }
    var showAudioSettings by remember { mutableStateOf(false) }
    var showStatsSheet by remember { mutableStateOf(false) }
    var showMoreMenu by remember { mutableStateOf(false) }
    var selectedUserForAudio by remember { mutableStateOf<VoiceParticipant?>(null) }
    var isSplitLayout by remember { mutableStateOf(false) }

    // Ensure PTT mic is released immediately whenever leaving PTT mode or channel.
    LaunchedEffect(state.activeChannelId, state.transmitMode) {
        if (state.activeChannelId == null || state.transmitMode != TransmitMode.PTT) {
            onPttPressedChange(false)
        }
    }

    BoxWithConstraints(
        modifier = modifier
            .fillMaxSize()
            .background(palette.background)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        val nextSplit = NeoMumbleTokens.resolveSplitLayout(maxWidth.value, isSplitLayout)
        LaunchedEffect(nextSplit) {
            isSplitLayout = nextSplit
        }
        val metrics = NeoMumbleTokens.metricsFor(isSplitLayout)
        val parentWidthPx = with(density) { maxWidth.toPx() }
        val parentHeightPx = with(density) { maxHeight.toPx() }

        val chatChannelName = state.activeChannel?.name
            ?: state.selectedChannel?.name
            ?: state.serverInfo?.name
            ?: "Lobby"

        Column(modifier = Modifier.fillMaxSize()) {
            // NeoMumble top glass capsule toolbar
            NeoChannelTopBar(
                serverName = state.serverInfo?.name ?: state.activeBookmark?.name ?: "Channels",
                connectionState = state.connectionState,
                channelCount = state.channels.size,
                isMuted = state.isMuted,
                isDeafened = state.isDeafened,
                isInChannel = state.activeChannelId != null,
                isScreenSharing = state.isScreenSharing,
                allowScreenShare = state.allowScreenShare,
                showMoreMenu = showMoreMenu,
                onMoreMenuChange = { showMoreMenu = it },
                onToggleDeafen = {
                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                    onToggleDeafen()
                },
                onToggleMute = {
                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                    onToggleMute()
                },
                onLeaveChannel = onLeaveChannel,
                onBackToServers = onBack,
                onRefresh = onRefresh,
                onOpenCreateChannel = { showCreateDialog = true },
                onOpenAudioSettings = { showAudioSettings = true },
                onOpenStats = { showStatsSheet = true },
                onToggleScreenShare = onToggleScreenShare,
            )

            if (state.isRecording) {
                Surface(
                    color = palette.redGlassCapsule,
                    border = palette.glassBorderStroke(palette.dangerRed.copy(alpha = 0.45f)),
                    shape = glassCapsuleShape(),
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = metrics.paneHorizontalPadding, vertical = 4.dp),
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.FiberManualRecord,
                            contentDescription = null,
                            tint = palette.dangerRed,
                            modifier = Modifier.size(12.dp),
                        )
                        Text(
                            text = "Recording in progress",
                            style = MaterialTheme.typography.labelMedium,
                            color = palette.dangerRed,
                        )
                    }
                }
            }

            state.feedback?.let { feedback ->
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = metrics.paneHorizontalPadding, vertical = 4.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    GlassToastBanner(
                        feedback = feedback,
                        onDismiss = onDismissFeedback,
                    )
                }
            }

            if (isSplitLayout) {
                // iPad / tablet side-by-side split-view (`ipad-channels-messages-split-{light,dark}.png`)
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                ) {
                    ChannelListPane(
                        state = state,
                        metrics = metrics,
                        bottomPadding = 96.dp,
                        onSearchQueryChange = onSearchQueryChange,
                        onJoinChannel = onRequestJoinChannel,
                        onDeleteChannel = onDeleteChannel,
                        onTapParticipant = { selectedUserForAudio = it },
                        modifier = Modifier
                            .weight(0.46f)
                            .fillMaxHeight(),
                    )
                    Box(
                        modifier = Modifier
                            .width(1.dp)
                            .fillMaxHeight()
                            .background(palette.glassBorder),
                    )
                    RoomChatPane(
                        channelName = chatChannelName,
                        messages = state.currentChatMessages,
                        onSendMessage = onSendChatMessage,
                        bottomInsetForTabs = false,
                        pendingAttachments = state.pendingAttachments,
                        attachmentMetadataById = state.attachmentMetadataById,
                        onPickImages = onPickImages,
                        onRemovePendingAttachment = onRemovePendingAttachment,
                        onRetryPendingAttachment = onRetryPendingAttachment,
                        loadAttachmentBytes = loadAttachmentBytes,
                        modifier = Modifier
                            .weight(0.54f)
                            .fillMaxHeight(),
                    )
                }
            } else {
                // Compact phone view with floating dual-tab capsule (`Channels` / `Messages`)
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth(),
                ) {
                    when (state.activeTab) {
                        ChannelTab.CHANNELS -> {
                            ChannelListPane(
                                state = state,
                                metrics = metrics,
                                bottomPadding = 112.dp,
                                onSearchQueryChange = onSearchQueryChange,
                                onJoinChannel = onRequestJoinChannel,
                                onDeleteChannel = onDeleteChannel,
                                onTapParticipant = { selectedUserForAudio = it },
                                modifier = Modifier.fillMaxSize(),
                            )
                        }

                        ChannelTab.MESSAGES -> {
                            RoomChatPane(
                                channelName = chatChannelName,
                                messages = state.currentChatMessages,
                                onSendMessage = onSendChatMessage,
                                bottomInsetForTabs = true,
                                pendingAttachments = state.pendingAttachments,
                                attachmentMetadataById = state.attachmentMetadataById,
                                onPickImages = onPickImages,
                                onRemovePendingAttachment = onRemovePendingAttachment,
                                onRetryPendingAttachment = onRetryPendingAttachment,
                                loadAttachmentBytes = loadAttachmentBytes,
                                modifier = Modifier.fillMaxSize(),
                            )
                        }
                    }
                }
            }
        }

        // Bottom floating dual-tab capsule (compact mode only)
        if (!isSplitLayout) {
            FloatingGlassTabCapsule(
                activeTab = state.activeTab,
                onSelectTab = onSelectTab,
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .padding(bottom = 14.dp),
            )
        }

        // Floating draggable Push-to-Talk button (releases immediately on pause/stop/dispose)
        if (state.activeChannelId != null && state.transmitMode == TransmitMode.PTT) {
            FloatingDraggablePttButton(
                isPressed = state.isPttPressed,
                onPressedChange = onPttPressedChange,
                parentWidthPx = parentWidthPx,
                parentHeightPx = parentHeightPx,
            )
        }
    }

    if (showCreateDialog) {
        val parentId = state.selectedChannelId ?: state.serverInfo?.rootChannelId ?: "root"
        CreateChannelDialog(
            parentChannelId = parentId,
            onDismiss = { showCreateDialog = false },
            onCreate = { name, description ->
                onCreateChannel(parentId, name, description)
                showCreateDialog = false
            },
        )
    }

    if (showAudioSettings) {
        AudioSettingsSheet(
            transmitMode = state.transmitMode,
            audioSettings = state.audioSettings,
            audioDevices = state.availableAudioDevices,
            selectedAudioDeviceId = state.selectedAudioDeviceId,
            onTransmitModeChange = onTransmitModeChange,
            onVadModeChange = onVadModeChange,
            onVadThresholdsChange = onVadThresholdsChange,
            onSilenceHoldChange = onSilenceHoldChange,
            onMicVolumeChange = onMicVolumeChange,
            onStereoInputChange = onStereoInputChange,
            onSelectAudioDevice = onSelectAudioDevice,
            onDismiss = { showAudioSettings = false },
        )
    }

    if (showStatsSheet) {
        ConnectionStatsSheet(
            roomName = state.activeChannel?.name ?: (state.connectionState as? VoiceConnectionState.Connected)?.roomName,
            qos = state.mediaQoS,
            onDismiss = { showStatsSheet = false },
        )
    }

    selectedUserForAudio?.let { participant ->
        UserAudioSheet(
            participant = participant,
            override = state.userAudioOverride(participant.id),
            onVolumeChange = { onUserVolumeChange(participant.id, it) },
            onLocalMuteChange = { onUserLocalMuteChange(participant.id, it) },
            onReset = { onResetUserAudio(participant.id) },
            onDismiss = { selectedUserForAudio = null },
        )
    }
}

@Composable
private fun NeoChannelTopBar(
    serverName: String,
    connectionState: VoiceConnectionState,
    channelCount: Int,
    isMuted: Boolean,
    isDeafened: Boolean,
    isInChannel: Boolean,
    isScreenSharing: Boolean,
    allowScreenShare: Boolean,
    showMoreMenu: Boolean,
    onMoreMenuChange: (Boolean) -> Unit,
    onToggleDeafen: () -> Unit,
    onToggleMute: () -> Unit,
    onLeaveChannel: () -> Unit,
    onBackToServers: () -> Unit,
    onRefresh: () -> Unit,
    onOpenCreateChannel: () -> Unit,
    onOpenAudioSettings: () -> Unit,
    onOpenStats: () -> Unit,
    onToggleScreenShare: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val subtitle = when (connectionState) {
        is VoiceConnectionState.Connected -> "Connected"
        is VoiceConnectionState.Connecting -> "Connecting…"
        is VoiceConnectionState.Failed -> "Voice error"
        VoiceConnectionState.Disconnected -> "$channelCount channels"
    }

    // Per `design-tokens.md` §3.2: Deafen active turns BOTH Deafen and Mute icons red.
    val deafenTint = if (isDeafened) palette.dangerRed else palette.labelPrimary
    val muteTint = when {
        isDeafened -> palette.dangerRed
        isMuted -> palette.warningOrange
        else -> palette.labelPrimary
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 14.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        // Left glass capsule: [Deafen] [Mute]
        Surface(
            shape = glassCapsuleShape(),
            color = palette.glassElevated,
            border = palette.glassBorderStroke(),
            modifier = Modifier.neoGlassShadow(palette, glassCapsuleShape()),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                modifier = Modifier.padding(horizontal = 4.dp, vertical = 2.dp),
            ) {
                IconButton(
                    onClick = onToggleDeafen,
                    modifier = Modifier.size(40.dp),
                ) {
                    Icon(
                        imageVector = if (isDeafened) Icons.Default.HeadsetOff else Icons.Default.Headset,
                        contentDescription = if (isDeafened) "Undeafen" else "Deafen",
                        tint = deafenTint,
                        modifier = Modifier.size(20.dp),
                    )
                }
                IconButton(
                    onClick = onToggleMute,
                    modifier = Modifier.size(40.dp),
                ) {
                    Icon(
                        imageVector = if (isMuted || isDeafened) Icons.Default.MicOff else Icons.Default.Mic,
                        contentDescription = if (isMuted) "Unmute" else "Mute",
                        tint = muteTint,
                        modifier = Modifier.size(20.dp),
                    )
                }
            }
        }

        // Center server title
        Column(
            horizontalAlignment = Alignment.CenterHorizontally,
            modifier = Modifier
                .weight(1f)
                .padding(horizontal = 8.dp),
        ) {
            Text(
                text = serverName,
                style = MaterialTheme.typography.titleLarge,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.labelSmall,
                color = when (connectionState) {
                    is VoiceConnectionState.Connected -> palette.activeGreen
                    is VoiceConnectionState.Failed -> palette.dangerRed
                    else -> palette.labelSecondary
                },
                maxLines = 1,
            )
        }

        // Right glass capsule: [More ...] [Disconnect / Back]
        Box {
            Surface(
                shape = glassCapsuleShape(),
                color = palette.glassElevated,
                border = palette.glassBorderStroke(),
                modifier = Modifier.neoGlassShadow(palette, glassCapsuleShape()),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier.padding(horizontal = 4.dp, vertical = 2.dp),
                ) {
                    IconButton(
                        onClick = { onMoreMenuChange(true) },
                        modifier = Modifier.size(40.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.MoreHoriz,
                            contentDescription = "More options",
                            tint = palette.labelPrimary,
                            modifier = Modifier.size(20.dp),
                        )
                    }
                    IconButton(
                        onClick = if (isInChannel) onLeaveChannel else onBackToServers,
                        modifier = Modifier.size(40.dp),
                    ) {
                        Icon(
                            imageVector = if (isInChannel) Icons.Default.CallEnd else Icons.AutoMirrored.Filled.ArrowBack,
                            contentDescription = if (isInChannel) "Disconnect from channel" else "Back to servers",
                            tint = if (isInChannel) palette.dangerRed else palette.labelPrimary,
                            modifier = Modifier.size(20.dp),
                        )
                    }
                }
            }

            DropdownMenu(
                expanded = showMoreMenu,
                onDismissRequest = { onMoreMenuChange(false) },
                containerColor = palette.secondaryBackground,
            ) {
                DropdownMenuItem(
                    text = { Text("Audio & VAD Settings", color = palette.labelPrimary) },
                    leadingIcon = {
                        Icon(Icons.Default.Tune, contentDescription = null, tint = palette.accentBlue)
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onOpenAudioSettings()
                    },
                )
                DropdownMenuItem(
                    text = { Text("Connection Stats", color = palette.labelPrimary) },
                    leadingIcon = {
                        Icon(Icons.Default.NetworkCheck, contentDescription = null, tint = palette.activeGreen)
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onOpenStats()
                    },
                )
                if (isInChannel && allowScreenShare) {
                    DropdownMenuItem(
                        text = {
                            Text(
                                text = if (isScreenSharing) "Stop Screen Share" else "Share Screen",
                                color = palette.labelPrimary,
                            )
                        },
                        leadingIcon = {
                            Icon(
                                imageVector = if (isScreenSharing) Icons.Default.StopScreenShare else Icons.Default.ScreenShare,
                                contentDescription = null,
                                tint = palette.labelPrimary,
                            )
                        },
                        onClick = {
                            onMoreMenuChange(false)
                            onToggleScreenShare()
                        },
                    )
                }
                HorizontalDivider(color = palette.glassBorder)
                DropdownMenuItem(
                    text = { Text("Create Channel", color = palette.labelPrimary) },
                    leadingIcon = {
                        Icon(Icons.Default.Add, contentDescription = null, tint = palette.labelPrimary)
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onOpenCreateChannel()
                    },
                )
                DropdownMenuItem(
                    text = { Text("Refresh Channels", color = palette.labelPrimary) },
                    leadingIcon = {
                        Icon(Icons.Default.Refresh, contentDescription = null, tint = palette.labelPrimary)
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onRefresh()
                    },
                )
                DropdownMenuItem(
                    text = { Text("Back to Servers", color = palette.dangerRed) },
                    leadingIcon = {
                        Icon(
                            Icons.AutoMirrored.Filled.ArrowBack,
                            contentDescription = null,
                            tint = palette.dangerRed,
                        )
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onBackToServers()
                    },
                )
            }
        }
    }
}

@Composable
private fun ChannelListPane(
    state: ChannelSessionUiState,
    metrics: NeoMumbleMetrics,
    bottomPadding: androidx.compose.ui.unit.Dp,
    onSearchQueryChange: (String) -> Unit,
    onJoinChannel: (Channel) -> Unit,
    onDeleteChannel: (String) -> Unit,
    onTapParticipant: (VoiceParticipant) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val rootId = state.serverInfo?.rootChannelId ?: "root"
    val rows = state.visibleChannelRows
    val participantsMap = state.participantsByChannel

    Column(modifier = modifier) {
        // Glass search field filtering channels & participants live
        OutlinedTextField(
            value = state.searchQuery,
            onValueChange = onSearchQueryChange,
            leadingIcon = {
                Icon(
                    imageVector = Icons.Default.Search,
                    contentDescription = null,
                    tint = palette.labelTertiary,
                    modifier = Modifier.size(18.dp),
                )
            },
            placeholder = {
                Text(
                    text = "Search channels or participants",
                    color = palette.labelTertiary,
                    style = MaterialTheme.typography.bodyMedium,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            },
            singleLine = true,
            shape = glassRoundedShape(metrics.rowCornerRadius),
            colors = OutlinedTextFieldDefaults.colors(
                focusedContainerColor = palette.glassSurface,
                unfocusedContainerColor = palette.glassSurface,
                focusedBorderColor = palette.accentBlue.copy(alpha = 0.5f),
                unfocusedBorderColor = palette.glassBorder,
                focusedTextColor = palette.labelPrimary,
                unfocusedTextColor = palette.labelPrimary,
            ),
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = metrics.paneHorizontalPadding, vertical = 6.dp),
        )

        LazyColumn(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
            contentPadding = PaddingValues(
                start = metrics.paneHorizontalPadding,
                end = metrics.paneHorizontalPadding,
                top = 4.dp,
                bottom = bottomPadding,
            ),
            verticalArrangement = Arrangement.spacedBy(metrics.rowSpacing),
        ) {
            items(rows, key = { it.channel.id }) { row ->
                val isActive = row.channel.id == state.activeChannelId
                val participants = participantsMap[row.channel.id].orEmpty()
                val hasChildren = state.channels.any { it.parentId == row.channel.id }
                ChannelRowCard(
                    channel = row.channel,
                    depth = row.depth,
                    metrics = metrics,
                    isActive = isActive,
                    hasChildren = hasChildren,
                    canDelete = row.channel.id != rootId && !hasChildren,
                    participants = participants,
                    audioOverrideLookup = { state.userAudioOverride(it) },
                    onJoin = { onJoinChannel(row.channel) },
                    onDelete = { onDeleteChannel(row.channel.id) },
                    onTapParticipant = onTapParticipant,
                )
            }
        }
    }
}

@Composable
private fun ChannelRowCard(
    channel: Channel,
    depth: Int,
    metrics: NeoMumbleMetrics,
    isActive: Boolean,
    hasChildren: Boolean,
    canDelete: Boolean,
    participants: List<VoiceParticipant>,
    audioOverrideLookup: (String) -> UserAudioOverride,
    onJoin: () -> Unit,
    onDelete: () -> Unit,
    onTapParticipant: (VoiceParticipant) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(metrics.rowCornerRadius)
    val rowBg = if (isActive) palette.activeChannelTint else palette.normalRowTint
    val borderColor = if (isActive) palette.activeChannelBorder else palette.glassBorder
    val isFull = channel.maxUsers > 0 && participants.size >= channel.maxUsers
    val channelTitleColor = if (isActive) palette.activeGreen else palette.labelPrimary

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = metrics.indentUnit * depth),
        verticalArrangement = Arrangement.spacedBy(metrics.rowSpacing),
    ) {
        Surface(
            shape = shape,
            color = rowBg,
            border = palette.glassBorderStroke(borderColor),
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(min = metrics.rowMinHeight)
                .neoGlassShadow(palette, shape, elevation = 3.dp)
                .clickable(onClick = onJoin),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(
                        horizontal = metrics.rowPaddingHorizontal,
                        vertical = metrics.rowPaddingVertical,
                    ),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (hasChildren) {
                    Icon(
                        imageVector = Icons.Default.ExpandMore,
                        contentDescription = null,
                        tint = if (isActive) palette.labelPrimary else palette.labelTertiary,
                        modifier = Modifier.size(16.dp),
                    )
                } else {
                    Spacer(modifier = Modifier.width(16.dp))
                }
                Icon(
                    imageVector = Icons.Default.Tag,
                    contentDescription = null,
                    tint = channelTitleColor,
                    modifier = Modifier.size(16.dp),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = channel.name,
                        style = MaterialTheme.typography.bodyLarge,
                        fontWeight = if (isActive) FontWeight.SemiBold else FontWeight.Medium,
                        color = channelTitleColor,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (channel.description.isNotBlank()) {
                        Text(
                            text = channel.description,
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.labelSecondary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                if (channel.maxUsers > 0 || participants.isNotEmpty()) {
                    val badgeText = if (channel.maxUsers > 0) {
                        "${participants.size}/${channel.maxUsers}"
                    } else {
                        participants.size.toString()
                    }
                    Surface(
                        shape = CircleShape,
                        color = if (isFull) palette.redGlassCapsule else palette.countBadgeBackground,
                        modifier = Modifier.heightIn(min = NeoMumbleTokens.CountBadgeMinHeight),
                    ) {
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
                        ) {
                            Text(
                                text = badgeText,
                                fontSize = 11.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = if (isFull) palette.dangerRed else palette.countBadgeContent,
                            )
                        }
                    }
                }
                if (canDelete) {
                    IconButton(
                        onClick = onDelete,
                        modifier = Modifier.size(28.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Delete,
                            contentDescription = "Delete ${channel.name}",
                            tint = palette.labelTertiary,
                            modifier = Modifier.size(15.dp),
                        )
                    }
                }
            }
        }

        // Participant glass rows with speaking rings & per-user gain badges
        if (participants.isNotEmpty()) {
            participants.forEach { participant ->
                ParticipantRowCard(
                    participant = participant,
                    metrics = metrics,
                    audioOverride = audioOverrideLookup(participant.id),
                    onClick = { onTapParticipant(participant) },
                )
            }
        }
    }
}

@Composable
private fun ParticipantRowCard(
    participant: VoiceParticipant,
    metrics: NeoMumbleMetrics,
    audioOverride: UserAudioOverride,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(metrics.rowCornerRadius)
    val isTalking = participant.talkingState == TalkingState.Talking
    val ringColor = if (isTalking) palette.activeGreen else Color.Transparent
    val volumePercent = (audioOverride.volume * 100).roundToInt()
    val showVolumeBadge = abs(audioOverride.volume - UserAudioOverride.DEFAULT_VOLUME) > 0.01f

    Surface(
        shape = shape,
        color = palette.userRowTint,
        border = palette.glassBorderStroke(
            if (isTalking) palette.activeGreen else palette.userRowBorder,
        ),
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = metrics.indentUnit)
            .heightIn(min = metrics.rowMinHeight)
            .neoGlassShadow(palette, shape, elevation = 2.dp)
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(
                    horizontal = metrics.rowPaddingHorizontal,
                    vertical = metrics.rowPaddingVertical,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            // Avatar with speaking ring
            Box(
                modifier = Modifier
                    .size(24.dp)
                    .clip(CircleShape)
                    .background(if (isTalking) palette.activeGreen.copy(alpha = 0.22f) else palette.systemGray4)
                    .border(
                        width = if (isTalking) 2.dp else 0.dp,
                        color = ringColor,
                        shape = CircleShape,
                    ),
                contentAlignment = Alignment.Center,
            ) {
                Icon(
                    imageVector = Icons.Default.Person,
                    contentDescription = null,
                    tint = if (isTalking) palette.activeGreen else palette.labelPrimary,
                    modifier = Modifier.size(15.dp),
                )
            }

            Text(
                text = participant.displayName,
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = if (isTalking) FontWeight.SemiBold else FontWeight.Medium,
                color = if (isTalking) palette.activeGreen else palette.accentBlue,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )

            if (showVolumeBadge) {
                Surface(
                    shape = CircleShape,
                    color = palette.countBadgeBackground,
                ) {
                    Text(
                        text = "$volumePercent%",
                        fontSize = 11.sp,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                        modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                    )
                }
            }
            if (audioOverride.isLocallyMuted) {
                Icon(
                    imageVector = Icons.Default.VolumeOff,
                    contentDescription = "Locally muted",
                    tint = palette.warningOrange,
                    modifier = Modifier.size(16.dp),
                )
            }
            if (participant.isDeafened) {
                Icon(
                    imageVector = Icons.Default.HeadsetOff,
                    contentDescription = "Deafened",
                    tint = palette.dangerRed,
                    modifier = Modifier.size(16.dp),
                )
            } else if (participant.isMuted) {
                Icon(
                    imageVector = Icons.Default.MicOff,
                    contentDescription = "Muted",
                    tint = palette.dangerRed,
                    modifier = Modifier.size(16.dp),
                )
            } else {
                Icon(
                    imageVector = Icons.Default.CheckCircle,
                    contentDescription = "Connected",
                    tint = palette.activeGreen,
                    modifier = Modifier.size(16.dp),
                )
            }
            Icon(
                imageVector = Icons.Default.ChevronRight,
                contentDescription = "User audio settings",
                tint = palette.labelSecondary,
                modifier = Modifier.size(14.dp),
            )
        }
    }
}

@Composable
private fun CreateChannelDialog(
    parentChannelId: String,
    onDismiss: () -> Unit,
    onCreate: (name: String, description: String) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    var name by remember { mutableStateOf("") }
    var description by remember { mutableStateOf("") }

    val fieldColors = OutlinedTextFieldDefaults.colors(
        focusedBorderColor = palette.accentBlue,
        unfocusedBorderColor = palette.glassBorder,
        focusedTextColor = palette.labelPrimary,
        unfocusedTextColor = palette.labelPrimary,
        focusedLabelColor = palette.accentBlue,
        unfocusedLabelColor = palette.labelSecondary,
    )

    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = palette.secondaryBackground,
        titleContentColor = palette.labelPrimary,
        title = { Text("Create Channel") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = "Parent: $parentChannelId",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text("Channel Name") },
                    singleLine = true,
                    shape = glassRoundedShape(12.dp),
                    colors = fieldColors,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(modifier = Modifier.height(2.dp))
                OutlinedTextField(
                    value = description,
                    onValueChange = { description = it },
                    label = { Text("Description") },
                    shape = glassRoundedShape(12.dp),
                    colors = fieldColors,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = { onCreate(name, description) },
                enabled = name.isNotBlank(),
            ) {
                Text("Create", color = palette.accentBlue, fontWeight = FontWeight.SemiBold)
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel", color = palette.labelSecondary)
            }
        },
    )
}
