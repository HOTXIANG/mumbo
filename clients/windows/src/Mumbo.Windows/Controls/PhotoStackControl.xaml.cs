using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Services;

namespace Mumbo.Windows.Controls;

/// <summary>Event args carrying gallery attachment group, selected index, and originating bounds.</summary>
public sealed record PhotoStackGalleryEventArgs(
    IReadOnlyList<string> AttachmentIds,
    int InitialIndex,
    global::Windows.Foundation.Rect? OriginBounds,
    Control OriginElement);

/// <summary>
/// Replicates Apple's <c>IMessagePhotoStackView</c> (<c>docs/ui-reference/imessage-chat/</c>):
/// <list type="bullet">
/// <item>Single image: frameless edge-to-edge aspect-fitted card (max 280x240, 0.75px inner stroke).</item>
/// <item>2+ images: default fanned Photo Stack (up to 4 layers, ±3°–6° alternating tilt, depth shadow,
/// dark-frosted <c>1 / N</c> badge, swipe/chevron/arrow/wheel cycling) with one-click 2-column Grid toggle.</item>
/// <item>Keyboard accessible: <c>Left</c>/<c>Right</c> cycles stack, <c>Space</c> opens Quick Look gallery.</item>
/// </list>
/// </summary>
public sealed partial class PhotoStackControl : UserControl
{
    private sealed record GridTileOverlayRefs(
        Button TileButton,
        Border DownloadingBadge,
        ProgressRing DownloadingRing,
        Button RetryButton,
        int Index,
        int Total);

    private readonly List<string> _attachmentIds = new();
    private readonly Dictionary<string, BitmapImage> _bitmapCache = new(StringComparer.Ordinal);
    private readonly Dictionary<string, byte[]> _thumbBytesCache = new(StringComparer.Ordinal);
    private readonly Dictionary<string, (global::Windows.UI.Color Top, global::Windows.UI.Color Bottom)> _cornerColorCache =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, OriginalDownloadState> _originalStates = new(StringComparer.Ordinal);
    private readonly Dictionary<string, GridTileOverlayRefs> _gridTileOverlays = new(StringComparer.Ordinal);
    private readonly HashSet<string> _failedIds = new(StringComparer.Ordinal);
    private readonly List<CancellationTokenSource> _activeLoads = new();

    private Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? _loadBytesAsync;
    private Func<string, AttachmentResponse?>? _metadataProvider;
    private Func<string, OriginalDownloadState>? _originalStateProvider;
    private Func<string, byte[]?>? _originalBytesProvider;
    private int _currentIndex;
    private bool _isGridMode;
    private bool _animationsEnabled = true;
    private bool _isLightTheme;
    private bool _isPointerOver;
    private bool _isDisposed;
    private bool _isDragActive;
    private bool _showSingleImageTail;
    private bool _singleTailOnRight = true;
    private bool _suppressNextTap;
    private bool _isPointerDragging;
    private uint? _capturedPointerId;
    private global::Windows.Foundation.Point _pointerDragStart;
    private PhotoStackDragAxis _lockedDragAxis = PhotoStackDragAxis.Undecided;
    private double _cumulativeSwipeX;
    private double _cumulativeSwipeY;
    private double _wheelAccumulatedDelta;
    private long _lastWheelEventMs;
    private long _lastWheelStepMs;
    private TranslateTransform? _topCardTranslate;
    private RotateTransform? _topCardRotate;
    private TranslateTransform? _topShadowTranslate;
    private RotateTransform? _topShadowRotate;
    private Microsoft.UI.Xaml.Media.Animation.Storyboard? _chevronStoryboard;
    private Microsoft.UI.Xaml.Media.Animation.Storyboard? _snapBackStoryboard;

    // Theme-aware brushes (refreshed on ActualThemeChanged)
    private SolidColorBrush _placeholderBg = null!;
    private SolidColorBrush _singleStrokeBrush = null!;
    private SolidColorBrush _stackShadowBrush = null!;
    private SolidColorBrush _mutedTextBrush = null!;
    private SolidColorBrush _gridHeaderBg = null!;
    private SolidColorBrush _gridHeaderBorder = null!;
    private SolidColorBrush _gridHeaderFg = null!;
    private SolidColorBrush _cardBorderBrush = null!;

    public PhotoStackControl()
    {
        InitializeComponent();
        ApplyThemeBrushes();
        ActualThemeChanged += PhotoStackControl_ActualThemeChanged;
    }

    /// <summary>Raised when the user clicks an image/stack or presses Space to open Quick Look.</summary>
    public event EventHandler<PhotoStackGalleryEventArgs>? GalleryRequested;

    /// <summary>Raised while a horizontal card-swipe drag is active so the timeline suppresses timestamp swipe.</summary>
    public event EventHandler<bool>? DragActiveChanged;

    /// <summary>Raised when pointer hover or drag engages/releases on this Photo Stack.</summary>
    public event EventHandler<bool>? InteractionLockChanged;

    /// <summary>Raised on hover to prefetch <c>AttachmentVariant.Original</c> before opening Quick Look.</summary>
    public event EventHandler<string>? PrefetchRequested;

    /// <summary>Raised when the user clicks the Retry pill or card on a failed <c>.original</c> download.</summary>
    public event EventHandler<string>? RetryOriginalRequested;

    /// <summary>Raised when the user activates an <c>Idle</c> image to re-enqueue its <c>.original</c> download.</summary>
    public event EventHandler<string>? EnqueueOriginalRequested;

    /// <summary>Raised when this control gains or loses keyboard focus.</summary>
    public event EventHandler<bool>? MediaFocusChanged;

    /// <summary>Gets whether this control currently holds keyboard focus.</summary>
    public bool IsMediaFocused { get; private set; }

    /// <summary>Gets the safely clamped active card index.</summary>
    public int CurrentIndex => PhotoStackMath.ClampIndex(_currentIndex, _attachmentIds.Count);

    /// <summary>Gets whether the control is displaying the 2-column Grid layout.</summary>
    public bool IsGridMode => _isGridMode;

    /// <summary>Binds attachment IDs, loader callbacks, animation preference, and optional <c>.original</c> state provider.</summary>
    public void Configure(
        IReadOnlyList<string> attachmentIds,
        Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? loadBytesAsync,
        Func<string, AttachmentResponse?>? metadataProvider,
        bool animationsEnabled = true,
        Func<string, OriginalDownloadState>? originalStateProvider = null,
        Func<string, byte[]?>? originalBytesProvider = null)
    {
        ArgumentNullException.ThrowIfNull(attachmentIds);
        CancelPendingLoads();
        _isDisposed = false;

        _attachmentIds.Clear();
        _attachmentIds.AddRange(attachmentIds);
        _loadBytesAsync = loadBytesAsync;
        _metadataProvider = metadataProvider;
        _originalStateProvider = originalStateProvider;
        _originalBytesProvider = originalBytesProvider;
        _animationsEnabled = animationsEnabled;
        _currentIndex = PhotoStackMath.ClampIndex(_currentIndex, _attachmentIds.Count);

        _originalStates.Clear();
        if (_originalStateProvider is not null)
        {
            foreach (string id in _attachmentIds)
            {
                _originalStates[id] = _originalStateProvider(id);
            }
        }

        RenderCurrentMode();
        UpdateAccessibilityName();
    }

    /// <summary>Configures whether a single-image card renders the curved iMessage tail with corner color sampling.</summary>
    public void SetShowSingleImageTail(bool showTail, bool isPhysicalRight)
    {
        _showSingleImageTail = showTail;
        _singleTailOnRight = isPhysicalRight;
        if (!_isDisposed && _attachmentIds.Count == 1)
        {
            UpdateSingleImageTail(_attachmentIds[0]);
        }
    }

