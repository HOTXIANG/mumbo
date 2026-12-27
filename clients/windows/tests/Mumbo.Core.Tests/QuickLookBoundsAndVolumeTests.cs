using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class QuickLookBoundsAndVolumeTests
{
    [Fact]
    public void ClipToViewport_PartiallyVisibleRect_ClipsToIntersection()
    {
        var rect = new QuickLookSourceRect(50, -40, 200, 120);
        var viewport = new QuickLookSourceRect(0, 0, 800, 600);

        QuickLookSourceRect clipped = QuickLookSourceRect.ClipToViewport(rect, viewport);

        Assert.True(clipped.IsValid);
        Assert.Equal(50, clipped.X);
        Assert.Equal(0, clipped.Y);
        Assert.Equal(200, clipped.Width);
        Assert.Equal(80, clipped.Height);
    }

    [Fact]
    public void ClipToViewport_OffscreenOrSubPixelIntersection_ReturnsEmpty()
    {
        var viewport = new QuickLookSourceRect(0, 0, 400, 300);

        Assert.False(QuickLookSourceRect.ClipToViewport(
            new QuickLookSourceRect(0, 320, 100, 100),
            viewport).IsValid);

        Assert.False(QuickLookSourceRect.ClipToViewport(
            new QuickLookSourceRect(0, 299.2, 100, 100),
            viewport).IsValid);

        Assert.False(QuickLookSourceRect.ClipToViewport(
            new QuickLookSourceRect(double.NaN, 10, 100, 100),
            viewport).IsValid);
    }

    [Fact]
    public void QuickLookFrameStore_UnregisterOldOwner_PreservesNewChannelOwnerProbe()
    {
        var store = new QuickLookFrameStore();
        var oldChannelOwner = new object();
        var newChannelOwner = new object();
        var oldRect = new QuickLookSourceRect(10, 10, 120, 120);
        var newRect = new QuickLookSourceRect(40, 80, 160, 120);

        store.SetPrimaryResolver("att-shared", oldChannelOwner, fillsBounds: true, () => oldRect);
        store.UpdateCachedFrame("att-shared", oldRect);
        store.SetPrimaryResolver("att-shared", newChannelOwner, fillsBounds: false, () => newRect);

        // Simulate old channel control dismantling after new channel mounted.
        store.UnregisterOwner(oldChannelOwner);

        QuickLookFrameEntry? resolved = store.ResolveEntry("att-shared");
        Assert.NotNull(resolved);
        Assert.Equal(newRect, resolved.Value.Rect);
        Assert.False(resolved.Value.FillsBounds);
    }

    [Fact]
    public void QuickLookFrameStore_AliveClippedPrimary_DoesNotFallBackToStaleCache()
    {
        var store = new QuickLookFrameStore();
        var owner = new object();

        store.UpdateCachedFrame("att-1", new QuickLookSourceRect(20, 20, 100, 100));
        store.SetPrimaryResolver("att-1", owner, fillsBounds: false, () => QuickLookSourceRect.Empty);

        QuickLookFrameEntry? resolved = store.ResolveEntry("att-1");

        Assert.NotNull(resolved);
        Assert.False(resolved.Value.Rect.IsValid);
        Assert.False(resolved.Value.FillsBounds);
    }

    [Fact]
    public void QuickLookFrameStore_StackFallbackResolvers_TrackTopCardForSiblings()
    {
        var store = new QuickLookFrameStore();
        var stackOwner = new object();
        var deckRect = new QuickLookSourceRect(100, 200, 210, 220);

        store.SetPrimaryResolver("att-a", stackOwner, fillsBounds: true, () => deckRect);
        store.SetFallbackResolver("att-b", stackOwner, fillsBounds: true, () => deckRect);

        QuickLookFrameEntry? primary = store.ResolveEntry("att-a");
        QuickLookFrameEntry? fallback = store.ResolveEntry("att-b");

        Assert.Equal(new QuickLookFrameEntry(deckRect, true), primary);
        Assert.Equal(new QuickLookFrameEntry(deckRect, true), fallback);

        store.UnregisterOwner(stackOwner);
        Assert.Null(store.ResolveEntry("att-a"));
        Assert.Null(store.ResolveEntry("att-b"));
        Assert.Equal(0, store.TrackedAttachmentCount);
    }

    [Fact]
    public void QuickLookFrameStore_MultipleGridTiles_ResolveIndependentBounds()
    {
        var store = new QuickLookFrameStore();
        var gridOwner = new object();
        var tile1 = new QuickLookSourceRect(20, 40, 130, 130);
        var tile2 = new QuickLookSourceRect(156, 40, 130, 130);

        store.SetPrimaryResolver("g-1", gridOwner, fillsBounds: true, () => tile1);
        store.SetPrimaryResolver("g-2", gridOwner, fillsBounds: true, () => tile2);

        Assert.Equal(new QuickLookFrameEntry(tile1, true), store.ResolveEntry("g-1"));
        Assert.Equal(new QuickLookFrameEntry(tile2, true), store.ResolveEntry("g-2"));
    }

    [Fact]
    public void QuickLookFrameStore_FillsBounds_TrueForStackGrid_FalseForSingle()
    {
        var store = new QuickLookFrameStore();
        var singleOwner = new object();
        var stackOwner = new object();
        var box = new QuickLookSourceRect(0, 0, 200, 200);

        store.SetPrimaryResolver("single-1", singleOwner, fillsBounds: false, () => box);
        store.SetPrimaryResolver("stack-1", stackOwner, fillsBounds: true, () => box);

        // Wide 2:1 image inside a square 200x200 box:
        // fillsBounds=false fits to 200x100 centered vertically (Y=50).
        QuickLookSourceRect fitted = PhotoStackMath.ComputeFittedRectWithinBounds(800, 400, box);
        Assert.Equal(0, fitted.X, 4);
        Assert.Equal(50, fitted.Y, 4);
        Assert.Equal(200, fitted.Width, 4);
        Assert.Equal(100, fitted.Height, 4);

        var singleZoom = PhotoStackMath.ComputeOriginZoomTransform(
            box,
            fillsBounds: false,
            targetX: 200,
            targetY: 200,
            targetWidth: 800,
            targetHeight: 400,
            pixelWidth: 800,
            pixelHeight: 400);
        var fillZoom = PhotoStackMath.ComputeOriginZoomTransform(
            box,
            fillsBounds: true,
            targetX: 200,
            targetY: 200,
            targetWidth: 800,
            targetHeight: 400,
            pixelWidth: 800,
            pixelHeight: 400);

        Assert.Equal(0.25, singleZoom.Scale, 4);
        Assert.Equal(0.25, fillZoom.Scale, 4);

        // Portrait 1:2 image inside square 200x200 bounds zooms to 400x800:
        // fillsBounds=false fits to 100x200 (scale=0.25), fillsBounds=true uses full 200x200 (scale=0.25).
        QuickLookSourceRect fittedPortrait = PhotoStackMath.ComputeFittedRectWithinBounds(400, 800, box);
        Assert.Equal(50, fittedPortrait.X, 4);
        Assert.Equal(0, fittedPortrait.Y, 4);
        Assert.Equal(100, fittedPortrait.Width, 4);
        Assert.Equal(200, fittedPortrait.Height, 4);
    }

    [Fact]
    public void VolumeSliderMath_RoundsToNearestPercentAndSnapsNearUnity()
    {
        // Rounding to 1%
        Assert.Equal(43.0, VolumeSliderMath.SnapPercent(42.6));
        Assert.Equal(42.0, VolumeSliderMath.SnapPercent(42.4));
        Assert.Equal(137.0, VolumeSliderMath.SnapPercent(136.5));

        // Magnetic snap to 100% within ±2.5%
        Assert.Equal(100.0, VolumeSliderMath.SnapPercent(98.0));
        Assert.Equal(100.0, VolumeSliderMath.SnapPercent(102.0));
        Assert.Equal(100.0, VolumeSliderMath.SnapPercent(100.4));

        // Outside snap band keeps rounded integer percent
        Assert.Equal(97.0, VolumeSliderMath.SnapPercent(97.4));
        Assert.Equal(103.0, VolumeSliderMath.SnapPercent(102.6));

        // Clamping & non-finite fallback
        Assert.Equal(0.0, VolumeSliderMath.SnapPercent(-12.0));
        Assert.Equal(200.0, VolumeSliderMath.SnapPercent(245.0));
        Assert.Equal(100.0, VolumeSliderMath.SnapPercent(double.NaN));

        Assert.Equal("100%", VolumeSliderMath.FormatPercent(100.0));
        Assert.Equal("74%", VolumeSliderMath.FormatPercent(73.6));
    }
}
