package com.mumbo.feature.channels.ui

import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.GraphicEq
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Tune
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.draw.clip
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import com.mumbo.core.network.AudioMixReason
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.voice.DownlinkAudioStatus
import com.mumbo.feature.channels.ReadReceiptPolicy
import com.mumbo.feature.channels.UserAudioOverride

/**
 * Exact design tokens & scroll-performance guardrails replicated from
 * `docs/ui-reference/server-mixed-audio-splitout/README.md` §2 & §7.
 */
object AudioMixUiStyle {
    /** Scroll-performance red line: route badges NEVER mount per-row AGSL/blur shaders. */
    const val USES_PER_ROW_SCROLLING_SHADER: Boolean = false
    val BadgeHorizontalPadding: Dp = 8.dp
    val BadgeVerticalPadding: Dp = 3.dp
    val BadgeIconSpacing: Dp = 4.dp
    val BadgeBorderWidth: Dp = 0.75.dp
    val MinTouchTargetHeight: Dp = 48.dp
}

enum class AudioMixBadgeKind {
    SERVER_MIX,
    SPLIT_TRACK_LOCAL_FX,
}

enum class DownlinkAudioDisabledReason {
    E2EE,
    SERVER_UNSUPPORTED,
    MIXER_UNAVAILABLE,
}

/**
 * Pure state resolver for the Preferences / Audio Settings `Downlink Audio Mode` selector,
 * matching `docs/ui-reference/server-mixed-audio-splitout/README.md` §3.1 priority order.
 */
data class DownlinkAudioPickerState(
    val isEnabled: Boolean,
    val displayedMode: DownlinkAudioMode,
    val disabledReason: DownlinkAudioDisabledReason?,
    val isModeSwitchInFlight: Boolean,
) {
    companion object {
        fun resolve(
            preferredMode: DownlinkAudioMode,
            status: DownlinkAudioStatus,
            isConnectedToServer: Boolean,
            serverSupportsAudioMix: Boolean,
            isInVoiceChannel: Boolean,
            isE2EEChannel: Boolean,
        ): DownlinkAudioPickerState {
            if (isE2EEChannel || status.isE2EEChannel || status.reason == AudioMixReason.E2EE) {
                return DownlinkAudioPickerState(
                    isEnabled = false,
                    displayedMode = DownlinkAudioMode.Direct,
                    disabledReason = DownlinkAudioDisabledReason.E2EE,
                    isModeSwitchInFlight = false,
                )
            }
            if (isConnectedToServer && !serverSupportsAudioMix && !status.serverSupportsAudioMix) {
                return DownlinkAudioPickerState(
                    isEnabled = false,
                    displayedMode = DownlinkAudioMode.Direct,
                    disabledReason = DownlinkAudioDisabledReason.SERVER_UNSUPPORTED,
                    isModeSwitchInFlight = false,
                )
            }
            if (isInVoiceChannel && (!status.isMixerHealthy || status.reason == AudioMixReason.MixerUnavailable)) {
                return DownlinkAudioPickerState(
                    isEnabled = false,
                    displayedMode = DownlinkAudioMode.Direct,
                    disabledReason = DownlinkAudioDisabledReason.MIXER_UNAVAILABLE,
                    isModeSwitchInFlight = false,
                )
            }
            return DownlinkAudioPickerState(
                isEnabled = true,
                displayedMode = preferredMode,
                disabledReason = null,
                isModeSwitchInFlight = status.isModeSwitchInFlight,
            )
        }
    }
}

sealed interface PerUserAudioMixInteractionMode {
    data object ActiveMixed : PerUserAudioMixInteractionMode
    data object DirectClientOverride : PerUserAudioMixInteractionMode
    data class Disabled(val reason: DownlinkAudioDisabledReason) : PerUserAudioMixInteractionMode
}

/**
 * Pure state resolver for per-user audio-mix controls inside `UserAudioSheet`,
 * matching `docs/ui-reference/server-mixed-audio-splitout/README.md` §3.2.
 */
