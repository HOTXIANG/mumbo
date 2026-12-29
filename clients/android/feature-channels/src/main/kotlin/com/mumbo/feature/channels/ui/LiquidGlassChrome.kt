package com.mumbo.feature.channels.ui

import android.os.Build
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.border
import androidx.compose.foundation.interaction.InteractionSource
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.BoxScope
import androidx.compose.material3.Surface
import androidx.compose.runtime.Composable
import androidx.compose.runtime.remember
import androidx.compose.runtime.staticCompositionLocalOf
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.shadow
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.Shape
import androidx.compose.ui.unit.Dp
import androidx.compose.ui.unit.dp
import ui.feice.mochi.anim.mochiReduceMotion
import ui.feice.mochi.effect.glass.LocalMochiBackdrop
import ui.feice.mochi.effect.glass.MochiBackdrop
import ui.feice.mochi.effect.glass.MochiGlassSurface
import ui.feice.mochi.theme.MochiGlass
import ui.feice.mochi.theme.MochiGlassStyle

/**
 * Accessibility override for reduced transparency (e.g. from platform/user preferences or tests).
 * When `true`, all surfaces degrade deterministically to [LiquidGlassTier.SOLID_FALLBACK].
 */
val LocalReducedTransparency = staticCompositionLocalOf { false }

/**
 * Resolves the active [LiquidGlassTier] for the current composition environment.
 * Always returns [LiquidGlassTier.SOLID_FALLBACK] when [isScrollingRow] is `true`.
 */
@Composable
fun rememberLiquidGlassTier(
    isScrollingRow: Boolean = false,
): LiquidGlassTier {
    val reducedMotion = mochiReduceMotion()
    val reducedTransparency = LocalReducedTransparency.current
    return remember(reducedMotion, reducedTransparency, isScrollingRow) {
        resolveLiquidGlassTier(
            sdkInt = Build.VERSION.SDK_INT,
            reducedMotion = reducedMotion,
            reducedTransparency = reducedTransparency,
            isScrollingRow = isScrollingRow,
        )
    }
}

/**
 * Returns whether reduced motion is currently active via `mochiReduceMotion()`.
 */
@Composable
fun rememberMochiReducedMotion(): Boolean = mochiReduceMotion()

/**
 * G2 continuous-corner shape for `ModalBottomSheet`s (`28.dp` top radius matching `MochiTheme.shapes.extraLarge`).
 */
fun mochiSheetShape(topRadius: Dp = 28.dp): Shape = g2SheetTopShape(topRadius)

/**
 * Returns the sheet backing color honoring reduced transparency and detent expansion:
 * subtle translucent glass tint at partial/floating detents, opaque [NeoMumblePalette.secondaryBackground]
 * when expanded or when reduced transparency is enabled.
 */
fun mochiSheetContainerColor(
    palette: NeoMumblePalette,
    isExpanded: Boolean,
    reducedTransparency: Boolean = false,
): Color = when {
    reducedTransparency || isExpanded -> palette.secondaryBackground
    else -> palette.glassElevated
}

/**
 * Static floating Liquid Glass chrome surface (STRICTLY outside `LazyColumn` scrolling rows).
 *
 * - API 33+ (`REFRACTIVE_AGSL`) with sibling [backdrop]: real-time AGSL `RuntimeShader` refraction.
 * - API 29–32 (`FROSTED_BLUR`) with sibling [backdrop]: frosted blur (`legacyFullLiquidGlass == false`).
 * - API 24–28, `reducedTransparency == true`, or null [backdrop]: G2 continuous [Surface] fallback.
 *
 * Never call this inside `LazyColumn` row items (`ChannelRowCard`, `ParticipantRowCard`,
 * `ChatBubbleGroupItem`, `IMessagePhotoStack`, or mention picker rows).
 */
