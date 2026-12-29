using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Persists server bookmarks as JSON under <c>%LOCALAPPDATA%\Mumbo\bookmarks.json</c>.
/// </summary>
public sealed class JsonBookmarkStore : IBookmarkStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
    };

    private readonly string _filePath;

    public JsonBookmarkStore(string? filePath = null)
    {
        _filePath = filePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "bookmarks.json");
    }

    public IReadOnlyList<ServerBookmark> Load()
    {
        try
        {
            if (!File.Exists(_filePath))
            {
                return [];
            }

            string json = File.ReadAllText(_filePath);
            List<ServerBookmark>? loaded = JsonSerializer.Deserialize<List<ServerBookmark>>(json, JsonOptions);
            return loaded is null
                ? []
                : loaded.Select(b => b.NormalizedForPersistence()).ToList();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            return [];
        }
    }

    public void Save(IReadOnlyList<ServerBookmark> bookmarks)
    {
        ArgumentNullException.ThrowIfNull(bookmarks);
        string? directory = Path.GetDirectoryName(_filePath);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        List<ServerBookmark> normalized = bookmarks.Select(b => b.NormalizedForPersistence()).ToList();
        string json = JsonSerializer.Serialize(normalized, JsonOptions);
        string tempPath = _filePath + "." + Guid.NewGuid().ToString("N") + ".tmp";
        try
        {
            File.WriteAllText(tempPath, json);
            File.Move(tempPath, _filePath, overwrite: true);
        }
        catch
        {
            try
            {
                if (File.Exists(tempPath))
                {
                    File.Delete(tempPath);
                }
            }
            catch
            {
                // Best-effort temp cleanup.
            }

            throw;
        }
    }
}
