//! Shared image attachment DTOs, upload limits, ID validators, and magic-byte
//! MIME sniffing helpers aligned with `protocol/openapi.yaml` and
//! `server/internal/attachments/`.

use std::collections::HashSet;
use std::fmt;

use serde::{Deserialize, Serialize};

/// Maximum accepted attachment upload size in bytes (10 MiB).
pub const MAX_ATTACHMENT_UPLOAD_BYTES: usize = 10 * 1024 * 1024;
/// Server-side maximum allowed image width or height (pixels).
pub const MAX_ATTACHMENT_DIMENSION: u32 = 8192;
/// Client-side target maximum image width or height before upload (pixels).
pub const MAX_CLIENT_IMAGE_DIMENSION: u32 = 2048;
/// Maximum number of attachment IDs allowed on a single message.
pub const MAX_ATTACHMENTS_PER_MESSAGE: usize = 10;
/// Canonical MIME types accepted by the attachment upload endpoint.
pub const ALLOWED_ATTACHMENT_MIME_TYPES: &[&str] =
    &["image/png", "image/jpeg", "image/webp", "image/gif"];

/// Stored representation variant of an image attachment.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum AttachmentVariant {
    Original,
    Thumb,
}

/// Image attachment response metadata aligned 1:1 with `protocol/openapi.yaml`
/// `AttachmentResponse`.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct Attachment {
    pub id: String,
    pub mime_type: String,
    pub width: u32,
    pub height: u32,
    pub size_bytes: i64,
    pub url: String,
    pub thumb_url: String,
    pub created_at: String,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub expires_at: Option<String>,
}

/// Validation failure returned by [`validate_attachment_ids`].
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum AttachmentValidationError {
    /// More than [`MAX_ATTACHMENTS_PER_MESSAGE`] attachment IDs were supplied.
    TooManyAttachments { count: usize, max: usize },
    /// An attachment ID appeared more than once in the list.
    DuplicateId(String),
    /// An attachment ID did not match `^att_[0-9a-f]{32}$`.
    InvalidId(String),
}

impl fmt::Display for AttachmentValidationError {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        match self {
            Self::TooManyAttachments { count, max } => {
                write!(f, "too many attachments: {count} exceeds maximum of {max}")
            }
            Self::DuplicateId(id) => write!(f, "duplicate attachment id: {id}"),
            Self::InvalidId(id) => write!(f, "invalid attachment id: {id}"),
        }
    }
}

impl std::error::Error for AttachmentValidationError {}

/// Returns `true` if `id` strictly matches `^att_[0-9a-f]{32}$` (lowercase hex only).
pub fn is_valid_attachment_id(id: &str) -> bool {
    let Some(hex) = id.strip_prefix("att_") else {
        return false;
    };
    hex.len() == 32
        && hex
            .bytes()
            .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b))
}

/// Validates a slice of attachment IDs intended for a single message.
///
/// Rejects slices exceeding [`MAX_ATTACHMENTS_PER_MESSAGE`], malformed IDs,
/// and duplicate IDs.
pub fn validate_attachment_ids(ids: &[String]) -> Result<(), AttachmentValidationError> {
    if ids.len() > MAX_ATTACHMENTS_PER_MESSAGE {
        return Err(AttachmentValidationError::TooManyAttachments {
            count: ids.len(),
            max: MAX_ATTACHMENTS_PER_MESSAGE,
        });
    }

    let mut seen = HashSet::with_capacity(ids.len());
    for id in ids {
        if !is_valid_attachment_id(id) {
            return Err(AttachmentValidationError::InvalidId(id.clone()));
        }
        if !seen.insert(id.as_str()) {
            return Err(AttachmentValidationError::DuplicateId(id.clone()));
        }
    }

    Ok(())
}

/// Returns `true` if `mime` is a case-insensitive exact match for one of
/// [`ALLOWED_ATTACHMENT_MIME_TYPES`].
pub fn is_allowed_attachment_mime(mime: &str) -> bool {
    ALLOWED_ATTACHMENT_MIME_TYPES
        .iter()
        .any(|allowed| mime.eq_ignore_ascii_case(allowed))
}

