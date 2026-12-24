using Microsoft.UI.Xaml;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows;

/// <summary>
/// Application entry point for the native Mumbo WinUI 3 client.
/// </summary>
public partial class App : Application
{
    private Window? _mainWindow;

    public App()
    {
        InitializeComponent();
        Session = new MumboSessionStore(
            transport: NativeVoiceTransport.CreateDefault(),
            bookmarkStore: new JsonBookmarkStore(),
            audioDevicePreferenceStore: new JsonAudioDevicePreferenceStore());
    }

    public MumboSessionStore Session { get; }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        _mainWindow = new MainWindow(Session);
        _mainWindow.Activate();
    }
}
