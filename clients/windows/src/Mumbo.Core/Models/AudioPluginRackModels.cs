using System.Globalization;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Mumbo.Core.Models;

/// <summary>
/// Built-in Audio DSP plugin types supported by the Windows Audio Plugin Rack.
/// </summary>
public enum AudioPluginKind
{
    NoiseGate = 0,
    ParametricEq = 1,
    Compressor = 2,
    Limiter = 3,
}

/// <summary>
/// Application color scheme / theme preference modes.
/// </summary>
public enum AppThemeMode
{
    System = 0,
    Light = 1,
    Dark = 2,
}

/// <summary>
/// Persistence abstraction for the Audio DSP Plugin Rack state and appearance/advanced preferences.
/// </summary>
public interface IAudioPluginRackStore
{
    AudioPluginRackState LoadRack();

    void SaveRack(AudioPluginRackState state);

    AudioAppearancePreferences LoadAppearance();

    void SaveAppearance(AudioAppearancePreferences preferences);
}

/// <summary>
/// Helpers for parsing, formatting, and mapping <see cref="AppThemeMode"/> values.
/// </summary>
public static class AppThemeModeExtensions
{
    public static AppThemeMode Parse(string? raw)
    {
        if (string.IsNullOrWhiteSpace(raw))
        {
            return AppThemeMode.System;
        }

        string normalized = raw.Trim().ToLowerInvariant();
        return normalized switch
        {
            "light" => AppThemeMode.Light,
            "dark" => AppThemeMode.Dark,
            "system" or "default" or "auto" => AppThemeMode.System,
            _ => AppThemeMode.System,
        };
    }

    public static string ToTag(this AppThemeMode mode) => mode switch
    {
        AppThemeMode.Light => "light",
        AppThemeMode.Dark => "dark",
        _ => "system",
    };

    public static string DisplayName(this AppThemeMode mode) => mode switch
    {
        AppThemeMode.Light => "Light",
        AppThemeMode.Dark => "Dark",
        _ => "System Default",
    };

    public static AppThemeMode Normalize(this AppThemeMode mode) =>
        Enum.IsDefined(mode) ? mode : AppThemeMode.System;
}

/// <summary>
/// Represents a single adjustable DSP parameter on an <see cref="AudioPluginSlot"/>.
/// </summary>
public sealed record AudioPluginParameter(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("unit")] string Unit,
    [property: JsonPropertyName("min_value")] double MinValue,
    [property: JsonPropertyName("max_value")] double MaxValue,
    [property: JsonPropertyName("default_value")] double DefaultValue,
    [property: JsonPropertyName("step")] double Step,
    [property: JsonPropertyName("value")] double Value)
{
    /// <summary>Clamps an arbitrary candidate value into this parameter's finite bounds.</summary>
    public double ClampValue(double raw)
    {
        (double safeMin, double safeMax) = SafeBounds(MinValue, MaxValue);
        double safeDefault = double.IsFinite(DefaultValue)
            ? Math.Clamp(DefaultValue, safeMin, safeMax)
            : safeMin;

        if (!double.IsFinite(raw))
        {
            return safeDefault;
        }

        return Math.Clamp(raw, safeMin, safeMax);
    }

    /// <summary>Returns a normalized copy with finite ordered bounds, positive step, and clamped values.</summary>
    public AudioPluginParameter Normalized()
    {
        (double safeMin, double safeMax) = SafeBounds(MinValue, MaxValue);
        double safeDefault = double.IsFinite(DefaultValue)
            ? Math.Clamp(DefaultValue, safeMin, safeMax)
            : safeMin;
        double safeValue = double.IsFinite(Value)
            ? Math.Clamp(Value, safeMin, safeMax)
            : safeDefault;
        double safeStep = double.IsFinite(Step) && Step > 0.0 ? Step : 0.1;
        string safeId = string.IsNullOrWhiteSpace(Id) ? "param" : Id.Trim();
        string safeName = string.IsNullOrWhiteSpace(Name) ? safeId : Name.Trim();
        string safeUnit = Unit?.Trim() ?? string.Empty;

        return this with
        {
            Id = safeId,
            Name = safeName,
            Unit = safeUnit,
            MinValue = safeMin,
            MaxValue = safeMax,
            DefaultValue = safeDefault,
            Step = safeStep,
            Value = safeValue,
        };
    }

    /// <summary>Formats the clamped parameter value with its unit using invariant culture.</summary>
    public string FormatValue()
    {
        double clamped = ClampValue(Value);
        string format = Step >= 1.0 ? "0" : "0.0";
        string number = clamped.ToString(format, CultureInfo.InvariantCulture);
        if (string.IsNullOrEmpty(Unit))
        {
            return number;
        }

        return Unit.StartsWith(":", StringComparison.Ordinal)
            ? $"{number}{Unit}"
            : $"{number} {Unit}";
    }

    private static (double Min, double Max) SafeBounds(double min, double max)
    {
        double safeMin = double.IsFinite(min) ? min : 0.0;
        double safeMax = double.IsFinite(max) ? max : safeMin;
        return safeMin <= safeMax ? (safeMin, safeMax) : (safeMax, safeMin);
    }
}

