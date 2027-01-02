package com.mumbo.feature.channels.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.BitmapFactory
import android.net.Uri
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
import androidx.compose.animation.animateColorAsState
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.LinearEasing
import androidx.compose.animation.core.RepeatMode
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloat
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.infiniteRepeatable
import androidx.compose.animation.core.rememberInfiniteTransition
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.interaction.MutableInteractionSource
import androidx.compose.foundation.interaction.collectIsPressedAsState
import androidx.compose.foundation.content.MediaType
import androidx.compose.foundation.content.ReceiveContentListener
import androidx.compose.foundation.content.TransferableContent
import androidx.compose.foundation.content.consume
import androidx.compose.foundation.content.contentReceiver
import androidx.compose.foundation.content.hasMediaType
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.IntrinsicSize
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.WindowInsets
import androidx.compose.foundation.layout.defaultMinSize
import androidx.compose.foundation.layout.fillMaxHeight
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.ime
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.layout.windowInsetsBottomHeight
import androidx.compose.foundation.layout.wrapContentSize
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.text.input.TextFieldLineLimits
import androidx.compose.foundation.text.input.clearText
import androidx.compose.foundation.text.input.rememberTextFieldState
import androidx.compose.foundation.text.selection.SelectionContainer
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Message
import androidx.compose.material.icons.automirrored.filled.Reply
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.AttachFile
import androidx.compose.material.icons.filled.Block
import androidx.compose.material.icons.filled.Bluetooth
import androidx.compose.material.icons.filled.BrokenImage
import androidx.compose.material.icons.filled.ChatBubble
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Group
import androidx.compose.material.icons.filled.Headset
import androidx.compose.material.icons.filled.Image
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.MarkChatRead
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.MicOff
import androidx.compose.material.icons.filled.Mood
import androidx.compose.material.icons.filled.MoreHoriz
import androidx.compose.material.icons.filled.NetworkCheck
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.PhoneInTalk
import androidx.compose.material.icons.filled.PhotoCamera
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.RestartAlt
import androidx.compose.material.icons.filled.ScreenShare
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Sensors
import androidx.compose.material.icons.filled.Speaker
import androidx.compose.material.icons.filled.StopScreenShare
import androidx.compose.material.icons.filled.SwapHoriz
import androidx.compose.material.icons.filled.Tag
import androidx.compose.material.icons.filled.VolumeOff
import androidx.compose.material.icons.filled.VolumeUp
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material.icons.filled.Login
import androidx.compose.material.icons.filled.Verified
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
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
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.layout.positionInRoot
import com.mumbo.feature.channels.ReadReceiptPolicy
import ui.feice.mochi.effect.glass.LocalMochiBackdrop
import ui.feice.mochi.effect.glass.mochiBackdropSource
import ui.feice.mochi.effect.glass.rememberMochiBackdrop
import java.io.File
import androidx.compose.runtime.Composable
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.delay
import com.mumbo.feature.channels.ChatScrollPolicy
import com.mumbo.feature.channels.ChatLinkPolicy
import com.mumbo.feature.channels.ChatHistoryWindowState
import com.mumbo.feature.channels.ChatHistoryWindowPolicy
import com.mumbo.feature.channels.ChatComposerPolicy
import androidx.compose.ui.text.TextLinkStyles
import androidx.compose.ui.text.LinkAnnotation
import androidx.compose.ui.platform.LocalUriHandler
import androidx.compose.ui.layout.onSizeChanged
import androidx.compose.ui.layout.boundsInWindow
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.runtime.snapshotFlow
import androidx.compose.runtime.withFrameNanos
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.expandVertically
import android.widget.Toast
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.lifecycle.compose.collectAsStateWithLifecycle
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.FocusRequester
import androidx.compose.ui.focus.focusRequester
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.SolidColor
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.drawscope.Stroke
import androidx.compose.ui.graphics.drawscope.clipRect
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.key.Key
import androidx.compose.ui.input.key.KeyEventType
import androidx.compose.ui.input.key.isAltPressed
import androidx.compose.ui.input.key.isCtrlPressed
import androidx.compose.ui.input.key.isMetaPressed
import androidx.compose.ui.input.key.isShiftPressed
import androidx.compose.ui.input.key.key
import androidx.compose.ui.input.key.onPreviewKeyEvent
import androidx.compose.ui.input.key.type
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.PointerEventType
import androidx.compose.ui.input.pointer.isSecondaryPressed
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalFocusManager
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalSoftwareKeyboardController
import androidx.compose.ui.platform.LocalTextToolbar
import androidx.compose.ui.platform.TextToolbar
import androidx.compose.ui.platform.TextToolbarStatus
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.clearAndSetSemantics
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.heading
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.zIndex
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.TextLayoutResult
import androidx.compose.ui.text.TextRange
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.input.KeyboardType
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.DpOffset
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.mumbo.core.mcp.MediaConnectionQuality
import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.feature.channels.camera.ComposerCameraMenuPolicy
import com.mumbo.feature.channels.camera.MobileCameraCopy
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.Channel
import com.mumbo.core.network.DownlinkAudioMode
import com.mumbo.core.network.OriginalDownloadState
import com.mumbo.core.network.ReactionSummary
import com.mumbo.core.network.buildChannelTree
import com.mumbo.core.network.filterChannelTree
import com.mumbo.core.network.flattenChannelTree
import com.mumbo.core.network.preferredDisplayHandle
import com.mumbo.core.network.preferredDisplayLabel
import com.mumbo.core.voice.AudioDeviceKind
import com.mumbo.core.voice.DownlinkAudioStatus
import com.mumbo.core.voice.VoiceAudioDevice
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.feature.channels.AudioSettingsState
import com.mumbo.feature.channels.ConcentricPillMetrics
import com.mumbo.feature.channels.MovePasswordPromptState
import com.mumbo.feature.channels.ChannelChatMessage
import com.mumbo.feature.channels.ChannelListContentType
import com.mumbo.feature.channels.ChannelTab
import com.mumbo.feature.channels.ChatTimelineContentType
import com.mumbo.feature.channels.ComposerQuickEditKey
import com.mumbo.feature.channels.ComposerQuickEditKeyAction
import com.mumbo.feature.channels.EmojiOnlyMessageClassifier
import com.mumbo.feature.channels.EmojiOnlyMessageKind
import com.mumbo.feature.channels.EmojiOnlyMessageStyle
import com.mumbo.feature.channels.FeedbackAction
import com.mumbo.feature.channels.FeedbackMessage
import com.mumbo.feature.channels.FeedbackType
import com.mumbo.feature.channels.ResolvedAccountSummary
import com.mumbo.feature.channels.LocalInputMonitorState
import com.mumbo.feature.channels.MentionCandidate
import com.mumbo.feature.channels.MentionToken
import com.mumbo.feature.channels.MentionsAndDmPolicy
import com.mumbo.feature.channels.MessageActionPolicy
import com.mumbo.feature.channels.MessageCopyActionKind
import com.mumbo.feature.channels.MessageCopyActionPolicy
import com.mumbo.feature.channels.MessageDeliveryState
import com.mumbo.feature.channels.MessageReader
import com.mumbo.feature.channels.PendingAttachment
import com.mumbo.feature.channels.PendingAttachmentStatus
import com.mumbo.feature.channels.ReaderInspectorContentType
import com.mumbo.feature.channels.ReaderInspectorModel
import com.mumbo.feature.channels.TransmitMode
import com.mumbo.feature.channels.TypingIndicatorEntry
import com.mumbo.feature.channels.TypingIndicatorPolicy
import com.mumbo.feature.channels.UnreadMember
import com.mumbo.feature.channels.UserAudioOverride
import com.mumbo.feature.channels.VadDetectionMode
import com.mumbo.feature.channels.chatMessageContentType
import com.mumbo.feature.channels.conversationScrollStateKey
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.util.Locale
import kotlin.math.PI
import kotlin.math.abs
import kotlin.math.min
import kotlin.math.roundToInt
import kotlin.math.sin

/**
 * 3-zone VAD audio level meter replicated from `docs/ui-reference/neomumble/design-tokens.md` §3.3
 * and `iphone-preferences-audio-dark.png`.
 * Fixed `24dp` height, `4dp` corner radius, red / yellow / green zones with `0.2f` background
 * and solid foreground, plus two `2dp` wide threshold lines.
 */
@Composable
fun VadAudioMeter(
    level: Float,
    lowerThreshold: Float,
    upperThreshold: Float,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val safeLower = lowerThreshold.coerceIn(0f, 1f)
    val safeUpper = upperThreshold.coerceIn(safeLower, 1f)
    val safeLevel = level.coerceIn(0f, 1f)
    val borderColor = palette.labelSecondary.copy(alpha = 0.25f)
    val markerColor = palette.labelPrimary.copy(alpha = 0.5f)
    val radius = NeoMumbleTokens.VadMeterCornerRadius

    Canvas(
        modifier = modifier
            .fillMaxWidth()
            .height(NeoMumbleTokens.VadMeterHeight)
            .clip(RoundedCornerShape(radius))
            .semantics {
                contentDescription = "VAD level ${(safeLevel * 100).roundToInt()} percent"
            },
    ) {
        val w = size.width
        val h = size.height
        val lowerX = w * safeLower
        val upperX = w * safeUpper
        val levelX = w * safeLevel

        // Background 3 zones (opacity 0.20)
        drawRect(
            color = palette.vadRed.copy(alpha = 0.22f),
            topLeft = Offset.Zero,
            size = Size(lowerX, h),
        )
        drawRect(
            color = palette.vadYellow.copy(alpha = 0.22f),
            topLeft = Offset(lowerX, 0f),
            size = Size((upperX - lowerX).coerceAtLeast(0f), h),
        )
        drawRect(
            color = palette.vadGreen.copy(alpha = 0.22f),
            topLeft = Offset(upperX, 0f),
            size = Size((w - upperX).coerceAtLeast(0f), h),
        )

        // Foreground solid fill clipped to current level
        clipRect(right = levelX) {
            drawRect(
                color = palette.vadRed,
                topLeft = Offset.Zero,
                size = Size(lowerX, h),
            )
            drawRect(
                color = palette.vadYellow,
                topLeft = Offset(lowerX, 0f),
                size = Size((upperX - lowerX).coerceAtLeast(0f), h),
            )
            drawRect(
                color = palette.vadGreen,
                topLeft = Offset(upperX, 0f),
                size = Size((w - upperX).coerceAtLeast(0f), h),
            )
        }

        // Threshold vertical lines (2dp wide, primary@0.5)
        val lineWidthPx = 2.dp.toPx()
        drawLine(
            color = markerColor,
            start = Offset(lowerX, 0f),
            end = Offset(lowerX, h),
            strokeWidth = lineWidthPx,
        )
        drawLine(
            color = markerColor,
            start = Offset(upperX, 0f),
            end = Offset(upperX, h),
            strokeWidth = lineWidthPx,
        )

        // Outer 1dp border
        val strokePx = 1.dp.toPx()
        drawRoundRect(
            color = borderColor,
            cornerRadius = CornerRadius(radius.toPx(), radius.toPx()),
            style = Stroke(width = strokePx),
        )
    }
}

/**
 * Glass toast banner replicated from `design-tokens.md` §3.2 (`24dp` corner radius).
 */
@Composable
fun GlassToastBanner(
    feedback: FeedbackMessage,
    onDismiss: () -> Unit,
    onAction: ((FeedbackAction) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val (tint, icon) = when (feedback.type) {
        FeedbackType.Error -> palette.dangerRed to Icons.Default.ErrorOutline
        FeedbackType.Success -> palette.activeGreen to Icons.Default.CheckCircle
        FeedbackType.Info -> palette.accentBlue to Icons.Default.Info
    }

    MochiStaticGlassChrome(
        fallbackColor = palette.glassElevated,
        cornerRadius = NeoMumbleTokens.ToastCornerRadius,
        border = palette.glassBorderStroke(tint.copy(alpha = if (palette.isDark) 0.45f else 0.30f)),
        shadowElevation = if (palette.isDark) 6.dp else 4.dp,
        shadowColor = palette.toastShadow,
        modifier = modifier
            .widthIn(max = 620.dp)
            .fillMaxWidth(),
    ) {
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 14.dp, vertical = 10.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(10.dp),
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = tint,
                modifier = Modifier.size(20.dp),
            )
            Text(
                text = feedback.message,
                color = palette.labelPrimary,
                style = MaterialTheme.typography.bodyMedium,
                modifier = Modifier.weight(1f),
            )
            val feedbackAction = feedback.action
            val feedbackActionLabel = feedback.actionLabel
            if (feedbackAction != null && !feedbackActionLabel.isNullOrBlank() && onAction != null) {
                Button(
                    onClick = { onAction(feedbackAction) },
                    colors = ButtonDefaults.buttonColors(
                        containerColor = palette.accentBlue,
                        contentColor = Color.White,
                    ),
                    contentPadding = PaddingValues(horizontal = 10.dp, vertical = 2.dp),
                    modifier = Modifier.heightIn(min = 28.dp),
                ) {
                    Text(
                        text = feedbackActionLabel,
                        style = MaterialTheme.typography.labelSmall.copy(fontWeight = FontWeight.SemiBold),
                    )
                }
            }
            IconButton(
                onClick = onDismiss,
                modifier = Modifier.size(28.dp),
            ) {
                Icon(
                    imageVector = Icons.Default.Close,
                    contentDescription = "Dismiss notification",
                    tint = palette.labelSecondary,
                    modifier = Modifier.size(16.dp),
                )
            }
        }
    }
}

/**
 * Bottom floating dual-tab glass capsule (`Channels` / `Messages`) replicated from
 * `iphone-channels-{light,dark}.png`, `iphone-messages-{light,dark}.png`, and
 * `docs/ui-reference/mobile-compact-navigation/README.md`.
 */
@Composable
fun FloatingGlassTabCapsule(
    activeTab: ChannelTab,
    onSelectTab: (ChannelTab) -> Unit,
    messagesUnreadCount: Int = 0,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()

    MochiStaticGlassCapsule(
        fallbackColor = palette.glassElevated,
        border = palette.glassBorderStroke(),
        shadowElevation = 6.dp,
        modifier = modifier,
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 6.dp, vertical = 4.dp),
            horizontalArrangement = Arrangement.spacedBy(4.dp),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            FloatingTabSegment(
                label = "Channels",
                icon = Icons.Default.Group,
                selected = activeTab == ChannelTab.CHANNELS,
                unreadCount = 0,
                onClick = { onSelectTab(ChannelTab.CHANNELS) },
            )
            FloatingTabSegment(
                label = "Messages",
                icon = Icons.Default.ChatBubble,
                selected = activeTab == ChannelTab.MESSAGES,
                unreadCount = messagesUnreadCount,
                onClick = { onSelectTab(ChannelTab.MESSAGES) },
            )
        }
    }
}

internal fun formatTabContentDescription(label: String, unreadCount: Int): String {
    val badge = ReadReceiptPolicy.formatUnreadBadge(unreadCount) ?: return label
    return "$label, $badge unread"
}

@Composable
private fun FloatingTabSegment(
    label: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    selected: Boolean,
    unreadCount: Int = 0,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val reducedMotion = rememberMochiReducedMotion()
    val badgeText = ReadReceiptPolicy.formatUnreadBadge(unreadCount)
    val segmentContentDescription = formatTabContentDescription(label, unreadCount)
    val targetContainerColor = if (selected) {
        if (palette.isDark) Color.White.copy(alpha = 0.14f) else Color.Black.copy(alpha = 0.08f)
    } else {
        Color.Transparent
    }
    val containerColor by animateColorAsState(
        targetValue = targetContainerColor,
        animationSpec = MumboMotionTokens.colorSpec(
            kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
            reducedMotion = reducedMotion,
        ),
        label = "floatingTabBg",
    )
    val contentColor by animateColorAsState(
        targetValue = if (selected) palette.accentBlue else palette.labelPrimary,
        animationSpec = MumboMotionTokens.colorSpec(
            kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
            reducedMotion = reducedMotion,
        ),
        label = "floatingTabFg",
    )
    var lastPositiveUnread by remember { mutableIntStateOf(unreadCount.coerceAtLeast(1)) }
    if (unreadCount > 0) {
        lastPositiveUnread = unreadCount
    }

    Column(
        modifier = Modifier
            .clip(g2CapsuleShape())
            .background(containerColor)
            .selectable(
                selected = selected,
                role = Role.Tab,
                onClick = onClick,
            )
            .semantics(mergeDescendants = true) {
                contentDescription = segmentContentDescription
            }
            .padding(horizontal = 22.dp, vertical = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Box(
            modifier = Modifier.size(20.dp),
            contentAlignment = Alignment.Center,
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = contentColor,
                modifier = Modifier.size(20.dp),
            )
            // Anchor to a 0dp corner box so wide badges ("99+") expand outward without
            // shifting the 20dp icon off-center or getting clamped to 20dp.
            Box(
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .size(0.dp)
                    .wrapContentSize(align = Alignment.TopStart, unbounded = true),
            ) {
                AnimatedVisibility(
                    visible = badgeText != null,
                    enter = MumboMotionTokens.badgePopEnter(reducedMotion),
                    exit = MumboMotionTokens.badgePopExit(reducedMotion),
                ) {
                    val displayedCount = if (unreadCount > 0) unreadCount else lastPositiveUnread
                    val displayedBadgeText = ReadReceiptPolicy.formatUnreadBadge(displayedCount) ?: ""
                    Surface(
                        shape = CircleShape,
                        color = palette.unreadBadgeBackground,
                        modifier = Modifier
                            .offset(x = (-8).dp, y = (-4).dp)
                            .defaultMinSize(
                                minWidth = NeoMumbleTokens.UnreadBadgeMinSize,
                                minHeight = NeoMumbleTokens.UnreadBadgeMinSize,
                            )
                            .clearAndSetSemantics {},
                    ) {
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier.padding(
                                horizontal = if (displayedCount >= 10) {
                                    NeoMumbleTokens.UnreadBadgeWideHorizontalPadding
                                } else {
                                    0.dp
                                },
                            ),
                        ) {
                            AnimatedContent(
                                targetState = displayedBadgeText,
                                transitionSpec = {
                                    MumboMotionTokens.numericCountContentTransform(
                                        reducedMotion = reducedMotion,
                                        increasing = true,
                                    )
                                },
                                label = "floatingTabUnreadCount",
                            ) { textValue ->
                                Text(
                                    text = textValue,
                                    color = palette.unreadBadgeContent,
                                    fontSize = 10.sp,
                                    fontWeight = FontWeight.Bold,
                                    maxLines = 1,
                                    style = MaterialTheme.typography.labelSmall.copy(
                                        fontFeatureSettings = "tnum",
                                    ),
                                )
                            }
                        }
                    }
                }
            }
        }
        Text(
            text = label,
            color = contentColor,
            fontSize = 11.sp,
            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
            maxLines = 1,
            modifier = Modifier.clearAndSetSemantics {},
        )
    }
}

/**
 * Floating draggable Push-to-Talk button replicated from `PTTButton.swift` (`design-tokens.md` §3.2):
 * - `80×80dp` circular button
 * - Standby `#007AFF`/`#0A84FF` (`mic.slash.fill`), Pressed `#FF3B30`/`#FF453A` (`mic.fill`)
 * - Pressed scales to `1.1x` with heavy haptic feedback
 * - Draggable across parent container bounds via a single unified pointer gesture
 * - Immediately releases mic on gesture cancel, pointer up, composable dispose, or
 *   lifecycle `ON_PAUSE` / `ON_STOP`!
 */
@Composable
fun FloatingDraggablePttButton(
    isPressed: Boolean,
    onPressedChange: (Boolean) -> Unit,
    parentWidthPx: Float,
    parentHeightPx: Float,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val haptics = LocalHapticFeedback.current
    val density = LocalDensity.current
    val lifecycleOwner = LocalLifecycleOwner.current
    val currentOnPressedChange by rememberUpdatedState(onPressedChange)

    val buttonSizePx = with(density) { NeoMumbleTokens.PttButtonSize.toPx() }
    val marginPx = with(density) { 16.dp.toPx() }
    val bottomClearancePx = with(density) { 88.dp.toPx() }

    // Offset relative to top-left of parent BoxWithConstraints
    var offsetX by remember { mutableFloatStateOf(-1f) }
    var offsetY by remember { mutableFloatStateOf(-1f) }

    val maxX = (parentWidthPx - buttonSizePx - marginPx).coerceAtLeast(marginPx)
    val maxY = (parentHeightPx - buttonSizePx - marginPx).coerceAtLeast(marginPx)
    val resolvedX = if (offsetX < 0f) maxX else offsetX.coerceIn(marginPx, maxX)
    val resolvedY = if (offsetY < 0f) {
        (parentHeightPx - buttonSizePx - bottomClearancePx).coerceIn(marginPx, maxY)
    } else {
        offsetY.coerceIn(marginPx, maxY)
    }

    // Guarantee PTT releases immediately on lifecycle pause/stop or composable disposal.
    DisposableEffect(lifecycleOwner) {
        val observer = LifecycleEventObserver { _, event ->
            if (event == Lifecycle.Event.ON_PAUSE || event == Lifecycle.Event.ON_STOP) {
                currentOnPressedChange(false)
            }
        }
        lifecycleOwner.lifecycle.addObserver(observer)
        onDispose {
            lifecycleOwner.lifecycle.removeObserver(observer)
            currentOnPressedChange(false)
        }
    }

    val reducedMotion = rememberMochiReducedMotion()
    val scale by animateFloatAsState(
        targetValue = if (isPressed) NeoMumbleTokens.PttPressedScale else 1f,
        animationSpec = resolveLiquidGlassSpringSpec(
            token = if (isPressed) LiquidGlassMotionToken.PRESS_DOWN else LiquidGlassMotionToken.PRESS_RELEASE,
            reducedMotion = reducedMotion,
        ),
        label = "pttScale",
    )

    val bgColor = if (isPressed) palette.pttActive else palette.pttStandby

    Surface(
        shape = g2CapsuleShape(),
        color = bgColor,
        border = BorderStrokeSafe(
            width = 1.5.dp,
            color = Color.White.copy(alpha = if (isPressed) 0.55f else 0.30f),
        ),
        shadowElevation = 8.dp,
        modifier = modifier
            .offset { IntOffset(resolvedX.roundToInt(), resolvedY.roundToInt()) }
            .size(NeoMumbleTokens.PttButtonSize)
            .graphicsLayer {
                scaleX = scale
                scaleY = scale
            }
            .semantics {
                contentDescription = if (isPressed) "Transmitting push to talk" else "Hold to talk, drag to reposition"
            }
            .pointerInput(maxX, maxY) {
                awaitEachGesture {
                    val down = awaitFirstDown(requireUnconsumed = false)
                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                    currentOnPressedChange(true)
                    try {
                        while (true) {
                            val event = awaitPointerEvent()
                            val change = event.changes.firstOrNull { it.id == down.id } ?: break
                            if (!change.pressed) {
                                break
                            }
                            val delta = change.positionChange()
                            if (delta != Offset.Zero) {
                                val baseX = if (offsetX < 0f) maxX else offsetX
                                val baseY = if (offsetY < 0f) {
                                    (parentHeightPx - buttonSizePx - bottomClearancePx).coerceIn(marginPx, maxY)
                                } else {
                                    offsetY
                                }
                                offsetX = (baseX + delta.x).coerceIn(marginPx, maxX)
                                offsetY = (baseY + delta.y).coerceIn(marginPx, maxY)
                                change.consume()
                            }
                        }
                    } finally {
                        currentOnPressedChange(false)
                    }
                }
            },
    ) {
        Box(contentAlignment = Alignment.Center) {
            Column(horizontalAlignment = Alignment.CenterHorizontally) {
                Icon(
                    imageVector = if (isPressed) Icons.Default.Mic else Icons.Default.MicOff,
                    contentDescription = null,
                    tint = Color.White,
                    modifier = Modifier.size(30.dp),
                )
                Spacer(modifier = Modifier.height(2.dp))
                Text(
                    text = if (isPressed) "ON AIR" else "PTT",
                    color = Color.White,
                    fontSize = 10.sp,
                    fontWeight = FontWeight.Bold,
                )
            }
        }
    }
}

@Composable
private fun BorderStrokeSafe(
    width: androidx.compose.ui.unit.Dp,
    color: Color,
) = androidx.compose.foundation.BorderStroke(width = width, color = color)

private data class GallerySelection(
    val attachmentIds: List<String>,
    val initialIndex: Int,
    val originBounds: Rect? = null,
    val originFillsBounds: Boolean = false,
)

private enum class ChatBubbleTone {
    OUTGOING,
    INCOMING,
    FRIEND,
    PRIVATE_MESSAGE,
    FAILED,
}

private const val MENTION_USER_ANNOTATION_TAG = "MENTION_USER"

// SwiftUI `spring(response:)` converted to stiffness: `(2π / response)²`.
private const val COMPOSER_STRIP_SPRING_STIFFNESS = 503f // response 0.28
private const val COMPOSER_SEND_SPRING_STIFFNESS = 685f // response 0.24
private val TYPING_ROW_ESTIMATED_HEIGHT = 48.dp

/** Appends [text] with every allowlisted URL as a clickable link. */
internal fun AnnotatedString.Builder.appendWithLinks(
    text: String,
    linkColor: Color,
    onOpenLink: (String) -> Unit,
) {
    val offset = length
    append(text)
    for (link in ChatLinkPolicy.findLinks(text)) {
        addLink(
            url = LinkAnnotation.Url(
                url = link.url,
                styles = TextLinkStyles(
                    style = SpanStyle(color = linkColor, textDecoration = TextDecoration.Underline),
                ),
                linkInteractionListener = { onOpenLink(link.url) },
            ),
            start = offset + link.start,
            end = offset + link.end,
        )
    }
}

/** Opens links externally, with a short notice when no app handles `mailto:` or `mumbo:`. */
@Composable
internal fun rememberLinkOpener(isChinese: Boolean): (String) -> Unit {
    val uriHandler = LocalUriHandler.current
    val context = LocalContext.current
    return remember(uriHandler, context, isChinese) {
        { url ->
            runCatching { uriHandler.openUri(url) }.onFailure {
                Toast.makeText(
                    context,
                    if (isChinese) "没有可打开此链接的应用" else "No app can open this link",
                    Toast.LENGTH_SHORT,
                ).show()
            }
        }
    }
}

private fun formatChatBodyWithLinksAndMentions(
    body: String,
    mentionIdentities: List<String>,
    mentionAll: Boolean,
    isOutgoingRegular: Boolean,
    isDark: Boolean,
    linkColor: Color,
    localIdentity: String?,
    displayNameLookup: (String) -> String?,
    onOpenLink: (String) -> Unit,
): AnnotatedString {
    val tokens = MentionsAndDmPolicy.tokenizeMessageMentions(
        body = body,
        mentionIdentities = mentionIdentities,
        mentionAll = mentionAll,
        displayNameLookup = displayNameLookup,
    )
    val selfId = localIdentity?.trim().orEmpty()
    return buildAnnotatedString {
        var cursor = 0
        for (token in tokens) {
            when (token) {
                is MentionToken.PlainText -> {
                    appendWithLinks(token.raw, linkColor, onOpenLink)
                    cursor += token.raw.length
                }

                is MentionToken.MentionAll -> {
                    val start = cursor
                    val end = start + token.raw.length
                    append(token.raw)
                    addStyle(
                        style = SpanStyle(
                            color = if (isOutgoingRegular) MentionTokens.OutgoingPillText else MentionTokens.selfPillTextColor(isDark),
                            background = if (isOutgoingRegular) MentionTokens.OutgoingPillBg else MentionTokens.selfPillBgColor(isDark),
                            fontWeight = FontWeight.SemiBold,
                        ),
                        start = start,
                        end = end,
                    )
                    cursor = end
                }

                is MentionToken.MentionUser -> {
                    val start = cursor
                    val end = start + token.raw.length
                    val isSelfMention = selfId.isNotEmpty() && token.identity == selfId
                    append(token.raw)
                    addStyle(
                        style = SpanStyle(
                            color = when {
                                isOutgoingRegular -> MentionTokens.OutgoingPillText
                                isSelfMention -> MentionTokens.selfPillTextColor(isDark)
                                else -> MentionTokens.userPillTextColor(isDark)
                            },
                            background = when {
                                isOutgoingRegular -> MentionTokens.OutgoingPillBg
                                isSelfMention -> MentionTokens.selfPillBgColor(isDark)
                                else -> MentionTokens.userPillBgColor(isDark)
                            },
                            fontWeight = FontWeight.SemiBold,
                        ),
                        start = start,
                        end = end,
                    )
                    addStringAnnotation(
                        tag = MENTION_USER_ANNOTATION_TAG,
                        annotation = token.identity,
                        start = start,
                        end = end,
                    )
                    cursor = end
                }
            }
        }
    }
}

internal data class AspectFittedSize(
    val width: Dp,
    val height: Dp,
)

/**
 * Mirrors Apple's `MumboImageAspectSizer`: preserves exact natural aspect ratio inside
 * `[maxWidth, maxHeight]` without upscaling past 1×, guarding against `0`/negative/`NaN`/`Inf`.
 */
internal fun computeAspectFittedSize(
    sourceWidth: Float,
    sourceHeight: Float,
    maxWidth: Dp,
    maxHeight: Dp,
    fallbackWidth: Dp,
    fallbackHeight: Dp,
): AspectFittedSize {
    if (!sourceWidth.isFinite() || !sourceHeight.isFinite() || sourceWidth <= 0f || sourceHeight <= 0f) {
        return AspectFittedSize(
            width = fallbackWidth.coerceAtMost(maxWidth),
            height = fallbackHeight.coerceAtMost(maxHeight),
        )
    }
    val scale = min(
        1f,
        min(maxWidth.value / sourceWidth, maxHeight.value / sourceHeight),
    )
    return AspectFittedSize(
        width = (sourceWidth * scale).dp,
        height = (sourceHeight * scale).dp,
    )
}

/**
 * Room chat pane faithfully replicating Apple's iMessage benchmark
 * (`docs/ui-reference/imessage-chat/README.md` & `screenshots/macos-imessage-chat-{light,dark}.png`):
 * - Grouped bubbles (`IMessageBubbleShape`: `single`/`first`/`middle`/`last` dynamic radii + tail)
 * - Centered time-separator headers above sender pills
 * - Left-swipe / tap per-message timestamp peek & lightweight delivery captions
 * - Spring send/receive entrance motion (honoring `reducedMotion`)
 * - 3-dot wave typing indicator capsule (`0.45` static opacity under `reducedMotion`)
 * - Floating glass scroll-to-bottom pill with unread counter badge
 * - Fanned multi-image `IMessagePhotoStack` + shared-transition fullscreen gallery launch
 * - Direct rich-content paste (`Modifier.contentReceiver` on `BasicTextField(state = ...)`,
 *   NO standalone "Paste image" button)
 * - Blank-area tap-to-blur clearing composer focus and dismissing IME
 */