@Composable
fun MochiStaticGlassChrome(
    fallbackColor: Color,
    modifier: Modifier = Modifier,
    cornerRadius: Dp? = null,
    border: BorderStroke? = null,
    tint: Color? = null,
    shadowElevation: Dp = 0.dp,
    backdrop: MochiBackdrop? = LocalMochiBackdrop.current,
    interactionSource: InteractionSource? = null,
    contentAlignment: Alignment = Alignment.Center,
    showSpecularHighlight: Boolean = true,
    shadowColor: Color? = null,
    content: @Composable BoxScope.() -> Unit,
) {
    val palette = rememberNeoMumblePalette()
    val tier = rememberLiquidGlassTier(isScrollingRow = false)
    val shape = remember(cornerRadius) {
        if (cornerRadius == null) g2CapsuleShape() else g2RoundedShape(cornerRadius)
    }
    val useMochiGlass = backdrop != null &&
        (tier == LiquidGlassTier.REFRACTIVE_AGSL || tier == LiquidGlassTier.FROSTED_BLUR)
    val resolvedShadowElevation = if (shadowElevation > 0.dp) shadowElevation else palette.glassShadowElevation
    val shadowModifier = if (shadowColor != null && resolvedShadowElevation > 0.dp) {
        Modifier.shadow(
            elevation = resolvedShadowElevation,
            shape = shape,
            ambientColor = shadowColor,
            spotColor = shadowColor,
        )
    } else {
        Modifier.neoGlassShadow(
            palette = palette,
            shape = shape,
            elevation = resolvedShadowElevation,
        )
    }
    val specularModifier = Modifier.glassSpecularRim(
        palette = palette,
        shape = shape,
        enabled = showSpecularHighlight,
    )

    if (useMochiGlass) {
        val style = if (tier == LiquidGlassTier.REFRACTIVE_AGSL) {
            MochiGlassStyle.Regular
        } else {
            MochiGlassStyle.Frosted
        }
        val glass = remember(style, tint, fallbackColor) {
            MochiGlass(
                style = style,
                tint = tint,
                adaptive = false,
                fallback = fallbackColor,
            )
        }
        val baseModifier = modifier.then(shadowModifier)
        val chromeModifier = if (border != null) {
            baseModifier.border(border = border, shape = shape).then(specularModifier)
        } else {
            baseModifier.then(specularModifier)
        }
        MochiGlassSurface(
            modifier = chromeModifier,
            material = glass,
            backdrop = backdrop,
            cornerRadius = cornerRadius,
            interactionSource = interactionSource,
            contentAlignment = contentAlignment,
            content = content,
        )
    } else {
        Surface(
            shape = shape,
            color = fallbackColor,
            border = border,
            modifier = modifier
                .then(shadowModifier)
                .then(specularModifier),
        ) {
            Box(
                contentAlignment = contentAlignment,
                content = content,
            )
        }
    }
}

/**
 * Convenience capsule helper for pill/circular static floating chrome.
 */
@Composable
fun MochiStaticGlassCapsule(
    fallbackColor: Color,
    modifier: Modifier = Modifier,
    border: BorderStroke? = null,
    tint: Color? = null,
    shadowElevation: Dp = 0.dp,
    backdrop: MochiBackdrop? = LocalMochiBackdrop.current,
    interactionSource: InteractionSource? = null,
    contentAlignment: Alignment = Alignment.Center,
    showSpecularHighlight: Boolean = true,
    shadowColor: Color? = null,
    content: @Composable BoxScope.() -> Unit,
) {
    MochiStaticGlassChrome(
        fallbackColor = fallbackColor,
        modifier = modifier,
        cornerRadius = null,
        border = border,
        tint = tint,
        shadowElevation = shadowElevation,
        backdrop = backdrop,
        interactionSource = interactionSource,
        contentAlignment = contentAlignment,
        showSpecularHighlight = showSpecularHighlight,
        shadowColor = shadowColor,
        content = content,
    )
}
