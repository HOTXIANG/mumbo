#ifndef MUMBO_VOICE_H
#define MUMBO_VOICE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

/** Opaque handle owning a mumbo-voice transport session. */
typedef struct MumboVoiceHandle MumboVoiceHandle;

#define MUMBO_VOICE_OK 0
#define MUMBO_VOICE_ERR_NULL (-1)
#define MUMBO_VOICE_ERR_UTF8 (-2)
#define MUMBO_VOICE_ERR_JSON (-3)
#define MUMBO_VOICE_ERR_TRANSPORT (-4)
#define MUMBO_VOICE_ERR_INTERNAL (-5)
#define MUMBO_VOICE_ERR_INVALID_ARG (-6)
#define MUMBO_VOICE_ERR_RPC_REJECTED (-7)
#define MUMBO_VOICE_NO_FRAME             1
#define MUMBO_VOICE_ERR_LIMIT           (-8)
#define MUMBO_VOICE_ERR_BUFFER_TOO_SMALL (-9)

/** SFrame E2EE key input modes aligned across SDKs. */
#define MUMBO_VOICE_E2EE_INPUT_PASSPHRASE 0 /* PBKDF2 */
#define MUMBO_VOICE_E2EE_INPUT_RAW_BYTES  1 /* HKDF */

/**
 * Returns a static NUL-terminated version string.
 * Do NOT pass the returned pointer to mumbo_voice_free_string.
 */
const char *mumbo_voice_version(void);

/**
 * Creates a new voice transport handle.
 * Caller must release it with mumbo_voice_destroy.
 */
MumboVoiceHandle *mumbo_voice_create(void);

/**
 * Destroys a handle created by mumbo_voice_create.
 * Safe to call with NULL.
 */
void mumbo_voice_destroy(MumboVoiceHandle *handle);

/**
 * Connects using a UTF-8 JSON payload describing VoiceJoinParams
 * (url, token, channel_id, room_name, identity, display_name, optional options).
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_connect(MumboVoiceHandle *handle, const char *token_json);

/**
 * Disconnects the active voice session.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_disconnect(MumboVoiceHandle *handle);

/**
 * Updates the local microphone mute state.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_set_muted(MumboVoiceHandle *handle, bool muted);

/**
 * Updates the local output deafen state.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_set_deafened(MumboVoiceHandle *handle, bool deafened);

/**
 * Updates whether the local client is actively transmitting audio (PTT / VAD).
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_set_transmitting(MumboVoiceHandle *handle, bool transmitting);

/**
 * Updates the dual-threshold VAD hysteresis configuration on handle.
 * Out-of-range and non-finite (NaN / Inf) parameters are safely clamped:
 * - lower_threshold / upper_threshold clamped to [0.0, 1.0] with upper >= lower
 * - hold_duration_ms finite and positive, otherwise 0.0
 * - min_attack_frames clamped to >= 1
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_set_vad_config(
    MumboVoiceHandle *handle,
    float lower_threshold,
    float upper_threshold,
    double hold_duration_ms,
    uint32_t min_attack_frames
);

/**
 * Updates Push-to-Talk active state on handle, enforcing deafened => muted and
 * blocking transmission while disconnected or muted.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_set_ptt_active(MumboVoiceHandle *handle, bool active);

/**
 * Returns a heap-allocated NUL-terminated JSON snapshot of the session state.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_state_json(MumboVoiceHandle *handle);

/**
 * Installs SFrame E2EE key material for the shared key slot (participant_id == NULL
 * or empty) or a specific participant.
 * input_mode: MUMBO_VOICE_E2EE_INPUT_PASSPHRASE (0, PBKDF2) or
 *             MUMBO_VOICE_E2EE_INPUT_RAW_BYTES  (1, HKDF).
 * Returns 0 on success, non-zero on error. Key bytes are never logged or echoed.
 */
int32_t mumbo_voice_set_e2ee_key(
    MumboVoiceHandle *handle,
    const char *participant_id,
    int32_t key_index,
    const uint8_t *key_ptr,
    size_t key_len,
    int32_t input_mode
);

