using System.Text.Json.Serialization;
using Mumbo.Core.Models;
using Mumbo.Windows.Views;

namespace Mumbo.Windows.Services;

/// <summary>Compile-time JSON metadata for the preference files that this app owns.</summary>
[JsonSourceGenerationOptions(GenerationMode = JsonSourceGenerationMode.Metadata)]
[JsonSerializable(typeof(AudioDevicePreferences))]
[JsonSerializable(typeof(IReadOnlyList<ServerBookmark>))]
[JsonSerializable(typeof(List<ServerBookmark>))]
[JsonSerializable(typeof(NotificationPreferencesSnapshot))]
internal sealed partial class WindowsJsonContext : JsonSerializerContext;