/// <summary>
/// Represents a single insert slot in the Audio DSP Plugin Rack.
/// </summary>
public sealed record AudioPluginSlot(
    [property: JsonPropertyName("id")] string Id,
    [property: JsonPropertyName("kind")] AudioPluginKind Kind,
    [property: JsonPropertyName("name")] string Name,
    [property: JsonPropertyName("bypassed")] bool Bypassed,
    [property: JsonPropertyName("stage_gain")] double StageGain,
    [property: JsonPropertyName("mix")] double Mix,
    [property: JsonPropertyName("parameters")] IReadOnlyList<AudioPluginParameter> Parameters)
{
    public const double MinStageGain = 0.0;
    public const double MaxStageGain = 2.0;
    public const double DefaultStageGain = 1.0;
    public const double MinMix = 0.0;
    public const double MaxMix = 1.0;
    public const double DefaultMix = 1.0;

    /// <summary>Clamps stage gain into [0.0, 2.0], falling back to 1.0 for non-finite inputs.</summary>
    public static double ClampStageGain(double value) =>
        double.IsFinite(value) ? Math.Clamp(value, MinStageGain, MaxStageGain) : DefaultStageGain;

    /// <summary>Clamps wet/dry mix into [0.0, 1.0], falling back to 1.0 for non-finite inputs.</summary>
    public static double ClampMix(double value) =>
        double.IsFinite(value) ? Math.Clamp(value, MinMix, MaxMix) : DefaultMix;

    /// <summary>Returns a copy with the specified parameter updated and clamped.</summary>
    public AudioPluginSlot WithParameterValue(string parameterId, double value)
    {
        if (string.IsNullOrWhiteSpace(parameterId))
        {
            return this;
        }

        var next = new List<AudioPluginParameter>(Parameters.Count);
        foreach (AudioPluginParameter param in Parameters)
        {
            if (string.Equals(param.Id, parameterId, StringComparison.OrdinalIgnoreCase))
            {
                next.Add(param with { Value = param.ClampValue(value) });
            }
            else
            {
                next.Add(param);
            }
        }

        return this with { Parameters = next };
    }

    /// <summary>Returns a copy with every parameter reset to its default value and unity stage gain/mix.</summary>
    public AudioPluginSlot ResetParametersToDefault()
    {
        IReadOnlyList<AudioPluginParameter> defaults = AudioPluginCatalog.CreateDefaultParameters(Kind);
        return this with
        {
            StageGain = DefaultStageGain,
            Mix = DefaultMix,
            Parameters = defaults,
        };
    }

    /// <summary>Returns a copy with the bypassed state set.</summary>
    public AudioPluginSlot WithBypassed(bool bypassed) => this with { Bypassed = bypassed };

    /// <summary>Returns a copy with stage gain clamped to valid bounds.</summary>
    public AudioPluginSlot WithStageGain(double stageGain) => this with { StageGain = ClampStageGain(stageGain) };

    /// <summary>Returns a copy with wet/dry mix clamped to valid bounds.</summary>
    public AudioPluginSlot WithMix(double mix) => this with { Mix = ClampMix(mix) };

    /// <summary>Returns a compact monospaced summary string of the slot's key parameters.</summary>
    public string FormatParameterSummary()
    {
        if (Parameters.Count == 0)
        {
            return "No parameters";
        }

        return string.Join(" · ", Parameters.Take(3).Select(p => $"{p.Name} {p.FormatValue()}"));
    }

    /// <summary>Returns a sanitized copy ensuring valid kind, id, name, gain, mix, and complete clamped parameter list.</summary>
    public AudioPluginSlot Normalized()
    {
        AudioPluginKind safeKind = Enum.IsDefined(Kind) ? Kind : AudioPluginKind.Compressor;
        string safeId = string.IsNullOrWhiteSpace(Id) ? Guid.NewGuid().ToString("N") : Id.Trim();
        string safeName = string.IsNullOrWhiteSpace(Name) ? AudioPluginCatalog.DisplayName(safeKind) : Name.Trim();
        double safeGain = ClampStageGain(StageGain);
        double safeMix = ClampMix(Mix);

        IReadOnlyList<AudioPluginParameter> catalogDefaults = AudioPluginCatalog.CreateDefaultParameters(safeKind);
        var incomingById = new Dictionary<string, double>(StringComparer.OrdinalIgnoreCase);
        if (Parameters is not null)
        {
            foreach (AudioPluginParameter param in Parameters)
            {
                if (param is not null && !string.IsNullOrWhiteSpace(param.Id))
                {
                    incomingById[param.Id.Trim()] = param.Value;
                }
            }
        }

        var normalizedParams = new List<AudioPluginParameter>(catalogDefaults.Count);
        foreach (AudioPluginParameter defaultParam in catalogDefaults)
        {
            double value = incomingById.TryGetValue(defaultParam.Id, out double existing)
                ? defaultParam.ClampValue(existing)
                : defaultParam.DefaultValue;
            normalizedParams.Add((defaultParam with { Value = value }).Normalized());
        }

        return new AudioPluginSlot(
            Id: safeId,
            Kind: safeKind,
            Name: safeName,
            Bypassed: Bypassed,
            StageGain: safeGain,
            Mix: safeMix,
            Parameters: normalizedParams);
    }
}

