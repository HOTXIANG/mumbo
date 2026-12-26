package com.mumbo.android.ui

import android.os.Build
import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.runtime.remember
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.mumbo.feature.channels.ui.LiquidGlassTier
import com.mumbo.feature.channels.ui.LocalNeoMumblePalette
import com.mumbo.feature.channels.ui.LocalReducedTransparency
import com.mumbo.feature.channels.ui.NeoMumbleTokens
import com.mumbo.feature.channels.ui.resolveLiquidGlassTier
import ui.feice.mochi.anim.mochiReduceMotion
import ui.feice.mochi.shape.MochiCapsule
import ui.feice.mochi.shape.MochiRoundedRectangle
import ui.feice.mochi.theme.MochiColorScheme
import ui.feice.mochi.theme.MochiGlass
import ui.feice.mochi.theme.MochiGlassStyle
import ui.feice.mochi.theme.MochiHostTheme
import ui.feice.mochi.theme.MochiMaterials
import ui.feice.mochi.theme.MochiScrollEdge
import ui.feice.mochi.theme.MochiShadows
import ui.feice.mochi.theme.MochiShapes
import ui.feice.mochi.theme.MochiTopBarStyle
import ui.feice.mochi.theme.darkColorScheme as mochiDarkColorScheme
import ui.feice.mochi.theme.defaultTextStyles
import ui.feice.mochi.theme.lightColorScheme as mochiLightColorScheme
import ui.feice.mochi.theme.mochiGlassMaterials

/**
 * Mumbo Android theme replicating `docs/ui-reference/neomumble/design-tokens.md`
 * (Apple NeoMumble SwiftUI Light/Dark visual benchmark) rather than defaulting to
 * unrelated Material You wallpaper colors.
 */
private val NeoLightColorScheme = lightColorScheme(
    primary = NeoMumbleTokens.LightPalette.accentBlue,
    onPrimary = Color.White,
    primaryContainer = NeoMumbleTokens.LightPalette.activeChannelTint,
    onPrimaryContainer = NeoMumbleTokens.LightPalette.labelPrimary,
    secondary = NeoMumbleTokens.LightPalette.accentPurple,
    onSecondary = Color.White,
    secondaryContainer = NeoMumbleTokens.LightPalette.userRowTint,
    onSecondaryContainer = NeoMumbleTokens.LightPalette.labelPrimary,
    tertiary = NeoMumbleTokens.LightPalette.activeGreen,
    onTertiary = Color.White,
    background = NeoMumbleTokens.LightPalette.background,
    onBackground = NeoMumbleTokens.LightPalette.labelPrimary,
    surface = NeoMumbleTokens.LightPalette.secondaryBackground,
    onSurface = NeoMumbleTokens.LightPalette.labelPrimary,
    surfaceVariant = NeoMumbleTokens.LightPalette.glassSurface,
    onSurfaceVariant = NeoMumbleTokens.LightPalette.labelSecondary,
    surfaceContainerLow = NeoMumbleTokens.LightPalette.clearGlassSurface,
    surfaceContainer = NeoMumbleTokens.LightPalette.glassSurface,
    surfaceContainerHigh = NeoMumbleTokens.LightPalette.glassElevated,
    outline = NeoMumbleTokens.LightPalette.glassBorder,
    outlineVariant = NeoMumbleTokens.LightPalette.systemGray4,
    error = NeoMumbleTokens.LightPalette.dangerRed,
    onError = Color.White,
    errorContainer = NeoMumbleTokens.LightPalette.redGlassCapsule,
    onErrorContainer = NeoMumbleTokens.LightPalette.dangerRed,
)

