package com.mumbo.feature.channels.ui

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.graphics.BitmapFactory
import androidx.compose.animation.AnimatedContent
import androidx.compose.animation.AnimatedVisibility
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
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.ExperimentalFoundationApi
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.combinedClickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.widthIn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Reply
import androidx.compose.material.icons.filled.BrokenImage
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.GridView
import androidx.compose.material.icons.filled.Layers
import androidx.compose.material.icons.filled.MarkChatRead
import androidx.compose.material.icons.filled.Mood
import androidx.compose.material.icons.filled.OpenInFull
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Stop
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.Immutable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.key
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.ImageBitmap
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.hapticfeedback.HapticFeedbackType
import androidx.compose.ui.input.pointer.PointerEventPass
import androidx.compose.ui.input.pointer.pointerInput
import androidx.compose.ui.input.pointer.positionChange
import androidx.compose.ui.layout.ContentScale
import androidx.compose.ui.layout.boundsInRoot
import androidx.compose.ui.layout.onGloballyPositioned
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.platform.LocalHapticFeedback
import androidx.compose.ui.platform.LocalLayoutDirection
import androidx.compose.ui.semantics.CustomAccessibilityAction
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.customActions
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.LayoutDirection
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.zIndex
import androidx.core.content.FileProvider
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.OriginalDownloadState
import com.mumbo.feature.channels.BoundedBitmapCache
import com.mumbo.feature.channels.ImagePixelSize
import com.mumbo.feature.channels.ImageSizeMemory
import com.mumbo.feature.channels.MessageActionPolicy
import com.mumbo.feature.channels.MessageCopyActionKind
import com.mumbo.feature.channels.PhotoLayoutToggleAction
import com.mumbo.feature.channels.PhotoStackGestureAxis
import com.mumbo.feature.channels.ReadReceiptPolicy
import com.mumbo.feature.channels.SharedBitmapCacheRegistry
import com.mumbo.feature.channels.computeDefaultBitmapCacheMaxBytes
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File

private enum class PhotoStackDisplayMode {
    STACK,
    GRID,
}

/**
 * Message-level actions forwarded from `ChatBubbleGroupItem` into [IMessagePhotoStack] so
 * long-pressing any single image, stacked photo deck, or grid tile exposes the full unified
 * message action menu (Quick Reactions + `More Emoji…`, `Copy` when body is non-blank,
 * `Reply`, `Edit`, `Read by…`, `Delete`) alongside image actions (`Copy Image`,
 * `Open in Quick Look`, `Show as Grid` / `Show as Stack`).
 */
@Immutable
data class PhotoMessageActions(
    val messageBody: String = "",
    val deletedAt: String? = null,
    val isChinese: Boolean = false,
    val onCopyText: (() -> Unit)? = null,
    val onToggleReaction: ((emoji: String) -> Unit)? = null,
    val onOpenMoreEmoji: (() -> Unit)? = null,
    val onReply: (() -> Unit)? = null,
    val onEdit: (() -> Unit)? = null,
    val onInspectReaders: (() -> Unit)? = null,
    val onDelete: (() -> Unit)? = null,
)

/**
 * Replicates Apple's `IMessagePhotoStackView` (`docs/ui-reference/imessage-chat/README.md` §§4, 6):
 * - Single image: frameless aspect-fitted card (`280×240.dp` max, `16.dp` radius, `0.75.dp` inner border).
 * - `2+` images: defaults to a fanned deck (up to 4 layers, `±3°–6°` alternating tilt, depth shadow,
 *   dark-frosted `1 / N` badge, horizontal swipe card cycling, one-click Stack/Grid toggle).
 * - Eager `.original` gating: renders `.thumb` immediately; only `Downloading` displays the
 *   dark-frosted downloading pill (never `Idle`/LRU-evicted); `Failed` displays a **non-nested**
 *   sibling Retry pill outside the card click target; `Ready` opens the fullscreen gallery
 *   instantaneously with already-cached siblings included.
 */
