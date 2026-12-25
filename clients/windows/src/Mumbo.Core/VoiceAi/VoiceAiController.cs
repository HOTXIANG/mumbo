namespace Mumbo.Core.VoiceAi;

/// <summary>
/// Headless Voice AI 3A / BVC controller enforcing ADR 0006 runtime rules:
/// Hi-Res / music auto-bypass, sustained <c>RTF &gt; 0.5</c> watchdog downgrade ladder,
/// anti-flapping recovery headroom tracking, and local 5–10 s voiceprint enrollment transitions.
/// </summary>
public sealed class VoiceAiController
{
    public const double RtfDowngradeThreshold = 0.5;
    public const double RtfRecoveryThreshold = 0.35;
    public const int DefaultRtfDowngradeConsecutiveHops = 5;
    public const int DefaultRtfRecoveryCooldownHops = 50;
    public const double RtfEmaAlpha = 0.2;

    private readonly object _sync = new();
    private readonly IVoiceAiBackend _backend;
    private readonly IVoiceAiPreferenceStore _preferenceStore;
    private readonly Func<DateTimeOffset> _clock;
    private readonly int _downgradeConsecutiveHops;
    private readonly int _recoveryCooldownHops;

    private VoiceAiPreferences _preferences;
    private bool _hiResOrMusicMode;
    private VoiceEnhancementTier _activeTier;
    private VoiceAiFallbackReason _fallbackReason;
    private VoiceAiDegradationBanner? _degradationBanner;
    private VoiceEnhancementTier? _watchdogCeilingTier;
    private int _consecutiveHighRtfHops;
    private int _consecutiveLowRtfHops;
    private double _rtfEma;
    private float _lastTargetProbability;
    private bool _hasRecoveryHeadroom;

    public VoiceAiController(
        IVoiceAiBackend backend,
        IVoiceAiPreferenceStore preferenceStore,
        int downgradeConsecutiveHops = DefaultRtfDowngradeConsecutiveHops,
        int recoveryCooldownHops = DefaultRtfRecoveryCooldownHops,
        Func<DateTimeOffset>? clock = null)
    {
        ArgumentNullException.ThrowIfNull(backend);
        ArgumentNullException.ThrowIfNull(preferenceStore);

        if (downgradeConsecutiveHops < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(downgradeConsecutiveHops), "Must be at least 1.");
        }

        if (recoveryCooldownHops < 1)
        {
            throw new ArgumentOutOfRangeException(nameof(recoveryCooldownHops), "Must be at least 1.");
        }