data class PerUserAudioMixControlState(
    val badgeKind: AudioMixBadgeKind,
    val interactionMode: PerUserAudioMixInteractionMode,
    val isSplitActive: Boolean,
    val isManualSplitPersisted: Boolean,
    val isPending: Boolean,
    val isLockedByActiveLocalFx: Boolean,
    val isAutoSplitForFx: Boolean,
    val scopedError: String?,
    val isModeSwitchInFlight: Boolean,
) {
    companion object {
        fun resolve(
            userId: String,
            override: UserAudioOverride,
            status: DownlinkAudioStatus,
            preferredMode: DownlinkAudioMode,
            isConnectedToServer: Boolean,
            serverSupportsAudioMix: Boolean,
            isInVoiceChannel: Boolean,
            isE2EEChannel: Boolean,
        ): PerUserAudioMixControlState {
            val picker = DownlinkAudioPickerState.resolve(
                preferredMode = preferredMode,
                status = status,
                isConnectedToServer = isConnectedToServer,
                serverSupportsAudioMix = serverSupportsAudioMix,
                isInVoiceChannel = isInVoiceChannel,
                isE2EEChannel = isE2EEChannel,
            )
            if (picker.disabledReason != null) {
                return PerUserAudioMixControlState(
                    badgeKind = AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX,
                    interactionMode = PerUserAudioMixInteractionMode.Disabled(picker.disabledReason),
                    isSplitActive = true,
                    isManualSplitPersisted = override.isSplit,
                    isPending = false,
                    isLockedByActiveLocalFx = false,
                    isAutoSplitForFx = false,
                    scopedError = null,
                    isModeSwitchInFlight = false,
                )
            }

            if (status.mode == DownlinkAudioMode.Mixed) {
                val isSplitActive = if (isInVoiceChannel) {
                    userId in status.splitIdentities
                } else {
                    override.isSplit || override.hasLocalFx
                }
                val isPending = isInVoiceChannel && userId in status.pendingSplitIdentities
                val isAutoSplitForFx = override.hasLocalFx
                val isLockedByActiveLocalFx = override.hasLocalFx && !override.isSplit
                return PerUserAudioMixControlState(
                    badgeKind = if (isSplitActive) {
                        AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX
                    } else {
                        AudioMixBadgeKind.SERVER_MIX
                    },
                    interactionMode = PerUserAudioMixInteractionMode.ActiveMixed,
                    isSplitActive = isSplitActive,
                    isManualSplitPersisted = override.isSplit,
                    isPending = isPending,
                    isLockedByActiveLocalFx = isLockedByActiveLocalFx,
                    isAutoSplitForFx = isAutoSplitForFx,
                    scopedError = status.failedSplitIdentities[userId],
                    isModeSwitchInFlight = status.isModeSwitchInFlight,
                )
            }

            // Non-E2EE, mixer-capable, healthy channel while user's default mode is Direct Per-User:
            // NEVER render a dead disabled toggle — keep per-user choice editable + Switch to Server Mixed CTA.
            return PerUserAudioMixControlState(
                badgeKind = AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX,
                interactionMode = PerUserAudioMixInteractionMode.DirectClientOverride,
                isSplitActive = true,
                isManualSplitPersisted = override.isSplit,
                isPending = status.isModeSwitchInFlight,
                isLockedByActiveLocalFx = false,
                isAutoSplitForFx = false,
                scopedError = null,
                isModeSwitchInFlight = status.isModeSwitchInFlight,
            )
        }
    }
}

data class DownlinkAudioStatsDisplay(
    val primaryText: String,
    val fallbackReasonText: String?,
    val isWarningReason: Boolean,
)

/**
 * Pure stats readout formatter matching `docs/ui-reference/server-mixed-audio-splitout/README.md` §3.4.
 */