/// <summary>
/// Built-in DSP plugin metadata and factory helpers.
/// </summary>
public static class AudioPluginCatalog
{
    public static IReadOnlyList<AudioPluginKind> AllKinds { get; } =
    [
        AudioPluginKind.NoiseGate,
        AudioPluginKind.ParametricEq,
        AudioPluginKind.Compressor,
        AudioPluginKind.Limiter,
    ];

    public static string DisplayName(AudioPluginKind kind) => kind switch
    {
        AudioPluginKind.NoiseGate => "Noise Gate",
        AudioPluginKind.ParametricEq => "Parametric EQ",
        AudioPluginKind.Compressor => "Compressor",
        AudioPluginKind.Limiter => "Limiter",
        _ => "Unknown Plugin",
    };

    public static string CategoryName(AudioPluginKind kind) => kind switch
    {
        AudioPluginKind.ParametricEq => "EQ & Filter",
        _ => "Dynamics",
    };

    public static string Description(AudioPluginKind kind) => kind switch
    {
        AudioPluginKind.NoiseGate => "Attenuates room noise and keyboard clicks when your mic drops below threshold.",
        AudioPluginKind.ParametricEq => "Shapes low warmth, mid speech presence, and high air across 3 bands.",
        AudioPluginKind.Compressor => "Evens out soft and loud speech dynamics for consistent broadcast levels.",
        AudioPluginKind.Limiter => "Brickwall ceiling guard to prevent clipping on sudden peaks.",
        _ => "Built-in audio DSP processor.",
    };

    public static string Glyph(AudioPluginKind kind) => kind switch
    {
        AudioPluginKind.NoiseGate => "\uE720",
        AudioPluginKind.ParametricEq => "\uE9E9",
        AudioPluginKind.Compressor => "\uE9D9",
        AudioPluginKind.Limiter => "\uEA18",
        _ => "\uE9E9",
    };

    public static IReadOnlyList<AudioPluginParameter> CreateDefaultParameters(AudioPluginKind kind) => kind switch
    {
        AudioPluginKind.NoiseGate =>
        [
            new AudioPluginParameter("threshold_db", "Threshold", "dB", -80.0, 0.0, -45.0, 1.0, -45.0),
            new AudioPluginParameter("attack_ms", "Attack", "ms", 0.5, 50.0, 4.0, 0.5, 4.0),
            new AudioPluginParameter("release_ms", "Release", "ms", 10.0, 500.0, 80.0, 5.0, 80.0),
            new AudioPluginParameter("range_db", "Range", "dB", -80.0, 0.0, -60.0, 1.0, -60.0),
        ],
        AudioPluginKind.ParametricEq =>
        [
            new AudioPluginParameter("low_gain_db", "Low Shelf", "dB", -12.0, 12.0, 0.0, 0.5, 0.0),
            new AudioPluginParameter("mid_freq_hz", "Mid Freq", "Hz", 200.0, 4000.0, 1000.0, 10.0, 1000.0),
            new AudioPluginParameter("mid_gain_db", "Mid Gain", "dB", -12.0, 12.0, 0.0, 0.5, 0.0),
            new AudioPluginParameter("mid_q", "Mid Q", "Q", 0.3, 8.0, 1.0, 0.1, 1.0),
            new AudioPluginParameter("high_gain_db", "High Shelf", "dB", -12.0, 12.0, 0.0, 0.5, 0.0),
        ],
        AudioPluginKind.Compressor =>
        [
            new AudioPluginParameter("threshold_db", "Threshold", "dB", -60.0, 0.0, -18.0, 0.5, -18.0),
            new AudioPluginParameter("ratio", "Ratio", ":1", 1.0, 20.0, 3.5, 0.5, 3.5),
            new AudioPluginParameter("attack_ms", "Attack", "ms", 0.5, 100.0, 10.0, 0.5, 10.0),
            new AudioPluginParameter("release_ms", "Release", "ms", 20.0, 1000.0, 120.0, 10.0, 120.0),
            new AudioPluginParameter("makeup_db", "Makeup", "dB", 0.0, 18.0, 2.0, 0.5, 2.0),
        ],
        AudioPluginKind.Limiter =>
        [
            new AudioPluginParameter("ceiling_db", "Ceiling", "dB", -12.0, 0.0, -1.0, 0.1, -1.0),
            new AudioPluginParameter("release_ms", "Release", "ms", 10.0, 500.0, 50.0, 5.0, 50.0),
        ],
        _ => [],
    };

