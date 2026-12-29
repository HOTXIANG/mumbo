using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows.Views;

/// <summary>
/// Capability-gated WinUI 3 Account Sign-In, Registration, Invite Code, and Server Passphrase
/// dialog replicating <c>clients/apple/Sources/MumboUI/AccountAuthSheet.swift</c> and
/// <c>docs/ui-reference/account-auth-and-dm-access/README.md</c>.
/// Clears secret inputs immediately on submit (before <c>await</c>), tab switch, cancel, and close.
/// </summary>
public sealed partial class AccountAuthDialog : ContentDialog
{
    private readonly MumboSessionStore _session;
    private readonly IReadOnlyList<AccountAuthMode> _availableModes;
    private readonly Dictionary<AccountAuthMode, Button> _modeButtons = [];

    private AccountAuthMode _selectedMode;
    private bool _isUpdating = true;
    private bool _isSubmitting;
    private bool _isClosed;

    public AccountAuthDialog(MumboSessionStore session, AccountAuthMode? initialMode = null)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));
        _availableModes = AccountAuthDialogLogic.AvailableModes(session.ServerInfo);
        _selectedMode = initialMode is { } requested && _availableModes.Contains(requested)
            ? requested
            : AccountAuthDialogLogic.DefaultMode(session.ServerInfo);

        InitializeComponent();
        ApplyLocalization();
        BuildModeButtons();
        ApplyModeUi();
        _isUpdating = false;
    }

    private void ApplyLocalization()
    {
        Title = AccountAuthLocalization.Get("AuthDialogTitle");
        CloseButtonText = AccountAuthLocalization.Get("AuthCancel");
        UsernameLabelText.Text = AccountAuthLocalization.Get("AuthUsername");
        PasswordLabelText.Text = AccountAuthLocalization.Get("AuthPassword");
        InviteCodeLabelText.Text = AccountAuthLocalization.Get("AuthInviteCode");
        PassphraseLabelText.Text = AccountAuthLocalization.Get("AuthServerPassphrase");
        DisplayNameLabelText.Text = AccountAuthLocalization.Get("AuthDisplayNameOptional");
        AutomationProperties.SetName(UsernameTextBox, AccountAuthLocalization.Get("AuthUsername"));
        AutomationProperties.SetName(PasswordInputBox, AccountAuthLocalization.Get("AuthPassword"));
        AutomationProperties.SetName(InviteCodeInputBox, AccountAuthLocalization.Get("AuthInviteCode"));
        AutomationProperties.SetName(PassphraseInputBox, AccountAuthLocalization.Get("AuthServerPassphrase"));
        AutomationProperties.SetName(DisplayNameTextBox, AccountAuthLocalization.Get("AuthDisplayNameOptional"));

        if (_session.ServerInfo?.AreLocalAccountsExplicitlyDisabled == true)
        {
            string notice = AccountAuthDialogLogic.LocalAccountsDisabledNotice(_session.ServerInfo);
            LocalDisabledNoticeText.Text = AccountAuthLocalization.TranslateStaticMessage(notice);
            LocalDisabledBanner.Visibility = Visibility.Visible;
        }
        else
        {
            LocalDisabledBanner.Visibility = Visibility.Collapsed;
        }
    }

    private void BuildModeButtons()
    {
        ModePickerPanel.Children.Clear();
        _modeButtons.Clear();
        ModePickerContainer.Visibility = _availableModes.Count > 1 ? Visibility.Visible : Visibility.Collapsed;

        foreach (AccountAuthMode mode in _availableModes)
        {
            var button = new Button
            {
                Content = LocalizeModeTitle(mode),
                Padding = new Thickness(10, 5, 10, 5),
                CornerRadius = new CornerRadius(7),
                FontSize = 12,
                FontWeight = FontWeights.SemiBold,
                BorderThickness = new Thickness(1),
                Tag = mode,
            };
            button.Click += ModeButton_Click;
            _modeButtons[mode] = button;
            ModePickerPanel.Children.Add(button);
        }

        UpdateModeButtonStyles();
    }

    private static string LocalizeModeTitle(AccountAuthMode mode) => mode switch
    {
        AccountAuthMode.LocalLogin => AccountAuthLocalization.Get("AuthSignIn"),
        AccountAuthMode.LocalRegister => AccountAuthLocalization.Get("AuthCreateAccount"),
        AccountAuthMode.Invite => AccountAuthLocalization.Get("AuthInviteCode"),
        AccountAuthMode.Passphrase => AccountAuthLocalization.Get("AuthPassphrase"),
        _ => AccountAuthLocalization.Get("AuthSignIn"),
    };

    private static string LocalizeSubmitTitle(AccountAuthMode mode) => mode switch
    {
        AccountAuthMode.LocalLogin => AccountAuthLocalization.Get("AuthSignIn"),
        AccountAuthMode.LocalRegister => AccountAuthLocalization.Get("AuthCreateAccount"),
        AccountAuthMode.Invite => AccountAuthLocalization.Get("AuthRedeemInvite"),
        AccountAuthMode.Passphrase => AccountAuthLocalization.Get("AuthContinue"),
        _ => AccountAuthLocalization.Get("AuthSignIn"),
    };

    private void UpdateModeButtonStyles()
    {
        foreach ((AccountAuthMode mode, Button button) in _modeButtons)
        {
            bool selected = mode == _selectedMode;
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
    }

    private void ModeButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isSubmitting || sender is not Button { Tag: AccountAuthMode mode } || mode == _selectedMode)
        {
            return;
        }

        _selectedMode = mode;
        HideError();
        ClearSecrets();
        UpdateModeButtonStyles();
        ApplyModeUi();
    }

    private void ApplyModeUi()
    {
        ServerInfo? serverInfo = _session.ServerInfo;
        bool isLogin = _selectedMode == AccountAuthMode.LocalLogin;
        bool isRegister = _selectedMode == AccountAuthMode.LocalRegister;
        bool isInvite = _selectedMode == AccountAuthMode.Invite;
        bool isPassphrase = _selectedMode == AccountAuthMode.Passphrase;

        UsernameGroup.Visibility = isLogin || isRegister ? Visibility.Visible : Visibility.Collapsed;
        PasswordGroup.Visibility = isLogin || isRegister ? Visibility.Visible : Visibility.Collapsed;
        InviteCodeGroup.Visibility = isInvite || (isRegister && AccountAuthDialogLogic.RequiresInviteOnRegister(serverInfo))
            ? Visibility.Visible
            : Visibility.Collapsed;
        PassphraseGroup.Visibility = isPassphrase || (isRegister && AccountAuthDialogLogic.RequiresPassphraseOnRegister(serverInfo))
            ? Visibility.Visible
            : Visibility.Collapsed;
        DisplayNameGroup.Visibility = Visibility.Visible;

        FooterHintText.Text = _selectedMode switch
        {
            AccountAuthMode.LocalLogin => AccountAuthLocalization.Get("AuthLocalAccountFooter"),
            AccountAuthMode.LocalRegister => AccountAuthLocalization.Get("AuthRegisterFooter"),
            AccountAuthMode.Invite => AccountAuthLocalization.Get("AuthInviteFooter"),
            AccountAuthMode.Passphrase => AccountAuthLocalization.Get("AuthPassphraseFooter"),
            _ => string.Empty,
        };

        PrimaryButtonText = LocalizeSubmitTitle(_selectedMode);
        UpdateValidationAndSubmitState();
    }

    private void InputField_Changed(object sender, TextChangedEventArgs e)
    {
        if (!_isUpdating)
        {
            UpdateValidationAndSubmitState();
        }
    }

    private void InputField_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (!_isUpdating)
        {
            UpdateValidationAndSubmitState();
        }
    }

    private void UpdateValidationAndSubmitState()
    {
        if (_selectedMode == AccountAuthMode.LocalRegister)
        {
            string? usernameError = UsernameTextBox.Text.Length > 0
                ? AccountAuthValidation.ValidateUsername(UsernameTextBox.Text)
                : null;
            UsernameErrorText.Text = usernameError ?? string.Empty;
            UsernameErrorText.Visibility = usernameError is null ? Visibility.Collapsed : Visibility.Visible;

            string? passwordError = PasswordInputBox.Password.Length > 0
                ? AccountAuthValidation.ValidateRegistrationPassword(PasswordInputBox.Password)
                : null;
            PasswordErrorText.Text = passwordError ?? string.Empty;
            PasswordErrorText.Visibility = passwordError is null ? Visibility.Collapsed : Visibility.Visible;
        }
        else
        {
            UsernameErrorText.Visibility = Visibility.Collapsed;
            PasswordErrorText.Visibility = Visibility.Collapsed;
        }

        bool canSubmit = AccountAuthDialogLogic.CanSubmit(
            _selectedMode,
            _session.ServerInfo,
            UsernameTextBox.Text,
            PasswordInputBox.Password,
            InviteCodeInputBox.Password,
            PassphraseInputBox.Password);
        IsPrimaryButtonEnabled = !_isSubmitting && _session.IsConnected && canSubmit;
    }

    private void ShowError(string message)
    {
        ErrorBannerText.Text = message;
        ErrorBanner.Visibility = Visibility.Visible;
    }

    private void HideError()
    {
        ErrorBannerText.Text = string.Empty;
        ErrorBanner.Visibility = Visibility.Collapsed;
    }

    private void ClearSecrets()
    {
        bool prev = _isUpdating;
        _isUpdating = true;
        try
        {
            PasswordInputBox.Password = string.Empty;
            InviteCodeInputBox.Password = string.Empty;
            PassphraseInputBox.Password = string.Empty;
        }
        finally
        {
            _isUpdating = prev;
        }
    }

    private void SetBusy(bool busy)
    {
        _isSubmitting = busy;
        BusyRing.IsActive = busy;
        BusyRing.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        IsPrimaryButtonEnabled = !busy && _session.IsConnected && AccountAuthDialogLogic.CanSubmit(
            _selectedMode,
            _session.ServerInfo,
            UsernameTextBox.Text,
            PasswordInputBox.Password,
            InviteCodeInputBox.Password,
            PassphraseInputBox.Password);
    }

    private async void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        args.Cancel = true;
        if (_isSubmitting || _isClosed)
        {
            return;
        }

        HideError();
        AuthSessionRequest request = AccountAuthDialogLogic.BuildRequest(
            _selectedMode,
            _session.ServerInfo,
            UsernameTextBox.Text,
            PasswordInputBox.Password,
            DisplayNameTextBox.Text,
            InviteCodeInputBox.Password,
            PassphraseInputBox.Password);

        // Clear all secret fields immediately BEFORE awaiting the network request.
        ClearSecrets();
        SetBusy(true);
        ContentDialogButtonClickDeferral deferral = args.GetDeferral();
        try
        {
            await _session.AuthenticateSessionAsync(request);
            if (!_isClosed)
            {
                Hide();
            }
        }
        catch (OperationCanceledException)
        {
            if (!_isClosed)
            {
                ShowError(AccountAuthLocalization.Get("AuthErrNetwork"));
            }
        }
        catch (Exception ex)
        {
            if (!_isClosed)
            {
                string english = AccountAuthErrorMapper.UserMessage(ex);
                ShowError(AccountAuthLocalization.TranslateStaticMessage(english));
            }
        }
        finally
        {
            SetBusy(false);
            deferral.Complete();
        }
    }

    private void OnCloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        _isClosed = true;
        ClearSecrets();
    }

    private void OnDialogClosing(ContentDialog sender, ContentDialogClosingEventArgs args)
    {
        ClearSecrets();
    }

    private void OnDialogClosed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        _isClosed = true;
        ClearSecrets();
    }
}
