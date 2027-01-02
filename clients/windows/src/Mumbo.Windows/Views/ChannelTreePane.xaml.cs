using System.Text;
using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Microsoft.UI.Xaml.Shapes;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.MacControls;
using Mumbo.Windows.Services;
using Mumbo.Windows.Theme;
using global::Windows.ApplicationModel.DataTransfer;
using global::Windows.Foundation;
using global::Windows.System;

namespace Mumbo.Windows.Views;

/// <summary>Event args raised when the user drops or picks a destination channel for a participant move.</summary>
public sealed class ParticipantMoveRequestEventArgs(
    string sourceChannelId,
    string targetChannelId,
    string identity,
    string displayName,
    bool isLocal) : EventArgs
{
    public string SourceChannelId { get; } = sourceChannelId;
    public string TargetChannelId { get; } = targetChannelId;
    public string Identity { get; } = identity;
    public string DisplayName { get; } = displayName;
    public bool IsLocal { get; } = isLocal;
}

/// <summary>Event args raised when the user selects "Move to Channel…" from a participant context menu.</summary>
public sealed class ParticipantMovePickerRequestEventArgs(
    string sourceChannelId,
    ParticipantState participant) : EventArgs
{
    public string SourceChannelId { get; } = sourceChannelId;
    public ParticipantState Participant { get; } = participant;
}

/// <summary>Event args raised when the user clicks a participant row or selects "View Profile".</summary>
public sealed class ParticipantProfileRequestedEventArgs(
    ParticipantState participant,
    FrameworkElement anchorElement) : EventArgs
{
    public ParticipantState Participant { get; } = participant;
    public FrameworkElement AnchorElement { get; } = anchorElement;
}

/// <summary>
/// NeoMumble-aligned hierarchical channel tree pane for WinUI 3.
/// Replicates NeoMumble's compact macOS <c>ChannelView.swift</c> and <c>ChannelListView.swift</c>
/// with live channel/participant search filtering, expand/collapse chevrons, semantic green active
/// channel highlight pills, inline participant rows with speaking rings and status badges,
/// and native <see cref="MenuFlyout"/> context menus.
/// </summary>
public sealed partial class ChannelTreePane : UserControl
{
    private const double DesktopIndentUnit = 14.0;
    private const double ParticipantExtraIndent = 18.0;
    private const int MaxVisualIndentDepth = 6;
    private const double RowCornerRadius = 12.0;
    private const double RowMinHeight = 32.0;

    // NeoMumble Apple HIG Dark semantic palette (ARGB)
    private static readonly SolidColorBrush BrushGreenLight = BrushFromArgb(0xFF, 0, 0x83, 0x45);
    private SolidColorBrush BrushGreen => ActualTheme == ElementTheme.Light ? BrushGreenLight : BrushGreenDark;
    private static readonly SolidColorBrush BrushGreenDark = BrushFromArgb(0xFF, 0x30, 0xD1, 0x58);
    private static readonly SolidColorBrush BrushYellow = BrushFromArgb(0xFF, 0xFF, 0xD6, 0x0A);
    private static readonly SolidColorBrush BrushOrange = BrushFromArgb(0xFF, 0xFF, 0x9F, 0x0A);
    private static readonly SolidColorBrush BrushRed = BrushFromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly SolidColorBrush BrushLiveRed = BrushFromArgb(0xFF, 0xEB, 0x38, 0x45);
    private static readonly SolidColorBrush BrushBlue = BrushFromArgb(0xFF, 0x0A, 0x84, 0xFF);
    private static readonly SolidColorBrush BrushPrimaryTextLight = BrushFromArgb(0xFF, 0x19, 0x19, 0x1B);
    private SolidColorBrush BrushPrimaryText => ActualTheme == ElementTheme.Light ? BrushPrimaryTextLight : BrushPrimaryTextDark;
    private static readonly SolidColorBrush BrushPrimaryTextDark = BrushFromArgb(0xFF, 0xEC, 0xEC, 0xEF);
    private static readonly SolidColorBrush BrushMutedLight = BrushFromArgb(0xFF, 0x68, 0x68, 0x70);
    private SolidColorBrush BrushMuted => ActualTheme == ElementTheme.Light ? BrushMutedLight : BrushMutedDark;
    private static readonly SolidColorBrush BrushMutedDark = BrushFromArgb(0xFF, 0xB0, 0xB0, 0xB4);

    // Text on the blue row of the joined channel (recalibrated #942: #00602F Light 4.95:1 / #7FFFB8 Dark 4.58:1).
    private static readonly SolidColorBrush BrushActiveTextLight = BrushFromArgb(0xFF, 0x00, 0x60, 0x2F);
    private static readonly SolidColorBrush BrushActiveTextDark = BrushFromArgb(0xFF, 0x7F, 0xFF, 0xB8);
    private SolidColorBrush BrushActiveText => ActualTheme == ElementTheme.Light ? BrushActiveTextLight : BrushActiveTextDark;
    private static readonly SolidColorBrush BrushSwitchingChannelBg = BrushFromArgb(0x24, 0x0A, 0x84, 0xFF);
    private static readonly SolidColorBrush BrushSwitchingChannelBorder = BrushFromArgb(0x80, 0x0A, 0x84, 0xFF);

    private static readonly SolidColorBrush BrushDropTargetBgDark = BrushFromArgb(0x28, 0x0A, 0x84, 0xFF);
    private static readonly SolidColorBrush BrushDropTargetBorderDark = BrushFromArgb(0xFF, 0x0A, 0x84, 0xFF);
    private static readonly SolidColorBrush BrushDropTargetBgLight = BrushFromArgb(0x24, 0x00, 0x7A, 0xFF);
    private static readonly SolidColorBrush BrushDropTargetBorderLight = BrushFromArgb(0xFF, 0x00, 0x7A, 0xFF);

