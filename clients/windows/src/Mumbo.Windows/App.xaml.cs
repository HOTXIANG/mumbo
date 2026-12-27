using System.Globalization;
using System.IO;
using Microsoft.UI.Xaml;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows;

/// <summary>
/// Application entry point for the native Mumbo WinUI 3 client.
/// </summary>
public partial class App : Application
{
    private readonly WindowsAudioDeviceService _audioDeviceService;
    private Window? _mainWindow;

    public App()
    {
        InitializeComponent();
        UnhandledException += OnAppUnhandledException;
        _audioDeviceService = CreateAudioDeviceService();
        Session = new MumboSessionStore(
            transport: NativeVoiceTransport.CreateDefault(),
            bookmarkStore: new JsonBookmarkStore(),
            audioDevicePreferenceStore: new JsonAudioDevicePreferenceStore(),
            audioDeviceEnumerator: _audioDeviceService,
            socialListStore: new JsonSocialListStore());
    }

    private static void OnAppUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        try
        {
            string logDir = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Mumbo",
                "logs");
            Directory.CreateDirectory(logDir);
            string logPath = Path.Combine(logDir, "crash.log");
            string entry = string.Create(
                CultureInfo.InvariantCulture,
                $"[{DateTimeOffset.UtcNow:O}] UnhandledException: {e.Message}{Environment.NewLine}{e.Exception}{Environment.NewLine}{Environment.NewLine}");
            File.AppendAllText(logPath, entry);
        }
        catch
        {
            // Never throw while logging a crash.
        }
    }

    public MumboSessionStore Session { get; }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
#if MAC_GALLERY
        _mainWindow = new MacControls.Gallery.MacGalleryWindow();
#else
        _mainWindow = new MainWindow(Session, _audioDeviceService);
#endif
        _mainWindow.Activate();
#if VISUAL_REVIEW
        ((MainWindow)_mainWindow).RunVisualReview();
#endif
    }

    private static WindowsAudioDeviceService CreateAudioDeviceService()
    {
        var service = new WindowsAudioDeviceService(autoStartWatching: false);
        try
        {
            service.StartWatching();
        }
        catch
        {
            // Headless hosts or disabled Windows Audio service may not support DeviceWatcher.
        }

        return service;
    }
}
