//! Deterministic, zero-dependency `@user` / `@all` mention helpers.

use std::collections::HashSet;

use serde::{Deserialize, Serialize};

use crate::{ChatMessage, MessageScope};

/// Candidate entry for `@` mention autocomplete menus.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct MentionCandidate {
    pub identity: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub display_name: Option<String>,
}

/// Active `@query` byte span located immediately before the composer cursor.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ActiveMentionQuery {
    pub start_byte: usize,
    pub end_byte: usize,
    pub query: String,
}

/// Segment of a message body after boundary-safe mention tokenization.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum MentionToken {
    Plain(String),
    MentionAll(String),
    MentionUser { raw: String, identity: String },
}

fn is_mention_trigger_prefix(ch: char) -> bool {
    ch.is_whitespace() || matches!(ch, '(' | '[' | '{' | '"' | '\'' | '，' | '（')
}

fn is_identity_continuation_char(ch: char) -> bool {
    ch.is_alphanumeric() || ch == '_' || ch == '-'
}

fn is_mention_boundary_after(after: &str) -> bool {
    let mut chars = after.chars();
    let Some(next) = chars.next() else {
        return true;
    };
    if is_identity_continuation_char(next) {
        return false;
    }
    if next == '.' {
        // Treat trailing sentence periods (e.g. "Hi @all.") as boundaries,
        // while keeping dotted identifiers/domains (e.g. "@alice.smith") intact.
        return !matches!(chars.next(), Some(ch) if is_identity_continuation_char(ch));
    }
    true
}

fn effective_candidate_display_name(candidate: &MentionCandidate) -> &str {
    candidate
        .display_name
        .as_deref()
        .map(str::trim)
        .filter(|name| !name.is_empty())
        .unwrap_or(candidate.identity.as_str())
}

/// Extracts the active `@query` ending at `cursor_byte`, if any.
///
/// Returns `None` without panicking when `cursor_byte` is out of bounds or not
/// on a UTF-8 character boundary, when whitespace appears between `@` and the
/// cursor, or when `@` is preceded by a non-boundary character (such as in an
/// email address like `foo@bar`).
pub fn extract_active_mention_query(text: &str, cursor_byte: usize) -> Option<ActiveMentionQuery> {
    if cursor_byte > text.len() || !text.is_char_boundary(cursor_byte) {
        return None;
    }
    let before = &text[..cursor_byte];
    for (idx, ch) in before.char_indices().rev() {
        if ch.is_whitespace() {
            return None;
        }
        if ch == '@' {
            let valid_prefix = before[..idx]
                .chars()
                .next_back()
                .is_none_or(is_mention_trigger_prefix);
            if !valid_prefix {
                return None;
            }
            let query_start = idx + '@'.len_utf8();
            return Some(ActiveMentionQuery {
                start_byte: idx,
                end_byte: cursor_byte,
                query: before[query_start..].to_string(),
            });
        }
    }
    None
}

