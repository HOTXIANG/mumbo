using System.ComponentModel;
using System.Globalization;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Views;

/// <summary>Snapshot of WebRTC QoS and active session diagnostics for <see cref="ConnectionStatsDialog"/>.</summary>
public sealed record ConnectionStatsSnapshot(
    long? RttMs = null,
    double? JitterMs = null,
    double? PacketLossPercent = null,
    double? BitrateKbps = null,
    string AudioCodec = "Opus 48 kHz",
    string ServerUrl = "",
    string ServerName = "",
    string ActiveChannelName = "",
    int ParticipantCount = 0,
    bool E2eeEnabled = false,
    string E2eeMode = "none",
    VoiceConnectionState ConnectionState = VoiceConnectionState.Disconnected,
    DownlinkAudioStatsSummary? DownlinkAudio = null)
{
    /// <summary>Creates a diagnostics snapshot from the live <see cref="MumboSessionStore"/> state.</summary>
    public static ConnectionStatsSnapshot FromStore(
        MumboSessionStore store,
        double? jitterMs = null,
        double? packetLossPercent = null,
        double? bitrateKbps = null,
        string audioCodec = "Opus 48 kHz")
    {
        ArgumentNullException.ThrowIfNull(store);

        Channel? activeChannel = store.ActiveChannel;
        string serverUrl = !string.IsNullOrWhiteSpace(store.ActiveBookmark?.BaseUrl)
            ? store.ActiveBookmark.BaseUrl
            : (store.ServerInfo?.LiveKitUrl ?? string.Empty);
        string serverName = !string.IsNullOrWhiteSpace(store.ServerInfo?.Name)
            ? store.ServerInfo.Name
            : (store.ActiveBookmark?.Name ?? string.Empty);

        return new ConnectionStatsSnapshot(
            RttMs: store.LatencyMs,
            JitterMs: jitterMs,
            PacketLossPercent: packetLossPercent,
            BitrateKbps: bitrateKbps,
            AudioCodec: audioCodec,
            ServerUrl: serverUrl,
            ServerName: serverName,
            ActiveChannelName: activeChannel?.Name ?? string.Empty,
            ParticipantCount: store.Participants.Count,
            E2eeEnabled: activeChannel?.E2eeEnabled ?? false,
            E2eeMode: activeChannel?.E2eeMode ?? "none",
            ConnectionState: store.VoiceState,
            DownlinkAudio: store.DownlinkAudioStatsSummary);
    }
}

