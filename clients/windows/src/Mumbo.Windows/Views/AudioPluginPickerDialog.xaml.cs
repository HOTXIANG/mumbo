using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Views;

/// <summary>
/// Modal dialog for selecting a built-in Audio DSP plugin to append to the rack chain.
/// </summary>
public sealed partial class AudioPluginPickerDialog : ContentDialog
{
    private readonly List<AudioPluginKind> _filteredKinds = [];
    private bool _isUpdating = true;

    public AudioPluginPickerDialog()
    {
        InitializeComponent();
        PopulateList(string.Empty);
        _isUpdating = false;
    }

    /// <summary>The selected built-in plugin kind when the user confirms.</summary>
    public AudioPluginKind? SelectedKind { get; private set; }

    private void SearchTextBox_TextChanged(object sender, TextChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        PopulateList(SearchTextBox.Text ?? string.Empty);
    }

    private void PluginListView_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        IsPrimaryButtonEnabled = PluginListView.SelectedIndex >= 0
            && PluginListView.SelectedIndex < _filteredKinds.Count;
    }

    private void PluginListView_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        int index = PluginListView.SelectedIndex;
        if (index >= 0 && index < _filteredKinds.Count)
        {
            SelectedKind = _filteredKinds[index];
            Hide();
        }
    }

    private void OnPrimaryButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        int index = PluginListView.SelectedIndex;
        SelectedKind = (index >= 0 && index < _filteredKinds.Count)
            ? _filteredKinds[index]
            : null;
    }

    private void OnCloseButtonClick(ContentDialog sender, ContentDialogButtonClickEventArgs args)
    {
        SelectedKind = null;
    }

    private void PopulateList(string query)
    {
        string trimmed = query.Trim();
        _filteredKinds.Clear();
        PluginListView.Items.Clear();

        foreach (AudioPluginKind kind in AudioPluginCatalog.AllKinds)
        {
            string name = AudioPluginCatalog.DisplayName(kind);
            string category = AudioPluginCatalog.CategoryName(kind);
            string description = AudioPluginCatalog.Description(kind);

            if (trimmed.Length > 0
                && !name.Contains(trimmed, StringComparison.OrdinalIgnoreCase)
                && !category.Contains(trimmed, StringComparison.OrdinalIgnoreCase)
                && !description.Contains(trimmed, StringComparison.OrdinalIgnoreCase))
            {
                continue;
            }

            _filteredKinds.Add(kind);
            PluginListView.Items.Add(CreatePluginListItem(kind, name, category, description));
        }

        bool hasItems = _filteredKinds.Count > 0;
        EmptyStateText.Visibility = hasItems ? Visibility.Collapsed : Visibility.Visible;
        PluginListView.Visibility = hasItems ? Visibility.Visible : Visibility.Collapsed;

        bool prev = _isUpdating;
        _isUpdating = true;
        try
        {
            PluginListView.SelectedIndex = hasItems ? 0 : -1;
            IsPrimaryButtonEnabled = hasItems;
        }
        finally
        {
            _isUpdating = prev;
        }
    }

    private static ListViewItem CreatePluginListItem(
        AudioPluginKind kind,
        string name,
        string category,
        string description)
    {
        var iconBorder = new Border
        {
            Width = 38,
            Height = 38,
            CornerRadius = new CornerRadius(10),
            Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x28, 0x0A, 0x84, 0xFF)),
            BorderBrush = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x55, 0x0A, 0x84, 0xFF)),
            BorderThickness = new Thickness(1),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new FontIcon
            {
                Glyph = AudioPluginCatalog.Glyph(kind),
                FontSize = 16,
                Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF)),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };

        var titleRow = new StackPanel
        {
            Orientation = Orientation.Horizontal,
            Spacing = 8,
            VerticalAlignment = VerticalAlignment.Center,
        };
        titleRow.Children.Add(new TextBlock
        {
            Text = name,
            FontSize = 13,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
        });
        titleRow.Children.Add(new Border
        {
            CornerRadius = new CornerRadius(4),
            Padding = new Thickness(6, 1, 6, 1),
            Background = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0x22, 0x5E, 0x5C, 0xE6)),
            VerticalAlignment = VerticalAlignment.Center,
            Child = new TextBlock
            {
                Text = category,
                FontSize = 10,
                FontWeight = FontWeights.SemiBold,
                Foreground = new SolidColorBrush(global::Windows.UI.Color.FromArgb(0xFF, 0x5E, 0x5C, 0xE6)),
            },
        });

        var textStack = new StackPanel
        {
            Spacing = 2,
            VerticalAlignment = VerticalAlignment.Center,
        };
        textStack.Children.Add(titleRow);
        textStack.Children.Add(new TextBlock
        {
            Text = description,
            FontSize = 11,
            TextWrapping = TextWrapping.Wrap,
            Opacity = 0.78,
        });

        var grid = new Grid
        {
            ColumnSpacing = 12,
            Padding = new Thickness(2, 6, 2, 6),
        };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = new GridLength(1, GridUnitType.Star) });
        Grid.SetColumn(iconBorder, 0);
        Grid.SetColumn(textStack, 1);
        grid.Children.Add(iconBorder);
        grid.Children.Add(textStack);

        return new ListViewItem
        {
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            Tag = kind,
            Content = grid,
        };
    }
}
