using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Animation;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Views;

/// <summary>
/// Full-screen dark lightbox modal replicating NeoMumble's <c>FullScreenImageGalleryView</c>
/// (<c>docs/ui-reference/neomumble/screenshots/macos-image-gallery-{light,dark}.png</c>) and
/// Space Quick Look preview (<c>docs/ui-reference/imessage-chat/</c>).
/// Supports <c>1x-4x</c> zoom (double-click toggles <c>1x/2x</c>), <c>Left</c>/<c>Right</c>/<c>Space</c>/<c>Esc</c>
/// keyboard navigation, scale-morph open/close transitions from the live thumbnail bounds (opacity-only when
/// <c>UISettings.AnimationsEnabled == false</c>), retry on failure, metadata footer, and full cleanup on close.
/// </summary>
public sealed partial class ImageGalleryDialog : ContentDialog
{
    // Top/bottom bars and horizontal stage margins around the image.
    private const double StageChromeWidth = 24.0;
    private const double StageChromeHeight = 104.0;

    private readonly IReadOnlyList<string> _attachmentIds;
    private readonly Func<string, AttachmentResponse?> _metadataProvider;
    private readonly Func<string, AttachmentVariant, CancellationToken, Task<byte[]>> _loadDataAsync;
    private readonly Func<string, byte[]?>? _preloadedBytesProvider;
    private readonly Func<string, string?>? _preloadedFilePathProvider;
    private readonly Func<string, (int Width, int Height)?>? _dimensionsProvider;
    private readonly Func<string, CancellationToken, Task<string?>>? _loadLiveVideoFileAsync;
    private readonly Func<bool>? _shouldMuteLivePhotoByDefault;
    private readonly Func<RetentionPolicyInfo?>? _retentionPolicyProvider;
    private readonly Func<string, OriginalDownloadState>? _originalStateProvider;
    private readonly global::Windows.Foundation.Rect? _originBounds;
    private readonly bool _originFillsBounds;
    private readonly Func<string, QuickLookFrameEntry?>? _originFrameResolver;
    private readonly string? _initialAttachmentId;
    private readonly Action? _onCleanup;
    private readonly Dictionary<string, BitmapImage> _loadedImages = new(StringComparer.Ordinal);
    private readonly HashSet<string> _failedIds = new(StringComparer.Ordinal);
    private readonly HashSet<string> _expiredIds = new(StringComparer.Ordinal);
    private readonly Dictionary<string, byte[]> _ephemeralBuffers = new(StringComparer.Ordinal);

    private CancellationTokenSource? _loadCts;
    private CancellationTokenSource? _liveVideoCts;
    private global::Windows.Media.Playback.MediaPlayer? _liveMediaPlayer;
    private global::Windows.Media.Core.MediaSource? _liveMediaSource;
    private LivePhotoPlaybackState _livePlaybackState;
    private int _currentIndex;
    private bool _cleanedUp;
    private bool _isClosing;
    private bool _animationsEnabled = true;

    public ImageGalleryDialog(
        IReadOnlyList<string> attachmentIds,
        int initialIndex,
        Func<string, AttachmentResponse?> metadataProvider,
        Func<string, AttachmentVariant, CancellationToken, Task<byte[]>> loadDataAsync,
        Action? onCleanup = null,
        global::Windows.Foundation.Rect? originBounds = null,
        Func<string, byte[]?>? preloadedBytesProvider = null,
        Func<string, (int Width, int Height)?>? dimensionsProvider = null,
        Func<string, string?>? preloadedFilePathProvider = null,
        Func<string, CancellationToken, Task<string?>>? loadLiveVideoFileAsync = null,
        Func<bool>? shouldMuteLivePhotoByDefault = null,
        Func<RetentionPolicyInfo?>? retentionPolicyProvider = null,
        Func<string, OriginalDownloadState>? originalStateProvider = null,
        bool originFillsBounds = false,
        Func<string, QuickLookFrameEntry?>? originFrameResolver = null)
    {
        ArgumentNullException.ThrowIfNull(attachmentIds);
        ArgumentNullException.ThrowIfNull(metadataProvider);
        ArgumentNullException.ThrowIfNull(loadDataAsync);

        _attachmentIds = attachmentIds.ToArray();
        _currentIndex = PhotoStackMath.ClampIndex(initialIndex, _attachmentIds.Count);
        _initialAttachmentId = CurrentAttachmentId;
        _metadataProvider = metadataProvider;
        _loadDataAsync = loadDataAsync;
        _preloadedBytesProvider = preloadedBytesProvider;
        _preloadedFilePathProvider = preloadedFilePathProvider;
        _dimensionsProvider = dimensionsProvider;
        _loadLiveVideoFileAsync = loadLiveVideoFileAsync;
        _shouldMuteLivePhotoByDefault = shouldMuteLivePhotoByDefault;
        _retentionPolicyProvider = retentionPolicyProvider;
        _originalStateProvider = originalStateProvider;
        _onCleanup = onCleanup;
        _originBounds = originBounds;
        _originFillsBounds = originFillsBounds;
        _originFrameResolver = originFrameResolver;

        InitializeComponent();
        // Keep pure black lightbox canvas untouched for image color accuracy; apply specular rim + G2 clip to chrome frame only.
        BorderBrush = NeoMumbleThemeHelper.CreateLiquidGlassSpecularBorderBrush(
            LiquidGlassSurfaceRole.OnDemandOverlay,
            ElementTheme.Dark);
        G2CornerClipHelper.ApplyContinuousCornerClip(GalleryRootGrid, 16.0);
        ZoomEdgeOverlay.EdgeColor = global::Windows.UI.Color.FromArgb(0xFF, 0x00, 0x00, 0x00);
        GalleryRootGrid.Opacity = 0.0;
        ApplyStableDimensionsForCurrentImage();
        UpdateChrome();
    }

