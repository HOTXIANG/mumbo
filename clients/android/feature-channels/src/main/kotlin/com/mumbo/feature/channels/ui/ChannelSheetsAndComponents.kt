package com.mumbo.feature.channels.ui

import android.graphics.BitmapFactory
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.foundation.Canvas
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.imePadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyRow
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.foundation.lazy.rememberLazyListState
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.text.BasicTextField
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.AddPhotoAlternate
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.Bluetooth
import androidx.compose.material.icons.filled.BrokenImage
import androidx.compose.material.icons.filled.ChatBubble
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.Group
import androidx.compose.material.icons.filled.Headset
import androidx.compose.material.icons.filled.Info
import androidx.compose.material.icons.filled.Mic
import androidx.compose.material.icons.filled.MicOff
import androidx.compose.material.icons.filled.NetworkCheck
import androidx.compose.material.icons.filled.Person
import androidx.compose.material.icons.filled.PhoneInTalk
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.RestartAlt
import androidx.compose.material.icons.filled.Speaker
import androidx.compose.material.icons.filled.VolumeOff
import androidx.compose.material.icons.filled.VolumeUp
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Slider
import androidx.compose.material3.SliderDefaults
import androidx.compose.material3.Surface
import androidx.compose.material3.Switch
import androidx.compose.material3.SwitchDefaults
import androidx.compose.material3.Text
import androidx.compose.material3.rememberModalBottomSheetState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.produceState
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.focus.onFocusChanged
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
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
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.AnnotatedString
import androidx.compose.ui.text.SpanStyle
import androidx.compose.ui.text.buildAnnotatedString
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextDecoration
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.lifecycle.Lifecycle
import androidx.lifecycle.LifecycleEventObserver
import androidx.lifecycle.compose.LocalLifecycleOwner
import com.mumbo.core.mcp.MediaConnectionQuality
import com.mumbo.core.mcp.MediaQoSSnapshot
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.AttachmentUploadLimits
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.voice.AudioDeviceKind
import com.mumbo.core.voice.VoiceAudioDevice
import com.mumbo.core.voice.VoiceParticipant
import com.mumbo.feature.channels.AudioSettingsState
import com.mumbo.feature.channels.ChannelChatMessage
import com.mumbo.feature.channels.ChannelTab
import com.mumbo.feature.channels.FeedbackMessage
import com.mumbo.feature.channels.FeedbackType
import com.mumbo.feature.channels.PendingAttachment
import com.mumbo.feature.channels.PendingAttachmentStatus
import com.mumbo.feature.channels.TransmitMode
import com.mumbo.feature.channels.UserAudioOverride
import com.mumbo.feature.channels.VadDetectionMode
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.Locale
import kotlin.math.abs
import kotlin.math.min
import kotlin.math.roundToInt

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
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val (tint, icon) = when (feedback.type) {
        FeedbackType.Error -> palette.dangerRed to Icons.Default.ErrorOutline
        FeedbackType.Success -> palette.activeGreen to Icons.Default.CheckCircle
        FeedbackType.Info -> palette.accentBlue to Icons.Default.Info
    }
    val shape = glassRoundedShape(NeoMumbleTokens.ToastCornerRadius)

    Surface(
        shape = shape,
        color = palette.glassElevated,
        border = palette.glassBorderStroke(tint.copy(alpha = if (palette.isDark) 0.45f else 0.30f)),
        modifier = modifier
            .widthIn(max = 620.dp)
            .fillMaxWidth()
            .neoGlassShadow(palette, shape),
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
 * `iphone-channels-{light,dark}.png` and `iphone-messages-dark.png`.
 */
@Composable
fun FloatingGlassTabCapsule(
    activeTab: ChannelTab,
    onSelectTab: (ChannelTab) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val capsuleShape = glassCapsuleShape()

    Surface(
        shape = capsuleShape,
        color = palette.glassElevated,
        border = palette.glassBorderStroke(),
        modifier = modifier.neoGlassShadow(palette, capsuleShape, elevation = 6.dp),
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
                onClick = { onSelectTab(ChannelTab.CHANNELS) },
            )
            FloatingTabSegment(
                label = "Messages",
                icon = Icons.Default.ChatBubble,
                selected = activeTab == ChannelTab.MESSAGES,
                onClick = { onSelectTab(ChannelTab.MESSAGES) },
            )
        }
    }
}