    public static AudioPluginSlot CreateSlot(
        AudioPluginKind kind,
        string? id = null,
        string? customName = null,
        bool bypassed = false,
        double stageGain = AudioPluginSlot.DefaultStageGain,
        double mix = AudioPluginSlot.DefaultMix,
        IReadOnlyDictionary<string, double>? parameterOverrides = null)
    {
        AudioPluginKind safeKind = Enum.IsDefined(kind) ? kind : AudioPluginKind.Compressor;
        IReadOnlyList<AudioPluginParameter> parameters = CreateDefaultParameters(safeKind);
        if (parameterOverrides is not null && parameterOverrides.Count > 0)
        {
            var overridden = new List<AudioPluginParameter>(parameters.Count);
            foreach (AudioPluginParameter p in parameters)
            {
                if (parameterOverrides.TryGetValue(p.Id, out double value))
                {
                    overridden.Add(p with { Value = p.ClampValue(value) });
                }
                else
                {
                    overridden.Add(p);
                }
            }

            parameters = overridden;
        }

        return new AudioPluginSlot(
            Id: string.IsNullOrWhiteSpace(id) ? Guid.NewGuid().ToString("N") : id.Trim(),
            Kind: safeKind,
            Name: string.IsNullOrWhiteSpace(customName) ? DisplayName(safeKind) : customName.Trim(),
            Bypassed: bypassed,
            StageGain: AudioPluginSlot.ClampStageGain(stageGain),
            Mix: AudioPluginSlot.ClampMix(mix),
            Parameters: parameters);
    }
}

/// <summary>
/// Named DSP rack chain preset definition.
/// </summary>
public sealed record AudioPluginPreset(
    string Id,
    string Name,
    string Description,
    IReadOnlyList<AudioPluginSlot> Slots);

/// <summary>
/// Built-in DSP rack presets aligned with the Audio Mixer preset selector.
/// </summary>
public static class AudioPluginPresets
{
    public const string DefaultFlatId = "default-flat";
    public const string VoiceClarityId = "voice-clarity";
    public const string BroadcastWarmId = "broadcast-warm";
    public const string LowLatencyMonitorId = "low-latency-monitor";
    public const string CustomPresetId = "custom";

    public static AudioPluginPreset DefaultFlat { get; } = new(
        Id: DefaultFlatId,
        Name: "Default Flat",
        Description: "Clean uncolored signal path with no insert processors active.",
        Slots: []);

    public static AudioPluginPreset VoiceClarity { get; } = new(
        Id: VoiceClarityId,
        Name: "Voice Clarity",
        Description: "Gate + speech presence EQ + gentle vocal compressor for crisp call intelligibility.",
        Slots:
        [
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.NoiseGate,
                id: "vc-gate",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["threshold_db"] = -48.0,
                    ["attack_ms"] = 3.0,
                    ["release_ms"] = 70.0,
                    ["range_db"] = -55.0,
                }),
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.ParametricEq,
                id: "vc-eq",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["low_gain_db"] = -2.0,
                    ["mid_freq_hz"] = 2400.0,
                    ["mid_gain_db"] = 3.0,
                    ["mid_q"] = 1.4,
                    ["high_gain_db"] = 2.0,
                }),
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.Compressor,
                id: "vc-comp",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["threshold_db"] = -20.0,
                    ["ratio"] = 3.0,
                    ["attack_ms"] = 8.0,
                    ["release_ms"] = 100.0,
                    ["makeup_db"] = 2.5,
                }),
        ]);

    public static AudioPluginPreset BroadcastWarm { get; } = new(
        Id: BroadcastWarmId,
        Name: "Broadcast Warm",
        Description: "Full radio-style chain with warmth EQ, firm compression, and brickwall limiter.",
        Slots:
        [
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.NoiseGate,
                id: "bw-gate",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["threshold_db"] = -46.0,
                    ["attack_ms"] = 4.0,
                    ["release_ms"] = 90.0,
                    ["range_db"] = -65.0,
                }),
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.ParametricEq,
                id: "bw-eq",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["low_gain_db"] = 3.5,
                    ["mid_freq_hz"] = 900.0,
                    ["mid_gain_db"] = -1.0,
                    ["mid_q"] = 1.2,
                    ["high_gain_db"] = 2.5,
                }),
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.Compressor,
                id: "bw-comp",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["threshold_db"] = -22.0,
                    ["ratio"] = 4.0,
                    ["attack_ms"] = 12.0,
                    ["release_ms"] = 140.0,
                    ["makeup_db"] = 3.5,
                }),
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.Limiter,
                id: "bw-lim",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["ceiling_db"] = -1.0,
                    ["release_ms"] = 45.0,
                }),
        ]);

    public static AudioPluginPreset LowLatencyMonitor { get; } = new(
        Id: LowLatencyMonitorId,
        Name: "Low Latency Monitor",
        Description: "Minimal fast-attack protection chain for responsive local monitoring.",
        Slots:
        [
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.Compressor,
                id: "ll-comp",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["threshold_db"] = -16.0,
                    ["ratio"] = 2.5,
                    ["attack_ms"] = 4.0,
                    ["release_ms"] = 60.0,
                    ["makeup_db"] = 1.0,
                }),
            AudioPluginCatalog.CreateSlot(
                AudioPluginKind.Limiter,
                id: "ll-lim",
                parameterOverrides: new Dictionary<string, double>
                {
                    ["ceiling_db"] = -0.5,
                    ["release_ms"] = 30.0,
                }),
        ]);

    public static IReadOnlyList<AudioPluginPreset> AllPresets { get; } =
    [
        DefaultFlat,
        VoiceClarity,
        BroadcastWarm,
        LowLatencyMonitor,
    ];

    public static AudioPluginPreset? FindByIdOrName(string? idOrName)
    {
        if (string.IsNullOrWhiteSpace(idOrName))
        {
            return null;
        }

        string needle = idOrName.Trim();
        return AllPresets.FirstOrDefault(p =>
            string.Equals(p.Id, needle, StringComparison.OrdinalIgnoreCase)
            || string.Equals(p.Name, needle, StringComparison.OrdinalIgnoreCase));
    }
}

