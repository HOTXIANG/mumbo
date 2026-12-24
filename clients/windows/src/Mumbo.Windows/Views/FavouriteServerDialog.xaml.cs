using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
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

    private readonly ServerBookmark? _existingBookmark;

    public FavouriteServerDialog()
        : this(existingBookmark: null, defaultChannel: null)
    {
    }

    public FavouriteServerDialog(ServerBookmark? existingBookmark, string? defaultChannel = null)
    {
        _existingBookmark = existingBookmark;
        InitializeComponent();

        bool isEditMode = existingBookmark is not null;
        Title = isEditMode ? "Edit Favourite" : "New Favourite";
        PrimaryButtonText = isEditMode ? "Save" : "Add";

        if (existingBookmark is not null)
        {
            DisplayNameBox.Text = existingBookmark.Name;
            ServerUrlBox.Text = existingBookmark.BaseUrl;
            UsernameBox.Text = !string.IsNullOrWhiteSpace(existingBookmark.DisplayName)
                ? existingBookmark.DisplayName
                : existingBookmark.Identity;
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
    }

    /// <summary>
    /// Populated when the user confirms the dialog with valid inputs.
    /// </summary>
    public FavouriteServerResult? Result { get; private set; }

    /// <summary>
    /// Convenience shortcut to <see cref="FavouriteServerResult.Bookmark"/>.
    /// </summary>
    public ServerBookmark? ResultBookmark => Result?.Bookmark;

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

    private void OnInputTextChanged(object sender, TextChangedEventArgs e)
    {
        if (ErrorBanner.Visibility == Visibility.Visible)
        {
            HideError();
        }
    }

    private void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        if (!TryValidateServerUrl(ServerUrlBox.Text, out string normalizedUrl, out string? urlError))
        {
            ShowError(urlError ?? "Invalid server URL.");
            args.Cancel = true;
            return;
        }

        string rawUsername = UsernameBox.Text.Trim();
        string effectiveDisplayName = string.IsNullOrWhiteSpace(rawUsername)
            ? Environment.UserName
            : rawUsername;

        string effectiveIdentity = _existingBookmark is not null &&
                                   string.Equals(_existingBookmark.DisplayName, effectiveDisplayName, StringComparison.Ordinal) &&
                                   !string.IsNullOrWhiteSpace(_existingBookmark.Identity)
            ? _existingBookmark.Identity
            : BuildIdentitySlug(effectiveDisplayName);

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

        var bookmark = new ServerBookmark(
            Id: bookmarkId,
            Name: effectiveServerName,
            BaseUrl: normalizedUrl,
            Identity: effectiveIdentity,
            DisplayName: effectiveDisplayName);

        Result = new FavouriteServerResult(bookmark, defaultChannel);
        HideError();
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
