using global::Windows.Foundation;
using global::Windows.Graphics.Imaging;
using global::Windows.Storage.Streams;
using Mumbo.Core.Models;

namespace Mumbo.Windows.Services;

/// <summary>Compressed image payload prepared off the UI thread for upload.</summary>
public sealed record CompressedImageResult(
    byte[] Data,
    string MimeType,
    string FileName,
    int Width,
    int Height,
    bool IsHdrGainMap = false,
    string? HdrFormat = null);

/// <summary>
/// Off-UI-thread image decoder, EXIF orientation normalizer, downscaler, metadata stripper,
/// and JPEG compressor using built-in <c>Windows.Graphics.Imaging</c> (zero new NuGet packages).
/// </summary>
public static class WindowsImageCompressor
{
    private const double MinJpegQuality = 0.35;
    private const double MaxJpegQuality = 0.95;
    private const double QualityStepDown = 0.15;
    private const int MaxEncodeAttempts = 4;

    private static readonly Guid[] AllowedDecoderIds =
    [
        BitmapDecoder.JpegDecoderId,
        BitmapDecoder.PngDecoderId,
        BitmapDecoder.GifDecoderId,
        BitmapDecoder.WebpDecoderId,
    ];

    /// <summary>
    /// Compresses and sanitizes an image strictly off the UI thread via <see cref="Task.Run"/>.
    /// Passes animated GIFs through unchanged when already within <paramref name="maxBytes"/>.
    /// </summary>
    public static Task<CompressedImageResult> CompressOffUiThreadAsync(
        byte[] data,
        string fileName = "image.jpg",
        int maxDimension = AttachmentUploadLimits.MaxImageDimension,
        int maxBytes = AttachmentUploadLimits.MaxUploadBytes,
        double quality = AttachmentUploadLimits.DefaultJpegQuality,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(data);
        return Task.Run(
            () => CompressCoreAsync(data, fileName, maxDimension, maxBytes, quality, cancellationToken),
            cancellationToken);
    }

    /// <summary>
    /// Decodes a <see cref="Microsoft.UI.Xaml.Media.Imaging.BitmapImage"/> from raw image bytes.
    /// Must be called on the UI thread (WinUI 3 <c>BitmapImage</c> affinity).
    /// </summary>
    public static Task<Microsoft.UI.Xaml.Media.Imaging.BitmapImage> DecodeBitmapImageAsync(
        byte[] data,
        CancellationToken cancellationToken = default) =>
        DecodeBitmapImageAsync(data, decodePixelWidth: 0, decodePixelHeight: 0, cancellationToken);

    /// <summary>
    /// Decodes a <see cref="Microsoft.UI.Xaml.Media.Imaging.BitmapImage"/> from raw image bytes
    /// with optional logical downsampling dimensions (<paramref name="decodePixelWidth"/> /
    /// <paramref name="decodePixelHeight"/>). Prepares the WinRT stream off the UI thread while
    /// preserving UI-thread affinity for <see cref="Microsoft.UI.Xaml.Media.Imaging.BitmapImage"/>.
    /// </summary>
    public static async Task<Microsoft.UI.Xaml.Media.Imaging.BitmapImage> DecodeBitmapImageAsync(
        byte[] data,
        int decodePixelWidth,
        int decodePixelHeight,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(data);
        cancellationToken.ThrowIfCancellationRequested();
        if (data.Length == 0)
        {
            throw new InvalidDataException("Image data is empty.");
        }

        // Prepare the agile WinRT random-access stream off the UI thread so copying large payloads
        // never blocks layout/input frames. BitmapImage creation stays strictly on the caller UI thread.
        using IRandomAccessStream randomAccessStream = await Task.Run(async () =>
        {
            cancellationToken.ThrowIfCancellationRequested();
            var stream = new InMemoryRandomAccessStream();
            try
            {
                using (var writer = new DataWriter(stream.GetOutputStreamAt(0)))
                {
                    writer.WriteBytes(data);
                    await writer.StoreAsync().AsTask(cancellationToken).ConfigureAwait(false);
                    writer.DetachStream();
                }

                stream.Seek(0);
                return (IRandomAccessStream)stream;
            }
            catch
            {
                stream.Dispose();
                throw;
            }
        }, cancellationToken);

        cancellationToken.ThrowIfCancellationRequested();
        var bitmap = new Microsoft.UI.Xaml.Media.Imaging.BitmapImage();
        if (decodePixelWidth > 0 || decodePixelHeight > 0)
        {
            bitmap.DecodePixelType = Microsoft.UI.Xaml.Media.Imaging.DecodePixelType.Logical;
            if (decodePixelWidth > 0)
            {
                bitmap.DecodePixelWidth = decodePixelWidth;
            }

            if (decodePixelHeight > 0)
            {
                bitmap.DecodePixelHeight = decodePixelHeight;
            }
        }

        await bitmap.SetSourceAsync(randomAccessStream).AsTask(cancellationToken);
        return bitmap;
    }