    /// <summary>
    /// Incrementally updates a single attachment's <c>.original</c> download badge and accessibility
    /// metadata without discarding cached thumbnails or resetting stack/grid UI state.
    /// </summary>
    public void UpdateOriginalDownloadState(string attachmentId, OriginalDownloadState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        if (_isDisposed || !_attachmentIds.Contains(attachmentId, StringComparer.Ordinal))
        {
            return;
        }

        _originalStates[attachmentId] = state;

        if (_attachmentIds.Count == 1)
        {
            ApplyBadgeVisual(SingleDownloadingBadge, SingleDownloadingRing, SingleRetryButton, state);
            UpdateSingleAccessibility(state);
            return;
        }

        if (_isGridMode)
        {
            if (_gridTileOverlays.TryGetValue(attachmentId, out GridTileOverlayRefs? refs))
            {
                ApplyBadgeVisual(refs.DownloadingBadge, refs.DownloadingRing, refs.RetryButton, state);
                UpdateGridTileAccessibility(refs, state);
            }
        }
        else
        {
            string? topId = CurrentAttachmentId;
            if (string.Equals(topId, attachmentId, StringComparison.Ordinal))
            {
                ApplyBadgeVisual(StackDownloadingBadge, StackDownloadingRing, StackRetryButton, state);
            }
        }

        UpdateAccessibilityName();
    }

