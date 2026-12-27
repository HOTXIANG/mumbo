using System.ComponentModel;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;

namespace Mumbo.Windows.MacControls;

/// <summary>Draws one <see cref="MacSidebarItem"/>. <see cref="MacSidebar"/> owns selection and keyboard handling.</summary>
public sealed partial class MacSidebarRow : UserControl
{
    private const double IndentUnit = 12;

    private MacSidebarItem? _item;
    private bool _isSelected;
    private bool _isPointerOver;

    public MacSidebarRow()
    {
        InitializeComponent();
        DataContextChanged += (_, args) => Attach(args.NewValue as MacSidebarItem);
        Unloaded += (_, _) => Attach(null);
        Loaded += (_, _) => Attach(DataContext as MacSidebarItem);
    }

    internal event EventHandler<MacSidebarItem>? ToggleRequested;

    internal bool IsSelected
    {
        get => _isSelected;
        set
        {
            _isSelected = value;
            UpdateState();
        }
    }

    protected override void OnPointerEntered(PointerRoutedEventArgs e)
    {
        base.OnPointerEntered(e);
        _isPointerOver = true;
        UpdateState();
    }

    protected override void OnPointerExited(PointerRoutedEventArgs e)
    {
        base.OnPointerExited(e);
        _isPointerOver = false;
        UpdateState();
    }

    private void Attach(MacSidebarItem? item)
    {
        if (ReferenceEquals(_item, item))
        {
            return;
        }

        if (_item is not null)
        {
            _item.PropertyChanged -= OnItemChanged;
        }

        _item = item;
        if (item is not null)
        {
            item.PropertyChanged += OnItemChanged;
            Update();
        }
    }

    private void OnItemChanged(object? sender, PropertyChangedEventArgs e) => Update();

    private void Update()
    {
        if (_item is null)
        {
            return;
        }

        Root.Height = (double)Application.Current.Resources[_item.IsPerson ? "MacPersonRowHeight" : "MacRowHeight"];
        IndentColumn.Width = new GridLength((_item.Depth * IndentUnit) + (_item.IsPerson ? 2 : 0));
        IconColumn.Width = new GridLength(_item.IsPerson ? 24 : 16);
        LeadingIcon.Data = (string)Application.Current.Resources[_item.IsPerson ? "MacIconPerson" : "MacIconHash"];
        TitleText.Text = _item.Title;
        ChevronButton.Visibility = _item.CanCollapse ? Visibility.Visible : Visibility.Collapsed;
        ChevronRotation.Angle = _item.IsExpanded ? 90 : 0;

        Badge.Visibility = _item.UnreadCount > 0 ? Visibility.Visible : Visibility.Collapsed;
        BadgeText.Text = _item.UnreadCount > 99 ? "99+" : _item.UnreadCount.ToString(System.Globalization.CultureInfo.CurrentCulture);
        Badge.Padding = _item.UnreadCount < 10 ? default : new Thickness(5, 0, 5, 0);

        Occupancy.Visibility = string.IsNullOrEmpty(_item.Occupancy) ? Visibility.Collapsed : Visibility.Visible;
        OccupancyText.Text = _item.Occupancy ?? "";
        UpdateState();
    }

    private void UpdateState()
    {
        string state = _item switch
        {
            null => "Resting",
            { IsPerson: true, IsTalking: true } => "PersonTalking",
            { IsPerson: true } => _isPointerOver || _isSelected ? "PersonHover" : "Person",
            { IsActive: true } => "Active",
            _ => _isSelected ? "Chosen" : _isPointerOver ? "Hover" : "Resting",
        };
        VisualStateManager.GoToState(this, state, useTransitions: false);
    }

    private void ChevronButton_Click(object sender, RoutedEventArgs e)
    {
        if (_item is not null)
        {
            ToggleRequested?.Invoke(this, _item);
        }
    }
}