@OptIn(ExperimentalFoundationApi::class)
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
    originalStatesById: Map<String, OriginalDownloadState> = emptyMap(),
    onEnqueueOriginal: ((attachmentId: String) -> Unit)? = null,
    onRetryOriginal: ((attachmentId: String) -> Unit)? = null,
    loadLiveVideoFile: (suspend (attachmentId: String) -> File?)? = null,
    isInVoiceCall: Boolean = false,
    isDeafened: Boolean = false,
    attachmentRetentionSeconds: Long? = null,
    onAttachmentExpired: ((attachmentId: String) -> Unit)? = null,
    bubblePosition: IMessageBubblePosition = IMessageBubblePosition.SINGLE,
    showsTail: Boolean = false,
    boundsRegistry: GalleryThumbnailBoundsRegistry? = null,
    messageActions: PhotoMessageActions? = null,
    modifier: Modifier = Modifier,
) {
    if (attachmentIds.isEmpty()) return

    val isChinese = remember { ReadReceiptPolicy.isChineseLocale() }
    val enforceOriginalReadyGate = onEnqueueOriginal != null ||
        onRetryOriginal != null ||
        originalStatesById.isNotEmpty()

    val openOrGateAt: (index: Int, bounds: Rect?) -> Unit = { idx, bounds ->
        val safeIdx = IMessageChatPresentation.clampStackIndex(idx, attachmentIds.size)
        val id = attachmentIds[safeIdx]
        val resolvedOrigin = boundsRegistry?.resolveEntry(id)?.rect?.toComposeRect() ?: bounds
        if (!enforceOriginalReadyGate) {
            val st = originalStatesById[id] ?: OriginalDownloadState.Idle
            if (st !is OriginalDownloadState.Expired) {
                onOpenGallery(attachmentIds, safeIdx, resolvedOrigin)
            }
        } else {
            val st = originalStatesById[id] ?: OriginalDownloadState.Idle
            when (IMessageChatPresentation.resolveOriginalTapAction(st)) {
                OriginalActionDecision.OPEN_GALLERY -> {
                    val payload = IMessageChatPresentation.resolveGalleryOpenPayload(
                        attachmentIds = attachmentIds,
                        activeIndex = safeIdx,
                        statesById = originalStatesById,
                    )
                    if (payload != null) {
                        onOpenGallery(payload.attachmentIds, payload.initialIndex, resolvedOrigin)
                    }
                }

                OriginalActionDecision.IGNORE_DOWNLOADING -> Unit
                OriginalActionDecision.BLOCKED_EXPIRED -> Unit
                OriginalActionDecision.ENQUEUE_ORIGINAL -> onEnqueueOriginal?.invoke(id)
                OriginalActionDecision.RETRY_ORIGINAL -> onRetryOriginal?.invoke(id)
            }
        }
    }

    if (attachmentIds.size == 1) {
        val singleId = attachmentIds.first()
        val singleState = originalStatesById[singleId] ?: OriginalDownloadState.Idle
        SingleFramelessPhotoCard(
            attachmentId = singleId,
            metadata = metadataById[singleId],
            loadAttachmentBytes = loadAttachmentBytes,
            loadLiveVideoFile = loadLiveVideoFile,
            isInVoiceCall = isInVoiceCall,
            isDeafened = isDeafened,
            attachmentRetentionSeconds = attachmentRetentionSeconds,
            isChinese = isChinese,
            originalState = singleState,
            enforceOriginalReadyGate = enforceOriginalReadyGate,
            reducedMotion = reducedMotion,
            isOutgoing = isOutgoing,
            bubblePosition = bubblePosition,
            showsTail = showsTail,
            boundsRegistry = boundsRegistry,
            messageActions = messageActions,
            onEnqueueOriginal = { onEnqueueOriginal?.invoke(singleId) },
            onRetryOriginal = { onRetryOriginal?.invoke(singleId) },
            onAttachmentExpired = { onAttachmentExpired?.invoke(singleId) },
            onOpen = { bounds -> openOrGateAt(0, bounds) },
            modifier = modifier,
        )
        return
    }

    val palette = rememberNeoMumblePalette()
    val context = LocalContext.current
    val haptics = LocalHapticFeedback.current
    val density = LocalDensity.current
    val coroutineScope = rememberCoroutineScope()

    var mode by remember(attachmentIds) { mutableStateOf(PhotoStackDisplayMode.STACK) }
    var activeIndex by remember { mutableIntStateOf(0) }
    var showStackContextMenu by remember { mutableStateOf(false) }
    val safeIndex = IMessageChatPresentation.clampStackIndex(activeIndex, attachmentIds.size)
    val activeAttachmentId = attachmentIds[safeIndex]
    val activeMeta = metadataById[activeAttachmentId]
    val activeOriginalState = originalStatesById[activeAttachmentId] ?: OriginalDownloadState.Idle
    val isActiveExpired = activeOriginalState is OriginalDownloadState.Expired
    val activeIsLivePhoto = IMessageChatPresentation.shouldShowLiveBadge(activeMeta, isActiveExpired)
    val activeIsHdr = IMessageChatPresentation.shouldShowHdrBadge(activeMeta, isActiveExpired)

    var stackLivePlaying by remember(activeAttachmentId) { mutableStateOf(false) }
    var stackLiveVideoFile by remember(activeAttachmentId) { mutableStateOf<File?>(null) }
    var stackHasExplicitAudioOverride by remember(activeAttachmentId) { mutableStateOf(false) }
    var stackExplicitMuted by remember(activeAttachmentId) { mutableStateOf(true) }
    val currentLoadLiveVideo by rememberUpdatedState(loadLiveVideoFile)
    val latestActiveAttachmentId by rememberUpdatedState(activeAttachmentId)
    val latestIsActiveExpired by rememberUpdatedState(isActiveExpired)
    val latestMode by rememberUpdatedState(mode)
    val stackEffectiveMuted = LivePhotoAudioPolicy.resolveEffectiveMuted(
        isInVoiceCall = isInVoiceCall,
        isDeafened = isDeafened,
        hasExplicitUserOverride = stackHasExplicitAudioOverride,
        explicitMutedValue = stackExplicitMuted,
        isPreview = false,
    )

    val stopStackLivePlayback: () -> Unit = {
        stackLivePlaying = false
        stackHasExplicitAudioOverride = false
        stackExplicitMuted = true
    }

    val startStackLivePlayback: () -> Unit = {
        val loader = currentLoadLiveVideo
        val targetId = activeAttachmentId
        if (loader != null && activeIsLivePhoto && !isActiveExpired) {
            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
            if (stackLivePlaying) {
                stopStackLivePlayback()
            } else {
                stackHasExplicitAudioOverride = false
                stackExplicitMuted = LivePhotoAudioPolicy.shouldStartMuted(isInVoiceCall, isDeafened)
                coroutineScope.launch {
                    val file = runCatching { loader(targetId) }.getOrNull()
                    if (latestActiveAttachmentId == targetId &&
                        !latestIsActiveExpired &&
                        latestMode == PhotoStackDisplayMode.STACK &&
                        file != null &&
                        file.isFile
                    ) {
                        stackLiveVideoFile = file
                        stackLivePlaying = true
                    }
                }
            }
        }
    }

    LaunchedEffect(mode) {
        if (mode != PhotoStackDisplayMode.STACK) {
            stopStackLivePlayback()
        }
    }

    DisposableEffect(activeAttachmentId) {
        onDispose {
            stopStackLivePlayback()
        }
    }

    // Guard against shrinking attachment lists after composition.
    LaunchedEffect(attachmentIds.size) {
        val clamped = IMessageChatPresentation.clampStackIndex(activeIndex, attachmentIds.size)
        if (clamped != activeIndex) {
            activeIndex = clamped
        }
    }

    val dragOffsetX = remember { Animatable(0f) }
    val swipeThresholdPx = with(density) { NeoMumbleTokens.IMessageStackSwipeThreshold.toPx() }
    val stackOwnerKey = remember { nextThumbnailOwnerKey("stack") }
    val frontCardBoundsRef = remember { MutableBoundsRef() }
    val stackDeckBoundsRef = remember { MutableBoundsRef() }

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

    val currentCycleBy by rememberUpdatedState(cycleBy)
    val currentOnDragActiveChange by rememberUpdatedState(onDragActiveChange)
    val currentOnInteractionLockChange by rememberUpdatedState(onInteractionLockChange)
    val currentOnStackBoundsChanged by rememberUpdatedState(onStackBoundsChanged)
    val currentOnPrefetchOriginal by rememberUpdatedState(onPrefetchOriginal)
    val currentActiveAttachmentId by rememberUpdatedState(activeAttachmentId)
    val currentSwipeThresholdPx by rememberUpdatedState(swipeThresholdPx)

    DisposableEffect(boundsRegistry, stackOwnerKey, mode, activeAttachmentId, attachmentIds, isActiveExpired) {
        if (boundsRegistry != null && mode == PhotoStackDisplayMode.STACK && !isActiveExpired) {
            val provider: () -> ThumbnailBoundsRect? = {
                frontCardBoundsRef.value ?: stackDeckBoundsRef.value
            }
            boundsRegistry.unregisterOwner(stackOwnerKey)
            boundsRegistry.registerPrimary(
                attachmentId = activeAttachmentId,
                ownerKey = stackOwnerKey,
                fillsBounds = true,
                boundsProvider = provider,
            )
            attachmentIds.forEach { siblingId ->
                if (siblingId != activeAttachmentId) {
                    boundsRegistry.registerFallback(
                        attachmentId = siblingId,
                        ownerKey = stackOwnerKey,
                        fillsBounds = true,
                        boundsProvider = provider,
                    )
                }
            }
        }
        onDispose {
            boundsRegistry?.unregisterOwner(stackOwnerKey)
        }
    }

    DisposableEffect(Unit) {
        onDispose {
            currentOnDragActiveChange(false)
            currentOnInteractionLockChange(false)
            currentOnStackBoundsChanged(null)
        }
    }

    val stackA11ySuffix = if (enforceOriginalReadyGate) {
        ". ${IMessageChatPresentation.originalAccessibilitySuffix(activeOriginalState)}"
    } else {
        ""
    }
    val stackCustomActions = buildList {
        add(
            CustomAccessibilityAction("Next photo") {
                cycleBy(1)
                true
            },
        )
        add(
            CustomAccessibilityAction("Previous photo") {
                cycleBy(-1)
                true
            },
        )
        add(
            CustomAccessibilityAction(
                if (mode == PhotoStackDisplayMode.STACK) "Switch to grid view" else "Switch to stack view",
            ) {
                toggleMode()
                true
            },
        )
        if (!enforceOriginalReadyGate) {
            add(
                CustomAccessibilityAction("Open in viewer") {
                    openOrGateAt(safeIndex, (frontCardBoundsRef.value ?: stackDeckBoundsRef.value)?.toComposeRect())
                    true
                },
            )
        } else {
            when (IMessageChatPresentation.resolveOriginalTapAction(activeOriginalState)) {
                OriginalActionDecision.OPEN_GALLERY -> add(
                    CustomAccessibilityAction("Open in viewer") {
                        openOrGateAt(safeIndex, (frontCardBoundsRef.value ?: stackDeckBoundsRef.value)?.toComposeRect())
                        true
                    },
                )

                OriginalActionDecision.RETRY_ORIGINAL -> add(
                    CustomAccessibilityAction("Retry download") {
                        onRetryOriginal?.invoke(activeAttachmentId)
                        true
                    },
                )

                OriginalActionDecision.ENQUEUE_ORIGINAL -> add(
                    CustomAccessibilityAction("Download full-resolution image") {
                        onEnqueueOriginal?.invoke(activeAttachmentId)
                        true
                    },
                )

                OriginalActionDecision.IGNORE_DOWNLOADING -> Unit
                OriginalActionDecision.BLOCKED_EXPIRED -> Unit
            }
        }
    }

    AnimatedContent(
        targetState = mode,
        transitionSpec = {
            if (reducedMotion) {
                fadeIn(tween(150)) togetherWith fadeOut(tween(150))
            } else {
                val springSpec = resolveLiquidGlassSpringSpec(
                    token = LiquidGlassMotionToken.CONTROL,
                    reducedMotion = false,
                )
                (fadeIn(springSpec) +
                    scaleIn(
                        initialScale = 0.94f,
                        animationSpec = springSpec,
                    )) togetherWith
                    (fadeOut(tween(120)) + scaleOut(targetScale = 0.96f, animationSpec = tween(120)))
            }
        },
        label = "photoStackMode",
        modifier = modifier.semantics {
            contentDescription = "Photo stack, ${attachmentIds.size} images, showing ${safeIndex + 1} of ${attachmentIds.size}$stackA11ySuffix"
            customActions = stackCustomActions
        },
    ) { targetMode ->
        when (targetMode) {
            PhotoStackDisplayMode.STACK -> {
                val orderedLayers = IMessageChatPresentation.orderedStackLayers(
                    count = attachmentIds.size,
                    activeIndex = safeIndex,
                    maxLayers = NeoMumbleTokens.IMessageStackMaxLayers,
                )
                val deckShape = g2RoundedShape(NeoMumbleTokens.IMessageStackCornerRadius)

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
                                val rootRect = coords.boundsInRoot()
                                stackDeckBoundsRef.value = rootRect.toThumbnailBoundsRect()
                                currentOnStackBoundsChanged(rootRect)
                            } else {
                                stackDeckBoundsRef.value = null
                                currentOnStackBoundsChanged(null)
                            }
                        },
                ) {
                    orderedLayers.forEach { (layerDepth, attachmentIndex) ->
                        val id = attachmentIds.getOrNull(attachmentIndex) ?: return@forEach
                        val isFront = layerDepth == 0
                        val layerState = originalStatesById[id] ?: OriginalDownloadState.Idle
                        val layerReadyFile = layerState.readyFileOrNull
                        val targetAngle = IMessageChatPresentation.stackFanAngleDegrees(layerDepth, reducedMotion)
                        val (targetOffsetX, targetOffsetY) = IMessageChatPresentation.stackLayerOffsetDp(
                            layerIndex = layerDepth,
                            reducedMotion = reducedMotion,
                        )
                        val targetScale = IMessageChatPresentation.stackLayerScale(layerDepth)

                        key(id, attachmentIndex) {
                            val animAngle by animateFloatAsState(
                                targetValue = targetAngle,
                                animationSpec = resolveLiquidGlassSpringSpec(
                                    token = LiquidGlassMotionToken.SETTLE,
                                    reducedMotion = reducedMotion,
                                ),
                                label = "stackAngle",
                            )
                            val animOffsetX by animateDpAsState(
                                targetValue = targetOffsetX.dp,
                                animationSpec = resolveLiquidGlassMotionSpec(
                                    token = LiquidGlassMotionToken.SETTLE,
                                    reducedMotion = reducedMotion,
                                ),
                                label = "stackOffsetX",
                            )
                            val animOffsetY by animateDpAsState(
                                targetValue = targetOffsetY.dp,
                                animationSpec = resolveLiquidGlassMotionSpec(
                                    token = LiquidGlassMotionToken.SETTLE,
                                    reducedMotion = reducedMotion,
                                ),
                                label = "stackOffsetY",
                            )
                            val animScale by animateFloatAsState(
                                targetValue = targetScale,
                                animationSpec = resolveLiquidGlassSpringSpec(
                                    token = LiquidGlassMotionToken.SETTLE,
                                    reducedMotion = reducedMotion,
                                ),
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
                                                frontCardBoundsRef.value = if (coords.isAttached) {
                                                    coords.boundsInRoot().toThumbnailBoundsRect()
                                                } else {
                                                    null
                                                }
                                            }
                                        } else {
                                            Modifier
                                        },
                                    )
                                    .then(
                                        if (isFront) {
                                            Modifier.shadow(
                                                elevation = 4.dp,
                                                shape = deckShape,
                                                ambientColor = palette.imessagePhotoStackShadow,
                                                spotColor = palette.imessagePhotoStackShadow,
                                            )
                                        } else {
                                            Modifier
                                        },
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
                                            val isFrontExpired = layerState is OriginalDownloadState.Expired
                                            val canTapFront = !isFrontExpired && (!enforceOriginalReadyGate ||
                                                IMessageChatPresentation.resolveOriginalTapAction(layerState) !=
                                                OriginalActionDecision.IGNORE_DOWNLOADING)
                                            Modifier
                                                .pointerInput(attachmentIds.size, reducedMotion) {
                                                    val touchSlop = viewConfiguration.touchSlop
                                                    awaitEachGesture {
                                                        awaitFirstDown(
                                                            requireUnconsumed = false,
                                                            pass = PointerEventPass.Initial,
                                                        )
                                                        currentOnInteractionLockChange(true)
                                                        var lockAxis = PhotoStackGestureAxis.UNDECIDED
                                                        var totalDx = 0f
                                                        var totalDy = 0f
                                                        var dragAccumX = 0f
                                                        var lastVelocityX = 0f
                                                        var dragging = false
                                                        val dragTargetId = currentActiveAttachmentId
                                                        try {
                                                            while (true) {
                                                                val event = awaitPointerEvent(pass = PointerEventPass.Initial)
                                                                val change = event.changes.firstOrNull() ?: break
                                                                if (!change.pressed) break
                                                                val delta = change.positionChange()
                                                                totalDx += delta.x
                                                                totalDy += delta.y
                                                                val dtMs = (change.uptimeMillis - change.previousUptimeMillis)
                                                                    .coerceAtLeast(1L)
                                                                val instVelX = (delta.x / dtMs.toFloat()) * 1000f
                                                                lastVelocityX = lastVelocityX * 0.4f + instVelX * 0.6f

                                                                if (lockAxis == PhotoStackGestureAxis.UNDECIDED) {
                                                                    lockAxis = ReadReceiptPolicy.resolvePhotoStackGestureLock(
                                                                        totalDx = totalDx,
                                                                        totalDy = totalDy,
                                                                        touchSlopPx = touchSlop,
                                                                    )
                                                                    if (lockAxis == PhotoStackGestureAxis.HORIZONTAL) {
                                                                        dragging = true
                                                                        currentOnDragActiveChange(true)
                                                                        currentOnPrefetchOriginal?.let { prefetch ->
                                                                            coroutineScope.launch { prefetch(dragTargetId) }
                                                                        }
                                                                    } else if (lockAxis == PhotoStackGestureAxis.VERTICAL) {
                                                                        // Yield vertical drag cleanly to LazyColumn scroll.
                                                                        break
                                                                    }
                                                                }

                                                                if (lockAxis == PhotoStackGestureAxis.HORIZONTAL) {
                                                                    change.consume()
                                                                    dragAccumX = IMessageChatPresentation.accumulatePhotoStackDrag(
                                                                        currentAccumPx = dragAccumX,
                                                                        deltaPx = delta.x,
                                                                    )
                                                                    val snapTarget = dragAccumX
                                                                    coroutineScope.launch {
                                                                        dragOffsetX.snapTo(snapTarget)
                                                                    }
                                                                }
                                                            }
                                                        } finally {
                                                            currentOnInteractionLockChange(false)
                                                            if (dragging) {
                                                                currentOnDragActiveChange(false)
                                                                val swipeDelta = IMessageChatPresentation.resolvePhotoStackSwipeDelta(
                                                                    accumDxPx = dragAccumX,
                                                                    thresholdPx = currentSwipeThresholdPx,
                                                                    velocityXPxPerSec = lastVelocityX,
                                                                )
                                                                if (swipeDelta != 0) {
                                                                    currentCycleBy(swipeDelta)
                                                                }
                                                                coroutineScope.launch {
                                                                    dragOffsetX.animateTo(
                                                                        0f,
                                                                        resolveLiquidGlassSpringSpec(
                                                                            token = LiquidGlassMotionToken.CONTROL,
                                                                            reducedMotion = reducedMotion,
                                                                        ),
                                                                    )
                                                                }
                                                            }
                                                        }
                                                    }
                                                }
                                                .then(
                                                    if (!isFrontExpired) {
                                                        Modifier.pointerInput(activeAttachmentId, canTapFront, activeIsLivePhoto) {
                                                            detectTapGestures(
                                                                onTap = {
                                                                    if (canTapFront) {
                                                                        openOrGateAt(
                                                                            safeIndex,
                                                                            (frontCardBoundsRef.value ?: stackDeckBoundsRef.value)?.toComposeRect(),
                                                                        )
                                                                    }
                                                                },
                                                                onLongPress = {
                                                                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                                                    if (activeIsLivePhoto && loadLiveVideoFile != null) {
                                                                        startStackLivePlayback()
                                                                    }
                                                                    showStackContextMenu = true
                                                                },
                                                            )
                                                        }
                                                    } else if (messageActions != null || attachmentIds.size > 1) {
                                                        Modifier.pointerInput(activeAttachmentId, messageActions != null) {
                                                            detectTapGestures(
                                                                onLongPress = {
                                                                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                                                    showStackContextMenu = true
                                                                },
                                                            )
                                                        }
                                                    } else {
                                                        Modifier
                                                    },
                                                )
                                        } else {
                                            // Background cards remain responsive to tap-to-cycle even while downloading.
                                            Modifier.clickable {
                                                cycleBy(1)
                                            }
                                        },
                                    ),
                            ) {
                                if (layerState is OriginalDownloadState.Expired) {
                                    ExpiredMediaPlaceholderCard(
                                        compact = false,
                                        retentionSeconds = attachmentRetentionSeconds,
                                        isChinese = isChinese,
                                        cornerRadius = NeoMumbleTokens.IMessageStackCornerRadius,
                                        modifier = Modifier.fillMaxSize(),
                                    )
                                } else {
                                    AttachmentThumbnailImage(
                                        attachmentId = id,
                                        loadAttachmentBytes = loadAttachmentBytes,
                                        readyOriginalFile = layerReadyFile,
                                        contentScale = ContentScale.Crop,
                                        retentionSeconds = attachmentRetentionSeconds,
                                        isChinese = isChinese,
                                        cornerRadius = NeoMumbleTokens.IMessageStackCornerRadius,
                                        onExpired = { onAttachmentExpired?.invoke(id) },
                                        modifier = Modifier.fillMaxSize(),
                                    )
                                    val liveFile = stackLiveVideoFile
                                    if (isFront && stackLivePlaying && liveFile != null) {
                                        LivePhotoVideoSurface(
                                            videoFile = liveFile,
                                            muted = stackEffectiveMuted,
                                            centerCrop = true,
                                            loop = false,
                                            onCompleted = stopStackLivePlayback,
                                            onError = stopStackLivePlayback,
                                            modifier = Modifier.fillMaxSize(),
                                        )
                                    }
                                }
                            }
                        }
                    }

                    // Sibling overlay outside card click targets: `1 / N` + LIVE, HDR + Grid toggle,
                    // bottom-leading audio toggle (playing only), and bottom-trailing Downloading /
                    // non-nested Retry pill (`docs/ui-reference/hdr-and-live-photos/README.md`).
                    Box(
                        modifier = Modifier
                            .fillMaxSize()
                            .zIndex(NeoMumbleTokens.IMessageStackMaxLayers + 2f),
                    ) {
                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                            modifier = Modifier
                                .align(Alignment.TopStart)
                                .padding(10.dp),
                        ) {
                            Surface(
                                shape = g2CapsuleShape(),
                                color = palette.imessagePhotoBadgeBg,
                                border = BorderStroke(
                                    width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                    color = palette.imessagePhotoBadgeBorder,
                                ),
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
                            if (activeIsLivePhoto) {
                                LivePhotoBadgePill(
                                    isPlaying = stackLivePlaying,
                                    compact = true,
                                )
                            }
                        }

                        Row(
                            verticalAlignment = Alignment.CenterVertically,
                            horizontalArrangement = Arrangement.spacedBy(4.dp),
                            modifier = Modifier
                                .align(Alignment.TopEnd)
                                .padding(10.dp),
                        ) {
                            if (activeIsHdr) {
                                HdrBadgePill(compact = true)
                            }
                            Surface(
                                shape = g2CapsuleShape(),
                                color = palette.imessagePhotoBadgeBg,
                                border = BorderStroke(
                                    width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                    color = palette.imessagePhotoBadgeBorder,
                                ),
                                modifier = Modifier
                                    .size(30.dp)
                                    .clip(g2CapsuleShape())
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

                        if (stackLivePlaying && stackLiveVideoFile != null) {
                            LivePhotoAudioToggleButton(
                                isMuted = stackEffectiveMuted,
                                isChinese = isChinese,
                                compact = true,
                                onToggle = {
                                    stackHasExplicitAudioOverride = true
                                    stackExplicitMuted = !stackEffectiveMuted
                                },
                                modifier = Modifier
                                    .align(Alignment.BottomStart)
                                    .padding(8.dp),
                            )
                        }

                        if (enforceOriginalReadyGate) {
                            OriginalDownloadBadgeOverlay(
                                state = activeOriginalState,
                                compact = false,
                                reducedMotion = reducedMotion,
                                onRetry = { onRetryOriginal?.invoke(activeAttachmentId) },
                                modifier = Modifier
                                    .align(Alignment.BottomEnd)
                                    .padding(8.dp),
                            )
                        }
                    }

                    PhotoContextMenu(
                        expanded = showStackContextMenu,
                        onDismiss = { showStackContextMenu = false },
                        isExpired = isActiveExpired,
                        canOpenQuickLook = !isActiveExpired && (
                            !enforceOriginalReadyGate ||
                                IMessageChatPresentation.resolveOriginalTapAction(activeOriginalState) ==
                                OriginalActionDecision.OPEN_GALLERY
                            ),
                        showGridToggle = true,
                        isCurrentlyGrid = false,
                        showLiveAction = !isActiveExpired && activeIsLivePhoto && loadLiveVideoFile != null,
                        isLivePlaying = stackLivePlaying,
                        isChinese = isChinese,
                        messageActions = messageActions,
                        onCopyImage = {
                            copyImageToClipboard(
                                context = context,
                                attachmentId = activeAttachmentId,
                                readyFile = activeOriginalState.readyFileOrNull,
                                metadata = activeMeta,
                            )
                        },
                        onOpenQuickLook = {
                            openOrGateAt(
                                safeIndex,
                                (frontCardBoundsRef.value ?: stackDeckBoundsRef.value)?.toComposeRect(),
                            )
                        },
                        onToggleGridMode = toggleMode,
                        onToggleLivePhoto = startStackLivePlayback,
                    )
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
                                    val tileMeta = metadataById[id]
                                    val tileState = originalStatesById[id] ?: OriginalDownloadState.Idle
                                    val tileExpired = tileState is OriginalDownloadState.Expired
                                    val tileReadyFile = tileState.readyFileOrNull
                                    val tileShowLive = IMessageChatPresentation.shouldShowLiveBadge(tileMeta, tileExpired)
                                    val tileShowHdr = IMessageChatPresentation.shouldShowHdrBadge(tileMeta, tileExpired)
                                    val canTapTile = !tileExpired && (!enforceOriginalReadyGate ||
                                        IMessageChatPresentation.resolveOriginalTapAction(tileState) !=
                                        OriginalActionDecision.IGNORE_DOWNLOADING)
                                    val tileOwnerKey = remember(id, globalIdx) { nextThumbnailOwnerKey("grid") }
                                    val tileBoundsRef = remember(id, globalIdx) { MutableBoundsRef() }
                                    var showTileMenu by remember(id) { mutableStateOf(false) }
                                    DisposableEffect(boundsRegistry, tileOwnerKey, id, tileExpired) {
                                        if (boundsRegistry != null && !tileExpired) {
                                            boundsRegistry.registerPrimary(
                                                attachmentId = id,
                                                ownerKey = tileOwnerKey,
                                                fillsBounds = true,
                                                boundsProvider = { tileBoundsRef.value },
                                            )
                                        }
                                        onDispose {
                                            boundsRegistry?.unregisterOwner(tileOwnerKey)
                                        }
                                    }
                                    val tileA11ySuffix = if (enforceOriginalReadyGate) {
                                        ". ${IMessageChatPresentation.originalAccessibilitySuffix(tileState)}"
                                    } else {
                                        ""
                                    }
                                    // Outer Box has NO .clickable so the Retry pill is a true non-nested sibling!
                                    Box(
                                        modifier = Modifier
                                            .size(
                                                width = NeoMumbleTokens.IMessageGridTileWidth,
                                                height = NeoMumbleTokens.IMessageGridTileHeight,
                                            )
                                            .onGloballyPositioned { coords ->
                                                tileBoundsRef.value = if (coords.isAttached) {
                                                    coords.boundsInRoot().toThumbnailBoundsRect()
                                                } else {
                                                    null
                                                }
                                            },
                                    ) {
                                        if (tileExpired) {
                                            Box(
                                                modifier = Modifier
                                                    .fillMaxSize()
                                                    .then(
                                                        if (messageActions != null || attachmentIds.size > 1) {
                                                            Modifier.combinedClickable(
                                                                onClick = {},
                                                                onLongClick = {
                                                                    haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                                                    activeIndex = globalIdx
                                                                    showTileMenu = true
                                                                },
                                                            )
                                                        } else {
                                                            Modifier
                                                        },
                                                    ),
                                            ) {
                                                ExpiredMediaPlaceholderCard(
                                                    compact = true,
                                                    retentionSeconds = attachmentRetentionSeconds,
                                                    isChinese = isChinese,
                                                    cornerRadius = NeoMumbleTokens.IMessageGridCornerRadius,
                                                    modifier = Modifier.fillMaxSize(),
                                                )
                                            }
                                        } else {
                                            Box(
                                                modifier = Modifier
                                                    .fillMaxSize()
                                                    .clip(tileShape)
                                                    .background(palette.clearGlassSurface)
                                                    .border(
                                                        width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                                        color = palette.imessageSingleImageBorder,
                                                        shape = tileShape,
                                                    )
                                                    .combinedClickable(
                                                        enabled = canTapTile,
                                                        onClick = {
                                                            activeIndex = globalIdx
                                                            openOrGateAt(globalIdx, tileBoundsRef.value?.toComposeRect())
                                                        },
                                                        onLongClick = {
                                                            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                                            activeIndex = globalIdx
                                                            showTileMenu = true
                                                        },
                                                    )
                                                    .semantics {
                                                        contentDescription = "Photo ${globalIdx + 1} of ${attachmentIds.size}$tileA11ySuffix"
                                                    },
                                            ) {
                                                AttachmentThumbnailImage(
                                                    attachmentId = id,
                                                    loadAttachmentBytes = loadAttachmentBytes,
                                                    readyOriginalFile = tileReadyFile,
                                                    contentScale = ContentScale.Crop,
                                                    retentionSeconds = attachmentRetentionSeconds,
                                                    isChinese = isChinese,
                                                    cornerRadius = NeoMumbleTokens.IMessageGridCornerRadius,
                                                    onExpired = { onAttachmentExpired?.invoke(id) },
                                                    modifier = Modifier.fillMaxSize(),
                                                )
                                            }

                                            if (tileShowLive) {
                                                LivePhotoBadgePill(
                                                    isPlaying = false,
                                                    compact = true,
                                                    modifier = Modifier
                                                        .align(Alignment.TopStart)
                                                        .padding(6.dp),
                                                )
                                            }
                                            if (tileShowHdr) {
                                                HdrBadgePill(
                                                    compact = true,
                                                    modifier = Modifier
                                                        .align(Alignment.TopEnd)
                                                        .padding(6.dp),
                                                )
                                            }
                                            if (enforceOriginalReadyGate) {
                                                OriginalDownloadBadgeOverlay(
                                                    state = tileState,
                                                    compact = true,
                                                    reducedMotion = reducedMotion,
                                                    onRetry = { onRetryOriginal?.invoke(id) },
                                                    modifier = Modifier
                                                        .align(Alignment.BottomEnd)
                                                        .padding(6.dp),
                                                )
                                            }
                                        }

                                        PhotoContextMenu(
                                            expanded = showTileMenu,
                                            onDismiss = { showTileMenu = false },
                                            isExpired = tileExpired,
                                            canOpenQuickLook = !tileExpired && (
                                                !enforceOriginalReadyGate ||
                                                    IMessageChatPresentation.resolveOriginalTapAction(tileState) ==
                                                    OriginalActionDecision.OPEN_GALLERY
                                                ),
                                            showGridToggle = true,
                                            isCurrentlyGrid = true,
                                            showLiveAction = false,
                                            isLivePlaying = false,
                                            isChinese = isChinese,
                                            messageActions = messageActions,
                                            onCopyImage = {
                                                copyImageToClipboard(
                                                    context = context,
                                                    attachmentId = id,
                                                    readyFile = tileReadyFile,
                                                    metadata = tileMeta,
                                                )
                                            },
                                            onOpenQuickLook = {
                                                activeIndex = globalIdx
                                                openOrGateAt(globalIdx, tileBoundsRef.value?.toComposeRect())
                                            },
                                            onToggleGridMode = toggleMode,
                                            onToggleLivePhoto = {},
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
    loadLiveVideoFile: (suspend (attachmentId: String) -> File?)?,
    isInVoiceCall: Boolean,
    isDeafened: Boolean,
    attachmentRetentionSeconds: Long?,
    isChinese: Boolean,
    originalState: OriginalDownloadState,
    enforceOriginalReadyGate: Boolean,
    reducedMotion: Boolean,
    isOutgoing: Boolean,
    bubblePosition: IMessageBubblePosition,
    showsTail: Boolean,
    boundsRegistry: GalleryThumbnailBoundsRegistry? = null,
    messageActions: PhotoMessageActions? = null,
    onEnqueueOriginal: () -> Unit,
    onRetryOriginal: () -> Unit,
    onAttachmentExpired: () -> Unit,
    onOpen: (originBounds: Rect?) -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val context = LocalContext.current
    val layoutDirection = LocalLayoutDirection.current
    val haptics = LocalHapticFeedback.current
    val coroutineScope = rememberCoroutineScope()
    val isTailOnRight = if (layoutDirection == LayoutDirection.Rtl) !isOutgoing else isOutgoing
    val shape: Shape = remember(showsTail, bubblePosition, isOutgoing) {
        if (showsTail) {
            IMessageBubbleShape(
                position = bubblePosition,
                isOutgoing = isOutgoing,
                showsTail = true,
                outerRadius = NeoMumbleTokens.ChatImageCornerRadius,
            )
        } else {
            RoundedCornerShape(NeoMumbleTokens.ChatImageCornerRadius)
        }
    }
    val tailPadDp = if (showsTail) NeoMumbleTokens.IMessageTailWidth else 0.dp
    var decodedSize by remember(attachmentId) { mutableStateOf<ImagePixelSize?>(null) }
    var sampledTailColors by remember(attachmentId) { mutableStateOf<SampledTailGradientColors?>(null) }
    var showContextMenu by remember(attachmentId) { mutableStateOf(false) }
    val singleOwnerKey = remember { nextThumbnailOwnerKey("single") }
    val cardBoundsRef = remember(attachmentId) { MutableBoundsRef() }
    val fallbackCardBoundsRef = remember(attachmentId) { MutableBoundsRef() }
    var isLivePlaying by remember(attachmentId) { mutableStateOf(false) }
    var liveVideoFile by remember(attachmentId) { mutableStateOf<File?>(null) }
    var hasExplicitAudioOverride by remember(attachmentId) { mutableStateOf(false) }
    var explicitMuted by remember(attachmentId) { mutableStateOf(true) }
    val currentLoadLiveVideo by rememberUpdatedState(loadLiveVideoFile)

    val isExpired = originalState is OriginalDownloadState.Expired
    DisposableEffect(boundsRegistry, singleOwnerKey, attachmentId, isExpired) {
        if (boundsRegistry != null && !isExpired) {
            boundsRegistry.registerPrimary(
                attachmentId = attachmentId,
                ownerKey = singleOwnerKey,
                fillsBounds = false,
                boundsProvider = { cardBoundsRef.value ?: fallbackCardBoundsRef.value },
            )
        }
        onDispose {
            boundsRegistry?.unregisterOwner(singleOwnerKey)
        }
    }
    val showHdrBadge = IMessageChatPresentation.shouldShowHdrBadge(metadata, isExpired)
    val showLiveBadge = IMessageChatPresentation.shouldShowLiveBadge(metadata, isExpired)
    val effectiveMuted = LivePhotoAudioPolicy.resolveEffectiveMuted(
        isInVoiceCall = isInVoiceCall,
        isDeafened = isDeafened,
        hasExplicitUserOverride = hasExplicitAudioOverride,
        explicitMutedValue = explicitMuted,
        isPreview = false,
    )

    val stopLivePlayback: () -> Unit = {
        isLivePlaying = false
        hasExplicitAudioOverride = false
        explicitMuted = true
    }

    val toggleLivePlayback: () -> Unit = {
        val loader = currentLoadLiveVideo
        if (loader != null && showLiveBadge && !isExpired) {
            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
            if (isLivePlaying) {
                stopLivePlayback()
            } else {
                hasExplicitAudioOverride = false
                explicitMuted = LivePhotoAudioPolicy.shouldStartMuted(isInVoiceCall, isDeafened)
                coroutineScope.launch {
                    val file = runCatching { loader(attachmentId) }.getOrNull()
                    if (file != null && file.isFile) {
                        liveVideoFile = file
                        isLivePlaying = true
                    }
                }
            }
        }
    }

    DisposableEffect(attachmentId) {
        onDispose {
            stopLivePlayback()
        }
    }

    // Remembered sizes let a recycled row reserve its final height before the bitmap decodes.
    val sourceSize = ImageSizeMemory.shared.resolve(
        attachmentId = attachmentId,
        metadataWidth = metadata?.width ?: 0,
        metadataHeight = metadata?.height ?: 0,
    ) ?: decodedSize
    val fitted = computeAspectFittedSize(
        sourceWidth = sourceSize?.width?.toFloat() ?: 0f,
        sourceHeight = sourceSize?.height?.toFloat() ?: 0f,
        maxWidth = NeoMumbleTokens.ChatImageMaxWidth,
        maxHeight = NeoMumbleTokens.ChatImageMaxHeight,
        fallbackWidth = 200.dp,
        fallbackHeight = 150.dp,
    )
    val cardWidth: Dp = fitted.width.coerceIn(
        NeoMumbleTokens.MinTouchTarget,
        NeoMumbleTokens.ChatImageMaxWidth,
    )
    val cardHeight: Dp = fitted.height.coerceIn(
        NeoMumbleTokens.MinTouchTarget,
        NeoMumbleTokens.ChatImageMaxHeight,
    )
    val canTapCard = !isExpired && (!enforceOriginalReadyGate ||
        IMessageChatPresentation.resolveOriginalTapAction(originalState) !=
        OriginalActionDecision.IGNORE_DOWNLOADING)
    val readyFile = originalState.readyFileOrNull
    val a11yDescription = when {
        isExpired -> IMessageChatPresentation.expiredMediaTitle(isChinese)
        enforceOriginalReadyGate ->
            "Image attachment. ${IMessageChatPresentation.originalAccessibilitySuffix(originalState)}"
        showLiveBadge -> "Live Photo, tap to open fullscreen viewer, long press to play"
        else -> "Image attachment, tap to open fullscreen viewer"
    }
    val cardCustomActions = if (isExpired) {
        emptyList()
    } else if (enforceOriginalReadyGate) {
        when (IMessageChatPresentation.resolveOriginalTapAction(originalState)) {
            OriginalActionDecision.RETRY_ORIGINAL -> listOf(
                CustomAccessibilityAction("Retry download") {
                    onRetryOriginal()
                    true
                },
            )

            OriginalActionDecision.ENQUEUE_ORIGINAL -> listOf(
                CustomAccessibilityAction("Download full-resolution image") {
                    onEnqueueOriginal()
                    true
                },
            )

            OriginalActionDecision.OPEN_GALLERY -> listOf(
                CustomAccessibilityAction("Open in viewer") {
                    onOpen((cardBoundsRef.value ?: fallbackCardBoundsRef.value)?.toComposeRect())
                    true
                },
            )

            OriginalActionDecision.IGNORE_DOWNLOADING -> emptyList()
            OriginalActionDecision.BLOCKED_EXPIRED -> emptyList()
        }
    } else {
        emptyList()
    }

    // Outer Box has NO .clickable so the Retry pill and audio toggle are true non-nested siblings!
    val tailGradientBrush = remember(showsTail, sampledTailColors, palette.labelSecondary) {
        if (!showsTail) {
            null
        } else {
            val sampled = sampledTailColors
            val colors = if (sampled != null) {
                listOf(Color(sampled.topArgb), Color(sampled.bottomArgb))
            } else {
                listOf(
                    palette.labelSecondary.copy(alpha = 0.28f),
                    palette.labelSecondary.copy(alpha = 0.38f),
                )
            }
            Brush.verticalGradient(colors = colors)
        }
    }
    Box(
        contentAlignment = Alignment.Center,
        modifier = modifier
            .size(width = cardWidth + tailPadDp, height = cardHeight)
            .onGloballyPositioned { coords ->
                fallbackCardBoundsRef.value = if (coords.isAttached) {
                    coords.boundsInRoot().toThumbnailBoundsRect()
                } else {
                    null
                }
            },
    ) {
        if (isExpired) {
            Box(
                modifier = Modifier
                    .fillMaxSize()
                    .then(
                        if (messageActions != null) {
                            Modifier.pointerInput(attachmentId) {
                                detectTapGestures(
                                    onLongPress = {
                                        haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                                        showContextMenu = true
                                    },
                                )
                            }
                        } else {
                            Modifier
                        },
                    ),
            ) {
                ExpiredMediaPlaceholderCard(
                    compact = false,
                    retentionSeconds = attachmentRetentionSeconds,
                    isChinese = isChinese,
                    cornerRadius = NeoMumbleTokens.ChatImageCornerRadius,
                    modifier = Modifier.fillMaxSize(),
                )
            }
            PhotoContextMenu(
                expanded = showContextMenu,
                onDismiss = { showContextMenu = false },
                isExpired = true,
                canOpenQuickLook = false,
                showGridToggle = false,
                isCurrentlyGrid = false,
                showLiveAction = false,
                isLivePlaying = false,
                isChinese = isChinese,
                messageActions = messageActions,
                onCopyImage = {},
                onOpenQuickLook = {},
                onToggleGridMode = {},
                onToggleLivePhoto = {},
            )
            return@Box
        }

        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier
                .fillMaxSize()
                .neoGlassShadow(palette, shape, elevation = 3.dp)
                .clip(shape)
                .then(
                    if (tailGradientBrush != null) {
                        Modifier.background(brush = tailGradientBrush)
                    } else {
                        Modifier.background(palette.clearGlassSurface)
                    },
                )
                .border(
                    width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                    color = palette.imessageSingleImageBorder,
                    shape = shape,
                )
                .pointerInput(attachmentId, canTapCard, showLiveBadge) {
                    detectTapGestures(
                        onTap = {
                            if (canTapCard) {
                                onOpen((cardBoundsRef.value ?: fallbackCardBoundsRef.value)?.toComposeRect())
                            }
                        },
                        onLongPress = {
                            haptics.performHapticFeedback(HapticFeedbackType.LongPress)
                            if (showLiveBadge && loadLiveVideoFile != null) {
                                toggleLivePlayback()
                            }
                            showContextMenu = true
                        },
                    )
                }
                .semantics {
                    contentDescription = a11yDescription
                    if (cardCustomActions.isNotEmpty()) {
                        customActions = cardCustomActions
                    }
                },
        ) {
            AttachmentThumbnailImage(
                attachmentId = attachmentId,
                loadAttachmentBytes = loadAttachmentBytes,
                readyOriginalFile = readyFile,
                contentScale = ContentScale.Fit,
                retentionSeconds = attachmentRetentionSeconds,
                isChinese = isChinese,
                cornerRadius = NeoMumbleTokens.ChatImageCornerRadius,
                sampleTailOnRight = if (showsTail) isTailOnRight else null,
                onSampledTailColors = { colors ->
                    if (colors != null) {
                        sampledTailColors = colors
                    }
                },
                onExpired = onAttachmentExpired,
                onDecoded = { w, h ->
                    val size = ImagePixelSize(w, h)
                    ImageSizeMemory.shared.put(attachmentId, size)
                    decodedSize = size
                },
                modifier = Modifier
                    .fillMaxSize()
                    .padding(
                        start = if (isOutgoing) 0.dp else tailPadDp,
                        end = if (isOutgoing) tailPadDp else 0.dp,
                    )
                    .onGloballyPositioned { coords ->
                        cardBoundsRef.value = if (coords.isAttached) {
                            coords.boundsInRoot().toThumbnailBoundsRect()
                        } else {
                            null
                        }
                    },
            )
            val activeLiveFile = liveVideoFile
            if (isLivePlaying && activeLiveFile != null) {
                LivePhotoVideoSurface(
                    videoFile = activeLiveFile,
                    muted = effectiveMuted,
                    centerCrop = false,
                    loop = false,
                    onCompleted = stopLivePlayback,
                    onError = stopLivePlayback,
                    modifier = Modifier
                        .fillMaxSize()
                        .padding(
                            start = if (isOutgoing) 0.dp else tailPadDp,
                            end = if (isOutgoing) tailPadDp else 0.dp,
                        ),
                )
            }
        }

        PhotoContextMenu(
            expanded = showContextMenu,
            onDismiss = { showContextMenu = false },
            isExpired = false,
            canOpenQuickLook = !enforceOriginalReadyGate ||
                IMessageChatPresentation.resolveOriginalTapAction(originalState) ==
                OriginalActionDecision.OPEN_GALLERY,
            showGridToggle = false,
            isCurrentlyGrid = false,
            showLiveAction = showLiveBadge && loadLiveVideoFile != null,
            isLivePlaying = isLivePlaying,
            isChinese = isChinese,
            messageActions = messageActions,
            onCopyImage = {
                copyImageToClipboard(
                    context = context,
                    attachmentId = attachmentId,
                    readyFile = readyFile,
                    metadata = metadata,
                )
            },
            onOpenQuickLook = {
                onOpen((cardBoundsRef.value ?: fallbackCardBoundsRef.value)?.toComposeRect())
            },
            onToggleGridMode = {},
            onToggleLivePhoto = toggleLivePlayback,
        )

        if (showLiveBadge) {
            LivePhotoBadgePill(
                isPlaying = isLivePlaying,
                compact = false,
                modifier = Modifier
                    .align(Alignment.TopStart)
                    .padding(8.dp),
            )
        }

        if (showHdrBadge) {
            HdrBadgePill(
                compact = false,
                modifier = Modifier
                    .align(Alignment.TopEnd)
                    .padding(8.dp),
            )
        }

        if (isLivePlaying && liveVideoFile != null) {
            LivePhotoAudioToggleButton(
                isMuted = effectiveMuted,
                isChinese = isChinese,
                compact = false,
                onToggle = {
                    hasExplicitAudioOverride = true
                    explicitMuted = !effectiveMuted
                },
                modifier = Modifier
                    .align(Alignment.BottomStart)
                    .padding(8.dp),
            )
        }

        if (enforceOriginalReadyGate) {
            OriginalDownloadBadgeOverlay(
                state = originalState,
                compact = false,
                reducedMotion = reducedMotion,
                onRetry = onRetryOriginal,
                modifier = Modifier
                    .align(Alignment.BottomEnd)
                    .padding(8.dp),
            )
        }
    }
}

/**
 * Non-nested overlay pill for eager `.original` download status (`docs/ui-reference/imessage-chat/README.md` §6):
 * - `Idle` / `Ready` -> hidden (no perpetual spinner on LRU eviction!)
 * - `Downloading` -> dark-frosted pill (`Black@0.46f`, `0.75.dp White@0.24f` border, white spinner + `"Downloading…"`)
 * - `Failed` -> red-tinted frosted clickable Retry pill (`#B71C1C@0.88f` WCAG AA >= 5.4:1 with white text `"Retry"`)
 */
@Composable
private fun OriginalDownloadBadgeOverlay(
    state: OriginalDownloadState,
    compact: Boolean,
    reducedMotion: Boolean,
    onRetry: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    val badgeKind = IMessageChatPresentation.resolveOriginalBadge(state)
    val fadeDuration = if (reducedMotion) 120 else 160

    AnimatedVisibility(
        visible = badgeKind != OriginalBadgeKind.NONE,
        enter = fadeIn(tween(durationMillis = fadeDuration)),
        exit = fadeOut(tween(durationMillis = fadeDuration)),
        modifier = modifier,
    ) {
        when (badgeKind) {
            OriginalBadgeKind.DOWNLOADING -> {
                Surface(
                    shape = g2CapsuleShape(),
                    color = palette.imessageDownloadingBadgeBg,
                    border = BorderStroke(
                        width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                        color = palette.imessageDownloadingBadgeBorder,
                    ),
                    modifier = Modifier
                        .semantics { contentDescription = "Downloading full-resolution image" },
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(if (compact) 4.dp else 5.dp),
                        modifier = Modifier.padding(
                            horizontal = if (compact) 7.dp else 8.dp,
                            vertical = if (compact) 3.5.dp else 4.dp,
                        ),
                    ) {
                        CircularProgressIndicator(
                            color = Color.White,
                            strokeWidth = 1.5.dp,
                            modifier = Modifier.size(if (compact) 10.dp else 11.dp),
                        )
                        Text(
                            text = "Downloading…",
                            color = Color.White,
                            fontSize = if (compact) 10.sp else 11.sp,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 1,
                        )
                    }
                }
            }

            OriginalBadgeKind.RETRY -> {
                Surface(
                    shape = g2CapsuleShape(),
                    color = palette.imessageRetryBadgeBg,
                    border = BorderStroke(
                        width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                        color = palette.imessageRetryBadgeBorder,
                    ),
                    modifier = Modifier
                        .clip(g2CapsuleShape())
                        .clickable(onClick = onRetry)
                        .semantics { contentDescription = "Retry downloading full-resolution image" },
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(4.dp),
                        modifier = Modifier.padding(
                            horizontal = if (compact) 7.dp else 9.dp,
                            vertical = if (compact) 3.5.dp else 4.dp,
                        ),
                    ) {
                        Icon(
                            imageVector = Icons.Default.Refresh,
                            contentDescription = null,
                            tint = Color.White,
                            modifier = Modifier.size(if (compact) 10.dp else 11.dp),
                        )
                        Text(
                            text = "Retry",
                            color = Color.White,
                            fontSize = if (compact) 10.sp else 11.sp,
                            fontWeight = FontWeight.SemiBold,
                            maxLines = 1,
                        )
                    }
                }
            }

            OriginalBadgeKind.NONE -> Unit
        }
    }
}

