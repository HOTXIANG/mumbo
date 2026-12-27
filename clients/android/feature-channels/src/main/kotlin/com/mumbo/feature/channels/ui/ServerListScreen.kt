package com.mumbo.feature.channels.ui

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Dns
import androidx.compose.material.icons.filled.Headset
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.UpdateChannel
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.feature.channels.ChannelSessionUiState
import com.mumbo.feature.channels.LocalInputMonitorState
import com.mumbo.feature.channels.ServerListContentType
import com.mumbo.feature.channels.TransmitMode
import com.mumbo.feature.channels.VadDetectionMode
import kotlinx.coroutines.flow.StateFlow

/**
 * Welcome & Favourite Servers screen faithfully replicating:
 * - `docs/ui-reference/neomumble/screenshots/iphone-welcome-{light,dark}.png`
 * - `docs/ui-reference/neomumble/screenshots/iphone-favourites-{light,dark}.png`
 * - `docs/ui-reference/neomumble/design-tokens.md` §§1, 2, 4.2, 5.
 *
 * Cold-start invariant: never requests microphone permission or opens audio capture on this screen.
 */
@Composable
fun ServerListScreen(
    state: ChannelSessionUiState,
    onConnectServer: (ServerBookmark) -> Unit,
    onAddServer: (name: String, baseUrl: String, identity: String, displayName: String) -> Unit,
    onRemoveServer: (String) -> Unit,
    onDismissFeedback: () -> Unit = {},
    onTransmitModeChange: (TransmitMode) -> Unit = {},
    onVadModeChange: (VadDetectionMode) -> Unit = {},
    onVadThresholdsChange: (Float, Float) -> Unit = { _, _ -> },
    onSilenceHoldChange: (Int) -> Unit = {},
    onMicVolumeChange: (Float) -> Unit = {},
    onStereoInputChange: (Boolean) -> Unit = {},
    onSelectAudioDevice: (String) -> Unit = {},
    onLocalInputMonitorEnabledChange: (Boolean) -> Unit = {},
    localInputMonitorFlow: StateFlow<LocalInputMonitorState>? = null,
    onOpenUpdateSheet: () -> Unit = {},
    onDismissUpdateSheet: () -> Unit = {},
    onCheckForUpdates: () -> Unit = {},
    onDownloadUpdate: () -> Unit = {},
    onCancelUpdateDownload: () -> Unit = {},
    onInstallUpdate: (Boolean) -> Unit = {},
    onSkipUpdateVersion: () -> Unit = {},
    onClearSkippedUpdateVersion: () -> Unit = {},
    onUpdateChannelChange: (UpdateChannel) -> Unit = {},
    onAutoCheckUpdatesChange: (Boolean) -> Unit = {},
    onApplyCustomUpdateManifestUrl: (String) -> Unit = {},
    onResetCustomUpdateManifestUrl: () -> Unit = {},
    onOpenUnknownSourcesSettings: () -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    var showAddDialog by remember { mutableStateOf(false) }
    var showAudioSettings by remember { mutableStateOf(false) }

    BoxWithConstraints(
        modifier = modifier
            .fillMaxSize()
            .background(palette.background)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        val isSideBySide = maxWidth.value >= NeoMumbleTokens.WELCOME_SIDE_BY_SIDE_WIDTH_DP
        val metrics = NeoMumbleTokens.metricsFor(isSideBySide)

        Column(modifier = Modifier.fillMaxSize()) {
            // Top bar matching NeoMumble iOS circular glass chrome
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = metrics.paneHorizontalPadding, vertical = 10.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                CircularGlassButton(
                    icon = Icons.Default.Settings,
                    contentDescription = "Audio settings",
                    onClick = { showAudioSettings = true },
                )
                Text(
                    text = "Mumbo",
                    style = MaterialTheme.typography.titleLarge,
                    color = palette.labelPrimary,
                )
                CircularGlassButton(
                    icon = Icons.Default.Add,
                    contentDescription = "Add server",
                    onClick = { showAddDialog = true },
                )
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

            if (isSideBySide) {
                Row(
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(horizontal = metrics.paneHorizontalPadding, vertical = 12.dp),
                    horizontalArrangement = Arrangement.spacedBy(24.dp),
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    WelcomeBrandHero(
                        logoSize = 112.dp,
                        modifier = Modifier.weight(0.45f),
                    )
                    ServerCardsColumn(
                        state = state,
                        metrics = metrics,
                        onConnectServer = onConnectServer,
                        onAddClick = { showAddDialog = true },
                        onRemoveServer = onRemoveServer,
                        modifier = Modifier.weight(0.55f),
                    )
                }
            } else {
                LazyColumn(
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(
                        horizontal = metrics.paneHorizontalPadding,
                        vertical = 12.dp,
                    ),
                    verticalArrangement = Arrangement.spacedBy(metrics.favouriteRowSpacing),
                ) {
                    item(
                        key = "welcome-hero",
                        contentType = ServerListContentType.HERO,
                    ) {
                        WelcomeBrandHero(
                            logoSize = 128.dp,
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(top = 8.dp, bottom = 12.dp),
                        )
                    }

                    item(
                        key = "favourites-summary-card",
                        contentType = ServerListContentType.SUMMARY_CARD,
                    ) {
                        FavouriteSummaryCard(
                            serverCount = state.bookmarks.size,
                            cornerRadius = NeoMumbleTokens.WelcomeCardCornerRadius,
                            onClick = {
                                val first = state.bookmarks.firstOrNull()
                                if (first != null) {
                                    onConnectServer(first)
                                } else {
                                    showAddDialog = true
                                }
                            },
                        )
                    }

                    if (state.isLoading) {
                        item(
                            key = "loading-indicator",
                            contentType = ServerListContentType.LOADING,
                        ) {
                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(vertical = 10.dp),
                                horizontalArrangement = Arrangement.Center,
                            ) {
                                CircularProgressIndicator(
                                    color = palette.accentBlue,
                                    modifier = Modifier.size(28.dp),
                                    strokeWidth = 2.5.dp,
                                )
                            }
                        }
                    }

                    item(
                        key = "saved-servers-header",
                        contentType = ServerListContentType.SECTION_HEADER,
                    ) {
                        Text(
                            text = "Favourite Servers",
                            style = MaterialTheme.typography.titleMedium,
                            color = palette.labelSecondary,
                            modifier = Modifier.padding(start = 6.dp, top = 8.dp),
                        )
                    }

                    if (state.bookmarks.isEmpty()) {
                        item(
                            key = "empty-state",
                            contentType = ServerListContentType.EMPTY_STATE,
                        ) {
                            Text(
                                text = "No saved servers yet. Tap + to add a Mumbo control plane server.",
                                style = MaterialTheme.typography.bodyMedium,
                                color = palette.labelTertiary,
                                textAlign = TextAlign.Center,
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .padding(vertical = 24.dp),
                            )
                        }
                    } else {
                        items(
                            items = state.bookmarks,
                            key = { it.id },
                            contentType = { ServerListContentType.BOOKMARK },
                        ) { bookmark ->
                            FavouriteServerCard(
                                bookmark = bookmark,
                                metrics = metrics,
                                onClick = { onConnectServer(bookmark) },
                                onDelete = { onRemoveServer(bookmark.id) },
                            )
                        }
                    }
                }
            }
        }
    }

    if (showAddDialog) {
        AddServerDialog(
            onDismiss = { showAddDialog = false },
            onSave = { name, url, identity, displayName ->
                onAddServer(name, url, identity, displayName)
                showAddDialog = false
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
            localInputMonitorLevel = state.localInputMonitorLevel,
            localInputMonitorDbfs = state.localInputMonitorDbfs,
            localInputMonitorFlow = localInputMonitorFlow,
            isMuted = state.isMuted,
            onLocalInputMonitorEnabledChange = onLocalInputMonitorEnabledChange,
            onOpenUpdates = {
                showAudioSettings = false
                onOpenUpdateSheet()
            },
            onDismiss = { showAudioSettings = false },
        )
    }

    if (state.updateState.isSheetVisible) {
        UpdateSheet(
            state = state.updateState,
            isVoiceActive = state.connectionState is VoiceConnectionState.Connected,
            onDismiss = onDismissUpdateSheet,
            onCheckForUpdates = onCheckForUpdates,
            onDownloadUpdate = onDownloadUpdate,
            onCancelDownload = onCancelUpdateDownload,
            onInstallUpdate = onInstallUpdate,
            onSkipVersion = onSkipUpdateVersion,
            onClearSkippedVersion = onClearSkippedUpdateVersion,
            onChannelChange = onUpdateChannelChange,
            onAutoCheckChange = onAutoCheckUpdatesChange,
            onApplyCustomManifestUrl = onApplyCustomUpdateManifestUrl,
            onResetCustomManifestUrl = onResetCustomUpdateManifestUrl,
            onOpenUnknownSourcesSettings = onOpenUnknownSourcesSettings,
        )
    }
}

