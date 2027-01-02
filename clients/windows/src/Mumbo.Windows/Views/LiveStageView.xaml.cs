using System.Globalization;
using System.Runtime.InteropServices.WindowsRuntime;
using Microsoft.UI;
using Microsoft.UI.Dispatching;
using Microsoft.UI.Text;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Automation;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Mumbo.Windows.Theme;

namespace Mumbo.Windows.Views;

/// <summary>
/// Dual-track LiveStage viewer replicating <c>docs/ui-reference/live-stage-whip/</c> in native WinUI 3.
/// Defaults to unsubscribed on-demand Watch Live cards, switches up to 2 concurrent streams,
/// renders tightly packed RGBA8888 frames via <see cref="WriteableBitmap"/> (BGRA8 swizzle at UI boundary),
/// and provides independent stream audio controls honoring <c>volume_backend</c>.
/// </summary>
public sealed partial class LiveStageView : UserControl
{
    private const double InlinePlayerHeight = 240.0;
    private const double TheatrePlayerHeight = 400.0;
    private const double ThumbnailWidth = 144.0;
    private const double ThumbnailHeight = 81.0;
    private const int FramePollIntervalMs = 33; // ~30 fps cap
    private const int MaxVideoBufferBytes = (int)(LiveStageConstants.MaxVideoWidth * LiveStageConstants.MaxVideoHeight * 4);

    private static readonly SolidColorBrush BrushLiveRed = BrushFromArgb(0xFF, 0xEB, 0x38, 0x45);
    private static readonly SolidColorBrush BrushScreenTint = BrushFromArgb(0x40, 0x32, 0xAD, 0xE6);
    private static readonly SolidColorBrush BrushWhipTint = BrushFromArgb(0x40, 0xBF, 0x5A, 0xF2);
    private static readonly SolidColorBrush BrushLightScreenTint = BrushFromArgb(0x33, 0x32, 0xAD, 0xE6);
    private static readonly SolidColorBrush BrushLightWhipTint = BrushFromArgb(0x33, 0xAF, 0x52, 0xDE);
    private static readonly SolidColorBrush BrushCardFill = BrushFromArgb(0x20, 0xFF, 0xFF, 0xFF);
    private static readonly SolidColorBrush BrushCardBorder = BrushFromArgb(0x26, 0xFF, 0xFF, 0xFF);
    private static readonly SolidColorBrush BrushLightCardFill = BrushFromArgb(0xE6, 0xFF, 0xFF, 0xFF);
    private static readonly SolidColorBrush BrushLightCardBorder = BrushFromArgb(0x1A, 0x00, 0x00, 0x00);
    private static readonly SolidColorBrush BrushLightPrimaryText = BrushFromArgb(0xFF, 0x1C, 0x1C, 0x1E);
    private static readonly SolidColorBrush BrushLightSecondaryText = BrushFromArgb(0x99, 0x3C, 0x3C, 0x43);
    private static readonly SolidColorBrush BrushThumbActiveBorder = BrushFromArgb(0xFF, 0x0A, 0x84, 0xFF);
    private static readonly SolidColorBrush BrushMutedRed = BrushFromArgb(0xFF, 0xFF, 0x45, 0x3A);
    private static readonly SolidColorBrush BrushSplitBannerLightFill = BrushFromArgb(0x1A, 0xFF, 0x95, 0x00);
    private static readonly SolidColorBrush BrushSplitBannerDarkFill = BrushFromArgb(0x24, 0xFF, 0x95, 0x00);
    private static readonly SolidColorBrush BrushWhite = new(Colors.White);
    private static readonly SolidColorBrush BrushSecondaryWhite = BrushFromArgb(0xB8, 0xFF, 0xFF, 0xFF);

    private MumboSessionStore? _session;
    private DispatcherQueueTimer? _frameTimer;
    private WriteableBitmap? _videoBitmap;
    private byte[] _rgbaBuffer = [];
    private byte[] _bgraBuffer = [];
    private int _bitmapWidth;
    private int _bitmapHeight;
    private bool _isTheatreMode;
    private bool _isFullscreen;
    private bool _showStatsHud;
    private bool _isUpdatingVolumeSlider;
    private float _lastNonZeroVolume = 1.0f;
    private string? _currentChannelId;
    private string? _renderedTrackSid;
    private string _lastCardsSignature = string.Empty;
    private string _lastThumbsSignature = string.Empty;
    private bool _animationsEnabled = ReadOsAnimationsEnabled();

