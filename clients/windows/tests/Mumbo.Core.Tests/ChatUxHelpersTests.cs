using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ChatUxHelpersTests
{
    private static readonly DateTimeOffset BaseTime = new(2026, 6, 15, 14, 0, 0, TimeSpan.Zero);

    private static ChatMessage Msg(
        string id,
        string sender,
        string body,
        double minutesOffset,
        bool isSystem = false,
        IReadOnlyList<string>? attachments = null,
        string channelId = "ch-1",
        bool isDirectMessage = false) =>
        new(
            Id: id,
            ChannelId: channelId,
            SenderIdentity: sender,
            SenderDisplayName: sender,
            Body: body,
            SentAt: BaseTime.AddMinutes(minutesOffset),
            IsSystem: isSystem,
            AttachmentIds: attachments,
            IsDirectMessage: isDirectMessage);

    // -------------------------------------------------------------------------
    // Bubble Grouping & Corner Radii Matrix
    // -------------------------------------------------------------------------

    [Fact]
    public void SenderGroupsBreakBeforeTheNextTimeSeparator()
    {
        var first = Msg("a", "guest", "First", 0);
        var justUnder15Min = first with { Id = "b", SentAt = first.SentAt.AddSeconds(899) };
        var exact15Min = first with { Id = "c", SentAt = first.SentAt.AddSeconds(900) };
        var over15Min = Msg("d", "guest", "Over", 16);

        // Strictly < 900s on the same local calendar day joins with no extra separator.
        Assert.True(BubbleGroupingHelper.ShouldJoinGroup(first, justUnder15Min));
        Assert.False(BubbleGroupingHelper.ShouldShowTimeSeparator(first, justUnder15Min));

        // Exactly 900s breaks identically to ShouldShowTimeSeparator.
        Assert.False(BubbleGroupingHelper.ShouldJoinGroup(first, exact15Min));
        Assert.True(BubbleGroupingHelper.ShouldShowTimeSeparator(first, exact15Min));

        Assert.False(BubbleGroupingHelper.ShouldJoinGroup(first, over15Min));
        Assert.True(BubbleGroupingHelper.ShouldShowTimeSeparator(first, over15Min));

        // Local midnight crossing breaks even when elapsed gap < 900s.
        TimeSpan localOffset = TimeZoneInfo.Local.GetUtcOffset(new DateTime(2026, 6, 15, 23, 59, 0));
        DateTimeOffset beforeMidnight = new(2026, 6, 15, 23, 59, 0, localOffset);
        var lateNight = first with { Id = "e", SentAt = beforeMidnight };
        var earlyMorning = first with { Id = "f", SentAt = beforeMidnight.AddMinutes(2) };
        Assert.False(BubbleGroupingHelper.ShouldJoinGroup(lateNight, earlyMorning));
        Assert.True(BubbleGroupingHelper.ShouldShowTimeSeparator(lateNight, earlyMorning));

        // System messages break adjacent groups.
        var systemMsg = Msg("sys", "guest", "Notice", 1, isSystem: true);
        Assert.False(BubbleGroupingHelper.ShouldJoinGroup(first, systemMsg));
        Assert.False(BubbleGroupingHelper.ShouldJoinGroup(systemMsg, Msg("g", "guest", "After", 2)));

        // Direct-message flag and ChannelId mismatches break groups.
        Assert.False(BubbleGroupingHelper.ShouldJoinGroup(first, Msg("dm", "guest", "DM", 1, isDirectMessage: true)));
        Assert.False(BubbleGroupingHelper.ShouldJoinGroup(first, Msg("other-ch", "guest", "Other", 1, channelId: "ch-2")));
        Assert.True(BubbleGroupingHelper.ShouldJoinGroup(
            Msg("dm1", "guest", "DM1", 1, channelId: "dm-alice", isDirectMessage: true),
            Msg("dm2", "guest", "DM2", 2, channelId: "dm-alice", isDirectMessage: true)));
    }

    [Fact]
    public void ComputeGroupPositions_GroupsSameSenderAndBreaksOnSenderSystemOrGap()
    {
        var messages = new List<ChatMessage>
        {
            Msg("m1", "maya", "First", 0),
            Msg("m2", "maya", "Middle", 1),
            Msg("m3", "maya", "Last", 2),
            Msg("m4", "alex", "Single", 3),
            Msg("sys", "system", "Sam joined", 4, isSystem: true),
            Msg("m5", "alex", "After system", 5),
            Msg("m6", "alex", "After 15m gap", 21), // 16 min gap breaks group
            Msg("m7", "alex", "Paired after gap", 22),
        };

        IReadOnlyList<BubbleGroupPosition> positions = BubbleGroupingHelper.ComputeGroupPositions(messages);

        Assert.Equal(
            [
                BubbleGroupPosition.First,
                BubbleGroupPosition.Middle,
                BubbleGroupPosition.Last,
                BubbleGroupPosition.Single,
                BubbleGroupPosition.Single,
                BubbleGroupPosition.Single,
                BubbleGroupPosition.First,
                BubbleGroupPosition.Last,
            ],
            positions);
    }

    [Fact]
    public void ResolveCornerRadii_ReturnsUniform18OnAllFourCornersInLtrAndRtl()
    {
        var uniform = new BubbleCornerRadii(18, 18, 18, 18);
        foreach (BubbleGroupPosition pos in Enum.GetValues<BubbleGroupPosition>())
        {
            Assert.Equal(uniform, BubbleGroupingHelper.ResolveCornerRadii(pos, isOutgoing: true, isRightToLeft: false));
            Assert.Equal(uniform, BubbleGroupingHelper.ResolveCornerRadii(pos, isOutgoing: false, isRightToLeft: false));
            Assert.Equal(uniform, BubbleGroupingHelper.ResolveCornerRadii(pos, isOutgoing: true, isRightToLeft: true));
            Assert.Equal(uniform, BubbleGroupingHelper.ResolveCornerRadii(pos, isOutgoing: false, isRightToLeft: true));
        }
    }

    [Fact]
    public void UnreadBadgeFormatter_CapsAt99PlusAndFormatsA11yLabel()
    {
        Assert.Equal(string.Empty, UnreadBadgeFormatter.FormatBadgeText(0));
        Assert.Equal(string.Empty, UnreadBadgeFormatter.FormatBadgeText(-5));
        Assert.Equal("1", UnreadBadgeFormatter.FormatBadgeText(1));
        Assert.Equal("99", UnreadBadgeFormatter.FormatBadgeText(99));
        Assert.Equal("99+", UnreadBadgeFormatter.FormatBadgeText(100));
        Assert.Equal("99+", UnreadBadgeFormatter.FormatBadgeText(1420));

        Assert.Equal(string.Empty, UnreadBadgeFormatter.FormatAccessibilityLabel(0));
        Assert.Equal("1 unread message", UnreadBadgeFormatter.FormatAccessibilityLabel(1));
        Assert.Equal("42 unread messages", UnreadBadgeFormatter.FormatAccessibilityLabel(42));
    }

    [Fact]
    public void ReadReceiptCaptionFormatter_FormatsDirectAndChannelCaptions()
    {
        Assert.Equal("Delivered", ReadReceiptCaptionFormatter.FormatChannelCaption(0));
        Assert.Equal("Read by 1", ReadReceiptCaptionFormatter.FormatChannelCaption(1));
        Assert.Equal("Read by 4", ReadReceiptCaptionFormatter.FormatChannelCaption(4));
        Assert.Equal("Delivered", ReadReceiptCaptionFormatter.FormatDirectCaption(false));
        Assert.Equal("Read", ReadReceiptCaptionFormatter.FormatDirectCaption(true));
        Assert.Equal("Read", ReadReceiptCaptionFormatter.FormatCaption(isDirect: true, isReadByPeer: true, channelReaderCount: 0));
        Assert.Equal("Read by 2", ReadReceiptCaptionFormatter.FormatCaption(isDirect: false, isReadByPeer: false, channelReaderCount: 2));
    }

    [Fact]
    public void ComposerLayoutHelper_ShowsSendButtonOnlyForNonWhitespaceTextOrAttachments()
    {
        Assert.False(ComposerLayoutHelper.ShouldShowInlineSendButton(null, 0));
        Assert.False(ComposerLayoutHelper.ShouldShowInlineSendButton("", 0));
        Assert.False(ComposerLayoutHelper.ShouldShowInlineSendButton("   \t\r\n", 0));
        Assert.True(ComposerLayoutHelper.ShouldShowInlineSendButton("hi", 0));
        Assert.True(ComposerLayoutHelper.ShouldShowInlineSendButton("   ", 1));
        Assert.True(ComposerLayoutHelper.ShouldShowInlineSendButton(null, 2));

        Assert.Equal(14.0, ComposerLayoutHelper.GetFieldTrailingPadding(false));
        Assert.Equal(ComposerLayoutHelper.SendButtonInset, ComposerLayoutHelper.GetFieldTrailingPadding(true));

        // The send button is concentric with the capsule: equal inset on every side.
        Assert.Equal(
            ComposerLayoutHelper.SendButtonInset,
            (ComposerLayoutHelper.FieldMinHeight - ComposerLayoutHelper.EmbeddedSendButtonSize) / 2.0);
        Assert.Equal(ComposerLayoutHelper.FieldCornerRadius, ComposerLayoutHelper.FieldMinHeight / 2.0);
        Assert.Equal(ComposerLayoutHelper.FieldMinHeight, ComposerLayoutHelper.PlusButtonSize);
    }

    [Fact]
    public void PhotoStackGestureArbiter_LocksAxisAndSuppressesTimelineSwipe()
    {
        Assert.Equal(PhotoStackDragAxis.Undecided, PhotoStackGestureArbiter.LockAxis(2, 2));
        Assert.Equal(PhotoStackDragAxis.Horizontal, PhotoStackGestureArbiter.LockAxis(10, 5));
        Assert.Equal(PhotoStackDragAxis.Horizontal, PhotoStackGestureArbiter.LockAxis(-9, 10)); // |dx| >= |dy| * 0.9
        Assert.Equal(PhotoStackDragAxis.Vertical, PhotoStackGestureArbiter.LockAxis(4, 10));

        Assert.False(PhotoStackGestureArbiter.ShouldSuppressTimelineSwipe(false, false, false));
        Assert.True(PhotoStackGestureArbiter.ShouldSuppressTimelineSwipe(true, false, false));
        Assert.True(PhotoStackGestureArbiter.ShouldSuppressTimelineSwipe(false, true, false));
        Assert.True(PhotoStackGestureArbiter.ShouldSuppressTimelineSwipe(false, false, true));

        Assert.Equal(-56.0, PhotoStackGestureArbiter.ClampTimestampPeekOffset(-120.0));
        Assert.Equal(-24.0, PhotoStackGestureArbiter.ClampTimestampPeekOffset(-24.0));
        Assert.Equal(0.0, PhotoStackGestureArbiter.ClampTimestampPeekOffset(15.0));
        Assert.Equal(0.0, PhotoStackGestureArbiter.ClampTimestampPeekOffset(double.NaN));
    }

    [Fact]
    public void LightModeUnreadBadge_MeetsWcagContrastRatio()
    {
        double ratio = WcagContrastHelper.ComputeContrastRatio((0xFF, 0xFF, 0xFF), (0x00, 0x5E, 0xC4));
        Assert.True(ratio >= WcagContrastHelper.MinimumNormalTextRatio, $"Expected >= 4.5, got {ratio:F2}");
    }

    [Fact]
    public void Tail_BelongsToTextBubbleAndOnlyToImageWithoutText()
    {
        Assert.True(BubbleGroupingHelper.ShouldShowTail(BubbleGroupPosition.Single));
        Assert.True(BubbleGroupingHelper.ShouldShowTail(BubbleGroupPosition.Last));
        Assert.False(BubbleGroupingHelper.ShouldShowTail(BubbleGroupPosition.First));
        Assert.False(BubbleGroupingHelper.ShouldShowTail(BubbleGroupPosition.Middle));

        Assert.True(BubbleGroupingHelper.ShouldShowSingleImageTail(BubbleGroupPosition.Last, "", 1));
        Assert.False(BubbleGroupingHelper.ShouldShowSingleImageTail(BubbleGroupPosition.Last, "caption", 1));
        Assert.False(BubbleGroupingHelper.ShouldShowSingleImageTail(BubbleGroupPosition.Middle, "", 1));
        Assert.False(BubbleGroupingHelper.ShouldShowSingleImageTail(BubbleGroupPosition.Single, "", 2));
    }

    [Theory]
    [InlineData(true, "general", "Message #general")]
    [InlineData(true, "", "Message")]
    [InlineData(false, "general", "Join channel to send messages…")]
    [InlineData(false, null, "Join channel to send messages…")]
    public void ComposerPlaceholder_HasNoShortcutHint(bool isJoined, string? channel, string expected) =>
        Assert.Equal(expected, ComposerLayoutHelper.FormatPlaceholder(isJoined, channel));

    [Theory]
    [InlineData(0, 10, true, false)]
    [InlineData(24, 10, true, false)]
    [InlineData(25, 10, false, false)]
    [InlineData(151.9, 10, false, false)]
    [InlineData(152, 10, false, true)]
    [InlineData(500, 0, false, false)]
    public void TimelineScroll_LocksAt24AndRevealsJumpButtonAt152(
        double distance, int messageCount, bool locked, bool showsButton)
    {
        Assert.Equal(locked, TimelineScrollPolicy.IsLockedToBottom(distance));
        Assert.Equal(showsButton, TimelineScrollPolicy.ShouldShowJumpButton(distance, messageCount));
    }

    [Fact]
    public void TimelineFold_KeepsNewest50AndRevealsOneWindowAtATime()
    {
        Assert.Equal(0, TimelineScrollPolicy.ComputeFoldedCount(50));
        Assert.Equal(70, TimelineScrollPolicy.ComputeFoldedCount(120));
        Assert.Equal(20, TimelineScrollPolicy.RevealOlder(70));
        Assert.Equal(0, TimelineScrollPolicy.RevealOlder(20));
    }

    [Fact]
    public void TimelineFold_PreservesFirstRenderedMessageWhenHistoryIsReplaced()
    {
        ChatMessage[] history = Enumerable.Range(0, 120).Select(i => Msg($"m{i}", "maya", "Hi", i)).ToArray();

        // The user had revealed messages from m20 on: keep them rendered.
        Assert.Equal(20, TimelineScrollPolicy.PreserveFoldedCount(history, "m20"));

        // Older history arrived in front of a short timeline: still render a full window.
        Assert.Equal(70, TimelineScrollPolicy.PreserveFoldedCount(history, "m117"));

        // Another conversation starts from a fresh window.
        Assert.Equal(70, TimelineScrollPolicy.PreserveFoldedCount(history, "other"));
        Assert.Equal(70, TimelineScrollPolicy.PreserveFoldedCount(history, null));
        Assert.Equal(0, TimelineScrollPolicy.PreserveFoldedCount([], "m20"));
    }

    [Fact]
    public void QuickLookPanel_ShowsImageAtFullScaleInsideChrome()
    {
        // 1600x1000 px at 2x is 800x500 logical, plus the lightbox bars.
        Assert.Equal((824.0, 604.0), PhotoStackMath.ComputeQuickLookPanelSize(1600, 1000, 2, 1440, 900, 24, 104));

        // Tiny images keep the minimum panel; huge ones stop at 78% of the window.
        Assert.Equal((360.0, 280.0), PhotoStackMath.ComputeQuickLookPanelSize(200, 200, 2, 1440, 900, 24, 104));
        (double w, double h) = PhotoStackMath.ComputeQuickLookPanelSize(6000, 4000, 2, 1440, 900, 24, 104);
        Assert.Equal(702.0, h);
        Assert.InRange(w, 360.0, 1123.0);
        Assert.Equal(1.5, (w - 24) / (h - 104), 2);

        Assert.Equal((640.0, 480.0), PhotoStackMath.ComputeQuickLookPanelSize(0, 0, 1, 1440, 900, 24, 104));

        // 1920x1080 and 2560x1440 @ 1x allow the full 78% viewport clamp without capping at 1400x1000.
        (double w1080, double h1080) = PhotoStackMath.ComputeQuickLookPanelSize(3840, 1600, 1, 1920, 1080, 24, 104);
        Assert.Equal(1497.0, w1080);
        Assert.Equal(718.0, h1080);
        (double w1440, double h1440) = PhotoStackMath.ComputeQuickLookPanelSize(3840, 2160, 1, 2560, 1440, 24, 104);
        Assert.Equal(1123.0, h1440);
        Assert.InRange(w1440, 1800.0, 1996.0);
    }

    [Fact]
    public void AttachmentDimensionCache_PreservesMeasuredDimsWithLruAndMetadataPrecedence()
    {
        Assert.Equal(512, AttachmentDimensionCache.DefaultMaxEntries);
        Assert.Throws<ArgumentOutOfRangeException>(() => new AttachmentDimensionCache(0));

        var cache = new AttachmentDimensionCache(maxEntries: 2);
        cache.Record("att-1", 800, 600);
        cache.Record("att-2", 1200, 900);
        Assert.Equal(2, cache.Count);

        // Ignore invalid inputs without disturbing existing entries.
        cache.Record("", 100, 100);
        cache.Record("att-bad", 0, 100);
        cache.Record("att-bad", 100, -5);
        Assert.Equal(2, cache.Count);

        // Access att-1 so att-2 becomes least-recently-used and gets evicted on insert.
        Assert.True(cache.TryGet("att-1", out int w1, out int h1));
        Assert.Equal((800, 600), (w1, h1));
        cache.Record("att-3", 640, 480);

        Assert.Equal(2, cache.Count);
        Assert.False(cache.TryGet("att-2", out _, out _));
        Assert.Equal((800, 600), cache.Resolve("att-1", 0, 0));
        Assert.Equal((1600, 1200), cache.Resolve("att-1", 1600, 1200));
        Assert.Null(cache.Resolve("att-missing", 0, 0));

        // Re-recording updates dimensions in place.
        cache.Record("att-3", 1024, 768);
        Assert.Equal((1024, 768), cache.Resolve("att-3", 0, 0));

        cache.Clear();
        Assert.Equal(0, cache.Count);
        Assert.Null(cache.Resolve("att-1", 0, 0));
    }

    [Fact]
    public void ShouldShowTimeSeparator_HandlesFirstMessageGapAndDayChange()
    {
        ChatMessage first = Msg("m1", "maya", "Hi", 0);
        ChatMessage close = Msg("m2", "maya", "Hey", 5);
        ChatMessage gap = Msg("m3", "maya", "Later", 20);
        ChatMessage nextDay = Msg("m4", "maya", "Morning", 24 * 60);
        ChatMessage sys = Msg("s1", "system", "Joined", 30, isSystem: true);

        Assert.True(BubbleGroupingHelper.ShouldShowTimeSeparator(null, first));
        Assert.False(BubbleGroupingHelper.ShouldShowTimeSeparator(first, close));
        Assert.True(BubbleGroupingHelper.ShouldShowTimeSeparator(close, gap));
        Assert.True(BubbleGroupingHelper.ShouldShowTimeSeparator(gap, nextDay));
        Assert.False(BubbleGroupingHelper.ShouldShowTimeSeparator(first, sys));
    }

    [Fact]
    public void FormatTimeSeparator_FormatsTodayYesterdayWeekdayAndOlderDate()
    {
        TimeSpan localOffset = TimeZoneInfo.Local.GetUtcOffset(new DateTime(2026, 6, 15, 12, 0, 0));
        DateTimeOffset localNow = new(2026, 6, 15, 12, 0, 0, localOffset);

        string today = BubbleGroupingHelper.FormatTimeSeparator(localNow.AddHours(-2), localNow);
        string yesterday = BubbleGroupingHelper.FormatTimeSeparator(localNow.AddDays(-1), localNow);
        string threeDaysAgo = BubbleGroupingHelper.FormatTimeSeparator(localNow.AddDays(-3), localNow);
        string twoWeeksAgo = BubbleGroupingHelper.FormatTimeSeparator(localNow.AddDays(-14), localNow);

        Assert.StartsWith("Today ", today);
        Assert.StartsWith("Yesterday ", yesterday);
        Assert.Contains(localNow.AddDays(-3).ToString("dddd", System.Globalization.CultureInfo.InvariantCulture), threeDaysAgo);
        Assert.Contains(",", twoWeeksAgo);
    }

    [Fact]
    public void ShouldShowDeliveredCaption_OnlyMarksLatestOutgoingNonSystemMessage()
    {
        var messages = new List<ChatMessage>
        {
            Msg("m1", "alex", "First outgoing", 0),
            Msg("m2", "maya", "Reply", 1),
            Msg("m3", "alex", "Latest outgoing", 2),
            Msg("m4", "alex", "System event", 3, isSystem: true),
            Msg("m5", "maya", "Incoming tail", 4),
        };

        Assert.False(BubbleGroupingHelper.ShouldShowDeliveredCaption(messages, 0, "alex"));
        Assert.False(BubbleGroupingHelper.ShouldShowDeliveredCaption(messages, 1, "alex"));
        Assert.True(BubbleGroupingHelper.ShouldShowDeliveredCaption(messages, 2, "alex"));
        Assert.False(BubbleGroupingHelper.ShouldShowDeliveredCaption(messages, 3, "alex"));
        Assert.False(BubbleGroupingHelper.ShouldShowDeliveredCaption(messages, 4, "alex"));
        Assert.False(BubbleGroupingHelper.ShouldShowDeliveredCaption(messages, 99, "alex"));
        Assert.False(BubbleGroupingHelper.ShouldShowDeliveredCaption(messages, 2, null));
    }

    [Fact]
    public void BubbleEntranceMotion_DegradesCleanlyUnderReducedMotion()
    {
        Assert.Equal((14.0, 18.0), BubbleEntranceMotion.GetInitialOffset(isOutgoing: true, animationsEnabled: true));
        Assert.Equal((-10.0, 8.0), BubbleEntranceMotion.GetInitialOffset(isOutgoing: false, animationsEnabled: true));
        Assert.Equal((0.0, 0.0), BubbleEntranceMotion.GetInitialOffset(isOutgoing: true, animationsEnabled: false));
        Assert.Equal((0.0, 0.0), BubbleEntranceMotion.GetInitialOffset(isOutgoing: false, animationsEnabled: false));
        Assert.Equal(1.0, BubbleEntranceMotion.GetInitialScale(isOutgoing: true, animationsEnabled: false));
        Assert.Equal(150, BubbleEntranceMotion.GetDurationMs(isOutgoing: true, animationsEnabled: false));
    }

    // -------------------------------------------------------------------------
    // Photo Stack Clamping, Fan Angles, Layer Order & Swipe Math
    // -------------------------------------------------------------------------

    [Fact]
    public void PhotoStackMath_ClampsSafelyOnEmptyAndShrinkingLists()
    {
        Assert.Equal(0, PhotoStackMath.ClampIndex(0, 0));
        Assert.Equal(0, PhotoStackMath.ClampIndex(5, 0));
        Assert.Equal(0, PhotoStackMath.ClampIndex(-3, 4));
        Assert.Equal(3, PhotoStackMath.ClampIndex(9, 4));
        // Simulating list shrinking from 5 items down to 2 while viewing index 4:
        Assert.Equal(1, PhotoStackMath.ClampIndex(4, 2));
        Assert.Equal("2 / 2", PhotoStackMath.FormatCounterBadge(4, 2));
        Assert.Equal(string.Empty, PhotoStackMath.FormatCounterBadge(0, 0));
    }

    [Fact]
    public void PhotoStackMath_StepsWithWrapAroundAndOrdersFrontCardLast()
    {
        Assert.Equal(1, PhotoStackMath.StepIndex(0, 1, 4));
        Assert.Equal(3, PhotoStackMath.StepIndex(0, -1, 4));
        Assert.Equal(0, PhotoStackMath.StepIndex(3, 1, 4));
        Assert.Equal(0, PhotoStackMath.StepIndex(2, 1, 0));

        IReadOnlyList<(int AttachmentIndex, int LayerDepth)> layers =
            PhotoStackMath.ComputeVisibleLayerOrder(currentIndex: 1, count: 5, maxLayers: 4);

        Assert.Equal(4, layers.Count);
        // Back-to-front ordering: front card (depth 0, index 1) MUST be last so it draws on top.
        Assert.Equal((4, 3), layers[0]);
        Assert.Equal((3, 2), layers[1]);
        Assert.Equal((2, 1), layers[2]);
        Assert.Equal((1, 0), layers[3]);
    }

    [Fact]
    public void PhotoStackMath_FanAnglesAlternateWithinSpecAndFlattenWhenReducedMotion()
    {
        Assert.Equal(0.0, PhotoStackMath.GetLayerAngleDegrees(0, animationsEnabled: true));
        double a1 = PhotoStackMath.GetLayerAngleDegrees(1, animationsEnabled: true);
        double a2 = PhotoStackMath.GetLayerAngleDegrees(2, animationsEnabled: true);
        double a3 = PhotoStackMath.GetLayerAngleDegrees(3, animationsEnabled: true);

        Assert.InRange(Math.Abs(a1), 3.0, 6.0);
        Assert.InRange(Math.Abs(a2), 3.0, 6.0);
        Assert.InRange(Math.Abs(a3), 3.0, 6.0);
        Assert.True(Math.Sign(a1) != Math.Sign(a2));
        Assert.True(Math.Sign(a2) != Math.Sign(a3));

        // Reduced motion flattens angles to 0 and uses tidy diagonal offsets.
        Assert.Equal(0.0, PhotoStackMath.GetLayerAngleDegrees(1, animationsEnabled: false));
        Assert.Equal((4.0, 3.0), PhotoStackMath.GetLayerOffset(1, animationsEnabled: false));

        // Strictly decreasing scale step front-to-back.
        Assert.True(PhotoStackMath.GetLayerScale(0) > PhotoStackMath.GetLayerScale(1));
        Assert.True(PhotoStackMath.GetLayerScale(1) > PhotoStackMath.GetLayerScale(2));
        Assert.True(PhotoStackMath.GetLayerScale(2) > PhotoStackMath.GetLayerScale(3));
    }

    [Fact]
    public void PhotoStackMath_SwipeCommitAndDirectionRespectThreshold()
    {
        Assert.False(PhotoStackMath.ShouldCommitSwipe(47.9));
        Assert.False(PhotoStackMath.ShouldCommitSwipe(-47.9));
        Assert.True(PhotoStackMath.ShouldCommitSwipe(48.0));
        Assert.True(PhotoStackMath.ShouldCommitSwipe(-48.0));
        Assert.Equal(1, PhotoStackMath.GetSwipeDirectionDelta(-60.0));  // swipe left -> next
        Assert.Equal(-1, PhotoStackMath.GetSwipeDirectionDelta(60.0));  // swipe right -> prev
        Assert.Equal(0, PhotoStackMath.GetSwipeDirectionDelta(10.0));
    }

    // -------------------------------------------------------------------------
    // Clipboard Paste Routing (#509 Bug Fix)
    // -------------------------------------------------------------------------

    [Fact]
    public void ClipboardPasteRouter_AttachesStorageImagesEvenWhenTextFormatIsAlsoPresent()
    {
        // Regression test for #509: Explorer / browser image copies set BOTH StorageItems and Text.
        ClipboardPasteDecision decision = ClipboardPasteRouter.DecidePaste(
            isConnected: true,
            hasBitmap: false,
            hasStorageItems: true,
            storageFileNames: ["screenshot.PNG"],
            hasText: true,
            currentAttachmentCount: 0,
            maxAttachments: 10);

        Assert.Equal(ClipboardPasteDecision.AttachImageFiles, decision);
    }

    [Fact]
    public void ClipboardPasteRouter_FallsBackToTextForNonImageStorageItems()
    {
        ClipboardPasteDecision decision = ClipboardPasteRouter.DecidePaste(
            isConnected: true,
            hasBitmap: false,
            hasStorageItems: true,
            storageFileNames: ["notes.txt", "archive.zip"],
            hasText: true,
            currentAttachmentCount: 0,
            maxAttachments: 10);

        Assert.Equal(ClipboardPasteDecision.PasteTextNormally, decision);
    }

    [Fact]
    public void ClipboardPasteRouter_RejectsDisconnectedAndOverLimitOnlyForImages()
    {
        Assert.Equal(
            ClipboardPasteDecision.RejectDisconnected,
            ClipboardPasteRouter.DecidePaste(false, hasBitmap: true, false, null, hasText: false, 0, 10));

        Assert.Equal(
            ClipboardPasteDecision.RejectOverLimit,
            ClipboardPasteRouter.DecidePaste(true, hasBitmap: false, true, ["photo.jpg"], hasText: true, 10, 10));

        // Plain text paste MUST still succeed even when at the attachment limit!
        Assert.Equal(
            ClipboardPasteDecision.PasteTextNormally,
            ClipboardPasteRouter.DecidePaste(true, hasBitmap: false, false, null, hasText: true, 10, 10));

        Assert.Equal(
            ClipboardPasteDecision.AttachBitmap,
            ClipboardPasteRouter.DecidePaste(true, hasBitmap: true, true, ["a.png"], hasText: true, 2, 10));

        Assert.Equal(
            ["a.png", "b.webp"],
            ClipboardPasteRouter.FilterAllowedImageNames(["a.png", "doc.pdf", "b.webp", "exe.bin", ""]));
    }

    // -------------------------------------------------------------------------
    // Quick Look Space Guard, IME Guard & Blank-Area Blur
    // -------------------------------------------------------------------------

    [Fact]
    public void QuickLookKeyboardGuard_BlocksSpaceWhileTypingImeOrModifiersActive()
    {
        Assert.True(QuickLookKeyboardGuard.ShouldOpenQuickLookOnSpace(
            isTextInputFocused: false,
            isImeComposing: false,
            hasFocusedMedia: true,
            isDialogOpen: false,
            hasModifiers: false));

        Assert.False(QuickLookKeyboardGuard.ShouldOpenQuickLookOnSpace(
            isTextInputFocused: true, isImeComposing: false, hasFocusedMedia: true, isDialogOpen: false, hasModifiers: false));
        Assert.False(QuickLookKeyboardGuard.ShouldOpenQuickLookOnSpace(
            isTextInputFocused: false, isImeComposing: true, hasFocusedMedia: true, isDialogOpen: false, hasModifiers: false));
        Assert.False(QuickLookKeyboardGuard.ShouldOpenQuickLookOnSpace(
            isTextInputFocused: false, isImeComposing: false, hasFocusedMedia: true, isDialogOpen: true, hasModifiers: false));
        Assert.False(QuickLookKeyboardGuard.ShouldOpenQuickLookOnSpace(
            isTextInputFocused: false, isImeComposing: false, hasFocusedMedia: true, isDialogOpen: false, hasModifiers: true));
        Assert.False(QuickLookKeyboardGuard.ShouldOpenQuickLookOnSpace(
            isTextInputFocused: false, isImeComposing: false, hasFocusedMedia: false, isDialogOpen: false, hasModifiers: false));
    }

    [Fact]
    public void QuickLookKeyboardGuard_CloseNavigationPttAndBlankBlurRules()
    {
        Assert.True(QuickLookKeyboardGuard.ShouldCloseQuickLookOnKey("Space", isImeComposing: false));
        Assert.True(QuickLookKeyboardGuard.ShouldCloseQuickLookOnKey("Escape", isImeComposing: false));
        Assert.False(QuickLookKeyboardGuard.ShouldCloseQuickLookOnKey("Space", isImeComposing: true));
        Assert.False(QuickLookKeyboardGuard.ShouldCloseQuickLookOnKey("Space", isImeComposing: false, hasModifiers: true));
        Assert.False(QuickLookKeyboardGuard.ShouldCloseQuickLookOnKey("Left", isImeComposing: false));

        Assert.True(QuickLookKeyboardGuard.ShouldHandleQuickLookNavigation(isImeComposing: false, hasModifiers: false));
        Assert.False(QuickLookKeyboardGuard.ShouldHandleQuickLookNavigation(isImeComposing: true, hasModifiers: false));
        Assert.False(QuickLookKeyboardGuard.ShouldHandleQuickLookNavigation(isImeComposing: false, hasModifiers: true));

        Assert.True(QuickLookKeyboardGuard.ShouldSuppressGlobalPttForQuickLook(isGalleryOpen: true, isMediaFocused: false));
        Assert.True(QuickLookKeyboardGuard.ShouldSuppressGlobalPttForQuickLook(isGalleryOpen: false, isMediaFocused: true));
        Assert.False(QuickLookKeyboardGuard.ShouldSuppressGlobalPttForQuickLook(isGalleryOpen: false, isMediaFocused: false));

        Assert.True(QuickLookKeyboardGuard.ShouldClearFocusOnBlankPointer(false, false, false));
        Assert.False(QuickLookKeyboardGuard.ShouldClearFocusOnBlankPointer(true, false, false));
        Assert.False(QuickLookKeyboardGuard.ShouldClearFocusOnBlankPointer(false, true, false));
        Assert.False(QuickLookKeyboardGuard.ShouldClearFocusOnBlankPointer(false, false, true));
    }

    // -------------------------------------------------------------------------
    // NeoMumble Chrome v3 (#536): Concentric Pill, Pull Search, Drag-to-Move
    // -------------------------------------------------------------------------

    [Theory]
    [InlineData(30.0, 3.0, 0.0)]
    [InlineData(20.0, 3.0, 1.0)]
    [InlineData(24.0, 3.0, 1.0)]
    [InlineData(28.0, 3.0, 1.0)]
    [InlineData(32.0, 3.0, 1.0)]
    [InlineData(40.0, 3.0, 1.0)]
    [InlineData(44.0, 4.0, 1.5)]
    public void ConcentricSenderPillMath_MaintainsStrictConcentricityAcrossScales(
        double contentHeight,
        double inset,
        double borderThickness)
    {
        ConcentricSenderPillMetrics m = ConcentricSenderPillMath.Compute(contentHeight, inset, borderThickness);

        Assert.Equal(m.OuterHeight / 2.0, m.CornerRadius, precision: 6);
        Assert.Equal(m.OuterHeight - (2.0 * m.UniformInset), m.AvatarDiameter, precision: 6);
        Assert.Equal(m.AvatarDiameter / 2.0, m.AvatarRadius, precision: 6);
        Assert.Equal(m.CornerRadius, m.AvatarCenterX, precision: 6);
        Assert.Equal(m.CornerRadius, m.AvatarCenterY, precision: 6);
        Assert.Equal(m.UniformInset + m.AvatarRadius, m.AvatarCenterX, precision: 6);

        (double peerL, double peerT, double peerR, double peerB) =
            ConcentricSenderPillMath.GetPaddingTuple(m, isLocal: false, borderThickness);
        Assert.Equal(m.UniformInset, peerL + borderThickness, precision: 6);
        Assert.Equal(m.UniformInset, peerT + borderThickness, precision: 6);
        Assert.Equal(m.UniformInset, peerB + borderThickness, precision: 6);
        Assert.Equal(m.TrailingPadding, peerR + borderThickness, precision: 6);

        (double localL, double localT, double localR, double localB) =
            ConcentricSenderPillMath.GetPaddingTuple(m, isLocal: true, borderThickness);
        Assert.Equal(m.UniformInset, localR + borderThickness, precision: 6);
        Assert.Equal(m.UniformInset, localT + borderThickness, precision: 6);
        Assert.Equal(m.UniformInset, localB + borderThickness, precision: 6);
        Assert.Equal(m.TrailingPadding, localL + borderThickness, precision: 6);
    }

    [Theory]
    [InlineData(0.0, 30.0)]
    [InlineData(16.0, 30.0)]
    [InlineData(24.0, 30.0)]
    [InlineData(36.0, 42.0)]
    [InlineData(double.NaN, 30.0)]
    public void ConcentricSenderPillMath_HeightForText_GrowsOnlyWithLargeText(double textHeight, double expected) =>
        Assert.Equal(expected, ConcentricSenderPillMath.HeightForText(textHeight, minHeight: 30.0), precision: 6);

    [Fact]
    public void ConcentricSenderPillMath_HandlesThickBorderAndBadInputs()
    {
        ConcentricSenderPillMetrics thick = ConcentricSenderPillMath.Compute(24.0, uniformInset: 1.0, borderThickness: 3.0);
        Assert.Equal(3.0, thick.UniformInset, precision: 6);
        Assert.Equal(thick.OuterHeight - 6.0, thick.AvatarDiameter, precision: 6);

        ConcentricSenderPillMetrics bad = ConcentricSenderPillMath.Compute(double.NaN, double.NegativeInfinity, -1.0);
        Assert.True(bad.OuterHeight >= ConcentricSenderPillMath.MinAvatarDiameter);
        Assert.Equal(bad.OuterHeight / 2.0, bad.CornerRadius, precision: 6);
    }

    [Fact]
    public void SidebarSearchState_FollowsV3PullShortcutFocusAndQueryTransitions()
    {
        var state = new SidebarSearchState();

        // Hidden by default
        Assert.False(state.ShouldShowBar);
        Assert.False(state.IsFocused);

        // Sub-threshold pull does not reveal
        Assert.False(state.OnPullOffsetChanged(SidebarSearchState.RevealThreshold - 1.0));
        Assert.False(state.ShouldShowBar);

        // NaN / negative offsets ignored
        Assert.False(state.OnPullOffsetChanged(double.NaN));
        Assert.False(state.OnPullOffsetChanged(-10.0));
        Assert.False(state.ShouldShowBar);

        // Pull >= 28pt reveals without focusing
        Assert.True(state.OnPullOffsetChanged(SidebarSearchState.RevealThreshold));
        Assert.True(state.ShouldShowBar);
        Assert.False(state.IsFocused);

        // Dismiss while query empty collapses
        state.Dismiss();
        Assert.False(state.ShouldShowBar);

        // Ctrl+F reveals AND focuses
        state.OnShortcutTriggered();
        Assert.True(state.ShouldShowBar);
        Assert.True(state.IsFocused);

        // Non-empty query pins bar visible even after blur/dismiss
        state.OnQueryChanged("ops");
        state.OnFocusChanged(false);
        Assert.True(state.ShouldShowBar);
        state.Dismiss();
        Assert.True(state.ShouldShowBar);

        // Clearing query while unfocused collapses cleanly
        state.OnQueryChanged("   ");
        Assert.False(state.ShouldShowBar);

        // ClearAndCollapse resets everything
        state.OnShortcutTriggered();
        state.OnQueryChanged("maya");
        state.ClearAndCollapse();
        Assert.False(state.ShouldShowBar);
        Assert.False(state.IsFocused);
        Assert.Equal(string.Empty, state.Query);

        Assert.Equal(0, SidebarSearchState.GetTransitionDurationMs(animationsEnabled: false));
        Assert.True(SidebarSearchState.GetTransitionDurationMs(animationsEnabled: true) > 0);
    }

    [Fact]
    public void ParticipantMoveResolver_RoutesDropsAndValidatesPayloads()
    {
        var permsMove = new EffectivePermissions(Move: true);
        var permsNoMove = new EffectivePermissions(Move: false);
        var channels = new List<Channel>
        {
            new("lobby", null, "Lobby", "", 0, 0, "mumbo-lobby", "2026-12-25T00:00:00Z", MyPermissions: permsMove),
            new("ops", "lobby", "Ops", "", 1, 0, "mumbo-ops", "2026-12-25T00:00:00Z", MyPermissions: permsMove),
            new("locked", "lobby", "Locked", "", 2, 0, "mumbo-locked", "2026-12-25T00:00:00Z", MyPermissions: permsNoMove),
        };

        Assert.True(ParticipantMoveResolver.CanDragParticipant(isLocal: true, "locked", channels, canModerateParticipants: false));
        Assert.False(ParticipantMoveResolver.CanDragParticipant(isLocal: false, "locked", channels, canModerateParticipants: false));
        Assert.True(ParticipantMoveResolver.CanDragParticipant(isLocal: false, "locked", channels, canModerateParticipants: true));
        Assert.True(ParticipantMoveResolver.CanDragParticipant(isLocal: false, "lobby", channels, canModerateParticipants: false));

        Assert.Equal(
            ParticipantMoveActionKind.RejectInvalidInput,
            ParticipantMoveResolver.ResolveDrop("", "ops", "maya", false, true, true, true, false));
        Assert.Equal(
            ParticipantMoveActionKind.RejectSameChannel,
            ParticipantMoveResolver.ResolveDrop("lobby", "lobby", "maya", true, true, true, true, true));
        Assert.Equal(
            ParticipantMoveActionKind.JoinSelf,
            ParticipantMoveResolver.ResolveDrop("lobby", "ops", "self", true, false, false, false, false));
        Assert.Equal(
            ParticipantMoveActionKind.AclMovePeer,
            ParticipantMoveResolver.ResolveDrop("lobby", "ops", "maya", false, true, true, true, false));
        Assert.Equal(
            ParticipantMoveActionKind.AdminMovePeer,
            ParticipantMoveResolver.ResolveDrop("lobby", "ops", "maya", false, true, true, hasActiveJoinToken: false, canModerateParticipants: true));
        Assert.Equal(
            ParticipantMoveActionKind.AdminMovePeer,
            ParticipantMoveResolver.ResolveDrop("lobby", "locked", "maya", false, false, false, hasActiveJoinToken: true, canModerateParticipants: true));
        Assert.Equal(
            ParticipantMoveActionKind.RejectUnauthorized,
            ParticipantMoveResolver.ResolveDrop("lobby", "locked", "maya", false, true, false, hasActiveJoinToken: true, canModerateParticipants: false));

        var payload = new DraggedParticipantPayload("lobby", "maya", "Maya", IsLocal: false);
        string json = ParticipantMoveResolver.SerializePayload(payload);
        Assert.True(ParticipantMoveResolver.TryDeserializePayload(json, out DraggedParticipantPayload? roundTripped));
        Assert.Equal(payload, roundTripped);
        Assert.False(ParticipantMoveResolver.TryDeserializePayload("{not-json", out _));
        Assert.False(ParticipantMoveResolver.TryDeserializePayload("{\"SourceChannelId\":\"\",\"Identity\":\"maya\"}", out _));
    }

    [Fact]
    public void DarkAndLightUnreadBadges_MeetWcagContrastRatio()
    {
        double lightRatio = WcagContrastHelper.ComputeContrastRatio((0xFF, 0xFF, 0xFF), (0x00, 0x5E, 0xC4));
        double darkRatio = WcagContrastHelper.ComputeContrastRatio((0xFF, 0xFF, 0xFF), (0x00, 0x66, 0xCC));
        Assert.True(lightRatio >= WcagContrastHelper.MinimumNormalTextRatio, $"Light ratio {lightRatio:F2}");
        Assert.True(darkRatio >= WcagContrastHelper.MinimumNormalTextRatio, $"Dark ratio {darkRatio:F2}");
    }

    // -------------------------------------------------------------------------
    // Issue #615: Apple-Native Soft Scroll-Edge, Quick Look, Search Cooldown & Accents
    // -------------------------------------------------------------------------

    [Fact]
    public void SidebarSearchState_PullUpHideAndTransitionCooldown()
    {
        var state = new SidebarSearchState();

        // Pull down reveals at t = 1.00s
        Assert.True(state.OnPullOffsetChanged(SidebarSearchState.RevealThreshold, nowSeconds: 1.00));
        Assert.True(state.ShouldShowBar);
        Assert.True(state.IsCooldownActive(1.10));

        // Immediate pull-up inside 0.28s cooldown is ignored (prevents bounce)
        Assert.False(state.OnPullOffsetChanged(-SidebarSearchState.DismissThreshold, nowSeconds: 1.20));
        Assert.True(state.ShouldShowBar);

        // Pull-up after cooldown hides when query empty and unfocused
        Assert.False(state.IsCooldownActive(1.30));
        Assert.True(state.OnPullOffsetChanged(-SidebarSearchState.DismissThreshold, nowSeconds: 1.30));
        Assert.False(state.ShouldShowBar);

        // Immediate pull-down inside cooldown after hide is ignored
        Assert.False(state.OnPullOffsetChanged(SidebarSearchState.RevealThreshold, nowSeconds: 1.45));
        Assert.False(state.ShouldShowBar);

        // Pull-down after cooldown reveals again
        Assert.True(state.OnPullOffsetChanged(SidebarSearchState.RevealThreshold, nowSeconds: 1.65));
        Assert.True(state.ShouldShowBar);

        // Query pins bar open even against pull-up after cooldown
        state.OnQueryChanged("general");
        Assert.False(state.OnPullOffsetChanged(-40.0, nowSeconds: 2.50));
        Assert.True(state.ShouldShowBar);

        // Focus pins bar open even when query is empty
        state.OnQueryChanged(string.Empty);
        state.OnFocusChanged(true);
        Assert.False(state.OnPullOffsetChanged(-40.0, nowSeconds: 3.50));
        Assert.True(state.ShouldShowBar);

        Assert.Equal(280, SidebarSearchState.GetTransitionDurationMs(animationsEnabled: true));
    }

    [Fact]
    public void HoverTimestampPolicy_Enforces80msDwellAnd90PercentWidthCap()
    {
        Assert.Equal(80, HoverTimestampPolicy.DwellMilliseconds);
        Assert.Equal(0.90, HoverTimestampPolicy.MaxBubbleWidthFactor);

        Assert.False(HoverTimestampPolicy.ShouldReveal(isPointerOver: false, elapsedMs: 500));
        Assert.False(HoverTimestampPolicy.ShouldReveal(isPointerOver: true, elapsedMs: 0));
        Assert.False(HoverTimestampPolicy.ShouldReveal(isPointerOver: true, elapsedMs: 79.9));
        Assert.True(HoverTimestampPolicy.ShouldReveal(isPointerOver: true, elapsedMs: 80.0));
        Assert.True(HoverTimestampPolicy.ShouldReveal(isPointerOver: true, elapsedMs: 250.0));
        Assert.False(HoverTimestampPolicy.ShouldReveal(isPointerOver: true, elapsedMs: double.NaN));

        // 1100 DIP window, 275 sidebar, 1 divider, 32 padding and 48 opposite spacer.
        Assert.Equal(728.0, HoverTimestampPolicy.ComputeMaxBubbleWidth(744, hovering: false));
        Assert.Equal(655.2, HoverTimestampPolicy.ComputeMaxBubbleWidth(744, hovering: true), precision: 4);
        Assert.Equal(250.0, HoverTimestampPolicy.ComputeMaxBubbleWidth(300, hovering: true));
        Assert.Equal(0.0, HoverTimestampPolicy.ComputeMaxBubbleWidth(30, hovering: true));
        Assert.Equal(0.0, HoverTimestampPolicy.ComputeMaxBubbleWidth(double.NaN, hovering: false));
    }

    [Fact]
    public void PhotoStackGestureArbiter_LatchesStartPointAndBlocksTextSelection()
    {
        Assert.True(PhotoStackGestureArbiter.ShouldSuppressTimelineSwipe(false, false, false, isTextSelectionActive: true));

        // Latch stays false if drag started over selectable text even after pointer leaves text.
        bool latchedBlocked = PhotoStackGestureArbiter.LatchStartPointSwipeAllowed(
            existingLatch: null,
            isPointerInsidePhotoStack: false,
            isDraggingPhotoStack: false,
            isStartLocationInsidePhotoStack: false,
            isTextSelectionActive: true);
        Assert.False(latchedBlocked);
        Assert.False(PhotoStackGestureArbiter.LatchStartPointSwipeAllowed(
            existingLatch: latchedBlocked,
            isPointerInsidePhotoStack: false,
            isDraggingPhotoStack: false,
            isStartLocationInsidePhotoStack: false,
            isTextSelectionActive: false));

        // Latch stays true if drag started in empty gutter even if later hovering Photo Stack.
        bool latchedAllowed = PhotoStackGestureArbiter.LatchStartPointSwipeAllowed(
            existingLatch: null,
            isPointerInsidePhotoStack: false,
            isDraggingPhotoStack: false,
            isStartLocationInsidePhotoStack: false,
            isTextSelectionActive: false);
        Assert.True(latchedAllowed);
        Assert.True(PhotoStackGestureArbiter.LatchStartPointSwipeAllowed(
            existingLatch: latchedAllowed,
            isPointerInsidePhotoStack: true,
            isDraggingPhotoStack: true,
            isStartLocationInsidePhotoStack: true,
            isTextSelectionActive: true));
    }

    [Fact]
    public void SoftScrollEdgeMath_IsZeroAtExactEdgesAndHiddenWhenEmpty()
    {
        // Empty content always hides both edges
        Assert.Equal((0.0, 0.0), SoftScrollEdgeMath.ComputeEdgeOpacities(100.0, 500.0, hasContent: false));
        // Non-scrollable content hides both edges
        Assert.Equal((0.0, 0.0), SoftScrollEdgeMath.ComputeEdgeOpacities(0.0, 0.0, hasContent: true));
        Assert.Equal((0.0, 0.0), SoftScrollEdgeMath.ComputeEdgeOpacities(0.0, 0.25, hasContent: true));

        // At exact top: start = 0.0, end = max
        (double topStart, double topEnd) = SoftScrollEdgeMath.ComputeEdgeOpacities(0.0, 400.0, hasContent: true, fadeDistance: 40.0, maxOpacity: 0.85);
        Assert.Equal(0.0, topStart, precision: 6);
        Assert.Equal(0.85, topEnd, precision: 6);

        // Mid-scroll fade ramp at 20px of 40px fade distance
        (double midStart, double midEnd) = SoftScrollEdgeMath.ComputeEdgeOpacities(20.0, 400.0, hasContent: true, fadeDistance: 40.0, maxOpacity: 0.80);
        Assert.Equal(0.40, midStart, precision: 6);
        Assert.Equal(0.80, midEnd, precision: 6);

        // At exact bottom: start = max, end = 0.0
        (double botStart, double botEnd) = SoftScrollEdgeMath.ComputeEdgeOpacities(400.0, 400.0, hasContent: true, fadeDistance: 40.0, maxOpacity: 0.85);
        Assert.Equal(0.85, botStart, precision: 6);
        Assert.Equal(0.0, botEnd, precision: 6);
    }

    [Fact]
    public void MumboAccentPalette_RedUnreadBadgeAndSelfAccentsMeetWcagContrast()
    {
        double lightBadgeRatio = WcagContrastHelper.ComputeContrastRatio((0xFF, 0xFF, 0xFF), MumboAccentPalette.GetUnreadBadgeBackground(isLightTheme: true));
        double darkBadgeRatio = WcagContrastHelper.ComputeContrastRatio((0xFF, 0xFF, 0xFF), MumboAccentPalette.GetUnreadBadgeBackground(isLightTheme: false));
        Assert.True(lightBadgeRatio >= WcagContrastHelper.MinimumNormalTextRatio, $"Light red badge ratio {lightBadgeRatio:F2}");
        Assert.True(darkBadgeRatio >= WcagContrastHelper.MinimumNormalTextRatio, $"Dark red badge ratio {darkBadgeRatio:F2}");

        // Verify red dominance (semantic red unread badge, not blue)
        var lightRed = MumboAccentPalette.GetUnreadBadgeBackground(isLightTheme: true);
        Assert.True(lightRed.R > lightRed.B && lightRed.R > lightRed.G);

        // Single-digit badge is circle (0px horizontal pad), 2+ digits expand capsule (5px pad)
        Assert.Equal((0.0, 18.0), MumboAccentPalette.GetUnreadBadgeMetrics(5));
        Assert.Equal((5.0, 18.0), MumboAccentPalette.GetUnreadBadgeMetrics(10));
        Assert.Equal((5.0, 18.0), MumboAccentPalette.GetUnreadBadgeMetrics(120));

        // Self-ID accent: Light #0070B8 vs #F5F5F7/#FFFFFF, Dark #64D2FF vs #1E1E22/#161618
        var lightSelf = MumboAccentPalette.GetSelfAccent(isLightTheme: true);
        var darkSelf = MumboAccentPalette.GetSelfAccent(isLightTheme: false);
        Assert.Equal((0x00, 0x70, 0xB8), lightSelf);
        Assert.Equal((0x64, 0xD2, 0xFF), darkSelf);
        Assert.True(WcagContrastHelper.ComputeContrastRatio(lightSelf, (0xF5, 0xF5, 0xF7)) >= WcagContrastHelper.MinimumNormalTextRatio);
        Assert.True(WcagContrastHelper.ComputeContrastRatio(darkSelf, (0x1E, 0x1E, 0x22)) >= WcagContrastHelper.MinimumNormalTextRatio);

        // Toolbar concentric pill metrics match Apple #610
        Assert.Equal(36.0, ToolbarPillMetrics.PillHeight);
        Assert.Equal(18.0, ToolbarPillMetrics.PillRadius);
        Assert.Equal(36.0, ToolbarPillMetrics.ButtonSlotWidth);
    }
}