@OptIn(ExperimentalFoundationApi::class)
@Composable
fun RoomChatPane(
    channelName: String,
    messages: List<ChannelChatMessage>,
    onSendMessage: (String) -> Unit,
    bottomInsetForTabs: Boolean,
    pendingAttachments: List<PendingAttachment> = emptyList(),
    attachmentMetadataById: Map<String, AttachmentResponse> = emptyMap(),
    onPickImages: () -> Unit = {},
    onPickFile: () -> Unit = onPickImages,
    onTakePhoto: () -> Unit = {},
    onOpenGoLive: () -> Unit = {},
    onOpenStreams: () -> Unit = onOpenGoLive,
    isInVoiceChannel: Boolean = false,
    isInVoiceCall: Boolean = isInVoiceChannel,
    isScreenSharing: Boolean = false,
    activeStreamCount: Int = 0,
    isDirectChat: Boolean = false,
    readCountLookup: (ChannelChatMessage) -> Int = { 0 },
    isDirectReadByPeerLookup: (ChannelChatMessage) -> Boolean = { false },
    watermarkReadersLookup: (ChannelChatMessage) -> List<MessageReader> = { emptyList() },
    outgoingReadersLookup: (ChannelChatMessage) -> List<MessageReader> = { emptyList() },
    directPeerReadAtLookup: (ChannelChatMessage) -> String? = { null },
    directPeerIdentity: String? = null,
    directPeerDisplayName: String? = null,
    directPeerHasAvatar: Boolean? = null,
    directPeerAvatarEtag: String? = null,
    onInspectReaders: ((ChannelChatMessage) -> Unit)? = null,
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    isJoined: Boolean = false,
    onReportLatestRead: (() -> Unit)? = null,
    onPrefetchOriginal: (suspend (attachmentId: String) -> ByteArray?)? = null,
    originalStatesById: Map<String, OriginalDownloadState> = emptyMap(),
    onEnqueueEagerOriginals: ((List<String>) -> Unit)? = null,
    onEnqueueOriginal: ((String) -> Unit)? = null,
    onRetryOriginal: ((String) -> Unit)? = null,
    loadLiveVideoFile: (suspend (attachmentId: String) -> File?)? = null,
    isDeafened: Boolean = false,
    attachmentRetentionSeconds: Long? = null,
    onAttachmentExpired: ((String) -> Unit)? = null,
    onRemovePendingAttachment: (String) -> Unit = {},
    onRetryPendingAttachment: (String) -> Unit = {},
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)? = null,
    reducedMotion: Boolean = false,
    typingUsers: List<String> = emptyList(),
    typingEntries: List<TypingIndicatorEntry> = emptyList(),
    typingTargetId: String? = null,
    onComposerTypingChanged: ((text: String, isDirect: Boolean, targetId: String?, isFocused: Boolean) -> Unit)? = null,
    onComposerTypingStopped: (() -> Unit)? = null,
    onPasteImage: ((Uri) -> Unit)? = null,
    onPasteError: ((String) -> Unit)? = null,
    onSendMessageWithMentions: ((body: String, mentionIdentities: List<String>, mentionAll: Boolean) -> Unit)? = null,
    onSendMessageWithMentionsAndReply: ((body: String, mentionIdentities: List<String>, mentionAll: Boolean, replyToId: String?) -> Unit)? = null,
    onEditMessage: ((messageId: String, body: String, mentionIdentities: List<String>, mentionAll: Boolean, onResult: (success: Boolean, isDeletedConflict: Boolean) -> Unit) -> Unit)? = null,
    onEditDirectMessage: ((messageId: String, body: String, mentionIdentities: List<String>, onResult: (success: Boolean, isDeletedConflict: Boolean) -> Unit) -> Unit)? = null,
    onToggleReaction: ((messageId: String, emoji: String) -> Unit)? = null,
    onDeleteMessage: ((messageId: String) -> Unit)? = null,
    canManageMessages: Boolean = false,
    composerNotice: String? = null,
    mentionCandidates: List<MentionCandidate> = emptyList(),
    localIdentity: String? = null,
    ignoredIdentities: Set<String> = emptySet(),
    directBackChannelName: String? = null,
    directPeerOnline: Boolean = false,
    onCloseDirectChat: (() -> Unit)? = null,
    onOpenDirectMessage: ((identity: String, displayName: String?) -> Unit)? = null,
    onTapMentionUser: ((identity: String, displayName: String) -> Unit)? = null,
    onToggleIgnoreUser: ((identity: String) -> Unit)? = null,
    listState: LazyListState = rememberLazyListState(
        initialFirstVisibleItemIndex = if (messages.isNotEmpty()) messages.lastIndex else 0,
    ),
    conversationKey: String? = null,
    historyWindow: ChatHistoryWindowState = rememberSaveable(
        conversationKey,
        saver = ChatHistoryWindowState.Saver,
    ) { ChatHistoryWindowState() },
    onInspectSender: ((identity: String, displayName: String, anchorInWindow: Rect?) -> Unit)? = null,
    showGuestDirectMessageBanner: Boolean = false,
    onOpenAccountAuth: (() -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val density = LocalDensity.current
    val focusManager = LocalFocusManager.current
    val keyboardController = LocalSoftwareKeyboardController.current
    val coroutineScope = rememberCoroutineScope()
    val isChinese = remember { ReadReceiptPolicy.isChineseLocale() }

    val textFieldState = rememberTextFieldState()
    val composerFocusRequester = remember { FocusRequester() }
    var isComposerFocused by remember { mutableStateOf(false) }
    var showPlusMenu by remember { mutableStateOf(false) }
    var gallerySelection by remember { mutableStateOf<GallerySelection?>(null) }
    var isPhotoStackDragging by remember { mutableStateOf(false) }
    var isPhotoStackLocked by remember { mutableStateOf(false) }
    var timelineRootOffset by remember { mutableStateOf(Offset.Zero) }
    val timelineViewportBoundsRef = remember { MutableBoundsRef() }
    val galleryBoundsRegistry = remember { GalleryThumbnailBoundsRegistry() }
    val photoStackBoundsByMsgId = remember { mutableStateMapOf<String, FloatArray>() }
    val bubbleBoundsByMsgId = remember { mutableStateMapOf<String, FloatArray>() }
    DisposableEffect(galleryBoundsRegistry, timelineViewportBoundsRef) {
        galleryBoundsRegistry.setViewportProvider { timelineViewportBoundsRef.value }
        onDispose {
            galleryBoundsRegistry.setViewportProvider(null)
        }
    }
    var revealedTimestampMsgId by remember { mutableStateOf<String?>(null) }
    var selectedMentionIdentities by remember(channelName, isDirectChat, directPeerIdentity) {
        mutableStateOf<List<String>>(emptyList())
    }
    var mentionHighlightIndex by remember { mutableIntStateOf(0) }
    var mentionDismissedAtStart by remember { mutableIntStateOf(-1) }
    val effectiveConversationKey = conversationKey ?: conversationScrollStateKey(
        isDirectChat = isDirectChat,
        directPeerIdentity = directPeerIdentity,
        channelId = null,
        channelName = channelName,
    )
    var hasAnchoredInitialHistory by rememberSaveable(effectiveConversationKey) {
        mutableStateOf(false)
    }
    var editingMessage by remember(effectiveConversationKey) {
        mutableStateOf<EditingMessageDraft?>(null)
    }
    var replyingToMessage by remember(effectiveConversationKey) {
        mutableStateOf<ChannelChatMessage?>(null)
    }
    var emojiPickerTargetMessageId by remember(effectiveConversationKey) {
        mutableStateOf<String?>(null)
    }
    var deleteConfirmMessage by remember(effectiveConversationKey) {
        mutableStateOf<ChannelChatMessage?>(null)
    }
    var localComposerNotice by remember(effectiveConversationKey) {
        mutableStateOf<String?>(null)
    }
    var highlightedMessageId by remember(effectiveConversationKey) {
        mutableStateOf<String?>(null)
    }
    val currentEffectiveConversationKey by rememberUpdatedState(effectiveConversationKey)
    val currentOnEditMessage by rememberUpdatedState(onEditMessage)
    val currentOnEditDirectMessage by rememberUpdatedState(onEditDirectMessage)
    val hasActiveEditHandler = if (isDirectChat) onEditDirectMessage != null else onEditMessage != null

    LaunchedEffect(localComposerNotice) {
        val currentNotice = localComposerNotice ?: return@LaunchedEffect
        delay(3_500L)
        if (localComposerNotice == currentNotice) {
            localComposerNotice = null
        }
    }

    LaunchedEffect(highlightedMessageId) {
        val targetId = highlightedMessageId ?: return@LaunchedEffect
        delay(MessageActionPolicy.REPLY_HIGHLIGHT_DURATION_MS)
        if (highlightedMessageId == targetId) {
            highlightedMessageId = null
        }
    }
    val messagesById = remember(messages) {
        messages.associateBy { it.id }
    }

    val hasTypingIndicator = typingEntries.isNotEmpty() || typingUsers.isNotEmpty()
    val hiddenMessageCount = historyWindow.hiddenCount(messages.size)
    val groupingEntries = remember(messages) {
        messages.map {
            ChatGroupingEntry(
                id = it.id,
                senderId = it.senderId,
                isSystem = it.isSystem,
                timestampEpochMs = it.timestampEpochMs,
                hasAttachments = it.attachmentIds.isNotEmpty(),
                isLocal = it.isLocal,
            )
        }
    }
    val timelineSections = remember(groupingEntries, hiddenMessageCount, isDirectChat, messages) {
        IMessageChatPresentation.buildTimelineSections(
            groupingEntries = groupingEntries,
            hiddenMessageCount = hiddenMessageCount,
            isDirectChat = isDirectChat,
            fallbackTimeLabel = { idx -> messages.getOrNull(idx)?.timestampLabel.orEmpty() },
        )
    }
    val hasDmEmptyState = isDirectChat && messages.isEmpty()
    val timelineSlotLayout = remember(
        timelineSections,
        groupingEntries,
        hiddenMessageCount,
        hasDmEmptyState,
        hasTypingIndicator,
    ) {
        IMessageChatPresentation.resolveTimelineSlotLayout(
            sections = timelineSections,
            groupingEntries = groupingEntries,
            hasShowEarlierBanner = hiddenMessageCount > 0,
            hasDmEmptyState = hasDmEmptyState,
            hasTypingIndicator = hasTypingIndicator,
        )
    }
    // The IME spacer is always the last timeline row, so scrolling to it reaches the true bottom.
    val timelineBottomIndex = timelineSlotLayout.bottomIndex
    val currentTimelineBottomIndex by rememberUpdatedState(timelineBottomIndex)

    LaunchedEffect(effectiveConversationKey) {
        // Individual message/photo owners unregister themselves in `DisposableEffect` on dispose;
        // bulk-clearing here on channel switch can wipe newly mounted target-channel entries (#707/#710).
        if (!hasAnchoredInitialHistory && messages.isNotEmpty()) {
            if (listState.firstVisibleItemIndex == 0 && listState.firstVisibleItemScrollOffset == 0) {
                listState.scrollToItem(timelineBottomIndex)
            }
            hasAnchoredInitialHistory = true
        }
    }

    val swipeRevealMaxPx = with(density) { NeoMumbleTokens.IMessageSwipeTimestampMax.toPx() }
    val swipeRevealOffset = remember { Animatable(0f) }
    val swipeOffsetProvider = remember(swipeRevealOffset) { { swipeRevealOffset.value } }

    val currentOnPasteImage by rememberUpdatedState(onPasteImage)
    val currentOnEnqueueEagerOriginals by rememberUpdatedState(onEnqueueEagerOriginals)
    val currentOnReportLatestRead by rememberUpdatedState(onReportLatestRead)
    val currentOnComposerTypingChanged by rememberUpdatedState(onComposerTypingChanged)
    val currentOnComposerTypingStopped by rememberUpdatedState(onComposerTypingStopped)
    var wasJoined by remember { mutableStateOf(isJoined) }

    val resolvedTypingTargetId = typingTargetId?.trim()?.takeIf { it.isNotEmpty() }
        ?: if (isDirectChat) {
            directPeerIdentity?.trim()?.takeIf { it.isNotEmpty() }
        } else {
            channelName.trim().takeIf { it.isNotEmpty() }
        }
    var lastObservedTypingDraft by remember(isDirectChat, resolvedTypingTargetId) { mutableStateOf("") }

    val draftText = textFieldState.text.toString()
    val draftCaretIndex = textFieldState.selection.end

    LaunchedEffect(draftText, isComposerFocused, isDirectChat, resolvedTypingTargetId) {
        val handler = currentOnComposerTypingChanged ?: return@LaunchedEffect
        val targetId = resolvedTypingTargetId ?: return@LaunchedEffect
        if (!isComposerFocused || draftText.isBlank()) {
            if (lastObservedTypingDraft.isNotEmpty()) {
                lastObservedTypingDraft = ""
                currentOnComposerTypingStopped?.invoke()
            }
            return@LaunchedEffect
        }
        lastObservedTypingDraft = draftText
        handler(draftText, isDirectChat, targetId, true)
    }

    DisposableEffect(isDirectChat, resolvedTypingTargetId) {
        onDispose {
            currentOnComposerTypingStopped?.invoke()
        }
    }
    val activeMentionQuery = remember(draftText, draftCaretIndex, mentionDismissedAtStart) {
        val parsed = MentionsAndDmPolicy.extractActiveMentionQuery(draftText, draftCaretIndex)
        if (parsed != null && parsed.startIndex == mentionDismissedAtStart) null else parsed
    }
    val filteredMentionCandidates = remember(
        activeMentionQuery,
        mentionCandidates,
        isDirectChat,
        localIdentity,
        isChinese,
    ) {
        val query = activeMentionQuery ?: return@remember emptyList()
        MentionsAndDmPolicy.filterMentionCandidates(
            candidates = mentionCandidates,
            query = query.query,
            includeAll = !isDirectChat,
            selfIdentity = localIdentity,
            limit = 16,
            isChineseLocale = isChinese,
        )
    }
    val isMentionPopoverOpen = filteredMentionCandidates.isNotEmpty() && activeMentionQuery != null
    val mentionDisplayNameLookup = remember(mentionCandidates, messages) {
        val map = LinkedHashMap<String, String>()
        for (c in mentionCandidates) {
            if (!c.isAll && c.displayName.isNotBlank()) map[c.identity] = c.displayName
        }
        for (m in messages) {
            if (!m.isSystem && m.senderId.isNotBlank() && m.senderName.isNotBlank() && m.senderId !in map) {
                map[m.senderId] = m.senderName
            }
        }
        { id: String -> map[id] }
    }

    // Mirror Apple's `.onChange(of: isJoined)` false -> true read-cursor report trigger.
    LaunchedEffect(isJoined, channelName) {
        if (isJoined && !wasJoined) {
            currentOnReportLatestRead?.invoke()
        }
        wasJoined = isJoined
    }

    LaunchedEffect(activeMentionQuery?.startIndex, activeMentionQuery?.query) {
        mentionHighlightIndex = 0
        val currentQuery = activeMentionQuery
        if (currentQuery == null && mentionDismissedAtStart >= 0) {
            val rawCheck = MentionsAndDmPolicy.extractActiveMentionQuery(draftText, draftCaretIndex)
            if (rawCheck == null) mentionDismissedAtStart = -1
        }
    }

    // Eagerly enqueue `.original` downloads newest-first whenever channel messages load/arrive.
    val newestFirstAttachmentIds = remember(messages) {
        IMessageChatPresentation.collectNewestFirstAttachmentIds(
            messages.map { it.timestampEpochMs to it.attachmentIds },
        )
    }
    LaunchedEffect(channelName, newestFirstAttachmentIds) {
        if (newestFirstAttachmentIds.isNotEmpty()) {
            currentOnEnqueueEagerOriginals?.invoke(newestFirstAttachmentIds)
        }
    }

    // Direct rich-content paste (Gboard / Android system clipboard images).
    // Strictly avoids synchronous `contentResolver.getType` IPC on the UI thread and leaves
    // non-image items (plain text, https:// links, etc.) unconsumed for BasicTextField.
    // MIME allowlist & bounded `<= 20 MiB` reads run off-main on `Dispatchers.IO` in `onPasteImage`.
    val receiveContentListener = remember {
        object : ReceiveContentListener {
            override fun onReceive(transferableContent: TransferableContent): TransferableContent? {
                val handler = currentOnPasteImage ?: return transferableContent
                if (!transferableContent.hasMediaType(MediaType.Image)) {
                    return transferableContent
                }
                return transferableContent.consume { item ->
                    val uri = item.uri ?: return@consume false
                    val isContentUri = uri.scheme?.lowercase(Locale.US) == "content"
                    if (!isContentUri) {
                        return@consume false
                    }
                    handler(uri)
                    true
                }
            }
        }
    }

    val hasInFlightAttachment = pendingAttachments.any {
        it.status == PendingAttachmentStatus.Compressing ||
            it.status == PendingAttachmentStatus.Uploading
    }
    val hasReadyAttachment = pendingAttachments.any {
        it.status == PendingAttachmentStatus.Ready && !it.attachmentId.isNullOrBlank()
    }
    val hasPendingAttachment = pendingAttachments.isNotEmpty()
    val isEditingMessage = editingMessage != null
    val showSendButton = if (isEditingMessage) {
        draftText.isNotBlank()
    } else {
        ReadReceiptPolicy.shouldShowComposerSendButton(
            draftText = draftText,
            hasReadyAttachment = hasReadyAttachment,
            hasPendingAttachment = hasPendingAttachment,
        )
    }
    val canSend = if (isEditingMessage) {
        draftText.isNotBlank()
    } else {
        !hasInFlightAttachment && (draftText.isNotBlank() || hasReadyAttachment)
    }
    val canPickMore = pendingAttachments.size < AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE

    // Track pre-existing history IDs per conversation so only newly arriving messages animate in.
    val initialMessageIds = remember(effectiveConversationKey) { messages.mapTo(HashSet()) { it.id } }

    // Two thresholds with explicit hysteresis: jump button reveals at 152dp and hides cleanly
    // within 56dp (or whenever the list cannot scroll forward, is empty, or is locked to bottom).
    val imeInsets = WindowInsets.ime
    val currentHasTypingIndicator by rememberUpdatedState(hasTypingIndicator)
    val timelineDistanceToBottomPx: () -> Int = remember(listState, density, imeInsets) {
        {
            val layoutInfo = listState.layoutInfo
            val imeSpacerPx = imeInsets.getBottom(density)
            ChatScrollPolicy.distanceToBottomPx(
                visibleRows = layoutInfo.visibleItemsInfo.map {
                    ChatScrollPolicy.VisibleRow(index = it.index, offset = it.offset, size = it.size)
                },
                totalRows = layoutInfo.totalItemsCount,
                contentEndPx = layoutInfo.viewportEndOffset - layoutInfo.afterContentPadding,
                trailingRowSizesPx = if (currentHasTypingIndicator) {
                    listOf(with(density) { TYPING_ROW_ESTIMATED_HEIGHT.roundToPx() }, imeSpacerPx)
                } else {
                    listOf(imeSpacerPx)
                },
            )
        }
    }
    val currentMessagesSize by rememberUpdatedState(messages.size)
    var isJumpingToBottom by remember(effectiveConversationKey) { mutableStateOf(false) }
    val currentIsJumpingToBottom by rememberUpdatedState(isJumpingToBottom)
    var isLockedToBottom by remember(effectiveConversationKey) { mutableStateOf(true) }
    var isJumpButtonVisible by remember(effectiveConversationKey) { mutableStateOf(false) }
    var composerHeightPx by remember { mutableIntStateOf(0) }
    LaunchedEffect(effectiveConversationKey, timelineDistanceToBottomPx) {
        snapshotFlow {
            ChatScrollObservation(
                distancePx = timelineDistanceToBottomPx(),
                canScrollForward = listState.canScrollForward,
                isScrolling = listState.isScrollInProgress,
                hasMessages = currentMessagesSize > 0,
                isJumping = currentIsJumpingToBottom,
                imeBottomPx = imeInsets.getBottom(density),
                composerHeightPx = composerHeightPx,
            )
        }.collect { obs ->
            val atBottom = ChatScrollPolicy.isAtBottom(
                distancePx = obs.distancePx,
                density = density.density,
                canScrollForward = obs.canScrollForward,
                hasMessages = obs.hasMessages,
            )
            // Content that grows under a resting timeline or a programmatic jump must not release the lock.
            if (atBottom) {
                isLockedToBottom = true
            } else if (obs.isScrolling && !obs.isJumping) {
                if (isLockedToBottom) {
                    historyWindow.pin(currentMessagesSize)
                }
                isLockedToBottom = false
            }
            isJumpButtonVisible = ChatScrollPolicy.resolveJumpButtonVisibility(
                distancePx = obs.distancePx,
                density = density.density,
                hasMessages = obs.hasMessages,
                canScrollForward = obs.canScrollForward,
                currentlyVisible = isJumpButtonVisible,
                isLockedToBottom = isLockedToBottom,
                isJumpingToBottom = obs.isJumping,
            )
        }
    }
    LaunchedEffect(effectiveConversationKey, timelineDistanceToBottomPx) {
        snapshotFlow { Triple(imeInsets.getBottom(density), composerHeightPx, currentHasTypingIndicator) }
            .drop(1)
            .collect {
                if (isLockedToBottom) {
                    isJumpButtonVisible = false
                    listState.scrollToItem(currentTimelineBottomIndex)
                }
            }
    }
    var lastSeenMessageCount by remember(effectiveConversationKey) { mutableIntStateOf(messages.size) }
    var unseenBelowCount by remember(effectiveConversationKey) { mutableIntStateOf(0) }

    LaunchedEffect(isLockedToBottom, messages.size) {
        if (isLockedToBottom) {
            unseenBelowCount = 0
            lastSeenMessageCount = messages.size
        } else if (messages.size > lastSeenMessageCount) {
            unseenBelowCount += (messages.size - lastSeenMessageCount)
            lastSeenMessageCount = messages.size
        }
    }

    LaunchedEffect(effectiveConversationKey, messages.size) {
        if (messages.isEmpty()) return@LaunchedEffect
        if (!hasAnchoredInitialHistory) {
            hasAnchoredInitialHistory = true
            listState.scrollToItem(timelineBottomIndex)
            return@LaunchedEffect
        }
        val latest = messages.last()
        if (isLockedToBottom || latest.isLocal) {
            if (reducedMotion) {
                listState.scrollToItem(timelineBottomIndex)
            } else {
                listState.animateScrollToItem(timelineBottomIndex)
            }
        }
    }

    val shouldAutoFoldHistory = ChatHistoryWindowPolicy.shouldScheduleAutoFold(
        hiddenCount = hiddenMessageCount,
        totalMessages = messages.size,
        isLockedToBottom = isLockedToBottom,
        isGalleryOpen = gallerySelection != null,
    )
    LaunchedEffect(effectiveConversationKey, shouldAutoFoldHistory) {
        if (shouldAutoFoldHistory) {
            delay(ChatHistoryWindowPolicy.AUTO_FOLD_DELAY_MS)
            historyWindow.fold()
        }
    }
    val showEarlierMessages: () -> Unit = {
        val anchor = listState.layoutInfo.visibleItemsInfo.firstOrNull { item ->
            item.contentType != ChatTimelineContentType.SHOW_EARLIER &&
                item.contentType != ChatTimelineContentType.SENDER_HEADER &&
                item.key is String
        }
        val anchorKey = anchor?.key as? String
        historyWindow.showEarlier(messages.size)
        val stillHidden = historyWindow.hiddenCount(messages.size)
        if (anchor != null && anchorKey != null) {
            val postRevealSections = IMessageChatPresentation.buildTimelineSections(
                groupingEntries = groupingEntries,
                hiddenMessageCount = stillHidden,
                isDirectChat = isDirectChat,
                fallbackTimeLabel = { idx -> messages.getOrNull(idx)?.timestampLabel.orEmpty() },
            )
            val postRevealLayout = IMessageChatPresentation.resolveTimelineSlotLayout(
                sections = postRevealSections,
                groupingEntries = groupingEntries,
                hasShowEarlierBanner = stillHidden > 0,
                hasDmEmptyState = hasDmEmptyState,
                hasTypingIndicator = hasTypingIndicator,
            )
            val targetIndex = postRevealLayout.slotIndexForKey(anchorKey)
                ?: postRevealLayout.slotIndexForMessageId(anchorKey)
            if (targetIndex != null) {
                // Keep the rows the user is reading in place even when header/separator counts change.
                listState.requestScrollToItem(
                    index = targetIndex,
                    scrollOffset = -anchor.offset,
                )
            }
        }
    }

    val acceptMentionCandidate: (MentionCandidate) -> Unit = { candidate ->
        val query = activeMentionQuery
        if (query != null) {
            val (replaced, newCursor) = MentionsAndDmPolicy.replaceActiveMentionQuery(
                text = textFieldState.text.toString(),
                activeQuery = query,
                candidate = candidate,
            )
            textFieldState.edit {
                replace(0, length, replaced)
                selection = TextRange(newCursor)
            }
            if (!candidate.isAll && candidate.identity !in selectedMentionIdentities) {
                selectedMentionIdentities = selectedMentionIdentities + candidate.identity
            }
            mentionDismissedAtStart = -1
            mentionHighlightIndex = 0
        }
    }

    val cancelEditing: (Boolean) -> Unit = { keepFocus ->
        editingMessage = null
        textFieldState.clearText()
        lastObservedTypingDraft = ""
        currentOnComposerTypingStopped?.invoke()
        selectedMentionIdentities = emptyList()
        mentionDismissedAtStart = -1
        mentionHighlightIndex = 0
        if (keepFocus) {
            runCatching { composerFocusRequester.requestFocus() }
        }
    }

    val cancelReplying: (Boolean) -> Unit = { keepFocus ->
        replyingToMessage = null
        if (keepFocus) {
            runCatching { composerFocusRequester.requestFocus() }
        }
    }

    val startReplyingToMessage: (ChannelChatMessage) -> Unit = { target ->
        if (MessageActionPolicy.canReplyToMessage(target)) {
            editingMessage = null
            replyingToMessage = target
            runCatching { composerFocusRequester.requestFocus() }
        }
    }

    val jumpToMessageById: (String) -> Unit = { targetId ->
        val targetIndex = messages.indexOfFirst { it.id == targetId }
        val targetMsg = messages.getOrNull(targetIndex)
        when {
            targetMsg == null -> {
                localComposerNotice = MessageActionPolicy.originalMessageUnavailableLabel(isChinese)
            }

            !targetMsg.deletedAt.isNullOrBlank() -> {
                localComposerNotice = MessageActionPolicy.originalMessageDeletedLabel(isChinese)
            }

            else -> {
                historyWindow.reveal(targetIndex, messages.size)
                val stillHidden = historyWindow.hiddenCount(messages.size)
                val postRevealLayout = if (stillHidden == hiddenMessageCount) {
                    timelineSlotLayout
                } else {
                    val postRevealSections = IMessageChatPresentation.buildTimelineSections(
                        groupingEntries = groupingEntries,
                        hiddenMessageCount = stillHidden,
                        isDirectChat = isDirectChat,
                        fallbackTimeLabel = { idx -> messages.getOrNull(idx)?.timestampLabel.orEmpty() },
                    )
                    IMessageChatPresentation.resolveTimelineSlotLayout(
                        sections = postRevealSections,
                        groupingEntries = groupingEntries,
                        hasShowEarlierBanner = stillHidden > 0,
                        hasDmEmptyState = hasDmEmptyState,
                        hasTypingIndicator = hasTypingIndicator,
                    )
                }
                val targetRow = postRevealLayout.slotIndexForMessageId(targetId)
                highlightedMessageId = targetId
                if (targetRow != null) {
                    coroutineScope.launch {
                        withFrameNanos { }
                        if (reducedMotion) {
                            listState.scrollToItem(targetRow)
                        } else {
                            listState.animateScrollToItem(targetRow)
                        }
                    }
                }
            }
        }
    }

    val startEditingMessage: (ChannelChatMessage) -> Unit = { target ->
        val editHandlerAvailable = if (isDirectChat) {
            currentOnEditDirectMessage != null
        } else {
            currentOnEditMessage != null
        }
        if (editHandlerAvailable && MentionsAndDmPolicy.canEditMessage(target, localIdentity)) {
            replyingToMessage = null
            editingMessage = EditingMessageDraft(
                id = target.id,
                originalBody = target.body,
                isDirect = isDirectChat,
            )
            textFieldState.edit {
                replace(0, length, target.body)
                selection = TextRange(target.body.length)
            }
            selectedMentionIdentities = target.mentionIdentities
            mentionDismissedAtStart = -1
            mentionHighlightIndex = 0
            lastObservedTypingDraft = ""
            currentOnComposerTypingStopped?.invoke()
            runCatching { composerFocusRequester.requestFocus() }
            highlightedMessageId = target.id
            val targetIndex = messages.indexOfFirst { it.id == target.id }
            if (targetIndex >= 0) {
                historyWindow.reveal(targetIndex, messages.size)
                val stillHidden = historyWindow.hiddenCount(messages.size)
                val postRevealLayout = if (stillHidden == hiddenMessageCount) {
                    timelineSlotLayout
                } else {
                    val postRevealSections = IMessageChatPresentation.buildTimelineSections(
                        groupingEntries = groupingEntries,
                        hiddenMessageCount = stillHidden,
                        isDirectChat = isDirectChat,
                        fallbackTimeLabel = { idx -> messages.getOrNull(idx)?.timestampLabel.orEmpty() },
                    )
                    IMessageChatPresentation.resolveTimelineSlotLayout(
                        sections = postRevealSections,
                        groupingEntries = groupingEntries,
                        hasShowEarlierBanner = stillHidden > 0,
                        hasDmEmptyState = hasDmEmptyState,
                        hasTypingIndicator = hasTypingIndicator,
                    )
                }
                val targetRow = postRevealLayout.slotIndexForMessageId(target.id)
                if (targetRow != null) {
                    coroutineScope.launch {
                        // Let newly revealed rows compose before scrolling to one of them.
                        withFrameNanos { }
                        if (reducedMotion) {
                            listState.scrollToItem(targetRow)
                        } else {
                            listState.animateScrollToItem(targetRow)
                        }
                    }
                }
            }
        }
    }

    val send = {
        val trimmed = textFieldState.text.toString().trim()
        val activeEdit = editingMessage
        if (activeEdit != null) {
            if (trimmed.isNotEmpty()) {
                if (!MentionsAndDmPolicy.shouldSubmitMessageEdit(trimmed, activeEdit.originalBody)) {
                    cancelEditing(true)
                } else {
                    val (validMentions, validAll) = MentionsAndDmPolicy.extractSubmittedMentions(
                        body = trimmed,
                        selectedIdentities = selectedMentionIdentities,
                        isDirectMessage = activeEdit.isDirect,
                    )
                    val submittedConversationKey = currentEffectiveConversationKey
                    val submittedDraft = trimmed
                    val submittedMentions = validMentions
                    editingMessage = null
                    textFieldState.clearText()
                    lastObservedTypingDraft = ""
                    currentOnComposerTypingStopped?.invoke()
                    selectedMentionIdentities = emptyList()
                    mentionDismissedAtStart = -1
                    mentionHighlightIndex = 0
                    val onEditResult: (Boolean, Boolean) -> Unit = { success, isDeletedConflict ->
                        if (!success && !isDeletedConflict && currentEffectiveConversationKey == submittedConversationKey) {
                            editingMessage = activeEdit
                            textFieldState.edit {
                                replace(0, length, submittedDraft)
                                selection = TextRange(submittedDraft.length)
                            }
                            selectedMentionIdentities = submittedMentions
                            runCatching { composerFocusRequester.requestFocus() }
                        }
                    }
                    if (activeEdit.isDirect) {
                        currentOnEditDirectMessage?.invoke(
                            activeEdit.id,
                            submittedDraft,
                            submittedMentions,
                            onEditResult,
                        )
                    } else {
                        currentOnEditMessage?.invoke(
                            activeEdit.id,
                            submittedDraft,
                            submittedMentions,
                            validAll,
                            onEditResult,
                        )
                    }
                }
            }
        } else if (!hasInFlightAttachment && (trimmed.isNotEmpty() || hasReadyAttachment)) {
            val (validMentions, validAll) = MentionsAndDmPolicy.extractSubmittedMentions(
                body = trimmed,
                selectedIdentities = selectedMentionIdentities,
                isDirectMessage = isDirectChat,
            )
            val replyId = replyingToMessage?.id
            val mentionReplyHandler = onSendMessageWithMentionsAndReply
            val mentionHandler = onSendMessageWithMentions
            when {
                mentionReplyHandler != null -> {
                    mentionReplyHandler(trimmed, validMentions, if (isDirectChat) false else validAll, replyId)
                }

                mentionHandler != null -> {
                    mentionHandler(trimmed, validMentions, if (isDirectChat) false else validAll)
                }

                else -> {
                    onSendMessage(trimmed)
                }
            }
            replyingToMessage = null
            textFieldState.clearText()
            lastObservedTypingDraft = ""
            currentOnComposerTypingStopped?.invoke()
            selectedMentionIdentities = emptyList()
            mentionDismissedAtStart = -1
            mentionHighlightIndex = 0
        }
    }

    val latestSentOutgoingId = remember(messages) {
        messages.lastOrNull {
            it.isLocal && !it.isSystem && it.deliveryState == MessageDeliveryState.SENT
        }?.id
    }

    val composerHeight = if (composerHeightPx > 0) {
        with(density) { composerHeightPx.toDp() }
    } else {
        NeoMumbleTokens.ChatComposerControlSize + if (bottomInsetForTabs) 82.dp else 10.dp
    }
    val listBottomPadding = composerHeight + 16.dp
    val scrollJumpBottomPadding = composerHeight + NeoMumbleTokens.IMessageScrollToBottomGap

    val sendInset = ChatComposerPolicy.concentricInsetDp(
        rowHeightDp = NeoMumbleTokens.ChatComposerControlSize.value,
        buttonSizeDp = NeoMumbleTokens.ChatComposerEmbeddedSendButtonSize.value,
    ).dp
    val currentPhotoStackDragging by rememberUpdatedState(isPhotoStackDragging)
    val currentPhotoStackLocked by rememberUpdatedState(isPhotoStackLocked)
    val currentTimelineRootOffset by rememberUpdatedState(timelineRootOffset)
    val headerTopInset = if (isDirectChat && !directBackChannelName.isNullOrBlank()) {
        DirectMessageTokens.HeaderMinHeight + 1.dp
    } else {
        0.dp
    }

    val timelineBackdrop = rememberMochiBackdrop(background = palette.background)

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(palette.background),
    ) {
        // Record ONLY the scrolling timeline into timelineBackdrop; all floating chrome
        // (scroll-to-bottom button, mention popover, composer capsule) stay siblings outside
        // to strictly prevent self-sampling feedback loops.
        Box(
            modifier = Modifier
                .fillMaxSize()
                .padding(top = headerTopInset)
                .mochiBackdropSource(timelineBackdrop)
                .onGloballyPositioned { coords ->
                    if (coords.isAttached) {
                        timelineRootOffset = coords.positionInRoot()
                    }
                }
                // Tap-to-blur on blank timeline whitespace without stealing clicks on links/buttons/cards.
                .pointerInput(Unit) {
                    detectTapGestures(
                        onTap = {
                            revealedTimestampMsgId = null
                            focusManager.clearFocus()
                            keyboardController?.hide()
                        },
                    )
                }
                // Horizontal left-swipe gesture reveals per-message timestamps simultaneously (`<= 56dp`).
                // Gated on ALL 3 Photo Stack conditions per `docs/ui-reference/imessage-chat-v2/` §3.
                .pointerInput(reducedMotion, swipeRevealMaxPx) {
                    val touchSlop = viewConfiguration.touchSlop
                    awaitEachGesture {
                        val down = awaitFirstDown(requireUnconsumed = false)
                        val rootX = down.position.x + currentTimelineRootOffset.x
                        val rootY = down.position.y + currentTimelineRootOffset.y
                        val startedInPhotoStack = ReadReceiptPolicy.isPointInsideAnyRect(
                            x = rootX,
                            y = rootY,
                            leftTopRightBottoms = photoStackBoundsByMsgId.values,
                        )
                        val startedInBubble = ReadReceiptPolicy.isPointInsideAnyRect(
                            x = rootX,
                            y = rootY,
                            leftTopRightBottoms = bubbleBoundsByMsgId.values,
                        )
                        if (currentPhotoStackDragging || currentPhotoStackLocked || startedInPhotoStack || startedInBubble) {
                            if (swipeRevealOffset.value != 0f) {
                                coroutineScope.launch { swipeRevealOffset.snapTo(0f) }
                            }
                            return@awaitEachGesture
                        }
                        var swipeActive = false
                        var totalDx = 0f
                        var totalDy = 0f

                        while (true) {
                            val event = awaitPointerEvent()
                            val change = event.changes.firstOrNull() ?: break
                            if (!change.pressed || change.isConsumed || currentPhotoStackDragging || currentPhotoStackLocked) {
                                swipeActive = false
                                break
                            }
                            val delta = change.position - change.previousPosition
                            totalDx += delta.x
                            totalDy += delta.y

                            if (!swipeActive) {
                                if (totalDx < -touchSlop && abs(totalDx) > abs(totalDy) * 1.4f) {
                                    swipeActive = true
                                } else if (abs(totalDy) > touchSlop && abs(totalDy) > abs(totalDx)) {
                                    // Vertical scroll owns this gesture.
                                    break
                                }
                            }

                            if (swipeActive) {
                                val nextShift = totalDx.coerceIn(-swipeRevealMaxPx, 0f)
                                coroutineScope.launch {
                                    swipeRevealOffset.snapTo(nextShift)
                                }
                                change.consume()
                            }
                        }

                        if (swipeRevealOffset.value != 0f) {
                            coroutineScope.launch {
                                if (reducedMotion) {
                                    swipeRevealOffset.snapTo(0f)
                                } else {
                                    swipeRevealOffset.animateTo(
                                        targetValue = 0f,
                                        animationSpec = spring(
                                            dampingRatio = 0.82f,
                                            stiffness = Spring.StiffnessMedium,
                                        ),
                                    )
                                }
                            }
                        }
                    }
                },
        ) {
            LazyColumn(
                state = listState,
                modifier = Modifier
                    .fillMaxSize()
                    .onGloballyPositioned { coords ->
                        timelineViewportBoundsRef.value = if (coords.isAttached) {
                            coords.boundsInRoot().toThumbnailBoundsRect()
                        } else {
                            null
                        }
                    },
                contentPadding = PaddingValues(
                    start = 16.dp,
                    end = 16.dp,
                    top = 12.dp,
                    bottom = listBottomPadding,
                ),
                verticalArrangement = Arrangement.spacedBy(2.dp),
            ) {
                if (hiddenMessageCount > 0) {
                    item(
                        key = IMessageChatPresentation.SHOW_EARLIER_SLOT_KEY,
                        contentType = ChatTimelineContentType.SHOW_EARLIER,
                    ) {
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier.fillMaxWidth(),
                        ) {
                            TextButton(onClick = showEarlierMessages) {
                                Text(
                                    text = if (isChinese) {
                                        "显示更早的消息（$hiddenMessageCount）"
                                    } else {
                                        "Show earlier messages ($hiddenMessageCount)"
                                    },
                                    color = palette.accentBlue,
                                )
                            }
                        }
                    }
                }
                if (hasDmEmptyState) {
                    item(
                        key = IMessageChatPresentation.DM_EMPTY_SLOT_KEY,
                        contentType = ChatTimelineContentType.DM_EMPTY,
                    ) {
                        val peerIdVal = directPeerIdentity.orEmpty()
                        val peerNameVal = directPeerDisplayName?.trim()?.takeIf { it.isNotEmpty() } ?: channelName
                        DirectMessageEmptyState(
                            peerIdentity = peerIdVal,
                            peerDisplayName = peerNameVal,
                            peerHasAvatar = directPeerHasAvatar,
                            peerAvatarEtag = directPeerAvatarEtag,
                            isChinese = isChinese,
                            loadAvatar = loadAvatar,
                        )
                    }
                }
                for (section in timelineSections) {
                    when (section) {
                        is ChatTimelineSection.SystemSection -> {
                            val msg = messages[section.messageIndex]
                            item(
                                key = msg.id,
                                contentType = ChatTimelineContentType.SYSTEM_PILL,
                            ) {
                                SystemChatPill(message = msg)
                            }
                        }

                        is ChatTimelineSection.MessageGroupSection -> {
                            if (section.showTimeSeparator) {
                                item(
                                    key = IMessageChatPresentation.timeSeparatorSlotKey(section.id),
                                    contentType = ChatTimelineContentType.TIME_SEPARATOR,
                                ) {
                                    TimeSeparatorHeader(
                                        label = section.timeSeparatorLabel,
                                        topPadding = if (section.headerMessageIndex > 0) 10.dp else 4.dp,
                                        bottomPadding = 4.dp,
                                    )
                                }
                            }
                            if (section.showSenderHeader) {
                                val headerMsg = messages[section.headerMessageIndex]
                                val sectionMsgCount = section.messageIndices.size
                                val headerPillAlignment = if (headerMsg.isLocal) Alignment.CenterEnd else Alignment.CenterStart
                                stickyHeader(
                                    key = IMessageChatPresentation.senderHeaderSlotKey(section.id),
                                    contentType = ChatTimelineContentType.SENDER_HEADER,
                                ) { headerIndex ->
                                    val sectionEndIndex = headerIndex + sectionMsgCount
                                    val isScrolledPastSection by remember(listState, sectionEndIndex) {
                                        derivedStateOf { listState.firstVisibleItemIndex > sectionEndIndex }
                                    }
                                    val fontScale = density.fontScale.coerceAtLeast(1f)
                                    val pillMetrics = remember(fontScale) {
                                        ConcentricPillMetrics.compute(
                                            contentHeightDp = ConcentricPillMetrics.DEFAULT_HEIGHT_DP * fontScale,
                                            paddingDp = ConcentricPillMetrics.DEFAULT_PADDING_DP,
                                        )
                                    }
                                    val headerSlotHeight = pillMetrics.heightDp.dp + 10.dp
                                    val stickyHeaderAlpha by animateFloatAsState(
                                        targetValue = if (isScrolledPastSection) 0f else 1f,
                                        animationSpec = MumboMotionTokens.floatSpec(
                                            kind = MumboMotionTokenKind.STATE_CROSSFADE,
                                            reducedMotion = reducedMotion,
                                        ),
                                        label = "stickyHeaderHandoff",
                                    )
                                    Box(
                                        modifier = Modifier
                                            .fillMaxWidth()
                                            .height(headerSlotHeight),
                                    ) {
                                        if (!isScrolledPastSection || stickyHeaderAlpha > 0.01f) {
                                            SenderHeaderPill(
                                                message = headerMsg,
                                                isElevated = true,
                                                isChinese = isChinese,
                                                localIdentity = localIdentity,
                                                isPeerIgnored = headerMsg.senderId.trim() in ignoredIdentities,
                                                onInspectSender = if (!isScrolledPastSection) onInspectSender else null,
                                                onOpenDirectMessage = if (!isScrolledPastSection) onOpenDirectMessage else null,
                                                onToggleIgnoreUser = if (!isScrolledPastSection) onToggleIgnoreUser else null,
                                                modifier = Modifier
                                                    .align(headerPillAlignment)
                                                    .graphicsLayer {
                                                        alpha = stickyHeaderAlpha
                                                        val layoutInfo = listState.layoutInfo
                                                        val visibleItems = layoutInfo.visibleItemsInfo
                                                        val headerItem = visibleItems.firstOrNull { it.index == headerIndex }
                                                        val lastGroupItem = visibleItems.firstOrNull { it.index == sectionEndIndex }
                                                        translationY = IMessageChatPresentation.computeStickyHeaderPushOffsetPx(
                                                            headerOffsetPx = headerItem?.offset,
                                                            headerSizePx = headerItem?.size ?: 0,
                                                            viewportStartOffsetPx = layoutInfo.viewportStartOffset,
                                                            lastGroupItemBottomPx = lastGroupItem?.let { it.offset + it.size },
                                                            firstVisibleItemIndex = listState.firstVisibleItemIndex,
                                                            sectionEndIndex = sectionEndIndex,
                                                        )
                                                    }
                                                    .padding(
                                                        start = if (headerMsg.isLocal) {
                                                            NeoMumbleTokens.ChatOppositeBubbleMinSpacer
                                                        } else {
                                                            NeoMumbleTokens.IMessageTailWidth
                                                        },
                                                        end = if (headerMsg.isLocal) {
                                                            NeoMumbleTokens.IMessageTailWidth
                                                        } else {
                                                            NeoMumbleTokens.ChatOppositeBubbleMinSpacer
                                                        },
                                                        top = 8.dp,
                                                        bottom = 2.dp,
                                                    ),
                                            )
                                        }
                                    }
                                }
                            }
                            items(
                                items = section.messageIndices,
                                key = { msgIndex -> messages[msgIndex].id },
                                contentType = { msgIndex -> chatMessageContentType(messages[msgIndex]) },
                            ) { msgIndex ->
                                val msg = messages[msgIndex]
                                val position = IMessageChatPresentation.computeBubblePosition(msgIndex, groupingEntries)
                                val showDeliverySubtitle = msg.isLocal && (
                                    msg.deliveryState == MessageDeliveryState.SENDING ||
                                        msg.deliveryState == MessageDeliveryState.FAILED ||
                                        msg.id == latestSentOutgoingId
                                    )
                                val isNewArrival = msg.id !in initialMessageIds
                                val isTimestampRevealed = revealedTimestampMsgId == msg.id
                                val isGroupTopWithoutHeader = !section.showSenderHeader &&
                                    !section.showTimeSeparator &&
                                    (position == IMessageBubblePosition.SINGLE || position == IMessageBubblePosition.FIRST)

                                ChatBubbleGroupItem(
                                    message = msg,
                                    position = position,
                                    showSenderHeader = false,
                                    showDeliverySubtitle = showDeliverySubtitle,
                                    isDirectChat = isDirectChat,
                                    readByCount = readCountLookup(msg),
                                    isReadByPeer = isDirectReadByPeerLookup(msg),
                                    watermarkReaders = watermarkReadersLookup(msg),
                                    outgoingReaders = outgoingReadersLookup(msg),
                                    directPeerReadAt = directPeerReadAtLookup(msg),
                                    directPeerIdentity = directPeerIdentity,
                                    directPeerDisplayName = directPeerDisplayName,
                                    directPeerHasAvatar = directPeerHasAvatar,
                                    directPeerAvatarEtag = directPeerAvatarEtag,
                                    onInspectReaders = onInspectReaders?.let { handler -> { handler(msg) } },
                                    loadAvatar = loadAvatar,
                                    localIdentity = localIdentity,
                                    isPeerIgnored = msg.senderId.trim() in ignoredIdentities,
                                    isHighlighted = highlightedMessageId == msg.id,
                                    replyTargetMessage = msg.replyToId?.let { messagesById[it] },
                                    canReact = onToggleReaction != null && MessageActionPolicy.canReactToMessage(msg),
                                    onToggleReaction = if (onToggleReaction != null && MessageActionPolicy.canReactToMessage(msg)) {
                                        { emoji -> onToggleReaction(msg.id, emoji) }
                                    } else {
                                        null
                                    },
                                    onOpenMoreEmoji = if (onToggleReaction != null && MessageActionPolicy.canReactToMessage(msg)) {
                                        { emojiPickerTargetMessageId = msg.id }
                                    } else {
                                        null
                                    },
                                    canReply = MessageActionPolicy.canReplyToMessage(msg),
                                    onReply = if (MessageActionPolicy.canReplyToMessage(msg)) {
                                        { startReplyingToMessage(msg) }
                                    } else {
                                        null
                                    },
                                    onJumpToReply = jumpToMessageById,
                                    canEdit = hasActiveEditHandler && MentionsAndDmPolicy.canEditMessage(msg, localIdentity),
                                    onEdit = if (hasActiveEditHandler && MentionsAndDmPolicy.canEditMessage(msg, localIdentity)) {
                                        { startEditingMessage(msg) }
                                    } else {
                                        null
                                    },
                                    canDelete = onDeleteMessage != null && MessageActionPolicy.canDeleteMessage(
                                        message = msg,
                                        localIdentity = localIdentity,
                                        canManageChannelMessages = canManageMessages,
                                        isDirectChat = isDirectChat,
                                    ),
                                    onDelete = if (onDeleteMessage != null && MessageActionPolicy.canDeleteMessage(
                                            message = msg,
                                            localIdentity = localIdentity,
                                            canManageChannelMessages = canManageMessages,
                                            isDirectChat = isDirectChat,
                                        )
                                    ) {
                                        { deleteConfirmMessage = msg }
                                    } else {
                                        null
                                    },
                                    mentionDisplayNameLookup = mentionDisplayNameLookup,
                                    onTapMentionUser = onTapMentionUser,
                                    onInspectSender = onInspectSender,
                                    onOpenDirectMessage = onOpenDirectMessage,
                                    onToggleIgnoreUser = onToggleIgnoreUser,
                                    swipeOffsetPxProvider = swipeOffsetProvider,
                                    isTimestampRevealed = isTimestampRevealed,
                                    animateEntrance = isNewArrival,
                                    reducedMotion = reducedMotion,
                                    attachmentMetadataById = attachmentMetadataById,
                                    loadAttachmentBytes = loadAttachmentBytes,
                                    onToggleTimestampReveal = {
                                        revealedTimestampMsgId =
                                            if (revealedTimestampMsgId == msg.id) null else msg.id
                                    },
                                    onPhotoStackDragActiveChange = { dragging ->
                                        isPhotoStackDragging = dragging
                                    },
                                    onPhotoStackInteractionLockChange = { locked ->
                                        isPhotoStackLocked = locked
                                    },
                                    onPhotoStackBoundsChanged = { bounds ->
                                        if (bounds != null && !bounds.isEmpty) {
                                            photoStackBoundsByMsgId[msg.id] = floatArrayOf(
                                                bounds.left,
                                                bounds.top,
                                                bounds.right,
                                                bounds.bottom,
                                            )
                                        } else {
                                            photoStackBoundsByMsgId.remove(msg.id)
                                        }
                                    },
                                    onBubbleBoundsChanged = { bounds ->
                                        if (bounds != null && !bounds.isEmpty) {
                                            bubbleBoundsByMsgId[msg.id] = floatArrayOf(
                                                bounds.left,
                                                bounds.top,
                                                bounds.right,
                                                bounds.bottom,
                                            )
                                        } else {
                                            bubbleBoundsByMsgId.remove(msg.id)
                                        }
                                    },
                                    onPrefetchOriginal = onPrefetchOriginal,
                                    originalStatesById = originalStatesById,
                                    onEnqueueOriginal = onEnqueueOriginal,
                                    onRetryOriginal = onRetryOriginal,
                                    loadLiveVideoFile = loadLiveVideoFile,
                                    isInVoiceCall = isInVoiceChannel,
                                    isDeafened = isDeafened,
                                    attachmentRetentionSeconds = attachmentRetentionSeconds,
                                    onAttachmentExpired = onAttachmentExpired,
                                    boundsRegistry = galleryBoundsRegistry,
                                    onOpenGallery = { ids, initialIndex, originBounds ->
                                        if (loadAttachmentBytes != null && ids.isNotEmpty()) {
                                            val safeIdx = IMessageChatPresentation.clampPagerIndex(initialIndex, ids.size)
                                            val activeId = ids[safeIdx]
                                            val liveEntry = galleryBoundsRegistry.resolveEntry(activeId)
                                            gallerySelection = GallerySelection(
                                                attachmentIds = ids,
                                                initialIndex = safeIdx,
                                                originBounds = liveEntry?.rect?.toComposeRect() ?: originBounds,
                                                originFillsBounds = liveEntry?.fillsBounds ?: false,
                                            )
                                        }
                                    },
                                    modifier = if (isGroupTopWithoutHeader) {
                                        Modifier.padding(top = 6.dp)
                                    } else {
                                        Modifier
                                    },
                                )
                            }
                        }
                    }
                }

                if (hasTypingIndicator) {
                    item(
                        key = IMessageChatPresentation.TYPING_INDICATOR_SLOT_KEY,
                        contentType = ChatTimelineContentType.TYPING_INDICATOR,
                    ) {
                        var typingRowVisible by remember { mutableStateOf(false) }
                        LaunchedEffect(Unit) { typingRowVisible = true }
                        AnimatedVisibility(
                            visible = typingRowVisible,
                            enter = MumboMotionTokens.typingIndicatorEnter(reducedMotion),
                            exit = MumboMotionTokens.typingIndicatorExit(reducedMotion),
                        ) {
                            if (typingEntries.isNotEmpty()) {
                                IMessageTypingIndicatorBubble(
                                    typingEntries = typingEntries,
                                    reducedMotion = reducedMotion,
                                    ringColor = palette.chatBubbleIncomingGlass,
                                    loadAvatar = loadAvatar,
                                    isChinese = isChinese,
                                    modifier = Modifier.padding(top = 6.dp, bottom = 4.dp),
                                )
                            } else {
                                IMessageTypingIndicatorBubble(
                                    typingUsers = typingUsers,
                                    reducedMotion = reducedMotion,
                                    modifier = Modifier.padding(top = 6.dp, bottom = 4.dp),
                                )
                            }
                        }
                    }
                }

                // Keyboard bottom spacer avoids resizing the LazyColumn viewport on every IME frame.
                item(
                    key = IMessageChatPresentation.IME_SPACER_SLOT_KEY,
                    contentType = ChatTimelineContentType.IME_SPACER,
                ) {
                    Spacer(modifier = Modifier.windowInsetsBottomHeight(WindowInsets.ime))
                }
            }

            MumboScrollEdgeOverlay(
                listState = listState,
                edgeColor = palette.background,
                hasContent = messages.isNotEmpty(),
                modifier = Modifier.fillMaxSize(),
            )
        }

        // Floating glass scroll-to-bottom pill (`36.dp`, animated enter/exit & animated unread badge).
        val floatingOffsetPx = with(density) { MumboMotionTokens.FloatingControlOffsetY.roundToPx() }
        CompositionLocalProvider(LocalMochiBackdrop provides timelineBackdrop) {
            AnimatedVisibility(
                visible = isJumpButtonVisible && !isJumpingToBottom && messages.isNotEmpty(),
                enter = MumboMotionTokens.floatingControlEnter(
                    offsetYPx = floatingOffsetPx,
                    reducedMotion = reducedMotion,
                ),
                exit = MumboMotionTokens.floatingControlExit(
                    offsetYPx = floatingOffsetPx,
                    reducedMotion = reducedMotion,
                ),
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .imePadding()
                    .padding(bottom = scrollJumpBottomPadding),
            ) {
                FloatingScrollToBottomButton(
                    unreadCount = unseenBelowCount,
                    reducedMotion = reducedMotion,
                    onClick = {
                        isJumpingToBottom = true
                        isLockedToBottom = true
                        isJumpButtonVisible = false
                        unseenBelowCount = 0
                        lastSeenMessageCount = messages.size
                        currentOnReportLatestRead?.invoke()
                        coroutineScope.launch {
                            try {
                                if (reducedMotion) {
                                    listState.scrollToItem(currentTimelineBottomIndex)
                                } else {
                                    listState.animateScrollToItem(currentTimelineBottomIndex)
                                }
                            } catch (cancel: CancellationException) {
                                val nearBottom = ChatScrollPolicy.isAtBottom(
                                    distancePx = timelineDistanceToBottomPx(),
                                    density = density.density,
                                    canScrollForward = listState.canScrollForward,
                                    hasMessages = currentMessagesSize > 0,
                                )
                                if (!nearBottom) {
                                    historyWindow.pin(currentMessagesSize)
                                }
                                isLockedToBottom = nearBottom
                                throw cancel
                            } finally {
                                isJumpingToBottom = false
                            }
                        }
                    },
                )
            }
        }

        val safeBackChannel = directBackChannelName
        val safeCloseDm = onCloseDirectChat
        if (isDirectChat && !safeBackChannel.isNullOrBlank() && safeCloseDm != null) {
            val peerIdVal = directPeerIdentity.orEmpty()
            val peerNameVal = directPeerDisplayName?.trim()?.takeIf { it.isNotEmpty() } ?: channelName
            DirectMessageHeader(
                peerIdentity = peerIdVal,
                peerDisplayName = peerNameVal,
                isOnline = directPeerOnline,
                backChannelName = safeBackChannel,
                peerHasAvatar = directPeerHasAvatar,
                peerAvatarEtag = directPeerAvatarEtag,
                onBackToChannel = safeCloseDm,
                isChinese = isChinese,
                loadAvatar = loadAvatar,
                modifier = Modifier
                    .align(Alignment.TopCenter)
                    .zIndex(2f),
            )
        }

        // Floating rounded Liquid Glass composer bar with soft vertical fade (no hard divider).
        // Zero standalone "Paste image" button: rich images paste directly via `Modifier.contentReceiver`.
        CompositionLocalProvider(LocalMochiBackdrop provides timelineBackdrop) {
            Column(
                modifier = Modifier
                    .align(Alignment.BottomCenter)
                    .fillMaxWidth()
                    .imePadding()
                    .background(
                        Brush.verticalGradient(
                            colors = listOf(
                                Color.Transparent,
                                palette.background.copy(alpha = 0.86f),
                                palette.background,
                            ),
                        ),
                    )
                    .padding(top = 10.dp),
            ) {
            // Floating composer notice pill (e.g., deleted/unavailable quote jump or upload notice).
            val activeComposerNotice = localComposerNotice ?: composerNotice?.trim()?.takeIf { it.isNotEmpty() }
            var lastComposerNotice by remember { mutableStateOf("") }
            if (activeComposerNotice != null) {
                lastComposerNotice = activeComposerNotice
            }
            AnimatedVisibility(
                visible = activeComposerNotice != null,
                enter = MumboMotionTokens.bannerSlideEnter(
                    fromTop = false,
                    reducedMotion = reducedMotion,
                ),
                exit = MumboMotionTokens.bannerSlideExit(
                    fromTop = false,
                    reducedMotion = reducedMotion,
                ),
            ) {
                ComposerNoticePill(
                    text = activeComposerNotice ?: lastComposerNotice,
                    onDismiss = { localComposerNotice = null },
                    modifier = Modifier.padding(
                        start = 14.dp,
                        end = 14.dp,
                        bottom = 6.dp,
                    ),
                )
            }

            // Floating `@` mention autocomplete popover directly above the `#525` composer bar.
            AnimatedVisibility(
                visible = isMentionPopoverOpen,
                enter = MumboMotionTokens.bannerSlideEnter(
                    fromTop = false,
                    reducedMotion = reducedMotion,
                    expandVerticallyToo = false,
                ),
                exit = MumboMotionTokens.bannerSlideExit(
                    fromTop = false,
                    reducedMotion = reducedMotion,
                    shrinkVerticallyToo = false,
                ),
            ) {
                MentionAutocompleteOverlay(
                    candidates = filteredMentionCandidates,
                    selectedIndex = mentionHighlightIndex,
                    onSelectCandidate = acceptMentionCandidate,
                    isChinese = isChinese,
                    loadAvatar = loadAvatar,
                    modifier = Modifier.padding(
                        start = 14.dp,
                        end = 14.dp,
                        bottom = MentionTokens.PopoverBottomSpacing,
                    ),
                )
            }

            Column(modifier = Modifier.onSizeChanged { composerHeightPx = it.height }) {
            AnimatedVisibility(
                visible = isDirectChat && showGuestDirectMessageBanner && onOpenAccountAuth != null,
                enter = MumboMotionTokens.bannerSlideEnter(
                    fromTop = false,
                    reducedMotion = reducedMotion,
                ),
                exit = MumboMotionTokens.bannerSlideExit(
                    fromTop = false,
                    reducedMotion = reducedMotion,
                ),
            ) {
                onOpenAccountAuth?.let { signInHandler ->
                    GuestDirectMessageBanner(
                        onSignIn = signInHandler,
                        isChinese = isChinese,
                        modifier = Modifier.padding(start = 14.dp, end = 14.dp, bottom = 6.dp),
                    )
                }
            }
            if (isDirectChat) {
                val peerNameVal = directPeerDisplayName?.trim()?.takeIf { it.isNotEmpty() } ?: channelName
                DirectMessagePrivacyFooter(
                    peerDisplayName = peerNameVal,
                    isChinese = isChinese,
                    modifier = Modifier.padding(bottom = 4.dp),
                )
            }

            // Static Edit / Reply Banner inside composer dock chrome (flat alpha surface + hairline border, zero shaders).
            val composerBannerMode: Any? = editingMessage ?: replyingToMessage
            var lastComposerBannerMode by remember { mutableStateOf<Any?>(null) }
            if (composerBannerMode != null) {
                lastComposerBannerMode = composerBannerMode
            }
            AnimatedVisibility(
                visible = composerBannerMode != null,
                enter = MumboMotionTokens.bannerSlideEnter(
                    fromTop = false,
                    reducedMotion = reducedMotion,
                ),
                exit = MumboMotionTokens.bannerSlideExit(
                    fromTop = false,
                    reducedMotion = reducedMotion,
                ),
            ) {
                AnimatedContent(
                    targetState = composerBannerMode ?: lastComposerBannerMode,
                    transitionSpec = { MumboMotionTokens.stateCrossfadeContentTransform(reducedMotion) },
                    label = "composerEditReplyBanner",
                ) { activeBanner ->
                    when (activeBanner) {
                        is EditingMessageDraft -> ComposerEditBanner(
                            previewBody = activeBanner.originalBody,
                            isChinese = isChinese,
                            onCancel = { cancelEditing(true) },
                            modifier = Modifier.padding(
                                start = 14.dp,
                                end = 14.dp,
                                bottom = 6.dp,
                            ),
                        )

                        is ChannelChatMessage -> ComposerReplyBanner(
                            senderName = activeBanner.senderName,
                            previewBody = MessageActionPolicy.formatReplyPreview(activeBanner, isChinese),
                            isChinese = isChinese,
                            onCancel = { cancelReplying(true) },
                            modifier = Modifier.padding(
                                start = 14.dp,
                                end = 14.dp,
                                bottom = 6.dp,
                            ),
                        )
                    }
                }
            }

            // iMessage v2 capsule composer row: [36dp + menu] [18dp glass capsule: pending strip, divider, text + embedded 28dp ↑]
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(
                        start = 14.dp,
                        end = 14.dp,
                        bottom = if (bottomInsetForTabs) 82.dp else 10.dp,
                    ),
                verticalAlignment = Alignment.Bottom,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Box {
                    MochiStaticGlassCapsule(
                        fallbackColor = palette.glassElevated,
                        border = palette.glassBorderStroke(palette.chatGlassPillBorder),
                        shadowElevation = 3.dp,
                        modifier = Modifier
                            .size(NeoMumbleTokens.ChatComposerControlSize)
                            .clip(g2CapsuleShape())
                            .clickable { showPlusMenu = true }
                            .semantics {
                                contentDescription = if (activeStreamCount > 0) {
                                    "More composer actions, $activeStreamCount active streams"
                                } else {
                                    "More composer actions"
                                }
                            },
                    ) {
                        Box(contentAlignment = Alignment.Center) {
                            Icon(
                                imageVector = Icons.Default.Add,
                                contentDescription = null,
                                tint = palette.labelPrimary,
                                modifier = Modifier.size(15.dp),
                            )
                        }
                    }

                    if (activeStreamCount > 0) {
                        Surface(
                            shape = CircleShape,
                            color = palette.unreadBadgeBackground,
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .offset(x = 4.dp, y = (-4).dp),
                        ) {
                            Text(
                                text = ReadReceiptPolicy.formatUnreadBadge(activeStreamCount) ?: "",
                                color = palette.unreadBadgeContent,
                                fontSize = 9.sp,
                                fontWeight = FontWeight.Bold,
                                style = MaterialTheme.typography.labelSmall.copy(
                                    fontFeatureSettings = "tnum",
                                ),
                                modifier = Modifier.padding(horizontal = 4.dp, vertical = 1.dp),
                            )
                        }
                    }

                    DropdownMenu(
                        expanded = showPlusMenu,
                        onDismissRequest = { showPlusMenu = false },
                        containerColor = palette.secondaryBackground,
                    ) {
                        if (isInVoiceChannel) {
                            DropdownMenuItem(
                                text = {
                                    Text(
                                        text = if (isScreenSharing) "Live" else "Go Live",
                                        color = if (isScreenSharing) NeoMumbleTokens.LiveRed else palette.labelPrimary,
                                        fontWeight = if (isScreenSharing) FontWeight.SemiBold else FontWeight.Normal,
                                    )
                                },
                                leadingIcon = {
                                    Icon(
                                        imageVector = if (isScreenSharing) Icons.Default.StopScreenShare else Icons.Default.Sensors,
                                        contentDescription = null,
                                        tint = if (isScreenSharing) NeoMumbleTokens.LiveRed else palette.labelPrimary,
                                    )
                                },
                                onClick = {
                                    showPlusMenu = false
                                    onOpenGoLive()
                                },
                            )
                            HorizontalDivider(color = palette.glassBorder)
                        }
                        if (ComposerCameraMenuPolicy.isTakePhotoVisible(isDirectChat = isDirectChat)) {
                            val takePhotoEnabled = ComposerCameraMenuPolicy.isTakePhotoEnabled(
                                pendingAttachmentCount = pendingAttachments.size,
                                isDirectChat = isDirectChat,
                            )
                            DropdownMenuItem(
                                text = {
                                    Text(
                                        text = MobileCameraCopy.takePhoto(isChinese),
                                        color = if (takePhotoEnabled) palette.labelPrimary else palette.labelTertiary,
                                    )
                                },
                                leadingIcon = {
                                    Icon(
                                        imageVector = Icons.Default.PhotoCamera,
                                        contentDescription = null,
                                        tint = if (takePhotoEnabled) palette.labelPrimary else palette.labelTertiary,
                                    )
                                },
                                enabled = takePhotoEnabled,
                                onClick = {
                                    showPlusMenu = false
                                    onTakePhoto()
                                },
                            )
                        }
                        DropdownMenuItem(
                            text = { Text("Send Image", color = if (canPickMore) palette.labelPrimary else palette.labelTertiary) },
                            leadingIcon = {
                                Icon(
                                    imageVector = Icons.Default.Image,
                                    contentDescription = null,
                                    tint = if (canPickMore) palette.labelPrimary else palette.labelTertiary,
                                )
                            },
                            enabled = canPickMore,
                            onClick = {
                                showPlusMenu = false
                                onPickImages()
                            },
                        )
                        DropdownMenuItem(
                            text = { Text("Send File", color = if (canPickMore) palette.labelPrimary else palette.labelTertiary) },
                            leadingIcon = {
                                Icon(
                                    imageVector = Icons.Default.AttachFile,
                                    contentDescription = null,
                                    tint = if (canPickMore) palette.labelPrimary else palette.labelTertiary,
                                )
                            },
                            enabled = canPickMore,
                            onClick = {
                                showPlusMenu = false
                                onPickFile()
                            },
                        )
                        HorizontalDivider(color = palette.glassBorder)
                        DropdownMenuItem(
                            text = {
                                Text(
                                    text = if (activeStreamCount > 0) "Streams ($activeStreamCount)" else "Streams",
                                    color = palette.labelPrimary,
                                )
                            },
                            leadingIcon = {
                                Icon(
                                    imageVector = Icons.Default.ScreenShare,
                                    contentDescription = null,
                                    tint = if (activeStreamCount > 0) palette.accentBlue else palette.labelPrimary,
                                )
                            },
                            onClick = {
                                showPlusMenu = false
                                onOpenStreams()
                            },
                        )
                    }
                }

                MochiStaticGlassChrome(
                    fallbackColor = palette.glassElevated,
                    cornerRadius = NeoMumbleTokens.ChatComposerFieldCornerRadius,
                    border = androidx.compose.foundation.BorderStroke(
                        width = if (isComposerFocused) 1.5.dp else 1.dp,
                        color = if (isComposerFocused) {
                            palette.accentBlue.copy(alpha = 0.55f)
                        } else {
                            palette.chatGlassPillBorder
                        },
                    ),
                    shadowElevation = 3.dp,
                    contentAlignment = Alignment.CenterStart,
                    showSpecularHighlight = !isComposerFocused,
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = NeoMumbleTokens.ChatComposerControlSize),
                ) {
                    Column(modifier = Modifier.fillMaxWidth()) {
                    ComposerPendingStrip(
                        attachments = pendingAttachments,
                        reducedMotion = reducedMotion,
                        onRemove = onRemovePendingAttachment,
                        onRetry = onRetryPendingAttachment,
                    )
                    Row(
                        verticalAlignment = Alignment.Bottom,
                        modifier = Modifier.fillMaxWidth(),
                    ) {
                        BasicTextField(
                            state = textFieldState,
                            textStyle = MaterialTheme.typography.bodyMedium.copy(
                                color = palette.labelPrimary,
                            ),
                            cursorBrush = SolidColor(palette.accentBlue),
                            lineLimits = TextFieldLineLimits.MultiLine(
                                minHeightInLines = 1,
                                maxHeightInLines = 5,
                            ),
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                            onKeyboardAction = { _ -> send() },
                            decorator = { innerTextField ->
                                Box(
                                    contentAlignment = Alignment.CenterStart,
                                    modifier = Modifier
                                        .fillMaxWidth()
                                        .padding(
                                            start = 14.dp,
                                            end = if (showSendButton) 4.dp else 14.dp,
                                            top = 8.dp,
                                            bottom = 8.dp,
                                        ),
                                ) {
                                    if (draftText.isEmpty()) {
                                        val placeholderName = ChatComposerPolicy.placeholder(
                                            channelName = channelName,
                                            directPeerName = if (isDirectChat) {
                                                directPeerDisplayName?.trim()?.takeIf { it.isNotEmpty() } ?: channelName
                                            } else {
                                                null
                                            },
                                            isJoined = isJoined,
                                            isChinese = isChinese,
                                        )
                                        Text(
                                            text = placeholderName,
                                            style = MaterialTheme.typography.bodyMedium,
                                            color = palette.labelTertiary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                    // `innerTextField()` must always be invoked unconditionally.
                                    innerTextField()
                                }
                            },
                            modifier = Modifier
                                .weight(1f)
                                .focusRequester(composerFocusRequester)
                                .onPreviewKeyEvent { keyEvent ->
                                    if (keyEvent.type != KeyEventType.KeyDown) {
                                        return@onPreviewKeyEvent false
                                    }
                                    val isImeComposing = textFieldState.composition != null
                                    if (isImeComposing) {
                                        return@onPreviewKeyEvent false
                                    }
                                    if (isMentionPopoverOpen) {
                                        when (keyEvent.key) {
                                            Key.Tab -> {
                                                val chosen = filteredMentionCandidates.getOrNull(mentionHighlightIndex)
                                                if (chosen != null) acceptMentionCandidate(chosen)
                                                return@onPreviewKeyEvent true
                                            }
                                            Key.Enter, Key.NumPadEnter -> {
                                                if (keyEvent.isShiftPressed) {
                                                    return@onPreviewKeyEvent false
                                                }
                                                val chosen = filteredMentionCandidates.getOrNull(mentionHighlightIndex)
                                                if (chosen != null) acceptMentionCandidate(chosen)
                                                return@onPreviewKeyEvent true
                                            }
                                            else -> Unit
                                        }
                                    }
                                    val normalizedKey = when (keyEvent.key) {
                                        Key.DirectionUp -> ComposerQuickEditKey.DIRECTION_UP
                                        Key.DirectionDown -> ComposerQuickEditKey.DIRECTION_DOWN
                                        Key.Escape -> ComposerQuickEditKey.ESCAPE
                                        else -> ComposerQuickEditKey.OTHER
                                    }
                                    val hasModifier = keyEvent.isShiftPressed ||
                                        keyEvent.isAltPressed ||
                                        keyEvent.isCtrlPressed ||
                                        keyEvent.isMetaPressed
                                    val canEditLastMessage = hasActiveEditHandler &&
                                        MentionsAndDmPolicy.resolveLatestEditableMessage(
                                            messages = messages,
                                            localIdentity = localIdentity,
                                        ) != null
                                    when (
                                        MentionsAndDmPolicy.resolveComposerQuickEditKeyAction(
                                            key = normalizedKey,
                                            isImeComposing = false,
                                            isMentionPopoverOpen = isMentionPopoverOpen,
                                            hasModifierKeys = hasModifier,
                                            draftIsEmpty = textFieldState.text.isEmpty(),
                                            hasPendingAttachments = pendingAttachments.isNotEmpty(),
                                            isEditing = editingMessage != null,
                                            isReplying = replyingToMessage != null,
                                            canEditLastMessage = canEditLastMessage,
                                        )
                                    ) {
                                        ComposerQuickEditKeyAction.MENTION_POPOVER_DOWN -> {
                                            mentionHighlightIndex = (mentionHighlightIndex + 1) % filteredMentionCandidates.size
                                            true
                                        }
                                        ComposerQuickEditKeyAction.MENTION_POPOVER_UP -> {
                                            mentionHighlightIndex = (mentionHighlightIndex - 1 + filteredMentionCandidates.size) % filteredMentionCandidates.size
                                            true
                                        }
                                        ComposerQuickEditKeyAction.MENTION_POPOVER_DISMISS -> {
                                            activeMentionQuery?.let { mentionDismissedAtStart = it.startIndex }
                                            true
                                        }
                                        ComposerQuickEditKeyAction.START_QUICK_EDIT -> {
                                            val target = MentionsAndDmPolicy.resolveLatestEditableMessage(
                                                messages = messages,
                                                localIdentity = localIdentity,
                                            )
                                            if (target != null) {
                                                startEditingMessage(target)
                                                true
                                            } else {
                                                false
                                            }
                                        }
                                        ComposerQuickEditKeyAction.CANCEL_EDIT_KEEP_FOCUS -> {
                                            cancelEditing(true)
                                            true
                                        }
                                        ComposerQuickEditKeyAction.PASS_THROUGH -> {
                                            if (normalizedKey == ComposerQuickEditKey.ESCAPE && replyingToMessage != null) {
                                                cancelReplying(true)
                                                true
                                            } else {
                                                false
                                            }
                                        }
                                    }
                                }
                                .contentReceiver(receiveContentListener)
                                .onFocusChanged { focusState ->
                                    isComposerFocused = focusState.isFocused
                                    if (!focusState.isFocused) {
                                        currentOnComposerTypingStopped?.invoke()
                                    }
                                },
                        )

                        AnimatedVisibility(
                            visible = showSendButton,
                            enter = if (reducedMotion) {
                                fadeIn(tween(150))
                            } else {
                                fadeIn(tween(150)) + scaleIn(
                                    initialScale = 0.72f,
                                    animationSpec = spring(
                                        dampingRatio = 0.80f,
                                        stiffness = COMPOSER_SEND_SPRING_STIFFNESS,
                                    ),
                                )
                            },
                            exit = if (reducedMotion) {
                                fadeOut(tween(150))
                            } else {
                                fadeOut(tween(150)) + scaleOut(
                                    targetScale = 0.72f,
                                    animationSpec = tween(150),
                                )
                            },
                            modifier = Modifier.padding(end = sendInset, bottom = sendInset, top = sendInset),
                        ) {
                            Box(
                                contentAlignment = Alignment.Center,
                                modifier = Modifier
                                    .size(NeoMumbleTokens.ChatComposerEmbeddedSendButtonSize)
                                    .then(
                                        if (canSend) {
                                            Modifier
                                                .shadow(
                                                    elevation = 4.dp,
                                                    shape = CircleShape,
                                                    ambientColor = palette.accentBlue.copy(alpha = 0.32f),
                                                    spotColor = palette.accentBlue.copy(alpha = 0.32f),
                                                )
                                                .background(
                                                    brush = Brush.verticalGradient(
                                                        colors = listOf(
                                                            palette.chatBubbleOutgoingStart,
                                                            palette.chatBubbleOutgoingEnd,
                                                        ),
                                                    ),
                                                    shape = CircleShape,
                                                )
                                                .border(
                                                    width = NeoMumbleTokens.GlassSpecularStrokeWidth,
                                                    color = Color.White.copy(alpha = 0.26f),
                                                    shape = CircleShape,
                                                )
                                        } else {
                                            Modifier
                                                .background(palette.glassSurface, CircleShape)
                                                .border(1.dp, palette.chatGlassPillBorder, CircleShape)
                                        },
                                    )
                                    .clip(CircleShape)
                                    .clickable(enabled = canSend, onClick = send)
                                    .semantics {
                                        contentDescription = "Send message"
                                    },
                            ) {
                                Icon(
                                    imageVector = Icons.Default.ArrowUpward,
                                    contentDescription = null,
                                    tint = if (canSend) Color.White else palette.labelTertiary,
                                    modifier = Modifier.size(13.dp),
                                )
                            }
                        }
                    }
                    }
                }
            }
            }
        }
        }
    }

    val activeGallery = gallerySelection
    if (activeGallery != null && loadAttachmentBytes != null) {
        val readyOriginalFilesById = remember(originalStatesById) {
            originalStatesById.mapNotNull { (id, st) ->
                st.readyFileOrNull?.let { file -> id to file }
            }.toMap()
        }
        FullScreenImageGalleryDialog(
            attachmentIds = activeGallery.attachmentIds,
            initialIndex = activeGallery.initialIndex,
            metadataById = attachmentMetadataById,
            loadAttachmentBytes = loadAttachmentBytes,
            originBounds = activeGallery.originBounds,
            originFillsBounds = activeGallery.originFillsBounds,
            resolveOriginBounds = { id -> galleryBoundsRegistry.resolveEntry(id) },
            reducedMotion = reducedMotion,
            readyOriginalFilesById = readyOriginalFilesById,
            originalStatesById = originalStatesById,
            loadLiveVideoFile = loadLiveVideoFile,
            isInVoiceCall = isInVoiceCall,
            isDeafened = isDeafened,
            attachmentRetentionSeconds = attachmentRetentionSeconds,
            onAttachmentExpired = onAttachmentExpired,
            onDismiss = { gallerySelection = null },
        )
    }

    val emojiTargetId = emojiPickerTargetMessageId
    if (emojiTargetId != null && onToggleReaction != null) {
        QuickReactionEmojiPickerDialog(
            isChinese = isChinese,
            onSelectEmoji = { emoji ->
                emojiPickerTargetMessageId = null
                onToggleReaction(emojiTargetId, emoji)
            },
            onDismiss = { emojiPickerTargetMessageId = null },
        )
    }

    val pendingDelete = deleteConfirmMessage
    if (pendingDelete != null && onDeleteMessage != null) {
        AlertDialog(
            onDismissRequest = { deleteConfirmMessage = null },
            containerColor = palette.secondaryBackground,
            title = {
                Text(
                    text = if (isChinese) "删除消息？" else "Delete Message?",
                    color = palette.labelPrimary,
                )
            },
            text = {
                Text(
                    text = if (isChinese) "删除后将显示为已删除占位提示。" else "This message will be replaced with a deleted placeholder.",
                    color = palette.labelSecondary,
                )
            },
            confirmButton = {
                TextButton(
                    onClick = {
                        val idToDelete = pendingDelete.id
                        deleteConfirmMessage = null
                        if (editingMessage?.id == idToDelete) {
                            cancelEditing(false)
                        }
                        if (replyingToMessage?.id == idToDelete) {
                            replyingToMessage = null
                        }
                        onDeleteMessage(idToDelete)
                    },
                ) {
                    Text(
                        text = if (isChinese) "删除" else "Delete",
                        color = palette.dangerRed,
                        fontWeight = FontWeight.SemiBold,
                    )
                }
            },
            dismissButton = {
                TextButton(onClick = { deleteConfirmMessage = null }) {
                    Text(
                        text = if (isChinese) "取消" else "Cancel",
                        color = palette.labelSecondary,
                    )
                }
            },
        )
    }
}

