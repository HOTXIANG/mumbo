using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Serialization;
using Mumbo.Core.Services;

namespace Mumbo.Windows.Services;

/// <summary>
/// Persists preferred audio input/output device IDs as JSON under
/// <c>%LOCALAPPDATA%\Mumbo\audio-devices.json</c>.
/// </summary>
public sealed class JsonAudioDevicePreferenceStore : IAudioDevicePreferenceStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        TypeInfoResolver = WindowsJsonContext.Default,
    };

    private readonly string _filePath;

    public JsonAudioDevicePreferenceStore(string? filePath = null)
    {
        _filePath = filePath ?? Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "Mumbo",
            "audio-devices.json");
    }

    public AudioDevicePreferences Load()
    {
        try
        {
            if (!File.Exists(_filePath))
            {
                return new AudioDevicePreferences();
            }

            string json = File.ReadAllText(_filePath);
            return JsonSerializer.Deserialize(json, JsonOptions.TypeInfo<AudioDevicePreferences>())
                ?? new AudioDevicePreferences();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            return new AudioDevicePreferences();
        }
    }

    public void Save(AudioDevicePreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        string? directory = Path.GetDirectoryName(_filePath);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        string json = JsonSerializer.Serialize(preferences, JsonOptions.TypeInfo<AudioDevicePreferences>());
        File.WriteAllText(_filePath, json);
    }
}
