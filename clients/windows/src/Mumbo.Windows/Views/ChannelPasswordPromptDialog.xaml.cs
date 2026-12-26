using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Views;

/// <summary>
/// Transient password prompt mirroring macOS <c>ChannelPasswordPromptSheet</c>.
/// Never persists or logs passwords and clears <c>PasswordBox.Password</c> on submit, cancel, and close.
/// </summary>
public sealed partial class ChannelPasswordPromptDialog : ContentDialog
{
    private bool _isUpdating = true;
    private string? _submittedPassword;

    public ChannelPasswordPromptDialog(
        string channelName,
        string? errorMessage = null,
        string primaryButtonText = "Join",
        string? subtitle = null)
    {
        InitializeComponent();

        ChannelNameText.Text = string.IsNullOrWhiteSpace(channelName)
            ? "Protected Channel"
            : channelName.Trim();
        PrimaryButtonText = string.IsNullOrWhiteSpace(primaryButtonText) ? "Join" : primaryButtonText.Trim();

        if (!string.IsNullOrWhiteSpace(subtitle))
        {
            SubtitleText.Text = subtitle.Trim();
        }

        SetErrorMessage(errorMessage);
        IsPrimaryButtonEnabled = false;
        _isUpdating = false;
    }

    /// <summary>
    /// Reads and clears the submitted transient password once.
    /// Returns <see langword="null"/> if cancelled or already consumed.
    /// </summary>
    public string? TakeSubmittedPassword()
    {
        string? password = _submittedPassword;
        _submittedPassword = null;
        return password;
    }

    /// <summary>Displays or hides an inline password challenge / validation error message.</summary>
    public void SetErrorMessage(string? errorMessage)
    {
        if (string.IsNullOrWhiteSpace(errorMessage))
        {
            ErrorText.Text = string.Empty;
            ErrorBanner.Visibility = Visibility.Collapsed;
        }
        else
        {
            ErrorText.Text = errorMessage.Trim();
            ErrorBanner.Visibility = Visibility.Visible;
        }
    }

    private void ChannelPasswordBox_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        bool valid = ChannelPasswordPromptValidator.ValidatePassword(ChannelPasswordBox.Password).IsValid;
        IsPrimaryButtonEnabled = valid;
    }

    private void ChannelPasswordBox_KeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (_isUpdating || e.Key != global::Windows.System.VirtualKey.Enter)
        {
            return;
        }

        PasswordValidationResult validation = ChannelPasswordPromptValidator.ValidatePassword(ChannelPasswordBox.Password);
        if (!validation.IsValid)
        {
            SetErrorMessage(validation.ErrorMessage);
            return;
        }

        _submittedPassword = ChannelPasswordBox.Password;
        WipePasswordBox();
        e.Handled = true;
        Hide();
    }

    private void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        PasswordValidationResult validation = ChannelPasswordPromptValidator.ValidatePassword(ChannelPasswordBox.Password);
        if (!validation.IsValid)
        {
            args.Cancel = true;
            SetErrorMessage(validation.ErrorMessage);
            ChannelPasswordBox.Focus(FocusState.Programmatic);
            return;
        }

        _submittedPassword = ChannelPasswordBox.Password;
        WipePasswordBox();
    }

    private void OnCloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        _submittedPassword = null;
        WipePasswordBox();
    }

    private void OnDialogClosed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        WipePasswordBox();
    }

    private void WipePasswordBox()
    {
        _isUpdating = true;
        try
        {
            ChannelPasswordBox.Password = string.Empty;
            IsPrimaryButtonEnabled = false;
        }
        finally
        {
            _isUpdating = false;
        }
    }
}
