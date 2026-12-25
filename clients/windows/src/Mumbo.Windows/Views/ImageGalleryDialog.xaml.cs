using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Input;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Windows.Services;

namespace Mumbo.Windows.Views;

/// <summary>
/// Full-screen dark lightbox modal replicating NeoMumble's <c>FullScreenImageGalleryView</c>
/// (<c>docs/ui-reference/neomumble/screenshots/macos-image-gallery-{light,dark}.png</c>).
/// Supports <c>1x-4x</c> zoom (double-click toggles <c>1x/2x</c>), <c>Left</c>/<c>Right</c>/<c>Esc</c>
/// keyboard navigation, retry on failure, metadata footer, and full resource cleanup on close.
/// </summary>
public sealed partial class ImageGalleryDialog : ContentDialog
{
    private readonly IReadOnlyList<string> _attachmentIds;
    private readonly Func<string, AttachmentResponse?> _metadataProvider;
    private readonly Func<string, AttachmentVariant, CancellationToken, Task<byte[]>> _loadDataAsync;
    private readonly Action? _onCleanup;
    private readonly Dictionary<string, BitmapImage> _loadedImages = new(StringComparer.Ordinal);
    private readonly HashSet<string> _failedIds = new(StringComparer.Ordinal);

    private CancellationTokenSource? _loadCts;
    private int _currentIndex;
    private bool _cleanedUp;

    public ImageGalleryDialog(
        IReadOnlyList<string> attachmentIds,
        int initialIndex,
        Func<string, AttachmentResponse?> metadataProvider,
        Func<string, AttachmentVariant, CancellationToken, Task<byte[]>> loadDataAsync,
        Action? onCleanup = null)
    {
        ArgumentNullException.ThrowIfNull(attachmentIds);
        ArgumentNullException.ThrowIfNull(metadataProvider);
        ArgumentNullException.ThrowIfNull(loadDataAsync);

        _attachmentIds = attachmentIds.ToArray();
        _currentIndex = _attachmentIds.Count == 0
            ? 0
            : Math.Clamp(initialIndex, 0, _attachmentIds.Count - 1);
        _metadataProvider = metadataProvider;
        _loadDataAsync = loadDataAsync;
        _onCleanup = onCleanup;

        InitializeComponent();
        UpdateChrome();
    }

    private string? CurrentAttachmentId =>
        _currentIndex >= 0 && _currentIndex < _attachmentIds.Count
            ? _attachmentIds[_currentIndex]
            : null;

    private async void ImageGalleryDialog_Opened(ContentDialog sender, ContentDialogOpenedEventArgs args)
    {
        GalleryRootGrid.Focus(FocusState.Programmatic);
        UpdateChrome();
        if (CurrentAttachmentId is string id)
        {
            await LoadCurrentImageAsync(id);
        }
    }

    private void ImageGalleryDialog_Closed(ContentDialog sender, ContentDialogClosedEventArgs args)
    {
        Cleanup();
    }

    private void ImageGalleryDialog_PreviewKeyDown(object sender, KeyRoutedEventArgs e)
    {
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

            case global::Windows.System.VirtualKey.Escape:
                CloseGallery();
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
        if (CurrentAttachmentId is string id)
        {
            _failedIds.Remove(id);
            await LoadCurrentImageAsync(id);
        }
    }

    private void ImageStage_DoubleTapped(object sender, DoubleTappedRoutedEventArgs e)
    {
        float currentZoom = ZoomScrollViewer.ZoomFactor;
        float targetZoom = currentZoom > 1.05f ? 1.0f : 2.0f;
        ZoomScrollViewer.ChangeView(
            targetZoom <= 1.05f ? 0.0 : null,
            targetZoom <= 1.05f ? 0.0 : null,
            targetZoom,
            disableAnimation: false);
    }

    private async void StepImage(int delta)
    {
        int next = _currentIndex + delta;
        if (next < 0 || next >= _attachmentIds.Count)
        {
            return;
        }

        _currentIndex = next;
        ZoomScrollViewer.ChangeView(0.0, 0.0, 1.0f, disableAnimation: true);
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
            : $"{_currentIndex + 1} / {_attachmentIds.Count}";

        bool hasMultiple = _attachmentIds.Count > 1;
        PrevButton.Visibility = hasMultiple ? Visibility.Visible : Visibility.Collapsed;
        NextButton.Visibility = hasMultiple ? Visibility.Visible : Visibility.Collapsed;
        PrevButton.IsEnabled = _currentIndex > 0;
        PrevButton.Opacity = _currentIndex > 0 ? 0.9 : 0.25;
        NextButton.IsEnabled = _currentIndex < _attachmentIds.Count - 1;
        NextButton.Opacity = _currentIndex < _attachmentIds.Count - 1 ? 0.9 : 0.25;

        if (CurrentAttachmentId is string id && _metadataProvider(id) is AttachmentResponse meta)
        {
            MetadataText.Text = $"{meta.Width} × {meta.Height} · {AttachmentUploadLimits.FormatFileSize(meta.SizeBytes)}";
        }
        else
        {
            MetadataText.Text = string.Empty;
        }
    }

    private async Task LoadCurrentImageAsync(string attachmentId)
    {
        if (_loadedImages.TryGetValue(attachmentId, out BitmapImage? cached))
        {
            ShowImage(cached);
            return;
        }

        CancelActiveLoad();
        var cts = new CancellationTokenSource();
        _loadCts = cts;

        _failedIds.Remove(attachmentId);
        GalleryImage.Source = null;
        ErrorPanel.Visibility = Visibility.Collapsed;
        LoadingRing.IsActive = true;
        LoadingRing.Visibility = Visibility.Visible;

        try
        {
            byte[] bytes = await _loadDataAsync(attachmentId, AttachmentVariant.Original, cts.Token);
            if (cts.IsCancellationRequested || _cleanedUp)
            {
                return;
            }

            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(bytes, cts.Token);
            if (cts.IsCancellationRequested || _cleanedUp)
            {
                return;
            }

            _loadedImages[attachmentId] = bitmap;
            if (string.Equals(CurrentAttachmentId, attachmentId, StringComparison.Ordinal))
            {
                ShowImage(bitmap);
            }
        }
        catch (OperationCanceledException)
        {
            // Superseded by image switch or dialog close.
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
        GalleryImage.Source = bitmap;
    }

    private void ShowError(string message)
    {
        LoadingRing.IsActive = false;
        LoadingRing.Visibility = Visibility.Collapsed;
        GalleryImage.Source = null;
        ErrorText.Text = message;
        ErrorPanel.Visibility = Visibility.Visible;
    }

    private void CloseGallery()
    {
        Cleanup();
        Hide();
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
        CancelActiveLoad();
        LoadingRing.IsActive = false;
        LoadingRing.Visibility = Visibility.Collapsed;
        GalleryImage.Source = null;
        _loadedImages.Clear();
        _failedIds.Clear();
        _onCleanup?.Invoke();
    }
}
