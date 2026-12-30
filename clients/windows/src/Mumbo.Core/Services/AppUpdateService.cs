using System.Globalization;
using System.IO.Compression;
using System.Net;
using System.Net.Http.Headers;
using System.Security.Authentication;
using System.Security.Cryptography;
using System.Text;
using System.Text.Json;
using System.Text.RegularExpressions;
using Mumbo.Core.Models;
using Mumbo.Core.VoiceAi;

namespace Mumbo.Core.Services;

/// <summary>
/// Strict offline validator aligned 1:1 with <c>protocol/update-manifest.schema.json</c>
/// and <c>core/crates/mumbo-core/src/update.rs</c>.
/// </summary>
public static partial class AppUpdateManifestValidator
{
    public const int ExpectedSchemaVersion = 1;
    public const long MaxManifestBytes = 1024L * 1024L; // 1 MiB
    public const long MaxArtifactBytes = 1024L * 1024L * 1024L; // 1 GiB
    public const int MaxArtifacts = 32;
    public const int MaxMirrorUrls = 16;
    public const int MaxReleaseNotesLength = 16_384;
    public const int MaxReleaseTagLength = 64;
    public const int MaxMinOsVersionLength = 32;
    public const int MaxFilenameLength = 128;

    private static readonly HashSet<string> RootAllowedProperties = new(StringComparer.Ordinal)
    {
        "schema_version",
        "channel",
        "version",
        "tag",
        "generated_at",
        "min_supported_version",
        "release_notes_url",
        "release_notes_markdown",
        "artifacts",
    };

    private static readonly string[] RootRequiredProperties =
    [
        "schema_version",
        "channel",
        "version",
        "tag",
        "generated_at",
        "artifacts",
    ];

    private static readonly HashSet<string> ArtifactAllowedProperties = new(StringComparer.Ordinal)
    {
        "platform",
        "arch",
        "format",
        "install_mode",
        "url",
        "mirror_urls",
        "filename",
        "sha256",
        "size_bytes",
        "min_os_version",
    };

    private static readonly string[] ArtifactRequiredProperties =
    [
        "platform",
        "arch",
        "format",
        "install_mode",
        "url",
    ];

    private static readonly HashSet<string> AllowedPlatforms = new(StringComparer.Ordinal)
    {
        "macos", "ios", "windows", "linux", "android", "web",
    };

    private static readonly HashSet<string> AllowedArches = new(StringComparer.Ordinal)
    {
        "universal", "arm64", "x64", "noarch",
    };

    private static readonly HashSet<string> AllowedFormats = new(StringComparer.Ordinal)
    {
        "dmg", "zip", "tar_gz", "apk", "app_store_link", "release_link", "web_bundle",
    };

    private static readonly HashSet<string> AllowedInstallModes = new(StringComparer.Ordinal)
    {
        "in_app_replace", "apk_package_installer", "external_release_link", "web_reload",
    };

    [GeneratedRegex(@"^[A-Za-z0-9][A-Za-z0-9._-]{0,127}\z", RegexOptions.CultureInvariant)]
    private static partial Regex SafeFilenameRegex();

    public static bool IsValidHttpsUrl(string? url)
    {
        if (string.IsNullOrEmpty(url))
        {
            return false;
        }

        for (int i = 0; i < url.Length; i++)
        {
            char c = url[i];
            if (char.IsWhiteSpace(c) || c <= 0x1F || c == 0x7F)
            {
                return false;
            }
        }

        return VoiceModelManifestValidator.IsValidHttpsMirrorUrl(url);
    }

    public static bool IsValidSha256Hex(string? hex) =>
        VoiceModelManifestValidator.IsValidSha256(hex);

    public static bool IsValidSafeFilename(string? filename)
    {
        if (string.IsNullOrEmpty(filename)
            || filename.Length > MaxFilenameLength
            || filename.Contains("..", StringComparison.Ordinal))
        {
            return false;
        }

        return SafeFilenameRegex().IsMatch(filename);
    }

    public static bool IsValidReleaseTag(string? tag)
    {
        if (string.IsNullOrEmpty(tag) || tag.Length > MaxReleaseTagLength)
        {
            return false;
        }

        for (int i = 0; i < tag.Length; i++)
        {
            char c = tag[i];
            if (char.IsWhiteSpace(c) || c <= 0x1F || c == 0x7F)
            {
                return false;
            }
        }

        return true;
    }