object AudioMixStatsFormatter {
    fun format(
        status: DownlinkAudioStatus,
        isChinese: Boolean = false,
    ): DownlinkAudioStatsDisplay {
        if (status.mode == DownlinkAudioMode.Mixed) {
            val splitCount = status.splitCount.coerceAtLeast(0)
            val primary = if (isChinese) {
                "混音：1 条音轨（+$splitCount 拆轨）"
            } else {
                "Mixed: 1 track (+$splitCount split)"
            }
            return DownlinkAudioStatsDisplay(
                primaryText = primary,
                fallbackReasonText = null,
                isWarningReason = false,
            )
        }

        val count = status.directTrackCount.coerceAtLeast(0)
        val primary = if (isChinese) {
            "直连：$count 条音轨"
        } else if (count == 1) {
            "Direct: 1 track"
        } else {
            "Direct: $count tracks"
        }
        val (reasonText, isWarning) = when (val reason = status.reason) {
            AudioMixReason.E2EE -> (if (isChinese) "端到端加密" else "E2EE") to false
            AudioMixReason.MixerUnavailable -> (if (isChinese) "混音器不可用" else "Mixer Unavailable") to true
            AudioMixReason.ClientOverride -> (if (isChinese) "客户端覆盖" else "Client Override") to false
            AudioMixReason.Default -> null to false
            is AudioMixReason.Unknown -> reason.rawValue.takeIf { it.isNotBlank() } to false
        }
        return DownlinkAudioStatsDisplay(
            primaryText = primary,
            fallbackReasonText = reasonText,
            isWarningReason = isWarning,
        )
    }
}

/**
 * Exact localized copy (`en` / `zh-Hans`) matching `docs/ui-reference/server-mixed-audio-splitout/README.md` §4.
 */
object AudioMixCopy {
    fun downlinkAudio(zh: Boolean): String = if (zh) "下行音频" else "Downlink Audio"
    fun downlinkAudioMode(zh: Boolean): String = if (zh) "下行音频模式" else "Downlink Audio Mode"
    fun serverMixedDefault(zh: Boolean): String = if (zh) "服务端混音（默认）" else "Server Mixed (Default)"
    fun directPerUser(zh: Boolean): String = if (zh) "逐人直连" else "Direct Per-User"
    fun serverMixBadge(zh: Boolean): String = if (zh) "服务端混音" else "Server Mix"
    fun splitTrackLocalFxBadge(zh: Boolean): String = if (zh) "独立轨 · 本地音效" else "Split Track · Local FX"
    fun independentTrack(zh: Boolean): String = if (zh) "独立音轨" else "Independent Track"
    fun splitTrackAction(zh: Boolean): String = if (zh) "拆出独立轨" else "Split Track"
    fun returnToServerMixAction(zh: Boolean): String = if (zh) "回到服务端混音" else "Return to Server Mix"
    fun switchToServerMixedAction(zh: Boolean): String = if (zh) "切换至服务端混音" else "Switch to Server Mixed"
    fun perUserAudioRouting(zh: Boolean): String = if (zh) "单用户音频路由" else "Per-User Audio Routing"
    fun autoSplitForFxNote(zh: Boolean): String =
        if (zh) "已从服务端混音拆出以应用本地音效" else "Split from server mix to apply local effects"
    fun disableLocalFxHint(zh: Boolean): String =
        if (zh) "停用或移除本地音效后即可回到服务端混音。" else "Disable or remove local effects to return to Server Mix."
    fun directClientOverrideNote(zh: Boolean): String =
        if (zh) {
            "你当前的默认模式为逐人直连（全部独立音轨）。将默认模式切换为服务端混音后，未拆轨用户将合并混音。"
        } else {
            "Your default mode is Direct Per-User (all tracks independent). Switch default to Server Mixed to mix non-split users."
        }
    fun switchingDownlinkMode(zh: Boolean): String =
        if (zh) "正在切换下行模式…" else "Switching downlink mode…"
    fun mixedModeFootnote(zh: Boolean): String =
        if (zh) {
            "接收单条 48 kHz 立体声服务端混音以降低带宽与 CPU 占用；启用单用户音效时会自动拆轨。"
        } else {
            "Receives a single 48 kHz stereo server mix to reduce bandwidth and CPU. Per-user FX automatically splits that speaker out."
        }
    fun directModeFootnote(zh: Boolean): String =
        if (zh) {
            "独立订阅每位远端发言者音轨；房内实时切换无需重连。"
        } else {
            "Subscribes to each remote speaker independently. Switches live in-room without reconnecting."
        }

