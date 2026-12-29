package com.mumbo.feature.channels.ui

import android.graphics.BitmapFactory
import androidx.compose.animation.core.Animatable
import androidx.compose.animation.core.Spring
import androidx.compose.animation.core.animateFloatAsState
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.border
import androidx.compose.foundation.clickable
import androidx.compose.foundation.gestures.awaitEachGesture
import androidx.compose.foundation.gestures.awaitFirstDown
import androidx.compose.foundation.gestures.calculatePan
import androidx.compose.foundation.gestures.calculateZoom
import androidx.compose.foundation.gestures.detectTapGestures
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxWithConstraints
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.offset
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.statusBarsPadding
import androidx.compose.foundation.pager.HorizontalPager
import androidx.compose.foundation.pager.rememberPagerState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.BrokenImage
import androidx.compose.material.icons.filled.ChevronLeft
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Replay
import androidx.compose.material3.Button
import androidx.compose.material3.ButtonDefaults
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableFloatStateOf
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateMapOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.rememberUpdatedState
import androidx.compose.runtime.setValue
import androidx.compose.runtime.snapshotFlow
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.alpha
import androidx.compose.ui.geometry.Offset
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
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import androidx.compose.ui.window.Dialog
import androidx.compose.ui.window.DialogProperties
import com.mumbo.core.network.AttachmentResponse
import com.mumbo.core.network.AttachmentVariant
import com.mumbo.core.network.MumboApiException
import com.mumbo.core.network.OriginalDownloadState
import com.mumbo.feature.channels.ImageSizeMemory
import com.mumbo.feature.channels.ReadReceiptPolicy
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.distinctUntilChanged
import kotlinx.coroutines.flow.drop
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.util.Locale
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.min
import kotlin.math.roundToInt

private val nextThumbnailOwnerId = AtomicLong(0L)

/**
 * Generates a unique, monotonic owner key for each mounted thumbnail composable instance.
 */
internal fun nextThumbnailOwnerKey(prefix: String): String =
    "$prefix-${nextThumbnailOwnerId.incrementAndGet()}"

/**
 * Pure float rectangle in root coordinates, kept free of Android/Compose runtime dependencies
 * so owner-scoped bounds resolution and viewport clipping can be verified in plain JVM tests.
 */
data class ThumbnailBoundsRect(
    val left: Float,
    val top: Float,
    val right: Float,
    val bottom: Float,
) {
    val width: Float get() = right - left
    val height: Float get() = bottom - top
    val centerX: Float get() = (left + right) / 2f
    val centerY: Float get() = (top + bottom) / 2f

    val isValid: Boolean
        get() = left.isFinite() && top.isFinite() && right.isFinite() && bottom.isFinite() &&
            width > 0f && height > 0f
}

/**
 * Resolved thumbnail source frame paired with its scaling mode:
 * - `fillsBounds = true`: Photo Stack cards & Grid tiles (`ContentScale.Crop` / aspect-fill).
 * - `fillsBounds = false`: Single frameless image cards (`ContentScale.Fit` / aspect-fit).
 */
data class ThumbnailSourceBoundsEntry(
    val rect: ThumbnailBoundsRect,
    val fillsBounds: Boolean,
)

/**
 * Non-Snapshot holder for layout bounds updated during scrolling so `onGloballyPositioned`
 * never triggers extra `LazyColumn` recompositions (`#677`).
 */
class MutableBoundsRef(var value: ThumbnailBoundsRect? = null)

data class GalleryTransitionGeometry(
    val scaleX: Float,
    val scaleY: Float,
    val translationX: Float,
    val translationY: Float,
    val alpha: Float,
)

private data class RegisteredBoundsEntry(
    val ownerKey: String,
    val fillsBounds: Boolean,
    val boundsProvider: () -> ThumbnailBoundsRect?,
)

/**
 * Owner-scoped live thumbnail source bounds registry mirroring Apple's
 * `MumboQuickLookFrameStore` (`#707` / `#712`):
 * - Every mounted thumbnail registers under its own stable [ownerKey]; channel switches never
 *   globally clear newly mounted target-channel entries.
 * - Primary entries (single card, front stack card, grid tile) take precedence over fallback
 *   entries (hidden sibling cards in a fanned stack).
 * - All resolved bounds are clipped to the visible `LazyColumn` viewport when provided.
 */
class GalleryThumbnailBoundsRegistry {
    private val primaryEntries = LinkedHashMap<String, MutableList<RegisteredBoundsEntry>>()
    private val fallbackEntries = LinkedHashMap<String, MutableList<RegisteredBoundsEntry>>()

    @Volatile
    private var viewportProvider: (() -> ThumbnailBoundsRect?)? = null

    fun setViewportProvider(provider: (() -> ThumbnailBoundsRect?)?) {
        viewportProvider = provider
    }

    fun registerPrimary(
        attachmentId: String,
        ownerKey: String,
        fillsBounds: Boolean,
        boundsProvider: () -> ThumbnailBoundsRect?,
    ) {
        updateEntry(primaryEntries, attachmentId, ownerKey, fillsBounds, boundsProvider)
    }

    fun registerFallback(
        attachmentId: String,
        ownerKey: String,
        fillsBounds: Boolean,
        boundsProvider: () -> ThumbnailBoundsRect?,
    ) {
        updateEntry(fallbackEntries, attachmentId, ownerKey, fillsBounds, boundsProvider)
    }

    fun unregisterOwner(ownerKey: String) {
        removeOwnerFrom(primaryEntries, ownerKey)
        removeOwnerFrom(fallbackEntries, ownerKey)
    }

    fun resolveEntry(attachmentId: String): ThumbnailSourceBoundsEntry? {
        if (attachmentId.isBlank()) return null
        val viewport = viewportProvider?.invoke()?.takeIf { it.isValid }
        var sawAlivePrimary = false

        val primaries = primaryEntries[attachmentId]
        if (primaries != null) {
            for (i in primaries.lastIndex downTo 0) {
                val entry = primaries[i]
                val raw = entry.boundsProvider() ?: continue
                sawAlivePrimary = true
                val clipped = clipBoundsToViewport(raw, viewport) ?: continue
                return ThumbnailSourceBoundsEntry(
                    rect = clipped,
                    fillsBounds = entry.fillsBounds,
                )
            }
        }

        // If an alive primary owner is currently clipped completely outside the viewport,
        // return null instead of jumping to a fallback card in another container.
        if (sawAlivePrimary) {
            return null
        }

        val fallbacks = fallbackEntries[attachmentId]
        if (fallbacks != null) {
            for (i in fallbacks.lastIndex downTo 0) {
                val entry = fallbacks[i]
                val raw = entry.boundsProvider() ?: continue
                val clipped = clipBoundsToViewport(raw, viewport) ?: continue
                return ThumbnailSourceBoundsEntry(
                    rect = clipped,
                    fillsBounds = entry.fillsBounds,
                )
            }
        }

        return null
    }

