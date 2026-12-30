package com.mumbo.feature.channels.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.PhoneInTalk
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Security
import androidx.compose.material.icons.filled.Shield
import androidx.compose.material.icons.filled.Verified
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
import androidx.compose.material3.SheetValue
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.mumbo.core.network.AppUpdateException
import com.mumbo.core.network.AppUpdateManifestValidator
import com.mumbo.core.network.AppUpdateService
import com.mumbo.core.network.DiagnosticsRedactor
import com.mumbo.core.network.SemanticVersion
import com.mumbo.core.network.UpdateArtifact
import com.mumbo.core.network.UpdateChannel
import com.mumbo.core.network.UpdateManifest
import com.mumbo.feature.channels.ReadReceiptPolicy
import kotlin.math.max
import kotlin.math.roundToInt

/**
 * Presentation phase for the in-app APK updater (`docs/ui-reference/in-app-updates/README.md`).
 */
enum class UpdateInstallPhase {
    IDLE,
    CHECKING,
    UP_TO_DATE,
    UPDATE_AVAILABLE,
    DOWNLOADING,
    VERIFYING,
    READY_TO_INSTALL,
    FAILED,
}

/**
 * Adaptive modal container selected via `NeoMumbleTokens.resolveSplitLayout`.
 */
enum class UpdateSheetLayoutMode {
    PHONE_MODAL_SHEET,
    TABLET_CENTERED_DIALOG,
}

/**
 * Immutable UI state for Android in-app updates, kept strictly offline-testable.
 */
@Immutable
data class UpdateUiState(
    val currentVersion: String = "0.1.0",
    val currentVersionCode: Long = 1L,
    val channel: UpdateChannel = UpdateChannel.STABLE,
    val autoCheckEnabled: Boolean = true,
    val customManifestUrl: String = "",
    val customManifestUrlError: String? = null,
    val skippedVersion: String? = null,
    val lastCheckedAtMs: Long? = null,
    val phase: UpdateInstallPhase = UpdateInstallPhase.IDLE,
    val manifest: UpdateManifest? = null,
    val artifact: UpdateArtifact? = null,
    val isMandatory: Boolean = false,
    val downloadProgress: Float = 0f,
    val bytesReceived: Long = 0L,
    val totalBytes: Long = 0L,
    val verifiedApkPath: String? = null,
    val deferredForActiveCall: Boolean = false,
    val canRequestPackageInstalls: Boolean = true,
    val errorMessage: String? = null,
    val isSheetVisible: Boolean = false,
) {
    val activeChannelForHeader: UpdateChannel
        get() = when (phase) {
            UpdateInstallPhase.UPDATE_AVAILABLE,
            UpdateInstallPhase.DOWNLOADING,
            UpdateInstallPhase.VERIFYING,
            UpdateInstallPhase.READY_TO_INSTALL,
            -> manifest?.channel ?: channel
            else -> channel
        }

    val isBusy: Boolean
        get() = phase == UpdateInstallPhase.CHECKING ||
            phase == UpdateInstallPhase.DOWNLOADING ||
            phase == UpdateInstallPhase.VERIFYING

    val mandatoryNoticeVersion: String?
        get() = if (isMandatory && manifest != null && phase != UpdateInstallPhase.UP_TO_DATE) {
            manifest.version.takeIf { it.isNotBlank() }
        } else {
            null
        }

    val mandatoryMinSupportedVersion: String?
        get() = if (mandatoryNoticeVersion != null) {
            manifest?.minSupportedVersion?.takeIf { it.isNotBlank() }
        } else {
            null
        }

    /**
     * Compact, redacted update state string for 1-click diagnostic bundle export.
     */
    fun redactedUpdateStateSummary(): String = when (phase) {
        UpdateInstallPhase.IDLE -> "idle"
        UpdateInstallPhase.CHECKING -> "checking"
        UpdateInstallPhase.UP_TO_DATE -> "up_to_date"
        UpdateInstallPhase.UPDATE_AVAILABLE -> {
            val ver = manifest?.version?.let(DiagnosticsRedactor::doubleRedact).orEmpty()
            if (isMandatory) "update_available_mandatory($ver)" else "update_available($ver)"
        }
        UpdateInstallPhase.DOWNLOADING -> "downloading"
        UpdateInstallPhase.VERIFYING -> "verifying"
        UpdateInstallPhase.READY_TO_INSTALL -> {
            val ver = manifest?.version?.let(DiagnosticsRedactor::doubleRedact).orEmpty()
            if (isMandatory) "ready_to_install_mandatory($ver)" else "ready_to_install($ver)"
        }
        UpdateInstallPhase.FAILED -> {
            val reason = DiagnosticsRedactor.doubleRedact(errorMessage ?: "error").take(120)
            "failed($reason)"
        }
    }
}

/**
 * Pure JVM policy helper governing layout mode, active-call non-interruption,
 * unknown-app-sources gating, skipped-version rules, and redacted status copy.
 */
object UpdateSheetPolicy {
    fun resolveLayoutMode(
        widthDp: Float,
        currentlySplit: Boolean,
    ): UpdateSheetLayoutMode {
        val isSplit = NeoMumbleTokens.resolveSplitLayout(widthDp, currentlySplit)
        return if (isSplit) {
            UpdateSheetLayoutMode.TABLET_CENTERED_DIALOG
        } else {
            UpdateSheetLayoutMode.PHONE_MODAL_SHEET
        }
    }

    fun shouldShowActiveCallBanner(
        state: UpdateUiState,
        isVoiceActive: Boolean,
    ): Boolean = when (state.phase) {
        UpdateInstallPhase.DOWNLOADING -> isVoiceActive
        UpdateInstallPhase.READY_TO_INSTALL -> isVoiceActive || state.deferredForActiveCall
        else -> false
    }

    fun shouldShowUnknownSourcesBanner(state: UpdateUiState): Boolean =
        !state.canRequestPackageInstalls && (
            state.phase == UpdateInstallPhase.UPDATE_AVAILABLE ||
                state.phase == UpdateInstallPhase.READY_TO_INSTALL
            )

    fun shouldShowSkipButton(state: UpdateUiState): Boolean =
        state.phase == UpdateInstallPhase.UPDATE_AVAILABLE && !state.isMandatory

    fun canInstallNow(
        state: UpdateUiState,
        isVoiceActive: Boolean,
        userConfirmedInterruptingCall: Boolean = false,
    ): Boolean {
        if (state.phase != UpdateInstallPhase.READY_TO_INSTALL) return false
        if (state.verifiedApkPath.isNullOrBlank()) return false
        if (!state.canRequestPackageInstalls) return false
        if (isVoiceActive && !userConfirmedInterruptingCall) return false
        return true
    }