/// Strictly sniffs an allowed image MIME type from raw magic bytes.
///
/// Recognizes PNG, JPEG, WebP (`RIFF....WEBP`), and GIF (`GIF87a`/`GIF89a`).
/// Returns `None` for SVG, XML, HTML, scripts, executables, archives,
/// truncated headers, and empty buffers.
pub fn sniff_image_mime(bytes: &[u8]) -> Option<&'static str> {
    if bytes.is_empty() {
        return None;
    }

    // Explicitly reject text/markup prefixes before checking binary magic signatures.
    let prefix_len = bytes.len().min(512);
    if let Ok(prefix_text) = std::str::from_utf8(&bytes[..prefix_len]) {
        let trimmed = prefix_text.trim_start().to_ascii_lowercase();
        for forbidden in [
            "<svg",
            "<?xml",
            "<!doctype",
            "<html",
            "<script",
            "<head",
            "<body",
        ] {
            if trimmed.starts_with(forbidden) {
                return None;
            }
        }
    }

    if bytes.starts_with(&[0x89, b'P', b'N', b'G', 0x0d, 0x0a, 0x1a, 0x0a]) {
        return Some("image/png");
    }
    if bytes.starts_with(&[0xff, 0xd8, 0xff]) {
        return Some("image/jpeg");
    }
    if bytes.starts_with(b"GIF87a") || bytes.starts_with(b"GIF89a") {
        return Some("image/gif");
    }
    if bytes.len() >= 12 && bytes.starts_with(b"RIFF") && &bytes[8..12] == b"WEBP" {
        return Some("image/webp");
    }

    None
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ChatMessage, CreateMessageRequest, MessageFormat, MessageScope};

    fn valid_id(fill: char) -> String {
        format!("att_{}", std::iter::repeat_n(fill, 32).collect::<String>())
    }

    fn valid_id_with_suffix(hex_suffix: u8) -> String {
        format!("att_{hex_suffix:032x}")
    }

    #[test]
    fn constants_match_openapi_and_server_contract() {
        assert_eq!(MAX_ATTACHMENT_UPLOAD_BYTES, 10 * 1024 * 1024);
        assert_eq!(MAX_ATTACHMENT_DIMENSION, 8192);
        assert_eq!(MAX_CLIENT_IMAGE_DIMENSION, 2048);
        assert_eq!(MAX_ATTACHMENTS_PER_MESSAGE, 10);
        assert_eq!(
            ALLOWED_ATTACHMENT_MIME_TYPES,
            &["image/png", "image/jpeg", "image/webp", "image/gif"]
        );
    }

    #[test]
    fn attachment_variant_and_dto_serde_roundtrip() {
        assert_eq!(
            serde_json::to_string(&AttachmentVariant::Original).unwrap(),
            r#""original""#
        );
        assert_eq!(
            serde_json::to_string(&AttachmentVariant::Thumb).unwrap(),
            r#""thumb""#
        );
        assert_eq!(
            serde_json::from_str::<AttachmentVariant>(r#""original""#).unwrap(),
            AttachmentVariant::Original
        );
        assert_eq!(
            serde_json::from_str::<AttachmentVariant>(r#""thumb""#).unwrap(),
            AttachmentVariant::Thumb
        );

        let full_json = r#"{
            "id": "att_0123456789abcdef0123456789abcdef",
            "mime_type": "image/webp",
            "width": 1920,
            "height": 1080,
            "size_bytes": 204800,
            "url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef",
            "thumb_url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=thumb",
            "created_at": "2026-12-25T00:00:00Z",
            "expires_at": "2026-12-25T01:00:00Z"
        }"#;
        let att: Attachment = serde_json::from_str(full_json).expect("valid Attachment");
        assert_eq!(att.id, "att_0123456789abcdef0123456789abcdef");
        assert_eq!(att.mime_type, "image/webp");
        assert_eq!(att.width, 1920);
        assert_eq!(att.height, 1080);
        assert_eq!(att.size_bytes, 204800);
        assert_eq!(att.expires_at.as_deref(), Some("2026-12-25T01:00:00Z"));
        let round_tripped: Attachment =
            serde_json::from_str(&serde_json::to_string(&att).unwrap()).unwrap();
        assert_eq!(round_tripped, att);

        let without_expiry = r#"{
            "id": "att_abcdef0123456789abcdef0123456789",
            "mime_type": "image/png",
            "width": 16,
            "height": 16,
            "size_bytes": 68,
            "url": "/api/v1/attachments/att_abcdef0123456789abcdef0123456789",
            "thumb_url": "/api/v1/attachments/att_abcdef0123456789abcdef0123456789?variant=thumb",
            "created_at": "2026-12-25T00:00:00Z"
        }"#;
        let att_no_exp: Attachment =
            serde_json::from_str(without_expiry).expect("valid Attachment without expires_at");
        assert!(att_no_exp.expires_at.is_none());
        let encoded = serde_json::to_value(&att_no_exp).unwrap();
        assert!(encoded.get("expires_at").is_none());
    }

    #[test]
    fn chat_message_and_create_request_attachment_ids_roundtrip_and_compat() {
        let legacy_msg = r#"{
            "id": "msg-1",
            "seq": 1,
            "client_msg_id": "11111111-2222-4333-8444-555555555555",
            "scope": "channel",
            "channel_id": "root",
            "sender_identity": "alice",
            "body": "hello",
            "format": "plain",
            "created_at": "2026-12-25T00:00:00Z"
        }"#;
        let msg: ChatMessage = serde_json::from_str(legacy_msg).expect("legacy ChatMessage");
        assert!(msg.attachment_ids.is_empty());
        let encoded_msg = serde_json::to_value(&msg).unwrap();
        assert!(encoded_msg.get("attachment_ids").is_none());

        let att_id = valid_id_with_suffix(1);
        let msg_with_att = ChatMessage {
            id: "msg-2".to_string(),
            seq: 2,
            client_msg_id: "11111111-2222-4333-8444-555555555556".to_string(),
            scope: MessageScope::Channel,
            channel_id: Some("root".to_string()),
            sender_identity: "alice".to_string(),
            sender_display_name: None,
            recipient_identity: None,
            body: String::new(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            tree_root_id: None,
            attachment_ids: vec![att_id.clone()],
            mention_identities: Vec::new(),
            mention_all: false,
            created_at: "2026-12-25T00:00:01Z".to_string(),
            edited_at: None,
            deleted_at: None,
            reactions: Vec::new(),
        };
        let encoded_with_att = serde_json::to_value(&msg_with_att).unwrap();
        assert_eq!(
            encoded_with_att["attachment_ids"],
            serde_json::json!([att_id])
        );
        let decoded_with_att: ChatMessage = serde_json::from_value(encoded_with_att).unwrap();
        assert_eq!(decoded_with_att, msg_with_att);

        let legacy_req = r#"{
            "client_msg_id": "11111111-2222-4333-8444-555555555557",
            "body": "hi"
        }"#;
        let req: CreateMessageRequest =
            serde_json::from_str(legacy_req).expect("legacy CreateMessageRequest");
        assert!(req.attachment_ids.is_empty());
        assert!(serde_json::to_value(&req)
            .unwrap()
            .get("attachment_ids")
            .is_none());

        let req_with_att = CreateMessageRequest {
            client_msg_id: "11111111-2222-4333-8444-555555555558".to_string(),
            sender_identity: None,
            sender_display_name: None,
            body: "look".to_string(),
            format: MessageFormat::Plain,
            reply_to_id: None,
            attachment_ids: vec![valid_id_with_suffix(2), valid_id_with_suffix(3)],
            mention_identities: Vec::new(),
            mention_all: false,
        };
        let req_val = serde_json::to_value(&req_with_att).unwrap();
        assert_eq!(req_val["attachment_ids"].as_array().unwrap().len(), 2);
        let req_rt: CreateMessageRequest = serde_json::from_value(req_val).unwrap();
        assert_eq!(req_rt, req_with_att);
    }

    #[test]
    fn validates_attachment_id_boundaries() {
        assert!(is_valid_attachment_id(
            "att_0123456789abcdef0123456789abcdef"
        ));
        assert!(is_valid_attachment_id(&valid_id('0')));
        assert!(is_valid_attachment_id(&valid_id('f')));

        assert!(!is_valid_attachment_id(""));
        assert!(!is_valid_attachment_id("att_"));
        assert!(!is_valid_attachment_id(
            "att_0123456789abcdef0123456789abcde"
        )); // 31 chars
        assert!(!is_valid_attachment_id(
            "att_0123456789abcdef0123456789abcdef0"
        )); // 33 chars
        assert!(!is_valid_attachment_id(
            "att_0123456789ABCDEF0123456789abcdef"
        )); // uppercase hex
        assert!(!is_valid_attachment_id(
            "att_0123456789abcdef0123456789abcdeg"
        )); // non-hex
        assert!(!is_valid_attachment_id(
            "img_0123456789abcdef0123456789abcdef"
        )); // wrong prefix
        assert!(!is_valid_attachment_id(
            "att_0123456789abcdef0123456789abcdef "
        )); // trailing space
        assert!(!is_valid_attachment_id(
            " att_0123456789abcdef0123456789abcdef"
        )); // leading space
        assert!(!is_valid_attachment_id(
            "att_../23456789abcdef0123456789abcdef"
        ));
    }

    #[test]
    fn validate_attachment_ids_rejects_overflow_duplicates_and_malformed() {
        assert!(validate_attachment_ids(&[]).is_ok());

        let ten: Vec<String> = (0..MAX_ATTACHMENTS_PER_MESSAGE)
            .map(|i| valid_id_with_suffix(i as u8))
            .collect();
        assert!(validate_attachment_ids(&ten).is_ok());

        let mut eleven = ten.clone();
        eleven.push(valid_id_with_suffix(10));
        assert_eq!(
            validate_attachment_ids(&eleven),
            Err(AttachmentValidationError::TooManyAttachments { count: 11, max: 10 })
        );

        let dup = valid_id_with_suffix(1);
        assert_eq!(
            validate_attachment_ids(&[dup.clone(), dup.clone()]),
            Err(AttachmentValidationError::DuplicateId(dup))
        );

        let bad = "att_BAD".to_string();
        assert_eq!(
            validate_attachment_ids(&[valid_id_with_suffix(0), bad.clone()]),
            Err(AttachmentValidationError::InvalidId(bad))
        );
    }

    #[test]
    fn is_allowed_attachment_mime_is_case_insensitive_exact_match() {
        assert!(is_allowed_attachment_mime("image/png"));
        assert!(is_allowed_attachment_mime("IMAGE/PNG"));
        assert!(is_allowed_attachment_mime("Image/Jpeg"));
        assert!(is_allowed_attachment_mime("image/webp"));
        assert!(is_allowed_attachment_mime("image/GIF"));

        assert!(!is_allowed_attachment_mime("image/svg+xml"));
        assert!(!is_allowed_attachment_mime("image/jpg"));
        assert!(!is_allowed_attachment_mime("image/png; charset=utf-8"));
        assert!(!is_allowed_attachment_mime(" image/png"));
        assert!(!is_allowed_attachment_mime("image/png "));
        assert!(!is_allowed_attachment_mime("text/html"));
        assert!(!is_allowed_attachment_mime(""));
    }

    #[test]
    fn sniff_image_mime_detects_valid_images_and_rejects_unsafe_inputs() {
        assert_eq!(
            sniff_image_mime(b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR"),
            Some("image/png")
        );
        assert_eq!(sniff_image_mime(b"\x89PNG\r\n\x1a\n"), Some("image/png"));
        assert_eq!(
            sniff_image_mime(&[0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, b'J', b'F', b'I', b'F', 0, 1]),
            Some("image/jpeg")
        );
        assert_eq!(sniff_image_mime(&[0xff, 0xd8, 0xff]), Some("image/jpeg"));
        assert_eq!(
            sniff_image_mime(b"RIFF\x24\x00\x00\x00WEBPVP8 "),
            Some("image/webp")
        );
        assert_eq!(
            sniff_image_mime(b"GIF87a\x01\x00\x01\x00\x00\x00"),
            Some("image/gif")
        );
        assert_eq!(sniff_image_mime(b"GIF89a"), Some("image/gif"));

        // Rejected markup, executables, archives, and non-WebP RIFF containers.
        assert_eq!(
            sniff_image_mime(b"<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>"),
            None
        );
        assert_eq!(
            sniff_image_mime(b"  <?xml version=\"1.0\"?><svg></svg>"),
            None
        );
        assert_eq!(sniff_image_mime(b"<!DOCTYPE html><html></html>"), None);
        assert_eq!(
            sniff_image_mime(b"<html><body><script>alert(1)</script></body></html>"),
            None
        );
        assert_eq!(
            sniff_image_mime(b"<script>alert(1)</script>\x89PNG\r\n\x1a\n"),
            None
        );
        assert_eq!(
            sniff_image_mime(b"\x7fELF\x02\x01\x01\x00\x00\x00\x00\x00"),
            None
        );
        assert_eq!(
            sniff_image_mime(b"MZ\x90\x00\x03\x00\x00\x00\x04\x00\x00\x00"),
            None
        );
        assert_eq!(sniff_image_mime(b"#!/bin/sh\necho hi"), None);
        assert_eq!(
            sniff_image_mime(b"PK\x03\x04\x14\x00\x00\x00\x00\x00\x00\x00"),
            None
        );
        assert_eq!(sniff_image_mime(b"RIFF\x24\x00\x00\x00WAVEfmt "), None);
        assert_eq!(sniff_image_mime(b"RIFF\x24\x00\x00\x00AVI LIST"), None);

        // Truncated and empty buffers.
        assert_eq!(sniff_image_mime(b""), None);
        assert_eq!(sniff_image_mime(b"\x89PNG\r\n\x1a"), None);
        assert_eq!(sniff_image_mime(&[0xff, 0xd8]), None);
        assert_eq!(sniff_image_mime(b"GIF89"), None);
        assert_eq!(sniff_image_mime(b"GIF88a\x00\x00\x00\x00\x00\x00"), None);
        assert_eq!(sniff_image_mime(b"RIFF\x24\x00\x00\x00WEB"), None);
    }

    #[cfg(feature = "ffi")]
    #[test]
    fn ffi_attachment_validation_and_sniffing_are_null_and_utf8_safe() {
        use std::ffi::{CStr, CString};

        unsafe {
            // ID validation FFI.
            assert!(!crate::ffi::mumbo_core_validate_attachment_id(
                std::ptr::null()
            ));
            let bad_utf8 = CString::new(vec![0xff, 0xfe]).unwrap();
            assert!(!crate::ffi::mumbo_core_validate_attachment_id(
                bad_utf8.as_ptr()
            ));
            let ok_id = CString::new("att_0123456789abcdef0123456789abcdef").unwrap();
            assert!(crate::ffi::mumbo_core_validate_attachment_id(
                ok_id.as_ptr()
            ));
            let upper_id = CString::new("att_0123456789ABCDEF0123456789abcdef").unwrap();
            assert!(!crate::ffi::mumbo_core_validate_attachment_id(
                upper_id.as_ptr()
            ));
            let short_id = CString::new("att_1234").unwrap();
            assert!(!crate::ffi::mumbo_core_validate_attachment_id(
                short_id.as_ptr()
            ));

            // MIME sniffing FFI.
            assert!(crate::ffi::mumbo_core_sniff_image_mime(std::ptr::null(), 0).is_null());
            assert!(crate::ffi::mumbo_core_sniff_image_mime(std::ptr::null(), 16).is_null());
            let png = b"\x89PNG\r\n\x1a\n\x00\x00\x00\rIHDR";
            assert!(crate::ffi::mumbo_core_sniff_image_mime(png.as_ptr(), 0).is_null());
            assert!(crate::ffi::mumbo_core_sniff_image_mime(png.as_ptr(), 4).is_null());
            assert!(crate::ffi::mumbo_core_sniff_image_mime(
                png.as_ptr(),
                (isize::MAX as usize) + 1
            )
            .is_null());
            assert!(crate::ffi::mumbo_core_sniff_image_mime(png.as_ptr(), usize::MAX).is_null());

            let png_ptr = crate::ffi::mumbo_core_sniff_image_mime(png.as_ptr(), png.len());
            assert!(!png_ptr.is_null());
            assert_eq!(CStr::from_ptr(png_ptr).to_str().unwrap(), "image/png");

            let jpeg = [0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10];
            let jpeg_ptr = crate::ffi::mumbo_core_sniff_image_mime(jpeg.as_ptr(), jpeg.len());
            assert!(!jpeg_ptr.is_null());
            assert_eq!(CStr::from_ptr(jpeg_ptr).to_str().unwrap(), "image/jpeg");

            let webp = b"RIFF\x24\x00\x00\x00WEBPVP8 ";
            let webp_ptr = crate::ffi::mumbo_core_sniff_image_mime(webp.as_ptr(), webp.len());
            assert!(!webp_ptr.is_null());
            assert_eq!(CStr::from_ptr(webp_ptr).to_str().unwrap(), "image/webp");

            let gif = b"GIF89a\x01\x00\x01\x00\x00\x00";
            let gif_ptr = crate::ffi::mumbo_core_sniff_image_mime(gif.as_ptr(), gif.len());
            assert!(!gif_ptr.is_null());
            assert_eq!(CStr::from_ptr(gif_ptr).to_str().unwrap(), "image/gif");

            let svg = b"<svg></svg>";
            assert!(crate::ffi::mumbo_core_sniff_image_mime(svg.as_ptr(), svg.len()).is_null());
        }
    }
}
