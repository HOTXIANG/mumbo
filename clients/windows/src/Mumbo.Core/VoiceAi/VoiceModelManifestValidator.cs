using System.Globalization;
using System.Text.Json;
using System.Text.RegularExpressions;

namespace Mumbo.Core.VoiceAi;

/// <summary>
/// Structured validation error referencing a JSON Pointer path and a redacted message.
/// </summary>
public sealed record VoiceModelManifestValidationError(
    string Path,
    string Message)
{
    public override string ToString() => $"{Path}: {Message}";
}

/// <summary>
/// Outcome of validating a voice model manifest JSON payload against <c>protocol/voice-models.schema.json</c>.
/// </summary>
public sealed record VoiceModelManifestValidationResult(
    bool IsValid,
    VoiceModelManifest? Manifest,
    IReadOnlyList<VoiceModelManifestValidationError> Errors);

/// <summary>
/// Exception thrown by <see cref="VoiceModelManifestValidator.ParseAndValidate"/> when validation fails.
/// Messages never include raw URL query tokens, URL userinfo credentials, or sensitive absolute paths.
/// </summary>
public sealed class VoiceModelManifestValidationException : FormatException
{
    public VoiceModelManifestValidationException(IReadOnlyList<VoiceModelManifestValidationError> errors)
        : base(FormatMessage(errors))
    {
        Errors = errors;
    }

    public IReadOnlyList<VoiceModelManifestValidationError> Errors { get; }

    private static string FormatMessage(IReadOnlyList<VoiceModelManifestValidationError> errors)
    {
        if (errors.Count == 0)
        {
            return "Voice model manifest validation failed.";
        }

        string joined = string.Join("; ", errors.Select(e => $"{e.Path}: {VoiceAiRedaction.SanitizeMessage(e.Message)}"));
        return $"Voice model manifest validation failed ({errors.Count} error(s)): {joined}";
    }
}

/// <summary>
/// Strict offline validator implementing the contract of <c>protocol/voice-models.schema.json</c> (v1)
/// using only <see cref="System.Text.Json"/> and the BCL.
/// </summary>
public static partial class VoiceModelManifestValidator
{
    public const int ExpectedSchemaVersion = 1;
    public const int ExpectedSampleRateHz = 48_000;
    public const long MaxModelSizeBytes = 536_870_912L; // 512 MiB
    public const int MaxDefaultMirrorUrls = 16;
    public const int MaxModelMirrorUrls = 16;
    public const int MaxModels = 128;
    public const int MaxHopSamples = 4_800;
    public const int MaxLookaheadSamples = 9_600;
    public const int MaxDisplayNameLength = 128;
    public const int MaxLicenseLength = 64;
    public const int MaxNotesLength = 1_024;
    public const int MinMirrorUrlLength = 10;
    public const int MaxMirrorUrlLength = 2_048;

    private static readonly HashSet<string> RootAllowedProperties = new(StringComparer.Ordinal)
    {
        "schema_version",
        "generated_at",
        "default_mirror_urls",
        "models",
    };

    private static readonly string[] RootRequiredProperties =
    [
        "schema_version",
        "generated_at",
        "default_mirror_urls",
        "models",
    ];

    private static readonly HashSet<string> ModelAllowedProperties = new(StringComparer.Ordinal)
    {
        "id",
        "display_name",
        "family",
        "tier",
        "runtime",
        "format",
        "license",
        "size_bytes",
        "checksum_algorithm",
        "sha256",
        "mirror_urls",
        "sample_rate_hz",
        "hop_samples",
        "lookahead_samples",
        "min_client_version",
        "capabilities",
        "deprecated",
        "notes",
    };

    private static readonly string[] ModelRequiredProperties =
    [
        "id",
        "display_name",
        "family",
        "tier",
        "runtime",
        "format",
        "license",
        "size_bytes",
        "checksum_algorithm",
        "sha256",
        "mirror_urls",
        "sample_rate_hz",
        "hop_samples",
        "lookahead_samples",
        "min_client_version",
        "capabilities",
    ];