    fun shouldPromptUpdate(
        manifestVersion: String,
        currentVersion: String,
        skippedVersion: String?,
        isMandatory: Boolean,
    ): Boolean {
        val latest = SemanticVersion.parseOrNull(manifestVersion) ?: return false
        val current = SemanticVersion.parseOrNull(currentVersion) ?: return false
        if (isMandatory) return true
        if (latest <= current) return false
        if (!skippedVersion.isNullOrBlank()) {
            val skipped = SemanticVersion.parseOrNull(skippedVersion)
            if (skipped != null && latest <= skipped) return false
        }
        return true
    }

    fun redactErrorMessage(raw: String): String =
        AppUpdateManifestValidator.redactErrorMessage(raw)

    fun validateCustomManifestUrl(
        raw: String,
        isChinese: Boolean = false,
    ): String? {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return null
        return try {
            AppUpdateManifestValidator.resolveManifestUrl(UpdateChannel.STABLE, trimmed)
            null
        } catch (err: AppUpdateException) {
            if (isChinese) {
                "自定义清单或镜像 URL 必须使用不含用户信息和空白字符的 HTTPS 地址。"
            } else {
                err.message ?: "Custom manifest/mirror URL must use HTTPS without userinfo or whitespace."
            }
        }
    }

    fun primaryCtaLabel(
        state: UpdateUiState,
        isVoiceActive: Boolean,
        isChinese: Boolean = false,
    ): String = when (state.phase) {
        UpdateInstallPhase.IDLE,
        UpdateInstallPhase.UP_TO_DATE,
        UpdateInstallPhase.FAILED,
        -> if (isChinese) "检查更新…" else "Check for Updates…"

        UpdateInstallPhase.CHECKING ->
            if (isChinese) "正在检查…" else "Checking…"

        UpdateInstallPhase.UPDATE_AVAILABLE -> if (isVoiceActive) {
            if (isChinese) "下载更新" else "Download Update"
        } else {
            if (isChinese) "下载并安装" else "Download & Install"
        }

        UpdateInstallPhase.DOWNLOADING ->
            if (isChinese) "取消" else "Cancel"

        UpdateInstallPhase.VERIFYING ->
            if (isChinese) "正在验证…" else "Verifying…"

        UpdateInstallPhase.READY_TO_INSTALL -> if (!state.canRequestPackageInstalls) {
            if (isChinese) "允许安装未知应用" else "Allow Unknown Apps"
        } else if (isVoiceActive) {
            if (isChinese) "通话后安装" else "Install After Call"
        } else {
            if (isChinese) "安装更新" else "Install Update"
        }
    }

    fun channelBadgeTitle(channel: UpdateChannel, isChinese: Boolean): String = when (channel) {
        UpdateChannel.STABLE -> if (isChinese) "稳定版" else "Stable"
        UpdateChannel.PREVIEW -> if (isChinese) "预览版" else "Preview"
    }

    fun headerSubtitle(state: UpdateUiState, isChinese: Boolean): String {
        val targetVersion = state.manifest?.version
        return when {
            targetVersion != null && state.phase in setOf(
                UpdateInstallPhase.UPDATE_AVAILABLE,
                UpdateInstallPhase.DOWNLOADING,
                UpdateInstallPhase.VERIFYING,
                UpdateInstallPhase.READY_TO_INSTALL,
            ) -> "${state.currentVersion} → $targetVersion"
            else -> if (isChinese) {
                "当前版本: ${state.currentVersion}"
            } else {
                "Current version: ${state.currentVersion}"
            }
        }
    }

    fun formatRelativeLastChecked(
        lastCheckedAtMs: Long?,
        nowMs: Long = System.currentTimeMillis(),
        isChinese: Boolean = false,
    ): String {
        if (lastCheckedAtMs == null || lastCheckedAtMs <= 0L) {
            return if (isChinese) "尚未检查" else "Never checked"
        }
        val elapsedSec = max(0L, (nowMs - lastCheckedAtMs) / 1000L)
        return when {
            elapsedSec < 60L -> if (isChinese) "刚刚" else "Just now"
            elapsedSec < 3600L -> {
                val mins = elapsedSec / 60L
                if (isChinese) "${mins} 分钟前" else "$mins min ago"
            }
            elapsedSec < 86_400L -> {
                val hours = elapsedSec / 3600L
                if (isChinese) "${hours} 小时前" else "$hours hr ago"
            }
            else -> {
                val days = elapsedSec / 86_400L
                if (isChinese) "${days} 天前" else "$days d ago"
            }
        }
    }

    fun statusSummary(
        state: UpdateUiState,
        nowMs: Long = System.currentTimeMillis(),
        isChinese: Boolean = false,
    ): String = when (state.phase) {
        UpdateInstallPhase.IDLE -> if (isChinese) {
            "准备检查更新"
        } else {
            "Ready to check for updates"
        }

        UpdateInstallPhase.CHECKING -> if (isChinese) {
            "正在检查更新…"
        } else {
            "Checking for updates…"
        }

        UpdateInstallPhase.UP_TO_DATE -> if (isChinese) {
            "已是最新版本 (${state.currentVersion})"
        } else {
            "Up to date (${state.currentVersion})"
        }

        UpdateInstallPhase.UPDATE_AVAILABLE -> {
            val ver = state.manifest?.version.orEmpty()
            if (state.isMandatory) {
                if (isChinese) "有必需更新: $ver" else "Required update available: $ver"
            } else {
                if (isChinese) "有可用更新: $ver" else "Update available: $ver"
            }
        }

        UpdateInstallPhase.DOWNLOADING -> {
            val pct = (state.downloadProgress.coerceIn(0f, 1f) * 100f).roundToInt()
            if (isChinese) "正在下载更新… $pct%" else "Downloading update… $pct%"
        }

        UpdateInstallPhase.VERIFYING -> if (isChinese) {
            "正在验证 SHA-256 校验和…"
        } else {
            "Verifying SHA-256 checksum…"
        }

        UpdateInstallPhase.READY_TO_INSTALL -> {
            val ver = state.manifest?.version.orEmpty()
            if (state.deferredForActiveCall) {
                if (isChinese) "更新已就绪（通话中已暂停）: $ver" else "Update ready (paused for active call): $ver"
            } else {
                if (isChinese) "更新已就绪，可安装: $ver" else "Update ready to install: $ver"
            }
        }

        UpdateInstallPhase.FAILED -> redactErrorMessage(
            state.errorMessage ?: if (isChinese) "更新失败" else "Update failed",
        )
    }
}