/// <summary>
/// Persisted state of the user's Audio DSP Plugin Rack.
/// </summary>
public sealed class AudioPluginRackState
{
    public const int MaxSlots = 100;
    public const int DefaultBufferSizeFrames = 256;

    public static IReadOnlyList<int> SupportedBufferSizes { get; } = [128, 256, 512];

    [JsonPropertyName("version")]
    public int Version { get; set; } = 1;

    [JsonPropertyName("active_preset_id")]
    public string ActivePresetId { get; set; } = AudioPluginPresets.DefaultFlatId;

    [JsonPropertyName("buffer_size_frames")]
    public int BufferSizeFrames { get; set; } = DefaultBufferSizeFrames;

    [JsonPropertyName("safe_mode_enabled")]
    public bool SafeModeEnabled { get; set; }

    [JsonPropertyName("slots")]
    public List<AudioPluginSlot> Slots { get; set; } = [];

    /// <summary>
    /// Optional per-track DSP plugin chains keyed by canonical track key
    /// (e.g. <c>remoteUser:&lt;identity&gt;</c> matching <c>AudioMixerView.FormatRemoteTrackKey</c>).
    /// </summary>
    [JsonPropertyName("track_slots")]
    [JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)]
    public Dictionary<string, List<AudioPluginSlot>>? TrackSlots { get; set; }

    public const string RemoteTrackKeyPrefix = "remoteUser:";

    /// <summary>Returns the count of non-bypassed slots (0 when Safe Mode is active).</summary>
    [JsonIgnore]
    public int ActiveSlotCount => SafeModeEnabled ? 0 : Slots.Count(s => !s.Bypassed);

    public IReadOnlyList<AudioPluginSlot> GetTrackSlots(string trackKey)
    {
        if (string.IsNullOrWhiteSpace(trackKey) || TrackSlots is null)
        {
            return [];
        }

        return TrackSlots.TryGetValue(trackKey.Trim(), out List<AudioPluginSlot>? slots) && slots is not null
            ? slots
            : [];
    }

    public int GetEnabledTrackSlotCount(string trackKey)
    {
        if (SafeModeEnabled || string.IsNullOrWhiteSpace(trackKey) || TrackSlots is null)
        {
            return 0;
        }

        return TrackSlots.TryGetValue(trackKey.Trim(), out List<AudioPluginSlot>? slots) && slots is not null
            ? slots.Count(s => !s.Bypassed)
            : 0;
    }

    public bool HasEnabledTrackPlugins(string trackKey) => GetEnabledTrackSlotCount(trackKey) > 0;

    public bool AddTrackSlot(string trackKey, AudioPluginKind kind) =>
        AddTrackSlot(trackKey, AudioPluginCatalog.CreateSlot(kind));

    public bool AddTrackSlot(string trackKey, AudioPluginSlot slot)
    {
        ArgumentNullException.ThrowIfNull(slot);
        if (string.IsNullOrWhiteSpace(trackKey))
        {
            return false;
        }

        string key = trackKey.Trim();
        TrackSlots ??= new Dictionary<string, List<AudioPluginSlot>>(StringComparer.Ordinal);
        if (!TrackSlots.TryGetValue(key, out List<AudioPluginSlot>? list))
        {
            list = [];
            TrackSlots[key] = list;
        }

        if (list.Count >= MaxSlots)
        {
            return false;
        }

        AudioPluginSlot normalized = slot.Normalized();
        if (list.Any(s => string.Equals(s.Id, normalized.Id, StringComparison.Ordinal)))
        {
            normalized = normalized with { Id = Guid.NewGuid().ToString("N") };
        }

        list.Add(normalized);
        return true;
    }

    public bool RemoveTrackSlot(string trackKey, string slotId)
    {
        if (string.IsNullOrWhiteSpace(trackKey) || string.IsNullOrWhiteSpace(slotId) || TrackSlots is null)
        {
            return false;
        }

        string key = trackKey.Trim();
        if (!TrackSlots.TryGetValue(key, out List<AudioPluginSlot>? list))
        {
            return false;
        }

        int idx = list.FindIndex(s => string.Equals(s.Id, slotId, StringComparison.Ordinal));
        if (idx < 0)
        {
            return false;
        }

        list.RemoveAt(idx);
        if (list.Count == 0)
        {
            TrackSlots.Remove(key);
        }

        return true;
    }

    public bool SetTrackSlotBypass(string trackKey, string slotId, bool bypassed)
    {
        if (string.IsNullOrWhiteSpace(trackKey) || string.IsNullOrWhiteSpace(slotId) || TrackSlots is null)
        {
            return false;
        }

        string key = trackKey.Trim();
        if (!TrackSlots.TryGetValue(key, out List<AudioPluginSlot>? list))
        {
            return false;
        }

        int idx = list.FindIndex(s => string.Equals(s.Id, slotId, StringComparison.Ordinal));
        if (idx < 0)
        {
            return false;
        }

        list[idx] = list[idx].WithBypassed(bypassed);
        return true;
    }

    public bool ToggleTrackSlotBypass(string trackKey, string slotId)
    {
        if (string.IsNullOrWhiteSpace(trackKey) || string.IsNullOrWhiteSpace(slotId) || TrackSlots is null)
        {
            return false;
        }

        string key = trackKey.Trim();
        if (!TrackSlots.TryGetValue(key, out List<AudioPluginSlot>? list))
        {
            return false;
        }

        int idx = list.FindIndex(s => string.Equals(s.Id, slotId, StringComparison.Ordinal));
        if (idx < 0)
        {
            return false;
        }

        list[idx] = list[idx].WithBypassed(!list[idx].Bypassed);
        return true;
    }

    /// <summary>
    /// Returns all remote participant identities that currently have at least one non-bypassed
    /// plugin configured under <c>remoteUser:&lt;identity&gt;</c> (empty when Safe Mode is enabled).
    /// </summary>
    public HashSet<string> GetRemoteIdentitiesWithEnabledPlugins()
    {
        var result = new HashSet<string>(StringComparer.Ordinal);
        if (SafeModeEnabled || TrackSlots is null)
        {
            return result;
        }

        foreach ((string key, List<AudioPluginSlot>? slots) in TrackSlots)
        {
            if (slots is null || !key.StartsWith(RemoteTrackKeyPrefix, StringComparison.Ordinal))
            {
                continue;
            }

            string identity = key[RemoteTrackKeyPrefix.Length..];
            if (!string.IsNullOrWhiteSpace(identity) && slots.Any(s => s is not null && !s.Bypassed))
            {
                result.Add(identity);
            }
        }

        return result;
    }

    public static AudioPluginRackState CreateDefault() => new();

    public static int ClampBufferSize(int frames)
    {
        if (frames <= 192)
        {
            return 128;
        }

        if (frames <= 384)
        {
            return 256;
        }

        return 512;
    }

    public bool AddSlot(AudioPluginKind kind) => AddSlot(AudioPluginCatalog.CreateSlot(kind));

    public bool AddSlot(AudioPluginSlot slot)
    {
        ArgumentNullException.ThrowIfNull(slot);
        if (Slots.Count >= MaxSlots)
        {
            return false;
        }

        AudioPluginSlot normalized = slot.Normalized();
        if (Slots.Any(s => string.Equals(s.Id, normalized.Id, StringComparison.Ordinal)))
        {
            normalized = normalized with { Id = Guid.NewGuid().ToString("N") };
        }

        Slots.Add(normalized);
        ActivePresetId = AudioPluginPresets.CustomPresetId;
        return true;
    }

    public bool RemoveSlot(string slotId)
    {
        int idx = FindSlotIndex(slotId);
        if (idx < 0)
        {
            return false;
        }

        Slots.RemoveAt(idx);
        ActivePresetId = Slots.Count == 0
            ? AudioPluginPresets.DefaultFlatId
            : AudioPluginPresets.CustomPresetId;
        return true;
    }

    public bool MoveSlotUp(string slotId)
    {
        int idx = FindSlotIndex(slotId);
        return idx > 0 && MoveSlot(idx, idx - 1);
    }

    public bool MoveSlotDown(string slotId)
    {
        int idx = FindSlotIndex(slotId);
        return idx >= 0 && idx < Slots.Count - 1 && MoveSlot(idx, idx + 1);
    }

    public bool MoveSlot(int fromIndex, int toIndex)
    {
        if (fromIndex < 0 || fromIndex >= Slots.Count || toIndex < 0 || toIndex >= Slots.Count || fromIndex == toIndex)
        {
            return false;
        }

        AudioPluginSlot item = Slots[fromIndex];
        Slots.RemoveAt(fromIndex);
        Slots.Insert(toIndex, item);
        ActivePresetId = AudioPluginPresets.CustomPresetId;
        return true;
    }

    public bool ToggleSlotBypass(string slotId)
    {
        int idx = FindSlotIndex(slotId);
        if (idx < 0)
        {
            return false;
        }

        Slots[idx] = Slots[idx].WithBypassed(!Slots[idx].Bypassed);
        return true;
    }

    public bool SetSlotBypass(string slotId, bool bypassed)
    {
        int idx = FindSlotIndex(slotId);
        if (idx < 0)
        {
            return false;
        }

        Slots[idx] = Slots[idx].WithBypassed(bypassed);
        return true;
    }

    public bool UpdateSlot(AudioPluginSlot updated)
    {
        ArgumentNullException.ThrowIfNull(updated);
        int idx = FindSlotIndex(updated.Id);
        if (idx < 0)
        {
            return false;
        }

        Slots[idx] = updated.Normalized();
        ActivePresetId = AudioPluginPresets.CustomPresetId;
        return true;
    }

    public bool UpdateParameter(string slotId, string parameterId, double value)
    {
        int idx = FindSlotIndex(slotId);
        if (idx < 0)
        {
            return false;
        }

        Slots[idx] = Slots[idx].WithParameterValue(parameterId, value);
        ActivePresetId = AudioPluginPresets.CustomPresetId;
        return true;
    }

    public bool ResetSlotParameters(string slotId)
    {
        int idx = FindSlotIndex(slotId);
        if (idx < 0)
        {
            return false;
        }

        Slots[idx] = Slots[idx].ResetParametersToDefault();
        ActivePresetId = AudioPluginPresets.CustomPresetId;
        return true;
    }

    public bool ApplyPreset(string? presetIdOrName)
    {
        AudioPluginPreset? preset = AudioPluginPresets.FindByIdOrName(presetIdOrName);
        if (preset is null)
        {
            return false;
        }

        ActivePresetId = preset.Id;
        Slots = preset.Slots
            .Select(s => s.Normalized() with { Id = Guid.NewGuid().ToString("N") })
            .ToList();
        return true;
    }

    public AudioPluginRackState Normalize()
    {
        BufferSizeFrames = ClampBufferSize(BufferSizeFrames <= 0 ? DefaultBufferSizeFrames : BufferSizeFrames);
        if (string.IsNullOrWhiteSpace(ActivePresetId))
        {
            ActivePresetId = AudioPluginPresets.DefaultFlatId;
        }

        var normalized = new List<AudioPluginSlot>();
        var seenIds = new HashSet<string>(StringComparer.Ordinal);
        if (Slots is not null)
        {
            foreach (AudioPluginSlot slot in Slots)
            {
                if (slot is null || normalized.Count >= MaxSlots)
                {
                    continue;
                }

                AudioPluginSlot clean = slot.Normalized();
                if (!seenIds.Add(clean.Id))
                {
                    clean = clean with { Id = Guid.NewGuid().ToString("N") };
                    seenIds.Add(clean.Id);
                }

                normalized.Add(clean);
            }
        }

        Slots = normalized;

        if (TrackSlots is not null)
        {
            var normalizedTrackSlots = new Dictionary<string, List<AudioPluginSlot>>(StringComparer.Ordinal);
            foreach ((string rawKey, List<AudioPluginSlot>? rawList) in TrackSlots)
            {
                if (string.IsNullOrWhiteSpace(rawKey) || rawList is null || rawList.Count == 0)
                {
                    continue;
                }

                string cleanKey = rawKey.Trim();
                var cleanList = new List<AudioPluginSlot>();
                var seenTrackIds = new HashSet<string>(StringComparer.Ordinal);
                foreach (AudioPluginSlot slot in rawList)
                {
                    if (slot is null || cleanList.Count >= MaxSlots)
                    {
                        continue;
                    }

                    AudioPluginSlot clean = slot.Normalized();
                    if (!seenTrackIds.Add(clean.Id))
                    {
                        clean = clean with { Id = Guid.NewGuid().ToString("N") };
                        seenTrackIds.Add(clean.Id);
                    }

                    cleanList.Add(clean);
                }

                if (cleanList.Count > 0)
                {
                    normalizedTrackSlots[cleanKey] = cleanList;
                }
            }

            TrackSlots = normalizedTrackSlots.Count > 0 ? normalizedTrackSlots : null;
        }

        return this;
    }

    public AudioPluginRackState Clone()
    {
        Dictionary<string, List<AudioPluginSlot>>? clonedTrackSlots = null;
        if (TrackSlots is not null && TrackSlots.Count > 0)
        {
            clonedTrackSlots = new Dictionary<string, List<AudioPluginSlot>>(TrackSlots.Count, StringComparer.Ordinal);
            foreach ((string key, List<AudioPluginSlot>? list) in TrackSlots)
            {
                if (!string.IsNullOrWhiteSpace(key) && list is not null && list.Count > 0)
                {
                    clonedTrackSlots[key] = list.Select(s => s.Normalized()).ToList();
                }
            }
        }

        var copy = new AudioPluginRackState
        {
            Version = Version,
            ActivePresetId = ActivePresetId,
            BufferSizeFrames = BufferSizeFrames,
            SafeModeEnabled = SafeModeEnabled,
            Slots = Slots.Select(s => s.Normalized()).ToList(),
            TrackSlots = clonedTrackSlots,
        };
        return copy;
    }

    private int FindSlotIndex(string slotId)
    {
        if (string.IsNullOrWhiteSpace(slotId))
        {
            return -1;
        }

        return Slots.FindIndex(s => string.Equals(s.Id, slotId, StringComparison.Ordinal));
    }
}

