namespace Mumbo.Core.VoiceAi;

/// <summary>
/// Deterministic offline mock implementation of <see cref="IVoiceAiBackend"/> for unit testing
/// and headless validation without network access, native DLLs, or model weights.
/// </summary>
public sealed class MockVoiceAiBackend : IVoiceAiBackend
{
    public const int SampleRateHz = 48_000;
    private const float ClippingThreshold = 0.999f;

    private readonly object _sync = new();
    private readonly Func<DateTimeOffset> _clock;
    private readonly Dictionary<string, VoiceModelEntry> _models = new(StringComparer.Ordinal);
    private readonly Dictionary<string, VoiceModelDownloadState> _downloads = new(StringComparer.Ordinal);
    private readonly Dictionary<string, CancellationTokenSource> _activeDownloads = new(StringComparer.Ordinal);
    private readonly Dictionary<string, (string Code, string Message)> _injectedDownloadFailures = new(StringComparer.Ordinal);

    private VoiceprintStatus _voiceprint = VoiceprintStatus.Empty;
    private VoiceprintStatus? _previousEnrolledVoiceprint;
    private VoiceAiTelemetrySnapshot _telemetry = new();
    private VoiceEnhancementTier _appliedTier = VoiceEnhancementTier.Standard;
    private bool _appliedPostVadAgcEnabled = true;
    private VoiceAiFallbackReason _appliedFallbackReason = VoiceAiFallbackReason.None;
    private int _downloadSteps = 4;
    private TimeSpan _downloadStepDelay = TimeSpan.Zero;

    public MockVoiceAiBackend(
        VoiceModelManifest? manifest = null,
        Func<DateTimeOffset>? clock = null,
        bool initiallyEnrolled = false)
    {
        _clock = clock ?? (() => DateTimeOffset.UtcNow);

        if (manifest is not null)
        {
            for (int i = 0; i < manifest.Models.Count; i++)
            {
                RegisterModelLocked(manifest.Models[i]);
            }
        }
        else
        {
            RegisterModelLocked(CreateBuiltinRnnoiseEntry());
        }

        if (initiallyEnrolled)
        {
            _voiceprint = new VoiceprintStatus(
                IsEnrolled: true,
                Phase: VoiceprintEnrollmentPhase.Enrolled,
                EnrolledAt: _clock(),
                CapturedDurationSeconds: 6.0,
                MinDurationSeconds: VoiceprintStatus.DefaultMinDurationSeconds,
                MaxDurationSeconds: VoiceprintStatus.DefaultMaxDurationSeconds,
                LastSnrDb: 22.0f,
                WasClipped: false);
        }
    }

    public VoiceEnhancementTier AppliedTier
    {
        get { lock (_sync) { return _appliedTier; } }
    }

    public bool AppliedPostVadAgcEnabled
    {
        get { lock (_sync) { return _appliedPostVadAgcEnabled; } }
    }

    public VoiceAiFallbackReason AppliedFallbackReason
    {
        get { lock (_sync) { return _appliedFallbackReason; } }
    }

    /// <summary>Configures deterministic download progress step count and optional delay per step.</summary>
    public void ConfigureDownloadSimulation(int steps, TimeSpan stepDelay = default)
    {
        lock (_sync)
        {
            _downloadSteps = Math.Clamp(steps, 1, 20);
            _downloadStepDelay = stepDelay < TimeSpan.Zero ? TimeSpan.Zero : stepDelay;
        }
    }

    /// <summary>Injects a sanitized failure for the next download attempt of <paramref name="modelId"/>.</summary>
    public void InjectNextDownloadFailure(string modelId, string errorCode, string errorMessage)
    {
        if (!VoiceModelManifestValidator.IsValidModelId(modelId))
        {
            throw new ArgumentException("Model ID must be a valid slug without path traversal.", nameof(modelId));
        }

        lock (_sync)
        {
            _injectedDownloadFailures[modelId] = (
                Code: string.IsNullOrWhiteSpace(errorCode) ? "download_failed" : errorCode.Trim(),
                Message: VoiceAiRedaction.SanitizeMessage(errorMessage));
        }
    }

    public IReadOnlyList<VoiceModelEntry> GetAvailableModels()
    {
        lock (_sync)
        {
            return _models.Values.ToArray();
        }
    }

