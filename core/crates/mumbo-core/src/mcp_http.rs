//! Portable loopback-only Streamable HTTP bridge for [`ClientMcpServer`].
//!
//! Uses only `std::net` so it builds cleanly on macOS, Linux, and Windows
//! without adding any async runtime or HTTP dependencies.

use std::io::{self, Read, Write};
use std::net::{SocketAddr, TcpListener, TcpStream};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use crate::mcp::ClientMcpServer;

const MAX_HTTP_BODY_BYTES: usize = 1024 * 1024;
const MAX_HTTP_HEADER_BYTES: usize = 64 * 1024;

/// Handle returned by [`spawn_loopback_http_bridge`].
pub struct McpHttpBridgeHandle {
    addr: SocketAddr,
    stop: Arc<AtomicBool>,
    join: Option<JoinHandle<()>>,
}

impl McpHttpBridgeHandle {
    /// Returns the actual bound loopback socket address.
    pub fn addr(&self) -> SocketAddr {
        self.addr
    }

    /// Signals the accept loop to stop and waits for the background thread to exit.
    pub fn shutdown(mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect_timeout(&self.addr, Duration::from_millis(200));
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
    }
}

impl Drop for McpHttpBridgeHandle {
    fn drop(&mut self) {
        self.stop.store(true, Ordering::SeqCst);
        let _ = TcpStream::connect_timeout(&self.addr, Duration::from_millis(100));
        if let Some(handle) = self.join.take() {
            let _ = handle.join();
        }
    }
}

/// Validates that `bind_addr` resolves to a loopback IP literal or `localhost`.
pub fn is_loopback_bind_addr(addr: &str) -> bool {
    let trimmed = addr.trim();
    if let Ok(sock) = trimmed.parse::<SocketAddr>() {
        return sock.ip().is_loopback();
    }
    if let Some((host, port_str)) = trimmed.rsplit_once(':') {
        if port_str.parse::<u16>().is_err() {
            return false;
        }
        let host = host.trim_start_matches('[').trim_end_matches(']');
        return host.eq_ignore_ascii_case("localhost") || host == "127.0.0.1" || host == "::1";
    }
    false
}

/// Starts a loopback-only HTTP server serving `POST /mcp` and `DELETE /mcp`.
pub fn spawn_loopback_http_bridge(
    bind_addr: &str,
    server: Arc<Mutex<ClientMcpServer>>,
) -> io::Result<McpHttpBridgeHandle> {
    if !is_loopback_bind_addr(bind_addr) {
        return Err(io::Error::new(
            io::ErrorKind::InvalidInput,
            "MCP debug bridge must bind strictly to a loopback address",
        ));
    }

    let listener = TcpListener::bind(bind_addr)?;
    let addr = listener.local_addr()?;
    if !addr.ip().is_loopback() {
        return Err(io::Error::new(
            io::ErrorKind::PermissionDenied,
            "MCP debug bridge refused non-loopback bound address",
        ));
    }

    let stop = Arc::new(AtomicBool::new(false));
    let stop_flag = Arc::clone(&stop);

    let join = thread::spawn(move || {
        for stream in listener.incoming() {
            if stop_flag.load(Ordering::SeqCst) {
                break;
            }
            if let Ok(mut stream) = stream {
                let _ = stream.set_read_timeout(Some(Duration::from_secs(5)));
                let _ = stream.set_write_timeout(Some(Duration::from_secs(5)));
                handle_connection(&mut stream, &server);
            }
        }
    });

    Ok(McpHttpBridgeHandle {
        addr,
        stop,
        join: Some(join),
    })
}

