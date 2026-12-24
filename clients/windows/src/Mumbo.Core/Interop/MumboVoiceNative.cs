using System.Runtime.InteropServices;
using System.Text;

namespace Mumbo.Core.Interop;

/// <summary>
/// Safe managed wrapper over the shared Rust voice transport C ABI (<c>mumbo_voice</c>).
/// </summary>
/// <remarks>
/// Ownership rules (matching <c>core/crates/mumbo-voice/include/mumbo_voice.h</c>):
/// <list type="bullet">
///   <item><see cref="mumbo_voice_version"/> returns a static UTF-8 pointer and must never be freed.</item>
///   <item>Opaque handles returned by <see cref="mumbo_voice_create"/> must be released with <see cref="mumbo_voice_destroy"/>.</item>
///   <item>Heap-allocated pointers returned by <see cref="mumbo_voice_state_json"/> must be released with <see cref="mumbo_voice_free_string"/>.</item>
/// </list>
/// </remarks>
public static partial class MumboVoiceNative
{
    private const string LibraryName = "mumbo_voice";

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_version")]
    private static partial nint mumbo_voice_version();

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_create")]
    private static partial nint mumbo_voice_create();

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_destroy")]
    private static partial void mumbo_voice_destroy(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_connect")]
    private static partial int mumbo_voice_connect(nint handle, nint tokenJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_disconnect")]
    private static partial int mumbo_voice_disconnect(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_muted")]
    private static partial int mumbo_voice_set_muted(nint handle, [MarshalAs(UnmanagedType.I1)] bool muted);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_deafened")]
    private static partial int mumbo_voice_set_deafened(nint handle, [MarshalAs(UnmanagedType.I1)] bool deafened);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_transmitting")]
    private static partial int mumbo_voice_set_transmitting(nint handle, [MarshalAs(UnmanagedType.I1)] bool transmitting);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_state_json")]
    private static partial nint mumbo_voice_state_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_free_string")]
    private static partial void mumbo_voice_free_string(nint ptr);

    /// <summary>Returns the semantic version of the loaded native <c>mumbo_voice</c> library.</summary>
    public static string GetVersion()
    {
        nint ptr = mumbo_voice_version();
        return Marshal.PtrToStringUTF8(ptr) ?? string.Empty;
    }

    /// <summary>
    /// Creates a new opaque native voice transport handle.
    /// The returned handle must be released with <see cref="DestroyHandle"/>.
    /// </summary>
    public static nint CreateHandle() => mumbo_voice_create();

    /// <summary>
    /// Destroys a handle previously returned by <see cref="CreateHandle"/>.
    /// Passing <see cref="nint.Zero"/> is a safe no-op.
    /// </summary>
    public static void DestroyHandle(nint handle)
    {
        if (handle != nint.Zero)
        {
            mumbo_voice_destroy(handle);
        }
    }

    /// <summary>
    /// Connects the native voice handle using a serialized join-token JSON payload.
    /// Returns <c>0</c> on success and a non-zero error code on failure.
    /// </summary>
    public static int Connect(nint handle, string tokenJson)
    {
        ArgumentNullException.ThrowIfNull(tokenJson);
        if (handle == nint.Zero)
        {
            return -1;
        }

        byte[] utf8 = Encoding.UTF8.GetBytes(tokenJson);
        nint inputPtr = Marshal.AllocHGlobal(utf8.Length + 1);
        try
        {
            Marshal.Copy(utf8, 0, inputPtr, utf8.Length);
            Marshal.WriteByte(inputPtr, utf8.Length, 0);
            return mumbo_voice_connect(handle, inputPtr);
        }
        finally
        {
            Marshal.FreeHGlobal(inputPtr);
        }
    }

    /// <summary>
    /// Disconnects the native voice handle.
    /// Returns <c>0</c> on success and a non-zero error code on failure.
    /// </summary>
    public static int Disconnect(nint handle) =>
        handle == nint.Zero ? -1 : mumbo_voice_disconnect(handle);

    /// <summary>
    /// Updates the local microphone mute flag on the native voice handle.
    /// Returns <c>0</c> on success and a non-zero error code on failure.
    /// </summary>
    public static int SetMuted(nint handle, bool muted) =>
        handle == nint.Zero ? -1 : mumbo_voice_set_muted(handle, muted);

    /// <summary>
    /// Updates the local output deafen flag on the native voice handle.
    /// Returns <c>0</c> on success and a non-zero error code on failure.
    /// </summary>
    public static int SetDeafened(nint handle, bool deafened) =>
        handle == nint.Zero ? -1 : mumbo_voice_set_deafened(handle, deafened);

    /// <summary>
    /// Updates the local transmit/push-to-talk flag on the native voice handle.
    /// Returns <c>0</c> on success and a non-zero error code on failure.
    /// </summary>
    public static int SetTransmitting(nint handle, bool transmitting) =>
        handle == nint.Zero ? -1 : mumbo_voice_set_transmitting(handle, transmitting);

    /// <summary>
    /// Queries the current state JSON snapshot from <paramref name="handle"/>.
    /// Native strings are freed via <c>mumbo_voice_free_string</c>.
    /// </summary>
    public static string? GetStateJson(nint handle)
    {
        if (handle == nint.Zero)
        {
            return null;
        }

        nint resultPtr = mumbo_voice_state_json(handle);
        if (resultPtr == nint.Zero)
        {
            return null;
        }

        try
        {
            return Marshal.PtrToStringUTF8(resultPtr);
        }
        finally
        {
            mumbo_voice_free_string(resultPtr);
        }
    }
}