    public IReadOnlyList<VoiceModelDownloadState> GetDownloadStates()
    {
        lock (_sync)
        {
            return _downloads.Values.ToArray();
        }
    }

    public VoiceModelDownloadState GetDownloadState(string modelId)
    {
        if (!VoiceModelManifestValidator.IsValidModelId(modelId))
        {
            return new VoiceModelDownloadState(
                ModelId: "invalid",
                Phase: VoiceModelDownloadPhase.Failed,
                ErrorCode: "invalid_model_id",
                ErrorMessage: "Invalid model identifier.");
        }

        lock (_sync)
        {
            return _downloads.TryGetValue(modelId, out VoiceModelDownloadState? state)
                ? state
                : VoiceModelDownloadState.NotInstalled(modelId);
        }
    }

    public async Task<VoiceModelDownloadState> StartDownloadAsync(
        string modelId,
        IProgress<VoiceModelDownloadState>? progress = null,
        CancellationToken cancellationToken = default)
    {
        if (!VoiceModelManifestValidator.IsValidModelId(modelId))
        {
            var invalid = new VoiceModelDownloadState(
                ModelId: "invalid",
                Phase: VoiceModelDownloadPhase.Failed,
                ErrorCode: "invalid_model_id",
                ErrorMessage: "Invalid model identifier.");
            progress?.Report(invalid);
            return invalid;
        }

        VoiceModelEntry entry;
        CancellationTokenSource linkedCts;
        CancellationTokenSource? replacedCts = null;
        int steps;
        TimeSpan stepDelay;
        (string Code, string Message)? injectedFailure = null;

        lock (_sync)
        {
            if (!_models.TryGetValue(modelId, out VoiceModelEntry? found))
            {
                var missing = new VoiceModelDownloadState(
                    ModelId: modelId,
                    Phase: VoiceModelDownloadPhase.Failed,
                    ErrorCode: "model_not_found",
                    ErrorMessage: $"Model '{modelId}' is not present in the catalog.");
                progress?.Report(missing);
                return missing;
            }

            entry = found;
            if (entry.Capabilities.BundledBuiltin)
            {
                var installed = new VoiceModelDownloadState(
                    ModelId: modelId,
                    Phase: VoiceModelDownloadPhase.Installed,
                    BytesDownloaded: entry.SizeBytes,
                    TotalBytes: entry.SizeBytes,
                    Progress: 1.0);
                _downloads[modelId] = installed;
                progress?.Report(installed);
                return installed;
            }

            if (_activeDownloads.Remove(modelId, out CancellationTokenSource? existing))
            {
                replacedCts = existing;
            }

            linkedCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            _activeDownloads[modelId] = linkedCts;
            steps = _downloadSteps;
            stepDelay = _downloadStepDelay;

            if (_injectedDownloadFailures.Remove(modelId, out (string Code, string Message) failure))
            {
                injectedFailure = failure;
            }

            var queued = new VoiceModelDownloadState(
                ModelId: modelId,
                Phase: VoiceModelDownloadPhase.Queued,
                BytesDownloaded: 0,
                TotalBytes: entry.SizeBytes,
                Progress: 0.0);
            _downloads[modelId] = queued;
            progress?.Report(queued);
        }

        if (replacedCts is not null)
        {
            TryCancelSafely(replacedCts);
        }

        try
        {
            for (int step = 1; step <= steps; step++)
            {
                linkedCts.Token.ThrowIfCancellationRequested();
                if (stepDelay > TimeSpan.Zero)
                {
                    await Task.Delay(stepDelay, linkedCts.Token).ConfigureAwait(false);
                }

                if (injectedFailure is not null && step == Math.Max(1, steps / 2))
                {
                    var failed = new VoiceModelDownloadState(
                        ModelId: modelId,
                        Phase: VoiceModelDownloadPhase.Failed,
                        BytesDownloaded: entry.SizeBytes * (step - 1) / steps,
                        TotalBytes: entry.SizeBytes,
                        Progress: (double)(step - 1) / steps,
                        ErrorCode: injectedFailure.Value.Code,
                        ErrorMessage: VoiceAiRedaction.SanitizeMessage(injectedFailure.Value.Message));
                    lock (_sync)
                    {
                        _downloads[modelId] = failed;
                    }

                    progress?.Report(failed);
                    return failed;
                }

                double ratio = (double)step / steps;
                long downloaded = (long)Math.Round(entry.SizeBytes * ratio);
                var state = new VoiceModelDownloadState(
                    ModelId: modelId,
                    Phase: VoiceModelDownloadPhase.Downloading,
                    BytesDownloaded: downloaded,
                    TotalBytes: entry.SizeBytes,
                    Progress: ratio);
                lock (_sync)
                {
                    _downloads[modelId] = state;
                }

                progress?.Report(state);
            }

            linkedCts.Token.ThrowIfCancellationRequested();
            var verifying = new VoiceModelDownloadState(
                ModelId: modelId,
                Phase: VoiceModelDownloadPhase.Verifying,
                BytesDownloaded: entry.SizeBytes,
                TotalBytes: entry.SizeBytes,
                Progress: 1.0);
            lock (_sync)
            {
                _downloads[modelId] = verifying;
            }

            progress?.Report(verifying);

            linkedCts.Token.ThrowIfCancellationRequested();
            var completed = new VoiceModelDownloadState(
                ModelId: modelId,
                Phase: VoiceModelDownloadPhase.Installed,
                BytesDownloaded: entry.SizeBytes,
                TotalBytes: entry.SizeBytes,
                Progress: 1.0);
            lock (_sync)
            {
                _downloads[modelId] = completed;
            }

            progress?.Report(completed);
            return completed;
        }
        catch (OperationCanceledException)
        {
            var cancelled = new VoiceModelDownloadState(
                ModelId: modelId,
                Phase: VoiceModelDownloadPhase.Cancelled,
                BytesDownloaded: 0,
                TotalBytes: entry.SizeBytes,
                Progress: 0.0,
                ErrorCode: "cancelled",
                ErrorMessage: "Model download cancelled.");
            lock (_sync)
            {
                _downloads[modelId] = cancelled;
            }

            progress?.Report(cancelled);
            return cancelled;
        }
        finally
        {
            lock (_sync)
            {
                if (_activeDownloads.TryGetValue(modelId, out CancellationTokenSource? current)
                    && ReferenceEquals(current, linkedCts))
                {
                    _activeDownloads.Remove(modelId);
                }
            }

            linkedCts.Dispose();
        }
    }

