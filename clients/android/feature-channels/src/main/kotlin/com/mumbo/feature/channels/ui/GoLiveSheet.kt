package com.mumbo.feature.channels.ui

import android.content.ClipData
import android.content.ClipDescription
import android.content.ClipboardManager
import android.content.Context
import android.os.Build
import android.os.PersistableBundle
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Schedule
import androidx.compose.material.icons.filled.ScreenShare
import androidx.compose.material.icons.filled.Security
import androidx.compose.material.icons.filled.Sensors
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material.icons.filled.StopScreenShare
import androidx.compose.material.icons.filled.Visibility
import androidx.compose.material.icons.filled.VisibilityOff
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.mumbo.core.network.CreateWhipIngressRequest
import com.mumbo.core.network.LiveStreamPreset
import com.mumbo.core.voice.ScreenSharePreset
import com.mumbo.feature.channels.ChannelLiveConfig
import com.mumbo.feature.channels.EphemeralWhipSession
import com.mumbo.feature.channels.GoLiveTab

/**
 * ModalBottomSheet replicating Apple's `GoLiveSheetView.swift`
 * (`docs/ui-reference/live-stage-whip/screenshots/go-live-*.png`).
 *
 * Security invariants:
 * - `stream_key` is masked by default, revealed only on explicit tap, never logged/toasted/persisted.
 * - Clipboard copy flags `ClipDescription.EXTRA_IS_SENSITIVE = true` on Android 13+ (API 33+).
 * - Channel password is held strictly in local composable memory and cleared on dismiss/submit.
 * - WHIP tab is disabled on E2EE channels (`409 e2ee_ingress_forbidden`).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun GoLiveSheet(
    channelName: String,
    activeTab: GoLiveTab,
    isScreenSharing: Boolean,
    isE2EEEnabled: Boolean,
    liveConfig: ChannelLiveConfig?,
    activeLiveCount: Int,
    maxConcurrentStreams: Int,
    screenSharePreset: ScreenSharePreset,
    ephemeralWhipSession: EphemeralWhipSession?,
    isCreatingWhip: Boolean,
    isStoppingWhip: Boolean,
    goLiveError: String?,
    onTabChange: (GoLiveTab) -> Unit,
    onScreenSharePresetChange: (ScreenSharePreset) -> Unit,
    onStartScreenShare: () -> Unit,
    onStopScreenShare: () -> Unit,
    onCreateWhip: (title: String?, preset: LiveStreamPreset, password: String?) -> Unit,
    onResetWhip: (title: String?, preset: LiveStreamPreset, password: String?) -> Unit,
    onStopWhip: () -> Unit,
    onWhipStreamKeyCopied: () -> Unit,
    onDismiss: () -> Unit,
    splitNodeBadgeLabel: String? = null,
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val context = LocalContext.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded

    var whipTitle by remember { mutableStateOf("") }
    var whipPreset by remember { mutableStateOf(LiveStreamPreset.BYPASS) }
    var channelPassword by remember { mutableStateOf("") }
    var isStreamKeyRevealed by remember { mutableStateOf(false) }
    var copiedUrl by remember { mutableStateOf(false) }
    var copiedKey by remember { mutableStateOf(false) }
    var showUncopiedKeyWarning by remember { mutableStateOf(false) }

    // Ensure local sensitive inputs are cleared whenever the sheet leaves composition.
    DisposableEffect(Unit) {
        onDispose {
            channelPassword = ""
            isStreamKeyRevealed = false
        }
    }

    val requestClose = {
        if (ephemeralWhipSession?.hasLiveSecret == true && !ephemeralWhipSession.hasCopiedStreamKey) {
            showUncopiedKeyWarning = true
        } else {
            channelPassword = ""
            isStreamKeyRevealed = false
            onDismiss()
        }
    }

    ModalBottomSheet(
        onDismissRequest = requestClose,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(
            palette = palette,
            isExpanded = isExpanded,
            reducedTransparency = reducedTransparency,
        ),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .padding(horizontal = 20.dp)
                .padding(bottom = 24.dp),
            verticalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            // Header
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                Icon(
                    imageVector = Icons.Default.Sensors,
                    contentDescription = null,
                    tint = NeoMumbleTokens.LiveRed,
                    modifier = Modifier.size(24.dp),
                )
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = "Go Live",
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.Bold,
                        color = palette.labelPrimary,
                    )
                    Text(
                        text = "Broadcasting to #$channelName",
                        style = MaterialTheme.typography.labelSmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    if (!splitNodeBadgeLabel.isNullOrBlank()) {
                        Spacer(modifier = Modifier.height(4.dp))
                        SplitNodeRoutingBadge(label = splitNodeBadgeLabel)
                    }
                }
                if (activeLiveCount > 0 || ephemeralWhipSession != null) {
                    val shownCount = maxOf(activeLiveCount, if (ephemeralWhipSession != null) 1 else 0)
                    Surface(
                        shape = CircleShape,
                        color = palette.countBadgeBackground,
                    ) {
                        Text(
                            text = "$shownCount/$maxConcurrentStreams active",
                            fontSize = 11.sp,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelSecondary,
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                        )
                    }
                }
            }

            // Segmented tab control (`Screen Share` / `WHIP Stream`)
            GoLiveSegmentedTabs(
                activeTab = activeTab,
                onSelectTab = onTabChange,
            )

            // Tab body
            when (activeTab) {
                GoLiveTab.SCREEN_SHARE -> {
                    ScreenShareTabContent(
                        isScreenSharing = isScreenSharing,
                        selectedPreset = screenSharePreset,
                        onPresetChange = onScreenSharePresetChange,
                        onStartScreenShare = {
                            onDismiss()
                            onStartScreenShare()
                        },
                        onStopScreenShare = onStopScreenShare,
                    )
                }

                GoLiveTab.WHIP -> {
                    WhipTabContent(
                        isE2EEEnabled = isE2EEEnabled,
                        whipAvailable = liveConfig?.whipAvailable ?: true,
                        hasCapacity = (liveConfig?.hasCapacity ?: (activeLiveCount < maxConcurrentStreams)),
                        whipTitle = whipTitle,
                        onWhipTitleChange = { candidate ->
                            if (candidate.codePointCount(0, candidate.length) <= CreateWhipIngressRequest.MAX_TITLE_CODE_POINTS) {
                                whipTitle = candidate
                            }
                        },
                        whipPreset = whipPreset,
                        onWhipPresetChange = { whipPreset = it },
                        channelPassword = channelPassword,
                        onChannelPasswordChange = { channelPassword = it },
                        ephemeralWhipSession = ephemeralWhipSession,
                        isCreatingWhip = isCreatingWhip,
                        isStoppingWhip = isStoppingWhip,
                        isStreamKeyRevealed = isStreamKeyRevealed,
                        copiedUrl = copiedUrl,
                        copiedKey = copiedKey,
                        onToggleRevealKey = { isStreamKeyRevealed = !isStreamKeyRevealed },
                        onCopyUrl = { url ->
                            copyToClipboard(context, label = "WHIP Server URL", value = url, sensitive = false)
                            copiedUrl = true
                        },
                        onCopyStreamKey = { key ->
                            copyToClipboard(context, label = "WHIP Stream Key", value = key, sensitive = true)
                            copiedKey = true
                            onWhipStreamKeyCopied()
                        },
                        onCreateWhip = {
                            val pwd = channelPassword.takeIf { it.isNotEmpty() }
                            channelPassword = ""
                            copiedUrl = false
                            copiedKey = false
                            isStreamKeyRevealed = false
                            onCreateWhip(whipTitle.trim().ifEmpty { null }, whipPreset, pwd)
                        },
                        onResetWhip = {
                            val pwd = channelPassword.takeIf { it.isNotEmpty() }
                            channelPassword = ""
                            copiedUrl = false
                            copiedKey = false
                            isStreamKeyRevealed = false
                            onResetWhip(whipTitle.trim().ifEmpty { null }, whipPreset, pwd)
                        },
                        onStopWhip = {
                            isStreamKeyRevealed = false
                            copiedUrl = false
                            copiedKey = false
                            onStopWhip()
                        },
                        onSwitchToScreenShare = { onTabChange(GoLiveTab.SCREEN_SHARE) },
                    )
                }
            }

            // Inline error banner (e.g., 409 e2ee_ingress_forbidden, 409 live_stream_limit_reached)
            if (!goLiveError.isNullOrBlank()) {
                Surface(
                    shape = glassRoundedShape(12.dp),
                    color = palette.redGlassCapsule,
                    border = palette.glassBorderStroke(palette.dangerRed.copy(alpha = 0.45f)),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Row(
                        modifier = Modifier.padding(12.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.ErrorOutline,
                            contentDescription = null,
                            tint = palette.dangerRed,
                            modifier = Modifier.size(18.dp),
                        )
                        Text(
                            text = goLiveError,
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.labelPrimary,
                            modifier = Modifier.weight(1f),
                        )
                    }
                }
            }

            HorizontalDivider(color = palette.glassBorder)

            // Footer
            Row(
                modifier = Modifier.fillMaxWidth(),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    text = "Stream keys are never saved to disk or logs.",
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelTertiary,
                    modifier = Modifier.weight(1f),
                )
                Spacer(modifier = Modifier.width(8.dp))
                OutlinedButton(
                    onClick = requestClose,
                    shape = RoundedCornerShape(10.dp),
                ) {
                    Text("Done", color = palette.labelPrimary, fontWeight = FontWeight.SemiBold)
                }
            }
        }
    }

    if (showUncopiedKeyWarning) {
        AlertDialog(
            onDismissRequest = { showUncopiedKeyWarning = false },
            containerColor = palette.secondaryBackground,
            title = { Text("Discard uncopied stream key?", color = palette.labelPrimary) },
            text = {
                Text(
                    text = "Closing this sheet immediately wipes your one-time WHIP stream key from memory. You will need to reset or create a new endpoint to see a key again.",
                    color = palette.labelSecondary,
                    style = MaterialTheme.typography.bodyMedium,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        showUncopiedKeyWarning = false
                        channelPassword = ""
                        isStreamKeyRevealed = false
                        onDismiss()
                    },
                ) {
                    Text("Close & Wipe", color = palette.dangerRed, fontWeight = FontWeight.SemiBold)
                }
            },
            dismissButton = {
                TextButton(onClick = { showUncopiedKeyWarning = false }) {
                    Text("Keep Open", color = palette.accentBlue)
                }
            },
        )
    }
}

@Composable
private fun GoLiveSegmentedTabs(
    activeTab: GoLiveTab,
    onSelectTab: (GoLiveTab) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    Surface(
        shape = RoundedCornerShape(10.dp),
        color = palette.systemGray5,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier.padding(3.dp),
            horizontalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            SegmentedTabPill(
                label = "Screen Share",
                selected = activeTab == GoLiveTab.SCREEN_SHARE,
                onClick = { onSelectTab(GoLiveTab.SCREEN_SHARE) },
                modifier = Modifier.weight(1f),
            )
            SegmentedTabPill(
                label = "WHIP Stream",
                selected = activeTab == GoLiveTab.WHIP,
                onClick = { onSelectTab(GoLiveTab.WHIP) },
                modifier = Modifier.weight(1f),
            )
        }
    }
}

@Composable
private fun SegmentedTabPill(
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    Surface(
        shape = RoundedCornerShape(8.dp),
        color = if (selected) palette.glassElevated else Color.Transparent,
        border = if (selected) palette.glassBorderStroke() else null,
        modifier = modifier.clickable(onClick = onClick),
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier.padding(vertical = 8.dp),
        ) {
            Text(
                text = label,
                style = MaterialTheme.typography.labelLarge,
                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                color = if (selected) palette.labelPrimary else palette.labelSecondary,
                maxLines = 1,
            )
        }
    }
}

@Composable
private fun ScreenShareTabContent(
    isScreenSharing: Boolean,
    selectedPreset: ScreenSharePreset,
    onPresetChange: (ScreenSharePreset) -> Unit,
    onStartScreenShare: () -> Unit,
    onStopScreenShare: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()

    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        // E2EE compatibility badge
        Surface(
            shape = RoundedCornerShape(10.dp),
            color = palette.activeGreen.copy(alpha = if (palette.isDark) 0.16f else 0.12f),
            border = palette.glassBorderStroke(palette.activeGreen.copy(alpha = 0.35f)),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 9.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Icon(
                    imageVector = Icons.Default.Security,
                    contentDescription = null,
                    tint = palette.activeGreen,
                    modifier = Modifier.size(16.dp),
                )
                Text(
                    text = "End-to-End Encryption (SFrame) Compatible",
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.activeGreen,
                )
            }
        }

        Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
            Text(
                text = "Quality Preset",
                style = MaterialTheme.typography.labelLarge,
                fontWeight = FontWeight.SemiBold,
                color = palette.labelPrimary,
            )
            Surface(
                shape = RoundedCornerShape(10.dp),
                color = palette.systemGray5,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Row(
                    modifier = Modifier.padding(3.dp),
                    horizontalArrangement = Arrangement.spacedBy(3.dp),
                ) {
                    ScreenSharePreset.entries.forEach { preset ->
                        SegmentedTabPill(
                            label = preset.displayName,
                            selected = selectedPreset == preset,
                            onClick = { onPresetChange(preset) },
                            modifier = Modifier.weight(1f),
                        )
                    }
                }
            }
            Text(
                text = selectedPreset.detailText,
                style = MaterialTheme.typography.labelSmall,
                color = palette.labelSecondary,
            )
        }

        // Android 14+ MediaProjection note (OS-level chrome boundary).
        Surface(
            shape = RoundedCornerShape(12.dp),
            color = palette.glassSurface,
            border = palette.glassBorderStroke(),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier.padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Text(
                    text = "Android Screen Capture",
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Text(
                    text = "Your system prompt lets you share a single app window or the entire display while keeping Mumbo voice active in the foreground notification.",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                )
            }
        }

        Button(
            onClick = if (isScreenSharing) onStopScreenShare else onStartScreenShare,
            colors = ButtonDefaults.buttonColors(
                containerColor = if (isScreenSharing) NeoMumbleTokens.LiveRed else palette.accentBlue,
                contentColor = Color.White,
            ),
            shape = RoundedCornerShape(12.dp),
            modifier = Modifier
                .fillMaxWidth()
                .height(44.dp),
        ) {
            Icon(
                imageVector = if (isScreenSharing) Icons.Default.StopScreenShare else Icons.Default.ScreenShare,
                contentDescription = null,
                modifier = Modifier.size(18.dp),
            )
            Spacer(modifier = Modifier.width(8.dp))
            Text(
                text = if (isScreenSharing) "Stop Sharing" else "Start Sharing",
                fontWeight = FontWeight.SemiBold,
            )
        }
    }
}

@Composable
private fun WhipTabContent(
    isE2EEEnabled: Boolean,
    whipAvailable: Boolean,
    hasCapacity: Boolean,
    whipTitle: String,
    onWhipTitleChange: (String) -> Unit,
    whipPreset: LiveStreamPreset,
    onWhipPresetChange: (LiveStreamPreset) -> Unit,
    channelPassword: String,
    onChannelPasswordChange: (String) -> Unit,
    ephemeralWhipSession: EphemeralWhipSession?,
    isCreatingWhip: Boolean,
    isStoppingWhip: Boolean,
    isStreamKeyRevealed: Boolean,
    copiedUrl: Boolean,
    copiedKey: Boolean,
    onToggleRevealKey: () -> Unit,
    onCopyUrl: (String) -> Unit,
    onCopyStreamKey: (String) -> Unit,
    onCreateWhip: () -> Unit,
    onResetWhip: () -> Unit,
    onStopWhip: () -> Unit,
    onSwitchToScreenShare: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()

    Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
        if (isE2EEEnabled) {
            // Fail-closed E2EE warning banner replicating `go-live-whip-e2ee-disabled-*.png`
            Surface(
                shape = RoundedCornerShape(12.dp),
                color = palette.orangeBadgeBackground,
                border = palette.glassBorderStroke(palette.warningOrange.copy(alpha = 0.55f)),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(
                    modifier = Modifier.padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Lock,
                            contentDescription = null,
                            tint = palette.warningOrange,
                            modifier = Modifier.size(18.dp),
                        )
                        Text(
                            text = "Disabled in E2EE Channel",
                            style = MaterialTheme.typography.titleSmall,
                            fontWeight = FontWeight.Bold,
                            color = palette.labelPrimary,
                        )
                    }
                    Text(
                        text = "WHIP ingest is unavailable in end-to-end encrypted channels. Use Screen Share instead.",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                    )
                    OutlinedButton(
                        onClick = onSwitchToScreenShare,
                        shape = RoundedCornerShape(8.dp),
                    ) {
                        Text(
                            text = "Switch to Screen Share",
                            color = palette.labelPrimary,
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                }
            }
        } else if (ephemeralWhipSession != null && ephemeralWhipSession.hasLiveSecret) {
            // Ready endpoint view replicating `go-live-whip-masked-*.png`
            Surface(
                shape = RoundedCornerShape(12.dp),
                color = palette.glassSurface,
                border = palette.glassBorderStroke(),
                modifier = Modifier.fillMaxWidth(),
            ) {
                Column(
                    modifier = Modifier.padding(14.dp),
                    verticalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.SpaceBetween,
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Default.CheckCircle,
                                contentDescription = null,
                                tint = palette.activeGreen,
                                modifier = Modifier.size(16.dp),
                            )
                            Text(
                                text = "WHIP ENDPOINT READY",
                                style = MaterialTheme.typography.labelMedium,
                                fontWeight = FontWeight.Bold,
                                color = palette.activeGreen,
                            )
                        }
                        Surface(
                            shape = CircleShape,
                            color = palette.accentBlue.copy(alpha = 0.18f),
                        ) {
                            Text(
                                text = ephemeralWhipSession.preset.shortLabel,
                                fontSize = 11.sp,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.accentBlue,
                                modifier = Modifier.padding(horizontal = 8.dp, vertical = 3.dp),
                            )
                        }
                    }

                    // WHIP Server URL
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Text(
                            text = "WHIP Server URL",
                            style = MaterialTheme.typography.labelSmall,
                            color = palette.labelSecondary,
                        )
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Box(
                                modifier = Modifier
                                    .weight(1f)
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(palette.systemGray5)
                                    .padding(horizontal = 10.dp, vertical = 9.dp),
                            ) {
                                Text(
                                    text = ephemeralWhipSession.whipUrl,
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = 12.sp,
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            OutlinedButton(
                                onClick = { onCopyUrl(ephemeralWhipSession.whipUrl) },
                                shape = RoundedCornerShape(8.dp),
                            ) {
                                Text(
                                    text = if (copiedUrl) "Copied" else "Copy",
                                    color = palette.labelPrimary,
                                    fontSize = 12.sp,
                                )
                            }
                        }
                    }

                    // One-Time Stream Key (masked by default)
                    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Text(
                                text = "One-Time Stream Key",
                                style = MaterialTheme.typography.labelSmall,
                                color = palette.labelSecondary,
                            )
                            Text(
                                text = "Cleared on close",
                                style = MaterialTheme.typography.labelSmall,
                                fontWeight = FontWeight.SemiBold,
                                color = palette.warningOrange,
                            )
                        }
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            val keyDisplay = if (isStreamKeyRevealed) {
                                ephemeralWhipSession.streamKey
                            } else {
                                "•".repeat(20)
                            }
                            Box(
                                modifier = Modifier
                                    .weight(1f)
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(palette.systemGray5)
                                    .padding(horizontal = 10.dp, vertical = 9.dp),
                            ) {
                                Text(
                                    text = keyDisplay,
                                    fontFamily = FontFamily.Monospace,
                                    fontSize = 12.sp,
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            IconButton(
                                onClick = onToggleRevealKey,
                                modifier = Modifier
                                    .size(36.dp)
                                    .clip(RoundedCornerShape(8.dp))
                                    .background(palette.systemGray5),
                            ) {
                                Icon(
                                    imageVector = if (isStreamKeyRevealed) {
                                        Icons.Default.VisibilityOff
                                    } else {
                                        Icons.Default.Visibility
                                    },
                                    contentDescription = if (isStreamKeyRevealed) {
                                        "Hide stream key"
                                    } else {
                                        "Reveal stream key"
                                    },
                                    tint = palette.labelPrimary,
                                    modifier = Modifier.size(18.dp),
                                )
                            }
                            OutlinedButton(
                                onClick = { onCopyStreamKey(ephemeralWhipSession.streamKey) },
                                shape = RoundedCornerShape(8.dp),
                                modifier = Modifier.semantics {
                                    contentDescription = "Copy stream key"
                                },
                            ) {
                                Icon(
                                    imageVector = Icons.Default.ContentCopy,
                                    contentDescription = null,
                                    tint = palette.labelPrimary,
                                    modifier = Modifier.size(14.dp),
                                )
                                Spacer(modifier = Modifier.width(4.dp))
                                Text(
                                    text = if (copiedKey) "Copied" else "Copy",
                                    color = palette.labelPrimary,
                                    fontSize = 12.sp,
                                )
                            }
                        }
                    }

                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Schedule,
                            contentDescription = null,
                            tint = palette.labelTertiary,
                            modifier = Modifier.size(14.dp),
                        )
                        Text(
                            text = "Auto-expires if idle after 15m.",
                            style = MaterialTheme.typography.labelSmall,
                            color = palette.labelSecondary,
                        )
                    }

                    Row(
                        modifier = Modifier.fillMaxWidth(),
                        horizontalArrangement = Arrangement.spacedBy(10.dp),
                    ) {
                        OutlinedButton(
                            onClick = onResetWhip,
                            enabled = !isCreatingWhip && !isStoppingWhip,
                            shape = RoundedCornerShape(10.dp),
                            modifier = Modifier.weight(1f),
                        ) {
                            Icon(
                                imageVector = Icons.Default.Refresh,
                                contentDescription = null,
                                tint = palette.labelPrimary,
                                modifier = Modifier.size(16.dp),
                            )
                            Spacer(modifier = Modifier.width(6.dp))
                            Text("Reset Key", color = palette.labelPrimary)
                        }
                        Button(
                            onClick = onStopWhip,
                            enabled = !isStoppingWhip,
                            colors = ButtonDefaults.buttonColors(
                                containerColor = NeoMumbleTokens.LiveRed,
                                contentColor = Color.White,
                            ),
                            shape = RoundedCornerShape(10.dp),
                            modifier = Modifier.weight(1f),
                        ) {
                            if (isStoppingWhip) {
                                CircularProgressIndicator(
                                    color = Color.White,
                                    strokeWidth = 2.dp,
                                    modifier = Modifier.size(16.dp),
                                )
                            } else {
                                Icon(
                                    imageVector = Icons.Default.Stop,
                                    contentDescription = null,
                                    modifier = Modifier.size(16.dp),
                                )
                            }
                            Spacer(modifier = Modifier.width(6.dp))
                            Text("Stop Stream", fontWeight = FontWeight.SemiBold)
                        }
                    }
                }
            }
        } else {
            // Creation form
            val fieldColors = OutlinedTextFieldDefaults.colors(
                focusedBorderColor = palette.accentBlue,
                unfocusedBorderColor = palette.glassBorder,
                focusedTextColor = palette.labelPrimary,
                unfocusedTextColor = palette.labelPrimary,
                focusedLabelColor = palette.accentBlue,
                unfocusedLabelColor = palette.labelSecondary,
            )

            if (!whipAvailable) {
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = palette.orangeBadgeBackground,
                    border = palette.glassBorderStroke(palette.warningOrange.copy(alpha = 0.45f)),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(
                        text = "WHIP streaming is currently unavailable on this server.",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelPrimary,
                        modifier = Modifier.padding(12.dp),
                    )
                }
            }

            OutlinedTextField(
                value = whipTitle,
                onValueChange = onWhipTitleChange,
                label = { Text("Stream Title (optional)") },
                placeholder = { Text("e.g. Studio Session (OBS)") },
                singleLine = true,
                supportingText = {
                    Text(
                        text = "${whipTitle.codePointCount(0, whipTitle.length)}/${CreateWhipIngressRequest.MAX_TITLE_CODE_POINTS}",
                        color = palette.labelTertiary,
                    )
                },
                shape = RoundedCornerShape(12.dp),
                colors = fieldColors,
                modifier = Modifier.fillMaxWidth(),
            )

            Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
                Text(
                    text = "Transcoding Preset",
                    style = MaterialTheme.typography.labelLarge,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Surface(
                    shape = RoundedCornerShape(10.dp),
                    color = palette.systemGray5,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Row(
                        modifier = Modifier.padding(3.dp),
                        horizontalArrangement = Arrangement.spacedBy(3.dp),
                    ) {
                        LiveStreamPreset.entries.forEach { preset ->
                            SegmentedTabPill(
                                label = preset.shortLabel,
                                selected = whipPreset == preset,
                                onClick = { onWhipPresetChange(preset) },
                                modifier = Modifier.weight(1f),
                            )
                        }
                    }
                }
                Text(
                    text = whipPreset.detailText,
                    style = MaterialTheme.typography.labelSmall,
                    color = palette.labelSecondary,
                )
            }

            OutlinedTextField(
                value = channelPassword,
                onValueChange = onChannelPasswordChange,
                label = { Text("Channel Password (if required)") },
                singleLine = true,
                visualTransformation = PasswordVisualTransformation(),
                shape = RoundedCornerShape(12.dp),
                colors = fieldColors,
                modifier = Modifier.fillMaxWidth(),
            )

            Button(
                onClick = onCreateWhip,
                enabled = whipAvailable && hasCapacity && !isCreatingWhip,
                colors = ButtonDefaults.buttonColors(
                    containerColor = palette.accentBlue,
                    contentColor = Color.White,
                ),
                shape = RoundedCornerShape(12.dp),
                modifier = Modifier
                    .fillMaxWidth()
                    .height(44.dp),
            ) {
                if (isCreatingWhip) {
                    CircularProgressIndicator(
                        color = Color.White,
                        strokeWidth = 2.dp,
                        modifier = Modifier.size(18.dp),
                    )
                    Spacer(modifier = Modifier.width(8.dp))
                }
                Text(
                    text = when {
                        isCreatingWhip -> "Creating Endpoint…"
                        !hasCapacity -> "Channel Stream Limit Reached"
                        else -> "Create WHIP Endpoint"
                    },
                    fontWeight = FontWeight.SemiBold,
                )
            }
        }

        // OBS / FFmpeg guidance card
        Surface(
            shape = RoundedCornerShape(12.dp),
            color = palette.glassSurface,
            border = palette.glassBorderStroke(),
            modifier = Modifier.fillMaxWidth(),
        ) {
            Column(
                modifier = Modifier.padding(12.dp),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Text(
                    text = "OBS 30+ / FFmpeg Quick Setup",
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                )
                Text(
                    text = "In OBS → Settings → Stream, choose Service: WHIP, paste the WHIP Server URL and Bearer Token (Stream Key). Enable H.264 baseline/main with B-frames off for lowest glass-to-glass latency.",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                )
            }
        }
    }
}

private fun copyToClipboard(
    context: Context,
    label: String,
    value: String,
    sensitive: Boolean,
) {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
    val clip = ClipData.newPlainText(label, value)
    if (sensitive && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
        clip.description.extras = PersistableBundle().apply {
            putBoolean(ClipDescription.EXTRA_IS_SENSITIVE, true)
        }
    }
    clipboard.setPrimaryClip(clip)
}
