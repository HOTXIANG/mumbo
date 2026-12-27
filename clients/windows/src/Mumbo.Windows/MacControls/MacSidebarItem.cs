using System.ComponentModel;
using System.Runtime.CompilerServices;

namespace Mumbo.Windows.MacControls;

/// <summary>A channel or a person in <see cref="MacSidebar"/>.</summary>
public sealed partial class MacSidebarItem : INotifyPropertyChanged
{
    private bool _isActive;
    private bool _isTalking;
    private bool _isExpanded = true;
    private int _unreadCount;
    private string? _occupancy;

    public event PropertyChangedEventHandler? PropertyChanged;

    public required string Title { get; init; }

    public bool IsPerson { get; init; }

    public IReadOnlyList<MacSidebarItem> Children { get; init; } = [];

    /// <summary>Whether this row is a channel that contains other channels and can be collapsed.</summary>
    public bool CanCollapse => Children.Any(c => !c.IsPerson);

    /// <summary>The voice channel the user is in.</summary>
    public bool IsActive { get => _isActive; set => Set(ref _isActive, value); }

    public bool IsTalking { get => _isTalking; set => Set(ref _isTalking, value); }

    public bool IsExpanded { get => _isExpanded; set => Set(ref _isExpanded, value); }

    public int UnreadCount { get => _unreadCount; set => Set(ref _unreadCount, value); }

    /// <summary>Text such as "2/8".</summary>
    public string? Occupancy { get => _occupancy; set => Set(ref _occupancy, value); }

    internal int Depth { get; set; }

    private void Set<T>(ref T field, T value, [CallerMemberName] string? name = null)
    {
        if (!EqualityComparer<T>.Default.Equals(field, value))
        {
            field = value;
            PropertyChanged?.Invoke(this, new PropertyChangedEventArgs(name));
        }
    }
}
