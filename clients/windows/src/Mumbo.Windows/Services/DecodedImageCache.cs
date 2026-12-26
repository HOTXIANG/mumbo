using Microsoft.UI.Xaml.Media.Imaging;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Session-scoped bounded LRU decoded-image and avatar caches shared across
/// <c>PhotoStackControl</c>, <c>ChannelTreePane</c>, and <c>ReaderAvatarStackControl</c>.
/// Cleared on disconnect and channel switch to match <see cref="MumboAttachmentCache"/> lifecycle.
/// </summary>
public static class DecodedImageCache
{
    public static BoundedImageLruCache<BitmapImage> Thumbnails { get; } = new(
        maxEntries: DecodedImageBudget.ThumbnailMaxEntries,
        maxEstimatedBytes: DecodedImageBudget.ThumbnailMaxEstimatedBytes);

    public static BoundedImageLruCache<BitmapImage> Avatars { get; } = new(
        maxEntries: DecodedImageBudget.AvatarMaxEntries,
        maxEstimatedBytes: DecodedImageBudget.AvatarMaxEstimatedBytes);

    /// <summary>Clears all decoded thumbnails and bumps the generation so stale async decodes are dropped.</summary>
    public static void ClearThumbnails() => Thumbnails.Clear();

    /// <summary>Clears all decoded avatars and bumps the generation so stale async decodes are dropped.</summary>
    public static void ClearAvatars() => Avatars.Clear();

    /// <summary>Clears both thumbnail and avatar caches (called on disconnect or channel/session switch).</summary>
    public static void ClearAll()
    {
        Thumbnails.Clear();
        Avatars.Clear();
    }

    /// <summary>
    /// Decodes raw bytes into a <see cref="BitmapImage"/> on the UI thread with downsampling
    /// and caches it inside <paramref name="cache"/> if the cache generation has not changed.
    /// </summary>
    public static async Task<BitmapImage> DecodeAndCacheAsync(
        BoundedImageLruCache<BitmapImage> cache,
        string cacheKey,
        byte[] data,
        int decodePixelWidth,
        int decodePixelHeight,
        CancellationToken cancellationToken = default)
    {
        ArgumentNullException.ThrowIfNull(cache);
        ArgumentException.ThrowIfNullOrWhiteSpace(cacheKey);
        ArgumentNullException.ThrowIfNull(data);

        if (cache.TryGet(cacheKey, out BitmapImage? cached))
        {
            return cached;
        }

        long generation = cache.CurrentGeneration;
        BitmapImage bitmap = await WindowsImageCompressor.DecodeBitmapImageAsync(
            data,
            decodePixelWidth,
            decodePixelHeight,
            cancellationToken);

        if (!cancellationToken.IsCancellationRequested)
        {
            int width = bitmap.PixelWidth > 0 ? bitmap.PixelWidth : decodePixelWidth;
            int height = bitmap.PixelHeight > 0 ? bitmap.PixelHeight : decodePixelHeight;
            long estimatedBytes = DecodedImageBudget.EstimateDecodedBytes(width, height);
            cache.Set(cacheKey, bitmap, estimatedBytes, generation);
        }

        return bitmap;
    }
}
