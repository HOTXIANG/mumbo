using System.Globalization;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows.Views;

/// <summary>
/// WinUI 3 Moderation Console dialog porting the macOS Moderation Console for
/// Bans, Users (live participants &amp; registered accounts), and Hierarchical Roles &amp; Channel ACLs.
/// Operator credentials stay strictly in memory for the lifetime of this dialog and are cleared on close/cancel.
/// </summary>
public sealed partial class ModerationConsoleDialog : ContentDialog
{
    private enum ConsoleTab
    {
        Bans = 0,
        Users = 1,
        RolesAcl = 2,
    }

    private readonly MumboApiClient _apiClient;
    private readonly IReadOnlyList<Channel> _channels;
    private readonly string? _initialChannelId;
    private readonly ServerInfo? _serverInfo;

    // Transient in-memory operator session (NEVER persisted or logged).
    private string _activeAdminToken = string.Empty;
    private string? _csrfToken;
    private AdminSessionResponse? _adminSession;
    private AdminRole _role = AdminRole.Viewer;

    private ConsoleTab _activeTab = ConsoleTab.Bans;
    private bool _isUpdating = true;
    private bool _isBusy;
    private bool _isClosed;

    // Loaded state
    private List<AdminBan> _bans = [];
    private List<AdminParticipantSummary> _liveParticipants = [];
    private List<RegisteredUser> _registeredUsers = [];
    private int _registeredUsersTotal;
    private List<RbacRole> _roles = [];
    private ChannelRoleOverrideDraft? _aclDraft;

    // Inline editor state
    private AdminBan? _editingBan;
    private string? _pendingDeleteBanId;
    private string? _pendingKickIdentity;
    private RegisteredUser? _editingUser;
    private string? _pendingDeleteUserId;
    private readonly Dictionary<string, CheckBox> _userRoleCheckBoxes = new(StringComparer.OrdinalIgnoreCase);
    private RbacRole? _editingRole;
    private string? _pendingDeleteRoleId;
    private readonly Dictionary<string, AclPermissionTriState> _roleEditorPermissions = new(StringComparer.Ordinal);
    private readonly List<string> _roleChoicesFallback = ["owner", "admin", "moderator", "member", "guest"];

    // Track last conflict reload target
    private ConsoleTab _conflictReloadTab = ConsoleTab.Bans;

    public ModerationConsoleDialog(
        MumboApiClient apiClient,
        IReadOnlyList<Channel> channels,
        string? initialChannelId = null,
        ServerInfo? serverInfo = null)
    {
        _apiClient = apiClient ?? throw new ArgumentNullException(nameof(apiClient));
        _channels = channels ?? [];
        _initialChannelId = initialChannelId;
        _serverInfo = serverInfo;

        _isUpdating = true;
        InitializeComponent();
        ApplyOperatorLocalization();
        InitializeStaticDropdowns();
        UpdateTabSelectionVisuals();
        ApplyAuthStateUi();
        _isUpdating = false;
    }

    private bool IsAdminApiExplicitlyUnavailable => OperatorAuthPolicy.IsExplicitlyUnavailable(_serverInfo);

    private void ApplyOperatorLocalization()
    {
        OperatorAboutHeaderText.Text = AccountAuthLocalization.Get("OperatorAboutHeader");
        OperatorAboutBodyText.Text = AccountAuthLocalization.Get("OperatorAboutBody");
        OperatorUnavailableTitleText.Text = AccountAuthLocalization.Get("OperatorUnavailableTitle");
        OperatorUnavailableBodyText.Text = AccountAuthLocalization.Get("OperatorUnavailableBody");
        AdminTokenPasswordBox.PlaceholderText = AccountAuthLocalization.Get("OperatorTokenPlaceholder");
    }

    private bool IsAuthenticated => _adminSession is not null && _activeAdminToken.Length > 0;

    private void InitializeStaticDropdowns()
    {
        BanDurationComboBox.Items.Clear();
        foreach (BanDurationPreset preset in BanDurationPresetExtensions.All)
        {
            BanDurationComboBox.Items.Add(new ComboBoxItem
            {
                Content = preset.DisplayName(),
                Tag = preset,
            });
        }

        BanDurationComboBox.SelectedIndex = 1; // 1 hour default

        UserStatusFilterComboBox.Items.Clear();
        UserStatusFilterComboBox.Items.Add(new ComboBoxItem { Content = "All", Tag = string.Empty });
        UserStatusFilterComboBox.Items.Add(new ComboBoxItem { Content = "Active", Tag = RegisteredUserStatusValues.Active });
        UserStatusFilterComboBox.Items.Add(new ComboBoxItem { Content = "Deactivated", Tag = RegisteredUserStatusValues.Deactivated });
        UserStatusFilterComboBox.SelectedIndex = 0;

        UserEditStatusComboBox.Items.Clear();
        UserEditStatusComboBox.Items.Add(new ComboBoxItem { Content = "Active", Tag = RegisteredUserStatusValues.Active });
        UserEditStatusComboBox.Items.Add(new ComboBoxItem { Content = "Deactivated", Tag = RegisteredUserStatusValues.Deactivated });
        UserEditStatusComboBox.SelectedIndex = 0;

        LiveRoomComboBox.Items.Clear();
        AclChannelComboBox.Items.Clear();
        int initialIndex = -1;
        for (int i = 0; i < _channels.Count; i++)
        {
            Channel ch = _channels[i];
            LiveRoomComboBox.Items.Add(new ComboBoxItem { Content = $"{ch.Name} ({ch.RoomName})", Tag = ch.RoomName });
            AclChannelComboBox.Items.Add(new ComboBoxItem { Content = ch.Name, Tag = ch.Id });
            if (initialIndex < 0 && string.Equals(ch.Id, _initialChannelId, StringComparison.Ordinal))
            {
                initialIndex = i;
            }
        }

        if (_channels.Count > 0)
        {
            int selected = initialIndex >= 0 ? initialIndex : 0;
            LiveRoomComboBox.SelectedIndex = selected;
            AclChannelComboBox.SelectedIndex = selected;
        }
    }

    // -----------------------------------------------------------------------
    // Lifecycle & Transient Credential Clearing
    // -----------------------------------------------------------------------

