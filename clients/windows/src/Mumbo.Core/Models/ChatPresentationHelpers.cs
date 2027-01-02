using System.Globalization;

namespace Mumbo.Core.Models;

/// <summary>Position of a chat bubble within a consecutive same-sender group.</summary>
public enum BubbleGroupPosition
{
    Single = 0,
    First = 1,
    Middle = 2,
    Last = 3,
}

/// <summary>Per-corner radii matching WinUI <c>CornerRadius(TL, TR, BR, BL)</c> order.</summary>
public readonly record struct BubbleCornerRadii(
    double TopLeft,
    double TopRight,
    double BottomRight,
    double BottomLeft);

/// <summary>Delivery status displayed beneath outgoing chat messages.</summary>
public enum ChatMessageDeliveryState
{
    Sent = 0,
    Sending = 1,
    Failed = 2,
}

/// <summary>Routing decision for a composer paste action.</summary>
public enum ClipboardPasteDecision
{
    PasteTextNormally = 0,
    AttachBitmap = 1,
    AttachImageFiles = 2,
    RejectDisconnected = 3,
    RejectOverLimit = 4,
    RejectNoSupportedImage = 5,
}

/// <summary>
/// Geometry and motion tokens replicating Apple's <c>IMessageBubbleMetrics</c>
/// (<c>docs/ui-reference/imessage-chat-v2/README.md</c>).
/// </summary>
public static class IMessageBubbleMetrics
{
    public const double OuterCornerRadius = 18.0;
    /// <summary>Retained for source compatibility only; v2 applies uniform <see cref="OuterCornerRadius"/> on all four corners.</summary>
    public const double GroupedCornerRadius = 5.0;
    public const double TailWidth = 7.0;
    public const double TailHeight = 11.0;
    public const double SenderGroupSeconds = 900.0; // 15 minutes (matches TimestampGapSeconds)
    public const double TimestampGapSeconds = 900.0; // 15 minutes
    public const double TypingDotDiameter = 6.5;
    public const double TypingDotSpacing = 4.0;
    public const double TypingDotWaveOffset = -3.5;
    public const double TypingDotStaggerSeconds = 0.16;
    public const double TypingDotCycleDurationSeconds = 0.96;
    public const double TypingReducedMotionOpacity = 0.45;
    public const double ScrollToBottomButtonSize = 36.0;
}

/// <summary>
/// Geometry tokens replicating Apple's <c>IMessagePhotoStackMetrics</c>
/// (<c>docs/ui-reference/imessage-chat/README.md</c>).
/// </summary>
public static class PhotoStackMetrics
{
    public const int MaxVisibleLayers = 4;
    public const double SwipeCommitThreshold = 48.0;
    public const double StackCornerRadius = 18.0;
    public const double StackCardMaxWidth = 248.0;
    public const double StackCardMaxHeight = 212.0;
    public const double StackFanMarginH = 18.0;
    public const double StackFanMarginV = 10.0;
    public const double GridSpacing = 6.0;
    public const double GridCornerRadius = 12.0;
    public const double GridTileWidth = 136.0;
    public const double GridTileHeight = 120.0;
    public const double SingleImageCornerRadius = 16.0;
    public const double SingleImageMaxWidth = 280.0;
    public const double SingleImageMaxHeight = 240.0;
    public const double SingleImageMinTapDimension = 44.0;
    public const double SingleImageInnerStrokeWidth = 0.75;
    public const double QuickLookMinWidth = 360.0;
    public const double QuickLookMinHeight = 280.0;
    public const double QuickLookMaxViewportFraction = 0.78;
    public const double QuickLookDefaultFallbackWidth = 640.0;
    public const double QuickLookDefaultFallbackHeight = 480.0;
    public const double MaxCardDragTiltDegrees = 7.0;
    public const double WheelStepAccumulationThreshold = 100.0;
    public const int WheelDebounceMs = 90;

    public static readonly double[] FanAnglesDegrees = [0.0, -4.5, 4.8, -3.2];
    public static readonly double[] LayerOffsetsX = [0.0, -10.0, 11.0, -6.0];
    public static readonly double[] LayerOffsetsY = [0.0, 3.0, 4.0, 6.0];
    public static readonly double[] LayerScales = [1.0, 0.96, 0.92, 0.88];
}

/// <summary>Pure helpers for iMessage bubble grouping, corner radii, tail rules, and time separators.</summary>
public static class BubbleGroupingHelper
{
    /// <summary>
    /// Returns whether a centered time separator should appear above <paramref name="current"/>.
    /// Separators render on the first message, local calendar day changes, and gaps &gt;= 15 min.
    /// </summary>
    public static bool ShouldShowTimeSeparator(
        ChatMessage? previous,
        ChatMessage current,
        double gapSeconds = IMessageBubbleMetrics.TimestampGapSeconds)
    {
        ArgumentNullException.ThrowIfNull(current);
        if (current.IsSystem)
        {
            return false;
        }

        if (previous is null)
        {
            return true;
        }

        DateTimeOffset prevLocal = previous.SentAt.ToLocalTime();
        DateTimeOffset currLocal = current.SentAt.ToLocalTime();
        if (prevLocal.Date != currLocal.Date)
        {
            return true;
        }

        double deltaSeconds = Math.Abs((current.SentAt - previous.SentAt).TotalSeconds);
        return deltaSeconds >= gapSeconds;
    }

    /// <summary>
    /// Returns whether two adjacent messages belong to the same consecutive sender group.
    /// Groups break on system messages, sender changes, direct-message/channel boundary changes,
    /// day changes, or gaps &gt;= 15 minutes.
    /// </summary>
    public static bool ShouldJoinGroup(
        ChatMessage? previous,
        ChatMessage current,
        double gapSeconds = IMessageBubbleMetrics.SenderGroupSeconds)
    {
        ArgumentNullException.ThrowIfNull(current);
        if (previous is null || previous.IsSystem || current.IsSystem)
        {
            return false;
        }

        if (!string.Equals(previous.SenderIdentity, current.SenderIdentity, StringComparison.Ordinal))
        {
            return false;
        }

        if (previous.IsDirectMessage != current.IsDirectMessage)
        {
            return false;
        }

        if (!string.Equals(previous.ChannelId, current.ChannelId, StringComparison.Ordinal))
        {
            return false;
        }

        return previous.SentAt.ToLocalTime().Date == current.SentAt.ToLocalTime().Date
            && Math.Abs((current.SentAt - previous.SentAt).TotalSeconds) < gapSeconds;
    }

    /// <summary>
    /// Computes the <see cref="BubbleGroupPosition"/> for every message in a timeline.
    /// </summary>
    public static IReadOnlyList<BubbleGroupPosition> ComputeGroupPositions(
        IReadOnlyList<ChatMessage> messages,
        double gapSeconds = IMessageBubbleMetrics.SenderGroupSeconds)
    {
        ArgumentNullException.ThrowIfNull(messages);
        if (messages.Count == 0)
        {
            return Array.Empty<BubbleGroupPosition>();
        }

        var result = new BubbleGroupPosition[messages.Count];
        for (int i = 0; i < messages.Count; i++)
        {
            ChatMessage current = messages[i];
            if (current.IsSystem)
            {
                result[i] = BubbleGroupPosition.Single;
                continue;
            }

            ChatMessage? prev = i > 0 ? messages[i - 1] : null;
            ChatMessage? next = i + 1 < messages.Count ? messages[i + 1] : null;

            bool joinsPrev = ShouldJoinGroup(prev, current, gapSeconds);
            bool joinsNext = next is not null && ShouldJoinGroup(current, next, gapSeconds);

            result[i] = (joinsPrev, joinsNext) switch
            {
                (false, false) => BubbleGroupPosition.Single,
                (false, true) => BubbleGroupPosition.First,
                (true, true) => BubbleGroupPosition.Middle,
                (true, false) => BubbleGroupPosition.Last,
            };
        }

        return result;
    }

    /// <summary>
    /// Resolves uniform iMessage v2 corner radii on all four corners for every group position,
    /// matching <c>docs/ui-reference/imessage-chat-v2/README.md</c> (<c>[18, 18, 18, 18]</c>).
    /// </summary>
    public static BubbleCornerRadii ResolveCornerRadii(
        BubbleGroupPosition position,
        bool isOutgoing,
        bool isRightToLeft = false)
    {
        _ = position;
        _ = isOutgoing;
        _ = isRightToLeft;
        double outer = IMessageBubbleMetrics.OuterCornerRadius;
        return new BubbleCornerRadii(outer, outer, outer, outer);
    }

    /// <summary>
    /// Returns whether a bubble renders a curved Bézier tail.
    /// Tail is shown only on <see cref="BubbleGroupPosition.Single"/> or <see cref="BubbleGroupPosition.Last"/>
    /// Attachments render above the text, so the text bubble always owns the tail when it exists.
    /// </summary>
    public static bool ShouldShowTail(BubbleGroupPosition position) =>
        position is BubbleGroupPosition.Single or BubbleGroupPosition.Last;

    /// <summary>
    /// Returns whether a lone image carries the tail: only when the message has no text below it.
    /// </summary>
    public static bool ShouldShowSingleImageTail(BubbleGroupPosition position, string? body, int attachmentCount) =>
        attachmentCount == 1 && string.IsNullOrEmpty(body) && ShouldShowTail(position);

    /// <summary>
    /// Formats a centered timeline time separator matching Apple:
    /// <c>Today HH:mm</c>, <c>Yesterday HH:mm</c>, <c>dddd HH:mm</c>, or <c>MMM d, HH:mm</c>.
    /// </summary>
    public static string FormatTimeSeparator(DateTimeOffset sentAt, DateTimeOffset now)
    {
        DateTimeOffset localSent = sentAt.ToLocalTime();
        DateTimeOffset localNow = now.ToLocalTime();
        string timePart = localSent.ToString("HH:mm", CultureInfo.InvariantCulture);

        int dayDiff = (localNow.Date - localSent.Date).Days;
        if (dayDiff == 0)
        {
            return $"Today {timePart}";
        }

        if (dayDiff == 1)
        {
            return $"Yesterday {timePart}";
        }

        if (dayDiff is > 1 and < 7)
        {
            return $"{localSent.ToString("dddd", CultureInfo.InvariantCulture)} {timePart}";
        }

        return $"{localSent.ToString("MMM d", CultureInfo.InvariantCulture)}, {timePart}";
    }

    /// <summary>
    /// Returns whether the lightweight <c>Delivered</c> caption should appear under <paramref name="index"/>.
    /// Shows only under the latest outgoing non-system message.
    /// </summary>
    public static bool ShouldShowDeliveredCaption(
        IReadOnlyList<ChatMessage> messages,
        int index,
        string? localIdentity)
    {
        ArgumentNullException.ThrowIfNull(messages);
        if (index < 0 || index >= messages.Count || string.IsNullOrWhiteSpace(localIdentity))
        {
            return false;
        }

        ChatMessage current = messages[index];
        if (current.IsSystem || !string.Equals(current.SenderIdentity, localIdentity, StringComparison.Ordinal))
        {
            return false;
        }

        for (int i = messages.Count - 1; i >= 0; i--)
        {
            ChatMessage candidate = messages[i];
            if (!candidate.IsSystem && string.Equals(candidate.SenderIdentity, localIdentity, StringComparison.Ordinal))
            {
                return i == index;
            }
        }

        return false;
    }
}

/// <summary>Pure motion tokens respecting OS reduced-motion (<c>UISettings.AnimationsEnabled</c>).</summary>
public static class BubbleEntranceMotion
{
    public static (double OffsetX, double OffsetY) GetInitialOffset(bool isOutgoing, bool animationsEnabled)
    {
        if (!animationsEnabled)
        {
            return (0.0, 0.0);
        }

        return isOutgoing ? (14.0, 18.0) : (-10.0, 8.0);
    }

    public static double GetInitialScale(bool isOutgoing, bool animationsEnabled)
    {
        if (!animationsEnabled)
        {
            return 1.0;
        }

        return isOutgoing ? 0.92 : 0.94;
    }

    public static int GetDurationMs(bool isOutgoing, bool animationsEnabled)
    {
        if (!animationsEnabled)
        {
            return 150;
        }

        return isOutgoing ? 340 : 380;
    }
}

/// <summary>Pure math helpers for fanned Photo Stack layering, safe clamping, and swipe cycling.</summary>
public static class PhotoStackMath
{
    /// <summary>Safely clamps an active card index even when the backing list shrinks or becomes empty.</summary>
    public static int ClampIndex(int index, int count) =>
        count <= 0 ? 0 : Math.Clamp(index, 0, count - 1);

