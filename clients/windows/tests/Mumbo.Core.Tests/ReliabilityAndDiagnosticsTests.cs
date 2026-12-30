using System.Text;
using System.Text.Json;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ReliabilityAndDiagnosticsTests : IDisposable
{
    private readonly string _tempDir;

    public ReliabilityAndDiagnosticsTests()
    {
        _tempDir = Path.Combine(Path.GetTempPath(), $"mumbo-reliability-tests-{Guid.NewGuid():N}");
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
    public void DiagnosticRedactor_ScrubsSecretsTokensCookiesDmBodiesAndPeerIds_PreservesSafeFields_AndIsIdempotent()
    {
        const string fakeJwt = "eyJhbGciOiJIUzI1NiIsInR5cCI6IkpXVCJ9.eyJzdWIiOiJ1c2VyLTEyMyJ9.sig_value_here";
        string sample = $$"""
            POST https://alice:hunter2@example.invalid/api/v1/dm?token=query-secret#frag
            WSS wss://example.invalid/rtc?access_token=ws-secret
            Authorization: Bearer live-bearer-secret
            Cookie: session=cookie-secret; theme=dark
            Set-Cookie: refresh=set-cookie-secret; HttpOnly
            LIVEKIT_API_SECRET=lk-secret-value
            MUMBO_MCP_AUTH_TOKEN=mcp-token-value
            MUMBO_ADMIN_BOOTSTRAP_TOKEN=admin-bootstrap-value
            password=pw-value api_key=ak-value stream_key=sk-value
            jwt={{fakeJwt}}
            {"peer_id":"peer-secret-99","dm_body":"hello private dm","message_body":"secret msg","body":"body text","content":"content text","channel_id":"ch-general","token_count":7,"identity":"alice"}
            """;

        string redactedOnce = DiagnosticRedactor.Redact(sample);
        string redactedTwice = DiagnosticRedactor.Redact(redactedOnce);

        Assert.Equal(redactedOnce, redactedTwice);

        string[] forbidden =
        [
            "hunter2",
            "query-secret",
            "#frag",
            "ws-secret",
            "live-bearer-secret",
            "cookie-secret",
            "set-cookie-secret",
            "lk-secret-value",
            "mcp-token-value",
            "admin-bootstrap-value",
            "pw-value",
            "ak-value",
            "sk-value",
            fakeJwt,
            "peer-secret-99",
            "hello private dm",
            "secret msg",
            "body text",
            "content text",
        ];
        foreach (string secret in forbidden)
        {
            Assert.DoesNotContain(secret, redactedOnce, StringComparison.Ordinal);
        }

        Assert.Contains("https://***@example.invalid/api/v1/dm", redactedOnce, StringComparison.Ordinal);
        Assert.Contains("wss://example.invalid/rtc", redactedOnce, StringComparison.Ordinal);
        Assert.Contains("Authorization: Bearer <redacted>", redactedOnce, StringComparison.Ordinal);
        Assert.Contains("\"channel_id\":\"ch-general\"", redactedOnce, StringComparison.Ordinal);
        Assert.Contains("\"token_count\":7", redactedOnce, StringComparison.Ordinal);
        Assert.Contains("\"identity\":\"alice\"", redactedOnce, StringComparison.Ordinal);
        Assert.Contains("<redacted>", redactedOnce, StringComparison.Ordinal);
    }

    [Fact]
    public void DiagnosticRedactor_FormatsNestedExceptionsSafely()
    {
        var inner = new InvalidOperationException("Bearer inner-secret dm_body=\"top secret\"");
        var outer = new Exception("LIVEKIT_API_SECRET=outer-lk-secret", inner);

        string text = DiagnosticRedactor.FormatRedactedException("TestHook", outer, maxBytes: 1024);

        Assert.DoesNotContain("inner-secret", text, StringComparison.Ordinal);
        Assert.DoesNotContain("top secret", text, StringComparison.Ordinal);
        Assert.DoesNotContain("outer-lk-secret", text, StringComparison.Ordinal);
        Assert.Contains("TestHook", text, StringComparison.Ordinal);
        Assert.Contains("InvalidOperationException", text, StringComparison.Ordinal);
        Assert.True(Encoding.UTF8.GetByteCount(text) <= 1024);
    }

    [Fact]
    public void CrashLogWriter_RedactsBoundsAndRotatesWithinSizeBudget()
    {
        string logPath = Path.Combine(_tempDir, "logs", "crash.log");
        var now = new DateTimeOffset(2026, 12, 30, 5, 12, 0, TimeSpan.Zero);
        var writer = new CrashLogWriter(
            logFilePath: logPath,
            maxEntryBytes: 512,
            maxFileBytes: 1024,
            nowProvider: () => now);

        string hugeSecretPayload =
            "Authorization: Bearer ultra-secret-token peer_id=peer-xyz " + new string('A', 2000);
        Assert.True(writer.TryWriteMessage("HookA", hugeSecretPayload));

        string contentAfterFirst = File.ReadAllText(logPath);
        Assert.DoesNotContain("ultra-secret-token", contentAfterFirst, StringComparison.Ordinal);
        Assert.DoesNotContain("peer-xyz", contentAfterFirst, StringComparison.Ordinal);
        Assert.True(new FileInfo(logPath).Length <= 512);

        // Force rotation into crash.log.1
        now = now.AddSeconds(1);
        Assert.True(writer.TryWriteMessage("HookB", hugeSecretPayload));
        now = now.AddSeconds(1);
        Assert.True(writer.TryWriteMessage("HookC", "password=rot-secret channel_id=ch-42"));

        Assert.True(File.Exists(writer.BackupFilePath));
        long activeLen = new FileInfo(logPath).Length;
        long backupLen = new FileInfo(writer.BackupFilePath).Length;
        Assert.True(activeLen <= 1024);
        Assert.True(backupLen <= 1024);
        Assert.True(activeLen + backupLen <= 2048);

        CrashBreadcrumbSummary? crumb = writer.TryReadLastCrashBreadcrumb(maxPreviewFrames: 4);
        Assert.NotNull(crumb);
        Assert.Equal("HookC", crumb.Source);
        Assert.DoesNotContain("rot-secret", crumb.Summary, StringComparison.Ordinal);
        Assert.Contains("channel_id=ch-42", crumb.Summary, StringComparison.Ordinal);

        Assert.True(writer.TryClear());
        Assert.False(File.Exists(logPath));
        Assert.False(File.Exists(writer.BackupFilePath));
    }

    [Fact]
    public void StartupCrashGuard_EntersSafeModeAtTwoUncleanExitsInFifteenSeconds_AndPreservesAuthVault()
    {
        string guardPath = Path.Combine(_tempDir, "startup-guard.json");
        string vaultDir = Path.Combine(_tempDir, "auth-vault");
        Directory.CreateDirectory(vaultDir);
        string sentinelVaultFile = Path.Combine(vaultDir, "session-demo.bin");
        byte[] sentinelBytes = [0xDE, 0xAD, 0xBE, 0xEF];
        File.WriteAllBytes(sentinelVaultFile, sentinelBytes);

        DateTimeOffset now = new(2026, 12, 30, 6, 0, 0, TimeSpan.Zero);
        var guard = new StartupCrashGuard(guardPath, () => now);

        // Launch 1 -> clean start
        StartupCrashGuardSnapshot s1 = guard.RecordLaunch();
        Assert.False(s1.ShouldEnterSafeMode);
        Assert.Equal(0, s1.ConsecutiveUncleanExits);
        Assert.True(s1.PreservesCredentials);

        // Launch 2 after 5s unclean exit -> count = 1, still below threshold 2
        now = now.AddSeconds(5);
        StartupCrashGuardSnapshot s2 = guard.RecordLaunch();
        Assert.False(s2.ShouldEnterSafeMode);
        Assert.Equal(1, s2.ConsecutiveUncleanExits);

        // Launch 3 after 8s unclean exit -> count = 2, triggers Safe Mode!
        now = now.AddSeconds(8);
        StartupCrashGuardSnapshot s3 = guard.RecordLaunch();
        Assert.True(s3.ShouldEnterSafeMode);
        Assert.True(s3.SafeModeActive);
        Assert.Equal(2, s3.ConsecutiveUncleanExits);
        Assert.True(s3.PreservesCredentials);

        // Safe Mode entered resets pending disk state while keeping in-memory SafeModeActive true.
        guard.MarkSafeModeEntered();
        Assert.True(guard.CurrentSnapshot.SafeModeActive);

        // Next launch after Safe Mode starts cleanly (no infinite loop).
        now = now.AddSeconds(2);
        StartupCrashGuardSnapshot s4 = guard.RecordLaunch();
        Assert.False(s4.ShouldEnterSafeMode);
        Assert.Equal(0, s4.ConsecutiveUncleanExits);

        // Surviving >= 15s clears pending state so later relaunch is clean.
        guard.MarkLaunchStabilized();
        now = now.AddSeconds(3);
        StartupCrashGuardSnapshot s5 = guard.RecordLaunch();
        Assert.False(s5.ShouldEnterSafeMode);
        Assert.Equal(0, s5.ConsecutiveUncleanExits);

        // Clean termination clears pending state even within 15s.
        guard.RecordCleanTermination();
        now = now.AddSeconds(1);
        StartupCrashGuardSnapshot s6 = guard.RecordLaunch();
        Assert.False(s6.ShouldEnterSafeMode);
        Assert.Equal(0, s6.ConsecutiveUncleanExits);

        // DPAPI auth-vault directory fixture untouched!
        Assert.True(File.Exists(sentinelVaultFile));
        Assert.Equal(sentinelBytes, File.ReadAllBytes(sentinelVaultFile));
    }

    [Fact]
    public void StartupCrashGuard_IgnoresStaleUncleanExitBeyondStabilityWindow_AndToleratesCorruptJson()
    {
        string guardPath = Path.Combine(_tempDir, "startup-guard-corrupt.json");
        DateTimeOffset now = new(2026, 12, 30, 6, 0, 0, TimeSpan.Zero);
        var guard = new StartupCrashGuard(guardPath, () => now);

        File.WriteAllText(guardPath, "{ not valid json !!!");
        StartupCrashGuardSnapshot afterCorrupt = guard.RecordLaunch();
        Assert.False(afterCorrupt.ShouldEnterSafeMode);
        Assert.Equal(0, afterCorrupt.ConsecutiveUncleanExits);

        // After 16s (>= 15s window), prior pending launch does not increment crash count.
        now = now.AddSeconds(16);
        StartupCrashGuardSnapshot afterStableWindow = guard.RecordLaunch();
        Assert.False(afterStableWindow.ShouldEnterSafeMode);
        Assert.Equal(0, afterStableWindow.ConsecutiveUncleanExits);
    }

    [Fact]
    public void DiagnosticBundleExporter_DoubleRedactsAllFields_AndMatchesSchema()
    {
        const string fakeJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.c2ln";
        var request = new DiagnosticBundleRequest(
            AppVersion: "v0.4.0+sha.1234",
            SafeModeActive: true,
            CrashLoopCount: 2,
            UpdateChannel: "stable",
            LastUpdateCheckAtUtc: new DateTimeOffset(2026, 12, 30, 4, 0, 0, TimeSpan.Zero),
            UpdateStateSummary: "update_available_mandatory(0.5.0)?token=summary-secret",
            CrashBreadcrumb: new CrashBreadcrumbSummary(
                SchemaVersion: 1,
                Timestamp: "2026-12-30T05:12:00Z",
                Source: "AppDomainUnhandledException",
                Summary: $"Failure with Bearer crumb-secret jwt={fakeJwt} dm_body=\"hi bob\" peer_id=peer-42",
                CallStackLines: ["at Foo() Cookie: sid=frame-cookie-secret"],
                Truncated: false),
            CrashLogEntries:
            [
                "https://user:pass@example.invalid/update.json?sig=log-query-secret LIVEKIT_API_SECRET=log-lk-secret",
            ],
            ClientStatus: new DiagnosticClientStatusSnapshot(
                ConnectionState: "connected",
                ServerUrl: "https://example.invalid/api?token=status-url-secret",
                SelectedChannelId: "ch-lobby",
                Identity: "alice",
                IsMuted: false,
                IsDeafened: false,
                TransmitMode: "vad",
                IsTransmitting: false,
                ChannelCount: 3,
                ParticipantCount: 2,
                ChatCount: 10,
                DmCount: 1,
                TotalUnreadCount: 4,
                TotalUnreadMentionCount: 1,
                LoopbackMode: "off",
                StageLayoutMode: "hidden",
                VoiceAiTier: "off"),
            OsVersion: "Windows 11 Synthetic",
            Architecture: "x64",
            ExportedAtUtc: new DateTimeOffset(2026, 12, 30, 5, 15, 0, TimeSpan.Zero));

        string bundlePath = Path.Combine(_tempDir, DiagnosticBundleExporter.DefaultBundleFileName);
        DiagnosticBundleExporter.WriteBundleToFile(bundlePath, request);
        string json = File.ReadAllText(bundlePath);

        string[] forbidden =
        [
            "summary-secret",
            "crumb-secret",
            fakeJwt,
            "hi bob",
            "peer-42",
            "frame-cookie-secret",
            "log-query-secret",
            "log-lk-secret",
            "status-url-secret",
            "user:pass@",
        ];
        foreach (string secret in forbidden)
        {
            Assert.DoesNotContain(secret, json, StringComparison.Ordinal);
        }

        using JsonDocument doc = JsonDocument.Parse(json);
        JsonElement root = doc.RootElement;
        Assert.Equal(1, root.GetProperty("schema_version").GetInt32());

        JsonElement meta = root.GetProperty("metadata");
        Assert.Equal("windows", meta.GetProperty("platform").GetString());
        Assert.Equal("0.4.0", meta.GetProperty("app_version").GetString());
        Assert.True(meta.GetProperty("safe_mode_active").GetBoolean());
        Assert.Equal(2, meta.GetProperty("crash_loop_count").GetInt32());
        Assert.Equal("stable", meta.GetProperty("update_channel").GetString());
        Assert.True(meta.GetProperty("has_crash_breadcrumb").GetBoolean());
        Assert.Equal(1, meta.GetProperty("entry_count").GetInt32());

        JsonElement clientStatus = meta.GetProperty("client_status");
        Assert.Equal("ch-lobby", clientStatus.GetProperty("selected_channel_id").GetString());
        Assert.Equal("alice", clientStatus.GetProperty("identity").GetString());
        Assert.Equal("https://example.invalid/api", clientStatus.GetProperty("server_url").GetString());
    }
}
