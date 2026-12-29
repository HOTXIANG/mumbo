package com.mumbo.feature.channels.ui

import androidx.compose.animation.Crossfade
import androidx.compose.animation.core.tween
import androidx.compose.foundation.background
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
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Dns
import androidx.compose.material.icons.filled.Group
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Star
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.VerticalDivider
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.UpdateChannel
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.feature.channels.ChannelSessionUiState
import com.mumbo.feature.channels.LocalInputMonitorState
import com.mumbo.feature.channels.ServerListContentType
import com.mumbo.feature.channels.ServerStatusProbeSnapshot
import com.mumbo.feature.channels.TransmitMode
import com.mumbo.feature.channels.VadDetectionMode
import com.mumbo.feature.channels.normalizeServerStatusUrl
import kotlinx.coroutines.flow.StateFlow
import ui.feice.mochi.effect.glass.LocalMochiBackdrop
import ui.feice.mochi.effect.glass.mochiBackdropSource
import ui.feice.mochi.effect.glass.rememberMochiBackdrop
import java.util.UUID

/**
 * Server hub shown while disconnected (`docs/ui-reference/apple-native-parity/README.md`):
 * - Wide: sidebar (Servers, Saved, Setup, footer) with a detail pane for the selected section.
 * - Compact: one uncluttered list of favourite servers under the top bar.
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
    onRefreshServerStatuses: () -> Unit = {},
    onQuickConnectUrlChanged: (String) -> Unit = {},
    onServerHubForegroundChanged: (Boolean) -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    var showAddDialog by remember { mutableStateOf(false) }
    var showAudioSettings by remember { mutableStateOf(false) }
    val lifecycleOwner = LocalLifecycleOwner.current
    val latestForegroundChanged by rememberUpdatedState(onServerHubForegroundChanged)

    DisposableEffect(lifecycleOwner) {
        val lifecycle = lifecycleOwner.lifecycle
        var lastActive: Boolean? = null
        fun notify(active: Boolean) {
            if (lastActive == active) return
            lastActive = active
            latestForegroundChanged(active)
        }
        val observer = LifecycleEventObserver { _, event ->
            when (event) {
                Lifecycle.Event.ON_START,
                Lifecycle.Event.ON_RESUME,
                -> notify(true)

                Lifecycle.Event.ON_PAUSE,
                Lifecycle.Event.ON_STOP,
                -> notify(false)

                else -> Unit
            }
        }
        lifecycle.addObserver(observer)
        if (lifecycle.currentState.isAtLeast(Lifecycle.State.STARTED)) {
            notify(true)
        }
        onDispose {
            lifecycle.removeObserver(observer)
            notify(false)
        }
    }

    BoxWithConstraints(
        modifier = modifier
            .fillMaxSize()
            .background(palette.background)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        val isWide = maxWidth.value >= NeoMumbleTokens.WELCOME_SIDE_BY_SIDE_WIDTH_DP
        val sidebarWidth = welcomeSidebarWidthDp(maxWidth.value).dp
        val metrics = NeoMumbleTokens.metricsFor(isWide)
        val welcomeBackdrop = rememberMochiBackdrop(background = palette.background)
        CompositionLocalProvider(LocalMochiBackdrop provides welcomeBackdrop) {
        if (isWide) {
            // Chosen once, so adding or removing a server never moves the user to another section.
            var section by rememberSaveable {
                mutableStateOf(WelcomeSection.initial(hasBookmarks = state.bookmarks.isNotEmpty()))
            }
            Row(modifier = Modifier.fillMaxSize()) {
                WelcomeSidebar(
                    bookmarks = state.bookmarks,
                    recentBookmarks = state.recentBookmarks,
                    serverStatusByUrl = state.serverStatusByUrl,
                    selectedSection = section,
                    onSelectSection = { section = it },
                    onConnectServer = onConnectServer,
                    onOpenAudioSettings = { showAudioSettings = true },
                    modifier = Modifier
                        .width(sidebarWidth)
                        .fillMaxHeight(),
                )
                VerticalDivider(color = palette.glassBorder)
                Column(modifier = Modifier.weight(1f).fillMaxHeight()) {
                    WelcomeFeedback(state, metrics, onDismissFeedback)
                    Box(modifier = Modifier.weight(1f).fillMaxWidth().mochiBackdropSource(welcomeBackdrop)) {
                    when (section) {
                        WelcomeSection.FAVOURITES -> WelcomeDetail(
                            title = "Favourite Servers",
                            subtitle = "Choose a saved server to connect.",
                            trailing = {
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                ) {
                                    IconButton(onClick = onRefreshServerStatuses) {
                                        Icon(
                                            imageVector = Icons.Default.Refresh,
                                            contentDescription = "Refresh server status",
                                            tint = palette.accentBlue,
                                            modifier = Modifier.size(20.dp),
                                        )
                                    }
                                    TextButton(onClick = { showAddDialog = true }) {
                                        Icon(
                                            imageVector = Icons.Default.Add,
                                            contentDescription = null,
                                            tint = palette.accentBlue,
                                            modifier = Modifier.size(18.dp),
                                        )
                                        Spacer(modifier = Modifier.width(4.dp))
                                        Text("Add Server", color = palette.accentBlue)
                                    }
                                }
                            },
                        ) {
                            ServerCards(
                                state = state,
                                metrics = metrics,
                                emptyText = "No saved servers yet. Add one, or use Quick Connect.",
                                onConnectServer = onConnectServer,
                                onRemoveServer = onRemoveServer,
                                includeQuickConnect = false,
                                onQuickConnectUrlChanged = onQuickConnectUrlChanged,
                                modifier = Modifier.fillMaxSize(),
                            )
                        }

                        WelcomeSection.QUICK_CONNECT -> WelcomeDetail(
                            title = "Quick Connect",
                            subtitle = "Connect to a server without saving it.",
                            trailing = {
                                IconButton(onClick = onRefreshServerStatuses) {
                                    Icon(
                                        imageVector = Icons.Default.Refresh,
                                        contentDescription = "Refresh server status",
                                        tint = palette.accentBlue,
                                        modifier = Modifier.size(20.dp),
                                    )
                                }
                            },
                        ) {
                            QuickConnectCard(
                                isLoading = state.isLoading,
                                statusForUrl = state::serverStatusForUrl,
                                onUrlChanged = onQuickConnectUrlChanged,
                                onConnectServer = onConnectServer,
                                scrollable = true,
                            )
                        }
                    }
                    }
                }
            }
        } else {
            Column(modifier = Modifier.fillMaxSize()) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = metrics.paneHorizontalPadding, vertical = 10.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    CircularGlassButton(
                        icon = Icons.Default.Settings,
                        contentDescription = "Audio settings",
                        onClick = { showAudioSettings = true },
                    )
                    Text(
                        text = "Favourite Servers",
                        style = MaterialTheme.typography.titleLarge,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                        textAlign = TextAlign.Center,
                        modifier = Modifier.weight(1f),
                    )
                    CircularGlassButton(
                        icon = Icons.Default.Refresh,
                        contentDescription = "Refresh server status",
                        onClick = onRefreshServerStatuses,
                    )
                    CircularGlassButton(
                        icon = Icons.Default.Add,
                        contentDescription = "Add server",
                        onClick = { showAddDialog = true },
                    )
                }
                WelcomeFeedback(state, metrics, onDismissFeedback)
                ServerCards(
                    state = state,
                    metrics = metrics,
                    emptyText = "No saved servers yet. Tap + to add a Mumbo control plane server.",
                    onConnectServer = onConnectServer,
                    onRemoveServer = onRemoveServer,
                    includeQuickConnect = true,
                    onQuickConnectUrlChanged = onQuickConnectUrlChanged,
                    contentPadding = PaddingValues(
                        horizontal = metrics.paneHorizontalPadding,
                        vertical = 12.dp,
                    ),
                    modifier = Modifier
                        .fillMaxSize()
                        .mochiBackdropSource(welcomeBackdrop)
                        .imePadding(),
                )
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

/**
 * Fades between the server hub and a connected session, so signing out returns to the hub without
 * a hard cut. The system animator scale removes the fade when animations are off.
 */
