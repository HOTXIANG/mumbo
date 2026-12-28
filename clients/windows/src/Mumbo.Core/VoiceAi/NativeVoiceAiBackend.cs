using System.Net.Http;
using System.Security.Cryptography;
using System.Text.Json;
using System.Text.Json.Serialization;
using Mumbo.Core.Interop;

namespace Mumbo.Core.VoiceAi;

/// <summary>
/// Thin interop seam over <c>mumbo_core_model_registry_*</c> C ABI calls so
/// <see cref="NativeVoiceAiBackend"/> can be tested deterministically offline without native DLLs.
/// </summary>
public interface INativeModelRegistryInterop
{
    nint Create(string cacheDir, ulong maxCacheBytes);

    void Destroy(nint handle);

    int LoadManifestJson(nint handle, string manifestJson);

    string? ListJson(nint handle);

    string? GetStatusJson(nint handle, string modelId);

    int VerifySha256File(string filePath, string expectedSha256Hex);

    int InstallFromFile(nint handle, string modelId, string sourcePath);

    int Uninstall(nint handle, string modelId);

    int SetCacheLimit(nint handle, ulong maxCacheBytes);

    string? GetResolvedPath(nint handle, string modelId);
}

/// Optional interop seam over <c>mumbo_voice_set_noise_suppression</c> and
/// <c>mumbo_voice_noise_suppression_status_json</c> (Issue #690) so live RNNoise
/// active/fallback reporting can be tested deterministically offline without native DLLs.
public interface INativeNoiseSuppressionInterop
{
    bool TrySetNoiseSuppression(nint voiceHandle, bool enabled, out int statusCode);

    bool TryGetNoiseSuppressionStatusJson(nint voiceHandle, out string? statusJson);
}

/// Default optional P/Invoke implementation using <see cref="NativeLibrary.TryGetExport"/>.
public sealed class MumboVoiceNoiseSuppressionInterop : INativeNoiseSuppressionInterop
{
    public static MumboVoiceNoiseSuppressionInterop Instance { get; } = new();

    private MumboVoiceNoiseSuppressionInterop()
    {
    }

    public bool TrySetNoiseSuppression(nint voiceHandle, bool enabled, out int statusCode) =>
        MumboVoiceNative.TrySetNoiseSuppression(voiceHandle, enabled, out statusCode);

    public bool TryGetNoiseSuppressionStatusJson(nint voiceHandle, out string? statusJson) =>
        MumboVoiceNative.TryGetNoiseSuppressionStatusJson(voiceHandle, out statusJson);
}

/// <summary>Default P/Invoke implementation delegating directly to <see cref="MumboCoreNative"/>.</summary>
public sealed class MumboCoreModelRegistryInterop : INativeModelRegistryInterop
{
    public static MumboCoreModelRegistryInterop Instance { get; } = new();

    private MumboCoreModelRegistryInterop()
    {
    }

    public nint Create(string cacheDir, ulong maxCacheBytes) =>
        MumboCoreNative.CreateModelRegistryHandle(cacheDir, maxCacheBytes);

    public void Destroy(nint handle) =>
        MumboCoreNative.DestroyModelRegistryHandle(handle);

    public int LoadManifestJson(nint handle, string manifestJson) =>
        MumboCoreNative.LoadModelRegistryManifestJson(handle, manifestJson);

    public string? ListJson(nint handle) =>
        MumboCoreNative.ListModelRegistryJson(handle);

    public string? GetStatusJson(nint handle, string modelId) =>
        MumboCoreNative.GetModelRegistryStatusJson(handle, modelId);

    public int VerifySha256File(string filePath, string expectedSha256Hex) =>
        MumboCoreNative.VerifyModelFileSha256(filePath, expectedSha256Hex);

    public int InstallFromFile(nint handle, string modelId, string sourcePath) =>
        MumboCoreNative.InstallModelFromFile(handle, modelId, sourcePath);

    public int Uninstall(nint handle, string modelId) =>
        MumboCoreNative.UninstallModel(handle, modelId);

    public int SetCacheLimit(nint handle, ulong maxCacheBytes) =>
        MumboCoreNative.SetModelRegistryCacheLimit(handle, maxCacheBytes);

    public string? GetResolvedPath(nint handle, string modelId) =>
        MumboCoreNative.GetResolvedModelPath(handle, modelId);
}

/// <summary>
/// Delegate used to fetch a model artifact over HTTPS mirrors into a temporary file path
/// and report download progress updates.
/// </summary>
public delegate Task<string> VoiceModelArtifactDownloader(
    VoiceModelEntry model,
    IReadOnlyList<string> candidateUrls,
    string destinationTempPath,
    IProgress<VoiceModelDownloadState>? progress,
    CancellationToken cancellationToken);

