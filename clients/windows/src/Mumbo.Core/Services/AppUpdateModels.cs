using System.Globalization;
using System.Text.Json.Serialization;
using System.Text.RegularExpressions;

namespace Mumbo.Core.Services;

/// <summary>Canonical update channel aligned with <c>protocol/update-manifest.schema.json</c>.</summary>
[JsonConverter(typeof(JsonStringEnumConverter<UpdateChannel>))]
public enum UpdateChannel
{
    Stable = 0,
    Preview = 1,
}

/// <summary>Extension helpers for <see cref="UpdateChannel"/>.</summary>
public static class UpdateChannelExtensions
{
    public const string StableManifestUrl =
        "https://github.com/mumbo-org/mumbo/releases/latest/download/update-manifest.json";

    public const string PreviewManifestUrl =
        "https://github.com/mumbo-org/mumbo/releases/download/preview/update-manifest.json";

    public const string DefaultReleaseBaseUrl =
        "https://github.com/mumbo-org/mumbo/releases/download";

    public static string ToWireString(this UpdateChannel channel) => channel switch
    {
        UpdateChannel.Stable => "stable",
        UpdateChannel.Preview => "preview",
        _ => "stable",
    };

    public static Uri GetDefaultManifestUri(this UpdateChannel channel) =>
        new(channel == UpdateChannel.Preview ? PreviewManifestUrl : StableManifestUrl);

    public static bool TryParseWire(string? value, out UpdateChannel channel)
    {
        switch (value)
        {
            case "stable":
                channel = UpdateChannel.Stable;
                return true;
            case "preview":
                channel = UpdateChannel.Preview;
                return true;
            default:
                channel = UpdateChannel.Stable;
                return false;
        }
    }
}

/// <summary>Artifact installation strategy aligned with <c>protocol/update-manifest.schema.json</c>.</summary>
public enum UpdateInstallMode
{
    InAppReplace = 0,
    ApkPackageInstaller = 1,
    ExternalReleaseLink = 2,
    WebReload = 3,
}

/// <summary>Outcome of evaluating an update manifest against the current installation.</summary>
public enum UpdateCheckOutcome
{
    UpToDate = 0,
    UpdateAvailable = 1,
    ChannelMismatch = 2,
    BelowMinSupported = 3,
    NoArtifactForTarget = 4,
}

/// <summary>Lifecycle state machine for the Windows in-app update flow.</summary>
public enum UpdateStateKind
{
    Idle = 0,
    Checking = 1,
    UpToDate = 2,
    UpdateAvailable = 3,
    Downloading = 4,
    Verifying = 5,
    ReadyToInstall = 6,
    FallbackReady = 7,
    Error = 8,
}

/// <summary>Single platform/arch/format entry from <c>update-manifest.json</c>.</summary>
public sealed record UpdateArtifact(
    string Platform,
    string Arch,
    string Format,
    string InstallMode,
    string Url,
    IReadOnlyList<string> MirrorUrls,
    string? Filename,
    string? Sha256,
    long? SizeBytes,
    string? MinOsVersion)
{
    /// <summary>Ordered HTTPS download URLs (primary URL followed by unique mirrors).</summary>
    public IReadOnlyList<string> GetCandidateUrls()
    {
        if (MirrorUrls.Count == 0)
        {
            return [Url];
        }

        var list = new List<string>(1 + MirrorUrls.Count) { Url };
        for (int i = 0; i < MirrorUrls.Count; i++)
        {
            string mirror = MirrorUrls[i];
            if (!list.Contains(mirror, StringComparer.Ordinal))
            {
                list.Add(mirror);
            }
        }

        return list;
    }

    /// <summary>Returns the first 12 lowercase hex characters of the SHA-256 digest with ellipsis.</summary>
    public string? GetShortSha256() =>
        Sha256 is { Length: >= 12 } ? string.Concat(Sha256.AsSpan(0, 12), "…") : null;
}

/// <summary>Parsed and strictly validated <c>update-manifest.json</c> (schema v1).</summary>
public sealed record UpdateManifest(
    int SchemaVersion,
    UpdateChannel Channel,
    string Version,
    string Tag,
    DateTimeOffset GeneratedAt,
    string? MinSupportedVersion,
    string? ReleaseNotesUrl,
    string? ReleaseNotesMarkdown,
    IReadOnlyList<UpdateArtifact> Artifacts);

/// <summary>Evaluation result matching <c>mumbo-core::update::UpdateCheckResult</c>.</summary>
public sealed record UpdateCheckResult(
    UpdateCheckOutcome Outcome,
    string CurrentVersion,
    string LatestVersion,
    UpdateChannel Channel,
    bool BelowMinSupported,
    UpdateArtifact? SelectedArtifact,
    string? ReleaseNotesUrl,
    string? ReleaseNotesMarkdown);