/**
 * Rotates SFrame E2EE key material. Pass key_index < 0 to auto-advance
 * (current_index + 1) % key_ring_size.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_rotate_e2ee_key(
    MumboVoiceHandle *handle,
    const char *participant_id,
    int32_t key_index,
    const uint8_t *key_ptr,
    size_t key_len,
    int32_t input_mode
);

/**
 * Advances the SFrame ratchet for the shared slot (participant_id == NULL or empty)
 * or a specific participant. Pass key_index < 0 to ratchet the current key index.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_ratchet_e2ee_key(
    MumboVoiceHandle *handle,
    const char *participant_id,
    int32_t key_index
);

/**
 * Clears and volatile-zeroizes all held SFrame E2EE key material on handle.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_clear_e2ee_keys(MumboVoiceHandle *handle);

/**
 * Returns a heap-allocated NUL-terminated JSON snapshot of available audio
 * input/output devices and currently selected IDs (AudioDeviceList).
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_list_audio_devices_json(MumboVoiceHandle *handle);

/**
 * Selects the preferred audio input (microphone) device by UTF-8 device ID.
 * Passing NULL or an empty string resets to the system default device.
 * Returns 0 on success, MUMBO_VOICE_ERR_NULL if handle is NULL,
 * MUMBO_VOICE_ERR_UTF8 on invalid UTF-8, or MUMBO_VOICE_ERR_TRANSPORT on error.
 */
int32_t mumbo_voice_set_input_device(MumboVoiceHandle *handle, const char *device_id);

/**
 * Selects the preferred audio output (speaker/headset) device by UTF-8 device ID.
 * Passing NULL or an empty string resets to the system default device.
 * Returns 0 on success, MUMBO_VOICE_ERR_NULL if handle is NULL,
 * MUMBO_VOICE_ERR_UTF8 on invalid UTF-8, or MUMBO_VOICE_ERR_TRANSPORT on error.
 */
int32_t mumbo_voice_set_output_device(MumboVoiceHandle *handle, const char *device_id);

/**
 * Returns a heap-allocated NUL-terminated JSON snapshot of AudioQoSStats
 * (rtt_ms, jitter_ms, packet_loss_pct, bitrate_kbps, frames_lost).
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or no QoS sample is available.
 */
char *mumbo_voice_qos_json(MumboVoiceHandle *handle);

/**
 * Turns microphone noise suppression on or off, now and for later sessions on
 * this handle. Returns MUMBO_VOICE_OK (0) on success, MUMBO_VOICE_ERR_NULL (-1)
 * if handle is NULL, or MUMBO_VOICE_ERR_INTERNAL (-5) on internal error.
 */
int32_t mumbo_voice_set_noise_suppression(
    MumboVoiceHandle *handle,
    bool enabled
);

/**
 * Returns a heap-allocated NUL-terminated JSON snapshot describing which noise
 * suppressor is processing microphone audio right now:
 *   { "active_backend": "rnnoise"|"webrtc"|"none",
 *     "bypass_reason": "none"|"disabled"|"music_mode"|"not_capturing"|"not_included"|"unsupported_format"|"cpu_budget_exceeded"|"runtime_error",
 *     "rtf_ema": float,
 *     "frames_processed": uint64,
 *     "sample_rate_hz": uint32 }
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_noise_suppression_status_json(MumboVoiceHandle *handle);

/**
 * Sets the desktop audio session role ("non_ducking_media" or
 * "system_call_mode") on handle.
 * Returns MUMBO_VOICE_OK (0) on success, MUMBO_VOICE_ERR_NULL (-1) if handle
 * or role_name is NULL, MUMBO_VOICE_ERR_UTF8 (-2) on invalid UTF-8,
 * MUMBO_VOICE_ERR_INVALID_ARG (-6) on unsupported role names, or
 * MUMBO_VOICE_ERR_TRANSPORT / MUMBO_VOICE_ERR_INTERNAL on failure.
 */
int32_t mumbo_voice_set_audio_role(
    MumboVoiceHandle *handle,
    const char *role_name
);

