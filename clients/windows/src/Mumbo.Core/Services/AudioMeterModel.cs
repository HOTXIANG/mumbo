using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// Active VAD meter zone matching NeoMumble's 3-zone audio level indicator.
/// </summary>
public enum AudioMeterZone
{
    Muted = 0,
    BelowLower = 1,
    Hold = 2,
    Speaking = 3,
}

/// <summary>
/// Immutable point-in-time snapshot of <see cref="AudioMeterModel"/> state for UI rendering.
/// </summary>
public readonly record struct AudioMeterSnapshot(
    float Level,
    float PeakLevel,
    float LowerThreshold,
    float UpperThreshold,
    AudioMeterZone ActiveZone,
    bool IsSuppressed,
    bool IsAboveOpenThreshold,
    bool IsAboveCloseThreshold,
    int Percentage)
{
    /// <summary>Alias for <see cref="Level"/> matching the smoothed display level.</summary>
    public float DisplayLevel => Level;
}

/// <summary>
/// Pure C# local audio meter model replicating NeoMumble's <c>AudioMeterModel.swift</c>
/// with deterministic attack/release smoothing, peak hold + decay, and VAD hysteresis helpers.
/// </summary>
public sealed class AudioMeterModel
{
    /// <summary>Target UI refresh interval matching NeoMumble's 60 Hz display snapshot rate.</summary>
    public const double RefreshIntervalMs = 1000.0 / 60.0;

    /// <summary>Default fast attack time constant in milliseconds.</summary>
    public const float DefaultAttackTauMs = 25.0f;

    /// <summary>Default smooth release time constant in milliseconds.</summary>
    public const float DefaultReleaseTauMs = 180.0f;

    /// <summary>Default peak-hold duration in milliseconds before decay begins.</summary>
    public const double DefaultPeakHoldMs = 650.0;

    /// <summary>Default linear peak decay rate in normalized units per second.</summary>
    public const float DefaultPeakDecayPerSecond = 0.65f;

    /// <summary>Minimum decibel floor for standardized logarithmic dBFS meter and VAD scaling (<c>-60.0 dBFS</c> -&gt; <c>0.0</c>).</summary>
    public const float MeterFloorDbfs = -60.0f;

    /// <summary>Maximum decibel ceiling for standardized logarithmic dBFS meter and VAD scaling (<c>0.0 dBFS</c> -&gt; <c>1.0</c>).</summary>
    public const float MeterCeilingDbfs = 0.0f;

    /// <summary>Minimum linear amplitude clamped before <c>log10</c> so silence and denormals stay finite (<c>-120 dBFS</c>).</summary>
    public const float MinimumLogAmplitude = 1e-6f;

    /// <summary>Sub-audible threshold below which decaying levels snap cleanly to zero.</summary>
    public const float SilenceFloor = 0.0005f;

    private readonly object _sync = new();
    private float _level;
    private float _peakLevel;
    private float _lowerThreshold;
    private float _upperThreshold;
    private bool _isSuppressed;
    private double _peakHoldRemainingMs;
    private AudioMeterZone _activeZone = AudioMeterZone.BelowLower;

    public AudioMeterModel(
        float lowerThreshold = VadMeterZones.DefaultLowerThreshold,
        float upperThreshold = VadMeterZones.DefaultUpperThreshold,
        float attackTauMs = DefaultAttackTauMs,
        float releaseTauMs = DefaultReleaseTauMs,
        double peakHoldMs = DefaultPeakHoldMs,
        float peakDecayPerSecond = DefaultPeakDecayPerSecond)
    {
        if (!float.IsFinite(attackTauMs) || attackTauMs < 0f)
        {
            throw new ArgumentOutOfRangeException(nameof(attackTauMs), "Attack time constant must be finite and non-negative.");
        }

        if (!float.IsFinite(releaseTauMs) || releaseTauMs < 0f)
        {
            throw new ArgumentOutOfRangeException(nameof(releaseTauMs), "Release time constant must be finite and non-negative.");
        }

        if (!double.IsFinite(peakHoldMs) || peakHoldMs < 0.0)
        {
            throw new ArgumentOutOfRangeException(nameof(peakHoldMs), "Peak hold duration must be finite and non-negative.");
        }

        if (!float.IsFinite(peakDecayPerSecond) || peakDecayPerSecond < 0f)
        {
            throw new ArgumentOutOfRangeException(nameof(peakDecayPerSecond), "Peak decay rate must be finite and non-negative.");
        }

        AttackTauMs = attackTauMs;
        ReleaseTauMs = releaseTauMs;
        PeakHoldMs = peakHoldMs;
        PeakDecayPerSecond = peakDecayPerSecond;

        (_lowerThreshold, _upperThreshold) = VadMeterZones.NormalizeThresholds(lowerThreshold, upperThreshold);
    }

