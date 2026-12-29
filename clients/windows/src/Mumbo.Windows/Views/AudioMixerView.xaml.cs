using System.Globalization;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Views;

/// <summary>
/// Represents a remote participant track to display in <see cref="AudioMixerView"/>.
/// </summary>
public sealed record AudioMixerRemoteUser(
    string Identity,
    string DisplayName,
    double GainPercent = 100.0,
    bool IsMuted = false,
    float Level = 0f,
    string SendRouteLabel = "USR → M1 (AUD)");

/// <summary>
/// Event arguments raised when a mixer track's gain, mute/bypass state, or send route changes.
/// </summary>
public sealed class AudioMixerTrackChangedEventArgs : EventArgs
{
    public AudioMixerTrackChangedEventArgs(
        string trackKey,
        string badge,
        string trackName,
        double gainPercent,
        bool isMutedOrBypassed,
        string sendRouteLabel)
    {
        TrackKey = trackKey;
        Badge = badge;
        TrackName = trackName;
        GainPercent = gainPercent;
        IsMutedOrBypassed = isMutedOrBypassed;
        SendRouteLabel = sendRouteLabel;
    }

    public string TrackKey { get; }

    public string Badge { get; }

    public string TrackName { get; }

    public double GainPercent { get; }

    public double GainLinear => GainPercent / 100.0;

    public bool IsMutedOrBypassed { get; }

    public string SendRouteLabel { get; }
}

/// <summary>
/// WinUI 3 replication of NeoMumble's DAW-style AudioPluginMixerView:
/// 4 fixed bus strips (Input, Sidetone, Master Bus 1, Master Bus 2) plus dynamic remote user strips,
/// each with badge, track name, compact level meter bar, 0–200% gain slider, mute/bypass toggle,
/// and route/send pill indicator.
/// </summary>
public sealed partial class AudioMixerView : UserControl
{
    public const string InputTrackKey = "input";
    public const string SidetoneTrackKey = "sidetone";
    public const string MasterBus1TrackKey = "masterBus1";
    public const string MasterBus2TrackKey = "masterBus2";

    private const double MinGainPercent = VolumeSliderMath.DefaultMinPercent;
    private const double MaxGainPercent = VolumeSliderMath.DefaultMaxPercent;
    private const double DefaultGainPercent = VolumeSliderMath.DefaultUnityPercent;
    private const int MaxUndoHistory = 20;

