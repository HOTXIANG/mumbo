/*
 * Mumbo Core C ABI Header
 *
 * Shared Rust core library (core/crates/mumbo-core) exposed for native desktop
 * clients (Windows WinUI 3 via P/Invoke and other C ABI callers).
 *
 * Ownership rules:
 * - mumbo_core_version() and mumbo_core_sniff_image_mime() return static
 *   NUL-terminated UTF-8 strings (or NULL); DO NOT free them.
 * - All other non-null char* return values (mumbo_core_build_channel_tree_json,
 *   mumbo_core_flatten_channel_tree_json, mumbo_core_filter_channel_tree_json,
 *   mumbo_core_validate_channel_switch_json, mumbo_core_parse_deep_link_json,
 *   mumbo_core_mcp_handle_json) are heap-allocated by Rust and MUST be released
 *   with mumbo_core_free_string().
 * - Opaque ClientMcpHandle* pointers returned by mumbo_core_mcp_create() MUST
 *   be released with mumbo_core_mcp_destroy().
 * - Voice-handle VAD/PTT controls (mumbo_voice_set_vad_config,
 *   mumbo_voice_set_ptt_active) are exported by libmumbo_voice and declared in
 *   core/crates/mumbo-voice/include/mumbo_voice.h.
 *
 * License: Apache-2.0
 */

#ifndef MUMBO_CORE_H
#define MUMBO_CORE_H

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

#define MUMBO_CORE_OK 0
#define MUMBO_CORE_ERR_NULL (-1)
#define MUMBO_CORE_ERR_EXHAUSTED (-2)
#define MUMBO_CORE_ERR_INTERNAL (-5)

/**
 * Returns the static crate version string as a NUL-terminated UTF-8 pointer.
 * The caller must NOT free the returned pointer.
 */
const char *mumbo_core_version(void);

/**
 * Parses a JSON ChannelsResponse string, builds the deterministic hierarchical
 * channel tree sorted by (position, name, id), and returns a heap-allocated JSON
 * array of ChannelNode objects.
 *
 * Returns NULL on null input, invalid UTF-8, or malformed JSON.
 * Free non-null results with mumbo_core_free_string().
 */
char *mumbo_core_build_channel_tree_json(const char *channels_response_json);

/**
 * Parses a JSON ChannelsResponse string, builds and flattens the hierarchical
 * channel tree in pre-order traversal with depth information, and returns a
 * heap-allocated JSON array of FlatChannelEntry objects.
 *
 * Returns NULL on null input, invalid UTF-8, or malformed JSON.
 * Free non-null results with mumbo_core_free_string().
 */
char *mumbo_core_flatten_channel_tree_json(const char *channels_response_json);

/**
 * Parses a JSON ChannelsResponse string, builds the deterministic hierarchical
 * channel tree sorted by (position, name, id), filters it case-insensitively
 * by channel name, description, or participant terms (preserving matching
 * ancestor paths), and returns a heap-allocated JSON array of ChannelNode
 * objects.
 *
 * Passing NULL or an empty string for query_utf8 returns the full tree.
 * Passing NULL or an empty string for participant_terms_json treats the
 * participant map as empty; otherwise it must be a JSON object mapping channel
 * IDs to string arrays.
 *
 * Returns NULL on null/invalid channels_response_json, invalid UTF-8 in any
 * argument, or malformed JSON.
 * Free non-null results with mumbo_core_free_string().
 */
char *mumbo_core_filter_channel_tree_json(
    const char *channels_response_json,
    const char *query_utf8,
    const char *participant_terms_json
);

/**
 * Frees a string previously returned by an allocating mumbo_core_* function.
 * Passing NULL is a safe no-op. Each non-null pointer must be freed at most once.
 */
void mumbo_core_free_string(char *ptr);

/**
 * Opaque handle owning a thread-safe ClientMcpServer instance.
 */
typedef struct ClientMcpHandle ClientMcpHandle;

/**
 * Creates a new client MCP debug bridge handle for the given platform label.
 * Passing NULL or an empty string defaults the platform label to "desktop".
 *
 * Free non-null handles with mumbo_core_mcp_destroy().
 */
ClientMcpHandle *mumbo_core_mcp_create(const char *platform);

