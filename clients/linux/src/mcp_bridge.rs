//! Reusable Linux desktop MCP debug bridge adapter backed by `mumbo_core::mcp`.
//!
//! Compiles and runs offline tests without requiring a live GTK4 display.

use mumbo_core::mcp::{ClientActionHandler, ClientMcpServer, SimulatedRpcEvent};

/// Creates a [`ClientMcpServer`] labeled `"linux"` with an optional action handler.
pub fn new_linux_mcp_server(handler: Option<Box<dyn ClientActionHandler>>) -> ClientMcpServer {
    match handler {
        Some(h) => ClientMcpServer::with_handler("linux", h),
        None => ClientMcpServer::new("linux"),
    }
}

/// Recording [`ClientActionHandler`] useful for bridging MCP debug actions into
/// GTK4/tokio channels and for offline unit tests.
#[derive(Debug, Default)]
pub struct LinuxMcpEventRecorder {
    pub selected_channels: Vec<String>,
    pub transmit_states: Vec<(String, bool)>,
    pub rpc_events: Vec<SimulatedRpcEvent>,
}

impl ClientActionHandler for LinuxMcpEventRecorder {
    fn on_select_channel(&mut self, channel_id: &str) {
        self.selected_channels.push(channel_id.to_string());
    }

    fn on_transmit_mode(&mut self, mode: &str, transmitting: bool) {
        self.transmit_states.push((mode.to_string(), transmitting));
    }

    fn on_rpc(&mut self, rpc: &SimulatedRpcEvent) {
        self.rpc_events.push(rpc.clone());
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn linux_mcp_bridge_reports_platform_and_extended_tools() {
        let mut srv = new_linux_mcp_server(Some(Box::new(LinuxMcpEventRecorder::default())));
        let resp = srv
            .handle_json(r#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#)
            .expect("tools/list response");
        assert!(resp.contains("client_set_transmit_mode"));
        assert!(resp.contains("client_simulate_rpc"));

        let state = srv
            .handle_json(
                r#"{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"client_get_state","arguments":{}}}"#,
            )
            .expect("state response");
        assert!(state.contains("\"linux\""));
    }
}