    public bool CancelDownload(string modelId)
    {
        if (!VoiceModelManifestValidator.IsValidModelId(modelId))
        {
            return false;
        }

        CancellationTokenSource? cts;
        lock (_sync)
        {
            if (!_activeDownloads.Remove(modelId, out cts))
            {
                return false;
            }

            long total = _models.TryGetValue(modelId, out VoiceModelEntry? entry) ? entry.SizeBytes : 0;
            _downloads[modelId] = new VoiceModelDownloadState(
                ModelId: modelId,
                Phase: VoiceModelDownloadPhase.Cancelled,
                BytesDownloaded: 0,
                TotalBytes: total,
                Progress: 0.0,
                ErrorCode: "cancelled",
                ErrorMessage: "Model download cancelled.");
        }

        TryCancelSafely(cts);
        return true;
    }

    public bool DeleteModel(string modelId)
    {
        if (!VoiceModelManifestValidator.IsValidModelId(modelId))
        {
            return false;
        }

        CancellationTokenSource? cts;
        lock (_sync)
        {
            if (!_models.TryGetValue(modelId, out VoiceModelEntry? entry) || entry.Capabilities.BundledBuiltin)
            {
                return false;
            }

            _activeDownloads.Remove(modelId, out cts);
            _downloads[modelId] = VoiceModelDownloadState.NotInstalled(modelId, entry.SizeBytes);
        }

        if (cts is not null)
        {
            TryCancelSafely(cts);
        }

        return true;
    }

    private static void TryCancelSafely(CancellationTokenSource cts)
    {
        try
        {
            cts.Cancel();
        }
        catch (ObjectDisposedException)
        {
            // Download task already completed and disposed its linked CTS.
        }
    }

    public VoiceprintStatus GetVoiceprintStatus()
    {
        lock (_sync)
        {
            return _voiceprint;
        }
    }

