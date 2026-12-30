package com.mumbo.core.voice

import android.content.Context
import android.graphics.Bitmap
import android.graphics.BlurMaskFilter
import android.graphics.Canvas
import android.graphics.Paint
import android.graphics.Path
import android.graphics.PorterDuff
import android.graphics.PorterDuffXfermode
import android.graphics.RectF
import java.util.EnumMap
import kotlin.math.roundToInt

/**
 * Renders and caches the 4 NeoMumble person-silhouette large icons for the ongoing Android voice
 * notification, matching `docs/ui-reference/tray-speaking-indicator/README.md`:
 * - `SPEAKING`: `#34C759` silhouette with two-layer soft green outer glow
 * - `MUTED`: `#FF9500` silhouette with compact bottom-right `mic.slash` badge & transparent cutout moat
 * - `DEAFENED`: `#FF3B30` silhouette with compact bottom-right `speaker.slash` badge & transparent cutout moat
 * - `IDLE`: neutral gray silhouette without glow or badge
 *
 * Bitmaps are bounded to at most 4 cached entries (rebuilt only if target pixel size changes) so
 * repeated notification updates perform zero bitmap allocations.
 */
object VoiceNotificationIconRenderer {

    private const val REFERENCE_CANVAS_PT = 22f
    private const val LARGE_ICON_DP = 64f
    private const val MIN_ICON_PX = 64
    private const val MAX_ICON_PX = 192
    private const val OPAQUE_ALPHA_MASK = 0xFF000000.toInt()

    // Canonical glow opacities scaled from `MumboTalkingAvatarStyle` / `MumboTrayIconRenderer`.
    private const val OUTER_GLOW_ALPHA = 0.72f
    private const val INNER_GLOW_ALPHA = 0.50f
    private const val OUTER_GLOW_BLUR_PT = 2.6f
    private const val INNER_GLOW_BLUR_PT = 1.2f

    private val bitmapCache: EnumMap<VoiceNotificationIconState, Bitmap> =
        EnumMap(VoiceNotificationIconState::class.java)
    private var cachedSizePx: Int = 0

    /** Maps a resolved notification state to its monochrome white alpha-masked small-icon drawable. */
    fun smallIconResId(state: VoiceNotificationIconState): Int = when (state) {
        VoiceNotificationIconState.DEAFENED -> R.drawable.ic_mumbo_voice_person_deafened
        VoiceNotificationIconState.MUTED -> R.drawable.ic_mumbo_voice_person_muted
        VoiceNotificationIconState.SPEAKING -> R.drawable.ic_mumbo_voice_person_speaking
        VoiceNotificationIconState.IDLE -> R.drawable.ic_mumbo_voice_person_idle
    }

    /** Returns the cached colored large-icon [Bitmap] for [state] sized cleanly for [context]. */
    @Synchronized
    fun getLargeIcon(context: Context, state: VoiceNotificationIconState): Bitmap {
        val density = context.resources.displayMetrics.density.takeIf { it > 0f } ?: 1f
        val sizePx = (LARGE_ICON_DP * density).roundToInt().coerceIn(MIN_ICON_PX, MAX_ICON_PX)
        if (sizePx != cachedSizePx) {
            bitmapCache.clear()
            cachedSizePx = sizePx
        }
        return bitmapCache.getOrPut(state) { renderLargeIcon(state, sizePx) }
    }

    /** Releases cached bitmaps (for memory-trim or test teardown if needed). */
    @Synchronized
    fun clearCache() {
        bitmapCache.clear()
        cachedSizePx = 0
    }