    /// <summary>Steps the active card index with safe modulo wrap-around.</summary>
    public static int StepIndex(int currentIndex, int delta, int count)
    {
        if (count <= 0)
        {
            return 0;
        }

        int clamped = ClampIndex(currentIndex, count);
        int next = (clamped + delta) % count;
        return next < 0 ? next + count : next;
    }

    /// <summary>Returns the rotation angle in degrees for a layer depth (0 = front card).</summary>
    public static double GetLayerAngleDegrees(int layerDepth, bool animationsEnabled)
    {
        if (!animationsEnabled || layerDepth <= 0)
        {
            return 0.0;
        }

        int clamped = Math.Clamp(layerDepth, 0, PhotoStackMetrics.FanAnglesDegrees.Length - 1);
        return PhotoStackMetrics.FanAnglesDegrees[clamped];
    }

    /// <summary>Returns the (X, Y) displacement in pixels for a layer depth (0 = front card).</summary>
    public static (double X, double Y) GetLayerOffset(int layerDepth, bool animationsEnabled)
    {
        if (layerDepth <= 0)
        {
            return (0.0, 0.0);
        }

        int clamped = Math.Clamp(layerDepth, 0, PhotoStackMetrics.LayerOffsetsX.Length - 1);
        if (!animationsEnabled)
        {
            return (clamped * 4.0, clamped * 3.0);
        }

        return (PhotoStackMetrics.LayerOffsetsX[clamped], PhotoStackMetrics.LayerOffsetsY[clamped]);
    }

    /// <summary>Returns the strictly decreasing scale factor for a layer depth (0 = front card).</summary>
    public static double GetLayerScale(int layerDepth)
    {
        int clamped = Math.Clamp(layerDepth, 0, PhotoStackMetrics.LayerScales.Length - 1);
        return PhotoStackMetrics.LayerScales[clamped];
    }

    /// <summary>Formats the dark-frosted <c>1 / N</c> counter badge string.</summary>
    public static string FormatCounterBadge(int currentIndex, int count)
    {
        if (count <= 0)
        {
            return string.Empty;
        }

        int displayIndex = ClampIndex(currentIndex, count) + 1;
        return string.Create(CultureInfo.InvariantCulture, $"{displayIndex} / {count}");
    }

    /// <summary>
    /// Returns visible layers ordered back-to-front so the front card (<c>LayerDepth == 0</c>)
    /// is always last in Z-order and rendered on top.
    /// </summary>
    public static IReadOnlyList<(int AttachmentIndex, int LayerDepth)> ComputeVisibleLayerOrder(
        int currentIndex,
        int count,
        int maxLayers = PhotoStackMetrics.MaxVisibleLayers)
    {
        if (count <= 0 || maxLayers <= 0)
        {
            return Array.Empty<(int, int)>();
        }

        int front = ClampIndex(currentIndex, count);
        int visible = Math.Min(count, maxLayers);
        var order = new (int, int)[visible];
        for (int i = 0; i < visible; i++)
        {
            int depth = visible - 1 - i;
            int attachmentIndex = (front + depth) % count;
            order[i] = (attachmentIndex, depth);
        }

        return order;
    }

    /// <summary>Returns whether a horizontal drag distance exceeds the commit threshold.</summary>
    public static bool ShouldCommitSwipe(double dragDeltaX) =>
        double.IsFinite(dragDeltaX) && Math.Abs(dragDeltaX) >= PhotoStackMetrics.SwipeCommitThreshold;

    /// <summary>Converts a horizontal swipe delta to a card step (<c>+1</c> next on left swipe, <c>-1</c> prev on right swipe).</summary>
    public static int GetSwipeDirectionDelta(double dragDeltaX)
    {
        if (!ShouldCommitSwipe(dragDeltaX))
        {
            return 0;
        }

        return dragDeltaX < 0 ? 1 : -1;
    }

    /// <summary>Computes subtle proportional card tilt in degrees during live top-card drag.</summary>
    public static double ComputeCardDragTiltDegrees(
        double dragDeltaX,
        double cardWidth = PhotoStackMetrics.StackCardMaxWidth)
    {
        if (!double.IsFinite(dragDeltaX) || !double.IsFinite(cardWidth) || cardWidth <= 0.0)
        {
            return 0.0;
        }

        double normalized = Math.Clamp(dragDeltaX / cardWidth, -1.0, 1.0);
        return normalized * PhotoStackMetrics.MaxCardDragTiltDegrees;
    }

    /// <summary>
    /// Accumulates mouse wheel / trackpad delta into discrete card steps while resetting on
    /// direction reversal so vertical and horizontal wheels never overskip multiple cards.
    /// </summary>
    public static WheelStepResult ConsumeWheelStep(
        double accumulatedDelta,
        double wheelDelta,
        double threshold = PhotoStackMetrics.WheelStepAccumulationThreshold)
    {
        double safeThreshold = double.IsFinite(threshold) && threshold > 0.0
            ? threshold
            : PhotoStackMetrics.WheelStepAccumulationThreshold;
        if (!double.IsFinite(wheelDelta) || wheelDelta == 0.0)
        {
            double clampedExisting = double.IsFinite(accumulatedDelta) ? accumulatedDelta : 0.0;
            return new WheelStepResult(0, clampedExisting);
        }

        double baseAccum = double.IsFinite(accumulatedDelta) ? accumulatedDelta : 0.0;
        if (baseAccum != 0.0 && Math.Sign(baseAccum) != Math.Sign(wheelDelta))
        {
            baseAccum = 0.0;
        }

        double next = baseAccum + wheelDelta;
        if (Math.Abs(next) >= safeThreshold)
        {
            return new WheelStepResult(next < 0.0 ? 1 : -1, 0.0);
        }

        return new WheelStepResult(0, next);
    }

    /// <summary>Returns whether enough time has elapsed since the previous wheel-triggered card flip.</summary>
    public static bool ShouldCycleOnWheel(
        long lastStepTimestampMs,
        long nowTimestampMs,
        int debounceMs = PhotoStackMetrics.WheelDebounceMs)
    {
        if (lastStepTimestampMs <= 0)
        {
            return true;
        }

        int safeDebounce = Math.Max(0, debounceMs);
        return (nowTimestampMs - lastStepTimestampMs) >= safeDebounce;
    }

    /// <summary>
    /// Computes proportional 100%-scale Quick Look preview dimensions matching Apple's
    /// <c>MacQuickLookPanelController.preferredPanelContentSize</c>: clamped between
    /// <c>360×280</c> and <c>78%</c> of the active viewport, never upscaling past 100%.
    /// </summary>
    public static (double Width, double Height) ComputeQuickLookSize(
        double pixelWidth,
        double pixelHeight,
        double backingScale,
        double viewportWidth,
        double viewportHeight)
    {
        double scale = double.IsFinite(backingScale) && backingScale >= 1.0 ? backingScale : 1.0;
        (double maxW, double maxH) = ComputeQuickLookMaxSize(viewportWidth, viewportHeight);

        if (!double.IsFinite(pixelWidth) || pixelWidth <= 0.0
            || !double.IsFinite(pixelHeight) || pixelHeight <= 0.0)
        {
            return (
                Math.Min(PhotoStackMetrics.QuickLookDefaultFallbackWidth, maxW),
                Math.Min(PhotoStackMetrics.QuickLookDefaultFallbackHeight, maxH));
        }

        double logicalW = pixelWidth / scale;
        double logicalH = pixelHeight / scale;
        double fitScale = Math.Min(1.0, Math.Min(maxW / logicalW, maxH / logicalH));
        double targetW = Math.Ceiling(logicalW * fitScale);
        double targetH = Math.Ceiling(logicalH * fitScale);

        return (
            Math.Clamp(targetW, PhotoStackMetrics.QuickLookMinWidth, maxW),
            Math.Clamp(targetH, PhotoStackMetrics.QuickLookMinHeight, maxH));
    }

    /// <summary>
    /// Panel size that shows the image at 100% with room for the lightbox bars around it,
    /// still clamped to <c>360×280</c>..<c>78%</c> of the viewport.
    /// </summary>
    public static (double Width, double Height) ComputeQuickLookPanelSize(
        double pixelWidth,
        double pixelHeight,
        double backingScale,
        double viewportWidth,
        double viewportHeight,
        double chromeWidth,
        double chromeHeight)
    {
        (double maxW, double maxH) = ComputeQuickLookMaxSize(viewportWidth, viewportHeight);
        if (!double.IsFinite(pixelWidth) || pixelWidth <= 0.0
            || !double.IsFinite(pixelHeight) || pixelHeight <= 0.0)
        {
            return ComputeQuickLookSize(pixelWidth, pixelHeight, backingScale, viewportWidth, viewportHeight);
        }

        double scale = double.IsFinite(backingScale) && backingScale >= 1.0 ? backingScale : 1.0;
        double logicalW = pixelWidth / scale;
        double logicalH = pixelHeight / scale;
        double fitScale = Math.Min(
            1.0,
            Math.Min((maxW - chromeWidth) / logicalW, (maxH - chromeHeight) / logicalH));
        return (
            Math.Clamp(Math.Ceiling(logicalW * fitScale) + chromeWidth, PhotoStackMetrics.QuickLookMinWidth, maxW),
            Math.Clamp(Math.Ceiling(logicalH * fitScale) + chromeHeight, PhotoStackMetrics.QuickLookMinHeight, maxH));
    }

    private static (double Width, double Height) ComputeQuickLookMaxSize(double viewportWidth, double viewportHeight)
    {
        double safeViewportW = double.IsFinite(viewportWidth) && viewportWidth > 0.0 ? viewportWidth : 1440.0;
        double safeViewportH = double.IsFinite(viewportHeight) && viewportHeight > 0.0 ? viewportHeight : 900.0;
        return (
            Math.Max(
                PhotoStackMetrics.QuickLookMinWidth,
                Math.Floor(safeViewportW * PhotoStackMetrics.QuickLookMaxViewportFraction)),
            Math.Max(
                PhotoStackMetrics.QuickLookMinHeight,
                Math.Floor(safeViewportH * PhotoStackMetrics.QuickLookMaxViewportFraction)));
    }

    /// <summary>
    /// Computes exact origin-to-target zoom scale and translation deltas from a thumbnail's
    /// bounds in window space to the fitted Quick Look target rectangle.
    /// </summary>
    public static (double Scale, double OffsetX, double OffsetY) ComputeOriginZoomTransform(
        double originX,
        double originY,
        double originWidth,
        double originHeight,
        double targetX,
        double targetY,
        double targetWidth,
        double targetHeight)
    {
        if (!double.IsFinite(originX) || !double.IsFinite(originY)
            || !double.IsFinite(originWidth) || !double.IsFinite(originHeight)
            || !double.IsFinite(targetX) || !double.IsFinite(targetY)
            || !double.IsFinite(targetWidth) || !double.IsFinite(targetHeight)
            || originWidth <= 0.0 || originHeight <= 0.0
            || targetWidth <= 0.0 || targetHeight <= 0.0)
        {
            return (0.92, 0.0, 12.0);
        }

        double originCx = originX + (originWidth * 0.5);
        double originCy = originY + (originHeight * 0.5);
        double targetCx = targetX + (targetWidth * 0.5);
        double targetCy = targetY + (targetHeight * 0.5);
        double scale = Math.Clamp(Math.Min(originWidth / targetWidth, originHeight / targetHeight), 0.08, 1.0);
        return (scale, originCx - targetCx, originCy - targetCy);
    }

    /// <summary>
    /// Computes the aspect-fitted sub-rectangle for an image of pixel dimensions
    /// <paramref name="pixelWidth"/>×<paramref name="pixelHeight"/> inside <paramref name="bounds"/>.
    /// Used when <c>fillsBounds == false</c> (aspect-fit single image thumbnails).
    /// </summary>
    public static QuickLookSourceRect ComputeFittedRectWithinBounds(
        double pixelWidth,
        double pixelHeight,
        QuickLookSourceRect bounds)
    {
        if (!bounds.IsValid)
        {
            return QuickLookSourceRect.Empty;
        }

        if (!double.IsFinite(pixelWidth) || pixelWidth <= 0.0
            || !double.IsFinite(pixelHeight) || pixelHeight <= 0.0)
        {
            return bounds;
        }

        double imageAspect = pixelWidth / pixelHeight;
        double boundsAspect = bounds.Width / bounds.Height;
        if (!double.IsFinite(imageAspect) || !double.IsFinite(boundsAspect) || imageAspect <= 0.0)
        {
            return bounds;
        }

        double drawW;
        double drawH;
        if (imageAspect > boundsAspect)
        {
            drawW = bounds.Width;
            drawH = drawW / imageAspect;
        }
        else
        {
            drawH = bounds.Height;
            drawW = drawH * imageAspect;
        }

        return new QuickLookSourceRect(
            bounds.X + ((bounds.Width - drawW) * 0.5),
            bounds.Y + ((bounds.Height - drawH) * 0.5),
            Math.Max(1.0, drawW),
            Math.Max(1.0, drawH));
    }

