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
///   <item>Heap-allocated pointers returned by <see cref="mumbo_voice_state_json"/>, <see cref="mumbo_voice_qos_json"/>, <see cref="mumbo_voice_noise_suppression_status_json"/>, <see cref="mumbo_voice_audio_role_status_json"/>, <see cref="mumbo_voice_list_audio_devices_json"/>, <see cref="mumbo_voice_poll_channel_switch_json"/>, <see cref="mumbo_voice_switch_status_json"/>, <see cref="mumbo_voice_handle_channel_switch_rpc"/>, <see cref="mumbo_voice_live_tracks_json"/>, and <see cref="mumbo_voice_stream_room_status_json"/> must be released with <see cref="mumbo_voice_free_string"/>.</item>
/// </list>
/// </remarks>
public static partial class MumboVoiceNative
{
    private const string LibraryName = "mumbo_voice";

    /// <summary>SFrame E2EE input mode for UTF-8 passphrases (PBKDF2).</summary>
    public const int E2eeInputPassphrase = 0;

    /// <summary>SFrame E2EE input mode for raw binary key bytes (HKDF).</summary>
    public const int E2eeInputRawBytes = 1;

    /// <summary>Operation succeeded (<c>MUMBO_VOICE_OK</c>).</summary>
    public const int StatusOk = 0;

    /// <summary>No unread video frame is currently available (<c>MUMBO_VOICE_NO_FRAME</c>).</summary>
    public const int StatusNoFrame = 1;

    /// <summary>Null handle or pointer argument (<c>MUMBO_VOICE_ERR_NULL</c>).</summary>
    public const int ErrNull = -1;

    /// <summary>Invalid UTF-8 input (<c>MUMBO_VOICE_ERR_UTF8</c>).</summary>
    public const int ErrUtf8 = -2;

    /// <summary>JSON parse or serialization error (<c>MUMBO_VOICE_ERR_JSON</c>).</summary>
    public const int ErrJson = -3;

    /// <summary>Transport, disconnect, or capture backend error (<c>MUMBO_VOICE_ERR_TRANSPORT</c>).</summary>
    public const int ErrTransport = -4;

    /// <summary>Internal native error (<c>MUMBO_VOICE_ERR_INTERNAL</c>).</summary>
    public const int ErrInternal = -5;

    /// <summary>Invalid argument or policy refusal (<c>MUMBO_VOICE_ERR_INVALID_ARG</c>).</summary>
    public const int ErrInvalidArg = -6;

    /// <summary>Channel switch RPC rejected (<c>MUMBO_VOICE_ERR_RPC_REJECTED</c>).</summary>
    public const int ErrRpcRejected = -7;

    /// <summary>Concurrent subscribed video track limit exceeded (<c>MUMBO_VOICE_ERR_LIMIT</c>).</summary>
    public const int ErrLimit = -8;

