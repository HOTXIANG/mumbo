using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class MacBubbleGeometryTests
{
    [Fact]
    public void Build_WithoutTail_MatchesContinuousRoundedRect()
    {
        G2CornerPath expected = LiquidGlassMaterialPolicy.BuildContinuousRoundedRectPath(200, 80, 18);
        G2CornerPath actual = MacBubbleGeometry.Build(200, 80, 18);

        Assert.Equal(expected.StartPoint, actual.StartPoint);
        Assert.Equal(expected.Commands, actual.Commands);
    }

    [Theory]
    [InlineData(34)]
    [InlineData(35)]
    [InlineData(120)]
    public void Build_RightTail_StaysInsideBodyExceptTail(double height)
    {
        G2CornerPath path = MacBubbleGeometry.Build(200, height, 18, MacBubbleTail.Right);
        G2Point[] ends = [.. path.Commands.Select(c => c.EndPoint)];

        Assert.Equal(200 + MacBubbleGeometry.TailWidth, ends.Max(p => p.X), 6);
        Assert.True(ends.Min(p => p.X) >= 0);
        Assert.All(ends, p => Assert.InRange(p.Y, 0, height));
        Assert.Equal(path.StartPoint.X, ends[^1].X, 6);
        Assert.Equal(path.StartPoint.Y, ends[^1].Y, 6);
    }

    [Fact]
    public void Build_LeftTail_IsMirrorOfRightTail()
    {
        G2CornerPath right = MacBubbleGeometry.Build(180, 60, 18, MacBubbleTail.Right);
        G2CornerPath left = MacBubbleGeometry.Build(180, 60, 18, MacBubbleTail.Left);

        Assert.Equal(right.Commands.Count, left.Commands.Count);
        foreach ((G2CornerCommand r, G2CornerCommand l) in right.Commands.Zip(left.Commands))
        {
            Assert.Equal(180 - r.EndPoint.X, l.EndPoint.X, 6);
            Assert.Equal(r.EndPoint.Y, l.EndPoint.Y, 6);
        }
    }

    [Fact]
    public void Build_Inset_KeepsStrokeInsideFill()
    {
        G2CornerPath path = MacBubbleGeometry.Build(200, 60, 18, MacBubbleTail.None, inset: 0.5);

        Assert.Equal(0.5, path.StartPoint.Y, 6);
        Assert.Equal(199.5, path.Commands.Max(c => c.EndPoint.X), 6);
        Assert.Equal(59.5, path.Commands.Max(c => c.EndPoint.Y), 6);
    }

    [Theory]
    [InlineData(0, 40)]
    [InlineData(-5, 40)]
    [InlineData(double.NaN, 40)]
    [InlineData(40, double.PositiveInfinity)]
    public void Build_DegenerateSize_IsEmpty(double width, double height) =>
        Assert.True(MacBubbleGeometry.Build(width, height, 18, MacBubbleTail.Right).IsEmpty);
}