    /// <summary>
    /// Computes origin-to-target zoom transform honoring <paramref name="fillsBounds"/>:
    /// aspect-fill stack/grid cards (<c>true</c>) animate from the full card rect, while
    /// aspect-fit single images (<c>false</c>) fit the image's aspect ratio within the rect first.
    /// </summary>
    public static (double Scale, double OffsetX, double OffsetY) ComputeOriginZoomTransform(
        QuickLookSourceRect origin,
        bool fillsBounds,
        double targetX,
        double targetY,
        double targetWidth,
        double targetHeight,
        double pixelWidth = 0.0,
        double pixelHeight = 0.0)
    {
        if (!origin.IsValid)
        {
            return (0.92, 0.0, 12.0);
        }

        QuickLookSourceRect effectiveOrigin = fillsBounds
            ? origin
            : ComputeFittedRectWithinBounds(pixelWidth, pixelHeight, origin);

        return ComputeOriginZoomTransform(
            effectiveOrigin.X,
            effectiveOrigin.Y,
            effectiveOrigin.Width,
            effectiveOrigin.Height,
            targetX,
            targetY,
            targetWidth,
            targetHeight);
    }
}

/// <summary>Window-space rectangle for Quick Look thumbnail zoom transitions.</summary>
public readonly record struct QuickLookSourceRect(double X, double Y, double Width, double Height)
{
    public static QuickLookSourceRect Empty => new(0.0, 0.0, 0.0, 0.0);

    public bool IsValid =>
        double.IsFinite(X)
        && double.IsFinite(Y)
        && double.IsFinite(Width)
        && double.IsFinite(Height)
        && Width > 0.0
        && Height > 0.0;

    /// <summary>
    /// Intersects <paramref name="rect"/> with <paramref name="viewport"/>, returning
    /// <see cref="Empty"/> when invalid or clipped below <paramref name="minVisibleDimension"/>.
    /// </summary>
    public static QuickLookSourceRect ClipToViewport(
        QuickLookSourceRect rect,
        QuickLookSourceRect viewport,
        double minVisibleDimension = 1.0)
    {
        if (!rect.IsValid || !viewport.IsValid)
        {
            return Empty;
        }

        double left = Math.Max(rect.X, viewport.X);
        double top = Math.Max(rect.Y, viewport.Y);
        double right = Math.Min(rect.X + rect.Width, viewport.X + viewport.Width);
        double bottom = Math.Min(rect.Y + rect.Height, viewport.Y + viewport.Height);
        double w = right - left;
        double h = bottom - top;
        double threshold = double.IsFinite(minVisibleDimension) && minVisibleDimension > 0.0
            ? minVisibleDimension
            : 1.0;

        if (!double.IsFinite(w) || !double.IsFinite(h) || w <= threshold || h <= threshold)
        {
            return Empty;
        }

        return new QuickLookSourceRect(left, top, w, h);
    }
}

/// <summary>Resolved Quick Look thumbnail rect paired with its aspect-fill semantics.</summary>
public readonly record struct QuickLookFrameEntry(QuickLookSourceRect Rect, bool FillsBounds);

/// <summary>
/// Owner-scoped live thumbnail frame resolver store mirroring Apple's
/// <c>MumboQuickLookFrameStore</c> (<c>#707</c>):
/// <list type="bullet">
/// <item>Resolvers are keyed by both <c>attachmentId</c> and owning control instance so
/// dismantling one control never wipes newly mounted target-channel probes.</item>
/// <item>Distinguishes aspect-fill stack/grid cards (<c>FillsBounds = true</c>) from
/// aspect-fit single images (<c>FillsBounds = false</c>).</item>
/// <item>When an alive primary resolver returns <see cref="QuickLookSourceRect.Empty"/>
/// (scrolled offscreen/clipped), falls back to live fallback resolvers or returns <c>null</c>
/// rather than a stale cached rect.</item>
/// </list>
/// </summary>
public sealed class QuickLookFrameStore
{
    private readonly record struct ResolverEntry(
        object? Owner,
        bool FillsBounds,
        Func<QuickLookSourceRect?> Resolver);

    private readonly Dictionary<string, QuickLookSourceRect> _cachedFrames = new(StringComparer.Ordinal);
    private readonly Dictionary<string, List<ResolverEntry>> _primaryResolvers = new(StringComparer.Ordinal);
    private readonly Dictionary<string, List<ResolverEntry>> _fallbackResolvers = new(StringComparer.Ordinal);

    public int TrackedAttachmentCount =>
        _primaryResolvers.Keys
            .Union(_fallbackResolvers.Keys, StringComparer.Ordinal)
            .Union(_cachedFrames.Keys, StringComparer.Ordinal)
            .Count();

    public void UpdateCachedFrame(string attachmentId, QuickLookSourceRect rect)
    {
        if (string.IsNullOrEmpty(attachmentId))
        {
            return;
        }

        if (rect.IsValid)
        {
            _cachedFrames[attachmentId] = rect;
        }
        else
        {
            _cachedFrames.Remove(attachmentId);
        }
    }

    public void SetPrimaryResolver(
        string attachmentId,
        object owner,
        bool fillsBounds,
        Func<QuickLookSourceRect?> resolver)
    {
        ArgumentNullException.ThrowIfNull(owner);
        ArgumentNullException.ThrowIfNull(resolver);
        if (string.IsNullOrEmpty(attachmentId))
        {
            return;
        }

        SetResolver(_primaryResolvers, attachmentId, owner, fillsBounds, resolver);
    }

    public void SetFallbackResolver(
        string attachmentId,
        object owner,
        bool fillsBounds,
        Func<QuickLookSourceRect?> resolver)
    {
        ArgumentNullException.ThrowIfNull(owner);
        ArgumentNullException.ThrowIfNull(resolver);
        if (string.IsNullOrEmpty(attachmentId))
        {
            return;
        }

        SetResolver(_fallbackResolvers, attachmentId, owner, fillsBounds, resolver);
    }

    /// <summary>
    /// Removes only resolvers registered by <paramref name="owner"/>, preserving newly mounted
    /// target-channel probes across channel switches.
    /// </summary>
    public void UnregisterOwner(object owner)
    {
        if (owner is null)
        {
            return;
        }

        foreach (string key in _primaryResolvers.Keys.ToList())
        {
            List<ResolverEntry> entries = _primaryResolvers[key];
            int removed = entries.RemoveAll(e => ReferenceEquals(e.Owner, owner));
            if (entries.Count == 0)
            {
                _primaryResolvers.Remove(key);
                if (removed > 0)
                {
                    _cachedFrames.Remove(key);
                }
            }
        }

        foreach (string key in _fallbackResolvers.Keys.ToList())
        {
            List<ResolverEntry> entries = _fallbackResolvers[key];
            entries.RemoveAll(e => ReferenceEquals(e.Owner, owner));
            if (entries.Count == 0)
            {
                _fallbackResolvers.Remove(key);
            }
        }
    }

    /// <summary>
    /// Resolves the live frame entry for <paramref name="attachmentId"/>, preferring the most
    /// recently mounted valid primary resolver, then fallback resolvers, and only falling back
    /// to cached frames when no alive primary resolver is registered.
    /// </summary>
    public QuickLookFrameEntry? ResolveEntry(string attachmentId)
    {
        if (string.IsNullOrEmpty(attachmentId))
        {
            return null;
        }

        bool sawAlivePrimary = false;
        bool primaryFillsBounds = false;

        if (_primaryResolvers.TryGetValue(attachmentId, out List<ResolverEntry>? primaries))
        {
            for (int i = primaries.Count - 1; i >= 0; i--)
            {
                ResolverEntry entry = primaries[i];
                QuickLookSourceRect? live = entry.Resolver();
                if (!live.HasValue)
                {
                    continue;
                }

                if (!sawAlivePrimary)
                {
                    sawAlivePrimary = true;
                    primaryFillsBounds = entry.FillsBounds;
                }

                if (live.Value.IsValid)
                {
                    return new QuickLookFrameEntry(live.Value, entry.FillsBounds);
                }
            }
        }

        if (_fallbackResolvers.TryGetValue(attachmentId, out List<ResolverEntry>? fallbacks))
        {
            for (int i = fallbacks.Count - 1; i >= 0; i--)
            {
                ResolverEntry entry = fallbacks[i];
                QuickLookSourceRect? live = entry.Resolver();
                if (live.HasValue && live.Value.IsValid)
                {
                    return new QuickLookFrameEntry(live.Value, entry.FillsBounds);
                }
            }
        }

        if (sawAlivePrimary)
        {
            return new QuickLookFrameEntry(QuickLookSourceRect.Empty, primaryFillsBounds);
        }

        if (_cachedFrames.TryGetValue(attachmentId, out QuickLookSourceRect cached) && cached.IsValid)
        {
            return new QuickLookFrameEntry(cached, false);
        }

        return null;
    }

    public QuickLookSourceRect ResolveRect(string attachmentId) =>
        ResolveEntry(attachmentId)?.Rect ?? QuickLookSourceRect.Empty;

    private static void SetResolver(
        Dictionary<string, List<ResolverEntry>> map,
        string attachmentId,
        object owner,
        bool fillsBounds,
        Func<QuickLookSourceRect?> resolver)
    {
        if (!map.TryGetValue(attachmentId, out List<ResolverEntry>? entries))
        {
            entries = new List<ResolverEntry>(2);
            map[attachmentId] = entries;
        }

        entries.RemoveAll(e => ReferenceEquals(e.Owner, owner));
        entries.Add(new ResolverEntry(owner, fillsBounds, resolver));
    }
}

/// <summary>
/// Bounded, thread-safe LRU cache preserving measured attachment pixel dimensions across
/// timeline folding, recycling, and rebuilds (mirroring Apple's <c>MumboAttachmentDimensionCache</c>,
/// <c>defaultMaxEntries = 512</c>). Cleared on server disconnect / session change.
/// </summary>
public sealed class AttachmentDimensionCache
{
    public const int DefaultMaxEntries = 512;

    private readonly object _sync = new();
    private readonly int _maxEntries;
    private readonly Dictionary<string, LinkedListNode<(string Id, int Width, int Height)>> _entries;
    private readonly LinkedList<(string Id, int Width, int Height)> _lru = new();

    public AttachmentDimensionCache(int maxEntries = DefaultMaxEntries)
    {
        if (maxEntries <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxEntries), "Maximum entries must be positive.");
        }

        _maxEntries = maxEntries;
        _entries = new Dictionary<string, LinkedListNode<(string Id, int Width, int Height)>>(StringComparer.Ordinal);
    }

    public int MaxEntries => _maxEntries;

    public int Count
    {
        get
        {
            lock (_sync)
            {
                return _entries.Count;
            }
        }
    }

    /// <summary>Records positive measured pixel dimensions for <paramref name="attachmentId"/>.</summary>
    public void Record(string? attachmentId, int width, int height)
    {
        if (string.IsNullOrEmpty(attachmentId) || width <= 0 || height <= 0)
        {
            return;
        }

        lock (_sync)
        {
            if (_entries.TryGetValue(attachmentId, out LinkedListNode<(string Id, int Width, int Height)>? existing))
            {
                existing.Value = (attachmentId, width, height);
                _lru.Remove(existing);
                _lru.AddFirst(existing);
                return;
            }

            LinkedListNode<(string Id, int Width, int Height)> node = _lru.AddFirst((attachmentId, width, height));
            _entries[attachmentId] = node;

            while (_entries.Count > _maxEntries && _lru.Last is { } oldest)
            {
                _lru.RemoveLast();
                _entries.Remove(oldest.Value.Id);
            }
        }
    }

    /// <summary>Looks up cached dimensions, promoting hits to most-recently-used.</summary>
    public bool TryGet(string? attachmentId, out int width, out int height)
    {
        width = 0;
        height = 0;
        if (string.IsNullOrEmpty(attachmentId))
        {
            return false;
        }

        lock (_sync)
        {
            if (!_entries.TryGetValue(attachmentId, out LinkedListNode<(string Id, int Width, int Height)>? node))
            {
                return false;
            }

            _lru.Remove(node);
            _lru.AddFirst(node);
            width = node.Value.Width;
            height = node.Value.Height;
            return true;
        }
    }

    /// <summary>Resolves dimensions giving positive server metadata precedence over cached fallback dims.</summary>
    public (int Width, int Height)? Resolve(string? attachmentId, int metadataWidth, int metadataHeight)
    {
        if (metadataWidth > 0 && metadataHeight > 0)
        {
            return (metadataWidth, metadataHeight);
        }

        return TryGet(attachmentId, out int width, out int height)
            ? (width, height)
            : null;
    }

    /// <summary>Clears all cached dimensions (call on server disconnect / session change).</summary>
    public void Clear()
    {
        lock (_sync)
        {
            _entries.Clear();
            _lru.Clear();
        }
    }
}

