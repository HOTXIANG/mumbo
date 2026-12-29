using System.Globalization;
using System.IO;
using Microsoft.UI.Xaml;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows;

/// <summary>
/// Application entry point for the native Mumbo WinUI 3 client.
/// </summary>
public partial class App : Application
{
    private readonly WindowsAudioDeviceService _audioDeviceService;
    private readonly SystemNotificationService _notifications = new();
    private MainWindow? _mainWindow;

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
            socialListStore: new JsonSocialListStore(),
            authCredentialStore: new WindowsAuthCredentialStore());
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
        _notifications.Clicked += Notifications_Clicked;
        _notifications.Register();

        _mainWindow = new MainWindow(Session, _audioDeviceService);
        _mainWindow.Closed += MainWindow_Closed;
        Session.MessageAlertRaised += Session_MessageAlertRaised;
        _mainWindow.Activate();
#if VISUAL_REVIEW
        _mainWindow.RunVisualReview();
#endif
    }

    private void Session_MessageAlertRaised(object? sender, MessageAlert alert) => _notifications.Show(alert);

    private void Notifications_Clicked(object? sender, MessageAlertTarget target)
    {
        if (_mainWindow is { } window)
        {
            window.DispatcherQueue.TryEnqueue(() => window.OpenMessageAlert(target));
        }
    }

    private void MainWindow_Closed(object sender, WindowEventArgs args)
    {
        Session.MessageAlertRaised -= Session_MessageAlertRaised;
        _notifications.Clicked -= Notifications_Clicked;
        _notifications.Dispose();
        _mainWindow = null;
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