@Composable
fun SessionScreenTransition(
    isConnected: Boolean,
    content: @Composable (isConnected: Boolean) -> Unit,
) {
    Crossfade(
        targetState = isConnected,
        animationSpec = tween(durationMillis = 180),
        label = "sessionScreen",
    ) { connected ->
        content(connected)
    }
}

internal enum class WelcomeSection(val title: String) {
    FAVOURITES("Favourites"),
    QUICK_CONNECT("Quick Connect"),
    ;

    companion object {
        fun initial(hasBookmarks: Boolean): WelcomeSection =
            if (hasBookmarks) FAVOURITES else QUICK_CONNECT
    }
}

/** Sidebar between 220 and 360dp, close to 260dp on common tablet widths. */
internal fun welcomeSidebarWidthDp(containerWidthDp: Float): Float =
    (containerWidthDp * 0.3f).coerceIn(220f, 360f)

@Composable
private fun WelcomeSidebar(
    bookmarks: List<ServerBookmark>,
    recentBookmarks: List<ServerBookmark>,
    serverStatusByUrl: Map<String, ServerStatusProbeSnapshot>,
    selectedSection: WelcomeSection,
    onSelectSection: (WelcomeSection) -> Unit,
    onConnectServer: (ServerBookmark) -> Unit,
    onOpenAudioSettings: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    Column(modifier = modifier.background(palette.secondaryBackground)) {
        LazyColumn(
            modifier = Modifier.weight(1f).fillMaxWidth(),
            contentPadding = PaddingValues(horizontal = 10.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            item(key = "header-servers", contentType = ServerListContentType.SECTION_HEADER) {
                WelcomeSidebarHeader("Servers")
            }
            items(
                items = WelcomeSection.entries,
                key = { it.name },
                contentType = { ServerListContentType.SIDEBAR_ROW },
            ) { section ->
                WelcomeSidebarRow(
                    icon = when (section) {
                        WelcomeSection.FAVOURITES -> Icons.Default.Star
                        WelcomeSection.QUICK_CONNECT -> Icons.Default.Bolt
                    },
                    title = section.title,
                    count = if (section == WelcomeSection.FAVOURITES) bookmarks.size else 0,
                    isSelected = section == selectedSection,
                    onClick = { onSelectSection(section) },
                )
            }
            if (bookmarks.isNotEmpty()) {
                item(key = "header-saved", contentType = ServerListContentType.SECTION_HEADER) {
                    WelcomeSidebarHeader("Saved")
                }
                items(
                    items = bookmarks,
                    key = { "saved:${it.id}" },
                    contentType = { ServerListContentType.SIDEBAR_ROW },
                ) { bookmark ->
                    WelcomeSidebarRow(
                        icon = Icons.Default.Dns,
                        title = bookmark.name,
                        statusSnapshot = normalizeServerStatusUrl(bookmark.baseUrl)?.let { serverStatusByUrl[it] },
                        onClick = { onConnectServer(bookmark) },
                    )
                }
            }
            if (recentBookmarks.isNotEmpty()) {
                item(key = "header-recent", contentType = ServerListContentType.SECTION_HEADER) {
                    WelcomeSidebarHeader("Recent")
                }
                items(
                    items = recentBookmarks,
                    key = { "sidebar-recent:${it.id}" },
                    contentType = { ServerListContentType.SIDEBAR_ROW },
                ) { recent ->
                    WelcomeSidebarRow(
                        icon = Icons.Default.Dns,
                        title = recent.name,
                        statusSnapshot = normalizeServerStatusUrl(recent.baseUrl)?.let { serverStatusByUrl[it] },
                        onClick = { onConnectServer(recent) },
                    )
                }
            }
            item(key = "header-setup", contentType = ServerListContentType.SECTION_HEADER) {
                WelcomeSidebarHeader("Setup")
            }
            item(key = "setup-audio", contentType = ServerListContentType.SIDEBAR_ROW) {
                WelcomeSidebarRow(
                    icon = Icons.Default.Mic,
                    title = "Microphone & Audio",
                    onClick = onOpenAudioSettings,
                )
            }
        }
        HorizontalDivider(color = palette.glassBorder)
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp),
        ) {
            Text(
                text = "Not signed in",
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelSecondary,
                modifier = Modifier.weight(1f),
            )
            IconButton(onClick = onOpenAudioSettings) {
                Icon(
                    imageVector = Icons.Default.Settings,
                    contentDescription = "Audio settings",
                    tint = palette.labelSecondary,
                    modifier = Modifier.size(20.dp),
                )
            }
        }
    }
}