    public VoiceprintStatus StartEnrollment()
    {
        lock (_sync)
        {
            if (_voiceprint.Phase != VoiceprintEnrollmentPhase.Capturing)
            {
                _previousEnrolledVoiceprint = _voiceprint.IsEnrolled
                    ? _voiceprint with { Phase = VoiceprintEnrollmentPhase.Enrolled, ErrorCode = null, ErrorMessage = null }
                    : _previousEnrolledVoiceprint;
            }

            _voiceprint = new VoiceprintStatus(
                IsEnrolled: _voiceprint.IsEnrolled,
                Phase: VoiceprintEnrollmentPhase.Capturing,
                EnrolledAt: _voiceprint.EnrolledAt,
                CapturedDurationSeconds: 0.0,
                MinDurationSeconds: VoiceprintStatus.DefaultMinDurationSeconds,
                MaxDurationSeconds: VoiceprintStatus.DefaultMaxDurationSeconds,
                LastSnrDb: null,
                WasClipped: false);
            return _voiceprint;
        }
    }

    public VoiceprintStatus PushEnrollmentFrame(ReadOnlySpan<float> pcm48kMono, float snrDb, bool isClipped)
    {
        // Inspect frame strictly for duration/clipping metadata and immediately discard PCM.
        bool sampleClipped = isClipped;
        for (int i = 0; i < pcm48kMono.Length; i++)
        {
            float sample = pcm48kMono[i];
            if (float.IsFinite(sample) && MathF.Abs(sample) >= ClippingThreshold)
            {
                sampleClipped = true;
                break;
            }
        }

        double deltaSeconds = pcm48kMono.Length / (double)SampleRateHz;
        float? safeSnr = float.IsFinite(snrDb) ? snrDb : null;

        lock (_sync)
        {
            if (_voiceprint.Phase != VoiceprintEnrollmentPhase.Capturing)
            {
                return _voiceprint with
                {
                    ErrorCode = "not_capturing",
                    ErrorMessage = "Voiceprint enrollment capture has not been started.",
                };
            }

            double nextDuration = _voiceprint.CapturedDurationSeconds + deltaSeconds;
            _voiceprint = _voiceprint with
            {
                CapturedDurationSeconds = nextDuration,
                LastSnrDb = safeSnr ?? _voiceprint.LastSnrDb,
                WasClipped = _voiceprint.WasClipped || sampleClipped,
                ErrorCode = null,
                ErrorMessage = null,
            };
            return _voiceprint;
        }
    }

    public VoiceprintStatus FinalizeEnrollment()
    {
        lock (_sync)
        {
            if (_voiceprint.Phase != VoiceprintEnrollmentPhase.Capturing)
            {
                return _voiceprint with
                {
                    Phase = _voiceprint.IsEnrolled ? VoiceprintEnrollmentPhase.Enrolled : VoiceprintEnrollmentPhase.Failed,
                    ErrorCode = "not_capturing",
                    ErrorMessage = "No active voiceprint enrollment session to finalize.",
                };
            }

            double duration = _voiceprint.CapturedDurationSeconds;
            if (duration < _voiceprint.MinDurationSeconds)
            {
                _voiceprint = _voiceprint with
                {
                    Phase = VoiceprintEnrollmentPhase.Failed,
                    ErrorCode = "duration_too_short",
                    ErrorMessage = $"Captured audio ({duration:F1} s) is below the required {_voiceprint.MinDurationSeconds:F0} s minimum.",
                };
                return _voiceprint;
            }

            if (duration > _voiceprint.MaxDurationSeconds)
            {
                _voiceprint = _voiceprint with
                {
                    Phase = VoiceprintEnrollmentPhase.Failed,
                    ErrorCode = "duration_too_long",
                    ErrorMessage = $"Captured audio ({duration:F1} s) exceeds the allowed {_voiceprint.MaxDurationSeconds:F0} s maximum.",
                };
                return _voiceprint;
            }

            _voiceprint = new VoiceprintStatus(
                IsEnrolled: true,
                Phase: VoiceprintEnrollmentPhase.Enrolled,
                EnrolledAt: _clock(),
                CapturedDurationSeconds: duration,
                MinDurationSeconds: _voiceprint.MinDurationSeconds,
                MaxDurationSeconds: _voiceprint.MaxDurationSeconds,
                LastSnrDb: _voiceprint.LastSnrDb,
                WasClipped: _voiceprint.WasClipped);
            _previousEnrolledVoiceprint = null;
            return _voiceprint;
        }
    }

