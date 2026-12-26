using System.Globalization;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Views;

/// <summary>
/// Read-only Channel Info dialog mirroring macOS <c>ChannelInfoSheet.swift</c>.
/// Displays channel name, breadcrumb path, ID with clipboard copy, description,
/// audio profile/bitrate summary, max users, live media permissions, E2EE badge,
/// and current channel participants. Never renders raw HTML or WebViews.
/// </summary>
public sealed partial class ChannelInfoDialog : ContentDialog
{
    private static readonly global::Windows.UI.Color GreenAccentColor =
        global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color GreenBgColor =
        global::Windows.UI.Color.FromArgb(0x26, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color GreenBorderColor =
        global::Windows.UI.Color.FromArgb(0x66, 0x30, 0xD1, 0x58);

    private static readonly global::Windows.UI.Color BlueAccentColor =
        global::Windows.UI.Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF);
    private static readonly global::Windows.UI.Color BlueBgColor =
        global::Windows.UI.Color.FromArgb(0x24, 0x0A, 0x84, 0xFF);
    private static readonly global::Windows.UI.Color BlueBorderColor =
        global::Windows.UI.Color.FromArgb(0x4D, 0x0A, 0x84, 0xFF);

    private static readonly global::Windows.UI.Color NeutralAccentColor =
        global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color NeutralBgColor =
        global::Windows.UI.Color.FromArgb(0x26, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color NeutralBorderColor =
        global::Windows.UI.Color.FromArgb(0x4D, 0x8E, 0x8E, 0x93);

    private readonly SolidColorBrush _greenAccentBrush;
    private readonly SolidColorBrush _greenBgBrush;
    private readonly SolidColorBrush _greenBorderBrush;
    private readonly SolidColorBrush _blueAccentBrush;
    private readonly SolidColorBrush _blueBgBrush;
    private readonly SolidColorBrush _blueBorderBrush;
    private readonly SolidColorBrush _neutralAccentBrush;
    private readonly SolidColorBrush _neutralBgBrush;
    private readonly SolidColorBrush _neutralBorderBrush;

    private string _channelId = string.Empty;
    private bool _isUpdating = true;

    public ChannelInfoDialog(
        Channel channel,
        IReadOnlyList<Channel>? allChannels,
        IReadOnlyList<ParticipantState>? participants,
        AudioQualityProfile audioProfile,
        uint audioBitrateBps,
        bool hiResAudio,
        bool isActive = false)
    {
        ArgumentNullException.ThrowIfNull(channel);

        InitializeComponent();

        _greenAccentBrush = new SolidColorBrush(GreenAccentColor);
        _greenBgBrush = new SolidColorBrush(GreenBgColor);
        _greenBorderBrush = new SolidColorBrush(GreenBorderColor);
        _blueAccentBrush = new SolidColorBrush(BlueAccentColor);
        _blueBgBrush = new SolidColorBrush(BlueBgColor);
        _blueBorderBrush = new SolidColorBrush(BlueBorderColor);
        _neutralAccentBrush = new SolidColorBrush(NeutralAccentColor);
        _neutralBgBrush = new SolidColorBrush(NeutralBgColor);
        _neutralBorderBrush = new SolidColorBrush(NeutralBorderColor);

        Title = "Channel Info";
        ApplyChannel(
            channel,
            allChannels ?? [],
            participants ?? [],
            audioProfile,
            audioBitrateBps,
            hiResAudio,
            isActive);
        _isUpdating = false;
    }

    public static ChannelInfoDialog FromStore(MumboSessionStore store, Channel channel)
    {
        ArgumentNullException.ThrowIfNull(store);
        ArgumentNullException.ThrowIfNull(channel);

        IReadOnlyList<ParticipantState> participants = store.GetParticipantsForChannel(channel.Id);
        bool isActive = string.Equals(store.ActiveChannelId, channel.Id, StringComparison.Ordinal);

        return new ChannelInfoDialog(
            channel: channel,
            allChannels: store.Channels,
            participants: participants,
            audioProfile: store.AudioQualityProfile,
            audioBitrateBps: store.AudioBitrateBps,
            hiResAudio: store.HiResAudioEnabled,
            isActive: isActive);
    }

    private void ApplyChannel(
        Channel channel,
        IReadOnlyList<Channel> allChannels,
        IReadOnlyList<ParticipantState> participants,
        AudioQualityProfile audioProfile,
        uint audioBitrateBps,
        bool hiResAudio,
        bool isActive)
    {
        _channelId = channel.Id;

        ChannelNameText.Text = channel.Name;
        ChannelPathText.Text = ChannelInfoFormatter.BuildChannelPath(channel, allChannels);
        ChannelAvatarBorder.Background = isActive ? _greenBgBrush : _blueBgBrush;
        ChannelAvatarBorder.BorderBrush = isActive ? _greenBorderBrush : _blueBorderBrush;
        ChannelHashText.Foreground = isActive ? _greenAccentBrush : _blueAccentBrush;

        // E2EE badge
        string e2eeLabel = ChannelInfoFormatter.FormatE2eeBadgeLabel(channel);
        E2eeBadgeText.Text = e2eeLabel;
        if (channel.E2eeEnabled)
        {
            E2eeBadgeBorder.Background = _greenBgBrush;
            E2eeBadgeBorder.BorderBrush = _greenBorderBrush;
            E2eeBadgeIcon.Glyph = "\uE72E";
            E2eeBadgeIcon.Foreground = _greenAccentBrush;
            E2eeBadgeText.Foreground = _greenAccentBrush;
        }
        else
        {
            E2eeBadgeBorder.Background = _neutralBgBrush;
            E2eeBadgeBorder.BorderBrush = _neutralBorderBrush;
            E2eeBadgeIcon.Glyph = "\uE785";
            E2eeBadgeIcon.Foreground = _neutralAccentBrush;
            E2eeBadgeText.Foreground = _neutralAccentBrush;
        }

        // Description (plain text, zero HTML/WebView)
        bool hasDescription = !string.IsNullOrWhiteSpace(channel.Description);
        DescriptionText.Text = ChannelInfoFormatter.FormatDescriptionOrFallback(channel.Description);
        DescriptionText.FontStyle = hasDescription
            ? global::Windows.UI.Text.FontStyle.Normal
            : global::Windows.UI.Text.FontStyle.Italic;

        // Details
        ChannelIdText.Text = channel.Id;
        RoomNameText.Text = string.IsNullOrWhiteSpace(channel.RoomName) ? "—" : channel.RoomName;
        AudioProfileText.Text = ChannelInfoFormatter.FormatAudioProfileSummary(
            audioProfile, audioBitrateBps, hiResAudio);
        OccupancyText.Text = ChannelInfoFormatter.FormatOccupancy(participants.Count, channel.MaxUsers);
        PositionText.Text = channel.Position.ToString(CultureInfo.InvariantCulture);
        ChannelTypeText.Text = ChannelInfoFormatter.FormatChannelType(channel);

        // Live media permissions
        ApplyPermissionPill(ScreenSharePill, ScreenShareIcon, ScreenShareValueText, channel.AllowScreenShare);
        ApplyPermissionPill(VideoPill, VideoIcon, VideoValueText, channel.AllowVideo);

        // Participants list
        ParticipantsCountText.Text = participants.Count.ToString(CultureInfo.InvariantCulture);
        ParticipantsPanel.Children.Clear();
        if (participants.Count == 0)
        {
            NoParticipantsText.Visibility = Visibility.Visible;
            ParticipantsPanel.Visibility = Visibility.Collapsed;
            return;
        }

        NoParticipantsText.Visibility = Visibility.Collapsed;
        ParticipantsPanel.Visibility = Visibility.Visible;

        foreach (ParticipantState participant in participants)
        {
            ParticipantsPanel.Children.Add(BuildParticipantRow(participant));
        }
    }

    private void ApplyPermissionPill(
        Border pill,
        FontIcon icon,
        TextBlock label,
        bool allowed)
    {
        pill.Background = allowed ? _greenBgBrush : _neutralBgBrush;
        pill.BorderBrush = allowed ? _greenBorderBrush : _neutralBorderBrush;
        icon.Foreground = allowed ? _greenAccentBrush : _neutralAccentBrush;
        label.Foreground = allowed ? _greenAccentBrush : _neutralAccentBrush;
        label.Text = allowed ? "Allowed" : "Disabled";
    }

    private Border BuildParticipantRow(ParticipantState participant)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var avatar = new Border
        {
            Width = 24,
            Height = 24,
            CornerRadius = new CornerRadius(12),
            Background = participant.IsSpeaking ? _greenBgBrush : _neutralBgBrush,
            BorderBrush = participant.IsSpeaking ? _greenBorderBrush : _neutralBorderBrush,
            BorderThickness = new Thickness(1),
            Child = new TextBlock
            {
                Text = WorkspaceFormatting.GetAvatarInitial(participant.DisplayName, participant.Identity),
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = participant.IsSpeaking ? _greenAccentBrush : _neutralAccentBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        Grid.SetColumn(avatar, 0);
        grid.Children.Add(avatar);

        string displayName = string.IsNullOrWhiteSpace(participant.DisplayName)
            ? participant.Identity
            : participant.DisplayName;
        var nameBlock = new TextBlock
        {
            Text = participant.IsLocal ? $"{displayName} (you)" : displayName,
            FontSize = 13,
            FontWeight = participant.IsLocal ? FontWeights.SemiBold : FontWeights.Normal,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(nameBlock, 1);
        grid.Children.Add(nameBlock);

        string status = participant.IsDeafened
            ? "Deafened"
            : (participant.IsMuted ? "Muted" : (participant.IsSpeaking ? "Speaking" : string.Empty));
        if (!string.IsNullOrEmpty(status))
        {
            var statusBlock = new TextBlock
            {
                Text = status,
                FontSize = 11,
                Foreground = participant.IsSpeaking ? _greenAccentBrush : _neutralAccentBrush,
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(statusBlock, 2);
            grid.Children.Add(statusBlock);
        }

        string a11y = ChannelInfoFormatter.FormatParticipantSummary(participant);
        AutomationProperties.SetName(grid, a11y);
        ToolTipService.SetToolTip(grid, a11y);

        return new Border
        {
            Padding = new Thickness(8, 5, 8, 5),
            CornerRadius = new CornerRadius(8),
            Background = _neutralBgBrush,
            Child = grid,
        };
    }

    private void CopyIdButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isUpdating || string.IsNullOrEmpty(_channelId))
        {
            return;
        }

        try
        {
            var package = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
            package.SetText(_channelId);
            global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
            CopyIdIcon.Glyph = "\uE73E";
            CopyIdIcon.Foreground = _greenAccentBrush;
            ToolTipService.SetToolTip(CopyIdButton, "Copied Channel ID");
        }
        catch
        {
            // Clipboard access can fail in restricted/headless sessions; ignore gracefully.
        }
    }
}
