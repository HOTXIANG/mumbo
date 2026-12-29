package com.mumbo.feature.channels

import androidx.compose.animation.core.SnapSpec
import androidx.compose.animation.core.SpringSpec
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.unit.dp
import com.mumbo.feature.channels.ui.LiquidGlassMotionToken
import com.mumbo.feature.channels.ui.LiquidGlassTier
import com.mumbo.feature.channels.ui.NeoMumbleTokens
import com.mumbo.feature.channels.ui.isLegacyFullLiquidGlassDefaultDisabled
import com.mumbo.feature.channels.ui.mochiSheetContainerColor
import com.mumbo.feature.channels.ui.resolveLiquidGlassMotionSpec
import com.mumbo.feature.channels.ui.resolveLiquidGlassSpringSpec
import com.mumbo.feature.channels.ui.resolveLiquidGlassTier
import com.mumbo.feature.channels.ui.resolveScrollEdgeUsesBlur
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import ui.feice.mochi.theme.MochiGraphics
import kotlin.math.pow

class LiquidGlassPolicyTest {

    @Test
    fun `resolveLiquidGlassTier maps API 24 to 36 accurately for static chrome`() {
        for (sdk in 24..28) {
            assertEquals(
                "API $sdk should use SOLID_FALLBACK",
                LiquidGlassTier.SOLID_FALLBACK,
                resolveLiquidGlassTier(sdkInt = sdk, reducedMotion = false, reducedTransparency = false, isScrollingRow = false),
            )
        }
        for (sdk in 29..32) {
            assertEquals(
                "API $sdk should use FROSTED_BLUR",
                LiquidGlassTier.FROSTED_BLUR,
                resolveLiquidGlassTier(sdkInt = sdk, reducedMotion = false, reducedTransparency = false, isScrollingRow = false),
            )
        }
        for (sdk in 33..36) {
            assertEquals(
                "API $sdk should use REFRACTIVE_AGSL",
                LiquidGlassTier.REFRACTIVE_AGSL,
                resolveLiquidGlassTier(sdkInt = sdk, reducedMotion = false, reducedTransparency = false, isScrollingRow = false),
            )
        }
    }

    @Test
    fun `isScrollingRow always forces SOLID_FALLBACK across every API level`() {
        for (sdk in 24..36) {
            assertEquals(
                "API $sdk scrolling row must never attach shaders",
                LiquidGlassTier.SOLID_FALLBACK,
                resolveLiquidGlassTier(sdkInt = sdk, reducedMotion = false, reducedTransparency = false, isScrollingRow = true),
            )
            assertEquals(
                "API $sdk scrolling row with reducedMotion must remain SOLID_FALLBACK",
                LiquidGlassTier.SOLID_FALLBACK,
                resolveLiquidGlassTier(sdkInt = sdk, reducedMotion = true, reducedTransparency = false, isScrollingRow = true),
            )
        }
    }

    @Test
    fun `reducedTransparency always forces SOLID_FALLBACK across every API level`() {
        for (sdk in 24..36) {
            assertEquals(
                "API $sdk reducedTransparency must force SOLID_FALLBACK",
                LiquidGlassTier.SOLID_FALLBACK,
                resolveLiquidGlassTier(sdkInt = sdk, reducedMotion = false, reducedTransparency = true, isScrollingRow = false),
            )
            assertFalse(
                "API $sdk reducedTransparency must disable scroll-edge blur",
                resolveScrollEdgeUsesBlur(sdkInt = sdk, reducedTransparency = true),
            )
        }
    }

    @Test
    fun `scroll edge blur gates cleanly on API 31 and reducedTransparency`() {
        for (sdk in 24..30) {
            assertFalse(resolveScrollEdgeUsesBlur(sdkInt = sdk, reducedTransparency = false))
        }
        for (sdk in 31..36) {
            assertTrue(resolveScrollEdgeUsesBlur(sdkInt = sdk, reducedTransparency = false))
            assertFalse(resolveScrollEdgeUsesBlur(sdkInt = sdk, reducedTransparency = true))
        }
    }

