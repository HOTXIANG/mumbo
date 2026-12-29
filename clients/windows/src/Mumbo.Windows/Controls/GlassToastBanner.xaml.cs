using Microsoft.UI.Dispatching;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Mumbo.Core.Models;
using Mumbo.Windows.Services;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Controls;

/// <summary>
/// Semantic presentation variants for <see cref="GlassToastBanner"/>.
/// </summary>
public enum ToastKind
{
    Info,
    Success,
    Error,
    Chat,
}

/// <summary>
/// Floating 24px-radius translucent glass notification banner replicating
/// NeoMumble's <c>ToastView.swift</c> with automatic <see cref="DispatcherQueueTimer"/>
/// dismissal and click/close dismissal.
/// </summary>
public sealed partial class GlassToastBanner : UserControl
{
    private const string ErrorGlyph = "\uE7BA";   // Warning triangle
    private const string SuccessGlyph = "\uE930"; // CompletedSolid check circle
    private const string InfoGlyph = "\uE946";    // Info circle

    private static readonly TimeSpan DefaultSystemDuration = TimeSpan.FromSeconds(3);
    private static readonly TimeSpan DefaultChatDuration = TimeSpan.FromSeconds(6);

    private static readonly global::Windows.UI.Color ErrorLightColor = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x3B, 0x30);
    private static readonly global::Windows.UI.Color ErrorDarkColor = global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly global::Windows.UI.Color SuccessLightColor = global::Windows.UI.Color.FromArgb(0xFF, 0x34, 0xC7, 0x59);
    private static readonly global::Windows.UI.Color SuccessDarkColor = global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58);
    private static readonly global::Windows.UI.Color InfoLightColor = global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x7A, 0xFF);
    private static readonly global::Windows.UI.Color InfoDarkColor = global::Windows.UI.Color.FromArgb(0xFF, 0x0A, 0x84, 0xFF);

    private readonly DispatcherQueue? _dispatcherQueue = DispatcherQueue.GetForCurrentThread();
    private readonly LiquidGlassBrush _toastGlassBrush;
    private DispatcherQueueTimer? _dismissTimer;
    private ToastAction _activeAction = ToastAction.None;

    public GlassToastBanner()
    {
        InitializeComponent();

        _toastGlassBrush = LiquidGlassBrush.CreateForChrome(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme);
        ToastContainer.Background = _toastGlassBrush;
        G2CornerClipHelper.ApplyContinuousCornerClip(ToastContainer, 24.0);

        Unloaded += OnUnloaded;
        ActualThemeChanged += OnActualThemeChanged;

        ApplyThemeSurface();
    }

    /// <summary>
    /// Raised when the toast banner is dismissed either automatically or by user interaction.
    /// </summary>
    public event EventHandler? Dismissed;

    /// <summary>
    /// Raised when the user clicks an actionable toast's inline CTA button (e.g. Sign In).
    /// </summary>
    public event EventHandler<ToastAction>? ActionInvoked;

    /// <summary>
    /// Gets whether the toast banner is currently visible.
    /// </summary>
    public bool IsShowing { get; private set; }

    /// <summary>
    /// Gets the active toast variant currently displayed.
    /// </summary>
    public ToastKind CurrentKind { get; private set; } = ToastKind.Info;

    /// <summary>
    /// Displays the glass toast banner with the specified variant, optional title, message,
    /// and auto-dismiss duration (defaults to 3s for system notifications and 6s for chat).
    /// Safe to invoke from any thread.
    /// </summary>
    public void Show(ToastKind kind, string? title, string message, TimeSpan? duration = null) =>
        Show(kind, title, message, duration, ToastAction.None, actionLabel: null);

    public void Show(
        ToastKind kind,
        string? title,
        string message,
        TimeSpan? duration,
        ToastAction action,
        string? actionLabel)
    {
        if (_dispatcherQueue is { HasThreadAccess: false } dispatcher)
        {
            dispatcher.TryEnqueue(() => ShowCore(kind, title, message, duration, action, actionLabel));
            return;
        }

        ShowCore(kind, title, message, duration, action, actionLabel);
    }

    private void ShowCore(
        ToastKind kind,
        string? title,
        string message,
        TimeSpan? duration,
        ToastAction action,
        string? actionLabel)
    {
        CurrentKind = kind;
        _activeAction = action;

        bool hasTitle = !string.IsNullOrWhiteSpace(title);
        TitleText.Text = hasTitle ? AccountAuthLocalization.TranslateStaticMessage(title!.Trim()) : string.Empty;
        TitleText.Visibility = hasTitle ? Visibility.Visible : Visibility.Collapsed;

        string safeMessage = AccountAuthLocalization.TranslateStaticMessage(message?.Trim() ?? string.Empty);
        MessageText.Text = safeMessage;

        bool hasAction = action != ToastAction.None && !string.IsNullOrWhiteSpace(actionLabel);
        ActionButton.Visibility = hasAction ? Visibility.Visible : Visibility.Collapsed;
        if (hasAction)
        {
            string label = AccountAuthLocalization.TranslateStaticMessage(actionLabel!.Trim());
            ActionButton.Content = label;
            AutomationProperties.SetName(ActionButton, label);
        }

        AutomationProperties.SetName(
            this,
            hasTitle ? $"{TitleText.Text}: {safeMessage}" : safeMessage);

        ApplyThemeSurface();
        ApplyVariantVisuals(kind);

        Visibility = Visibility.Visible;
        Opacity = 1.0;
        IsHitTestVisible = true;
        IsShowing = true;

        TimeSpan effectiveDuration = duration is { } custom && custom > TimeSpan.Zero
            ? custom
            : (kind == ToastKind.Chat || hasAction ? DefaultChatDuration : DefaultSystemDuration);

        StartDismissTimer(effectiveDuration);
    }

    /// <summary>
    /// Convenience overload displaying a <see cref="ToastMessage"/> from <c>Mumbo.Core</c>.
    /// </summary>
    public void Show(ToastMessage toast, TimeSpan? duration = null)
    {
        ArgumentNullException.ThrowIfNull(toast);

        ToastKind kind = toast.Severity switch
        {
            ToastSeverity.Error => ToastKind.Error,
            ToastSeverity.Warning => ToastKind.Error,
            ToastSeverity.Success => ToastKind.Success,
            _ => ToastKind.Info,
        };

        Show(kind, toast.Title, toast.Message, duration, toast.Action, toast.ActionLabel);
    }

    /// <summary>
    /// Safely hides the banner and stops any pending auto-dismiss timer.
    /// </summary>
    public void Hide()
    {
        StopDismissTimer();

        if (!IsShowing && Visibility == Visibility.Collapsed)
        {
            return;
        }

        IsShowing = false;
        _activeAction = ToastAction.None;
        ActionButton.Visibility = Visibility.Collapsed;
        Opacity = 0.0;
        IsHitTestVisible = false;
        Visibility = Visibility.Collapsed;

        Dismissed?.Invoke(this, EventArgs.Empty);
    }

    private void StartDismissTimer(TimeSpan duration)
    {
        StopDismissTimer();

        DispatcherQueue? queue = DispatcherQueue ?? _dispatcherQueue;
        if (_dismissTimer is null && queue is not null)
        {
            _dismissTimer = queue.CreateTimer();
            _dismissTimer.IsRepeating = false;
            _dismissTimer.Tick += DismissTimer_Tick;
        }

        if (_dismissTimer is not null)
        {
            _dismissTimer.Interval = duration;
            _dismissTimer.Start();
        }
    }

    private void StopDismissTimer()
    {
        if (_dismissTimer is not null && _dismissTimer.IsRunning)
        {
            _dismissTimer.Stop();
        }
    }

    private void DismissTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        Hide();
    }

    private void ToastContainer_Tapped(object sender, TappedRoutedEventArgs e)
    {
        Hide();
        e.Handled = true;
    }

    private void ActionButton_Click(object sender, RoutedEventArgs e)
    {
        ToastAction action = _activeAction;
        Hide();
        if (action != ToastAction.None)
        {
            ActionInvoked?.Invoke(this, action);
        }
    }

    private void DismissButton_Click(object sender, RoutedEventArgs e)
    {
        Hide();
    }

    private void OnUnloaded(object sender, RoutedEventArgs e)
    {
        StopDismissTimer();
        if (_dismissTimer is not null)
        {
            _dismissTimer.Tick -= DismissTimer_Tick;
            _dismissTimer = null;
        }

        G2CornerClipHelper.DetachContinuousCornerClip(ToastContainer);
    }

    private void OnActualThemeChanged(FrameworkElement sender, object args)
    {
        ApplyThemeSurface();
        ApplyVariantVisuals(CurrentKind);
    }

    private void ApplyThemeSurface()
    {
        _toastGlassBrush.SetTheme(ActualTheme);
        ToastContainer.BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ActualTheme,
            _toastGlassBrush.ActiveTier);
    }

    private void ApplyVariantVisuals(ToastKind kind)
    {
        bool isLight = ActualTheme == ElementTheme.Light;

        if (kind == ToastKind.Chat)
        {
            SystemIcon.Visibility = Visibility.Collapsed;
            ChatIconBadge.Visibility = Visibility.Visible;
            return;
        }

        ChatIconBadge.Visibility = Visibility.Collapsed;
        SystemIcon.Visibility = Visibility.Visible;

        switch (kind)
        {
            case ToastKind.Error:
                SystemIcon.Glyph = ErrorGlyph;
                SystemIcon.Foreground = new SolidColorBrush(isLight ? ErrorLightColor : ErrorDarkColor);
                break;
            case ToastKind.Success:
                SystemIcon.Glyph = SuccessGlyph;
                SystemIcon.Foreground = new SolidColorBrush(isLight ? SuccessLightColor : SuccessDarkColor);
                break;
            default:
                SystemIcon.Glyph = InfoGlyph;
                SystemIcon.Foreground = new SolidColorBrush(isLight ? InfoLightColor : InfoDarkColor);
                break;
        }
    }
}
