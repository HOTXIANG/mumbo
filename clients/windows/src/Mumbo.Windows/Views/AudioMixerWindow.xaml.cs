using Microsoft.UI.Windowing;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Media;

namespace Mumbo.Windows.Views;

/// <summary>
/// Dedicated standalone WinUI 3 window hosting <see cref="AudioMixerView"/>,
/// mirroring the macOS standalone Audio Plugin Mixer window (840×580 default, 760×500 min).
/// </summary>
public sealed partial class AudioMixerWindow : Window
{
    private const int DefaultWidth = 840;
    private const int DefaultHeight = 580;
    private const int MinWidth = 760;
    private const int MinHeight = 500;

    private bool _isEnforcingMinSize;
    private bool _isClosed;

    public AudioMixerWindow()
    {
        InitializeComponent();

        SystemBackdrop = new MicaBackdrop();
        ExtendsContentIntoTitleBar = true;
        SetTitleBar(TitleBarDragArea);

        try
        {
            AppWindow.Resize(new global::Windows.Graphics.SizeInt32(DefaultWidth, DefaultHeight));
            AppWindow.Changed += AudioMixerAppWindow_Changed;
        }
        catch
        {
            // Ignore resize failures on headless or constrained environments.
        }

        Closed += AudioMixerWindow_Closed;
    }

    /// <summary>Gets the hosted <see cref="AudioMixerView"/> for wiring session callbacks and live levels.</summary>
    public AudioMixerView View => MixerContent;

    private void AudioMixerAppWindow_Changed(AppWindow sender, AppWindowChangedEventArgs args)
    {
        if (_isClosed || _isEnforcingMinSize || !args.DidSizeChange)
        {
            return;
        }

        global::Windows.Graphics.SizeInt32 size = sender.Size;
        if (size.Width >= MinWidth && size.Height >= MinHeight)
        {
            return;
        }

        _isEnforcingMinSize = true;
        try
        {
            sender.Resize(new global::Windows.Graphics.SizeInt32(
                Math.Max(size.Width, MinWidth),
                Math.Max(size.Height, MinHeight)));
        }
        catch
        {
            // Ignore resize errors on constrained hosts.
        }
        finally
        {
            _isEnforcingMinSize = false;
        }
    }

    private void AudioMixerWindow_Closed(object sender, WindowEventArgs args)
    {
        _isClosed = true;
        try
        {
            AppWindow.Changed -= AudioMixerAppWindow_Changed;
        }
        catch
        {
            // Ignore AppWindow teardown errors during close.
        }

        Closed -= AudioMixerWindow_Closed;
    }
}