    public static UpdateManifest ParseAndValidate(string? json)
    {
        if (string.IsNullOrWhiteSpace(json))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "Update manifest JSON is empty.");
        }

        if (Encoding.UTF8.GetByteCount(json) > MaxManifestBytes)
        {
            throw new AppUpdateException(AppUpdateErrorCode.SizeLimitExceeded, "Update manifest exceeds the 1 MiB limit.");
        }

        JsonDocument doc;
        try
        {
            doc = JsonDocument.Parse(
                json,
                new JsonDocumentOptions
                {
                    AllowTrailingCommas = false,
                    CommentHandling = JsonCommentHandling.Disallow,
                });
        }
        catch (JsonException ex)
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "Update manifest is not valid JSON.", ex);
        }

        using (doc)
        {
            return ValidateRoot(doc.RootElement);
        }
    }

    public static UpdateCheckResult EvaluateUpdate(
        UpdateManifest manifest,
        string currentVersion,
        UpdateChannel channel,
        string platform = "windows",
        string arch = "x64")
    {
        ArgumentNullException.ThrowIfNull(manifest);

        SemanticVersion current = SemanticVersion.Parse(currentVersion);
        SemanticVersion latest = SemanticVersion.Parse(manifest.Version);
        bool belowMinSupported = manifest.MinSupportedVersion is not null
            && current < SemanticVersion.Parse(manifest.MinSupportedVersion);

        UpdateArtifact? candidate = SelectArtifact(manifest, platform, arch);
        UpdateCheckOutcome outcome;
        UpdateArtifact? selected = null;

        if (manifest.Channel != channel)
        {
            outcome = UpdateCheckOutcome.ChannelMismatch;
        }
        else if (belowMinSupported)
        {
            outcome = UpdateCheckOutcome.BelowMinSupported;
            selected = candidate;
        }
        else if (latest <= current)
        {
            outcome = UpdateCheckOutcome.UpToDate;
        }
        else if (candidate is not null)
        {
            outcome = UpdateCheckOutcome.UpdateAvailable;
            selected = candidate;
        }
        else
        {
            outcome = UpdateCheckOutcome.NoArtifactForTarget;
        }

        return new UpdateCheckResult(
            Outcome: outcome,
            CurrentVersion: currentVersion,
            LatestVersion: manifest.Version,
            Channel: manifest.Channel,
            BelowMinSupported: belowMinSupported,
            SelectedArtifact: selected,
            ReleaseNotesUrl: manifest.ReleaseNotesUrl,
            ReleaseNotesMarkdown: manifest.ReleaseNotesMarkdown);
    }

    public static UpdateArtifact? SelectArtifact(
        UpdateManifest manifest,
        string platform = "windows",
        string arch = "x64")
    {
        ArgumentNullException.ThrowIfNull(manifest);

        for (int i = 0; i < manifest.Artifacts.Count; i++)
        {
            UpdateArtifact entry = manifest.Artifacts[i];
            if (string.Equals(entry.Platform, platform, StringComparison.Ordinal)
                && string.Equals(entry.Arch, arch, StringComparison.Ordinal))
            {
                return entry;
            }
        }

        if (!string.Equals(arch, "universal", StringComparison.Ordinal))
        {
            for (int i = 0; i < manifest.Artifacts.Count; i++)
            {
                UpdateArtifact entry = manifest.Artifacts[i];
                if (string.Equals(entry.Platform, platform, StringComparison.Ordinal)
                    && string.Equals(entry.Arch, "universal", StringComparison.Ordinal))
                {
                    return entry;
                }
            }
        }

        if (!string.Equals(arch, "noarch", StringComparison.Ordinal))
        {
            for (int i = 0; i < manifest.Artifacts.Count; i++)
            {
                UpdateArtifact entry = manifest.Artifacts[i];
                if (string.Equals(entry.Platform, platform, StringComparison.Ordinal)
                    && string.Equals(entry.Arch, "noarch", StringComparison.Ordinal))
                {
                    return entry;
                }
            }
        }

        return null;
    }

    public static bool VerifySha256ConstantTime(string actualLowerHex, string expectedLowerHex)
    {
        if (!IsValidSha256Hex(actualLowerHex) || !IsValidSha256Hex(expectedLowerHex))
        {
            return false;
        }

        byte[] actualBytes = Encoding.ASCII.GetBytes(actualLowerHex);
        byte[] expectedBytes = Encoding.ASCII.GetBytes(expectedLowerHex);
        return CryptographicOperations.FixedTimeEquals(actualBytes, expectedBytes);
    }

    public static string ComputeSha256LowerHex(Stream stream)
    {
        ArgumentNullException.ThrowIfNull(stream);
        Span<byte> digest = stackalloc byte[32];
        SHA256.HashData(stream, digest);
        return Convert.ToHexString(digest).ToLowerInvariant();
    }

    public static async Task VerifyFileSizeAndSha256Async(
        string filePath,
        long expectedSizeBytes,
        string expectedSha256Hex,
        CancellationToken cancellationToken = default)
    {
        if (expectedSizeBytes < 1 || expectedSizeBytes > MaxArtifactBytes)
        {
            throw new AppUpdateException(AppUpdateErrorCode.SizeMismatch, "Expected artifact size must be between 1 byte and 1 GiB.");
        }

        if (!IsValidSha256Hex(expectedSha256Hex))
        {
            throw new AppUpdateException(AppUpdateErrorCode.ChecksumInvalid, "Expected SHA-256 digest must be 64 lowercase hexadecimal characters.");
        }

        var info = new FileInfo(filePath);
        if (!info.Exists)
        {
            throw new AppUpdateException(AppUpdateErrorCode.StagingError, "Downloaded update archive is missing.");
        }

        if (info.LinkTarget is not null || (info.Attributes & FileAttributes.ReparsePoint) != 0)
        {
            throw new AppUpdateException(AppUpdateErrorCode.SymlinkRejected, "Refusing to verify a symbolic link or reparse point.");
        }

        if (info.Length != expectedSizeBytes)
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.SizeMismatch,
                string.Create(CultureInfo.InvariantCulture, $"Downloaded archive size ({info.Length} bytes) does not match manifest ({expectedSizeBytes} bytes)."));
        }

        string actualHex;
        await using (var fs = new FileStream(
            filePath,
            FileMode.Open,
            FileAccess.Read,
            FileShare.Read,
            bufferSize: 81920,
            useAsync: true))
        {
            byte[] digest = await SHA256.HashDataAsync(fs, cancellationToken).ConfigureAwait(false);
            actualHex = Convert.ToHexString(digest).ToLowerInvariant();
        }

        if (!VerifySha256ConstantTime(actualHex, expectedSha256Hex))
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.ChecksumMismatch,
                "SHA-256 checksum verification failed. The downloaded archive was deleted.");
        }
    }

    private static UpdateManifest ValidateRoot(JsonElement root)
    {
        if (root.ValueKind != JsonValueKind.Object)
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "Update manifest root must be a JSON object.");
        }

        Dictionary<string, JsonElement> props = ReadStrictObject(
            root,
            RootAllowedProperties,
            RootRequiredProperties,
            "manifest");

        if (!TryGetStrictInt64(props["schema_version"], out long schemaVersion) || schemaVersion != ExpectedSchemaVersion)
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "schema_version must be integer 1.");
        }

        string? rawChannel = GetStringOrThrow(props["channel"], "channel");
        if (!UpdateChannelExtensions.TryParseWire(rawChannel, out UpdateChannel channel))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "channel must be 'stable' or 'preview'.");
        }

        string version = GetStringOrThrow(props["version"], "version");
        _ = SemanticVersion.Parse(version);

        string tag = GetStringOrThrow(props["tag"], "tag");
        if (!IsValidReleaseTag(tag))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "tag must be 1..64 characters without whitespace or control characters.");
        }

        string generatedAtRaw = GetStringOrThrow(props["generated_at"], "generated_at");
        if (!VoiceModelManifestValidator.IsValidRfc3339DateTime(generatedAtRaw, out DateTimeOffset generatedAt))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "generated_at must be a valid RFC 3339 timestamp.");
        }

        string? minSupported = null;
        if (props.TryGetValue("min_supported_version", out JsonElement minEl))
        {
            minSupported = GetStringOrThrow(minEl, "min_supported_version");
            _ = SemanticVersion.Parse(minSupported);
        }

        string? releaseNotesUrl = null;
        if (props.TryGetValue("release_notes_url", out JsonElement notesUrlEl))
        {
            releaseNotesUrl = GetStringOrThrow(notesUrlEl, "release_notes_url");
            if (!IsValidHttpsUrl(releaseNotesUrl))
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.InvalidUrl,
                    "release_notes_url must use HTTPS without embedded userinfo or whitespace.");
            }
        }

        string? releaseNotesMarkdown = null;
        if (props.TryGetValue("release_notes_markdown", out JsonElement notesMdEl))
        {
            releaseNotesMarkdown = GetStringOrThrow(notesMdEl, "release_notes_markdown");
            if (releaseNotesMarkdown.Length > MaxReleaseNotesLength)
            {
                throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "release_notes_markdown exceeds 16384 characters.");
            }
        }

        JsonElement artifactsEl = props["artifacts"];
        if (artifactsEl.ValueKind != JsonValueKind.Array)
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "artifacts must be an array.");
        }

        int count = artifactsEl.GetArrayLength();
        if (count < 1 || count > MaxArtifacts)
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "artifacts must contain between 1 and 32 entries.");
        }

        var artifacts = new List<UpdateArtifact>(count);
        var seenTuples = new HashSet<(string Platform, string Arch, string Format)>();
        int index = 0;
        foreach (JsonElement item in artifactsEl.EnumerateArray())
        {
            UpdateArtifact artifact = ValidateArtifact(item, index);
            if (!seenTuples.Add((artifact.Platform, artifact.Arch, artifact.Format)))
            {
                throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, "Duplicate (platform, arch, format) entry in artifacts.");
            }

            artifacts.Add(artifact);
            index++;
        }

        return new UpdateManifest(
            SchemaVersion: (int)schemaVersion,
            Channel: channel,
            Version: version,
            Tag: tag,
            GeneratedAt: generatedAt,
            MinSupportedVersion: minSupported,
            ReleaseNotesUrl: releaseNotesUrl,
            ReleaseNotesMarkdown: releaseNotesMarkdown,
            Artifacts: artifacts);
    }

    private static UpdateArtifact ValidateArtifact(JsonElement element, int index)
    {
        if (element.ValueKind != JsonValueKind.Object)
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"artifacts[{index}] must be a JSON object.");
        }

        Dictionary<string, JsonElement> props = ReadStrictObject(
            element,
            ArtifactAllowedProperties,
            ArtifactRequiredProperties,
            $"artifacts[{index}]");

        string platform = GetStringOrThrow(props["platform"], $"artifacts[{index}].platform");
        if (!AllowedPlatforms.Contains(platform))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"Unsupported platform '{platform}'.");
        }

        string arch = GetStringOrThrow(props["arch"], $"artifacts[{index}].arch");
        if (!AllowedArches.Contains(arch))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"Unsupported arch '{arch}'.");
        }

        string format = GetStringOrThrow(props["format"], $"artifacts[{index}].format");
        if (!AllowedFormats.Contains(format))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"Unsupported format '{format}'.");
        }

        string installMode = GetStringOrThrow(props["install_mode"], $"artifacts[{index}].install_mode");
        if (!AllowedInstallModes.Contains(installMode))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"Unsupported install_mode '{installMode}'.");
        }

        string url = GetStringOrThrow(props["url"], $"artifacts[{index}].url");
        if (!IsValidHttpsUrl(url))
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.InvalidUrl,
                $"artifacts[{index}].url must use HTTPS without embedded userinfo or whitespace.");
        }

        var mirrors = new List<string>();
        if (props.TryGetValue("mirror_urls", out JsonElement mirrorsEl))
        {
            if (mirrorsEl.ValueKind != JsonValueKind.Array)
            {
                throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"artifacts[{index}].mirror_urls must be an array.");
            }

            if (mirrorsEl.GetArrayLength() > MaxMirrorUrls)
            {
                throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"artifacts[{index}].mirror_urls must not exceed 16 entries.");
            }

            var seenMirrors = new HashSet<string>(StringComparer.Ordinal);
            foreach (JsonElement mirrorEl in mirrorsEl.EnumerateArray())
            {
                string mirrorUrl = GetStringOrThrow(mirrorEl, $"artifacts[{index}].mirror_urls");
                if (!IsValidHttpsUrl(mirrorUrl))
                {
                    throw new AppUpdateException(
                        AppUpdateErrorCode.InvalidUrl,
                        $"Mirror URL '{AppUpdateRedaction.RedactUrl(mirrorUrl)}' must use HTTPS without userinfo or whitespace.");
                }

                if (!seenMirrors.Add(mirrorUrl))
                {
                    throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"Duplicate mirror URL in artifacts[{index}].");
                }

                mirrors.Add(mirrorUrl);
            }
        }

        string? minOsVersion = null;
        if (props.TryGetValue("min_os_version", out JsonElement minOsEl))
        {
            minOsVersion = GetStringOrThrow(minOsEl, $"artifacts[{index}].min_os_version");
            if (minOsVersion.Length == 0 || minOsVersion.Length > MaxMinOsVersionLength)
            {
                throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"artifacts[{index}].min_os_version must be 1..32 characters.");
            }
        }

        bool hasFilename = props.TryGetValue("filename", out JsonElement filenameEl);
        bool hasSha256 = props.TryGetValue("sha256", out JsonElement shaEl);
        bool hasSize = props.TryGetValue("size_bytes", out JsonElement sizeEl);

        if (string.Equals(installMode, "external_release_link", StringComparison.Ordinal))
        {
            if (hasFilename || hasSha256 || hasSize)
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.InvalidManifest,
                    "external_release_link artifacts must omit filename, sha256, and size_bytes.");
            }

            return new UpdateArtifact(platform, arch, format, installMode, url, mirrors, null, null, null, minOsVersion);
        }

        if (!hasFilename)
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"artifacts[{index}] requires filename.");
        }

        string filename = GetStringOrThrow(filenameEl, $"artifacts[{index}].filename");
        if (!IsValidSafeFilename(filename))
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"artifacts[{index}].filename is not a safe basename.");
        }

        if (!hasSha256)
        {
            throw new AppUpdateException(AppUpdateErrorCode.ChecksumInvalid, $"artifacts[{index}] requires sha256.");
        }

        string sha256 = GetStringOrThrow(shaEl, $"artifacts[{index}].sha256");
        if (!IsValidSha256Hex(sha256))
        {
            throw new AppUpdateException(AppUpdateErrorCode.ChecksumInvalid, $"artifacts[{index}].sha256 must be 64 lowercase hexadecimal characters.");
        }

        if (!hasSize)
        {
            throw new AppUpdateException(AppUpdateErrorCode.SizeMismatch, $"artifacts[{index}] requires size_bytes.");
        }

        if (!TryGetStrictInt64(sizeEl, out long sizeBytes) || sizeBytes < 1 || sizeBytes > MaxArtifactBytes)
        {
            throw new AppUpdateException(AppUpdateErrorCode.SizeMismatch, $"artifacts[{index}].size_bytes must be between 1 and 1073741824 bytes.");
        }

        return new UpdateArtifact(platform, arch, format, installMode, url, mirrors, filename, sha256, sizeBytes, minOsVersion);
    }

    private static Dictionary<string, JsonElement> ReadStrictObject(
        JsonElement obj,
        HashSet<string> allowedProperties,
        string[] requiredProperties,
        string label)
    {
        var map = new Dictionary<string, JsonElement>(StringComparer.Ordinal);
        foreach (JsonProperty prop in obj.EnumerateObject())
        {
            if (!map.TryAdd(prop.Name, prop.Value))
            {
                throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"Duplicate property '{prop.Name}' in {label}.");
            }

            if (!allowedProperties.Contains(prop.Name))
            {
                throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"Unexpected property '{prop.Name}' in {label}.");
            }
        }

        for (int i = 0; i < requiredProperties.Length; i++)
        {
            string req = requiredProperties[i];
            if (!map.ContainsKey(req))
            {
                throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"Missing required property '{req}' in {label}.");
            }
        }

        return map;
    }

    private static string GetStringOrThrow(JsonElement element, string fieldName)
    {
        if (element.ValueKind != JsonValueKind.String)
        {
            throw new AppUpdateException(AppUpdateErrorCode.InvalidManifest, $"{fieldName} must be a string.");
        }

        return element.GetString() ?? string.Empty;
    }

    private static bool TryGetStrictInt64(JsonElement element, out long value)
    {
        value = 0;
        if (element.ValueKind != JsonValueKind.Number)
        {
            return false;
        }

        return element.TryGetInt64(out value);
    }
}