    public float AttackTauMs { get; }

    public float ReleaseTauMs { get; }

    public double PeakHoldMs { get; }

    public float PeakDecayPerSecond { get; }

    /// <summary>Smoothed audio level normalized to [0, 1].</summary>
    public float Level
    {
        get
        {
            lock (_sync)
            {
                return _level;
            }
        }
    }

    /// <summary>Alias for <see cref="Level"/>.</summary>
    public float DisplayLevel => Level;

    /// <summary>Held/decaying peak level normalized to [0, 1].</summary>
    public float PeakLevel
    {
        get
        {
            lock (_sync)
            {
                return _peakLevel;
            }
        }
    }

    /// <summary>VAD close/silence threshold normalized to [0, 1].</summary>
    public float LowerThreshold
    {
        get
        {
            lock (_sync)
            {
                return _lowerThreshold;
            }
        }
    }

    /// <summary>VAD open/speech threshold normalized to [0, 1].</summary>
    public float UpperThreshold
    {
        get
        {
            lock (_sync)
            {
                return _upperThreshold;
            }
        }
    }

    /// <summary>Whether the meter is currently suppressed (muted, deafened, or disconnected).</summary>
    public bool IsSuppressed
    {
        get
        {
            lock (_sync)
            {
                return _isSuppressed;
            }
        }
    }

    /// <summary>True when unsuppressed and <see cref="Level"/> meets or exceeds <see cref="UpperThreshold"/>.</summary>
    public bool IsAboveOpenThreshold
    {
        get
        {
            lock (_sync)
            {
                return !_isSuppressed && _level >= _upperThreshold;
            }
        }
    }

    /// <summary>True when unsuppressed and <see cref="Level"/> meets or exceeds <see cref="LowerThreshold"/>.</summary>
    public bool IsAboveCloseThreshold
    {
        get
        {
            lock (_sync)
            {
                return !_isSuppressed && _level >= _lowerThreshold;
            }
        }
    }

    /// <summary>Current NeoMumble 3-zone meter classification.</summary>
    public AudioMeterZone ActiveZone
    {
        get
        {
            lock (_sync)
            {
                return _activeZone;
            }
        }
    }

    /// <summary>Rounded integer percentage [0, 100] for text readouts.</summary>
    public int Percentage => (int)Math.Round(Level * 100.0);

    /// <summary>Returns an atomic snapshot of all meter properties.</summary>
    public AudioMeterSnapshot Snapshot
    {
        get
        {
            lock (_sync)
            {
                return CreateSnapshotLocked();
            }
        }
    }

    /// <summary>Clamps any raw level to [0, 1], mapping NaN and infinities safely to 0.</summary>
    public static float ClampLevel(float rawLevel) =>
        float.IsFinite(rawLevel) ? Math.Clamp(rawLevel, 0f, 1f) : 0f;

    /// <summary>
    /// Converts a normalized <c>[0.0, 1.0]</c> meter or VAD level to decibels relative to full scale
    /// (<c>[-60.0, 0.0] dBFS</c>). Non-finite inputs sanitize safely to <see cref="MeterFloorDbfs"/>.
    /// </summary>
    public static float NormalizedToDbfs(float normalized)
    {
        if (!float.IsFinite(normalized))
        {
            return MeterFloorDbfs;
        }

        float clamped = Math.Clamp(normalized, 0f, 1f);
        return MeterFloorDbfs + clamped * (MeterCeilingDbfs - MeterFloorDbfs);
    }

    /// <summary>
    /// Converts a decibel value in <c>[-60.0, 0.0] dBFS</c> to the normalized meter/VAD scale <c>[0.0, 1.0]</c>.
    /// Non-finite inputs sanitize safely to <c>0.0</c>.
    /// </summary>
    public static float DbfsToNormalized(float dbfs)
    {
        if (!float.IsFinite(dbfs))
        {
            return 0f;
        }

        return Math.Clamp((dbfs - MeterFloorDbfs) / (MeterCeilingDbfs - MeterFloorDbfs), 0f, 1f);
    }

    /// <summary>
    /// Converts a linear amplitude (<c>[0.0, 1.0]</c>) onto the normalized logarithmic dBFS scale
    /// (<c>[0.0, 1.0]</c>) covering <c>[-60.0 dBFS, 0.0 dBFS]</c>.
    /// Zero, negative, and non-finite inputs sanitize safely to <c>0.0</c>.
    /// </summary>
    public static float AmplitudeToNormalizedDbfs(float amplitude)
    {
        if (!float.IsFinite(amplitude) || amplitude <= 0f)
        {
            return 0f;
        }

        float clamped = Math.Clamp(amplitude, MinimumLogAmplitude, 1f);
        float dbfs = 20.0f * MathF.Log10(clamped);
        return DbfsToNormalized(dbfs);
    }

