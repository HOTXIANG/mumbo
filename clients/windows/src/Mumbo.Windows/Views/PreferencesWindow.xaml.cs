using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace Mumbo.Windows.Views;

/// <summary>
/// Standalone WinUI 3 window hosting <see cref="PreferencesView"/> sized to NeoMumble's
/// desktop Preferences proportions (~760×560) with a clean Apple-style title bar.
/// </summary>
public sealed partial class PreferencesWindow : Window
{
    private const int DefaultWidth = 820;
    private const int DefaultHeight = 600;

    public PreferencesWindow(PreferencesTab initialTab = PreferencesTab.Profile)
    {
        InitializeComponent();

        SystemBackdrop = new MicaBackdrop();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarDragArea);

        try
        {
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32(DefaultWidth, DefaultHeight));
        }
        catch
        {
            // Ignore resize failures on headless or constrained environments.
        }

        PreferencesContent.SelectedTabChanged += PreferencesContent_SelectedTabChanged;
        Closed += PreferencesWindow_Closed;
        PreferencesContent.SelectTab(initialTab);
        UpdateTitleForTab(initialTab);
    }

    /// <summary>Gets the hosted <see cref="PreferencesView"/> for wiring session callbacks and events.</summary>
    public PreferencesView View => PreferencesContent;

    private void PreferencesWindow_Closed(object sender, WindowEventArgs args)
    {
        PreferencesContent.SelectedTabChanged -= PreferencesContent_SelectedTabChanged;
        Closed -= PreferencesWindow_Closed;
    }

    private void PreferencesContent_SelectedTabChanged(object? sender, PreferencesTab tab)
    {
        UpdateTitleForTab(tab);
    }

    private void UpdateTitleForTab(PreferencesTab tab)
    {
        string tabName = tab switch
        {
            PreferencesTab.Profile => "Profile",
            PreferencesTab.Audio => "Audio",
            PreferencesTab.Rack => "Audio Rack",
            PreferencesTab.Account => "Account",
            PreferencesTab.Appearance => "Appearance",
            PreferencesTab.Notifications => "Notifications",
            PreferencesTab.Logging => "Logging",
            PreferencesTab.Advanced => "Advanced",
            PreferencesTab.About => "About",
            _ => "Preferences",
        };

        string fullTitle = $"Preferences — {tabName}";
        Title = $"Mumbo {fullTitle}";
        WindowTitleText.Text = fullTitle;
    }
}
