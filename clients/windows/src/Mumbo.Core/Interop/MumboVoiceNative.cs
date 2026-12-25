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
///   <item>Heap-allocated pointers returned by <see cref="mumbo_voice_state_json"/>, <see cref="mumbo_voice_qos_json"/>, <see cref="mumbo_voice_list_audio_devices_json"/>, <see cref="mumbo_voice_poll_channel_switch_json"/>, <see cref="mumbo_voice_switch_status_json"/>, and <see cref="mumbo_voice_handle_channel_switch_rpc"/> must be released with <see cref="mumbo_voice_free_string"/>.</item>
/// </list>
/// </remarks>
public static partial class MumboVoiceNative
{
    private const string LibraryName = "mumbo_voice";

    /// <summary>SFrame E2EE input mode for UTF-8 passphrases (PBKDF2).</summary>
    public const int E2eeInputPassphrase = 0;

    /// <summary>SFrame E2EE input mode for raw binary key bytes (HKDF).</summary>
    public const int E2eeInputRawBytes = 1;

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

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_e2ee_key")]
    private static partial int mumbo_voice_set_e2ee_key(
        nint handle,
        nint participantIdUtf8,
        int keyIndex,
        nint keyPtr,
        nuint keyLen,
        int inputMode);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_rotate_e2ee_key")]
    private static partial int mumbo_voice_rotate_e2ee_key(
        nint handle,
        nint participantIdUtf8,
        int keyIndex,
        nint keyPtr,
        nuint keyLen,
        int inputMode);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_ratchet_e2ee_key")]
    private static partial int mumbo_voice_ratchet_e2ee_key(
        nint handle,
        nint participantIdUtf8,
        int keyIndex);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_clear_e2ee_keys")]
    private static partial int mumbo_voice_clear_e2ee_keys(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_qos_json")]
    private static partial nint mumbo_voice_qos_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_list_audio_devices_json")]
    private static partial nint mumbo_voice_list_audio_devices_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_input_device")]
    private static partial int mumbo_voice_set_input_device(nint handle, nint deviceIdUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_output_device")]
    private static partial int mumbo_voice_set_output_device(nint handle, nint deviceIdUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_audio_quality")]
    private static partial int mumbo_voice_set_audio_quality(
        nint handle,
        uint targetBitrateBps,
        [MarshalAs(UnmanagedType.U1)] bool hiResAudio,
        [MarshalAs(UnmanagedType.U1)] bool postVadAgcEnabled);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_handle_channel_switch_rpc")]
    private static partial int mumbo_voice_handle_channel_switch_rpc(
        nint handle,
        nint callerIdentityUtf8,
        nint rpcRequestIdUtf8,
        nint payloadJsonUtf8,
        long nowUnixMs,
        out nint outAckJson);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_poll_channel_switch_json")]
    private static partial nint mumbo_voice_poll_channel_switch_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_switch_begin")]
    private static partial ulong mumbo_voice_switch_begin(
        nint handle,
        nint targetChannelIdUtf8,
        nint targetRoomNameUtf8,
        nint targetServerUrlUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_switch_connect")]
    private static partial int mumbo_voice_switch_connect(
        nint handle,
        ulong generation,
        nint tokenJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_switch_cancel")]
    private static partial int mumbo_voice_switch_cancel(
        nint handle,
        ulong generation);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_switch_status_json")]
    private static partial nint mumbo_voice_switch_status_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_loopback_local")]
    private static partial int mumbo_voice_set_loopback_local(nint handle, [MarshalAs(UnmanagedType.I1)] bool enabled);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_start_server_loopback")]
    private static partial int mumbo_voice_start_server_loopback(nint handle, nint paramsJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_stop_loopback")]
    private static partial int mumbo_voice_stop_loopback(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_loopback_gain")]
    private static partial int mumbo_voice_set_loopback_gain(nint handle, float gain);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_start_local_mic_preview")]
    private static partial int mumbo_voice_start_local_mic_preview(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_stop_local_mic_preview")]
    private static partial int mumbo_voice_stop_local_mic_preview(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_is_local_mic_preview_active")]
    [return: MarshalAs(UnmanagedType.I1)]
    private static partial bool mumbo_voice_is_local_mic_preview_active(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_local_mic_preview_level")]
    private static partial float mumbo_voice_local_mic_preview_level(nint handle);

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

    /// <summary>
    /// Installs SFrame E2EE key material on the shared slot (<paramref name="participantId"/> is null/empty)
    /// or a specific participant. Temporary unmanaged key buffers are zeroized before freeing.
    /// </summary>
    public static int SetE2eeKey(
        nint handle,
        string? participantId,
        int keyIndex,
        ReadOnlySpan<byte> keyBytes,
        int inputMode)
    {
        if (handle == nint.Zero || keyBytes.IsEmpty)
        {
            return -1;
        }

        nint pidPtr = AllocUtf8OrZero(participantId);
        nint keyPtr = Marshal.AllocHGlobal(keyBytes.Length);
        try
        {
            byte[] copy = keyBytes.ToArray();
            try
            {
                Marshal.Copy(copy, 0, keyPtr, copy.Length);
                return mumbo_voice_set_e2ee_key(handle, pidPtr, keyIndex, keyPtr, (nuint)copy.Length, inputMode);
            }
            finally
            {
                Array.Clear(copy, 0, copy.Length);
            }
        }
        finally
        {
            ZeroAndFreeHGlobal(keyPtr, keyBytes.Length);
            if (pidPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(pidPtr);
            }
        }
    }

    /// <summary>
    /// Rotates SFrame E2EE key material. Pass <paramref name="keyIndex"/> &lt; 0 to auto-advance
    /// within the configured key ring. Temporary unmanaged key buffers are zeroized before freeing.
    /// </summary>
    public static int RotateE2eeKey(
        nint handle,
        string? participantId,
        int keyIndex,
        ReadOnlySpan<byte> keyBytes,
        int inputMode)
    {
        if (handle == nint.Zero || keyBytes.IsEmpty)
        {
            return -1;
        }

        nint pidPtr = AllocUtf8OrZero(participantId);
        nint keyPtr = Marshal.AllocHGlobal(keyBytes.Length);
        try
        {
            byte[] copy = keyBytes.ToArray();
            try
            {
                Marshal.Copy(copy, 0, keyPtr, copy.Length);
                return mumbo_voice_rotate_e2ee_key(handle, pidPtr, keyIndex, keyPtr, (nuint)copy.Length, inputMode);
            }
            finally
            {
                Array.Clear(copy, 0, copy.Length);
            }
        }
        finally
        {
            ZeroAndFreeHGlobal(keyPtr, keyBytes.Length);
            if (pidPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(pidPtr);
            }
        }
    }

    /// <summary>Advances the SFrame key ratchet on the given slot (<paramref name="keyIndex"/> &lt; 0 for current).</summary>
    public static int RatchetE2eeKey(nint handle, string? participantId = null, int keyIndex = -1)
    {
        if (handle == nint.Zero)
        {
            return -1;
        }

        nint pidPtr = AllocUtf8OrZero(participantId);
        try
        {
            return mumbo_voice_ratchet_e2ee_key(handle, pidPtr, keyIndex);
        }
        finally
        {
            if (pidPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(pidPtr);
            }
        }
    }

    /// <summary>Clears and zeroizes all held SFrame E2EE key material on <paramref name="handle"/>.</summary>
    public static int ClearE2eeKeys(nint handle) =>
        handle == nint.Zero ? -1 : mumbo_voice_clear_e2ee_keys(handle);

    /// <summary>Returns the latest sanitized <c>AudioQoSStats</c> JSON snapshot, or null if unavailable.</summary>
    public static string? GetQosJson(nint handle) => ReadAndFreeNativeString(handle == nint.Zero ? nint.Zero : mumbo_voice_qos_json(handle));

    /// <summary>
    /// Queries available audio input/output devices and selected device IDs as JSON.
    /// Native strings are freed via <c>mumbo_voice_free_string</c>.
    /// </summary>
    public static string? ListAudioDevicesJson(nint handle) =>
        ReadAndFreeNativeString(handle == nint.Zero ? nint.Zero : mumbo_voice_list_audio_devices_json(handle));

    /// <summary>
    /// Selects the preferred audio input (microphone) device by UTF-8 device ID.
    /// Passing <see langword="null"/> or an empty string resets to the system default device.
    /// Returns <c>0</c> on success and a non-zero error code on failure.
    /// </summary>
    public static int SetInputDevice(nint handle, string? deviceId)
    {
        if (handle == nint.Zero)
        {
            return -1;
        }

        nint idPtr = AllocUtf8OrZero(deviceId);
        try
        {
            return mumbo_voice_set_input_device(handle, idPtr);
        }
        finally
        {
            if (idPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(idPtr);
            }
        }
    }

    /// <summary>
    /// Selects the preferred audio output (speaker/headset) device by UTF-8 device ID.
    /// Passing <see langword="null"/> or an empty string resets to the system default device.
    /// Returns <c>0</c> on success and a non-zero error code on failure.
    /// </summary>
    public static int SetOutputDevice(nint handle, string? deviceId)
    {
        if (handle == nint.Zero)
        {
            return -1;
        }

        nint idPtr = AllocUtf8OrZero(deviceId);
        try
        {
            return mumbo_voice_set_output_device(handle, idPtr);
        }
        finally
        {
            if (idPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(idPtr);
            }
        }
    }

    /// <summary>
    /// Updates user-selectable audio quality settings on the native voice handle.
    /// Passing <c>0</c> for <paramref name="targetBitrateBps"/> resets to the channel preset default
    /// (<c>128_000</c> bps for voice). Pre-VAD capture AGC is always disabled;
    /// <paramref name="postVadAgcEnabled"/> controls speech-only post-VAD AGC.
    /// Returns <c>0</c> on success and a non-zero error code on failure.
    /// </summary>
    public static int SetAudioQuality(
        nint handle,
        uint targetBitrateBps,
        bool hiResAudio,
        bool postVadAgcEnabled) =>
        handle == nint.Zero
            ? -1
            : mumbo_voice_set_audio_quality(handle, targetBitrateBps, hiResAudio, postVadAgcEnabled);

    /// <summary>Validates an inbound <c>mumbo.channel.switch</c> RPC payload and returns the redacted acknowledgement JSON.</summary>
    public static (int StatusCode, string? AckJson) HandleChannelSwitchRpc(
        nint handle,
        string callerIdentity,
        string rpcRequestId,
        string payloadJson,
        long nowUnixMs)
    {
        ArgumentNullException.ThrowIfNull(callerIdentity);
        ArgumentNullException.ThrowIfNull(rpcRequestId);
        ArgumentNullException.ThrowIfNull(payloadJson);
        if (handle == nint.Zero)
        {
            return (-1, null);
        }

        nint callerPtr = AllocUtf8OrZero(callerIdentity);
        nint reqIdPtr = AllocUtf8OrZero(rpcRequestId);
        nint payloadPtr = AllocUtf8OrZero(payloadJson);
        try
        {
            int status = mumbo_voice_handle_channel_switch_rpc(
                handle,
                callerPtr,
                reqIdPtr,
                payloadPtr,
                nowUnixMs,
                out nint ackPtr);
            return (status, ReadAndFreeNativeString(ackPtr));
        }
        finally
        {
            if (callerPtr != nint.Zero) Marshal.FreeHGlobal(callerPtr);
            if (reqIdPtr != nint.Zero) Marshal.FreeHGlobal(reqIdPtr);
            if (payloadPtr != nint.Zero) Marshal.FreeHGlobal(payloadPtr);
        }
    }

    /// <summary>Pops and returns the next validated inbound <c>mumbo.channel.switch</c> command JSON, or null if empty.</summary>
    public static string? PollChannelSwitchJson(nint handle) =>
        ReadAndFreeNativeString(handle == nint.Zero ? nint.Zero : mumbo_voice_poll_channel_switch_json(handle));

    /// <summary>
    /// Starts or supersedes a client-initiated warm channel switch transition (latest-wins).
    /// Never accepts JWTs or E2EE keys. Returns the assigned monotonic <c>switch_generation</c> (&gt;= 1),
    /// or <c>0</c> on null handle, empty channel/room, or error.
    /// </summary>
    public static ulong SwitchBegin(
        nint handle,
        string targetChannelId,
        string targetRoomName,
        string? targetServerUrl = null)
    {
        if (handle == nint.Zero
            || string.IsNullOrWhiteSpace(targetChannelId)
            || string.IsNullOrWhiteSpace(targetRoomName))
        {
            return 0UL;
        }

        nint channelPtr = AllocUtf8OrZero(targetChannelId);
        nint roomPtr = AllocUtf8OrZero(targetRoomName);
        nint serverUrlPtr = AllocUtf8OrZero(targetServerUrl);
        try
        {
            return mumbo_voice_switch_begin(handle, channelPtr, roomPtr, serverUrlPtr);
        }
        finally
        {
            if (channelPtr != nint.Zero) Marshal.FreeHGlobal(channelPtr);
            if (roomPtr != nint.Zero) Marshal.FreeHGlobal(roomPtr);
            if (serverUrlPtr != nint.Zero) Marshal.FreeHGlobal(serverUrlPtr);
        }
    }

    /// <summary>
    /// Commits a generation-fenced warm channel switch using the same JSON schema as <see cref="Connect"/>.
    /// The temporary unmanaged token buffer is zeroized before freeing. Stale or cancelled generations
    /// return <c>0</c> (<c>MUMBO_VOICE_OK</c>) as a safe no-op without touching the active room.
    /// </summary>
    public static int SwitchConnect(nint handle, ulong generation, string tokenJson)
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
            return mumbo_voice_switch_connect(handle, generation, inputPtr);
        }
        finally
        {
            ZeroAndFreeHGlobal(inputPtr, utf8.Length + 1);
            Array.Clear(utf8, 0, utf8.Length);
        }
    }

    /// <summary>
    /// Cancels the active in-flight channel switch when <paramref name="generation"/> is <c>0</c>
    /// or matches the active <c>switch_generation</c>. Stale generations return <c>0</c> as a safe no-op.
    /// </summary>
    public static int SwitchCancel(nint handle, ulong generation) =>
        handle == nint.Zero ? -1 : mumbo_voice_switch_cancel(handle, generation);

    /// <summary>
    /// Queries the strictly redacted <c>ChannelSwitchTransitionSnapshot</c> JSON from <paramref name="handle"/>.
    /// Native strings are freed via <c>mumbo_voice_free_string</c>.
    /// </summary>
    public static string? GetSwitchStatusJson(nint handle) =>
        ReadAndFreeNativeString(handle == nint.Zero ? nint.Zero : mumbo_voice_switch_status_json(handle));

    /// <summary>Enables or disables local SPSC ring-buffer loopback monitoring.</summary>
    public static int SetLoopbackLocal(nint handle, bool enabled) =>
        handle == nint.Zero ? -1 : mumbo_voice_set_loopback_local(handle, enabled);

    /// <summary>Starts dual-identity LiveKit SFU server loopback monitoring.</summary>
    public static int StartServerLoopback(nint handle, string paramsJson)
    {
        ArgumentNullException.ThrowIfNull(paramsJson);
        if (handle == nint.Zero)
        {
            return -1;
        }

        byte[] utf8 = Encoding.UTF8.GetBytes(paramsJson);
        nint inputPtr = Marshal.AllocHGlobal(utf8.Length + 1);
        try
        {
            Marshal.Copy(utf8, 0, inputPtr, utf8.Length);
            Marshal.WriteByte(inputPtr, utf8.Length, 0);
            return mumbo_voice_start_server_loopback(handle, inputPtr);
        }
        finally
        {
            ZeroAndFreeHGlobal(inputPtr, utf8.Length + 1);
            Array.Clear(utf8, 0, utf8.Length);
        }
    }

    /// <summary>Stops any active local or server audio loopback monitoring session.</summary>
    public static int StopLoopback(nint handle) =>
        handle == nint.Zero ? -1 : mumbo_voice_stop_loopback(handle);

    /// <summary>Sets loopback monitoring playback gain in [0.0, 1.0].</summary>
    public static int SetLoopbackGain(nint handle, float gain) =>
        handle == nint.Zero ? -1 : mumbo_voice_set_loopback_gain(handle, gain);

    /// <summary>Acquires a local-only microphone preview lease (zero room uplink).</summary>
    public static int StartLocalMicPreview(nint handle) =>
        handle == nint.Zero ? -1 : mumbo_voice_start_local_mic_preview(handle);

    /// <summary>Releases a local-only microphone preview lease.</summary>
    public static int StopLocalMicPreview(nint handle) =>
        handle == nint.Zero ? -1 : mumbo_voice_stop_local_mic_preview(handle);

    /// <summary>Returns whether a local-only microphone preview lease is currently active.</summary>
    public static bool IsLocalMicPreviewActive(nint handle) =>
        handle != nint.Zero && mumbo_voice_is_local_mic_preview_active(handle);

    /// <summary>Returns the latest normalized local-only microphone preview level in [0.0, 1.0].</summary>
    public static float GetLocalMicPreviewLevel(nint handle)
    {
        if (handle == nint.Zero)
        {
            return 0f;
        }

        float level = mumbo_voice_local_mic_preview_level(handle);
        return float.IsFinite(level) ? Math.Clamp(level, 0f, 1f) : 0f;
    }

    private static string? ReadAndFreeNativeString(nint ptr)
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
            mumbo_voice_free_string(ptr);
        }
    }

    private static nint AllocUtf8OrZero(string? value)
    {
        if (string.IsNullOrEmpty(value))
        {
            return nint.Zero;
        }

        byte[] utf8 = Encoding.UTF8.GetBytes(value);
        nint ptr = Marshal.AllocHGlobal(utf8.Length + 1);
        Marshal.Copy(utf8, 0, ptr, utf8.Length);
        Marshal.WriteByte(ptr, utf8.Length, 0);
        return ptr;
    }

    private static void ZeroAndFreeHGlobal(nint ptr, int length)
    {
        if (ptr == nint.Zero)
        {
            return;
        }

        for (int i = 0; i < length; i++)
        {
            Marshal.WriteByte(ptr, i, 0);
        }
        Marshal.FreeHGlobal(ptr);
    }
}