/// <summary>
/// Native P/Invoke adapter implementing <see cref="IVoiceAiBackend"/> over
/// <c>mumbo_core_model_registry_*</c> with strict redaction, constant-time SHA-256
/// verification, local-only voiceprint enrollment state tracking, and null/error safety.
/// </summary>
public sealed class NativeVoiceAiBackend : IVoiceAiBackend, IDisposable
{
    public const ulong DefaultMaxCacheBytes = 512UL * 1024UL * 1024UL;
    public const int SampleRateHz = 48_000;
    private const float ClippingThreshold = 0.999f;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private static readonly HttpClient SharedHttpClient = CreateHttpClient();

    private readonly object _sync = new();
    private readonly INativeModelRegistryInterop _registry;
    private readonly INativeNoiseSuppressionInterop _noiseSuppression;
    private readonly VoiceModelArtifactDownloader _downloader;
    private readonly Func<DateTimeOffset> _clock;
    private readonly string _cacheDirectory;
    private readonly Dictionary<string, VoiceModelEntry> _models = new(StringComparer.Ordinal);
    private readonly Dictionary<string, VoiceModelDownloadState> _downloads = new(StringComparer.Ordinal);
    private readonly Dictionary<string, CancellationTokenSource> _activeDownloads = new(StringComparer.Ordinal);

    private nint _registryHandle;
    private bool _disposed;
    private bool _nativeUnavailable;
    private IReadOnlyList<string> _customMirrorBaseUrls = [];
    private VoiceprintStatus _voiceprint = VoiceprintStatus.Empty;
    private VoiceprintStatus? _previousEnrolledVoiceprint;
    private VoiceAiTelemetrySnapshot _telemetry = new();
    private VoiceEnhancementTier _appliedTier = VoiceEnhancementTier.Standard;
    private bool _appliedPostVadAgcEnabled = true;
    private VoiceAiFallbackReason _appliedFallbackReason = VoiceAiFallbackReason.None;
    private NoiseSuppressionStatusSnapshot _lastNoiseSuppressionStatus = NoiseSuppressionStatusSnapshot.Unavailable;

    public NativeVoiceAiBackend(
        string? cacheDirectory = null,
        ulong maxCacheBytes = DefaultMaxCacheBytes,
        VoiceModelManifest? manifest = null,
        string? manifestJson = null,
        INativeModelRegistryInterop? registryInterop = null,
        VoiceModelArtifactDownloader? artifactDownloader = null,
        Func<DateTimeOffset>? clock = null,
        INativeNoiseSuppressionInterop? noiseSuppressionInterop = null)
    {
        _registry = registryInterop ?? MumboCoreModelRegistryInterop.Instance;
        _noiseSuppression = noiseSuppressionInterop ?? MumboVoiceNoiseSuppressionInterop.Instance;
        _downloader = artifactDownloader ?? DownloadFromHttpsMirrorsAsync;
        _clock = clock ?? (() => DateTimeOffset.UtcNow);
        _cacheDirectory = string.IsNullOrWhiteSpace(cacheDirectory)
            ? Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "Mumbo",
                "models")
            : cacheDirectory;

        IReadOnlyList<VoiceModelEntry> entries = manifest is not null
            ? manifest.Models
            : CreateCanonicalFallbackCatalog();

        for (int i = 0; i < entries.Count; i++)
        {
            RegisterModelLocked(entries[i]);
        }

