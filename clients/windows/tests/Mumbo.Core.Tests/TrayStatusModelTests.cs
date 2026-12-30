using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class TrayStatusModelTests
{
    [Fact]
    public void ResolveStatus_DisconnectedOverridesAllOtherFlags()
    {
        var input = new TrayStatusInput(
            IsConnected: false,
            IsVoiceConnected: true,
            IsMuted: true,
            IsServerMuted: true,
            IsDeafened: true,
            IsServerDeafened: true,
            IsLocalSpeaking: true,
            ServerName: "Mumbo",
            ActiveChannelName: "General");

        Assert.Equal(TrayVoiceStatus.Disconnected, TrayStatusReducer.ResolveStatus(in input));
        Assert.False(TrayStatusReducer.CanLocalSpeak(in input));
    }

    [Fact]
    public void ResolveStatus_EnforcesCanonicalPrecedenceForLocalAndServerFlags()
    {
        // Idle when connected and silent (or connected to lobby without voice).
        var idle = new TrayStatusInput(IsConnected: true, IsVoiceConnected: true);
        Assert.Equal(TrayVoiceStatus.Idle, TrayStatusReducer.ResolveStatus(in idle));
        Assert.True(TrayStatusReducer.CanLocalSpeak(in idle));

        var lobbySpeakingIgnored = new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: false,
            IsLocalSpeaking: true);
        Assert.Equal(TrayVoiceStatus.Idle, TrayStatusReducer.ResolveStatus(in lobbySpeakingIgnored));
        Assert.False(TrayStatusReducer.CanLocalSpeak(in lobbySpeakingIgnored));

        // Talking when online, in voice, speaking, and unsuppressed.
        var talking = new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            IsLocalSpeaking: true);
        Assert.Equal(TrayVoiceStatus.Talking, TrayStatusReducer.ResolveStatus(in talking));

        // Local mute and server mute both override Talking.
        var localMuted = talking with { IsMuted = true };
        Assert.Equal(TrayVoiceStatus.Muted, TrayStatusReducer.ResolveStatus(in localMuted));
        Assert.False(TrayStatusReducer.CanLocalSpeak(in localMuted));

        var serverMuted = talking with { IsServerMuted = true };
        Assert.Equal(TrayVoiceStatus.Muted, TrayStatusReducer.ResolveStatus(in serverMuted));
        Assert.False(TrayStatusReducer.CanLocalSpeak(in serverMuted));

        // Local deafen and server deafen both override Muted and Talking.
        var localDeafened = localMuted with { IsDeafened = true };
        Assert.Equal(TrayVoiceStatus.Deafened, TrayStatusReducer.ResolveStatus(in localDeafened));
        Assert.False(TrayStatusReducer.CanLocalSpeak(in localDeafened));

        var serverDeafened = serverMuted with { IsServerDeafened = true };
        Assert.Equal(TrayVoiceStatus.Deafened, TrayStatusReducer.ResolveStatus(in serverDeafened));
        Assert.False(TrayStatusReducer.CanLocalSpeak(in serverDeafened));
    }

    [Fact]
    public void DesignTokens_MatchAppleTraySpeakingIndicatorReference()
    {
        Assert.Equal("#34C759", TrayStatusReducer.TalkingRgbHex);
        Assert.Equal("#FF9500", TrayStatusReducer.MutedRgbHex);
        Assert.Equal("#FF3B30", TrayStatusReducer.DeafenedRgbHex);
        Assert.Equal(0.45f, TrayStatusReducer.DisconnectedAlpha, precision: 3);

        Assert.Equal(TrayIconBadge.None, TrayStatusReducer.ResolveBadge(TrayVoiceStatus.Disconnected));
        Assert.Equal(TrayIconBadge.None, TrayStatusReducer.ResolveBadge(TrayVoiceStatus.Idle));
        Assert.Equal(TrayIconBadge.None, TrayStatusReducer.ResolveBadge(TrayVoiceStatus.Talking));
        Assert.Equal(TrayIconBadge.Muted, TrayStatusReducer.ResolveBadge(TrayVoiceStatus.Muted));
        Assert.Equal(TrayIconBadge.Deafened, TrayStatusReducer.ResolveBadge(TrayVoiceStatus.Deafened));

        Assert.Null(TrayStatusReducer.ResolveSemanticHexColor(TrayVoiceStatus.Idle));
        Assert.Null(TrayStatusReducer.ResolveSemanticHexColor(TrayVoiceStatus.Disconnected));
        Assert.Equal("#34C759", TrayStatusReducer.ResolveSemanticHexColor(TrayVoiceStatus.Talking));
        Assert.Equal("#FF9500", TrayStatusReducer.ResolveSemanticHexColor(TrayVoiceStatus.Muted));
        Assert.Equal("#FF3B30", TrayStatusReducer.ResolveSemanticHexColor(TrayVoiceStatus.Deafened));

        Assert.Equal("Mumbo — Disconnected", TrayStatusReducer.GetAccessibilityLabel(TrayVoiceStatus.Disconnected));
        Assert.Equal("Mumbo — Connected", TrayStatusReducer.GetAccessibilityLabel(TrayVoiceStatus.Idle));
        Assert.Equal("Mumbo — Talking", TrayStatusReducer.GetAccessibilityLabel(TrayVoiceStatus.Talking));
        Assert.Equal("Mumbo — Muted", TrayStatusReducer.GetAccessibilityLabel(TrayVoiceStatus.Muted));
        Assert.Equal("Mumbo — Deafened", TrayStatusReducer.GetAccessibilityLabel(TrayVoiceStatus.Deafened));
    }

    [Fact]
    public void BuildSnapshot_ProducesExpectedLabelsAndEnabledFlagsAcrossStates()
    {
        var disconnected = TrayStatusReducer.BuildSnapshot(new TrayStatusInput(IsConnected: false));
        Assert.Equal(TrayVoiceStatus.Disconnected, disconnected.Status);
        Assert.Equal("Disconnected", disconnected.StatusHeader);
        Assert.Equal("Mumbo — Disconnected", disconnected.Tooltip);
        Assert.Equal("Show Mumbo", disconnected.ShowItem.Label);
        Assert.True(disconnected.ShowItem.IsEnabled);
        Assert.Equal("Mute", disconnected.MuteItem.Label);
        Assert.False(disconnected.MuteItem.IsEnabled);
        Assert.Equal("Deafen", disconnected.DeafenItem.Label);
        Assert.False(disconnected.DeafenItem.IsEnabled);
        Assert.Equal("Leave Channel", disconnected.LeaveChannelItem.Label);
        Assert.False(disconnected.LeaveChannelItem.IsEnabled);
        Assert.Equal("Disconnect", disconnected.DisconnectItem.Label);
        Assert.False(disconnected.DisconnectItem.IsEnabled);
        Assert.Equal("Settings…", disconnected.SettingsItem.Label);
        Assert.True(disconnected.SettingsItem.IsEnabled);
        Assert.Equal("Quit", disconnected.QuitItem.Label);
        Assert.True(disconnected.QuitItem.IsEnabled);

        var lobby = TrayStatusReducer.BuildSnapshot(new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: false,
            ServerName: "Home"));
        Assert.Equal(TrayVoiceStatus.Idle, lobby.Status);
        Assert.Equal("Home — Connected", lobby.StatusHeader);
        Assert.Equal("Mumbo: Home — Connected", lobby.Tooltip);
        Assert.False(lobby.LeaveChannelItem.IsEnabled);
        Assert.True(lobby.DisconnectItem.IsEnabled);
        Assert.True(lobby.MuteItem.IsEnabled);
        Assert.True(lobby.DeafenItem.IsEnabled);

        var talking = TrayStatusReducer.BuildSnapshot(new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            IsLocalSpeaking: true,
            ServerName: "Home",
            ActiveChannelName: "General"));
        Assert.Equal(TrayVoiceStatus.Talking, talking.Status);
        Assert.Equal("Home · #General — Talking", talking.StatusHeader);
        Assert.Equal("Mumbo: Home · #General — Talking", talking.Tooltip);
        Assert.Equal("Mute", talking.MuteItem.Label);
        Assert.True(talking.MuteItem.IsEnabled);
        Assert.False(talking.MuteItem.IsChecked);
        Assert.Equal("Deafen", talking.DeafenItem.Label);
        Assert.True(talking.DeafenItem.IsEnabled);
        Assert.False(talking.DeafenItem.IsChecked);
        Assert.True(talking.LeaveChannelItem.IsEnabled);
        Assert.True(talking.DisconnectItem.IsEnabled);

        var localMuted = TrayStatusReducer.BuildSnapshot(new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            IsMuted: true));
        Assert.Equal("Unmute", localMuted.MuteItem.Label);
        Assert.True(localMuted.MuteItem.IsEnabled);
        Assert.True(localMuted.MuteItem.IsChecked);
        Assert.Equal("Deafen", localMuted.DeafenItem.Label);
        Assert.True(localMuted.DeafenItem.IsEnabled);

        var serverMuted = TrayStatusReducer.BuildSnapshot(new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            IsServerMuted: true));
        Assert.Equal(TrayVoiceStatus.Muted, serverMuted.Status);
        Assert.Equal("Unmute", serverMuted.MuteItem.Label);
        Assert.False(serverMuted.MuteItem.IsEnabled);
        Assert.True(serverMuted.MuteItem.IsChecked);
        Assert.True(serverMuted.DeafenItem.IsEnabled);

        var localDeafened = TrayStatusReducer.BuildSnapshot(new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            IsDeafened: true));
        Assert.Equal(TrayVoiceStatus.Deafened, localDeafened.Status);
        Assert.Equal("Unmute", localDeafened.MuteItem.Label);
        Assert.False(localDeafened.MuteItem.IsEnabled);
        Assert.True(localDeafened.MuteItem.IsChecked);
        Assert.Equal("Undeafen", localDeafened.DeafenItem.Label);
        Assert.True(localDeafened.DeafenItem.IsEnabled);
        Assert.True(localDeafened.DeafenItem.IsChecked);

        var serverDeafened = TrayStatusReducer.BuildSnapshot(new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            IsServerDeafened: true));
        Assert.Equal(TrayVoiceStatus.Deafened, serverDeafened.Status);
        Assert.Equal("Unmute", serverDeafened.MuteItem.Label);
        Assert.False(serverDeafened.MuteItem.IsEnabled);
        Assert.True(serverDeafened.MuteItem.IsChecked);
        Assert.Equal("Undeafen", serverDeafened.DeafenItem.Label);
        Assert.False(serverDeafened.DeafenItem.IsEnabled);
        Assert.True(serverDeafened.DeafenItem.IsChecked);
    }

    [Fact]
    public void BuildSnapshot_SupportsValueEqualityAndDeduplicatesVisualUpdates()
    {
        var inputA = new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            IsLocalSpeaking: false,
            ServerName: " Studio ",
            ActiveChannelName: " Lobby ");
        var inputB = new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            IsLocalSpeaking: false,
            ServerName: "Studio",
            ActiveChannelName: "Lobby");

        var snapA = TrayStatusReducer.BuildSnapshot(in inputA);
        var snapB = TrayStatusReducer.BuildSnapshot(in inputB);
        var snapTalking = TrayStatusReducer.BuildSnapshot(inputA with { IsLocalSpeaking = true });

        Assert.Equal(snapA, snapB);
        Assert.Equal(snapA.GetHashCode(), snapB.GetHashCode());
        Assert.True(snapA.EqualsVisualState(snapB));
        Assert.NotEqual(snapA, snapTalking);
        Assert.False(snapA.EqualsVisualState(snapTalking));
    }

    [Fact]
    public void BuildSnapshot_ClampsLongTooltipsWithoutSplittingSurrogatePairs()
    {
        string longName = new string('a', 110) + "🎙️" + new string('b', 40);
        var snap = TrayStatusReducer.BuildSnapshot(new TrayStatusInput(
            IsConnected: true,
            IsVoiceConnected: true,
            ServerName: longName,
            ActiveChannelName: "General"));

        Assert.True(snap.Tooltip.Length <= TrayStatusReducer.MaxTooltipLength);
        Assert.EndsWith("…", snap.Tooltip);
        Assert.False(char.IsHighSurrogate(snap.Tooltip[^2]));
    }
}