private data class ChatScrollObservation(
    val distancePx: Int,
    val canScrollForward: Boolean,
    val isScrolling: Boolean,
    val hasMessages: Boolean,
    val isJumping: Boolean,
    val imeBottomPx: Int,
    val composerHeightPx: Int,
)

@Composable
private fun TimeSeparatorHeader(
    label: String,
    topPadding: Dp = 4.dp,
    bottomPadding: Dp = 6.dp,
) {
    val palette = rememberNeoMumblePalette()
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .padding(top = topPadding, bottom = bottomPadding),
        contentAlignment = Alignment.Center,
    ) {
        Text(
            text = label,
            fontSize = 11.sp,
            fontWeight = FontWeight.Medium,
            color = palette.labelSecondary,
            style = MaterialTheme.typography.labelSmall.copy(
                fontFeatureSettings = "tnum",
            ),
            textAlign = TextAlign.Center,
        )
    }
}

/**
 * Rich typing indicator bubble showing overlapping circular mini-avatars (`18.dp`, `-4.dp` overlap,
 * `1.5.dp` ring, max `3`), 3-dot wave (`0.45f` static under `reducedMotion`), and localized
 * who-is-typing caption alongside the capsule.
 */
@Composable
fun IMessageTypingIndicatorBubble(
    typingEntries: List<TypingIndicatorEntry>,
    reducedMotion: Boolean,
    ringColor: Color = rememberNeoMumblePalette().chatBubbleIncomingGlass,
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    isChinese: Boolean = ReadReceiptPolicy.isChineseLocale(),
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val bubbleShape = remember {
        IMessageBubbleShape(
            position = IMessageBubblePosition.SINGLE,
            isOutgoing = false,
            showsTail = true,
        )
    }
    val wavePhase = rememberTypingWavePhase(reducedMotion = reducedMotion)
    val avatarSlice = remember(typingEntries) {
        TypingIndicatorPolicy.sliceAvatarStack(
            entries = typingEntries,
            maxVisible = NeoMumbleTokens.IMessageTypingMaxVisibleAvatars,
        )
    }
    val caption = remember(typingEntries, isChinese) {
        TypingIndicatorPolicy.formatTypingSummaryForEntries(typingEntries, isChinese = isChinese)
    }
    val accessibilityLabel = caption.ifEmpty { if (isChinese) "正在输入…" else "Typing…" }

    Row(
        modifier = modifier
            .fillMaxWidth()
            .semantics { contentDescription = accessibilityLabel },
        horizontalArrangement = Arrangement.spacedBy(8.dp),
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .neoGlassShadow(palette, bubbleShape, elevation = 2.dp)
                .clip(bubbleShape)
                .background(palette.chatBubbleIncomingGlass)
                .border(
                    width = 1.dp,
                    color = palette.chatBubbleIncomingBorder,
                    shape = bubbleShape,
                )
                .padding(
                    start = NeoMumbleTokens.IMessageTailWidth + 10.dp,
                    end = 12.dp,
                    top = 8.dp,
                    bottom = 8.dp,
                ),
            contentAlignment = Alignment.Center,
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(6.dp),
            ) {
                if (avatarSlice.visible.isNotEmpty()) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(NeoMumbleTokens.IMessageTypingMiniAvatarOverlap),
                    ) {
                        avatarSlice.visible.forEachIndexed { index, entry ->
                            ReaderInitialAvatar(
                                identity = entry.identity,
                                displayName = entry.displayName,
                                size = NeoMumbleTokens.IMessageTypingMiniAvatarSize,
                                ringColor = ringColor,
                                ringWidth = NeoMumbleTokens.IMessageTypingMiniAvatarRingWidth,
                                hasAvatar = entry.hasAvatar,
                                avatarEtag = entry.avatarEtag,
                                loadAvatar = loadAvatar,
                                modifier = Modifier.zIndex((avatarSlice.visible.size - index).toFloat()),
                            )
                        }
                    }
                }
                TypingIndicatorDotsRow(
                    wavePhase = wavePhase,
                    reducedMotion = reducedMotion,
                )
            }
        }

        if (caption.isNotEmpty()) {
            Text(
                text = caption,
                fontSize = 11.sp,
                fontWeight = FontWeight.Medium,
                color = palette.labelSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

@Composable
private fun IMessageTypingIndicatorBubble(
    typingUsers: List<String>,
    reducedMotion: Boolean,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val bubbleShape = remember {
        IMessageBubbleShape(
            position = IMessageBubblePosition.SINGLE,
            isOutgoing = false,
            showsTail = true,
        )
    }
    val wavePhase = rememberTypingWavePhase(reducedMotion = reducedMotion)

    val description = when (typingUsers.size) {
        0 -> "Typing"
        1 -> "${typingUsers.first()} is typing"
        else -> "${typingUsers.joinToString(", ")} are typing"
    }

    Row(
        modifier = modifier
            .fillMaxWidth()
            .semantics { contentDescription = description },
        horizontalArrangement = Arrangement.Start,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Box(
            modifier = Modifier
                .neoGlassShadow(palette, bubbleShape, elevation = 2.dp)
                .clip(bubbleShape)
                .background(palette.chatBubbleIncomingGlass)
                .border(
                    width = 1.dp,
                    color = palette.chatBubbleIncomingBorder,
                    shape = bubbleShape,
                )
                .padding(
                    start = NeoMumbleTokens.IMessageTailWidth + 12.dp,
                    end = 12.dp,
                    top = 10.dp,
                    bottom = 10.dp,
                ),
            contentAlignment = Alignment.Center,
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(NeoMumbleTokens.IMessageTypingDotSpacing),
            ) {
                TypingIndicatorDotsRow(
                    wavePhase = wavePhase,
                    reducedMotion = reducedMotion,
                )
                if (reducedMotion) {
                    Text(
                        text = "Typing…",
                        fontSize = 11.sp,
                        color = palette.labelSecondary,
                        modifier = Modifier.padding(start = 4.dp),
                    )
                }
            }
        }
    }
}

@Composable
private fun rememberTypingWavePhase(reducedMotion: Boolean): Float = if (reducedMotion) {
    0f
} else {
    val transition = rememberInfiniteTransition(label = "imessageTypingWave")
    transition.animateFloat(
        initialValue = 0f,
        targetValue = 1f,
        animationSpec = infiniteRepeatable(
            animation = tween(durationMillis = 960, easing = LinearEasing),
            repeatMode = RepeatMode.Restart,
        ),
        label = "typingPhase",
    ).value
}

@Composable
private fun TypingIndicatorDotsRow(
    wavePhase: Float,
    reducedMotion: Boolean,
) {
    val palette = rememberNeoMumblePalette()
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(NeoMumbleTokens.IMessageTypingDotSpacing),
    ) {
        repeat(3) { dotIndex ->
            val dotOffsetY: Dp
            val dotAlpha: Float
            if (reducedMotion) {
                dotOffsetY = 0.dp
                dotAlpha = 0.45f
            } else {
                val staggered = (wavePhase - dotIndex * (0.16f / 0.96f) + 1f) % 1f
                val pulse = (sin(staggered * 2.0 * PI) * 0.5 + 0.5).toFloat()
                dotOffsetY = NeoMumbleTokens.IMessageTypingDotWaveOffset * pulse
                dotAlpha = 0.36f + (0.90f - 0.36f) * pulse
            }
            Box(
                modifier = Modifier
                    .offset(y = dotOffsetY)
                    .size(NeoMumbleTokens.IMessageTypingDotDiameter)
                    .clip(CircleShape)
                    .background(palette.labelSecondary.copy(alpha = dotAlpha)),
            )
        }
    }
}

