package com.mumbo.core.mcp

import kotlinx.serialization.json.Json
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.BufferedReader
import java.io.InputStreamReader
import java.net.Socket
import java.net.URI
import java.net.http.HttpClient
import java.net.http.HttpRequest
import java.net.http.HttpResponse
import java.nio.charset.StandardCharsets

class LoopbackMcpHttpServerTest {

    private val json = Json { ignoreUnknownKeys = true }
    private val httpClient: HttpClient = HttpClient.newHttpClient()

    @Test(expected = IllegalArgumentException::class)
    fun `rejects wildcard 0_0_0_0 bind address`() {
        LoopbackMcpHttpServer(ClientMcpBridge(), host = "0.0.0.0", port = 0)
    }

    @Test(expected = IllegalArgumentException::class)
    fun `rejects wildcard IPv6 bind address`() {
        LoopbackMcpHttpServer(ClientMcpBridge(), host = "::", port = 0)
    }

    @Test(expected = IllegalArgumentException::class)
    fun `rejects LAN IP bind address`() {
        LoopbackMcpHttpServer(ClientMcpBridge(), host = "192.168.1.42", port = 0)
    }

    @Test
    fun `loopback host and origin validation helpers match security contract`() {
        assertTrue(LoopbackMcpHttpServer.isLoopbackHost("127.0.0.1"))
        assertTrue(LoopbackMcpHttpServer.isLoopbackHost("::1"))
        assertTrue(LoopbackMcpHttpServer.isLoopbackHost("[::1]"))
        assertTrue(LoopbackMcpHttpServer.isLoopbackHost("localhost"))
        assertTrue(LoopbackMcpHttpServer.isLoopbackHost("LOCALHOST"))
        assertFalse(LoopbackMcpHttpServer.isLoopbackHost("0.0.0.0"))
        assertFalse(LoopbackMcpHttpServer.isLoopbackHost("::"))
        assertFalse(LoopbackMcpHttpServer.isLoopbackHost("10.0.2.2"))

        assertTrue(LoopbackMcpHttpServer.isAllowedOrigin(null))
        assertTrue(LoopbackMcpHttpServer.isAllowedOrigin(""))
        assertTrue(LoopbackMcpHttpServer.isAllowedOrigin("http://localhost:3000"))
        assertTrue(LoopbackMcpHttpServer.isAllowedOrigin("http://127.0.0.1:8083"))
        assertTrue(LoopbackMcpHttpServer.isAllowedOrigin("https://[::1]:5173"))
        assertFalse(LoopbackMcpHttpServer.isAllowedOrigin("https://evil.example.com"))
        assertFalse(LoopbackMcpHttpServer.isAllowedOrigin("http://localhost.evil.com"))
        assertFalse(LoopbackMcpHttpServer.isAllowedOrigin("http://127.0.0.1@evil.com"))
        assertFalse(LoopbackMcpHttpServer.isAllowedOrigin("ftp://127.0.0.1"))
    }

