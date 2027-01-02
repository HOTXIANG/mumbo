package com.mumbo.feature.channels.ui

import android.content.Context
import android.net.Uri
import android.os.SystemClock
import android.provider.Settings
import android.view.View
import java.io.File
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.defaultMinSize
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
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.automirrored.filled.Message
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.AltRoute
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.CallEnd
import androidx.compose.material.icons.filled.Cancel
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Download
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.FiberManualRecord
import androidx.compose.material.icons.filled.Folder
import androidx.compose.material.icons.filled.Headset
import androidx.compose.material.icons.filled.HeadsetOff
import androidx.compose.material.icons.filled.HelpOutline
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Login
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.MicOff
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.filled.NetworkCheck
import androidx.compose.material.icons.filled.Notifications
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.ScreenShare
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Sensors
import androidx.compose.material.icons.filled.StopScreenShare
import androidx.compose.material.icons.filled.Tag
import androidx.compose.material.icons.filled.Tune
import androidx.compose.material.icons.filled.VolumeOff
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.outlined.FolderOpen
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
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
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.SideEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.listSaver
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.drawBehind
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Path
import androidx.compose.ui.graphics.StrokeCap
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.nestedscroll.NestedScrollConnection
import androidx.compose.ui.input.nestedscroll.NestedScrollSource
import androidx.compose.ui.input.nestedscroll.nestedScroll
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.semantics.stateDescription
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.TextUnit
import androidx.compose.ui.unit.Velocity
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.viewinterop.AndroidView
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.AuthSessionRequest
import com.mumbo.core.network.Channel
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.network.FlatChannelRow
import com.mumbo.core.network.LiveStreamPreset
import com.mumbo.core.network.MediaNodeCapability
import com.mumbo.core.network.MediaNodeHealthStatus
import com.mumbo.core.network.MediaNodeSummary
import com.mumbo.core.network.OriginalDownloadState
import com.mumbo.core.network.UpdateChannel
import com.mumbo.core.network.UserProfile
import com.mumbo.core.voice.ScreenSharePreset
import com.mumbo.core.voice.TalkingState
import com.mumbo.core.voice.VoiceConnectionState
import com.mumbo.core.voice.VoiceParticipant
import ui.feice.mochi.effect.glass.LocalMochiBackdrop
import ui.feice.mochi.effect.glass.mochiBackdropSource
import ui.feice.mochi.effect.glass.rememberMochiBackdrop
import com.mumbo.feature.channels.ChannelListContentType
import com.mumbo.feature.channels.ChannelSessionUiState
import com.mumbo.feature.channels.ChannelSwitchUiState
import com.mumbo.feature.channels.ChannelTab
import com.mumbo.feature.channels.ChatHistoryWindowState
import com.mumbo.feature.channels.FeedbackAction
import com.mumbo.feature.channels.FeedbackMessage
import com.mumbo.feature.channels.GoLiveTab
import com.mumbo.feature.channels.LocalInputMonitorState
import com.mumbo.feature.channels.ReadReceiptPolicy
import com.mumbo.feature.channels.ResolvedAccountSummary
import com.mumbo.feature.channels.SidebarSearchState
import com.mumbo.feature.channels.SpeakingState
import com.mumbo.feature.channels.ToolbarControlSlot
import com.mumbo.feature.channels.TransmitMode
import com.mumbo.feature.channels.UserAudioOverride
import com.mumbo.feature.channels.VadDetectionMode
import com.mumbo.feature.channels.channelRowContentType
import com.mumbo.feature.channels.conversationScrollStateKey
import com.mumbo.feature.channels.precomputeParentChannelIds
import com.mumbo.feature.channels.resolveToolbarControlOrder
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.map
import kotlin.math.abs
import kotlin.math.roundToInt

private class SplitLayoutRef(var isSplit: Boolean)

/**
 * ACL-derived lock state matching Apple `MumboChannelLockState`.
 * Missing permissions (`myPermissions == null`) stay enterable to prevent false lockouts,
 * and `restricted` (`enter == false`) takes precedence over `hasPassword`.
 */
enum class ChannelLockState {
    OPEN,
    PASSWORD_PROTECTED,
    RESTRICTED,
}

/**
 * Pure sidebar display and interaction classification derived from ACL permissions and tree shape.
 * Matches Apple `MumboChannelPresentationKind` (`docs/ui-reference/channel-tree-categories/README.md`).
 */
enum class ChannelPresentationKind {
    /** Enterable channel without a password (`lockState == OPEN`). */
    CHANNEL,

    /** Enterable channel requiring a password (`lockState == PASSWORD_PROTECTED`). */
    PASSWORD_CHANNEL,

    /** Non-enterable parent node (`enter == false && hasChildren`), rendered as a category folder. */
    CATEGORY_FOLDER,

    /** Non-enterable leaf node (`enter == false && !hasChildren`), rendered as restricted. */
    RESTRICTED_CHANNEL,
    ;

    val isEnterable: Boolean
        get() = when (this) {
            CHANNEL, PASSWORD_CHANNEL -> true
            CATEGORY_FOLDER, RESTRICTED_CHANNEL -> false
        }

    val isCategoryFolder: Boolean
        get() = this == CATEGORY_FOLDER

    val showsJoinAction: Boolean
        get() = isEnterable

    val accessibilityLabel: String
        get() = when (this) {
            CHANNEL -> "Channel"
            PASSWORD_CHANNEL -> "Password-protected channel"
            CATEGORY_FOLDER -> "Category folder"
            RESTRICTED_CHANNEL -> "Restricted channel"
        }
}

enum class ChannelLeadingIconKind {
    HASH,
    FOLDER_OPEN,
    FOLDER_CLOSED,
    LOCK_SLASH,
}

enum class ChannelRowTapAction {
    SELECT,
    SELECT_AND_JOIN,
    TOGGLE_COLLAPSE,
}

data class ChannelRowTapDecision(
    val action: ChannelRowTapAction,
    val nextLastTapUptimeMs: Long,
)

/**
 * Evaluates effective lock state from `channel.myPermissions?.enter` and `channel.hasPassword`.
 * Missing permissions (`myPermissions == null`) remain enterable.
 */
fun resolveChannelLockState(channel: Channel): ChannelLockState = when {
    channel.myPermissions?.enter == false -> ChannelLockState.RESTRICTED
    channel.hasPassword -> ChannelLockState.PASSWORD_PROTECTED
    else -> ChannelLockState.OPEN
}

/**
 * Classifies a channel row into one of the 4 canonical Apple-benchmark presentation roles.
 */
fun resolveChannelPresentationKind(
    channel: Channel,
    hasChildren: Boolean,
): ChannelPresentationKind = when (resolveChannelLockState(channel)) {
    ChannelLockState.RESTRICTED -> if (hasChildren) {
        ChannelPresentationKind.CATEGORY_FOLDER
    } else {
        ChannelPresentationKind.RESTRICTED_CHANNEL
    }
    ChannelLockState.PASSWORD_PROTECTED -> ChannelPresentationKind.PASSWORD_CHANNEL
    ChannelLockState.OPEN -> ChannelPresentationKind.CHANNEL
}

/**
 * Canonical visual and interaction tokens for Android channel tree rows across all 4 states.
 * Faithful native Compose replication of Apple `MumboChannelRowPresentation`.
 */
data class ChannelRowPresentation(
    val kind: ChannelPresentationKind,
    val isCollapsed: Boolean = false,
    val leadingIconKind: ChannelLeadingIconKind,
    val leadingIconSizeDeltaDp: Float,
    val leadingIconAlpha: Float,
    val chevronAlpha: Float,
    val titleFontSizeDeltaSp: Float,
    val titleFontWeight: FontWeight,
    val usesSecondaryTitle: Boolean,
    val usesCardSurfaceWhenUnselected: Boolean,
    val showsTrailingPasswordBadge: Boolean,
    val showsTrailingRestrictedBadge: Boolean,
    val showsJoinMenuAction: Boolean,
    val restingRowAlpha: Float,
    val topPaddingDp: Float,
) {
    companion object {
        const val DEFAULT_DOUBLE_CLICK_INTERVAL_MS: Long = 350L

        fun resolve(
            kind: ChannelPresentationKind,
            isCollapsed: Boolean = false,
        ): ChannelRowPresentation = when (kind) {
            ChannelPresentationKind.CHANNEL -> ChannelRowPresentation(
                kind = ChannelPresentationKind.CHANNEL,
                isCollapsed = isCollapsed,
                leadingIconKind = ChannelLeadingIconKind.HASH,
                leadingIconSizeDeltaDp = 0f,
                leadingIconAlpha = 1.0f,
                chevronAlpha = 1.0f,
                titleFontSizeDeltaSp = 0f,
                titleFontWeight = FontWeight.Medium,
                usesSecondaryTitle = false,
                usesCardSurfaceWhenUnselected = true,
                showsTrailingPasswordBadge = false,
                showsTrailingRestrictedBadge = false,
                showsJoinMenuAction = true,
                restingRowAlpha = 1.0f,
                topPaddingDp = 0f,
            )

            ChannelPresentationKind.PASSWORD_CHANNEL -> ChannelRowPresentation(
                kind = ChannelPresentationKind.PASSWORD_CHANNEL,
                isCollapsed = isCollapsed,
                leadingIconKind = ChannelLeadingIconKind.HASH,
                leadingIconSizeDeltaDp = 0f,
                leadingIconAlpha = 1.0f,
                chevronAlpha = 1.0f,
                titleFontSizeDeltaSp = 0f,
                titleFontWeight = FontWeight.Medium,
                usesSecondaryTitle = false,
                usesCardSurfaceWhenUnselected = true,
                showsTrailingPasswordBadge = true,
                showsTrailingRestrictedBadge = false,
                showsJoinMenuAction = true,
                restingRowAlpha = 1.0f,
                topPaddingDp = 0f,
            )

            ChannelPresentationKind.CATEGORY_FOLDER -> ChannelRowPresentation(
                kind = ChannelPresentationKind.CATEGORY_FOLDER,
                isCollapsed = isCollapsed,
                leadingIconKind = if (isCollapsed) {
                    ChannelLeadingIconKind.FOLDER_CLOSED
                } else {
                    ChannelLeadingIconKind.FOLDER_OPEN
                },
                leadingIconSizeDeltaDp = -0.5f,
                leadingIconAlpha = 0.88f,
                chevronAlpha = 0.85f,
                titleFontSizeDeltaSp = -0.5f,
                titleFontWeight = FontWeight.SemiBold,
                usesSecondaryTitle = true,
                usesCardSurfaceWhenUnselected = false,
                showsTrailingPasswordBadge = false,
                showsTrailingRestrictedBadge = false,
                showsJoinMenuAction = false,
                restingRowAlpha = 1.0f,
                topPaddingDp = 2f,
            )

            ChannelPresentationKind.RESTRICTED_CHANNEL -> ChannelRowPresentation(
                kind = ChannelPresentationKind.RESTRICTED_CHANNEL,
                isCollapsed = isCollapsed,
                leadingIconKind = ChannelLeadingIconKind.LOCK_SLASH,
                leadingIconSizeDeltaDp = -0.5f,
                leadingIconAlpha = 0.76f,
                chevronAlpha = 1.0f,
                titleFontSizeDeltaSp = 0f,
                titleFontWeight = FontWeight.Normal,
                usesSecondaryTitle = true,
                usesCardSurfaceWhenUnselected = false,
                showsTrailingPasswordBadge = false,
                showsTrailingRestrictedBadge = false,
                showsJoinMenuAction = false,
                restingRowAlpha = 0.78f,
                topPaddingDp = 0f,
            )
        }

        fun resolve(
            channel: Channel,
            hasChildren: Boolean,
            isCollapsed: Boolean = false,
        ): ChannelRowPresentation = resolve(
            kind = resolveChannelPresentationKind(channel = channel, hasChildren = hasChildren),
            isCollapsed = isCollapsed,
        )

        /**
         * Resolves pointer tap gating mirroring Apple `MumboChannelRowPresentation.resolveTap`.
         * Category folders toggle collapse and never join; restricted leaves only select and never join.
         */
        fun resolveTap(
            kind: ChannelPresentationKind,
            lastTapUptimeMs: Long,
            nowUptimeMs: Long,
            doubleClickIntervalMs: Long = DEFAULT_DOUBLE_CLICK_INTERVAL_MS,
        ): ChannelRowTapDecision = when (kind) {
            ChannelPresentationKind.CATEGORY_FOLDER -> ChannelRowTapDecision(
                action = ChannelRowTapAction.TOGGLE_COLLAPSE,
                nextLastTapUptimeMs = 0L,
            )

            ChannelPresentationKind.RESTRICTED_CHANNEL -> ChannelRowTapDecision(
                action = ChannelRowTapAction.SELECT,
                nextLastTapUptimeMs = 0L,
            )

            ChannelPresentationKind.CHANNEL,
            ChannelPresentationKind.PASSWORD_CHANNEL,
            -> if (lastTapUptimeMs > 0L && (nowUptimeMs - lastTapUptimeMs) <= doubleClickIntervalMs) {
                ChannelRowTapDecision(
                    action = ChannelRowTapAction.SELECT_AND_JOIN,
                    nextLastTapUptimeMs = 0L,
                )
            } else {
                ChannelRowTapDecision(
                    action = ChannelRowTapAction.SELECT,
                    nextLastTapUptimeMs = nowUptimeMs,
                )
            }
        }
    }
}

/**
 * Removes descendants of collapsed channels from a pre-order flattened channel tree.
 * While searching (`isSearching == true`), all matching rows remain visible.
 */
