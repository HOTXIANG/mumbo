package com.mumbo.core.mcp

import com.sun.net.httpserver.HttpExchange
import com.sun.net.httpserver.HttpServer
import java.io.ByteArrayOutputStream
import java.io.Closeable
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.URI
import java.net.URISyntaxException
import java.nio.ByteBuffer
import java.nio.charset.CharacterCodingException
import java.nio.charset.CodingErrorAction
import java.nio.charset.StandardCharsets
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/** Maximum accepted HTTP request body size for `/mcp` (1 MiB). */
const val MAX_MCP_HTTP_BODY_BYTES: Int = 1024 * 1024

/**
 * Zero-dependency loopback-only HTTP server exposing [ClientMcpBridge] at `/mcp`.
 *
 * Security invariants:
 * - Refuses any bind host other than `127.0.0.1`, `::1`, or `localhost`.
 * - Rejects non-loopback `Origin` headers with HTTP `403`.
 * - Bounds `POST /mcp` request bodies to [MAX_MCP_HTTP_BODY_BYTES] (1 MiB), returning HTTP `413`.
 * - Supports `POST /mcp` (JSON-RPC 2.0, optional `Mcp-Session-Id`) and `DELETE /mcp` (session cleanup, `204`).
 */
class LoopbackMcpHttpServer(
    private val bridge: ClientMcpBridge,
    val host: String = "127.0.0.1",
    val port: Int = DEFAULT_ANDROID_DEBUG_HTTP_PORT,
    val maxBodyBytes: Int = MAX_MCP_HTTP_BODY_BYTES,
) : Closeable {

    private val running = AtomicBoolean(false)
    private val sessions: MutableSet<String> = ConcurrentHashMap.newKeySet()
    private var server: HttpServer? = null
    private var executor: ExecutorService? = null

    init {
        require(isLoopbackHost(host)) {
            "MCP debug bridge must bind strictly to a loopback host (127.0.0.1, ::1, or localhost), got: $host"
        }
        require(port in 0..65535) {
            "Port must be in 0..65535, got: $port"
        }
        require(maxBodyBytes > 0) {
            "maxBodyBytes must be positive, got: $maxBodyBytes"
        }
    }

    /** Returns the bound socket address once started, or `null` if stopped. */
    val boundAddress: InetSocketAddress?
        get() = server?.address

    /** Returns the actual bound TCP port once started, or `-1` if stopped. */
    val boundPort: Int
        get() = server?.address?.port ?: -1

    /** Returns `true` while the HTTP server is accepting requests. */
    val isRunning: Boolean
        get() = running.get()

    /** Returns the loopback `/mcp` endpoint URL once started. */
    val endpointUrl: String?
        get() {
            val addr = server?.address ?: return null
            val formattedHost = if (addr.hostString.contains(':')) "[${addr.hostString}]" else addr.hostString
            return "http://$formattedHost:${addr.port}/mcp"
        }

    /** Returns an immutable snapshot of active `Mcp-Session-Id` values. */
    fun activeSessionIds(): Set<String> = sessions.toSet()

    /** Binds the loopback socket and begins serving `/mcp`. */
    @Synchronized
    fun start() {
        if (running.get()) return

        val normalizedHost = normalizeHost(host)
        val inetAddress = InetAddress.getByName(normalizedHost)
        require(inetAddress.isLoopbackAddress) {
            "Resolved bind address is not loopback: $inetAddress"
        }

        val httpServer = HttpServer.create(InetSocketAddress(inetAddress, port), 0)
        val boundAddr = httpServer.address
        if (boundAddr.address == null || !boundAddr.address.isLoopbackAddress) {
            httpServer.stop(0)
            throw IllegalArgumentException("MCP debug bridge refused non-loopback bound address: $boundAddr")
        }

        val threadCounter = AtomicInteger(1)
        val exec = Executors.newCachedThreadPool { runnable ->
            Thread(runnable, "mumbo-mcp-http-${threadCounter.getAndIncrement()}").apply {
                isDaemon = true
            }
        }
        httpServer.executor = exec
        httpServer.createContext("/") { exchange -> handleExchange(exchange) }
        httpServer.start()

        server = httpServer
        executor = exec
        running.set(true)
    }

    /** Stops accepting requests, closes the socket, and shuts down worker threads. */
    @Synchronized
    fun stop(delaySeconds: Int = 0) {
        if (!running.getAndSet(false)) return
        server?.stop(delaySeconds)
        server = null
        executor?.shutdownNow()
        executor = null
    }

    override fun close() {
        stop(0)
    }

    private fun handleExchange(exchange: HttpExchange) {
        try {
            val origin = exchange.requestHeaders.getFirst("Origin")
            if (!isAllowedOrigin(origin)) {
                sendJson(
                    exchange,
                    403,
                    """{"error":{"code":"forbidden_origin","message":"Origin header is not allowed"}}""",
                )
                return
            }

            val path = exchange.requestURI.path
            if (path != "/mcp") {
                sendJson(
                    exchange,
                    404,
                    """{"error":{"code":"not_found","message":"use /mcp"}}""",
                )
                return
            }

            val incomingSessionId = exchange.requestHeaders.getFirst("Mcp-Session-Id")?.trim()?.takeIf { it.isNotEmpty() }

            when (exchange.requestMethod.uppercase()) {
                "DELETE" -> {
                    if (incomingSessionId != null) {
                        sessions.remove(incomingSessionId)
                        exchange.responseHeaders.set("Mcp-Session-Id", incomingSessionId)
                    }
                    exchange.sendResponseHeaders(204, -1)
                }

                "POST" -> handlePost(exchange, incomingSessionId)

                else -> {
                    exchange.responseHeaders.set("Allow", "POST, DELETE")
                    sendJson(
                        exchange,
                        405,
                        """{"error":{"code":"method_not_allowed","message":"only POST and DELETE are supported"}}""",
                    )
                }
            }
        } catch (_: Exception) {
            try {
                sendJson(
                    exchange,
                    500,
                    """{"error":{"code":"internal_error","message":"internal server error"}}""",
                )
            } catch (_: Exception) {
                // Connection already closed by client.
            }
        } finally {
            exchange.close()
        }
    }

    private fun handlePost(exchange: HttpExchange, incomingSessionId: String?) {
        val contentLengthHeader = exchange.requestHeaders.getFirst("Content-Length")?.trim()
        if (contentLengthHeader != null) {
            val declaredLength = contentLengthHeader.toLongOrNull()
            if (declaredLength == null || declaredLength < 0L) {
                sendJson(
                    exchange,
                    400,
                    """{"error":{"code":"bad_request","message":"invalid Content-Length header"}}""",
                )
                return
            }
            if (declaredLength > maxBodyBytes.toLong()) {
                exchange.responseHeaders.set("Connection", "close")
                sendJson(
                    exchange,
                    413,
                    """{"error":{"code":"payload_too_large","message":"request body exceeds limit"}}""",
                )
                return
            }
        }

        val bodyBytes = readBoundedBody(exchange, maxBodyBytes)
        if (bodyBytes == null) {
            exchange.responseHeaders.set("Connection", "close")
            sendJson(
                exchange,
                413,
                """{"error":{"code":"payload_too_large","message":"request body exceeds limit"}}""",
            )
            return
        }

        val payload = try {
            StandardCharsets.UTF_8
                .newDecoder()
                .onMalformedInput(CodingErrorAction.REPORT)
                .onUnmappableCharacter(CodingErrorAction.REPORT)
                .decode(ByteBuffer.wrap(bodyBytes))
                .toString()
        } catch (_: CharacterCodingException) {
            sendJson(
                exchange,
                400,
                """{"error":{"code":"invalid_utf8","message":"request body must be valid UTF-8"}}""",
            )
            return
        }

        val sessionId = incomingSessionId ?: "mumbo-android-${UUID.randomUUID()}"
        sessions.add(sessionId)
        exchange.responseHeaders.set("Mcp-Session-Id", sessionId)

        val responseJson = bridge.handleJson(payload)
        if (responseJson != null) {
            sendJson(exchange, 200, responseJson)
        } else {
            exchange.sendResponseHeaders(202, -1)
        }
    }

    private fun readBoundedBody(exchange: HttpExchange, maxBytes: Int): ByteArray? {
        val out = ByteArrayOutputStream()
        val buf = ByteArray(8192)
        var total = 0
        exchange.requestBody.use { input ->
            while (true) {
                val read = input.read(buf)
                if (read == -1) break
                total += read
                if (total > maxBytes) {
                    return null
                }
                out.write(buf, 0, read)
            }
        }
        return out.toByteArray()
    }

    private fun sendJson(exchange: HttpExchange, statusCode: Int, jsonBody: String) {
        val bytes = jsonBody.toByteArray(StandardCharsets.UTF_8)
        exchange.responseHeaders.set("Content-Type", "application/json; charset=utf-8")
        exchange.sendResponseHeaders(statusCode, bytes.size.toLong())
        exchange.responseBody.use { output ->
            output.write(bytes)
        }
    }

    companion object {
        private fun normalizeHost(host: String): String =
            host.trim().removePrefix("[").removeSuffix("]")

        /**
         * Returns `true` only for strict loopback hosts (`127.0.0.1`, `::1`, or `localhost`).
         * Rejects wildcard addresses (`0.0.0.0`, `::`) and non-loopback hosts.
         */
        fun isLoopbackHost(host: String): Boolean {
            val normalized = normalizeHost(host)
            return normalized.equals("localhost", ignoreCase = true) ||
                normalized == "127.0.0.1" ||
                normalized == "::1"
        }

        /**
         * Returns `true` when `Origin` is absent/blank or refers strictly to an `http`/`https`
         * loopback host (`localhost`, `127.0.0.1`, `::1`) without userinfo.
         */
        fun isAllowedOrigin(origin: String?): Boolean {
            if (origin == null) return true
            val trimmed = origin.trim()
            if (trimmed.isEmpty()) return true
            val uri = try {
                URI(trimmed)
            } catch (_: URISyntaxException) {
                return false
            }
            val scheme = uri.scheme?.lowercase() ?: return false
            if (scheme != "http" && scheme != "https") return false
            if (uri.userInfo != null) return false
            val host = uri.host ?: return false
            return isLoopbackHost(host)
        }
    }
}
