using System.Globalization;
using global::Windows.Foundation;
using global::Windows.Graphics.Imaging;
using global::Windows.Storage;
using global::Windows.Storage.Pickers;
using global::Windows.Storage.Streams;
using Microsoft.UI.Xaml;
using Microsoft.UI.Xaml.Controls;
using Microsoft.UI.Xaml.Controls.Primitives;
using Microsoft.UI.Xaml.Media;
using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Models;
using Mumbo.Windows.Services;
using WinRT.Interop;

namespace Mumbo.Windows.Views;

/// <summary>Result payload produced when <see cref="AvatarCropDialog"/> uploads or removes an avatar.</summary>
public sealed record AvatarCropResult(
    byte[] Data,
    string MimeType,
    int Width,
    int Height,
    AvatarUploadResponse? UploadResponse = null);

/// <summary>
/// Square avatar picker and cropper dialog with zoom/pan controls and off-UI-thread WIC
/// cropping, EXIF orientation normalization, metadata stripping, and JPEG/PNG encoding.
/// </summary>
public sealed partial class AvatarCropDialog : ContentDialog
{
    private const double PreviewSizePx = 240.0;
    private const uint MaxDecodedWorkingDimension = 1536u;
    private const double MinJpegQuality = 0.40;
    private const double MaxJpegQuality = 0.90;
    private const double QualityStepDown = 0.12;
    private const int MaxJpegAttempts = 5;

    private static readonly Guid[] SupportedDecoderIds =
    [
        BitmapDecoder.JpegDecoderId,
        BitmapDecoder.PngDecoderId,
        BitmapDecoder.WebpDecoderId,
    ];

    private byte[]? _sourceBytes;
    private uint _orientedWidth;
    private uint _orientedHeight;
    private bool _isUpdating = true;
    private bool _isBusy;

    public AvatarCropDialog()
    {
        InitializeComponent();
        _isUpdating = false;
    }

    /// <summary>Provides the host window HWND required to initialize <c>FileOpenPicker</c>.</summary>
    public Func<nint>? WindowHandleProvider { get; set; }

    /// <summary>Optional async upload callback invoked when clicking Upload Avatar.</summary>
    public Func<byte[], string, CancellationToken, Task<AvatarUploadResponse>>? UploadAvatarAsync { get; set; }

    /// <summary>Optional async delete callback invoked when clicking Remove.</summary>
    public Func<CancellationToken, Task>? RemoveAvatarAsync { get; set; }

    /// <summary>Set when the dialog completes an upload successfully.</summary>
    public AvatarCropResult? Result { get; private set; }

    /// <summary>Set to <see langword="true"/> when the user removed the existing avatar.</summary>
    public bool AvatarRemoved { get; private set; }

    /// <summary>Configures dialog state before showing.</summary>
    public void Configure(bool hasExistingAvatar)
    {
        _isUpdating = true;
        try
        {
            RemoveAvatarButton.Visibility = hasExistingAvatar ? Visibility.Visible : Visibility.Collapsed;
            Result = null;
            AvatarRemoved = false;
            StatusBanner.Visibility = Visibility.Collapsed;
            StatusText.Text = string.Empty;
        }
        finally
        {
            _isUpdating = false;
        }
    }

    private async void ChooseImageButton_Click(object sender, RoutedEventArgs e)
    {
        nint hwnd = WindowHandleProvider?.Invoke() ?? nint.Zero;
        if (hwnd == nint.Zero)
        {
            ShowStatus("Unable to open file picker without an active window handle.", isError: true);
            return;
        }

        try
        {
            var picker = new FileOpenPicker
            {
                ViewMode = PickerViewMode.Thumbnail,
                SuggestedStartLocation = PickerLocationId.PicturesLibrary,
            };
            picker.FileTypeFilter.Add(".png");
            picker.FileTypeFilter.Add(".jpg");
            picker.FileTypeFilter.Add(".jpeg");
            picker.FileTypeFilter.Add(".webp");
            InitializeWithWindow.Initialize(picker, hwnd);

            StorageFile? file = await picker.PickSingleFileAsync();
            if (file is null)
            {
                return;
            }

            await LoadSelectedFileAsync(file);
        }
        catch (Exception ex)
        {
            ShowStatus($"Failed to select image: {ex.Message}", isError: true);
        }
    }