    @Test
    fun `legacyFullLiquidGlass default stays false to prevent API 29-32 GLSL jank`() {
        assertFalse(MochiGraphics.legacyFullLiquidGlass)
        assertTrue(isLegacyFullLiquidGlassDefaultDisabled())
    }

    @Test
    fun `reducedMotion snaps spring specs immediately while normal mode uses MochiMotionTokens springs`() {
        for (token in LiquidGlassMotionToken.entries) {
            val reducedSpec = resolveLiquidGlassSpringSpec(token = token, reducedMotion = true)
            assertTrue("Expected SnapSpec for $token when reducedMotion=true", reducedSpec is SnapSpec<*>)

            val activeSpec = resolveLiquidGlassSpringSpec(token = token, reducedMotion = false)
            assertTrue("Expected SpringSpec for $token when reducedMotion=false", activeSpec is SpringSpec<*>)

            val typedReduced = resolveLiquidGlassMotionSpec<Float>(token = token, reducedMotion = true)
            assertTrue("Expected typed SnapSpec for $token when reducedMotion=true", typedReduced is SnapSpec<*>)

            val typedActive = resolveLiquidGlassMotionSpec<Float>(token = token, reducedMotion = false)
            assertTrue("Expected typed SpringSpec for $token when reducedMotion=false", typedActive is SpringSpec<*>)
        }
    }

    @Test
    fun `mochiSheetContainerColor uses translucent tint only at non-expanded detents without reducedTransparency`() {
        val light = NeoMumbleTokens.LightPalette
        val dark = NeoMumbleTokens.DarkPalette

        assertEquals(light.glassElevated, mochiSheetContainerColor(light, isExpanded = false, reducedTransparency = false))
        assertEquals(light.secondaryBackground, mochiSheetContainerColor(light, isExpanded = true, reducedTransparency = false))
        assertEquals(light.secondaryBackground, mochiSheetContainerColor(light, isExpanded = false, reducedTransparency = true))

        assertEquals(dark.glassElevated, mochiSheetContainerColor(dark, isExpanded = false, reducedTransparency = false))
        assertEquals(dark.secondaryBackground, mochiSheetContainerColor(dark, isExpanded = true, reducedTransparency = false))
        assertEquals(dark.secondaryBackground, mochiSheetContainerColor(dark, isExpanded = false, reducedTransparency = true))

        // Verify default reducedTransparency = false overload behavior stays consistent.
        assertEquals(light.glassElevated, mochiSheetContainerColor(light, isExpanded = false))
        assertEquals(light.secondaryBackground, mochiSheetContainerColor(light, isExpanded = true))
        assertEquals(dark.glassElevated, mochiSheetContainerColor(dark, isExpanded = false))
        assertEquals(dark.secondaryBackground, mochiSheetContainerColor(dark, isExpanded = true))
    }

    @Test
    fun `recalibrated liquid glass opacity floors specular highlights and scrims match macOS 942 benchmark`() {
        val light = NeoMumbleTokens.LightPalette
        val dark = NeoMumbleTokens.DarkPalette

        assertTrue(light.glassSurface.alpha >= NeoMumbleTokens.GlassMinLightOpacity)
        assertTrue(dark.glassSurface.alpha >= NeoMumbleTokens.GlassMinDarkOpacity)
        assertTrue(light.glassElevated.alpha >= light.glassSurface.alpha)
        assertTrue(dark.glassElevated.alpha >= dark.glassSurface.alpha)

        assertEquals(0.75.dp, NeoMumbleTokens.GlassSpecularStrokeWidth)
        assertEquals(0.85f, light.glassSpecularHighlight.alpha, 0.001f)
        assertEquals(0.24f, dark.glassSpecularHighlight.alpha, 0.001f)

        assertEquals(0.08f, light.chatBubbleIncomingBorder.alpha, 0.001f)
        assertEquals(0.12f, dark.chatBubbleIncomingBorder.alpha, 0.001f)
        assertEquals(0.08f, light.imessageSingleImageBorder.alpha, 0.001f)
        assertEquals(0.14f, dark.imessageSingleImageBorder.alpha, 0.001f)

        assertEquals(0.20f, light.sheetScrim.alpha, 0.001f)
        assertEquals(0.17f, dark.sheetScrim.alpha, 0.001f)
    }

