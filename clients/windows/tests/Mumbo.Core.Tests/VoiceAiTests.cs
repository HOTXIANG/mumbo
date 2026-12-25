using System.Reflection;
using System.Text.Json;
using Mumbo.Core.VoiceAi;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class VoiceAiTests
{
    private static readonly DateTimeOffset FixedNow = new(2026, 12, 25, 12, 0, 0, TimeSpan.Zero);

    private static string FindRepoRoot()
    {
        var dir = new DirectoryInfo(AppContext.BaseDirectory);
        while (dir is not null)
        {
            if (File.Exists(Path.Combine(dir.FullName, "protocol", "voice-models.schema.json")))
            {
                return dir.FullName;
            }

            dir = dir.Parent;
        }

        throw new DirectoryNotFoundException("Could not locate repository root containing protocol/voice-models.schema.json.");
    }

    private static string LoadManifestSampleJson() =>
        File.ReadAllText(Path.Combine(FindRepoRoot(), "protocol", "fixtures", "voice-models", "manifest.sample.json"));

    private static float[] CreateSilentFrames(int sampleCount) => new float[sampleCount];

    [Fact]
    public void AllFiveEnhancementTiersMatchAdr0006AndAreNotCloudOnly()
    {
        Assert.Equal(5, VoiceEnhancementTierExtensions.AllTiers.Count);

        var expected = new (VoiceEnhancementTier Tier, string Wire, VoiceAiBvcLevel Bvc, bool Aec, bool BuiltInNs, bool PostAgc, bool NeedsVp, VoiceEnhancementTier Downgrade)[]
        {
            (VoiceEnhancementTier.Off, "off", VoiceAiBvcLevel.None, false, false, false, false, VoiceEnhancementTier.Off),
            (VoiceEnhancementTier.Standard, "standard", VoiceAiBvcLevel.None, true, true, true, false, VoiceEnhancementTier.Off),
            (VoiceEnhancementTier.StudioAi, "studio_ai", VoiceAiBvcLevel.L1, true, false, true, false, VoiceEnhancementTier.Standard),
            (VoiceEnhancementTier.VoiceLockBvc, "voice_lock_bvc", VoiceAiBvcLevel.L2a, true, false, true, true, VoiceEnhancementTier.StudioAi),
            (VoiceEnhancementTier.VoiceIsolationProTse, "voice_isolation_pro_tse", VoiceAiBvcLevel.L2b, true, false, true, true, VoiceEnhancementTier.VoiceLockBvc),
        };

        foreach (var item in expected)
        {
            Assert.False(item.Tier.IsCloudOnly());
            Assert.Equal(item.Wire, item.Tier.ToWireName());
            Assert.True(VoiceEnhancementTierExtensions.TryParseWireName(item.Wire, out VoiceEnhancementTier parsed));
            Assert.Equal(item.Tier, parsed);
            Assert.Equal(item.Bvc, item.Tier.GetBvcLevel());
            Assert.Equal(item.Aec, item.Tier.UsesLinearAec());
            Assert.Equal(item.BuiltInNs, item.Tier.UsesBuiltInWebRtcNs());
            Assert.Equal(item.PostAgc, item.Tier.UsesPostVadAgc());
            Assert.Equal(item.NeedsVp, item.Tier.RequiresVoiceprint());
            Assert.Equal(item.Downgrade, item.Tier.DowngradeTarget());
            Assert.Equal(VoiceEnhancementTier.Off, item.Tier.EffectiveTierForMode(hiResOrMusicMode: true));
            Assert.Equal(item.Tier, item.Tier.EffectiveTierForMode(hiResOrMusicMode: false));
        }

        Assert.Contains(VoiceModelIds.RnnoiseBuiltinV1, VoiceEnhancementTier.Standard.RequiredModelIds());
        Assert.Contains(VoiceModelIds.DeepFilterNet3Standard48k, VoiceEnhancementTier.StudioAi.RequiredModelIds());
        Assert.Contains(VoiceModelIds.BvcSpeakerCampplusV1, VoiceEnhancementTier.VoiceLockBvc.RequiredModelIds());
        Assert.Contains(VoiceModelIds.BvcTseStreamingV1, VoiceEnhancementTier.VoiceIsolationProTse.RequiredModelIds());
        Assert.Contains(VoiceModelIds.SileroVadV5, VoiceEnhancementTier.StudioAi.OptionalModelIds());
        Assert.Contains(VoiceModelIds.NeuralAesResidualV1, VoiceEnhancementTier.VoiceIsolationProTse.OptionalModelIds());
    }

    [Fact]
    public void ManifestValidatorAcceptsCanonicalSampleFixture()
    {
        string json = LoadManifestSampleJson();
        VoiceModelManifestValidationResult result = VoiceModelManifestValidator.Validate(json);

        Assert.True(result.IsValid, string.Join("; ", result.Errors));
        Assert.Empty(result.Errors);
        Assert.NotNull(result.Manifest);
        Assert.Equal(1, result.Manifest!.SchemaVersion);
        Assert.Equal(7, result.Manifest.Models.Count);
        Assert.NotNull(result.Manifest.FindById(VoiceModelIds.RnnoiseBuiltinV1));
        Assert.NotNull(result.Manifest.FindById(VoiceModelIds.BvcTseStreamingV1));
        Assert.True(result.Manifest.FindById(VoiceModelIds.SileroVadV5)!.Capabilities.RequiresResamplingAdapter);
    }

    [Fact]
    public void ManifestValidatorRejectsEveryInvalidFixtureCase()
    {
        string invalidJson = File.ReadAllText(Path.Combine(FindRepoRoot(), "protocol", "fixtures", "voice-models", "invalid-cases.json"));
        using JsonDocument doc = JsonDocument.Parse(invalidJson);
        JsonElement cases = doc.RootElement.GetProperty("cases");
        Assert.True(cases.GetArrayLength() > 0);

        foreach (JsonElement testCase in cases.EnumerateArray())
        {
            string name = testCase.GetProperty("name").GetString()!;
            string expectedPath = testCase.GetProperty("expected_error_path").GetString()!;
            string manifestJson = testCase.GetProperty("manifest").GetRawText();

            VoiceModelManifestValidationResult result = VoiceModelManifestValidator.Validate(manifestJson);
            Assert.False(result.IsValid, $"Expected invalid case '{name}' to fail validation.");
            Assert.Null(result.Manifest);
            Assert.Contains(
                result.Errors,
                e => string.Equals(e.Path, expectedPath, StringComparison.Ordinal));
        }
    }

    [Theory]
    [InlineData("https://models.example.invalid/v1/model.onnx", true)]
    [InlineData("https://models.example.invalid:443/v1/model.onnx", true)]
    [InlineData("https://models.example.invalid:8443/v1/model.onnx", true)]
    [InlineData("http://models.example.invalid/v1/model.onnx", false)]
    [InlineData("https://user:pass@models.example.invalid/v1/model.onnx", false)]
    [InlineData("https://models.example.invalid:0/v1/model.onnx", false)]
    [InlineData("https://models.example.invalid:65536/v1/model.onnx", false)]
    [InlineData("https://models.example.invalid:99999/v1/model.onnx", false)]
    [InlineData("https://models.example.invalid/has space.onnx", false)]
    [InlineData("https://models.example.invalid/\n", false)]
    [InlineData("ftp://models.example.invalid/v1/model.onnx", false)]
    public void ManifestValidatorEnforcesMirrorUrlRules(string url, bool expectedValid)
    {
        Assert.Equal(expectedValid, VoiceModelManifestValidator.IsValidHttpsMirrorUrl(url));
    }

    [Theory]
    [InlineData("rnnoise.builtin.v1", true)]
    [InlineData("deepfilternet3.standard.48k", true)]
    [InlineData("my_model-v2.0", true)]
    [InlineData("..escape", false)]
    [InlineData("a..b", false)]
    [InlineData("models/evil", false)]
    [InlineData("models\\evil", false)]
    [InlineData(".hidden", false)]
    [InlineData("UpperCase", false)]
    [InlineData("ab", false)]
    [InlineData("abc\n", false)]
    public void ManifestValidatorEnforcesModelIdSlugRules(string id, bool expectedValid)
    {
        Assert.Equal(expectedValid, VoiceModelManifestValidator.IsValidModelId(id));
    }

    [Fact]
    public void ManifestValidatorRejectsTrailingNewlinesAndUnicodeDigits()
    {
        Assert.False(VoiceModelManifestValidator.IsValidFamily("ab\n"));
        Assert.False(VoiceModelManifestValidator.IsValidSemver("0.1.0\n"));
        Assert.False(VoiceModelManifestValidator.IsValidSemver("٠.١.٠"));
        Assert.False(VoiceModelManifestValidator.IsValidRfc3339DateTime("2026-12-25T00:00:00Z\n", out _));
        Assert.False(VoiceModelManifestValidator.IsValidRfc3339DateTime("٢٠٢٦-12-25T00:00:00Z", out _));
        Assert.False(VoiceModelManifestValidator.IsValidSha256(new string('a', 64) + "\n"));
        Assert.True(VoiceModelManifestValidator.IsValidSemver("0.1.0"));
        Assert.True(VoiceModelManifestValidator.IsValidRfc3339DateTime("2026-12-25T00:00:00Z", out _));
    }

    [Fact]
    public void ManifestValidatorRejectsDuplicateIdsNegativeSizeAndRedactsTokens()
    {
        string sample = LoadManifestSampleJson();
        using JsonDocument doc = JsonDocument.Parse(sample);
        var model0 = JsonSerializer.Deserialize<Dictionary<string, object>>(doc.RootElement.GetProperty("models")[0].GetRawText())!;

        // Duplicate model id
        var dupPayload = new Dictionary<string, object>
        {
            ["schema_version"] = 1,
            ["generated_at"] = "2026-12-25T00:00:00Z",
            ["default_mirror_urls"] = new[] { "https://models.example.invalid/v1/" },
            ["models"] = new[] { model0, model0 },
        };
        VoiceModelManifestValidationResult dupResult = VoiceModelManifestValidator.Validate(JsonSerializer.Serialize(dupPayload));
        Assert.False(dupResult.IsValid);
        Assert.Contains(dupResult.Errors, e => e.Path == "/models/1/id");

        // Negative size_bytes
        var negModel = new Dictionary<string, object>(model0) { ["size_bytes"] = -1 };
        var negPayload = new Dictionary<string, object>
        {
            ["schema_version"] = 1,
            ["generated_at"] = "2026-12-25T00:00:00Z",
            ["default_mirror_urls"] = new[] { "https://models.example.invalid/v1/" },
            ["models"] = new[] { negModel },
        };
        VoiceModelManifestValidationResult negResult = VoiceModelManifestValidator.Validate(JsonSerializer.Serialize(negPayload));
        Assert.False(negResult.IsValid);
        Assert.Contains(negResult.Errors, e => e.Path == "/models/0/size_bytes");

        // Secret userinfo + query token must never appear in exception message
        const string secretPass = "SUPER_SECRET_PASSWORD_123";
        const string secretToken = "TOP_SECRET_QUERY_TOKEN_456";
        var leakModel = new Dictionary<string, object>(model0)
        {
            ["mirror_urls"] = new[] { $"https://alice:{secretPass}@models.example.invalid/model.bin?token={secretToken}" },
        };
        var leakPayload = new Dictionary<string, object>
        {
            ["schema_version"] = 1,
            ["generated_at"] = "2026-12-25T00:00:00Z",
            ["default_mirror_urls"] = new[] { "https://models.example.invalid/v1/" },
            ["models"] = new[] { leakModel },
        };
        var ex = Assert.Throws<VoiceModelManifestValidationException>(
            () => VoiceModelManifestValidator.ParseAndValidate(JsonSerializer.Serialize(leakPayload)));
        Assert.DoesNotContain(secretPass, ex.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(secretToken, ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public void ManifestValidatorRejectsDuplicateKeysMalformedJsonAndFloatIntegers()
    {
        Assert.False(VoiceModelManifestValidator.Validate("").IsValid);
        Assert.False(VoiceModelManifestValidator.Validate("{not json").IsValid);
        Assert.False(VoiceModelManifestValidator.Validate("[]").IsValid);

        const string dupKeyJson = """
        {
          "schema_version": 1,
          "schema_version": 1,
          "generated_at": "2026-12-25T00:00:00Z",
          "default_mirror_urls": ["https://models.example.invalid/v1/"],
          "models": []
        }
        """;
        VoiceModelManifestValidationResult dupKeyRes = VoiceModelManifestValidator.Validate(dupKeyJson);
        Assert.False(dupKeyRes.IsValid);
        Assert.Contains(dupKeyRes.Errors, e => e.Message.Contains("Duplicate property", StringComparison.Ordinal));

        const string floatVersionJson = """
        {
          "schema_version": 1.5,
          "generated_at": "2026-12-25T00:00:00Z",
          "default_mirror_urls": ["https://models.example.invalid/v1/"],
          "models": []
        }
        """;
        Assert.False(VoiceModelManifestValidator.Validate(floatVersionJson).IsValid);

        const string unknownCapJson = """
        {
          "schema_version": 1,
          "generated_at": "2026-12-25T00:00:00Z",
          "default_mirror_urls": ["https://models.example.invalid/v1/"],
          "models": [{
            "id": "rnnoise.builtin.v1",
            "display_name": "RNNoise",
            "family": "rnnoise",
            "tier": "fallback_builtin",
            "runtime": "rnnoise",
            "format": "builtin",
            "license": "BSD-3-Clause",
            "size_bytes": 100,
            "checksum_algorithm": "sha256",
            "sha256": "1111111111111111111111111111111111111111111111111111111111111111",
            "mirror_urls": ["https://models.example.invalid/v1/rnnoise.bin"],
            "sample_rate_hz": 48000,
            "hop_samples": 480,
            "lookahead_samples": 0,
            "min_client_version": "0.1.0",
            "capabilities": {
              "requires_far_end_ref": false,
              "requires_voiceprint": false,
              "emits_target_prob": true,
              "cloud_upload": true
            }
          }]
        }
        """;
        VoiceModelManifestValidationResult capRes = VoiceModelManifestValidator.Validate(unknownCapJson);
        Assert.False(capRes.IsValid);
        Assert.Contains(capRes.Errors, e => e.Path == "/models/0/capabilities/cloud_upload");
    }

    [Fact]
    public void ManifestToStringRedactsQueryTokens()
    {
        string json = LoadManifestSampleJson();
        VoiceModelManifest manifest = VoiceModelManifestValidator.ParseAndValidate(json);
        VoiceModelEntry entry = manifest.Models[0] with
        {
            MirrorUrls = ["https://models.example.invalid/v1/model.bin?sig=MY_PRIVATE_SIG"],
        };
        Assert.DoesNotContain("MY_PRIVATE_SIG", entry.ToString(), StringComparison.Ordinal);
        Assert.Contains("[REDACTED]", entry.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public void PreferenceStoreRoundTripsAndHandlesBackwardCompatibilityAndBadFiles()
    {
        string tempDir = Path.Combine(Path.GetTempPath(), $"mumbo-voice-ai-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(tempDir);
        string filePath = Path.Combine(tempDir, "prefs.json");

        try
        {
            var store = new VoiceAiPreferenceStore(filePath);

            // Missing file -> defaults
            Assert.Equal(VoiceAiPreferences.Default.RequestedTier, store.Load().RequestedTier);
            Assert.True(store.Load().PostVadAgcEnabled);

            // Empty file -> defaults
            File.WriteAllText(filePath, "   \n  ");
            Assert.Equal(VoiceEnhancementTier.Standard, store.Load().RequestedTier);

            // Corrupt JSON -> defaults
            File.WriteAllText(filePath, "{broken");
            Assert.Equal(VoiceEnhancementTier.Standard, store.Load().RequestedTier);

            // Round-trip save/load
            var saved = new VoiceAiPreferences(
                SchemaVersion: 1,
                RequestedTier: VoiceEnhancementTier.VoiceLockBvc,
                MirrorUrls: ["https://models.example.invalid/v1/", "https://mirror.example.invalid/v1/"],
                PostVadAgcEnabled: false,
                L1NearFieldThreshold: 0.42f,
                L2aSimilarityThreshold: 0.78f);
            store.Save(saved);

            VoiceAiPreferences loaded = store.Load();
            Assert.Equal(VoiceEnhancementTier.VoiceLockBvc, loaded.RequestedTier);
            Assert.Equal(2, loaded.MirrorUrls!.Count);
            Assert.False(loaded.PostVadAgcEnabled);
            Assert.Equal(0.42f, loaded.L1NearFieldThreshold, 3);
            Assert.Equal(0.78f, loaded.L2aSimilarityThreshold, 3);
            Assert.Empty(Directory.GetFiles(tempDir, "*.tmp"));

            // Backward compatibility: older JSON missing fields + unknown future field
            File.WriteAllText(filePath, """
            {
              "requested_tier": "studio_ai",
              "future_setting": true
            }
            """);
            VoiceAiPreferences legacy = store.Load();
            Assert.Equal(VoiceEnhancementTier.StudioAi, legacy.RequestedTier);
            Assert.True(legacy.PostVadAgcEnabled);
            Assert.Equal(VoiceAiPreferences.DefaultL1NearFieldThreshold, legacy.L1NearFieldThreshold);
            Assert.Equal(VoiceAiPreferences.DefaultL2aSimilarityThreshold, legacy.L2aSimilarityThreshold);

            // Unknown tier string falls back safely
            File.WriteAllText(filePath, """{ "requested_tier": "cloud_krisp", "l1_near_field_threshold": 2.5 }""");
            VoiceAiPreferences clamped = store.Load();
            Assert.Equal(VoiceEnhancementTier.Standard, clamped.RequestedTier);
            Assert.Equal(1.0f, clamped.L1NearFieldThreshold);

            // Reject insecure mirror URL with redacted exception (disk and in-memory stores match)
            const string token = "MIRROR_TOKEN_SECRET_789";
            var ex = Assert.Throws<ArgumentException>(() =>
                store.Save(saved with { MirrorUrls = [$"http://models.example.invalid/m?token={token}"] }));
            Assert.DoesNotContain(token, ex.Message, StringComparison.Ordinal);

            var memStore = new InMemoryVoiceAiPreferenceStore();
            var memEx = Assert.Throws<ArgumentException>(() =>
                memStore.Save(saved with { MirrorUrls = [$"http://models.example.invalid/m?token={token}"] }));
            Assert.DoesNotContain(token, memEx.Message, StringComparison.Ordinal);
        }
        finally
        {
            if (Directory.Exists(tempDir))
            {
                Directory.Delete(tempDir, recursive: true);
            }
        }
    }

    [Fact]
    public async Task MockBackendHandlesDownloadProgressCancelDeleteAndFailures()
    {
        VoiceModelManifest manifest = VoiceModelManifestValidator.ParseAndValidate(LoadManifestSampleJson());
        var backend = new MockVoiceAiBackend(manifest, clock: () => FixedNow);
        backend.ConfigureDownloadSimulation(steps: 4);

        // Built-in model starts Installed and cannot be deleted
        Assert.Equal(VoiceModelDownloadPhase.Installed, backend.GetDownloadState(VoiceModelIds.RnnoiseBuiltinV1).Phase);
        Assert.False(backend.DeleteModel(VoiceModelIds.RnnoiseBuiltinV1));

        // Deterministic download lifecycle
        var reports = new List<VoiceModelDownloadState>();
        var progress = new SyncProgress<VoiceModelDownloadState>(reports.Add);
        VoiceModelDownloadState done = await backend.StartDownloadAsync(VoiceModelIds.DeepFilterNet3Standard48k, progress);

        Assert.Equal(VoiceModelDownloadPhase.Installed, done.Phase);
        Assert.Equal(1.0, done.Progress);
        Assert.Contains(reports, r => r.Phase == VoiceModelDownloadPhase.Queued);
        Assert.Contains(reports, r => r.Phase == VoiceModelDownloadPhase.Downloading);
        Assert.Contains(reports, r => r.Phase == VoiceModelDownloadPhase.Verifying);
        Assert.Contains(reports, r => r.Phase == VoiceModelDownloadPhase.Installed);

        // Delete downloaded model
        Assert.True(backend.DeleteModel(VoiceModelIds.DeepFilterNet3Standard48k));
        Assert.Equal(VoiceModelDownloadPhase.NotInstalled, backend.GetDownloadState(VoiceModelIds.DeepFilterNet3Standard48k).Phase);

        // Injected failure sanitizes URL query tokens and absolute paths
        backend.InjectNextDownloadFailure(
            VoiceModelIds.SileroVadV5,
            "http_error",
            "Failed https://models.example.invalid/s.onnx?token=LEAKED_TOKEN at /Users/alice/private/cache.tmp");
        VoiceModelDownloadState failed = await backend.StartDownloadAsync(VoiceModelIds.SileroVadV5);
        Assert.Equal(VoiceModelDownloadPhase.Failed, failed.Phase);
        Assert.DoesNotContain("LEAKED_TOKEN", failed.ErrorMessage ?? string.Empty, StringComparison.Ordinal);
        Assert.DoesNotContain("/Users/alice", failed.ErrorMessage ?? string.Empty, StringComparison.Ordinal);

        // Cancellation via token
        using var cts = new CancellationTokenSource();
        cts.Cancel();
        VoiceModelDownloadState cancelled = await backend.StartDownloadAsync(VoiceModelIds.DeepFilterNet3LowLatency48k, cancellationToken: cts.Token);
        Assert.Equal(VoiceModelDownloadPhase.Cancelled, cancelled.Phase);

        // Cancellation via CancelDownload API while in flight (single-shot true, no ObjectDisposedException)
        backend.ConfigureDownloadSimulation(steps: 10, stepDelay: TimeSpan.FromMilliseconds(25));
        Task<VoiceModelDownloadState> inFlight = backend.StartDownloadAsync(VoiceModelIds.BvcSpeakerCampplusV1);
        Assert.True(backend.CancelDownload(VoiceModelIds.BvcSpeakerCampplusV1));
        Assert.False(backend.CancelDownload(VoiceModelIds.BvcSpeakerCampplusV1));
        VoiceModelDownloadState cancelledByApi = await inFlight;
        Assert.Equal(VoiceModelDownloadPhase.Cancelled, cancelledByApi.Phase);
        Assert.False(backend.CancelDownload(VoiceModelIds.BvcSpeakerCampplusV1));

        // Replacing an active download cancels the prior one cleanly without ObjectDisposedException
        Task<VoiceModelDownloadState> first = backend.StartDownloadAsync(VoiceModelIds.BvcTseStreamingV1);
        Task<VoiceModelDownloadState> second = backend.StartDownloadAsync(VoiceModelIds.BvcTseStreamingV1);
        VoiceModelDownloadState firstResult = await first;
        Assert.Equal(VoiceModelDownloadPhase.Cancelled, firstResult.Phase);
        backend.CancelDownload(VoiceModelIds.BvcTseStreamingV1);
        VoiceModelDownloadState secondResult = await second;
        Assert.Equal(VoiceModelDownloadPhase.Cancelled, secondResult.Phase);

        // Redaction helper covers Windows paths, Unix paths, http/ftp userinfo, and query tokens
        string sanitized = VoiceAiRedaction.SanitizeMessage(
            @"Error downloading https://u:pw@models.example.invalid/m.bin?token=ABC and ftp://u2:pw2@files.example.invalid/x.bin?sig=XYZ from C:\Users\alice\m.bin or /home/alice/m.bin");
        Assert.DoesNotContain("pw@", sanitized, StringComparison.Ordinal);
        Assert.DoesNotContain("pw2@", sanitized, StringComparison.Ordinal);
        Assert.DoesNotContain("ABC", sanitized, StringComparison.Ordinal);
        Assert.DoesNotContain("XYZ", sanitized, StringComparison.Ordinal);
        Assert.DoesNotContain(@"C:\Users\alice", sanitized, StringComparison.Ordinal);
        Assert.DoesNotContain("/home/alice", sanitized, StringComparison.Ordinal);

        // Invalid path-traversal model ID
        VoiceModelDownloadState invalid = await backend.StartDownloadAsync("../evil");
        Assert.Equal(VoiceModelDownloadPhase.Failed, invalid.Phase);
        Assert.Equal("invalid_model_id", invalid.ErrorCode);
    }

    [Fact]
    public void VoiceprintStatusExposesNoSensitiveFields()
    {
        PropertyInfo[] props = typeof(VoiceprintStatus).GetProperties(BindingFlags.Public | BindingFlags.Instance);
        string[] forbiddenTerms = ["embedding", "vector", "pcm", "audio", "path", "file", "token", "secret"];

        foreach (PropertyInfo prop in props)
        {
            Assert.NotEqual(typeof(float[]), prop.PropertyType);
            Assert.NotEqual(typeof(double[]), prop.PropertyType);
            Assert.NotEqual(typeof(byte[]), prop.PropertyType);
            foreach (string term in forbiddenTerms)
            {
                Assert.DoesNotContain(term, prop.Name, StringComparison.OrdinalIgnoreCase);
            }
        }
    }

    [Fact]
    public void ControllerHandlesHiResBypassWithoutErasingRequestedTier()
    {
        var store = new InMemoryVoiceAiPreferenceStore(
            VoiceAiPreferences.Default with { RequestedTier = VoiceEnhancementTier.StudioAi });
        var backend = new MockVoiceAiBackend(clock: () => FixedNow);
        var controller = new VoiceAiController(backend, store, clock: () => FixedNow);

        Assert.Equal(VoiceEnhancementTier.StudioAi, controller.ActiveTier);
        Assert.False(controller.GetStatus().IsCloudOnly);
        Assert.False(controller.GetStatus().PreVadCaptureAgcEnabled);
        Assert.True(controller.GetStatus().PostVadAgcEnabled);
        Assert.False(controller.GetStatus().BuiltInWebRtcNsEnabled);

        VoiceAiRuntimeStatus bypassed = controller.SetHiResOrMusicMode(true);
        Assert.Equal(VoiceEnhancementTier.StudioAi, bypassed.RequestedTier);
        Assert.Equal(VoiceEnhancementTier.Off, bypassed.ActiveTier);
        Assert.True(bypassed.HiResBypassActive);
        Assert.False(bypassed.LinearAecEnabled);
        Assert.False(bypassed.PostVadAgcEnabled);
        Assert.Equal(VoiceAiFallbackReason.HiResMusicBypass, bypassed.FallbackReason);
        Assert.NotNull(bypassed.DegradationBanner);
        Assert.Equal(VoiceEnhancementTier.StudioAi, store.Load().RequestedTier);
        Assert.Equal(VoiceEnhancementTier.Off, backend.AppliedTier);

        VoiceAiRuntimeStatus restored = controller.SetHiResOrMusicMode(false);
        Assert.Equal(VoiceEnhancementTier.StudioAi, restored.ActiveTier);
        Assert.False(restored.HiResBypassActive);
        Assert.True(restored.PostVadAgcEnabled);
        Assert.Equal(VoiceAiFallbackReason.None, restored.FallbackReason);
        Assert.Null(restored.DegradationBanner);
    }

    [Fact]
    public void ControllerDowngradesOnSustainedRtfAboveHalfAndTracksRecoveryHeadroom()
    {
        var store = new InMemoryVoiceAiPreferenceStore(
            VoiceAiPreferences.Default with { RequestedTier = VoiceEnhancementTier.VoiceIsolationProTse });
        var backend = new MockVoiceAiBackend(clock: () => FixedNow, initiallyEnrolled: true);
        var events = new List<VoiceAiRuntimeStatus>();
        var controller = new VoiceAiController(
            backend,
            store,
            downgradeConsecutiveHops: 5,
            recoveryCooldownHops: 3,
            clock: () => FixedNow);
        controller.StatusChanged += (_, status) => events.Add(status);

        // 4 hops > 0.5 must NOT downgrade yet
        for (int i = 0; i < 4; i++)
        {
            Assert.Equal(VoiceEnhancementTier.VoiceIsolationProTse, controller.ReportInferenceHop(0.62, 0.9f).ActiveTier);
        }

        // Normal hop resets consecutive counter
        Assert.Equal(VoiceEnhancementTier.VoiceIsolationProTse, controller.ReportInferenceHop(0.25, 0.9f).ActiveTier);

        // Now 5 consecutive hops > 0.5 trigger downgrade L2b -> L2a
        VoiceAiRuntimeStatus downgraded = controller.GetStatus();
        for (int i = 0; i < 5; i++)
        {
            downgraded = controller.ReportInferenceHop(0.75, 0.8f);
        }

        Assert.Equal(VoiceEnhancementTier.VoiceLockBvc, downgraded.ActiveTier);
        Assert.Equal(VoiceAiFallbackReason.RtfBudgetExceeded, downgraded.FallbackReason);
        Assert.NotNull(downgraded.DegradationBanner);
        Assert.True(downgraded.DegradationBanner!.CanRetry);
        Assert.False(controller.HasRecoveryHeadroom);

        // 3 consecutive hops < 0.35 set HasRecoveryHeadroom without flapping automatically
        for (int i = 0; i < 3; i++)
        {
            Assert.Equal(VoiceEnhancementTier.VoiceLockBvc, controller.ReportInferenceHop(0.20, 0.8f).ActiveTier);
        }

        Assert.True(controller.HasRecoveryHeadroom);

        // Explicit retry restores requested tier
        VoiceAiRuntimeStatus retried = controller.RetryRequestedTier();
        Assert.Equal(VoiceEnhancementTier.VoiceIsolationProTse, retried.ActiveTier);
        Assert.Equal(VoiceAiFallbackReason.None, retried.FallbackReason);
        Assert.Null(retried.DegradationBanner);

        // Non-finite RTF (NaN and NegativeInfinity) counts as over-budget safety violation
        for (int i = 0; i < 5; i++)
        {
            controller.ReportInferenceHop(double.NaN);
        }

        Assert.Equal(VoiceEnhancementTier.VoiceLockBvc, controller.ActiveTier);

        for (int i = 0; i < 5; i++)
        {
            controller.ReportInferenceHop(double.NegativeInfinity);
        }

        Assert.Equal(VoiceEnhancementTier.StudioAi, controller.ActiveTier);

        // Ladder continues all the way to Off
        for (int i = 0; i < 5; i++) { controller.ReportInferenceHop(0.9); }
        Assert.Equal(VoiceEnhancementTier.Standard, controller.ActiveTier);
        for (int i = 0; i < 5; i++) { controller.ReportInferenceHop(0.9); }
        Assert.Equal(VoiceEnhancementTier.Off, controller.ActiveTier);
        Assert.NotEmpty(events);
    }

    [Fact]
    public void ControllerEnforcesFiveToTenSecondEnrollmentLifecycle()
    {
        var store = new InMemoryVoiceAiPreferenceStore();
        var backend = new MockVoiceAiBackend(clock: () => FixedNow);
        var controller = new VoiceAiController(backend, store, clock: () => FixedNow);

        // Requesting L2a without enrollment falls back to StudioAi
        VoiceAiRuntimeStatus status = controller.SetRequestedTier(VoiceEnhancementTier.VoiceLockBvc);
        Assert.Equal(VoiceEnhancementTier.VoiceLockBvc, status.RequestedTier);
        Assert.Equal(VoiceEnhancementTier.StudioAi, status.ActiveTier);
        Assert.Equal(VoiceAiFallbackReason.VoiceprintNotEnrolled, status.FallbackReason);

        // Cancel before finalizing keeps unenrolled
        VoiceprintStatus started = controller.StartEnrollment();
        Assert.Equal(VoiceprintEnrollmentPhase.Capturing, started.Phase);
        controller.PushEnrollmentFrame(CreateSilentFrames(48_000 * 2), snrDb: 18f, isClipped: false);
        VoiceprintStatus cancelled = controller.CancelEnrollment();
        Assert.Equal(VoiceprintEnrollmentPhase.Cancelled, cancelled.Phase);
        Assert.False(cancelled.IsEnrolled);

        // Too short (< 5 s) fails finalize
        controller.StartEnrollment();
        controller.PushEnrollmentFrame(CreateSilentFrames(48_000 * 3), snrDb: 20f, isClipped: false);
        VoiceprintStatus shortResult = controller.FinalizeEnrollment();
        Assert.Equal(VoiceprintEnrollmentPhase.Failed, shortResult.Phase);
        Assert.Equal("duration_too_short", shortResult.ErrorCode);
        Assert.False(shortResult.IsEnrolled);

        // Too long (> 10 s) fails finalize
        controller.StartEnrollment();
        controller.PushEnrollmentFrame(CreateSilentFrames(48_000 * 11), snrDb: 20f, isClipped: false);
        VoiceprintStatus longResult = controller.FinalizeEnrollment();
        Assert.Equal(VoiceprintEnrollmentPhase.Failed, longResult.Phase);
        Assert.Equal("duration_too_long", longResult.ErrorCode);
        Assert.False(longResult.IsEnrolled);

        // Valid 6 s enrollment promotes active tier to VoiceLockBvc
        controller.StartEnrollment();
        float[] clippedFrame = CreateSilentFrames(48_000 * 6);
        clippedFrame[10] = 1.0f;
        controller.PushEnrollmentFrame(clippedFrame, snrDb: 24.5f, isClipped: false);
        VoiceprintStatus enrolled = controller.FinalizeEnrollment();
        Assert.True(enrolled.IsEnrolled);
        Assert.Equal(VoiceprintEnrollmentPhase.Enrolled, enrolled.Phase);
        Assert.Equal(6.0, enrolled.CapturedDurationSeconds, 3);
        Assert.True(enrolled.WasClipped);
        Assert.Equal(FixedNow, enrolled.EnrolledAt);
        Assert.Equal(VoiceEnhancementTier.VoiceLockBvc, controller.ActiveTier);
        Assert.Equal(VoiceAiFallbackReason.None, controller.GetStatus().FallbackReason);

        // Re-enrollment duplicate Start + cancel preserves existing enrollment
        controller.StartEnrollment();
        controller.PushEnrollmentFrame(CreateSilentFrames(48_000 * 2), snrDb: 19f, isClipped: false);
        controller.StartEnrollment();
        VoiceprintStatus reEnrollCancelled = controller.CancelEnrollment();
        Assert.True(reEnrollCancelled.IsEnrolled);
        Assert.Equal(VoiceprintEnrollmentPhase.Enrolled, reEnrollCancelled.Phase);
        Assert.Equal(VoiceEnhancementTier.VoiceLockBvc, controller.ActiveTier);

        // Re-enrollment failure (too short) + cancel must NOT wipe previously enrolled voiceprint
        controller.StartEnrollment();
        controller.PushEnrollmentFrame(CreateSilentFrames(48_000 * 1), snrDb: 21f, isClipped: false);
        VoiceprintStatus reEnrollTooShort = controller.FinalizeEnrollment();
        Assert.Equal(VoiceprintEnrollmentPhase.Failed, reEnrollTooShort.Phase);
        Assert.Equal("duration_too_short", reEnrollTooShort.ErrorCode);
        VoiceprintStatus restoredAfterFail = controller.CancelEnrollment();
        Assert.True(restoredAfterFail.IsEnrolled);
        Assert.Equal(VoiceprintEnrollmentPhase.Enrolled, restoredAfterFail.Phase);
        Assert.Equal(6.0, restoredAfterFail.CapturedDurationSeconds, 3);
        Assert.Equal(VoiceEnhancementTier.VoiceLockBvc, controller.ActiveTier);

        // Delete voiceprint immediately drops active tier back to StudioAi
        VoiceprintStatus deleted = controller.DeleteVoiceprint();
        Assert.False(deleted.IsEnrolled);
        Assert.Equal(VoiceprintEnrollmentPhase.NotEnrolled, deleted.Phase);
        Assert.Equal(VoiceEnhancementTier.StudioAi, controller.ActiveTier);
        Assert.Equal(VoiceAiFallbackReason.VoiceprintNotEnrolled, controller.GetStatus().FallbackReason);
    }

    private sealed class SyncProgress<T>(Action<T> handler) : IProgress<T>
    {
        public void Report(T value) => handler(value);
    }
}
