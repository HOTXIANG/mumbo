using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;

namespace Mumbo.Windows.MacControls.Gallery;

/// <summary>The macOS server list drawn with the sample controls. Only the look is real; the data is fixed.</summary>
public sealed partial class MacServersPage : UserControl
{
    public MacServersPage()
    {
        InitializeComponent();
        MainNav.SelectedIndex = 0;
    }

    internal event EventHandler? ServerOpened;

    internal bool IsSidebarOpen
    {
        set => SidebarPane.Visibility = value ? Visibility.Visible : Visibility.Collapsed;
    }

    private void Nav_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        // The two lists act as one: choosing a row in one clears the other.
        if (e.AddedItems.Count > 0)
        {
            (ReferenceEquals(sender, MainNav) ? SetupNav : MainNav).SelectedIndex = -1;
        }
    }

    private void Card_Click(object sender, RoutedEventArgs e) => ServerOpened?.Invoke(this, EventArgs.Empty);
}
