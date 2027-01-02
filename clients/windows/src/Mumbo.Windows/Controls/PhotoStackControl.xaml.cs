using System.Globalization;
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
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Controls;

/// <summary>Event args carrying gallery attachment group, selected index, and originating bounds.</summary>
public sealed record PhotoStackGalleryEventArgs(
    IReadOnlyList<string> AttachmentIds,
    int InitialIndex,
    global::Windows.Foundation.Rect? OriginBounds,
    Control OriginElement,
    bool OriginFillsBounds = false);

/// <summary>Message-level reaction and action callbacks wired into <see cref="PhotoStackControl"/> context menus.</summary>
public sealed record PhotoMessageContextCallbacks(
    ChatMessage Message,
    bool IsSent,
    bool CanReact,
    bool CanReply,
    bool CanEdit,
    bool CanShowReadBy,
    bool CanDelete,
    Action<string>? OnToggleReaction = null,
    Action<FrameworkElement>? OnMoreEmoji = null,
    Action? OnReply = null,
    Action? OnEdit = null,
    Action? OnShowReadBy = null,
    Action? OnDelete = null,
    Action<string>? OnCopyText = null);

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
        Border TileBorder,
        Border DownloadingBadge,
        ProgressRing DownloadingRing,
        Button RetryButton,
        Border LiveBadge,
        FontIcon LiveBadgeIcon,
        Border HdrBadge,
        Button AudioToggleButton,
        FontIcon AudioToggleIcon,
        Border ExpiredPanel,
        Image TileImage,
        ProgressRing LoadingRing,
        FontIcon FailIcon,
        MediaPlayerElement LiveVideoPlayer,
        int Index,
        int Total);

    private readonly List<string> _attachmentIds = new();
    private readonly Dictionary<string, byte[]> _thumbBytesCache = new(StringComparer.Ordinal);
    private readonly Dictionary<string, (global::Windows.UI.Color Top, global::Windows.UI.Color Bottom)> _cornerColorCache =
        new(StringComparer.Ordinal);
    private readonly Dictionary<string, OriginalDownloadState> _originalStates = new(StringComparer.Ordinal);
    private readonly Dictionary<string, GridTileOverlayRefs> _gridTileOverlays = new(StringComparer.Ordinal);
    private readonly HashSet<string> _failedIds = new(StringComparer.Ordinal);
    private readonly HashSet<string> _expiredIds = new(StringComparer.Ordinal);
    private readonly List<CancellationTokenSource> _activeLoads = new();

    private Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? _loadBytesAsync;
    private Func<string, AttachmentResponse?>? _metadataProvider;
    private Func<string, OriginalDownloadState>? _originalStateProvider;
    private Func<string, byte[]?>? _originalBytesProvider;
    private Func<string, CancellationToken, Task<string?>>? _loadLiveVideoFileAsync;
    private Func<bool, bool>? _shouldMuteLivePhotoByDefault;
    private Func<RetentionPolicyInfo?>? _retentionPolicyProvider;
    private PhotoMessageContextCallbacks? _messageContextCallbacks;
    private AttachmentDimensionCache? _dimensionCache;
    private QuickLookFrameStore? _frameStore;
    private Func<QuickLookSourceRect?>? _viewportProvider;
    private FrameworkElement? _topCardElement;
    private CancellationTokenSource? _liveVideoCts;
    private global::Windows.Media.Playback.MediaPlayer? _liveMediaPlayer;
    private global::Windows.Media.Core.MediaSource? _liveMediaSource;
    private MediaPlayerElement? _activeLiveVideoElement;
    private string? _activeLiveVideoAttachmentId;
    private MediaPlayerElement? _stackTopLiveVideoElement;
    private LivePhotoPlaybackState _livePlaybackState;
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
    private SolidColorBrush _expiredBgBrush = null!;
    private SolidColorBrush _expiredTitleBrush = null!;
    private SolidColorBrush _expiredCaptionBrush = null!;
    private SolidColorBrush _expiredIconBrush = null!;

    public PhotoStackControl()
    {
        InitializeComponent();
        ApplyThemeBrushes();
        ActualThemeChanged += PhotoStackControl_ActualThemeChanged;
        Unloaded += PhotoStackControl_Unloaded;
    }

    private void PhotoStackControl_Unloaded(object sender, RoutedEventArgs e)
    {
        StopLiveVideoPlayback();
        CancelPendingLoads();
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

    /// <summary>
    /// Attaches an owner-scoped <see cref="QuickLookFrameStore"/> and optional scroll-viewport
    /// provider so every single image, stack card, and grid tile tracks its own live clipped bounds.
    /// </summary>
    public void AttachQuickLookFrameStore(
        QuickLookFrameStore? frameStore,
        Func<QuickLookSourceRect?>? viewportProvider = null)
    {
        if (_frameStore is not null && !ReferenceEquals(_frameStore, frameStore))
        {
            _frameStore.UnregisterOwner(this);
        }

        _frameStore = frameStore;
        _viewportProvider = viewportProvider;
        RegisterQuickLookFrameResolvers();
    }

    /// <summary>Binds attachment IDs, loader callbacks, animation preference, and optional <c>.original</c> / Live Photo providers.</summary>
    public void Configure(
        IReadOnlyList<string> attachmentIds,
        Func<string, AttachmentVariant, CancellationToken, Task<byte[]>>? loadBytesAsync,
        Func<string, AttachmentResponse?>? metadataProvider,
        bool animationsEnabled = true,
        Func<string, OriginalDownloadState>? originalStateProvider = null,
        Func<string, byte[]?>? originalBytesProvider = null,
        Func<string, CancellationToken, Task<string?>>? loadLiveVideoFileAsync = null,
        Func<bool, bool>? shouldMuteLivePhotoByDefault = null,
        Func<RetentionPolicyInfo?>? retentionPolicyProvider = null,
        AttachmentDimensionCache? dimensionCache = null)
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
        _loadLiveVideoFileAsync = loadLiveVideoFileAsync;
        _shouldMuteLivePhotoByDefault = shouldMuteLivePhotoByDefault;
        _retentionPolicyProvider = retentionPolicyProvider;
        _dimensionCache = dimensionCache;
        _animationsEnabled = animationsEnabled;
        _currentIndex = PhotoStackMath.ClampIndex(_currentIndex, _attachmentIds.Count);

        _originalStates.Clear();
        _expiredIds.Clear();
        if (_originalStateProvider is not null)
        {
            foreach (string id in _attachmentIds)
            {
                OriginalDownloadState st = _originalStateProvider(id);
                _originalStates[id] = st;
                if (st.IsExpired)
                {
                    _expiredIds.Add(id);
                }
            }
        }

        RenderCurrentMode();
        UpdateAccessibilityName();
    }

    /// <summary>Configures message-level reaction and action callbacks surfaced in photo context menus.</summary>
    public void SetMessageContextCallbacks(PhotoMessageContextCallbacks? callbacks)
    {
        _messageContextCallbacks = callbacks;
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
        if (state.IsExpired)
        {
            _expiredIds.Add(attachmentId);
            if (string.Equals(_activeLiveVideoAttachmentId, attachmentId, StringComparison.Ordinal))
            {
                StopLiveVideoPlayback();
            }
        }

        if (_attachmentIds.Count == 1)
        {
            if (state.IsExpired)
            {
                ApplySingleExpiredVisual();
            }
            else
            {
                ApplyBadgeVisual(SingleDownloadingBadge, SingleDownloadingRing, SingleRetryButton, state);
                UpdateSingleMediaBadges(attachmentId, isExpired: false);
            }

            UpdateSingleAccessibility(state);
            return;
        }

        if (_isGridMode)
        {
            if (_gridTileOverlays.TryGetValue(attachmentId, out GridTileOverlayRefs? refs))
            {
                if (state.IsExpired)
                {
                    ApplyGridTileExpiredVisual(refs);
                }
                else
                {
                    ApplyBadgeVisual(refs.DownloadingBadge, refs.DownloadingRing, refs.RetryButton, state);
                    ApplyMediaBadges(refs.LiveBadge, refs.HdrBadge, attachmentId, isExpired: false);
                }

                UpdateGridTileAccessibility(refs, state);
            }
        }
        else
        {
            string? topId = CurrentAttachmentId;
            if (string.Equals(topId, attachmentId, StringComparison.Ordinal))
            {
                if (state.IsExpired)
                {
                    RenderStackDeck();
                }
                else
                {
                    ApplyBadgeVisual(StackDownloadingBadge, StackDownloadingRing, StackRetryButton, state);
                    ApplyMediaBadges(StackLiveBadge, StackHdrBadge, attachmentId, isExpired: false);
                }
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
            case OriginalDownloadStatus.Expired:
            default:
                // CRITICAL: Idle (including after LRU eviction) and Expired show NO spinner and NO Retry pill.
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
            StopLiveVideoPlayback();
            RenderStackDeck();
        }
    }

    /// <summary>Cancels all in-flight thumbnail downloads and releases decoded bitmap references.</summary>
    public void CancelPendingLoads()
    {
        _isDisposed = true;
        _frameStore?.UnregisterOwner(this);
        _topCardElement = null;
        StopLiveVideoPlayback();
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
        _stackTopLiveVideoElement = null;
        _activeLoads.Clear();
        SingleDownloadingRing.IsActive = false;
        SingleDownloadingBadge.Visibility = Visibility.Collapsed;
        SingleRetryButton.Visibility = Visibility.Collapsed;
        SingleLiveBadge.Visibility = Visibility.Collapsed;
        SingleHdrBadge.Visibility = Visibility.Collapsed;
        SingleAudioToggleButton.Visibility = Visibility.Collapsed;
        SingleExpiredPanel.Visibility = Visibility.Collapsed;
        SingleImageTailPath.Visibility = Visibility.Collapsed;
        StackDownloadingRing.IsActive = false;
        StackDownloadingBadge.Visibility = Visibility.Collapsed;
        StackRetryButton.Visibility = Visibility.Collapsed;
        StackLiveBadge.Visibility = Visibility.Collapsed;
        StackHdrBadge.Visibility = Visibility.Collapsed;
        StackAudioToggleButton.Visibility = Visibility.Collapsed;
        SingleImageView.Source = null;
        StackDeckCanvas.Children.Clear();
        PhotoGridContainer.Children.Clear();
        PhotoGridContainer.RowDefinitions.Clear();
        _gridTileOverlays.Clear();
        _originalStates.Clear();
        _thumbBytesCache.Clear();
        _cornerColorCache.Clear();
        _failedIds.Clear();
        _expiredIds.Clear();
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
            StopLiveVideoPlayback();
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
            // Measured WCAG AA tokens from docs/ui-reference/hdr-and-live-photos/README.md (Light)
            _expiredBgBrush = BrushFromArgb(0xFF, 0xF0, 0xF2, 0xF5);
            _expiredTitleBrush = BrushFromArgb(0xFF, 0x38, 0x3D, 0x47);
            _expiredCaptionBrush = BrushFromArgb(0xFF, 0x5C, 0x61, 0x6E);
            _expiredIconBrush = BrushFromArgb(0xFF, 0x57, 0x5C, 0x69);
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
            // Measured WCAG AA tokens from docs/ui-reference/hdr-and-live-photos/README.md (Dark)
            _expiredBgBrush = BrushFromArgb(0xFF, 0x29, 0x2B, 0x30);
            _expiredTitleBrush = BrushFromArgb(0xFF, 0xDB, 0xE0, 0xEB);
            _expiredCaptionBrush = BrushFromArgb(0xFF, 0xAD, 0xB5, 0xC4);
            _expiredIconBrush = BrushFromArgb(0xFF, 0xBD, 0xC4, 0xD1);
        }

        SingleImageBorder.Background = _placeholderBg;
        SingleImageBorder.BorderBrush = _singleStrokeBrush;
        SingleFailureIcon.Foreground = _mutedTextBrush;
        SingleFailureText.Foreground = _mutedTextBrush;
        SingleExpiredPanel.Background = _expiredBgBrush;
        SingleExpiredIcon.Foreground = _expiredIconBrush;
        SingleExpiredTitle.Foreground = _expiredTitleBrush;
        SingleExpiredCaption.Foreground = _expiredCaptionBrush;
        SingleLoadingRing.Foreground = _gridHeaderFg;

        // PhotoStackControl lives inside scrolling MessagesListPanel rows; enforce Tier 3 (SolidTranslucent)
        // via LiquidGlassMaterialPolicy so zero live CompositionBackdropBrush effects run per row (#638/#678).
        LiquidGlassMaterialTier scrollSafeTier = LiquidGlassMaterialPolicy.ResolveTier(
            LiquidGlassSurfaceRole.ScrollingRow,
            LiquidGlassEnvironment.FullCapability);
        LiquidGlassMaterialTokens badgeTokens = NeoMumbleThemeHelper.GetLiquidGlassTokens(
            LiquidGlassSurfaceRole.ScrollingRow,
            scrollSafeTier,
            ActualTheme);

        GridCountPill.Background = _gridHeaderBg;
        GridCountPill.BorderBrush = LiquidGlassBrush.CreateSpecularBorderBrush(badgeTokens);
        GridCountPill.BorderThickness = new Thickness(1);
        GridCountText.Foreground = _gridHeaderFg;

        SwitchToStackButton.Background = _gridHeaderBg;
        SwitchToStackButton.BorderBrush = LiquidGlassBrush.CreateSpecularBorderBrush(badgeTokens);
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
        bool hasMetaDims = meta is { Width: > 0, Height: > 0 };
        (int Width, int Height)? resolvedDims = hasMetaDims
            ? (meta!.Width, meta.Height)
            : _dimensionCache?.Resolve(attachmentId, 0, 0);
        (double width, double height) = resolvedDims is { Width: > 0, Height: > 0 } known
            ? ComputeFittedSize(known.Width, known.Height, PhotoStackMetrics.SingleImageMaxWidth, PhotoStackMetrics.SingleImageMaxHeight)
            : (200.0, 150.0);

        SingleImageBorder.Width = width;
        SingleImageBorder.Height = height;
        SingleImageStage.Width = width;
        SingleImageStage.Height = height;
        SingleImageView.Width = width;
        SingleImageView.Height = height;
        SingleImageContainer.Background = BrushFromArgb(0, 0, 0, 0);
        SingleImageButton.ContextFlyout = null;
        SingleImageContainer.ContextFlyout = BuildPhotoContextFlyout(() => 0, SingleImageButton, includeLayoutToggle: false);
        UpdateSingleImageTail(attachmentId);

        OriginalDownloadState origState = GetOriginalState(attachmentId);
        bool isExpired = origState.IsExpired || _expiredIds.Contains(attachmentId);
        ApplyBadgeVisual(SingleDownloadingBadge, SingleDownloadingRing, SingleRetryButton, origState);
        UpdateSingleMediaBadges(attachmentId, isExpired);
        UpdateSingleAccessibility(origState);

        if (isExpired)
        {
            ApplySingleExpiredVisual();
            RegisterQuickLookFrameResolvers();
            return;
        }

        SingleExpiredPanel.Visibility = Visibility.Collapsed;
        SingleImageButton.IsEnabled = true;

        if (DecodedImageCache.Thumbnails.TryGet(GetThumbnailCacheKey(attachmentId), out BitmapImage? cached))
        {
            if (!hasMetaDims && cached.PixelWidth > 0 && cached.PixelHeight > 0)
            {
                _dimensionCache?.Record(attachmentId, cached.PixelWidth, cached.PixelHeight);
                (double cachedW, double cachedH) = ComputeFittedSize(
                    cached.PixelWidth,
                    cached.PixelHeight,
                    PhotoStackMetrics.SingleImageMaxWidth,
                    PhotoStackMetrics.SingleImageMaxHeight);
                SingleImageBorder.Width = cachedW;
                SingleImageBorder.Height = cachedH;
                SingleImageStage.Width = cachedW;
                SingleImageStage.Height = cachedH;
                SingleImageView.Width = cachedW;
                SingleImageView.Height = cachedH;
            }

            SingleImageView.Source = cached;
            SingleImageView.Visibility = Visibility.Visible;
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            SingleFailurePanel.Visibility = Visibility.Collapsed;
            UpdateSingleImageTail(attachmentId);
            RegisterQuickLookFrameResolvers();
            return;
        }

        if (_failedIds.Contains(attachmentId))
        {
            SingleImageView.Visibility = Visibility.Collapsed;
            SingleLoadingRing.IsActive = false;
            SingleLoadingRing.Visibility = Visibility.Collapsed;
            SingleFailurePanel.Visibility = Visibility.Visible;
            SingleImageTailPath.Visibility = Visibility.Collapsed;
            RegisterQuickLookFrameResolvers();
            return;
        }

        SingleImageView.Visibility = Visibility.Collapsed;
        SingleFailurePanel.Visibility = Visibility.Collapsed;
        SingleLoadingRing.IsActive = true;
        SingleLoadingRing.Visibility = Visibility.Visible;
        RegisterQuickLookFrameResolvers();

        _ = LoadThumbnailAsync(attachmentId, bitmap =>
        {
            if (!hasMetaDims && bitmap.PixelWidth > 0 && bitmap.PixelHeight > 0)
            {
                _dimensionCache?.Record(attachmentId, bitmap.PixelWidth, bitmap.PixelHeight);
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
            if (_expiredIds.Contains(attachmentId))
            {
                ApplySingleExpiredVisual();
            }
            else
            {
                SingleFailurePanel.Visibility = Visibility.Visible;
                SingleImageTailPath.Visibility = Visibility.Collapsed;
            }
        });
    }

    private void UpdateSingleImageTail(string attachmentId)
    {
        if (!_showSingleImageTail || _attachmentIds.Count != 1 || _failedIds.Contains(attachmentId) || _expiredIds.Contains(attachmentId))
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

    private MenuFlyout BuildPhotoContextFlyout(
        Func<int> indexProvider,
        Control originControl,
        bool includeLayoutToggle)
    {
        var menu = new MenuFlyout();
        PopulatePhotoContextFlyout(menu, indexProvider(), originControl, includeLayoutToggle);
        menu.Opening += (_, _) => PopulatePhotoContextFlyout(menu, indexProvider(), originControl, includeLayoutToggle);
        return menu;
    }

    private void PopulatePhotoContextFlyout(
        MenuFlyout menu,
        int index,
        Control originControl,
        bool includeLayoutToggle)
    {
        menu.Items.Clear();
        bool isChinese = CultureInfo.CurrentUICulture.Name.StartsWith("zh", StringComparison.OrdinalIgnoreCase);

        string? attachmentId = _attachmentIds.Count > 0
            ? _attachmentIds[PhotoStackMath.ClampIndex(index, _attachmentIds.Count)]
            : null;
        OriginalDownloadState origState = attachmentId is not null
            ? GetOriginalState(attachmentId)
            : OriginalDownloadState.Idle;
        bool isExpired = attachmentId is not null && (origState.IsExpired || _expiredIds.Contains(attachmentId));
        bool canOpenQuickLook = !isExpired && QuickLookOpenGate.Evaluate(origState) != QuickLookOpenGateDecision.BlockedDownloading;

        PhotoLayoutToggleAction layoutToggle = includeLayoutToggle && _attachmentIds.Count >= 2
            ? (_isGridMode ? PhotoLayoutToggleAction.ShowAsStack : PhotoLayoutToggleAction.ShowAsGrid)
            : PhotoLayoutToggleAction.None;

        PhotoMessageContextCallbacks? cb = _messageContextCallbacks;
        PhotoContextMenuItems items = PhotoContextMenuPolicy.Resolve(
            isExpired: isExpired,
            canOpenQuickLook: canOpenQuickLook,
            layoutToggle: layoutToggle,
            message: cb?.Message,
            isSent: cb?.IsSent == true,
            isChinese: isChinese,
            canReact: cb?.CanReact == true && cb.OnToggleReaction is not null,
            hasMoreEmojiHandler: cb?.OnMoreEmoji is not null,
            canReply: cb?.CanReply == true && cb.OnReply is not null,
            canEdit: cb?.CanEdit == true && cb.OnEdit is not null,
            canShowReadBy: cb?.CanShowReadBy == true && cb.OnShowReadBy is not null,
            canDelete: cb?.CanDelete == true && cb.OnDelete is not null);

        if (cb is not null && items.HasMessageActions)
        {
            if (items.QuickReactionEmojis.Count > 0 || items.ShowsMoreEmoji)
            {
                var reactionSub = new MenuFlyoutSubItem
                {
                    Text = isChinese ? "添加表情回应" : "Add Reaction",
                    Icon = new FontIcon { Glyph = "\uE76E" },
                };
                foreach (string emoji in items.QuickReactionEmojis)
                {
                    string capturedEmoji = emoji;
                    var emojiItem = new MenuFlyoutItem { Text = capturedEmoji };
                    emojiItem.Click += (_, _) => cb.OnToggleReaction?.Invoke(capturedEmoji);
                    reactionSub.Items.Add(emojiItem);
                }

                if (items.ShowsMoreEmoji)
                {
                    if (reactionSub.Items.Count > 0)
                    {
                        reactionSub.Items.Add(new MenuFlyoutSeparator());
                    }

                    var moreItem = new MenuFlyoutItem
                    {
                        Text = isChinese ? "更多表情…" : "More Emoji…",
                        Icon = new FontIcon { Glyph = "\uE710" },
                    };
                    moreItem.Click += (_, _) => cb.OnMoreEmoji?.Invoke(originControl);
                    reactionSub.Items.Add(moreItem);
                }

                menu.Items.Add(reactionSub);
            }

            if (items.ShowsReply)
            {
                var replyItem = new MenuFlyoutItem
                {
                    Text = isChinese ? "回复" : "Reply",
                    Icon = new FontIcon { Glyph = "\uE97A" },
                };
                replyItem.Click += (_, _) => cb.OnReply?.Invoke();
                menu.Items.Add(replyItem);
            }

            if (items.ShowsEdit)
            {
                var editItem = new MenuFlyoutItem
                {
                    Text = isChinese ? "编辑" : "Edit",
                    Icon = new FontIcon { Glyph = "\uE70F" },
                };
                editItem.Click += (_, _) => cb.OnEdit?.Invoke();
                menu.Items.Add(editItem);
            }

            if (items.ShowsReadBy)
            {
                var readByItem = new MenuFlyoutItem
                {
                    Text = ReadReceiptPolicy.FormatReadByMenuLabel(),
                    Icon = new FontIcon { Glyph = "\uE716" },
                };
                readByItem.Click += (_, _) => cb.OnShowReadBy?.Invoke();
                menu.Items.Add(readByItem);
            }

            if (items.CopyTextAction.Kind != MessageCopyActionKind.None && cb.OnCopyText is not null)
            {
                string textPayload = items.CopyTextAction.Text;
                var copyTextItem = new MenuFlyoutItem
                {
                    Text = isChinese ? "复制文本" : "Copy Text",
                    Icon = new FontIcon { Glyph = "\uE8C8" },
                };
                copyTextItem.Click += (_, _) => cb.OnCopyText(textPayload);
                menu.Items.Add(copyTextItem);
            }
        }

        if (items.HasImageActions)
        {
            if (menu.Items.Count > 0)
            {
                menu.Items.Add(new MenuFlyoutSeparator());
            }

            if (items.ShowsCopyImage)
            {
                var copyItem = new MenuFlyoutItem
                {
                    Text = isChinese ? "复制图片" : "Copy Image",
                    Icon = new FontIcon { Glyph = "\uE8C8" },
                };
                copyItem.Click += (_, _) => _ = CopyImageAtIndexAsync(index);
                menu.Items.Add(copyItem);
            }

            if (items.ShowsOpenInQuickLook)
            {
                var quickLookItem = new MenuFlyoutItem
                {
                    Text = isChinese ? "在快速查看中打开" : "Open in Quick Look",
                    Icon = new FontIcon { Glyph = "\uE8A7" },
                };
                quickLookItem.Click += (_, _) => RaiseGalleryRequest(index, originControl);
                menu.Items.Add(quickLookItem);
            }

            if (items.LayoutToggle != PhotoLayoutToggleAction.None)
            {
                if (items.ShowsCopyImage || items.ShowsOpenInQuickLook)
                {
                    menu.Items.Add(new MenuFlyoutSeparator());
                }

                bool toStack = items.LayoutToggle == PhotoLayoutToggleAction.ShowAsStack;
                var toggleItem = new MenuFlyoutItem
                {
                    Text = toStack
                        ? (isChinese ? "以堆叠显示" : "Show as Stack")
                        : (isChinese ? "以网格显示" : "Show as Grid"),
                    Icon = new FontIcon { Glyph = toStack ? "\uE8F1" : "\uE80A" },
                };
                toggleItem.Click += (_, _) =>
                {
                    StopLiveVideoPlayback();
                    _isGridMode = !_isGridMode;
                    RenderCurrentMode();
                };
                menu.Items.Add(toggleItem);
            }
        }

        if (cb is not null && items.ShowsDelete)
        {
            if (menu.Items.Count > 0)
            {
                menu.Items.Add(new MenuFlyoutSeparator());
            }

            SolidColorBrush destructiveBrush = _isLightTheme
                ? BrushFromArgb(0xFF, 0xD7, 0x00, 0x15)
                : BrushFromArgb(0xFF, 0xFF, 0x69, 0x61);
            var deleteItem = new MenuFlyoutItem
            {
                Text = isChinese ? "删除" : "Delete",
                Foreground = destructiveBrush,
                Icon = new FontIcon { Glyph = "\uE74D", Foreground = destructiveBrush },
            };
            deleteItem.Click += (_, _) => cb.OnDelete?.Invoke();
            menu.Items.Add(deleteItem);
        }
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

        await ClipboardImageWriter.TryCopyAsync(bytes);
    }

    private void RenderStackDeck()
    {
        _snapBackStoryboard?.Stop();
        _snapBackStoryboard = null;
        _topCardTranslate = null;
        _topCardRotate = null;
        _topShadowTranslate = null;
        _topShadowRotate = null;
        _topCardElement = null;
        _stackTopLiveVideoElement = null;

        StackDeckCanvas.Children.Clear();
        int count = _attachmentIds.Count;
        if (count == 0)
        {
            RegisterQuickLookFrameResolvers();
            return;
        }

        _currentIndex = PhotoStackMath.ClampIndex(_currentIndex, count);
        StackCounterText.Text = PhotoStackMath.FormatCounterBadge(_currentIndex, count);
        StackModeRoot.ContextFlyout = BuildPhotoContextFlyout(() => CurrentIndex, this, includeLayoutToggle: true);
        UpdateHoverChevrons();
        if (CurrentAttachmentId is string activeTopId)
        {
            OriginalDownloadState topState = GetOriginalState(activeTopId);
            bool topExpired = topState.IsExpired || _expiredIds.Contains(activeTopId);
            ApplyBadgeVisual(StackDownloadingBadge, StackDownloadingRing, StackRetryButton, topState);
            ApplyMediaBadges(StackLiveBadge, StackHdrBadge, activeTopId, topExpired);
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

            MediaPlayerElement? stackLiveElement = null;
            if (depth == 0)
            {
                stackLiveElement = new MediaPlayerElement
                {
                    AreTransportControlsEnabled = false,
                    AutoPlay = true,
                    Stretch = Stretch.UniformToFill,
                    IsHitTestVisible = false,
                    Visibility = Visibility.Collapsed,
                };
                _stackTopLiveVideoElement = stackLiveElement;
            }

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

            var expiredPanel = CreateCompactExpiredPanel(PhotoStackMetrics.StackCornerRadius);

            cardGrid.Children.Add(img);
            if (stackLiveElement is not null)
            {
                cardGrid.Children.Add(stackLiveElement);
            }

            cardGrid.Children.Add(ring);
            cardGrid.Children.Add(failIcon);
            cardGrid.Children.Add(expiredPanel);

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
            if (depth == 0)
            {
                _topCardElement = cardBorder;
            }

            bool cardExpired = _expiredIds.Contains(attachmentId) || GetOriginalState(attachmentId).IsExpired;
            if (cardExpired)
            {
                _expiredIds.Add(attachmentId);
                expiredPanel.Visibility = Visibility.Visible;
            }
            else if (DecodedImageCache.Thumbnails.TryGet(GetThumbnailCacheKey(attachmentId), out BitmapImage? cached))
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
                    if (_expiredIds.Contains(attachmentId))
                    {
                        expiredPanel.Visibility = Visibility.Visible;
                        if (string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
                        {
                            ApplyMediaBadges(StackLiveBadge, StackHdrBadge, attachmentId, isExpired: true);
                        }
                    }
                    else
                    {
                        failIcon.Visibility = Visibility.Visible;
                    }
                });
            }
        }

        RegisterQuickLookFrameResolvers();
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

            var tileLivePlayer = new MediaPlayerElement
            {
                AreTransportControlsEnabled = false,
                AutoPlay = true,
                Stretch = Stretch.UniformToFill,
                IsHitTestVisible = false,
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

            var tileExpiredPanel = CreateCompactExpiredPanel(PhotoStackMetrics.GridCornerRadius);

            tileGrid.Children.Add(img);
            tileGrid.Children.Add(tileLivePlayer);
            tileGrid.Children.Add(ring);
            tileGrid.Children.Add(failIcon);
            tileGrid.Children.Add(tileExpiredPanel);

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

            var tileLiveBadgeIcon = new FontIcon
            {
                Glyph = "\uE91F",
                FontSize = 9,
                Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                VerticalAlignment = VerticalAlignment.Center,
            };
            var tileLiveBadge = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(6, 6, 0, 0),
                Padding = new Thickness(6, 2.5, 6, 2.5),
                CornerRadius = new CornerRadius(11),
                Background = BrushFromArgb(0x8F, 0x00, 0x00, 0x00),
                BorderBrush = BrushFromArgb(0x47, 0xFF, 0xFF, 0xFF),
                BorderThickness = new Thickness(0.75),
                IsHitTestVisible = false,
                Visibility = Visibility.Collapsed,
                Child = new StackPanel
                {
                    Orientation = Orientation.Horizontal,
                    Spacing = 3,
                    VerticalAlignment = VerticalAlignment.Center,
                    Children =
                    {
                        tileLiveBadgeIcon,
                        new TextBlock
                        {
                            Text = "LIVE",
                            FontSize = 9,
                            FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                            CharacterSpacing = 30,
                            Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                            TextWrapping = TextWrapping.NoWrap,
                            VerticalAlignment = VerticalAlignment.Center,
                        },
                    },
                },
            };

            var tileHdrBadge = new Border
            {
                HorizontalAlignment = HorizontalAlignment.Right,
                VerticalAlignment = VerticalAlignment.Top,
                Margin = new Thickness(0, 6, 6, 0),
                Padding = new Thickness(5.5, 2.5, 5.5, 2.5),
                CornerRadius = new CornerRadius(11),
                Background = BrushFromArgb(0x8F, 0x00, 0x00, 0x00),
                BorderBrush = BrushFromArgb(0x47, 0xFF, 0xFF, 0xFF),
                BorderThickness = new Thickness(0.75),
                IsHitTestVisible = false,
                Visibility = Visibility.Collapsed,
                Child = new TextBlock
                {
                    Text = "HDR",
                    FontSize = 8.5,
                    FontWeight = Microsoft.UI.Text.FontWeights.Bold,
                    CharacterSpacing = 40,
                    Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                    TextWrapping = TextWrapping.NoWrap,
                    VerticalAlignment = VerticalAlignment.Center,
                },
            };

            var tileAudioToggleIcon = new FontIcon
            {
                Glyph = "\uE74F",
                FontSize = 9.5,
                Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            };
            var tileAudioToggleButton = new Button
            {
                Width = 22,
                Height = 22,
                MinWidth = 22,
                MinHeight = 22,
                Padding = new Thickness(0),
                Margin = new Thickness(6, 0, 0, 6),
                CornerRadius = new CornerRadius(11),
                HorizontalAlignment = HorizontalAlignment.Left,
                VerticalAlignment = VerticalAlignment.Bottom,
                Background = BrushFromArgb(0x94, 0x00, 0x00, 0x00),
                BorderBrush = BrushFromArgb(0x47, 0xFF, 0xFF, 0xFF),
                BorderThickness = new Thickness(0.75),
                Foreground = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF),
                Visibility = Visibility.Collapsed,
                Content = tileAudioToggleIcon,
            };
            tileAudioToggleButton.Resources["ButtonBackgroundPointerOver"] = BrushFromArgb(0xB8, 0x00, 0x00, 0x00);
            tileAudioToggleButton.Resources["ButtonBackgroundPressed"] = BrushFromArgb(0xD9, 0x00, 0x00, 0x00);
            tileAudioToggleButton.Resources["ButtonForegroundPointerOver"] = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF);
            tileAudioToggleButton.Resources["ButtonForegroundPressed"] = BrushFromArgb(0xFF, 0xFF, 0xFF, 0xFF);
            AutomationProperties.SetName(tileAudioToggleButton, "Unmute Live Photo");
            tileAudioToggleButton.Click += (_, _) => ToggleLiveVideoAudio();

            var tileOverlayHost = new Grid
            {
                Width = PhotoStackMetrics.GridTileWidth,
                Height = PhotoStackMetrics.GridTileHeight,
                Background = BrushFromArgb(0, 0, 0, 0),
                ContextFlyout = BuildPhotoContextFlyout(() => capturedIndex, tileButton, includeLayoutToggle: true),
            };
            tileOverlayHost.Children.Add(tileButton);
            tileOverlayHost.Children.Add(tileLiveBadge);
            tileOverlayHost.Children.Add(tileHdrBadge);
            tileOverlayHost.Children.Add(tileAudioToggleButton);
            tileOverlayHost.Children.Add(tileDownloadingBadge);
            tileOverlayHost.Children.Add(tileRetryButton);
            tileOverlayHost.PointerEntered += (_, _) =>
            {
                if (_isGridMode && !_isDisposed && !_expiredIds.Contains(capturedAttachmentId))
                {
                    StartLiveVideoPlaybackForAttachment(capturedAttachmentId, tileLivePlayer, isHoverTriggered: true);
                }
            };
            tileOverlayHost.PointerExited += (_, _) =>
            {
                if (string.Equals(_activeLiveVideoAttachmentId, capturedAttachmentId, StringComparison.Ordinal))
                {
                    StopLiveVideoPlayback();
                }
            };

            var tileRefs = new GridTileOverlayRefs(
                tileButton,
                tileBorder,
                tileDownloadingBadge,
                tileDownloadingRing,
                tileRetryButton,
                tileLiveBadge,
                tileLiveBadgeIcon,
                tileHdrBadge,
                tileAudioToggleButton,
                tileAudioToggleIcon,
                tileExpiredPanel,
                img,
                ring,
                failIcon,
                tileLivePlayer,
                i,
                count);
            _gridTileOverlays[attachmentId] = tileRefs;

            OriginalDownloadState tileState = GetOriginalState(attachmentId);
            bool tileExpired = tileState.IsExpired || _expiredIds.Contains(attachmentId);
            ApplyBadgeVisual(tileDownloadingBadge, tileDownloadingRing, tileRetryButton, tileState);
            ApplyMediaBadges(tileLiveBadge, tileHdrBadge, attachmentId, tileExpired);
            UpdateGridTileAccessibility(tileRefs, tileState);

            Grid.SetRow(tileOverlayHost, i / 2);
            Grid.SetColumn(tileOverlayHost, i % 2);
            PhotoGridContainer.Children.Add(tileOverlayHost);

            if (tileExpired)
            {
                _expiredIds.Add(attachmentId);
                ApplyGridTileExpiredVisual(tileRefs);
            }
            else if (DecodedImageCache.Thumbnails.TryGet(GetThumbnailCacheKey(attachmentId), out BitmapImage? cached))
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
                    if (_expiredIds.Contains(attachmentId))
                    {
                        ApplyGridTileExpiredVisual(tileRefs);
                    }
                    else
                    {
                        failIcon.Visibility = Visibility.Visible;
                    }
                });
            }
        }

        RegisterQuickLookFrameResolvers();
    }

    private void RegisterQuickLookFrameResolvers()
    {
        QuickLookFrameStore? store = _frameStore;
        if (store is null)
        {
            return;
        }

        store.UnregisterOwner(this);
        if (_isDisposed || _attachmentIds.Count == 0)
        {
            return;
        }

        if (_attachmentIds.Count == 1)
        {
            string attachmentId = _attachmentIds[0];
            if (!_expiredIds.Contains(attachmentId))
            {
                store.SetPrimaryResolver(
                    attachmentId,
                    owner: this,
                    fillsBounds: false,
                    resolver: () => ResolveLiveSourceRect(SingleImageBorder));
            }

            return;
        }

        if (_isGridMode)
        {
            foreach (KeyValuePair<string, GridTileOverlayRefs> pair in _gridTileOverlays)
            {
                if (_expiredIds.Contains(pair.Key))
                {
                    continue;
                }

                Border tileBorder = pair.Value.TileBorder;
                store.SetPrimaryResolver(
                    pair.Key,
                    owner: this,
                    fillsBounds: true,
                    resolver: () => ResolveLiveSourceRect(tileBorder));
            }

            return;
        }

        if (CurrentAttachmentId is string topId && !_expiredIds.Contains(topId))
        {
            UIElement target = _topCardElement ?? (UIElement)StackDeckCanvas;
            Func<QuickLookSourceRect?> stackResolver = () => ResolveLiveSourceRect(target);
            store.SetPrimaryResolver(topId, owner: this, fillsBounds: true, resolver: stackResolver);
            foreach (string id in _attachmentIds)
            {
                if (!string.Equals(id, topId, StringComparison.Ordinal) && !_expiredIds.Contains(id))
                {
                    store.SetFallbackResolver(id, owner: this, fillsBounds: true, resolver: stackResolver);
                }
            }
        }
    }

    private QuickLookSourceRect? ResolveLiveSourceRect(UIElement element)
    {
        try
        {
            if (_isDisposed || element.XamlRoot is null)
            {
                return null;
            }

            if (element.ActualSize.X <= 0 || element.ActualSize.Y <= 0)
            {
                return QuickLookSourceRect.Empty;
            }

            GeneralTransform transform = element.TransformToVisual(null);
            global::Windows.Foundation.Rect transformed = transform.TransformBounds(
                new global::Windows.Foundation.Rect(0, 0, element.ActualSize.X, element.ActualSize.Y));
            var rawRect = new QuickLookSourceRect(
                transformed.X,
                transformed.Y,
                transformed.Width,
                transformed.Height);

            var windowBounds = new QuickLookSourceRect(
                0.0,
                0.0,
                element.XamlRoot.Size.Width,
                element.XamlRoot.Size.Height);
            QuickLookSourceRect visibleViewport = _viewportProvider?.Invoke() is { IsValid: true } scrollViewport
                ? QuickLookSourceRect.ClipToViewport(scrollViewport, windowBounds)
                : windowBounds;
            return QuickLookSourceRect.ClipToViewport(rawRect, visibleViewport);
        }
        catch
        {
            return null;
        }
    }

    private static string GetThumbnailCacheKey(string attachmentId) =>
        DecodedImageBudget.BuildSizedKey(
            $"thumb:{attachmentId}",
            DecodedImageBudget.DefaultPhotoStackDecodePixelWidth,
            0);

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

        string cacheKey = GetThumbnailCacheKey(attachmentId);
        if (DecodedImageCache.Thumbnails.TryGet(cacheKey, out BitmapImage? cached))
        {
            onSuccess(cached);
            return;
        }

        long cacheGen = DecodedImageCache.Thumbnails.CurrentGeneration;
        var cts = new CancellationTokenSource();
        _activeLoads.Add(cts);
        try
        {
            byte[] bytes = await loader(attachmentId, AttachmentVariant.Thumb, cts.Token);
            if (cts.IsCancellationRequested || _isDisposed)
            {
                return;
            }

            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(
                bytes,
                decodePixelWidth: DecodedImageBudget.DefaultPhotoStackDecodePixelWidth,
                decodePixelHeight: 0,
                cancellationToken: cts.Token);
            if (cts.IsCancellationRequested || _isDisposed)
            {
                return;
            }

            _thumbBytesCache[attachmentId] = bytes;
            int w = bitmap.PixelWidth > 0 ? bitmap.PixelWidth : DecodedImageBudget.DefaultPhotoStackDecodePixelWidth;
            int h = bitmap.PixelHeight > 0 ? bitmap.PixelHeight : (int)PhotoStackMetrics.SingleImageMaxHeight;
            DecodedImageCache.Thumbnails.Set(cacheKey, bitmap, DecodedImageBudget.EstimateDecodedBytes(w, h), cacheGen);
            onSuccess(bitmap);
        }
        catch (OperationCanceledException)
        {
        }
        catch (MumboApiException ex) when (ex.IsAttachmentExpired)
        {
            if (!cts.IsCancellationRequested && !_isDisposed)
            {
                _expiredIds.Add(attachmentId);
                _originalStates[attachmentId] = OriginalDownloadState.Expired;
                onFailure();
            }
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

        StopLiveVideoPlayback();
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
        string baseLabel = _attachmentIds.Count > 0
            ? BuildMediaDescriptorLabel("Image attachment", _attachmentIds[0], state.IsExpired)
            : "Image attachment";
        (string name, string helpText) = FormatAccessibility(baseLabel, state);
        AutomationProperties.SetName(this, name);
        AutomationProperties.SetHelpText(this, helpText);
        AutomationProperties.SetName(SingleImageButton, name);
        AutomationProperties.SetHelpText(SingleImageButton, helpText);
    }

    private void UpdateGridTileAccessibility(GridTileOverlayRefs refs, OriginalDownloadState state)
    {
        string id = refs.Index >= 0 && refs.Index < _attachmentIds.Count ? _attachmentIds[refs.Index] : string.Empty;
        string baseLabel = BuildMediaDescriptorLabel($"Photo {refs.Index + 1} of {refs.Total}", id, state.IsExpired);
        (string name, string helpText) = FormatAccessibility(baseLabel, state);
        AutomationProperties.SetName(refs.TileButton, name);
        AutomationProperties.SetHelpText(refs.TileButton, helpText);
    }

    private string BuildMediaDescriptorLabel(string baseLabel, string attachmentId, bool isExpired)
    {
        if (isExpired)
        {
            return baseLabel;
        }

        MediaBadgeVisibility badges = MediaBadgeVisibility.Compute(_metadataProvider?.Invoke(attachmentId), isExpired: false);
        var parts = new List<string>(3) { baseLabel };
        if (badges.ShowLiveBadge)
        {
            parts.Add("Live Photo");
        }

        if (badges.ShowHdrBadge)
        {
            parts.Add("HDR");
        }

        return string.Join(", ", parts);
    }

    private static (string Name, string HelpText) FormatAccessibility(string baseLabel, OriginalDownloadState state) =>
        state.Status switch
        {
            OriginalDownloadStatus.Expired => (
                $"{baseLabel}, {ExpiredMediaLabel.FormatTitle()}",
                string.Empty),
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
            case QuickLookOpenGateDecision.BlockedExpired:
            case QuickLookOpenGateDecision.BlockedDownloading:
                // Expired or downloading: block opening, keep stack cycling/toggle interactive.
                return;

            case QuickLookOpenGateDecision.RetryRequired:
                RetryOriginalRequested?.Invoke(this, activeId);
                return;

            case QuickLookOpenGateDecision.BlockedNotReady:
                EnqueueOriginalRequested?.Invoke(this, activeId);
                return;

            case QuickLookOpenGateDecision.Allowed:
                StopLiveVideoPlayback();
                bool fillsBounds = _attachmentIds.Count >= 2;
                UIElement boundsTarget = originBoundsElement
                    ?? (_isGridMode && _gridTileOverlays.TryGetValue(activeId, out GridTileOverlayRefs? tileRef)
                        ? (UIElement)tileRef.TileBorder
                        : originControl);
                global::Windows.Foundation.Rect? bounds = TryComputeOriginBounds(boundsTarget);
                GalleryRequested?.Invoke(
                    this,
                    new PhotoStackGalleryEventArgs(
                        _attachmentIds.ToArray(),
                        safeIndex,
                        bounds,
                        originControl,
                        fillsBounds));
                break;
        }
    }

    private global::Windows.Foundation.Rect? TryComputeOriginBounds(UIElement element)
    {
        QuickLookSourceRect? live = ResolveLiveSourceRect(element);
        if (live is { IsValid: true } rect)
        {
            return new global::Windows.Foundation.Rect(rect.X, rect.Y, rect.Width, rect.Height);
        }

        return null;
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

    private void SingleAudioToggleButton_Click(object sender, RoutedEventArgs e) =>
        ToggleLiveVideoAudio();

    private void StackAudioToggleButton_Click(object sender, RoutedEventArgs e) =>
        ToggleLiveVideoAudio();

    private void SwitchToGridButton_Click(object sender, RoutedEventArgs e)
    {
        StopLiveVideoPlayback();
        _isGridMode = true;
        RenderCurrentMode();
    }

    private void SwitchToStackButton_Click(object sender, RoutedEventArgs e)
    {
        StopLiveVideoPlayback();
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

    internal void ApplyTopCardDrag(double dx)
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
            if (AttachmentUploadLimits.IsValidAttachmentId(topId) && !_expiredIds.Contains(topId))
            {
                PrefetchRequested?.Invoke(this, topId);
                if (_attachmentIds.Count == 1)
                {
                    StartLiveVideoPlaybackForAttachment(topId, SingleLiveVideoPlayer, isHoverTriggered: true);
                }
                else if (!_isGridMode && _stackTopLiveVideoElement is not null)
                {
                    StartLiveVideoPlaybackForAttachment(topId, _stackTopLiveVideoElement, isHoverTriggered: true);
                }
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

        StopLiveVideoPlayback();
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

        if (e.Key == global::Windows.System.VirtualKey.Enter
            && !hasModifiers
            && _attachmentIds.Count > 0)
        {
            string topId = _attachmentIds[PhotoStackMath.ClampIndex(_currentIndex, _attachmentIds.Count)];
            if (!_expiredIds.Contains(topId) && MediaBadgeVisibility.Compute(_metadataProvider?.Invoke(topId), isExpired: false).ShowLiveBadge)
            {
                if (_livePlaybackState.IsPlaying && string.Equals(_activeLiveVideoAttachmentId, topId, StringComparison.Ordinal))
                {
                    StopLiveVideoPlayback();
                }
                else if (_attachmentIds.Count == 1)
                {
                    StartLiveVideoPlaybackForAttachment(topId, SingleLiveVideoPlayer, isHoverTriggered: false);
                }
                else if (!_isGridMode && _stackTopLiveVideoElement is not null)
                {
                    StartLiveVideoPlaybackForAttachment(topId, _stackTopLiveVideoElement, isHoverTriggered: false);
                }

                e.Handled = true;
                return;
            }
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

    private void UpdateSingleMediaBadges(string attachmentId, bool isExpired) =>
        ApplyMediaBadges(SingleLiveBadge, SingleHdrBadge, attachmentId, isExpired);

    private void ApplyMediaBadges(Border liveBadge, Border hdrBadge, string attachmentId, bool isExpired)
    {
        MediaBadgeVisibility visibility = MediaBadgeVisibility.Compute(_metadataProvider?.Invoke(attachmentId), isExpired);
        liveBadge.Visibility = visibility.ShowLiveBadge ? Visibility.Visible : Visibility.Collapsed;
        hdrBadge.Visibility = visibility.ShowHdrBadge ? Visibility.Visible : Visibility.Collapsed;
    }

    private void ApplySingleExpiredVisual()
    {
        StopLiveVideoPlayback();
        SingleImageView.Source = null;
        SingleImageView.Visibility = Visibility.Collapsed;
        SingleLoadingRing.IsActive = false;
        SingleLoadingRing.Visibility = Visibility.Collapsed;
        SingleFailurePanel.Visibility = Visibility.Collapsed;
        SingleDownloadingBadge.Visibility = Visibility.Collapsed;
        SingleDownloadingRing.IsActive = false;
        SingleRetryButton.Visibility = Visibility.Collapsed;
        SingleLiveBadge.Visibility = Visibility.Collapsed;
        SingleHdrBadge.Visibility = Visibility.Collapsed;
        SingleAudioToggleButton.Visibility = Visibility.Collapsed;
        SingleImageTailPath.Visibility = Visibility.Collapsed;
        SingleImageButton.Margin = new Thickness(0);
        SingleImageButton.IsEnabled = false;

        string title = ExpiredMediaLabel.FormatTitle();
        SingleExpiredTitle.Text = title;
        string? retentionCaption = ExpiredMediaLabel.FormatRetentionCaption(_retentionPolicyProvider?.Invoke());
        if (!string.IsNullOrEmpty(retentionCaption))
        {
            SingleExpiredCaption.Text = retentionCaption;
            SingleExpiredCaption.Visibility = Visibility.Visible;
        }
        else
        {
            SingleExpiredCaption.Visibility = Visibility.Collapsed;
        }

        AutomationProperties.SetName(SingleExpiredPanel, title);
        SingleExpiredPanel.Visibility = Visibility.Visible;
    }

    private void ApplyGridTileExpiredVisual(GridTileOverlayRefs refs)
    {
        if (string.Equals(_activeLiveVideoAttachmentId, _attachmentIds.ElementAtOrDefault(refs.Index), StringComparison.Ordinal))
        {
            StopLiveVideoPlayback();
        }

        refs.TileImage.Source = null;
        refs.TileImage.Visibility = Visibility.Collapsed;
        refs.LoadingRing.IsActive = false;
        refs.LoadingRing.Visibility = Visibility.Collapsed;
        refs.FailIcon.Visibility = Visibility.Collapsed;
        refs.DownloadingBadge.Visibility = Visibility.Collapsed;
        refs.DownloadingRing.IsActive = false;
        refs.RetryButton.Visibility = Visibility.Collapsed;
        refs.LiveBadge.Visibility = Visibility.Collapsed;
        refs.HdrBadge.Visibility = Visibility.Collapsed;
        refs.AudioToggleButton.Visibility = Visibility.Collapsed;
        refs.TileButton.IsEnabled = false;
        refs.ExpiredPanel.Visibility = Visibility.Visible;
    }

    private Border CreateCompactExpiredPanel(double cornerRadius)
    {
        string title = ExpiredMediaLabel.FormatTitle();
        var panel = new Border
        {
            Padding = new Thickness(8),
            CornerRadius = new CornerRadius(cornerRadius),
            Background = _expiredBgBrush,
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            Visibility = Visibility.Collapsed,
            Child = new StackPanel
            {
                Spacing = 4,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
                Children =
                {
                    new FontIcon
                    {
                        Glyph = "\uE81C",
                        FontSize = 18,
                        Foreground = _expiredIconBrush,
                        HorizontalAlignment = HorizontalAlignment.Center,
                    },
                    new TextBlock
                    {
                        Text = title,
                        FontSize = 10.5,
                        FontWeight = Microsoft.UI.Text.FontWeights.SemiBold,
                        Foreground = _expiredTitleBrush,
                        TextAlignment = TextAlignment.Center,
                        TextWrapping = TextWrapping.Wrap,
                        MaxLines = 2,
                        HorizontalAlignment = HorizontalAlignment.Center,
                    },
                },
            },
        };
        AutomationProperties.SetName(panel, title);
        return panel;
    }

    private void StartLiveVideoPlaybackForAttachment(
        string attachmentId,
        MediaPlayerElement targetElement,
        bool isHoverTriggered)
    {
        if (_isDisposed
            || _loadLiveVideoFileAsync is null
            || _expiredIds.Contains(attachmentId)
            || GetOriginalState(attachmentId).IsExpired)
        {
            return;
        }

        MediaBadgeVisibility badges = MediaBadgeVisibility.Compute(_metadataProvider?.Invoke(attachmentId), isExpired: false);
        if (!badges.ShowLiveBadge)
        {
            return;
        }

        if (string.Equals(_activeLiveVideoAttachmentId, attachmentId, StringComparison.Ordinal)
            && ReferenceEquals(_activeLiveVideoElement, targetElement)
            && _livePlaybackState.IsPlaying)
        {
            return;
        }

        StopLiveVideoPlayback();

        var cts = new CancellationTokenSource();
        _liveVideoCts = cts;
        _activeLiveVideoAttachmentId = attachmentId;
        _activeLiveVideoElement = targetElement;
        _ = LoadAndStartLiveVideoAsync(attachmentId, targetElement, isHoverTriggered, cts);
    }

    private async Task LoadAndStartLiveVideoAsync(
        string attachmentId,
        MediaPlayerElement targetElement,
        bool isHoverTriggered,
        CancellationTokenSource cts)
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
                || _isDisposed
                || string.IsNullOrEmpty(filePath)
                || !File.Exists(filePath)
                || !ReferenceEquals(_liveVideoCts, cts))
            {
                return;
            }

            bool isVoiceCallOrHoverMuted = _shouldMuteLivePhotoByDefault?.Invoke(isHoverTriggered) ?? true;
            _livePlaybackState.BeginPlayback(
                isVoiceCallActive: isVoiceCallOrHoverMuted,
                isDeafened: false,
                isHoverTriggered: isHoverTriggered);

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
                targetElement.SetMediaPlayer(player);
                targetElement.Visibility = Visibility.Visible;
            }
            catch
            {
                try
                {
                    targetElement.SetMediaPlayer(null);
                    targetElement.Visibility = Visibility.Collapsed;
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
            UpdateLiveAudioToggleVisual(attachmentId, isPlaying: true);
        }
        catch (OperationCanceledException)
        {
        }
        catch (MumboApiException ex) when (ex.IsAttachmentExpired)
        {
            if (!_isDisposed && !cts.IsCancellationRequested)
            {
                _expiredIds.Add(attachmentId);
                UpdateOriginalDownloadState(attachmentId, OriginalDownloadState.Expired);
            }
        }
        catch
        {
            // Gracefully fall back to still image if codec/media pipeline is unavailable.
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

    private void ToggleLiveVideoAudio()
    {
        if (!_livePlaybackState.IsPlaying || _liveMediaPlayer is null || _activeLiveVideoAttachmentId is null)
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

        UpdateLiveAudioToggleVisual(_activeLiveVideoAttachmentId, isPlaying: true);
    }

    private void UpdateLiveAudioToggleVisual(string attachmentId, bool isPlaying)
    {
        bool isMuted = _livePlaybackState.IsMuted;
        string glyph = isMuted ? "\uE74F" : "\uE767";
        string label = isMuted ? "Unmute Live Photo" : "Mute Live Photo";
        string liveGlyph = isPlaying ? "\uE768" : "\uE91F";

        if (_attachmentIds.Count == 1)
        {
            SingleAudioToggleIcon.Glyph = glyph;
            AutomationProperties.SetName(SingleAudioToggleButton, label);
            ToolTipService.SetToolTip(SingleAudioToggleButton, label);
            SingleAudioToggleButton.Visibility = isPlaying ? Visibility.Visible : Visibility.Collapsed;
            SingleLiveBadgeIcon.Glyph = liveGlyph;
            return;
        }

        if (_isGridMode)
        {
            if (_gridTileOverlays.TryGetValue(attachmentId, out GridTileOverlayRefs? refs))
            {
                refs.AudioToggleIcon.Glyph = glyph;
                AutomationProperties.SetName(refs.AudioToggleButton, label);
                ToolTipService.SetToolTip(refs.AudioToggleButton, label);
                refs.AudioToggleButton.Visibility = isPlaying ? Visibility.Visible : Visibility.Collapsed;
                refs.LiveBadgeIcon.Glyph = liveGlyph;
            }

            return;
        }

        StackAudioToggleIcon.Glyph = glyph;
        AutomationProperties.SetName(StackAudioToggleButton, label);
        ToolTipService.SetToolTip(StackAudioToggleButton, label);
        StackAudioToggleButton.Visibility = isPlaying ? Visibility.Visible : Visibility.Collapsed;
        StackLiveBadgeIcon.Glyph = liveGlyph;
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

        string? previousId = _activeLiveVideoAttachmentId;
        MediaPlayerElement? previousElement = _activeLiveVideoElement;
        global::Windows.Media.Playback.MediaPlayer? player = _liveMediaPlayer;
        global::Windows.Media.Core.MediaSource? source = _liveMediaSource;

        _activeLiveVideoAttachmentId = null;
        _activeLiveVideoElement = null;
        _liveMediaPlayer = null;
        _liveMediaSource = null;
        _livePlaybackState.EndPlayback();

        if (previousElement is not null)
        {
            try
            {
                previousElement.Visibility = Visibility.Collapsed;
                previousElement.SetMediaPlayer(null);
            }
            catch
            {
            }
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

        if (previousId is not null)
        {
            UpdateLiveAudioToggleVisual(previousId, isPlaying: false);
        }
        else
        {
            SingleAudioToggleButton.Visibility = Visibility.Collapsed;
            StackAudioToggleButton.Visibility = Visibility.Collapsed;
            SingleLiveBadgeIcon.Glyph = "\uE91F";
            StackLiveBadgeIcon.Glyph = "\uE91F";
        }
    }

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));
}