/**
 * Returns a heap-allocated NUL-terminated strictly redacted JSON snapshot of
 * AudioRoleStatus:
 *   { "audio_role": "non_ducking_media"|"system_call_mode",
 *     "applied_mechanism": string,
 *     "linux_pre_adm_env_applied": bool,
 *     "windows_endpoint_pinned": bool,
 *     "active_aec_mode": "none"|"software_aec3"|"hardware",
 *     "effective_echo_cancellation": bool }
 * Privacy guarantee: contains only enum, boolean, and static mechanism fields;
 * NEVER emits full environment variables, OS user paths, device IDs, or tokens.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_audio_role_status_json(MumboVoiceHandle *handle);

/**
 * Validates an inbound mumbo.channel.switch RPC payload and enqueues accepted
 * commands for mumbo_voice_poll_channel_switch_json.
 * If out_ack_json is non-NULL, receives a heap-allocated redacted ChannelSwitchAck
 * JSON string (caller must free with mumbo_voice_free_string).
 * Returns MUMBO_VOICE_OK (0) when accepted, MUMBO_VOICE_ERR_RPC_REJECTED (-7)
 * when rejected by validation, or another negative error code on failure.
 */
int32_t mumbo_voice_handle_channel_switch_rpc(
    MumboVoiceHandle *handle,
    const char *caller_identity,
    const char *rpc_request_id,
    const char *payload_json,
    int64_t now_unix_ms,
    char **out_ack_json
);

/**
 * Pops and returns the next validated inbound mumbo.channel.switch command as a
 * heap-allocated NUL-terminated JSON string, zeroizing the internal copy.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or no command is pending.
 */
char *mumbo_voice_poll_channel_switch_json(MumboVoiceHandle *handle);

/**
 * Starts or supersedes a client-initiated warm channel switch transition
 * (latest-wins). Never accepts JWTs or E2EE keys.
 * Returns the assigned monotonic switch_generation (>= 1), or 0 on NULL handle,
 * NULL/empty target_channel_id or target_room_name, invalid UTF-8, or internal
 * error. target_server_url may be NULL or empty (treated as cross-server).
 */
uint64_t mumbo_voice_switch_begin(
    MumboVoiceHandle *handle,
    const char *target_channel_id,
    const char *target_room_name,
    const char *target_server_url
);

/**
 * Commits a generation-fenced channel switch using the same UTF-8 JSON schema
 * as mumbo_voice_connect (url, token, channel_id, room_name, identity,
 * display_name, optional options). The token string is zeroized on every exit
 * path. Stale or cancelled generations return MUMBO_VOICE_OK (0) as a safe
 * no-op without touching the active room.
 */
int32_t mumbo_voice_switch_connect(
    MumboVoiceHandle *handle,
    uint64_t generation,
    const char *token_json
);

/**
 * Cancels the active in-flight channel switch when generation == 0 or matches
 * the active switch_generation (transitioning back to idle). Stale generations
 * return MUMBO_VOICE_OK (0) as a safe no-op.
 */
int32_t mumbo_voice_switch_cancel(MumboVoiceHandle *handle, uint64_t generation);

/**
 * Returns a heap-allocated NUL-terminated strictly redacted JSON snapshot
 * matching ChannelSwitchTransitionSnapshot.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_switch_status_json(MumboVoiceHandle *handle);

/**
 * Enables or disables local SPSC ring-buffer audio loopback monitoring.
 * Works both offline and online. Entering local loopback immediately pauses
 * normal channel uplink. Safe to call with NULL handle.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_set_loopback_local(MumboVoiceHandle *handle, bool enabled);

/**
 * Starts dual-identity LiveKit SFU server audio loopback using a UTF-8 JSON
 * payload describing ServerLoopbackParams (session_id, room_name, url,
 * publisher_token, subscriber_token, publisher_identity, subscriber_identity,
 * optional audio_profile). Immediately pauses normal channel uplink.
 * Raw tokens and room_name are never echoed in state JSON or error logs.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_start_server_loopback(MumboVoiceHandle *handle, const char *params_json);

/**
 * Stops any active local or server audio loopback monitoring session and
 * resumes normal channel uplink gating. Idempotent and safe to call with NULL.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_stop_loopback(MumboVoiceHandle *handle);

/**
 * Sets loopback monitoring playback gain in [0.0, 1.0].
 * Out-of-range values are clamped; NaN falls back to 0.8 (80%).
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_set_loopback_gain(MumboVoiceHandle *handle, float gain);

/**
 * Acquires a local-only microphone preview lease (zero room uplink).
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_start_local_mic_preview(MumboVoiceHandle *handle);

/**
 * Releases a local-only microphone preview lease.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_stop_local_mic_preview(MumboVoiceHandle *handle);

/**
 * Returns whether a local-only microphone preview lease is currently active.
 * Returns false if handle is NULL.
 */