/// <summary>
/// NeoMumble-inspired WebRTC connection diagnostics dialog replicating
/// <c>UserStatsView.swift</c> / <c>InfoViews.swift</c> with color-coded RTT and E2EE status.
/// </summary>
public sealed partial class ConnectionStatsDialog : ContentDialog
{
    private readonly SolidColorBrush _goodAccentBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58));
    private readonly SolidColorBrush _goodBgBrush =
        new(global::Windows.UI.Color.FromArgb(0x26, 0x30, 0xD1, 0x58));
    private readonly SolidColorBrush _goodBorderBrush =
        new(global::Windows.UI.Color.FromArgb(0x66, 0x30, 0xD1, 0x58));

    private readonly SolidColorBrush _fairAccentBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xD6, 0x0A));
    private readonly SolidColorBrush _fairBgBrush =
        new(global::Windows.UI.Color.FromArgb(0x26, 0xFF, 0xD6, 0x0A));
    private readonly SolidColorBrush _fairBorderBrush =
        new(global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0xD6, 0x0A));

    private readonly SolidColorBrush _poorAccentBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A));
    private readonly SolidColorBrush _poorBgBrush =
        new(global::Windows.UI.Color.FromArgb(0x26, 0xFF, 0x45, 0x3A));
    private readonly SolidColorBrush _poorBorderBrush =
        new(global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0x45, 0x3A));

    private readonly SolidColorBrush _neutralAccentBrush =
        new(global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93));
    private readonly SolidColorBrush _neutralBgBrush =
        new(global::Windows.UI.Color.FromArgb(0x26, 0x8E, 0x8E, 0x93));
    private readonly SolidColorBrush _neutralBorderBrush =
        new(global::Windows.UI.Color.FromArgb(0x4D, 0x8E, 0x8E, 0x93));

    private readonly DispatcherQueue? _dispatcherQueue = DispatcherQueue.GetForCurrentThread();
    private readonly LiquidGlassBrush _dialogGlassBrush;
    private MumboSessionStore? _boundStore;
    private ConnectionStatsSnapshot _currentSnapshot;

    public ConnectionStatsDialog()
        : this(new ConnectionStatsSnapshot())
    {
    }

    public ConnectionStatsDialog(ConnectionStatsSnapshot snapshot)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        InitializeComponent();
        _dialogGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme);
        Background = _dialogGlassBrush;
        BorderThickness = new Thickness(1);
        ApplyDialogGlassTheme();
        ActualThemeChanged += (_, _) => ApplyDialogGlassTheme();
        _currentSnapshot = snapshot;
        ApplySnapshot(snapshot);
    }

    private void ApplyDialogGlassTheme()
    {
        _dialogGlassBrush.SetTheme(ActualTheme);
        BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme,
            _dialogGlassBrush.ActiveTier);
    }

    public ConnectionStatsDialog(MumboSessionStore store)
        : this(ConnectionStatsSnapshot.FromStore(store))
    {
        BindToStore(store);
    }

    /// <summary>Subscribes to <see cref="MumboSessionStore"/> updates while this dialog is open.</summary>
    public void BindToStore(MumboSessionStore store)
    {
        ArgumentNullException.ThrowIfNull(store);
        UnbindStore();

        _boundStore = store;
        _boundStore.PropertyChanged += BoundStore_PropertyChanged;
        UpdateSnapshot(ConnectionStatsSnapshot.FromStore(
            store,
            jitterMs: _currentSnapshot.JitterMs,
            packetLossPercent: _currentSnapshot.PacketLossPercent,
            bitrateKbps: _currentSnapshot.BitrateKbps,
            audioCodec: _currentSnapshot.AudioCodec));
    }

    /// <summary>Updates all displayed WebRTC QoS and session diagnostics (safe from any thread).</summary>
    public void UpdateSnapshot(ConnectionStatsSnapshot snapshot)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        if (_dispatcherQueue is { HasThreadAccess: false } dispatcher)
        {
            dispatcher.TryEnqueue(() => ApplySnapshot(snapshot));
            return;
        }

        ApplySnapshot(snapshot);
    }

    private void ApplySnapshot(ConnectionStatsSnapshot snapshot)
    {
        _currentSnapshot = snapshot;

        // Subtitle
        string channelState = WorkspaceFormatting.GetChannelJoinStateLabel(
            snapshot.ConnectionState,
            snapshot.ActiveChannelName);
        SubtitleText.Text = !string.IsNullOrWhiteSpace(snapshot.ServerName)
            ? $"{snapshot.ServerName} · {channelState}"
            : channelState;

        // RTT & QoS Health Badge (<=125ms green, 126-250ms yellow, >250ms red)
        LatencyTier tier = WorkspaceFormatting.GetLatencyTier(snapshot.RttMs);
        RttValueText.Text = WorkspaceFormatting.FormatLatencyLabel(snapshot.RttMs);

        (SolidColorBrush accent, SolidColorBrush bg, SolidColorBrush border, string qosLabel) = tier switch
        {
            LatencyTier.Good => (_goodAccentBrush, _goodBgBrush, _goodBorderBrush, "Excellent"),
            LatencyTier.Fair => (_fairAccentBrush, _fairBgBrush, _fairBorderBrush, "Fair"),
            LatencyTier.Poor => (_poorAccentBrush, _poorBgBrush, _poorBorderBrush, "Poor"),
            _ => (_neutralAccentBrush, _neutralBgBrush, _neutralBorderBrush, "Offline"),
        };

        RttDot.Fill = accent;
        RttValueText.Foreground = accent;

        QosBadgeBorder.Background = bg;
        QosBadgeBorder.BorderBrush = border;
        QosBadgeDot.Fill = accent;
        QosBadgeText.Foreground = accent;
        QosBadgeText.Text = qosLabel;

        // Jitter
        JitterValueText.Text = snapshot.JitterMs is double jitter && double.IsFinite(jitter) && jitter >= 0
            ? string.Create(CultureInfo.InvariantCulture, $"{jitter:0.0} ms")
            : "—";

        // Packet Loss
        if (snapshot.PacketLossPercent is double loss && double.IsFinite(loss) && loss >= 0)
        {
            double clampedLoss = Math.Clamp(loss, 0.0, 100.0);
            PacketLossValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{clampedLoss:0.0}%");
            PacketLossValueText.Foreground = clampedLoss < 1.0
                ? _goodAccentBrush
                : (clampedLoss <= 5.0 ? _fairAccentBrush : _poorAccentBrush);
        }
        else
        {
            PacketLossValueText.Text = "—";
            PacketLossValueText.Foreground = _neutralAccentBrush;
        }

        // Bitrate
        BitrateValueText.Text = snapshot.BitrateKbps is double bitrate && double.IsFinite(bitrate) && bitrate >= 0
            ? string.Create(CultureInfo.InvariantCulture, $"{Math.Round(bitrate):0} kbps")
            : "—";

        // Audio Codec
        AudioCodecValueText.Text = !string.IsNullOrWhiteSpace(snapshot.AudioCodec)
            ? snapshot.AudioCodec.Trim()
            : "—";

        // Downlink Audio Mode & Track Count (ADR-0009)
        bool isZh = AudioMixLocalization.IsChineseUiCulture;
        DownlinkAudioLabelText.Text = AudioMixLocalization.Get("AudioMixSectionTitle");
        DownlinkAudioStatsSummary downlinkSummary = snapshot.DownlinkAudio
            ?? new DownlinkAudioStatsSummary(
                EffectiveMode: DownlinkAudioMode.Direct,
                Reason: snapshot.E2eeEnabled ? AudioMixReason.E2ee : AudioMixReason.Default,
                RawReason: snapshot.E2eeEnabled ? "e2ee" : "default",
                SplitTrackCount: 0,
                DirectTrackCount: Math.Max(0, snapshot.ParticipantCount - 1),
                MixTrackCount: 0);
        DownlinkAudioValueText.Text = downlinkSummary.FormatPrimary(isZh);
        string? reasonLabel = downlinkSummary.FormatFallbackReason(isZh);
        if (!string.IsNullOrWhiteSpace(reasonLabel))
        {
            DownlinkAudioReasonText.Text = reasonLabel;
            DownlinkAudioReasonText.Foreground = downlinkSummary.IsWarningReason
                ? AudioMixBadgeFactory.CreateOrangeWarningBrush()
                : _neutralAccentBrush;
            DownlinkAudioReasonText.Visibility = Visibility.Visible;
        }
        else
        {
            DownlinkAudioReasonText.Text = string.Empty;
            DownlinkAudioReasonText.Visibility = Visibility.Collapsed;
        }

        // Server URL
        string displayUrl = !string.IsNullOrWhiteSpace(snapshot.ServerUrl)
            ? snapshot.ServerUrl.Trim()
            : "—";
        ServerUrlValueText.Text = displayUrl;
        if (displayUrl == "—")
        {
            ServerUrlValueText.ClearValue(ToolTipService.ToolTipProperty);
        }
        else
        {
            ToolTipService.SetToolTip(ServerUrlValueText, displayUrl);
        }

        // Active Channel
        ActiveChannelValueText.Text = !string.IsNullOrWhiteSpace(snapshot.ActiveChannelName)
            ? $"#{snapshot.ActiveChannelName.Trim()}"
            : "Not in a voice channel";

        // Participant Count
        int safeParticipants = Math.Max(0, snapshot.ParticipantCount);
        ParticipantCountValueText.Text = safeParticipants.ToString(CultureInfo.InvariantCulture);

        // E2EE Status Badge
        if (snapshot.E2eeEnabled)
        {
            string mode = string.IsNullOrWhiteSpace(snapshot.E2eeMode) ||
                          string.Equals(snapshot.E2eeMode, "none", StringComparison.OrdinalIgnoreCase)
                ? "Active"
                : snapshot.E2eeMode.Trim();

            E2eeBadgeBorder.Background = _goodBgBrush;
            E2eeBadgeBorder.BorderBrush = _goodBorderBrush;
            E2eeBadgeIcon.Glyph = "\uE72E"; // Lock
            E2eeBadgeIcon.Foreground = _goodAccentBrush;
            E2eeBadgeText.Foreground = _goodAccentBrush;
            E2eeBadgeText.Text = $"E2EE: {mode}";
        }
        else
        {
            E2eeBadgeBorder.Background = _neutralBgBrush;
            E2eeBadgeBorder.BorderBrush = _neutralBorderBrush;
            E2eeBadgeIcon.Glyph = "\uE785"; // Unlock
            E2eeBadgeIcon.Foreground = _neutralAccentBrush;
            E2eeBadgeText.Foreground = _neutralAccentBrush;
            E2eeBadgeText.Text = "E2EE Off";
        }
    }

    private void ConnectionStatsDialog_Closed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        UnbindStore();
    }

    private void BoundStore_PropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        MumboSessionStore? store = _boundStore;
        if (store is null)
        {
            return;
        }

        try
        {
            if (string.Equals(e.PropertyName, nameof(MumboSessionStore.LatencyMs), StringComparison.Ordinal) ||
                string.Equals(e.PropertyName, nameof(MumboSessionStore.ActiveChannel), StringComparison.Ordinal) ||
                string.Equals(e.PropertyName, nameof(MumboSessionStore.ActiveChannelId), StringComparison.Ordinal) ||
                string.Equals(e.PropertyName, nameof(MumboSessionStore.Participants), StringComparison.Ordinal) ||
                string.Equals(e.PropertyName, nameof(MumboSessionStore.VoiceState), StringComparison.Ordinal) ||
                string.Equals(e.PropertyName, nameof(MumboSessionStore.ServerInfo), StringComparison.Ordinal) ||
                string.Equals(e.PropertyName, nameof(MumboSessionStore.DownlinkAudioStatus), StringComparison.Ordinal) ||
                string.Equals(e.PropertyName, nameof(MumboSessionStore.DownlinkAudioStatsSummary), StringComparison.Ordinal))
            {
                UpdateSnapshot(ConnectionStatsSnapshot.FromStore(
                    store,
                    jitterMs: _currentSnapshot.JitterMs,
                    packetLossPercent: _currentSnapshot.PacketLossPercent,
                    bitrateKbps: _currentSnapshot.BitrateKbps,
                    audioCodec: _currentSnapshot.AudioCodec));
            }
        }
        catch
        {
            // Swallow transient teardown/cross-thread errors from background notifications.
        }
    }

    public void UnbindStore()
    {
        if (_boundStore is not null)
        {
            _boundStore.PropertyChanged -= BoundStore_PropertyChanged;
            _boundStore = null;
        }
    }
}