    private static readonly HashSet<string> CapabilitiesAllowedProperties = new(StringComparer.Ordinal)
    {
        "requires_far_end_ref",
        "requires_voiceprint",
        "emits_target_prob",
        "supports_streaming",
        "requires_resampling_adapter",
        "local_only",
        "bundled_builtin",
    };

    private static readonly string[] CapabilitiesRequiredProperties =
    [
        "requires_far_end_ref",
        "requires_voiceprint",
        "emits_target_prob",
    ];

    [GeneratedRegex(@"^[a-z0-9]+(?:[._-][a-z0-9]+)*\z", RegexOptions.CultureInvariant)]
    private static partial Regex SlugRegex();

    [GeneratedRegex(@"^[0-9a-f]{64}\z", RegexOptions.CultureInvariant)]
    private static partial Regex Sha256HexRegex();

    [GeneratedRegex(@"^https://[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?(?:\.[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?)*(?::([0-9]{1,5}))?(?:[/?#][^\s]*)?\z", RegexOptions.CultureInvariant)]
    private static partial Regex HttpsMirrorUrlRegex();

    [GeneratedRegex(@"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?(?:\+[0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*)?\z", RegexOptions.CultureInvariant)]
    private static partial Regex SemverRegex();

    [GeneratedRegex(@"^[0-9]{4}-[0-9]{2}-[0-9]{2}[Tt][0-9]{2}:[0-9]{2}:[0-9]{2}(?:\.[0-9]+)?(?:[Zz]|[+-][0-9]{2}:[0-9]{2})\z", RegexOptions.CultureInvariant)]
    private static partial Regex Rfc3339DateTimeRegex();

    /// <summary>Validates a canonical filesystem-safe model ID (no path traversal, slashes, uppercase, or leading dots).</summary>
    public static bool IsValidModelId(string? id) =>
        id is not null
        && id.Length is >= 3 and <= 96
        && !id.Contains("..", StringComparison.Ordinal)
        && SlugRegex().IsMatch(id);

    /// <summary>Validates a normalized model family slug.</summary>
    public static bool IsValidFamily(string? family) =>
        family is not null
        && family.Length is >= 2 and <= 64
        && !family.Contains("..", StringComparison.Ordinal)
        && SlugRegex().IsMatch(family);

    /// <summary>Validates an exact 64-character lowercase hexadecimal SHA-256 digest.</summary>
    public static bool IsValidSha256(string? hex) =>
        hex is not null && hex.Length == 64 && Sha256HexRegex().IsMatch(hex);

    /// <summary>Validates a SemVer 2.0.0 client version string.</summary>
    public static bool IsValidSemver(string? version) =>
        version is not null && version.Length is >= 5 and <= 64 && SemverRegex().IsMatch(version);

    /// <summary>
    /// Validates an HTTPS-only mirror URL with no embedded userinfo, valid port range (1..=65535), and no whitespace.
    /// </summary>
    public static bool IsValidHttpsMirrorUrl(string? url)
    {
        if (url is null || url.Length < MinMirrorUrlLength || url.Length > MaxMirrorUrlLength)
        {
            return false;
        }

        Match match = HttpsMirrorUrlRegex().Match(url);
        if (!match.Success)
        {
            return false;
        }

        if (match.Groups[1].Success)
        {
            string portText = match.Groups[1].Value;
            if (!int.TryParse(portText, NumberStyles.None, CultureInfo.InvariantCulture, out int port)
                || port < 1
                || port > 65535)
            {
                return false;
            }
        }

        if (!Uri.TryCreate(url, UriKind.Absolute, out Uri? uri))
        {
            return false;
        }

        if (!string.Equals(uri.Scheme, "https", StringComparison.Ordinal))
        {
            return false;
        }

        if (!string.IsNullOrEmpty(uri.UserInfo) || uri.Port is < 1 or > 65535)
        {
            return false;
        }

        // Extra guard against '@' sneaking into authority component before '/', '?', or '#'.
        int afterScheme = "https://".Length;
        int authorityEnd = url.IndexOfAny(['/', '?', '#'], afterScheme);
        ReadOnlySpan<char> authority = authorityEnd >= 0
            ? url.AsSpan(afterScheme, authorityEnd - afterScheme)
            : url.AsSpan(afterScheme);
        return !authority.Contains('@');
    }

