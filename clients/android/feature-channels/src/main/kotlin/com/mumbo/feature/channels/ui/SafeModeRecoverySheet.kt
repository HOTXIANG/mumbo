package com.mumbo.feature.channels.ui

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Shield
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.Immutable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.mumbo.core.network.CrashBreadcrumb
import com.mumbo.core.network.DiagnosticsRedactor
import com.mumbo.core.network.StartupCrashGuardDefaults
import com.mumbo.feature.channels.ReadReceiptPolicy

/**
 * Immutable UI state for crash-loop Safe Mode recovery
 * (`docs/ui-reference/reliability-and-ota-diagnostics/README.md`).
 */
@Immutable
data class SafeModeRecoveryUiState(
    val isVisible: Boolean = false,
    val safeModeActive: Boolean = false,
    val uncleanExitCount: Int = 0,
    val threshold: Int = StartupCrashGuardDefaults.DEFAULT_UNCLEAN_EXIT_THRESHOLD,
    val stabilityWindowMs: Long = StartupCrashGuardDefaults.DEFAULT_STABILITY_WINDOW_MS,
    val lastCrashBreadcrumb: CrashBreadcrumb? = null,
    val preservesKeychainCredentials: Boolean = true,
)

/**
 * Pure-JVM copy helpers for Safe Mode recovery UI (`en` / `zh-rCN`), kept offline-testable.
 */
object SafeModeRecoveryCopy {
    fun windowSeconds(stabilityWindowMs: Long): Int =
        (stabilityWindowMs / 1_000L).coerceAtLeast(1L).toInt()

    fun crashLoopReason(
        uncleanExitCount: Int,
        stabilityWindowMs: Long,
        isChinese: Boolean,
    ): String {
        val count = uncleanExitCount.coerceAtLeast(1)
        val seconds = windowSeconds(stabilityWindowMs)
        return if (isChinese) {
            "Mumbo 在启动后 $seconds 秒内连续意外退出 $count 次。"
        } else {
            "Mumbo exited unexpectedly $count times within $seconds seconds of launch."
        }
    }

    fun redactedCrashSummaryLines(breadcrumb: CrashBreadcrumb, maxFrames: Int = 4): List<String> {
        val scrubbed = breadcrumb.redacted()
        return buildList {
            add(DiagnosticsRedactor.doubleRedact(scrubbed.summaryLine()))
            scrubbed.callStackSymbols.take(maxFrames.coerceAtLeast(0)).forEach { frame ->
                add(DiagnosticsRedactor.doubleRedact(frame))
            }
        }
    }
}

/**
 * Native Compose Safe Mode recovery modal faithfully replicating Apple's
 * `SafeModeRecoveryView` (`docs/ui-reference/reliability-and-ota-diagnostics/README.md` §3).
 *
 * Uses static modal chrome only with flat scroll-safe inner cards and soft scroll-edge fade
 * (zero per-item scrolling shaders per `docs/ui-reference/liquid-glass-materials/README.md`).
 * Never touches `AndroidKeyStore` credentials or `noBackupFilesDir/auth/`.
 */
