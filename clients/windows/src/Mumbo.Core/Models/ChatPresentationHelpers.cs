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
    /// Groups break on system messages, sender changes, day changes, or gaps &gt;= 15 min.
    /// </summary>
    public static bool ShouldJoinGroup(
        ChatMessage? previous,
        ChatMessage current,
        double gapSeconds = IMessageBubbleMetrics.TimestampGapSeconds)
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

        return !ShouldShowTimeSeparator(previous, current, gapSeconds);
    }

    /// <summary>
    /// Computes the <see cref="BubbleGroupPosition"/> for every message in a timeline.
    /// </summary>
    public static IReadOnlyList<BubbleGroupPosition> ComputeGroupPositions(
        IReadOnlyList<ChatMessage> messages,
        double gapSeconds = IMessageBubbleMetrics.TimestampGapSeconds)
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
    /// and suppressed when image attachments immediately follow the text inside the same message.
    /// </summary>
    public static bool ShouldShowTail(BubbleGroupPosition position, bool hasTrailingAttachments) =>
        (position is BubbleGroupPosition.Single or BubbleGroupPosition.Last) && !hasTrailingAttachments;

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

/// <summary>Pure layout helpers for the iMessage v2 composer bar (<c>docs/ui-reference/imessage-chat-v2/</c>).</summary>
public static class ComposerLayoutHelper
{
    public const double PlusButtonSize = 34.0;
    public const double EmbeddedSendButtonSize = 28.0;
    public const double FieldCornerRadius = 20.0;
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
    /// Requires all three conditions to be false to allow timeline swipe.
    /// </summary>
    public static bool ShouldSuppressTimelineSwipe(
        bool isPointerInsidePhotoStack,
        bool isDraggingPhotoStack,
        bool isStartLocationInsidePhotoStack) =>
        isPointerInsidePhotoStack || isDraggingPhotoStack || isStartLocationInsidePhotoStack;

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