fun filterCollapsedChannelRows(
    rows: List<FlatChannelRow>,
    collapsedChannelIds: Set<String>,
    isSearching: Boolean = false,
): List<FlatChannelRow> {
    if (isSearching || collapsedChannelIds.isEmpty()) return rows
    val visible = ArrayList<FlatChannelRow>(rows.size)
    var collapsedDepth: Int? = null
    for (row in rows) {
        if (collapsedDepth != null) {
            if (row.depth > collapsedDepth) {
                continue
            }
            collapsedDepth = null
        }
        visible.add(row)
        if (row.channel.id in collapsedChannelIds) {
            collapsedDepth = row.depth
        }
    }
    return visible
}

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
    onOpenGoLive: () -> Unit = {},
    onCloseGoLive: () -> Unit = {},
    onGoLiveTabChange: (GoLiveTab) -> Unit = {},
    onScreenSharePresetChange: (ScreenSharePreset) -> Unit = {},
    onRequestScreenShare: () -> Unit = onToggleScreenShare,
    onStopScreenShare: () -> Unit = onToggleScreenShare,
    onCreateWhipIngress: (title: String?, preset: LiveStreamPreset, password: String?) -> Unit = { _, _, _ -> },
    onResetWhipIngress: (title: String?, preset: LiveStreamPreset, password: String?) -> Unit = { _, _, _ -> },
    onStopWhipIngress: () -> Unit = {},
    onWhipStreamKeyCopied: () -> Unit = {},
    onWatchStream: (String) -> Unit = {},
    onWatchChannelStream: ((channelId: String, streamId: String?) -> Unit)? = null,
    onStopWatchingStream: (String) -> Unit = {},
    onStreamVolumeChange: (String, Float) -> Unit = { _, _ -> },
    onStreamMuteChange: (String, Boolean) -> Unit = { _, _ -> },
    videoContent: (@Composable (trackSid: String, modifier: Modifier) -> Unit)? = null,
    createVideoRendererView: ((Context) -> View?)? = null,
    bindVideoRenderer: ((trackSid: String, rendererView: View) -> (() -> Unit)?)? = null,
    releaseVideoRendererView: ((View) -> Unit)? = null,
    onSelectTab: (ChannelTab) -> Unit = {},
    onSendChatMessage: (String) -> Unit = {},
    onPickImages: () -> Unit = {},
    onPickFile: () -> Unit = onPickImages,
    onTakePhoto: () -> Unit = {},
    onPrefetchOriginal: (suspend (attachmentId: String) -> ByteArray?)? = null,
    originalStatesById: Map<String, OriginalDownloadState> = emptyMap(),
    onEnqueueEagerOriginals: ((List<String>) -> Unit)? = null,
    onEnqueueOriginal: ((String) -> Unit)? = null,
    onRetryOriginal: ((String) -> Unit)? = null,
    loadLiveVideoFile: (suspend (attachmentId: String) -> File?)? = null,
    onAttachmentExpired: ((String) -> Unit)? = null,
    onLocalInputMonitorEnabledChange: (Boolean) -> Unit = {},
    localInputMonitorFlow: StateFlow<LocalInputMonitorState>? = null,
    speakingStateFlow: StateFlow<SpeakingState>? = null,
    serverRttMsFlow: StateFlow<Long?>? = null,
    channelSwitchStateFlow: StateFlow<ChannelSwitchUiState>? = null,
    onPasteImage: ((Uri) -> Unit)? = null,
    onPasteError: ((String) -> Unit)? = null,
    onRemovePendingAttachment: (String) -> Unit = {},
    onRetryPendingAttachment: (String) -> Unit = {},
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)? = null,
    loadUserProfile: (suspend (userId: String) -> UserProfile)? = null,
    loadUserAvatar: (suspend (userId: String) -> ByteArray?)? = null,
    onDismissFeedback: () -> Unit = {},
    onVadModeChange: (VadDetectionMode) -> Unit = {},
    onVadThresholdsChange: (Float, Float) -> Unit = { _, _ -> },
    onSilenceHoldChange: (Int) -> Unit = {},
    onMicVolumeChange: (Float) -> Unit = {},
    onStereoInputChange: (Boolean) -> Unit = {},
    onDownlinkAudioModeChange: (DownlinkAudioMode) -> Unit = {},
    onUserVolumeChange: (userId: String, volume: Float) -> Unit = { _, _ -> },
    onUserLocalMuteChange: (userId: String, muted: Boolean) -> Unit = { _, _ -> },
    onUserSplitTrackChange: (userId: String, split: Boolean) -> Unit = { _, _ -> },
    onResetUserAudio: (userId: String) -> Unit = {},
    onRetryChannelSwitch: () -> Unit = {},
    onDismissChannelSwitch: () -> Unit = {},
    onMoveParticipant: (sourceChannelId: String, targetChannelId: String, identity: String) -> Unit = { _, _, _ -> },
    onSubmitMovePassword: (String) -> Unit = {},
    onDismissMovePasswordPrompt: () -> Unit = {},
    onReportLatestRead: () -> Unit = {},
    onSendChatMessageWithMentions: ((body: String, mentionIdentities: List<String>, mentionAll: Boolean) -> Unit)? = null,
    onSendChatMessageWithReply: ((body: String, mentionIdentities: List<String>, mentionAll: Boolean, replyToId: String?) -> Unit)? = null,
    onOpenDirectConversation: ((peerIdentity: String, displayName: String?) -> Unit)? = null,
    onCloseDirectConversation: (() -> Unit)? = null,
    onSendDirectMessage: ((body: String, mentionIdentities: List<String>) -> Unit)? = null,
    onSendDirectMessageWithReply: ((body: String, mentionIdentities: List<String>, replyToId: String?) -> Unit)? = null,
    onEditChatMessage: ((channelId: String, messageId: String, body: String, mentionIdentities: List<String>, mentionAll: Boolean, onResult: (success: Boolean, isDeletedConflict: Boolean) -> Unit) -> Unit)? = null,
    onEditDirectMessage: ((peerIdentity: String, messageId: String, body: String, mentionIdentities: List<String>, onResult: (success: Boolean, isDeletedConflict: Boolean) -> Unit) -> Unit)? = null,
    onToggleChannelMessageReaction: ((channelId: String, messageId: String, emoji: String) -> Unit)? = null,
    onToggleDirectMessageReaction: ((peerIdentity: String, messageId: String, emoji: String) -> Unit)? = null,
    onDeleteChannelMessage: ((channelId: String, messageId: String) -> Unit)? = null,
    onDeleteDirectMessage: ((peerIdentity: String, messageId: String) -> Unit)? = null,
    onToggleDmSectionExpanded: (() -> Unit)? = null,
    onSetNotifyChatMention: ((Boolean) -> Unit)? = null,
    onToggleIgnoreUser: ((String) -> Unit)? = null,
    onComposerTypingChanged: ((text: String, isDirect: Boolean, targetId: String?, isFocused: Boolean) -> Unit)? = null,
    onComposerTypingStopped: (() -> Unit)? = null,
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
    onRetrySplitStream: () -> Unit = {},
    onCreateChannelWithNodes: ((parentId: String, name: String, description: String, voiceNodeId: String?, streamNodeId: String?) -> Unit)? = null,
    onOpenAccountAuth: () -> Unit = {},
    onDismissAccountAuth: () -> Unit = {},
    onClearAccountAuthError: () -> Unit = {},
    onSubmitAccountAuth: (AuthSessionRequest) -> Unit = {},
    onSubmitAccountAuthWithOptions: ((AuthSessionRequest, rememberPassword: Boolean?) -> Unit)? = null,
    onSignOutAccount: () -> Unit = {},
    onFeedbackAction: (FeedbackAction) -> Unit = {},
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val haptics = LocalHapticFeedback.current
    val density = LocalDensity.current
    val reducedMotion = rememberReducedMotionEnabled()

    var showCreateDialog by remember { mutableStateOf(false) }
    var showAudioSettings by remember { mutableStateOf(false) }
    var showNotificationSettings by remember { mutableStateOf(false) }
    var showNewDmSheet by remember { mutableStateOf(false) }
    var showStatsSheet by remember { mutableStateOf(false) }
    var showMoreMenu by remember { mutableStateOf(false) }
    var selectedUserForAudio by remember { mutableStateOf<VoiceParticipant?>(null) }
    var inspectedMessageId by remember { mutableStateOf<String?>(null) }
    var inspectedProfile by remember { mutableStateOf<ProfileInspectorTarget?>(null) }
    var collapsedChannelIds by rememberSaveable(
        stateSaver = listSaver<Set<String>, String>(
            save = { it.toList() },
            restore = { it.toSet() },
        ),
    ) {
        mutableStateOf(emptySet<String>())
    }
    val onToggleCollapseChannel: (String) -> Unit = { channelId ->
        collapsedChannelIds = if (channelId in collapsedChannelIds) {
            collapsedChannelIds - channelId
        } else {
            collapsedChannelIds + channelId
        }
    }
    val splitLayoutRef = remember { SplitLayoutRef(false) }

    val activeChatChannelId = state.currentChatChannelId
    val activeDirectPeerId = state.activeDirectPeer?.trim()?.takeIf { it.isNotEmpty() }
    val isViewingDm = activeDirectPeerId != null
    val activeDirectPeerName = activeDirectPeerId?.let { state.resolvedDirectPeerDisplayName(it) }
    val chatChannelName = state.activeChannel?.name
        ?: state.selectedChannel?.name
        ?: state.serverInfo?.name
        ?: "Lobby"
    val channelListState = rememberSaveable(saver = LazyListState.Saver) { LazyListState() }
    val chatViewKey = remember(isViewingDm, activeDirectPeerId, activeChatChannelId, chatChannelName) {
        conversationScrollStateKey(
            isDirectChat = isViewingDm,
            directPeerIdentity = activeDirectPeerId,
            channelId = activeChatChannelId,
            channelName = chatChannelName,
        )
    }
    val chatListState = rememberSaveable(chatViewKey, saver = LazyListState.Saver) { LazyListState() }
    // Kept next to the scroll position: a saved row index is only valid for the same history window.
    val chatHistoryWindow = rememberSaveable(chatViewKey, saver = ChatHistoryWindowState.Saver) {
        ChatHistoryWindowState()
    }
    val activeDirectConv = activeDirectPeerId?.let { peerId ->
        state.directConversations.firstOrNull { it.peerIdentity == peerId }
    }
    val localIdentity = state.effectiveLocalIdentity
    val watermarkReadersByMsg = remember(
        activeChatChannelId,
        state.chatMessagesByChannel,
        state.channelReadCursorsByChannel,
        state.presenceParticipants,
        state.voiceParticipants,
        state.effectiveLocalIdentity,
    ) {
        activeChatChannelId?.let { state.watermarkReadersByMessage(it) }.orEmpty()
    }
    val mentionCandidates = remember(
        isViewingDm,
        activeChatChannelId,
        activeDirectPeerId,
        state.presenceParticipants,
        state.voiceParticipants,
        state.chatMessagesByChannel,
        state.directMessagesByPeer,
        state.ignoredIdentities,
        state.effectiveLocalIdentity,
    ) {
        state.buildMentionCandidates(
            isDirectMessage = isViewingDm,
            channelId = activeChatChannelId,
        )
    }

    // Dismiss any open Reader Inspector or profile sheet when switching rooms/DM peers.
    LaunchedEffect(activeChatChannelId, activeDirectPeerId) {
        inspectedMessageId = null
        inspectedProfile = null
    }

    // Ensure PTT mic is released immediately whenever leaving PTT mode or channel.
    LaunchedEffect(state.activeChannelId, state.transmitMode) {
        if (state.activeChannelId == null || state.transmitMode != TransmitMode.PTT) {
            onPttPressedChange(false)
        }
    }

    val resolvedVideoContent: (@Composable (String, Modifier) -> Unit)? = videoContent
        ?: if (createVideoRendererView != null && bindVideoRenderer != null) {
            { trackSid, videoModifier ->
                LiveKitVideoSurface(
                    trackSid = trackSid,
                    createView = createVideoRendererView,
                    bindView = bindVideoRenderer,
                    releaseView = releaseVideoRendererView,
                    modifier = videoModifier,
                )
            }
        } else {
            null
        }

    BoxWithConstraints(
        modifier = modifier
            .fillMaxSize()
            .background(palette.background)
            .statusBarsPadding()
            .navigationBarsPadding(),
    ) {
        val containerMaxWidth = maxWidth
        val isSplitLayout = NeoMumbleTokens.resolveSplitLayout(
            widthDp = containerMaxWidth.value,
            currentlySplit = splitLayoutRef.isSplit,
        )
        SideEffect {
            splitLayoutRef.isSplit = isSplitLayout
        }
        val metrics = NeoMumbleTokens.metricsFor(isSplitLayout)
        val parentWidthPx = with(density) { containerMaxWidth.toPx() }
        val parentHeightPx = with(density) { maxHeight.toPx() }
        val chromeBackdrop = rememberMochiBackdrop(background = palette.background)

        CompositionLocalProvider(LocalMochiBackdrop provides chromeBackdrop) {
            Column(modifier = Modifier.fillMaxSize()) {
                // NeoMumble top glass capsule toolbar (sibling outside mochiBackdropSource)
                NeoChannelTopBar(
                serverName = state.serverInfo?.name ?: state.activeBookmark?.name ?: "Channels",
                connectionState = state.connectionState,
                channelCount = state.channels.size,
                serverRttMsFlow = serverRttMsFlow,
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
                onOpenNotifications = { showNotificationSettings = true },
                onOpenStats = { showStatsSheet = true },
                onOpenUpdates = onOpenUpdateSheet,
                onOpenGoLive = onOpenGoLive,
                activeAuthAccount = state.activeAuthAccount,
                isAuthSessionLocked = state.isAuthSessionLocked,
                onOpenAccountAuth = onOpenAccountAuth,
                onSignOutAccount = onSignOutAccount,
            )

            var lastMandatoryVersion by remember { mutableStateOf("") }
            state.updateState.mandatoryNoticeVersion?.let { lastMandatoryVersion = it }
            AnimatedVisibility(
                visible = state.updateState.mandatoryNoticeVersion != null,
                enter = MumboMotionTokens.bannerSlideEnter(fromTop = true, reducedMotion = reducedMotion),
                exit = MumboMotionTokens.bannerSlideExit(fromTop = true, reducedMotion = reducedMotion),
            ) {
                MandatoryUpdateBanner(
                    version = state.updateState.mandatoryNoticeVersion ?: lastMandatoryVersion,
                    minSupportedVersion = state.updateState.mandatoryMinSupportedVersion,
                    isVoiceActive = state.connectionState is VoiceConnectionState.Connected,
                    onViewUpdate = onOpenUpdateSheet,
                )
            }

            // Apple-benchmark hairline progress indicator + translucent phase status capsule
            ChannelSwitchTransitionBanner(
                channelSwitchStateFlow = channelSwitchStateFlow,
                reducedMotion = reducedMotion,
                horizontalPadding = metrics.paneHorizontalPadding,
                onRetry = onRetryChannelSwitch,
                onDismiss = onDismissChannelSwitch,
            )

            AnimatedVisibility(
                visible = state.isRecording,
                enter = MumboMotionTokens.bannerSlideEnter(fromTop = true, reducedMotion = reducedMotion),
                exit = MumboMotionTokens.bannerSlideExit(fromTop = true, reducedMotion = reducedMotion),
            ) {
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

            var lastFeedback by remember { mutableStateOf<FeedbackMessage?>(null) }
            if (state.feedback != null) {
                lastFeedback = state.feedback
            }
            AnimatedVisibility(
                visible = state.feedback != null,
                enter = MumboMotionTokens.bannerSlideEnter(fromTop = true, reducedMotion = reducedMotion),
                exit = MumboMotionTokens.bannerSlideExit(fromTop = true, reducedMotion = reducedMotion),
            ) {
                (state.feedback ?: lastFeedback)?.let { feedback ->
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(horizontal = metrics.paneHorizontalPadding, vertical = 4.dp),
                        contentAlignment = Alignment.Center,
                    ) {
                        GlassToastBanner(
                            feedback = feedback,
                            onDismiss = onDismissFeedback,
                            onAction = onFeedbackAction,
                        )
                    }
                }
            }

            if (isSplitLayout) {
                // iPad / tablet side-by-side split-view (`ipad-channels-messages-split-{light,dark}.png`)
                // Enforces minimum sidebar width of 240.dp matching Apple's navigationSplitViewColumnWidth(min: 240, max: 400).
                val sidebarWidth = (containerMaxWidth * 0.42f).coerceIn(
                    NeoMumbleTokens.SidebarMinWidth,
                    NeoMumbleTokens.SidebarMaxWidth,
                )
                Row(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .mochiBackdropSource(chromeBackdrop),
                ) {
                    ChannelListPane(
                        state = state,
                        metrics = metrics,
                        bottomPadding = 96.dp,
                        listState = channelListState,
                        collapsedChannelIds = collapsedChannelIds,
                        onToggleCollapseChannel = onToggleCollapseChannel,
                        speakingStateFlow = speakingStateFlow,
                        channelSwitchStateFlow = channelSwitchStateFlow,
                        onSearchQueryChange = onSearchQueryChange,
                        onJoinChannel = onRequestJoinChannel,
                        onDeleteChannel = onDeleteChannel,
                        onOpenGoLive = onOpenGoLive,
                        onWatchChannelStream = { channel ->
                            val firstStream = state.liveStreamsByChannel[channel.id]
                                ?.firstOrNull { it.isActive }
                            if (firstStream != null) {
                                if (onWatchChannelStream != null) {
                                    onWatchChannelStream(channel.id, firstStream.streamId)
                                } else {
                                    onWatchStream(firstStream.streamId)
                                }
                            }
                        },
                        onTapParticipant = { selectedUserForAudio = it },
                        onToggleDmSection = { onToggleDmSectionExpanded?.invoke() },
                        onOpenNewDm = { showNewDmSheet = true },
                        onOpenDmConversation = { peerId, displayName ->
                            onOpenDirectConversation?.invoke(peerId, displayName)
                        },
                        onToggleIgnoreUser = onToggleIgnoreUser,
                        onOpenAccountAuth = onOpenAccountAuth,
                        onSignOutAccount = onSignOutAccount,
                        onBackToServers = onBack,
                        modifier = Modifier
                            .width(sidebarWidth)
                            .fillMaxHeight(),
                    )
                    Box(
                        modifier = Modifier
                            .width(1.dp)
                            .fillMaxHeight()
                            .background(palette.glassBorder),
                    )
                    Column(
                        modifier = Modifier
                            .weight(1f)
                            .fillMaxHeight(),
                    ) {
                        LiveStageView(
                            channelName = chatChannelName,
                            streams = state.currentChannelLiveStreams,
                            liveVideoTracks = state.liveVideoTracks,
                            videoQoSByTrackSid = state.videoQoSByTrackSid,
                            watchedStreamId = state.watchedStreamId,
                            subscribedStreamIds = state.subscribedStreamIds,
                            streamAudioOverrideLookup = { state.streamAudioOverride(it) },
                            isGlobalDeafened = state.isDeafened,
                            reducedMotion = reducedMotion,
                            onWatchStream = onWatchStream,
                            onStopWatchingStream = onStopWatchingStream,
                            onStreamVolumeChange = onStreamVolumeChange,
                            onStreamMuteChange = onStreamMuteChange,
                            videoContent = resolvedVideoContent,
                            voiceNodeBadgeLabel = state.activeVoiceNodeBadgeLabel,
                            splitNodeBadgeLabel = state.activeSplitNodeBadgeLabel,
                            splitStreamErrorMessage = state.splitStreamError,
                            onRetrySplitStream = onRetrySplitStream,
                        )
                        val dmMessages = if (isViewingDm) state.activeDirectMessages else state.currentChatMessages
                        val dmPeerReceipt = activeDirectPeerId?.let { state.directPeerReceiptsByPeer[it] }
                        RoomChatPane(
                            channelName = if (isViewingDm) (activeDirectPeerName ?: activeDirectPeerId.orEmpty()) else chatChannelName,
                            messages = dmMessages,
                            listState = chatListState,
                            historyWindow = chatHistoryWindow,
                            conversationKey = chatViewKey,
                            typingEntries = state.activeTypingEntries(
                                channelId = activeChatChannelId,
                                directPeerIdentity = activeDirectPeerId,
                            ),
                            typingTargetId = if (isViewingDm) activeDirectPeerId else activeChatChannelId,
                            onComposerTypingChanged = onComposerTypingChanged,
                            onComposerTypingStopped = onComposerTypingStopped,
                            onSendMessage = { body ->
                                if (isViewingDm) {
                                    onSendDirectMessage?.invoke(body, emptyList())
                                } else {
                                    onSendChatMessage(body)
                                }
                            },
                            onSendMessageWithMentions = { body, mentions, mentionAll ->
                                if (isViewingDm) {
                                    onSendDirectMessage?.invoke(body, mentions)
                                } else {
                                    val handler = onSendChatMessageWithMentions
                                    if (handler != null) {
                                        handler(body, mentions, mentionAll)
                                    } else {
                                        onSendChatMessage(body)
                                    }
                                }
                            },
                            onSendMessageWithMentionsAndReply = { body, mentions, mentionAll, replyToId ->
                                if (isViewingDm) {
                                    val replyHandler = onSendDirectMessageWithReply
                                    if (replyHandler != null) {
                                        replyHandler(body, mentions, replyToId)
                                    } else {
                                        onSendDirectMessage?.invoke(body, mentions)
                                    }
                                } else {
                                    val replyHandler = onSendChatMessageWithReply
                                    val mentionHandler = onSendChatMessageWithMentions
                                    when {
                                        replyHandler != null -> replyHandler(body, mentions, mentionAll, replyToId)
                                        mentionHandler != null -> mentionHandler(body, mentions, mentionAll)
                                        else -> onSendChatMessage(body)
                                    }
                                }
                            },
                            onEditMessage = if (onEditChatMessage != null && activeChatChannelId != null) {
                                { messageId, body, mentions, mentionAll, onResult ->
                                    onEditChatMessage(activeChatChannelId, messageId, body, mentions, mentionAll, onResult)
                                }
                            } else {
                                null
                            },
                            onEditDirectMessage = if (onEditDirectMessage != null && activeDirectPeerId != null) {
                                { messageId, body, mentions, onResult ->
                                    onEditDirectMessage(activeDirectPeerId, messageId, body, mentions, onResult)
                                }
                            } else {
                                null
                            },
                            onToggleReaction = if (isViewingDm) {
                                if (onToggleDirectMessageReaction != null && activeDirectPeerId != null) {
                                    { messageId, emoji ->
                                        onToggleDirectMessageReaction(activeDirectPeerId, messageId, emoji)
                                    }
                                } else {
                                    null
                                }
                            } else {
                                if (onToggleChannelMessageReaction != null && activeChatChannelId != null) {
                                    { messageId, emoji ->
                                        onToggleChannelMessageReaction(activeChatChannelId, messageId, emoji)
                                    }
                                } else {
                                    null
                                }
                            },
                            onDeleteMessage = if (isViewingDm) {
                                if (onDeleteDirectMessage != null && activeDirectPeerId != null) {
                                    { messageId -> onDeleteDirectMessage(activeDirectPeerId, messageId) }
                                } else {
                                    null
                                }
                            } else {
                                if (onDeleteChannelMessage != null && activeChatChannelId != null) {
                                    { messageId -> onDeleteChannelMessage(activeChatChannelId, messageId) }
                                } else {
                                    null
                                }
                            },
                            canManageMessages = !isViewingDm && state.canManageCurrentChannelMessages,
                            bottomInsetForTabs = false,
                            pendingAttachments = state.pendingAttachments,
                            attachmentMetadataById = state.attachmentMetadataById,
                            onPickImages = onPickImages,
                            onPickFile = onPickFile,
                            onTakePhoto = onTakePhoto,
                            onOpenGoLive = onOpenGoLive,
                            onOpenStreams = {
                                val first = state.currentChannelLiveStreams.firstOrNull()
                                if (first != null) {
                                    onWatchStream(first.streamId)
                                } else {
                                    onOpenGoLive()
                                }
                            },
                            isInVoiceChannel = state.activeChannelId != null && state.allowScreenShare,
                            isInVoiceCall = state.connectionState is VoiceConnectionState.Connected,
                            isScreenSharing = state.isScreenSharing,
                            activeStreamCount = state.currentChannelLiveStreams.size,
                            isDirectChat = isViewingDm,
                            readCountLookup = { msg ->
                                if (isViewingDm) {
                                    if (ReadReceiptPolicy.isDirectMessageReadByPeer(dmPeerReceipt, msg.id, msg.seq)) 1 else 0
                                } else {
                                    activeChatChannelId?.let { chId ->
                                        state.readCountForChannelMessage(chId, msg)
                                    } ?: 0
                                }
                            },
                            isDirectReadByPeerLookup = { msg ->
                                isViewingDm && ReadReceiptPolicy.isDirectMessageReadByPeer(dmPeerReceipt, msg.id, msg.seq)
                            },
                            directPeerReadAtLookup = { msg ->
                                if (isViewingDm && ReadReceiptPolicy.isDirectMessageReadByPeer(dmPeerReceipt, msg.id, msg.seq)) {
                                    dmPeerReceipt?.updatedAt
                                } else {
                                    null
                                }
                            },
                            directPeerIdentity = activeDirectPeerId,
                            directPeerDisplayName = activeDirectPeerName,
                            directPeerHasAvatar = activeDirectConv?.peerHasAvatar ?: dmPeerReceipt?.hasAvatar,
                            directPeerAvatarEtag = activeDirectConv?.peerAvatarEtag ?: dmPeerReceipt?.avatarEtag,
                            directBackChannelName = if (isViewingDm) chatChannelName else null,
                            directPeerOnline = activeDirectPeerId?.let { state.isPeerOnline(it) } ?: false,
                            onCloseDirectChat = onCloseDirectConversation,
                            mentionCandidates = mentionCandidates,
                            localIdentity = localIdentity,
                            ignoredIdentities = state.ignoredIdentities,
                            onOpenDirectMessage = onOpenDirectConversation,
                            onTapMentionUser = { id, displayName ->
                                inspectedProfile = ProfileInspectorTarget(id, displayName)
                            },
                            onInspectSender = { id, displayName, anchor ->
                                inspectedProfile = ProfileInspectorTarget(id, displayName, anchor)
                            },
                            showGuestDirectMessageBanner = state.shouldShowGuestDirectMessageBanner,
                            onOpenAccountAuth = onOpenAccountAuth,
                            onToggleIgnoreUser = onToggleIgnoreUser,
                            watermarkReadersLookup = { msg ->
                                if (isViewingDm) emptyList() else watermarkReadersByMsg[msg.id].orEmpty()
                            },
                            outgoingReadersLookup = { msg ->
                                if (isViewingDm) {
                                    emptyList()
                                } else {
                                    activeChatChannelId?.let { chId ->
                                        state.readersForChannelMessage(chId, msg)
                                    }.orEmpty()
                                }
                            },
                            onInspectReaders = { msg ->
                                inspectedMessageId = msg.id
                            },
                            isJoined = state.activeChannelId != null,
                            onReportLatestRead = onReportLatestRead,
                            onPrefetchOriginal = onPrefetchOriginal,
                            originalStatesById = originalStatesById,
                            onEnqueueEagerOriginals = onEnqueueEagerOriginals,
                            onEnqueueOriginal = onEnqueueOriginal,
                            onRetryOriginal = onRetryOriginal,
                            loadLiveVideoFile = loadLiveVideoFile,
                            isDeafened = state.isDeafened,
                            attachmentRetentionSeconds = state.serverInfo?.retentionPolicy?.attachmentRetentionSeconds,
                            onAttachmentExpired = onAttachmentExpired,
                            onRemovePendingAttachment = onRemovePendingAttachment,
                            onRetryPendingAttachment = onRetryPendingAttachment,
                            loadAttachmentBytes = loadAttachmentBytes,
                            reducedMotion = reducedMotion,
                            onPasteImage = onPasteImage,
                            onPasteError = onPasteError,
                            modifier = Modifier
                                .weight(1f)
                                .fillMaxWidth(),
                        )
                    }
                }
            } else {
                // Compact phone view with floating dual-tab capsule (`Channels` / `Messages`)
                Box(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .mochiBackdropSource(chromeBackdrop),
                ) {
                    when (state.activeTab) {
                        ChannelTab.CHANNELS -> {
                            ChannelListPane(
                                state = state,
                                metrics = metrics,
                                bottomPadding = 112.dp,
                                listState = channelListState,
                                collapsedChannelIds = collapsedChannelIds,
                                onToggleCollapseChannel = onToggleCollapseChannel,
                                speakingStateFlow = speakingStateFlow,
                                channelSwitchStateFlow = channelSwitchStateFlow,
                                onSearchQueryChange = onSearchQueryChange,
                                onJoinChannel = onRequestJoinChannel,
                                onDeleteChannel = onDeleteChannel,
                                onOpenGoLive = onOpenGoLive,
                                onWatchChannelStream = { channel ->
                                    val firstStream = state.liveStreamsByChannel[channel.id]
                                        ?.firstOrNull { it.isActive }
                                    if (firstStream != null) {
                                        if (onWatchChannelStream != null) {
                                            onWatchChannelStream(channel.id, firstStream.streamId)
                                        } else {
                                            if (state.isViewingDirectMessage) {
                                                onCloseDirectConversation?.invoke()
                                            }
                                            onSelectTab(ChannelTab.MESSAGES)
                                            onWatchStream(firstStream.streamId)
                                        }
                                    }
                                },
                                onTapParticipant = { selectedUserForAudio = it },
                                onToggleDmSection = { onToggleDmSectionExpanded?.invoke() },
                                onOpenNewDm = { showNewDmSheet = true },
                                onOpenDmConversation = { peerId, displayName ->
                                    onOpenDirectConversation?.invoke(peerId, displayName)
                                },
                                onToggleIgnoreUser = onToggleIgnoreUser,
                                onOpenAccountAuth = onOpenAccountAuth,
                                onSignOutAccount = onSignOutAccount,
                                onBackToServers = onBack,
                                modifier = Modifier.fillMaxSize(),
                            )
                        }

                        ChannelTab.MESSAGES -> {
                            Column(modifier = Modifier.fillMaxSize()) {
                                LiveStageView(
                                    channelName = chatChannelName,
                                    streams = state.currentChannelLiveStreams,
                                    liveVideoTracks = state.liveVideoTracks,
                                    videoQoSByTrackSid = state.videoQoSByTrackSid,
                                    watchedStreamId = state.watchedStreamId,
                                    subscribedStreamIds = state.subscribedStreamIds,
                                    streamAudioOverrideLookup = { state.streamAudioOverride(it) },
                                    isGlobalDeafened = state.isDeafened,
                                    reducedMotion = reducedMotion,
                                    onWatchStream = onWatchStream,
                                    onStopWatchingStream = onStopWatchingStream,
                                    onStreamVolumeChange = onStreamVolumeChange,
                                    onStreamMuteChange = onStreamMuteChange,
                                    videoContent = resolvedVideoContent,
                                    voiceNodeBadgeLabel = state.activeVoiceNodeBadgeLabel,
                                    splitNodeBadgeLabel = state.activeSplitNodeBadgeLabel,
                                    splitStreamErrorMessage = state.splitStreamError,
                                    onRetrySplitStream = onRetrySplitStream,
                                )
                                val dmMessages = if (isViewingDm) state.activeDirectMessages else state.currentChatMessages
                                val dmPeerReceipt = activeDirectPeerId?.let { state.directPeerReceiptsByPeer[it] }
                                RoomChatPane(
                                    channelName = if (isViewingDm) (activeDirectPeerName ?: activeDirectPeerId.orEmpty()) else chatChannelName,
                                    messages = dmMessages,
                                    listState = chatListState,
                                    historyWindow = chatHistoryWindow,
                                    conversationKey = chatViewKey,
                                    typingEntries = state.activeTypingEntries(
                                        channelId = activeChatChannelId,
                                        directPeerIdentity = activeDirectPeerId,
                                    ),
                                    typingTargetId = if (isViewingDm) activeDirectPeerId else activeChatChannelId,
                                    onComposerTypingChanged = onComposerTypingChanged,
                                    onComposerTypingStopped = onComposerTypingStopped,
                                    onSendMessage = { body ->
                                        if (isViewingDm) {
                                            onSendDirectMessage?.invoke(body, emptyList())
                                        } else {
                                            onSendChatMessage(body)
                                        }
                                    },
                                    onSendMessageWithMentions = { body, mentions, mentionAll ->
                                        if (isViewingDm) {
                                            onSendDirectMessage?.invoke(body, mentions)
                                        } else {
                                            val handler = onSendChatMessageWithMentions
                                            if (handler != null) {
                                                handler(body, mentions, mentionAll)
                                            } else {
                                                onSendChatMessage(body)
                                            }
                                        }
                                    },
                                    onSendMessageWithMentionsAndReply = { body, mentions, mentionAll, replyToId ->
                                        if (isViewingDm) {
                                            val replyHandler = onSendDirectMessageWithReply
                                            if (replyHandler != null) {
                                                replyHandler(body, mentions, replyToId)
                                            } else {
                                                onSendDirectMessage?.invoke(body, mentions)
                                            }
                                        } else {
                                            val replyHandler = onSendChatMessageWithReply
                                            val mentionHandler = onSendChatMessageWithMentions
                                            when {
                                                replyHandler != null -> replyHandler(body, mentions, mentionAll, replyToId)
                                                mentionHandler != null -> mentionHandler(body, mentions, mentionAll)
                                                else -> onSendChatMessage(body)
                                            }
                                        }
                                    },
                                    onEditMessage = if (onEditChatMessage != null && activeChatChannelId != null) {
                                        { messageId, body, mentions, mentionAll, onResult ->
                                            onEditChatMessage(activeChatChannelId, messageId, body, mentions, mentionAll, onResult)
                                        }
                                    } else {
                                        null
                                    },
                                    onEditDirectMessage = if (onEditDirectMessage != null && activeDirectPeerId != null) {
                                        { messageId, body, mentions, onResult ->
                                            onEditDirectMessage(activeDirectPeerId, messageId, body, mentions, onResult)
                                        }
                                    } else {
                                        null
                                    },
                                    onToggleReaction = if (isViewingDm) {
                                        if (onToggleDirectMessageReaction != null && activeDirectPeerId != null) {
                                            { messageId, emoji ->
                                                onToggleDirectMessageReaction(activeDirectPeerId, messageId, emoji)
                                            }
                                        } else {
                                            null
                                        }
                                    } else {
                                        if (onToggleChannelMessageReaction != null && activeChatChannelId != null) {
                                            { messageId, emoji ->
                                                onToggleChannelMessageReaction(activeChatChannelId, messageId, emoji)
                                            }
                                        } else {
                                            null
                                        }
                                    },
                                    onDeleteMessage = if (isViewingDm) {
                                        if (onDeleteDirectMessage != null && activeDirectPeerId != null) {
                                            { messageId -> onDeleteDirectMessage(activeDirectPeerId, messageId) }
                                        } else {
                                            null
                                        }
                                    } else {
                                        if (onDeleteChannelMessage != null && activeChatChannelId != null) {
                                            { messageId -> onDeleteChannelMessage(activeChatChannelId, messageId) }
                                        } else {
                                            null
                                        }
                                    },
                                    canManageMessages = !isViewingDm && state.canManageCurrentChannelMessages,
                                    bottomInsetForTabs = true,
                                    pendingAttachments = state.pendingAttachments,
                                    attachmentMetadataById = state.attachmentMetadataById,
                                    onPickImages = onPickImages,
                                    onPickFile = onPickFile,
                                    onTakePhoto = onTakePhoto,
                                    onOpenGoLive = onOpenGoLive,
                                    onOpenStreams = {
                                        val first = state.currentChannelLiveStreams.firstOrNull()
                                        if (first != null) {
                                            onWatchStream(first.streamId)
                                        } else {
                                            onOpenGoLive()
                                        }
                                    },
                                    isInVoiceChannel = state.activeChannelId != null && state.allowScreenShare,
                                    isInVoiceCall = state.connectionState is VoiceConnectionState.Connected,
                                    isScreenSharing = state.isScreenSharing,
                                    activeStreamCount = state.currentChannelLiveStreams.size,
                                    isDirectChat = isViewingDm,
                                    readCountLookup = { msg ->
                                        if (isViewingDm) {
                                            if (ReadReceiptPolicy.isDirectMessageReadByPeer(dmPeerReceipt, msg.id, msg.seq)) 1 else 0
                                        } else {
                                            activeChatChannelId?.let { chId ->
                                                state.readCountForChannelMessage(chId, msg)
                                            } ?: 0
                                        }
                                    },
                                    isDirectReadByPeerLookup = { msg ->
                                        isViewingDm && ReadReceiptPolicy.isDirectMessageReadByPeer(dmPeerReceipt, msg.id, msg.seq)
                                    },
                                    directPeerReadAtLookup = { msg ->
                                        if (isViewingDm && ReadReceiptPolicy.isDirectMessageReadByPeer(dmPeerReceipt, msg.id, msg.seq)) {
                                            dmPeerReceipt?.updatedAt
                                        } else {
                                            null
                                        }
                                    },
                                    directPeerIdentity = activeDirectPeerId,
                                    directPeerDisplayName = activeDirectPeerName,
                                    directPeerHasAvatar = activeDirectConv?.peerHasAvatar ?: dmPeerReceipt?.hasAvatar,
                                    directPeerAvatarEtag = activeDirectConv?.peerAvatarEtag ?: dmPeerReceipt?.avatarEtag,
                                    directBackChannelName = if (isViewingDm) chatChannelName else null,
                                    directPeerOnline = activeDirectPeerId?.let { state.isPeerOnline(it) } ?: false,
                                    onCloseDirectChat = onCloseDirectConversation,
                                    mentionCandidates = mentionCandidates,
                                    localIdentity = localIdentity,
                                    ignoredIdentities = state.ignoredIdentities,
                                    onOpenDirectMessage = onOpenDirectConversation,
                                    onTapMentionUser = { id, displayName ->
                                        inspectedProfile = ProfileInspectorTarget(id, displayName)
                                    },
                                    onInspectSender = { id, displayName, _ ->
                                        inspectedProfile = ProfileInspectorTarget(id, displayName)
                                    },
                                    showGuestDirectMessageBanner = state.shouldShowGuestDirectMessageBanner,
                                    onOpenAccountAuth = onOpenAccountAuth,
                                    onToggleIgnoreUser = onToggleIgnoreUser,
                                    watermarkReadersLookup = { msg ->
                                        if (isViewingDm) emptyList() else watermarkReadersByMsg[msg.id].orEmpty()
                                    },
                                    outgoingReadersLookup = { msg ->
                                        if (isViewingDm) {
                                            emptyList()
                                        } else {
                                            activeChatChannelId?.let { chId ->
                                                state.readersForChannelMessage(chId, msg)
                                            }.orEmpty()
                                        }
                                    },
                                    onInspectReaders = { msg ->
                                        inspectedMessageId = msg.id
                                    },
                                    isJoined = state.activeChannelId != null,
                                    onReportLatestRead = onReportLatestRead,
                                    onPrefetchOriginal = onPrefetchOriginal,
                                    originalStatesById = originalStatesById,
                                    onEnqueueEagerOriginals = onEnqueueEagerOriginals,
                                    onEnqueueOriginal = onEnqueueOriginal,
                                    onRetryOriginal = onRetryOriginal,
                                    loadLiveVideoFile = loadLiveVideoFile,
                                    isDeafened = state.isDeafened,
                                    attachmentRetentionSeconds = state.serverInfo?.retentionPolicy?.attachmentRetentionSeconds,
                                    onAttachmentExpired = onAttachmentExpired,
                                    onRemovePendingAttachment = onRemovePendingAttachment,
                                    onRetryPendingAttachment = onRetryPendingAttachment,
                                    loadAttachmentBytes = loadAttachmentBytes,
                                    reducedMotion = reducedMotion,
                                    onPasteImage = onPasteImage,
                                    onPasteError = onPasteError,
                                    modifier = Modifier
                                        .weight(1f)
                                        .fillMaxWidth(),
                                )
                            }
                        }
                    }
                }
            }
        }
        }

        // Bottom floating dual-tab capsule (compact mode only; sibling outside mochiBackdropSource)
        if (!isSplitLayout) {
            CompositionLocalProvider(LocalMochiBackdrop provides chromeBackdrop) {
                FloatingGlassTabCapsule(
                    activeTab = state.activeTab,
                    onSelectTab = onSelectTab,
                    messagesUnreadCount = state.totalUnreadCount,
                    modifier = Modifier
                        .align(Alignment.BottomCenter)
                        .padding(bottom = 14.dp),
                )
            }
        }

        // Floating draggable Push-to-Talk button (releases immediately on pause/stop/dispose)
        if (state.activeChannelId != null && state.transmitMode == TransmitMode.PTT) {
            CompositionLocalProvider(LocalMochiBackdrop provides chromeBackdrop) {
                FloatingDraggablePttButton(
                    isPressed = state.isPttPressed,
                    onPressedChange = onPttPressedChange,
                    parentWidthPx = parentWidthPx,
                    parentHeightPx = parentHeightPx,
                )
            }
        }
    }

    if (showCreateDialog) {
        val parentId = state.selectedChannelId ?: state.serverInfo?.rootChannelId ?: "root"
        CreateChannelDialog(
            parentChannelId = parentId,
            canEditMediaNodes = state.canModerateParticipants,
            mediaNodes = state.mediaNodes,
            onDismiss = { showCreateDialog = false },
            onCreate = { name, description, voiceNodeId, streamNodeId ->
                if (onCreateChannelWithNodes != null) {
                    onCreateChannelWithNodes(parentId, name, description, voiceNodeId, streamNodeId)
                } else {
                    onCreateChannel(parentId, name, description)
                }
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
            activeAuthAccount = state.activeAuthAccount,
            isAuthSessionLocked = state.isAuthSessionLocked,
            hasRememberedPassword = state.hasMatchingRememberedPassword,
            onOpenAccountAuth = {
                showAudioSettings = false
                onOpenAccountAuth()
            },
            onSignOutAccount = {
                showAudioSettings = false
                onSignOutAccount()
            },
            downlinkAudioStatus = state.downlinkAudioStatus,
            isConnectedToServer = state.activeBookmark != null,
            serverSupportsAudioMix = state.serverSupportsAudioMix,
            isInVoiceChannel = state.isInVoiceChannel,
            isActiveChannelE2EE = state.effectiveActiveChannelE2EE,
            onDownlinkAudioModeChange = onDownlinkAudioModeChange,
            onDismiss = { showAudioSettings = false },
        )
    }

    if (state.isAccountAuthSheetVisible) {
        AccountAuthSheet(
            serverInfo = state.serverInfo,
            defaultDisplayName = state.effectiveLocalDisplayName.takeUnless { it == "You" || it.startsWith("usr_") }.orEmpty(),
            isSubmitting = state.isAuthenticatingAccount,
            errorMessage = state.accountAuthError,
            onClearError = onClearAccountAuthError,
            onSubmit = onSubmitAccountAuth,
            onSubmitWithOptions = onSubmitAccountAuthWithOptions,
            onDismiss = onDismissAccountAuth,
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

    if (showStatsSheet) {
        ConnectionStatsSheet(
            roomName = state.activeChannel?.name ?: (state.connectionState as? VoiceConnectionState.Connected)?.roomName,
            qos = state.mediaQoS,
            downlinkAudioStatus = state.downlinkAudioStatus,
            onDismiss = { showStatsSheet = false },
        )
    }

    selectedUserForAudio?.let { participant ->
        val participantCounts = state.participantsByChannel.mapValues { it.value.size }
        val canMoveAny = state.canMoveParticipant(participant)
        val isRemoteUser = participant.id.isNotBlank() && participant.id.trim() != localIdentity
        UserAudioSheet(
            participant = participant,
            override = state.userAudioOverride(participant.id),
            onVolumeChange = { onUserVolumeChange(participant.id, it) },
            onLocalMuteChange = { onUserLocalMuteChange(participant.id, it) },
            onReset = { onResetUserAudio(participant.id) },
            onDismiss = { selectedUserForAudio = null },
            channels = state.channels,
            participantCountsByChannel = participantCounts,
            canMoveParticipant = canMoveAny,
            canSelectTargetChannel = { target ->
                state.canMoveParticipant(
                    participant = participant,
                    sourceChannelId = participant.channelId,
                    targetChannelId = target.id,
                )
            },
            onMoveParticipant = { target ->
                onMoveParticipant(participant.channelId, target.id, participant.id)
            },
            canDirectMessage = onOpenDirectConversation != null && isRemoteUser,
            onStartDirectMessage = {
                onOpenDirectConversation?.invoke(participant.id, participant.displayName)
            },
            isIgnored = participant.id.trim() in state.ignoredIdentities,
            onToggleIgnore = onToggleIgnoreUser?.let { toggle -> { toggle(participant.id) } },
            showDownlinkAudioMixControls = isRemoteUser,
            downlinkAudioStatus = state.downlinkAudioStatus,
            preferredDownlinkAudioMode = state.audioSettings.downlinkAudioMode,
            isConnectedToServer = state.activeBookmark != null,
            serverSupportsAudioMix = state.serverSupportsAudioMix,
            isInVoiceChannel = state.isInVoiceChannel,
            isActiveChannelE2EE = state.effectiveActiveChannelE2EE,
            onToggleSplitTrack = { split -> onUserSplitTrackChange(participant.id, split) },
            onSwitchToServerMixed = { onDownlinkAudioModeChange(DownlinkAudioMode.Mixed) },
        )
    }

    if (showNotificationSettings) {
        NotificationPreferencesSheet(
            notifyChatMention = state.notifyChatMention,
            onNotifyChatMentionChange = { enabled -> onSetNotifyChatMention?.invoke(enabled) },
            onDismiss = { showNotificationSettings = false },
        )
    }

    if (showNewDmSheet) {
        NewDirectMessageSheet(
            peopleProvider = { query -> state.directPickerPeople(query) },
            onSelectPerson = { person ->
                showNewDmSheet = false
                onOpenDirectConversation?.invoke(person.identity, person.displayName)
            },
            onDismiss = { showNewDmSheet = false },
        )
    }

    inspectedProfile?.let { target ->
        val identity = target.identity.trim()
        val voiceParticipant = state.voiceParticipants.firstOrNull { it.id == identity }
        UserProfileInspector(
            target = target,
            isSelf = !localIdentity.isNullOrBlank() && identity == localIdentity,
            isIgnored = identity in state.ignoredIdentities,
            isOnline = state.isPeerOnline(identity),
            onStartDirectMessage = {
                onOpenDirectConversation?.invoke(target.identity, target.displayName)
            },
            onOpenAudioSettings = voiceParticipant?.let { { selectedUserForAudio = it } },
            onToggleIgnore = {
                onToggleIgnoreUser?.invoke(target.identity)
            },
            onDismiss = { inspectedProfile = null },
            loadProfile = loadUserProfile,
            loadAvatar = loadUserAvatar,
        )
    }

    state.pendingMovePasswordPrompt?.let { prompt ->
        MoveChannelPasswordDialog(
            prompt = prompt,
            onSubmit = onSubmitMovePassword,
            onDismiss = onDismissMovePasswordPrompt,
        )
    }

    val openInspectedMessageId = inspectedMessageId
    if (openInspectedMessageId != null && (activeChatChannelId != null || isViewingDm)) {
        val inspectedList = if (isViewingDm) state.activeDirectMessages else state.currentChatMessages
        val inspectedMessage = inspectedList.firstOrNull { it.id == openInspectedMessageId }
        if (inspectedMessage != null) {
            val inspectorModel = state.readerInspectorModel(
                channelId = activeChatChannelId.orEmpty(),
                message = inspectedMessage,
                isDirectMessage = isViewingDm,
                directPeerIdentity = activeDirectPeerId,
                directPeerDisplayName = activeDirectPeerName,
            )
            ReaderInspectorBottomSheet(
                model = inspectorModel,
                onDismiss = { inspectedMessageId = null },
            )
        } else {
            LaunchedEffect(openInspectedMessageId) {
                inspectedMessageId = null
            }
        }
    }

    if (state.showGoLiveSheet) {
        val activeChannelName = state.activeChannel?.name
            ?: state.selectedChannel?.name
            ?: "Channel"
        GoLiveSheet(
            channelName = activeChannelName,
            activeTab = state.goLiveTab,
            isScreenSharing = state.isScreenSharing,
            isE2EEEnabled = state.isCurrentChannelE2EE,
            liveConfig = state.currentChannelLiveConfig,
            activeLiveCount = state.currentChannelLiveStreams.size,
            maxConcurrentStreams = state.maxConcurrentLiveStreams,
            screenSharePreset = state.screenSharePreset,
            ephemeralWhipSession = state.ephemeralWhipSession,
            isCreatingWhip = state.isCreatingWhip,
            isStoppingWhip = state.isStoppingWhip,
            goLiveError = state.goLiveError,
            onTabChange = onGoLiveTabChange,
            onScreenSharePresetChange = onScreenSharePresetChange,
            onStartScreenShare = onRequestScreenShare,
            onStopScreenShare = onStopScreenShare,
            onCreateWhip = onCreateWhipIngress,
            onResetWhip = onResetWhipIngress,
            onStopWhip = onStopWhipIngress,
            onWhipStreamKeyCopied = onWhipStreamKeyCopied,
            onDismiss = onCloseGoLive,
            splitNodeBadgeLabel = state.activeSplitNodeBadgeLabel,
        )
    }
}

@Composable
private fun LiveKitVideoSurface(
    trackSid: String,
    createView: (Context) -> View?,
    bindView: (trackSid: String, rendererView: View) -> (() -> Unit)?,
    releaseView: ((View) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val context = LocalContext.current
    val rendererView = remember(context) { createView(context) } ?: return
    DisposableEffect(rendererView) {
        onDispose {
            releaseView?.invoke(rendererView)
        }
    }
    DisposableEffect(trackSid, rendererView) {
        val detach = bindView(trackSid, rendererView)
        onDispose {
            detach?.invoke()
        }
    }
    AndroidView(
        factory = { rendererView },
        modifier = modifier,
    )
}

/**
 * Leaf composable displaying live `1 s` control-plane HTTP `/healthz` RTT next to the
 * top-bar subtitle. Replicates Apple's `SidebarLatencyBadgeView` tokens from
 * `docs/ui-reference/welcome-server-status/README.md`: `6 dp` tier-colored dot +
 * `3 dp` spacing + tabular-numeral `"<N> ms"` label (`maxLines = 1`, `softWrap = false`),
 * with merged accessibility semantics. Collects [serverRttMsFlow] strictly inside this
 * leaf scope so `1 Hz` updates never recompose parent screens, channel lists, or chat rows.
 */
@Composable
private fun ServerRttBadge(
    serverRttMsFlow: StateFlow<Long?>,
    modifier: Modifier = Modifier,
) {
    val rttMs by serverRttMsFlow.collectAsStateWithLifecycle()
    val value = rttMs ?: return
    val palette = rememberNeoMumblePalette()
    val dotColor = NeoMumbleTokens.latencyColor(value.toDouble(), palette)
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
        modifier = modifier.clearAndSetSemantics {
            contentDescription = "Server latency $value ms"
        },
    ) {
        Box(
            modifier = Modifier
                .size(6.dp)
                .clip(CircleShape)
                .background(dotColor),
        )
        Text(
            text = "$value ms",
            style = MaterialTheme.typography.labelSmall.copy(
                fontFeatureSettings = "tnum",
            ),
            color = palette.labelSecondary,
            maxLines = 1,
            softWrap = false,
        )
    }
}

@Composable
private fun NeoChannelTopBar(
    serverName: String,
    connectionState: VoiceConnectionState,
    channelCount: Int,
    serverRttMsFlow: StateFlow<Long?>? = null,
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
    onOpenNotifications: () -> Unit = {},
    onOpenStats: () -> Unit,
    onOpenUpdates: () -> Unit = {},
    onOpenGoLive: () -> Unit,
    activeAuthAccount: ResolvedAccountSummary? = null,
    isAuthSessionLocked: Boolean = false,
    onOpenAccountAuth: () -> Unit = {},
    onSignOutAccount: () -> Unit = {},
) {
    val palette = rememberNeoMumblePalette()
    var showOverflowSignOutConfirm by remember { mutableStateOf(false) }
    val subtitle = when (connectionState) {
        is VoiceConnectionState.Connected -> "Connected"
        is VoiceConnectionState.Connecting -> "Connecting…"
        is VoiceConnectionState.Failed -> "Voice error"
        VoiceConnectionState.Disconnected -> "$channelCount channels"
    }

    // Per `design-tokens.md` §3.2: Deafen active turns BOTH Deafen and Mute icons red.
    val reducedMotion = rememberMochiReducedMotion()
    val tintSpec = MumboMotionTokens.colorSpec(
        kind = MumboMotionTokenKind.STATE_CROSSFADE,
        reducedMotion = reducedMotion,
    )
    val deafenTint by animateColorAsState(
        targetValue = if (isDeafened) palette.dangerRed else palette.labelPrimary,
        animationSpec = tintSpec,
        label = "toolbarDeafenTint",
    )
    val muteTint by animateColorAsState(
        targetValue = when {
            isDeafened -> palette.dangerRed
            isMuted -> palette.warningOrange
            else -> palette.labelPrimary
        },
        animationSpec = tintSpec,
        label = "toolbarMuteTint",
    )
    val subtitleColor by animateColorAsState(
        targetValue = when (connectionState) {
            is VoiceConnectionState.Connected -> palette.activeGreen
            is VoiceConnectionState.Failed -> palette.dangerRed
            else -> palette.labelSecondary
        },
        animationSpec = tintSpec,
        label = "toolbarSubtitleColor",
    )

    // Minimal 3-button titlebar + single overflow menu (`docs/ui-reference/titlebar-menubar-window-close/README.md`):
    // [Server title] ... [Deafen | Mute | Leave (voice only)] [...]
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(horizontal = 14.dp, vertical = 10.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(8.dp),
    ) {
        Column(
            horizontalAlignment = Alignment.Start,
            modifier = Modifier
                .weight(1f)
                .padding(start = 2.dp),
        ) {
            Text(
                text = serverName,
                style = MaterialTheme.typography.titleLarge,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.labelSmall,
                    color = subtitleColor,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                    modifier = Modifier.weight(1f, fill = false),
                )
                if (serverRttMsFlow != null) {
                    ServerRttBadge(serverRttMsFlow = serverRttMsFlow)
                }
            }
        }

        // Apple `#610` concentric 3-button voice pill `[Deafen | Mute | Leave]` (`36dp` height,
        // `18dp` G2 continuous radius, `36dp` slot width) + overflow `More` glass button.
        val toolbarSlots = resolveToolbarControlOrder(isInChannel = true)
        val deafenInteraction = remember { MutableInteractionSource() }
        val isDeafenPressed by deafenInteraction.collectIsPressedAsState()
        val deafenScale by animateFloatAsState(
            targetValue = MumboMotionTokens.pressScale(isDeafenPressed, reducedMotion),
            animationSpec = MumboMotionTokens.floatSpec(MumboMotionTokenKind.INTERACTIVE_PRESS, reducedMotion),
            label = "toolbarDeafenScale",
        )
        val muteInteraction = remember { MutableInteractionSource() }
        val isMutePressed by muteInteraction.collectIsPressedAsState()
        val muteScale by animateFloatAsState(
            targetValue = MumboMotionTokens.pressScale(isMutePressed, reducedMotion),
            animationSpec = MumboMotionTokens.floatSpec(MumboMotionTokenKind.INTERACTIVE_PRESS, reducedMotion),
            label = "toolbarMuteScale",
        )
        val leaveInteraction = remember { MutableInteractionSource() }
        val isLeavePressed by leaveInteraction.collectIsPressedAsState()
        val leaveScale by animateFloatAsState(
            targetValue = MumboMotionTokens.pressScale(isLeavePressed, reducedMotion),
            animationSpec = MumboMotionTokens.floatSpec(MumboMotionTokenKind.INTERACTIVE_PRESS, reducedMotion),
            label = "toolbarLeaveScale",
        )
        val moreInteraction = remember { MutableInteractionSource() }
        val isMorePressed by moreInteraction.collectIsPressedAsState()
        val morePressScale by animateFloatAsState(
            targetValue = MumboMotionTokens.pressScale(isMorePressed, reducedMotion),
            animationSpec = MumboMotionTokens.floatSpec(MumboMotionTokenKind.INTERACTIVE_PRESS, reducedMotion),
            label = "toolbarMoreScale",
        )
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            MochiStaticGlassChrome(
                fallbackColor = palette.glassElevated,
                cornerRadius = NeoMumbleTokens.ToolbarPillRadius,
                border = palette.glassBorderStroke(),
                modifier = Modifier.height(NeoMumbleTokens.ToolbarPillHeight),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.Start,
                ) {
                    toolbarSlots.forEach { slot ->
                        when (slot) {
                            ToolbarControlSlot.DEAFEN -> {
                                IconButton(
                                    onClick = onToggleDeafen,
                                    interactionSource = deafenInteraction,
                                    modifier = Modifier
                                        .size(NeoMumbleTokens.ToolbarButtonSlotWidth)
                                        .graphicsLayer {
                                            scaleX = deafenScale
                                            scaleY = deafenScale
                                            alpha = MumboMotionTokens.pressAlpha(isDeafenPressed, reducedMotion)
                                        },
                                ) {
                                    AnimatedContent(
                                        targetState = isDeafened,
                                        transitionSpec = { MumboMotionTokens.stateCrossfadeContentTransform(reducedMotion) },
                                        label = "toolbarDeafenIcon",
                                    ) { deafened ->
                                        Icon(
                                            imageVector = if (deafened) Icons.Default.HeadsetOff else Icons.Default.Headset,
                                            contentDescription = if (deafened) "Undeafen" else "Deafen",
                                            tint = deafenTint,
                                            modifier = Modifier.size(18.dp),
                                        )
                                    }
                                }
                            }

                            ToolbarControlSlot.MUTE -> {
                                IconButton(
                                    onClick = onToggleMute,
                                    interactionSource = muteInteraction,
                                    modifier = Modifier
                                        .size(NeoMumbleTokens.ToolbarButtonSlotWidth)
                                        .graphicsLayer {
                                            scaleX = muteScale
                                            scaleY = muteScale
                                            alpha = MumboMotionTokens.pressAlpha(isMutePressed, reducedMotion)
                                        },
                                ) {
                                    AnimatedContent(
                                        targetState = isMuted || isDeafened,
                                        transitionSpec = { MumboMotionTokens.stateCrossfadeContentTransform(reducedMotion) },
                                        label = "toolbarMuteIcon",
                                    ) { micOff ->
                                        Icon(
                                            imageVector = if (micOff) Icons.Default.MicOff else Icons.Default.Mic,
                                            contentDescription = if (isMuted) "Unmute" else "Mute",
                                            tint = muteTint,
                                            modifier = Modifier.size(18.dp),
                                        )
                                    }
                                }
                            }

                            ToolbarControlSlot.LEAVE -> {
                                AnimatedVisibility(
                                    visible = isInChannel,
                                    enter = MumboMotionTokens.toolbarControlEnter(reducedMotion),
                                    exit = MumboMotionTokens.toolbarControlExit(reducedMotion),
                                ) {
                                    Box(
                                        contentAlignment = Alignment.Center,
                                        modifier = Modifier
                                            .size(NeoMumbleTokens.ToolbarButtonSlotWidth)
                                            .graphicsLayer {
                                                scaleX = leaveScale
                                                scaleY = leaveScale
                                                alpha = MumboMotionTokens.pressAlpha(isLeavePressed, reducedMotion)
                                            }
                                            .clip(g2CapsuleShape())
                                            .clickable(
                                                interactionSource = leaveInteraction,
                                                indication = null,
                                                onClick = onLeaveChannel,
                                            )
                                            .semantics {
                                                contentDescription = "Leave Voice Channel"
                                            },
                                    ) {
                                        Icon(
                                            imageVector = Icons.Default.CallEnd,
                                            contentDescription = null,
                                            tint = palette.dangerRed,
                                            modifier = Modifier.size(17.dp),
                                        )
                                    }
                                }
                            }
                        }
                    }
                }
            }

            Box {
                MochiStaticGlassCapsule(
                    fallbackColor = palette.glassElevated,
                    border = palette.glassBorderStroke(),
                    interactionSource = moreInteraction,
                    modifier = Modifier
                        .size(NeoMumbleTokens.ToolbarPillHeight)
                        .graphicsLayer {
                            scaleX = morePressScale
                            scaleY = morePressScale
                        },
                ) {
                    IconButton(
                        onClick = { onMoreMenuChange(true) },
                        interactionSource = moreInteraction,
                        modifier = Modifier.size(NeoMumbleTokens.ToolbarButtonSlotWidth),
                    ) {
                        Icon(
                            imageVector = Icons.Default.MoreHoriz,
                            contentDescription = "More options",
                            tint = palette.labelPrimary,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }

                DropdownMenu(
                expanded = showMoreMenu,
                onDismissRequest = { onMoreMenuChange(false) },
                containerColor = palette.secondaryBackground,
            ) {
                DropdownMenuItem(
                    text = { Text("Preferences", color = palette.labelPrimary) },
                    leadingIcon = {
                        Icon(Icons.Default.Tune, contentDescription = null, tint = palette.accentBlue)
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onOpenAudioSettings()
                    },
                )
                val isChineseMenu = ReadReceiptPolicy.isChineseLocale()
                if (activeAuthAccount?.isSignedInAccount == true) {
                    DropdownMenuItem(
                        text = {
                            Text(
                                text = if (isChineseMenu) "退出登录并清除凭据" else "Sign Out & Clear Credentials",
                                color = palette.dangerRed,
                            )
                        },
                        leadingIcon = {
                            Icon(Icons.Default.Lock, contentDescription = null, tint = palette.dangerRed)
                        },
                        onClick = {
                            onMoreMenuChange(false)
                            showOverflowSignOutConfirm = true
                        },
                    )
                } else {
                    DropdownMenuItem(
                        text = {
                            Text(
                                text = if (isChineseMenu) "登录 / 创建账号" else "Sign In / Create Account",
                                color = palette.labelPrimary,
                            )
                        },
                        leadingIcon = {
                            Icon(
                                Icons.Default.Login,
                                contentDescription = null,
                                tint = if (isAuthSessionLocked) palette.warningOrange else palette.accentBlue,
                            )
                        },
                        onClick = {
                            onMoreMenuChange(false)
                            onOpenAccountAuth()
                        },
                    )
                }
                DropdownMenuItem(
                    text = {
                        Text(
                            text = if (ReadReceiptPolicy.isChineseLocale()) "事件通知" else "Notifications",
                            color = palette.labelPrimary,
                        )
                    },
                    leadingIcon = {
                        Icon(Icons.Default.Notifications, contentDescription = null, tint = MentionTokens.BadgeFill)
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onOpenNotifications()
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
                DropdownMenuItem(
                    text = {
                        Text(
                            text = if (ReadReceiptPolicy.isChineseLocale()) "检查更新…" else "Check for Updates…",
                            color = palette.labelPrimary,
                        )
                    },
                    leadingIcon = {
                        Icon(Icons.Default.Download, contentDescription = null, tint = palette.accentBlue)
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onOpenUpdates()
                    },
                )
                if (isInChannel && allowScreenShare) {
                    DropdownMenuItem(
                        text = {
                            Text(
                                text = if (isScreenSharing) "Go Live (Sharing)" else "Go Live…",
                                color = if (isScreenSharing) NeoMumbleTokens.LiveRed else palette.labelPrimary,
                                fontWeight = if (isScreenSharing) FontWeight.SemiBold else FontWeight.Normal,
                            )
                        },
                        leadingIcon = {
                            Icon(
                                imageVector = if (isScreenSharing) Icons.Default.StopScreenShare else Icons.Default.ScreenShare,
                                contentDescription = null,
                                tint = if (isScreenSharing) NeoMumbleTokens.LiveRed else palette.labelPrimary,
                            )
                        },
                        onClick = {
                            onMoreMenuChange(false)
                            onOpenGoLive()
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
                    text = { Text("Refresh", color = palette.labelPrimary) },
                    leadingIcon = {
                        Icon(Icons.Default.Refresh, contentDescription = null, tint = palette.labelPrimary)
                    },
                    onClick = {
                        onMoreMenuChange(false)
                        onRefresh()
                    },
                )
                DropdownMenuItem(
                    text = { Text("Disconnect from Server", color = palette.dangerRed) },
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

    if (showOverflowSignOutConfirm) {
        val isChineseConfirm = ReadReceiptPolicy.isChineseLocale()
        AlertDialog(
            onDismissRequest = { showOverflowSignOutConfirm = false },
            containerColor = palette.secondaryBackground,
            title = {
                Text(
                    text = if (isChineseConfirm) "退出登录并清除凭据？" else "Log Out & Clear Credentials?",
                    color = palette.labelPrimary,
                )
            },
            text = {
                Text(
                    text = if (isChineseConfirm) {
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
                        showOverflowSignOutConfirm = false
                        onSignOutAccount()
                    },
                ) {
                    Text(
                        text = if (isChineseConfirm) "退出登录并清除凭据" else "Sign Out & Clear Credentials",
                        color = palette.dangerRed,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { showOverflowSignOutConfirm = false }) {
                    Text(
                        text = if (isChineseConfirm) "取消" else "Cancel",
                        color = palette.labelSecondary,
                    )
                }
            },
        )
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
    onOpenGoLive: () -> Unit = {},
    onWatchChannelStream: (Channel) -> Unit = {},
    onTapParticipant: (VoiceParticipant) -> Unit,
    onToggleDmSection: () -> Unit = {},
    onOpenNewDm: () -> Unit = {},
    onOpenDmConversation: (peerIdentity: String, displayName: String?) -> Unit = { _, _ -> },
    onToggleIgnoreUser: ((String) -> Unit)? = null,
    onOpenAccountAuth: () -> Unit = {},
    onSignOutAccount: () -> Unit = {},
    onBackToServers: () -> Unit = {},
    listState: LazyListState = rememberLazyListState(),
    collapsedChannelIds: Set<String> = emptySet(),
    onToggleCollapseChannel: (String) -> Unit = {},
    speakingStateFlow: StateFlow<SpeakingState>? = null,
    channelSwitchStateFlow: StateFlow<ChannelSwitchUiState>? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberReducedMotionEnabled()
    val density = LocalDensity.current
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val searchFocusRequester = remember { FocusRequester() }
    var searchState by remember { mutableStateOf(SidebarSearchState(query = state.searchQuery)) }
    val currentSearchQuery by rememberUpdatedState(state.searchQuery)
    val currentSearchState by rememberUpdatedState(searchState)
    val currentOnSearchQueryChange by rememberUpdatedState(onSearchQueryChange)

    LaunchedEffect(state.searchQuery) {
        if (state.searchQuery != currentSearchState.query) {
            searchState = currentSearchState.onQueryChanged(state.searchQuery)
        }
    }

    LaunchedEffect(searchState.focusRequestToken) {
        if (searchState.focusRequestToken > 0L) {
            runCatching { searchFocusRequester.requestFocus() }
            keyboardController?.show()
        }
    }

    val nestedScrollConnection = remember(density, listState) {
        object : NestedScrollConnection {
            override fun onPreScroll(
                available: Offset,
                source: NestedScrollSource,
            ): Offset {
                if (source == NestedScrollSource.UserInput &&
                    available.y < 0f &&
                    currentSearchState.isRevealed &&
                    !currentSearchState.isFocused &&
                    currentSearchState.query.isBlank() &&
                    listState.firstVisibleItemIndex == 0 &&
                    listState.firstVisibleItemScrollOffset == 0
                ) {
                    val deltaDp = with(density) { available.y.toDp().value }
                    val updated = currentSearchState.onPullUpToHide(
                        deltaDp = deltaDp,
                        nowUptimeMs = SystemClock.uptimeMillis(),
                    )
                    if (updated != currentSearchState) {
                        searchState = updated
                    }
                }
                return Offset.Zero
            }

            override fun onPostScroll(
                consumed: Offset,
                available: Offset,
                source: NestedScrollSource,
            ): Offset {
                if (source == NestedScrollSource.UserInput &&
                    available.y > 0f &&
                    listState.firstVisibleItemIndex == 0 &&
                    listState.firstVisibleItemScrollOffset == 0
                ) {
                    val deltaDp = with(density) { available.y.toDp().value }
                    val updated = currentSearchState.onPullAtTop(
                        deltaDp = deltaDp,
                        nowUptimeMs = SystemClock.uptimeMillis(),
                    )
                    if (updated != currentSearchState) {
                        searchState = updated
                    }
                }
                return Offset.Zero
            }

            override suspend fun onPostFling(consumed: Velocity, available: Velocity): Velocity {
                val updated = currentSearchState.onPullRelease()
                if (updated != currentSearchState) {
                    searchState = updated
                }
                return Velocity.Zero
            }
        }
    }

    val rootId = state.serverInfo?.rootChannelId ?: "root"
    val isSearching = state.searchQuery.isNotBlank()
    val rows = remember(
        state.channels,
        state.presenceParticipants,
        state.voiceParticipants,
        state.activeChannelId,
        state.searchQuery,
        collapsedChannelIds,
    ) {
        filterCollapsedChannelRows(
            rows = state.visibleChannelRows,
            collapsedChannelIds = collapsedChannelIds,
            isSearching = isSearching,
        )
    }
    val participantsMap = remember(
        state.presenceParticipants,
        state.voiceParticipants,
        state.activeChannelId,
    ) {
        state.participantsByChannel
    }
    val parentChannelIds = remember(state.channels) {
        precomputeParentChannelIds(state.channels)
    }

    Column(
        modifier = modifier
            .onPreviewKeyEvent { keyEvent ->
                if (keyEvent.type == KeyEventType.KeyDown &&
                    keyEvent.isCtrlPressed &&
                    keyEvent.key == Key.F
                ) {
                    searchState = currentSearchState.onFocusShortcut()
                    true
                } else if (keyEvent.type == KeyEventType.KeyDown &&
                    keyEvent.key == Key.Escape &&
                    currentSearchState.shouldShowBar
                ) {
                    if (currentSearchQuery.isNotEmpty()) {
                        currentOnSearchQueryChange("")
                    }
                    searchState = currentSearchState.onClearAndUnfocus()
                    focusManager.clearFocus()
                    keyboardController?.hide()
                    true
                } else {
                    false
                }
            }
            .nestedScroll(nestedScrollConnection)
            .pointerInput(Unit) {
                detectTapGestures(
                    onTap = {
                        focusManager.clearFocus()
                        keyboardController?.hide()
                        searchState = currentSearchState.onDismissIfEmpty()
                    },
                )
            },
    ) {
        // Hidden-by-default pull-to-reveal capsule search bar (threshold >= 28dp or Ctrl+F)
        AnimatedVisibility(
            visible = searchState.shouldShowBar,
            enter = if (reducedMotion) {
                fadeIn(animationSpec = tween(durationMillis = 120))
            } else {
                expandVertically(
                    animationSpec = spring(dampingRatio = 0.86f, stiffness = Spring.StiffnessMediumLow),
                ) + fadeIn(animationSpec = tween(durationMillis = 160))
            },
            exit = if (reducedMotion) {
                fadeOut(animationSpec = tween(durationMillis = 120))
            } else {
                shrinkVertically(
                    animationSpec = spring(dampingRatio = 0.86f, stiffness = Spring.StiffnessMediumLow),
                ) + fadeOut(animationSpec = tween(durationMillis = 120))
            },
        ) {
            OutlinedTextField(
                value = state.searchQuery,
                onValueChange = { next ->
                    searchState = currentSearchState.onQueryChanged(next)
                    onSearchQueryChange(next)
                },
                leadingIcon = {
                    Icon(
                        imageVector = Icons.Default.Search,
                        contentDescription = null,
                        tint = palette.labelTertiary,
                        modifier = Modifier.size(18.dp),
                    )
                },
                trailingIcon = {
                    if (state.searchQuery.isNotEmpty()) {
                        IconButton(
                            onClick = {
                                onSearchQueryChange("")
                                searchState = currentSearchState.onClearAndUnfocus()
                                focusManager.clearFocus()
                                keyboardController?.hide()
                            },
                        ) {
                            Icon(
                                imageVector = Icons.Default.Close,
                                contentDescription = "Clear search",
                                tint = palette.labelTertiary,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                    }
                },
                placeholder = {
                    Text(
                        text = "Filter channels or users",
                        color = palette.labelTertiary,
                        style = MaterialTheme.typography.bodyMedium,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                singleLine = true,
                shape = glassCapsuleShape(),
                colors = OutlinedTextFieldDefaults.colors(
                    focusedContainerColor = palette.systemGray5,
                    unfocusedContainerColor = palette.systemGray5,
                    focusedBorderColor = palette.accentBlue.copy(alpha = 0.5f),
                    unfocusedBorderColor = Color.Transparent,
                    focusedTextColor = palette.labelPrimary,
                    unfocusedTextColor = palette.labelPrimary,
                ),
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = metrics.paneHorizontalPadding, vertical = 6.dp)
                    .focusRequester(searchFocusRequester)
                    .onFocusChanged { focusState ->
                        searchState = currentSearchState.onFocusChanged(focusState.isFocused)
                    },
            )
        }

        // Borderless beneath the revealed search bar when no hidden-channels bar is visible (#707/#710).
        Box(
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
        ) {
            LazyColumn(
                state = listState,
                modifier = Modifier.fillMaxSize(),
                contentPadding = PaddingValues(
                    start = metrics.paneHorizontalPadding,
                    end = metrics.paneHorizontalPadding,
                    top = 4.dp,
                    bottom = bottomPadding,
                ),
                verticalArrangement = Arrangement.spacedBy(metrics.rowSpacing),
            ) {
                items(
                    items = rows,
                    key = { it.channel.id },
                    contentType = { row ->
                        channelRowContentType(
                            depth = row.depth,
                            hasParticipants = !participantsMap[row.channel.id].isNullOrEmpty(),
                        )
                    },
                ) { row ->
                    val isActive = row.channel.id == state.activeChannelId
                    val participants = participantsMap[row.channel.id].orEmpty()
                    val hasChildren = row.channel.id in parentChannelIds
                    val isCollapsed = !isSearching && hasChildren && row.channel.id in collapsedChannelIds
                    ChannelRowCard(
                        channel = row.channel,
                        depth = row.depth,
                        metrics = metrics,
                        isActive = isActive,
                        channelSwitchStateFlow = channelSwitchStateFlow,
                        reducedMotion = reducedMotion,
                        hasChildren = hasChildren,
                        isCollapsed = isCollapsed,
                        canDelete = row.channel.id != rootId && !hasChildren,
                        liveStreamCount = state.activeLiveCountForChannel(row.channel.id),
                        unreadCount = state.unreadCountForChannel(row.channel.id),
                        mentionUnreadCount = state.mentionUnreadCountForChannel(row.channel.id),
                        allowScreenShare = state.allowScreenShare,
                        participants = if (isCollapsed) emptyList() else participants,
                        speakingStateFlow = speakingStateFlow,
                        localIdentity = state.effectiveLocalIdentity,
                        ignoredIdentities = state.ignoredIdentities,
                        audioOverrideLookup = { state.userAudioOverride(it) },
                        onJoin = { onJoinChannel(row.channel) },
                        onToggleCollapse = { onToggleCollapseChannel(row.channel.id) },
                        onDelete = { onDeleteChannel(row.channel.id) },
                        onOpenGoLive = onOpenGoLive,
                        onWatchLive = { onWatchChannelStream(row.channel) },
                        onTapParticipant = onTapParticipant,
                        onDirectMessageParticipant = { participant ->
                            onOpenDmConversation(participant.id, participant.displayName)
                        },
                        onToggleIgnoreUser = onToggleIgnoreUser,
                    )
                }

                item(
                    key = "direct-messages-section",
                    contentType = ChannelListContentType.DM_SECTION,
                ) {
                    Spacer(modifier = Modifier.height(12.dp))
                    DirectMessageSection(
                        conversations = state.directConversations,
                        activeDirectPeer = state.activeDirectPeer,
                        localIdentity = state.effectiveLocalIdentity,
                        isExpanded = state.isDmSectionExpanded,
                        totalUnreadCount = state.totalDirectUnreadCount,
                        unreadCountLookup = { peerId -> state.unreadCountForDirectPeer(peerId) },
                        isPeerOnlineLookup = { peerId -> state.isPeerOnline(peerId) },
                        onToggleExpanded = onToggleDmSection,
                        onOpenNewDirectMessage = onOpenNewDm,
                        onOpenConversation = onOpenDmConversation,
                        modifier = Modifier.padding(horizontal = 2.dp),
                    )
                }
            }

            MumboScrollEdgeOverlay(
                listState = listState,
                edgeColor = palette.background,
                hasContent = rows.isNotEmpty() || state.directConversations.isNotEmpty(),
                modifier = Modifier.fillMaxSize(),
            )
        }

        // Entrypoint 1: compact static workspace/sidebar identity footer (zero per-row shaders).
        AccountIdentityFooter(
            effectiveLocalIdentity = state.effectiveLocalIdentity,
            activeAuthAccount = state.activeAuthAccount,
            isAuthSessionLocked = state.isAuthSessionLocked,
            onOpenAccountAuth = onOpenAccountAuth,
            onSignOutAccount = onSignOutAccount,
            onBackToServers = onBackToServers,
        )
    }
}

@Composable
private fun rememberReducedMotionEnabled(): Boolean = rememberMochiReducedMotion()

private val EmptyChannelSwitchStateFlow: StateFlow<ChannelSwitchUiState> =
    MutableStateFlow(ChannelSwitchUiState()).asStateFlow()

/**
 * Leaf collector isolating boolean target-highlight changes per channel row so
 * progress float ticks never recompose unrelated rows, participants, or the LazyColumn.
 */
@Composable
private fun ChannelRowSwitchTargetScope(
    channelId: String,
    channelSwitchStateFlow: StateFlow<ChannelSwitchUiState>?,
    content: @Composable (isSwitchingTarget: Boolean) -> Unit,
) {
    val flow = channelSwitchStateFlow
    val isSwitchingTarget = if (flow != null) {
        val perChannelFlow = remember(flow, channelId) {
            flow.map { it.isTargeting(channelId) }.distinctUntilChanged()
        }
        val active by perChannelFlow.collectAsStateWithLifecycle(
            initialValue = flow.value.isTargeting(channelId),
        )
        active
    } else {
        false
    }
    content(isSwitchingTarget)
}

/**
 * Replicates `docs/ui-reference/channel-switch-transition/README.md`:
 * - Hairline `2.5.dp` GPU-composited progress bar (`accentBlue` when switching, `warningOrange` on failure)
 * - Translucent phase status capsule (`12.dp` continuous radius, `10.dp`/`5.dp` padding, `6.dp` spacing)
 * - Human-readable channel display name only (never raw `roomName`)
 * - Reduced-motion fallback (`ANIMATOR_DURATION_SCALE == 0f`): opacity-only enter/exit, static dot, deterministic fill, no shimmer.
 */
@Composable
private fun ChannelSwitchTransitionBanner(
    channelSwitchStateFlow: StateFlow<ChannelSwitchUiState>?,
    reducedMotion: Boolean,
    horizontalPadding: androidx.compose.ui.unit.Dp,
    onRetry: () -> Unit,
    onDismiss: () -> Unit,
) {
    val switchSource = remember(channelSwitchStateFlow) {
        channelSwitchStateFlow ?: EmptyChannelSwitchStateFlow
    }
    val switchState by switchSource.collectAsStateWithLifecycle()
    val switchStatus = switchState.status
    val palette = rememberNeoMumblePalette()
    var lastVisibleStatus by remember { mutableStateOf(switchStatus) }
    if (switchStatus.isVisible) {
        lastVisibleStatus = switchStatus
    }
    val displayStatus = if (switchStatus.isVisible) switchStatus else lastVisibleStatus
    val tint = if (displayStatus.isFailed) palette.warningOrange else palette.accentBlue
    val trackColor = if (palette.isDark) {
        Color.White.copy(alpha = 0.16f)
    } else {
        Color.Black.copy(alpha = 0.10f)
    }
    val targetProgress = displayStatus.clampedProgress

    AnimatedVisibility(
        visible = switchStatus.isVisible,
        enter = if (reducedMotion) fadeIn(tween(160)) else slideInVertically { -it / 2 } + fadeIn(tween(160)),
        exit = if (reducedMotion) fadeOut(tween(160)) else slideOutVertically { -it / 2 } + fadeOut(tween(160)),
    ) {
        Column(
            modifier = Modifier.fillMaxWidth(),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            val capsuleShape = glassRoundedShape(12.dp)
            Box(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = horizontalPadding),
                contentAlignment = Alignment.CenterStart,
            ) {
                Surface(
                    shape = capsuleShape,
                    color = palette.glassElevated,
                    border = palette.glassBorderStroke(),
                    modifier = Modifier
                        .neoGlassShadow(palette, capsuleShape, elevation = 3.dp)
                        .semantics {
                            displayStatus.accessibilitySummary?.let { contentDescription = it }
                        },
                ) {
                    Row(
                        modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        if (displayStatus.isFailed) {
                            Icon(
                                imageVector = Icons.Default.Warning,
                                contentDescription = null,
                                tint = palette.warningOrange,
                                modifier = Modifier.size(13.dp),
                            )
                            Text(
                                text = displayStatus.errorMessage
                                    ?: displayStatus.displayChannelName?.let { "Couldn't switch to $it" }
                                    ?: "Channel switch failed",
                                style = MaterialTheme.typography.labelSmall,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelPrimary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.weight(1f, fill = false),
                            )
                            Surface(
                                shape = glassRoundedShape(6.dp),
                                color = palette.countBadgeBackground,
                                border = palette.glassBorderStroke(),
                                modifier = Modifier
                                    .clickable(onClick = onRetry)
                                    .semantics { contentDescription = "Retry switching channel" },
                            ) {
                                Text(
                                    text = "Retry",
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.labelPrimary,
                                    modifier = Modifier.padding(horizontal = 8.dp, vertical = 2.dp),
                                )
                            }
                            Icon(
                                imageVector = Icons.Default.Close,
                                contentDescription = "Dismiss channel switch error",
                                tint = palette.labelSecondary,
                                modifier = Modifier
                                    .size(14.dp)
                                    .clickable(onClick = onDismiss),
                            )
                        } else {
                            ChannelSwitchRowIndicator(
                                reducedMotion = reducedMotion,
                                tint = palette.accentBlue,
                            )
                            displayStatus.displayChannelName?.let { displayName ->
                                Text(
                                    text = displayName,
                                    style = MaterialTheme.typography.labelSmall,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                    modifier = Modifier.weight(1f, fill = false),
                                )
                            }
                            Text(
                                text = displayStatus.phase.statusLabel.ifEmpty { "Switching…" },
                                style = MaterialTheme.typography.labelSmall,
                                color = palette.labelSecondary,
                                maxLines = 1,
                            )
                            Text(
                                text = "${(targetProgress * 100f).roundToInt()}%",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Normal,
                                color = palette.labelSecondary,
                                style = MaterialTheme.typography.labelSmall.copy(
                                    fontFeatureSettings = "tnum",
                                ),
                            )
                        }
                    }
                }
            }

            ChannelSwitchProgressBar(
                targetProgress = targetProgress,
                tint = tint,
                trackColor = trackColor,
                isFailed = displayStatus.isFailed,
                reducedMotion = reducedMotion,
            )
        }
    }
}

@Composable
private fun ChannelSwitchProgressBar(
    targetProgress: Float,
    tint: Color,
    trackColor: Color,
    isFailed: Boolean,
    reducedMotion: Boolean,
    modifier: Modifier = Modifier,
) {
    val animatedProgress = animateFloatAsState(
        targetValue = targetProgress,
        animationSpec = if (reducedMotion) {
            tween(durationMillis = 160)
        } else {
            // SwiftUI `spring(response: 0.42, dampingFraction: 0.92)`.
            spring(dampingRatio = 0.92f, stiffness = 224f)
        },
        label = "channelSwitchProgress",
    )
    val showShimmer = !reducedMotion && !isFailed
    val shimmerProgress = if (showShimmer) {
        val transition = rememberInfiniteTransition(label = "channelSwitchShimmer")
        transition.animateFloat(
            initialValue = -0.32f,
            targetValue = 1.0f,
            animationSpec = infiniteRepeatable(
                animation = tween(durationMillis = 1100, easing = LinearEasing),
                repeatMode = RepeatMode.Restart,
            ),
            label = "channelSwitchShimmerOffset",
        )
    } else {
        null
    }
    val shimmerBrush = remember {
        Brush.horizontalGradient(
            colors = listOf(
                Color.White.copy(alpha = 0f),
                Color.White.copy(alpha = 0.55f),
                Color.White.copy(alpha = 0f),
            ),
        )
    }
    val percentInt = (targetProgress * 100f).roundToInt()

    Box(
        modifier = modifier
            .fillMaxWidth()
            .height(2.5.dp)
            .clip(CircleShape)
            .background(trackColor)
            .semantics {
                contentDescription = "Channel switch progress"
                stateDescription = "$percentInt percent"
            },
    ) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .graphicsLayer {
                    scaleX = (if (reducedMotion) targetProgress else animatedProgress.value)
                        .coerceIn(0f, 1f)
                    transformOrigin = TransformOrigin(0f, 0.5f)
                }
                .clip(CircleShape)
                .background(tint),
        ) {
            if (shimmerProgress != null) {
                Box(
                    modifier = Modifier
                        .fillMaxHeight()
                        .fillMaxWidth(0.32f)
                        .graphicsLayer {
                            val parentSpan = size.width / 0.32f
                            translationX = shimmerProgress.value * parentSpan
                        }
                        .background(shimmerBrush),
                )
            }
        }
    }
}

@Composable
private fun ChannelSwitchRowIndicator(
    reducedMotion: Boolean,
    tint: Color,
) {
    if (reducedMotion) {
        Box(
            modifier = Modifier
                .size(8.dp)
                .clip(CircleShape)
                .background(tint)
                .semantics { contentDescription = "Switching channel" },
        )
    } else {
        CircularProgressIndicator(
            color = tint,
            trackColor = tint.copy(alpha = 0.22f),
            strokeWidth = 1.75.dp,
            strokeCap = StrokeCap.Round,
            modifier = Modifier
                .size(13.dp)
                .semantics { contentDescription = "Switching channel" },
        )
    }
}

@Composable
private fun RestrictedLockSlashIcon(
    tint: Color,
    description: String?,
    modifier: Modifier = Modifier,
) {
    Canvas(
        modifier = modifier.semantics {
            if (description != null) {
                contentDescription = description
            }
        },
    ) {
        val sx = size.width / 24f
        val sy = size.height / 24f
        val strokeWidth = (1.8f * ((sx + sy) * 0.5f)).coerceAtLeast(1f)
        val stroke = Stroke(width = strokeWidth, cap = StrokeCap.Round)

        val shackle = Path().apply {
            moveTo(8f * sx, 10.5f * sy)
            lineTo(8f * sx, 7.5f * sy)
            cubicTo(8f * sx, 4.8f * sy, 9.8f * sx, 3.2f * sy, 12f * sx, 3.2f * sy)
            cubicTo(14.2f * sx, 3.2f * sy, 16f * sx, 4.8f * sy, 16f * sx, 7.5f * sy)
            lineTo(16f * sx, 10.5f * sy)
        }
        drawPath(path = shackle, color = tint, style = stroke)

        drawRoundRect(
            color = tint,
            topLeft = Offset(5.5f * sx, 10.5f * sy),
            size = Size(13f * sx, 10f * sy),
            cornerRadius = CornerRadius(2.5f * sx, 2.5f * sy),
            style = stroke,
        )

        drawLine(
            color = tint,
            start = Offset(4f * sx, 4f * sy),
            end = Offset(20f * sx, 20f * sy),
            strokeWidth = strokeWidth,
            cap = StrokeCap.Round,
        )
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ChannelRowCard(
    channel: Channel,
    depth: Int,
    metrics: NeoMumbleMetrics,
    isActive: Boolean,
    channelSwitchStateFlow: StateFlow<ChannelSwitchUiState>? = null,
    reducedMotion: Boolean,
    hasChildren: Boolean,
    isCollapsed: Boolean = false,
    canDelete: Boolean,
    liveStreamCount: Int = 0,
    unreadCount: Int = 0,
    mentionUnreadCount: Int = 0,
    allowScreenShare: Boolean = true,
    participants: List<VoiceParticipant>,
    speakingStateFlow: StateFlow<SpeakingState>? = null,
    localIdentity: String? = null,
    ignoredIdentities: Set<String> = emptySet(),
    audioOverrideLookup: (String) -> UserAudioOverride,
    onJoin: () -> Unit,
    onToggleCollapse: () -> Unit = {},
    onDelete: () -> Unit,
    onOpenGoLive: () -> Unit = {},
    onWatchLive: () -> Unit = {},
    onTapParticipant: (VoiceParticipant) -> Unit,
    onDirectMessageParticipant: ((VoiceParticipant) -> Unit)? = null,
    onToggleIgnoreUser: ((String) -> Unit)? = null,
) {
    val palette = rememberNeoMumblePalette()
    val haptics = LocalHapticFeedback.current
    val shape = glassRoundedShape(metrics.rowCornerRadius)
    var showContextMenu by remember { mutableStateOf(false) }
    var showDeleteConfirm by remember { mutableStateOf(false) }
    val presentation = remember(channel.myPermissions?.enter, channel.hasPassword, hasChildren, isCollapsed) {
        ChannelRowPresentation.resolve(
            channel = channel,
            hasChildren = hasChildren,
            isCollapsed = isCollapsed,
        )
    }
    val isFull = channel.maxUsers > 0 && participants.size >= channel.maxUsers
    val baseTitleSize = MaterialTheme.typography.bodyLarge.fontSize
        .takeIf { it != TextUnit.Unspecified } ?: 16.sp
    val titleFontSize = (baseTitleSize.value + presentation.titleFontSizeDeltaSp).sp
    val unreadBadgeText = ReadReceiptPolicy.formatUnreadBadge(unreadCount)
    val onRowClick: () -> Unit = when (presentation.kind) {
        ChannelPresentationKind.CATEGORY_FOLDER -> onToggleCollapse
        ChannelPresentationKind.RESTRICTED_CHANNEL -> ({})
        ChannelPresentationKind.CHANNEL,
        ChannelPresentationKind.PASSWORD_CHANNEL,
        -> onJoin
    }
    val onRowDoubleClick: (() -> Unit)? = when (presentation.kind) {
        ChannelPresentationKind.CATEGORY_FOLDER -> onToggleCollapse
        ChannelPresentationKind.RESTRICTED_CHANNEL -> ({})
        ChannelPresentationKind.CHANNEL,
        ChannelPresentationKind.PASSWORD_CHANNEL,
        -> null
    }
    val rowClickLabel = when (presentation.kind) {
        ChannelPresentationKind.CATEGORY_FOLDER -> if (isCollapsed) "Expand category" else "Collapse category"
        ChannelPresentationKind.RESTRICTED_CHANNEL -> null
        ChannelPresentationKind.CHANNEL,
        ChannelPresentationKind.PASSWORD_CHANNEL,
        -> if (isActive) "Rejoin channel" else "Join channel"
    }
    val hasLeadingMenuActions = presentation.showsJoinMenuAction ||
        (isActive && allowScreenShare) ||
        liveStreamCount > 0

    Column(
        modifier = Modifier
            .fillMaxWidth()
            .padding(start = metrics.indentUnit * depth, top = presentation.topPaddingDp.dp),
        verticalArrangement = Arrangement.spacedBy(metrics.rowSpacing),
    ) {
        ChannelRowSwitchTargetScope(
            channelId = channel.id,
            channelSwitchStateFlow = channelSwitchStateFlow,
        ) { isSwitchingTarget ->
            val isHighlighted = isActive || isSwitchingTarget
            val showsCardSurface = presentation.usesCardSurfaceWhenUnselected || isHighlighted
            val targetRowBg = when {
                isActive || isSwitchingTarget -> palette.activeChannelTint
                showsCardSurface -> palette.normalRowTint
                else -> Color.Transparent
            }
            val targetBorderColor = when {
                isActive -> palette.activeChannelBorder
                isSwitchingTarget -> palette.accentBlue.copy(alpha = 0.45f)
                else -> palette.glassBorder
            }
            val rowBg by animateColorAsState(
                targetValue = targetRowBg,
                animationSpec = MumboMotionTokens.colorSpec(
                    kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
                    reducedMotion = reducedMotion,
                ),
                label = "channelRowBg",
            )
            val borderColor by animateColorAsState(
                targetValue = targetBorderColor,
                animationSpec = MumboMotionTokens.colorSpec(
                    kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
                    reducedMotion = reducedMotion,
                ),
                label = "channelRowBorder",
            )
            val rowBorder = if (showsCardSurface) palette.glassBorderStroke(borderColor) else null
            val channelTitleColor = when {
                isActive -> palette.activeChannelTitle
                isSwitchingTarget -> palette.accentBlue
                presentation.usesSecondaryTitle -> palette.labelSecondary
                else -> palette.labelPrimary
            }
            val leadingIconTint = when {
                isActive -> palette.activeChannelTitle
                isSwitchingTarget -> palette.accentBlue
                presentation.kind == ChannelPresentationKind.CATEGORY_FOLDER ->
                    palette.labelSecondary.copy(alpha = presentation.leadingIconAlpha)
                presentation.kind == ChannelPresentationKind.RESTRICTED_CHANNEL ->
                    palette.labelSecondary.copy(alpha = presentation.leadingIconAlpha)
                else -> palette.labelPrimary
            }
            var lastLiveStreamCount by remember(channel.id) { mutableIntStateOf(liveStreamCount.coerceAtLeast(1)) }
            if (liveStreamCount > 0) {
                lastLiveStreamCount = liveStreamCount
            }
            var lastMentionCount by remember(channel.id) { mutableIntStateOf(mentionUnreadCount.coerceAtLeast(1)) }
            if (mentionUnreadCount > 0) {
                lastMentionCount = mentionUnreadCount
            }
            var lastUnreadCount by remember(channel.id) { mutableIntStateOf(unreadCount.coerceAtLeast(1)) }
            if (unreadCount > 0) {
                lastUnreadCount = unreadCount
            }
            Box {
            Surface(
                shape = shape,
                color = rowBg,
                border = rowBorder,
                modifier = Modifier
                    .fillMaxWidth()
                    .heightIn(min = metrics.rowMinHeight)
                    .then(
                        if (showsCardSurface) {
                            Modifier.neoGlassShadow(palette, shape, elevation = 3.dp)
                        } else {
                            Modifier
                        },
                    )
                    .graphicsLayer { alpha = presentation.restingRowAlpha }
                    .combinedClickable(
                        onClickLabel = rowClickLabel,
                        onLongClickLabel = "Channel options",
                        onClick = onRowClick,
                        onDoubleClick = onRowDoubleClick,
                        onLongClick = {
                            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            showContextMenu = true
                        },
                    ),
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
                        val chevronRotation by animateFloatAsState(
                            targetValue = MumboMotionTokens.disclosureChevronDegrees(isExpanded = !isCollapsed),
                            animationSpec = MumboMotionTokens.floatSpec(
                                kind = MumboMotionTokenKind.INTERACTIVE_PRESS,
                                reducedMotion = reducedMotion,
                            ),
                            label = "channelChevronRotation",
                        )
                        Icon(
                            imageVector = Icons.Default.ChevronRight,
                            contentDescription = if (isCollapsed) {
                                "Expand ${channel.name}"
                            } else {
                                "Collapse ${channel.name}"
                            },
                            tint = when {
                                isActive -> palette.labelPrimary
                                presentation.kind.isCategoryFolder ->
                                    palette.labelSecondary.copy(alpha = presentation.chevronAlpha)
                                else -> palette.labelTertiary
                            },
                            modifier = Modifier
                                .size(16.dp)
                                .graphicsLayer { rotationZ = chevronRotation }
                                .clickable(onClick = onToggleCollapse),
                        )
                    } else {
                        Spacer(modifier = Modifier.width(16.dp))
                    }
                    val iconSize = (16f + presentation.leadingIconSizeDeltaDp).dp
                    when (presentation.leadingIconKind) {
                        ChannelLeadingIconKind.HASH -> Icon(
                            imageVector = Icons.Default.Tag,
                            contentDescription = null,
                            tint = leadingIconTint,
                            modifier = Modifier.size(iconSize),
                        )

                        ChannelLeadingIconKind.FOLDER_OPEN -> Icon(
                            imageVector = Icons.Outlined.FolderOpen,
                            contentDescription = presentation.kind.accessibilityLabel,
                            tint = leadingIconTint,
                            modifier = Modifier.size(iconSize),
                        )

                        ChannelLeadingIconKind.FOLDER_CLOSED -> Icon(
                            imageVector = Icons.Default.Folder,
                            contentDescription = presentation.kind.accessibilityLabel,
                            tint = leadingIconTint,
                            modifier = Modifier.size(iconSize),
                        )

                        ChannelLeadingIconKind.LOCK_SLASH -> RestrictedLockSlashIcon(
                            tint = leadingIconTint,
                            description = presentation.kind.accessibilityLabel,
                            modifier = Modifier.size(iconSize),
                        )
                    }
                    Column(modifier = Modifier.weight(1f)) {
                        Text(
                            text = channel.name,
                            style = MaterialTheme.typography.bodyLarge.copy(fontSize = titleFontSize),
                            fontWeight = if (isActive || isSwitchingTarget || unreadBadgeText != null) {
                                FontWeight.SemiBold
                            } else {
                                presentation.titleFontWeight
                            },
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
                    if (isSwitchingTarget) {
                        ChannelSwitchRowIndicator(
                            reducedMotion = reducedMotion,
                            tint = palette.accentBlue,
                        )
                    }
                    if (presentation.showsTrailingPasswordBadge) {
                        Icon(
                            imageVector = Icons.Default.Lock,
                            contentDescription = "Password required",
                            tint = palette.warningOrange,
                            modifier = Modifier.size(13.dp),
                        )
                    }
                    if (channel.isExplicitlySplitConfigured) {
                        val streamTag = channel.normalizedStreamNodeId ?: "split"
                        Surface(
                            shape = CircleShape,
                            color = palette.accentBlue.copy(alpha = 0.14f),
                            border = BorderStroke(1.dp, palette.accentBlue.copy(alpha = 0.28f)),
                            modifier = Modifier.semantics {
                                contentDescription = "Split Live-Stream node $streamTag"
                            },
                        ) {
                            Row(
                                modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.5.dp),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(2.dp),
                            ) {
                                Icon(
                                    imageVector = Icons.Default.AltRoute,
                                    contentDescription = null,
                                    tint = palette.accentBlue,
                                    modifier = Modifier.size(9.dp),
                                )
                                Text(
                                    text = streamTag,
                                    fontSize = 8.sp,
                                    fontWeight = FontWeight.SemiBold,
                                    color = palette.accentBlue,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                        }
                    } else if (channel.normalizedVoiceNodeId != null) {
                        val voiceTag = channel.normalizedVoiceNodeId.orEmpty()
                        Surface(
                            shape = CircleShape,
                            color = palette.countBadgeBackground,
                            modifier = Modifier.semantics {
                                contentDescription = "Voice node $voiceTag"
                            },
                        ) {
                            Text(
                                text = voiceTag,
                                fontSize = 8.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelSecondary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                                modifier = Modifier.padding(horizontal = 5.dp, vertical = 1.5.dp),
                            )
                        }
                    }
                    AnimatedVisibility(
                        visible = liveStreamCount > 0,
                        enter = MumboMotionTokens.badgePopEnter(reducedMotion),
                        exit = MumboMotionTokens.badgePopExit(reducedMotion),
                    ) {
                        LiveBadgePill(count = if (liveStreamCount > 0) liveStreamCount else lastLiveStreamCount)
                    }
                    AnimatedVisibility(
                        visible = mentionUnreadCount > 0,
                        enter = MumboMotionTokens.badgePopEnter(reducedMotion),
                        exit = MumboMotionTokens.badgePopExit(reducedMotion),
                    ) {
                        MentionUnreadBadge(mentionCount = if (mentionUnreadCount > 0) mentionUnreadCount else lastMentionCount)
                    }
                    AnimatedVisibility(
                        visible = unreadBadgeText != null,
                        enter = MumboMotionTokens.badgePopEnter(reducedMotion),
                        exit = MumboMotionTokens.badgePopExit(reducedMotion),
                    ) {
                        val displayedUnread = if (unreadCount > 0) unreadCount else lastUnreadCount
                        val displayedText = ReadReceiptPolicy.formatUnreadBadge(displayedUnread) ?: ""
                        Surface(
                            shape = CircleShape,
                            color = palette.unreadBadgeBackground,
                            modifier = Modifier
                                .defaultMinSize(
                                    minWidth = NeoMumbleTokens.UnreadBadgeMinSize,
                                    minHeight = NeoMumbleTokens.UnreadBadgeMinSize,
                                )
                                .semantics {
                                    contentDescription = "$unreadCount unread messages"
                                },
                        ) {
                            Box(
                                contentAlignment = Alignment.Center,
                                modifier = Modifier.padding(
                                    horizontal = if (displayedUnread >= 10) {
                                        NeoMumbleTokens.UnreadBadgeWideHorizontalPadding
                                    } else {
                                        0.dp
                                    },
                                ),
                            ) {
                                AnimatedContent(
                                    targetState = displayedText,
                                    transitionSpec = {
                                        MumboMotionTokens.numericCountContentTransform(
                                            reducedMotion = reducedMotion,
                                            increasing = true,
                                        )
                                    },
                                    label = "channelUnreadBadgeCount",
                                ) { textValue ->
                                    Text(
                                        text = textValue,
                                        fontSize = 10.sp,
                                        fontWeight = FontWeight.Bold,
                                        color = palette.unreadBadgeContent,
                                        style = MaterialTheme.typography.labelSmall.copy(
                                            fontFeatureSettings = "tnum",
                                        ),
                                    )
                                }
                            }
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
                }
            }

            DropdownMenu(
                expanded = showContextMenu,
                onDismissRequest = { showContextMenu = false },
                containerColor = palette.secondaryBackground,
            ) {
                if (presentation.showsJoinMenuAction) {
                    DropdownMenuItem(
                        text = {
                            Text(
                                text = if (isActive) "Rejoin Channel" else "Join Channel",
                                color = palette.labelPrimary,
                            )
                        },
                        leadingIcon = {
                            Icon(Icons.Default.Login, contentDescription = null, tint = palette.accentBlue)
                        },
                        onClick = {
                            showContextMenu = false
                            onJoin()
                        },
                    )
                }
                if (isActive && allowScreenShare) {
                    DropdownMenuItem(
                        text = { Text("Go Live…", color = palette.labelPrimary) },
                        leadingIcon = {
                            Icon(Icons.Default.Sensors, contentDescription = null, tint = palette.labelPrimary)
                        },
                        onClick = {
                            showContextMenu = false
                            onOpenGoLive()
                        },
                    )
                }
                if (liveStreamCount > 0) {
                    DropdownMenuItem(
                        text = { Text("Watch Live", color = palette.labelPrimary) },
                        leadingIcon = {
                            Icon(Icons.Default.ScreenShare, contentDescription = null, tint = NeoMumbleTokens.LiveRed)
                        },
                        onClick = {
                            showContextMenu = false
                            onWatchLive()
                        },
                    )
                }
                if (hasLeadingMenuActions) {
                    HorizontalDivider(color = palette.glassBorder)
                }
                DropdownMenuItem(
                    text = {
                        Text(
                            text = "Delete Channel",
                            color = if (canDelete) palette.dangerRed else palette.labelTertiary,
                        )
                    },
                    leadingIcon = {
                        Icon(
                            imageVector = Icons.Default.Delete,
                            contentDescription = null,
                            tint = if (canDelete) palette.dangerRed else palette.labelTertiary,
                        )
                    },
                    enabled = canDelete,
                    onClick = {
                        showContextMenu = false
                        showDeleteConfirm = true
                    },
                )
            }
        }
        }

        if (showDeleteConfirm) {
            AlertDialog(
                onDismissRequest = { showDeleteConfirm = false },
                containerColor = palette.secondaryBackground,
                title = { Text("Delete Channel?", color = palette.labelPrimary) },
                text = {
                    Text(
                        text = "This will permanently delete #${channel.name}.",
                        color = palette.labelSecondary,
                    )
                },
                confirmButton = {
                    TextButton(
                        onClick = {
                            showDeleteConfirm = false
                            onDelete()
                        },
                    ) {
                        Text("Delete", color = palette.dangerRed, fontWeight = FontWeight.SemiBold)
                    }
                },
                dismissButton = {
                    TextButton(onClick = { showDeleteConfirm = false }) {
                        Text("Cancel", color = palette.labelSecondary)
                    }
                },
            )
        }

        // Participant glass rows with speaking rings & per-user gain badges
        if (participants.isNotEmpty()) {
            participants.forEach { participant ->
                val isSelf = !localIdentity.isNullOrBlank() && participant.id.trim() == localIdentity.trim()
                ParticipantRowCard(
                    participant = participant,
                    metrics = metrics,
                    audioOverride = audioOverrideLookup(participant.id),
                    onClick = { onTapParticipant(participant) },
                    reducedMotion = reducedMotion,
                    isSelf = isSelf,
                    speakingStateFlow = speakingStateFlow,
                    canDirectMessage = !isSelf && onDirectMessageParticipant != null,
                    onDirectMessage = onDirectMessageParticipant?.let { dm -> { dm(participant) } },
                    isIgnored = participant.id.trim() in ignoredIdentities,
                    onToggleIgnore = if (!isSelf && onToggleIgnoreUser != null) {
                        { onToggleIgnoreUser(participant.id) }
                    } else {
                        null
                    },
                )
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ParticipantRowCard(
    participant: VoiceParticipant,
    metrics: NeoMumbleMetrics,
    audioOverride: UserAudioOverride,
    onClick: () -> Unit,
    reducedMotion: Boolean = false,
    isSelf: Boolean = false,
    speakingStateFlow: StateFlow<SpeakingState>? = null,
    canDirectMessage: Boolean = false,
    onDirectMessage: (() -> Unit)? = null,
    isIgnored: Boolean = false,
    onToggleIgnore: (() -> Unit)? = null,
) {
    val palette = rememberNeoMumblePalette()
    val haptics = LocalHapticFeedback.current
    val shape = glassRoundedShape(metrics.rowCornerRadius)
    var showMenu by remember { mutableStateOf(false) }
    val isTalking = if (speakingStateFlow != null) {
        val perUserFlow = remember(speakingStateFlow, participant.id) {
            speakingStateFlow.map { participant.id in it.activeSpeakerIds }.distinctUntilChanged()
        }
        val active by perUserFlow.collectAsStateWithLifecycle(
            initialValue = participant.talkingState == TalkingState.Talking,
        )
        active
    } else {
        participant.talkingState == TalkingState.Talking
    }
    val volumePercent = (audioOverride.volume * 100).roundToInt()
    val showVolumeBadge = abs(audioOverride.volume - UserAudioOverride.DEFAULT_VOLUME) > 0.01f
    val avatarUrl = participant.avatarUrl?.trim()?.takeIf { it.isNotEmpty() }
    val glowAlpha by animateFloatAsState(
        targetValue = if (isTalking) 1f else 0f,
        animationSpec = if (reducedMotion) tween(durationMillis = 0) else tween(durationMillis = 100),
        label = "participantTalkingGlow",
    )

    // NeoMumble v3: zero green speaking border or fill on the row Surface.
    Box(modifier = Modifier.fillMaxWidth()) {
        Surface(
            shape = shape,
            color = palette.userRowTint,
            border = palette.glassBorderStroke(palette.userRowBorder),
            modifier = Modifier
                .fillMaxWidth()
                .padding(start = metrics.indentUnit)
                .heightIn(min = metrics.rowMinHeight)
                .neoGlassShadow(palette, shape, elevation = 2.dp)
                .combinedClickable(
                    onClick = onClick,
                    onLongClick = {
                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                        showMenu = true
                    },
                ),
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
            if (avatarUrl == null) {
                // Missing avatar: bare Person silhouette with NO circle fill or border.
                Box(
                    modifier = Modifier
                        .size(24.dp)
                        .drawBehind {
                            if (glowAlpha > 0.01f) {
                                val radius = size.maxDimension * 0.78f
                                drawCircle(
                                    brush = Brush.radialGradient(
                                        colors = listOf(
                                            palette.activeGreen.copy(alpha = 0.56f * glowAlpha),
                                            Color.Transparent,
                                        ),
                                        center = center,
                                        radius = radius,
                                    ),
                                    radius = radius,
                                    center = center,
                                )
                            }
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = Icons.Default.Person,
                        contentDescription = null,
                        tint = if (isTalking) palette.activeGreen else palette.labelSecondary,
                        modifier = Modifier.size(18.dp),
                    )
                }
            } else {
                // Present avatar: circular avatar with green ring + soft green edge glow only when speaking.
                val initial = participant.displayName.trim().firstOrNull()?.uppercaseChar()?.toString() ?: "?"
                Box(
                    modifier = Modifier
                        .size(24.dp)
                        .drawBehind {
                            if (glowAlpha > 0.01f) {
                                val radius = size.maxDimension * 0.85f
                                drawCircle(
                                    brush = Brush.radialGradient(
                                        colors = listOf(
                                            palette.activeGreen.copy(alpha = 0.62f * glowAlpha),
                                            Color.Transparent,
                                        ),
                                        center = center,
                                        radius = radius,
                                    ),
                                    radius = radius,
                                    center = center,
                                )
                            }
                        }
                        .clip(CircleShape)
                        .background(if (isSelf) palette.selfAccent else palette.accentBlue)
                        .border(
                            width = if (isTalking) 1.75.dp else 0.dp,
                            color = if (isTalking) palette.activeGreen else Color.Transparent,
                            shape = CircleShape,
                        ),
                    contentAlignment = Alignment.Center,
                ) {
                    Text(
                        text = initial,
                        fontSize = 11.sp,
                        fontWeight = FontWeight.Bold,
                        color = if (isSelf && palette.isDark) Color(0xFF001F2E) else Color.White,
                    )
                }
            }

            Text(
                text = participant.displayName,
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = if (isTalking || isSelf) FontWeight.SemiBold else FontWeight.Medium,
                color = when {
                    isTalking -> palette.activeGreen
                    isSelf -> palette.selfAccent
                    else -> palette.accentBlue
                },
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

        DropdownMenu(
            expanded = showMenu,
            onDismissRequest = { showMenu = false },
            containerColor = palette.secondaryBackground,
        ) {
            if (canDirectMessage && onDirectMessage != null) {
                DropdownMenuItem(
                    text = {
                        Text(
                            text = if (ReadReceiptPolicy.isChineseLocale()) "私聊" else "Direct Message",
                            color = palette.labelPrimary,
                        )
                    },
                    leadingIcon = {
                        Icon(
                            imageVector = Icons.AutoMirrored.Filled.Message,
                            contentDescription = null,
                            tint = palette.accentBlue,
                        )
                    },
                    onClick = {
                        showMenu = false
                        onDirectMessage()
                    },
                )
            }
            DropdownMenuItem(
                text = {
                    Text(
                        text = if (ReadReceiptPolicy.isChineseLocale()) "音频设置" else "Audio Settings",
                        color = palette.labelPrimary,
                    )
                },
                leadingIcon = {
                    Icon(
                        imageVector = Icons.Default.Tune,
                        contentDescription = null,
                        tint = palette.labelSecondary,
                    )
                },
                onClick = {
                    showMenu = false
                    onClick()
                },
            )
            if (onToggleIgnore != null) {
                HorizontalDivider(color = palette.glassBorder)
                DropdownMenuItem(
                    text = {
                        Text(
                            text = if (isIgnored) {
                                if (ReadReceiptPolicy.isChineseLocale()) "取消忽略" else "Unignore"
                            } else {
                                if (ReadReceiptPolicy.isChineseLocale()) "忽略" else "Ignore"
                            },
                            color = if (isIgnored) palette.warningOrange else palette.labelPrimary,
                        )
                    },
                    leadingIcon = {
                        Icon(
                            imageVector = Icons.Default.Block,
                            contentDescription = null,
                            tint = if (isIgnored) palette.warningOrange else palette.labelSecondary,
                        )
                    },
                    onClick = {
                        showMenu = false
                        onToggleIgnore()
                    },
                )
            }
        }
    }
}

@Composable
private fun CreateChannelDialog(
    parentChannelId: String,
    canEditMediaNodes: Boolean = false,
    mediaNodes: List<MediaNodeSummary> = emptyList(),
    onDismiss: () -> Unit,
    onCreate: (name: String, description: String, voiceNodeId: String?, streamNodeId: String?) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    var name by remember { mutableStateOf("") }
    var description by remember { mutableStateOf("") }
    var selectedVoiceNodeId by remember { mutableStateOf("") }
    var selectedStreamNodeId by remember { mutableStateOf("") }

    val eligibleVoiceNodes = remember(mediaNodes, selectedVoiceNodeId) {
        mediaNodes.filter {
            (it.enabled && it.supports(MediaNodeCapability.VOICE)) || it.id == selectedVoiceNodeId
        }
    }
    val eligibleStreamNodes = remember(mediaNodes, selectedStreamNodeId) {
        mediaNodes.filter {
            (it.enabled && it.supports(MediaNodeCapability.STREAM)) || it.id == selectedStreamNodeId
        }
    }
    val isSplitSelected = selectedStreamNodeId.isNotEmpty() && selectedStreamNodeId != selectedVoiceNodeId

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
                if (canEditMediaNodes && mediaNodes.isNotEmpty()) {
                    Spacer(modifier = Modifier.height(4.dp))
                    Text(
                        text = "Media Nodes",
                        style = MaterialTheme.typography.labelMedium,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                    )
                    MediaNodePickerRow(
                        label = "Voice Node",
                        selectedNodeId = selectedVoiceNodeId,
                        nodes = eligibleVoiceNodes,
                        onSelectNode = { selectedVoiceNodeId = it },
                    )
                    MediaNodePickerRow(
                        label = "Live-Stream Node",
                        selectedNodeId = selectedStreamNodeId,
                        nodes = eligibleStreamNodes,
                        onSelectNode = { selectedStreamNodeId = it },
                    )
                    if (isSplitSelected) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(6.dp),
                            modifier = Modifier
                                .fillMaxWidth()
                                .clip(RoundedCornerShape(8.dp))
                                .background(palette.accentBlue.copy(alpha = 0.10f))
                                .padding(horizontal = 8.dp, vertical = 6.dp),
                        ) {
                            Icon(
                                imageVector = Icons.Default.AltRoute,
                                contentDescription = null,
                                tint = palette.accentBlue,
                                modifier = Modifier.size(14.dp),
                            )
                            Text(
                                text = "Split routing active: screen share and WHIP run in an isolated Live-Stream room.",
                                fontSize = 11.sp,
                                color = palette.labelSecondary,
                            )
                        }
                    }
                    Text(
                        text = "Leave set to Default Node for standard single-node routing. Assign a separate Live-Stream node to offload video and WHIP traffic.",
                        fontSize = 10.sp,
                        color = palette.labelTertiary,
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    onCreate(
                        name,
                        description,
                        selectedVoiceNodeId.takeIf { it.isNotEmpty() },
                        selectedStreamNodeId.takeIf { it.isNotEmpty() },
                    )
                },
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

@Composable
private fun MediaNodePickerRow(
    label: String,
    selectedNodeId: String,
    nodes: List<MediaNodeSummary>,
    onSelectNode: (String) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    var expanded by remember { mutableStateOf(false) }
    val selectedNode = nodes.firstOrNull { it.id == selectedNodeId }

    Box(modifier = Modifier.fillMaxWidth()) {
        Surface(
            shape = glassRoundedShape(10.dp),
            color = palette.glassSurface,
            border = palette.glassBorderStroke(),
            modifier = Modifier
                .fillMaxWidth()
                .clickable { expanded = true }
                .semantics { contentDescription = label },
        ) {
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(horizontal = 10.dp, vertical = 8.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    text = label,
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelPrimary,
                    maxLines = 1,
                    modifier = Modifier.weight(1f),
                )
                if (selectedNode != null) {
                    NodeHealthIcon(status = selectedNode.healthStatus)
                    Text(
                        text = selectedNode.displayLabel,
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                } else {
                    Text(
                        text = "Default Node",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                    )
                }
                Icon(
                    imageVector = Icons.Default.ExpandMore,
                    contentDescription = null,
                    tint = palette.labelTertiary,
                    modifier = Modifier.size(16.dp),
                )
            }
        }
        DropdownMenu(
            expanded = expanded,
            onDismissRequest = { expanded = false },
        ) {
            DropdownMenuItem(
                text = { Text("Default Node") },
                onClick = {
                    onSelectNode("")
                    expanded = false
                },
            )
            nodes.forEach { node ->
                val suffix = if (node.enabled) "" else " (disabled)"
                DropdownMenuItem(
                    leadingIcon = { NodeHealthIcon(status = node.healthStatus) },
                    text = {
                        Text(
                            text = "${node.displayLabel}$suffix",
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    },
                    onClick = {
                        onSelectNode(node.id)
                        expanded = false
                    },
                )
            }
        }
    }
}

@Composable
private fun NodeHealthIcon(status: MediaNodeHealthStatus) {
    val palette = rememberNeoMumblePalette()
    val (icon, tint) = when (status) {
        MediaNodeHealthStatus.HEALTHY -> Icons.Default.CheckCircle to palette.activeGreen
        MediaNodeHealthStatus.DEGRADED -> Icons.Default.Warning to palette.warningOrange
        MediaNodeHealthStatus.UNHEALTHY -> Icons.Default.Cancel to palette.dangerRed
        MediaNodeHealthStatus.UNKNOWN -> Icons.Default.HelpOutline to palette.labelSecondary
    }
    Icon(
        imageVector = icon,
        contentDescription = status.wireValue,
        tint = tint,
        modifier = Modifier.size(14.dp),
    )
}
