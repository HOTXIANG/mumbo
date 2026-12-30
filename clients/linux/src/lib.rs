//! Mumbo Linux desktop client library.
//!
//! Shares protocol DTOs, deterministic hierarchical channel-tree logic, and the
//! client MCP debug bridge directly with [`mumbo_core`] (zero FFI overhead).
//! Headless modules (`api`, `hotkey`, `state`, `voice`) compile and run offline
//! tests on any platform; the native GTK4/libadwaita UI lives in [`views`]
//! behind the `gui` feature flag.

pub mod api;
pub mod attachments;
pub mod auth;
pub mod chat_presentation;
pub mod credentials_linux;
pub mod diagnostics;
pub mod emoji_only;
pub mod hotkey;
pub mod liquid_glass;
pub mod mcp_bridge;
pub mod message_alerts;
pub mod read_receipts;
pub mod state;
pub mod tray_icon;
pub mod updater;
pub mod voice;
pub mod voice_ai;
pub mod voice_ai_ffi;

#[cfg(feature = "gui")]
pub mod audio_role_view;
#[cfg(feature = "gui")]
pub mod image_gallery;
#[cfg(feature = "gui")]
pub mod live_stage_view;
#[cfg(feature = "gui")]
pub mod photo_stack;
#[cfg(feature = "gui")]
pub mod toast_banner;
#[cfg(feature = "gui")]
pub mod update_view;
#[cfg(feature = "gui")]
pub mod views;
#[cfg(feature = "gui")]
pub mod voice_ai_view;