    private static readonly SolidColorBrush BrushPillBgLight = BrushFromArgb(0x16, 0, 0, 0);
    private SolidColorBrush BrushPillBg => ActualTheme == ElementTheme.Light ? BrushPillBgLight : BrushPillBgDark;
    private static readonly SolidColorBrush BrushPillBgDark = BrushFromArgb(0x1F, 0xFF, 0xFF, 0xFF);
    // Unread badge colors: Light & Dark #D70015 (5.38:1 vs #FFFFFF) match MumboAccentPalette.UnreadBadgeRedLight / UnreadBadgeRedDark.
    private static readonly SolidColorBrush BrushUnreadLightBg = BrushFromArgb(
        0xFF, MumboAccentPalette.UnreadBadgeRedLight.R, MumboAccentPalette.UnreadBadgeRedLight.G, MumboAccentPalette.UnreadBadgeRedLight.B);
    private static readonly SolidColorBrush BrushUnreadDarkBg = BrushFromArgb(
        0xFF, MumboAccentPalette.UnreadBadgeRedDark.R, MumboAccentPalette.UnreadBadgeRedDark.G, MumboAccentPalette.UnreadBadgeRedDark.B);
    private static readonly SolidColorBrush BrushMentionBadgeBg = BrushFromArgb(
        MentionUiTokens.BadgeFill.A, MentionUiTokens.BadgeFill.R, MentionUiTokens.BadgeFill.G, MentionUiTokens.BadgeFill.B);
    private static readonly SolidColorBrush BrushDmUnreadBg = BrushFromArgb(
        DirectMessageUiTokens.UnreadBadgeFill.A, DirectMessageUiTokens.UnreadBadgeFill.R, DirectMessageUiTokens.UnreadBadgeFill.G, DirectMessageUiTokens.UnreadBadgeFill.B);
    private static readonly SolidColorBrush BrushWhite = new(Colors.White);
    private static readonly SolidColorBrush BrushTransparent = new(Colors.Transparent);
    private static readonly global::Windows.UI.Color ColorSpeakingGlowDark = global::Windows.UI.Color.FromArgb(0xB8, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color ColorSpeakingGlowLight = global::Windows.UI.Color.FromArgb(0xB8, 0x34, 0xC7, 0x59);
    private static readonly global::Windows.UI.Color ColorSpeakingGlowAvatarDark = global::Windows.UI.Color.FromArgb(0xAD, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color ColorSpeakingGlowAvatarLight = global::Windows.UI.Color.FromArgb(0xAD, 0x34, 0xC7, 0x59);
    private static readonly global::Windows.UI.Color ColorSpeakingGlowFadeDark = global::Windows.UI.Color.FromArgb(0x00, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color ColorSpeakingGlowFadeLight = global::Windows.UI.Color.FromArgb(0x00, 0x34, 0xC7, 0x59);

    private static readonly IReadOnlyList<ParticipantState> EmptyParticipants = [];

    private string? _lastChannelTapId;
    private long _lastChannelTapTimeMs;

    [System.Runtime.InteropServices.DllImport("user32.dll")]
    private static extern uint GetDoubleClickTime();

    private readonly HashSet<string> _collapsedChannelIds = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> _prevUnreadCounts = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> _prevMentionCounts = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> _prevLiveCounts = new(StringComparer.Ordinal);
    private readonly Dictionary<string, int> _prevDmUnreadCounts = new(StringComparer.Ordinal);
    private int _prevDirectTotalUnread;
    private string? _justToggledChannelId;
    private bool _justToggledChannelWasCollapsed;
    private bool _justToggledDirectSection;
    private bool _justToggledDirectWasExpanded;
    private readonly Dictionary<(string ChannelId, string Identity), ParticipantRowVisual> _participantVisuals = new();
    private readonly Dictionary<string, CachedTreeRow> _rowCacheByKey = new(StringComparer.Ordinal);
    private readonly SidebarSearchState _searchState = new();

    // Patches a channel row's selection look in place. Replacing the row between the two clicks of a
    // double-click would break WinUI's tap recognition.
    private readonly Dictionary<string, Action<bool>> _channelSelectionSetters = new(StringComparer.Ordinal);

    private sealed record CachedTreeRow(
        string Signature,
        UIElement Element,
        (string ChannelId, string Identity)? ParticipantKey);

    private IReadOnlyList<ChannelNode> _channelTree = [];
    private List<Channel> _flatChannels = [];
    private IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> _participantsByChannel =
        new Dictionary<string, IReadOnlyList<ParticipantState>>(StringComparer.Ordinal);
    private IReadOnlyDictionary<string, int> _liveStreamCountsByChannel =
        new Dictionary<string, int>(StringComparer.Ordinal);
    private IReadOnlyDictionary<string, int> _unreadCountsByChannel =
        new Dictionary<string, int>(StringComparer.Ordinal);
    private IReadOnlyDictionary<string, int> _mentionCountsByChannel =
        new Dictionary<string, int>(StringComparer.Ordinal);
    private IReadOnlyList<DirectConversation> _directConversations = [];
    private IReadOnlyList<MentionCandidate> _directPickerPeople = [];
    private IReadOnlySet<string> _onlineIdentities = new HashSet<string>(StringComparer.Ordinal);
    private IReadOnlySet<string> _ignoredIdentities = new HashSet<string>(StringComparer.Ordinal);
    private string? _focusedDirectPeerIdentity;
    private string? _localIdentity;
    private bool _isDirectSectionExpanded = true;
    private Func<string, bool>? _canDeleteChannel;
    private SocialListPreferences? _socialLists;
    private DraggedParticipantPayload? _activeDragPayload;
    private bool _hasActiveJoinToken;
    private bool _canModerateParticipants;
    private string _searchQuery = string.Empty;
    private string _lastStructuralSignature = string.Empty;
    private bool _isUpdatingSearchBox;
    private int _openFlyoutCount;
    private bool _pendingRebuild;
    private bool _animationsEnabled = true;
    private bool _isWindowActive = true;
    private LiquidGlassBrush? _searchBoxGlassBrush;
    private double _pullWheelDelta;
    private long _lastPullWheelMs;
    private readonly System.Diagnostics.Stopwatch _searchCooldownClock = System.Diagnostics.Stopwatch.StartNew();
    private int _searchTransitionGeneration;

    public ChannelTreePane()
    {
        InitializeComponent();
        ConfigureLiquidGlassChrome();
        ApplyTreeEdgeThemeColor();
        ActualThemeChanged += ChannelTreePane_ActualThemeChanged;
        UpdateEmptyState(visibleChannelCount: 0);
    }

    /// <summary>Updates the OS animation preference (<c>UISettings.AnimationsEnabled</c>) for search bar chrome.</summary>
    public void SetAnimationsEnabled(bool animationsEnabled)
    {
        if (_animationsEnabled == animationsEnabled)
        {
            return;
        }

        _animationsEnabled = animationsEnabled;
        if (_searchBoxGlassBrush is not null)
        {
            _searchBoxGlassBrush.SetAnimationsEnabled(animationsEnabled);
            SearchBox.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                LiquidGlassSurfaceRole.StaticChrome,
                ActualTheme,
                _searchBoxGlassBrush.ActiveTier,
                _isWindowActive);
        }
    }

    /// <summary>Updates active vs. inactive window state for the floating pull-to-reveal search capsule.</summary>
    public void SetWindowActive(bool isWindowActive)
    {
        if (_isWindowActive == isWindowActive)
        {
            return;
        }

        _isWindowActive = isWindowActive;
        if (_searchBoxGlassBrush is not null)
        {
            _searchBoxGlassBrush.SetWindowActive(isWindowActive);
            SearchBox.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                LiquidGlassSurfaceRole.StaticChrome,
                ActualTheme,
                _searchBoxGlassBrush.ActiveTier,
                _isWindowActive);
        }
    }

    private void ConfigureLiquidGlassChrome()
    {
        _searchBoxGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.StaticChrome,
            ActualTheme,
            _animationsEnabled,
            _isWindowActive);
        SearchBox.Background = _searchBoxGlassBrush;
        SearchBox.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.StaticChrome,
            ActualTheme,
            _searchBoxGlassBrush.ActiveTier,
            _isWindowActive);
        G2CornerClipHelper.ApplyContinuousCornerClip(SearchBox, 16.0);
        G2CornerClipHelper.ApplyContinuousCornerClip(SearchBarHost, 16.0);
    }

    private void ChannelTreePane_ActualThemeChanged(FrameworkElement sender, object args)
    {
        if (_searchBoxGlassBrush is not null)
        {
            _searchBoxGlassBrush.SetTheme(ActualTheme);
            _searchBoxGlassBrush.SetWindowActive(_isWindowActive);
            SearchBox.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
                LiquidGlassSurfaceRole.StaticChrome,
                ActualTheme,
                _searchBoxGlassBrush.ActiveTier,
                _isWindowActive);
        }

        ApplyTreeEdgeThemeColor();
        RebuildOrUpdateInPlace(forceRebuild: true);
    }

    private void ApplyTreeEdgeThemeColor()
    {
        TreeEdgeOverlay.EdgeColor = ActualTheme == ElementTheme.Light
            ? global::Windows.UI.Color.FromArgb(0xFF, 0xED, 0xED, 0xED)
            : global::Windows.UI.Color.FromArgb(0xFF, 0x26, 0x26, 0x27);
    }

    private SolidColorBrush GetSelfAccentBrush(bool isLight)
    {
        var rgb = MumboAccentPalette.GetSelfAccent(isLight);
        return BrushFromArgb(0xFF, rgb.R, rgb.G, rgb.B);
    }

    /// <summary>Raised when a channel row is single-clicked to select it.</summary>
    public event EventHandler<Channel>? ChannelSelected;

    /// <summary>Raised when the user double-clicks a channel or picks Join from its context menu.</summary>
    public event EventHandler<Channel>? ChannelJoinRequested;

    /// <summary>Raised when the user picks Edit Channel from a channel's context menu.</summary>
    public event EventHandler<Channel>? ChannelEditRequested;

    /// <summary>Raised when the user picks Channel Info… from a channel's context menu.</summary>
    public event EventHandler<Channel>? ChannelInfoRequested;

    /// <summary>Raised when the user picks Create Subchannel from a channel's context menu.</summary>
    public event EventHandler<Channel>? ChannelCreateRequested;

    /// <summary>Raised when the user picks Delete Channel from a channel's context menu.</summary>
    public event EventHandler<Channel>? ChannelDeleteRequested;

    /// <summary>Raised when the user picks Audio Settings from a participant's context menu.</summary>
    public event EventHandler<ParticipantState>? ParticipantAudioSettingsRequested;

    /// <summary>Raised when the user picks Local Mute / Local Unmute from a participant's context menu.</summary>
    public event EventHandler<ParticipantState>? ParticipantMuteToggleRequested;

    /// <summary>Raised when the user picks Go Live… from the active channel's context menu.</summary>
    public event EventHandler<Channel>? GoLiveRequested;

    /// <summary>Raised when the user picks Watch Live from a channel's context menu.</summary>
    public event EventHandler<Channel>? WatchLiveRequested;

    /// <summary>Raised when the user drops a participant onto a valid target channel.</summary>
    public event EventHandler<ParticipantMoveRequestEventArgs>? ParticipantMoveRequested;

    /// <summary>Raised when the user chooses "Move to Channel…" from a participant context menu.</summary>
    public event EventHandler<ParticipantMovePickerRequestEventArgs>? ParticipantMovePickerRequested;

    /// <summary>Raised when the user selects a DM conversation row or picks a peer from the New DM picker.</summary>
    public event EventHandler<string>? DirectConversationSelected;

    /// <summary>Raised when the user chooses "Direct Message" from a participant context menu.</summary>
    public event EventHandler<string>? DirectMessageRequested;

    /// <summary>Raised when the user clicks a participant row or chooses "View Profile".</summary>
    public event EventHandler<ParticipantProfileRequestedEventArgs>? ParticipantProfileRequested;

    /// <summary>Raised when the user toggles Add/Remove Friend from a participant context menu.</summary>
    public event EventHandler<ParticipantState>? ParticipantFriendToggleRequested;

    /// <summary>Raised when the user toggles Ignore/Unignore from a participant context menu.</summary>
    public event EventHandler<ParticipantState>? ParticipantIgnoreToggleRequested;

    /// <summary>Raised when the user chooses "Edit Alias &amp; Note…" from a participant context menu.</summary>
    public event EventHandler<ParticipantState>? ParticipantEditAliasNoteRequested;

    /// <summary>Currently active voice channel ID highlighted in semantic green.</summary>
    public string? ActiveChannelId { get; private set; }

    /// <summary>Currently selected channel ID highlighted in subtle accent tint.</summary>
    public string? SelectedChannelId { get; private set; }

    /// <summary>Target channel ID currently switching, or <see langword="null"/> when idle.</summary>
    public string? SwitchingChannelId { get; private set; }

    /// <summary>Current channel switch phase used to render inline switching indicators.</summary>
    public ChannelSwitchPhase? SwitchPhase { get; private set; }

    /// <summary>Gets or sets the live case-insensitive search/filter query.</summary>
    public string SearchQuery
    {
        get => _searchQuery;
        set
        {
            string normalized = value ?? string.Empty;
            if (string.Equals(_searchQuery, normalized, StringComparison.Ordinal))
            {
                return;
            }

            _searchQuery = normalized;
            if (!string.Equals(SearchBox.Text, normalized, StringComparison.Ordinal))
            {
                _isUpdatingSearchBox = true;
                try
                {
                    SearchBox.Text = normalized;
                }
                finally
                {
                    _isUpdatingSearchBox = false;
                }
            }

            RebuildOrUpdateInPlace(forceRebuild: true);
        }
    }

    /// <summary>
    /// Updates the rendered channel tree, inline participants, and active/selected channel highlights.
    /// Automatically performs in-place speaking visual updates when only speaking state changes,
    /// avoiding unnecessary visual rebuilds or context menu dismissal during active voice updates.
    /// </summary>
    public void UpdateTree(
        IReadOnlyList<ChannelNode> channelTree,
        IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>>? participantsByChannel = null,
        string? activeChannelId = null,
        string? selectedChannelId = null,
        string? switchingChannelId = null,
        ChannelSwitchPhase? switchPhase = null,
        bool animationsEnabled = true,
        IReadOnlyDictionary<string, int>? liveStreamCounts = null,
        IReadOnlyDictionary<string, int>? unreadCountsByChannel = null,
        Func<string, bool>? canDeleteChannel = null,
        bool hasActiveJoinToken = false,
        bool canModerateParticipants = false,
        SocialListPreferences? socialLists = null,
        IReadOnlyDictionary<string, int>? mentionCountsByChannel = null)
    {
        ArgumentNullException.ThrowIfNull(channelTree);

        _channelTree = channelTree;
        _flatChannels = FlattenChannels(channelTree);
        _participantsByChannel = participantsByChannel
            ?? new Dictionary<string, IReadOnlyList<ParticipantState>>(StringComparer.Ordinal);
        _liveStreamCountsByChannel = liveStreamCounts
            ?? new Dictionary<string, int>(StringComparer.Ordinal);
        _unreadCountsByChannel = unreadCountsByChannel
            ?? new Dictionary<string, int>(StringComparer.Ordinal);
        if (mentionCountsByChannel is not null)
        {
            _mentionCountsByChannel = mentionCountsByChannel;
        }
        _canDeleteChannel = canDeleteChannel;
        _socialLists = socialLists;
        _hasActiveJoinToken = hasActiveJoinToken;
        _canModerateParticipants = canModerateParticipants;
        ActiveChannelId = activeChannelId;
        SelectedChannelId = selectedChannelId;
        SwitchingChannelId = switchingChannelId;
        SwitchPhase = switchPhase;
        _animationsEnabled = animationsEnabled;

        if (_openFlyoutCount > 0)
        {
            _pendingRebuild = true;
            UpdateSpeakingVisualsInPlace();
            return;
        }

        RebuildOrUpdateInPlace(forceRebuild: false);
    }

    /// <summary>Reveals and focuses the pull-to-reveal capsule search bar (triggered by Ctrl+F).</summary>
    public void ShowAndFocusSearch()
    {
        _searchState.OnShortcutTriggered();
        ApplySearchBarVisibility(focusSearchBox: true);
    }

    /// <summary>Clears the active search filter and collapses the search capsule if unfocused.</summary>
    public void ClearSearch()
    {
        SearchQuery = string.Empty;
        _searchState.ClearAndCollapse();
        ApplySearchBarVisibility(focusSearchBox: false);
    }

    /// <summary>Expands all nested channels in the tree.</summary>
    public void ExpandAll()
    {
        if (_collapsedChannelIds.Count == 0)
        {
            return;
        }

        _collapsedChannelIds.Clear();
        RebuildOrUpdateInPlace(forceRebuild: true);
    }

    /// <summary>Collapses all channels that have child subchannels.</summary>
    public void CollapseAll()
    {
        bool changed = false;
        CollectParentChannelIds(_channelTree, ref changed);
        if (changed)
        {
            RebuildOrUpdateInPlace(forceRebuild: true);
        }
    }

    private void CollectParentChannelIds(IReadOnlyList<ChannelNode> nodes, ref bool changed)
    {
        foreach (ChannelNode node in nodes)
        {
            if (node.Children.Count > 0)
            {
                if (_collapsedChannelIds.Add(node.Channel.Id))
                {
                    changed = true;
                }

                CollectParentChannelIds(node.Children, ref changed);
            }
        }
    }

    private void SearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_isUpdatingSearchBox)
        {
            return;
        }

        _searchQuery = SearchBox.Text ?? string.Empty;
        _searchState.OnQueryChanged(_searchQuery);
        SearchClearButton.Visibility = string.IsNullOrEmpty(_searchQuery)
            ? Visibility.Collapsed
            : Visibility.Visible;
        ApplySearchBarVisibility(focusSearchBox: false);
        RebuildOrUpdateInPlace(forceRebuild: true);
    }

    private void SearchBox_GotFocus(object sender, RoutedEventArgs e)
    {
        _searchState.OnFocusChanged(true);
        ApplySearchBarVisibility(focusSearchBox: false);
    }

    private void SearchBox_LostFocus(object sender, RoutedEventArgs e)
    {
        _searchState.OnFocusChanged(false);
        ApplySearchBarVisibility(focusSearchBox: false);
    }

    private void SearchBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key == VirtualKey.Escape)
        {
            _searchState.Dismiss();
            SidebarFocusSink.Focus(FocusState.Programmatic);
            ApplySearchBarVisibility(focusSearchBox: false);
            e.Handled = true;
        }
    }

    private void SearchClearButton_Click(object sender, RoutedEventArgs e)
    {
        SearchQuery = string.Empty;
        SearchClearButton.Visibility = Visibility.Collapsed;
        _searchState.ClearAndCollapse();
        SidebarFocusSink.Focus(FocusState.Programmatic);
        ApplySearchBarVisibility(focusSearchBox: false);
    }

    private void TreeScrollViewer_PointerWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        if (TreeScrollViewer.VerticalOffset > 0.5)
        {
            _pullWheelDelta = 0;
            return;
        }

        long nowMs = Environment.TickCount64;
        if (_lastPullWheelMs > 0 && (nowMs - _lastPullWheelMs) > SidebarSearchState.DesktopWheelIdleResetMs)
        {
            _pullWheelDelta = 0;
        }

        int delta = e.GetCurrentPoint(TreeScrollViewer).Properties.MouseWheelDelta;
        if (delta == 0)
        {
            return;
        }

        // Reset accumulator on direction reversal so momentum never bounces search open/closed.
        if (_pullWheelDelta != 0 && Math.Sign(_pullWheelDelta) != Math.Sign(delta))
        {
            _pullWheelDelta = 0;
        }

        _lastPullWheelMs = nowMs;
        double nowSeconds = _searchCooldownClock.Elapsed.TotalSeconds;
        _pullWheelDelta = Math.Clamp(_pullWheelDelta + (delta * 0.25), -80.0, 80.0);

        if (_pullWheelDelta >= SidebarSearchState.DesktopWheelRevealThreshold)
        {
            if (_searchState.OnPullOffsetChanged(SidebarSearchState.RevealThreshold, nowSeconds))
            {
                _pullWheelDelta = 0;
                ApplySearchBarVisibility(focusSearchBox: false);
            }
        }
        else if (_pullWheelDelta <= -SidebarSearchState.DesktopWheelDismissThreshold
            && _searchState.ShouldShowBar
            && !_searchState.IsFocused
            && string.IsNullOrWhiteSpace(_searchState.Query))
        {
            if (_searchState.OnPullOffsetChanged(-SidebarSearchState.DismissThreshold, nowSeconds))
            {
                _pullWheelDelta = 0;
                ApplySearchBarVisibility(focusSearchBox: false);
            }
        }
    }

    private void TreeScrollViewer_ManipulationDelta(object sender, ManipulationDeltaRoutedEventArgs e)
    {
        if (TreeScrollViewer.VerticalOffset > 0.5)
        {
            return;
        }

        double pullY = e.Cumulative.Translation.Y;
        double nowSeconds = _searchCooldownClock.Elapsed.TotalSeconds;
        if ((pullY >= SidebarSearchState.RevealThreshold || pullY <= -SidebarSearchState.DismissThreshold)
            && _searchState.OnPullOffsetChanged(pullY, nowSeconds))
        {
            ApplySearchBarVisibility(focusSearchBox: false);
        }
    }

    private void TreeScrollViewer_ViewChanged(object sender, ScrollViewerViewChangedEventArgs e)
    {
        if (TreeScrollViewer.VerticalOffset > 4.0)
        {
            _pullWheelDelta = 0;
        }

        TreeEdgeOverlay.Refresh();
    }

    private void ApplySearchBarVisibility(bool focusSearchBox)
    {
        bool show = _searchState.ShouldShowBar;
        int gen = ++_searchTransitionGeneration;

        if (show)
        {
            SearchBarHost.Visibility = Visibility.Visible;
            SearchBarHost.Height = 36;
            SearchBarHost.Margin = new Thickness(0, 0, 0, 8);
            SearchClearButton.Visibility = string.IsNullOrEmpty(_searchQuery)
                ? Visibility.Collapsed
                : Visibility.Visible;

            if (_animationsEnabled)
            {
                var duration = new Duration(TimeSpan.FromMilliseconds(SidebarSearchState.GetTransitionDurationMs(true)));
                var ease = new CubicEase { EasingMode = EasingMode.EaseOut };

                var opacityAnim = new DoubleAnimation { To = 1.0, Duration = duration, EasingFunction = ease };
                Storyboard.SetTarget(opacityAnim, SearchBarHost);
                Storyboard.SetTargetProperty(opacityAnim, "Opacity");

                var slideAnim = new DoubleAnimation { To = 0.0, Duration = duration, EasingFunction = ease };
                Storyboard.SetTarget(slideAnim, SearchBarTransform);
                Storyboard.SetTargetProperty(slideAnim, "Y");

                var sb = new Storyboard();
                sb.Children.Add(opacityAnim);
                sb.Children.Add(slideAnim);
                sb.Begin();
            }
            else
            {
                SearchBarHost.Opacity = 1.0;
                SearchBarTransform.Y = 0.0;
            }

            if (focusSearchBox)
            {
                DispatcherQueue?.TryEnqueue(() =>
                {
                    if (_searchTransitionGeneration == gen && _searchState.ShouldShowBar)
                    {
                        SearchBox.Focus(FocusState.Programmatic);
                        SearchBox.SelectAll();
                    }
                });
            }

            return;
        }

        _pullWheelDelta = 0;
        if (_animationsEnabled && SearchBarHost.Visibility == Visibility.Visible)
        {
            var duration = new Duration(TimeSpan.FromMilliseconds(SidebarSearchState.GetTransitionDurationMs(true)));
            var ease = new CubicEase { EasingMode = EasingMode.EaseIn };

            var opacityAnim = new DoubleAnimation { To = 0.0, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(opacityAnim, SearchBarHost);
            Storyboard.SetTargetProperty(opacityAnim, "Opacity");

            var slideAnim = new DoubleAnimation { To = -8.0, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(slideAnim, SearchBarTransform);
            Storyboard.SetTargetProperty(slideAnim, "Y");

            var sb = new Storyboard();
            sb.Children.Add(opacityAnim);
            sb.Children.Add(slideAnim);
            sb.Completed += (_, _) =>
            {
                if (_searchTransitionGeneration == gen && !_searchState.ShouldShowBar)
                {
                    SearchBarHost.Visibility = Visibility.Collapsed;
                    SearchBarHost.Height = 0;
                    SearchBarHost.Margin = new Thickness(0);
                }
            };
            sb.Begin();
        }
        else
        {
            SearchBarHost.Opacity = 0.0;
            SearchBarTransform.Y = -8.0;
            SearchBarHost.Height = 0;
            SearchBarHost.Margin = new Thickness(0);
            SearchBarHost.Visibility = Visibility.Collapsed;
        }
    }

    private void BlankArea_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (XamlRoot is null)
        {
            return;
        }

        bool isSearchFocused = ReferenceEquals(FocusManager.GetFocusedElement(XamlRoot), SearchBox);
        if (!isSearchFocused)
        {
            return;
        }

        DependencyObject? current = e.OriginalSource as DependencyObject;
        bool insideInput = false;
        bool insideInteractive = false;
        while (current is not null)
        {
            if (current is TextBox)
            {
                insideInput = true;
                break;
            }

            if (current is ButtonBase or ScrollBar or FlyoutPresenter)
            {
                insideInteractive = true;
                break;
            }

            // Preserve single/double click on channel and participant row cards.
            if (current is Border border && border.ContextFlyout is not null)
            {
                insideInteractive = true;
                break;
            }

            current = VisualTreeHelper.GetParent(current);
        }

        if (QuickLookKeyboardGuard.ShouldClearFocusOnBlankPointer(insideInput, insideInteractive, hasActiveTextSelection: false))
        {
            SidebarFocusSink.Focus(FocusState.Programmatic);
            _searchState.Dismiss();
            ApplySearchBarVisibility(focusSearchBox: false);
        }
    }

    private void RebuildOrUpdateInPlace(bool forceRebuild)
    {
        string signature = BuildStructuralSignature();
        if (!forceRebuild && string.Equals(signature, _lastStructuralSignature, StringComparison.Ordinal))
        {
            UpdateSpeakingVisualsInPlace();
            return;
        }

        _lastStructuralSignature = signature;
        RebuildTreeVisuals();
    }

    private string BuildStructuralSignature()
    {
        var sb = new StringBuilder(256);
        sb.Append(ActiveChannelId ?? string.Empty).Append('|')
            .Append(SelectedChannelId ?? string.Empty).Append('|')
            .Append(SwitchingChannelId ?? string.Empty).Append('|')
            .Append(SwitchPhase?.ToWireName() ?? string.Empty).Append('|')
            .Append(_animationsEnabled ? '1' : '0')
            .Append(_hasActiveJoinToken ? '1' : '0')
            .Append(_canModerateParticipants ? '1' : '0').Append('|')
            .Append(_searchQuery.Trim()).Append('|');

        foreach (ChannelNode root in _channelTree)
        {
            AppendNodeSignature(root, depth: 0, sb);
        }

        sb.Append("|DM:")
            .Append(_isDirectSectionExpanded ? '1' : '0').Append(':')
            .Append(_focusedDirectPeerIdentity ?? string.Empty).Append(':')
            .Append(_localIdentity ?? string.Empty).Append(':')
            .Append(ActualTheme == ElementTheme.Light ? 'L' : 'D').Append(':');
        foreach (DirectConversation c in _directConversations)
        {
            sb.Append(c.PeerIdentity).Append(',')
                .Append(c.PeerDisplayName ?? string.Empty).Append(',')
                .Append(c.LastMessageSeq).Append(',')
                .Append(c.LastMessageAt).Append(',')
                .Append(c.LastMessagePreview).Append(',')
                .Append(c.LastMessageSenderIdentity).Append(',')
                .Append(c.UnreadCount).Append(',')
                .Append(_onlineIdentities.Contains(c.PeerIdentity) ? '1' : '0')
                .Append(_ignoredIdentities.Contains(c.PeerIdentity) ? '1' : '0').Append(';');
        }

        sb.Append("|IG:");
        foreach (string id in _ignoredIdentities.OrderBy(static s => s, StringComparer.Ordinal))
        {
            sb.Append(id).Append(',');
        }

        sb.Append("|ON:");
        foreach (string id in _onlineIdentities.OrderBy(static s => s, StringComparer.Ordinal))
        {
            sb.Append(id).Append(',');
        }

        return sb.ToString();
    }

    private void AppendNodeSignature(ChannelNode node, int depth, StringBuilder sb)
    {
        Channel ch = node.Channel;
        bool collapsed = _collapsedChannelIds.Contains(ch.Id);
        int liveCount = GetLiveStreamCount(ch.Id);
        int unreadCount = GetUnreadCount(ch.Id);
        int mentionCount = GetMentionUnreadCount(ch.Id);
        sb.Append("C:").Append(depth).Append(':').Append(ch.Id).Append(':')
            .Append(ch.Name).Append(':').Append(ch.Description).Append(':')
            .Append(ch.MaxUsers).Append(':')
            .Append(liveCount).Append(':')
            .Append(unreadCount).Append(':')
            .Append(mentionCount).Append(':')
            .Append(ch.E2eeEnabled ? '1' : '0')
            .Append(ch.AllowScreenShare ? '1' : '0')
            .Append(ch.AllowVideo ? '1' : '0')
            .Append(ch.MyPermissions?.Move == true ? '1' : '0')
            .Append(ch.MyPermissions?.Enter == false ? '0' : '1')
            .Append(ch.HasPassword ? '1' : '0')
            .Append((int)node.PresentationKind)
            .Append(collapsed ? '1' : '0').Append(';');

        foreach (ParticipantState p in GetParticipants(ch.Id))
        {
            SocialEntry? social = !p.IsLocal ? _socialLists?.GetEntry(p.Identity) : null;
            sb.Append("P:").Append(p.Identity).Append(':').Append(p.DisplayName).Append(':')
                .Append(p.IsLocal ? '1' : '0')
                .Append(p.IsMuted ? '1' : '0')
                .Append(p.IsDeafened ? '1' : '0')
                .Append(p.IsServerMuted ? '1' : '0')
                .Append(p.IsServerDeafened ? '1' : '0')
                .Append(p.IsLocalMuted ? '1' : '0')
                .Append(social?.IsFriend == true ? 'F' : '-')
                .Append(social?.IsIgnored == true ? 'I' : '-')
                .Append(social?.IgnoreVoiceUnmuteOverride == true ? 'U' : '-')
                .Append(':').Append(social?.Alias ?? string.Empty)
                .Append(':').Append(social?.Note ?? string.Empty)
                .Append(':').Append(p.AvatarUrl ?? string.Empty)
                .Append(':').Append(p.AvatarBytes?.Length ?? 0)
                .Append(':').Append((int)Math.Round(p.LocalVolume * 100.0)).Append(';');
        }

        if (!collapsed || !string.IsNullOrWhiteSpace(_searchQuery))
        {
            foreach (ChannelNode child in node.Children)
            {
                AppendNodeSignature(child, depth + 1, sb);
            }
        }
    }

    /// <summary>
    /// Updates speaking ring / glow halo / name foreground strictly in place for existing participant rows
    /// without touching the structural signature or rebuilding channel/avatar containers.
    /// </summary>
    public void UpdateSpeakingVisualsInPlace(IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> participantsByChannel)
    {
        ArgumentNullException.ThrowIfNull(participantsByChannel);
        _participantsByChannel = participantsByChannel;
        UpdateSpeakingVisualsInPlace();
    }

    /// <summary>Cancels all in-flight participant avatar decodes (called on disconnect or session reset).</summary>
    public void ClearAvatarLoads()
    {
        foreach (ParticipantRowVisual visual in _participantVisuals.Values)
        {
            visual.CancelAvatarLoad();
        }
    }

    private void UpdateSpeakingVisualsInPlace()
    {
        foreach (((string channelId, string identity), ParticipantRowVisual visual) in _participantVisuals)
        {
            ParticipantState? participant = GetParticipants(channelId)
                .FirstOrDefault(p => string.Equals(p.Identity, identity, StringComparison.Ordinal));
            if (participant is null)
            {
                continue;
            }

            bool speaking = IsEffectivelySpeaking(participant);
            if (visual.LastSpeaking == speaking)
            {
                continue;
            }

            visual.LastSpeaking = speaking;
            ApplyParticipantSpeakingStyle(visual, participant, speaking);
        }
    }

    private void RebuildTreeVisuals()
    {
        string query = _searchQuery.Trim();
        bool isFiltering = query.Length > 0;
        int visibleChannelCount = 0;

        var desiredRows = new List<(string Key, string Signature, UIElement Element, (string ChannelId, string Identity)? ParticipantKey)>();
        var nextKeys = new HashSet<string>(StringComparer.Ordinal);
        var reusedParticipantKeys = new HashSet<(string ChannelId, string Identity)>();

        void AddOrReuseRow(
            string key,
            string signature,
            Func<UIElement> factory,
            (string ChannelId, string Identity)? participantKey = null)
        {
            nextKeys.Add(key);
            if (_rowCacheByKey.TryGetValue(key, out CachedTreeRow? existing)
                && string.Equals(existing.Signature, signature, StringComparison.Ordinal))
            {
                if (participantKey is { } pk)
                {
                    reusedParticipantKeys.Add(pk);
                }

                desiredRows.Add((key, signature, existing.Element, existing.ParticipantKey));
                return;
            }

            if (existing?.ParticipantKey is { } oldPk
                && _participantVisuals.TryGetValue(oldPk, out ParticipantRowVisual? oldVisual))
            {
                oldVisual.CancelAvatarLoad();
                _participantVisuals.Remove(oldPk);
            }

            UIElement created = factory();
            desiredRows.Add((key, signature, created, participantKey));
        }

        foreach (ChannelNode root in _channelTree)
        {
            CollectFilteredNodeRows(root, depth: 0, query, isFiltering, ref visibleChannelCount, AddOrReuseRow);
        }

        CollectDirectMessagesRows(query, AddOrReuseRow);

        // Cancel avatar loads and evict any row keys no longer visible.
        List<string>? staleKeys = null;
        foreach ((string existingKey, CachedTreeRow cached) in _rowCacheByKey)
        {
            if (!nextKeys.Contains(existingKey))
            {
                staleKeys ??= [];
                staleKeys.Add(existingKey);
                if (cached.ParticipantKey is { } stalePk
                    && !reusedParticipantKeys.Contains(stalePk)
                    && _participantVisuals.TryGetValue(stalePk, out ParticipantRowVisual? staleVisual))
                {
                    staleVisual.CancelAvatarLoad();
                    _participantVisuals.Remove(stalePk);
                }
            }
        }

        if (staleKeys is not null)
        {
            foreach (string key in staleKeys)
            {
                _rowCacheByKey.Remove(key);
                if (key.StartsWith("C:", StringComparison.Ordinal))
                {
                    _channelSelectionSetters.Remove(key[2..]);
                }
            }
        }

        // Reconcile TreeItemsPanel.Children minimally so unchanged rows keep focus, hover, and decoded avatars.
        for (int i = 0; i < desiredRows.Count; i++)
        {
            var item = desiredRows[i];
            _rowCacheByKey[item.Key] = new CachedTreeRow(item.Signature, item.Element, item.ParticipantKey);

            if (i < TreeItemsPanel.Children.Count && ReferenceEquals(TreeItemsPanel.Children[i], item.Element))
            {
                continue;
            }

            int existingIndex = TreeItemsPanel.Children.IndexOf(item.Element);
            if (existingIndex >= 0)
            {
                TreeItemsPanel.Children.RemoveAt(existingIndex);
            }

            TreeItemsPanel.Children.Insert(i, item.Element);
        }

        while (TreeItemsPanel.Children.Count > desiredRows.Count)
        {
            TreeItemsPanel.Children.RemoveAt(TreeItemsPanel.Children.Count - 1);
        }

        // Refresh speaking rings on reused participant rows without rebuilding them.
        UpdateSpeakingVisualsInPlace();

        AutomationProperties.SetName(TreeScrollViewer, $"Channels ({visibleChannelCount})");
        UpdateEmptyState(visibleChannelCount);
    }

    /// <summary>Updates DM inbox rows, presence dots, focused peer, and mention-badge counts.</summary>
    public void UpdateDirectMessages(
        IReadOnlyList<DirectConversation> conversations,
        string? focusedPeerIdentity,
        string? localIdentity,
        IReadOnlyList<MentionCandidate>? pickerPeople = null,
        IReadOnlySet<string>? onlineIdentities = null,
        IReadOnlySet<string>? ignoredIdentities = null,
        IReadOnlyDictionary<string, int>? mentionCountsByChannel = null)
    {
        _directConversations = conversations ?? [];
        _focusedDirectPeerIdentity = ReadReceiptPolicy.NonEmptyTrimmed(focusedPeerIdentity);
        _localIdentity = ReadReceiptPolicy.NonEmptyTrimmed(localIdentity);
        _directPickerPeople = pickerPeople ?? [];
        _onlineIdentities = onlineIdentities ?? new HashSet<string>(StringComparer.Ordinal);
        _ignoredIdentities = ignoredIdentities ?? new HashSet<string>(StringComparer.Ordinal);
        if (mentionCountsByChannel is not null)
        {
            _mentionCountsByChannel = mentionCountsByChannel;
        }

        if (_openFlyoutCount > 0)
        {
            _pendingRebuild = true;
            return;
        }

        RebuildOrUpdateInPlace(forceRebuild: false);
    }

    private int GetMentionUnreadCount(string channelId) =>
        _mentionCountsByChannel.TryGetValue(channelId, out int count) && count > 0 ? count : 0;

    private void CollectDirectMessagesRows(
        string query,
        Action<string, string, Func<UIElement>, (string ChannelId, string Identity)?> addOrReuseRow)
    {
        int totalUnread = 0;
        foreach (DirectConversation conv in _directConversations)
        {
            if (conv.UnreadCount > 0 && !_ignoredIdentities.Contains(conv.PeerIdentity))
            {
                totalUnread += conv.UnreadCount;
            }
        }

        string headerSig = $"dmh:{(_isDirectSectionExpanded ? 1 : 0)}:{totalUnread}:{(ActualTheme == ElementTheme.Light ? 'L' : 'D')}";
        addOrReuseRow("DM:header", headerSig, BuildDirectMessagesHeaderRow(totalUnread), null);

        if (!_isDirectSectionExpanded)
        {
            _justToggledDirectSection = false;
            return;
        }

        bool animateDmReveal = _justToggledDirectSection;
        _justToggledDirectSection = false;

        List<DirectConversation> visible = string.IsNullOrWhiteSpace(query)
            ? _directConversations.ToList()
            : _directConversations
                .Where(c =>
                    DirectMessageDisplayHelper.ResolveTitle(c.PeerDisplayName, username: null, c.PeerIdentity)
                        .Contains(query, StringComparison.OrdinalIgnoreCase)
                    || (!ResolvedIdentitySummary.IsAccountUserId(c.PeerIdentity)
                        && c.PeerIdentity.Contains(query, StringComparison.OrdinalIgnoreCase))
                    || (!string.IsNullOrWhiteSpace(c.PeerDisplayName)
                        && c.PeerDisplayName.Contains(query, StringComparison.OrdinalIgnoreCase)))
                .ToList();

        if (visible.Count == 0)
        {
            string emptyText = string.IsNullOrWhiteSpace(query) ? "No direct messages yet" : "No matching people";
            string emptySig = $"dme:{emptyText}:{(ActualTheme == ElementTheme.Light ? 'L' : 'D')}";
            addOrReuseRow("DM:empty", emptySig, () => new TextBlock
            {
                Text = emptyText,
                FontSize = 11,
                Foreground = BrushMuted,
                Margin = new Thickness(10, 4, 10, 4),
            }, null);
            return;
        }

        DateTimeOffset now = DateTimeOffset.UtcNow;
        foreach (DirectConversation conv in visible)
        {
            bool isSelected = !string.IsNullOrEmpty(_focusedDirectPeerIdentity)
                && string.Equals(conv.PeerIdentity, _focusedDirectPeerIdentity, StringComparison.Ordinal);
            bool isOnline = _onlineIdentities.Contains(conv.PeerIdentity);
            bool isIgnored = _ignoredIdentities.Contains(conv.PeerIdentity);
            string timeText = DirectMessageFormatter.FormatRelativeTimestamp(conv.LastMessageAt, now);
            string dmSig = $"dm:{conv.PeerIdentity}:{conv.PeerDisplayName}:{conv.LastMessageSeq}:{timeText}:{conv.LastMessagePreview}:{conv.LastMessageSenderIdentity}:{conv.UnreadCount}:{(isSelected ? 1 : 0)}{(isOnline ? 1 : 0)}{(isIgnored ? 1 : 0)}:{(ActualTheme == ElementTheme.Light ? 'L' : 'D')}:{_localIdentity}";
            DirectConversation captured = conv;
            addOrReuseRow($"DM:{conv.PeerIdentity}", dmSig, () =>
            {
                Border dmRow = BuildDirectConversationRow(captured, now);
                if (animateDmReveal)
                {
                    UiMotionHelper.PlayCrossfade(
                        dmRow,
                        _animationsEnabled,
                        UiMotionTokenKind.StateCrossfade,
                        fromOffsetY: -4.0);
                }

                return dmRow;
            }, null);
        }
    }

    private Func<UIElement> BuildDirectMessagesHeaderRow(int totalUnread) => () =>
    {
        var headerRow = new Grid
        {
            MinHeight = DirectMessageUiTokens.SectionHeaderHeight,
            Margin = new Thickness(4, 14, 4, 2),
            ColumnSpacing = 6,
        };
        headerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        headerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        headerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        headerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var chevron = new MacIcon
        {
            Data = MacIconData("MacIconChevronRight"),
            Width = 10,
            Height = 10,
            Foreground = BrushMuted,
            VerticalAlignment = VerticalAlignment.Center,
            RenderTransformOrigin = new Point(0.5, 0.5),
            RenderTransform = new RotateTransform
            {
                Angle = UiMotionTokens.GetDisclosureChevronDegrees(_isDirectSectionExpanded),
            },
        };
        if (_justToggledDirectSection)
        {
            UiMotionHelper.AnimateChevronRotation(
                chevron,
                fromDegrees: UiMotionTokens.GetDisclosureChevronDegrees(_justToggledDirectWasExpanded),
                toDegrees: UiMotionTokens.GetDisclosureChevronDegrees(_isDirectSectionExpanded),
                _animationsEnabled);
        }

        var title = new TextBlock
        {
            Text = "DIRECT MESSAGES",
            FontSize = 10,
            FontWeight = FontWeights.SemiBold,
            CharacterSpacing = 40,
            Foreground = BrushMuted,
            VerticalAlignment = VerticalAlignment.Center,
        };
        var toggleBtn = new Button
        {
            Background = BrushTransparent,
            BorderThickness = new Thickness(0),
            Padding = new Thickness(0, 2, 4, 2),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Content = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 5,
                Children = { chevron, title },
            },
        };
        ApplyTransparentButtonOverrides(toggleBtn);
        AutomationProperties.SetName(toggleBtn, "Direct Messages");
        ToolTipService.SetToolTip(toggleBtn, _isDirectSectionExpanded ? "Collapse direct messages" : "Open direct messages");
        toggleBtn.Click += (_, _) =>
        {
            _justToggledDirectWasExpanded = _isDirectSectionExpanded;
            _isDirectSectionExpanded = !_isDirectSectionExpanded;
            _justToggledDirectSection = true;
            RebuildOrUpdateInPlace(forceRebuild: true);
        };
        Grid.SetColumn(toggleBtn, 0);
        Grid.SetColumnSpan(toggleBtn, 2);
        headerRow.Children.Add(toggleBtn);

        if (!_isDirectSectionExpanded && totalUnread > 0)
        {
            (double padX, double minSize) = MumboAccentPalette.GetUnreadBadgeMetrics(totalUnread);
            var collapsedBadge = new Border
            {
                Padding = new Thickness(padX, 0, padX, 0),
                MinWidth = minSize,
                MinHeight = minSize,
                CornerRadius = new CornerRadius(minSize * 0.5),
                Background = BrushDmUnreadBg,
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = UnreadBadgeFormatter.FormatBadgeText(totalUnread),
                    FontSize = 10,
                    FontWeight = FontWeights.Bold,
                    Foreground = BrushWhite,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };
            if (totalUnread != _prevDirectTotalUnread)
            {
                UiMotionHelper.PlayBadgePop(
                    collapsedBadge,
                    _animationsEnabled,
                    fromScale: 0.78,
                    animateOpacity: _prevDirectTotalUnread == 0);
            }

            string a11ySum = DirectMessageFormatter.FormatUnreadAccessibilityLabel(totalUnread);
            AutomationProperties.SetName(collapsedBadge, a11ySum);
            ToolTipService.SetToolTip(collapsedBadge, a11ySum);
            Grid.SetColumn(collapsedBadge, 2);
            headerRow.Children.Add(collapsedBadge);
        }

        _prevDirectTotalUnread = totalUnread;

        var addBtn = new Button
        {
            Width = 22,
            Height = 22,
            MinWidth = 22,
            MinHeight = 22,
            Padding = new Thickness(0),
            CornerRadius = new CornerRadius(11),
            Background = BrushTransparent,
            BorderThickness = new Thickness(0),
            VerticalAlignment = VerticalAlignment.Center,
            Content = new FontIcon
            {
                Glyph = "\uE710",
                FontSize = 11,
                Foreground = BrushMuted,
            },
        };
        ApplyTransparentButtonOverrides(addBtn);
        AutomationProperties.SetName(addBtn, "New Direct Message");
        ToolTipService.SetToolTip(addBtn, "New Direct Message");
        addBtn.Click += (_, _) => ShowNewDirectMessagePicker(addBtn);
        Grid.SetColumn(addBtn, 3);
        headerRow.Children.Add(addBtn);

        return headerRow;
    };

    private Border BuildDirectConversationRow(DirectConversation conv, DateTimeOffset now)
    {
        bool isSelected = !string.IsNullOrEmpty(_focusedDirectPeerIdentity)
            && string.Equals(conv.PeerIdentity, _focusedDirectPeerIdentity, StringComparison.Ordinal);
        bool isOnline = _onlineIdentities.Contains(conv.PeerIdentity);
        bool isIgnored = _ignoredIdentities.Contains(conv.PeerIdentity);
        string displayName = DirectMessageDisplayHelper.ResolveTitle(conv.PeerDisplayName, username: null, conv.PeerIdentity);
        string preview = DirectMessageFormatter.FormatPreview(conv.LastMessagePreview, conv.LastMessageSenderIdentity, _localIdentity);
        string timeText = DirectMessageFormatter.FormatRelativeTimestamp(conv.LastMessageAt, now);

        (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(conv.PeerIdentity);
        var avatarHost = new Grid
        {
            Width = DirectMessageUiTokens.RowAvatarSize + 2,
            Height = DirectMessageUiTokens.RowAvatarSize + 2,
            VerticalAlignment = VerticalAlignment.Center,
        };
        avatarHost.Children.Add(new Border
        {
            Width = DirectMessageUiTokens.RowAvatarSize,
            Height = DirectMessageUiTokens.RowAvatarSize,
            CornerRadius = new CornerRadius(DirectMessageUiTokens.RowAvatarSize / 2.0),
            Background = BrushFromArgb(0xFF, r, g, b),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = AvatarFallbackStyle.GetInitialCharacter(displayName, conv.PeerIdentity),
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                Foreground = BrushWhite,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        });
        if (isOnline)
        {
            var dot = new Ellipse
            {
                Width = DirectMessageUiTokens.OnlineDotSize + 2,
                Height = DirectMessageUiTokens.OnlineDotSize + 2,
                Fill = BrushGreen,
                Stroke = GetPresenceDotRingBrush(),
                StrokeThickness = DirectMessageUiTokens.OnlineDotBorderWidth,
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
            };
            AutomationProperties.SetAccessibilityView(dot, Microsoft.UI.Xaml.Automation.Peers.AccessibilityView.Raw);
            avatarHost.Children.Add(dot);
        }

        var topLine = new Grid { ColumnSpacing = 6 };
        topLine.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        topLine.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        topLine.Children.Add(new TextBlock
        {
            Text = displayName,
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            Foreground = BrushPrimaryText,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        });
        var tsBlock = new TextBlock
        {
            Text = timeText,
            FontSize = 10,
            Foreground = BrushMuted,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(tsBlock, 1);
        topLine.Children.Add(tsBlock);

        var bottomLine = new Grid { ColumnSpacing = 6 };
        bottomLine.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        bottomLine.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        bottomLine.Children.Add(new TextBlock
        {
            Text = preview,
            FontSize = 11,
            Foreground = !isIgnored && conv.UnreadCount > 0 ? BrushPrimaryText : BrushMuted,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        });
        int prevDmUnread = _prevDmUnreadCounts.TryGetValue(conv.PeerIdentity, out int prevDm) ? prevDm : 0;
        int effectiveDmUnread = !isIgnored ? conv.UnreadCount : 0;
        _prevDmUnreadCounts[conv.PeerIdentity] = effectiveDmUnread;
        if (effectiveDmUnread > 0)
        {
            (double padX, double minSize) = MumboAccentPalette.GetUnreadBadgeMetrics(effectiveDmUnread);
            var badge = new Border
            {
                Padding = new Thickness(padX, 0, padX, 0),
                MinWidth = minSize,
                MinHeight = minSize,
                CornerRadius = new CornerRadius(minSize * 0.5),
                Background = BrushDmUnreadBg,
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = UnreadBadgeFormatter.FormatBadgeText(effectiveDmUnread),
                    FontSize = 10,
                    FontWeight = FontWeights.Bold,
                    Foreground = BrushWhite,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };
            if (effectiveDmUnread != prevDmUnread)
            {
                UiMotionHelper.PlayBadgePop(
                    badge,
                    _animationsEnabled,
                    fromScale: 0.78,
                    animateOpacity: prevDmUnread == 0);
            }

            Grid.SetColumn(badge, 1);
            bottomLine.Children.Add(badge);
        }

        var surface = new MacSurface
        {
            Style = MacStyle(isSelected ? "MacDirectSelectedSurfaceStyle" : "MacRowHoverSurfaceStyle"),
            Radius = DirectMessageUiTokens.RowCornerRadius,
            // As on macOS, a conversation has no card until it is selected; Windows also shows one on hover.
            Opacity = isSelected ? 1 : 0,
        };
        var rowGrid = new Grid
        {
            ColumnSpacing = 8,
            Margin = new Thickness(DirectMessageUiTokens.RowHorizontalPadding, DirectMessageUiTokens.RowVerticalPadding, DirectMessageUiTokens.RowHorizontalPadding, DirectMessageUiTokens.RowVerticalPadding),
        };
        rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetColumn(avatarHost, 0);
        rowGrid.Children.Add(avatarHost);

        var textStack = new StackPanel
        {
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 2,
            Children = { topLine, bottomLine },
        };
        Grid.SetColumn(textStack, 1);
        rowGrid.Children.Add(textStack);

        var card = new Border
        {
            CornerRadius = new CornerRadius(DirectMessageUiTokens.RowCornerRadius),
            Background = BrushTransparent,
            Child = new Grid { Children = { surface, rowGrid } },
        };
        if (!isSelected)
        {
            card.PointerEntered += (_, _) => surface.Opacity = 1;
            card.PointerExited += (_, _) => surface.Opacity = 0;
        }

        string status = isOnline ? "Online" : "Offline";
        string unreadA11y = !isIgnored && conv.UnreadCount > 0
            ? $", {DirectMessageFormatter.FormatUnreadAccessibilityLabel(conv.UnreadCount)}"
            : string.Empty;
        AutomationProperties.SetName(card, $"{displayName}, {status}, {preview}{unreadA11y}");
        card.Tapped += (_, _) => DirectConversationSelected?.Invoke(this, conv.PeerIdentity);
        return card;
    }

    private void ShowNewDirectMessagePicker(FrameworkElement anchor)
    {
        var flyout = new Flyout { Placement = FlyoutPlacementMode.BottomEdgeAlignedRight };
        flyout.Opened += (_, _) => _openFlyoutCount++;
        flyout.Closed += (_, _) =>
        {
            _openFlyoutCount = Math.Max(0, _openFlyoutCount - 1);
            if (_openFlyoutCount == 0 && _pendingRebuild)
            {
                _pendingRebuild = false;
                RebuildOrUpdateInPlace(forceRebuild: false);
            }
        };
        var root = new StackPanel
        {
            Width = DirectMessageUiTokens.PickerWidth,
            Spacing = 8,
            Padding = new Thickness(4),
        };
        root.Children.Add(new TextBlock
        {
            Text = "New Direct Message",
            FontSize = 14,
            FontWeight = FontWeights.SemiBold,
            Foreground = BrushPrimaryText,
        });

        var searchBox = new TextBox
        {
            PlaceholderText = "Search people…",
            Height = 32,
            CornerRadius = new CornerRadius(8),
            FontSize = 12,
        };
        root.Children.Add(searchBox);

        var listPanel = new StackPanel { Spacing = 2 };
        var scroller = new ScrollViewer
        {
            MaxHeight = DirectMessageUiTokens.PickerMaxHeight - 92,
            VerticalScrollBarVisibility = ScrollBarVisibility.Auto,
            Content = listPanel,
        };
        root.Children.Add(scroller);

        void Populate(string filter)
        {
            listPanel.Children.Clear();
            IReadOnlyList<MentionCandidate> ranked = MentionCandidateSorter.Filter(
                filter,
                _directPickerPeople,
                _localIdentity,
                includeAll: false,
                isDirectMessage: true,
                maxResults: 40);
            if (ranked.Count == 0)
            {
                listPanel.Children.Add(new TextBlock
                {
                    Text = "No matching people",
                    FontSize = 12,
                    Foreground = BrushMuted,
                    Margin = new Thickness(6, 12, 6, 12),
                    HorizontalAlignment = HorizontalAlignment.Center,
                });
                return;
            }

            foreach (MentionCandidate person in ranked)
            {
                bool isIgnored = person.IsIgnored || _ignoredIdentities.Contains(person.Identity);
                bool isOnline = person.IsOnline || person.IsInActiveChannel || _onlineIdentities.Contains(person.Identity);
                (byte r, byte g, byte b) = AvatarFallbackStyle.GetColorForSeed(person.Identity);

                var avatarHost = new Grid { Width = DirectMessageUiTokens.PickerAvatarSize + 2, Height = DirectMessageUiTokens.PickerAvatarSize + 2 };
                avatarHost.Children.Add(new Border
                {
                    Width = DirectMessageUiTokens.PickerAvatarSize,
                    Height = DirectMessageUiTokens.PickerAvatarSize,
                    CornerRadius = new CornerRadius(DirectMessageUiTokens.PickerAvatarSize / 2.0),
                    Background = BrushFromArgb(0xFF, r, g, b),
                    HorizontalAlignment = HorizontalAlignment.Left,
                    VerticalAlignment = VerticalAlignment.Center,
                    Child = new TextBlock
                    {
                        Text = AvatarFallbackStyle.GetInitialCharacter(person.DisplayName, person.Identity),
                        FontSize = 12,
                        FontWeight = FontWeights.SemiBold,
                        Foreground = BrushWhite,
                        HorizontalAlignment = HorizontalAlignment.Center,
                        VerticalAlignment = VerticalAlignment.Center,
                    },
                });
                if (isOnline)
                {
                    avatarHost.Children.Add(new Ellipse
                    {
                        Width = 8,
                        Height = 8,
                        Fill = BrushGreen,
                        Stroke = GetPresenceDotRingBrush(),
                        StrokeThickness = 1.5,
                        HorizontalAlignment = HorizontalAlignment.Right,
                        VerticalAlignment = VerticalAlignment.Bottom,
                    });
                }

                var rowGrid = new Grid { ColumnSpacing = 10 };
                rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                rowGrid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                Grid.SetColumn(avatarHost, 0);
                rowGrid.Children.Add(avatarHost);

                string personDisplayName = DirectMessageDisplayHelper.ResolveTitle(person.DisplayName, username: null, person.Identity);
                string? personHandle = ResolvedIdentitySummary.ResolvePreferredHandle(username: null, person.Identity);
                var infoStack = new StackPanel
                {
                    VerticalAlignment = VerticalAlignment.Center,
                    Spacing = 1,
                };
                infoStack.Children.Add(new TextBlock
                {
                    Text = personDisplayName,
                    FontSize = 13,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = BrushPrimaryText,
                    TextTrimming = TextTrimming.CharacterEllipsis,
                });
                if (personHandle is not null)
                {
                    infoStack.Children.Add(new TextBlock
                    {
                        Text = $"@{personHandle}",
                        FontSize = 11,
                        Foreground = BrushMuted,
                    });
                }
                Grid.SetColumn(infoStack, 1);
                rowGrid.Children.Add(infoStack);

                if (isIgnored)
                {
                    var ignoredPill = new Border
                    {
                        Padding = new Thickness(6, 2, 6, 2),
                        CornerRadius = new CornerRadius(8),
                        Background = BrushPillBg,
                        VerticalAlignment = VerticalAlignment.Center,
                        Child = new TextBlock { Text = "Ignored", FontSize = 10, FontWeight = FontWeights.SemiBold, Foreground = BrushMuted },
                    };
                    Grid.SetColumn(ignoredPill, 2);
                    rowGrid.Children.Add(ignoredPill);
                }

                var itemBtn = new Button
                {
                    HorizontalAlignment = HorizontalAlignment.Stretch,
                    HorizontalContentAlignment = HorizontalAlignment.Stretch,
                    MinHeight = DirectMessageUiTokens.PickerRowHeight,
                    Padding = new Thickness(8, 4, 8, 4),
                    CornerRadius = new CornerRadius(8),
                    Background = BrushTransparent,
                    BorderThickness = new Thickness(0),
                    Content = rowGrid,
                };
                ApplyTransparentButtonOverrides(itemBtn);
                itemBtn.Click += (_, _) =>
                {
                    flyout.Hide();
                    DirectConversationSelected?.Invoke(this, person.Identity);
                };
                listPanel.Children.Add(itemBtn);
            }
        }

        Populate(string.Empty);
        searchBox.TextChanged += (_, _) => Populate(searchBox.Text);
        flyout.Content = root;
        flyout.ShowAt(anchor);
    }

    private SolidColorBrush GetPresenceDotRingBrush() =>
        ActualTheme == ElementTheme.Light
            ? BrushFromArgb(0xFF, 0xEE, 0xEE, 0xEE)
            : BrushFromArgb(0xFF, 0x42, 0x42, 0x42);

    private void ApplyTransparentButtonOverrides(Button button)
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        SolidColorBrush hoverBg = isLight
            ? BrushFromArgb(0x14, 0x00, 0x00, 0x00)
            : BrushFromArgb(0x1A, 0xFF, 0xFF, 0xFF);
        SolidColorBrush pressedBg = isLight
            ? BrushFromArgb(0x24, 0x00, 0x00, 0x00)
            : BrushFromArgb(0x29, 0xFF, 0xFF, 0xFF);
        SolidColorBrush fg = isLight ? BrushFromArgb(0xFF, 0x1C, 0x1C, 0x1E) : BrushPrimaryText;

        button.Resources["ButtonBackgroundPointerOver"] = hoverBg;
        button.Resources["ButtonBackgroundPressed"] = pressedBg;
        button.Resources["ButtonForegroundPointerOver"] = fg;
        button.Resources["ButtonForegroundPressed"] = fg;
    }

    private void UpdateEmptyState(int visibleChannelCount)
    {
        TreeEdgeOverlay.HasContent = visibleChannelCount > 0;
        TreeEdgeOverlay.Refresh();
        if (visibleChannelCount > 0)
        {
            EmptyStateText.Visibility = Visibility.Collapsed;
            return;
        }

        string query = _searchQuery.Trim();
        EmptyStateText.Text = query.Length > 0
            ? $"No channels or participants match \"{query}\"."
            : "No channels available.";
        EmptyStateText.Visibility = Visibility.Visible;
    }

    private bool CollectFilteredNodeRows(
        ChannelNode node,
        int depth,
        string query,
        bool isFiltering,
        ref int visibleChannelCount,
        Action<string, string, Func<UIElement>, (string ChannelId, string Identity)?> addOrReuseRow)
    {
        Channel channel = node.Channel;
        bool isActive = string.Equals(channel.Id, ActiveChannelId, StringComparison.Ordinal);
        bool isSelected = string.Equals(channel.Id, SelectedChannelId, StringComparison.Ordinal);
        bool isSwitching = !string.IsNullOrEmpty(SwitchingChannelId)
            && string.Equals(channel.Id, SwitchingChannelId, StringComparison.Ordinal)
            && SwitchPhase is { } sp
            && sp.IsInFlight();

        IReadOnlyList<ParticipantState> allParticipants = GetParticipants(channel.Id);

        bool channelMatches = !isFiltering
            || channel.Name.Contains(query, StringComparison.OrdinalIgnoreCase)
            || (!string.IsNullOrEmpty(channel.Description)
                && channel.Description.Contains(query, StringComparison.OrdinalIgnoreCase));

        List<ParticipantState> visibleParticipants;
        if (!isFiltering || channelMatches)
        {
            visibleParticipants = new List<ParticipantState>(allParticipants);
        }
        else
        {
            visibleParticipants = allParticipants
                .Where(p => ParticipantMatchesQuery(p, query))
                .ToList();
        }

        bool anyDescendantMatches = isFiltering && HasMatchingDescendant(node.Children, query);
        if (isFiltering && !channelMatches && visibleParticipants.Count == 0 && !anyDescendantMatches)
        {
            return false;
        }

        visibleChannelCount++;
        bool isCollapsed = !isFiltering && _collapsedChannelIds.Contains(channel.Id);
        int liveCount = GetLiveStreamCount(channel.Id);
        int unreadCount = GetUnreadCount(channel.Id);
        int mentionCount = GetMentionUnreadCount(channel.Id);
        bool canDelete = _canDeleteChannel?.Invoke(channel.Id) ?? (channel.ParentId is not null);
        string channelRowSig = $"C:{depth}:{channel.Id}:{channel.Name}:{channel.Description}:{channel.MaxUsers}:{allParticipants.Count}:{liveCount}:{unreadCount}:{mentionCount}:{(isActive ? 1 : 0)}{(isSwitching ? 1 : 0)}:{SwitchPhase?.ToWireName() ?? string.Empty}:{(channel.E2eeEnabled ? 1 : 0)}{(channel.AllowScreenShare ? 1 : 0)}{(channel.AllowVideo ? 1 : 0)}{(channel.MyPermissions?.Move == true ? 1 : 0)}{(channel.MyPermissions?.Enter == false ? 0 : 1)}{(channel.HasPassword ? 1 : 0)}{(int)node.PresentationKind}{(canDelete ? 1 : 0)}{(isCollapsed ? 1 : 0)}:{node.Children.Count}:{(_animationsEnabled ? 1 : 0)}:{(ActualTheme == ElementTheme.Light ? 'L' : 'D')}";

        ChannelNode capturedNode = node;
        int capturedDepth = depth;
        int capturedParticipantCount = allParticipants.Count;
        bool capturedCollapsed = isCollapsed;
        addOrReuseRow(
            $"C:{channel.Id}",
            channelRowSig,
            () => BuildChannelRow(capturedNode, capturedDepth, capturedParticipantCount, capturedCollapsed),
            null);
        if (_channelSelectionSetters.TryGetValue(channel.Id, out Action<bool>? setSelected))
        {
            setSelected(isSelected);
        }

        foreach (ParticipantState participant in visibleParticipants)
        {
            SocialEntry? social = !participant.IsLocal ? _socialLists?.GetEntry(participant.Identity) : null;
            bool canDrag = ParticipantMoveResolver.CanDragParticipant(
                participant.IsLocal, channel.Id, _flatChannels, _canModerateParticipants);
            // Speaking state is intentionally omitted so speaking flips patch strictly in place.
            string pRowSig = $"P:{channel.Id}:{depth}:{participant.Identity}:{participant.DisplayName}:{(participant.IsLocal ? 1 : 0)}{(participant.IsMuted ? 1 : 0)}{(participant.IsDeafened ? 1 : 0)}{(participant.IsServerMuted ? 1 : 0)}{(participant.IsServerDeafened ? 1 : 0)}{(participant.IsLocalMuted ? 1 : 0)}{(canDrag ? 1 : 0)}:{(social?.IsFriend == true ? 'F' : '-')}{(social?.IsIgnored == true ? 'I' : '-')}{(social?.IgnoreVoiceUnmuteOverride == true ? 'U' : '-')}:{social?.Alias ?? string.Empty}:{social?.Note ?? string.Empty}:{participant.AvatarUrl ?? string.Empty}:{participant.AvatarBytes?.Length ?? 0}:{(int)Math.Round(participant.LocalVolume * 100.0)}:{(_animationsEnabled ? 1 : 0)}:{(ActualTheme == ElementTheme.Light ? 'L' : 'D')}";
            ParticipantState capturedParticipant = participant;
            string capturedChannelId = channel.Id;
            addOrReuseRow(
                $"P:{channel.Id}\0{participant.Identity}",
                pRowSig,
                () => BuildParticipantRow(capturedChannelId, capturedParticipant, capturedDepth),
                (channel.Id, participant.Identity));
        }

        bool isJustExpandedParent = !isCollapsed
            && string.Equals(_justToggledChannelId, channel.Id, StringComparison.Ordinal);
        if (!isCollapsed)
        {
            foreach (ChannelNode child in node.Children)
            {
                CollectFilteredNodeRows(child, depth + 1, query, isFiltering, ref visibleChannelCount, addOrReuseRow);
                if (isJustExpandedParent
                    && _rowCacheByKey.TryGetValue($"C:{child.Channel.Id}", out CachedTreeRow? childRow)
                    && childRow.Element is FrameworkElement childFe)
                {
                    UiMotionHelper.PlayCrossfade(
                        childFe,
                        _animationsEnabled,
                        UiMotionTokenKind.StateCrossfade,
                        fromOffsetY: -4.0);
                }
            }
        }

        if (string.Equals(_justToggledChannelId, channel.Id, StringComparison.Ordinal))
        {
            _justToggledChannelId = null;
        }

        return true;
    }

    private bool HasMatchingDescendant(IReadOnlyList<ChannelNode> children, string query)
    {
        foreach (ChannelNode child in children)
        {
            Channel ch = child.Channel;
            if (ch.Name.Contains(query, StringComparison.OrdinalIgnoreCase)
                || (!string.IsNullOrEmpty(ch.Description)
                    && ch.Description.Contains(query, StringComparison.OrdinalIgnoreCase)))
            {
                return true;
            }

            foreach (ParticipantState p in GetParticipants(ch.Id))
            {
                if (ParticipantMatchesQuery(p, query))
                {
                    return true;
                }
            }

            if (HasMatchingDescendant(child.Children, query))
            {
                return true;
            }
        }

        return false;
    }

    private bool ParticipantMatchesQuery(ParticipantState participant, string query)
    {
        if (participant.DisplayName.Contains(query, StringComparison.OrdinalIgnoreCase)
            || participant.Identity.Contains(query, StringComparison.OrdinalIgnoreCase))
        {
            return true;
        }

        if (_socialLists is not null)
        {
            string? alias = _socialLists.GetAlias(participant.Identity);
            if (alias is not null && alias.Contains(query, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }

            string? note = _socialLists.GetNote(participant.Identity);
            if (note is not null && note.Contains(query, StringComparison.OrdinalIgnoreCase))
            {
                return true;
            }
        }

        return false;
    }

    private Border BuildChannelRow(ChannelNode node, int depth, int participantCount, bool isCollapsed)
    {
        Channel channel = node.Channel;
        ChannelPresentationKind presentationKind = node.PresentationKind;
        ChannelRowPresentation presentation = ChannelRowPresentation.Resolve(presentationKind, isCollapsed);
        bool isActive = string.Equals(channel.Id, ActiveChannelId, StringComparison.Ordinal);
        bool isSelected = string.Equals(channel.Id, SelectedChannelId, StringComparison.Ordinal);
        bool isSwitching = !string.IsNullOrEmpty(SwitchingChannelId)
            && string.Equals(channel.Id, SwitchingChannelId, StringComparison.Ordinal)
            && SwitchPhase is { } sp
            && sp.IsInFlight();
        double leftIndent = Math.Min(depth, MaxVisualIndentDepth) * DesktopIndentUnit;

        string? ResolveSurfaceStyle() => isActive ? "MacRowActiveSurfaceStyle"
            : isSelected ? "MacRowSelectedSurfaceStyle"
            : isSwitching || presentation.UsesRowSurfaceWhenUnselected ? "MacRowSurfaceStyle"
            : null;
        var surface = new MacSurface { Radius = RowCornerRadius };
        RestoreChannelCardStyle();

        // The transparent card keeps hit testing, focus, drop and menu handling; the surface draws the look.
        var card = new Border
        {
            Margin = new Thickness(0, presentation.TopMargin, 0, 0),
            IsTabStop = true,
            UseSystemFocusVisuals = true,
            MinHeight = RowMinHeight,
            CornerRadius = new CornerRadius(RowCornerRadius),
            Background = BrushTransparent,
            Opacity = presentation.GetEffectiveOpacity(),
            AllowDrop = true,
        };

        void RestoreChannelCardStyle()
        {
            surface.ClearValue(MacSurface.FillProperty);
            surface.ClearValue(MacSurface.StrokeProperty);
            surface.ClearValue(MacSurface.StrokeWidthProperty);
            string? surfaceStyle = ResolveSurfaceStyle();
            surface.Style = surfaceStyle is null ? null : MacStyle(surfaceStyle);
            if (isSwitching && !isActive && !isSelected)
            {
                surface.Fill = BrushSwitchingChannelBg;
                surface.Stroke = BrushSwitchingChannelBorder;
            }
        }

        if (!isActive && !isSwitching && presentation.UsesRowSurfaceWhenUnselected)
        {
            card.PointerEntered += (_, _) =>
            {
                if (!isSelected)
                {
                    surface.Style = MacStyle("MacRowHoverSurfaceStyle");
                }
            };
            card.PointerExited += (_, _) =>
            {
                if (!isSelected)
                {
                    surface.Style = MacStyle("MacRowSurfaceStyle");
                }
            };
        }

        _channelSelectionSetters[channel.Id] = selected =>
        {
            if (isSelected != selected)
            {
                isSelected = selected;
                RestoreChannelCardStyle();
            }
        };

        bool isDragHighlighted = false;
        card.DragOver += (_, e) =>
        {
            DraggedParticipantPayload? payload = _activeDragPayload;
            if (payload is null)
            {
                e.AcceptedOperation = DataPackageOperation.None;
                return;
            }

            ParticipantMoveActionKind action = ResolveDropAction(payload, channel.Id);
            if (IsExecutableMoveAction(action))
            {
                e.AcceptedOperation = DataPackageOperation.Move;
                if (e.DragUIOverride is not null)
                {
                    e.DragUIOverride.Caption = payload.IsLocal
                        ? $"Move to {channel.Name}"
                        : $"Move {payload.DisplayName} to {channel.Name}";
                    e.DragUIOverride.IsCaptionVisible = true;
                }

                bool isLight = ActualTheme == ElementTheme.Light;
                surface.Fill = isLight ? BrushDropTargetBgLight : BrushDropTargetBgDark;
                surface.Stroke = isLight ? BrushDropTargetBorderLight : BrushDropTargetBorderDark;
                surface.StrokeWidth = 1.75;
                if (!isDragHighlighted)
                {
                    isDragHighlighted = true;
                    UiMotionHelper.PlayCrossfade(
                        surface,
                        _animationsEnabled,
                        UiMotionTokenKind.SelectionHighlight,
                        fromOpacity: 0.65,
                        toOpacity: 1.0);
                }
            }
            else
            {
                e.AcceptedOperation = DataPackageOperation.None;
                isDragHighlighted = false;
                RestoreChannelCardStyle();
            }

            e.Handled = true;
        };

        card.DragLeave += (_, _) =>
        {
            isDragHighlighted = false;
            RestoreChannelCardStyle();
            UiMotionHelper.PlayCrossfade(
                surface,
                _animationsEnabled,
                UiMotionTokenKind.SelectionHighlight,
                fromOpacity: 0.78,
                toOpacity: 1.0);
        };

        card.Drop += async (_, e) =>
        {
            RestoreChannelCardStyle();
            DraggedParticipantPayload? payload = _activeDragPayload;
            _activeDragPayload = null;

            if (payload is null)
            {
                try
                {
                    if (e.DataView.Contains(ParticipantMoveResolver.DragDataFormat))
                    {
                        object raw = await e.DataView.GetDataAsync(ParticipantMoveResolver.DragDataFormat);
                        if (raw is string json)
                        {
                            ParticipantMoveResolver.TryDeserializePayload(json, out payload);
                        }
                    }
                }
                catch
                {
                    payload = null;
                }
            }

            if (payload is null)
            {
                return;
            }

            ParticipantMoveActionKind action = ResolveDropAction(payload, channel.Id);
            if (IsExecutableMoveAction(action))
            {
                e.Handled = true;
                ParticipantMoveRequested?.Invoke(
                    this,
                    new ParticipantMoveRequestEventArgs(
                        payload.SourceChannelId,
                        channel.Id,
                        payload.Identity,
                        payload.DisplayName,
                        payload.IsLocal));
            }
        };

        var grid = new Grid
        {
            ColumnSpacing = 4,
            Margin = new Thickness(8 + leftIndent, 4, 8, 4),
        };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        // Column 0: Expand/collapse chevron (14px width)
        if (node.Children.Count > 0)
        {
            var chevronIcon = new MacIcon
            {
                Data = MacIconData("MacIconChevronRight"),
                Width = 11,
                Height = 11,
                Foreground = isActive ? BrushActiveText : BrushMuted,
                RenderTransformOrigin = new Point(0.5, 0.5),
                RenderTransform = new RotateTransform
                {
                    Angle = UiMotionTokens.GetDisclosureChevronDegrees(!isCollapsed),
                },
            };
            if (string.Equals(_justToggledChannelId, channel.Id, StringComparison.Ordinal))
            {
                UiMotionHelper.AnimateChevronRotation(
                    chevronIcon,
                    fromDegrees: UiMotionTokens.GetDisclosureChevronDegrees(!_justToggledChannelWasCollapsed),
                    toDegrees: UiMotionTokens.GetDisclosureChevronDegrees(!isCollapsed),
                    _animationsEnabled);
            }

            var chevronBtn = new Button
            {
                Width = 16,
                Height = 20,
                MinWidth = 16,
                MinHeight = 20,
                Padding = new Thickness(0),
                Background = BrushTransparent,
                BorderThickness = new Thickness(0),
                VerticalAlignment = VerticalAlignment.Center,
                Content = chevronIcon,
            };
            AutomationProperties.SetName(
                chevronBtn,
                isCollapsed ? $"Expand {channel.Name}" : $"Collapse {channel.Name}");

            string channelId = channel.Id;
            chevronBtn.Tapped += (_, e) => e.Handled = true;
            chevronBtn.DoubleTapped += (_, e) => e.Handled = true;
            chevronBtn.Click += (_, _) =>
            {
                bool wasCollapsed = _collapsedChannelIds.Contains(channelId);
                if (!wasCollapsed)
                {
                    _collapsedChannelIds.Add(channelId);
                }
                else
                {
                    _collapsedChannelIds.Remove(channelId);
                }

                _justToggledChannelId = channelId;
                _justToggledChannelWasCollapsed = wasCollapsed;
                RebuildOrUpdateInPlace(forceRebuild: true);
            };
            Grid.SetColumn(chevronBtn, 0);
            grid.Children.Add(chevronBtn);
        }
        else
        {
            var spacer = new Border { Width = 14 };
            Grid.SetColumn(spacer, 0);
            grid.Children.Add(spacer);
        }

        // Column 1: Leading glyph ('#' for enterable channels, folder for category, blocked for restricted leaf)
        if (presentation.UsesHashGlyph)
        {
            var hashIcon = new MacIcon
            {
                Data = MacIconData("MacIconHash"),
                Width = 15,
                Height = 15,
                Foreground = isActive ? BrushActiveText : (isSwitching ? BrushBlue : BrushMuted),
                VerticalAlignment = VerticalAlignment.Center,
            };
            Grid.SetColumn(hashIcon, 1);
            grid.Children.Add(hashIcon);
        }
        else
        {
            var leadingIcon = new FontIcon
            {
                Glyph = presentation.LeadingGlyph,
                Width = 14,
                FontSize = presentation.LeadingIconFontSize,
                Opacity = presentation.LeadingIconOpacity,
                Foreground = isActive ? BrushActiveText : (isSwitching ? BrushBlue : BrushMuted),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            if (!string.IsNullOrEmpty(presentation.LeadingIconAccessibilityLabel))
            {
                AutomationProperties.SetName(leadingIcon, presentation.LeadingIconAccessibilityLabel);
            }

            if (!string.IsNullOrEmpty(presentation.LeadingIconToolTip))
            {
                ToolTipService.SetToolTip(leadingIcon, presentation.LeadingIconToolTip);
            }

            Grid.SetColumn(leadingIcon, 1);
            grid.Children.Add(leadingIcon);
        }

        // Column 2: Channel name (desktop body)
        var nameText = new TextBlock
        {
            Text = channel.Name,
            FontSize = presentation.TitleFontSize,
            FontWeight = (isActive || isSwitching || presentation.UsesSemiBoldTitle)
                ? FontWeights.SemiBold
                : (presentation.UsesRegularTitle ? FontWeights.Normal : FontWeights.Medium),
            Foreground = isActive
                ? BrushActiveText
                : (isSwitching ? BrushBlue : (presentation.UsesSecondaryTitle ? BrushMuted : BrushPrimaryText)),
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(nameText, 2);
        grid.Children.Add(nameText);

        // Column 3: Switching indicator, E2EE lock, media policy badges, and user count / max users capsule
        var badges = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };

        if (isSwitching)
        {
            if (_animationsEnabled)
            {
                var ring = new ProgressRing
                {
                    Width = 13,
                    Height = 13,
                    IsActive = true,
                    Foreground = BrushBlue,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                AutomationProperties.SetName(ring, "Switching channel");
                badges.Children.Add(ring);
            }
            else
            {
                var staticIndicator = new Border
                {
                    Width = 13,
                    Height = 13,
                    CornerRadius = new CornerRadius(6.5),
                    BorderThickness = new Thickness(1.75),
                    BorderBrush = BrushBlue,
                    VerticalAlignment = VerticalAlignment.Center,
                };
                AutomationProperties.SetName(staticIndicator, "Switching channel");
                badges.Children.Add(staticIndicator);
            }
        }

        int liveCount = GetLiveStreamCount(channel.Id);
        int prevLive = _prevLiveCounts.TryGetValue(channel.Id, out int pl) ? pl : 0;
        _prevLiveCounts[channel.Id] = liveCount;
        if (liveCount > 0)
        {
            var liveDot = new Ellipse
            {
                Width = 5,
                Height = 5,
                Fill = new SolidColorBrush(Colors.White),
                VerticalAlignment = VerticalAlignment.Center,
            };
            var liveText = new TextBlock
            {
                Text = LiveStageConstants.FormatLiveBadgeText(liveCount),
                FontSize = 9,
                FontWeight = FontWeights.Bold,
                CharacterSpacing = 30,
                Foreground = new SolidColorBrush(Colors.White),
                VerticalAlignment = VerticalAlignment.Center,
            };
            var liveContent = new StackPanel
            {
                Orientation = Orientation.Horizontal,
                Spacing = 4,
                VerticalAlignment = VerticalAlignment.Center,
            };
            liveContent.Children.Add(liveDot);
            liveContent.Children.Add(liveText);
            var liveBadge = new Border
            {
                Padding = new Thickness(6, 1, 6, 1),
                CornerRadius = new CornerRadius(999),
                Background = BrushLiveRed,
                VerticalAlignment = VerticalAlignment.Center,
                Child = liveContent,
            };
            if (liveCount != prevLive)
            {
                UiMotionHelper.PlayBadgePop(liveBadge, _animationsEnabled, fromScale: 0.78, animateOpacity: prevLive == 0);
            }

            string a11yLive = LiveStageConstants.FormatLiveAccessibilityLabel(liveCount);
            AutomationProperties.SetName(liveBadge, a11yLive);
            ToolTipService.SetToolTip(liveBadge, a11yLive);
            badges.Children.Add(liveBadge);
        }

        if (presentation.ShowsTrailingPasswordBadge)
        {
            var passwordIcon = new FontIcon
            {
                Glyph = "\uE72E",
                FontSize = 10,
                Foreground = BrushOrange,
                VerticalAlignment = VerticalAlignment.Center,
            };
            AutomationProperties.SetName(passwordIcon, "Password required");
            ToolTipService.SetToolTip(passwordIcon, "Password required to join");
            badges.Children.Add(passwordIcon);
        }

        if (channel.E2eeEnabled)
        {
            var lockIcon = new FontIcon
            {
                Glyph = "\uE72E",
                FontSize = 10,
                Foreground = isActive ? BrushActiveText : BrushGreen,
                VerticalAlignment = VerticalAlignment.Center,
            };
            ToolTipService.SetToolTip(lockIcon, WorkspaceFormatting.GetE2eeStatusLabel(channel));
            badges.Children.Add(lockIcon);
        }

        if (channel.AllowScreenShare)
        {
            var shareIcon = new FontIcon
            {
                Glyph = "\uE7F4",
                FontSize = 10,
                Foreground = BrushMuted,
                VerticalAlignment = VerticalAlignment.Center,
            };
            ToolTipService.SetToolTip(shareIcon, "Screen sharing enabled");
            badges.Children.Add(shareIcon);
        }

        if (channel.AllowVideo)
        {
            var videoIcon = new FontIcon
            {
                Glyph = "\uE714",
                FontSize = 10,
                Foreground = BrushMuted,
                VerticalAlignment = VerticalAlignment.Center,
            };
            ToolTipService.SetToolTip(videoIcon, "Camera video enabled");
            badges.Children.Add(videoIcon);
        }

        int mentionCount = GetMentionUnreadCount(channel.Id);
        int prevMention = _prevMentionCounts.TryGetValue(channel.Id, out int pm) ? pm : 0;
        _prevMentionCounts[channel.Id] = mentionCount;
        if (mentionCount > 0)
        {
            var mentionBadge = new Border
            {
                Padding = new Thickness(5, 1, 5, 1),
                MinWidth = MentionUiTokens.SidebarBadgeMinWidth,
                MinHeight = MentionUiTokens.SidebarBadgeHeight,
                CornerRadius = new CornerRadius(MentionUiTokens.SidebarBadgeHeight / 2.0),
                Background = BrushMentionBadgeBg,
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = "@",
                    FontSize = MentionUiTokens.SidebarBadgeFontSize,
                    FontWeight = FontWeights.Bold,
                    Foreground = BrushWhite,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    TextAlignment = TextAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };
            if (mentionCount != prevMention)
            {
                UiMotionHelper.PlayBadgePop(mentionBadge, _animationsEnabled, fromScale: 0.78, animateOpacity: prevMention == 0);
            }

            string a11yMention = MentionBadgeFormatter.FormatAccessibilityLabel(mentionCount);
            AutomationProperties.SetName(mentionBadge, a11yMention);
            ToolTipService.SetToolTip(mentionBadge, a11yMention);
            badges.Children.Add(mentionBadge);
        }

        int unreadCount = GetUnreadCount(channel.Id);
        int prevUnread = _prevUnreadCounts.TryGetValue(channel.Id, out int pu) ? pu : 0;
        _prevUnreadCounts[channel.Id] = unreadCount;
        if (unreadCount > 0)
        {
            string badgeText = UnreadBadgeFormatter.FormatBadgeText(unreadCount);
            (double badgePadX, double badgeMinSize) = MumboAccentPalette.GetUnreadBadgeMetrics(unreadCount);
            SolidColorBrush badgeBg = ActualTheme == ElementTheme.Light ? BrushUnreadLightBg : BrushUnreadDarkBg;
            var unreadBadge = new Border
            {
                Padding = new Thickness(badgePadX, 0, badgePadX, 0),
                MinWidth = badgeMinSize,
                MinHeight = badgeMinSize,
                CornerRadius = new CornerRadius(badgeMinSize * 0.5),
                Background = badgeBg,
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = badgeText,
                    FontSize = 10,
                    FontWeight = FontWeights.Bold,
                    Foreground = BrushWhite,
                    HorizontalAlignment = HorizontalAlignment.Center,
                    TextAlignment = TextAlignment.Center,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };
            if (unreadCount != prevUnread)
            {
                UiMotionHelper.PlayBadgePop(unreadBadge, _animationsEnabled, fromScale: 0.78, animateOpacity: prevUnread == 0);
            }

            string a11yUnread = UnreadBadgeFormatter.FormatAccessibilityLabel(unreadCount);
            AutomationProperties.SetName(unreadBadge, a11yUnread);
            ToolTipService.SetToolTip(unreadBadge, a11yUnread);
            badges.Children.Add(unreadBadge);
        }

        string pillLabel = WorkspaceFormatting.FormatUserCountPill(participantCount, channel.MaxUsers);
        if (!string.IsNullOrEmpty(pillLabel))
        {
            bool isFull = WorkspaceFormatting.IsChannelFull(participantCount, channel.MaxUsers);
            badges.Children.Add(new Border
            {
                Padding = new Thickness(6, 1, 6, 1),
                MinHeight = 20,
                CornerRadius = new CornerRadius(10),
                Background = BrushPillBg,
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = pillLabel,
                    FontSize = 10,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = isFull ? BrushRed : BrushMuted,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            });
        }

        Grid.SetColumn(badges, 3);
        grid.Children.Add(badges);

        card.Child = new Grid { Children = { surface, grid } };
        card.ContextFlyout = BuildChannelContextFlyout(channel, isActive, liveCount, presentation);
        card.KeyDown += (_, e) =>
        {
            if (e.Key == VirtualKey.Enter && ReferenceEquals(e.OriginalSource, card))
            {
                if (presentationKind.IsCategoryFolder())
                {
                    if (!_collapsedChannelIds.Remove(channel.Id))
                    {
                        _collapsedChannelIds.Add(channel.Id);
                    }

                    RebuildOrUpdateInPlace(forceRebuild: true);
                }
                else if (presentationKind.ShowsJoinAction())
                {
                    ChannelJoinRequested?.Invoke(this, channel);
                }

                e.Handled = true;
            }
        };
        // WinUI raises DoubleTapped instead of a second Tapped for the second click of a double-click.
        card.Tapped += (_, _) => HandleTap(isSystemDoubleTap: false);
        card.DoubleTapped += (_, e) =>
        {
            e.Handled = true;
            HandleTap(isSystemDoubleTap: true);
        };

        void HandleTap(bool isSystemDoubleTap)
        {
            ChannelRowTapDecision decision = ChannelRowPresentation.ResolveTap(
                presentationKind,
                channel.Id,
                _lastChannelTapId,
                _lastChannelTapTimeMs,
                Environment.TickCount64,
                GetDoubleClickTime(),
                isSystemDoubleTap);
            _lastChannelTapId = decision.NextLastTapChannelId;
            _lastChannelTapTimeMs = decision.NextLastTapTimestampMs;

            switch (decision.Action)
            {
                case ChannelRowTapAction.ToggleCollapse:
                    if (!_collapsedChannelIds.Remove(channel.Id))
                    {
                        _collapsedChannelIds.Add(channel.Id);
                    }

                    RebuildOrUpdateInPlace(forceRebuild: true);
                    break;
                case ChannelRowTapAction.Select:
                    if (!string.Equals(SelectedChannelId, channel.Id, StringComparison.Ordinal))
                    {
                        SelectedChannelId = channel.Id;
                        RebuildOrUpdateInPlace(forceRebuild: true);
                    }

                    ChannelSelected?.Invoke(this, channel);
                    break;
                case ChannelRowTapAction.SelectAndJoin:
                    if (!string.Equals(SelectedChannelId, channel.Id, StringComparison.Ordinal))
                    {
                        SelectedChannelId = channel.Id;
                        RebuildOrUpdateInPlace(forceRebuild: true);
                    }

                    ChannelSelected?.Invoke(this, channel);
                    ChannelJoinRequested?.Invoke(this, channel);
                    break;
            }
        }

        ToolTipService.SetToolTip(card, presentation.FormatRowToolTip(channel.Name, channel.Description, isCollapsed));
        AutomationProperties.SetName(card, presentation.FormatRowAccessibilityName(channel.Name));

        return card;
    }

    private int GetLiveStreamCount(string channelId) =>
        _liveStreamCountsByChannel.TryGetValue(channelId, out int count) && count > 0 ? count : 0;

    private int GetUnreadCount(string channelId) =>
        _unreadCountsByChannel.TryGetValue(channelId, out int count) && count > 0 ? count : 0;

    private MenuFlyout BuildChannelContextFlyout(
        Channel channel,
        bool isActive,
        int liveCount,
        ChannelRowPresentation presentation)
    {
        var flyout = new MenuFlyout();
        AttachFlyoutLifecycle(flyout);

        if (presentation.ShowsJoinMenuAction)
        {
            var joinItem = new MenuFlyoutItem
            {
                Text = isActive ? "Rejoin Channel" : "Join",
                Icon = new FontIcon { Glyph = "\uE717" },
            };
            joinItem.Click += (_, _) => ChannelJoinRequested?.Invoke(this, channel);
            flyout.Items.Add(joinItem);
        }

        if (isActive)
        {
            var goLiveItem = new MenuFlyoutItem
            {
                Text = "Go Live…",
                Icon = new FontIcon { Glyph = "\uE93E", Foreground = BrushLiveRed },
            };
            goLiveItem.Click += (_, _) => GoLiveRequested?.Invoke(this, channel);
            flyout.Items.Add(goLiveItem);
        }

        if (liveCount > 0)
        {
            var watchLiveItem = new MenuFlyoutItem
            {
                Text = "Watch Live",
                Icon = new FontIcon { Glyph = "\uE7F4", Foreground = BrushLiveRed },
            };
            watchLiveItem.Click += (_, _) => WatchLiveRequested?.Invoke(this, channel);
            flyout.Items.Add(watchLiveItem);
        }

        var infoItem = new MenuFlyoutItem
        {
            Text = "Channel Info…",
            Icon = new FontIcon { Glyph = "\uE946" },
        };
        infoItem.Click += (_, _) => ChannelInfoRequested?.Invoke(this, channel);
        flyout.Items.Add(infoItem);

        var editItem = new MenuFlyoutItem
        {
            Text = "Edit Channel",
            Icon = new FontIcon { Glyph = "\uE70F" },
        };
        editItem.Click += (_, _) => ChannelEditRequested?.Invoke(this, channel);
        flyout.Items.Add(editItem);

        var createSubItem = new MenuFlyoutItem
        {
            Text = "Create Subchannel",
            Icon = new FontIcon { Glyph = "\uE710" },
        };
        createSubItem.Click += (_, _) => ChannelCreateRequested?.Invoke(this, channel);
        flyout.Items.Add(createSubItem);

        flyout.Items.Add(new MenuFlyoutSeparator());

        var copyIdItem = new MenuFlyoutItem
        {
            Text = "Copy Channel ID",
            Icon = new FontIcon { Glyph = "\uE8C8" },
        };
        copyIdItem.Click += (_, _) => CopyTextToClipboard(channel.Id);
        flyout.Items.Add(copyIdItem);

        flyout.Items.Add(new MenuFlyoutSeparator());

        bool canDelete = _canDeleteChannel?.Invoke(channel.Id) ?? (channel.ParentId is not null);
        var deleteItem = new MenuFlyoutItem
        {
            Text = "Delete Channel",
            Icon = new FontIcon { Glyph = "\uE74D", Foreground = BrushRed },
            Foreground = BrushRed,
            IsEnabled = canDelete,
        };
        deleteItem.Click += (_, _) => ChannelDeleteRequested?.Invoke(this, channel);
        flyout.Items.Add(deleteItem);

        return flyout;
    }

    private Border BuildParticipantRow(string channelId, ParticipantState participant, int channelDepth)
    {
        bool speaking = IsEffectivelySpeaking(participant);
        double leftIndent = Math.Min(channelDepth, MaxVisualIndentDepth) * DesktopIndentUnit + ParticipantExtraIndent;
        bool hasAvatar = !string.IsNullOrWhiteSpace(participant.AvatarUrl)
            || (participant.AvatarBytes is { Length: > 0 });
        bool canDrag = ParticipantMoveResolver.CanDragParticipant(
            participant.IsLocal, channelId, _flatChannels, _canModerateParticipants);
        SocialEntry? socialEntry = !participant.IsLocal ? _socialLists?.GetEntry(participant.Identity) : null;
        bool isFriend = socialEntry is not null && socialEntry.IsFriend && !socialEntry.IsIgnored;
        bool isIgnored = socialEntry?.IsIgnored == true;
        string? localAlias = !participant.IsLocal ? _socialLists?.GetAlias(participant.Identity) : null;
        string? localNote = !participant.IsLocal ? _socialLists?.GetNote(participant.Identity) : null;
        string resolvedDisplayName = !participant.IsLocal && _socialLists is not null
            ? _socialLists.ResolveDisplayName(participant.Identity, participant.DisplayName)
            : participant.DisplayName;

        var rowBorder = new Border
        {
            Margin = new Thickness(leftIndent, 0, 2, 0),
            Padding = new Thickness(8, 3, 8, 3),
            MinHeight = RowMinHeight,
            CornerRadius = new CornerRadius(RowCornerRadius),
            BorderThickness = new Thickness(1),
            CanDrag = canDrag,
            Opacity = isIgnored ? 0.62 : 1.0,
        };

        if (canDrag)
        {
            var payload = new DraggedParticipantPayload(
                SourceChannelId: channelId,
                Identity: participant.Identity,
                DisplayName: participant.DisplayName,
                IsLocal: participant.IsLocal);
            rowBorder.DragStarting += (_, args) =>
            {
                _activeDragPayload = payload;
                args.AllowedOperations = DataPackageOperation.Move;
                args.Data.RequestedOperation = DataPackageOperation.Move;
                args.Data.SetData(
                    ParticipantMoveResolver.DragDataFormat,
                    ParticipantMoveResolver.SerializePayload(payload));
                args.Data.SetText(participant.DisplayName);
            };
            rowBorder.DropCompleted += (_, _) => _activeDragPayload = null;
        }

        var grid = new Grid { ColumnSpacing = 6 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        // Column 0: Avatar-only speaking glow (no circle behind missing avatar; green ring + glow only on avatar)
        bool isLight = ActualTheme == ElementTheme.Light;
        var avatarHost = new Grid
        {
            Width = 22,
            Height = 22,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var glowBrush = new RadialGradientBrush
        {
            Center = new Point(0.5, 0.5),
            GradientOrigin = new Point(0.5, 0.5),
            RadiusX = 0.5,
            RadiusY = 0.5,
        };
        global::Windows.UI.Color glowStart = hasAvatar
            ? (isLight ? ColorSpeakingGlowAvatarLight : ColorSpeakingGlowAvatarDark)
            : (isLight ? ColorSpeakingGlowLight : ColorSpeakingGlowDark);
        global::Windows.UI.Color glowEnd = isLight ? ColorSpeakingGlowFadeLight : ColorSpeakingGlowFadeDark;
        glowBrush.GradientStops.Add(new GradientStop { Color = glowStart, Offset = 0.0 });
        glowBrush.GradientStops.Add(new GradientStop { Color = glowStart, Offset = 0.35 });
        glowBrush.GradientStops.Add(new GradientStop { Color = glowEnd, Offset = 1.0 });

        double haloSize = hasAvatar ? 32.0 : 26.0;
        double haloMargin = (22.0 - haloSize) / 2.0;
        var glowHalo = new Ellipse
        {
            Width = haloSize,
            Height = haloSize,
            Margin = new Thickness(haloMargin),
            Fill = glowBrush,
            IsHitTestVisible = false,
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Opacity = speaking ? 1.0 : 0.0,
        };
        avatarHost.Children.Add(glowHalo);

        Ellipse? avatarCircle = null;
        ImageBrush? avatarImageBrush = null;
        MacIcon? bareSilhouette = null;

        if (hasAvatar)
        {
            avatarImageBrush = new ImageBrush { Stretch = Stretch.UniformToFill };
            avatarCircle = new Ellipse
            {
                Width = 22,
                Height = 22,
                Fill = avatarImageBrush,
                Stroke = speaking ? BrushGreen : BrushTransparent,
                StrokeThickness = speaking ? 1.75 : 0,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            avatarHost.Children.Add(avatarCircle);

            if (!string.IsNullOrWhiteSpace(participant.AvatarUrl)
                && Uri.TryCreate(participant.AvatarUrl, UriKind.Absolute, out Uri? avatarUri)
                && avatarUri.Scheme is "http" or "https" or "ms-appx")
            {
                try
                {
                    int decodePx = DecodedImageBudget.DefaultChannelAvatarDecodePixelWidth;
                    string urlKey = DecodedImageBudget.BuildSizedKey($"url:{avatarUri.AbsoluteUri}", decodePx, 0);
                    if (DecodedImageCache.Avatars.TryGet(urlKey, out BitmapImage? cachedUrlBitmap))
                    {
                        avatarImageBrush.ImageSource = cachedUrlBitmap;
                    }
                    else
                    {
                        long cacheGen = DecodedImageCache.Avatars.CurrentGeneration;
                        var uriBitmap = new BitmapImage(avatarUri)
                        {
                            DecodePixelType = DecodePixelType.Logical,
                            DecodePixelWidth = decodePx,
                        };
                        DecodedImageCache.Avatars.Set(
                            urlKey,
                            uriBitmap,
                            DecodedImageBudget.EstimateDecodedBytes(decodePx, decodePx),
                            cacheGen);
                        avatarImageBrush.ImageSource = uriBitmap;
                    }
                }
                catch
                {
                    // Invalid image URI falls back gracefully without crashing the tree.
                }
            }
        }
        else
        {
            bareSilhouette = new MacIcon
            {
                Data = MacIconData("MacIconPerson"),
                Width = 15,
                Height = 15,
                Foreground = speaking ? BrushGreen : BrushMuted,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            avatarHost.Children.Add(bareSilhouette);
        }

        Grid.SetColumn(avatarHost, 0);
        grid.Children.Add(avatarHost);

        // Column 1: Participant display name + optional friend/note badges, local user tag & volume pill
        var namePanel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 5,
            VerticalAlignment = VerticalAlignment.Center,
        };

        var nameText = new TextBlock
        {
            Text = resolvedDisplayName,
            FontSize = 13,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        namePanel.Children.Add(nameText);

        if (isFriend)
        {
            var friendIcon = new FontIcon
            {
                Glyph = "\uEB52",
                FontSize = 10,
                Foreground = BrushFromArgb(0xFF, 0xFF, 0x37, 0x5F),
                VerticalAlignment = VerticalAlignment.Center,
            };
            ToolTipService.SetToolTip(friendIcon, "Friend");
            AutomationProperties.SetName(friendIcon, "Friend");
            namePanel.Children.Add(friendIcon);
        }

        if (!string.IsNullOrEmpty(localNote))
        {
            var noteIcon = new FontIcon
            {
                Glyph = "\uE70B",
                FontSize = 10,
                Foreground = BrushMuted,
                VerticalAlignment = VerticalAlignment.Center,
            };
            ToolTipService.SetToolTip(noteIcon, $"Note: {localNote}");
            AutomationProperties.SetName(noteIcon, $"Custom note: {localNote}");
            namePanel.Children.Add(noteIcon);
        }

        if (!participant.IsLocal && Math.Abs(participant.LocalVolume - ParticipantAudioPreference.DefaultVolume) > 0.01)
        {
            namePanel.Children.Add(new Border
            {
                Padding = new Thickness(5, 0, 5, 1),
                CornerRadius = new CornerRadius(6),
                Background = BrushPillBg,
                VerticalAlignment = VerticalAlignment.Center,
                Child = new TextBlock
                {
                    Text = WorkspaceFormatting.FormatVolumePercent(participant.LocalVolume),
                    FontSize = 9,
                    FontWeight = FontWeights.SemiBold,
                    Foreground = participant.LocalVolume > 1.0 ? BrushOrange : BrushMuted,
                },
            });
        }

        Grid.SetColumn(namePanel, 1);
        grid.Children.Add(namePanel);

        // Column 2: Mute/deafen status glyphs (no speaking dot in NeoMumble v3)
        var statusIcons = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 4,
            VerticalAlignment = VerticalAlignment.Center,
        };

        if (isIgnored)
        {
            var ignoredIcon = new FontIcon
            {
                Glyph = "\uED1A",
                FontSize = 11,
                Foreground = BrushMuted,
            };
            string ignoredTooltip = socialEntry?.IgnoreVoiceUnmuteOverride == true
                ? "Ignored (chat hidden; voice manually unmuted)"
                : "Ignored user";
            ToolTipService.SetToolTip(ignoredIcon, ignoredTooltip);
            AutomationProperties.SetName(ignoredIcon, "Ignored user");
            statusIcons.Children.Add(ignoredIcon);
        }

        if (participant.IsLocalMuted)
        {
            var localMuteIcon = new FontIcon
            {
                Glyph = "\uE74F",
                FontSize = 11,
                Foreground = BrushYellow,
            };
            ToolTipService.SetToolTip(localMuteIcon, "Locally muted");
            statusIcons.Children.Add(localMuteIcon);
        }

        if (participant.IsServerDeafened)
        {
            statusIcons.Children.Add(new FontIcon { Glyph = "\uE74F", FontSize = 11, Foreground = BrushBlue });
            statusIcons.Children.Add(new FontIcon { Glyph = "\uEC54", FontSize = 11, Foreground = BrushBlue });
        }
        else if (participant.IsServerMuted)
        {
            if (participant.IsDeafened)
            {
                statusIcons.Children.Add(new FontIcon { Glyph = "\uE74F", FontSize = 11, Foreground = BrushRed });
            }

            statusIcons.Children.Add(new FontIcon { Glyph = "\uEC54", FontSize = 11, Foreground = BrushBlue });
        }
        else if (participant.IsDeafened)
        {
            statusIcons.Children.Add(new FontIcon { Glyph = "\uE74F", FontSize = 11, Foreground = BrushRed });
        }
        else if (participant.IsMuted)
        {
            statusIcons.Children.Add(new FontIcon { Glyph = "\uEC54", FontSize = 11, Foreground = BrushOrange });
        }

        Grid.SetColumn(statusIcons, 2);
        grid.Children.Add(statusIcons);

        var visual = new ParticipantRowVisual(rowBorder, glowHalo, avatarCircle, bareSilhouette, nameText, hasAvatar)
        {
            LastSpeaking = speaking,
        };
        ApplyParticipantSpeakingStyle(visual, participant, speaking);
        _participantVisuals[(channelId, participant.Identity)] = visual;

        if (participant.AvatarBytes is { Length: > 0 } avatarBytes && avatarImageBrush is not null)
        {
            int loadGen = ++visual.AvatarLoadGeneration;
            _ = LoadParticipantAvatarBytesAsync(visual, avatarImageBrush, avatarBytes, loadGen);
        }

        rowBorder.Child = grid;
        rowBorder.ContextFlyout = BuildParticipantContextFlyout(channelId, participant, canDrag);
        rowBorder.Tapped += (_, args) =>
        {
            if (args.Handled)
            {
                return;
            }

            ParticipantProfileRequested?.Invoke(
                this,
                new ParticipantProfileRequestedEventArgs(participant, rowBorder));
        };
        string statusLabel = WorkspaceFormatting.FormatParticipantStatusLabel(participant);
        if (!string.IsNullOrEmpty(localAlias) && !string.Equals(localAlias, participant.DisplayName, StringComparison.Ordinal))
        {
            statusLabel = $"{localAlias} ({participant.DisplayName}) — {statusLabel}";
        }
        if (isFriend)
        {
            statusLabel = $"{statusLabel} · Friend";
        }
        if (isIgnored)
        {
            statusLabel = $"{statusLabel} · Ignored";
        }
        if (!string.IsNullOrEmpty(localNote))
        {
            statusLabel = $"{statusLabel}\nNote: {localNote}";
        }

        ToolTipService.SetToolTip(rowBorder, statusLabel);
        AutomationProperties.SetName(rowBorder, statusLabel);

        return rowBorder;
    }

    private MenuFlyout BuildParticipantContextFlyout(string channelId, ParticipantState participant, bool canMove)
    {
        var flyout = new MenuFlyout();
        AttachFlyoutLifecycle(flyout);

        var viewProfileItem = new MenuFlyoutItem
        {
            Text = "View Profile",
            Icon = new FontIcon { Glyph = "\uE77B" },
        };
        AutomationProperties.SetName(viewProfileItem, $"View profile for {participant.DisplayName}");
        viewProfileItem.Click += (_, _) =>
        {
            if (FindParticipantAnchor(channelId, participant.Identity) is FrameworkElement anchor)
            {
                ParticipantProfileRequested?.Invoke(
                    this,
                    new ParticipantProfileRequestedEventArgs(participant, anchor));
            }
        };
        flyout.Items.Add(viewProfileItem);
        flyout.Items.Add(new MenuFlyoutSeparator());

        if (canMove)
        {
            var moveItem = new MenuFlyoutItem
            {
                Text = "Move to Channel…",
                Icon = new FontIcon { Glyph = "\uE8AB" },
            };
            AutomationProperties.SetName(moveItem, $"Move {participant.DisplayName} to channel");
            moveItem.Click += (_, _) =>
                ParticipantMovePickerRequested?.Invoke(this, new ParticipantMovePickerRequestEventArgs(channelId, participant));
            flyout.Items.Add(moveItem);
            flyout.Items.Add(new MenuFlyoutSeparator());
        }

        var dmItem = new MenuFlyoutItem
        {
            Text = "Direct Message",
            Icon = new FontIcon { Glyph = "\uE8BD" },
            IsEnabled = !participant.IsLocal,
        };
        dmItem.Click += (_, _) =>
        {
            if (!participant.IsLocal)
            {
                DirectMessageRequested?.Invoke(this, participant.Identity);
            }
        };
        flyout.Items.Add(dmItem);

        var audioSettingsItem = new MenuFlyoutItem
        {
            Text = "Audio Settings",
            Icon = new FontIcon { Glyph = "\uE9D9" },
            IsEnabled = !participant.IsLocal,
        };
        audioSettingsItem.Click += (_, _) => ParticipantAudioSettingsRequested?.Invoke(this, participant);
        flyout.Items.Add(audioSettingsItem);

        var localMuteItem = new MenuFlyoutItem
        {
            Text = participant.IsLocalMuted ? "Unmute Locally" : "Local Mute",
            Icon = new FontIcon { Glyph = "\uE74F" },
            IsEnabled = !participant.IsLocal,
        };
        localMuteItem.Click += (_, _) => ParticipantMuteToggleRequested?.Invoke(this, participant);
        flyout.Items.Add(localMuteItem);

        if (!participant.IsLocal)
        {
            SocialEntry? social = _socialLists?.GetEntry(participant.Identity);
            bool isFriend = social is not null && social.IsFriend && !social.IsIgnored;
            bool isIgnored = social?.IsIgnored == true;

            flyout.Items.Add(new MenuFlyoutSeparator());

            var friendItem = new MenuFlyoutItem
            {
                Text = isFriend ? "Remove Friend" : "Add Friend",
                Icon = new FontIcon
                {
                    Glyph = isFriend ? "\uEA92" : "\uEB51",
                    Foreground = isFriend ? BrushMuted : BrushFromArgb(0xFF, 0xFF, 0x37, 0x5F),
                },
            };
            friendItem.Click += (_, _) => ParticipantFriendToggleRequested?.Invoke(this, participant);
            flyout.Items.Add(friendItem);

            var aliasNoteItem = new MenuFlyoutItem
            {
                Text = "Edit Alias & Note…",
                Icon = new FontIcon { Glyph = "\uE70B" },
            };
            aliasNoteItem.Click += (_, _) => ParticipantEditAliasNoteRequested?.Invoke(this, participant);
            flyout.Items.Add(aliasNoteItem);

            var ignoreItem = new MenuFlyoutItem
            {
                Text = isIgnored ? "Unignore" : "Ignore",
                Icon = new FontIcon
                {
                    Glyph = isIgnored ? "\uE7B3" : "\uED1A",
                    Foreground = isIgnored ? BrushPrimaryText : BrushRed,
                },
                Foreground = isIgnored ? BrushPrimaryText : BrushRed,
            };
            ignoreItem.Click += (_, _) => ParticipantIgnoreToggleRequested?.Invoke(this, participant);
            flyout.Items.Add(ignoreItem);
        }

        return flyout;
    }

    private FrameworkElement? FindParticipantAnchor(string channelId, string identity) =>
        _participantVisuals.TryGetValue((channelId, identity), out ParticipantRowVisual? visual)
            ? visual.RowBorder
            : this;

    private void AttachFlyoutLifecycle(MenuFlyout flyout)
    {
        flyout.Opened += (_, _) => _openFlyoutCount++;
        flyout.Closed += (_, _) =>
        {
            _openFlyoutCount = Math.Max(0, _openFlyoutCount - 1);
            if (_openFlyoutCount == 0 && _pendingRebuild)
            {
                _pendingRebuild = false;
                RebuildOrUpdateInPlace(forceRebuild: false);
            }
        };
    }

    private IReadOnlyList<ParticipantState> GetParticipants(string channelId) =>
        _participantsByChannel.TryGetValue(channelId, out IReadOnlyList<ParticipantState>? list) && list is not null
            ? list
            : EmptyParticipants;

    private static bool IsEffectivelySpeaking(ParticipantState participant) =>
        participant.IsSpeaking
        && !participant.IsMuted
        && !participant.IsDeafened
        && !participant.IsServerMuted
        && !participant.IsServerDeafened;

    private static List<Channel> FlattenChannels(IReadOnlyList<ChannelNode> nodes)
    {
        var list = new List<Channel>();
        static void Walk(IReadOnlyList<ChannelNode> items, List<Channel> acc)
        {
            foreach (ChannelNode item in items)
            {
                acc.Add(item.Channel);
                if (item.Children.Count > 0)
                {
                    Walk(item.Children, acc);
                }
            }
        }

        Walk(nodes, list);
        return list;
    }

    private ParticipantMoveActionKind ResolveDropAction(DraggedParticipantPayload payload, string targetChannelId)
    {
        Channel? source = _flatChannels.FirstOrDefault(c => string.Equals(c.Id, payload.SourceChannelId, StringComparison.Ordinal));
        Channel? target = _flatChannels.FirstOrDefault(c => string.Equals(c.Id, targetChannelId, StringComparison.Ordinal));
        return ParticipantMoveResolver.ResolveDrop(
            sourceChannelId: payload.SourceChannelId,
            targetChannelId: targetChannelId,
            identity: payload.Identity,
            isLocal: payload.IsLocal,
            sourceAllowsMove: source?.MyPermissions?.Move == true,
            targetAllowsMove: target?.MyPermissions?.Move == true,
            hasActiveJoinToken: _hasActiveJoinToken,
            canModerateParticipants: _canModerateParticipants);
    }

    private static bool IsExecutableMoveAction(ParticipantMoveActionKind action) =>
        action is ParticipantMoveActionKind.JoinSelf
            or ParticipantMoveActionKind.AclMovePeer
            or ParticipantMoveActionKind.AdminMovePeer;

    private static async Task LoadParticipantAvatarBytesAsync(
        ParticipantRowVisual visual,
        ImageBrush brush,
        byte[] bytes,
        int expectedGeneration)
    {
        int decodePx = DecodedImageBudget.DefaultChannelAvatarDecodePixelWidth;
        string cacheKey = DecodedImageBudget.BuildContentKey("chav", bytes, decodePx, decodePx);
        if (DecodedImageCache.Avatars.TryGet(cacheKey, out BitmapImage? cached))
        {
            if (visual.AvatarLoadGeneration == expectedGeneration)
            {
                brush.ImageSource = cached;
            }

            return;
        }

        long cacheGen = DecodedImageCache.Avatars.CurrentGeneration;
        var cts = new CancellationTokenSource();
        visual.AttachAvatarCts(cts);
        try
        {
            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(
                bytes,
                decodePixelWidth: decodePx,
                decodePixelHeight: decodePx,
                cancellationToken: cts.Token);
            if (!cts.IsCancellationRequested)
            {
                int width = bitmap.PixelWidth > 0 ? bitmap.PixelWidth : decodePx;
                int height = bitmap.PixelHeight > 0 ? bitmap.PixelHeight : decodePx;
                DecodedImageCache.Avatars.Set(
                    cacheKey,
                    bitmap,
                    DecodedImageBudget.EstimateDecodedBytes(width, height),
                    cacheGen);
                if (visual.AvatarLoadGeneration == expectedGeneration)
                {
                    brush.ImageSource = bitmap;
                }
            }
        }
        catch (OperationCanceledException)
        {
        }
        catch
        {
            // Ignore malformed avatar payloads gracefully.
        }
        finally
        {
            visual.ClearAvatarCtsIfMatch(cts);
            cts.Dispose();
        }
    }

    private void ApplyParticipantSpeakingStyle(
        ParticipantRowVisual visual,
        ParticipantState participant,
        bool speaking)
    {
        visual.RowBorder.Background = BrushTransparent;
        visual.RowBorder.BorderBrush = BrushTransparent;

        if (_animationsEnabled)
        {
            var anim = new DoubleAnimation
            {
                To = speaking ? 1.0 : 0.0,
                Duration = new Duration(TimeSpan.FromMilliseconds(100)),
            };
            Storyboard.SetTarget(anim, visual.GlowHalo);
            Storyboard.SetTargetProperty(anim, "Opacity");
            var sb = new Storyboard();
            sb.Children.Add(anim);
            sb.Begin();
        }
        else
        {
            visual.GlowHalo.Opacity = speaking ? 1.0 : 0.0;
        }

        if (visual.HasAvatarImage && visual.AvatarCircle is not null)
        {
            visual.AvatarCircle.Stroke = speaking ? BrushGreen : BrushTransparent;
            visual.AvatarCircle.StrokeThickness = speaking ? 1.75 : 0;
        }
        else if (visual.BareSilhouette is not null)
        {
            visual.BareSilhouette.Foreground = speaking ? BrushGreen : BrushMuted;
        }

        visual.NameText.FontWeight = participant.IsLocal || speaking
            ? FontWeights.SemiBold
            : FontWeights.Medium;
        visual.NameText.Foreground = speaking
            ? BrushGreen
            : (participant.IsLocal ? GetSelfAccentBrush(ActualTheme == ElementTheme.Light) : BrushPrimaryText);
    }

    private static void CopyTextToClipboard(string text)
    {
        try
        {
            var package = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
            package.SetText(text);
            global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
        }
        catch
        {
            // Clipboard access can fail in restricted/headless sessions; ignore gracefully.
        }
    }

    private static Style MacStyle(string key) => (Style)Application.Current.Resources[key];

    private static string MacIconData(string key) => (string)Application.Current.Resources[key];

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));

    private sealed class ParticipantRowVisual(
        Border rowBorder,
        Ellipse glowHalo,
        Ellipse? avatarCircle,
        MacIcon? bareSilhouette,
        TextBlock nameText,
        bool hasAvatarImage)
    {
        private CancellationTokenSource? _avatarCts;

        public Border RowBorder { get; } = rowBorder;
        public Ellipse GlowHalo { get; } = glowHalo;
        public Ellipse? AvatarCircle { get; } = avatarCircle;
        public MacIcon? BareSilhouette { get; } = bareSilhouette;
        public TextBlock NameText { get; } = nameText;
        public bool HasAvatarImage { get; } = hasAvatarImage;
        public bool LastSpeaking { get; set; }
        public int AvatarLoadGeneration { get; set; }

        public void AttachAvatarCts(CancellationTokenSource next)
        {
            CancellationTokenSource? previous = Interlocked.Exchange(ref _avatarCts, next);
            if (previous is not null)
            {
                try
                {
                    previous.Cancel();
                }
                catch (ObjectDisposedException)
                {
                }
            }
        }

        public void ClearAvatarCtsIfMatch(CancellationTokenSource cts) =>
            Interlocked.CompareExchange(ref _avatarCts, null, cts);

        public void CancelAvatarLoad()
        {
            AvatarLoadGeneration++;
            CancellationTokenSource? cts = Interlocked.Exchange(ref _avatarCts, null);
            if (cts is not null)
            {
                try
                {
                    cts.Cancel();
                }
                catch (ObjectDisposedException)
                {
                }
            }
        }
    }
}