/// <summary>
/// Validates and safely extracts portable ZIP update archives, rejecting zip-slip traversal,
/// rooted/drive-letter paths, symlinks/reparse points, duplicate conflicting entries, and zip bombs.
/// </summary>
public static class ZipArchiveSafetyValidator
{
    public const string ExpectedExecutableName = "Mumbo.Windows.exe";
    public const int MaxEntries = 20_000;
    public const long MaxTotalUncompressedBytes = 2L * 1024L * 1024L * 1024L; // 2 GiB

    private const uint PosixFileTypeMask = 0xF000;
    private const uint PosixSymlinkMode = 0xA000;
    private const uint WindowsReparsePointFlag = 0x0400;

    /// <summary>
    /// Validates every entry in <paramref name="archive"/> before extraction and returns the normalized
    /// destination path mapping.
    /// </summary>
    public static IReadOnlyList<(ZipArchiveEntry Entry, string RelativePath, bool IsDirectory)> ValidateEntries(
        ZipArchive archive,
        string destinationDirectory,
        bool requireMainExecutable = true)
    {
        ArgumentNullException.ThrowIfNull(archive);
        if (string.IsNullOrWhiteSpace(destinationDirectory))
        {
            throw new AppUpdateException(AppUpdateErrorCode.StagingError, "Staging directory path is empty.");
        }

        if (archive.Entries.Count > MaxEntries)
        {
            throw new AppUpdateException(AppUpdateErrorCode.SizeLimitExceeded, "Update archive contains too many entries.");
        }

        string rootFull = EnsureTrailingSeparator(Path.GetFullPath(destinationDirectory));
        var seenPaths = new HashSet<string>(StringComparer.OrdinalIgnoreCase);
        var plan = new List<(ZipArchiveEntry Entry, string RelativePath, bool IsDirectory)>(archive.Entries.Count);
        long totalDeclaredBytes = 0;
        bool foundExecutable = false;

        foreach (ZipArchiveEntry entry in archive.Entries)
        {
            if (IsSymlinkOrReparsePoint(entry))
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.SymlinkRejected,
                    $"Update archive contains a forbidden symbolic link or reparse point entry: '{entry.FullName}'.");
            }

            string rawName = entry.FullName;
            if (string.IsNullOrEmpty(rawName) || rawName.Contains('\0'))
            {
                throw new AppUpdateException(AppUpdateErrorCode.ZipSlipRejected, "Update archive contains an invalid entry name.");
            }

            for (int i = 0; i < rawName.Length; i++)
            {
                char c = rawName[i];
                if (c <= 0x1F || c == 0x7F)
                {
                    throw new AppUpdateException(AppUpdateErrorCode.ZipSlipRejected, "Update archive entry contains control characters.");
                }
            }

