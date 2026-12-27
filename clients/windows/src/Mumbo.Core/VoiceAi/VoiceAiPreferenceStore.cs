using System.Text.Json;
using System.Text.Json.Serialization;
using Mumbo.Core.Serialization;

namespace Mumbo.Core.VoiceAi;

/// <summary>
/// Persisted user preferences for on-device Voice AI 3A / BVC configuration.
/// Backward-compatible with missing/unknown JSON fields.
/// </summary>
public sealed record VoiceAiPreferences(
    int SchemaVersion = VoiceAiPreferences.CurrentSchemaVersion,
    VoiceEnhancementTier RequestedTier = VoiceEnhancementTier.Standard,
    IReadOnlyList<string>? MirrorUrls = null,
    bool PostVadAgcEnabled = true,
    float L1NearFieldThreshold = VoiceAiPreferences.DefaultL1NearFieldThreshold,
    float L2aSimilarityThreshold = VoiceAiPreferences.DefaultL2aSimilarityThreshold)
{
    public const int CurrentSchemaVersion = 1;
    public const float DefaultL1NearFieldThreshold = 0.50f;
    public const float DefaultL2aSimilarityThreshold = 0.65f;

    public static VoiceAiPreferences Default { get; } = new(
        SchemaVersion: CurrentSchemaVersion,
        RequestedTier: VoiceEnhancementTier.Standard,
        MirrorUrls: [],
        PostVadAgcEnabled: true,
        L1NearFieldThreshold: DefaultL1NearFieldThreshold,
        L2aSimilarityThreshold: DefaultL2aSimilarityThreshold);

    /// <summary>
    /// Returns a normalized copy with clamped finite thresholds, non-null mirror list,
    /// and only valid HTTPS mirror URLs without userinfo.
    /// </summary>
    public VoiceAiPreferences Normalize()
    {
        VoiceEnhancementTier tier = Enum.IsDefined(RequestedTier)
            ? RequestedTier
            : VoiceEnhancementTier.Standard;

        var validMirrors = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        if (MirrorUrls is not null)
        {
            for (int i = 0; i < MirrorUrls.Count; i++)
            {
                string? candidate = MirrorUrls[i];
                if (VoiceModelManifestValidator.IsValidHttpsMirrorUrl(candidate) && seen.Add(candidate!))
                {
                    validMirrors.Add(candidate!);
                }
            }
        }

        return new VoiceAiPreferences(
            SchemaVersion: SchemaVersion >= 1 ? SchemaVersion : CurrentSchemaVersion,
            RequestedTier: tier,
            MirrorUrls: validMirrors,
            PostVadAgcEnabled: PostVadAgcEnabled,
            L1NearFieldThreshold: NormalizeThreshold(L1NearFieldThreshold, DefaultL1NearFieldThreshold),
            L2aSimilarityThreshold: NormalizeThreshold(L2aSimilarityThreshold, DefaultL2aSimilarityThreshold));
    }

    private static float NormalizeThreshold(float raw, float fallback) =>
        float.IsFinite(raw) ? Math.Clamp(raw, 0f, 1f) : fallback;

    public override string ToString()
    {
        IReadOnlyList<string> mirrors = MirrorUrls ?? [];
        return $"VoiceAiPreferences(SchemaVersion={SchemaVersion}, RequestedTier={RequestedTier.ToWireName()}, Mirrors=[{string.Join(", ", mirrors.Select(VoiceAiRedaction.RedactUrl))}], PostVadAgcEnabled={PostVadAgcEnabled}, L1={L1NearFieldThreshold:F2}, L2a={L2aSimilarityThreshold:F2})";
    }
}

/// <summary>
/// Abstraction for persisting <see cref="VoiceAiPreferences"/>.
/// </summary>
public interface IVoiceAiPreferenceStore
{
    VoiceAiPreferences Load();

    void Save(VoiceAiPreferences preferences);
}