    private OriginalDownloadState GetOriginalState(string attachmentId)
    {
        if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? state))
        {
            return state;
        }

        if (_originalStateProvider is not null)
        {
            OriginalDownloadState queried = _originalStateProvider(attachmentId);
            _originalStates[attachmentId] = queried;
            return queried;
        }

        return OriginalDownloadState.Idle;
    }

    private string? CurrentAttachmentId =>
        _attachmentIds.Count == 0
            ? null
            : _attachmentIds[PhotoStackMath.ClampIndex(_currentIndex, _attachmentIds.Count)];

    private static void ApplyBadgeVisual(
        Border downloadingBadge,
        ProgressRing downloadingRing,
        Button retryButton,
        OriginalDownloadState state)
    {
        switch (state.Status)
        {
            case OriginalDownloadStatus.Downloading:
                downloadingBadge.Visibility = Visibility.Visible;
                downloadingRing.IsActive = true;
                retryButton.Visibility = Visibility.Collapsed;
                break;

            case OriginalDownloadStatus.Failed:
                downloadingBadge.Visibility = Visibility.Collapsed;
                downloadingRing.IsActive = false;
                retryButton.Visibility = Visibility.Visible;
                string tooltip = string.IsNullOrWhiteSpace(state.ErrorMessage)
                    ? "Retry downloading full-resolution image"
                    : $"{state.ErrorMessage} — click to retry";
                ToolTipService.SetToolTip(retryButton, tooltip);
                break;

            case OriginalDownloadStatus.Idle:
            case OriginalDownloadStatus.Ready:
            default:
                // CRITICAL: Idle (including after LRU eviction) shows NO perpetual spinner.
                downloadingBadge.Visibility = Visibility.Collapsed;
                downloadingRing.IsActive = false;
                retryButton.Visibility = Visibility.Collapsed;
                break;
        }
    }

    /// <summary>Updates the active animation preference without discarding cached bitmaps.</summary>
    public void SetAnimationsEnabled(bool animationsEnabled)
    {
        if (_animationsEnabled == animationsEnabled)
        {
            return;
        }

        _animationsEnabled = animationsEnabled;
        if (_attachmentIds.Count >= 2 && !_isGridMode)
        {
            RenderStackDeck();
        }
    }

    /// <summary>Cancels all in-flight thumbnail downloads and releases decoded bitmap references.</summary>
    public void CancelPendingLoads()
    {
        _isDisposed = true;
        // Single-owner CTS disposal: only cancel here; LoadThumbnailAsync disposes in its finally.
        foreach (CancellationTokenSource cts in _activeLoads)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }
        }

        _chevronStoryboard?.Stop();
        _chevronStoryboard = null;
        _snapBackStoryboard?.Stop();
        _snapBackStoryboard = null;
        _topCardTranslate = null;
        _topCardRotate = null;
        _topShadowTranslate = null;
        _topShadowRotate = null;
        _activeLoads.Clear();
        SingleDownloadingRing.IsActive = false;
        SingleDownloadingBadge.Visibility = Visibility.Collapsed;
        SingleRetryButton.Visibility = Visibility.Collapsed;
        SingleImageTailPath.Visibility = Visibility.Collapsed;
        StackDownloadingRing.IsActive = false;
        StackDownloadingBadge.Visibility = Visibility.Collapsed;
        StackRetryButton.Visibility = Visibility.Collapsed;
        SingleImageView.Source = null;
        StackDeckCanvas.Children.Clear();
        PhotoGridContainer.Children.Clear();
        PhotoGridContainer.RowDefinitions.Clear();
        _gridTileOverlays.Clear();
        _originalStates.Clear();
        _bitmapCache.Clear();
        _thumbBytesCache.Clear();
        _cornerColorCache.Clear();
        _failedIds.Clear();
    }

    private void PhotoStackControl_ActualThemeChanged(FrameworkElement sender, object args)
    {
        bool nextLight = ActualTheme == ElementTheme.Light;
        if (nextLight == _isLightTheme)
        {
            return;
        }

        ApplyThemeBrushes();
        if (!_isDisposed && _attachmentIds.Count > 0)
        {
            RenderCurrentMode();
        }
    }

    private void ApplyThemeBrushes()
    {
        _isLightTheme = ActualTheme == ElementTheme.Light;
        if (_isLightTheme)
        {
            _placeholderBg = BrushFromArgb(0xE8, 0xEC, 0xEC, 0xF0);
            _singleStrokeBrush = BrushFromArgb(0x14, 0x00, 0x00, 0x00);
            _stackShadowBrush = BrushFromArgb(0x24, 0x00, 0x00, 0x00);
            _mutedTextBrush = BrushFromArgb(0x99, 0x3C, 0x3C, 0x43);
            _gridHeaderBg = BrushFromArgb(0x14, 0x00, 0x00, 0x00);
            _gridHeaderBorder = BrushFromArgb(0x1A, 0x00, 0x00, 0x00);
            _gridHeaderFg = BrushFromArgb(0xFF, 0x1C, 0x1C, 0x1E);
            _cardBorderBrush = BrushFromArgb(0x24, 0x00, 0x00, 0x00);
        }
        else
        {
            _placeholderBg = BrushFromArgb(0x99, 0x2C, 0x2C, 0x30);
            _singleStrokeBrush = BrushFromArgb(0x24, 0xFF, 0xFF, 0xFF);
            _stackShadowBrush = BrushFromArgb(0x59, 0x00, 0x00, 0x00);
            _mutedTextBrush = BrushFromArgb(0xB3, 0xEB, 0xEB, 0xF5);
            _gridHeaderBg = BrushFromArgb(0x26, 0xFF, 0xFF, 0xFF);
            _gridHeaderBorder = BrushFromArgb(0x2E, 0xFF, 0xFF, 0xFF);
            _gridHeaderFg = BrushFromArgb(0xFF, 0xF5, 0xF5, 0xF7);
            _cardBorderBrush = BrushFromArgb(0x2E, 0xFF, 0xFF, 0xFF);
        }

        SingleImageBorder.Background = _placeholderBg;
        SingleImageBorder.BorderBrush = _singleStrokeBrush;
        SingleFailureIcon.Foreground = _mutedTextBrush;
        SingleFailureText.Foreground = _mutedTextBrush;
        SingleLoadingRing.Foreground = _gridHeaderFg;

        GridCountPill.Background = _gridHeaderBg;
        GridCountPill.BorderBrush = _gridHeaderBorder;
        GridCountPill.BorderThickness = new Thickness(1);
        GridCountText.Foreground = _gridHeaderFg;

        SwitchToStackButton.Background = _gridHeaderBg;
        SwitchToStackButton.BorderBrush = _gridHeaderBorder;
        SwitchToStackIcon.Foreground = _gridHeaderFg;
    }

    private void RenderCurrentMode()
    {
        if (_attachmentIds.Count == 0)
        {
            SingleImageContainer.Visibility = Visibility.Collapsed;
            StackModeRoot.Visibility = Visibility.Collapsed;
            GridModeRoot.Visibility = Visibility.Collapsed;
            return;
        }

        if (_attachmentIds.Count == 1)
        {
            StackModeRoot.Visibility = Visibility.Collapsed;
            GridModeRoot.Visibility = Visibility.Collapsed;
            SingleImageContainer.Visibility = Visibility.Visible;
            RenderSingleImage(_attachmentIds[0]);
            return;
        }

        SingleImageContainer.Visibility = Visibility.Collapsed;
        if (_isGridMode)
        {
            StackModeRoot.Visibility = Visibility.Collapsed;
            GridModeRoot.Visibility = Visibility.Visible;
            RenderGridMode();
        }
        else
        {
            GridModeRoot.Visibility = Visibility.Collapsed;
            StackModeRoot.Visibility = Visibility.Visible;
            RenderStackDeck();
        }
    }

    private void RenderSingleImage(string attachmentId)
    {
        AttachmentResponse? meta = _metadataProvider?.Invoke(attachmentId);
        (double width, double height) = meta is { Width: > 0, Height: > 0 }
            ? ComputeFittedSize(meta.Width, meta.Height, PhotoStackMetrics.SingleImageMaxWidth, PhotoStackMetrics.SingleImageMaxHeight)
            : (200.0, 150.0);

        SingleImageBorder.Width = width;
        SingleImageBorder.Height = height;
        SingleImageStage.Width = width;
        SingleImageStage.Height = height;
        SingleImageView.Width = width;
        SingleImageView.Height = height;
        SingleImageButton.ContextFlyout = BuildPhotoContextFlyout(0, SingleImageButton, includeLayoutToggle: false);
        UpdateSingleImageTail(attachmentId);

        OriginalDownloadState origState = GetOriginalState(attachmentId);
        ApplyBadgeVisual(SingleDownloadingBadge, SingleDownloadingRing, SingleRetryButton, origState);
        UpdateSingleAccessibility(origState);

        if (_bitmapCache.TryGetValue(attachmentId, out BitmapImage? cached))
        {
            SingleImageView.Source = cached;
            SingleImageView.Visibility = Visibility.Visible;
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            SingleFailurePanel.Visibility = Visibility.Collapsed;
            UpdateSingleImageTail(attachmentId);
            return;
        }

        if (_failedIds.Contains(attachmentId))
        {
            SingleImageView.Visibility = Visibility.Collapsed;
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            SingleFailurePanel.Visibility = Visibility.Visible;
            SingleImageTailPath.Visibility = Visibility.Collapsed;
            return;
        }

        SingleImageView.Visibility = Visibility.Collapsed;
        SingleFailurePanel.Visibility = Visibility.Collapsed;
        SingleLoadingRing.IsActive = true;
        SingleLoadingRing.Visibility = Visibility.Visible;

        _ = LoadThumbnailAsync(attachmentId, bitmap =>
        {
            if (bitmap.PixelWidth > 0 && bitmap.PixelHeight > 0)
            {
                (double fittedW, double fittedH) = ComputeFittedSize(
                    bitmap.PixelWidth,
                    bitmap.PixelHeight,
                    PhotoStackMetrics.SingleImageMaxWidth,
                    PhotoStackMetrics.SingleImageMaxHeight);
                SingleImageBorder.Width = fittedW;
                SingleImageBorder.Height = fittedH;
                SingleImageStage.Width = fittedW;
                SingleImageStage.Height = fittedH;
                SingleImageView.Width = fittedW;
                SingleImageView.Height = fittedH;
            }

            SingleImageView.Source = bitmap;
            SingleImageView.Visibility = Visibility.Visible;
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            UpdateSingleImageTail(attachmentId);
        }, () =>
        {
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            SingleFailurePanel.Visibility = Visibility.Visible;
            SingleImageTailPath.Visibility = Visibility.Collapsed;
        });
    }

    private void UpdateSingleImageTail(string attachmentId)
    {
        if (!_showSingleImageTail || _attachmentIds.Count != 1 || _failedIds.Contains(attachmentId))
        {
            SingleImageTailPath.Visibility = Visibility.Collapsed;
            SingleImageButton.Margin = new Thickness(0);
            return;
        }

        double tailW = IMessageBubbleMetrics.TailWidth;
        double tailH = IMessageBubbleMetrics.TailHeight;
        SingleImageButton.Margin = _singleTailOnRight
            ? new Thickness(0, 0, tailW - 1.0, 0)
            : new Thickness(tailW - 1.0, 0, 0, 0);

        SingleImageTailPath.HorizontalAlignment = _singleTailOnRight
            ? HorizontalAlignment.Right
            : HorizontalAlignment.Left;
        SingleImageTailPath.VerticalAlignment = VerticalAlignment.Bottom;
        SingleImageTailPath.Width = tailW + 6.0;
        SingleImageTailPath.Height = tailH + 2.0;
        SingleImageTailPath.Data = BuildSingleImageTailGeometry(tailW, tailH, _singleTailOnRight);

        string cacheKey = $"{attachmentId}-{(_singleTailOnRight ? "R" : "L")}";
        if (_cornerColorCache.TryGetValue(cacheKey, out var cachedColors))
        {
            ApplySingleTailGradient(cachedColors.Top, cachedColors.Bottom);
            SingleImageTailPath.Visibility = Visibility.Visible;
            return;
        }

        ApplySingleTailGradient(
            global::Windows.UI.Color.FromArgb(0x47, 0x8E, 0x8E, 0x93),
            global::Windows.UI.Color.FromArgb(0x61, 0x8E, 0x8E, 0x93));
        SingleImageTailPath.Visibility = Visibility.Visible;

        if (_thumbBytesCache.TryGetValue(attachmentId, out byte[]? bytes))
        {
            _ = SampleCornerColorsAsync(attachmentId, bytes, _singleTailOnRight, cacheKey);
        }
    }

    private void ApplySingleTailGradient(global::Windows.UI.Color topColor, global::Windows.UI.Color bottomColor)
    {
        var brush = new LinearGradientBrush
        {
            StartPoint = new global::Windows.Foundation.Point(0.5, 0.0),
            EndPoint = new global::Windows.Foundation.Point(0.5, 1.0),
        };
        brush.GradientStops.Add(new GradientStop { Color = topColor, Offset = 0.0 });
        brush.GradientStops.Add(new GradientStop { Color = bottomColor, Offset = 1.0 });
        SingleImageTailPath.Fill = brush;
    }

    private async Task SampleCornerColorsAsync(
        string attachmentId,
        byte[] imageBytes,
        bool isPhysicalRight,
        string cacheKey)
    {
        try
        {
            using var mem = new global::Windows.Storage.Streams.InMemoryRandomAccessStream();
            using (var writer = new global::Windows.Storage.Streams.DataWriter(mem.GetOutputStreamAt(0)))
            {
                writer.WriteBytes(imageBytes);
                await writer.StoreAsync();
                await writer.FlushAsync();
                writer.DetachStream();
            }

            mem.Seek(0);
            global::Windows.Graphics.Imaging.BitmapDecoder decoder =
                await global::Windows.Graphics.Imaging.BitmapDecoder.CreateAsync(mem);
            global::Windows.Graphics.Imaging.PixelDataProvider pixelProvider =
                await decoder.GetPixelDataAsync(
                    global::Windows.Graphics.Imaging.BitmapPixelFormat.Bgra8,
                    global::Windows.Graphics.Imaging.BitmapAlphaMode.Straight,
                    new global::Windows.Graphics.Imaging.BitmapTransform(),
                    global::Windows.Graphics.Imaging.ExifOrientationMode.RespectExifOrientation,
                    global::Windows.Graphics.Imaging.ColorManagementMode.DoNotColorManage);
            byte[] pixels = pixelProvider.DetachPixelData();
            int w = (int)decoder.OrientedPixelWidth;
            int h = (int)decoder.OrientedPixelHeight;

            if (PhotoStackCornerColorMath.TrySampleBottomCornerBgra8(
                    pixels,
                    w,
                    h,
                    isPhysicalRight,
                    out var topRgb,
                    out var bottomRgb,
                    PhotoStackCornerColorMath.DefaultSampleSize))
            {
                var topColor = global::Windows.UI.Color.FromArgb(0xFF, topRgb.R, topRgb.G, topRgb.B);
                var bottomColor = global::Windows.UI.Color.FromArgb(0xFF, bottomRgb.R, bottomRgb.G, bottomRgb.B);
                _cornerColorCache[cacheKey] = (topColor, bottomColor);
                if (!_isDisposed && _attachmentIds.Count == 1
                    && string.Equals(_attachmentIds[0], attachmentId, StringComparison.Ordinal)
                    && _singleTailOnRight == isPhysicalRight)
                {
                    ApplySingleTailGradient(topColor, bottomColor);
                }
            }
        }
        catch
        {
            // Keep neutral fallback tail gradient if image corner sampling fails.
        }
    }

    private static PathGeometry BuildSingleImageTailGeometry(double tailW, double tailH, bool tailOnRight)
    {
        double totalW = tailW + 6.0;
        double h = tailH + 2.0;
        global::Windows.Foundation.Point Pt(double x, double y) =>
            new(tailOnRight ? x : totalW - x, y);

        var fig = new PathFigure
        {
            StartPoint = Pt(0.0, 0.0),
            IsClosed = true,
            IsFilled = true,
        };
        fig.Segments.Add(new LineSegment { Point = Pt(6.0, 0.0) });
        fig.Segments.Add(new BezierSegment
        {
            Point1 = Pt(6.0, h * 0.45),
            Point2 = Pt(6.0 + tailW * 0.52, h * 0.78),
            Point3 = Pt(totalW, h - 0.5),
        });
        fig.Segments.Add(new BezierSegment
        {
            Point1 = Pt(6.0 + tailW * 0.45, h + 0.25),
            Point2 = Pt(5.2, h - 1.0),
            Point3 = Pt(2.5, h - 1.5),
        });
        fig.Segments.Add(new LineSegment { Point = Pt(0.0, h - 1.5) });

        var geom = new PathGeometry();
        geom.Figures.Add(fig);
        return geom;
    }

    private MenuFlyout BuildPhotoContextFlyout(int index, Control originControl, bool includeLayoutToggle)
    {
        var menu = new MenuFlyout();
        var copyItem = new MenuFlyoutItem
        {
            Text = "Copy Image",
            Icon = new FontIcon { Glyph = "\uE8C8" },
        };
        copyItem.Click += (_, _) => _ = CopyImageAtIndexAsync(index);
        menu.Items.Add(copyItem);

        var quickLookItem = new MenuFlyoutItem
        {
            Text = "Open in Quick Look",
            Icon = new FontIcon { Glyph = "\uE8A7" },
        };
        quickLookItem.Click += (_, _) => RaiseGalleryRequest(index, originControl);
        menu.Items.Add(quickLookItem);

        if (includeLayoutToggle && _attachmentIds.Count >= 2)
        {
            menu.Items.Add(new MenuFlyoutSeparator());
            var toggleItem = new MenuFlyoutItem
            {
                Text = _isGridMode ? "Show as Stack" : "Show as Grid",
                Icon = new FontIcon { Glyph = _isGridMode ? "\uE8F1" : "\uE80A" },
            };
            toggleItem.Click += (_, _) =>
            {
                _isGridMode = !_isGridMode;
                RenderCurrentMode();
            };
            menu.Items.Add(toggleItem);
        }

        return menu;
    }

    private async Task CopyImageAtIndexAsync(int index)
    {
        if (_attachmentIds.Count == 0)
        {
            return;
        }

        int safeIndex = PhotoStackMath.ClampIndex(index, _attachmentIds.Count);
        string attachmentId = _attachmentIds[safeIndex];
        byte[]? bytes = _originalBytesProvider?.Invoke(attachmentId);
        if (bytes is not { Length: > 0 } && _thumbBytesCache.TryGetValue(attachmentId, out byte[]? thumbBytes))
        {
            bytes = thumbBytes;
        }

        if (bytes is not { Length: > 0 })
        {
            return;
        }

        try
        {
            var stream = new global::Windows.Storage.Streams.InMemoryRandomAccessStream();
            using (var writer = new global::Windows.Storage.Streams.DataWriter(stream.GetOutputStreamAt(0)))
            {
                writer.WriteBytes(bytes);
                await writer.StoreAsync();
                await writer.FlushAsync();
                writer.DetachStream();
            }

            stream.Seek(0);
            var package = new global::Windows.ApplicationModel.DataTransfer.DataPackage();
            package.SetBitmap(global::Windows.Storage.Streams.RandomAccessStreamReference.CreateFromStream(stream));
            global::Windows.ApplicationModel.DataTransfer.Clipboard.SetContent(package);
        }
        catch
        {
            // Clipboard access may be unavailable in restricted/headless sessions.
        }
    }

    private void RenderStackDeck()
    {
        _snapBackStoryboard?.Stop();
        _snapBackStoryboard = null;
        _topCardTranslate = null;
        _topCardRotate = null;
        _topShadowTranslate = null;
        _topShadowRotate = null;

        StackDeckCanvas.Children.Clear();
        int count = _attachmentIds.Count;
        if (count == 0)
        {
            return;
        }

        _currentIndex = PhotoStackMath.ClampIndex(_currentIndex, count);
        StackCounterText.Text = PhotoStackMath.FormatCounterBadge(_currentIndex, count);
        StackModeRoot.ContextFlyout = BuildPhotoContextFlyout(_currentIndex, this, includeLayoutToggle: true);
        UpdateHoverChevrons();
        if (CurrentAttachmentId is string activeTopId)
        {
            ApplyBadgeVisual(StackDownloadingBadge, StackDownloadingRing, StackRetryButton, GetOriginalState(activeTopId));
        }

        IReadOnlyList<(int AttachmentIndex, int LayerDepth)> layers =
            PhotoStackMath.ComputeVisibleLayerOrder(_currentIndex, count, PhotoStackMetrics.MaxVisibleLayers);

        foreach ((int attachmentIndex, int depth) in layers)
        {
            string attachmentId = _attachmentIds[attachmentIndex];
            double angle = PhotoStackMath.GetLayerAngleDegrees(depth, _animationsEnabled);
            (double offsetX, double offsetY) = PhotoStackMath.GetLayerOffset(depth, _animationsEnabled);
            double scale = PhotoStackMath.GetLayerScale(depth);

            var rotateTransform = new RotateTransform { Angle = angle };
            var translateTransform = new TranslateTransform { X = offsetX, Y = offsetY };
            var transformGroup = new TransformGroup();
            transformGroup.Children.Add(new ScaleTransform { ScaleX = scale, ScaleY = scale });
            transformGroup.Children.Add(rotateTransform);
            transformGroup.Children.Add(translateTransform);

            var shadowRotate = new RotateTransform { Angle = angle };
            var shadowTranslate = new TranslateTransform { X = offsetX, Y = offsetY + 4.0 };
            var shadowBorder = new Border
            {
                Width = PhotoStackMetrics.StackCardMaxWidth,
                Height = PhotoStackMetrics.StackCardMaxHeight,
                CornerRadius = new CornerRadius(PhotoStackMetrics.StackCornerRadius),
                Background = _stackShadowBrush,
                IsHitTestVisible = false,
                RenderTransformOrigin = new global::Windows.Foundation.Point(0.5, 0.5),
                RenderTransform = new TransformGroup
                {
                    Children =
                    {
                        new ScaleTransform { ScaleX = scale, ScaleY = scale },
                        shadowRotate,
                        shadowTranslate,
                    },
                },
                Opacity = depth == 0 ? 0.55 : 0.30,
            };
            StackDeckCanvas.Children.Add(shadowBorder);

            if (depth == 0)
            {
                _topCardRotate = rotateTransform;
                _topCardTranslate = translateTransform;
                _topShadowRotate = shadowRotate;
                _topShadowTranslate = shadowTranslate;
            }

            var cardGrid = new Grid
            {
                Background = _placeholderBg,
            };

            var img = new Image
            {
                Stretch = Stretch.UniformToFill,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed,
            };

            var ring = new ProgressRing
            {
                Width = 20,
                Height = 20,
                IsActive = false,
                Foreground = _gridHeaderFg,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed,
            };

            var failIcon = new FontIcon
            {
                Glyph = "\uEB9F",
                FontSize = 20,
                Foreground = _mutedTextBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed,
            };

            cardGrid.Children.Add(img);
            cardGrid.Children.Add(ring);
            cardGrid.Children.Add(failIcon);

            var cardBorder = new Border
            {
                Width = PhotoStackMetrics.StackCardMaxWidth,
                Height = PhotoStackMetrics.StackCardMaxHeight,
                CornerRadius = new CornerRadius(PhotoStackMetrics.StackCornerRadius),
                BorderBrush = _cardBorderBrush,
                BorderThickness = new Thickness(1),
                Background = _placeholderBg,
                RenderTransformOrigin = new global::Windows.Foundation.Point(0.5, 0.5),
                RenderTransform = transformGroup,
                Child = cardGrid,
            };

            StackDeckCanvas.Children.Add(cardBorder);

            if (_bitmapCache.TryGetValue(attachmentId, out BitmapImage? cached))
            {
                img.Source = cached;
                img.Visibility = Visibility.Visible;
            }
            else if (_failedIds.Contains(attachmentId))
            {
                failIcon.Visibility = Visibility.Visible;
            }
            else
            {
                ring.IsActive = true;
                ring.Visibility = Visibility.Visible;
                _ = LoadThumbnailAsync(attachmentId, bitmap =>
                {
                    img.Source = bitmap;
                    img.Visibility = Visibility.Visible;
                    ring.IsActive = false;
                    ring.Visibility = Visibility.Collapsed;
                }, () =>
                {
                    ring.IsActive = false;
                    ring.Visibility = Visibility.Collapsed;
                    failIcon.Visibility = Visibility.Visible;
                });
            }
        }
    }

    private void RenderGridMode()
    {
        PhotoGridContainer.Children.Clear();
        PhotoGridContainer.RowDefinitions.Clear();
        _gridTileOverlays.Clear();

        int count = _attachmentIds.Count;
        GridCountText.Text = $"{count} photos";

        int rowCount = (count + 1) / 2;
        for (int r = 0; r < rowCount; r++)
        {
            PhotoGridContainer.RowDefinitions.Add(new RowDefinition { Height = GridLength.Auto });
        }

        for (int i = 0; i < count; i++)
        {
            int capturedIndex = i;
            string attachmentId = _attachmentIds[i];

            var tileGrid = new Grid
            {
                Width = PhotoStackMetrics.GridTileWidth,
                Height = PhotoStackMetrics.GridTileHeight,
                Background = _placeholderBg,
            };

            var img = new Image
            {
                Stretch = Stretch.UniformToFill,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed,
            };

            var ring = new ProgressRing
            {
                Width = 18,
                Height = 18,
                IsActive = false,
                Foreground = _gridHeaderFg,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed,
            };

            var failIcon = new FontIcon
            {
                Glyph = "\uEB9F",
                FontSize = 18,
                Foreground = _mutedTextBrush,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Visibility = Visibility.Collapsed,
            };

            tileGrid.Children.Add(img);
            tileGrid.Children.Add(ring);
            tileGrid.Children.Add(failIcon);

            var tileBorder = new Border
            {
                Width = PhotoStackMetrics.GridTileWidth,
                Height = PhotoStackMetrics.GridTileHeight,
                CornerRadius = new CornerRadius(PhotoStackMetrics.GridCornerRadius),
                BorderBrush = _singleStrokeBrush,
                BorderThickness = new Thickness(0.75),
                Child = tileGrid,
            };

            var tileButton = new Button
            {
                Padding = new Thickness(0),
                BorderThickness = new Thickness(0),
                Background = BrushFromArgb(0, 0, 0, 0),
                CornerRadius = new CornerRadius(PhotoStackMetrics.GridCornerRadius),
                Content = tileBorder,
            };
            tileButton.ContextFlyout = BuildPhotoContextFlyout(capturedIndex, tileButton, includeLayoutToggle: true);
            tileButton.Click += (_, _) => RaiseGalleryRequest(capturedIndex, tileButton);

            // Sibling overlay container so Retry pill Button is NEVER nested inside tileButton.
            var tileDownloadingRing = new ProgressRing
            {
                Width = 9,
                Height = 9,
                IsActive = false,
                Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                VerticalAlignment = VerticalAlignment.Center,
            };
            var tileDownloadingBadge = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, 6, 6),
                Padding = new Thickness(7, 3.5, 7, 3.5),
                CornerRadius = new CornerRadius(11),
                Background = BrushFromArgb(0x75, 0x00, 0x00, 0x00),
                BorderBrush = BrushFromArgb(0x3D, 0xFF, 0xFF, 0xFF),
                BorderThickness = new Thickness(0.75),
                IsHitTestVisible = false,
                Visibility = Visibility.Collapsed,
                Child = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 4,
                    VerticalAlignment = VerticalAlignment.Center,
                    Children =
                    {
                        tileDownloadingRing,
                        new TextBlock
                        {
                            Text = "Downloading…",
                            FontSize = 9.5,
                            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                            Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                            TextWrapping = TextWrapping.NoWrap,
                            VerticalAlignment = VerticalAlignment.Center,
                        },
                    },
                },
            };

            string capturedAttachmentId = attachmentId;
            var tileRetryButton = new Button
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Bottom,
                Margin = new Thickness(0, 0, 6, 6),
                Padding = new Thickness(7, 3.5, 7, 3.5),
                MinWidth = 0,
                MinHeight = 0,
                CornerRadius = new CornerRadius(11),
                Background = BrushFromArgb(0xD9, 0xB9, 0x1C, 0x1C),
                BorderBrush = BrushFromArgb(0x4D, 0xFF, 0xFF, 0xFF),
                BorderThickness = new Thickness(0.75),
                Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                Visibility = Visibility.Collapsed,
                Content = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 3.5,
                    VerticalAlignment = VerticalAlignment.Center,
                    Children =
                    {
                        new FontIcon
                        {
                            Glyph = "\uE72C",
                            FontSize = 9.5,
                            Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                            VerticalAlignment = VerticalAlignment.Center,
                        },
                        new TextBlock
                        {
                            Text = "Retry",
                            FontSize = 9.5,
                            FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                            Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                            TextWrapping = TextWrapping.NoWrap,
                            VerticalAlignment = VerticalAlignment.Center,
                        },
                    },
                },
            };
            tileRetryButton.Resources["ButtonBackgroundPointerOver"] = BrushFromArgb(0xE6, 0x99, 0x1B, 0x1B);
            tileRetryButton.Resources["ButtonBackgroundPressed"] = BrushFromArgb(0xF2, 0x7F, 0x1D, 0x1D);
            tileRetryButton.Resources["ButtonForegroundPointerOver"] = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF);
            tileRetryButton.Resources["ButtonForegroundPressed"] = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF);
            tileRetryButton.Resources["ButtonBorderBrushPointerOver"] = BrushFromArgb(0x66, 0xFF, 0xFF, 0xFF);
            tileRetryButton.Resources["ButtonBorderBrushPressed"] = BrushFromArgb(0x80, 0xFF, 0xFF, 0xFF);
            AutomationProperties.SetName(tileRetryButton, "Retry download");
            AutomationProperties.SetHelpText(tileRetryButton, "Activate to retry downloading full-resolution image");
            tileRetryButton.Click += (_, _) => RetryOriginalRequested?.Invoke(this, capturedAttachmentId);

            var tileOverlayHost = new Grid
            {
                Width = PhotoStackMetrics.GridTileWidth,
                Height = PhotoStackMetrics.GridTileHeight,
            };
            tileOverlayHost.Children.Add(tileButton);
            tileOverlayHost.Children.Add(tileDownloadingBadge);
            tileOverlayHost.Children.Add(tileRetryButton);

            var tileRefs = new GridTileOverlayRefs(
                tileButton,
                tileDownloadingBadge,
                tileDownloadingRing,
                tileRetryButton,
                i,
                count);
            _gridTileOverlays[attachmentId] = tileRefs;

            OriginalDownloadState tileState = GetOriginalState(attachmentId);
            ApplyBadgeVisual(tileDownloadingBadge, tileDownloadingRing, tileRetryButton, tileState);
            UpdateGridTileAccessibility(tileRefs, tileState);

            Grid.SetRow(tileOverlayHost, i / 2);
            Grid.SetColumn(tileOverlayHost, i % 2);
            PhotoGridContainer.Children.Add(tileOverlayHost);

            if (_bitmapCache.TryGetValue(attachmentId, out BitmapImage? cached))
            {
                img.Source = cached;
                img.Visibility = Visibility.Visible;
            }
            else if (_failedIds.Contains(attachmentId))
            {
                failIcon.Visibility = Visibility.Visible;
            }
            else
            {
                ring.IsActive = true;
                ring.Visibility = Visibility.Visible;
                _ = LoadThumbnailAsync(attachmentId, bitmap =>
                {
                    img.Source = bitmap;
                    img.Visibility = Visibility.Visible;
                    ring.IsActive = false;
                    ring.Visibility = Visibility.Collapsed;
                }, () =>
                {
                    ring.IsActive = false;
                    ring.Visibility = Visibility.Collapsed;
                    failIcon.Visibility = Visibility.Visible;
                });
            }
        }
    }

    private async Task LoadThumbnailAsync(
        string attachmentId,
        Action<BitmapImage> onSuccess,
        Action onFailure)
    {
        Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? loader = _loadBytesAsync;
        if (_isDisposed || loader is null || !AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            if (!_isDisposed)
            {
                _failedIds.Add(attachmentId);
                onFailure();
            }

            return;
        }

        var cts = new CancellationTokenSource();
        _activeLoads.Add(cts);
        try
        {
            byte[] bytes = await loader(attachmentId, AttachmentVariant.Thumb, cts.Token);
            if (cts.IsCancellationRequested || _isDisposed)
            {
                return;
            }

            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(bytes, cts.Token);
            if (cts.IsCancellationRequested || _isDisposed)
            {
                return;
            }

            _thumbBytesCache[attachmentId] = bytes;
            _bitmapCache[attachmentId] = bitmap;
            onSuccess(bitmap);
        }
        catch (OperationCanceledException)
        {
        }
        catch (Exception)
        {
            if (!cts.IsCancellationRequested && !_isDisposed)
            {
                _failedIds.Add(attachmentId);
                onFailure();
            }
        }
        finally
        {
            _activeLoads.Remove(cts);
            cts.Dispose();
        }
    }

    private void StepCard(int delta)
    {
        if (_attachmentIds.Count < 2)
        {
            return;
        }

        _currentIndex = PhotoStackMath.StepIndex(_currentIndex, delta, _attachmentIds.Count);
        RenderStackDeck();
        UpdateAccessibilityName();
    }

    private void UpdateHoverChevrons()
    {
        bool show = _attachmentIds.Count >= 2 && !_isGridMode && (_isPointerOver || IsMediaFocused);
        double targetOpacity = show ? 1.0 : 0.0;
        StackPrevButton.IsHitTestVisible = show;
        StackNextButton.IsHitTestVisible = show;

        _chevronStoryboard?.Stop();
        _chevronStoryboard = null;

        if (!_animationsEnabled)
        {
            StackPrevButton.Opacity = targetOpacity;
            StackNextButton.Opacity = targetOpacity;
            return;
        }

        var duration = new Duration(TimeSpan.FromMilliseconds(140));
        var ease = new Microsoft.UI.Xaml.Media.Animation.CubicEase { EasingMode = Microsoft.UI.Xaml.Media.Animation.EasingMode.EaseOut };

        var prevAnim = new Microsoft.UI.Xaml.Media.Animation.DoubleAnimation { To = targetOpacity, Duration = duration, EasingFunction = ease };
        Microsoft.UI.Xaml.Media.Animation.Storyboard.SetTarget(prevAnim, StackPrevButton);
        Microsoft.UI.Xaml.Media.Animation.Storyboard.SetTargetProperty(prevAnim, "Opacity");

        var nextAnim = new Microsoft.UI.Xaml.Media.Animation.DoubleAnimation { To = targetOpacity, Duration = duration, EasingFunction = ease };
        Microsoft.UI.Xaml.Media.Animation.Storyboard.SetTarget(nextAnim, StackNextButton);
        Microsoft.UI.Xaml.Media.Animation.Storyboard.SetTargetProperty(nextAnim, "Opacity");

        var sb = new Microsoft.UI.Xaml.Media.Animation.Storyboard();
        sb.Children.Add(prevAnim);
        sb.Children.Add(nextAnim);
        _chevronStoryboard = sb;
        sb.Begin();
    }

    private void UpdateAccessibilityName()
    {
        if (_attachmentIds.Count == 0)
        {
            return;
        }

        if (_attachmentIds.Count == 1)
        {
            OriginalDownloadState singleState = GetOriginalState(_attachmentIds[0]);
            UpdateSingleAccessibility(singleState);
            return;
        }

        int displayIndex = CurrentIndex + 1;
        string baseLabel = $"Photo stack, {_attachmentIds.Count} images, showing {displayIndex} of {_attachmentIds.Count}";
        OriginalDownloadState topState = CurrentAttachmentId is string topId
            ? GetOriginalState(topId)
            : OriginalDownloadState.Idle;
        (string name, string helpText) = FormatAccessibility(baseLabel, topState);
        AutomationProperties.SetName(this, name);
        AutomationProperties.SetHelpText(this, helpText);
    }

    private void UpdateSingleAccessibility(OriginalDownloadState state)
    {
        (string name, string helpText) = FormatAccessibility("Image attachment", state);
        AutomationProperties.SetName(this, name);
        AutomationProperties.SetHelpText(this, helpText);
        AutomationProperties.SetName(SingleImageButton, name);
        AutomationProperties.SetHelpText(SingleImageButton, helpText);
    }

    private static void UpdateGridTileAccessibility(GridTileOverlayRefs refs, OriginalDownloadState state)
    {
        string baseLabel = $"Photo {refs.Index + 1} of {refs.Total}";
        (string name, string helpText) = FormatAccessibility(baseLabel, state);
        AutomationProperties.SetName(refs.TileButton, name);
        AutomationProperties.SetHelpText(refs.TileButton, helpText);
    }

    private static (string Name, string HelpText) FormatAccessibility(string baseLabel, OriginalDownloadState state) =>
        state.Status switch
        {
            OriginalDownloadStatus.Downloading => (
                $"{baseLabel}, Downloading full-resolution image",
                "Downloading full-resolution image"),
            OriginalDownloadStatus.Failed => (
                $"{baseLabel}, Full-resolution download failed",
                "Activate to retry downloading full-resolution image"),
            OriginalDownloadStatus.Ready => (
                baseLabel,
                "Click or press Space to open in Quick Look"),
            _ => (
                baseLabel,
                "Activate to download full-resolution image"),
        };

    private void RaiseGalleryRequest(int index, Control originControl, UIElement? originBoundsElement = null)
    {
        if (_attachmentIds.Count == 0)
        {
            return;
        }

        int safeIndex = PhotoStackMath.ClampIndex(index, _attachmentIds.Count);
        string activeId = _attachmentIds[safeIndex];
        OriginalDownloadState state = GetOriginalState(activeId);

        switch (QuickLookOpenGate.Evaluate(state))
        {
            case QuickLookOpenGateDecision.BlockedDownloading:
                // Downloading pill active: block opening, keep stack cycling/toggle interactive.
                return;

            case QuickLookOpenGateDecision.RetryRequired:
                RetryOriginalRequested?.Invoke(this, activeId);
                return;

            case QuickLookOpenGateDecision.BlockedNotReady:
                EnqueueOriginalRequested?.Invoke(this, activeId);
                return;

            case QuickLookOpenGateDecision.Allowed:
                global::Windows.Foundation.Rect? bounds = TryComputeOriginBounds(originBoundsElement ?? originControl);
                GalleryRequested?.Invoke(
                    this,
                    new PhotoStackGalleryEventArgs(_attachmentIds.ToArray(), safeIndex, bounds, originControl));
                break;
        }
    }

    private static global::Windows.Foundation.Rect? TryComputeOriginBounds(UIElement element)
    {
        try
        {
            if (element.XamlRoot is null || element.ActualSize.X <= 0 || element.ActualSize.Y <= 0)
            {
                return null;
            }

            GeneralTransform transform = element.TransformToVisual(null);
            return transform.TransformBounds(new global::Windows.Foundation.Rect(
                0,
                0,
                element.ActualSize.X,
                element.ActualSize.Y));
        }
        catch
        {
            return null;
        }
    }

    private void SingleImageButton_Click(object sender, RoutedEventArgs e) =>
        RaiseGalleryRequest(0, SingleImageButton);

    private void SingleRetryButton_Click(object sender, RoutedEventArgs e)
    {
        if (_attachmentIds.Count > 0)
        {
            RetryOriginalRequested?.Invoke(this, _attachmentIds[0]);
        }
    }

    private void StackRetryButton_Click(object sender, RoutedEventArgs e)
    {
        if (CurrentAttachmentId is string id)
        {
            RetryOriginalRequested?.Invoke(this, id);
        }
    }

    private void StackModeRoot_Tapped(object sender, TappedRoutedEventArgs e)
    {
        if (_suppressNextTap)
        {
            _suppressNextTap = false;
            return;
        }

        // Avoid double-opening when tapping overlay buttons.
        if (IsDescendantOfButton(e.OriginalSource as DependencyObject))
        {
            return;
        }

        Focus(FocusState.Programmatic);
        RaiseGalleryRequest(CurrentIndex, this, StackDeckCanvas);
    }

    private void SwitchToGridButton_Click(object sender, RoutedEventArgs e)
    {
        _isGridMode = true;
        RenderCurrentMode();
    }

    private void SwitchToStackButton_Click(object sender, RoutedEventArgs e)
    {
        _isGridMode = false;
        RenderCurrentMode();
    }

    private void StackPrevButton_Click(object sender, RoutedEventArgs e) => StepCard(-1);

    private void StackNextButton_Click(object sender, RoutedEventArgs e) => StepCard(1);

    private void StackModeRoot_ManipulationStarted(object sender, ManipulationStartedRoutedEventArgs e)
    {
        if (_isPointerDragging)
        {
            return;
        }

        _snapBackStoryboard?.Stop();
        _snapBackStoryboard = null;
        _cumulativeSwipeX = 0.0;
        _cumulativeSwipeY = 0.0;
        _lockedDragAxis = PhotoStackDragAxis.Undecided;
        _suppressNextTap = false;
        SetDragActive(false);
        InteractionLockChanged?.Invoke(this, true);
    }

    private void StackModeRoot_ManipulationDelta(object sender, ManipulationDeltaRoutedEventArgs e)
    {
        if (_isPointerDragging)
        {
            if (_lockedDragAxis == PhotoStackDragAxis.Horizontal)
            {
                e.Handled = true;
            }

            return;
        }

        _cumulativeSwipeX += e.Delta.Translation.X;
        _cumulativeSwipeY += e.Delta.Translation.Y;

        if (_lockedDragAxis == PhotoStackDragAxis.Undecided)
        {
            _lockedDragAxis = PhotoStackGestureArbiter.LockAxis(_cumulativeSwipeX, _cumulativeSwipeY);
            if (_lockedDragAxis == PhotoStackDragAxis.Horizontal)
            {
                SetDragActive(true);
            }
        }

        if (_lockedDragAxis == PhotoStackDragAxis.Horizontal)
        {
            ApplyTopCardDrag(_cumulativeSwipeX);
            // Explicitly consume horizontal Photo Stack drags so timeline timestamp peek never shifts.
            e.Handled = true;
        }
    }

    private void StackModeRoot_ManipulationCompleted(object sender, ManipulationCompletedRoutedEventArgs e)
    {
        if (_isPointerDragging)
        {
            return;
        }

        CompleteCardDrag(out bool handled);
        if (handled)
        {
            e.Handled = true;
        }
    }

    private void StackModeRoot_PointerPressed(object sender, PointerRoutedEventArgs e)
    {
        if (_attachmentIds.Count < 2 || _isGridMode || IsDescendantOfButton(e.OriginalSource as DependencyObject))
        {
            return;
        }

        PointerPoint pt = e.GetCurrentPoint(StackModeRoot);
        if (pt.PointerDeviceType != PointerDeviceType.Mouse || !pt.Properties.IsLeftButtonPressed)
        {
            return;
        }

        _snapBackStoryboard?.Stop();
        _snapBackStoryboard = null;
        _isPointerDragging = true;
        _capturedPointerId = e.Pointer.PointerId;
        _pointerDragStart = pt.Position;
        _cumulativeSwipeX = 0.0;
        _cumulativeSwipeY = 0.0;
        _lockedDragAxis = PhotoStackDragAxis.Undecided;
        _suppressNextTap = false;
        StackModeRoot.CapturePointer(e.Pointer);
        InteractionLockChanged?.Invoke(this, true);
    }

    private void StackModeRoot_PointerMoved(object sender, PointerRoutedEventArgs e)
    {
        if (!_isPointerDragging || _capturedPointerId != e.Pointer.PointerId)
        {
            return;
        }

        global::Windows.Foundation.Point pos = e.GetCurrentPoint(StackModeRoot).Position;
        _cumulativeSwipeX = pos.X - _pointerDragStart.X;
        _cumulativeSwipeY = pos.Y - _pointerDragStart.Y;

        if (_lockedDragAxis == PhotoStackDragAxis.Undecided)
        {
            _lockedDragAxis = PhotoStackGestureArbiter.LockAxis(_cumulativeSwipeX, _cumulativeSwipeY);
            if (_lockedDragAxis == PhotoStackDragAxis.Horizontal)
            {
                SetDragActive(true);
            }
        }

        if (_lockedDragAxis == PhotoStackDragAxis.Horizontal)
        {
            ApplyTopCardDrag(_cumulativeSwipeX);
            e.Handled = true;
        }
    }

    private void StackModeRoot_PointerReleased(object sender, PointerRoutedEventArgs e)
    {
        if (!_isPointerDragging || _capturedPointerId != e.Pointer.PointerId)
        {
            return;
        }

        // Complete the drag and clear flags BEFORE ReleasePointerCapture because WinUI 3
        // synchronously fires PointerCaptureLost during ReleasePointerCapture.
        _isPointerDragging = false;
        _capturedPointerId = null;
        CompleteCardDrag(out bool handled);
        StackModeRoot.ReleasePointerCapture(e.Pointer);
        if (handled)
        {
            e.Handled = true;
        }
    }

    private void StackModeRoot_PointerCanceled(object sender, PointerRoutedEventArgs e) => ResetPointerDragState();

    private void StackModeRoot_PointerCaptureLost(object sender, PointerRoutedEventArgs e)
    {
        if (!_isPointerDragging)
        {
            return;
        }

        ResetPointerDragState();
    }

    private void ResetPointerDragState()
    {
        if (!_isPointerDragging && _lockedDragAxis == PhotoStackDragAxis.Undecided)
        {
            return;
        }

        _isPointerDragging = false;
        _capturedPointerId = null;
        _cumulativeSwipeX = 0.0;
        _cumulativeSwipeY = 0.0;
        _lockedDragAxis = PhotoStackDragAxis.Undecided;
        SetDragActive(false);
        SnapTopCardBack();
        if (!_isPointerOver)
        {
            InteractionLockChanged?.Invoke(this, false);
        }
    }

    private void CompleteCardDrag(out bool handled)
    {
        bool wasHorizontal = _lockedDragAxis == PhotoStackDragAxis.Horizontal;
        double finalX = _cumulativeSwipeX;
        _cumulativeSwipeX = 0.0;
        _cumulativeSwipeY = 0.0;
        _lockedDragAxis = PhotoStackDragAxis.Undecided;
        SetDragActive(false);
        if (!_isPointerOver)
        {
            InteractionLockChanged?.Invoke(this, false);
        }

        handled = wasHorizontal;
        if (!wasHorizontal)
        {
            return;
        }

        _suppressNextTap = true;
        int delta = PhotoStackMath.GetSwipeDirectionDelta(finalX);
        if (delta != 0)
        {
            StepCard(delta);
        }
        else
        {
            SnapTopCardBack();
        }
    }

    private void ApplyTopCardDrag(double dx)
    {
        double tilt = _animationsEnabled ? PhotoStackMath.ComputeCardDragTiltDegrees(dx) : 0.0;
        if (_topCardTranslate is not null)
        {
            _topCardTranslate.X = dx;
        }

        if (_topCardRotate is not null)
        {
            _topCardRotate.Angle = tilt;
        }

        if (_topShadowTranslate is not null)
        {
            _topShadowTranslate.X = dx;
        }

        if (_topShadowRotate is not null)
        {
            _topShadowRotate.Angle = tilt;
        }
    }

    private void SnapTopCardBack()
    {
        if (_topCardTranslate is null)
        {
            return;
        }

        _snapBackStoryboard?.Stop();
        _snapBackStoryboard = null;

        if (!_animationsEnabled)
        {
            ApplyTopCardDrag(0.0);
            return;
        }

        var duration = new Duration(TimeSpan.FromMilliseconds(240));
        var ease = new Microsoft.UI.Xaml.Media.Animation.BackEase
        {
            EasingMode = Microsoft.UI.Xaml.Media.Animation.EasingMode.EaseOut,
            Amplitude = 0.35,
        };
        var sb = new Microsoft.UI.Xaml.Media.Animation.Storyboard();

        void AddAnim(DependencyObject target, string property)
        {
            var anim = new Microsoft.UI.Xaml.Media.Animation.DoubleAnimation
            {
                To = 0.0,
                Duration = duration,
                EasingFunction = ease,
            };
            Microsoft.UI.Xaml.Media.Animation.Storyboard.SetTarget(anim, target);
            Microsoft.UI.Xaml.Media.Animation.Storyboard.SetTargetProperty(anim, property);
            sb.Children.Add(anim);
        }

        AddAnim(_topCardTranslate, "X");
        if (_topCardRotate is not null)
        {
            AddAnim(_topCardRotate, "Angle");
        }

        if (_topShadowTranslate is not null)
        {
            AddAnim(_topShadowTranslate, "X");
        }

        if (_topShadowRotate is not null)
        {
            AddAnim(_topShadowRotate, "Angle");
        }

        _snapBackStoryboard = sb;
        sb.Begin();
    }

    private void SetDragActive(bool active)
    {
        if (_isDragActive == active)
        {
            return;
        }

        _isDragActive = active;
        DragActiveChanged?.Invoke(this, active);
    }

    private void PhotoStackControl_PointerEntered(object sender, PointerRoutedEventArgs e)
    {
        _isPointerOver = true;
        InteractionLockChanged?.Invoke(this, true);
        UpdateHoverChevrons();

        if (_attachmentIds.Count > 0)
        {
            string topId = _attachmentIds[PhotoStackMath.ClampIndex(_currentIndex, _attachmentIds.Count)];
            if (AttachmentUploadLimits.IsValidAttachmentId(topId))
            {
                PrefetchRequested?.Invoke(this, topId);
            }
        }
    }

    private void PhotoStackControl_PointerExited(object sender, PointerRoutedEventArgs e)
    {
        _isPointerOver = false;
        if (!_isDragActive)
        {
            InteractionLockChanged?.Invoke(this, false);
        }

        UpdateHoverChevrons();
    }

    private void PhotoStackControl_PointerWheelChanged(object sender, PointerRoutedEventArgs e)
    {
        if (_attachmentIds.Count < 2 || _isGridMode)
        {
            return;
        }

        PointerPointProperties props = e.GetCurrentPoint(this).Properties;
        bool isHorizontalWheel = props.IsHorizontalMouseWheel;
        global::Windows.UI.Core.CoreVirtualKeyStates shiftState =
            InputKeyboardSource.GetKeyStateForCurrentThread(global::Windows.System.VirtualKey.Shift);
        bool isShiftDown =
            (shiftState & global::Windows.UI.Core.CoreVirtualKeyStates.Down) ==
            global::Windows.UI.Core.CoreVirtualKeyStates.Down;

        if (!isHorizontalWheel && !isShiftDown && !_isPointerOver)
        {
            return;
        }

        int wheelDelta = props.MouseWheelDelta;
        if (wheelDelta == 0)
        {
            return;
        }

        long nowMs = Environment.TickCount64;
        if (_lastWheelEventMs > 0 && (nowMs - _lastWheelEventMs) > SidebarSearchState.DesktopWheelIdleResetMs)
        {
            _wheelAccumulatedDelta = 0.0;
        }

        _lastWheelEventMs = nowMs;
        WheelStepResult result = PhotoStackMath.ConsumeWheelStep(_wheelAccumulatedDelta, wheelDelta);
        _wheelAccumulatedDelta = result.Remainder;

        if (result.StepDelta != 0 && PhotoStackMath.ShouldCycleOnWheel(_lastWheelStepMs, nowMs))
        {
            _lastWheelStepMs = nowMs;
            StepCard(result.StepDelta);
        }

        e.Handled = true;
    }

    private void PhotoStackControl_GotFocus(object sender, RoutedEventArgs e)
    {
        IsMediaFocused = true;
        MediaFocusChanged?.Invoke(this, true);
        UpdateHoverChevrons();
    }

    private void PhotoStackControl_LostFocus(object sender, RoutedEventArgs e)
    {
        IsMediaFocused = false;
        MediaFocusChanged?.Invoke(this, false);
        UpdateHoverChevrons();
    }

    private void PhotoStackControl_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
        bool hasModifiers = HasActiveModifierKeys();
        if (e.Key == global::Windows.System.VirtualKey.Space
            && QuickLookKeyboardGuard.ShouldOpenQuickLookOnSpace(
                isTextInputFocused: false,
                isImeComposing: false,
                hasFocusedMedia: true,
                isDialogOpen: false,
                hasModifiers: hasModifiers))
        {
            RaiseGalleryRequest(
                CurrentIndex,
                this,
                _attachmentIds.Count == 1 ? SingleImageButton : (_isGridMode ? this : StackDeckCanvas));
            e.Handled = true;
            return;
        }

        if (_attachmentIds.Count >= 2 && !_isGridMode
            && QuickLookKeyboardGuard.ShouldHandleQuickLookNavigation(isImeComposing: false, hasModifiers: hasModifiers))
        {
            if (e.Key == global::Windows.System.VirtualKey.Left)
            {
                StepCard(-1);
                e.Handled = true;
            }
            else if (e.Key == global::Windows.System.VirtualKey.Right)
            {
                StepCard(1);
                e.Handled = true;
            }
        }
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

    private static bool IsDescendantOfButton(DependencyObject? source)
    {
        DependencyObject? current = source;
        while (current is not null)
        {
            if (current is Microsoft.UI.Xaml.Controls.Primitives.ButtonBase)
            {
                return true;
            }

            current = VisualTreeHelper.GetParent(current);
        }

        return false;
    }

    private static (double Width, double Height) ComputeFittedSize(
        double sourceWidth,
        double sourceHeight,
        double maxWidth,
        double maxHeight)
    {
        if (!double.IsFinite(sourceWidth) || sourceWidth <= 0.0
            || !double.IsFinite(sourceHeight) || sourceHeight <= 0.0)
        {
            return (Math.Min(maxWidth, 200.0), Math.Min(maxHeight, 150.0));
        }

        double scale = Math.Min(1.0, Math.Min(maxWidth / sourceWidth, maxHeight / sourceHeight));
        return (Math.Max(1.0, Math.Round(sourceWidth * scale)), Math.Max(1.0, Math.Round(sourceHeight * scale)));
    }

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));
}