bool mumbo_voice_is_local_mic_preview_active(MumboVoiceHandle *handle);

/**
 * Returns the latest normalized local-only microphone preview level in [0.0, 1.0].
 * Returns 0.0 if handle is NULL or preview is inactive.
 */
float mumbo_voice_local_mic_preview_level(MumboVoiceHandle *handle);

/**
 * Returns the latest pre-mute normalized local input monitor level in [0.0, 1.0],
 * matching the `local_input_monitor_level` field in mumbo_voice_state_json.
 *
 * Unlike the uplink-gated `local_audio_level` field (strictly 0.0 when
 * disconnected, muted, deafened, or not transmitting), this monitor stays live
 * while muted or deafened when pre-mute capture/monitor frames are observed,
 * and returns 0.0 when disconnected, silent, or stale.
 *
 * Never leaves the local process and never affects uplink transmission,
 * set_local_pub_muted, is_speaking, or local_audio_level.
 * Returns 0.0 if handle is NULL, disconnected, silent, or the lock is poisoned.
 */
float mumbo_voice_local_input_monitor_level(MumboVoiceHandle *handle);

/**
 * Returns the latest pre-mute local input monitor level in calibrated dBFS
 * ([-60.0, 0.0]), matching the `local_input_monitor_dbfs` field in
 * mumbo_voice_state_json and mumbo_voice_local_input_monitor_level.
 *
 * Never leaves the local process and never affects uplink transmission,
 * set_local_pub_muted, is_speaking, or local_audio_level.
 * Returns -60.0 if handle is NULL, disconnected, silent, or the lock is poisoned.
 */
float mumbo_voice_local_input_monitor_dbfs(MumboVoiceHandle *handle);

/**
 * Feeds a host-observed pre-mute normalized input level into the local-only
 * input monitor meter (non-finite NaN/Inf sanitized to 0.0; finite values
 * clamped to [0.0, 1.0]).
 *
 * Never leaves the local process and never affects uplink audio,
 * set_local_pub_muted, is_speaking, or local_audio_level.
 * Returns MUMBO_VOICE_OK (0) on success, MUMBO_VOICE_ERR_INVALID_ARG (-6) if
 * handle is NULL, or MUMBO_VOICE_ERR_INTERNAL (-5) on internal error.
 */
int32_t mumbo_voice_observe_local_input_monitor_level(
    MumboVoiceHandle *handle,
    float raw_level
);

/**
 * Feeds a host-observed pre-mute PCM16 frame into the local-only input monitor
 * meter (zero heap allocation, lock-free meter update).
 *
 * Sample counts above 48000 (1 s at 48 kHz mono) are rejected with
 * MUMBO_VOICE_ERR_INVALID_ARG (-6) to prevent runaway reads.
 * Never leaves the local process and never affects uplink audio,
 * set_local_pub_muted, is_speaking, or local_audio_level.
 * Returns MUMBO_VOICE_OK (0) on success, MUMBO_VOICE_ERR_NULL (-1) if handle
 * or samples_ptr is NULL, MUMBO_VOICE_ERR_INVALID_ARG (-6) if sample_count
 * exceeds the frame cap, or MUMBO_VOICE_ERR_INTERNAL (-5) on internal error.
 */
int32_t mumbo_voice_observe_local_input_monitor_pcm_i16(
    MumboVoiceHandle *handle,
    const int16_t *samples_ptr,
    size_t sample_count
);

