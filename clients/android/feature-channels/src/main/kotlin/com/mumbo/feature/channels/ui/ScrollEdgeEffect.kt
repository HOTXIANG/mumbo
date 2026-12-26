package com.mumbo.feature.channels.ui

import android.graphics.RenderEffect as AndroidRenderEffect
import android.graphics.Shader
import android.os.Build
import androidx.annotation.RequiresApi
import androidx.compose.foundation.ScrollState
import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.lazy.LazyListState
import androidx.compose.runtime.Composable
import androidx.compose.runtime.derivedStateOf
import androidx.compose.runtime.getValue
import androidx.compose.runtime.remember
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Brush
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asComposeRenderEffect
import androidx.compose.ui.graphics.graphicsLayer
import androidx.compose.ui.platform.LocalDensity
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp

/**
 * Scroll-edge fade/blur overlay style replicating Apple's `MumboScrollEdgeStyle` (`#549`).
 */
enum class MumboScrollEdgeStyle {
    SOFT,
    HIDDEN,
}

@RequiresApi(Build.VERSION_CODES.S)
private object ScrollEdgeBlurApi31 {
    fun createBlurEffect(radiusPx: Float): androidx.compose.ui.graphics.RenderEffect =
        AndroidRenderEffect.createBlurEffect(
            radiusPx.coerceAtLeast(0.5f),
            radiusPx.coerceAtLeast(0.5f),
            Shader.TileMode.CLAMP,
        ).asComposeRenderEffect()
}

/**
 * Computes `(topEdgeAlpha, bottomEdgeAlpha)` dynamically from a [LazyListState].
 * Strictly returns `0f` at exact top/bottom edges and when [hasContent] is `false`.
 */
@Composable
fun rememberLazyListScrollEdgeAlphas(
    listState: LazyListState,
    hasContent: Boolean,
    rampPx: Float,
): Pair<Float, Float> {
    val topAlpha by remember(listState, hasContent, rampPx) {
        derivedStateOf {
            val total = listState.layoutInfo.totalItemsCount
            val hasItems = hasContent && total > 0
            val offsetPx = if (listState.firstVisibleItemIndex > 0) {
                rampPx
            } else {
                listState.firstVisibleItemScrollOffset.toFloat()
            }
            IMessageChatPresentation.computeScrollEdgeAlpha(
                hasContent = hasItems,
                canScroll = listState.canScrollBackward,
                scrollOffsetPx = offsetPx,
                rampPx = rampPx,
            )
        }
    }
    val bottomAlpha by remember(listState, hasContent, rampPx) {
        derivedStateOf {
            val layoutInfo = listState.layoutInfo
            val total = layoutInfo.totalItemsCount
            val hasItems = hasContent && total > 0
            val lastVisible = layoutInfo.visibleItemsInfo.lastOrNull()
            val offsetPx = when {
                !hasItems || lastVisible == null -> 0f
                lastVisible.index < total - 1 -> rampPx
                else -> ((lastVisible.offset + lastVisible.size) - layoutInfo.viewportEndOffset)
                    .toFloat()
                    .coerceAtLeast(0f)
            }
            IMessageChatPresentation.computeScrollEdgeAlpha(
                hasContent = hasItems,
                canScroll = listState.canScrollForward,
                scrollOffsetPx = offsetPx,
                rampPx = rampPx,
            )
        }
    }
    return topAlpha to bottomAlpha
}

/**
 * Computes `(topEdgeAlpha, bottomEdgeAlpha)` dynamically from a [ScrollState].
 * Strictly returns `0f` at exact top/bottom edges and when content does not overflow.
 */