    private string? CurrentAttachmentId =>
        _currentIndex >= 0 && _currentIndex < _attachmentIds.Count
            ? _attachmentIds[_currentIndex]
            : null;

    private static bool ReadOsAnimationsEnabled()
    {
        try
        {
            return new global::Windows.UI.ViewManagement.UISettings().AnimationsEnabled;
        }
        catch
        {
            return true;
        }
    }

    private async void ImageGalleryDialog_Opened(ContentDialog sender, ContentDialogOpenedEventArgs args)
    {
        _animationsEnabled = ReadOsAnimationsEnabled();
        GalleryRootGrid.Focus(FocusState.Programmatic);
        ApplyStableDimensionsForCurrentImage();
        UpdateChrome();

        // Single-phase open: preload & decode current original before starting the open transition
        // so Quick Look displays immediately with zero two-stage flicker and zero resize jump.
        if (CurrentAttachmentId is string id)
        {
            await LoadCurrentImageAsync(id);
        }

        if (!_cleanedUp && !_isClosing)
        {
            PlayOpenTransition();
        }
    }

    private void ImageGalleryDialog_Closed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        Cleanup();
    }

    private void ImageGalleryDialog_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        bool hasModifiers = HasActiveModifierKeys();
        string? keyName = e.Key switch
        {
            global::Windows.System.VirtualKey.Space => "Space",
            global::Windows.System.VirtualKey.Escape => "Escape",
            _ => null,
        };

        if (keyName is not null
            && QuickLookKeyboardGuard.ShouldCloseQuickLookOnKey(keyName, isImeComposing: false, hasModifiers))
        {
            CloseGallery();
            e.Handled = true;
            return;
        }

        if (!QuickLookKeyboardGuard.ShouldHandleQuickLookNavigation(isImeComposing: false, hasModifiers))
        {
            return;
        }

        switch (e.Key)
        {
            case global::Windows.System.VirtualKey.Left:
                StepImage(-1);
                e.Handled = true;
                break;

            case global::Windows.System.VirtualKey.Right:
                StepImage(1);
                e.Handled = true;
                break;
        }
    }

    private void CloseGalleryButton_Click(object sender, RoutedEventArgs e)
    {
        CloseGallery();
    }

    private void PrevButton_Click(object sender, RoutedEventArgs e)
    {
        StepImage(-1);
    }

    private void NextButton_Click(object sender, RoutedEventArgs e)
    {
        StepImage(1);
    }

    private async void RetryButton_Click(object sender, RoutedEventArgs e)
    {
        if (CurrentAttachmentId is string id && !_expiredIds.Contains(id))
        {
            _failedIds.Remove(id);
            await LoadCurrentImageAsync(id);
        }
    }

    private void LiveReplayButton_Click(object sender, RoutedEventArgs e)
    {
        if (CurrentAttachmentId is not string id || _expiredIds.Contains(id))
        {
            return;
        }

        if (_liveMediaPlayer is not null)
        {
            try
            {
                _liveMediaPlayer.PlaybackSession.Position = TimeSpan.Zero;
                _liveMediaPlayer.Play();
                return;
            }
            catch
            {
            }
        }

        StartLiveVideoPlaybackIfApplicable(id);
    }

    private void LiveAudioToggleButton_Click(object sender, RoutedEventArgs e)
    {
        if (!_livePlaybackState.IsPlaying || _liveMediaPlayer is null)
        {
            return;
        }

        _livePlaybackState.ToggleAudio();
        try
        {
            _liveMediaPlayer.IsMuted = _livePlaybackState.IsMuted;
        }
        catch
        {
        }

        UpdateLiveControlsVisual();
    }

    private void ImageStage_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        float currentZoom = ZoomScrollViewer.ZoomFactor;
        float targetZoom = currentZoom > 1.05f ? 1.0f : 2.0f;
        ZoomScrollViewer.ChangeView(
            targetZoom <= 1.05f ? 0.0 : null,
            targetZoom <= 1.05f ? 0.0 : null,
            targetZoom,
            disableAnimation: !_animationsEnabled);
    }

    private void PlayOpenTransition()
    {
        var sb = new Storyboard();
        var fade = new DoubleAnimation
        {
            From = 0.0,
            To = 1.0,
            Duration = TimeSpan.FromMilliseconds(_animationsEnabled ? 200 : 150),
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseOut },
        };
        Storyboard.SetTarget(fade, GalleryRootGrid);
        Storyboard.SetTargetProperty(fade, "Opacity");
        sb.Children.Add(fade);

        if (_animationsEnabled)
        {
            (double startScale, double offsetX, double offsetY) = ComputeOriginTransform();
            var ease = new BackEase { EasingMode = EasingMode.EaseOut, Amplitude = 0.16 };
            var duration = TimeSpan.FromMilliseconds(240);

            var sx = new DoubleAnimation { From = startScale, To = 1.0, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(sx, GalleryScaleTransform);
            Storyboard.SetTargetProperty(sx, "ScaleX");
            sb.Children.Add(sx);

            var sy = new DoubleAnimation { From = startScale, To = 1.0, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(sy, GalleryScaleTransform);
            Storyboard.SetTargetProperty(sy, "ScaleY");
            sb.Children.Add(sy);

            var tx = new DoubleAnimation { From = offsetX, To = 0.0, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(tx, GalleryTranslateTransform);
            Storyboard.SetTargetProperty(tx, "X");
            sb.Children.Add(tx);

            var ty = new DoubleAnimation { From = offsetY, To = 0.0, Duration = duration, EasingFunction = ease };
            Storyboard.SetTarget(ty, GalleryTranslateTransform);
            Storyboard.SetTargetProperty(ty, "Y");
            sb.Children.Add(ty);
        }

        sb.Begin();
    }

    private (double Scale, double OffsetX, double OffsetY) ComputeOriginTransform()
    {
        if (XamlRoot is null)
        {
            return (0.92, 0.0, 12.0);
        }

        string? currentId = CurrentAttachmentId;
        QuickLookSourceRect originRect = QuickLookSourceRect.Empty;
        bool fillsBounds = _originFillsBounds;

        if (_originFrameResolver is not null && !string.IsNullOrEmpty(currentId))
        {
            QuickLookFrameEntry? resolved = _originFrameResolver(currentId);
            if (resolved.HasValue)
            {
                if (!resolved.Value.Rect.IsValid)
                {
                    return (0.92, 0.0, 12.0);
                }

                originRect = resolved.Value.Rect;
                fillsBounds = resolved.Value.FillsBounds;
            }
            else if (string.Equals(currentId, _initialAttachmentId, StringComparison.Ordinal)
                && _originBounds is { Width: > 0, Height: > 0 } initialOrigin)
            {
                originRect = new QuickLookSourceRect(
                    initialOrigin.X,
                    initialOrigin.Y,
                    initialOrigin.Width,
                    initialOrigin.Height);
            }
            else
            {
                return (0.92, 0.0, 12.0);
            }
        }
        else if (_originBounds is { Width: > 0, Height: > 0 } fallbackOrigin
            && (string.Equals(currentId, _initialAttachmentId, StringComparison.Ordinal) || _attachmentIds.Count <= 1))
        {
            originRect = new QuickLookSourceRect(
                fallbackOrigin.X,
                fallbackOrigin.Y,
                fallbackOrigin.Width,
                fallbackOrigin.Height);
        }

        if (!originRect.IsValid)
        {
            return (0.92, 0.0, 12.0);
        }

        double viewW = Math.Max(1.0, XamlRoot.Size.Width);
        double viewH = Math.Max(1.0, XamlRoot.Size.Height);
        double targetW = GalleryRootGrid.ActualWidth > 0 ? GalleryRootGrid.ActualWidth : GalleryRootGrid.Width;
        double targetH = GalleryRootGrid.ActualHeight > 0 ? GalleryRootGrid.ActualHeight : GalleryRootGrid.Height;
        if (!double.IsFinite(targetW) || targetW <= 0.0)
        {
            targetW = PhotoStackMetrics.QuickLookDefaultFallbackWidth;
        }

        if (!double.IsFinite(targetH) || targetH <= 0.0)
        {
            targetH = PhotoStackMetrics.QuickLookDefaultFallbackHeight;
        }

        double targetX = (viewW - targetW) * 0.5;
        double targetY = (viewH - targetH) * 0.5;

        double pixelW = 0.0;
        double pixelH = 0.0;
        if (!fillsBounds && !string.IsNullOrEmpty(currentId))
        {
            (int Width, int Height)? dims = _dimensionsProvider?.Invoke(currentId);
            if (dims is { Width: > 0, Height: > 0 })
            {
                pixelW = dims.Value.Width;
                pixelH = dims.Value.Height;
            }
            else if (_metadataProvider(currentId) is { Width: > 0, Height: > 0 } meta)
            {
                pixelW = meta.Width;
                pixelH = meta.Height;
            }
        }

        return PhotoStackMath.ComputeOriginZoomTransform(
            originRect,
            fillsBounds,
            targetX,
            targetY,
            targetW,
            targetH,
            pixelW,
            pixelH);
    }

    private async void StepImage(int delta)
    {
        if (_attachmentIds.Count == 0)
        {
            return;
        }

        int next = _currentIndex + delta;
        if (next < 0 || next >= _attachmentIds.Count)
        {
            return;
        }

        StopLiveVideoPlayback();
        _currentIndex = PhotoStackMath.ClampIndex(next, _attachmentIds.Count);
        ZoomScrollViewer.ChangeView(0.0, 0.0, 1.0f, disableAnimation: true);
        ApplyStableDimensionsForCurrentImage();
        UpdateChrome();

        if (CurrentAttachmentId is string id)
        {
            await LoadCurrentImageAsync(id);
        }
    }

    private void UpdateChrome()
    {
        CounterText.Text = _attachmentIds.Count == 0
            ? "Gallery"
            : PhotoStackMath.FormatCounterBadge(_currentIndex, _attachmentIds.Count);

        bool hasMultiple = _attachmentIds.Count > 1;
        PrevButton.Visibility = hasMultiple ? Visibility.Visible : Visibility.Collapsed;
        NextButton.Visibility = hasMultiple ? Visibility.Visible : Visibility.Collapsed;
        PrevButton.IsEnabled = _currentIndex > 0;
        PrevButton.Opacity = _currentIndex > 0 ? 0.9 : 0.25;
        NextButton.IsEnabled = _currentIndex < _attachmentIds.Count - 1;
        NextButton.Opacity = _currentIndex < _attachmentIds.Count - 1 ? 0.9 : 0.25;

        if (CurrentAttachmentId is string id)
        {
            bool isExpired = _expiredIds.Contains(id) || (_originalStateProvider?.Invoke(id).IsExpired ?? false);
            AttachmentResponse? meta = _metadataProvider(id);
            MediaBadgeVisibility badges = MediaBadgeVisibility.Compute(meta, isExpired);
            GalleryLiveBadge.Visibility = badges.ShowLiveBadge ? Visibility.Visible : Visibility.Collapsed;
            GalleryHdrBadge.Visibility = badges.ShowHdrBadge ? Visibility.Visible : Visibility.Collapsed;
            LiveReplayButton.Visibility = badges.ShowLiveBadge && _loadLiveVideoFileAsync is not null
                ? Visibility.Visible
                : Visibility.Collapsed;
            LiveAudioToggleButton.Visibility = badges.ShowLiveBadge && _livePlaybackState.IsPlaying
                ? Visibility.Visible
                : Visibility.Collapsed;

            MetadataText.Text = meta is not null
                ? $"{meta.Width} × {meta.Height} · {AttachmentUploadLimits.FormatFileSize(meta.SizeBytes)}"
                : string.Empty;
        }
        else
        {
            GalleryLiveBadge.Visibility = Visibility.Collapsed;
            GalleryHdrBadge.Visibility = Visibility.Collapsed;
            LiveReplayButton.Visibility = Visibility.Collapsed;
            LiveAudioToggleButton.Visibility = Visibility.Collapsed;
            MetadataText.Text = string.Empty;
        }
    }

    private bool ApplyStableDimensionsForCurrentImage(
        int? decodedPixelWidth = null,
        int? decodedPixelHeight = null)
    {
        if (CurrentAttachmentId is not string id)
        {
            return false;
        }

        (int Width, int Height)? dims = _dimensionsProvider?.Invoke(id);
        if (dims is null && _metadataProvider(id) is { Width: > 0, Height: > 0 } meta)
        {
            dims = (meta.Width, meta.Height);
        }

        if (dims is null && decodedPixelWidth is > 0 && decodedPixelHeight is > 0)
        {
            dims = (decodedPixelWidth.Value, decodedPixelHeight.Value);
        }

        double viewportW = XamlRoot is { Size.Width: > 0 } ? XamlRoot.Size.Width : 1440.0;
        double viewportH = XamlRoot is { Size.Height: > 0 } ? XamlRoot.Size.Height : 900.0;
        double backingScale = XamlRoot is { RasterizationScale: > 0 } ? XamlRoot.RasterizationScale : 1.0;

        (double panelW, double panelH) = PhotoStackMath.ComputeQuickLookPanelSize(
            dims?.Width ?? 0.0,
            dims?.Height ?? 0.0,
            backingScale,
            viewportW,
            viewportH,
            StageChromeWidth,
            StageChromeHeight);

        bool sizeChanged = !double.IsFinite(GalleryRootGrid.Width)
            || !double.IsFinite(GalleryRootGrid.Height)
            || Math.Abs(GalleryRootGrid.Width - panelW) > 0.5
            || Math.Abs(GalleryRootGrid.Height - panelH) > 0.5;

        GalleryRootGrid.Width = panelW;
        GalleryRootGrid.Height = panelH;
        GalleryImage.MaxWidth = panelW - StageChromeWidth;
        GalleryImage.MaxHeight = panelH - StageChromeHeight;
        if (dims is { Width: > 0, Height: > 0 } size)
        {
            // Never upscale small images past 100%.
            GalleryImage.MaxWidth = Math.Min(GalleryImage.MaxWidth, Math.Ceiling(size.Width / backingScale));
            GalleryImage.MaxHeight = Math.Min(GalleryImage.MaxHeight, Math.Ceiling(size.Height / backingScale));
        }

        return sizeChanged;
    }

    private void ImageContextFlyout_Opening(object sender, object e)
    {
        CopyImageMenuItem.IsEnabled = CurrentAttachmentId is string id && _loadedImages.ContainsKey(id);
    }

    private async void CopyImageMenuItem_Click(object sender, RoutedEventArgs e)
    {
        if (CurrentAttachmentId is not string id)
        {
            return;
        }

        try
        {
            byte[]? bytes = _preloadedBytesProvider?.Invoke(id);
            if (bytes is not { Length: > 0 })
            {
                _ephemeralBuffers.TryGetValue(id, out bytes);
            }

            if (bytes is not { Length: > 0 } && _preloadedFilePathProvider?.Invoke(id) is string path)
            {
                bytes = await File.ReadAllBytesAsync(path);
            }

            if (bytes is { Length: > 0 })
            {
                await ClipboardImageWriter.TryCopyAsync(bytes);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // The cached original was evicted while the menu was open.
        }
    }

    private async Task LoadCurrentImageAsync(string attachmentId)
    {
        if (_expiredIds.Contains(attachmentId) || (_originalStateProvider?.Invoke(attachmentId).IsExpired ?? false))
        {
            _expiredIds.Add(attachmentId);
            ShowExpiredPlaceholder();
            return;
        }

        if (_loadedImages.TryGetValue(attachmentId, out BitmapImage? cached))
        {
            ShowImage(cached);
            StartLiveVideoPlaybackIfApplicable(attachmentId);
            return;
        }

        CancelActiveLoad();
        StopLiveVideoPlayback();
        var cts = new CancellationTokenSource();
        _loadCts = cts;

        _failedIds.Remove(attachmentId);
        GalleryImage.Source = null;
        ErrorPanel.Visibility = Visibility.Collapsed;
        ExpiredPlaceholderPanel.Visibility = Visibility.Collapsed;

        byte[]? preloaded = _preloadedBytesProvider?.Invoke(attachmentId);
        if (preloaded is { Length: > 0 })
        {
            try
            {
                BitmapImage preBitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(preloaded, cts.Token);
                if (!cts.IsCancellationRequested && !_cleanedUp)
                {
                    _loadedImages[attachmentId] = preBitmap;
                    if (string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
                    {
                        ShowImage(preBitmap);
                        StartLiveVideoPlaybackIfApplicable(attachmentId);
                    }
                }

                return;
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (Exception)
            {
                // Fall through to cached file path or fresh fetch if preloaded buffer failed to decode.
            }
        }

        string? cachedPath = _preloadedFilePathProvider?.Invoke(attachmentId);
        if (!string.IsNullOrEmpty(cachedPath) && File.Exists(cachedPath))
        {
            try
            {
                byte[] diskBytes = await File.ReadAllBytesAsync(cachedPath, cts.Token);
                if (diskBytes.Length > 0 && !cts.IsCancellationRequested && !_cleanedUp)
                {
                    BitmapImage diskBitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(diskBytes, cts.Token);
                    if (!cts.IsCancellationRequested && !_cleanedUp)
                    {
                        _loadedImages[attachmentId] = diskBitmap;
                        if (string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
                        {
                            ShowImage(diskBitmap);
                            StartLiveVideoPlaybackIfApplicable(attachmentId);
                        }

                        return;
                    }
                }
            }
            catch (OperationCanceledException)
            {
                return;
            }
            catch (Exception)
            {
                // Fall through to fresh fetch if cached file could not be read or decoded.
            }
        }

        LoadingRing.IsActive = true;
        LoadingRing.Visibility = Visibility.Visible;

        try
        {
            byte[] bytes = await _loadDataAsync(attachmentId, AttachmentVariant.Original, cts.Token);
            if (cts.IsCancellationRequested || _cleanedUp)
            {
                return;
            }

            _ephemeralBuffers[attachmentId] = bytes;
            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(bytes, cts.Token);
            if (cts.IsCancellationRequested || _cleanedUp)
            {
                return;
            }

            _loadedImages[attachmentId] = bitmap;
            if (string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
            {
                ShowImage(bitmap);
                StartLiveVideoPlaybackIfApplicable(attachmentId);
            }
        }
        catch (OperationCanceledException)
        {
            // Superseded by image switch or dialog close.
        }
        catch (MumboApiException ex) when (ex.IsAttachmentExpired)
        {
            if (!cts.IsCancellationRequested && !_cleanedUp)
            {
                _expiredIds.Add(attachmentId);
                if (string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
                {
                    ShowExpiredPlaceholder();
                }
            }
        }
        catch (Exception)
        {
            if (!cts.IsCancellationRequested && !_cleanedUp)
            {
                _failedIds.Add(attachmentId);
                if (string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
                {
                    ShowError("Unable to load full-resolution image");
                }
            }
        }
        finally
        {
            if (ReferenceEquals(_loadCts, cts))
            {
                _loadCts = null;
            }

            cts.Dispose();
        }
    }

    private void ShowImage(BitmapImage bitmap)
    {
        LoadingRing.IsActive = false;
        LoadingRing.Visibility = Visibility.Collapsed;
        ErrorPanel.Visibility = Visibility.Collapsed;
        ExpiredPlaceholderPanel.Visibility = Visibility.Collapsed;
        if (bitmap.PixelWidth > 0 && bitmap.PixelHeight > 0
            && ApplyStableDimensionsForCurrentImage(bitmap.PixelWidth, bitmap.PixelHeight))
        {
            GalleryRootGrid.UpdateLayout();
        }

        GalleryImage.Source = bitmap;
        ZoomEdgeOverlay.HasContent = true;
        ZoomEdgeOverlay.Refresh();
    }

    private void ShowExpiredPlaceholder()
    {
        StopLiveVideoPlayback();
        LoadingRing.IsActive = false;
        LoadingRing.Visibility = Visibility.Collapsed;
        ErrorPanel.Visibility = Visibility.Collapsed;
        GalleryImage.Source = null;
        ZoomEdgeOverlay.HasContent = false;
        GalleryLiveBadge.Visibility = Visibility.Collapsed;
        GalleryHdrBadge.Visibility = Visibility.Collapsed;
        LiveReplayButton.Visibility = Visibility.Collapsed;
        LiveAudioToggleButton.Visibility = Visibility.Collapsed;

        string title = ExpiredMediaLabel.FormatTitle();
        ExpiredPlaceholderTitle.Text = title;
        string? retentionCaption = ExpiredMediaLabel.FormatRetentionCaption(_retentionPolicyProvider?.Invoke());
        if (!string.IsNullOrEmpty(retentionCaption))
        {
            ExpiredPlaceholderCaption.Text = retentionCaption;
            ExpiredPlaceholderCaption.Visibility = Visibility.Visible;
        }
        else
        {
            ExpiredPlaceholderCaption.Visibility = Visibility.Collapsed;
        }

        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(ExpiredPlaceholderPanel, title);
        ExpiredPlaceholderPanel.Visibility = Visibility.Visible;
    }

    private void ShowError(string message)
    {
        LoadingRing.IsActive = false;
        LoadingRing.Visibility = Visibility.Collapsed;
        ExpiredPlaceholderPanel.Visibility = Visibility.Collapsed;
        GalleryImage.Source = null;
        ZoomEdgeOverlay.HasContent = false;
        ErrorText.Text = message;
        ErrorPanel.Visibility = Visibility.Visible;
    }

    private void StartLiveVideoPlaybackIfApplicable(string attachmentId)
    {
        if (_cleanedUp
            || _isClosing
            || _loadLiveVideoFileAsync is null
            || _expiredIds.Contains(attachmentId))
        {
            return;
        }

        MediaBadgeVisibility badges = MediaBadgeVisibility.Compute(_metadataProvider(attachmentId), isExpired: false);
        if (!badges.ShowLiveBadge)
        {
            return;
        }

        StopLiveVideoPlayback();
        var cts = new CancellationTokenSource();
        _liveVideoCts = cts;
        _ = LoadAndPlayLiveVideoAsync(attachmentId, cts);
    }

    private async Task LoadAndPlayLiveVideoAsync(string attachmentId, CancellationTokenSource cts)
    {
        try
        {
            Func<string, CancellationToken, Task<string?>>? loader = _loadLiveVideoFileAsync;
            if (loader is null)
            {
                return;
            }

            string? filePath = await loader(attachmentId, cts.Token);
            if (cts.IsCancellationRequested
                || _cleanedUp
                || _isClosing
                || string.IsNullOrEmpty(filePath)
                || !File.Exists(filePath)
                || !ReferenceEquals(_liveVideoCts, cts)
                || !string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
            {
                return;
            }

            bool defaultMuted = _shouldMuteLivePhotoByDefault?.Invoke() ?? true;
            _livePlaybackState.BeginPlayback(
                isVoiceCallActive: defaultMuted,
                isDeafened: false,
                isHoverTriggered: false);

            global::Windows.Media.Core.MediaSource? mediaSource = null;
            global::Windows.Media.Playback.MediaPlayer? player = null;
            try
            {
                mediaSource = global::Windows.Media.Core.MediaSource.CreateFromUri(
                    MediaFileUriHelper.FromLocalPath(filePath));
                player = new global::Windows.Media.Playback.MediaPlayer
                {
                    Source = mediaSource,
                    IsLoopingEnabled = true,
                    IsMuted = _livePlaybackState.IsMuted,
                    AutoPlay = true,
                };
                GalleryLiveVideoPlayer.SetMediaPlayer(player);
                GalleryLiveVideoPlayer.Visibility = Visibility.Visible;
            }
            catch
            {
                try
                {
                    GalleryLiveVideoPlayer.SetMediaPlayer(null);
                    GalleryLiveVideoPlayer.Visibility = Visibility.Collapsed;
                }
                catch
                {
                }

                try
                {
                    player?.Pause();
                    if (player is not null)
                    {
                        player.Source = null;
                    }

                    player?.Dispose();
                }
                catch
                {
                }

                try
                {
                    mediaSource?.Dispose();
                }
                catch
                {
                }

                throw;
            }

            _liveMediaSource = mediaSource;
            _liveMediaPlayer = player;
            player.Play();
            UpdateLiveControlsVisual();
        }
        catch (OperationCanceledException)
        {
        }
        catch (MumboApiException ex) when (ex.IsAttachmentExpired)
        {
            if (!_cleanedUp && !cts.IsCancellationRequested)
            {
                _expiredIds.Add(attachmentId);
                if (string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
                {
                    ShowExpiredPlaceholder();
                }
            }
        }
        catch
        {
            // Gracefully remain on HDR/SDR still image if codec or playback pipeline fails.
            if (ReferenceEquals(_liveVideoCts, cts))
            {
                StopLiveVideoPlayback();
            }
        }
        finally
        {
            if (ReferenceEquals(_liveVideoCts, cts))
            {
                _liveVideoCts = null;
            }

            cts.Dispose();
        }
    }

    private void UpdateLiveControlsVisual()
    {
        bool isPlaying = _livePlaybackState.IsPlaying;
        bool isMuted = _livePlaybackState.IsMuted;
        LiveAudioToggleIcon.Glyph = isMuted ? "\uE74F" : "\uE767";
        string label = isMuted ? "Unmute Live Photo" : "Mute Live Photo";
        Microsoft.UI.Xaml.Automation.AutomationProperties.SetName(LiveAudioToggleButton, label);
        ToolTipService.SetToolTip(LiveAudioToggleButton, label);
        LiveAudioToggleButton.Visibility = isPlaying ? Visibility.Visible : Visibility.Collapsed;
        GalleryLiveBadgeIcon.Glyph = isPlaying ? "\uE768" : "\uE91F";
    }

    private void StopLiveVideoPlayback()
    {
        CancellationTokenSource? cts = _liveVideoCts;
        _liveVideoCts = null;
        if (cts is not null)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }
        }

        global::Windows.Media.Playback.MediaPlayer? player = _liveMediaPlayer;
        global::Windows.Media.Core.MediaSource? source = _liveMediaSource;
        _liveMediaPlayer = null;
        _liveMediaSource = null;
        _livePlaybackState.EndPlayback();

        try
        {
            GalleryLiveVideoPlayer.Visibility = Visibility.Collapsed;
            GalleryLiveVideoPlayer.SetMediaPlayer(null);
        }
        catch
        {
        }

        if (player is not null)
        {
            try
            {
                player.Pause();
                player.Source = null;
                player.Dispose();
            }
            catch
            {
            }
        }

        if (source is not null)
        {
            try
            {
                source.Dispose();
            }
            catch
            {
            }
        }

        LiveAudioToggleButton.Visibility = Visibility.Collapsed;
        GalleryLiveBadgeIcon.Glyph = "\uE91F";
    }

    private void CloseGallery()
    {
        if (_isClosing || _cleanedUp)
        {
            return;
        }

        _isClosing = true;

        var sb = new Storyboard();
        var duration = TimeSpan.FromMilliseconds(_animationsEnabled ? 140 : 100);
        var fade = new DoubleAnimation
        {
            To = 0.0,
            Duration = duration,
            EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn },
        };
        Storyboard.SetTarget(fade, GalleryRootGrid);
        Storyboard.SetTargetProperty(fade, "Opacity");
        sb.Children.Add(fade);

        if (_animationsEnabled)
        {
            (double endScale, double offsetX, double offsetY) = ComputeOriginTransform();
            var sx = new DoubleAnimation { To = endScale, Duration = duration, EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn } };
            Storyboard.SetTarget(sx, GalleryScaleTransform);
            Storyboard.SetTargetProperty(sx, "ScaleX");
            sb.Children.Add(sx);

            var sy = new DoubleAnimation { To = endScale, Duration = duration, EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn } };
            Storyboard.SetTarget(sy, GalleryScaleTransform);
            Storyboard.SetTargetProperty(sy, "ScaleY");
            sb.Children.Add(sy);

            var tx = new DoubleAnimation { To = offsetX, Duration = duration, EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn } };
            Storyboard.SetTarget(tx, GalleryTranslateTransform);
            Storyboard.SetTargetProperty(tx, "X");
            sb.Children.Add(tx);

            var ty = new DoubleAnimation { To = offsetY, Duration = duration, EasingFunction = new CubicEase { EasingMode = EasingMode.EaseIn } };
            Storyboard.SetTarget(ty, GalleryTranslateTransform);
            Storyboard.SetTargetProperty(ty, "Y");
            sb.Children.Add(ty);
        }

        sb.Completed += (_, _) =>
        {
            Cleanup();
            Hide();
        };
        sb.Begin();
    }

    private static bool HasActiveModifierKeys()
    {
        static bool IsDown(global::Windows.System.VirtualKey key) =>
            (InputKeyboardSource.GetKeyStateForCurrentThread(key) & global::Windows.UI.Core.CoreVirtualKeyStates.Down) ==
            global::Windows.UI.Core.CoreVirtualKeyStates.Down;

        return IsDown(global::Windows.System.VirtualKey.Control)
            || IsDown(global::Windows.System.VirtualKey.Menu)
            || IsDown(global::Windows.System.VirtualKey.LeftWindows)
            || IsDown(global::Windows.System.VirtualKey.RightWindows);
    }

    private void CancelActiveLoad()
    {
        CancellationTokenSource? cts = _loadCts;
        _loadCts = null;
        if (cts is not null)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
                // Ignore if already disposed.
            }
        }
    }

    private void Cleanup()
    {
        if (_cleanedUp)
        {
            return;
        }

        _cleanedUp = true;
        G2CornerClipHelper.DetachContinuousCornerClip(GalleryRootGrid);
        CancelActiveLoad();
        StopLiveVideoPlayback();
        LoadingRing.IsActive = false;
        LoadingRing.Visibility = Visibility.Collapsed;
        ExpiredPlaceholderPanel.Visibility = Visibility.Collapsed;
        GalleryImage.Source = null;
        _loadedImages.Clear();
        _failedIds.Clear();
        _expiredIds.Clear();
        foreach (byte[] buf in _ephemeralBuffers.Values)
        {
            Array.Clear(buf, 0, buf.Length);
        }

        _ephemeralBuffers.Clear();
        _onCleanup?.Invoke();
    }
}