@Composable
private fun WelcomeSidebarHeader(title: String) {
    Text(
        text = title,
        style = MaterialTheme.typography.labelMedium,
        color = rememberNeoMumblePalette().labelSecondary,
        modifier = Modifier
            .padding(start = 10.dp, top = 10.dp, bottom = 4.dp)
            .semantics { heading() },
    )
}

@Composable
private fun WelcomeSidebarRow(
    icon: ImageVector,
    title: String,
    onClick: () -> Unit,
    count: Int = 0,
    isSelected: Boolean = false,
    statusSnapshot: ServerStatusProbeSnapshot? = null,
) {
    val palette = rememberNeoMumblePalette()
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        modifier = Modifier
            .fillMaxWidth()
            .clip(glassRoundedShape(10.dp))
            .background(if (isSelected) palette.activeChannelTint else Color.Transparent)
            .clickable(onClick = onClick)
            .semantics { selected = isSelected }
            .heightIn(min = NeoMumbleTokens.MinTouchTarget)
            .padding(horizontal = 10.dp, vertical = 4.dp),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = palette.accentBlue,
            modifier = Modifier.size(18.dp),
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = title,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (statusSnapshot != null) {
                ServerStatusPills(
                    snapshot = statusSnapshot,
                    compact = true,
                    showInitialSpinner = false,
                )
            }
        }
        if (count > 0) {
            Surface(shape = CircleShape, color = palette.countBadgeBackground) {
                Text(
                    text = count.toString(),
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                    modifier = Modifier.padding(horizontal = 7.dp, vertical = 1.dp),
                )
            }
        }
    }
}

