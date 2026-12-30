package com.mumbo.core.network

import java.util.Locale
import java.util.regex.Matcher
import java.util.regex.Pattern

/**
 * Pure-JVM diagnostics redactor aligned with Apple's `MumboLogRedactor` and
 * `ClientMcpBridge.redactDiagnosticsText`.
 *
 * Strips URL query strings, fragments, and embedded userinfo, and scrubs auth headers,
 * JWTs, secrets, cookies, stream keys, peer IDs, and DM/message body fields while preserving
 * non-secret troubleshooting keys such as `channel_id`, `token_count`, and `identity`.
 */
object DiagnosticsRedactor {
    const val REDACTED_VALUE: String = "<redacted>"

    val SENSITIVE_KEYS: Set<String> = setOf(
        "token",
        "jwt",
        "password",
        "passphrase",
        "channel_password",
        "server_password",
        "secret",
        "client_secret",
        "authorization",
        "bearer",
        "api_key",
        "apikey",
        "x_api_key",
        "access_token",
        "refresh_token",
        "session_token",
        "auth_token",
        "id_token",
        "cookie",
        "set_cookie",
        "livekit_api_secret",
        "mumbo_mcp_auth_token",
        "mumbo_admin_bootstrap_token",
        "stream_key",
        "whip_stream_key",
        "peer_id",
        "dm_body",
        "message_body",
        "body",
        "content",
    )

    private const val KEY_ALTERNATION =
        "mumbo[_-]admin[_-]bootstrap[_-]token|" +
            "mumbo[_-]mcp[_-]auth[_-]token|" +
            "livekit[_-]api[_-]secret|" +
            "channel[_-]password|" +
            "server[_-]password|" +
            "whip[_-]stream[_-]key|" +
            "client[_-]secret|" +
            "session[_-]token|" +
            "refresh[_-]token|" +
            "access[_-]token|" +
            "message[_-]body|" +
            "authorization|" +
            "auth[_-]token|" +
            "x[_-]api[_-]key|" +
            "set[_-]cookie|" +
            "id[_-]token|" +
            "stream[_-]key|" +
            "passphrase|" +
            "dm[_-]body|" +
            "api[_-]?key|" +
            "password|" +
            "peer[_-]id|" +
            "content|" +
            "cookie|" +
            "secret|" +
            "token|" +
            "jwt|" +
            "body"

    private val EMBEDDED_URL_PATTERN: Pattern = Pattern.compile(
        "(?i)(?:https?|wss?)://[^\\s\"'<>\\])]+",
    )

    private val AUTH_SCHEME_PATTERN: Pattern = Pattern.compile(
        "(?i)\\b(Bearer|Basic)\\s+([^\\s,;\"'<>\\])]+)",
    )

    private val AUTH_SCHEME_VALUE_PATTERN: Pattern = Pattern.compile(
        "(?i)^(Bearer|Basic)\\s+(.+)$",
    )

    private val UNQUOTED_COOKIE_HEADER_PATTERN: Pattern = Pattern.compile(
        "(?im)(?<![A-Za-z0-9_])(set[_-]cookie|cookie)(\\s*:\\s*)(?![\"'])([^\\r\\n]+)",
    )

    private val KV_SECRET_PATTERN: Pattern = Pattern.compile(
        "(?i)(?<![A-Za-z0-9_])($KEY_ALTERNATION)(\\s*=\\s*)(\"[^\"]*\"|'[^']*'|[^\\s&,;\"'<>\\])]+)",
    )

    private val COLON_SECRET_PATTERN: Pattern = Pattern.compile(
        "(?i)(?<![A-Za-z0-9_])([\"']?(?:$KEY_ALTERNATION)[\"']?)(\\s*:\\s*)(\"[^\"]*\"|'[^']*'|[^\\s&,;\"'<>\\])]+)",
    )

    private val JWT_PATTERN: Pattern = Pattern.compile(
        "(?<![A-Za-z0-9_-])eyJ[A-Za-z0-9_-]+={0,2}\\.[A-Za-z0-9_-]+={0,2}\\.[A-Za-z0-9_-]+={0,2}(?![A-Za-z0-9_=-])",
    )

