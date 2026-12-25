using System.Runtime.InteropServices;
using System.Text;

namespace Mumbo.Core.Interop;

/// <summary>
/// Safe P/Invoke bindings for the <c>mumbo_core_model_registry_*</c> C ABI
/// declared in <c>core/crates/mumbo-core/include/mumbo_core.h</c>.
/// </summary>
public static partial class MumboCoreNative
{
    public const int CoreOk = 0;
    public const int CoreErrNull = -1;
    public const int CoreErrExhausted = -2;
    public const int CoreErrInternal = -5;
    public const int CoreErrInvalidInput = -10;
    public const int CoreErrNotFound = -11;
    public const int CoreErrChecksum = -12;
    public const int CoreErrQuota = -13;
    public const int CoreErrInUse = -14;
    public const int CoreErrIo = -15;

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_create")]
    private static partial nint mumbo_core_model_registry_create(nint cacheDirUtf8, ulong maxCacheBytes);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_destroy")]
    private static partial void mumbo_core_model_registry_destroy(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_load_manifest_json")]
    private static partial int mumbo_core_model_registry_load_manifest_json(nint handle, nint manifestJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_list_json")]
    private static partial nint mumbo_core_model_registry_list_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_get_status_json")]
    private static partial nint mumbo_core_model_registry_get_status_json(nint handle, nint modelIdUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_verify_sha256_file")]
    private static partial int mumbo_core_model_registry_verify_sha256_file(nint pathUtf8, nint expectedSha256HexUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_install_from_file")]
    private static partial int mumbo_core_model_registry_install_from_file(
        nint handle,
        nint modelIdUtf8,
        nint sourcePathUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_uninstall")]
    private static partial int mumbo_core_model_registry_uninstall(nint handle, nint modelIdUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_set_cache_limit")]
    private static partial int mumbo_core_model_registry_set_cache_limit(nint handle, ulong maxCacheBytes);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_model_registry_get_resolved_path")]
    private static partial nint mumbo_core_model_registry_get_resolved_path(nint handle, nint modelIdUtf8);

    /// <summary>
    /// Creates a new opaque voice model registry handle backed by <paramref name="cacheDir"/>.
    /// Release non-zero handles with <see cref="DestroyModelRegistryHandle"/>.
    /// </summary>
    public static nint CreateModelRegistryHandle(string cacheDir, ulong maxCacheBytes)
    {
        if (string.IsNullOrWhiteSpace(cacheDir))
        {
            return nint.Zero;
        }

        nint dirPtr = AllocUtf8(cacheDir);
        try
        {
            return mumbo_core_model_registry_create(dirPtr, maxCacheBytes);
        }
        finally
        {
            Marshal.FreeHGlobal(dirPtr);
        }
    }

    /// <summary>Destroys a model registry handle. Passing <see cref="nint.Zero"/> is a safe no-op.</summary>
    public static void DestroyModelRegistryHandle(nint handle)
    {
        if (handle != nint.Zero)
        {
            mumbo_core_model_registry_destroy(handle);
        }
    }

    /// <summary>Parses, validates, and activates a voice model manifest JSON payload.</summary>
    public static int LoadModelRegistryManifestJson(nint handle, string manifestJson)
    {
        if (handle == nint.Zero || string.IsNullOrWhiteSpace(manifestJson))
        {
            return CoreErrNull;
        }

        nint jsonPtr = AllocUtf8(manifestJson);
        try
        {
            return mumbo_core_model_registry_load_manifest_json(handle, jsonPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(jsonPtr);
        }
    }

    /// <summary>Returns a JSON array of <c>ModelStatus</c> objects for all models in the manifest.</summary>
    public static string? ListModelRegistryJson(nint handle)
    {
        if (handle == nint.Zero)
        {
            return null;
        }

        return ReadAndFreeCoreString(mumbo_core_model_registry_list_json(handle));
    }

    /// <summary>Returns a JSON <c>ModelStatus</c> object for <paramref name="modelId"/>.</summary>
    public static string? GetModelRegistryStatusJson(nint handle, string modelId)
    {
        if (handle == nint.Zero || string.IsNullOrWhiteSpace(modelId))
        {
            return null;
        }

        nint idPtr = AllocUtf8(modelId);
        try
        {
            return ReadAndFreeCoreString(mumbo_core_model_registry_get_status_json(handle, idPtr));
        }
        finally
        {
            Marshal.FreeHGlobal(idPtr);
        }
    }

    /// <summary>Verifies the SHA-256 digest of <paramref name="filePath"/> in constant time.</summary>
    public static int VerifyModelFileSha256(string filePath, string expectedSha256Hex)
    {
        if (string.IsNullOrWhiteSpace(filePath) || string.IsNullOrWhiteSpace(expectedSha256Hex))
        {
            return CoreErrNull;
        }

        nint pathPtr = AllocUtf8(filePath);
        nint hashPtr = AllocUtf8(expectedSha256Hex);
        try
        {
            return mumbo_core_model_registry_verify_sha256_file(pathPtr, hashPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(pathPtr);
            Marshal.FreeHGlobal(hashPtr);
        }
    }

    /// <summary>Atomically installs <paramref name="modelId"/> from a pre-downloaded local file.</summary>
    public static int InstallModelFromFile(nint handle, string modelId, string sourcePath)
    {
        if (handle == nint.Zero || string.IsNullOrWhiteSpace(modelId) || string.IsNullOrWhiteSpace(sourcePath))
        {
            return CoreErrNull;
        }

        nint idPtr = AllocUtf8(modelId);
        nint srcPtr = AllocUtf8(sourcePath);
        try
        {
            return mumbo_core_model_registry_install_from_file(handle, idPtr, srcPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(idPtr);
            Marshal.FreeHGlobal(srcPtr);
        }
    }

    /// <summary>Uninstalls <paramref name="modelId"/> if installed and not actively pinned.</summary>
    public static int UninstallModel(nint handle, string modelId)
    {
        if (handle == nint.Zero || string.IsNullOrWhiteSpace(modelId))
        {
            return CoreErrNull;
        }

        nint idPtr = AllocUtf8(modelId);
        try
        {
            return mumbo_core_model_registry_uninstall(handle, idPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(idPtr);
        }
    }

    /// <summary>Updates the cache limit in bytes and evicts unpinned models in LRU order as needed.</summary>
    public static int SetModelRegistryCacheLimit(nint handle, ulong maxCacheBytes) =>
        handle == nint.Zero ? CoreErrNull : mumbo_core_model_registry_set_cache_limit(handle, maxCacheBytes);

    /// <summary>Resolves and SHA-256-verifies the local path for an installed model.</summary>
    public static string? GetResolvedModelPath(nint handle, string modelId)
    {
        if (handle == nint.Zero || string.IsNullOrWhiteSpace(modelId))
        {
            return null;
        }

        nint idPtr = AllocUtf8(modelId);
        try
        {
            return ReadAndFreeCoreString(mumbo_core_model_registry_get_resolved_path(handle, idPtr));
        }
        finally
        {
            Marshal.FreeHGlobal(idPtr);
        }
    }

    private static nint AllocUtf8(string value)
    {
        byte[] utf8 = Encoding.UTF8.GetBytes(value);
        nint ptr = Marshal.AllocHGlobal(utf8.Length + 1);
        Marshal.Copy(utf8, 0, ptr, utf8.Length);
        Marshal.WriteByte(ptr, utf8.Length, 0);
        return ptr;
    }

    private static string? ReadAndFreeCoreString(nint ptr)
    {
        if (ptr == nint.Zero)
        {
            return null;
        }

        try
        {
            return Marshal.PtrToStringUTF8(ptr);
        }
        finally
        {
            mumbo_core_free_string(ptr);
        }
    }
}