/// Filters, deduplicates, ranks, and caps mention autocomplete candidates.
///
/// Excludes `self_identity`, matches case-insensitively against `identity` and
/// trimmed `display_name`, ranks prefix matches before substring matches,
/// breaks ties deterministically by effective display name and identity, and
/// prepends synthetic `@all` when `include_all` is `true` and the query is
/// empty or a prefix of `"all"` / `"everyone"`.
pub fn filter_mention_candidates(
    candidates: &[MentionCandidate],
    query: &str,
    include_all: bool,
    self_identity: Option<&str>,
    limit: usize,
) -> Vec<MentionCandidate> {
    if limit == 0 {
        return Vec::new();
    }

    let norm_query = query.trim().to_lowercase();
    let self_id = self_identity.map(str::trim).filter(|s| !s.is_empty());

    let mut result: Vec<MentionCandidate> = Vec::new();
    let mut seen: HashSet<&str> = HashSet::new();

    if include_all
        && (norm_query.is_empty()
            || "all".starts_with(&norm_query)
            || "everyone".starts_with(&norm_query))
    {
        seen.insert("all");
        result.push(MentionCandidate {
            identity: "all".to_string(),
            display_name: Some("all".to_string()),
        });
        if result.len() == limit {
            return result;
        }
    }

    let mut matched: Vec<(u8, String, &str, &MentionCandidate)> = Vec::new();
    for candidate in candidates {
        let id = candidate.identity.trim();
        if id.is_empty() || self_id == Some(id) || !seen.insert(id) {
            continue;
        }
        let effective_name = effective_candidate_display_name(candidate);
        let id_lower = id.to_lowercase();
        let name_lower = effective_name.to_lowercase();

        let rank = if norm_query.is_empty()
            || name_lower.starts_with(&norm_query)
            || id_lower.starts_with(&norm_query)
        {
            0
        } else if name_lower.contains(&norm_query) || id_lower.contains(&norm_query) {
            1
        } else {
            continue;
        };

        matched.push((rank, name_lower, effective_name, candidate));
    }

    matched.sort_by(|a, b| {
        a.0.cmp(&b.0)
            .then_with(|| a.1.cmp(&b.1))
            .then_with(|| a.2.cmp(b.2))
            .then_with(|| a.3.identity.cmp(&b.3.identity))
    });

    let remaining = limit - result.len();
    result.extend(
        matched
            .into_iter()
            .take(remaining)
            .map(|entry| entry.3.clone()),
    );
    result
}

/// Returns `true` when `message` notifies `identity` via `@all` (non-DM scopes
/// only) or an exact entry in `mention_identities`, excluding self-sent
/// messages and blank identities.
pub fn is_message_mentioning_user(message: &ChatMessage, identity: &str) -> bool {
    if identity.trim().is_empty() {
        return false;
    }
    if message.sender_identity == identity {
        return false;
    }
    if message.mention_all && message.scope != MessageScope::Direct {
        return true;
    }
    message.mention_identities.iter().any(|m| m == identity)
}

