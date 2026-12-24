using System.Runtime.InteropServices;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;

namespace Mumbo.Core.Interop;

/// <summary>
/// Safe managed wrapper over the shared Rust core C ABI (<c>mumbo_core</c>).
/// </summary>
/// <remarks>
/// Ownership rules (matching <c>core/crates/mumbo-core/include/mumbo_core.h</c>):
/// <list type="bullet">
///   <item><see cref="mumbo_core_version"/> returns a static UTF-8 pointer and must never be freed.</item>
///   <item>All heap-allocated pointers returned by Rust must be released with <see cref="mumbo_core_free_string"/>.</item>
/// </list>
/// </remarks>
public static partial class MumboCoreNative
{
    private const string LibraryName = "mumbo_core";

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_version")]
    private static partial nint mumbo_core_version();

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_build_channel_tree_json")]
    private static partial nint mumbo_core_build_channel_tree_json(nint channelsResponseJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_flatten_channel_tree_json")]
    private static partial nint mumbo_core_flatten_channel_tree_json(nint channelsResponseJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_core_free_string")]
    private static partial void mumbo_core_free_string(nint ptr);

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
        string payloadJson = JsonSerializer.Serialize(new ChannelsResponse(channels), JsonOptions);
        string? treeJson = BuildChannelTreeJson(payloadJson);
        if (treeJson is null)
        {
            throw new InvalidOperationException("mumbo_core_build_channel_tree_json returned null.");
        }

        return JsonSerializer.Deserialize<List<ChannelNode>>(treeJson, JsonOptions)
            ?? [];
    }

    /// <summary>
    /// Builds and flattens a channel tree in pre-order traversal with depth information
    /// using the shared Rust core library.
    /// </summary>
    public static IReadOnlyList<FlatChannelEntry> FlattenChannelTree(IReadOnlyList<Channel> channels)
    {
        ArgumentNullException.ThrowIfNull(channels);
        string payloadJson = JsonSerializer.Serialize(new ChannelsResponse(channels), JsonOptions);
        string? flatJson = FlattenChannelTreeJson(payloadJson);
        if (flatJson is null)
        {
            throw new InvalidOperationException("mumbo_core_flatten_channel_tree_json returned null.");
        }

        return JsonSerializer.Deserialize<List<FlatChannelEntry>>(flatJson, JsonOptions)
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
