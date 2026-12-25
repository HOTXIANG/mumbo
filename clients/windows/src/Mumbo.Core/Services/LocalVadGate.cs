using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>
/// Pure, deterministic, zero-allocation dual-threshold hysteresis VAD gate
/// mirroring <c>mumbo-voice</c>'s <c>AudioTransmitGate</c>.
/// </summary>
public sealed class LocalVadGate
{
    private const double MaxSilenceHoldMs = 5000.0;

    /// <summary>Gets whether the gate is currently open (actively transmitting speech).</summary>
    public bool IsOpen { get; private set; }

    /// <summary>Gets the remaining silence hold duration in milliseconds.</summary>
    public double HoldRemainingMs { get; private set; }

    /// <summary>
    /// Advances the gate by one normalized audio level sample and elapsed time in milliseconds.
    /// </summary>
    public bool Evaluate(
        float level,
        double deltaMs,
        float lowerThreshold,
        float upperThreshold,
        double silenceHoldMs,
        bool suppressed)
    {
        if (suppressed || !float.IsFinite(level))
        {
            Reset();
            return false;
        }

        float safeLevel = Math.Clamp(level, 0f, 1f);
        double safeDeltaMs = double.IsFinite(deltaMs) && deltaMs > 0.0 ? deltaMs : 0.0;
        double safeHoldMs = double.IsFinite(silenceHoldMs)
            ? Math.Clamp(silenceHoldMs, 0.0, MaxSilenceHoldMs)
            : 0.0;
        (float normalizedLower, float normalizedUpper) =
            VadMeterZones.NormalizeThresholds(lowerThreshold, upperThreshold);

        if (!IsOpen)
        {
            if (safeLevel >= normalizedUpper)
            {
                IsOpen = true;
                HoldRemainingMs = safeHoldMs;
            }

            return IsOpen;
        }

        if (safeLevel >= normalizedLower)
        {
            HoldRemainingMs = safeHoldMs;
            return true;
        }

        HoldRemainingMs -= safeDeltaMs;
        if (HoldRemainingMs <= 0.0)
        {
            Reset();
            return false;
        }

        return true;
    }

    /// <summary>Immediately closes the gate and clears any remaining hold time.</summary>
    public void Reset()
    {
        IsOpen = false;
        HoldRemainingMs = 0.0;
    }
}
