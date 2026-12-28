using Microsoft.UI;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Views;

/// <summary>3-state permission toggle matching NeoMumble's ChannelACL Allow / Deny / Unset model.</summary>
public enum ChannelPermissionState
{
    Unset = 0,
    Allow = 1,
    Deny = 2,
}

/// <summary>Immutable ACL entry snapshot for inherited (read-only) or local (editable) channel rules.</summary>
public sealed record ChannelAclEntry(
    string Id,
    string TargetName,
    bool IsInherited,
    ChannelPermissionState Join = ChannelPermissionState.Unset,
    ChannelPermissionState Speak = ChannelPermissionState.Unset,
    ChannelPermissionState Text = ChannelPermissionState.Unset,
    ChannelPermissionState Moderate = ChannelPermissionState.Unset,
    string? SourceChannelName = null);

/// <summary>Draft-cloned edit result emitted when the user accepts <see cref="ChannelEditDialog"/>.</summary>
public sealed record ChannelEditDraft(
    string ChannelId,
    string Name,
    string Description,
    int Position,
    int MaxUsers,
    string? Password,
    IReadOnlyList<ChannelAclEntry> LocalAclEntries,
    IReadOnlyList<ChannelAclEntry> InheritedAclEntries,
    string? VoiceNodeId = null,
    string? StreamNodeId = null,
    bool HasMediaNodeChanges = false)
{
    /// <summary>True when the user entered a new password rather than leaving the field blank.</summary>
    public bool HasPasswordChange => !string.IsNullOrEmpty(Password);
}

/// <summary>
/// NeoMumble-style Channel Edit dialog with dual Properties and ACL tabs, draft-cloned state,
/// inline delete confirmation, read-only inherited ACL cards, and 3-state local permission toggles.
/// </summary>
public sealed partial class ChannelEditDialog : ContentDialog
{
    private enum PermissionKind
    {
        Join,
        Speak,
        Text,
        Moderate,
    }

    private sealed class EditableAclRow
    {
        public EditableAclRow(ChannelAclEntry source)
        {
            Id = source.Id;
            TargetName = source.TargetName;
            Join = source.Join;
            Speak = source.Speak;
            Text = source.Text;
            Moderate = source.Moderate;
        }

        public string Id { get; }
        public string TargetName { get; }
        public ChannelPermissionState Join { get; set; }
        public ChannelPermissionState Speak { get; set; }
        public ChannelPermissionState Text { get; set; }
        public ChannelPermissionState Moderate { get; set; }

        public ChannelPermissionState GetState(PermissionKind kind) => kind switch
        {
            PermissionKind.Join => Join,
            PermissionKind.Speak => Speak,
            PermissionKind.Text => Text,
            PermissionKind.Moderate => Moderate,
            _ => ChannelPermissionState.Unset,
        };

        public void SetState(PermissionKind kind, ChannelPermissionState state)
        {
            switch (kind)
            {
                case PermissionKind.Join:
                    Join = state;
                    break;
                case PermissionKind.Speak:
                    Speak = state;
                    break;
                case PermissionKind.Text:
                    Text = state;
                    break;
                case PermissionKind.Moderate:
                    Moderate = state;
                    break;
            }
        }

        public ChannelAclEntry ToImmutable() =>
            new(
                Id: Id,
                TargetName: TargetName,
                IsInherited: false,
                Join: Join,
                Speak: Speak,
                Text: Text,
                Moderate: Moderate);
    }

    // Apple HIG semantic colors (standalone explicit ARGB fallbacks so dialog compiles independently).
    // Stored as value-type Colors and materialized into UI-thread SolidColorBrush instances in the constructor.
    private static readonly global::Windows.UI.Color AllowFillColor = ColorHelper.FromArgb(0x29, 0x34, 0xC7, 0x59);
    private static readonly global::Windows.UI.Color AllowBorderColor = ColorHelper.FromArgb(0x99, 0x34, 0xC7, 0x59);
    private static readonly global::Windows.UI.Color AllowForegroundColor = ColorHelper.FromArgb(0xFF, 0x34, 0xC7, 0x59);

    private static readonly global::Windows.UI.Color DenyFillColor = ColorHelper.FromArgb(0x29, 0xFF, 0x3B, 0x30);
    private static readonly global::Windows.UI.Color DenyBorderColor = ColorHelper.FromArgb(0x99, 0xFF, 0x3B, 0x30);
    private static readonly global::Windows.UI.Color DenyForegroundColor = ColorHelper.FromArgb(0xFF, 0xFF, 0x3B, 0x30);