/// <summary>Persisted user update preferences stored in <c>%LocalAppData%\Mumbo\update-settings.json</c>.</summary>
public sealed record AppUpdatePreferences(
    bool AutoCheckEnabled = true,
    UpdateChannel Channel = UpdateChannel.Stable,
    string CustomManifestUrl = "",
    string? SkippedVersion = null,
    DateTimeOffset? LastCheckedAtUtc = null)
{
    public static AppUpdatePreferences CreateDefault() => new();
}

/// <summary>Streaming artifact download progress snapshot.</summary>
public sealed record UpdateDownloadProgress(
    long BytesReceived,
    long TotalBytes)
{
    public double Fraction => TotalBytes > 0
        ? Math.Clamp((double)BytesReceived / TotalBytes, 0.0, 1.0)
        : 0.0;
}

/// <summary>Result of staging, verifying, and extracting a Windows update ZIP.</summary>
public sealed record StagedUpdateResult(
    bool IsFallbackReadOnly,
    string ArchivePath,
    string? ExtractedDirectory,
    string? FallbackDirectory,
    string VerifiedSha256);

/// <summary>Immutable state snapshot surfaced to the WinUI 3 About tab.</summary>
public sealed record AppUpdateState(
    UpdateStateKind Kind,
    string CurrentVersion,
    UpdateChannel ActiveChannel,
    UpdateManifest? Manifest = null,
    UpdateArtifact? Artifact = null,
    double DownloadProgress = 0.0,
    long BytesReceived = 0,
    long TotalBytes = 0,
    string? StagedArchivePath = null,
    string? StagedExtractDirectory = null,
    string? FallbackDownloadPath = null,
    string? VerifiedSha256 = null,
    bool IsMandatory = false,
    bool IsDeferredForActiveCall = false,
    string? ErrorCode = null,
    string? ErrorMessage = null,
    bool CanRetry = false,
    DateTimeOffset? LastCheckedAtUtc = null)
{
    public bool IsBusy => Kind is UpdateStateKind.Checking
        or UpdateStateKind.Downloading
        or UpdateStateKind.Verifying;

    public bool HasActionableUpdate => Kind is UpdateStateKind.UpdateAvailable
        or UpdateStateKind.Downloading
        or UpdateStateKind.Verifying
        or UpdateStateKind.ReadyToInstall
        or UpdateStateKind.FallbackReady;

    public static AppUpdateState Idle(
        string currentVersion,
        UpdateChannel channel,
        DateTimeOffset? lastCheckedAtUtc = null) =>
        new(
            Kind: UpdateStateKind.Idle,
            CurrentVersion: currentVersion,
            ActiveChannel: channel,
            LastCheckedAtUtc: lastCheckedAtUtc);
}

/// <summary>Structured error codes for the Windows update pipeline.</summary>
public enum AppUpdateErrorCode
{
    InvalidUrl = 1,
    RedirectDowngrade = 2,
    InvalidManifest = 3,
    InvalidVersion = 4,
    NetworkError = 5,
    SizeLimitExceeded = 6,
    SizeMismatch = 7,
    ChecksumInvalid = 8,
    ChecksumMismatch = 9,
    ZipSlipRejected = 10,
    SymlinkRejected = 11,
    DuplicateZipEntry = 12,
    MissingExecutable = 13,
    ActiveCallBlockingInstall = 14,
    StagingError = 15,
    NoArtifactForTarget = 16,
    InstallLaunchFailed = 17,
}

/// <summary>Exception thrown by update validation, transport, and staging operations.</summary>
public sealed class AppUpdateException : Exception
{
    public AppUpdateException(AppUpdateErrorCode code, string message, Exception? innerException = null)
        : base(AppUpdateRedaction.SanitizeMessage(message), innerException)
    {
        Code = code;
    }

    public AppUpdateErrorCode Code { get; }