    private fun updateEntry(
        table: MutableMap<String, MutableList<RegisteredBoundsEntry>>,
        attachmentId: String,
        ownerKey: String,
        fillsBounds: Boolean,
        boundsProvider: () -> ThumbnailBoundsRect?,
    ) {
        if (attachmentId.isBlank() || ownerKey.isBlank()) return
        val list = table.getOrPut(attachmentId) { mutableListOf() }
        list.removeAll { it.ownerKey == ownerKey }
        list.add(
            RegisteredBoundsEntry(
                ownerKey = ownerKey,
                fillsBounds = fillsBounds,
                boundsProvider = boundsProvider,
            ),
        )
    }

    private fun removeOwnerFrom(
        table: MutableMap<String, MutableList<RegisteredBoundsEntry>>,
        ownerKey: String,
    ) {
        val iterator = table.entries.iterator()
        while (iterator.hasNext()) {
            val mapEntry = iterator.next()
            mapEntry.value.removeAll { it.ownerKey == ownerKey }
            if (mapEntry.value.isEmpty()) {
                iterator.remove()
            }
        }
    }
}

/**
 * Clips [bounds] against [viewport] (when valid). Returns `null` when [bounds] is invalid or
 * its visible intersection is `<= minVisiblePx` in either axis.
 */
fun clipBoundsToViewport(
    bounds: ThumbnailBoundsRect?,
    viewport: ThumbnailBoundsRect?,
    minVisiblePx: Float = 1f,
): ThumbnailBoundsRect? {
    if (bounds == null || !bounds.isValid) return null
    if (viewport == null || !viewport.isValid) return bounds
    val left = maxOf(bounds.left, viewport.left)
    val top = maxOf(bounds.top, viewport.top)
    val right = minOf(bounds.right, viewport.right)
    val bottom = minOf(bounds.bottom, viewport.bottom)
    val width = right - left
    val height = bottom - top
    if (!width.isFinite() || !height.isFinite() || width <= minVisiblePx || height <= minVisiblePx) {
        return null
    }
    return ThumbnailBoundsRect(left, top, right, bottom)
}

/**
 * Computes aspect-fitted rectangle inside [container] matching Apple's
 * `MacQuickLookPanelController.fittedScreenRect`.
 */
fun computeFittedBounds(
    sourceWidth: Float,
    sourceHeight: Float,
    container: ThumbnailBoundsRect,
): ThumbnailBoundsRect {
    if (!container.isValid) return container
    if (!sourceWidth.isFinite() || !sourceHeight.isFinite() || sourceWidth <= 0f || sourceHeight <= 0f) {
        return container
    }
    val scale = min(container.width / sourceWidth, container.height / sourceHeight)
    val fitW = sourceWidth * scale
    val fitH = sourceHeight * scale
    val left = container.centerX - fitW / 2f
    val top = container.centerY - fitH / 2f
    return ThumbnailBoundsRect(left, top, left + fitW, top + fitH)
}

/**
 * Computes open/close gallery transform between thumbnail [originEntry] and the full-screen fitted
 * image rect (`stageImageWidthPx × stageImageHeightPx`) centered at (`stageCenterX`, `stageCenterY`)
 * in root coordinates:
 * - `fillsBounds = true` (Photo Stack card / Grid tile with `ContentScale.Crop`): aspect-fill scale (`maxOf`).
 * - `fillsBounds = false` (Single frameless image with `ContentScale.Fit`): aspect-fit scale (`minOf`).
 */
fun computeGalleryTransitionGeometry(
    progress: Float,
    originEntry: ThumbnailSourceBoundsEntry?,
    sourceWidth: Float,
    sourceHeight: Float,
    stageImageWidthPx: Float,
    stageImageHeightPx: Float,
    stageCenterX: Float,
    stageCenterY: Float,
    reducedMotion: Boolean,
): GalleryTransitionGeometry {
    val safeProgress = if (progress.isFinite()) progress.coerceIn(0f, 1f) else 0f
    if (reducedMotion || originEntry == null || !originEntry.rect.isValid ||
        !stageImageWidthPx.isFinite() || !stageImageHeightPx.isFinite() ||
        stageImageWidthPx <= 0f || stageImageHeightPx <= 0f
    ) {
        return GalleryTransitionGeometry(
            scaleX = 1f,
            scaleY = 1f,
            translationX = 0f,
            translationY = 0f,
            alpha = safeProgress,
        )
    }

    val targetRect = if (originEntry.fillsBounds) {
        originEntry.rect
    } else {
        computeFittedBounds(
            sourceWidth = sourceWidth,
            sourceHeight = sourceHeight,
            container = originEntry.rect,
        )
    }

    val ratioX = targetRect.width / stageImageWidthPx
    val ratioY = targetRect.height / stageImageHeightPx
    val originScale = if (originEntry.fillsBounds) {
        maxOf(ratioX, ratioY)
    } else {
        minOf(ratioX, ratioY)
    }.coerceIn(0.15f, 1f)

    val deltaX = if (stageCenterX.isFinite() && targetRect.centerX.isFinite()) {
        targetRect.centerX - stageCenterX
    } else {
        0f
    }
    val deltaY = if (stageCenterY.isFinite() && targetRect.centerY.isFinite()) {
        targetRect.centerY - stageCenterY
    } else {
        0f
    }
    val inv = 1f - safeProgress
    val currentScale = originScale + (1f - originScale) * safeProgress
    return GalleryTransitionGeometry(
        scaleX = currentScale,
        scaleY = currentScale,
        translationX = deltaX * inv,
        translationY = deltaY * inv,
        alpha = safeProgress.coerceIn(0.15f, 1f),
    )
}

internal fun Rect.toThumbnailBoundsRect(): ThumbnailBoundsRect =
    ThumbnailBoundsRect(left = left, top = top, right = right, bottom = bottom)

internal fun ThumbnailBoundsRect.toComposeRect(): Rect =
    Rect(left = left, top = top, right = right, bottom = bottom)

private data class DecodedGalleryImage(
    val bitmap: ImageBitmap,
    val width: Int,
    val height: Int,
    val sizeBytes: Long,
    val hasGainmap: Boolean = false,
)