/// <summary>
/// Pure volume/gain percentage rounding and 100% magnetic-snap helper shared by
/// per-user audio flyouts and mixer sliders (tick-free slider UX aligned with #707).
/// </summary>
public static class VolumeSliderMath
{
    public const double DefaultMinPercent = 0.0;
    public const double DefaultMaxPercent = 200.0;
    public const double ParticipantMaxPercent = ParticipantAudioPreference.MaxVolume * 100.0;
    public const double DefaultUnityPercent = 100.0;
    public const double DefaultUnitySnapDeltaPercent = 2.5;

    /// <summary>
    /// Clamps <paramref name="rawPercent"/> to [min, max], rounds to the nearest 1%,
    /// and magnetically snaps to 100% within ±<paramref name="unitySnapDeltaPercent"/>.
    /// </summary>
    public static double SnapPercent(
        double rawPercent,
        double minPercent = DefaultMinPercent,
        double maxPercent = DefaultMaxPercent,
        double unityPercent = DefaultUnityPercent,
        double unitySnapDeltaPercent = DefaultUnitySnapDeltaPercent)
    {
        if (!double.IsFinite(rawPercent))
        {
            return unityPercent;
        }

        double clamped = Math.Clamp(rawPercent, minPercent, maxPercent);
        double rounded = Math.Round(clamped, MidpointRounding.AwayFromZero);
        return Math.Abs(rounded - unityPercent) <= unitySnapDeltaPercent
            ? unityPercent
            : rounded;
    }

    public static string FormatPercent(double percent) =>
        string.Create(CultureInfo.InvariantCulture, $"{Math.Round(percent, MidpointRounding.AwayFromZero):0}%");
}

/// <summary>Result of accumulating a wheel delta into a discrete Photo Stack step.</summary>
public readonly record struct WheelStepResult(int StepDelta, double Remainder);

/// <summary>
/// Pure 16×16 bottom-corner pixel sampler replicating Apple's <c>MumboImageCornerColorSampler</c>
/// to drive smooth vertical gradient fills into single-image iMessage bubble tails.
/// </summary>
public static class PhotoStackCornerColorMath
{
    public const int DefaultSampleSize = 16;

    /// <summary>
    /// Samples the bottom-left or bottom-right patch of a BGRA8 image buffer, splitting the patch
    /// horizontally into top/bottom halves for a smooth vertical gradient fill into the tail.
    /// </summary>
    public static bool TrySampleBottomCornerBgra8(
        ReadOnlySpan<byte> bgraPixels,
        int width,
        int height,
        bool isPhysicalRight,
        out (byte R, byte G, byte B) topColor,
        out (byte R, byte G, byte B) bottomColor,
        int sampleSize = DefaultSampleSize)
    {
        topColor = (0x8E, 0x8E, 0x93);
        bottomColor = (0x6E, 0x6E, 0x73);

        if (width <= 0 || height <= 0 || sampleSize <= 0)
        {
            return false;
        }

        long expectedLength = (long)width * height * 4L;
        if (bgraPixels.Length < expectedLength)
        {
            return false;
        }

        int cropW = Math.Min(sampleSize, width);
        int cropH = Math.Min(sampleSize, height);
        int startX = isPhysicalRight ? width - cropW : 0;
        int startY = height - cropH;
        int splitRow = Math.Max(1, cropH / 2);

        long topR = 0, topG = 0, topB = 0, topCount = 0;
        long botR = 0, botG = 0, botB = 0, botCount = 0;

        for (int dy = 0; dy < cropH; dy++)
        {
            int rowOffset = (startY + dy) * width * 4;
            bool isTopHalf = dy < splitRow || cropH == 1;
            for (int dx = 0; dx < cropW; dx++)
            {
                int idx = rowOffset + ((startX + dx) * 4);
                byte b = bgraPixels[idx];
                byte g = bgraPixels[idx + 1];
                byte r = bgraPixels[idx + 2];
                byte a = bgraPixels[idx + 3];
                if (a == 0)
                {
                    continue;
                }

                if (isTopHalf)
                {
                    topR += r;
                    topG += g;
                    topB += b;
                    topCount++;
                }
                else
                {
                    botR += r;
                    botG += g;
                    botB += b;
                    botCount++;
                }
            }
        }

        if (topCount == 0 && botCount == 0)
        {
            return false;
        }

        if (topCount == 0)
        {
            topColor = ((byte)(botR / botCount), (byte)(botG / botCount), (byte)(botB / botCount));
            bottomColor = topColor;
            return true;
        }

        topColor = ((byte)(topR / topCount), (byte)(topG / topCount), (byte)(topB / topCount));
        bottomColor = botCount == 0
            ? topColor
            : ((byte)(botR / botCount), (byte)(botG / botCount), (byte)(botB / botCount));
        return true;
    }
}

/// <summary>
/// Pure clipboard paste routing fixing #509: inspects <c>StorageItems</c> image extensions
/// even when <c>StandardDataFormats.Text</c> is simultaneously present on the clipboard.
/// </summary>
public static class ClipboardPasteRouter
{
    public static IReadOnlySet<string> AllowedImageExtensions { get; } =
        new HashSet<string>(StringComparer.OrdinalIgnoreCase)
        {
            ".png",
            ".jpg",
            ".jpeg",
            ".gif",
            ".webp",
        };

    public static bool IsAllowedImageFileName(string? fileName)
    {
        if (string.IsNullOrWhiteSpace(fileName))
        {
            return false;
        }

        string ext = Path.GetExtension(fileName.Trim());
        return ext.Length > 0 && AllowedImageExtensions.Contains(ext);
    }

    public static IReadOnlyList<string> FilterAllowedImageNames(IEnumerable<string>? fileNames)
    {
        if (fileNames is null)
        {
            return Array.Empty<string>();
        }

        var result = new List<string>();
        foreach (string name in fileNames)
        {
            if (IsAllowedImageFileName(name))
            {
                result.Add(name);
            }
        }

        return result;
    }

    public static ClipboardPasteDecision DecidePaste(
        bool isConnected,
        bool hasBitmap,
        bool hasStorageItems,
        IReadOnlyList<string>? storageFileNames,
        bool hasText,
        int currentAttachmentCount,
        int maxAttachments = AttachmentUploadLimits.MaxAttachmentsPerMessage)
    {
        bool hasAllowedImages = hasStorageItems && FilterAllowedImageNames(storageFileNames).Count > 0;
        bool wantsImage = hasBitmap || hasAllowedImages;

        if (!wantsImage)
        {
            if (hasText)
            {
                return ClipboardPasteDecision.PasteTextNormally;
            }

            return hasStorageItems
                ? ClipboardPasteDecision.RejectNoSupportedImage
                : ClipboardPasteDecision.PasteTextNormally;
        }

        if (!isConnected)
        {
            return ClipboardPasteDecision.RejectDisconnected;
        }

        if (currentAttachmentCount >= maxAttachments)
        {
            return ClipboardPasteDecision.RejectOverLimit;
        }

        return hasBitmap
            ? ClipboardPasteDecision.AttachBitmap
            : ClipboardPasteDecision.AttachImageFiles;
    }
}

/// <summary>Pure keyboard and blank-area focus arbitration guards for Quick Look and chat composer.</summary>
public static class QuickLookKeyboardGuard
{
    public static bool ShouldOpenQuickLookOnSpace(
        bool isTextInputFocused,
        bool isImeComposing,
        bool hasFocusedMedia,
        bool isDialogOpen,
        bool hasModifiers) =>
        hasFocusedMedia
        && !isTextInputFocused
        && !isImeComposing
        && !isDialogOpen
        && !hasModifiers;

    public static bool ShouldHandleQuickLookNavigation(bool isImeComposing, bool hasModifiers) =>
        !isImeComposing && !hasModifiers;

    public static bool ShouldCloseQuickLookOnKey(string? keyName, bool isImeComposing, bool hasModifiers = false)
    {
        if (isImeComposing || hasModifiers || string.IsNullOrEmpty(keyName))
        {
            return false;
        }

        return string.Equals(keyName, "Space", StringComparison.OrdinalIgnoreCase)
            || string.Equals(keyName, "Escape", StringComparison.OrdinalIgnoreCase);
    }

    public static bool ShouldSuppressGlobalPttForQuickLook(bool isGalleryOpen, bool isMediaFocused) =>
        isGalleryOpen || isMediaFocused;

    public static bool ShouldClearFocusOnBlankPointer(
        bool isInsideTextInput,
        bool isInsideInteractiveControl,
        bool hasActiveTextSelection) =>
        !isInsideTextInput && !isInsideInteractiveControl && !hasActiveTextSelection;
}

/// <summary>Pure formatting helpers for sidebar/scroll unread badges matching Apple v2 (<c>99+</c> cap).</summary>
public static class UnreadBadgeFormatter
{
    public const int MaxDisplayCount = 99;

    public static string FormatBadgeText(int count)
    {
        if (count <= 0)
        {
            return string.Empty;
        }

        return count > MaxDisplayCount
            ? "99+"
            : count.ToString(CultureInfo.InvariantCulture);
    }

    public static string FormatAccessibilityLabel(int count)
    {
        if (count <= 0)
        {
            return string.Empty;
        }

        return count == 1
            ? "1 unread message"
            : string.Create(CultureInfo.InvariantCulture, $"{count} unread messages");
    }
}

/// <summary>Pure formatting helpers for outgoing read-receipt delivery captions.</summary>
public static class ReadReceiptCaptionFormatter
{
    public static string FormatChannelCaption(int readerCount) =>
        readerCount > 0
            ? string.Create(CultureInfo.InvariantCulture, $"Read by {readerCount}")
            : "Delivered";

    public static string FormatDirectCaption(bool isReadByPeer) =>
        isReadByPeer ? "Read" : "Delivered";

    public static string FormatCaption(bool isDirect, bool isReadByPeer, int channelReaderCount) =>
        isDirect
            ? FormatDirectCaption(isReadByPeer)
            : FormatChannelCaption(channelReaderCount);
}

/// <summary>
/// Design tokens for who-read watermark avatar stacks, inline reader summaries,
/// DM receipts, and the Reader Inspector flyout (<c>docs/ui-reference/read-receipts-who-read/</c>).
/// Parity with Apple <c>MumboReadReceiptUIStyle</c>.
/// </summary>
public static class ReadReceiptUiTokens
{
    public const double MiniAvatarSize = 16.0;
    public const double MiniAvatarOverlap = -4.0;
    public const double MiniAvatarRingWidth = 1.5;
    public const int MaxVisibleMiniAvatars = 5;
    public const double OverflowCapsuleHeight = 16.0;
    public const double OverflowCapsuleMinWidth = 20.0;
    public const double OverflowCapsuleHorizontalPadding = 4.0;
    public const double OverflowCapsuleFontSize = 9.0;
    public const double InspectorAvatarSize = 28.0;
    public const double PopoverWidth = 280.0;
    public const double PopoverMaxHeight = 340.0;
    public const double InspectorHorizontalPadding = 14.0;
    public const double InspectorVerticalPadding = 12.0;
    public const double InspectorRowSpacing = 8.0;
    public const double InspectorSectionSpacing = 12.0;
}

/// <summary>Sliced mini-avatar stack result bounding visible avatars to <see cref="ReadReceiptUiTokens.MaxVisibleMiniAvatars"/>.</summary>
public readonly record struct ReaderAvatarStackSlice(
    IReadOnlyList<MessageReader> Visible,
    int OverflowCount);

