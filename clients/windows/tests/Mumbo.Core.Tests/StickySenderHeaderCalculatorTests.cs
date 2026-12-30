using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class StickySenderHeaderCalculatorTests
{
    [Fact]
    public void Compute_ReturnsNullForEmptyInput()
    {
        Assert.Null(StickySenderHeaderCalculator.Compute([], topInset: 8.0));
        Assert.Throws<ArgumentNullException>(() => StickySenderHeaderCalculator.Compute(null!, topInset: 8.0));
    }

    [Fact]
    public void Compute_ReturnsNullWhenSingleGroupRemainsBelowTopInset()
    {
        StickySenderHeaderGroup[] groups =
        [
            new("grp-1", GroupMinY: 8.5, GroupMaxY: 160.0, HeaderHeight: 30.0),
        ];

        Assert.Null(StickySenderHeaderCalculator.Compute(groups, topInset: 8.0));
    }

    [Fact]
    public void Compute_PinsAtZeroWhenGroupSpansTopInsetIncludingExactBoundary()
    {
        StickySenderHeaderGroup[] atBoundary =
        [
            new("grp-1", GroupMinY: 8.0, GroupMaxY: 160.0, HeaderHeight: 30.0),
        ];
        StickySenderHeaderState? boundaryState = StickySenderHeaderCalculator.Compute(atBoundary, topInset: 8.0);
        Assert.NotNull(boundaryState);
        Assert.Equal("grp-1", boundaryState.Value.ActiveGroupId);
        Assert.Equal(0.0, boundaryState.Value.OffsetY);
        Assert.False(double.IsNegative(boundaryState.Value.OffsetY));

        StickySenderHeaderGroup[] scrolledMid =
        [
            new("grp-1", GroupMinY: -40.0, GroupMaxY: 38.0, HeaderHeight: 30.0),
        ];
        StickySenderHeaderState? midState = StickySenderHeaderCalculator.Compute(scrolledMid, topInset: 8.0);
        Assert.NotNull(midState);
        Assert.Equal("grp-1", midState.Value.ActiveGroupId);
        Assert.Equal(0.0, midState.Value.OffsetY);
        Assert.False(double.IsNegative(midState.Value.OffsetY));
    }

    [Fact]
    public void Compute_CalculatesPushUpCollisionAndClearsPastBottom()
    {
        // groupMaxY (26) - topInset (8) - headerHeight (30) = -12
        StickySenderHeaderGroup[] pushing =
        [
            new("grp-1", GroupMinY: -90.0, GroupMaxY: 26.0, HeaderHeight: 30.0),
        ];
        StickySenderHeaderState? pushingState = StickySenderHeaderCalculator.Compute(pushing, topInset: 8.0);
        Assert.NotNull(pushingState);
        Assert.Equal("grp-1", pushingState.Value.ActiveGroupId);
        Assert.Equal(-12.0, pushingState.Value.OffsetY, precision: 6);

        // Exactly at topInset (groupMaxY == topInset) is fully scrolled past.
        StickySenderHeaderGroup[] pastBottom =
        [
            new("grp-1", GroupMinY: -120.0, GroupMaxY: 8.0, HeaderHeight: 30.0),
        ];
        Assert.Null(StickySenderHeaderCalculator.Compute(pastBottom, topInset: 8.0));

        // Floating-point edge where groupMaxY - topInset - headerHeight <= -headerHeight.
        StickySenderHeaderGroup[] fpEdge =
        [
            new("grp-1", GroupMinY: -120.0, GroupMaxY: 1000.0 + 1e-16, HeaderHeight: 30.0),
        ];
        Assert.Null(StickySenderHeaderCalculator.Compute(fpEdge, topInset: 1000.0));
    }

    [Fact]
    public void Compute_HandlesConsecutiveGroupHandoffAndTieBreaking()
    {
        // Gap between grp-1 bottom (24) and grp-2 sender header top (46, e.g. centered time separator in between).
        StickySenderHeaderGroup[] handoffWithSeparator =
        [
            new("grp-1", GroupMinY: -100.0, GroupMaxY: 24.0, HeaderHeight: 30.0),
            new("grp-2", GroupMinY: 46.0, GroupMaxY: 220.0, HeaderHeight: 30.0),
        ];
        StickySenderHeaderState? first = StickySenderHeaderCalculator.Compute(handoffWithSeparator, topInset: 8.0);
        Assert.NotNull(first);
        Assert.Equal("grp-1", first.Value.ActiveGroupId);
        Assert.Equal(-14.0, first.Value.OffsetY, precision: 6);

        // Once grp-1 scrolls above topInset while grp-2's header (below its separator) is still below topInset, clear overlay.
        StickySenderHeaderGroup[] separatorWindow =
        [
            new("grp-1", GroupMinY: -120.0, GroupMaxY: 4.0, HeaderHeight: 30.0),
            new("grp-2", GroupMinY: 26.0, GroupMaxY: 200.0, HeaderHeight: 30.0),
        ];
        Assert.Null(StickySenderHeaderCalculator.Compute(separatorWindow, topInset: 8.0));

        // Transient overlap selects the last eligible group in timeline order (including exact ties).
        StickySenderHeaderGroup[] overlapping =
        [
            new("grp-a", GroupMinY: -20.0, GroupMaxY: 140.0, HeaderHeight: 30.0),
            new("grp-b", GroupMinY: -20.0, GroupMaxY: 110.0, HeaderHeight: 30.0),
        ];
        StickySenderHeaderState? tieWinner = StickySenderHeaderCalculator.Compute(overlapping, topInset: 8.0);
        Assert.NotNull(tieWinner);
        Assert.Equal("grp-b", tieWinner.Value.ActiveGroupId);
        Assert.Equal(0.0, tieWinner.Value.OffsetY);
    }

    [Fact]
    public void Compute_IgnoresInvalidGroupsAndNonFiniteInputs()
    {
        StickySenderHeaderGroup[] invalidOnly =
        [
            new("", GroupMinY: -10.0, GroupMaxY: 100.0, HeaderHeight: 30.0),
            new("grp-nan-min", GroupMinY: double.NaN, GroupMaxY: 100.0, HeaderHeight: 30.0),
            new("grp-inf-max", GroupMinY: -10.0, GroupMaxY: double.PositiveInfinity, HeaderHeight: 30.0),
            new("grp-nan-h", GroupMinY: -10.0, GroupMaxY: 100.0, HeaderHeight: double.NaN),
            new("grp-zero-h", GroupMinY: -10.0, GroupMaxY: 100.0, HeaderHeight: 0.0),
            new("grp-neg-h", GroupMinY: -10.0, GroupMaxY: 100.0, HeaderHeight: -12.0),
        ];

        Assert.Null(StickySenderHeaderCalculator.Compute(invalidOnly, topInset: 8.0));
        Assert.Null(StickySenderHeaderCalculator.Compute(
            [new("grp-valid", GroupMinY: -10.0, GroupMaxY: 100.0, HeaderHeight: 30.0)],
            topInset: double.NaN));
        Assert.Null(StickySenderHeaderCalculator.Compute(
            [new("grp-valid", GroupMinY: -10.0, GroupMaxY: 100.0, HeaderHeight: 30.0)],
            topInset: double.PositiveInfinity));

        StickySenderHeaderGroup[] mixed =
        [
            new("grp-valid", GroupMinY: -10.0, GroupMaxY: 100.0, HeaderHeight: 30.0),
            new("grp-invalid", GroupMinY: -5.0, GroupMaxY: 90.0, HeaderHeight: 0.0),
        ];
        StickySenderHeaderState? result = StickySenderHeaderCalculator.Compute(mixed, topInset: 8.0);
        Assert.NotNull(result);
        Assert.Equal("grp-valid", result.Value.ActiveGroupId);
    }

    [Fact]
    public void RoundOffsetPixels_QuantizesDedupsAndNormalizesNegativeZero()
    {
        double negativeZero = StickySenderHeaderCalculator.RoundOffsetPixels(-0.0);
        Assert.Equal(0.0, negativeZero);
        Assert.False(double.IsNegative(negativeZero));

        double tinyNegative = StickySenderHeaderCalculator.RoundOffsetPixels(-0.1, quantum: 0.5);
        Assert.Equal(0.0, tinyNegative);
        Assert.False(double.IsNegative(tinyNegative));

        Assert.Equal(-12.5, StickySenderHeaderCalculator.RoundOffsetPixels(-12.3, quantum: 0.5));
        Assert.Equal(-12.5, StickySenderHeaderCalculator.RoundOffsetPixels(-12.4, quantum: 0.5));
        Assert.Equal(-12.0, StickySenderHeaderCalculator.RoundOffsetPixels(-12.2, quantum: 0.5));
        Assert.Equal(-12.0, StickySenderHeaderCalculator.RoundOffsetPixels(-12.3, quantum: 1.0));
        Assert.Equal(0.0, StickySenderHeaderCalculator.RoundOffsetPixels(double.NaN));
        Assert.Equal(-12.3, StickySenderHeaderCalculator.RoundOffsetPixels(-12.3, quantum: 0.0));
    }
}