    fun disabledReasonFootnote(reason: DownlinkAudioDisabledReason, zh: Boolean): String = when (reason) {
        DownlinkAudioDisabledReason.E2EE -> if (zh) {
            "端到端加密频道始终使用逐人直连音频。"
        } else {
            "End-to-end encrypted channels always use Direct Per-User audio."
        }

        DownlinkAudioDisabledReason.SERVER_UNSUPPORTED -> if (zh) {
            "此服务器未启用服务端混音能力。"
        } else {
            "This server does not advertise server-side audio mixing."
        }

        DownlinkAudioDisabledReason.MIXER_UNAVAILABLE -> if (zh) {
            "服务端混音器当前不可用，已回退至逐人直连音频。"
        } else {
            "Server mixer is currently unavailable. Falling back to Direct Per-User audio."
        }
    }

    fun badgeAccessibilityDescription(kind: AudioMixBadgeKind, zh: Boolean): String =
        when (kind) {
            AudioMixBadgeKind.SERVER_MIX -> "${downlinkAudio(zh)}: ${if (zh) "服务端混音" else "Server mix"}"
            AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX ->
                "${downlinkAudio(zh)}: ${if (zh) "独立轨，本地音效" else "Split track, local effects"}"
        }
}

/**
 * Tier 3 scroll-safe route badge (`Server Mix` vs `Split Track · Local FX`).
 * Uses flat alpha fills + `0.75.dp` hairline borders only (zero AGSL/blur shaders).
 */
