using System.Globalization;
using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using System.Text.Json.Serialization;

namespace Mumbo.Core.Services;

/// <summary>Redacted client status metadata included in diagnostic bundles (aligned with <see cref="ClientMcpSanitizedSnapshot"/>).</summary>
public sealed record DiagnosticClientStatusSnapshot(
    [property: JsonPropertyName("connection_state")] string ConnectionState,
    [property: JsonPropertyName("server_url"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? ServerUrl,
    [property: JsonPropertyName("selected_channel_id"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? SelectedChannelId,
    [property: JsonPropertyName("identity"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? Identity,
    [property: JsonPropertyName("is_muted")] bool IsMuted,
    [property: JsonPropertyName("is_deafened")] bool IsDeafened,
    [property: JsonPropertyName("transmit_mode")] string TransmitMode,
    [property: JsonPropertyName("is_transmitting")] bool IsTransmitting,
    [property: JsonPropertyName("channel_count")] int ChannelCount,
    [property: JsonPropertyName("participant_count")] int ParticipantCount,
    [property: JsonPropertyName("chat_count")] int ChatCount,
    [property: JsonPropertyName("dm_count")] int DmCount,
    [property: JsonPropertyName("total_unread_count")] int TotalUnreadCount,
    [property: JsonPropertyName("total_unread_mention_count")] int TotalUnreadMentionCount,
    [property: JsonPropertyName("loopback_mode")] string LoopbackMode,
    [property: JsonPropertyName("stage_layout_mode")] string StageLayoutMode,
    [property: JsonPropertyName("voice_ai_tier")] string VoiceAiTier)
{
    public static DiagnosticClientStatusSnapshot FromMcpSnapshot(ClientMcpSanitizedSnapshot snapshot)
    {
        ArgumentNullException.ThrowIfNull(snapshot);
        string? safeServerUrl = string.IsNullOrWhiteSpace(snapshot.ServerUrl)
            ? null
            : AppUpdateRedaction.RedactUrl(DiagnosticRedactor.DoubleRedact(snapshot.ServerUrl));
        string? safeChannelId = string.IsNullOrWhiteSpace(snapshot.SelectedChannelId)
            ? null
            : DiagnosticRedactor.DoubleRedact(snapshot.SelectedChannelId);
        string? safeIdentity = string.IsNullOrWhiteSpace(snapshot.Identity)
            ? null
            : DiagnosticRedactor.DoubleRedact(snapshot.Identity);

        return new DiagnosticClientStatusSnapshot(
            ConnectionState: DiagnosticRedactor.DoubleRedact(snapshot.ConnectionState.Status),
            ServerUrl: safeServerUrl,
            SelectedChannelId: safeChannelId,
            Identity: safeIdentity,
            IsMuted: snapshot.IsMuted,
            IsDeafened: snapshot.IsDeafened,
            TransmitMode: DiagnosticRedactor.DoubleRedact(snapshot.TransmitMode),
            IsTransmitting: snapshot.IsTransmitting,
            ChannelCount: Math.Max(0, snapshot.ChannelCount),
            ParticipantCount: Math.Max(0, snapshot.ParticipantCount),
            ChatCount: Math.Max(0, snapshot.ChatCount),
            DmCount: Math.Max(0, snapshot.DmCount),
            TotalUnreadCount: Math.Max(0, snapshot.TotalUnreadCount),
            TotalUnreadMentionCount: Math.Max(0, snapshot.TotalUnreadMentionCount),
            LoopbackMode: DiagnosticRedactor.DoubleRedact(snapshot.LoopbackMode),
            StageLayoutMode: DiagnosticRedactor.DoubleRedact(snapshot.StageLayoutMode),
            VoiceAiTier: DiagnosticRedactor.DoubleRedact(snapshot.VoiceAiTier));
    }
}

/// <summary>Metadata section matching <c>docs/ui-reference/reliability-and-ota-diagnostics/README.md</c> §5.</summary>
public sealed record DiagnosticBundleMetadata(
    [property: JsonPropertyName("platform")] string Platform,
    [property: JsonPropertyName("app_version")] string AppVersion,
    [property: JsonPropertyName("os_version")] string OsVersion,
    [property: JsonPropertyName("architecture")] string Architecture,
    [property: JsonPropertyName("exported_at")] string ExportedAt,
    [property: JsonPropertyName("safe_mode_active")] bool SafeModeActive,
    [property: JsonPropertyName("crash_loop_count")] int CrashLoopCount,
    [property: JsonPropertyName("update_channel")] string UpdateChannel,
    [property: JsonPropertyName("last_update_check_at"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] string? LastUpdateCheckAt,
    [property: JsonPropertyName("update_state_summary")] string UpdateStateSummary,
    [property: JsonPropertyName("entry_count")] int EntryCount,
    [property: JsonPropertyName("has_crash_breadcrumb")] bool HasCrashBreadcrumb,
    [property: JsonPropertyName("client_status"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] DiagnosticClientStatusSnapshot? ClientStatus);

/// <summary>Double-redacted diagnostic bundle payload (<c>schema_version = 1</c>).</summary>
public sealed record DiagnosticBundle(
    [property: JsonPropertyName("schema_version")] int SchemaVersion,
    [property: JsonPropertyName("metadata")] DiagnosticBundleMetadata Metadata,
    [property: JsonPropertyName("crash_breadcrumb"), JsonIgnore(Condition = JsonIgnoreCondition.WhenWritingNull)] CrashBreadcrumbSummary? CrashBreadcrumb,
    [property: JsonPropertyName("entries")] IReadOnlyList<string> Entries);

/// <summary>Input options for building a bounded, double-redacted diagnostic bundle.</summary>
public sealed record DiagnosticBundleRequest(
    string AppVersion,
    bool SafeModeActive,
    int CrashLoopCount,
    string UpdateChannel,
    DateTimeOffset? LastUpdateCheckAtUtc,
    string UpdateStateSummary,
    CrashBreadcrumbSummary? CrashBreadcrumb = null,
    IReadOnlyList<string>? CrashLogEntries = null,
    DiagnosticClientStatusSnapshot? ClientStatus = null,
    string? OsVersion = null,
    string? Architecture = null,
    DateTimeOffset? ExportedAtUtc = null);

/// <summary>
/// Builds and exports bounded, double-redacted UTF-8 JSON diagnostic bundles
/// (<c>mumbo-diagnostics-redacted.json</c>) matching the Apple-first benchmark schema.
/// </summary>
public static class DiagnosticBundleExporter
{
    public const int CurrentSchemaVersion = 1;
    public const string DefaultBundleFileName = "mumbo-diagnostics-redacted.json";
    public const int DefaultMaxBundleBytes = 256 * 1024;

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        WriteIndented = true,
        DefaultIgnoreCondition = JsonIgnoreCondition.WhenWritingNull,
    };

    /// <summary>Builds a double-redacted <see cref="DiagnosticBundle"/> from the given request.</summary>
    public static DiagnosticBundle MakeRedactedBundle(DiagnosticBundleRequest request)
    {
        ArgumentNullException.ThrowIfNull(request);

        string safeVersion = DiagnosticRedactor.DoubleRedact(
            AppUpdateService.ResolveAppVersion(request.AppVersion, assemblyVersion: null));
        string safeOsVersion = DiagnosticRedactor.DoubleRedact(
            string.IsNullOrWhiteSpace(request.OsVersion)
                ? RuntimeInformation.OSDescription
                : request.OsVersion);
        string safeArch = DiagnosticRedactor.DoubleRedact(
            string.IsNullOrWhiteSpace(request.Architecture)
                ? RuntimeInformation.ProcessArchitecture.ToString().ToLowerInvariant()
                : request.Architecture.ToLowerInvariant());
        string exportedAt = (request.ExportedAtUtc ?? DateTimeOffset.UtcNow)
            .ToUniversalTime()
            .ToString("O", CultureInfo.InvariantCulture);
        string safeChannel = DiagnosticRedactor.DoubleRedact(
            string.IsNullOrWhiteSpace(request.UpdateChannel) ? "stable" : request.UpdateChannel.Trim().ToLowerInvariant());
        string? lastCheckAt = request.LastUpdateCheckAtUtc?.ToUniversalTime()
            .ToString("O", CultureInfo.InvariantCulture);
        string safeUpdateSummary = DiagnosticRedactor.DoubleRedact(
            string.IsNullOrWhiteSpace(request.UpdateStateSummary) ? "idle" : request.UpdateStateSummary);

        CrashBreadcrumbSummary? safeBreadcrumb = request.CrashBreadcrumb is null
            ? null
            : RedactBreadcrumb(request.CrashBreadcrumb);

        var safeEntries = new List<string>();
        if (request.CrashLogEntries is { Count: > 0 })
        {
            for (int i = 0; i < request.CrashLogEntries.Count; i++)
            {
                string scrubbed = DiagnosticRedactor.DoubleRedact(request.CrashLogEntries[i]);
                if (!string.IsNullOrWhiteSpace(scrubbed))
                {
                    safeEntries.Add(scrubbed);
                }
            }
        }

        DiagnosticClientStatusSnapshot? safeStatus = request.ClientStatus is null
            ? null
            : RedactClientStatus(request.ClientStatus);

        var metadata = new DiagnosticBundleMetadata(
            Platform: "windows",
            AppVersion: safeVersion,
            OsVersion: safeOsVersion,
            Architecture: safeArch,
            ExportedAt: exportedAt,
            SafeModeActive: request.SafeModeActive,
            CrashLoopCount: Math.Max(0, request.CrashLoopCount),
            UpdateChannel: safeChannel,
            LastUpdateCheckAt: lastCheckAt,
            UpdateStateSummary: safeUpdateSummary,
            EntryCount: safeEntries.Count,
            HasCrashBreadcrumb: safeBreadcrumb is not null,
            ClientStatus: safeStatus);

        return new DiagnosticBundle(
            SchemaVersion: CurrentSchemaVersion,
            Metadata: metadata,
            CrashBreadcrumb: safeBreadcrumb,
            Entries: safeEntries);
    }

    /// <summary>Serializes a double-redacted JSON bundle constrained to <paramref name="maxBytes"/>.</summary>
    public static string ExportBundleJson(DiagnosticBundleRequest request, int maxBytes = DefaultMaxBundleBytes)
    {
        if (maxBytes < 512)
        {
            throw new ArgumentOutOfRangeException(nameof(maxBytes), "Bundle size cap must be at least 512 bytes.");
        }

        DiagnosticBundle bundle = MakeRedactedBundle(request);
        string json = JsonSerializer.Serialize(bundle, JsonOptions);
        if (Encoding.UTF8.GetByteCount(json) <= maxBytes)
        {
            return json;
        }

        // Trim oldest entries first so metadata and latest crash breadcrumb remain intact.
        var remaining = new List<string>(bundle.Entries);
        while (remaining.Count > 0 && Encoding.UTF8.GetByteCount(json) > maxBytes)
        {
            int removeCount = Math.Max(1, remaining.Count / 4);
            remaining.RemoveRange(0, Math.Min(removeCount, remaining.Count));
            bundle = bundle with
            {
                Metadata = bundle.Metadata with { EntryCount = remaining.Count },
                Entries = remaining,
            };
            json = JsonSerializer.Serialize(bundle, JsonOptions);
        }

        if (Encoding.UTF8.GetByteCount(json) > maxBytes && bundle.CrashBreadcrumb is not null)
        {
            CrashBreadcrumbSummary compact = bundle.CrashBreadcrumb with
            {
                Summary = DiagnosticRedactor.TruncateUtf8(bundle.CrashBreadcrumb.Summary, 160),
                CallStackLines = [],
                Truncated = true,
            };
            bundle = bundle with { CrashBreadcrumb = compact };
            json = JsonSerializer.Serialize(bundle, JsonOptions);
        }

        return json;
    }

    /// <summary>Returns UTF-8 encoded bytes for the double-redacted diagnostic bundle.</summary>
    public static byte[] ExportBundleBytes(DiagnosticBundleRequest request, int maxBytes = DefaultMaxBundleBytes) =>
        Encoding.UTF8.GetBytes(ExportBundleJson(request, maxBytes));

    /// <summary>Atomically writes the double-redacted diagnostic bundle JSON to <paramref name="filePath"/>.</summary>
    public static void WriteBundleToFile(
        string filePath,
        DiagnosticBundleRequest request,
        int maxBytes = DefaultMaxBundleBytes)
    {
        if (string.IsNullOrWhiteSpace(filePath))
        {
            throw new ArgumentException("Export file path must not be empty.", nameof(filePath));
        }

        string? directory = Path.GetDirectoryName(filePath);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        byte[] payload = ExportBundleBytes(request, maxBytes);
        string tempPath = filePath + ".tmp";
        File.WriteAllBytes(tempPath, payload);
        File.Move(tempPath, filePath, overwrite: true);
    }

    private static CrashBreadcrumbSummary RedactBreadcrumb(CrashBreadcrumbSummary breadcrumb)
    {
        var lines = new List<string>(breadcrumb.CallStackLines.Count);
        for (int i = 0; i < breadcrumb.CallStackLines.Count; i++)
        {
            string scrubbed = DiagnosticRedactor.TruncateUtf8(
                DiagnosticRedactor.DoubleRedact(breadcrumb.CallStackLines[i]),
                256);
            if (!string.IsNullOrWhiteSpace(scrubbed))
            {
                lines.Add(scrubbed);
            }
        }

        return new CrashBreadcrumbSummary(
            SchemaVersion: CurrentSchemaVersion,
            Timestamp: DiagnosticRedactor.DoubleRedact(breadcrumb.Timestamp),
            Source: DiagnosticRedactor.TruncateUtf8(DiagnosticRedactor.DoubleRedact(breadcrumb.Source), 128),
            Summary: DiagnosticRedactor.TruncateUtf8(DiagnosticRedactor.DoubleRedact(breadcrumb.Summary), 512),
            CallStackLines: lines,
            Truncated: breadcrumb.Truncated);
    }

    private static DiagnosticClientStatusSnapshot RedactClientStatus(DiagnosticClientStatusSnapshot status) =>
        status with
        {
            ConnectionState = DiagnosticRedactor.DoubleRedact(status.ConnectionState),
            ServerUrl = string.IsNullOrWhiteSpace(status.ServerUrl)
                ? null
                : AppUpdateRedaction.RedactUrl(DiagnosticRedactor.DoubleRedact(status.ServerUrl)),
            SelectedChannelId = string.IsNullOrWhiteSpace(status.SelectedChannelId)
                ? null
                : DiagnosticRedactor.DoubleRedact(status.SelectedChannelId),
            Identity = string.IsNullOrWhiteSpace(status.Identity)
                ? null
                : DiagnosticRedactor.DoubleRedact(status.Identity),
            TransmitMode = DiagnosticRedactor.DoubleRedact(status.TransmitMode),
            LoopbackMode = DiagnosticRedactor.DoubleRedact(status.LoopbackMode),
            StageLayoutMode = DiagnosticRedactor.DoubleRedact(status.StageLayoutMode),
            VoiceAiTier = DiagnosticRedactor.DoubleRedact(status.VoiceAiTier),
        };
}
