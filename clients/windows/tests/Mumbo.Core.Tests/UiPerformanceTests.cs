using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class UiPerformanceTests
{
    private static readonly DateTimeOffset BaseTime = new(2026, 12, 26, 10, 0, 0, TimeSpan.Zero);

    private static ChatMessage Msg(
        string id,
        string sender,
        int offsetSeconds,
        string body = "hello",
        bool isSystem = false,
        IReadOnlyList<string>? attachmentIds = null,
        long? seq = null,
        string channelId = "ch-1",
        bool isDirectMessage = false) =>
        new(
            Id: id,
            ChannelId: channelId,
            SenderIdentity: sender,
            SenderDisplayName: sender,
            Body: body,
            SentAt: BaseTime.AddSeconds(offsetSeconds),
            IsSystem: isSystem,
            Seq: seq,
            AttachmentIds: attachmentIds,
            IsDirectMessage: isDirectMessage);

    private static readonly TimelineRenderContext DefaultCtx = new(
        LocalIdentity: "me",
        IsConnected: true,
        IsRightToLeft: false,
        IsDirectConversation: false);

    private sealed class StubVoiceTransport : IVoiceTransport
    {
        public VoiceConnectionState ConnectionState { get; set; } = VoiceConnectionState.Disconnected;
        public string? ActiveChannelId { get; set; }
        public string? ActiveRoomName { get; set; }
        public bool IsMuted { get; set; }
        public bool IsDeafened { get; set; }
        public bool IsTransmitting { get; set; }
        public IReadOnlyList<ParticipantState> Participants { get; set; } = [];

        private event EventHandler? _stateChanged;
        public event EventHandler? StateChanged
        {
            add => _stateChanged += value;
            remove => _stateChanged -= value;
        }

        public void RaiseStateChanged() => _stateChanged?.Invoke(this, EventArgs.Empty);

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task DisconnectAsync(CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default) => Task.CompletedTask;
    }

    // -------------------------------------------------------------------------
    // TimelineDiffPlanner
    // -------------------------------------------------------------------------

    [Fact]
    public void TimelineDiffPlanner_EmptyAndIdenticalTimelines_ReturnNoOpOrResetAppropriately()
    {
        IReadOnlyList<TimelineRowSnapshot> empty = TimelineDiffPlanner.BuildSnapshots([], DefaultCtx);
        TimelineDiffPlan emptyToEmpty = TimelineDiffPlanner.Plan(empty, DefaultCtx, empty, DefaultCtx);
        Assert.Equal(TimelineDiffKind.NoOp, emptyToEmpty.Kind);

        IReadOnlyList<TimelineRowSnapshot> one = TimelineDiffPlanner.BuildSnapshots([Msg("m1", "alice", 0)], DefaultCtx);
        Assert.Equal(TimelineDiffKind.Reset, TimelineDiffPlanner.Plan(empty, DefaultCtx, one, DefaultCtx).Kind);
        Assert.Equal(TimelineDiffKind.Reset, TimelineDiffPlanner.Plan(one, DefaultCtx, empty, DefaultCtx).Kind);
        Assert.Equal(TimelineDiffKind.NoOp, TimelineDiffPlanner.Plan(one, DefaultCtx, one, DefaultCtx).Kind);
    }

    [Fact]
    public void TimelineDiffPlanner_AppendFromDifferentSender_LeavesAllEarlierRowsUntouched()
    {
        List<ChatMessage> before =
        [
            Msg("m1", "alice", 0, "first"),
            Msg("m2", "bob", 30, "second"),
        ];
        List<ChatMessage> after = [.. before, Msg("m3", "carol", 60, "third")];

        var snapBefore = TimelineDiffPlanner.BuildSnapshots(before, DefaultCtx);
        var snapAfter = TimelineDiffPlanner.BuildSnapshots(after, DefaultCtx);
        TimelineDiffPlan plan = TimelineDiffPlanner.Plan(snapBefore, DefaultCtx, snapAfter, DefaultCtx);

        Assert.Equal(TimelineDiffKind.AppendTail, plan.Kind);
        Assert.Equal(2, plan.AppendStartIndex);
        Assert.Empty(plan.RebuildIndices);
        Assert.Empty(plan.PatchDeliveryIndices);
    }

    [Fact]
    public void TimelineDiffPlanner_AppendSameSenderWithinGroupWindow_RebuildsOnlyPreviousTail()
    {
        List<ChatMessage> before =
        [
            Msg("m1", "bob", 0, "earlier"),
            Msg("m2", "alice", 30, "first from alice"),
        ];
        List<ChatMessage> after = [.. before, Msg("m3", "alice", 60, "second from alice")];

        var snapBefore = TimelineDiffPlanner.BuildSnapshots(before, DefaultCtx);
        var snapAfter = TimelineDiffPlanner.BuildSnapshots(after, DefaultCtx);
        TimelineDiffPlan plan = TimelineDiffPlanner.Plan(snapBefore, DefaultCtx, snapAfter, DefaultCtx);

        Assert.Equal(TimelineDiffKind.AppendTail, plan.Kind);
        Assert.Equal(2, plan.AppendStartIndex);
        Assert.Equal([1], plan.RebuildIndices);
        Assert.Equal(BubbleGroupPosition.Single, snapBefore[1].Position);
        Assert.Equal(BubbleGroupPosition.First, snapAfter[1].Position);
        Assert.Equal(BubbleGroupPosition.Last, snapAfter[2].Position);
    }

    [Fact]
    public void TimelineDiffPlanner_AppendLocalOutgoing_UpdatesOnlyPreviousOutgoingTail()
    {
        List<ChatMessage> before =
        [
            Msg("m1", "alice", 0, "hi"),
            Msg("m2", "me", 10, "first reply"),
            Msg("m3", "alice", 20, "cool"),
        ];
        List<ChatMessage> after = [.. before, Msg("m4", "me", 30, "second reply")];

        var snapBefore = TimelineDiffPlanner.BuildSnapshots(before, DefaultCtx);
        var snapAfter = TimelineDiffPlanner.BuildSnapshots(after, DefaultCtx);
        TimelineDiffPlan plan = TimelineDiffPlanner.Plan(snapBefore, DefaultCtx, snapAfter, DefaultCtx);

        Assert.Equal(TimelineDiffKind.AppendTail, plan.Kind);
        Assert.Equal(3, plan.AppendStartIndex);
        Assert.Empty(plan.RebuildIndices);
        // Only m2 loses the "Delivered" caption; m1 and m3 stay completely untouched.
        Assert.Equal([1], plan.PatchDeliveryIndices);
        Assert.True(snapBefore[1].ShowDeliveredCaption);
        Assert.False(snapAfter[1].ShowDeliveredCaption);
        Assert.True(snapAfter[3].ShowDeliveredCaption);
    }

    [Fact]
    public void TimelineDiffPlanner_DeliveryStatePatch_TargetsOnlySingleRowInPlace()
    {
        var messages = Enumerable.Range(0, 20)
            .Select(i => Msg($"m{i}", i % 2 == 0 ? "alice" : "me", i * 10, $"msg {i}"))
            .ToList();

        var sent = TimelineDiffPlanner.BuildSnapshots(messages, DefaultCtx);
        var failed = TimelineDiffPlanner.BuildSnapshots(
            messages,
            DefaultCtx,
            new Dictionary<string, MessageDeliveryOverride>(StringComparer.Ordinal)
            {
                ["m19"] = new(ChatMessageDeliveryState.Failed, "Network timeout"),
            });

        TimelineDiffPlan plan = TimelineDiffPlanner.Plan(sent, DefaultCtx, failed, DefaultCtx);
        Assert.Equal(TimelineDiffKind.PatchInPlace, plan.Kind);
        Assert.Empty(plan.RebuildIndices);
        Assert.Equal([19], plan.PatchDeliveryIndices);
    }

    [Fact]
    public void TimelineDiffPlanner_SingleMiddleInsertAndRemove_EmitTargetedSplice()
    {
        List<ChatMessage> initial =
        [
            Msg("m1", "alice", 0, "a"),
            Msg("m3", "alice", 60, "c"),
            Msg("m4", "bob", 120, "d"),
        ];
        List<ChatMessage> inserted =
        [
            Msg("m1", "alice", 0, "a"),
            Msg("m2", "alice", 30, "b"),
            Msg("m3", "alice", 60, "c"),
            Msg("m4", "bob", 120, "d"),
        ];

        var snapInitial = TimelineDiffPlanner.BuildSnapshots(initial, DefaultCtx);
        var snapInserted = TimelineDiffPlanner.BuildSnapshots(inserted, DefaultCtx);

        TimelineDiffPlan insertPlan = TimelineDiffPlanner.Plan(snapInitial, DefaultCtx, snapInserted, DefaultCtx);
        Assert.Equal(TimelineDiffKind.TargetedSplice, insertPlan.Kind);
        Assert.True(insertPlan.SpliceIsInsert);
        Assert.Equal(1, insertPlan.SpliceIndex);
        // m1 stayed First; m3 changed from Last -> Last (still preceded by alice, followed by bob); m4 untouched.
        Assert.Empty(insertPlan.RebuildIndices);

        TimelineDiffPlan removePlan = TimelineDiffPlanner.Plan(snapInserted, DefaultCtx, snapInitial, DefaultCtx);
        Assert.Equal(TimelineDiffKind.TargetedSplice, removePlan.Kind);
        Assert.False(removePlan.SpliceIsInsert);
        Assert.Equal(1, removePlan.SpliceIndex);
        Assert.Empty(removePlan.RebuildIndices);
    }

    [Fact]
    public void TimelineDiffPlanner_LayoutContextChange_ReturnsReset()
    {
        var messages = new[] { Msg("m1", "alice", 0, "hi") };
        var snap = TimelineDiffPlanner.BuildSnapshots(messages, DefaultCtx);

        Assert.Equal(
            TimelineDiffKind.Reset,
            TimelineDiffPlanner.Plan(snap, DefaultCtx, snap, DefaultCtx with { IsConnected = false }).Kind);
        Assert.Equal(
            TimelineDiffKind.Reset,
            TimelineDiffPlanner.Plan(snap, DefaultCtx, snap, DefaultCtx with { IsRightToLeft = true }).Kind);
        Assert.Equal(
            TimelineDiffKind.Reset,
            TimelineDiffPlanner.Plan(snap, DefaultCtx, snap, DefaultCtx with { LocalIdentity = "other" }).Kind);
        Assert.Equal(
            TimelineDiffKind.Reset,
            TimelineDiffPlanner.Plan(snap, DefaultCtx, snap, DefaultCtx with { IsDirectConversation = true }).Kind);
    }

    [Fact]
    public void TimelineDiffPlanner_LargeContentRewrite_ReturnsReset()
    {
        var before = Enumerable.Range(0, 20)
            .Select(i => Msg($"m{i}", "alice", i * 5, $"old-{i}"))
            .ToList();
        var after = Enumerable.Range(0, 20)
            .Select(i => Msg($"m{i}", "alice", i * 5, i < 10 ? $"new-{i}" : $"old-{i}"))
            .ToList();

        TimelineDiffPlan plan = TimelineDiffPlanner.Plan(
            TimelineDiffPlanner.BuildSnapshots(before, DefaultCtx),
            DefaultCtx,
            TimelineDiffPlanner.BuildSnapshots(after, DefaultCtx),
            DefaultCtx);

        Assert.Equal(TimelineDiffKind.Reset, plan.Kind);
    }

    [Fact]
    public void TimelineDiffPlanner_ShowSenderHeader_MatchesVisibilityMatrix()
    {
        List<ChatMessage> channelMessages =
        [
            Msg("m1", "alice", 0, "peer first"),
            Msg("m2", "alice", 30, "peer second"),
            Msg("m3", "me", 60, "self channel"),
            Msg("m4", "me", 90, "inline pm outgoing", isDirectMessage: true),
            Msg("m5", "alice", 120, "inline pm incoming", isDirectMessage: true),
            Msg("sys", "system", 150, "joined", isSystem: true),
        ];

        var channelSnapshots = TimelineDiffPlanner.BuildSnapshots(channelMessages, DefaultCtx);
        Assert.True(channelSnapshots[0].ShowSenderHeader);
        Assert.False(channelSnapshots[1].ShowSenderHeader);
        Assert.False(channelSnapshots[2].ShowSenderHeader);
        Assert.True(channelSnapshots[3].ShowSenderHeader);
        Assert.True(channelSnapshots[4].ShowSenderHeader);
        Assert.False(channelSnapshots[5].ShowSenderHeader);

        TimelineRenderContext dmCtx = DefaultCtx with { IsDirectConversation = true };
        List<ChatMessage> dmMessages =
        [
            Msg("d1", "alice", 0, "dm peer first", channelId: "dm-alice", isDirectMessage: true),
            Msg("d2", "alice", 30, "dm peer second", channelId: "dm-alice", isDirectMessage: true),
            Msg("d3", "me", 60, "dm self outgoing", channelId: "dm-alice", isDirectMessage: true),
        ];

        var dmSnapshots = TimelineDiffPlanner.BuildSnapshots(dmMessages, dmCtx);
        Assert.True(dmSnapshots[0].ShowSenderHeader);
        Assert.False(dmSnapshots[1].ShowSenderHeader);
        Assert.False(dmSnapshots[2].ShowSenderHeader);
    }

    [Fact]
    public void TimelineDiffPlanner_ContentSignature_DifferentiatesDirectMessageAndChannelId()
    {
        ChatMessage baseMsg = Msg("m1", "alice", 0, "hi", channelId: "ch-1", isDirectMessage: false);
        ChatMessage pmMsg = baseMsg with { IsDirectMessage = true };
        ChatMessage otherChannelMsg = baseMsg with { ChannelId = "ch-2" };

        var baseSnap = TimelineDiffPlanner.BuildSnapshots([baseMsg], DefaultCtx);
        var pmSnap = TimelineDiffPlanner.BuildSnapshots([pmMsg], DefaultCtx);
        var otherChannelSnap = TimelineDiffPlanner.BuildSnapshots([otherChannelMsg], DefaultCtx);

        Assert.NotEqual(baseSnap[0].ContentSignature, pmSnap[0].ContentSignature);
        Assert.NotEqual(baseSnap[0].ContentSignature, otherChannelSnap[0].ContentSignature);

        TimelineDiffPlan pmPlan = TimelineDiffPlanner.Plan(baseSnap, DefaultCtx, pmSnap, DefaultCtx);
        Assert.Equal(TimelineDiffKind.PatchInPlace, pmPlan.Kind);
        Assert.Equal([0], pmPlan.RebuildIndices);

        TimelineDiffPlan chPlan = TimelineDiffPlanner.Plan(baseSnap, DefaultCtx, otherChannelSnap, DefaultCtx);
        Assert.Equal(TimelineDiffKind.PatchInPlace, chPlan.Kind);
        Assert.Equal([0], chPlan.RebuildIndices);
    }

    // -------------------------------------------------------------------------
    // BoundedImageLruCache & DecodedImageBudget
    // -------------------------------------------------------------------------

    [Fact]
    public void BoundedImageLruCache_EvictsLeastRecentlyUsedByEntryCap()
    {
        var evicted = new List<string>();
        var cache = new BoundedImageLruCache<string>(
            maxEntries: 2,
            maxEstimatedBytes: 1024,
            onEvict: (key, _) => evicted.Add(key));

        long gen = cache.CurrentGeneration;
        Assert.True(cache.Set("a", "va", 100, gen));
        Assert.True(cache.Set("b", "vb", 100, gen));
        Assert.True(cache.TryGet("a", out string? gotA));
        Assert.Equal("va", gotA);

        // Adding "c" must evict "b" (LRU), keeping "a" (MRU) and "c".
        Assert.True(cache.Set("c", "vc", 100, gen));
        Assert.Equal(["b"], evicted);
        Assert.False(cache.TryGet("b", out _));
        Assert.True(cache.TryGet("a", out _));
        Assert.True(cache.TryGet("c", out _));
        Assert.Equal(2, cache.Count);
        Assert.Equal(200, cache.CurrentEstimatedBytes);
    }

    [Fact]
    public void BoundedImageLruCache_EvictsByByteBudgetAndRejectsOversizedEntry()
    {
        var cache = new BoundedImageLruCache<string>(maxEntries: 10, maxEstimatedBytes: 250);
        long gen = cache.CurrentGeneration;

        Assert.True(cache.Set("a", "va", 100, gen));
        Assert.True(cache.Set("b", "vb", 100, gen));
        Assert.False(cache.Set("huge", "vh", 251, gen));
        Assert.Equal(2, cache.Count);
        Assert.Equal(200, cache.CurrentEstimatedBytes);

        // Inserting a 120-byte item requires evicting "a" (200 + 120 > 250, 100 + 120 <= 250).
        Assert.True(cache.Set("c", "vc", 120, gen));
        Assert.False(cache.TryGet("a", out _));
        Assert.True(cache.TryGet("b", out _));
        Assert.True(cache.TryGet("c", out _));
        Assert.Equal(220, cache.CurrentEstimatedBytes);
    }

    [Fact]
    public void BoundedImageLruCache_ClearAndInvalidateScope_BumpGenerationAndRejectStaleWrites()
    {
        var evicted = new List<string>();
        var cache = new BoundedImageLruCache<string>(
            maxEntries: 10,
            maxEstimatedBytes: 1000,
            onEvict: (key, _) => evicted.Add(key));

        long gen1 = cache.CurrentGeneration;
        Assert.True(cache.Set("thumb:1", "t1", 50, gen1));
        Assert.True(cache.Set("av:alice", "a1", 50, gen1));

        int removed = cache.InvalidateScope("thumb:");
        Assert.Equal(1, removed);
        Assert.True(cache.CurrentGeneration > gen1);
        // Stale async decode captured at gen1 must be rejected.
        Assert.False(cache.Set("thumb:stale", "ts", 50, gen1));
        Assert.False(cache.TryGet("thumb:stale", out _));
        Assert.True(cache.TryGet("av:alice", out _));

        long gen2 = cache.CurrentGeneration;
        Assert.True(cache.Set("thumb:fresh", "tf", 50, gen2));
        cache.Clear();
        Assert.True(cache.CurrentGeneration > gen2);
        Assert.Equal(0, cache.Count);
        Assert.Equal(0, cache.CurrentEstimatedBytes);
        Assert.False(cache.Set("av:stale", "as", 50, gen2));
        Assert.Contains("thumb:1", evicted);
        Assert.Contains("av:alice", evicted);
        Assert.Contains("thumb:fresh", evicted);
    }

    [Fact]
    public void DecodedImageBudget_KeysAndEstimateAreDeterministicAndSafe()
    {
        Assert.Equal(64L * 1024L, DecodedImageBudget.EstimateDecodedBytes(0, 0));
        Assert.Equal(64L * 1024L, DecodedImageBudget.EstimateDecodedBytes(-10, 20));
        Assert.Equal(44L * 44L * 4L, DecodedImageBudget.EstimateDecodedBytes(44, 44));
        Assert.True(DecodedImageBudget.EstimateDecodedBytes(int.MaxValue, int.MaxValue) > 0);

        Assert.Equal(
            DecodedImageBudget.BuildAvatarKey("alice", "e1", 44, 44),
            DecodedImageBudget.BuildAvatarKey("alice", "e1", 44, 44));
        Assert.NotEqual(
            DecodedImageBudget.BuildAvatarKey("alice", "e1", 44, 44),
            DecodedImageBudget.BuildAvatarKey("alice", "e2", 44, 44));
        Assert.NotEqual(
            DecodedImageBudget.BuildSizedKey("thumb:1", 280, 0),
            DecodedImageBudget.BuildSizedKey("thumb:1", 560, 0));

        byte[] b1 = [1, 2, 3, 4];
        byte[] b2 = [1, 2, 3, 5];
        Assert.Equal(
            DecodedImageBudget.BuildContentKey("chav", b1, 44, 44),
            DecodedImageBudget.BuildContentKey("chav", b1, 44, 44));
        Assert.NotEqual(
            DecodedImageBudget.BuildContentKey("chav", b1, 44, 44),
            DecodedImageBudget.BuildContentKey("chav", b2, 44, 44));
    }

    // -------------------------------------------------------------------------
    // SessionPropertyRouter & MumboSessionStore Structural Revisions
    // -------------------------------------------------------------------------

    [Theory]
    [InlineData(nameof(MumboSessionStore.LocalAudioLevel), SessionPropertyRoute.MeterLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.LocalInputMonitorLevel), SessionPropertyRoute.MeterLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.LocalInputMonitorDbfs), SessionPropertyRoute.MeterLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.VadLowerThreshold), SessionPropertyRoute.MeterLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.VadUpperThreshold), SessionPropertyRoute.MeterLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.LocalMicPreviewLevel), SessionPropertyRoute.MeterLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.IsLocalMicPreviewActive), SessionPropertyRoute.MeterLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.IsLocalSpeaking), SessionPropertyRoute.SpeakingLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.LatencyMs), SessionPropertyRoute.LatencyLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.ActiveLatencyTier), SessionPropertyRoute.LatencyLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.Participants), SessionPropertyRoute.ParticipantsDelta, false)]
    [InlineData(nameof(MumboSessionStore.ParticipantsByChannel), SessionPropertyRoute.ParticipantsByChannelDelta, false)]
    [InlineData("ChatMessages", SessionPropertyRoute.ChatMessages, false)]
    [InlineData("ReadReceipts", SessionPropertyRoute.ReadReceipts, false)]
    [InlineData("TypingIndicators", SessionPropertyRoute.TypingIndicators, false)]
    [InlineData(nameof(MumboSessionStore.InputDevices), SessionPropertyRoute.AudioDeviceSync, false)]
    [InlineData(nameof(MumboSessionStore.SelectedOutputDeviceId), SessionPropertyRoute.AudioDeviceSync, false)]
    [InlineData(nameof(MumboSessionStore.ChannelSwitchStatus), SessionPropertyRoute.SwitchTransitionLeafOnly, true)]
    [InlineData(nameof(MumboSessionStore.SwitchPhase), SessionPropertyRoute.FullUi, false)]
    [InlineData(nameof(MumboSessionStore.VoiceState), SessionPropertyRoute.FullUi, false)]
    [InlineData(nameof(MumboSessionStore.IsMuted), SessionPropertyRoute.FullUi, false)]
    [InlineData(nameof(MumboSessionStore.Channels), SessionPropertyRoute.FullUi, false)]
    public void SessionPropertyRouter_ClassifiesLeafVsFullProperties(
        string propertyName,
        SessionPropertyRoute expectedRoute,
        bool expectedLeafOnly)
    {
        Assert.Equal(expectedRoute, SessionPropertyRouter.Classify(propertyName));
        Assert.Equal(expectedLeafOnly, SessionPropertyRouter.IsLeafOnlyProperty(propertyName));
    }

    [Fact]
    public void SessionPropertyRouter_IgnoresSpeakingAndAudioLevelInStructuralEquality()
    {
        ParticipantState p1 = new("alice", "Alice", IsSpeaking: false, IsMuted: false, IsDeafened: false, IsLocal: false, AudioLevel: 0.0f);
        ParticipantState p1Speaking = p1 with { IsSpeaking = true, AudioLevel = 0.72f };
        ParticipantState p1Muted = p1 with { IsMuted = true };
        ParticipantState p1Renamed = p1 with { DisplayName = "Alice Cooper" };

        Assert.True(SessionPropertyRouter.ParticipantListsStructurallyEqual([p1], [p1Speaking]));
        Assert.False(SessionPropertyRouter.ParticipantListsStructurallyEqual([p1], [p1Muted]));
        Assert.False(SessionPropertyRouter.ParticipantListsStructurallyEqual([p1], [p1Renamed]));
        Assert.False(SessionPropertyRouter.ParticipantListsStructurallyEqual([p1], []));

        var d1 = new Dictionary<string, IReadOnlyList<ParticipantState>> { ["ch-1"] = [p1] };
        var d1Speaking = new Dictionary<string, IReadOnlyList<ParticipantState>> { ["ch-1"] = [p1Speaking] };
        var d1Muted = new Dictionary<string, IReadOnlyList<ParticipantState>> { ["ch-1"] = [p1Muted] };

        Assert.True(SessionPropertyRouter.ParticipantDictionariesStructurallyEqual(d1, d1Speaking));
        Assert.False(SessionPropertyRouter.ParticipantDictionariesStructurallyEqual(d1, d1Muted));
    }

    [Fact]
    public void MumboSessionStore_SpeakingOnlyDelta_PreservesPropertyChangedWithoutBumpingStructuralRevision()
    {
        var transport = new StubVoiceTransport
        {
            ConnectionState = VoiceConnectionState.Connected,
            ActiveChannelId = "ch-1",
            IsTransmitting = true,
            Participants =
            [
                new("me", "Me", IsSpeaking: false, IsMuted: false, IsDeafened: false, IsLocal: true),
                new("bob", "Bob", IsSpeaking: false, IsMuted: false, IsDeafened: false, IsLocal: false),
            ],
        };
        using var session = new MumboSessionStore(transport);
        var changed = new List<string?>();
        session.PropertyChanged += (_, e) => changed.Add(e.PropertyName);

        // Initial snapshot: structural join bumps both revisions.
        transport.RaiseStateChanged();
        int baseParticipantsRev = session.ParticipantsStructuralRevision;
        int baseByChannelRev = session.ParticipantsByChannelStructuralRevision;
        Assert.True(baseParticipantsRev > 0);
        Assert.True(baseByChannelRev > 0);

        changed.Clear();

        // Speaking-only flip on remote participant: PropertyChanged MUST still fire,
        // while structural revisions MUST remain unchanged so MainWindow takes the leaf speaking path.
        transport.Participants =
        [
            new("me", "Me", IsSpeaking: false, IsMuted: false, IsDeafened: false, IsLocal: true),
            new("bob", "Bob", IsSpeaking: true, IsMuted: false, IsDeafened: false, IsLocal: false, AudioLevel: 0.65f),
        ];
        transport.RaiseStateChanged();
        Assert.Contains(nameof(MumboSessionStore.Participants), changed);
        Assert.Contains(nameof(MumboSessionStore.ParticipantsByChannel), changed);
        Assert.Equal(baseParticipantsRev, session.ParticipantsStructuralRevision);
        Assert.Equal(baseByChannelRev, session.ParticipantsByChannelStructuralRevision);

        changed.Clear();

        // Local capture VAD level flip must also stay strictly non-structural.
        session.ReportLocalCaptureLevel(0.85f, deltaMs: 50);
        Assert.Contains(nameof(MumboSessionStore.IsLocalSpeaking), changed);
        Assert.Equal(baseByChannelRev, session.ParticipantsByChannelStructuralRevision);

        // Mute state change IS structural and must bump revisions.
        transport.Participants =
        [
            new("me", "Me", IsSpeaking: false, IsMuted: false, IsDeafened: false, IsLocal: true),
            new("bob", "Bob", IsSpeaking: false, IsMuted: true, IsDeafened: false, IsLocal: false),
        ];
        transport.RaiseStateChanged();
        Assert.Equal(baseParticipantsRev + 1, session.ParticipantsStructuralRevision);
        Assert.Equal(baseByChannelRev + 1, session.ParticipantsByChannelStructuralRevision);
    }
}