    private static readonly global::Windows.UI.Color UnsetFillColor = ColorHelper.FromArgb(0x1A, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color UnsetBorderColor = ColorHelper.FromArgb(0x40, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color UnsetForegroundColor = ColorHelper.FromArgb(0xFF, 0x8E, 0x8E, 0x93);

    private static readonly global::Windows.UI.Color InheritedCardFillColor = ColorHelper.FromArgb(0x14, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color InheritedCardBorderColor = ColorHelper.FromArgb(0x2E, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color BadgeFillColor = ColorHelper.FromArgb(0x1F, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color DegradedOrangeColor = ColorHelper.FromArgb(0xFF, 0xFF, 0x95, 0x00);

    private readonly SolidColorBrush _allowFillBrush;
    private readonly SolidColorBrush _allowBorderBrush;
    private readonly SolidColorBrush _allowForegroundBrush;
    private readonly SolidColorBrush _denyFillBrush;
    private readonly SolidColorBrush _denyBorderBrush;
    private readonly SolidColorBrush _denyForegroundBrush;
    private readonly SolidColorBrush _unsetFillBrush;
    private readonly SolidColorBrush _unsetBorderBrush;
    private readonly SolidColorBrush _unsetForegroundBrush;
    private readonly SolidColorBrush _inheritedCardFillBrush;
    private readonly SolidColorBrush _inheritedCardBorderBrush;
    private readonly SolidColorBrush _badgeFillBrush;
    private readonly SolidColorBrush _degradedOrangeBrush;
    private readonly SolidColorBrush _transparentBrush;

    private string _channelId = string.Empty;
    private string _originalChannelName = string.Empty;
    private string _originalVoiceNodeId = string.Empty;
    private string _originalStreamNodeId = string.Empty;
    private bool _canEditMediaNodes;
    private bool _isUpdatingMediaNodePickers;
    private IReadOnlyList<MediaNode> _mediaNodes = [];
    private bool _isAclTabActive;
    private bool _isDeleteConfirmVisible;
    private readonly List<ChannelAclEntry> _inheritedAcl = [];
    private readonly List<EditableAclRow> _localAcl = [];

    /// <summary>Draft result populated only when the user clicks Save and validation passes; null on Cancel.</summary>
    public ChannelEditDraft? Result { get; private set; }

    /// <summary>True when the user confirmed channel deletion via the inline confirmation toggle.</summary>
    public bool IsDeleteRequested { get; private set; }

    /// <summary>Whether the channel being edited is eligible for deletion.</summary>
    public bool CanDelete { get; private set; }

    /// <summary>Raised when the user saves a valid draft.</summary>
    public event EventHandler<ChannelEditDraft>? DraftSaved;

    /// <summary>Raised with the channel ID when the user confirms inline deletion.</summary>
    public event EventHandler<string>? DeleteConfirmed;

    public ChannelEditDialog()
    {
        InitializeComponent();

        _allowFillBrush = new SolidColorBrush(AllowFillColor);
        _allowBorderBrush = new SolidColorBrush(AllowBorderColor);
        _allowForegroundBrush = new SolidColorBrush(AllowForegroundColor);
        _denyFillBrush = new SolidColorBrush(DenyFillColor);
        _denyBorderBrush = new SolidColorBrush(DenyBorderColor);
        _denyForegroundBrush = new SolidColorBrush(DenyForegroundColor);
        _unsetFillBrush = new SolidColorBrush(UnsetFillColor);
        _unsetBorderBrush = new SolidColorBrush(UnsetBorderColor);
        _unsetForegroundBrush = new SolidColorBrush(UnsetForegroundColor);
        _inheritedCardFillBrush = new SolidColorBrush(InheritedCardFillColor);
        _inheritedCardBorderBrush = new SolidColorBrush(InheritedCardBorderColor);
        _badgeFillBrush = new SolidColorBrush(BadgeFillColor);
        _degradedOrangeBrush = new SolidColorBrush(DegradedOrangeColor);
        _transparentBrush = new SolidColorBrush(Colors.Transparent);

        SelectTab(isAclTab: false);
        PopulateDefaultAclEntries();
        RebuildAclLists();
        UpdateDeleteSectionState();
    }

    public ChannelEditDialog(
        Channel channel,
        IReadOnlyList<ChannelAclEntry>? aclEntries = null,
        bool canDelete = false,
        IReadOnlyList<MediaNode>? mediaNodes = null,
        bool canEditMediaNodes = false)
        : this()
    {
        LoadChannel(channel, aclEntries, canDelete, mediaNodes, canEditMediaNodes);
    }

    /// <summary>
    /// Clones the caller's <paramref name="channel"/> and optional <paramref name="aclEntries"/> into
    /// an isolated working draft. The caller's models are never mutated.
    /// </summary>
    public void LoadChannel(
        Channel channel,
        IReadOnlyList<ChannelAclEntry>? aclEntries = null,
        bool canDelete = false,
        IReadOnlyList<MediaNode>? mediaNodes = null,
        bool canEditMediaNodes = false)
    {
        ArgumentNullException.ThrowIfNull(channel);

        _channelId = channel.Id;
        _originalChannelName = channel.Name;
        _originalVoiceNodeId = (channel.VoiceNodeId ?? string.Empty).Trim();
        _originalStreamNodeId = (channel.StreamNodeId ?? string.Empty).Trim();
        _canEditMediaNodes = canEditMediaNodes;
        _mediaNodes = mediaNodes ?? [];
        CanDelete = canDelete;
        Result = null;
        IsDeleteRequested = false;
        _isDeleteConfirmVisible = false;

        NameTextBox.Text = channel.Name;
        DescriptionTextBox.Text = channel.Description;
        PositionNumberBox.Value = channel.Position;
        MaxUsersNumberBox.Value = Math.Max(0, channel.MaxUsers);
        PasswordInputBox.Password = string.Empty;

        UpdateHeaderTitle(channel.Name);
        HideValidationError();
        UpdateDeleteSectionState();
        ConfigureMediaNodeSelectors();

        _inheritedAcl.Clear();
        _localAcl.Clear();

        if (aclEntries is { Count: > 0 })
        {
            foreach (ChannelAclEntry entry in aclEntries)
            {
                if (entry.IsInherited)
                {
                    _inheritedAcl.Add(entry with { });
                }
                else
                {
                    _localAcl.Add(new EditableAclRow(entry));
                }
            }
        }
        else
        {
            PopulateDefaultAclEntries();
        }

        AddRolePanel.Visibility = Visibility.Collapsed;
        NewRoleNameTextBox.Text = string.Empty;
        RebuildAclLists();
        SelectTab(isAclTab: false);
    }

    /// <summary>Creates an immutable <see cref="ChannelEditDraft"/> snapshot of the current form state.</summary>
    public ChannelEditDraft BuildDraft()
    {
        int position = double.IsFinite(PositionNumberBox.Value)
            ? (int)Math.Round(PositionNumberBox.Value)
            : 0;
        int maxUsers = double.IsFinite(MaxUsersNumberBox.Value)
            ? Math.Max(0, (int)Math.Round(MaxUsersNumberBox.Value))
            : 0;

        string? password = string.IsNullOrEmpty(PasswordInputBox.Password)
            ? null
            : PasswordInputBox.Password;

        var localSnapshot = new List<ChannelAclEntry>(_localAcl.Count);
        foreach (EditableAclRow row in _localAcl)
        {
            localSnapshot.Add(row.ToImmutable());
        }

        var inheritedSnapshot = new List<ChannelAclEntry>(_inheritedAcl.Count);
        foreach (ChannelAclEntry entry in _inheritedAcl)
        {
            inheritedSnapshot.Add(entry with { });
        }

        string selectedVoiceNodeId = GetSelectedNodeId(VoiceNodeComboBox);
        string selectedStreamNodeId = GetSelectedNodeId(StreamNodeComboBox);
        bool hasMediaNodeChanges = _canEditMediaNodes
            && (!string.Equals(selectedVoiceNodeId, _originalVoiceNodeId, StringComparison.Ordinal)
                || !string.Equals(selectedStreamNodeId, _originalStreamNodeId, StringComparison.Ordinal));

        return new ChannelEditDraft(
            ChannelId: _channelId,
            Name: NameTextBox.Text.Trim(),
            Description: DescriptionTextBox.Text,
            Position: position,
            MaxUsers: maxUsers,
            Password: password,
            LocalAclEntries: localSnapshot,
            InheritedAclEntries: inheritedSnapshot,
            VoiceNodeId: _canEditMediaNodes ? selectedVoiceNodeId : null,
            StreamNodeId: _canEditMediaNodes ? selectedStreamNodeId : null,
            HasMediaNodeChanges: hasMediaNodeChanges);
    }

    private void ConfigureMediaNodeSelectors()
    {
        MediaNodesCardBorder.Visibility = _canEditMediaNodes ? Visibility.Visible : Visibility.Collapsed;
        if (!_canEditMediaNodes)
        {
            return;
        }

        _isUpdatingMediaNodePickers = true;
        try
        {
            PopulateNodeComboBox(VoiceNodeComboBox, isStreamPicker: false, _originalVoiceNodeId);
            PopulateNodeComboBox(StreamNodeComboBox, isStreamPicker: true, _originalStreamNodeId);
        }
        finally
        {
            _isUpdatingMediaNodePickers = false;
        }

        UpdateSplitRoutingIndicator();
    }

    private void PopulateNodeComboBox(ComboBox comboBox, bool isStreamPicker, string selectedNodeId)
    {
        comboBox.Items.Clear();
        var defaultItem = new ComboBoxItem
        {
            Tag = string.Empty,
            Content = BuildNodeOptionContent("Default Node", MediaNodeHealthStatus.Unknown, showDot: false),
        };
        comboBox.Items.Add(defaultItem);

        int selectedIndex = 0;
        bool matchedSelected = string.IsNullOrEmpty(selectedNodeId);

        foreach (MediaNode node in _mediaNodes)
        {
            bool capabilityMatches = isStreamPicker ? node.SupportsStream : node.SupportsVoice;
            bool isCurrentlyBound = string.Equals(node.Id, selectedNodeId, StringComparison.Ordinal);
            if (!isCurrentlyBound && (!node.Enabled || !capabilityMatches))
            {
                continue;
            }

            string optionLabel = node.Enabled ? node.DisplayLabel : $"{node.DisplayLabel} (disabled)";
            var item = new ComboBoxItem
            {
                Tag = node.Id,
                Content = BuildNodeOptionContent(optionLabel, node.HealthStatusKind, showDot: true),
            };
            comboBox.Items.Add(item);
            if (isCurrentlyBound)
            {
                selectedIndex = comboBox.Items.Count - 1;
                matchedSelected = true;
            }
        }

        if (!matchedSelected && !string.IsNullOrEmpty(selectedNodeId))
        {
            var fallbackItem = new ComboBoxItem
            {
                Tag = selectedNodeId,
                Content = BuildNodeOptionContent($"{selectedNodeId} (unavailable)", MediaNodeHealthStatus.Unknown, showDot: true),
            };
            comboBox.Items.Add(fallbackItem);
            selectedIndex = comboBox.Items.Count - 1;
        }

        comboBox.SelectedIndex = selectedIndex;
    }

    private StackPanel BuildNodeOptionContent(string label, MediaNodeHealthStatus health, bool showDot)
    {
        var panel = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 7,
            VerticalAlignment = VerticalAlignment.Center,
        };
        if (showDot)
        {
            SolidColorBrush dotBrush = health switch
            {
                MediaNodeHealthStatus.Healthy => _allowForegroundBrush,
                MediaNodeHealthStatus.Degraded => _degradedOrangeBrush,
                MediaNodeHealthStatus.Unhealthy => _denyForegroundBrush,
                _ => _unsetForegroundBrush,
            };
            panel.Children.Add(new global::Microsoft.UI.Xaml.Shapes.Ellipse
            {
                Width = 7,
                Height = 7,
                Fill = dotBrush,
                VerticalAlignment = VerticalAlignment.Center,
            });
        }

        panel.Children.Add(new TextBlock
        {
            Text = label,
            FontSize = 12,
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        });
        return panel;
    }

    private static string GetSelectedNodeId(ComboBox comboBox) =>
        comboBox.SelectedItem is ComboBoxItem { Tag: string tag }
            ? tag.Trim()
            : string.Empty;

    private void UpdateSplitRoutingIndicator()
    {
        if (!_canEditMediaNodes)
        {
            SplitLiveIndicatorPill.Visibility = Visibility.Collapsed;
            SplitRoutingCallout.Visibility = Visibility.Collapsed;
            return;
        }

        string voiceId = GetSelectedNodeId(VoiceNodeComboBox);
        string streamId = GetSelectedNodeId(StreamNodeComboBox);
        bool isSplit = !string.IsNullOrEmpty(streamId)
            && !string.Equals(streamId, voiceId, StringComparison.Ordinal);

        SplitLiveIndicatorPill.Visibility = isSplit ? Visibility.Visible : Visibility.Collapsed;
        SplitRoutingCallout.Visibility = isSplit ? Visibility.Visible : Visibility.Collapsed;

        if (isSplit)
        {
            MediaNode? streamNode = _mediaNodes.FirstOrDefault(n => string.Equals(n.Id, streamId, StringComparison.Ordinal));
            string? badge = StreamRoomStatusSnapshot.FormatSplitBadgeLabel(
                streamSplit: true,
                streamNodeRegion: streamNode?.Region,
                streamNodeId: streamId);
            SplitLiveIndicatorText.Text = badge ?? "Split Live";
            SplitRoutingCalloutText.Text = streamNode is not null
                ? $"Live streams will run in an isolated room on {streamNode.DisplayLabel}."
                : $"Live streams will run in an isolated room on {streamId}.";
        }
    }

    private void OnMediaNodeSelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdatingMediaNodePickers)
        {
            return;
        }

        UpdateSplitRoutingIndicator();
    }

    private void PopulateDefaultAclEntries()
    {
        _inheritedAcl.Clear();
        _inheritedAcl.Add(new ChannelAclEntry(
            Id: "inherited-all",
            TargetName: "Everyone (@all)",
            IsInherited: true,
            Join: ChannelPermissionState.Allow,
            Speak: ChannelPermissionState.Allow,
            Text: ChannelPermissionState.Allow,
            Moderate: ChannelPermissionState.Deny,
            SourceChannelName: "Root"));
        _inheritedAcl.Add(new ChannelAclEntry(
            Id: "inherited-admins",
            TargetName: "Administrators (@admin)",
            IsInherited: true,
            Join: ChannelPermissionState.Allow,
            Speak: ChannelPermissionState.Allow,
            Text: ChannelPermissionState.Allow,
            Moderate: ChannelPermissionState.Allow,
            SourceChannelName: "Root"));

        _localAcl.Clear();
        _localAcl.Add(new EditableAclRow(new ChannelAclEntry(
            Id: "local-members",
            TargetName: "Members (@members)",
            IsInherited: false,
            Join: ChannelPermissionState.Allow,
            Speak: ChannelPermissionState.Allow,
            Text: ChannelPermissionState.Unset,
            Moderate: ChannelPermissionState.Unset)));
        _localAcl.Add(new EditableAclRow(new ChannelAclEntry(
            Id: "local-moderators",
            TargetName: "Moderators (@mod)",
            IsInherited: false,
            Join: ChannelPermissionState.Unset,
            Speak: ChannelPermissionState.Unset,
            Text: ChannelPermissionState.Allow,
            Moderate: ChannelPermissionState.Allow)));
    }

    private void SelectTab(bool isAclTab)
    {
        _isAclTabActive = isAclTab;
        PropertiesScrollViewer.Visibility = isAclTab ? Visibility.Collapsed : Visibility.Visible;
        AclScrollViewer.Visibility = isAclTab ? Visibility.Visible : Visibility.Collapsed;

        ApplySegmentButtonStyle(PropertiesTabButton, isActive: !isAclTab);
        ApplySegmentButtonStyle(AclTabButton, isActive: isAclTab);
    }

    private void ApplySegmentButtonStyle(Button button, bool isActive)
    {
        if (isActive)
        {
            button.Background = ResolveThemeBrush("CardBackgroundFillColorDefaultBrush", _unsetFillBrush);
            button.BorderBrush = ResolveThemeBrush("CardStrokeColorDefaultBrush", _unsetBorderBrush);
            button.Foreground = ResolveThemeBrush("TextFillColorPrimaryBrush", _unsetForegroundBrush);
        }
        else
        {
            button.Background = _transparentBrush;
            button.BorderBrush = _transparentBrush;
            button.Foreground = ResolveThemeBrush("TextFillColorSecondaryBrush", _unsetForegroundBrush);
        }
    }

    private void UpdateHeaderTitle(string? rawName)
    {
        string displayName = !string.IsNullOrWhiteSpace(rawName)
            ? rawName.Trim()
            : _originalChannelName;

        DialogTitleText.Text = string.IsNullOrWhiteSpace(displayName)
            ? "Edit Channel"
            : $"Edit Channel: {displayName}";

        DeleteConfirmText.Text = string.IsNullOrWhiteSpace(displayName)
            ? "Delete this channel permanently?"
            : $"Delete \"{displayName}\"? This cannot be undone.";
    }

    private void UpdateDeleteSectionState()
    {
        DeleteToggleButton.IsEnabled = CanDelete;
        DeleteToggleButton.Opacity = CanDelete ? 1.0 : 0.45;
        DeleteHintText.Text = CanDelete
            ? "Permanently remove this channel."
            : "Root channels or channels with sub-channels/active users cannot be deleted.";

        if (!CanDelete)
        {
            _isDeleteConfirmVisible = false;
        }

        DeleteConfirmPanel.Visibility = _isDeleteConfirmVisible
            ? Visibility.Visible
            : Visibility.Collapsed;
    }

    private void ShowValidationError(string message)
    {
        ValidationText.Text = message;
        ValidationBanner.Visibility = Visibility.Visible;
    }

    private void HideValidationError()
    {
        ValidationText.Text = string.Empty;
        ValidationBanner.Visibility = Visibility.Collapsed;
    }

    private void RebuildAclLists()
    {
        InheritedAclListPanel.Children.Clear();
        if (_inheritedAcl.Count == 0)
        {
            InheritedAclListPanel.Children.Add(new TextBlock
            {
                Text = "No inherited ACL rules from parent channels.",
                FontSize = 12,
                Foreground = ResolveThemeBrush("TextFillColorTertiaryBrush", _unsetForegroundBrush),
                Margin = new Thickness(4, 2, 0, 2),
            });
        }
        else
        {
            foreach (ChannelAclEntry entry in _inheritedAcl)
            {
                InheritedAclListPanel.Children.Add(BuildInheritedAclCard(entry));
            }
        }

        LocalAclListPanel.Children.Clear();
        if (_localAcl.Count == 0)
        {
            LocalAclListPanel.Children.Add(new TextBlock
            {
                Text = "No local role overrides. Click Add Role to create one.",
                FontSize = 12,
                Foreground = ResolveThemeBrush("TextFillColorTertiaryBrush", _unsetForegroundBrush),
                Margin = new Thickness(4, 2, 0, 2),
            });
        }
        else
        {
            foreach (EditableAclRow row in _localAcl)
            {
                LocalAclListPanel.Children.Add(BuildLocalAclCard(row));
            }
        }
    }

    private Border BuildInheritedAclCard(ChannelAclEntry entry)
    {
        var headerRow = new Grid { ColumnSpacing = 8 };
        headerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        headerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var nameText = new TextBlock
        {
            Text = entry.TargetName,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = ResolveThemeBrush("TextFillColorPrimaryBrush", _unsetForegroundBrush),
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(nameText, 0);
        headerRow.Children.Add(nameText);

        string sourceLabel = string.IsNullOrWhiteSpace(entry.SourceChannelName)
            ? "Inherited"
            : $"Inherited from #{entry.SourceChannelName}";
        var sourceBadge = new Border
        {
            CornerRadius = new CornerRadius(7),
            Padding = new Thickness(7, 2, 7, 2),
            Background = _badgeFillBrush,
            Child = new TextBlock
            {
                Text = sourceLabel,
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = _unsetForegroundBrush,
            },
        };
        Grid.SetColumn(sourceBadge, 1);
        headerRow.Children.Add(sourceBadge);

        var pillsGrid = BuildPermissionGrid();
        AddReadOnlyPermissionPill(pillsGrid, 0, "Join", entry.Join);
        AddReadOnlyPermissionPill(pillsGrid, 1, "Speak", entry.Speak);
        AddReadOnlyPermissionPill(pillsGrid, 2, "Text", entry.Text);
        AddReadOnlyPermissionPill(pillsGrid, 3, "Moderate", entry.Moderate);

        var content = new StackPanel { Spacing = 8 };
        content.Children.Add(headerRow);
        content.Children.Add(pillsGrid);

        return new Border
        {
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(12, 10, 12, 10),
            Background = _inheritedCardFillBrush,
            BorderBrush = _inheritedCardBorderBrush,
            BorderThickness = new Thickness(1),
            Opacity = 0.68,
            IsHitTestVisible = false,
            Child = content,
        };
    }

    private Border BuildLocalAclCard(EditableAclRow row)
    {
        var headerRow = new Grid { ColumnSpacing = 8 };
        headerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        headerRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var nameText = new TextBlock
        {
            Text = row.TargetName,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            Foreground = ResolveThemeBrush("TextFillColorPrimaryBrush", _unsetForegroundBrush),
            TextTrimming = TextTrimming.CharacterEllipsis,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(nameText, 0);
        headerRow.Children.Add(nameText);

        var removeButton = new Button
        {
            Content = "Remove",
            Padding = new Thickness(8, 2, 8, 2),
            CornerRadius = new CornerRadius(6),
            FontSize = 11,
            Background = _transparentBrush,
            BorderBrush = _transparentBrush,
            Foreground = _unsetForegroundBrush,
        };
        AutomationProperties.SetName(removeButton, $"Remove local ACL rule for {row.TargetName}");
        removeButton.Click += (_, _) =>
        {
            _localAcl.Remove(row);
            RebuildAclLists();
        };
        Grid.SetColumn(removeButton, 1);
        headerRow.Children.Add(removeButton);

        var pillsGrid = BuildPermissionGrid();
        AddEditablePermissionButton(pillsGrid, 0, row, PermissionKind.Join, "Join");
        AddEditablePermissionButton(pillsGrid, 1, row, PermissionKind.Speak, "Speak");
        AddEditablePermissionButton(pillsGrid, 2, row, PermissionKind.Text, "Text");
        AddEditablePermissionButton(pillsGrid, 3, row, PermissionKind.Moderate, "Moderate");

        var content = new StackPanel { Spacing = 8 };
        content.Children.Add(headerRow);
        content.Children.Add(pillsGrid);

        return new Border
        {
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(12, 10, 12, 10),
            Background = ResolveThemeBrush("CardBackgroundFillColorDefaultBrush", _inheritedCardFillBrush),
            BorderBrush = ResolveThemeBrush("CardStrokeColorDefaultBrush", _inheritedCardBorderBrush),
            BorderThickness = new Thickness(1),
            Child = content,
        };
    }

    private static Grid BuildPermissionGrid()
    {
        var grid = new Grid { ColumnSpacing = 6 };
        for (int i = 0; i < 4; i++)
        {
            grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        }

        return grid;
    }

    private void AddReadOnlyPermissionPill(
        Grid grid,
        int column,
        string label,
        ChannelPermissionState state)
    {
        var (fill, border, foreground, glyph) = GetPermissionVisuals(state);
        var pill = new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(8, 5, 8, 5),
            Background = fill,
            BorderBrush = border,
            BorderThickness = new Thickness(1),
            Child = new TextBlock
            {
                Text = $"{glyph} {label}",
                FontSize = 11,
                FontWeight = FontWeights.SemiBold,
                Foreground = foreground,
                HorizontalAlignment = HorizontalAlignment.Center,
                TextTrimming = TextTrimming.CharacterEllipsis,
            },
        };
        Grid.SetColumn(pill, column);
        grid.Children.Add(pill);
    }

    private void AddEditablePermissionButton(
        Grid grid,
        int column,
        EditableAclRow row,
        PermissionKind kind,
        string label)
    {
        var button = new Button
        {
            HorizontalAlignment = HorizontalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Center,
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(6, 5, 6, 5),
            BorderThickness = new Thickness(1),
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
        };

        ApplyPermissionButtonState(button, row.TargetName, label, row.GetState(kind));

        button.Click += (_, _) =>
        {
            ChannelPermissionState next = CycleState(row.GetState(kind));
            row.SetState(kind, next);
            ApplyPermissionButtonState(button, row.TargetName, label, next);
        };

        Grid.SetColumn(button, column);
        grid.Children.Add(button);
    }

    private void ApplyPermissionButtonState(
        Button button,
        string roleName,
        string label,
        ChannelPermissionState state)
    {
        var (fill, border, foreground, glyph) = GetPermissionVisuals(state);
        button.Background = fill;
        button.BorderBrush = border;
        button.Foreground = foreground;
        button.Content = $"{glyph} {label}";
        string stateText = state.ToString();
        ToolTipService.SetToolTip(button, $"{roleName} — {label}: {stateText} (click to cycle)");
        AutomationProperties.SetName(button, $"{roleName} {label} permission: {stateText}");
    }

    private static ChannelPermissionState CycleState(ChannelPermissionState current) => current switch
    {
        ChannelPermissionState.Unset => ChannelPermissionState.Allow,
        ChannelPermissionState.Allow => ChannelPermissionState.Deny,
        _ => ChannelPermissionState.Unset,
    };

    private (SolidColorBrush Fill, SolidColorBrush Border, SolidColorBrush Foreground, string Glyph)
        GetPermissionVisuals(ChannelPermissionState state) => state switch
    {
        ChannelPermissionState.Allow => (_allowFillBrush, _allowBorderBrush, _allowForegroundBrush, "✓"),
        ChannelPermissionState.Deny => (_denyFillBrush, _denyBorderBrush, _denyForegroundBrush, "✕"),
        _ => (_unsetFillBrush, _unsetBorderBrush, _unsetForegroundBrush, "—"),
    };

    private static Brush ResolveThemeBrush(string key, Brush fallback)
    {
        if (Application.Current?.Resources is ResourceDictionary resources
            && resources.TryGetValue(key, out object? value)
            && value is Brush brush)
        {
            return brush;
        }

        return fallback;
    }

    private void OnPropertiesTabClicked(object sender, RoutedEventArgs e)
    {
        if (_isAclTabActive)
        {
            SelectTab(isAclTab: false);
        }
    }

    private void OnAclTabClicked(object sender, RoutedEventArgs e)
    {
        if (!_isAclTabActive)
        {
            SelectTab(isAclTab: true);
        }
    }

    private void OnNameTextChanged(object sender, TextChangedEventArgs e)
    {
        UpdateHeaderTitle(NameTextBox.Text);
        if (!string.IsNullOrWhiteSpace(NameTextBox.Text))
        {
            HideValidationError();
        }
    }

    private void OnDeleteToggleClicked(object sender, RoutedEventArgs e)
    {
        if (!CanDelete)
        {
            return;
        }

        _isDeleteConfirmVisible = !_isDeleteConfirmVisible;
        DeleteConfirmPanel.Visibility = _isDeleteConfirmVisible
            ? Visibility.Visible
            : Visibility.Collapsed;
    }

    private void OnDeleteCancelClicked(object sender, RoutedEventArgs e)
    {
        _isDeleteConfirmVisible = false;
        DeleteConfirmPanel.Visibility = Visibility.Collapsed;
    }

    private void OnDeleteConfirmClicked(object sender, RoutedEventArgs e)
    {
        if (!CanDelete)
        {
            return;
        }

        Result = null;
        IsDeleteRequested = true;
        DeleteConfirmed?.Invoke(this, _channelId);
        Hide();
    }

    private void OnAddRoleToggleClicked(object sender, RoutedEventArgs e)
    {
        bool show = AddRolePanel.Visibility != Visibility.Visible;
        AddRolePanel.Visibility = show ? Visibility.Visible : Visibility.Collapsed;
        if (show)
        {
            NewRoleNameTextBox.Text = string.Empty;
            NewRoleNameTextBox.Focus(FocusState.Programmatic);
        }
    }

    private void OnAddRoleCancelClicked(object sender, RoutedEventArgs e)
    {
        AddRolePanel.Visibility = Visibility.Collapsed;
        NewRoleNameTextBox.Text = string.Empty;
    }

    private void OnAddRoleConfirmClicked(object sender, RoutedEventArgs e)
    {
        string roleName = NewRoleNameTextBox.Text.Trim();
        if (string.IsNullOrEmpty(roleName))
        {
            return;
        }

        string id = $"local-{Guid.NewGuid():N}";
        _localAcl.Add(new EditableAclRow(new ChannelAclEntry(
            Id: id,
            TargetName: roleName,
            IsInherited: false)));

        AddRolePanel.Visibility = Visibility.Collapsed;
        NewRoleNameTextBox.Text = string.Empty;
        RebuildAclLists();
    }

    private void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        string trimmedName = NameTextBox.Text.Trim();
        if (string.IsNullOrEmpty(trimmedName))
        {
            args.Cancel = true;
            SelectTab(isAclTab: false);
            ShowValidationError("Channel name cannot be empty.");
            NameTextBox.Focus(FocusState.Programmatic);
            return;
        }

        HideValidationError();
        IsDeleteRequested = false;
        ChannelEditDraft draft = BuildDraft();
        Result = draft;
        DraftSaved?.Invoke(this, draft);
    }

    private void OnCloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        // Cancel discards draft cleanly without mutating caller's model.
        Result = null;
        IsDeleteRequested = false;
        _isDeleteConfirmVisible = false;
    }
}
