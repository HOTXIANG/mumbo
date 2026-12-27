using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Serialization;

namespace Mumbo.Core.Interop;

/// <summary>
/// Safe managed wrapper over the shared Rust core C ABI (<c>mumbo_core</c>).
/// </summary>
/// <remarks>
/// Ownership rules (matching <c>core/crates/mumbo-core/include/mumbo_core.h</c>):
/// <list type="bullet">
///   <item><see cref="mumbo_core_version"/> returns a static UTF-8 pointer and must never be freed.</item>
///   <item>All heap-allocated pointers returned by Rust must be released with <see cref="mumbo_core_free_string"/>.</item>
///   <item>Opaque handles returned by <see cref="mumbo_core_mcp_create"/> must be released with <see cref="mumbo_core_mcp_destroy"/>.</item>
/// </list>
/// </remarks>
public static partial class MumboCoreNative
{
    private const string LibraryName = "mumbo_core";

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
        TypeInfoResolver = MumboJsonContext.Default,
    };

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_version")]
    private static partial nint mumbo_core_version();

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_build_channel_tree_json")]
    private static partial nint mumbo_core_build_channel_tree_json(nint channelsResponseJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_flatten_channel_tree_json")]
    private static partial nint mumbo_core_flatten_channel_tree_json(nint channelsResponseJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_free_string")]
    private static partial void mumbo_core_free_string(nint ptr);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_mcp_create")]
    private static partial nint mumbo_core_mcp_create(nint platformUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_mcp_handle_json")]
    private static partial nint mumbo_core_mcp_handle_json(nint handle, nint requestJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_mcp_destroy")]
    private static partial void mumbo_core_mcp_destroy(nint handle);

    /// <summary>Returns the semantic version of the loaded native <c>mumbo_core</c> library.</summary>
    public static string GetVersion()
    {
        nint ptr = mumbo_core_version();
        return Marshal.PtrToStringUTF8(ptr) ?? string.Empty;
    }

    /// <summary>
    /// Builds a deterministic hierarchical channel tree sorted by <c>(position, name)</c>
    /// using the shared Rust core library.
    /// </summary>
    public static IReadOnlyList<ChannelNode> BuildChannelTree(IReadOnlyList<Channel> channels)
    {
        ArgumentNullException.ThrowIfNull(channels);
        string payloadJson = JsonSerializer.Serialize(new ChannelsResponse(channels), JsonOptions.TypeInfo<ChannelsResponse>());
        string? treeJson = BuildChannelTreeJson(payloadJson);
        if (treeJson is null)
        {
            throw new InvalidOperationException("mumbo_core_build_channel_tree_json returned null.");
        }

        return JsonSerializer.Deserialize(treeJson, JsonOptions.TypeInfo<List<ChannelNode>>())
            ?? [];
    }

    /// <summary>
    /// Builds and flattens a channel tree in pre-order traversal with depth information
    /// using the shared Rust core library.
    /// </summary>
    public static IReadOnlyList<FlatChannelEntry> FlattenChannelTree(IReadOnlyList<Channel> channels)
    {
        ArgumentNullException.ThrowIfNull(channels);
        string payloadJson = JsonSerializer.Serialize(new ChannelsResponse(channels), JsonOptions.TypeInfo<ChannelsResponse>());
        string? flatJson = FlattenChannelTreeJson(payloadJson);
        if (flatJson is null)
        {
            throw new InvalidOperationException("mumbo_core_flatten_channel_tree_json returned null.");
        }

        return JsonSerializer.Deserialize(flatJson, JsonOptions.TypeInfo<List<FlatChannelEntry>>())
            ?? [];
    }

    /// <summary>
    /// Calls <c>mumbo_core_build_channel_tree_json</c> with a raw JSON string.
    /// Returns <see langword="null"/> if the native library rejects the input.
    /// </summary>
    public static string? BuildChannelTreeJson(string? channelsResponseJson) =>
        InvokeJsonTransform(channelsResponseJson, mumbo_core_build_channel_tree_json);

    /// <summary>
    /// Calls <c>mumbo_core_flatten_channel_tree_json</c> with a raw JSON string.
    /// Returns <see langword="null"/> if the native library rejects the input.
    /// </summary>
    public static string? FlattenChannelTreeJson(string? channelsResponseJson) =>
        InvokeJsonTransform(channelsResponseJson, mumbo_core_flatten_channel_tree_json);

    /// <summary>
    /// Creates a new opaque client MCP debug bridge handle for the specified platform label.
    /// Passing <see langword="null"/> or empty text defaults the label to <c>"desktop"</c>.
    /// The returned handle must be released with <see cref="DestroyMcpHandle"/>.
    /// </summary>
    public static nint CreateMcpHandle(string? platform = null)
    {
        if (platform is null)
        {
            return mumbo_core_mcp_create(nint.Zero);
        }

        byte[] utf8 = Encoding.UTF8.GetBytes(platform);
        nint inputPtr = Marshal.AllocHGlobal(utf8.Length + 1);
        try
        {
            Marshal.Copy(utf8, 0, inputPtr, utf8.Length);
            Marshal.WriteByte(inputPtr, utf8.Length, 0);
            return mumbo_core_mcp_create(inputPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(inputPtr);
        }
    }

    /// <summary>
    /// Dispatches a JSON-RPC 2.0 MCP request against <paramref name="handle"/>.
    /// Returns <see langword="null"/> for null handles/inputs, invalid UTF-8, or notifications
    /// that require no reply. Native response strings are freed via <c>mumbo_core_free_string</c>.
    /// </summary>
    public static string? HandleMcpJson(nint handle, string? requestJson)
    {
        if (handle == nint.Zero || requestJson is null)
        {
            return null;
        }

        return InvokeJsonTransform(requestJson, inputPtr => mumbo_core_mcp_handle_json(handle, inputPtr));
    }

    /// <summary>
    /// Destroys a handle previously returned by <see cref="CreateMcpHandle"/>.
    /// Passing <see cref="nint.Zero"/> is a safe no-op.
    /// </summary>
    public static void DestroyMcpHandle(nint handle)
    {
        if (handle != nint.Zero)
        {
            mumbo_core_mcp_destroy(handle);
        }
    }

    private static string? InvokeJsonTransform(string? inputJson, Func<nint, nint> nativeCall)
    {
        if (inputJson is null)
        {
            return null;
        }

        byte[] utf8 = Encoding.UTF8.GetBytes(inputJson);
        nint inputPtr = Marshal.AllocHGlobal(utf8.Length + 1);
        nint resultPtr = nint.Zero;
        try
        {
            Marshal.Copy(utf8, 0, inputPtr, utf8.Length);
            Marshal.WriteByte(inputPtr, utf8.Length, 0);

            resultPtr = nativeCall(inputPtr);
            if (resultPtr == nint.Zero)
            {
                return null;
            }

            return Marshal.PtrToStringUTF8(resultPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(inputPtr);
            if (resultPtr != nint.Zero)
            {
                mumbo_core_free_string(resultPtr);
            }
        }
    }
}