@Composable
private fun FloatingTabSegment(
    label: String,
    icon: androidx.compose.ui.graphics.vector.ImageVector,
    selected: Boolean,
    onClick: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val containerColor = if (selected) {
        if (palette.isDark) Color.White.copy(alpha = 0.14f) else Color.Black.copy(alpha = 0.08f)
    } else {
        Color.Transparent
    }
    val contentColor = if (selected) palette.accentBlue else palette.labelPrimary

    Column(
        modifier = Modifier
            .clip(CircleShape)
            .background(containerColor)
            .clickable(onClick = onClick)
            .padding(horizontal = 22.dp, vertical = 6.dp),
        horizontalAlignment = Alignment.CenterHorizontally,
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = label,
            tint = contentColor,
            modifier = Modifier.size(20.dp),
        )
        Text(
            text = label,
            color = contentColor,
            fontSize = 11.sp,
            fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
            maxLines = 1,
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

    val scale by animateFloatAsState(
        targetValue = if (isPressed) NeoMumbleTokens.PttPressedScale else 1f,
        animationSpec = spring(dampingRatio = 0.65f, stiffness = Spring.StiffnessMedium),
        label = "pttScale",
    )

    val bgColor = if (isPressed) palette.pttActive else palette.pttStandby

    Surface(
        shape = CircleShape,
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
)

private enum class ChatBubbleTone {
    OUTGOING,
    INCOMING,
    FRIEND,
    PRIVATE_MESSAGE,
    FAILED,
}

private val CHAT_URL_REGEX = Regex("https?://[^\\s<>()]+")

private fun formatChatBodyWithLinks(
    body: String,
    linkColor: Color,
): AnnotatedString = buildAnnotatedString {
    append(body)
    for (match in CHAT_URL_REGEX.findAll(body)) {
        val raw = match.value.trimEnd('.', ',', ';', ':', '!', '?', ')')
        if (raw.isNotEmpty()) {
            addStyle(
                style = SpanStyle(
                    color = linkColor,
                    textDecoration = TextDecoration.Underline,
                ),
                start = match.range.first,
                end = match.range.first + raw.length,
            )
        }
    }
}

private data class AspectFittedSize(
    val width: Dp,
    val height: Dp,
)

/**
 * Mirrors Apple's `MumboImageAspectSizer`: preserves exact natural aspect ratio inside
 * `[maxWidth, maxHeight]` without upscaling past 1×, guarding against `0`/negative/`NaN`/`Inf`.
 */
private fun computeAspectFittedSize(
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
 * Room chat pane replicated from `docs/ui-reference/chat-liquid-glass-quicklook/README.md`
 * and `screenshots/macos-messages-chat-{light,dark}.png`.
 * Supports continuous rounded Liquid Glass bubbles, centered system-event pills, aspect-ratio-preserving
 * pending tiles (`84×58dp` max) & inline image cards (`280×240dp` max), floating capsule composer
 * without a hard divider, and full-screen gallery preview.
 */
@Composable
fun RoomChatPane(
    channelName: String,
    messages: List<ChannelChatMessage>,
    onSendMessage: (String) -> Unit,
    bottomInsetForTabs: Boolean,
    pendingAttachments: List<PendingAttachment> = emptyList(),
    attachmentMetadataById: Map<String, AttachmentResponse> = emptyMap(),
    onPickImages: () -> Unit = {},
    onRemovePendingAttachment: (String) -> Unit = {},
    onRetryPendingAttachment: (String) -> Unit = {},
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    var draft by remember { mutableStateOf("") }
    var isComposerFocused by remember { mutableStateOf(false) }
    var gallerySelection by remember { mutableStateOf<GallerySelection?>(null) }
    val listState = rememberLazyListState()

    val hasInFlightAttachment = pendingAttachments.any {
        it.status == PendingAttachmentStatus.Compressing ||
            it.status == PendingAttachmentStatus.Uploading
    }
    val hasReadyAttachment = pendingAttachments.any {
        it.status == PendingAttachmentStatus.Ready && !it.attachmentId.isNullOrBlank()
    }
    val canSend = !hasInFlightAttachment && (draft.isNotBlank() || hasReadyAttachment)
    val canPickMore = pendingAttachments.size < AttachmentUploadLimits.MAX_ATTACHMENTS_PER_MESSAGE

    LaunchedEffect(messages.size) {
        if (messages.isNotEmpty()) {
            listState.animateScrollToItem(messages.lastIndex)
        }
    }

    val send = {
        if (canSend) {
            onSendMessage(draft.trim())
            draft = ""
        }
    }

    val listBottomPadding = when {
        bottomInsetForTabs && pendingAttachments.isNotEmpty() -> 212.dp
        bottomInsetForTabs -> 144.dp
        pendingAttachments.isNotEmpty() -> 144.dp
        else -> 76.dp
    }

    Box(
        modifier = modifier
            .fillMaxSize()
            .background(palette.background)
            .imePadding(),
    ) {
        LazyColumn(
            state = listState,
            modifier = Modifier.fillMaxSize(),
            contentPadding = PaddingValues(
                start = 16.dp,
                end = 16.dp,
                top = 12.dp,
                bottom = listBottomPadding,
            ),
            verticalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            itemsIndexed(
                items = messages,
                key = { _, msg -> msg.id },
            ) { index, msg ->
                if (msg.isSystem) {
                    SystemChatPill(message = msg)
                } else {
                    val prev = messages.getOrNull(index - 1)
                    val next = messages.getOrNull(index + 1)
                    val showSenderHeader = prev == null || prev.isSystem || prev.senderId != msg.senderId
                    val showTimestamp = next == null || next.isSystem || next.senderId != msg.senderId ||
                        next.timestampLabel != msg.timestampLabel
                    ChatBubbleGroupItem(
                        message = msg,
                        showSenderHeader = showSenderHeader,
                        showTimestamp = showTimestamp,
                        attachmentMetadataById = attachmentMetadataById,
                        loadAttachmentBytes = loadAttachmentBytes,
                        onOpenGallery = { ids, initialIndex ->
                            if (loadAttachmentBytes != null && ids.isNotEmpty()) {
                                gallerySelection = GallerySelection(ids, initialIndex)
                            }
                        },
                        modifier = Modifier.padding(top = if (showSenderHeader && index > 0) 8.dp else 0.dp),
                    )
                }
            }
        }

        // Floating rounded Liquid Glass composer bar with soft vertical fade (no hard divider)
        Column(
            modifier = Modifier
                .align(Alignment.BottomCenter)
                .fillMaxWidth()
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
            // Pending attachment strip preserving natural aspect ratios (`84×58dp` max, `12dp` radius)
            if (pendingAttachments.isNotEmpty()) {
                LazyRow(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(bottom = 6.dp),
                    contentPadding = PaddingValues(horizontal = 14.dp),
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    items(pendingAttachments, key = { it.localId }) { pending ->
                        PendingAttachmentThumbnail(
                            item = pending,
                            onRemove = { onRemovePendingAttachment(pending.localId) },
                            onRetry = { onRetryPendingAttachment(pending.localId) },
                        )
                    }
                }
            }

            // Floating capsule composer row: [34dp attach] [20dp rounded pill field] [34dp send]
            Row(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(
                        start = 14.dp,
                        end = 14.dp,
                        top = 4.dp,
                        bottom = if (bottomInsetForTabs) 82.dp else 12.dp,
                    ),
                verticalAlignment = Alignment.Bottom,
                horizontalArrangement = Arrangement.spacedBy(8.dp),
            ) {
                Surface(
                    shape = CircleShape,
                    color = palette.glassElevated,
                    border = palette.glassBorderStroke(palette.chatGlassPillBorder),
                    modifier = Modifier
                        .size(NeoMumbleTokens.ChatComposerControlSize)
                        .neoGlassShadow(palette, CircleShape, elevation = 3.dp)
                        .clip(CircleShape)
                        .clickable(enabled = canPickMore, onClick = onPickImages),
                ) {
                    Box(contentAlignment = Alignment.Center) {
                        Icon(
                            imageVector = Icons.Default.AddPhotoAlternate,
                            contentDescription = "Attach image",
                            tint = if (canPickMore) palette.labelPrimary else palette.labelTertiary,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }

                val fieldShape = RoundedCornerShape(NeoMumbleTokens.ChatComposerFieldCornerRadius)
                Surface(
                    shape = fieldShape,
                    color = palette.glassElevated,
                    border = androidx.compose.foundation.BorderStroke(
                        width = if (isComposerFocused) 1.5.dp else 1.dp,
                        color = if (isComposerFocused) {
                            palette.accentBlue.copy(alpha = 0.55f)
                        } else {
                            palette.chatGlassPillBorder
                        },
                    ),
                    modifier = Modifier
                        .weight(1f)
                        .heightIn(min = NeoMumbleTokens.ChatComposerControlSize)
                        .neoGlassShadow(palette, fieldShape, elevation = 3.dp),
                ) {
                    Box(
                        contentAlignment = Alignment.CenterStart,
                        modifier = Modifier.padding(horizontal = 14.dp, vertical = 8.dp),
                    ) {
                        if (draft.isEmpty()) {
                            Text(
                                text = "Message #$channelName",
                                style = MaterialTheme.typography.bodyMedium,
                                color = palette.labelTertiary,
                                maxLines = 1,
                                overflow = TextOverflow.Ellipsis,
                            )
                        }
                        BasicTextField(
                            value = draft,
                            onValueChange = { draft = it },
                            textStyle = MaterialTheme.typography.bodyMedium.copy(
                                color = palette.labelPrimary,
                            ),
                            cursorBrush = SolidColor(palette.accentBlue),
                            maxLines = 5,
                            keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                            keyboardActions = KeyboardActions(onSend = { send() }),
                            modifier = Modifier
                                .fillMaxWidth()
                                .onFocusChanged { isComposerFocused = it.isFocused },
                        )
                    }
                }

                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .size(NeoMumbleTokens.ChatComposerControlSize)
                        .then(
                            if (canSend) {
                                Modifier
                                    .shadow(
                                        elevation = 4.dp,
                                        shape = CircleShape,
                                        ambientColor = palette.chatBubbleOutgoingEnd.copy(alpha = 0.35f),
                                        spotColor = palette.chatBubbleOutgoingEnd.copy(alpha = 0.35f),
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
                        modifier = Modifier.size(16.dp),
                    )
                }
            }
        }
    }

    val activeGallery = gallerySelection
    if (activeGallery != null && loadAttachmentBytes != null) {
        FullScreenImageGalleryDialog(
            attachmentIds = activeGallery.attachmentIds,
            initialIndex = activeGallery.initialIndex,
            metadataById = attachmentMetadataById,
            loadAttachmentBytes = loadAttachmentBytes,
            onDismiss = { gallerySelection = null },
        )
    }
}

@Composable
private fun PendingAttachmentThumbnail(
    item: PendingAttachment,
    onRemove: () -> Unit,
    onRetry: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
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
        fallbackWidth = 58.dp,
        fallbackHeight = 58.dp,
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
            .widthIn(min = NeoMumbleTokens.MinTouchTarget, max = NeoMumbleTokens.ChatPendingTileMaxWidth)
            .heightIn(min = NeoMumbleTokens.MinTouchTarget, max = NeoMumbleTokens.ChatPendingTileMaxHeight),
    ) {
        Box(
            modifier = Modifier
                .size(width = tileWidth, height = tileHeight)
                .align(Alignment.Center)
                .clip(shape)
                .background(palette.clearGlassSurface)
                .border(width = 1.dp, color = borderColor, shape = shape),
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
                .padding(2.dp)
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
private fun InlineAttachmentCard(
    attachmentId: String,
    metadata: AttachmentResponse?,
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    onTap: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = RoundedCornerShape(NeoMumbleTokens.ChatImageCornerRadius)
    var bitmap by remember(attachmentId) { mutableStateOf<ImageBitmap?>(null) }
    var isLoading by remember(attachmentId) { mutableStateOf(false) }
    var didFail by remember(attachmentId) { mutableStateOf(false) }
    var reloadNonce by remember(attachmentId) { mutableIntStateOf(0) }

    LaunchedEffect(attachmentId, reloadNonce, loadAttachmentBytes) {
        if (loadAttachmentBytes == null) {
            didFail = true
            return@LaunchedEffect
        }
        isLoading = true
        didFail = false
        try {
            val bytes = loadAttachmentBytes(attachmentId, AttachmentVariant.THUMB)
            val decoded = withContext(Dispatchers.Default) {
                BitmapFactory.decodeByteArray(bytes, 0, bytes.size)?.asImageBitmap()
            }
            if (decoded != null) {
                bitmap = decoded
            } else {
                didFail = true
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Throwable) {
            didFail = true
        } finally {
            isLoading = false
        }
    }

    val loadedBitmap = bitmap
    val sourceW = when {
        metadata != null && metadata.width > 0 -> metadata.width.toFloat()
        loadedBitmap != null -> loadedBitmap.width.toFloat()
        else -> 0f
    }
    val sourceH = when {
        metadata != null && metadata.height > 0 -> metadata.height.toFloat()
        loadedBitmap != null -> loadedBitmap.height.toFloat()
        else -> 0f
    }
    val fitted = computeAspectFittedSize(
        sourceWidth = sourceW,
        sourceHeight = sourceH,
        maxWidth = NeoMumbleTokens.ChatImageMaxWidth,
        maxHeight = NeoMumbleTokens.ChatImageMaxHeight,
        fallbackWidth = 180.dp,
        fallbackHeight = 135.dp,
    )

    val cardWidth = fitted.width.coerceIn(
        NeoMumbleTokens.MinTouchTarget,
        NeoMumbleTokens.ChatImageMaxWidth,
    )
    val cardHeight = fitted.height.coerceIn(
        NeoMumbleTokens.MinTouchTarget,
        NeoMumbleTokens.ChatImageMaxHeight,
    )

    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .size(width = cardWidth, height = cardHeight)
            .neoGlassShadow(palette, shape, elevation = 3.dp)
            .clip(shape)
            .background(palette.clearGlassSurface)
            .border(
                width = 1.dp,
                color = palette.labelPrimary.copy(alpha = 0.10f),
                shape = shape,
            )
            .clickable {
                if (didFail) {
                    reloadNonce += 1
                } else {
                    onTap()
                }
            }
            .semantics {
                contentDescription = if (didFail) {
                    "Failed to load image attachment, tap to retry"
                } else {
                    "Image attachment, tap to open full-screen gallery"
                }
            },
    ) {
        val loaded = bitmap
        when {
            loaded != null -> {
                Image(
                    bitmap = loaded,
                    contentDescription = "Image attachment",
                    contentScale = ContentScale.Fit,
                    modifier = Modifier.fillMaxSize(),
                )
            }

            didFail -> {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.BrokenImage,
                        contentDescription = null,
                        tint = palette.labelSecondary,
                        modifier = Modifier.size(24.dp),
                    )
                    Text(
                        text = "Failed to load",
                        fontSize = 11.sp,
                        color = palette.labelSecondary,
                    )
                }
            }

            isLoading -> {
                CircularProgressIndicator(
                    color = palette.labelSecondary,
                    strokeWidth = 2.dp,
                    modifier = Modifier.size(22.dp),
                )
            }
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

@Composable
private fun ChatBubbleGroupItem(
    message: ChannelChatMessage,
    showSenderHeader: Boolean,
    showTimestamp: Boolean,
    attachmentMetadataById: Map<String, AttachmentResponse>,
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    onOpenGallery: (attachmentIds: List<String>, initialIndex: Int) -> Unit,
    modifier: Modifier = Modifier,
    tone: ChatBubbleTone = if (message.isLocal) ChatBubbleTone.OUTGOING else ChatBubbleTone.INCOMING,
) {
    val palette = rememberNeoMumblePalette()
    val alignment = if (message.isLocal) Alignment.End else Alignment.Start
    val bubbleShape = RoundedCornerShape(NeoMumbleTokens.ChatBubbleCornerRadius)
    val isOutgoingRegular = tone == ChatBubbleTone.OUTGOING
    val textColor = if (isOutgoingRegular) Color.White else palette.labelPrimary
    val linkColor = if (isOutgoingRegular) Color.White else palette.accentBlue
    val formattedBody = remember(message.body, linkColor) {
        formatChatBodyWithLinks(message.body, linkColor)
    }

    val bubbleModifier = when (tone) {
        ChatBubbleTone.OUTGOING -> Modifier
            .shadow(
                elevation = 3.dp,
                shape = bubbleShape,
                ambientColor = palette.chatBubbleOutgoingEnd.copy(alpha = 0.25f),
                spotColor = palette.chatBubbleOutgoingEnd.copy(alpha = 0.25f),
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
                color = palette.chatBubbleOutgoingBorder,
                shape = bubbleShape,
            )

        ChatBubbleTone.INCOMING -> Modifier
            .neoGlassShadow(palette, bubbleShape, elevation = 2.dp)
            .clip(bubbleShape)
            .background(palette.chatBubbleIncomingGlass)
            .border(
                width = 1.dp,
                color = palette.chatBubbleIncomingBorder,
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

    Column(
        modifier = modifier
            .fillMaxWidth()
            .padding(
                start = if (message.isLocal) NeoMumbleTokens.ChatOppositeBubbleMinSpacer else 0.dp,
                end = if (message.isLocal) 0.dp else NeoMumbleTokens.ChatOppositeBubbleMinSpacer,
            ),
        horizontalAlignment = alignment,
    ) {
        if (showSenderHeader) {
            Surface(
                shape = CircleShape,
                color = palette.chatGlassPillBackground,
                border = palette.glassBorderStroke(palette.chatGlassPillBorder),
                modifier = Modifier
                    .padding(bottom = 4.dp, top = 2.dp)
                    .neoGlassShadow(palette, CircleShape, elevation = 2.dp),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (message.isLocal) {
                        Text(
                            text = message.timestampLabel,
                            fontSize = 10.sp,
                            color = palette.labelTertiary,
                            style = MaterialTheme.typography.labelSmall.copy(
                                fontFeatureSettings = "tnum",
                            ),
                        )
                        Text(
                            text = message.senderName,
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
                        )
                    }
                    Box(
                        modifier = Modifier
                            .size(18.dp)
                            .clip(CircleShape)
                            .background(
                                if (message.isLocal) palette.accentBlue else palette.systemGray3,
                            ),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = Icons.Default.Person,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(12.dp),
                        )
                    }
                    if (!message.isLocal) {
                        Text(
                            text = message.senderName,
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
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
        if (message.body.isNotBlank()) {
            Box(
                modifier = bubbleModifier,
            ) {
                Text(
                    text = formattedBody,
                    color = textColor,
                    style = MaterialTheme.typography.bodyLarge,
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 9.dp),
                )
            }
        }
        if (message.attachmentIds.isNotEmpty()) {
            Column(
                horizontalAlignment = alignment,
                verticalArrangement = Arrangement.spacedBy(6.dp),
                modifier = Modifier.padding(top = if (message.body.isNotBlank()) 6.dp else 0.dp),
            ) {
                message.attachmentIds.forEachIndexed { index, attachmentId ->
                    InlineAttachmentCard(
                        attachmentId = attachmentId,
                        metadata = attachmentMetadataById[attachmentId],
                        loadAttachmentBytes = loadAttachmentBytes,
                        onTap = { onOpenGallery(message.attachmentIds, index) },
                    )
                }
            }
        }
        if (showTimestamp && !showSenderHeader) {
            Text(
                text = message.timestampLabel,
                fontSize = 11.sp,
                color = palette.labelTertiary,
                style = MaterialTheme.typography.labelSmall.copy(
                    fontFeatureSettings = "tnum",
                ),
                modifier = Modifier.padding(top = 2.dp, start = 6.dp, end = 6.dp),
            )
        }
    }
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
) {
    val palette = rememberNeoMumblePalette()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = palette.secondaryBackground,
        contentColor = palette.labelPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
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
                Text(
                    text = "Input Level (Preview)",
                    style = MaterialTheme.typography.bodySmall,
                    color = palette.labelSecondary,
                )
                // Offline-safe static preview needle centered inside the hysteresis band
                VadAudioMeter(
                    level = ((audioSettings.lowerThreshold + audioSettings.upperThreshold) / 2f) * 0.72f,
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
        }
    }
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
) {
    val palette = rememberNeoMumblePalette()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)
    val percent = (override.volume * 100).roundToInt()
    val isSnappedDefault = abs(override.volume - UserAudioOverride.DEFAULT_VOLUME) <= 0.001f

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = palette.secondaryBackground,
        contentColor = palette.labelPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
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
                Slider(
                    value = override.volume,
                    onValueChange = onVolumeChange,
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
    }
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
) {
    val palette = rememberNeoMumblePalette()
    val sheetState = rememberModalBottomSheetState(skipPartiallyExpanded = true)

    ModalBottomSheet(
        onDismissRequest = onDismiss,
        sheetState = sheetState,
        containerColor = palette.secondaryBackground,
        contentColor = palette.labelPrimary,
    ) {
        Column(
            modifier = Modifier
                .fillMaxWidth()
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
private fun SettingsGlassGroup(content: @Composable () -> Unit) {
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
