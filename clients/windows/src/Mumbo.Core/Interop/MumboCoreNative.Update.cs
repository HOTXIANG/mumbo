using System.Runtime.InteropServices;

namespace Mumbo.Core.Interop;

/// <summary>
/// Safe P/Invoke bindings for the <c>mumbo_core_update_*</c> C ABI
/// declared in <c>core/crates/mumbo-core/include/mumbo_core.h</c>.
/// </summary>
public static partial class MumboCoreNative
{
    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_update_check_json")]
    private static partial nint mumbo_core_update_check_json(
        nint manifestJsonUtf8,
        nint currentVersionUtf8,
        nint channelUtf8,
        nint platformUtf8,
        nint archUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_update_compare_semver")]
    private static partial int mumbo_core_update_compare_semver(
        nint lhsUtf8,
        nint rhsUtf8,
        out int outCmp);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_update_validate_url")]
    private static partial int mumbo_core_update_validate_url(nint urlUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_update_resolve_manifest_url")]
    private static partial nint mumbo_core_update_resolve_manifest_url(
        nint defaultBaseUrlUtf8,
        nint channelUtf8,
        nint customOverrideUrlUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_update_verify_artifact_file")]
    private static partial int mumbo_core_update_verify_artifact_file(
        nint pathUtf8,
        ulong expectedSizeBytes,
        nint expectedSha256HexUtf8);

    /// <summary>
    /// Parses and validates <paramref name="manifestJson"/>, evaluates it against
    /// (<paramref name="currentVersion"/>, <paramref name="channel"/>, <paramref name="platform"/>,
    /// <paramref name="arch"/>), and returns the JSON <c>UpdateCheckResult</c> string.
    /// Returns <see langword="null"/> if the native library rejects the input.
    /// Native result strings are freed with <c>mumbo_core_free_string</c>.
    /// </summary>
    public static string? CheckUpdateJson(
        string? manifestJson,
        string? currentVersion,
        string? channel,
        string? platform,
        string? arch)
    {
        if (string.IsNullOrEmpty(manifestJson)
            || string.IsNullOrEmpty(currentVersion)
            || string.IsNullOrEmpty(channel)
            || string.IsNullOrEmpty(platform)
            || string.IsNullOrEmpty(arch))
        {
            return null;
        }

        nint manifestPtr = AllocUtf8(manifestJson);
        nint versionPtr = AllocUtf8(currentVersion);
        nint channelPtr = AllocUtf8(channel);
        nint platformPtr = AllocUtf8(platform);
        nint archPtr = AllocUtf8(arch);
        try
        {
            return ReadAndFreeCoreString(mumbo_core_update_check_json(
                manifestPtr,
                versionPtr,
                channelPtr,
                platformPtr,
                archPtr));
        }
        finally
        {
            Marshal.FreeHGlobal(manifestPtr);
            Marshal.FreeHGlobal(versionPtr);
            Marshal.FreeHGlobal(channelPtr);
            Marshal.FreeHGlobal(platformPtr);
            Marshal.FreeHGlobal(archPtr);
        }
    }

    /// <summary>
    /// Compares two SemVer 2.0.0 strings via <c>mumbo_core_update_compare_semver</c>.
    /// Writes <c>-1</c>, <c>0</c>, or <c>1</c> to <paramref name="comparison"/> on <see cref="CoreOk"/>.
    /// </summary>
    public static int CompareUpdateSemVer(string? lhs, string? rhs, out int comparison)
    {
        comparison = 0;
        if (lhs is null || rhs is null)
        {
            return CoreErrNull;
        }

        nint lhsPtr = AllocUtf8(lhs);
        nint rhsPtr = AllocUtf8(rhs);
        try
        {
            return mumbo_core_update_compare_semver(lhsPtr, rhsPtr, out comparison);
        }
        finally
        {
            Marshal.FreeHGlobal(lhsPtr);
            Marshal.FreeHGlobal(rhsPtr);
        }
    }

    /// <summary>
    /// Validates that <paramref name="url"/> is a canonical HTTPS-only URL without embedded
    /// userinfo, whitespace, or control characters.
    /// </summary>
    public static int ValidateUpdateUrl(string? url)
    {
        if (url is null)
        {
            return CoreErrNull;
        }

        nint urlPtr = AllocUtf8(url);
        try
        {
            return mumbo_core_update_validate_url(urlPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(urlPtr);
        }
    }

    /// <summary>
    /// Resolves the update manifest HTTPS URL for <paramref name="channel"/>, honoring an optional
    /// <paramref name="customOverrideUrl"/>. Native result strings are freed with
    /// <c>mumbo_core_free_string</c>.
    /// </summary>
    public static string? ResolveUpdateManifestUrl(
        string? defaultBaseUrl,
        string? channel,
        string? customOverrideUrl = null)
    {
        if (string.IsNullOrEmpty(defaultBaseUrl) || string.IsNullOrEmpty(channel))
        {
            return null;
        }

        nint basePtr = AllocUtf8(defaultBaseUrl);
        nint channelPtr = AllocUtf8(channel);
        nint overridePtr = customOverrideUrl is null ? nint.Zero : AllocUtf8(customOverrideUrl);
        try
        {
            return ReadAndFreeCoreString(mumbo_core_update_resolve_manifest_url(
                basePtr,
                channelPtr,
                overridePtr));
        }
        finally
        {
            Marshal.FreeHGlobal(basePtr);
            Marshal.FreeHGlobal(channelPtr);
            if (overridePtr != nint.Zero)
            {
                Marshal.FreeHGlobal(overridePtr);
            }
        }
    }

    /// <summary>
    /// Verifies that the regular (non-symlink) file at <paramref name="filePath"/> matches
    /// <paramref name="expectedSizeBytes"/> and <paramref name="expectedSha256Hex"/> in constant time.
    /// </summary>
    public static int VerifyUpdateArtifactFile(
        string? filePath,
        ulong expectedSizeBytes,
        string? expectedSha256Hex)
    {
        if (string.IsNullOrWhiteSpace(filePath) || string.IsNullOrWhiteSpace(expectedSha256Hex))
        {
            return CoreErrNull;
        }

        nint pathPtr = AllocUtf8(filePath);
        nint hashPtr = AllocUtf8(expectedSha256Hex);
        try
        {
            return mumbo_core_update_verify_artifact_file(pathPtr, expectedSizeBytes, hashPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(pathPtr);
            Marshal.FreeHGlobal(hashPtr);
        }
    }
}