/**
 * Full-screen immersive black image gallery replicating Apple's `FullScreenImageGalleryView`
 * (`docs/ui-reference/neomumble/README.md` §9, `macos-image-gallery-{light,dark}.png`):
 * - `HorizontalPager` across ordered `attachmentIds`
 * - `N / M` capsule pill and `32.dp × 32.dp` close button
 * - Pinch-to-zoom (`1f..4f`), pan when zoomed, double-tap toggle (`1f`/`2f`)
 * - Vertical drag-to-dismiss (`> 120.dp`) with backdrop fade `max(0.35f, 1f - |Δy|/360)`
 * - Bottom metadata bar (`<width> × <height> · <size>`)
 * - Retry button on load failure and cleanup on dismiss
 */
@Composable
fun FullScreenImageGalleryDialog(
    attachmentIds: List<String>,
    initialIndex: Int,
    metadataById: Map<String, AttachmentResponse> = emptyMap(),
    loadAttachmentBytes: suspend (attachmentId: String, variant: AttachmentVariant) -> ByteArray,
    onDismiss: () -> Unit,
    onCleanup: () -> Unit = {},
    originBounds: Rect? = null,
    originFillsBounds: Boolean = false,
    resolveOriginBounds: ((attachmentId: String) -> ThumbnailSourceBoundsEntry?)? = null,
    reducedMotion: Boolean = false,
    readyOriginalFilesById: Map<String, File> = emptyMap(),
    originalStatesById: Map<String, OriginalDownloadState> = emptyMap(),
    loadLiveVideoFile: (suspend (attachmentId: String) -> File?)? = null,
    isInVoiceCall: Boolean = false,
    isDeafened: Boolean = false,
    attachmentRetentionSeconds: Long? = null,
    onAttachmentExpired: ((attachmentId: String) -> Unit)? = null,
) {
    if (attachmentIds.isEmpty()) {
        LaunchedEffect(Unit) { onDismiss() }
        return
    }

    val palette = rememberNeoMumblePalette()
    val isChinese = remember { ReadReceiptPolicy.isChineseLocale() }
    val safeInitialIndex = IMessageChatPresentation.clampPagerIndex(initialIndex, attachmentIds.size)
    val pagerState = rememberPagerState(
        initialPage = safeInitialIndex,
        pageCount = { attachmentIds.size },
    )
    val coroutineScope = rememberCoroutineScope()
    val density = LocalDensity.current
    val haptics = LocalHapticFeedback.current
    val dismissThresholdPx = with(density) { 120.dp.toPx() }
    val fadeDistancePx = with(density) { 360.dp.toPx() }

    val loadedImages = remember { mutableStateMapOf<String, DecodedGalleryImage>() }
    val thumbnailImages = remember { mutableStateMapOf<String, ImageBitmap>() }
    val failedIds = remember { mutableStateMapOf<String, Boolean>() }
    val expiredIds = remember { mutableStateMapOf<String, Boolean>() }
    val retryTokens = remember { mutableStateMapOf<String, Int>() }

    var scale by remember { mutableFloatStateOf(1f) }
    var panOffset by remember { mutableStateOf(Offset.Zero) }
    var dismissDragY by remember { mutableFloatStateOf(0f) }
    var isClosing by remember { mutableStateOf(false) }

    var isLivePlaying by remember { mutableStateOf(false) }
    var activeLiveVideoFile by remember { mutableStateOf<File?>(null) }
    var activeLiveVideoFileId by remember { mutableStateOf<String?>(null) }
    var liveReplayToken by remember { mutableIntStateOf(0) }
    var hasExplicitLiveAudioOverride by remember { mutableStateOf(false) }
    var explicitLiveMuted by remember { mutableStateOf(true) }

    val effectiveLiveMuted = LivePhotoAudioPolicy.resolveEffectiveMuted(
        isInVoiceCall = isInVoiceCall,
        isDeafened = isDeafened,
        hasExplicitUserOverride = hasExplicitLiveAudioOverride,
        explicitMutedValue = explicitLiveMuted,
        isPreview = false,
    )

    val stopLivePlayback: () -> Unit = {
        isLivePlaying = false
        activeLiveVideoFileId = null
        hasExplicitLiveAudioOverride = false
        explicitLiveMuted = true
    }

    val currentOnDismiss by rememberUpdatedState(onDismiss)
    val currentOnCleanup by rememberUpdatedState(onCleanup)
    val currentLoadBytes by rememberUpdatedState(loadAttachmentBytes)
    val currentReadyFiles by rememberUpdatedState(readyOriginalFilesById)
    val currentLoadLiveVideo by rememberUpdatedState(loadLiveVideoFile)
    val currentOnAttachmentExpired by rememberUpdatedState(onAttachmentExpired)
    val currentResolveOriginBounds by rememberUpdatedState(resolveOriginBounds)
    var stageCenterInRoot by remember { mutableStateOf(Offset.Unspecified) }

    // Start the zoom transition immediately (zero black hold) while seeding from cached thumbnail
    // and decoding the bounded `inSampleSize` original off the UI thread.
    val initialAttachmentId = attachmentIds.getOrNull(safeInitialIndex)
    val transitionProgress = remember { Animatable(0f) }

    LaunchedEffect(reducedMotion) {
        if (reducedMotion) {
            transitionProgress.animateTo(1f, animationSpec = tween(durationMillis = 150))
        } else {
            transitionProgress.animateTo(
                targetValue = 1f,
                animationSpec = resolveLiquidGlassSpringSpec(
                    token = LiquidGlassMotionToken.PRESENT,
                    reducedMotion = false,
                ),
            )
        }
    }

    LaunchedEffect(initialAttachmentId) {
        val targetId = initialAttachmentId ?: return@LaunchedEffect
        if (loadedImages.containsKey(targetId)) return@LaunchedEffect
        if (originalStatesById[targetId] is OriginalDownloadState.Expired) {
            expiredIds[targetId] = true
            return@LaunchedEffect
        }
        val localFile = currentReadyFiles[targetId]
        // Seed thumbnail preview immediately if disk original is not already ready.
        if (localFile == null && !thumbnailImages.containsKey(targetId)) {
            launch {
                try {
                    val thumbBytes = currentLoadBytes(targetId, AttachmentVariant.THUMB)
                    val thumbBitmap = withContext(Dispatchers.Default) {
                        decodeBoundedByteArray(thumbBytes, maxDimensionPx = 512)
                    }
                    if (thumbBitmap != null && !loadedImages.containsKey(targetId)) {
                        thumbnailImages[targetId] = thumbBitmap
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } catch (_: Throwable) {
                    // Original decode below handles final error/expired state.
                }
            }
        }
        try {
            val imageFromDisk = if (localFile != null) {
                withContext(Dispatchers.IO) {
                    decodeGalleryImageFromFile(localFile)
                }
            } else {
                null
            }
            val image = imageFromDisk ?: run {
                val bytes = currentLoadBytes(targetId, AttachmentVariant.ORIGINAL)
                withContext(Dispatchers.Default) {
                    decodeGalleryImage(bytes)
                }
            }
            if (image != null) {
                loadedImages[targetId] = image
                thumbnailImages.remove(targetId)
            } else {
                failedIds[targetId] = true
            }
        } catch (cancel: CancellationException) {
            throw cancel
        } catch (httpErr: MumboApiException.HttpError) {
            if (httpErr.isAttachmentExpired) {
                expiredIds[targetId] = true
                thumbnailImages.remove(targetId)
                currentOnAttachmentExpired?.invoke(targetId)
            } else {
                failedIds[targetId] = true
            }
        } catch (_: Throwable) {
            failedIds[targetId] = true
        }
    }

    val animatedScale by animateFloatAsState(
        targetValue = scale,
        animationSpec = resolveLiquidGlassSpringSpec(
            token = LiquidGlassMotionToken.CONTROL,
            reducedMotion = reducedMotion,
        ),
        label = "galleryScale",
    )
    val animatedDismissY by animateFloatAsState(
        targetValue = dismissDragY,
        animationSpec = resolveLiquidGlassSpringSpec(
            token = LiquidGlassMotionToken.SETTLE,
            reducedMotion = reducedMotion,
        ),
        label = "galleryDismissY",
    )

    var cleanupInvoked by remember { mutableStateOf(false) }
    val invokeCleanupOnce: () -> Unit = {
        if (!cleanupInvoked) {
            cleanupInvoked = true
            currentOnCleanup()
        }
    }

    val closeGallery: () -> Unit = {
        if (!isClosing) {
            isClosing = true
            scale = 1f
            panOffset = Offset.Zero
            coroutineScope.launch {
                try {
                    if (reducedMotion) {
                        transitionProgress.animateTo(0f, animationSpec = tween(durationMillis = 120))
                    } else {
                        transitionProgress.animateTo(
                            targetValue = 0f,
                            animationSpec = resolveLiquidGlassSpringSpec(
                                token = LiquidGlassMotionToken.QUICK_SETTLE,
                                reducedMotion = false,
                            ),
                        )
                    }
                } catch (cancel: CancellationException) {
                    throw cancel
                } finally {
                    invokeCleanupOnce()
                    currentOnDismiss()
                }
            }
        }
    }

    // Clamp page safely if `attachmentIds` shrinks while open.
    LaunchedEffect(attachmentIds.size) {
        val clamped = IMessageChatPresentation.clampPagerIndex(pagerState.currentPage, attachmentIds.size)
        if (clamped != pagerState.currentPage) {
            pagerState.scrollToPage(clamped)
        }
    }

    // Reset transform and stop Live Photo playback when changing pages.
    LaunchedEffect(pagerState.currentPage) {
        scale = 1f
        panOffset = Offset.Zero
        dismissDragY = 0f
        stopLivePlayback()
        activeLiveVideoFile = null
    }

    // Subtle haptic tick when user settles on a different page.
    LaunchedEffect(pagerState) {
        snapshotFlow { pagerState.settledPage }
            .distinctUntilChanged()
            .drop(1)
            .collect {
                haptics.performHapticFeedback(HapticFeedbackType.TextHandleMove)
            }
    }

    // Ensure decoded images map and Live Photo playback state are released on dispose.
    DisposableEffect(Unit) {
        onDispose {
            stopLivePlayback()
            activeLiveVideoFile = null
            loadedImages.clear()
            thumbnailImages.clear()
            failedIds.clear()
            expiredIds.clear()
            retryTokens.clear()
            invokeCleanupOnce()
        }
    }

    val safeProgress = transitionProgress.value.coerceIn(0f, 1f)
    val dragFade = (1f - abs(animatedDismissY) / fadeDistancePx.coerceAtLeast(1f))
        .coerceIn(0.35f, 1f)
    val backdropAlpha = dragFade * safeProgress
    val safePageIndex = IMessageChatPresentation.clampPagerIndex(pagerState.currentPage, attachmentIds.size)
    val currentId = attachmentIds.getOrNull(safePageIndex)
    val currentMeta = currentId?.let { metadataById[it] }
    val currentDecoded = currentId?.let { loadedImages[it] }
    val isCurrentExpired = currentId != null &&
        (expiredIds[currentId] == true || originalStatesById[currentId] is OriginalDownloadState.Expired)
    val latestCurrentId by rememberUpdatedState(currentId)
    val latestCurrentExpired by rememberUpdatedState(isCurrentExpired)
    val showCurrentHdr = IMessageChatPresentation.shouldShowHdrBadge(currentMeta, isCurrentExpired) ||
        (!isCurrentExpired && currentDecoded?.hasGainmap == true)
    val showCurrentLive = IMessageChatPresentation.shouldShowLiveBadge(currentMeta, isCurrentExpired)
    val enableWindowHdr = showCurrentHdr && currentDecoded?.hasGainmap == true

    val playOrReplayLivePhoto: () -> Unit = {
        val id = currentId
        val loader = currentLoadLiveVideo
        if (id != null && loader != null && showCurrentLive && !isCurrentExpired) {
            hasExplicitLiveAudioOverride = false
            explicitLiveMuted = LivePhotoAudioPolicy.shouldStartMuted(isInVoiceCall, isDeafened)
            coroutineScope.launch {
                val cached = if (activeLiveVideoFileId == id) activeLiveVideoFile else null
                val file = if (cached != null && cached.isFile) {
                    cached
                } else {
                    runCatching { loader(id) }.getOrNull()
                }
                if (latestCurrentId == id && !latestCurrentExpired && file != null && file.isFile) {
                    activeLiveVideoFileId = id
                    activeLiveVideoFile = file
                    liveReplayToken += 1
                    isLivePlaying = true
                }
            }
        }
    }
    val validOrigin = originBounds?.takeIf {
        !it.isEmpty &&
            it.width > 0f && it.height > 0f &&
            it.left.isFinite() && it.top.isFinite() &&
            it.width.isFinite() && it.height.isFinite()
    }
    val fallbackOriginEntry = remember(validOrigin, originFillsBounds) {
        validOrigin?.let {
            ThumbnailSourceBoundsEntry(
                rect = it.toThumbnailBoundsRect(),
                fillsBounds = originFillsBounds,
            )
        }
    }

    Dialog(
        onDismissRequest = closeGallery,
        properties = DialogProperties(
            usePlatformDefaultWidth = false,
            decorFitsSystemWindows = false,
        ),
    ) {
        // Runtime-gated API 34+ HDR window color mode (deterministically restored on dispose).
        HdrWindowColorModeEffect(enableHdr = enableWindowHdr)

        Box(
            modifier = Modifier
                .fillMaxSize()
                .background(Color.Black.copy(alpha = backdropAlpha))
                .statusBarsPadding()
                .navigationBarsPadding(),
        ) {
            Column(modifier = Modifier.fillMaxSize()) {
                // Top bar: N / M pill, optional LIVE/HDR pills, and 32.dp close button
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(16.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Row(
                        verticalAlignment = Alignment.CenterVertically,
                        horizontalArrangement = Arrangement.spacedBy(6.dp),
                    ) {
                        // Static fullscreen chrome outside LazyColumn uses G2 continuous capsule geometry
                        // (kept translucent dark scrim without backdrop capture to preserve API 34+ HDR gainmaps).
                        Surface(
                            shape = g2CapsuleShape(),
                            color = palette.overPhotoChromeBg,
                            border = BorderStroke(
                                width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                color = palette.imessagePhotoBadgeBorder,
                            ),
                        ) {
                            Text(
                                text = "${safePageIndex + 1} / ${attachmentIds.size}",
                                color = Color.White.copy(alpha = 0.90f),
                                fontSize = 14.sp,
                                fontWeight = FontWeight.SemiBold,
                                style = MaterialTheme.typography.labelLarge.copy(
                                    fontFeatureSettings = "tnum",
                                ),
                                modifier = Modifier.padding(horizontal = 12.dp, vertical = 6.dp),
                            )
                        }
                        if (showCurrentLive) {
                            LivePhotoBadgePill(isPlaying = isLivePlaying, compact = false)
                        }
                        if (showCurrentHdr) {
                            HdrBadgePill(compact = false)
                        }
                    }

                    Box(
                        contentAlignment = Alignment.Center,
                        modifier = Modifier
                            .size(32.dp)
                            .background(palette.overPhotoChromeBg, g2CapsuleShape())
                            .border(
                                width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                color = palette.imessagePhotoBadgeBorder,
                                shape = g2CapsuleShape(),
                            )
                            .clickable(onClick = closeGallery)
                            .semantics { contentDescription = "Close gallery" },
                    ) {
                        Icon(
                            imageVector = Icons.Default.Close,
                            contentDescription = "Close gallery",
                            tint = Color.White,
                            modifier = Modifier.size(18.dp),
                        )
                    }
                }

                // Stage
                BoxWithConstraints(
                    modifier = Modifier
                        .weight(1f)
                        .fillMaxWidth()
                        .onGloballyPositioned { coords ->
                            if (coords.isAttached) {
                                val rootRect = coords.boundsInRoot()
                                if (!rootRect.isEmpty && rootRect.width > 0f && rootRect.height > 0f) {
                                    stageCenterInRoot = rootRect.center
                                }
                            }
                        }
                        .offset {
                            // Fold the drag back in while closing so the image lands on its thumbnail.
                            val dragShare = if (isClosing) safeProgress else 1f
                            IntOffset(0, (animatedDismissY * dragShare).roundToInt())
                        },
                    contentAlignment = Alignment.Center,
                ) {
                    val stageMaxWidth = maxWidth
                    val stageMaxHeight = maxHeight
                    val maxWidthPx = with(density) { stageMaxWidth.toPx() }.coerceAtLeast(1f)
                    val maxHeightPx = with(density) { stageMaxHeight.toPx() }.coerceAtLeast(1f)

                    val currentThumbPreview = currentId?.let { thumbnailImages[it] }
                    val currentRememberedSize = remember(currentId) {
                        currentId?.let { ImageSizeMemory.shared.get(it) }
                    }
                    val currentSourceW = when {
                        currentDecoded != null && currentDecoded.width > 0 -> currentDecoded.width.toFloat()
                        currentMeta != null && currentMeta.width > 0 -> currentMeta.width.toFloat()
                        currentRememberedSize != null -> currentRememberedSize.width.toFloat()
                        currentThumbPreview != null && currentThumbPreview.width > 0 -> currentThumbPreview.width.toFloat()
                        else -> 0f
                    }
                    val currentSourceH = when {
                        currentDecoded != null && currentDecoded.height > 0 -> currentDecoded.height.toFloat()
                        currentMeta != null && currentMeta.height > 0 -> currentMeta.height.toFloat()
                        currentRememberedSize != null -> currentRememberedSize.height.toFloat()
                        currentThumbPreview != null && currentThumbPreview.height > 0 -> currentThumbPreview.height.toFloat()
                        else -> 0f
                    }
                    val (currentFitW, currentFitH) = IMessageChatPresentation.computeQuickLookFitBounds(
                        sourceWidthPx = currentSourceW,
                        sourceHeightPx = currentSourceH,
                        viewportWidthDp = stageMaxWidth.value,
                        viewportHeightDp = stageMaxHeight.value,
                        density = density.density,
                        maxFraction = IMessageChatPresentation.QUICK_LOOK_MAX_SCREEN_FRACTION,
                    )
                    val activeOriginEntry = if (currentId != null) {
                        val resolver = currentResolveOriginBounds
                        if (resolver != null) {
                            resolver(currentId)
                        } else if (safePageIndex == safeInitialIndex) {
                            fallbackOriginEntry
                        } else {
                            null
                        }
                    } else {
                        null
                    }
                    val resolvedStageCenterX = if (stageCenterInRoot != Offset.Unspecified) {
                        stageCenterInRoot.x
                    } else {
                        maxWidthPx / 2f
                    }
                    val resolvedStageCenterY = if (stageCenterInRoot != Offset.Unspecified) {
                        stageCenterInRoot.y
                    } else {
                        maxHeightPx / 2f
                    }
                    val stageTransition = computeGalleryTransitionGeometry(
                        progress = safeProgress,
                        originEntry = activeOriginEntry,
                        sourceWidth = currentSourceW,
                        sourceHeight = currentSourceH,
                        stageImageWidthPx = (currentFitW * density.density).coerceAtLeast(1f),
                        stageImageHeightPx = (currentFitH * density.density).coerceAtLeast(1f),
                        stageCenterX = resolvedStageCenterX,
                        stageCenterY = resolvedStageCenterY,
                        reducedMotion = reducedMotion,
                    )

                    HorizontalPager(
                        state = pagerState,
                        userScrollEnabled = scale <= 1.05f && !isClosing,
                        modifier = Modifier
                            .fillMaxSize()
                            .graphicsLayer {
                                scaleX = stageTransition.scaleX
                                scaleY = stageTransition.scaleY
                                translationX = stageTransition.translationX
                                translationY = stageTransition.translationY
                                alpha = stageTransition.alpha
                            },
                    ) { page ->
                        val id = attachmentIds.getOrNull(page) ?: return@HorizontalPager
                        val decoded = loadedImages[id]
                        val thumbPreview = thumbnailImages[id]
                        val failed = failedIds[id] == true
                        val expired = expiredIds[id] == true ||
                            originalStatesById[id] is OriginalDownloadState.Expired
                        val retryCount = retryTokens[id] ?: 0
                        val isCurrentPage = page == pagerState.currentPage
                        val pageMeta = metadataById[id]

                        LaunchedEffect(id, retryCount) {
                            if (id == initialAttachmentId && retryCount == 0) return@LaunchedEffect
                            if (expired || loadedImages.containsKey(id)) return@LaunchedEffect
                            failedIds.remove(id)
                            val localFile = if (retryCount == 0) currentReadyFiles[id] else null
                            if (localFile == null && !thumbnailImages.containsKey(id)) {
                                launch {
                                    try {
                                        val thumbBytes = currentLoadBytes(id, AttachmentVariant.THUMB)
                                        val thumbBitmap = withContext(Dispatchers.Default) {
                                            decodeBoundedByteArray(thumbBytes, maxDimensionPx = 512)
                                        }
                                        if (thumbBitmap != null && !loadedImages.containsKey(id)) {
                                            thumbnailImages[id] = thumbBitmap
                                        }
                                    } catch (cancel: CancellationException) {
                                        throw cancel
                                    } catch (_: Throwable) {
                                        // Ignore thumbnail errors; full decode reports failures.
                                    }
                                }
                            }
                            try {
                                val imageFromDisk = if (localFile != null) {
                                    withContext(Dispatchers.IO) {
                                        decodeGalleryImageFromFile(localFile)
                                    }
                                } else {
                                    null
                                }
                                val image = imageFromDisk ?: run {
                                    val bytes = currentLoadBytes(id, AttachmentVariant.ORIGINAL)
                                    withContext(Dispatchers.Default) {
                                        decodeGalleryImage(bytes)
                                    }
                                }
                                if (image != null) {
                                    loadedImages[id] = image
                                    thumbnailImages.remove(id)
                                } else {
                                    failedIds[id] = true
                                }
                            } catch (cancel: CancellationException) {
                                throw cancel
                            } catch (httpErr: MumboApiException.HttpError) {
                                if (httpErr.isAttachmentExpired) {
                                    expiredIds[id] = true
                                    thumbnailImages.remove(id)
                                    currentOnAttachmentExpired?.invoke(id)
                                } else {
                                    failedIds[id] = true
                                }
                            } catch (_: Throwable) {
                                failedIds[id] = true
                            }
                        }

                        val rememberedSize = remember(id) { ImageSizeMemory.shared.get(id) }
                        val sourceW = when {
                            decoded != null && decoded.width > 0 -> decoded.width.toFloat()
                            pageMeta != null && pageMeta.width > 0 -> pageMeta.width.toFloat()
                            rememberedSize != null -> rememberedSize.width.toFloat()
                            thumbPreview != null && thumbPreview.width > 0 -> thumbPreview.width.toFloat()
                            else -> 0f
                        }
                        val sourceH = when {
                            decoded != null && decoded.height > 0 -> decoded.height.toFloat()
                            pageMeta != null && pageMeta.height > 0 -> pageMeta.height.toFloat()
                            rememberedSize != null -> rememberedSize.height.toFloat()
                            thumbPreview != null && thumbPreview.height > 0 -> thumbPreview.height.toFloat()
                            else -> 0f
                        }
                        val (fitW, fitH) = IMessageChatPresentation.computeQuickLookFitBounds(
                            sourceWidthPx = sourceW,
                            sourceHeightPx = sourceH,
                            viewportWidthDp = stageMaxWidth.value,
                            viewportHeightDp = stageMaxHeight.value,
                            density = density.density,
                            maxFraction = IMessageChatPresentation.QUICK_LOOK_MAX_SCREEN_FRACTION,
                        )

                        Box(
                            modifier = Modifier
                                .fillMaxSize()
                                .padding(horizontal = 12.dp),
                            contentAlignment = Alignment.Center,
                        ) {
                            when {
                                expired -> {
                                    ExpiredMediaPlaceholderCard(
                                        compact = false,
                                        retentionSeconds = attachmentRetentionSeconds,
                                        isChinese = isChinese,
                                        cornerRadius = NeoMumbleTokens.ChatImageCornerRadius,
                                        modifier = Modifier.size(width = 240.dp, height = 180.dp),
                                    )
                                }

                                decoded != null -> {
                                    val pageScale = if (isCurrentPage) animatedScale else 1f
                                    val pageOffset = if (isCurrentPage) panOffset else Offset.Zero
                                    Image(
                                        bitmap = decoded.bitmap,
                                        contentDescription = "Full-resolution image attachment",
                                        contentScale = ContentScale.Fit,
                                        modifier = Modifier
                                            .size(width = fitW.dp, height = fitH.dp)
                                            .graphicsLayer {
                                                scaleX = pageScale
                                                scaleY = pageScale
                                                translationX = pageOffset.x
                                                translationY = pageOffset.y
                                            }
                                            .pointerInput(id, isCurrentPage) {
                                                if (!isCurrentPage) return@pointerInput
                                                detectTapGestures(
                                                    onDoubleTap = {
                                                        if (scale > 1.05f) {
                                                            scale = 1f
                                                            panOffset = Offset.Zero
                                                        } else {
                                                            scale = 2f
                                                        }
                                                    },
                                                )
                                            }
                                            .pointerInput(id, isCurrentPage, maxWidthPx, maxHeightPx) {
                                                if (!isCurrentPage) return@pointerInput
                                                val touchSlop = viewConfiguration.touchSlop
                                                awaitEachGesture {
                                                    awaitFirstDown(requireUnconsumed = false)
                                                    var verticalDismissMode = false
                                                    var totalDx = 0f
                                                    var totalDy = 0f

                                                    do {
                                                        val event = awaitPointerEvent()
                                                        val pressedCount = event.changes.count { it.pressed }
                                                        if (pressedCount == 0) break

                                                        if (pressedCount >= 2) {
                                                            val zoomChange = event.calculateZoom()
                                                            val panChange = event.calculatePan()
                                                            val nextScale = (scale * zoomChange).coerceIn(1f, 4f)
                                                            scale = nextScale
                                                            if (nextScale > 1.05f) {
                                                                val maxX = ((maxWidthPx * (nextScale - 1f)) / 2f).coerceAtLeast(0f)
                                                                val maxY = ((maxHeightPx * (nextScale - 1f)) / 2f).coerceAtLeast(0f)
                                                                panOffset = Offset(
                                                                    x = (panOffset.x + panChange.x).coerceIn(-maxX, maxX),
                                                                    y = (panOffset.y + panChange.y).coerceIn(-maxY, maxY),
                                                                )
                                                            } else {
                                                                panOffset = Offset.Zero
                                                            }
                                                            dismissDragY = 0f
                                                            event.changes.forEach { it.consume() }
                                                        } else if (scale > 1.05f) {
                                                            val panChange = event.calculatePan()
                                                            val maxX = ((maxWidthPx * (scale - 1f)) / 2f).coerceAtLeast(0f)
                                                            val maxY = ((maxHeightPx * (scale - 1f)) / 2f).coerceAtLeast(0f)
                                                            panOffset = Offset(
                                                                x = (panOffset.x + panChange.x).coerceIn(-maxX, maxX),
                                                                y = (panOffset.y + panChange.y).coerceIn(-maxY, maxY),
                                                            )
                                                            event.changes.forEach { it.consume() }
                                                        } else {
                                                            val change = event.changes.firstOrNull { it.pressed } ?: break
                                                            val delta = change.position - change.previousPosition
                                                            totalDx += delta.x
                                                            totalDy += delta.y
                                                            if (!verticalDismissMode &&
                                                                totalDy > touchSlop &&
                                                                abs(totalDy) > abs(totalDx) * 1.2f
                                                            ) {
                                                                verticalDismissMode = true
                                                            }
                                                            if (verticalDismissMode) {
                                                                dismissDragY = (dismissDragY + delta.y).coerceAtLeast(0f)
                                                                change.consume()
                                                            }
                                                        }
                                                    } while (true)

                                                    if (scale <= 1.01f) {
                                                        scale = 1f
                                                        panOffset = Offset.Zero
                                                    }
                                                    if (verticalDismissMode && dismissDragY > dismissThresholdPx) {
                                                        closeGallery()
                                                    } else {
                                                        dismissDragY = 0f
                                                    }
                                                }
                                            },
                                    )
                                    val liveFile = activeLiveVideoFile
                                    if (isCurrentPage && isLivePlaying && activeLiveVideoFileId == id && liveFile != null) {
                                        LivePhotoVideoSurface(
                                            videoFile = liveFile,
                                            muted = effectiveLiveMuted,
                                            centerCrop = false,
                                            loop = false,
                                            replayToken = liveReplayToken,
                                            onCompleted = stopLivePlayback,
                                            onError = stopLivePlayback,
                                        modifier = Modifier
                                            .size(width = fitW.dp, height = fitH.dp)
                                            .graphicsLayer {
                                                scaleX = pageScale
                                                scaleY = pageScale
                                                translationX = pageOffset.x
                                                translationY = pageOffset.y
                                            },
                                        )
                                    }
                                }

                                failed -> {
                                    Column(
                                        horizontalAlignment = Alignment.CenterHorizontally,
                                        verticalArrangement = Arrangement.spacedBy(10.dp),
                                    ) {
                                        Icon(
                                            imageVector = Icons.Default.BrokenImage,
                                            contentDescription = null,
                                            tint = Color.White.copy(alpha = 0.7f),
                                            modifier = Modifier.size(44.dp),
                                        )
                                        Text(
                                            text = "Unable to load full-resolution image",
                                            color = Color.White.copy(alpha = 0.8f),
                                            style = MaterialTheme.typography.bodyMedium,
                                        )
                                        Button(
                                            onClick = {
                                                retryTokens[id] = (retryTokens[id] ?: 0) + 1
                                            },
                                            colors = ButtonDefaults.buttonColors(
                                                containerColor = Color(0xFF0A84FF),
                                                contentColor = Color.White,
                                            ),
                                        ) {
                                            Text("Retry")
                                        }
                                    }
                                }

                                thumbPreview != null -> {
                                    Box(
                                        contentAlignment = Alignment.Center,
                                        modifier = Modifier.size(width = fitW.dp, height = fitH.dp),
                                    ) {
                                        Image(
                                            bitmap = thumbPreview,
                                            contentDescription = "Image preview loading full resolution",
                                            contentScale = ContentScale.Fit,
                                            modifier = Modifier.fillMaxSize(),
                                        )
                                        CircularProgressIndicator(
                                            color = Color.White.copy(alpha = 0.88f),
                                            strokeWidth = 2.5.dp,
                                            modifier = Modifier.size(28.dp),
                                        )
                                    }
                                }

                                else -> {
                                    CircularProgressIndicator(
                                        color = Color.White,
                                        strokeWidth = 3.dp,
                                        modifier = Modifier.size(36.dp),
                                    )
                                }
                            }
                        }
                    }

                    // Optional prev/next circle buttons (`40.dp × 40.dp`, matching `macos-image-gallery-*.png`)
                    if (attachmentIds.size > 1) {
                        val canPrev = pagerState.currentPage > 0
                        val canNext = pagerState.currentPage < attachmentIds.lastIndex
                        Row(
                            modifier = Modifier
                                .fillMaxWidth()
                                .padding(horizontal = 16.dp),
                            horizontalArrangement = Arrangement.SpaceBetween,
                            verticalAlignment = Alignment.CenterVertically,
                        ) {
                            Box(
                                contentAlignment = Alignment.Center,
                                modifier = Modifier
                                    .size(40.dp)
                                    .alpha(if (canPrev) 0.9f else 0.25f)
                                    .background(palette.overPhotoChromeBg, g2CapsuleShape())
                                    .border(
                                        width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                        color = palette.imessagePhotoBadgeBorder,
                                        shape = g2CapsuleShape(),
                                    )
                                    .clickable(enabled = canPrev) {
                                        coroutineScope.launch {
                                            pagerState.animateScrollToPage(pagerState.currentPage - 1)
                                        }
                                    }
                                    .semantics { contentDescription = "Previous image" },
                            ) {
                                Icon(
                                    imageVector = Icons.Default.ChevronLeft,
                                    contentDescription = "Previous image",
                                    tint = Color.White,
                                    modifier = Modifier.size(24.dp),
                                )
                            }

                            Box(
                                contentAlignment = Alignment.Center,
                                modifier = Modifier
                                    .size(40.dp)
                                    .alpha(if (canNext) 0.9f else 0.25f)
                                    .background(palette.overPhotoChromeBg, g2CapsuleShape())
                                    .border(
                                        width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                        color = palette.imessagePhotoBadgeBorder,
                                        shape = g2CapsuleShape(),
                                    )
                                    .clickable(enabled = canNext) {
                                        coroutineScope.launch {
                                            pagerState.animateScrollToPage(pagerState.currentPage + 1)
                                        }
                                    }
                                    .semantics { contentDescription = "Next image" },
                            ) {
                                Icon(
                                    imageVector = Icons.Default.ChevronRight,
                                    contentDescription = "Next image",
                                    tint = Color.White,
                                    modifier = Modifier.size(24.dp),
                                )
                            }
                        }
                    }
                }

                // Bottom metadata bar: <width> × <height> · <size>
                Row(
                    modifier = Modifier
                        .fillMaxWidth()
                        .padding(horizontal = 16.dp, vertical = 12.dp),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(8.dp),
                ) {
                    val width = currentMeta?.width ?: currentDecoded?.width
                    val height = currentMeta?.height ?: currentDecoded?.height
                    val sizeBytes = currentMeta?.sizeBytes ?: currentDecoded?.sizeBytes
                    if (width != null && height != null && sizeBytes != null) {
                        Text(
                            text = "$width × $height",
                            color = Color.White.copy(alpha = 0.8f),
                            fontSize = 12.sp,
                            style = MaterialTheme.typography.labelSmall.copy(
                                fontFeatureSettings = "tnum",
                            ),
                        )
                        Text(
                            text = "·",
                            color = Color.White.copy(alpha = 0.4f),
                            fontSize = 12.sp,
                        )
                        Text(
                            text = formatAttachmentByteCount(sizeBytes),
                            color = Color.White.copy(alpha = 0.8f),
                            fontSize = 12.sp,
                            style = MaterialTheme.typography.labelSmall.copy(
                                fontFeatureSettings = "tnum",
                            ),
                        )
                    }
                    Spacer(modifier = Modifier.weight(1f))
                    if (showCurrentLive && loadLiveVideoFile != null && !isCurrentExpired) {
                        if (isLivePlaying && activeLiveVideoFile != null) {
                            LivePhotoAudioToggleButton(
                                isMuted = effectiveLiveMuted,
                                isChinese = isChinese,
                                compact = false,
                                onToggle = {
                                    hasExplicitLiveAudioOverride = true
                                    explicitLiveMuted = !effectiveLiveMuted
                                },
                            )
                        }
                        Surface(
                            shape = g2CapsuleShape(),
                            color = palette.overPhotoChromeBg,
                            border = BorderStroke(
                                width = NeoMumbleTokens.IMessageSingleImageStrokeWidth,
                                color = palette.imessagePhotoBadgeBorder,
                            ),
                            modifier = Modifier
                                .clickable(onClick = playOrReplayLivePhoto)
                                .semantics {
                                    contentDescription = if (isChinese) "重播实况照片" else "Replay Live Photo"
                                },
                        ) {
                            Row(
                                verticalAlignment = Alignment.CenterVertically,
                                horizontalArrangement = Arrangement.spacedBy(4.dp),
                                modifier = Modifier.padding(horizontal = 10.dp, vertical = 5.dp),
                            ) {
                                Icon(
                                    imageVector = Icons.Default.Replay,
                                    contentDescription = null,
                                    tint = Color.White,
                                    modifier = Modifier.size(14.dp),
                                )
                                Text(
                                    text = if (isChinese) "重播" else "Replay",
                                    color = Color.White,
                                    fontSize = 11.sp,
                                    fontWeight = FontWeight.SemiBold,
                                )
                            }
                        }
                    } else {
                        Text(
                            text = "Double-tap to zoom",
                            color = Color.White.copy(alpha = 0.55f),
                            fontSize = 11.sp,
                        )
                    }
                }
            }
        }
    }
}

private fun decodeBoundedByteArray(bytes: ByteArray, maxDimensionPx: Int): ImageBitmap? {
    if (bytes.isEmpty()) return null
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    val sampleSize = IMessageChatPresentation.computeInSampleSize(
        sourceWidth = bounds.outWidth,
        sourceHeight = bounds.outHeight,
        maxDimensionPx = maxDimensionPx,
    )
    val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
    return BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts)?.asImageBitmap()
}