fn handle_connection(stream: &mut TcpStream, server: &Arc<Mutex<ClientMcpServer>>) {
    let Ok((method, path, origin, session_id, body)) = read_http_request(stream) else {
        let _ = write_http_response(
            stream,
            400,
            "Bad Request",
            None,
            Some("application/json; charset=utf-8"),
            br#"{"error":{"code":"bad_request","message":"malformed HTTP request"}}"#,
        );
        return;
    };

    if let Some(ref orig) = origin {
        if !is_allowed_origin(orig) {
            let _ = write_http_response(
                stream,
                403,
                "Forbidden",
                None,
                Some("application/json; charset=utf-8"),
                br#"{"error":{"code":"forbidden_origin","message":"Origin header is not allowed"}}"#,
            );
            return;
        }
    }

    let clean_path = path.split('?').next().unwrap_or(&path);
    if clean_path != "/mcp" {
        let _ = write_http_response(
            stream,
            404,
            "Not Found",
            None,
            Some("application/json; charset=utf-8"),
            br#"{"error":{"code":"not_found","message":"use /mcp"}}"#,
        );
        return;
    }

    match method.as_str() {
        "DELETE" => {
            let _ =
                write_http_response(stream, 204, "No Content", session_id.as_deref(), None, b"");
        }
        "POST" => {
            let Ok(payload) = std::str::from_utf8(&body) else {
                let _ = write_http_response(
                    stream,
                    400,
                    "Bad Request",
                    None,
                    Some("application/json; charset=utf-8"),
                    br#"{"error":{"code":"invalid_utf8","message":"request body must be valid UTF-8"}}"#,
                );
                return;
            };
            let maybe_resp = match server.lock() {
                Ok(mut guard) => guard.handle_json(payload),
                Err(_) => {
                    let _ = write_http_response(
                        stream,
                        500,
                        "Internal Server Error",
                        None,
                        Some("application/json; charset=utf-8"),
                        br#"{"error":{"code":"lock_poisoned","message":"MCP state unavailable"}}"#,
                    );
                    return;
                }
            };
            let sid = session_id.unwrap_or_else(|| "mumbo-desktop-mcp".to_string());
            match maybe_resp {
                Some(json_body) => {
                    let _ = write_http_response(
                        stream,
                        200,
                        "OK",
                        Some(&sid),
                        Some("application/json; charset=utf-8"),
                        json_body.as_bytes(),
                    );
                }
                None => {
                    let _ = write_http_response(stream, 202, "Accepted", Some(&sid), None, b"");
                }
            }
        }
        _ => {
            let _ = write_http_response(
                stream,
                405,
                "Method Not Allowed",
                None,
                Some("application/json; charset=utf-8"),
                br#"{"error":{"code":"method_not_allowed","message":"only POST and DELETE are supported"}}"#,
            );
        }
    }
}

type ParsedRequest = (String, String, Option<String>, Option<String>, Vec<u8>);

fn read_http_request(stream: &mut TcpStream) -> io::Result<ParsedRequest> {
    let mut buf = Vec::with_capacity(4096);
    let mut chunk = [0u8; 2048];
    let header_end = loop {
        if let Some(pos) = find_header_end(&buf) {
            break pos;
        }
        if buf.len() > MAX_HTTP_HEADER_BYTES {
            return Err(io::Error::new(
                io::ErrorKind::InvalidData,
                "HTTP headers exceed limit",
            ));
        }
        let n = stream.read(&mut chunk)?;
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "connection closed before headers completed",
            ));
        }
        buf.extend_from_slice(&chunk[..n]);
    };

    let header_bytes = &buf[..header_end];
    let header_str = std::str::from_utf8(header_bytes)
        .map_err(|_| io::Error::new(io::ErrorKind::InvalidData, "non-UTF-8 headers"))?;

    let mut lines = header_str.split("\r\n");
    let request_line = lines
        .next()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "missing request line"))?;
    let mut parts = request_line.split_whitespace();
    let method = parts
        .next()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "missing method"))?
        .to_string();
    let path = parts
        .next()
        .ok_or_else(|| io::Error::new(io::ErrorKind::InvalidData, "missing path"))?
        .to_string();

    let mut content_length: usize = 0;
    let mut origin = None;
    let mut session_id = None;
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            let key = k.trim().to_ascii_lowercase();
            let val = v.trim();
            match key.as_str() {
                "content-length" => {
                    content_length = val.parse::<usize>().map_err(|_| {
                        io::Error::new(io::ErrorKind::InvalidData, "invalid Content-Length")
                    })?;
                    if content_length > MAX_HTTP_BODY_BYTES {
                        return Err(io::Error::new(
                            io::ErrorKind::InvalidData,
                            "body exceeds 1 MiB limit",
                        ));
                    }
                }
                "origin" if !val.is_empty() => origin = Some(val.to_string()),
                "mcp-session-id" if !val.is_empty() => session_id = Some(val.to_string()),
                _ => {}
            }
        }
    }

    let body_start = header_end + 4;
    let mut body = buf[body_start..].to_vec();
    while body.len() < content_length {
        let to_read = (content_length - body.len()).min(chunk.len());
        let n = stream.read(&mut chunk[..to_read])?;
        if n == 0 {
            return Err(io::Error::new(
                io::ErrorKind::UnexpectedEof,
                "connection closed before body completed",
            ));
        }
        body.extend_from_slice(&chunk[..n]);
    }
    body.truncate(content_length);

    Ok((method, path, origin, session_id, body))
}

fn find_header_end(buf: &[u8]) -> Option<usize> {
    buf.windows(4).position(|w| w == b"\r\n\r\n")
}

fn is_valid_origin_port(port: &str) -> bool {
    !port.is_empty()
        && port.bytes().all(|b| b.is_ascii_digit())
        && matches!(port.parse::<u16>(), Ok(p) if p > 0)
}

