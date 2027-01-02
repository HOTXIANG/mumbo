using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

/// <summary>
/// Offline unit tests covering Issue #1060 Windows WinUI 3 replication of Apple #1058/#1059:
/// borderless/timestamp-free sticky sender pills, jump-to-bottom auto-hide &amp; hysteresis,
/// unified image message reactions &amp; context menu composition, and Reduced Motion token gating.
/// </summary>
public sealed class Issue1060UiMotionAndChatPolishTests
{
    private static readonly DateTimeOffset BaseTime = new(2027, 1, 2, 12, 0, 0, TimeSpan.Zero);

    private static ChatMessage MakeMessage(
        string id = "msg-1",
        string sender = "alice",
        string body = "",
        IReadOnlyList<string>? attachmentIds = null,
        long? seq = 10,
        bool isSystem = false,
        bool isDirect = false,
        DateTimeOffset? deletedAt = null,
        string? replyToId = null,
        IReadOnlyList<MessageReactionSummary>? reactions = null) =>
        new(
            Id: id,
            ChannelId: isDirect ? "bob" : "ch-1",
            SenderIdentity: sender,
            SenderDisplayName: sender,
            Body: body,
            SentAt: BaseTime,
            IsSystem: isSystem,
            AttachmentIds: attachmentIds,
            ClientMsgId: $"client-{id}",
            Seq: seq,
            IsDirectMessage: isDirect,
            DeletedAt: deletedAt,
            ReplyToId: replyToId,
            Reactions: reactions);

    // -------------------------------------------------------------------------
    // 1. Borderless & Timestamp-Free Concentric Sender Pill Math (#1058 / #1060)
    // -------------------------------------------------------------------------

    [Fact]
    public void ConcentricSenderPillMath_DefaultsToBorderlessAndTimestampFree()
    {
        Assert.Equal(0.0, ConcentricSenderPillMath.DefaultBorderThickness);
        Assert.False(ConcentricSenderPillMath.ShowsPillBorderStroke);
        Assert.False(ConcentricSenderPillMath.ShowsPillTimestamp);

        ConcentricSenderPillMetrics metrics = ConcentricSenderPillMath.Compute(contentHeight: 30.0);
        Assert.Equal(30.0, metrics.OuterHeight, precision: 6);
        Assert.Equal(15.0, metrics.CornerRadius, precision: 6);
        Assert.Equal(3.0, metrics.UniformInset, precision: 6);
        Assert.Equal(24.0, metrics.AvatarDiameter, precision: 6);
        Assert.Equal(12.0, metrics.AvatarRadius, precision: 6);
        Assert.Equal(15.0, metrics.AvatarCenterX, precision: 6);
        Assert.Equal(15.0, metrics.AvatarCenterY, precision: 6);
        Assert.Equal(3.0, metrics.InnerPadding, precision: 6);

        (double peerL, double peerT, double peerR, double peerB) =
            ConcentricSenderPillMath.GetPaddingTuple(metrics, isLocal: false);
        Assert.Equal((3.0, 3.0, 10.0, 3.0), (peerL, peerT, peerR, peerB));

        (double localL, double localT, double localR, double localB) =
            ConcentricSenderPillMath.GetPaddingTuple(metrics, isLocal: true);
        Assert.Equal((10.0, 3.0, 3.0, 3.0), (localL, localT, localR, localB));
    }

    // -------------------------------------------------------------------------
    // 2. TimelineScrollPolicy Jump-Button Auto-Hide, Hysteresis & Resize Safety
    // -------------------------------------------------------------------------

    [Fact]
    public void TimelineScrollPolicy_HysteresisShowsOnScrollUpAndAutoHidesAtBottom()
    {
        // Starting at bottom: stays hidden and locked.
        TimelineScrollBottomState atBottom = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: 0.0,
            messageCount: 40,
            currentlyShowingButton: false);
        Assert.False(atBottom.ShowsJumpToBottom);
        Assert.True(atBottom.IsLockedToBottom);

