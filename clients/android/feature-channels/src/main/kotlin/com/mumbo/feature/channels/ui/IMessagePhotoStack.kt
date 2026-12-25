package com.mumbo.feature.channels.ui

import android.graphics.BitmapFactory
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateDpAsState
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.togetherWith
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.positionChange
import com.mumbo.feature.channels.PhotoStackGestureAxis
import com.mumbo.feature.channels.ReadReceiptPolicy
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.BrokenImage
import androidx.compose.material.icons.filled.GridView
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.zIndex
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.AttachmentVariant
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlin.math.abs

private enum class PhotoStackDisplayMode {
    STACK,
    GRID,
}

/**
 * Replicates Apple's `IMessagePhotoStackView` (`docs/ui-reference/imessage-chat/README.md` §4):
 * - Single image: frameless aspect-fitted card (`280×240.dp` max, `16.dp` radius, `0.75.dp` inner border).
 * - `2+` images: defaults to a fanned deck (up to 4 layers, `±3°–6°` alternating tilt, depth shadow,
 *   dark-frosted `1 / N` badge, horizontal swipe card cycling, one-click Stack/Grid toggle).
 * - Captures tapped thumbnail/card `boundsInRoot()` for shared-transition launch of [FullScreenImageGalleryDialog].
 */