    private fun renderLargeIcon(state: VoiceNotificationIconState, sizePx: Int): Bitmap {
        val bitmap = Bitmap.createBitmap(sizePx, sizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        val scale = sizePx / REFERENCE_CANVAS_PT

        val hasBadge = state == VoiceNotificationIconState.MUTED ||
            state == VoiceNotificationIconState.DEAFENED
        // Mirror Apple's `(-1.0, +0.5)` bottom-left offset in Android top-left coordinates.
        val offsetX = if (hasBadge) -1.0f * scale else 0f
        val offsetY = if (hasBadge) -0.5f * scale else 0f

        val baseColor = when (state) {
            VoiceNotificationIconState.DEAFENED -> OPAQUE_ALPHA_MASK or VoiceNotificationColors.DEAFENED_RGB
            VoiceNotificationIconState.MUTED -> OPAQUE_ALPHA_MASK or VoiceNotificationColors.MUTED_RGB
            VoiceNotificationIconState.SPEAKING -> OPAQUE_ALPHA_MASK or VoiceNotificationColors.SPEAKING_RGB
            VoiceNotificationIconState.IDLE -> VoiceNotificationColors.IDLE_NEUTRAL_ARGB
        }

        val silhouettePath = buildPersonSilhouettePath(scale, offsetX, offsetY)

        if (state == VoiceNotificationIconState.SPEAKING) {
            drawSilhouetteGlow(canvas, silhouettePath, baseColor, OUTER_GLOW_BLUR_PT * scale, OUTER_GLOW_ALPHA)
            drawSilhouetteGlow(canvas, silhouettePath, baseColor, INNER_GLOW_BLUR_PT * scale, INNER_GLOW_ALPHA)
        }

        val solidPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            color = baseColor
        }
        canvas.drawPath(silhouettePath, solidPaint)

        when (state) {
            VoiceNotificationIconState.MUTED -> drawMutedBadge(canvas, scale, baseColor)
            VoiceNotificationIconState.DEAFENED -> drawDeafenedBadge(canvas, scale, baseColor)
            VoiceNotificationIconState.SPEAKING,
            VoiceNotificationIconState.IDLE,
            -> Unit
        }

        return bitmap
    }