/**
 * Dispatches a JSON-RPC 2.0 MCP request string against handle.
 *
 * Returns NULL on null pointers, invalid UTF-8, or JSON-RPC notifications
 * that require no reply. Free non-null results with mumbo_core_free_string().
 */
char *mumbo_core_mcp_handle_json(ClientMcpHandle *handle, const char *request_json);

/**
 * Computes the deterministic reconnect backoff delay in milliseconds for a
 * 1-based retry attempt using bounded exponential backoff with symmetric jitter.
 *
 * Non-finite (NaN / Inf) or negative parameters are sanitized fail-safe:
 * - base_delay_ms: negative or non-finite -> 0.0
 * - multiplier: < 1.0 or non-finite -> 1.0
 * - max_delay_ms: negative or non-finite -> sanitized base_delay_ms
 * - jitter_fraction: clamped to [0.0, 1.0] (non-finite -> 0.0)
 * - jitter_unit: clamped to [0.0, 1.0] (NaN -> 0.5)
 *
 * Returns MUMBO_CORE_OK (0) on success and writes the delay to *out_delay_ms,
 * MUMBO_CORE_ERR_NULL (-1) if out_delay_ms is NULL,
 * MUMBO_CORE_ERR_EXHAUSTED (-2) if attempt == 0 or attempt > max_attempts, or
 * MUMBO_CORE_ERR_INTERNAL (-5) if an internal panic is caught.
 */
int32_t mumbo_core_next_reconnect_delay_ms(
    double base_delay_ms,
    double multiplier,
    double max_delay_ms,
    uint32_t max_attempts,
    double jitter_fraction,
    uint32_t attempt,
    double jitter_unit,
    uint64_t *out_delay_ms
);

/**
 * Validates a JSON mumbo.channel.switch RPC payload against required fields,
 * TTL (0, 60s], expiry, room match, ws/wss origin match, and replay history.
 *
 * Returns a heap-allocated JSON ChannelSwitchAck string (strictly redacted;
 * never contains the raw JWT token). Free non-null results with
 * mumbo_core_free_string().
 *
 * Passing NULL or an empty string for active_room_name skips room matching.
 * Passing NULL or an empty string for active_server_url skips origin matching.
 * Passing NULL or an empty string for seen_request_ids_json skips prior replay
 * history; otherwise it must be a JSON array of previously accepted request_id
 * strings.
 *
 * Returns NULL on null payload_json, invalid UTF-8 in any non-null argument,
 * malformed seen_request_ids_json, or internal panic.
 */
char *mumbo_core_validate_channel_switch_json(
    const char *payload_json,
    const char *active_room_name,
    const char *active_server_url,
    int64_t now_unix_ms,
    const char *seen_request_ids_json
);

/**
 * Parses and validates a dual-track Mumbo deep link (`mumbo://join?...` or
 * `https://<host>/join?...`) and returns a heap-allocated JSON
 * DeepLinkParseResult string (strictly redacted; never echoes rejected secret
 * values or raw URLs).
 *
 * Returns NULL on null pointer, invalid UTF-8, or internal panic.
 * Free non-null results with mumbo_core_free_string().
 */
char *mumbo_core_parse_deep_link_json(const char *raw_url_utf8);

/**
 * Validates whether id_utf8 matches the canonical attachment ID format
 * (^att_[0-9a-f]{32}$, lowercase hex only).
 *
 * Returns false on NULL pointers, invalid UTF-8, malformed IDs, or internal panic.
 */
bool mumbo_core_validate_attachment_id(const char *id_utf8);

/**
 * Sniffs the image MIME type from raw magic bytes and returns a static
 * NUL-terminated UTF-8 string ("image/png", "image/jpeg", "image/webp",
 * or "image/gif").
 *
 * Returns NULL for NULL pointers, empty/truncated/unrecognized buffers,
 * lengths exceeding PTRDIFF_MAX/isize::MAX, SVG/HTML/executables, or internal
 * panic. The caller must NOT free the returned pointer.
 */
const char *mumbo_core_sniff_image_mime(const uint8_t *data, size_t len);

/**
 * Destroys a handle previously returned by mumbo_core_mcp_create().
 * Passing NULL is a safe no-op. Each non-null handle must be destroyed at most once.
 */
void mumbo_core_mcp_destroy(ClientMcpHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* MUMBO_CORE_H */
