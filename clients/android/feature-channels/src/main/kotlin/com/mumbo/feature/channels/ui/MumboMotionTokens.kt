package com.mumbo.feature.channels.ui

import androidx.compose.animation.ContentTransform
import androidx.compose.animation.EnterTransition
import androidx.compose.animation.ExitTransition
import androidx.compose.animation.core.FastOutSlowInEasing
import androidx.compose.animation.core.FiniteAnimationSpec
import androidx.compose.animation.core.spring
import androidx.compose.animation.core.tween
import androidx.compose.animation.expandHorizontally
import androidx.compose.animation.expandVertically
import androidx.compose.animation.fadeIn
import androidx.compose.animation.fadeOut
import androidx.compose.animation.scaleIn
import androidx.compose.animation.scaleOut
import androidx.compose.animation.shrinkHorizontally
import androidx.compose.animation.shrinkVertically
import androidx.compose.animation.slideInVertically
import androidx.compose.animation.slideOutVertically
import androidx.compose.animation.togetherWith
import androidx.compose.ui.Alignment
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.TransformOrigin
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.IntOffset
import androidx.compose.ui.unit.IntSize
import androidx.compose.ui.unit.dp

/**
 * Canonical Mumbo UI motion token kinds matching `MumboMotionTokenKind` in
 * `docs/ui-reference/ui-motion-and-chat-polish/README.md` §1.
 */
enum class MumboMotionTokenKind {
    FLOATING_CONTROL_APPEAR,
    BANNER_SLIDE,
    BADGE_POP,
    INTERACTIVE_PRESS,
    SELECTION_HIGHLIGHT,
    STATE_CROSSFADE,
}

/**
 * Parametric curve metadata for deterministic offline verification and cross-platform parity.
 */
sealed interface MumboMotionCurve {
    data class Spring(
        val responseSeconds: Float,
        val dampingRatio: Float,
        val stiffness: Float,
    ) : MumboMotionCurve

    data class EaseInOut(
        val durationMillis: Int,
    ) : MumboMotionCurve
}

/**
 * Structured specification for a single [MumboMotionTokens] entry, with a deterministic
 * `reducedMotion` opacity-only fallback (`<= 140 ms`, zero spatial displacement).
 */
data class MumboMotionSpec(
    val kind: MumboMotionTokenKind,
    val normalCurve: MumboMotionCurve,
    val reducedMotionDurationMillis: Int,
    val allowsSpatialDisplacementUnderReducedMotion: Boolean = false,
) {
    val isSpringInNormalMotion: Boolean
        get() = normalCurve is MumboMotionCurve.Spring

    val springDampingRatio: Float?
        get() = (normalCurve as? MumboMotionCurve.Spring)?.dampingRatio

    val springStiffness: Float?
        get() = (normalCurve as? MumboMotionCurve.Spring)?.stiffness

    val normalDurationMillis: Int
        get() = when (val curve = normalCurve) {
            is MumboMotionCurve.Spring -> (curve.responseSeconds * 1000f).toInt()
            is MumboMotionCurve.EaseInOut -> curve.durationMillis
        }

    fun <T> animationSpec(reducedMotion: Boolean): FiniteAnimationSpec<T> {
        if (reducedMotion) {
            return tween(
                durationMillis = reducedMotionDurationMillis,
                easing = FastOutSlowInEasing,
            )
        }
        return when (val curve = normalCurve) {
            is MumboMotionCurve.Spring -> spring(
                dampingRatio = curve.dampingRatio,
                stiffness = curve.stiffness,
            )

            is MumboMotionCurve.EaseInOut -> tween(
                durationMillis = curve.durationMillis,
                easing = FastOutSlowInEasing,
            )
        }
    }
}

/**
 * Centralized Apple-HIG motion curves, springs, spatial transition constants, and deterministic
 * `reducedMotion` fallbacks replicated natively in Jetpack Compose from
 * `docs/ui-reference/ui-motion-and-chat-polish/README.md`.
 *
 * Red lines enforced across all call sites:
 * - Bind animations strictly to discrete state changes; never animate live scroll offsets.
 * - Zero per-item `RuntimeShader` / blur shaders inside scrolling `LazyColumn` rows.
 * - Zero always-running idle animations on off-screen or non-interactive rows.
 */
