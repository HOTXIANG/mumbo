package com.mumbo.feature.channels.ui

import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.CallEnd
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.FiberManualRecord
import androidx.compose.material.icons.filled.GraphicEq
import androidx.compose.material.icons.filled.Headset
import androidx.compose.material.icons.filled.HeadsetOff
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.MicOff
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.ScreenShare
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.StopScreenShare
import androidx.compose.material.icons.filled.Tag
import androidx.compose.material.icons.filled.VolumeUp
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledTonalIconButton
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import com.mumbo.core.network.Channel
import com.mumbo.core.voice.TalkingState
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.feature.channels.ChannelSessionUiState
import com.mumbo.feature.channels.FeedbackType
import com.mumbo.feature.channels.TransmitMode

@OptIn(ExperimentalMaterial3Api::class)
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
    modifier: Modifier = Modifier,
) {
    var showCreateDialog by remember { mutableStateOf(false) }

    Scaffold(
        modifier = modifier,
        topBar = {
            TopAppBar(
                title = {
                    Column {
                        Text(state.serverInfo?.name ?: state.activeBookmark?.name ?: "Channels")
                        val subtitle = when (val conn = state.connectionState) {
                            is VoiceConnectionState.Connected -> "Connected · ${conn.roomName}"
                            is VoiceConnectionState.Connecting -> "Connecting · ${conn.roomName}"
                            is VoiceConnectionState.Failed -> "Voice error: ${conn.message}"
                            VoiceConnectionState.Disconnected -> "${state.channels.size} channels"
                        }
                        Text(
                            text = subtitle,
                            style = MaterialTheme.typography.labelSmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "Back to servers")
                    }
                },
                actions = {
                    IconButton(onClick = onRefresh) {
                        Icon(Icons.Default.Refresh, contentDescription = "Refresh channels")
                    }
                    IconButton(onClick = { showCreateDialog = true }) {
                        Icon(Icons.Default.Add, contentDescription = "Create channel")
                    }
                },
            )
        },
        bottomBar = {
            VoiceControlsBar(
                state = state,
                onToggleMute = onToggleMute,
                onToggleDeafen = onToggleDeafen,
                onLeaveChannel = onLeaveChannel,
                onTransmitModeChange = onTransmitModeChange,
                onSelectAudioDevice = onSelectAudioDevice,
                onToggleScreenShare = onToggleScreenShare,
            )
        },
    ) { innerPadding ->
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(innerPadding),
        ) {
            Column(modifier = Modifier.fillMaxSize()) {
                if (state.isRecording) {
                    Surface(
                        color = MaterialTheme.colorScheme.errorContainer,
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = 16.dp, vertical = 4.dp),
                        shape = MaterialTheme.shapes.small,
                    ) {
                        Row(
                            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Icon(
                                imageVector = Icons.Default.FiberManualRecord,
                                contentDescription = null,
                                tint = MaterialTheme.colorScheme.error,
                                modifier = Modifier.size(14.dp),
                            )
                            Spacer(modifier = Modifier.width(6.dp))
                            Text(
                                text = "Recording in progress",
                                style = MaterialTheme.typography.labelMedium,
                                color = MaterialTheme.colorScheme.onErrorContainer,
                            )
                        }
                    }
                }

                OutlinedTextField(
                    value = state.searchQuery,
                    onValueChange = onSearchQueryChange,
                    leadingIcon = { Icon(Icons.Default.Search, contentDescription = null) },
                    placeholder = { Text("Search channels or participants") },
                    singleLine = true,
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 8.dp),
                )

                state.feedback?.let { feedback ->
                    val color = when (feedback.type) {
                        FeedbackType.Error -> MaterialTheme.colorScheme.error
                        FeedbackType.Success -> MaterialTheme.colorScheme.primary
                        FeedbackType.Info -> MaterialTheme.colorScheme.onSurfaceVariant
                    }
                    Text(
                        text = feedback.message,
                        color = color,
                        style = MaterialTheme.typography.bodySmall,
                        modifier = Modifier.padding(horizontal = 16.dp, vertical = 4.dp),
                    )
                }

                val rootId = state.serverInfo?.rootChannelId ?: "root"
                val rows = state.visibleChannelRows
                val participantsMap = state.participantsByChannel

                LazyColumn(
                    contentPadding = PaddingValues(start = 12.dp, end = 12.dp, bottom = 96.dp),
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    items(rows, key = { it.channel.id }) { row ->
                        val isActive = row.channel.id == state.activeChannelId
                        val participants = participantsMap[row.channel.id].orEmpty()
                        val hasChildren = state.channels.any { it.parentId == row.channel.id }
                        ChannelRowItem(
                            channel = row.channel,
                            depth = row.depth,
                            isActive = isActive,
                            canDelete = row.channel.id != rootId && !hasChildren,
                            participants = participants,
                            onJoin = { onRequestJoinChannel(row.channel) },
                            onDelete = { onDeleteChannel(row.channel.id) },
                        )
                    }
                }
            }

            if (state.activeChannelId != null && state.transmitMode == TransmitMode.PTT) {
                PushToTalkButton(
                    isPressed = state.isPttPressed,
                    onPressedChange = onPttPressedChange,
                    modifier = Modifier
                        .align(Alignment.BottomEnd)
                        .padding(16.dp),
                )
            }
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
}