@Composable
private fun ServerCardsColumn(
    state: ChannelSessionUiState,
    metrics: NeoMumbleMetrics,
    onConnectServer: (ServerBookmark) -> Unit,
    onAddClick: () -> Unit,
    onRemoveServer: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    LazyColumn(
        modifier = modifier.fillMaxSize(),
        verticalArrangement = Arrangement.spacedBy(metrics.favouriteRowSpacing),
        contentPadding = PaddingValues(vertical = 8.dp),
    ) {
        item(
            key = "wide-summary-card",
            contentType = ServerListContentType.SUMMARY_CARD,
        ) {
            FavouriteSummaryCard(
                serverCount = state.bookmarks.size,
                cornerRadius = NeoMumbleTokens.WelcomeCardCornerRadius,
                onClick = {
                    val first = state.bookmarks.firstOrNull()
                    if (first != null) onConnectServer(first) else onAddClick()
                },
            )
        }
        if (state.isLoading) {
            item(
                key = "wide-loading",
                contentType = ServerListContentType.LOADING,
            ) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.Center,
                ) {
                    CircularProgressIndicator(
                        color = palette.accentBlue,
                        modifier = Modifier.size(24.dp),
                        strokeWidth = 2.5.dp,
                    )
                }
            }
        }
        items(
            items = state.bookmarks,
            key = { it.id },
            contentType = { ServerListContentType.BOOKMARK },
        ) { bookmark ->
            FavouriteServerCard(
                bookmark = bookmark,
                metrics = metrics,
                onClick = { onConnectServer(bookmark) },
                onDelete = { onRemoveServer(bookmark.id) },
            )
        }
    }
}