/// <summary>
/// Backward-compatible JSON persistence store for <see cref="VoiceAiPreferences"/>.
/// Falls back gracefully to <see cref="VoiceAiPreferences.Default"/> when the file is missing, empty, or corrupted.
/// </summary>
public sealed class VoiceAiPreferenceStore : IVoiceAiPreferenceStore
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        AllowTrailingCommas = true,
        ReadCommentHandling = JsonCommentHandling.Skip,
        TypeInfoResolver = MumboJsonContext.Default,
    };

    private readonly string _filePath;

    public VoiceAiPreferenceStore(string? filePath = null)
    {
        _filePath = string.IsNullOrWhiteSpace(filePath)
            ? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Mumbo",
                "voice-ai-preferences.json")
            : filePath;
    }

    public VoiceAiPreferences Load()
    {
        try
        {
            if (!File.Exists(_filePath))
            {
                return VoiceAiPreferences.Default;
            }

            string json = File.ReadAllText(_filePath);
            if (string.IsNullOrWhiteSpace(json))
            {
                return VoiceAiPreferences.Default;
            }

            PersistedDto? dto = JsonSerializer.Deserialize(json, JsonOptions.TypeInfo<PersistedDto>());
            if (dto is null)
            {
                return VoiceAiPreferences.Default;
            }

            return new VoiceAiPreferences(
                SchemaVersion: dto.SchemaVersion ?? VoiceAiPreferences.CurrentSchemaVersion,
                RequestedTier: VoiceEnhancementTierExtensions.ParseWireNameOrDefault(dto.RequestedTier),
                MirrorUrls: dto.MirrorUrls ?? [],
                PostVadAgcEnabled: dto.PostVadAgcEnabled ?? true,
                L1NearFieldThreshold: dto.L1NearFieldThreshold ?? VoiceAiPreferences.DefaultL1NearFieldThreshold,
                L2aSimilarityThreshold: dto.L2aSimilarityThreshold ?? VoiceAiPreferences.DefaultL2aSimilarityThreshold)
                .Normalize();
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException or JsonException)
        {
            return VoiceAiPreferences.Default;
        }
    }

    public void Save(VoiceAiPreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);

        List<string> validatedMirrors = ValidateMirrorUrls(preferences.MirrorUrls);
        VoiceAiPreferences normalized = (preferences with { MirrorUrls = validatedMirrors }).Normalize();

        var dto = new PersistedDto
        {
            SchemaVersion = normalized.SchemaVersion,
            RequestedTier = normalized.RequestedTier.ToWireName(),
            MirrorUrls = validatedMirrors,
            PostVadAgcEnabled = normalized.PostVadAgcEnabled,
            L1NearFieldThreshold = normalized.L1NearFieldThreshold,
            L2aSimilarityThreshold = normalized.L2aSimilarityThreshold,
        };

        string? directory = Path.GetDirectoryName(_filePath);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        string json = JsonSerializer.Serialize(dto, JsonOptions.TypeInfo<PersistedDto>());
        string tempPath = $"{_filePath}.{Guid.NewGuid():N}.tmp";
        try
        {
            File.WriteAllText(tempPath, json);
            File.Move(tempPath, _filePath, overwrite: true);
        }
        catch
        {
            TryDeleteTempFile(tempPath);
            throw;
        }
    }

    private static void TryDeleteTempFile(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch (Exception ex) when (ex is IOException or UnauthorizedAccessException)
        {
            // Best-effort cleanup of temp write artifact.
        }
    }

    internal static List<string> ValidateMirrorUrls(IReadOnlyList<string>? mirrorUrls)
    {
        var validatedMirrors = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        if (mirrorUrls is null)
        {
            return validatedMirrors;
        }

        for (int i = 0; i < mirrorUrls.Count; i++)
        {
            string? rawUrl = mirrorUrls[i];
            if (!VoiceModelManifestValidator.IsValidHttpsMirrorUrl(rawUrl))
            {
                string safeUrl = VoiceAiRedaction.RedactUrl(rawUrl);
                throw new ArgumentException(
                    $"Mirror URL '{safeUrl}' must be an absolute HTTPS URL without userinfo and with port in 1..65535.",
                    "preferences");
            }

            if (seen.Add(rawUrl!))
            {
                validatedMirrors.Add(rawUrl!);
            }
        }

        return validatedMirrors;
    }

    internal sealed class PersistedDto
    {
        [JsonPropertyName("schema_version")]
        public int? SchemaVersion { get; set; }

        [JsonPropertyName("requested_tier")]
        public string? RequestedTier { get; set; }

        [JsonPropertyName("mirror_urls")]
        public List<string>? MirrorUrls { get; set; }

        [JsonPropertyName("post_vad_agc_enabled")]
        public bool? PostVadAgcEnabled { get; set; }

        [JsonPropertyName("l1_near_field_threshold")]
        public float? L1NearFieldThreshold { get; set; }

        [JsonPropertyName("l2a_similarity_threshold")]
        public float? L2aSimilarityThreshold { get; set; }
    }
}

/// <summary>
/// In-memory <see cref="IVoiceAiPreferenceStore"/> helper for offline tests and previews.
/// </summary>
public sealed class InMemoryVoiceAiPreferenceStore : IVoiceAiPreferenceStore
{
    private VoiceAiPreferences _current;

    public InMemoryVoiceAiPreferenceStore(VoiceAiPreferences? initial = null)
    {
        _current = (initial ?? VoiceAiPreferences.Default).Normalize();
    }

    public VoiceAiPreferences Load() => _current;

    public void Save(VoiceAiPreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        List<string> validatedMirrors = VoiceAiPreferenceStore.ValidateMirrorUrls(preferences.MirrorUrls);
        _current = (preferences with { MirrorUrls = validatedMirrors }).Normalize();
    }
}