        TryInitializeNativeRegistry(maxCacheBytes, manifestJson);
    }

    public bool IsNativeRegistryAvailable
    {
        get
        {
            lock (_sync)
            {
                return !_disposed && !_nativeUnavailable && _registryHandle != nint.Zero;
            }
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

    /// <summary>Latest snapshot reported by <c>mumbo_voice_noise_suppression_status_json</c>.</summary>
    public NoiseSuppressionStatusSnapshot LastNoiseSuppressionStatus
    {
        get { lock (_sync) { return _lastNoiseSuppressionStatus; } }
    }

    /// <summary>True strictly when RNNoise is currently processing live microphone frames.</summary>
    public bool IsRnnoiseActuallyActive => LastNoiseSuppressionStatus.IsRnnoiseActive;

    /// <summary>
    /// Forwards the noise-suppression toggle to the optional native export
    /// <c>mumbo_voice_set_noise_suppression</c>. Returns <see langword="false"/>
    /// gracefully when the symbol is unavailable or the handle is zero.
    /// </summary>
    public bool SetLiveNoiseSuppressionEnabled(nint voiceHandle, bool enabled)
    {
        if (voiceHandle == nint.Zero)
        {
            return false;
        }

        try
        {
            return _noiseSuppression.TrySetNoiseSuppression(voiceHandle, enabled, out int rc)
                && rc == MumboVoiceNative.StatusOk;
        }
        catch (Exception ex) when (IsNativeUnavailableException(ex))
        {
            return false;
        }
    }

    /// <summary>
    /// Queries the optional native export <c>mumbo_voice_noise_suppression_status_json</c>,
    /// sanitizes non-finite values, and caches the parsed snapshot. Returns
    /// <see cref="NoiseSuppressionStatusSnapshot.Unavailable"/> when the library,
    /// symbol, or handle is unavailable or the JSON payload is invalid.
    /// </summary>
    public NoiseSuppressionStatusSnapshot QueryLiveNoiseSuppressionStatus(nint voiceHandle)
    {
        NoiseSuppressionStatusSnapshot snapshot = NoiseSuppressionStatusSnapshot.Unavailable;
        if (voiceHandle != nint.Zero)
        {
            try
            {
                if (_noiseSuppression.TryGetNoiseSuppressionStatusJson(voiceHandle, out string? json)
                    && !string.IsNullOrWhiteSpace(json))
                {
                    snapshot = ParseNoiseSuppressionStatusJson(json);
                }
            }
            catch (Exception ex) when (IsNativeUnavailableException(ex))
            {
                snapshot = NoiseSuppressionStatusSnapshot.Unavailable;
            }
        }

        lock (_sync)
        {
            _lastNoiseSuppressionStatus = snapshot;
        }

        return snapshot;
    }

    /// <summary>Parses a JSON payload from <c>mumbo_voice_noise_suppression_status_json</c>.</summary>
    public static NoiseSuppressionStatusSnapshot ParseNoiseSuppressionStatusJson(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            return NoiseSuppressionStatusSnapshot.Unavailable;
        }

        try
        {
            NoiseSuppressionStatusSnapshot? parsed =
                JsonSerializer.Deserialize<NoiseSuppressionStatusSnapshot>(json, JsonOptions);
            if (parsed is null || string.IsNullOrWhiteSpace(parsed.ActiveBackend))
            {
                return NoiseSuppressionStatusSnapshot.Unavailable;
            }

            float safeRtf = float.IsFinite(parsed.RtfEma) && parsed.RtfEma >= 0f ? parsed.RtfEma : 0f;
            string backend = parsed.ActiveBackend.Trim().ToLowerInvariant();
            string reason = string.IsNullOrWhiteSpace(parsed.BypassReason)
                ? "unavailable"
                : parsed.BypassReason.Trim().ToLowerInvariant();
            return new NoiseSuppressionStatusSnapshot(
                ActiveBackend: backend,
                BypassReason: reason,
                RtfEma: safeRtf,
                FramesProcessed: parsed.FramesProcessed,
                SampleRateHz: parsed.SampleRateHz);
        }
        catch (JsonException)
        {
            return NoiseSuppressionStatusSnapshot.Unavailable;
        }
    }

    /// <summary>Updates custom HTTPS mirror base URLs used ahead of manifest defaults.</summary>
    public void SetCustomMirrorUrls(IReadOnlyList<string>? mirrorUrls)
    {
        var validated = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);
        if (mirrorUrls is not null)
        {
            for (int i = 0; i < mirrorUrls.Count; i++)
            {
                string? candidate = mirrorUrls[i];
                if (VoiceModelManifestValidator.IsValidHttpsMirrorUrl(candidate) && seen.Add(candidate!))
                {
                    validated.Add(candidate!);
                }
            }
        }

        lock (_sync)
        {
            _customMirrorBaseUrls = validated;
        }
    }

    /// <summary>Loads a validated manifest JSON into the native model registry.</summary>
    public int LoadManifestJson(string manifestJson)
    {
        if (string.IsNullOrWhiteSpace(manifestJson))
        {
            return MumboCoreNative.CoreErrInvalidInput;
        }

        VoiceModelManifestValidationResult validation = VoiceModelManifestValidator.Validate(manifestJson);
        if (!validation.IsValid || validation.Manifest is null)
        {
            return MumboCoreNative.CoreErrInvalidInput;
        }

        lock (_sync)
        {
            _models.Clear();
            foreach (VoiceModelEntry entry in validation.Manifest.Models)
            {
                RegisterModelLocked(entry);
            }

            if (_registryHandle == nint.Zero || _nativeUnavailable || _disposed)
            {
                return MumboCoreNative.CoreOk;
            }

            try
            {
                int rc = _registry.LoadManifestJson(_registryHandle, manifestJson);
                if (rc == MumboCoreNative.CoreOk)
                {
                    RefreshStatesFromNativeLocked();
                }

                return rc;
            }
            catch (Exception ex) when (IsNativeUnavailableException(ex))
            {
                _nativeUnavailable = true;
                return MumboCoreNative.CoreErrInternal;
            }
        }
    }

    /// <summary>Updates the native cache size limit in bytes.</summary>
    public int SetCacheLimit(ulong maxCacheBytes)
    {
        lock (_sync)
        {
            if (_registryHandle == nint.Zero || _nativeUnavailable || _disposed)
            {
                return MumboCoreNative.CoreErrNull;
            }

            try
            {
                int rc = _registry.SetCacheLimit(_registryHandle, maxCacheBytes);
                if (rc == MumboCoreNative.CoreOk)
                {
                    RefreshStatesFromNativeLocked();
                }

                return rc;
            }
            catch (Exception ex) when (IsNativeUnavailableException(ex))
            {
                _nativeUnavailable = true;
                return MumboCoreNative.CoreErrInternal;
            }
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
            RefreshStatesFromNativeLocked();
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
            if (!_activeDownloads.ContainsKey(modelId) && TryReadSingleNativeStateLocked(modelId, out VoiceModelDownloadState? nativeState) && nativeState is not null)
            {
                _downloads[modelId] = nativeState;
                return nativeState;
            }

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
        IReadOnlyList<string> candidateUrls;

        lock (_sync)
        {
            if (_disposed)
            {
                var disposedState = new VoiceModelDownloadState(
                    ModelId: modelId,
                    Phase: VoiceModelDownloadPhase.Failed,
                    ErrorCode: "backend_disposed",
                    ErrorMessage: "Voice AI backend has been disposed.");
                progress?.Report(disposedState);
                return disposedState;
            }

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

            candidateUrls = BuildCandidateMirrorUrlsLocked(entry);
            if (candidateUrls.Count == 0)
            {
                var noMirrors = new VoiceModelDownloadState(
                    ModelId: modelId,
                    Phase: VoiceModelDownloadPhase.Failed,
                    TotalBytes: entry.SizeBytes,
                    ErrorCode: "invalid_mirror_url",
                    ErrorMessage: "No valid HTTPS mirror URLs are configured for this model.");
                _downloads[modelId] = noMirrors;
                progress?.Report(noMirrors);
                return noMirrors;
            }

            if (_activeDownloads.Remove(modelId, out CancellationTokenSource? existing))
            {
                replacedCts = existing;
            }

            linkedCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            _activeDownloads[modelId] = linkedCts;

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

        string tempPath = Path.Combine(_cacheDirectory, $".{modelId}.{Guid.NewGuid():N}.part");
        bool downloadStageActive = true;
        try
        {
            Directory.CreateDirectory(_cacheDirectory);

            var relayProgress = new SynchronousRelayProgress(state =>
            {
                bool shouldForward = false;
                lock (_sync)
                {
                    if (downloadStageActive
                        && _activeDownloads.TryGetValue(modelId, out CancellationTokenSource? current)
                        && ReferenceEquals(current, linkedCts)
                        && !linkedCts.IsCancellationRequested)
                    {
                        _downloads[modelId] = state;
                        shouldForward = true;
                    }
                }

                if (shouldForward)
                {
                    progress?.Report(state);
                }
            });

            string downloadedFile = await _downloader(entry, candidateUrls, tempPath, relayProgress, linkedCts.Token)
                .ConfigureAwait(false);
            lock (_sync)
            {
                downloadStageActive = false;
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

            VoiceModelDownloadState finalState = VerifyAndInstallFile(entry, downloadedFile);
            lock (_sync)
            {
                _downloads[modelId] = finalState;
            }

            progress?.Report(finalState);
            return finalState;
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
        catch (Exception ex)
        {
            var failed = new VoiceModelDownloadState(
                ModelId: modelId,
                Phase: VoiceModelDownloadPhase.Failed,
                BytesDownloaded: 0,
                TotalBytes: entry.SizeBytes,
                Progress: 0.0,
                ErrorCode: "download_failed",
                ErrorMessage: VoiceAiRedaction.SanitizeMessage(ex.Message));
            lock (_sync)
            {
                _downloads[modelId] = failed;
            }

            progress?.Report(failed);
            return failed;
        }
        finally
        {
            TryDeleteFileQuietly(tempPath);
            lock (_sync)
            {
                downloadStageActive = false;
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

            if (_registryHandle != nint.Zero && !_nativeUnavailable && !_disposed)
            {
                try
                {
                    int rc = _registry.Uninstall(_registryHandle, modelId);
                    if (rc != MumboCoreNative.CoreOk && rc != MumboCoreNative.CoreErrNotFound)
                    {
                        (string code, string msg) = MapRegistryError(rc);
                        _downloads[modelId] = _downloads.TryGetValue(modelId, out VoiceModelDownloadState? current)
                            ? current with { ErrorCode = code, ErrorMessage = msg }
                            : new VoiceModelDownloadState(modelId, VoiceModelDownloadPhase.Failed, 0, entry.SizeBytes, 0.0, code, msg);
                        return false;
                    }
                }
                catch (Exception ex) when (IsNativeUnavailableException(ex))
                {
                    _nativeUnavailable = true;
                }
            }

            _downloads[modelId] = VoiceModelDownloadState.NotInstalled(modelId, entry.SizeBytes);
        }

        if (cts is not null)
        {
            TryCancelSafely(cts);
        }

        return true;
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
        // Strictly compute duration/clipping metadata without retaining or logging raw audio or embeddings.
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

    public void Dispose()
    {
        List<CancellationTokenSource> toCancel;
        nint handleToDestroy;
        lock (_sync)
        {
            if (_disposed)
            {
                return;
            }

            _disposed = true;
            toCancel = [.. _activeDownloads.Values];
            _activeDownloads.Clear();
            handleToDestroy = _registryHandle;
            _registryHandle = nint.Zero;
        }

        foreach (CancellationTokenSource cts in toCancel)
        {
            TryCancelSafely(cts);
        }

        if (handleToDestroy != nint.Zero && !_nativeUnavailable)
        {
            try
            {
                _registry.Destroy(handleToDestroy);
            }
            catch (Exception ex) when (IsNativeUnavailableException(ex))
            {
                // Ignore missing native library during teardown.
            }
        }
    }

    /// <summary>Maps a <c>MUMBO_CORE_ERR_*</c> return code into a redacted error code and message.</summary>
    public static (string ErrorCode, string ErrorMessage) MapRegistryError(int statusCode) => statusCode switch
    {
        MumboCoreNative.CoreOk => ("ok", string.Empty),
        MumboCoreNative.CoreErrNull => ("null_argument", "A required native model registry argument was missing."),
        MumboCoreNative.CoreErrInvalidInput => ("invalid_input", "Invalid model identifier or manifest input."),
        MumboCoreNative.CoreErrNotFound => ("model_not_found", "Requested model was not found in the registry."),
        MumboCoreNative.CoreErrChecksum => ("checksum_mismatch", "Downloaded model failed SHA-256 integrity verification."),
        MumboCoreNative.CoreErrQuota => ("cache_quota_exceeded", "Model cache quota exceeded. Free space or clear cached models and retry."),
        MumboCoreNative.CoreErrInUse => ("model_in_use", "Model is currently in use and cannot be uninstalled."),
        MumboCoreNative.CoreErrIo => ("io_error", "Local model cache I/O error occurred."),
        _ => ("native_error", "Native model registry operation failed."),
    };

    private void TryInitializeNativeRegistry(ulong maxCacheBytes, string? manifestJson)
    {
        try
        {
            Directory.CreateDirectory(_cacheDirectory);
            _registryHandle = _registry.Create(_cacheDirectory, maxCacheBytes);
            if (_registryHandle != nint.Zero && !string.IsNullOrWhiteSpace(manifestJson))
            {
                int rc = _registry.LoadManifestJson(_registryHandle, manifestJson);
                if (rc == MumboCoreNative.CoreOk)
                {
                    RefreshStatesFromNativeLocked();
                }
            }
        }
        catch (Exception ex) when (IsNativeUnavailableException(ex) || ex is IOException or UnauthorizedAccessException)
        {
            _nativeUnavailable = true;
            _registryHandle = nint.Zero;
        }
    }

    private VoiceModelDownloadState VerifyAndInstallFile(VoiceModelEntry entry, string sourceFilePath)
    {
        lock (_sync)
        {
            if (_registryHandle != nint.Zero && !_nativeUnavailable && !_disposed)
            {
                try
                {
                    int rc = _registry.InstallFromFile(_registryHandle, entry.Id, sourceFilePath);
                    if (rc == MumboCoreNative.CoreOk)
                    {
                        return new VoiceModelDownloadState(
                            ModelId: entry.Id,
                            Phase: VoiceModelDownloadPhase.Installed,
                            BytesDownloaded: entry.SizeBytes,
                            TotalBytes: entry.SizeBytes,
                            Progress: 1.0);
                    }

                    (string code, string msg) = MapRegistryError(rc);
                    return new VoiceModelDownloadState(
                        ModelId: entry.Id,
                        Phase: VoiceModelDownloadPhase.Failed,
                        BytesDownloaded: 0,
                        TotalBytes: entry.SizeBytes,
                        Progress: 0.0,
                        ErrorCode: code,
                        ErrorMessage: VoiceAiRedaction.SanitizeMessage(msg));
                }
                catch (Exception ex) when (IsNativeUnavailableException(ex))
                {
                    _nativeUnavailable = true;
                }
            }
        }

        // Managed constant-time SHA-256 fallback when native DLL is not loaded (e.g., offline dev environment).
        if (!File.Exists(sourceFilePath))
        {
            return new VoiceModelDownloadState(
                ModelId: entry.Id,
                Phase: VoiceModelDownloadPhase.Failed,
                TotalBytes: entry.SizeBytes,
                ErrorCode: "io_error",
                ErrorMessage: "Downloaded model artifact could not be read for verification.");
        }

        byte[] expectedBytes = Convert.FromHexString(entry.Sha256);
        byte[] actualBytes;
        using (FileStream fs = File.OpenRead(sourceFilePath))
        {
            actualBytes = SHA256.HashData(fs);
        }

        if (!CryptographicOperations.FixedTimeEquals(actualBytes, expectedBytes))
        {
            return new VoiceModelDownloadState(
                ModelId: entry.Id,
                Phase: VoiceModelDownloadPhase.Failed,
                TotalBytes: entry.SizeBytes,
                ErrorCode: "checksum_mismatch",
                ErrorMessage: "Downloaded model failed SHA-256 integrity verification.");
        }

        return new VoiceModelDownloadState(
            ModelId: entry.Id,
            Phase: VoiceModelDownloadPhase.Installed,
            BytesDownloaded: entry.SizeBytes,
            TotalBytes: entry.SizeBytes,
            Progress: 1.0);
    }

    private void RefreshStatesFromNativeLocked()
    {
        if (_registryHandle == nint.Zero || _nativeUnavailable || _disposed)
        {
            return;
        }

        try
        {
            string? json = _registry.ListJson(_registryHandle);
            if (string.IsNullOrWhiteSpace(json))
            {
                return;
            }

            List<NativeModelStatusDto>? items = JsonSerializer.Deserialize<List<NativeModelStatusDto>>(json, JsonOptions);
            if (items is null)
            {
                return;
            }

            foreach (NativeModelStatusDto dto in items)
            {
                if (!VoiceModelManifestValidator.IsValidModelId(dto.Id) || _activeDownloads.ContainsKey(dto.Id))
                {
                    continue;
                }

                _downloads[dto.Id] = MapNativeDtoToState(dto);
            }
        }
        catch (Exception ex) when (IsNativeUnavailableException(ex) || ex is JsonException)
        {
            if (IsNativeUnavailableException(ex))
            {
                _nativeUnavailable = true;
            }
        }
    }

    private bool TryReadSingleNativeStateLocked(string modelId, out VoiceModelDownloadState? state)
    {
        state = null;
        if (_registryHandle == nint.Zero || _nativeUnavailable || _disposed)
        {
            return false;
        }

        try
        {
            string? json = _registry.GetStatusJson(_registryHandle, modelId);
            if (string.IsNullOrWhiteSpace(json))
            {
                return false;
            }

            NativeModelStatusDto? dto = JsonSerializer.Deserialize<NativeModelStatusDto>(json, JsonOptions);
            if (dto is null || !VoiceModelManifestValidator.IsValidModelId(dto.Id))
            {
                return false;
            }

            state = MapNativeDtoToState(dto);
            return true;
        }
        catch (Exception ex) when (IsNativeUnavailableException(ex) || ex is JsonException)
        {
            if (IsNativeUnavailableException(ex))
            {
                _nativeUnavailable = true;
            }

            return false;
        }
    }

    private static VoiceModelDownloadState MapNativeDtoToState(NativeModelStatusDto dto)
    {
        VoiceModelDownloadPhase phase = dto.State?.ToLowerInvariant() switch
        {
            "installed" => VoiceModelDownloadPhase.Installed,
            "downloading" => VoiceModelDownloadPhase.Downloading,
            "verifying" => VoiceModelDownloadPhase.Verifying,
            "failed" => VoiceModelDownloadPhase.Failed,
            "cancelled" => VoiceModelDownloadPhase.Cancelled,
            _ => VoiceModelDownloadPhase.NotInstalled,
        };

        long totalBytes = dto.SizeBytes > long.MaxValue ? long.MaxValue : (long)dto.SizeBytes;
        long bytesDownloaded = phase == VoiceModelDownloadPhase.Installed
            ? totalBytes
            : dto.Progress is not null
                ? (dto.Progress.BytesDownloaded > long.MaxValue ? long.MaxValue : (long)dto.Progress.BytesDownloaded)
                : (dto.InstalledBytes > long.MaxValue ? long.MaxValue : (long)dto.InstalledBytes);

        double ratio = phase == VoiceModelDownloadPhase.Installed
            ? 1.0
            : totalBytes > 0
                ? Math.Clamp((double)bytesDownloaded / totalBytes, 0.0, 1.0)
                : 0.0;

        string? errorCode = string.IsNullOrWhiteSpace(dto.LastErrorCode) ? null : dto.LastErrorCode.Trim();
        string? errorMessage = errorCode is null ? null : VoiceAiRedaction.SanitizeMessage($"Model registry error: {errorCode}");

        return new VoiceModelDownloadState(
            ModelId: dto.Id,
            Phase: phase,
            BytesDownloaded: bytesDownloaded,
            TotalBytes: totalBytes,
            Progress: ratio,
            ErrorCode: errorCode,
            ErrorMessage: errorMessage);
    }

    private IReadOnlyList<string> BuildCandidateMirrorUrlsLocked(VoiceModelEntry entry)
    {
        var urls = new List<string>();
        var seen = new HashSet<string>(StringComparer.Ordinal);

        string artifactName = ExtractSafeArtifactName(entry);
        for (int i = 0; i < _customMirrorBaseUrls.Count; i++)
        {
            string baseUrl = _customMirrorBaseUrls[i].TrimEnd('/');
            string composed = $"{baseUrl}/{artifactName}";
            if (VoiceModelManifestValidator.IsValidHttpsMirrorUrl(composed) && seen.Add(composed))
            {
                urls.Add(composed);
            }
        }

        for (int i = 0; i < entry.MirrorUrls.Count; i++)
        {
            string candidate = entry.MirrorUrls[i];
            if (VoiceModelManifestValidator.IsValidHttpsMirrorUrl(candidate) && seen.Add(candidate))
            {
                urls.Add(candidate);
            }
        }

        return urls;
    }

    private static string ExtractSafeArtifactName(VoiceModelEntry entry)
    {
        if (entry.MirrorUrls.Count > 0 && Uri.TryCreate(entry.MirrorUrls[0], UriKind.Absolute, out Uri? firstUri))
        {
            string lastSegment = Path.GetFileName(firstUri.AbsolutePath);
            if (!string.IsNullOrWhiteSpace(lastSegment) && !lastSegment.Contains("..", StringComparison.Ordinal))
            {
                return lastSegment;
            }
        }

        return $"{entry.Id}.bin";
    }

    private static async Task<string> DownloadFromHttpsMirrorsAsync(
        VoiceModelEntry model,
        IReadOnlyList<string> candidateUrls,
        string destinationTempPath,
        IProgress<VoiceModelDownloadState>? progress,
        CancellationToken cancellationToken)
    {
        Exception? lastError = null;
        for (int i = 0; i < candidateUrls.Count; i++)
        {
            string url = candidateUrls[i];
            if (!VoiceModelManifestValidator.IsValidHttpsMirrorUrl(url))
            {
                continue;
            }

            try
            {
                using var request = new HttpRequestMessage(HttpMethod.Get, url);
                using HttpResponseMessage response = await SharedHttpClient
                    .SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken)
                    .ConfigureAwait(false);

                if (response.RequestMessage?.RequestUri is { } finalUri
                    && !string.Equals(finalUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
                {
                    throw new InvalidOperationException("Redirected mirror URL must use HTTPS.");
                }

                response.EnsureSuccessStatusCode();

                long totalBytes = response.Content.Headers.ContentLength ?? model.SizeBytes;
                await using Stream remote = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
                await using var local = new FileStream(destinationTempPath, FileMode.Create, FileAccess.Write, FileShare.None, 81_920, useAsync: true);

                byte[] buffer = new byte[81_920];
                long received = 0;
                int bytesRead;
                while ((bytesRead = await remote.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
                {
                    await local.WriteAsync(buffer.AsMemory(0, bytesRead), cancellationToken).ConfigureAwait(false);
                    received += bytesRead;
                    double ratio = totalBytes > 0 ? Math.Clamp((double)received / totalBytes, 0.0, 1.0) : 0.0;
                    progress?.Report(new VoiceModelDownloadState(
                        ModelId: model.Id,
                        Phase: VoiceModelDownloadPhase.Downloading,
                        BytesDownloaded: received,
                        TotalBytes: totalBytes,
                        Progress: ratio));
                }

                return destinationTempPath;
            }
            catch (OperationCanceledException)
            {
                throw;
            }
            catch (Exception ex)
            {
                lastError = new InvalidOperationException(
                    $"Mirror download failed from {VoiceAiRedaction.RedactUrl(url)}: {VoiceAiRedaction.SanitizeMessage(ex.Message)}");
            }
        }

        throw lastError ?? new InvalidOperationException("All configured HTTPS mirrors failed.");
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

    private static HttpClient CreateHttpClient()
    {
        var handler = new HttpClientHandler
        {
            AllowAutoRedirect = true,
            MaxAutomaticRedirections = 3,
        };
        return new HttpClient(handler)
        {
            Timeout = TimeSpan.FromMinutes(5),
        };
    }

    private static bool IsNativeUnavailableException(Exception ex) =>
        ex is DllNotFoundException or EntryPointNotFoundException or BadImageFormatException;

    private static void TryCancelSafely(CancellationTokenSource cts)
    {
        try
        {
            cts.Cancel();
        }
        catch (ObjectDisposedException)
        {
            // Already disposed.
        }
    }

    private static void TryDeleteFileQuietly(string path)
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
            // Best-effort cleanup.
        }
    }

    /// <summary>Canonical ADR 0006 model catalog fallback when no manifest file has been loaded yet.</summary>
    public static IReadOnlyList<VoiceModelEntry> CreateCanonicalFallbackCatalog() =>
    [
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
            MirrorUrls: ["https://models.mumbo.dev/voice/v1/rnnoise.builtin.v1.bin"],
            SampleRateHz: 48_000,
            HopSamples: 480,
            LookaheadSamples: 0,
            MinClientVersion: "0.1.0",
            Capabilities: new VoiceModelCapabilities(false, false, true, true, false, true, true)),
        new(
            Id: VoiceModelIds.DeepFilterNet3Standard48k,
            DisplayName: "DeepFilterNet3 Standard (48 kHz)",
            Family: "deepfilternet3",
            Tier: VoiceModelTier.Standard,
            Runtime: VoiceModelRuntime.Tract,
            Format: VoiceModelFormat.TarGz,
            License: "Apache-2.0",
            SizeBytes: 9_437_184,
            ChecksumAlgorithm: "sha256",
            Sha256: "2222222222222222222222222222222222222222222222222222222222222222",
            MirrorUrls: ["https://models.mumbo.dev/voice/v1/deepfilternet3.standard.48k.tar.gz"],
            SampleRateHz: 48_000,
            HopSamples: 480,
            LookaheadSamples: 480,
            MinClientVersion: "0.1.0",
            Capabilities: new VoiceModelCapabilities(false, false, false, true, false, true, false)),
        new(
            Id: VoiceModelIds.SileroVadV5,
            DisplayName: "Silero VAD v5 (16 kHz Adapter)",
            Family: "silero_vad",
            Tier: VoiceModelTier.BvcL1,
            Runtime: VoiceModelRuntime.OnnxRuntime,
            Format: VoiceModelFormat.Onnx,
            License: "MIT",
            SizeBytes: 2_306_867,
            ChecksumAlgorithm: "sha256",
            Sha256: "3333333333333333333333333333333333333333333333333333333333333333",
            MirrorUrls: ["https://models.mumbo.dev/voice/v1/silero.vad.v5.onnx"],
            SampleRateHz: 16_000,
            HopSamples: 512,
            LookaheadSamples: 0,
            MinClientVersion: "0.1.0",
            Capabilities: new VoiceModelCapabilities(false, false, true, true, true, true, false)),
        new(
            Id: VoiceModelIds.BvcSpeakerCampplusV1,
            DisplayName: "CAM++ Speaker Verification (L2a)",
            Family: "bvc_speaker",
            Tier: VoiceModelTier.BvcL2a,
            Runtime: VoiceModelRuntime.OnnxRuntime,
            Format: VoiceModelFormat.Onnx,
            License: "Apache-2.0",
            SizeBytes: 18_874_368,
            ChecksumAlgorithm: "sha256",
            Sha256: "4444444444444444444444444444444444444444444444444444444444444444",
            MirrorUrls: ["https://models.mumbo.dev/voice/v1/bvc.speaker.campplus.v1.onnx"],
            SampleRateHz: 16_000,
            HopSamples: 480,
            LookaheadSamples: 0,
            MinClientVersion: "0.1.0",
            Capabilities: new VoiceModelCapabilities(false, true, true, true, true, true, false)),
        new(
            Id: VoiceModelIds.BvcTseStreamingV1,
            DisplayName: "Streaming Target Speaker Extraction (L2b)",
            Family: "bvc_tse",
            Tier: VoiceModelTier.BvcL2bTse,
            Runtime: VoiceModelRuntime.OnnxRuntime,
            Format: VoiceModelFormat.Onnx,
            License: "Apache-2.0",
            SizeBytes: 29_360_128,
            ChecksumAlgorithm: "sha256",
            Sha256: "5555555555555555555555555555555555555555555555555555555555555555",
            MirrorUrls: ["https://models.mumbo.dev/voice/v1/bvc.tse.streaming.v1.onnx"],
            SampleRateHz: 48_000,
            HopSamples: 480,
            LookaheadSamples: 480,
            MinClientVersion: "0.1.0",
            Capabilities: new VoiceModelCapabilities(false, true, true, true, false, true, false)),
    ];

    private sealed class NativeDownloadProgressDto
    {
        [JsonPropertyName("bytes_downloaded")]
        public ulong BytesDownloaded { get; set; }

        [JsonPropertyName("total_bytes")]
        public ulong TotalBytes { get; set; }
    }

    private sealed class NativeModelStatusDto
    {
        [JsonPropertyName("id")]
        public string Id { get; set; } = string.Empty;

        [JsonPropertyName("size_bytes")]
        public ulong SizeBytes { get; set; }

        [JsonPropertyName("state")]
        public string? State { get; set; }

        [JsonPropertyName("installed_bytes")]
        public ulong InstalledBytes { get; set; }

        [JsonPropertyName("last_error_code")]
        public string? LastErrorCode { get; set; }

        [JsonPropertyName("progress")]
        public NativeDownloadProgressDto? Progress { get; set; }
    }

    private sealed class SynchronousRelayProgress(Action<VoiceModelDownloadState> onReport)
        : IProgress<VoiceModelDownloadState>
    {
        public void Report(VoiceModelDownloadState value) => onReport(value);
    }
}
