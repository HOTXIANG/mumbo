using Microsoft.Windows.AppNotifications;
using Microsoft.Windows.AppNotifications.Builder;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Services;

/// <summary>
/// Shows Windows notifications for mentions and direct messages. The app is unpackaged, so it has to
/// register with <see cref="AppNotificationManager"/> on start and unregister on exit. When Windows
/// cannot show notifications, for example in an elevated process, every call does nothing.
/// </summary>
public sealed class SystemNotificationService : IDisposable
{
    private AppNotificationManager? _manager;

    /// <summary>Raised on a background thread when the user clicks a notification.</summary>
    public event EventHandler<MessageAlertTarget>? Clicked;

    public void Register()
    {
        if (_manager is not null)
        {
            return;
        }

        try
        {
            if (!AppNotificationManager.IsSupported())
            {
                return;
            }

            // Subscribe first: otherwise a click starts a second process.
            AppNotificationManager manager = AppNotificationManager.Default;
            manager.NotificationInvoked += OnNotificationInvoked;
            try
            {
                manager.Register();
            }
            catch
            {
                manager.NotificationInvoked -= OnNotificationInvoked;
                throw;
            }

            _manager = manager;
        }
        catch
        {
            // Notifications are optional; the in-app banner still appears.
        }
    }

    public void Show(MessageAlert alert)
    {
        ArgumentNullException.ThrowIfNull(alert);
        if (_manager is null)
        {
            return;
        }

        try
        {
            var builder = new AppNotificationBuilder();
            foreach ((string key, string value) in alert.Target.ToArguments())
            {
                builder.AddArgument(key, value);
            }

            _manager.Show(builder.AddText(alert.Title).AddText(alert.Body).BuildNotification());
        }
        catch
        {
            // Windows refused the notification. The exception could quote the message, so do not log it.
        }
    }

    public void Dispose()
    {
        AppNotificationManager? manager = _manager;
        _manager = null;
        if (manager is null)
        {
            return;
        }

        manager.NotificationInvoked -= OnNotificationInvoked;
        try
        {
            manager.Unregister();
        }
        catch
        {
            // Ignore teardown errors during shutdown.
        }
    }

    private void OnNotificationInvoked(AppNotificationManager sender, AppNotificationActivatedEventArgs args)
    {
        if (MessageAlertTarget.FromArguments(args.Arguments) is { } target)
        {
            Clicked?.Invoke(this, target);
        }
    }
}
