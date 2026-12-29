using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Windows.Services;
using Color = global::Windows.UI.Color;

namespace Mumbo.Windows.Views;

/// <summary>
/// Result returned when the user saves a server bookmark in <see cref="FavouriteServerDialog"/>.
/// </summary>
public sealed record FavouriteServerResult(
    ServerBookmark Bookmark,
    string? DefaultChannel);

/// <summary>
/// Apple/NeoMumble-inspired modal dialog for creating or editing a saved Mumbo server bookmark.
/// Replicates NeoMumble's <c>FavouriteServerEditView.swift</c> for Mumbo's HTTP(S) control plane.
/// </summary>
public sealed partial class FavouriteServerDialog : ContentDialog
{
    private static readonly SolidColorBrush DarkGroupBg = new(Color.FromArgb(0x14, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush DarkGroupBorder = new(Color.FromArgb(0x1F, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightGroupBg = new(Color.FromArgb(0xCC, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush LightGroupBorder = new(Color.FromArgb(0x1A, 0x00, 0x00, 0x00));
    private static readonly SolidColorBrush ModeSelectedBg = new(Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF));
    private static readonly SolidColorBrush ModeSelectedFg = new(Color.FromArgb(0xFF, 0xFF, 0xFF, 0xFF));
    private static readonly SolidColorBrush ModeUnselectedBg = new(Color.FromArgb(0x00, 0x00, 0x00, 0x00));
    private static readonly SolidColorBrush ModeUnselectedFg = new(Color.FromArgb(0xCC, 0x8E, 0x8E, 0x93));

    private readonly ServerBookmark? _existingBookmark;
    private readonly bool _hasRememberedPassword;
    private bool _isAccountMode;

    public FavouriteServerDialog()
        : this(existingBookmark: null, defaultChannel: null, hasRememberedPassword: false)
    {
    }

    public FavouriteServerDialog(ServerBookmark? existingBookmark, string? defaultChannel = null, bool hasRememberedPassword = false)
    {
        _existingBookmark = existingBookmark;
        _hasRememberedPassword = hasRememberedPassword;
        InitializeComponent();

        bool isEditMode = existingBookmark is not null;
        Title = isEditMode ? "Edit Favourite" : "New Favourite";
        PrimaryButtonText = isEditMode ? "Save" : "Add";

        ConnectionModeLabel.Text = AccountAuthLocalization.Get("AuthConnectionMode");
        ModeGuestButton.Content = AccountAuthLocalization.Get("AuthModeGuest");
        ModeAccountButton.Content = AccountAuthLocalization.Get("AuthModeAccount");
        AccountUsernameLabel.Text = AccountAuthLocalization.Get("AuthUsername");
        AccountPasswordLabel.Text = AccountAuthLocalization.Get("AuthPassword");
        AccountDisplayNameLabel.Text = AccountAuthLocalization.Get("AuthDisplayNameOptional");
        RememberPasswordCheckBox.Content = AccountAuthLocalization.Get("AuthRememberAccountPassword");
        PasswordStorageNoteText.Text = AccountAuthLocalization.Get("AuthPasswordStorageNote");
        AutomationProperties.SetName(ModeGuestButton, AccountAuthLocalization.Get("AuthModeGuest"));
        AutomationProperties.SetName(ModeAccountButton, AccountAuthLocalization.Get("AuthModeAccount"));
        AutomationProperties.SetName(AccountUsernameBox, AccountAuthLocalization.Get("AuthUsername"));
        AutomationProperties.SetName(AccountPasswordBox, AccountAuthLocalization.Get("AuthPassword"));
        AutomationProperties.SetName(AccountDisplayNameBox, AccountAuthLocalization.Get("AuthDisplayNameOptional"));
        AutomationProperties.SetName(RememberPasswordCheckBox, AccountAuthLocalization.Get("AuthRememberAccountPassword"));

        if (existingBookmark is not null)
        {
            DisplayNameBox.Text = existingBookmark.Name;
            ServerUrlBox.Text = existingBookmark.BaseUrl;
            _isAccountMode = existingBookmark.IsAccountMode;

            if (_isAccountMode)
            {
                AccountUsernameBox.Text = existingBookmark.SavedUsername ?? string.Empty;
                AccountDisplayNameBox.Text = !string.IsNullOrWhiteSpace(existingBookmark.DisplayName)
                    && !ResolvedIdentitySummary.IsAccountUserId(existingBookmark.DisplayName)
                    ? existingBookmark.DisplayName
                    : string.Empty;
                RememberPasswordCheckBox.IsChecked = existingBookmark.RememberPassword;
                UsernameBox.Text = Environment.UserName;
            }
            else
            {
                UsernameBox.Text = !string.IsNullOrWhiteSpace(existingBookmark.DisplayName)
                    ? existingBookmark.DisplayName
                    : existingBookmark.Identity;
            }
        }
        else
        {
            UsernameBox.Text = Environment.UserName;
        }

        if (!string.IsNullOrWhiteSpace(defaultChannel))
        {
            DefaultChannelBox.Text = defaultChannel.Trim();
        }

        ActualThemeChanged += OnActualThemeChanged;
        ApplyThemeBrushes();
        ApplyModeUi();
    }

    /// <summary>
    /// Populated when the user confirms the dialog with valid inputs.
    /// </summary>
    public FavouriteServerResult? Result { get; private set; }

    /// <summary>
    /// Convenience shortcut to <see cref="FavouriteServerResult.Bookmark"/>.
    /// </summary>
    public ServerBookmark? ResultBookmark => Result?.Bookmark;

    /// <summary>Ephemeral submitted password (only populated briefly until caller saves to DPAPI and calls <see cref="ClearSecrets"/>).</summary>
    public string? ResultPassword { get; private set; }

    /// <summary>Explicit Remember Password selection for <c>Account</c> mode, or <see langword="null"/> for <c>Guest</c> mode.</summary>
    public bool? ResultRememberPassword { get; private set; }

    /// <summary>Clears any in-memory password buffers and UI input immediately.</summary>
    public void ClearSecrets()
    {
        AccountPasswordBox.Password = string.Empty;
        ResultPassword = null;
    }

    /// <summary>
    /// Validates and normalizes a Mumbo control-plane URL (requires <c>http://</c> or <c>https://</c>).
    /// </summary>
    public static bool TryValidateServerUrl(string? rawUrl, out string normalizedUrl, out string? errorMessage)
    {
        normalizedUrl = string.Empty;
        string trimmed = rawUrl?.Trim() ?? string.Empty;

        if (string.IsNullOrWhiteSpace(trimmed))
        {
            errorMessage = "Please enter a Control Plane URL (for example, https://mumbo.example.com).";
            return false;
        }

        if (!Uri.TryCreate(trimmed, UriKind.Absolute, out Uri? parsed))
        {
            errorMessage = "Control Plane URL is not a valid URL. Include http:// or https://.";
            return false;
        }

        bool isHttp = string.Equals(parsed.Scheme, Uri.UriSchemeHttp, StringComparison.OrdinalIgnoreCase);
        bool isHttps = string.Equals(parsed.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase);
        if (!isHttp && !isHttps)
        {
            errorMessage = "Control Plane URL must use the http:// or https:// scheme.";
            return false;
        }

        if (string.IsNullOrWhiteSpace(parsed.Host))
        {
            errorMessage = "Control Plane URL must include a valid host name or IP address.";
            return false;
        }

        normalizedUrl = trimmed.TrimEnd('/');
        errorMessage = null;
        return true;
    }

    private void OnActualThemeChanged(FrameworkElement sender, object args)
    {
        ApplyThemeBrushes();
    }

    private void ApplyThemeBrushes()
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        SolidColorBrush bg = isLight ? LightGroupBg : DarkGroupBg;
        SolidColorBrush border = isLight ? LightGroupBorder : DarkGroupBorder;

        ServerDetailsCard.Background = bg;
        ServerDetailsCard.BorderBrush = border;
        IdentityCard.Background = bg;
        IdentityCard.BorderBrush = border;
    }

    private void OnModeGuestClicked(object sender, RoutedEventArgs e)
    {
        if (!_isAccountMode)
        {
            return;
        }

        _isAccountMode = false;
        AccountPasswordBox.Password = string.Empty;
        HideError();
        ApplyModeUi();
    }

    private void OnModeAccountClicked(object sender, RoutedEventArgs e)
    {
        if (_isAccountMode)
        {
            return;
        }

        _isAccountMode = true;
        AccountPasswordBox.Password = string.Empty;
        HideError();
        ApplyModeUi();
    }

    private void ApplyModeUi()
    {
        GuestFieldsPanel.Visibility = _isAccountMode ? Visibility.Collapsed : Visibility.Visible;
        AccountFieldsPanel.Visibility = _isAccountMode ? Visibility.Visible : Visibility.Collapsed;

        ModeGuestButton.Background = _isAccountMode ? ModeUnselectedBg : ModeSelectedBg;
        ModeGuestButton.Foreground = _isAccountMode ? ModeUnselectedFg : ModeSelectedFg;
        ModeAccountButton.Background = _isAccountMode ? ModeSelectedBg : ModeUnselectedBg;
        ModeAccountButton.Foreground = _isAccountMode ? ModeSelectedFg : ModeUnselectedFg;

        AccountPasswordBox.PlaceholderText = _hasRememberedPassword && RememberPasswordCheckBox.IsChecked == true
            ? AccountAuthLocalization.Get("AuthPasswordSavedPlaceholder")
            : AccountAuthLocalization.Get("AuthPassword");
    }

    private void OnInputTextChanged(object sender, TextChangedEventArgs e)
    {
        if (ErrorBanner.Visibility == Visibility.Visible)
        {
            HideError();
        }
    }

    private void OnPasswordChanged(object sender, RoutedEventArgs e)
    {
        if (ErrorBanner.Visibility == Visibility.Visible)
        {
            HideError();
        }
    }

    private void OnRememberPasswordChanged(object sender, RoutedEventArgs e)
    {
        ApplyModeUi();
    }

    private void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        if (!TryValidateServerUrl(ServerUrlBox.Text, out string normalizedUrl, out string? urlError))
        {
            ShowError(urlError ?? "Invalid server URL.");
            args.Cancel = true;
            return;
        }

        string rawServerName = DisplayNameBox.Text.Trim();
        string effectiveServerName = string.IsNullOrWhiteSpace(rawServerName)
            ? ExtractFallbackServerName(normalizedUrl)
            : rawServerName;

        string bookmarkId = _existingBookmark is not null && !string.IsNullOrWhiteSpace(_existingBookmark.Id)
            ? _existingBookmark.Id
            : $"srv-{Guid.NewGuid():N}";

        string? defaultChannel = string.IsNullOrWhiteSpace(DefaultChannelBox.Text)
            ? null
            : DefaultChannelBox.Text.Trim();

        if (_isAccountMode)
        {
            string normalizedAccountUser = AccountAuthValidation.NormalizeUsername(AccountUsernameBox.Text);
            if (normalizedAccountUser.Length == 0)
            {
                ShowError("Please enter an account username.");
                args.Cancel = true;
                return;
            }

            string optionalDisplay = AccountDisplayNameBox.Text.Trim();
            string effectiveDisplay = optionalDisplay.Length > 0 ? optionalDisplay : normalizedAccountUser;
            bool remember = RememberPasswordCheckBox.IsChecked == true;
            string? enteredPassword = string.IsNullOrEmpty(AccountPasswordBox.Password)
                ? null
                : AccountPasswordBox.Password;

            // Clear UI secret immediately after capturing ephemeral handoff value.
            AccountPasswordBox.Password = string.Empty;

            var accountBookmark = new ServerBookmark(
                Id: bookmarkId,
                Name: effectiveServerName,
                BaseUrl: normalizedUrl,
                Identity: normalizedAccountUser,
                DisplayName: effectiveDisplay,
                AuthMode: BookmarkAuthModes.Account,
                SavedUsername: normalizedAccountUser,
                RememberPassword: remember);

            ResultPassword = remember ? enteredPassword : null;
            ResultRememberPassword = remember;
            Result = new FavouriteServerResult(accountBookmark, defaultChannel);
            HideError();
            return;
        }

        string rawUsername = UsernameBox.Text.Trim();
        string effectiveDisplayName = string.IsNullOrWhiteSpace(rawUsername)
            ? Environment.UserName
            : rawUsername;

        string effectiveIdentity = _existingBookmark is not null &&
                                   !_existingBookmark.IsAccountMode &&
                                   string.Equals(_existingBookmark.DisplayName, effectiveDisplayName, StringComparison.Ordinal) &&
                                   !string.IsNullOrWhiteSpace(_existingBookmark.Identity)
            ? _existingBookmark.Identity
            : BuildIdentitySlug(effectiveDisplayName);

        AccountPasswordBox.Password = string.Empty;
        ResultPassword = null;
        ResultRememberPassword = null;

        var bookmark = new ServerBookmark(
            Id: bookmarkId,
            Name: effectiveServerName,
            BaseUrl: normalizedUrl,
            Identity: effectiveIdentity,
            DisplayName: effectiveDisplayName,
            AuthMode: BookmarkAuthModes.Guest,
            SavedUsername: null,
            RememberPassword: false);

        Result = new FavouriteServerResult(bookmark, defaultChannel);
        HideError();
    }

    private void OnCloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        ClearSecrets();
    }

    private void OnDialogClosing(ContentDialog sender, ContentDialogClosingEventArgs args)
    {
        AccountPasswordBox.Password = string.Empty;
    }

    private void OnDialogClosed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        AccountPasswordBox.Password = string.Empty;
    }

    private void ShowError(string message)
    {
        ErrorTextBlock.Text = message;
        ErrorBanner.Visibility = Visibility.Visible;
    }

    private void HideError()
    {
        ErrorTextBlock.Text = string.Empty;
        ErrorBanner.Visibility = Visibility.Collapsed;
    }

    private static string ExtractFallbackServerName(string normalizedUrl)
    {
        if (Uri.TryCreate(normalizedUrl, UriKind.Absolute, out Uri? uri) && !string.IsNullOrWhiteSpace(uri.Host))
        {
            return uri.IsDefaultPort ? uri.Host : $"{uri.Host}:{uri.Port}";
        }

        return "Mumbo Server";
    }

    private static string BuildIdentitySlug(string displayName)
    {
        string trimmed = displayName.Trim();
        return string.IsNullOrWhiteSpace(trimmed) ? "user" : trimmed;
    }
}
