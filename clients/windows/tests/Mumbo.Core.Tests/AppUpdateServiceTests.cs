using System.IO.Compression;
using System.Net;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AppUpdateServiceTests : IDisposable
{
    private readonly string _tempDir;

    public AppUpdateServiceTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"mumbo-update-tests-{Guid.NewGuid():N}");
        Directory.CreateDirectory(_tempDir);
    }

    public void Dispose()
    {
        try
        {
            if (Directory.Exists(_tempDir))
            {
                Directory.Delete(_tempDir, recursive: true);
            }
        }
        catch
        {
            // Ignore temp cleanup races.
        }
    }

    [Fact]
    public void SampleFixtureManifest_ValidatesAndSelectsWindowsX64Zip()
    {
        string samplePath = ResolveRepoFile("protocol/fixtures/update-manifest/manifest.sample.json");
        string json = File.ReadAllText(samplePath);

        UpdateManifest manifest = AppUpdateManifestValidator.ParseAndValidate(json);
        Assert.Equal(1, manifest.SchemaVersion);
        Assert.Equal(UpdateChannel.Stable, manifest.Channel);
        Assert.Equal("0.2.0", manifest.Version);

        UpdateCheckResult check = AppUpdateManifestValidator.EvaluateUpdate(
            manifest,
            currentVersion: "0.1.0",
            channel: UpdateChannel.Stable,
            platform: "windows",
            arch: "x64");

        Assert.Equal(UpdateCheckOutcome.UpdateAvailable, check.Outcome);
        Assert.NotNull(check.SelectedArtifact);
        Assert.Equal("windows", check.SelectedArtifact.Platform);
        Assert.Equal("x64", check.SelectedArtifact.Arch);
        Assert.Equal("zip", check.SelectedArtifact.Format);
        Assert.Equal("mumbo-windows-x64.zip", check.SelectedArtifact.Filename);
        Assert.False(check.BelowMinSupported);
    }

    [Fact]
    public void InvalidFixtureVectors_AllRejected()
    {
        string invalidPath = ResolveRepoFile("protocol/fixtures/update-manifest/invalid-cases.json");
        using JsonDocument doc = JsonDocument.Parse(File.ReadAllText(invalidPath));
        JsonElement cases = doc.RootElement.GetProperty("cases");
        Assert.True(cases.GetArrayLength() >= 20, "Expected comprehensive negative fixture vectors.");

        foreach (JsonElement testCase in cases.EnumerateArray())
        {
            string name = testCase.GetProperty("name").GetString() ?? "<unnamed>";
            string manifestJson = testCase.GetProperty("manifest").GetRawText();

            var ex = Assert.Throws<AppUpdateException>(
                () => AppUpdateManifestValidator.ParseAndValidate(manifestJson));
            Assert.False(string.IsNullOrWhiteSpace(ex.Message), $"Case '{name}' produced an empty error message.");
        }
    }

    [Theory]
    [InlineData("0.1.0", "0.2.0", -1)]
    [InlineData("0.2.0", "0.2.0", 0)]
    [InlineData("1.0.0-alpha", "1.0.0-alpha.1", -1)]
    [InlineData("1.0.0-alpha.1", "1.0.0-alpha.beta", -1)]
    [InlineData("1.0.0-alpha.2", "1.0.0-alpha.10", -1)]
    [InlineData("1.0.0-beta.11", "1.0.0-rc.1", -1)]
    [InlineData("1.0.0-rc.1", "1.0.0", -1)]
    [InlineData("1.0.0+build.1", "1.0.0+build.999", 0)]
    [InlineData("2.0.0", "1.9.9", 1)]
    public void SemanticVersion_OrdersPerSemVer2(string lhs, string rhs, int expectedSign)
    {
        int actual = Math.Sign(SemanticVersion.Compare(lhs, rhs));
        Assert.Equal(expectedSign, actual);
    }

    [Theory]
    [InlineData("v0.2.0")]
    [InlineData("01.0.0")]
    [InlineData("0.01.0")]
    [InlineData("1.0.0-01")]
    [InlineData("1.0")]
    [InlineData("")]
    public void SemanticVersion_RejectsInvalidInputs(string raw)
    {
        Assert.False(SemanticVersion.TryParse(raw, out _));
    }

    [Fact]
    public void EvaluateUpdate_DetectsChannelMismatch_BelowMinSupported_AndUpToDate()
    {
        string json = BuildManifestJson(channel: "preview", version: "0.3.0", minSupported: "0.2.0");
        UpdateManifest manifest = AppUpdateManifestValidator.ParseAndValidate(json);

        UpdateCheckResult mismatch = AppUpdateManifestValidator.EvaluateUpdate(
            manifest, "0.1.0", UpdateChannel.Stable);
        Assert.Equal(UpdateCheckOutcome.ChannelMismatch, mismatch.Outcome);
        Assert.Null(mismatch.SelectedArtifact);

        UpdateCheckResult mandatory = AppUpdateManifestValidator.EvaluateUpdate(
            manifest, "0.1.0", UpdateChannel.Preview);
        Assert.Equal(UpdateCheckOutcome.BelowMinSupported, mandatory.Outcome);
        Assert.True(mandatory.BelowMinSupported);
        Assert.NotNull(mandatory.SelectedArtifact);

        UpdateCheckResult upToDate = AppUpdateManifestValidator.EvaluateUpdate(
            manifest, "0.3.0", UpdateChannel.Preview);
        Assert.Equal(UpdateCheckOutcome.UpToDate, upToDate.Outcome);

        UpdateCheckResult newerLocal = AppUpdateManifestValidator.EvaluateUpdate(
            manifest, "0.9.0", UpdateChannel.Preview);
        Assert.Equal(UpdateCheckOutcome.UpToDate, newerLocal.Outcome);
    }

    [Theory]
    [InlineData("http://example.invalid/update-manifest.json")]
    [InlineData("https://user:pass@example.invalid/update-manifest.json")]
    [InlineData("https://example.invalid/update manifest.json")]
    [InlineData("https://example.invalid:99999/update-manifest.json")]
    [InlineData("https://example.invalid/\nupdate-manifest.json")]
    [InlineData("ftp://example.invalid/update-manifest.json")]
    public void CustomMirrorUrl_RejectsInsecureAndMalformedUrls(string invalidUrl)
    {
        var service = CreateService(new InMemoryPreferenceStore(), new FakeTransport(), new FakeInstaller(_tempDir));

        var ex = Assert.Throws<AppUpdateException>(
            () => service.UpdatePreferences(new AppUpdatePreferences(CustomManifestUrl: invalidUrl)));
        Assert.Equal(AppUpdateErrorCode.InvalidUrl, ex.Code);
    }

    [Fact]
    public void ResolveManifestUri_HonorsChannelAndCustomMirrorBase()
    {
        var service = CreateService(new InMemoryPreferenceStore(), new FakeTransport(), new FakeInstaller(_tempDir));
        Assert.Equal(new Uri(UpdateChannelExtensions.StableManifestUrl), service.ResolveManifestUri(UpdateChannel.Stable));
        Assert.Equal(new Uri(UpdateChannelExtensions.PreviewManifestUrl), service.ResolveManifestUri(UpdateChannel.Preview));

        Assert.Equal(
            new Uri("https://mirror.example.invalid/mumbo/custom.json"),
            service.ResolveManifestUri(customManifestUrl: "https://mirror.example.invalid/mumbo/custom.json"));

        Assert.Equal(
            new Uri("https://mirror.example.invalid/mumbo/update-manifest.json"),
            service.ResolveManifestUri(customManifestUrl: "https://mirror.example.invalid/mumbo/"));
    }

    [Fact]
    public async Task HttpTransport_BlocksHttpsToHttpRedirectDowngrade()
    {
        var handler = new StubHttpMessageHandler(req =>
        {
            var resp = new HttpResponseMessage(HttpStatusCode.Found);
            resp.Headers.Location = new Uri("http://example.invalid/downgraded.json");
            return resp;
        });

        using var transport = new HttpAppUpdateTransport(handler);
        var ex = await Assert.ThrowsAsync<AppUpdateException>(
            () => transport.FetchManifestAsync(new Uri("https://example.invalid/manifest.json"), 1024 * 1024));
        Assert.Equal(AppUpdateErrorCode.RedirectDowngrade, ex.Code);
    }

    [Fact]
    public async Task HttpTransport_BlocksRedirectWithEmbeddedUserinfo()
    {
        var handler = new StubHttpMessageHandler(_ =>
        {
            var resp = new HttpResponseMessage(HttpStatusCode.TemporaryRedirect);
            resp.Headers.Location = new Uri("https://token:secret@example.invalid/manifest.json");
            return resp;
        });

        using var transport = new HttpAppUpdateTransport(handler);
        var ex = await Assert.ThrowsAsync<AppUpdateException>(
            () => transport.FetchManifestAsync(new Uri("https://example.invalid/manifest.json"), 1024 * 1024));
        Assert.Equal(AppUpdateErrorCode.RedirectDowngrade, ex.Code);
    }

    [Fact]
    public async Task HttpTransport_FollowsSafeHttpsRedirectAndDeletesPartialOnSizeOverflow()
    {
        int calls = 0;
        var handler = new StubHttpMessageHandler(req =>
        {
            calls++;
            if (calls == 1)
            {
                var redirect = new HttpResponseMessage(HttpStatusCode.Found);
                redirect.Headers.Location = new Uri("https://cdn.example.invalid/mumbo.zip");
                return redirect;
            }

            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent(new byte[64]),
            };
        });

        string dest = Path.Combine(_tempDir, "overflow.zip");
        using var transport = new HttpAppUpdateTransport(handler);
        var ex = await Assert.ThrowsAsync<AppUpdateException>(
            () => transport.DownloadArtifactAsync(new Uri("https://example.invalid/mumbo.zip"), dest, expectedSizeBytes: 16));
        Assert.Equal(AppUpdateErrorCode.SizeMismatch, ex.Code);
        Assert.False(File.Exists(dest));
    }

    [Fact]
    public async Task VerifyFileSizeAndSha256_PassesAndRejectsMismatch()
    {
        string filePath = Path.Combine(_tempDir, "payload.bin");
        byte[] content = Encoding.UTF8.GetBytes("synthetic-mumbo-update-bytes");
        await File.WriteAllBytesAsync(filePath, content);
        string validHash = Convert.ToHexString(SHA256.HashData(content)).ToLowerInvariant();

        await AppUpdateManifestValidator.VerifyFileSizeAndSha256Async(filePath, content.Length, validHash);

        string wrongHash = new('f', 64);
        var ex = await Assert.ThrowsAsync<AppUpdateException>(
            () => AppUpdateManifestValidator.VerifyFileSizeAndSha256Async(filePath, content.Length, wrongHash));
        Assert.Equal(AppUpdateErrorCode.ChecksumMismatch, ex.Code);

        var sizeEx = await Assert.ThrowsAsync<AppUpdateException>(
            () => AppUpdateManifestValidator.VerifyFileSizeAndSha256Async(filePath, content.Length + 1, validHash));
        Assert.Equal(AppUpdateErrorCode.SizeMismatch, sizeEx.Code);

        var upperEx = await Assert.ThrowsAsync<AppUpdateException>(
            () => AppUpdateManifestValidator.VerifyFileSizeAndSha256Async(filePath, content.Length, validHash.ToUpperInvariant()));
        Assert.Equal(AppUpdateErrorCode.ChecksumInvalid, upperEx.Code);
    }

    [Fact]
    public async Task DownloadAndStage_MirrorFailoverAndChecksumMismatchCleanup()
    {
        byte[] payload = CreateValidZipBytes(out string sha256);
        string manifestJson = BuildManifestJson(
            channel: "stable",
            version: "0.2.0",
            sha256: sha256,
            sizeBytes: payload.Length,
            mirrorUrl: "https://mirror.example.invalid/mumbo-windows-x64.zip");

        var transport = new FakeTransport
        {
            ManifestJson = manifestJson,
            DownloadHandler = (uri, dest) =>
            {
                if (uri.Host == "example.invalid")
                {
                    throw new HttpRequestException("Simulated primary outage");
                }

                File.WriteAllBytes(dest, payload);
                return Task.CompletedTask;
            },
        };

        var installer = new FakeInstaller(_tempDir);
        var service = CreateService(new InMemoryPreferenceStore(), transport, installer);

        AppUpdateState available = await service.CheckForUpdatesAsync(manual: true, isVoiceActive: false);
        Assert.Equal(UpdateStateKind.UpdateAvailable, available.Kind);

        AppUpdateState ready = await service.DownloadAndStageUpdateAsync(isVoiceActive: false);
        Assert.Equal(UpdateStateKind.ReadyToInstall, ready.Kind);
        Assert.Equal(sha256, ready.VerifiedSha256);

        // Now simulate checksum mismatch — staged file must be deleted immediately.
        transport.DownloadHandler = (_, dest) =>
        {
            byte[] corrupted = [.. payload];
            corrupted[0] ^= 0xFF;
            File.WriteAllBytes(dest, corrupted);
            return Task.CompletedTask;
        };

        await service.CheckForUpdatesAsync(manual: true, isVoiceActive: false);
        AppUpdateState failed = await service.DownloadAndStageUpdateAsync(isVoiceActive: false);
        Assert.Equal(UpdateStateKind.Error, failed.Kind);
        Assert.Equal("checksum_mismatch", failed.ErrorCode);
        Assert.True(installer.CleanedPaths.Count > 0);
        Assert.All(installer.CleanedPaths, p => Assert.False(File.Exists(p)));
    }

    [Fact]
    public void ZipArchiveSafetyValidator_AcceptsValidFlatRootAndRejectsUnsafeEntries()
    {
        string validZip = Path.Combine(_tempDir, "valid.zip");
        File.WriteAllBytes(validZip, CreateValidZipBytes(out _));
        string extractDir = Path.Combine(_tempDir, "extract-valid");
        ZipArchiveSafetyValidator.ExtractSafely(validZip, extractDir, requireMainExecutable: true);
        Assert.True(File.Exists(Path.Combine(extractDir, "Mumbo.Windows.exe")));

        // Zip-slip traversal
        AssertRejectsZip(AppUpdateErrorCode.ZipSlipRejected, archive =>
        {
            AddTextEntry(archive, "Mumbo.Windows.exe", "ok");
            AddTextEntry(archive, "../escape.exe", "bad");
        });

        // Backslash traversal
        AssertRejectsZip(AppUpdateErrorCode.ZipSlipRejected, archive =>
        {
            AddTextEntry(archive, "Mumbo.Windows.exe", "ok");
            AddTextEntry(archive, @"sub\..\..\escape.exe", "bad");
        });

        // Rooted path
        AssertRejectsZip(AppUpdateErrorCode.ZipSlipRejected, archive =>
        {
            AddTextEntry(archive, "Mumbo.Windows.exe", "ok");
            AddTextEntry(archive, "/etc/passwd", "bad");
        });

        // Drive-letter prefix
        AssertRejectsZip(AppUpdateErrorCode.ZipSlipRejected, archive =>
        {
            AddTextEntry(archive, "Mumbo.Windows.exe", "ok");
            AddTextEntry(archive, @"C:\evil.exe", "bad");
        });

        // Case-insensitive duplicate path
        AssertRejectsZip(AppUpdateErrorCode.DuplicateZipEntry, archive =>
        {
            AddTextEntry(archive, "Mumbo.Windows.exe", "ok");
            AddTextEntry(archive, "lib.dll", "a");
            AddTextEntry(archive, "LIB.DLL", "b");
        });

        // POSIX symlink entry
        AssertRejectsZip(AppUpdateErrorCode.SymlinkRejected, archive =>
        {
            AddTextEntry(archive, "Mumbo.Windows.exe", "ok");
            ZipArchiveEntry link = AddTextEntry(archive, "link.txt", "/target");
            link.ExternalAttributes = unchecked((int)(0xA1FFu << 16));
        });

        // Windows reparse point attribute
        AssertRejectsZip(AppUpdateErrorCode.SymlinkRejected, archive =>
        {
            AddTextEntry(archive, "Mumbo.Windows.exe", "ok");
            ZipArchiveEntry link = AddTextEntry(archive, "reparse.txt", "x");
            link.ExternalAttributes = 0x0400;
        });

        // Missing Mumbo.Windows.exe
        AssertRejectsZip(AppUpdateErrorCode.MissingExecutable, archive =>
        {
            AddTextEntry(archive, "other.dll", "ok");
        });
    }

    [Fact]
    public async Task ActiveCallDeferral_BlocksUnpromptedRestartUntilConfirmed()
    {
        Assert.False(AppUpdateService.IsVoiceCallActive(VoiceConnectionState.Disconnected));
        Assert.True(AppUpdateService.IsVoiceCallActive(VoiceConnectionState.Connecting));
        Assert.True(AppUpdateService.IsVoiceCallActive(VoiceConnectionState.Connected));
        Assert.True(AppUpdateService.IsVoiceCallActive(VoiceConnectionState.Reconnecting));

        byte[] payload = CreateValidZipBytes(out string sha256);
        var transport = new FakeTransport
        {
            ManifestJson = BuildManifestJson("stable", "0.2.0", sha256: sha256, sizeBytes: payload.Length),
            DownloadHandler = (_, dest) =>
            {
                File.WriteAllBytes(dest, payload);
                return Task.CompletedTask;
            },
        };
        var installer = new FakeInstaller(_tempDir);
        var service = CreateService(new InMemoryPreferenceStore(), transport, installer);

        await service.CheckForUpdatesAsync(manual: true, isVoiceActive: true);
        AppUpdateState ready = await service.DownloadAndStageUpdateAsync(isVoiceActive: true);
        Assert.Equal(UpdateStateKind.ReadyToInstall, ready.Kind);
        Assert.True(ready.IsDeferredForActiveCall);

        var ex = await Assert.ThrowsAsync<AppUpdateException>(
            () => service.ApplyPreparedUpdateAsync(isVoiceActive: true, userConfirmedInterruptingCall: false));
        Assert.Equal(AppUpdateErrorCode.ActiveCallBlockingInstall, ex.Code);
        Assert.Equal(0, installer.SwapLaunchCount);

        // Explicit user confirmation overrides deferral.
        await service.ApplyPreparedUpdateAsync(isVoiceActive: true, userConfirmedInterruptingCall: true);
        Assert.Equal(1, installer.SwapLaunchCount);
    }

    [Fact]
    public async Task ReadOnlyInstallDir_TransitionsToFallbackReady()
    {
        byte[] payload = CreateValidZipBytes(out string sha256);
        var transport = new FakeTransport
        {
            ManifestJson = BuildManifestJson("stable", "0.2.0", sha256: sha256, sizeBytes: payload.Length),
            DownloadHandler = (_, dest) =>
            {
                File.WriteAllBytes(dest, payload);
                return Task.CompletedTask;
            },
        };
        var installer = new FakeInstaller(_tempDir) { SimulateReadOnlyInstallDir = true };
        var service = CreateService(new InMemoryPreferenceStore(), transport, installer);

        await service.CheckForUpdatesAsync(manual: true, isVoiceActive: false);
        AppUpdateState state = await service.DownloadAndStageUpdateAsync(isVoiceActive: false);

        Assert.Equal(UpdateStateKind.FallbackReady, state.Kind);
        Assert.NotNull(state.FallbackDownloadPath);
        Assert.Equal(0, installer.SwapLaunchCount);
    }

    [Fact]
    public async Task SkipVersion_SuppressesAutoCheckButNotManualOrMandatory()
    {
        var transport = new FakeTransport
        {
            ManifestJson = BuildManifestJson("stable", "0.2.0"),
        };
        var service = CreateService(new InMemoryPreferenceStore(), transport, new FakeInstaller(_tempDir));

        service.SkipVersion("0.2.0");

        AppUpdateState autoCheck = await service.CheckForUpdatesAsync(manual: false, isVoiceActive: false);
        Assert.Equal(UpdateStateKind.UpToDate, autoCheck.Kind);

        AppUpdateState manualCheck = await service.CheckForUpdatesAsync(manual: true, isVoiceActive: false);
        Assert.Equal(UpdateStateKind.UpdateAvailable, manualCheck.Kind);

        // Mandatory update bypasses skip even for auto-check.
        transport.ManifestJson = BuildManifestJson("stable", "0.2.0", minSupported: "0.2.0");
        AppUpdateState mandatoryAuto = await service.CheckForUpdatesAsync(manual: false, isVoiceActive: false);
        Assert.Equal(UpdateStateKind.UpdateAvailable, mandatoryAuto.Kind);
        Assert.True(mandatoryAuto.IsMandatory);

        service.ClearSkippedVersion();
        Assert.Null(service.Preferences.SkippedVersion);
    }

    [Fact]
    public void Redaction_StripsQueryFragmentAndUserinfo()
    {
        string raw = "Failed fetching https://user:secret@example.invalid/update.json?token=abc123#frag now";
        string redacted = AppUpdateRedaction.SanitizeMessage(raw);
        Assert.DoesNotContain("secret", redacted);
        Assert.DoesNotContain("token=", redacted);
        Assert.DoesNotContain("#frag", redacted);
        Assert.Contains("https://***@example.invalid/update.json", redacted);
    }

    [Fact]
    public void DefaultAutoCheckInterval_IsFourHours()
    {
        Assert.Equal(TimeSpan.FromHours(4), AppUpdateService.DefaultAutoCheckInterval);
    }

    [Theory]
    [InlineData("v1.2.3+sha.abcdef0", 0, 9, 0, "1.2.3")]
    [InlineData("V2.4.1-rc.1+build.42", 0, 9, 0, "2.4.1-rc.1")]
    [InlineData("0.5.0", 0, 9, 0, "0.5.0")]
    [InlineData("   ", 1, 4, 2, "1.4.2")]
    [InlineData(null, 3, 2, 1, "3.2.1")]
    [InlineData("not-a-semver", 0, 8, 5, "0.8.5")]
    [InlineData("vv1.2.3", 0, 7, 0, "0.7.0")]
    [InlineData("invalid", -1, -1, -1, "0.1.0")]
    public void ResolveAppVersion_HandlesMetadataPrefixAndFallbacks(
        string? infoVersion,
        int major,
        int minor,
        int build,
        string expected)
    {
        Version? asmVersion = major >= 0 ? new Version(major, minor, build) : null;
        string resolved = AppUpdateService.ResolveAppVersion(infoVersion, asmVersion);
        Assert.Equal(expected, resolved);
    }

    [Fact]
    public async Task CheckForUpdatesIfStaleAsync_EnforcesFourHourInterval_AutoCheckToggle_AndNoOverlap()
    {
        DateTimeOffset now = new(2026, 12, 30, 6, 0, 0, TimeSpan.Zero);
        var store = new InMemoryPreferenceStore();
        var transport = new CountingFakeTransport { ManifestJson = BuildManifestJson("stable", "0.2.0") };
        var service = new AppUpdateService(
            store,
            transport,
            new FakeInstaller(_tempDir),
            currentVersion: "0.1.0",
            nowProvider: () => now,
            autoCheckInterval: TimeSpan.FromHours(4));

        // First launch has no LastCheckedAtUtc -> runs check.
        AppUpdateState first = await service.CheckForUpdatesIfStaleAsync(isVoiceActive: false);
        Assert.Equal(UpdateStateKind.UpdateAvailable, first.Kind);
        Assert.Equal(1, transport.FetchCount);

        // 3h59m later -> still fresh, skipped.
        now = now.AddHours(3).AddMinutes(59);
        AppUpdateState fresh = await service.CheckForUpdatesIfStaleAsync(isVoiceActive: false);
        Assert.Equal(1, transport.FetchCount);
        Assert.Same(first, fresh);

        // Disable auto-check -> skipped even past 4h.
        now = now.AddMinutes(5);
        service.UpdatePreferences(service.Preferences with { AutoCheckEnabled = false });
        _ = await service.CheckForUpdatesIfStaleAsync(isVoiceActive: false);
        Assert.Equal(1, transport.FetchCount);

        // Re-enable auto-check past 4h -> runs again.
        service.UpdatePreferences(service.Preferences with { AutoCheckEnabled = true });
        _ = await service.CheckForUpdatesIfStaleAsync(isVoiceActive: false);
        Assert.Equal(2, transport.FetchCount);

        // Verify overlapping stale calls do not launch duplicate fetches.
        now = now.AddHours(5);
        var gate = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        transport.PendingFetch = gate.Task;
        Task<AppUpdateState> inflightA = service.CheckForUpdatesIfStaleAsync(isVoiceActive: false);
        Task<AppUpdateState> inflightB = service.CheckForUpdatesIfStaleAsync(isVoiceActive: false);
        Assert.Equal(UpdateStateKind.Checking, (await inflightB).Kind);
        Assert.Equal(3, transport.FetchCount);
        gate.SetResult(BuildManifestJson("stable", "0.2.0"));
        Assert.Equal(UpdateStateKind.UpdateAvailable, (await inflightA).Kind);
    }

    [Fact]
    public async Task ShouldPresentUpdatePrompt_AndMandatorySkipGuard()
    {
        var store = new InMemoryPreferenceStore();
        var transport = new FakeTransport { ManifestJson = BuildManifestJson("stable", "0.2.0") };
        var service = CreateService(store, transport, new FakeInstaller(_tempDir));

        // Non-mandatory update: silent during voice call, prompted when idle.
        AppUpdateState optionalState = await service.CheckForUpdatesAsync(manual: false, isVoiceActive: true);
        Assert.False(optionalState.IsMandatory);
        Assert.False(AppUpdateService.ShouldPresentUpdatePrompt(optionalState, isVoiceActive: true));
        Assert.True(AppUpdateService.ShouldPresentUpdatePrompt(optionalState, isVoiceActive: false));
        Assert.Equal("update_available(0.2.0)", service.GetRedactedUpdateStateSummary());

        // Mandatory update: prompted immediately even during voice call and cannot be skipped.
        transport.ManifestJson = BuildManifestJson("stable", "0.3.0", minSupported: "0.2.0");
        AppUpdateState mandatoryState = await service.CheckForUpdatesAsync(manual: false, isVoiceActive: true);
        Assert.True(mandatoryState.IsMandatory);
        Assert.True(AppUpdateService.ShouldPresentUpdatePrompt(mandatoryState, isVoiceActive: true));
        Assert.Equal("update_available_mandatory(0.3.0)", service.GetRedactedUpdateStateSummary());

        service.SkipVersion("0.3.0");
        Assert.Null(service.Preferences.SkippedVersion);
        Assert.Equal(UpdateStateKind.UpdateAvailable, service.State.Kind);
    }

    private sealed class CountingFakeTransport : IAppUpdateTransport
    {
        public string ManifestJson { get; set; } = "{}";

        public int FetchCount { get; private set; }

        public Task<string>? PendingFetch { get; set; }

        public Task<string> FetchManifestAsync(Uri manifestUri, long maxBytes, CancellationToken cancellationToken = default)
        {
            FetchCount++;
            if (PendingFetch is not null)
            {
                Task<string> task = PendingFetch;
                PendingFetch = null;
                return task;
            }

            return Task.FromResult(ManifestJson);
        }

        public Task DownloadArtifactAsync(
            Uri artifactUri,
            string destinationPath,
            long expectedSizeBytes,
            IProgress<UpdateDownloadProgress>? progress = null,
            CancellationToken cancellationToken = default) =>
            throw new NotSupportedException();
    }

    private void AssertRejectsZip(AppUpdateErrorCode expectedCode, Action<ZipArchive> populate)
    {
        string zipPath = Path.Combine(_tempDir, $"bad-{Guid.NewGuid():N}.zip");
        using (var fs = new FileStream(zipPath, FileMode.CreateNew, FileAccess.Write))
        using (var archive = new ZipArchive(fs, ZipArchiveMode.Create))
        {
            populate(archive);
        }

        string dest = Path.Combine(_tempDir, $"extract-bad-{Guid.NewGuid():N}");
        var ex = Assert.Throws<AppUpdateException>(
            () => ZipArchiveSafetyValidator.ExtractSafely(zipPath, dest, requireMainExecutable: true));
        Assert.Equal(expectedCode, ex.Code);
        Assert.False(Directory.Exists(dest));
    }

    private static ZipArchiveEntry AddTextEntry(ZipArchive archive, string name, string content)
    {
        ZipArchiveEntry entry = archive.CreateEntry(name);
        using var writer = new StreamWriter(entry.Open(), Encoding.UTF8);
        writer.Write(content);
        return entry;
    }

    private static byte[] CreateValidZipBytes(out string sha256)
    {
        using var ms = new MemoryStream();
        using (var archive = new ZipArchive(ms, ZipArchiveMode.Create, leaveOpen: true))
        {
            AddTextEntry(archive, "Mumbo.Windows.exe", "MZ-SYNTHETIC-EXE");
            AddTextEntry(archive, "mumbo_core.dll", "MZ-SYNTHETIC-DLL");
        }

        byte[] bytes = ms.ToArray();
        sha256 = Convert.ToHexString(SHA256.HashData(bytes)).ToLowerInvariant();
        return bytes;
    }

    private static AppUpdateService CreateService(
        IAppUpdatePreferenceStore store,
        IAppUpdateTransport transport,
        IAppUpdateInstaller installer) =>
        new(store, transport, installer, currentVersion: "0.1.0");

    private static string BuildManifestJson(
        string channel = "stable",
        string version = "0.2.0",
        string? minSupported = null,
        string sha256 = "5555555555555555555555555555555555555555555555555555555555555555",
        long sizeBytes = 1024,
        string? mirrorUrl = null)
    {
        string minField = minSupported is null ? "" : $@"""min_supported_version"": ""{minSupported}"",";
        string mirrorsField = mirrorUrl is null ? "" : $@"""mirror_urls"": [""{mirrorUrl}""],";
        return $$"""
            {
              "schema_version": 1,
              "channel": "{{channel}}",
              "version": "{{version}}",
              "tag": "v{{version}}",
              "generated_at": "2026-12-27T00:00:00Z",
              {{minField}}
              "release_notes_url": "https://example.invalid/mumbo/releases/tag/v{{version}}",
              "release_notes_markdown": "Synthetic update notes.",
              "artifacts": [
                {
                  "platform": "windows",
                  "arch": "x64",
                  "format": "zip",
                  "install_mode": "in_app_replace",
                  "url": "https://example.invalid/mumbo-windows-x64.zip",
                  {{mirrorsField}}
                  "filename": "mumbo-windows-x64.zip",
                  "sha256": "{{sha256}}",
                  "size_bytes": {{sizeBytes}}
                }
              ]
            }
            """;
    }

    private static string ResolveRepoFile(string relativePath)
    {
        string dir = AppContext.BaseDirectory;
        while (!string.IsNullOrEmpty(dir))
        {
            string candidate = Path.Combine(dir, relativePath.Replace('/', Path.DirectorySeparatorChar));
            if (File.Exists(candidate))
            {
                return candidate;
            }

            DirectoryInfo? parent = Directory.GetParent(dir);
            if (parent is null)
            {
                break;
            }

            dir = parent.FullName;
        }

        throw new FileNotFoundException($"Could not locate repo fixture '{relativePath}'.");
    }

    private sealed class InMemoryPreferenceStore : IAppUpdatePreferenceStore
    {
        private AppUpdatePreferences _prefs = AppUpdatePreferences.CreateDefault();

        public AppUpdatePreferences Load() => _prefs;

        public void Save(AppUpdatePreferences preferences) => _prefs = preferences;
    }

    private sealed class FakeTransport : IAppUpdateTransport
    {
        public string ManifestJson { get; set; } = "{}";

        public Func<Uri, string, Task>? DownloadHandler { get; set; }

        public Task<string> FetchManifestAsync(Uri manifestUri, long maxBytes, CancellationToken cancellationToken = default) =>
            Task.FromResult(ManifestJson);

        public Task DownloadArtifactAsync(
            Uri artifactUri,
            string destinationPath,
            long expectedSizeBytes,
            IProgress<UpdateDownloadProgress>? progress = null,
            CancellationToken cancellationToken = default)
        {
            if (DownloadHandler is null)
            {
                throw new InvalidOperationException("DownloadHandler not configured.");
            }

            string? dir = Path.GetDirectoryName(destinationPath);
            if (!string.IsNullOrEmpty(dir))
            {
                Directory.CreateDirectory(dir);
            }

            return DownloadHandler(artifactUri, destinationPath);
        }
    }

    private sealed class FakeInstaller : IAppUpdateInstaller
    {
        private readonly string _root;

        public FakeInstaller(string root)
        {
            _root = root;
        }

        public bool SimulateReadOnlyInstallDir { get; set; }

        public int SwapLaunchCount { get; private set; }

        public List<string> CleanedPaths { get; } = [];

        public string GetStagingArchivePath(string version, string filename) =>
            Path.Combine(_root, "staging", version, filename);

        public bool CanWriteInstallDirectory(string installDirectory) => !SimulateReadOnlyInstallDir;

        public async Task<StagedUpdateResult> VerifyAndStageAsync(
            string archivePath,
            UpdateManifest manifest,
            UpdateArtifact artifact,
            CancellationToken cancellationToken = default)
        {
            try
            {
                await AppUpdateManifestValidator.VerifyFileSizeAndSha256Async(
                    archivePath,
                    artifact.SizeBytes ?? 0,
                    artifact.Sha256 ?? string.Empty,
                    cancellationToken);

                string extractDir = Path.Combine(_root, "staging", manifest.Version, "payload");
                ZipArchiveSafetyValidator.ExtractSafely(archivePath, extractDir, requireMainExecutable: true, cancellationToken);

                if (SimulateReadOnlyInstallDir)
                {
                    return new StagedUpdateResult(
                        IsFallbackReadOnly: true,
                        ArchivePath: archivePath,
                        ExtractedDirectory: null,
                        FallbackDirectory: Path.Combine(_root, "downloads"),
                        VerifiedSha256: artifact.Sha256!);
                }

                return new StagedUpdateResult(
                    IsFallbackReadOnly: false,
                    ArchivePath: archivePath,
                    ExtractedDirectory: extractDir,
                    FallbackDirectory: null,
                    VerifiedSha256: artifact.Sha256!);
            }
            catch
            {
                CleanupPath(archivePath);
                throw;
            }
        }

        public void LaunchSwapAndRelaunch(StagedUpdateResult stagedUpdate, int currentProcessId)
        {
            SwapLaunchCount++;
        }

        public void CleanupPath(string? path)
        {
            if (string.IsNullOrWhiteSpace(path))
            {
                return;
            }

            CleanedPaths.Add(path);
            if (File.Exists(path))
            {
                File.Delete(path);
            }
            else if (Directory.Exists(path))
            {
                Directory.Delete(path, recursive: true);
            }
        }
    }

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, HttpResponseMessage> _responder;

        public StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
        {
            _responder = responder;
        }

        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(_responder(request));
    }
}
