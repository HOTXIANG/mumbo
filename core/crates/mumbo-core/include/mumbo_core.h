/*
 * Mumbo Core C ABI Header
 *
 * Shared Rust core library (core/crates/mumbo-core) exposed for native desktop
 * clients (Windows WinUI 3 via P/Invoke and other C ABI callers).
 *
 * Ownership rules:
 * - mumbo_core_version() returns a static NUL-terminated UTF-8 string; DO NOT free it.
 * - All other non-null char* return values are heap-allocated by Rust and MUST be
 *   released with mumbo_core_free_string().
 *
 * License: Apache-2.0
 */

#ifndef MUMBO_CORE_H
#define MUMBO_CORE_H

#ifdef __cplusplus
extern "C" {
#endif

/**
 * Returns the static crate version string as a NUL-terminated UTF-8 pointer.
 * The caller must NOT free the returned pointer.
 */
const char *mumbo_core_version(void);

/**
 * Parses a JSON ChannelsResponse string, builds the deterministic hierarchical
 * channel tree sorted by (position, name), and returns a heap-allocated JSON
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
 * Frees a string previously returned by an allocating mumbo_core_* function.
 * Passing NULL is a safe no-op. Each non-null pointer must be freed at most once.
 */
void mumbo_core_free_string(char *ptr);

#ifdef __cplusplus
}
#endif

#endif /* MUMBO_CORE_H */