@Composable
private fun ChannelRowItem(
    channel: Channel,
    depth: Int,
    isActive: Boolean,
    canDelete: Boolean,
    participants: List<VoiceParticipant>,
    onJoin: () -> Unit,
    onDelete: () -> Unit,
) {
    val containerColor = if (isActive) {
        MaterialTheme.colorScheme.primaryContainer
    } else {
        MaterialTheme.colorScheme.surface
    }
    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = (depth * 18).dp),
    ) {
        Surface(
            color = containerColor,
            shape = MaterialTheme.shapes.medium,
            onClick = onJoin,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 12.dp, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Icon(
                    imageVector = Icons.Default.Tag,
                    contentDescription = null,
                    tint = if (isActive) {
                        MaterialTheme.colorScheme.onPrimaryContainer
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
                    modifier = Modifier.size(18.dp),
                )
                Spacer(modifier = Modifier.width(8.dp))
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = channel.name,
                        style = MaterialTheme.typography.bodyLarge,
                        fontWeight = if (isActive) FontWeight.Bold else FontWeight.Medium,
                    )
                    if (channel.description.isNotBlank()) {
                        Text(
                            text = channel.description,
                            style = MaterialTheme.typography.bodySmall,
                            color = MaterialTheme.colorScheme.onSurfaceVariant,
                        )
                    }
                }
                if (participants.isNotEmpty()) {
                    Text(
                        text = participants.size.toString(),
                        style = MaterialTheme.typography.labelMedium,
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
                if (canDelete) {
                    IconButton(onClick = onDelete, modifier = Modifier.size(32.dp)) {
                        Icon(
                            imageVector = Icons.Default.Delete,
                            contentDescription = "Delete ${channel.name}",
                            modifier = Modifier.size(16.dp),
                        )
                    }
                }
            }
        }

        if (participants.isNotEmpty()) {
            Column(
                modifier = Modifier.padding(start = 28.dp, top = 2.dp, bottom = 4.dp),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                participants.forEach { participant ->
                    Row(verticalAlignment = Alignment.CenterVertically) {
                        Icon(
                            imageVector = if (participant.talkingState == TalkingState.Talking) {
                                Icons.Default.GraphicEq
                            } else {
                                Icons.Default.Person
                            },
                            contentDescription = null,
                            tint = if (participant.talkingState == TalkingState.Talking) {
                                MaterialTheme.colorScheme.primary
                            } else {
                                MaterialTheme.colorScheme.onSurfaceVariant
                            },
                            modifier = Modifier.size(14.dp),
                        )
                        Spacer(modifier = Modifier.width(6.dp))
                        Text(
                            text = participant.displayName,
                            style = MaterialTheme.typography.bodySmall,
                        )
                        if (participant.isMuted) {
                            Spacer(modifier = Modifier.width(4.dp))
                            Icon(
                                imageVector = Icons.Default.MicOff,
                                contentDescription = "Muted",
                                tint = MaterialTheme.colorScheme.error,
                                modifier = Modifier.size(12.dp),
                            )
                        }
                    }
                }
            }
        }
    }
}