@Composable
fun rememberScrollStateEdgeAlphas(
    scrollState: ScrollState,
    hasContent: Boolean = true,
    rampPx: Float,
): Pair<Float, Float> {
    val topAlpha by remember(scrollState, hasContent, rampPx) {
        derivedStateOf {
            IMessageChatPresentation.computeScrollEdgeAlpha(
                hasContent = hasContent && scrollState.maxValue > 0,
                canScroll = scrollState.canScrollBackward,
                scrollOffsetPx = scrollState.value.toFloat(),
                rampPx = rampPx,
            )
        }
    }
    val bottomAlpha by remember(scrollState, hasContent, rampPx) {
        derivedStateOf {
            IMessageChatPresentation.computeScrollEdgeAlpha(
                hasContent = hasContent && scrollState.maxValue > 0,
                canScroll = scrollState.canScrollForward,
                scrollOffsetPx = (scrollState.maxValue - scrollState.value).toFloat(),
                rampPx = rampPx,
            )
        }
    }
    return topAlpha to bottomAlpha
}

/**
 * Soft Liquid Glass scroll-edge blur/fade overlay (`#549` parity, `minSdk = 24`):
 * - Uses API 31+ (`Build.VERSION_CODES.S`) `RenderEffect` blur-assisted edge treatment.
 * - Falls back cleanly to a smooth layered 5-stop alpha gradient scrim on API 24–30.
 * - Does NOT intercept touch or scroll events.
 * - Renders nothing when [style] is [MumboScrollEdgeStyle.HIDDEN], [hasContent] is `false`,
 *   or when the list is strictly at the top/bottom edge (`alpha == 0f`).
 */
@Composable
fun MumboScrollEdgeOverlay(
    topEdgeAlpha: Float,
    bottomEdgeAlpha: Float,
    edgeColor: Color,
    hasContent: Boolean = true,
    style: MumboScrollEdgeStyle = MumboScrollEdgeStyle.SOFT,
    topEdgeHeight: Dp = NeoMumbleTokens.ScrollEdgeHeight,
    bottomEdgeHeight: Dp = NeoMumbleTokens.ScrollEdgeHeight,
    modifier: Modifier = Modifier,
) {
    if (!hasContent || style == MumboScrollEdgeStyle.HIDDEN) return
    val clampedTop = topEdgeAlpha.coerceIn(0f, 1f)
    val clampedBottom = bottomEdgeAlpha.coerceIn(0f, 1f)
    if (clampedTop <= 0.001f && clampedBottom <= 0.001f) return

    val density = LocalDensity.current
    val reducedTransparency = LocalReducedTransparency.current
    val useApi31Blur = resolveScrollEdgeUsesBlur(
        sdkInt = Build.VERSION.SDK_INT,
        reducedTransparency = reducedTransparency,
    )
    val blurRadiusPx = with(density) { NeoMumbleTokens.ScrollEdgeMaxBlurDp.toPx() }

    Box(modifier = modifier) {
        if (clampedTop > 0.001f && topEdgeHeight > 0.dp) {
            SoftScrollEdgeBand(
                color = edgeColor,
                alpha = clampedTop,
                height = topEdgeHeight,
                fromTop = true,
                useApi31Blur = useApi31Blur,
                blurRadiusPx = blurRadiusPx,
                modifier = Modifier.align(Alignment.TopCenter),
            )
        }
        if (clampedBottom > 0.001f && bottomEdgeHeight > 0.dp) {
            SoftScrollEdgeBand(
                color = edgeColor,
                alpha = clampedBottom,
                height = bottomEdgeHeight,
                fromTop = false,
                useApi31Blur = useApi31Blur,
                blurRadiusPx = blurRadiusPx,
                modifier = Modifier.align(Alignment.BottomCenter),
            )
        }
    }
}

/**
 * Convenience [MumboScrollEdgeOverlay] bound directly to a [LazyListState].
 */