    public VoiceprintStatus CancelEnrollment()
    {
        lock (_sync)
        {
            if (_previousEnrolledVoiceprint is not null)
            {
                _voiceprint = _previousEnrolledVoiceprint;
                _previousEnrolledVoiceprint = null;
                return _voiceprint;
            }

            _voiceprint = new VoiceprintStatus(
                IsEnrolled: false,
                Phase: VoiceprintEnrollmentPhase.Cancelled,
                EnrolledAt: null,
                CapturedDurationSeconds: 0.0,
                MinDurationSeconds: VoiceprintStatus.DefaultMinDurationSeconds,
                MaxDurationSeconds: VoiceprintStatus.DefaultMaxDurationSeconds);
            return _voiceprint;
        }
    }

    public VoiceprintStatus DeleteVoiceprint()
    {
        lock (_sync)
        {
            _previousEnrolledVoiceprint = null;
            _voiceprint = VoiceprintStatus.Empty;
            return _voiceprint;
        }
    }

    public void ApplyEffectiveConfiguration(
        VoiceEnhancementTier activeTier,
        bool postVadAgcEnabled,
        VoiceAiFallbackReason fallbackReason)
    {
        lock (_sync)
        {
            _appliedTier = activeTier;
            _appliedPostVadAgcEnabled = postVadAgcEnabled;
            _appliedFallbackReason = fallbackReason;
        }
    }

    public VoiceAiTelemetrySnapshot GetTelemetry()
    {
        lock (_sync)
        {
            return _telemetry;
        }
    }

    public void RecordTelemetry(VoiceAiTelemetrySnapshot telemetry)
    {
        ArgumentNullException.ThrowIfNull(telemetry);
        double safeEma = double.IsFinite(telemetry.RtfEma) && telemetry.RtfEma >= 0.0 ? telemetry.RtfEma : 0.0;
        double safeLast = double.IsFinite(telemetry.LastRtf) && telemetry.LastRtf >= 0.0 ? telemetry.LastRtf : 0.0;
        float safeProb = float.IsFinite(telemetry.TargetSpeechProbability)
            ? Math.Clamp(telemetry.TargetSpeechProbability, 0f, 1f)
            : 0f;

        lock (_sync)
        {
            _telemetry = new VoiceAiTelemetrySnapshot(
                RtfEma: safeEma,
                LastRtf: safeLast,
                TargetSpeechProbability: safeProb,
                DroppedFrames: telemetry.DroppedFrames);
        }
    }

    private void RegisterModelLocked(VoiceModelEntry entry)
    {
        _models[entry.Id] = entry;
        _downloads[entry.Id] = entry.Capabilities.BundledBuiltin
            ? new VoiceModelDownloadState(
                ModelId: entry.Id,
                Phase: VoiceModelDownloadPhase.Installed,
                BytesDownloaded: entry.SizeBytes,
                TotalBytes: entry.SizeBytes,
                Progress: 1.0)
            : VoiceModelDownloadState.NotInstalled(entry.Id, entry.SizeBytes);
    }

    private static VoiceModelEntry CreateBuiltinRnnoiseEntry() =>
        new(
            Id: VoiceModelIds.RnnoiseBuiltinV1,
            DisplayName: "RNNoise Built-in Fallback",
            Family: "rnnoise",
            Tier: VoiceModelTier.FallbackBuiltin,
            Runtime: VoiceModelRuntime.Rnnoise,
            Format: VoiceModelFormat.Builtin,
            License: "BSD-3-Clause",
            SizeBytes: 87_040,
            ChecksumAlgorithm: "sha256",
            Sha256: "1111111111111111111111111111111111111111111111111111111111111111",
            MirrorUrls: ["https://models.example.invalid/mumbo/voice/v1/rnnoise.builtin.v1.bin"],
            SampleRateHz: 48_000,
            HopSamples: 480,
            LookaheadSamples: 0,
            MinClientVersion: "0.1.0",
            Capabilities: new VoiceModelCapabilities(
                RequiresFarEndRef: false,
                RequiresVoiceprint: false,
                EmitsTargetProb: true,
                SupportsStreaming: true,
                RequiresResamplingAdapter: false,
                LocalOnly: true,
                BundledBuiltin: true));
}
