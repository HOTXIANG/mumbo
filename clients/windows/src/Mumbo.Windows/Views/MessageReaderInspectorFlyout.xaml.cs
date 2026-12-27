using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Windows.Controls;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Views;

/// <summary>
/// Interactive native WinUI 3 Reader Inspector popover content (<c>280 × &lt;=340</c>)
/// faithfully replicating Apple's <c>MumboMessageReaderInspectorView</c>
/// (<c>docs/ui-reference/read-receipts-who-read/</c>).
/// Supports live reactive updates while open via <see cref="UpdateModel"/>.
/// </summary>
public sealed partial class MessageReaderInspectorFlyout : UserControl
{
    private static readonly FontFamily MonoFontFamily = new("Cascadia Mono, Consolas");
    private AvatarLoadScope? _loadScope;
    private SolidColorBrush _primaryTextBrush = null!;
    private SolidColorBrush _secondaryTextBrush = null!;
    private ReaderInspectorModel _currentModel = ReaderInspectorModel.Empty();
    private Func<string, string?, CancellationToken, Task<byte[]?>>? _loadAvatarBytesAsync;
    private readonly LiquidGlassBrush _surfaceGlassBrush;

    public MessageReaderInspectorFlyout()
    {
        InitializeComponent();
        _surfaceGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme);
        ReaderInspectorRootBorder.Background = _surfaceGlassBrush;
        G2CornerClipHelper.ApplyContinuousCornerClip(ReaderInspectorRootBorder, 10.0);
        ApplyThemeBrushes();
        ActualThemeChanged += (_, _) =>
        {
            ApplyThemeBrushes();
            RenderModel(_currentModel);
        };
        Unloaded += (_, _) => CancelPendingLoads();
    }

    private void ApplyThemeBrushes()
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        _surfaceGlassBrush.SetTheme(ActualTheme);
        ReaderInspectorRootBorder.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme,
            _surfaceGlassBrush.ActiveTier);
        _primaryTextBrush = isLight
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x1C, 0x1C, 0x1E))
            : new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xF5, 0xF5, 0xF7));
        _secondaryTextBrush = isLight
            ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x99, 0x3C, 0x3C, 0x43))
            : new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xA1, 0xA1, 0xAA));
    }

    /// <summary>Updates inspector content reactively in place when SSE read-cursor events arrive.</summary>
    public void UpdateModel(
        ReaderInspectorModel model,
        Func<string, string?, CancellationToken, Task<byte[]?>>? loadAvatarBytesAsync)
    {
        _currentModel = model ?? ReaderInspectorModel.Empty();
        _loadAvatarBytesAsync = loadAvatarBytesAsync;
        RenderModel(_currentModel);
    }

    /// <summary>Cancels in-flight avatar fetches using ref-counted single-owner disposal.</summary>
    public void CancelPendingLoads()
    {
        AvatarLoadScope? previous = Interlocked.Exchange(ref _loadScope, null);
        previous?.CancelAndReleaseOwner();
    }

    private void RenderModel(ReaderInspectorModel model)
    {
        CancelPendingLoads();
        var scope = new AvatarLoadScope();
        _loadScope = scope;

        ReadByHeaderText.Text = ReadReceiptPolicy.FormatReadBySectionHeader(model.Readers.Count);
        EmptyStateText.Text = ReadReceiptPolicy.FormatNoReadersYet();

        ReadersListPanel.Children.Clear();
        if (model.IsEmpty)
        {
            EmptyStatePanel.Visibility = Visibility.Visible;
            ReadersListPanel.Visibility = Visibility.Collapsed;
        }
        else
        {
            EmptyStatePanel.Visibility = Visibility.Collapsed;
            ReadersListPanel.Visibility = Visibility.Visible;
            foreach (MessageReader reader in model.Readers)
            {
                ReadersListPanel.Children.Add(BuildReaderRow(reader, scope));
            }
        }

        UnreadListPanel.Children.Clear();
        if (!model.IsDirectMessage && model.UnreadParticipants.Count > 0)
        {
            UnreadHeaderText.Text = ReadReceiptPolicy.FormatNotYetReadSectionHeader(model.UnreadParticipants.Count);
            foreach (UnreadChannelParticipant member in model.UnreadParticipants)
            {
                UnreadListPanel.Children.Add(BuildUnreadRow(member, scope));
            }

            UnreadSectionPanel.Visibility = Visibility.Visible;
        }
        else
        {
            UnreadSectionPanel.Visibility = Visibility.Collapsed;
        }
    }

    private Grid BuildReaderRow(MessageReader reader, AvatarLoadScope loadScope)
    {
        string? timeText = ReadReceiptPolicy.FormatReadTimestamp(reader.ReadAt);
        var row = new Grid { ColumnSpacing = 10 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        Grid avatar = ReaderAvatarStackHelper.BuildSingleAvatar(
            userId: reader.Identity,
            displayName: reader.DisplayName,
            size: ReadReceiptUiTokens.InspectorAvatarSize,
            hasAvatar: reader.HasAvatar,
            avatarETag: reader.AvatarETag,
            ringColor: null,
            ringThickness: 0.0,
            loadAvatarBytesAsync: _loadAvatarBytesAsync,
            loadScope: loadScope);
        Grid.SetColumn(avatar, 0);
        row.Children.Add(avatar);

        var nameStack = new StackPanel
        {
            Spacing = 1,
            VerticalAlignment = VerticalAlignment.Center,
        };
        nameStack.Children.Add(new TextBlock
        {
            Text = reader.DisplayName,
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            Foreground = _primaryTextBrush,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        nameStack.Children.Add(new TextBlock
        {
            Text = ReadReceiptPolicy.TruncateMiddle($"@{reader.Identity}", maxLength: 26),
            FontSize = 11,
            Foreground = _secondaryTextBrush,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(nameStack, 1);
        row.Children.Add(nameStack);

        if (timeText is not null)
        {
            var timeBlock = new TextBlock
            {
                Text = timeText,
                FontSize = 10,
                FontFamily = MonoFontFamily,
                Foreground = _secondaryTextBrush,
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(timeBlock, 2);
            row.Children.Add(timeBlock);
        }

        string a11y = timeText is not null
            ? $"{reader.DisplayName}, @{reader.Identity}, read at {timeText}"
            : $"{reader.DisplayName}, @{reader.Identity}";
        AutomationProperties.SetName(row, a11y);
        return row;
    }

    private Grid BuildUnreadRow(UnreadChannelParticipant member, AvatarLoadScope loadScope)
    {
        var row = new Grid { ColumnSpacing = 10 };
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });

        Grid avatar = ReaderAvatarStackHelper.BuildSingleAvatar(
            userId: member.Identity,
            displayName: member.DisplayName,
            size: ReadReceiptUiTokens.InspectorAvatarSize,
            hasAvatar: null,
            avatarETag: null,
            ringColor: null,
            ringThickness: 0.0,
            loadAvatarBytesAsync: _loadAvatarBytesAsync,
            loadScope: loadScope);
        Grid.SetColumn(avatar, 0);
        row.Children.Add(avatar);

        var nameStack = new StackPanel
        {
            Spacing = 1,
            VerticalAlignment = VerticalAlignment.Center,
        };
        nameStack.Children.Add(new TextBlock
        {
            Text = member.DisplayName,
            FontSize = 13,
            Foreground = _primaryTextBrush,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        nameStack.Children.Add(new TextBlock
        {
            Text = ReadReceiptPolicy.TruncateMiddle($"@{member.Identity}", maxLength: 26),
            FontSize = 11,
            Foreground = _secondaryTextBrush,
            MaxLines = 1,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(nameStack, 1);
        row.Children.Add(nameStack);

        AutomationProperties.SetName(row, $"{member.DisplayName}, @{member.Identity}, not yet read");
        return row;
    }
}