@Composable
private fun FloatingScrollToBottomButton(
    unreadCount: Int,
    reducedMotion: Boolean = false,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val interactionSource = remember { MutableInteractionSource() }
    val isPressed by interactionSource.collectIsPressedAsState()
    val pressScale by animateFloatAsState(
        targetValue = MumboMotionTokens.pressScale(isPressed = isPressed, reducedMotion = reducedMotion),
        animationSpec = MumboMotionTokens.floatSpec(
            kind = MumboMotionTokenKind.INTERACTIVE_PRESS,
            reducedMotion = reducedMotion,
        ),
        label = "scrollToBottomPressScale",
    )
    val pressAlpha by animateFloatAsState(
        targetValue = MumboMotionTokens.pressAlpha(isPressed = isPressed, reducedMotion = reducedMotion),
        animationSpec = MumboMotionTokens.floatSpec(
            kind = MumboMotionTokenKind.INTERACTIVE_PRESS,
            reducedMotion = reducedMotion,
        ),
        label = "scrollToBottomPressAlpha",
    )
    var lastPositiveUnread by remember { mutableIntStateOf(unreadCount.coerceAtLeast(1)) }
    if (unreadCount > 0) {
        lastPositiveUnread = unreadCount
    }

    Box(contentAlignment = Alignment.TopEnd) {
        MochiStaticGlassCapsule(
            fallbackColor = palette.glassElevated,
            border = palette.glassBorderStroke(palette.chatGlassPillBorder),
            shadowElevation = 5.dp,
            interactionSource = interactionSource,
            modifier = Modifier
                .size(NeoMumbleTokens.IMessageScrollToBottomSize)
                .graphicsLayer {
                    scaleX = pressScale
                    scaleY = pressScale
                    alpha = pressAlpha
                }
                .clip(g2CapsuleShape())
                .clickable(
                    interactionSource = interactionSource,
                    indication = null,
                    onClick = onClick,
                )
                .semantics {
                    contentDescription = if (unreadCount > 0) {
                        "Jump to $unreadCount new messages"
                    } else {
                        "Jump to latest messages"
                    }
                },
        ) {
            Box(contentAlignment = Alignment.Center) {
                Icon(
                    imageVector = Icons.Default.ArrowDownward,
                    contentDescription = null,
                    tint = palette.labelPrimary,
                    modifier = Modifier.size(14.dp),
                )
            }
        }

        AnimatedVisibility(
            visible = unreadCount > 0,
            enter = MumboMotionTokens.badgePopEnter(reducedMotion),
            exit = MumboMotionTokens.badgePopExit(reducedMotion),
        ) {
            val displayedUnread = if (unreadCount > 0) unreadCount else lastPositiveUnread
            val badgeText = ReadReceiptPolicy.formatUnreadBadge(displayedUnread) ?: ""
            Surface(
                shape = CircleShape,
                color = palette.unreadBadgeBackground,
                modifier = Modifier
                    .offset(x = 5.dp, y = (-5).dp)
                    .defaultMinSize(
                        minWidth = NeoMumbleTokens.UnreadBadgeMinSize,
                        minHeight = NeoMumbleTokens.UnreadBadgeMinSize,
                    ),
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
                        targetState = badgeText,
                        transitionSpec = {
                            MumboMotionTokens.numericCountContentTransform(
                                reducedMotion = reducedMotion,
                                increasing = true,
                            )
                        },
                        label = "scrollToBottomUnreadCount",
                    ) { textValue ->
                        Text(
                            text = textValue,
                            color = palette.unreadBadgeContent,
                            fontSize = 10.sp,
                            fontWeight = FontWeight.Bold,
                            style = MaterialTheme.typography.labelSmall.copy(
                                fontFeatureSettings = "tnum",
                            ),
                        )
                    }
                }
            }
        }
    }
}

