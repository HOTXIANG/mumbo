using System.Collections.ObjectModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using VirtualKey = global::Windows.System.VirtualKey;

namespace Mumbo.Windows.MacControls;

/// <summary>
/// macOS-style channel sidebar. It is a native <see cref="ListView"/> underneath, so arrow keys, type-to-find and
/// screen readers work as usual. Left and Right collapse and expand a channel.
/// </summary>
public sealed partial class MacSidebar : UserControl
{
    private readonly ObservableCollection<MacSidebarItem> _rows = [];
    private IReadOnlyList<MacSidebarItem> _items = [];

    public MacSidebar()
    {
        InitializeComponent();
        List.ItemsSource = _rows;
    }

    public event EventHandler<MacSidebarItem>? SelectionChanged;

    public IReadOnlyList<MacSidebarItem> Items
    {
        get => _items;
        set
        {
            _items = value;
            _rows.Clear();
            foreach (MacSidebarItem item in value)
            {
                InsertBranch(item, depth: 0, _rows.Count);
            }
        }
    }

    public MacSidebarItem? SelectedItem
    {
        get => List.SelectedItem as MacSidebarItem;
        set => List.SelectedItem = value;
    }

    public void Toggle(MacSidebarItem item)
    {
        int index = _rows.IndexOf(item);
        if (index < 0 || !item.CanCollapse)
        {
            return;
        }

        item.IsExpanded = !item.IsExpanded;
        if (item.IsExpanded)
        {
            int next = index + 1;
            foreach (MacSidebarItem child in item.Children)
            {
                next = InsertBranch(child, item.Depth + 1, next);
            }
        }
        else
        {
            while (index + 1 < _rows.Count && _rows[index + 1].Depth > item.Depth)
            {
                _rows.RemoveAt(index + 1);
            }
        }

        if (List.ContainerFromItem(item) is ListViewItem container)
        {
            Describe(container, item);
        }
    }

    private int InsertBranch(MacSidebarItem item, int depth, int index)
    {
        item.Depth = depth;
        _rows.Insert(index++, item);
        if (item.IsExpanded || !item.CanCollapse)
        {
            foreach (MacSidebarItem child in item.Children)
            {
                index = InsertBranch(child, child.IsPerson ? depth : depth + 1, index);
            }
        }

        return index;
    }

    private void List_ContainerContentChanging(ListViewBase sender, ContainerContentChangingEventArgs args)
    {
        if (args.ItemContainer.ContentTemplateRoot is not MacSidebarRow row || args.Item is not MacSidebarItem item)
        {
            return;
        }

        row.ToggleRequested -= Row_ToggleRequested;
        if (args.InRecycleQueue)
        {
            return;
        }

        row.ToggleRequested += Row_ToggleRequested;
        row.IsSelected = args.ItemContainer.IsSelected;

        // 3 between a channel and its people, 6 between channels.
        args.ItemContainer.Margin = new Thickness(0, args.ItemIndex == 0 ? 0 : item.IsPerson ? 3 : 6, 0, 0);
        Describe(args.ItemContainer, item);
    }

    private static void Describe(DependencyObject container, MacSidebarItem item)
    {
        string name = item.Title;
        if (item.UnreadCount > 0)
        {
            name += $", {item.UnreadCount} unread";
        }

        if (!string.IsNullOrEmpty(item.Occupancy))
        {
            name += $", {item.Occupancy} people";
        }

        AutomationProperties.SetName(container, name);
        AutomationProperties.SetItemStatus(container, item switch
        {
            { IsActive: true } => "Connected",
            { CanCollapse: true, IsExpanded: false } => "Collapsed",
            { IsTalking: true } => "Talking",
            _ => "",
        });
    }

    private void Row_ToggleRequested(object? sender, MacSidebarItem item) => Toggle(item);

    private void List_SelectionChanged(object sender, SelectionChangedEventArgs e)
    {
        foreach (object item in e.RemovedItems)
        {
            SetSelected(item, false);
        }

        foreach (object item in e.AddedItems)
        {
            SetSelected(item, true);
            SelectionChanged?.Invoke(this, (MacSidebarItem)item);
        }
    }

    private void SetSelected(object item, bool selected)
    {
        if ((List.ContainerFromItem(item) as ListViewItem)?.ContentTemplateRoot is MacSidebarRow row)
        {
            row.IsSelected = selected;
        }
    }

    private void List_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        if (e.Key is not (VirtualKey.Left or VirtualKey.Right)
            || SelectedItem is not { CanCollapse: true } item
            || item.IsExpanded == (e.Key == VirtualKey.Right))
        {
            return;
        }

        Toggle(item);
        e.Handled = true;
    }
}