    private async Task LoadSelectedFileAsync(StorageFile file)
    {
        SetBusy(true, "Loading image…");
        StatusBanner.Visibility = Visibility.Collapsed;
        try
        {
            byte[] rawBytes;
            using (IRandomAccessStream stream = await file.OpenReadAsync())
            {
                using Stream managedStream = stream.AsStreamForRead();
                using var copy = new MemoryStream();
                await managedStream.CopyToAsync(copy);
                rawBytes = copy.ToArray();
            }

            if (rawBytes.Length == 0)
            {
                throw new InvalidDataException("Selected file is empty.");
            }

            (uint width, uint height) = await Task.Run(() => InspectImageDimensionsAsync(rawBytes));
            BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(rawBytes);

            _sourceBytes = rawBytes;
            _orientedWidth = width;
            _orientedHeight = height;

            _isUpdating = true;
            try
            {
                PreviewImage.Source = bitmap;
                PreviewImage.Visibility = Visibility.Visible;
                EmptyPreviewPlaceholder.Visibility = Visibility.Collapsed;

                ZoomSlider.Value = 1.0;
                PanXSlider.Value = 0.0;
                PanYSlider.Value = 0.0;
                ZoomSlider.IsEnabled = true;
                PanXSlider.IsEnabled = true;
                PanYSlider.IsEnabled = true;
                ResetCropButton.IsEnabled = true;
                IsPrimaryButtonEnabled = true;
                UpdatePreviewTransform();
            }
            finally
            {
                _isUpdating = false;
            }

            SummaryText.Text = string.Create(
                CultureInfo.InvariantCulture,
                $"Source: {width}×{height} · {UserProfileValidation.FormatFileSize(rawBytes.Length)}. Output will be square ≤{UserProfileLimits.MaxAvatarDimension} px.");
        }
        catch (Exception ex)
        {
            ShowStatus(ex.Message, isError: true);
        }
        finally
        {
            SetBusy(false, string.Empty);
        }
    }

    private void CropSlider_ValueChanged(object sender, RangeBaseValueChangedEventArgs e)
    {
        if (_isUpdating)
        {
            return;
        }

        UpdatePreviewTransform();
    }

    private void ResetCropButton_Click(object sender, RoutedEventArgs e)
    {
        _isUpdating = true;
        try
        {
            ZoomSlider.Value = 1.0;
            PanXSlider.Value = 0.0;
            PanYSlider.Value = 0.0;
            UpdatePreviewTransform();
        }
        finally
        {
            _isUpdating = false;
        }
    }

    private async void RemoveAvatarButton_Click(object sender, RoutedEventArgs e)
    {
        if (_isBusy)
        {
            return;
        }

        if (RemoveAvatarAsync is null)
        {
            AvatarRemoved = true;
            Hide();
            return;
        }

        SetBusy(true, "Removing avatar…");
        StatusBanner.Visibility = Visibility.Collapsed;
        try
        {
            await RemoveAvatarAsync(CancellationToken.None);
            AvatarRemoved = true;
            Hide();
        }
        catch (Exception ex)
        {
            ShowStatus($"Failed to remove avatar: {ex.Message}", isError: true);
        }
        finally
        {
            SetBusy(false, string.Empty);
        }
    }

    private async void ContentDialog_PrimaryButtonClick(
        ContentDialog sender,
        ContentDialogButtonClickEventArgs args)
    {
        if (_sourceBytes is not { Length: > 0 })
        {
            args.Cancel = true;
            ShowStatus("Please choose an image before uploading.", isError: true);
            return;
        }

        ContentDialogButtonClickDeferral deferral = args.GetDeferral();
        SetBusy(true, "Cropping and uploading avatar…");
        StatusBanner.Visibility = Visibility.Collapsed;

        double zoom = Math.Clamp(ZoomSlider.Value, 1.0, 3.0);
        double panX = Math.Clamp(PanXSlider.Value, -1.0, 1.0);
        double panY = Math.Clamp(PanYSlider.Value, -1.0, 1.0);
        string desiredMime = (OutputFormatComboBox.SelectedItem as ComboBoxItem)?.Tag as string ?? "image/jpeg";
        byte[] sourceCopy = _sourceBytes;

        try
        {
            (byte[] encoded, string actualMime, int outW, int outH) = await Task.Run(
                () => CropAndEncodeCoreAsync(sourceCopy, zoom, panX, panY, desiredMime));

            UserProfileValidationResult validation = UserProfileValidation.ValidateAvatarUpload(encoded, actualMime);
            if (!validation.IsValid)
            {
                throw new UserProfileValidationException(
                    validation.Error,
                    validation.Message ?? "Cropped avatar is invalid.");
            }

            AvatarUploadResponse? uploaded = null;
            if (UploadAvatarAsync is not null)
            {
                uploaded = await UploadAvatarAsync(encoded, validation.NormalizedValue, CancellationToken.None);
            }

            Result = new AvatarCropResult(encoded, validation.NormalizedValue, outW, outH, uploaded);
        }
        catch (Exception ex)
        {
            args.Cancel = true;
            ShowStatus(ex.Message, isError: true);
        }
        finally
        {
            SetBusy(false, string.Empty);
            deferral.Complete();
        }
    }