/** Pending thumbnails above the text row, inside the composer capsule, with their divider. */
@Composable
private fun ComposerPendingStrip(
    attachments: List<PendingAttachment>,
    reducedMotion: Boolean,
    onRemove: (String) -> Unit,
    onRetry: (String) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    // Keep the last tiles composed while the strip animates out.
    var shownAttachments by remember { mutableStateOf(attachments) }
    if (attachments.isNotEmpty()) {
        shownAttachments = attachments
    }
    AnimatedVisibility(
        visible = attachments.isNotEmpty(),
        enter = MumboMotionTokens.bannerSlideEnter(
            fromTop = true,
            reducedMotion = reducedMotion,
        ),
        exit = MumboMotionTokens.bannerSlideExit(
            fromTop = true,
            reducedMotion = reducedMotion,
        ),
    ) {
        Column {
            LazyRow(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(start = 10.dp, end = 10.dp, top = 6.dp, bottom = 8.dp),
                // Leaves room for the remove buttons that overhang each tile corner.
                contentPadding = PaddingValues(top = 6.dp, end = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(10.dp),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                items(
                    items = shownAttachments,
                    key = { it.localId },
                    contentType = { ChatTimelineContentType.PENDING_ATTACHMENT },
                ) { pending ->
                    PendingAttachmentThumbnail(
                        item = pending,
                        reducedMotion = reducedMotion,
                        onRemove = { onRemove(pending.localId) },
                        onRetry = { onRetry(pending.localId) },
                    )
                }
            }
            HorizontalDivider(
                color = palette.glassBorder,
                modifier = Modifier.padding(horizontal = 12.dp),
            )
        }
    }
}

@Composable
private fun PendingAttachmentThumbnail(
    item: PendingAttachment,
    reducedMotion: Boolean = false,
    onRemove: () -> Unit,
    onRetry: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val tileProgress = remember(item.localId) { Animatable(0f) }
    LaunchedEffect(item.localId, reducedMotion) {
        tileProgress.animateTo(
            targetValue = 1f,
            animationSpec = MumboMotionTokens.floatSpec(
                kind = MumboMotionTokenKind.BADGE_POP,
                reducedMotion = reducedMotion,
            ),
        )
    }
    val entryStartScale = MumboMotionTokens.attachmentTileEntryScale(reducedMotion)
    val tileScale = entryStartScale + (1f - entryStartScale) * tileProgress.value.coerceIn(0f, 1f)
    val tileAlpha = tileProgress.value.coerceIn(0f, 1f)
    val shape = RoundedCornerShape(NeoMumbleTokens.ChatPendingTileCornerRadius)
    val borderColor = if (item.status == PendingAttachmentStatus.Failed) {
        palette.dangerRed
    } else {
        palette.chatGlassPillBorder
    }
    val previewBitmap by produceState<ImageBitmap?>(initialValue = null, item.localId, item.previewBytes) {
        val bytes = item.previewBytes
        value = if (bytes != null && bytes.isNotEmpty()) {
            withContext(Dispatchers.Default) {
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
            }
        } else {
            null
        }
    }
    val fitted = computeAspectFittedSize(
        sourceWidth = previewBitmap?.width?.toFloat() ?: 0f,
        sourceHeight = previewBitmap?.height?.toFloat() ?: 0f,
        maxWidth = NeoMumbleTokens.ChatPendingTileMaxWidth,
        maxHeight = NeoMumbleTokens.ChatPendingTileMaxHeight,
        fallbackWidth = 56.dp,
        fallbackHeight = 56.dp,
    )

    val tileWidth = fitted.width.coerceIn(
        NeoMumbleTokens.MinTouchTarget,
        NeoMumbleTokens.ChatPendingTileMaxWidth,
    )
    val tileHeight = fitted.height.coerceIn(
        NeoMumbleTokens.MinTouchTarget,
        NeoMumbleTokens.ChatPendingTileMaxHeight,
    )

    Box(
        modifier = Modifier
            .graphicsLayer {
                scaleX = tileScale
                scaleY = tileScale
                alpha = tileAlpha
            }
            .widthIn(min = NeoMumbleTokens.MinTouchTarget, max = NeoMumbleTokens.ChatPendingTileMaxWidth)
            .heightIn(min = NeoMumbleTokens.MinTouchTarget, max = NeoMumbleTokens.ChatPendingTileMaxHeight),
    ) {
        Box(
            modifier = Modifier
                .size(width = tileWidth, height = tileHeight)
                .align(Alignment.Center)
                .clip(shape)
                .background(palette.clearGlassSurface)
                .border(
                    width = if (item.status == PendingAttachmentStatus.Failed) 1.5.dp else 1.dp,
                    color = borderColor,
                    shape = shape,
                ),
            contentAlignment = Alignment.Center,
        ) {
            previewBitmap?.let { bitmap ->
                Image(
                    bitmap = bitmap,
                    contentDescription = item.displayName,
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize(),
                )
            }
            if (item.isLivePhoto) {
                LivePhotoBadgePill(
                    isPlaying = false,
                    compact = true,
                    modifier = Modifier
                        .align(Alignment.TopStart)
                        .padding(4.dp),
                )
            }
            when (item.status) {
                PendingAttachmentStatus.Compressing,
                PendingAttachmentStatus.Uploading,
                -> {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .background(Color.Black.copy(alpha = 0.45f)),
                        contentAlignment = Alignment.Center,
                    ) {
                        CircularProgressIndicator(
                            color = Color.White,
                            strokeWidth = 2.dp,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }

                PendingAttachmentStatus.Failed -> {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .background(palette.dangerRed.copy(alpha = 0.72f))
                            .clickable(onClick = onRetry)
                            .semantics {
                                contentDescription = "Retry upload for ${item.displayName}"
                            },
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = Icons.Default.Refresh,
                            contentDescription = "Retry upload",
                            tint = Color.White,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }

                PendingAttachmentStatus.Ready -> Unit
            }
        }

        // Remove button in top-right corner
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .align(Alignment.TopEnd)
                .offset(x = 5.dp, y = (-5).dp)
                .size(18.dp)
                .background(Color.Black.copy(alpha = 0.72f), CircleShape)
                .clickable(onClick = onRemove)
                .semantics { contentDescription = "Remove ${item.displayName}" },
        ) {
            Icon(
                imageVector = Icons.Default.Close,
                contentDescription = "Remove attachment",
                tint = Color.White,
                modifier = Modifier.size(12.dp),
            )
        }
    }
}

@Composable
private fun SystemChatPill(message: ChannelChatMessage) {
    val palette = rememberNeoMumblePalette()
    Box(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp),
        contentAlignment = Alignment.Center,
    ) {
        Surface(
            shape = CircleShape,
            color = palette.chatGlassPillBackground,
            border = palette.glassBorderStroke(palette.chatGlassPillBorder),
            modifier = Modifier.neoGlassShadow(palette, CircleShape, elevation = 2.dp),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 14.dp, vertical = 5.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Text(
                    text = message.body,
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                )
                Text(
                    text = message.timestampLabel,
                    fontSize = 10.sp,
                    color = palette.labelTertiary,
                    style = MaterialTheme.typography.labelSmall.copy(
                        fontFeatureSettings = "tnum",
                    ),
                )
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun SenderHeaderPill(
    message: ChannelChatMessage,
    isElevated: Boolean,
    isChinese: Boolean,
    localIdentity: String?,
    isPeerIgnored: Boolean,
    onInspectSender: ((identity: String, displayName: String, anchorInWindow: Rect?) -> Unit)?,
    onOpenDirectMessage: ((identity: String, displayName: String?) -> Unit)?,
    onToggleIgnoreUser: ((identity: String) -> Unit)?,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val density = LocalDensity.current
    val fontScale = density.fontScale.coerceAtLeast(1f)
    val pillMetrics = remember(fontScale) {
        ConcentricPillMetrics.compute(
            contentHeightDp = ConcentricPillMetrics.DEFAULT_HEIGHT_DP * fontScale,
            paddingDp = ConcentricPillMetrics.DEFAULT_PADDING_DP,
        )
    }
    val edgePad = pillMetrics.paddingDp.dp
    val oppositePad = ConcentricPillMetrics.DEFAULT_TRAILING_PADDING_DP.dp
    val avatarSize = pillMetrics.avatarDiameterDp.dp
    val avatarGlyphSize = (pillMetrics.avatarDiameterDp * 0.66f).coerceAtLeast(10f).dp
    val canInspectSender = message.senderId.isNotBlank() && onInspectSender != null
    var senderPillBounds by remember(message.id) { mutableStateOf<Rect?>(null) }
    var showSenderMenu by remember(message.id) { mutableStateOf(false) }
    val canMessageSender = !message.isLocal &&
        !message.isSystem &&
        message.senderId.isNotBlank() &&
        message.senderId.trim() != localIdentity?.trim() &&
        onOpenDirectMessage != null
    val pillBackground = if (isElevated) {
        palette.stickySenderPillBackground
    } else {
        palette.chatGlassPillBackground
    }
    val pillShadowElevation = if (isElevated) 3.dp else 2.dp

    Box(modifier = modifier) {
        Box {
            Surface(
                shape = CircleShape,
                color = pillBackground,
                border = null,
                modifier = Modifier
                    .height(pillMetrics.heightDp.dp)
                    .onGloballyPositioned { coords ->
                        if (coords.isAttached) senderPillBounds = coords.boundsInWindow()
                    }
                    .neoGlassShadow(palette, CircleShape, elevation = pillShadowElevation)
                    .clip(CircleShape)
                    .then(
                        if (canInspectSender || canMessageSender) {
                            Modifier.combinedClickable(
                                onClick = {
                                    if (canInspectSender) {
                                        onInspectSender?.invoke(
                                            message.senderId,
                                            message.senderName,
                                            senderPillBounds,
                                        )
                                    }
                                },
                                onLongClick = {
                                    if (canMessageSender) {
                                        showSenderMenu = true
                                    }
                                },
                            )
                        } else {
                            Modifier
                        },
                    )
                    .semantics {
                        if (canInspectSender) {
                            contentDescription = if (isChinese) {
                                "查看 ${message.senderName} 的资料"
                            } else {
                                "Inspect ${message.senderName} profile"
                            }
                        }
                    },
            ) {
                Row(
                    modifier = Modifier.padding(
                        start = if (message.isLocal) oppositePad else edgePad,
                        end = if (message.isLocal) edgePad else oppositePad,
                        top = edgePad,
                        bottom = edgePad,
                    ),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (!message.isLocal) {
                        Box(
                            modifier = Modifier
                                .size(avatarSize)
                                .clip(CircleShape)
                                .background(palette.systemGray3),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                imageVector = Icons.Default.Person,
                                contentDescription = null,
                                tint = Color.White,
                                modifier = Modifier.size(avatarGlyphSize),
                            )
                        }
                        Text(
                            text = message.senderName,
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                    } else {
                        Text(
                            text = message.senderName,
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.selfAccent,
                            maxLines = 1,
                            overflow = TextOverflow.Ellipsis,
                        )
                        Box(
                            modifier = Modifier
                                .size(avatarSize)
                                .clip(CircleShape)
                                .background(palette.selfAccent),
                            contentAlignment = Alignment.Center,
                        ) {
                            Icon(
                                imageVector = Icons.Default.Person,
                                contentDescription = null,
                                tint = if (palette.isDark) Color(0xFF001F2E) else Color.White,
                                modifier = Modifier.size(avatarGlyphSize),
                            )
                        }
                    }
                }
            }

            if (canMessageSender) {
                DropdownMenu(
                    expanded = showSenderMenu,
                    onDismissRequest = { showSenderMenu = false },
                    containerColor = palette.secondaryBackground,
                ) {
                    DropdownMenuItem(
                        text = {
                            Text(
                                text = if (isChinese) "私聊" else "Direct Message",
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
                            showSenderMenu = false
                            onOpenDirectMessage?.invoke(message.senderId, message.senderName)
                        },
                    )
                    if (onToggleIgnoreUser != null) {
                        DropdownMenuItem(
                            text = {
                                Text(
                                    text = if (isPeerIgnored) {
                                        if (isChinese) "取消忽略" else "Unignore"
                                    } else {
                                        if (isChinese) "忽略" else "Ignore"
                                    },
                                    color = if (isPeerIgnored) palette.warningOrange else palette.labelPrimary,
                                )
                            },
                            leadingIcon = {
                                Icon(
                                    imageVector = Icons.Default.Block,
                                    contentDescription = null,
                                    tint = if (isPeerIgnored) palette.warningOrange else palette.labelSecondary,
                                )
                            },
                            onClick = {
                                showSenderMenu = false
                                onToggleIgnoreUser.invoke(message.senderId)
                            },
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalFoundationApi::class)
@Composable
private fun ChatBubbleGroupItem(
    message: ChannelChatMessage,
    position: IMessageBubblePosition,
    showSenderHeader: Boolean,
    showDeliverySubtitle: Boolean,
    isDirectChat: Boolean = false,
    readByCount: Int = 0,
    isReadByPeer: Boolean = false,
    watermarkReaders: List<MessageReader> = emptyList(),
    outgoingReaders: List<MessageReader> = emptyList(),
    directPeerReadAt: String? = null,
    directPeerIdentity: String? = null,
    directPeerDisplayName: String? = null,
    directPeerHasAvatar: Boolean? = null,
    directPeerAvatarEtag: String? = null,
    onInspectReaders: (() -> Unit)? = null,
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    localIdentity: String? = null,
    isPeerIgnored: Boolean = false,
    isHighlighted: Boolean = false,
    replyTargetMessage: ChannelChatMessage? = null,
    canReact: Boolean = false,
    onToggleReaction: ((emoji: String) -> Unit)? = null,
    onOpenMoreEmoji: (() -> Unit)? = null,
    canReply: Boolean = false,
    onReply: (() -> Unit)? = null,
    onJumpToReply: ((String) -> Unit)? = null,
    canEdit: Boolean = false,
    onEdit: (() -> Unit)? = null,
    canDelete: Boolean = false,
    onDelete: (() -> Unit)? = null,
    mentionDisplayNameLookup: (String) -> String? = { null },
    onTapMentionUser: ((identity: String, displayName: String) -> Unit)? = null,
    onInspectSender: ((identity: String, displayName: String, anchorInWindow: Rect?) -> Unit)? = null,
    onOpenDirectMessage: ((identity: String, displayName: String?) -> Unit)? = null,
    onToggleIgnoreUser: ((identity: String) -> Unit)? = null,
    swipeOffsetPxProvider: () -> Float,
    isTimestampRevealed: Boolean,
    animateEntrance: Boolean,
    reducedMotion: Boolean,
    attachmentMetadataById: Map<String, AttachmentResponse>,
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    onToggleTimestampReveal: () -> Unit,
    onPhotoStackDragActiveChange: (Boolean) -> Unit,
    onPhotoStackInteractionLockChange: (Boolean) -> Unit = {},
    onPhotoStackBoundsChanged: (Rect?) -> Unit = {},
    onBubbleBoundsChanged: (Rect?) -> Unit = {},
    onPrefetchOriginal: (suspend (attachmentId: String) -> ByteArray?)? = null,
    originalStatesById: Map<String, OriginalDownloadState> = emptyMap(),
    onEnqueueOriginal: ((String) -> Unit)? = null,
    onRetryOriginal: ((String) -> Unit)? = null,
    loadLiveVideoFile: (suspend (attachmentId: String) -> File?)? = null,
    isInVoiceCall: Boolean = false,
    isDeafened: Boolean = false,
    attachmentRetentionSeconds: Long? = null,
    onAttachmentExpired: ((String) -> Unit)? = null,
    boundsRegistry: GalleryThumbnailBoundsRegistry? = null,
    onOpenGallery: (attachmentIds: List<String>, initialIndex: Int, originBounds: Rect?) -> Unit,
    modifier: Modifier = Modifier,
    tone: ChatBubbleTone = when {
        message.deliveryState == MessageDeliveryState.FAILED -> ChatBubbleTone.FAILED
        message.isLocal -> ChatBubbleTone.OUTGOING
        else -> ChatBubbleTone.INCOMING
    },
) {
    val palette = rememberNeoMumblePalette()
    val context = LocalContext.current
    val density = LocalDensity.current
    val defaultTextToolbar = LocalTextToolbar.current
    val locale = remember { Locale.getDefault() }
    val isChinese = ReadReceiptPolicy.isChineseLocale(locale)
    var showUnifiedMessageMenu by remember(message.id) { mutableStateOf(false) }
    var unifiedMenuOffset by remember(message.id) { mutableStateOf(DpOffset.Zero) }
    var bubbleRootOrigin by remember(message.id) { mutableStateOf<Offset?>(null) }
    var moreButtonRootOrigin by remember(message.id) { mutableStateOf<Offset?>(null) }
    val selectionToolbarBridge = remember(message.id, message.body, defaultTextToolbar) {
        BubbleSelectionToolbarBridge(
            delegate = defaultTextToolbar,
            initialSuppressed = showUnifiedMessageMenu,
        )
    }
    DisposableEffect(selectionToolbarBridge) {
        onDispose {
            selectionToolbarBridge.clear()
        }
    }
    val currentMessageBody by rememberUpdatedState(message.body)
    val currentMessageDeletedAt by rememberUpdatedState(message.deletedAt)
    val currentCanEdit by rememberUpdatedState(canEdit)
    val currentOnEdit by rememberUpdatedState(onEdit)
    val currentOnInspectReaders by rememberUpdatedState(onInspectReaders)
    val currentCanReact by rememberUpdatedState(canReact)
    val currentOnToggleReaction by rememberUpdatedState(onToggleReaction)
    val currentOnOpenMoreEmoji by rememberUpdatedState(onOpenMoreEmoji)
    val currentCanReply by rememberUpdatedState(canReply)
    val currentOnReply by rememberUpdatedState(onReply)
    val currentCanDelete by rememberUpdatedState(canDelete)
    val currentOnDelete by rememberUpdatedState(onDelete)
    val isEdited = !message.editedAt.isNullOrBlank()
    val isDeletedMessage = !message.deletedAt.isNullOrBlank()
    var bodyTextLayout by remember(message.id) { mutableStateOf<TextLayoutResult?>(null) }
    val currentOnBubbleBoundsChanged by rememberUpdatedState(onBubbleBoundsChanged)
    DisposableEffect(message.id) {
        onDispose {
            currentOnBubbleBoundsChanged(null)
        }
    }
    val isMentionHighlight = !isDirectChat &&
        !message.isLocal &&
        !message.isSystem &&
        tone == ChatBubbleTone.INCOMING &&
        MentionsAndDmPolicy.isMessageMentioningUser(
            message = message,
            localIdentity = localIdentity,
            isDirectMessage = isDirectChat,
        )
    val canInspectReaders = !message.isSystem &&
        message.deliveryState == MessageDeliveryState.SENT &&
        onInspectReaders != null
    val emojiKind = remember(
        message.body,
        message.isSystem,
        message.deletedAt,
        message.attachmentIds,
        message.deliveryState,
    ) {
        if (message.isSystem) {
            EmojiOnlyMessageKind.STANDARD
        } else {
            EmojiOnlyMessageClassifier.classify(
                body = message.body,
                isDeleted = !message.deletedAt.isNullOrBlank(),
                hasAttachments = message.attachmentIds.isNotEmpty(),
                isFailed = message.deliveryState == MessageDeliveryState.FAILED,
            )
        }
    }
    val isEmojiOnly = emojiKind != EmojiOnlyMessageKind.STANDARD
    val alignment = if (message.isLocal) Alignment.End else Alignment.Start
    val showsTail = IMessageChatPresentation.effectiveShowsTail(position)
    val bubbleShape = remember(position, message.isLocal, showsTail) {
        IMessageBubbleShape(
            position = position,
            isOutgoing = message.isLocal,
            showsTail = showsTail,
        )
    }

    // Spring entrance animation for newly arriving messages (opacity fade only when `reducedMotion`).
    val entranceProgress = remember(message.id) { Animatable(if (animateEntrance) 0f else 1f) }
    LaunchedEffect(message.id, animateEntrance, reducedMotion) {
        if (!animateEntrance) return@LaunchedEffect
        if (reducedMotion) {
            entranceProgress.animateTo(1f, animationSpec = tween(durationMillis = 150))
        } else {
            val damping = if (message.isLocal) 0.78f else 0.80f
            entranceProgress.animateTo(
                targetValue = 1f,
                animationSpec = spring(dampingRatio = damping, stiffness = Spring.StiffnessMediumLow),
            )
        }
    }
    val p = entranceProgress.value.coerceIn(0f, 1f)
    val enterTxPx = if (reducedMotion) 0f else with(density) { (if (message.isLocal) 14.dp else (-10).dp).toPx() } * (1f - p)
    val enterTyPx = if (reducedMotion) 0f else with(density) { (if (message.isLocal) 18.dp else 8.dp).toPx() } * (1f - p)
    val enterScale = if (reducedMotion) 1f else {
        val start = if (message.isLocal) 0.92f else 0.94f
        start + (1f - start) * p
    }

    val isOutgoingRegular = tone == ChatBubbleTone.OUTGOING
    val textColor = if (isOutgoingRegular) Color.White else palette.labelPrimary
    val linkColor = if (isOutgoingRegular) Color.White else palette.accentBlue
    val openLink = rememberLinkOpener(isChinese)
    val formattedBody = remember(
        message.body,
        message.mentionIdentities,
        message.mentionAll,
        isDirectChat,
        isOutgoingRegular,
        palette.isDark,
        linkColor,
        localIdentity,
        mentionDisplayNameLookup,
        openLink,
    ) {
        formatChatBodyWithLinksAndMentions(
            body = message.body,
            mentionIdentities = message.mentionIdentities,
            mentionAll = if (isDirectChat) false else message.mentionAll,
            isOutgoingRegular = isOutgoingRegular,
            isDark = palette.isDark,
            linkColor = linkColor,
            localIdentity = localIdentity,
            displayNameLookup = mentionDisplayNameLookup,
            onOpenLink = openLink,
        )
    }

    val baseBubbleModifier = when (tone) {
        ChatBubbleTone.OUTGOING -> Modifier
            .shadow(
                elevation = 3.dp,
                shape = bubbleShape,
                ambientColor = palette.outgoingBubbleShadow,
                spotColor = palette.outgoingBubbleShadow,
            )
            .clip(bubbleShape)
            .background(
                brush = Brush.verticalGradient(
                    colors = listOf(
                        palette.chatBubbleOutgoingStart,
                        palette.chatBubbleOutgoingEnd,
                    ),
                ),
            )
            .border(
                width = 0.75.dp,
                brush = Brush.verticalGradient(
                    colors = listOf(
                        Color.White.copy(alpha = 0.32f),
                        Color.White.copy(alpha = 0.08f),
                    ),
                ),
                shape = bubbleShape,
            )

        ChatBubbleTone.INCOMING -> Modifier
            .neoGlassShadow(palette, bubbleShape, elevation = 2.dp)
            .clip(bubbleShape)
            .background(
                if (isMentionHighlight) {
                    MentionTokens.bubbleWashColor(palette.isDark)
                } else {
                    palette.chatBubbleIncomingGlass
                },
            )
            .border(
                width = 1.dp,
                color = if (isMentionHighlight) {
                    MentionTokens.bubbleBorderColor(palette.isDark)
                } else {
                    palette.chatBubbleIncomingBorder
                },
                shape = bubbleShape,
            )

        ChatBubbleTone.FRIEND -> Modifier
            .neoGlassShadow(palette, bubbleShape, elevation = 2.dp)
            .clip(bubbleShape)
            .background(palette.chatBubbleFriendTint)
            .border(
                width = 1.dp,
                color = palette.chatBubbleFriendBorder,
                shape = bubbleShape,
            )

        ChatBubbleTone.PRIVATE_MESSAGE -> Modifier
            .neoGlassShadow(palette, bubbleShape, elevation = 2.dp)
            .clip(bubbleShape)
            .background(palette.chatBubblePmTint)
            .border(
                width = 1.dp,
                color = palette.chatBubblePmBorder,
                shape = bubbleShape,
            )

        ChatBubbleTone.FAILED -> Modifier
            .neoGlassShadow(palette, bubbleShape, elevation = 2.dp)
            .clip(bubbleShape)
            .background(palette.chatBubbleFailedTint)
            .border(
                width = 1.dp,
                color = palette.chatBubbleFailedBorder,
                shape = bubbleShape,
            )
    }
    val highlightAlpha by animateFloatAsState(
        targetValue = if (isHighlighted) 0.72f else 0f,
        animationSpec = MumboMotionTokens.floatSpec(
            kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
            reducedMotion = reducedMotion,
        ),
        label = "messageHighlightBorderAlpha",
    )
    val bubbleModifier = if (highlightAlpha > 0.01f) {
        baseBubbleModifier.border(
            width = 2.dp,
            color = palette.accentBlue.copy(alpha = highlightAlpha),
            shape = bubbleShape,
        )
    } else {
        baseBubbleModifier
    }

    val revealRampPx = with(density) { 40.dp.toPx() }.coerceAtLeast(1f)

    Box(modifier = modifier.fillMaxWidth()) {
        // Revealed monospaced timestamp pinned to trailing edge on left-swipe.
        // Offset is read strictly inside `graphicsLayer` so message rows never recompose per frame.
        Text(
            text = message.timestampLabel,
            fontSize = 10.sp,
            color = palette.labelTertiary,
            style = MaterialTheme.typography.labelSmall.copy(
                fontFeatureSettings = "tnum",
            ),
            modifier = Modifier
                .align(Alignment.CenterEnd)
                .padding(end = 2.dp)
                .graphicsLayer {
                    alpha = if (isTimestampRevealed) {
                        1f
                    } else {
                        (abs(swipeOffsetPxProvider()) / revealRampPx).coerceIn(0f, 1f)
                    }
                },
        )

        Column(
            modifier = Modifier
                .fillMaxWidth()
                .graphicsLayer {
                    translationX = swipeOffsetPxProvider() + enterTxPx
                    translationY = enterTyPx
                    scaleX = enterScale
                    scaleY = enterScale
                    alpha = p
                }
                .padding(
                    start = if (message.isLocal) NeoMumbleTokens.ChatOppositeBubbleMinSpacer else 0.dp,
                    end = if (message.isLocal) 0.dp else NeoMumbleTokens.ChatOppositeBubbleMinSpacer,
                ),
            horizontalAlignment = alignment,
        ) {
            if (showSenderHeader) {
                SenderHeaderPill(
                    message = message,
                    isElevated = false,
                    isChinese = isChinese,
                    localIdentity = localIdentity,
                    isPeerIgnored = isPeerIgnored,
                    onInspectSender = onInspectSender,
                    onOpenDirectMessage = onOpenDirectMessage,
                    onToggleIgnoreUser = onToggleIgnoreUser,
                    modifier = Modifier.padding(
                        start = if (message.isLocal) 0.dp else NeoMumbleTokens.IMessageTailWidth,
                        end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth else 0.dp,
                        bottom = 4.dp,
                        top = 2.dp,
                    ),
                )
            }

            if (isDeletedMessage) {
                val tombstoneFill = if (palette.isDark) {
                    Color.White.copy(alpha = 0.055f)
                } else {
                    Color.Black.copy(alpha = 0.04f)
                }
                val tombstoneBorder = if (palette.isDark) {
                    Color.White.copy(alpha = 0.12f)
                } else {
                    Color.Black.copy(alpha = 0.09f)
                }
                Box(
                    modifier = Modifier
                        .padding(
                            start = if (message.isLocal) 0.dp else NeoMumbleTokens.IMessageTailWidth,
                            end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth else 0.dp,
                        )
                        .clip(RoundedCornerShape(NeoMumbleTokens.ChatBubbleCornerRadius))
                        .background(tombstoneFill)
                        .border(
                            width = 0.75.dp,
                            color = tombstoneBorder,
                            shape = RoundedCornerShape(NeoMumbleTokens.ChatBubbleCornerRadius),
                        )
                        .padding(horizontal = 14.dp, vertical = 9.dp)
                        .semantics {
                            contentDescription = MessageActionPolicy.deletedTombstoneLabel(isChinese)
                        },
                ) {
                    Text(
                        text = MessageActionPolicy.deletedTombstoneLabel(isChinese),
                        style = MaterialTheme.typography.bodyMedium,
                        fontStyle = FontStyle.Italic,
                        color = palette.labelSecondary,
                    )
                }
            }

            val replyTargetId = message.replyToId?.trim()?.takeIf { it.isNotEmpty() }
            if (!isDeletedMessage && replyTargetId != null) {
                QuotedReplyHeaderCard(
                    target = replyTargetMessage,
                    isChinese = isChinese,
                    onClick = { onJumpToReply?.invoke(replyTargetId) },
                    modifier = Modifier.padding(
                        start = if (message.isLocal) 0.dp else NeoMumbleTokens.IMessageTailWidth,
                        end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth else 0.dp,
                        bottom = 4.dp,
                    ),
                )
            }

            if (!isDeletedMessage && message.attachmentIds.isNotEmpty()) {
                val singleImageShowsTail = IMessageChatPresentation.effectiveShowsSingleImageTail(
                    messageBodyIsBlank = message.body.isBlank(),
                    showsTail = showsTail,
                )
                val photoMessageActions = remember(
                    message.id,
                    message.body,
                    message.deletedAt,
                    isChinese,
                    canReact,
                    canReply,
                    canEdit,
                    canInspectReaders,
                    canDelete,
                    onToggleReaction,
                    onOpenMoreEmoji,
                    onReply,
                    onEdit,
                    onInspectReaders,
                    onDelete,
                ) {
                    val copyAction = MessageCopyActionPolicy.resolve(
                        body = message.body,
                        deletedAt = message.deletedAt,
                        selectedText = null,
                        isChinese = isChinese,
                    )
                    PhotoMessageActions(
                        messageBody = message.body,
                        deletedAt = message.deletedAt,
                        isChinese = isChinese,
                        onCopyText = if (copyAction.kind != MessageCopyActionKind.NONE) {
                            { copyMessageBodyToClipboard(context, copyAction.text) }
                        } else {
                            null
                        },
                        onToggleReaction = if (canReact) onToggleReaction else null,
                        onOpenMoreEmoji = if (canReact) onOpenMoreEmoji else null,
                        onReply = if (canReply) onReply else null,
                        onEdit = if (canEdit) onEdit else null,
                        onInspectReaders = if (canInspectReaders) onInspectReaders else null,
                        onDelete = if (canDelete) onDelete else null,
                    )
                }
                IMessagePhotoStack(
                    attachmentIds = message.attachmentIds,
                    metadataById = attachmentMetadataById,
                    loadAttachmentBytes = loadAttachmentBytes,
                    reducedMotion = reducedMotion,
                    isOutgoing = message.isLocal,
                    bubblePosition = position,
                    showsTail = singleImageShowsTail,
                    boundsRegistry = boundsRegistry,
                    messageActions = photoMessageActions,
                    onOpenGallery = onOpenGallery,
                    onDragActiveChange = onPhotoStackDragActiveChange,
                    onInteractionLockChange = onPhotoStackInteractionLockChange,
                    onStackBoundsChanged = onPhotoStackBoundsChanged,
                    onPrefetchOriginal = onPrefetchOriginal,
                    originalStatesById = originalStatesById,
                    onEnqueueOriginal = onEnqueueOriginal,
                    onRetryOriginal = onRetryOriginal,
                    loadLiveVideoFile = loadLiveVideoFile,
                    isInVoiceCall = isInVoiceCall,
                    isDeafened = isDeafened,
                    attachmentRetentionSeconds = attachmentRetentionSeconds,
                    onAttachmentExpired = onAttachmentExpired,
                    modifier = Modifier
                        .padding(
                            start = if (message.isLocal) 0.dp else NeoMumbleTokens.IMessageTailWidth,
                            end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth else 0.dp,
                        )
                        .then(
                            if (highlightAlpha > 0.01f && message.body.isBlank()) {
                                Modifier.border(
                                    width = 2.dp,
                                    color = palette.accentBlue.copy(alpha = highlightAlpha),
                                    shape = RoundedCornerShape(NeoMumbleTokens.ChatImageCornerRadius),
                                )
                            } else {
                                Modifier
                            },
                        ),
                )
            }

            if (!isDeletedMessage && message.body.isNotBlank()) {
                val isDeleted = !message.deletedAt.isNullOrBlank()
                val baseCopyAction = remember(message.body, message.deletedAt, isChinese) {
                    MessageCopyActionPolicy.resolve(
                        body = message.body,
                        deletedAt = message.deletedAt,
                        selectedText = null,
                        isChinese = isChinese,
                    )
                }
                val hasCopyAction = baseCopyAction.kind != MessageCopyActionKind.NONE
                val hasReactAction = canReact && onToggleReaction != null
                val hasMoreEmojiAction = hasReactAction && onOpenMoreEmoji != null
                val hasReplyAction = canReply && onReply != null
                val hasEditAction = canEdit && onEdit != null
                val hasInspectReadersAction = canInspectReaders && onInspectReaders != null
                val hasDeleteAction = canDelete && onDelete != null
                val hasUnifiedBubbleAction = hasCopyAction ||
                    hasReactAction ||
                    hasReplyAction ||
                    hasEditAction ||
                    hasInspectReadersAction ||
                    hasDeleteAction
                val canOpenSecondaryMenu = MessageCopyActionPolicy.shouldOpenUnifiedMenuOnSecondaryPress(
                    isSecondaryPressed = true,
                    isDeleted = isDeleted,
                    isSystem = message.isSystem,
                    hasCopyOrOtherAction = hasUnifiedBubbleAction,
                )
                val openUnifiedMessageMenu: (DpOffset) -> Unit = { offset ->
                    unifiedMenuOffset = offset
                    selectionToolbarBridge.setSuppressed(true)
                    showUnifiedMessageMenu = true
                }
                val dismissUnifiedMessageMenu: () -> Unit = {
                    showUnifiedMessageMenu = false
                    selectionToolbarBridge.setSuppressed(false)
                }
                val copyFromLiveSelection: () -> Unit = {
                    // Read live selection and message eligibility BEFORE dismissing/resetting toolbar
                    // state so we never copy a stale selection captured when the menu opened.
                    val liveCopyCallback = selectionToolbarBridge.currentCopyCallback()
                    val liveBody = currentMessageBody
                    val liveDeletedAt = currentMessageDeletedAt
                    val liveBaseAction = MessageCopyActionPolicy.resolve(
                        body = liveBody,
                        deletedAt = liveDeletedAt,
                        selectedText = null,
                        isChinese = isChinese,
                    )
                    dismissUnifiedMessageMenu()
                    if (liveBaseAction.kind != MessageCopyActionKind.NONE) {
                        if (liveCopyCallback != null) {
                            liveCopyCallback()
                        } else {
                            copyMessageBodyToClipboard(context, liveBaseAction.text)
                        }
                    }
                }
                val handleSecondaryPress: (Offset) -> Unit = { pointerPosInBubble ->
                    val liveDeleted = !currentMessageDeletedAt.isNullOrBlank()
                    val liveBaseCopy = MessageCopyActionPolicy.resolve(
                        body = currentMessageBody,
                        deletedAt = currentMessageDeletedAt,
                        selectedText = null,
                        isChinese = isChinese,
                    )
                    val liveHasAction = liveBaseCopy.kind != MessageCopyActionKind.NONE ||
                        (currentCanReact && currentOnToggleReaction != null) ||
                        (currentCanReply && currentOnReply != null) ||
                        (currentCanEdit && currentOnEdit != null) ||
                        (canInspectReaders && currentOnInspectReaders != null) ||
                        (currentCanDelete && currentOnDelete != null)
                    if (MessageCopyActionPolicy.shouldOpenUnifiedMenuOnSecondaryPress(
                            isSecondaryPressed = true,
                            isDeleted = liveDeleted,
                            isSystem = message.isSystem,
                            hasCopyOrOtherAction = liveHasAction,
                        )
                    ) {
                        val bOrigin = bubbleRootOrigin
                        val mOrigin = moreButtonRootOrigin
                        val computedOffset = if (bOrigin != null && mOrigin != null) {
                            val dxPx = (bOrigin.x + pointerPosInBubble.x) - mOrigin.x
                            val dyPx = (bOrigin.y + pointerPosInBubble.y) - mOrigin.y
                            with(density) {
                                DpOffset(
                                    x = dxPx.toDp(),
                                    y = (dyPx - 28.dp.toPx()).toDp(),
                                )
                            }
                        } else {
                            DpOffset.Zero
                        }
                        openUnifiedMessageMenu(computedOffset)
                    }
                }
                val currentHandleSecondaryPress by rememberUpdatedState(handleSecondaryPress)
                LaunchedEffect(hasUnifiedBubbleAction) {
                    if (!hasUnifiedBubbleAction && showUnifiedMessageMenu) {
                        dismissUnifiedMessageMenu()
                    }
                }
                val hasSelection = selectionToolbarBridge.hasActiveSelection
                val copyItemLabel = if (hasSelection) {
                    MessageCopyActionPolicy.copySelectedTextLabel(isChinese)
                } else {
                    baseCopyAction.label
                }
                val bubbleCustomActions = remember(
                    hasCopyAction,
                    copyItemLabel,
                    hasReplyAction,
                    hasEditAction,
                    hasInspectReadersAction,
                    hasDeleteAction,
                    isChinese,
                    selectionToolbarBridge,
                    onToggleTimestampReveal,
                ) {
                    buildList {
                        if (hasCopyAction) {
                            add(
                                CustomAccessibilityAction(copyItemLabel) {
                                    val liveCopyCallback = selectionToolbarBridge.currentCopyCallback()
                                    val liveAction = MessageCopyActionPolicy.resolve(
                                        body = currentMessageBody,
                                        deletedAt = currentMessageDeletedAt,
                                        selectedText = null,
                                        isChinese = isChinese,
                                    )
                                    if (liveAction.kind != MessageCopyActionKind.NONE) {
                                        if (liveCopyCallback != null) {
                                            liveCopyCallback()
                                        } else {
                                            copyMessageBodyToClipboard(context, liveAction.text)
                                        }
                                    }
                                    true
                                },
                            )
                        }
                        if (hasReplyAction) {
                            add(
                                CustomAccessibilityAction(if (isChinese) "回复" else "Reply") {
                                    currentOnReply?.invoke()
                                    true
                                },
                            )
                        }
                        if (hasEditAction) {
                            add(
                                CustomAccessibilityAction(if (isChinese) "编辑" else "Edit") {
                                    currentOnEdit?.invoke()
                                    true
                                },
                            )
                        }
                        if (hasInspectReadersAction) {
                            add(
                                CustomAccessibilityAction(if (isChinese) "查看已读人员" else "Read by…") {
                                    currentOnInspectReaders?.invoke()
                                    true
                                },
                            )
                        }
                        if (hasDeleteAction) {
                            add(
                                CustomAccessibilityAction(if (isChinese) "删除" else "Delete") {
                                    currentOnDelete?.invoke()
                                    true
                                },
                            )
                        }
                        add(
                            CustomAccessibilityAction(if (isChinese) "显示时间" else "Show timestamp") {
                                onToggleTimestampReveal()
                                true
                            },
                        )
                    }
                }
                val renderUnifiedActionsControl: @Composable () -> Unit = {
                    Box {
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier
                                .size(28.dp)
                                .onGloballyPositioned { coords ->
                                    if (coords.isAttached) {
                                        moreButtonRootOrigin = coords.positionInRoot()
                                    }
                                }
                                .clip(CircleShape)
                                .clickable { openUnifiedMessageMenu(DpOffset.Zero) }
                                .semantics {
                                    contentDescription = if (isChinese) "消息操作" else "Message actions"
                                },
                        ) {
                            Icon(
                                imageVector = Icons.Default.MoreHoriz,
                                contentDescription = null,
                                tint = palette.labelTertiary,
                                modifier = Modifier.size(16.dp),
                            )
                        }
                        DropdownMenu(
                            expanded = showUnifiedMessageMenu,
                            onDismissRequest = dismissUnifiedMessageMenu,
                            offset = unifiedMenuOffset,
                            containerColor = palette.secondaryBackground,
                        ) {
                            if (hasReactAction) {
                                Row(
                                    modifier = Modifier
                                        .widthIn(min = 216.dp)
                                        .padding(horizontal = 10.dp, vertical = 6.dp),
                                    horizontalArrangement = Arrangement.spacedBy(4.dp, Alignment.CenterHorizontally),
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    MessageActionPolicy.QUICK_REACTION_EMOJIS.forEach { emoji ->
                                        Box(
                                            contentAlignment = Alignment.Center,
                                            modifier = Modifier
                                                .size(30.dp)
                                                .clip(CircleShape)
                                                .background(
                                                    if (palette.isDark) {
                                                        Color.White.copy(alpha = 0.08f)
                                                    } else {
                                                        Color.Black.copy(alpha = 0.05f)
                                                    },
                                                )
                                                .clickable {
                                                    dismissUnifiedMessageMenu()
                                                    currentOnToggleReaction?.invoke(emoji)
                                                }
                                                .semantics {
                                                    contentDescription = if (isChinese) "回应 $emoji" else "React with $emoji"
                                                },
                                        ) {
                                            Text(text = emoji, fontSize = 16.sp)
                                        }
                                    }
                                }
                            }
                            if (hasMoreEmojiAction) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = if (isChinese) "更多表情…" else "More Emoji…",
                                            color = palette.labelPrimary,
                                        )
                                    },
                                    leadingIcon = {
                                        Icon(
                                            imageVector = Icons.Default.Mood,
                                            contentDescription = null,
                                            tint = palette.labelSecondary,
                                        )
                                    },
                                    onClick = {
                                        dismissUnifiedMessageMenu()
                                        currentOnOpenMoreEmoji?.invoke()
                                    },
                                )
                            }
                            if ((hasReactAction || hasMoreEmojiAction) &&
                                (hasCopyAction || hasReplyAction || hasEditAction || hasInspectReadersAction || hasDeleteAction)
                            ) {
                                HorizontalDivider(color = palette.glassBorder)
                            }
                            if (hasCopyAction) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = copyItemLabel,
                                            color = palette.labelPrimary,
                                        )
                                    },
                                    leadingIcon = {
                                        Icon(
                                            imageVector = Icons.Default.ContentCopy,
                                            contentDescription = null,
                                            tint = palette.labelSecondary,
                                        )
                                    },
                                    onClick = copyFromLiveSelection,
                                )
                            }
                            if (hasReplyAction) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = if (isChinese) "回复" else "Reply",
                                            color = palette.labelPrimary,
                                        )
                                    },
                                    leadingIcon = {
                                        Icon(
                                            imageVector = Icons.AutoMirrored.Filled.Reply,
                                            contentDescription = null,
                                            tint = palette.accentBlue,
                                        )
                                    },
                                    onClick = {
                                        dismissUnifiedMessageMenu()
                                        currentOnReply?.invoke()
                                    },
                                )
                            }
                            if (hasEditAction) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = if (isChinese) "编辑" else "Edit",
                                            color = palette.labelPrimary,
                                        )
                                    },
                                    leadingIcon = {
                                        Icon(
                                            imageVector = Icons.Default.Edit,
                                            contentDescription = null,
                                            tint = palette.warningOrange,
                                        )
                                    },
                                    onClick = {
                                        dismissUnifiedMessageMenu()
                                        currentOnEdit?.invoke()
                                    },
                                )
                            }
                            if (hasDeleteAction) {
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = if (isChinese) "删除" else "Delete",
                                            color = palette.dangerRed,
                                        )
                                    },
                                    leadingIcon = {
                                        Icon(
                                            imageVector = Icons.Default.Delete,
                                            contentDescription = null,
                                            tint = palette.dangerRed,
                                        )
                                    },
                                    onClick = {
                                        dismissUnifiedMessageMenu()
                                        currentOnDelete?.invoke()
                                    },
                                )
                            }
                            if (hasInspectReadersAction) {
                                if (hasCopyAction || hasReplyAction || hasEditAction || hasDeleteAction) {
                                    HorizontalDivider(color = palette.glassBorder)
                                }
                                DropdownMenuItem(
                                    text = {
                                        Text(
                                            text = if (isChinese) "查看已读人员" else "Read by…",
                                            color = palette.labelPrimary,
                                        )
                                    },
                                    leadingIcon = {
                                        Icon(
                                            imageVector = Icons.Default.MarkChatRead,
                                            contentDescription = null,
                                            tint = palette.labelSecondary,
                                        )
                                    },
                                    onClick = {
                                        dismissUnifiedMessageMenu()
                                        currentOnInspectReaders?.invoke()
                                    },
                                )
                            }
                        }
                    }
                }
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                    modifier = Modifier.padding(
                        top = if (message.attachmentIds.isNotEmpty()) 4.dp else 0.dp,
                    ),
                ) {
                    if (hasUnifiedBubbleAction && message.isLocal) {
                        renderUnifiedActionsControl()
                    }
                    if (isEmojiOnly) {
                        val displayEmoji = remember(message.body) {
                            EmojiOnlyMessageClassifier.normalizeForDisplay(message.body)
                        }
                        val emojiFontSize = if (emojiKind == EmojiOnlyMessageKind.SINGLE_LARGE) {
                            EmojiOnlyMessageStyle.SingleLargeFontSize
                        } else {
                            EmojiOnlyMessageStyle.MultiMediumFontSize
                        }
                        val emojiLineHeight = if (emojiKind == EmojiOnlyMessageKind.SINGLE_LARGE) {
                            62.sp
                        } else {
                            46.sp
                        }
                        Box(
                            modifier = Modifier
                                .weight(1f, fill = false)
                                .onGloballyPositioned { coords ->
                                    if (coords.isAttached) {
                                        bubbleRootOrigin = coords.positionInRoot()
                                        currentOnBubbleBoundsChanged(coords.boundsInRoot())
                                    }
                                }
                                .semantics {
                                    customActions = bubbleCustomActions
                                }
                                .secondaryClickBubbleMenu(
                                    key = message.id,
                                    enabled = canOpenSecondaryMenu,
                                    onSecondaryPress = { pos -> currentHandleSecondaryPress(pos) },
                                )
                                .pointerInput(message.id, onToggleTimestampReveal) {
                                    // Preserve tap-to-reveal timestamps and SelectionContainer long-press
                                    // without adding any bubble fill, border, shadow, tail, or shader.
                                    detectTapGestures(
                                        onTap = { onToggleTimestampReveal() },
                                    )
                                }
                                .padding(
                                    start = if (message.isLocal) 0.dp else NeoMumbleTokens.IMessageTailWidth,
                                    end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth else 0.dp,
                                    top = EmojiOnlyMessageStyle.VerticalSpacing,
                                    bottom = EmojiOnlyMessageStyle.VerticalSpacing,
                                ),
                        ) {
                            CompositionLocalProvider(LocalTextToolbar provides selectionToolbarBridge) {
                                SelectionContainer {
                                    Text(
                                        text = displayEmoji,
                                        fontSize = emojiFontSize,
                                        lineHeight = emojiLineHeight,
                                        onTextLayout = { bodyTextLayout = it },
                                        modifier = Modifier.semantics {
                                            contentDescription = message.body
                                        },
                                    )
                                }
                            }
                        }
                    } else {
                        Box(
                            modifier = bubbleModifier
                                .weight(1f, fill = false)
                                .onGloballyPositioned { coords ->
                                    if (coords.isAttached) {
                                        bubbleRootOrigin = coords.positionInRoot()
                                        currentOnBubbleBoundsChanged(coords.boundsInRoot())
                                    }
                                }
                                .semantics {
                                    customActions = bubbleCustomActions
                                }
                                .secondaryClickBubbleMenu(
                                    key = message.id,
                                    enabled = canOpenSecondaryMenu,
                                    onSecondaryPress = { pos -> currentHandleSecondaryPress(pos) },
                                )
                                .pointerInput(
                                    message.id,
                                    formattedBody,
                                    mentionDisplayNameLookup,
                                    onTapMentionUser,
                                ) {
                                    // Only observe tap here so `SelectionContainer` owns long-press text
                                    // selection cleanly, while `RoomChatPane` latches `startedInBubble`.
                                    detectTapGestures(
                                        onTap = { tapOffset ->
                                            val layout = bodyTextLayout
                                            val tapHandler = onTapMentionUser
                                            if (layout != null && tapHandler != null) {
                                                val padStartPx = with(density) {
                                                    (if (message.isLocal) 14.dp else 14.dp + NeoMumbleTokens.IMessageTailWidth).toPx()
                                                }
                                                val padTopPx = with(density) { 9.dp.toPx() }
                                                val accentPx = if (isMentionHighlight) {
                                                    with(density) { (MentionTokens.HighlightAccentBarWidth + 8.dp).toPx() }
                                                } else {
                                                    0f
                                                }
                                                val adjusted = Offset(
                                                    x = (tapOffset.x - padStartPx - accentPx).coerceAtLeast(0f),
                                                    y = (tapOffset.y - padTopPx).coerceAtLeast(0f),
                                                )
                                                val offset = layout.getOffsetForPosition(adjusted)
                                                val hit = formattedBody.getStringAnnotations(
                                                    tag = MENTION_USER_ANNOTATION_TAG,
                                                    start = offset,
                                                    end = offset,
                                                ).firstOrNull()
                                                if (hit != null) {
                                                    val display = mentionDisplayNameLookup(hit.item) ?: hit.item
                                                    tapHandler(hit.item, display)
                                                    return@detectTapGestures
                                                }
                                            }
                                            onToggleTimestampReveal()
                                        },
                                    )
                                },
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                modifier = Modifier
                                    .height(IntrinsicSize.Min)
                                    .padding(
                                        start = if (message.isLocal) 14.dp else 14.dp + NeoMumbleTokens.IMessageTailWidth,
                                        end = if (message.isLocal) 14.dp + NeoMumbleTokens.IMessageTailWidth else 14.dp,
                                        top = 9.dp,
                                        bottom = 9.dp,
                                    ),
                            ) {
                                if (isMentionHighlight) {
                                    Box(
                                        modifier = Modifier
                                            .width(MentionTokens.HighlightAccentBarWidth)
                                            .fillMaxHeight()
                                            .heightIn(min = 18.dp)
                                            .clip(CircleShape)
                                            .background(MentionTokens.accentBarColor(palette.isDark)),
                                    )
                                    Spacer(modifier = Modifier.width(8.dp))
                                }
                                CompositionLocalProvider(LocalTextToolbar provides selectionToolbarBridge) {
                                    SelectionContainer {
                                        Text(
                                            text = formattedBody,
                                            color = textColor,
                                            style = MaterialTheme.typography.bodyLarge,
                                            onTextLayout = { bodyTextLayout = it },
                                        )
                                    }
                                }
                            }
                        }
                    }
                    if (hasUnifiedBubbleAction && !message.isLocal) {
                        renderUnifiedActionsControl()
                    }
                }
            }

            // Reaction pills render cleanly beneath BOTH text and image-only messages
            // (Tier 3 scroll-safe flat pills, zero per-row shaders).
            AnimatedVisibility(
                visible = !isDeletedMessage && message.reactions.isNotEmpty(),
                enter = MumboMotionTokens.badgePopEnter(reducedMotion),
                exit = MumboMotionTokens.badgePopExit(reducedMotion),
            ) {
                MessageReactionPillsRow(
                    reactions = message.reactions,
                    isOutgoing = message.isLocal,
                    reducedMotion = reducedMotion,
                    isChinese = isChinese,
                    onToggleReaction = if (canReact) onToggleReaction else null,
                    onAddReaction = if (canReact) onOpenMoreEmoji else null,
                    modifier = Modifier.padding(
                        top = 4.dp,
                        start = if (message.isLocal) 0.dp else NeoMumbleTokens.IMessageTailWidth,
                        end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth else 0.dp,
                    ),
                )
            }

            val inspectHint = if (isChinese) "查看已读此消息的人员" else "Shows who has read this message"
            if (showDeliverySubtitle) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                    modifier = Modifier.padding(
                        top = 3.dp,
                        end = NeoMumbleTokens.IMessageTailWidth + 4.dp,
                    ),
                ) {
                    when (message.deliveryState) {
                        MessageDeliveryState.SENDING -> {
                            CircularProgressIndicator(
                                color = palette.labelTertiary,
                                strokeWidth = 1.5.dp,
                                modifier = Modifier.size(10.dp),
                            )
                            Text(
                                text = if (isChinese) "正在发送…" else "Sending…",
                                fontSize = 11.sp,
                                color = palette.labelTertiary,
                            )
                        }

                        MessageDeliveryState.SENT -> {
                            if (isEdited) {
                                Text(
                                    text = if (isChinese) "(已编辑)" else "(edited)",
                                    fontSize = 11.sp,
                                    color = palette.labelTertiary,
                                )
                            }
                            if (isDirectChat && isReadByPeer) {
                                val dmPeerId = directPeerIdentity?.trim().orEmpty()
                                val dmPeerName = directPeerDisplayName?.trim()?.takeIf { it.isNotEmpty() } ?: dmPeerId
                                val dmCaption = ReadReceiptPolicy.formatDirectReadCaption(
                                    readAt = directPeerReadAt,
                                    locale = locale,
                                )
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(4.dp),
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .then(
                                            if (onInspectReaders != null) {
                                                Modifier.clickable(onClick = onInspectReaders)
                                            } else {
                                                Modifier
                                            },
                                        )
                                        .clearAndSetSemantics {
                                            contentDescription = if (dmPeerName.isNotEmpty()) {
                                                "$dmPeerName, $dmCaption. $inspectHint"
                                            } else {
                                                "$dmCaption. $inspectHint"
                                            }
                                        },
                                ) {
                                    ReaderInitialAvatar(
                                        identity = dmPeerId,
                                        displayName = dmPeerName,
                                        size = NeoMumbleTokens.ReadReceiptMiniAvatarSize,
                                        ringColor = palette.background,
                                        hasAvatar = directPeerHasAvatar,
                                        avatarEtag = directPeerAvatarEtag,
                                        loadAvatar = loadAvatar,
                                    )
                                    Text(
                                        text = dmCaption,
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = palette.labelSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                        style = MaterialTheme.typography.labelSmall.copy(
                                            fontFeatureSettings = "tnum",
                                        ),
                                    )
                                }
                            } else if (!isDirectChat && outgoingReaders.isNotEmpty()) {
                                val summary = ReadReceiptPolicy.formatReaderSummary(outgoingReaders, locale)
                                val stackReaders = watermarkReaders.ifEmpty { outgoingReaders }
                                Row(
                                    verticalAlignment = Alignment.CenterVertically,
                                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .then(
                                            if (onInspectReaders != null) {
                                                Modifier.clickable(onClick = onInspectReaders)
                                            } else {
                                                Modifier
                                            },
                                        )
                                        .clearAndSetSemantics {
                                            contentDescription = "$summary. $inspectHint"
                                        },
                                ) {
                                    ReaderAvatarStack(
                                        readers = stackReaders,
                                        ringColor = palette.background,
                                        locale = locale,
                                        loadAvatar = loadAvatar,
                                        includeAccessibilitySemantics = false,
                                    )
                                    Text(
                                        text = summary,
                                        fontSize = 11.sp,
                                        fontWeight = FontWeight.Medium,
                                        color = palette.labelSecondary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                            } else if (!isDirectChat && readByCount > 0) {
                                val fallbackLabel = ReadReceiptPolicy.formatDeliveryCaption(
                                    isDirect = false,
                                    deliveryState = message.deliveryState,
                                    deliveryError = message.deliveryError,
                                    readerCount = readByCount,
                                    isReadByPeer = false,
                                )
                                Text(
                                    text = fallbackLabel,
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.labelSecondary,
                                    modifier = Modifier
                                        .clip(CircleShape)
                                        .then(
                                            if (onInspectReaders != null) {
                                                Modifier.clickable(onClick = onInspectReaders)
                                            } else {
                                                Modifier
                                            },
                                        )
                                        .semantics {
                                            contentDescription = "$fallbackLabel. $inspectHint"
                                        },
                                )
                            } else {
                                Text(
                                    text = if (isChinese) "已发送" else "Delivered",
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.Medium,
                                    color = palette.labelTertiary,
                                )
                            }
                        }

                        MessageDeliveryState.FAILED -> {
                            Icon(
                                imageVector = Icons.Default.Warning,
                                contentDescription = null,
                                tint = palette.dangerRed,
                                modifier = Modifier.size(11.dp),
                            )
                            Text(
                                text = message.deliveryError?.ifBlank { null } ?: if (isChinese) "未发送" else "Not sent",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.dangerRed,
                            )
                        }
                    }
                }
            } else if (!isDirectChat && watermarkReaders.isNotEmpty()) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                    modifier = Modifier.padding(
                        top = 3.dp,
                        start = if (message.isLocal) 0.dp else NeoMumbleTokens.IMessageTailWidth + 2.dp,
                        end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth + 2.dp else 0.dp,
                    ),
                ) {
                    if (isEdited) {
                        Text(
                            text = if (isChinese) "(已编辑)" else "(edited)",
                            fontSize = 11.sp,
                            color = palette.labelTertiary,
                        )
                    }
                    Box(
                        modifier = Modifier
                            .clip(CircleShape)
                            .then(
                                if (onInspectReaders != null) {
                                    Modifier.clickable(onClick = onInspectReaders)
                                } else {
                                    Modifier
                                },
                            ),
                    ) {
                        ReaderAvatarStack(
                            readers = watermarkReaders,
                            ringColor = palette.background,
                            locale = locale,
                            loadAvatar = loadAvatar,
                            accessibilityHint = inspectHint,
                        )
                    }
                }
            } else if (isTimestampRevealed && !showSenderHeader) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(5.dp),
                    modifier = Modifier.padding(
                        top = 2.dp,
                        start = if (message.isLocal) 6.dp else NeoMumbleTokens.IMessageTailWidth + 6.dp,
                        end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth + 6.dp else 6.dp,
                    ),
                ) {
                    if (isEdited) {
                        Text(
                            text = if (isChinese) "(已编辑)" else "(edited)",
                            fontSize = 11.sp,
                            color = palette.labelTertiary,
                        )
                    }
                    Text(
                        text = message.timestampLabel,
                        fontSize = 11.sp,
                        color = palette.labelTertiary,
                        style = MaterialTheme.typography.labelSmall.copy(
                            fontFeatureSettings = "tnum",
                        ),
                    )
                }
            } else if (isEdited) {
                Text(
                    text = if (isChinese) "(已编辑)" else "(edited)",
                    fontSize = 11.sp,
                    color = palette.labelTertiary,
                    modifier = Modifier.padding(
                        top = 2.dp,
                        start = if (message.isLocal) 6.dp else NeoMumbleTokens.IMessageTailWidth + 6.dp,
                        end = if (message.isLocal) NeoMumbleTokens.IMessageTailWidth + 6.dp else 6.dp,
                    ),
                )
            }
        }
    }
}

