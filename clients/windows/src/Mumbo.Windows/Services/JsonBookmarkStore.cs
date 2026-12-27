using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Serialization;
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
        TypeInfoResolver = WindowsJsonContext.Default,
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
            return JsonSerializer.Deserialize(json, JsonOptions.TypeInfo<List<ServerBookmark>>()) ?? [];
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

        string json = JsonSerializer.Serialize(bookmarks, JsonOptions.TypeInfo<IReadOnlyList<ServerBookmark>>());
        File.WriteAllText(_filePath, json);
    }
}
