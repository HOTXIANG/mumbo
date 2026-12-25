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
import androidx.compose.foundation.text.KeyboardActions
import androidx.compose.foundation.text.KeyboardOptions
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Send
import androidx.compose.material.icons.filled.AddPhotoAlternate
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
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.OutlinedTextFieldDefaults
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
import androidx.compose.ui.geometry.CornerRadius
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Size
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.input.ImeAction
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.text.style.TextOverflow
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

/**
 * Room chat pane replicated from `docs/ui-reference/neomumble/screenshots/iphone-messages-dark.png`
 * and `docs/ui-reference/neomumble/README.md` §9 (`macos-messages-chat-{light,dark}.png`).
 * Supports sticky sender header pills, grouped outgoing blue bubbles, centered system event pills,
 * pending attachment strip (`56×56dp`), inline thumbnail cards (`220×150dp`), and full-screen gallery.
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

    Column(
        modifier = modifier
            .fillMaxSize()
            .background(palette.background)
            .imePadding(),
    ) {
        LazyColumn(
            state = listState,
            modifier = Modifier
                .weight(1f)
                .fillMaxWidth(),
            contentPadding = PaddingValues(horizontal = 16.dp, vertical = 12.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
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
                        loadAttachmentBytes = loadAttachmentBytes,
                        onOpenGallery = { ids, initialIndex ->
                            if (loadAttachmentBytes != null && ids.isNotEmpty()) {
                                gallerySelection = GallerySelection(ids, initialIndex)
                            }
                        },
                    )
                }
            }
        }

        // Pending attachment thumbnail strip (`56.dp × 56.dp`, `RoundedCornerShape(8.dp)`)
        if (pendingAttachments.isNotEmpty()) {
            LazyRow(
                modifier = Modifier
                    .fillMaxWidth()
                    .padding(top = 6.dp),
                contentPadding = PaddingValues(horizontal = 16.dp),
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

        // Composer row matching NeoMumble iOS message bar
        Row(
            modifier = Modifier
                .fillMaxWidth()
                .padding(
                    start = 12.dp,
                    end = 16.dp,
                    top = 8.dp,
                    bottom = if (bottomInsetForTabs) 82.dp else 14.dp,
                ),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(8.dp),
        ) {
            Surface(
                shape = CircleShape,
                color = palette.glassSurface,
                border = palette.glassBorderStroke(),
                modifier = Modifier
                    .size(40.dp)
                    .clickable(enabled = canPickMore, onClick = onPickImages),
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        imageVector = Icons.Default.AddPhotoAlternate,
                        contentDescription = "Attach image",
                        tint = if (canPickMore) palette.labelPrimary else palette.labelTertiary,
                        modifier = Modifier.size(20.dp),
                    )
                }
            }
            OutlinedTextField(
                value = draft,
                onValueChange = { draft = it },
                placeholder = {
                    Text(
                        text = "Message #$channelName...",
                        color = palette.labelTertiary,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                },
                singleLine = true,
                shape = CircleShape,
                colors = OutlinedTextFieldDefaults.colors(
                    focusedContainerColor = palette.glassSurface,
                    unfocusedContainerColor = palette.glassSurface,
                    focusedBorderColor = palette.accentBlue.copy(alpha = 0.6f),
                    unfocusedBorderColor = palette.glassBorder,
                    focusedTextColor = palette.labelPrimary,
                    unfocusedTextColor = palette.labelPrimary,
                ),
                keyboardOptions = KeyboardOptions(imeAction = ImeAction.Send),
                keyboardActions = KeyboardActions(onSend = { send() }),
                modifier = Modifier.weight(1f),
            )
            Surface(
                shape = CircleShape,
                color = if (canSend) palette.accentBlue else palette.glassElevated,
                border = palette.glassBorderStroke(),
                modifier = Modifier
                    .size(44.dp)
                    .clickable(enabled = canSend, onClick = send),
            ) {
                Box(contentAlignment = Alignment.Center) {
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.Send,
                        contentDescription = "Send message",
                        tint = if (canSend) Color.White else palette.labelTertiary,
                        modifier = Modifier.size(18.dp),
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
    val shape = RoundedCornerShape(8.dp)
    val borderColor = if (item.status == PendingAttachmentStatus.Failed) {
        palette.dangerRed
    } else {
        palette.glassBorder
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

    Box(modifier = Modifier.size(56.dp)) {
        Box(
            modifier = Modifier
                .fillMaxSize()
                .clip(shape)
                .background(palette.systemGray5)
                .border(width = 1.dp, color = borderColor, shape = shape),
            contentAlignment = Alignment.Center,
        ) {
            previewBitmap?.let { bitmap ->
                Image(
                    bitmap = bitmap,
                    contentDescription = item.displayName,
                    contentScale = ContentScale.Crop,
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
                            modifier = Modifier.size(20.dp),
                        )
                    }
                }

                PendingAttachmentStatus.Failed -> {
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .background(palette.dangerRed.copy(alpha = 0.65f))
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
                            modifier = Modifier.size(20.dp),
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
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    onTap: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val shape = RoundedCornerShape(12.dp)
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

    Box(
        contentAlignment = Alignment.Center,
        modifier = Modifier
            .size(width = 220.dp, height = 150.dp)
            .clip(shape)
            .background(palette.systemGray5)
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
                    contentScale = ContentScale.Crop,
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
            shape = glassRoundedShape(14.dp),
            color = palette.glassSurface,
            border = palette.glassBorderStroke(),
        ) {
            Row(
                modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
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
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    onOpenGallery: (attachmentIds: List<String>, initialIndex: Int) -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val alignment = if (message.isLocal) Alignment.End else Alignment.Start
    val bubbleColor = if (message.isLocal) palette.chatBubbleOutgoing else palette.chatBubbleIncoming
    val textColor = if (message.isLocal) Color.White else palette.labelPrimary

    Column(
        modifier = Modifier.fillMaxWidth(),
        horizontalAlignment = alignment,
    ) {
        if (showSenderHeader) {
            Surface(
                shape = CircleShape,
                color = palette.glassSurface,
                border = palette.glassBorderStroke(),
                modifier = Modifier.padding(bottom = 4.dp, top = 4.dp),
            ) {
                Row(
                    modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    if (message.isLocal) {
                        Text(
                            text = message.senderName,
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
                        )
                    }
                    Box(
                        modifier = Modifier
                            .size(20.dp)
                            .clip(CircleShape)
                            .background(palette.systemGray3),
                        contentAlignment = Alignment.Center,
                    ) {
                        Icon(
                            imageVector = Icons.Default.Person,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(13.dp),
                        )
                    }
                    if (!message.isLocal) {
                        Text(
                            text = message.senderName,
                            style = MaterialTheme.typography.labelSmall,
                            fontWeight = FontWeight.SemiBold,
                            color = palette.labelPrimary,
                        )
                    }
                }
            }
        }
        if (message.body.isNotBlank()) {
            Surface(
                shape = RoundedCornerShape(18.dp),
                color = bubbleColor,
                modifier = Modifier.widthIn(max = 300.dp),
            ) {
                Text(
                    text = message.body,
                    color = textColor,
                    style = MaterialTheme.typography.bodyLarge,
                    modifier = Modifier.padding(horizontal = 14.dp, vertical = 10.dp),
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
                        loadAttachmentBytes = loadAttachmentBytes,
                        onTap = { onOpenGallery(message.attachmentIds, index) },
                    )
                }
            }
        }
        if (showTimestamp) {
            Text(
                text = message.timestampLabel,
                fontSize = 11.sp,
                color = palette.labelTertiary,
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