    public LiveStageView()
    {
        InitializeComponent();
        ActualThemeChanged += LiveStageView_ActualThemeChanged;
        Unloaded += LiveStageView_Unloaded;
    }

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

    /// <summary>Updates OS animation preference (<c>UISettings.AnimationsEnabled</c>).</summary>
    public void SetAnimationsEnabled(bool animationsEnabled) =>
        _animationsEnabled = animationsEnabled;

    private void LiveStageView_ActualThemeChanged(FrameworkElement sender, object args)
    {
        _lastCardsSignature = string.Empty;
        _lastThumbsSignature = string.Empty;
        if (_session is not null)
        {
            RefreshFromSession(_currentChannelId);
        }
    }

    /// <summary>Raised when the user toggles fullscreen mode on the LiveStage.</summary>
    public event EventHandler<bool>? FullscreenToggleRequested;

    /// <summary>Binds this view to the active <see cref="MumboSessionStore"/>.</summary>
    public void BindSession(MumboSessionStore session)
    {
        _session = session ?? throw new ArgumentNullException(nameof(session));
        EnsureFrameTimer();
    }

    /// <summary>Updates the displayed channel streams, local screen-share bar, and active player chrome.</summary>
    public void RefreshFromSession(string? targetChannelId)
    {
        if (_session is null)
        {
            Visibility = Visibility.Collapsed;
            StopFrameTimer();
            return;
        }

        _currentChannelId = targetChannelId;
        IReadOnlyList<LiveStream> channelStreams = string.IsNullOrEmpty(targetChannelId)
            ? []
            : _session.GetLiveStreamsForChannel(targetChannelId);
        IReadOnlyList<string> subscribedIds = _session.SubscribedStreamIds;
        bool isLocalSharing = _session.IsScreenShareEnabled;
        string? splitError = _session.SplitStreamError;
        bool hasSplitError = !string.IsNullOrWhiteSpace(splitError);
        string? splitBadgeLabel = _session.SplitNodeBadgeLabel;
        bool hasAnyContent = channelStreams.Count > 0 || subscribedIds.Count > 0 || isLocalSharing || hasSplitError;

        Visibility = hasAnyContent ? Visibility.Visible : Visibility.Collapsed;
        if (!hasAnyContent)
        {
            StopFrameTimer();
            ClearVideoSurface();
            return;
        }

        UpdateSplitErrorBanner(splitError, splitBadgeLabel);
        UpdateSplitBadges(splitBadgeLabel);

        UiMotionHelper.AnimateVisibility(
            LocalShareBanner,
            visible: isLocalSharing,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Top);
        if (isLocalSharing)
        {
            LocalShareStatusText.Text = $"Sharing your screen · {_session.ScreenSharePreset} (video only)";
        }

        if (subscribedIds.Count == 0)
        {
            UiMotionHelper.AnimateVisibility(
                ActiveStageContainer,
                visible: false,
                UiMotionTokenKind.StateCrossfade,
                _animationsEnabled);
            ThumbnailSwitcherScroll.Visibility = Visibility.Collapsed;
            StopFrameTimer();
            ClearVideoSurface();

            if (channelStreams.Count > 0)
            {
                UiMotionHelper.AnimateVisibility(
                    OnDemandShelf,
                    visible: true,
                    UiMotionTokenKind.BannerSlide,
                    _animationsEnabled,
                    edge: BannerSlideEdge.Top);
                RebuildOnDemandShelf(channelStreams, targetChannelId);
            }
            else
            {
                UiMotionHelper.AnimateVisibility(
                    OnDemandShelf,
                    visible: false,
                    UiMotionTokenKind.BannerSlide,
                    _animationsEnabled,
                    edge: BannerSlideEdge.Top);
            }

            return;
        }

        UiMotionHelper.AnimateVisibility(
            OnDemandShelf,
            visible: false,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Top);
        UiMotionHelper.AnimateVisibility(
            ActiveStageContainer,
            visible: true,
            UiMotionTokenKind.StateCrossfade,
            _animationsEnabled);
        ActiveStageContainer.Height = _isTheatreMode ? TheatrePlayerHeight : InlinePlayerHeight;

        string focusedId = _session.WatchedStreamId ?? subscribedIds[0];
        if (!string.Equals(_renderedTrackSid, focusedId, StringComparison.Ordinal))
        {
            _renderedTrackSid = focusedId;
            ClearVideoSurface();
        }

        LiveStream? focusedStream = FindStreamByKey(channelStreams, focusedId);
        LiveTracksSnapshot snapshot = _session.LiveTracksSnapshot;
        LiveVideoTrackSnapshot? focusedTrack = snapshot.VideoTracks.FirstOrDefault(
            t => string.Equals(t.TrackSid, focusedId, StringComparison.Ordinal));

        StageSourceBadgeText.Text = focusedStream?.SourceBadgeLabel ??
            (string.Equals(focusedTrack?.Origin, "whip_ingress", StringComparison.Ordinal) ? "WHIP" : "SCREEN");
        StageTitleText.Text = focusedStream?.DisplayTitle ??
            (!string.IsNullOrWhiteSpace(focusedTrack?.ParticipantName) ? focusedTrack.ParticipantName : focusedId);
        StageResolutionText.Text = focusedTrack is { Width: > 0, Height: > 0 }
            ? $"{focusedTrack.Width}×{focusedTrack.Height}"
            : (focusedStream?.Preset ?? string.Empty);

        UpdateAudioControls(focusedId, focusedTrack?.PairedAudioTrackSid);
        UpdateStatsHud(focusedId, focusedStream, focusedTrack, snapshot, subscribedIds.Count);
        RebuildThumbnailSwitcher(channelStreams, subscribedIds, focusedId);
        StartFrameTimer();
    }