    public string CodeName => Code switch
    {
        AppUpdateErrorCode.InvalidUrl => "invalid_url",
        AppUpdateErrorCode.RedirectDowngrade => "redirect_downgrade",
        AppUpdateErrorCode.InvalidManifest => "invalid_manifest",
        AppUpdateErrorCode.InvalidVersion => "invalid_version",
        AppUpdateErrorCode.NetworkError => "network_error",
        AppUpdateErrorCode.SizeLimitExceeded => "size_limit_exceeded",
        AppUpdateErrorCode.SizeMismatch => "size_mismatch",
        AppUpdateErrorCode.ChecksumInvalid => "checksum_invalid",
        AppUpdateErrorCode.ChecksumMismatch => "checksum_mismatch",
        AppUpdateErrorCode.ZipSlipRejected => "zip_slip_rejected",
        AppUpdateErrorCode.SymlinkRejected => "symlink_rejected",
        AppUpdateErrorCode.DuplicateZipEntry => "duplicate_zip_entry",
        AppUpdateErrorCode.MissingExecutable => "missing_executable",
        AppUpdateErrorCode.ActiveCallBlockingInstall => "active_call_blocking_install",
        AppUpdateErrorCode.StagingError => "staging_error",
        AppUpdateErrorCode.NoArtifactForTarget => "no_artifact_for_target",
        AppUpdateErrorCode.InstallLaunchFailed => "install_launch_failed",
        _ => "update_error",
    };
}

/// <summary>Redacts query strings, fragments, and embedded URL userinfo from UI/error messages.</summary>
public static partial class AppUpdateRedaction
{
    [GeneratedRegex(@"https?://[^\s'""<>]+", RegexOptions.IgnoreCase | RegexOptions.CultureInvariant)]
    private static partial Regex UrlTokenRegex();

    public static string RedactUrl(string? rawUrl)
    {
        if (string.IsNullOrWhiteSpace(rawUrl))
        {
            return string.Empty;
        }

        string trimmed = rawUrl.Trim();
        int cutIndex = trimmed.IndexOfAny(['?', '#']);
        string withoutQuery = cutIndex >= 0 ? trimmed[..cutIndex] : trimmed;

        int schemeEnd = withoutQuery.IndexOf("://", StringComparison.Ordinal);
        if (schemeEnd >= 0)
        {
            int authorityStart = schemeEnd + 3;
            int pathStart = withoutQuery.IndexOf('/', authorityStart);
            int authorityEnd = pathStart >= 0 ? pathStart : withoutQuery.Length;
            int atIndex = withoutQuery.IndexOf('@', authorityStart, authorityEnd - authorityStart);
            if (atIndex >= 0)
            {
                withoutQuery = string.Concat(
                    withoutQuery.AsSpan(0, authorityStart),
                    "***@",
                    withoutQuery.AsSpan(atIndex + 1));
            }
        }

        return withoutQuery;
    }

    public static string SanitizeMessage(string? message)
    {
        if (string.IsNullOrWhiteSpace(message))
        {
            return "Update operation failed.";
        }

        return UrlTokenRegex().Replace(message, static match => RedactUrl(match.Value));
    }
}

/// <summary>
/// Strict Semantic Version 2.0.0 parser and §11 comparator aligned 1:1 with
/// <c>core/crates/mumbo-core/src/update.rs</c>.
/// </summary>
public sealed partial class SemanticVersion : IComparable<SemanticVersion>, IEquatable<SemanticVersion>
{
    [GeneratedRegex(@"^(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)\.(0|[1-9][0-9]*)(?:-([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?(?:\+([0-9A-Za-z-]+(?:\.[0-9A-Za-z-]+)*))?\z", RegexOptions.CultureInvariant)]
    private static partial Regex SemVerRegex();

    private SemanticVersion(
        ulong major,
        ulong minor,
        ulong patch,
        IReadOnlyList<string> preRelease,
        string? buildMetadata)
    {
        Major = major;
        Minor = minor;
        Patch = patch;
        PreRelease = preRelease;
        BuildMetadata = buildMetadata;
    }

    public ulong Major { get; }

    public ulong Minor { get; }

    public ulong Patch { get; }

    public IReadOnlyList<string> PreRelease { get; }

    public string? BuildMetadata { get; }

    public bool IsPreRelease => PreRelease.Count > 0;

    public static bool TryParse(string? raw, out SemanticVersion? version)
    {
        version = null;
        if (string.IsNullOrEmpty(raw) || raw.Length < 5 || raw.Length > 64)
        {
            return false;
        }

        Match match = SemVerRegex().Match(raw);
        if (!match.Success)
        {
            return false;
        }

        if (!ulong.TryParse(match.Groups[1].Value, NumberStyles.None, CultureInfo.InvariantCulture, out ulong major)
            || !ulong.TryParse(match.Groups[2].Value, NumberStyles.None, CultureInfo.InvariantCulture, out ulong minor)
            || !ulong.TryParse(match.Groups[3].Value, NumberStyles.None, CultureInfo.InvariantCulture, out ulong patch))
        {
            return false;
        }

        string[] preRelease = [];
        if (match.Groups[4].Success)
        {
            string[] parts = match.Groups[4].Value.Split('.');
            for (int i = 0; i < parts.Length; i++)
            {
                string ident = parts[i];
                if (IsAllAsciiDigits(ident) && ident.Length > 1 && ident[0] == '0')
                {
                    return false;
                }
            }

            preRelease = parts;
        }

        string? build = match.Groups[5].Success ? match.Groups[5].Value : null;
        version = new SemanticVersion(major, minor, patch, preRelease, build);
        return true;
    }