@Composable
fun AudioMixRouteBadge(
    kind: AudioMixBadgeKind,
    isPending: Boolean = false,
    isOnAccentBackground: Boolean = false,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberMochiReducedMotion()
    val targetForeground: Color
    val targetBackground: Color
    val targetBorderColor: Color

    if (isOnAccentBackground) {
        targetForeground = Color.White
        targetBackground = Color.White.copy(alpha = 0.22f)
        targetBorderColor = Color.White.copy(alpha = 0.42f)
    } else when (kind) {
        AudioMixBadgeKind.SERVER_MIX -> {
            targetForeground = palette.labelSecondary
            targetBackground = if (palette.isDark) {
                Color.White.copy(alpha = 0.11f)
            } else {
                palette.labelPrimary.copy(alpha = 0.08f)
            }
            targetBorderColor = if (palette.isDark) {
                Color.White.copy(alpha = 0.18f)
            } else {
                palette.labelPrimary.copy(alpha = 0.14f)
            }
        }

        AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX -> {
            targetForeground = palette.accentBlue
            targetBackground = palette.accentBlue.copy(alpha = if (palette.isDark) 0.22f else 0.14f)
            targetBorderColor = palette.accentBlue.copy(alpha = if (palette.isDark) 0.42f else 0.32f)
        }
    }

    val colorAnimSpec = MumboMotionTokens.colorSpec(
        kind = MumboMotionTokenKind.STATE_CROSSFADE,
        reducedMotion = reducedMotion,
    )
    val foreground by animateColorAsState(targetValue = targetForeground, animationSpec = colorAnimSpec, label = "audioMixBadgeFg")
    val background by animateColorAsState(targetValue = targetBackground, animationSpec = colorAnimSpec, label = "audioMixBadgeBg")
    val borderColor by animateColorAsState(targetValue = targetBorderColor, animationSpec = colorAnimSpec, label = "audioMixBadgeBorder")
    val accessibilityText = AudioMixCopy.badgeAccessibilityDescription(kind, isChinese)

    Surface(
        shape = RoundedCornerShape(50),
        color = background,
        border = BorderStroke(AudioMixUiStyle.BadgeBorderWidth, borderColor),
        modifier = modifier.semantics(mergeDescendants = true) {
            contentDescription = accessibilityText
        },
    ) {
        AnimatedContent(
            targetState = kind to isPending,
            transitionSpec = { MumboMotionTokens.stateCrossfadeContentTransform(reducedMotion) },
            label = "audioMixBadgeContent",
        ) { (currentKind, pending) ->
            val currentLabel = when (currentKind) {
                AudioMixBadgeKind.SERVER_MIX -> AudioMixCopy.serverMixBadge(isChinese)
                AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX -> AudioMixCopy.splitTrackLocalFxBadge(isChinese)
            }
            Row(
                modifier = Modifier.padding(
                    horizontal = AudioMixUiStyle.BadgeHorizontalPadding,
                    vertical = AudioMixUiStyle.BadgeVerticalPadding,
                ),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(AudioMixUiStyle.BadgeIconSpacing),
            ) {
                if (pending) {
                    CircularProgressIndicator(
                        color = foreground,
                        strokeWidth = 1.5.dp,
                        modifier = Modifier.size(11.dp),
                    )
                } else {
                    Icon(
                        imageVector = when (currentKind) {
                            AudioMixBadgeKind.SERVER_MIX -> Icons.Default.GraphicEq
                            AudioMixBadgeKind.SPLIT_TRACK_LOCAL_FX -> Icons.Default.Tune
                        },
                        contentDescription = null,
                        tint = foreground,
                        modifier = Modifier.size(12.dp),
                    )
                }
                Text(
                    text = currentLabel,
                    style = MaterialTheme.typography.labelSmall,
                    fontWeight = FontWeight.SemiBold,
                    color = foreground,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/**
 * `Downlink Audio Mode` selector section inside `AudioSettingsSheet`
 * (`docs/ui-reference/server-mixed-audio-splitout/README.md` §3.1).
 */
@Composable
fun DownlinkAudioModeCard(
    preferredMode: DownlinkAudioMode,
    downlinkAudioStatus: DownlinkAudioStatus,
    isConnectedToServer: Boolean,
    serverSupportsAudioMix: Boolean,
    isInVoiceChannel: Boolean,
    isE2EEChannel: Boolean,
    onSelectMode: (DownlinkAudioMode) -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
) {
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberMochiReducedMotion()
    val pickerState = DownlinkAudioPickerState.resolve(
        preferredMode = preferredMode,
        status = downlinkAudioStatus,
        isConnectedToServer = isConnectedToServer,
        serverSupportsAudioMix = serverSupportsAudioMix,
        isInVoiceChannel = isInVoiceChannel,
        isE2EEChannel = isE2EEChannel,
    )

    SettingsGlassGroup {
        Text(
            text = AudioMixCopy.downlinkAudioMode(isChinese),
            style = MaterialTheme.typography.bodyLarge,
            color = palette.labelPrimary,
        )
        AudioMixSegmentedControl(
            options = listOf(
                DownlinkAudioMode.Mixed to AudioMixCopy.serverMixedDefault(isChinese),
                DownlinkAudioMode.Direct to AudioMixCopy.directPerUser(isChinese),
            ),
            selected = pickerState.displayedMode,
            enabled = pickerState.isEnabled && !pickerState.isModeSwitchInFlight,
            onSelect = onSelectMode,
        )

        AnimatedVisibility(
            visible = pickerState.isModeSwitchInFlight,
            enter = MumboMotionTokens.bannerSlideEnter(fromTop = true, reducedMotion = reducedMotion),
            exit = MumboMotionTokens.bannerSlideExit(fromTop = true, reducedMotion = reducedMotion),
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                CircularProgressIndicator(
                    color = palette.accentBlue,
                    strokeWidth = 2.dp,
                    modifier = Modifier.size(14.dp),
                )
                Text(
                    text = AudioMixCopy.switchingDownlinkMode(isChinese),
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                )
            }
        }

        val disabledReason = pickerState.disabledReason
        val footnoteText = if (disabledReason != null) {
            AudioMixCopy.disabledReasonFootnote(disabledReason, isChinese)
        } else if (pickerState.displayedMode == DownlinkAudioMode.Mixed) {
            AudioMixCopy.mixedModeFootnote(isChinese)
        } else {
            AudioMixCopy.directModeFootnote(isChinese)
        }

        AnimatedContent(
            targetState = disabledReason to footnoteText,
            transitionSpec = { MumboMotionTokens.stateCrossfadeContentTransform(reducedMotion) },
            label = "audioMixModeFootnote",
        ) { (currentReason, currentFootnote) ->
            Row(
                verticalAlignment = Alignment.Top,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
                modifier = Modifier.fillMaxWidth(),
            ) {
                if (currentReason != null) {
                    Icon(
                        imageVector = if (currentReason == DownlinkAudioDisabledReason.E2EE) {
                            Icons.Default.Lock
                        } else {
                            Icons.Default.Warning
                        },
                        contentDescription = null,
                        tint = if (currentReason == DownlinkAudioDisabledReason.E2EE) {
                            palette.labelSecondary
                        } else {
                            palette.warningOrange
                        },
                        modifier = Modifier
                            .padding(top = 2.dp)
                            .size(14.dp),
                    )
                }
                Text(
                    text = currentFootnote,
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                    modifier = Modifier.weight(1f),
                )
            }
        }
    }
}

/**
 * Per-user downlink audio routing section inside `UserAudioSheet`
 * (`docs/ui-reference/server-mixed-audio-splitout/README.md` §3.2).
 */
@Composable
fun PerUserAudioMixSection(
    userId: String,
    override: UserAudioOverride,
    downlinkAudioStatus: DownlinkAudioStatus,
    preferredMode: DownlinkAudioMode,
    isConnectedToServer: Boolean,
    serverSupportsAudioMix: Boolean,
    isInVoiceChannel: Boolean,
    isE2EEChannel: Boolean,
    onSetManualSplit: (Boolean) -> Unit,
    onSwitchToServerMixed: () -> Unit,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
) {
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberMochiReducedMotion()
    val state = PerUserAudioMixControlState.resolve(
        userId = userId,
        override = override,
        status = downlinkAudioStatus,
        preferredMode = preferredMode,
        isConnectedToServer = isConnectedToServer,
        serverSupportsAudioMix = serverSupportsAudioMix,
        isInVoiceChannel = isInVoiceChannel,
        isE2EEChannel = isE2EEChannel,
    )

    SettingsGlassGroup {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = AudioMixCopy.downlinkAudio(isChinese),
                style = MaterialTheme.typography.labelLarge,
                fontWeight = FontWeight.Medium,
                color = palette.labelSecondary,
            )
            Spacer(modifier = Modifier.width(6.dp))
            AudioMixRouteBadge(
                kind = state.badgeKind,
                isPending = state.isPending,
                isChinese = isChinese,
            )
        }

        AnimatedContent(
            targetState = state.interactionMode,
            transitionSpec = { MumboMotionTokens.stateCrossfadeContentTransform(reducedMotion) },
            label = "perUserAudioMixMode",
        ) { mode ->
            Column(
                modifier = Modifier.fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                when (mode) {
                    PerUserAudioMixInteractionMode.ActiveMixed -> {
                        val buttonEnabled = !state.isPending && !state.isLockedByActiveLocalFx
                        val targetSplit = !state.isSplitActive
                        val buttonLabel = if (state.isSplitActive) {
                            AudioMixCopy.returnToServerMixAction(isChinese)
                        } else {
                            AudioMixCopy.splitTrackAction(isChinese)
                        }
                        OutlinedButton(
                            onClick = { onSetManualSplit(targetSplit) },
                            enabled = buttonEnabled,
                            shape = glassRoundedShape(14.dp),
                            border = palette.glassBorderStroke(
                                if (buttonEnabled) palette.accentBlue.copy(alpha = 0.45f) else palette.glassBorder,
                            ),
                            colors = ButtonDefaults.outlinedButtonColors(
                                contentColor = palette.accentBlue,
                                disabledContentColor = palette.labelTertiary,
                            ),
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = AudioMixUiStyle.MinTouchTargetHeight),
                        ) {
                            Icon(
                                imageVector = if (state.isSplitActive) Icons.Default.GraphicEq else Icons.Default.Tune,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                            )
                            Spacer(modifier = Modifier.width(6.dp))
                            Text(buttonLabel)
                        }

                        AnimatedVisibility(
                            visible = state.isAutoSplitForFx,
                            enter = MumboMotionTokens.bannerSlideEnter(fromTop = true, reducedMotion = reducedMotion),
                            exit = MumboMotionTokens.bannerSlideExit(fromTop = true, reducedMotion = reducedMotion),
                        ) {
                            Text(
                                text = AudioMixCopy.autoSplitForFxNote(isChinese),
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.labelSecondary,
                            )
                        }
                        AnimatedVisibility(
                            visible = state.isLockedByActiveLocalFx,
                            enter = MumboMotionTokens.bannerSlideEnter(fromTop = true, reducedMotion = reducedMotion),
                            exit = MumboMotionTokens.bannerSlideExit(fromTop = true, reducedMotion = reducedMotion),
                        ) {
                            Text(
                                text = AudioMixCopy.disableLocalFxHint(isChinese),
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.labelSecondary,
                            )
                        }

                        val activeError = state.scopedError?.takeIf { it.isNotBlank() }
                        AnimatedVisibility(
                            visible = activeError != null,
                            enter = MumboMotionTokens.bannerSlideEnter(fromTop = true, reducedMotion = reducedMotion),
                            exit = MumboMotionTokens.bannerSlideExit(fromTop = true, reducedMotion = reducedMotion),
                        ) {
                            activeError?.let { errText ->
                                Row(
                                    verticalAlignment = Alignment.Top,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    modifier = Modifier.fillMaxWidth(),
                                ) {
                                    Icon(
                                        imageVector = Icons.Default.Warning,
                                        contentDescription = null,
                                        tint = palette.warningOrange,
                                        modifier = Modifier
                                            .padding(top = 2.dp)
                                            .size(14.dp),
                                    )
                                    Text(
                                        text = errText,
                                        style = MaterialTheme.typography.bodySmall,
                                        color = palette.warningOrange,
                                        modifier = Modifier.weight(1f),
                                    )
                                }
                            }
                        }
                    }

                    PerUserAudioMixInteractionMode.DirectClientOverride -> {
                        Text(
                            text = AudioMixCopy.perUserAudioRouting(isChinese),
                            style = MaterialTheme.typography.labelMedium,
                            color = palette.labelSecondary,
                        )
                        AudioMixSegmentedControl(
                            options = listOf(
                                false to AudioMixCopy.serverMixBadge(isChinese),
                                true to AudioMixCopy.independentTrack(isChinese),
                            ),
                            selected = state.isManualSplitPersisted,
                            enabled = true,
                            onSelect = onSetManualSplit,
                        )
                        Text(
                            text = AudioMixCopy.directClientOverrideNote(isChinese),
                            style = MaterialTheme.typography.bodySmall,
                            color = palette.labelSecondary,
                        )
                        Button(
                            onClick = onSwitchToServerMixed,
                            enabled = !state.isModeSwitchInFlight,
                            shape = glassRoundedShape(14.dp),
                            colors = ButtonDefaults.buttonColors(
                                containerColor = palette.accentBlue,
                                contentColor = Color.White,
                                disabledContainerColor = palette.accentBlue.copy(alpha = 0.45f),
                                disabledContentColor = Color.White.copy(alpha = 0.75f),
                            ),
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = AudioMixUiStyle.MinTouchTargetHeight),
                        ) {
                            if (state.isModeSwitchInFlight) {
                                CircularProgressIndicator(
                                    color = Color.White,
                                    strokeWidth = 2.dp,
                                    modifier = Modifier.size(16.dp),
                                )
                            } else {
                                Icon(
                                    imageVector = Icons.Default.GraphicEq,
                                    contentDescription = null,
                                    modifier = Modifier.size(18.dp),
                                )
                            }
                            Spacer(modifier = Modifier.width(6.dp))
                            Text(AudioMixCopy.switchToServerMixedAction(isChinese))
                        }
                    }

                    is PerUserAudioMixInteractionMode.Disabled -> {
                        OutlinedButton(
                            onClick = {},
                            enabled = false,
                            shape = glassRoundedShape(14.dp),
                            border = palette.glassBorderStroke(),
                            colors = ButtonDefaults.outlinedButtonColors(
                                disabledContentColor = palette.labelTertiary,
                            ),
                            modifier = Modifier
                                .fillMaxWidth()
                                .heightIn(min = AudioMixUiStyle.MinTouchTargetHeight),
                        ) {
                            Icon(
                                imageVector = Icons.Default.Tune,
                                contentDescription = null,
                                modifier = Modifier.size(18.dp),
                            )
                            Spacer(modifier = Modifier.width(6.dp))
                            Text(AudioMixCopy.splitTrackAction(isChinese))
                        }
                        Row(
                            verticalAlignment = Alignment.Top,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            Icon(
                                imageVector = if (mode.reason == DownlinkAudioDisabledReason.E2EE) {
                                    Icons.Default.Lock
                                } else {
                                    Icons.Default.Warning
                                },
                                contentDescription = null,
                                tint = if (mode.reason == DownlinkAudioDisabledReason.E2EE) {
                                    palette.labelSecondary
                                } else {
                                    palette.warningOrange
                                },
                                modifier = Modifier
                                    .padding(top = 2.dp)
                                    .size(14.dp),
                            )
                            Text(
                                text = AudioMixCopy.disabledReasonFootnote(mode.reason, isChinese),
                                style = MaterialTheme.typography.bodySmall,
                                color = palette.labelSecondary,
                                modifier = Modifier.weight(1f),
                            )
                        }
                    }
                }
            }
        }
    }
}