@Composable
private fun VoiceControlsBar(
    state: ChannelSessionUiState,
    onToggleMute: () -> Unit,
    onToggleDeafen: () -> Unit,
    onLeaveChannel: () -> Unit,
    onTransmitModeChange: (TransmitMode) -> Unit,
    onSelectAudioDevice: (String) -> Unit,
    onToggleScreenShare: () -> Unit,
) {
    var showAudioDevices by remember { mutableStateOf(false) }

    Surface(
        tonalElevation = 3.dp,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                FilterChip(
                    selected = state.transmitMode == TransmitMode.VAD,
                    onClick = { onTransmitModeChange(TransmitMode.VAD) },
                    label = { Text("VAD") },
                )
                FilterChip(
                    selected = state.transmitMode == TransmitMode.PTT,
                    onClick = { onTransmitModeChange(TransmitMode.PTT) },
                    label = { Text("PTT") },
                )
            }

            Row(horizontalArrangement = Arrangement.spacedBy(8.dp)) {
                if (state.availableAudioDevices.isNotEmpty()) {
                    Box {
                        FilledTonalIconButton(onClick = { showAudioDevices = true }) {
                            Icon(
                                imageVector = Icons.Default.VolumeUp,
                                contentDescription = "Select audio device",
                            )
                        }
                        DropdownMenu(
                            expanded = showAudioDevices,
                            onDismissRequest = { showAudioDevices = false },
                        ) {
                            state.availableAudioDevices.forEach { device ->
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = if (device.isSelected) "✓ ${device.name}" else device.name,
                                        )
                                    },
                                    onClick = {
                                        showAudioDevices = false
                                        onSelectAudioDevice(device.id)
                                    },
                                )
                            }
                        }
                    }
                }
                if (state.activeChannelId != null && state.allowScreenShare) {
                    FilledTonalIconButton(onClick = onToggleScreenShare) {
                        Icon(
                            imageVector = if (state.isScreenSharing) {
                                Icons.Default.StopScreenShare
                            } else {
                                Icons.Default.ScreenShare
                            },
                            contentDescription = if (state.isScreenSharing) {
                                "Stop screen share"
                            } else {
                                "Start screen share"
                            },
                        )
                    }
                }
                FilledTonalIconButton(onClick = onToggleMute) {
                    Icon(
                        imageVector = if (state.isMuted) Icons.Default.MicOff else Icons.Default.Mic,
                        contentDescription = if (state.isMuted) "Unmute" else "Mute",
                    )
                }
                FilledTonalIconButton(onClick = onToggleDeafen) {
                    Icon(
                        imageVector = if (state.isDeafened) Icons.Default.HeadsetOff else Icons.Default.Headset,
                        contentDescription = if (state.isDeafened) "Undeafen" else "Deafen",
                    )
                }
                if (state.activeChannelId != null) {
                    FilledTonalIconButton(
                        onClick = onLeaveChannel,
                        colors = IconButtonDefaults.filledTonalIconButtonColors(
                            containerColor = MaterialTheme.colorScheme.errorContainer,
                            contentColor = MaterialTheme.colorScheme.onErrorContainer,
                        ),
                    ) {
                        Icon(Icons.Default.CallEnd, contentDescription = "Leave channel")
                    }
                }
            }
        }
    }
}

@Composable
private fun PushToTalkButton(
    isPressed: Boolean,
    onPressedChange: (Boolean) -> Unit,
    modifier: Modifier = Modifier,
) {
    val currentOnPressedChange by rememberUpdatedState(onPressedChange)
    Surface(
        shape = CircleShape,
        color = if (isPressed) {
            MaterialTheme.colorScheme.primary
        } else {
            MaterialTheme.colorScheme.secondaryContainer
        },
        shadowElevation = 6.dp,
        modifier = modifier
            .size(72.dp)
            .pointerInput(Unit) {
                detectTapGestures(
                    onPress = {
                        currentOnPressedChange(true)
                        try {
                            tryAwaitRelease()
                        } finally {
                            currentOnPressedChange(false)
                        }
                    },
                )
            },
    ) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = Icons.Default.Mic,
                contentDescription = "Hold to talk",
                tint = if (isPressed) {
                    MaterialTheme.colorScheme.onPrimary
                } else {
                    MaterialTheme.colorScheme.onSecondaryContainer
                },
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
    var name by remember { mutableStateOf("") }
    var description by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("Create Channel") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                Text(
                    text = "Parent: $parentChannelId",
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text("Channel Name") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Spacer(modifier = Modifier.height(2.dp))
                OutlinedTextField(
                    value = description,
                    onValueChange = { description = it },
                    label = { Text("Description") },
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = { onCreate(name, description) },
                enabled = name.isNotBlank(),
            ) {
                Text("Create")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel")
            }
        },
    )
}
