package com.mumbo.feature.channels

import androidx.compose.animation.core.SnapSpec
import androidx.compose.animation.core.SpringSpec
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
    }
}
