using System.Security.Cryptography;
using System.Text;
using Mumbo.Core.Interop;
using Mumbo.Core.VoiceAi;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class VoiceAiNativeAdapterTests
{
    private static readonly DateTimeOffset FixedNow = new(2026, 12, 25, 12, 0, 0, TimeSpan.Zero);

    private sealed class FakeNativeRegistryInterop : INativeModelRegistryInterop
    {
        public bool ThrowDllNotFound { get; set; }
        public int NextInstallResult { get; set; } = MumboCoreNative.CoreOk;
        public int NextUninstallResult { get; set; } = MumboCoreNative.CoreOk;
        public int NextCacheLimitResult { get; set; } = MumboCoreNative.CoreOk;
        public string? ListJsonPayload { get; set; }
        public Dictionary<string, string> StatusJsonById { get; } = new(StringComparer.Ordinal);
        public int DestroyCallCount { get; private set; }
        public List<string> InstalledModelIds { get; } = [];
        public List<string> UninstalledModelIds { get; } = [];

        public nint Create(string cacheDir, ulong maxCacheBytes)
        {
            if (ThrowDllNotFound)
            {
                throw new DllNotFoundException("mumbo_core");
            }

            return new nint(42);
        }

        public void Destroy(nint handle)
        {
            if (handle != nint.Zero)
            {
                DestroyCallCount++;
            }
        }

        public int LoadManifestJson(nint handle, string manifestJson) => MumboCoreNative.CoreOk;

        public string? ListJson(nint handle) => ListJsonPayload;

        public string? GetStatusJson(nint handle, string modelId) =>
            StatusJsonById.TryGetValue(modelId, out string? json) ? json : null;

        public int VerifySha256File(string filePath, string expectedSha256Hex) => MumboCoreNative.CoreOk;

        public int InstallFromFile(nint handle, string modelId, string sourcePath)
        {
            if (NextInstallResult == MumboCoreNative.CoreOk)
            {
                InstalledModelIds.Add(modelId);
            }

            return NextInstallResult;
        }

        public int Uninstall(nint handle, string modelId)
        {
            if (NextUninstallResult == MumboCoreNative.CoreOk)
            {
                UninstalledModelIds.Add(modelId);
            }

            return NextUninstallResult;
        }

        public int SetCacheLimit(nint handle, ulong maxCacheBytes) => NextCacheLimitResult;

        public string? GetResolvedPath(nint handle, string modelId) => null;
    }

    private static string CreateTempDir()
    {
        string path = Path.Combine(Path.GetTempPath(), $"mumbo-voiceai-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(path);
        return path;
    }

    private static VoiceModelManifest CreateSingleModelManifest(string modelId, byte[] artifactBytes)
    {
        string sha256 = Convert.ToHexString(SHA256.HashData(artifactBytes)).ToLowerInvariant();
        var entry = new VoiceModelEntry(
            Id: modelId,
            DisplayName: "Test Model",
            Family: "deepfilternet3",
            Tier: VoiceModelTier.Standard,
            Runtime: VoiceModelRuntime.Tract,
            Format: VoiceModelFormat.TarGz,
            License: "Apache-2.0",
            SizeBytes: artifactBytes.Length,
            ChecksumAlgorithm: "sha256",
            Sha256: sha256,
            MirrorUrls: ["https://models.example.invalid/v1/test-model.tar.gz"],
            SampleRateHz: 48_000,
            HopSamples: 480,
            LookaheadSamples: 480,
            MinClientVersion: "0.1.0",
            Capabilities: new VoiceModelCapabilities(false, false, false, true, false, true, false));
        return new VoiceModelManifest(
            SchemaVersion: 1,
            GeneratedAt: FixedNow,
            DefaultMirrorUrls: ["https://models.example.invalid/v1"],
            Models: [entry]);
    }

    [Theory]
    [InlineData(MumboCoreNative.CoreErrChecksum, "checksum_mismatch")]
    [InlineData(MumboCoreNative.CoreErrQuota, "cache_quota_exceeded")]
    [InlineData(MumboCoreNative.CoreErrInUse, "model_in_use")]
    [InlineData(MumboCoreNative.CoreErrNotFound, "model_not_found")]
    [InlineData(MumboCoreNative.CoreErrInvalidInput, "invalid_input")]
    [InlineData(MumboCoreNative.CoreErrIo, "io_error")]
    [InlineData(MumboCoreNative.CoreErrInternal, "native_error")]
    public void MapRegistryErrorMapsAllNativeErrorCodesCleanly(int nativeCode, string expectedCode)
    {
        (string code, string message) = NativeVoiceAiBackend.MapRegistryError(nativeCode);
        Assert.Equal(expectedCode, code);
        Assert.False(string.IsNullOrWhiteSpace(message));
        Assert.DoesNotContain(":\\", message, StringComparison.Ordinal);
        Assert.DoesNotContain("/home/", message, StringComparison.Ordinal);
    }

    [Fact]
    public void NullAndZeroHandleGuardsInMumboCoreNativeDoNotInvokeNativeCode()
    {
        Assert.Equal(nint.Zero, MumboCoreNative.CreateModelRegistryHandle(string.Empty, 1024));
        MumboCoreNative.DestroyModelRegistryHandle(nint.Zero);
        Assert.Equal(MumboCoreNative.CoreErrNull, MumboCoreNative.LoadModelRegistryManifestJson(nint.Zero, "{}"));
        Assert.Null(MumboCoreNative.ListModelRegistryJson(nint.Zero));
        Assert.Null(MumboCoreNative.GetModelRegistryStatusJson(nint.Zero, VoiceModelIds.DeepFilterNet3Standard48k));
        Assert.Equal(MumboCoreNative.CoreErrNull, MumboCoreNative.VerifyModelFileSha256("", ""));
        Assert.Equal(MumboCoreNative.CoreErrNull, MumboCoreNative.InstallModelFromFile(nint.Zero, "id", "path"));
        Assert.Equal(MumboCoreNative.CoreErrNull, MumboCoreNative.UninstallModel(nint.Zero, "id"));
        Assert.Equal(MumboCoreNative.CoreErrNull, MumboCoreNative.SetModelRegistryCacheLimit(nint.Zero, 1024));
        Assert.Null(MumboCoreNative.GetResolvedModelPath(nint.Zero, "id"));
    }

    [Fact]
    public async Task DownloadInstallsViaNativeRegistryAndRedactsErrors()
    {
        string tempDir = CreateTempDir();
        try
        {
            byte[] payload = Encoding.UTF8.GetBytes("synthetic-model-bytes");
            VoiceModelManifest manifest = CreateSingleModelManifest(VoiceModelIds.DeepFilterNet3Standard48k, payload);
            var interop = new FakeNativeRegistryInterop();

            using var backend = new NativeVoiceAiBackend(
                cacheDirectory: tempDir,
                manifest: manifest,
                registryInterop: interop,
                artifactDownloader: async (model, urls, destPath, progress, ct) =>
                {
                    await File.WriteAllBytesAsync(destPath, payload, ct);
                    progress?.Report(new VoiceModelDownloadState(model.Id, VoiceModelDownloadPhase.Downloading, payload.Length, payload.Length, 1.0));
                    return destPath;
                },
                clock: () => FixedNow);

            Assert.True(backend.IsNativeRegistryAvailable);

            VoiceModelDownloadState state = await backend.StartDownloadAsync(VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal(VoiceModelDownloadPhase.Installed, state.Phase);
            Assert.Contains(VoiceModelIds.DeepFilterNet3Standard48k, interop.InstalledModelIds);

            // Simulate checksum error from native registry.
            interop.NextInstallResult = MumboCoreNative.CoreErrChecksum;
            VoiceModelDownloadState checksumFailed = await backend.StartDownloadAsync(VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal(VoiceModelDownloadPhase.Failed, checksumFailed.Phase);
            Assert.Equal("checksum_mismatch", checksumFailed.ErrorCode);

            // Simulate in-use error on uninstall.
            interop.NextUninstallResult = MumboCoreNative.CoreErrInUse;
            Assert.False(backend.DeleteModel(VoiceModelIds.DeepFilterNet3Standard48k));
            Assert.Equal("model_in_use", backend.GetDownloadState(VoiceModelIds.DeepFilterNet3Standard48k).ErrorCode);

            // Successful uninstall.
            interop.NextUninstallResult = MumboCoreNative.CoreOk;
            Assert.True(backend.DeleteModel(VoiceModelIds.DeepFilterNet3Standard48k));
            Assert.Equal(VoiceModelDownloadPhase.NotInstalled, backend.GetDownloadState(VoiceModelIds.DeepFilterNet3Standard48k).Phase);
        }
        finally
        {
            Directory.Delete(tempDir, recursive: true);
        }
    }

    [Fact]
    public async Task ManagedSha256FallbackWorksWhenNativeDllIsUnavailable()
    {
        string tempDir = CreateTempDir();
        try
        {
            byte[] payload = Encoding.UTF8.GetBytes("verified-offline-weights");
            VoiceModelManifest manifest = CreateSingleModelManifest(VoiceModelIds.DeepFilterNet3Standard48k, payload);
            var interop = new FakeNativeRegistryInterop { ThrowDllNotFound = true };

            using var backend = new NativeVoiceAiBackend(
                cacheDirectory: tempDir,
                manifest: manifest,
                registryInterop: interop,
                artifactDownloader: async (_, _, destPath, _, ct) =>
                {
                    await File.WriteAllBytesAsync(destPath, payload, ct);
                    return destPath;
                },
                clock: () => FixedNow);

            Assert.False(backend.IsNativeRegistryAvailable);

            VoiceModelDownloadState ok = await backend.StartDownloadAsync(VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal(VoiceModelDownloadPhase.Installed, ok.Phase);

            // Corrupt download should fail constant-time SHA-256 verification.
            using var badBackend = new NativeVoiceAiBackend(
                cacheDirectory: tempDir,
                manifest: manifest,
                registryInterop: interop,
                artifactDownloader: async (_, _, destPath, _, ct) =>
                {
                    await File.WriteAllBytesAsync(destPath, Encoding.UTF8.GetBytes("tampered"), ct);
                    return destPath;
                });

            VoiceModelDownloadState bad = await badBackend.StartDownloadAsync(VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal(VoiceModelDownloadPhase.Failed, bad.Phase);
            Assert.Equal("checksum_mismatch", bad.ErrorCode);
        }
        finally
        {
            Directory.Delete(tempDir, recursive: true);
        }
    }

    [Fact]
    public async Task DownloaderExceptionsAreStrictlyRedacted()
    {
        string tempDir = CreateTempDir();
        try
        {
            byte[] payload = Encoding.UTF8.GetBytes("x");
            VoiceModelManifest manifest = CreateSingleModelManifest(VoiceModelIds.DeepFilterNet3Standard48k, payload);
            var interop = new FakeNativeRegistryInterop();

            using var backend = new NativeVoiceAiBackend(
                cacheDirectory: tempDir,
                manifest: manifest,
                registryInterop: interop,
                artifactDownloader: (_, _, _, _, _) =>
                    throw new IOException(@"Failed reading C:\Users\alice\secret\model.bin from https://user:secretpass@mirror.example.com/m.bin?token=topsecret123"));

            VoiceModelDownloadState failed = await backend.StartDownloadAsync(VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal(VoiceModelDownloadPhase.Failed, failed.Phase);
            Assert.NotNull(failed.ErrorMessage);
            Assert.DoesNotContain("alice", failed.ErrorMessage, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain("secretpass", failed.ErrorMessage, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain("topsecret123", failed.ErrorMessage, StringComparison.OrdinalIgnoreCase);
        }
        finally
        {
            Directory.Delete(tempDir, recursive: true);
        }
    }

    [Fact]
    public void ParsesNativeModelStatusJsonAndDisposesIdempotently()
    {
        string tempDir = CreateTempDir();
        try
        {
            var interop = new FakeNativeRegistryInterop
            {
                ListJsonPayload = """
                [
                  {
                    "id": "deepfilternet3.standard.48k",
                    "size_bytes": 1000,
                    "state": "installed",
                    "installed_bytes": 1000
                  }
                ]
                """,
            };

            var backend = new NativeVoiceAiBackend(cacheDirectory: tempDir, registryInterop: interop);
            IReadOnlyList<VoiceModelDownloadState> states = backend.GetDownloadStates();
            VoiceModelDownloadState df = Assert.Single(states, s => s.ModelId == VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal(VoiceModelDownloadPhase.Installed, df.Phase);
            Assert.Equal(1.0, df.Progress);

            backend.Dispose();
            backend.Dispose();
            Assert.Equal(1, interop.DestroyCallCount);
        }
        finally
        {
            Directory.Delete(tempDir, recursive: true);
        }
    }

    [Fact]
    public void VoiceprintEnrollmentAndTelemetryGuardsAreLocalOnlyAndSanitized()
    {
        string tempDir = CreateTempDir();
        try
        {
            var interop = new FakeNativeRegistryInterop { ThrowDllNotFound = true };
            using var backend = new NativeVoiceAiBackend(cacheDirectory: tempDir, registryInterop: interop, clock: () => FixedNow);

            VoiceprintStatus started = backend.StartEnrollment();
            Assert.Equal(VoiceprintEnrollmentPhase.Capturing, started.Phase);

            // 6 seconds at 48 kHz mono = 288,000 samples.
            float[] frame = new float[48_000];
            for (int i = 0; i < 6; i++)
            {
                VoiceprintStatus step = backend.PushEnrollmentFrame(frame, snrDb: 21.5f, isClipped: false);
                Assert.Equal(i + 1.0, step.CapturedDurationSeconds, precision: 3);
            }

            VoiceprintStatus enrolled = backend.FinalizeEnrollment();
            Assert.True(enrolled.IsEnrolled);
            Assert.Equal(VoiceprintEnrollmentPhase.Enrolled, enrolled.Phase);
            Assert.Equal(FixedNow, enrolled.EnrolledAt);
            Assert.DoesNotContain("embedding", enrolled.ToString(), StringComparison.OrdinalIgnoreCase);

            backend.RecordTelemetry(new VoiceAiTelemetrySnapshot(double.NaN, double.PositiveInfinity, float.NaN, 3));
            VoiceAiTelemetrySnapshot tel = backend.GetTelemetry();
            Assert.Equal(0.0, tel.RtfEma);
            Assert.Equal(0.0, tel.LastRtf);
            Assert.Equal(0.0f, tel.TargetSpeechProbability);
            Assert.Equal(3UL, tel.DroppedFrames);

            VoiceprintStatus deleted = backend.DeleteVoiceprint();
            Assert.False(deleted.IsEnrolled);
            Assert.Equal(VoiceprintEnrollmentPhase.NotEnrolled, deleted.Phase);
        }
        finally
        {
            Directory.Delete(tempDir, recursive: true);
        }
    }

    private sealed class DeferredSynchronizationContext : SynchronizationContext
    {
        private readonly Queue<(SendOrPostCallback Callback, object? State)> _posted = new();

        public override void Post(SendOrPostCallback d, object? state) => _posted.Enqueue((d, state));

        public void DrainAll()
        {
            while (_posted.Count > 0)
            {
                (SendOrPostCallback callback, object? state) = _posted.Dequeue();
                callback(state);
            }
        }
    }

    [Fact]
    public async Task StartDownloadDoesNotRaceWithDeferredSynchronizationContextProgress()
    {
        string tempDir = CreateTempDir();
        SynchronizationContext? previousContext = SynchronizationContext.Current;
        var deferredContext = new DeferredSynchronizationContext();
        try
        {
            byte[] payload = Encoding.UTF8.GetBytes("synthetic-model-bytes");
            VoiceModelManifest manifest = CreateSingleModelManifest(VoiceModelIds.DeepFilterNet3Standard48k, payload);
            var interop = new FakeNativeRegistryInterop();
            var reportedPhases = new List<VoiceModelDownloadPhase>();

            using var backend = new NativeVoiceAiBackend(
                cacheDirectory: tempDir,
                manifest: manifest,
                registryInterop: interop,
                artifactDownloader: (model, _, destPath, progress, _) =>
                {
                    File.WriteAllBytes(destPath, payload);
                    progress?.Report(new VoiceModelDownloadState(model.Id, VoiceModelDownloadPhase.Downloading, payload.Length, payload.Length, 1.0));
                    return Task.FromResult(destPath);
                },
                clock: () => FixedNow);

            Task<VoiceModelDownloadState> downloadTask;
            try
            {
                SynchronizationContext.SetSynchronizationContext(deferredContext);
                var callerProgress = new Progress<VoiceModelDownloadState>(state => reportedPhases.Add(state.Phase));
                downloadTask = backend.StartDownloadAsync(
                    VoiceModelIds.DeepFilterNet3Standard48k,
                    progress: callerProgress);
            }
            finally
            {
                SynchronizationContext.SetSynchronizationContext(previousContext);
            }

            VoiceModelDownloadState installed = await downloadTask;
            Assert.Equal(VoiceModelDownloadPhase.Installed, installed.Phase);

            interop.NextUninstallResult = MumboCoreNative.CoreErrInUse;
            Assert.False(backend.DeleteModel(VoiceModelIds.DeepFilterNet3Standard48k));
            Assert.Equal("model_in_use", backend.GetDownloadState(VoiceModelIds.DeepFilterNet3Standard48k).ErrorCode);

            // Draining deferred SynchronizationContext callbacks must not overwrite the error state.
            deferredContext.DrainAll();

            VoiceModelDownloadState afterDrain = backend.GetDownloadState(VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal("model_in_use", afterDrain.ErrorCode);
            Assert.Contains(VoiceModelDownloadPhase.Downloading, reportedPhases);
            Assert.Contains(VoiceModelDownloadPhase.Installed, reportedPhases);
        }
        finally
        {
            SynchronizationContext.SetSynchronizationContext(previousContext);
            Directory.Delete(tempDir, recursive: true);
        }
    }

    [Fact]
    public async Task LateProgressReportAfterDownloadOrDeleteCannotOverwriteFinalState()
    {
        string tempDir = CreateTempDir();
        try
        {
            byte[] payload = Encoding.UTF8.GetBytes("synthetic-model-bytes");
            VoiceModelManifest manifest = CreateSingleModelManifest(VoiceModelIds.DeepFilterNet3Standard48k, payload);
            var interop = new FakeNativeRegistryInterop();
            IProgress<VoiceModelDownloadState>? capturedProgress = null;
            var forwardedUpdates = new List<VoiceModelDownloadState>();
            var callerProgress = new SyncCaptureProgress(forwardedUpdates.Add);

            using var backend = new NativeVoiceAiBackend(
                cacheDirectory: tempDir,
                manifest: manifest,
                registryInterop: interop,
                artifactDownloader: async (_, _, destPath, progress, ct) =>
                {
                    capturedProgress = progress;
                    await File.WriteAllBytesAsync(destPath, payload, ct);
                    return destPath;
                },
                clock: () => FixedNow);

            VoiceModelDownloadState installed = await backend.StartDownloadAsync(
                VoiceModelIds.DeepFilterNet3Standard48k,
                progress: callerProgress);
            Assert.Equal(VoiceModelDownloadPhase.Installed, installed.Phase);
            Assert.NotNull(capturedProgress);

            int countAfterInstall = forwardedUpdates.Count;
            capturedProgress!.Report(new VoiceModelDownloadState(
                VoiceModelIds.DeepFilterNet3Standard48k,
                VoiceModelDownloadPhase.Downloading,
                payload.Length / 2,
                payload.Length,
                0.5));

            VoiceModelDownloadState afterLateInstallReport = backend.GetDownloadState(VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal(VoiceModelDownloadPhase.Installed, afterLateInstallReport.Phase);
            Assert.Equal(countAfterInstall, forwardedUpdates.Count);

            interop.NextUninstallResult = MumboCoreNative.CoreErrInUse;
            Assert.False(backend.DeleteModel(VoiceModelIds.DeepFilterNet3Standard48k));
            Assert.Equal("model_in_use", backend.GetDownloadState(VoiceModelIds.DeepFilterNet3Standard48k).ErrorCode);

            capturedProgress.Report(new VoiceModelDownloadState(
                VoiceModelIds.DeepFilterNet3Standard48k,
                VoiceModelDownloadPhase.Downloading,
                payload.Length,
                payload.Length,
                1.0));

            VoiceModelDownloadState afterLateDeleteReport = backend.GetDownloadState(VoiceModelIds.DeepFilterNet3Standard48k);
            Assert.Equal("model_in_use", afterLateDeleteReport.ErrorCode);
            Assert.Equal(countAfterInstall, forwardedUpdates.Count);
        }
        finally
        {
            Directory.Delete(tempDir, recursive: true);
        }
    }

    private sealed class SyncCaptureProgress(Action<VoiceModelDownloadState> onReport)
        : IProgress<VoiceModelDownloadState>
    {
        public void Report(VoiceModelDownloadState value) => onReport(value);
    }

    private sealed class FakeNoiseSuppressionInterop : INativeNoiseSuppressionInterop
    {
        public bool Available { get; set; } = true;
        public bool ThrowEntryPointNotFound { get; set; }
        public int SetResultCode { get; set; } = MumboVoiceNative.StatusOk;
        public string? StatusJson { get; set; }
        public bool? LastEnabled { get; private set; }
        public nint LastHandle { get; private set; }

        public bool TrySetNoiseSuppression(nint voiceHandle, bool enabled, out int statusCode)
        {
            if (ThrowEntryPointNotFound)
            {
                throw new EntryPointNotFoundException("mumbo_voice_set_noise_suppression");
            }

            if (!Available)
            {
                statusCode = MumboVoiceNative.ErrNull;
                return false;
            }

            LastHandle = voiceHandle;
            LastEnabled = enabled;
            statusCode = SetResultCode;
            return true;
        }

        public bool TryGetNoiseSuppressionStatusJson(nint voiceHandle, out string? statusJson)
        {
            if (ThrowEntryPointNotFound)
            {
                throw new EntryPointNotFoundException("mumbo_voice_noise_suppression_status_json");
            }

            if (!Available)
            {
                statusJson = null;
                return false;
            }

            LastHandle = voiceHandle;
            statusJson = StatusJson;
            return true;
        }
    }

    [Fact]
    public void LiveNoiseSuppressionReportsRnnoiseActiveOnlyWhenProcessing()
    {
        string tempDir = CreateTempDir();
        try
        {
            var registry = new FakeNativeRegistryInterop();
            var ns = new FakeNoiseSuppressionInterop();
            using var backend = new NativeVoiceAiBackend(
                cacheDirectory: tempDir,
                registryInterop: registry,
                noiseSuppressionInterop: ns);

            Assert.False(backend.IsRnnoiseActuallyActive);
            Assert.Equal("unavailable", backend.LastNoiseSuppressionStatus.ActiveBackend);

            Assert.True(backend.SetLiveNoiseSuppressionEnabled(new nint(7), true));
            Assert.Equal(new nint(7), ns.LastHandle);
            Assert.True(ns.LastEnabled);

            ns.StatusJson = """{"active_backend":"rnnoise","bypass_reason":"none","rtf_ema":0.005,"frames_processed":120,"sample_rate_hz":48000}""";
            NoiseSuppressionStatusSnapshot active = backend.QueryLiveNoiseSuppressionStatus(new nint(7));
            Assert.True(active.IsRnnoiseActive);
            Assert.True(backend.IsRnnoiseActuallyActive);
            Assert.Equal("RNNoise Active", active.DescribeForUi());
            Assert.Equal(120UL, active.FramesProcessed);
            Assert.Equal(48_000u, active.SampleRateHz);

            ns.StatusJson = """{"active_backend":"webrtc","bypass_reason":"cpu_budget_exceeded","rtf_ema":0.62,"frames_processed":125,"sample_rate_hz":48000}""";
            NoiseSuppressionStatusSnapshot cpuFallback = backend.QueryLiveNoiseSuppressionStatus(new nint(7));
            Assert.False(cpuFallback.IsRnnoiseActive);
            Assert.False(backend.IsRnnoiseActuallyActive);
            Assert.Equal("WebRTC Fallback (CPU Budget)", cpuFallback.DescribeForUi());

            ns.StatusJson = """{"active_backend":"none","bypass_reason":"music_mode","rtf_ema":0.0,"frames_processed":125,"sample_rate_hz":48000}""";
            NoiseSuppressionStatusSnapshot musicBypass = backend.QueryLiveNoiseSuppressionStatus(new nint(7));
            Assert.False(musicBypass.IsRnnoiseActive);
            Assert.Equal("Bypassed (Hi-Res)", musicBypass.DescribeForUi());

            ns.StatusJson = """{"active_backend":"none","bypass_reason":"disabled","rtf_ema":0.0,"frames_processed":125,"sample_rate_hz":48000}""";
            Assert.Equal("Disabled", backend.QueryLiveNoiseSuppressionStatus(new nint(7)).DescribeForUi());

            ns.StatusJson = """{"active_backend":"none","bypass_reason":"not_capturing","rtf_ema":0.0,"frames_processed":0,"sample_rate_hz":0}""";
            Assert.Equal("Standby", backend.QueryLiveNoiseSuppressionStatus(new nint(7)).DescribeForUi());

            ns.StatusJson = """{"active_backend":"webrtc","bypass_reason":"unsupported_format","rtf_ema":0.0,"frames_processed":0,"sample_rate_hz":16000}""";
            Assert.Equal("WebRTC Fallback (Non-48 kHz)", backend.QueryLiveNoiseSuppressionStatus(new nint(7)).DescribeForUi());

            ns.StatusJson = """{"active_backend":"webrtc","bypass_reason":"not_included","rtf_ema":0.0,"frames_processed":0,"sample_rate_hz":48000}""";
            Assert.Equal("WebRTC Fallback (Not Bundled)", backend.QueryLiveNoiseSuppressionStatus(new nint(7)).DescribeForUi());

            ns.StatusJson = """{"active_backend":"webrtc","bypass_reason":"runtime_error","rtf_ema":0.0,"frames_processed":0,"sample_rate_hz":48000}""";
            Assert.Equal("WebRTC Fallback (Error)", backend.QueryLiveNoiseSuppressionStatus(new nint(7)).DescribeForUi());
        }
        finally
        {
            Directory.Delete(tempDir, recursive: true);
        }
    }

    [Fact]
    public void LiveNoiseSuppressionHandlesMissingExportsAndBadJsonGracefully()
    {
        string tempDir = CreateTempDir();
        try
        {
            var registry = new FakeNativeRegistryInterop();
            var ns = new FakeNoiseSuppressionInterop { Available = false };
            using var backend = new NativeVoiceAiBackend(
                cacheDirectory: tempDir,
                registryInterop: registry,
                noiseSuppressionInterop: ns);

            Assert.False(backend.SetLiveNoiseSuppressionEnabled(nint.Zero, true));
            Assert.False(backend.SetLiveNoiseSuppressionEnabled(new nint(7), true));
            Assert.Equal(NoiseSuppressionStatusSnapshot.Unavailable, backend.QueryLiveNoiseSuppressionStatus(new nint(7)));

            ns.ThrowEntryPointNotFound = true;
            Assert.False(backend.SetLiveNoiseSuppressionEnabled(new nint(7), true));
            Assert.Equal(NoiseSuppressionStatusSnapshot.Unavailable, backend.QueryLiveNoiseSuppressionStatus(new nint(7)));

            Assert.Equal(NoiseSuppressionStatusSnapshot.Unavailable, NativeVoiceAiBackend.ParseNoiseSuppressionStatusJson(null));
            Assert.Equal(NoiseSuppressionStatusSnapshot.Unavailable, NativeVoiceAiBackend.ParseNoiseSuppressionStatusJson("{not-json"));
            Assert.Equal(NoiseSuppressionStatusSnapshot.Unavailable, NativeVoiceAiBackend.ParseNoiseSuppressionStatusJson("{}"));
        }
        finally
        {
            Directory.Delete(tempDir, recursive: true);
        }
    }
}