    fun isSensitiveKey(key: String): Boolean {
        val normalized = key.trim().lowercase(Locale.US).replace('-', '_')
        return normalized in SENSITIVE_KEYS
    }

    /**
     * Strips query strings, fragments, and embedded userinfo from HTTP(S)/WS(S) URLs
     * found inside [input], preserving trailing sentence punctuation.
     */
    fun stripUrlQueryAndFragment(input: String): String {
        if (input.isEmpty() || !input.contains("://")) return input
        val matcher = EMBEDDED_URL_PATTERN.matcher(input)
        val sb = StringBuffer()
        while (matcher.find()) {
            val matched = matcher.group()
            var end = matched.length
            while (end > 0 && matched[end - 1] in charArrayOf('.', ',', ';')) {
                end -= 1
            }
            val urlPart = matched.substring(0, end)
            val trailing = matched.substring(end)
            val sanitized = if (urlPart.contains("://")) {
                redactMediaNodeUrl(urlPart)
            } else {
                urlPart
            }
            matcher.appendReplacement(sb, Matcher.quoteReplacement("$sanitized$trailing"))
        }
        matcher.appendTail(sb)
        return sb.toString()
    }

    /**
     * Applies a single redaction pass to arbitrary diagnostic text.
     */
    fun redact(input: String): String {
        if (input.isEmpty()) return input
        var out = stripUrlQueryAndFragment(input)
        out = AUTH_SCHEME_PATTERN.matcher(out).replaceAll("\$1 $REDACTED_VALUE")
        out = UNQUOTED_COOKIE_HEADER_PATTERN.matcher(out).replaceAll("\$1\$2$REDACTED_VALUE")
        out = replaceKeyValueSecrets(out, KV_SECRET_PATTERN)
        out = replaceKeyValueSecrets(out, COLON_SECRET_PATTERN)
        out = JWT_PATTERN.matcher(out).replaceAll(REDACTED_VALUE)
        return out
    }

    /**
     * Applies defense-in-depth double redaction (idempotent).
     */
    fun doubleRedact(input: String): String = redact(redact(input))

    /**
     * Redacts metadata maps, replacing sensitive keys outright and scrubbing all other values.
     */
    fun redactMetadata(metadata: Map<String, String>): Map<String, String> =
        metadata.mapValues { (key, value) ->
            if (isSensitiveKey(key)) REDACTED_VALUE else doubleRedact(value)
        }

    private fun replaceKeyValueSecrets(input: String, pattern: Pattern): String {
        val matcher = pattern.matcher(input)
        val sb = StringBuffer()
        while (matcher.find()) {
            val keyToken = matcher.group(1) ?: ""
            val separator = matcher.group(2) ?: ""
            val rawValue = matcher.group(3) ?: ""
            val normalizedKey = keyToken
                .trim('"', '\'')
                .lowercase(Locale.US)
                .replace('-', '_')

            val replacementValue = formatRedactedValue(normalizedKey, rawValue)
            matcher.appendReplacement(
                sb,
                Matcher.quoteReplacement("$keyToken$separator$replacementValue"),
            )
        }
        matcher.appendTail(sb)
        return sb.toString()
    }

    private fun formatRedactedValue(normalizedKey: String, rawValue: String): String {
        val quote = when {
            rawValue.length >= 2 && rawValue.startsWith('"') && rawValue.endsWith('"') -> '"'
            rawValue.length >= 2 && rawValue.startsWith('\'') && rawValue.endsWith('\'') -> '\''
            else -> null
        }
        val inner = if (quote != null) rawValue.substring(1, rawValue.length - 1) else rawValue
        if (inner == REDACTED_VALUE) return rawValue

        if (normalizedKey == "authorization") {
            if (quote == null && (inner.equals("Bearer", ignoreCase = true) || inner.equals("Basic", ignoreCase = true))) {
                return rawValue
            }
            val schemeMatch = AUTH_SCHEME_VALUE_PATTERN.matcher(inner)
            if (schemeMatch.matches()) {
                val scheme = schemeMatch.group(1) ?: "Bearer"
                val redacted = "$scheme $REDACTED_VALUE"
                return if (quote != null) "$quote$redacted$quote" else redacted
            }
        }

        return if (quote != null) "$quote$REDACTED_VALUE$quote" else REDACTED_VALUE
    }
}