/// Tokenizes `body` into plain spans and boundary-delimited mention tokens.
///
/// Concatenating every token's raw text reconstructs `body` byte-for-byte.
/// `@all` is highlighted only when `mention_all` is `true`, and `@<identity>`
/// is highlighted only when `<identity>` appears in `mention_identities`
/// (preferring the longest matching identity on prefix overlap).
pub fn tokenize_message_mentions(
    body: &str,
    mention_identities: &[String],
    mention_all: bool,
) -> Vec<MentionToken> {
    if body.is_empty() {
        return Vec::new();
    }

    let mut seen: HashSet<&str> = HashSet::new();
    let mut identities: Vec<&str> = mention_identities
        .iter()
        .map(String::as_str)
        .filter(|id| !id.is_empty() && seen.insert(id))
        .collect();
    identities.sort_by(|a, b| b.len().cmp(&a.len()).then_with(|| a.cmp(b)));

    let mut tokens: Vec<MentionToken> = Vec::new();
    let mut plain_start: usize = 0;
    let mut pos: usize = 0;

    while pos < body.len() {
        let rest = &body[pos..];
        let Some(ch) = rest.chars().next() else {
            break;
        };
        if ch != '@' {
            pos += ch.len_utf8();
            continue;
        }

        let valid_prefix = body[..pos]
            .chars()
            .next_back()
            .is_none_or(is_mention_trigger_prefix);
        if !valid_prefix {
            pos += ch.len_utf8();
            continue;
        }

        let after_at = &rest['@'.len_utf8()..];
        let mut matched: Option<(usize, MentionToken)> = None;

        if mention_all {
            if let Some(after_all) = after_at.strip_prefix("all") {
                if is_mention_boundary_after(after_all) {
                    let raw_len = '@'.len_utf8() + "all".len();
                    let raw = body[pos..pos + raw_len].to_string();
                    matched = Some((pos + raw_len, MentionToken::MentionAll(raw)));
                }
            }
        }

        if matched.is_none() {
            for &id in &identities {
                if let Some(after_id) = after_at.strip_prefix(id) {
                    if is_mention_boundary_after(after_id) {
                        let raw_len = '@'.len_utf8() + id.len();
                        let raw = body[pos..pos + raw_len].to_string();
                        matched = Some((
                            pos + raw_len,
                            MentionToken::MentionUser {
                                raw,
                                identity: id.to_string(),
                            },
                        ));
                        break;
                    }
                }
            }
        }

        if let Some((end, token)) = matched {
            if pos > plain_start {
                tokens.push(MentionToken::Plain(body[plain_start..pos].to_string()));
            }
            tokens.push(token);
            pos = end;
            plain_start = end;
        } else {
            pos += ch.len_utf8();
        }
    }

    if plain_start < body.len() {
        tokens.push(MentionToken::Plain(body[plain_start..].to_string()));
    }

    tokens
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::MessageFormat;

    fn sample_message(
        scope: MessageScope,
        sender: &str,
        mention_identities: Vec<&str>,
        mention_all: bool,
    ) -> ChatMessage {
        ChatMessage {
            id: "msg-1".to_string(),
            seq: 1,
            client_msg_id: "11111111-2222-4333-8444-555555555555".to_string(),
            scope,
            channel_id: if scope == MessageScope::Direct {
                None
            } else {
                Some("root".to_string())
            },
            sender_identity: sender.to_string(),
            sender_display_name: None,
            recipient_identity: if scope == MessageScope::Direct {
                Some("bob".to_string())
            } else {
                None
            },
            body: "hello".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: Vec::new(),
            mention_identities: mention_identities.into_iter().map(str::to_string).collect(),
            mention_all,
            created_at: "2026-12-26T00:00:00Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        }
    }

    fn reconstruct(tokens: &[MentionToken]) -> String {
        tokens
            .iter()
            .map(|token| match token {
                MentionToken::Plain(s) | MentionToken::MentionAll(s) => s.as_str(),
                MentionToken::MentionUser { raw, .. } => raw.as_str(),
            })
            .collect()
    }

    #[test]
    fn extract_active_mention_query_handles_boundaries_emails_and_utf8() {
        assert_eq!(
            extract_active_mention_query("@ali", 4),
            Some(ActiveMentionQuery {
                start_byte: 0,
                end_byte: 4,
                query: "ali".to_string(),
            })
        );
        assert_eq!(
            extract_active_mention_query("@", 1),
            Some(ActiveMentionQuery {
                start_byte: 0,
                end_byte: 1,
                query: String::new(),
            })
        );

        for prefix in [" ", "\t", "\n", "(", "[", "{", "\"", "'", "，", "（"] {
            let text = format!("hi{prefix}@bob");
            let expected_start = format!("hi{prefix}").len();
            assert_eq!(
                extract_active_mention_query(&text, text.len()),
                Some(ActiveMentionQuery {
                    start_byte: expected_start,
                    end_byte: text.len(),
                    query: "bob".to_string(),
                }),
                "failed for prefix {prefix:?}"
            );
        }

        // Reject emails, doubled `@`, and whitespace breaks.
        assert_eq!(extract_active_mention_query("a@b", 3), None);
        assert_eq!(extract_active_mention_query("foo@bar.com", 11), None);
        assert_eq!(extract_active_mention_query("@@alice", 7), None);
        assert_eq!(extract_active_mention_query("hi @alice bob", 13), None);
        assert_eq!(extract_active_mention_query("no mention", 10), None);
        assert_eq!(extract_active_mention_query("", 0), None);
        assert_eq!(extract_active_mention_query("@alice", 0), None);

        // UTF-8 / CJK safety and invalid/mid-char cursors never panic.
        let cjk = "你好（@小王";
        let mid_char = cjk.len() - 1;
        assert!(!cjk.is_char_boundary(mid_char));
        assert_eq!(extract_active_mention_query(cjk, mid_char), None);
        assert_eq!(extract_active_mention_query(cjk, cjk.len() + 10), None);
        let at_pos = cjk.find('@').unwrap();
        assert_eq!(
            extract_active_mention_query(cjk, cjk.len()),
            Some(ActiveMentionQuery {
                start_byte: at_pos,
                end_byte: cjk.len(),
                query: "小王".to_string(),
            })
        );
    }

    #[test]
    fn filter_mention_candidates_ranks_dedups_gates_and_caps() {
        let candidates = vec![
            MentionCandidate {
                identity: "zoe".to_string(),
                display_name: Some("Alice Sub".to_string()),
            },
            MentionCandidate {
                identity: "bob".to_string(),
                display_name: Some("Bobby".to_string()),
            },
            MentionCandidate {
                identity: "alice".to_string(),
                display_name: Some("Alice".to_string()),
            },
            MentionCandidate {
                identity: "alice".to_string(),
                display_name: Some("Alice Duplicate".to_string()),
            },
            MentionCandidate {
                identity: "malice".to_string(),
                display_name: Some("Malice".to_string()),
            },
            MentionCandidate {
                identity: "carol".to_string(),
                display_name: Some("  ".to_string()),
            },
            MentionCandidate {
                identity: "all".to_string(),
                display_name: Some("All User".to_string()),
            },
            MentionCandidate {
                identity: "   ".to_string(),
                display_name: Some("Blank".to_string()),
            },
        ];

        // limit == 0 always returns empty.
        assert!(filter_mention_candidates(&candidates, "", true, None, 0).is_empty());

        // Empty query with include_all puts synthetic @all first, excludes self and blank id.
        let empty_q = filter_mention_candidates(&candidates, "", true, Some("bob"), 10);
        assert_eq!(empty_q[0].identity, "all");
        assert_eq!(empty_q[0].display_name.as_deref(), Some("all"));
        assert_eq!(
            empty_q.iter().filter(|c| c.identity == "all").count(),
            1,
            "synthetic @all must dedup user with identity 'all'"
        );
        assert!(empty_q.iter().all(|c| c.identity != "bob"));
        assert!(empty_q.iter().all(|c| !c.identity.trim().is_empty()));
        assert_eq!(empty_q.iter().filter(|c| c.identity == "alice").count(), 1);
        assert_eq!(
            empty_q
                .iter()
                .find(|c| c.identity == "alice")
                .unwrap()
                .display_name
                .as_deref(),
            Some("Alice")
        );

        // Deterministic tie-breaking: Alice (alice), Alice Sub (zoe), carol (fallback to id), Malice.
        let ids: Vec<&str> = empty_q.iter().map(|c| c.identity.as_str()).collect();
        assert_eq!(ids, vec!["all", "alice", "zoe", "carol", "malice"]);

        // Prefix before substring ranking.
        let ali = filter_mention_candidates(&candidates, "ALI", false, None, 10);
        let ali_ids: Vec<&str> = ali.iter().map(|c| c.identity.as_str()).collect();
        assert_eq!(ali_ids, vec!["alice", "zoe", "malice"]);

        // include_all matches prefix of "all" and "everyone" when enabled, never when disabled.
        let every = filter_mention_candidates(&candidates, "ever", true, None, 5);
        assert_eq!(every.len(), 1);
        assert_eq!(every[0].identity, "all");
        assert!(filter_mention_candidates(&candidates, "ever", false, None, 5).is_empty());

        // Cap with limit == 1 when include_all matches returns only synthetic @all.
        let capped = filter_mention_candidates(&candidates, "al", true, None, 1);
        assert_eq!(capped.len(), 1);
        assert_eq!(capped[0].identity, "all");
    }

    #[test]
    fn is_message_mentioning_user_handles_scopes_and_self_exclusion() {
        let ch_direct = sample_message(MessageScope::Channel, "alice", vec!["bob"], false);
        assert!(is_message_mentioning_user(&ch_direct, "bob"));
        assert!(!is_message_mentioning_user(&ch_direct, "carol"));
        assert!(!is_message_mentioning_user(&ch_direct, ""));
        assert!(!is_message_mentioning_user(&ch_direct, "   "));

        // Self-sender excluded even when listed in mention_identities or mention_all.
        let self_msg = sample_message(MessageScope::Channel, "alice", vec!["alice"], true);
        assert!(!is_message_mentioning_user(&self_msg, "alice"));

        // @all triggers on Channel and Tree, never on Direct.
        let ch_all = sample_message(MessageScope::Channel, "alice", vec![], true);
        assert!(is_message_mentioning_user(&ch_all, "bob"));
        let tree_all = sample_message(MessageScope::Tree, "alice", vec![], true);
        assert!(is_message_mentioning_user(&tree_all, "bob"));
        let dm_all = sample_message(MessageScope::Direct, "alice", vec![], true);
        assert!(!is_message_mentioning_user(&dm_all, "bob"));

        // Explicit identity on Direct still matches recipient.
        let dm_user = sample_message(MessageScope::Direct, "alice", vec!["bob"], true);
        assert!(is_message_mentioning_user(&dm_user, "bob"));
    }

    #[test]
    fn tokenize_message_mentions_reconstructs_and_respects_boundaries() {
        assert!(tokenize_message_mentions("", &["alice".into()], true).is_empty());

        let body =
            "Hey @all! Check @alice, @alice-smith, foo@all, @alpha, @alice_1, a@alice, and (@小王).";
        let ids = vec![
            "alice".to_string(),
            "alice-smith".to_string(),
            "小王".to_string(),
        ];
        let tokens = tokenize_message_mentions(body, &ids, true);
        assert_eq!(reconstruct(&tokens), body);
        assert_eq!(
            tokens,
            vec![
                MentionToken::Plain("Hey ".to_string()),
                MentionToken::MentionAll("@all".to_string()),
                MentionToken::Plain("! Check ".to_string()),
                MentionToken::MentionUser {
                    raw: "@alice".to_string(),
                    identity: "alice".to_string(),
                },
                MentionToken::Plain(", ".to_string()),
                MentionToken::MentionUser {
                    raw: "@alice-smith".to_string(),
                    identity: "alice-smith".to_string(),
                },
                MentionToken::Plain(", foo@all, @alpha, @alice_1, a@alice, and (".to_string()),
                MentionToken::MentionUser {
                    raw: "@小王".to_string(),
                    identity: "小王".to_string(),
                },
                MentionToken::Plain(").".to_string()),
            ]
        );

        // When mention_all is false, @all remains plain text.
        let no_all = tokenize_message_mentions("Ping @all and @alice.", &["alice".into()], false);
        assert_eq!(reconstruct(&no_all), "Ping @all and @alice.");
        assert_eq!(
            no_all,
            vec![
                MentionToken::Plain("Ping @all and ".to_string()),
                MentionToken::MentionUser {
                    raw: "@alice".to_string(),
                    identity: "alice".to_string(),
                },
                MentionToken::Plain(".".to_string()),
            ]
        );

        // Dotted identifier is not partially matched when only prefix is listed.
        let dotted =
            tokenize_message_mentions("mail @alice.smith or @alice.", &["alice".into()], false);
        assert_eq!(reconstruct(&dotted), "mail @alice.smith or @alice.");
        assert_eq!(
            dotted,
            vec![
                MentionToken::Plain("mail @alice.smith or ".to_string()),
                MentionToken::MentionUser {
                    raw: "@alice".to_string(),
                    identity: "alice".to_string(),
                },
                MentionToken::Plain(".".to_string()),
            ]
        );

        // Unlisted mention stays plain.
        let plain_only = tokenize_message_mentions("hi @bob", &["alice".into()], false);
        assert_eq!(plain_only, vec![MentionToken::Plain("hi @bob".to_string())]);
    }
}