@Composable
private fun PhotoContextMenu(
    expanded: Boolean,
    onDismiss: () -> Unit,
    isExpired: Boolean,
    canOpenQuickLook: Boolean,
    showGridToggle: Boolean,
    isCurrentlyGrid: Boolean,
    showLiveAction: Boolean,
    isLivePlaying: Boolean,
    isChinese: Boolean,
    messageActions: PhotoMessageActions?,
    onCopyImage: () -> Unit,
    onOpenQuickLook: () -> Unit,
    onToggleGridMode: () -> Unit,
    onToggleLivePhoto: () -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val layoutToggle = if (showGridToggle) {
        if (isCurrentlyGrid) PhotoLayoutToggleAction.SHOW_AS_STACK else PhotoLayoutToggleAction.SHOW_AS_GRID
    } else {
        null
    }
    val menuState = MessageActionPolicy.resolvePhotoContextMenuState(
        isExpired = isExpired,
        canOpenQuickLook = canOpenQuickLook,
        layoutToggle = layoutToggle,
        showLivePhotoAction = showLiveAction,
        messageBody = messageActions?.messageBody.orEmpty(),
        deletedAt = messageActions?.deletedAt,
        canReact = messageActions?.onToggleReaction != null,
        canOpenMoreEmoji = messageActions?.onOpenMoreEmoji != null,
        canReply = messageActions?.onReply != null,
        canEdit = messageActions?.onEdit != null,
        canInspectReaders = messageActions?.onInspectReaders != null,
        canDelete = messageActions?.onDelete != null,
        isChinese = messageActions?.isChinese ?: isChinese,
    )
    if (!menuState.hasAnyAction) return
    val useChinese = messageActions?.isChinese ?: isChinese

    DropdownMenu(
        expanded = expanded,
        onDismissRequest = onDismiss,
        containerColor = palette.secondaryBackground,
    ) {
        if (menuState.quickReactionEmojis.isNotEmpty()) {
            Row(
                modifier = Modifier
                    .widthIn(min = 216.dp)
                    .padding(horizontal = 10.dp, vertical = 6.dp),
                horizontalArrangement = Arrangement.spacedBy(4.dp, Alignment.CenterHorizontally),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                menuState.quickReactionEmojis.forEach { emoji ->
                    Box(
                        contentAlignment = Alignment.Center,
                        modifier = Modifier
                            .size(30.dp)
                            .clip(CircleShape)
                            .background(
                                if (palette.isDark) Color.White.copy(alpha = 0.08f) else Color.Black.copy(alpha = 0.05f),
                            )
                            .clickable {
                                onDismiss()
                                messageActions?.onToggleReaction?.invoke(emoji)
                            }
                            .semantics {
                                contentDescription = if (useChinese) "回应 $emoji" else "React with $emoji"
                            },
                    ) {
                        Text(text = emoji, fontSize = 16.sp)
                    }
                }
            }
        }
        if (menuState.showsMoreEmoji) {
            DropdownMenuItem(
                text = {
                    Text(
                        text = if (useChinese) "更多表情…" else "More Emoji…",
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
                    onDismiss()
                    messageActions?.onOpenMoreEmoji?.invoke()
                },
            )
        }
        val hasFollowingMessageItems = (menuState.copyTextAction.kind != MessageCopyActionKind.NONE &&
            messageActions?.onCopyText != null) ||
            menuState.showsReply ||
            menuState.showsEdit ||
            menuState.showsReadBy ||
            menuState.showsDelete
        if ((menuState.quickReactionEmojis.isNotEmpty() || menuState.showsMoreEmoji) &&
            (hasFollowingMessageItems || menuState.hasImageActions)
        ) {
            HorizontalDivider(color = palette.glassBorder)
        }
        if (menuState.copyTextAction.kind != MessageCopyActionKind.NONE && messageActions?.onCopyText != null) {
            DropdownMenuItem(
                text = { Text(menuState.copyTextAction.label, color = palette.labelPrimary) },
                leadingIcon = {
                    Icon(
                        imageVector = Icons.Default.ContentCopy,
                        contentDescription = null,
                        tint = palette.labelSecondary,
                    )
                },
                onClick = {
                    onDismiss()
                    messageActions.onCopyText.invoke()
                },
            )
        }
        if (menuState.showsReply) {
            DropdownMenuItem(
                text = {
                    Text(
                        text = if (useChinese) "回复" else "Reply",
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
                    onDismiss()
                    messageActions?.onReply?.invoke()
                },
            )
        }
        if (menuState.showsEdit) {
            DropdownMenuItem(
                text = {
                    Text(
                        text = if (useChinese) "编辑" else "Edit",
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
                    onDismiss()
                    messageActions?.onEdit?.invoke()
                },
            )
        }
        if (menuState.showsReadBy) {
            DropdownMenuItem(
                text = {
                    Text(
                        text = if (useChinese) "查看已读人员" else "Read by…",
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
                    onDismiss()
                    messageActions?.onInspectReaders?.invoke()
                },
            )
        }
        if (menuState.showsDelete) {
            DropdownMenuItem(
                text = {
                    Text(
                        text = if (useChinese) "删除" else "Delete",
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
                    onDismiss()
                    messageActions?.onDelete?.invoke()
                },
            )
        }
        if (hasFollowingMessageItems && menuState.hasImageActions) {
            HorizontalDivider(color = palette.glassBorder)
        }
        if (menuState.showsCopyImage) {
            DropdownMenuItem(
                text = { Text("Copy Image", color = palette.labelPrimary) },
                leadingIcon = {
                    Icon(
                        imageVector = Icons.Default.ContentCopy,
                        contentDescription = null,
                        tint = palette.labelPrimary,
                    )
                },
                onClick = {
                    onDismiss()
                    onCopyImage()
                },
            )
        }
        if (!isExpired) {
            DropdownMenuItem(
                text = {
                    Text(
                        text = "Open in Quick Look",
                        color = if (canOpenQuickLook) palette.labelPrimary else palette.labelTertiary,
                    )
                },
                leadingIcon = {
                    Icon(
                        imageVector = Icons.Default.OpenInFull,
                        contentDescription = null,
                        tint = if (canOpenQuickLook) palette.labelPrimary else palette.labelTertiary,
                    )
                },
                enabled = canOpenQuickLook,
                onClick = {
                    onDismiss()
                    onOpenQuickLook()
                },
            )
        }
        if (menuState.layoutToggle != null) {
            val showAsStack = menuState.layoutToggle == PhotoLayoutToggleAction.SHOW_AS_STACK
            DropdownMenuItem(
                text = {
                    Text(
                        text = if (showAsStack) "Show as Stack" else "Show as Grid",
                        color = palette.labelPrimary,
                    )
                },
                leadingIcon = {
                    Icon(
                        imageVector = if (showAsStack) Icons.Default.Layers else Icons.Default.GridView,
                        contentDescription = null,
                        tint = palette.labelPrimary,
                    )
                },
                onClick = {
                    onDismiss()
                    onToggleGridMode()
                },
            )
        }
        if (menuState.showsLivePhotoAction) {
            HorizontalDivider(color = palette.glassBorder)
            DropdownMenuItem(
                text = {
                    Text(
                        text = if (isLivePlaying) "Stop Live Photo" else "Play Live Photo",
                        color = palette.labelPrimary,
                    )
                },
                leadingIcon = {
                    Icon(
                        imageVector = if (isLivePlaying) Icons.Default.Stop else Icons.Default.PlayArrow,
                        contentDescription = null,
                        tint = palette.labelPrimary,
                    )
                },
                onClick = {
                    onDismiss()
                    onToggleLivePhoto()
                },
            )
        }
    }
}

private fun copyImageToClipboard(
    context: Context,
    attachmentId: String,
    readyFile: File?,
    metadata: AttachmentResponse?,
) {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager ?: return
    val authority = "${context.packageName}.fileprovider"
    val hasFileProvider = runCatching {
        context.packageManager.resolveContentProvider(authority, 0) != null
    }.getOrDefault(false)
    val clip = if (hasFileProvider && readyFile != null && readyFile.isFile) {
        runCatching {
            val uri = FileProvider.getUriForFile(context, authority, readyFile)
            ClipData.newUri(context.contentResolver, "Image", uri)
        }.getOrNull()
    } else {
        null
    } ?: ClipData.newPlainText(
        "Image",
        metadata?.url?.takeIf { it.isNotBlank() } ?: attachmentId,
    )
    runCatching { clipboard.setPrimaryClip(clip) }
}

private fun sampleBottomCornerGradient(
    bitmap: Bitmap,
    isTailOnRight: Boolean,
): SampledTailGradientColors? {
    val w = bitmap.width
    val h = bitmap.height
    if (w <= 0 || h <= 0) return null
    val patchW = minOf(16, w)
    val patchH = minOf(16, h)
    val startX = if (isTailOnRight) (w - patchW).coerceAtLeast(0) else 0
    val startY = (h - patchH).coerceAtLeast(0)
    val pixels = IntArray(patchW * patchH)
    return runCatching {
        bitmap.getPixels(pixels, 0, patchW, startX, startY, patchW, patchH)
        IMessageChatPresentation.averageCornerPatchArgb(pixels, patchW, patchH)
    }.getOrNull()
}

@Composable
private fun AttachmentThumbnailImage(
    attachmentId: String,
    loadAttachmentBytes: (suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray)?,
    readyOriginalFile: File? = null,
    contentScale: ContentScale,
    retentionSeconds: Long? = null,
    isChinese: Boolean = false,
    cornerRadius: Dp = NeoMumbleTokens.ChatImageCornerRadius,
    sampleTailOnRight: Boolean? = null,
    onSampledTailColors: ((SampledTailGradientColors?) -> Unit)? = null,
    onExpired: (() -> Unit)? = null,
    onDecoded: ((width: Int, height: Int) -> Unit)? = null,
    modifier: Modifier = Modifier,
) {
    val palette = rememberNeoMumblePalette()
    var bitmap by remember(attachmentId) { mutableStateOf<ImageBitmap?>(null) }
    var isLoading by remember(attachmentId) { mutableStateOf(false) }
    var didFail by remember(attachmentId) { mutableStateOf(false) }
    var isExpired by remember(attachmentId) { mutableStateOf(false) }
    var reloadNonce by remember(attachmentId) { mutableIntStateOf(0) }
    val currentOnDecoded by rememberUpdatedState(onDecoded)
    val currentOnExpired by rememberUpdatedState(onExpired)
    val currentOnSampledTailColors by rememberUpdatedState(onSampledTailColors)

    DisposableEffect(attachmentId) {
        onDispose {
            bitmap = null
        }
    }

    // Immediate `.thumb` render while `.original` downloads in the background.
    LaunchedEffect(attachmentId, reloadNonce, loadAttachmentBytes, sampleTailOnRight) {
        if (loadAttachmentBytes == null) {
            didFail = true
            return@LaunchedEffect
        }
        val thumbKey = AttachmentBitmapCache.cacheKey(AttachmentVariant.THUMB, attachmentId)
        val cachedThumb = AttachmentBitmapCache.get(thumbKey)
        if (cachedThumb != null) {
            if (bitmap == null) {
                bitmap = cachedThumb.imageBitmap
            }
            if (sampleTailOnRight != null) {
                val sampled = withContext(Dispatchers.Default) {
                    sampleBottomCornerGradient(cachedThumb.bitmap, sampleTailOnRight)
                }
                if (sampled != null) {
                    currentOnSampledTailColors?.invoke(sampled)
                }
            }
            currentOnDecoded?.invoke(cachedThumb.width, cachedThumb.height)
            isLoading = false
            didFail = false
            return@LaunchedEffect
        }
        val cacheGen = SharedBitmapCacheRegistry.generation
        isLoading = true
        didFail = false
        try {
            val bytes = loadAttachmentBytes(attachmentId, AttachmentVariant.THUMB)
            val result = withContext(Dispatchers.Default) {
                val raw = decodeBoundedByteArrayBitmap(bytes, maxDimensionPx = THUMB_MAX_DECODE_DIMENSION_PX)
                    ?: return@withContext null
                val sampled = sampleTailOnRight?.let { right ->
                    sampleBottomCornerGradient(raw, right)
                }
                CachedBitmapEntry(
                    bitmap = raw,
                    imageBitmap = raw.asImageBitmap(),
                    byteCount = raw.allocationByteCount.coerceAtLeast(1),
                ) to sampled
            }
            if (result != null) {
                val (entry, sampled) = result
                if (SharedBitmapCacheRegistry.generation == cacheGen) {
                    AttachmentBitmapCache.put(thumbKey, entry)
                }
                if (bitmap == null) {
                    bitmap = entry.imageBitmap
                }
                if (sampled != null) {
                    currentOnSampledTailColors?.invoke(sampled)
                }
                currentOnDecoded?.invoke(entry.width, entry.height)
            } else {
                didFail = true
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (httpErr: MumboApiException.HttpError) {
            if (httpErr.isAttachmentExpired) {
                isExpired = true
                didFail = false
                currentOnExpired?.invoke()
            } else {
                didFail = true
            }
        } catch (_: Throwable) {
            didFail = true
        } finally {
            isLoading = false
        }
    }

    // Upgrade inline preview from cached local `.original` file off UI thread once Ready.
    LaunchedEffect(attachmentId, readyOriginalFile?.path, sampleTailOnRight) {
        val file = readyOriginalFile ?: return@LaunchedEffect
        val originalKey = AttachmentBitmapCache.cacheKey(AttachmentVariant.ORIGINAL, attachmentId)
        val cacheGen = SharedBitmapCacheRegistry.generation
        try {
            val result = withContext(Dispatchers.IO) {
                decodeBoundedFileBitmap(
                    file = file,
                    cacheKey = originalKey,
                    cacheGeneration = cacheGen,
                    maxDimensionPx = ORIGINAL_INLINE_MAX_DECODE_DIMENSION_PX,
                    sampleTailOnRight = sampleTailOnRight,
                )
            }
            if (result != null) {
                val (upgraded, sampled) = result
                bitmap = upgraded
                didFail = false
                if (sampled != null) {
                    currentOnSampledTailColors?.invoke(sampled)
                }
                currentOnDecoded?.invoke(upgraded.width, upgraded.height)
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (_: Throwable) {
            // Keep `.thumb` visible if local file was evicted concurrently.
        }
    }

    Box(modifier = modifier, contentAlignment = Alignment.Center) {
        val loaded = bitmap
        when {
            isExpired -> {
                ExpiredMediaPlaceholderCard(
                    compact = cornerRadius <= NeoMumbleTokens.IMessageGridCornerRadius,
                    retentionSeconds = retentionSeconds,
                    isChinese = isChinese,
                    cornerRadius = cornerRadius,
                    modifier = Modifier.fillMaxSize(),
                )
            }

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

private const val THUMB_MAX_DECODE_DIMENSION_PX = 768
private const val ORIGINAL_INLINE_MAX_DECODE_DIMENSION_PX = 1024

internal class CachedBitmapEntry(
    val bitmap: Bitmap,
    val imageBitmap: ImageBitmap,
    val byteCount: Int,
) {
    val width: Int get() = bitmap.width
    val height: Int get() = bitmap.height
}

/**
 * Shared byte-budgeted LRU cache for decoded inline `.thumb` and `.original` attachment bitmaps.
 * Automatically clears on session scope reset / disconnect and trims on `Application.onTrimMemory`
 * via [SharedBitmapCacheRegistry] (never recycling in-use Compose bitmaps).
 */
internal object AttachmentBitmapCache {
    private val cache = BoundedBitmapCache<String, CachedBitmapEntry>(
        maxBytes = computeDefaultBitmapCacheMaxBytes(),
        sizeOf = { it.byteCount },
    )

    init {
        SharedBitmapCacheRegistry.register(
            token = this,
            onClear = { cache.evictAll() },
            onTrim = { level -> cache.onTrimMemory(level) },
        )
    }

    fun cacheKey(variant: AttachmentVariant, attachmentId: String): String =
        "${variant.name}:$attachmentId"

    fun get(key: String): CachedBitmapEntry? = cache.get(key)

    fun put(key: String, entry: CachedBitmapEntry) {
        cache.put(key, entry)
    }
}

private fun decodeBoundedByteArrayBitmap(
    bytes: ByteArray,
    maxDimensionPx: Int,
): Bitmap? {
    if (bytes.isEmpty()) return null
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    val sampleSize = IMessageChatPresentation.computeInSampleSize(
        sourceWidth = bounds.outWidth,
        sourceHeight = bounds.outHeight,
        maxDimensionPx = maxDimensionPx,
    )
    val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)
}

private fun decodeBoundedFileBitmap(
    file: File,
    cacheKey: String,
    cacheGeneration: Long,
    maxDimensionPx: Int,
    sampleTailOnRight: Boolean? = null,
): Pair<ImageBitmap, SampledTailGradientColors?>? {
    val cached = AttachmentBitmapCache.get(cacheKey)
    if (cached != null) {
        val sampled = sampleTailOnRight?.let { right -> sampleBottomCornerGradient(cached.bitmap, right) }
        return cached.imageBitmap to sampled
    }
    if (!file.isFile) return null
    val path = file.absolutePath
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(path, bounds)
    val sampleSize = IMessageChatPresentation.computeInSampleSize(
        sourceWidth = bounds.outWidth,
        sourceHeight = bounds.outHeight,
        maxDimensionPx = maxDimensionPx,
    )
    val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
    val raw = BitmapFactory.decodeFile(path, opts) ?: return null
    val entry = CachedBitmapEntry(
        bitmap = raw,
        imageBitmap = raw.asImageBitmap(),
        byteCount = raw.allocationByteCount.coerceAtLeast(1),
    )
    if (SharedBitmapCacheRegistry.generation == cacheGeneration) {
        AttachmentBitmapCache.put(cacheKey, entry)
    }
    val sampled = sampleTailOnRight?.let { right -> sampleBottomCornerGradient(raw, right) }
    return entry.imageBitmap to sampled
}