/// <summary>Pure stack-slice helper matching Apple <c>MumboReaderAvatarStackMetrics</c>.</summary>
public static class ReaderAvatarStackMetrics
{
    public static ReaderAvatarStackSlice Slice(
        IReadOnlyList<MessageReader>? readers,
        int maxVisible = ReadReceiptUiTokens.MaxVisibleMiniAvatars)
    {
        if (readers is null || readers.Count == 0)
        {
            return new ReaderAvatarStackSlice([], 0);
        }

        int cap = Math.Max(1, maxVisible);
        if (readers.Count <= cap)
        {
            return new ReaderAvatarStackSlice(readers, 0);
        }

        var visible = new MessageReader[cap];
        for (int i = 0; i < cap; i++)
        {
            visible[i] = readers[i];
        }

        return new ReaderAvatarStackSlice(visible, readers.Count - cap);
    }
}

/// <summary>
/// Deterministic 6-color WCAG AA (<c>&gt;= 4.5:1</c> with white text in Light and Dark)
/// initial-letter fallback palette matching Apple <c>MumboAvatarView.initialFallbackColor</c>.
/// Rendered strictly at 100% opacity.
/// </summary>
public static class AvatarFallbackStyle
{
    public static IReadOnlyList<(byte R, byte G, byte B)> Palette { get; } =
    [
        (0x1E, 0x62, 0xD0), // #1E62D0
        (0x2E, 0x7D, 0x32), // #2E7D32
        (0x6A, 0x1B, 0x9A), // #6A1B9A
        (0xB7, 0x47, 0x2A), // #B7472A
        (0x00, 0x69, 0x5C), // #00695C
        (0x45, 0x5A, 0x64), // #455A64
    ];

    public static (byte R, byte G, byte B) GetColorForSeed(string? seed)
    {
        string value = seed ?? string.Empty;
        byte[] utf8 = System.Text.Encoding.UTF8.GetBytes(value);
        ulong hash = 1469598103934665603UL;
        foreach (byte b in utf8)
        {
            hash ^= b;
            hash *= 1099511628211UL;
        }

        return Palette[(int)(hash % (ulong)Palette.Count)];
    }

    public static string GetInitialCharacter(string? displayName, string? fallbackIdentity = null)
    {
        string? name = ReadReceiptPolicy.NonEmptyTrimmed(displayName);
        if (name is not null)
        {
            return char.ToUpperInvariant(name[0]).ToString();
        }

        string? fallback = ReadReceiptPolicy.NonEmptyTrimmed(fallbackIdentity);
        if (fallback is not null)
        {
            return char.ToUpperInvariant(fallback[0]).ToString();
        }

        return "?";
    }
}

/// <summary>Pure layout helpers for the iMessage v2 composer bar (<c>docs/ui-reference/imessage-chat-v2/</c>).</summary>
public static class ComposerLayoutHelper
{
    public const double FieldMinHeight = 36.0;
    public const double PlusButtonSize = 36.0;
    public const double EmbeddedSendButtonSize = 28.0;
    public const double SendButtonInset = 4.0;
    public const double FieldCornerRadius = 18.0;
    public const double TrailingInsetWhenHidden = 14.0;
    public const double TrailingInsetWhenVisible = 4.0;

    /// <summary>
    /// Returns <see langword="true"/> only when trimmed text is non-empty or at least one attachment is pending.
    /// </summary>
    public static bool ShouldShowInlineSendButton(string? text, int pendingAttachmentCount) =>
        !string.IsNullOrWhiteSpace(text) || pendingAttachmentCount > 0;

    /// <summary>Returns the right inner padding of the composer capsule matching Apple v2 tokens.</summary>
    public static double GetFieldTrailingPadding(bool showSendButton) =>
        showSendButton ? TrailingInsetWhenVisible : TrailingInsetWhenHidden;

    /// <summary>Composer placeholder matching Apple's <c>composerPlaceholder</c> (no newline hint).</summary>
    public static string FormatPlaceholder(bool isJoined, string? channelName)
    {
        if (!isJoined)
        {
            return "Join channel to send messages…";
        }

        return string.IsNullOrEmpty(channelName) ? "Message" : $"Message #{channelName}";
    }
}

/// <summary>Resolved jump-to-bottom visibility and bottom-lock state with hysteresis.</summary>
public readonly record struct TimelineScrollBottomState(
    bool ShowsJumpToBottom,
    bool IsLockedToBottom)
{
    public static TimelineScrollBottomState AtBottom { get; } = new(
        ShowsJumpToBottom: false,
        IsLockedToBottom: true);
}

/// <summary>
/// Pure timeline scroll and auto-fold policy matching Apple's <c>MumboChatStyle</c>,
/// <c>MumboScrollBottomPolicy</c>, and <c>recomputeScrollVisibility()</c>.
/// </summary>
public static class TimelineScrollPolicy
{
    public const double BottomLockThreshold = 24.0;
    public const double JumpButtonRevealThreshold = 120.0;
    public const double LatestMessageHeight = 32.0;
    public const double RevealDistanceThreshold = LatestMessageHeight + JumpButtonRevealThreshold;
    public const double HideDistanceThreshold = BottomLockThreshold;
    public const double ContentFitsTolerance = 1.0;
    public const double JumpButtonBottomSpacing = 12.0;
    public const double DefaultDistanceQuantum = 1.0;
    public const int ProgrammaticJumpSettleTimeoutMs = 550;
    public const int FoldWindow = 50;
    public const double FoldIdleDelaySeconds = 15.0;

    /// <summary>Quantizes a raw distance from bottom to whole DIPs to eliminate subpixel jitter across DPI scales.</summary>
    public static double QuantizeDistance(double rawDistance, double quantum = DefaultDistanceQuantum)
    {
        if (!double.IsFinite(rawDistance) || rawDistance <= 0.0)
        {
            return 0.0;
        }

        if (!double.IsFinite(quantum) || quantum <= 0.0)
        {
            return rawDistance;
        }

        double quantized = Math.Round(rawDistance / quantum, MidpointRounding.AwayFromZero) * quantum;
        return quantized == 0.0 ? 0.0 : quantized;
    }

    /// <summary>
    /// Computes quantized distance from bottom for a WinUI <c>ScrollViewer</c>, returning <c>0</c>
    /// whenever the timeline is empty, unmeasured, or short enough to fit inside the viewport.
    /// </summary>
    public static double ComputeDistanceFromBottom(
        double scrollableHeight,
        double verticalOffset,
        double extentHeight = double.NaN,
        double viewportHeight = double.NaN)
    {
        if (!double.IsFinite(scrollableHeight) || scrollableHeight <= ContentFitsTolerance)
        {
            return 0.0;
        }

        if (double.IsFinite(extentHeight)
            && double.IsFinite(viewportHeight)
            && viewportHeight > 0.0
            && extentHeight <= viewportHeight + ContentFitsTolerance)
        {
            return 0.0;
        }

        double safeOffset = double.IsFinite(verticalOffset) ? Math.Max(0.0, verticalOffset) : 0.0;
        return QuantizeDistance(scrollableHeight - safeOffset);
    }

    /// <summary>
    /// Evaluates jump-to-bottom visibility and bottom-lock state with Apple-aligned hysteresis:
    /// <list type="bullet">
    /// <item>Empty timelines, short timelines fitting in viewport, or active programmatic bottom jumps always resolve to <see cref="TimelineScrollBottomState.AtBottom"/>.</item>
    /// <item><c>distanceFromBottom &lt;= hideThreshold</c> auto-hides immediately and locks to bottom.</item>
    /// <item><c>distanceFromBottom &gt;= revealThreshold</c> reveals the jump button.</item>
    /// <item>Distances strictly inside <c>(hideThreshold, revealThreshold)</c> preserve <paramref name="currentlyShowingButton"/> to prevent flicker during momentum settle.</item>
    /// </list>
    /// </summary>
    public static TimelineScrollBottomState EvaluateScrollBottom(
        double distanceFromBottom,
        int messageCount,
        bool currentlyShowingButton,
        bool contentFitsInViewport = false,
        bool isProgrammaticJumpToBottom = false,
        double revealThreshold = RevealDistanceThreshold,
        double hideThreshold = HideDistanceThreshold,
        double bottomLockThreshold = BottomLockThreshold)
    {
        if (messageCount <= 0 || contentFitsInViewport || isProgrammaticJumpToBottom)
        {
            return TimelineScrollBottomState.AtBottom;
        }

        double safeDistance = double.IsFinite(distanceFromBottom) ? Math.Max(0.0, distanceFromBottom) : 0.0;
        bool isLocked = safeDistance <= bottomLockThreshold;
        bool showsButton;
        if (safeDistance <= hideThreshold)
        {
            showsButton = false;
        }
        else if (safeDistance >= revealThreshold)
        {
            showsButton = true;
        }
        else
        {
            showsButton = currentlyShowingButton;
        }

        return new TimelineScrollBottomState(showsButton, isLocked);
    }

    /// <summary>Returns whether the timeline is close enough to the bottom to follow new messages.</summary>
    public static bool IsLockedToBottom(double distanceFromBottom) =>
        !double.IsFinite(distanceFromBottom) || distanceFromBottom <= BottomLockThreshold;

    /// <summary>Returns whether the latest message is far enough out of view to offer the jump button.</summary>
    public static bool ShouldShowJumpButton(double distanceFromBottom, int messageCount) =>
        messageCount > 0 && double.IsFinite(distanceFromBottom) && distanceFromBottom >= RevealDistanceThreshold;

    /// <summary>Number of older messages to hide so only the newest <see cref="FoldWindow"/> stay rendered.</summary>
    public static int ComputeFoldedCount(int messageCount) => Math.Max(0, messageCount - FoldWindow);

    /// <summary>Folded count after revealing one more window of older messages.</summary>
    public static int RevealOlder(int foldedCount) => Math.Max(0, foldedCount - FoldWindow);

    /// <summary>
    /// Folded count after the history is replaced: keeps the first rendered message in place when it
    /// is still present, never rendering less than one window; otherwise starts from a fresh window.
    /// </summary>
    public static int PreserveFoldedCount(IReadOnlyList<ChatMessage> next, string? firstRenderedId)
    {
        ArgumentNullException.ThrowIfNull(next);
        int freshFold = ComputeFoldedCount(next.Count);
        if (!string.IsNullOrEmpty(firstRenderedId))
        {
            for (int i = 0; i < freshFold; i++)
            {
                if (string.Equals(next[i].Id, firstRenderedId, StringComparison.Ordinal))
                {
                    return i;
                }
            }
        }

        return freshFold;
    }
}

/// <summary>Locked gesture axis for Photo Stack drag arbitration.</summary>
public enum PhotoStackDragAxis
{
    Undecided = 0,
    Horizontal = 1,
    Vertical = 2,
}

/// <summary>
/// Pure gesture arbitration helpers preventing Photo Stack drags from triggering
/// timeline left-swipe timestamp peeks (<c>docs/ui-reference/imessage-chat-v2/README.md</c> Section 3).
/// </summary>
public static class PhotoStackGestureArbiter
{
    public const double MinLockDistance = 6.0;
    public const double HorizontalDominanceRatio = 0.9;
    public const double TimelineSwipeCommitMaxOffset = 56.0;

    /// <summary>
    /// Locks drag direction once <c>max(|dx|, |dy|) &gt;= minDistance</c>.
    /// Matches Apple: <c>|dx| &gt;= |dy| * 0.9</c> locks horizontal.
    /// </summary>
    public static PhotoStackDragAxis LockAxis(
        double dx,
        double dy,
        double minDistance = MinLockDistance)
    {
        if (!double.IsFinite(dx) || !double.IsFinite(dy))
        {
            return PhotoStackDragAxis.Undecided;
        }

        double absX = Math.Abs(dx);
        double absY = Math.Abs(dy);
        if (Math.Max(absX, absY) < minDistance)
        {
            return PhotoStackDragAxis.Undecided;
        }

        return absX >= absY * HorizontalDominanceRatio
            ? PhotoStackDragAxis.Horizontal
            : PhotoStackDragAxis.Vertical;
    }

    /// <summary>
    /// Returns <see langword="true"/> when timeline left-swipe timestamp reveal must be suppressed.
    /// Requires all conditions to be false to allow timeline swipe.
    /// </summary>
    public static bool ShouldSuppressTimelineSwipe(
        bool isPointerInsidePhotoStack,
        bool isDraggingPhotoStack,
        bool isStartLocationInsidePhotoStack,
        bool isTextSelectionActive = false) =>
        isPointerInsidePhotoStack
        || isDraggingPhotoStack
        || isStartLocationInsidePhotoStack
        || isTextSelectionActive;