    private static async Task<CompressedImageResult> CompressCoreAsync(
        byte[] data,
        string fileName,
        int maxDimension,
        int maxBytes,
        double quality,
        CancellationToken cancellationToken)
    {
        cancellationToken.ThrowIfCancellationRequested();
        if (data.Length == 0)
        {
            throw new InvalidDataException("Selected file is empty.");
        }

        int boundedMaxDim = Math.Max(64, maxDimension);
        int boundedMaxBytes = Math.Max(1024, maxBytes);

        using var inputMemoryStream = new MemoryStream(data, writable: false);
        using IRandomAccessStream inputStream = inputMemoryStream.AsRandomAccessStream();

        BitmapDecoder decoder;
        try
        {
            decoder = await BitmapDecoder.CreateAsync(inputStream).AsTask(cancellationToken).ConfigureAwait(false);
        }
        catch (Exception ex) when (ex is not OperationCanceledException)
        {
            throw new InvalidDataException("Selected file is not a valid supported image.", ex);
        }

        Guid codecId = decoder.DecoderInformation.CodecId;
        if (Array.IndexOf(AllowedDecoderIds, codecId) < 0)
        {
            throw new InvalidDataException("Only PNG, JPEG, WebP, and GIF images are supported.");
        }

        uint rawWidth = decoder.PixelWidth;
        uint rawHeight = decoder.PixelHeight;
        uint orientedWidth = decoder.OrientedPixelWidth;
        uint orientedHeight = decoder.OrientedPixelHeight;
        if (rawWidth == 0 || rawHeight == 0 || orientedWidth == 0 || orientedHeight == 0)
        {
            throw new InvalidDataException("Selected image has invalid dimensions.");
        }

        // Preserve animated GIFs directly when already within the upload limit.
        if (codecId == BitmapDecoder.GifDecoderId && decoder.FrameCount > 1 && data.Length <= boundedMaxBytes)
        {
            return new CompressedImageResult(
                Data: data,
                MimeType: "image/gif",
                FileName: NormalizeFileName(fileName, "gif"),
                Width: (int)orientedWidth,
                Height: (int)orientedHeight);
        }

        // Inspect WIC metadata off the UI thread for Gain-Map JPEG markers (ISO 21496-1 / Apple HDR).
        // When decoding pixels below, gracefully fall back to SDR ColorManageToSRgb if the host WIC
        // pipeline or display lacks HDR gain-map support.
        bool isHdrGainMap = codecId == BitmapDecoder.JpegDecoderId
            && await HasGainMapMetadataAsync(decoder, cancellationToken).ConfigureAwait(false);

        double scale = Math.Min(1.0, (double)boundedMaxDim / Math.Max(rawWidth, rawHeight));
        uint rawScaledWidth = Math.Max(1u, (uint)Math.Round(rawWidth * scale));
        uint rawScaledHeight = Math.Max(1u, (uint)Math.Round(rawHeight * scale));
        bool swapsAxes = rawWidth != orientedWidth || rawHeight != orientedHeight;
        uint outputWidth = swapsAxes ? rawScaledHeight : rawScaledWidth;
        uint outputHeight = swapsAxes ? rawScaledWidth : rawScaledHeight;

        var transform = new BitmapTransform
        {
            ScaledWidth = rawScaledWidth,
            ScaledHeight = rawScaledHeight,
            InterpolationMode = BitmapInterpolationMode.Fant,
        };

        PixelDataProvider pixelProvider = await decoder.GetPixelDataAsync(
            BitmapPixelFormat.Bgra8,
            BitmapAlphaMode.Premultiplied,
            transform,
            ExifOrientationMode.RespectExifOrientation,
            ColorManagementMode.ColorManageToSRgb).AsTask(cancellationToken).ConfigureAwait(false);
        byte[] pixels = pixelProvider.DetachPixelData();

        double candidateQuality = Math.Clamp(quality, MinJpegQuality, MaxJpegQuality);
        byte[]? encoded = null;

        // Re-encoding pixels into a fresh JPEG encoder strips all EXIF/XMP/IPTC metadata.
        for (int attempt = 0; attempt < MaxEncodeAttempts; attempt++)
        {
            cancellationToken.ThrowIfCancellationRequested();
            encoded = await EncodeJpegAsync(pixels, outputWidth, outputHeight, (float)candidateQuality, cancellationToken)
                .ConfigureAwait(false);
            if (encoded.Length <= boundedMaxBytes)
            {
                break;
            }

            candidateQuality = Math.Max(MinJpegQuality, candidateQuality - QualityStepDown);
        }

        if (encoded is null)
        {
            throw new InvalidOperationException("Failed to compress image for upload.");
        }

        if (encoded.Length > boundedMaxBytes)
        {
            throw new InvalidOperationException(
                $"Image is too large ({AttachmentUploadLimits.FormatFileSize(encoded.Length)}; max {AttachmentUploadLimits.FormatFileSize(boundedMaxBytes)}).");
        }

        return new CompressedImageResult(
            Data: encoded,
            MimeType: "image/jpeg",
            FileName: NormalizeFileName(fileName, "jpg"),
            Width: (int)outputWidth,
            Height: (int)outputHeight,
            IsHdrGainMap: isHdrGainMap,
            HdrFormat: isHdrGainMap ? "gain_map_jpeg" : null);
    }