/** Detail pane: title and subtitle over content capped at 720dp and centered. */
@Composable
private fun WelcomeDetail(
    title: String,
    subtitle: String,
    trailing: @Composable () -> Unit = {},
    content: @Composable () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    Box(
        contentAlignment = Alignment.TopCenter,
        modifier = Modifier
            .fillMaxSize()
            .imePadding()
            .padding(horizontal = 28.dp, vertical = 24.dp),
    ) {
        Column(
            verticalArrangement = Arrangement.spacedBy(20.dp),
            modifier = Modifier.widthIn(max = 720.dp).fillMaxWidth(),
        ) {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Column(
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                    modifier = Modifier.weight(1f),
                ) {
                    Text(
                        text = title,
                        style = MaterialTheme.typography.headlineSmall,
                        fontWeight = FontWeight.Bold,
                        color = palette.labelPrimary,
                        modifier = Modifier.semantics { heading() },
                    )
                    Text(
                        text = subtitle,
                        style = MaterialTheme.typography.bodyMedium,
                        color = palette.labelSecondary,
                    )
                }
                trailing()
            }
            content()
        }
    }
}

@Composable
private fun WelcomeFeedback(
    state: ChannelSessionUiState,
    metrics: NeoMumbleMetrics,
    onDismissFeedback: () -> Unit,
) {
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
}