    private void ContentDialog_CloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        _isClosed = true;
        ClearSensitiveState();
    }

    private void ContentDialog_Closing(ContentDialog sender, ContentDialogClosingEventArgs args)
    {
        _isClosed = true;
        ClearSensitiveState();
    }

    private void ClearSensitiveState()
    {
        _isUpdating = true;
        try
        {
            AdminTokenPasswordBox.Password = string.Empty;
        }
        finally
        {
            _isUpdating = false;
        }

        _activeAdminToken = string.Empty;
        _csrfToken = null;
        _adminSession = null;
        _role = AdminRole.Viewer;
    }

    private void AdminTokenPasswordBox_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (_isUpdating || _isBusy)
        {
            return;
        }

        SignInButton.IsEnabled = !string.IsNullOrWhiteSpace(AdminTokenPasswordBox.Password);
    }

    private async void SignInButton_Click(object sender, RoutedEventArgs e)
    {
        if (IsAdminApiExplicitlyUnavailable)
        {
            ClearSensitiveState();
            ShowError(AccountAuthLocalization.Get("OperatorUnavailableBody"));
            ApplyAuthStateUi();
            return;
        }

        string enteredToken = AdminTokenPasswordBox.Password.Trim();
        _isUpdating = true;
        try
        {
            AdminTokenPasswordBox.Password = string.Empty;
        }
        finally
        {
            _isUpdating = false;
        }

        if (enteredToken.Length == 0)
        {
            ShowError("Enter a valid operator bearer token.");
            return;
        }

        ClearBanners();
        SetBusy(true, "Authenticating operator session…");
        try
        {
            OperatorAuthResult result = await OperatorAuthPolicy.AuthenticateOperatorAsync(
                _apiClient,
                enteredToken,
                _serverInfo);
            if (_isClosed)
            {
                enteredToken = string.Empty;
                ClearSensitiveState();
                return;
            }

            if (result.Succeeded && result.Session is { } session)
            {
                _activeAdminToken = enteredToken;
                _csrfToken = session.CsrfToken;
                _adminSession = session;
                _role = session.ParsedRole;
                ApplyAuthStateUi();
                await LoadActiveTabDataAsync();
            }
            else
            {
                _activeAdminToken = string.Empty;
                _csrfToken = null;
                _adminSession = null;
                _role = AdminRole.Viewer;
                string message = result.ShortCircuitedUnavailable
                    ? AccountAuthLocalization.Get("OperatorUnavailableBody")
                    : (result.ShortCircuitedNotFound
                        ? AccountAuthLocalization.Get("OperatorNotFoundBody")
                        : (result.ErrorMessage ?? "Authentication failed."));
                ShowError(message);
                ApplyAuthStateUi();
            }
        }
        catch (Exception ex)
        {
            if (_isClosed)
            {
                ClearSensitiveState();
                return;
            }

            _activeAdminToken = string.Empty;
            _csrfToken = null;
            _adminSession = null;
            _role = AdminRole.Viewer;
            ShowError(ModerationErrorFormatter.FormatError(ex, enteredToken));
            ApplyAuthStateUi();
        }
        finally
        {
            enteredToken = string.Empty;
            SetBusy(false);
        }
    }

    private async void SignOutButton_Click(object sender, RoutedEventArgs e)
    {
        string tokenToLogout = _activeAdminToken;
        string? csrfToLogout = _csrfToken;
        ClearSensitiveState();
        _bans.Clear();
        _liveParticipants.Clear();
        _registeredUsers.Clear();
        _roles.Clear();
        _aclDraft = null;
        CloseAllEditors();
        ClearBanners();
        ApplyAuthStateUi();

        if (tokenToLogout.Length > 0)
        {
            try
            {
                await _apiClient.AdminLogoutAsync(tokenToLogout, csrfToLogout);
            }
            catch
            {
                // Best-effort server logout; local credentials are already wiped.
            }
            finally
            {
                tokenToLogout = string.Empty;
            }
        }
    }

    private void ApplyAuthStateUi()
    {
        bool unavailable = IsAdminApiExplicitlyUnavailable;
        bool authed = !unavailable && IsAuthenticated;
        OperatorUnavailableCard.Visibility = unavailable ? Visibility.Visible : Visibility.Collapsed;
        AuthSignedOutPanel.Visibility = !unavailable && !authed ? Visibility.Visible : Visibility.Collapsed;
        AuthSignedInPanel.Visibility = authed ? Visibility.Visible : Visibility.Collapsed;
        SignedOutPlaceholder.Visibility = authed ? Visibility.Collapsed : Visibility.Visible;
        SignedOutPlaceholderTitle.Text = unavailable
            ? AccountAuthLocalization.Get("OperatorUnavailableTitle")
            : "Operator Authentication Required";
        SignedOutPlaceholderBody.Text = unavailable
            ? AccountAuthLocalization.Get("OperatorUnavailableBody")
            : "Enter a valid operator bearer token above to view or manage bans, users, roles, and channel ACLs.";
        SignInButton.IsEnabled = !unavailable && !authed && !_isBusy && !string.IsNullOrWhiteSpace(AdminTokenPasswordBox.Password);

        if (authed && _adminSession is not null)
        {
            SessionSubjectText.Text = _adminSession.Subject;
            SessionMethodText.Text = string.IsNullOrWhiteSpace(_adminSession.ExpiresAt)
                ? $"Auth: {_adminSession.AuthMethod}"
                : $"Auth: {_adminSession.AuthMethod} · Expires {_adminSession.ExpiresAt}";

            RoleBadgeText.Text = _role.DisplayName();
            global::Windows.UI.Color tint = _role switch
            {
                AdminRole.Admin => global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30),
                AdminRole.Moderator => global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x95, 0x00),
                _ => global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF),
            };
            RoleBadgeBorder.Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x29, tint.R, tint.G, tint.B));
            RoleBadgeText.Foreground = new SolidColorBrush(tint);
        }

        BansTabPanel.Visibility = authed && _activeTab == ConsoleTab.Bans ? Visibility.Visible : Visibility.Collapsed;
        UsersTabPanel.Visibility = authed && _activeTab == ConsoleTab.Users ? Visibility.Visible : Visibility.Collapsed;
        RolesAclTabPanel.Visibility = authed && _activeTab == ConsoleTab.RolesAcl ? Visibility.Visible : Visibility.Collapsed;

        AddBanToggleButton.IsEnabled = authed && _role.CanModerate();
        BanCidrBox.IsEnabled = authed && _role.CanManageIpBans();
        AddUserToggleButton.IsEnabled = authed && _role.CanManageRegisteredUsers();
        AddRoleToggleButton.IsEnabled = authed && _role.CanManageRoles();
        AclInheritParentToggle.IsEnabled = authed && _role.CanManageChannelAcl() && _aclDraft is not null;
        AclAddRoleButton.IsEnabled = authed && _role.CanManageChannelAcl() && _aclDraft is not null;
        UpdateAclActionButtons();
    }

    // -----------------------------------------------------------------------
    // Tab Switching & Banners
    // -----------------------------------------------------------------------

    private async void BansTabButton_Click(object sender, RoutedEventArgs e)
    {
        _activeTab = ConsoleTab.Bans;
        UpdateTabSelectionVisuals();
        ApplyAuthStateUi();
        if (IsAuthenticated)
        {
            await LoadBansAsync();
        }
    }

    private async void UsersTabButton_Click(object sender, RoutedEventArgs e)
    {
        _activeTab = ConsoleTab.Users;
        UpdateTabSelectionVisuals();
        ApplyAuthStateUi();
        if (IsAuthenticated)
        {
            await LoadUsersTabAsync();
        }
    }

    private async void RolesAclTabButton_Click(object sender, RoutedEventArgs e)
    {
        _activeTab = ConsoleTab.RolesAcl;
        UpdateTabSelectionVisuals();
        ApplyAuthStateUi();
        if (IsAuthenticated)
        {
            await LoadRolesAndAclTabAsync();
        }
    }

    private void UpdateTabSelectionVisuals()
    {
        StyleTabButton(BansTabButton, _activeTab == ConsoleTab.Bans);
        StyleTabButton(UsersTabButton, _activeTab == ConsoleTab.Users);
        StyleTabButton(RolesAclTabButton, _activeTab == ConsoleTab.RolesAcl);
    }

    private static void StyleTabButton(Button button, bool selected)
    {
        if (selected)
        {
            button.Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF));
            button.BorderBrush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF));
            button.Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));
        }
        else
        {
            button.Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x00, 0x00, 0x00, 0x00));
            button.BorderBrush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x00, 0x00, 0x00, 0x00));
            button.Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xCC, 0x8E, 0x8E, 0x93));
        }
    }

    private async Task LoadActiveTabDataAsync()
    {
        switch (_activeTab)
        {
            case ConsoleTab.Bans:
                await LoadBansAsync();
                break;
            case ConsoleTab.Users:
                await LoadUsersTabAsync();
                break;
            case ConsoleTab.RolesAcl:
                await LoadRolesAndAclTabAsync();
                break;
        }
    }

    private void CloseAllEditors()
    {
        BanEditorPanel.Visibility = Visibility.Collapsed;
        UserEditorPanel.Visibility = Visibility.Collapsed;
        RoleEditorPanel.Visibility = Visibility.Collapsed;
        _editingBan = null;
        _editingUser = null;
        _editingRole = null;
        _pendingDeleteBanId = null;
        _pendingKickIdentity = null;
        _pendingDeleteUserId = null;
        _pendingDeleteRoleId = null;
    }

    private void ClearBanners()
    {
        ConflictBanner.Visibility = Visibility.Collapsed;
        ErrorBanner.Visibility = Visibility.Collapsed;
        SuccessBanner.Visibility = Visibility.Collapsed;
    }

    private void ShowError(string message)
    {
        ErrorBannerText.Text = ModerationErrorFormatter.RedactTokens(message, _activeAdminToken, _csrfToken);
        ErrorBanner.Visibility = Visibility.Visible;
        SuccessBanner.Visibility = Visibility.Collapsed;
    }

    private void ShowSuccess(string message)
    {
        SuccessBannerText.Text = message;
        SuccessBanner.Visibility = Visibility.Visible;
        ErrorBanner.Visibility = Visibility.Collapsed;
    }

    private void ShowConflict(string message, ConsoleTab reloadTab)
    {
        _conflictReloadTab = reloadTab;
        ConflictBannerText.Text = ModerationErrorFormatter.RedactTokens(message, _activeAdminToken, _csrfToken);
        ConflictBanner.Visibility = Visibility.Visible;
    }

    private void DismissErrorButton_Click(object sender, RoutedEventArgs e) => ErrorBanner.Visibility = Visibility.Collapsed;

    private void DismissSuccessButton_Click(object sender, RoutedEventArgs e) => SuccessBanner.Visibility = Visibility.Collapsed;

    private async void ReloadLatestButton_Click(object sender, RoutedEventArgs e)
    {
        ConflictBanner.Visibility = Visibility.Collapsed;
        if (!IsAuthenticated)
        {
            return;
        }

        switch (_conflictReloadTab)
        {
            case ConsoleTab.Bans:
                await LoadBansAsync();
                break;
            case ConsoleTab.Users:
                await LoadRegisteredUsersAsync();
                break;
            case ConsoleTab.RolesAcl:
                await LoadRolesAndAclTabAsync();
                break;
        }
    }

    private void SetBusy(bool busy, string? message = null)
    {
        _isBusy = busy;
        BusyPanel.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        BusyRing.IsActive = busy;
        if (!string.IsNullOrWhiteSpace(message))
        {
            BusyText.Text = message;
        }
    }

    private void HandleApiError(Exception ex, ConsoleTab tab)
    {
        string safe = ModerationErrorFormatter.FormatError(ex, _activeAdminToken, _csrfToken);
        if (ex is MumboApiException apiEx && apiEx.IsVersionConflict)
        {
            ShowConflict(safe, tab);
        }
        else
        {
            ShowError(safe);
        }
    }

    // -----------------------------------------------------------------------
    // TAB 1: Bans
    // -----------------------------------------------------------------------

    private async Task LoadBansAsync()
    {
        if (!IsAuthenticated)
        {
            return;
        }

        SetBusy(true, "Loading ban rules…");
        try
        {
            bool includeExpired = IncludeExpiredToggle.IsOn;
            IReadOnlyList<AdminBan> list = await _apiClient.AdminListBansAsync(_activeAdminToken, includeExpired);
            _bans = list.ToList();
            RenderBansList();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Bans);
        }
        finally
        {
            SetBusy(false);
        }
    }

    private void RenderBansList()
    {
        BansListPanel.Children.Clear();
        string query = BanSearchBox.Text.Trim().ToLowerInvariant();
        List<AdminBan> filtered = query.Length == 0
            ? _bans
            : _bans.Where(b =>
                (b.Identity?.ToLowerInvariant().Contains(query, StringComparison.Ordinal) ?? false)
                || (b.IpCidr?.ToLowerInvariant().Contains(query, StringComparison.Ordinal) ?? false)
                || b.Reason.ToLowerInvariant().Contains(query, StringComparison.Ordinal)
                || b.Id.ToLowerInvariant().Contains(query, StringComparison.Ordinal)).ToList();

        BansScrollOverlay.HasContent = filtered.Count > 0;
        if (filtered.Count == 0)
        {
            BansListPanel.Children.Add(BuildEmptyCard(query.Length == 0 ? "No ban rules configured." : "No bans matched your search."));
            BansScrollOverlay.Refresh();
            return;
        }

        foreach (AdminBan ban in filtered)
        {
            BansListPanel.Children.Add(BuildBanRow(ban));
        }

        BansScrollOverlay.Refresh();
    }

    private UIElement BuildBanRow(AdminBan ban)
    {
        var stack = new StackPanel { Spacing = 6 };
        var top = new Grid { ColumnSpacing = 8 };
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var info = new StackPanel { Spacing = 3 };
        var headerRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
        if (!string.IsNullOrWhiteSpace(ban.Identity))
        {
            headerRow.Children.Add(new TextBlock
            {
                Text = ban.Identity,
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            });
        }

        if (!string.IsNullOrWhiteSpace(ban.IpCidr))
        {
            global::Windows.UI.Color tint = ban.IsIpMasked
                ? global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93)
                : global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x95, 0x00);
            headerRow.Children.Add(BuildPill(ban.IpCidr, tint, monospace: true));
        }

        info.Children.Add(headerRow);

        if (!string.IsNullOrWhiteSpace(ban.Reason))
        {
            info.Children.Add(new TextBlock
            {
                Text = ban.Reason,
                FontSize = 11,
                Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xCC, 0xAE, 0xAE, 0xB2)),
                TextWrapping = TextWrapping.Wrap,
            });
        }

        var metaRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 8 };
        metaRow.Children.Add(new TextBlock
        {
            Text = ban.IsPermanent ? "Permanent" : $"Expires: {ban.ExpiresAt}",
            FontSize = 10,
            Foreground = ban.IsPermanent
                ? new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30))
                : new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xAA, 0xAE, 0xAE, 0xB2)),
        });
        metaRow.Children.Add(new TextBlock
        {
            Text = string.Create(CultureInfo.InvariantCulture, $"v{ban.Version}"),
            FontSize = 10,
            Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x88, 0x8E, 0x8E, 0x93)),
        });
        info.Children.Add(metaRow);

        Grid.SetColumn(info, 0);
        top.Children.Add(info);

        bool canEdit = _role.CanModerate() && (!ban.IsIpMasked || _role.CanManageIpBans());
        if (canEdit)
        {
            var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
            var editBtn = new Button { Content = "Edit", Padding = new Thickness(10, 3, 10, 3), CornerRadius = new CornerRadius(7), FontSize = 11 };
            editBtn.Click += (_, _) => OpenBanEditor(ban);
            var deleteBtn = new Button { Content = "Unban", Padding = new Thickness(10, 3, 10, 3), CornerRadius = new CornerRadius(7), FontSize = 11 };
            deleteBtn.Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30));
            deleteBtn.Click += (_, _) =>
            {
                _pendingDeleteBanId = ban.Id;
                RenderBansList();
            };
            actions.Children.Add(editBtn);
            actions.Children.Add(deleteBtn);
            Grid.SetColumn(actions, 1);
            top.Children.Add(actions);
        }

        stack.Children.Add(top);

        if (string.Equals(_pendingDeleteBanId, ban.Id, StringComparison.Ordinal))
        {
            stack.Children.Add(BuildInlineConfirmBar(
                $"Remove ban rule for \"{ban.Identity ?? ban.IpCidr ?? ban.Id}\"?",
                "Confirm Unban",
                onCancel: () =>
                {
                    _pendingDeleteBanId = null;
                    RenderBansList();
                },
                onConfirm: async () => await DeleteBanAsync(ban)));
        }

        return WrapRowCard(stack);
    }

    private void OpenBanEditor(AdminBan? existing, string? prefillIdentity = null)
    {
        _editingBan = existing;
        _isUpdating = true;
        try
        {
            BanEditorTitleText.Text = existing is null ? "Create Ban Rule" : "Edit Ban Rule";
            SaveBanButton.Content = existing is null ? "Create Ban" : "Save Changes";
            BanIdentityBox.Text = existing?.Identity ?? prefillIdentity ?? string.Empty;
            BanCidrBox.Text = existing is not null && existing.IsIpMasked ? string.Empty : (existing?.IpCidr ?? string.Empty);
            BanCidrBox.IsEnabled = _role.CanManageIpBans();
            BanReasonBox.Text = existing?.Reason ?? string.Empty;
            BanDisconnectActiveCheckBox.Visibility = existing is null ? Visibility.Visible : Visibility.Collapsed;
            BanUpdateExpiryToggle.Visibility = existing is not null ? Visibility.Visible : Visibility.Collapsed;
            BanUpdateExpiryToggle.IsOn = existing is null;
            BanDurationComboBox.IsEnabled = existing is null;
            BanDurationComboBox.SelectedIndex = existing?.IsPermanent == true ? 4 : 1;
            BanEditorPanel.Visibility = Visibility.Visible;
        }
        finally
        {
            _isUpdating = false;
        }

        UpdateBanEditorValidation();
    }

    private void UpdateBanEditorValidation()
    {
        string identity = BanIdentityBox.Text.Trim();
        string cidr = BanCidrBox.Text.Trim();
        bool hasIdentity = identity.Length > 0;
        bool hasCidr = cidr.Length > 0;
        bool cidrValid = true;

        if (!hasCidr)
        {
            if (!_role.CanManageIpBans())
            {
                BanCidrValidationText.Text = "Admin role is required to create or edit IP/CIDR bans.";
                BanCidrValidationText.Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xCC, 0xAE, 0xAE, 0xB2));
                BanCidrValidationText.Visibility = Visibility.Visible;
            }
            else
            {
                BanCidrValidationText.Visibility = Visibility.Collapsed;
            }
        }
        else
        {
            CidrValidationResult result = MumboCidrValidator.Validate(cidr);
            if (result.IsValid && result.Value is { } valid)
            {
                string family = valid.Family == CidrAddressFamily.IPv4 ? "IPv4" : "IPv6";
                BanCidrValidationText.Text = $"Valid {family} CIDR: {valid.CanonicalCidr}";
                BanCidrValidationText.Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x34, 0xC7, 0x59));
                BanCidrValidationText.Visibility = Visibility.Visible;
            }
            else
            {
                cidrValid = false;
                BanCidrValidationText.Text = result.Message ?? "Invalid IPv4 or IPv6 CIDR.";
                BanCidrValidationText.Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30));
                BanCidrValidationText.Visibility = Visibility.Visible;
            }
        }

        SaveBanButton.IsEnabled = !_isBusy && (hasIdentity || hasCidr) && cidrValid && (!hasCidr || _role.CanManageIpBans());
    }

    private async Task DeleteBanAsync(AdminBan ban)
    {
        _pendingDeleteBanId = null;
        ClearBanners();
        SetBusy(true, "Removing ban rule…");
        try
        {
            await _apiClient.AdminDeleteBanAsync(ban.Id, _activeAdminToken, ban.Version, _csrfToken);
            ShowSuccess("Ban rule removed.");
            await LoadBansAsync();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Bans);
        }
        finally
        {
            SetBusy(false);
        }
    }

    private void BanSearchBox_TextChanged(object sender, TextChangedEventArgs e) => RenderBansList();

    private async void IncludeExpiredToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (!_isUpdating && IsAuthenticated)
        {
            await LoadBansAsync();
        }
    }

    private async void RefreshBansButton_Click(object sender, RoutedEventArgs e) => await LoadBansAsync();

    private void AddBanToggleButton_Click(object sender, RoutedEventArgs e)
    {
        if (BanEditorPanel.Visibility == Visibility.Visible && _editingBan is null)
        {
            BanEditorPanel.Visibility = Visibility.Collapsed;
        }
        else
        {
            OpenBanEditor(null);
        }
    }

    private void CancelBanEditorButton_Click(object sender, RoutedEventArgs e)
    {
        BanEditorPanel.Visibility = Visibility.Collapsed;
        _editingBan = null;
    }

    private void BanEditorField_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (!_isUpdating)
        {
            UpdateBanEditorValidation();
        }
    }

    private void BanCidrBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (!_isUpdating)
        {
            UpdateBanEditorValidation();
        }
    }

    private void BanUpdateExpiryToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (!_isUpdating)
        {
            BanDurationComboBox.IsEnabled = _editingBan is null || BanUpdateExpiryToggle.IsOn;
        }
    }

    private async void SaveBanButton_Click(object sender, RoutedEventArgs e)
    {
        if (!IsAuthenticated)
        {
            return;
        }

        string? identity = string.IsNullOrWhiteSpace(BanIdentityBox.Text) ? null : BanIdentityBox.Text.Trim();
        string? rawCidr = _role.CanManageIpBans() && !string.IsNullOrWhiteSpace(BanCidrBox.Text)
            ? BanCidrBox.Text.Trim()
            : null;
        string? canonicalCidr = null;
        if (rawCidr is not null)
        {
            CidrValidationResult validation = MumboCidrValidator.Validate(rawCidr);
            if (!validation.IsValid || validation.Value is null)
            {
                ShowError(validation.Message ?? "Invalid IPv4 or IPv6 CIDR.");
                return;
            }

            canonicalCidr = validation.Value.CanonicalCidr;
        }

        string? reason = string.IsNullOrWhiteSpace(BanReasonBox.Text) ? null : BanReasonBox.Text.Trim();
        BanDurationPreset preset = (BanDurationComboBox.SelectedItem as ComboBoxItem)?.Tag is BanDurationPreset p
            ? p
            : BanDurationPreset.OneHour;

        ClearBanners();
        SetBusy(true, _editingBan is null ? "Creating ban rule…" : "Updating ban rule…");
        try
        {
            if (_editingBan is null)
            {
                var req = new AdminCreateBanRequest(
                    Identity: identity,
                    IpCidr: _role.CanManageIpBans() ? canonicalCidr : null,
                    Reason: reason,
                    ExpiresAt: preset.ComputeExpiresAtIso8601(),
                    DisconnectActive: BanDisconnectActiveCheckBox.IsChecked == true);
                await _apiClient.AdminCreateBanAsync(req, _activeAdminToken, _csrfToken);
                ShowSuccess("Ban rule created.");
            }
            else
            {
                AdminBanExpiryPatch expiry = !BanUpdateExpiryToggle.IsOn
                    ? AdminBanExpiryPatch.Unchanged
                    : preset.ComputeExpiresAtIso8601() is string iso
                        ? AdminBanExpiryPatch.Set(iso)
                        : AdminBanExpiryPatch.ClearPermanent;

                var req = new AdminUpdateBanRequest(
                    Identity: identity,
                    IpCidr: _role.CanManageIpBans() ? canonicalCidr : null,
                    Reason: reason,
                    Expiry: expiry,
                    Version: _editingBan.Version);
                await _apiClient.AdminUpdateBanAsync(_editingBan.Id, req, _activeAdminToken, _editingBan.Version, _csrfToken);
                ShowSuccess("Ban rule updated.");
            }

            BanEditorPanel.Visibility = Visibility.Collapsed;
            _editingBan = null;
            await LoadBansAsync();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Bans);
        }
        finally
        {
            SetBusy(false);
        }
    }

    // -----------------------------------------------------------------------
    // TAB 2: Users (Live Participants + Registered Users)
    // -----------------------------------------------------------------------

    private async Task LoadUsersTabAsync()
    {
        await LoadRolesSilentAsync();
        await LoadLiveParticipantsAsync();
        await LoadRegisteredUsersAsync();
    }

    private string? GetSelectedRoomName() =>
        (LiveRoomComboBox.SelectedItem as ComboBoxItem)?.Tag as string;

    private async Task LoadLiveParticipantsAsync()
    {
        if (!IsAuthenticated)
        {
            return;
        }

        string? roomName = GetSelectedRoomName();
        if (string.IsNullOrWhiteSpace(roomName))
        {
            _liveParticipants = [];
            RenderLiveParticipants();
            return;
        }

        try
        {
            AdminRoomParticipantsResponse response = await _apiClient.AdminListRoomParticipantsAsync(roomName, _activeAdminToken);
            _liveParticipants = (response.Participants ?? []).ToList();
            RenderLiveParticipants();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Users);
        }
    }

    private void RenderLiveParticipants()
    {
        LiveParticipantsPanel.Children.Clear();
        if (_liveParticipants.Count == 0)
        {
            LiveParticipantsPanel.Children.Add(BuildEmptyCard("No active participants in this room."));
            UsersScrollOverlay.Refresh();
            return;
        }

        string? roomName = GetSelectedRoomName();
        foreach (AdminParticipantSummary p in _liveParticipants)
        {
            var stack = new StackPanel { Spacing = 6 };
            var top = new Grid { ColumnSpacing = 8 };
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var info = new StackPanel { Spacing = 2 };
            var titleRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            titleRow.Children.Add(new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(p.DisplayName) ? p.Identity : p.DisplayName,
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            });
            titleRow.Children.Add(new TextBlock
            {
                Text = p.Identity,
                FontSize = 11,
                Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xAA, 0xAE, 0xAE, 0xB2)),
                VerticalAlignment = VerticalAlignment.Center,
            });
            if (p.IsDeafened)
            {
                titleRow.Children.Add(BuildPill("Deafened", global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF)));
            }
            else if (p.IsMuted)
            {
                titleRow.Children.Add(BuildPill("Muted", global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x95, 0x00)));
            }

            info.Children.Add(titleRow);
            Grid.SetColumn(info, 0);
            top.Children.Add(info);

            if (_role.CanModerate() && !string.IsNullOrWhiteSpace(roomName))
            {
                var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4, VerticalAlignment = VerticalAlignment.Center };

                var muteBtn = new Button
                {
                    Content = p.IsDeafened ? "Muted (Deafened)" : (p.IsMuted ? "Unmute" : "Mute"),
                    IsEnabled = !p.IsDeafened,
                    Padding = new Thickness(8, 3, 8, 3),
                    CornerRadius = new CornerRadius(6),
                    FontSize = 11,
                };
                muteBtn.Click += async (_, _) => await ToggleParticipantMuteAsync(roomName, p);

                var deafBtn = new Button
                {
                    Content = p.IsDeafened ? "Undeafen" : "Deafen",
                    Padding = new Thickness(8, 3, 8, 3),
                    CornerRadius = new CornerRadius(6),
                    FontSize = 11,
                };
                deafBtn.Click += async (_, _) => await ToggleParticipantDeafenAsync(roomName, p);

                var kickBtn = new Button
                {
                    Content = "Kick",
                    Padding = new Thickness(8, 3, 8, 3),
                    CornerRadius = new CornerRadius(6),
                    FontSize = 11,
                    Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x95, 0x00)),
                };
                kickBtn.Click += (_, _) =>
                {
                    _pendingKickIdentity = p.Identity;
                    RenderLiveParticipants();
                };

                var banBtn = new Button
                {
                    Content = "Ban…",
                    Padding = new Thickness(8, 3, 8, 3),
                    CornerRadius = new CornerRadius(6),
                    FontSize = 11,
                    Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30)),
                };
                banBtn.Click += async (_, _) =>
                {
                    _activeTab = ConsoleTab.Bans;
                    UpdateTabSelectionVisuals();
                    ApplyAuthStateUi();
                    OpenBanEditor(null, prefillIdentity: p.Identity);
                    await LoadBansAsync();
                };

                actions.Children.Add(muteBtn);
                actions.Children.Add(deafBtn);
                actions.Children.Add(kickBtn);
                actions.Children.Add(banBtn);
                Grid.SetColumn(actions, 1);
                top.Children.Add(actions);
            }

            stack.Children.Add(top);

            if (string.Equals(_pendingKickIdentity, p.Identity, StringComparison.Ordinal) && !string.IsNullOrWhiteSpace(roomName))
            {
                stack.Children.Add(BuildInlineConfirmBar(
                    $"Kick \"{p.DisplayName}\" ({p.Identity}) from {roomName}?",
                    "Confirm Kick",
                    onCancel: () =>
                    {
                        _pendingKickIdentity = null;
                        RenderLiveParticipants();
                    },
                    onConfirm: async () => await KickParticipantAsync(roomName, p.Identity)));
            }

            LiveParticipantsPanel.Children.Add(WrapRowCard(stack));
        }

        UsersScrollOverlay.Refresh();
    }

    private async Task ToggleParticipantMuteAsync(string roomName, AdminParticipantSummary participant)
    {
        ClearBanners();
        SetBusy(true, participant.IsMuted ? "Unmuting participant…" : "Server-muting participant…");
        try
        {
            await _apiClient.AdminMuteParticipantAsync(roomName, participant.Identity, !participant.IsMuted, null, _activeAdminToken, _csrfToken);
            await LoadLiveParticipantsAsync();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Users);
        }
        finally
        {
            SetBusy(false);
        }
    }

    private async Task ToggleParticipantDeafenAsync(string roomName, AdminParticipantSummary participant)
    {
        ClearBanners();
        SetBusy(true, participant.IsDeafened ? "Undeafening participant…" : "Server-deafening participant…");
        try
        {
            await _apiClient.AdminDeafenParticipantAsync(roomName, participant.Identity, !participant.IsDeafened, null, _activeAdminToken, _csrfToken);
            await LoadLiveParticipantsAsync();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Users);
        }
        finally
        {
            SetBusy(false);
        }
    }

    private async Task KickParticipantAsync(string roomName, string identity)
    {
        _pendingKickIdentity = null;
        ClearBanners();
        SetBusy(true, "Kicking participant…");
        try
        {
            await _apiClient.AdminKickParticipantAsync(roomName, identity, null, _activeAdminToken, _csrfToken);
            ShowSuccess($"Kicked {identity}.");
            await LoadLiveParticipantsAsync();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Users);
        }
        finally
        {
            SetBusy(false);
        }
    }

    private async void LiveRoomComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_isUpdating && IsAuthenticated)
        {
            await LoadLiveParticipantsAsync();
        }
    }

    private async void RefreshParticipantsButton_Click(object sender, RoutedEventArgs e) => await LoadLiveParticipantsAsync();

    private async Task LoadRegisteredUsersAsync()
    {
        if (!IsAuthenticated)
        {
            return;
        }

        string? query = string.IsNullOrWhiteSpace(UserSearchBox.Text) ? null : UserSearchBox.Text.Trim();
        string? status = (UserStatusFilterComboBox.SelectedItem as ComboBoxItem)?.Tag as string;
        if (string.IsNullOrEmpty(status))
        {
            status = null;
        }

        try
        {
            RegisteredUserListResponse response = await _apiClient.AdminListUsersAsync(
                _activeAdminToken,
                query: query,
                status: status);
            _registeredUsers = (response.Users ?? []).ToList();
            _registeredUsersTotal = response.Total;
            RegisteredUsersHeaderText.Text = string.Create(CultureInfo.InvariantCulture, $"REGISTERED USERS ({_registeredUsersTotal})");
            RenderRegisteredUsers();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Users);
        }
    }

    private void RenderRegisteredUsers()
    {
        RegisteredUsersListPanel.Children.Clear();
        if (_registeredUsers.Count == 0)
        {
            RegisteredUsersListPanel.Children.Add(BuildEmptyCard("No registered users matched the current filter."));
            UsersScrollOverlay.Refresh();
            return;
        }

        foreach (RegisteredUser user in _registeredUsers)
        {
            var stack = new StackPanel { Spacing = 6 };
            var top = new Grid { ColumnSpacing = 8 };
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var info = new StackPanel { Spacing = 3 };
            var headerRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            headerRow.Children.Add(new TextBlock
            {
                Text = string.IsNullOrWhiteSpace(user.DisplayName) ? user.Identity : user.DisplayName,
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            });
            headerRow.Children.Add(new TextBlock
            {
                Text = user.Identity,
                FontSize = 11,
                Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xAA, 0xAE, 0xAE, 0xB2)),
                VerticalAlignment = VerticalAlignment.Center,
            });
            if (user.IsDeactivated)
            {
                headerRow.Children.Add(BuildPill("Deactivated", global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30)));
            }

            info.Children.Add(headerRow);

            var pillsRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 4 };
            foreach (string roleId in user.Roles ?? [])
            {
                pillsRow.Children.Add(BuildPill(roleId, global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF)));
            }

            pillsRow.Children.Add(new TextBlock
            {
                Text = string.Create(CultureInfo.InvariantCulture, $"v{user.Version}"),
                FontSize = 10,
                Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x88, 0x8E, 0x8E, 0x93)),
                VerticalAlignment = VerticalAlignment.Center,
            });
            info.Children.Add(pillsRow);
            Grid.SetColumn(info, 0);
            top.Children.Add(info);

            if (_role.CanManageRegisteredUsers())
            {
                var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
                var editBtn = new Button { Content = "Edit", Padding = new Thickness(10, 3, 10, 3), CornerRadius = new CornerRadius(7), FontSize = 11 };
                editBtn.Click += (_, _) => OpenUserEditor(user);
                var delBtn = new Button { Content = "Delete", Padding = new Thickness(10, 3, 10, 3), CornerRadius = new CornerRadius(7), FontSize = 11 };
                delBtn.Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30));
                delBtn.Click += (_, _) =>
                {
                    _pendingDeleteUserId = user.Id;
                    RenderRegisteredUsers();
                };
                actions.Children.Add(editBtn);
                actions.Children.Add(delBtn);
                Grid.SetColumn(actions, 1);
                top.Children.Add(actions);
            }

            stack.Children.Add(top);

            if (string.Equals(_pendingDeleteUserId, user.Id, StringComparison.Ordinal))
            {
                stack.Children.Add(BuildInlineConfirmBar(
                    $"Permanently delete \"{user.DisplayName}\" ({user.Identity})? Active sessions will be revoked.",
                    "Confirm Delete",
                    onCancel: () =>
                    {
                        _pendingDeleteUserId = null;
                        RenderRegisteredUsers();
                    },
                    onConfirm: async () => await DeleteUserAsync(user)));
            }

            RegisteredUsersListPanel.Children.Add(WrapRowCard(stack));
        }

        UsersScrollOverlay.Refresh();
    }

    private void OpenUserEditor(RegisteredUser? existing)
    {
        _editingUser = existing;
        _isUpdating = true;
        try
        {
            UserEditorTitleText.Text = existing is null ? "Add Registered User" : "Edit Registered User";
            SaveUserButton.Content = existing is null ? "Create User" : "Save User";
            UserIdentityBox.Text = existing?.Identity ?? string.Empty;
            UserIdentityBox.IsEnabled = existing is null;
            UserDisplayNameBox.Text = existing?.DisplayName ?? string.Empty;
            UserStatusEditRow.Visibility = existing is not null ? Visibility.Visible : Visibility.Collapsed;
            UserEditStatusComboBox.SelectedIndex = existing?.IsDeactivated == true ? 1 : 0;

            UserRoleCheckboxesPanel.Children.Clear();
            _userRoleCheckBoxes.Clear();
            IReadOnlyList<string> roleIds = _roles.Count > 0
                ? RbacPermissionHelper.SortByRankDescending(_roles).Select(r => r.Id).ToList()
                : _roleChoicesFallback;
            var selected = new HashSet<string>(existing?.Roles ?? ["member"], StringComparer.OrdinalIgnoreCase);

            foreach (string roleId in roleIds)
            {
                RbacRole? meta = _roles.FirstOrDefault(r => string.Equals(r.Id, roleId, StringComparison.OrdinalIgnoreCase));
                string label = meta is null ? roleId : string.Create(CultureInfo.InvariantCulture, $"{meta.Name} ({meta.Id}, rank {meta.Rank})");
                var cb = new CheckBox
                {
                    Content = label,
                    IsChecked = selected.Contains(roleId),
                };
                _userRoleCheckBoxes[roleId] = cb;
                UserRoleCheckboxesPanel.Children.Add(cb);
            }

            SaveUserButton.IsEnabled = existing is not null || !string.IsNullOrWhiteSpace(UserIdentityBox.Text);
            UserEditorPanel.Visibility = Visibility.Visible;
        }
        finally
        {
            _isUpdating = false;
        }
    }

    private async Task DeleteUserAsync(RegisteredUser user)
    {
        _pendingDeleteUserId = null;
        ClearBanners();
        SetBusy(true, "Deleting registered user…");
        try
        {
            DeleteRegisteredUserResponse result = await _apiClient.AdminDeleteUserAsync(user.Id, _activeAdminToken, user.Version, _csrfToken);
            if (result.Deleted)
            {
                ShowSuccess($"Deleted {user.DisplayName}.");
                await LoadRegisteredUsersAsync();
            }
            else
            {
                ShowError("Server did not confirm user deletion.");
            }
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Users);
        }
        finally
        {
            SetBusy(false);
        }
    }

    private void AddUserToggleButton_Click(object sender, RoutedEventArgs e)
    {
        if (UserEditorPanel.Visibility == Visibility.Visible && _editingUser is null)
        {
            UserEditorPanel.Visibility = Visibility.Collapsed;
        }
        else
        {
            OpenUserEditor(null);
        }
    }

    private void CancelUserEditorButton_Click(object sender, RoutedEventArgs e)
    {
        UserEditorPanel.Visibility = Visibility.Collapsed;
        _editingUser = null;
    }

    private void UserEditorField_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (!_isUpdating)
        {
            SaveUserButton.IsEnabled = _editingUser is not null || !string.IsNullOrWhiteSpace(UserIdentityBox.Text);
        }
    }

    private async void UserSearchBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (!_isUpdating && IsAuthenticated && _activeTab == ConsoleTab.Users)
        {
            await LoadRegisteredUsersAsync();
        }
    }

    private async void UserStatusFilterComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_isUpdating && IsAuthenticated && _activeTab == ConsoleTab.Users)
        {
            await LoadRegisteredUsersAsync();
        }
    }

    private async void RefreshUsersButton_Click(object sender, RoutedEventArgs e) => await LoadRegisteredUsersAsync();

    private async void SaveUserButton_Click(object sender, RoutedEventArgs e)
    {
        if (!IsAuthenticated)
        {
            return;
        }

        List<string> selectedRoles = _userRoleCheckBoxes
            .Where(kv => kv.Value.IsChecked == true)
            .Select(kv => kv.Key)
            .ToList();
        string? displayName = string.IsNullOrWhiteSpace(UserDisplayNameBox.Text) ? null : UserDisplayNameBox.Text.Trim();

        ClearBanners();
        SetBusy(true, _editingUser is null ? "Creating registered user…" : "Updating registered user…");
        try
        {
            if (_editingUser is null)
            {
                string identity = UserIdentityBox.Text.Trim();
                if (identity.Length == 0)
                {
                    ShowError("Identity is required.");
                    return;
                }

                await _apiClient.AdminCreateUserAsync(
                    new CreateRegisteredUserRequest(identity, DisplayName: displayName, Roles: selectedRoles),
                    _activeAdminToken,
                    _csrfToken);
                ShowSuccess($"Created registered user {identity}.");
            }
            else
            {
                string status = (UserEditStatusComboBox.SelectedItem as ComboBoxItem)?.Tag as string
                    ?? RegisteredUserStatusValues.Active;
                await _apiClient.AdminUpdateUserAsync(
                    _editingUser.Id,
                    new UpdateRegisteredUserRequest(displayName, selectedRoles, status, Version: _editingUser.Version),
                    _activeAdminToken,
                    _editingUser.Version,
                    _csrfToken);
                ShowSuccess($"Updated {_editingUser.Identity}.");
            }

            UserEditorPanel.Visibility = Visibility.Collapsed;
            _editingUser = null;
            await LoadRegisteredUsersAsync();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.Users);
        }
        finally
        {
            SetBusy(false);
        }
    }

    // -----------------------------------------------------------------------
    // TAB 3: Hierarchical Roles & Channel ACL Overrides
    // -----------------------------------------------------------------------

    private async Task LoadRolesSilentAsync()
    {
        try
        {
            IReadOnlyList<RbacRole> roles = await _apiClient.AdminListRolesAsync(_activeAdminToken);
            _roles = RbacPermissionHelper.SortByRankDescending(roles).ToList();
        }
        catch
        {
            // Keep existing roles cache if background load fails.
        }
    }

    private async Task LoadRolesAndAclTabAsync()
    {
        await LoadRolesAsync();
        await LoadChannelAclAsync();
    }

    private async Task LoadRolesAsync()
    {
        if (!IsAuthenticated)
        {
            return;
        }

        try
        {
            IReadOnlyList<RbacRole> roles = await _apiClient.AdminListRolesAsync(_activeAdminToken);
            _roles = RbacPermissionHelper.SortByRankDescending(roles).ToList();
            RenderRolesList();
            PopulateAclRoleChoices();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.RolesAcl);
        }
    }

    private void RenderRolesList()
    {
        RolesListPanel.Children.Clear();
        if (_roles.Count == 0)
        {
            RolesListPanel.Children.Add(BuildEmptyCard("No RBAC roles returned by server."));
            RolesAclScrollOverlay.Refresh();
            return;
        }

        foreach (RbacRole role in _roles)
        {
            var stack = new StackPanel { Spacing = 6 };
            var top = new Grid { ColumnSpacing = 8 };
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            top.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            var info = new StackPanel { Spacing = 3 };
            var headerRow = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
            headerRow.Children.Add(new TextBlock
            {
                Text = role.Name,
                FontSize = 13,
                FontWeight = FontWeights.SemiBold,
                VerticalAlignment = VerticalAlignment.Center,
            });
            headerRow.Children.Add(new TextBlock
            {
                Text = role.Id,
                FontSize = 11,
                Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xAA, 0xAE, 0xAE, 0xB2)),
                VerticalAlignment = VerticalAlignment.Center,
            });
            headerRow.Children.Add(BuildPill(string.Create(CultureInfo.InvariantCulture, $"rank {role.Rank}"), global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF)));
            if (role.IsSystem)
            {
                headerRow.Children.Add(BuildPill("System", global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93)));
            }

            info.Children.Add(headerRow);
            info.Children.Add(new TextBlock
            {
                Text = $"{RbacPermissionHelper.FormatPermissionSummary(role.Allow, role.Deny)} · v{role.Version}",
                FontSize = 10,
                Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xAA, 0xAE, 0xAE, 0xB2)),
            });
            Grid.SetColumn(info, 0);
            top.Children.Add(info);

            if (_role.CanManageRoles())
            {
                var actions = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6, VerticalAlignment = VerticalAlignment.Center };
                var editBtn = new Button { Content = "Edit", Padding = new Thickness(10, 3, 10, 3), CornerRadius = new CornerRadius(7), FontSize = 11 };
                editBtn.Click += (_, _) => OpenRoleEditor(role);
                actions.Children.Add(editBtn);

                if (!role.IsSystem)
                {
                    var delBtn = new Button { Content = "Delete", Padding = new Thickness(10, 3, 10, 3), CornerRadius = new CornerRadius(7), FontSize = 11 };
                    delBtn.Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30));
                    delBtn.Click += (_, _) =>
                    {
                        _pendingDeleteRoleId = role.Id;
                        RenderRolesList();
                    };
                    actions.Children.Add(delBtn);
                }

                Grid.SetColumn(actions, 1);
                top.Children.Add(actions);
            }

            stack.Children.Add(top);

            if (string.Equals(_pendingDeleteRoleId, role.Id, StringComparison.Ordinal))
            {
                stack.Children.Add(BuildInlineConfirmBar(
                    $"Delete role \"{role.Name}\" ({role.Id})?",
                    "Confirm Delete",
                    onCancel: () =>
                    {
                        _pendingDeleteRoleId = null;
                        RenderRolesList();
                    },
                    onConfirm: async () => await DeleteRoleAsync(role)));
            }

            RolesListPanel.Children.Add(WrapRowCard(stack));
        }

        RolesAclScrollOverlay.Refresh();
    }

    private void OpenRoleEditor(RbacRole? existing)
    {
        _editingRole = existing;
        _roleEditorPermissions.Clear();
        if (existing is not null)
        {
            foreach (string perm in AclPermissionNames.All)
            {
                _roleEditorPermissions[perm] = RbacPermissionHelper.GetRolePermissionState(existing, perm);
            }
        }

        _isUpdating = true;
        try
        {
            RoleEditorTitleText.Text = existing is null ? "Create Role" : $"Edit Role: {existing.Name}";
            SaveRoleButton.Content = existing is null ? "Create Role" : "Save Role";
            RoleIdBox.Text = existing?.Id ?? string.Empty;
            RoleIdBox.IsEnabled = existing is null;
            RoleNameBox.Text = existing?.Name ?? string.Empty;
            RoleRankBox.Value = existing?.Rank ?? 10;
            RoleDescriptionBox.Text = existing?.Description ?? string.Empty;
            RoleEditorPanel.Visibility = Visibility.Visible;
        }
        finally
        {
            _isUpdating = false;
        }

        RenderRoleEditorPermissions();
    }

    private void RenderRoleEditorPermissions()
    {
        RoleEditorPermissionsPanel.Children.Clear();
        foreach (string perm in AclPermissionNames.All)
        {
            AclPermissionTriState state = _roleEditorPermissions.TryGetValue(perm, out AclPermissionTriState s)
                ? s
                : AclPermissionTriState.Inherit;

            var row = new Grid { ColumnSpacing = 8 };
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
            row.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

            row.Children.Add(new TextBlock
            {
                Text = AclPermissionNames.DisplayName(perm),
                FontSize = 12,
                VerticalAlignment = VerticalAlignment.Center,
            });

            Button pillBtn = BuildTriStateButton(state, () =>
            {
                _roleEditorPermissions[perm] = RbacPermissionHelper.NextTriState(state);
                RenderRoleEditorPermissions();
            });
            Grid.SetColumn(pillBtn, 1);
            row.Children.Add(pillBtn);
            RoleEditorPermissionsPanel.Children.Add(row);
        }
    }

    private async Task DeleteRoleAsync(RbacRole role)
    {
        _pendingDeleteRoleId = null;
        ClearBanners();
        SetBusy(true, "Deleting role…");
        try
        {
            await _apiClient.AdminDeleteRoleAsync(role.Id, _activeAdminToken, role.Version, _csrfToken);
            ShowSuccess($"Deleted role {role.Id}.");
            await LoadRolesAndAclTabAsync();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.RolesAcl);
        }
        finally
        {
            SetBusy(false);
        }
    }

    private async void RefreshRolesButton_Click(object sender, RoutedEventArgs e) => await LoadRolesAsync();

    private void AddRoleToggleButton_Click(object sender, RoutedEventArgs e)
    {
        if (RoleEditorPanel.Visibility == Visibility.Visible && _editingRole is null)
        {
            RoleEditorPanel.Visibility = Visibility.Collapsed;
        }
        else
        {
            OpenRoleEditor(null);
        }
    }

    private void CancelRoleEditorButton_Click(object sender, RoutedEventArgs e)
    {
        RoleEditorPanel.Visibility = Visibility.Collapsed;
        _editingRole = null;
    }

    private async void SaveRoleButton_Click(object sender, RoutedEventArgs e)
    {
        if (!IsAuthenticated)
        {
            return;
        }

        string roleId = RbacPermissionHelper.NormalizeRoleId(RoleIdBox.Text);
        string name = RoleNameBox.Text.Trim();
        int rank = double.IsFinite(RoleRankBox.Value) ? (int)Math.Round(RoleRankBox.Value) : 0;
        string? description = string.IsNullOrWhiteSpace(RoleDescriptionBox.Text) ? null : RoleDescriptionBox.Text.Trim();

        if (!RbacPermissionHelper.IsValidRoleId(roleId))
        {
            ShowError("Role ID must start with a lowercase letter or digit and use only [a-z0-9_-].");
            return;
        }

        if (name.Length == 0)
        {
            ShowError("Role display name is required.");
            return;
        }

        List<string> allow = AclPermissionNames.All
            .Where(p => _roleEditorPermissions.TryGetValue(p, out AclPermissionTriState st) && st == AclPermissionTriState.Allow)
            .ToList();
        List<string> deny = AclPermissionNames.All
            .Where(p => _roleEditorPermissions.TryGetValue(p, out AclPermissionTriState st) && st == AclPermissionTriState.Deny)
            .ToList();

        ClearBanners();
        SetBusy(true, _editingRole is null ? "Creating role…" : "Updating role…");
        try
        {
            if (_editingRole is null)
            {
                await _apiClient.AdminCreateRoleAsync(
                    new CreateRbacRoleRequest(roleId, name, rank, description, allow.Count > 0 ? allow : null, deny.Count > 0 ? deny : null),
                    _activeAdminToken,
                    _csrfToken);
                ShowSuccess($"Created role {roleId}.");
            }
            else
            {
                await _apiClient.AdminUpdateRoleAsync(
                    _editingRole.Id,
                    new UpdateRbacRoleRequest(name, description, rank, allow, deny, _editingRole.Version),
                    _activeAdminToken,
                    _editingRole.Version,
                    _csrfToken);
                ShowSuccess($"Updated role {_editingRole.Id}.");
            }

            RoleEditorPanel.Visibility = Visibility.Collapsed;
            _editingRole = null;
            await LoadRolesAndAclTabAsync();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.RolesAcl);
        }
        finally
        {
            SetBusy(false);
        }
    }

    private void PopulateAclRoleChoices()
    {
        AclAddRoleComboBox.Items.Clear();
        IReadOnlyList<string> ids = _roles.Count > 0
            ? _roles.Select(r => r.Id).ToList()
            : _roleChoicesFallback;
        foreach (string id in ids)
        {
            if (_aclDraft is null || !_aclDraft.Entries.Any(e => string.Equals(e.RoleId, id, StringComparison.OrdinalIgnoreCase)))
            {
                AclAddRoleComboBox.Items.Add(new ComboBoxItem { Content = id, Tag = id });
            }
        }

        if (AclAddRoleComboBox.Items.Count > 0)
        {
            AclAddRoleComboBox.SelectedIndex = 0;
        }
    }

    private string? GetSelectedAclChannelId() =>
        (AclChannelComboBox.SelectedItem as ComboBoxItem)?.Tag as string;

    private async Task LoadChannelAclAsync()
    {
        if (!IsAuthenticated)
        {
            return;
        }

        string? channelId = GetSelectedAclChannelId();
        if (string.IsNullOrWhiteSpace(channelId))
        {
            _aclDraft = null;
            RenderChannelAcl();
            return;
        }

        try
        {
            ChannelRoleOverridesResponse response = await _apiClient.AdminGetChannelRoleOverridesAsync(channelId, _activeAdminToken);
            _aclDraft = new ChannelRoleOverrideDraft(response);
            _isUpdating = true;
            try
            {
                AclInheritParentToggle.IsOn = _aclDraft.InheritParent;
                AclInheritParentToggle.IsEnabled = _role.CanManageChannelAcl();
                AclAddRoleButton.IsEnabled = _role.CanManageChannelAcl();
            }
            finally
            {
                _isUpdating = false;
            }

            PopulateAclRoleChoices();
            RenderChannelAcl();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.RolesAcl);
        }
    }

    private void RenderChannelAcl()
    {
        InheritedAclOverridesPanel.Children.Clear();
        LocalAclOverridesPanel.Children.Clear();

        if (_aclDraft is null)
        {
            InheritedAclOverridesPanel.Children.Add(BuildEmptyCard("Select a channel to view inherited ACL overrides."));
            LocalAclOverridesPanel.Children.Add(BuildEmptyCard("No channel selected."));
            UpdateAclActionButtons();
            RolesAclScrollOverlay.Refresh();
            return;
        }

        if (_aclDraft.InheritedOverrides.Count == 0)
        {
            InheritedAclOverridesPanel.Children.Add(BuildEmptyCard("No inherited overrides from ancestor channels."));
        }
        else
        {
            foreach (InheritedChannelRoleOverride inherited in _aclDraft.InheritedOverrides)
            {
                var stack = new StackPanel { Spacing = 4 };
                var header = new StackPanel { Orientation = Orientation.Horizontal, Spacing = 6 };
                header.Children.Add(new TextBlock
                {
                    Text = inherited.Override.RoleId,
                    FontSize = 12,
                    FontWeight = FontWeights.SemiBold,
                });
                header.Children.Add(BuildPill($"Inherited from #{inherited.SourceChannelId}", global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93)));
                stack.Children.Add(header);
                stack.Children.Add(new TextBlock
                {
                    Text = RbacPermissionHelper.FormatPermissionSummary(inherited.Override.Allow, inherited.Override.Deny),
                    FontSize = 10,
                    Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xAA, 0xAE, 0xAE, 0xB2)),
                });
                InheritedAclOverridesPanel.Children.Add(WrapRowCard(stack));
            }
        }

        if (_aclDraft.Entries.Count == 0)
        {
            LocalAclOverridesPanel.Children.Add(BuildEmptyCard("No local role overrides configured for this channel."));
        }
        else
        {
            bool canEdit = _role.CanManageChannelAcl();
            foreach (RoleOverrideDraftEntry entry in _aclDraft.Entries)
            {
                var stack = new StackPanel { Spacing = 6 };
                var header = new Grid { ColumnSpacing = 8 };
                header.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                header.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

                header.Children.Add(new TextBlock
                {
                    Text = entry.RoleId,
                    FontSize = 13,
                    FontWeight = FontWeights.SemiBold,
                    VerticalAlignment = VerticalAlignment.Center,
                });

                var inheritToggle = new ToggleSwitch
                {
                    OffContent = "This channel only",
                    OnContent = "Inherit to children",
                    IsOn = entry.InheritToChildren,
                    IsEnabled = canEdit,
                    MinWidth = 0,
                };
                inheritToggle.Toggled += (_, _) =>
                {
                    entry.InheritToChildren = inheritToggle.IsOn;
                    UpdateAclActionButtons();
                };
                Grid.SetColumn(inheritToggle, 1);
                header.Children.Add(inheritToggle);

                if (canEdit)
                {
                    var removeBtn = new Button
                    {
                        Content = "Remove",
                        Padding = new Thickness(8, 2, 8, 2),
                        CornerRadius = new CornerRadius(6),
                        FontSize = 11,
                        Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30)),
                    };
                    removeBtn.Click += (_, _) =>
                    {
                        _aclDraft.RemoveRoleOverride(entry.RoleId);
                        PopulateAclRoleChoices();
                        RenderChannelAcl();
                    };
                    Grid.SetColumn(removeBtn, 2);
                    header.Children.Add(removeBtn);
                }

                stack.Children.Add(header);

                foreach (string perm in AclPermissionNames.All)
                {
                    AclPermissionTriState state = entry.GetState(perm);
                    var permRow = new Grid { ColumnSpacing = 8 };
                    permRow.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
                    permRow.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
                    permRow.Children.Add(new TextBlock
                    {
                        Text = AclPermissionNames.DisplayName(perm),
                        FontSize = 11,
                        VerticalAlignment = VerticalAlignment.Center,
                    });

                    Button pillBtn = BuildTriStateButton(state, () =>
                    {
                        entry.SetState(perm, RbacPermissionHelper.NextTriState(state));
                        RenderChannelAcl();
                    });
                    pillBtn.IsEnabled = canEdit;
                    Grid.SetColumn(pillBtn, 1);
                    permRow.Children.Add(pillBtn);
                    stack.Children.Add(permRow);
                }

                LocalAclOverridesPanel.Children.Add(WrapRowCard(stack));
            }
        }

        UpdateAclActionButtons();
        RolesAclScrollOverlay.Refresh();
    }

    private void UpdateAclActionButtons()
    {
        bool canSave = IsAuthenticated && _role.CanManageChannelAcl() && _aclDraft is not null && _aclDraft.IsDirty && !_isBusy;
        AclSaveButton.IsEnabled = canSave;
        AclDiscardButton.IsEnabled = canSave;
    }

    private async void AclChannelComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (!_isUpdating && IsAuthenticated)
        {
            await LoadChannelAclAsync();
        }
    }

    private async void RefreshAclButton_Click(object sender, RoutedEventArgs e) => await LoadChannelAclAsync();

    private void AclInheritParentToggle_Toggled(object sender, RoutedEventArgs e)
    {
        if (!_isUpdating && _aclDraft is not null)
        {
            _aclDraft.InheritParent = AclInheritParentToggle.IsOn;
            UpdateAclActionButtons();
        }
    }

    private void AclAddRoleButton_Click(object sender, RoutedEventArgs e)
    {
        if (_aclDraft is null)
        {
            return;
        }

        if ((AclAddRoleComboBox.SelectedItem as ComboBoxItem)?.Tag is string roleId)
        {
            _aclDraft.AddRoleOverride(roleId);
            PopulateAclRoleChoices();
            RenderChannelAcl();
        }
    }

    private void AclDiscardButton_Click(object sender, RoutedEventArgs e)
    {
        if (_aclDraft is null)
        {
            return;
        }

        _aclDraft.DiscardChanges();
        _isUpdating = true;
        try
        {
            AclInheritParentToggle.IsOn = _aclDraft.InheritParent;
        }
        finally
        {
            _isUpdating = false;
        }

        PopulateAclRoleChoices();
        RenderChannelAcl();
    }

    private async void AclSaveButton_Click(object sender, RoutedEventArgs e)
    {
        if (!IsAuthenticated || _aclDraft is null)
        {
            return;
        }

        ClearBanners();
        SetBusy(true, "Saving channel ACL overrides…");
        try
        {
            long? ifMatch = _aclDraft.BaseVersion > 0 ? _aclDraft.BaseVersion : null;
            PutChannelRoleOverridesResponse response = await _apiClient.AdminPutChannelRoleOverridesAsync(
                _aclDraft.ChannelId,
                _aclDraft.ToPutRequest(),
                _activeAdminToken,
                ifMatch,
                _csrfToken);
            _aclDraft = new ChannelRoleOverrideDraft(response.ToOverridesResponse());
            ShowSuccess(string.Create(CultureInfo.InvariantCulture, $"Saved ACL overrides (v{response.Version})."));
            PopulateAclRoleChoices();
            RenderChannelAcl();
        }
        catch (Exception ex)
        {
            HandleApiError(ex, ConsoleTab.RolesAcl);
        }
        finally
        {
            SetBusy(false);
        }
    }

    // -----------------------------------------------------------------------
    // UI Element Builders (no static SolidColorBrush or static FontFamily)
    // -----------------------------------------------------------------------

    private static Border WrapRowCard(UIElement child) => new()
    {
        CornerRadius = new CornerRadius(10),
        Padding = new Thickness(12, 9, 12, 9),
        Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x14, 0x8E, 0x8E, 0x93)),
        BorderBrush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x2E, 0x8E, 0x8E, 0x93)),
        BorderThickness = new Thickness(1),
        Child = child,
    };

    private static Border BuildEmptyCard(string text) => new()
    {
        CornerRadius = new CornerRadius(10),
        Padding = new Thickness(12, 14, 12, 14),
        Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x0D, 0x8E, 0x8E, 0x93)),
        Child = new TextBlock
        {
            Text = text,
            FontSize = 11,
            HorizontalAlignment = HorizontalAlignment.Center,
            Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xAA, 0xAE, 0xAE, 0xB2)),
        },
    };

    private static Border BuildPill(string text, global::Windows.UI.Color tint, bool monospace = false)
    {
        var tb = new TextBlock
        {
            Text = text,
            FontSize = 10,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(tint),
        };
        if (monospace)
        {
            tb.FontFamily = new FontFamily("Consolas");
        }

        return new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(6, 2, 6, 2),
            Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x24, tint.R, tint.G, tint.B)),
            VerticalAlignment = VerticalAlignment.Center,
            Child = tb,
        };
    }

    private static Button BuildTriStateButton(AclPermissionTriState state, Action onClick)
    {
        (string label, global::Windows.UI.Color tint) = state switch
        {
            AclPermissionTriState.Allow => ("Allow", global::Windows.UI.Color.FromArgb(0xFF, 0x34, 0xC7, 0x59)),
            AclPermissionTriState.Deny => ("Deny", global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30)),
            _ => ("Inherit", global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93)),
        };

        var button = new Button
        {
            Content = label,
            MinWidth = 76,
            Padding = new Thickness(10, 2, 10, 2),
            CornerRadius = new CornerRadius(7),
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x24, tint.R, tint.G, tint.B)),
            BorderBrush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x66, tint.R, tint.G, tint.B)),
            BorderThickness = new Thickness(1),
            Foreground = new SolidColorBrush(tint),
        };
        button.Click += (_, _) => onClick();
        return button;
    }

    private static Border BuildInlineConfirmBar(
        string message,
        string confirmLabel,
        Action onCancel,
        Func<Task> onConfirm)
    {
        var grid = new Grid { ColumnSpacing = 8 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var text = new TextBlock
        {
            Text = message,
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30)),
            TextWrapping = TextWrapping.Wrap,
            VerticalAlignment = VerticalAlignment.Center,
        };
        Grid.SetColumn(text, 0);
        grid.Children.Add(text);

        var cancelBtn = new Button
        {
            Content = "Cancel",
            Padding = new Thickness(10, 3, 10, 3),
            CornerRadius = new CornerRadius(6),
            FontSize = 11,
        };
        cancelBtn.Click += (_, _) => onCancel();
        Grid.SetColumn(cancelBtn, 1);
        grid.Children.Add(cancelBtn);

        var confirmBtn = new Button
        {
            Content = confirmLabel,
            Padding = new Thickness(10, 3, 10, 3),
            CornerRadius = new CornerRadius(6),
            FontSize = 11,
            FontWeight = FontWeights.SemiBold,
            Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30)),
            Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF)),
        };
        confirmBtn.Click += async (_, _) => await onConfirm();
        Grid.SetColumn(confirmBtn, 2);
        grid.Children.Add(confirmBtn);

        return new Border
        {
            CornerRadius = new CornerRadius(8),
            Padding = new Thickness(10, 7, 10, 7),
            Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x1F, 0xFF, 0x3B, 0x30)),
            BorderBrush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0x3B, 0x30)),
            BorderThickness = new Thickness(1),
            Child = grid,
        };
    }
}