        _backend = backend;
        _preferenceStore = preferenceStore;
        _downgradeConsecutiveHops = downgradeConsecutiveHops;
        _recoveryCooldownHops = recoveryCooldownHops;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);

        _preferences = _preferenceStore.Load().Normalize();
        RecomputeEffectiveTierLocked();
    }

    public event EventHandler<VoiceAiRuntimeStatus>? StatusChanged;

    public VoiceEnhancementTier RequestedTier
    {
        get { lock (_sync) { return _preferences.RequestedTier; } }
    }

    public VoiceEnhancementTier ActiveTier
    {
        get { lock (_sync) { return _activeTier; } }
    }

    public bool IsHiResOrMusicMode
    {
        get { lock (_sync) { return _hiResOrMusicMode; } }
    }

    public bool HasRecoveryHeadroom
    {
        get { lock (_sync) { return _hasRecoveryHeadroom; } }
    }

    public VoiceAiPreferences Preferences
    {
        get { lock (_sync) { return _preferences; } }
    }

    /// <summary>Updates the user's requested voice enhancement tier and persists it immediately.</summary>
    public VoiceAiRuntimeStatus SetRequestedTier(VoiceEnhancementTier tier)
    {
        if (!Enum.IsDefined(tier))
        {
            throw new ArgumentOutOfRangeException(nameof(tier), "Unknown voice enhancement tier.");
        }

        VoiceAiRuntimeStatus snapshot;
        lock (_sync)
        {
            _preferences = (_preferences with { RequestedTier = tier }).Normalize();
            _preferenceStore.Save(_preferences);
            ClearWatchdogStateLocked();
            RecomputeEffectiveTierLocked();
            snapshot = BuildStatusLocked();
        }

        StatusChanged?.Invoke(this, snapshot);
        return snapshot;
    }

    /// <summary>Updates the persisted Post-VAD AGC preference (pre-VAD capture AGC remains always disabled).</summary>
    public VoiceAiRuntimeStatus SetPostVadAgcEnabled(bool enabled)
    {
        VoiceAiRuntimeStatus snapshot;
        lock (_sync)
        {
            _preferences = (_preferences with { PostVadAgcEnabled = enabled }).Normalize();
            _preferenceStore.Save(_preferences);
            RecomputeEffectiveTierLocked();
            snapshot = BuildStatusLocked();
        }

        StatusChanged?.Invoke(this, snapshot);
        return snapshot;
    }

    /// <summary>
    /// Temporarily overrides active neural 3A / BVC / Post-VAD AGC to <see cref="VoiceEnhancementTier.Off"/>
    /// while Hi-Res / Music mode is active without erasing the persisted <see cref="RequestedTier"/>.
    /// </summary>
    public VoiceAiRuntimeStatus SetHiResOrMusicMode(bool enabled)
    {
        VoiceAiRuntimeStatus snapshot;
        lock (_sync)
        {
            _hiResOrMusicMode = enabled;
            _consecutiveHighRtfHops = 0;
            RecomputeEffectiveTierLocked();
            snapshot = BuildStatusLocked();
        }

        StatusChanged?.Invoke(this, snapshot);
        return snapshot;
    }

    /// <summary>
    /// Processes a single 10 ms inference hop's Real-Time Factor (<c>t_infer / t_hop</c>) and target-speech probability.
    /// Automatically hot-downgrades one step down the ADR 0006 ladder when <c>RTF &gt; 0.5</c> persists
    /// for <see cref="DefaultRtfDowngradeConsecutiveHops"/> (or configured) consecutive hops.
    /// </summary>
    public VoiceAiRuntimeStatus ReportInferenceHop(double rtf, float targetSpeechProbability = 0.5f)
    {
        bool isOverBudget = double.IsNaN(rtf) || double.IsPositiveInfinity(rtf) || rtf > RtfDowngradeThreshold;
        double safeRtf = double.IsFinite(rtf) ? Math.Max(0.0, rtf) : RtfDowngradeThreshold * 2.0;
        float safeProb = float.IsFinite(targetSpeechProbability) ? Math.Clamp(targetSpeechProbability, 0f, 1f) : 0f;

        VoiceAiRuntimeStatus snapshot;
        bool changed = false;

        lock (_sync)
        {
            _rtfEma = _rtfEma <= 0.0 ? safeRtf : (_rtfEma * (1.0 - RtfEmaAlpha)) + (safeRtf * RtfEmaAlpha);
            _lastTargetProbability = safeProb;

            VoiceAiTelemetrySnapshot currentTel = _backend.GetTelemetry();
            _backend.RecordTelemetry(new VoiceAiTelemetrySnapshot(
                RtfEma: _rtfEma,
                LastRtf: safeRtf,
                TargetSpeechProbability: safeProb,
                DroppedFrames: currentTel.DroppedFrames));

            if (!_hiResOrMusicMode && _activeTier != VoiceEnhancementTier.Off)
            {
                if (isOverBudget)
                {
                    _consecutiveHighRtfHops++;
                    _consecutiveLowRtfHops = 0;
                    _hasRecoveryHeadroom = false;

                    if (_consecutiveHighRtfHops >= _downgradeConsecutiveHops)
                    {
                        VoiceEnhancementTier nextTier = _activeTier.DowngradeTarget();
                        _watchdogCeilingTier = nextTier;
                        _consecutiveHighRtfHops = 0;
                        _consecutiveLowRtfHops = 0;
                        _hasRecoveryHeadroom = false;
                        RecomputeEffectiveTierLocked(
                            overrideReason: VoiceAiFallbackReason.RtfBudgetExceeded,
                            overrideMessage: $"Switched to {nextTier.DisplayName()} because processing exceeded the real-time budget (RTF > {RtfDowngradeThreshold:F1}).");
                        changed = true;
                    }
                }
                else
                {
                    _consecutiveHighRtfHops = 0;
                    if (_watchdogCeilingTier is not null && safeRtf < RtfRecoveryThreshold)
                    {
                        _consecutiveLowRtfHops++;
                        if (_consecutiveLowRtfHops >= _recoveryCooldownHops && !_hasRecoveryHeadroom)
                        {
                            _hasRecoveryHeadroom = true;
                            changed = true;
                        }
                    }
                    else
                    {
                        _consecutiveLowRtfHops = 0;
                    }
                }
            }

            snapshot = BuildStatusLocked();
        }

        if (changed)
        {
            StatusChanged?.Invoke(this, snapshot);
        }

        return snapshot;
    }

    /// <summary>
    /// Clears any active RTF watchdog downgrade and retries the user's requested tier
    /// (still subject to Hi-Res bypass and voiceprint enrollment requirements).
    /// </summary>
    public VoiceAiRuntimeStatus RetryRequestedTier()
    {
        VoiceAiRuntimeStatus snapshot;
        lock (_sync)
        {
            ClearWatchdogStateLocked();
            RecomputeEffectiveTierLocked();
            snapshot = BuildStatusLocked();
        }

        StatusChanged?.Invoke(this, snapshot);
        return snapshot;
    }

    public VoiceprintStatus StartEnrollment()
    {
        VoiceprintStatus vp = _backend.StartEnrollment();
        NotifyStatusChanged();
        return vp;
    }

    public VoiceprintStatus PushEnrollmentFrame(ReadOnlySpan<float> pcm48kMono, float snrDb, bool isClipped) =>
        _backend.PushEnrollmentFrame(pcm48kMono, snrDb, isClipped);

    public VoiceprintStatus FinalizeEnrollment()
    {
        VoiceprintStatus vp = _backend.FinalizeEnrollment();
        VoiceAiRuntimeStatus snapshot;
        lock (_sync)
        {
            RecomputeEffectiveTierLocked();
            snapshot = BuildStatusLocked();
        }

        StatusChanged?.Invoke(this, snapshot);
        return vp;
    }

    public VoiceprintStatus CancelEnrollment()
    {
        VoiceprintStatus vp = _backend.CancelEnrollment();
        NotifyStatusChanged();
        return vp;
    }

    public VoiceprintStatus DeleteVoiceprint()
    {
        VoiceprintStatus vp = _backend.DeleteVoiceprint();
        VoiceAiRuntimeStatus snapshot;
        lock (_sync)
        {
            RecomputeEffectiveTierLocked();
            snapshot = BuildStatusLocked();
        }

        StatusChanged?.Invoke(this, snapshot);
        return vp;
    }

    public VoiceAiRuntimeStatus GetStatus()
    {
        lock (_sync)
        {
            return BuildStatusLocked();
        }
    }

    private void NotifyStatusChanged()
    {
        VoiceAiRuntimeStatus snapshot;
        lock (_sync)
        {
            snapshot = BuildStatusLocked();
        }

        StatusChanged?.Invoke(this, snapshot);
    }

    private void ClearWatchdogStateLocked()
    {
        _watchdogCeilingTier = null;
        _consecutiveHighRtfHops = 0;
        _consecutiveLowRtfHops = 0;
        _hasRecoveryHeadroom = false;
    }

    private void RecomputeEffectiveTierLocked(
        VoiceAiFallbackReason? overrideReason = null,
        string? overrideMessage = null)
    {
        VoiceEnhancementTier requested = _preferences.RequestedTier;
        VoiceprintStatus voiceprint = _backend.GetVoiceprintStatus();

        if (_hiResOrMusicMode)
        {
            _activeTier = VoiceEnhancementTier.Off;
            _fallbackReason = VoiceAiFallbackReason.HiResMusicBypass;
            _degradationBanner = new VoiceAiDegradationBanner(
                RequestedTier: requested,
                ActiveTier: VoiceEnhancementTier.Off,
                Reason: VoiceAiFallbackReason.HiResMusicBypass,
                Message: "Voice AI processing is bypassed while Hi-Res / Music mode is active.",
                CanRetry: false,
                OccurredAt: _clock());
            _backend.ApplyEffectiveConfiguration(VoiceEnhancementTier.Off, false, _fallbackReason);
            return;
        }

        VoiceEnhancementTier effective = requested;
        VoiceAiFallbackReason reason = VoiceAiFallbackReason.None;
        string? bannerMessage = null;
        bool canRetry = false;

        if (_watchdogCeilingTier is { } ceiling && effective > ceiling)
        {
            effective = ceiling;
            reason = overrideReason ?? VoiceAiFallbackReason.RtfBudgetExceeded;
            bannerMessage = overrideMessage
                ?? $"Switched to {effective.DisplayName()} because processing exceeded the real-time budget (RTF > {RtfDowngradeThreshold:F1}).";
            canRetry = true;
        }

        if (effective.RequiresVoiceprint() && !voiceprint.IsEnrolled)
        {
            effective = VoiceEnhancementTier.StudioAi;
            reason = VoiceAiFallbackReason.VoiceprintNotEnrolled;
            bannerMessage = $"Enroll a local 5–10 s voiceprint to enable {requested.DisplayName()}. Running {effective.DisplayName()}.";
            canRetry = false;
        }

        _activeTier = effective;
        _fallbackReason = reason;
        _degradationBanner = reason == VoiceAiFallbackReason.None
            ? null
            : new VoiceAiDegradationBanner(
                RequestedTier: requested,
                ActiveTier: effective,
                Reason: reason,
                Message: VoiceAiRedaction.SanitizeMessage(bannerMessage),
                CanRetry: canRetry,
                OccurredAt: _clock());

        bool postVadAgc = _activeTier.UsesPostVadAgc() && _preferences.PostVadAgcEnabled;
        _backend.ApplyEffectiveConfiguration(_activeTier, postVadAgc, _fallbackReason);
    }

    private VoiceAiRuntimeStatus BuildStatusLocked()
    {
        bool postVadAgc = _activeTier.UsesPostVadAgc() && _preferences.PostVadAgcEnabled;
        return new VoiceAiRuntimeStatus(
            RequestedTier: _preferences.RequestedTier,
            ActiveTier: _activeTier,
            HiResBypassActive: _hiResOrMusicMode,
            LinearAecEnabled: _activeTier.UsesLinearAec(),
            BuiltInWebRtcNsEnabled: _activeTier.UsesBuiltInWebRtcNs(),
            PostVadAgcEnabled: postVadAgc,
            TargetSpeechProbability: _lastTargetProbability,
            RtfEma: _rtfEma,
            FallbackReason: _fallbackReason,
            Voiceprint: _backend.GetVoiceprintStatus(),
            DegradationBanner: _degradationBanner,
            ActiveModelIds: _activeTier.RequiredModelIds());
    }
}