    private static async Task<bool> HasGainMapMetadataAsync(
        BitmapDecoder decoder,
        CancellationToken cancellationToken)
    {
        try
        {
            cancellationToken.ThrowIfCancellationRequested();
            BitmapFrame frame = await decoder.GetFrameAsync(0).AsTask(cancellationToken).ConfigureAwait(false);
            string[] queries =
            [
                "/xmp/hdrgm:Version",
                "/xmp/hdrgm:GainMapMax",
                "/xmp/HDRGainMap:HDRGainMapVersion",
                "/app1/xmp/hdrgm:Version",
            ];
            BitmapPropertySet props = await frame.BitmapProperties.GetPropertiesAsync(queries)
                .AsTask(cancellationToken)
                .ConfigureAwait(false);
            return props.Count > 0;
        }
        catch (OperationCanceledException)
        {
            throw;
        }
        catch
        {
            // Host WIC decoder may not expose HDR gain-map XMP metadata; fall back to SDR gracefully.
            return false;
        }
    }

    private static async Task<byte[]> EncodeJpegAsync(
        byte[] pixels,
        uint width,
        uint height,
        float jpegQuality,
        CancellationToken cancellationToken)
    {
        using var outputStream = new InMemoryRandomAccessStream();
        var encodingProperties = new BitmapPropertySet
        {
            { "ImageQuality", new BitmapTypedValue(jpegQuality, PropertyType.Single) },
        };

        BitmapEncoder encoder = await BitmapEncoder.CreateAsync(
            BitmapEncoder.JpegEncoderId,
            outputStream,
            encodingProperties).AsTask(cancellationToken).ConfigureAwait(false);

        encoder.SetPixelData(
            BitmapPixelFormat.Bgra8,
            BitmapAlphaMode.Ignore,
            width,
            height,
            96.0,
            96.0,
            pixels);
        await encoder.FlushAsync().AsTask(cancellationToken).ConfigureAwait(false);

        outputStream.Seek(0);
        using Stream readStream = outputStream.AsStreamForRead();
        using var copyStream = new MemoryStream(outputStream.Size <= int.MaxValue ? (int)outputStream.Size : 0);
        await readStream.CopyToAsync(copyStream, cancellationToken).ConfigureAwait(false);
        return copyStream.ToArray();
    }

    private static string NormalizeFileName(string? original, string extension)
    {
        string baseName = Path.GetFileNameWithoutExtension(original ?? string.Empty);
        var chars = new char[baseName.Length];
        int count = 0;
        foreach (char c in baseName.Trim())
        {
            if (c is '"' or '/' or '\\' or '\r' or '\n')
            {
                chars[count++] = '_';
            }
            else if (!char.IsControl(c))
            {
                chars[count++] = c;
            }
        }

        string stem = new string(chars, 0, count).Trim();
        if (stem.Length == 0)
        {
            stem = "image";
        }

        return $"{stem}.{extension}";
    }
}