fn is_allowed_origin(origin: &str) -> bool {
    let trimmed = origin.trim();
    if trimmed.is_empty() {
        return true;
    }
    let Some((scheme, rest)) = trimmed.split_once("://") else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return false;
    }
    let authority = rest.split('/').next().unwrap_or(rest);
    if authority.is_empty()
        || authority.contains(['@', '?', '#', '\\'])
        || authority
            .bytes()
            .any(|b| b.is_ascii_whitespace() || b.is_ascii_control())
    {
        return false;
    }
    if let Some(bracketed) = authority.strip_prefix('[') {
        let Some((host, after_bracket)) = bracketed.split_once(']') else {
            return false;
        };
        if host != "::1" {
            return false;
        }
        return match after_bracket {
            "" => true,
            _ => after_bracket
                .strip_prefix(':')
                .is_some_and(is_valid_origin_port),
        };
    }
    let (host, port_opt) = match authority.split_once(':') {
        Some((h, p)) => (h, Some(p)),
        None => (authority, None),
    };
    if let Some(port) = port_opt {
        if !is_valid_origin_port(port) {
            return false;
        }
    }
    host.eq_ignore_ascii_case("localhost") || host == "127.0.0.1"
}

fn write_http_response(
    stream: &mut TcpStream,
    status: u16,
    reason: &str,
    session_id: Option<&str>,
    content_type: Option<&str>,
    body: &[u8],
) -> io::Result<()> {
    let mut head = format!(
        "HTTP/1.1 {status} {reason}\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    if let Some(ct) = content_type {
        head.push_str(&format!("Content-Type: {ct}\r\n"));
    }
    if let Some(sid) = session_id {
        head.push_str(&format!("Mcp-Session-Id: {sid}\r\n"));
    }
    head.push_str("\r\n");
    stream.write_all(head.as_bytes())?;
    if !body.is_empty() {
        stream.write_all(body)?;
    }
    stream.flush()
}

#[cfg(test)]
mod tests {
    use super::*;

    fn send_raw(addr: SocketAddr, request: &str) -> String {
        let mut stream = TcpStream::connect(addr).expect("connect loopback bridge");
        stream
            .write_all(request.as_bytes())
            .expect("write HTTP request");
        stream.flush().unwrap();
        let mut resp = String::new();
        stream
            .read_to_string(&mut resp)
            .expect("read HTTP response");
        resp
    }

    #[test]
    fn loopback_validation_rejects_external_hosts() {
        assert!(is_loopback_bind_addr("127.0.0.1:0"));
        assert!(is_loopback_bind_addr("127.0.0.1:8082"));
        assert!(is_loopback_bind_addr("localhost:8082"));
        assert!(is_loopback_bind_addr("[::1]:8082"));
        assert!(!is_loopback_bind_addr("0.0.0.0:8082"));
        assert!(!is_loopback_bind_addr("192.168.1.5:8082"));
    }

    #[test]
    fn is_allowed_origin_accepts_valid_loopback_and_empty_origins() {
        for origin in [
            "",
            "   ",
            "http://localhost",
            "http://localhost:5173",
            "http://LOCALHOST:5173",
            "HTTP://localhost:5173",
            "https://localhost:8443",
            "http://127.0.0.1",
            "http://127.0.0.1:3000",
            "https://127.0.0.1:8443",
            "http://127.0.0.1:3000/",
            "http://[::1]",
            "http://[::1]:8080",
            "https://[::1]:8443",
        ] {
            assert!(
                is_allowed_origin(origin),
                "expected origin to be allowed: {origin:?}"
            );
        }
    }

    #[test]
    fn is_allowed_origin_rejects_userinfo_and_malformed_authorities() {
        for origin in [
            // Userinfo bypasses
            "http://localhost:8080@evil.example",
            "http://127.0.0.1:8080@evil.example",
            "http://[::1]:8080@evil.example",
            "http://127.0.0.1@evil.example",
            "http://localhost@evil.example",
            "http://user:pass@localhost:8080",
            "https://evil.example@127.0.0.1:8080",
            // Query / fragment / backslash / whitespace before authority end
            "http://localhost:8080?@evil.example",
            "http://localhost:8080#@evil.example",
            "http://localhost?foo=bar",
            "http://localhost#frag",
            "http://localhost\\evil.example",
            "http://localhost:8080 /evil",
            // Malformed ports / brackets / percent-encoding
            "http://localhost:abc",
            "http://localhost:99999",
            "http://localhost:0",
            "http://localhost:",
            "http://localhost:80:90",
            "http://localhost:+8080",
            "http://[::1]:abc",
            "http://[::1]:",
            "http://[::1]extra",
            "http://[::1",
            "http://::1:8080",
            "http://[127.0.0.1]:8080",
            "http://localhost:8080%40evil.example",
            "http://",
            "http:///",
            // Non-loopback hosts and disallowed schemes
            "null",
            "http://localhost.evil.example",
            "http://127.0.0.1.evil.example",
            "http://[fe80::1]:8080",
            "https://evil.example.com",
            "ws://localhost:8080",
            "file:///tmp/test.html",
        ] {
            assert!(
                !is_allowed_origin(origin),
                "expected origin to be rejected: {origin:?}"
            );
        }
    }