    private fun drawSilhouetteGlow(
        canvas: Canvas,
        path: Path,
        color: Int,
        blurRadiusPx: Float,
        alphaFraction: Float,
    ) {
        val glowPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            this.color = color
            alpha = (alphaFraction * 255f).roundToInt().coerceIn(0, 255)
            maskFilter = BlurMaskFilter(blurRadiusPx.coerceAtLeast(0.5f), BlurMaskFilter.Blur.NORMAL)
        }
        canvas.drawPath(path, glowPaint)
    }

    private fun buildPersonSilhouettePath(scale: Float, offsetX: Float, offsetY: Float): Path {
        val cx = 11.0f * scale + offsetX
        val headCy = 7.75f * scale + offsetY
        val headRadius = 2.95f * scale

        val shouldersLeft = 5.2f * scale + offsetX
        val shouldersRight = 16.8f * scale + offsetX
        val shouldersTop = 11.9f * scale + offsetY
        val shouldersBottom = 17.55f * scale + offsetY
        val cornerRadius = 0.9f * scale

        return Path().apply {
            addCircle(cx, headCy, headRadius, Path.Direction.CW)
            val shoulders = Path().apply {
                moveTo(shouldersLeft, shouldersBottom - cornerRadius)
                cubicTo(
                    shouldersLeft,
                    shouldersTop + 1.9f * scale,
                    cx - 2.9f * scale,
                    shouldersTop,
                    cx,
                    shouldersTop,
                )
                cubicTo(
                    cx + 2.9f * scale,
                    shouldersTop,
                    shouldersRight,
                    shouldersTop + 1.9f * scale,
                    shouldersRight,
                    shouldersBottom - cornerRadius,
                )
                quadTo(shouldersRight, shouldersBottom, shouldersRight - cornerRadius, shouldersBottom)
                lineTo(shouldersLeft + cornerRadius, shouldersBottom)
                quadTo(shouldersLeft, shouldersBottom, shouldersLeft, shouldersBottom - cornerRadius)
                close()
            }
            addPath(shoulders)
        }
    }

    private fun clearBadgeMoat(canvas: Canvas, cx: Float, cy: Float, radius: Float) {
        val clearPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            xfermode = PorterDuffXfermode(PorterDuff.Mode.CLEAR)
        }
        canvas.drawCircle(cx, cy, radius, clearPaint)
    }

    private fun drawMutedBadge(canvas: Canvas, scale: Float, color: Int) {
        val badgeCx = 15.6f * scale
        val badgeCy = 15.8f * scale
        clearBadgeMoat(canvas, badgeCx, badgeCy, 4.6f * scale)

        val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            this.color = color
        }
        val strokePaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            this.color = color
            strokeWidth = 1.0f * scale
            strokeCap = Paint.Cap.ROUND
            strokeJoin = Paint.Join.ROUND
        }

        // Upright microphone capsule.
        val capsuleRect = RectF(
            badgeCx - 1.15f * scale,
            badgeCy - 3.0f * scale,
            badgeCx + 1.15f * scale,
            badgeCy + 0.65f * scale,
        )
        canvas.drawRoundRect(capsuleRect, 1.15f * scale, 1.15f * scale, fillPaint)

        // U-cradle, stem, and base.
        val cradleRect = RectF(
            badgeCx - 2.35f * scale,
            badgeCy - 1.85f * scale,
            badgeCx + 2.35f * scale,
            badgeCy + 1.9f * scale,
        )
        canvas.drawArc(cradleRect, 0f, 180f, false, strokePaint)
        canvas.drawLine(badgeCx, badgeCy + 1.9f * scale, badgeCx, badgeCy + 3.15f * scale, strokePaint)
        canvas.drawLine(
            badgeCx - 1.35f * scale,
            badgeCy + 3.15f * scale,
            badgeCx + 1.35f * scale,
            badgeCy + 3.15f * scale,
            strokePaint,
        )

        drawSlashWithClearGap(canvas, badgeCx, badgeCy, 2.95f * scale, scale, color)
    }

    private fun drawDeafenedBadge(canvas: Canvas, scale: Float, color: Int) {
        val badgeCx = 15.6f * scale
        val badgeCy = 15.8f * scale
        clearBadgeMoat(canvas, badgeCx, badgeCy, 4.6f * scale)

        val fillPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.FILL
            this.color = color
        }
        val speakerPath = Path().apply {
            moveTo(badgeCx - 2.75f * scale, badgeCy - 1.25f * scale)
            lineTo(badgeCx - 1.05f * scale, badgeCy - 1.25f * scale)
            lineTo(badgeCx + 1.35f * scale, badgeCy - 3.1f * scale)
            lineTo(badgeCx + 1.35f * scale, badgeCy + 3.1f * scale)
            lineTo(badgeCx - 1.05f * scale, badgeCy + 1.25f * scale)
            lineTo(badgeCx - 2.75f * scale, badgeCy + 1.25f * scale)
            close()
        }
        canvas.drawPath(speakerPath, fillPaint)

        drawSlashWithClearGap(canvas, badgeCx, badgeCy, 2.95f * scale, scale, color)
    }

    private fun drawSlashWithClearGap(
        canvas: Canvas,
        cx: Float,
        cy: Float,
        halfSpan: Float,
        scale: Float,
        color: Int,
    ) {
        val clearSlashPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            strokeWidth = 2.0f * scale
            strokeCap = Paint.Cap.ROUND
            xfermode = PorterDuffXfermode(PorterDuff.Mode.CLEAR)
        }
        val slashPaint = Paint(Paint.ANTI_ALIAS_FLAG).apply {
            style = Paint.Style.STROKE
            this.color = color
            strokeWidth = 1.05f * scale
            strokeCap = Paint.Cap.ROUND
        }
        canvas.drawLine(cx - halfSpan, cy - halfSpan, cx + halfSpan, cy + halfSpan, clearSlashPaint)
        canvas.drawLine(cx - halfSpan, cy - halfSpan, cx + halfSpan, cy + halfSpan, slashPaint)
    }
}