            // Reject rooted paths, UNC paths, and drive-letter prefixes regardless of host OS.
            if (rawName.StartsWith('/') || rawName.StartsWith('\\') || HasDriveLetterPrefix(rawName))
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.ZipSlipRejected,
                    $"Update archive entry uses a rooted or drive-qualified path: '{rawName}'.");
            }

            string normalized = rawName.Replace('\\', '/');
            bool isDirectory = normalized.EndsWith('/');
            string trimmed = normalized.TrimEnd('/');
            if (string.IsNullOrEmpty(trimmed))
            {
                continue;
            }

            string[] segments = trimmed.Split('/');
            for (int i = 0; i < segments.Length; i++)
            {
                string seg = segments[i];
                if (string.IsNullOrEmpty(seg) || seg == "." || seg == "..")
                {
                    throw new AppUpdateException(
                        AppUpdateErrorCode.ZipSlipRejected,
                        $"Update archive entry attempts path traversal: '{rawName}'.");
                }
            }

            string relativeOsPath = string.Join(Path.DirectorySeparatorChar, segments);
            string resolvedFull = Path.GetFullPath(Path.Combine(rootFull, relativeOsPath));
            if (!resolvedFull.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase))
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.ZipSlipRejected,
                    $"Update archive entry escapes the staging directory: '{rawName}'.");
            }

            if (!seenPaths.Add(trimmed))
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.DuplicateZipEntry,
                    $"Update archive contains duplicate conflicting entry: '{rawName}'.");
            }

            if (!isDirectory)
            {
                if (entry.Length < 0 || totalDeclaredBytes > MaxTotalUncompressedBytes - entry.Length)
                {
                    throw new AppUpdateException(
                        AppUpdateErrorCode.SizeLimitExceeded,
                        "Update archive exceeds the maximum uncompressed size limit.");
                }

                totalDeclaredBytes += entry.Length;

                if (segments.Length == 1
                    && string.Equals(segments[0], ExpectedExecutableName, StringComparison.OrdinalIgnoreCase))
                {
                    foundExecutable = true;
                }
            }

            plan.Add((entry, relativeOsPath, isDirectory));
        }

        if (requireMainExecutable && !foundExecutable)
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.MissingExecutable,
                $"Update archive does not contain {ExpectedExecutableName} at the archive root.");
        }

        return plan;
    }

    /// <summary>
    /// Validates and extracts <paramref name="zipPath"/> into a clean <paramref name="destinationDirectory"/>.
    /// Deletes the extracted directory on any failure.
    /// </summary>
    public static void ExtractSafely(
        string zipPath,
        string destinationDirectory,
        bool requireMainExecutable = true,
        CancellationToken cancellationToken = default)
    {
        if (Directory.Exists(destinationDirectory))
        {
            Directory.Delete(destinationDirectory, recursive: true);
        }

        Directory.CreateDirectory(destinationDirectory);
        string rootFull = EnsureTrailingSeparator(Path.GetFullPath(destinationDirectory));

        try
        {
            using ZipArchive archive = ZipFile.OpenRead(zipPath);
            IReadOnlyList<(ZipArchiveEntry Entry, string RelativePath, bool IsDirectory)> plan =
                ValidateEntries(archive, destinationDirectory, requireMainExecutable);

            long totalWritten = 0;
            byte[] buffer = new byte[81920];
            for (int i = 0; i < plan.Count; i++)
            {
                cancellationToken.ThrowIfCancellationRequested();
                (ZipArchiveEntry entry, string relativePath, bool isDirectory) = plan[i];
                string targetPath = Path.GetFullPath(Path.Combine(rootFull, relativePath));
                if (!targetPath.StartsWith(rootFull, StringComparison.OrdinalIgnoreCase))
                {
                    throw new AppUpdateException(AppUpdateErrorCode.ZipSlipRejected, "Resolved target path escaped staging directory.");
                }

                if (isDirectory)
                {
                    Directory.CreateDirectory(targetPath);
                    continue;
                }

                string? parentDir = Path.GetDirectoryName(targetPath);
                if (!string.IsNullOrEmpty(parentDir))
                {
                    Directory.CreateDirectory(parentDir);
                }

                using Stream input = entry.Open();
                using var output = new FileStream(targetPath, FileMode.CreateNew, FileAccess.Write, FileShare.None);
                int read;
                while ((read = input.Read(buffer, 0, buffer.Length)) > 0)
                {
                    cancellationToken.ThrowIfCancellationRequested();
                    if (totalWritten > MaxTotalUncompressedBytes - read)
                    {
                        throw new AppUpdateException(AppUpdateErrorCode.SizeLimitExceeded, "Extracted archive exceeded maximum uncompressed size.");
                    }

                    output.Write(buffer, 0, read);
                    totalWritten += read;
                }
            }

            if (requireMainExecutable)
            {
                string exePath = Path.Combine(destinationDirectory, ExpectedExecutableName);
                if (!File.Exists(exePath))
                {
                    throw new AppUpdateException(
                        AppUpdateErrorCode.MissingExecutable,
                        $"Extracted update is missing {ExpectedExecutableName}.");
                }
            }
        }
        catch
        {
            try
            {
                if (Directory.Exists(destinationDirectory))
                {
                    Directory.Delete(destinationDirectory, recursive: true);
                }
            }
            catch
            {
                // Best-effort cleanup of incomplete staging output.
            }

            throw;
        }
    }

    private static bool IsSymlinkOrReparsePoint(ZipArchiveEntry entry)
    {
        uint externalAttrs = unchecked((uint)entry.ExternalAttributes);
        uint posixMode = (externalAttrs >> 16) & PosixFileTypeMask;
        if (posixMode == PosixSymlinkMode)
        {
            return true;
        }

        uint dosAttrs = externalAttrs & 0xFFFF;
        return (dosAttrs & WindowsReparsePointFlag) != 0;
    }

    private static bool HasDriveLetterPrefix(string path) =>
        path.Length >= 2 && char.IsAsciiLetter(path[0]) && path[1] == ':';

    private static string EnsureTrailingSeparator(string path) =>
        path.EndsWith(Path.DirectorySeparatorChar) || path.EndsWith(Path.AltDirectorySeparatorChar)
            ? path
            : path + Path.DirectorySeparatorChar;
}

/// <summary>
/// HTTPS-only <see cref="IAppUpdateTransport"/> enforcing TLS 1.2+, manual redirect checks
/// (blocking HTTPS-to-HTTP downgrades and userinfo redirects), and strict byte caps.
/// </summary>
public sealed class HttpAppUpdateTransport : IAppUpdateTransport, IDisposable
{
    public const int MaxRedirects = 5;

    private readonly HttpClient _httpClient;
    private readonly bool _ownsClient;

    public HttpAppUpdateTransport(HttpMessageHandler? innerHandler = null, TimeSpan? timeout = null)
    {
        if (innerHandler is not null)
        {
            _httpClient = new HttpClient(innerHandler, disposeHandler: false);
            _ownsClient = true;
        }
        else
        {
            var handler = new SocketsHttpHandler
            {
                AllowAutoRedirect = false,
                AutomaticDecompression = DecompressionMethods.None,
                SslOptions =
                {
                    EnabledSslProtocols = SslProtocols.Tls12 | SslProtocols.Tls13,
                },
            };
            _httpClient = new HttpClient(handler, disposeHandler: true);
            _ownsClient = true;
        }

        _httpClient.Timeout = timeout ?? TimeSpan.FromMinutes(5);
        _httpClient.DefaultRequestHeaders.UserAgent.Add(new ProductInfoHeaderValue("Mumbo", "0.1.0"));
    }

