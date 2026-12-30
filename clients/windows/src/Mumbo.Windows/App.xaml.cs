using System.Threading;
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
    private static int _crashLoggingInProgress;
    private static int _hadFatalUnhandledException;
    private readonly WindowsAudioDeviceService _audioDeviceService;
    private readonly SystemNotificationService _notifications = new();
    private readonly StartupCrashGuard _crashGuard = new();
    private StartupCrashGuardSnapshot _initialCrashGuardSnapshot;
    private bool _globalCrashHooksRegistered;
    private MainWindow? _mainWindow;

    public App()
    {
        InitializeComponent();
        UnhandledException += OnAppUnhandledException;
        AppDomain.CurrentDomain.UnhandledException += OnDomainUnhandledException;
        TaskScheduler.UnobservedTaskException += OnUnobservedTaskException;
        _globalCrashHooksRegistered = true;

        _initialCrashGuardSnapshot = _crashGuard.RecordLaunch();
        _audioDeviceService = CreateAudioDeviceService();
        Session = new MumboSessionStore(
            transport: NativeVoiceTransport.CreateDefault(),
            bookmarkStore: new JsonBookmarkStore(),
            audioDevicePreferenceStore: new JsonAudioDevicePreferenceStore(),
            audioDeviceEnumerator: _audioDeviceService,
            socialListStore: new JsonSocialListStore(),
            authCredentialStore: new WindowsAuthCredentialStore());
    }

    public static bool HadFatalUnhandledException => Volatile.Read(ref _hadFatalUnhandledException) != 0;

    public MumboSessionStore Session { get; }

    public StartupCrashGuard CrashGuard => _crashGuard;

    public StartupCrashGuardSnapshot InitialCrashGuardSnapshot => _initialCrashGuardSnapshot;

    private static void OnAppUnhandledException(object sender, Microsoft.UI.Xaml.UnhandledExceptionEventArgs e)
    {
        Interlocked.Exchange(ref _hadFatalUnhandledException, 1);
        LogCrashWithReentrancyGuard("XamlUnhandledException", e.Exception, e.Message);
    }

    private static void OnDomainUnhandledException(object sender, System.UnhandledExceptionEventArgs e)
    {
        if (e.IsTerminating)
        {
            Interlocked.Exchange(ref _hadFatalUnhandledException, 1);
        }

        LogCrashWithReentrancyGuard(
            "AppDomainUnhandledException",
            e.ExceptionObject as Exception,
            e.ExceptionObject?.ToString());
    }

    private static void OnUnobservedTaskException(object? sender, UnobservedTaskExceptionEventArgs e)
    {
        LogCrashWithReentrancyGuard("UnobservedTaskException", e.Exception, e.Exception?.Message);
    }

    private static void LogCrashWithReentrancyGuard(string source, Exception? exception, string? fallbackMessage)
    {
        if (Interlocked.Exchange(ref _crashLoggingInProgress, 1) != 0)
        {
            return;
        }

        try
        {
            CrashLogWriter.Shared.TryWriteException(source, exception, fallbackMessage);
        }
        catch
        {
            // Never throw while logging a crash.
        }
        finally
        {
            Volatile.Write(ref _crashLoggingInProgress, 0);
        }
    }

    private void UnregisterGlobalCrashHooks()
    {
        if (!_globalCrashHooksRegistered)
        {
            return;
        }

        _globalCrashHooksRegistered = false;
        UnhandledException -= OnAppUnhandledException;
        AppDomain.CurrentDomain.UnhandledException -= OnDomainUnhandledException;
        TaskScheduler.UnobservedTaskException -= OnUnobservedTaskException;
    }

    protected override void OnLaunched(LaunchActivatedEventArgs args)
    {
        _notifications.Clicked += Notifications_Clicked;
        _notifications.Register();

        _mainWindow = new MainWindow(Session, _audioDeviceService, audioRackStore: null, _crashGuard, _initialCrashGuardSnapshot);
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
        if (!HadFatalUnhandledException)
        {
            _crashGuard.RecordCleanTermination();
        }

        Session.MessageAlertRaised -= Session_MessageAlertRaised;
        _notifications.Clicked -= Notifications_Clicked;
        _notifications.Dispose();
        UnregisterGlobalCrashHooks();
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