private val NeoDarkColorScheme = darkColorScheme(
    primary = NeoMumbleTokens.DarkPalette.accentBlue,
    onPrimary = Color.White,
    primaryContainer = NeoMumbleTokens.DarkPalette.activeChannelTint,
    onPrimaryContainer = NeoMumbleTokens.DarkPalette.labelPrimary,
    secondary = NeoMumbleTokens.DarkPalette.accentPurple,
    onSecondary = Color.White,
    secondaryContainer = NeoMumbleTokens.DarkPalette.userRowTint,
    onSecondaryContainer = NeoMumbleTokens.DarkPalette.labelPrimary,
    tertiary = NeoMumbleTokens.DarkPalette.activeGreen,
    onTertiary = Color.Black,
    background = NeoMumbleTokens.DarkPalette.background,
    onBackground = NeoMumbleTokens.DarkPalette.labelPrimary,
    surface = NeoMumbleTokens.DarkPalette.secondaryBackground,
    onSurface = NeoMumbleTokens.DarkPalette.labelPrimary,
    surfaceVariant = NeoMumbleTokens.DarkPalette.glassSurface,
    onSurfaceVariant = NeoMumbleTokens.DarkPalette.labelSecondary,
    surfaceContainerLow = NeoMumbleTokens.DarkPalette.clearGlassSurface,
    surfaceContainer = NeoMumbleTokens.DarkPalette.glassSurface,
    surfaceContainerHigh = NeoMumbleTokens.DarkPalette.glassElevated,
    outline = NeoMumbleTokens.DarkPalette.glassBorder,
    outlineVariant = NeoMumbleTokens.DarkPalette.systemGray4,
    error = NeoMumbleTokens.DarkPalette.dangerRed,
    onError = Color.White,
    errorContainer = NeoMumbleTokens.DarkPalette.redGlassCapsule,
    onErrorContainer = NeoMumbleTokens.DarkPalette.dangerRed,
)

/** Typography scale aligned with `docs/ui-reference/neomumble/design-tokens.md` §4. */
private val NeoMumbleTypography = Typography(
    headlineSmall = TextStyle(
        fontSize = 24.sp,
        lineHeight = 30.sp,
        fontWeight = FontWeight.Bold,
        letterSpacing = (-0.2).sp,
    ),
    titleLarge = TextStyle(
        fontSize = 18.sp,
        lineHeight = 24.sp,
        fontWeight = FontWeight.SemiBold,
    ),
    titleMedium = TextStyle(
        fontSize = 17.sp,
        lineHeight = 22.sp,
        fontWeight = FontWeight.SemiBold,
    ),
    bodyLarge = TextStyle(
        fontSize = 16.sp,
        lineHeight = 21.sp,
        fontWeight = FontWeight.Normal,
    ),
    bodyMedium = TextStyle(
        fontSize = 14.sp,
        lineHeight = 19.sp,
        fontWeight = FontWeight.Normal,
    ),
    bodySmall = TextStyle(
        fontSize = 12.sp,
        lineHeight = 16.sp,
        fontWeight = FontWeight.Normal,
    ),
    labelMedium = TextStyle(
        fontSize = 13.sp,
        lineHeight = 16.sp,
        fontWeight = FontWeight.Medium,
    ),
    labelSmall = TextStyle(
        fontSize = 11.sp,
        lineHeight = 14.sp,
        fontWeight = FontWeight.Medium,
    ),
)

private val NeoMumbleShapes = Shapes(
    small = MochiRoundedRectangle(8.dp),
    medium = MochiRoundedRectangle(13.dp),
    large = MochiRoundedRectangle(18.dp),
    extraLarge = MochiRoundedRectangle(27.dp),
)

private val NeoMumbleMochiShapes = MochiShapes(
    extraSmall = MochiRoundedRectangle(4.dp),
    small = MochiRoundedRectangle(8.dp),
    medium = MochiRoundedRectangle(13.dp),
    large = MochiRoundedRectangle(18.dp),
    largeIncreased = MochiRoundedRectangle(20.dp),
    extraLarge = MochiRoundedRectangle(27.dp),
    extraLargeIncreased = MochiRoundedRectangle(32.dp),
    extraExtraLarge = MochiRoundedRectangle(48.dp),
    full = MochiCapsule,
)

/**
 * Bridge NeoMumble Light/Dark palette into [MochiColorScheme] so NeoMumble tokens
 * remain the single WCAG AA source of truth (no Material You dynamic wallpaper override).
 */