/**
 * Returns a heap-allocated NUL-terminated JSON snapshot matching LiveTracksSnapshot.
 * Never contains JWTs, room join tokens, or WHIP stream keys.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_live_tracks_json(MumboVoiceHandle *handle);

/**
 * Explicitly subscribes or unsubscribes a remote video track by TrackSid
 * (on-demand viewing). Enforces a maximum of 2 concurrently subscribed remote
 * video tracks; attempting a 3rd returns MUMBO_VOICE_ERR_LIMIT (-8).
 * Returns MUMBO_VOICE_OK (0) on success, negative error code on failure.
 */
int32_t mumbo_voice_set_video_track_subscribed(
    MumboVoiceHandle *handle,
    const char *track_sid,
    bool subscribed
);

/**
 * Polls the latest decoded frame for a subscribed remote video track into a
 * caller-owned tightly-packed RGBA8888 (byte order [R, G, B, A]) buffer.
 * Returns:
 *   MUMBO_VOICE_OK (0)                    when a new frame was copied;
 *   MUMBO_VOICE_NO_FRAME (1)              when no new frame is available;
 *   MUMBO_VOICE_ERR_BUFFER_TOO_SMALL (-9) when dst_len < height * stride
 *                                         (out_width/out_height/out_stride populated);
 *   negative MUMBO_VOICE_ERR_*            on NULL/UTF-8/invalid-arg/internal error.
 * out_width, out_height, out_stride, and out_timestamp_us may be NULL.
 */
int32_t mumbo_voice_poll_video_frame_rgba(
    MumboVoiceHandle *handle,
    const char *track_sid,
    uint8_t *dst_ptr,
    size_t dst_len,
    uint32_t *out_width,
    uint32_t *out_height,
    uint32_t *out_stride,
    int64_t *out_timestamp_us
);

/**
 * Sets independent playback gain for a screen_share_audio / WHIP audio track
 * without altering remote microphone volume or global deafen state.
 * - track_sid == NULL or "" updates default_screen_audio_volume for all
 *   current and future screen_share_audio / WHIP audio tracks.
 * - volume is clamped to [0.0, 1.0]; NaN/non-finite falls back to 1.0.
 * - volume <= 0.001 hard-mutes the underlying RemoteAudioTrack (disable()).
 * Returns MUMBO_VOICE_OK (0) on success, negative error code on failure.
 */
int32_t mumbo_voice_set_screen_audio_volume(
    MumboVoiceHandle *handle,
    const char *track_sid,
    float volume
);

/**
 * Enables or disables local screen-share video publishing (track 1).
 * preset_json: optional UTF-8 JSON matching ScreenSharePublishConfig:
 *   { "preset": "720p30" | "1080p60", "include_cursor": bool, "source_id": u64|null }
 * Pass NULL or "" to use default "720p30" (or when enabled == false).
 * Fails closed when VoiceMediaOptions.allow_screen_share is false, disconnected,
 * or platform DesktopCapturer is unavailable.
 * Returns MUMBO_VOICE_OK (0) on success, negative error code on failure.
 */
int32_t mumbo_voice_set_screen_share_enabled(
    MumboVoiceHandle *handle,
    bool enabled,
    const char *preset_json
);

/**
 * Connects an independent secondary Live-Stream room on a split media node
 * using a UTF-8 JSON payload describing StreamRoomJoinParams
 * (url, token, room_name, plus optional channel_id, stream_node_id,
 * stream_node_region, identity, display_name, role).
 * Never starts microphone capture; preserves the active primary voice session
 * on failure and scrubs token on every exit path.
 * Returns MUMBO_VOICE_OK (0) on success, negative error code on failure.
 */
int32_t mumbo_voice_connect_stream_room(
    MumboVoiceHandle *handle,
    const char *token_json
);

/**
 * Disconnects the secondary Live-Stream room without disturbing the active
 * primary voice session. Idempotent when already disconnected.
 * Returns MUMBO_VOICE_OK (0) on success, negative error code on failure.
 */
int32_t mumbo_voice_disconnect_stream_room(MumboVoiceHandle *handle);

