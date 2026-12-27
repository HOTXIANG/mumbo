using System.Text.Json;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Persists in-app update preferences as JSON under <c>%LOCALAPPDATA%\Mumbo\update-settings.json</c>.
/// Preserved across portable ZIP self-updates.
/// </summary>
public sealed class JsonAppUpdatePreferenceStore : IAppUpdatePreferenceStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
    };

    private readonly string _filePath;

    public JsonAppUpdatePreferenceStore(string? filePath = null)
    {
        _filePath = filePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "update-settings.json");
    }

    public AppUpdatePreferences Load()
    {
        try
        {
            if (!File.Exists(_filePath))
            {
                return AppUpdatePreferences.CreateDefault();
            }

            string json = File.ReadAllText(_filePath);
            AppUpdatePreferences? loaded = JsonSerializer.Deserialize<AppUpdatePreferences>(json, JsonOptions);
            if (loaded is null)
            {
                return AppUpdatePreferences.CreateDefault();
            }

            string trimmedUrl = (loaded.CustomManifestUrl ?? string.Empty).Trim();
            if (trimmedUrl.Length > 0 && !AppUpdateManifestValidator.IsValidHttpsUrl(trimmedUrl))
            {
                trimmedUrl = string.Empty;
            }

            return loaded with { CustomManifestUrl = trimmedUrl };
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            return AppUpdatePreferences.CreateDefault();
        }
    }

    public void Save(AppUpdatePreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        string? directory = Path.GetDirectoryName(_filePath);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        string tempPath = _filePath + ".tmp";
        string json = JsonSerializer.Serialize(preferences, JsonOptions);
        File.WriteAllText(tempPath, json);
        File.Move(tempPath, _filePath, overwrite: true);
    }
}