@Composable
fun IMessagePhotoStack(
    attachmentIds: List<String>,
    metadataById: Map<String, AttachmentResponse>,
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    reducedMotion: Boolean,
    isOutgoing: Boolean,
    onOpenGallery: (attachmentIds: List<String>, initialIndex: Int, originBounds: Rect?) -> Unit,
    onDragActiveChange: (Boolean) -> Unit = {},
    onInteractionLockChange: (Boolean) -> Unit = {},
    onStackBoundsChanged: (Rect?) -> Unit = {},
    onPrefetchOriginal: (suspend (attachmentId: String) -> ByteArray?)? = null,
    modifier: Modifier = Modifier,
) {
    if (attachmentIds.isEmpty()) return

    if (attachmentIds.size == 1) {
        SingleFramelessPhotoCard(
            attachmentId = attachmentIds.first(),
            metadata = metadataById[attachmentIds.first()],
            loadAttachmentBytes = loadAttachmentBytes,
            onPrefetchOriginal = onPrefetchOriginal,
            onOpen = { bounds -> onOpenGallery(attachmentIds, 0, bounds) },
            modifier = modifier,
        )
        return
    }

    val palette = rememberNeoMumblePalette()
    val haptics = LocalHapticFeedback.current
    val density = LocalDensity.current
    val coroutineScope = rememberCoroutineScope()

    var mode by remember(attachmentIds) { mutableStateOf(PhotoStackDisplayMode.STACK) }
    var activeIndex by remember { mutableIntStateOf(0) }
    val safeIndex = IMessageChatPresentation.clampStackIndex(activeIndex, attachmentIds.size)

    // Guard against shrinking attachment lists after composition.
    LaunchedEffect(attachmentIds.size) {
        val clamped = IMessageChatPresentation.clampStackIndex(activeIndex, attachmentIds.size)
        if (clamped != activeIndex) {
            activeIndex = clamped
        }
    }

    val dragOffsetX = remember { Animatable(0f) }
    val swipeThresholdPx = with(density) { NeoMumbleTokens.IMessageStackSwipeThreshold.toPx() }
    var frontCardBounds by remember { mutableStateOf<Rect?>(null) }

    val cycleBy: (Int) -> Unit = { delta ->
        if (attachmentIds.size > 1) {
            activeIndex = IMessageChatPresentation.cycleStackIndex(
                currentIndex = safeIndex,
                delta = delta,
                count = attachmentIds.size,
            )
            haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
        }
    }

    val toggleMode: () -> Unit = {
        mode = if (mode == PhotoStackDisplayMode.STACK) {
            PhotoStackDisplayMode.GRID
        } else {
            PhotoStackDisplayMode.STACK
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            onDragActiveChange(false)
            onInteractionLockChange(false)
            onStackBoundsChanged(null)
        }
    }

    AnimatedContent(
        targetState = mode,
        transitionSpec = {
            if (reducedMotion) {
                fadeIn(tween(150)) togetherWith fadeOut(tween(150))
            } else {
                (fadeIn(spring(dampingRatio = 0.84f, stiffness = Spring.StiffnessMediumLow)) +
                    scaleIn(
                        initialScale = 0.94f,
                        animationSpec = spring(dampingRatio = 0.84f, stiffness = Spring.StiffnessMediumLow),
                    )) togetherWith
                    (fadeOut(tween(120)) + scaleOut(targetScale = 0.96f, animationSpec = tween(120)))
            }
        },
        label = "photoStackMode",
        modifier = modifier.semantics {
            contentDescription = "Photo stack, ${attachmentIds.size} images, showing ${safeIndex + 1} of ${attachmentIds.size}"
            customActions = listOf(
                CustomAccessibilityAction("Next photo") {
                    cycleBy(1)
                    true
                },
                CustomAccessibilityAction("Previous photo") {
                    cycleBy(-1)
                    true
                },
                CustomAccessibilityAction(
                    if (mode == PhotoStackDisplayMode.STACK) "Switch to grid view" else "Switch to stack view",
                ) {
                    toggleMode()
                    true
                },
                CustomAccessibilityAction("Open in viewer") {
                    onOpenGallery(attachmentIds, safeIndex, frontCardBounds)
                    true
                },
            )
        },
    ) { targetMode ->
        when (targetMode) {
            PhotoStackDisplayMode.STACK -> {
                val orderedLayers = IMessageChatPresentation.orderedStackLayers(
                    count = attachmentIds.size,
                    activeIndex = safeIndex,
                    maxLayers = NeoMumbleTokens.IMessageStackMaxLayers,
                )
                val deckShape = RoundedCornerShape(NeoMumbleTokens.IMessageStackCornerRadius)

                // Outer padding leaves 18dp horizontal / 10dp vertical bleed room for fanned tilt.
                Box(
                    contentAlignment = Alignment.Center,
                    modifier = Modifier
                        .padding(horizontal = 18.dp, vertical = 10.dp)
                        .size(
                            width = NeoMumbleTokens.IMessageStackCardMaxWidth,
                            height = NeoMumbleTokens.IMessageStackCardMaxHeight,
                        )
                        .onGloballyPositioned { coords ->
                            if (coords.isAttached) {
                                onStackBoundsChanged(coords.boundsInRoot())
                            }
                        },
                ) {
                    orderedLayers.forEach { (layerDepth, attachmentIndex) ->
                        val id = attachmentIds.getOrNull(attachmentIndex) ?: return@forEach
                        val isFront = layerDepth == 0
                        val targetAngle = IMessageChatPresentation.stackFanAngleDegrees(layerDepth, reducedMotion)
                        val (targetOffsetX, targetOffsetY) = IMessageChatPresentation.stackLayerOffsetDp(
                            layerIndex = layerDepth,
                            reducedMotion = reducedMotion,
                        )
                        val targetScale = IMessageChatPresentation.stackLayerScale(layerDepth)

                        key(id, attachmentIndex) {
                            val animAngle by animateFloatAsState(
                                targetValue = targetAngle,
                                animationSpec = if (reducedMotion) {
                                    tween(150)
                                } else {
                                    spring(dampingRatio = 0.82f, stiffness = Spring.StiffnessMediumLow)
                                },
                                label = "stackAngle",
                            )
                            val animOffsetX by animateDpAsState(
                                targetValue = targetOffsetX.dp,
                                animationSpec = if (reducedMotion) {
                                    tween(150)
                                } else {
                                    spring(dampingRatio = 0.82f, stiffness = Spring.StiffnessMediumLow)
                                },
                                label = "stackOffsetX",
                            )
                            val animOffsetY by animateDpAsState(
                                targetValue = targetOffsetY.dp,
                                animationSpec = if (reducedMotion) {
                                    tween(150)
                                } else {
                                    spring(dampingRatio = 0.82f, stiffness = Spring.StiffnessMediumLow)
                                },
                                label = "stackOffsetY",
                            )
                            val animScale by animateFloatAsState(
                                targetValue = targetScale,
                                animationSpec = if (reducedMotion) {
                                    tween(150)
                                } else {
                                    spring(dampingRatio = 0.82f, stiffness = Spring.StiffnessMediumLow)
                                },
                                label = "stackScale",
                            )

                            Box(
                                modifier = Modifier
                                    .fillMaxSize()
                                    .zIndex((NeoMumbleTokens.IMessageStackMaxLayers - layerDepth).toFloat())
                                    .offset(x = animOffsetX, y = animOffsetY)
                                    .graphicsLayer {
                                        val extraDrag = if (isFront && !reducedMotion) dragOffsetX.value else 0f
                                        translationX = extraDrag
                                        rotationZ = animAngle + (extraDrag / 32f).coerceIn(-8f, 8f)
                                        scaleX = animScale
                                        scaleY = animScale
                                    }
                                    .then(
                                        if (isFront) {
                                            Modifier.onGloballyPositioned { coords ->
                                                if (coords.isAttached) {
                                                    frontCardBounds = coords.boundsInRoot()
                                                }
                                            }
                                        } else {
                                            Modifier
                                        },
                                    )
                                    .shadow(
                                        elevation = if (isFront) 10.dp else 5.dp,
                                        shape = deckShape,
                                        ambientColor = palette.imessagePhotoStackShadow,
                                        spotColor = palette.imessagePhotoStackShadow,
                                    )
                                    .clip(deckShape)
                                    .background(palette.clearGlassSurface)
                                    .border(
                                        width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                        color = palette.imessageSingleImageBorder,
                                        shape = deckShape,
                                    )
                                    .then(
                                        if (isFront) {
                                            Modifier
                                                .pointerInput(attachmentIds.size, safeIndex, reducedMotion) {
                                                    val touchSlop = viewConfiguration.touchSlop
                                                    awaitEachGesture {
                                                        awaitFirstDown(
                                                            requireUnconsumed = false,
                                                            pass = PointerEventPass.Initial,
                                                        )
                                                        onInteractionLockChange(true)
                                                        var lockAxis = PhotoStackGestureAxis.UNDECIDED
                                                        var totalDx = 0f
                                                        var totalDy = 0f
                                                        var dragging = false
                                                        try {
                                                            while (true) {
                                                                val event = awaitPointerEvent(pass = PointerEventPass.Initial)
                                                                val change = event.changes.firstOrNull() ?: break
                                                                if (!change.pressed) break
                                                                val delta = change.positionChange()
                                                                totalDx += delta.x
                                                                totalDy += delta.y

                                                                if (lockAxis == PhotoStackGestureAxis.UNDECIDED) {
                                                                    lockAxis = ReadReceiptPolicy.resolvePhotoStackGestureLock(
                                                                        totalDx = totalDx,
                                                                        totalDy = totalDy,
                                                                        touchSlopPx = touchSlop,
                                                                    )
                                                                    if (lockAxis == PhotoStackGestureAxis.HORIZONTAL) {
                                                                        dragging = true
                                                                        onDragActiveChange(true)
                                                                        onPrefetchOriginal?.let { prefetch ->
                                                                            coroutineScope.launch { prefetch(id) }
                                                                        }
                                                                    } else if (lockAxis == PhotoStackGestureAxis.VERTICAL) {
                                                                        // Yield vertical drag cleanly to LazyColumn scroll.
                                                                        break
                                                                    }
                                                                }

                                                                if (lockAxis == PhotoStackGestureAxis.HORIZONTAL) {
                                                                    change.consume()
                                                                    val next = (dragOffsetX.value + delta.x).coerceIn(-220f, 220f)
                                                                    coroutineScope.launch {
                                                                        dragOffsetX.snapTo(next)
                                                                    }
                                                                }
                                                            }
                                                        } finally {
                                                            onInteractionLockChange(false)
                                                            if (dragging) {
                                                                onDragActiveChange(false)
                                                                val dx = dragOffsetX.value
                                                                if (abs(dx) >= swipeThresholdPx) {
                                                                    if (dx < 0f) cycleBy(1) else cycleBy(-1)
                                                                }
                                                                coroutineScope.launch {
                                                                    dragOffsetX.animateTo(
                                                                        0f,
                                                                        if (reducedMotion) {
                                                                            tween(100)
                                                                        } else {
                                                                            spring(
                                                                                dampingRatio = 0.82f,
                                                                                stiffness = Spring.StiffnessMedium,
                                                                            )
                                                                        },
                                                                    )
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                                .clickable {
                                                    onPrefetchOriginal?.let { prefetch ->
                                                        coroutineScope.launch { prefetch(id) }
                                                    }
                                                    onOpenGallery(attachmentIds, safeIndex, frontCardBounds)
                                                }
                                        } else {
                                            Modifier
                                        },
                                    ),
                            ) {
                                AttachmentThumbnailImage(
                                    attachmentId = id,
                                    loadAttachmentBytes = loadAttachmentBytes,
                                    contentScale = ContentScale.Crop,
                                    modifier = Modifier.fillMaxSize(),
                                )
                            }
                        }
                    }

                    // Top-left dark-frosted `1 / N` badge & top-right Grid toggle pill on front card.
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .zIndex(NeoMumbleTokens.IMessageStackMaxLayers + 2f)
                            .padding(10.dp),
                    ) {
                        Surface(
                            shape = CircleShape,
                            color = palette.imessagePhotoBadgeBg,
                            border = androidx.compose.foundation.BorderStroke(
                                width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                color = palette.imessagePhotoBadgeBorder,
                            ),
                            modifier = Modifier.align(Alignment.TopStart),
                        ) {
                            Text(
                                text = "${safeIndex + 1} / ${attachmentIds.size}",
                                color = Color.White,
                                fontSize = 11.sp,
                                fontWeight = FontWeight.SemiBold,
                                style = MaterialTheme.typography.labelSmall.copy(
                                    fontFeatureSettings = "tnum",
                                ),
                                modifier = Modifier.padding(horizontal = 9.dp, vertical = 4.dp),
                            )
                        }

                        Surface(
                            shape = CircleShape,
                            color = palette.imessagePhotoBadgeBg,
                            border = androidx.compose.foundation.BorderStroke(
                                width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                color = palette.imessagePhotoBadgeBorder,
                            ),
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .size(30.dp)
                                .clip(CircleShape)
                                .clickable(onClick = toggleMode)
                                .semantics {
                                    contentDescription = "Switch to grid view"
                                },
                        ) {
                            Box(contentAlignment = Alignment.Center) {
                                Icon(
                                    imageVector = Icons.Default.GridView,
                                    contentDescription = null,
                                    tint = Color.White,
                                    modifier = Modifier.size(16.dp),
                                )
                            }
                        }
                    }
                }
            }

            PhotoStackDisplayMode.GRID -> {
                Column(
                    horizontalAlignment = if (isOutgoing) Alignment.End else Alignment.Start,
                    verticalArrangement = Arrangement.spacedBy(6.dp),
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        Surface(
                            shape = CircleShape,
                            color = palette.chatGlassPillBackground,
                            border = palette.glassBorderStroke(palette.chatGlassPillBorder),
                        ) {
                            Text(
                                text = "${attachmentIds.size} photos",
                                fontSize = 11.sp,
                                fontWeight = FontWeight.Medium,
                                color = palette.labelSecondary,
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
                            )
                        }
                        Surface(
                            shape = CircleShape,
                            color = palette.chatGlassPillBackground,
                            border = palette.glassBorderStroke(palette.chatGlassPillBorder),
                            modifier = Modifier
                                .size(28.dp)
                                .clip(CircleShape)
                                .clickable(onClick = toggleMode)
                                .semantics { contentDescription = "Switch to stack view" },
                        ) {
                            Box(contentAlignment = Alignment.Center) {
                                Icon(
                                    imageVector = Icons.Default.Layers,
                                    contentDescription = null,
                                    tint = palette.labelPrimary,
                                    modifier = Modifier.size(15.dp),
                                )
                            }
                        }
                    }

                    val tileShape = RoundedCornerShape(NeoMumbleTokens.IMessageGridCornerRadius)
                    val rows = attachmentIds.chunked(2)
                    Column(verticalArrangement = Arrangement.spacedBy(NeoMumbleTokens.IMessageGridSpacing)) {
                        rows.forEachIndexed { rowIdx, rowIds ->
                            Row(horizontalArrangement = Arrangement.spacedBy(NeoMumbleTokens.IMessageGridSpacing)) {
                                rowIds.forEachIndexed { colIdx, id ->
                                    val globalIdx = rowIdx * 2 + colIdx
                                    var tileBounds by remember(id) { mutableStateOf<Rect?>(null) }
                                    Box(
                                        modifier = Modifier
                                            .size(
                                                width = NeoMumbleTokens.IMessageGridTileWidth,
                                                height = NeoMumbleTokens.IMessageGridTileHeight,
                                            )
                                            .onGloballyPositioned { coords ->
                                                if (coords.isAttached) {
                                                    tileBounds = coords.boundsInRoot()
                                                }
                                            }
                                            .clip(tileShape)
                                            .background(palette.clearGlassSurface)
                                            .border(
                                                width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                                color = palette.imessageSingleImageBorder,
                                                shape = tileShape,
                                            )
                                            .clickable {
                                                activeIndex = globalIdx
                                                onOpenGallery(attachmentIds, globalIdx, tileBounds)
                                            }
                                            .semantics {
                                                contentDescription = "Photo ${globalIdx + 1} of ${attachmentIds.size}"
                                            },
                                    ) {
                                        AttachmentThumbnailImage(
                                            attachmentId = id,
                                            loadAttachmentBytes = loadAttachmentBytes,
                                            contentScale = ContentScale.Crop,
                                            modifier = Modifier.fillMaxSize(),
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

@Composable
private fun SingleFramelessPhotoCard(
    attachmentId: String,
    metadata: AttachmentResponse?,
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    onPrefetchOriginal: (suspend (attachmentId: String) -> ByteArray?)? = null,
    onOpen: (originBounds: Rect?) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val shape = RoundedCornerShape(NeoMumbleTokens.ChatImageCornerRadius)
    val coroutineScope = rememberCoroutineScope()
    var decodedSize by remember(attachmentId) { mutableStateOf<Pair<Float, Float>?>(null) }
    var cardBounds by remember(attachmentId) { mutableStateOf<Rect?>(null) }

    val sourceW = when {
        metadata != null && metadata.width > 0 -> metadata.width.toFloat()
        decodedSize != null -> decodedSize!!.first
        else -> 0f
    }
    val sourceH = when {
        metadata != null && metadata.height > 0 -> metadata.height.toFloat()
        decodedSize != null -> decodedSize!!.second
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
    val cardWidth: Dp = fitted.width.coerceIn(
        NeoMumbleTokens.MinTouchTarget,
        NeoMumbleTokens.ChatImageMaxWidth,
    )
    val cardHeight: Dp = fitted.height.coerceIn(
        NeoMumbleTokens.MinTouchTarget,
        NeoMumbleTokens.ChatImageMaxHeight,
    )

    Box(
        contentAlignment = Alignment.Center,
        modifier = modifier
            .size(width = cardWidth, height = cardHeight)
            .onGloballyPositioned { coords ->
                if (coords.isAttached) {
                    cardBounds = coords.boundsInRoot()
                }
            }
            .neoGlassShadow(palette, shape, elevation = 3.dp)
            .clip(shape)
            .background(palette.clearGlassSurface)
            .border(
                width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                color = palette.imessageSingleImageBorder,
                shape = shape,
            )
            .clickable {
                onPrefetchOriginal?.let { prefetch ->
                    coroutineScope.launch { prefetch(attachmentId) }
                }
                onOpen(cardBounds)
            }
            .semantics { contentDescription = "Image attachment, tap to open fullscreen viewer" },
    ) {
        AttachmentThumbnailImage(
            attachmentId = attachmentId,
            loadAttachmentBytes = loadAttachmentBytes,
            contentScale = ContentScale.Fit,
            onDecoded = { w, h -> decodedSize = w.toFloat() to h.toFloat() },
            modifier = Modifier.fillMaxSize(),
        )
    }
}

@Composable
private fun AttachmentThumbnailImage(
    attachmentId: String,
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    contentScale: ContentScale,
    onDecoded: ((width: Int, height: Int) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    var bitmap by remember(attachmentId) { mutableStateOf<ImageBitmap?>(null) }
    var isLoading by remember(attachmentId) { mutableStateOf(false) }
    var didFail by remember(attachmentId) { mutableStateOf(false) }
    var reloadNonce by remember(attachmentId) { mutableIntStateOf(0) }

    DisposableEffect(attachmentId) {
        onDispose {
            bitmap = null
        }
    }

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
                onDecoded?.invoke(decoded.width, decoded.height)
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

    Box(modifier = modifier, contentAlignment = Alignment.Center) {
        val loaded = bitmap
        when {
            loaded != null -> {
                Image(
                    bitmap = loaded,
                    contentDescription = "Image attachment",
                    contentScale = contentScale,
                    modifier = Modifier.fillMaxSize(),
                )
            }

            didFail -> {
                Column(
                    horizontalAlignment = Alignment.CenterHorizontally,
                    verticalArrangement = Arrangement.spacedBy(4.dp),
                    modifier = Modifier
                        .clickable { reloadNonce += 1 }
                        .padding(8.dp),
                ) {
                    Icon(
                        imageVector = Icons.Default.BrokenImage,
                        contentDescription = null,
                        tint = palette.labelSecondary,
                        modifier = Modifier.size(22.dp),
                    )
                    Text(
                        text = "Tap to retry",
                        fontSize = 11.sp,
                        color = palette.labelSecondary,
                    )
                }
            }

            isLoading -> {
                CircularProgressIndicator(
                    color = palette.labelSecondary,
                    strokeWidth = 2.dp,
                    modifier = Modifier.size(20.dp),
                )
            }
        }
    }
}