    public void SetFullscreenState(bool isFullscreen)
    {
        _isFullscreen = isFullscreen;
        FullscreenIcon.Glyph = isFullscreen ? "\uE923" : "\uE9A6";
        AutomationProperties.SetName(FullscreenButton, isFullscreen ? "Exit fullscreen" : "Open fullscreen");
    }

    public void Shutdown()
    {
        StopFrameTimer();
        ClearVideoSurface();
    }

    private void LiveStageView_Unloaded(object sender, RoutedEventArgs e) => StopFrameTimer();

    private void EnsureFrameTimer()
    {
        if (_frameTimer is not null || DispatcherQueue is not { } queue)
        {
            return;
        }

        _frameTimer = queue.CreateTimer();
        _frameTimer.Interval = TimeSpan.FromMilliseconds(FramePollIntervalMs);
        _frameTimer.IsRepeating = true;
        _frameTimer.Tick += FrameTimer_Tick;
    }

    private void StartFrameTimer()
    {
        EnsureFrameTimer();
        if (_frameTimer is not null && !_frameTimer.IsRunning)
        {
            _frameTimer.Start();
        }
    }

    private void StopFrameTimer()
    {
        if (_frameTimer is not null && _frameTimer.IsRunning)
        {
            _frameTimer.Stop();
        }
    }

    private void FrameTimer_Tick(DispatcherQueueTimer sender, object args)
    {
        if (_session is null || string.IsNullOrEmpty(_renderedTrackSid))
        {
            StopFrameTimer();
            return;
        }

        PollAndRenderFrame(_renderedTrackSid);
    }