    @Test
    fun `serves POST DELETE session id origin checks and rejects oversized bodies`() {
        val bridge = ClientMcpBridge(platform = "android")
        LoopbackMcpHttpServer(bridge, host = "127.0.0.1", port = 0).use { server ->
            server.start()
            assertTrue(server.isRunning)
            assertTrue(server.boundPort > 0)
            val endpoint = server.endpointUrl!!

            // 1. POST /mcp without session id creates one.
            val req1 = HttpRequest.newBuilder(URI.create(endpoint))
                .header("Content-Type", "application/json")
                .POST(
                    HttpRequest.BodyPublishers.ofString(
                        """{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}""",
                    ),
                )
                .build()
            val resp1 = httpClient.send(req1, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
            assertEquals(200, resp1.statusCode())
            val issuedSession = resp1.headers().firstValue("Mcp-Session-Id").orElse(null)
            assertNotNull("expected Mcp-Session-Id header", issuedSession)
            assertTrue(server.activeSessionIds().contains(issuedSession))
            val body1 = json.parseToJsonElement(resp1.body()).jsonObject
            val platform = body1["result"]!!.jsonObject["structuredContent"]!!.jsonObject["platform"]!!.jsonPrimitive.content
            assertEquals("android", platform)

            // 2. Notification with explicit loopback Origin returns 202 Accepted and preserves Mcp-Session-Id.
            val notifReq = HttpRequest.newBuilder(URI.create(endpoint))
                .header("Content-Type", "application/json")
                .header("Origin", "http://127.0.0.1:5173")
                .header("Mcp-Session-Id", issuedSession!!)
                .POST(HttpRequest.BodyPublishers.ofString("""{"jsonrpc":"2.0","method":"notifications/initialized"}"""))
                .build()
            val notifResp = httpClient.send(notifReq, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
            assertEquals(202, notifResp.statusCode())
            assertEquals(issuedSession, notifResp.headers().firstValue("Mcp-Session-Id").orElse(null))

            // 3. Non-loopback Origin is rejected with 403 Forbidden.
            val forbiddenReq = HttpRequest.newBuilder(URI.create(endpoint))
                .header("Content-Type", "application/json")
                .header("Origin", "https://evil.example.com")
                .POST(HttpRequest.BodyPublishers.ofString("""{"jsonrpc":"2.0","id":2,"method":"ping"}"""))
                .build()
            val forbiddenResp = httpClient.send(forbiddenReq, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
            assertEquals(403, forbiddenResp.statusCode())

            // 4. Oversized Content-Length (> 1 MiB) is rejected with 413 Payload Too Large + Connection: close.
            // Use a raw socket sending only headers so Linux kernels do not raise IOException on write-after-RST.
            val oversizedResp = sendRawHttp(
                port = server.boundPort,
                rawRequest = buildString {
                    append("POST /mcp HTTP/1.1\r\n")
                    append("Host: 127.0.0.1:${server.boundPort}\r\n")
                    append("Content-Type: application/json\r\n")
                    append("Content-Length: ${MAX_MCP_HTTP_BODY_BYTES + 1}\r\n")
                    append("\r\n")
                },
            )
            assertTrue("expected 413 status line, got: $oversizedResp", oversizedResp.statusLine.contains(" 413 "))
            assertEquals("close", oversizedResp.headers["connection"]?.lowercase())

            // 5. Unknown path returns 404.
            val notFoundReq = HttpRequest.newBuilder(URI.create("http://127.0.0.1:${server.boundPort}/other"))
                .POST(HttpRequest.BodyPublishers.ofString("{}"))
                .build()
            val notFoundResp = httpClient.send(notFoundReq, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
            assertEquals(404, notFoundResp.statusCode())

            // 6. GET /mcp returns 405 Method Not Allowed.
            val getReq = HttpRequest.newBuilder(URI.create(endpoint)).GET().build()
            val getResp = httpClient.send(getReq, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
            assertEquals(405, getResp.statusCode())

            // 7. DELETE /mcp cleans up the session and returns 204.
            val deleteReq = HttpRequest.newBuilder(URI.create(endpoint))
                .header("Mcp-Session-Id", issuedSession)
                .DELETE()
                .build()
            val deleteResp = httpClient.send(deleteReq, HttpResponse.BodyHandlers.ofString(StandardCharsets.UTF_8))
            assertEquals(204, deleteResp.statusCode())
            assertFalse(server.activeSessionIds().contains(issuedSession))
        }
    }

    @Test
    fun `rejects oversized chunked streaming body with 413 and Connection close`() {
        val bridge = ClientMcpBridge(platform = "android")
        LoopbackMcpHttpServer(bridge, host = "127.0.0.1", port = 0, maxBodyBytes = 256).use { server ->
            server.start()
            val body = "a".repeat(512)
            val chunkSizeHex = body.length.toString(16)
            val resp = sendRawHttp(
                port = server.boundPort,
                rawRequest = buildString {
                    append("POST /mcp HTTP/1.1\r\n")
                    append("Host: 127.0.0.1:${server.boundPort}\r\n")
                    append("Content-Type: application/json\r\n")
                    append("Transfer-Encoding: chunked\r\n")
                    append("\r\n")
                    append("$chunkSizeHex\r\n$body\r\n0\r\n\r\n")
                },
            )
            assertTrue("expected 413 status line, got: $resp", resp.statusLine.contains(" 413 "))
            assertEquals("close", resp.headers["connection"]?.lowercase())
        }
    }

    private data class RawHttpResponse(
        val statusLine: String,
        val headers: Map<String, String>,
    )

    private fun sendRawHttp(port: Int, rawRequest: String): RawHttpResponse {
        Socket("127.0.0.1", port).use { socket ->
            socket.soTimeout = 5000
            val out = socket.getOutputStream()
            out.write(rawRequest.toByteArray(StandardCharsets.UTF_8))
            out.flush()

            val reader = BufferedReader(InputStreamReader(socket.getInputStream(), StandardCharsets.UTF_8))
            val statusLine = reader.readLine() ?: ""
            val headers = mutableMapOf<String, String>()
            while (true) {
                val line = reader.readLine() ?: break
                if (line.isEmpty()) break
                val colon = line.indexOf(':')
                if (colon > 0) {
                    headers[line.substring(0, colon).trim().lowercase()] = line.substring(colon + 1).trim()
                }
            }
            return RawHttpResponse(statusLine, headers)
        }
    }
}