    #[test]
    fn http_bridge_rejects_origin_userinfo_bypass_and_allows_loopback() {
        let server = Arc::new(Mutex::new(ClientMcpServer::new("linux")));
        let handle = spawn_loopback_http_bridge("127.0.0.1:0", server).expect("spawn bridge");
        let addr = handle.addr();

        let body = r#"{"jsonrpc":"2.0","id":1,"method":"ping"}"#;

        for bad_origin in [
            "http://localhost:8080@evil.example",
            "http://127.0.0.1:8080@evil.example",
            "http://[::1]:8080@evil.example",
            "http://127.0.0.1@evil.example",
        ] {
            let req = format!(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: {bad_origin}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            );
            let resp = send_raw(addr, &req);
            assert!(
                resp.starts_with("HTTP/1.1 403 Forbidden\r\n"),
                "origin {bad_origin} got: {resp}"
            );
            assert!(
                resp.contains(
                    r#"{"error":{"code":"forbidden_origin","message":"Origin header is not allowed"}}"#
                ),
                "origin {bad_origin} missing expected error body: {resp}"
            );
        }

        for good_origin in [
            "http://127.0.0.1:3000",
            "http://localhost:5173",
            "http://[::1]:8080",
            "https://localhost:8443",
        ] {
            let req = format!(
                "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: {good_origin}\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
                body.len()
            );
            let resp = send_raw(addr, &req);
            assert!(
                resp.starts_with("HTTP/1.1 200 OK\r\n"),
                "origin {good_origin} got: {resp}"
            );
        }

        handle.shutdown();
    }

    #[test]
    fn http_bridge_post_origin_delete_and_shutdown() {
        let server = Arc::new(Mutex::new(ClientMcpServer::new("desktop")));
        let handle = spawn_loopback_http_bridge("127.0.0.1:0", server).expect("spawn bridge");
        let addr = handle.addr();

        let body = r#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}"#;
        let req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        let resp = send_raw(addr, &req);
        assert!(resp.starts_with("HTTP/1.1 200 OK\r\n"), "got: {resp}");
        assert!(resp.contains("Mcp-Session-Id:"));
        assert!(resp.contains("desktop"));

        // Notification -> 202 Accepted.
        let notif = r#"{"jsonrpc":"2.0","method":"notifications/initialized"}"#;
        let req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Length: {}\r\n\r\n{notif}",
            notif.len()
        );
        let resp = send_raw(addr, &req);
        assert!(resp.starts_with("HTTP/1.1 202 Accepted\r\n"), "got: {resp}");

        // Disallowed Origin -> 403 Forbidden.
        let req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nOrigin: https://evil.example.com\r\nContent-Length: {}\r\n\r\n{notif}",
            notif.len()
        );
        let resp = send_raw(addr, &req);
        assert!(
            resp.starts_with("HTTP/1.1 403 Forbidden\r\n"),
            "got: {resp}"
        );

        // DELETE -> 204 No Content.
        let resp = send_raw(addr, "DELETE /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n");
        assert!(
            resp.starts_with("HTTP/1.1 204 No Content\r\n"),
            "got: {resp}"
        );

        handle.shutdown();
    }

    #[test]
    fn http_bridge_sync_channels_without_created_at() {
        let server = Arc::new(Mutex::new(ClientMcpServer::new("desktop")));
        let handle = spawn_loopback_http_bridge("127.0.0.1:0", server).expect("spawn bridge");
        let addr = handle.addr();

        let body = r#"{"jsonrpc":"2.0","id":1,"method":"tools/call","params":{"name":"client_sync_channels","arguments":{"channels":[{"id":"min","parent_id":null,"name":"Min","room_name":"mumbo-min"}]}}}"#;
        let req = format!(
            "POST /mcp HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: {}\r\n\r\n{body}",
            body.len()
        );
        let resp = send_raw(addr, &req);
        assert!(resp.starts_with("HTTP/1.1 200 OK\r\n"), "got: {resp}");
        let json_body = resp.split("\r\n\r\n").nth(1).expect("HTTP response body");
        let parsed: serde_json::Value = serde_json::from_str(json_body).expect("valid JSON");
        assert!(parsed["result"]["isError"].is_null(), "got: {parsed}");
        let sc = &parsed["result"]["structuredContent"];
        assert_eq!(sc["synced"], true);
        assert_eq!(sc["channel_count"], 1);
        assert_eq!(sc["tree"][0]["channel"]["created_at"], "");

        handle.shutdown();
    }
}
