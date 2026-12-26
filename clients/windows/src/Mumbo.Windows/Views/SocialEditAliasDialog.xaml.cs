using System.Globalization;
using Microsoft.UI.Xaml.Controls;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Views;

/// <summary>
/// Modal dialog for editing a user's local alias and private note.
/// All values are stored strictly on-device and are never transmitted to the server.
/// </summary>
public sealed partial class SocialEditAliasDialog : ContentDialog
{
    private bool _isUpdating = true;
    private readonly bool _hadExistingValues;

    public SocialEditAliasDialog(
        string userIdentity,
        string? displayName,
        string? currentAlias = null,
        string? currentNote = null)
    {
        InitializeComponent();

        string safeId = SocialEntry.NormalizeUserId(userIdentity) ?? string.Empty;
        string safeDisplay = SocialEntry.NormalizeDisplayName(displayName) ?? safeId;
        string normalizedAlias = SocialEntry.NormalizeAlias(currentAlias) ?? string.Empty;
        string normalizedNote = SocialEntry.NormalizeNote(currentNote) ?? string.Empty;

        _hadExistingValues = normalizedAlias.Length > 0 || normalizedNote.Length > 0;

        UserDisplayNameText.Text = string.IsNullOrEmpty(safeDisplay) ? "Unknown User" : safeDisplay;
        UserIdentityText.Text = safeId;
        UserIdentityText.Visibility = string.IsNullOrEmpty(safeId) || string.Equals(safeId, safeDisplay, StringComparison.Ordinal)
            ? Microsoft.UI.Xaml.Visibility.Collapsed
            : Microsoft.UI.Xaml.Visibility.Visible;

        AliasTextBox.Text = normalizedAlias;
        NoteTextBox.Text = normalizedNote;
        UpdateCountersAndButtons();

        _isUpdating = false;
    }

    /// <summary>Whether the user clicked Save.</summary>
    public bool ShouldSave { get; private set; }

    /// <summary>Whether the user clicked Clear to wipe both alias and note.</summary>
    public bool ShouldClear { get; private set; }

    /// <summary>Normalized alias value captured on Save (<see langword="null"/> means clear).</summary>
    public string? ResultAlias { get; private set; }

    /// <summary>Normalized note value captured on Save (<see langword="null"/> means clear).</summary>
    public string? ResultNote { get; private set; }

    private void InputField_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        UpdateCountersAndButtons();
    }

    private void UpdateCountersAndButtons()
    {
        int aliasLen = Math.Min(AliasTextBox.Text?.Length ?? 0, SocialEntry.MaxAliasLength);
        int noteLen = Math.Min(NoteTextBox.Text?.Length ?? 0, SocialEntry.MaxNoteLength);

        AliasCounterText.Text = string.Create(
            CultureInfo.InvariantCulture,
            $"{aliasLen}/{SocialEntry.MaxAliasLength}");
        NoteCounterText.Text = string.Create(
            CultureInfo.InvariantCulture,
            $"{noteLen}/{SocialEntry.MaxNoteLength}");

        bool hasAnyInput = !string.IsNullOrWhiteSpace(AliasTextBox.Text)
            || !string.IsNullOrWhiteSpace(NoteTextBox.Text);
        IsSecondaryButtonEnabled = _hadExistingValues || hasAnyInput;
    }

    private void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        ShouldSave = true;
        ShouldClear = false;
        ResultAlias = SocialEntry.NormalizeAlias(AliasTextBox.Text);
        ResultNote = SocialEntry.NormalizeNote(NoteTextBox.Text);
    }

    private void OnSecondaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        ShouldSave = false;
        ShouldClear = true;
        ResultAlias = null;
        ResultNote = null;
    }

    private void OnCloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        ShouldSave = false;
        ShouldClear = false;
        ResultAlias = null;
        ResultNote = null;
    }
}