    /// <summary>Destination buffer is smaller than <c>height * stride</c> (<c>MUMBO_VOICE_ERR_BUFFER_TOO_SMALL</c>).</summary>
    public const int ErrBufferTooSmall = -9;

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

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_audio_role")]
    private static partial int mumbo_voice_set_audio_role(nint handle, nint roleNameUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_audio_role_status_json")]
    private static partial nint mumbo_voice_audio_role_status_json(nint handle);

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

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_local_input_monitor_level")]
    private static partial float mumbo_voice_local_input_monitor_level(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_local_input_monitor_dbfs")]
    private static partial float mumbo_voice_local_input_monitor_dbfs(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_observe_local_input_monitor_level")]
    private static partial int mumbo_voice_observe_local_input_monitor_level(nint handle, float rawLevel);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_observe_local_input_monitor_pcm_i16")]
    private static partial int mumbo_voice_observe_local_input_monitor_pcm_i16(
        nint handle,
        nint samplesPtr,
        nuint sampleCount);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_live_tracks_json")]
    private static partial nint mumbo_voice_live_tracks_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_video_track_subscribed")]
    private static partial int mumbo_voice_set_video_track_subscribed(
        nint handle,
        nint trackSidUtf8,
        [MarshalAs(UnmanagedType.I1)] bool subscribed);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_poll_video_frame_rgba")]
    private static partial int mumbo_voice_poll_video_frame_rgba(
        nint handle,
        nint trackSidUtf8,
        nint dstPtr,
        nuint dstLen,
        out uint outWidth,
        out uint outHeight,
        out uint outStride,
        out long outTimestampUs);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_screen_audio_volume")]
    private static partial int mumbo_voice_set_screen_audio_volume(
        nint handle,
        nint trackSidUtf8,
        float volume);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_set_screen_share_enabled")]
    private static partial int mumbo_voice_set_screen_share_enabled(
        nint handle,
        [MarshalAs(UnmanagedType.I1)] bool enabled,
        nint presetJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_connect_stream_room")]
    private static partial int mumbo_voice_connect_stream_room(nint handle, nint tokenJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_disconnect_stream_room")]
    private static partial int mumbo_voice_disconnect_stream_room(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_stream_room_status_json")]
    private static partial nint mumbo_voice_stream_room_status_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_audio_mix_configure_json")]
    private static partial int mumbo_voice_audio_mix_configure_json(nint handle, nint configJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_audio_mix_event_json")]
    private static partial int mumbo_voice_audio_mix_event_json(nint handle, nint eventJsonUtf8);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_audio_mix_poll_actions_json")]
    private static partial nint mumbo_voice_audio_mix_poll_actions_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_audio_mix_status_json")]
    private static partial nint mumbo_voice_audio_mix_status_json(nint handle);

    [LibraryImport(LibraryName, EntryPoint = "mumbo_voice_free_string")]
    private static partial void mumbo_voice_free_string(nint ptr);

    private sealed unsafe class NoiseSuppressionExports
    {
        public readonly delegate* unmanaged[Cdecl]<nint, byte, int> SetNoiseSuppression;
        public readonly delegate* unmanaged[Cdecl]<nint, nint> NoiseSuppressionStatusJson;
        public readonly delegate* unmanaged[Cdecl]<nint, void> FreeString;

        private NoiseSuppressionExports(
            delegate* unmanaged[Cdecl]<nint, byte, int> setNoiseSuppression,
            delegate* unmanaged[Cdecl]<nint, nint> noiseSuppressionStatusJson,
            delegate* unmanaged[Cdecl]<nint, void> freeString)
        {
            SetNoiseSuppression = setNoiseSuppression;
            NoiseSuppressionStatusJson = noiseSuppressionStatusJson;
            FreeString = freeString;
        }

        public static NoiseSuppressionExports? TryResolve()
        {
            if (!NativeLibrary.TryLoad(LibraryName, typeof(MumboVoiceNative).Assembly, null, out nint libraryHandle))
            {
                return null;
            }

            if (!NativeLibrary.TryGetExport(libraryHandle, "mumbo_voice_set_noise_suppression", out nint setFn)
                || !NativeLibrary.TryGetExport(libraryHandle, "mumbo_voice_noise_suppression_status_json", out nint statusFn)
                || !NativeLibrary.TryGetExport(libraryHandle, "mumbo_voice_free_string", out nint freeFn))
            {
                return null;
            }

            return new NoiseSuppressionExports(
                (delegate* unmanaged[Cdecl]<nint, byte, int>)setFn,
                (delegate* unmanaged[Cdecl]<nint, nint>)statusFn,
                (delegate* unmanaged[Cdecl]<nint, void>)freeFn);
        }
    }

    private static readonly Lazy<NoiseSuppressionExports?> OptionalNoiseSuppressionExports =
        new(NoiseSuppressionExports.TryResolve, LazyThreadSafetyMode.ExecutionAndPublication);

    /// <summary>
    /// Returns <see langword="true"/> when the loaded <c>mumbo_voice</c> library exports
    /// <c>mumbo_voice_set_noise_suppression</c> and <c>mumbo_voice_noise_suppression_status_json</c>.
    /// </summary>
    public static bool SupportsNoiseSuppressionStatus =>
        OptionalNoiseSuppressionExports.Value is not null;

    /// <summary>
    /// Optionally calls <c>mumbo_voice_set_noise_suppression</c> resolved via
    /// <see cref="NativeLibrary.TryGetExport"/>. Returns <see langword="false"/> without
    /// throwing when the library or export is unavailable or <paramref name="handle"/> is zero.
    /// </summary>
    public static unsafe bool TrySetNoiseSuppression(nint handle, bool enabled, out int statusCode)
    {
        statusCode = ErrNull;
        if (handle == nint.Zero)
        {
            return false;
        }

        NoiseSuppressionExports? exports = OptionalNoiseSuppressionExports.Value;
        if (exports is null)
        {
            return false;
        }

        statusCode = exports.SetNoiseSuppression(handle, enabled ? (byte)1 : (byte)0);
        return true;
    }

    /// <summary>
    /// Optionally calls <c>mumbo_voice_noise_suppression_status_json</c> resolved via
    /// <see cref="NativeLibrary.TryGetExport"/> and releases the returned string with
    /// <c>mumbo_voice_free_string</c>. Returns <see langword="false"/> without throwing when
    /// the library or export is unavailable or <paramref name="handle"/> is zero.
    /// </summary>
    public static unsafe bool TryGetNoiseSuppressionStatusJson(nint handle, out string? statusJson)
    {
        statusJson = null;
        if (handle == nint.Zero)
        {
            return false;
        }

        NoiseSuppressionExports? exports = OptionalNoiseSuppressionExports.Value;
        if (exports is null)
        {
            return false;
        }

        nint ptr = exports.NoiseSuppressionStatusJson(handle);
        if (ptr == nint.Zero)
        {
            return true;
        }

        try
        {
            statusJson = Marshal.PtrToStringUTF8(ptr);
            return true;
        }
        finally
        {
            exports.FreeString(ptr);
        }
    }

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

    /// <summary>
    /// Sets the desktop audio session role (<c>"non_ducking_media"</c> or <c>"system_call_mode"</c>)
    /// on <paramref name="handle"/>. Returns <see cref="StatusOk"/> (0) on success and a negative
    /// error code on failure.
    /// </summary>
    public static int SetAudioRole(nint handle, string roleName)
    {
        ArgumentNullException.ThrowIfNull(roleName);
        if (handle == nint.Zero)
        {
            return ErrNull;
        }

        if (string.IsNullOrWhiteSpace(roleName))
        {
            return ErrInvalidArg;
        }

        nint rolePtr = AllocUtf8OrZero(roleName.Trim());
        try
        {
            return mumbo_voice_set_audio_role(handle, rolePtr);
        }
        finally
        {
            if (rolePtr != nint.Zero)
            {
                Marshal.FreeHGlobal(rolePtr);
            }
        }
    }

    /// <summary>
    /// Queries the strictly redacted <c>AudioRoleStatus</c> JSON snapshot from <paramref name="handle"/>.
    /// Heap-allocated native strings are released via <c>mumbo_voice_free_string</c>.
    /// </summary>
    public static string? GetAudioRoleStatusJson(nint handle) =>
        ReadAndFreeNativeString(handle == nint.Zero ? nint.Zero : mumbo_voice_audio_role_status_json(handle));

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

    /// <summary>
    /// Minimum calibrated dBFS floor matching <c>mumbo_voice</c> local input monitor meter.
    /// </summary>
    public const float MinMonitorDbfs = -60.0f;

    /// <summary>
    /// Returns the latest pre-mute normalized local input monitor level in [0.0, 1.0].
    /// Stays live while muted or deafened; returns 0.0 when disconnected or silent.
    /// </summary>
    public static float GetLocalInputMonitorLevel(nint handle)
    {
        if (handle == nint.Zero)
        {
            return 0f;
        }

        float level = mumbo_voice_local_input_monitor_level(handle);
        return float.IsFinite(level) ? Math.Clamp(level, 0f, 1f) : 0f;
    }

    /// <summary>
    /// Returns the latest pre-mute local input monitor level in calibrated dBFS ([-60.0, 0.0]).
    /// Returns -60.0 when disconnected, silent, or invalid.
    /// </summary>
    public static float GetLocalInputMonitorDbfs(nint handle)
    {
        if (handle == nint.Zero)
        {
            return MinMonitorDbfs;
        }

        float dbfs = mumbo_voice_local_input_monitor_dbfs(handle);
        return float.IsFinite(dbfs) ? Math.Clamp(dbfs, MinMonitorDbfs, 0f) : MinMonitorDbfs;
    }

    /// <summary>
    /// Feeds a host-observed pre-mute normalized input level into the local-only monitor meter.
    /// Never leaves the local process or affects uplink audio / <c>local_audio_level</c>.
    /// </summary>
    public static int ObserveLocalInputMonitorLevel(nint handle, float rawLevel)
    {
        if (handle == nint.Zero)
        {
            return ErrInvalidArg;
        }

        float sanitized = float.IsFinite(rawLevel) ? Math.Clamp(rawLevel, 0f, 1f) : 0f;
        return mumbo_voice_observe_local_input_monitor_level(handle, sanitized);
    }

    /// <summary>
    /// Feeds host-captured pre-mute PCM i16 samples into the local-only monitor meter.
    /// Never leaves the local process or affects uplink audio / <c>local_audio_level</c>.
    /// </summary>
    public static unsafe int ObserveLocalInputMonitorPcmI16(nint handle, ReadOnlySpan<short> samples)
    {
        if (handle == nint.Zero)
        {
            return ErrNull;
        }

        if (samples.IsEmpty)
        {
            return StatusOk;
        }

        fixed (short* ptr = samples)
        {
            return mumbo_voice_observe_local_input_monitor_pcm_i16(handle, (nint)ptr, (nuint)samples.Length);
        }
    }

    /// <summary>
    /// Queries the strictly redacted <c>LiveTracksSnapshot</c> JSON from <paramref name="handle"/>.
    /// Native strings are freed via <c>mumbo_voice_free_string</c>.
    /// </summary>
    public static string? GetLiveTracksJson(nint handle) =>
        ReadAndFreeNativeString(handle == nint.Zero ? nint.Zero : mumbo_voice_live_tracks_json(handle));

    /// <summary>
    /// Explicitly subscribes or unsubscribes a remote video track by <c>track_sid</c>.
    /// Returns <see cref="StatusOk"/> (0) on success, <see cref="ErrLimit"/> (-8) when more than 2 tracks are requested,
    /// or another negative error code on failure.
    /// </summary>
    public static int SetVideoTrackSubscribed(nint handle, string trackSid, bool subscribed)
    {
        if (handle == nint.Zero || string.IsNullOrWhiteSpace(trackSid))
        {
            return handle == nint.Zero ? ErrNull : ErrInvalidArg;
        }

        nint sidPtr = AllocUtf8OrZero(trackSid);
        try
        {
            return mumbo_voice_set_video_track_subscribed(handle, sidPtr, subscribed);
        }
        finally
        {
            if (sidPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(sidPtr);
            }
        }
    }

    /// <summary>
    /// Polls the latest decoded frame for a subscribed remote video track into a caller-owned
    /// tightly packed RGBA8888 (<c>[R, G, B, A]</c>) buffer.
    /// </summary>
    public static unsafe int PollVideoFrameRgba(
        nint handle,
        string trackSid,
        Span<byte> destination,
        out uint width,
        out uint height,
        out uint stride,
        out long timestampUs)
    {
        width = 0;
        height = 0;
        stride = 0;
        timestampUs = 0;
        if (handle == nint.Zero)
        {
            return ErrNull;
        }

        if (string.IsNullOrWhiteSpace(trackSid))
        {
            return ErrInvalidArg;
        }

        nint sidPtr = AllocUtf8OrZero(trackSid);
        try
        {
            fixed (byte* dstPtr = destination)
            {
                return mumbo_voice_poll_video_frame_rgba(
                    handle,
                    sidPtr,
                    destination.IsEmpty ? nint.Zero : (nint)dstPtr,
                    (nuint)destination.Length,
                    out width,
                    out height,
                    out stride,
                    out timestampUs);
            }
        }
        finally
        {
            if (sidPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(sidPtr);
            }
        }
    }

    /// <summary>
    /// Sets independent playback volume for a screen_share_audio / WHIP audio track in <c>[0.0, 1.0]</c>.
    /// Passing <see langword="null"/> or empty <paramref name="trackSid"/> updates the default volume.
    /// Non-finite values fall back to <c>1.0</c>.
    /// </summary>
    public static int SetScreenAudioVolume(nint handle, string? trackSid, float volume)
    {
        if (handle == nint.Zero)
        {
            return ErrNull;
        }

        float clamped = float.IsFinite(volume) ? Math.Clamp(volume, 0f, 1f) : 1f;
        nint sidPtr = AllocUtf8OrZero(trackSid);
        try
        {
            return mumbo_voice_set_screen_audio_volume(handle, sidPtr, clamped);
        }
        finally
        {
            if (sidPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(sidPtr);
            }
        }
    }

    /// <summary>
    /// Enables or disables local screen-share video publishing with an optional JSON config
    /// matching <c>ScreenSharePublishConfig</c> (<c>{"preset":"720p30"|"1080p60","include_cursor":bool,"source_id":u64|null}</c>).
    /// </summary>
    public static int SetScreenShareEnabled(nint handle, bool enabled, string? presetJson = null)
    {
        if (handle == nint.Zero)
        {
            return ErrNull;
        }

        nint presetPtr = AllocUtf8OrZero(presetJson);
        try
        {
            return mumbo_voice_set_screen_share_enabled(handle, enabled, presetPtr);
        }
        finally
        {
            if (presetPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(presetPtr);
            }
        }
    }

    /// <summary>
    /// Connects an independent secondary Live-Stream room on a split media node using
    /// UTF-8 JSON matching <c>StreamRoomJoinParams</c>. Never starts microphone capture;
    /// zeroes the temporary UTF-8 token buffer before releasing memory on every exit path.
    /// Returns <see cref="ErrTransport"/> gracefully when an older or missing native library lacks this export.
    /// </summary>
    public static unsafe int ConnectStreamRoom(nint handle, string tokenJson)
    {
        if (handle == nint.Zero || string.IsNullOrWhiteSpace(tokenJson))
        {
            return handle == nint.Zero ? ErrNull : ErrInvalidArg;
        }

        byte[] utf8 = Encoding.UTF8.GetBytes(tokenJson);
        nint jsonPtr = nint.Zero;
        try
        {
            jsonPtr = Marshal.AllocHGlobal(utf8.Length + 1);
            Marshal.Copy(utf8, 0, jsonPtr, utf8.Length);
            Marshal.WriteByte(jsonPtr, utf8.Length, 0);
            return mumbo_voice_connect_stream_room(handle, jsonPtr);
        }
        catch (EntryPointNotFoundException)
        {
            return ErrTransport;
        }
        catch (DllNotFoundException)
        {
            return ErrTransport;
        }
        finally
        {
            System.Security.Cryptography.CryptographicOperations.ZeroMemory(utf8);
            if (jsonPtr != nint.Zero)
            {
                new Span<byte>((void*)jsonPtr, utf8.Length + 1).Clear();
                Marshal.FreeHGlobal(jsonPtr);
            }
        }
    }

    /// <summary>
    /// Disconnects the secondary Live-Stream room without disturbing the active primary voice session.
    /// Returns <see cref="ErrTransport"/> gracefully when an older or missing native library lacks this export.
    /// </summary>
    public static int DisconnectStreamRoom(nint handle)
    {
        if (handle == nint.Zero)
        {
            return ErrNull;
        }

        try
        {
            return mumbo_voice_disconnect_stream_room(handle);
        }
        catch (EntryPointNotFoundException)
        {
            return ErrTransport;
        }
        catch (DllNotFoundException)
        {
            return ErrTransport;
        }
    }

    /// <summary>
    /// Queries the strictly redacted <c>StreamRoomStatusSnapshot</c> JSON from <paramref name="handle"/>.
    /// Native strings are freed via <c>mumbo_voice_free_string</c> inside <c>try/finally</c>.
    /// Returns <see langword="null"/> gracefully when unavailable or on older/missing native libraries.
    /// </summary>
    public static string? GetStreamRoomStatusJson(nint handle)
    {
        if (handle == nint.Zero)
        {
            return null;
        }

        nint ptr;
        try
        {
            ptr = mumbo_voice_stream_room_status_json(handle);
        }
        catch (EntryPointNotFoundException)
        {
            return null;
        }
        catch (DllNotFoundException)
        {
            return null;
        }

        return ReadAndFreeNativeString(ptr);
    }

    /// <summary>
    /// Configures server-side mixed downlink audio (ADR-0009) via <c>mumbo_voice_audio_mix_configure_json</c>.
    /// Guards null handles, empty JSON, and missing native exports cleanly for offline unit tests.
    /// </summary>
    public static int AudioMixConfigureJson(nint handle, string configJson)
    {
        if (handle == nint.Zero)
        {
            return ErrNull;
        }

        if (string.IsNullOrWhiteSpace(configJson))
        {
            return ErrInvalidArg;
        }

        nint jsonPtr = AllocUtf8OrZero(configJson);
        try
        {
            return mumbo_voice_audio_mix_configure_json(handle, jsonPtr);
        }
        catch (EntryPointNotFoundException)
        {
            return ErrTransport;
        }
        catch (DllNotFoundException)
        {
            return ErrTransport;
        }
        finally
        {
            if (jsonPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(jsonPtr);
            }
        }
    }

    /// <summary>
    /// Feeds a tagged audio-mix coordinator event JSON object via <c>mumbo_voice_audio_mix_event_json</c>.
    /// Guards null handles, empty JSON, and missing native exports cleanly for offline unit tests.
    /// </summary>
    public static int AudioMixEventJson(nint handle, string eventJson)
    {
        if (handle == nint.Zero)
        {
            return ErrNull;
        }

        if (string.IsNullOrWhiteSpace(eventJson))
        {
            return ErrInvalidArg;
        }

        nint jsonPtr = AllocUtf8OrZero(eventJson);
        try
        {
            return mumbo_voice_audio_mix_event_json(handle, jsonPtr);
        }
        catch (EntryPointNotFoundException)
        {
            return ErrTransport;
        }
        catch (DllNotFoundException)
        {
            return ErrTransport;
        }
        finally
        {
            if (jsonPtr != nint.Zero)
            {
                Marshal.FreeHGlobal(jsonPtr);
            }
        }
    }

    /// <summary>
    /// Drains pending <c>AudioMixAction</c> entries via <c>mumbo_voice_audio_mix_poll_actions_json</c>.
    /// Native strings are freed via <c>mumbo_voice_free_string</c>. Returns <see langword="null"/>
    /// gracefully on null handles or missing native exports.
    /// </summary>
    public static string? PollAudioMixActionsJson(nint handle)
    {
        if (handle == nint.Zero)
        {
            return null;
        }

        nint ptr;
        try
        {
            ptr = mumbo_voice_audio_mix_poll_actions_json(handle);
        }
        catch (EntryPointNotFoundException)
        {
            return null;
        }
        catch (DllNotFoundException)
        {
            return null;
        }

        return ReadAndFreeNativeString(ptr);
    }

    /// <summary>
    /// Queries the strictly redacted <c>AudioMixStatus</c> JSON via <c>mumbo_voice_audio_mix_status_json</c>.
    /// Native strings are freed via <c>mumbo_voice_free_string</c>. Returns <see langword="null"/>
    /// gracefully on null handles or missing native exports.
    /// </summary>
    public static string? GetAudioMixStatusJson(nint handle)
    {
        if (handle == nint.Zero)
        {
            return null;
        }

        nint ptr;
        try
        {
            ptr = mumbo_voice_audio_mix_status_json(handle);
        }
        catch (EntryPointNotFoundException)
        {
            return null;
        }
        catch (DllNotFoundException)
        {
            return null;
        }

        return ReadAndFreeNativeString(ptr);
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