@Composable
fun SafeModeRecoverySheet(
    state: SafeModeRecoveryUiState,
    onStartInSafeMode: () -> Unit,
    onExportDiagnostics: () -> Unit,
    onCheckForUpdates: () -> Unit,
    onContinueNormally: () -> Unit,
    onShareDiagnostics: (() -> Unit)? = null,
    onClearCrashBreadcrumb: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val isChinese = ReadReceiptPolicy.isChineseLocale()
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val scrollState = rememberScrollState()

    Dialog(
        onDismissRequest = {},
        properties = DialogProperties(
            dismissOnBackPress = false,
            dismissOnClickOutside = false,
            usePlatformDefaultWidth = false,
        ),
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
            modifier = modifier
                .widthIn(min = 320.dp, max = 580.dp)
                .heightIn(min = 360.dp, max = 660.dp)
                .padding(16.dp)
                .neoGlassShadow(palette, cardShape, elevation = 18.dp),
        ) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(20.dp),
                verticalArrangement = Arrangement.spacedBy(16.dp),
            ) {
                // Header: 52dp icon slot + title + orange "Recovery" capsule badge
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(14.dp),
                ) {
                    val iconShape = g2RoundedShape(14.dp)
                    Box(
                        modifier = Modifier
                            .size(52.dp)
                            .clip(iconShape)
                            .background(palette.warningOrange.copy(alpha = if (palette.isDark) 0.18f else 0.12f))
                            .border(1.dp, palette.warningOrange.copy(alpha = 0.34f), iconShape),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = Icons.Default.Warning,
                            contentDescription = null,
                            tint = palette.warningOrange,
                            modifier = Modifier.size(26.dp),
                        )
                    }

                    Column(
                        modifier = Modifier.weight(1f),
                        verticalArrangement = Arrangement.spacedBy(4.dp),
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Text(
                                text = if (isChinese) "安全模式恢复" else "Safe Mode Recovery",
                                style = MaterialTheme.typography.titleMedium.copy(fontWeight = FontWeight.SemiBold),
                                color = palette.labelPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                            val badgeLabel = if (isChinese) "恢复" else "Recovery"
                            Box(
                                modifier = Modifier
                                    .clip(CircleShape)
                                    .background(palette.warningOrange.copy(alpha = 0.14f))
                                    .border(1.dp, palette.warningOrange.copy(alpha = 0.32f), CircleShape)
                                    .padding(horizontal = 8.dp, vertical = 3.dp)
                                    .semantics { contentDescription = badgeLabel },
                            ) {
                                Text(
                                    text = badgeLabel,
                                    style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.SemiBold),
                                    color = palette.warningOrange,
                                    maxLines = 1,
                                )
                            }
                        }
                        Text(
                            text = if (isChinese) {
                                "Mumbo 检测到启动过程发生意外中断。"
                            } else {
                                "Mumbo detected an unexpected startup interruption."
                            },
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.labelSecondary,
                        )
                    }
                }

                HorizontalDivider(color = palette.glassBorder)

                // Scrollable middle section: flat cards + soft scroll-edge fade (zero per-item shaders).
                Box(
                    modifier = Modifier
                        .fillMaxWidth()
                        .weight(1f, fill = false),
                ) {
                    Column(
                        modifier = Modifier
                            .fillMaxWidth()
                            .verticalScroll(scrollState),
                        verticalArrangement = Arrangement.spacedBy(12.dp),
                    ) {
                        // Recovery reason card (12dp continuous radius, orange tint)
                        val reasonShape = g2RoundedShape(12.dp)
                        Column(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(reasonShape)
                                .background(palette.warningOrange.copy(alpha = if (palette.isDark) 0.14f else 0.09f))
                                .border(1.dp, palette.warningOrange.copy(alpha = 0.30f), reasonShape)
                                .padding(12.dp),
                            verticalArrangement = Arrangement.spacedBy(6.dp),
                        ) {
                            Text(
                                text = SafeModeRecoveryCopy.crashLoopReason(
                                    uncleanExitCount = state.uncleanExitCount,
                                    stabilityWindowMs = state.stabilityWindowMs,
                                    isChinese = isChinese,
                                ),
                                style = MaterialTheme.typography.bodySmall.copy(fontWeight = FontWeight.SemiBold),
                                color = palette.labelPrimary,
                            )
                            Text(
                                text = if (isChinese) {
                                    "以安全模式启动将禁用可选功能，同时保留您已保存的偏好设置与账号凭据。"
                                } else {
                                    "Starting in Safe Mode disables optional background features while preserving your saved preferences."
                                },
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.labelSecondary,
                            )
                        }

                        // Keystore safety banner (10dp continuous radius, green tint)
                        val safeShape = g2RoundedShape(10.dp)
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(safeShape)
                                .background(palette.activeGreen.copy(alpha = if (palette.isDark) 0.14f else 0.09f))
                                .border(1.dp, palette.activeGreen.copy(alpha = 0.28f), safeShape)
                                .padding(10.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Default.Shield,
                                contentDescription = null,
                                tint = palette.activeGreen,
                                modifier = Modifier.size(18.dp),
                            )
                            Text(
                                text = if (isChinese) {
                                    "您在 Android Keystore 中保存的账号凭据将被完整保留，不会被清除。"
                                } else {
                                    "Your saved account credentials in Android Keystore are preserved and will not be cleared."
                                },
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.labelPrimary,
                            )
                        }

                        // Optional redacted last crash breadcrumb summary card
                        state.lastCrashBreadcrumb?.let { breadcrumb ->
                            val crashShape = g2RoundedShape(12.dp)
                            val neutralFill = if (palette.isDark) {
                                Color.White.copy(alpha = 0.06f)
                            } else {
                                Color.Black.copy(alpha = 0.035f)
                            }
                            val neutralBorder = if (palette.isDark) {
                                Color.White.copy(alpha = 0.08f)
                            } else {
                                Color.Black.copy(alpha = 0.08f)
                            }
                            val lines = SafeModeRecoveryCopy.redactedCrashSummaryLines(breadcrumb)

                            Column(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(crashShape)
                                    .background(neutralFill)
                                    .border(1.dp, neutralBorder, crashShape)
                                    .padding(12.dp),
                                verticalArrangement = Arrangement.spacedBy(6.dp),
                            ) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                ) {
                                    Text(
                                        text = if (isChinese) {
                                            "上次崩溃摘要（已脱敏）"
                                        } else {
                                            "Last Crash Summary (Redacted)"
                                        },
                                        style = MaterialTheme.typography.labelLarge.copy(fontWeight = FontWeight.SemiBold),
                                        color = palette.labelPrimary,
                                        modifier = Modifier.weight(1f),
                                    )
                                    if (onClearCrashBreadcrumb != null) {
                                        TextButton(onClick = onClearCrashBreadcrumb) {
                                            Text(
                                                text = if (isChinese) "清除" else "Clear",
                                                color = palette.accentBlue,
                                            )
                                        }
                                    }
                                }
                                Text(
                                    text = lines.joinToString("\n"),
                                    style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                                    color = palette.labelSecondary,
                                )
                            }
                        }

                        // Utility row (keeps recovery sheet open)
                        BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
                            val isCompact = maxWidth < 480.dp
                            val exportLabel = if (isChinese) "导出脱敏诊断包…" else "Export Redacted Diagnostics…"
                            val shareLabel = if (isChinese) "分享…" else "Share…"
                            val checkLabel = if (isChinese) "检查更新…" else "Check for Updates…"

                            if (isCompact) {
                                Column(
                                    modifier = Modifier.fillMaxWidth(),
                                    verticalArrangement = Arrangement.spacedBy(8.dp),
                                ) {
                                    OutlinedButton(
                                        onClick = onExportDiagnostics,
                                        border = BorderStroke(1.dp, palette.glassBorder),
                                        modifier = Modifier.fillMaxWidth(),
                                    ) {
                                        Text(exportLabel, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                    }
                                    Row(
                                        modifier = Modifier.fillMaxWidth(),
                                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                                    ) {
                                        if (onShareDiagnostics != null) {
                                            OutlinedButton(
                                                onClick = onShareDiagnostics,
                                                border = BorderStroke(1.dp, palette.glassBorder),
                                                modifier = Modifier.weight(1f),
                                            ) {
                                                Text(shareLabel, color = palette.labelPrimary, maxLines = 1)
                                            }
                                        }
                                        OutlinedButton(
                                            onClick = onCheckForUpdates,
                                            border = BorderStroke(1.dp, palette.glassBorder),
                                            modifier = Modifier.weight(1f),
                                        ) {
                                            Text(checkLabel, color = palette.labelPrimary, maxLines = 1, overflow = TextOverflow.Ellipsis)
                                        }
                                    }
                                }
                            } else {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    OutlinedButton(
                                        onClick = onExportDiagnostics,
                                        border = BorderStroke(1.dp, palette.glassBorder),
                                    ) {
                                        Text(exportLabel, color = palette.labelPrimary, maxLines = 1)
                                    }
                                    if (onShareDiagnostics != null) {
                                        OutlinedButton(
                                            onClick = onShareDiagnostics,
                                            border = BorderStroke(1.dp, palette.glassBorder),
                                        ) {
                                            Text(shareLabel, color = palette.labelPrimary, maxLines = 1)
                                        }
                                    }
                                    OutlinedButton(
                                        onClick = onCheckForUpdates,
                                        border = BorderStroke(1.dp, palette.glassBorder),
                                    ) {
                                        Text(checkLabel, color = palette.labelPrimary, maxLines = 1)
                                    }
                                }
                            }
                        }
                    }

                    MumboScrollEdgeOverlay(
                        scrollState = scrollState,
                        edgeColor = cardColor,
                        hasContent = true,
                        modifier = Modifier.matchParentSize(),
                    )
                }

                HorizontalDivider(color = palette.glassBorder)

                // Decision row: Continue Normally vs Disable Optional Features / Safe Mode
                BoxWithConstraints(modifier = Modifier.fillMaxWidth()) {
                    val isCompact = maxWidth < 440.dp
                    val continueLabel = if (isChinese) "正常继续" else "Continue Normally"
                    val safeModeLabel = if (isChinese) {
                        "禁用可选功能 / 安全模式"
                    } else {
                        "Disable Optional Features / Safe Mode"
                    }

                    if (isCompact) {
                        Column(
                            modifier = Modifier.fillMaxWidth(),
                            verticalArrangement = Arrangement.spacedBy(8.dp),
                        ) {
                            Button(
                                onClick = onStartInSafeMode,
                                colors = ButtonDefaults.buttonColors(
                                    containerColor = palette.accentBlue,
                                    contentColor = Color.White,
                                ),
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Text(safeModeLabel, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                            OutlinedButton(
                                onClick = onContinueNormally,
                                border = BorderStroke(1.dp, palette.glassBorder),
                                modifier = Modifier.fillMaxWidth(),
                            ) {
                                Text(continueLabel, color = palette.labelPrimary, maxLines = 1)
                            }
                        }
                    } else {
                        Row(
                            modifier = Modifier.fillMaxWidth(),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            OutlinedButton(
                                onClick = onContinueNormally,
                                border = BorderStroke(1.dp, palette.glassBorder),
                            ) {
                                Text(continueLabel, color = palette.labelPrimary, maxLines = 1)
                            }
                            Spacer(modifier = Modifier.width(12.dp))
                            Button(
                                onClick = onStartInSafeMode,
                                colors = ButtonDefaults.buttonColors(
                                    containerColor = palette.accentBlue,
                                    contentColor = Color.White,
                                ),
                            ) {
                                Text(safeModeLabel, maxLines = 1, overflow = TextOverflow.Ellipsis)
                            }
                        }
                    }
                }
            }
        }
    }
}
