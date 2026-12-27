package com.mumbo.feature.channels.ui

import androidx.compose.runtime.Immutable
import androidx.compose.ui.geometry.Offset
import androidx.compose.ui.geometry.Rect
import androidx.compose.ui.geometry.lerp
import androidx.compose.ui.geometry.toRect
import androidx.compose.ui.layout.LayoutCoordinates
import androidx.compose.ui.layout.positionOnScreen
import androidx.compose.ui.unit.toSize
import kotlin.math.max
import kotlin.math.min

/**
 * Where a gallery image sits in the timeline, in screen coordinates.
 *
 * [fillsBounds] is true for stack cards and grid tiles, which crop the image to fill the card, and
 * false for a single image, which shows the whole picture.
 */
@Immutable
data class GalleryOrigin(
    val bounds: Rect,
    val fillsBounds: Boolean,
)

/** Transform of the gallery stage around its center, plus the crop window in stage coordinates. */
@Immutable
data class GalleryZoomTransform(
    val scale: Float,
    val translation: Offset,
    val clip: Rect?,
)

/** Matches the full-screen image to the thumbnail it opened from. */
object GalleryZoomPolicy {
    /**
     * Returns null when there is no usable thumbnail or image size; the gallery then fades instead
     * of zooming to a wrong place. [progress] is 0 at the thumbnail and 1 at full size.
     */
    fun resolve(
        origin: GalleryOrigin?,
        stage: Rect?,
        imageWidth: Float,
        imageHeight: Float,
        progress: Float,
    ): GalleryZoomTransform? {
        val source = origin?.bounds ?: return null
        if (stage == null || !isUsable(source) || !isUsable(stage)) return null
        if (!(imageWidth > 0f) || !(imageHeight > 0f)) return null

        val widthScale = source.width / imageWidth
        val heightScale = source.height / imageHeight
        val startScale = if (origin.fillsBounds) max(widthScale, heightScale) else min(widthScale, heightScale)
        val fraction = progress.coerceIn(0f, 1f)
        return GalleryZoomTransform(
            scale = startScale + (1f - startScale) * fraction,
            translation = (source.center - stage.center) * (1f - fraction),
            clip = if (origin.fillsBounds && fraction < 1f) {
                lerp(source.translate(-stage.topLeft), stage.translate(-stage.topLeft), fraction)
            } else {
                null
            },
        )
    }

    private fun isUsable(rect: Rect): Boolean = rect.isFinite && rect.width > 1f && rect.height > 1f
}

/** The thumbnail and the gallery dialog live in separate windows, so both use screen coordinates. */
internal fun LayoutCoordinates.boundsOnScreen(): Rect = size.toSize().toRect().translate(positionOnScreen())
