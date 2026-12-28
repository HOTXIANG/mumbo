using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Mumbo.Core.VoiceAi;

/// <summary>
/// Five canonical client-facing voice enhancement tiers defined by ADR 0006.
/// All tiers execute strictly on-device with OSS self-hosted LiveKit (<see cref="VoiceEnhancementTierExtensions.IsCloudOnly"/> is always <see langword="false"/>).
/// </summary>
public enum VoiceEnhancementTier
{
    Off = 0,
    Standard = 1,
    StudioAi = 2,
    VoiceLockBvc = 3,
    VoiceIsolationProTse = 4,
}

/// <summary>
/// Background Voice Cancellation (BVC) processing level associated with an enhancement tier.
/// </summary>
public enum VoiceAiBvcLevel
{
    None = 0,
    L1 = 1,
    L2a = 2,
    L2b = 3,
}

/// <summary>
/// Canonical model catalog tiers from <c>protocol/voice-models.schema.json</c>.
/// </summary>
public enum VoiceModelTier
{
    FallbackBuiltin = 0,
    Standard = 1,
    LowLatency = 2,
    BvcL1 = 3,
    BvcL2a = 4,
    BvcL2bTse = 5,
    NeuralAes = 6,
}

/// <summary>
/// Execution runtime enum matching <c>protocol/voice-models.schema.json</c>.
/// </summary>
public enum VoiceModelRuntime
{
    Builtin = 0,
    Tract = 1,
    OnnxRuntime = 2,
    Rnnoise = 3,
}

/// <summary>
/// Packaging format enum matching <c>protocol/voice-models.schema.json</c>.
/// </summary>
public enum VoiceModelFormat
{
    Builtin = 0,
    TarGz = 1,
    Onnx = 2,
    RawWeights = 3,
}

/// <summary>
/// Download lifecycle state for an on-demand local voice model artifact.
/// </summary>
public enum VoiceModelDownloadPhase
{
    NotInstalled = 0,
    Queued = 1,
    Downloading = 2,
    Verifying = 3,
    Installed = 4,
    Failed = 5,
    Cancelled = 6,
}

/// <summary>
/// Local-only voiceprint enrollment lifecycle state.
/// </summary>
public enum VoiceprintEnrollmentPhase
{
    NotEnrolled = 0,
    Capturing = 1,
    Finalizing = 2,
    Enrolled = 3,
    Failed = 4,
    Cancelled = 5,
}

/// <summary>
/// Reason why the active runtime tier differs from the user's requested tier.
/// </summary>
public enum VoiceAiFallbackReason
{
    None = 0,
    HiResMusicBypass = 1,
    RtfBudgetExceeded = 2,
    ModelMissingOrCorrupt = 3,
    VoiceprintNotEnrolled = 4,
    RuntimeError = 5,
}

/// <summary>
/// Canonical model identifiers specified by ADR 0006.
/// </summary>
public static class VoiceModelIds
{
    public const string RnnoiseBuiltinV1 = "rnnoise.builtin.v1";
    public const string DeepFilterNet3Standard48k = "deepfilternet3.standard.48k";
    public const string DeepFilterNet3LowLatency48k = "deepfilternet3.ll.48k";
    public const string SileroVadV5 = "silero.vad.v5";
    public const string BvcSpeakerCampplusV1 = "bvc.speaker.campplus.v1";
    public const string BvcTseStreamingV1 = "bvc.tse.streaming.v1";
    public const string NeuralAesResidualV1 = "neural.aes.residual.v1";
}

/// <summary>
/// Privacy and redaction helpers ensuring URL query tokens, URL userinfo,
/// and absolute local filesystem paths never leak into exceptions, logs, or diagnostics.
/// </summary>
public static partial class VoiceAiRedaction
{
    private const string RedactedPlaceholder = "[REDACTED]";