        // Scrolling up partway (80 DIP) does not prematurely reveal button.
        TimelineScrollBottomState midUp = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: 80.0,
            messageCount: 40,
            currentlyShowingButton: false);
        Assert.False(midUp.ShowsJumpToBottom);
        Assert.False(midUp.IsLockedToBottom);

        // Scrolling past reveal threshold (152 DIP) reveals jump button.
        TimelineScrollBottomState farUp = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: 152.0,
            messageCount: 40,
            currentlyShowingButton: false);
        Assert.True(farUp.ShowsJumpToBottom);
        Assert.False(farUp.IsLockedToBottom);

        // Scrolling back down inside hysteresis band (25..151 DIP) keeps button visible (no flicker).
        TimelineScrollBottomState midDown = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: 60.0,
            messageCount: 40,
            currentlyShowingButton: true);
        Assert.True(midDown.ShowsJumpToBottom);
        Assert.False(midDown.IsLockedToBottom);

        // Reaching bottom lock threshold (<= 24 DIP) auto-hides button immediately and re-locks.
        TimelineScrollBottomState backAtBottom = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: 24.0,
            messageCount: 40,
            currentlyShowingButton: true);
        Assert.False(backAtBottom.ShowsJumpToBottom);
        Assert.True(backAtBottom.IsLockedToBottom);
    }

    [Fact]
    public void TimelineScrollPolicy_ShortEmptyOrProgrammaticJumpAlwaysHidesButton()
    {
        // Empty timeline always hides even with stale distance.
        TimelineScrollBottomState empty = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: 400.0,
            messageCount: 0,
            currentlyShowingButton: true);
        Assert.Equal(TimelineScrollBottomState.AtBottom, empty);

        // Content fitting inside viewport after resize always hides.
        TimelineScrollBottomState fits = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: 300.0,
            messageCount: 5,
            currentlyShowingButton: true,
            contentFitsInViewport: true);
        Assert.Equal(TimelineScrollBottomState.AtBottom, fits);

        // Programmatic jump-to-bottom immediately hides without flicker.
        TimelineScrollBottomState jumping = TimelineScrollPolicy.EvaluateScrollBottom(
            distanceFromBottom: 500.0,
            messageCount: 50,
            currentlyShowingButton: true,
            isProgrammaticJumpToBottom: true);
        Assert.Equal(TimelineScrollBottomState.AtBottom, jumping);

        // Short ScrollViewer extent <= viewport always resolves distance 0.
        Assert.Equal(0.0, TimelineScrollPolicy.ComputeDistanceFromBottom(scrollableHeight: 0.5, verticalOffset: 0.0));
        Assert.Equal(0.0, TimelineScrollPolicy.ComputeDistanceFromBottom(scrollableHeight: 120.0, verticalOffset: 0.0, extentHeight: 400.0, viewportHeight: 500.0));
        Assert.Equal(160.0, TimelineScrollPolicy.ComputeDistanceFromBottom(scrollableHeight: 360.0, verticalOffset: 199.7, extentHeight: 900.0, viewportHeight: 540.0));

        // Quantization normalizes negative zero and invalid inputs.
        double zero = TimelineScrollPolicy.QuantizeDistance(-0.0);
        Assert.Equal(0.0, zero);
        Assert.False(double.IsNegative(zero));
        Assert.Equal(0.0, TimelineScrollPolicy.QuantizeDistance(double.NaN));
        Assert.Equal(0.0, TimelineScrollPolicy.QuantizeDistance(-12.5));
    }

    // -------------------------------------------------------------------------
    // 3. Unified Image Message Reactions & Context Menu Action Composition
    // -------------------------------------------------------------------------

    [Fact]
    public void PhotoContextMenuPolicy_ImageOnlySingle_OmitsCopyTextAndRetainsReactionsReplyEditReadByDeleteAndCopyImage()
    {
        ChatMessage imageOnly = MakeMessage(
            id: "msg-img",
            sender: "alice",
            body: "",
            attachmentIds: ["att_0123456789abcdef0123456789abcdef"]);

        PhotoContextMenuItems items = PhotoContextMenuPolicy.Resolve(
            isExpired: false,
            canOpenQuickLook: true,
            layoutToggle: PhotoLayoutToggleAction.None,
            message: imageOnly,
            isSent: true,
            isChinese: false,
            canReact: true,
            hasMoreEmojiHandler: true,
            canReply: true,
            canEdit: MessagePermissionsPolicy.CanEdit(imageOnly, "alice"),
            canShowReadBy: true,
            canDelete: MessagePermissionsPolicy.CanDelete(imageOnly, "alice", canManageMessages: false, isDirectConversation: false));

        Assert.Equal(MessageCopyActionKind.None, items.CopyTextAction.Kind);
        Assert.True(items.ShowsCopyImage);
        Assert.True(items.ShowsOpenInQuickLook);
        Assert.Equal(PhotoLayoutToggleAction.None, items.LayoutToggle);
        Assert.Equal(MessageReactionPolicy.QuickEmojis, items.QuickReactionEmojis);
        Assert.True(items.ShowsMoreEmoji);
        Assert.True(items.ShowsReply);
        Assert.True(items.ShowsEdit);
        Assert.True(items.ShowsReadBy);
        Assert.True(items.ShowsDelete);
        Assert.True(items.HasImageActions);
        Assert.True(items.HasMessageActions);
    }

    [Fact]
    public void PhotoContextMenuPolicy_CaptionedStackAndGrid_ExposeBothCopyTextAndCopyImagePlusLayoutToggle()
    {
        ChatMessage peerCaptioned = MakeMessage(
            id: "msg-stack",
            sender: "bob",
            body: "Weekend snapshots",
            attachmentIds:
            [
                "att_0123456789abcdef0123456789abcdef",
                "att_fedcba9876543210fedcba9876543210",
            ]);

        PhotoContextMenuItems stackMenu = PhotoContextMenuPolicy.Resolve(
            isExpired: false,
            canOpenQuickLook: true,
            layoutToggle: PhotoLayoutToggleAction.ShowAsGrid,
            message: peerCaptioned,
            isSent: true,
            isChinese: false,
            canReact: true,
            hasMoreEmojiHandler: true,
            canReply: true,
            canEdit: MessagePermissionsPolicy.CanEdit(peerCaptioned, "alice"),
            canShowReadBy: true,
            canDelete: MessagePermissionsPolicy.CanDelete(peerCaptioned, "alice", canManageMessages: true, isDirectConversation: false));

        Assert.Equal(MessageCopyActionKind.CopyMessage, stackMenu.CopyTextAction.Kind);
        Assert.Equal("Weekend snapshots", stackMenu.CopyTextAction.Text);
        Assert.True(stackMenu.ShowsCopyImage);
        Assert.True(stackMenu.ShowsOpenInQuickLook);
        Assert.Equal(PhotoLayoutToggleAction.ShowAsGrid, stackMenu.LayoutToggle);
        Assert.Equal(6, stackMenu.QuickReactionEmojis.Count);
        Assert.True(stackMenu.ShowsMoreEmoji);
        Assert.True(stackMenu.ShowsReply);
        Assert.False(stackMenu.ShowsEdit); // Peer's message cannot be edited even by moderator
        Assert.True(stackMenu.ShowsReadBy);
        Assert.True(stackMenu.ShowsDelete); // Moderator with manage_messages can delete in channel

        PhotoContextMenuItems gridMenu = PhotoContextMenuPolicy.Resolve(
            isExpired: false,
            canOpenQuickLook: true,
            layoutToggle: PhotoLayoutToggleAction.ShowAsStack,
            message: peerCaptioned,
            isSent: true,
            isChinese: false,
            canReact: true,
            hasMoreEmojiHandler: true,
            canReply: true,
            canEdit: false,
            canShowReadBy: true,
            canDelete: MessagePermissionsPolicy.CanDelete(peerCaptioned, "alice", canManageMessages: true, isDirectConversation: true));

        Assert.Equal(PhotoLayoutToggleAction.ShowAsStack, gridMenu.LayoutToggle);
        Assert.False(gridMenu.ShowsDelete); // manage_messages NEVER permits deleting another user's DM
    }

    [Fact]
    public void PhotoContextMenuPolicy_ExpiredImage_HidesImageActionsWhilePreservingReactionsReplyAndDelete()
    {
        ChatMessage expiredImageOnly = MakeMessage(
            id: "msg-exp",
            sender: "alice",
            body: "",
            attachmentIds: ["att_0123456789abcdef0123456789abcdef"]);

        PhotoContextMenuItems items = PhotoContextMenuPolicy.Resolve(
            isExpired: true,
            canOpenQuickLook: false,
            layoutToggle: PhotoLayoutToggleAction.None,
            message: expiredImageOnly,
            isSent: true,
            isChinese: false,
            canReact: true,
            hasMoreEmojiHandler: true,
            canReply: true,
            canEdit: true,
            canShowReadBy: true,
            canDelete: true);

        Assert.False(items.ShowsCopyImage);
        Assert.False(items.ShowsOpenInQuickLook);
        Assert.False(items.HasImageActions);
        Assert.Equal(MessageCopyActionKind.None, items.CopyTextAction.Kind);
        Assert.Equal(6, items.QuickReactionEmojis.Count);
        Assert.True(items.ShowsMoreEmoji);
        Assert.True(items.ShowsReply);
        Assert.True(items.ShowsEdit);
        Assert.True(items.ShowsReadBy);
        Assert.True(items.ShowsDelete);
        Assert.True(items.HasMessageActions);
    }

    [Fact]
    public void MessageReactionPolicy_OptimisticToggleAndServerUpdatePreserveViewerState()
    {
        Assert.Equal(["👍", "❤️", "😂", "🎉", "😮", "😢"], MessageReactionPolicy.QuickEmojis);
        Assert.True(MessageReactionPolicy.IsValidEmojiInput("👍", out string okEmoji));
        Assert.Equal("👍", okEmoji);
        Assert.False(MessageReactionPolicy.IsValidEmojiInput("ok", out _));
        Assert.False(MessageReactionPolicy.IsValidEmojiInput("👍 ❤️", out _));
        Assert.False(MessageReactionPolicy.IsValidEmojiInput("   ", out _));

        // Add new reaction optimistically
        var (afterAdd, isAdd1, cap1) = MessageReactionPolicy.ApplyOptimisticToggle(null, "👍");
        Assert.True(isAdd1);
        Assert.False(cap1);
        Assert.Single(afterAdd);
        Assert.Equal(new MessageReactionSummary("👍", 1, ReactedByMe: true), afterAdd[0]);

        // Another user adds the same reaction via SSE -> viewer's ReactedByMe stays true
        var peerAdded = new MessageReactionsUpdatedPayload(
            MessageId: "msg-1",
            Scope: "channel",
            Emoji: "👍",
            Count: 2,
            Actor: "bob",
            Action: "added",
            UpdatedAt: "2027-01-02T12:01:00Z",
            ChannelId: "ch-1");
        IReadOnlyList<MessageReactionSummary> afterPeer = MessageReactionPolicy.ApplyServerReactionUpdate(afterAdd, peerAdded, "alice");
        Assert.Equal(new MessageReactionSummary("👍", 2, ReactedByMe: true), afterPeer[0]);

        // Local user toggles off -> count drops to 1 and ReactedByMe becomes false
        var (afterRemove, isAdd2, cap2) = MessageReactionPolicy.ApplyOptimisticToggle(afterPeer, "👍");
        Assert.False(isAdd2);
        Assert.False(cap2);
        Assert.Equal(new MessageReactionSummary("👍", 1, ReactedByMe: false), afterRemove[0]);

        // Count reaches 0 from server -> pill removed
        var clearedPayload = peerAdded with { Count = 0, Action = "removed" };
        IReadOnlyList<MessageReactionSummary> afterClear = MessageReactionPolicy.ApplyServerReactionUpdate(afterRemove, clearedPayload, "alice");
        Assert.Empty(afterClear);

        // 20 distinct emoji cap enforced when adding a 21st distinct emoji
        MessageReactionSummary[] full = Enumerable.Range(0, MessageReactionPolicy.MaxDistinctEmojis)
            .Select(i => new MessageReactionSummary($"e{i}", 1, false))
            .ToArray();
        var (_, _, limitHit) = MessageReactionPolicy.ApplyOptimisticToggle(full, "🔥");
        Assert.True(limitHit);
    }

    [Fact]
    public void TimelineDiffPlanner_DetectsReactionUpdatesOnImageOnlyMessages()
    {
        var ctx = new TimelineRenderContext(
            LocalIdentity: "alice",
            IsConnected: true,
            IsRightToLeft: false,
            IsDirectConversation: false);
        ChatMessage before = MakeMessage(
            id: "msg-img",
            sender: "bob",
            body: "",
            attachmentIds: ["att_0123456789abcdef0123456789abcdef"]);
        ChatMessage after = before with
        {
            Reactions = [new MessageReactionSummary("❤️", 1, ReactedByMe: true)],
        };

        IReadOnlyList<TimelineRowSnapshot> snapBefore = TimelineDiffPlanner.BuildSnapshots([before], ctx);
        IReadOnlyList<TimelineRowSnapshot> snapAfter = TimelineDiffPlanner.BuildSnapshots([after], ctx);

        TimelineDiffPlan plan = TimelineDiffPlanner.Plan(snapBefore, ctx, snapAfter, ctx);
        Assert.Equal(TimelineDiffKind.PatchInPlace, plan.Kind);
        Assert.Equal([0], plan.RebuildIndices);
    }

    // -------------------------------------------------------------------------
    // 4. Reduced Motion Animation Token Gating (#1059 / #1060)
    // -------------------------------------------------------------------------

    [Fact]
    public void UiMotionTokens_CoversAllSixCanonicalSpecsAndGatesReducedMotionDeterministically()
    {
        Assert.Equal(6, UiMotionTokens.AllSpecs.Count);
        Assert.Equal(
            Enum.GetValues<UiMotionTokenKind>().OrderBy(k => (int)k),
            UiMotionTokens.AllSpecs.Select(s => s.Kind).OrderBy(k => (int)k));

        // Exact Apple benchmark timings & damping ratios
        Assert.Equal(280, UiMotionTokens.FloatingControlAppearSpec.PeriodOrDurationMs);
        Assert.Equal(0.82f, UiMotionTokens.FloatingControlAppearSpec.DampingRatio);
        Assert.Equal(280, UiMotionTokens.BannerSlideSpec.PeriodOrDurationMs);
        Assert.Equal(0.86f, UiMotionTokens.BannerSlideSpec.DampingRatio);
        Assert.Equal(260, UiMotionTokens.BadgePopSpec.PeriodOrDurationMs);
        Assert.Equal(0.72f, UiMotionTokens.BadgePopSpec.DampingRatio);
        Assert.Equal(200, UiMotionTokens.InteractivePressSpec.PeriodOrDurationMs);
        Assert.Equal(0.86f, UiMotionTokens.InteractivePressSpec.DampingRatio);
        Assert.Equal(220, UiMotionTokens.SelectionHighlightSpec.PeriodOrDurationMs);
        Assert.Equal(180, UiMotionTokens.StateCrossfadeSpec.PeriodOrDurationMs);

        foreach (UiMotionTokenSpec spec in UiMotionTokens.AllSpecs)
        {
            Assert.InRange(spec.ReducedMotionCrossfadeMs, 100, 140);
            Assert.False(spec.AllowsSpatialDisplacementWhenReduced);

            ResolvedUiMotion normal = UiMotionTokens.Resolve(spec.Kind, animationsEnabled: true);
            Assert.True(normal.AnimationsEnabled);
            Assert.False(normal.IsInstant);
            Assert.True(normal.DurationMs > 0);
            Assert.True(normal.AllowsSpatialDisplacement);

            ResolvedUiMotion reduced = UiMotionTokens.Resolve(spec.Kind, animationsEnabled: false);
            Assert.False(reduced.AnimationsEnabled);
            Assert.True(reduced.IsInstant);
            Assert.Equal(0, reduced.DurationMs);
            Assert.False(reduced.IsSpring);
            Assert.False(reduced.AllowsSpatialDisplacement);
        }

        // Spatial constants under normal vs. Reduced Motion
        Assert.Equal(0.85, UiMotionTokens.GetFloatingControlEntryScale(animationsEnabled: true), precision: 6);
        Assert.Equal(1.0, UiMotionTokens.GetFloatingControlEntryScale(animationsEnabled: false), precision: 6);
        Assert.Equal(8.0, UiMotionTokens.GetFloatingControlEntryOffsetY(animationsEnabled: true), precision: 6);
        Assert.Equal(0.0, UiMotionTokens.GetFloatingControlEntryOffsetY(animationsEnabled: false), precision: 6);
        Assert.Equal(0.88, UiMotionTokens.GetAttachmentTileEntryScale(animationsEnabled: true), precision: 6);
        Assert.Equal(1.0, UiMotionTokens.GetAttachmentTileEntryScale(animationsEnabled: false), precision: 6);
        Assert.Equal(0.90, UiMotionTokens.GetTypingIndicatorEntryScale(animationsEnabled: true), precision: 6);
        Assert.Equal(1.0, UiMotionTokens.GetTypingIndicatorEntryScale(animationsEnabled: false), precision: 6);
        Assert.Equal(0.82, UiMotionTokens.GetToolbarControlEntryScale(animationsEnabled: true), precision: 6);
        Assert.Equal(1.0, UiMotionTokens.GetToolbarControlEntryScale(animationsEnabled: false), precision: 6);
        Assert.Equal(0.94, UiMotionTokens.GetPressScale(isPressed: true, animationsEnabled: true), precision: 6);
        Assert.Equal(1.0, UiMotionTokens.GetPressScale(isPressed: true, animationsEnabled: false), precision: 6);
        Assert.Equal(1.0, UiMotionTokens.GetPressScale(isPressed: false, animationsEnabled: true), precision: 6);
        Assert.Equal(-8.0, UiMotionTokens.GetBannerSlideOffsetY(BannerSlideEdge.Top, animationsEnabled: true), precision: 6);
        Assert.Equal(8.0, UiMotionTokens.GetBannerSlideOffsetY(BannerSlideEdge.Bottom, animationsEnabled: true), precision: 6);
        Assert.Equal(0.0, UiMotionTokens.GetBannerSlideOffsetY(BannerSlideEdge.Top, animationsEnabled: false), precision: 6);
        Assert.Equal(0.0, UiMotionTokens.GetBannerSlideOffsetY(BannerSlideEdge.Bottom, animationsEnabled: false), precision: 6);
        Assert.Equal(0.0, UiMotionTokens.GetDisclosureChevronDegrees(isExpanded: false), precision: 6);
        Assert.Equal(90.0, UiMotionTokens.GetDisclosureChevronDegrees(isExpanded: true), precision: 6);
    }

    [Fact]
    public void ProtocolModels_DeserializeMessageReactionsAndManageMessagesPermission()
    {
        const string messageJson = """
        {
          "id": "msg-42",
          "seq": 42,
          "client_msg_id": "c-42",
          "scope": "channel",
          "channel_id": "ch-1",
          "sender_identity": "bob",
          "body": "",
          "format": "plain",
          "created_at": "2027-01-02T12:00:00Z",
          "reply_to_id": "msg-10",
          "attachment_ids": ["att_0123456789abcdef0123456789abcdef"],
          "reactions": [
            { "emoji": "👍", "count": 3, "reacted_by_me": true },
            { "emoji": "🎉", "count": 1, "reacted_by_me": false }
          ]
        }
        """;

        MessageDto? dto = JsonSerializer.Deserialize<MessageDto>(messageJson);
        Assert.NotNull(dto);
        Assert.Equal("msg-10", dto!.ReplyToId);
        Assert.NotNull(dto.Reactions);
        Assert.Equal(2, dto.Reactions!.Count);
        Assert.Equal("👍", dto.Reactions[0].Emoji);
        Assert.Equal(3, dto.Reactions[0].Count);
        Assert.True(dto.Reactions[0].ReactedByMe);

        const string permJson = """{ "enter": true, "manage_messages": true }""";
        EffectivePermissions? perms = JsonSerializer.Deserialize<EffectivePermissions>(permJson);
        Assert.NotNull(perms);
        Assert.True(perms!.ManageMessages);
    }
}
