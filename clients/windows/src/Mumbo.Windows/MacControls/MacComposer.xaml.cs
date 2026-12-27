using System.Numerics;
using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Input;
using Mumbo.Core.Models;
using Mumbo.Windows.Theme;
using CoreVirtualKeyStates = global::Windows.UI.Core.CoreVirtualKeyStates;
using VirtualKey = global::Windows.System.VirtualKey;

namespace Mumbo.Windows.MacControls;

/// <summary>
/// macOS-style message composer: a round + button and a capsule that grows to five lines, with the send button
/// inside it. Enter sends, Shift+Enter adds a line, and Enter during input-method composition only confirms the text.
/// </summary>
public sealed partial class MacComposer : UserControl
{
    private const int ProcessKey = 229; // VK_PROCESSKEY: the input method is handling this key.

    private readonly LiquidGlassBrush _plusGlass = new(LiquidGlassSurfaceRole.StaticChrome);
    private readonly LiquidGlassBrush _fieldGlass = new(LiquidGlassSurfaceRole.StaticChrome);
    private bool _isComposing;

    public MacComposer()
    {
        InitializeComponent();
        PlusSurface.Fill = _plusGlass;
        FieldSurface.Fill = _fieldGlass;
        Loaded += (_, _) => UpdateGlass();
        ActualThemeChanged += (_, _) => UpdateGlass();
        Field.Tapped += (_, _) => Input.Focus(FocusState.Pointer);
    }

    /// <summary>Raised with the trimmed text when the user sends a message.</summary>
    public event EventHandler<string>? Submitted;

    public string Text
    {
        get => Input.Text;
        set => Input.Text = value;
    }

    public string Placeholder
    {
        get => Input.PlaceholderText;
        set
        {
            Input.PlaceholderText = value;
            AutomationProperties.SetName(Input, value);
        }
    }

    /// <summary>Menu opened by the + button.</summary>
    public FlyoutBase? PlusMenu
    {
        get => PlusButton.Flyout;
        set => PlusButton.Flyout = value;
    }

    public void FocusInput() => Input.Focus(FocusState.Programmatic);

    private void UpdateGlass()
    {
        _plusGlass.SetTheme(ActualTheme);
        _fieldGlass.SetTheme(ActualTheme);
    }

    private void Submit()
    {
        string text = Input.Text.Replace('\r', '\n').Trim();
        if (text.Length == 0)
        {
            return;
        }

        Input.Text = "";
        Submitted?.Invoke(this, text);
    }

    private void SendButton_Click(object sender, RoutedEventArgs e)
    {
        Submit();
        FocusInput();
    }

    private void Input_FocusChanged(object sender, RoutedEventArgs e) =>
        FocusRing.Visibility = Input.FocusState == FocusState.Unfocused ? Visibility.Collapsed : Visibility.Visible;

    private void Input_TextChanged(object sender, TextChangedEventArgs e)
    {
        bool canSend = !string.IsNullOrWhiteSpace(Input.Text);
        if (canSend == (SendButton.Visibility == Visibility.Visible))
        {
            return;
        }

        SendButton.Visibility = canSend ? Visibility.Visible : Visibility.Collapsed;
        if (canSend)
        {
            SendButton.UpdateLayout();
            MacMotion.Enter(SendButton, MacMotion.SendButton, Vector2.Zero, 0.72f, new Vector2(0.5f, 0.5f));
        }
    }

    private void Input_TextCompositionStarted(TextBox sender, TextCompositionStartedEventArgs args) => _isComposing = true;

    private void Input_TextCompositionEnded(TextBox sender, TextCompositionEndedEventArgs args) => _isComposing = false;

    private void Input_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key != VirtualKey.Enter || _isComposing || (int)e.OriginalKey == ProcessKey)
        {
            return;
        }

        CoreVirtualKeyStates shift = InputKeyboardSource.GetKeyStateForCurrentThread(VirtualKey.Shift);
        if (!shift.HasFlag(CoreVirtualKeyStates.Down))
        {
            e.Handled = true;
            Submit();
        }
    }
}