    /// <summary>Validates an RFC 3339 date-time string with explicit timezone designator.</summary>
    public static bool IsValidRfc3339DateTime(string? value, out DateTimeOffset parsed)
    {
        parsed = default;
        if (string.IsNullOrEmpty(value) || !Rfc3339DateTimeRegex().IsMatch(value))
        {
            return false;
        }

        return DateTimeOffset.TryParse(
            value,
            CultureInfo.InvariantCulture,
            DateTimeStyles.RoundtripKind,
            out parsed);
    }

    /// <summary>
    /// Validates a manifest JSON string without throwing on malformed JSON or schema violations.
    /// </summary>
    public static VoiceModelManifestValidationResult Validate(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return new VoiceModelManifestValidationResult(
                IsValid: false,
                Manifest: null,
                Errors: [new VoiceModelManifestValidationError("/", "Manifest JSON cannot be empty.")]);
        }

        try
        {
            using JsonDocument document = JsonDocument.Parse(
                json,
                new JsonDocumentOptions
                {
                    AllowTrailingCommas = false,
                    CommentHandling = JsonCommentHandling.Disallow,
                });

            return Validate(document.RootElement);
        }
        catch (JsonException)
        {
            return new VoiceModelManifestValidationResult(
                IsValid: false,
                Manifest: null,
                Errors: [new VoiceModelManifestValidationError("/", "Manifest payload is not valid JSON.")]);
        }
    }

    /// <summary>
    /// Validates a parsed JSON root element against the v1 voice model manifest contract.
    /// </summary>
    public static VoiceModelManifestValidationResult Validate(JsonElement root)
    {
        var errors = new List<VoiceModelManifestValidationError>();

        if (root.ValueKind != JsonValueKind.Object)
        {
            errors.Add(new VoiceModelManifestValidationError("/", "Manifest root must be a JSON object."));
            return new VoiceModelManifestValidationResult(false, null, errors);
        }

        Dictionary<string, JsonElement> rootProps = ReadObjectCheckingDuplicatesAndUnknowns(
            root,
            "",
            RootAllowedProperties,
            RootRequiredProperties,
            errors);

        int schemaVersion = 0;
        if (rootProps.TryGetValue("schema_version", out JsonElement versionEl))
        {
            if (!TryGetStrictInt64(versionEl, out long rawVersion) || rawVersion != ExpectedSchemaVersion)
            {
                errors.Add(new VoiceModelManifestValidationError("/schema_version", $"schema_version must be integer {ExpectedSchemaVersion}."));
            }
            else
            {
                schemaVersion = (int)rawVersion;
            }
        }

        DateTimeOffset generatedAt = default;
        if (rootProps.TryGetValue("generated_at", out JsonElement generatedAtEl))
        {
            if (generatedAtEl.ValueKind != JsonValueKind.String
                || !IsValidRfc3339DateTime(generatedAtEl.GetString(), out generatedAt))
            {
                errors.Add(new VoiceModelManifestValidationError("/generated_at", "generated_at must be a valid RFC 3339 date-time string."));
            }
        }

        List<string> defaultMirrorUrls = [];
        if (rootProps.TryGetValue("default_mirror_urls", out JsonElement defaultMirrorsEl))
        {
            defaultMirrorUrls = ValidateMirrorUrlArray(defaultMirrorsEl, "/default_mirror_urls", MaxDefaultMirrorUrls, errors);
        }

        List<VoiceModelEntry> models = [];
        if (rootProps.TryGetValue("models", out JsonElement modelsEl))
        {
            if (modelsEl.ValueKind != JsonValueKind.Array)
            {
                errors.Add(new VoiceModelManifestValidationError("/models", "models must be an array."));
            }
            else
            {
                int count = modelsEl.GetArrayLength();
                if (count < 1 || count > MaxModels)
                {
                    errors.Add(new VoiceModelManifestValidationError("/models", $"models must contain between 1 and {MaxModels} items."));
                }

                var seenIds = new HashSet<string>(StringComparer.Ordinal);
                int index = 0;
                foreach (JsonElement modelEl in modelsEl.EnumerateArray())
                {
                    VoiceModelEntry? entry = ValidateModelEntry(modelEl, $"/models/{index}", seenIds, errors);
                    if (entry is not null)
                    {
                        models.Add(entry);
                    }

                    index++;
                }
            }
        }

        if (errors.Count > 0)
        {
            return new VoiceModelManifestValidationResult(false, null, errors);
        }

        var manifest = new VoiceModelManifest(
            SchemaVersion: schemaVersion,
            GeneratedAt: generatedAt,
            DefaultMirrorUrls: defaultMirrorUrls,
            Models: models);
        return new VoiceModelManifestValidationResult(true, manifest, errors);
    }

    /// <summary>
    /// Parses and validates manifest JSON, throwing <see cref="VoiceModelManifestValidationException"/> on any violation.
    /// </summary>
    public static VoiceModelManifest ParseAndValidate(string? json)
    {
        VoiceModelManifestValidationResult result = Validate(json);
        if (!result.IsValid || result.Manifest is null)
        {
            throw new VoiceModelManifestValidationException(result.Errors);
        }

        return result.Manifest;
    }

    private static VoiceModelEntry? ValidateModelEntry(
        JsonElement modelEl,
        string basePath,
        HashSet<string> seenIds,
        List<VoiceModelManifestValidationError> errors)
    {
        if (modelEl.ValueKind != JsonValueKind.Object)
        {
            errors.Add(new VoiceModelManifestValidationError(basePath, "Model entry must be a JSON object."));
            return null;
        }

        int initialErrorCount = errors.Count;
        Dictionary<string, JsonElement> props = ReadObjectCheckingDuplicatesAndUnknowns(
            modelEl,
            basePath,
            ModelAllowedProperties,
            ModelRequiredProperties,
            errors);

        string id = string.Empty;
        if (props.TryGetValue("id", out JsonElement idEl))
        {
            string? rawId = idEl.ValueKind == JsonValueKind.String ? idEl.GetString() : null;
            if (!IsValidModelId(rawId))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/id", "Model id must be a 3..96 char lowercase slug without path separators or '..'."));
            }
            else if (!seenIds.Add(rawId!))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/id", $"Duplicate model id '{rawId}'."));
            }
            else
            {
                id = rawId!;
            }
        }

        string displayName = ValidateBoundedString(props, "display_name", $"{basePath}/display_name", 1, MaxDisplayNameLength, errors);

        string family = string.Empty;
        if (props.TryGetValue("family", out JsonElement familyEl))
        {
            string? rawFamily = familyEl.ValueKind == JsonValueKind.String ? familyEl.GetString() : null;
            if (!IsValidFamily(rawFamily))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/family", "family must be a 2..64 char lowercase slug."));
            }
            else
            {
                family = rawFamily!;
            }
        }

        VoiceModelTier tier = default;
        if (props.TryGetValue("tier", out JsonElement tierEl))
        {
            string? rawTier = tierEl.ValueKind == JsonValueKind.String ? tierEl.GetString() : null;
            if (!VoiceEnhancementTierExtensions.TryParseModelTier(rawTier, out tier))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/tier", "tier must be a canonical ADR 0006 model tier."));
            }
        }

        VoiceModelRuntime runtime = default;
        if (props.TryGetValue("runtime", out JsonElement runtimeEl))
        {
            string? rawRuntime = runtimeEl.ValueKind == JsonValueKind.String ? runtimeEl.GetString() : null;
            if (!VoiceEnhancementTierExtensions.TryParseModelRuntime(rawRuntime, out runtime))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/runtime", "runtime must be one of: builtin, tract, onnx_runtime, rnnoise."));
            }
        }

        VoiceModelFormat format = default;
        if (props.TryGetValue("format", out JsonElement formatEl))
        {
            string? rawFormat = formatEl.ValueKind == JsonValueKind.String ? formatEl.GetString() : null;
            if (!VoiceEnhancementTierExtensions.TryParseModelFormat(rawFormat, out format))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/format", "format must be one of: builtin, tar_gz, onnx, raw_weights."));
            }
        }

        string license = ValidateBoundedString(props, "license", $"{basePath}/license", 1, MaxLicenseLength, errors);

        long sizeBytes = 0;
        if (props.TryGetValue("size_bytes", out JsonElement sizeEl))
        {
            if (!TryGetStrictInt64(sizeEl, out sizeBytes) || sizeBytes < 0 || sizeBytes > MaxModelSizeBytes)
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/size_bytes", $"size_bytes must be an integer between 0 and {MaxModelSizeBytes}."));
            }
        }

        string checksumAlgorithm = string.Empty;
        if (props.TryGetValue("checksum_algorithm", out JsonElement algEl))
        {
            string? rawAlg = algEl.ValueKind == JsonValueKind.String ? algEl.GetString() : null;
            if (!string.Equals(rawAlg, "sha256", StringComparison.Ordinal))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/checksum_algorithm", "checksum_algorithm must be 'sha256'."));
            }
            else
            {
                checksumAlgorithm = rawAlg!;
            }
        }

        string sha256 = string.Empty;
        if (props.TryGetValue("sha256", out JsonElement shaEl))
        {
            string? rawSha = shaEl.ValueKind == JsonValueKind.String ? shaEl.GetString() : null;
            if (!IsValidSha256(rawSha))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/sha256", "sha256 must be an exact 64-character lowercase hexadecimal digest."));
            }
            else
            {
                sha256 = rawSha!;
            }
        }

        List<string> mirrorUrls = [];
        if (props.TryGetValue("mirror_urls", out JsonElement mirrorsEl))
        {
            mirrorUrls = ValidateMirrorUrlArray(mirrorsEl, $"{basePath}/mirror_urls", MaxModelMirrorUrls, errors);
        }

        int sampleRateHz = 0;
        if (props.TryGetValue("sample_rate_hz", out JsonElement srEl))
        {
            if (!TryGetStrictInt64(srEl, out long rawSr) || rawSr != ExpectedSampleRateHz)
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/sample_rate_hz", $"sample_rate_hz must be integer {ExpectedSampleRateHz}."));
            }
            else
            {
                sampleRateHz = (int)rawSr;
            }
        }

        int hopSamples = 0;
        if (props.TryGetValue("hop_samples", out JsonElement hopEl))
        {
            if (!TryGetStrictInt64(hopEl, out long rawHop) || rawHop < 1 || rawHop > MaxHopSamples)
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/hop_samples", $"hop_samples must be an integer between 1 and {MaxHopSamples}."));
            }
            else
            {
                hopSamples = (int)rawHop;
            }
        }

        int lookaheadSamples = 0;
        if (props.TryGetValue("lookahead_samples", out JsonElement lookEl))
        {
            if (!TryGetStrictInt64(lookEl, out long rawLook) || rawLook < 0 || rawLook > MaxLookaheadSamples)
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/lookahead_samples", $"lookahead_samples must be an integer between 0 and {MaxLookaheadSamples}."));
            }
            else
            {
                lookaheadSamples = (int)rawLook;
            }
        }

        string minClientVersion = string.Empty;
        if (props.TryGetValue("min_client_version", out JsonElement verEl))
        {
            string? rawVer = verEl.ValueKind == JsonValueKind.String ? verEl.GetString() : null;
            if (!IsValidSemver(rawVer))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/min_client_version", "min_client_version must be a valid SemVer 2.0.0 string."));
            }
            else
            {
                minClientVersion = rawVer!;
            }
        }

        VoiceModelCapabilities? capabilities = null;
        if (props.TryGetValue("capabilities", out JsonElement capsEl))
        {
            capabilities = ValidateCapabilities(capsEl, $"{basePath}/capabilities", errors);
        }

        bool deprecated = false;
        if (props.TryGetValue("deprecated", out JsonElement depEl))
        {
            if (!TryGetBool(depEl, out deprecated))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/deprecated", "deprecated must be a boolean."));
            }
        }

        string? notes = null;
        if (props.TryGetValue("notes", out JsonElement notesEl))
        {
            if (notesEl.ValueKind != JsonValueKind.String)
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/notes", "notes must be a string."));
            }
            else
            {
                string rawNotes = notesEl.GetString()!;
                if (rawNotes.Length > MaxNotesLength)
                {
                    errors.Add(new VoiceModelManifestValidationError($"{basePath}/notes", $"notes must not exceed {MaxNotesLength} characters."));
                }
                else
                {
                    notes = rawNotes;
                }
            }
        }

        if (errors.Count > initialErrorCount || capabilities is null)
        {
            return null;
        }

        return new VoiceModelEntry(
            Id: id,
            DisplayName: displayName,
            Family: family,
            Tier: tier,
            Runtime: runtime,
            Format: format,
            License: license,
            SizeBytes: sizeBytes,
            ChecksumAlgorithm: checksumAlgorithm,
            Sha256: sha256,
            MirrorUrls: mirrorUrls,
            SampleRateHz: sampleRateHz,
            HopSamples: hopSamples,
            LookaheadSamples: lookaheadSamples,
            MinClientVersion: minClientVersion,
            Capabilities: capabilities,
            Deprecated: deprecated,
            Notes: notes);
    }

    private static VoiceModelCapabilities? ValidateCapabilities(
        JsonElement capsEl,
        string basePath,
        List<VoiceModelManifestValidationError> errors)
    {
        if (capsEl.ValueKind != JsonValueKind.Object)
        {
            errors.Add(new VoiceModelManifestValidationError(basePath, "capabilities must be a JSON object."));
            return null;
        }

        int initialErrorCount = errors.Count;
        Dictionary<string, JsonElement> props = ReadObjectCheckingDuplicatesAndUnknowns(
            capsEl,
            basePath,
            CapabilitiesAllowedProperties,
            CapabilitiesRequiredProperties,
            errors);

        bool reqFarEnd = ReadRequiredBool(props, "requires_far_end_ref", $"{basePath}/requires_far_end_ref", errors);
        bool reqVoiceprint = ReadRequiredBool(props, "requires_voiceprint", $"{basePath}/requires_voiceprint", errors);
        bool emitsProb = ReadRequiredBool(props, "emits_target_prob", $"{basePath}/emits_target_prob", errors);
        bool supportsStreaming = ReadOptionalBool(props, "supports_streaming", $"{basePath}/supports_streaming", true, errors);
        bool reqResample = ReadOptionalBool(props, "requires_resampling_adapter", $"{basePath}/requires_resampling_adapter", false, errors);
        bool localOnly = ReadOptionalBool(props, "local_only", $"{basePath}/local_only", true, errors);
        bool bundledBuiltin = ReadOptionalBool(props, "bundled_builtin", $"{basePath}/bundled_builtin", false, errors);

        if (errors.Count > initialErrorCount)
        {
            return null;
        }

        return new VoiceModelCapabilities(
            RequiresFarEndRef: reqFarEnd,
            RequiresVoiceprint: reqVoiceprint,
            EmitsTargetProb: emitsProb,
            SupportsStreaming: supportsStreaming,
            RequiresResamplingAdapter: reqResample,
            LocalOnly: localOnly,
            BundledBuiltin: bundledBuiltin);
    }

    private static List<string> ValidateMirrorUrlArray(
        JsonElement arrayEl,
        string path,
        int maxItems,
        List<VoiceModelManifestValidationError> errors)
    {
        var urls = new List<string>();
        if (arrayEl.ValueKind != JsonValueKind.Array)
        {
            errors.Add(new VoiceModelManifestValidationError(path, "Must be an array of HTTPS mirror URLs."));
            return urls;
        }

        int count = arrayEl.GetArrayLength();
        if (count < 1 || count > maxItems)
        {
            errors.Add(new VoiceModelManifestValidationError(path, $"Must contain between 1 and {maxItems} HTTPS mirror URLs."));
        }

        var seen = new HashSet<string>(StringComparer.Ordinal);
        int index = 0;
        foreach (JsonElement item in arrayEl.EnumerateArray())
        {
            string itemPath = $"{path}/{index}";
            if (item.ValueKind != JsonValueKind.String)
            {
                errors.Add(new VoiceModelManifestValidationError(itemPath, "Mirror URL must be a string."));
            }
            else
            {
                string rawUrl = item.GetString()!;
                if (!IsValidHttpsMirrorUrl(rawUrl))
                {
                    string safePreview = VoiceAiRedaction.RedactUrl(rawUrl);
                    errors.Add(new VoiceModelManifestValidationError(
                        itemPath,
                        $"Mirror URL '{safePreview}' must be an absolute HTTPS URL without userinfo and with port in 1..65535."));
                }
                else if (!seen.Add(rawUrl))
                {
                    errors.Add(new VoiceModelManifestValidationError(itemPath, "Duplicate mirror URL is not allowed."));
                }
                else
                {
                    urls.Add(rawUrl);
                }
            }

            index++;
        }

        return urls;
    }

    private static Dictionary<string, JsonElement> ReadObjectCheckingDuplicatesAndUnknowns(
        JsonElement obj,
        string basePath,
        HashSet<string> allowedProperties,
        string[] requiredProperties,
        List<VoiceModelManifestValidationError> errors)
    {
        var map = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (JsonProperty prop in obj.EnumerateObject())
        {
            string propPath = $"{basePath}/{prop.Name}";
            if (!map.TryAdd(prop.Name, prop.Value))
            {
                errors.Add(new VoiceModelManifestValidationError(propPath, $"Duplicate property '{prop.Name}'."));
                continue;
            }

            if (!allowedProperties.Contains(prop.Name))
            {
                errors.Add(new VoiceModelManifestValidationError(propPath, $"Unknown property '{prop.Name}' is not allowed."));
            }
        }

        for (int i = 0; i < requiredProperties.Length; i++)
        {
            string req = requiredProperties[i];
            if (!map.ContainsKey(req))
            {
                errors.Add(new VoiceModelManifestValidationError($"{basePath}/{req}", $"Missing required property '{req}'."));
            }
        }

        return map;
    }

    private static string ValidateBoundedString(
        Dictionary<string, JsonElement> props,
        string name,
        string path,
        int minLength,
        int maxLength,
        List<VoiceModelManifestValidationError> errors)
    {
        if (!props.TryGetValue(name, out JsonElement el))
        {
            return string.Empty;
        }

        if (el.ValueKind != JsonValueKind.String)
        {
            errors.Add(new VoiceModelManifestValidationError(path, $"{name} must be a string."));
            return string.Empty;
        }

        string value = el.GetString()!;
        if (value.Length < minLength || value.Length > maxLength)
        {
            errors.Add(new VoiceModelManifestValidationError(path, $"{name} length must be between {minLength} and {maxLength}."));
            return string.Empty;
        }

        return value;
    }

    private static bool ReadRequiredBool(
        Dictionary<string, JsonElement> props,
        string name,
        string path,
        List<VoiceModelManifestValidationError> errors)
    {
        if (!props.TryGetValue(name, out JsonElement el))
        {
            return false;
        }

        if (!TryGetBool(el, out bool value))
        {
            errors.Add(new VoiceModelManifestValidationError(path, $"{name} must be a boolean."));
            return false;
        }

        return value;
    }

    private static bool ReadOptionalBool(
        Dictionary<string, JsonElement> props,
        string name,
        string path,
        bool defaultValue,
        List<VoiceModelManifestValidationError> errors)
    {
        if (!props.TryGetValue(name, out JsonElement el))
        {
            return defaultValue;
        }

        if (!TryGetBool(el, out bool value))
        {
            errors.Add(new VoiceModelManifestValidationError(path, $"{name} must be a boolean."));
            return defaultValue;
        }

        return value;
    }

    private static bool TryGetBool(JsonElement el, out bool value)
    {
        if (el.ValueKind == JsonValueKind.True)
        {
            value = true;
            return true;
        }

        if (el.ValueKind == JsonValueKind.False)
        {
            value = false;
            return true;
        }

        value = false;
        return false;
    }

    private static bool TryGetStrictInt64(JsonElement el, out long value)
    {
        if (el.ValueKind != JsonValueKind.Number)
        {
            value = 0;
            return false;
        }

        return el.TryGetInt64(out value);
    }
}
