using Microsoft.UI.Input;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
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
    private readonly List<string> _attachmentIds = new();
    private readonly Dictionary<string, BitmapImage> _bitmapCache = new(StringComparer.Ordinal);
    private readonly HashSet<string> _failedIds = new(StringComparer.Ordinal);
    private readonly List<CancellationTokenSource> _activeLoads = new();

    private Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? _loadBytesAsync;
    private Func<string, AttachmentResponse?>? _metadataProvider;
    private int _currentIndex;
    private bool _isGridMode;
    private bool _animationsEnabled = true;
    private bool _isLightTheme;
    private bool _isPointerOver;
    private bool _isDisposed;
    private bool _isDragActive;
    private PhotoStackDragAxis _lockedDragAxis = PhotoStackDragAxis.Undecided;
    private double _cumulativeSwipeX;
    private double _cumulativeSwipeY;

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

    /// <summary>Raised when this control gains or loses keyboard focus.</summary>
    public event EventHandler<bool>? MediaFocusChanged;

    /// <summary>Gets whether this control currently holds keyboard focus.</summary>
    public bool IsMediaFocused { get; private set; }

    /// <summary>Gets the safely clamped active card index.</summary>
    public int CurrentIndex => PhotoStackMath.ClampIndex(_currentIndex, _attachmentIds.Count);

    /// <summary>Gets whether the control is displaying the 2-column Grid layout.</summary>
    public bool IsGridMode => _isGridMode;

    /// <summary>Binds attachment IDs, loader callbacks, and animation preference.</summary>
    public void Configure(
        IReadOnlyList<string> attachmentIds,
        Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? loadBytesAsync,
        Func<string, AttachmentResponse?>? metadataProvider,
        bool animationsEnabled = true)
    {
        ArgumentNullException.ThrowIfNull(attachmentIds);
        CancelPendingLoads();
        _isDisposed = false;

        _attachmentIds.Clear();
        _attachmentIds.AddRange(attachmentIds);
        _loadBytesAsync = loadBytesAsync;
        _metadataProvider = metadataProvider;
        _animationsEnabled = animationsEnabled;
        _currentIndex = PhotoStackMath.ClampIndex(_currentIndex, _attachmentIds.Count);

        RenderCurrentMode();
        UpdateAccessibilityName();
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
        foreach (CancellationTokenSource cts in _activeLoads)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }

            cts.Dispose();
        }

        _activeLoads.Clear();
        SingleImageView.Source = null;
        StackDeckCanvas.Children.Clear();
        PhotoGridContainer.Children.Clear();
        PhotoGridContainer.RowDefinitions.Clear();
        _bitmapCache.Clear();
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
            SingleImageButton.Visibility = Visibility.Collapsed;
            StackModeRoot.Visibility = Visibility.Collapsed;
            GridModeRoot.Visibility = Visibility.Collapsed;
            return;
        }

        if (_attachmentIds.Count == 1)
        {
            StackModeRoot.Visibility = Visibility.Collapsed;
            GridModeRoot.Visibility = Visibility.Collapsed;
            SingleImageButton.Visibility = Visibility.Visible;
            RenderSingleImage(_attachmentIds[0]);
            return;
        }

        SingleImageButton.Visibility = Visibility.Collapsed;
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

        if (_bitmapCache.TryGetValue(attachmentId, out BitmapImage? cached))
        {
            SingleImageView.Source = cached;
            SingleImageView.Visibility = Visibility.Visible;
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            SingleFailurePanel.Visibility = Visibility.Collapsed;
            return;
        }

        if (_failedIds.Contains(attachmentId))
        {
            SingleImageView.Visibility = Visibility.Collapsed;
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            SingleFailurePanel.Visibility = Visibility.Visible;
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
        }, () =>
        {
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            SingleFailurePanel.Visibility = Visibility.Visible;
        });
    }

    private void RenderStackDeck()
    {
        StackDeckCanvas.Children.Clear();
        int count = _attachmentIds.Count;
        if (count == 0)
        {
            return;
        }

        _currentIndex = PhotoStackMath.ClampIndex(_currentIndex, count);
        StackCounterText.Text = PhotoStackMath.FormatCounterBadge(_currentIndex, count);
        UpdateHoverChevrons();

        IReadOnlyList<(int AttachmentIndex, int LayerDepth)> layers =
            PhotoStackMath.ComputeVisibleLayerOrder(_currentIndex, count, PhotoStackMetrics.MaxVisibleLayers);

        foreach ((int attachmentIndex, int depth) in layers)
        {
            string attachmentId = _attachmentIds[attachmentIndex];
            double angle = PhotoStackMath.GetLayerAngleDegrees(depth, _animationsEnabled);
            (double offsetX, double offsetY) = PhotoStackMath.GetLayerOffset(depth, _animationsEnabled);
            double scale = PhotoStackMath.GetLayerScale(depth);

            var transformGroup = new TransformGroup();
            transformGroup.Children.Add(new ScaleTransform { ScaleX = scale, ScaleY = scale });
            transformGroup.Children.Add(new RotateTransform { Angle = angle });
            transformGroup.Children.Add(new TranslateTransform { X = offsetX, Y = offsetY });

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
                        new RotateTransform { Angle = angle },
                        new TranslateTransform { X = offsetX, Y = offsetY + 4.0 },
                    },
                },
                Opacity = depth == 0 ? 0.55 : 0.30,
            };
            StackDeckCanvas.Children.Add(shadowBorder);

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
            AutomationProperties.SetName(tileButton, $"Photo {i + 1} of {count}");
            tileButton.Click += (_, _) => RaiseGalleryRequest(capturedIndex, tileButton);

            Grid.SetRow(tileButton, i / 2);
            Grid.SetColumn(tileButton, i % 2);
            PhotoGridContainer.Children.Add(tileButton);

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
        StackPrevButton.Opacity = targetOpacity;
        StackNextButton.Opacity = targetOpacity;
        StackPrevButton.IsHitTestVisible = show;
        StackNextButton.IsHitTestVisible = show;
    }

    private void UpdateAccessibilityName()
    {
        if (_attachmentIds.Count == 1)
        {
            AutomationProperties.SetName(this, "Image attachment. Press Space to open in Quick Look.");
            return;
        }

        int displayIndex = CurrentIndex + 1;
        AutomationProperties.SetName(
            this,
            $"Photo stack, {_attachmentIds.Count} images, showing {displayIndex} of {_attachmentIds.Count}");
    }

    private void RaiseGalleryRequest(int index, Control originControl)
    {
        if (_attachmentIds.Count == 0)
        {
            return;
        }

        int safeIndex = PhotoStackMath.ClampIndex(index, _attachmentIds.Count);
        global::Windows.Foundation.Rect? bounds = TryComputeOriginBounds(originControl);
        GalleryRequested?.Invoke(
            this,
            new PhotoStackGalleryEventArgs(_attachmentIds.ToArray(), safeIndex, bounds, originControl));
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

    private void StackModeRoot_Tapped(object sender, TappedRoutedEventArgs e)
    {
        // Avoid double-opening when tapping overlay buttons.
        if (IsDescendantOfButton(e.OriginalSource as DependencyObject))
        {
            return;
        }

        Focus(FocusState.Programmatic);
        RaiseGalleryRequest(CurrentIndex, this);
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
        _cumulativeSwipeX = 0.0;
        _cumulativeSwipeY = 0.0;
        _lockedDragAxis = PhotoStackDragAxis.Undecided;
        SetDragActive(false);
        InteractionLockChanged?.Invoke(this, true);
    }

    private void StackModeRoot_ManipulationDelta(object sender, ManipulationDeltaRoutedEventArgs e)
    {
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
            // Explicitly consume horizontal Photo Stack drags so timeline timestamp peek never shifts.
            e.Handled = true;
        }
    }

    private void StackModeRoot_ManipulationCompleted(object sender, ManipulationCompletedRoutedEventArgs e)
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

        if (wasHorizontal)
        {
            e.Handled = true;
            int delta = PhotoStackMath.GetSwipeDirectionDelta(finalX);
            if (delta != 0)
            {
                StepCard(delta);
            }
        }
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

        if (!isHorizontalWheel && !isShiftDown)
        {
            return;
        }

        int wheelDelta = props.MouseWheelDelta;
        if (wheelDelta != 0)
        {
            StepCard(wheelDelta < 0 ? 1 : -1);
            e.Handled = true;
        }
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
            RaiseGalleryRequest(CurrentIndex, this);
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