private val UpdateStableTint = Color(0xFF0A84FF)
private val UpdatePreviewTint = Color(0xFFFF9F0A)

/**
 * Capsule badge matching Apple's `UpdateChannelBadge` (`docs/ui-reference/in-app-updates/README.md` §3).
 */
@Composable
fun UpdateChannelBadge(
    channel: UpdateChannel,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    modifier: Modifier = Modifier,
) {
    val tint = if (channel == UpdateChannel.PREVIEW) UpdatePreviewTint else UpdateStableTint
    val label = UpdateSheetPolicy.channelBadgeTitle(channel, isChinese)
    val channelCd = if (isChinese) "更新通道: $label" else "Update Channel: $label"

    Box(
        modifier = modifier
            .clip(CircleShape)
            .background(tint.copy(alpha = 0.14f))
            .border(width = 1.dp, color = tint.copy(alpha = 0.28f), shape = CircleShape)
            .padding(horizontal = 8.dp, vertical = 3.dp)
            .semantics { contentDescription = channelCd },
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.SemiBold),
            color = tint,
            maxLines = 1,
        )
    }
}

private class UpdateSplitLayoutRef(var isSplit: Boolean)

/**
 * Adaptive in-app software update UI faithfully replicating Apple's `UpdateSheetView` benchmark:
 * - Phone (`!isSplitLayout`, width `< 602dp`): `ModalBottomSheet`
 * - Tablet (`isSplitLayout`, width `> 626dp`): Centered elevated card `Dialog`
 * - Zero per-item scrolling shaders (flat scroll-safe release-notes container + soft edge fade).
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UpdateSheet(
    state: UpdateUiState,
    isVoiceActive: Boolean,
    onDismiss: () -> Unit,
    onCheckForUpdates: () -> Unit,
    onDownloadUpdate: () -> Unit,
    onCancelDownload: () -> Unit,
    onInstallUpdate: (userConfirmedInterruptingCall: Boolean) -> Unit,
    onSkipVersion: () -> Unit,
    onClearSkippedVersion: () -> Unit,
    onChannelChange: (UpdateChannel) -> Unit,
    onAutoCheckChange: (Boolean) -> Unit,
    onApplyCustomManifestUrl: (String) -> Unit,
    onResetCustomManifestUrl: () -> Unit,
    onOpenUnknownSourcesSettings: () -> Unit,
    onExportDiagnostics: (() -> Unit)? = null,
    onShareDiagnostics: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val isChinese = ReadReceiptPolicy.isChineseLocale()
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    var confirmInterruptingCall by remember { mutableStateOf(false) }
    val splitLayoutRef = remember { UpdateSplitLayoutRef(false) }

    BoxWithConstraints(modifier = modifier) {
        val layoutMode = UpdateSheetPolicy.resolveLayoutMode(
            widthDp = maxWidth.value,
            currentlySplit = splitLayoutRef.isSplit,
        )
        splitLayoutRef.isSplit = layoutMode == UpdateSheetLayoutMode.TABLET_CENTERED_DIALOG

        val content: @Composable () -> Unit = {
            UpdateSheetContent(
                state = state,
                isVoiceActive = isVoiceActive,
                isChinese = isChinese,
                onDismiss = onDismiss,
                onCheckForUpdates = onCheckForUpdates,
                onDownloadUpdate = onDownloadUpdate,
                onCancelDownload = onCancelDownload,
                onInstallRequest = {
                    if (isVoiceActive) {
                        confirmInterruptingCall = true
                    } else {
                        onInstallUpdate(false)
                    }
                },
                onInterruptCallRequest = { confirmInterruptingCall = true },
                onSkipVersion = onSkipVersion,
                onClearSkippedVersion = onClearSkippedVersion,
                onChannelChange = onChannelChange,
                onAutoCheckChange = onAutoCheckChange,
                onApplyCustomManifestUrl = onApplyCustomManifestUrl,
                onResetCustomManifestUrl = onResetCustomManifestUrl,
                onOpenUnknownSourcesSettings = onOpenUnknownSourcesSettings,
                onExportDiagnostics = onExportDiagnostics,
                onShareDiagnostics = onShareDiagnostics,
            )
        }

        if (layoutMode == UpdateSheetLayoutMode.TABLET_CENTERED_DIALOG) {
            Dialog(
                onDismissRequest = onDismiss,
                properties = DialogProperties(usePlatformDefaultWidth = false),
            ) {
                val cardShape = g2RoundedShape(24.dp)
                val cardColor = if (reducedTransparency) {
                    palette.secondaryBackground
                } else {
                    palette.glassElevated
                }
                Surface(
                    shape = cardShape,
                    color = cardColor,
                    border = palette.glassBorderStroke(),
                    modifier = Modifier
                        .widthIn(min = 420.dp, max = 500.dp)
                        .heightIn(min = 300.dp, max = 640.dp)
                        .padding(24.dp)
                        .neoGlassShadow(palette, cardShape, elevation = 18.dp),
                ) {
                    content()
                }
            }
        } else {
            val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
            val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
                sheetState.targetValue == SheetValue.Expanded
            ModalBottomSheet(
                onDismissRequest = onDismiss,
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
                content()
            }
        }
    }

    if (confirmInterruptingCall) {
        AlertDialog(
            onDismissRequest = { confirmInterruptingCall = false },
            containerColor = palette.secondaryBackground,
            titleContentColor = palette.labelPrimary,
            textContentColor = palette.labelSecondary,
            title = {
                Text(
                    text = if (isChinese) "在通话期间安装更新？" else "Install During Active Call?",
                    fontWeight = FontWeight.SemiBold,
                )
            },
            text = {
                Text(
                    text = if (isChinese) {
                        "安装更新将打开系统安装程序并可能中断当前语音通话。"
                    } else {
                        "Installing this update opens the system installer and may disconnect your current voice call."
                    },
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        confirmInterruptingCall = false
                        onInstallUpdate(true)
                    },
                    colors = ButtonDefaults.textButtonColors(contentColor = palette.dangerRed),
                ) {
                    Text(if (isChinese) "安装并中断通话" else "Install & Interrupt Call")
                }
            },
            dismissButton = {
                TextButton(onClick = { confirmInterruptingCall = false }) {
                    Text(if (isChinese) "通话后安装" else "Install After Call")
                }
            },
        )
    }
}

@Composable
private fun UpdateSheetContent(
    state: UpdateUiState,
    isVoiceActive: Boolean,
    isChinese: Boolean,
    onDismiss: () -> Unit,
    onCheckForUpdates: () -> Unit,
    onDownloadUpdate: () -> Unit,
    onCancelDownload: () -> Unit,
    onInstallRequest: () -> Unit,
    onInterruptCallRequest: () -> Unit,
    onSkipVersion: () -> Unit,
    onClearSkippedVersion: () -> Unit,
    onChannelChange: (UpdateChannel) -> Unit,
    onAutoCheckChange: (Boolean) -> Unit,
    onApplyCustomManifestUrl: (String) -> Unit,
    onResetCustomManifestUrl: () -> Unit,
    onOpenUnknownSourcesSettings: () -> Unit,
    onExportDiagnostics: (() -> Unit)?,
    onShareDiagnostics: (() -> Unit)?,
) {
    val palette = rememberNeoMumblePalette()
    val bodyScroll = rememberScrollState()
    var showPreferences by remember(state.phase) {
        mutableStateOf(
            state.phase == UpdateInstallPhase.IDLE ||
                state.phase == UpdateInstallPhase.UP_TO_DATE ||
                state.phase == UpdateInstallPhase.FAILED,
        )
    }

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(20.dp),
        verticalArrangement = Arrangement.spacedBy(16.dp),
    ) {
        // Header row matching Apple's UpdateSheetView (52dp icon slot + title + channel badge + version delta)
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(14.dp),
        ) {
            UpdateHeaderLogoBadge()
            Column(
                modifier = Modifier.weight(1f),
                verticalArrangement = Arrangement.spacedBy(4.dp),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    Text(
                        text = if (isChinese) "软件更新" else "Software Update",
                        style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.SemiBold),
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    UpdateChannelBadge(
                        channel = state.activeChannelForHeader,
                        isChinese = isChinese,
                    )
                    if (state.mandatoryNoticeVersion != null) {
                        val reqLabel = if (isChinese) "必需" else "Required"
                        Box(
                            modifier = Modifier
                                .clip(CircleShape)
                                .background(palette.dangerRed.copy(alpha = 0.14f))
                                .padding(horizontal = 7.dp, vertical = 2.dp)
                                .semantics { contentDescription = reqLabel },
                        ) {
                            Text(
                                text = reqLabel,
                                style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.SemiBold),
                                color = palette.dangerRed,
                                maxLines = 1,
                            )
                        }
                    }
                }
                Text(
                    text = UpdateSheetPolicy.headerSubtitle(state, isChinese),
                    style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                    color = palette.labelSecondary,
                    maxLines = 1,
                )
            }
        }

        HorizontalDivider(color = palette.glassBorder)

        // Scrollable middle body (strictly flat containers — zero per-item blur/shaders).
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .heightIn(max = 380.dp)
                .verticalScroll(bodyScroll),
            verticalArrangement = Arrangement.spacedBy(12.dp),
        ) {
            UpdateStateSection(
                state = state,
                isVoiceActive = isVoiceActive,
                isChinese = isChinese,
                onOpenUnknownSourcesSettings = onOpenUnknownSourcesSettings,
            )

            // Expandable update preferences (channel, auto-check, custom HTTPS mirror URL, skipped version).
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .clickable { showPreferences = !showPreferences }
                    .padding(vertical = 4.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    text = if (isChinese) "更新设置" else "Update Settings",
                    style = MaterialTheme.typography.labelLarge.copy(fontWeight = FontWeight.Medium),
                    color = palette.labelSecondary,
                )
                Text(
                    text = if (showPreferences) {
                        if (isChinese) "收起" else "Hide"
                    } else {
                        if (isChinese) "展开" else "Show"
                    },
                    style = MaterialTheme.typography.labelMedium,
                    color = palette.accentBlue,
                )
            }

            if (showPreferences) {
                AboutUpdatesSettingsSection(
                    state = state,
                    isChinese = isChinese,
                    onChannelChange = onChannelChange,
                    onAutoCheckChange = onAutoCheckChange,
                    onApplyCustomManifestUrl = onApplyCustomManifestUrl,
                    onResetCustomManifestUrl = onResetCustomManifestUrl,
                    onClearSkippedVersion = onClearSkippedVersion,
                    onExportDiagnostics = onExportDiagnostics,
                    onShareDiagnostics = onShareDiagnostics,
                )
            }
        }

        HorizontalDivider(color = palette.glassBorder)

        // Footer actions matching Apple benchmark state transitions
        UpdateFooterActions(
            state = state,
            isVoiceActive = isVoiceActive,
            isChinese = isChinese,
            onDismiss = onDismiss,
            onCheckForUpdates = onCheckForUpdates,
            onDownloadUpdate = onDownloadUpdate,
            onCancelDownload = onCancelDownload,
            onInstallRequest = onInstallRequest,
            onInterruptCallRequest = onInterruptCallRequest,
            onSkipVersion = onSkipVersion,
            onOpenUnknownSourcesSettings = onOpenUnknownSourcesSettings,
        )
    }
}

@Composable
private fun UpdateHeaderLogoBadge() {
    val palette = rememberNeoMumblePalette()
    val shape = g2RoundedShape(14.dp)
    Box(
        modifier = Modifier
            .size(52.dp)
            .clip(shape)
            .background(
                Brush.linearGradient(
                    colors = listOf(
                        palette.accentBlue.copy(alpha = 0.24f),
                        palette.accentPurple.copy(alpha = 0.20f),
                    ),
                ),
            )
            .border(1.dp, palette.glassBorder, shape),
        contentAlignment = Alignment.Center,
    ) {
        Icon(
            imageVector = Icons.Default.Download,
            contentDescription = null,
            tint = palette.accentBlue,
            modifier = Modifier.size(26.dp),
        )
    }
}

@Composable
private fun UpdateStateSection(
    state: UpdateUiState,
    isVoiceActive: Boolean,
    isChinese: Boolean,
    onOpenUnknownSourcesSettings: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    when (state.phase) {
        UpdateInstallPhase.IDLE -> {
            UpdateStatusHero(
                icon = Icons.Default.Refresh,
                tint = palette.labelSecondary,
                title = if (isChinese) "准备检查更新" else "Ready to check for updates",
                subtitle = UpdateSheetPolicy.formatRelativeLastChecked(
                    state.lastCheckedAtMs,
                    isChinese = isChinese,
                ),
            )
        }

        UpdateInstallPhase.CHECKING -> {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(vertical = 12.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(12.dp),
            ) {
                CircularProgressIndicator(
                    modifier = Modifier.size(24.dp),
                    strokeWidth = 2.5.dp,
                    color = palette.accentBlue,
                )
                Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                    Text(
                        text = if (isChinese) "正在检查更新…" else "Checking for updates…",
                        style = MaterialTheme.typography.titleSmall.copy(fontWeight = FontWeight.SemiBold),
                        color = palette.labelPrimary,
                    )
                    Text(
                        text = if (isChinese) "正在通过 HTTPS 连接发布源。" else "Contacting release feed over HTTPS.",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                    )
                }
            }
        }

        UpdateInstallPhase.UP_TO_DATE -> {
            UpdateStatusHero(
                icon = Icons.Default.CheckCircle,
                tint = palette.activeGreen,
                title = if (isChinese) "Mumbo 已是最新版本" else "Mumbo is up to date",
                subtitle = "${state.currentVersion} • " +
                    UpdateSheetPolicy.formatRelativeLastChecked(state.lastCheckedAtMs, isChinese = isChinese),
            )
        }

        UpdateInstallPhase.UPDATE_AVAILABLE -> {
            val manifest = state.manifest
            val artifact = state.artifact
            if (state.isMandatory) {
                val minVer = manifest?.minSupportedVersion?.takeIf { it.isNotBlank() }
                val mandatoryMessage = if (minVer != null) {
                    if (isChinese) {
                        "必需的安全或兼容性更新：您当前安装的版本（${state.currentVersion}）低于最低支持版本（$minVer）。此更新为必需更新，无法跳过。"
                    } else {
                        "Required security or compatibility update: your installed version (${state.currentVersion}) is below the minimum supported version ($minVer). This update is required and cannot be skipped."
                    }
                } else {
                    if (isChinese) {
                        "必需的安全或兼容性更新。此更新为必需更新，无法跳过。"
                    } else {
                        "Required security or compatibility update. This update is required and cannot be skipped."
                    }
                }
                UpdateBanner(
                    icon = Icons.Default.Warning,
                    tint = palette.dangerRed,
                    backgroundAlphaLight = 0.10f,
                    backgroundAlphaDark = 0.18f,
                    text = mandatoryMessage,
                )
            }

            if (UpdateSheetPolicy.shouldShowActiveCallBanner(state, isVoiceActive) || isVoiceActive) {
                ActiveCallDeferralBanner(
                    text = if (isChinese) {
                        "语音通话进行中 — 您可以立即下载；未经您确认，通话不会被中断。"
                    } else {
                        "Voice call in progress — you can download now. Your call will not be interrupted without your confirmation."
                    },
                )
            }

            ReleaseNotesContainer(
                markdown = manifest?.releaseNotesMarkdown,
                isChinese = isChinese,
            )

            artifact?.let { entry ->
                ArtifactMetadataCard(artifact = entry, isChinese = isChinese)
            }

            if (UpdateSheetPolicy.shouldShowUnknownSourcesBanner(state)) {
                UnknownSourcesGuidanceBanner(
                    isChinese = isChinese,
                    onOpenSettings = onOpenUnknownSourcesSettings,
                )
            }
        }

        UpdateInstallPhase.DOWNLOADING -> {
            val pct = (state.downloadProgress.coerceIn(0f, 1f) * 100f).roundToInt()
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.Download,
                        contentDescription = null,
                        tint = palette.accentBlue,
                        modifier = Modifier.size(22.dp),
                    )
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = if (isChinese) {
                                "正在下载 Mumbo ${state.manifest?.version.orEmpty()}…"
                            } else {
                                "Downloading Mumbo ${state.manifest?.version.orEmpty()}…"
                            },
                            style = MaterialTheme.typography.titleSmall.copy(fontWeight = FontWeight.SemiBold),
                            color = palette.labelPrimary,
                        )
                        state.artifact?.filename?.let { name ->
                            Text(
                                text = name,
                                style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                                color = palette.labelSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                    }
                }

                LinearProgressIndicator(
                    progress = { state.downloadProgress.coerceIn(0f, 1f) },
                    modifier = Modifier
                        .fillMaxWidth()
                        .height(6.dp)
                        .clip(CircleShape),
                    color = palette.accentBlue,
                    trackColor = palette.systemGray4,
                )

                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        text = "${AppUpdateService.formattedByteCount(state.bytesReceived)} / ${AppUpdateService.formattedByteCount(state.totalBytes)}",
                        style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                        color = palette.labelSecondary,
                    )
                    Text(
                        text = "$pct%",
                        style = MaterialTheme.typography.labelSmall.copy(
                            fontWeight = FontWeight.SemiBold,
                            fontFamily = FontFamily.Monospace,
                        ),
                        color = palette.labelPrimary,
                    )
                }

                if (UpdateSheetPolicy.shouldShowActiveCallBanner(state, isVoiceActive)) {
                    ActiveCallDeferralBanner(
                        text = if (isChinese) {
                            "正在进行语音通话 — 下载将在后台继续，不会自动重启或安装。"
                        } else {
                            "Voice call in progress — download continues in background and will not install automatically."
                        },
                    )
                }
            }
        }

        UpdateInstallPhase.VERIFYING -> {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                    CircularProgressIndicator(
                        modifier = Modifier.size(24.dp),
                        strokeWidth = 2.5.dp,
                        color = palette.accentBlue,
                    )
                    Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                        Text(
                            text = if (isChinese) {
                                "正在验证 Mumbo ${state.manifest?.version.orEmpty()}…"
                            } else {
                                "Verifying Mumbo ${state.manifest?.version.orEmpty()}…"
                            },
                            style = MaterialTheme.typography.titleSmall.copy(fontWeight = FontWeight.SemiBold),
                            color = palette.labelPrimary,
                        )
                        Text(
                            text = if (isChinese) {
                                "正在验证 SHA-256 校验和…"
                            } else {
                                "Verifying SHA-256 checksum…"
                            },
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.labelSecondary,
                        )
                    }
                }
                AppUpdateManifestValidator.shortSha256(state.artifact?.sha256)?.let { shortHash ->
                    Text(
                        text = "SHA-256: $shortHash",
                        style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                        color = palette.labelSecondary,
                    )
                }
            }
        }

        UpdateInstallPhase.READY_TO_INSTALL -> {
            val ver = state.manifest?.version.orEmpty()
            val shortHash = AppUpdateManifestValidator.shortSha256(state.artifact?.sha256)
            UpdateStatusHero(
                icon = Icons.Default.Verified,
                tint = palette.activeGreen,
                title = if (isChinese) {
                    "Mumbo $ver 已就绪，可安装"
                } else {
                    "Mumbo $ver is ready to install"
                },
                subtitle = if (shortHash != null) {
                    if (isChinese) "SHA-256 已验证: $shortHash" else "SHA-256 verified: $shortHash"
                } else {
                    if (isChinese) "安装包完整性已验证。" else "Package integrity verified."
                },
            )

            if (UpdateSheetPolicy.shouldShowActiveCallBanner(state, isVoiceActive)) {
                ActiveCallDeferralBanner(
                    text = if (isChinese) {
                        "正在进行语音通话 — 更新不会自动中断通话。"
                    } else {
                        "Voice call in progress — update will not interrupt automatically."
                    },
                )
            }

            if (UpdateSheetPolicy.shouldShowUnknownSourcesBanner(state)) {
                UnknownSourcesGuidanceBanner(
                    isChinese = isChinese,
                    onOpenSettings = onOpenUnknownSourcesSettings,
                )
            }
        }

        UpdateInstallPhase.FAILED -> {
            UpdateStatusHero(
                icon = Icons.Default.ErrorOutline,
                tint = palette.dangerRed,
                title = if (isChinese) "更新失败" else "Update failed",
                subtitle = UpdateSheetPolicy.redactErrorMessage(
                    state.errorMessage ?: if (isChinese) "发生未知错误。" else "An unexpected error occurred.",
                ),
            )
        }
    }
}

@Composable
private fun UpdateStatusHero(
    icon: ImageVector,
    tint: Color,
    title: String,
    subtitle: String,
) {
    val palette = rememberNeoMumblePalette()
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 6.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(12.dp),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = tint,
            modifier = Modifier.size(30.dp),
        )
        Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
            Text(
                text = title,
                style = MaterialTheme.typography.titleSmall.copy(fontWeight = FontWeight.SemiBold),
                color = palette.labelPrimary,
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelSecondary,
            )
        }
    }
}

@Composable
private fun ReleaseNotesContainer(
    markdown: String?,
    isChinese: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    val scrollState = rememberScrollState()
    val notesTint = if (palette.isDark) {
        Color.White.copy(alpha = 0.06f)
    } else {
        Color.Black.copy(alpha = 0.035f)
    }
    val borderColor = if (palette.isDark) {
        Color.White.copy(alpha = 0.08f)
    } else {
        Color.Black.copy(alpha = 0.08f)
    }
    val shape = g2RoundedShape(12.dp)
    val content = markdown?.takeIf { it.isNotBlank() } ?: if (isChinese) {
        "此版本包含稳定性改进与问题修复。"
    } else {
        "Stability improvements and bug fixes."
    }

    // Flat scroll-safe container (zero per-item scrolling shaders, soft scroll-edge fade).
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .heightIn(min = 88.dp, max = 200.dp)
            .clip(shape)
            .background(notesTint)
            .border(1.dp, borderColor, shape),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(scrollState)
                .padding(12.dp),
        ) {
            Text(
                text = content,
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelPrimary,
            )
        }
        MumboScrollEdgeOverlay(
            scrollState = scrollState,
            edgeColor = palette.secondaryBackground,
            hasContent = true,
            modifier = Modifier.matchParentSize(),
        )
    }
}

@Composable
private fun ArtifactMetadataCard(
    artifact: UpdateArtifact,
    isChinese: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    val shape = g2RoundedShape(10.dp)
    val sizeText = artifact.sizeBytes?.let(AppUpdateService::formattedByteCount) ?: "—"
    val shortHash = AppUpdateManifestValidator.shortSha256(artifact.sha256) ?: "—"

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(palette.systemGray5.copy(alpha = 0.55f))
            .border(1.dp, palette.glassBorder, shape)
            .padding(horizontal = 12.dp, vertical = 8.dp),
        verticalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = artifact.filename ?: "update.apk",
                style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            Spacer(modifier = Modifier.width(8.dp))
            Text(
                text = sizeText,
                style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                color = palette.labelSecondary,
            )
        }
        Text(
            text = if (isChinese) "SHA-256: $shortHash" else "SHA-256: $shortHash",
            style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
            color = palette.labelTertiary,
        )
    }
}

@Composable
private fun ActiveCallDeferralBanner(text: String) {
    UpdateBanner(
        icon = Icons.Default.PhoneInTalk,
        tint = UpdatePreviewTint,
        backgroundAlphaLight = 0.12f,
        backgroundAlphaDark = 0.16f,
        text = text,
    )
}

@Composable
private fun UnknownSourcesGuidanceBanner(
    isChinese: Boolean,
    onOpenSettings: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = g2RoundedShape(10.dp)
    val bgAlpha = if (palette.isDark) 0.16f else 0.12f

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(palette.accentBlue.copy(alpha = bgAlpha))
            .border(1.dp, palette.accentBlue.copy(alpha = 0.32f), shape)
            .padding(10.dp),
        verticalArrangement = Arrangement.spacedBy(6.dp),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Icon(
                imageVector = Icons.Default.Security,
                contentDescription = null,
                tint = palette.accentBlue,
                modifier = Modifier.size(18.dp),
            )
            Text(
                text = if (isChinese) {
                    "请先在系统设置中允许 Mumbo 安装未知应用，然后返回继续安装。"
                } else {
                    "Allow Mumbo to install unknown apps in Settings, then return to complete installation."
                },
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelPrimary,
            )
        }
        OutlinedButton(
            onClick = onOpenSettings,
            border = BorderStroke(1.dp, palette.accentBlue.copy(alpha = 0.5f)),
            modifier = Modifier.align(Alignment.End),
        ) {
            Text(
                text = if (isChinese) "打开设置" else "Open Settings",
                color = palette.accentBlue,
            )
        }
    }
}

@Composable
private fun UpdateBanner(
    icon: ImageVector,
    tint: Color,
    backgroundAlphaLight: Float,
    backgroundAlphaDark: Float,
    text: String,
) {
    val palette = rememberNeoMumblePalette()
    val shape = g2RoundedShape(10.dp)
    val bgAlpha = if (palette.isDark) backgroundAlphaDark else backgroundAlphaLight

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(shape)
            .background(tint.copy(alpha = bgAlpha))
            .border(1.dp, tint.copy(alpha = 0.32f), shape)
            .padding(10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = tint,
            modifier = Modifier.size(18.dp),
        )
        Text(
            text = text,
            style = MaterialTheme.typography.bodySmall,
            color = palette.labelPrimary,
        )
    }
}

@Composable
private fun AboutUpdatesSettingsSection(
    state: UpdateUiState,
    isChinese: Boolean,
    onChannelChange: (UpdateChannel) -> Unit,
    onAutoCheckChange: (Boolean) -> Unit,
    onApplyCustomManifestUrl: (String) -> Unit,
    onResetCustomManifestUrl: () -> Unit,
    onClearSkippedVersion: () -> Unit,
    onExportDiagnostics: (() -> Unit)? = null,
    onShareDiagnostics: (() -> Unit)? = null,
) {
    val palette = rememberNeoMumblePalette()
    var draftUrl by remember(state.customManifestUrl) { mutableStateOf(state.customManifestUrl) }

    SettingsGlassGroup {
        // 1. Status summary
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = if (isChinese) "状态" else "Status",
                style = MaterialTheme.typography.bodyMedium,
                color = palette.labelSecondary,
            )
            Text(
                text = UpdateSheetPolicy.statusSummary(state, isChinese = isChinese),
                style = MaterialTheme.typography.bodySmall,
                color = when (state.phase) {
                    UpdateInstallPhase.UP_TO_DATE -> palette.activeGreen
                    UpdateInstallPhase.UPDATE_AVAILABLE,
                    UpdateInstallPhase.READY_TO_INSTALL,
                    -> palette.accentBlue
                    UpdateInstallPhase.FAILED -> palette.dangerRed
                    else -> palette.labelSecondary
                },
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }

        HorizontalDivider(color = palette.glassBorder)

        // 2. Auto-check toggle
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = if (isChinese) "自动检查更新" else "Automatically check for updates",
                style = MaterialTheme.typography.bodyMedium,
                color = palette.labelPrimary,
                modifier = Modifier.weight(1f),
            )
            Switch(
                checked = state.autoCheckEnabled,
                onCheckedChange = onAutoCheckChange,
                colors = SwitchDefaults.colors(
                    checkedTrackColor = palette.activeGreen,
                    checkedThumbColor = Color.White,
                ),
            )
        }

        HorizontalDivider(color = palette.glassBorder)

        // 3. Update channel picker
        Text(
            text = if (isChinese) "更新通道" else "Update Channel",
            style = MaterialTheme.typography.bodyMedium,
            color = palette.labelPrimary,
        )
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .clip(CircleShape)
                .background(palette.systemGray5)
                .padding(3.dp),
            horizontalArrangement = Arrangement.spacedBy(3.dp),
        ) {
            UpdateChannel.entries.forEach { channel ->
                val isSelected = channel == state.channel
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .clip(CircleShape)
                        .background(
                            if (isSelected) {
                                if (palette.isDark) Color(0xFF48484A) else Color.White
                            } else {
                                Color.Transparent
                            },
                        )
                        .clickable { onChannelChange(channel) }
                        .padding(vertical = 6.dp),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = UpdateSheetPolicy.channelBadgeTitle(channel, isChinese),
                        style = MaterialTheme.typography.labelMedium.copy(
                            fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Normal,
                        ),
                        color = if (isSelected) palette.labelPrimary else palette.labelSecondary,
                    )
                }
            }
        }

        HorizontalDivider(color = palette.glassBorder)

        // 4. Optional custom HTTPS manifest/mirror URL
        Text(
            text = if (isChinese) "自定义清单或镜像 URL（可选 HTTPS）" else "Custom Manifest or Mirror URL (Optional HTTPS)",
            style = MaterialTheme.typography.labelMedium,
            color = palette.labelSecondary,
        )
        OutlinedTextField(
            value = draftUrl,
            onValueChange = { draftUrl = it },
            singleLine = true,
            isError = state.customManifestUrlError != null,
            placeholder = {
                Text(
                    text = "https://mirror.example.invalid/update-manifest.json",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelTertiary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            },
            colors = OutlinedTextFieldDefaults.colors(
                focusedBorderColor = palette.accentBlue,
                unfocusedBorderColor = palette.glassBorder,
                errorBorderColor = palette.dangerRed,
                focusedTextColor = palette.labelPrimary,
                unfocusedTextColor = palette.labelPrimary,
            ),
            modifier = Modifier.fillMaxWidth(),
        )
        state.customManifestUrlError?.let { urlErr ->
            Text(
                text = urlErr,
                style = MaterialTheme.typography.labelSmall,
                color = palette.dangerRed,
            )
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.End,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            if (state.customManifestUrl.isNotBlank() || draftUrl.isNotBlank()) {
                TextButton(
                    onClick = {
                        draftUrl = ""
                        onResetCustomManifestUrl()
                    },
                ) {
                    Text(if (isChinese) "重置" else "Reset", color = palette.labelSecondary)
                }
            }
            TextButton(onClick = { onApplyCustomManifestUrl(draftUrl) }) {
                Text(if (isChinese) "应用" else "Apply", color = palette.accentBlue)
            }
        }

        // 5. Conditional skipped version row
        state.skippedVersion?.takeIf { it.isNotBlank() }?.let { skipped ->
            HorizontalDivider(color = palette.glassBorder)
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
                        imageVector = Icons.Default.Info,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(16.dp),
                    )
                    Text(
                        text = if (isChinese) "已跳过版本: $skipped" else "Skipped version: $skipped",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                    )
                }
                TextButton(onClick = onClearSkippedVersion) {
                    Text(if (isChinese) "清除" else "Clear", color = palette.accentBlue)
                }
            }
        }
    }

    if (onExportDiagnostics != null || onShareDiagnostics != null) {
        SettingsGlassGroup {
            Text(
                text = if (isChinese) "诊断" else "Diagnostics",
                style = MaterialTheme.typography.titleSmall.copy(fontWeight = FontWeight.SemiBold),
                color = palette.labelPrimary,
            )
            Text(
                text = if (isChinese) {
                    "导出双重脱敏诊断包，包含版本、安全模式状态、更新状态、可选崩溃摘要和近期日志。密钥、令牌、查询参数、私信正文与对端 ID 均已移除。"
                } else {
                    "Export a double-redacted diagnostic bundle containing version, safe-mode state, update status, optional crash summary, and recent logs. Secrets, tokens, query strings, DM bodies, and peer IDs are removed."
                },
                style = MaterialTheme.typography.bodySmall,
                color = palette.labelSecondary,
            )
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                if (onExportDiagnostics != null) {
                    OutlinedButton(
                        onClick = onExportDiagnostics,
                        border = BorderStroke(1.dp, palette.glassBorder),
                        modifier = Modifier.weight(1f),
                    ) {
                        Text(
                            text = if (isChinese) "导出脱敏诊断包…" else "Export Redacted Diagnostics…",
                            color = palette.labelPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    }
                }
                if (onShareDiagnostics != null) {
                    OutlinedButton(
                        onClick = onShareDiagnostics,
                        border = BorderStroke(1.dp, palette.glassBorder),
                    ) {
                        Text(
                            text = if (isChinese) "分享…" else "Share…",
                            color = palette.labelPrimary,
                            maxLines = 1,
                        )
                    }
                }
            }
        }
    }
}

@Composable
private fun UpdateFooterActions(
    state: UpdateUiState,
    isVoiceActive: Boolean,
    isChinese: Boolean,
    onDismiss: () -> Unit,
    onCheckForUpdates: () -> Unit,
    onDownloadUpdate: () -> Unit,
    onCancelDownload: () -> Unit,
    onInstallRequest: () -> Unit,
    onInterruptCallRequest: () -> Unit,
    onSkipVersion: () -> Unit,
    onOpenUnknownSourcesSettings: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        // Leading secondary action
        when {
            UpdateSheetPolicy.shouldShowSkipButton(state) -> {
                TextButton(onClick = onSkipVersion) {
                    Text(
                        text = if (isChinese) "跳过此版本" else "Skip This Version",
                        color = palette.labelSecondary,
                    )
                }
            }
            state.phase == UpdateInstallPhase.UPDATE_AVAILABLE && state.isMandatory && isVoiceActive -> {
                TextButton(onClick = onDismiss) {
                    Text(
                        text = if (isChinese) "通话后提醒" else "Remind After Call",
                        color = palette.labelSecondary,
                    )
                }
            }
            state.phase == UpdateInstallPhase.READY_TO_INSTALL && isVoiceActive -> {
                TextButton(onClick = onInterruptCallRequest) {
                    Text(
                        text = if (isChinese) "立即中断通话安装" else "Install & Interrupt Call",
                        color = palette.dangerRed,
                    )
                }
            }
            else -> {
                TextButton(onClick = onDismiss) {
                    Text(
                        text = if (isChinese) "关闭" else "Close",
                        color = palette.labelSecondary,
                    )
                }
            }
        }

        // Trailing primary action
        when (state.phase) {
            UpdateInstallPhase.DOWNLOADING -> {
                OutlinedButton(
                    onClick = onCancelDownload,
                    border = BorderStroke(1.dp, palette.glassBorder),
                ) {
                    Text(if (isChinese) "取消" else "Cancel", color = palette.labelPrimary)
                }
            }

            UpdateInstallPhase.CHECKING,
            UpdateInstallPhase.VERIFYING,
            -> {
                Button(
                    onClick = {},
                    enabled = false,
                    colors = ButtonDefaults.buttonColors(
                        disabledContainerColor = palette.accentBlue.copy(alpha = 0.45f),
                        disabledContentColor = Color.White,
                    ),
                ) {
                    Text(UpdateSheetPolicy.primaryCtaLabel(state, isVoiceActive, isChinese))
                }
            }

            UpdateInstallPhase.UPDATE_AVAILABLE -> {
                Button(
                    onClick = onDownloadUpdate,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.accentBlue,
                        contentColor = Color.White,
                    ),
                ) {
                    Text(UpdateSheetPolicy.primaryCtaLabel(state, isVoiceActive, isChinese))
                }
            }

            UpdateInstallPhase.READY_TO_INSTALL -> {
                if (!state.canRequestPackageInstalls) {
                    Button(
                        onClick = onOpenUnknownSourcesSettings,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = palette.accentBlue,
                            contentColor = Color.White,
                        ),
                    ) {
                        Text(UpdateSheetPolicy.primaryCtaLabel(state, isVoiceActive, isChinese))
                    }
                } else if (isVoiceActive) {
                    Button(
                        onClick = onDismiss,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = palette.accentBlue,
                            contentColor = Color.White,
                        ),
                    ) {
                        Text(if (isChinese) "通话后安装" else "Install After Call")
                    }
                } else {
                    Button(
                        onClick = onInstallRequest,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = palette.activeGreen,
                            contentColor = Color.White,
                        ),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Shield,
                            contentDescription = null,
                            modifier = Modifier.size(16.dp),
                        )
                        Spacer(modifier = Modifier.width(6.dp))
                        Text(UpdateSheetPolicy.primaryCtaLabel(state, isVoiceActive = false, isChinese = isChinese))
                    }
                }
            }

            UpdateInstallPhase.IDLE,
            UpdateInstallPhase.UP_TO_DATE,
            UpdateInstallPhase.FAILED,
            -> {
                Button(
                    onClick = onCheckForUpdates,
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.accentBlue,
                        contentColor = Color.White,
                    ),
                ) {
                    Text(UpdateSheetPolicy.primaryCtaLabel(state, isVoiceActive, isChinese))
                }
            }
        }
    }
}

/**
 * Persistent flat workspace banner displayed when a mandatory (`min_supported_version`)
 * update has been detected and the modal sheet is dismissed.
 * Matches Apple's `MandatoryUpdateBannerView` (`docs/ui-reference/reliability-and-ota-diagnostics/README.md` §3).
 * Zero blur/refraction shaders (scroll-performance red line).
 */
