using System.ComponentModel;
using System.Globalization;
using System.Security.Cryptography;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Views;

/// <summary>
/// SFrame E2EE settings dialog mirroring macOS <c>E2EESettingsSheet.swift</c>.
/// Exposes redacted status, mode &amp; key input selectors, key index/epoch display,
/// validation errors, and configure/rotate/ratchet/clear actions wired to
/// <see cref="MumboSessionStore"/>. Never logs or persists keys or passphrases and
/// deterministically clears <c>PasswordBox.Password</c> on submit, cancel, and close.
/// </summary>
public sealed partial class E2eeSettingsDialog : ContentDialog
{
    private static readonly global::Windows.UI.Color GreenAccentColor =
        global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color GreenBgColor =
        global::Windows.UI.Color.FromArgb(0x26, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color GreenBorderColor =
        global::Windows.UI.Color.FromArgb(0x66, 0x30, 0xD1, 0x58);

    private static readonly global::Windows.UI.Color OrangeAccentColor =
        global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x9F, 0x0A);
    private static readonly global::Windows.UI.Color OrangeBgColor =
        global::Windows.UI.Color.FromArgb(0x26, 0xFF, 0x9F, 0x0A);
    private static readonly global::Windows.UI.Color OrangeBorderColor =
        global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0x9F, 0x0A);

    private static readonly global::Windows.UI.Color RedAccentColor =
        global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly global::Windows.UI.Color RedBgColor =
        global::Windows.UI.Color.FromArgb(0x26, 0xFF, 0x45, 0x3A);
    private static readonly global::Windows.UI.Color RedBorderColor =
        global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0x45, 0x3A);

    private static readonly global::Windows.UI.Color NeutralAccentColor =
        global::Windows.UI.Color.FromArgb(0xFF, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color NeutralBgColor =
        global::Windows.UI.Color.FromArgb(0x26, 0x8E, 0x8E, 0x93);
    private static readonly global::Windows.UI.Color NeutralBorderColor =
        global::Windows.UI.Color.FromArgb(0x4D, 0x8E, 0x8E, 0x93);

    private readonly SolidColorBrush _greenAccentBrush;
    private readonly SolidColorBrush _greenBgBrush;
    private readonly SolidColorBrush _greenBorderBrush;
    private readonly SolidColorBrush _orangeAccentBrush;
    private readonly SolidColorBrush _orangeBgBrush;
    private readonly SolidColorBrush _orangeBorderBrush;
    private readonly SolidColorBrush _redAccentBrush;
    private readonly SolidColorBrush _redBgBrush;
    private readonly SolidColorBrush _redBorderBrush;
    private readonly SolidColorBrush _neutralAccentBrush;
    private readonly SolidColorBrush _neutralBgBrush;
    private readonly SolidColorBrush _neutralBorderBrush;

    private readonly MumboSessionStore _session;
    private bool _isUpdating = true;
    private bool _isWorking;
    private bool _isClosed;

    public E2eeSettingsDialog(MumboSessionStore session)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));

        InitializeComponent();

        _greenAccentBrush = new SolidColorBrush(GreenAccentColor);
        _greenBgBrush = new SolidColorBrush(GreenBgColor);
        _greenBorderBrush = new SolidColorBrush(GreenBorderColor);
        _orangeAccentBrush = new SolidColorBrush(OrangeAccentColor);
        _orangeBgBrush = new SolidColorBrush(OrangeBgColor);
        _orangeBorderBrush = new SolidColorBrush(OrangeBorderColor);
        _redAccentBrush = new SolidColorBrush(RedAccentColor);
        _redBgBrush = new SolidColorBrush(RedBgColor);
        _redBorderBrush = new SolidColorBrush(RedBorderColor);
        _neutralAccentBrush = new SolidColorBrush(NeutralAccentColor);
        _neutralBgBrush = new SolidColorBrush(NeutralBgColor);
        _neutralBorderBrush = new SolidColorBrush(NeutralBorderColor);

        _session.PropertyChanged += OnSessionPropertyChanged;

        E2eeStatusSnapshot initialStatus = _session.E2eeStatus;
        E2eeMode initialMode = initialStatus.Mode != E2eeMode.None
            ? initialStatus.Mode
            : E2eeModeExtensions.ParseMode(_session.ActiveChannel?.E2eeMode);
        if (initialMode == E2eeMode.None)
        {
            initialMode = E2eeMode.SframeSharedKey;
        }

        SelectModeComboItem(initialMode);
        SelectKeyInputModeComboItem(
            initialMode == E2eeMode.SframeRatchet
                ? E2eeKeyInputMode.RawHex
                : E2eeKeyInputMode.Passphrase);
        KeyIndexNumberBox.Value = E2eeKeyValidator.ClampKeyIndex(initialStatus.KeyIndex);

        ApplyStatus(initialStatus);
        UpdateSecretInputHintsAndButtons();
        _isUpdating = false;
    }

    private void OnSessionPropertyChanged(object? sender, PropertyChangedEventArgs e)
    {
        if (_isClosed)
        {
            return;
        }

        if (e.PropertyName is nameof(MumboSessionStore.E2eeStatus)
            or nameof(MumboSessionStore.ActiveChannel)
            or nameof(MumboSessionStore.ActiveChannelId))
        {
            DispatcherQueue?.TryEnqueue(() =>
            {
                if (!_isClosed)
                {
                    ApplyStatus(_session.E2eeStatus);
                    UpdateSecretInputHintsAndButtons();
                }
            });
        }
    }

    private void ApplyStatus(E2eeStatusSnapshot status)
    {
        string badgeLabel = E2eeKeyValidator.FormatStatusBadgeLabel(status.State);
        (SolidColorBrush accent, SolidColorBrush bg, SolidColorBrush border, string glyph) = status.State switch
        {
            E2eeStatusState.Active => (_greenAccentBrush, _greenBgBrush, _greenBorderBrush, "\uE72E"),
            E2eeStatusState.KeyMismatch => (_orangeAccentBrush, _orangeBgBrush, _orangeBorderBrush, "\uE7BA"),
            E2eeStatusState.Error => (_redAccentBrush, _redBgBrush, _redBorderBrush, "\uE7BA"),
            _ => (_neutralAccentBrush, _neutralBgBrush, _neutralBorderBrush, "\uE785"),
        };

        StatusBadgeBorder.Background = bg;
        StatusBadgeBorder.BorderBrush = border;
        StatusBadgeIcon.Glyph = glyph;
        StatusBadgeIcon.Foreground = accent;
        StatusBadgeText.Foreground = accent;
        StatusBadgeText.Text = badgeLabel;

        StatusModeText.Text = status.Mode.ToWireName();
        StatusKdfText.Text = E2eeKeyValidator.FormatKdfBadgeLabel(status.Kdf);
        StatusKeyIndexText.Text = status.KeyIndex.ToString(CultureInfo.InvariantCulture);
        StatusEpochText.Text = status.Epoch.ToString(CultureInfo.InvariantCulture);

        if (!string.IsNullOrWhiteSpace(status.EpochId))
        {
            StatusEpochIdLabel.Visibility = Visibility.Visible;
            StatusEpochIdText.Visibility = Visibility.Visible;
            StatusEpochIdText.Text = status.EpochId;
        }
        else
        {
            StatusEpochIdLabel.Visibility = Visibility.Collapsed;
            StatusEpochIdText.Visibility = Visibility.Collapsed;
            StatusEpochIdText.Text = string.Empty;
        }

        ChannelPolicyNotice.Visibility = status.RequiresE2ee
            ? Visibility.Visible
            : Visibility.Collapsed;

        if (!string.IsNullOrWhiteSpace(status.Error))
        {
            StatusErrorTitle.Text = !string.IsNullOrWhiteSpace(status.ErrorCode)
                ? $"E2EE Error ({status.ErrorCode})"
                : "E2EE Error";
            StatusErrorText.Text = E2eeKeyValidator.FormatRedactedError(status.Error, status.ErrorCode);
            StatusErrorBanner.Visibility = Visibility.Visible;
        }
        else
        {
            StatusErrorBanner.Visibility = Visibility.Collapsed;
            StatusErrorText.Text = string.Empty;
        }
    }

    private E2eeMode GetSelectedMode()
    {
        string? tag = (ModeComboBox.SelectedItem as ComboBoxItem)?.Tag as string;
        return E2eeModeExtensions.ParseMode(tag);
    }

    private E2eeKeyInputMode GetSelectedKeyInputMode() =>
        ((KeyInputModeComboBox.SelectedItem as ComboBoxItem)?.Tag as string) switch
        {
            "hex" => E2eeKeyInputMode.RawHex,
            "base64" => E2eeKeyInputMode.RawBase64,
            _ => E2eeKeyInputMode.Passphrase,
        };

    private int GetSelectedKeyIndex()
    {
        double raw = KeyIndexNumberBox.Value;
        return double.IsFinite(raw)
            ? E2eeKeyValidator.ClampKeyIndex((int)Math.Round(raw))
            : 0;
    }

    private void SelectModeComboItem(E2eeMode mode)
    {
        ModeComboBox.SelectedIndex = mode switch
        {
            E2eeMode.SframeSharedKey => 1,
            E2eeMode.SframeRatchet => 2,
            _ => 0,
        };
    }

    private void SelectKeyInputModeComboItem(E2eeKeyInputMode inputMode)
    {
        KeyInputModeComboBox.SelectedIndex = inputMode switch
        {
            E2eeKeyInputMode.RawHex => 1,
            E2eeKeyInputMode.RawBase64 => 2,
            _ => 0,
        };
    }

    private void UpdateSecretInputHintsAndButtons()
    {
        E2eeMode mode = GetSelectedMode();
        E2eeKeyInputMode inputMode = GetSelectedKeyInputMode();
        bool modeEnabled = mode != E2eeMode.None;
        bool hasSecret = !string.IsNullOrWhiteSpace(SecretInputBox.Password);
        bool activeSessionE2ee = _session.E2eeStatus.Enabled;

        KeyInputModeComboBox.IsEnabled = !_isWorking && modeEnabled;
        KeyIndexNumberBox.IsEnabled = !_isWorking && modeEnabled;
        SecretInputBox.IsEnabled = !_isWorking && modeEnabled;
        ModeComboBox.IsEnabled = !_isWorking;

        SecretInputBox.PlaceholderText = inputMode switch
        {
            E2eeKeyInputMode.RawHex => "Raw 256-bit key (64+ hex characters)",
            E2eeKeyInputMode.RawBase64 => "Raw 256-bit key (Base64)",
            _ => "Shared passphrase (min 16 UTF-8 bytes)",
        };

        SecretHintText.Text = !modeEnabled
            ? "Select an SFrame mode to configure encryption, or apply Disabled to clear keys."
            : inputMode == E2eeKeyInputMode.Passphrase
                ? "PBKDF2 derives an SFrame shared key from the passphrase. Never logged or stored on disk."
                : "HKDF expects raw key material (at least 32 bytes for AES-256-GCM). Never logged or stored on disk.";

        ConfigureButton.IsEnabled = !_isWorking;
        RotateButton.IsEnabled = !_isWorking && modeEnabled && activeSessionE2ee && hasSecret;
        GenerateEphemeralButton.IsEnabled = !_isWorking && modeEnabled;
        RatchetButton.IsEnabled = !_isWorking && activeSessionE2ee;
        ClearKeysButton.IsEnabled = !_isWorking;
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

    private void ModeComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        HideValidationError();
        UpdateSecretInputHintsAndButtons();
    }

    private void KeyInputModeComboBox_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        HideValidationError();
        UpdateSecretInputHintsAndButtons();
    }

    private void KeyIndexNumberBox_ValueChanged(NumberBox sender, NumberBoxValueChangedEventArgs args)
    {
        if (_isUpdating)
        {
            return;
        }

        HideValidationError();
    }

    private void SecretInputBox_PasswordChanged(object sender, RoutedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        HideValidationError();
        UpdateSecretInputHintsAndButtons();
    }

    private async void ConfigureButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isWorking || _isClosed)
        {
            return;
        }

        E2eeMode mode = GetSelectedMode();
        if (mode == E2eeMode.None)
        {
            await RunClearKeysAsync();
            return;
        }

        E2eeKeyInputMode inputMode = GetSelectedKeyInputMode();
        int keyIndex = GetSelectedKeyIndex();
        string transientInput = SecretInputBox.Password;
        WipeSecretInput();

        E2eeKeyValidationResult validation = E2eeKeyValidator.TryValidateAndDecode(
            transientInput,
            mode,
            inputMode,
            out byte[] keyBytes);
        transientInput = string.Empty;

        if (!validation.IsValid)
        {
            CryptographicOperations.ZeroMemory(keyBytes);
            ShowValidationError(validation.ErrorMessage ?? "Invalid E2EE key material.");
            return;
        }

        HideValidationError();
        SetWorking(true);
        try
        {
            E2eeStatusSnapshot updated = await _session.ConfigureE2eeAsync(
                keyBytes,
                mode,
                inputMode,
                keyIndex);
            if (!_isClosed)
            {
                ApplyStatus(updated);
            }
        }
        finally
        {
            CryptographicOperations.ZeroMemory(keyBytes);
            SetWorking(false);
        }
    }

    private async void RotateButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isWorking || _isClosed)
        {
            return;
        }

        E2eeMode mode = _session.E2eeStatus.Enabled ? _session.E2eeStatus.Mode : GetSelectedMode();
        E2eeKeyInputMode inputMode = GetSelectedKeyInputMode();
        int keyIndex = GetSelectedKeyIndex();
        string transientInput = SecretInputBox.Password;
        WipeSecretInput();

        E2eeKeyValidationResult validation = E2eeKeyValidator.TryValidateAndDecode(
            transientInput,
            mode,
            inputMode,
            out byte[] keyBytes);
        transientInput = string.Empty;

        if (!validation.IsValid)
        {
            CryptographicOperations.ZeroMemory(keyBytes);
            ShowValidationError(validation.ErrorMessage ?? "Enter a valid key or passphrase before rotating.");
            return;
        }

        HideValidationError();
        SetWorking(true);
        try
        {
            E2eeStatusSnapshot updated = await _session.RotateE2eeKeyAsync(
                keyBytes,
                inputMode,
                keyIndex);
            if (!_isClosed)
            {
                ApplyStatus(updated);
            }
        }
        finally
        {
            CryptographicOperations.ZeroMemory(keyBytes);
            SetWorking(false);
        }
    }

    private async void GenerateEphemeralButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isWorking || _isClosed)
        {
            return;
        }

        WipeSecretInput();
        HideValidationError();

        byte[] ephemeralKey = E2eeKeyValidator.GenerateEphemeralKeyBytes();
        int keyIndex = GetSelectedKeyIndex();

        SetWorking(true);
        try
        {
            E2eeStatusSnapshot updated = await _session.ConfigureE2eeAsync(
                ephemeralKey,
                E2eeMode.SframeRatchet,
                E2eeKeyInputMode.RawHex,
                keyIndex);
            if (!_isClosed)
            {
                _isUpdating = true;
                try
                {
                    SelectModeComboItem(E2eeMode.SframeRatchet);
                    SelectKeyInputModeComboItem(E2eeKeyInputMode.RawHex);
                }
                finally
                {
                    _isUpdating = false;
                }

                ApplyStatus(updated);
            }
        }
        finally
        {
            CryptographicOperations.ZeroMemory(ephemeralKey);
            SetWorking(false);
        }
    }

    private async void RatchetButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isWorking || _isClosed)
        {
            return;
        }

        HideValidationError();
        int keyIndex = GetSelectedKeyIndex();
        SetWorking(true);
        try
        {
            E2eeStatusSnapshot updated = await _session.RatchetE2eeKeyAsync(keyIndex);
            if (!_isClosed)
            {
                ApplyStatus(updated);
            }
        }
        finally
        {
            SetWorking(false);
        }
    }

    private async void ClearKeysButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isWorking || _isClosed)
        {
            return;
        }

        await RunClearKeysAsync();
    }

    private async Task RunClearKeysAsync()
    {
        WipeSecretInput();
        HideValidationError();
        SetWorking(true);
        try
        {
            E2eeStatusSnapshot updated = await _session.ClearE2eeKeysAsync();
            if (!_isClosed)
            {
                ApplyStatus(updated);
            }
        }
        finally
        {
            SetWorking(false);
        }
    }

    private void SetWorking(bool working)
    {
        _isWorking = working;
        if (!_isClosed)
        {
            UpdateSecretInputHintsAndButtons();
        }
    }

    private void OnCloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        WipeSecretInput();
    }

    private void OnDialogClosed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        _isClosed = true;
        _session.PropertyChanged -= OnSessionPropertyChanged;
        WipeSecretInput();
    }

    private void WipeSecretInput()
    {
        _isUpdating = true;
        try
        {
            SecretInputBox.Password = string.Empty;
        }
        finally
        {
            _isUpdating = false;
        }
    }
}