object MumboMotionTokens {
    // Canonical spatial & geometry constants (`README.md` §1.2)
    const val FLOATING_CONTROL_SCALE: Float = 0.85f
    const val FLOATING_CONTROL_OFFSET_Y_DP: Float = 8f
    val FloatingControlOffsetY: Dp = 8.dp
    const val ATTACHMENT_TILE_SCALE: Float = 0.88f
    const val TYPING_INDICATOR_SCALE: Float = 0.90f
    const val TOOLBAR_CONTROL_SCALE: Float = 0.82f
    const val INTERACTIVE_PRESS_SCALE: Float = 0.94f
    const val INTERACTIVE_PRESS_REDUCED_ALPHA: Float = 0.86f
    const val CHEVRON_COLLAPSED_DEGREES: Float = 0f
    const val CHEVRON_EXPANDED_DEGREES: Float = 90f

    // 6 canonical token specifications (`README.md` §1.1 & §5)
    val floatingControlAppearSpec = MumboMotionSpec(
        kind = MumboMotionTokenKind.FLOATING_CONTROL_APPEAR,
        normalCurve = MumboMotionCurve.Spring(
            responseSeconds = 0.28f,
            dampingRatio = 0.82f,
            stiffness = 500f,
        ),
        reducedMotionDurationMillis = 140,
    )

    val bannerSlideSpec = MumboMotionSpec(
        kind = MumboMotionTokenKind.BANNER_SLIDE,
        normalCurve = MumboMotionCurve.Spring(
            responseSeconds = 0.28f,
            dampingRatio = 0.86f,
            stiffness = 500f,
        ),
        reducedMotionDurationMillis = 140,
    )

    val badgePopSpec = MumboMotionSpec(
        kind = MumboMotionTokenKind.BADGE_POP,
        normalCurve = MumboMotionCurve.Spring(
            responseSeconds = 0.26f,
            dampingRatio = 0.72f,
            stiffness = 580f,
        ),
        reducedMotionDurationMillis = 120,
    )

    val interactivePressSpec = MumboMotionSpec(
        kind = MumboMotionTokenKind.INTERACTIVE_PRESS,
        normalCurve = MumboMotionCurve.Spring(
            responseSeconds = 0.20f,
            dampingRatio = 0.86f,
            stiffness = 980f,
        ),
        reducedMotionDurationMillis = 100,
    )

    val selectionHighlightSpec = MumboMotionSpec(
        kind = MumboMotionTokenKind.SELECTION_HIGHLIGHT,
        normalCurve = MumboMotionCurve.EaseInOut(durationMillis = 220),
        reducedMotionDurationMillis = 120,
    )

    val stateCrossfadeSpec = MumboMotionSpec(
        kind = MumboMotionTokenKind.STATE_CROSSFADE,
        normalCurve = MumboMotionCurve.EaseInOut(durationMillis = 180),
        reducedMotionDurationMillis = 120,
    )

    val allSpecs: List<MumboMotionSpec> = listOf(
        floatingControlAppearSpec,
        bannerSlideSpec,
        badgePopSpec,
        interactivePressSpec,
        selectionHighlightSpec,
        stateCrossfadeSpec,
    )

    fun specFor(kind: MumboMotionTokenKind): MumboMotionSpec = when (kind) {
        MumboMotionTokenKind.FLOATING_CONTROL_APPEAR -> floatingControlAppearSpec
        MumboMotionTokenKind.BANNER_SLIDE -> bannerSlideSpec
        MumboMotionTokenKind.BADGE_POP -> badgePopSpec
        MumboMotionTokenKind.INTERACTIVE_PRESS -> interactivePressSpec
        MumboMotionTokenKind.SELECTION_HIGHLIGHT -> selectionHighlightSpec
        MumboMotionTokenKind.STATE_CROSSFADE -> stateCrossfadeSpec
    }

    fun <T> animationSpec(
        kind: MumboMotionTokenKind,
        reducedMotion: Boolean,
    ): FiniteAnimationSpec<T> = specFor(kind).animationSpec(reducedMotion)

    fun floatSpec(
        kind: MumboMotionTokenKind,
        reducedMotion: Boolean,
    ): FiniteAnimationSpec<Float> = specFor(kind).animationSpec(reducedMotion)

    fun colorSpec(
        kind: MumboMotionTokenKind,
        reducedMotion: Boolean,
    ): FiniteAnimationSpec<Color> = specFor(kind).animationSpec(reducedMotion)

    fun intOffsetSpec(
        kind: MumboMotionTokenKind,
        reducedMotion: Boolean,
    ): FiniteAnimationSpec<IntOffset> = specFor(kind).animationSpec(reducedMotion)

    fun intSizeSpec(
        kind: MumboMotionTokenKind,
        reducedMotion: Boolean,
    ): FiniteAnimationSpec<IntSize> = specFor(kind).animationSpec(reducedMotion)

