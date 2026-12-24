/*
 * Mumbo Core C ABI Header
 *
 * Shared Rust core library (core/crates/mumbo-core) exposed for native desktop
 * clients (Windows WinUI 3 via P/Invoke and other C ABI callers).
 *
 * Ownership rules:
 * - mumbo_core_version() returns a static NUL-terminated UTF-8 string; DO NOT free it.
 * - All other non-null char* return values (mumbo_core_build_channel_tree_json,
 *   mumbo_core_flatten_channel_tree_json, mumbo_core_filter_channel_tree_json,
 *   mumbo_core_mcp_handle_json) are heap-allocated by Rust and MUST be released
 *   with mumbo_core_free_string().
 * - Opaque ClientMcpHandle* pointers returned by mumbo_core_mcp_create() MUST
 *   be released with mumbo_core_mcp_destroy().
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
 * Destroys a handle previously returned by mumbo_core_mcp_create().
 * Passing NULL is a safe no-op. Each non-null handle must be destroyed at most once.
 */
void mumbo_core_mcp_destroy(ClientMcpHandle *handle);

#ifdef __cplusplus
}
#endif

#endif /* MUMBO_CORE_H */