@Composable
private fun CircularGlassButton(
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassCapsuleShape()
    Surface(
        shape = shape,
        color = palette.glassElevated,
        border = palette.glassBorderStroke(),
        modifier = Modifier
            .size(NeoMumbleTokens.MinTouchTarget)
            .neoGlassShadow(palette, shape)
            .clickable(onClick = onClick),
    ) {
        Box(contentAlignment = Alignment.Center) {
            Icon(
                imageVector = icon,
                contentDescription = contentDescription,
                tint = palette.labelPrimary,
                modifier = Modifier.size(20.dp),
            )
        }
    }
}

/**
 * Brand hero replicating NeoMumble WelcomeView dual-layer glow (`design-tokens.md` §2):
 * Purple glass glow in Light Mode, translucent white glow in Dark Mode.
 */
@Composable
private fun WelcomeBrandHero(
    logoSize: Dp,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val innerBadgeColor = if (palette.isDark) {
        Color(0xFF2C2C2E)
    } else {
        Color(0xFFA79BFF).copy(alpha = 0.32f)
    }
    val iconTint = if (palette.isDark) {
        Color(0xFFE5E5EA)
    } else {
        Color(0xFF6B5CE7)
    }

    Column(
        modifier = modifier,
        horizontalAlignment = Alignment.CenterHorizontally,
    ) {
        Box(
            modifier = Modifier
                .size(logoSize)
                .drawBehind {
                    val radiusOuter = size.minDimension * 0.62f
                    val radiusInner = size.minDimension * 0.42f
                    drawCircle(
                        brush = Brush.radialGradient(
                            colors = listOf(palette.logoGlowPrimary, Color.Transparent),
                            radius = radiusOuter,
                        ),
                        radius = radiusOuter,
                    )
                    drawCircle(
                        brush = Brush.radialGradient(
                            colors = listOf(palette.logoGlowInner, Color.Transparent),
                            radius = radiusInner,
                        ),
                        radius = radiusInner,
                    )
                },
            contentAlignment = Alignment.Center,
        ) {
            Surface(
                shape = glassRoundedShape(30.dp),
                color = innerBadgeColor,
                border = palette.glassBorderStroke(
                    if (palette.isDark) Color.White.copy(alpha = 0.22f)
                    else Color(0xFF6B5CE7).copy(alpha = 0.30f),
                ),
                modifier = Modifier
                    .size(logoSize * 0.72f)
                    .neoGlassShadow(palette, glassRoundedShape(30.dp), elevation = 8.dp),
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        imageVector = Icons.Default.Headset,
                        contentDescription = "Mumbo logo",
                        tint = iconTint,
                        modifier = Modifier.size(logoSize * 0.42f),
                    )
                }
            }
        }
        Spacer(modifier = Modifier.height(14.dp))
        Text(
            text = "Join a Server",
            style = MaterialTheme.typography.headlineSmall,
            color = palette.labelPrimary,
            textAlign = TextAlign.Center,
        )
        Spacer(modifier = Modifier.height(4.dp))
        Text(
            text = "Choose a favourite server to connect quickly",
            style = MaterialTheme.typography.bodyMedium,
            color = palette.labelSecondary,
            textAlign = TextAlign.Center,
        )
    }
}

