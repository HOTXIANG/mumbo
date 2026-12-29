using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class LiquidGlassMaterialPolicyTests
{
    [Fact]
    public void ResolveTier_StaticChromeAndOverlay_FullCapability_ReturnsRefractiveGlass()
    {
        Assert.Equal(
            LiquidGlassMaterialTier.RefractiveGlass,
            LiquidGlassMaterialPolicy.ResolveTier(
                LiquidGlassSurfaceRole.StaticChrome,
                LiquidGlassEnvironment.FullCapability));
        Assert.Equal(
            LiquidGlassMaterialTier.RefractiveGlass,
            LiquidGlassMaterialPolicy.ResolveTier(
                LiquidGlassSurfaceRole.OnDemandOverlay,
                LiquidGlassEnvironment.FullCapability));
    }

    [Theory]
    [InlineData(true, true, false, false, false)]
    [InlineData(false, true, false, false, false)]
    [InlineData(true, false, false, false, false)]
    [InlineData(true, true, true, false, false)]
    [InlineData(true, true, false, true, false)]
    [InlineData(true, true, false, false, true)]
    [InlineData(false, false, true, true, true)]
    public void ResolveTier_ScrollingRow_AlwaysReturnsSolidTranslucent(
        bool transparency,
        bool animations,
        bool software,
        bool energySaver,
        bool highContrast)
    {
        var env = new LiquidGlassEnvironment(transparency, animations, software, energySaver, highContrast);
        Assert.Equal(
            LiquidGlassMaterialTier.SolidTranslucent,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.ScrollingRow, env));
    }

    [Fact]
    public void ResolveTier_TransparencyDisabled_ReturnsSolidTranslucent()
    {
        var env = LiquidGlassEnvironment.FullCapability with { TransparencyEnabled = false };
        Assert.Equal(
            LiquidGlassMaterialTier.SolidTranslucent,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.StaticChrome, env));
        Assert.Equal(
            LiquidGlassMaterialTier.SolidTranslucent,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.OnDemandOverlay, env));
    }

    [Fact]
    public void ResolveTier_SoftwareRendering_ReturnsSolidTranslucent()
    {
        var env = LiquidGlassEnvironment.FullCapability with { IsSoftwareRendering = true };
        Assert.Equal(
            LiquidGlassMaterialTier.SolidTranslucent,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.StaticChrome, env));
        Assert.Equal(
            LiquidGlassMaterialTier.SolidTranslucent,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.OnDemandOverlay, env));
    }

    [Fact]
    public void ResolveTier_EnergySaver_ReturnsSolidTranslucent()
    {
        var env = LiquidGlassEnvironment.FullCapability with { IsEnergySaverActive = true };
        Assert.Equal(
            LiquidGlassMaterialTier.SolidTranslucent,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.StaticChrome, env));
    }

    [Fact]
    public void ResolveTier_HighContrast_ReturnsSolidTranslucent()
    {
        var env = LiquidGlassEnvironment.FullCapability with { IsHighContrast = true };
        Assert.Equal(
            LiquidGlassMaterialTier.SolidTranslucent,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.StaticChrome, env));
    }

    [Fact]
    public void ResolveTier_AnimationsDisabled_FallsBackToFrostedAcrylic()
    {
        var env = LiquidGlassEnvironment.FullCapability with { AnimationsEnabled = false };
        Assert.Equal(
            LiquidGlassMaterialTier.FrostedAcrylic,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.StaticChrome, env));
        Assert.Equal(
            LiquidGlassMaterialTier.FrostedAcrylic,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.OnDemandOverlay, env));
    }

    [Fact]
    public void ResolveTier_InactiveWindow_StepsDownChromeToFrostedAcrylic_AndKeepsScrollingRowSolid()
    {
        var inactiveEnv = LiquidGlassEnvironment.FullCapability with { IsWindowActive = false };
        Assert.Equal(
            LiquidGlassMaterialTier.FrostedAcrylic,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.StaticChrome, inactiveEnv));
        Assert.Equal(
            LiquidGlassMaterialTier.FrostedAcrylic,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.OnDemandOverlay, inactiveEnv));
        Assert.Equal(
            LiquidGlassMaterialTier.SolidTranslucent,
            LiquidGlassMaterialPolicy.ResolveTier(LiquidGlassSurfaceRole.ScrollingRow, inactiveEnv));
    }

    [Fact]
    public void GetTokens_ActiveVsInactive_RecalibratedSpecularSaturationTintAndShadow()
    {
        foreach (bool isLight in new[] { true, false })
        {
            foreach (LiquidGlassSurfaceRole role in new[] { LiquidGlassSurfaceRole.StaticChrome, LiquidGlassSurfaceRole.OnDemandOverlay })
            {
                LiquidGlassMaterialTokens active = LiquidGlassMaterialPolicy.GetTokens(
                    role,
                    LiquidGlassMaterialTier.RefractiveGlass,
                    isLight,
                    isWindowActive: true);
                LiquidGlassMaterialTokens inactive = LiquidGlassMaterialPolicy.GetTokens(
                    role,
                    LiquidGlassMaterialTier.FrostedAcrylic,
                    isLight,
                    isWindowActive: false);

                Assert.True(active.IsWindowActive);
                Assert.False(inactive.IsWindowActive);

                // Inactive chrome drops saturation boost, increases tint floor opacity, dims top specular rim, and suppresses Light drop shadow.
                Assert.True(active.Saturation > inactive.Saturation);
                Assert.Equal(LiquidGlassMaterialPolicy.InactiveWindowSaturation, inactive.Saturation);
                Assert.True(inactive.TintColor.A > active.TintColor.A);
                Assert.True(active.SpecularTopColor.A > inactive.SpecularTopColor.A);
                Assert.True(inactive.SpecularTopColor.A > inactive.SpecularBottomColor.A);
                Assert.Equal(isLight, active.HasAmbientShadow);
                Assert.False(inactive.HasAmbientShadow);
            }
        }

        // Exact recalibrated active specular/hairline values matching #746 / #942 / NeoMumbleTokens.xaml.
        LiquidGlassMaterialTokens lightStatic = LiquidGlassMaterialPolicy.GetTokens(
            LiquidGlassSurfaceRole.StaticChrome, LiquidGlassMaterialTier.RefractiveGlass, isLightTheme: true);
        LiquidGlassMaterialTokens darkStatic = LiquidGlassMaterialPolicy.GetTokens(
            LiquidGlassSurfaceRole.StaticChrome, LiquidGlassMaterialTier.RefractiveGlass, isLightTheme: false);
        Assert.Equal("#D9FFFFFF", lightStatic.SpecularTopColor.ToArgbHex());
        Assert.Equal("#C2FFFFFF", lightStatic.TintColor.ToArgbHex());
        Assert.Equal("#EBFFFFFF", lightStatic.FallbackColor.ToArgbHex());
        Assert.Equal("#14000000", lightStatic.BorderColor.ToArgbHex());
        Assert.Equal("#3DFFFFFF", darkStatic.SpecularTopColor.ToArgbHex());
        Assert.Equal("#B82C2C2E", darkStatic.TintColor.ToArgbHex());
        Assert.Equal("#E62C2C30", darkStatic.FallbackColor.ToArgbHex());
        Assert.Equal("#24FFFFFF", darkStatic.BorderColor.ToArgbHex());
    }

    [Fact]
    public void GetTokens_InactiveWindow_MaintainsWcagAaContrastAcrossAllRolesAndTiers()
    {
        var lightCanvas = new LiquidGlassColor(0xFF, 0xF5, 0xF5, 0xF7);
        var darkCanvas = new LiquidGlassColor(0xFF, 0x16, 0x16, 0x18);

        foreach (LiquidGlassSurfaceRole role in Enum.GetValues<LiquidGlassSurfaceRole>())
        {
            foreach (LiquidGlassMaterialTier tier in Enum.GetValues<LiquidGlassMaterialTier>())
            {
                LiquidGlassMaterialTokens lightInactive = LiquidGlassMaterialPolicy.GetTokens(role, tier, isLightTheme: true, isWindowActive: false);
                LiquidGlassMaterialTokens darkInactive = LiquidGlassMaterialPolicy.GetTokens(role, tier, isLightTheme: false, isWindowActive: false);

                Assert.False(lightInactive.HasAmbientShadow);
                Assert.False(darkInactive.HasAmbientShadow);
                Assert.Equal(LiquidGlassMaterialPolicy.InactiveWindowSaturation, lightInactive.Saturation);
                Assert.Equal(LiquidGlassMaterialPolicy.InactiveWindowSaturation, darkInactive.Saturation);

                Assert.True(
                    LiquidGlassMaterialPolicy.ComputeContrastRatio(lightInactive.ForegroundColor, lightInactive.TintColor.CompositeOver(lightCanvas)) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio,
                    $"Inactive Light tint contrast failed for {role}/{tier}");
                Assert.True(
                    LiquidGlassMaterialPolicy.ComputeContrastRatio(lightInactive.ForegroundColor, lightInactive.FallbackColor) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio,
                    $"Inactive Light fallback contrast failed for {role}/{tier}");
                Assert.True(
                    LiquidGlassMaterialPolicy.ComputeContrastRatio(darkInactive.ForegroundColor, darkInactive.TintColor.CompositeOver(darkCanvas)) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio,
                    $"Inactive Dark tint contrast failed for {role}/{tier}");
                Assert.True(
                    LiquidGlassMaterialPolicy.ComputeContrastRatio(darkInactive.ForegroundColor, darkInactive.FallbackColor) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio,
                    $"Inactive Dark fallback contrast failed for {role}/{tier}");
            }
        }
    }

    [Fact]
    public void AuditPaletteTokens_MatchFocusedMacBenchmark_AndPassWcagAaWhereTextIsRendered()
    {
        var white = new LiquidGlassColor(0xFF, 0xFF, 0xFF, 0xFF);
        Assert.Equal("#33000000", LiquidGlassMaterialPolicy.GetModalScrimColor(isLightTheme: true).ToArgbHex());
        Assert.Equal("#2B000000", LiquidGlassMaterialPolicy.GetModalScrimColor(isLightTheme: false).ToArgbHex());
        Assert.Equal("#FFAED3F4", LiquidGlassMaterialPolicy.GetActiveRowColor(isLightTheme: true, isWindowActive: true).ToArgbHex());
        Assert.Equal("#FF246BA1", LiquidGlassMaterialPolicy.GetActiveRowColor(isLightTheme: false, isWindowActive: true).ToArgbHex());
        Assert.Equal("#FFA7B6C3", LiquidGlassMaterialPolicy.GetActiveRowColor(isLightTheme: true, isWindowActive: false).ToArgbHex());
        Assert.Equal("#FF1E3A4F", LiquidGlassMaterialPolicy.GetActiveRowColor(isLightTheme: false, isWindowActive: false).ToArgbHex());
        Assert.Equal("#FFC4F3FF", LiquidGlassMaterialPolicy.GetActiveRowRimColor(isLightTheme: true).ToArgbHex());
        Assert.Equal("#FF48A0E5", LiquidGlassMaterialPolicy.GetActiveRowRimColor(isLightTheme: false).ToArgbHex());
        Assert.Equal("#FFD70015", LiquidGlassMaterialPolicy.GetUnreadBadgeColor(isLightTheme: true).ToArgbHex());
        Assert.Equal("#FFD70015", LiquidGlassMaterialPolicy.GetUnreadBadgeColor(isLightTheme: false).ToArgbHex());
        Assert.Equal("#FFF32E31", LiquidGlassMaterialPolicy.GetHangupIconColor(isLightTheme: true).ToArgbHex());
        Assert.Equal("#FFFF7272", LiquidGlassMaterialPolicy.GetHangupIconColor(isLightTheme: false).ToArgbHex());
        Assert.Equal("#FF386DB2", LiquidGlassMaterialPolicy.GetReplyAccentColor(isLightTheme: true).ToArgbHex());
        Assert.Equal("#FF78CEFA", LiquidGlassMaterialPolicy.GetReplyAccentColor(isLightTheme: false).ToArgbHex());
        Assert.Equal("#FFEB9641", LiquidGlassMaterialPolicy.GetEditAccentColor(isLightTheme: true).ToArgbHex());
        Assert.Equal("#FFEC9A46", LiquidGlassMaterialPolicy.GetEditAccentColor(isLightTheme: false).ToArgbHex());
        Assert.Equal("#FF4B7EF7", LiquidGlassMaterialPolicy.MixerActiveTrackColor.ToArgbHex());
        Assert.Equal("#3DFFFFFF", LiquidGlassMaterialPolicy.OverPhotoBorderColor.ToArgbHex());

        Assert.True(
            LiquidGlassMaterialPolicy.ComputeContrastRatio(white, LiquidGlassMaterialPolicy.GetUnreadBadgeColor(isLightTheme: true)) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio);
        Assert.True(
            LiquidGlassMaterialPolicy.ComputeContrastRatio(
                LiquidGlassMaterialPolicy.GetActiveRowTextColor(isLightTheme: true),
                LiquidGlassMaterialPolicy.GetActiveRowColor(isLightTheme: true)) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio);
        Assert.True(
            LiquidGlassMaterialPolicy.ComputeContrastRatio(
                LiquidGlassMaterialPolicy.GetActiveRowTextColor(isLightTheme: false),
                LiquidGlassMaterialPolicy.GetActiveRowColor(isLightTheme: false)) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio);

        // WelcomeView VAD recommended badge and inline ErrorBanner WCAG AA checks (#750 review).
        var darkCardBg = new LiquidGlassColor(0xFF, 0x3C, 0x3D, 0x3C);
        var lightCardBg = new LiquidGlassColor(0xFF, 0xFD, 0xFD, 0xFD);
        var darkVadPillBg = new LiquidGlassColor(0x26, 0x5E, 0x5C, 0xE6).CompositeOver(darkCardBg);
        var lightVadPillBg = new LiquidGlassColor(0x29, 0x58, 0x56, 0xD6).CompositeOver(lightCardBg);
        Assert.True(
            LiquidGlassMaterialPolicy.ComputeContrastRatio(new LiquidGlassColor(0xFF, 0xC2, 0xC1, 0xFF), darkVadPillBg)
            >= LiquidGlassMaterialPolicy.MinWcagContrastRatio);
        Assert.True(
            LiquidGlassMaterialPolicy.ComputeContrastRatio(new LiquidGlassColor(0xFF, 0x4B, 0x49, 0xC8), lightVadPillBg)
            >= LiquidGlassMaterialPolicy.MinWcagContrastRatio);

        var lightErrorBg = new LiquidGlassColor(0x24, 0xFF, 0x3B, 0x30).CompositeOver(new LiquidGlassColor(0xFF, 0xFF, 0xFF, 0xFF));
        var darkErrorBg = new LiquidGlassColor(0x2E, 0xFF, 0x45, 0x3A).CompositeOver(new LiquidGlassColor(0xFF, 0x1E, 0x1E, 0x1E));
        Assert.True(
            LiquidGlassMaterialPolicy.ComputeContrastRatio(new LiquidGlassColor(0xFF, 0xB4, 0x00, 0x12), lightErrorBg)
            >= LiquidGlassMaterialPolicy.MinWcagContrastRatio);
        Assert.True(
            LiquidGlassMaterialPolicy.ComputeContrastRatio(new LiquidGlassColor(0xFF, 0xFF, 0x69, 0x61), darkErrorBg)
            >= LiquidGlassMaterialPolicy.MinWcagContrastRatio);

        // Inactive SolidTranslucent chrome keeps tint alpha >= active SolidTranslucent.
        foreach (bool isLight in new[] { true, false })
        {
            LiquidGlassMaterialTokens activeSolid = LiquidGlassMaterialPolicy.GetTokens(
                LiquidGlassSurfaceRole.StaticChrome, LiquidGlassMaterialTier.SolidTranslucent, isLight, isWindowActive: true);
            LiquidGlassMaterialTokens inactiveSolid = LiquidGlassMaterialPolicy.GetTokens(
                LiquidGlassSurfaceRole.StaticChrome, LiquidGlassMaterialTier.SolidTranslucent, isLight, isWindowActive: false);
            Assert.True(inactiveSolid.TintColor.A >= activeSolid.TintColor.A);
        }
    }

    [Fact]
    public void GetTokens_ScrollingRow_ForcesZeroBlurAndNoAmbientShadow()
    {
        foreach (bool isLight in new[] { true, false })
        {
            LiquidGlassMaterialTokens tokens = LiquidGlassMaterialPolicy.GetTokens(
                LiquidGlassSurfaceRole.ScrollingRow,
                LiquidGlassMaterialTier.RefractiveGlass,
                isLight);

            Assert.Equal(LiquidGlassMaterialTier.SolidTranslucent, tokens.Tier);
            Assert.Equal(0.0f, tokens.BlurRadius);
            Assert.Equal(1.0f, tokens.Saturation);
            Assert.False(tokens.HasAmbientShadow);
        }
    }

    [Fact]
    public void GetTokens_LightAndDark_PreserveSpecularEdgesAndWcagAaContrast()
    {
        var lightCanvas = new LiquidGlassColor(0xFF, 0xF5, 0xF5, 0xF7);
        var darkCanvas = new LiquidGlassColor(0xFF, 0x16, 0x16, 0x18);

        foreach (LiquidGlassSurfaceRole role in Enum.GetValues<LiquidGlassSurfaceRole>())
        {
            foreach (LiquidGlassMaterialTier tier in Enum.GetValues<LiquidGlassMaterialTier>())
            {
                LiquidGlassMaterialTokens light = LiquidGlassMaterialPolicy.GetTokens(role, tier, isLightTheme: true);
                LiquidGlassMaterialTokens dark = LiquidGlassMaterialPolicy.GetTokens(role, tier, isLightTheme: false);

                // Light-mode ambient shadow only (matches Apple PlatformTypes.swift).
                Assert.Equal(role != LiquidGlassSurfaceRole.ScrollingRow, light.HasAmbientShadow);
                Assert.False(dark.HasAmbientShadow);

                // Specular highlight stays stronger at top edge than bottom edge.
                Assert.True(light.SpecularTopColor.A > light.SpecularBottomColor.A);
                Assert.True(dark.SpecularTopColor.A > dark.SpecularBottomColor.A);

                // WCAG AA >= 4.5:1 contrast on both tint-over-canvas and solid fallback surfaces.
                LiquidGlassColor lightComposed = light.TintColor.CompositeOver(lightCanvas);
                LiquidGlassColor darkComposed = dark.TintColor.CompositeOver(darkCanvas);
                Assert.True(
                    LiquidGlassMaterialPolicy.ComputeContrastRatio(light.ForegroundColor, lightComposed) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio,
                    $"Light tint contrast failed for {role}/{tier}");
                Assert.True(
                    LiquidGlassMaterialPolicy.ComputeContrastRatio(light.ForegroundColor, light.FallbackColor) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio,
                    $"Light fallback contrast failed for {role}/{tier}");
                Assert.True(
                    LiquidGlassMaterialPolicy.ComputeContrastRatio(dark.ForegroundColor, darkComposed) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio,
                    $"Dark tint contrast failed for {role}/{tier}");
                Assert.True(
                    LiquidGlassMaterialPolicy.ComputeContrastRatio(dark.ForegroundColor, dark.FallbackColor) >= LiquidGlassMaterialPolicy.MinWcagContrastRatio,
                    $"Dark fallback contrast failed for {role}/{tier}");
            }
        }
    }

    [Fact]
    public void G2ContinuousBlend_SmoothIntermediateAcrossAppleRange()
    {
        const double radius = 18.0;
        const double maxReach = LiquidGlassMaterialPolicy.ContinuousCornerMaxReach;

        Assert.Equal(0.0, LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(radius, radius, radius), 6);
        Assert.Equal(0.0, LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(radius, radius * 0.5, radius), 6);
        Assert.Equal(1.0, LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(radius, radius * maxReach, radius * maxReach), 6);
        Assert.Equal(1.0, LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(radius, radius * 3.0, radius * 3.0), 6);

        // Midpoint check (matches 108x38 pill with r=18 -> vertical avail = 19, ratio = 19/18).
        double midAvail = radius * (1.0 + maxReach) * 0.5;
        double midBlend = LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(radius, midAvail, midAvail * 2.0);
        Assert.InRange(midBlend, 0.49, 0.51);
        Assert.InRange(LiquidGlassMaterialPolicy.ComputeContinuousReach(midBlend), 1.25, 1.28);
    }

    [Fact]
    public void G2ContinuousPath_ToolbarPill108x38R18_BoundsAndSymmetry()
    {
        G2CornerPath path = LiquidGlassMaterialPolicy.BuildContinuousRoundedRectPath(108.0, 38.0, 18.0);

        Assert.False(path.IsEmpty);
        Assert.Equal(16, path.Commands.Count); // 4 straight edges + 4 * 3 cubic segments
        AssertAllPointsFiniteAndInBounds(path, 108.0, 38.0);

        // Verify horizontal & vertical mirror symmetry of the full closed contour (corner starts, lines, and Bézier controls).
        var allPoints = new List<G2Point> { path.StartPoint };
        foreach (G2CornerCommand cmd in path.Commands)
        {
            if (cmd.IsLine)
            {
                allPoints.Add(cmd.EndPoint);
            }
            else
            {
                allPoints.Add(cmd.Control1);
                allPoints.Add(cmd.Control2);
                allPoints.Add(cmd.EndPoint);
            }
        }

        Assert.Equal(41, allPoints.Count); // 1 start + 4 edge ends + 36 cubic points
        foreach (G2Point pt in allPoints)
        {
            AssertContainsPoint(allPoints, new G2Point(108.0 - pt.X, pt.Y));
            AssertContainsPoint(allPoints, new G2Point(pt.X, 38.0 - pt.Y));
            AssertContainsPoint(allPoints, new G2Point(108.0 - pt.X, 38.0 - pt.Y));
        }

        // Verify the contour closes exactly back onto StartPoint.
        G2Point finalPoint = path.Commands[^1].EndPoint;
        Assert.Equal(path.StartPoint.X, finalPoint.X, 6);
        Assert.Equal(path.StartPoint.Y, finalPoint.Y, 6);

        // Verify every straight-edge LineTo aligns strictly with the continuous corner reach on 108x38 (r=18 -> reach=19).
        double vertBlend = LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(18.0, 19.0, 54.0);
        double expectedReach = 18.0 * LiquidGlassMaterialPolicy.ComputeContinuousReach(vertBlend);
        Assert.InRange(vertBlend, 0.05, 0.20);
        Assert.Equal(19.0, expectedReach, 6);
        Assert.Equal(19.0, path.StartPoint.X, 6);
        Assert.Equal(0.0, path.StartPoint.Y, 6);
        Assert.Equal(89.0, path.Commands[0].EndPoint.X, 6);
        Assert.Equal(0.0, path.Commands[0].EndPoint.Y, 6);
        Assert.Equal(108.0, path.Commands[4].EndPoint.X, 6);
        Assert.Equal(19.0, path.Commands[4].EndPoint.Y, 6);
        Assert.Equal(19.0, path.Commands[8].EndPoint.X, 6);
        Assert.Equal(38.0, path.Commands[8].EndPoint.Y, 6);
        Assert.Equal(0.0, path.Commands[12].EndPoint.X, 6);
        Assert.Equal(19.0, path.Commands[12].EndPoint.Y, 6);
    }

    [Theory]
    [InlineData(0.0, 100.0, 18.0)]
    [InlineData(100.0, 0.0, 18.0)]
    [InlineData(-50.0, 40.0, 18.0)]
    [InlineData(double.NaN, 40.0, 18.0)]
    [InlineData(100.0, double.PositiveInfinity, 18.0)]
    public void G2ContinuousPath_DegenerateAndNonFiniteDimensions_ReturnsEmpty(
        double width,
        double height,
        double radius)
    {
        G2CornerPath path = LiquidGlassMaterialPolicy.BuildContinuousRoundedRectPath(width, height, radius);
        Assert.True(path.IsEmpty);
    }

    [Fact]
    public void G2ContinuousPath_NaNAndOversizedRadii_ClampsSafelyWithoutThrowing()
    {
        G2CornerPath path = LiquidGlassMaterialPolicy.BuildContinuousRoundedRectPath(
            60.0,
            30.0,
            double.NaN,
            999.0,
            -12.0,
            double.PositiveInfinity);

        Assert.False(path.IsEmpty);
        Assert.Equal(0.0, path.TopLeftRadius);
        Assert.Equal(0.0, path.BottomRightRadius);
        Assert.Equal(0.0, path.BottomLeftRadius);
        Assert.InRange(path.TopRightRadius, 0.0, 30.0);
        AssertAllPointsFiniteAndInBounds(path, 60.0, 30.0);
    }

    [Fact]
    public void G2ContinuousBlend_NaNAndNegativeInputs_ReturnZero()
    {
        Assert.Equal(0.0, LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(double.NaN, 20.0, 20.0));
        Assert.Equal(0.0, LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(10.0, double.NaN, 20.0));
        Assert.Equal(0.0, LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(10.0, 20.0, double.NegativeInfinity));
        Assert.Equal(0.0, LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(-5.0, 20.0, 20.0));
        Assert.Equal(1.0, LiquidGlassMaterialPolicy.ComputeContinuousReach(double.NaN));
    }

    private static void AssertAllPointsFiniteAndInBounds(G2CornerPath path, double width, double height)
    {
        const double epsilon = 1e-6;
        AssertPointInBounds(path.StartPoint, width, height, epsilon);
        foreach (G2CornerCommand cmd in path.Commands)
        {
            AssertPointInBounds(cmd.Control1, width, height, epsilon);
            AssertPointInBounds(cmd.Control2, width, height, epsilon);
            AssertPointInBounds(cmd.EndPoint, width, height, epsilon);
        }
    }

    private static void AssertPointInBounds(G2Point point, double width, double height, double epsilon)
    {
        Assert.True(double.IsFinite(point.X) && double.IsFinite(point.Y), $"Non-finite point: {point}");
        Assert.InRange(point.X, -epsilon, width + epsilon);
        Assert.InRange(point.Y, -epsilon, height + epsilon);
    }

    private static void AssertContainsPoint(IReadOnlyList<G2Point> points, G2Point expected)
    {
        const double tolerance = 1e-6;
        bool found = points.Any(p => Math.Abs(p.X - expected.X) <= tolerance && Math.Abs(p.Y - expected.Y) <= tolerance);
        Assert.True(found, $"Expected symmetric point ({expected.X:F4}, {expected.Y:F4}) not found in path.");
    }
}
