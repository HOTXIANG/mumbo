//! Standalone Mumbo desktop client MCP debug bridge CLI.
//!
//! Usage:
//!   mumbo-client-mcp --platform desktop --stdio
//!   mumbo-client-mcp --platform desktop --http 127.0.0.1:8082

use std::io;
use std::sync::{Arc, Mutex};

use mumbo_core::mcp::ClientMcpServer;
use mumbo_core::mcp_http::spawn_loopback_http_bridge;

fn main() {
    let mut platform = "desktop".to_string();
    let mut http_addr: Option<String> = None;

    let mut args = std::env::args().skip(1);
    while let Some(arg) = args.next() {
        match arg.as_str() {
            "--stdio" => http_addr = None,
            "--platform" => {
                if let Some(val) = args.next() {
                    platform = val;
                } else {
                    eprintln!("error: --platform requires a value");
                    std::process::exit(2);
                }
            }
            "--http" => {
                if let Some(val) = args.next() {
                    http_addr = Some(val);
                } else {
                    eprintln!("error: --http requires a loopback host:port");
                    std::process::exit(2);
                }
            }
            "--help" | "-h" => {
                eprintln!("Usage: mumbo-client-mcp [--platform <name>] [--stdio | --http <loopback:port>]");
                return;
            }
            other => {
                eprintln!("error: unknown argument: {other}");
                std::process::exit(2);
            }
        }
    }

    let server = ClientMcpServer::new(platform);

    if let Some(addr) = http_addr {
        let shared = Arc::new(Mutex::new(server));
        match spawn_loopback_http_bridge(&addr, shared) {
            Ok(handle) => {
                eprintln!("mumbo-client-mcp listening on http://{}/mcp", handle.addr());
                // Park main thread until terminated.
                loop {
                    std::thread::park();
                }
            }
            Err(err) => {
                eprintln!("error: failed to start HTTP bridge on {addr}: {err}");
                std::process::exit(1);
            }
        }
    }

    let stdin = io::stdin();
    let stdout = io::stdout();
    let mut server = server;
    if let Err(err) = server.serve_stdio(stdin.lock(), stdout.lock()) {
        eprintln!("error: stdio MCP loop failed: {err}");
        std::process::exit(1);
    }
}