@Composable
private fun FavouriteSummaryCard(
    serverCount: Int,
    cornerRadius: Dp,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(cornerRadius)
    Surface(
        shape = shape,
        color = palette.clearGlassSurface,
        border = palette.glassBorderStroke(palette.clearGlassBorder),
        modifier = Modifier
            .fillMaxWidth()
            .neoGlassShadow(palette, shape)
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 20.dp, vertical = 18.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(16.dp),
        ) {
            Icon(
                imageVector = Icons.Default.Star,
                contentDescription = null,
                tint = palette.warningYellow,
                modifier = Modifier.size(28.dp),
            )
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = "Favourite Servers",
                    style = MaterialTheme.typography.titleMedium,
                    color = palette.labelPrimary,
                )
                Spacer(modifier = Modifier.height(2.dp))
                Text(
                    text = if (serverCount == 1) "1 saved server" else "$serverCount saved servers",
                    style = MaterialTheme.typography.bodyMedium,
                    color = palette.labelSecondary,
                )
            }
            Icon(
                imageVector = Icons.Default.ChevronRight,
                contentDescription = null,
                tint = palette.accentBlue,
                modifier = Modifier.size(22.dp),
            )
        }
    }
}

@Composable
private fun FavouriteServerCard(
    bookmark: ServerBookmark,
    metrics: NeoMumbleMetrics,
    onClick: () -> Unit,
    onDelete: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(metrics.favouriteRowCornerRadius)
    Surface(
        shape = shape,
        color = palette.clearGlassSurface,
        border = palette.glassBorderStroke(palette.clearGlassBorder),
        modifier = Modifier
            .fillMaxWidth()
            .neoGlassShadow(palette, shape)
            .clickable(onClick = onClick),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(
                    horizontal = metrics.favouriteRowPaddingH,
                    vertical = metrics.favouriteRowPaddingV,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(3.dp),
            ) {
                Text(
                    text = bookmark.name,
                    style = MaterialTheme.typography.titleMedium,
                    color = palette.labelPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Dns,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(13.dp),
                    )
                    Text(
                        text = bookmark.baseUrl,
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Person,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(13.dp),
                    )
                    Text(
                        text = "${bookmark.displayName} (${bookmark.identity})",
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.labelTertiary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
            IconButton(
                onClick = onDelete,
                modifier = Modifier.size(36.dp),
            ) {
                Icon(
                    imageVector = Icons.Default.Delete,
                    contentDescription = "Remove ${bookmark.name}",
                    tint = palette.labelSecondary,
                    modifier = Modifier.size(18.dp),
                )
            }
            Icon(
                imageVector = Icons.Default.ChevronRight,
                contentDescription = "Connect to ${bookmark.name}",
                tint = palette.accentBlue,
                modifier = Modifier.size(20.dp),
            )
        }
    }
}

@Composable
private fun AddServerDialog(
    onDismiss: () -> Unit,
    onSave: (name: String, baseUrl: String, identity: String, displayName: String) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    var name by remember { mutableStateOf("") }
    var baseUrl by remember { mutableStateOf("http://10.0.2.2:8080") }
    var identity by remember { mutableStateOf("mumbo-android") }
    var displayName by remember { mutableStateOf("Android User") }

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
        title = { Text("Add Server") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text("Label") },
                    singleLine = true,
                    shape = glassRoundedShape(12.dp),
                    colors = fieldColors,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = baseUrl,
                    onValueChange = { baseUrl = it },
                    label = { Text("Control Plane URL") },
                    singleLine = true,
                    shape = glassRoundedShape(12.dp),
                    colors = fieldColors,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = identity,
                    onValueChange = { identity = it },
                    label = { Text("Identity") },
                    singleLine = true,
                    shape = glassRoundedShape(12.dp),
                    colors = fieldColors,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = displayName,
                    onValueChange = { displayName = it },
                    label = { Text("Display Name") },
                    singleLine = true,
                    shape = glassRoundedShape(12.dp),
                    colors = fieldColors,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = { onSave(name, baseUrl, identity, displayName) },
                enabled = baseUrl.isNotBlank() && identity.isNotBlank(),
            ) {
                Text("Save", color = palette.accentBlue, fontWeight = FontWeight.SemiBold)
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel", color = palette.labelSecondary)
            }
        },
    )
}