    private void PollAndRenderFrame(string trackSid)
    {
        if (_session is null)
        {
            return;
        }

        if (_rgbaBuffer.Length == 0)
        {
            _rgbaBuffer = new byte[1280 * 720 * 4];
        }

        VideoFramePollStatus status = _session.TryPollVideoFrameRgba(trackSid, _rgbaBuffer, out VideoFrameMetadata meta);
        if (status == VideoFramePollStatus.BufferTooSmall && meta.RequiredByteCount > 0)
        {
            ulong required = meta.RequiredByteCount;
            if (required > (ulong)MaxVideoBufferBytes)
            {
                return;
            }

            _rgbaBuffer = new byte[(int)required];
            status = _session.TryPollVideoFrameRgba(trackSid, _rgbaBuffer, out meta);
        }

        if (status != VideoFramePollStatus.Ok || meta.Width == 0 || meta.Height == 0)
        {
            return;
        }

        int width = (int)meta.Width;
        int height = (int)meta.Height;
        int stride = (int)meta.Stride;
        int bgraBytes = width * height * 4;
        if (bgraBytes <= 0 || bgraBytes > MaxVideoBufferBytes)
        {
            return;
        }

        if (_bgraBuffer.Length < bgraBytes)
        {
            _bgraBuffer = new byte[bgraBytes];
        }

        int written = VideoFrameSwizzle.RgbaToBgra(_rgbaBuffer, _bgraBuffer, width, height, stride);
        if (written <= 0)
        {
            return;
        }

        if (_videoBitmap is null || _bitmapWidth != width || _bitmapHeight != height)
        {
            _videoBitmap = new WriteableBitmap(width, height);
            _bitmapWidth = width;
            _bitmapHeight = height;
            VideoFrameImage.Source = _videoBitmap;
        }

        using (Stream pixelStream = _videoBitmap.PixelBuffer.AsStream())
        {
            pixelStream.Position = 0;
            pixelStream.Write(_bgraBuffer, 0, written);
        }

        _videoBitmap.Invalidate();
        StagePlaceholderPanel.Visibility = Visibility.Collapsed;
        StageResolutionText.Text = string.Create(CultureInfo.InvariantCulture, $"{width}×{height}");
        if (_showStatsHud)
        {
            StatsResText.Text = string.Create(CultureInfo.InvariantCulture, $"{width}×{height}");
        }
    }

    private void ClearVideoSurface()
    {
        _videoBitmap = null;
        _bitmapWidth = 0;
        _bitmapHeight = 0;
        VideoFrameImage.Source = null;
        StagePlaceholderPanel.Visibility = Visibility.Visible;
    }

    private void RebuildOnDemandShelf(IReadOnlyList<LiveStream> streams, string? channelId)
    {
        Channel? channel = _session?.Channels.FirstOrDefault(c => string.Equals(c.Id, channelId, StringComparison.Ordinal));
        string channelName = channel?.Name ?? "channel";

        OnDemandLiveBadgeText.Text = LiveStageConstants.FormatLiveBadgeText(streams.Count);
        OnDemandHeaderTitle.Text = string.Create(
            CultureInfo.InvariantCulture,
            $"{streams.Count} live in #{channelName}");

        string sig = $"{ActualTheme}|" + string.Join('|', streams.Select(s => $"{s.StreamId}:{s.TrackSid}:{s.Title}:{s.Source}:{s.Preset}:{s.Status}"));
        if (string.Equals(sig, _lastCardsSignature, StringComparison.Ordinal))
        {
            return;
        }

        _lastCardsSignature = sig;
        OnDemandCardsPanel.Children.Clear();
        foreach (LiveStream stream in streams)
        {
            OnDemandCardsPanel.Children.Add(BuildOnDemandCard(stream));
        }
    }

