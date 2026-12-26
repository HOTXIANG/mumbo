using Mumbo.Core.Models;

namespace Mumbo.Windows.Services;

/// <summary>
/// Persists Audio DSP Plugin Rack state and appearance/advanced preferences atomically as JSON under
/// <c>%LOCALAPPDATA%\Mumbo\audio-plugin-rack.json</c> and <c>%LOCALAPPDATA%\Mumbo\appearance.json</c>.
/// </summary>
public sealed class JsonAudioPluginRackStore : IAudioPluginRackStore
{
    private readonly string _rackFilePath;
    private readonly string _appearanceFilePath;

    public JsonAudioPluginRackStore(string? rackFilePath = null, string? appearanceFilePath = null)
    {
        string baseDir = Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo");

        _rackFilePath = rackFilePath ?? Path.Combine(baseDir, "audio-plugin-rack.json");
        _appearanceFilePath = appearanceFilePath ?? Path.Combine(baseDir, "appearance.json");
    }

    public AudioPluginRackState LoadRack()
    {
        try
        {
            if (!File.Exists(_rackFilePath))
            {
                return AudioPluginRackState.CreateDefault();
            }

            string json = File.ReadAllText(_rackFilePath);
            return AudioPluginRackSerializer.DeserializeRackOrDefault(json);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return AudioPluginRackState.CreateDefault();
        }
    }

    public void SaveRack(AudioPluginRackState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        WriteFileAtomically(_rackFilePath, AudioPluginRackSerializer.SerializeRack(state));
    }

    public AudioAppearancePreferences LoadAppearance()
    {
        try
        {
            if (!File.Exists(_appearanceFilePath))
            {
                return AudioAppearancePreferences.CreateDefault();
            }

            string json = File.ReadAllText(_appearanceFilePath);
            return AudioPluginRackSerializer.DeserializeAppearanceOrDefault(json);
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            return AudioAppearancePreferences.CreateDefault();
        }
    }

    public void SaveAppearance(AudioAppearancePreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        WriteFileAtomically(_appearanceFilePath, AudioPluginRackSerializer.SerializeAppearance(preferences));
    }

    private static void WriteFileAtomically(string targetPath, string content)
    {
        string? directory = Path.GetDirectoryName(targetPath);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        string tempPath = $"{targetPath}.tmp.{Guid.NewGuid():N}";
        try
        {
            File.WriteAllText(tempPath, content);
            File.Move(tempPath, targetPath, overwrite: true);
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
