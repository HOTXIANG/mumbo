using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Views;

/// <summary>
/// Confirmation dialog for moderator/admin bio reset (<c>DELETE /api/v1/admin/users/{id}/bio</c>).
/// Keeps the bearer token strictly in memory, clears it on close/submit, and redacts secrets from errors.
/// </summary>
public sealed partial class AdminResetBioDialog : ContentDialog
{
    private string _targetUserId = string.Empty;
    private string _targetDisplayName = string.Empty;
    private bool _isSubmitting;
    private bool _isUpdating = true;

    public AdminResetBioDialog()
    {
        InitializeComponent();
        _isUpdating = false;
    }

    /// <summary>Delegate invoked to perform the server-side admin bio reset.</summary>
    public Func<string, string?, string, CancellationToken, Task<AdminResetUserBioResponse>>? ResetHandler { get; set; }

    /// <summary>Populated when the server confirms the bio reset.</summary>
    public AdminResetUserBioResponse? ResultResponse { get; private set; }

    /// <summary>Configures the target user whose bio will be cleared.</summary>
    public void Configure(string targetUserId, string? targetDisplayName = null)
    {
        _targetUserId = (targetUserId ?? string.Empty).Trim();
        _targetDisplayName = string.IsNullOrWhiteSpace(targetDisplayName)
            ? _targetUserId
            : targetDisplayName.Trim();

        _isUpdating = true;
        try
        {
            Title = "Reset User Bio";
            DescriptionText.Text =
                $"This clears @{_targetUserId} ({_targetDisplayName})'s bio on the server and records a redacted moderator audit entry. Your own bio is never modified.";
            ReasonTextBox.Text = string.Empty;
            AdminTokenPasswordBox.Password = string.Empty;
            StatusBanner.Visibility = Visibility.Collapsed;
            StatusText.Text = string.Empty;
            ResultResponse = null;
            IsPrimaryButtonEnabled = false;
        }
        finally
        {
            _isUpdating = false;
        }
    }

    private void AdminTokenPasswordBox_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (_isUpdating || _isSubmitting)
        {
            return;
        }

        IsPrimaryButtonEnabled = !string.IsNullOrWhiteSpace(AdminTokenPasswordBox.Password);
    }

    private async void ContentDialog_PrimaryButtonClick(
        ContentDialog sender,
        ContentDialogButtonClickEventArgs args)
    {
        string token = AdminTokenPasswordBox.Password.Trim();
        if (token.Length == 0 || string.IsNullOrEmpty(_targetUserId) || ResetHandler is null)
        {
            args.Cancel = true;
            ShowError("A valid moderator or admin bearer token is required.");
            return;
        }

        ContentDialogButtonClickDeferral deferral = args.GetDeferral();
        SetSubmitting(true);
        StatusBanner.Visibility = Visibility.Collapsed;

        string? reason = string.IsNullOrWhiteSpace(ReasonTextBox.Text)
            ? null
            : ReasonTextBox.Text.Trim();

        try
        {
            AdminResetUserBioResponse response = await ResetHandler(
                _targetUserId,
                reason,
                token,
                CancellationToken.None);
            ResultResponse = response;
            ClearTokenField();
        }
        catch (Exception ex)
        {
            args.Cancel = true;
            string safeMessage = UserProfileValidation.RedactSecrets(ex.Message, token);
            ShowError($"Reset failed: {safeMessage}");
        }
        finally
        {
            token = string.Empty;
            SetSubmitting(false);
            deferral.Complete();
        }
    }

    private void ContentDialog_Closing(ContentDialog sender, ContentDialogClosingEventArgs args)
    {
        ClearTokenField();
    }

    private void ClearTokenField()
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
    }

    private void SetSubmitting(bool submitting)
    {
        _isSubmitting = submitting;
        BusyPanel.Visibility = submitting ? Visibility.Visible : Visibility.Collapsed;
        BusyRing.IsActive = submitting;
        ReasonTextBox.IsEnabled = !submitting;
        AdminTokenPasswordBox.IsEnabled = !submitting;
        IsPrimaryButtonEnabled = !submitting && !string.IsNullOrWhiteSpace(AdminTokenPasswordBox.Password);
    }

    private void ShowError(string message)
    {
        var errorColor = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A);
        var errorBg = global::Windows.UI.Color.FromArgb(0x24, 0xFF, 0x45, 0x3A);
        var errorBorder = global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0x45, 0x3A);

        StatusBanner.Background = new SolidColorBrush(errorBg);
        StatusBanner.BorderBrush = new SolidColorBrush(errorBorder);
        StatusIcon.Foreground = new SolidColorBrush(errorColor);
        StatusText.Text = message;
        StatusBanner.Visibility = Visibility.Visible;
    }
}