    public async Task<string> FetchManifestAsync(
        Uri manifestUri,
        long maxBytes,
        CancellationToken cancellationToken = default)
    {
        EnsureValidHttpsUri(manifestUri, "Manifest URL");
        using HttpResponseMessage response = await SendWithSafeRedirectsAsync(manifestUri, cancellationToken)
            .ConfigureAwait(false);

        if (!response.IsSuccessStatusCode)
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.NetworkError,
                string.Create(CultureInfo.InvariantCulture, $"Manifest request failed with HTTP {(int)response.StatusCode}."));
        }

        if (response.Content.Headers.ContentLength is long contentLength && contentLength > maxBytes)
        {
            throw new AppUpdateException(AppUpdateErrorCode.SizeLimitExceeded, "Manifest response exceeds allowed size limit.");
        }

        await using Stream stream = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
        using var memory = new MemoryStream();
        byte[] buffer = new byte[16_384];
        int read;
        while ((read = await stream.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
        {
            if (memory.Length + read > maxBytes)
            {
                throw new AppUpdateException(AppUpdateErrorCode.SizeLimitExceeded, "Manifest response exceeds allowed size limit.");
            }

            memory.Write(buffer, 0, read);
        }

        return Encoding.UTF8.GetString(memory.ToArray());
    }

    public async Task DownloadArtifactAsync(
        Uri artifactUri,
        string destinationPath,
        long expectedSizeBytes,
        IProgress<UpdateDownloadProgress>? progress = null,
        CancellationToken cancellationToken = default)
    {
        EnsureValidHttpsUri(artifactUri, "Artifact URL");
        if (expectedSizeBytes < 1 || expectedSizeBytes > AppUpdateManifestValidator.MaxArtifactBytes)
        {
            throw new AppUpdateException(AppUpdateErrorCode.SizeMismatch, "Artifact expected size is outside allowed bounds.");
        }

        string? directory = Path.GetDirectoryName(destinationPath);
        if (!string.IsNullOrEmpty(directory))
        {
            Directory.CreateDirectory(directory);
        }

        try
        {
            using HttpResponseMessage response = await SendWithSafeRedirectsAsync(artifactUri, cancellationToken)
                .ConfigureAwait(false);

            if (!response.IsSuccessStatusCode)
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.NetworkError,
                    string.Create(CultureInfo.InvariantCulture, $"Download failed with HTTP {(int)response.StatusCode}."));
            }

            if (response.Content.Headers.ContentLength is long contentLength && contentLength > expectedSizeBytes)
            {
                throw new AppUpdateException(AppUpdateErrorCode.SizeMismatch, "Server response exceeds expected manifest artifact size.");
            }

            await using Stream input = await response.Content.ReadAsStreamAsync(cancellationToken).ConfigureAwait(false);
            await using var output = new FileStream(
                destinationPath,
                FileMode.Create,
                FileAccess.Write,
                FileShare.None,
                bufferSize: 81920,
                useAsync: true);

            byte[] buffer = new byte[81920];
            long received = 0;
            int read;
            while ((read = await input.ReadAsync(buffer, cancellationToken).ConfigureAwait(false)) > 0)
            {
                if (received + read > expectedSizeBytes)
                {
                    throw new AppUpdateException(AppUpdateErrorCode.SizeMismatch, "Downloaded bytes exceeded expected manifest artifact size.");
                }

                await output.WriteAsync(buffer.AsMemory(0, read), cancellationToken).ConfigureAwait(false);
                received += read;
                progress?.Report(new UpdateDownloadProgress(received, expectedSizeBytes));
            }
        }
        catch
        {
            TryDeleteFile(destinationPath);
            throw;
        }
    }

    public void Dispose()
    {
        if (_ownsClient)
        {
            _httpClient.Dispose();
        }
    }

    private async Task<HttpResponseMessage> SendWithSafeRedirectsAsync(
        Uri initialUri,
        CancellationToken cancellationToken)
    {
        Uri currentUri = initialUri;
        for (int hop = 0; hop <= MaxRedirects; hop++)
        {
            EnsureValidHttpsUri(currentUri, "Request URL");
            using var request = new HttpRequestMessage(HttpMethod.Get, currentUri);
            HttpResponseMessage response = await _httpClient
                .SendAsync(request, HttpCompletionOption.ResponseHeadersRead, cancellationToken)
                .ConfigureAwait(false);

            if (!IsRedirectStatus(response.StatusCode))
            {
                return response;
            }

            Uri? location = response.Headers.Location;
            response.Dispose();

            if (location is null)
            {
                throw new AppUpdateException(AppUpdateErrorCode.NetworkError, "Redirect response is missing Location header.");
            }

            Uri nextUri = location.IsAbsoluteUri ? location : new Uri(currentUri, location);
            if (!string.Equals(nextUri.Scheme, Uri.UriSchemeHttps, StringComparison.OrdinalIgnoreCase))
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.RedirectDowngrade,
                    $"Blocked insecure redirect from HTTPS to '{AppUpdateRedaction.RedactUrl(nextUri.ToString())}'.");
            }

            if (!AppUpdateManifestValidator.IsValidHttpsUrl(nextUri.AbsoluteUri))
            {
                throw new AppUpdateException(
                    AppUpdateErrorCode.RedirectDowngrade,
                    "Blocked redirect to an invalid HTTPS URL or URL containing embedded credentials.");
            }

            currentUri = nextUri;
        }

        throw new AppUpdateException(AppUpdateErrorCode.NetworkError, "Too many HTTP redirects while fetching update.");
    }

    private static bool IsRedirectStatus(HttpStatusCode statusCode) =>
        statusCode is HttpStatusCode.MovedPermanently
            or HttpStatusCode.Found
            or HttpStatusCode.SeeOther
            or HttpStatusCode.TemporaryRedirect
            or HttpStatusCode.PermanentRedirect;

    private static void EnsureValidHttpsUri(Uri uri, string label)
    {
        if (uri is null || !uri.IsAbsoluteUri || !AppUpdateManifestValidator.IsValidHttpsUrl(uri.AbsoluteUri))
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.InvalidUrl,
                $"{label} must use HTTPS without embedded userinfo or whitespace.");
        }
    }

    private static void TryDeleteFile(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch
        {
            // Best-effort cleanup of partial downloads.
        }
    }
}

/// <summary>
/// Cross-platform testable Windows in-app update service implementing manifest validation,
/// SemVer comparison, channel/mirror resolution, mirror failover, SHA-256 verification,
/// staged installation, read-only fallback, and active-call deferral.
/// </summary>
public sealed class AppUpdateService : IAppUpdateService
{
    public const string TargetPlatform = "windows";
    public const string TargetArch = "x64";

    public static readonly TimeSpan DefaultAutoCheckInterval = TimeSpan.FromHours(4);

    private readonly IAppUpdatePreferenceStore _preferenceStore;
    private readonly IAppUpdateTransport _transport;
    private readonly IAppUpdateInstaller _installer;
    private readonly Func<DateTimeOffset> _nowProvider;
    private readonly Func<int> _currentProcessIdProvider;
    private readonly TimeSpan _autoCheckInterval;
    private readonly object _gate = new();

    private AppUpdatePreferences _preferences;
    private AppUpdateState _state;
    private CancellationTokenSource? _activeCts;

    public AppUpdateService(
        IAppUpdatePreferenceStore preferenceStore,
        IAppUpdateTransport transport,
        IAppUpdateInstaller installer,
        string currentVersion,
        Func<DateTimeOffset>? nowProvider = null,
        Func<int>? currentProcessIdProvider = null,
        TimeSpan? autoCheckInterval = null)
    {
        _preferenceStore = preferenceStore ?? throw new ArgumentNullException(nameof(preferenceStore));
        _transport = transport ?? throw new ArgumentNullException(nameof(transport));
        _installer = installer ?? throw new ArgumentNullException(nameof(installer));
        _nowProvider = nowProvider ?? (() => DateTimeOffset.UtcNow);
        _currentProcessIdProvider = currentProcessIdProvider ?? (() => Environment.ProcessId);

        if (autoCheckInterval is { } interval)
        {
            if (interval <= TimeSpan.Zero)
            {
                throw new ArgumentOutOfRangeException(nameof(autoCheckInterval), "Auto-check interval must be positive.");
            }

            _autoCheckInterval = interval;
        }
        else
        {
            _autoCheckInterval = DefaultAutoCheckInterval;
        }

        CurrentVersion = NormalizeAppVersion(currentVersion);
        _preferences = _preferenceStore.Load();
        _state = AppUpdateState.Idle(CurrentVersion, _preferences.Channel, _preferences.LastCheckedAtUtc);
    }

    public TimeSpan AutoCheckInterval => _autoCheckInterval;

    public event EventHandler<AppUpdateState>? StateChanged;

    public AppUpdateState State
    {
        get
        {
            lock (_gate)
            {
                return _state;
            }
        }
    }

    public AppUpdatePreferences Preferences
    {
        get
        {
            lock (_gate)
            {
                return _preferences;
            }
        }
    }

    public string CurrentVersion { get; }

    /// <summary>
    /// Resolves the running client version from <c>AssemblyInformationalVersionAttribute</c>
    /// (stripping leading <c>v</c>/<c>V</c> and <c>+build</c> metadata), falling back to
    /// <paramref name="assemblyVersion"/> (<c>Major.Minor.Build</c>), and safely defaulting
    /// to <c>"0.1.0"</c> when missing or non-SemVer.
    /// </summary>
    public static string ResolveAppVersion(string? informationalVersion, Version? assemblyVersion)
    {
        if (TryNormalizeSemVer(informationalVersion, out string normalizedInfo))
        {
            return normalizedInfo;
        }

        if (assemblyVersion is not null)
        {
            int minor = Math.Max(0, assemblyVersion.Minor);
            int build = Math.Max(0, assemblyVersion.Build);
            string fromAssembly = string.Create(CultureInfo.InvariantCulture, $"{assemblyVersion.Major}.{minor}.{build}");
            if (SemanticVersion.TryParse(fromAssembly, out _))
            {
                return fromAssembly;
            }
        }

        return "0.1.0";
    }

