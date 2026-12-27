namespace Mumbo.Core.Models;

/// <summary>Side of a chat bubble that carries the curved tail.</summary>
public enum MacBubbleTail
{
    None,
    Left,
    Right,
}

/// <summary>
/// Contour math for macOS-style chat bubbles, ported from <c>IMessageBubbleShape.swift</c>.
/// The tail reaches <see cref="TailWidth"/> beyond the body, so text padding is the same with or without it.
/// </summary>
public static class MacBubbleGeometry
{
    public const double TailWidth = 7.0;
    public const double TailHeight = 11.0;

    /// <summary>
    /// Builds a closed contour inside a <paramref name="width"/> x <paramref name="height"/> body.
    /// <paramref name="inset"/> moves the contour inward, which keeps a stroke inside the fill
    /// (SwiftUI <c>strokeBorder</c>).
    /// </summary>
    public static G2CornerPath Build(
        double width,
        double height,
        double radius,
        MacBubbleTail tail = MacBubbleTail.None,
        double inset = 0.0)
    {
        double w = width - (inset * 2.0);
        double h = height - (inset * 2.0);
        double r = Math.Max(0.0, radius - inset);

        G2CornerPath path = tail == MacBubbleTail.None || !double.IsFinite(w) || !double.IsFinite(h) || w <= 1.0 || h <= 1.0
            ? LiquidGlassMaterialPolicy.BuildContinuousRoundedRectPath(w, h, r)
            : BuildWithRightTail(w, h, r);

        if (path.IsEmpty)
        {
            return path;
        }

        bool mirror = tail == MacBubbleTail.Left;
        G2Point Map(G2Point p) => new((mirror ? w - p.X : p.X) + inset, p.Y + inset);

        return path with
        {
            StartPoint = Map(path.StartPoint),
            Commands = [.. path.Commands.Select(c => new G2CornerCommand(c.IsLine, Map(c.Control1), Map(c.Control2), Map(c.EndPoint)))],
        };
    }

    private static G2CornerPath BuildWithRightTail(double w, double h, double radius)
    {
        double r = Math.Min(radius, Math.Min(w, h) * 0.5);
        double halfW = w * 0.5;
        double halfH = h * 0.5;
        double tailH = Math.Min(TailHeight, Math.Max(6.0, h - r - 2.0));

        double corner = LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(r, halfH, halfW);
        double topRight = LiquidGlassMaterialPolicy.ComputeContinuousBlendFactor(r, halfW, Math.Max(r, h - tailH - 1.0));
        double reach = r * LiquidGlassMaterialPolicy.ComputeContinuousReach(corner);
        double topRightReach = r * LiquidGlassMaterialPolicy.ComputeContinuousReach(topRight);

        var commands = new List<G2CornerCommand>(16)
        {
            G2CornerCommand.LineTo(new G2Point(w - topRightReach, 0.0)),
        };
        AddCorner(commands, new G2Point(w, 0.0), new G2Point(-1.0, 0.0), new G2Point(0.0, 1.0), r, topRight);

        double joinX = Math.Max(reach, w - Math.Max(reach, TailWidth + 7.0));
        commands.Add(G2CornerCommand.LineTo(new G2Point(w, Math.Max(topRightReach, h - tailH))));
        commands.Add(G2CornerCommand.CubicTo(
            new G2Point(w, h - (tailH * 0.42)),
            new G2Point(w + (TailWidth * 0.48), h - (tailH * 0.14)),
            new G2Point(w + TailWidth, h - 0.5)));
        commands.Add(G2CornerCommand.CubicTo(
            new G2Point(w + (TailWidth * 0.48), h + 0.35),
            new G2Point(w + (TailWidth * 0.04), h - 0.85),
            new G2Point(w - 1.6, h - 2.6)));
        commands.Add(G2CornerCommand.CubicTo(
            new G2Point(w - 4.2, h - 0.15),
            new G2Point(joinX + ((w - joinX) * 0.45), h),
            new G2Point(joinX, h)));

        commands.Add(G2CornerCommand.LineTo(new G2Point(reach, h)));
        AddCorner(commands, new G2Point(0.0, h), new G2Point(1.0, 0.0), new G2Point(0.0, -1.0), r, corner);
        commands.Add(G2CornerCommand.LineTo(new G2Point(0.0, reach)));
        AddCorner(commands, new G2Point(0.0, 0.0), new G2Point(0.0, 1.0), new G2Point(1.0, 0.0), r, corner);

        return new G2CornerPath(new G2Point(reach, 0.0), commands, w, h, r, r, r, r);
    }

    // Same three-segment corner as IMessageBubbleShape.addContinuousCorner.
    private static void AddCorner(List<G2CornerCommand> commands, G2Point vertex, G2Point inDir, G2Point outDir, double r, double blend)
    {
        double Lerp(double a, double b) => a + ((b - a) * blend);
        G2Point Pt(double u, double v) => new(
            vertex.X + (((inDir.X * u) + (outDir.X * v)) * r),
            vertex.Y + (((inDir.Y * u) + (outDir.Y * v)) * r));

        double nearU = Lerp(0.6303, 0.6314939857);
        double nearV = Lerp(0.0709, 0.0749114007);
        double midU = Lerp(0.3750, 0.3728240132);
        double midV = Lerp(0.1725, 0.1690600067);
        double farU = Lerp(0.8734, 1.0884900093);
        double farV = Lerp(0.7479, 0.8684070110);
        double lift = Lerp(0.0241, 0.0);

        commands.Add(G2CornerCommand.CubicTo(Pt(farU, 0.0), Pt(farV, lift), Pt(nearU, nearV)));
        commands.Add(G2CornerCommand.CubicTo(Pt(midU, midV), Pt(midV, midU), Pt(nearV, nearU)));
        commands.Add(G2CornerCommand.CubicTo(Pt(lift, farV), Pt(0.0, farU), Pt(0.0, LiquidGlassMaterialPolicy.ComputeContinuousReach(blend))));
    }
}
