using Mumbo.Core.Models;

namespace Mumbo.Windows.Services;

/// <summary>
/// Persists local-only social lists (friends, ignored users, local aliases, and notes) atomically
/// as JSON under <c>%LOCALAPPDATA%\Mumbo\social-lists.json</c>.
/// </summary>
public sealed class JsonSocialListStore : ISocialListStore
{
    private readonly string _filePath;

    public JsonSocialListStore(string? filePath = null)
    {
        _filePath = filePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "social-lists.json");
    }

    public SocialListPreferences Load()
    {
        try
        {
            if (!File.Exists(_filePath))
            {
                return SocialListPreferences.CreateEmpty();
            }

            string json = File.ReadAllText(_filePath);
            return SocialListSerializer.DeserializeOrDefault(json);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return SocialListPreferences.CreateEmpty();
        }
    }

    public void Save(SocialListPreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);

        string? directory = Path.GetDirectoryName(_filePath);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        string json = SocialListSerializer.Serialize(preferences);
        string tempPath = $"{_filePath}.tmp.{Guid.NewGuid():N}";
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
                // Best-effort temp file cleanup only.
            }

            throw;
        }
    }
}