@Composable
private fun ServerCards(
    state: ChannelSessionUiState,
    metrics: NeoMumbleMetrics,
    emptyText: String,
    onConnectServer: (ServerBookmark) -> Unit,
    onRemoveServer: (String) -> Unit,
    includeQuickConnect: Boolean,
    onQuickConnectUrlChanged: (String) -> Unit,
    modifier: Modifier = Modifier,
    contentPadding: PaddingValues = PaddingValues(0.dp),
) {
    val palette = rememberNeoMumblePalette()
    LazyColumn(
        modifier = modifier,
        contentPadding = contentPadding,
        verticalArrangement = Arrangement.spacedBy(metrics.favouriteRowSpacing),
    ) {
        if (state.isLoading) {
            item(key = "loading-indicator", contentType = ServerListContentType.LOADING) {
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier.fillMaxWidth().padding(vertical = 10.dp),
                ) {
                    CircularProgressIndicator(
                        color = palette.accentBlue,
                        modifier = Modifier.size(28.dp),
                        strokeWidth = 2.5.dp,
                    )
                }
            }
        }
        if (state.bookmarks.isEmpty()) {
            item(key = "empty-state", contentType = ServerListContentType.EMPTY_STATE) {
                Text(
                    text = emptyText,
                    style = MaterialTheme.typography.bodyMedium,
                    color = palette.labelSecondary,
                    textAlign = TextAlign.Center,
                    modifier = Modifier.fillMaxWidth().padding(vertical = 24.dp),
                )
            }
        }
        items(
            items = state.bookmarks,
            key = { "bookmark:${it.id}" },
            contentType = { ServerListContentType.BOOKMARK },
        ) { bookmark ->
            FavouriteServerCard(
                bookmark = bookmark,
                metrics = metrics,
                statusSnapshot = state.serverStatusForUrl(bookmark.baseUrl),
                onClick = { onConnectServer(bookmark) },
                onDelete = { onRemoveServer(bookmark.id) },
            )
        }
        if (state.recentBookmarks.isNotEmpty()) {
            item(key = "header-recent-connections", contentType = ServerListContentType.SECTION_HEADER) {
                Text(
                    text = "Recent Connections",
                    style = MaterialTheme.typography.labelLarge,
                    color = palette.labelSecondary,
                    modifier = Modifier
                        .padding(top = 6.dp)
                        .semantics { heading() },
                )
            }
            items(
                items = state.recentBookmarks,
                key = { "recent:${it.id}" },
                contentType = { ServerListContentType.BOOKMARK },
            ) { recent ->
                FavouriteServerCard(
                    bookmark = recent,
                    metrics = metrics,
                    statusSnapshot = state.serverStatusForUrl(recent.baseUrl),
                    onClick = { onConnectServer(recent) },
                    onDelete = null,
                )
            }
        }
        if (includeQuickConnect) {
            item(key = "header-quick-connect", contentType = ServerListContentType.SECTION_HEADER) {
                Text(
                    text = "Quick Connect",
                    style = MaterialTheme.typography.labelLarge,
                    color = palette.labelSecondary,
                    modifier = Modifier
                        .padding(top = 6.dp)
                        .semantics { heading() },
                )
            }
            item(key = "quick-connect-card", contentType = ServerListContentType.BOOKMARK) {
                QuickConnectCard(
                    isLoading = state.isLoading,
                    statusForUrl = state::serverStatusForUrl,
                    onUrlChanged = onQuickConnectUrlChanged,
                    onConnectServer = onConnectServer,
                    scrollable = false,
                )
            }
        }
    }
}