    private Border BuildOnDemandCard(LiveStream stream)
    {
        bool isLight = ActualTheme == ElementTheme.Light;
        var card = new Border
        {
            CornerRadius = new CornerRadius(12),
            Padding = new Thickness(10, 8, 10, 8),
            Background = isLight ? BrushLightCardFill : BrushCardFill,
            BorderBrush = isLight ? BrushLightCardBorder : BrushCardBorder,
            BorderThickness = new Thickness(1),
        };

        var grid = new Grid { ColumnSpacing = 10 };
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });
        grid.ColumnDefinitions.Add(new ColumnDefinition { Width = GridLength.Auto });

        var iconTile = new Border
        {
            Width = 38,
            Height = 32,
            CornerRadius = new CornerRadius(8),
            Background = stream.IsWhip
                ? (isLight ? BrushLightWhipTint : BrushWhipTint)
                : (isLight ? BrushLightScreenTint : BrushScreenTint),
            Child = new FontIcon
            {
                Glyph = stream.IsWhip ? "\uE93E" : "\uE7F4",
                FontSize = 15,
                Foreground = isLight ? BrushLightPrimaryText : BrushWhite,
                HorizontalAlignment = HorizontalAlignment.Center,
                VerticalAlignment = VerticalAlignment.Center,
            },
        };
        Grid.SetColumn(iconTile, 0);
        grid.Children.Add(iconTile);

        var textStack = new StackPanel
        {
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 1,
            MaxWidth = 220,
        };
        textStack.Children.Add(new TextBlock
        {
            Text = stream.DisplayTitle,
            FontSize = 12.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = isLight ? BrushLightPrimaryText : BrushWhite,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        string presetLabel = !string.IsNullOrWhiteSpace(stream.Preset) ? stream.Preset : "auto";
        textStack.Children.Add(new TextBlock
        {
            Text = $"{(stream.IsWhip ? "WHIP" : "Screen")} · {presetLabel}",
            FontSize = 11,
            Foreground = isLight ? BrushLightSecondaryText : BrushSecondaryWhite,
            TextTrimming = TextTrimming.CharacterEllipsis,
        });
        Grid.SetColumn(textStack, 1);
        grid.Children.Add(textStack);

        var watchButton = new Button
        {
            Content = "Watch",
            Padding = new Thickness(12, 4, 12, 4),
            MinHeight = 28,
            CornerRadius = new CornerRadius(8),
            FontSize = 12,
            FontWeight = FontWeights.SemiBold,
            VerticalAlignment = VerticalAlignment.Center,
        };
        AutomationProperties.SetName(watchButton, $"Watch {stream.DisplayTitle}");
        string key = stream.EffectiveKey;
        watchButton.Click += async (_, _) =>
        {
            if (_session is not null)
            {
                await _session.WatchStreamAsync(key);
                RefreshFromSession(_currentChannelId);
            }
        };
        Grid.SetColumn(watchButton, 2);
        grid.Children.Add(watchButton);

        card.Child = grid;
        return card;
    }

    private void RebuildThumbnailSwitcher(
        IReadOnlyList<LiveStream> channelStreams,
        IReadOnlyList<string> subscribedIds,
        string focusedId)
    {
        bool showSwitcher = subscribedIds.Count > 1 || channelStreams.Count > subscribedIds.Count;
        ThumbnailSwitcherScroll.Visibility = showSwitcher ? Visibility.Visible : Visibility.Collapsed;
        if (!showSwitcher)
        {
            return;
        }

        string sig = $"{focusedId}|{string.Join(',', subscribedIds)}|{string.Join('|', channelStreams.Select(s => $"{s.EffectiveKey}:{s.DisplayTitle}:{s.Source}"))}";
        if (string.Equals(sig, _lastThumbsSignature, StringComparison.Ordinal))
        {
            return;
        }

        _lastThumbsSignature = sig;
        ThumbnailSwitcherPanel.Children.Clear();

        foreach (string subId in subscribedIds)
        {
            if (string.Equals(subId, focusedId, StringComparison.Ordinal))
            {
                continue;
            }

            LiveStream? stream = FindStreamByKey(channelStreams, subId);
            ThumbnailSwitcherPanel.Children.Add(BuildThumbnailCard(
                key: subId,
                badge: stream?.SourceBadgeLabel ?? "LIVE",
                title: stream?.DisplayTitle ?? subId,
                isSubscribed: true,
                isFocused: false));
        }

        foreach (LiveStream stream in channelStreams)
        {
            if (subscribedIds.Any(id => string.Equals(id, stream.EffectiveKey, StringComparison.Ordinal)))
            {
                continue;
            }

            ThumbnailSwitcherPanel.Children.Add(BuildThumbnailCard(
                key: stream.EffectiveKey,
                badge: stream.SourceBadgeLabel,
                title: stream.DisplayTitle,
                isSubscribed: false,
                isFocused: false));
        }
    }

    private Border BuildThumbnailCard(string key, string badge, string title, bool isSubscribed, bool isFocused)
    {
        var border = new Border
        {
            Width = ThumbnailWidth,
            Height = ThumbnailHeight,
            CornerRadius = new CornerRadius(10),
            Background = BrushFromArgb(0xFF, 0x26, 0x28, 0x30),
            BorderBrush = isFocused ? BrushThumbActiveBorder : BrushCardBorder,
            BorderThickness = new Thickness(isFocused ? 2 : 1),
        };

        var grid = new Grid();
        var centerStack = new StackPanel
        {
            HorizontalAlignment = HorizontalAlignment.Center,
            VerticalAlignment = VerticalAlignment.Center,
            Spacing = 2,
        };
        centerStack.Children.Add(new FontIcon
        {
            Glyph = string.Equals(badge, "WHIP", StringComparison.OrdinalIgnoreCase) ? "\uE93E" : "\uE7F4",
            FontSize = 16,
            Foreground = BrushSecondaryWhite,
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        centerStack.Children.Add(new TextBlock
        {
            Text = isSubscribed ? "Switch" : "Watch",
            FontSize = 10.5,
            FontWeight = FontWeights.SemiBold,
            Foreground = BrushWhite,
            HorizontalAlignment = HorizontalAlignment.Center,
        });
        grid.Children.Add(centerStack);

        var labelPill = new Border
        {
            Margin = new Thickness(4),
            Padding = new Thickness(6, 2, 6, 2),
            CornerRadius = new CornerRadius(6),
            Background = BrushFromArgb(0xB8, 0x00, 0x00, 0x00),
            HorizontalAlignment = HorizontalAlignment.Left,
            VerticalAlignment = VerticalAlignment.Bottom,
            MaxWidth = ThumbnailWidth - 8,
            Child = new TextBlock
            {
                Text = $"{badge} {title}",
                FontSize = 9.5,
                FontWeight = FontWeights.SemiBold,
                Foreground = BrushWhite,
                TextTrimming = TextTrimming.CharacterEllipsis,
            },
        };
        grid.Children.Add(labelPill);

        var hitButton = new Button
        {
            Padding = new Thickness(0),
            Background = new SolidColorBrush(Colors.Transparent),
            BorderThickness = new Thickness(0),
            HorizontalAlignment = HorizontalAlignment.Stretch,
            VerticalAlignment = VerticalAlignment.Stretch,
            HorizontalContentAlignment = HorizontalAlignment.Stretch,
            VerticalContentAlignment = VerticalAlignment.Stretch,
            Content = grid,
        };
        AutomationProperties.SetName(hitButton, isSubscribed ? $"Switch to {title}" : $"Watch {title}");
        hitButton.Click += async (_, _) =>
        {
            if (_session is null)
            {
                return;
            }

            if (isSubscribed)
            {
                _session.FocusWatchedStream(key);
            }
            else
            {
                await _session.WatchStreamAsync(key);
            }

            RefreshFromSession(_currentChannelId);
        };

        border.Child = hitButton;
        return border;
    }

    private void UpdateAudioControls(string focusedTrackSid, string? pairedAudioTrackSid)
    {
        if (_session is null)
        {
            return;
        }

        string audioKey = !string.IsNullOrWhiteSpace(pairedAudioTrackSid) ? pairedAudioTrackSid : focusedTrackSid;
        float volume = _session.GetStreamAudioVolume(audioKey);
        if (volume > LiveStageConstants.ScreenAudioMuteThreshold)
        {
            _lastNonZeroVolume = volume;
        }

        bool isDeafened = _session.IsDeafened;
        bool isMuted = isDeafened || LiveStageConstants.IsScreenAudioHardMuted(volume);
        int pct = isDeafened ? 0 : (int)Math.Round(volume * 100.0);

        _isUpdatingVolumeSlider = true;
        try
        {
            StreamAudioVolumeSlider.Value = pct;
            StreamAudioVolumeSlider.IsEnabled = !isDeafened;
        }
        finally
        {
            _isUpdatingVolumeSlider = false;
        }

        StreamAudioPercentText.Text = isDeafened ? "DEAF" : $"{pct}%";
        StreamAudioMuteIcon.Glyph = isMuted ? "\uE74F" : "\uE767";
        StreamAudioMuteIcon.Foreground = isMuted ? BrushMutedRed : BrushWhite;

        string backend = _session.GetScreenAudioVolumeBackend(pairedAudioTrackSid);
        bool isHardMutePending = string.Equals(
            backend,
            LiveStageConstants.HardMuteAndSoftwareGainPendingBackend,
            StringComparison.Ordinal);
        HardMuteBackendPill.Visibility = isHardMutePending ? Visibility.Visible : Visibility.Collapsed;
        HardMuteBackendText.Text = isMuted ? "Hard muted" : "Hard mute only";
    }

    private void UpdateStatsHud(
        string focusedId,
        LiveStream? stream,
        LiveVideoTrackSnapshot? track,
        LiveTracksSnapshot snapshot,
        int subscribedCount)
    {
        StatsHudBorder.Visibility = _showStatsHud ? Visibility.Visible : Visibility.Collapsed;
        if (!_showStatsHud || _session is null)
        {
            return;
        }

        StatsOriginText.Text = stream?.IsWhip == true ? "WHIP/H264" : "VIDEO/SCREEN";
        StatsResText.Text = _bitmapWidth > 0 && _bitmapHeight > 0
            ? string.Create(CultureInfo.InvariantCulture, $"{_bitmapWidth}×{_bitmapHeight}")
            : (track is { Width: > 0, Height: > 0 }
                ? string.Create(CultureInfo.InvariantCulture, $"{track.Width}×{track.Height}")
                : (stream?.Preset ?? "—"));
        StatsStreamsText.Text = string.Create(
            CultureInfo.InvariantCulture,
            $"{subscribedCount}/{Math.Max(1, snapshot.MaxConcurrentStreams)}");
        StatsDroppedText.Text = (track?.DroppedFrames ?? 0UL).ToString(CultureInfo.InvariantCulture);
        StatsSimulcastText.Text = track?.Simulcasted == true ? "On" : "Off";

        string backend = _session.GetScreenAudioVolumeBackend(track?.PairedAudioTrackSid);
        StatsAudioBackendText.Text = string.Equals(
            backend,
            LiveStageConstants.HardMuteAndSoftwareGainPendingBackend,
            StringComparison.Ordinal)
            ? "Hard mute only (gain pending)"
            : backend;

        string? voiceBadge = _session.ActiveVoiceNodeBadgeLabel;
        string originMetadata = _session.SplitStreamOriginMetadata;
        StatsRoutingText.Text = string.IsNullOrWhiteSpace(voiceBadge) || _session.IsActiveChannelStreamSplit
            ? originMetadata
            : $"{voiceBadge} · {originMetadata}";
    }

    private void UpdateSplitErrorBanner(string? splitError, string? splitBadgeLabel)
    {
        bool showError = !string.IsNullOrWhiteSpace(splitError);
        UiMotionHelper.AnimateVisibility(
            SplitStreamErrorBanner,
            visible: showError,
            UiMotionTokenKind.BannerSlide,
            _animationsEnabled,
            edge: BannerSlideEdge.Top);
        if (!showError)
        {
            return;
        }

        bool isLight = ActualTheme == ElementTheme.Light;
        SplitStreamErrorBanner.Background = isLight ? BrushSplitBannerLightFill : BrushSplitBannerDarkFill;
        SplitStreamErrorTitleText.Foreground = isLight ? BrushLightPrimaryText : BrushWhite;
        SplitStreamErrorBodyText.Foreground = isLight ? BrushLightSecondaryText : BrushSecondaryWhite;
        SplitStreamErrorBadgeText.Text = string.IsNullOrWhiteSpace(splitBadgeLabel) ? "Split Live" : splitBadgeLabel;
        SplitStreamErrorBodyText.Text = $"Voice remains connected. {ChannelSwitchStatus.SanitizeError(splitError)}";
    }

    private void UpdateSplitBadges(string? splitBadgeLabel)
    {
        bool showBadge = !string.IsNullOrWhiteSpace(splitBadgeLabel);
        Visibility vis = showBadge ? Visibility.Visible : Visibility.Collapsed;
        LocalShareSplitBadge.Visibility = vis;
        OnDemandSplitBadge.Visibility = vis;
        StageSplitBadge.Visibility = vis;
        if (showBadge)
        {
            LocalShareSplitBadgeText.Text = splitBadgeLabel!;
            OnDemandSplitBadgeText.Text = splitBadgeLabel!;
            StageSplitBadgeText.Text = splitBadgeLabel!;
        }
    }

    private async void RetrySplitStreamButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session is null)
        {
            return;
        }

        RetrySplitStreamButton.IsEnabled = false;
        try
        {
            await _session.RetrySplitStreamConnectionAsync();
        }
        catch
        {
            // Non-destructive error state is captured by MumboSessionStore.SplitStreamError.
        }
        finally
        {
            RetrySplitStreamButton.IsEnabled = true;
            RefreshFromSession(_currentChannelId);
        }
    }

    private async void StopLocalShareButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session is null)
        {
            return;
        }

        await _session.SetScreenShareEnabledAsync(false);
        RefreshFromSession(_currentChannelId);
    }

    private void StatsToggleButton_Click(object sender, RoutedEventArgs e)
    {
        _showStatsHud = StatsToggleButton.IsChecked == true;
        RefreshFromSession(_currentChannelId);
    }

    private void TheatreModeButton_Click(object sender, RoutedEventArgs e)
    {
        _isTheatreMode = !_isTheatreMode;
        TheatreModeIcon.Glyph = _isTheatreMode ? "\uE73F" : "\uE740";
        AutomationProperties.SetName(TheatreModeButton, _isTheatreMode ? "Exit theatre mode" : "Enter theatre mode");
        ActiveStageContainer.Height = _isTheatreMode ? TheatrePlayerHeight : InlinePlayerHeight;
    }

    private void FullscreenButton_Click(object sender, RoutedEventArgs e) =>
        FullscreenToggleRequested?.Invoke(this, !_isFullscreen);

    private async void StopWatchingButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session is null)
        {
            return;
        }

        string? focused = _renderedTrackSid ?? _session.WatchedStreamId;
        await _session.StopWatchingStreamAsync(focused);
        RefreshFromSession(_currentChannelId);
    }

    private async void StreamAudioMuteButton_Click(object sender, RoutedEventArgs e)
    {
        if (_session is null || _session.IsDeafened)
        {
            return;
        }

        string? audioKey = ResolveCurrentAudioTrackKey();
        float current = _session.GetStreamAudioVolume(audioKey);
        float next = LiveStageConstants.IsScreenAudioHardMuted(current)
            ? (_lastNonZeroVolume > LiveStageConstants.ScreenAudioMuteThreshold ? _lastNonZeroVolume : 1.0f)
            : 0.0f;
        await _session.SetStreamAudioVolumeAsync(audioKey, next);
        RefreshFromSession(_currentChannelId);
    }

    private async void StreamAudioVolumeSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdatingVolumeSlider || _session is null || _session.IsDeafened)
        {
            return;
        }

        float vol = (float)(e.NewValue / 100.0);
        if (vol > LiveStageConstants.ScreenAudioMuteThreshold)
        {
            _lastNonZeroVolume = vol;
        }

        string? audioKey = ResolveCurrentAudioTrackKey();
        await _session.SetStreamAudioVolumeAsync(audioKey, vol);
        StreamAudioPercentText.Text = $"{(int)Math.Round(vol * 100.0)}%";
        bool isMuted = LiveStageConstants.IsScreenAudioHardMuted(vol);
        StreamAudioMuteIcon.Glyph = isMuted ? "\uE74F" : "\uE767";
        StreamAudioMuteIcon.Foreground = isMuted ? BrushMutedRed : BrushWhite;
        HardMuteBackendText.Text = isMuted ? "Hard muted" : "Hard mute only";
    }

    private string? ResolveCurrentAudioTrackKey()
    {
        if (_session is null)
        {
            return null;
        }

        string? focused = _renderedTrackSid ?? _session.WatchedStreamId;
        if (string.IsNullOrWhiteSpace(focused))
        {
            return null;
        }

        LiveVideoTrackSnapshot? match = _session.LiveTracksSnapshot.VideoTracks.FirstOrDefault(
            t => string.Equals(t.TrackSid, focused, StringComparison.Ordinal));
        return !string.IsNullOrWhiteSpace(match?.PairedAudioTrackSid)
            ? match.PairedAudioTrackSid
            : focused;
    }

    private static LiveStream? FindStreamByKey(IReadOnlyList<LiveStream> streams, string key) =>
        streams.FirstOrDefault(s =>
            string.Equals(s.TrackSid, key, StringComparison.Ordinal)
            || string.Equals(s.StreamId, key, StringComparison.Ordinal));

    private static SolidColorBrush BrushFromArgb(byte a, byte r, byte g, byte b) =>
        new(global::Windows.UI.Color.FromArgb(a, r, g, b));
}