    private void UpdatePreviewTransform()
    {
        double zoom = Math.Clamp(ZoomSlider.Value, 1.0, 3.0);
        double panX = Math.Clamp(PanXSlider.Value, -1.0, 1.0);
        double panY = Math.Clamp(PanYSlider.Value, -1.0, 1.0);

        ZoomValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{zoom:0.00}×");
        PanXValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{Math.Round(panX * 100):0}%");
        PanYValueText.Text = string.Create(CultureInfo.InvariantCulture, $"{Math.Round(panY * 100):0}%");

        if (_orientedWidth == 0 || _orientedHeight == 0)
        {
            PreviewTransform.ScaleX = zoom;
            PreviewTransform.ScaleY = zoom;
            PreviewTransform.TranslateX = 0;
            PreviewTransform.TranslateY = 0;
            return;
        }

        double aspect = (double)_orientedWidth / _orientedHeight;
        double renderedW = aspect >= 1.0 ? PreviewSizePx * aspect : PreviewSizePx;
        double renderedH = aspect >= 1.0 ? PreviewSizePx : PreviewSizePx / aspect;

        double maxOffsetX = Math.Max(0.0, ((renderedW * zoom) - PreviewSizePx) / 2.0);
        double maxOffsetY = Math.Max(0.0, ((renderedH * zoom) - PreviewSizePx) / 2.0);

        PreviewTransform.ScaleX = zoom;
        PreviewTransform.ScaleY = zoom;
        PreviewTransform.TranslateX = -panX * maxOffsetX;
        PreviewTransform.TranslateY = -panY * maxOffsetY;
    }

    private void SetBusy(bool busy, string label)
    {
        _isBusy = busy;
        BusyPanel.Visibility = busy ? Visibility.Visible : Visibility.Collapsed;
        BusyRing.IsActive = busy;
        BusyText.Text = label;

        ChooseImageButton.IsEnabled = !busy;
        RemoveAvatarButton.IsEnabled = !busy;
        OutputFormatComboBox.IsEnabled = !busy;
        bool hasImage = _sourceBytes is { Length: > 0 };
        ZoomSlider.IsEnabled = !busy && hasImage;
        PanXSlider.IsEnabled = !busy && hasImage;
        PanYSlider.IsEnabled = !busy && hasImage;
        ResetCropButton.IsEnabled = !busy && hasImage;
        IsPrimaryButtonEnabled = !busy && hasImage;
    }

    private void ShowStatus(string message, bool isError)
    {
        var color = isError
            ? global::Windows.UI.Color.FromArgb(0xFF, 0xFF, 0x45, 0x3A)
            : global::Windows.UI.Color.FromArgb(0xFF, 0x30, 0xD1, 0x58);
        var bg = isError
            ? global::Windows.UI.Color.FromArgb(0x24, 0xFF, 0x45, 0x3A)
            : global::Windows.UI.Color.FromArgb(0x24, 0x30, 0xD1, 0x58);
        var border = isError
            ? global::Windows.UI.Color.FromArgb(0x66, 0xFF, 0x45, 0x3A)
            : global::Windows.UI.Color.FromArgb(0x66, 0x30, 0xD1, 0x58);

        StatusBanner.Background = new SolidColorBrush(bg);
        StatusBanner.BorderBrush = new SolidColorBrush(border);
        StatusText.Foreground = new SolidColorBrush(color);
        StatusText.Text = message;
        StatusBanner.Visibility = Visibility.Visible;
    }

    private static async Task<(uint Width, uint Height)> InspectImageDimensionsAsync(byte[] data)
    {
        using var inputMemory = new MemoryStream(data, writable: false);
        using IRandomAccessStream inputStream = inputMemory.AsRandomAccessStream();
        BitmapDecoder decoder;
        try
        {
            decoder = await BitmapDecoder.CreateAsync(inputStream).AsTask().ConfigureAwait(false);
        }
        catch (Exception ex)
        {
            throw new InvalidDataException("Selected file is not a valid supported image.", ex);
        }

        if (Array.IndexOf(SupportedDecoderIds, decoder.DecoderInformation.CodecId) < 0)
        {
            throw new InvalidDataException("Only PNG, JPEG, and WebP images are supported for avatars.");
        }

        if (decoder.OrientedPixelWidth == 0 || decoder.OrientedPixelHeight == 0)
        {
            throw new InvalidDataException("Selected image has invalid dimensions.");
        }

        return (decoder.OrientedPixelWidth, decoder.OrientedPixelHeight);
    }