    /// <summary>
    /// Returns <see langword="true"/> when an update state should interrupt/prompt the user:
    /// non-mandatory updates stay silent during active voice calls, whereas mandatory
    /// (<c>min_supported_version</c>) hotfixes surface immediately even mid-call.
    /// </summary>
    public static bool ShouldPresentUpdatePrompt(AppUpdateState state, bool isVoiceActive)
    {
        ArgumentNullException.ThrowIfNull(state);
        if (state.Manifest is null)
        {
            return false;
        }

        if (state.Kind is not (UpdateStateKind.UpdateAvailable or UpdateStateKind.ReadyToInstall or UpdateStateKind.FallbackReady))
        {
            return false;
        }

        return state.IsMandatory || !isVoiceActive;
    }

    /// <summary>Returns <see langword="true"/> for Connecting, Connected, and Reconnecting voice states.</summary>
    public static bool IsVoiceCallActive(VoiceConnectionState voiceState) =>
        voiceState is VoiceConnectionState.Connecting
            or VoiceConnectionState.Connected
            or VoiceConnectionState.Reconnecting;

    /// <summary>Formats byte counts concisely using invariant decimal units.</summary>
    public static string FormatByteCount(long bytes)
    {
        if (bytes < 0)
        {
            bytes = 0;
        }

        if (bytes < 1024)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{bytes} B");
        }