@Composable
private fun QuickConnectCard(
    isLoading: Boolean,
    statusForUrl: (String) -> ServerStatusProbeSnapshot?,
    onUrlChanged: (String) -> Unit,
    onConnectServer: (ServerBookmark) -> Unit,
    scrollable: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    val form = remember { ServerFormState() }
    val shape = glassRoundedShape(18.dp)
    LaunchedEffect(form.baseUrl) {
        onUrlChanged(form.baseUrl)
    }
    Surface(
        shape = shape,
        color = palette.clearGlassSurface,
        border = palette.glassBorderStroke(palette.clearGlassBorder),
        modifier = Modifier
            .fillMaxWidth()
            .neoGlassShadow(palette, shape)
            .glassSpecularRim(palette, shape),
    ) {
        val columnModifier = if (scrollable) {
            Modifier.verticalScroll(rememberScrollState()).padding(18.dp)
        } else {
            Modifier.padding(18.dp)
        }
        Column(
            verticalArrangement = Arrangement.spacedBy(10.dp),
            modifier = columnModifier,
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    text = "Server Status",
                    style = MaterialTheme.typography.labelLarge,
                    color = palette.labelSecondary,
                )
                ServerStatusPills(snapshot = statusForUrl(form.baseUrl))
            }
            ServerFormFields(form = form, showLabel = false)
            Button(
                onClick = { onConnectServer(form.toUnsavedBookmark()) },
                enabled = form.isValid && !isLoading,
                colors = ButtonDefaults.buttonColors(
                    containerColor = palette.accentBlue,
                    contentColor = Color.White,
                ),
                modifier = Modifier.align(Alignment.End),
            ) {
                Text("Connect")
            }
        }
    }
}

/**
 * Scroll-safe flat tinted status pills replicating `ServerOnlineUsersPill` from
 * `docs/ui-reference/welcome-server-status/README.md` (zero blur/RenderEffect shaders).
 */
@Composable
private fun ServerStatusPills(
    snapshot: ServerStatusProbeSnapshot?,
    compact: Boolean = false,
    showInitialSpinner: Boolean = true,
    modifier: Modifier = Modifier,
) {
    if (snapshot == null) return
    val palette = rememberNeoMumblePalette()
    val userCountLabel = snapshot.formatUserCountLabel()
    val hasRtt = snapshot.rttMs != null
    val showSpinner = showInitialSpinner && snapshot.isProbing && !hasRtt && !snapshot.failed
    val showOffline = snapshot.failed && !hasRtt
    if (!showSpinner && !showOffline && userCountLabel == null && !hasRtt) return

    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(if (compact) 6.dp else 8.dp),
        modifier = modifier,
    ) {
        if (userCountLabel != null) {
            val isFull = snapshot.isFull
            val fgColor = if (isFull) palette.dangerRed else palette.labelSecondary
            val bgColor = if (isFull) {
                palette.dangerRed.copy(alpha = 0.14f)
            } else {
                palette.labelSecondary.copy(alpha = 0.10f)
            }
            val a11yLabel = snapshot.formatUserCountAccessibilityLabel().orEmpty()
            Surface(
                shape = RoundedCornerShape(50),
                color = bgColor,
                modifier = Modifier.clearAndSetSemantics {
                    contentDescription = a11yLabel
                },
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(3.dp),
                    modifier = Modifier.padding(horizontal = 6.dp, vertical = 2.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Group,
                        contentDescription = null,
                        tint = fgColor,
                        modifier = Modifier.size(if (compact) 10.dp else 11.dp),
                    )
                    Text(
                        text = userCountLabel,
                        style = MaterialTheme.typography.labelSmall.copy(
                            fontFeatureSettings = "tnum",
                            fontWeight = if (isFull) FontWeight.SemiBold else FontWeight.Normal,
                        ),
                        color = fgColor,
                        maxLines = 1,
                        softWrap = false,
                    )
                }
            }
        }
        when {
            showSpinner -> CircularProgressIndicator(
                color = palette.labelSecondary,
                strokeWidth = 1.5.dp,
                modifier = Modifier.size(if (compact) 12.dp else 14.dp),
            )
            showOffline -> Text(
                text = "Offline",
                style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.Medium),
                color = palette.dangerRed,
                maxLines = 1,
                softWrap = false,
            )
            hasRtt -> {
                val rtt = snapshot.rttMs ?: 0L
                val rttColor = when {
                    rtt <= NeoMumbleTokens.PING_GOOD_MAX_MS -> palette.activeGreen
                    rtt <= NeoMumbleTokens.PING_FAIR_MAX_MS -> palette.warningOrange
                    else -> palette.dangerRed
                }
                Text(
                    text = "$rtt ms",
                    style = MaterialTheme.typography.labelSmall.copy(
                        fontFeatureSettings = "tnum",
                        fontWeight = FontWeight.Medium,
                    ),
                    color = rttColor,
                    maxLines = 1,
                    softWrap = false,
                )
            }
        }
    }
}