    private static async Task<(byte[] Data, string MimeType, int Width, int Height)> CropAndEncodeCoreAsync(
        byte[] rawData,
        double zoom,
        double panX,
        double panY,
        string desiredMime)
    {
        using var inputMemory = new MemoryStream(rawData, writable: false);
        using IRandomAccessStream inputStream = inputMemory.AsRandomAccessStream();
        BitmapDecoder decoder = await BitmapDecoder.CreateAsync(inputStream).AsTask().ConfigureAwait(false);

        if (Array.IndexOf(SupportedDecoderIds, decoder.DecoderInformation.CodecId) < 0)
        {
            throw new InvalidDataException("Only PNG, JPEG, and WebP images are supported for avatars.");
        }

        uint rawW = decoder.PixelWidth;
        uint rawH = decoder.PixelHeight;
        uint orientedW = decoder.OrientedPixelWidth;
        uint orientedH = decoder.OrientedPixelHeight;
        double workingScale = Math.Min(1.0, (double)MaxDecodedWorkingDimension / Math.Max(rawW, rawH));
        uint scaledRawW = Math.Max(1u, (uint)Math.Round(rawW * workingScale));
        uint scaledRawH = Math.Max(1u, (uint)Math.Round(rawH * workingScale));
        bool swapsAxes = rawW != orientedW || rawH != orientedH;
        int workW = (int)(swapsAxes ? scaledRawH : scaledRawW);
        int workH = (int)(swapsAxes ? scaledRawW : scaledRawH);

        var transform = new BitmapTransform
        {
            ScaledWidth = scaledRawW,
            ScaledHeight = scaledRawH,
            InterpolationMode = BitmapInterpolationMode.Fant,
        };

        PixelDataProvider provider = await decoder.GetPixelDataAsync(
            BitmapPixelFormat.Bgra8,
            BitmapAlphaMode.Premultiplied,
            transform,
            ExifOrientationMode.RespectExifOrientation,
            ColorManagementMode.ColorManageToSRgb).AsTask().ConfigureAwait(false);
        byte[] srcPixels = provider.DetachPixelData();
        if (workW <= 0 || workH <= 0 || srcPixels.Length < workW * 4)
        {
            throw new InvalidDataException("Decoded image pixel buffer has invalid dimensions.");
        }

        long expectedBytes = (long)workW * workH * 4;
        if (srcPixels.Length < expectedBytes)
        {
            int adjustedH = srcPixels.Length / (workW * 4);
            if (adjustedH <= 0)
            {
                throw new InvalidDataException("Decoded image pixel buffer is smaller than expected.");
            }

            workH = adjustedH;
        }

        double baseSide = Math.Min(workW, workH);
        double cropSide = Math.Max(1.0, baseSide / zoom);
        double maxShiftX = Math.Max(0.0, (workW - cropSide) / 2.0);
        double maxShiftY = Math.Max(0.0, (workH - cropSide) / 2.0);
        double centerX = (workW / 2.0) + (panX * maxShiftX);
        double centerY = (workH / 2.0) + (panY * maxShiftY);
        double cropLeft = Math.Clamp(centerX - (cropSide / 2.0), 0.0, Math.Max(0.0, workW - cropSide));
        double cropTop = Math.Clamp(centerY - (cropSide / 2.0), 0.0, Math.Max(0.0, workH - cropSide));

        int outSize = Math.Clamp((int)Math.Round(cropSide), 64, UserProfileLimits.MaxAvatarDimension);
        byte[] outPixels = CropAndResampleBgra8(srcPixels, workW, workH, cropLeft, cropTop, cropSide, outSize);

        bool encodeAsPng = string.Equals(desiredMime, "image/png", StringComparison.OrdinalIgnoreCase);
        if (encodeAsPng)
        {
            byte[] pngBytes = await EncodeAsync(
                outPixels,
                (uint)outSize,
                (uint)outSize,
                BitmapEncoder.PngEncoderId,
                BitmapAlphaMode.Premultiplied,
                quality: null).ConfigureAwait(false);
            if (pngBytes.Length <= UserProfileLimits.DefaultMaxAvatarBytes)
            {
                return (pngBytes, "image/png", outSize, outSize);
            }
        }

        double candidateQuality = MaxJpegQuality;
        byte[]? jpegBytes = null;
        for (int attempt = 0; attempt < MaxJpegAttempts; attempt++)
        {
            jpegBytes = await EncodeAsync(
                outPixels,
                (uint)outSize,
                (uint)outSize,
                BitmapEncoder.JpegEncoderId,
                BitmapAlphaMode.Ignore,
                quality: (float)candidateQuality).ConfigureAwait(false);
            if (jpegBytes.Length <= UserProfileLimits.DefaultMaxAvatarBytes)
            {
                return (jpegBytes, "image/jpeg", outSize, outSize);
            }

            candidateQuality = Math.Max(MinJpegQuality, candidateQuality - QualityStepDown);
        }

        if (jpegBytes is null || jpegBytes.Length > UserProfileLimits.DefaultMaxAvatarBytes)
        {
            throw new InvalidOperationException(
                $"Compressed avatar exceeds the {UserProfileValidation.FormatFileSize(UserProfileLimits.DefaultMaxAvatarBytes)} limit.");
        }

        return (jpegBytes, "image/jpeg", outSize, outSize);
    }