        double kb = bytes / 1024.0;
        if (kb < 1024.0)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{kb:F1} KB");
        }

        double mb = kb / 1024.0;
        if (mb < 1024.0)
        {
            return string.Create(CultureInfo.InvariantCulture, $"{mb:F1} MB");
        }

        return string.Create(CultureInfo.InvariantCulture, $"{mb / 1024.0:F2} GB");
    }

    public void UpdatePreferences(AppUpdatePreferences preferences)
    {
        ArgumentNullException.ThrowIfNull(preferences);
        string trimmedUrl = (preferences.CustomManifestUrl ?? string.Empty).Trim();
        if (trimmedUrl.Length > 0 && !AppUpdateManifestValidator.IsValidHttpsUrl(trimmedUrl))
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.InvalidUrl,
                "Custom manifest or mirror URL must start with https:// and contain no embedded credentials or whitespace.");
        }

        AppUpdatePreferences normalized = preferences with { CustomManifestUrl = trimmedUrl };
        lock (_gate)
        {
            _preferences = normalized;
            _preferenceStore.Save(normalized);
            if (_state.Kind is UpdateStateKind.Idle or UpdateStateKind.UpToDate)
            {
                _state = _state with { ActiveChannel = normalized.Channel };
            }
        }

        RaiseStateChanged();
    }

    public bool ShouldRunAutomaticCheck(DateTimeOffset? nowUtc = null)
    {
        DateTimeOffset now = nowUtc ?? _nowProvider();
        lock (_gate)
        {
            return ShouldRunAutomaticCheckUnsafe(now);
        }
    }

    private bool ShouldRunAutomaticCheckUnsafe(DateTimeOffset now)
    {
        if (!_preferences.AutoCheckEnabled)
        {
            return false;
        }

        if (_preferences.LastCheckedAtUtc is not DateTimeOffset last)
        {
            return true;
        }

        return now - last >= _autoCheckInterval;
    }

    /// <summary>Returns a redacted, query-free summary string for diagnostic bundles.</summary>
    public string GetRedactedUpdateStateSummary()
    {
        AppUpdateState snapshot = State;
        string version = snapshot.Manifest?.Version ?? string.Empty;
        return snapshot.Kind switch
        {
            UpdateStateKind.Idle => "idle",
            UpdateStateKind.Checking => "checking",
            UpdateStateKind.UpToDate => "up_to_date",
            UpdateStateKind.UpdateAvailable when snapshot.IsMandatory && version.Length > 0 =>
                $"update_available_mandatory({version})",
            UpdateStateKind.UpdateAvailable when version.Length > 0 =>
                $"update_available({version})",
            UpdateStateKind.Downloading when version.Length > 0 =>
                $"downloading({version})",
            UpdateStateKind.Verifying when version.Length > 0 =>
                $"verifying({version})",
            UpdateStateKind.ReadyToInstall when snapshot.IsMandatory && version.Length > 0 =>
                $"ready_to_install_mandatory({version})",
            UpdateStateKind.ReadyToInstall when version.Length > 0 =>
                $"ready_to_install({version})",
            UpdateStateKind.FallbackReady when version.Length > 0 =>
                $"fallback_ready({version})",
            UpdateStateKind.Error =>
                $"error({DiagnosticRedactor.DoubleRedact(snapshot.ErrorCode ?? "unknown")})",
            _ => "idle",
        };
    }

    public Uri ResolveManifestUri(UpdateChannel? channel = null, string? customManifestUrl = null)
    {
        AppUpdatePreferences prefs = Preferences;
        UpdateChannel resolvedChannel = channel ?? prefs.Channel;
        string rawCustom = (customManifestUrl ?? prefs.CustomManifestUrl ?? string.Empty).Trim();

        if (rawCustom.Length == 0)
        {
            return resolvedChannel.GetDefaultManifestUri();
        }

        if (!AppUpdateManifestValidator.IsValidHttpsUrl(rawCustom))
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.InvalidUrl,
                "Custom manifest or mirror URL must use HTTPS without embedded credentials or whitespace.");
        }

        var parsedCustom = new Uri(rawCustom, UriKind.Absolute);
        string candidate = parsedCustom.AbsolutePath.EndsWith(".json", StringComparison.OrdinalIgnoreCase)
            ? rawCustom
            : $"{rawCustom.TrimEnd('/')}/update-manifest.json";

        if (!AppUpdateManifestValidator.IsValidHttpsUrl(candidate))
        {
            throw new AppUpdateException(
                AppUpdateErrorCode.InvalidUrl,
                "Resolved custom manifest URL is invalid.");
        }

        return new Uri(candidate, UriKind.Absolute);
    }

    /// <summary>
    /// Runs an automatic update check only when auto-checks are enabled, no update
    /// operation is currently busy/in-flight, and at least <see cref="AutoCheckInterval"/>
    /// has elapsed since the last check. Never overlaps active checks.
    /// </summary>
    public Task<AppUpdateState> CheckForUpdatesIfStaleAsync(
        bool isVoiceActive,
        CancellationToken cancellationToken = default)
    {
        CancellationTokenSource linkedCts;
        AppUpdatePreferences prefs;
        lock (_gate)
        {
            if (_state.IsBusy || !ShouldRunAutomaticCheckUnsafe(_nowProvider()))
            {
                return Task.FromResult(_state);
            }

            prefs = _preferences;
            linkedCts = CancellationTokenSource.CreateLinkedTokenSource(cancellationToken);
            _activeCts = linkedCts;
            _state = new AppUpdateState(
                Kind: UpdateStateKind.Checking,
                CurrentVersion: CurrentVersion,
                ActiveChannel: prefs.Channel,
                IsDeferredForActiveCall: isVoiceActive,
                LastCheckedAtUtc: prefs.LastCheckedAtUtc);
        }

        RaiseStateChanged();
        return CheckForUpdatesWithReservedOperationAsync(manual: false, isVoiceActive, prefs, linkedCts);
    }

    public Task<AppUpdateState> CheckForUpdatesAsync(
        bool manual,
        bool isVoiceActive,
        CancellationToken cancellationToken = default)
    {
        CancellationTokenSource linkedCts = ReplaceActiveOperation(cancellationToken);
        AppUpdatePreferences prefs = Preferences;
        SetState(new AppUpdateState(
            Kind: UpdateStateKind.Checking,
            CurrentVersion: CurrentVersion,
            ActiveChannel: prefs.Channel,
            IsDeferredForActiveCall: isVoiceActive,
            LastCheckedAtUtc: prefs.LastCheckedAtUtc));

        return CheckForUpdatesWithReservedOperationAsync(manual, isVoiceActive, prefs, linkedCts);
    }

    private async Task<AppUpdateState> CheckForUpdatesWithReservedOperationAsync(
        bool manual,
        bool isVoiceActive,
        AppUpdatePreferences prefs,
        CancellationTokenSource linkedCts)
    {
        try
        {
            Uri manifestUri = ResolveManifestUri(prefs.Channel, prefs.CustomManifestUrl);
            string json = await _transport
                .FetchManifestAsync(manifestUri, AppUpdateManifestValidator.MaxManifestBytes, linkedCts.Token)
                .ConfigureAwait(false);

            UpdateManifest manifest = AppUpdateManifestValidator.ParseAndValidate(json);
            UpdateCheckResult check = AppUpdateManifestValidator.EvaluateUpdate(
                manifest,
                CurrentVersion,
                prefs.Channel,
                TargetPlatform,
                TargetArch);

            DateTimeOffset checkedAt = _nowProvider();
            PersistLastChecked(checkedAt);

            if (check.Outcome == UpdateCheckOutcome.ChannelMismatch)
            {
                return SetState(new AppUpdateState(
                    Kind: UpdateStateKind.Error,
                    CurrentVersion: CurrentVersion,
                    ActiveChannel: prefs.Channel,
                    ErrorCode: "channel_mismatch",
                    ErrorMessage: $"Manifest channel '{manifest.Channel.ToWireString()}' does not match selected channel '{prefs.Channel.ToWireString()}'.",
                    CanRetry: true,
                    LastCheckedAtUtc: checkedAt));
            }

            if (check.Outcome == UpdateCheckOutcome.NoArtifactForTarget)
            {
                return SetState(new AppUpdateState(
                    Kind: UpdateStateKind.UpToDate,
                    CurrentVersion: CurrentVersion,
                    ActiveChannel: prefs.Channel,
                    LastCheckedAtUtc: checkedAt));
            }

            if (check.Outcome == UpdateCheckOutcome.UpToDate)
            {
                return SetState(new AppUpdateState(
                    Kind: UpdateStateKind.UpToDate,
                    CurrentVersion: CurrentVersion,
                    ActiveChannel: prefs.Channel,
                    LastCheckedAtUtc: checkedAt));
            }

            bool isMandatory = check.BelowMinSupported;
            if (!manual
                && !isMandatory
                && !string.IsNullOrEmpty(prefs.SkippedVersion)
                && string.Equals(prefs.SkippedVersion, manifest.Version, StringComparison.Ordinal))
            {
                return SetState(new AppUpdateState(
                    Kind: UpdateStateKind.UpToDate,
                    CurrentVersion: CurrentVersion,
                    ActiveChannel: prefs.Channel,
                    LastCheckedAtUtc: checkedAt));
            }

            UpdateArtifact? artifact = check.SelectedArtifact;
            if (artifact is null)
            {
                return SetState(new AppUpdateState(
                    Kind: UpdateStateKind.Error,
                    CurrentVersion: CurrentVersion,
                    ActiveChannel: prefs.Channel,
                    ErrorCode: "no_artifact_for_target",
                    ErrorMessage: "No Windows x64 update artifact was found in the manifest.",
                    CanRetry: true,
                    LastCheckedAtUtc: checkedAt));
            }

            return SetState(new AppUpdateState(
                Kind: UpdateStateKind.UpdateAvailable,
                CurrentVersion: CurrentVersion,
                ActiveChannel: prefs.Channel,
                Manifest: manifest,
                Artifact: artifact,
                IsMandatory: isMandatory,
                IsDeferredForActiveCall: isVoiceActive,
                LastCheckedAtUtc: checkedAt));
        }
        catch (OperationCanceledException)
        {
            return SetState(AppUpdateState.Idle(CurrentVersion, prefs.Channel, prefs.LastCheckedAtUtc));
        }
        catch (AppUpdateException ex)
        {
            return SetState(new AppUpdateState(
                Kind: UpdateStateKind.Error,
                CurrentVersion: CurrentVersion,
                ActiveChannel: prefs.Channel,
                ErrorCode: ex.CodeName,
                ErrorMessage: AppUpdateRedaction.SanitizeMessage(ex.Message),
                CanRetry: true,
                LastCheckedAtUtc: prefs.LastCheckedAtUtc));
        }
        catch (Exception ex)
        {
            return SetState(new AppUpdateState(
                Kind: UpdateStateKind.Error,
                CurrentVersion: CurrentVersion,
                ActiveChannel: prefs.Channel,
                ErrorCode: "network_error",
                ErrorMessage: AppUpdateRedaction.SanitizeMessage(ex.Message),
                CanRetry: true,
                LastCheckedAtUtc: prefs.LastCheckedAtUtc));
        }
        finally
        {
            ReleaseActiveOperation(linkedCts);
        }
    }

    public async Task<AppUpdateState> DownloadAndStageUpdateAsync(
        bool isVoiceActive,
        CancellationToken cancellationToken = default)
    {
        AppUpdateState snapshot = State;
        if (snapshot.Manifest is not UpdateManifest manifest
            || snapshot.Artifact is not UpdateArtifact artifact
            || string.IsNullOrEmpty(artifact.Filename)
            || string.IsNullOrEmpty(artifact.Sha256)
            || artifact.SizeBytes is not long expectedSize)
        {
            throw new AppUpdateException(AppUpdateErrorCode.NoArtifactForTarget, "No downloadable update is currently available.");
        }

        CancellationTokenSource linkedCts = ReplaceActiveOperation(cancellationToken);
        string archivePath = _installer.GetStagingArchivePath(manifest.Version, artifact.Filename);
        IReadOnlyList<string> candidates = artifact.GetCandidateUrls();

        try
        {
            Exception? lastDownloadError = null;
            bool downloaded = false;

            for (int i = 0; i < candidates.Count; i++)
            {
                string rawCandidate = candidates[i];
                if (!AppUpdateManifestValidator.IsValidHttpsUrl(rawCandidate))
                {
                    lastDownloadError = new AppUpdateException(
                        AppUpdateErrorCode.InvalidUrl,
                        "Artifact download URL must use HTTPS without embedded credentials.");
                    continue;
                }

                SetState(new AppUpdateState(
                    Kind: UpdateStateKind.Downloading,
                    CurrentVersion: CurrentVersion,
                    ActiveChannel: Preferences.Channel,
                    Manifest: manifest,
                    Artifact: artifact,
                    DownloadProgress: 0.0,
                    BytesReceived: 0,
                    TotalBytes: expectedSize,
                    IsMandatory: snapshot.IsMandatory,
                    IsDeferredForActiveCall: isVoiceActive,
                    LastCheckedAtUtc: snapshot.LastCheckedAtUtc));

                var progress = new Progress<UpdateDownloadProgress>(p =>
                {
                    AppUpdateState current = State;
                    if (current.Kind == UpdateStateKind.Downloading)
                    {
                        SetState(current with
                        {
                            DownloadProgress = p.Fraction,
                            BytesReceived = p.BytesReceived,
                            TotalBytes = p.TotalBytes,
                            IsDeferredForActiveCall = isVoiceActive,
                        });
                    }
                });

                try
                {
                    await _transport
                        .DownloadArtifactAsync(new Uri(rawCandidate, UriKind.Absolute), archivePath, expectedSize, progress, linkedCts.Token)
                        .ConfigureAwait(false);
                    downloaded = true;
                    break;
                }
                catch (OperationCanceledException)
                {
                    _installer.CleanupPath(archivePath);
                    throw;
                }
                catch (Exception ex)
                {
                    _installer.CleanupPath(archivePath);
                    lastDownloadError = ex;
                }
            }

            if (!downloaded)
            {
                throw lastDownloadError is AppUpdateException updateEx
                    ? updateEx
                    : new AppUpdateException(
                        AppUpdateErrorCode.NetworkError,
                        AppUpdateRedaction.SanitizeMessage(lastDownloadError?.Message ?? "All download mirrors failed."));
            }

            SetState(new AppUpdateState(
                Kind: UpdateStateKind.Verifying,
                CurrentVersion: CurrentVersion,
                ActiveChannel: Preferences.Channel,
                Manifest: manifest,
                Artifact: artifact,
                DownloadProgress: 1.0,
                BytesReceived: expectedSize,
                TotalBytes: expectedSize,
                StagedArchivePath: archivePath,
                IsMandatory: snapshot.IsMandatory,
                IsDeferredForActiveCall: isVoiceActive,
                LastCheckedAtUtc: snapshot.LastCheckedAtUtc));

            StagedUpdateResult staged = await _installer
                .VerifyAndStageAsync(archivePath, manifest, artifact, linkedCts.Token)
                .ConfigureAwait(false);

            if (staged.IsFallbackReadOnly)
            {
                return SetState(new AppUpdateState(
                    Kind: UpdateStateKind.FallbackReady,
                    CurrentVersion: CurrentVersion,
                    ActiveChannel: Preferences.Channel,
                    Manifest: manifest,
                    Artifact: artifact,
                    DownloadProgress: 1.0,
                    BytesReceived: expectedSize,
                    TotalBytes: expectedSize,
                    StagedArchivePath: staged.ArchivePath,
                    FallbackDownloadPath: staged.FallbackDirectory,
                    VerifiedSha256: staged.VerifiedSha256,
                    IsMandatory: snapshot.IsMandatory,
                    IsDeferredForActiveCall: isVoiceActive,
                    LastCheckedAtUtc: snapshot.LastCheckedAtUtc));
            }

            return SetState(new AppUpdateState(
                Kind: UpdateStateKind.ReadyToInstall,
                CurrentVersion: CurrentVersion,
                ActiveChannel: Preferences.Channel,
                Manifest: manifest,
                Artifact: artifact,
                DownloadProgress: 1.0,
                BytesReceived: expectedSize,
                TotalBytes: expectedSize,
                StagedArchivePath: staged.ArchivePath,
                StagedExtractDirectory: staged.ExtractedDirectory,
                VerifiedSha256: staged.VerifiedSha256,
                IsMandatory: snapshot.IsMandatory,
                IsDeferredForActiveCall: isVoiceActive,
                LastCheckedAtUtc: snapshot.LastCheckedAtUtc));
        }
        catch (OperationCanceledException)
        {
            _installer.CleanupPath(archivePath);
            return SetState(new AppUpdateState(
                Kind: UpdateStateKind.UpdateAvailable,
                CurrentVersion: CurrentVersion,
                ActiveChannel: Preferences.Channel,
                Manifest: manifest,
                Artifact: artifact,
                IsMandatory: snapshot.IsMandatory,
                IsDeferredForActiveCall: isVoiceActive,
                LastCheckedAtUtc: snapshot.LastCheckedAtUtc));
        }
        catch (AppUpdateException ex)
        {
            _installer.CleanupPath(archivePath);
            return SetState(new AppUpdateState(
                Kind: UpdateStateKind.Error,
                CurrentVersion: CurrentVersion,
                ActiveChannel: Preferences.Channel,
                Manifest: manifest,
                Artifact: artifact,
                ErrorCode: ex.CodeName,
                ErrorMessage: AppUpdateRedaction.SanitizeMessage(ex.Message),
                CanRetry: true,
                IsMandatory: snapshot.IsMandatory,
                IsDeferredForActiveCall: isVoiceActive,
                LastCheckedAtUtc: snapshot.LastCheckedAtUtc));
        }
        catch (Exception ex)
        {
            _installer.CleanupPath(archivePath);
            return SetState(new AppUpdateState(
                Kind: UpdateStateKind.Error,
                CurrentVersion: CurrentVersion,
                ActiveChannel: Preferences.Channel,
                Manifest: manifest,
                Artifact: artifact,
                ErrorCode: "staging_error",
                ErrorMessage: AppUpdateRedaction.SanitizeMessage(ex.Message),
                CanRetry: true,
                IsMandatory: snapshot.IsMandatory,
                IsDeferredForActiveCall: isVoiceActive,
                LastCheckedAtUtc: snapshot.LastCheckedAtUtc));
        }
        finally
        {
            ReleaseActiveOperation(linkedCts);
        }
    }

    public Task ApplyPreparedUpdateAsync(
        bool isVoiceActive,
        bool userConfirmedInterruptingCall = false,
        CancellationToken cancellationToken = default)
    {
        cancellationToken.ThrowIfCancellationRequested();
        AppUpdateState snapshot = State;
        if (snapshot.Kind != UpdateStateKind.ReadyToInstall
            || string.IsNullOrEmpty(snapshot.StagedArchivePath)
            || string.IsNullOrEmpty(snapshot.StagedExtractDirectory)
            || string.IsNullOrEmpty(snapshot.VerifiedSha256))
        {
            throw new AppUpdateException(AppUpdateErrorCode.StagingError, "No verified update is staged for installation.");
        }

        if (isVoiceActive && !userConfirmedInterruptingCall)
        {
            SetState(snapshot with { IsDeferredForActiveCall = true });
            throw new AppUpdateException(
                AppUpdateErrorCode.ActiveCallBlockingInstall,
                "Voice call in progress — update will not restart automatically.");
        }

        var staged = new StagedUpdateResult(
            IsFallbackReadOnly: false,
            ArchivePath: snapshot.StagedArchivePath,
            ExtractedDirectory: snapshot.StagedExtractDirectory,
            FallbackDirectory: null,
            VerifiedSha256: snapshot.VerifiedSha256);

        _installer.LaunchSwapAndRelaunch(staged, _currentProcessIdProvider());
        return Task.CompletedTask;
    }

    public void UpdateActiveCallState(bool isVoiceActive)
    {
        bool changed = false;
        lock (_gate)
        {
            if (_state.IsDeferredForActiveCall != isVoiceActive)
            {
                _state = _state with { IsDeferredForActiveCall = isVoiceActive };
                changed = true;
            }
        }

        if (changed)
        {
            RaiseStateChanged();
        }
    }

    public void SkipVersion(string version)
    {
        _ = SemanticVersion.Parse(version);
        AppUpdatePreferences updated;
        bool skipped = false;
        lock (_gate)
        {
            if (_state.IsMandatory
                && _state.Kind is UpdateStateKind.UpdateAvailable or UpdateStateKind.ReadyToInstall or UpdateStateKind.FallbackReady
                && string.Equals(_state.Manifest?.Version, version, StringComparison.Ordinal))
            {
                return;
            }

            updated = _preferences with { SkippedVersion = version };
            _preferences = updated;
            _preferenceStore.Save(updated);
            skipped = true;
            if (_state.Kind == UpdateStateKind.UpdateAvailable && !_state.IsMandatory)
            {
                _state = AppUpdateState.Idle(CurrentVersion, updated.Channel, updated.LastCheckedAtUtc);
            }
        }

        if (skipped)
        {
            RaiseStateChanged();
        }
    }

    public void ClearSkippedVersion()
    {
        lock (_gate)
        {
            if (_preferences.SkippedVersion is null)
            {
                return;
            }

            _preferences = _preferences with { SkippedVersion = null };
            _preferenceStore.Save(_preferences);
        }

        RaiseStateChanged();
    }

    public void CancelActiveOperation()
    {
        CancellationTokenSource? cts;
        lock (_gate)
        {
            cts = _activeCts;
        }

        try
        {
            cts?.Cancel();
        }
        catch (ObjectDisposedException)
        {
            // Ignore race when operation already completed.
        }
    }

    private static string NormalizeAppVersion(string? raw) =>
        TryNormalizeSemVer(raw, out string normalized) ? normalized : "0.1.0";

    private static bool TryNormalizeSemVer(string? raw, out string normalized)
    {
        normalized = string.Empty;
        if (string.IsNullOrWhiteSpace(raw))
        {
            return false;
        }

        string candidate = raw.Trim();
        if (candidate.Length > 1 && candidate[0] is 'v' or 'V')
        {
            candidate = candidate[1..];
        }

        int plusIdx = candidate.IndexOf('+');
        if (plusIdx > 0)
        {
            candidate = candidate[..plusIdx];
        }

        if (!SemanticVersion.TryParse(candidate, out _))
        {
            return false;
        }

        normalized = candidate;
        return true;
    }

    private void PersistLastChecked(DateTimeOffset checkedAt)
    {
        lock (_gate)
        {
            _preferences = _preferences with { LastCheckedAtUtc = checkedAt };
            _preferenceStore.Save(_preferences);
        }
    }

    private AppUpdateState SetState(AppUpdateState next)
    {
        lock (_gate)
        {
            _state = next;
        }

        RaiseStateChanged();
        return next;
    }

    private void RaiseStateChanged() => StateChanged?.Invoke(this, State);

    private CancellationTokenSource ReplaceActiveOperation(CancellationToken externalToken)
    {
        CancellationTokenSource next = CancellationTokenSource.CreateLinkedTokenSource(externalToken);
        CancellationTokenSource? previous;
        lock (_gate)
        {
            previous = _activeCts;
            _activeCts = next;
        }

        try
        {
            previous?.Cancel();
            previous?.Dispose();
        }
        catch (ObjectDisposedException)
        {
            // Ignore already-disposed token source.
        }

        return next;
    }

    private void ReleaseActiveOperation(CancellationTokenSource cts)
    {
        bool shouldDispose = false;
        lock (_gate)
        {
            if (ReferenceEquals(_activeCts, cts))
            {
                _activeCts = null;
                shouldDispose = true;
            }
        }

        if (shouldDispose)
        {
            cts.Dispose();
        }
    }
}