@Composable
private fun CircularGlassButton(
    icon: ImageVector,
    contentDescription: String,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassCapsuleShape()
    MochiStaticGlassCapsule(
        fallbackColor = palette.glassElevated,
        border = palette.glassBorderStroke(),
        shadowElevation = palette.glassShadowElevation,
        modifier = Modifier.size(NeoMumbleTokens.MinTouchTarget),
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .fillMaxSize()
                .clip(shape)
                .clickable(onClick = onClick),
        ) {
            Icon(
                imageVector = icon,
                contentDescription = contentDescription,
                tint = palette.labelPrimary,
                modifier = Modifier.size(20.dp),
            )
        }
    }
}

@Composable
private fun FavouriteServerCard(
    bookmark: ServerBookmark,
    metrics: NeoMumbleMetrics,
    statusSnapshot: ServerStatusProbeSnapshot?,
    onClick: () -> Unit,
    onDelete: (() -> Unit)?,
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
            .glassSpecularRim(palette, shape)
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
                if (!metrics.isWideLayout && statusSnapshot != null) {
                    ServerStatusPills(
                        snapshot = statusSnapshot,
                        compact = true,
                        modifier = Modifier.padding(top = 2.dp),
                    )
                }
            }
            if (metrics.isWideLayout && statusSnapshot != null) {
                ServerStatusPills(snapshot = statusSnapshot)
            }
            if (onDelete != null) {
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
    val form = remember { ServerFormState() }

    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = palette.secondaryBackground,
        titleContentColor = palette.labelPrimary,
        title = { Text("Add Server") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                ServerFormFields(form = form, showLabel = true)
            }
        },
        confirmButton = {
            TextButton(
                onClick = { onSave(form.name, form.baseUrl, form.identity, form.displayName) },
                enabled = form.isValid,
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

/** Fields shared by the Add Server dialog and Quick Connect. */
private class ServerFormState {
    var name by mutableStateOf("")
    var baseUrl by mutableStateOf(ServerBookmark.LOCAL_DEV_DEFAULT.baseUrl)
    var identity by mutableStateOf(ServerBookmark.LOCAL_DEV_DEFAULT.identity)
    var displayName by mutableStateOf(ServerBookmark.LOCAL_DEV_DEFAULT.displayName)

    val isValid: Boolean
        get() = baseUrl.isNotBlank() && identity.isNotBlank()

    fun toUnsavedBookmark(): ServerBookmark = ServerBookmark(
        id = UUID.randomUUID().toString(),
        name = baseUrl.trim(),
        baseUrl = baseUrl.trim(),
        identity = identity.trim(),
        displayName = displayName.trim().ifEmpty { identity.trim() },
    )
}

@Composable
private fun ServerFormFields(form: ServerFormState, showLabel: Boolean) {
    if (showLabel) {
        ServerFormField("Label", form.name) { form.name = it }
    }
    ServerFormField("Control Plane URL", form.baseUrl) { form.baseUrl = it }
    ServerFormField("Identity", form.identity) { form.identity = it }
    ServerFormField("Display Name", form.displayName) { form.displayName = it }
}

@Composable
private fun ServerFormField(label: String, value: String, onValueChange: (String) -> Unit) {
    val palette = rememberNeoMumblePalette()
    OutlinedTextField(
        value = value,
        onValueChange = onValueChange,
        label = { Text(label) },
        singleLine = true,
        shape = glassRoundedShape(12.dp),
        colors = OutlinedTextFieldDefaults.colors(
            focusedBorderColor = palette.accentBlue,
            unfocusedBorderColor = palette.glassBorder,
            focusedTextColor = palette.labelPrimary,
            unfocusedTextColor = palette.labelPrimary,
            focusedLabelColor = palette.accentBlue,
            unfocusedLabelColor = palette.labelSecondary,
        ),
        modifier = Modifier.fillMaxWidth(),
    )
}