/**
 * Live `Downlink Audio` telemetry row inside `ConnectionStatsSheet`
 * (`docs/ui-reference/server-mixed-audio-splitout/README.md` §3.4).
 */
@Composable
fun DownlinkAudioStatsRow(
    status: DownlinkAudioStatus,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
) {
    val palette = rememberNeoMumblePalette()
    val formatted = AudioMixStatsFormatter.format(status, isChinese = isChinese)
    val a11ySummary = if (formatted.fallbackReasonText != null) {
        "${AudioMixCopy.downlinkAudio(isChinese)}: ${formatted.primaryText}, ${formatted.fallbackReasonText}"
    } else {
        "${AudioMixCopy.downlinkAudio(isChinese)}: ${formatted.primaryText}"
    }

    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp)
            .semantics(mergeDescendants = true) {
                contentDescription = a11ySummary
            },
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = AudioMixCopy.downlinkAudio(isChinese),
            style = MaterialTheme.typography.bodyMedium,
            color = palette.labelSecondary,
        )
        Spacer(modifier = Modifier.width(12.dp))
        Column(
            horizontalAlignment = Alignment.End,
            verticalArrangement = Arrangement.spacedBy(2.dp),
        ) {
            Text(
                text = formatted.primaryText,
                style = MaterialTheme.typography.bodyMedium.copy(fontFeatureSettings = "tnum"),
                fontWeight = FontWeight.SemiBold,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            formatted.fallbackReasonText?.let { reason ->
                Text(
                    text = reason,
                    style = MaterialTheme.typography.labelSmall,
                    color = if (formatted.isWarningReason) palette.warningOrange else palette.labelSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

@Composable
private fun <T> AudioMixSegmentedControl(
    options: List<Pair<T, String>>,
    selected: T,
    enabled: Boolean,
    onSelect: (T) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberMochiReducedMotion()
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .alpha(if (enabled) 1f else 0.55f)
            .clip(CircleShape)
            .background(palette.systemGray5)
            .padding(3.dp),
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        options.forEach { (value, label) ->
            val isSelected = value == selected
            val segmentBg by animateColorAsState(
                targetValue = if (isSelected) palette.glassElevated else Color.Transparent,
                animationSpec = MumboMotionTokens.colorSpec(
                    kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
                    reducedMotion = reducedMotion,
                ),
                label = "audioMixSegmentBg",
            )
            val segmentTextColor by animateColorAsState(
                targetValue = if (isSelected) palette.labelPrimary else palette.labelSecondary,
                animationSpec = MumboMotionTokens.colorSpec(
                    kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
                    reducedMotion = reducedMotion,
                ),
                label = "audioMixSegmentText",
            )
            Box(
                modifier = Modifier
                    .weight(1f)
                    .heightIn(min = AudioMixUiStyle.MinTouchTargetHeight)
                    .clip(CircleShape)
                    .background(segmentBg)
                    .clickable(enabled = enabled) { onSelect(value) }
                    .semantics {
                        this.selected = isSelected
                        this.role = Role.RadioButton
                    }
                    .padding(horizontal = 8.dp, vertical = 8.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                    color = segmentTextColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    textAlign = TextAlign.Center,
                )
            }
        }
    }
}