    private static byte[] CropAndResampleBgra8(
        byte[] src,
        int srcW,
        int srcH,
        double cropLeft,
        double cropTop,
        double cropSide,
        int outSize)
    {
        if (srcW <= 0 || srcH <= 0 || outSize <= 0)
        {
            throw new InvalidDataException("Invalid image crop dimensions.");
        }

        int stride = srcW * 4;
        int safeH = Math.Min(srcH, src.Length / stride);
        if (safeH <= 0)
        {
            throw new InvalidDataException("Decoded image pixel buffer is empty.");
        }

        byte[] dst = new byte[outSize * outSize * 4];
        double step = cropSide / outSize;

        for (int y = 0; y < outSize; y++)
        {
            double sy = Math.Clamp(cropTop + ((y + 0.5) * step) - 0.5, 0.0, safeH - 1.0);
            int y0 = (int)Math.Floor(sy);
            int y1 = Math.Min(y0 + 1, safeH - 1);
            double fy = sy - y0;

            for (int x = 0; x < outSize; x++)
            {
                double sx = Math.Clamp(cropLeft + ((x + 0.5) * step) - 0.5, 0.0, srcW - 1.0);
                int x0 = (int)Math.Floor(sx);
                int x1 = Math.Min(x0 + 1, srcW - 1);
                double fx = sx - x0;

                int i00 = (y0 * stride) + (x0 * 4);
                int i10 = (y0 * stride) + (x1 * 4);
                int i01 = (y1 * stride) + (x0 * 4);
                int i11 = (y1 * stride) + (x1 * 4);

                int di = ((y * outSize) + x) * 4;
                if (i11 + 3 >= src.Length || i10 + 3 >= src.Length || i01 + 3 >= src.Length || i00 + 3 >= src.Length)
                {
                    continue;
                }

                for (int c = 0; c < 4; c++)
                {
                    double top = src[i00 + c] + ((src[i10 + c] - src[i00 + c]) * fx);
                    double bot = src[i01 + c] + ((src[i11 + c] - src[i01 + c]) * fx);
                    dst[di + c] = (byte)Math.Clamp(Math.Round(top + ((bot - top) * fy)), 0, 255);
                }
            }
        }

        return dst;
    }

    private static async Task<byte[]> EncodeAsync(
        byte[] pixels,
        uint width,
        uint height,
        Guid encoderId,
        BitmapAlphaMode alphaMode,
        float? quality)
    {
        using var outputStream = new InMemoryRandomAccessStream();
        BitmapEncoder encoder;
        if (quality.HasValue)
        {
            var props = new BitmapPropertySet
            {
                { "ImageQuality", new BitmapTypedValue(quality.Value, PropertyType.Single) },
            };
            encoder = await BitmapEncoder.CreateAsync(encoderId, outputStream, props).AsTask().ConfigureAwait(false);
        }
        else
        {
            encoder = await BitmapEncoder.CreateAsync(encoderId, outputStream).AsTask().ConfigureAwait(false);
        }

        encoder.SetPixelData(
            BitmapPixelFormat.Bgra8,
            alphaMode,
            width,
            height,
            96.0,
            96.0,
            pixels);
        await encoder.FlushAsync().AsTask().ConfigureAwait(false);

        outputStream.Seek(0);
        using Stream readStream = outputStream.AsStreamForRead();
        using var copy = new MemoryStream(outputStream.Size <= int.MaxValue ? (int)outputStream.Size : 0);
        await readStream.CopyToAsync(copy).ConfigureAwait(false);
        return copy.ToArray();
    }
}
