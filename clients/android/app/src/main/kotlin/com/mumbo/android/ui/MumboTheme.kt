package com.mumbo.android.ui

import androidx.compose.foundation.isSystemInDarkTheme
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Shapes
import androidx.compose.material3.Typography
import androidx.compose.material3.darkColorScheme
import androidx.compose.material3.lightColorScheme
import androidx.compose.runtime.Composable
import androidx.compose.runtime.CompositionLocalProvider
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.text.TextStyle
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.compose.ui.unit.sp
import com.mumbo.feature.channels.ui.LocalNeoMumblePalette
import com.mumbo.feature.channels.ui.NeoMumbleTokens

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
    small = RoundedCornerShape(8.dp),
    medium = RoundedCornerShape(13.dp),
    large = RoundedCornerShape(18.dp),
    extraLarge = RoundedCornerShape(27.dp),
)

@Composable
fun MumboTheme(
    darkTheme: Boolean = isSystemInDarkTheme(),
    content: @Composable () -> Unit,
) {
    val palette = NeoMumbleTokens.paletteFor(darkTheme)
    val colorScheme = if (darkTheme) NeoDarkColorScheme else NeoLightColorScheme

    CompositionLocalProvider(LocalNeoMumblePalette provides palette) {
        MaterialTheme(
            colorScheme = colorScheme,
            typography = NeoMumbleTypography,
            shapes = NeoMumbleShapes,
            content = content,
        )
    }
}
