#ifndef MUMBO_VOICE_H
#define MUMBO_VOICE_H

#include <stdbool.h>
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
 * Frees a string returned by mumbo_voice_state_json.
 * Safe to call with NULL.
 */
void mumbo_voice_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* MUMBO_VOICE_H */