    [GeneratedRegex(@"[a-z][a-z0-9+.-]*://[^\s'""<>]+", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex UrlRegex();

    [GeneratedRegex(@"(?:[A-Za-z]:\\|\\\\)[^\s'""<>|,;)]+", RegexOptions.CultureInvariant)]
    private static partial Regex WindowsPathRegex();

    [GeneratedRegex(@"(?<!\w)/(?:Users|home|tmp|var|etc|opt|mnt|media|root|private)/[^\s'""<>|,;)]+", RegexOptions.CultureInvariant)]
    private static partial Regex UnixPathRegex();

    /// <summary>
    /// Strips userinfo, query parameters, and fragments from a URL string so tokens/secrets are never echoed.
    /// </summary>
    public static string RedactUrl(string? url)
    {
        if (string.IsNullOrWhiteSpace(url))
        {
            return string.Empty;
        }

        string trimmed = url.Trim();
        int schemeEnd = trimmed.IndexOf("://", StringComparison.Ordinal);
        if (schemeEnd < 0)
        {
            return RedactedPlaceholder;
        }

        string scheme = trimmed[..(schemeEnd + 3)];
        string rest = trimmed[(schemeEnd + 3)..];

        int pathStart = rest.IndexOfAny(['/', '?', '#']);
        string authority = pathStart >= 0 ? rest[..pathStart] : rest;
        string suffix = pathStart >= 0 ? rest[pathStart..] : string.Empty;

        int atIndex = authority.LastIndexOf('@');
        string safeAuthority = atIndex >= 0
            ? $"{RedactedPlaceholder}@{authority[(atIndex + 1)..]}"
            : authority;

        int queryOrFrag = suffix.IndexOfAny(['?', '#']);
        string safePath = queryOrFrag >= 0
            ? suffix[..queryOrFrag] + (suffix[queryOrFrag] == '?' ? $"?{RedactedPlaceholder}" : $"#{RedactedPlaceholder}")
            : suffix;

        return $"{scheme}{safeAuthority}{safePath}";
    }

    /// <summary>
    /// Sanitizes free-form diagnostic or error messages by redacting embedded URLs'
    /// userinfo/query tokens and absolute local filesystem paths.
    /// </summary>
    public static string SanitizeMessage(string? message)
    {
        if (string.IsNullOrWhiteSpace(message))
        {
            return string.Empty;
        }

        string sanitized = UrlRegex().Replace(message, match => RedactUrl(match.Value));
        sanitized = WindowsPathRegex().Replace(sanitized, RedactedPlaceholder);
        sanitized = UnixPathRegex().Replace(sanitized, RedactedPlaceholder);
        return sanitized;
    }
}

/// <summary>
/// Metadata and wire-mapping extensions for <see cref="VoiceEnhancementTier"/> and model enums.
/// </summary>
public static class VoiceEnhancementTierExtensions
{
    public static IReadOnlyList<VoiceEnhancementTier> AllTiers { get; } =
    [
        VoiceEnhancementTier.Off,
        VoiceEnhancementTier.Standard,
        VoiceEnhancementTier.StudioAi,
        VoiceEnhancementTier.VoiceLockBvc,
        VoiceEnhancementTier.VoiceIsolationProTse,
    ];

    /// <summary>
    /// All Mumbo neural 3A / BVC tiers execute strictly on-device with zero LiveKit Cloud dependency.
    /// </summary>
    public static bool IsCloudOnly(this VoiceEnhancementTier _) => false;

    public static string ToWireName(this VoiceEnhancementTier tier) => tier switch
    {
        VoiceEnhancementTier.Off => "off",
        VoiceEnhancementTier.Standard => "standard",
        VoiceEnhancementTier.StudioAi => "studio_ai",
        VoiceEnhancementTier.VoiceLockBvc => "voice_lock_bvc",
        VoiceEnhancementTier.VoiceIsolationProTse => "voice_isolation_pro_tse",
        _ => "standard",
    };

    public static bool TryParseWireName(string? value, out VoiceEnhancementTier tier)
    {
        switch (value?.Trim())
        {
            case "off":
                tier = VoiceEnhancementTier.Off;
                return true;
            case "standard":
                tier = VoiceEnhancementTier.Standard;
                return true;
            case "studio_ai":
                tier = VoiceEnhancementTier.StudioAi;
                return true;
            case "voice_lock_bvc":
                tier = VoiceEnhancementTier.VoiceLockBvc;
                return true;
            case "voice_isolation_pro_tse":
                tier = VoiceEnhancementTier.VoiceIsolationProTse;
                return true;
            default:
                tier = VoiceEnhancementTier.Standard;
                return false;
        }
    }

    public static VoiceEnhancementTier ParseWireNameOrDefault(string? value, VoiceEnhancementTier fallback = VoiceEnhancementTier.Standard) =>
        TryParseWireName(value, out VoiceEnhancementTier parsed) ? parsed : fallback;

    public static string DisplayName(this VoiceEnhancementTier tier) => tier switch
    {
        VoiceEnhancementTier.Off => "Off (Bypass)",
        VoiceEnhancementTier.Standard => "Standard (AEC + RNNoise)",
        VoiceEnhancementTier.StudioAi => "Studio AI (DeepFilterNet3)",
        VoiceEnhancementTier.VoiceLockBvc => "Voice Lock BVC (L2a)",
        VoiceEnhancementTier.VoiceIsolationProTse => "Voice Isolation Pro TSE (L2b)",
        _ => "Standard (AEC + RNNoise)",
    };

    public static VoiceAiBvcLevel GetBvcLevel(this VoiceEnhancementTier tier) => tier switch
    {
        VoiceEnhancementTier.StudioAi => VoiceAiBvcLevel.L1,
        VoiceEnhancementTier.VoiceLockBvc => VoiceAiBvcLevel.L2a,
        VoiceEnhancementTier.VoiceIsolationProTse => VoiceAiBvcLevel.L2b,
        _ => VoiceAiBvcLevel.None,
    };

    public static bool UsesLinearAec(this VoiceEnhancementTier tier) => tier != VoiceEnhancementTier.Off;

    /// <summary>
    /// Built-in WebRTC NS is enabled only on <see cref="VoiceEnhancementTier.Standard"/> and disabled
    /// whenever neural NS is active to avoid double-suppression artifacts (ADR 0006 §3).
    /// </summary>
    public static bool UsesBuiltInWebRtcNs(this VoiceEnhancementTier tier) => tier == VoiceEnhancementTier.Standard;

    public static bool UsesPostVadAgc(this VoiceEnhancementTier tier) => tier != VoiceEnhancementTier.Off;

    public static bool RequiresVoiceprint(this VoiceEnhancementTier tier) =>
        tier is VoiceEnhancementTier.VoiceLockBvc or VoiceEnhancementTier.VoiceIsolationProTse;

    public static IReadOnlyList<string> RequiredModelIds(this VoiceEnhancementTier tier) => tier switch
    {
        VoiceEnhancementTier.Off => [],
        VoiceEnhancementTier.Standard => [VoiceModelIds.RnnoiseBuiltinV1],
        VoiceEnhancementTier.StudioAi => [VoiceModelIds.DeepFilterNet3Standard48k],
        VoiceEnhancementTier.VoiceLockBvc => [VoiceModelIds.DeepFilterNet3Standard48k, VoiceModelIds.BvcSpeakerCampplusV1],
        VoiceEnhancementTier.VoiceIsolationProTse => [VoiceModelIds.DeepFilterNet3Standard48k, VoiceModelIds.BvcTseStreamingV1],
        _ => [VoiceModelIds.RnnoiseBuiltinV1],
    };

    public static IReadOnlyList<string> OptionalModelIds(this VoiceEnhancementTier tier) => tier switch
    {
        VoiceEnhancementTier.StudioAi => [VoiceModelIds.SileroVadV5],
        VoiceEnhancementTier.VoiceLockBvc => [VoiceModelIds.SileroVadV5],
        VoiceEnhancementTier.VoiceIsolationProTse => [VoiceModelIds.NeuralAesResidualV1],
        _ => [],
    };

    /// <summary>
    /// Next lower fallback tier along the ADR 0006 watchdog ladder:
    /// L2b TSE -> L2a Voiceprint -> Studio AI -> Standard -> Off.
    /// </summary>
    public static VoiceEnhancementTier DowngradeTarget(this VoiceEnhancementTier tier) => tier switch
    {
        VoiceEnhancementTier.VoiceIsolationProTse => VoiceEnhancementTier.VoiceLockBvc,
        VoiceEnhancementTier.VoiceLockBvc => VoiceEnhancementTier.StudioAi,
        VoiceEnhancementTier.StudioAi => VoiceEnhancementTier.Standard,
        VoiceEnhancementTier.Standard => VoiceEnhancementTier.Off,
        _ => VoiceEnhancementTier.Off,
    };

    public static VoiceEnhancementTier EffectiveTierForMode(this VoiceEnhancementTier requested, bool hiResOrMusicMode) =>
        hiResOrMusicMode ? VoiceEnhancementTier.Off : requested;

    public static string ToWireName(this VoiceModelTier tier) => tier switch
    {
        VoiceModelTier.FallbackBuiltin => "fallback_builtin",
        VoiceModelTier.Standard => "standard",
        VoiceModelTier.LowLatency => "low_latency",
        VoiceModelTier.BvcL1 => "bvc_l1",
        VoiceModelTier.BvcL2a => "bvc_l2a",
        VoiceModelTier.BvcL2bTse => "bvc_l2b_tse",
        VoiceModelTier.NeuralAes => "neural_aes",
        _ => "standard",
    };

    public static bool TryParseModelTier(string? value, out VoiceModelTier tier)
    {
        switch (value)
        {
            case "fallback_builtin": tier = VoiceModelTier.FallbackBuiltin; return true;
            case "standard": tier = VoiceModelTier.Standard; return true;
            case "low_latency": tier = VoiceModelTier.LowLatency; return true;
            case "bvc_l1": tier = VoiceModelTier.BvcL1; return true;
            case "bvc_l2a": tier = VoiceModelTier.BvcL2a; return true;
            case "bvc_l2b_tse": tier = VoiceModelTier.BvcL2bTse; return true;
            case "neural_aes": tier = VoiceModelTier.NeuralAes; return true;
            default: tier = VoiceModelTier.Standard; return false;
        }
    }

    public static string ToWireName(this VoiceModelRuntime runtime) => runtime switch
    {
        VoiceModelRuntime.Builtin => "builtin",
        VoiceModelRuntime.Tract => "tract",
        VoiceModelRuntime.OnnxRuntime => "onnx_runtime",
        VoiceModelRuntime.Rnnoise => "rnnoise",
        _ => "builtin",
    };

    public static bool TryParseModelRuntime(string? value, out VoiceModelRuntime runtime)
    {
        switch (value)
        {
            case "builtin": runtime = VoiceModelRuntime.Builtin; return true;
            case "tract": runtime = VoiceModelRuntime.Tract; return true;
            case "onnx_runtime": runtime = VoiceModelRuntime.OnnxRuntime; return true;
            case "rnnoise": runtime = VoiceModelRuntime.Rnnoise; return true;
            default: runtime = VoiceModelRuntime.Builtin; return false;
        }
    }

    public static string ToWireName(this VoiceModelFormat format) => format switch
    {
        VoiceModelFormat.Builtin => "builtin",
        VoiceModelFormat.TarGz => "tar_gz",
        VoiceModelFormat.Onnx => "onnx",
        VoiceModelFormat.RawWeights => "raw_weights",
        _ => "builtin",
    };

    public static bool TryParseModelFormat(string? value, out VoiceModelFormat format)
    {
        switch (value)
        {
            case "builtin": format = VoiceModelFormat.Builtin; return true;
            case "tar_gz": format = VoiceModelFormat.TarGz; return true;
            case "onnx": format = VoiceModelFormat.Onnx; return true;
            case "raw_weights": format = VoiceModelFormat.RawWeights; return true;
            default: format = VoiceModelFormat.Builtin; return false;
        }
    }
}

/// <summary>
/// Model capability flags matching <c>$defs/modelCapabilities</c> in <c>protocol/voice-models.schema.json</c>.
/// </summary>
public sealed record VoiceModelCapabilities(
    [property: JsonPropertyName("requires_far_end_ref")] bool RequiresFarEndRef,
    [property: JsonPropertyName("requires_voiceprint")] bool RequiresVoiceprint,
    [property: JsonPropertyName("emits_target_prob")] bool EmitsTargetProb,
    [property: JsonPropertyName("supports_streaming")] bool SupportsStreaming = true,
    [property: JsonPropertyName("requires_resampling_adapter")] bool RequiresResamplingAdapter = false,
    [property: JsonPropertyName("local_only")] bool LocalOnly = true,
    [property: JsonPropertyName("bundled_builtin")] bool BundledBuiltin = false);

/// <summary>
/// Validated model catalog entry matching <c>$defs/voiceModelEntry</c> in <c>protocol/voice-models.schema.json</c>.
/// </summary>
public sealed record VoiceModelEntry(
    string Id,
    string DisplayName,
    string Family,
    VoiceModelTier Tier,
    VoiceModelRuntime Runtime,
    VoiceModelFormat Format,
    string License,
    long SizeBytes,
    string ChecksumAlgorithm,
    string Sha256,
    IReadOnlyList<string> MirrorUrls,
    int SampleRateHz,
    int HopSamples,
    int LookaheadSamples,
    string MinClientVersion,
    VoiceModelCapabilities Capabilities,
    bool Deprecated = false,
    string? Notes = null)
{
    public override string ToString() =>
        $"VoiceModelEntry(Id={Id}, Tier={Tier.ToWireName()}, Runtime={Runtime.ToWireName()}, SizeBytes={SizeBytes}, Mirrors=[{string.Join(", ", MirrorUrls.Select(VoiceAiRedaction.RedactUrl))}])";
}

/// <summary>
/// Validated voice model distribution manifest (schema v1).
/// </summary>
public sealed record VoiceModelManifest(
    int SchemaVersion,
    DateTimeOffset GeneratedAt,
    IReadOnlyList<string> DefaultMirrorUrls,
    IReadOnlyList<VoiceModelEntry> Models)
{
    public VoiceModelEntry? FindById(string? modelId)
    {
        if (string.IsNullOrEmpty(modelId))
        {
            return null;
        }

        for (int i = 0; i < Models.Count; i++)
        {
            if (string.Equals(Models[i].Id, modelId, StringComparison.Ordinal))
            {
                return Models[i];
            }
        }

        return null;
    }

    public override string ToString() =>
        $"VoiceModelManifest(SchemaVersion={SchemaVersion}, GeneratedAt={GeneratedAt:O}, ModelCount={Models.Count}, DefaultMirrors=[{string.Join(", ", DefaultMirrorUrls.Select(VoiceAiRedaction.RedactUrl))}])";
}

/// <summary>
/// Download/verification status snapshot for a single model artifact.
/// Contains no raw mirror query tokens or absolute local filesystem paths.
/// </summary>
public sealed record VoiceModelDownloadState(
    string ModelId,
    VoiceModelDownloadPhase Phase,
    long BytesDownloaded = 0,
    long TotalBytes = 0,
    double Progress = 0.0,
    string? ErrorCode = null,
    string? ErrorMessage = null)
{
    public static VoiceModelDownloadState NotInstalled(string modelId, long totalBytes = 0) =>
        new(modelId, VoiceModelDownloadPhase.NotInstalled, 0, Math.Max(0, totalBytes), 0.0);

    public override string ToString() =>
        $"VoiceModelDownloadState(ModelId={ModelId}, Phase={Phase}, Progress={Math.Clamp(double.IsFinite(Progress) ? Progress : 0.0, 0.0, 1.0):P0}, ErrorCode={ErrorCode ?? "none"})";
}

/// <summary>
/// Strictly redacted voiceprint enrollment metadata (ADR 0006 §7).
/// Never stores or exposes embedding vectors, raw enrollment PCM, or local storage paths.
/// </summary>
public sealed record VoiceprintStatus(
    bool IsEnrolled,
    VoiceprintEnrollmentPhase Phase,
    DateTimeOffset? EnrolledAt = null,
    double CapturedDurationSeconds = 0.0,
    double MinDurationSeconds = VoiceprintStatus.DefaultMinDurationSeconds,
    double MaxDurationSeconds = VoiceprintStatus.DefaultMaxDurationSeconds,
    float? LastSnrDb = null,
    bool WasClipped = false,
    string? ErrorCode = null,
    string? ErrorMessage = null)
{
    public const double DefaultMinDurationSeconds = 5.0;
    public const double DefaultMaxDurationSeconds = 10.0;

    public static VoiceprintStatus Empty { get; } = new(
        IsEnrolled: false,
        Phase: VoiceprintEnrollmentPhase.NotEnrolled);

    public override string ToString() =>
        $"VoiceprintStatus(IsEnrolled={IsEnrolled}, Phase={Phase}, CapturedDurationSeconds={CapturedDurationSeconds:F2}, WasClipped={WasClipped}, ErrorCode={ErrorCode ?? "none"})";
}

/// <summary>
/// Non-blocking degradation banner descriptor emitted on Hi-Res bypass, RTF downgrade, or missing prerequisites.
/// </summary>
public sealed record VoiceAiDegradationBanner(
    VoiceEnhancementTier RequestedTier,
    VoiceEnhancementTier ActiveTier,
    VoiceAiFallbackReason Reason,
    string Message,
    bool CanRetry,
    DateTimeOffset OccurredAt)
{
    public override string ToString() =>
        $"VoiceAiDegradationBanner(Requested={RequestedTier.ToWireName()}, Active={ActiveTier.ToWireName()}, Reason={Reason}, CanRetry={CanRetry})";
}

/// <summary>
/// Snapshot reported by <c>mumbo_voice_noise_suppression_status_json</c> (Issue #690).
/// Reports RNNoise as active strictly when RNNoise is actually processing microphone frames.
/// </summary>
public sealed record NoiseSuppressionStatusSnapshot(
    [property: JsonPropertyName("active_backend")] string ActiveBackend,
    [property: JsonPropertyName("bypass_reason")] string BypassReason,
    [property: JsonPropertyName("rtf_ema")] float RtfEma = 0f,
    [property: JsonPropertyName("frames_processed")] ulong FramesProcessed = 0,
    [property: JsonPropertyName("sample_rate_hz")] uint SampleRateHz = 0)
{
    public static NoiseSuppressionStatusSnapshot Unavailable { get; } =
        new("unavailable", "unavailable");

    /// <summary>True strictly when RNNoise is currently processing live microphone frames.</summary>
    [JsonIgnore]
    public bool IsRnnoiseActive =>
        string.Equals(ActiveBackend, "rnnoise", StringComparison.OrdinalIgnoreCase);

    /// <summary>Human-readable label describing the active suppressor or fallback/bypass reason.</summary>
    public string DescribeForUi()
    {
        if (IsRnnoiseActive)
        {
            return "RNNoise Active";
        }

        string backend = ActiveBackend?.Trim().ToLowerInvariant() ?? "none";
        string reason = BypassReason?.Trim().ToLowerInvariant() ?? "unavailable";

        if (backend == "webrtc")
        {
            return reason switch
            {
                "cpu_budget_exceeded" => "WebRTC Fallback (CPU Budget)",
                "unsupported_format" => "WebRTC Fallback (Non-48 kHz)",
                "not_included" => "WebRTC Fallback (Not Bundled)",
                "runtime_error" => "WebRTC Fallback (Error)",
                _ => "WebRTC Fallback",
            };
        }

        return reason switch
        {
            "music_mode" => "Bypassed (Hi-Res)",
            "disabled" => "Disabled",
            "not_capturing" => "Standby",
            "not_included" => "Not Bundled",
            "unsupported_format" => "Unsupported Format",
            "cpu_budget_exceeded" => "CPU Budget Exceeded",
            "runtime_error" => "Runtime Error",
            _ => "Unavailable",
        };
    }

    public override string ToString() =>
        $"NoiseSuppressionStatusSnapshot(ActiveBackend={ActiveBackend}, BypassReason={BypassReason}, RtfEma={RtfEma:F3}, Frames={FramesProcessed}, RateHz={SampleRateHz})";
}

/// <summary>
/// Telemetry snapshot from the voice AI worker backend (redacted metadata only).
/// </summary>
public sealed record VoiceAiTelemetrySnapshot(
    double RtfEma = 0.0,
    double LastRtf = 0.0,
    float TargetSpeechProbability = 0.0f,
    ulong DroppedFrames = 0);

/// <summary>
/// Complete redacted runtime snapshot suitable for UI bindings, diagnostics, and MCP responses.
/// </summary>
public sealed record VoiceAiRuntimeStatus(
    VoiceEnhancementTier RequestedTier,
    VoiceEnhancementTier ActiveTier,
    bool HiResBypassActive,
    bool LinearAecEnabled,
    bool BuiltInWebRtcNsEnabled,
    bool PostVadAgcEnabled,
    float TargetSpeechProbability,
    double RtfEma,
    VoiceAiFallbackReason FallbackReason,
    VoiceprintStatus Voiceprint,
    VoiceAiDegradationBanner? DegradationBanner,
    IReadOnlyList<string> ActiveModelIds)
{
    /// <summary>All Mumbo neural 3A / BVC tiers are strictly on-device OSS paths.</summary>
    public bool IsCloudOnly => false;

    /// <summary>Pre-VAD capture-side AGC is unconditionally disabled per ADR 0006 §2.</summary>
    public bool PreVadCaptureAgcEnabled => false;

    public override string ToString() =>
        $"VoiceAiRuntimeStatus(Requested={RequestedTier.ToWireName()}, Active={ActiveTier.ToWireName()}, IsCloudOnly=False, HiResBypass={HiResBypassActive}, RtfEma={RtfEma:F3}, Fallback={FallbackReason}, VoiceprintEnrolled={Voiceprint.IsEnrolled})";
}