    /// <summary>
    /// Latches timeline swipe eligibility once at gesture start so drags beginning inside a
    /// Photo Stack or active text selection never start peeking timestamps mid-gesture.
    /// </summary>
    public static bool LatchStartPointSwipeAllowed(
        bool? existingLatch,
        bool isPointerInsidePhotoStack,
        bool isDraggingPhotoStack,
        bool isStartLocationInsidePhotoStack,
        bool isTextSelectionActive) =>
        existingLatch ?? !ShouldSuppressTimelineSwipe(
            isPointerInsidePhotoStack,
            isDraggingPhotoStack,
            isStartLocationInsidePhotoStack,
            isTextSelectionActive);

    /// <summary>Clamps a left-swipe timestamp peek translation to <c>[-maxOffset, 0]</c>.</summary>
    public static double ClampTimestampPeekOffset(
        double deltaX,
        double maxOffset = TimelineSwipeCommitMaxOffset)
    {
        if (!double.IsFinite(deltaX) || maxOffset <= 0.0)
        {
            return 0.0;
        }

        return Math.Clamp(deltaX, -maxOffset, 0.0);
    }
}

/// <summary>
/// Pure policy for hover-reveal chat timestamps (<c>80ms</c> dwell, <c>90%</c> max bubble width cap).
/// Matches Apple <c>#610</c> / <c>MessagesView.swift</c> ergonomics.
/// </summary>
public static class HoverTimestampPolicy
{
    public const int DwellMilliseconds = 80;
    public const double MaxBubbleWidthFactor = 0.90;

    /// <summary>Returns whether a hovered row has dwelled long enough to reveal its timestamp.</summary>
    public static bool ShouldReveal(bool isPointerOver, double elapsedMs) =>
        isPointerOver && double.IsFinite(elapsedMs) && elapsedMs >= DwellMilliseconds;

    /// <summary>The row already excludes timeline padding and the 48 DIP opposite spacer.
    /// The stack includes the tail. Leave 16 DIP for the outer inset and reserve
    /// enough space for a short timestamp even in a narrow split view.</summary>
    public static double ComputeMaxBubbleWidth(double availableRowWidth, bool hovering)
    {
        if (!double.IsFinite(availableRowWidth) || availableRowWidth <= 0)
        {
            return 0;
        }

        double normal = Math.Max(0, availableRowWidth - 16);
        return hovering
            ? Math.Max(0, Math.Min(normal * MaxBubbleWidthFactor, availableRowWidth - 50))
            : normal;
    }
}

/// <summary>Pure opacity ramp calculator for Apple-native soft scroll-edge blur/fade overlays (<c>#549</c>).</summary>
public static class SoftScrollEdgeMath
{
    public const double DefaultFadeDistance = 40.0;
    public const double DefaultEdgeSize = 28.0;
    public const double EdgeEpsilon = 0.5;

    /// <summary>
    /// Computes normalized <c>[0, maxOpacity]</c> start/end edge fade opacities.
    /// Strictly returns <c>(0, 0)</c> when empty or non-scrollable, and strictly <c>0</c> at each exact edge.
    /// </summary>
    public static (double StartOpacity, double EndOpacity) ComputeEdgeOpacities(
        double offset,
        double scrollableExtent,
        bool hasContent,
        double fadeDistance = DefaultFadeDistance,
        double maxOpacity = 1.0)
    {
        if (!hasContent
            || !double.IsFinite(offset)
            || !double.IsFinite(scrollableExtent)
            || scrollableExtent <= EdgeEpsilon)
        {
            return (0.0, 0.0);
        }

        double safeFade = double.IsFinite(fadeDistance) && fadeDistance > 0.0
            ? fadeDistance
            : DefaultFadeDistance;
        double safeMax = double.IsFinite(maxOpacity) ? Math.Clamp(maxOpacity, 0.0, 1.0) : 1.0;

        double clampedOffset = Math.Clamp(offset, 0.0, scrollableExtent);
        double start = clampedOffset <= EdgeEpsilon
            ? 0.0
            : Math.Clamp(clampedOffset / safeFade, 0.0, 1.0) * safeMax;

        double remaining = scrollableExtent - clampedOffset;
        double end = remaining <= EdgeEpsilon
            ? 0.0
            : Math.Clamp(remaining / safeFade, 0.0, 1.0) * safeMax;

        return (start, end);
    }
}

/// <summary>Canonical concentric 3-button right toolbar pill metrics matching Apple <c>MumboMacToolbarLayout</c>.</summary>
public static class ToolbarPillMetrics
{
    public const double PillHeight = 36.0;
    public const double PillRadius = 18.0;
    public const double ButtonSlotWidth = 36.0;
    public const double ButtonCenterSpacing = 36.0;
}

/// <summary>
/// WCAG-verified semantic badge and self-ID accent colors matching Apple <c>#610</c>
/// (<c>docs/ui-reference/apple-native-parity/README.md</c>).
/// </summary>
public static class MumboAccentPalette
{
    /// <summary>Accessible Apple system red (#D70015, 5.38:1 contrast vs #FFFFFF).</summary>
    public static readonly (byte R, byte G, byte B) UnreadBadgeRedLight = (0xD7, 0x00, 0x15);

    /// <summary>Accessible Apple system red for Dark Mode (#D70015, 5.38:1 contrast vs #FFFFFF).</summary>
    public static readonly (byte R, byte G, byte B) UnreadBadgeRedDark = (0xD7, 0x00, 0x15);

    /// <summary>High-contrast Light Mode self-ID accent (#0070B8, 5.24:1 vs #FFFFFF, 4.81:1 vs #F5F5F7).</summary>
    public static readonly (byte R, byte G, byte B) SelfAccentLight = (0x00, 0x70, 0xB8);

    /// <summary>Dark Mode self-ID accent (#64D2FF, 9.66:1 vs #1E1E22, 10.50:1 vs #161618).</summary>
    public static readonly (byte R, byte G, byte B) SelfAccentDark = (0x64, 0xD2, 0xFF);

    public const double UnreadBadgeMinSize = 18.0;
    public const double UnreadBadgeSingleDigitHorizontalPadding = 0.0;
    public const double UnreadBadgeMultiDigitHorizontalPadding = 5.0;

    public static (byte R, byte G, byte B) GetUnreadBadgeBackground(bool isLightTheme) =>
        isLightTheme ? UnreadBadgeRedLight : UnreadBadgeRedDark;

    public static (byte R, byte G, byte B) GetSelfAccent(bool isLightTheme) =>
        isLightTheme ? SelfAccentLight : SelfAccentDark;

    /// <summary>Single-digit unread badges render as crisp 18×18 circles; 2+ digits expand with 5px horizontal padding.</summary>
    public static (double HorizontalPadding, double MinSize) GetUnreadBadgeMetrics(int count) =>
        (count < 10 ? UnreadBadgeSingleDigitHorizontalPadding : UnreadBadgeMultiDigitHorizontalPadding, UnreadBadgeMinSize);
}

/// <summary>WCAG 2.1 contrast helpers for verifying badge foreground/background legibility.</summary>
public static class WcagContrastHelper
{
    public const double MinimumNormalTextRatio = 4.5;

    public static double ComputeRelativeLuminance(byte r, byte g, byte b)
    {
        static double Linearize(byte channel)
        {
            double s = channel / 255.0;
            return s <= 0.03928 ? s / 12.92 : Math.Pow((s + 0.055) / 1.055, 2.4);
        }

        return (0.2126 * Linearize(r)) + (0.7152 * Linearize(g)) + (0.0722 * Linearize(b));
    }

    public static double ComputeContrastRatio(
        (byte R, byte G, byte B) foreground,
        (byte R, byte G, byte B) background)
    {
        double l1 = ComputeRelativeLuminance(foreground.R, foreground.G, foreground.B);
        double l2 = ComputeRelativeLuminance(background.R, background.G, background.B);
        double lighter = Math.Max(l1, l2);
        double darker = Math.Min(l1, l2);
        return (lighter + 0.05) / (darker + 0.05);
    }
}

/// <summary>
/// Geometry metrics for a strictly concentric chat sender capsule
/// (<c>docs/ui-reference/neomumble-chrome-v3/README.md</c> Section 4):
/// <c>R = H / 2</c>, equal outer inset <c>p</c> on top/bottom/avatar edge,
/// circular avatar diameter <c>D = H - 2p</c>, and center coincident with <c>(R, R)</c>.
/// </summary>
public readonly record struct ConcentricSenderPillMetrics(
    double OuterHeight,
    double CornerRadius,
    double UniformInset,
    double AvatarDiameter,
    double AvatarRadius,
    double AvatarCenterX,
    double AvatarCenterY,
    double InnerPadding,
    double TrailingPadding);

/// <summary>Pure geometry calculator replicating Apple's <c>MumboChatHeaderMetrics</c>.</summary>
public static class ConcentricSenderPillMath
{
    public const double DefaultContentHeight = 24.0;
    public const double DefaultUniformInset = 3.0;
    public const double DefaultBorderThickness = 0.0;
    public const double MinAvatarDiameter = 12.0;
    public const double DefaultTrailingPadding = 10.0;
    /// <summary>Sticky sender ID pills render borderless (zero outer stroke), matching Apple #1058.</summary>
    public const bool ShowsPillBorderStroke = false;
    /// <summary>Sticky sender ID pills omit inline timestamps (covered by centered 15-min separators &amp; swipe timestamps).</summary>
    public const bool ShowsPillTimestamp = false;

    /// <summary>
    /// Computes strictly concentric outer capsule and circular avatar metrics across DPI/font scales.
    /// Guarantees <c>CornerRadius == OuterHeight / 2</c>, <c>AvatarDiameter == OuterHeight - 2 * UniformInset</c>,
    /// and <c>AvatarCenter == (CornerRadius, CornerRadius)</c>.
    /// </summary>
    public static ConcentricSenderPillMetrics Compute(
        double contentHeight = DefaultContentHeight,
        double uniformInset = DefaultUniformInset,
        double borderThickness = DefaultBorderThickness,
        double trailingPadding = DefaultTrailingPadding)
    {
        double safeHeight = double.IsFinite(contentHeight) ? Math.Max(0.0, contentHeight) : DefaultContentHeight;
        double safeBorder = double.IsFinite(borderThickness) ? Math.Max(0.0, borderThickness) : 0.0;
        double requestedInset = double.IsFinite(uniformInset) ? Math.Max(0.0, uniformInset) : DefaultUniformInset;
        double p = Math.Max(requestedInset, safeBorder);
        double h = Math.Max(safeHeight, (2.0 * p) + MinAvatarDiameter);
        double r = h / 2.0;
        double d = h - (2.0 * p);
        double avatarRadius = r - p;
        double innerPadding = Math.Max(0.0, p - safeBorder);
        double safeTrailing = double.IsFinite(trailingPadding) ? Math.Max(0.0, trailingPadding) : DefaultTrailingPadding;

        return new ConcentricSenderPillMetrics(
            OuterHeight: h,
            CornerRadius: r,
            UniformInset: p,
            AvatarDiameter: d,
            AvatarRadius: avatarRadius,
            AvatarCenterX: r,
            AvatarCenterY: r,
            InnerPadding: innerPadding,
            TrailingPadding: safeTrailing);
    }

    /// <summary>
    /// Capsule height for a text line of <paramref name="textHeight"/>: at least <paramref name="minHeight"/>,
    /// taller only when enlarged text needs the room. Depends on the text alone, so layout rounding of the
    /// capsule cannot feed back into it.
    /// </summary>
    public static double HeightForText(double textHeight, double minHeight) =>
        double.IsFinite(textHeight) ? Math.Max(minHeight, textHeight + (2.0 * DefaultUniformInset)) : minHeight;

    /// <summary>
    /// Computes the WinUI <c>Border.Padding</c> tuple <c>(Left, Top, Right, Bottom)</c>
    /// so <c>BorderThickness + Padding</c> equals <paramref name="metrics"/>.<see cref="ConcentricSenderPillMetrics.UniformInset"/>
    /// on top, bottom, and the avatar-side edge (mirrored for local outgoing headers).
    /// </summary>
    public static (double Left, double Top, double Right, double Bottom) GetPaddingTuple(
        ConcentricSenderPillMetrics metrics,
        bool isLocal,
        double borderThickness = DefaultBorderThickness)
    {
        double safeBorder = double.IsFinite(borderThickness) ? Math.Max(0.0, borderThickness) : 0.0;
        double avatarSide = Math.Max(0.0, metrics.UniformInset - safeBorder);
        double trailingSide = Math.Max(0.0, metrics.TrailingPadding - safeBorder);
        return isLocal
            ? (trailingSide, avatarSide, avatarSide, avatarSide)
            : (avatarSide, avatarSide, trailingSide, avatarSide);
    }
}