private class BubbleSelectionToolbarBridge(
    private val delegate: TextToolbar,
    initialSuppressed: Boolean = false,
) : TextToolbar {
    private var activeCopyCallback by mutableStateOf<(() -> Unit)?>(null)
    private var suppressDelegateToolbar: Boolean = initialSuppressed
    private var forwardedToDelegate: Boolean = false

    val hasActiveSelection: Boolean
        get() = activeCopyCallback != null

    fun currentCopyCallback(): (() -> Unit)? = activeCopyCallback

    fun setSuppressed(suppressed: Boolean) {
        suppressDelegateToolbar = suppressed
        if (suppressed) {
            forwardedToDelegate = false
            delegate.hide()
        }
    }

    fun clear() {
        activeCopyCallback = null
        if (forwardedToDelegate) {
            forwardedToDelegate = false
            delegate.hide()
        }
    }

    override val status: TextToolbarStatus
        get() = when {
            forwardedToDelegate -> delegate.status
            activeCopyCallback != null -> TextToolbarStatus.Shown
            else -> TextToolbarStatus.Hidden
        }

    override fun showMenu(
        rect: Rect,
        onCopyRequested: (() -> Unit)?,
        onPasteRequested: (() -> Unit)?,
        onCutRequested: (() -> Unit)?,
        onSelectAllRequested: (() -> Unit)?,
    ) {
        showMenu(
            rect = rect,
            onCopyRequested = onCopyRequested,
            onPasteRequested = onPasteRequested,
            onCutRequested = onCutRequested,
            onSelectAllRequested = onSelectAllRequested,
            onAutofillRequested = null,
        )
    }

    override fun showMenu(
        rect: Rect,
        onCopyRequested: (() -> Unit)?,
        onPasteRequested: (() -> Unit)?,
        onCutRequested: (() -> Unit)?,
        onSelectAllRequested: (() -> Unit)?,
        onAutofillRequested: (() -> Unit)?,
    ) {
        activeCopyCallback = onCopyRequested
        if (!suppressDelegateToolbar) {
            forwardedToDelegate = true
            delegate.showMenu(
                rect = rect,
                onCopyRequested = onCopyRequested,
                onPasteRequested = onPasteRequested,
                onCutRequested = onCutRequested,
                onSelectAllRequested = onSelectAllRequested,
                onAutofillRequested = onAutofillRequested,
            )
        }
    }

    override fun hide() {
        activeCopyCallback = null
        if (forwardedToDelegate) {
            forwardedToDelegate = false
            delegate.hide()
        }
    }
}

private fun Modifier.secondaryClickBubbleMenu(
    key: Any?,
    enabled: Boolean,
    onSecondaryPress: (positionInBubble: Offset) -> Unit,
): Modifier = pointerInput(key, enabled) {
    if (!enabled) return@pointerInput
    awaitPointerEventScope {
        var suppressSecondaryGesture = false
        while (true) {
            val event = awaitPointerEvent(pass = PointerEventPass.Initial)
            when (event.type) {
                PointerEventType.Press -> {
                    if (event.buttons.isSecondaryPressed) {
                        suppressSecondaryGesture = true
                        val position = event.changes.firstOrNull()?.position ?: Offset.Zero
                        event.changes.forEach { it.consume() }
                        onSecondaryPress(position)
                    } else {
                        suppressSecondaryGesture = false
                    }
                }

                PointerEventType.Move -> {
                    if (suppressSecondaryGesture) {
                        if (event.buttons.isSecondaryPressed) {
                            event.changes.forEach { it.consume() }
                        } else {
                            suppressSecondaryGesture = false
                        }
                    }
                }

                PointerEventType.Release -> {
                    if (suppressSecondaryGesture) {
                        event.changes.forEach { it.consume() }
                        if (!event.buttons.isSecondaryPressed) {
                            suppressSecondaryGesture = false
                        }
                    }
                }

                PointerEventType.Exit -> {
                    suppressSecondaryGesture = false
                }

                else -> Unit
            }
        }
    }
}

private fun copyMessageBodyToClipboard(
    context: Context,
    body: String,
) {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
    clipboard.setPrimaryClip(ClipData.newPlainText("Message", body))
}

private data class EditingMessageDraft(
    val id: String,
    val originalBody: String,
    val isDirect: Boolean,
)

/**
 * Static composer Edit Banner replicating `docs/ui-reference/message-actions/README.md`:
 * `2.5.dp` orange leading strip, `12.dp` corners, `12.dp`/`7.dp` padding, flat alpha surface
 * with `0.75.dp` hairline border (strictly zero live blur/refraction shaders).
 */
@Composable
private fun ComposerEditBanner(
    previewBody: String,
    isChinese: Boolean,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val accent = palette.warningOrange
    val labelColor = if (palette.isDark) palette.warningOrange else Color(0xFF92400E)
    val surfaceColor = if (palette.isDark) {
        Color.White.copy(alpha = 0.06f)
    } else {
        Color.Black.copy(alpha = 0.045f)
    }
    val borderColor = if (palette.isDark) {
        Color.White.copy(alpha = 0.12f)
    } else {
        Color.Black.copy(alpha = 0.09f)
    }
    val singleLinePreview = remember(previewBody) {
        previewBody.replace('\n', ' ').replace('\r', ' ').trim()
    }
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(surfaceColor)
            .border(width = 0.75.dp, color = borderColor, shape = RoundedCornerShape(12.dp))
            .padding(horizontal = 12.dp, vertical = 7.dp)
            .height(IntrinsicSize.Min),
    ) {
        Box(
            modifier = Modifier
                .width(2.5.dp)
                .fillMaxHeight()
                .heightIn(min = 24.dp)
                .clip(CircleShape)
                .background(accent),
        )
        Spacer(modifier = Modifier.width(10.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = if (isChinese) "编辑消息" else "Editing message",
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                color = labelColor,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = singleLinePreview,
                fontSize = 12.sp,
                color = palette.labelSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        Spacer(modifier = Modifier.width(8.dp))
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .size(28.dp)
                .clip(CircleShape)
                .clickable(onClick = onCancel)
                .semantics {
                    contentDescription = if (isChinese) "取消编辑" else "Cancel edit"
                },
        ) {
            Icon(
                imageVector = Icons.Default.Close,
                contentDescription = null,
                tint = palette.labelSecondary,
                modifier = Modifier.size(16.dp),
            )
        }
    }
}

/**
 * Static composer Reply Banner replicating `docs/ui-reference/message-actions/README.md`:
 * `2.5.dp` self-accent leading strip, `12.dp` corners, flat alpha surface (zero shaders).
 */
@Composable
private fun ComposerReplyBanner(
    senderName: String,
    previewBody: String,
    isChinese: Boolean,
    onCancel: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val accent = palette.selfAccent
    val surfaceColor = if (palette.isDark) {
        Color.White.copy(alpha = 0.06f)
    } else {
        Color.Black.copy(alpha = 0.045f)
    }
    val borderColor = if (palette.isDark) {
        Color.White.copy(alpha = 0.12f)
    } else {
        Color.Black.copy(alpha = 0.09f)
    }
    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = modifier
            .fillMaxWidth()
            .clip(RoundedCornerShape(12.dp))
            .background(surfaceColor)
            .border(width = 0.75.dp, color = borderColor, shape = RoundedCornerShape(12.dp))
            .padding(horizontal = 12.dp, vertical = 7.dp)
            .height(IntrinsicSize.Min),
    ) {
        Box(
            modifier = Modifier
                .width(2.5.dp)
                .fillMaxHeight()
                .heightIn(min = 24.dp)
                .clip(CircleShape)
                .background(accent),
        )
        Spacer(modifier = Modifier.width(10.dp))
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = if (isChinese) "回复 $senderName" else "Replying to $senderName",
                fontSize = 12.sp,
                fontWeight = FontWeight.SemiBold,
                color = accent,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text = previewBody,
                fontSize = 12.sp,
                color = palette.labelSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
        Spacer(modifier = Modifier.width(8.dp))
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .size(28.dp)
                .clip(CircleShape)
                .clickable(onClick = onCancel)
                .semantics {
                    contentDescription = if (isChinese) "取消回复" else "Cancel reply"
                },
        ) {
            Icon(
                imageVector = Icons.Default.Close,
                contentDescription = null,
                tint = palette.labelSecondary,
                modifier = Modifier.size(16.dp),
            )
        }
    }
}

/**
 * Compact transient notice pill anchored above the composer (`bannerSlide` motion).
 */
@Composable
private fun ComposerNoticePill(
    text: String,
    onDismiss: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    Surface(
        shape = CircleShape,
        color = palette.glassElevated,
        border = palette.glassBorderStroke(palette.chatGlassPillBorder),
        modifier = modifier.neoGlassShadow(palette, CircleShape, elevation = 3.dp),
    ) {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
            modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
        ) {
            Icon(
                imageVector = Icons.Default.Info,
                contentDescription = null,
                tint = palette.accentBlue,
                modifier = Modifier.size(14.dp),
            )
            Text(
                text = text,
                style = MaterialTheme.typography.labelMedium,
                color = palette.labelPrimary,
                maxLines = 2,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f, fill = false),
            )
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .size(22.dp)
                    .clip(CircleShape)
                    .clickable(onClick = onDismiss)
                    .semantics { contentDescription = "Dismiss notice" },
            ) {
                Icon(
                    imageVector = Icons.Default.Close,
                    contentDescription = null,
                    tint = palette.labelSecondary,
                    modifier = Modifier.size(13.dp),
                )
            }
        }
    }
}

/**
 * Tier 3 scroll-safe quoted reply card rendered above a replying bubble (`zero shaders`).
 */