    /// <summary>
    /// Formats a normalized <c>[0.0, 1.0]</c> meter or VAD threshold level as a human-readable dBFS label.
    /// </summary>
    public static string FormatDbfs(float normalized, bool showInfinityAtFloor = false)
    {
        float clamped = ClampLevel(normalized);
        if (showInfinityAtFloor && clamped <= 0f)
        {
            return "-\u221E dBFS";
        }

        int db = (int)MathF.Round(NormalizedToDbfs(clamped));
        return $"{(db == 0 ? 0 : db)} dBFS";
    }

    /// <summary>
    /// Combines sanitized RMS and peak linear amplitudes into a responsive logarithmic dBFS
    /// display meter value in <c>[0.0, 1.0]</c> mapped over <c>[-60.0 dBFS, 0.0 dBFS]</c>.
    /// </summary>
    public static float DisplayMeterLevel(float rms, float peak)
    {
        float safeRms = ClampLevel(rms);
        float safePeak = ClampLevel(peak);
        return AmplitudeToNormalizedDbfs(Math.Max(safeRms, safePeak));
    }

    /// <summary>
    /// Converts a peak decibel value (default floor -96 dB, matching NeoMumble's <c>(peak + 96) / 96</c>)
    /// into a normalized [0, 1] meter level.
    /// </summary>
    public static float DecibelsToNormalized(float peakDb, float floorDb = -96.0f)
    {
        if (!float.IsFinite(peakDb) || !float.IsFinite(floorDb) || floorDb >= 0f)
        {
            return 0f;
        }

        float normalized = (peakDb - floorDb) / -floorDb;
        return ClampLevel(normalized);
    }

    /// <summary>Computes normalized RMS level in [0, 1] from floating-point PCM samples.</summary>
    public static float ComputeRms(ReadOnlySpan<float> samples)
    {
        if (samples.IsEmpty)
        {
            return 0f;
        }

        double sumSquares = 0.0;
        for (int i = 0; i < samples.Length; i++)
        {
            float s = samples[i];
            if (float.IsFinite(s))
            {
                double clamped = Math.Clamp((double)s, -1.0, 1.0);
                sumSquares += clamped * clamped;
            }
        }

        return ClampLevel((float)Math.Sqrt(sumSquares / samples.Length));
    }

    /// <summary>Computes normalized peak amplitude in [0, 1] from floating-point PCM samples.</summary>
    public static float ComputePeak(ReadOnlySpan<float> samples)
    {
        if (samples.IsEmpty)
        {
            return 0f;
        }

        float peak = 0f;
        for (int i = 0; i < samples.Length; i++)
        {
            float s = samples[i];
            if (float.IsFinite(s))
            {
                float abs = Math.Abs(s);
                if (abs > peak)
                {
                    peak = abs;
                }
            }
        }

        return ClampLevel(peak);
    }

    /// <summary>Updates VAD lower/upper thresholds while enforcing NeoMumble's minimum gap.</summary>
    public void SetThresholds(float lowerThreshold, float upperThreshold)
    {
        lock (_sync)
        {
            (_lowerThreshold, _upperThreshold) = VadMeterZones.NormalizeThresholds(lowerThreshold, upperThreshold);
            _activeZone = ComputeZoneLocked();
        }
    }

    /// <summary>
    /// Advances the meter by <paramref name="deltaMs"/> with a new normalized level sample.
    /// </summary>
    public AudioMeterSnapshot Update(float rawLevel, double deltaMs, bool suppressed = false)
    {
        double safeDeltaMs = double.IsFinite(deltaMs) && deltaMs > 0.0 ? deltaMs : 0.0;

        lock (_sync)
        {
            _isSuppressed = suppressed;
            if (suppressed)
            {
                _level = 0f;
                _peakLevel = 0f;
                _peakHoldRemainingMs = 0.0;
                _activeZone = AudioMeterZone.Muted;
                return CreateSnapshotLocked();
            }

            float target = ClampLevel(rawLevel);
            _level = SmoothLevel(_level, target, safeDeltaMs);
            UpdatePeakLocked(safeDeltaMs);
            _activeZone = ComputeZoneLocked();
            return CreateSnapshotLocked();
        }
    }

    /// <summary>
    /// Updates thresholds and advances the meter in a single atomic call.
    /// </summary>
    public AudioMeterSnapshot Update(
        float rawLevel,
        double deltaMs,
        float lowerThreshold,
        float upperThreshold,
        bool suppressed = false)
    {
        double safeDeltaMs = double.IsFinite(deltaMs) && deltaMs > 0.0 ? deltaMs : 0.0;

        lock (_sync)
        {
            (_lowerThreshold, _upperThreshold) = VadMeterZones.NormalizeThresholds(lowerThreshold, upperThreshold);
            _isSuppressed = suppressed;
            if (suppressed)
            {
                _level = 0f;
                _peakLevel = 0f;
                _peakHoldRemainingMs = 0.0;
                _activeZone = AudioMeterZone.Muted;
                return CreateSnapshotLocked();
            }

            float target = ClampLevel(rawLevel);
            _level = SmoothLevel(_level, target, safeDeltaMs);
            UpdatePeakLocked(safeDeltaMs);
            _activeZone = ComputeZoneLocked();
            return CreateSnapshotLocked();
        }
    }