private fun decodeGalleryImageFromFile(file: File): DecodedGalleryImage? {
    if (!file.isFile) return null
    val path = file.absolutePath
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeFile(path, bounds)
    val sampleSize = IMessageChatPresentation.computeInSampleSize(
        sourceWidth = bounds.outWidth,
        sourceHeight = bounds.outHeight,
        maxDimensionPx = IMessageChatPresentation.QUICK_LOOK_MAX_DECODE_DIMENSION_PX,
    )
    val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
    val bitmap = BitmapFactory.decodeFile(path, opts) ?: return null
    val width = if (bounds.outWidth > 0) bounds.outWidth else bitmap.width
    val height = if (bounds.outHeight > 0) bounds.outHeight else bitmap.height
    return DecodedGalleryImage(
        bitmap = bitmap.asImageBitmap(),
        width = width,
        height = height,
        sizeBytes = file.length(),
        hasGainmap = bitmapHasGainmap(bitmap),
    )
}

private fun decodeGalleryImage(bytes: ByteArray): DecodedGalleryImage? {
    if (bytes.isEmpty()) return null
    val bounds = BitmapFactory.Options().apply { inJustDecodeBounds = true }
    BitmapFactory.decodeByteArray(bytes, 0, bytes.size, bounds)
    val sampleSize = IMessageChatPresentation.computeInSampleSize(
        sourceWidth = bounds.outWidth,
        sourceHeight = bounds.outHeight,
        maxDimensionPx = IMessageChatPresentation.QUICK_LOOK_MAX_DECODE_DIMENSION_PX,
    )
    val opts = BitmapFactory.Options().apply { inSampleSize = sampleSize }
    val bitmap = BitmapFactory.decodeByteArray(bytes, 0, bytes.size, opts) ?: return null
    val width = if (bounds.outWidth > 0) bounds.outWidth else bitmap.width
    val height = if (bounds.outHeight > 0) bounds.outHeight else bitmap.height
    return DecodedGalleryImage(
        bitmap = bitmap.asImageBitmap(),
        width = width,
        height = height,
        sizeBytes = bytes.size.toLong(),
        hasGainmap = bitmapHasGainmap(bitmap),
    )
}

internal fun formatAttachmentByteCount(bytes: Long): String {
    if (bytes < 1024L) return "$bytes B"
    val kb = bytes / 1024.0
    if (kb < 1024.0) return String.format(Locale.US, "%.0f KB", kb)
    val mb = kb / 1024.0
    return String.format(Locale.US, "%.1f MB", mb)
}