/// <summary>
/// Visibility state machine for the hidden-by-default pull-to-reveal capsule sidebar search bar
/// (<c>docs/ui-reference/neomumble-chrome-v3/README.md</c> Section 6).
/// </summary>
public sealed class SidebarSearchState
{
    public const double RevealThreshold = 28.0;
    public const double DismissThreshold = 18.0;
    public const double TransitionCooldownSeconds = 0.28;
    public const double DesktopWheelRevealThreshold = 24.0;
    public const double DesktopWheelDismissThreshold = 18.0;
    public const int DesktopWheelIdleResetMs = 180;

    private double? _lastTransitionUptimeSeconds;

    public string Query { get; private set; } = string.Empty;
    public bool IsRevealedByPull { get; private set; }
    public bool IsRevealedByShortcut { get; private set; }
    public bool IsFocused { get; private set; }

    public bool ShouldShowBar =>
        IsRevealedByPull
        || IsRevealedByShortcut
        || IsFocused
        || !string.IsNullOrWhiteSpace(Query);

    /// <summary>Returns whether a pull-triggered transition is currently gated by the 0.28s cooldown.</summary>
    public bool IsCooldownActive(double nowSeconds) =>
        _lastTransitionUptimeSeconds is double last
        && double.IsFinite(nowSeconds)
        && (nowSeconds - last) < TransitionCooldownSeconds;

    /// <summary>
    /// Updates pull/overscroll offset measured from top (<c>VerticalOffset == 0</c>).
    /// Pull down (<c>&gt;= +28</c>) reveals; pull up (<c>&lt;= -18</c>) hides when query is empty and unfocused.
    /// When <paramref name="nowSeconds"/> is provided, rapid transitions within <c>0.28s</c> are suppressed.
    /// </summary>
    public bool OnPullOffsetChanged(double offset, double? nowSeconds = null)
    {
        if (!double.IsFinite(offset))
        {
            return false;
        }

        if (nowSeconds is double now && IsCooldownActive(now))
        {
            return false;
        }

        bool previous = ShouldShowBar;
        if (offset >= RevealThreshold && !IsRevealedByPull)
        {
            IsRevealedByPull = true;
            if (nowSeconds is double revealTime && double.IsFinite(revealTime))
            {
                _lastTransitionUptimeSeconds = revealTime;
            }
        }
        else if (offset <= -DismissThreshold && string.IsNullOrWhiteSpace(Query) && !IsFocused && previous)
        {
            IsRevealedByPull = false;
            IsRevealedByShortcut = false;
            if (nowSeconds is double hideTime && double.IsFinite(hideTime))
            {
                _lastTransitionUptimeSeconds = hideTime;
            }
        }

        return ShouldShowBar != previous;
    }

    /// <summary>Reveals and focuses the capsule search bar (triggered by <c>Ctrl+F</c>).</summary>
    public void OnShortcutTriggered()
    {
        IsRevealedByShortcut = true;
        IsFocused = true;
    }

    /// <summary>Tracks focus transitions; collapses when unfocused and trimmed query is empty.</summary>
    public void OnFocusChanged(bool isFocused)
    {
        IsFocused = isFocused;
        if (!isFocused && string.IsNullOrWhiteSpace(Query))
        {
            IsRevealedByPull = false;
            IsRevealedByShortcut = false;
        }
    }

    /// <summary>Updates the search query; pins bar visible while trimmed query is non-empty.</summary>
    public void OnQueryChanged(string? query)
    {
        Query = query ?? string.Empty;
        if (string.IsNullOrWhiteSpace(Query) && !IsFocused)
        {
            IsRevealedByPull = false;
            IsRevealedByShortcut = false;
        }
    }

    /// <summary>Dismisses the bar on Escape or blank-area tap if the trimmed query is empty.</summary>
    public void Dismiss()
    {
        IsFocused = false;
        if (string.IsNullOrWhiteSpace(Query))
        {
            IsRevealedByPull = false;
            IsRevealedByShortcut = false;
        }
    }

    /// <summary>Clears query, drops focus, and collapses the bar back to zero height.</summary>
    public void ClearAndCollapse()
    {
        Query = string.Empty;
        IsFocused = false;
        IsRevealedByPull = false;
        IsRevealedByShortcut = false;
        _lastTransitionUptimeSeconds = null;
    }

    public static int GetTransitionDurationMs(bool animationsEnabled) =>
        animationsEnabled ? 280 : 0;
}

/// <summary>Routing decision for a participant drag-to-move or menu-move action.</summary>
public enum ParticipantMoveActionKind
{
    RejectInvalidInput = 0,
    RejectSameChannel = 1,
    JoinSelf = 2,
    AclMovePeer = 3,
    AdminMovePeer = 4,
    RejectUnauthorized = 5,
}

/// <summary>Serialized drag payload carried by WinUI 3 drag-and-drop participant rows.</summary>
public sealed record DraggedParticipantPayload(
    string SourceChannelId,
    string Identity,
    string DisplayName,
    bool IsLocal);

/// <summary>Pure drag-to-move authorization, payload, and error-mapping helpers for NeoMumble v3.</summary>
public static class ParticipantMoveResolver
{
    public const string DragDataFormat = "mumbo/participant-move-v3";

    public static bool CanDragParticipant(
        bool isLocal,
        string? sourceChannelId,
        IReadOnlyList<Channel> channels,
        bool canModerateParticipants)
    {
        if (string.IsNullOrWhiteSpace(sourceChannelId) || channels is null || channels.Count < 2)
        {
            return false;
        }

        if (isLocal || canModerateParticipants)
        {
            return channels.Any(c => !string.Equals(c.Id, sourceChannelId, StringComparison.Ordinal));
        }

        Channel? source = channels.FirstOrDefault(c => string.Equals(c.Id, sourceChannelId, StringComparison.Ordinal));
        if (source?.MyPermissions?.Move != true)
        {
            return false;
        }

        return channels.Any(c =>
            !string.Equals(c.Id, sourceChannelId, StringComparison.Ordinal)
            && c.MyPermissions?.Move == true);
    }

    public static ParticipantMoveActionKind ResolveDrop(
        string? sourceChannelId,
        string? targetChannelId,
        string? identity,
        bool isLocal,
        bool sourceAllowsMove,
        bool targetAllowsMove,
        bool hasActiveJoinToken,
        bool canModerateParticipants)
    {
        if (string.IsNullOrWhiteSpace(sourceChannelId)
            || string.IsNullOrWhiteSpace(targetChannelId)
            || string.IsNullOrWhiteSpace(identity))
        {
            return ParticipantMoveActionKind.RejectInvalidInput;
        }

        if (string.Equals(sourceChannelId, targetChannelId, StringComparison.Ordinal))
        {
            return ParticipantMoveActionKind.RejectSameChannel;
        }

        if (isLocal)
        {
            return ParticipantMoveActionKind.JoinSelf;
        }

        if (sourceAllowsMove && targetAllowsMove && hasActiveJoinToken)
        {
            return ParticipantMoveActionKind.AclMovePeer;
        }

        if (canModerateParticipants)
        {
            return ParticipantMoveActionKind.AdminMovePeer;
        }

        return ParticipantMoveActionKind.RejectUnauthorized;
    }

    public static string SerializePayload(DraggedParticipantPayload payload)
    {
        ArgumentNullException.ThrowIfNull(payload);
        return System.Text.Json.JsonSerializer.Serialize(payload);
    }

    public static bool TryDeserializePayload(
        string? json,
        [System.Diagnostics.CodeAnalysis.NotNullWhen(true)] out DraggedParticipantPayload? payload)
    {
        payload = null;
        if (string.IsNullOrWhiteSpace(json))
        {
            return false;
        }

        try
        {
            DraggedParticipantPayload? decoded =
                System.Text.Json.JsonSerializer.Deserialize<DraggedParticipantPayload>(json);
            if (decoded is null
                || string.IsNullOrWhiteSpace(decoded.SourceChannelId)
                || string.IsNullOrWhiteSpace(decoded.Identity))
            {
                return false;
            }

            payload = decoded;
            return true;
        }
        catch (System.Text.Json.JsonException)
        {
            return false;
        }
    }

    /// <summary>
    /// Maps structured error codes from <c>POST /api/v1/channels/{id}/participants/{identity}/move</c>
    /// to actionable user-facing messages matching Apple's <c>MumboSessionStore.describeMoveError</c>.
    /// </summary>
    public static string DescribeMoveError(int statusCode, string? code, string? message = null)
    {
        string normalizedCode = (code ?? string.Empty).Trim();
        string safeMessage = (message ?? string.Empty).Trim();

        return (statusCode, normalizedCode) switch
        {
            (400, "invalid_channel_id") => "Invalid source or target channel.",
            (400, "invalid_identity") => "Invalid participant identity.",
            (400, "invalid_reason") => "Move reason must be 256 characters or fewer.",
            (400, "invalid_request") => string.IsNullOrEmpty(safeMessage) ? "Invalid move request." : safeMessage,
            (401, "unauthorized") => "Your voice session expired. Rejoin a channel and try again.",
            (403, "move_permission_denied") => "You need Move permission on both the source and target channels.",
            (403, "permission_denied") => "That participant does not have permission to enter the target channel.",
            (403, "user_deactivated") => "That account is deactivated and cannot be moved.",
            (403, "channel_password_required") => "Target channel requires a password.",
            (403, "invalid_channel_password") => "Incorrect target channel password.",
            (403, "forbidden") => string.IsNullOrEmpty(safeMessage) ? "Move forbidden." : safeMessage,
            (404, "channel_not_found") => "Target channel was not found.",
            (404, "participant_not_found") => "Participant is no longer in the source channel.",
            (409, "channel_full") => "Target channel is full.",
            (409, "rpc_switch_rejected") => "The participant's client rejected the channel switch.",
            (429, "rate_limited") => "Too many move requests. Please wait a moment and try again.",
            (501, "livekit_rpc_unsupported") => "Server does not support moving participants in this mode.",
            (502, "livekit_error") => "Media server error while moving participant.",
            (503, "auth_unavailable") or (503, "livekit_unavailable") => "Server is temporarily unavailable. Please try again.",
            (504, "rpc_timeout") => "Move timed out waiting for the participant's client.",
            _ => string.IsNullOrEmpty(safeMessage)
                ? string.Create(CultureInfo.InvariantCulture, $"Move failed (HTTP {statusCode}: {normalizedCode}).")
                : safeMessage,
        };
    }
}

/// <summary>
/// Design tokens for <c>@user</c> / <c>@all</c> mentions and unread <c>@</c> badges
/// (<c>docs/ui-reference/mentions-and-direct-messages/README.md</c> Part 1).
/// Parity with Apple <c>MumboMentionUIStyle</c>.
/// </summary>
public static class MentionUiTokens
{
    public const double PopoverCornerRadius = 14.0;
    public const double PopoverRowHeight = 40.0;
    public const int PopoverMaxVisibleRows = 6;
    public const double PopoverMaxHeight = 252.0;
    public const double PopoverHorizontalPadding = 8.0;
    public const double PopoverVerticalPadding = 6.0;
    public const double PopoverRowHorizontalPadding = 10.0;
    public const double PopoverRowCornerRadius = 9.0;
    public const double PopoverAvatarSize = 24.0;
    public const double PopoverBottomSpacing = 6.0;
    public const double PillCornerRadius = 6.0;
    public const double PillHorizontalPadding = 4.0;
    public const double PillVerticalPadding = 1.0;
    public const double HighlightAccentBarWidth = 3.0;
    public const double SidebarBadgeMinWidth = 18.0;
    public const double SidebarBadgeHeight = 18.0;
    public const double SidebarBadgeFontSize = 10.0;

