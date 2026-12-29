//! Rules and wording for system notifications about mentions and direct messages.
//!
//! These match `MessageAlertPolicy` in the Windows client. Names and message
//! text are left out of every `Debug` output so that logs cannot leak them.

use std::fmt;

pub const MAX_BODY_CHARS: usize = 200;

const CHANNEL_KIND: &str = "channel";
const DIRECT_KIND: &str = "direct";

/// Conversation that a system notification opens when the user clicks it.
#[derive(Clone, PartialEq, Eq)]
pub struct MessageAlertTarget {
    pub server_key: String,
    pub is_direct: bool,
    /// Channel ID, or the other person's identity for a direct message.
    pub conversation_id: String,
}

impl MessageAlertTarget {
    /// Server, kind and conversation, as carried by the notification's action.
    pub fn to_action_target(&self) -> (String, String, String) {
        let kind = if self.is_direct {
            DIRECT_KIND
        } else {
            CHANNEL_KIND
        };
        (
            self.server_key.clone(),
            kind.to_string(),
            self.conversation_id.clone(),
        )
    }

    /// Reads the action of a clicked notification.
    pub fn from_action_target(target: (String, String, String)) -> Option<Self> {
        let (server_key, kind, conversation_id) = target;
        let is_direct = match kind.as_str() {
            DIRECT_KIND => true,
            CHANNEL_KIND => false,
            _ => return None,
        };
        (!conversation_id.trim().is_empty()).then_some(Self {
            server_key,
            is_direct,
            conversation_id,
        })
    }
}

impl fmt::Debug for MessageAlertTarget {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MessageAlertTarget")
            .field("is_direct", &self.is_direct)
            .finish_non_exhaustive()
    }
}

/// One system notification.
#[derive(Clone, PartialEq, Eq)]
pub struct MessageAlert {
    pub message_id: String,
    pub target: MessageAlertTarget,
    pub title: String,
    pub body: String,
}

impl fmt::Debug for MessageAlert {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MessageAlert")
            .field("is_direct", &self.target.is_direct)
            .finish_non_exhaustive()
    }
}

/// What the session knows about an incoming message when it decides on a
/// system notification.
#[derive(Debug, Clone, Copy)]
pub struct MessageAlertContext {
    pub notifications_enabled: bool,
    pub is_mention_or_direct: bool,
    pub is_new_message: bool,
    pub is_own_message: bool,
    pub is_sender_ignored: bool,
    pub is_conversation_open: bool,
    pub is_window_active: bool,
}

pub fn should_alert(context: MessageAlertContext) -> bool {
    context.notifications_enabled
        && context.is_mention_or_direct
        && context.is_new_message
        && !context.is_own_message
        && !context.is_sender_ignored
        && !(context.is_conversation_open && context.is_window_active)
}

pub fn direct_title(sender_name: &str) -> String {
    sender_name.to_string()
}

pub fn mention_title(
    sender_name: &str,
    is_mention_all: bool,
    channel_name: Option<&str>,
) -> String {
    let target = if is_mention_all { "everyone" } else { "you" };
    match channel_name.map(str::trim).filter(|name| !name.is_empty()) {
        Some(channel) => format!("{sender_name} mentioned {target} in #{channel}"),
        None => format!("{sender_name} mentioned {target}"),
    }
}

pub fn body(message_text: &str, has_attachments: bool, show_message_text: bool) -> String {
    if !show_message_text {
        return "New message".to_string();
    }
    let text = message_text
        .split_whitespace()
        .collect::<Vec<_>>()
        .join(" ");
    if text.is_empty() {
        return if has_attachments {
            "Sent an image"
        } else {
            "New message"
        }
        .to_string();
    }
    match text.char_indices().nth(MAX_BODY_CHARS) {
        Some((end, _)) => format!("{}…", text[..end].trim_end()),
        None => text,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    const ALERTING: MessageAlertContext = MessageAlertContext {
        notifications_enabled: true,
        is_mention_or_direct: true,
        is_new_message: true,
        is_own_message: false,
        is_sender_ignored: false,
        is_conversation_open: false,
        is_window_active: true,
    };

    #[test]
    fn every_excluded_case_is_silent() {
        assert!(should_alert(ALERTING));
        for excluded in [
            MessageAlertContext {
                notifications_enabled: false,
                ..ALERTING
            },
            MessageAlertContext {
                is_mention_or_direct: false,
                ..ALERTING
            },
            MessageAlertContext {
                is_new_message: false,
                ..ALERTING
            },
            MessageAlertContext {
                is_own_message: true,
                ..ALERTING
            },
            MessageAlertContext {
                is_sender_ignored: true,
                ..ALERTING
            },
        ] {
            assert!(!should_alert(excluded), "{excluded:?}");
        }
    }

    #[test]
    fn only_the_conversation_being_read_is_silent() {
        for (is_conversation_open, is_window_active, expected) in [
            (true, true, false),
            (true, false, true),
            (false, true, true),
            (false, false, true),
        ] {
            assert_eq!(
                should_alert(MessageAlertContext {
                    is_conversation_open,
                    is_window_active,
                    ..ALERTING
                }),
                expected
            );
        }
    }

    #[test]
    fn text_names_the_sender_and_can_hide_the_message() {
        assert_eq!(direct_title("Maya"), "Maya");
        assert_eq!(
            mention_title("Maya", false, Some("lobby")),
            "Maya mentioned you in #lobby"
        );
        assert_eq!(
            mention_title("Maya", true, Some("lobby")),
            "Maya mentioned everyone in #lobby"
        );
        assert_eq!(mention_title("Maya", false, None), "Maya mentioned you");

        assert_eq!(body(" see\nyou  there ", false, true), "see you there");
        assert_eq!(body("see you there", true, false), "New message");
        assert_eq!(body(" ", true, true), "Sent an image");
        assert_eq!(body(&"字".repeat(200), false, true), "字".repeat(200));
        assert_eq!(
            body(&"字".repeat(201), false, true),
            format!("{}…", "字".repeat(200))
        );
    }

    #[test]
    fn target_round_trips_and_debug_output_is_redacted() {
        let target = MessageAlertTarget {
            server_key: "http://127.0.0.1:8080".to_string(),
            is_direct: true,
            conversation_id: "maya".to_string(),
        };
        assert_eq!(
            MessageAlertTarget::from_action_target(target.to_action_target()).as_ref(),
            Some(&target)
        );
        let parts = |kind: &str, id: &str| (String::new(), kind.to_string(), id.to_string());
        assert!(MessageAlertTarget::from_action_target(parts("other", "maya")).is_none());
        assert!(MessageAlertTarget::from_action_target(parts("direct", " ")).is_none());

        let alert = MessageAlert {
            message_id: "dm-1".to_string(),
            target,
            title: "Maya".to_string(),
            body: "secret plan".to_string(),
        };
        let debug = format!("{alert:?} {:?}", alert.target).to_lowercase();
        assert!(!debug.contains("maya") && !debug.contains("secret"));
    }
}