/// <summary>
/// Persisted Appearance &amp; Advanced client preferences.
/// </summary>
public sealed record AudioAppearancePreferences(
    [property: JsonPropertyName("theme_mode")] AppThemeMode ThemeMode = AppThemeMode.System,
    [property: JsonPropertyName("compact_density")] bool CompactDensity = false,
    [property: JsonPropertyName("animations_enabled")] bool AnimationsEnabled = true,
    [property: JsonPropertyName("show_hidden_channels")] bool ShowHiddenChannels = false,
    [property: JsonPropertyName("language_code")] string LanguageCode = "system",
    [property: JsonPropertyName("minimize_to_tray")] bool MinimizeToTray = false,
    [property: JsonPropertyName("confirm_before_disconnect")] bool ConfirmBeforeDisconnect = true,
    [property: JsonPropertyName("auto_reconnect_enabled")] bool AutoReconnectEnabled = true,
    [property: JsonPropertyName("force_turn_relay")] bool ForceTurnRelay = false,
    [property: JsonPropertyName("vad_onboarding_completed")] bool VadOnboardingCompleted = false)
{
    public static AudioAppearancePreferences CreateDefault() => new();

    public AudioAppearancePreferences Normalized()
    {
        string safeLanguage = string.IsNullOrWhiteSpace(LanguageCode) ? "system" : LanguageCode.Trim();
        return this with
        {
            ThemeMode = ThemeMode.Normalize(),
            LanguageCode = safeLanguage,
        };
    }
}