@Composable
private fun QuotedReplyHeaderCard(
    target: ChannelChatMessage?,
    isChinese: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val isMissingOrDeleted = target == null || !target.deletedAt.isNullOrBlank()
    val fill = if (palette.isDark) Color.White.copy(alpha = 0.06f) else Color.Black.copy(alpha = 0.045f)
    val borderColor = if (palette.isDark) Color.White.copy(alpha = 0.11f) else Color.Black.copy(alpha = 0.08f)
    val preview = MessageActionPolicy.formatReplyPreview(target, isChinese)
    val senderLabel = target?.senderName?.takeIf { it.isNotBlank() }
    val shape = RoundedCornerShape(8.dp)

    Row(
        verticalAlignment = Alignment.CenterVertically,
        modifier = modifier
            .widthIn(max = 260.dp)
            .clip(shape)
            .background(fill)
            .border(width = 0.75.dp, color = borderColor, shape = shape)
            .clickable(onClick = onClick)
            .padding(horizontal = 8.dp, vertical = 5.dp)
            .height(IntrinsicSize.Min)
            .semantics(mergeDescendants = true) {
                contentDescription = if (senderLabel != null) {
                    "Reply to $senderLabel: $preview"
                } else {
                    preview
                }
            },
    ) {
        Box(
            modifier = Modifier
                .width(2.5.dp)
                .fillMaxHeight()
                .heightIn(min = 16.dp)
                .clip(CircleShape)
                .background(if (isMissingOrDeleted) palette.labelTertiary else palette.selfAccent),
        )
        Spacer(modifier = Modifier.width(6.dp))
        Column {
            if (senderLabel != null && !isMissingOrDeleted) {
                Text(
                    text = senderLabel,
                    fontSize = 11.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.selfAccent,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            Text(
                text = preview,
                fontSize = 11.sp,
                fontStyle = if (isMissingOrDeleted) FontStyle.Italic else FontStyle.Normal,
                color = palette.labelSecondary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }
    }
}

/**
 * Wrapping row of Tier 3 scroll-safe emoji reaction pills (`badgePop` enter/exit,
 * `selectionHighlight` active toggle tint, `interactivePress` scale, `AnimatedContent` count roll).
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun MessageReactionPillsRow(
    reactions: List<ReactionSummary>,
    isOutgoing: Boolean,
    reducedMotion: Boolean,
    isChinese: Boolean,
    onToggleReaction: ((emoji: String) -> Unit)?,
    onAddReaction: (() -> Unit)?,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val horizontalAlignment = if (isOutgoing) Alignment.End else Alignment.Start
    FlowRow(
        modifier = modifier,
        horizontalArrangement = Arrangement.spacedBy(4.dp, horizontalAlignment),
        verticalArrangement = Arrangement.spacedBy(4.dp),
    ) {
        reactions.forEach { reaction ->
            key(reaction.emoji) {
                ReactionPillChip(
                    reaction = reaction,
                    reducedMotion = reducedMotion,
                    isChinese = isChinese,
                    onClick = onToggleReaction?.let { toggle -> { toggle(reaction.emoji) } },
                )
            }
        }
        if (onAddReaction != null) {
            val inactiveFill = if (palette.isDark) {
                Color.White.copy(alpha = 0.09f)
            } else {
                Color.Black.copy(alpha = 0.055f)
            }
            val inactiveBorder = if (palette.isDark) {
                Color.White.copy(alpha = 0.14f)
            } else {
                Color.Black.copy(alpha = 0.09f)
            }
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .defaultMinSize(minWidth = 26.dp, minHeight = 24.dp)
                    .clip(CircleShape)
                    .background(inactiveFill)
                    .border(width = 0.75.dp, color = inactiveBorder, shape = CircleShape)
                    .clickable(onClick = onAddReaction)
                    .padding(horizontal = 6.dp, vertical = 3.dp)
                    .semantics {
                        contentDescription = if (isChinese) "添加表情回应" else "Add Reaction"
                    },
            ) {
                Icon(
                    imageVector = Icons.Default.Add,
                    contentDescription = null,
                    tint = palette.labelSecondary,
                    modifier = Modifier.size(13.dp),
                )
            }
        }
    }
}

@Composable
private fun ReactionPillChip(
    reaction: ReactionSummary,
    reducedMotion: Boolean,
    isChinese: Boolean,
    onClick: (() -> Unit)?,
) {
    val palette = rememberNeoMumblePalette()
    val interactionSource = remember { MutableInteractionSource() }
    val isPressed by interactionSource.collectIsPressedAsState()
    val entryProgress = remember(reaction.emoji) { Animatable(0f) }
    LaunchedEffect(reaction.emoji, reducedMotion) {
        entryProgress.animateTo(
            targetValue = 1f,
            animationSpec = MumboMotionTokens.floatSpec(
                kind = MumboMotionTokenKind.BADGE_POP,
                reducedMotion = reducedMotion,
            ),
        )
    }
    val pressScale by animateFloatAsState(
        targetValue = MumboMotionTokens.pressScale(isPressed = isPressed, reducedMotion = reducedMotion),
        animationSpec = MumboMotionTokens.floatSpec(
            kind = MumboMotionTokenKind.INTERACTIVE_PRESS,
            reducedMotion = reducedMotion,
        ),
        label = "reactionPillPressScale",
    )
    val targetFill = if (reaction.reactedByMe) {
        palette.selfAccent.copy(alpha = if (palette.isDark) 0.22f else 0.14f)
    } else if (palette.isDark) {
        Color.White.copy(alpha = 0.09f)
    } else {
        Color.Black.copy(alpha = 0.055f)
    }
    val targetBorder = if (reaction.reactedByMe) {
        palette.selfAccent.copy(alpha = if (palette.isDark) 0.58f else 0.52f)
    } else if (palette.isDark) {
        Color.White.copy(alpha = 0.14f)
    } else {
        Color.Black.copy(alpha = 0.09f)
    }
    val targetTextColor = if (reaction.reactedByMe) palette.selfAccent else palette.labelPrimary
    val fill by animateColorAsState(
        targetValue = targetFill,
        animationSpec = MumboMotionTokens.colorSpec(
            kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
            reducedMotion = reducedMotion,
        ),
        label = "reactionPillFill",
    )
    val borderColor by animateColorAsState(
        targetValue = targetBorder,
        animationSpec = MumboMotionTokens.colorSpec(
            kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
            reducedMotion = reducedMotion,
        ),
        label = "reactionPillBorder",
    )
    val countColor by animateColorAsState(
        targetValue = targetTextColor,
        animationSpec = MumboMotionTokens.colorSpec(
            kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
            reducedMotion = reducedMotion,
        ),
        label = "reactionPillText",
    )
    val popScale = if (reducedMotion) 1f else (0.82f + 0.18f * entryProgress.value.coerceIn(0f, 1f))
    val a11yText = if (isChinese) {
        buildString {
            append("${reaction.emoji}，${reaction.count} 次回应")
            if (reaction.reactedByMe) append("，你已回应")
        }
    } else {
        buildString {
            append("${reaction.emoji}, ${reaction.count} ${if (reaction.count == 1) "reaction" else "reactions"}")
            if (reaction.reactedByMe) append(", reacted by you")
        }
    }

    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(3.dp),
        modifier = Modifier
            .defaultMinSize(minHeight = 24.dp)
            .graphicsLayer {
                scaleX = popScale * pressScale
                scaleY = popScale * pressScale
                alpha = entryProgress.value.coerceIn(0f, 1f) * MumboMotionTokens.pressAlpha(isPressed, reducedMotion)
            }
            .clip(CircleShape)
            .background(fill)
            .border(
                width = if (reaction.reactedByMe) 1.dp else 0.75.dp,
                color = borderColor,
                shape = CircleShape,
            )
            .then(
                if (onClick != null) {
                    Modifier.clickable(
                        interactionSource = interactionSource,
                        indication = null,
                        onClick = onClick,
                    )
                } else {
                    Modifier
                },
            )
            .padding(horizontal = 7.dp, vertical = 3.dp)
            .clearAndSetSemantics {
                contentDescription = a11yText
            },
    ) {
        Text(text = reaction.emoji, fontSize = 13.sp)
        AnimatedContent(
            targetState = reaction.count,
            transitionSpec = {
                MumboMotionTokens.numericCountContentTransform(
                    reducedMotion = reducedMotion,
                    increasing = targetState >= initialState,
                )
            },
            label = "reactionCount",
        ) { count ->
            Text(
                text = count.toString(),
                fontSize = 11.sp,
                fontWeight = FontWeight.SemiBold,
                color = countColor,
                style = MaterialTheme.typography.labelSmall.copy(
                    fontFeatureSettings = "tnum",
                ),
            )
        }
    }
}

/**
 * Native Compose `More Emoji…` picker dialog with curated grid + custom single-emoji input.
 */
@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun QuickReactionEmojiPickerDialog(
    isChinese: Boolean,
    onSelectEmoji: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    var customEmoji by remember { mutableStateOf("") }
    val canSubmitCustom = MessageActionPolicy.isValidEmojiCandidate(customEmoji)

    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = palette.secondaryBackground,
        title = {
            Text(
                text = if (isChinese) "选择表情回应" else "Add Reaction",
                color = palette.labelPrimary,
            )
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(12.dp)) {
                FlowRow(
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    MessageActionPolicy.EXTENDED_PICKER_EMOJIS.forEach { emoji ->
                        Box(
                            contentAlignment = Alignment.Center,
                            modifier = Modifier
                                .size(36.dp)
                                .clip(CircleShape)
                                .background(
                                    if (palette.isDark) {
                                        Color.White.copy(alpha = 0.08f)
                                    } else {
                                        Color.Black.copy(alpha = 0.05f)
                                    },
                                )
                                .clickable { onSelectEmoji(emoji) }
                                .semantics {
                                    contentDescription = if (isChinese) "选择 $emoji" else "Select $emoji"
                                },
                        ) {
                            Text(text = emoji, fontSize = 19.sp)
                        }
                    }
                }
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    OutlinedTextField(
                        value = customEmoji,
                        onValueChange = { customEmoji = it },
                        singleLine = true,
                        placeholder = {
                            Text(
                                text = if (isChinese) "输入自定义表情…" else "Custom emoji…",
                                color = palette.labelTertiary,
                            )
                        },
                        shape = RoundedCornerShape(10.dp),
                        colors = OutlinedTextFieldDefaults.colors(
                            focusedBorderColor = palette.accentBlue,
                            unfocusedBorderColor = palette.glassBorder,
                            focusedTextColor = palette.labelPrimary,
                            unfocusedTextColor = palette.labelPrimary,
                        ),
                        modifier = Modifier.weight(1f),
                    )
                    Button(
                        onClick = {
                            if (canSubmitCustom) {
                                onSelectEmoji(customEmoji.trim())
                            }
                        },
                        enabled = canSubmitCustom,
                        colors = ButtonDefaults.buttonColors(
                            containerColor = palette.accentBlue,
                            contentColor = Color.White,
                        ),
                    ) {
                        Text(if (isChinese) "添加" else "Add")
                    }
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onDismiss) {
                Text(
                    text = if (isChinese) "关闭" else "Close",
                    color = palette.labelSecondary,
                )
            }
        },
    )
}

/**
 * Circular avatar reusing optional [loadAvatar] (skipping network fetches when `hasAvatar == false`)
 * with deterministic 6-color WCAG AA (`>= 4.5:1` Light & Dark) initial fallback at 100% opacity.
 */
@Composable
fun ReaderInitialAvatar(
    identity: String,
    displayName: String,
    size: Dp,
    ringColor: Color? = null,
    ringWidth: Dp = NeoMumbleTokens.ReadReceiptMiniAvatarRingWidth,
    hasAvatar: Boolean? = null,
    avatarEtag: String? = null,
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    modifier: Modifier = Modifier,
) {
    val currentLoadAvatar by rememberUpdatedState(loadAvatar)
    val shouldLoadRemote = hasAvatar != false && loadAvatar != null && identity.isNotBlank()
    var decodedBitmap by remember(identity, avatarEtag, shouldLoadRemote) {
        mutableStateOf<ImageBitmap?>(null)
    }

    LaunchedEffect(identity, avatarEtag, shouldLoadRemote) {
        if (!shouldLoadRemote) {
            decodedBitmap = null
            return@LaunchedEffect
        }
        val loader = currentLoadAvatar ?: return@LaunchedEffect
        val bitmap = withContext(Dispatchers.IO) {
            try {
                val bytes = loader(identity, avatarEtag) ?: return@withContext null
                if (bytes.isEmpty()) return@withContext null
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
            } catch (cancel: CancellationException) {
                throw cancel
            } catch (_: Throwable) {
                null
            }
        }
        decodedBitmap = bitmap
    }

    val seed = identity.ifBlank { displayName }
    val bgColor = remember(seed) {
        NeoMumbleTokens.AvatarInitialFallbackPalette[ReadReceiptPolicy.initialFallbackColorIndex(seed)]
    }
    val initial = remember(displayName, identity) {
        ReadReceiptPolicy.initialCharacter(displayName, fallback = identity)
    }
    val fontSize = (size.value * 0.50f).coerceAtLeast(8f).sp
    val bitmapSnapshot = decodedBitmap

    Box(
        contentAlignment = Alignment.Center,
        modifier = modifier
            .size(size)
            .clip(CircleShape)
            .background(if (bitmapSnapshot != null) Color.Transparent else bgColor)
            .then(
                if (ringColor != null) {
                    Modifier.border(width = ringWidth, color = ringColor, shape = CircleShape)
                } else {
                    Modifier
                },
            ),
    ) {
        if (bitmapSnapshot != null) {
            Image(
                bitmap = bitmapSnapshot,
                contentDescription = null,
                contentScale = ContentScale.Crop,
                modifier = Modifier.fillMaxSize().clip(CircleShape),
            )
        } else {
            Text(
                text = initial,
                fontSize = fontSize,
                fontWeight = FontWeight.Bold,
                color = Color.White,
                maxLines = 1,
            )
        }
    }
}

/**
 * Compact horizontal watermark mini-avatar stack (`16.dp`, `-4.dp` overlap, `1.5.dp` ring,
 * max `5` visible avatars + `+N` capsule) matching `docs/ui-reference/read-receipts-who-read/`.
 */
@Composable
fun ReaderAvatarStack(
    readers: List<MessageReader>,
    ringColor: Color,
    locale: Locale = Locale.getDefault(),
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
    includeAccessibilitySemantics: Boolean = true,
    accessibilityHint: String? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val slice = remember(readers) { ReadReceiptPolicy.sliceAvatarStack(readers) }
    val summary = remember(readers, locale) { ReadReceiptPolicy.formatReaderSummary(readers, locale) }

    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(NeoMumbleTokens.ReadReceiptMiniAvatarOverlap),
        modifier = modifier.then(
            if (includeAccessibilitySemantics) {
                Modifier.clearAndSetSemantics {
                    contentDescription = if (!accessibilityHint.isNullOrBlank()) {
                        "$summary. $accessibilityHint"
                    } else {
                        summary
                    }
                }
            } else {
                Modifier
            },
        ),
    ) {
        slice.visible.forEachIndexed { index, reader ->
            ReaderInitialAvatar(
                identity = reader.identity,
                displayName = reader.displayName,
                size = NeoMumbleTokens.ReadReceiptMiniAvatarSize,
                ringColor = ringColor,
                ringWidth = NeoMumbleTokens.ReadReceiptMiniAvatarRingWidth,
                hasAvatar = reader.hasAvatar,
                avatarEtag = reader.avatarEtag,
                loadAvatar = loadAvatar,
                modifier = Modifier.zIndex((slice.visible.size - index).toFloat()),
            )
        }

        if (slice.overflowCount > 0) {
            Box(
                contentAlignment = Alignment.Center,
                modifier = Modifier
                    .zIndex(0f)
                    .height(NeoMumbleTokens.ReadReceiptOverflowCapsuleHeight)
                    .widthIn(min = NeoMumbleTokens.ReadReceiptOverflowCapsuleMinWidth)
                    .clip(CircleShape)
                    .background(palette.labelPrimary.copy(alpha = 0.12f))
                    .border(
                        width = NeoMumbleTokens.ReadReceiptMiniAvatarRingWidth,
                        color = ringColor,
                        shape = CircleShape,
                    )
                    .padding(horizontal = NeoMumbleTokens.ReadReceiptOverflowCapsuleHorizontalPadding),
            ) {
                Text(
                    text = "+${slice.overflowCount}",
                    fontSize = 9.sp,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelPrimary,
                    maxLines = 1,
                    style = MaterialTheme.typography.labelSmall.copy(
                        fontFeatureSettings = "tnum",
                    ),
                )
            }
        }
    }
}

/**
 * Material 3 Reader Inspector `ModalBottomSheet` faithfully replicating
 * `docs/ui-reference/read-receipts-who-read/` (`Read by (N)`, `28.dp` avatars, muted `@identity`,
 * monospaced `HH:mm`, optional `Not yet read in channel (M)`, empty state `No readers yet`).
 * Updates reactively whenever [model] changes from live SSE `read_cursor_updated` events.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ReaderInspectorBottomSheet(
    model: ReaderInspectorModel,
    onDismiss: () -> Unit,
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)? = null,
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val locale = remember { Locale.getDefault() }
    val isChinese = ReadReceiptPolicy.isChineseLocale(locale)
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = false)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(palette, isExpanded = isExpanded, reducedTransparency = reducedTransparency),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        LazyColumn(
            modifier = Modifier.fillMaxWidth(),
            contentPadding = PaddingValues(
                start = NeoMumbleTokens.ReadReceiptInspectorHorizontalPadding,
                end = NeoMumbleTokens.ReadReceiptInspectorHorizontalPadding,
                top = NeoMumbleTokens.ReadReceiptInspectorVerticalPadding,
                bottom = 28.dp,
            ),
            verticalArrangement = Arrangement.spacedBy(NeoMumbleTokens.ReadReceiptInspectorRowSpacing),
        ) {
            item(
                key = "reader-inspector-header",
                contentType = ReaderInspectorContentType.HEADER,
            ) {
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(bottom = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        text = if (isChinese) "已读回执" else "Read receipts",
                        style = MaterialTheme.typography.titleMedium,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelPrimary,
                        modifier = Modifier.semantics { heading() },
                    )
                    IconButton(
                        onClick = onDismiss,
                        modifier = Modifier.size(32.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Close,
                            contentDescription = if (isChinese) "关闭" else "Close",
                            tint = palette.labelSecondary,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }
            }

            item(
                key = "reader-section-header",
                contentType = ReaderInspectorContentType.SECTION_HEADER,
            ) {
                Text(
                    text = if (isChinese) {
                        "已读 (${model.readers.size})"
                    } else {
                        "Read by (${model.readers.size})"
                    },
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = FontWeight.SemiBold,
                    color = palette.labelSecondary,
                    modifier = Modifier.semantics { heading() },
                )
            }

            if (model.isEmpty) {
                item(
                    key = "reader-empty",
                    contentType = ReaderInspectorContentType.EMPTY,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                        modifier = Modifier
                            .fillMaxWidth()
                            .padding(vertical = 8.dp),
                    ) {
                        Icon(
                            imageVector = Icons.Default.MarkChatRead,
                            contentDescription = null,
                            tint = palette.labelSecondary,
                            modifier = Modifier.size(18.dp),
                        )
                        Text(
                            text = if (isChinese) "暂无已读人员" else "No readers yet",
                            style = MaterialTheme.typography.bodyMedium,
                            color = palette.labelSecondary,
                        )
                    }
                }
            } else {
                items(
                    items = model.readers,
                    key = { reader -> "reader:${reader.identity}" },
                    contentType = { ReaderInspectorContentType.READER_ROW },
                ) { reader ->
                    ReaderInspectorRow(
                        reader = reader,
                        isChinese = isChinese,
                        loadAvatar = loadAvatar,
                    )
                }
            }

            if (!model.isDirectMessage && model.unreadParticipants.isNotEmpty()) {
                item(
                    key = "reader-unread-divider",
                    contentType = ReaderInspectorContentType.DIVIDER,
                ) {
                    HorizontalDivider(
                        color = palette.glassBorder,
                        modifier = Modifier.padding(vertical = 4.dp),
                    )
                }
                item(
                    key = "reader-unread-header",
                    contentType = ReaderInspectorContentType.SECTION_HEADER,
                ) {
                    Text(
                        text = if (isChinese) {
                            "频道内未读 (${model.unreadParticipants.size})"
                        } else {
                            "Not yet read in channel (${model.unreadParticipants.size})"
                        },
                        style = MaterialTheme.typography.labelMedium,
                        fontWeight = FontWeight.SemiBold,
                        color = palette.labelSecondary,
                        modifier = Modifier.semantics { heading() },
                    )
                }
                items(
                    items = model.unreadParticipants,
                    key = { member -> "unread:${member.identity}" },
                    contentType = { ReaderInspectorContentType.UNREAD_ROW },
                ) { member ->
                    UnreadInspectorRow(
                        member = member,
                        isChinese = isChinese,
                        loadAvatar = loadAvatar,
                    )
                }
            }
        }
    }
}

@Composable
private fun ReaderInspectorRow(
    reader: MessageReader,
    isChinese: Boolean,
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)?,
) {
    val palette = rememberNeoMumblePalette()
    val timeText = remember(reader.readAt) { ReadReceiptPolicy.formatReadTimestamp(reader.readAt) }
    val readerLabel = preferredDisplayLabel(
        displayName = reader.displayName,
        username = null,
        userId = reader.identity,
        isGuest = !reader.identity.startsWith("usr_"),
    )
    val readerHandle = preferredDisplayHandle(username = null, userId = reader.identity)
    val rowDescription = buildString {
        append(readerLabel)
        if (readerHandle != null) append(", @$readerHandle")
        if (timeText != null) {
            append(if (isChinese) ", $timeText 已读" else ", read at $timeText")
        }
    }

    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {
                contentDescription = rowDescription
            },
    ) {
        ReaderInitialAvatar(
            identity = reader.identity,
            displayName = readerLabel,
            size = NeoMumbleTokens.ReadReceiptInspectorAvatarSize,
            hasAvatar = reader.hasAvatar,
            avatarEtag = reader.avatarEtag,
            loadAvatar = loadAvatar,
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(1.dp),
        ) {
            Text(
                text = readerLabel,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.Medium,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (readerHandle != null) {
                Text(
                    text = "@$readerHandle",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
        if (timeText != null) {
            Text(
                text = timeText,
                style = MaterialTheme.typography.labelSmall.copy(
                    fontFeatureSettings = "tnum",
                ),
                color = palette.labelSecondary,
            )
        }
    }
}

@Composable
private fun UnreadInspectorRow(
    member: UnreadMember,
    isChinese: Boolean,
    loadAvatar: (suspend (userId: String, knownEtag: String?) -> ByteArray?)?,
) {
    val palette = rememberNeoMumblePalette()
    val memberLabel = preferredDisplayLabel(
        displayName = member.displayName,
        username = null,
        userId = member.identity,
        isGuest = !member.identity.startsWith("usr_"),
    )
    val memberHandle = preferredDisplayHandle(username = null, userId = member.identity)
    val rowDescription = buildString {
        append(memberLabel)
        if (memberHandle != null) append(", @$memberHandle")
        append(if (isChinese) ", 未读" else ", not yet read")
    }

    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(10.dp),
        modifier = Modifier
            .fillMaxWidth()
            .semantics(mergeDescendants = true) {
                contentDescription = rowDescription
            },
    ) {
        ReaderInitialAvatar(
            identity = member.identity,
            displayName = memberLabel,
            size = NeoMumbleTokens.ReadReceiptInspectorAvatarSize,
            loadAvatar = loadAvatar,
        )
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(1.dp),
        ) {
            Text(
                text = memberLabel,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = FontWeight.Medium,
                color = palette.labelPrimary,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            if (memberHandle != null) {
                Text(
                    text = "@$memberHandle",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}

/**
 * Leaf-only local microphone monitor readout + meter so PCM callbacks recompose
 * strictly this tiny subtree without touching `AudioSettingsSheet` sliders or root screens.
 */
@Composable
private fun LocalInputMonitorMeterSection(
    monitorFlow: StateFlow<LocalInputMonitorState>?,
    fallbackLevel: Float,
    fallbackDbfs: Float,
    isMuted: Boolean,
    lowerThreshold: Float,
    upperThreshold: Float,
) {
    val palette = rememberNeoMumblePalette()
    val monitorState = if (monitorFlow != null) {
        val collected by monitorFlow.collectAsStateWithLifecycle()
        collected
    } else {
        LocalInputMonitorState(level = fallbackLevel, dbfs = fallbackDbfs)
    }
    val clampedDbfs = if (monitorState.dbfs.isFinite()) {
        monitorState.dbfs.coerceIn(-60f, 0f).roundToInt()
    } else {
        -60
    }
    Text(
        text = if (isMuted) {
            "Input Level · $clampedDbfs dBFS (Muted · local monitor)"
        } else {
            "Input Level · $clampedDbfs dBFS"
        },
        style = MaterialTheme.typography.bodySmall,
        color = palette.labelSecondary,
    )
    // Live zero-uplink local microphone monitor level (animates even while muted).
    VadAudioMeter(
        level = if (monitorState.level.isFinite()) monitorState.level.coerceIn(0f, 1f) else 0f,
        lowerThreshold = lowerThreshold,
        upperThreshold = upperThreshold,
    )
}

/**
 * Audio / VAD / Speakerphone settings bottom sheet replicated from
 * `iphone-preferences-audio-dark.png` and `design-tokens.md` §3.3.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun AudioSettingsSheet(
    transmitMode: TransmitMode,
    audioSettings: AudioSettingsState,
    audioDevices: List<VoiceAudioDevice>,
    selectedAudioDeviceId: String?,
    onTransmitModeChange: (TransmitMode) -> Unit,
    onVadModeChange: (VadDetectionMode) -> Unit,
    onVadThresholdsChange: (Float, Float) -> Unit,
    onSilenceHoldChange: (Int) -> Unit,
    onMicVolumeChange: (Float) -> Unit,
    onStereoInputChange: (Boolean) -> Unit,
    onSelectAudioDevice: (String) -> Unit,
    onDismiss: () -> Unit,
    onOpenVoiceEnhancement: (() -> Unit)? = null,
    onOpenUpdates: (() -> Unit)? = null,
    onExportDiagnostics: (() -> Unit)? = null,
    localInputMonitorLevel: Float = 0f,
    localInputMonitorDbfs: Float = -60f,
    localInputMonitorFlow: StateFlow<LocalInputMonitorState>? = null,
    isMuted: Boolean = false,
    onLocalInputMonitorEnabledChange: (Boolean) -> Unit = {},
    activeAuthAccount: ResolvedAccountSummary? = null,
    isAuthSessionLocked: Boolean = false,
    hasRememberedPassword: Boolean = false,
    onOpenAccountAuth: (() -> Unit)? = null,
    onSignOutAccount: (() -> Unit)? = null,
    downlinkAudioStatus: DownlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
    isConnectedToServer: Boolean = false,
    serverSupportsAudioMix: Boolean = false,
    isInVoiceChannel: Boolean = false,
    isActiveChannelE2EE: Boolean = false,
    onDownlinkAudioModeChange: (DownlinkAudioMode) -> Unit = {},
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded
    val currentMonitorToggle by rememberUpdatedState(onLocalInputMonitorEnabledChange)
    var showAccountSignOutConfirm by remember { mutableStateOf(false) }

    // Keep zero-uplink local microphone monitor active only while Preferences sheet is open.
    DisposableEffect(Unit) {
        currentMonitorToggle(true)
        onDispose {
            currentMonitorToggle(false)
        }
    }

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(palette, isExpanded = isExpanded, reducedTransparency = reducedTransparency),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        val scrollState = rememberScrollState()
        Box(modifier = Modifier.fillMaxWidth()) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(scrollState)
                    .padding(horizontal = 16.dp)
                    .padding(bottom = 28.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp),
            ) {
                Text(
                    text = "Input & Audio Settings",
                style = MaterialTheme.typography.titleLarge,
                color = palette.labelPrimary,
                modifier = Modifier.fillMaxWidth(),
                textAlign = TextAlign.Center,
            )

            // Account section (Entrypoint 2 — Apple Preferences Account tab parity)
            if (onOpenAccountAuth != null || onSignOutAccount != null) {
                val isChineseAccount = ReadReceiptPolicy.isChineseLocale()
                val signedInAccount = activeAuthAccount?.takeIf { it.isSignedInAccount }
                SettingsSectionLabel(if (isChineseAccount) "账号" else "Account")
                SettingsGlassGroup {
                    if (signedInAccount != null) {
                        val displayLabel = signedInAccount.preferredDisplayLabel
                        val handleLabel = signedInAccount.preferredHandle
                        Column(verticalArrangement = Arrangement.spacedBy(8.dp)) {
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(10.dp),
                            ) {
                                Icon(
                                    imageVector = Icons.Default.Verified,
                                    contentDescription = null,
                                    tint = palette.accentBlue,
                                    modifier = Modifier.size(20.dp),
                                )
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        text = displayLabel,
                                        style = MaterialTheme.typography.bodyLarge,
                                        color = palette.labelPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    if (handleLabel != null) {
                                        Text(
                                            text = "@$handleLabel",
                                            style = MaterialTheme.typography.labelSmall,
                                            color = palette.labelSecondary,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                            }
                            HorizontalDivider(color = palette.glassBorder)
                            // Technical "User ID" row: the SOLE place raw usr_... is displayed.
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    text = if (isChineseAccount) "用户 ID" else "User ID",
                                    style = MaterialTheme.typography.labelMedium,
                                    color = palette.labelSecondary,
                                )
                                Text(
                                    text = signedInAccount.userId,
                                    style = MaterialTheme.typography.labelSmall.copy(fontFamily = androidx.compose.ui.text.font.FontFamily.Monospace),
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    text = if (isChineseAccount) "显示名称" else "Display Name",
                                    style = MaterialTheme.typography.labelMedium,
                                    color = palette.labelSecondary,
                                )
                                Text(
                                    text = displayLabel,
                                    style = MaterialTheme.typography.labelSmall,
                                    color = palette.labelPrimary,
                                    maxLines = 1,
                                    overflow = TextOverflow.Ellipsis,
                                )
                            }
                            if (handleLabel != null) {
                                Row(
                                    modifier = Modifier.fillMaxWidth(),
                                    horizontalArrangement = Arrangement.SpaceBetween,
                                    verticalAlignment = Alignment.CenterVertically,
                                ) {
                                    Text(
                                        text = if (isChineseAccount) "用户名" else "Username",
                                        style = MaterialTheme.typography.labelMedium,
                                        color = palette.labelSecondary,
                                    )
                                    Text(
                                        text = handleLabel,
                                        style = MaterialTheme.typography.labelSmall,
                                        color = palette.labelPrimary,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                }
                            }
                            Row(
                                modifier = Modifier.fillMaxWidth(),
                                horizontalArrangement = Arrangement.SpaceBetween,
                                verticalAlignment = Alignment.CenterVertically,
                            ) {
                                Text(
                                    text = if (isChineseAccount) "已记住密码" else "Remembered Password",
                                    style = MaterialTheme.typography.labelMedium,
                                    color = palette.labelSecondary,
                                )
                                Text(
                                    text = if (hasRememberedPassword) {
                                        if (isChineseAccount) "已保存至 Keystore" else "Saved in Keystore"
                                    } else {
                                        if (isChineseAccount) "未保存" else "Not saved"
                                    },
                                    style = MaterialTheme.typography.labelSmall,
                                    color = if (hasRememberedPassword) palette.activeGreen else palette.labelSecondary,
                                )
                            }
                            if (onSignOutAccount != null) {
                                HorizontalDivider(color = palette.glassBorder)
                                TextButton(
                                    onClick = { showAccountSignOutConfirm = true },
                                    modifier = Modifier.align(Alignment.End),
                                ) {
                                    Text(
                                        text = if (isChineseAccount) "退出登录并清除凭据" else "Sign Out & Clear Credentials",
                                        color = palette.dangerRed,
                                    )
                                }
                            }
                        }
                    } else if (onOpenAccountAuth != null) {
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable(onClick = onOpenAccountAuth)
                                .padding(vertical = 4.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.SpaceBetween,
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                                modifier = Modifier.weight(1f),
                            ) {
                                Icon(
                                    imageVector = if (isAuthSessionLocked) Icons.Default.Lock else Icons.Default.Login,
                                    contentDescription = null,
                                    tint = if (isAuthSessionLocked) palette.warningOrange else palette.accentBlue,
                                    modifier = Modifier.size(20.dp),
                                )
                                Text(
                                    text = if (isChineseAccount) "登录 / 创建账号" else "Sign In / Create Account",
                                    style = MaterialTheme.typography.bodyLarge,
                                    color = palette.labelPrimary,
                                )
                            }
                            Text(
                                text = if (isAuthSessionLocked) {
                                    if (isChineseAccount) "已锁定" else "Locked"
                                } else {
                                    if (isChineseAccount) "访客" else "Guest"
                                },
                                style = MaterialTheme.typography.labelMedium,
                                color = if (isAuthSessionLocked) palette.warningOrange else palette.labelSecondary,
                            )
                        }
                    }
                }
            }

            // Processing card
            SettingsSectionLabel("Processing")
            SettingsGlassGroup {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        text = "Stereo Input",
                        style = MaterialTheme.typography.bodyLarge,
                        color = palette.labelPrimary,
                    )
                    Switch(
                        checked = audioSettings.stereoInput,
                        onCheckedChange = onStereoInputChange,
                        colors = SwitchDefaults.colors(
                            checkedTrackColor = palette.activeGreen,
                            checkedThumbColor = Color.White,
                        ),
                    )
                }
                HorizontalDivider(color = palette.glassBorder)
                Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
                    Text(
                        text = "Mic Volume: ${(audioSettings.micVolume * 100).roundToInt()}%",
                        style = MaterialTheme.typography.bodyMedium,
                        color = palette.labelPrimary,
                    )
                    Slider(
                        value = audioSettings.micVolume,
                        onValueChange = onMicVolumeChange,
                        valueRange = AudioSettingsState.MIN_MIC_VOLUME..AudioSettingsState.MAX_MIC_VOLUME,
                        colors = SliderDefaults.colors(
                            thumbColor = Color.White,
                            activeTrackColor = palette.accentBlue,
                            inactiveTrackColor = palette.systemGray4,
                        ),
                    )
                }
                if (onOpenVoiceEnhancement != null) {
                    HorizontalDivider(color = palette.glassBorder)
                    Row(Modifier.fillMaxWidth().clickable(onClick = onOpenVoiceEnhancement).padding(vertical = 6.dp), horizontalArrangement = Arrangement.SpaceBetween) {
                        Text("Voice AI & BVC", style = MaterialTheme.typography.bodyLarge, color = palette.labelPrimary)
                        Text("Configure", style = MaterialTheme.typography.labelMedium, color = palette.accentBlue)
                    }
                }
                if (onOpenUpdates != null) {
                    val isChinese = ReadReceiptPolicy.isChineseLocale()
                    HorizontalDivider(color = palette.glassBorder)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable(onClick = onOpenUpdates)
                            .padding(vertical = 6.dp),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = if (isChinese) "更新与关于" else "Updates & About",
                            style = MaterialTheme.typography.bodyLarge,
                            color = palette.labelPrimary,
                        )
                        Text(
                            text = if (isChinese) "检查" else "Check",
                            style = MaterialTheme.typography.labelMedium,
                            color = palette.accentBlue,
                        )
                    }
                }
                if (onExportDiagnostics != null) {
                    val isChinese = ReadReceiptPolicy.isChineseLocale()
                    HorizontalDivider(color = palette.glassBorder)
                    Row(
                        modifier = Modifier
                            .fillMaxWidth()
                            .clickable(onClick = onExportDiagnostics)
                            .padding(vertical = 6.dp),
                        horizontalArrangement = Arrangement.SpaceBetween,
                        verticalAlignment = Alignment.CenterVertically,
                    ) {
                        Text(
                            text = if (isChinese) "导出脱敏诊断包…" else "Export Redacted Diagnostics…",
                            style = MaterialTheme.typography.bodyLarge,
                            color = palette.labelPrimary,
                        )
                        Text(
                            text = if (isChinese) "导出" else "Export",
                            style = MaterialTheme.typography.labelMedium,
                            color = palette.accentBlue,
                        )
                    }
                }
            }

            // Transmission Method selector
            SettingsGlassGroup {
                Text(
                    text = "Transmission Method",
                    style = MaterialTheme.typography.bodyLarge,
                    color = palette.labelPrimary,
                )
                Spacer(modifier = Modifier.height(6.dp))
                NeoSegmentedControl(
                    options = listOf(
                        TransmitMode.VAD to "Voice Activated",
                        TransmitMode.PTT to "Push to Talk",
                    ),
                    selected = transmitMode,
                    onSelect = onTransmitModeChange,
                )
            }

            // Voice Activation Settings card
            SettingsSectionLabel("Voice Activation Settings")
            SettingsGlassGroup {
                NeoSegmentedControl(
                    options = listOf(
                        VadDetectionMode.AMPLITUDE to "Amplitude",
                        VadDetectionMode.SIGNAL_TO_NOISE to "Signal to Noise",
                    ),
                    selected = audioSettings.detectionMode,
                    onSelect = onVadModeChange,
                )
                Spacer(modifier = Modifier.height(6.dp))
                LocalInputMonitorMeterSection(
                    monitorFlow = localInputMonitorFlow,
                    fallbackLevel = localInputMonitorLevel,
                    fallbackDbfs = localInputMonitorDbfs,
                    isMuted = isMuted,
                    lowerThreshold = audioSettings.lowerThreshold,
                    upperThreshold = audioSettings.upperThreshold,
                )
                HorizontalDivider(color = palette.glassBorder)
                Text(
                    text = "Silence Below: ${(audioSettings.lowerThreshold * 100).roundToInt()}%",
                    style = MaterialTheme.typography.bodyMedium,
                    color = palette.labelPrimary,
                )
                Slider(
                    value = audioSettings.lowerThreshold,
                    onValueChange = { onVadThresholdsChange(it, audioSettings.upperThreshold) },
                    valueRange = 0f..1f,
                    colors = SliderDefaults.colors(
                        thumbColor = Color.White,
                        activeTrackColor = palette.accentBlue,
                        inactiveTrackColor = palette.systemGray4,
                    ),
                )
                Text(
                    text = "Speech Above: ${(audioSettings.upperThreshold * 100).roundToInt()}%",
                    style = MaterialTheme.typography.bodyMedium,
                    color = palette.labelPrimary,
                )
                Slider(
                    value = audioSettings.upperThreshold,
                    onValueChange = { onVadThresholdsChange(audioSettings.lowerThreshold, it) },
                    valueRange = 0f..1f,
                    colors = SliderDefaults.colors(
                        thumbColor = Color.White,
                        activeTrackColor = palette.accentBlue,
                        inactiveTrackColor = palette.systemGray4,
                    ),
                )
                Text(
                    text = "Silence Hold: ${audioSettings.silenceHoldMs} ms",
                    style = MaterialTheme.typography.bodyMedium,
                    color = palette.labelPrimary,
                )
                Slider(
                    value = audioSettings.silenceHoldMs.toFloat(),
                    onValueChange = { onSilenceHoldChange(it.roundToInt()) },
                    valueRange = AudioSettingsState.MIN_SILENCE_HOLD_MS.toFloat()..
                        AudioSettingsState.MAX_SILENCE_HOLD_MS.toFloat(),
                    colors = SliderDefaults.colors(
                        thumbColor = Color.White,
                        activeTrackColor = palette.accentBlue,
                        inactiveTrackColor = palette.systemGray4,
                    ),
                )
            }

            // Speakerphone / Audio Output picker
            SettingsSectionLabel("Audio Output / Speakerphone")
            SettingsGlassGroup {
                if (audioDevices.isEmpty()) {
                    Text(
                        text = "Join a voice channel to switch between speakerphone, earpiece, wired headset, or Bluetooth.",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                    )
                } else {
                    audioDevices.forEachIndexed { idx, device ->
                        if (idx > 0) {
                            HorizontalDivider(color = palette.glassBorder)
                        }
                        val isSelected = device.isSelected || device.id == selectedAudioDeviceId
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .clickable { onSelectAudioDevice(device.id) }
                                .padding(vertical = 8.dp),
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(12.dp),
                        ) {
                            Icon(
                                imageVector = when (device.kind) {
                                    AudioDeviceKind.BLUETOOTH -> Icons.Default.Bluetooth
                                    AudioDeviceKind.WIRED_HEADSET -> Icons.Default.Headset
                                    AudioDeviceKind.EARPIECE -> Icons.Default.PhoneInTalk
                                    AudioDeviceKind.SPEAKERPHONE -> Icons.Default.Speaker
                                    AudioDeviceKind.OTHER -> Icons.Default.VolumeUp
                                },
                                contentDescription = null,
                                tint = if (isSelected) palette.accentBlue else palette.labelSecondary,
                                modifier = Modifier.size(20.dp),
                            )
                            Text(
                                text = device.name,
                                style = MaterialTheme.typography.bodyLarge,
                                color = palette.labelPrimary,
                                modifier = Modifier.weight(1f),
                            )
                            if (isSelected) {
                                Icon(
                                    imageVector = Icons.Default.CheckCircle,
                                    contentDescription = "Selected",
                                    tint = palette.accentBlue,
                                    modifier = Modifier.size(20.dp),
                                )
                            }
                        }
                    }
                }
            }

            // Downlink Audio Mode (ADR-0009, docs/ui-reference/server-mixed-audio-splitout/README.md §3.1)
            val isChineseAudioMix = ReadReceiptPolicy.isChineseLocale()
            SettingsSectionLabel(AudioMixCopy.downlinkAudio(isChineseAudioMix))
            DownlinkAudioModeCard(
                preferredMode = audioSettings.downlinkAudioMode,
                downlinkAudioStatus = downlinkAudioStatus,
                isConnectedToServer = isConnectedToServer,
                serverSupportsAudioMix = serverSupportsAudioMix,
                isInVoiceChannel = isInVoiceChannel,
                isE2EEChannel = isActiveChannelE2EE,
                onSelectMode = onDownlinkAudioModeChange,
                isChinese = isChineseAudioMix,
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

    if (showAccountSignOutConfirm && onSignOutAccount != null) {
        val isChineseConfirm = ReadReceiptPolicy.isChineseLocale()
        AlertDialog(
            onDismissRequest = { showAccountSignOutConfirm = false },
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
                        showAccountSignOutConfirm = false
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
                TextButton(onClick = { showAccountSignOutConfirm = false }) {
                    Text(
                        text = if (isChineseConfirm) "取消" else "Cancel",
                        color = palette.labelSecondary,
                    )
                }
            },
        )
    }
}

/**
 * Rounds a raw slider value to `0.01` increments before clamping and snapping near `1.0f`
 * (matching Apple `#707` / `#712`).
 */