private fun buildNeoMochiColorScheme(darkTheme: Boolean): MochiColorScheme {
    val palette = NeoMumbleTokens.paletteFor(darkTheme)
    val base = if (darkTheme) {
        mochiDarkColorScheme(keyColor = palette.accentBlue, pureBlackDark = true)
    } else {
        mochiLightColorScheme(keyColor = palette.accentBlue)
    }
    return base.copy(
        isDark = darkTheme,
        primary = palette.accentBlue,
        onPrimary = Color.White,
        primaryContainer = palette.activeChannelTint,
        onPrimaryContainer = palette.labelPrimary,
        secondary = palette.accentPurple,
        onSecondary = Color.White,
        secondaryContainer = palette.userRowTint,
        onSecondaryContainer = palette.labelPrimary,
        tertiary = palette.activeGreen,
        onTertiary = if (darkTheme) Color.Black else Color.White,
        background = palette.background,
        onBackground = palette.labelPrimary,
        surface = palette.secondaryBackground,
        onSurface = palette.labelPrimary,
        surfaceVariant = palette.glassSurface,
        onSurfaceVariant = palette.labelSecondary,
        error = palette.dangerRed,
        onError = Color.White,
        errorContainer = palette.redGlassCapsule,
        onErrorContainer = palette.dangerRed,
        outline = palette.glassBorder,
        outlineVariant = palette.systemGray4,
        surfaceContainerLow = palette.clearGlassSurface,
        surfaceContainer = palette.glassSurface,
        surfaceContainerHigh = palette.glassElevated,
    )
}

@Composable
fun MumboTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    val palette = NeoMumbleTokens.paletteFor(darkTheme)
    val colorScheme = if (darkTheme) NeoDarkColorScheme else NeoLightColorScheme
    val reducedMotion = mochiReduceMotion()
    val reducedTransparency = LocalReducedTransparency.current
    val glassTier = resolveLiquidGlassTier(
        sdkInt = Build.VERSION.SDK_INT,
        reducedMotion = reducedMotion,
        reducedTransparency = reducedTransparency,
        isScrollingRow = false,
    )
    val mochiColors = remember(darkTheme) { buildNeoMochiColorScheme(darkTheme) }
    val mochiTextStyles = remember {
        defaultTextStyles().copy(
            headlineSmall = NeoMumbleTypography.headlineSmall,
            titleLarge = NeoMumbleTypography.titleLarge,
            titleMedium = NeoMumbleTypography.titleMedium,
            bodyLarge = NeoMumbleTypography.bodyLarge,
            bodyMedium = NeoMumbleTypography.bodyMedium,
            bodySmall = NeoMumbleTypography.bodySmall,
            labelMedium = NeoMumbleTypography.labelMedium,
            labelSmall = NeoMumbleTypography.labelSmall,
        )
    }
    val mochiMaterials = remember(darkTheme, glassTier, palette.glassElevated) {
        when (glassTier) {
            LiquidGlassTier.REFRACTIVE_AGSL -> mochiGlassMaterials(
                glass = MochiGlass(
                    style = MochiGlassStyle.Regular,
                    adaptive = false,
                    fallback = palette.glassElevated,
                ),
                scrollEdge = MochiScrollEdge.of(MochiTopBarStyle.GradientBlur),
            )
            LiquidGlassTier.FROSTED_BLUR -> mochiGlassMaterials(
                glass = MochiGlass(
                    style = MochiGlassStyle.Frosted,
                    adaptive = false,
                    fallback = palette.glassElevated,
                ),
                scrollEdge = MochiScrollEdge.of(MochiTopBarStyle.GradientBlur),
            )
            LiquidGlassTier.SOLID_FALLBACK -> MochiMaterials(scrollEdge = null)
        }
    }

    CompositionLocalProvider(LocalNeoMumblePalette provides palette) {
        MochiHostTheme(
            colors = mochiColors,
            textStyles = mochiTextStyles,
            shapes = NeoMumbleMochiShapes,
            materials = mochiMaterials,
            shadows = MochiShadows.None,
        ) {
            MaterialTheme(
                colorScheme = colorScheme,
                typography = NeoMumbleTypography,
                shapes = NeoMumbleShapes,
                content = content,
            )
        }
    }
}