/**
 * Returns a heap-allocated NUL-terminated strictly redacted JSON snapshot
 * matching StreamRoomStatusSnapshot:
 *   { "state": ..., "stream_split": bool, "stream_node_id": string|null,
 *     "stream_node_region": string|null, "room_name": string|null,
 *     "last_error": string|null }
 * Never contains JWTs, stream keys, or URL query strings.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_stream_room_status_json(MumboVoiceHandle *handle);

/**
 * Frees a string returned by mumbo_voice_state_json, mumbo_voice_qos_json,
 * mumbo_voice_noise_suppression_status_json,
 * mumbo_voice_audio_role_status_json,
 * mumbo_voice_list_audio_devices_json, mumbo_voice_poll_channel_switch_json,
 * mumbo_voice_switch_status_json, mumbo_voice_handle_channel_switch_rpc,
 * mumbo_voice_live_tracks_json, mumbo_voice_stream_room_status_json,
 * mumbo_voice_audio_mix_poll_actions_json, mumbo_voice_audio_mix_status_json,
 * mumbo_voice_bvc_voiceprint_status_json, or mumbo_voice_bvc_runtime_status_json.
 * Safe to call with NULL.
 */
void mumbo_voice_free_string(char *ptr);

/**
 * Starts a local 5-10 s BVC L2a voiceprint enrollment session.
 * model_id: optional UTF-8 model kind/id (NULL or empty uses configured default).
 * store_dir: optional UTF-8 local directory path (NULL uses platform default).
 * Privacy guarantee: voiceprints stay strictly on-device (0600 on Unix), are
 * never uploaded, and are never logged. No directory or file is created until
 * mumbo_voice_bvc_enrollment_finalize succeeds.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_bvc_enrollment_start(
    MumboVoiceHandle *handle,
    const char *model_id,
    const char *store_dir
);

/**
 * Appends mono 48 kHz PCM16 capture samples to the active enrollment session.
 * Raw PCM samples are held strictly in memory, capped at 10 s, and
 * volatile-zeroized on finalize, cancel, delete, or handle destroy.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_bvc_enrollment_push_pcm16(
    MumboVoiceHandle *handle,
    const int16_t *pcm_ptr,
    size_t sample_count
);

/**
 * Finalizes the active enrollment session, extracts an L2-normalized embedding
 * on-device, unconditionally zeroizes buffered raw PCM, and persists the
 * voiceprint atomically with owner-only permissions (0600 on Unix).
 * Pass now_unix_ms == 0 to use the current system wall-clock timestamp.
 * Privacy guarantee: vector bytes never leave the device and are never logged.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_bvc_enrollment_finalize(
    MumboVoiceHandle *handle,
    uint64_t now_unix_ms
);

/**
 * Cancels any active BVC L2a enrollment session and volatile-zeroizes all
 * buffered raw PCM immediately. Idempotent.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_bvc_enrollment_cancel(MumboVoiceHandle *handle);

/**
 * Returns a heap-allocated NUL-terminated strictly redacted JSON object:
 *   { "enrolled": bool, "model_id": string|null, "duration_ms": u64, "updated_at_ms": u64 }
 * Privacy guarantee: NEVER contains embedding floats, raw file bytes, or
 * private absolute file paths.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_bvc_voiceprint_status_json(MumboVoiceHandle *handle);

/**
 * Cancels active enrollment, volatile-zeroizes in-memory embedding data, and
 * zero-overwrites + deletes the local persisted voiceprint file.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_bvc_voiceprint_delete(MumboVoiceHandle *handle);

/**
 * Updates sanitized BVC L2a cosine gate configuration from a UTF-8 JSON object
 * describing VoiceprintGateConfig.
 * Non-finite and out-of-range numeric fields are sanitized fail-safe.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_bvc_set_l2a_config(
    MumboVoiceHandle *handle,
    const char *config_json
);

/**
 * Sets the requested voice enhancement tier ("off", "fallback", "standard",
 * "studio_ai", "voice_lock_bvc", or "voice_isolation_pro_tse") and optional
 * hi_res_bypass flag.
 * Returns 0 on success, non-zero on error.
 */
