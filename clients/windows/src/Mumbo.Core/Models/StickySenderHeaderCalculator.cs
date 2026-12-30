namespace Mumbo.Core.Models;

/// <summary>
/// Viewport-relative vertical bounds for a header-bearing chat message group.
/// <paramref name="GroupMinY"/> tracks the top edge of the group's sender header pill
/// (excluding any centered time separator rendered above it), and <paramref name="GroupMaxY"/>
/// tracks the bottom edge of the group's final message row.
/// </summary>
public readonly record struct StickySenderHeaderGroup(
    string GroupId,
    double GroupMinY,
    double GroupMaxY,
    double HeaderHeight);

/// <summary>
/// Resolved sticky floating sender header target and vertical push-up offset.
/// </summary>
public readonly record struct StickySenderHeaderState(
    string ActiveGroupId,
    double OffsetY);

/// <summary>
/// Pure-C# sticky sender header pinning and push-up collision calculator matching the
/// Apple benchmark (<c>docs/ui-reference/sticky-sender-headers/README.md</c>).
/// </summary>
public static class StickySenderHeaderCalculator
{
    /// <summary>Default pixel quantization step for transform-write deduplication.</summary>
    public const double DefaultRoundingQuantum = 0.5;

    /// <summary>
    /// Selects the active header-bearing group spanning <paramref name="topInset"/> and computes
    /// its vertical push-up offset (<c>min(0, groupMaxY - topInset - headerHeight)</c>).
    /// When multiple eligible groups overlap transiently, the last eligible group in timeline
    /// order wins. Normalizes <c>-0.0</c> to <c>0.0</c>.
    /// </summary>
    public static StickySenderHeaderState? Compute(
        IReadOnlyList<StickySenderHeaderGroup> groups,
        double topInset = 0.0)
    {
        ArgumentNullException.ThrowIfNull(groups);
        if (groups.Count == 0 || !double.IsFinite(topInset))
        {
            return null;
        }

        StickySenderHeaderGroup? selected = null;
        for (int i = 0; i < groups.Count; i++)
        {
            StickySenderHeaderGroup group = groups[i];
            if (string.IsNullOrEmpty(group.GroupId)
                || !double.IsFinite(group.GroupMinY)
                || !double.IsFinite(group.GroupMaxY)
                || !double.IsFinite(group.HeaderHeight)
                || group.HeaderHeight <= 0.0)
            {
                continue;
            }

            if (group.GroupMinY <= topInset && group.GroupMaxY > topInset)
            {
                selected = group;
            }
        }

        if (selected is not StickySenderHeaderGroup active)
        {
            return null;
        }

        double rawOffsetY = Math.Min(0.0, active.GroupMaxY - topInset - active.HeaderHeight);
        if (!double.IsFinite(rawOffsetY) || rawOffsetY <= -active.HeaderHeight)
        {
            return null;
        }

        double offsetY = rawOffsetY == 0.0 ? 0.0 : rawOffsetY;
        return new StickySenderHeaderState(active.GroupId, offsetY);
    }

    /// <summary>
    /// Quantizes a vertical push-up offset to <paramref name="quantum"/> pixels and normalizes
    /// <c>-0.0</c> to <c>0.0</c> so UI layers only update transforms on meaningful pixel deltas.
    /// </summary>
    public static double RoundOffsetPixels(double offsetY, double quantum = DefaultRoundingQuantum)
    {
        if (!double.IsFinite(offsetY) || offsetY == 0.0)
        {
            return 0.0;
        }

        if (!double.IsFinite(quantum) || quantum <= 0.0)
        {
            return offsetY;
        }

        double rounded = Math.Round(offsetY / quantum, MidpointRounding.AwayFromZero) * quantum;
        if (!double.IsFinite(rounded))
        {
            return offsetY;
        }

        return rounded == 0.0 ? 0.0 : rounded;
    }
}