    private static readonly global::Windows.UI.Color ColorAppleBlue = global::Windows.UI.Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF);
    private static readonly global::Windows.UI.Color ColorAppleBlueTint = global::Windows.UI.Color.FromArgb(0x2E, 0x0A, 0x84, 0xFF);
    private static readonly global::Windows.UI.Color ColorAppleGreen = global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color ColorAppleYellow = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xD6, 0x0A);
    private static readonly global::Windows.UI.Color ColorAppleOrange = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x9F, 0x0A);
    private static readonly global::Windows.UI.Color ColorAppleOrangeTint = global::Windows.UI.Color.FromArgb(0x33, 0xFF, 0x9F, 0x0A);
    private static readonly global::Windows.UI.Color ColorAppleRed = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly global::Windows.UI.Color ColorAppleRedTint = global::Windows.UI.Color.FromArgb(0x33, 0xFF, 0x45, 0x3A);
    private static readonly global::Windows.UI.Color ColorAppleIndigo = global::Windows.UI.Color.FromArgb(0xFF, 0x5E, 0x5C, 0xE6);
    private static readonly global::Windows.UI.Color ColorAppleIndigoTint = global::Windows.UI.Color.FromArgb(0x2E, 0x5E, 0x5C, 0xE6);
    private static readonly global::Windows.UI.Color ColorAppleCyan = global::Windows.UI.Color.FromArgb(0xFF, 0x64, 0xD2, 0xFF);
    private static readonly global::Windows.UI.Color ColorAppleCyanTint = global::Windows.UI.Color.FromArgb(0x2E, 0x64, 0xD2, 0xFF);
    private static readonly global::Windows.UI.Color ColorMutedGray = global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93);

    private readonly FontFamily _monospaceFont = new("Cascadia Mono, Consolas");

    private readonly Dictionary<string, TrackStripState> _tracks = new(StringComparer.Ordinal);
    private readonly List<string> _fixedOrder = new()
    {
        InputTrackKey,
        SidetoneTrackKey,
        MasterBus1TrackKey,
        MasterBus2TrackKey,
    };
    private readonly List<string> _remoteOrder = new();
    private readonly Dictionary<string, TrackStripVisual> _visuals = new(StringComparer.Ordinal);
    private readonly Dictionary<string, SidebarRowVisual> _sidebarVisuals = new(StringComparer.Ordinal);
    private TrackStripVisual? _splitDetailVisual;
    private string? _splitDetailTrackKey;
    private int _activeRackSlotCount;
    private readonly Stack<Dictionary<string, TrackSnapshot>> _undoStack = new();

    private string _selectedTrackKey = InputTrackKey;
    private int _bufferSizeFrames = 256;
    private string _selectedPreset = "Default Flat";
    private bool _showsBackButton = true;
    private bool _isUpdating = true;
    private bool _isInitialized;

    public AudioMixerView()
    {
        try
        {
            InitializeComponent();
            BufferSizeComboBox.SelectedIndex = 1;
            SplitBufferComboBox.SelectedIndex = 1;
            PresetComboBox.SelectedIndex = 0;
            SplitPresetComboBox.SelectedIndex = 0;
            InitializeFixedTracks();
            RebuildFixedTrackStrips();
            RebuildSplitSidebar();
            RebuildSplitDetailPane();
            ApplyLayoutMode();
            UpdateHeaderSummary();
            UpdateUndoButtonLabel();
            ActualThemeChanged += (_, _) => RefreshThemeBrushes();
            _isInitialized = true;
        }
        finally
        {
            _isUpdating = false;
        }
    }

    public event EventHandler<AudioMixerTrackChangedEventArgs>? TrackChanged;

    public event EventHandler<int>? BufferSizeChanged;

    public event EventHandler<string>? PresetChanged;

    public event EventHandler? ResetRequested;

    public event EventHandler? BackRequested;

    public event EventHandler? EditRackRequested;

    public int BufferSizeFrames => _bufferSizeFrames;

    public string SelectedPreset => _selectedPreset;

    public string SelectedTrackKey => _selectedTrackKey;

    /// <summary>
    /// Controls whether the in-window navigation back button is shown.
    /// Set to <see langword="false"/> when hosted inside the standalone <see cref="AudioMixerWindow"/>.
    /// </summary>
    public bool ShowsBackButton
    {
        get => _showsBackButton;
        set
        {
            _showsBackButton = value;
            ApplyLayoutMode();
        }
    }

    private void ApplyLayoutMode()
    {
        bool isSplitStandalone = !_showsBackButton;
        if (BackButton is not null)
        {
            BackButton.Visibility = _showsBackButton ? Visibility.Visible : Visibility.Collapsed;
        }

        if (SplitSidebarColumn is not null)
        {
            SplitSidebarColumn.Width = isSplitStandalone ? new GridLength(236) : new GridLength(0);
            SplitSidebarColumn.MinWidth = isSplitStandalone ? 204 : 0;
            SplitSidebarColumn.MaxWidth = isSplitStandalone ? 300 : 0;
        }

        if (SplitDividerColumn is not null)
        {
            SplitDividerColumn.Width = isSplitStandalone ? new GridLength(1) : new GridLength(0);
        }

        if (SplitSidebarBorder is not null)
        {
            SplitSidebarBorder.Visibility = isSplitStandalone ? Visibility.Visible : Visibility.Collapsed;
        }

        if (SplitSidebarDivider is not null)
        {
            SplitSidebarDivider.Visibility = isSplitStandalone ? Visibility.Visible : Visibility.Collapsed;
        }

        if (LegacyHeaderBorder is not null)
        {
            LegacyHeaderBorder.Visibility = isSplitStandalone ? Visibility.Collapsed : Visibility.Visible;
        }

        if (SplitDetailHeaderBorder is not null)
        {
            SplitDetailHeaderBorder.Visibility = isSplitStandalone ? Visibility.Visible : Visibility.Collapsed;
        }

        if (LegacyScrollHost is not null)
        {
            LegacyScrollHost.Visibility = isSplitStandalone ? Visibility.Collapsed : Visibility.Visible;
        }

        if (SplitDetailScrollHost is not null)
        {
            SplitDetailScrollHost.Visibility = isSplitStandalone ? Visibility.Visible : Visibility.Collapsed;
        }

        if (LegacyFooterBorder is not null)
        {
            LegacyFooterBorder.Visibility = isSplitStandalone ? Visibility.Collapsed : Visibility.Visible;
        }

        if (SplitPresetBarBorder is not null)
        {
            SplitPresetBarBorder.Visibility = isSplitStandalone ? Visibility.Visible : Visibility.Collapsed;
        }

        if (isSplitStandalone && _isInitialized)
        {
            RebuildSplitSidebar();
            RebuildSplitDetailPane();
        }
    }

    /// <summary>
    /// Updates the dynamic remote user strips from <see cref="AudioMixerRemoteUser"/> descriptors.
    /// </summary>
    public void SetRemoteUsers(IEnumerable<AudioMixerRemoteUser> users)
    {
        ArgumentNullException.ThrowIfNull(users);

        var incomingKeys = new HashSet<string>(StringComparer.Ordinal);
        _remoteOrder.Clear();

        foreach (var user in users)
        {
            if (string.IsNullOrWhiteSpace(user.Identity))
            {
                continue;
            }

            string trackKey = FormatRemoteTrackKey(user.Identity);
            if (!incomingKeys.Add(trackKey))
            {
                continue;
            }

            _remoteOrder.Add(trackKey);

            double clampedGain = ClampGain(user.GainPercent);
            float clampedLevel = Math.Clamp(user.Level, 0f, 1f);
            string displayName = string.IsNullOrWhiteSpace(user.DisplayName) ? user.Identity : user.DisplayName;
            string routeLabel = string.IsNullOrWhiteSpace(user.SendRouteLabel) ? "USR → M1 (AUD)" : user.SendRouteLabel;

            if (_tracks.TryGetValue(trackKey, out var existing))
            {
                existing.TrackName = displayName;
                existing.GainPercent = clampedGain;
                existing.IsMutedOrBypassed = user.IsMuted;
                existing.Level = clampedLevel;
                existing.SendRouteLabel = routeLabel;
            }
            else
            {
                _tracks[trackKey] = new TrackStripState(
                    trackKey: trackKey,
                    badge: "USR",
                    trackName: displayName,
                    subtitle: "Remote user track",
                    isFixed: false,
                    canEditSendRoute: true,
                    sendOptions: new[] { "USR → M1 (AUD)", "USR → M2 (AUD)", "USR → IN (SC)", "Send Off" },
                    sendRouteLabel: routeLabel)
                {
                    GainPercent = clampedGain,
                    IsMutedOrBypassed = user.IsMuted,
                    Level = clampedLevel,
                };
            }
        }

        // Remove stale remote tracks no longer present.
        var staleKeys = _tracks.Keys
            .Where(k => !_tracks[k].IsFixed && !incomingKeys.Contains(k))
            .ToList();
        foreach (var staleKey in staleKeys)
        {
            _tracks.Remove(staleKey);
            _visuals.Remove(staleKey);
            _sidebarVisuals.Remove(staleKey);
        }

        if (!_tracks.ContainsKey(_selectedTrackKey))
        {
            _selectedTrackKey = InputTrackKey;
        }

        RebuildRemoteTrackStrips();
        RebuildSplitSidebar();
        RebuildSplitDetailPane();
        UpdateHeaderSummary();
    }

    /// <summary>
    /// Convenience overload to populate dynamic remote user strips directly from <see cref="ParticipantState"/>.
    /// </summary>
    public void SetRemoteUsers(IEnumerable<ParticipantState> participants)
    {
        ArgumentNullException.ThrowIfNull(participants);

        var mapped = participants
            .Where(p => !p.IsLocal)
            .Select(p => new AudioMixerRemoteUser(
                Identity: p.Identity,
                DisplayName: p.DisplayName,
                GainPercent: Math.Clamp(p.LocalVolume * 100.0, MinGainPercent, MaxGainPercent),
                IsMuted: p.IsLocalMuted,
                Level: p.AudioLevel));

        SetRemoteUsers(mapped);
    }

    /// <summary>
    /// Updates the live level meter (0.0 to 1.0) for a single track without rebuilding UI elements.
    /// </summary>
    public void UpdateTrackLevel(string trackKey, float level)
    {
        if (string.IsNullOrWhiteSpace(trackKey))
        {
            return;
        }

        if (!_tracks.TryGetValue(trackKey, out var state))
        {
            string remoteKey = FormatRemoteTrackKey(trackKey);
            if (!_tracks.TryGetValue(remoteKey, out state))
            {
                return;
            }

            trackKey = remoteKey;
        }

        state.Level = Math.Clamp(level, 0f, 1f);
        if (_visuals.TryGetValue(trackKey, out var visual))
        {
            ApplyMeterVisual(state, visual);
        }

        if (_splitDetailVisual is not null && string.Equals(_splitDetailTrackKey, trackKey, StringComparison.Ordinal))
        {
            ApplyMeterVisual(state, _splitDetailVisual);
        }

        if (_sidebarVisuals.TryGetValue(trackKey, out var sidebarVisual))
        {
            sidebarVisual.LevelScale.ScaleX = state.IsMutedOrBypassed ? 0f : state.Level;
        }
    }

    /// <summary>
    /// Batch-updates live level meters from a track-key to normalized-level map.
    /// </summary>
    public void UpdateLevels(IReadOnlyDictionary<string, float> levels)
    {
        ArgumentNullException.ThrowIfNull(levels);
        foreach (var pair in levels)
        {
            UpdateTrackLevel(pair.Key, pair.Value);
        }
    }

    /// <summary>
    /// Highlights a specific track strip (fixed key or remote participant identity).
    /// </summary>
    public void SelectTrack(string trackKeyOrIdentity)
    {
        if (string.IsNullOrWhiteSpace(trackKeyOrIdentity))
        {
            return;
        }

        string resolvedKey = _tracks.ContainsKey(trackKeyOrIdentity)
            ? trackKeyOrIdentity
            : FormatRemoteTrackKey(trackKeyOrIdentity);

        if (!_tracks.ContainsKey(resolvedKey))
        {
            return;
        }

        _selectedTrackKey = resolvedKey;
        RefreshSelectionBorders();
        RebuildSplitDetailPane();
    }

    /// <summary>Updates the standalone page back-button label based on server connection state.</summary>
    public void SetBackNavigationLabel(bool isConnectedToServer)
    {
        BackButtonLabel.Text = isConnectedToServer ? "Channels" : "Back";
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(
            BackButton,
            isConnectedToServer ? "Back to Channels" : "Back");
    }

    /// <summary>Updates the local monitor status dot and label in the standalone page header.</summary>
    public void SetAudioMonitorStatus(bool isInVoiceCall, bool isLocalPreviewActive)
    {
        SolidColorBrush dotBrush;
        string statusText;
        if (isInVoiceCall)
        {
            dotBrush = CreateBrush(ColorAppleGreen);
            statusText = "Active Voice Call";
        }
        else if (isLocalPreviewActive)
        {
            dotBrush = CreateBrush(ColorAppleGreen);
            statusText = "Local Monitor · Zero network uplink";
        }
        else
        {
            dotBrush = CreateBrush(ColorMutedGray);
            statusText = "Idle";
        }

        LocalMonitorStatusDot.Fill = dotBrush;
        LocalMonitorStatusText.Text = statusText;
        if (SplitMonitorStatusDot is not null)
        {
            SplitMonitorStatusDot.Fill = CreateBrush(dotBrush.Color);
        }

        if (SplitMonitorStatusText is not null)
        {
            SplitMonitorStatusText.Text = statusText;
        }
    }

    /// <summary>Shows or hides a non-blocking microphone permission/device warning banner.</summary>
    public void SetMicPermissionWarning(string? message)
    {
        bool hasWarning = !string.IsNullOrWhiteSpace(message);
        MicPermissionWarningBanner.Visibility = hasWarning ? Visibility.Visible : Visibility.Collapsed;
        MicPermissionWarningText.Text = hasWarning ? message : string.Empty;
    }

    private void BackButton_Click(object sender, RoutedEventArgs e) =>
        BackRequested?.Invoke(this, EventArgs.Empty);

    private void EditRackButton_Click(object sender, RoutedEventArgs e) =>
        EditRackRequested?.Invoke(this, EventArgs.Empty);

    /// <summary>
    /// Synchronizes the compact DSP rack preset selector and active plugin count badge without raising <see cref="PresetChanged"/>.
    /// </summary>
    public void SetActiveRackPreset(string? presetIdOrName, int activeSlotCount)
    {
        _activeRackSlotCount = Math.Max(0, activeSlotCount);
        string rackLabel = _activeRackSlotCount > 0
            ? $"Edit Rack ({_activeRackSlotCount})…"
            : "Edit Rack…";
        if (EditRackLabel is not null)
        {
            EditRackLabel.Text = rackLabel;
        }

        if (SplitEditRackLabel is not null)
        {
            SplitEditRackLabel.Text = rackLabel;
        }

        AudioPluginPreset? preset = AudioPluginPresets.FindByIdOrName(presetIdOrName);
        if (preset is null)
        {
            return;
        }

        bool prev = _isUpdating;
        _isUpdating = true;
        try
        {
            _selectedPreset = preset.Name;
            SyncComboBoxByTag(PresetComboBox, preset.Name);
            SyncComboBoxByTag(SplitPresetComboBox, preset.Name);
        }
        finally
        {
            _isUpdating = prev;
        }
    }

    private static void SyncComboBoxByTag(ComboBox? comboBox, string tagValue)
    {
        if (comboBox is null)
        {
            return;
        }

        for (int i = 0; i < comboBox.Items.Count; i++)
        {
            if (comboBox.Items[i] is ComboBoxItem { Tag: string tag }
                && string.Equals(tag, tagValue, StringComparison.OrdinalIgnoreCase))
            {
                comboBox.SelectedIndex = i;
                break;
            }
        }
    }

    /// <summary>
    /// Builds the canonical track key for a remote participant identity.
    /// </summary>
    public static string FormatRemoteTrackKey(string participantIdentity) =>
        participantIdentity.StartsWith("remoteUser:", StringComparison.Ordinal)
            ? participantIdentity
            : $"remoteUser:{participantIdentity}";

    private void InitializeFixedTracks()
    {
        _tracks[InputTrackKey] = new TrackStripState(
            trackKey: InputTrackKey,
            badge: "IN",
            trackName: "Input",
            subtitle: "Local microphone before encode",
            isFixed: true,
            canEditSendRoute: true,
            sendOptions: new[] { "IN → M1 (AUD)", "IN → MON (AUD)", "IN → M2 (SC)", "Send Off" },
            sendRouteLabel: "IN → M1 (AUD)");

        _tracks[SidetoneTrackKey] = new TrackStripState(
            trackKey: SidetoneTrackKey,
            badge: "MON",
            trackName: "Sidetone",
            subtitle: "Dedicated local monitor bus",
            isFixed: true,
            canEditSendRoute: false,
            sendOptions: Array.Empty<string>(),
            sendRouteLabel: "← IN (MON)");

        _tracks[MasterBus1TrackKey] = new TrackStripState(
            trackKey: MasterBus1TrackKey,
            badge: "M1",
            trackName: "Master Bus 1",
            subtitle: "Post-mix output bus 1",
            isFixed: true,
            canEditSendRoute: false,
            sendOptions: Array.Empty<string>(),
            sendRouteLabel: "OUT · M1");

        _tracks[MasterBus2TrackKey] = new TrackStripState(
            trackKey: MasterBus2TrackKey,
            badge: "M2",
            trackName: "Master Bus 2",
            subtitle: "Post-mix output bus 2",
            isFixed: true,
            canEditSendRoute: false,
            sendOptions: Array.Empty<string>(),
            sendRouteLabel: "OUT · M2");
    }

    private void RebuildFixedTrackStrips()
    {
        FixedTracksPanel.Children.Clear();
        foreach (var key in _fixedOrder)
        {
            if (_tracks.TryGetValue(key, out var state))
            {
                var visual = CreateTrackStripVisual(state);
                _visuals[key] = visual;
                FixedTracksPanel.Children.Add(visual.CardBorder);
            }
        }
    }

    private void RebuildRemoteTrackStrips()
    {
        RemoteTracksPanel.Children.Clear();
        bool hasRemote = _remoteOrder.Count > 0;
        EmptyRemoteTracksCard.Visibility = hasRemote ? Visibility.Collapsed : Visibility.Visible;

        foreach (var key in _remoteOrder)
        {
            if (_tracks.TryGetValue(key, out var state))
            {
                var visual = CreateTrackStripVisual(state);
                _visuals[key] = visual;
                RemoteTracksPanel.Children.Add(visual.CardBorder);
            }
        }
    }

    private TrackStripVisual CreateTrackStripVisual(TrackStripState state)
    {
        bool isSelected = string.Equals(_selectedTrackKey, state.TrackKey, StringComparison.Ordinal);

        var cardBorder = new Border
        {
            CornerRadius = new CornerRadius(12),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(12, 10, 12, 10),
            Background = ResolveThemeBrush(isSelected ? "MixerSelectedCardBgBrush" : "MixerCardBgBrush"),
            BorderBrush = ResolveThemeBrush(isSelected ? "MixerSelectedBorderBrush" : "MixerCardBorderBrush"),
        };

        cardBorder.PointerPressed += (_, _) =>
        {
            if (string.Equals(_selectedTrackKey, state.TrackKey, StringComparison.Ordinal))
            {
                return;
            }

            _selectedTrackKey = state.TrackKey;
            RefreshSelectionBorders();
            RebuildSplitDetailPane();
        };

        var grid = new Grid { ColumnSpacing = 12 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); // Badge
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(160) }); // Name + Subtitle
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star), MinWidth = 90 }); // Level Meter
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(170) }); // Gain Slider + %
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); // Mute/Bypass Toggle
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto }); // Send/Route Pill

        // Column 0: Track Badge (IN / MON / M1 / M2 / USR)
        var (badgeBg, badgeFg) = GetBadgePalette(state.Badge);
        var badgeBorder = new Border
        {
            Width = 40,
            Height = 26,
            CornerRadius = new CornerRadius(7),
            Background = badgeBg,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = state.Badge,
                FontSize = 11,
                FontWeight = FontWeights.Bold,
                FontFamily = _monospaceFont,
                Foreground = badgeFg,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        Grid.SetColumn(badgeBorder, 0);
        grid.Children.Add(badgeBorder);

        // Column 1: Track Name & Subtitle
        var nameStack = new StackPanel
        {
            Spacing = 2,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var nameText = new TextBlock
        {
            Text = state.TrackName,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = ResolveThemeBrush("MixerPrimaryTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1,
        };
        var subtitleText = new TextBlock
        {
            Text = state.Subtitle,
            FontSize = 11,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1,
        };
        nameStack.Children.Add(nameText);
        nameStack.Children.Add(subtitleText);
        Grid.SetColumn(nameStack, 1);
        grid.Children.Add(nameStack);

        // Column 2: Compact Level Meter Bar
        var meterStack = new StackPanel
        {
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var meterLabelGrid = new Grid();
        meterLabelGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        meterLabelGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var meterCaption = new TextBlock
        {
            Text = "LEVEL",
            FontSize = 9,
            FontWeight = FontWeights.SemiBold,
            CharacterSpacing = 50,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
        };
        var meterDbText = new TextBlock
        {
            Text = "-∞ dB",
            FontSize = 10,
            FontFamily = _monospaceFont,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
        };
        Grid.SetColumn(meterCaption, 0);
        Grid.SetColumn(meterDbText, 1);
        meterLabelGrid.Children.Add(meterCaption);
        meterLabelGrid.Children.Add(meterDbText);

        var meterScale = new ScaleTransform { ScaleX = state.Level, ScaleY = 1.0 };
        var meterFill = new Border
        {
            Height = 8,
            CornerRadius = new CornerRadius(4),
            Background = CreateBrush(ColorAppleGreen),
            RenderTransformOrigin = new global::Windows.Foundation.Point(0, 0.5),
            RenderTransform = meterScale,
        };
        var meterTrack = new Border
        {
            Height = 8,
            CornerRadius = new CornerRadius(4),
            Background = ResolveThemeBrush("MixerMeterTrackBrush"),
            Child = meterFill,
        };
        meterStack.Children.Add(meterLabelGrid);
        meterStack.Children.Add(meterTrack);
        Grid.SetColumn(meterStack, 2);
        grid.Children.Add(meterStack);

        // Column 3: Gain Slider (0–200%) + Percentage Readout
        var gainStack = new StackPanel
        {
            Spacing = 2,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var gainHeader = new Grid();
        gainHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        gainHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var gainCaption = new TextBlock
        {
            Text = "Gain",
            FontSize = 10,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
        };
        var gainValueText = new TextBlock
        {
            Text = FormatGainPercent(state.GainPercent),
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            FontFamily = _monospaceFont,
            Foreground = GetGainTextBrush(state.GainPercent),
        };
        Grid.SetColumn(gainCaption, 0);
        Grid.SetColumn(gainValueText, 1);
        gainHeader.Children.Add(gainCaption);
        gainHeader.Children.Add(gainValueText);

        var gainSlider = new Slider
        {
            Minimum = MinGainPercent,
            Maximum = MaxGainPercent,
            StepFrequency = 1,
            TickPlacement = TickPlacement.None,
            Value = state.GainPercent,
            IsThumbToolTipEnabled = false,
            VerticalAlignment = VerticalAlignment.Center,
        };
        gainSlider.ValueChanged += (_, args) =>
        {
            if (_isUpdating)
            {
                return;
            }

            double snapped = SnapGainPercent(args.NewValue);
            if (Math.Abs(snapped - state.GainPercent) < 0.01)
            {
                return;
            }

            PushUndoSnapshot();
            state.GainPercent = snapped;

            if (Math.Abs(snapped - args.NewValue) > 0.01)
            {
                _isUpdating = true;
                try
                {
                    gainSlider.Value = snapped;
                }
                finally
                {
                    _isUpdating = false;
                }
            }

            gainValueText.Text = FormatGainPercent(snapped);
            gainValueText.Foreground = GetGainTextBrush(snapped);
            SyncPeerVisuals(state);
            SetStatusFooter($"{state.TrackName} gain set to {FormatGainPercent(snapped)}.");
            RaiseTrackChanged(state);
        };

        gainStack.Children.Add(gainHeader);
        gainStack.Children.Add(gainSlider);
        Grid.SetColumn(gainStack, 3);
        grid.Children.Add(gainStack);

        // Column 4: Mute / Bypass Toggle
        var muteIcon = new FontIcon
        {
            Glyph = state.IsMutedOrBypassed ? "\uE74F" : "\uE767",
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var muteLabel = new TextBlock
        {
            Text = GetMuteButtonLabel(state),
            FontSize = 11,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var muteContent = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 5,
            VerticalAlignment = VerticalAlignment.Center,
        };
        muteContent.Children.Add(muteIcon);
        muteContent.Children.Add(muteLabel);

        var muteToggle = new ToggleButton
        {
            IsChecked = state.IsMutedOrBypassed,
            MinWidth = 82,
            Padding = new Thickness(9, 5, 9, 5),
            CornerRadius = new CornerRadius(8),
            VerticalAlignment = VerticalAlignment.Center,
            Content = muteContent,
        };
        ToolTipService.SetToolTip(
            muteToggle,
            state.IsFixed ? "Mute or bypass this bus strip" : "Locally mute this remote user");

        // Column 5: Route / Send Pill Indicator
        var sendPillText = new TextBlock
        {
            Text = state.SendRouteLabel,
            FontSize = 11,
            FontFamily = _monospaceFont,
            FontWeight = FontWeights.Medium,
            Foreground = state.CanEditSendRoute ? CreateBrush(ColorAppleBlue) : ResolveThemeBrush("MixerMutedTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        };

        FrameworkElement sendElement;
        if (state.CanEditSendRoute)
        {
            var sendFlyout = new MenuFlyout();
            foreach (var option in state.SendOptions)
            {
                string capturedOption = option;
                var item = new MenuFlyoutItem { Text = capturedOption };
                item.Click += (_, _) =>
                {
                    if (string.Equals(state.SendRouteLabel, capturedOption, StringComparison.Ordinal))
                    {
                        return;
                    }

                    PushUndoSnapshot();
                    state.SendRouteLabel = capturedOption;
                    sendPillText.Text = capturedOption;
                    sendPillText.Foreground = string.Equals(capturedOption, "Send Off", StringComparison.Ordinal)
                        ? ResolveThemeBrush("MixerMutedTextBrush")
                        : CreateBrush(ColorAppleBlue);
                    SyncPeerVisuals(state);
                    SetStatusFooter($"{state.TrackName} route changed to {capturedOption}.");
                    RaiseTrackChanged(state);
                };
                sendFlyout.Items.Add(item);
            }

            var sendButton = new Button
            {
                Padding = new Thickness(10, 5, 10, 5),
                CornerRadius = new CornerRadius(999),
                Background = CreateBrush(ColorAppleBlueTint),
                BorderBrush = CreateBrush(Colors.Transparent),
                VerticalAlignment = VerticalAlignment.Center,
                Flyout = sendFlyout,
                Content = sendPillText,
            };
            ToolTipService.SetToolTip(sendButton, "Change track send destination");
            sendElement = sendButton;
        }
        else
        {
            var sendBorder = new Border
            {
                Padding = new Thickness(10, 5, 10, 5),
                CornerRadius = new CornerRadius(999),
                Background = ResolveThemeBrush("MixerPillBgBrush"),
                VerticalAlignment = VerticalAlignment.Center,
                Child = sendPillText,
            };
            ToolTipService.SetToolTip(sendBorder, "Fixed post-mix / monitor routing");
            sendElement = sendBorder;
        }

        Grid.SetColumn(muteToggle, 4);
        grid.Children.Add(muteToggle);

        Grid.SetColumn(sendElement, 5);
        grid.Children.Add(sendElement);

        var visual = new TrackStripVisual(
            cardBorder,
            nameText,
            subtitleText,
            meterCaption,
            meterTrack,
            meterFill,
            meterScale,
            meterDbText,
            gainCaption,
            gainSlider,
            gainValueText,
            muteToggle,
            muteIcon,
            muteLabel,
            sendPillText,
            sendElement as Border);

        muteToggle.Click += (_, _) =>
        {
            if (_isUpdating)
            {
                return;
            }

            PushUndoSnapshot();
            state.IsMutedOrBypassed = muteToggle.IsChecked == true;
            ApplyMuteVisual(state, visual);
            ApplyMeterVisual(state, visual);
            SyncPeerVisuals(state);
            SetStatusFooter(state.IsMutedOrBypassed
                ? $"{state.TrackName} muted/bypassed."
                : $"{state.TrackName} active.");
            RaiseTrackChanged(state);
        };

        ApplyMuteVisual(state, visual);
        ApplyMeterVisual(state, visual);

        cardBorder.Child = grid;
        return visual;
    }

    /// <summary>
    /// Builds a responsive multi-row card for the standalone split-view detail pane so
    /// controls never overflow horizontally at the 760px minimum window width.
    /// </summary>
    private TrackStripVisual CreateSplitDetailTrackCard(TrackStripState state)
    {
        var cardBorder = new Border
        {
            CornerRadius = new CornerRadius(12),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(14, 12, 14, 12),
            Background = ResolveThemeBrush("MixerCardBgBrush"),
            BorderBrush = ResolveThemeBrush("MixerCardBorderBrush"),
        };

        var rootStack = new StackPanel { Spacing = 14 };

        // Row 0: Badge + Name/Subtitle + Mute/Bypass + Send/Route Pill
        var headerGrid = new Grid { ColumnSpacing = 12 };
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        headerGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var (badgeBg, badgeFg) = GetBadgePalette(state.Badge);
        var badgeBorder = new Border
        {
            Width = 40,
            Height = 26,
            CornerRadius = new CornerRadius(7),
            Background = badgeBg,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = state.Badge,
                FontSize = 11,
                FontWeight = FontWeights.Bold,
                FontFamily = _monospaceFont,
                Foreground = badgeFg,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        Grid.SetColumn(badgeBorder, 0);
        headerGrid.Children.Add(badgeBorder);

        var nameStack = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        var nameText = new TextBlock
        {
            Text = state.TrackName,
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = ResolveThemeBrush("MixerPrimaryTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1,
        };
        var subtitleText = new TextBlock
        {
            Text = state.Subtitle,
            FontSize = 11,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1,
        };
        nameStack.Children.Add(nameText);
        nameStack.Children.Add(subtitleText);
        Grid.SetColumn(nameStack, 1);
        headerGrid.Children.Add(nameStack);

        var muteIcon = new FontIcon
        {
            Glyph = state.IsMutedOrBypassed ? "\uE74F" : "\uE767",
            FontSize = 12,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var muteLabel = new TextBlock
        {
            Text = GetMuteButtonLabel(state),
            FontSize = 11,
            FontWeight = FontWeights.Medium,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var muteToggle = new ToggleButton
        {
            IsChecked = state.IsMutedOrBypassed,
            MinWidth = 82,
            Padding = new Thickness(9, 5, 9, 5),
            CornerRadius = new CornerRadius(8),
            VerticalAlignment = VerticalAlignment.Center,
            Content = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 5,
                VerticalAlignment = VerticalAlignment.Center,
                Children = { muteIcon, muteLabel },
            },
        };
        Grid.SetColumn(muteToggle, 2);
        headerGrid.Children.Add(muteToggle);

        var sendPillText = new TextBlock
        {
            Text = state.SendRouteLabel,
            FontSize = 11,
            FontFamily = _monospaceFont,
            FontWeight = FontWeights.Medium,
            Foreground = state.CanEditSendRoute ? CreateBrush(ColorAppleBlue) : ResolveThemeBrush("MixerMutedTextBrush"),
            VerticalAlignment = VerticalAlignment.Center,
        };

        FrameworkElement sendElement;
        if (state.CanEditSendRoute)
        {
            var sendFlyout = new MenuFlyout();
            foreach (var option in state.SendOptions)
            {
                string capturedOption = option;
                var item = new MenuFlyoutItem { Text = capturedOption };
                item.Click += (_, _) =>
                {
                    if (string.Equals(state.SendRouteLabel, capturedOption, StringComparison.Ordinal))
                    {
                        return;
                    }

                    PushUndoSnapshot();
                    state.SendRouteLabel = capturedOption;
                    sendPillText.Text = capturedOption;
                    sendPillText.Foreground = string.Equals(capturedOption, "Send Off", StringComparison.Ordinal)
                        ? ResolveThemeBrush("MixerMutedTextBrush")
                        : CreateBrush(ColorAppleBlue);
                    SyncPeerVisuals(state);
                    SetStatusFooter($"{state.TrackName} route changed to {capturedOption}.");
                    RaiseTrackChanged(state);
                };
                sendFlyout.Items.Add(item);
            }

            sendElement = new Button
            {
                Padding = new Thickness(10, 5, 10, 5),
                CornerRadius = new CornerRadius(999),
                Background = CreateBrush(ColorAppleBlueTint),
                BorderBrush = CreateBrush(Colors.Transparent),
                VerticalAlignment = VerticalAlignment.Center,
                Flyout = sendFlyout,
                Content = sendPillText,
            };
        }
        else
        {
            sendElement = new Border
            {
                Padding = new Thickness(10, 5, 10, 5),
                CornerRadius = new CornerRadius(999),
                Background = ResolveThemeBrush("MixerPillBgBrush"),
                VerticalAlignment = VerticalAlignment.Center,
                Child = sendPillText,
            };
        }

        Grid.SetColumn(sendElement, 3);
        headerGrid.Children.Add(sendElement);
        rootStack.Children.Add(headerGrid);

        // Row 1: Full-width Live Level Meter Bar
        var meterStack = new StackPanel { Spacing = 4 };
        var meterLabelGrid = new Grid();
        meterLabelGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        meterLabelGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var meterCaption = new TextBlock
        {
            Text = "LEVEL",
            FontSize = 10,
            FontWeight = FontWeights.SemiBold,
            CharacterSpacing = 50,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
        };
        var meterDbText = new TextBlock
        {
            Text = "-∞ dB",
            FontSize = 11,
            FontFamily = _monospaceFont,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
        };
        Grid.SetColumn(meterCaption, 0);
        Grid.SetColumn(meterDbText, 1);
        meterLabelGrid.Children.Add(meterCaption);
        meterLabelGrid.Children.Add(meterDbText);

        var meterScale = new ScaleTransform { ScaleX = state.Level, ScaleY = 1.0 };
        var meterFill = new Border
        {
            Height = 10,
            CornerRadius = new CornerRadius(5),
            Background = CreateBrush(ColorAppleGreen),
            RenderTransformOrigin = new global::Windows.Foundation.Point(0, 0.5),
            RenderTransform = meterScale,
        };
        var meterTrack = new Border
        {
            Height = 10,
            CornerRadius = new CornerRadius(5),
            Background = ResolveThemeBrush("MixerMeterTrackBrush"),
            Child = meterFill,
        };
        meterStack.Children.Add(meterLabelGrid);
        meterStack.Children.Add(meterTrack);
        rootStack.Children.Add(meterStack);

        // Row 2: Full-width Tick-Free Gain Slider (0–200% with 1% rounding + 100% snap)
        var gainStack = new StackPanel { Spacing = 4 };
        var gainHeader = new Grid();
        gainHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        gainHeader.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        var gainCaption = new TextBlock
        {
            Text = "Gain",
            FontSize = 11,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
        };
        var gainValueText = new TextBlock
        {
            Text = FormatGainPercent(state.GainPercent),
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            FontFamily = _monospaceFont,
            Foreground = GetGainTextBrush(state.GainPercent),
        };
        Grid.SetColumn(gainCaption, 0);
        Grid.SetColumn(gainValueText, 1);
        gainHeader.Children.Add(gainCaption);
        gainHeader.Children.Add(gainValueText);

        var gainSlider = new Slider
        {
            Minimum = MinGainPercent,
            Maximum = MaxGainPercent,
            StepFrequency = 1,
            TickPlacement = TickPlacement.None,
            Value = state.GainPercent,
            IsThumbToolTipEnabled = false,
            VerticalAlignment = VerticalAlignment.Center,
        };
        gainSlider.ValueChanged += (_, args) =>
        {
            if (_isUpdating)
            {
                return;
            }

            double snapped = SnapGainPercent(args.NewValue);
            if (Math.Abs(snapped - state.GainPercent) < 0.01)
            {
                return;
            }

            PushUndoSnapshot();
            state.GainPercent = snapped;

            if (Math.Abs(snapped - args.NewValue) > 0.01)
            {
                _isUpdating = true;
                try
                {
                    gainSlider.Value = snapped;
                }
                finally
                {
                    _isUpdating = false;
                }
            }

            gainValueText.Text = FormatGainPercent(snapped);
            gainValueText.Foreground = GetGainTextBrush(snapped);
            SyncPeerVisuals(state);
            SetStatusFooter($"{state.TrackName} gain set to {FormatGainPercent(snapped)}.");
            RaiseTrackChanged(state);
        };

        gainStack.Children.Add(gainHeader);
        gainStack.Children.Add(gainSlider);
        rootStack.Children.Add(gainStack);

        var visual = new TrackStripVisual(
            cardBorder,
            nameText,
            subtitleText,
            meterCaption,
            meterTrack,
            meterFill,
            meterScale,
            meterDbText,
            gainCaption,
            gainSlider,
            gainValueText,
            muteToggle,
            muteIcon,
            muteLabel,
            sendPillText,
            sendElement as Border);

        muteToggle.Click += (_, _) =>
        {
            if (_isUpdating)
            {
                return;
            }

            PushUndoSnapshot();
            state.IsMutedOrBypassed = muteToggle.IsChecked == true;
            ApplyMuteVisual(state, visual);
            ApplyMeterVisual(state, visual);
            SyncPeerVisuals(state);
            SetStatusFooter(state.IsMutedOrBypassed
                ? $"{state.TrackName} muted/bypassed."
                : $"{state.TrackName} active.");
            RaiseTrackChanged(state);
        };

        ApplyMuteVisual(state, visual);
        ApplyMeterVisual(state, visual);

        cardBorder.Child = rootStack;
        return visual;
    }

    private void BufferSizeComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_isInitialized || _isUpdating)
        {
            return;
        }

        ApplyBufferSizeFromComboBox(BufferSizeComboBox, SplitBufferComboBox);
    }

    private void SplitBufferComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_isInitialized || _isUpdating)
        {
            return;
        }

        ApplyBufferSizeFromComboBox(SplitBufferComboBox, BufferSizeComboBox);
    }

    private void ApplyBufferSizeFromComboBox(ComboBox? source, ComboBox? mirror)
    {
        if (source?.SelectedItem is ComboBoxItem item &&
            item.Tag is string tag &&
            int.TryParse(tag, NumberStyles.Integer, CultureInfo.InvariantCulture, out int frames))
        {
            _bufferSizeFrames = frames;
            bool prev = _isUpdating;
            _isUpdating = true;
            try
            {
                SyncComboBoxByTag(mirror, tag);
            }
            finally
            {
                _isUpdating = prev;
            }

            if (BufferFooterText is not null)
            {
                BufferFooterText.Text = $"48 kHz · {frames} f";
            }

            if (SplitBufferFooterText is not null)
            {
                SplitBufferFooterText.Text = $"{frames}f · 48 kHz";
            }

            SetStatusFooter($"Buffer size set to {frames} frames.");
            BufferSizeChanged?.Invoke(this, frames);
        }
    }

    private void PresetComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_isInitialized || _isUpdating)
        {
            return;
        }

        ApplyPresetFromComboBox(PresetComboBox, SplitPresetComboBox);
    }

    private void SplitPresetComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_isInitialized || _isUpdating)
        {
            return;
        }

        ApplyPresetFromComboBox(SplitPresetComboBox, PresetComboBox);
    }

    private void ApplyPresetFromComboBox(ComboBox? source, ComboBox? mirror)
    {
        if (source?.SelectedItem is ComboBoxItem item &&
            item.Tag is string presetName)
        {
            PushUndoSnapshot();
            _selectedPreset = presetName;
            bool prev = _isUpdating;
            _isUpdating = true;
            try
            {
                SyncComboBoxByTag(mirror, presetName);
            }
            finally
            {
                _isUpdating = prev;
            }

            ApplyPresetDefaults(presetName);
            SetStatusFooter($"Applied preset \"{presetName}\".");
            PresetChanged?.Invoke(this, presetName);
        }
    }

    private void UndoResetButton_Click(object sender, RoutedEventArgs e)
    {
        if (_undoStack.Count > 0)
        {
            var snapshot = _undoStack.Pop();
            RestoreSnapshot(snapshot);
            SetStatusFooter("Restored previous mixer state.");
        }
        else
        {
            ResetAllTracksToDefaults();
            SetStatusFooter("Reset all tracks to 100% unity gain and unmuted.");
        }

        UpdateUndoButtonLabel();
        ResetRequested?.Invoke(this, EventArgs.Empty);
    }

    private void SetStatusFooter(string message)
    {
        if (StatusFooterText is not null)
        {
            StatusFooterText.Text = message;
        }

        if (SplitStatusFooterText is not null)
        {
            SplitStatusFooterText.Text = message;
        }
    }

    private void ApplyPresetDefaults(string presetName)
    {
        _isUpdating = true;
        try
        {
            foreach (var state in _tracks.Values)
            {
                state.GainPercent = presetName switch
                {
                    "Voice Clarity" when state.TrackKey == InputTrackKey => 115.0,
                    "Broadcast Warm" when state.TrackKey == InputTrackKey => 120.0,
                    "Broadcast Warm" when state.TrackKey == MasterBus1TrackKey => 105.0,
                    "Low Latency Monitor" when state.TrackKey == SidetoneTrackKey => 90.0,
                    _ => DefaultGainPercent,
                };
                state.IsMutedOrBypassed = false;

                if (_visuals.TryGetValue(state.TrackKey, out var visual))
                {
                    SyncVisualFromState(state, visual);
                }

                SyncPeerVisuals(state);
            }
        }
        finally
        {
            _isUpdating = false;
        }

        foreach (var state in _tracks.Values)
        {
            RaiseTrackChanged(state);
        }
    }

    private void ResetAllTracksToDefaults()
    {
        _isUpdating = true;
        try
        {
            PresetComboBox.SelectedIndex = 0;
            SplitPresetComboBox.SelectedIndex = 0;
            _selectedPreset = "Default Flat";

            foreach (var state in _tracks.Values)
            {
                state.GainPercent = DefaultGainPercent;
                state.IsMutedOrBypassed = false;
                if (state.TrackKey == InputTrackKey)
                {
                    state.SendRouteLabel = "IN → M1 (AUD)";
                }
                else if (!state.IsFixed)
                {
                    state.SendRouteLabel = "USR → M1 (AUD)";
                }

                if (_visuals.TryGetValue(state.TrackKey, out var visual))
                {
                    SyncVisualFromState(state, visual);
                }

                SyncPeerVisuals(state);
            }
        }
        finally
        {
            _isUpdating = false;
        }

        foreach (var state in _tracks.Values)
        {
            RaiseTrackChanged(state);
        }
    }

    private void PushUndoSnapshot()
    {
        if (_undoStack.Count >= MaxUndoHistory)
        {
            var items = _undoStack.ToArray();
            _undoStack.Clear();
            for (int i = Math.Min(items.Length - 1, MaxUndoHistory - 2); i >= 0; i--)
            {
                _undoStack.Push(items[i]);
            }
        }

        var snapshot = new Dictionary<string, TrackSnapshot>(_tracks.Count, StringComparer.Ordinal);
        foreach (var pair in _tracks)
        {
            snapshot[pair.Key] = new TrackSnapshot(
                pair.Value.GainPercent,
                pair.Value.IsMutedOrBypassed,
                pair.Value.SendRouteLabel);
        }

        _undoStack.Push(snapshot);
        UpdateUndoButtonLabel();
    }

    private void RestoreSnapshot(Dictionary<string, TrackSnapshot> snapshot)
    {
        _isUpdating = true;
        try
        {
            foreach (var pair in snapshot)
            {
                if (_tracks.TryGetValue(pair.Key, out var state))
                {
                    state.GainPercent = pair.Value.GainPercent;
                    state.IsMutedOrBypassed = pair.Value.IsMutedOrBypassed;
                    state.SendRouteLabel = pair.Value.SendRouteLabel;

                    if (_visuals.TryGetValue(pair.Key, out var visual))
                    {
                        SyncVisualFromState(state, visual);
                    }

                    SyncPeerVisuals(state);
                }
            }
        }
        finally
        {
            _isUpdating = false;
        }

        foreach (var pair in snapshot)
        {
            if (_tracks.TryGetValue(pair.Key, out var state))
            {
                RaiseTrackChanged(state);
            }
        }
    }

    private void SyncVisualFromState(TrackStripState state, TrackStripVisual visual)
    {
        visual.GainSlider.Value = state.GainPercent;
        visual.GainValueText.Text = FormatGainPercent(state.GainPercent);
        visual.GainValueText.Foreground = GetGainTextBrush(state.GainPercent);
        visual.MuteToggle.IsChecked = state.IsMutedOrBypassed;
        visual.SendPillText.Text = state.SendRouteLabel;
        if (state.CanEditSendRoute)
        {
            visual.SendPillText.Foreground = string.Equals(state.SendRouteLabel, "Send Off", StringComparison.Ordinal)
                ? ResolveThemeBrush("MixerMutedTextBrush")
                : CreateBrush(ColorAppleBlue);
        }

        ApplyMuteVisual(state, visual);
        ApplyMeterVisual(state, visual);
    }

    private void ApplyMuteVisual(TrackStripState state, TrackStripVisual visual)
    {
        bool muted = state.IsMutedOrBypassed;
        visual.MuteIcon.Glyph = muted ? "\uE74F" : "\uE767";
        visual.MuteLabel.Text = GetMuteButtonLabel(state);

        if (muted)
        {
            visual.MuteToggle.Background = CreateBrush(state.IsFixed ? ColorAppleOrangeTint : ColorAppleRedTint);
            visual.MuteToggle.Foreground = CreateBrush(state.IsFixed ? ColorAppleOrange : ColorAppleRed);
            visual.MuteToggle.BorderBrush = CreateBrush(state.IsFixed ? ColorAppleOrange : ColorAppleRed);
        }
        else
        {
            visual.MuteToggle.Background = ResolveThemeBrush("MixerPillBgBrush");
            visual.MuteToggle.Foreground = ResolveThemeBrush("MixerPrimaryTextBrush");
            visual.MuteToggle.BorderBrush = CreateBrush(Colors.Transparent);
        }
    }

    private void ApplyMeterVisual(TrackStripState state, TrackStripVisual visual)
    {
        float effectiveLevel = state.IsMutedOrBypassed ? 0f : state.Level;
        visual.MeterScale.ScaleX = effectiveLevel;

        if (state.IsMutedOrBypassed)
        {
            SetBorderBackgroundColor(visual.MeterFill, ColorMutedGray);
            visual.MeterDbText.Text = "MUTED";
            return;
        }

        global::Windows.UI.Color levelColor = effectiveLevel switch
        {
            >= 0.85f => ColorAppleRed,
            >= 0.65f => ColorAppleYellow,
            _ => ColorAppleGreen,
        };
        SetBorderBackgroundColor(visual.MeterFill, levelColor);

        if (effectiveLevel <= 0.001f)
        {
            visual.MeterDbText.Text = "-∞ dB";
        }
        else
        {
            double db = 20.0 * Math.Log10(effectiveLevel);
            visual.MeterDbText.Text = string.Create(CultureInfo.InvariantCulture, $"{db:0.0} dB");
        }
    }

    private void RefreshSelectionBorders()
    {
        foreach (var pair in _visuals)
        {
            bool selected = string.Equals(pair.Key, _selectedTrackKey, StringComparison.Ordinal);
            pair.Value.CardBorder.Background = ResolveThemeBrush(selected ? "MixerSelectedCardBgBrush" : "MixerCardBgBrush");
            pair.Value.CardBorder.BorderBrush = ResolveThemeBrush(selected ? "MixerSelectedBorderBrush" : "MixerCardBorderBrush");
        }

        foreach (var pair in _sidebarVisuals)
        {
            bool selected = string.Equals(pair.Key, _selectedTrackKey, StringComparison.Ordinal);
            ApplySidebarRowSelection(pair.Value, selected);
        }
    }

    private void RebuildSplitSidebar()
    {
        if (SplitFixedTracksPanel is null || SplitRemoteTracksPanel is null)
        {
            return;
        }

        _sidebarVisuals.Clear();
        SplitFixedTracksPanel.Children.Clear();
        SplitRemoteTracksPanel.Children.Clear();

        foreach (string key in _fixedOrder)
        {
            if (_tracks.TryGetValue(key, out var state))
            {
                SidebarRowVisual row = CreateSidebarRowVisual(state);
                _sidebarVisuals[key] = row;
                SplitFixedTracksPanel.Children.Add(row.RowBorder);
            }
        }

        foreach (string key in _remoteOrder)
        {
            if (_tracks.TryGetValue(key, out var state))
            {
                SidebarRowVisual row = CreateSidebarRowVisual(state);
                _sidebarVisuals[key] = row;
                SplitRemoteTracksPanel.Children.Add(row.RowBorder);
            }
        }

        if (SplitRemoteSection is not null)
        {
            SplitRemoteSection.Visibility = _remoteOrder.Count > 0 ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    private SidebarRowVisual CreateSidebarRowVisual(TrackStripState state)
    {
        bool isSelected = string.Equals(_selectedTrackKey, state.TrackKey, StringComparison.Ordinal);
        var (badgeBg, badgeFg) = GetBadgePalette(state.Badge);

        var badgeText = new TextBlock
        {
            Text = state.Badge,
            FontSize = 10,
            FontWeight = FontWeights.Bold,
            FontFamily = _monospaceFont,
            Foreground = isSelected ? ResolveThemeBrush("MixerAccentBrush") : badgeFg,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var badgeBorder = new Border
        {
            Width = 34,
            Height = 24,
            CornerRadius = new CornerRadius(6),
            Background = isSelected
                ? CreateBrush(global::Windows.UI.Color.FromArgb(0xEB, 0xFF, 0xFF, 0xFF))
                : badgeBg,
            VerticalAlignment = VerticalAlignment.Center,
            Child = badgeText,
        };

        var nameText = new TextBlock
        {
            Text = state.TrackName,
            FontSize = 13,
            FontWeight = FontWeights.Medium,
            Foreground = isSelected ? CreateBrush(Colors.White) : ResolveThemeBrush("MixerPrimaryTextBrush"),
            TextTrimming = TextTrimming.CharacterEllipsis,
            MaxLines = 1,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var muteDot = new Border
        {
            Width = 7,
            Height = 7,
            CornerRadius = new CornerRadius(4),
            Background = CreateBrush(state.IsFixed ? ColorAppleOrange : ColorAppleRed),
            Visibility = state.IsMutedOrBypassed ? Visibility.Visible : Visibility.Collapsed,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var levelScale = new ScaleTransform
        {
            ScaleX = state.IsMutedOrBypassed ? 0f : state.Level,
            ScaleY = 1.0,
        };
        var miniMeter = new Border
        {
            Height = 2,
            CornerRadius = new CornerRadius(1),
            Background = ResolveThemeBrush("MixerMeterTrackBrush"),
            Margin = new Thickness(0, 3, 0, 0),
            Child = new Border
            {
                Height = 2,
                CornerRadius = new CornerRadius(1),
                Background = isSelected ? CreateBrush(global::Windows.UI.Color.FromArgb(0xCC, 0xFF, 0xFF, 0xFF)) : CreateBrush(ColorAppleGreen),
                RenderTransformOrigin = new global::Windows.Foundation.Point(0, 0.5),
                RenderTransform = levelScale,
            },
        };

        var infoStack = new StackPanel { VerticalAlignment = VerticalAlignment.Center };
        var topRow = new Grid { ColumnSpacing = 6 };
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        topRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        Grid.SetColumn(nameText, 0);
        Grid.SetColumn(muteDot, 1);
        topRow.Children.Add(nameText);
        topRow.Children.Add(muteDot);
        infoStack.Children.Add(topRow);
        infoStack.Children.Add(miniMeter);

        var rowGrid = new Grid { ColumnSpacing = 10 };
        rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetColumn(badgeBorder, 0);
        Grid.SetColumn(infoStack, 1);
        rowGrid.Children.Add(badgeBorder);
        rowGrid.Children.Add(infoStack);

        var rowBorder = new Border
        {
            CornerRadius = new CornerRadius(10),
            Padding = new Thickness(10, 7, 10, 7),
            Background = isSelected ? ResolveThemeBrush("MixerAccentBrush") : CreateBrush(Colors.Transparent),
            Child = rowGrid,
        };
        rowBorder.PointerPressed += (_, _) =>
        {
            if (string.Equals(_selectedTrackKey, state.TrackKey, StringComparison.Ordinal))
            {
                return;
            }

            _selectedTrackKey = state.TrackKey;
            RefreshSelectionBorders();
            RebuildSplitDetailPane();
        };

        return new SidebarRowVisual(state.TrackKey, state.Badge, rowBorder, badgeBorder, badgeText, nameText, muteDot, levelScale);
    }

    private void ApplySidebarRowSelection(SidebarRowVisual row, bool selected)
    {
        var (defaultBg, defaultFg) = GetBadgePalette(row.Badge);
        row.RowBorder.Background = selected ? ResolveThemeBrush("MixerAccentBrush") : CreateBrush(Colors.Transparent);
        row.BadgeBorder.Background = selected
            ? CreateBrush(global::Windows.UI.Color.FromArgb(0xEB, 0xFF, 0xFF, 0xFF))
            : defaultBg;
        row.BadgeText.Foreground = selected ? ResolveThemeBrush("MixerAccentBrush") : defaultFg;
        row.NameText.Foreground = selected ? CreateBrush(Colors.White) : ResolveThemeBrush("MixerPrimaryTextBrush");
        if (_tracks.TryGetValue(row.TrackKey, out var state))
        {
            row.MuteDot.Visibility = state.IsMutedOrBypassed ? Visibility.Visible : Visibility.Collapsed;
        }
    }

    private void RebuildSplitDetailPane()
    {
        if (SplitDetailContentPanel is null)
        {
            return;
        }

        SplitDetailContentPanel.Children.Clear();
        _splitDetailVisual = null;
        _splitDetailTrackKey = null;

        if (!_tracks.TryGetValue(_selectedTrackKey, out var state))
        {
            return;
        }

        if (SplitDetailTrackTitleText is not null)
        {
            SplitDetailTrackTitleText.Text = state.TrackName;
        }

        TrackStripVisual detailCard = CreateSplitDetailTrackCard(state);
        _splitDetailVisual = detailCard;
        _splitDetailTrackKey = state.TrackKey;
        SplitDetailContentPanel.Children.Add(detailCard.CardBorder);

        // Inline DSP rack / plugin chain card (actions stay inside the card, never top-right toolbar).
        var rackCard = new Border
        {
            CornerRadius = new CornerRadius(12),
            BorderThickness = new Thickness(1),
            Padding = new Thickness(14, 12, 14, 12),
            Background = ResolveThemeBrush("MixerCardBgBrush"),
            BorderBrush = ResolveThemeBrush("MixerCardBorderBrush"),
        };
        var rackGrid = new Grid { ColumnSpacing = 12 };
        rackGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        rackGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var rackInfo = new StackPanel { Spacing = 2, VerticalAlignment = VerticalAlignment.Center };
        rackInfo.Children.Add(new TextBlock
        {
            Text = "PLUGIN CHAIN",
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            CharacterSpacing = 60,
            Foreground = ResolveThemeBrush("MixerMutedTextBrush"),
        });
        rackInfo.Children.Add(new TextBlock
        {
            Text = _activeRackSlotCount > 0
                ? $"{_activeRackSlotCount} active DSP slot{(_activeRackSlotCount == 1 ? string.Empty : "s")} · Edit inline slots in Audio Rack."
                : "No DSP plugins configured on this rack. Open Audio Rack to insert plugins.",
            FontSize = 12,
            TextWrapping = TextWrapping.Wrap,
            Foreground = ResolveThemeBrush("MixerPrimaryTextBrush"),
        });

        var inlineEditButton = new Button
        {
            Padding = new Thickness(10, 6, 10, 6),
            CornerRadius = new CornerRadius(8),
            VerticalAlignment = VerticalAlignment.Center,
            Content = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 6,
                Children =
                {
                    new FontIcon { Glyph = "\uE9E9", FontSize = 12, VerticalAlignment = VerticalAlignment.Center },
                    new TextBlock { Text = "Open Rack…", FontSize = 12, FontWeight = FontWeights.Medium, VerticalAlignment = VerticalAlignment.Center },
                },
            },
        };
        inlineEditButton.Click += EditRackButton_Click;

        Grid.SetColumn(rackInfo, 0);
        Grid.SetColumn(inlineEditButton, 1);
        rackGrid.Children.Add(rackInfo);
        rackGrid.Children.Add(inlineEditButton);
        rackCard.Child = rackGrid;
        SplitDetailContentPanel.Children.Add(rackCard);
    }

    private void SyncPeerVisuals(TrackStripState state)
    {
        bool prev = _isUpdating;
        _isUpdating = true;
        try
        {
            if (_visuals.TryGetValue(state.TrackKey, out var legacyVisual))
            {
                SyncVisualFromState(state, legacyVisual);
            }

            if (_splitDetailVisual is not null && string.Equals(_splitDetailTrackKey, state.TrackKey, StringComparison.Ordinal))
            {
                SyncVisualFromState(state, _splitDetailVisual);
            }

            if (_sidebarVisuals.TryGetValue(state.TrackKey, out var sidebarVisual))
            {
                sidebarVisual.MuteDot.Visibility = state.IsMutedOrBypassed ? Visibility.Visible : Visibility.Collapsed;
                sidebarVisual.LevelScale.ScaleX = state.IsMutedOrBypassed ? 0f : state.Level;
            }
        }
        finally
        {
            _isUpdating = prev;
        }
    }

    private void UpdateHeaderSummary()
    {
        int remoteCount = _remoteOrder.Count;
        string trackWord = remoteCount == 1 ? "remote track" : "remote tracks";
        SubtitleText.Text = $"4 fixed buses · {remoteCount} {trackWord} · 48 kHz";
        RemoteCountText.Text = $"{remoteCount} connected";
    }

    private void UpdateUndoButtonLabel()
    {
        string label = _undoStack.Count > 0 ? $"Undo ({_undoStack.Count})" : "Reset";
        UndoResetLabel.Text = label;
        if (SplitUndoResetLabel is not null)
        {
            SplitUndoResetLabel.Text = label;
        }
    }

    private void RaiseTrackChanged(TrackStripState state)
    {
        TrackChanged?.Invoke(
            this,
            new AudioMixerTrackChangedEventArgs(
                state.TrackKey,
                state.Badge,
                state.TrackName,
                state.GainPercent,
                state.IsMutedOrBypassed,
                state.SendRouteLabel));
    }

    private void RefreshThemeBrushes()
    {
        foreach (var pair in _visuals)
        {
            if (!_tracks.TryGetValue(pair.Key, out var state))
            {
                continue;
            }

            var visual = pair.Value;
            bool selected = string.Equals(pair.Key, _selectedTrackKey, StringComparison.Ordinal);
            visual.CardBorder.Background = ResolveThemeBrush(selected ? "MixerSelectedCardBgBrush" : "MixerCardBgBrush");
            visual.CardBorder.BorderBrush = ResolveThemeBrush(selected ? "MixerSelectedBorderBrush" : "MixerCardBorderBrush");
            visual.NameText.Foreground = ResolveThemeBrush("MixerPrimaryTextBrush");
            visual.SubtitleText.Foreground = ResolveThemeBrush("MixerMutedTextBrush");
            visual.MeterCaption.Foreground = ResolveThemeBrush("MixerMutedTextBrush");
            visual.MeterDbText.Foreground = ResolveThemeBrush("MixerMutedTextBrush");
            visual.MeterTrack.Background = ResolveThemeBrush("MixerMeterTrackBrush");
            visual.GainCaption.Foreground = ResolveThemeBrush("MixerMutedTextBrush");
            visual.GainValueText.Foreground = GetGainTextBrush(state.GainPercent);
            if (visual.SendStaticBorder is not null)
            {
                visual.SendStaticBorder.Background = ResolveThemeBrush("MixerPillBgBrush");
            }

            if (!state.CanEditSendRoute || string.Equals(state.SendRouteLabel, "Send Off", StringComparison.Ordinal))
            {
                visual.SendPillText.Foreground = ResolveThemeBrush("MixerMutedTextBrush");
            }

            ApplyMuteVisual(state, visual);
        }

        foreach (var pair in _sidebarVisuals)
        {
            ApplySidebarRowSelection(pair.Value, string.Equals(pair.Key, _selectedTrackKey, StringComparison.Ordinal));
        }

        if (!_showsBackButton)
        {
            RebuildSplitDetailPane();
        }
    }

    private Brush ResolveThemeBrush(string resourceKey)
    {
        string themeKey = ActualTheme == ElementTheme.Light ? "Light" : "Dark";
        if (Resources.ThemeDictionaries.TryGetValue(themeKey, out object? dictObj) &&
            dictObj is ResourceDictionary themeDict &&
            themeDict.TryGetValue(resourceKey, out object? themedValue) &&
            themedValue is Brush themedBrush)
        {
            return themedBrush;
        }

        if (Resources.TryGetValue(resourceKey, out object? value) && value is Brush brush)
        {
            return brush;
        }

        return CreateBrush(Colors.Transparent);
    }

    private Brush GetGainTextBrush(double gainPercent) =>
        gainPercent > DefaultGainPercent + 0.5
            ? CreateBrush(ColorAppleOrange)
            : ResolveThemeBrush("MixerPrimaryTextBrush");

    private static (Brush Background, Brush Foreground) GetBadgePalette(string badge) =>
        badge switch
        {
            "IN" => (CreateBrush(ColorAppleBlue), CreateBrush(Colors.White)),
            "MON" => (CreateBrush(ColorAppleIndigoTint), CreateBrush(ColorAppleIndigo)),
            "M1" => (CreateBrush(ColorAppleBlueTint), CreateBrush(ColorAppleBlue)),
            "M2" => (CreateBrush(ColorAppleCyanTint), CreateBrush(ColorAppleCyan)),
            _ => (CreateBrush(ColorAppleOrangeTint), CreateBrush(ColorAppleOrange)),
        };

    private static string GetMuteButtonLabel(TrackStripState state) =>
        state.IsMutedOrBypassed
            ? (state.IsFixed ? "Bypassed" : "Muted")
            : (state.IsFixed ? "Active" : "Mute");

    private static double ClampGain(double gainPercent) =>
        Math.Clamp(gainPercent, MinGainPercent, MaxGainPercent);

    private static double SnapGainPercent(double rawPercent) =>
        VolumeSliderMath.SnapPercent(rawPercent, MinGainPercent, MaxGainPercent, DefaultGainPercent);

    private static string FormatGainPercent(double gainPercent) =>
        VolumeSliderMath.FormatPercent(gainPercent);

    private static SolidColorBrush CreateBrush(global::Windows.UI.Color color) => new(color);

    private static void SetBorderBackgroundColor(Border border, global::Windows.UI.Color color)
    {
        if (border.Background is SolidColorBrush existing && existing.Color.Equals(color))
        {
            return;
        }

        border.Background = CreateBrush(color);
    }

    private sealed class TrackStripState
    {
        public TrackStripState(
            string trackKey,
            string badge,
            string trackName,
            string subtitle,
            bool isFixed,
            bool canEditSendRoute,
            IReadOnlyList<string> sendOptions,
            string sendRouteLabel)
        {
            TrackKey = trackKey;
            Badge = badge;
            TrackName = trackName;
            Subtitle = subtitle;
            IsFixed = isFixed;
            CanEditSendRoute = canEditSendRoute;
            SendOptions = sendOptions;
            SendRouteLabel = sendRouteLabel;
        }

        public string TrackKey { get; }

        public string Badge { get; }

        public string TrackName { get; set; }

        public string Subtitle { get; }

        public bool IsFixed { get; }

        public bool CanEditSendRoute { get; }

        public IReadOnlyList<string> SendOptions { get; }

        public double GainPercent { get; set; } = DefaultGainPercent;

        public bool IsMutedOrBypassed { get; set; }

        public float Level { get; set; }

        public string SendRouteLabel { get; set; }
    }

    private sealed record TrackSnapshot(double GainPercent, bool IsMutedOrBypassed, string SendRouteLabel);

    private sealed record SidebarRowVisual(
        string TrackKey,
        string Badge,
        Border RowBorder,
        Border BadgeBorder,
        TextBlock BadgeText,
        TextBlock NameText,
        Border MuteDot,
        ScaleTransform LevelScale);

    private sealed class TrackStripVisual
    {
        public TrackStripVisual(
            Border cardBorder,
            TextBlock nameText,
            TextBlock subtitleText,
            TextBlock meterCaption,
            Border meterTrack,
            Border meterFill,
            ScaleTransform meterScale,
            TextBlock meterDbText,
            TextBlock gainCaption,
            Slider gainSlider,
            TextBlock gainValueText,
            ToggleButton muteToggle,
            FontIcon muteIcon,
            TextBlock muteLabel,
            TextBlock sendPillText,
            Border? sendStaticBorder)
        {
            CardBorder = cardBorder;
            NameText = nameText;
            SubtitleText = subtitleText;
            MeterCaption = meterCaption;
            MeterTrack = meterTrack;
            MeterFill = meterFill;
            MeterScale = meterScale;
            MeterDbText = meterDbText;
            GainCaption = gainCaption;
            GainSlider = gainSlider;
            GainValueText = gainValueText;
            MuteToggle = muteToggle;
            MuteIcon = muteIcon;
            MuteLabel = muteLabel;
            SendPillText = sendPillText;
            SendStaticBorder = sendStaticBorder;
        }

        public Border CardBorder { get; }

        public TextBlock NameText { get; }

        public TextBlock SubtitleText { get; }

        public TextBlock MeterCaption { get; }

        public Border MeterTrack { get; }

        public Border MeterFill { get; }

        public ScaleTransform MeterScale { get; }

        public TextBlock MeterDbText { get; }

        public TextBlock GainCaption { get; }

        public Slider GainSlider { get; }

        public TextBlock GainValueText { get; }

        public ToggleButton MuteToggle { get; }

        public FontIcon MuteIcon { get; }

        public TextBlock MuteLabel { get; }

        public TextBlock SendPillText { get; }

        public Border? SendStaticBorder { get; }
    }
}
