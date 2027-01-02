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
import androidx.compose.material.icons.automirrored.filled.Logout
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Dns
import androidx.compose.material.icons.filled.Group
import androidx.compose.material.icons.filled.Key
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Settings
import androidx.compose.material.icons.filled.Star
import androidx.compose.material.icons.filled.Verified
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.Checkbox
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
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.foundation.text.KeyboardOptions
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.mumbo.core.network.AccountAuthValidation
import com.mumbo.core.network.BookmarkAuthMode
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.network.SavedIdentitySummary
import com.mumbo.core.network.ServerBookmark
import com.mumbo.core.network.UpdateChannel
import com.mumbo.core.network.preferredDisplayHandle
import com.mumbo.core.network.preferredDisplayLabel
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.feature.channels.ChannelSessionUiState
import com.mumbo.feature.channels.LocalInputMonitorState
import com.mumbo.feature.channels.ReadReceiptPolicy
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
    onDownlinkAudioModeChange: (DownlinkAudioMode) -> Unit = {},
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
    onExportDiagnostics: (() -> Unit)? = null,
    onShareDiagnostics: (() -> Unit)? = null,
    onRefreshServerStatuses: () -> Unit = {},
    onQuickConnectUrlChanged: (String) -> Unit = {},
    onServerHubForegroundChanged: (Boolean) -> Unit = {},
    onConnectServerWithAuth: ((bookmark: ServerBookmark, accountPassword: String?, rememberPassword: Boolean?) -> Unit)? = null,
    onAddServerFull: ((name: String, baseUrl: String, identity: String, displayName: String, authMode: BookmarkAuthMode, savedUsername: String?, rememberPassword: Boolean, accountPassword: String?) -> Unit)? = null,
    onSignOutServer: ((baseUrl: String) -> Unit)? = null,
    onSubmitAccountPasswordPrompt: ((password: String, rememberPassword: Boolean) -> Unit)? = null,
    onDismissAccountPasswordPrompt: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val isChinese = ReadReceiptPolicy.isChineseLocale()
    var showAddDialog by remember { mutableStateOf(false) }
    var showAudioSettings by remember { mutableStateOf(false) }
    var pendingSignOutUrl by remember { mutableStateOf<String?>(null) }
    val lifecycleOwner = LocalLifecycleOwner.current
    val latestForegroundChanged by rememberUpdatedState(onServerHubForegroundChanged)

    val dispatchConnectWithAuth: (ServerBookmark, String?, Boolean?) -> Unit = { bookmark, password, remember ->
        if (onConnectServerWithAuth != null) {
            onConnectServerWithAuth(bookmark, password, remember)
        } else {
            onConnectServer(bookmark)
        }
    }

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
                    primarySavedIdentity = state.primarySavedIdentity,
                    selectedSection = section,
                    isChinese = isChinese,
                    onSelectSection = { section = it },
                    onConnectServer = onConnectServer,
                    onOpenAudioSettings = { showAudioSettings = true },
                    onRequestSignOutServer = onSignOutServer?.let { { url -> pendingSignOutUrl = url } },
                    modifier = Modifier
                        .width(sidebarWidth)
                        .fillMaxHeight(),
                )
                VerticalDivider(color = palette.glassBorder)
                Column(modifier = Modifier.weight(1f).fillMaxHeight()) {
                    state.updateState.mandatoryNoticeVersion?.let { requiredVer ->
                        MandatoryUpdateBanner(
                            version = requiredVer,
                            minSupportedVersion = state.updateState.mandatoryMinSupportedVersion,
                            isVoiceActive = state.connectionState is VoiceConnectionState.Connected,
                            onViewUpdate = onOpenUpdateSheet,
                            isChinese = isChinese,
                        )
                    }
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
                                onConnectServerWithAuth = dispatchConnectWithAuth,
                                onRemoveServer = onRemoveServer,
                                onRequestSignOutServer = onSignOutServer?.let { { url -> pendingSignOutUrl = url } },
                                includeQuickConnect = false,
                                onQuickConnectUrlChanged = onQuickConnectUrlChanged,
                                isChinese = isChinese,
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
                                onConnectServerWithAuth = dispatchConnectWithAuth,
                                isChinese = isChinese,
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
                state.updateState.mandatoryNoticeVersion?.let { requiredVer ->
                    MandatoryUpdateBanner(
                        version = requiredVer,
                        minSupportedVersion = state.updateState.mandatoryMinSupportedVersion,
                        isVoiceActive = state.connectionState is VoiceConnectionState.Connected,
                        onViewUpdate = onOpenUpdateSheet,
                        isChinese = isChinese,
                    )
                }
                ServerCards(
                    state = state,
                    metrics = metrics,
                    emptyText = "No saved servers yet. Tap + to add a Mumbo control plane server.",
                    onConnectServer = onConnectServer,
                    onConnectServerWithAuth = dispatchConnectWithAuth,
                    onRemoveServer = onRemoveServer,
                    onRequestSignOutServer = onSignOutServer?.let { { url -> pendingSignOutUrl = url } },
                    includeQuickConnect = true,
                    onQuickConnectUrlChanged = onQuickConnectUrlChanged,
                    isChinese = isChinese,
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
            isChinese = isChinese,
            onDismiss = { showAddDialog = false },
            onSave = { name, url, identity, displayName, authMode, savedUsername, rememberPassword, accountPassword ->
                if (onAddServerFull != null) {
                    onAddServerFull(
                        name,
                        url,
                        identity,
                        displayName,
                        authMode,
                        savedUsername,
                        rememberPassword,
                        accountPassword,
                    )
                } else {
                    onAddServer(name, url, identity, displayName)
                }
                showAddDialog = false
            },
        )
    }

    state.pendingAccountPasswordPrompt?.let { promptBookmark ->
        AccountPasswordPromptDialog(
            bookmark = promptBookmark,
            errorMessage = state.accountPasswordPromptError,
            isChinese = isChinese,
            onSubmit = { password, remember ->
                onSubmitAccountPasswordPrompt?.invoke(password, remember)
                    ?: dispatchConnectWithAuth(promptBookmark, password, remember)
            },
            onDismiss = {
                onDismissAccountPasswordPrompt?.invoke()
            },
        )
    }

    pendingSignOutUrl?.let { targetUrl ->
        AlertDialog(
            onDismissRequest = { pendingSignOutUrl = null },
            containerColor = palette.secondaryBackground,
            title = {
                Text(
                    text = if (isChinese) "退出登录并清除凭据？" else "Log Out & Clear Credentials?",
                    color = palette.labelPrimary,
                )
            },
            text = {
                Text(
                    text = if (isChinese) {
                        "这将在服务器上吊销当前刷新令牌，并清除此服务器在 Keystore 中保存的所有凭据（包括已记住的密码）。"
                    } else {
                        "This revokes your active refresh token on the server and removes all stored Keystore credentials (including any remembered password) for this server."
                    },
                    color = palette.labelSecondary,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        pendingSignOutUrl = null
                        onSignOutServer?.invoke(targetUrl)
                    },
                ) {
                    Text(
                        text = if (isChinese) "退出登录并清除凭据" else "Sign Out & Clear Credentials",
                        color = palette.dangerRed,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { pendingSignOutUrl = null }) {
                    Text(
                        text = if (isChinese) "取消" else "Cancel",
                        color = palette.labelSecondary,
                    )
                }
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
            onExportDiagnostics = onExportDiagnostics?.let { exportAction ->
                {
                    showAudioSettings = false
                    exportAction()
                }
            },
            downlinkAudioStatus = state.downlinkAudioStatus,
            isConnectedToServer = false,
            serverSupportsAudioMix = false,
            isInVoiceChannel = false,
            isActiveChannelE2EE = false,
            onDownlinkAudioModeChange = onDownlinkAudioModeChange,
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
            onExportDiagnostics = onExportDiagnostics,
            onShareDiagnostics = onShareDiagnostics,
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
    primarySavedIdentity: SavedIdentitySummary?,
    selectedSection: WelcomeSection,
    isChinese: Boolean,
    onSelectSection: (WelcomeSection) -> Unit,
    onConnectServer: (ServerBookmark) -> Unit,
    onOpenAudioSettings: () -> Unit,
    onRequestSignOutServer: ((String) -> Unit)? = null,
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
            horizontalArrangement = Arrangement.spacedBy(6.dp),
            modifier = Modifier.fillMaxWidth().padding(start = 12.dp, end = 4.dp, top = 4.dp, bottom = 4.dp),
        ) {
            val saved = primarySavedIdentity
            if (saved != null && saved.isSignedInAccount) {
                Icon(
                    imageVector = Icons.Default.Verified,
                    contentDescription = null,
                    tint = palette.accentBlue,
                    modifier = Modifier.size(16.dp),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = saved.preferredDisplayLabel,
                        style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold),
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    val subtitle = saved.preferredHandle?.let { "@$it" }
                        ?: if (isChinese) "已登录" else "Registered"
                    Text(
                        text = subtitle,
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                if (onRequestSignOutServer != null) {
                    IconButton(onClick = { onRequestSignOutServer(saved.serverUrl) }) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.Logout,
                            contentDescription = if (isChinese) "退出登录并清除凭据" else "Sign Out & Clear Credentials",
                            tint = palette.dangerRed,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            } else if (saved != null && saved.isCredentialStoreLocked) {
                Icon(
                    imageVector = Icons.Default.Lock,
                    contentDescription = null,
                    tint = palette.warningOrange,
                    modifier = Modifier.size(16.dp),
                )
                Text(
                    text = if (isChinese) "会话已锁定" else "Session Locked",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.warningOrange,
                    modifier = Modifier.weight(1f),
                )
            } else if (saved != null && saved.hasRememberedPassword) {
                Icon(
                    imageVector = Icons.Default.Key,
                    contentDescription = null,
                    tint = palette.activeGreen,
                    modifier = Modifier.size(16.dp),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = preferredDisplayLabel(
                            displayName = null,
                            username = saved.rememberedPasswordUsername,
                            userId = null,
                            isGuest = false,
                        ),
                        style = MaterialTheme.typography.labelMedium.copy(fontWeight = FontWeight.SemiBold),
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = if (isChinese) "已记住密码" else "Saved in Keystore",
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
                if (onRequestSignOutServer != null) {
                    IconButton(onClick = { onRequestSignOutServer(saved.serverUrl) }) {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.Logout,
                            contentDescription = if (isChinese) "退出登录并清除凭据" else "Sign Out & Clear Credentials",
                            tint = palette.dangerRed,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            } else {
                Text(
                    text = if (isChinese) "未登录" else "Not signed in",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                    modifier = Modifier.weight(1f),
                )
            }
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
    onConnectServerWithAuth: (ServerBookmark, String?, Boolean?) -> Unit,
    onRemoveServer: (String) -> Unit,
    onRequestSignOutServer: ((String) -> Unit)?,
    includeQuickConnect: Boolean,
    onQuickConnectUrlChanged: (String) -> Unit,
    isChinese: Boolean,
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
            val savedIdentity = state.savedIdentityForUrl(bookmark.baseUrl)
            FavouriteServerCard(
                bookmark = bookmark,
                metrics = metrics,
                statusSnapshot = state.serverStatusForUrl(bookmark.baseUrl),
                savedIdentity = savedIdentity,
                isChinese = isChinese,
                onClick = { onConnectServer(bookmark) },
                onSignOut = if (onRequestSignOutServer != null &&
                    (savedIdentity?.isSignedInAccount == true || savedIdentity?.hasRememberedPassword == true)
                ) {
                    { onRequestSignOutServer(bookmark.baseUrl) }
                } else {
                    null
                },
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
                val savedIdentity = state.savedIdentityForUrl(recent.baseUrl)
                FavouriteServerCard(
                    bookmark = recent,
                    metrics = metrics,
                    statusSnapshot = state.serverStatusForUrl(recent.baseUrl),
                    savedIdentity = savedIdentity,
                    isChinese = isChinese,
                    onClick = { onConnectServer(recent) },
                    onSignOut = if (onRequestSignOutServer != null &&
                        (savedIdentity?.isSignedInAccount == true || savedIdentity?.hasRememberedPassword == true)
                    ) {
                        { onRequestSignOutServer(recent.baseUrl) }
                    } else {
                        null
                    },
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
                    onConnectServerWithAuth = onConnectServerWithAuth,
                    isChinese = isChinese,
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
    onConnectServerWithAuth: (ServerBookmark, String?, Boolean?) -> Unit,
    isChinese: Boolean,
    scrollable: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    val form = remember { ServerFormState() }
    val shape = glassRoundedShape(18.dp)
    LaunchedEffect(form.baseUrl) {
        onUrlChanged(form.baseUrl)
    }
    DisposableEffect(Unit) {
        onDispose {
            form.clearPassword(resetRemember = true)
        }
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
            ServerFormFields(
                form = form,
                showLabel = false,
                isChinese = isChinese,
            )
            Button(
                onClick = {
                    val bookmark = form.toUnsavedBookmark()
                    val isAccount = form.authMode == BookmarkAuthMode.ACCOUNT
                    // Quick Connect Guest mode (or empty-password Account submit without opting in)
                    // passes null so stored opted-in account passwords are never accidentally wiped.
                    val pw = if (isAccount) form.password.takeIf { it.isNotEmpty() } else null
                    val rememberOpt = if (isAccount && (pw != null || form.rememberPassword)) {
                        form.rememberPassword
                    } else {
                        null
                    }
                    form.clearPassword(resetRemember = false)
                    onConnectServerWithAuth(bookmark, pw, rememberOpt)
                },
                enabled = form.isValid && !isLoading,
                colors = ButtonDefaults.buttonColors(
                    containerColor = palette.accentBlue,
                    contentColor = Color.White,
                ),
                modifier = Modifier.align(Alignment.End),
            ) {
                Text(
                    text = if (form.authMode == BookmarkAuthMode.ACCOUNT) {
                        if (isChinese) "登录并连接" else "Sign In"
                    } else {
                        if (isChinese) "连接" else "Connect"
                    },
                )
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
    savedIdentity: SavedIdentitySummary?,
    isChinese: Boolean,
    onClick: () -> Unit,
    onSignOut: (() -> Unit)?,
    onDelete: (() -> Unit)?,
) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(metrics.favouriteRowCornerRadius)
    val identityIcon = when {
        savedIdentity?.isCredentialStoreLocked == true -> Icons.Default.Lock
        savedIdentity?.isSignedInAccount == true -> Icons.Default.Verified
        bookmark.authMode == BookmarkAuthMode.ACCOUNT && savedIdentity?.hasRememberedPasswordFor(bookmark.savedUsername) == true -> Icons.Default.Key
        else -> Icons.Default.Person
    }
    val identityTint = when {
        savedIdentity?.isCredentialStoreLocked == true -> palette.warningOrange
        savedIdentity?.isSignedInAccount == true -> palette.accentBlue
        bookmark.authMode == BookmarkAuthMode.ACCOUNT && savedIdentity?.hasRememberedPasswordFor(bookmark.savedUsername) == true -> palette.activeGreen
        else -> palette.labelTertiary
    }
    val identityLabel = when {
        savedIdentity?.isCredentialStoreLocked == true -> if (isChinese) "会话已锁定" else "Session Locked"
        savedIdentity?.isSignedInAccount == true -> {
            val handle = savedIdentity.preferredHandle?.let { " (@$it)" }.orEmpty()
            "${savedIdentity.preferredDisplayLabel}$handle"
        }
        bookmark.authMode == BookmarkAuthMode.ACCOUNT -> {
            val label = preferredDisplayLabel(
                displayName = bookmark.displayName,
                username = bookmark.savedUsername,
                userId = bookmark.identity,
                isGuest = false,
            )
            val savedSuffix = if (savedIdentity?.hasRememberedPasswordFor(bookmark.savedUsername) == true) {
                if (isChinese) " · 已记住密码" else " · Saved in Keystore"
            } else {
                ""
            }
            "$label$savedSuffix"
        }
        else -> {
            val label = preferredDisplayLabel(
                displayName = bookmark.displayName,
                username = null,
                userId = bookmark.identity,
                isGuest = true,
            )
            val handle = preferredDisplayHandle(username = null, userId = bookmark.identity)
            if (handle != null && handle != label) "$label ($handle)" else label
        }
    }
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
                        imageVector = identityIcon,
                        contentDescription = null,
                        tint = identityTint,
                        modifier = Modifier.size(13.dp),
                    )
                    Text(
                        text = identityLabel,
                        style = MaterialTheme.typography.labelSmall,
                        color = if (savedIdentity?.isCredentialStoreLocked == true) palette.warningOrange else palette.labelTertiary,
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
            if (onSignOut != null) {
                IconButton(
                    onClick = onSignOut,
                    modifier = Modifier.size(36.dp),
                ) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.Logout,
                        contentDescription = if (isChinese) "退出登录并清除凭据" else "Sign Out & Clear Credentials",
                        tint = palette.dangerRed,
                        modifier = Modifier.size(18.dp),
                    )
                }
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
    isChinese: Boolean,
    onDismiss: () -> Unit,
    onSave: (
        name: String,
        baseUrl: String,
        identity: String,
        displayName: String,
        authMode: BookmarkAuthMode,
        savedUsername: String?,
        rememberPassword: Boolean,
        accountPassword: String?,
    ) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val form = remember { ServerFormState() }
    DisposableEffect(Unit) {
        onDispose {
            form.clearPassword(resetRemember = true)
        }
    }

    AlertDialog(
        onDismissRequest = {
            form.clearPassword(resetRemember = true)
            onDismiss()
        },
        containerColor = palette.secondaryBackground,
        titleContentColor = palette.labelPrimary,
        title = { Text(if (isChinese) "添加服务器" else "Add Server") },
        text = {
            Column(
                verticalArrangement = Arrangement.spacedBy(10.dp),
                modifier = Modifier.verticalScroll(rememberScrollState()),
            ) {
                ServerFormFields(
                    form = form,
                    showLabel = true,
                    isChinese = isChinese,
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val isAccount = form.authMode == BookmarkAuthMode.ACCOUNT
                    val normalizedUser = if (isAccount) {
                        AccountAuthValidation.normalizedUsername(form.username).takeIf { it.isNotEmpty() }
                    } else {
                        null
                    }
                    val rememberOpt = isAccount && form.rememberPassword
                    val pw = if (rememberOpt) form.password.takeIf { it.isNotEmpty() } else null
                    form.clearPassword(resetRemember = true)
                    onSave(
                        form.name,
                        form.baseUrl,
                        if (isAccount) normalizedUser.orEmpty() else form.identity,
                        form.displayName,
                        form.authMode,
                        normalizedUser,
                        rememberOpt,
                        pw,
                    )
                },
                enabled = form.isValidForSave,
            ) {
                Text(if (isChinese) "保存" else "Save", color = palette.accentBlue, fontWeight = FontWeight.SemiBold)
            }
        },
        dismissButton = {
            TextButton(
                onClick = {
                    form.clearPassword(resetRemember = true)
                    onDismiss()
                },
            ) {
                Text(if (isChinese) "取消" else "Cancel", color = palette.labelSecondary)
            }
        },
    )
}

@Composable
private fun AccountPasswordPromptDialog(
    bookmark: ServerBookmark,
    errorMessage: String?,
    isChinese: Boolean,
    onSubmit: (password: String, rememberPassword: Boolean) -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    var password by remember { mutableStateOf("") }
    var rememberPassword by remember { mutableStateOf(false) }

    DisposableEffect(Unit) {
        onDispose {
            password = ""
            rememberPassword = false
        }
    }

    val label = preferredDisplayLabel(
        displayName = bookmark.displayName,
        username = bookmark.savedUsername,
        userId = bookmark.identity,
        isGuest = false,
    )

    AlertDialog(
        onDismissRequest = {
            password = ""
            rememberPassword = false
            onDismiss()
        },
        containerColor = palette.secondaryBackground,
        titleContentColor = palette.labelPrimary,
        title = { Text(if (isChinese) "登录 $label" else "Sign In as $label") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(
                    text = if (isChinese) {
                        "请输入密码以登录此账号。"
                    } else {
                        "Enter your password to sign in to this account."
                    },
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                )
                OutlinedTextField(
                    value = password,
                    onValueChange = { password = it },
                    label = { Text(if (isChinese) "密码" else "Password") },
                    singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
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
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    modifier = Modifier
                        .fillMaxWidth()
                        .clickable { rememberPassword = !rememberPassword },
                ) {
                    Checkbox(
                        checked = rememberPassword,
                        onCheckedChange = { rememberPassword = it },
                    )
                    Text(
                        text = if (isChinese) "记住账号与密码" else "Remember account & password",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelPrimary,
                    )
                }
                if (!errorMessage.isNullOrBlank()) {
                    Text(
                        text = errorMessage,
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.dangerRed,
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val captured = password
                    val rem = rememberPassword
                    password = ""
                    rememberPassword = false
                    onSubmit(captured, rem)
                },
                enabled = password.isNotEmpty(),
            ) {
                Text(if (isChinese) "登录" else "Sign In", color = palette.accentBlue, fontWeight = FontWeight.SemiBold)
            }
        },
        dismissButton = {
            TextButton(
                onClick = {
                    password = ""
                    rememberPassword = false
                    onDismiss()
                },
            ) {
                Text(if (isChinese) "取消" else "Cancel", color = palette.labelSecondary)
            }
        },
    )
}

/** Fields shared by the Add Server dialog and Quick Connect. */
private class ServerFormState {
    var name by mutableStateOf("")
    var baseUrl by mutableStateOf(ServerBookmark.LOCAL_DEV_DEFAULT.baseUrl)
    var authMode by mutableStateOf(BookmarkAuthMode.GUEST)
    var identity by mutableStateOf(ServerBookmark.LOCAL_DEV_DEFAULT.identity)
    var displayName by mutableStateOf(ServerBookmark.LOCAL_DEV_DEFAULT.displayName)
    var username by mutableStateOf("")
    var password by mutableStateOf("")
    var rememberPassword by mutableStateOf(false)

    val isValid: Boolean
        get() = when (authMode) {
            BookmarkAuthMode.GUEST -> baseUrl.isNotBlank() && identity.isNotBlank()
            BookmarkAuthMode.ACCOUNT ->
                baseUrl.isNotBlank() && AccountAuthValidation.normalizedUsername(username).isNotEmpty()
        }

    val isValidForSave: Boolean
        get() = when (authMode) {
            BookmarkAuthMode.GUEST -> baseUrl.isNotBlank() && identity.isNotBlank()
            BookmarkAuthMode.ACCOUNT ->
                baseUrl.isNotBlank() &&
                    AccountAuthValidation.normalizedUsername(username).isNotEmpty() &&
                    (!rememberPassword || password.isNotEmpty())
        }

    fun clearPassword(resetRemember: Boolean = false) {
        password = ""
        if (resetRemember) {
            rememberPassword = false
        }
    }

    fun toUnsavedBookmark(): ServerBookmark = if (authMode == BookmarkAuthMode.ACCOUNT) {
        val cleanUser = AccountAuthValidation.normalizedUsername(username)
        val cleanDisplay = displayName.trim()
            .takeIf { it.isNotEmpty() && !it.startsWith("usr_") }
            ?: cleanUser
        ServerBookmark(
            id = UUID.randomUUID().toString(),
            name = name.trim().ifEmpty { baseUrl.trim() },
            baseUrl = baseUrl.trim(),
            identity = cleanUser,
            displayName = cleanDisplay,
            authMode = BookmarkAuthMode.ACCOUNT,
            savedUsername = cleanUser,
            rememberPassword = rememberPassword,
        )
    } else {
        ServerBookmark(
            id = UUID.randomUUID().toString(),
            name = name.trim().ifEmpty { baseUrl.trim() },
            baseUrl = baseUrl.trim(),
            identity = identity.trim(),
            displayName = displayName.trim().ifEmpty { identity.trim() },
            authMode = BookmarkAuthMode.GUEST,
            savedUsername = null,
            rememberPassword = false,
        )
    }
}

@Composable
private fun ServerFormFields(
    form: ServerFormState,
    showLabel: Boolean,
    isChinese: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    if (showLabel) {
        ServerFormField(if (isChinese) "名称" else "Label", form.name) { form.name = it }
    }
    ServerFormField(if (isChinese) "控制面地址" else "Control Plane URL", form.baseUrl) { form.baseUrl = it }

    // Segmented Guest / Account selector matching Apple's WelcomeQuickConnectCard.
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(glassCapsuleShape())
            .background(palette.systemGray5)
            .padding(3.dp)
            .semantics {
                contentDescription = if (isChinese) "连接模式" else "Connection Mode"
            },
        horizontalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        BookmarkAuthMode.entries.forEach { mode ->
            val isSelected = form.authMode == mode
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .weight(1f)
                    .clip(glassCapsuleShape())
                    .background(if (isSelected) palette.glassElevated else Color.Transparent)
                    .clickable {
                        if (mode != form.authMode) {
                            form.authMode = mode
                            form.clearPassword(resetRemember = true)
                        }
                    }
                    .semantics {
                        role = Role.Tab
                        selected = isSelected
                    }
                    .padding(vertical = 8.dp, horizontal = 4.dp),
            ) {
                Text(
                    text = when (mode) {
                        BookmarkAuthMode.GUEST -> if (isChinese) "访客" else "Guest"
                        BookmarkAuthMode.ACCOUNT -> if (isChinese) "账号" else "Account"
                    },
                    style = MaterialTheme.typography.labelSmall.copy(
                        fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                    ),
                    color = if (isSelected) palette.labelPrimary else palette.labelSecondary,
                    maxLines = 1,
                )
            }
        }
    }

    if (form.authMode == BookmarkAuthMode.ACCOUNT) {
        ServerFormField(if (isChinese) "用户名" else "Username", form.username) { form.username = it }
        OutlinedTextField(
            value = form.password,
            onValueChange = { form.password = it },
            label = { Text(if (isChinese) "密码" else "Password") },
            singleLine = true,
            visualTransformation = PasswordVisualTransformation(),
            keyboardOptions = KeyboardOptions(keyboardType = KeyboardType.Password),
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
        ServerFormField(
            if (isChinese) "显示名称（可选）" else "Display Name (Optional)",
            form.displayName,
        ) { form.displayName = it }
        Row(
            verticalAlignment = Alignment.CenterVertically,
            modifier = Modifier
                .fillMaxWidth()
                .clickable { form.rememberPassword = !form.rememberPassword },
        ) {
            Checkbox(
                checked = form.rememberPassword,
                onCheckedChange = { form.rememberPassword = it },
            )
            Text(
                text = if (isChinese) "记住账号与密码" else "Remember account & password",
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelPrimary,
            )
        }
        Text(
            text = if (isChinese) {
                "启用后密码仅保存在本机 Android Keystore 中，绝不会写入书签或导出文件。"
            } else {
                "Passwords are stored only in Android Keystore (This Device Only) when enabled and are never included in bookmarks or exports."
            },
            style = MaterialTheme.typography.labelSmall,
            color = palette.labelTertiary,
        )
    } else {
        ServerFormField(if (isChinese) "标识" else "Identity", form.identity) { form.identity = it }
        ServerFormField(if (isChinese) "显示名称" else "Display Name", form.displayName) { form.displayName = it }
    }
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