    // WCAG AA semantic palette (>= 4.5:1 verified)
    public static readonly (byte A, byte R, byte G, byte B) BadgeFill = (0xFF, 0xB4, 0x53, 0x09); // #B45309 (5.02:1 vs white)
    public static readonly (byte A, byte R, byte G, byte B) AccentBarLight = (0xFF, 0xD9, 0x77, 0x06); // #D97706
    public static readonly (byte A, byte R, byte G, byte B) AccentBarDark = (0xFF, 0xFB, 0xBF, 0x24); // #FBBF24
    public static readonly (byte A, byte R, byte G, byte B) BubbleWashLight = (0x1C, 0xF5, 0x9E, 0x0B); // ~11%
    public static readonly (byte A, byte R, byte G, byte B) BubbleWashDark = (0x29, 0xF5, 0x9E, 0x0B); // ~16%
    public static readonly (byte A, byte R, byte G, byte B) BubbleBorderLight = (0x6B, 0xD9, 0x77, 0x06); // ~42%
    public static readonly (byte A, byte R, byte G, byte B) BubbleBorderDark = (0x75, 0xFB, 0xBF, 0x24); // ~46%
    public static readonly (byte A, byte R, byte G, byte B) SelfPillTextLight = (0xFF, 0x92, 0x40, 0x0E); // #92400E
    public static readonly (byte A, byte R, byte G, byte B) SelfPillTextDark = (0xFF, 0xFC, 0xD3, 0x4D); // #FCD34D
    public static readonly (byte A, byte R, byte G, byte B) UserPillTextLight = (0xFF, 0x1D, 0x4E, 0xD8); // #1D4ED8
    public static readonly (byte A, byte R, byte G, byte B) UserPillTextDark = (0xFF, 0x93, 0xC5, 0xFD); // #93C5FD
    public static readonly (byte A, byte R, byte G, byte B) OutgoingPillBg = (0x3D, 0x00, 0x00, 0x00); // black @ 24% (5.28–7.22:1 vs white)
}

/// <summary>
/// Design tokens for dedicated 1:1 Direct Messaging inbox &amp; thread views
/// (<c>docs/ui-reference/mentions-and-direct-messages/README.md</c> Part 2).
/// Parity with Apple <c>MumboDirectMessageUIStyle</c>.
/// </summary>
public static class DirectMessageUiTokens
{
    public const double SectionHeaderHeight = 28.0;
    public const double RowCornerRadius = 10.0;
    public const double RowHorizontalPadding = 8.0;
    public const double RowVerticalPadding = 6.0;
    public const double RowAvatarSize = 32.0;
    public const double HeaderAvatarSize = 30.0;
    public const double HeaderHeight = 52.0;
    public const double OnlineDotSize = 8.0;
    public const double OnlineDotBorderWidth = 1.5;
    public const double BadgeMinWidth = 18.0;
    public const double BadgeHeight = 18.0;
    public const double PickerWidth = 280.0;
    public const double PickerMaxHeight = 340.0;
    public const double PickerAvatarSize = 28.0;
    public const double PickerRowHeight = 44.0;
    public const double BackButtonHeight = 28.0;
    public const double BackButtonHorizontalPadding = 11.0;
    public const double EmptyStateAvatarSize = 56.0;

    // WCAG AA semantic palette (>= 4.5:1 verified)
    public static readonly (byte A, byte R, byte G, byte B) UnreadBadgeFill = (0xFF, 0xD7, 0x00, 0x15); // #D70015 (5.38:1 vs white, matches MumboAccentPalette.UnreadBadgeRedLight / UnreadBadgeRedDark)
    public static readonly (byte A, byte R, byte G, byte B) BackCapsuleBgLight = (0xFF, 0xDD, 0xEA, 0xF7); // #DDEAF7
    public static readonly (byte A, byte R, byte G, byte B) BackCapsuleFgLight = (0xFF, 0x1D, 0x4E, 0xD8); // #1D4ED8 (5.48:1)
    public static readonly (byte A, byte R, byte G, byte B) BackCapsuleBgDark = (0xFF, 0x1F, 0x35, 0x4D); // #1F354D
    public static readonly (byte A, byte R, byte G, byte B) BackCapsuleFgDark = (0xFF, 0x93, 0xC5, 0xFD); // #93C5FD (6.95:1)
}

/// <summary>Accessibility label formatting helpers for sidebar <c>@</c> unread mention badges.</summary>
public static class MentionBadgeFormatter
{
    public static string FormatAccessibilityLabel(int count)
    {
        if (count <= 0)
        {
            return string.Empty;
        }

        return count == 1
            ? "1 unread mention"
            : string.Create(CultureInfo.InvariantCulture, $"{count} unread mentions");
    }
}

/// <summary>Formatting helpers for DM inbox previews, relative timestamps, and accessibility labels.</summary>
public static class DirectMessageFormatter
{
    public const string ImagePlaceholder = "[Image]";

    public static string FormatRelativeTimestamp(string? isoTimestamp, DateTimeOffset now)
    {
        DateTimeOffset? parsed = ReadReceiptPolicy.ParseIso8601Timestamp(isoTimestamp);
        if (parsed is null)
        {
            return string.Empty;
        }

        TimeSpan delta = now.ToUniversalTime() - parsed.Value;
        if (delta.TotalSeconds < 60)
        {
            return "now";
        }

        if (delta.TotalMinutes < 60)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{(int)delta.TotalMinutes}m");
        }

        if (delta.TotalHours < 24)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{(int)delta.TotalHours}h");
        }

        if (delta.TotalDays < 7)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{(int)delta.TotalDays}d");
        }

        return parsed.Value.ToLocalTime().ToString("MMM d", CultureInfo.InvariantCulture);
    }

    public static string FormatPreview(string? preview, string? senderIdentity, string? localIdentity, bool hasAttachments = false)
    {
        string body = CollapseWhitespace(preview);
        if (body.Length == 0)
        {
            body = hasAttachments ? ImagePlaceholder : string.Empty;
        }

        bool isSelf = !string.IsNullOrWhiteSpace(localIdentity)
            && string.Equals(senderIdentity?.Trim(), localIdentity.Trim(), StringComparison.Ordinal);
        if (isSelf && body.Length > 0)
        {
            return $"You: {body}";
        }

        return body;
    }

    public static string FormatUnreadAccessibilityLabel(int count)
    {
        if (count <= 0)
        {
            return string.Empty;
        }

        return count == 1
            ? "1 unread direct message"
            : string.Create(CultureInfo.InvariantCulture, $"{count} unread direct messages");
    }

    public static string BuildServerPreview(string? body, int attachmentCount)
    {
        string collapsed = CollapseWhitespace(body);
        if (collapsed.Length == 0)
        {
            return attachmentCount > 0 ? ImagePlaceholder : string.Empty;
        }

        const int maxChars = 120;
        if (collapsed.Length <= maxChars)
        {
            return collapsed;
        }

        // Avoid slicing mid-surrogate pair.
        int cut = char.IsHighSurrogate(collapsed[maxChars - 1]) ? maxChars - 1 : maxChars;
        return collapsed[..cut];
    }

    private static string CollapseWhitespace(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return string.Empty;
        }

        var chars = raw.Trim().ToCharArray();
        var sb = new System.Text.StringBuilder(chars.Length);
        bool inWs = false;
        foreach (char c in chars)
        {
            if (char.IsWhiteSpace(c))
            {
                if (!inWs)
                {
                    sb.Append(' ');
                    inWs = true;
                }
            }
            else
            {
                sb.Append(c);
                inWs = false;
            }
        }

        return sb.ToString();
    }
}

/// <summary>Computed badge visibility for an attachment matching the Apple HDR/Live Photo reference.</summary>
public readonly record struct MediaBadgeVisibility(bool ShowLiveBadge, bool ShowHdrBadge)
{
    /// <summary>
    /// Computes subtle <c>LIVE</c> and <c>HDR</c> badge visibility.
    /// Badges are always suppressed when the attachment is expired or client-encrypted.
    /// </summary>
    public static MediaBadgeVisibility Compute(AttachmentResponse? metadata, bool isExpired)
    {
        if (isExpired || metadata is null || metadata.Encrypted)
        {
            return new MediaBadgeVisibility(ShowLiveBadge: false, ShowHdrBadge: false);
        }

        return new MediaBadgeVisibility(
            ShowLiveBadge: metadata.IsLivePhoto,
            ShowHdrBadge: metadata.IsHdrEnabled);
    }
}

/// <summary>
/// Pure, offline-testable policy governing Live Photo playback mute defaults.
/// Never modifies or interrupts active voice transport audio.
/// </summary>
public static class LivePhotoPlaybackAudioPolicy
{
    /// <summary>
    /// Always starts muted during an active voice call, when deafened, or on hover preview.
    /// </summary>
    public static bool ShouldDefaultMuted(
        bool isVoiceCallActive,
        bool isDeafened,
        bool isHoverTriggered = true) =>
        isVoiceCallActive || isDeafened || isHoverTriggered;
}

/// <summary>Offline-testable per-card Live Photo playback state machine.</summary>
public struct LivePhotoPlaybackState : IEquatable<LivePhotoPlaybackState>
{
    public bool IsPlaying { get; private set; }
    public bool IsMuted { get; private set; }
    public bool HasExplicitUserUnmute { get; private set; }

    public LivePhotoPlaybackState(
        bool isPlaying = false,
        bool isMuted = true,
        bool hasExplicitUserUnmute = false)
    {
        IsPlaying = isPlaying;
        IsMuted = isMuted;
        HasExplicitUserUnmute = hasExplicitUserUnmute;
    }

    public void BeginPlayback(
        bool isVoiceCallActive,
        bool isDeafened,
        bool isHoverTriggered = true)
    {
        IsPlaying = true;
        bool mustDefaultMute = LivePhotoPlaybackAudioPolicy.ShouldDefaultMuted(
            isVoiceCallActive,
            isDeafened,
            isHoverTriggered);
        IsMuted = mustDefaultMute ? !HasExplicitUserUnmute : false;
    }

    public void EndPlayback()
    {
        IsPlaying = false;
        HasExplicitUserUnmute = false;
        IsMuted = true;
    }

    public void ToggleAudio()
    {
        IsMuted = !IsMuted;
        HasExplicitUserUnmute = !IsMuted;
    }

    public bool Equals(LivePhotoPlaybackState other) =>
        IsPlaying == other.IsPlaying
        && IsMuted == other.IsMuted
        && HasExplicitUserUnmute == other.HasExplicitUserUnmute;

    public override bool Equals(object? obj) =>
        obj is LivePhotoPlaybackState other && Equals(other);

    public override int GetHashCode() =>
        HashCode.Combine(IsPlaying, IsMuted, HasExplicitUserUnmute);

    public static bool operator ==(LivePhotoPlaybackState left, LivePhotoPlaybackState right) =>
        left.Equals(right);

    public static bool operator !=(LivePhotoPlaybackState left, LivePhotoPlaybackState right) =>
        !left.Equals(right);
}

/// <summary>Localized labels for calm expired-media placeholder cards (<c>HTTP 410 Gone</c>).</summary>
public static class ExpiredMediaLabel
{
    public const string EnglishTitle = "Media expired";
    public const string ChineseTitle = "图片已过期";

    public static bool IsChineseCulture(string? cultureName = null)
    {
        string name = string.IsNullOrWhiteSpace(cultureName)
            ? CultureInfo.CurrentUICulture.Name
            : cultureName.Trim();
        return name.StartsWith("zh", StringComparison.OrdinalIgnoreCase);
    }

    public static string FormatTitle(string? cultureName = null) =>
        IsChineseCulture(cultureName) ? ChineseTitle : EnglishTitle;

    public static string? FormatRetentionCaption(RetentionPolicyInfo? policy, string? cultureName = null)
    {
        if (policy is null)
        {
            return null;
        }

        int days = policy.AttachmentRetentionDays;
        return IsChineseCulture(cultureName)
            ? string.Create(CultureInfo.InvariantCulture, $"保留期：{days} 天")
            : string.Create(CultureInfo.InvariantCulture, $"Retention: {days}d");
    }
}

/// <summary>Builds properly escaped <c>file:///</c> URIs for local cached media paths containing special characters.</summary>
public static class MediaFileUriHelper
{
    public static Uri FromLocalPath(string filePath)
    {
        if (string.IsNullOrWhiteSpace(filePath))
        {
            throw new ArgumentException("File path must not be empty.", nameof(filePath));
        }

        string trimmed = filePath.Trim();
        // Preserve Windows drive letter format (e.g. C:\...) even when evaluated on Linux CI.
        bool isWindowsDrive = trimmed.Length >= 3
            && char.IsAsciiLetter(trimmed[0])
            && trimmed[1] == ':'
            && (trimmed[2] == '\\' || trimmed[2] == '/');
        string normalized = isWindowsDrive
            ? trimmed.Replace('\\', '/')
            : Path.GetFullPath(trimmed).Replace('\\', '/');

        string escaped = normalized
            .TrimStart('/')
            .Replace("%", "%25", StringComparison.Ordinal)
            .Replace("#", "%23", StringComparison.Ordinal)
            .Replace("?", "%3F", StringComparison.Ordinal)
            .Replace(" ", "%20", StringComparison.Ordinal);

        return new Uri($"file:///{escaped}");
    }
}