int32_t mumbo_voice_bvc_set_tier(
    MumboVoiceHandle *handle,
    const char *tier_name,
    bool hi_res_bypass
);

/**
 * Returns a heap-allocated NUL-terminated strictly redacted JSON object:
 *   { "requested_tier": string, "active_tier": string, "degraded": bool,
 *     "degrade_count": u64, "rtf_ema": f32, "bypass_reason": string,
 *     "fallback_reason": string|null, "enrolled": bool }
 * Privacy guarantee: NEVER contains embedding floats, raw file bytes, or
 * private absolute file paths.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_bvc_runtime_status_json(MumboVoiceHandle *handle);

/**
 * Configures server-side mixed downlink audio (ADR-0009) from a UTF-8 JSON
 * object containing TokenAudioMixConfig fields (`mode`, `reason`,
 * `mixer_identity`, `mix_track_name`, `sample_rate_hz`, `channels`),
 * `e2ee_active`, optional `has_e2ee_key`, optional `own_identity`, optional
 * `server_audio_mix_supported`, and an optional initial `speakers` map
 * (`{ "<identity>": { "volume": 0.0..3.0, "muted": bool, "split": bool } }`)
 * for persisted per-user preference hydration on join.
 * Never accepts or logs tokens or join secrets.
 * Returns MUMBO_VOICE_OK (0) on success, MUMBO_VOICE_ERR_NULL (-1) on NULL,
 * MUMBO_VOICE_ERR_UTF8 (-2) on invalid UTF-8, MUMBO_VOICE_ERR_JSON (-3) on
 * malformed JSON, MUMBO_VOICE_ERR_INVALID_ARG (-6) on validation failure, or
 * negative MUMBO_VOICE_ERR_* on transport/internal failure.
 */
int32_t mumbo_voice_audio_mix_configure_json(
    MumboVoiceHandle *handle,
    const char *config_json
);

/**
 * Feeds an audio-mix coordinator event as a UTF-8 JSON object tagged with
 * `"type"` (`"set_mode"`, `"hydrate_speaker_preferences"`,
 * `"remote_participant_joined"`, `"remote_participant_left"`,
 * `"request_split"`, `"request_refold"`, `"set_speaker_volume"`,
 * `"set_speaker_muted"`, `"preferences_acked"`, `"mixer_presence"`,
 * `"mix_track_published"`, `"mix_track_subscribed"`,
 * `"mix_track_unsubscribed"`, `"mix_track_unpublished"`,
 * `"direct_track_subscribed"`, `"direct_track_unsubscribed"`, `"tick"`, or
 * `"configure"`).
 * Returns MUMBO_VOICE_OK (0) on success, MUMBO_VOICE_ERR_NULL (-1) on NULL,
 * MUMBO_VOICE_ERR_UTF8 (-2) on invalid UTF-8, MUMBO_VOICE_ERR_JSON (-3) on
 * malformed JSON, MUMBO_VOICE_ERR_INVALID_ARG (-6) on invalid preferences, or
 * negative MUMBO_VOICE_ERR_* on transport/internal failure.
 */
int32_t mumbo_voice_audio_mix_event_json(
    MumboVoiceHandle *handle,
    const char *event_json
);

/**
 * Drains pending AudioMixAction items queued by the coordinator and returns a
 * heap-allocated NUL-terminated JSON array ("[]" when empty).
 * Never contains JWTs, room join tokens, or secrets.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_audio_mix_poll_actions_json(MumboVoiceHandle *handle);

/**
 * Returns a heap-allocated NUL-terminated strictly redacted JSON snapshot
 * matching AudioMixStatus:
 *   { "requested_mode": "mixed"|"direct", "effective_mode": "mixed"|"direct",
 *     "reason": string, "split_identities": string[],
 *     "pending_revision": u64|null, "applied_revision": u64 }
 * Never contains JWTs, room join tokens, or private URLs.
 * Caller must release the returned pointer with mumbo_voice_free_string.
 * Returns NULL if handle is NULL or serialization fails.
 */
char *mumbo_voice_audio_mix_status_json(MumboVoiceHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* MUMBO_VOICE_H */