    @Test
    fun `shadow polarity keeps dark neutral chrome shadow-free while preserving semantic and photo depth`() {
        val light = NeoMumbleTokens.LightPalette
        val dark = NeoMumbleTokens.DarkPalette

        assertTrue(light.glassShadowElevation > 0.dp)
        assertEquals(0.dp, dark.glassShadowElevation)
        assertEquals(Color.Transparent, dark.glassShadow)

        assertEquals(0.26f, light.outgoingBubbleShadow.alpha, 0.001f)
        assertEquals(0.22f, dark.outgoingBubbleShadow.alpha, 0.001f)
        assertEquals(0.14f, light.toastShadow.alpha, 0.001f)
        assertEquals(0.30f, dark.toastShadow.alpha, 0.001f)
        assertEquals(0.14f, light.imessagePhotoStackShadow.alpha, 0.001f)
        assertEquals(0.35f, dark.imessagePhotoStackShadow.alpha, 0.001f)
    }

    @Test
    fun `self accent unread badges photo overlays and active channel titles meet WCAG AA contrast`() {
        val light = NeoMumbleTokens.LightPalette
        val dark = NeoMumbleTokens.DarkPalette

        assertTrue(contrastRatio(light.selfAccent, Color.White) >= 4.5)
        assertTrue(contrastRatio(light.selfAccent, light.background) >= 4.5)
        assertTrue(contrastRatio(dark.selfAccent, Color.Black) >= 4.5)
        assertTrue(contrastRatio(dark.selfAccent, dark.secondaryBackground) >= 4.5)
        assertTrue(contrastRatio(dark.selfAccent, Color(0xFF2C2C2E)) >= 4.5)

        assertTrue(contrastRatio(light.unreadBadgeContent, light.unreadBadgeBackground) >= 4.5)
        assertTrue(contrastRatio(dark.unreadBadgeContent, dark.unreadBadgeBackground) >= 4.5)

        assertTrue(contrastRatio(Color.White, compositeOver(light.imessagePhotoBadgeBg, Color.White)) >= 4.5)
        assertTrue(contrastRatio(Color.White, compositeOver(dark.imessagePhotoBadgeBg, Color.White)) >= 4.5)
        assertTrue(contrastRatio(Color.White, compositeOver(light.overPhotoChromeBg, Color.White)) >= 4.5)
        assertTrue(contrastRatio(Color.White, compositeOver(dark.overPhotoChromeBg, Color.White)) >= 4.5)

        assertTrue(contrastRatio(light.activeChannelTitle, compositeOver(light.activeChannelTint, light.background)) >= 4.5)
        assertTrue(contrastRatio(light.activeChannelTitle, compositeOver(light.activeChannelTint, light.secondaryBackground)) >= 4.5)
        assertTrue(contrastRatio(dark.activeChannelTitle, compositeOver(dark.activeChannelTint, dark.background)) >= 4.5)
        assertTrue(contrastRatio(dark.activeChannelTitle, compositeOver(dark.activeChannelTint, dark.secondaryBackground)) >= 4.5)
    }

    private fun compositeOver(foreground: Color, background: Color): Color {
        val a = foreground.alpha.coerceIn(0f, 1f)
        val inv = 1f - a
        return Color(
            red = foreground.red * a + background.red * inv,
            green = foreground.green * a + background.green * inv,
            blue = foreground.blue * a + background.blue * inv,
            alpha = 1f,
        )
    }

    private fun relativeLuminance(color: Color): Double {
        fun channel(v: Float): Double {
            val d = v.toDouble().coerceIn(0.0, 1.0)
            return if (d <= 0.03928) d / 12.92 else ((d + 0.055) / 1.055).pow(2.4)
        }
        return 0.2126 * channel(color.red) + 0.7152 * channel(color.green) + 0.0722 * channel(color.blue)
    }

    private fun contrastRatio(first: Color, second: Color): Double {
        val l1 = relativeLuminance(first)
        val l2 = relativeLuminance(second)
        val lighter = maxOf(l1, l2)
        val darker = minOf(l1, l2)
        return (lighter + 0.05) / (darker + 0.05)
    }
}