@Composable
fun MandatoryUpdateBanner(
    version: String,
    minSupportedVersion: String?,
    isVoiceActive: Boolean,
    onViewUpdate: () -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val bgColor = palette.dangerRed.copy(alpha = if (palette.isDark) 0.18f else 0.10f)
    val borderColor = palette.dangerRed.copy(alpha = 0.32f)
    val summaryText = buildString {
        if (isChinese) {
            append("必需的安全或兼容性更新 ($version)")
            if (!minSupportedVersion.isNullOrBlank()) {
                append(" · 最低支持版本 $minSupportedVersion")
            }
            if (isVoiceActive) {
                append(" · 当前语音通话在您确认前不会被中断。")
            }
        } else {
            append("Required update ($version)")
            if (!minSupportedVersion.isNullOrBlank()) {
                append(" · Minimum supported version $minSupportedVersion")
            }
            if (isVoiceActive) {
                append(" · Active call will not be interrupted without confirmation.")
            }
        }
    }

    Column(
        modifier = modifier
            .fillMaxWidth()
            .background(bgColor),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 14.dp, vertical = 9.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Icon(
                imageVector = Icons.Default.Warning,
                contentDescription = null,
                tint = palette.dangerRed,
                modifier = Modifier.size(18.dp),
            )
            Text(
                text = summaryText,
                style = MaterialTheme.typography.bodySmall.copy(fontWeight = FontWeight.Medium),
                color = palette.labelPrimary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            Button(
                onClick = onViewUpdate,
                colors = ButtonDefaults.buttonColors(
                    containerColor = palette.dangerRed,
                    contentColor = Color.White,
                ),
            ) {
                Text(
                    text = if (isChinese) "查看更新…" else "View Update…",
                    style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.SemiBold),
                    maxLines = 1,
                )
            }
        }
        HorizontalDivider(thickness = 1.dp, color = borderColor)
    }
}