/// <summary>
/// JSON serialization helpers for <see cref="AudioPluginRackState"/> and <see cref="AudioAppearancePreferences"/>.
/// </summary>
public static class AudioPluginRackSerializer
{
    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        PropertyNameCaseInsensitive = true,
        Converters = { new JsonStringEnumConverter(JsonNamingPolicy.CamelCase) },
    };

    public static string SerializeRack(AudioPluginRackState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        return JsonSerializer.Serialize(state.Clone().Normalize(), JsonOptions);
    }

    public static AudioPluginRackState DeserializeRackOrDefault(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return AudioPluginRackState.CreateDefault();
        }

        try
        {
            AudioPluginRackState? parsed = JsonSerializer.Deserialize<AudioPluginRackState>(json, JsonOptions);
            return parsed?.Normalize() ?? AudioPluginRackState.CreateDefault();
        }
        catch (JsonException)
        {
            return AudioPluginRackState.CreateDefault();
        }
    }

    public static string SerializeAppearance(AudioAppearancePreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        return JsonSerializer.Serialize(preferences.Normalized(), JsonOptions);
    }

    public static AudioAppearancePreferences DeserializeAppearanceOrDefault(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return AudioAppearancePreferences.CreateDefault();
        }

        try
        {
            AudioAppearancePreferences? parsed = JsonSerializer.Deserialize<AudioAppearancePreferences>(json, JsonOptions);
            return parsed?.Normalized() ?? AudioAppearancePreferences.CreateDefault();
        }
        catch (JsonException)
        {
            return AudioAppearancePreferences.CreateDefault();
        }
    }
}