@Composable
fun MumboScrollEdgeOverlay(
    listState: LazyListState,
    edgeColor: Color,
    hasContent: Boolean = true,
    style: MumboScrollEdgeStyle = MumboScrollEdgeStyle.SOFT,
    topEdgeHeight: Dp = NeoMumbleTokens.ScrollEdgeHeight,
    bottomEdgeHeight: Dp = NeoMumbleTokens.ScrollEdgeHeight,
    modifier: Modifier = Modifier,
) {
    val density = LocalDensity.current
    val rampPx = with(density) { NeoMumbleTokens.ScrollEdgeHeight.toPx() }.coerceAtLeast(1f)
    val (topAlpha, bottomAlpha) = rememberLazyListScrollEdgeAlphas(
        listState = listState,
        hasContent = hasContent,
        rampPx = rampPx,
    )
    MumboScrollEdgeOverlay(
        topEdgeAlpha = topAlpha,
        bottomEdgeAlpha = bottomAlpha,
        edgeColor = edgeColor,
        hasContent = hasContent,
        style = style,
        topEdgeHeight = topEdgeHeight,
        bottomEdgeHeight = bottomEdgeHeight,
        modifier = modifier,
    )
}

/**
 * Convenience [MumboScrollEdgeOverlay] bound directly to a [ScrollState].
 */
@Composable
fun MumboScrollEdgeOverlay(
    scrollState: ScrollState,
    edgeColor: Color,
    hasContent: Boolean = true,
    style: MumboScrollEdgeStyle = MumboScrollEdgeStyle.SOFT,
    topEdgeHeight: Dp = NeoMumbleTokens.ScrollEdgeHeight,
    bottomEdgeHeight: Dp = NeoMumbleTokens.ScrollEdgeHeight,
    modifier: Modifier = Modifier,
) {
    val density = LocalDensity.current
    val rampPx = with(density) { NeoMumbleTokens.ScrollEdgeHeight.toPx() }.coerceAtLeast(1f)
    val (topAlpha, bottomAlpha) = rememberScrollStateEdgeAlphas(
        scrollState = scrollState,
        hasContent = hasContent,
        rampPx = rampPx,
    )
    MumboScrollEdgeOverlay(
        topEdgeAlpha = topAlpha,
        bottomEdgeAlpha = bottomAlpha,
        edgeColor = edgeColor,
        hasContent = hasContent,
        style = style,
        topEdgeHeight = topEdgeHeight,
        bottomEdgeHeight = bottomEdgeHeight,
        modifier = modifier,
    )
}

@Composable
private fun SoftScrollEdgeBand(
    color: Color,
    alpha: Float,
    height: Dp,
    fromTop: Boolean,
    useApi31Blur: Boolean,
    blurRadiusPx: Float,
    modifier: Modifier = Modifier,
) {
    val stops = if (fromTop) {
        listOf(
            color.copy(alpha = 0.94f * alpha),
            color.copy(alpha = 0.68f * alpha),
            color.copy(alpha = 0.36f * alpha),
            color.copy(alpha = 0.12f * alpha),
            Color.Transparent,
        )
    } else {
        listOf(
            Color.Transparent,
            color.copy(alpha = 0.12f * alpha),
            color.copy(alpha = 0.36f * alpha),
            color.copy(alpha = 0.68f * alpha),
            color.copy(alpha = 0.94f * alpha),
        )
    }
    Box(
        modifier = modifier
            .fillMaxWidth()
            .height(height),
    ) {
        if (useApi31Blur) {
            val featherStops = if (fromTop) {
                listOf(color.copy(alpha = 0.55f * alpha), Color.Transparent)
            } else {
                listOf(Color.Transparent, color.copy(alpha = 0.55f * alpha))
            }
            Spacer(
                modifier = Modifier
                    .fillMaxWidth()
                    .height(height)
                    .graphicsLayer {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                            renderEffect = ScrollEdgeBlurApi31.createBlurEffect(blurRadiusPx * alpha)
                        }
                    }
                    .background(Brush.verticalGradient(colors = featherStops)),
            )
        }
        Spacer(
            modifier = Modifier
                .fillMaxWidth()
                .height(height)
                .background(Brush.verticalGradient(colors = stops)),
        )
    }
}