    /// <summary>
    /// Computes RMS from raw PCM samples and advances the meter state.
    /// </summary>
    public AudioMeterSnapshot UpdateFromPcm(ReadOnlySpan<float> samples, double deltaMs, bool suppressed = false)
    {
        float rms = suppressed ? 0f : ComputeRms(samples);
        return Update(rms, deltaMs, suppressed);
    }

    /// <summary>
    /// Evaluates Schmitt-trigger VAD gate hysteresis: opens at or above <see cref="UpperThreshold"/>
    /// and stays open until <see cref="Level"/> drops below <see cref="LowerThreshold"/>.
    /// </summary>
    public bool EvaluateVadGate(bool currentlyOpen)
    {
        lock (_sync)
        {
            if (_isSuppressed)
            {
                return false;
            }

            return currentlyOpen
                ? _level >= _lowerThreshold
                : _level >= _upperThreshold;
        }
    }

    /// <summary>Computes pixel zone dimensions for the current smoothed level and thresholds.</summary>
    public VadMeterZones ComputeZones(double totalWidth)
    {
        lock (_sync)
        {
            return VadMeterZones.Compute(_level, _lowerThreshold, _upperThreshold, totalWidth);
        }
    }

    /// <summary>Resets smoothed level, peak hold, and suppression state while keeping thresholds.</summary>
    public void Reset()
    {
        lock (_sync)
        {
            _level = 0f;
            _peakLevel = 0f;
            _isSuppressed = false;
            _peakHoldRemainingMs = 0.0;
            _activeZone = AudioMeterZone.BelowLower;
        }
    }

    private float SmoothLevel(float current, float target, double deltaMs)
    {
        float tauMs = target >= current ? AttackTauMs : ReleaseTauMs;

        if (tauMs <= 0f)
        {
            return target;
        }

        if (deltaMs <= 0.0)
        {
            return current;
        }

        double alpha = 1.0 - Math.Exp(-deltaMs / tauMs);
        float next = ClampLevel((float)(current + (target - current) * alpha));
        if (target == 0f && next < SilenceFloor)
        {
            return 0f;
        }

        return next;
    }

    private void UpdatePeakLocked(double deltaMs)
    {
        if (_level >= _peakLevel)
        {
            _peakLevel = _level;
            _peakHoldRemainingMs = _level > 0f ? PeakHoldMs : 0.0;
            return;
        }

        if (deltaMs <= 0.0)
        {
            return;
        }

        double decayMs = deltaMs;
        if (_peakHoldRemainingMs > 0.0)
        {
            if (deltaMs <= _peakHoldRemainingMs)
            {
                _peakHoldRemainingMs -= deltaMs;
                return;
            }

            decayMs = deltaMs - _peakHoldRemainingMs;
            _peakHoldRemainingMs = 0.0;
        }

        if (decayMs > 0.0 && PeakDecayPerSecond > 0f)
        {
            float decayed = _peakLevel - (float)(PeakDecayPerSecond * (decayMs / 1000.0));
            _peakLevel = Math.Max(_level, Math.Max(0f, decayed));
            if (_level == 0f && _peakLevel < SilenceFloor)
            {
                _peakLevel = 0f;
            }
        }
    }

    private AudioMeterZone ComputeZoneLocked()
    {
        if (_isSuppressed)
        {
            return AudioMeterZone.Muted;
        }

        if (_level >= _upperThreshold)
        {
            return AudioMeterZone.Speaking;
        }

        if (_level >= _lowerThreshold)
        {
            return AudioMeterZone.Hold;
        }

        return AudioMeterZone.BelowLower;
    }

    private AudioMeterSnapshot CreateSnapshotLocked()
    {
        bool aboveOpen = !_isSuppressed && _level >= _upperThreshold;
        bool aboveClose = !_isSuppressed && _level >= _lowerThreshold;
        int percentage = (int)Math.Round(_level * 100.0);

        return new AudioMeterSnapshot(
            Level: _level,
            PeakLevel: _peakLevel,
            LowerThreshold: _lowerThreshold,
            UpperThreshold: _upperThreshold,
            ActiveZone: _activeZone,
            IsSuppressed: _isSuppressed,
            IsAboveOpenThreshold: aboveOpen,
            IsAboveCloseThreshold: aboveClose,
            Percentage: percentage);
    }
}