    // Deterministic Reduce-Motion-safe spatial values
    fun floatingControlEntryScale(reducedMotion: Boolean): Float =
        if (reducedMotion) 1f else FLOATING_CONTROL_SCALE

    fun floatingControlEntryOffsetYDp(reducedMotion: Boolean): Float =
        if (reducedMotion) 0f else FLOATING_CONTROL_OFFSET_Y_DP

    fun attachmentTileEntryScale(reducedMotion: Boolean): Float =
        if (reducedMotion) 1f else ATTACHMENT_TILE_SCALE

    fun pressScale(isPressed: Boolean, reducedMotion: Boolean): Float =
        if (isPressed && !reducedMotion) INTERACTIVE_PRESS_SCALE else 1f

    fun pressAlpha(isPressed: Boolean, reducedMotion: Boolean): Float =
        if (isPressed && reducedMotion) INTERACTIVE_PRESS_REDUCED_ALPHA else 1f

    fun disclosureChevronDegrees(isExpanded: Boolean): Float =
        if (isExpanded) CHEVRON_EXPANDED_DEGREES else CHEVRON_COLLAPSED_DEGREES

    // Canonical Compose Enter/Exit transition builders (fade-only under reducedMotion)

    fun floatingControlEnter(
        offsetYPx: Int,
        reducedMotion: Boolean,
    ): EnterTransition {
        val fadeSpec = floatSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, reducedMotion)
        if (reducedMotion) return fadeIn(animationSpec = fadeSpec)
        return fadeIn(animationSpec = tween(durationMillis = 150)) +
            scaleIn(
                initialScale = FLOATING_CONTROL_SCALE,
                transformOrigin = TransformOrigin(0.5f, 1f),
                animationSpec = fadeSpec,
            ) +
            slideInVertically(
                animationSpec = intOffsetSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, false),
            ) { offsetYPx }
    }

    fun floatingControlExit(
        offsetYPx: Int,
        reducedMotion: Boolean,
    ): ExitTransition {
        if (reducedMotion) {
            return fadeOut(animationSpec = floatSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, true))
        }
        return fadeOut(animationSpec = tween(durationMillis = 130)) +
            scaleOut(
                targetScale = FLOATING_CONTROL_SCALE,
                transformOrigin = TransformOrigin(0.5f, 1f),
                animationSpec = floatSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, false),
            ) +
            slideOutVertically(
                animationSpec = intOffsetSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, false),
            ) { offsetYPx }
    }

    fun bannerSlideEnter(
        fromTop: Boolean,
        reducedMotion: Boolean,
        expandVerticallyToo: Boolean = true,
    ): EnterTransition {
        if (reducedMotion) {
            return fadeIn(animationSpec = floatSpec(MumboMotionTokenKind.BANNER_SLIDE, true))
        }
        val slide = slideInVertically(
            animationSpec = intOffsetSpec(MumboMotionTokenKind.BANNER_SLIDE, false),
        ) { fullHeight ->
            val delta = (fullHeight / 2).coerceAtLeast(1)
            if (fromTop) -delta else delta
        }
        val base = fadeIn(animationSpec = tween(durationMillis = 160)) + slide
        return if (expandVerticallyToo) {
            base + expandVertically(
                animationSpec = intSizeSpec(MumboMotionTokenKind.BANNER_SLIDE, false),
                expandFrom = if (fromTop) Alignment.Top else Alignment.Bottom,
            )
        } else {
            base
        }
    }

    fun bannerSlideExit(
        fromTop: Boolean,
        reducedMotion: Boolean,
        shrinkVerticallyToo: Boolean = true,
    ): ExitTransition {
        if (reducedMotion) {
            return fadeOut(animationSpec = floatSpec(MumboMotionTokenKind.BANNER_SLIDE, true))
        }
        val slide = slideOutVertically(
            animationSpec = intOffsetSpec(MumboMotionTokenKind.BANNER_SLIDE, false),
        ) { fullHeight ->
            val delta = (fullHeight / 2).coerceAtLeast(1)
            if (fromTop) -delta else delta
        }
        val base = fadeOut(animationSpec = tween(durationMillis = 130)) + slide
        return if (shrinkVerticallyToo) {
            base + shrinkVertically(
                animationSpec = intSizeSpec(MumboMotionTokenKind.BANNER_SLIDE, false),
                shrinkTowards = if (fromTop) Alignment.Top else Alignment.Bottom,
            )
        } else {
            base
        }
    }

    fun badgePopEnter(reducedMotion: Boolean): EnterTransition {
        if (reducedMotion) {
            return fadeIn(animationSpec = floatSpec(MumboMotionTokenKind.BADGE_POP, true))
        }
        return fadeIn(animationSpec = tween(durationMillis = 120)) +
            scaleIn(
                initialScale = 0.72f,
                animationSpec = floatSpec(MumboMotionTokenKind.BADGE_POP, false),
            )
    }

    fun badgePopExit(reducedMotion: Boolean): ExitTransition {
        if (reducedMotion) {
            return fadeOut(animationSpec = floatSpec(MumboMotionTokenKind.BADGE_POP, true))
        }
        return fadeOut(animationSpec = tween(durationMillis = 110)) +
            scaleOut(
                targetScale = 0.72f,
                animationSpec = tween(durationMillis = 110),
            )
    }

    fun typingIndicatorEnter(reducedMotion: Boolean): EnterTransition {
        if (reducedMotion) {
            return fadeIn(animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, true))
        }
        return fadeIn(animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, false)) +
            scaleIn(
                initialScale = TYPING_INDICATOR_SCALE,
                transformOrigin = TransformOrigin(0f, 1f),
                animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, false),
            )
    }

    fun typingIndicatorExit(reducedMotion: Boolean): ExitTransition {
        if (reducedMotion) {
            return fadeOut(animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, true))
        }
        return fadeOut(animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, false)) +
            scaleOut(
                targetScale = TYPING_INDICATOR_SCALE,
                transformOrigin = TransformOrigin(0f, 1f),
                animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, false),
            )
    }

    fun toolbarControlEnter(reducedMotion: Boolean): EnterTransition {
        if (reducedMotion) {
            return fadeIn(animationSpec = floatSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, true))
        }
        return fadeIn(animationSpec = tween(durationMillis = 150)) +
            scaleIn(
                initialScale = TOOLBAR_CONTROL_SCALE,
                animationSpec = floatSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, false),
            ) +
            expandHorizontally(
                animationSpec = intSizeSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, false),
                expandFrom = Alignment.End,
            )
    }

    fun toolbarControlExit(reducedMotion: Boolean): ExitTransition {
        if (reducedMotion) {
            return fadeOut(animationSpec = floatSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, true))
        }
        return fadeOut(animationSpec = tween(durationMillis = 130)) +
            scaleOut(
                targetScale = TOOLBAR_CONTROL_SCALE,
                animationSpec = tween(durationMillis = 130),
            ) +
            shrinkHorizontally(
                animationSpec = intSizeSpec(MumboMotionTokenKind.FLOATING_CONTROL_APPEAR, false),
                shrinkTowards = Alignment.End,
            )
    }

    fun disclosureEnter(reducedMotion: Boolean): EnterTransition {
        if (reducedMotion) {
            return fadeIn(animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, true))
        }
        return fadeIn(animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, false)) +
            expandVertically(
                animationSpec = intSizeSpec(MumboMotionTokenKind.STATE_CROSSFADE, false),
                expandFrom = Alignment.Top,
            )
    }

    fun disclosureExit(reducedMotion: Boolean): ExitTransition {
        if (reducedMotion) {
            return fadeOut(animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, true))
        }
        return fadeOut(animationSpec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, false)) +
            shrinkVertically(
                animationSpec = intSizeSpec(MumboMotionTokenKind.STATE_CROSSFADE, false),
                shrinkTowards = Alignment.Top,
            )
    }

    fun numericCountContentTransform(
        reducedMotion: Boolean,
        increasing: Boolean = true,
    ): ContentTransform {
        if (reducedMotion) {
            val fadeSpec = floatSpec(MumboMotionTokenKind.BADGE_POP, true)
            return fadeIn(fadeSpec) togetherWith fadeOut(fadeSpec)
        }
        val offsetSpec = intOffsetSpec(MumboMotionTokenKind.BADGE_POP, false)
        val fadeInSpec = tween<Float>(durationMillis = 140)
        val fadeOutSpec = tween<Float>(durationMillis = 110)
        val enter = slideInVertically(animationSpec = offsetSpec) { h ->
            if (increasing) h / 2 else -h / 2
        } + fadeIn(fadeInSpec)
        val exit = slideOutVertically(animationSpec = offsetSpec) { h ->
            if (increasing) -h / 2 else h / 2
        } + fadeOut(fadeOutSpec)
        return enter togetherWith exit
    }

    fun stateCrossfadeContentTransform(reducedMotion: Boolean): ContentTransform {
        val spec = floatSpec(MumboMotionTokenKind.STATE_CROSSFADE, reducedMotion)
        return fadeIn(spec) togetherWith fadeOut(spec)
    }
}
