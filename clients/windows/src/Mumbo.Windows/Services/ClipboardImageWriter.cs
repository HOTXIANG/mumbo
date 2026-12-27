using global::Windows.ApplicationModel.DataTransfer;
using global::Windows.Storage.Streams;

namespace Mumbo.Windows.Services;

/// <summary>Copies encoded image bytes to the clipboard as a bitmap.</summary>
internal static class ClipboardImageWriter
{
    /// <summary>Returns <see langword="false"/> when the clipboard is unavailable (restricted or headless sessions).</summary>
    public static async Task<bool> TryCopyAsync(byte[] encodedImage)
    {
        ArgumentNullException.ThrowIfNull(encodedImage);
        try
        {
            var stream = new InMemoryRandomAccessStream();
            using (var writer = new DataWriter(stream.GetOutputStreamAt(0)))
            {
                writer.WriteBytes(encodedImage);
                await writer.StoreAsync();
                await writer.FlushAsync();
                writer.DetachStream();
            }

            stream.Seek(0);
            var package = new DataPackage();
            package.SetBitmap(RandomAccessStreamReference.CreateFromStream(stream));
            Clipboard.SetContent(package);
            return true;
        }
        catch (Exception)
        {
            return false;
        }
    }
}
