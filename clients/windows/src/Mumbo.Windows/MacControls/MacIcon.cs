using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation.Peers;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Data;
using Microsoft.UI.Xaml.Markup;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Shapes;
using Path = Microsoft.UI.Xaml.Shapes.Path;

namespace Mumbo.Windows.MacControls;

/// <summary>Draws one theme icon (<c>MacIcon*</c> path data) in the control's foreground color.</summary>
public sealed partial class MacIcon : UserControl
{
    public static readonly DependencyProperty DataProperty = DependencyProperty.Register(
        nameof(Data), typeof(string), typeof(MacIcon), new PropertyMetadata(null, (d, _) => ((MacIcon)d).UpdatePath()));

    private readonly Path _path = new();

    public MacIcon()
    {
        var canvas = new Canvas { Width = 256, Height = 256 };
        canvas.Children.Add(_path);
        _path.SetBinding(Shape.FillProperty, new Binding { Source = this, Path = new PropertyPath(nameof(Foreground)) });
        Content = new Viewbox { Child = canvas };
        IsTabStop = false;
        IsHitTestVisible = false;
        AutomationProperties.SetAccessibilityView(this, AccessibilityView.Raw);
    }

    public string? Data
    {
        get => (string?)GetValue(DataProperty);
        set => SetValue(DataProperty, value);
    }

    private void UpdatePath() =>
        _path.Data = string.IsNullOrEmpty(Data) ? null : (Geometry)XamlBindingHelper.ConvertValue(typeof(Geometry), Data);
}