    public static SemanticVersion Parse(string raw) =>
        TryParse(raw, out SemanticVersion? parsed) && parsed is not null
            ? parsed
            : throw new AppUpdateException(
                AppUpdateErrorCode.InvalidVersion,
                "Version must be valid SemVer 2.0.0 without leading 'v'.");

    public static int Compare(string lhs, string rhs) => Parse(lhs).CompareTo(Parse(rhs));

    public int CompareTo(SemanticVersion? other)
    {
        if (other is null)
        {
            return 1;
        }

        int cmp = Major.CompareTo(other.Major);
        if (cmp != 0)
        {
            return cmp;
        }

        cmp = Minor.CompareTo(other.Minor);
        if (cmp != 0)
        {
            return cmp;
        }

        cmp = Patch.CompareTo(other.Patch);
        if (cmp != 0)
        {
            return cmp;
        }

        return ComparePreRelease(PreRelease, other.PreRelease);
    }

    public bool Equals(SemanticVersion? other) => other is not null && CompareTo(other) == 0;

    public override bool Equals(object? obj) => obj is SemanticVersion other && Equals(other);

    public override int GetHashCode()
    {
        var hash = new HashCode();
        hash.Add(Major);
        hash.Add(Minor);
        hash.Add(Patch);
        for (int i = 0; i < PreRelease.Count; i++)
        {
            hash.Add(PreRelease[i], StringComparer.Ordinal);
        }

        return hash.ToHashCode();
    }

    public static bool operator <(SemanticVersion left, SemanticVersion right) => left.CompareTo(right) < 0;

    public static bool operator <=(SemanticVersion left, SemanticVersion right) => left.CompareTo(right) <= 0;

    public static bool operator >(SemanticVersion left, SemanticVersion right) => left.CompareTo(right) > 0;

    public static bool operator >=(SemanticVersion left, SemanticVersion right) => left.CompareTo(right) >= 0;

    public static bool operator ==(SemanticVersion? left, SemanticVersion? right) =>
        Equals(left, right);

    public static bool operator !=(SemanticVersion? left, SemanticVersion? right) =>
        !Equals(left, right);

    public override string ToString()
    {
        string core = string.Create(CultureInfo.InvariantCulture, $"{Major}.{Minor}.{Patch}");
        if (PreRelease.Count > 0)
        {
            core = $"{core}-{string.Join('.', PreRelease)}";
        }

        if (BuildMetadata is not null)
        {
            core = $"{core}+{BuildMetadata}";
        }

        return core;
    }

    private static bool IsAllAsciiDigits(string value)
    {
        if (value.Length == 0)
        {
            return false;
        }

        for (int i = 0; i < value.Length; i++)
        {
            if (value[i] is < '0' or > '9')
            {
                return false;
            }
        }

        return true;
    }

    private static int ComparePreRelease(IReadOnlyList<string> lhs, IReadOnlyList<string> rhs)
    {
        if (lhs.Count == 0 && rhs.Count == 0)
        {
            return 0;
        }

        if (lhs.Count == 0)
        {
            return 1;
        }

        if (rhs.Count == 0)
        {
            return -1;
        }

        int shared = Math.Min(lhs.Count, rhs.Count);
        for (int i = 0; i < shared; i++)
        {
            int cmp = ComparePreReleaseIdent(lhs[i], rhs[i]);
            if (cmp != 0)
            {
                return cmp;
            }
        }

        return lhs.Count.CompareTo(rhs.Count);
    }

    private static int ComparePreReleaseIdent(string lhs, string rhs)
    {
        bool lhsNum = IsAllAsciiDigits(lhs);
        bool rhsNum = IsAllAsciiDigits(rhs);
        if (lhsNum && rhsNum)
        {
            int lenCmp = lhs.Length.CompareTo(rhs.Length);
            return lenCmp != 0 ? lenCmp : string.CompareOrdinal(lhs, rhs);
        }

        if (lhsNum)
        {
            return -1;
        }

        if (rhsNum)
        {
            return 1;
        }

        return string.CompareOrdinal(lhs, rhs);
    }
}