internal fun roundAndSnapUserVolume(rawVolume: Float): Float {
    if (!rawVolume.isFinite()) return UserAudioOverride.DEFAULT_VOLUME
    val clamped = rawVolume.coerceIn(UserAudioOverride.MIN_VOLUME, UserAudioOverride.MAX_VOLUME)
    val rounded = (clamped * 100f).roundToInt() / 100f
    return UserAudioOverride.snapVolume(rounded)
}

/**
 * Per-user local audio sheet replicated from `UserAudioSettingsView.swift` (`design-tokens.md` §5):
 * `0%–300%` gain slider with magnetic snap to `100%` within `±0.025`, local mute toggle, and reset.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun UserAudioSheet(
    participant: VoiceParticipant,
    override: UserAudioOverride,
    onVolumeChange: (Float) -> Unit,
    onLocalMuteChange: (Boolean) -> Unit,
    onReset: () -> Unit,
    onDismiss: () -> Unit,
    channels: List<Channel> = emptyList(),
    participantCountsByChannel: Map<String, Int> = emptyMap(),
    canMoveParticipant: Boolean = false,
    canSelectTargetChannel: (Channel) -> Boolean = { it.id != participant.channelId },
    onMoveParticipant: ((Channel) -> Unit)? = null,
    canDirectMessage: Boolean = false,
    onStartDirectMessage: (() -> Unit)? = null,
    isIgnored: Boolean = false,
    onToggleIgnore: (() -> Unit)? = null,
    showDownlinkAudioMixControls: Boolean = false,
    downlinkAudioStatus: DownlinkAudioStatus = DownlinkAudioStatus.DEFAULT_DIRECT,
    preferredDownlinkAudioMode: DownlinkAudioMode = DownlinkAudioMode.Mixed,
    isConnectedToServer: Boolean = false,
    serverSupportsAudioMix: Boolean = false,
    isInVoiceChannel: Boolean = false,
    isActiveChannelE2EE: Boolean = false,
    onToggleSplitTrack: ((Boolean) -> Unit)? = null,
    onSwitchToServerMixed: (() -> Unit)? = null,
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded
    var showMovePicker by remember { mutableStateOf(false) }
    val percent = (override.volume * 100).roundToInt()
    val isSnappedDefault = abs(override.volume - UserAudioOverride.DEFAULT_VOLUME) <= 0.001f

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(palette, isExpanded = isExpanded, reducedTransparency = reducedTransparency),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        val scrollState = rememberScrollState()
        Box(modifier = Modifier.fillMaxWidth()) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(scrollState)
                    .padding(horizontal = 20.dp)
                    .padding(bottom = 28.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(12.dp),
                ) {
                Box(
                    modifier = Modifier
                        .size(44.dp)
                        .clip(CircleShape)
                        .background(palette.userRowTint)
                        .border(1.5.dp, palette.userRowBorder, CircleShape),
                    contentAlignment = Alignment.Center,
                ) {
                    Icon(
                        imageVector = Icons.Default.Person,
                        contentDescription = null,
                        tint = palette.labelPrimary,
                    )
                }
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = participant.displayName,
                        style = MaterialTheme.typography.titleMedium,
                        color = palette.labelPrimary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                    Text(
                        text = participant.id,
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }

            SettingsGlassGroup {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text(
                        text = "Local Volume",
                        style = MaterialTheme.typography.bodyLarge,
                        color = palette.labelPrimary,
                    )
                    Surface(
                        shape = CircleShape,
                        color = if (isSnappedDefault) palette.countBadgeBackground else palette.activeChannelTint,
                    ) {
                        Text(
                            text = if (isSnappedDefault) "100% (Default)" else "$percent%",
                            style = MaterialTheme.typography.labelMedium,
                            color = if (isSnappedDefault) palette.labelSecondary else palette.accentBlue,
                            modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                        )
                    }
                }
                // Tick-free continuous slider (no `steps`); round to 0.01 before 100% snap (#707/#710).
                Slider(
                    value = override.volume,
                    onValueChange = { rawValue ->
                        onVolumeChange(roundAndSnapUserVolume(rawValue))
                    },
                    valueRange = UserAudioOverride.MIN_VOLUME..UserAudioOverride.MAX_VOLUME,
                    colors = SliderDefaults.colors(
                        thumbColor = Color.White,
                        activeTrackColor = palette.accentBlue,
                        inactiveTrackColor = palette.systemGray4,
                    ),
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text("0%", style = MaterialTheme.typography.labelSmall, color = palette.labelTertiary)
                    Text("100%", style = MaterialTheme.typography.labelSmall, color = palette.labelSecondary)
                    Text("300%", style = MaterialTheme.typography.labelSmall, color = palette.labelTertiary)
                }
                HorizontalDivider(color = palette.glassBorder)
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(8.dp),
                    ) {
                        Icon(
                            imageVector = if (override.isLocallyMuted) Icons.Default.VolumeOff else Icons.Default.VolumeUp,
                            contentDescription = null,
                            tint = if (override.isLocallyMuted) palette.dangerRed else palette.labelSecondary,
                            modifier = Modifier.size(20.dp),
                        )
                        Text(
                            text = "Local Mute",
                            style = MaterialTheme.typography.bodyLarge,
                            color = palette.labelPrimary,
                        )
                    }
                    Switch(
                        checked = override.isLocallyMuted,
                        onCheckedChange = onLocalMuteChange,
                        colors = SwitchDefaults.colors(
                            checkedTrackColor = palette.dangerRed,
                            checkedThumbColor = Color.White,
                        ),
                    )
                }
            }

            if (showDownlinkAudioMixControls && onToggleSplitTrack != null) {
                PerUserAudioMixSection(
                    userId = participant.id,
                    override = override,
                    downlinkAudioStatus = downlinkAudioStatus,
                    preferredMode = preferredDownlinkAudioMode,
                    isConnectedToServer = isConnectedToServer,
                    serverSupportsAudioMix = serverSupportsAudioMix,
                    isInVoiceChannel = isInVoiceChannel,
                    isE2EEChannel = isActiveChannelE2EE,
                    onSetManualSplit = onToggleSplitTrack,
                    onSwitchToServerMixed = { onSwitchToServerMixed?.invoke() },
                )
            }

            if (canDirectMessage && onStartDirectMessage != null) {
                OutlinedButton(
                    onClick = {
                        onDismiss()
                        onStartDirectMessage()
                    },
                    shape = glassRoundedShape(14.dp),
                    border = palette.glassBorderStroke(palette.accentBlue.copy(alpha = 0.45f)),
                    colors = ButtonDefaults.outlinedButtonColors(contentColor = palette.accentBlue),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = NeoMumbleTokens.MinTouchTarget)
                        .semantics {
                            contentDescription = "Direct message ${participant.displayName}"
                        },
                ) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.Message,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                    Spacer(modifier = Modifier.width(6.dp))
                    Text(if (ReadReceiptPolicy.isChineseLocale()) "私聊" else "Message")
                }
            }

            if (canDirectMessage && onToggleIgnore != null) {
                OutlinedButton(
                    onClick = onToggleIgnore,
                    shape = glassRoundedShape(14.dp),
                    border = palette.glassBorderStroke(),
                    colors = ButtonDefaults.outlinedButtonColors(
                        contentColor = if (isIgnored) palette.warningOrange else palette.labelSecondary,
                    ),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Icon(
                        imageVector = Icons.Default.Block,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                    Spacer(modifier = Modifier.width(6.dp))
                    Text(
                        if (isIgnored) {
                            if (ReadReceiptPolicy.isChineseLocale()) "取消忽略" else "Unignore"
                        } else {
                            if (ReadReceiptPolicy.isChineseLocale()) "忽略" else "Ignore"
                        },
                    )
                }
            }

            if (canMoveParticipant && onMoveParticipant != null) {
                OutlinedButton(
                    onClick = { showMovePicker = true },
                    shape = glassRoundedShape(14.dp),
                    border = palette.glassBorderStroke(palette.accentBlue.copy(alpha = 0.45f)),
                    colors = ButtonDefaults.outlinedButtonColors(contentColor = palette.accentBlue),
                    modifier = Modifier
                        .fillMaxWidth()
                        .heightIn(min = NeoMumbleTokens.MinTouchTarget)
                        .semantics {
                            contentDescription = "Move ${participant.displayName} to channel"
                        },
                ) {
                    Icon(
                        imageVector = Icons.Default.SwapHoriz,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                    Spacer(modifier = Modifier.width(6.dp))
                    Text("Move to Channel…")
                }
            }

                OutlinedButton(
                    onClick = onReset,
                    enabled = !override.isDefault,
                    shape = glassRoundedShape(14.dp),
                    border = palette.glassBorderStroke(),
                    colors = ButtonDefaults.outlinedButtonColors(contentColor = palette.accentBlue),
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Icon(
                        imageVector = Icons.Default.RestartAlt,
                        contentDescription = null,
                        modifier = Modifier.size(18.dp),
                    )
                    Spacer(modifier = Modifier.width(6.dp))
                    Text("Reset to Defaults")
                }
            }

            MumboScrollEdgeOverlay(
                scrollState = scrollState,
                edgeColor = palette.secondaryBackground,
                hasContent = true,
                modifier = Modifier.matchParentSize(),
            )
        }
    }

    if (showMovePicker && onMoveParticipant != null) {
        MoveParticipantChannelPickerDialog(
            participant = participant,
            channels = channels,
            participantCountsByChannel = participantCountsByChannel,
            canSelectTargetChannel = canSelectTargetChannel,
            onSelectChannel = { target ->
                showMovePicker = false
                onDismiss()
                onMoveParticipant(target)
            },
            onDismiss = { showMovePicker = false },
        )
    }
}

/**
 * Searchable hierarchical channel picker dialog replicating
 * `docs/ui-reference/neomumble-chrome-v3/README.md` §3 (`MoveParticipantChannelPickerSheet`).
 * Mobile touch UI uses this modal picker instead of drag-and-drop.
 */
@Composable
fun MoveParticipantChannelPickerDialog(
    participant: VoiceParticipant,
    channels: List<Channel>,
    participantCountsByChannel: Map<String, Int>,
    canSelectTargetChannel: (Channel) -> Boolean,
    onSelectChannel: (Channel) -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    var filterQuery by remember { mutableStateOf("") }
    val rows = remember(channels, filterQuery) {
        val filtered = filterChannelTree(
            nodes = buildChannelTree(channels),
            query = filterQuery,
            participantTermsByChannel = emptyMap(),
        )
        flattenChannelTree(filtered)
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        containerColor = palette.secondaryBackground,
        title = {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = "Move to Channel",
                    color = palette.labelPrimary,
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    text = participant.displayName,
                    color = palette.labelSecondary,
                    style = MaterialTheme.typography.bodySmall,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        },
        text = {
            Column(
                modifier = Modifier.fillMaxWidth(),
                verticalArrangement = Arrangement.spacedBy(10.dp),
            ) {
                OutlinedTextField(
                    value = filterQuery,
                    onValueChange = { filterQuery = it },
                    leadingIcon = {
                        Icon(
                            imageVector = Icons.Default.Search,
                            contentDescription = null,
                            tint = palette.labelTertiary,
                            modifier = Modifier.size(18.dp),
                        )
                    },
                    trailingIcon = {
                        if (filterQuery.isNotEmpty()) {
                            IconButton(onClick = { filterQuery = "" }) {
                                Icon(
                                    imageVector = Icons.Default.Close,
                                    contentDescription = "Clear filter",
                                    tint = palette.labelTertiary,
                                    modifier = Modifier.size(16.dp),
                                )
                            }
                        }
                    },
                    placeholder = {
                        Text(
                            text = "Filter channels",
                            color = palette.labelTertiary,
                            style = MaterialTheme.typography.bodyMedium,
                        )
                    },
                    singleLine = true,
                    shape = glassCapsuleShape(),
                    colors = OutlinedTextFieldDefaults.colors(
                        focusedContainerColor = palette.systemGray5,
                        unfocusedContainerColor = palette.systemGray5,
                        focusedBorderColor = palette.accentBlue.copy(alpha = 0.55f),
                        unfocusedBorderColor = Color.Transparent,
                        focusedTextColor = palette.labelPrimary,
                        unfocusedTextColor = palette.labelPrimary,
                    ),
                    modifier = Modifier.fillMaxWidth(),
                )

                if (rows.isEmpty()) {
                    Text(
                        text = "No matching channels",
                        color = palette.labelSecondary,
                        style = MaterialTheme.typography.bodyMedium,
                        modifier = Modifier.padding(vertical = 16.dp),
                    )
                } else {
                    val pickerListState = rememberLazyListState()
                    Box(
                        modifier = Modifier
                            .fillMaxWidth()
                            .heightIn(max = 320.dp),
                    ) {
                        LazyColumn(
                            state = pickerListState,
                            modifier = Modifier.fillMaxWidth(),
                            verticalArrangement = Arrangement.spacedBy(4.dp),
                        ) {
                            items(
                                items = rows,
                                key = { it.channel.id },
                                contentType = { ChannelListContentType.MOVE_TARGET_CHANNEL },
                            ) { row ->
                            val channel = row.channel
                            val isCurrent = channel.id == participant.channelId
                            val count = participantCountsByChannel[channel.id] ?: 0
                            val isFull = channel.maxUsers > 0 && count >= channel.maxUsers
                            val isAuthorized = canSelectTargetChannel(channel)
                            val isEnabled = !isCurrent && !isFull && isAuthorized
                            val subtitleText = when {
                                isCurrent -> "Current channel"
                                isFull -> "Full ($count/${channel.maxUsers})"
                                !isAuthorized -> "Move permission required"
                                else -> null
                            }

                            Row(
                                modifier = Modifier
                                    .fillMaxWidth()
                                    .clip(glassRoundedShape(10.dp))
                                    .clickable(enabled = isEnabled) { onSelectChannel(channel) }
                                    .padding(
                                        start = 8.dp + (row.depth * 14).dp,
                                        end = 8.dp,
                                        top = 10.dp,
                                        bottom = 10.dp,
                                    )
                                    .semantics {
                                        contentDescription = if (isEnabled) {
                                            "Move ${participant.displayName} to ${channel.name}"
                                        } else {
                                            "${channel.name}${subtitleText?.let { ", $it" }.orEmpty()}"
                                        }
                                    },
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(8.dp),
                            ) {
                                Icon(
                                    imageVector = Icons.Default.Tag,
                                    contentDescription = null,
                                    tint = when {
                                        isCurrent -> palette.activeGreen
                                        isEnabled -> palette.accentBlue
                                        else -> palette.labelTertiary
                                    },
                                    modifier = Modifier.size(16.dp),
                                )
                                Column(modifier = Modifier.weight(1f)) {
                                    Text(
                                        text = channel.name,
                                        color = if (isEnabled) palette.labelPrimary else palette.labelTertiary,
                                        style = MaterialTheme.typography.bodyMedium,
                                        fontWeight = if (isEnabled) FontWeight.Medium else FontWeight.Normal,
                                        maxLines = 1,
                                        overflow = TextOverflow.Ellipsis,
                                    )
                                    if (subtitleText != null) {
                                        Text(
                                            text = subtitleText,
                                            color = palette.labelSecondary,
                                            style = MaterialTheme.typography.labelSmall,
                                            maxLines = 1,
                                            overflow = TextOverflow.Ellipsis,
                                        )
                                    }
                                }
                                if (channel.hasPassword) {
                                    Icon(
                                        imageVector = Icons.Default.Lock,
                                        contentDescription = "Password protected",
                                        tint = palette.warningOrange,
                                        modifier = Modifier.size(14.dp),
                                    )
                                }
                                if (channel.maxUsers > 0 && !isFull) {
                                    Text(
                                        text = "$count/${channel.maxUsers}",
                                        style = MaterialTheme.typography.labelSmall,
                                        color = palette.labelSecondary,
                                    )
                                }
                            }
                            HorizontalDivider(color = palette.glassBorder.copy(alpha = 0.6f))
                        }
                        }

                        MumboScrollEdgeOverlay(
                            listState = pickerListState,
                            edgeColor = palette.secondaryBackground,
                            hasContent = rows.isNotEmpty(),
                            modifier = Modifier.matchParentSize(),
                        )
                    }
                }
            }
        },
        confirmButton = {},
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("Cancel", color = palette.labelSecondary)
            }
        },
    )
}

/**
 * Masked password prompt shown exclusively on `403 channel_password_required` /
 * `invalid_channel_password`. Clears the entered password immediately on submit or dismiss.
 */
@Composable
fun MoveChannelPasswordDialog(
    prompt: MovePasswordPromptState,
    onSubmit: (String) -> Unit,
    onDismiss: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    var passwordInput by remember(prompt.participant.id, prompt.targetChannel.id, prompt.isRetry) {
        mutableStateOf("")
    }

    AlertDialog(
        onDismissRequest = {
            passwordInput = ""
            onDismiss()
        },
        containerColor = palette.secondaryBackground,
        title = {
            Text(
                text = "Channel Password Required",
                color = palette.labelPrimary,
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
            )
        },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(10.dp)) {
                Text(
                    text = "Enter the password for #${prompt.targetChannel.name} to move ${prompt.participant.displayName}.",
                    color = palette.labelSecondary,
                    style = MaterialTheme.typography.bodySmall,
                )
                OutlinedTextField(
                    value = passwordInput,
                    onValueChange = { passwordInput = it },
                    label = { Text("Password") },
                    singleLine = true,
                    visualTransformation = PasswordVisualTransformation(),
                    keyboardOptions = KeyboardOptions(
                        keyboardType = KeyboardType.Password,
                        imeAction = ImeAction.Done,
                    ),
                    isError = prompt.errorMessage != null,
                    supportingText = prompt.errorMessage?.let { msg ->
                        { Text(msg, color = palette.dangerRed) }
                    },
                    shape = glassRoundedShape(12.dp),
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                enabled = passwordInput.isNotEmpty(),
                onClick = {
                    val submitted = passwordInput
                    passwordInput = ""
                    onSubmit(submitted)
                },
            ) {
                Text("Move", color = palette.accentBlue, fontWeight = FontWeight.SemiBold)
            }
        },
        dismissButton = {
            TextButton(
                onClick = {
                    passwordInput = ""
                    onDismiss()
                },
            ) {
                Text("Cancel", color = palette.labelSecondary)
            }
        },
    )
}

/**
 * WebRTC Connection Stats sheet replicated from `UserStatsView.swift` (`screens-catalog.md` §6).
 * Displays aggregated `MediaQoSSnapshot` metrics without exposing any ICE candidate IPs or secrets.
 */
@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConnectionStatsSheet(
    roomName: String?,
    qos: MediaQoSSnapshot?,
    onDismiss: () -> Unit,
    downlinkAudioStatus: DownlinkAudioStatus? = null,
) {
    val palette = rememberNeoMumblePalette()
    val reducedTransparency = LocalReducedTransparency.current
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val isExpanded = sheetState.currentValue == SheetValue.Expanded ||
        sheetState.targetValue == SheetValue.Expanded

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        shape = mochiSheetShape(),
        containerColor = mochiSheetContainerColor(palette, isExpanded = isExpanded, reducedTransparency = reducedTransparency),
        contentColor = palette.labelPrimary,
        scrimColor = palette.sheetScrim,
    ) {
        val scrollState = rememberScrollState()
        Box(modifier = Modifier.fillMaxWidth()) {
            Column(
                modifier = Modifier
                    .fillMaxWidth()
                    .verticalScroll(scrollState)
                    .padding(horizontal = 20.dp)
                    .padding(bottom = 28.dp),
                verticalArrangement = Arrangement.spacedBy(14.dp),
            ) {
                Row(
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(10.dp),
                ) {
                Icon(
                    imageVector = Icons.Default.NetworkCheck,
                    contentDescription = null,
                    tint = palette.accentBlue,
                )
                Column {
                    Text(
                        text = "Connection Statistics",
                        style = MaterialTheme.typography.titleLarge,
                        color = palette.labelPrimary,
                    )
                    Text(
                        text = roomName ?: "Not connected to a voice channel",
                        style = MaterialTheme.typography.bodySmall,
                        color = palette.labelSecondary,
                    )
                }
            }

            if (qos == null) {
                if (downlinkAudioStatus != null && roomName != null) {
                    SettingsGlassGroup {
                        DownlinkAudioStatsRow(status = downlinkAudioStatus)
                    }
                }
                SettingsGlassGroup {
                    Text(
                        text = "No active WebRTC telemetry snapshot yet. Join a voice channel to inspect live RTT, jitter, packet loss, bitrate, and codec.",
                        style = MaterialTheme.typography.bodyMedium,
                        color = palette.labelSecondary,
                    )
                }
            } else {
                val qualityColor = when (qos.connectionQuality) {
                    MediaConnectionQuality.EXCELLENT,
                    MediaConnectionQuality.GOOD,
                    -> palette.activeGreen
                    MediaConnectionQuality.POOR -> palette.warningOrange
                    MediaConnectionQuality.LOST -> palette.dangerRed
                    MediaConnectionQuality.UNKNOWN -> palette.labelSecondary
                }
                val rttColor = qos.rttMs?.let { NeoMumbleTokens.latencyColor(it, palette) }
                    ?: palette.labelSecondary

                SettingsGlassGroup {
                    if (downlinkAudioStatus != null) {
                        DownlinkAudioStatsRow(status = downlinkAudioStatus)
                        HorizontalDivider(color = palette.glassBorder)
                    }
                    StatsRow("Quality", qos.connectionQuality.name, valueColor = qualityColor)
                    HorizontalDivider(color = palette.glassBorder)
                    StatsRow(
                        label = "RTT (Ping)",
                        value = qos.rttMs?.let { "${it.roundToInt()} ms" } ?: "—",
                        valueColor = rttColor,
                    )
                    HorizontalDivider(color = palette.glassBorder)
                    StatsRow(
                        label = "Jitter",
                        value = qos.jitterMs?.let { String.format(Locale.US, "%.1f ms", it) } ?: "—",
                    )
                    HorizontalDivider(color = palette.glassBorder)
                    StatsRow(
                        label = "Packet Loss",
                        value = qos.packetLossRatio?.let { String.format(Locale.US, "%.2f%%", it * 100.0) } ?: "—",
                    )
                    HorizontalDivider(color = palette.glassBorder)
                    StatsRow(
                        label = "Bitrate",
                        value = qos.bitrateKbps?.let { String.format(Locale.US, "%.1f kbps", it) } ?: "—",
                    )
                    HorizontalDivider(color = palette.glassBorder)
                    StatsRow("Audio Codec", qos.audioCodec ?: "—")
                    HorizontalDivider(color = palette.glassBorder)
                    StatsRow("Transport", qos.transportType.name)
                    HorizontalDivider(color = palette.glassBorder)
                    StatsRow("ICE State", qos.iceState.name)
                    HorizontalDivider(color = palette.glassBorder)
                    StatsRow("Updated", qos.updatedAt, valueColor = palette.labelSecondary)
                }
            }
            }

            MumboScrollEdgeOverlay(
                scrollState = scrollState,
                edgeColor = palette.secondaryBackground,
                hasContent = true,
                modifier = Modifier.matchParentSize(),
            )
        }
    }
}

@Composable
private fun StatsRow(
    label: String,
    value: String,
    valueColor: Color? = null,
) {
    val palette = rememberNeoMumblePalette()
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .padding(vertical = 4.dp),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.bodyMedium,
            color = palette.labelSecondary,
        )
        Text(
            text = value,
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
            color = valueColor ?: palette.labelPrimary,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
    }
}

@Composable
private fun SettingsSectionLabel(text: String) {
    val palette = rememberNeoMumblePalette()
    Text(
        text = text,
        style = MaterialTheme.typography.titleMedium,
        color = palette.labelSecondary,
        modifier = Modifier.padding(start = 6.dp),
    )
}

@Composable
internal fun SettingsGlassGroup(content: @Composable () -> Unit) {
    val palette = rememberNeoMumblePalette()
    val shape = glassRoundedShape(18.dp)
    Surface(
        shape = shape,
        color = palette.glassSurface,
        border = palette.glassBorderStroke(),
        modifier = Modifier
            .fillMaxWidth()
            .neoGlassShadow(palette, shape),
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .padding(horizontal = 16.dp, vertical = 14.dp),
            verticalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            content()
        }
    }
}

@Composable
private fun <T> NeoSegmentedControl(
    options: List<Pair<T, String>>,
    selected: T,
    onSelect: (T) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    Row(
        modifier = Modifier
            .fillMaxWidth()
            .clip(CircleShape)
            .background(palette.systemGray5)
            .padding(3.dp),
        horizontalArrangement = Arrangement.spacedBy(3.dp),
    ) {
        options.forEach { (value, label) ->
            val isSelected = value == selected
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
                    .clickable { onSelect(value) }
                    .padding(vertical = 8.dp, horizontal = 8.dp),
                contentAlignment = Alignment.Center,
            ) {
                Text(
                    text = label,
                    style = MaterialTheme.typography.labelMedium,
                    fontWeight = if (isSelected) FontWeight.SemiBold else FontWeight.Medium,
                    color = palette.labelPrimary,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        }
    }
}
