//! Native GTK4 / libadwaita desktop UI for Mumbo replicating the Apple-reference
//! NeoMumble visual design tokens (`docs/ui-reference/neomumble/`).
//!
//! Layout overview (`AdwNavigationSplitView`, default `1100x820`, min `480x400`):
//! - **Left sidebar**:
//!   - Welcome & Favourite Servers cards when disconnected (RTT color pills,
//!     add/remove bookmark, recent connections, cold-start zero-mic).
//!   - Ancestor-preserving channel search, compact `24px` indented channel tree
//!     (`12px` per depth), active green glow, occupancy pills, E2EE/media-ACL
//!     badges, nested participant rows with speaking ring + local volume pill +
//!     per-user audio popover (`0%-300%` magnetic snap, local mute, reset),
//!     create-child-channel row, and PTT hold button when connected.
//! - **Right content pane**:
//!   - HeaderBar with minimal 3-button voice pill (`Mute`, `Deafen`, `Leave`
//!     only when in voice) plus a single `...` overflow menu carrying all
//!     secondary actions (`Audio Mixer`, `Preferences`, `Connection Stats`,
//!     `Create Channel`, `Refresh Channels`, `Disconnect`).
//!   - Empty `"No Server Connected"` card when disconnected.
//!   - Selected channel header strip, NeoMumble rounded Liquid Glass message
//!     bubbles (18px radius, aspect-ratio-preserving image previews, centered
//!     system-event pills), floating capsule composer dock, and slim voice banner.
//! - **Preferences window** (`adw::PreferencesWindow`): General (Appearance,
//!   Close-to-Tray) and Audio & VAD (lazy device pickers, gain, transmit mode,
//!   PTT shortcut, detection mode, live Cairo 3-zone VAD meter, thresholds,
//!   hold, and Audio Loopback Test with SFU round-trip telemetry).
//! - **Standalone Audio Mixer page** (`WorkspacePage::AudioMixer`): dedicated
//!   workspace page (`< Channels` / `< Back`) with zero-uplink local monitor
//!   status indicator and `IN`/`MON`/`M1`/`M2` track strips.
//! - **System tray**: Native Freedesktop/KDE `StatusNotifierItem` over `gio`
//!   D-Bus with 5-state live status updates and close-to-tray lifecycle.
//!   Gracefully degrades when no D-Bus session bus or watcher is present.
//!
//! All network calls run off the GTK main thread via `std::thread` and send
//! immutable [`SessionSnapshot`] updates back over `std::sync::mpsc`, polled on
//! the main context with `glib::timeout_add_local`.

use std::cell::{Cell, RefCell};
use std::collections::{HashMap, HashSet};
use std::rc::Rc;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{mpsc, Arc, Mutex};
use std::time::{Duration, Instant};

use adw::prelude::*;
use gtk4 as gtk;
use gtk4::{cairo, gdk, gio, glib, graphene, gsk};
use libadwaita as adw;
use mumbo_core::channel_switch::parse_rfc3339_millis;
use mumbo_core::credentials::preferred_display_label_parts;
use mumbo_core::mcp::VoiceConnectionState;
use mumbo_core::{
    normalize_server_url, AuthLogoutRequest, AuthRefreshRequest, CreateChannelRequest,
    JoinTokenRequest, ReadCursor, TypingUpdatedPayload,
};
use mumbo_voice::{formatted_dbfs, AudioDeviceKind};

use crate::api::{
    should_clear_last_event_id, AvatarDownloadResult, DecodedSseEvent, MumboApiClient,
    SetReadCursorRequest, StdSseTransport, UpdateMessageRequest,
};
use crate::attachments::{
    compute_aspect_fit_dimensions, generate_client_msg_id, is_valid_attachment_id, AttachmentCache,
    CreateMessageRequest, DecodedTextureCacheKey, MessageFormat, PendingAttachmentItem,
    PendingAttachmentStatus, TextureCacheKind, ALLOWED_IMAGE_MIME_TYPES, IMAGE_MIN_TAP_SIZE,
    MAX_ATTACHMENTS_PER_MESSAGE, MAX_UPLOAD_BYTES, PENDING_TILE_MAX_HEIGHT, PENDING_TILE_MAX_WIDTH,
};
use crate::audio_role_view::AudioRoleSettingsSection;
use crate::auth::{
    available_modes, bookmark_needs_password_prompt, can_submit, credential_save_failure_notice,
    default_mode, is_terminal_session_auth_error, local_accounts_disabled_notice,
    make_session_request, map_auth_error, map_direct_message_send_error, normalized_username,
    resolve_peer_display_label, resolve_peer_handle, should_show_guest_dm_banner,
    sidebar_footer_visibility, validate_registration_password, validate_username, AccountAuthMode,
    BookmarkAuthMode, DIRECT_MESSAGES_REQUIRE_ACCOUNT,
};
use crate::chat_presentation::{
    can_delete_message, can_edit_message, chat_mention_pref_label, classify_message_positions,
    compute_scroll_edge_fade, decide_clipboard_paste, decide_composer_key_with_quick_edit,
    default_sender_pill_metrics, delete_message_confirm_body, delete_message_confirm_title,
    deleted_tombstone_label, dm_action_label, dm_back_to_channel_label, dm_empty_inbox_label,
    dm_empty_thread_title, dm_ignored_label, dm_new_title, dm_no_matching_people_label,
    dm_online_label, dm_privacy_footer_label, dm_search_placeholder, dm_section_title,
    dm_unread_a11y_label, edit_banner_cancel_label, edit_banner_title_label, edited_caption_label,
    effective_motion_duration_ms, extract_label_selected_text, filter_dm_picker_users,
    format_dm_preview, format_dm_relative_time, format_pm_sender_header_label,
    format_reaction_pill_a11y_label, format_time_separator_label, format_typing_summary_localized,
    format_unread_badge, hover_max_width_chars, is_locked_to_bottom, is_message_mentioning_user,
    is_no_op_edit, max_bubble_width, mention_all_subtitle, mention_badge_a11y_label,
    menu_copy_image_label, menu_copy_text_label, menu_delete_message_label,
    menu_edit_message_label, menu_image_layout_toggle_label, menu_more_emoji_label,
    menu_open_quick_look_label, menu_reply_message_label, next_typing_expiry_delay_ms,
    original_message_deleted_label, original_message_unavailable_label, partition_image_filenames,
    paste_rejection_message, plan_channel_tree_patch, plan_timeline_diff,
    reply_banner_cancel_label, reply_banner_title_label, resolve_delivery_caption_with_receipts,
    resolve_latest_editable_message, resolve_message_copy_action,
    resolve_unified_image_context_menu, round_to_centi, should_render_sender_header_for_context,
    should_show_scroll_to_bottom_with_hysteresis, should_show_send_button,
    should_show_time_separator, show_message_text_pref_label, stable_text_hash,
    tokenize_message_mentions, typing_dot_offset, typing_dot_opacity, BubblePosition,
    ChannelRowLeafKey, ChannelRowStructuralKey, ChannelTreePatchOp, ChannelTreeSnapshotKey,
    ComposerKeyAction, ImageLayoutToggleAction, MentionAutocompleteState, MentionToken,
    MentionUserInfo, ParticipantRowLeafKey, ParticipantRowStructuralKey, PasteDecision,
    PhotoStackMode, QuickLookBoundsRegistry, SharedQuickLookBoundsRegistry,
    StickySenderHeaderCalculator, StickySenderHeaderGroup, TimelineDiffOp, TimelineRenderKey,
    TimelineRowStructuralKey, TimelineSwipeLatch, TimelineWindow, TypingComposerEmitter,
    TypingEmitCommand, TypingTarget, UiCoalescer, UiDirtyFlags, AUTO_FOLD_IDLE_DELAY_MS,
    AUTO_FOLD_MESSAGE_WINDOW, DM_BADGE_HEIGHT, DM_BADGE_MIN_WIDTH, DM_EMPTY_AVATAR_SIZE,
    DM_HEADER_AVATAR_SIZE, DM_HEADER_HEIGHT, DM_ONLINE_DOT_SIZE, DM_PICKER_AVATAR_SIZE,
    DM_PICKER_MAX_HEIGHT, DM_PICKER_ROW_HEIGHT, DM_PICKER_WIDTH, DM_ROW_AVATAR_SIZE,
    DM_SECTION_HEADER_HEIGHT, HOVER_TIMESTAMP_DWELL_MS, MENTION_BADGE_HEIGHT,
    MENTION_BADGE_MIN_WIDTH, MENTION_POPOVER_AVATAR_SIZE, MENTION_POPOVER_BOTTOM_SPACING,
    MENTION_POPOVER_MAX_HEIGHT, MORE_REACTION_EMOJIS, MOTION_BADGE_POP_MS, MOTION_BANNER_SLIDE_MS,
    MOTION_FLOATING_CONTROL_MS, MOTION_STATE_CROSSFADE_MS, PROFILE_POPOVER_WIDTH,
    SCROLL_EDGE_FADE_BAND_PX, SCROLL_EDGE_HORIZONTAL_FADE_BAND_PX, SCROLL_TO_BOTTOM_BUTTON_SIZE,
    TAIL_HEIGHT, TAIL_WIDTH, TYPING_DOT_DIAMETER, TYPING_DOT_SPACING,
    TYPING_MAX_VISIBLE_MINI_AVATARS, TYPING_MAX_VISIBLE_NAMES, TYPING_MINI_AVATAR_SIZE,
    TYPING_MINI_AVATAR_STEP,
};
use crate::diagnostics::{
    StartupCrashGuard, StartupCrashGuardSnapshot, DEFAULT_STABILITY_WINDOW_SECS,
};
use crate::emoji_only::{classify_emoji_only, EmojiOnlyKind};
use crate::hotkey::{PttReleaseReason, PttSource};
use crate::image_gallery::{
    compress_image_async, decode_texture_async, present_gallery, spawn_to_main, GalleryOptions,
    SharedTextureCache,
};
use crate::liquid_glass::{
    sync_liquid_glass_classes, GlassScrollEdgeAxis, MumboGlassSurface, MumboScrollEdgeWidget,
    SurfaceRole, AUDIO_PILL_CORNER_RADIUS, COMPOSER_CAPSULE_CORNER_RADIUS,
    CONNECT_CARD_CORNER_RADIUS, LIQUID_GLASS_CSS, POPOVER_CORNER_RADIUS, TIER1_BLUR_RADIUS_PX,
    TIER2_BLUR_RADIUS_PX,
};
use crate::live_stage_view::{
    format_whip_error, GoLiveCallbacks, GoLiveDialog, LiveStageAction, LiveStageWidgets,
    LIVE_STAGE_CSS,
};
use crate::message_alerts::MessageAlertTarget;
use crate::photo_stack::{
    build_media_group, clear_corner_tail_cache, clear_remembered_image_dimensions,
    widget_bounds_in_window, GalleryOpenRequest, MediaContextMenuRequest, PhotoStackOptions,
};
use crate::read_receipts::{
    etags_match, format_dm_receipt_label, format_read_timestamp_utc_hhmm,
    format_reader_summary_localized, initial_character, initial_fallback_css_class,
    inspector_empty_label, inspector_hint_label, inspector_read_header, inspector_unread_header,
    menu_read_by_label, normalize_etag, slice_avatar_stack, AvatarCache, AvatarCacheKey,
    ReaderInspectorModel, ReaderLocale, INSPECTOR_AVATAR_SIZE, INSPECTOR_H_PADDING,
    INSPECTOR_ROW_SPACING, INSPECTOR_SECTION_SPACING, INSPECTOR_V_PADDING,
    MAX_VISIBLE_MINI_AVATARS, MINI_AVATAR_SIZE, MINI_AVATAR_STEP, OVERFLOW_CAPSULE_HEIGHT,
    OVERFLOW_CAPSULE_MIN_WIDTH, POPOVER_MAX_HEIGHT, POPOVER_WIDTH,
};
use crate::state::{
    audio_preferences_storage_path, bookmarks_storage_path, channel_is_enterable,
    derive_tray_menu_state, derive_tray_status_from_speaking, describe_move_error,
    device_picker_selection, execute_participant_move_with_fallback,
    fetch_connect_bundle_with_auth_and_mix_mode, format_bitrate_tier_label,
    format_dbfs_percent_label, format_downlink_audio_fallback_reason,
    format_downlink_audio_stats_primary, format_tray_tooltip, format_user_count,
    format_volume_percent, is_stream_not_split_error, map_live_api_error,
    move_error_needs_password_prompt, normalize_probe_url, now_epoch_ms,
    participant_move_scope_matches, ping_quality_class, prepare_pre_connect_auth,
    probe_health_url_with_transport, probe_server_url_with_transport,
    quantized_switch_progress_pct, resolve_channel_row_tap, resolve_participant_move_action,
    selectable_bitrate_tiers_bps, system_default_display_label, toggle_channel_collapsed,
    tray_tooltip_matches, visible_channel_entries, AppearanceMode, AudioMeterSnapshot,
    AudioMixBadgeKind, AudioMixReason, ChannelMessage, ChannelPresentationKind,
    ChannelRowPresentation, ChannelRowTapAction, CreateChannelWithNodesRequest,
    DeferredPostJoinQueue, DeferredPostJoinScope, DeferredPostJoinTask, DownlinkAudioMode,
    DraggedParticipant, LiveStreamTokenRole, MediaNode, MoveScopeGuard, MumboSessionState,
    ParticipantMoveAction, ParticipantSpeakingState, PerUserAudioMixControlState,
    PerUserAudioMixInteractionMode, PreConnectAuthError, PreferencesTab, RemoteMixerTrackState,
    ServerBookmark, ServerProbeSnapshot, SessionError, SessionSnapshot, SidebarSearchState,
    SwitchStage, SwitchStageSignal, ToastAction, ToastMessage, ToastSeverity, TrayVoiceStatus,
    UpdateChannelRequest, VadDetectionMode, VoicePollDelta, VoicePollTelemetry, MAX_VAD_HOLD_MS,
    POST_JOIN_DEFERRED_REFRESH_DELAY_MS, SERVER_HEALTH_POLL_INTERVAL_SECS,
    SERVER_PROBE_REFRESH_INTERVAL_SECS, SIDEBAR_SEARCH_PULL_THRESHOLD_PX,
    SWITCH_PROGRESS_CONNECT_STEPS, SWITCH_PROGRESS_STEP_MS, SYSTEM_DEFAULT_DEVICE_ID,
    USER_VOLUME_MAX,
};
use crate::toast_banner::ToastBanner;
use crate::update_view::{
    about_menu_label, present_safe_mode_recovery_dialog, UpdaterController, UPDATE_VIEW_CSS,
};
use crate::voice::{
    default_voice_transport, ensure_linux_pre_adm_audio_role_env_once, sanitize_switch_error,
    AudioRole, ChannelSwitchPhase, LoopbackMode, ReconnectPolicy, TransmitMode,
};
use crate::voice_ai_view::VoiceAiSettingsSection;

/// NeoMumble translucent glass CSS tokens derived from
/// `docs/ui-reference/neomumble/design-tokens.md` (Light & Dark variants).
const NEOMUMBLE_CSS: &str = r#"
.mumbo-window.mumbo-dark {
    background-color: #1e1e1e;
    color: #f5f5f7;
}
.mumbo-window.mumbo-light {
    background-color: #f5f5f7;
    color: #1c1c1e;
}

.mumbo-glass-card {
    border-radius: 27px;
    padding: 16px;
}
.mumbo-dark .mumbo-glass-card {
    background-color: rgba(60, 61, 60, 0.78);
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24);
}
.mumbo-dark .mumbo-glass-card:backdrop {
    background-color: rgba(44, 44, 46, 0.68);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.08);
}
.mumbo-light .mumbo-glass-card {
    background-color: rgba(253, 253, 253, 0.88);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 3px 10px rgba(0, 0, 0, 0.10);
}
.mumbo-light .mumbo-glass-card:backdrop {
    background-color: rgba(242, 242, 245, 0.82);
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}

.mumbo-fav-row {
    border-radius: 18px;
    padding: 10px 14px;
    margin: 3px 0;
}
.mumbo-dark .mumbo-fav-row {
    background-color: rgba(255, 255, 255, 0.07);
    border: 1px solid rgba(255, 255, 255, 0.12);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.16);
}
.mumbo-dark .mumbo-fav-row:backdrop {
    background-color: rgba(255, 255, 255, 0.04);
    border-color: rgba(255, 255, 255, 0.07);
    box-shadow: none;
}
.mumbo-light .mumbo-fav-row {
    background-color: rgba(253, 253, 253, 0.86);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: 0 1px 4px rgba(0, 0, 0, 0.06);
}
.mumbo-light .mumbo-fav-row:backdrop {
    background-color: rgba(245, 245, 247, 0.80);
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}
.mumbo-fav-title {
    font-size: 14px;
    font-weight: 600;
}
.mumbo-fav-sub {
    font-size: 11px;
    opacity: 0.72;
}
/* Pre-connect server online user count pill (flat scroll-safe capsule, zero shaders). */
.mumbo-server-users-pill {
    border-radius: 9999px;
    padding: 2px 6px;
    font-size: 11px;
    font-weight: 400;
}
.mumbo-dark .mumbo-server-users-pill {
    background-color: rgba(174, 174, 178, 0.16);
    color: rgba(235, 235, 245, 0.72);
}
.mumbo-light .mumbo-server-users-pill {
    background-color: rgba(120, 120, 128, 0.12);
    color: rgba(28, 28, 30, 0.72);
}
.mumbo-server-users-label {
    font-variant-numeric: tabular-nums;
}
.mumbo-dark .mumbo-server-users-pill.mumbo-server-users-full {
    background-color: rgba(255, 69, 58, 0.18);
    color: #ff453a;
    font-weight: 600;
}
.mumbo-light .mumbo-server-users-pill.mumbo-server-users-full {
    background-color: rgba(255, 59, 48, 0.14);
    color: #ff3b30;
    font-weight: 600;
}
.mumbo-server-rtt {
    font-variant-numeric: tabular-nums;
}
.mumbo-dark .mumbo-server-offline {
    color: #ff453a;
    font-size: 11px;
    font-weight: 600;
}
.mumbo-light .mumbo-server-offline {
    color: #ff3b30;
    font-size: 11px;
    font-weight: 600;
}

.mumbo-channel-row {
    border-radius: 12px;
    min-height: 24px;
    padding: 4px 8px;
    margin: 2px 6px;
    transition: background-color 220ms ease-in-out, border-color 220ms ease-in-out, box-shadow 220ms ease-in-out;
}
.mumbo-dark .mumbo-channel-row {
    background-color: rgba(255, 255, 255, 0.05);
    border: 1px solid rgba(255, 255, 255, 0.06);
}
.mumbo-light .mumbo-channel-row {
    background-color: rgba(255, 255, 255, 0.72);
    border: 1px solid rgba(0, 0, 0, 0.08);
}
.mumbo-channel-active {
    font-weight: 600;
}
.mumbo-dark .mumbo-channel-active {
    color: #7fffb8;
    text-shadow: 0 0 8px rgba(52, 199, 89, 0.35);
}
.mumbo-light .mumbo-channel-active {
    color: #054d1f;
    text-shadow: 0 0 6px rgba(5, 77, 31, 0.16);
}
.mumbo-dark .mumbo-channel-row-active {
    background-color: #246ba1;
    border: 1px solid rgba(72, 160, 229, 0.55);
    box-shadow: inset 0 0.75px 0 rgba(72, 160, 229, 0.72);
    color: #f5f5f7;
}
.mumbo-dark .mumbo-channel-row-active:backdrop {
    background-color: #1e3a4f;
    border-color: rgba(72, 160, 229, 0.24);
    box-shadow: none;
}
.mumbo-light .mumbo-channel-row-active {
    background-color: #aed3f4;
    border: 1px solid #95b8d8;
    box-shadow: inset 0 0.75px 0 #c4f3ff;
    color: #1c1c1e;
}
.mumbo-light .mumbo-channel-row-active:backdrop {
    background-color: #a7b6c3;
    border-color: rgba(0, 0, 0, 0.08);
    box-shadow: none;
}
/* Non-enterable category/folder & restricted rows stay flat and recessed (zero shaders). */
.mumbo-dark .mumbo-channel-row.mumbo-channel-row-flat,
.mumbo-light .mumbo-channel-row.mumbo-channel-row-flat {
    background-color: transparent;
    border: 1px solid transparent;
    box-shadow: none;
}
.mumbo-dark .mumbo-channel-row.mumbo-channel-row-flat:hover {
    background-color: rgba(255, 255, 255, 0.05);
}
.mumbo-light .mumbo-channel-row.mumbo-channel-row-flat:hover {
    background-color: rgba(0, 0, 0, 0.04);
}
.mumbo-channel-category-chevron {
    opacity: 0.62;
}
.mumbo-disclosure-chevron {
    transition: transform 160ms cubic-bezier(0.25, 0.9, 0.35, 1.0);
}
.mumbo-disclosure-chevron.mumbo-disclosure-expanded {
    transform: rotate(90deg);
}
.mumbo-channel-category-icon {
    opacity: 0.72;
}
.mumbo-channel-category-label {
    font-size: 12.5px;
    font-weight: 600;
    opacity: 0.74;
}
.mumbo-channel-restricted-icon {
    opacity: 0.76;
}
.mumbo-channel-restricted-label {
    font-weight: 400;
    opacity: 0.78;
}
.mumbo-channel-password-badge {
    color: #ff9500;
}

.mumbo-user-row {
    border-radius: 10px;
    min-height: 22px;
    padding: 2px 8px;
    margin: 1px 8px;
    background-color: transparent;
    border: none;
}
/* Loaded circular avatar image talking ring & soft glow (zero row fill) */
.mumbo-avatar-circle-idle {
    border-radius: 999px;
    padding: 0;
    border: 1.75px solid transparent;
    box-shadow: none;
}
.mumbo-light .mumbo-avatar-circle-speaking {
    border-radius: 999px;
    padding: 0;
    border: 1.75px solid #34c759;
    box-shadow: 0 0 4px rgba(52, 199, 89, 0.45);
    transition: border-color 100ms ease-out;
}
.mumbo-dark .mumbo-avatar-circle-speaking {
    border-radius: 999px;
    padding: 0;
    border: 1.75px solid #30d158;
    box-shadow: 0 0 4px rgba(48, 209, 88, 0.45);
    transition: border-color 100ms ease-out;
}
/* Avatar-less bare silhouette icon (strictly zero background circle or ring) */
.mumbo-avatar-bare-idle {
    background: none;
    border: none;
    padding: 0;
    box-shadow: none;
    color: alpha(@window_fg_color, 0.55);
}
.mumbo-light .mumbo-avatar-bare-speaking {
    background: none;
    border: none;
    padding: 0;
    box-shadow: none;
    color: #34c759;
    transition: color 100ms ease-out;
}
.mumbo-dark .mumbo-avatar-bare-speaking {
    background: none;
    border: none;
    padding: 0;
    box-shadow: none;
    color: #30d158;
    transition: color 100ms ease-out;
}
.mumbo-channel-drop-target {
    background-color: rgba(10, 132, 255, 0.14);
}
.mumbo-light .mumbo-channel-drop-target {
    border: 1.75px solid #0066cc;
}
.mumbo-dark .mumbo-channel-drop-target {
    border: 1.75px solid #0a84ff;
}
.mumbo-sidebar-search-revealer {
    border: none;
    border-bottom: none;
    box-shadow: none;
    background: transparent;
}
.mumbo-search-capsule {
    border-radius: 999px;
    min-height: 30px;
    padding: 0 10px;
}
.mumbo-dark .mumbo-search-capsule {
    background-color: rgba(44, 44, 46, 0.72);
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.18);
}
.mumbo-dark .mumbo-search-capsule:backdrop {
    background-color: rgba(38, 38, 40, 0.64);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: none;
}
.mumbo-light .mumbo-search-capsule {
    background-color: rgba(255, 255, 255, 0.78);
    border: 1px solid rgba(0, 0, 0, 0.08);
}
.mumbo-light .mumbo-search-capsule:backdrop {
    background-color: rgba(235, 235, 238, 0.76);
    border-color: rgba(0, 0, 0, 0.06);
}

.mumbo-pill {
    border-radius: 999px;
    padding: 1px 7px;
    font-size: 11px;
    font-weight: 600;
}
.mumbo-dark .mumbo-count-pill {
    background-color: rgba(255, 255, 255, 0.12);
}
.mumbo-light .mumbo-count-pill {
    background-color: rgba(0, 0, 0, 0.08);
}
.mumbo-count-full {
    background-color: rgba(255, 59, 48, 0.22);
    color: #ff3b30;
}
.mumbo-dark .mumbo-badge-e2ee {
    background-color: rgba(10, 132, 255, 0.18);
    color: #66b2ff;
}
.mumbo-light .mumbo-badge-e2ee {
    background-color: rgba(0, 102, 204, 0.14);
    color: #0059b3;
}
.mumbo-badge-warn {
    background-color: rgba(255, 149, 0, 0.18);
    color: #ff9500;
}
.mumbo-volume-pill {
    background-color: rgba(255, 149, 0, 0.18);
    color: #ff9500;
}

.ping-good {
    color: #34c759;
    font-weight: 600;
    font-size: 12px;
}
.ping-medium {
    color: #ffcc00;
    font-weight: 600;
    font-size: 12px;
}
.ping-bad {
    color: #ff3b30;
    font-weight: 600;
    font-size: 12px;
}

.mumbo-audio-pill {
    min-height: 36px;
    border-radius: 18px;
    padding: 0;
}
.mumbo-dark .mumbo-audio-pill {
    background-color: rgba(74, 78, 84, 0.78);
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24);
}
.mumbo-dark .mumbo-audio-pill:backdrop {
    background-color: rgba(48, 48, 52, 0.68);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.08);
}
.mumbo-light .mumbo-audio-pill {
    background-color: rgba(242, 247, 255, 0.84);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 3px 8px rgba(0, 0, 0, 0.10);
}
.mumbo-light .mumbo-audio-pill:backdrop {
    background-color: rgba(240, 240, 243, 0.80);
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}
.mumbo-audio-btn {
    min-width: 36px;
    min-height: 36px;
    border-radius: 18px;
    padding: 0;
    transition: background-color 180ms ease-in-out, color 180ms ease-in-out, transform 160ms cubic-bezier(0.25, 0.9, 0.35, 1.0);
}
.mumbo-audio-btn:active {
    transform: scale(0.94);
}
.mumbo-btn-muted {
    background-color: rgba(255, 149, 0, 0.24);
    color: #ff9500;
}
.mumbo-btn-deafened {
    background-color: rgba(255, 59, 48, 0.24);
    color: #ff3b30;
}
/* Icon-only red hangup inside concentric 3-button audio pill (Deafen | Mute | Leave) */
.mumbo-leave-icon-btn {
    background: none;
    background-color: transparent;
    border: none;
    box-shadow: none;
    border-radius: 18px;
    min-width: 36px;
    min-height: 36px;
    padding: 0;
    transition: background-color 180ms ease-in-out, color 180ms ease-in-out, opacity 180ms ease-in-out, transform 160ms cubic-bezier(0.25, 0.9, 0.35, 1.0);
}
.mumbo-leave-icon-btn:active {
    transform: scale(0.94);
}
.mumbo-light .mumbo-leave-icon-btn {
    color: #f32e31;
}
.mumbo-dark .mumbo-leave-icon-btn {
    color: #ff7272;
}
.mumbo-leave-icon-btn:backdrop {
    opacity: 0.55;
}
.mumbo-leave-icon-btn:hover {
    background-color: rgba(243, 46, 49, 0.12);
}

.mumbo-ptt-btn {
    border-radius: 999px;
    min-height: 36px;
    font-weight: 600;
    background-color: rgba(10, 132, 255, 0.20);
    color: #0a84ff;
    border: 1px solid rgba(10, 132, 255, 0.35);
}
.mumbo-ptt-active {
    background-color: rgba(255, 59, 48, 0.78);
    color: #ffffff;
    border: 1px solid rgba(255, 59, 48, 0.90);
}

.mumbo-sidebar {
    min-width: 240px;
}
.mumbo-dark .mumbo-sidebar {
    background-color: #262627;
}
.mumbo-dark .mumbo-sidebar:backdrop {
    background-color: #222224;
}
.mumbo-light .mumbo-sidebar {
    background-color: #ededed;
}
.mumbo-light .mumbo-sidebar:backdrop {
    background-color: #e6e6e8;
}

.mumbo-menu-item {
    border-radius: 8px;
    padding: 6px 10px;
}

/* Concentric borderless, timestamp-free sender header pill
   (docs/ui-reference/sticky-sender-headers/README.md §5 & §7). */
.mumbo-sender-pill {
    border-radius: 999px;
    padding: 3px 10px 3px 3px;
    font-size: 11px;
    font-weight: 600;
    border: none;
}
.mumbo-sender-pill-local {
    padding: 3px 3px 3px 10px;
}
.mumbo-sender-pill-pm {
    padding: 4px 10px;
}
.mumbo-dark .mumbo-sender-pill {
    background-color: rgba(255, 255, 255, 0.09);
    border: none;
    color: rgba(245, 245, 247, 0.88);
}
.mumbo-dark .mumbo-sender-pill:backdrop {
    background-color: rgba(255, 255, 255, 0.06);
    border: none;
}
.mumbo-light .mumbo-sender-pill {
    background-color: rgba(255, 255, 255, 0.82);
    border: none;
    color: rgba(28, 28, 30, 0.86);
}
.mumbo-light .mumbo-sender-pill:backdrop {
    background-color: rgba(245, 245, 247, 0.76);
    border: none;
    box-shadow: none;
}
.mumbo-sender-avatar {
    border-radius: 999px;
    font-size: 9px;
    font-weight: 700;
    color: #ffffff;
    background-color: #636366;
}
.mumbo-sender-avatar-local {
    background-color: #0070b8;
    color: #ffffff;
}
.mumbo-light .mumbo-sender-name-local {
    color: #0070b8;
}
.mumbo-dark .mumbo-sender-name-local {
    color: #00e5ff;
}
.mumbo-sender-pill-btn {
    min-height: 24px;
    box-shadow: none;
}
/* Borderless elevated sticky sender header pill (docs/ui-reference/sticky-sender-headers/README.md §5 & §7).
   Pure CSS frosted solid-backed surface: zero outer border stroke, Light-only subtle shadow, zero shaders. */
.mumbo-dark .mumbo-sticky-sender-pill {
    background-color: rgba(54, 54, 58, 0.94);
    border: none;
    box-shadow: none;
    color: rgba(245, 245, 247, 0.94);
}
.mumbo-dark .mumbo-sticky-sender-pill:backdrop {
    background-color: rgba(44, 44, 46, 0.92);
    border: none;
    box-shadow: none;
}
.mumbo-light .mumbo-sticky-sender-pill {
    background-color: rgba(255, 255, 255, 0.94);
    border: none;
    box-shadow: 0 2px 6px rgba(0, 0, 0, 0.12);
    color: rgba(28, 28, 30, 0.94);
}
.mumbo-light .mumbo-sticky-sender-pill:backdrop {
    background-color: rgba(245, 245, 247, 0.92);
    border: none;
    box-shadow: none;
}
@keyframes mumbo-sticky-handoff {
    0% { opacity: 0.0; }
    100% { opacity: 1.0; }
}
.mumbo-sticky-pill-enter {
    animation: mumbo-sticky-handoff 180ms ease-in-out both;
}

.mumbo-system-pill {
    border-radius: 999px;
    padding: 5px 14px;
    font-size: 11px;
}
.mumbo-dark .mumbo-system-pill {
    background-color: rgba(255, 255, 255, 0.09);
    border: 1px solid rgba(255, 255, 255, 0.12);
    color: rgba(245, 245, 247, 0.80);
}
.mumbo-light .mumbo-system-pill {
    background-color: rgba(255, 255, 255, 0.82);
    border: 1px solid rgba(0, 0, 0, 0.08);
    color: rgba(28, 28, 30, 0.78);
}
.mumbo-msg-outgoing {
    border-radius: 18px;
    padding: 9px 14px;
    background-color: #0d82ff;
    background-image: linear-gradient(180deg, #148aff 0%, #0570f5 100%);
    color: #ffffff;
    border: 1px solid rgba(255, 255, 255, 0.24);
}
.mumbo-light .mumbo-msg-outgoing {
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.32), 0 2px 7px rgba(10, 132, 255, 0.26);
}
.mumbo-dark .mumbo-msg-outgoing {
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.32), 0 2px 7px rgba(10, 132, 255, 0.22);
}
.mumbo-msg-outgoing link {
    color: #ffffff;
    text-decoration: underline;
}
.mumbo-msg-incoming {
    border-radius: 18px;
    padding: 9px 14px;
}
.mumbo-dark .mumbo-msg-incoming {
    background-color: rgba(73, 73, 73, 0.90);
    border: 1px solid rgba(255, 255, 255, 0.12);
    color: #f5f5f7;
}
.mumbo-light .mumbo-msg-incoming {
    background-color: rgba(243, 242, 242, 0.94);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: 0 1px 4px rgba(0, 0, 0, 0.06);
    color: #1c1c1e;
}
.mumbo-msg-friend {
    border-radius: 18px;
    padding: 9px 14px;
}
.mumbo-dark .mumbo-msg-friend {
    background-color: rgba(255, 55, 95, 0.22);
    border: 1px solid rgba(255, 55, 95, 0.36);
    color: #f5f5f7;
}
.mumbo-light .mumbo-msg-friend {
    background-color: rgba(255, 45, 85, 0.14);
    border: 1px solid rgba(255, 45, 85, 0.36);
    color: #1c1c1e;
}
.mumbo-msg-dm {
    border-radius: 18px;
    padding: 9px 14px;
}
.mumbo-dark .mumbo-msg-dm {
    background-color: rgba(175, 82, 222, 0.22);
    border: 1px solid rgba(191, 90, 242, 0.42);
    color: #f5f5f7;
}
.mumbo-light .mumbo-msg-dm {
    background-color: rgba(175, 82, 222, 0.14);
    border: 1px solid rgba(175, 82, 222, 0.42);
    color: #1c1c1e;
}
.mumbo-msg-failed {
    border-radius: 18px;
    padding: 9px 14px;
}
.mumbo-dark .mumbo-msg-failed {
    background-color: rgba(255, 69, 58, 0.20);
    border: 1px solid rgba(255, 69, 58, 0.48);
    color: #f5f5f7;
}
.mumbo-light .mumbo-msg-failed {
    background-color: rgba(255, 59, 48, 0.12);
    border: 1px solid rgba(255, 59, 48, 0.48);
    color: #1c1c1e;
}
/* Uniform iMessage v2 bubble corner radii (18px on all four corners, LTR & RTL) */
.mumbo-bubble-outgoing.mumbo-pos-single,
.mumbo-bubble-outgoing.mumbo-pos-first,
.mumbo-bubble-outgoing.mumbo-pos-middle,
.mumbo-bubble-outgoing.mumbo-pos-last,
.mumbo-bubble-outgoing.mumbo-tail-shown,
.mumbo-bubble-incoming.mumbo-pos-single,
.mumbo-bubble-incoming.mumbo-pos-first,
.mumbo-bubble-incoming.mumbo-pos-middle,
.mumbo-bubble-incoming.mumbo-pos-last,
.mumbo-bubble-incoming.mumbo-tail-shown,
.mumbo-bubble-outgoing.mumbo-msg-rtl.mumbo-pos-first,
.mumbo-bubble-outgoing.mumbo-msg-rtl.mumbo-pos-middle,
.mumbo-bubble-outgoing.mumbo-msg-rtl.mumbo-pos-last,
.mumbo-bubble-outgoing.mumbo-msg-rtl.mumbo-tail-shown,
.mumbo-bubble-incoming.mumbo-msg-rtl.mumbo-pos-first,
.mumbo-bubble-incoming.mumbo-msg-rtl.mumbo-pos-middle,
.mumbo-bubble-incoming.mumbo-msg-rtl.mumbo-pos-last,
.mumbo-bubble-incoming.mumbo-msg-rtl.mumbo-tail-shown {
    border-radius: 18px;
}
/* Bubbleless emoji-only chat messages (Apple #834 benchmark; zero blur/shadow) */
.mumbo-emoji-only-large {
    font-size: 56px;
    line-height: 1.08;
    background: transparent;
    background-image: none;
    border: none;
    box-shadow: none;
    padding: 2px 0;
}
.mumbo-emoji-only-medium {
    font-size: 40px;
    line-height: 1.1;
    background: transparent;
    background-image: none;
    border: none;
    box-shadow: none;
    padding: 2px 0;
}
/* Centered time separator, hover/swipe-reveal timestamp, and delivery caption */
.mumbo-time-separator {
    font-size: 11px;
    font-weight: 600;
    opacity: 0.58;
    margin-top: 8px;
    margin-bottom: 2px;
    font-variant-numeric: tabular-nums;
}
.mumbo-msg-hover-time {
    font-size: 10px;
    font-variant-numeric: tabular-nums;
    opacity: 0.0;
    transition: opacity 140ms ease-out;
}
.mumbo-msg-row-hovered .mumbo-msg-hover-time,
.mumbo-timeline-reveal-time .mumbo-msg-hover-time {
    opacity: 0.56;
}
.mumbo-reduced-motion .mumbo-msg-hover-time {
    transition: none;
}
.mumbo-delivery-caption {
    font-size: 10px;
    font-weight: 500;
    margin-top: 1px;
}
.mumbo-light .mumbo-delivery-caption {
    color: #57575c;
}
.mumbo-dark .mumbo-delivery-caption {
    color: #a8a8ad;
}
/* Who-Read Avatar Palette (Apple #562 WCAG AA >= 4.5:1 with #FFFFFF, 100% opacity) */
.mumbo-reader-avatar-c0 { background-color: #1E62D0; color: #FFFFFF; }
.mumbo-reader-avatar-c1 { background-color: #2E7D32; color: #FFFFFF; }
.mumbo-reader-avatar-c2 { background-color: #6A1B9A; color: #FFFFFF; }
.mumbo-reader-avatar-c3 { background-color: #B7472A; color: #FFFFFF; }
.mumbo-reader-avatar-c4 { background-color: #00695C; color: #FFFFFF; }
.mumbo-reader-avatar-c5 { background-color: #455A64; color: #FFFFFF; }
.mumbo-reader-mini-avatar {
    border-radius: 999px;
    font-size: 8px;
    font-weight: 700;
    opacity: 1.0;
}
.mumbo-light .mumbo-reader-mini-avatar {
    border: 1.5px solid #f5f5f7;
}
.mumbo-dark .mumbo-reader-mini-avatar {
    border: 1.5px solid #1e1e1e;
}
.mumbo-reader-overflow-capsule {
    min-width: 20px;
    min-height: 16px;
    border-radius: 999px;
    padding: 0 4px;
    font-size: 9px;
    font-weight: 600;
    font-variant-numeric: tabular-nums;
}
.mumbo-light .mumbo-reader-overflow-capsule {
    background-color: #d8d8dc;
    color: #1c1c1e;
    border: 1.5px solid #f5f5f7;
}
.mumbo-dark .mumbo-reader-overflow-capsule {
    background-color: #353538;
    color: #f5f5f7;
    border: 1.5px solid #1e1e1e;
}
.mumbo-reader-inspector-avatar {
    border-radius: 999px;
    font-size: 13px;
    font-weight: 700;
    opacity: 1.0;
}
.mumbo-reader-receipt-btn {
    border-radius: 999px;
    padding: 2px 4px;
    min-height: 20px;
    margin-top: 1px;
    background: transparent;
    border: none;
    box-shadow: none;
}
.mumbo-light .mumbo-reader-receipt-btn:hover {
    background-color: rgba(0, 0, 0, 0.06);
}
.mumbo-dark .mumbo-reader-receipt-btn:hover {
    background-color: rgba(255, 255, 255, 0.08);
}
.mumbo-reader-summary-label {
    font-size: 10px;
    font-weight: 500;
    font-variant-numeric: tabular-nums;
}
.mumbo-light .mumbo-reader-summary-label {
    color: #57575c;
}
.mumbo-dark .mumbo-reader-summary-label {
    color: #a8a8ad;
}
.mumbo-reader-inspector {
    min-width: 280px;
}
.mumbo-reader-inspector-header {
    font-size: 11px;
    font-weight: 600;
}
.mumbo-light .mumbo-reader-inspector-header {
    color: #57575c;
}
.mumbo-dark .mumbo-reader-inspector-header {
    color: #a8a8ad;
}
.mumbo-reader-inspector-name {
    font-size: 13px;
    font-weight: 500;
}
.mumbo-light .mumbo-reader-inspector-name {
    color: #1c1c1e;
}
.mumbo-dark .mumbo-reader-inspector-name {
    color: #f5f5f7;
}
.mumbo-reader-inspector-handle {
    font-size: 11px;
}
.mumbo-light .mumbo-reader-inspector-handle {
    color: #57575c;
}
.mumbo-dark .mumbo-reader-inspector-handle {
    color: #a8a8ad;
}
.mumbo-reader-inspector-time {
    font-size: 10px;
    font-variant-numeric: tabular-nums;
}
.mumbo-light .mumbo-reader-inspector-time {
    color: #57575c;
}
.mumbo-dark .mumbo-reader-inspector-time {
    color: #a8a8ad;
}
.mumbo-reader-inspector-empty {
    font-size: 12px;
}
.mumbo-light .mumbo-reader-inspector-empty {
    color: #57575c;
}
.mumbo-dark .mumbo-reader-inspector-empty {
    color: #a8a8ad;
}
@keyframes mumbo-badge-pop-in {
    0% { opacity: 0.0; transform: scale(0.75); }
    100% { opacity: 1.0; transform: scale(1.0); }
}
.mumbo-badge-pop {
    opacity: 0.0;
    transform: scale(0.75);
    transition: opacity 240ms cubic-bezier(0.34, 1.32, 0.64, 1.0),
                transform 240ms cubic-bezier(0.34, 1.32, 0.64, 1.0);
}
.mumbo-badge-pop.mumbo-badge-pop-visible {
    opacity: 1.0;
    transform: scale(1.0);
}
.mumbo-badge-pop-enter {
    animation: mumbo-badge-pop-in 240ms cubic-bezier(0.34, 1.32, 0.64, 1.0) both;
}
.mumbo-unread-badge {
    min-width: 18px;
    min-height: 18px;
    border-radius: 999px;
    padding: 0 5px;
    font-size: 10px;
    font-weight: 700;
    font-variant-numeric: tabular-nums;
    background-color: #d70015;
    color: #ffffff;
    transition: transform 240ms cubic-bezier(0.34, 1.32, 0.64, 1.0), opacity 240ms ease-out;
}
.mumbo-plus-badge {
    min-width: 16px;
    min-height: 16px;
    border-radius: 999px;
    padding: 0 4px;
    font-size: 9px;
    font-weight: 700;
    font-variant-numeric: tabular-nums;
    background-color: #ff3b30;
    color: #ffffff;
}
/* Spring-like message entrance motion (degrades to opacity fade under reduced motion) */
@keyframes mumbo-msg-enter-out {
    0% { opacity: 0.0; transform: translate(14px, 18px) scale(0.92); }
    100% { opacity: 1.0; transform: translate(0px, 0px) scale(1.0); }
}
@keyframes mumbo-msg-enter-in {
    0% { opacity: 0.0; transform: translate(-10px, 8px) scale(0.94); }
    100% { opacity: 1.0; transform: translate(0px, 0px) scale(1.0); }
}
@keyframes mumbo-msg-enter-fade {
    0% { opacity: 0.0; }
    100% { opacity: 1.0; }
}
.mumbo-msg-enter-outgoing {
    animation: mumbo-msg-enter-out 340ms cubic-bezier(0.22, 1.16, 0.36, 1.0) both;
}
.mumbo-msg-enter-incoming {
    animation: mumbo-msg-enter-in 380ms cubic-bezier(0.22, 1.12, 0.36, 1.0) both;
}
.mumbo-reduced-motion .mumbo-msg-enter-outgoing,
.mumbo-reduced-motion .mumbo-msg-enter-incoming {
    animation: mumbo-msg-enter-fade 150ms ease-out both;
}
/* 3-dot typing indicator capsule */
.mumbo-typing-capsule {
    border-radius: 18px;
    padding: 8px 13px;
    transition: opacity 180ms ease-in-out, transform 180ms ease-in-out;
}
.mumbo-dark .mumbo-typing-capsule {
    background-color: rgba(255, 255, 255, 0.11);
    border: 1px solid rgba(255, 255, 255, 0.12);
}
.mumbo-light .mumbo-typing-capsule {
    background-color: rgba(255, 255, 255, 0.84);
    border: 1px solid rgba(0, 0, 0, 0.09);
}
.mumbo-typing-caption {
    font-size: 11px;
    font-weight: 500;
    opacity: 0.72;
}
.mumbo-typing-mini-avatar {
    border-radius: 999px;
    font-size: 9px;
    font-weight: 700;
    opacity: 1.0;
}
.mumbo-light .mumbo-typing-mini-avatar {
    border: 1.5px solid #f5f5f7;
}
.mumbo-dark .mumbo-typing-mini-avatar {
    border: 1.5px solid #1e1e1e;
}
/* Floating glass scroll-to-bottom pill with Apple floatingControlAppear motion */
.mumbo-scroll-bottom-wrap {
    opacity: 0.0;
    transform: translate(0px, 8px) scale(0.85);
    transition: opacity 260ms cubic-bezier(0.22, 1.0, 0.36, 1.0),
                transform 260ms cubic-bezier(0.22, 1.0, 0.36, 1.0);
}
.mumbo-scroll-bottom-wrap.mumbo-scroll-bottom-visible {
    opacity: 1.0;
    transform: translate(0px, 0px) scale(1.0);
}
.mumbo-scroll-bottom-btn {
    min-width: 36px;
    min-height: 36px;
    border-radius: 999px;
    padding: 0;
    transition: transform 160ms cubic-bezier(0.25, 0.9, 0.35, 1.0),
                background-color 180ms ease-in-out;
}
.mumbo-scroll-bottom-btn:active {
    transform: scale(0.94);
}
.mumbo-dark .mumbo-scroll-bottom-btn {
    background-color: rgba(54, 54, 58, 0.86);
    border: 1px solid rgba(255, 255, 255, 0.14);
    color: #f5f5f7;
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24);
}
.mumbo-dark .mumbo-scroll-bottom-btn:backdrop {
    background-color: rgba(44, 44, 46, 0.80);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: none;
}
.mumbo-light .mumbo-scroll-bottom-btn {
    background-color: rgba(255, 255, 255, 0.86);
    border: 1px solid rgba(0, 0, 0, 0.08);
    color: #1c1c1e;
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 3px 10px rgba(0, 0, 0, 0.10);
}
.mumbo-light .mumbo-scroll-bottom-btn:backdrop {
    background-color: rgba(242, 242, 245, 0.82);
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}
/* Frameless single image & fanned Photo Stack */
.mumbo-single-image-card {
    border-radius: 16px;
    padding: 0;
    min-width: 44px;
    min-height: 44px;
}
.mumbo-dark .mumbo-single-image-card {
    border: 0.75px solid rgba(255, 255, 255, 0.14);
    box-shadow: 0 2px 6px rgba(0, 0, 0, 0.28);
}
.mumbo-light .mumbo-single-image-card {
    border: 0.75px solid rgba(0, 0, 0, 0.08);
    box-shadow: 0 2px 6px rgba(0, 0, 0, 0.10);
}
.mumbo-stack-card {
    border-radius: 18px;
    padding: 0;
}
.mumbo-dark .mumbo-stack-card {
    background-color: rgba(44, 44, 46, 0.82);
    border: 0.75px solid rgba(255, 255, 255, 0.14);
    box-shadow: 0 4px 10px rgba(0, 0, 0, 0.35);
}
.mumbo-light .mumbo-stack-card {
    background-color: rgba(242, 242, 247, 0.90);
    border: 0.75px solid rgba(0, 0, 0, 0.08);
    box-shadow: 0 4px 10px rgba(0, 0, 0, 0.14);
}
.mumbo-stack-glass-pill {
    border-radius: 999px;
    padding: 3px 8px;
    font-size: 11px;
    font-weight: 600;
    font-variant-numeric: tabular-nums;
    background-color: rgba(0, 0, 0, 0.42);
    border: 0.75px solid rgba(255, 255, 255, 0.24);
    color: #ffffff;
}
.mumbo-stack-icon-btn {
    min-width: 26px;
    min-height: 24px;
    padding: 0;
}
.mumbo-stack-chevron-btn {
    min-width: 26px;
    min-height: 26px;
    border-radius: 999px;
    padding: 0;
    background-color: rgba(0, 0, 0, 0.44);
    border: 0.75px solid rgba(255, 255, 255, 0.24);
    color: #ffffff;
}
.mumbo-stack-grid-pill {
    border-radius: 999px;
    padding: 3px 9px;
    font-size: 11px;
    font-weight: 600;
    font-variant-numeric: tabular-nums;
}
.mumbo-dark .mumbo-stack-grid-pill {
    background-color: rgba(44, 44, 46, 0.80);
    border: 0.75px solid rgba(255, 255, 255, 0.14);
    color: #f5f5f7;
}
.mumbo-light .mumbo-stack-grid-pill {
    background-color: rgba(255, 255, 255, 0.86);
    border: 0.75px solid rgba(0, 0, 0, 0.08);
    color: #1c1c1e;
}
.mumbo-stack-grid-tile {
    border-radius: 12px;
    padding: 0;
}
.mumbo-dark .mumbo-stack-grid-tile {
    background-color: rgba(44, 44, 46, 0.82);
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: 0 2px 4px rgba(0, 0, 0, 0.24);
}
.mumbo-light .mumbo-stack-grid-tile {
    background-color: rgba(242, 242, 247, 0.90);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: 0 2px 4px rgba(0, 0, 0, 0.08);
}
/* Eager `.original` download status & non-nested Retry pill (Apple #555 / #556) */
.mumbo-original-downloading-badge {
    border-radius: 999px;
    padding: 4px 8px;
    font-size: 11px;
    font-weight: 600;
    background-color: rgba(0, 0, 0, 0.46);
    border: 0.75px solid rgba(255, 255, 255, 0.24);
    box-shadow: 0 1px 4px rgba(0, 0, 0, 0.24);
    color: #ffffff;
}
.mumbo-original-downloading-badge-compact {
    padding: 3.5px 7px;
}
.mumbo-original-badge-spinner {
    min-width: 12px;
    min-height: 12px;
    color: #ffffff;
}
.mumbo-original-retry-btn {
    border-radius: 999px;
    padding: 4px 9px;
    min-width: 0;
    min-height: 0;
    font-size: 11px;
    font-weight: 600;
    background-color: rgba(215, 0, 21, 0.82);
    border: 0.75px solid rgba(255, 255, 255, 0.30);
    box-shadow: 0 1px 4px rgba(0, 0, 0, 0.28);
    color: #ffffff;
}
.mumbo-original-retry-btn:hover {
    background-color: rgba(215, 0, 21, 0.92);
}
.mumbo-original-retry-btn-compact {
    padding: 3.5px 7px;
}
/* HDR & Live Photo frosted badges + audio toggle + expired-media placeholder
   (docs/ui-reference/hdr-and-live-photos/README.md — WCAG AA >= 4.5:1) */
.mumbo-live-badge-pill,
.mumbo-hdr-badge-pill {
    border-radius: 999px;
    padding: 3.5px 7.5px;
    font-size: 10px;
    font-weight: 700;
    background-color: rgba(0, 0, 0, 0.56);
    border: 0.75px solid rgba(255, 255, 255, 0.28);
    box-shadow: 0 1px 3px rgba(0, 0, 0, 0.24);
    color: #ffffff;
}
.mumbo-hdr-badge-pill {
    padding: 3.5px 6.5px;
    font-size: 9.5px;
    letter-spacing: 0.4px;
}
.mumbo-live-badge-pill-compact {
    padding: 2.5px 6px;
    font-size: 9px;
}
.mumbo-hdr-badge-pill-compact {
    padding: 2.5px 5.5px;
    font-size: 8.5px;
}
.mumbo-live-audio-btn {
    border-radius: 999px;
    min-width: 26px;
    min-height: 26px;
    padding: 0;
    background-color: rgba(0, 0, 0, 0.58);
    border: 0.75px solid rgba(255, 255, 255, 0.28);
    box-shadow: 0 1px 4px rgba(0, 0, 0, 0.26);
    color: #ffffff;
}
.mumbo-live-audio-btn:hover {
    background-color: rgba(0, 0, 0, 0.74);
}
.mumbo-live-audio-btn-compact {
    min-width: 22px;
    min-height: 22px;
}
.mumbo-expired-media-card {
    border-radius: 16px;
    padding: 14px;
    background-color: #f0f2f5;
    border: 0.75px solid rgba(0, 0, 0, 0.08);
}
.mumbo-expired-media-card-compact {
    border-radius: 12px;
    padding: 8px;
}
.mumbo-expired-media-icon {
    color: #575c69;
}
.mumbo-expired-media-title {
    font-size: 12px;
    font-weight: 600;
    color: #383d47;
}
.mumbo-expired-media-card-compact .mumbo-expired-media-title {
    font-size: 11px;
}
.mumbo-expired-media-caption {
    font-size: 11px;
    color: #5c616e;
}
.mumbo-dark .mumbo-expired-media-card {
    background-color: #292b30;
    border: 0.75px solid rgba(255, 255, 255, 0.10);
}
.mumbo-dark .mumbo-expired-media-icon {
    color: #bdc4d1;
}
.mumbo-dark .mumbo-expired-media-title {
    color: #dbe0eb;
}
.mumbo-dark .mumbo-expired-media-caption {
    color: #adb5c4;
}
.mumbo-composer-dock {
    padding: 0;
}
.mumbo-dark .mumbo-composer-dock {
    background-image: linear-gradient(180deg, rgba(30, 30, 30, 0.0) 0%, rgba(30, 30, 30, 0.88) 65%);
}
.mumbo-light .mumbo-composer-dock {
    background-image: linear-gradient(180deg, rgba(245, 245, 247, 0.0) 0%, rgba(245, 245, 247, 0.90) 65%);
}
.mumbo-composer-capsule {
    border-radius: 18px;
    padding: 0;
}
.mumbo-dark .mumbo-composer-capsule {
    background-color: rgba(58, 58, 58, 0.74);
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.25);
}
.mumbo-dark .mumbo-composer-capsule:backdrop {
    background-color: rgba(44, 44, 46, 0.68);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.08);
}
.mumbo-light .mumbo-composer-capsule {
    background-color: rgba(251, 251, 251, 0.80);
    border: 1px solid rgba(0, 0, 0, 0.10);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.90), 0 2px 6px rgba(0, 0, 0, 0.07);
}
.mumbo-light .mumbo-composer-capsule:backdrop {
    background-color: rgba(242, 242, 245, 0.82);
    border-color: rgba(0, 0, 0, 0.07);
    box-shadow: none;
}
/* Static Tier 3 flat-tinted Edit / Reply Banner (zero shaders per liquid-glass spec). */
.mumbo-edit-banner {
    border-radius: 12px;
    padding: 7px 12px;
    border: 0.75px solid rgba(0, 0, 0, 0.08);
    border-left: 2.5px solid #eb9641;
    transition: border-left-color 180ms ease-in-out, background-color 180ms ease-in-out;
}
.mumbo-light .mumbo-edit-banner {
    background-color: #efefef;
    border-color: rgba(0, 0, 0, 0.08);
    border-left-color: #eb9641;
}
.mumbo-dark .mumbo-edit-banner {
    background-color: #333333;
    border-color: rgba(255, 255, 255, 0.12);
    border-left-color: #ec9a46;
}
.mumbo-light .mumbo-edit-banner.mumbo-reply-banner {
    border-left-color: #0070b8;
}
.mumbo-dark .mumbo-edit-banner.mumbo-reply-banner {
    border-left-color: #64d2ff;
}
.mumbo-edit-banner-title {
    font-size: 11px;
    font-weight: 600;
    transition: color 180ms ease-in-out;
}
.mumbo-light .mumbo-edit-banner-title {
    color: #9a4b00;
}
.mumbo-dark .mumbo-edit-banner-title {
    color: #ff9f0a;
}
.mumbo-light .mumbo-reply-banner .mumbo-edit-banner-title {
    color: #0070b8;
}
.mumbo-dark .mumbo-reply-banner .mumbo-edit-banner-title {
    color: #64d2ff;
}
.mumbo-edit-banner-preview {
    font-size: 12px;
}
.mumbo-light .mumbo-edit-banner-preview {
    color: rgba(28, 28, 30, 0.72);
}
.mumbo-dark .mumbo-edit-banner-preview {
    color: rgba(245, 245, 247, 0.72);
}
.mumbo-edit-banner-cancel {
    min-width: 24px;
    min-height: 24px;
    border-radius: 999px;
    padding: 0;
}
/* Composer transient notice pill (upload/reaction/reply feedback) */
.mumbo-composer-notice-pill {
    border-radius: 12px;
    padding: 6px 12px;
    font-size: 12px;
    font-weight: 500;
}
.mumbo-light .mumbo-composer-notice-pill {
    background-color: rgba(255, 255, 255, 0.90);
    border: 0.75px solid rgba(0, 0, 0, 0.10);
    color: #1c1c1e;
}
.mumbo-dark .mumbo-composer-notice-pill {
    background-color: rgba(54, 54, 58, 0.92);
    border: 0.75px solid rgba(255, 255, 255, 0.14);
    color: #f5f5f7;
}
/* Tier 3 scroll-safe reaction pills, quick emoji picker, quoted reply card, and tombstone
   (docs/ui-reference/message-actions/README.md — zero per-row blur shaders). */
.mumbo-reaction-pill {
    min-height: 24px;
    border-radius: 999px;
    padding: 3px 7px;
    font-size: 11px;
    font-weight: 600;
    font-variant-numeric: tabular-nums;
    transition: background-color 220ms ease-in-out,
                border-color 220ms ease-in-out,
                color 220ms ease-in-out,
                transform 160ms cubic-bezier(0.25, 0.9, 0.35, 1.0);
}
.mumbo-reaction-pill:active {
    transform: scale(0.94);
}
.mumbo-reaction-pill-enter {
    animation: mumbo-badge-pop-in 240ms cubic-bezier(0.34, 1.32, 0.64, 1.0) both;
}
.mumbo-light .mumbo-reaction-pill {
    background-color: rgba(0, 0, 0, 0.055);
    border: 0.75px solid rgba(0, 0, 0, 0.09);
    color: rgba(28, 28, 30, 0.86);
}
.mumbo-dark .mumbo-reaction-pill {
    background-color: rgba(255, 255, 255, 0.09);
    border: 0.75px solid rgba(255, 255, 255, 0.14);
    color: rgba(245, 245, 247, 0.88);
}
.mumbo-light .mumbo-reaction-pill.mumbo-reaction-pill-active {
    background-color: rgba(0, 112, 184, 0.14);
    border: 1px solid rgba(0, 112, 184, 0.52);
    color: #0070b8;
}
.mumbo-dark .mumbo-reaction-pill.mumbo-reaction-pill-active {
    background-color: rgba(90, 200, 250, 0.22);
    border: 1px solid rgba(100, 210, 255, 0.58);
    color: #64d2ff;
}
.mumbo-reaction-emoji {
    font-size: 13px;
}
.mumbo-reaction-add-btn {
    min-width: 24px;
    min-height: 24px;
    border-radius: 999px;
    padding: 2px 6px;
}
.mumbo-quick-emoji-btn {
    min-width: 30px;
    min-height: 30px;
    border-radius: 999px;
    padding: 0;
    font-size: 15px;
    transition: transform 160ms cubic-bezier(0.25, 0.9, 0.35, 1.0),
                background-color 160ms ease-in-out;
}
.mumbo-quick-emoji-btn:active {
    transform: scale(0.92);
}
.mumbo-reply-quote {
    border-radius: 8px;
    padding: 5px 8px;
    transition: background-color 180ms ease-in-out;
}
.mumbo-light .mumbo-reply-quote {
    background-color: rgba(0, 0, 0, 0.045);
    border: 0.75px solid rgba(0, 0, 0, 0.08);
    border-left: 2.5px solid #0070b8;
    color: rgba(28, 28, 30, 0.78);
}
.mumbo-dark .mumbo-reply-quote {
    background-color: rgba(255, 255, 255, 0.06);
    border: 0.75px solid rgba(255, 255, 255, 0.11);
    border-left: 2.5px solid #64d2ff;
    color: rgba(245, 245, 247, 0.80);
}
.mumbo-reply-quote-sender {
    font-size: 11px;
    font-weight: 600;
}
.mumbo-reply-quote-body {
    font-size: 11px;
    opacity: 0.78;
}
.mumbo-msg-tombstone {
    border-radius: 18px;
    padding: 9px 14px;
    font-style: italic;
    font-size: 13px;
}
.mumbo-light .mumbo-msg-tombstone {
    background-color: rgba(0, 0, 0, 0.04);
    border: 0.75px solid rgba(0, 0, 0, 0.09);
    color: rgba(60, 60, 67, 0.68);
}
.mumbo-dark .mumbo-msg-tombstone {
    background-color: rgba(255, 255, 255, 0.055);
    border: 0.75px solid rgba(255, 255, 255, 0.12);
    color: rgba(235, 235, 245, 0.58);
}
.mumbo-edited-caption {
    font-size: 11px;
    font-weight: 400;
    margin-top: 1px;
}
.mumbo-light .mumbo-edited-caption {
    color: rgba(60, 60, 67, 0.68);
}
.mumbo-dark .mumbo-edited-caption {
    color: rgba(235, 235, 245, 0.58);
}
/* Smooth 220ms ease-in-out jump-to-reply / edit highlight ring fade-in and fade-out. */
.mumbo-msg-highlight-target {
    outline: 2px solid transparent;
    outline-offset: 2px;
    border-radius: 18px;
    transition: outline-color 220ms ease-in-out;
}
.mumbo-msg-edit-highlight {
    outline: 2px solid rgba(0, 112, 184, 0.72);
    outline-offset: 2px;
    border-radius: 18px;
    transition: outline-color 220ms ease-in-out;
}
.mumbo-dark .mumbo-msg-edit-highlight {
    outline-color: rgba(100, 210, 255, 0.72);
}
.mumbo-reduced-motion .mumbo-msg-highlight-target,
.mumbo-reduced-motion .mumbo-msg-edit-highlight {
    transition: none;
}
.mumbo-dark .mumbo-composer-capsule:focus-within,
.mumbo-light .mumbo-composer-capsule:focus-within {
    border-color: rgba(10, 132, 255, 0.55);
    box-shadow: inset 0 0 0 0.5px rgba(10, 132, 255, 0.55);
}
.mumbo-dark .mumbo-composer-capsule:focus-within:backdrop,
.mumbo-light .mumbo-composer-capsule:focus-within:backdrop {
    border-color: rgba(128, 128, 134, 0.28);
    box-shadow: none;
}
.mumbo-composer-divider {
    margin: 0 12px;
}
.mumbo-composer-icon-btn,
.mumbo-composer-icon-btn > button {
    min-width: 36px;
    min-height: 36px;
    border-radius: 999px;
    padding: 0;
}
.mumbo-dark .mumbo-composer-icon-btn {
    background-color: rgba(58, 58, 58, 0.78);
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24);
    color: #f5f5f7;
}
.mumbo-dark .mumbo-composer-icon-btn:backdrop {
    background-color: rgba(44, 44, 46, 0.68);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: none;
}
.mumbo-light .mumbo-composer-icon-btn {
    background-color: rgba(255, 255, 255, 0.88);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 2px 6px rgba(0, 0, 0, 0.08);
    color: #1c1c1e;
}
.mumbo-light .mumbo-composer-icon-btn:backdrop {
    background-color: rgba(242, 242, 245, 0.82);
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}
.mumbo-composer-field {
    min-height: 34px;
}
.mumbo-composer-input {
    background-color: transparent;
    background-image: none;
    border: none;
    box-shadow: none;
    outline: none;
    padding: 4px 0;
}
.mumbo-composer-input:focus-within {
    outline: none;
}
.mumbo-composer-send-btn {
    min-width: 28px;
    min-height: 28px;
    border-radius: 999px;
    padding: 0;
    background-color: #0d82ff;
    background-image: linear-gradient(180deg, #148aff 0%, #0570f5 100%);
    color: #ffffff;
    border: 1px solid rgba(255, 255, 255, 0.26);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.26), 0 2px 6px rgba(5, 112, 245, 0.32);
}
.mumbo-composer-send-btn:backdrop {
    opacity: 0.72;
    box-shadow: none;
}
.mumbo-composer-send-btn:disabled {
    background-image: none;
    box-shadow: none;
    opacity: 0.45;
}
.mumbo-drop-active {
    border: 1.5px solid #0a84ff;
    background-color: rgba(10, 132, 255, 0.08);
    transition: border-color 220ms ease-in-out, background-color 220ms ease-in-out;
}
.mumbo-attach-card {
    border-radius: 16px;
    padding: 0;
    min-width: 44px;
    min-height: 44px;
    overflow: hidden;
}
.mumbo-dark .mumbo-attach-card {
    background-color: rgba(58, 58, 60, 0.72);
    border: 1px solid rgba(255, 255, 255, 0.12);
    box-shadow: 0 2px 6px rgba(0, 0, 0, 0.24);
}
.mumbo-light .mumbo-attach-card {
    background-color: rgba(255, 255, 255, 0.72);
    border: 1px solid rgba(0, 0, 0, 0.10);
    box-shadow: 0 2px 6px rgba(0, 0, 0, 0.08);
}
.mumbo-pending-strip {
    padding: 4px 0;
}
@keyframes mumbo-tile-pop-in {
    0% { opacity: 0.0; transform: scale(0.88); }
    100% { opacity: 1.0; transform: scale(1.0); }
}
.mumbo-pending-thumb {
    border-radius: 12px;
    min-width: 44px;
    min-height: 44px;
    overflow: hidden;
}
.mumbo-pending-thumb-enter {
    animation: mumbo-tile-pop-in 240ms cubic-bezier(0.34, 1.32, 0.64, 1.0) both;
}
.mumbo-dark .mumbo-pending-thumb {
    background-color: rgba(255, 255, 255, 0.08);
    border: 1px solid rgba(255, 255, 255, 0.14);
}
.mumbo-light .mumbo-pending-thumb {
    background-color: rgba(0, 0, 0, 0.06);
    border: 1px solid rgba(0, 0, 0, 0.12);
}
.mumbo-pending-scrim {
    background-color: rgba(0, 0, 0, 0.45);
    border-radius: 8px;
}
.mumbo-pending-remove {
    border-radius: 999px;
    min-width: 18px;
    min-height: 18px;
    padding: 0;
    background-color: rgba(0, 0, 0, 0.68);
    color: #ffffff;
}
.mumbo-pending-retry {
    border-radius: 999px;
    min-width: 24px;
    min-height: 24px;
    padding: 0;
    background-color: rgba(255, 59, 48, 0.85);
    color: #ffffff;
}
.mumbo-toast {
    border-radius: 24px;
    padding: 10px 16px;
    font-weight: 500;
}
.mumbo-dark .mumbo-toast {
    background-color: rgba(44, 44, 46, 0.92);
    box-shadow: 0 4px 14px rgba(0, 0, 0, 0.30);
}
.mumbo-light .mumbo-toast {
    background-color: rgba(255, 255, 255, 0.92);
    box-shadow: 0 4px 14px rgba(0, 0, 0, 0.14);
}
.mumbo-toast-info { color: #0a84ff; }
.mumbo-toast-success { color: #28a745; }
.mumbo-toast-warning { color: #ff9f0a; }
.mumbo-toast-error { color: #ff3b30; }
.mumbo-show-earlier {
    font-size: 11px;
    font-weight: 500;
    padding: 4px 10px;
    border-radius: 999px;
}
window.mumbo-gallery-window {
    background: none;
}
.mumbo-gallery-backdrop {
    background-color: #000000;
    color: #f5f5f7;
}
.mumbo-gallery-pill {
    border-radius: 999px;
    padding: 6px 12px;
    font-size: 13px;
    font-weight: 600;
    font-variant-numeric: tabular-nums;
    background-color: rgba(255, 255, 255, 0.14);
    color: rgba(255, 255, 255, 0.92);
}
.mumbo-gallery-close-btn {
    border-radius: 999px;
    min-width: 32px;
    min-height: 32px;
    padding: 0;
    background-color: rgba(255, 255, 255, 0.16);
    color: #ffffff;
}
.mumbo-gallery-close-btn:hover {
    background-color: rgba(255, 255, 255, 0.28);
}
.mumbo-gallery-nav-btn {
    border-radius: 999px;
    min-width: 40px;
    min-height: 40px;
    padding: 0;
    background-color: rgba(0, 0, 0, 0.48);
    color: #ffffff;
}
.mumbo-gallery-nav-btn:hover {
    background-color: rgba(0, 0, 0, 0.72);
}
.mumbo-gallery-meta {
    font-size: 12px;
    color: rgba(255, 255, 255, 0.80);
    font-variant-numeric: tabular-nums;
}
.mumbo-gallery-hint {
    font-size: 11px;
    color: rgba(255, 255, 255, 0.55);
}
.mumbo-gallery-muted {
    color: rgba(255, 255, 255, 0.65);
}
.mumbo-voice-banner {
    padding: 6px 14px;
    font-size: 12px;
}
.mumbo-dark .mumbo-voice-banner {
    background-color: rgba(255, 149, 0, 0.14);
    border-top: 1px solid rgba(255, 149, 0, 0.25);
    color: #ffd59a;
}
.mumbo-light .mumbo-voice-banner {
    background-color: rgba(255, 149, 0, 0.16);
    border-top: 1px solid rgba(255, 149, 0, 0.25);
    color: #7c4400;
}
.mumbo-vad-frame {
    border-radius: 4px;
    border: 1px solid rgba(142, 142, 147, 0.30);
}
.mumbo-warning-banner {
    border-radius: 12px;
    padding: 8px 12px;
    background-color: rgba(255, 149, 0, 0.14);
    border: 1px solid rgba(255, 149, 0, 0.30);
    font-size: 12px;
}
.mumbo-dark .mumbo-warning-banner {
    color: #ffd59a;
}
.mumbo-light .mumbo-warning-banner {
    color: #7c4400;
}
.mumbo-mixer-card {
    border-radius: 14px;
    padding: 12px 14px;
}
.mumbo-mixer-sidebar-row {
    border-radius: 10px;
    padding: 8px 10px;
    background: transparent;
    border: 1px solid transparent;
    transition: background-color 220ms ease-in-out, border-color 220ms ease-in-out;
}
.mumbo-dark .mumbo-mixer-sidebar-row:hover {
    background-color: rgba(255, 255, 255, 0.06);
}
.mumbo-light .mumbo-mixer-sidebar-row:hover {
    background-color: rgba(0, 0, 0, 0.045);
}
.mumbo-dark .mumbo-mixer-sidebar-row-selected {
    background-color: rgba(75, 126, 247, 0.30);
    border-color: rgba(75, 126, 247, 0.52);
}
.mumbo-dark .mumbo-mixer-sidebar-row-selected:backdrop {
    background-color: rgba(30, 58, 79, 0.72);
    border-color: rgba(75, 126, 247, 0.22);
}
.mumbo-light .mumbo-mixer-sidebar-row-selected {
    background-color: rgba(75, 126, 247, 0.16);
    border-color: rgba(0, 112, 184, 0.34);
}
.mumbo-light .mumbo-mixer-sidebar-row-selected:backdrop {
    background-color: rgba(167, 182, 195, 0.42);
    border-color: rgba(0, 0, 0, 0.08);
}
.mumbo-mixer-sidebar-footer {
    padding: 10px 14px;
}
.mumbo-mixer-detail-title {
    margin-left: 12px;
    margin-right: 4px;
}
.mumbo-dark .mumbo-mixer-card {
    background-color: rgba(255, 255, 255, 0.045);
    border: 1px solid rgba(255, 255, 255, 0.09);
}
.mumbo-light .mumbo-mixer-card {
    background-color: rgba(0, 0, 0, 0.035);
    border: 1px solid rgba(0, 0, 0, 0.09);
}
.mumbo-mixer-badge {
    border-radius: 6px;
    padding: 2px 6px;
    font-size: 11px;
    font-weight: 700;
    font-family: monospace;
    background-color: rgba(10, 132, 255, 0.18);
    color: #0a84ff;
}
/* Tier 3 scroll-safe downlink audio route badges (zero per-row blur shaders;
   matches docs/ui-reference/server-mixed-audio-splitout/README.md §2.1). */
.mumbo-audio-mix-badge {
    border-radius: 999px;
    padding: 3px 8px;
    font-size: 11px;
    font-weight: 600;
    border-width: 1px;
    border-style: solid;
    transition: background-color 180ms ease-in-out, border-color 180ms ease-in-out, color 180ms ease-in-out, opacity 180ms ease-in-out;
}
.mumbo-light .mumbo-audio-mix-badge-neutral {
    color: rgba(28, 28, 30, 0.68);
    background-color: rgba(0, 0, 0, 0.08);
    border-color: rgba(0, 0, 0, 0.14);
}
.mumbo-dark .mumbo-audio-mix-badge-neutral {
    color: rgba(245, 245, 247, 0.72);
    background-color: rgba(255, 255, 255, 0.11);
    border-color: rgba(255, 255, 255, 0.18);
}
.mumbo-light .mumbo-audio-mix-badge-accent {
    color: #0070b8;
    background-color: rgba(0, 112, 184, 0.14);
    border-color: rgba(0, 112, 184, 0.32);
}
.mumbo-dark .mumbo-audio-mix-badge-accent {
    color: #5ac8fa;
    background-color: rgba(90, 200, 250, 0.22);
    border-color: rgba(90, 200, 250, 0.42);
}
.mumbo-audio-mix-badge-on-accent {
    color: #ffffff;
    background-color: rgba(255, 255, 255, 0.22);
    border-color: rgba(255, 255, 255, 0.42);
}
.mumbo-audio-mix-warning-text {
    color: #c96a00;
}
.mumbo-dark .mumbo-audio-mix-warning-text {
    color: #ff9f0a;
}
.mumbo-audio-mix-fx-dim {
    opacity: 0.58;
}
.mumbo-status-dot-active {
    border-radius: 999px;
    min-width: 7px;
    min-height: 7px;
    background-color: #34c759;
}
.mumbo-status-dot-idle {
    border-radius: 999px;
    min-width: 7px;
    min-height: 7px;
    background-color: rgba(142, 142, 147, 0.65);
}

/* Channel Switch Transition UI (Apple benchmark: docs/ui-reference/channel-switch-transition/) */
@keyframes mumbo-switch-shimmer {
    0% { opacity: 0.72; }
    50% { opacity: 1.0; }
    100% { opacity: 0.72; }
}
.mumbo-switch-progress {
    min-height: 3px;
    margin: 0;
    padding: 0;
    background: transparent;
    border: none;
}
.mumbo-switch-progress trough {
    min-height: 3px;
    border-radius: 999px;
    border: none;
    box-shadow: none;
}
.mumbo-dark .mumbo-switch-progress trough {
    background-color: rgba(255, 255, 255, 0.16);
}
.mumbo-light .mumbo-switch-progress trough {
    background-color: rgba(0, 0, 0, 0.10);
}
.mumbo-switch-progress progress {
    min-height: 3px;
    border-radius: 999px;
    background-color: #0a84ff;
    background-image: linear-gradient(90deg, #0a84ff 0%, #5ac8fa 55%, #0a84ff 100%);
    border: none;
    box-shadow: none;
    animation: mumbo-switch-shimmer 1.1s linear infinite;
}
.mumbo-switch-progress.mumbo-switch-progress-failed progress {
    background-color: #ff9500;
    background-image: none;
    animation: none;
}
.mumbo-reduced-motion .mumbo-switch-progress progress {
    background-image: none;
    animation: none;
    transition: none;
}
.mumbo-switch-pill {
    border-radius: 12px;
    padding: 5px 10px;
}
.mumbo-dark .mumbo-switch-pill {
    background-color: rgba(44, 44, 46, 0.84);
    border: 1px solid rgba(255, 255, 255, 0.10);
}
.mumbo-light .mumbo-switch-pill {
    background-color: rgba(255, 255, 255, 0.84);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: 0 2px 6px rgba(0, 0, 0, 0.06);
}
.mumbo-switch-pill.mumbo-switch-pill-failed {
    border-color: rgba(255, 149, 0, 0.35);
}
.mumbo-switch-pill-name {
    font-size: 12px;
    font-weight: 600;
}
.mumbo-switch-pill-phase {
    font-size: 12px;
    opacity: 0.72;
}
.mumbo-switch-pill-pct {
    font-size: 11px;
    opacity: 0.72;
    font-variant-numeric: tabular-nums;
}
.mumbo-switch-pill-error {
    font-size: 12px;
    font-weight: 500;
}
.mumbo-switch-pill-warn-icon {
    color: #ff9500;
}
.mumbo-switch-retry-btn {
    min-height: 22px;
    padding: 0 8px;
    border-radius: 999px;
    font-size: 11px;
    font-weight: 600;
}
.mumbo-switch-dismiss-btn {
    min-width: 22px;
    min-height: 22px;
    padding: 0;
    border-radius: 999px;
}
.mumbo-channel-switching {
    color: #0a84ff;
    font-weight: 600;
}
.mumbo-dark .mumbo-channel-row-switching {
    background-color: rgba(10, 132, 255, 0.16);
    border: 1px solid rgba(10, 132, 255, 0.42);
}
.mumbo-light .mumbo-channel-row-switching {
    background-color: rgba(10, 132, 255, 0.12);
    border: 1px solid rgba(10, 132, 255, 0.30);
}
.mumbo-switch-dot {
    min-width: 8px;
    min-height: 8px;
    border-radius: 999px;
    background-color: #0a84ff;
}
.mumbo-reduced-motion .mumbo-channel-row,
.mumbo-reduced-motion .mumbo-channel-row-switching,
.mumbo-reduced-motion .mumbo-switch-pill,
.mumbo-reduced-motion .mumbo-avatar-circle-speaking,
.mumbo-reduced-motion .mumbo-avatar-bare-speaking,
.mumbo-reduced-motion .mumbo-channel-drop-target,
.mumbo-reduced-motion .mumbo-drop-active,
.mumbo-reduced-motion .mumbo-scroll-bottom-wrap,
.mumbo-reduced-motion .mumbo-scroll-bottom-btn,
.mumbo-reduced-motion .mumbo-badge-pop,
.mumbo-reduced-motion .mumbo-badge-pop-enter,
.mumbo-reduced-motion .mumbo-unread-badge,
.mumbo-reduced-motion .mumbo-mention-badge,
.mumbo-reduced-motion .mumbo-dm-unread-badge,
.mumbo-reduced-motion .mumbo-reaction-pill,
.mumbo-reduced-motion .mumbo-reaction-pill-enter,
.mumbo-reduced-motion .mumbo-quick-emoji-btn,
.mumbo-reduced-motion .mumbo-reply-quote,
.mumbo-reduced-motion .mumbo-edit-banner,
.mumbo-reduced-motion .mumbo-edit-banner-title,
.mumbo-reduced-motion .mumbo-pending-thumb-enter,
.mumbo-reduced-motion .mumbo-typing-capsule,
.mumbo-reduced-motion .mumbo-sticky-pill-enter,
.mumbo-reduced-motion .mumbo-audio-btn,
.mumbo-reduced-motion .mumbo-leave-icon-btn,
.mumbo-reduced-motion .mumbo-mention-row,
.mumbo-reduced-motion .mumbo-dm-row,
.mumbo-reduced-motion .mumbo-mixer-sidebar-row,
.mumbo-reduced-motion .mumbo-audio-mix-badge,
.mumbo-reduced-motion .mumbo-disclosure-chevron {
    transition: none;
    animation: none;
}
.mumbo-reduced-motion .mumbo-scroll-bottom-wrap,
.mumbo-reduced-motion .mumbo-scroll-bottom-btn:active,
.mumbo-reduced-motion .mumbo-badge-pop,
.mumbo-reduced-motion .mumbo-reaction-pill:active,
.mumbo-reduced-motion .mumbo-quick-emoji-btn:active,
.mumbo-reduced-motion .mumbo-audio-btn:active,
.mumbo-reduced-motion .mumbo-leave-icon-btn:active {
    transform: none;
}

/* Mentions (@user / @all) & Unread @ Badges — Apple #570 Benchmark */
.mumbo-mention-badge {
    background-color: #b45309;
    color: #ffffff;
    border-radius: 999px;
    min-width: 18px;
    min-height: 18px;
    padding: 0 5px;
    font-size: 10px;
    font-weight: 700;
}
.mumbo-light .mumbo-msg-mention-highlight {
    background-color: rgba(245, 158, 11, 0.11);
    border: 1px solid rgba(217, 119, 6, 0.42);
    border-left: 3px solid #d97706;
}
.mumbo-dark .mumbo-msg-mention-highlight {
    background-color: rgba(245, 158, 11, 0.16);
    border: 1px solid rgba(251, 191, 36, 0.46);
    border-left: 3px solid #fbbf24;
}
.mumbo-mention-popover {
    border-radius: 14px;
    padding: 6px 8px;
}
.mumbo-light .mumbo-mention-popover {
    background-color: rgba(255, 255, 255, 0.88);
    border: 1px solid rgba(0, 0, 0, 0.08);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.85), 0 6px 24px rgba(0, 0, 0, 0.10);
}
.mumbo-light .mumbo-mention-popover:backdrop {
    background-color: rgba(242, 242, 245, 0.86);
    border-color: rgba(0, 0, 0, 0.06);
    box-shadow: none;
}
.mumbo-dark .mumbo-mention-popover {
    background-color: rgba(54, 54, 58, 0.88);
    border: 1px solid rgba(255, 255, 255, 0.14);
    box-shadow: inset 0 0.75px 0 rgba(255, 255, 255, 0.24);
}
.mumbo-dark .mumbo-mention-popover:backdrop {
    background-color: rgba(44, 44, 46, 0.84);
    border-color: rgba(255, 255, 255, 0.08);
    box-shadow: none;
}
.mumbo-mention-row {
    min-height: 38px;
    padding: 2px 10px;
    border-radius: 9px;
    transition: background-color 220ms ease-in-out;
}
.mumbo-light .mumbo-mention-row:hover {
    background-color: rgba(0, 0, 0, 0.05);
}
.mumbo-dark .mumbo-mention-row:hover {
    background-color: rgba(255, 255, 255, 0.07);
}
.mumbo-light .mumbo-mention-row-selected {
    background-color: rgba(10, 132, 255, 0.14);
}
.mumbo-dark .mumbo-mention-row-selected {
    background-color: rgba(10, 132, 255, 0.28);
}
.mumbo-mention-all-icon {
    background-color: #b45309;
    color: #ffffff;
    border-radius: 999px;
    font-size: 12px;
    font-weight: 700;
}
.mumbo-mention-online-dot {
    min-width: 6px;
    min-height: 6px;
    border-radius: 999px;
    background-color: #34c759;
}

/* Direct Messages Inbox, Picker & Thread View — Apple #572 Benchmark */
.mumbo-dm-section-header {
    min-height: 28px;
    padding: 0 6px;
}
.mumbo-dm-section-title {
    font-size: 11px;
    font-weight: 700;
    letter-spacing: 0.4px;
    opacity: 0.72;
}
.mumbo-dm-row {
    border-radius: 10px;
    padding: 6px 8px;
    transition: background-color 220ms ease-in-out;
}
.mumbo-light .mumbo-dm-row:hover {
    background-color: rgba(0, 0, 0, 0.05);
}
.mumbo-dark .mumbo-dm-row:hover {
    background-color: rgba(255, 255, 255, 0.06);
}
.mumbo-light .mumbo-dm-row-selected {
    background-color: rgba(10, 132, 255, 0.14);
}
.mumbo-dark .mumbo-dm-row-selected {
    background-color: rgba(10, 132, 255, 0.28);
}
.mumbo-dm-unread-badge {
    background-color: #d70015;
    color: #ffffff;
    border-radius: 999px;
    min-width: 18px;
    min-height: 18px;
    padding: 0 5px;
    font-size: 10px;
    font-weight: 700;
    font-variant-numeric: tabular-nums;
}
.mumbo-dm-unread-badge-single {
    padding: 0;
}
.mumbo-dm-online-dot {
    min-width: 8px;
    min-height: 8px;
    border-radius: 999px;
    background-color: #34c759;
}
.mumbo-light .mumbo-dm-online-dot {
    border: 1.5px solid #f5f5f7;
}
.mumbo-dark .mumbo-dm-online-dot {
    border: 1.5px solid #1e1e1e;
}
.mumbo-dm-preview {
    font-size: 12px;
}
.mumbo-light .mumbo-dm-preview {
    color: #57575c;
}
.mumbo-dark .mumbo-dm-preview {
    color: #a8a8ad;
}
.mumbo-dm-time {
    font-size: 11px;
    font-variant-numeric: tabular-nums;
}
.mumbo-light .mumbo-dm-time {
    color: #57575c;
}
.mumbo-dark .mumbo-dm-time {
    color: #a8a8ad;
}
.mumbo-dm-ignored-pill {
    border-radius: 999px;
    padding: 1px 7px;
    font-size: 10px;
    font-weight: 600;
}
.mumbo-light .mumbo-dm-ignored-pill {
    background-color: rgba(0, 0, 0, 0.08);
    color: #45454a;
}
.mumbo-dark .mumbo-dm-ignored-pill {
    background-color: rgba(255, 255, 255, 0.14);
    color: #e5e5ea;
}
.mumbo-dm-thread-header {
    min-height: 52px;
    padding: 6px 16px;
}
.mumbo-light .mumbo-dm-thread-header {
    background-color: rgba(245, 245, 247, 0.92);
    border-bottom: 1px solid rgba(0, 0, 0, 0.08);
}
.mumbo-dark .mumbo-dm-thread-header {
    background-color: rgba(28, 28, 30, 0.92);
    border-bottom: 1px solid rgba(255, 255, 255, 0.10);
}
.mumbo-dm-back-btn {
    border-radius: 999px;
    min-height: 28px;
    padding: 0 11px;
    font-size: 12px;
    font-weight: 600;
}
.mumbo-light .mumbo-dm-back-btn {
    background-color: #ddeaf7;
    color: #1d4ed8;
}
.mumbo-dark .mumbo-dm-back-btn {
    background-color: #1f354d;
    color: #93c5fd;
}
.mumbo-dm-privacy-footer {
    font-size: 11px;
    padding: 4px 16px 2px 16px;
}
.mumbo-light .mumbo-dm-privacy-footer {
    color: #57575c;
}
.mumbo-dark .mumbo-dm-privacy-footer {
    color: #a8a8ad;
}
.mumbo-sidebar-identity-footer {
    padding: 8px 10px;
    border-top: 1px solid rgba(120, 120, 128, 0.18);
}
.mumbo-dark .mumbo-sidebar-identity-footer {
    background-color: rgba(28, 28, 30, 0.78);
    border-top-color: rgba(255, 255, 255, 0.10);
}
.mumbo-light .mumbo-sidebar-identity-footer {
    background-color: rgba(255, 255, 255, 0.78);
    border-top-color: rgba(0, 0, 0, 0.08);
}
.mumbo-sidebar-identity-label {
    font-size: 11px;
    font-family: monospace;
}
.mumbo-sidebar-signin-btn {
    font-size: 11px;
    font-weight: 600;
    min-height: 24px;
    padding: 2px 10px;
    border-radius: 999px;
}
.mumbo-sidebar-leave-btn {
    min-width: 24px;
    min-height: 24px;
    padding: 2px 4px;
    border-radius: 6px;
}
.mumbo-saved-identity-card {
    border-radius: 12px;
    padding: 8px 10px;
    border: 1px solid rgba(120, 120, 128, 0.18);
}
.mumbo-light .mumbo-saved-identity-card {
    background-color: rgba(255, 255, 255, 0.72);
    border-color: rgba(0, 0, 0, 0.08);
}
.mumbo-dark .mumbo-saved-identity-card {
    background-color: rgba(44, 44, 46, 0.72);
    border-color: rgba(255, 255, 255, 0.10);
}
.mumbo-dm-guest-banner {
    border-radius: 12px;
    padding: 8px 12px;
    margin: 4px 14px 2px 14px;
}
.mumbo-light .mumbo-dm-guest-banner {
    background-color: rgba(29, 78, 216, 0.08);
    border: 1px solid rgba(29, 78, 216, 0.24);
    color: #1d4ed8;
}
.mumbo-dark .mumbo-dm-guest-banner {
    background-color: rgba(147, 197, 253, 0.14);
    border: 1px solid rgba(147, 197, 253, 0.34);
    color: #93c5fd;
}
.mumbo-dm-guest-banner-text {
    font-size: 12px;
    font-weight: 500;
}
.mumbo-toast-action {
    border-radius: 999px;
    font-size: 12px;
    font-weight: 600;
    min-height: 26px;
    padding: 2px 12px;
}
.mumbo-auth-notice {
    border-radius: 10px;
    padding: 8px 12px;
    font-size: 12px;
}
.mumbo-light .mumbo-auth-notice {
    background-color: rgba(120, 120, 128, 0.10);
    color: #3a3a3c;
}
.mumbo-dark .mumbo-auth-notice {
    background-color: rgba(255, 255, 255, 0.08);
    color: #d1d1d6;
}
.mumbo-auth-error {
    font-size: 12px;
}
.mumbo-light .mumbo-auth-error {
    color: #ff3b30;
}
.mumbo-dark .mumbo-auth-error {
    color: #ff453a;
}
.mumbo-auth-hint {
    font-size: 11px;
    opacity: 0.72;
}
.mumbo-profile-popover-body {
    padding: 14px;
}
"#;

const SNI_INTERFACE_XML: &str = r#"
<node>
  <interface name="org.kde.StatusNotifierItem">
    <property name="Category" type="s" access="read"/>
    <property name="Id" type="s" access="read"/>
    <property name="Title" type="s" access="read"/>
    <property name="Status" type="s" access="read"/>
    <property name="IconName" type="s" access="read"/>
    <property name="IconPixmap" type="a(iiay)" access="read"/>
    <property name="IconThemePath" type="s" access="read"/>
    <property name="ItemIsMenu" type="b" access="read"/>
    <property name="ToolTip" type="(sa(iiay)ss)" access="read"/>
    <method name="Activate">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="SecondaryActivate">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="ContextMenu">
      <arg name="x" type="i" direction="in"/>
      <arg name="y" type="i" direction="in"/>
    </method>
    <method name="Scroll">
      <arg name="delta" type="i" direction="in"/>
      <arg name="orientation" type="s" direction="in"/>
    </method>
    <signal name="NewIcon"/>
    <signal name="NewToolTip"/>
    <signal name="NewStatus">
      <arg name="status" type="s"/>
    </signal>
  </interface>
</node>
"#;

#[derive(Debug)]
struct UiUpdate {
    snapshot: SessionSnapshot,
    toast: Option<ToastMessage>,
}

#[derive(Debug)]
struct MovePasswordPrompt {
    scope: MoveScopeGuard,
    source_channel_id: String,
    identity: String,
    target_channel_id: String,
    invalid_retry: bool,
}

struct TraySharedState {
    status: TrayVoiceStatus,
    tooltip: String,
}

/// Optional native `org.kde.StatusNotifierItem` D-Bus host implemented with
/// zero extra Cargo dependencies using `gtk4::gio`.
struct StatusNotifierHost {
    connection: gio::DBusConnection,
    registration_id: Option<gio::RegistrationId>,
    shared: Arc<Mutex<TraySharedState>>,
    watcher_registered: bool,
}

impl StatusNotifierHost {
    fn try_register<F>(on_action: F) -> Option<Self>
    where
        F: Fn(TrayAction) + 'static,
    {
        let connection =
            gio::bus_get_sync(gio::BusType::Session, None::<&gio::Cancellable>).ok()?;
        let node_info = gio::DBusNodeInfo::for_xml(SNI_INTERFACE_XML).ok()?;
        let iface_info = node_info.lookup_interface("org.kde.StatusNotifierItem")?;
        let bus_name = format!("org.kde.StatusNotifierItem-{}-1", std::process::id());

        let shared = Arc::new(Mutex::new(TraySharedState {
            status: TrayVoiceStatus::Disconnected,
            tooltip: "Mumbo — Disconnected".to_string(),
        }));
        let on_action = Rc::new(on_action);
        let shared_prop = Arc::clone(&shared);
        let on_action_cb = Rc::clone(&on_action);

        let registration_id = connection
            .register_object("/StatusNotifierItem", &iface_info)
            .method_call(
                move |_conn, _sender, _obj_path, _iface, method_name, _params, invocation| {
                    match method_name {
                        "Activate" => {
                            on_action_cb(TrayAction::ToggleWindow);
                            invocation.return_value(None);
                        }
                        "SecondaryActivate" => {
                            on_action_cb(TrayAction::ToggleMute);
                            invocation.return_value(None);
                        }
                        "ContextMenu" => {
                            on_action_cb(TrayAction::RaiseWindow);
                            invocation.return_value(None);
                        }
                        "Scroll" => {
                            invocation.return_value(None);
                        }
                        _ => {
                            invocation.return_error(
                                gio::DBusError::UnknownMethod,
                                "unknown StatusNotifierItem method",
                            );
                        }
                    }
                },
            )
            .property(move |_conn, _sender, _obj_path, _iface, prop_name| {
                let guard = shared_prop.lock().ok();
                let (status, tooltip) = guard
                    .map(|g| (g.status, g.tooltip.clone()))
                    .unwrap_or((TrayVoiceStatus::Disconnected, "Mumbo".to_string()));
                match prop_name {
                    "Category" => "Communications".to_variant(),
                    "Id" => "org.mumbo.LinuxClient".to_variant(),
                    "Title" => "Mumbo".to_variant(),
                    "Status" => {
                        let s = match status {
                            TrayVoiceStatus::Disconnected => "Passive",
                            _ => "Active",
                        };
                        s.to_variant()
                    }
                    "IconName" => status.icon_name().to_variant(),
                    "IconPixmap" => crate::tray_icon::icon_pixmap(status).to_variant(),
                    "IconThemePath" => "".to_variant(),
                    "ItemIsMenu" => false.to_variant(),
                    "ToolTip" => {
                        let pixmap: Vec<(i32, i32, Vec<u8>)> = Vec::new();
                        (status.icon_name(), pixmap, "Mumbo", tooltip.as_str()).to_variant()
                    }
                    _ => "".to_variant(),
                }
            })
            .build()
            .ok()?;

        let _ = connection.call_sync(
            Some("org.freedesktop.DBus"),
            "/org/freedesktop/DBus",
            "org.freedesktop.DBus",
            "RequestName",
            Some(&(bus_name.as_str(), 0u32).to_variant()),
            None,
            gio::DBusCallFlags::NONE,
            1000,
            None::<&gio::Cancellable>,
        );

        let watcher_registered = connection
            .call_sync(
                Some("org.kde.StatusNotifierWatcher"),
                "/StatusNotifierWatcher",
                "org.kde.StatusNotifierWatcher",
                "RegisterStatusNotifierItem",
                Some(&(bus_name.as_str(),).to_variant()),
                None,
                gio::DBusCallFlags::NONE,
                1000,
                None::<&gio::Cancellable>,
            )
            .is_ok();

        Some(Self {
            connection,
            registration_id: Some(registration_id),
            shared,
            watcher_registered,
        })
    }

    fn is_registered(&self) -> bool {
        self.watcher_registered
    }

    fn update(&self, snapshot: &SessionSnapshot, window_visible: bool) {
        let menu_state = derive_tray_menu_state(snapshot, window_visible);
        self.apply_status_and_tooltip(menu_state.status, menu_state.tooltip);
    }

    fn update_speaking(
        &self,
        snapshot: &SessionSnapshot,
        local_speaking: bool,
        participants: &[ParticipantSpeakingState],
    ) {
        let status = derive_tray_status_from_speaking(snapshot, local_speaking, participants);
        let server_name = snapshot.server_info.as_ref().map(|info| info.name.as_str());
        self.update_status(status, server_name);
    }

    fn update_status(&self, status: TrayVoiceStatus, server_name: Option<&str>) {
        let (icon_changed, tip_changed) = if let Ok(mut guard) = self.shared.lock() {
            let icon_changed = guard.status != status;
            let tip_changed = !tray_tooltip_matches(&guard.tooltip, server_name, status);
            if icon_changed {
                guard.status = status;
            }
            if tip_changed {
                guard.tooltip = format_tray_tooltip(server_name, status);
            }
            (icon_changed, tip_changed)
        } else {
            return;
        };
        self.emit_changes(status, icon_changed, tip_changed);
    }

    fn apply_status_and_tooltip(&self, status: TrayVoiceStatus, tooltip: String) {
        let (icon_changed, tip_changed) = if let Ok(mut guard) = self.shared.lock() {
            let icon_changed = guard.status != status;
            let tip_changed = guard.tooltip != tooltip;
            if icon_changed {
                guard.status = status;
            }
            if tip_changed {
                guard.tooltip = tooltip;
            }
            (icon_changed, tip_changed)
        } else {
            return;
        };
        self.emit_changes(status, icon_changed, tip_changed);
    }

    fn emit_changes(&self, status: TrayVoiceStatus, icon_changed: bool, tip_changed: bool) {
        if icon_changed {
            let status_str = match status {
                TrayVoiceStatus::Disconnected => "Passive",
                _ => "Active",
            };
            let _ = self.connection.emit_signal(
                None,
                "/StatusNotifierItem",
                "org.kde.StatusNotifierItem",
                "NewIcon",
                None,
            );
            let _ = self.connection.emit_signal(
                None,
                "/StatusNotifierItem",
                "org.kde.StatusNotifierItem",
                "NewStatus",
                Some(&(status_str,).to_variant()),
            );
        }
        if tip_changed {
            let _ = self.connection.emit_signal(
                None,
                "/StatusNotifierItem",
                "org.kde.StatusNotifierItem",
                "NewToolTip",
                None,
            );
        }
    }

    fn unregister(&mut self) {
        if let Some(id) = self.registration_id.take() {
            let _ = self.connection.unregister_object(id);
        }
    }
}

impl Drop for StatusNotifierHost {
    fn drop(&mut self) {
        self.unregister();
    }
}

#[derive(Clone, Copy)]
enum TrayAction {
    ToggleWindow,
    RaiseWindow,
    ToggleMute,
}

#[derive(Clone)]
struct MixerTrackWidgets {
    level_bar: gtk::LevelBar,
    level_label: gtk::Label,
    gain_scale: gtk::Scale,
    gain_label: gtk::Label,
    mute_button: gtk::ToggleButton,
    bypass_button: gtk::ToggleButton,
}

#[derive(Clone)]
struct PerUserAudioMixWidgets {
    root: gtk::Box,
    badge_stack: gtk::Stack,
    body_box: gtk::Box,
    last_state: Rc<RefCell<Option<PerUserAudioMixControlState>>>,
}

#[derive(Clone)]
struct ConnectionStatsWidgets {
    window: adw::Window,
    server_name_row: adw::ActionRow,
    server_version_row: adw::ActionRow,
    channels_row: adw::ActionRow,
    latency_row: adw::ActionRow,
    voice_channel_row: adw::ActionRow,
    downlink_row: adw::ActionRow,
    downlink_primary_label: gtk::Label,
    downlink_reason_label: gtk::Label,
    format_row: adw::ActionRow,
    capability_row: adw::ActionRow,
}

#[derive(Clone)]
struct RemoteVolumeWidgets {
    identity: String,
    scale: gtk::Scale,
    value_label: gtk::Label,
    syncing: Rc<Cell<bool>>,
}

#[derive(Clone)]
struct MixerWidgets {
    window: adw::Window,
    split_view: adw::NavigationSplitView,
    title_label: gtk::Label,
    status_dot: gtk::Box,
    status_label: gtk::Label,
    error_banner: gtk::Box,
    error_label: gtk::Label,
    sidebar_rows: Vec<gtk::Button>,
    remote_section_sep: gtk::Separator,
    remote_section_heading: gtk::Label,
    remote_sidebar_box: gtk::Box,
    remote_detail_box: gtk::Box,
    detail_stack: gtk::Stack,
    selected_track_idx: Rc<Cell<usize>>,
    selected_remote_identity: Rc<RefCell<Option<String>>>,
    last_remote_render_sig: Rc<RefCell<String>>,
    remote_volume_widgets: Rc<RefCell<Option<RemoteVolumeWidgets>>>,
    track_widgets: Vec<MixerTrackWidgets>,
}

#[derive(Clone)]
struct PreferencesWidgets {
    window: adw::PreferencesWindow,
    general_page: adw::PreferencesPage,
    account_page: adw::PreferencesPage,
    audio_page: adw::PreferencesPage,
    about_page: adw::PreferencesPage,
    account_status_row: adw::ActionRow,
    account_user_id_row: adw::ActionRow,
    account_remembered_pw_row: adw::ActionRow,
    account_storage_row: adw::ActionRow,
    account_sign_in_row: adw::ActionRow,
    account_sign_out_row: adw::ActionRow,
    account_sign_in_btn: gtk::Button,
    chat_mention_row: adw::SwitchRow,
    message_text_row: adw::SwitchRow,
    downlink_mode_row: adw::ComboRow,
    downlink_mode_syncing: Rc<Cell<bool>>,
    downlink_switching_row: adw::ActionRow,
    downlink_switching_spinner: gtk::Spinner,
    downlink_notice_row: adw::ActionRow,
    downlink_notice_icon: gtk::Image,
    agc_row: adw::SwitchRow,
    audio_role_section: AudioRoleSettingsSection,
    vad_meter: gtk::DrawingArea,
    vad_level_state: Rc<Cell<f64>>,
    meter_row: adw::ActionRow,
    preview_error_banner: gtk::Box,
    preview_error_label: gtk::Label,
    loopback_server_btn: gtk::Button,
    loopback_disabled_label: gtk::Label,
    loopback_paused_row: gtk::Box,
    loopback_level_bar: gtk::LevelBar,
    loopback_level_label: gtk::Label,
    loopback_gain_scale: gtk::Scale,
    loopback_gain_label: gtk::Label,
    loopback_deafen_label: gtk::Label,
    loopback_telemetry_box: gtk::Box,
    loopback_rtt_val: gtk::Label,
    loopback_jitter_val: gtk::Label,
    loopback_loss_val: gtk::Label,
    loopback_codec_val: gtk::Label,
    voice_ai_section: VoiceAiSettingsSection,
}

#[derive(Clone)]
struct Widgets {
    window: adw::ApplicationWindow,
    toast_banner: ToastBanner,
    sidebar_title: adw::WindowTitle,
    sidebar_stack: gtk::Stack,
    content_title: adw::WindowTitle,
    content_stack: gtk::Stack,
    welcome_sidebar: gtk::Box,
    keyring_notice_banner: gtk::Box,
    keyring_notice_label: gtk::Label,
    saved_identities_heading: gtk::Label,
    saved_identities_box: gtk::Box,
    favourites_box: gtk::Box,
    recent_box: gtk::Box,
    recent_heading: gtk::Label,
    quick_connect_status_box: gtk::Box,
    quick_mode_guest_btn: gtk::ToggleButton,
    quick_mode_account_btn: gtk::ToggleButton,
    quick_username_entry: gtk::Entry,
    quick_password_entry: gtk::PasswordEntry,
    quick_display_name_entry: gtk::Entry,
    quick_remember_check: gtk::CheckButton,
    search_revealer: gtk::Revealer,
    search_entry: gtk::SearchEntry,
    channel_tree_box: gtk::Box,
    dm_section_box: gtk::Box,
    dm_header_toggle: gtk::Button,
    dm_header_chevron: gtk::Image,
    dm_header_title: gtk::Label,
    dm_header_unread_badge: gtk::Label,
    dm_new_button: gtk::MenuButton,
    dm_list_revealer: gtk::Revealer,
    dm_list_box: gtk::Box,
    dm_thread_header: gtk::Box,
    dm_thread_header_avatar: gtk::Box,
    dm_thread_header_name: gtk::Label,
    dm_thread_header_sub: gtk::Label,
    dm_thread_back_btn: gtk::Button,
    dm_privacy_footer: gtk::Box,
    dm_privacy_footer_label: gtk::Label,
    dm_guest_banner_revealer: gtk::Revealer,
    dm_guest_banner_btn: gtk::Button,
    sidebar_identity_icon: gtk::Image,
    sidebar_identity_label: gtk::Label,
    sidebar_sign_in_btn: gtk::Button,
    sidebar_leave_btn: gtk::Button,
    mention_popover_revealer: gtk::Revealer,
    mention_popover_card: gtk::Box,
    mention_list_box: gtk::Box,
    server_url_entry: gtk::Entry,
    identity_entry: gtk::Entry,
    bookmark_name_entry: gtk::Entry,
    messages_box: gtk::Box,
    messages_scroll: gtk::ScrolledWindow,
    sticky_sender_fixed: gtk::Fixed,
    scroll_to_bottom_revealer: gtk::Revealer,
    scroll_to_bottom_btn: gtk::Button,
    scroll_to_bottom_wrap: gtk::Overlay,
    scroll_to_bottom_badge_revealer: gtk::Revealer,
    scroll_to_bottom_badge: gtk::Label,
    typing_revealer: gtk::Revealer,
    typing_container: gtk::Box,
    typing_avatar_box: gtk::Box,
    typing_dots_area: gtk::DrawingArea,
    typing_caption_label: gtk::Label,
    pending_attachments_revealer: gtk::Revealer,
    pending_attachments_box: gtk::Box,
    composer_notice_revealer: gtk::Revealer,
    composer_notice_label: gtk::Label,
    composer_banner_revealer: gtk::Revealer,
    edit_banner: gtk::Box,
    edit_banner_title: gtk::Label,
    edit_banner_preview: gtk::Label,
    edit_banner_cancel_btn: gtk::Button,
    composer_capsule: gtk::Box,
    composer_plus_badge: gtk::Label,
    composer_plus_streams_item: gtk::Button,
    message_entry: gtk::Entry,
    message_send_button: gtk::Button,
    new_channel_entry: gtk::Entry,
    leave_button_revealer: gtk::Revealer,
    leave_button: gtk::Button,
    mute_button: gtk::ToggleButton,
    deafen_button: gtk::ToggleButton,
    disconnect_button: gtk::Button,
    refresh_button: gtk::Button,
    create_channel_menu_button: gtk::Button,
    go_live_menu_button: gtk::Button,
    audio_pill: gtk::Box,
    ptt_button: gtk::Button,
    voice_banner: gtk::Box,
    voice_banner_label: gtk::Label,
    loopback_banner: gtk::Box,
    loopback_banner_title: gtk::Label,
    loopback_banner_subtitle: gtk::Label,
    loopback_banner_rtt: gtk::Label,
    loopback_banner_prefs: gtk::Button,
    loopback_banner_stop: gtk::Button,
    switch_progress_bar: gtk::ProgressBar,
    switch_status_pill: gtk::Box,
    switch_status_spinner: gtk::Spinner,
    switch_status_dot: gtk::Box,
    switch_status_icon: gtk::Image,
    switch_status_label: gtk::Label,
    switch_status_phase_label: gtk::Label,
    switch_status_pct_label: gtk::Label,
    switch_retry_button: gtk::Button,
    switch_dismiss_button: gtk::Button,
}

type SseStopSlot = Arc<Mutex<Option<(u64, u64, Arc<AtomicBool>)>>>;
type ReadCursorTarget = (String, String, u64, u64);
type InspectedMessageSlot = Rc<RefCell<Option<InspectedMessageTarget>>>;
type ReaderPopoverSlot = Rc<RefCell<Option<(gtk::Popover, gtk::Box)>>>;
type AvatarInFlightSlot = Rc<RefCell<HashSet<String>>>;
type MentionStateSlot = Rc<RefCell<MentionAutocompleteState>>;
type ProfilePopoverSlot = Rc<RefCell<Option<gtk::Popover>>>;

#[derive(Debug, Clone, PartialEq, Eq)]
struct InspectedMessageTarget {
    channel_id: String,
    message_id: u64,
    server_message_id: String,
    is_direct: bool,
}

#[derive(Default)]
struct ReadCursorThrottle {
    in_flight: Option<ReadCursorTarget>,
    backoff: HashMap<ReadCursorTarget, (u32, Instant)>,
}

struct ChannelRowHandles {
    unread_lbl: gtk::Label,
    mention_lbl: gtk::Label,
    live_pill: gtk::Box,
    live_lbl: gtk::Label,
    count_lbl: gtk::Label,
    switch_indicator: Option<gtk::Widget>,
    max_users: i32,
}

struct ParticipantRowHandles {
    has_avatar: bool,
    avatar_widget: gtk::Widget,
    state_icon: gtk::Image,
    volume_pill: gtk::Label,
}

struct ChannelTreeWidgetCache {
    key: ChannelTreeSnapshotKey,
    channels: HashMap<String, ChannelRowHandles>,
    participants: HashMap<(String, String), ParticipantRowHandles>,
}

/// Cached leaf widget values for the channel-switch progress bar and status capsule
/// so unchanged ticks skip GTK writes, CSS mutations, and ATK property churn.
#[derive(Debug, Default)]
struct SwitchProgressLeafCache {
    generation: Option<u64>,
    bar_visible: Option<bool>,
    progress_visible: Option<bool>,
    progress_failed_css: Option<bool>,
    pill_visible: Option<bool>,
    pill_failed_css: Option<bool>,
    spinner_visible: Option<bool>,
    spinner_running: Option<bool>,
    dot_visible: Option<bool>,
    icon_visible: Option<bool>,
    label_is_error_css: Option<bool>,
    label_text: Option<String>,
    phase_visible: Option<bool>,
    phase_text: Option<String>,
    pct_visible: Option<bool>,
    pct: Option<u32>,
    fraction: f64,
    retry_visible: Option<bool>,
    dismiss_visible: Option<bool>,
    pill_a11y: Option<String>,
}

struct TimelineRowHandles {
    /// Time separator or system pill mounted directly in `messages_box`.
    leading: Option<gtk::Widget>,
    header: Option<gtk::Widget>,
    group_key: Option<String>,
    header_msg: Option<ChannelMessage>,
    group: Option<gtk::Box>,
    bubble_row: Option<gtk::Widget>,
    media_group: Option<gtk::Widget>,
    reactions_row: Option<gtk::Widget>,
    footer: Option<gtk::Widget>,
}

/// Top inset (px) where the floating sender header pill pins below the top edge
/// of `messages_overlay`, matching the visual breathing room around scrolled pills.
const STICKY_HEADER_TOP_INSET_PX: f64 = 6.0;
const STICKY_SHADOW_MARGIN_X: i32 = 6;
const STICKY_SHADOW_MARGIN_TOP: i32 = 4;
const STICKY_SHADOW_MARGIN_BOTTOM: i32 = 8;
const STICKY_EDGE_MARGIN_PX: i32 = 16 + TAIL_WIDTH - STICKY_SHADOW_MARGIN_X;
const STICKY_FIXED_MARGIN_TOP: i32 = STICKY_HEADER_TOP_INSET_PX as i32 - STICKY_SHADOW_MARGIN_TOP;

#[derive(Default)]
struct StickySenderHeaderState {
    active_group_key: Option<String>,
    rounded_offset_px: Option<i32>,
    slot: Option<gtk::Box>,
    pinned_inline_header: Option<glib::WeakRef<gtk::Widget>>,
}

#[derive(Default)]
struct TimelineWidgetCache {
    keys: Vec<TimelineRenderKey>,
    rows: Vec<TimelineRowHandles>,
}

struct UiContext {
    session: Arc<Mutex<MumboSessionState>>,
    tx: mpsc::Sender<UiUpdate>,
    widgets: Widgets,
    latest_snapshot: RefCell<SessionSnapshot>,
    prefs_widgets: RefCell<Option<PreferencesWidgets>>,
    mixer_widgets: RefCell<Option<MixerWidgets>>,
    stats_widgets: RefCell<Option<ConnectionStatsWidgets>>,
    active_user_audio_popover: RefCell<Option<(String, PerUserAudioMixWidgets)>>,
    live_stage: RefCell<Option<LiveStageWidgets>>,
    go_live_dialog: RefCell<Option<GoLiveDialog>>,
    last_live_fetch_channel: RefCell<Option<String>>,
    last_history_channel: RefCell<Option<String>>,
    last_sse_epoch: Cell<u64>,
    last_sse_scope_gen: Cell<u64>,
    read_cursor_debounce_source: Rc<RefCell<Option<glib::SourceId>>>,
    read_cursor_debounce_gen: Rc<Cell<u64>>,
    read_cursor_debounce_target: Rc<RefCell<Option<ReadCursorTarget>>>,
    read_cursor_throttle: Arc<Mutex<ReadCursorThrottle>>,
    last_history_scope_gen: Cell<u64>,
    last_cursor_refresh_token: RefCell<Option<String>>,
    last_cursor_refresh_channel: RefCell<Option<String>>,
    last_dm_history_token: RefCell<Option<String>>,
    was_joined: Cell<bool>,
    reader_locale: ReaderLocale,
    avatar_cache: Arc<AvatarCache>,
    avatar_in_flight: AvatarInFlightSlot,
    inspected_message: InspectedMessageSlot,
    reader_popover: ReaderPopoverSlot,
    profile_popover: ProfilePopoverSlot,
    profile_popover_is_sticky: Cell<bool>,
    sticky_sender_state: RefCell<StickySenderHeaderState>,
    mention_state: MentionStateSlot,
    syncing_mention_entry: Cell<bool>,
    editing_message: RefCell<Option<ChannelMessage>>,
    replying_message: RefCell<Option<ChannelMessage>>,
    composer_preedit_active: Cell<bool>,
    composer_notice_timer: RefCell<Option<glib::SourceId>>,
    edit_highlight_timer: RefCell<Option<glib::SourceId>>,
    edit_highlight_widget: RefCell<Option<glib::WeakRef<gtk::Widget>>>,
    active_message_context_popover: RefCell<Option<glib::WeakRef<gtk::Popover>>>,
    last_dm_refresh_scope_gen: Cell<u64>,
    last_dm_history_peer: RefCell<Option<String>>,
    last_rendered_dm_peer: RefCell<Option<String>>,
    photo_stack_interaction_lock: Rc<Cell<bool>>,
    active_photo_stack_widgets: RefCell<Vec<glib::WeakRef<gtk::Widget>>>,
    quick_look_bounds: SharedQuickLookBoundsRegistry,
    syncing_audio: RefCell<bool>,
    syncing_mixer: Cell<bool>,
    quitting: Cell<bool>,
    sse_stop: SseStopSlot,
    tray: RefCell<Option<StatusNotifierHost>>,
    last_message_count: Cell<usize>,
    last_rendered_channel_id: RefCell<Option<String>>,
    attachment_cache: Arc<AttachmentCache>,
    texture_cache: SharedTextureCache,
    voice_poll_telemetry: RefCell<Option<VoicePollTelemetry>>,
    ui_coalescer: RefCell<UiCoalescer>,
    pending_snapshot: RefCell<Option<SessionSnapshot>>,
    channel_tree_cache: RefCell<Option<ChannelTreeWidgetCache>>,
    collapsed_channel_ids: RefCell<HashSet<String>>,
    timeline_cache: RefCell<TimelineWidgetCache>,
    timeline_window: RefCell<TimelineWindow>,
    /// Set while `Show earlier messages` waits for layout to restore the scroll anchor.
    showing_earlier: Cell<bool>,
    show_earlier_button: RefCell<Option<gtk::Button>>,
    auto_fold_source: RefCell<Option<glib::SourceId>>,
    jumping_to_bottom: Cell<bool>,
    scroll_to_bottom_visible: Cell<bool>,
    switch_stage: Arc<SwitchStageSignal>,
    switch_ticker_generation: Cell<Option<u64>>,
    switch_progress_timer: RefCell<Option<glib::SourceId>>,
    switch_leaf_cache: RefCell<SwitchProgressLeafCache>,
    deferred_post_join_queue: RefCell<DeferredPostJoinQueue>,
    deferred_post_join_timer: RefCell<Option<glib::SourceId>>,
    last_deferred_channel: RefCell<Option<String>>,
    last_cache_epoch: Cell<u64>,
    last_cache_scope: RefCell<(String, String)>,
    last_cache_channel_id: RefCell<Option<String>>,
    next_pending_id: Cell<u64>,
    last_rendered_msg_sig: RefCell<String>,
    last_rendered_pending_sig: RefCell<String>,
    seen_pending_attachment_ids: RefCell<HashSet<String>>,
    seen_message_ids: RefCell<HashSet<u64>>,
    typing_typers: RefCell<Vec<TypingUpdatedPayload>>,
    last_rendered_typing_sig: RefCell<String>,
    typing_tick_id: RefCell<Option<gtk::TickCallbackId>>,
    typing_phase_start: Cell<Option<i64>>,
    typing_emitter: RefCell<TypingComposerEmitter>,
    typing_heartbeat_source: Rc<RefCell<Option<glib::SourceId>>>,
    typing_expiry_source: Rc<RefCell<Option<glib::SourceId>>>,
    last_composer_typing_target: RefCell<Option<TypingTarget>>,
    search_state: RefCell<SidebarSearchState>,
    search_pull_accum: Cell<f64>,
    search_clock_origin: Instant,
    move_password_tx: mpsc::Sender<MovePasswordPrompt>,
    move_password_rx: RefCell<mpsc::Receiver<MovePasswordPrompt>>,
    #[cfg(debug_assertions)]
    _mcp_bridge: RefCell<Option<mumbo_core::mcp_http::McpHttpBridgeHandle>>,
    static_glass_surfaces: RefCell<Vec<MumboGlassSurface>>,
    prefs_window: RefCell<Option<glib::WeakRef<adw::PreferencesWindow>>>,
    account_auth_window: RefCell<Option<glib::WeakRef<adw::Window>>>,
    sign_out_confirm_window: RefCell<Option<glib::WeakRef<adw::Window>>>,
    bookmark_editor_window: RefCell<Option<glib::WeakRef<adw::Window>>>,
    account_pw_prompt_window: RefCell<Option<glib::WeakRef<adw::Window>>>,
    updater_controller: Rc<UpdaterController>,
    startup_crash_guard: Rc<StartupCrashGuard>,
    stability_timer: RefCell<Option<glib::SourceId>>,
    welcome_sidebar_mapped: Cell<bool>,
    welcome_connect_in_flight: Arc<AtomicBool>,
    welcome_connect_gen: Arc<AtomicU64>,
    server_probe_timer: RefCell<Option<glib::SourceId>>,
    quick_probe_debounce_timer: RefCell<Option<glib::SourceId>>,
    welcome_health_timer: RefCell<Option<glib::SourceId>>,
    welcome_health_loop_gen: Cell<u64>,
    welcome_health_in_flight: Cell<bool>,
    welcome_status_clusters: RefCell<WelcomeStatusClusterHandles>,
    in_channel_health_timer: RefCell<Option<glib::SourceId>>,
    in_channel_health_loop_gen: Cell<u64>,
    in_channel_health_in_flight: Cell<bool>,
    in_channel_health_scope: Cell<(u64, u64)>,
    last_sidebar_subtitle: RefCell<String>,
}

#[derive(Clone)]
struct ServerStatusClusterHandles {
    pill_box: gtk::Box,
    pill_label: gtk::Label,
    status_label: gtk::Label,
    last_signature: Rc<RefCell<String>>,
}

impl ServerStatusClusterHandles {
    fn new(container: &gtk::Box) -> Self {
        while let Some(child) = container.first_child() {
            container.remove(&child);
        }
        let pill_box = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        pill_box.set_valign(gtk::Align::Center);
        pill_box.add_css_class("mumbo-server-users-pill");
        let icon = gtk::Image::from_icon_name("system-users-symbolic");
        icon.set_pixel_size(10);
        pill_box.append(&icon);
        let pill_label = gtk::Label::new(None);
        pill_label.add_css_class("mumbo-server-users-label");
        pill_box.append(&pill_label);
        pill_box.set_visible(false);
        container.append(&pill_box);

        let status_label = gtk::Label::new(None);
        status_label.set_valign(gtk::Align::Center);
        status_label.set_visible(false);
        container.append(&status_label);

        Self {
            pill_box,
            pill_label,
            status_label,
            last_signature: Rc::new(RefCell::new(String::new())),
        }
    }

    fn update(
        &self,
        probe: Option<&ServerProbeSnapshot>,
        fallback_ping_ms: Option<u64>,
        offline_label: &str,
        now_ms: u64,
    ) {
        let (pill_visible, pill_text, pill_full, pill_a11y) = match probe {
            Some(p) if !p.failed => match p.user_count_label() {
                Some((text, is_full)) => (
                    true,
                    text,
                    is_full,
                    p.user_count_accessibility_label().unwrap_or_default(),
                ),
                None => (false, String::new(), false, String::new()),
            },
            _ => (false, String::new(), false, String::new()),
        };

        let (status_visible, status_is_offline, status_text, status_class, status_tooltip) =
            if let Some(p) = probe {
                if p.failed {
                    let tip = if p.is_rate_limited_at(now_ms) {
                        "Rate limited — backing off"
                    } else {
                        "Server unreachable"
                    };
                    (true, true, offline_label.to_string(), "", tip)
                } else if let Some(ms) = p.rtt_ms {
                    (true, false, format!("{ms} ms"), ping_quality_class(ms), "")
                } else {
                    (false, false, String::new(), "", "")
                }
            } else if let Some(ms) = fallback_ping_ms {
                (true, false, format!("{ms} ms"), ping_quality_class(ms), "")
            } else {
                (false, false, String::new(), "", "")
            };

        let sig = format!(
            "{pill_visible}|{pill_text}|{pill_full}|{pill_a11y}|{status_visible}|{status_is_offline}|{status_text}|{status_class}|{status_tooltip}"
        );
        if self.last_signature.borrow().as_str() == sig {
            return;
        }
        *self.last_signature.borrow_mut() = sig;

        self.pill_box.set_visible(pill_visible);
        if pill_visible {
            self.pill_label.set_text(&pill_text);
            if pill_full {
                self.pill_box.add_css_class("mumbo-server-users-full");
            } else {
                self.pill_box.remove_css_class("mumbo-server-users-full");
            }
            if pill_a11y.is_empty() {
                self.pill_box.set_tooltip_text(None);
            } else {
                self.pill_box
                    .update_property(&[gtk::accessible::Property::Label(&pill_a11y)]);
                self.pill_box.set_tooltip_text(Some(&pill_a11y));
            }
        }

        self.status_label.set_visible(status_visible);
        if status_visible {
            self.status_label.set_text(&status_text);
            self.status_label.remove_css_class("ping-good");
            self.status_label.remove_css_class("ping-medium");
            self.status_label.remove_css_class("ping-bad");
            self.status_label.remove_css_class("mumbo-server-rtt");
            self.status_label.remove_css_class("mumbo-server-offline");
            if status_is_offline {
                self.status_label.add_css_class("mumbo-server-offline");
                self.status_label.set_tooltip_text(Some(status_tooltip));
            } else {
                self.status_label.add_css_class(status_class);
                self.status_label.add_css_class("mumbo-server-rtt");
                self.status_label.set_tooltip_text(None);
            }
        }
    }
}

struct WelcomeStatusClusterHandles {
    bookmarks: Vec<(String, ServerStatusClusterHandles)>,
    recents: Vec<(String, ServerStatusClusterHandles)>,
    quick_connect: ServerStatusClusterHandles,
}

#[derive(Clone, Copy)]
enum ScrollEdgeOrientation {
    Vertical,
    Horizontal,
}

/// Wraps a `gtk::ScrolledWindow` in a `gtk::Overlay` with soft GSK scroll-edge
/// fade masks (`#549` parity, bounded `gsk::BlurNode` via [`MumboScrollEdgeWidget`]
/// when hardware-accelerated and animations are enabled) ramping smoothly to
/// strictly `0.0` at exact edges and hidden when empty / non-scrollable.
fn wrap_with_scroll_edge_fade(
    scroller: &gtk::ScrolledWindow,
    orientation: ScrollEdgeOrientation,
    has_content: Rc<dyn Fn() -> bool>,
) -> gtk::Overlay {
    let overlay = gtk::Overlay::new();
    match orientation {
        ScrollEdgeOrientation::Vertical => overlay.set_vexpand(true),
        ScrollEdgeOrientation::Horizontal => overlay.set_hexpand(true),
    }
    overlay.set_child(Some(scroller));

    let band = match orientation {
        ScrollEdgeOrientation::Vertical => SCROLL_EDGE_FADE_BAND_PX,
        ScrollEdgeOrientation::Horizontal => SCROLL_EDGE_HORIZONTAL_FADE_BAND_PX,
    };

    let make_edge = |is_start: bool| {
        let sc_weak = scroller.downgrade();
        let content_fn = Rc::clone(&has_content);
        let axis = match orientation {
            ScrollEdgeOrientation::Vertical => GlassScrollEdgeAxis::Vertical,
            ScrollEdgeOrientation::Horizontal => GlassScrollEdgeAxis::Horizontal,
        };
        MumboScrollEdgeWidget::new(
            axis,
            is_start,
            band as i32,
            Rc::new(move || {
                if !content_fn() {
                    return 0.0;
                }
                let Some(sc) = sc_weak.upgrade() else {
                    return 0.0;
                };
                let adj = match orientation {
                    ScrollEdgeOrientation::Vertical => sc.vadjustment(),
                    ScrollEdgeOrientation::Horizontal => sc.hadjustment(),
                };
                let opacities = compute_scroll_edge_fade(
                    adj.value(),
                    adj.lower(),
                    adj.upper(),
                    adj.page_size(),
                    band,
                    true,
                );
                if is_start {
                    opacities.start
                } else {
                    opacities.end
                }
            }),
        )
    };

    let start_edge = make_edge(true);
    let end_edge = make_edge(false);
    overlay.add_overlay(&start_edge);
    overlay.add_overlay(&end_edge);

    let adj = match orientation {
        ScrollEdgeOrientation::Vertical => scroller.vadjustment(),
        ScrollEdgeOrientation::Horizontal => scroller.hadjustment(),
    };
    let s1 = start_edge.downgrade();
    let e1 = end_edge.downgrade();
    let queue_pair = move || {
        if let Some(a) = s1.upgrade() {
            a.queue_draw();
        }
        if let Some(a) = e1.upgrade() {
            a.queue_draw();
        }
    };
    let qp2 = queue_pair.clone();
    adj.connect_value_changed(move |_| queue_pair());
    adj.connect_changed(move |_| qp2());

    overlay
}

fn has_active_bubble_text_selection(messages_box: &gtk::Box) -> bool {
    let mut stack = vec![messages_box.clone().upcast::<gtk::Widget>()];
    while let Some(node) = stack.pop() {
        if let Some(lbl) = node.downcast_ref::<gtk::Label>() {
            if lbl.is_selectable() && lbl.selection_bounds().is_some() {
                return true;
            }
        }
        let mut child = node.first_child();
        while let Some(c) = child {
            let next = c.next_sibling();
            stack.push(c);
            child = next;
        }
    }
    false
}

/// Builds and presents the primary Mumbo GTK4 / libadwaita window with
/// NeoMumble Apple-reference styling and optional StatusNotifierItem tray.
pub fn build_main_window(app: &adw::Application) {
    let guard = Rc::new(StartupCrashGuard::default_xdg());
    build_main_window_with_startup_guard(app, guard, StartupCrashGuardSnapshot::default());
}

/// Builds and presents the primary window wired to an active [`StartupCrashGuard`],
/// presenting Safe Mode recovery when crash-loop detection triggered on startup.
pub fn build_main_window_with_startup_guard(
    app: &adw::Application,
    startup_crash_guard: Rc<StartupCrashGuard>,
    launch_snapshot: StartupCrashGuardSnapshot,
) {
    ensure_linux_pre_adm_audio_role_env_once(AudioRole::NonDuckingMedia);
    install_css_provider();

    let mut initial_session = MumboSessionState::new(default_voice_transport());
    initial_session.set_bookmarks_path(Some(bookmarks_storage_path()));
    let _ = initial_session.load_bookmarks_from_disk();
    initial_session.set_audio_preferences_path(Some(audio_preferences_storage_path()));
    let _ = initial_session.load_audio_preferences_from_disk();
    let initial_snapshot = initial_session.snapshot();
    let default_bookmark = initial_session
        .bookmarks()
        .first()
        .cloned()
        .unwrap_or_else(ServerBookmark::default_local);
    let session = Arc::new(Mutex::new(initial_session));
    let (tx, rx) = mpsc::channel::<UiUpdate>();
    let (move_password_tx, move_password_rx) = mpsc::channel::<MovePasswordPrompt>();

    #[cfg(debug_assertions)]
    let mcp_bridge = spawn_debug_mcp_bridge();

    // Sidebar header (decluttered — action controls live in content titlebar).
    let sidebar_title = adw::WindowTitle::new("Mumbo", "Disconnected");
    let sidebar_header = adw::HeaderBar::new();
    sidebar_header.set_title_widget(Some(&sidebar_title));

    // Disconnected sidebar: Welcome + Favourite Servers + Connect form + Recent.
    let welcome_heading = gtk::Label::new(Some("Join a Server"));
    welcome_heading.add_css_class("title-3");
    let welcome_sub = gtk::Label::new(Some("Choose a favourite server or connect directly"));
    welcome_sub.add_css_class("dim-label");
    welcome_sub.add_css_class("caption");
    welcome_sub.set_wrap(true);
    welcome_sub.set_justify(gtk::Justification::Center);

    let fav_heading = gtk::Label::new(Some("Favourite Servers"));
    fav_heading.add_css_class("heading");
    fav_heading.set_hexpand(true);
    fav_heading.set_xalign(0.0);

    let welcome_refresh_button = gtk::Button::from_icon_name("view-refresh-symbolic");
    welcome_refresh_button.add_css_class("flat");
    welcome_refresh_button.add_css_class("circular");
    welcome_refresh_button.set_valign(gtk::Align::Center);
    welcome_refresh_button.set_tooltip_text(Some("Refresh server status"));
    welcome_refresh_button
        .update_property(&[gtk::accessible::Property::Label("Refresh server status")]);

    let fav_header_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    fav_header_row.append(&fav_heading);
    fav_header_row.append(&welcome_refresh_button);

    let favourites_box = gtk::Box::new(gtk::Orientation::Vertical, 4);

    let quick_connect_label = gtk::Label::new(Some("Quick Connect"));
    quick_connect_label.add_css_class("caption");
    quick_connect_label.add_css_class("dim-label");
    quick_connect_label.set_hexpand(true);
    quick_connect_label.set_xalign(0.0);

    let quick_connect_status_box = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    quick_connect_status_box.set_valign(gtk::Align::Center);

    let quick_connect_header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    quick_connect_header.append(&quick_connect_label);
    quick_connect_header.append(&quick_connect_status_box);

    let keyring_notice_icon = gtk::Image::from_icon_name("dialog-information-symbolic");
    keyring_notice_icon.set_pixel_size(14);
    let keyring_notice_label = gtk::Label::new(None);
    keyring_notice_label.set_wrap(true);
    keyring_notice_label.set_xalign(0.0);
    keyring_notice_label.set_hexpand(true);
    let keyring_notice_banner = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    keyring_notice_banner.add_css_class("mumbo-auth-notice");
    keyring_notice_banner.append(&keyring_notice_icon);
    keyring_notice_banner.append(&keyring_notice_label);
    keyring_notice_banner.set_visible(false);

    let saved_identities_heading = gtk::Label::new(Some("Saved Accounts"));
    saved_identities_heading.add_css_class("heading");
    saved_identities_heading.set_xalign(0.0);
    saved_identities_heading.set_visible(false);
    let saved_identities_box = gtk::Box::new(gtk::Orientation::Vertical, 4);
    saved_identities_box.set_visible(false);

    let bookmark_name_entry = gtk::Entry::new();
    bookmark_name_entry.set_placeholder_text(Some("Server label (optional)"));
    let server_url_entry = gtk::Entry::new();
    server_url_entry.set_placeholder_text(Some("http://127.0.0.1:8080"));
    server_url_entry.set_text(&default_bookmark.base_url);

    let quick_mode_bar = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    quick_mode_bar.add_css_class("linked");
    quick_mode_bar.set_homogeneous(true);
    quick_mode_bar.update_property(&[gtk::accessible::Property::Label("Connection Mode")]);
    let quick_mode_guest_btn = gtk::ToggleButton::with_label("Guest");
    let quick_mode_account_btn = gtk::ToggleButton::with_label("Account");
    quick_mode_account_btn.set_group(Some(&quick_mode_guest_btn));
    quick_mode_guest_btn.set_active(true);
    quick_mode_bar.append(&quick_mode_guest_btn);
    quick_mode_bar.append(&quick_mode_account_btn);

    let identity_entry = gtk::Entry::new();
    identity_entry.set_placeholder_text(Some("Identity (e.g. alice)"));
    identity_entry.set_text(&default_bookmark.identity);

    let quick_username_entry = gtk::Entry::new();
    quick_username_entry.set_placeholder_text(Some("Username"));
    quick_username_entry.update_property(&[gtk::accessible::Property::Label("Username")]);
    quick_username_entry.set_visible(false);
    let quick_password_entry = gtk::PasswordEntry::new();
    quick_password_entry.set_show_peek_icon(true);
    quick_password_entry.set_placeholder_text(Some("Password"));
    quick_password_entry.update_property(&[gtk::accessible::Property::Label("Password")]);
    quick_password_entry.set_visible(false);
    let quick_display_name_entry = gtk::Entry::new();
    quick_display_name_entry.set_placeholder_text(Some("Display Name (Optional)"));
    quick_display_name_entry
        .update_property(&[gtk::accessible::Property::Label("Display Name (Optional)")]);
    quick_display_name_entry.set_visible(false);
    let quick_remember_check = gtk::CheckButton::with_label("Remember account & password");
    quick_remember_check.set_active(false);
    quick_remember_check.set_visible(false);

    let save_bookmark_button = gtk::Button::with_label("Save");
    let connect_button = gtk::Button::with_label("Connect");
    connect_button.add_css_class("suggested-action");
    connect_button.set_hexpand(true);

    let connect_btn_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    connect_btn_row.append(&save_bookmark_button);
    connect_btn_row.append(&connect_button);

    let connect_card = gtk::Box::new(gtk::Orientation::Vertical, 8);
    connect_card.add_css_class("mumbo-glass-card");
    connect_card.append(&quick_connect_header);
    connect_card.append(&bookmark_name_entry);
    connect_card.append(&server_url_entry);
    connect_card.append(&quick_mode_bar);
    connect_card.append(&identity_entry);
    connect_card.append(&quick_username_entry);
    connect_card.append(&quick_password_entry);
    connect_card.append(&quick_display_name_entry);
    connect_card.append(&quick_remember_check);
    connect_card.append(&connect_btn_row);
    let connect_card_glass = MumboGlassSurface::new(
        &connect_card,
        CONNECT_CARD_CORNER_RADIUS,
        TIER1_BLUR_RADIUS_PX,
    );

    let recent_heading = gtk::Label::new(Some("Recent Connections"));
    recent_heading.add_css_class("heading");
    recent_heading.set_xalign(0.0);
    recent_heading.set_visible(false);
    let recent_box = gtk::Box::new(gtk::Orientation::Vertical, 4);

    let welcome_sidebar = gtk::Box::new(gtk::Orientation::Vertical, 12);
    welcome_sidebar.set_margin_start(14);
    welcome_sidebar.set_margin_end(14);
    welcome_sidebar.set_margin_top(14);
    welcome_sidebar.set_margin_bottom(14);
    welcome_sidebar.append(&welcome_heading);
    welcome_sidebar.append(&welcome_sub);
    welcome_sidebar.append(&keyring_notice_banner);
    welcome_sidebar.append(&saved_identities_heading);
    welcome_sidebar.append(&saved_identities_box);
    welcome_sidebar.append(&fav_header_row);
    welcome_sidebar.append(&favourites_box);
    welcome_sidebar.append(&connect_card_glass);
    welcome_sidebar.append(&recent_heading);
    welcome_sidebar.append(&recent_box);

    let welcome_scroll = gtk::ScrolledWindow::new();
    welcome_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    welcome_scroll.set_vexpand(true);
    welcome_scroll.set_child(Some(&welcome_sidebar));
    let welcome_fade = wrap_with_scroll_edge_fade(
        &welcome_scroll,
        ScrollEdgeOrientation::Vertical,
        Rc::new(|| true),
    );

    // Connected sidebar: hidden-by-default pull-to-reveal / Ctrl+F capsule search + channel tree.
    let search_entry = gtk::SearchEntry::new();
    search_entry.set_placeholder_text(Some("Filter channels or users"));
    search_entry.add_css_class("mumbo-search-capsule");
    search_entry.update_property(&[gtk::accessible::Property::Label("Filter channels or users")]);
    search_entry.set_margin_start(10);
    search_entry.set_margin_end(10);
    search_entry.set_margin_top(8);
    search_entry.set_margin_bottom(6);

    let search_revealer = gtk::Revealer::new();
    search_revealer.add_css_class("mumbo-sidebar-search-revealer");
    search_revealer.set_transition_type(gtk::RevealerTransitionType::SlideDown);
    search_revealer.set_transition_duration(if animations_enabled() { 180 } else { 0 });
    search_revealer.set_reveal_child(false);
    search_revealer.set_child(Some(&search_entry));

    let channel_tree_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    channel_tree_box.set_margin_start(6);
    channel_tree_box.set_margin_end(6);
    channel_tree_box.set_margin_bottom(6);

    // Collapsible sidebar Direct Messages inbox section — Apple #572 benchmark.
    let dm_header_chevron = gtk::Image::from_icon_name("pan-end-symbolic");
    dm_header_chevron.set_pixel_size(12);
    dm_header_chevron.add_css_class("mumbo-disclosure-chevron");
    dm_header_chevron.add_css_class("mumbo-disclosure-expanded");
    let dm_header_title = gtk::Label::new(Some("DIRECT MESSAGES"));
    dm_header_title.add_css_class("mumbo-dm-section-title");
    dm_header_title.set_xalign(0.0);
    dm_header_title.set_hexpand(true);
    let dm_header_unread_badge = gtk::Label::new(None);
    dm_header_unread_badge.add_css_class("mumbo-dm-unread-badge");
    dm_header_unread_badge.set_size_request(DM_BADGE_MIN_WIDTH, DM_BADGE_HEIGHT);
    dm_header_unread_badge.set_valign(gtk::Align::Center);
    dm_header_unread_badge.set_visible(false);

    let dm_toggle_content = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    dm_toggle_content.set_hexpand(true);
    dm_toggle_content.append(&dm_header_chevron);
    dm_toggle_content.append(&dm_header_title);
    dm_toggle_content.append(&dm_header_unread_badge);

    let dm_header_toggle = gtk::Button::new();
    dm_header_toggle.add_css_class("flat");
    dm_header_toggle.set_hexpand(true);
    dm_header_toggle.set_child(Some(&dm_toggle_content));

    let dm_new_button = gtk::MenuButton::new();
    dm_new_button.set_icon_name("list-add-symbolic");
    dm_new_button.add_css_class("flat");
    dm_new_button.set_tooltip_text(Some("New Direct Message"));
    dm_new_button.update_property(&[gtk::accessible::Property::Label("New Direct Message")]);
    dm_new_button.set_valign(gtk::Align::Center);

    let dm_header_row = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    dm_header_row.add_css_class("mumbo-dm-section-header");
    dm_header_row.set_size_request(-1, DM_SECTION_HEADER_HEIGHT);
    dm_header_row.append(&dm_header_toggle);
    dm_header_row.append(&dm_new_button);

    let dm_list_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    dm_list_box.set_margin_top(2);

    let dm_list_revealer = gtk::Revealer::new();
    dm_list_revealer.set_transition_type(gtk::RevealerTransitionType::SlideDown);
    dm_list_revealer.set_transition_duration(effective_motion_duration_ms(
        MOTION_STATE_CROSSFADE_MS,
        animations_enabled(),
    ));
    dm_list_revealer.set_reveal_child(true);
    dm_list_revealer.set_child(Some(&dm_list_box));
    dm_list_revealer.connect_child_revealed_notify(|r| {
        if !r.reveals_child() && !r.is_child_revealed() {
            r.set_visible(false);
        }
    });

    let dm_section_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    dm_section_box.set_margin_start(6);
    dm_section_box.set_margin_end(6);
    dm_section_box.set_margin_top(8);
    dm_section_box.set_margin_bottom(8);
    dm_section_box.append(&dm_header_row);
    dm_section_box.append(&dm_list_revealer);

    let sidebar_tree_container = gtk::Box::new(gtk::Orientation::Vertical, 0);
    sidebar_tree_container.append(&channel_tree_box);
    sidebar_tree_container.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    sidebar_tree_container.append(&dm_section_box);

    let channel_scroll = gtk::ScrolledWindow::new();
    channel_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::External);
    channel_scroll.set_vexpand(true);
    channel_scroll.set_child(Some(&sidebar_tree_container));
    let channel_tree_fade_ref = channel_tree_box.downgrade();
    let dm_list_fade_ref = dm_list_box.downgrade();
    let channel_fade = wrap_with_scroll_edge_fade(
        &channel_scroll,
        ScrollEdgeOrientation::Vertical,
        Rc::new(move || {
            channel_tree_fade_ref
                .upgrade()
                .is_some_and(|b| b.first_child().is_some())
                || dm_list_fade_ref
                    .upgrade()
                    .is_some_and(|b| b.first_child().is_some())
        }),
    );

    let new_channel_entry = gtk::Entry::new();
    new_channel_entry.set_placeholder_text(Some("New child channel…"));
    new_channel_entry.set_hexpand(true);
    let create_button = gtk::Button::from_icon_name("list-add-symbolic");
    create_button.set_tooltip_text(Some("Create child channel"));

    let create_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    create_row.set_margin_start(10);
    create_row.set_margin_end(10);
    create_row.set_margin_top(6);
    create_row.set_margin_bottom(4);
    create_row.append(&new_channel_entry);
    create_row.append(&create_button);

    let ptt_button = gtk::Button::with_label("Hold to Talk (Ctrl+Space)");
    ptt_button.add_css_class("mumbo-ptt-btn");
    ptt_button.set_margin_start(10);
    ptt_button.set_margin_end(10);
    ptt_button.set_margin_top(2);
    ptt_button.set_margin_bottom(8);
    ptt_button.set_visible(false);

    let sidebar_identity_icon = gtk::Image::from_icon_name("avatar-default-symbolic");
    sidebar_identity_icon.set_pixel_size(14);
    sidebar_identity_icon.set_valign(gtk::Align::Center);
    let sidebar_identity_label = gtk::Label::new(Some("Guest"));
    sidebar_identity_label.add_css_class("mumbo-sidebar-identity-label");
    sidebar_identity_label.set_xalign(0.0);
    sidebar_identity_label.set_hexpand(true);
    sidebar_identity_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
    let sidebar_sign_in_btn = gtk::Button::with_label("Sign In");
    sidebar_sign_in_btn.add_css_class("suggested-action");
    sidebar_sign_in_btn.add_css_class("mumbo-sidebar-signin-btn");
    sidebar_sign_in_btn.set_valign(gtk::Align::Center);
    sidebar_sign_in_btn.update_property(&[gtk::accessible::Property::Label("Sign In")]);
    sidebar_sign_in_btn.set_visible(false);
    let sidebar_leave_btn = gtk::Button::from_icon_name("system-log-out-symbolic");
    sidebar_leave_btn.add_css_class("flat");
    sidebar_leave_btn.add_css_class("mumbo-sidebar-leave-btn");
    sidebar_leave_btn.set_valign(gtk::Align::Center);
    sidebar_leave_btn.set_tooltip_text(Some("Disconnect from Server"));
    sidebar_leave_btn.update_property(&[gtk::accessible::Property::Label("Leave Server")]);
    sidebar_leave_btn.set_visible(false);
    let sidebar_identity_footer = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    sidebar_identity_footer.add_css_class("mumbo-sidebar-identity-footer");
    sidebar_identity_footer.append(&sidebar_identity_icon);
    sidebar_identity_footer.append(&sidebar_identity_label);
    sidebar_identity_footer.append(&sidebar_sign_in_btn);
    sidebar_identity_footer.append(&sidebar_leave_btn);

    let connected_sidebar = gtk::Box::new(gtk::Orientation::Vertical, 0);
    connected_sidebar.append(&search_revealer);
    connected_sidebar.append(&channel_fade);
    connected_sidebar.append(&create_row);
    connected_sidebar.append(&ptt_button);
    connected_sidebar.append(&sidebar_identity_footer);

    let sidebar_stack = gtk::Stack::new();
    sidebar_stack.add_named(&welcome_fade, Some("welcome"));
    sidebar_stack.add_named(&connected_sidebar, Some("channels"));
    sidebar_stack.set_visible_child_name("welcome");

    let sidebar_toolbar = adw::ToolbarView::new();
    sidebar_toolbar.add_css_class("mumbo-sidebar");
    sidebar_toolbar.set_size_request(240, -1);
    sidebar_toolbar.add_top_bar(&sidebar_header);
    sidebar_toolbar.set_content(Some(&sidebar_stack));

    let sidebar_page = adw::NavigationPage::builder()
        .title("Channels")
        .child(&sidebar_toolbar)
        .build();

    // Minimal 3-button titlebar + single overflow menu (`...`) matching Apple #472/#474:
    // [Mute] [Deafen] [Leave*] [...]
    let content_title = adw::WindowTitle::new("Mumbo", "Welcome");
    let content_header = adw::HeaderBar::new();
    content_header.set_title_widget(Some(&content_title));

    let mixer_menu_button = make_overflow_menu_button("Audio Mixer…", false);
    let go_live_menu_button = make_overflow_menu_button("Go Live…", false);
    go_live_menu_button.set_sensitive(false);
    let preferences_menu_button = make_overflow_menu_button("Preferences…", false);
    preferences_menu_button.set_tooltip_text(Some("Preferences (Ctrl+,)"));
    let reader_locale = ReaderLocale::detect_system();
    let about_menu_button = make_overflow_menu_button(about_menu_label(reader_locale), false);
    let server_info_button = make_overflow_menu_button("Connection Stats & Server Info", false);
    let create_channel_menu_button = make_overflow_menu_button("Create Channel", false);
    create_channel_menu_button.set_sensitive(false);
    let refresh_button = make_overflow_menu_button("Refresh Channels", false);
    refresh_button.set_sensitive(false);
    let disconnect_button = make_overflow_menu_button("Disconnect from Server", true);
    disconnect_button.set_sensitive(false);

    let more_menu_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    more_menu_box.add_css_class("mumbo-liquid-glass-popover");
    more_menu_box.set_margin_start(6);
    more_menu_box.set_margin_end(6);
    more_menu_box.set_margin_top(6);
    more_menu_box.set_margin_bottom(6);
    more_menu_box.append(&mixer_menu_button);
    more_menu_box.append(&go_live_menu_button);
    more_menu_box.append(&preferences_menu_button);
    more_menu_box.append(&about_menu_button);
    more_menu_box.append(&server_info_button);
    more_menu_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    more_menu_box.append(&create_channel_menu_button);
    more_menu_box.append(&refresh_button);
    more_menu_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    more_menu_box.append(&disconnect_button);
    let more_popover_glass =
        MumboGlassSurface::new(&more_menu_box, POPOVER_CORNER_RADIUS, TIER2_BLUR_RADIUS_PX);
    let more_popover = gtk::Popover::new();
    more_popover.set_child(Some(&more_popover_glass));
    let more_button = gtk::MenuButton::new();
    more_button.set_icon_name("view-more-symbolic");
    more_button.set_tooltip_text(Some("More Actions"));
    more_button.set_popover(Some(&more_popover));
    content_header.pack_end(&more_button);

    let loopback_banner = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    loopback_banner.add_css_class("accent");
    loopback_banner.set_margin_start(14);
    loopback_banner.set_margin_end(14);
    loopback_banner.set_margin_top(6);
    loopback_banner.set_margin_bottom(6);
    let banner_labels = gtk::Box::new(gtk::Orientation::Vertical, 1);
    banner_labels.set_hexpand(true);
    let loopback_banner_title = gtk::Label::new(Some("Local Audio Loopback Active"));
    loopback_banner_title.add_css_class("heading");
    loopback_banner_title.set_xalign(0.0);
    let loopback_banner_subtitle =
        gtk::Label::new(Some("Not transmitting to channel · Local device monitor"));
    loopback_banner_subtitle.add_css_class("caption");
    loopback_banner_subtitle.set_xalign(0.0);
    banner_labels.append(&loopback_banner_title);
    banner_labels.append(&loopback_banner_subtitle);
    let loopback_banner_rtt = gtk::Label::new(Some("— ms RTT"));
    loopback_banner_rtt.add_css_class("caption");
    loopback_banner_rtt.add_css_class("numeric");
    loopback_banner_rtt.set_visible(false);
    let loopback_banner_prefs = gtk::Button::with_label("Preferences");
    loopback_banner_prefs.add_css_class("pill");
    let loopback_banner_stop = gtk::Button::with_label("Stop");
    loopback_banner_stop.add_css_class("pill");
    loopback_banner.append(&banner_labels);
    loopback_banner.append(&loopback_banner_rtt);
    loopback_banner.append(&loopback_banner_prefs);
    loopback_banner.append(&loopback_banner_stop);
    loopback_banner.set_visible(false);

    let deafen_button = gtk::ToggleButton::new();
    deafen_button.set_icon_name("audio-speakers-symbolic");
    deafen_button.set_tooltip_text(Some("Deafen (Ctrl+Shift+D)"));
    deafen_button.add_css_class("flat");
    deafen_button.add_css_class("mumbo-audio-btn");

    let mute_button = gtk::ToggleButton::new();
    mute_button.set_icon_name("audio-input-microphone-symbolic");
    mute_button.set_tooltip_text(Some("Mute (Ctrl+Shift+M)"));
    mute_button.add_css_class("flat");
    mute_button.add_css_class("mumbo-audio-btn");

    let leave_button = gtk::Button::from_icon_name("call-stop-symbolic");
    leave_button.set_tooltip_text(Some("Leave Voice"));
    leave_button.update_property(&[gtk::accessible::Property::Label("Leave Voice")]);
    leave_button.add_css_class("flat");
    leave_button.add_css_class("mumbo-leave-icon-btn");
    leave_button.set_sensitive(false);

    let leave_button_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(
        &leave_button_revealer,
        gtk::RevealerTransitionType::SlideLeft,
    );
    leave_button_revealer.set_child(Some(&leave_button));

    let audio_pill = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    audio_pill.add_css_class("mumbo-audio-pill");
    audio_pill.append(&deafen_button);
    audio_pill.append(&mute_button);
    audio_pill.append(&leave_button_revealer);
    audio_pill.set_visible(true);
    let audio_pill_glass =
        MumboGlassSurface::new(&audio_pill, AUDIO_PILL_CORNER_RADIUS, TIER1_BLUR_RADIUS_PX);
    content_header.pack_end(&audio_pill_glass);

    // Content: Empty welcome card matching macos-welcome-dark/light.png.
    let empty_page = adw::StatusPage::builder()
        .icon_name("network-server-symbolic")
        .title("No Server Connected")
        .description("Select a server from the sidebar to start chatting.")
        .build();

    // Content: Transient switch status bar + grouped messages + iMessage v2 composer.
    // Channel header bar above chat removed per docs/ui-reference/imessage-chat-v2/README.md.

    // Channel switch transition hairline progress bar + status capsule
    // replicating docs/ui-reference/channel-switch-transition/README.md.
    let switch_progress_bar = gtk::ProgressBar::new();
    switch_progress_bar.add_css_class("mumbo-switch-progress");
    switch_progress_bar.set_hexpand(true);
    switch_progress_bar.set_valign(gtk::Align::Start);
    switch_progress_bar.set_fraction(0.0);
    switch_progress_bar.set_visible(false);
    switch_progress_bar
        .update_property(&[gtk::accessible::Property::Label("Channel switch progress")]);

    let switch_status_spinner = gtk::Spinner::new();
    switch_status_spinner.set_size_request(13, 13);
    switch_status_spinner.set_valign(gtk::Align::Center);
    switch_status_spinner.set_visible(false);

    let switch_status_dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    switch_status_dot.add_css_class("mumbo-switch-dot");
    switch_status_dot.set_size_request(8, 8);
    switch_status_dot.set_valign(gtk::Align::Center);
    switch_status_dot.set_visible(false);

    let switch_status_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
    switch_status_icon.set_pixel_size(13);
    switch_status_icon.add_css_class("mumbo-switch-pill-warn-icon");
    switch_status_icon.set_valign(gtk::Align::Center);
    switch_status_icon.set_visible(false);

    let switch_status_label = gtk::Label::new(None);
    switch_status_label.add_css_class("mumbo-switch-pill-name");
    switch_status_label.set_xalign(0.0);
    switch_status_label.set_ellipsize(gtk::pango::EllipsizeMode::End);

    let switch_status_phase_label = gtk::Label::new(None);
    switch_status_phase_label.add_css_class("mumbo-switch-pill-phase");
    switch_status_phase_label.set_xalign(0.0);

    let switch_status_pct_label = gtk::Label::new(None);
    switch_status_pct_label.add_css_class("mumbo-switch-pill-pct");
    switch_status_pct_label.set_xalign(0.0);

    let switch_retry_button = gtk::Button::with_label("Retry");
    switch_retry_button.add_css_class("mumbo-switch-retry-btn");
    switch_retry_button.set_tooltip_text(Some("Retry switching channel"));
    switch_retry_button
        .update_property(&[gtk::accessible::Property::Label("Retry switching channel")]);
    switch_retry_button.set_visible(false);

    let switch_dismiss_button = gtk::Button::from_icon_name("window-close-symbolic");
    switch_dismiss_button.add_css_class("flat");
    switch_dismiss_button.add_css_class("mumbo-switch-dismiss-btn");
    switch_dismiss_button.set_tooltip_text(Some("Dismiss channel switch error"));
    switch_dismiss_button.update_property(&[gtk::accessible::Property::Label(
        "Dismiss channel switch error",
    )]);
    switch_dismiss_button.set_visible(false);

    let switch_status_pill = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    switch_status_pill.add_css_class("mumbo-switch-pill");
    switch_status_pill.set_halign(gtk::Align::Start);
    switch_status_pill.set_valign(gtk::Align::Center);
    switch_status_pill.append(&switch_status_spinner);
    switch_status_pill.append(&switch_status_dot);
    switch_status_pill.append(&switch_status_icon);
    switch_status_pill.append(&switch_status_label);
    switch_status_pill.append(&switch_status_phase_label);
    switch_status_pill.append(&switch_status_pct_label);
    switch_status_pill.append(&switch_retry_button);
    switch_status_pill.append(&switch_dismiss_button);
    switch_status_pill.set_visible(false);

    // Compact transient channel-switch status capsule shown above messages only
    // while switching or on error (`channel_strip` removed per iMessage v2 benchmark).
    let switch_status_bar = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    switch_status_bar.set_margin_start(16);
    switch_status_bar.set_margin_end(16);
    switch_status_bar.set_margin_top(6);
    switch_status_bar.set_margin_bottom(2);
    switch_status_bar.append(&switch_status_pill);
    switch_status_bar.set_visible(false);

    let messages_box = gtk::Box::new(gtk::Orientation::Vertical, 12);
    messages_box.set_margin_start(16);
    messages_box.set_margin_end(16);
    messages_box.set_margin_top(12);
    messages_box.set_margin_bottom(12);

    let messages_scroll = gtk::ScrolledWindow::new();
    messages_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    messages_scroll.set_vexpand(true);
    messages_scroll.set_child(Some(&messages_box));
    let messages_box_fade_ref = messages_box.downgrade();
    let messages_fade = wrap_with_scroll_edge_fade(
        &messages_scroll,
        ScrollEdgeOrientation::Vertical,
        Rc::new(move || {
            messages_box_fade_ref
                .upgrade()
                .is_some_and(|b| b.first_child().is_some())
        }),
    );

    let scroll_to_bottom_btn = gtk::Button::from_icon_name("go-down-symbolic");
    scroll_to_bottom_btn.add_css_class("flat");
    scroll_to_bottom_btn.add_css_class("mumbo-scroll-bottom-btn");
    scroll_to_bottom_btn
        .set_size_request(SCROLL_TO_BOTTOM_BUTTON_SIZE, SCROLL_TO_BOTTOM_BUTTON_SIZE);
    scroll_to_bottom_btn.set_margin_top(4);
    scroll_to_bottom_btn.set_margin_start(4);
    scroll_to_bottom_btn.set_margin_end(4);
    scroll_to_bottom_btn.set_tooltip_text(Some("Scroll to latest message"));
    scroll_to_bottom_btn
        .update_property(&[gtk::accessible::Property::Label("Scroll to latest message")]);

    let scroll_to_bottom_badge = gtk::Label::new(None);
    scroll_to_bottom_badge.add_css_class("mumbo-unread-badge");
    scroll_to_bottom_badge.add_css_class("mumbo-badge-pop");
    scroll_to_bottom_badge.set_can_target(false);

    let scroll_to_bottom_badge_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(
        &scroll_to_bottom_badge_revealer,
        gtk::RevealerTransitionType::Crossfade,
    );
    scroll_to_bottom_badge_revealer.set_halign(gtk::Align::End);
    scroll_to_bottom_badge_revealer.set_valign(gtk::Align::Start);
    scroll_to_bottom_badge_revealer.set_can_target(false);
    scroll_to_bottom_badge_revealer.set_child(Some(&scroll_to_bottom_badge));

    let scroll_to_bottom_wrap = gtk::Overlay::new();
    scroll_to_bottom_wrap.add_css_class("mumbo-scroll-bottom-wrap");
    scroll_to_bottom_wrap.set_can_target(false);
    scroll_to_bottom_wrap.set_child(Some(&scroll_to_bottom_btn));
    scroll_to_bottom_wrap.add_overlay(&scroll_to_bottom_badge_revealer);
    scroll_to_bottom_wrap.set_clip_overlay(&scroll_to_bottom_badge_revealer, false);

    let scroll_to_bottom_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(
        &scroll_to_bottom_revealer,
        gtk::RevealerTransitionType::Crossfade,
    );
    scroll_to_bottom_revealer.set_halign(gtk::Align::Center);
    scroll_to_bottom_revealer.set_valign(gtk::Align::End);
    scroll_to_bottom_revealer.set_margin_bottom(12);
    scroll_to_bottom_revealer.set_child(Some(&scroll_to_bottom_wrap));

    let sticky_sender_fixed = gtk::Fixed::new();
    sticky_sender_fixed.set_overflow(gtk::Overflow::Hidden);
    sticky_sender_fixed.set_halign(gtk::Align::Start);
    sticky_sender_fixed.set_valign(gtk::Align::Start);
    sticky_sender_fixed.set_margin_top(STICKY_FIXED_MARGIN_TOP);
    sticky_sender_fixed.set_margin_start(STICKY_EDGE_MARGIN_PX);
    sticky_sender_fixed.set_visible(false);

    let messages_overlay = gtk::Overlay::new();
    messages_overlay.set_vexpand(true);
    messages_overlay.set_child(Some(&messages_fade));
    messages_overlay.add_overlay(&scroll_to_bottom_revealer);
    messages_overlay.add_overlay(&sticky_sender_fixed);
    messages_overlay.set_clip_overlay(&sticky_sender_fixed, true);

    let typing_avatar_box = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    typing_avatar_box.set_valign(gtk::Align::Center);
    typing_avatar_box.set_visible(false);

    let typing_dots_area = gtk::DrawingArea::new();
    let dots_w = (TYPING_DOT_DIAMETER * 3.0 + TYPING_DOT_SPACING * 2.0 + 2.0).ceil() as i32;
    typing_dots_area.set_content_width(dots_w);
    typing_dots_area.set_content_height(14);
    typing_dots_area.set_valign(gtk::Align::Center);

    let typing_caption_label = gtk::Label::new(None);
    typing_caption_label.add_css_class("mumbo-typing-caption");
    typing_caption_label.set_ellipsize(gtk::pango::EllipsizeMode::End);
    typing_caption_label.set_max_width_chars(36);
    typing_caption_label.set_visible(false);

    let typing_capsule = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    typing_capsule.add_css_class("mumbo-typing-capsule");
    typing_capsule.set_halign(gtk::Align::Start);
    typing_capsule.set_margin_start(16 + TAIL_WIDTH);
    typing_capsule.set_margin_bottom(6);
    typing_capsule.append(&typing_avatar_box);
    typing_capsule.append(&typing_dots_area);
    typing_capsule.append(&typing_caption_label);

    let typing_container = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    typing_container.set_halign(gtk::Align::Start);
    typing_container.append(&typing_capsule);

    let typing_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(&typing_revealer, gtk::RevealerTransitionType::SlideUp);
    typing_revealer.set_child(Some(&typing_container));

    let pending_attachments_box = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    pending_attachments_box.add_css_class("mumbo-pending-strip");
    pending_attachments_box.set_margin_start(10);
    pending_attachments_box.set_margin_end(10);

    let pending_attachments_scroll = gtk::ScrolledWindow::new();
    pending_attachments_scroll.set_policy(gtk::PolicyType::Automatic, gtk::PolicyType::Never);
    pending_attachments_scroll.set_min_content_height(68);
    pending_attachments_scroll.set_child(Some(&pending_attachments_box));
    let pending_box_fade_ref = pending_attachments_box.downgrade();
    let pending_attachments_fade = wrap_with_scroll_edge_fade(
        &pending_attachments_scroll,
        ScrollEdgeOrientation::Horizontal,
        Rc::new(move || {
            pending_box_fade_ref
                .upgrade()
                .is_some_and(|b| b.first_child().is_some())
        }),
    );
    let pending_divider = gtk::Separator::new(gtk::Orientation::Horizontal);
    pending_divider.add_css_class("mumbo-composer-divider");

    // Thumbnails and divider expand the composer capsule together via an animated revealer.
    let pending_attachments_section = gtk::Box::new(gtk::Orientation::Vertical, 4);
    pending_attachments_section.set_margin_top(6);
    pending_attachments_section.append(&pending_attachments_fade);
    pending_attachments_section.append(&pending_divider);

    let pending_attachments_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(
        &pending_attachments_revealer,
        gtk::RevealerTransitionType::SlideDown,
    );
    pending_attachments_revealer.set_child(Some(&pending_attachments_section));

    let plus_go_live_item = make_overflow_menu_button("Go Live…", false);
    let plus_send_image_item = make_overflow_menu_button("Send Image", false);
    let plus_send_file_item = make_overflow_menu_button("Send File", false);
    let composer_plus_streams_item = make_overflow_menu_button("Streams", false);

    let plus_menu_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    plus_menu_box.add_css_class("mumbo-liquid-glass-popover");
    plus_menu_box.set_margin_start(6);
    plus_menu_box.set_margin_end(6);
    plus_menu_box.set_margin_top(6);
    plus_menu_box.set_margin_bottom(6);
    plus_menu_box.append(&plus_go_live_item);
    plus_menu_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    plus_menu_box.append(&plus_send_image_item);
    plus_menu_box.append(&plus_send_file_item);
    plus_menu_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    plus_menu_box.append(&composer_plus_streams_item);

    let plus_popover = gtk::Popover::new();
    plus_popover.set_child(Some(&plus_menu_box));

    let composer_plus_button = gtk::MenuButton::new();
    composer_plus_button.set_icon_name("list-add-symbolic");
    composer_plus_button.set_tooltip_text(Some("Attachments & live actions"));
    composer_plus_button.add_css_class("flat");
    composer_plus_button.add_css_class("mumbo-composer-icon-btn");
    composer_plus_button.set_size_request(36, 36);
    composer_plus_button.set_valign(gtk::Align::Center);
    composer_plus_button.set_popover(Some(&plus_popover));

    let composer_plus_badge = gtk::Label::new(None);
    composer_plus_badge.add_css_class("mumbo-plus-badge");
    composer_plus_badge.set_halign(gtk::Align::End);
    composer_plus_badge.set_valign(gtk::Align::Start);
    composer_plus_badge.set_can_target(false);
    composer_plus_badge.set_visible(false);

    let composer_plus_overlay = gtk::Overlay::new();
    composer_plus_overlay.set_valign(gtk::Align::End);
    composer_plus_overlay.set_child(Some(&composer_plus_button));
    composer_plus_overlay.add_overlay(&composer_plus_badge);
    composer_plus_overlay.set_clip_overlay(&composer_plus_badge, false);

    let message_entry = gtk::Entry::new();
    message_entry.set_placeholder_text(Some("Type a message…"));
    message_entry.set_hexpand(true);
    message_entry.set_has_frame(false);
    message_entry.add_css_class("mumbo-composer-input");

    let message_send_button = gtk::Button::from_icon_name("go-up-symbolic");
    message_send_button.set_tooltip_text(Some("Send message"));
    message_send_button.add_css_class("mumbo-composer-send-btn");
    message_send_button.set_size_request(28, 28);
    message_send_button.set_valign(gtk::Align::Center);
    // 3px plus the capsule's 1px border keeps the button concentric (4px inset).
    message_send_button.set_margin_top(3);
    message_send_button.set_margin_bottom(3);
    message_send_button.set_margin_end(3);
    message_send_button.set_visible(false);

    let composer_field = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    composer_field.add_css_class("mumbo-composer-field");
    composer_field.set_hexpand(true);
    composer_field.set_margin_start(14);
    composer_field.append(&message_entry);
    composer_field.append(&message_send_button);

    let composer_capsule = gtk::Box::new(gtk::Orientation::Vertical, 0);
    composer_capsule.add_css_class("mumbo-composer-capsule");
    composer_capsule.append(&pending_attachments_revealer);
    composer_capsule.append(&composer_field);
    let composer_capsule_glass = MumboGlassSurface::new(
        &composer_capsule,
        COMPOSER_CAPSULE_CORNER_RADIUS,
        TIER1_BLUR_RADIUS_PX,
    );
    composer_capsule_glass.set_hexpand(true);

    let composer_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    composer_row.set_margin_start(14);
    composer_row.set_margin_end(14);
    composer_row.set_margin_top(10);
    composer_row.set_margin_bottom(10);
    composer_row.append(&composer_plus_overlay);
    composer_row.append(&composer_capsule_glass);

    let mention_list_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    let mention_scroll = gtk::ScrolledWindow::new();
    mention_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    mention_scroll.set_max_content_height(MENTION_POPOVER_MAX_HEIGHT);
    mention_scroll.set_propagate_natural_height(true);
    mention_scroll.set_child(Some(&mention_list_box));

    let mention_glass =
        MumboGlassSurface::new_inner(&mention_scroll, POPOVER_CORNER_RADIUS, TIER2_BLUR_RADIUS_PX);
    let mention_popover_card = gtk::Box::new(gtk::Orientation::Vertical, 0);
    mention_popover_card.add_css_class("mumbo-mention-popover");
    mention_popover_card.set_margin_start(14);
    mention_popover_card.set_margin_end(14);
    mention_popover_card.set_margin_bottom(MENTION_POPOVER_BOTTOM_SPACING);
    mention_popover_card
        .update_property(&[gtk::accessible::Property::Label("Mention suggestions")]);
    mention_popover_card.append(&mention_glass);

    let mention_popover_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(
        &mention_popover_revealer,
        gtk::RevealerTransitionType::SlideUp,
    );
    mention_popover_revealer.set_child(Some(&mention_popover_card));

    // Dedicated 1:1 DM thread header & privacy footer — Apple #572 benchmark.
    let dm_thread_header_avatar = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    dm_thread_header_avatar.set_size_request(DM_HEADER_AVATAR_SIZE, DM_HEADER_AVATAR_SIZE);
    dm_thread_header_avatar.set_valign(gtk::Align::Center);
    let dm_thread_header_name = gtk::Label::new(None);
    dm_thread_header_name.add_css_class("heading");
    dm_thread_header_name.set_xalign(0.0);
    dm_thread_header_name.set_ellipsize(gtk::pango::EllipsizeMode::End);
    let dm_thread_header_sub = gtk::Label::new(None);
    dm_thread_header_sub.add_css_class("caption");
    dm_thread_header_sub.add_css_class("dim-label");
    dm_thread_header_sub.set_xalign(0.0);
    dm_thread_header_sub.set_ellipsize(gtk::pango::EllipsizeMode::End);
    let dm_header_labels = gtk::Box::new(gtk::Orientation::Vertical, 1);
    dm_header_labels.set_hexpand(true);
    dm_header_labels.set_valign(gtk::Align::Center);
    dm_header_labels.append(&dm_thread_header_name);
    dm_header_labels.append(&dm_thread_header_sub);

    let dm_thread_back_btn = gtk::Button::with_label("← Back to #General");
    dm_thread_back_btn.add_css_class("flat");
    dm_thread_back_btn.add_css_class("mumbo-dm-back-btn");
    dm_thread_back_btn.set_valign(gtk::Align::Center);
    dm_thread_back_btn.set_tooltip_text(Some("Back to channel"));

    let dm_thread_header = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    dm_thread_header.add_css_class("mumbo-dm-thread-header");
    dm_thread_header.set_size_request(-1, DM_HEADER_HEIGHT);
    dm_thread_header.append(&dm_thread_header_avatar);
    dm_thread_header.append(&dm_header_labels);
    dm_thread_header.append(&dm_thread_back_btn);
    dm_thread_header.set_visible(false);

    let dm_privacy_icon = gtk::Image::from_icon_name("channel-secure-symbolic");
    dm_privacy_icon.set_pixel_size(12);
    dm_privacy_icon.add_css_class("dim-label");
    let dm_privacy_footer_label = gtk::Label::new(None);
    dm_privacy_footer_label.set_wrap(true);
    let dm_privacy_footer = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    dm_privacy_footer.add_css_class("mumbo-dm-privacy-footer");
    dm_privacy_footer.set_halign(gtk::Align::Center);
    dm_privacy_footer.append(&dm_privacy_icon);
    dm_privacy_footer.append(&dm_privacy_footer_label);
    dm_privacy_footer.set_visible(false);

    let edit_banner_title = gtk::Label::new(Some(edit_banner_title_label(reader_locale)));
    edit_banner_title.add_css_class("mumbo-edit-banner-title");
    edit_banner_title.set_xalign(0.0);

    let edit_banner_preview = gtk::Label::new(None);
    edit_banner_preview.add_css_class("mumbo-edit-banner-preview");
    edit_banner_preview.set_xalign(0.0);
    edit_banner_preview.set_ellipsize(gtk::pango::EllipsizeMode::End);
    edit_banner_preview.set_hexpand(true);

    let edit_banner_labels = gtk::Box::new(gtk::Orientation::Vertical, 1);
    edit_banner_labels.set_hexpand(true);
    edit_banner_labels.set_valign(gtk::Align::Center);
    edit_banner_labels.append(&edit_banner_title);
    edit_banner_labels.append(&edit_banner_preview);

    let edit_banner_cancel_btn = gtk::Button::from_icon_name("window-close-symbolic");
    edit_banner_cancel_btn.add_css_class("flat");
    edit_banner_cancel_btn.add_css_class("mumbo-edit-banner-cancel");
    edit_banner_cancel_btn.set_valign(gtk::Align::Center);
    edit_banner_cancel_btn.set_tooltip_text(Some(edit_banner_cancel_label(reader_locale)));
    edit_banner_cancel_btn.update_property(&[gtk::accessible::Property::Label(
        edit_banner_cancel_label(reader_locale),
    )]);

    let edit_banner = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    edit_banner.add_css_class("mumbo-edit-banner");
    edit_banner.set_margin_start(14);
    edit_banner.set_margin_end(14);
    edit_banner.set_margin_top(6);
    edit_banner.set_margin_bottom(2);
    edit_banner.append(&edit_banner_labels);
    edit_banner.append(&edit_banner_cancel_btn);

    let composer_banner_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(
        &composer_banner_revealer,
        gtk::RevealerTransitionType::SlideUp,
    );
    composer_banner_revealer.set_child(Some(&edit_banner));

    let composer_notice_label = gtk::Label::new(None);
    composer_notice_label.set_xalign(0.0);
    composer_notice_label.set_wrap(true);
    let composer_notice_pill = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    composer_notice_pill.add_css_class("mumbo-composer-notice-pill");
    composer_notice_pill.set_halign(gtk::Align::Center);
    composer_notice_pill.set_margin_start(14);
    composer_notice_pill.set_margin_end(14);
    composer_notice_pill.set_margin_bottom(4);
    composer_notice_pill.append(&composer_notice_label);

    let composer_notice_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(
        &composer_notice_revealer,
        gtk::RevealerTransitionType::SlideUp,
    );
    composer_notice_revealer.set_child(Some(&composer_notice_pill));

    let composer_dock = gtk::Box::new(gtk::Orientation::Vertical, 0);
    composer_dock.add_css_class("mumbo-composer-dock");
    composer_dock.append(&composer_notice_revealer);
    composer_dock.append(&mention_popover_revealer);
    composer_dock.append(&composer_banner_revealer);
    composer_dock.append(&composer_row);

    let voice_banner_icon = gtk::Image::from_icon_name("audio-input-microphone-symbolic");
    let voice_banner_label = gtk::Label::new(Some(
        "Microphone is idle on cold start. Click Join Voice to start talking.",
    ));
    voice_banner_label.set_xalign(0.0);
    voice_banner_label.set_wrap(true);
    let voice_banner = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    voice_banner.add_css_class("mumbo-voice-banner");
    voice_banner.append(&voice_banner_icon);
    voice_banner.append(&voice_banner_label);

    let dm_guest_banner_icon = gtk::Image::from_icon_name("dialog-information-symbolic");
    dm_guest_banner_icon.set_pixel_size(16);
    dm_guest_banner_icon.set_valign(gtk::Align::Center);
    let dm_guest_banner_label = gtk::Label::new(Some(DIRECT_MESSAGES_REQUIRE_ACCOUNT));
    dm_guest_banner_label.add_css_class("mumbo-dm-guest-banner-text");
    dm_guest_banner_label.set_wrap(true);
    dm_guest_banner_label.set_xalign(0.0);
    dm_guest_banner_label.set_hexpand(true);
    let dm_guest_banner_btn = gtk::Button::with_label("Sign In");
    dm_guest_banner_btn.add_css_class("suggested-action");
    dm_guest_banner_btn.add_css_class("mumbo-sidebar-signin-btn");
    dm_guest_banner_btn.set_valign(gtk::Align::Center);
    dm_guest_banner_btn.update_property(&[gtk::accessible::Property::Label("Sign In")]);
    let dm_guest_banner = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    dm_guest_banner.add_css_class("mumbo-dm-guest-banner");
    dm_guest_banner.append(&dm_guest_banner_icon);
    dm_guest_banner.append(&dm_guest_banner_label);
    dm_guest_banner.append(&dm_guest_banner_btn);

    let dm_guest_banner_revealer = gtk::Revealer::new();
    configure_auto_hide_revealer(
        &dm_guest_banner_revealer,
        gtk::RevealerTransitionType::SlideUp,
    );
    dm_guest_banner_revealer.set_child(Some(&dm_guest_banner));

    let detail_pane = gtk::Box::new(gtk::Orientation::Vertical, 0);
    detail_pane.append(&switch_status_bar);
    detail_pane.append(&dm_thread_header);
    detail_pane.append(&messages_overlay);
    detail_pane.append(&typing_revealer);
    detail_pane.append(&dm_privacy_footer);
    detail_pane.append(&dm_guest_banner_revealer);
    detail_pane.append(&composer_dock);
    detail_pane.append(&voice_banner);

    let content_stack = gtk::Stack::new();
    content_stack.add_named(&empty_page, Some("welcome"));
    content_stack.add_named(&detail_pane, Some("detail"));
    content_stack.set_visible_child_name("welcome");

    let content_toolbar = adw::ToolbarView::new();
    content_toolbar.add_top_bar(&content_header);
    content_toolbar.add_top_bar(&switch_progress_bar);
    content_toolbar.add_top_bar(&loopback_banner);
    content_toolbar.set_content(Some(&content_stack));

    let content_page = adw::NavigationPage::builder()
        .title("Channel")
        .child(&content_toolbar)
        .build();

    let split_view = adw::NavigationSplitView::builder()
        .sidebar(&sidebar_page)
        .content(&content_page)
        .min_sidebar_width(240.0)
        .max_sidebar_width(400.0)
        .build();

    let workspace_shell = gtk::Box::new(gtk::Orientation::Vertical, 0);
    workspace_shell.append(&split_view);
    let toast_banner = ToastBanner::new(&workspace_shell);

    let window = adw::ApplicationWindow::builder()
        .application(app)
        .title("Mumbo")
        .default_width(1100)
        .default_height(820)
        .content(toast_banner.widget())
        .build();
    window.set_size_request(480, 400);
    window.add_css_class("mumbo-window");

    sync_appearance_class(&window, AppearanceMode::System);

    let widgets = Widgets {
        window: window.clone(),
        toast_banner: toast_banner.clone(),
        sidebar_title,
        sidebar_stack,
        content_title,
        content_stack,
        welcome_sidebar,
        keyring_notice_banner,
        keyring_notice_label,
        saved_identities_heading,
        saved_identities_box,
        favourites_box,
        recent_box,
        recent_heading,
        quick_connect_status_box,
        quick_mode_guest_btn,
        quick_mode_account_btn,
        quick_username_entry,
        quick_password_entry,
        quick_display_name_entry,
        quick_remember_check,
        search_revealer: search_revealer.clone(),
        search_entry: search_entry.clone(),
        channel_tree_box,
        dm_section_box,
        dm_header_toggle,
        dm_header_chevron,
        dm_header_title,
        dm_header_unread_badge,
        dm_new_button,
        dm_list_revealer,
        dm_list_box,
        dm_thread_header,
        dm_thread_header_avatar,
        dm_thread_header_name,
        dm_thread_header_sub,
        dm_thread_back_btn,
        dm_privacy_footer,
        dm_privacy_footer_label,
        dm_guest_banner_revealer,
        dm_guest_banner_btn,
        sidebar_identity_icon,
        sidebar_identity_label,
        sidebar_sign_in_btn,
        sidebar_leave_btn,
        mention_popover_revealer,
        mention_popover_card,
        mention_list_box,
        server_url_entry,
        identity_entry,
        bookmark_name_entry,
        messages_box,
        messages_scroll,
        sticky_sender_fixed,
        scroll_to_bottom_revealer,
        scroll_to_bottom_btn,
        scroll_to_bottom_wrap,
        scroll_to_bottom_badge_revealer,
        scroll_to_bottom_badge,
        typing_revealer,
        typing_container,
        typing_avatar_box,
        typing_dots_area,
        typing_caption_label,
        pending_attachments_revealer,
        pending_attachments_box,
        composer_notice_revealer,
        composer_notice_label,
        composer_banner_revealer,
        edit_banner,
        edit_banner_title,
        edit_banner_preview,
        edit_banner_cancel_btn,
        composer_capsule,
        composer_plus_badge,
        composer_plus_streams_item,
        message_entry,
        message_send_button,
        new_channel_entry,
        leave_button_revealer,
        leave_button,
        mute_button,
        deafen_button,
        disconnect_button,
        refresh_button,
        create_channel_menu_button,
        go_live_menu_button,
        audio_pill,
        ptt_button,
        voice_banner,
        voice_banner_label,
        loopback_banner,
        loopback_banner_title,
        loopback_banner_subtitle,
        loopback_banner_rtt,
        loopback_banner_prefs,
        loopback_banner_stop,
        switch_progress_bar,
        switch_status_pill,
        switch_status_spinner,
        switch_status_dot,
        switch_status_icon,
        switch_status_label,
        switch_status_phase_label,
        switch_status_pct_label,
        switch_retry_button,
        switch_dismiss_button,
    };

    let quick_connect_status_handles =
        ServerStatusClusterHandles::new(&widgets.quick_connect_status_box);

    let ctx = Rc::new(UiContext {
        session,
        tx,
        widgets,
        latest_snapshot: RefCell::new(initial_snapshot.clone()),
        prefs_widgets: RefCell::new(None),
        mixer_widgets: RefCell::new(None),
        stats_widgets: RefCell::new(None),
        active_user_audio_popover: RefCell::new(None),
        live_stage: RefCell::new(None),
        go_live_dialog: RefCell::new(None),
        last_live_fetch_channel: RefCell::new(None),
        last_history_channel: RefCell::new(None),
        last_sse_epoch: Cell::new(0),
        last_sse_scope_gen: Cell::new(0),
        read_cursor_debounce_source: Rc::new(RefCell::new(None)),
        read_cursor_debounce_gen: Rc::new(Cell::new(0)),
        read_cursor_debounce_target: Rc::new(RefCell::new(None)),
        read_cursor_throttle: Arc::new(Mutex::new(ReadCursorThrottle::default())),
        last_history_scope_gen: Cell::new(0),
        last_cursor_refresh_token: RefCell::new(None),
        last_cursor_refresh_channel: RefCell::new(None),
        last_dm_history_token: RefCell::new(None),
        was_joined: Cell::new(false),
        reader_locale,
        avatar_cache: Arc::new(AvatarCache::new()),
        avatar_in_flight: Rc::new(RefCell::new(HashSet::new())),
        inspected_message: Rc::new(RefCell::new(None)),
        reader_popover: Rc::new(RefCell::new(None)),
        profile_popover: Rc::new(RefCell::new(None)),
        profile_popover_is_sticky: Cell::new(false),
        sticky_sender_state: RefCell::new(StickySenderHeaderState::default()),
        mention_state: Rc::new(RefCell::new(MentionAutocompleteState::default())),
        syncing_mention_entry: Cell::new(false),
        editing_message: RefCell::new(None),
        replying_message: RefCell::new(None),
        composer_preedit_active: Cell::new(false),
        composer_notice_timer: RefCell::new(None),
        edit_highlight_timer: RefCell::new(None),
        edit_highlight_widget: RefCell::new(None),
        active_message_context_popover: RefCell::new(None),
        last_dm_refresh_scope_gen: Cell::new(0),
        last_dm_history_peer: RefCell::new(None),
        last_rendered_dm_peer: RefCell::new(None),
        photo_stack_interaction_lock: Rc::new(Cell::new(false)),
        active_photo_stack_widgets: RefCell::new(Vec::new()),
        quick_look_bounds: QuickLookBoundsRegistry::new_shared(),
        syncing_audio: RefCell::new(false),
        syncing_mixer: Cell::new(false),
        quitting: Cell::new(false),
        sse_stop: Arc::new(Mutex::new(None)),
        tray: RefCell::new(None),
        last_message_count: Cell::new(0),
        last_rendered_channel_id: RefCell::new(None),
        attachment_cache: Arc::new(AttachmentCache::default()),
        texture_cache: SharedTextureCache::new(),
        voice_poll_telemetry: RefCell::new(Some(VoicePollTelemetry::from_snapshot(
            &initial_snapshot,
        ))),
        ui_coalescer: RefCell::new(UiCoalescer::new()),
        pending_snapshot: RefCell::new(None),
        channel_tree_cache: RefCell::new(None),
        collapsed_channel_ids: RefCell::new(HashSet::new()),
        timeline_cache: RefCell::new(TimelineWidgetCache::default()),
        timeline_window: RefCell::new(TimelineWindow::default()),
        showing_earlier: Cell::new(false),
        show_earlier_button: RefCell::new(None),
        auto_fold_source: RefCell::new(None),
        jumping_to_bottom: Cell::new(false),
        scroll_to_bottom_visible: Cell::new(false),
        switch_stage: Arc::new(SwitchStageSignal::default()),
        switch_ticker_generation: Cell::new(None),
        switch_progress_timer: RefCell::new(None),
        switch_leaf_cache: RefCell::new(SwitchProgressLeafCache::default()),
        deferred_post_join_queue: RefCell::new(DeferredPostJoinQueue::new()),
        deferred_post_join_timer: RefCell::new(None),
        last_deferred_channel: RefCell::new(None),
        last_cache_epoch: Cell::new(0),
        last_cache_scope: RefCell::new((String::new(), String::new())),
        last_cache_channel_id: RefCell::new(None),
        next_pending_id: Cell::new(1),
        last_rendered_msg_sig: RefCell::new(String::new()),
        last_rendered_pending_sig: RefCell::new(String::new()),
        seen_pending_attachment_ids: RefCell::new(HashSet::new()),
        seen_message_ids: RefCell::new(HashSet::new()),
        typing_typers: RefCell::new(Vec::new()),
        last_rendered_typing_sig: RefCell::new(String::new()),
        typing_tick_id: RefCell::new(None),
        typing_phase_start: Cell::new(None),
        typing_emitter: RefCell::new(TypingComposerEmitter::new()),
        typing_heartbeat_source: Rc::new(RefCell::new(None)),
        typing_expiry_source: Rc::new(RefCell::new(None)),
        last_composer_typing_target: RefCell::new(None),
        search_state: RefCell::new(SidebarSearchState::default()),
        search_pull_accum: Cell::new(0.0),
        search_clock_origin: Instant::now(),
        move_password_tx,
        move_password_rx: RefCell::new(move_password_rx),
        #[cfg(debug_assertions)]
        _mcp_bridge: RefCell::new(mcp_bridge),
        static_glass_surfaces: RefCell::new(vec![
            connect_card_glass,
            more_popover_glass,
            audio_pill_glass,
            composer_capsule_glass,
            mention_glass,
            toast_banner.glass_surface().clone(),
        ]),
        prefs_window: RefCell::new(None),
        account_auth_window: RefCell::new(None),
        sign_out_confirm_window: RefCell::new(None),
        bookmark_editor_window: RefCell::new(None),
        account_pw_prompt_window: RefCell::new(None),
        updater_controller: UpdaterController::new(reader_locale),
        startup_crash_guard,
        stability_timer: RefCell::new(None),
        welcome_sidebar_mapped: Cell::new(false),
        welcome_connect_in_flight: Arc::new(AtomicBool::new(false)),
        welcome_connect_gen: Arc::new(AtomicU64::new(0)),
        server_probe_timer: RefCell::new(None),
        quick_probe_debounce_timer: RefCell::new(None),
        welcome_health_timer: RefCell::new(None),
        welcome_health_loop_gen: Cell::new(0),
        welcome_health_in_flight: Cell::new(false),
        welcome_status_clusters: RefCell::new(WelcomeStatusClusterHandles {
            bookmarks: Vec::new(),
            recents: Vec::new(),
            quick_connect: quick_connect_status_handles,
        }),
        in_channel_health_timer: RefCell::new(None),
        in_channel_health_loop_gen: Cell::new(0),
        in_channel_health_in_flight: Cell::new(false),
        in_channel_health_scope: Cell::new((0, 0)),
        last_sidebar_subtitle: RefCell::new("Disconnected".to_string()),
    });

    // Mount Apple-benchmark LiveStage above chat messages (zero new titlebar buttons).
    {
        let ctx_ls = Rc::clone(&ctx);
        let stage = LiveStageWidgets::new(&window, move |action| match action {
            LiveStageAction::WatchStream(track_sid) => {
                request_watch_live_stream(&ctx_ls, track_sid);
            }
            LiveStageAction::UnwatchStream(track_sid) => {
                if let Ok(mut guard) = ctx_ls.session.lock() {
                    let _ = guard.unwatch_live_stream(&track_sid);
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_ls, snap);
                }
            }
            LiveStageAction::FocusStream(track_sid) => {
                if let Ok(mut guard) = ctx_ls.session.lock() {
                    guard.focus_live_stream(Some(track_sid));
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_ls, snap);
                }
            }
            LiveStageAction::SetStreamAudioVolume { track_sid, volume } => {
                if let Ok(mut guard) = ctx_ls.session.lock() {
                    let target = (!track_sid.is_empty()).then_some(track_sid.as_str());
                    let _ = guard.set_stream_audio_volume(target, volume);
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_ls, snap);
                }
            }
            LiveStageAction::RetrySplitStream => {
                let retry_target = ctx_ls.session.lock().ok().and_then(|guard| {
                    guard.active_channel_id().map(|ch| {
                        (
                            ch.to_string(),
                            guard
                                .active_stream_role()
                                .unwrap_or(LiveStreamTokenRole::Viewer),
                        )
                    })
                });
                if let Some((ch_id, role)) = retry_target {
                    spawn_split_stream_connect(&ctx_ls, ch_id, role, None, None);
                }
            }
            LiveStageAction::OpenGoLive => open_go_live_dialog(&ctx_ls),
        });
        detail_pane.insert_child_after(&stage.root, Some(&switch_status_bar));
        *ctx.live_stage.borrow_mut() = Some(stage);
    }

    // Follow OS light/dark theme dynamically when AppearanceMode::System is active.
    let style_mgr = adw::StyleManager::default();
    let ctx_theme = Rc::clone(&ctx);
    style_mgr.connect_dark_notify(move |_| {
        let mode = ctx_theme.latest_snapshot.borrow().audio_settings.appearance;
        sync_appearance_class(&ctx_theme.widgets.window, mode);
        if let Some(mw_win) = ctx_theme
            .mixer_widgets
            .borrow()
            .as_ref()
            .map(|mw| mw.window.clone())
        {
            sync_appearance_class(&mw_win, mode);
        }
        let prefs_win = ctx_theme
            .prefs_window
            .borrow()
            .as_ref()
            .and_then(|w| w.upgrade());
        if let Some(pw) = prefs_win {
            sync_appearance_class(&pw, mode);
        }
    });

    // React to libadwaita high-contrast preference changes.
    let ctx_hc = Rc::clone(&ctx);
    style_mgr.connect_high_contrast_notify(move |_| {
        sync_static_glass_surfaces(&ctx_hc, animations_enabled());
    });

    // React to GTK reduced-motion preference (`gtk-enable-animations`).
    if let Some(settings) = gtk::Settings::default() {
        let ctx_anim = Rc::clone(&ctx);
        settings.connect_gtk_enable_animations_notify(move |_| {
            let snap = ctx_anim.latest_snapshot.borrow().clone();
            apply_snapshot(&ctx_anim, snap);
        });
    }

    // Register native StatusNotifierItem tray (gracefully skipped when headless).
    let ctx_tray = Rc::clone(&ctx);
    let tray_host = StatusNotifierHost::try_register(move |action| match action {
        TrayAction::ToggleWindow => {
            let visible = !ctx_tray.widgets.window.is_visible();
            ctx_tray.widgets.window.set_visible(visible);
            if visible {
                ctx_tray.widgets.window.present();
                sync_welcome_probe_lifecycle(&ctx_tray);
                sync_in_channel_health_lifecycle(&ctx_tray);
            } else {
                cancel_welcome_probe_timers(&ctx_tray);
                cancel_in_channel_health_timer(&ctx_tray);
                let _ = ctx_tray
                    .session
                    .lock()
                    .map(|mut guard| guard.invalidate_all_server_probes());
            }
            if let Some(tray) = ctx_tray.tray.borrow().as_ref() {
                tray.update(&ctx_tray.latest_snapshot.borrow(), visible);
            }
        }
        TrayAction::RaiseWindow => {
            ctx_tray.widgets.window.set_visible(true);
            ctx_tray.widgets.window.present();
            sync_welcome_probe_lifecycle(&ctx_tray);
            sync_in_channel_health_lifecycle(&ctx_tray);
            if let Some(tray) = ctx_tray.tray.borrow().as_ref() {
                tray.update(&ctx_tray.latest_snapshot.borrow(), true);
            }
        }
        TrayAction::ToggleMute => {
            spawn_session_task(&ctx_tray, |state| {
                let _ = state.toggle_mute()?;
                Ok(())
            });
        }
    });
    *ctx.tray.borrow_mut() = tray_host;

    // Close-to-tray lifecycle: hide window if enabled and SNI watcher is live.
    let ctx_close = Rc::clone(&ctx);
    window.connect_close_request(move |win| {
        let close_to_tray = ctx_close
            .latest_snapshot
            .borrow()
            .audio_settings
            .close_to_tray;
        let tray_ready = ctx_close
            .tray
            .borrow()
            .as_ref()
            .is_some_and(StatusNotifierHost::is_registered);
        if close_to_tray && tray_ready && !ctx_close.quitting.get() {
            ctx_close.widgets.quick_password_entry.set_text("");
            cancel_welcome_probe_timers(&ctx_close);
            cancel_in_channel_health_timer(&ctx_close);
            let _ = ctx_close.session.lock().map(|mut guard| {
                guard.invalidate_all_server_probes();
                let _ = guard.handle_window_focus_lost();
                guard.set_window_active(false);
            });
            win.set_visible(false);
            if let Some(tray) = ctx_close.tray.borrow().as_ref() {
                tray.update(&ctx_close.latest_snapshot.borrow(), false);
            }
            return glib::Propagation::Stop;
        }
        ctx_close.widgets.quick_password_entry.set_text("");
        cancel_welcome_probe_timers(&ctx_close);
        cancel_in_channel_health_timer(&ctx_close);
        cancel_stability_timer(&ctx_close);
        ctx_close.updater_controller.stop_periodic_checks();
        ctx_close.startup_crash_guard.record_clean_shutdown();
        cancel_deferred_post_join_refreshes(&ctx_close);
        cancel_switch_progress_timer(&ctx_close);
        stop_active_sse(&ctx_close.sse_stop);
        cancel_typing_timers(&ctx_close);
        ctx_close.typing_emitter.borrow_mut().on_disconnect();
        ctx_close.attachment_cache.clear_for_disconnect();
        ctx_close.texture_cache.clear_for_disconnect();
        clear_remembered_image_dimensions();
        clear_corner_tail_cache();
        let maybe_mixer = ctx_close.mixer_widgets.borrow_mut().take();
        if let Some(mw) = maybe_mixer {
            mw.window.close();
        }
        let (cleanup, whip_cleanup) = if let Ok(mut guard) = ctx_close.session.lock() {
            guard.invalidate_all_server_probes();
            let whip = guard.wipe_ephemeral_whip_session();
            let whip_client = guard.api_client();
            guard.stop_live_media_and_wipe_whip();
            let pending = guard.stop_loopback_take_cleanup();
            let _ = guard.force_stop_local_mic_preview();
            let _ = guard.force_release_ptt(PttReleaseReason::Teardown);
            let _ = guard.disconnect();
            (pending, whip_client.zip(whip))
        } else {
            (None, None)
        };
        let maybe_go_live = ctx_close.go_live_dialog.borrow_mut().take();
        if let Some(gl) = maybe_go_live {
            gl.window.close();
        }
        if let Some((client, sid)) = cleanup {
            std::thread::spawn(move || {
                let _ = client.delete_loopback_session(&sid);
            });
        }
        if let Some((client, (ch_id, ing_id, token))) = whip_cleanup {
            spawn_whip_delete(client, ch_id, ing_id, token);
        }
        if let Some(mut tray) = ctx_close.tray.borrow_mut().take() {
            tray.unregister();
        }
        glib::Propagation::Proceed
    });

    wire_app_actions(app, &ctx);
    wire_signals(
        &ctx,
        &connect_button,
        &save_bookmark_button,
        &welcome_refresh_button,
        &create_button,
        &search_entry,
        &mixer_menu_button,
        &preferences_menu_button,
        &about_menu_button,
        &server_info_button,
        &more_popover,
        &plus_go_live_item,
        &plus_send_image_item,
        &plus_send_file_item,
        &plus_popover,
    );

    // Mount persistent mandatory OTA hotfix banner above the workspace split view.
    workspace_shell.prepend(&ctx.updater_controller.build_mandatory_banner());
    ctx.updater_controller
        .set_parent_window(window.upcast_ref::<gtk::Window>());
    ctx.updater_controller.set_crash_context(
        launch_snapshot.should_enter_safe_mode,
        launch_snapshot.unclean_exit_count,
    );
    {
        let session_weak = Arc::downgrade(&ctx.session);
        ctx.updater_controller
            .set_session_snapshot_provider(move || {
                let session = session_weak.upgrade()?;
                let guard = session.lock().ok()?;
                let snap = guard.snapshot();
                drop(guard);
                let mcp_snap = crate::mcp_bridge::current_snapshot_from_session(&snap);
                serde_json::to_value(&mcp_snap).ok()
            });
    }
    {
        let ctx_weak = Rc::downgrade(&ctx);
        ctx.updater_controller
            .set_diagnostics_toast_callback(move |msg, is_error| {
                if let Some(ctx) = ctx_weak.upgrade() {
                    let severity = if is_error {
                        ToastSeverity::Error
                    } else {
                        ToastSeverity::Info
                    };
                    ctx.widgets.toast_banner.show(msg, severity);
                }
            });
    }

    // Wire updater clean-quit callback using a Weak reference to avoid an Rc cycle.
    {
        let ctx_weak = Rc::downgrade(&ctx);
        let app_quit = app.clone();
        ctx.updater_controller.set_quit_callback(move || {
            if let Some(ctx) = ctx_weak.upgrade() {
                ctx.quitting.set(true);
                cancel_stability_timer(&ctx);
                ctx.updater_controller.stop_periodic_checks();
                ctx.startup_crash_guard.record_clean_shutdown();
            }
            app_quit.quit();
        });
    }

    // Initial render.
    apply_snapshot(&ctx, initial_snapshot);

    // Passive startup identity hydration (zero auth prompts, zero network calls, zero mic/audio init).
    spawn_background_task(&ctx, move |session, tx| {
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                guard.hydrate_saved_identities();
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });

    // Probe Wayland GlobalShortcuts portal / X11 fallback off the UI thread so startup never blocks.
    spawn_background_task(&ctx, move |session, tx| {
        let backend = crate::hotkey::probe_current_ptt_backend();
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                guard.set_ptt_backend(backend);
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });

    // Poll background updates and async voice backend snapshots onto the GTK main thread.
    let ctx_poll = Rc::clone(&ctx);
    glib::timeout_add_local(Duration::from_millis(50), move || {
        while let Ok(update) = rx.try_recv() {
            apply_update(&ctx_poll, update);
        }
        show_message_alerts(&ctx_poll);
        let mut pending_prompts = Vec::new();
        while let Ok(prompt) = ctx_poll.move_password_rx.borrow().try_recv() {
            pending_prompts.push(prompt);
        }
        for prompt in pending_prompts {
            let scope_ok = ctx_poll
                .session
                .lock()
                .map(|g| participant_move_scope_matches(&g, &prompt.scope))
                .unwrap_or(false);
            if scope_ok {
                open_move_password_dialog(
                    &ctx_poll,
                    prompt.source_channel_id,
                    prompt.identity,
                    prompt.target_channel_id,
                    prompt.invalid_retry,
                );
            }
        }
        let poll_action = if let Ok(mut guard) = ctx_poll.session.try_lock() {
            let _ = guard.check_ptt_failsafe();
            let preview_active = guard.is_local_mic_preview_active();
            if guard.is_connected() || preview_active {
                if guard.is_connected() {
                    guard.sync_voice_state();
                }
                let prev_opt = ctx_poll.voice_poll_telemetry.borrow().clone();
                if let Some(prev) = prev_opt {
                    let (delta, next_tel) = guard.poll_voice_delta(&prev);
                    match delta {
                        VoicePollDelta::Unchanged => None,
                        VoicePollDelta::MeterOnly(meter) => {
                            *ctx_poll.voice_poll_telemetry.borrow_mut() = Some(next_tel);
                            Some(Ok(VoicePollDelta::MeterOnly(meter)))
                        }
                        VoicePollDelta::SpeakingOnly {
                            meter,
                            active_channel_id,
                            local_speaking,
                            participants,
                        } => {
                            *ctx_poll.voice_poll_telemetry.borrow_mut() = Some(next_tel);
                            Some(Ok(VoicePollDelta::SpeakingOnly {
                                meter,
                                active_channel_id,
                                local_speaking,
                                participants,
                            }))
                        }
                        VoicePollDelta::SwitchProgressOnly(status) => {
                            if let Some(prev_mut) =
                                ctx_poll.voice_poll_telemetry.borrow_mut().as_mut()
                            {
                                prev_mut.switch_status = status.clone();
                            }
                            Some(Ok(VoicePollDelta::SwitchProgressOnly(status)))
                        }
                        VoicePollDelta::SnapshotRequired => {
                            *ctx_poll.voice_poll_telemetry.borrow_mut() = Some(next_tel);
                            Some(Err(guard.snapshot()))
                        }
                    }
                } else {
                    let next_tel = guard.voice_poll_telemetry();
                    *ctx_poll.voice_poll_telemetry.borrow_mut() = Some(next_tel);
                    Some(Err(guard.snapshot()))
                }
            } else {
                None
            }
        } else {
            None
        };
        match poll_action {
            Some(Ok(VoicePollDelta::MeterOnly(meter))) => {
                sync_audio_meters_leaf(&ctx_poll, &meter);
            }
            Some(Ok(VoicePollDelta::SpeakingOnly {
                meter,
                active_channel_id,
                local_speaking,
                participants,
            })) => {
                sync_audio_meters_leaf(&ctx_poll, &meter);
                patch_channel_tree_speaking_leaf(
                    &ctx_poll,
                    active_channel_id.as_deref(),
                    local_speaking,
                    &participants,
                );
                if let Some(tray) = ctx_poll.tray.borrow().as_ref() {
                    let snapshot = ctx_poll.latest_snapshot.borrow();
                    tray.update_speaking(&snapshot, local_speaking, &participants);
                }
            }
            Some(Ok(VoicePollDelta::SwitchProgressOnly(status))) => {
                sync_switch_progress_leaf(&ctx_poll, &status);
            }
            Some(Err(snapshot)) => {
                schedule_coalesced_snapshot(&ctx_poll, snapshot);
            }
            Some(Ok(VoicePollDelta::Unchanged | VoicePollDelta::SnapshotRequired)) | None => {}
        }
        if let Some(stage) = ctx_poll.live_stage.borrow().clone() {
            stage.poll_and_render_frame(&ctx_poll.session);
        }
        drive_audio_mix_sync(&ctx_poll);
        glib::ControlFlow::Continue
    });

    // Blank-area blur: clicking empty space clears focus from composer/search/new-channel
    // entries without interrupting text selection or button clicks.
    install_blank_area_blur(&ctx.widgets.messages_scroll, &window);
    install_blank_area_blur(&switch_status_bar, &window);
    install_blank_area_blur(&connected_sidebar, &window);

    // Pull-to-reveal capsule search on channel sidebar overscroll / top wheel pull
    // with 280ms transition cooldown preventing momentum bounce.
    {
        let ctx_ov = Rc::clone(&ctx);
        channel_scroll.connect_edge_overshot(move |_, pos| {
            if pos == gtk::PositionType::Top {
                let now_ms = ctx_ov.search_clock_origin.elapsed().as_millis() as u64;
                let changed = ctx_ov
                    .search_state
                    .borrow_mut()
                    .reveal_from_pull_at(SIDEBAR_SEARCH_PULL_THRESHOLD_PX, now_ms);
                if changed {
                    sync_sidebar_search_visibility(&ctx_ov);
                }
            }
        });
        let scroll_ctrl =
            gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::VERTICAL);
        let ctx_sc = Rc::clone(&ctx);
        let cs_weak = channel_scroll.downgrade();
        scroll_ctrl.connect_scroll(move |_, _dx, dy| {
            let Some(cs) = cs_weak.upgrade() else {
                return glib::Propagation::Proceed;
            };
            let now_ms = ctx_sc.search_clock_origin.elapsed().as_millis() as u64;
            let at_top = cs.vadjustment().value() <= 0.5;
            if at_top && dy < 0.0 {
                let base = ctx_sc.search_pull_accum.get().max(0.0);
                let next_accum = base + (-dy) * 24.0;
                ctx_sc.search_pull_accum.set(next_accum);
                let revealed = ctx_sc
                    .search_state
                    .borrow_mut()
                    .reveal_from_pull_at(next_accum, now_ms);
                if revealed {
                    ctx_sc.search_pull_accum.set(0.0);
                    sync_sidebar_search_visibility(&ctx_sc);
                }
            } else if dy > 0.0 {
                let base = ctx_sc.search_pull_accum.get().min(0.0);
                let next_up = base - dy * 24.0;
                ctx_sc.search_pull_accum.set(next_up);
                let dismissed = ctx_sc
                    .search_state
                    .borrow_mut()
                    .dismiss_from_pull_at(-next_up, now_ms);
                if dismissed {
                    ctx_sc.search_pull_accum.set(0.0);
                    sync_sidebar_search_visibility(&ctx_sc);
                }
            }
            glib::Propagation::Proceed
        });
        channel_scroll.add_controller(scroll_ctrl);
    }

    // Timeline left-swipe timestamp peek with start-point latch against Photo Stack
    // bounding rects and active text selection on selectable message bubbles.
    {
        let swipe = gtk::GestureDrag::new();
        let swipe_latch = Rc::new(RefCell::new(TimelineSwipeLatch::default()));
        let latch_begin = Rc::clone(&swipe_latch);
        let ctx_begin = Rc::clone(&ctx);
        swipe.connect_drag_begin(move |_, start_x, start_y| {
            latch_begin.borrow_mut().reset();
            let inside_photo_stack = ctx_begin
                .active_photo_stack_widgets
                .borrow()
                .iter()
                .filter_map(|w| w.upgrade())
                .any(|w| {
                    widget_bounds_in_window(&w, &ctx_begin.widgets.messages_scroll).is_some_and(
                        |(bx, by, bw, bh)| {
                            start_x >= f64::from(bx)
                                && start_x <= f64::from(bx + bw)
                                && start_y >= f64::from(by)
                                && start_y <= f64::from(by + bh)
                        },
                    )
                });
            let selecting_text = has_active_bubble_text_selection(&ctx_begin.widgets.messages_box);
            let _ = latch_begin.borrow_mut().latch_start(
                inside_photo_stack,
                ctx_begin.photo_stack_interaction_lock.get(),
                selecting_text,
            );
        });
        let latch_upd = Rc::clone(&swipe_latch);
        let lock_upd = Rc::clone(&ctx.photo_stack_interaction_lock);
        let box_upd = ctx.widgets.messages_box.downgrade();
        swipe.connect_drag_update(move |_, offset_x, offset_y| {
            let Some(msg_box) = box_upd.upgrade() else {
                return;
            };
            let allowed = latch_upd.borrow().current().unwrap_or(false) && !lock_upd.get();
            if !allowed {
                msg_box.remove_css_class("mumbo-timeline-reveal-time");
                return;
            }
            if offset_x <= -24.0 && offset_x.abs() > offset_y.abs() * 1.2 {
                msg_box.add_css_class("mumbo-timeline-reveal-time");
            } else if offset_x >= -8.0 {
                msg_box.remove_css_class("mumbo-timeline-reveal-time");
            }
        });
        let latch_end = Rc::clone(&swipe_latch);
        let box_end = ctx.widgets.messages_box.downgrade();
        swipe.connect_drag_end(move |_, _, _| {
            latch_end.borrow_mut().reset();
            if let Some(msg_box) = box_end.upgrade() {
                msg_box.remove_css_class("mumbo-timeline-reveal-time");
            }
        });
        let latch_cancel = Rc::clone(&swipe_latch);
        let box_cancel = ctx.widgets.messages_box.downgrade();
        swipe.connect_cancel(move |_, _| {
            latch_cancel.borrow_mut().reset();
            if let Some(msg_box) = box_cancel.upgrade() {
                msg_box.remove_css_class("mumbo-timeline-reveal-time");
            }
        });
        ctx.widgets.messages_scroll.add_controller(swipe);
    }

    // Floating glass scroll-to-bottom button visibility, resize hardening, scroll settle & click handler.
    {
        let adj = ctx.widgets.messages_scroll.vadjustment();
        let ctx_val = Rc::clone(&ctx);
        // Viewport height and bottom lock before the latest adjustment change.
        let resting = Rc::new(Cell::new((0.0_f64, false)));
        let resting_val = Rc::clone(&resting);
        adj.connect_value_changed(move |adj| {
            let locked = is_locked_to_bottom(adj.upper(), adj.value(), adj.page_size());
            resting_val.set((resting_val.get().0, locked));
            sync_timeline_scroll_position(&ctx_val);
        });
        let ctx_chg = Rc::clone(&ctx);
        adj.connect_changed(move |adj| {
            let (last_page_size, was_locked) = resting.get();
            let page_size = adj.page_size();
            // Keep the newest message in view when the composer grows over it.
            if was_locked && page_size < last_page_size {
                let adj = adj.clone();
                let ctx_idle = Rc::clone(&ctx_chg);
                glib::idle_add_local_once(move || {
                    adj.set_value((adj.upper() - adj.page_size()).max(0.0));
                    sync_timeline_scroll_position(&ctx_idle);
                });
                resting.set((page_size, true));
            } else {
                let locked = is_locked_to_bottom(adj.upper(), adj.value(), page_size);
                resting.set((page_size, locked));
            }
            sync_timeline_scroll_position(&ctx_chg);
        });
        let ctx_upper = Rc::clone(&ctx);
        adj.connect_notify_local(Some("upper"), move |_, _| {
            sync_timeline_scroll_position(&ctx_upper);
        });
        let ctx_page = Rc::clone(&ctx);
        adj.connect_notify_local(Some("page-size"), move |_, _| {
            sync_timeline_scroll_position(&ctx_page);
        });
        // Re-verify button auto-hide once scroll inertia settles.
        let scroll_settle =
            gtk::EventControllerScroll::new(gtk::EventControllerScrollFlags::VERTICAL);
        let ctx_settle = Rc::clone(&ctx);
        scroll_settle.connect_scroll_end(move |_| {
            sync_timeline_scroll_position(&ctx_settle);
        });
        ctx.widgets.messages_scroll.add_controller(scroll_settle);

        let ctx_stb = Rc::clone(&ctx);
        ctx.widgets.scroll_to_bottom_btn.connect_clicked(move |_| {
            scroll_messages_to_bottom(&ctx_stb);
        });
    }

    // 3-dot typing indicator Cairo draw function (static 0.45 opacity under reduced motion).
    {
        let ctx_typing = Rc::clone(&ctx);
        ctx.widgets
            .typing_dots_area
            .set_draw_func(move |_area, cr, width, height| {
                let reduced = !animations_enabled();
                let is_dark = ctx_typing.widgets.window.has_css_class("mumbo-dark");
                let (r, g, b) = if is_dark {
                    (0.96, 0.96, 0.97)
                } else {
                    (0.11, 0.11, 0.12)
                };
                let time_sec = if reduced {
                    0.0
                } else {
                    let now = glib::monotonic_time();
                    let start = ctx_typing.typing_phase_start.get().unwrap_or(now);
                    (now - start).max(0) as f64 / 1_000_000.0
                };
                let total_w = TYPING_DOT_DIAMETER * 3.0 + TYPING_DOT_SPACING * 2.0;
                let start_x = ((f64::from(width) - total_w) * 0.5).max(0.0);
                let base_y = f64::from(height) * 0.5 + 1.5;
                let radius = TYPING_DOT_DIAMETER * 0.5;
                for idx in 0..3 {
                    let cx =
                        start_x + radius + idx as f64 * (TYPING_DOT_DIAMETER + TYPING_DOT_SPACING);
                    let cy = base_y + typing_dot_offset(idx, time_sec, reduced);
                    let alpha = typing_dot_opacity(idx, time_sec, reduced);
                    cr.set_source_rgba(r, g, b, alpha);
                    cr.arc(cx, cy, radius, 0.0, 2.0 * std::f64::consts::PI);
                    let _ = cr.fill();
                }
            });
    }

    wire_ptt_window_events(&window, &ctx);
    window.present();

    if launch_snapshot.should_enter_safe_mode {
        let ctx_safe = Rc::clone(&ctx);
        let ctx_cont = Rc::clone(&ctx);
        let count = launch_snapshot.unclean_exit_count;
        present_safe_mode_recovery_dialog(
            window.upcast_ref::<gtk::Window>(),
            &ctx.updater_controller,
            &launch_snapshot,
            reader_locale,
            window.has_css_class("mumbo-dark"),
            move || {
                ctx_safe.startup_crash_guard.mark_safe_mode_entered();
                ctx_safe.updater_controller.set_crash_context(true, count);
                let msg = match ctx_safe.reader_locale {
                    ReaderLocale::ZhHans => "已进入安全模式；Secret Service 凭据已保留。",
                    ReaderLocale::En => {
                        "Safe Mode active; Secret Service credentials are preserved."
                    }
                };
                ctx_safe.widgets.toast_banner.show(msg, ToastSeverity::Info);
                ctx_safe.updater_controller.start_periodic_checks();
            },
            move || {
                ctx_cont
                    .startup_crash_guard
                    .acknowledge_and_reset_for_normal_launch();
                ctx_cont.updater_controller.set_crash_context(false, 0);
                schedule_stability_timer(&ctx_cont);
                ctx_cont.updater_controller.start_periodic_checks();
            },
        );
    } else {
        schedule_stability_timer(&ctx);
        ctx.updater_controller.start_periodic_checks();
    }
}

fn schedule_stability_timer(ctx: &Rc<UiContext>) {
    cancel_stability_timer(ctx);
    let ctx_weak = Rc::downgrade(ctx);
    let id = glib::timeout_add_local_once(
        Duration::from_secs(DEFAULT_STABILITY_WINDOW_SECS),
        move || {
            if let Some(ctx) = ctx_weak.upgrade() {
                ctx.stability_timer.borrow_mut().take();
                ctx.startup_crash_guard.mark_launch_stabilized();
            }
        },
    );
    *ctx.stability_timer.borrow_mut() = Some(id);
}

fn cancel_stability_timer(ctx: &UiContext) {
    if let Some(id) = ctx.stability_timer.borrow_mut().take() {
        id.remove();
    }
}

fn wire_ptt_window_events(window: &adw::ApplicationWindow, ctx: &Rc<UiContext>) {
    let key_controller = gtk::EventControllerKey::new();

    let ctx_press = Rc::clone(ctx);
    key_controller.connect_key_pressed(move |_, keyval, _, mods| {
        let Some(name) = keyval.name() else {
            return glib::Propagation::Proceed;
        };
        let ctrl = mods.contains(gtk::gdk::ModifierType::CONTROL_MASK);
        let shift = mods.contains(gtk::gdk::ModifierType::SHIFT_MASK);
        let alt = mods.contains(gtk::gdk::ModifierType::ALT_MASK);
        let super_key = mods.contains(gtk::gdk::ModifierType::SUPER_MASK);
        let snapshot = if let Ok(mut state) = ctx_press.session.lock() {
            if state
                .ptt_hotkey()
                .matches_press(name.as_str(), ctrl, shift, alt, super_key)
            {
                let _ = state.handle_ptt_key_event(PttSource::WindowFocus, true);
                Some(state.snapshot())
            } else {
                None
            }
        } else {
            None
        };
        if let Some(snap) = snapshot {
            apply_snapshot(&ctx_press, snap);
        }
        glib::Propagation::Proceed
    });

    let ctx_release = Rc::clone(ctx);
    key_controller.connect_key_released(move |_, keyval, _, _| {
        let Some(name) = keyval.name() else {
            return;
        };
        let snapshot = if let Ok(mut state) = ctx_release.session.lock() {
            if state.ptt_hotkey().matches_release(name.as_str()) {
                let _ = state.handle_ptt_key_event(PttSource::WindowFocus, false);
                Some(state.snapshot())
            } else {
                None
            }
        } else {
            None
        };
        if let Some(snap) = snapshot {
            apply_snapshot(&ctx_release, snap);
        }
    });

    window.add_controller(key_controller);

    // Force PTT release on focus loss when operating in WindowFocusFallback mode,
    // refresh static glass surfaces for `:backdrop` active/inactive state,
    // and gate Welcome Hub / in-channel 1 s health loops to foreground active state.
    let ctx_focus = Rc::clone(ctx);
    window.connect_is_active_notify(move |win| {
        if let Ok(mut state) = ctx_focus.session.lock() {
            state.set_window_active(win.is_active());
        }
        sync_static_glass_surfaces(&ctx_focus, animations_enabled());
        if win.is_active() {
            sync_welcome_probe_lifecycle(&ctx_focus);
            sync_in_channel_health_lifecycle(&ctx_focus);
            ctx_focus.updater_controller.check_for_updates_if_stale();
            return;
        }
        cancel_welcome_probe_timers(&ctx_focus);
        cancel_in_channel_health_timer(&ctx_focus);
        let snapshot = if let Ok(mut state) = ctx_focus.session.lock() {
            state.invalidate_all_server_probes();
            let _ = state.handle_window_focus_lost();
            Some(state.snapshot())
        } else {
            None
        };
        if let Some(snap) = snapshot {
            apply_snapshot(&ctx_focus, snap);
        }
    });

    let ctx_wmap = Rc::downgrade(ctx);
    window.connect_map(move |_| {
        let Some(ctx) = ctx_wmap.upgrade() else {
            return;
        };
        sync_welcome_probe_lifecycle(&ctx);
        sync_in_channel_health_lifecycle(&ctx);
    });

    let ctx_wunmap = Rc::downgrade(ctx);
    window.connect_unmap(move |_| {
        let Some(ctx) = ctx_wunmap.upgrade() else {
            return;
        };
        cancel_welcome_probe_timers(&ctx);
        cancel_in_channel_health_timer(&ctx);
        let _ = ctx
            .session
            .lock()
            .map(|mut guard| guard.invalidate_all_server_probes());
    });

    let ctx_wvis = Rc::downgrade(ctx);
    window.connect_notify_local(Some("visible"), move |win, _| {
        let Some(ctx) = ctx_wvis.upgrade() else {
            return;
        };
        if win.is_visible() {
            sync_welcome_probe_lifecycle(&ctx);
            sync_in_channel_health_lifecycle(&ctx);
        } else {
            cancel_welcome_probe_timers(&ctx);
            cancel_in_channel_health_timer(&ctx);
            let _ = ctx
                .session
                .lock()
                .map(|mut guard| guard.invalidate_all_server_probes());
        }
    });
}

fn install_css_provider() {
    let provider = gtk::CssProvider::new();
    provider.load_from_string(&format!(
        "{NEOMUMBLE_CSS}\n{LIVE_STAGE_CSS}\n{LIQUID_GLASS_CSS}\n{UPDATE_VIEW_CSS}"
    ));
    if let Some(display) = gdk::Display::default() {
        gtk::style_context_add_provider_for_display(
            &display,
            &provider,
            gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
        );
    }
}

fn sync_static_glass_surfaces(ctx: &Rc<UiContext>, animations_on: bool) {
    let surfaces = ctx.static_glass_surfaces.borrow().clone();
    for surface in surfaces {
        surface.sync_animations(animations_on);
    }
    sync_liquid_glass_classes(
        &ctx.widgets.mention_popover_card,
        animations_on,
        SurfaceRole::StaticChrome,
    );
}

fn animations_enabled() -> bool {
    gtk::Settings::default()
        .map(|s| s.is_gtk_enable_animations())
        .unwrap_or(true)
}

fn configure_auto_hide_revealer(revealer: &gtk::Revealer, transition: gtk::RevealerTransitionType) {
    revealer.set_transition_type(transition);
    revealer.set_reveal_child(false);
    revealer.set_visible(false);
    revealer.connect_child_revealed_notify(|r| {
        if !r.reveals_child() && !r.is_child_revealed() {
            r.set_visible(false);
        }
    });
}

fn set_revealer_visible(revealer: &gtk::Revealer, visible: bool, base_duration_ms: u32) {
    let duration = effective_motion_duration_ms(base_duration_ms, animations_enabled());
    revealer.set_transition_duration(duration);
    if visible {
        if !revealer.is_visible() {
            revealer.set_visible(true);
        }
        if !revealer.reveals_child() {
            revealer.set_reveal_child(true);
        }
    } else {
        if revealer.reveals_child() {
            revealer.set_reveal_child(false);
        }
        if duration == 0 && revealer.is_visible() {
            revealer.set_visible(false);
        }
    }
}

fn show_composer_notice(ctx: &Rc<UiContext>, text: &str) {
    if let Some(prev) = ctx.composer_notice_timer.borrow_mut().take() {
        prev.remove();
    }
    ctx.widgets.composer_notice_label.set_text(text);
    set_revealer_visible(
        &ctx.widgets.composer_notice_revealer,
        true,
        MOTION_BANNER_SLIDE_MS,
    );
    let ctx_weak = Rc::downgrade(ctx);
    let source = glib::timeout_add_local_once(Duration::from_secs(4), move || {
        if let Some(ctx) = ctx_weak.upgrade() {
            let _ = ctx.composer_notice_timer.borrow_mut().take();
            set_revealer_visible(
                &ctx.widgets.composer_notice_revealer,
                false,
                MOTION_BANNER_SLIDE_MS,
            );
        }
    });
    *ctx.composer_notice_timer.borrow_mut() = Some(source);
}

fn clear_composer_notice(ctx: &Rc<UiContext>) {
    if let Some(prev) = ctx.composer_notice_timer.borrow_mut().take() {
        prev.remove();
    }
    set_revealer_visible(
        &ctx.widgets.composer_notice_revealer,
        false,
        MOTION_BANNER_SLIDE_MS,
    );
}

fn sync_reduced_motion_class<W: WidgetExt>(window: &W, animations_on: bool) {
    if animations_on {
        window.remove_css_class("mumbo-reduced-motion");
    } else {
        window.add_css_class("mumbo-reduced-motion");
    }
}

fn initiate_channel_switch(ctx: &Rc<UiContext>, channel_id: String) {
    let optimistic = match ctx.session.lock() {
        Ok(mut guard) => {
            if guard.api_client().is_none() || guard.active_bookmark().is_none() {
                return;
            }
            if guard
                .channels()
                .iter()
                .find(|c| c.id == channel_id)
                .is_some_and(|c| !channel_is_enterable(c))
            {
                return;
            }
            if guard.switch_status().phase.is_in_flight()
                && guard.switch_status().target_channel_id.as_deref() == Some(channel_id.as_str())
            {
                return;
            }
            let gen = guard.begin_channel_switch(&channel_id);
            let epoch = guard.connection_epoch();
            let snapshot = guard.snapshot();
            (gen, epoch, snapshot)
        }
        Err(_) => return,
    };
    let (gen, epoch, snapshot) = optimistic;
    cancel_deferred_post_join_refreshes(ctx);
    ctx.attachment_cache.clear_for_channel_switch();
    ctx.texture_cache.clear_for_channel_switch();
    clear_corner_tail_cache();
    ctx.timeline_cache.borrow_mut().keys.clear();
    ctx.timeline_cache.borrow_mut().rows.clear();
    *ctx.last_cache_channel_id.borrow_mut() = snapshot.selected_channel_id.clone();
    ctx.last_rendered_msg_sig.borrow_mut().clear();
    // 0ms optimistic UI feedback before HTTP join token fetch begins.
    apply_snapshot(ctx, snapshot);

    let stage_signal = Arc::clone(&ctx.switch_stage);
    spawn_background_task(ctx, move |session, tx| {
        let (client, identity, display_name, auth_bearer, preferred_mix_mode) = match session.lock()
        {
            Ok(mut g) => {
                if g.connection_epoch() != epoch || !g.is_switch_generation_current(gen) {
                    return;
                }
                let Some(c) = g.api_client() else {
                    return;
                };
                let bearer = match g.current_auth_access_token() {
                    Ok(tok) => tok,
                    Err(err) => {
                        if err.is_transient_lock() {
                            let scope = g.capture_auth_scope();
                            g.mark_credential_store_locked(&scope);
                        }
                        let msg = if err.is_transient_lock() {
                            "Credential storage is locked. Unlock it before joining.".to_string()
                        } else {
                            "Unable to read stored credentials.".to_string()
                        };
                        if g.fail_channel_switch(gen, &msg) {
                            let _ = tx.send(UiUpdate {
                                snapshot: g.snapshot(),
                                toast: Some(ToastMessage::plain(
                                    "Switch failed",
                                    msg,
                                    ToastSeverity::Error,
                                )),
                            });
                        }
                        return;
                    }
                };
                let id = g
                    .effective_local_identity()
                    .map(str::to_string)
                    .unwrap_or_default();
                let display = g
                    .effective_local_display_name()
                    .map(str::to_string)
                    .unwrap_or_else(|| id.clone());
                let mode = g.preferred_downlink_audio_mode();
                (c, id, display, bearer, mode)
            }
            Err(_) => return,
        };
        let (token_res, token_mint_ms, _prep_res) = std::thread::scope(|scope| {
            let session_ref = &session;
            let prep_handle = scope.spawn(move || {
                if let Ok(mut g) = session_ref.lock() {
                    if g.connection_epoch() == epoch && g.is_switch_generation_current(gen) {
                        return Some(g.prepare_audio_for_join());
                    }
                }
                None
            });
            let tok_start = Instant::now();
            let tok = client.request_join_token_with_timing_and_routing(
                &channel_id,
                &JoinTokenRequest {
                    identity,
                    display_name,
                    metadata: String::new(),
                    password: None,
                    passphrase: None,
                    preferred_audio_mix_mode: Some(preferred_mix_mode),
                },
                auth_bearer.as_deref(),
            );
            let tok_ms = tok_start.elapsed().as_millis() as u64;
            let prep = prep_handle.join().ok().flatten();
            (tok, tok_ms, prep)
        });
        if token_res.is_ok() {
            stage_signal.advance(gen, SwitchStage::TokenReceived);
        }
        let (ready_update, should_enable_tx) = match session.lock() {
            Ok(mut guard) => {
                if guard.connection_epoch() != epoch || !guard.is_switch_generation_current(gen) {
                    return;
                }
                match token_res {
                    Ok((token, routing, server_timing)) => {
                        stage_signal.advance(gen, SwitchStage::TransportReady);
                        guard.record_server_timing(server_timing, token_mint_ms);
                        stage_signal.advance(gen, SwitchStage::ConnectingMedia);
                        match guard.apply_join_token_with_routing_for_generation(
                            gen,
                            &channel_id,
                            &token,
                            &routing,
                        ) {
                            Ok(true) => (
                                UiUpdate {
                                    snapshot: guard.snapshot(),
                                    toast: guard.take_latest_toast(),
                                },
                                true,
                            ),
                            Ok(false) => return,
                            Err(err) => (
                                UiUpdate {
                                    snapshot: guard.snapshot(),
                                    toast: Some(ToastMessage::plain(
                                        "Switch failed",
                                        sanitize_switch_error(&err.to_string()),
                                        ToastSeverity::Error,
                                    )),
                                },
                                false,
                            ),
                        }
                    }
                    Err(err) => {
                        let redacted = sanitize_switch_error(&err.to_string());
                        if !guard.fail_channel_switch(gen, &redacted) {
                            return;
                        }
                        (
                            UiUpdate {
                                snapshot: guard.snapshot(),
                                toast: Some(ToastMessage::plain(
                                    "Switch failed",
                                    redacted,
                                    ToastSeverity::Error,
                                )),
                            },
                            false,
                        )
                    }
                }
            }
            Err(_) => return,
        };
        let _ = tx.send(ready_update);
        if should_enable_tx {
            let followup = match session.lock() {
                Ok(mut guard) => {
                    match guard.enable_post_connect_transmit_for_generation(epoch, gen) {
                        Ok(true) => Some(UiUpdate {
                            snapshot: guard.snapshot(),
                            toast: None,
                        }),
                        Ok(false) => None,
                        Err(err) => Some(UiUpdate {
                            snapshot: guard.snapshot(),
                            toast: guard.take_latest_toast().or_else(|| {
                                Some(ToastMessage::plain(
                                    "Microphone failed",
                                    sanitize_switch_error(&err.to_string()),
                                    ToastSeverity::Warning,
                                ))
                            }),
                        }),
                    }
                }
                Err(_) => None,
            };
            if let Some(update) = followup {
                let _ = tx.send(update);
            }
        }
    });
}

fn sync_appearance_class<W: WidgetExt>(window: &W, mode: AppearanceMode) {
    let style_mgr = adw::StyleManager::default();
    let desired = match mode {
        AppearanceMode::System => adw::ColorScheme::Default,
        AppearanceMode::Light => adw::ColorScheme::ForceLight,
        AppearanceMode::Dark => adw::ColorScheme::ForceDark,
    };
    if style_mgr.color_scheme() != desired {
        style_mgr.set_color_scheme(desired);
    }
    let is_dark = match mode {
        AppearanceMode::System => style_mgr.is_dark(),
        AppearanceMode::Light => false,
        AppearanceMode::Dark => true,
    };
    if is_dark {
        window.remove_css_class("mumbo-light");
        window.add_css_class("mumbo-dark");
    } else {
        window.remove_css_class("mumbo-dark");
        window.add_css_class("mumbo-light");
    }
}

fn wire_app_actions(app: &adw::Application, ctx: &Rc<UiContext>) {
    let mute_action = gio::SimpleAction::new("toggle-mute", None);
    let ctx_m = Rc::clone(ctx);
    mute_action.connect_activate(move |_, _| {
        spawn_session_task(&ctx_m, |state| {
            let _ = state.toggle_mute()?;
            Ok(())
        });
    });
    app.add_action(&mute_action);
    app.set_accels_for_action("app.toggle-mute", &["<Ctrl><Shift>m"]);

    let deafen_action = gio::SimpleAction::new("toggle-deafen", None);
    let ctx_d = Rc::clone(ctx);
    deafen_action.connect_activate(move |_, _| {
        spawn_session_task(&ctx_d, |state| {
            let _ = state.toggle_deafen()?;
            Ok(())
        });
    });
    app.add_action(&deafen_action);
    app.set_accels_for_action("app.toggle-deafen", &["<Ctrl><Shift>d"]);

    let prefs_action = gio::SimpleAction::new("preferences", None);
    let ctx_p = Rc::clone(ctx);
    prefs_action.connect_activate(move |_, _| {
        present_preferences_window(&ctx_p, PreferencesTab::General);
    });
    app.add_action(&prefs_action);
    app.set_accels_for_action("app.preferences", &["<Ctrl>comma"]);

    let focus_search_action = gio::SimpleAction::new("focus-search", None);
    let ctx_fs = Rc::clone(ctx);
    focus_search_action.connect_activate(move |_, _| {
        ctx_fs.search_state.borrow_mut().activate_shortcut();
        sync_sidebar_search_visibility(&ctx_fs);
        ctx_fs.widgets.search_entry.grab_focus();
    });
    app.add_action(&focus_search_action);
    app.set_accels_for_action("app.focus-search", &["<Ctrl>f"]);

    let open_action = gio::SimpleAction::new(
        "open-conversation",
        Some(&<(String, String, String)>::static_variant_type()),
    );
    let ctx_open = Rc::clone(ctx);
    open_action.connect_activate(move |_, parameter| {
        let target = parameter
            .and_then(|value| value.get())
            .and_then(MessageAlertTarget::from_action_target);
        if let Some(target) = target {
            open_message_alert(&ctx_open, &target);
        }
    });
    app.add_action(&open_action);

    let quit_action = gio::SimpleAction::new("quit", None);
    let ctx_q = Rc::clone(ctx);
    let app_q = app.clone();
    quit_action.connect_activate(move |_, _| {
        ctx_q.quitting.set(true);
        cancel_stability_timer(&ctx_q);
        ctx_q.updater_controller.stop_periodic_checks();
        ctx_q.startup_crash_guard.record_clean_shutdown();
        cancel_deferred_post_join_refreshes(&ctx_q);
        cancel_switch_progress_timer(&ctx_q);
        stop_active_sse(&ctx_q.sse_stop);
        cancel_typing_timers(&ctx_q);
        ctx_q.typing_emitter.borrow_mut().on_disconnect();
        let maybe_mixer = ctx_q.mixer_widgets.borrow_mut().take();
        if let Some(mw) = maybe_mixer {
            mw.window.close();
        }
        if let Ok(mut guard) = ctx_q.session.lock() {
            let _ = guard.force_stop_local_mic_preview();
            let _ = guard.force_release_ptt(PttReleaseReason::Teardown);
            let _ = guard.disconnect();
        }
        if let Some(mut tray) = ctx_q.tray.borrow_mut().take() {
            tray.unregister();
        }
        app_q.quit();
    });
    app.add_action(&quit_action);
    app.set_accels_for_action("app.quit", &["<Ctrl>q"]);
}

fn make_overflow_menu_button(label: &str, destructive: bool) -> gtk::Button {
    let lbl = gtk::Label::new(Some(label));
    lbl.set_xalign(0.0);
    let btn = gtk::Button::new();
    btn.set_child(Some(&lbl));
    btn.add_css_class("flat");
    btn.add_css_class("mumbo-menu-item");
    if destructive {
        btn.add_css_class("destructive-action");
    }
    btn
}

#[allow(clippy::too_many_arguments)]
fn wire_signals(
    ctx: &Rc<UiContext>,
    connect_button: &gtk::Button,
    save_bookmark_button: &gtk::Button,
    welcome_refresh_button: &gtk::Button,
    create_button: &gtk::Button,
    search_entry: &gtk::SearchEntry,
    mixer_menu_button: &gtk::Button,
    preferences_menu_button: &gtk::Button,
    about_menu_button: &gtk::Button,
    server_info_button: &gtk::Button,
    more_popover: &gtk::Popover,
    plus_go_live_item: &gtk::Button,
    plus_send_image_item: &gtk::Button,
    plus_send_file_item: &gtk::Button,
    plus_popover: &gtk::Popover,
) {
    // Audio Mixer action inside the titlebar overflow menu.
    let ctx_mx = Rc::clone(ctx);
    let pop_mx = more_popover.clone();
    mixer_menu_button.connect_clicked(move |_| {
        pop_mx.popdown();
        present_audio_mixer_window(&ctx_mx);
    });

    // Go Live action inside the titlebar overflow menu (keeps #474 headerbar minimal).
    let ctx_gl = Rc::clone(ctx);
    let pop_gl = more_popover.clone();
    ctx.widgets.go_live_menu_button.connect_clicked(move |_| {
        pop_gl.popdown();
        open_go_live_dialog(&ctx_gl);
    });

    // Preferences action inside the titlebar overflow menu.
    let ctx_p = Rc::clone(ctx);
    let pop_pref = more_popover.clone();
    preferences_menu_button.connect_clicked(move |_| {
        pop_pref.popdown();
        present_preferences_window(&ctx_p, PreferencesTab::General);
    });

    // About & Updates action inside the titlebar overflow menu.
    let ctx_about = Rc::clone(ctx);
    let pop_about = more_popover.clone();
    about_menu_button.connect_clicked(move |_| {
        pop_about.popdown();
        present_preferences_window(&ctx_about, PreferencesTab::About);
    });

    // Create Channel action inside the titlebar overflow menu.
    let ctx_new_ch = Rc::clone(ctx);
    let pop_new_ch = more_popover.clone();
    ctx.widgets
        .create_channel_menu_button
        .connect_clicked(move |_| {
            pop_new_ch.popdown();
            ctx_new_ch
                .widgets
                .sidebar_stack
                .set_visible_child_name("channels");
            ctx_new_ch.widgets.new_channel_entry.grab_focus();
        });

    // Connection Stats & Server Info action inside the titlebar More popover.
    let ctx_info = Rc::clone(ctx);
    let pop_info = more_popover.clone();
    server_info_button.connect_clicked(move |_| {
        pop_info.popdown();
        present_connection_stats_window(&ctx_info);
    });

    // Manual Refresh button on the Welcome Hub header (deduplicated per normalized URL).
    let ctx_probe_ref = Rc::downgrade(ctx);
    welcome_refresh_button.connect_clicked(move |_| {
        let Some(ctx) = ctx_probe_ref.upgrade() else {
            return;
        };
        if ctx.latest_snapshot.borrow().is_connected
            || ctx.welcome_connect_in_flight.load(Ordering::Acquire)
        {
            return;
        }
        let urls = collect_welcome_probe_urls(&ctx);
        spawn_server_probe_targets(&ctx, urls);
    });

    // Debounced Quick Connect URL probe on edit (clears stale pill immediately).
    let ctx_url_edit = Rc::downgrade(ctx);
    let url_entry_weak = ctx.widgets.server_url_entry.downgrade();
    ctx.widgets.server_url_entry.connect_changed(move |_| {
        let Some(ctx) = ctx_url_edit.upgrade() else {
            return;
        };
        let snapshot = ctx.latest_snapshot.borrow().clone();
        sync_quick_connect_status(&ctx, &snapshot);
        let prev = ctx.quick_probe_debounce_timer.borrow_mut().take();
        if let Some(id) = prev {
            id.remove();
        }
        if !should_run_welcome_probes(&ctx) {
            return;
        }
        let Some(entry) = url_entry_weak.upgrade() else {
            return;
        };
        if normalize_probe_url(entry.text().as_str()).is_err() {
            return;
        }
        let ctx_deb = Rc::downgrade(&ctx);
        let entry_deb = entry.downgrade();
        let src_id = glib::timeout_add_local_once(Duration::from_millis(350), move || {
            let Some(ctx) = ctx_deb.upgrade() else {
                return;
            };
            let _ = ctx.quick_probe_debounce_timer.borrow_mut().take();
            if !should_run_welcome_probes(&ctx) {
                return;
            }
            let Some(entry) = entry_deb.upgrade() else {
                return;
            };
            let url = entry.text().to_string();
            spawn_server_probe_targets(&ctx, vec![url]);
        });
        *ctx.quick_probe_debounce_timer.borrow_mut() = Some(src_id);
    });

    // Track Welcome sidebar map/unmap & stack visibility for strict 30 s timer cleanup.
    let ctx_wmap = Rc::downgrade(ctx);
    ctx.widgets.welcome_sidebar.connect_map(move |_| {
        let Some(ctx) = ctx_wmap.upgrade() else {
            return;
        };
        ctx.welcome_sidebar_mapped.set(true);
        sync_welcome_probe_lifecycle(&ctx);
    });

    let ctx_wunmap = Rc::downgrade(ctx);
    ctx.widgets.welcome_sidebar.connect_unmap(move |_| {
        let Some(ctx) = ctx_wunmap.upgrade() else {
            return;
        };
        ctx.welcome_sidebar_mapped.set(false);
        cancel_welcome_probe_timers(&ctx);
        let _ = ctx
            .session
            .lock()
            .map(|mut guard| guard.invalidate_all_server_probes());
    });

    let ctx_stack = Rc::downgrade(ctx);
    ctx.widgets
        .sidebar_stack
        .connect_visible_child_name_notify(move |stack| {
            let Some(ctx) = ctx_stack.upgrade() else {
                return;
            };
            if stack.visible_child_name().as_deref() == Some("welcome") {
                sync_welcome_probe_lifecycle(&ctx);
            } else {
                cancel_welcome_probe_timers(&ctx);
                let _ = ctx
                    .session
                    .lock()
                    .map(|mut guard| guard.invalidate_all_server_probes());
            }
        });

    // Quick Connect Guest / Account mode switch (always clears ephemeral password).
    let ctx_qm = Rc::clone(ctx);
    ctx.widgets
        .quick_mode_guest_btn
        .connect_toggled(move |btn| {
            if !btn.is_active() {
                return;
            }
            ctx_qm.widgets.quick_password_entry.set_text("");
            ctx_qm.widgets.identity_entry.set_visible(true);
            ctx_qm.widgets.quick_username_entry.set_visible(false);
            ctx_qm.widgets.quick_password_entry.set_visible(false);
            ctx_qm.widgets.quick_display_name_entry.set_visible(false);
            ctx_qm.widgets.quick_remember_check.set_visible(false);
        });
    let ctx_qa = Rc::clone(ctx);
    ctx.widgets
        .quick_mode_account_btn
        .connect_toggled(move |btn| {
            if !btn.is_active() {
                return;
            }
            ctx_qa.widgets.quick_password_entry.set_text("");
            ctx_qa.widgets.identity_entry.set_visible(false);
            ctx_qa.widgets.quick_username_entry.set_visible(true);
            ctx_qa.widgets.quick_password_entry.set_visible(true);
            ctx_qa.widgets.quick_display_name_entry.set_visible(true);
            ctx_qa.widgets.quick_remember_check.set_visible(true);
        });
    let ctx_qr = Rc::clone(ctx);
    ctx.widgets
        .quick_remember_check
        .connect_toggled(move |chk| {
            if chk.is_active() || !ctx_qr.widgets.quick_mode_account_btn.is_active() {
                return;
            }
            let base_url = ctx_qr.widgets.server_url_entry.text().trim().to_string();
            let username = normalized_username(&ctx_qr.widgets.quick_username_entry.text());
            if base_url.is_empty() || username.is_empty() {
                return;
            }
            if let Ok(mut state) = ctx_qr.session.lock() {
                let _ =
                    state.delete_account_password_if_unreferenced(&base_url, Some(&username), None);
                let snap = state.snapshot();
                drop(state);
                apply_snapshot(&ctx_qr, snap);
            }
        });

    // Save bookmark button (never stores secrets in bookmarks.json).
    let ctx_b = Rc::clone(ctx);
    save_bookmark_button.connect_clicked(move |_| {
        let base_url = ctx_b.widgets.server_url_entry.text().trim().to_string();
        if base_url.is_empty() {
            return;
        }
        let label = ctx_b.widgets.bookmark_name_entry.text().trim().to_string();
        let name = if label.is_empty() {
            base_url.clone()
        } else {
            label
        };
        let is_account = ctx_b.widgets.quick_mode_account_btn.is_active();
        let (bookmark, ephemeral_pw) = if is_account {
            let username = normalized_username(&ctx_b.widgets.quick_username_entry.text());
            if username.is_empty() {
                ctx_b.widgets.toast_banner.show(
                    "Username required: Enter an account username before saving.",
                    ToastSeverity::Warning,
                );
                return;
            }
            let display_raw = ctx_b
                .widgets
                .quick_display_name_entry
                .text()
                .trim()
                .to_string();
            let display_name = if display_raw.is_empty() || display_raw.starts_with("usr_") {
                username.clone()
            } else {
                display_raw
            };
            let remember = ctx_b.widgets.quick_remember_check.is_active();
            let pw = ctx_b.widgets.quick_password_entry.text().to_string();
            ctx_b.widgets.quick_password_entry.set_text("");
            (
                ServerBookmark {
                    id: format!("{base_url}#account:{username}"),
                    name,
                    base_url,
                    identity: username.clone(),
                    display_name,
                    auth_mode: BookmarkAuthMode::Account,
                    saved_username: Some(username),
                    remember_password: remember,
                },
                Some(pw),
            )
        } else {
            let identity = ctx_b.widgets.identity_entry.text().trim().to_string();
            let display_name = if identity.is_empty() {
                "linux-user".to_string()
            } else {
                identity.clone()
            };
            (
                ServerBookmark {
                    id: format!("{base_url}#{display_name}"),
                    name,
                    base_url,
                    identity: display_name.clone(),
                    display_name,
                    auth_mode: BookmarkAuthMode::Guest,
                    saved_username: None,
                    remember_password: false,
                },
                None,
            )
        };
        let mut pw_warn: Option<String> = None;
        if let Ok(mut state) = ctx_b.session.lock() {
            let url_for_pw = bookmark.base_url.clone();
            let user_for_pw = bookmark.effective_username();
            let remember_for_pw = bookmark.remember_password;
            state.add_or_update_bookmark(bookmark);
            if let (Some(user), Some(pw)) = (user_for_pw, ephemeral_pw) {
                if remember_for_pw && !pw.is_empty() {
                    if let Err(err) =
                        state.save_remembered_account_password(&url_for_pw, &user, &pw)
                    {
                        pw_warn = Some(credential_save_failure_notice(&err));
                    }
                }
            }
            let snapshot = state.snapshot();
            drop(state);
            apply_snapshot(&ctx_b, snapshot);
            if let Some(msg) = pw_warn {
                ctx_b
                    .widgets
                    .toast_banner
                    .show(&msg, ToastSeverity::Warning);
            }
        }
    });

    // Connect button (Account mode authenticates BEFORE joining; Guest never wipes passwords).
    let ctx_c = Rc::clone(ctx);
    connect_button.connect_clicked(move |_| {
        let base_url = ctx_c.widgets.server_url_entry.text().trim().to_string();
        if base_url.is_empty() {
            return;
        }
        let label = ctx_c.widgets.bookmark_name_entry.text().trim().to_string();
        let name = if label.is_empty() {
            base_url.clone()
        } else {
            label
        };
        if ctx_c.widgets.quick_mode_account_btn.is_active() {
            let username = normalized_username(&ctx_c.widgets.quick_username_entry.text());
            if username.is_empty() {
                ctx_c.widgets.toast_banner.show(
                    "Username required: Enter your account username to sign in.",
                    ToastSeverity::Warning,
                );
                return;
            }
            let pw = ctx_c.widgets.quick_password_entry.text().to_string();
            ctx_c.widgets.quick_password_entry.set_text("");
            let remember = ctx_c.widgets.quick_remember_check.is_active();
            let display_raw = ctx_c
                .widgets
                .quick_display_name_entry
                .text()
                .trim()
                .to_string();
            let display_name = if display_raw.is_empty() || display_raw.starts_with("usr_") {
                username.clone()
            } else {
                display_raw
            };
            let bookmark = ServerBookmark {
                id: format!("{base_url}#account:{username}"),
                name,
                base_url,
                identity: username.clone(),
                display_name,
                auth_mode: BookmarkAuthMode::Account,
                saved_username: Some(username),
                remember_password: remember,
            };
            initiate_connect_with_auth(
                &ctx_c,
                bookmark,
                (!pw.is_empty()).then_some(pw),
                Some(remember),
            );
        } else {
            let identity = ctx_c.widgets.identity_entry.text().trim().to_string();
            let display_name = if identity.is_empty() {
                "linux-user".to_string()
            } else {
                identity.clone()
            };
            let bookmark = ServerBookmark {
                id: format!("{base_url}#{display_name}"),
                name,
                base_url,
                identity: display_name.clone(),
                display_name,
                auth_mode: BookmarkAuthMode::Guest,
                saved_username: None,
                remember_password: false,
            };
            initiate_connect_with_auth(&ctx_c, bookmark, None, None);
        }
    });

    // Disconnect button (overflow menu) and dedicated sidebar Leave Server button
    // share the exact same non-destructive disconnect path (preserves saved creds).
    let ctx_c = Rc::clone(ctx);
    let pop_disc = more_popover.clone();
    ctx.widgets.disconnect_button.connect_clicked(move |_| {
        pop_disc.popdown();
        perform_disconnect_from_ui(&ctx_c);
    });
    let ctx_lv = Rc::clone(ctx);
    ctx.widgets.sidebar_leave_btn.connect_clicked(move |_| {
        perform_disconnect_from_ui(&ctx_lv);
    });

    // Refresh button (non-blocking — never resets or blocks an active switch).
    let ctx_c = Rc::clone(ctx);
    let pop_ref = more_popover.clone();
    ctx.widgets.refresh_button.connect_clicked(move |_| {
        pop_ref.popdown();
        spawn_background_task(&ctx_c, move |session, tx| {
            let (client, epoch, scope_gen, server_key, identity, token, start_ev_seq) =
                match session.lock() {
                    Ok(mut g) => match g.api_client() {
                        Some(c) => {
                            let ep = g.connection_epoch();
                            let sg = g.session_scope_generation();
                            let sk = g.server_key();
                            let id = g.local_identity().map(str::to_string);
                            let tok = g.active_join_token().map(str::to_string);
                            let ev = g.event_sequence_applied();
                            g.set_refreshing(true);
                            let _ = tx.send(UiUpdate {
                                snapshot: g.snapshot(),
                                toast: None,
                            });
                            (c, ep, sg, sk, id, tok, ev)
                        }
                        None => {
                            drop(g);
                            send_result(&session, &tx, Err(SessionError::NotConnected));
                            return;
                        }
                    },
                    Err(_) => return,
                };
            let result = (|| -> Result<(), SessionError> {
                let meta = client.list_channels_with_metadata(token.as_deref())?;
                let presence = client.list_presence().ok();
                let mut guard = match session.lock() {
                    Ok(g) => g,
                    Err(_) => return Ok(()),
                };
                if guard.connection_epoch() != epoch
                    || guard.session_scope_generation() != scope_gen
                    || guard.server_key() != server_key
                    || guard.local_identity().map(str::to_string) != identity
                    || guard.active_join_token().map(str::to_string) != token
                    || guard.event_sequence_applied() != start_ev_seq
                {
                    return Ok(());
                }
                guard.apply_refreshed_channels(meta.channels);
                guard.set_channel_capabilities(meta.capabilities);
                guard.set_channel_node_routing(meta.node_routing);
                guard.set_channel_move_permissions(meta.move_permissions);
                guard.apply_channel_read_summaries(&meta.read_summaries);
                if let Some(p) = presence {
                    guard.apply_refreshed_presence(p);
                }
                Ok(())
            })();
            if let Ok(mut guard) = session.lock() {
                if guard.connection_epoch() == epoch
                    && guard.session_scope_generation() == scope_gen
                    && guard.server_key() == server_key
                    && guard.local_identity().map(str::to_string) == identity
                    && guard.active_join_token().map(str::to_string) == token
                {
                    guard.set_refreshing(false);
                }
            }
            send_result(&session, &tx, result);
        });
    });

    // Search filter (ancestor-preserving filter in state.rs + v3 collapsible capsule).
    let ctx_c = Rc::clone(ctx);
    search_entry.connect_search_changed(move |entry| {
        let query = entry.text().to_string();
        ctx_c.search_state.borrow_mut().set_query(query.clone());
        sync_sidebar_search_visibility(&ctx_c);
        if let Ok(mut state) = ctx_c.session.lock() {
            state.set_search_query(query);
            let snapshot = state.snapshot();
            drop(state);
            apply_snapshot(&ctx_c, snapshot);
        }
    });
    let search_focus = gtk::EventControllerFocus::new();
    let ctx_sf_in = Rc::clone(ctx);
    search_focus.connect_enter(move |_| {
        ctx_sf_in.search_state.borrow_mut().set_focused(true);
        sync_sidebar_search_visibility(&ctx_sf_in);
    });
    let ctx_sf_out = Rc::clone(ctx);
    search_focus.connect_leave(move |_| {
        ctx_sf_out.search_state.borrow_mut().set_focused(false);
        sync_sidebar_search_visibility(&ctx_sf_out);
    });
    search_entry.add_controller(search_focus);
    let search_key = gtk::EventControllerKey::new();
    let ctx_sk = Rc::clone(ctx);
    search_key.connect_key_pressed(move |_, key, _, _| {
        if key == gdk::Key::Escape {
            ctx_sk.search_state.borrow_mut().clear_and_dismiss();
            ctx_sk.widgets.search_entry.set_text("");
            sync_sidebar_search_visibility(&ctx_sk);
            gtk::prelude::GtkWindowExt::set_focus(&ctx_sk.widgets.window, None::<&gtk::Widget>);
            return glib::Propagation::Stop;
        }
        glib::Propagation::Proceed
    });
    search_entry.add_controller(search_key);

    // Switch failure pill Retry & Dismiss buttons.
    let ctx_retry = Rc::clone(ctx);
    ctx.widgets.switch_retry_button.connect_clicked(move |_| {
        let target = ctx_retry
            .latest_snapshot
            .borrow()
            .switch_status
            .target_channel_id
            .clone();
        if let Some(channel_id) = target {
            initiate_channel_switch(&ctx_retry, channel_id);
        }
    });

    let ctx_dismiss = Rc::clone(ctx);
    ctx.widgets.switch_dismiss_button.connect_clicked(move |_| {
        if let Ok(mut state) = ctx_dismiss.session.lock() {
            state.cancel_channel_switch(0);
            let snapshot = state.snapshot();
            drop(state);
            apply_snapshot(&ctx_dismiss, snapshot);
        }
    });

    // Leave voice button.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.leave_button.connect_clicked(move |_| {
        spawn_session_task(&ctx_c, |state| state.leave_channel());
    });

    // Create child channel button.
    let ctx_c = Rc::clone(ctx);
    create_button.connect_clicked(move |_| {
        let name = ctx_c.widgets.new_channel_entry.text().trim().to_string();
        if name.is_empty() {
            return;
        }
        let parent_id = {
            let snap = ctx_c.latest_snapshot.borrow();
            snap.selected_channel_id
                .clone()
                .or_else(|| snap.server_info.as_ref().map(|s| s.root_channel_id.clone()))
                .unwrap_or_else(|| "root".to_string())
        };
        ctx_c.widgets.new_channel_entry.set_text("");
        spawn_background_task(&ctx_c, move |session, tx| {
            let (client, epoch, scope_gen, server_key, identity, token) = match session.lock() {
                Ok(g) => match g.api_client() {
                    Some(c) => (
                        c,
                        g.connection_epoch(),
                        g.session_scope_generation(),
                        g.server_key(),
                        g.local_identity().map(str::to_string),
                        g.active_join_token().map(str::to_string),
                    ),
                    None => {
                        drop(g);
                        send_result(&session, &tx, Err(SessionError::NotConnected));
                        return;
                    }
                },
                Err(_) => return,
            };
            let result = (|| -> Result<(), SessionError> {
                let (created, _routing) =
                    client.create_channel_with_nodes(&CreateChannelWithNodesRequest {
                        base: CreateChannelRequest {
                            parent_id,
                            name,
                            description: String::new(),
                            position: 0,
                            max_users: 0,
                            temporary: false,
                            password: None,
                            allow_screen_share: false,
                            allow_video: false,
                            e2ee_enabled: false,
                            e2ee_mode: "none".to_string(),
                        },
                        voice_node_id: None,
                        stream_node_id: None,
                    })?;
                let meta = client.list_channels_with_metadata(token.as_deref())?;
                let mut guard = match session.lock() {
                    Ok(g) => g,
                    Err(_) => return Ok(()),
                };
                if guard.connection_epoch() != epoch
                    || guard.session_scope_generation() != scope_gen
                    || guard.server_key() != server_key
                    || guard.local_identity().map(str::to_string) != identity
                    || guard.active_join_token().map(str::to_string) != token
                {
                    return Ok(());
                }
                guard.apply_created_channel(created, meta.channels);
                guard.set_channel_capabilities(meta.capabilities);
                guard.set_channel_node_routing(meta.node_routing);
                guard.set_channel_move_permissions(meta.move_permissions);
                guard.apply_channel_read_summaries(&meta.read_summaries);
                Ok(())
            })();
            send_result(&session, &tx, result);
        });
    });

    // Mute toggle.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.mute_button.connect_toggled(move |_| {
        if *ctx_c.syncing_audio.borrow() {
            return;
        }
        spawn_session_task(&ctx_c, |state| {
            let _ = state.toggle_mute()?;
            Ok(())
        });
    });

    // Deafen toggle.
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.deafen_button.connect_toggled(move |_| {
        if *ctx_c.syncing_audio.borrow() {
            return;
        }
        spawn_session_task(&ctx_c, |state| {
            let _ = state.toggle_deafen()?;
            Ok(())
        });
    });

    // Active loopback banner actions (Preferences -> Audio & VAD, Stop).
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.loopback_banner_prefs.connect_clicked(move |_| {
        present_preferences_window(&ctx_c, PreferencesTab::Audio);
    });
    let ctx_c = Rc::clone(ctx);
    ctx.widgets.loopback_banner_stop.connect_clicked(move |_| {
        spawn_session_task(&ctx_c, |state| state.stop_loopback());
    });

    // PTT press-and-hold gesture.
    let ptt_gesture = gtk::GestureClick::new();
    let ctx_press = Rc::clone(ctx);
    ptt_gesture.connect_pressed(move |_, _, _, _| {
        spawn_session_task(&ctx_press, |state| state.set_push_to_talk_active(true));
    });
    let ctx_rel = Rc::clone(ctx);
    ptt_gesture.connect_released(move |_, _, _, _| {
        spawn_session_task(&ctx_rel, |state| state.set_push_to_talk_active(false));
    });
    ctx.widgets.ptt_button.add_controller(ptt_gesture);

    // Consolidated composer left `+` popover actions (Go Live, Send Image, Send File, Streams).
    let ctx_pgl = Rc::clone(ctx);
    let pop_pgl = plus_popover.clone();
    plus_go_live_item.connect_clicked(move |_| {
        pop_pgl.popdown();
        open_go_live_dialog(&ctx_pgl);
    });

    let ctx_psi = Rc::clone(ctx);
    let pop_psi = plus_popover.clone();
    plus_send_image_item.connect_clicked(move |_| {
        pop_psi.popdown();
        open_image_file_dialog(&ctx_psi);
    });

    let ctx_psf = Rc::clone(ctx);
    let pop_psf = plus_popover.clone();
    plus_send_file_item.connect_clicked(move |_| {
        pop_psf.popdown();
        open_generic_file_dialog(&ctx_psf);
    });

    let ctx_pstr = Rc::clone(ctx);
    let pop_pstr = plus_popover.clone();
    ctx.widgets
        .composer_plus_streams_item
        .connect_clicked(move |_| {
            pop_pstr.popdown();
            let ch_id = ctx_pstr
                .latest_snapshot
                .borrow()
                .selected_channel_id
                .clone();
            if let Some(ch) = ch_id {
                fetch_channel_live_streams_async(&ctx_pstr, ch, None);
            }
            open_go_live_dialog(&ctx_pstr);
        });

    // Wire collapsible sidebar DM inbox toggle, + New DM picker, and Back to #<Channel>.
    let ctx_dmt = Rc::clone(ctx);
    ctx.widgets.dm_header_toggle.connect_clicked(move |_| {
        let snap = if let Ok(mut guard) = ctx_dmt.session.lock() {
            let next = !guard.snapshot().dm_section_expanded;
            guard.set_dm_section_expanded(next);
            guard.snapshot()
        } else {
            return;
        };
        apply_snapshot(&ctx_dmt, snap);
    });

    let dm_picker_popover = gtk::Popover::new();
    let ctx_dmn = Rc::clone(ctx);
    ctx.widgets
        .dm_new_button
        .set_popover(Some(&dm_picker_popover));
    dm_picker_popover.connect_show(move |pop| {
        rebuild_dm_picker_popover(&ctx_dmn, pop);
    });

    let ctx_dmb = Rc::clone(ctx);
    ctx.widgets.dm_thread_back_btn.connect_clicked(move |_| {
        close_direct_message_view(&ctx_dmb);
    });

    let ctx_signin_sb = Rc::clone(ctx);
    ctx.widgets.sidebar_sign_in_btn.connect_clicked(move |_| {
        present_account_auth_dialog(&ctx_signin_sb);
    });

    let ctx_signin_dm = Rc::clone(ctx);
    ctx.widgets.dm_guest_banner_btn.connect_clicked(move |_| {
        present_account_auth_dialog(&ctx_signin_dm);
    });

    let ctx_eb_cancel = Rc::clone(ctx);
    ctx.widgets
        .edit_banner_cancel_btn
        .connect_clicked(move |_| {
            if ctx_eb_cancel.editing_message.borrow().is_some() {
                cancel_editing_message(&ctx_eb_cancel, true);
            } else {
                cancel_replying_message(&ctx_eb_cancel, true);
            }
        });

    // Track live IME preedit state so Up-Arrow / Escape never interrupt composition.
    if let Some(text_delegate) = ctx
        .widgets
        .message_entry
        .delegate()
        .and_then(|d| d.downcast::<gtk::Text>().ok())
    {
        let ctx_preedit = Rc::clone(ctx);
        text_delegate.connect_preedit_changed(move |_, preedit| {
            ctx_preedit.composer_preedit_active.set(!preedit.is_empty());
        });
    }

    // Conditional inline send button visibility + live `@` mention autocomplete + typing indicator heartbeats.
    let ctx_chg = Rc::clone(ctx);
    ctx.widgets.message_entry.connect_changed(move |entry| {
        sync_send_button_visibility(&ctx_chg);
        if ctx_chg.syncing_mention_entry.get() {
            return;
        }
        let text = entry.text().to_string();
        let cursor_byte = char_index_to_byte(&text, entry.position());
        let snap = ctx_chg.latest_snapshot.borrow().clone();
        let is_dm = snap.active_direct_target.is_some();
        let users = collect_mention_users(&snap);
        let self_id = snap.local_identity.as_deref();
        ctx_chg.mention_state.borrow_mut().update_from_input(
            &text,
            cursor_byte,
            &users,
            is_dm,
            self_id,
        );
        rebuild_mention_popover(&ctx_chg);

        if snap.is_connected {
            let target = current_typing_target(&snap);
            let now_ms = now_epoch_ms();
            let cmds = ctx_chg.typing_emitter.borrow_mut().on_text_changed(
                target,
                !text.trim().is_empty(),
                now_ms,
            );
            dispatch_typing_commands(&ctx_chg, cmds);
            schedule_typing_heartbeat_tick(&ctx_chg);
        }
    });

    // Focus blur stops active composer typing immediately without duplicate stop calls.
    let entry_focus = gtk::EventControllerFocus::new();
    let ctx_blur = Rc::clone(ctx);
    entry_focus.connect_leave(move |_| {
        let cmds = ctx_blur.typing_emitter.borrow_mut().on_blur();
        dispatch_typing_commands(&ctx_blur, cmds);
        cancel_typing_heartbeat_timer(&ctx_blur);
    });
    ctx.widgets.message_entry.add_controller(entry_focus);

    // Capture-phase key handling: IME > `@` mention popover > quick edit / cancel edit > Ctrl+V paste.
    let paste_ctrl = gtk::EventControllerKey::new();
    paste_ctrl.set_propagation_phase(gtk::PropagationPhase::Capture);
    let ctx_paste = Rc::clone(ctx);
    paste_ctrl.connect_key_pressed(move |_, key, _, mods| {
        let key_name = key.name().map(|s| s.to_string()).unwrap_or_default();
        let has_shift_or_alt = mods.contains(gdk::ModifierType::SHIFT_MASK)
            || mods.contains(gdk::ModifierType::ALT_MASK);
        let has_modifiers = mods.contains(gdk::ModifierType::CONTROL_MASK)
            || mods.contains(gdk::ModifierType::SUPER_MASK)
            || mods.contains(gdk::ModifierType::META_MASK);
        let is_ime_preedit_active = ctx_paste.composer_preedit_active.get();
        let is_composer_empty = ctx_paste.widgets.message_entry.text().is_empty();
        let is_editing = ctx_paste.editing_message.borrow().is_some();
        let is_replying = ctx_paste.replying_message.borrow().is_some();
        let (is_open, cand_count) = {
            let ms = ctx_paste.mention_state.borrow();
            (ms.is_open(), ms.candidates().len())
        };
        let has_pending_attachments = ctx_paste
            .session
            .lock()
            .map(|g| !g.pending_attachments().is_empty())
            .unwrap_or(false);
        let editable_target = {
            let snap = ctx_paste.latest_snapshot.borrow();
            if !is_ime_preedit_active
                && !is_open
                && is_composer_empty
                && !is_editing
                && !is_replying
            {
                resolve_latest_editable_message(
                    snap.current_timeline_messages(),
                    snap.local_identity.as_deref(),
                )
                .cloned()
            } else {
                None
            }
        };
        match decide_composer_key_with_quick_edit(
            &key_name,
            has_modifiers,
            has_shift_or_alt,
            is_ime_preedit_active,
            is_open,
            cand_count,
            is_composer_empty,
            has_pending_attachments,
            is_replying,
            is_editing,
            editable_target.is_some(),
        ) {
            ComposerKeyAction::MoveSelectionUp => {
                ctx_paste.mention_state.borrow_mut().move_up();
                rebuild_mention_popover(&ctx_paste);
                return glib::Propagation::Stop;
            }
            ComposerKeyAction::MoveSelectionDown => {
                ctx_paste.mention_state.borrow_mut().move_down();
                rebuild_mention_popover(&ctx_paste);
                return glib::Propagation::Stop;
            }
            ComposerKeyAction::AcceptCandidate => {
                accept_selected_mention(&ctx_paste, None);
                return glib::Propagation::Stop;
            }
            ComposerKeyAction::DismissPopover => {
                ctx_paste.mention_state.borrow_mut().dismiss();
                rebuild_mention_popover(&ctx_paste);
                return glib::Propagation::Stop;
            }
            ComposerKeyAction::InsertNewline => {
                ctx_paste.mention_state.borrow_mut().dismiss();
                rebuild_mention_popover(&ctx_paste);
                return glib::Propagation::Proceed;
            }
            ComposerKeyAction::EditLastMessage => {
                if let Some(target) = editable_target {
                    start_editing_message(&ctx_paste, target);
                    return glib::Propagation::Stop;
                }
            }
            ComposerKeyAction::CancelEdit => {
                cancel_editing_message(&ctx_paste, true);
                return glib::Propagation::Stop;
            }
            ComposerKeyAction::CancelReply => {
                cancel_replying_message(&ctx_paste, true);
                return glib::Propagation::Stop;
            }
            ComposerKeyAction::PassThrough => {}
        }

        if mods.contains(gdk::ModifierType::CONTROL_MASK)
            && (key == gdk::Key::v || key == gdk::Key::V)
            && try_paste_clipboard_images(&ctx_paste)
        {
            return glib::Propagation::Stop;
        }
        glib::Propagation::Proceed
    });
    ctx.widgets.message_entry.add_controller(paste_ctrl);

    // Drag-and-drop image files onto composer capsule and messages timeline.
    install_image_drop_target(ctx, &ctx.widgets.composer_capsule);
    install_image_drop_target(ctx, &ctx.widgets.messages_scroll);

    // Send chat message / 1:1 DM, or submit PATCH when editing an existing message.
    let ctx_send = Rc::clone(ctx);
    let send_fn = move || {
        let text = ctx_send.widgets.message_entry.text().to_string();
        // Bind first: an `if let` scrutinee would keep the cell borrowed while the
        // body calls `cancel_editing_message`.
        let editing_target = ctx_send.editing_message.borrow().clone();
        if let Some(target) = editing_target {
            let is_dm = target.is_direct;
            let (picked_ids, picked_all) = {
                let mut ms_copy = ctx_send.mention_state.borrow().clone();
                ms_copy.consume_for_submit(&text, is_dm)
            };
            let mentions_updated = !picked_ids.is_empty() || (!is_dm && picked_all);
            if is_no_op_edit(&target, &text) && !mentions_updated {
                cancel_editing_message(&ctx_send, true);
                return;
            }
            if text.trim().is_empty() && target.attachment_ids.is_empty() {
                show_attachment_toast(
                    &ctx_send,
                    edit_banner_title_label(ctx_send.reader_locale),
                    if matches!(ctx_send.reader_locale, ReaderLocale::ZhHans) {
                        "消息内容不能为空。"
                    } else {
                        "Message body cannot be empty."
                    },
                );
                return;
            }
            let Some(server_msg_id) = target
                .server_id
                .clone()
                .filter(|sid| !sid.trim().is_empty())
            else {
                cancel_editing_message(&ctx_send, true);
                return;
            };
            let target_id = if is_dm {
                target.direct_peer.clone().unwrap_or_default()
            } else {
                target.channel_id.clone()
            };
            if target_id.trim().is_empty() {
                cancel_editing_message(&ctx_send, true);
                return;
            }
            let req_mentions = if mentions_updated {
                Some(picked_ids)
            } else {
                None
            };
            let req_mention_all = if !is_dm && picked_all {
                Some(true)
            } else {
                None
            };
            let (
                previous_snapshot,
                client,
                token,
                epoch,
                scope_gen,
                server_key,
                identity,
                next_snap,
            ) = match ctx_send.session.lock() {
                Ok(mut state) => {
                    let (Some(api_client), Some(bearer_token)) = (
                        state.api_client(),
                        state.active_join_token().map(str::to_string),
                    ) else {
                        drop(state);
                        show_attachment_toast(
                            &ctx_send,
                            edit_banner_title_label(ctx_send.reader_locale),
                            if matches!(ctx_send.reader_locale, ReaderLocale::ZhHans) {
                                "未连接服务器，无法保存编辑。"
                            } else {
                                "Not connected to server; edit was not saved."
                            },
                        );
                        return;
                    };
                    let Some(prev) = state.begin_local_edit(
                        is_dm,
                        &target_id,
                        &server_msg_id,
                        &text,
                        req_mentions.clone(),
                        req_mention_all,
                    ) else {
                        drop(state);
                        cancel_editing_message(&ctx_send, true);
                        return;
                    };
                    (
                        prev,
                        api_client,
                        bearer_token,
                        state.connection_epoch(),
                        state.session_scope_generation(),
                        state.server_key(),
                        state.local_identity().map(str::to_string),
                        state.snapshot(),
                    )
                }
                Err(_) => return,
            };
            cancel_editing_message(&ctx_send, true);
            apply_snapshot(&ctx_send, next_snap);

            let req = UpdateMessageRequest {
                body: text.trim().to_string(),
                format: None,
                mention_identities: req_mentions,
                mention_all: req_mention_all,
            };
            let ctx_edit = Rc::clone(&ctx_send);
            let session = Arc::clone(&ctx_send.session);
            let target_id_worker = target_id.clone();
            let target_id_cb = target_id.clone();
            let msg_id_worker = server_msg_id.clone();
            let token_worker = token.clone();
            let draft_for_restore = text.clone();
            spawn_to_main(
                move || {
                    if is_dm {
                        client.update_direct_message(
                            &token_worker,
                            &target_id_worker,
                            &msg_id_worker,
                            &req,
                        )
                    } else {
                        client.update_channel_message(
                            &token_worker,
                            &target_id_worker,
                            &msg_id_worker,
                            &req,
                        )
                    }
                },
                move |result| match result {
                    Ok(resp) => {
                        let snap_opt = match session.lock() {
                            Ok(mut guard) => {
                                if !guard.is_connected()
                                    || guard.connection_epoch() != epoch
                                    || guard.session_scope_generation() != scope_gen
                                    || guard.server_key() != server_key
                                    || guard.local_identity().map(str::to_string) != identity
                                    || guard.active_join_token().map(str::to_string).as_deref()
                                        != Some(token.as_str())
                                {
                                    return;
                                }
                                if guard.confirm_local_edit(is_dm, &target_id_cb, &resp.message) {
                                    Some(guard.snapshot())
                                } else {
                                    None
                                }
                            }
                            Err(_) => None,
                        };
                        if let Some(snap) = snap_opt {
                            apply_snapshot(&ctx_edit, snap);
                        }
                    }
                    Err(err) => {
                        let snap_opt = match session.lock() {
                            Ok(mut guard) => {
                                if !guard.is_connected()
                                    || guard.connection_epoch() != epoch
                                    || guard.session_scope_generation() != scope_gen
                                    || guard.server_key() != server_key
                                    || guard.local_identity().map(str::to_string) != identity
                                    || guard.active_join_token().map(str::to_string).as_deref()
                                        != Some(token.as_str())
                                {
                                    return;
                                }
                                let _ = guard.rollback_local_edit(previous_snapshot.clone());
                                Some(guard.snapshot())
                            }
                            Err(_) => None,
                        };
                        if let Some(snap) = snap_opt {
                            apply_snapshot(&ctx_edit, snap);
                            restore_editing_draft(&ctx_edit, previous_snapshot, &draft_for_restore);
                            let toast_msg = if is_dm {
                                // Never leak DM bodies, peer identities, or tokens in error toasts.
                                if matches!(ctx_edit.reader_locale, ReaderLocale::ZhHans) {
                                    "私信无法编辑。"
                                } else {
                                    "Message could not be updated."
                                }
                                .to_string()
                            } else {
                                err.to_string()
                            };
                            show_attachment_toast(
                                &ctx_edit,
                                edit_banner_title_label(ctx_edit.reader_locale),
                                &toast_msg,
                            );
                        }
                    }
                },
            );
            return;
        }

        let (has_busy, has_failed, attachment_ids, ch_id, dm_peer) = match ctx_send.session.lock() {
            Ok(guard) => {
                let pending = guard.pending_attachments();
                let busy = pending.iter().any(|item| item.is_busy());
                let failed = pending
                    .iter()
                    .any(|item| matches!(item.status, PendingAttachmentStatus::Failed { .. }));
                let ids = guard.ready_pending_attachment_ids();
                let ch = guard.selected_channel_id().map(str::to_string);
                let peer = guard.active_direct_target().map(|t| t.identity.clone());
                (busy, failed, ids, ch, peer)
            }
            Err(_) => return,
        };
        if has_busy {
            show_attachment_toast(
                &ctx_send,
                "Upload in progress",
                "Wait for images to finish uploading before sending.",
            );
            return;
        }
        if has_failed {
            show_attachment_toast(
                &ctx_send,
                "Attachment failed",
                "Retry or remove failed images before sending.",
            );
            return;
        }
        if text.trim().is_empty() && attachment_ids.is_empty() {
            return;
        }

        let is_dm = dm_peer.is_some();
        let (mention_identities, mention_all) = ctx_send
            .mention_state
            .borrow_mut()
            .consume_for_submit(&text, is_dm);
        rebuild_mention_popover(&ctx_send);

        let submit_cmds = ctx_send.typing_emitter.borrow_mut().on_submit();
        dispatch_typing_commands(&ctx_send, submit_cmds);
        cancel_typing_heartbeat_timer(&ctx_send);

        let reply_to_id = ctx_send
            .replying_message
            .borrow()
            .as_ref()
            .and_then(|m| m.server_id.clone());
        cancel_replying_message(&ctx_send, false);

        ctx_send.syncing_mention_entry.set(true);
        ctx_send.widgets.message_entry.set_text("");
        ctx_send.syncing_mention_entry.set(false);
        let client_msg_id = generate_client_msg_id();

        if let Some(peer_id) = dm_peer {
            let (api_client, bearer_token, epoch, scope_gen, server_key, identity, next_snap) =
                match ctx_send.session.lock() {
                    Ok(mut state) => {
                        let _ = state.send_local_direct_message_with_reply(
                            &peer_id,
                            text.clone(),
                            attachment_ids.clone(),
                            mention_identities.clone(),
                            Some(client_msg_id.clone()),
                            reply_to_id.clone(),
                        );
                        state.clear_pending_attachments();
                        (
                            state.api_client(),
                            state.active_join_token().map(str::to_string),
                            state.connection_epoch(),
                            state.session_scope_generation(),
                            state.server_key(),
                            state.local_identity().map(str::to_string),
                            state.snapshot(),
                        )
                    }
                    Err(_) => return,
                };
            apply_snapshot(&ctx_send, next_snap);

            if let (Some(client), Some(token)) = (api_client, bearer_token) {
                let req = CreateMessageRequest {
                    client_msg_id,
                    sender_identity: None,
                    sender_display_name: None,
                    body: text.trim().to_string(),
                    format: MessageFormat::Plain,
                    reply_to_id,
                    attachment_ids,
                    mention_identities,
                    mention_all: false,
                };
                let tx = ctx_send.tx.clone();
                let session = Arc::clone(&ctx_send.session);
                std::thread::spawn(move || {
                    match client.send_direct_message(&token, &peer_id, &req) {
                        Ok(resp) => {
                            if let Ok(mut guard) = session.lock() {
                                if !guard.is_connected()
                                    || guard.connection_epoch() != epoch
                                    || guard.session_scope_generation() != scope_gen
                                    || guard.server_key() != server_key
                                    || guard.local_identity().map(str::to_string) != identity
                                    || guard.active_join_token().map(str::to_string).as_deref()
                                        != Some(token.as_str())
                                {
                                    return;
                                }
                                if guard.upsert_direct_message(&peer_id, &resp.message, false) {
                                    let _ = tx.send(UiUpdate {
                                        snapshot: guard.snapshot(),
                                        toast: None,
                                    });
                                }
                            }
                        }
                        Err(err) => {
                            // Never leak DM bodies, peer identities, or tokens in error toasts/logs.
                            let (message, needs_account) = map_direct_message_send_error(&err);
                            if let Ok(mut guard) = session.lock() {
                                if !guard.is_connected()
                                    || guard.connection_epoch() != epoch
                                    || guard.session_scope_generation() != scope_gen
                                    || guard.server_key() != server_key
                                    || guard.local_identity().map(str::to_string) != identity
                                    || guard.active_join_token().map(str::to_string).as_deref()
                                        != Some(token.as_str())
                                {
                                    return;
                                }
                                if needs_account {
                                    guard.set_direct_message_requires_account(true);
                                }
                                let _ = tx.send(UiUpdate {
                                    snapshot: guard.snapshot(),
                                    toast: Some(ToastMessage {
                                        title: "Direct message".to_string(),
                                        message: message.to_string(),
                                        severity: ToastSeverity::Error,
                                        action: needs_account
                                            .then_some(ToastAction::OpenAccountAuth),
                                    }),
                                });
                            }
                        }
                    }
                });
            }
            return;
        }

        let Some(ch_id) = ch_id else {
            return;
        };

        let (api_client, bearer_token, epoch, scope_gen, server_key, identity, next_snap) =
            match ctx_send.session.lock() {
                Ok(mut state) => {
                    let _ = state.send_local_message_with_reply(
                        &ch_id,
                        text.clone(),
                        attachment_ids.clone(),
                        mention_identities.clone(),
                        mention_all,
                        Some(client_msg_id.clone()),
                        reply_to_id.clone(),
                    );
                    state.clear_pending_attachments();
                    (
                        state.api_client(),
                        state.active_join_token().map(str::to_string),
                        state.connection_epoch(),
                        state.session_scope_generation(),
                        state.server_key(),
                        state.local_identity().map(str::to_string),
                        state.snapshot(),
                    )
                }
                Err(_) => return,
            };
        apply_snapshot(&ctx_send, next_snap);

        if let (Some(client), Some(token)) = (api_client, bearer_token) {
            let body_text = text.trim().to_string();
            let req = CreateMessageRequest {
                client_msg_id,
                sender_identity: None,
                sender_display_name: None,
                body: body_text,
                format: MessageFormat::Plain,
                reply_to_id,
                attachment_ids,
                mention_identities,
                mention_all,
            };
            let tx = ctx_send.tx.clone();
            let session = Arc::clone(&ctx_send.session);
            std::thread::spawn(
                move || match client.send_channel_message(&token, &ch_id, &req) {
                    Ok(resp) => {
                        if let Ok(mut guard) = session.lock() {
                            if guard.connection_epoch() != epoch
                                || guard.session_scope_generation() != scope_gen
                                || guard.server_key() != server_key
                                || guard.local_identity().map(str::to_string) != identity
                                || guard.active_join_token().map(str::to_string).as_deref()
                                    != Some(token.as_str())
                            {
                                return;
                            }
                            if guard.upsert_server_message(&ch_id, &resp.message, false) {
                                let _ = tx.send(UiUpdate {
                                    snapshot: guard.snapshot(),
                                    toast: None,
                                });
                            }
                        }
                    }
                    Err(err) => {
                        if let Ok(guard) = session.lock() {
                            if guard.connection_epoch() != epoch
                                || guard.session_scope_generation() != scope_gen
                                || guard.server_key() != server_key
                                || guard.local_identity().map(str::to_string) != identity
                                || guard.active_join_token().map(str::to_string).as_deref()
                                    != Some(token.as_str())
                            {
                                return;
                            }
                            let _ = tx.send(UiUpdate {
                                snapshot: guard.snapshot(),
                                toast: Some(ToastMessage::plain(
                                    "Message sync failed",
                                    err.to_string(),
                                    ToastSeverity::Error,
                                )),
                            });
                        }
                    }
                },
            );
        }
    };
    let send_btn_cb = send_fn.clone();
    ctx.widgets.message_send_button.connect_clicked(move |_| {
        send_btn_cb();
    });
    ctx.widgets.message_entry.connect_activate(move |_| {
        send_fn();
    });
}

fn perform_disconnect_from_ui(ctx: &Rc<UiContext>) {
    // Immediately invalidate any in-flight connect attempt and reset loading flag.
    ctx.welcome_connect_gen.fetch_add(1, Ordering::AcqRel);
    ctx.welcome_connect_in_flight
        .store(false, Ordering::Release);
    cancel_in_channel_health_timer(ctx);
    cancel_deferred_post_join_refreshes(ctx);
    cancel_switch_progress_timer(ctx);
    stop_active_sse(&ctx.sse_stop);
    cancel_typing_timers(ctx);
    ctx.typing_emitter.borrow_mut().on_disconnect();
    ctx.attachment_cache.clear_for_disconnect();
    ctx.texture_cache.clear_for_disconnect();
    clear_corner_tail_cache();
    spawn_session_task(ctx, |state| state.disconnect());
}

fn initiate_connect(ctx: &Rc<UiContext>, bookmark: ServerBookmark) {
    initiate_connect_with_auth(ctx, bookmark, None, None);
}

fn initiate_connect_with_auth(
    ctx: &Rc<UiContext>,
    bookmark: ServerBookmark,
    explicit_password: Option<String>,
    remember_override: Option<bool>,
) {
    if explicit_password.is_none() && bookmark.auth_mode == BookmarkAuthMode::Account {
        let snap = ctx.latest_snapshot.borrow().clone();
        let canonical = normalize_server_url(&bookmark.base_url).ok();
        let target_user = bookmark.effective_username();
        let hydrated_summary = canonical
            .as_deref()
            .and_then(|c| snap.hydrated_identities.get(c));
        let is_locked = canonical
            .as_deref()
            .is_some_and(|c| snap.hydrated_locked_urls.contains(c));
        let has_bound_pw = canonical
            .as_deref()
            .zip(target_user.as_deref())
            .is_some_and(|(c, u)| {
                let norm_u = normalized_username(u);
                snap.remembered_password_urls.contains(c)
                    && snap
                        .account_password_owners
                        .get(c)
                        .is_some_and(|owner| normalized_username(owner) == norm_u)
            });
        if bookmark_needs_password_prompt(
            bookmark.auth_mode,
            target_user.as_deref(),
            hydrated_summary,
            has_bound_pw,
            is_locked,
        ) {
            present_account_password_prompt_dialog(ctx, bookmark);
            return;
        }
    }

    let connect_flag = Arc::clone(&ctx.welcome_connect_in_flight);
    let connect_gen_slot = Arc::clone(&ctx.welcome_connect_gen);
    let my_connect_gen = connect_gen_slot.fetch_add(1, Ordering::AcqRel) + 1;
    connect_flag.store(true, Ordering::Release);
    cancel_welcome_probe_timers(ctx);
    cancel_in_channel_health_timer(ctx);

    let (session_connect_gen, store, existing_owner, is_remembered, now_ms) =
        match ctx.session.lock() {
            Ok(mut guard) => {
                guard.invalidate_all_server_probes();
                let gen = guard.begin_connect_attempt();
                let owner = guard
                    .remembered_password_owner(&bookmark.base_url)
                    .map(str::to_string);
                let remembered = bookmark.remember_password
                    || guard.is_remember_password_opted_in(
                        &bookmark.base_url,
                        bookmark.effective_username().as_deref(),
                    );
                (
                    gen,
                    guard.credential_store(),
                    owner,
                    remembered,
                    guard.now_unix_ms(),
                )
            }
            Err(_) => {
                if connect_gen_slot.load(Ordering::Acquire) == my_connect_gen {
                    connect_flag.store(false, Ordering::Release);
                }
                return;
            }
        };

    let sse_slot = Arc::clone(&ctx.sse_stop);
    spawn_background_task(ctx, move |session, tx| {
        let mut connected_sse: Option<(MumboApiClient, u64, u64, Option<String>)> = None;
        let mut should_validate_auth = false;
        let mut failed_toast: Option<ToastMessage> = None;
        let mut aborted_stale = false;

        let result = (|| -> Result<(), SessionError> {
            if connect_gen_slot.load(Ordering::Acquire) != my_connect_gen {
                aborted_stale = true;
                return Ok(());
            }
            let client = MumboApiClient::new(&bookmark.base_url)?;
            // Pre-connect login / restore / <=60s auto-refresh runs BEFORE joining
            // so Account mode never flashes Guest and never double-joins.
            let pre_auth = match prepare_pre_connect_auth(
                &client,
                &bookmark,
                explicit_password.as_deref(),
                remember_override,
                store.as_ref(),
                existing_owner.as_deref(),
                is_remembered,
                now_ms,
            ) {
                Ok(auth) => auth,
                Err(PreConnectAuthError::PasswordRequired) => {
                    failed_toast = Some(ToastMessage::plain(
                        "Sign in required",
                        "Please enter your account password to sign in.",
                        ToastSeverity::Warning,
                    ));
                    return Ok(());
                }
                Err(err) => {
                    return Err(SessionError::Api(crate::api::ApiError::Transport(
                        err.to_string(),
                    )));
                }
            };

            let still_current = connect_gen_slot.load(Ordering::Acquire) == my_connect_gen
                && session
                    .lock()
                    .map(|g| g.is_connect_attempt_current(session_connect_gen))
                    .unwrap_or(false);
            if !still_current {
                aborted_stale = true;
                return Ok(());
            }

            let auth_bearer = pre_auth.access_token.as_deref();
            let auth_identity = pre_auth.summary.as_ref().map(|s| s.user_id.as_str());
            let auth_display = pre_auth
                .summary
                .as_ref()
                .map(|s| s.preferred_display_label());
            let preferred_mix_mode = session
                .lock()
                .map(|g| g.preferred_downlink_audio_mode())
                .unwrap_or(DownlinkAudioMode::Mixed);
            let bundle = fetch_connect_bundle_with_auth_and_mix_mode(
                &client,
                &bookmark,
                None,
                auth_bearer,
                auth_identity,
                auth_display,
                preferred_mix_mode,
            )?;

            if connect_gen_slot.load(Ordering::Acquire) != my_connect_gen {
                aborted_stale = true;
                return Ok(());
            }
            let mut guard = match session.lock() {
                Ok(g) => g,
                Err(_) => return Ok(()),
            };
            if connect_gen_slot.load(Ordering::Acquire) != my_connect_gen {
                aborted_stale = true;
                return Ok(());
            }
            let refreshed_or_logged_in = pre_auth.session_to_save.is_some();
            if !guard.apply_connected_with_pre_auth(
                session_connect_gen,
                client.clone(),
                bookmark,
                bundle.info,
                bundle.channels_meta.channels,
                bundle.presence,
                bundle.health_rtt_ms,
                Some(pre_auth),
            )? {
                aborted_stale = true;
                return Ok(());
            }
            guard.record_connect_timing_ms(bundle.total_connect_ms);
            guard.set_server_capabilities(bundle.server_caps);
            guard.set_channel_capabilities(bundle.channels_meta.capabilities);
            guard.set_channel_node_routing(bundle.channels_meta.node_routing);
            guard.set_channel_move_permissions(bundle.channels_meta.move_permissions);
            guard.apply_channel_read_summaries(&bundle.channels_meta.read_summaries);
            should_validate_auth = !refreshed_or_logged_in
                && guard.is_signed_in_account()
                && !guard.is_credential_store_locked();
            connected_sse = Some((
                client,
                guard.connection_epoch(),
                guard.session_scope_generation(),
                guard.active_join_token().map(str::to_string),
            ));
            Ok(())
        })();

        let is_gen_current = connect_gen_slot.load(Ordering::Acquire) == my_connect_gen;
        if is_gen_current {
            connect_flag.store(false, Ordering::Release);
        }
        if aborted_stale || !is_gen_current {
            return;
        }
        if let Some(toast) = failed_toast {
            if let Ok(guard) = session.lock() {
                let _ = tx.send(UiUpdate {
                    snapshot: guard.snapshot(),
                    toast: Some(toast),
                });
            }
            return;
        }
        send_result(&session, &tx, result);
        if should_validate_auth {
            validate_authenticated_session_worker(Arc::clone(&session), tx.clone());
        }
        if let Some((client, epoch, scope_gen, token)) = connected_sse {
            start_sse_loop(session, tx, sse_slot, client, epoch, scope_gen, token);
        }
    });
}

fn present_preferences_window(ctx: &Rc<UiContext>, initial_tab: PreferencesTab) {
    if let Some(existing) = ctx.prefs_widgets.borrow().clone() {
        match initial_tab {
            PreferencesTab::General => existing.window.set_visible_page(&existing.general_page),
            PreferencesTab::Account => existing.window.set_visible_page(&existing.account_page),
            PreferencesTab::Audio => existing.window.set_visible_page(&existing.audio_page),
            PreferencesTab::About => existing.window.set_visible_page(&existing.about_page),
        }
        if let Ok(mut guard) = ctx.session.lock() {
            guard.open_preferences(initial_tab);
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(ctx, snap);
        }
        existing.window.present();
        return;
    }

    let snapshot = ctx.latest_snapshot.borrow().clone();
    let settings = snapshot.audio_settings.clone();

    let prefs = adw::PreferencesWindow::builder()
        .title("Preferences")
        .transient_for(&ctx.widgets.window)
        .modal(false)
        .default_width(680)
        .default_height(640)
        .build();
    prefs.add_css_class("mumbo-glass-dialog");
    sync_appearance_class(&prefs, settings.appearance);
    *ctx.prefs_window.borrow_mut() = Some(prefs.downgrade());
    prefs.set_destroy_with_parent(true);

    // General page (Appearance + Close to Tray).
    let general_page = adw::PreferencesPage::builder()
        .name("general")
        .title("General")
        .icon_name("preferences-system-symbolic")
        .build();
    let general_group = adw::PreferencesGroup::builder().title("Appearance").build();

    let appearance_row = adw::ComboRow::builder()
        .title("Appearance")
        .subtitle("Follow system theme or pin Light / Dark mode")
        .build();
    let appearance_model = gtk::StringList::new(&[
        AppearanceMode::System.as_label(),
        AppearanceMode::Light.as_label(),
        AppearanceMode::Dark.as_label(),
    ]);
    appearance_row.set_model(Some(&appearance_model));
    appearance_row.set_selected(settings.appearance.to_index());
    let ctx_app = Rc::clone(ctx);
    let prefs_app_weak = prefs.downgrade();
    appearance_row.connect_selected_notify(move |row| {
        let mode = AppearanceMode::from_index(row.selected());
        // Update session and `latest_snapshot` (dropping both guards) before
        // `sync_appearance_class` runs so a synchronous `notify::dark` signal
        // from `style_mgr.set_color_scheme` never reads a stale mode or borrows
        // a held `RefMut`.
        if let Ok(mut guard) = ctx_app.session.lock() {
            guard.audio_settings_mut().appearance = mode;
            let snap = guard.snapshot();
            drop(guard);
            *ctx_app.latest_snapshot.borrow_mut() = snap;
        }
        sync_appearance_class(&ctx_app.widgets.window, mode);
        if let Some(pw) = prefs_app_weak.upgrade() {
            sync_appearance_class(&pw, mode);
        }
        ctx_app
            .updater_controller
            .sync_appearance_dark(ctx_app.widgets.window.has_css_class("mumbo-dark"));
    });
    general_group.add(&appearance_row);

    let tray_row = adw::SwitchRow::builder()
        .title("Close to System Tray")
        .subtitle("Keep active calls running when closing the window")
        .active(settings.close_to_tray)
        .build();
    let ctx_tray = Rc::clone(ctx);
    tray_row.connect_active_notify(move |row| {
        let enabled = row.is_active();
        if let Ok(mut guard) = ctx_tray.session.lock() {
            guard.audio_settings_mut().close_to_tray = enabled;
            let snap = guard.snapshot();
            drop(guard);
            *ctx_tray.latest_snapshot.borrow_mut() = snap;
        }
    });
    general_group.add(&tray_row);
    general_page.add(&general_group);

    let notifications_group = adw::PreferencesGroup::builder()
        .title("Event Notifications")
        .build();
    let chat_mention_row = adw::SwitchRow::builder()
        .title(chat_mention_pref_label(ctx.reader_locale))
        .subtitle("Show notifications for mentions, @all, and direct messages")
        .active(settings.notify_chat_mention)
        .build();
    let ctx_cm = Rc::clone(ctx);
    chat_mention_row.connect_active_notify(move |row| {
        let enabled = row.is_active();
        if let Ok(mut guard) = ctx_cm.session.lock() {
            guard.audio_settings_mut().notify_chat_mention = enabled;
            let snap = guard.snapshot();
            drop(guard);
            *ctx_cm.latest_snapshot.borrow_mut() = snap;
        }
    });
    notifications_group.add(&chat_mention_row);

    let message_text_row = adw::SwitchRow::builder()
        .title(show_message_text_pref_label(ctx.reader_locale))
        .subtitle("Include the message in system notifications")
        .active(settings.show_message_text_in_alerts)
        .build();
    chat_mention_row
        .bind_property("active", &message_text_row, "sensitive")
        .sync_create()
        .build();
    let ctx_text = Rc::clone(ctx);
    message_text_row.connect_active_notify(move |row| {
        let enabled = row.is_active();
        if let Ok(mut guard) = ctx_text.session.lock() {
            guard.audio_settings_mut().show_message_text_in_alerts = enabled;
            let snap = guard.snapshot();
            drop(guard);
            *ctx_text.latest_snapshot.borrow_mut() = snap;
        }
    });
    notifications_group.add(&message_text_row);
    general_page.add(&notifications_group);
    prefs.add(&general_page);

    // Account page (Entrypoint 2 matching docs/ui-reference/account-auth-and-dm-access/README.md).
    let account_page = adw::PreferencesPage::builder()
        .name("account")
        .title("Account")
        .icon_name("avatar-default-symbolic")
        .build();
    let account_group = adw::PreferencesGroup::builder()
        .title("Account")
        .description("Sign in to keep a consistent identity and unlock direct messages when guest DMs are disabled.")
        .build();
    let account_status_row = adw::ActionRow::builder()
        .title("Not connected")
        .subtitle("Connect to a server to manage your account.")
        .build();
    account_group.add(&account_status_row);

    let account_user_id_row = adw::ActionRow::builder()
        .title("User ID")
        .subtitle("")
        .build();
    account_user_id_row.set_visible(false);
    account_group.add(&account_user_id_row);

    let account_remembered_pw_row = adw::ActionRow::builder()
        .title("Remembered Password")
        .subtitle("Not saved")
        .build();
    account_remembered_pw_row.set_visible(false);
    account_group.add(&account_remembered_pw_row);

    let account_sign_in_btn = gtk::Button::with_label("Sign In / Create Account");
    account_sign_in_btn.add_css_class("suggested-action");
    account_sign_in_btn.set_valign(gtk::Align::Center);
    let account_sign_in_row = adw::ActionRow::builder()
        .title("Server Account")
        .subtitle("Authenticate with username/password, invite code, or passphrase.")
        .build();
    account_sign_in_row.add_suffix(&account_sign_in_btn);
    let ctx_acc_in = Rc::clone(ctx);
    account_sign_in_btn.connect_clicked(move |_| {
        present_account_auth_dialog(&ctx_acc_in);
    });
    account_group.add(&account_sign_in_row);

    let account_sign_out_btn = gtk::Button::with_label("Sign Out & Clear Credentials");
    account_sign_out_btn.add_css_class("destructive-action");
    account_sign_out_btn.set_valign(gtk::Align::Center);
    let account_sign_out_row = adw::ActionRow::builder()
        .title("Session")
        .subtitle("Revoke active session and remove saved credentials and remembered password.")
        .build();
    account_sign_out_row.add_suffix(&account_sign_out_btn);
    account_sign_out_row.set_visible(false);
    let ctx_acc_out = Rc::clone(ctx);
    account_sign_out_btn.connect_clicked(move |_| {
        confirm_sign_out_dialog(&ctx_acc_out);
    });
    account_group.add(&account_sign_out_row);

    let account_storage_row = adw::ActionRow::builder()
        .title("Credential Storage")
        .subtitle("Credentials are stored in the system keyring (Secret Service). No plaintext tokens are written to disk.")
        .build();
    account_group.add(&account_storage_row);
    account_page.add(&account_group);
    prefs.add(&account_page);

    // Audio & VAD page (matching macos-preferences-input-dark.png).
    let audio_page = adw::PreferencesPage::builder()
        .name("audio")
        .title("Audio & VAD")
        .icon_name("audio-input-microphone-symbolic")
        .build();

    let devices_group = adw::PreferencesGroup::builder()
        .title("Devices")
        .description(
            "Microphone preview runs only on this tab or Audio Mixer (zero network uplink).",
        )
        .build();

    let devices = ctx
        .session
        .lock()
        .map(|mut g| g.reconcile_audio_devices())
        .unwrap_or_default();

    let input_ids = Rc::new(RefCell::new(Vec::<Option<String>>::new()));
    let output_ids = Rc::new(RefCell::new(Vec::<Option<String>>::new()));

    let syncing_devices = Rc::new(Cell::new(false));
    let input_row = adw::ComboRow::builder().title("Microphone").build();
    populate_device_combo(
        &input_row,
        &devices.inputs,
        AudioDeviceKind::Input,
        settings.selected_input_id.as_deref(),
        &input_ids,
        &syncing_devices,
    );
    let ctx_in = Rc::clone(ctx);
    let input_ids_cb = Rc::clone(&input_ids);
    let sync_in = Rc::clone(&syncing_devices);
    input_row.connect_selected_notify(move |row| {
        if sync_in.get() {
            return;
        }
        let id = input_ids_cb
            .borrow()
            .get(row.selected() as usize)
            .cloned()
            .flatten();
        if let Ok(mut guard) = ctx_in.session.lock() {
            let _ = guard.set_input_device(id);
            let snap = guard.snapshot();
            drop(guard);
            *ctx_in.latest_snapshot.borrow_mut() = snap;
        }
    });
    devices_group.add(&input_row);

    let output_row = adw::ComboRow::builder().title("Output Device").build();
    populate_device_combo(
        &output_row,
        &devices.outputs,
        AudioDeviceKind::Output,
        settings.selected_output_id.as_deref(),
        &output_ids,
        &syncing_devices,
    );
    let ctx_out = Rc::clone(ctx);
    let output_ids_cb = Rc::clone(&output_ids);
    let sync_out = Rc::clone(&syncing_devices);
    output_row.connect_selected_notify(move |row| {
        if sync_out.get() {
            return;
        }
        let id = output_ids_cb
            .borrow()
            .get(row.selected() as usize)
            .cloned()
            .flatten();
        if let Ok(mut guard) = ctx_out.session.lock() {
            let _ = guard.set_output_device(id);
            let snap = guard.snapshot();
            drop(guard);
            *ctx_out.latest_snapshot.borrow_mut() = snap;
        }
    });
    devices_group.add(&output_row);

    let refresh_devices_btn = gtk::Button::with_label("Refresh Devices");
    refresh_devices_btn.set_valign(gtk::Align::Center);
    let refresh_row = adw::ActionRow::builder().title("Device List").build();
    refresh_row.add_suffix(&refresh_devices_btn);
    let ctx_ref = Rc::clone(ctx);
    let in_row_ref = input_row.clone();
    let out_row_ref = output_row.clone();
    let in_ids_ref = Rc::clone(&input_ids);
    let out_ids_ref = Rc::clone(&output_ids);
    let sync_ref = Rc::clone(&syncing_devices);
    refresh_devices_btn.connect_clicked(move |_| {
        if let Ok(mut guard) = ctx_ref.session.lock() {
            let list = guard.reconcile_audio_devices();
            let sel_in = guard.audio_settings().selected_input_id.clone();
            let sel_out = guard.audio_settings().selected_output_id.clone();
            let snap = guard.snapshot();
            drop(guard);
            *ctx_ref.latest_snapshot.borrow_mut() = snap;
            populate_device_combo(
                &in_row_ref,
                &list.inputs,
                AudioDeviceKind::Input,
                sel_in.as_deref(),
                &in_ids_ref,
                &sync_ref,
            );
            populate_device_combo(
                &out_row_ref,
                &list.outputs,
                AudioDeviceKind::Output,
                sel_out.as_deref(),
                &out_ids_ref,
                &sync_ref,
            );
        }
    });
    devices_group.add(&refresh_row);
    audio_page.add(&devices_group);

    // Downlink Audio section (ADR-0009 live in-room Mixed <-> Direct hot-switching;
    // matches docs/ui-reference/server-mixed-audio-splitout/README.md §3.1).
    let downlink_group = adw::PreferencesGroup::builder()
        .title("Downlink Audio")
        .build();
    let downlink_mode_syncing = Rc::new(Cell::new(false));
    let downlink_mode_row = adw::ComboRow::builder()
        .title("Downlink Audio Mode")
        .build();
    downlink_mode_row.set_subtitle_lines(0);
    let downlink_mode_model = gtk::StringList::new(&["Server Mixed (Default)", "Direct Per-User"]);
    downlink_mode_row.set_model(Some(&downlink_mode_model));
    downlink_mode_row.set_selected(match settings.preferred_downlink_audio_mode {
        DownlinkAudioMode::Mixed => 0,
        DownlinkAudioMode::Direct => 1,
    });
    let ctx_dl = Rc::clone(ctx);
    let sync_dl = Rc::clone(&downlink_mode_syncing);
    downlink_mode_row.connect_selected_notify(move |row| {
        if sync_dl.get() {
            return;
        }
        let next_mode = match row.selected() {
            1 => DownlinkAudioMode::Direct,
            _ => DownlinkAudioMode::Mixed,
        };
        if let Ok(mut guard) = ctx_dl.session.lock() {
            guard.set_preferred_downlink_audio_mode(next_mode);
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_dl, snap);
            drive_audio_mix_sync(&ctx_dl);
        }
    });
    downlink_group.add(&downlink_mode_row);

    let downlink_switching_spinner = gtk::Spinner::new();
    downlink_switching_spinner.set_size_request(14, 14);
    downlink_switching_spinner.set_valign(gtk::Align::Center);
    let downlink_switching_row = adw::ActionRow::builder()
        .title("Switching downlink mode…")
        .build();
    downlink_switching_row.add_prefix(&downlink_switching_spinner);
    downlink_switching_row.set_visible(false);
    downlink_group.add(&downlink_switching_row);

    let downlink_notice_icon = gtk::Image::from_icon_name("channel-secure-symbolic");
    downlink_notice_icon.set_valign(gtk::Align::Center);
    let downlink_notice_row = adw::ActionRow::builder()
        .title("Server Mixing Unavailable")
        .build();
    downlink_notice_row.set_subtitle_lines(0);
    downlink_notice_row.add_prefix(&downlink_notice_icon);
    downlink_notice_row.set_visible(false);
    downlink_group.add(&downlink_notice_row);
    audio_page.add(&downlink_group);

    // Voice Processing section (Audio Bitrate, Hi-Res Audio, post-VAD AGC).
    let voice_group = adw::PreferencesGroup::builder()
        .title("Voice Processing")
        .build();

    let bitrate_tiers = selectable_bitrate_tiers_bps(settings.audio_bitrate_bps);
    let bitrate_labels: Vec<String> = bitrate_tiers
        .iter()
        .map(|&bps| format_bitrate_tier_label(bps))
        .collect();
    let bitrate_refs: Vec<&str> = bitrate_labels.iter().map(String::as_str).collect();
    let selected_bitrate_idx = bitrate_tiers
        .iter()
        .position(|&bps| bps == settings.audio_bitrate_bps)
        .unwrap_or(0) as u32;
    let bitrate_row = adw::ComboRow::builder()
        .title("Audio Bitrate")
        .subtitle(
            "48 kHz Opus (12–510 kbps). Changes update live while connected; channels with a lower policy ceiling cap the effective bitrate.",
        )
        .build();
    bitrate_row.set_model(Some(&gtk::StringList::new(&bitrate_refs)));
    bitrate_row.set_selected(selected_bitrate_idx);
    let ctx_br = Rc::clone(ctx);
    let bitrate_tiers_rc = Rc::new(bitrate_tiers);
    bitrate_row.connect_selected_notify(move |row| {
        if let Some(&bps) = bitrate_tiers_rc.get(row.selected() as usize) {
            if let Ok(mut guard) = ctx_br.session.lock() {
                let _ = guard.set_audio_bitrate_bps(bps);
                let snap = guard.snapshot();
                drop(guard);
                *ctx_br.latest_snapshot.borrow_mut() = snap;
            }
        }
    });
    voice_group.add(&bitrate_row);

    let hi_res_row = adw::SwitchRow::builder()
        .title("Hi-Res Audio")
        .subtitle(
            "Enables stereo 48 kHz, DTX off, RED & in-band FEC on, and bypasses voice AEC/NS/AGC.",
        )
        .active(settings.hi_res_audio)
        .build();
    let agc_row = adw::SwitchRow::builder()
        .title("Auto Gain Control")
        .subtitle(if settings.hi_res_audio {
            "Automatically bypassed in Hi-Res Audio mode to preserve dynamic range."
        } else {
            "Applies speech-only gain leveling after the VAD gate so continuous speech never decays below threshold or pumps during silence."
        })
        .active(settings.auto_gain_control)
        .sensitive(!settings.hi_res_audio)
        .build();
    let ctx_hr = Rc::clone(ctx);
    hi_res_row.connect_active_notify(move |row| {
        let enabled = row.is_active();
        if let Ok(mut guard) = ctx_hr.session.lock() {
            let _ = guard.set_hi_res_audio(enabled);
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_hr, snap);
        }
    });
    let ctx_agc = Rc::clone(ctx);
    agc_row.connect_active_notify(move |row| {
        let enabled = row.is_active();
        if let Ok(mut guard) = ctx_agc.session.lock() {
            let _ = guard.set_auto_gain_control(enabled);
            let snap = guard.snapshot();
            drop(guard);
            *ctx_agc.latest_snapshot.borrow_mut() = snap;
        }
    });
    voice_group.add(&hi_res_row);
    voice_group.add(&agc_row);
    audio_page.add(&voice_group);

    let ctx_role_weak = Rc::downgrade(ctx);
    let audio_role_section =
        AudioRoleSettingsSection::build(Arc::clone(&ctx.session), move |snap| {
            if let Some(ctx_role) = ctx_role_weak.upgrade() {
                apply_snapshot(&ctx_role, snap);
            }
        });
    audio_page.add(audio_role_section.group());

    let transmit_group = adw::PreferencesGroup::builder()
        .title("Transmission & VAD")
        .build();

    let gain_label = gtk::Label::new(Some(&format!(
        "{}%",
        (settings.input_gain * 100.0).round() as u32
    )));
    gain_label.set_width_chars(5);
    let gain_scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 2.0, 0.05);
    gain_scale.set_draw_value(false);
    gain_scale.set_width_request(180);
    gain_scale.set_value(settings.input_gain);
    let gain_row = adw::ActionRow::builder().title("Mic Volume").build();
    gain_row.add_suffix(&gain_scale);
    gain_row.add_suffix(&gain_label);
    let ctx_gain = Rc::clone(ctx);
    let gain_lbl = gain_label.clone();
    gain_scale.connect_value_changed(move |scale| {
        let v = scale.value();
        gain_lbl.set_text(&format!("{}%", (v * 100.0).round() as u32));
        if let Ok(mut guard) = ctx_gain.session.lock() {
            guard.audio_settings_mut().set_input_gain(v);
            let snap = guard.snapshot();
            drop(guard);
            *ctx_gain.latest_snapshot.borrow_mut() = snap;
        }
    });
    transmit_group.add(&gain_row);

    let mode_row = adw::ComboRow::builder()
        .title("Transmission Method")
        .subtitle(format!("PTT shortcut: {}", settings.ptt_shortcut))
        .build();
    mode_row.set_model(Some(&gtk::StringList::new(&[
        "Voice Activated",
        "Push to Talk",
    ])));
    mode_row.set_selected(match snapshot.transmit_mode {
        TransmitMode::VoiceActivity => 0,
        TransmitMode::PushToTalk => 1,
    });
    let ctx_mode = Rc::clone(ctx);
    mode_row.connect_selected_notify(move |row| {
        let next = if row.selected() == 1 {
            TransmitMode::PushToTalk
        } else {
            TransmitMode::VoiceActivity
        };
        if let Ok(mut guard) = ctx_mode.session.lock() {
            guard.set_transmit_mode(next);
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_mode, snap);
        }
    });
    transmit_group.add(&mode_row);

    let det_row = adw::ComboRow::builder().title("Detection Type").build();
    det_row.set_model(Some(&gtk::StringList::new(&[
        VadDetectionMode::Amplitude.as_label(),
        VadDetectionMode::SignalToNoise.as_label(),
    ])));
    det_row.set_selected(settings.vad_detection_mode.to_index());
    let ctx_det = Rc::clone(ctx);
    det_row.connect_selected_notify(move |row| {
        let mode = VadDetectionMode::from_index(row.selected());
        if let Ok(mut guard) = ctx_det.session.lock() {
            guard.audio_settings_mut().vad_detection_mode = mode;
            let snap = guard.snapshot();
            drop(guard);
            *ctx_det.latest_snapshot.borrow_mut() = snap;
        }
    });
    transmit_group.add(&det_row);

    // 3-zone Cairo VAD audio meter (24px height, 4px radius, red/yellow/green).
    let vad_lower_state = Rc::new(Cell::new(settings.vad_config.lower_threshold as f64));
    let vad_upper_state = Rc::new(Cell::new(settings.vad_config.upper_threshold as f64));
    let vad_level_state = Rc::new(Cell::new(0.0));
    let vad_meter = gtk::DrawingArea::new();
    vad_meter.set_content_height(24);
    vad_meter.set_content_width(240);
    vad_meter.set_hexpand(true);
    vad_meter.set_valign(gtk::Align::Center);
    vad_meter.add_css_class("mumbo-vad-frame");
    let lower_draw = Rc::clone(&vad_lower_state);
    let upper_draw = Rc::clone(&vad_upper_state);
    let level_draw = Rc::clone(&vad_level_state);
    vad_meter.set_draw_func(move |_area, cr, width, height| {
        draw_vad_meter(
            cr,
            width,
            height,
            lower_draw.get(),
            upper_draw.get(),
            level_draw.get(),
        );
    });
    let meter_row = adw::ActionRow::builder()
        .title("Level")
        .subtitle("Idle (0% mic capture)")
        .build();
    meter_row.add_suffix(&vad_meter);
    transmit_group.add(&meter_row);

    let preview_error_banner = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    preview_error_banner.add_css_class("mumbo-warning-banner");
    preview_error_banner.set_margin_top(6);
    preview_error_banner.set_margin_bottom(6);
    let preview_error_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
    let preview_error_label = gtk::Label::new(None);
    preview_error_label.set_xalign(0.0);
    preview_error_label.set_wrap(true);
    preview_error_banner.append(&preview_error_icon);
    preview_error_banner.append(&preview_error_label);
    preview_error_banner.set_visible(false);
    transmit_group.add(&preview_error_banner);

    let silence_label = gtk::Label::new(Some(&format_dbfs_percent_label(
        settings.vad_config.lower_threshold,
        false,
    )));
    silence_label.set_width_chars(14);
    let silence_scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 1.0, 0.01);
    silence_scale.set_draw_value(false);
    silence_scale.set_width_request(180);
    silence_scale.set_value(settings.vad_config.lower_threshold as f64);
    let silence_row = adw::ActionRow::builder().title("Silence").build();
    silence_row.add_suffix(&silence_scale);
    silence_row.add_suffix(&silence_label);

    let speech_label = gtk::Label::new(Some(&format_dbfs_percent_label(
        settings.vad_config.upper_threshold,
        false,
    )));
    speech_label.set_width_chars(14);
    let speech_scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 1.0, 0.01);
    speech_scale.set_draw_value(false);
    speech_scale.set_width_request(180);
    speech_scale.set_value(settings.vad_config.upper_threshold as f64);
    let speech_row = adw::ActionRow::builder().title("Speech").build();
    speech_row.add_suffix(&speech_scale);
    speech_row.add_suffix(&speech_label);

    let syncing_vad = Rc::new(Cell::new(false));
    let ctx_sil = Rc::clone(ctx);
    let sil_lbl = silence_label.clone();
    let lower_cb = Rc::clone(&vad_lower_state);
    let meter_cb = vad_meter.clone();
    let sync_cb = Rc::clone(&syncing_vad);
    silence_scale.connect_value_changed(move |scale| {
        if sync_cb.get() {
            return;
        }
        let next = if let Ok(mut guard) = ctx_sil.session.lock() {
            guard
                .audio_settings_mut()
                .set_vad_lower_threshold(scale.value() as f32);
            let clamped = guard.audio_settings().vad_config.lower_threshold as f64;
            let snap = guard.snapshot();
            drop(guard);
            *ctx_sil.latest_snapshot.borrow_mut() = snap;
            clamped
        } else {
            return;
        };
        sync_cb.set(true);
        scale.set_value(next);
        sync_cb.set(false);
        lower_cb.set(next);
        sil_lbl.set_text(&format_dbfs_percent_label(next as f32, false));
        meter_cb.queue_draw();
    });

    let ctx_sp = Rc::clone(ctx);
    let sp_lbl = speech_label.clone();
    let upper_cb = Rc::clone(&vad_upper_state);
    let meter_sp = vad_meter.clone();
    let sync_sp = Rc::clone(&syncing_vad);
    speech_scale.connect_value_changed(move |scale| {
        if sync_sp.get() {
            return;
        }
        let next = if let Ok(mut guard) = ctx_sp.session.lock() {
            guard
                .audio_settings_mut()
                .set_vad_upper_threshold(scale.value() as f32);
            let clamped = guard.audio_settings().vad_config.upper_threshold as f64;
            let snap = guard.snapshot();
            drop(guard);
            *ctx_sp.latest_snapshot.borrow_mut() = snap;
            clamped
        } else {
            return;
        };
        sync_sp.set(true);
        scale.set_value(next);
        sync_sp.set(false);
        upper_cb.set(next);
        sp_lbl.set_text(&format_dbfs_percent_label(next as f32, false));
        meter_sp.queue_draw();
    });

    transmit_group.add(&silence_row);
    transmit_group.add(&speech_row);

    let hold_label = gtk::Label::new(Some(&format!(
        "{}ms",
        settings.vad_config.hold_duration_ms.round() as u32
    )));
    hold_label.set_width_chars(6);
    let hold_scale =
        gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, MAX_VAD_HOLD_MS, 10.0);
    hold_scale.set_draw_value(false);
    hold_scale.set_width_request(180);
    hold_scale.set_value(settings.vad_config.hold_duration_ms);
    let hold_row = adw::ActionRow::builder().title("Hold").build();
    hold_row.add_suffix(&hold_scale);
    hold_row.add_suffix(&hold_label);
    let ctx_hold = Rc::clone(ctx);
    let hold_lbl = hold_label.clone();
    hold_scale.connect_value_changed(move |scale| {
        let v = scale.value();
        hold_lbl.set_text(&format!("{}ms", v.round() as u32));
        if let Ok(mut guard) = ctx_hold.session.lock() {
            guard.audio_settings_mut().set_vad_hold_ms(v);
            let snap = guard.snapshot();
            drop(guard);
            *ctx_hold.latest_snapshot.borrow_mut() = snap;
        }
    });
    transmit_group.add(&hold_row);

    audio_page.add(&transmit_group);

    // Unified Audio Loopback Test group (moved out of main header into Preferences -> Audio & VAD).
    let loopback_group = adw::PreferencesGroup::builder()
        .title("Audio Loopback Test")
        .description(
            "Use headphones to avoid acoustic feedback. Channel uplink is paused while active.",
        )
        .build();

    let seg_box = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    seg_box.add_css_class("linked");
    seg_box.set_valign(gtk::Align::Center);
    let loopback_off_btn = gtk::Button::with_label("Off");
    let loopback_local_btn = gtk::Button::with_label("Local");
    let loopback_server_btn = gtk::Button::with_label("Server");
    seg_box.append(&loopback_off_btn);
    seg_box.append(&loopback_local_btn);
    seg_box.append(&loopback_server_btn);
    let loopback_mode_row = adw::ActionRow::builder().title("Loopback Mode").build();
    loopback_mode_row.add_suffix(&seg_box);
    loopback_group.add(&loopback_mode_row);

    let loopback_paused_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    loopback_paused_row.set_margin_top(4);
    let loopback_paused_label =
        gtk::Label::new(Some("Not transmitting — normal channel uplink paused"));
    loopback_paused_label.add_css_class("caption");
    loopback_paused_label.set_xalign(0.0);
    loopback_paused_label.set_hexpand(true);
    loopback_paused_label.set_wrap(true);
    let loopback_paused_stop = gtk::Button::with_label("Stop");
    loopback_paused_stop.add_css_class("flat");
    loopback_paused_row.append(&loopback_paused_label);
    loopback_paused_row.append(&loopback_paused_stop);
    loopback_paused_row.set_visible(false);
    loopback_group.add(&loopback_paused_row);

    let loopback_disabled_label = gtk::Label::new(None);
    loopback_disabled_label.add_css_class("caption");
    loopback_disabled_label.add_css_class("dim-label");
    loopback_disabled_label.set_xalign(0.0);
    loopback_disabled_label.set_wrap(true);
    loopback_disabled_label.set_visible(false);
    loopback_group.add(&loopback_disabled_label);

    let loopback_level_bar = gtk::LevelBar::for_interval(0.0, 1.0);
    loopback_level_bar.set_width_request(180);
    loopback_level_bar.set_valign(gtk::Align::Center);
    let loopback_level_label = gtk::Label::new(Some("0%"));
    loopback_level_label.add_css_class("caption");
    loopback_level_label.add_css_class("numeric");
    loopback_level_label.set_width_chars(5);
    let loopback_level_row = adw::ActionRow::builder().title("Loopback Level").build();
    loopback_level_row.add_suffix(&loopback_level_bar);
    loopback_level_row.add_suffix(&loopback_level_label);
    loopback_group.add(&loopback_level_row);

    let loopback_gain_scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 1.0, 0.01);
    loopback_gain_scale.set_value(f64::from(snapshot.loopback.gain));
    loopback_gain_scale.set_draw_value(false);
    loopback_gain_scale.set_width_request(180);
    let loopback_gain_label = gtk::Label::new(Some(&format!(
        "{}%",
        (snapshot.loopback.gain * 100.0).round() as i32
    )));
    loopback_gain_label.add_css_class("caption");
    loopback_gain_label.add_css_class("numeric");
    loopback_gain_label.set_width_chars(5);
    let loopback_gain_row = adw::ActionRow::builder().title("Loopback Volume").build();
    loopback_gain_row.add_suffix(&loopback_gain_scale);
    loopback_gain_row.add_suffix(&loopback_gain_label);
    loopback_group.add(&loopback_gain_row);

    let loopback_deafen_label = gtk::Label::new(Some(
        "Muted while deafened — loopback playback is silenced.",
    ));
    loopback_deafen_label.add_css_class("caption");
    loopback_deafen_label.add_css_class("error");
    loopback_deafen_label.set_xalign(0.0);
    loopback_deafen_label.set_wrap(true);
    loopback_deafen_label.set_visible(false);
    loopback_group.add(&loopback_deafen_label);

    let loopback_telemetry_box = gtk::Box::new(gtk::Orientation::Vertical, 6);
    loopback_telemetry_box.add_css_class("card");
    loopback_telemetry_box.set_margin_top(6);
    let tel_title = gtk::Label::new(Some("SFU Round-Trip Telemetry"));
    tel_title.add_css_class("caption-heading");
    tel_title.set_xalign(0.0);
    let tel_grid = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let mk_metric = |label: &str| {
        let col = gtk::Box::new(gtk::Orientation::Vertical, 1);
        col.set_hexpand(true);
        let k = gtk::Label::new(Some(label));
        k.add_css_class("caption");
        k.add_css_class("dim-label");
        k.set_xalign(0.0);
        let v = gtk::Label::new(Some("—"));
        v.add_css_class("caption");
        v.add_css_class("numeric");
        v.set_xalign(0.0);
        col.append(&k);
        col.append(&v);
        (col, v)
    };
    let (rtt_col, loopback_rtt_val) = mk_metric("RTT");
    let (jitter_col, loopback_jitter_val) = mk_metric("Jitter");
    let (loss_col, loopback_loss_val) = mk_metric("Loss");
    let (codec_col, loopback_codec_val) = mk_metric("Codec");
    tel_grid.append(&rtt_col);
    tel_grid.append(&jitter_col);
    tel_grid.append(&loss_col);
    tel_grid.append(&codec_col);
    loopback_telemetry_box.append(&tel_title);
    loopback_telemetry_box.append(&tel_grid);
    loopback_telemetry_box.set_visible(false);
    loopback_group.add(&loopback_telemetry_box);

    let ctx_lb = Rc::clone(ctx);
    loopback_off_btn.connect_clicked(move |_| {
        spawn_session_task(&ctx_lb, |state| state.stop_loopback());
    });
    let ctx_lb = Rc::clone(ctx);
    loopback_paused_stop.connect_clicked(move |_| {
        spawn_session_task(&ctx_lb, |state| state.stop_loopback());
    });
    let ctx_lb = Rc::clone(ctx);
    loopback_local_btn.connect_clicked(move |_| {
        spawn_session_task(&ctx_lb, |state| state.set_loopback_local(true));
    });
    let ctx_lb = Rc::clone(ctx);
    loopback_server_btn.connect_clicked(move |_| {
        spawn_background_task(&ctx_lb, move |session, tx| {
            let (client, req, generation) = match session.lock() {
                Ok(mut guard) => match guard.begin_server_loopback() {
                    Ok(tuple) => tuple,
                    Err(err) => {
                        drop(guard);
                        send_result(&session, &tx, Err(err));
                        return;
                    }
                },
                Err(_) => return,
            };
            let result = match client.create_loopback_session(&req) {
                Ok(resp) => {
                    let sid = resp.session_id.clone();
                    match session.lock() {
                        Ok(mut guard) => match guard.finish_server_loopback(generation, resp) {
                            Ok(true) => Ok(()),
                            Ok(false) => {
                                drop(guard);
                                let _ = client.delete_loopback_session(&sid);
                                Ok(())
                            }
                            Err(err) => {
                                drop(guard);
                                let _ = client.delete_loopback_session(&sid);
                                Err(err)
                            }
                        },
                        Err(_) => {
                            let _ = client.delete_loopback_session(&sid);
                            Ok(())
                        }
                    }
                }
                Err(err) => {
                    if let Ok(mut guard) = session.lock() {
                        guard.set_loopback_error(Some(err.to_string()));
                    }
                    Err(SessionError::Api(err))
                }
            };
            send_result(&session, &tx, result);
        });
    });
    let ctx_lb = Rc::clone(ctx);
    let lb_gain_lbl = loopback_gain_label.clone();
    loopback_gain_scale.connect_value_changed(move |scale| {
        if *ctx_lb.syncing_audio.borrow() {
            return;
        }
        let val = scale.value() as f32;
        if let Ok(mut state) = ctx_lb.session.lock() {
            let clamped = state.set_loopback_gain(val);
            lb_gain_lbl.set_text(&format!("{}%", (clamped * 100.0).round() as i32));
        }
    });
    audio_page.add(&loopback_group);

    let mixer_group = adw::PreferencesGroup::builder()
        .title("Audio Mixer")
        .build();
    let open_mixer_btn = gtk::Button::with_label("Open Audio Plugin Mixer…");
    open_mixer_btn.set_valign(gtk::Align::Center);
    let open_mixer_row = adw::ActionRow::builder()
        .title("Standalone Mixer")
        .subtitle("Inspect IN, MON, M1, and M2 tracks with zero network uplink")
        .build();
    open_mixer_row.add_suffix(&open_mixer_btn);
    mixer_group.add(&open_mixer_row);
    let ctx_om = Rc::clone(ctx);
    open_mixer_btn.connect_clicked(move |_| {
        present_audio_mixer_window(&ctx_om);
    });
    audio_page.add(&mixer_group);

    let voice_ai_section = VoiceAiSettingsSection::build(Arc::clone(&ctx.session), &prefs);
    audio_page.add(voice_ai_section.group());

    prefs.add(&audio_page);

    let about_page = ctx
        .updater_controller
        .build_about_page(&prefs, prefs.has_css_class("mumbo-dark"));
    prefs.add(&about_page);

    let prefs_widgets = PreferencesWidgets {
        window: prefs.clone(),
        general_page: general_page.clone(),
        account_page: account_page.clone(),
        audio_page: audio_page.clone(),
        about_page: about_page.clone(),
        account_status_row,
        account_user_id_row,
        account_remembered_pw_row,
        account_storage_row,
        account_sign_in_row,
        account_sign_out_row,
        account_sign_in_btn,
        chat_mention_row,
        message_text_row,
        downlink_mode_row,
        downlink_mode_syncing,
        downlink_switching_row,
        downlink_switching_spinner,
        downlink_notice_row,
        downlink_notice_icon,
        agc_row,
        audio_role_section,
        vad_meter,
        vad_level_state,
        meter_row,
        preview_error_banner,
        preview_error_label,
        loopback_server_btn,
        loopback_disabled_label,
        loopback_paused_row,
        loopback_level_bar,
        loopback_level_label,
        loopback_gain_scale,
        loopback_gain_label,
        loopback_deafen_label,
        loopback_telemetry_box,
        loopback_rtt_val,
        loopback_jitter_val,
        loopback_loss_val,
        loopback_codec_val,
        voice_ai_section,
    };
    *ctx.prefs_widgets.borrow_mut() = Some(prefs_widgets);

    match initial_tab {
        PreferencesTab::General => {}
        PreferencesTab::Account => prefs.set_visible_page(&account_page),
        PreferencesTab::Audio => prefs.set_visible_page(&audio_page),
        PreferencesTab::About => prefs.set_visible_page(&about_page),
    }
    if let Ok(mut guard) = ctx.session.lock() {
        guard.open_preferences(initial_tab);
        let snap = guard.snapshot();
        drop(guard);
        apply_snapshot(ctx, snap);
    }

    let ctx_tab = Rc::clone(ctx);
    prefs.connect_visible_page_notify(move |win| {
        let next_tab = if win.visible_page_name().as_deref() == Some("about") {
            PreferencesTab::About
        } else if win.visible_page_name().as_deref() == Some("account") {
            PreferencesTab::Account
        } else if win
            .visible_page()
            .is_some_and(|p| p.title() == "Audio & VAD")
        {
            PreferencesTab::Audio
        } else {
            PreferencesTab::General
        };
        if let Ok(mut guard) = ctx_tab.session.lock() {
            guard.set_preferences_tab(next_tab);
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_tab, snap);
        }
    });

    let ctx_close = Rc::clone(ctx);
    prefs.connect_close_request(move |_| {
        ctx_close.updater_controller.detach_about_page();
        *ctx_close.prefs_widgets.borrow_mut() = None;
        if let Ok(mut guard) = ctx_close.session.lock() {
            guard.close_preferences();
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_close, snap);
        }
        glib::Propagation::Proceed
    });

    prefs.present();
}

fn sync_preferences_widgets(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let Some(pw) = ctx.prefs_widgets.borrow().clone() else {
        return;
    };

    if let Some(notice) = snapshot.credential_store_fallback_notice.as_deref() {
        pw.account_storage_row.set_subtitle(notice);
    } else {
        pw.account_storage_row.set_subtitle(
            "Credentials are stored in the system keyring (Secret Service). No plaintext tokens are written to disk.",
        );
    }

    if !snapshot.is_connected {
        pw.account_status_row.set_title("Not connected");
        pw.account_status_row
            .set_subtitle("Connect to a server to sign in or create an account.");
        pw.account_user_id_row.set_visible(false);
        pw.account_remembered_pw_row.set_visible(false);
        pw.account_sign_in_row.set_visible(true);
        pw.account_sign_in_btn.set_sensitive(false);
        pw.account_sign_out_row.set_visible(false);
    } else if snapshot.is_credential_store_locked() {
        let name = snapshot
            .auth_summary
            .as_ref()
            .map(|s| s.preferred_display_label())
            .or_else(|| {
                snapshot
                    .local_identity
                    .as_deref()
                    .filter(|s| !s.starts_with("usr_"))
            })
            .unwrap_or("Account");
        pw.account_status_row
            .set_title(&format!("{name} (credentials locked)"));
        pw.account_status_row
            .set_subtitle("Unlock system keyring to continue without switching to Guest.");
        pw.account_user_id_row.set_visible(false);
        pw.account_remembered_pw_row.set_visible(false);
        pw.account_sign_in_row.set_visible(false);
        pw.account_sign_in_btn.set_sensitive(false);
        pw.account_sign_out_row.set_visible(false);
    } else if let Some(summary) = snapshot.auth_summary.as_ref().filter(|s| !s.is_guest) {
        let subtitle = match summary.preferred_handle() {
            Some(username) => format!("Signed in as @{username}"),
            None => "Signed in".to_string(),
        };
        pw.account_status_row
            .set_title(summary.preferred_display_label());
        pw.account_status_row.set_subtitle(&subtitle);
        // Technical raw `usr_...` ID appears strictly in this dedicated row.
        pw.account_user_id_row.set_subtitle(&summary.user_id);
        pw.account_user_id_row.set_visible(true);
        pw.account_remembered_pw_row
            .set_subtitle(if snapshot.active_has_remembered_password {
                "Saved in system keyring"
            } else {
                "Not saved"
            });
        pw.account_remembered_pw_row.set_visible(true);
        pw.account_sign_in_row.set_visible(false);
        pw.account_sign_in_btn.set_sensitive(false);
        pw.account_sign_out_row.set_visible(true);
    } else {
        let guest_label =
            preferred_display_label_parts(None, None, snapshot.local_identity.as_deref(), true);
        pw.account_status_row
            .set_title(&format!("{guest_label} (Guest)"));
        pw.account_status_row
            .set_subtitle("Not signed in to a server account.");
        pw.account_user_id_row.set_visible(false);
        pw.account_remembered_pw_row.set_subtitle("Not saved");
        pw.account_remembered_pw_row.set_visible(true);
        pw.account_sign_in_row.set_visible(true);
        pw.account_sign_in_btn.set_sensitive(true);
        pw.account_sign_out_row.set_visible(false);
    }

    if pw.chat_mention_row.is_active() != snapshot.audio_settings.notify_chat_mention {
        pw.chat_mention_row
            .set_active(snapshot.audio_settings.notify_chat_mention);
    }
    if pw.message_text_row.is_active() != snapshot.audio_settings.show_message_text_in_alerts {
        pw.message_text_row
            .set_active(snapshot.audio_settings.show_message_text_in_alerts);
    }

    let in_voice = matches!(snapshot.voice_state, VoiceConnectionState::Connected { .. });
    let preview_active = snapshot.local_mic_preview_active;
    let preview_level = if in_voice {
        f64::from(snapshot.local_input_monitor_level.clamp(0.0, 1.0))
    } else if preview_active {
        f64::from(snapshot.local_mic_preview_level.clamp(0.0, 1.0))
    } else {
        0.0
    };
    pw.vad_level_state.set(preview_level);
    pw.vad_meter.queue_draw();
    let meter_sub = if in_voice && (snapshot.is_muted || snapshot.is_deafened) {
        format!(
            "Live local monitor · Muted ({:.1} dBFS · zero SFU uplink)",
            snapshot.local_input_monitor_dbfs
        )
    } else if in_voice {
        format!(
            "Live local monitor ({:.1} dBFS)",
            snapshot.local_input_monitor_dbfs
        )
    } else if preview_active {
        format!(
            "Live local monitor · Zero network uplink ({})",
            format_dbfs_percent_label(preview_level as f32, true)
        )
    } else {
        format!(
            "Idle (0% mic capture · {})",
            format_dbfs_percent_label(0.0, true)
        )
    };
    pw.meter_row.set_subtitle(&meter_sub);

    let hi_res = snapshot.audio_settings.hi_res_audio;
    let dl_picker = snapshot.downlink_audio_picker_state();
    let dl_target_idx = match dl_picker.effective_selected_mode {
        DownlinkAudioMode::Mixed => 0,
        DownlinkAudioMode::Direct => 1,
    };
    pw.downlink_mode_syncing.set(true);
    if pw.downlink_mode_row.selected() != dl_target_idx {
        pw.downlink_mode_row.set_selected(dl_target_idx);
    }
    pw.downlink_mode_syncing.set(false);
    pw.downlink_mode_row.set_sensitive(!dl_picker.is_disabled);
    if let Some(reason) = dl_picker.disabled_reason {
        pw.downlink_mode_row.set_subtitle("");
        pw.downlink_notice_icon
            .set_icon_name(Some(reason.icon_name()));
        pw.downlink_notice_icon
            .remove_css_class("mumbo-audio-mix-warning-text");
        if reason.is_warning() {
            pw.downlink_notice_icon
                .add_css_class("mumbo-audio-mix-warning-text");
        }
        pw.downlink_notice_row.set_title(match reason {
            crate::state::DownlinkAudioPickerDisabledReason::E2ee => "Encrypted Channel (E2EE)",
            crate::state::DownlinkAudioPickerDisabledReason::ServerUnsupported => {
                "Server Mixing Unsupported"
            }
            crate::state::DownlinkAudioPickerDisabledReason::MixerUnavailable => {
                "Server Mixer Unavailable"
            }
        });
        pw.downlink_notice_row.set_subtitle(dl_picker.footnote);
        pw.downlink_notice_row.set_visible(true);
    } else {
        pw.downlink_mode_row.set_subtitle(dl_picker.footnote);
        pw.downlink_notice_row.set_visible(false);
    }
    pw.downlink_switching_row
        .set_visible(dl_picker.is_mode_switch_in_flight);
    if dl_picker.is_mode_switch_in_flight {
        pw.downlink_switching_spinner.start();
    } else {
        pw.downlink_switching_spinner.stop();
    }
    pw.audio_role_section.refresh(snapshot);
    pw.voice_ai_section.refresh();
    pw.agc_row.set_sensitive(!hi_res);
    pw.agc_row.set_subtitle(if hi_res {
        "Automatically bypassed in Hi-Res Audio mode to preserve dynamic range."
    } else {
        "Applies speech-only gain leveling after the VAD gate so continuous speech never decays below threshold or pumps during silence."
    });

    if let Some(err) = &snapshot.mic_preview_error {
        pw.preview_error_label.set_text(err);
        pw.preview_error_banner.set_visible(true);
    } else {
        pw.preview_error_banner.set_visible(false);
    }

    let lb_active = snapshot.loopback.mode.is_active();
    let lb_server = snapshot.loopback.mode == LoopbackMode::Server;
    pw.loopback_paused_row.set_visible(lb_active);
    pw.loopback_telemetry_box.set_visible(lb_server);
    pw.loopback_deafen_label.set_visible(snapshot.is_deafened);

    let server_enabled = snapshot.loopback_disabled_reason.is_none();
    pw.loopback_server_btn.set_sensitive(server_enabled);
    pw.loopback_disabled_label.set_visible(!server_enabled);
    if let Some(reason) = &snapshot.loopback_disabled_reason {
        pw.loopback_disabled_label.set_text(reason);
    }

    *ctx.syncing_audio.borrow_mut() = true;
    pw.loopback_gain_scale
        .set_value(f64::from(snapshot.loopback.gain));
    pw.loopback_gain_label.set_text(&format!(
        "{}%",
        (snapshot.loopback.gain * 100.0).round() as i32
    ));
    *ctx.syncing_audio.borrow_mut() = false;

    let display_level = if !lb_active || snapshot.is_deafened {
        0.0
    } else {
        snapshot.loopback.audio_level
    };
    pw.loopback_level_bar
        .set_value(f64::from(display_level.clamp(0.0, 1.0)));
    pw.loopback_level_label.set_text(&format!(
        "{}%",
        (display_level.clamp(0.0, 1.0) * 100.0).round() as i32
    ));
    if lb_server {
        if let Some(tel) = &snapshot.loopback.telemetry {
            pw.loopback_rtt_val.set_text(
                &tel.rtt_ms
                    .map(|v| format!("{v} ms"))
                    .unwrap_or_else(|| "—".to_string()),
            );
            pw.loopback_jitter_val.set_text(
                &tel.jitter_ms
                    .map(|v| format!("{v:.1} ms"))
                    .unwrap_or_else(|| "—".to_string()),
            );
            pw.loopback_loss_val.set_text(
                &tel.packet_loss_pct
                    .map(|v| format!("{v:.1}%"))
                    .unwrap_or_else(|| "—".to_string()),
            );
            pw.loopback_codec_val
                .set_text(tel.audio_codec.as_deref().unwrap_or("opus"));
        }
    }
}

fn drive_audio_mix_sync(ctx: &Rc<UiContext>) {
    let (work, refresh_work) = match ctx.session.try_lock() {
        Ok(mut guard) => (
            guard.take_due_audio_mix_network_work(),
            guard.take_due_join_token_refresh(),
        ),
        Err(_) => return,
    };

    if let Some(work) = work {
        let session = Arc::clone(&ctx.session);
        let tx = ctx.tx.clone();
        std::thread::spawn(move || {
            let outcome = work.execute();
            if let Ok(mut guard) = session.lock() {
                if guard.apply_audio_mix_network_outcome(outcome) {
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast: None,
                    });
                }
            }
        });
    }

    if let Some(refresh) = refresh_work {
        let session = Arc::clone(&ctx.session);
        let tx = ctx.tx.clone();
        std::thread::spawn(move || {
            let res = refresh.client.refresh_join_token(
                &refresh.channel_id,
                &refresh.request,
                refresh.auth_bearer.as_deref(),
            );
            if let Ok(mut guard) = session.lock() {
                match res {
                    Ok((token, _routing, _timing)) => {
                        if guard.apply_refreshed_join_token(
                            refresh.epoch,
                            refresh.scope_gen,
                            &refresh.channel_id,
                            &token,
                        ) {
                            let _ = tx.send(UiUpdate {
                                snapshot: guard.snapshot(),
                                toast: None,
                            });
                        }
                    }
                    Err(_) => {
                        guard.fail_join_token_refresh(refresh.epoch, refresh.scope_gen);
                    }
                }
            }
        });
    }
}

/// Builds a Tier-3 scroll-safe downlink route badge (`Server Mix` vs
/// `Split Track · Local FX`) using flat CSS alpha tints and hairline borders
/// (zero per-row blur shaders per `docs/UI_DESIGN_RULES.md`).
fn build_audio_mix_route_badge(
    kind: AudioMixBadgeKind,
    is_pending: bool,
    on_accent: bool,
) -> gtk::Box {
    let badge = gtk::Box::new(gtk::Orientation::Horizontal, 4);
    badge.add_css_class("mumbo-audio-mix-badge");
    if on_accent {
        badge.add_css_class("mumbo-audio-mix-badge-on-accent");
    } else if kind.is_accent() {
        badge.add_css_class("mumbo-audio-mix-badge-accent");
    } else {
        badge.add_css_class("mumbo-audio-mix-badge-neutral");
    }
    badge.set_valign(gtk::Align::Center);
    badge.set_halign(gtk::Align::Start);

    if is_pending {
        let spinner = gtk::Spinner::new();
        spinner.set_size_request(11, 11);
        spinner.set_valign(gtk::Align::Center);
        spinner.start();
        badge.append(&spinner);
    } else {
        let icon = gtk::Image::from_icon_name(kind.icon_name());
        icon.set_pixel_size(11);
        icon.set_valign(gtk::Align::Center);
        badge.append(&icon);
    }

    let lbl = gtk::Label::new(Some(kind.label()));
    lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
    badge.append(&lbl);

    let a11y_label = format!("Downlink Audio: {}", kind.a11y_value());
    badge.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
    badge.set_tooltip_text(Some(kind.a11y_value()));
    badge
}

/// Builds the reusable per-user downlink audio routing section embedded in BOTH
/// `build_user_audio_popover` and `AudioPluginMixerView` remote user tracks.
fn build_per_user_audio_mix_widgets(
    ctx: &Rc<UiContext>,
    identity: &str,
    snapshot: &SessionSnapshot,
) -> PerUserAudioMixWidgets {
    let root = gtk::Box::new(gtk::Orientation::Vertical, 8);

    // Persistent header row: "Downlink Audio" + crossfading route badge stack
    // (`Server Mix` <-> `Split Track · Local FX`, `stateCrossfade` 180ms / 0ms reduced).
    let header_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let title_lbl = gtk::Label::new(Some("Downlink Audio"));
    title_lbl.add_css_class("caption");
    title_lbl.add_css_class("dim-label");
    title_lbl.set_xalign(0.0);
    title_lbl.set_hexpand(true);

    let badge_stack = gtk::Stack::new();
    badge_stack.set_hhomogeneous(false);
    badge_stack.set_vhomogeneous(false);
    let anim_on = animations_enabled();
    badge_stack.set_interpolate_size(anim_on);
    badge_stack.set_transition_type(if anim_on {
        gtk::StackTransitionType::Crossfade
    } else {
        gtk::StackTransitionType::None
    });
    badge_stack.set_transition_duration(effective_motion_duration_ms(
        MOTION_STATE_CROSSFADE_MS,
        anim_on,
    ));

    header_row.append(&title_lbl);
    header_row.append(&badge_stack);

    let body_box = gtk::Box::new(gtk::Orientation::Vertical, 8);
    root.append(&header_row);
    root.append(&body_box);

    let widgets = PerUserAudioMixWidgets {
        root,
        badge_stack,
        body_box,
        last_state: Rc::new(RefCell::new(None)),
    };
    refresh_per_user_audio_mix_widgets(ctx, &widgets, identity, snapshot);
    widgets
}

fn refresh_per_user_audio_mix_widgets(
    ctx: &Rc<UiContext>,
    widgets: &PerUserAudioMixWidgets,
    identity: &str,
    snapshot: &SessionSnapshot,
) {
    let state = snapshot.per_user_audio_mix_control_state(identity);
    if widgets.last_state.borrow().as_ref() == Some(&state) {
        return;
    }
    *widgets.last_state.borrow_mut() = Some(state.clone());

    let anim_on = animations_enabled();
    widgets.badge_stack.set_interpolate_size(anim_on);
    widgets.badge_stack.set_transition_type(if anim_on {
        gtk::StackTransitionType::Crossfade
    } else {
        gtk::StackTransitionType::None
    });
    widgets
        .badge_stack
        .set_transition_duration(effective_motion_duration_ms(
            MOTION_STATE_CROSSFADE_MS,
            anim_on,
        ));
    let badge_page_name = match (state.badge_kind, state.is_pending) {
        (AudioMixBadgeKind::ServerMix, false) => "server_mix",
        (AudioMixBadgeKind::ServerMix, true) => "server_mix_pending",
        (AudioMixBadgeKind::SplitTrackLocalFx, false) => "split_fx",
        (AudioMixBadgeKind::SplitTrackLocalFx, true) => "split_fx_pending",
    };
    if widgets.badge_stack.child_by_name(badge_page_name).is_none() {
        let badge = build_audio_mix_route_badge(state.badge_kind, state.is_pending, false);
        widgets.badge_stack.add_named(&badge, Some(badge_page_name));
    }
    widgets.badge_stack.set_visible_child_name(badge_page_name);

    while let Some(child) = widgets.body_box.first_child() {
        widgets.body_box.remove(&child);
    }

    match &state.interaction_mode {
        PerUserAudioMixInteractionMode::ActiveMixed { .. } => {
            let toggle_btn = gtk::Button::new();
            toggle_btn.set_hexpand(true);
            let btn_inner = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            btn_inner.set_halign(gtk::Align::Center);
            let btn_icon = gtk::Image::from_icon_name(state.toggle_button_icon);
            btn_icon.set_pixel_size(14);
            let btn_lbl = gtk::Label::new(Some(state.toggle_button_title));
            btn_inner.append(&btn_icon);
            btn_inner.append(&btn_lbl);
            toggle_btn.set_child(Some(&btn_inner));
            toggle_btn.set_sensitive(!state.is_toggle_disabled);
            if let Some(tip) = state.tooltip {
                toggle_btn.set_tooltip_text(Some(tip));
            }
            toggle_btn
                .update_property(&[gtk::accessible::Property::Label(state.toggle_button_title)]);

            let ctx_t = Rc::clone(ctx);
            let id_t = identity.to_string();
            let next_manual = state.toggle_action_sets_manual_split_to;
            toggle_btn.connect_clicked(move |_| {
                if let Ok(mut guard) = ctx_t.session.lock() {
                    guard.set_user_manual_split(&id_t, next_manual);
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_t, snap);
                    drive_audio_mix_sync(&ctx_t);
                }
            });
            widgets.body_box.append(&toggle_btn);

            if let Some(note) = state.inline_note {
                let note_lbl = gtk::Label::new(Some(note));
                note_lbl.add_css_class("caption");
                note_lbl.add_css_class("dim-label");
                note_lbl.set_xalign(0.0);
                note_lbl.set_wrap(true);
                widgets.body_box.append(&note_lbl);
            }

            if let Some(err_text) = state.scoped_error_message.as_deref() {
                let err_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
                let warn_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
                warn_icon.add_css_class("mumbo-audio-mix-warning-text");
                warn_icon.set_valign(gtk::Align::Start);
                let err_lbl = gtk::Label::new(Some(err_text));
                err_lbl.add_css_class("caption");
                err_lbl.add_css_class("mumbo-audio-mix-warning-text");
                err_lbl.set_xalign(0.0);
                err_lbl.set_wrap(true);
                err_lbl.set_hexpand(true);
                err_row.append(&warn_icon);
                err_row.append(&err_lbl);
                widgets.body_box.append(&err_row);
            }
        }
        PerUserAudioMixInteractionMode::DirectClientOverride {
            persisted_manual_split,
            is_mode_switch_in_flight,
            ..
        } => {
            // Editable per-user choice even while default mode is Direct Per-User.
            let seg_box = gtk::Box::new(gtk::Orientation::Horizontal, 0);
            seg_box.add_css_class("linked");
            seg_box.update_property(&[gtk::accessible::Property::Label("Per-User Audio Routing")]);

            let server_mix_btn = gtk::ToggleButton::with_label("Server Mix");
            server_mix_btn.set_hexpand(true);
            let independent_btn = gtk::ToggleButton::with_label("Independent Track");
            independent_btn.set_hexpand(true);
            independent_btn.set_group(Some(&server_mix_btn));
            server_mix_btn.set_active(!*persisted_manual_split);
            independent_btn.set_active(*persisted_manual_split);

            let ctx_s1 = Rc::clone(ctx);
            let id_s1 = identity.to_string();
            server_mix_btn.connect_toggled(move |btn| {
                if !btn.is_active() {
                    return;
                }
                if let Ok(mut guard) = ctx_s1.session.lock() {
                    guard.set_user_manual_split(&id_s1, false);
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_s1, snap);
                    drive_audio_mix_sync(&ctx_s1);
                }
            });

            let ctx_s2 = Rc::clone(ctx);
            let id_s2 = identity.to_string();
            independent_btn.connect_toggled(move |btn| {
                if !btn.is_active() {
                    return;
                }
                if let Ok(mut guard) = ctx_s2.session.lock() {
                    guard.set_user_manual_split(&id_s2, true);
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_s2, snap);
                    drive_audio_mix_sync(&ctx_s2);
                }
            });

            seg_box.append(&server_mix_btn);
            seg_box.append(&independent_btn);
            widgets.body_box.append(&seg_box);

            if let Some(note) = state.inline_note {
                let note_lbl = gtk::Label::new(Some(note));
                note_lbl.add_css_class("caption");
                note_lbl.add_css_class("dim-label");
                note_lbl.set_xalign(0.0);
                note_lbl.set_wrap(true);
                widgets.body_box.append(&note_lbl);
            }

            let switch_btn = gtk::Button::new();
            switch_btn.set_hexpand(true);
            switch_btn.add_css_class("suggested-action");
            let switch_inner = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            switch_inner.set_halign(gtk::Align::Center);
            if *is_mode_switch_in_flight {
                let sp = gtk::Spinner::new();
                sp.set_size_request(12, 12);
                sp.start();
                switch_inner.append(&sp);
            } else {
                let ic = gtk::Image::from_icon_name(AudioMixBadgeKind::ServerMix.icon_name());
                ic.set_pixel_size(14);
                switch_inner.append(&ic);
            }
            switch_inner.append(&gtk::Label::new(Some("Switch to Server Mixed")));
            switch_btn.set_child(Some(&switch_inner));
            switch_btn.set_sensitive(!*is_mode_switch_in_flight);
            switch_btn
                .update_property(&[gtk::accessible::Property::Label("Switch to Server Mixed")]);

            let ctx_sw = Rc::clone(ctx);
            switch_btn.connect_clicked(move |_| {
                if let Ok(mut guard) = ctx_sw.session.lock() {
                    guard.set_preferred_downlink_audio_mode(DownlinkAudioMode::Mixed);
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_sw, snap);
                    drive_audio_mix_sync(&ctx_sw);
                }
            });
            widgets.body_box.append(&switch_btn);
        }
        PerUserAudioMixInteractionMode::Disabled { reason } => {
            let disabled_btn = gtk::Button::new();
            disabled_btn.set_hexpand(true);
            let btn_inner = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            btn_inner.set_halign(gtk::Align::Center);
            let btn_icon =
                gtk::Image::from_icon_name(AudioMixBadgeKind::SplitTrackLocalFx.icon_name());
            btn_icon.set_pixel_size(14);
            btn_inner.append(&btn_icon);
            btn_inner.append(&gtk::Label::new(Some("Split Track")));
            disabled_btn.set_child(Some(&btn_inner));
            disabled_btn.set_sensitive(false);
            disabled_btn.set_tooltip_text(Some(reason.footnote()));
            widgets.body_box.append(&disabled_btn);

            let note_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
            let icon = gtk::Image::from_icon_name(reason.icon_name());
            icon.set_valign(gtk::Align::Start);
            if reason.is_warning() {
                icon.add_css_class("mumbo-audio-mix-warning-text");
            } else {
                icon.add_css_class("dim-label");
            }
            let note_lbl = gtk::Label::new(Some(reason.footnote()));
            note_lbl.add_css_class("caption");
            note_lbl.add_css_class("dim-label");
            note_lbl.set_xalign(0.0);
            note_lbl.set_wrap(true);
            note_lbl.set_hexpand(true);
            note_row.append(&icon);
            note_row.append(&note_lbl);
            widgets.body_box.append(&note_row);
        }
    }
}

/// Presents or focuses the live Connection Stats & Server Info window,
/// displaying server info plus live downlink audio mode, track count
/// (`Mixed: 1 track (+N split)` vs `Direct: M tracks`), and fallback reason.
fn present_connection_stats_window(ctx: &Rc<UiContext>) {
    if let Some(existing) = ctx.stats_widgets.borrow().clone() {
        let snap = ctx.latest_snapshot.borrow().clone();
        sync_connection_stats_widgets(ctx, &snap);
        existing.window.present();
        return;
    }

    let snapshot = ctx.latest_snapshot.borrow().clone();
    let header = adw::HeaderBar::new();

    let body = gtk::Box::new(gtk::Orientation::Vertical, 16);
    body.set_margin_start(16);
    body.set_margin_end(16);
    body.set_margin_top(16);
    body.set_margin_bottom(16);

    let server_group = adw::PreferencesGroup::builder().title("Server").build();
    let server_name_row = adw::ActionRow::builder().title("Server").build();
    let server_version_row = adw::ActionRow::builder().title("Version").build();
    let channels_row = adw::ActionRow::builder().title("Channels").build();
    let latency_row = adw::ActionRow::builder().title("Latency").build();
    let voice_channel_row = adw::ActionRow::builder().title("Voice Channel").build();
    server_group.add(&server_name_row);
    server_group.add(&server_version_row);
    server_group.add(&channels_row);
    server_group.add(&latency_row);
    server_group.add(&voice_channel_row);
    body.append(&server_group);

    let media_group = adw::PreferencesGroup::builder().title("Media").build();
    let downlink_row = adw::ActionRow::builder().title("Downlink Audio").build();
    let downlink_val_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    downlink_val_box.set_valign(gtk::Align::Center);
    downlink_val_box.set_halign(gtk::Align::End);
    let downlink_primary_label = gtk::Label::new(None);
    downlink_primary_label.add_css_class("numeric");
    downlink_primary_label.set_xalign(1.0);
    let downlink_reason_label = gtk::Label::new(None);
    downlink_reason_label.add_css_class("caption");
    downlink_reason_label.add_css_class("dim-label");
    downlink_reason_label.set_xalign(1.0);
    downlink_reason_label.set_visible(false);
    downlink_val_box.append(&downlink_primary_label);
    downlink_val_box.append(&downlink_reason_label);
    downlink_row.add_suffix(&downlink_val_box);

    let format_row = adw::ActionRow::builder().title("Audio Format").build();
    let capability_row = adw::ActionRow::builder().title("Server Audio Mix").build();
    media_group.add(&downlink_row);
    media_group.add(&format_row);
    media_group.add(&capability_row);
    body.append(&media_group);

    let scroll = gtk::ScrolledWindow::new();
    scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    scroll.set_vexpand(true);
    scroll.set_child(Some(&body));

    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&scroll));

    let win = adw::Window::builder()
        .title("Connection Stats & Server Info")
        .transient_for(&ctx.widgets.window)
        .modal(false)
        .default_width(420)
        .default_height(480)
        .content(&toolbar)
        .build();
    win.add_css_class("mumbo-glass-dialog");
    win.set_destroy_with_parent(true);
    sync_appearance_class(&win, snapshot.audio_settings.appearance);

    let sw = ConnectionStatsWidgets {
        window: win.clone(),
        server_name_row,
        server_version_row,
        channels_row,
        latency_row,
        voice_channel_row,
        downlink_row,
        downlink_primary_label,
        downlink_reason_label,
        format_row,
        capability_row,
    };
    *ctx.stats_widgets.borrow_mut() = Some(sw);
    sync_connection_stats_widgets(ctx, &snapshot);

    let ctx_close = Rc::clone(ctx);
    win.connect_close_request(move |_| {
        *ctx_close.stats_widgets.borrow_mut() = None;
        glib::Propagation::Proceed
    });

    win.present();
}

fn sync_connection_stats_widgets(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let Some(sw) = ctx.stats_widgets.borrow().clone() else {
        return;
    };
    sync_appearance_class(&sw.window, snapshot.audio_settings.appearance);

    if let Some(info) = &snapshot.server_info {
        sw.server_name_row.set_subtitle(&info.name);
        sw.server_version_row.set_subtitle(&format!(
            "v{} · Protocol {}",
            info.version, info.protocol_version
        ));
        sw.channels_row
            .set_subtitle(&info.channel_count.to_string());
    } else {
        sw.server_name_row.set_subtitle("Not connected");
        sw.server_version_row.set_subtitle("—");
        sw.channels_row.set_subtitle("0");
    }

    let rtt = snapshot
        .latency_ms
        .map(|ms| format!("{ms} ms"))
        .unwrap_or_else(|| "—".to_string());
    sw.latency_row.set_subtitle(&rtt);

    let voice_channel_label = snapshot
        .active_channel_id
        .as_deref()
        .map(|id| {
            snapshot
                .flat_channels
                .iter()
                .find(|e| e.channel.id == id)
                .map(|e| e.channel.name.clone())
                .unwrap_or_else(|| id.to_string())
        })
        .unwrap_or_else(|| "Not in voice".to_string());
    sw.voice_channel_row.set_subtitle(&voice_channel_label);

    let status = &snapshot.downlink_audio;
    let primary = format_downlink_audio_stats_primary(status);
    let reason_opt = format_downlink_audio_fallback_reason(status);
    sw.downlink_primary_label.set_text(&primary);
    sw.downlink_reason_label
        .remove_css_class("mumbo-audio-mix-warning-text");
    sw.downlink_reason_label.remove_css_class("dim-label");
    if let Some(reason_text) = reason_opt {
        sw.downlink_reason_label.set_text(reason_text);
        if status.reason == AudioMixReason::MixerUnavailable {
            sw.downlink_reason_label
                .add_css_class("mumbo-audio-mix-warning-text");
        } else {
            sw.downlink_reason_label.add_css_class("dim-label");
        }
        sw.downlink_reason_label.set_visible(true);
        let a11y = format!("Downlink Audio: {primary}, {reason_text}");
        sw.downlink_row
            .update_property(&[gtk::accessible::Property::Label(&a11y)]);
    } else {
        sw.downlink_reason_label.set_text("");
        sw.downlink_reason_label.set_visible(false);
        let a11y = format!("Downlink Audio: {primary}");
        sw.downlink_row
            .update_property(&[gtk::accessible::Property::Label(&a11y)]);
    }

    let format_label = if status.effective_mode == DownlinkAudioMode::Mixed {
        let khz = status.sample_rate_hz / 1_000;
        let ch = if status.channels >= 2 {
            "Stereo"
        } else {
            "Mono"
        };
        format!("{khz} kHz · {ch} · Server Mix")
    } else {
        format!(
            "48 kHz Opus · {}",
            format_bitrate_tier_label(snapshot.audio_settings.audio_bitrate_bps)
        )
    };
    sw.format_row.set_subtitle(&format_label);

    let cap_label = if status.server_supports_audio_mix {
        "Supported"
    } else {
        "Not advertised"
    };
    sw.capability_row.set_subtitle(cap_label);
}

fn select_mixer_track(mw: &MixerWidgets, idx: usize, track_label: &str) {
    mw.selected_track_idx.set(idx);
    *mw.selected_remote_identity.borrow_mut() = None;
    mw.detail_stack
        .set_visible_child_name(&format!("track-{idx}"));
    mw.title_label.set_text(track_label);
    for (row_idx, row_btn) in mw.sidebar_rows.iter().enumerate() {
        if row_idx == idx {
            row_btn.add_css_class("mumbo-mixer-sidebar-row-selected");
        } else {
            row_btn.remove_css_class("mumbo-mixer-sidebar-row-selected");
        }
    }
    if mw.split_view.is_collapsed() {
        mw.split_view.set_show_content(true);
    }
}

fn select_remote_mixer_track(
    ctx: &Rc<UiContext>,
    mw: &MixerWidgets,
    identity: &str,
    display_name: &str,
) {
    *mw.selected_remote_identity.borrow_mut() = Some(identity.to_string());
    *mw.last_remote_render_sig.borrow_mut() = String::new();
    for row_btn in &mw.sidebar_rows {
        row_btn.remove_css_class("mumbo-mixer-sidebar-row-selected");
    }
    mw.title_label.set_text(display_name);
    mw.detail_stack.set_visible_child_name("remote-user");
    let snap = ctx.latest_snapshot.borrow().clone();
    sync_mixer_remote_users(ctx, mw, &snap);
    if mw.split_view.is_collapsed() {
        mw.split_view.set_show_content(true);
    }
}

fn sync_mixer_remote_users(ctx: &Rc<UiContext>, mw: &MixerWidgets, snapshot: &SessionSnapshot) {
    let mut selected_remote = mw.selected_remote_identity.borrow().clone();
    if let Some(ref sel_id) = selected_remote {
        if !snapshot
            .remote_mixer_tracks
            .iter()
            .any(|t| t.identity == *sel_id)
        {
            selected_remote = None;
            *mw.selected_remote_identity.borrow_mut() = None;
            let idx = mw.selected_track_idx.get();
            let title = snapshot
                .mixer_tracks
                .get(idx)
                .map(|t| t.label)
                .unwrap_or("Input Mic");
            select_mixer_track(mw, idx, title);
        }
    }

    let has_remotes = !snapshot.remote_mixer_tracks.is_empty();
    mw.remote_section_sep.set_visible(has_remotes);
    mw.remote_section_heading.set_visible(has_remotes);
    mw.remote_sidebar_box.set_visible(has_remotes);

    let mut sig = format!(
        "{:?}|{:?}|{:?}|{}|{}|{}|{}|{}|{:?}|",
        snapshot.audio_settings.preferred_downlink_audio_mode,
        snapshot.downlink_audio.effective_mode,
        snapshot.downlink_audio.reason,
        snapshot.downlink_audio.server_supports_audio_mix,
        snapshot.downlink_audio.is_e2ee_channel,
        snapshot.downlink_audio.is_mode_switch_in_flight,
        snapshot.downlink_audio.is_mixer_healthy,
        snapshot.is_connected,
        selected_remote
    );
    for t in &snapshot.remote_mixer_tracks {
        sig.push_str(&format!(
            "{}:{}:{}:{}:{}:{}:{:?};",
            t.identity,
            t.display_name,
            t.muted,
            t.manual_split,
            t.is_split,
            t.is_pending,
            t.scoped_error
        ));
        for fx in &t.effects {
            sig.push_str(&format!("{}={}({});", fx.id, fx.name, fx.enabled));
        }
    }
    if mw.last_remote_render_sig.borrow().as_str() == sig {
        if let Some(rv) = mw.remote_volume_widgets.borrow().clone() {
            if let Some(track) = snapshot
                .remote_mixer_tracks
                .iter()
                .find(|t| t.identity == rv.identity)
            {
                if (rv.scale.value() - track.volume).abs() > 1e-3 {
                    rv.syncing.set(true);
                    rv.scale.set_value(track.volume);
                    rv.syncing.set(false);
                    rv.value_label
                        .set_text(&format_volume_percent(track.volume));
                }
            }
        }
        return;
    }
    *mw.last_remote_render_sig.borrow_mut() = sig;

    while let Some(child) = mw.remote_sidebar_box.first_child() {
        mw.remote_sidebar_box.remove(&child);
    }

    for track in &snapshot.remote_mixer_tracks {
        let is_selected = selected_remote.as_deref() == Some(track.identity.as_str());
        let ctrl_state = snapshot.per_user_audio_mix_control_state(&track.identity);

        let row_btn = gtk::Button::new();
        row_btn.add_css_class("flat");
        row_btn.add_css_class("mumbo-mixer-sidebar-row");
        if is_selected {
            row_btn.add_css_class("mumbo-mixer-sidebar-row-selected");
        }

        let row_outer = gtk::Box::new(gtk::Orientation::Vertical, 4);
        let top_line = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let usr_badge = gtk::Label::new(Some("USR"));
        usr_badge.add_css_class("mumbo-mixer-badge");
        usr_badge.set_valign(gtk::Align::Center);
        let name_lbl = gtk::Label::new(Some(&track.display_name));
        name_lbl.add_css_class("body");
        name_lbl.set_xalign(0.0);
        name_lbl.set_hexpand(true);
        name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
        top_line.append(&usr_badge);
        top_line.append(&name_lbl);
        if track.enabled_effect_count > 0 {
            let fx_count = gtk::Label::new(Some(&track.enabled_effect_count.to_string()));
            fx_count.add_css_class("caption");
            fx_count.add_css_class("numeric");
            fx_count.add_css_class("mumbo-audio-mix-badge");
            if is_selected {
                fx_count.add_css_class("mumbo-audio-mix-badge-on-accent");
            } else {
                fx_count.add_css_class("mumbo-audio-mix-badge-neutral");
            }
            top_line.append(&fx_count);
        }
        row_outer.append(&top_line);

        let route_badge =
            build_audio_mix_route_badge(ctrl_state.badge_kind, ctrl_state.is_pending, is_selected);
        row_outer.append(&route_badge);
        row_btn.set_child(Some(&row_outer));

        let ctx_sel = Rc::clone(ctx);
        let id_sel = track.identity.clone();
        let name_sel = track.display_name.clone();
        row_btn.connect_clicked(move |_| {
            let maybe_mw = ctx_sel.mixer_widgets.borrow().clone();
            if let Some(mw_ref) = maybe_mw {
                select_remote_mixer_track(&ctx_sel, &mw_ref, &id_sel, &name_sel);
            }
        });
        mw.remote_sidebar_box.append(&row_btn);
    }

    if let Some(ref sel_id) = selected_remote {
        if let Some(track) = snapshot
            .remote_mixer_tracks
            .iter()
            .find(|t| t.identity == *sel_id)
        {
            mw.title_label.set_text(&track.display_name);
            rebuild_remote_mixer_detail_box(ctx, mw, track, snapshot);
        } else {
            *mw.remote_volume_widgets.borrow_mut() = None;
        }
    } else {
        *mw.remote_volume_widgets.borrow_mut() = None;
    }
}

fn rebuild_remote_mixer_detail_box(
    ctx: &Rc<UiContext>,
    mw: &MixerWidgets,
    track: &RemoteMixerTrackState,
    snapshot: &SessionSnapshot,
) {
    let detail_box = &mw.remote_detail_box;
    while let Some(child) = detail_box.first_child() {
        detail_box.remove(&child);
    }

    // 1. Remote track audio-mix header card (MumboRemoteTrackMixHeaderCard parity).
    let header_card = gtk::Box::new(gtk::Orientation::Vertical, 10);
    header_card.add_css_class("mumbo-mixer-card");
    let title_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let user_icon = gtk::Image::from_icon_name("audio-speakers-symbolic");
    user_icon.set_valign(gtk::Align::Center);
    let name_lbl = gtk::Label::new(Some(&track.display_name));
    name_lbl.add_css_class("heading");
    name_lbl.set_xalign(0.0);
    name_lbl.set_hexpand(true);
    name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
    title_row.append(&user_icon);
    title_row.append(&name_lbl);
    header_card.append(&title_row);

    let mix_section = build_per_user_audio_mix_widgets(ctx, &track.identity, snapshot);
    header_card.append(&mix_section.root);
    detail_box.append(&header_card);

    // 2. Per-speaker volume & local mute card (debounced ~50ms in Server Mix).
    let gain_card = gtk::Box::new(gtk::Orientation::Vertical, 10);
    gain_card.add_css_class("mumbo-mixer-card");
    let vol_header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let vol_lbl = gtk::Label::new(Some("Volume"));
    vol_lbl.add_css_class("caption");
    vol_lbl.set_xalign(0.0);
    vol_lbl.set_hexpand(true);
    let vol_val = gtk::Label::new(Some(&format_volume_percent(track.volume)));
    vol_val.add_css_class("caption");
    vol_val.add_css_class("numeric");
    vol_header.append(&vol_lbl);
    vol_header.append(&vol_val);
    gain_card.append(&vol_header);

    let vol_scale =
        gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, USER_VOLUME_MAX, 0.01);
    vol_scale.clear_marks();
    vol_scale.set_round_digits(2);
    vol_scale.set_draw_value(false);
    vol_scale.set_value(track.volume);
    vol_scale.set_hexpand(true);
    gain_card.append(&vol_scale);

    let mute_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let mute_lbl = gtk::Label::new(Some("Local Mute"));
    mute_lbl.set_xalign(0.0);
    mute_lbl.set_hexpand(true);
    let mute_sw = gtk::Switch::new();
    mute_sw.set_active(track.muted);
    mute_row.append(&mute_lbl);
    mute_row.append(&mute_sw);
    gain_card.append(&mute_row);

    let syncing_vol = Rc::new(Cell::new(false));
    *mw.remote_volume_widgets.borrow_mut() = Some(RemoteVolumeWidgets {
        identity: track.identity.clone(),
        scale: vol_scale.clone(),
        value_label: vol_val.clone(),
        syncing: Rc::clone(&syncing_vol),
    });
    let ctx_v = Rc::clone(ctx);
    let id_v = track.identity.clone();
    let val_lbl = vol_val.clone();
    let sync_v = Rc::clone(&syncing_vol);
    vol_scale.connect_value_changed(move |scale| {
        if sync_v.get() {
            return;
        }
        let rounded = round_to_centi(scale.value());
        let snapped = if let Ok(mut guard) = ctx_v.session.lock() {
            let s = guard.set_user_volume(&id_v, rounded);
            let snap = guard.snapshot();
            drop(guard);
            *ctx_v.latest_snapshot.borrow_mut() = snap;
            drive_audio_mix_sync(&ctx_v);
            s
        } else {
            return;
        };
        if (snapped - scale.value()).abs() > 1e-4 {
            sync_v.set(true);
            scale.set_value(snapped);
            sync_v.set(false);
        }
        val_lbl.set_text(&format_volume_percent(snapped));
    });

    let ctx_m = Rc::clone(ctx);
    let id_m = track.identity.clone();
    mute_sw.connect_active_notify(move |sw| {
        if let Ok(mut guard) = ctx_m.session.lock() {
            guard.set_user_muted(&id_m, sw.is_active());
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_m, snap);
            drive_audio_mix_sync(&ctx_m);
        }
    });
    detail_box.append(&gain_card);

    // 3. Per-user Local Effects (`remoteUser:<id>`) card — auto-splits when an
    // enabled effect is added and auto re-folds when cleared (and manual split is off).
    let fx_card = gtk::Box::new(gtk::Orientation::Vertical, 10);
    fx_card.add_css_class("mumbo-mixer-card");
    let fx_header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let fx_title = gtk::Label::new(Some("Local Effects"));
    fx_title.add_css_class("heading");
    fx_title.set_xalign(0.0);
    fx_title.set_hexpand(true);
    let add_fx_btn = gtk::Button::with_label("Add Local Effect");
    let ctx_add = Rc::clone(ctx);
    let id_add = track.identity.clone();
    add_fx_btn.connect_clicked(move |_| {
        if let Ok(mut guard) = ctx_add.session.lock() {
            let count = guard.remote_user_effects(&id_add).len();
            let fx_name = match count % 3 {
                0 => "Vocal De-Esser",
                1 => "Voice Clarity EQ",
                _ => "Dynamics Compressor",
            };
            let _ = guard.add_remote_user_effect(&id_add, fx_name, true);
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_add, snap);
            drive_audio_mix_sync(&ctx_add);
        }
    });
    fx_header.append(&fx_title);
    fx_header.append(&add_fx_btn);
    fx_card.append(&fx_header);

    let in_server_mix =
        snapshot.downlink_audio.effective_mode == DownlinkAudioMode::Mixed && !track.is_split;
    if in_server_mix {
        let mix_hint = gtk::Label::new(Some(
            "Track is in Server Mix — local effects apply once split out.",
        ));
        mix_hint.add_css_class("caption");
        mix_hint.add_css_class("dim-label");
        mix_hint.set_xalign(0.0);
        mix_hint.set_wrap(true);
        fx_card.append(&mix_hint);
    }

    if track.effects.is_empty() {
        let empty_lbl = gtk::Label::new(Some(
            "No local effects attached. Adding an enabled effect automatically splits this speaker out from Server Mix.",
        ));
        empty_lbl.add_css_class("caption");
        empty_lbl.add_css_class("dim-label");
        empty_lbl.set_xalign(0.0);
        empty_lbl.set_wrap(true);
        fx_card.append(&empty_lbl);
    } else {
        for fx in &track.effects {
            let fx_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
            if in_server_mix {
                fx_row.add_css_class("mumbo-audio-mix-fx-dim");
            }
            let fx_name = gtk::Label::new(Some(&fx.name));
            fx_name.set_xalign(0.0);
            fx_name.set_hexpand(true);
            fx_name.set_ellipsize(gtk::pango::EllipsizeMode::End);
            let fx_sw = gtk::Switch::new();
            fx_sw.set_active(fx.enabled);
            fx_sw.set_valign(gtk::Align::Center);
            let rm_btn = gtk::Button::from_icon_name("window-close-symbolic");
            rm_btn.add_css_class("flat");
            rm_btn.set_tooltip_text(Some("Remove effect"));

            let ctx_fx = Rc::clone(ctx);
            let id_fx = track.identity.clone();
            let fx_id_sw = fx.id.clone();
            fx_sw.connect_active_notify(move |sw| {
                if let Ok(mut guard) = ctx_fx.session.lock() {
                    guard.set_remote_user_effect_enabled(&id_fx, &fx_id_sw, sw.is_active());
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_fx, snap);
                    drive_audio_mix_sync(&ctx_fx);
                }
            });

            let ctx_rm = Rc::clone(ctx);
            let id_rm = track.identity.clone();
            let fx_id_rm = fx.id.clone();
            rm_btn.connect_clicked(move |_| {
                if let Ok(mut guard) = ctx_rm.session.lock() {
                    guard.remove_remote_user_effect(&id_rm, &fx_id_rm);
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_rm, snap);
                    drive_audio_mix_sync(&ctx_rm);
                }
            });

            fx_row.append(&fx_name);
            fx_row.append(&fx_sw);
            fx_row.append(&rm_btn);
            fx_card.append(&fx_row);
        }
    }
    detail_box.append(&fx_card);
}

fn present_audio_mixer_window(ctx: &Rc<UiContext>) {
    let existing = ctx
        .mixer_widgets
        .borrow()
        .as_ref()
        .map(|mw| mw.window.clone());
    if let Some(win) = existing {
        win.present();
        return;
    }

    let snapshot = ctx.latest_snapshot.borrow().clone();
    let initial_track_idx = 0usize;
    let selected_track_idx = Rc::new(Cell::new(initial_track_idx));
    let initial_track_title = snapshot
        .mixer_tracks
        .get(initial_track_idx)
        .map(|t| t.label)
        .unwrap_or("Audio Plugin Mixer");

    // Sidebar header: minimal chrome matching macOS NavigationSplitView sidebar column.
    let sidebar_header = adw::HeaderBar::new();
    sidebar_header.set_show_end_title_buttons(false);
    sidebar_header.set_title_widget(Some(&gtk::Box::new(gtk::Orientation::Horizontal, 0)));

    let sidebar_tracks_box = gtk::Box::new(gtk::Orientation::Vertical, 6);
    sidebar_tracks_box.set_margin_start(10);
    sidebar_tracks_box.set_margin_end(10);
    sidebar_tracks_box.set_margin_top(8);
    sidebar_tracks_box.set_margin_bottom(8);

    // Detail header: empty centered title widget + leading track title & status (12px start pad),
    // intentionally omitting any top-right "Add Plugin" button (matches Apple #707 / PR #712).
    let detail_header = adw::HeaderBar::new();
    detail_header.set_title_widget(Some(&gtk::Box::new(gtk::Orientation::Horizontal, 0)));

    let title_label = gtk::Label::new(Some(initial_track_title));
    title_label.add_css_class("heading");
    title_label.set_ellipsize(gtk::pango::EllipsizeMode::End);

    let status_dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    status_dot.set_valign(gtk::Align::Center);
    status_dot.add_css_class("mumbo-status-dot-idle");
    let status_label = gtk::Label::new(Some("Idle · Zero network uplink"));
    status_label.add_css_class("caption");
    status_label.add_css_class("dim-label");
    status_label.set_ellipsize(gtk::pango::EllipsizeMode::End);

    let status_box = gtk::Box::new(gtk::Orientation::Horizontal, 5);
    status_box.set_valign(gtk::Align::Center);
    status_box.append(&status_dot);
    status_box.append(&status_label);

    let detail_title_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    detail_title_row.add_css_class("mumbo-mixer-detail-title");
    detail_title_row.set_valign(gtk::Align::Center);
    detail_title_row.set_margin_start(12);
    detail_title_row.set_margin_end(4);
    detail_title_row.append(&title_label);
    detail_title_row.append(&status_box);
    detail_header.pack_start(&detail_title_row);

    let error_banner = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    error_banner.add_css_class("mumbo-warning-banner");
    error_banner.set_margin_start(16);
    error_banner.set_margin_end(16);
    error_banner.set_margin_top(12);
    let error_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
    let error_label = gtk::Label::new(None);
    error_label.set_xalign(0.0);
    error_label.set_wrap(true);
    error_banner.append(&error_icon);
    error_banner.append(&error_label);
    error_banner.set_visible(false);

    let detail_stack = gtk::Stack::new();
    detail_stack.set_transition_type(if animations_enabled() {
        gtk::StackTransitionType::Crossfade
    } else {
        gtk::StackTransitionType::None
    });
    detail_stack.set_transition_duration(effective_motion_duration_ms(
        MOTION_STATE_CROSSFADE_MS,
        animations_enabled(),
    ));
    detail_stack.set_vexpand(true);
    detail_stack.set_hexpand(true);

    let mut sidebar_rows = Vec::with_capacity(snapshot.mixer_tracks.len());
    let mut track_widgets = Vec::with_capacity(snapshot.mixer_tracks.len());
    for (idx, track) in snapshot.mixer_tracks.iter().enumerate() {
        // Sidebar track row
        let row_btn = gtk::Button::new();
        row_btn.add_css_class("flat");
        row_btn.add_css_class("mumbo-mixer-sidebar-row");
        if idx == initial_track_idx {
            row_btn.add_css_class("mumbo-mixer-sidebar-row-selected");
        }
        let row_inner = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let row_badge = gtk::Label::new(Some(track.badge));
        row_badge.add_css_class("mumbo-mixer-badge");
        row_badge.set_valign(gtk::Align::Center);
        let row_text = gtk::Box::new(gtk::Orientation::Vertical, 1);
        row_text.set_hexpand(true);
        let row_title = gtk::Label::new(Some(track.label));
        row_title.add_css_class("body");
        row_title.set_xalign(0.0);
        row_title.set_ellipsize(gtk::pango::EllipsizeMode::End);
        let row_route = gtk::Label::new(Some(track.route));
        row_route.add_css_class("caption");
        row_route.add_css_class("dim-label");
        row_route.set_xalign(0.0);
        row_route.set_ellipsize(gtk::pango::EllipsizeMode::End);
        row_text.append(&row_title);
        row_text.append(&row_route);
        row_inner.append(&row_badge);
        row_inner.append(&row_text);
        row_btn.set_child(Some(&row_inner));
        sidebar_tracks_box.append(&row_btn);
        sidebar_rows.push(row_btn.clone());

        let ctx_sel = Rc::clone(ctx);
        let track_label = track.label;
        row_btn.connect_clicked(move |_| {
            let maybe_mw = ctx_sel.mixer_widgets.borrow().clone();
            if let Some(mw) = maybe_mw {
                select_mixer_track(&mw, idx, track_label);
                *mw.last_remote_render_sig.borrow_mut() = String::new();
                let snap = ctx_sel.latest_snapshot.borrow().clone();
                sync_mixer_remote_users(&ctx_sel, &mw, &snap);
            }
        });

        // Detail pane for this track: header card + meter strip card + controls card.
        let page_box = gtk::Box::new(gtk::Orientation::Vertical, 14);
        page_box.set_margin_start(16);
        page_box.set_margin_end(16);
        page_box.set_margin_top(16);
        page_box.set_margin_bottom(16);

        let header_card = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        header_card.add_css_class("mumbo-mixer-card");
        let badge_lbl = gtk::Label::new(Some(track.badge));
        badge_lbl.add_css_class("mumbo-mixer-badge");
        let card_title_lbl = gtk::Label::new(Some(track.label));
        card_title_lbl.add_css_class("heading");
        card_title_lbl.set_xalign(0.0);
        card_title_lbl.set_hexpand(true);
        let route_lbl = gtk::Label::new(Some(track.route));
        route_lbl.add_css_class("caption");
        route_lbl.add_css_class("dim-label");
        header_card.append(&badge_lbl);
        header_card.append(&card_title_lbl);
        header_card.append(&route_lbl);
        page_box.append(&header_card);

        let meter_card = gtk::Box::new(gtk::Orientation::Vertical, 8);
        meter_card.add_css_class("mumbo-mixer-card");
        let meter_heading = gtk::Label::new(Some("Level"));
        meter_heading.add_css_class("caption");
        meter_heading.add_css_class("dim-label");
        meter_heading.set_xalign(0.0);
        let meter_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let level_bar = gtk::LevelBar::for_interval(0.0, 1.0);
        level_bar.set_hexpand(true);
        level_bar.set_valign(gtk::Align::Center);
        let level_label = gtk::Label::new(Some(&formatted_dbfs(0.0, true)));
        level_label.add_css_class("caption");
        level_label.add_css_class("numeric");
        level_label.set_width_chars(9);
        meter_row.append(&level_bar);
        meter_row.append(&level_label);
        meter_card.append(&meter_heading);
        meter_card.append(&meter_row);
        page_box.append(&meter_card);

        let controls_card = gtk::Box::new(gtk::Orientation::Vertical, 10);
        controls_card.add_css_class("mumbo-mixer-card");
        let controls_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let gain_title = gtk::Label::new(Some("Gain"));
        gain_title.add_css_class("caption");
        let gain_scale = gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, 2.0, 0.05);
        gain_scale.clear_marks();
        gain_scale.set_draw_value(false);
        gain_scale.set_value(track.gain);
        gain_scale.set_hexpand(true);
        let gain_label =
            gtk::Label::new(Some(&format!("{}%", (track.gain * 100.0).round() as u32)));
        gain_label.add_css_class("caption");
        gain_label.add_css_class("numeric");
        gain_label.set_width_chars(5);
        let mute_button = gtk::ToggleButton::with_label("Mute");
        mute_button.set_active(track.muted);
        let bypass_button = gtk::ToggleButton::with_label("Bypass");
        bypass_button.set_active(track.bypassed);
        controls_row.append(&gain_title);
        controls_row.append(&gain_scale);
        controls_row.append(&gain_label);
        controls_row.append(&mute_button);
        controls_row.append(&bypass_button);
        controls_card.append(&controls_row);
        page_box.append(&controls_card);

        let ctx_g = Rc::clone(ctx);
        let gain_lbl = gain_label.clone();
        gain_scale.connect_value_changed(move |scale| {
            if ctx_g.syncing_mixer.get() {
                return;
            }
            let val = scale.value();
            if let Ok(mut state) = ctx_g.session.lock() {
                let clamped = state.set_mixer_track_gain(idx, val);
                gain_lbl.set_text(&format!("{}%", (clamped * 100.0).round() as u32));
                let snap = state.snapshot();
                drop(state);
                *ctx_g.latest_snapshot.borrow_mut() = snap;
            }
        });
        let ctx_m = Rc::clone(ctx);
        mute_button.connect_toggled(move |btn| {
            if ctx_m.syncing_mixer.get() {
                return;
            }
            if let Ok(mut state) = ctx_m.session.lock() {
                state.set_mixer_track_muted(idx, btn.is_active());
                let snap = state.snapshot();
                drop(state);
                apply_snapshot(&ctx_m, snap);
            }
        });
        let ctx_b = Rc::clone(ctx);
        bypass_button.connect_toggled(move |btn| {
            if ctx_b.syncing_mixer.get() {
                return;
            }
            if let Ok(mut state) = ctx_b.session.lock() {
                state.set_mixer_track_bypassed(idx, btn.is_active());
                let snap = state.snapshot();
                drop(state);
                *ctx_b.latest_snapshot.borrow_mut() = snap;
            }
        });

        let page_scroll = gtk::ScrolledWindow::new();
        page_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
        page_scroll.set_vexpand(true);
        page_scroll.set_child(Some(&page_box));
        let page_fade_ref = page_box.downgrade();
        let page_fade = wrap_with_scroll_edge_fade(
            &page_scroll,
            ScrollEdgeOrientation::Vertical,
            Rc::new(move || {
                page_fade_ref
                    .upgrade()
                    .is_some_and(|b| b.first_child().is_some())
            }),
        );
        detail_stack.add_named(&page_fade, Some(&format!("track-{idx}")));

        track_widgets.push(MixerTrackWidgets {
            level_bar,
            level_label,
            gain_scale,
            gain_label,
            mute_button,
            bypass_button,
        });
    }
    detail_stack.set_visible_child_name(&format!("track-{initial_track_idx}"));

    // Remote Users section in Audio Mixer sidebar (strictly excludes mumbo-mixer)
    // and dedicated scrollable remote-user detail page in `detail_stack`.
    let remote_section_sep = gtk::Separator::new(gtk::Orientation::Horizontal);
    remote_section_sep.set_margin_top(6);
    remote_section_sep.set_margin_bottom(2);
    let remote_section_heading = gtk::Label::new(Some("Remote Users"));
    remote_section_heading.add_css_class("caption");
    remote_section_heading.add_css_class("dim-label");
    remote_section_heading.set_xalign(0.0);
    remote_section_heading.set_margin_start(6);
    let remote_sidebar_box = gtk::Box::new(gtk::Orientation::Vertical, 6);
    sidebar_tracks_box.append(&remote_section_sep);
    sidebar_tracks_box.append(&remote_section_heading);
    sidebar_tracks_box.append(&remote_sidebar_box);

    let remote_detail_box = gtk::Box::new(gtk::Orientation::Vertical, 14);
    remote_detail_box.set_margin_start(16);
    remote_detail_box.set_margin_end(16);
    remote_detail_box.set_margin_top(16);
    remote_detail_box.set_margin_bottom(16);
    let remote_detail_scroll = gtk::ScrolledWindow::new();
    remote_detail_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    remote_detail_scroll.set_vexpand(true);
    remote_detail_scroll.set_child(Some(&remote_detail_box));
    let remote_fade_ref = remote_detail_box.downgrade();
    let remote_detail_fade = wrap_with_scroll_edge_fade(
        &remote_detail_scroll,
        ScrollEdgeOrientation::Vertical,
        Rc::new(move || {
            remote_fade_ref
                .upgrade()
                .is_some_and(|b| b.first_child().is_some())
        }),
    );
    detail_stack.add_named(&remote_detail_fade, Some("remote-user"));

    // Sidebar scrollable tracks list (hidden scroll indicators) + Buffer footer.
    let sidebar_scroll = gtk::ScrolledWindow::new();
    sidebar_scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::External);
    sidebar_scroll.set_vexpand(true);
    sidebar_scroll.set_child(Some(&sidebar_tracks_box));
    let sidebar_fade_ref = sidebar_tracks_box.downgrade();
    let sidebar_fade = wrap_with_scroll_edge_fade(
        &sidebar_scroll,
        ScrollEdgeOrientation::Vertical,
        Rc::new(move || {
            sidebar_fade_ref
                .upgrade()
                .is_some_and(|b| b.first_child().is_some())
        }),
    );

    let buffer_footer = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    buffer_footer.add_css_class("mumbo-mixer-sidebar-footer");
    let buffer_lbl = gtk::Label::new(Some("Buffer"));
    buffer_lbl.add_css_class("caption");
    buffer_lbl.add_css_class("dim-label");
    buffer_lbl.set_xalign(0.0);
    buffer_lbl.set_hexpand(true);
    let buffer_val = gtk::Label::new(Some("48 kHz · Local"));
    buffer_val.add_css_class("caption");
    buffer_val.add_css_class("numeric");
    buffer_val.add_css_class("dim-label");
    buffer_footer.append(&buffer_lbl);
    buffer_footer.append(&buffer_val);

    let sidebar_body = gtk::Box::new(gtk::Orientation::Vertical, 0);
    sidebar_body.append(&sidebar_fade);
    sidebar_body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    sidebar_body.append(&buffer_footer);

    let sidebar_toolbar = adw::ToolbarView::new();
    sidebar_toolbar.add_css_class("mumbo-sidebar");
    sidebar_toolbar.add_top_bar(&sidebar_header);
    sidebar_toolbar.set_content(Some(&sidebar_body));

    let sidebar_page = adw::NavigationPage::builder()
        .title("Tracks")
        .child(&sidebar_toolbar)
        .build();

    let detail_footer = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    detail_footer.set_margin_start(16);
    detail_footer.set_margin_end(16);
    detail_footer.set_margin_top(8);
    detail_footer.set_margin_bottom(8);
    let footer_label = gtk::Label::new(Some("48 kHz · Local monitor · Zero network uplink"));
    footer_label.add_css_class("caption");
    footer_label.add_css_class("dim-label");
    footer_label.set_hexpand(true);
    footer_label.set_xalign(1.0);
    detail_footer.append(&footer_label);

    let detail_body = gtk::Box::new(gtk::Orientation::Vertical, 0);
    detail_body.append(&error_banner);
    detail_body.append(&detail_stack);
    detail_body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    detail_body.append(&detail_footer);

    let detail_toolbar = adw::ToolbarView::new();
    detail_toolbar.add_top_bar(&detail_header);
    detail_toolbar.set_content(Some(&detail_body));

    let detail_page = adw::NavigationPage::builder()
        .title("Audio Plugin Mixer")
        .child(&detail_toolbar)
        .build();

    let split_view = adw::NavigationSplitView::builder()
        .sidebar(&sidebar_page)
        .content(&detail_page)
        .min_sidebar_width(204.0)
        .max_sidebar_width(300.0)
        .sidebar_width_fraction(0.28)
        .show_content(true)
        .build();

    let mixer_win = adw::Window::builder()
        .title("Audio Plugin Mixer")
        .default_width(840)
        .default_height(580)
        .content(&split_view)
        .build();
    mixer_win.set_size_request(760, 500);
    mixer_win.add_css_class("mumbo-window");
    if let Some(app) = ctx.widgets.window.application() {
        mixer_win.set_application(Some(&app));
    }
    sync_appearance_class(&mixer_win, snapshot.audio_settings.appearance);

    let mw = MixerWidgets {
        window: mixer_win.clone(),
        split_view,
        title_label,
        status_dot,
        status_label,
        error_banner,
        error_label,
        sidebar_rows,
        remote_section_sep,
        remote_section_heading,
        remote_sidebar_box,
        remote_detail_box,
        detail_stack,
        selected_track_idx,
        selected_remote_identity: Rc::new(RefCell::new(None)),
        last_remote_render_sig: Rc::new(RefCell::new(String::new())),
        remote_volume_widgets: Rc::new(RefCell::new(None)),
        track_widgets,
    };
    *ctx.mixer_widgets.borrow_mut() = Some(mw);

    if let Ok(mut guard) = ctx.session.lock() {
        guard.open_audio_mixer();
        let snap = guard.snapshot();
        drop(guard);
        apply_snapshot(ctx, snap);
    }

    let ctx_close = Rc::clone(ctx);
    mixer_win.connect_close_request(move |_| {
        *ctx_close.mixer_widgets.borrow_mut() = None;
        if let Ok(mut guard) = ctx_close.session.lock() {
            guard.close_audio_mixer();
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_close, snap);
        }
        glib::Propagation::Proceed
    });

    mixer_win.present();
}

fn sync_mixer_widgets(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let Some(mw) = ctx.mixer_widgets.borrow().clone() else {
        return;
    };
    sync_appearance_class(&mw.window, snapshot.audio_settings.appearance);
    let in_voice = matches!(snapshot.voice_state, VoiceConnectionState::Connected { .. });
    let monitor_active = snapshot.local_mic_preview_active || in_voice;
    let status_text = if in_voice && (snapshot.is_muted || snapshot.is_deafened) {
        format!(
            "Local Monitor · Muted ({:.1} dBFS · zero SFU uplink)",
            snapshot.local_input_monitor_dbfs
        )
    } else if in_voice {
        format!(
            "Live Input Monitor ({:.1} dBFS)",
            snapshot.local_input_monitor_dbfs
        )
    } else if snapshot.local_mic_preview_active {
        "Local Monitor · Zero network uplink".to_string()
    } else {
        "Idle · Zero network uplink".to_string()
    };
    if mw.selected_remote_identity.borrow().is_none() {
        if let Some(track) = snapshot.mixer_tracks.get(mw.selected_track_idx.get()) {
            mw.title_label.set_text(track.label);
        }
    }
    mw.status_label.set_text(&status_text);
    if monitor_active {
        mw.status_dot.remove_css_class("mumbo-status-dot-idle");
        mw.status_dot.add_css_class("mumbo-status-dot-active");
    } else {
        mw.status_dot.remove_css_class("mumbo-status-dot-active");
        mw.status_dot.add_css_class("mumbo-status-dot-idle");
    }
    if let Some(err) = &snapshot.mic_preview_error {
        mw.error_label.set_text(err);
        mw.error_banner.set_visible(true);
    } else {
        mw.error_banner.set_visible(false);
    }
    ctx.syncing_mixer.set(true);
    let raw_input_level = if in_voice {
        snapshot.local_input_monitor_level.clamp(0.0, 1.0)
    } else if snapshot.local_mic_preview_active {
        snapshot.local_mic_preview_level.clamp(0.0, 1.0)
    } else {
        0.0
    };
    for (track, tw) in snapshot.mixer_tracks.iter().zip(mw.track_widgets.iter()) {
        tw.gain_scale.set_value(track.gain);
        tw.gain_label
            .set_text(&format!("{}%", (track.gain * 100.0).round() as u32));
        tw.mute_button.set_active(track.muted);
        tw.bypass_button.set_active(track.bypassed);
        let meter_val = if !monitor_active || track.muted {
            0.0
        } else {
            (f64::from(raw_input_level) * track.gain).clamp(0.0, 1.0)
        };
        tw.level_bar.set_value(meter_val);
        tw.level_label
            .set_text(&formatted_dbfs(meter_val as f32, true));
    }
    ctx.syncing_mixer.set(false);
    sync_mixer_remote_users(ctx, &mw, snapshot);
}

fn populate_device_combo(
    row: &adw::ComboRow,
    devices: &[mumbo_voice::AudioDeviceInfo],
    _kind: AudioDeviceKind,
    selected_id: Option<&str>,
    ids_slot: &Rc<RefCell<Vec<Option<String>>>>,
    syncing: &Rc<Cell<bool>>,
) {
    let target_id = device_picker_selection(selected_id, devices);
    let mut labels = vec![system_default_display_label(devices)];
    let mut ids: Vec<Option<String>> = vec![Some(SYSTEM_DEFAULT_DEVICE_ID.to_string())];
    let mut selected_idx = 0u32;

    for device in devices {
        if target_id == device.id {
            selected_idx = ids.len() as u32;
        }
        let label = if device.is_default {
            format!("{} (Default)", device.name)
        } else {
            device.name.clone()
        };
        labels.push(label);
        ids.push(Some(device.id.clone()));
    }

    let str_refs: Vec<&str> = labels.iter().map(String::as_str).collect();
    *ids_slot.borrow_mut() = ids;
    let prev = syncing.replace(true);
    row.set_model(Some(&gtk::StringList::new(&str_refs)));
    row.set_selected(selected_idx);
    syncing.set(prev);
}

/// Renders the NeoMumble 3-zone VAD audio bar (`24px` height, `4px` radius):
/// red `[0, lower]`, yellow `[lower, upper]`, green `[upper, 1.0]`, plus two
/// `2px` vertical threshold markers.
fn draw_vad_meter(
    cr: &cairo::Context,
    width: i32,
    height: i32,
    lower: f64,
    upper: f64,
    level: f64,
) {
    let w = width as f64;
    let h = height as f64;
    let low = lower.clamp(0.0, 1.0);
    let high = upper.clamp(low, 1.0);
    let lvl = level.clamp(0.0, 1.0);

    // Background 20% tinted zones.
    cr.set_source_rgba(1.0, 0.23, 0.19, 0.22);
    cr.rectangle(0.0, 0.0, w * low, h);
    let _ = cr.fill();

    cr.set_source_rgba(1.0, 0.80, 0.0, 0.22);
    cr.rectangle(w * low, 0.0, w * (high - low), h);
    let _ = cr.fill();

    cr.set_source_rgba(0.20, 0.78, 0.35, 0.22);
    cr.rectangle(w * high, 0.0, w * (1.0 - high), h);
    let _ = cr.fill();

    // Active foreground fill clipped to level.
    if lvl > 0.0 {
        let r_end = lvl.min(low);
        if r_end > 0.0 {
            cr.set_source_rgba(1.0, 0.23, 0.19, 0.92);
            cr.rectangle(0.0, 0.0, w * r_end, h);
            let _ = cr.fill();
        }
        if lvl > low {
            let y_end = lvl.min(high);
            cr.set_source_rgba(1.0, 0.80, 0.0, 0.92);
            cr.rectangle(w * low, 0.0, w * (y_end - low), h);
            let _ = cr.fill();
        }
        if lvl > high {
            cr.set_source_rgba(0.20, 0.78, 0.35, 0.92);
            cr.rectangle(w * high, 0.0, w * (lvl - high), h);
            let _ = cr.fill();
        }
    }

    // Two 2px threshold marker lines.
    cr.set_source_rgba(0.95, 0.95, 0.97, 0.55);
    cr.rectangle((w * low - 1.0).max(0.0), 0.0, 2.0, h);
    let _ = cr.fill();
    cr.rectangle((w * high - 1.0).max(0.0), 0.0, 2.0, h);
    let _ = cr.fill();
}

fn spawn_background_task<F>(ctx: &Rc<UiContext>, op: F)
where
    F: FnOnce(Arc<Mutex<MumboSessionState>>, mpsc::Sender<UiUpdate>) + Send + 'static,
{
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || op(session, tx));
}

fn spawn_session_task<F>(ctx: &Rc<UiContext>, op: F)
where
    F: FnOnce(&mut MumboSessionState) -> Result<(), SessionError> + Send + 'static,
{
    spawn_background_task(ctx, move |session, tx| {
        let result = match session.lock() {
            Ok(mut guard) => op(&mut guard),
            Err(_) => return,
        };
        send_result(&session, &tx, result);
    });
}

fn send_result(
    session: &Arc<Mutex<MumboSessionState>>,
    tx: &mpsc::Sender<UiUpdate>,
    result: Result<(), SessionError>,
) {
    let (snapshot, toast) = match session.lock() {
        Ok(mut guard) => {
            let snap = guard.snapshot();
            let toast = match result {
                Ok(()) => guard.take_latest_toast(),
                Err(err) => Some(ToastMessage::plain(
                    "Error",
                    sanitize_switch_error(&err.to_string()),
                    ToastSeverity::Error,
                )),
            };
            (snap, toast)
        }
        Err(_) => return,
    };
    let _ = tx.send(UiUpdate { snapshot, toast });
}

fn validate_authenticated_session_worker(
    session: Arc<Mutex<MumboSessionState>>,
    tx: mpsc::Sender<UiUpdate>,
) {
    let (client, scope, stored_res) = match session.lock() {
        Ok(guard) => {
            let Some(client) = guard.api_client() else {
                return;
            };
            (
                client,
                guard.capture_auth_scope(),
                guard.load_stored_auth_session(),
            )
        }
        Err(_) => return,
    };
    let stored = match stored_res {
        Ok(Some(s)) => s,
        Ok(None) => return,
        Err(err) => {
            if err.is_transient_lock() {
                if let Ok(mut guard) = session.lock() {
                    if guard.mark_credential_store_locked(&scope) {
                        let _ = tx.send(UiUpdate {
                            snapshot: guard.snapshot(),
                            toast: None,
                        });
                    }
                }
            }
            return;
        }
    };

    let needs_refresh = match stored
        .access_token
        .as_deref()
        .filter(|t| !t.trim().is_empty())
    {
        Some(access_token) => match client.auth_me(access_token) {
            Ok(me) => {
                if let Ok(mut guard) = session.lock() {
                    if guard.apply_auth_me(&scope, &me).unwrap_or(false) {
                        let _ = tx.send(UiUpdate {
                            snapshot: guard.snapshot(),
                            toast: None,
                        });
                    }
                }
                false
            }
            Err(crate::api::ApiError::Http { status: 401, .. }) => true,
            Err(_) => false,
        },
        None => true,
    };

    if !needs_refresh {
        return;
    }

    match client.refresh_auth_session(&AuthRefreshRequest {
        refresh_token: stored.refresh_token,
    }) {
        Ok(refreshed) => {
            if let Ok(mut guard) = session.lock() {
                match guard.apply_refreshed_auth_session(&scope, &refreshed) {
                    Ok(true) => {
                        let _ = tx.send(UiUpdate {
                            snapshot: guard.snapshot(),
                            toast: None,
                        });
                    }
                    Err(err) if err.is_transient_lock() => {
                        let _ = tx.send(UiUpdate {
                            snapshot: guard.snapshot(),
                            toast: None,
                        });
                    }
                    _ => {}
                }
            }
        }
        Err(err) if is_terminal_session_auth_error(&err) => {
            if let Ok(mut guard) = session.lock() {
                if guard.apply_revoked_auth_session(&scope) {
                    let toast = guard.take_latest_toast();
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast,
                    });
                }
            }
        }
        Err(_) => {
            // Preserve cached identity on transient network failures (no Guest downgrade).
        }
    }
}

fn execute_logout_async(ctx: &Rc<UiContext>) {
    // Immediately invalidate any in-flight connect attempt and reset loading flag.
    ctx.welcome_connect_gen.fetch_add(1, Ordering::AcqRel);
    ctx.welcome_connect_in_flight
        .store(false, Ordering::Release);
    let (client, scope, stored_res) = match ctx.session.lock() {
        Ok(guard) => {
            let Some(client) = guard.api_client() else {
                return;
            };
            (
                client,
                guard.capture_auth_scope(),
                guard.load_stored_auth_session(),
            )
        }
        Err(_) => return,
    };
    let (access_tok, refresh_tok) = match stored_res {
        Ok(Some(s)) => (s.access_token, Some(s.refresh_token)),
        Ok(None) => (None, None),
        Err(err) => {
            if err.is_transient_lock() {
                if let Ok(mut guard) = ctx.session.lock() {
                    guard.mark_credential_store_locked(&scope);
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_update(
                        ctx,
                        UiUpdate {
                            snapshot: snap,
                            toast: Some(ToastMessage::plain(
                                "Sign out unavailable",
                                "Credential storage is locked. Unlock it before signing out.",
                                ToastSeverity::Warning,
                            )),
                        },
                    );
                }
            }
            return;
        }
    };
    spawn_background_task(ctx, move |session, tx| {
        let _ = client.logout_auth_session(
            access_tok.as_deref(),
            &AuthLogoutRequest {
                refresh_token: refresh_tok,
            },
        );
        if let Ok(mut guard) = session.lock() {
            if !guard.is_auth_scope_current(&scope) {
                return;
            }
            match guard.apply_logout(&scope) {
                Ok(true) => {
                    let toast = guard.take_latest_toast();
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast,
                    });
                }
                Ok(false) => {}
                Err(err) => {
                    if err.is_transient_lock() {
                        guard.mark_credential_store_locked(&scope);
                    }
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast: Some(ToastMessage::plain(
                            "Sign out failed",
                            "Could not clear stored session credentials.",
                            ToastSeverity::Error,
                        )),
                    });
                }
            }
        }
    });
}

fn logout_saved_server_async(ctx: &Rc<UiContext>, server_url: String) {
    ctx.welcome_connect_gen.fetch_add(1, Ordering::AcqRel);
    ctx.welcome_connect_in_flight
        .store(false, Ordering::Release);
    let store = match ctx.session.lock() {
        Ok(guard) => guard.credential_store(),
        Err(_) => return,
    };
    spawn_background_task(ctx, move |session, tx| {
        if let Ok(Some(stored)) = store.load_auth_session(&server_url) {
            if let Ok(client) = MumboApiClient::new(&server_url) {
                let _ = client.logout_auth_session(
                    stored.access_token.as_deref(),
                    &AuthLogoutRequest {
                        refresh_token: Some(stored.refresh_token),
                    },
                );
            }
        }
        if let Ok(mut guard) = session.lock() {
            match guard.apply_logout_for_server(&server_url) {
                Ok(()) => {
                    let toast = guard.take_latest_toast();
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast,
                    });
                }
                Err(err) => {
                    let msg = if err.is_transient_lock() {
                        "System keyring is locked. Unlock it before signing out."
                    } else {
                        "Could not clear saved credentials."
                    };
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast: Some(ToastMessage::plain(
                            "Sign out failed",
                            msg,
                            ToastSeverity::Error,
                        )),
                    });
                }
            }
        }
    });
}

fn confirm_saved_sign_out_dialog(ctx: &Rc<UiContext>, server_url: String) {
    if let Some(existing) = ctx
        .sign_out_confirm_window
        .borrow()
        .as_ref()
        .and_then(|w| w.upgrade())
    {
        existing.present();
        return;
    }
    let snapshot = ctx.latest_snapshot.borrow().clone();
    let win = adw::Window::builder()
        .transient_for(&ctx.widgets.window)
        .modal(true)
        .default_width(380)
        .resizable(false)
        .title("Sign Out & Clear Credentials")
        .build();
    win.add_css_class("mumbo-glass-dialog");
    sync_appearance_class(&win, snapshot.audio_settings.appearance);
    *ctx.sign_out_confirm_window.borrow_mut() = Some(win.downgrade());

    let body = gtk::Box::new(gtk::Orientation::Vertical, 14);
    body.set_margin_start(20);
    body.set_margin_end(20);
    body.set_margin_top(20);
    body.set_margin_bottom(20);

    let title = gtk::Label::new(Some("Log Out & Clear Credentials?"));
    title.add_css_class("title-4");
    title.set_xalign(0.0);
    let desc = gtk::Label::new(Some(
        "This revokes your active refresh token on the server and removes all stored keyring credentials (including any remembered password) for this server.",
    ));
    desc.set_wrap(true);
    desc.set_xalign(0.0);
    desc.add_css_class("dim-label");

    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    actions.set_halign(gtk::Align::End);
    let cancel_btn = gtk::Button::with_label("Cancel");
    let sign_out_btn = gtk::Button::with_label("Sign Out & Clear Credentials");
    sign_out_btn.add_css_class("destructive-action");

    let win_weak_cancel = win.downgrade();
    cancel_btn.connect_clicked(move |_| {
        if let Some(w) = win_weak_cancel.upgrade() {
            w.close();
        }
    });

    let ctx_weak_confirm = Rc::downgrade(ctx);
    let win_weak_confirm = win.downgrade();
    sign_out_btn.connect_clicked(move |_| {
        if let Some(w) = win_weak_confirm.upgrade() {
            w.close();
        }
        if let Some(ctx) = ctx_weak_confirm.upgrade() {
            logout_saved_server_async(&ctx, server_url.clone());
        }
    });

    let ctx_weak_close = Rc::downgrade(ctx);
    win.connect_close_request(move |_| {
        if let Some(ctx) = ctx_weak_close.upgrade() {
            ctx.sign_out_confirm_window.borrow_mut().take();
        }
        glib::Propagation::Proceed
    });

    actions.append(&cancel_btn);
    actions.append(&sign_out_btn);
    body.append(&title);
    body.append(&desc);
    body.append(&actions);
    win.set_content(Some(&body));
    win.present();
}

fn confirm_sign_out_dialog(ctx: &Rc<UiContext>) {
    if let Some(existing) = ctx
        .sign_out_confirm_window
        .borrow()
        .as_ref()
        .and_then(|w| w.upgrade())
    {
        existing.present();
        return;
    }
    let snapshot = ctx.latest_snapshot.borrow().clone();
    let win = adw::Window::builder()
        .transient_for(&ctx.widgets.window)
        .modal(true)
        .default_width(380)
        .resizable(false)
        .title("Sign Out & Clear Credentials")
        .build();
    win.add_css_class("mumbo-glass-dialog");
    sync_appearance_class(&win, snapshot.audio_settings.appearance);
    *ctx.sign_out_confirm_window.borrow_mut() = Some(win.downgrade());

    let body = gtk::Box::new(gtk::Orientation::Vertical, 14);
    body.set_margin_start(20);
    body.set_margin_end(20);
    body.set_margin_top(20);
    body.set_margin_bottom(20);

    let title = gtk::Label::new(Some("Log Out & Clear Credentials?"));
    title.add_css_class("title-4");
    title.set_xalign(0.0);
    let desc = gtk::Label::new(Some(
        "This revokes your active refresh token on the server and removes all stored keyring credentials (including any remembered password) for this server.",
    ));
    desc.set_wrap(true);
    desc.set_xalign(0.0);
    desc.add_css_class("dim-label");

    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    actions.set_halign(gtk::Align::End);
    let cancel_btn = gtk::Button::with_label("Cancel");
    let sign_out_btn = gtk::Button::with_label("Sign Out & Clear Credentials");
    sign_out_btn.add_css_class("destructive-action");

    let win_weak_cancel = win.downgrade();
    cancel_btn.connect_clicked(move |_| {
        if let Some(w) = win_weak_cancel.upgrade() {
            w.close();
        }
    });

    let ctx_weak_confirm = Rc::downgrade(ctx);
    let win_weak_confirm = win.downgrade();
    sign_out_btn.connect_clicked(move |_| {
        if let Some(w) = win_weak_confirm.upgrade() {
            w.close();
        }
        if let Some(ctx) = ctx_weak_confirm.upgrade() {
            execute_logout_async(&ctx);
        }
    });

    let ctx_weak_close = Rc::downgrade(ctx);
    win.connect_close_request(move |_| {
        if let Some(ctx) = ctx_weak_close.upgrade() {
            ctx.sign_out_confirm_window.borrow_mut().take();
        }
        glib::Propagation::Proceed
    });

    actions.append(&cancel_btn);
    actions.append(&sign_out_btn);
    body.append(&title);
    body.append(&desc);
    body.append(&actions);
    win.set_content(Some(&body));
    win.present();
}

enum AuthSubmitOutcome {
    Completed,
    Stale,
}

fn present_account_auth_dialog(ctx: &Rc<UiContext>) {
    if let Some(existing) = ctx
        .account_auth_window
        .borrow()
        .as_ref()
        .and_then(|w| w.upgrade())
    {
        existing.present();
        return;
    }

    let snapshot = ctx.latest_snapshot.borrow().clone();
    if !snapshot.is_connected || snapshot.is_credential_store_locked() {
        return;
    }
    let caps = snapshot.server_capabilities.clone();
    let modes = available_modes(&caps);
    let initial_mode = default_mode(&caps);
    let server_name = snapshot
        .server_info
        .as_ref()
        .map(|s| s.name.as_str())
        .unwrap_or("Server");

    let win = adw::Window::builder()
        .transient_for(&ctx.widgets.window)
        .modal(true)
        .default_width(460)
        .resizable(false)
        .title("Account")
        .build();
    win.add_css_class("mumbo-glass-dialog");
    sync_appearance_class(&win, snapshot.audio_settings.appearance);
    *ctx.account_auth_window.borrow_mut() = Some(win.downgrade());

    let header = adw::HeaderBar::new();
    header.set_show_end_title_buttons(false);
    header.set_title_widget(Some(&adw::WindowTitle::new("Account", server_name)));
    let cancel_btn = gtk::Button::with_label("Cancel");
    header.pack_start(&cancel_btn);

    let body = gtk::Box::new(gtk::Orientation::Vertical, 12);
    body.set_margin_start(18);
    body.set_margin_end(18);
    body.set_margin_top(14);
    body.set_margin_bottom(18);

    if let Some(notice_text) = local_accounts_disabled_notice(&caps) {
        let notice_box = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        notice_box.add_css_class("mumbo-auth-notice");
        let notice_icon = gtk::Image::from_icon_name("dialog-information-symbolic");
        notice_icon.set_pixel_size(14);
        let notice_lbl = gtk::Label::new(Some(notice_text));
        notice_lbl.set_wrap(true);
        notice_lbl.set_xalign(0.0);
        notice_box.append(&notice_icon);
        notice_box.append(&notice_lbl);
        body.append(&notice_box);
    }

    let mode_bar = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    mode_bar.add_css_class("linked");
    mode_bar.set_homogeneous(true);
    mode_bar.update_property(&[gtk::accessible::Property::Label("Authentication Method")]);

    let selected_mode = Rc::new(Cell::new(initial_mode));
    let in_flight = Rc::new(Cell::new(false));
    let mut first_mode_btn: Option<gtk::ToggleButton> = None;
    let mut mode_buttons: Vec<(AccountAuthMode, gtk::ToggleButton)> = Vec::new();
    for mode in &modes {
        let btn = gtk::ToggleButton::with_label(mode.title());
        if let Some(ref group_lead) = first_mode_btn {
            btn.set_group(Some(group_lead));
        } else {
            first_mode_btn = Some(btn.clone());
        }
        if *mode == initial_mode {
            btn.set_active(true);
        }
        mode_bar.append(&btn);
        mode_buttons.push((*mode, btn));
    }
    body.append(&mode_bar);

    let username_box = gtk::Box::new(gtk::Orientation::Vertical, 4);
    let username_lbl = gtk::Label::new(Some("Username"));
    username_lbl.set_xalign(0.0);
    username_lbl.add_css_class("caption");
    let username_entry = gtk::Entry::new();
    username_entry.set_placeholder_text(Some("Username (3–64 characters)"));
    username_entry.update_property(&[gtk::accessible::Property::Label("Username")]);
    username_box.append(&username_lbl);
    username_box.append(&username_entry);
    body.append(&username_box);

    let password_box = gtk::Box::new(gtk::Orientation::Vertical, 4);
    let password_lbl = gtk::Label::new(Some("Password"));
    password_lbl.set_xalign(0.0);
    password_lbl.add_css_class("caption");
    let password_entry = gtk::PasswordEntry::new();
    password_entry.set_show_peek_icon(true);
    password_entry.set_placeholder_text(Some("Password"));
    password_entry.update_property(&[gtk::accessible::Property::Label("Password")]);
    password_box.append(&password_lbl);
    password_box.append(&password_entry);
    body.append(&password_box);

    let display_name_box = gtk::Box::new(gtk::Orientation::Vertical, 4);
    let display_name_lbl = gtk::Label::new(Some("Display Name (Optional)"));
    display_name_lbl.set_xalign(0.0);
    display_name_lbl.add_css_class("caption");
    let display_name_entry = gtk::Entry::new();
    display_name_entry.set_placeholder_text(Some("Display Name (Optional)"));
    display_name_entry
        .update_property(&[gtk::accessible::Property::Label("Display Name (Optional)")]);
    display_name_box.append(&display_name_lbl);
    display_name_box.append(&display_name_entry);
    body.append(&display_name_box);

    let invite_box = gtk::Box::new(gtk::Orientation::Vertical, 4);
    let invite_lbl = gtk::Label::new(Some("Invite Code"));
    invite_lbl.set_xalign(0.0);
    invite_lbl.add_css_class("caption");
    let invite_entry = gtk::PasswordEntry::new();
    invite_entry.set_show_peek_icon(true);
    invite_entry.set_placeholder_text(Some("Invite Code"));
    invite_entry.update_property(&[gtk::accessible::Property::Label("Invite Code")]);
    invite_box.append(&invite_lbl);
    invite_box.append(&invite_entry);
    body.append(&invite_box);

    let passphrase_box = gtk::Box::new(gtk::Orientation::Vertical, 4);
    let passphrase_lbl = gtk::Label::new(Some("Server Passphrase"));
    passphrase_lbl.set_xalign(0.0);
    passphrase_lbl.add_css_class("caption");
    let passphrase_entry = gtk::PasswordEntry::new();
    passphrase_entry.set_show_peek_icon(true);
    passphrase_entry.set_placeholder_text(Some("Server Passphrase"));
    passphrase_entry.update_property(&[gtk::accessible::Property::Label("Server Passphrase")]);
    passphrase_box.append(&passphrase_lbl);
    passphrase_box.append(&passphrase_entry);
    body.append(&passphrase_box);

    let remember_check = gtk::CheckButton::with_label("Remember account & password");
    remember_check.set_active(snapshot.active_has_remembered_password);
    body.append(&remember_check);
    let initial_remembered_pw = snapshot.active_has_remembered_password;
    let remember_explicitly_unchecked = Rc::new(Cell::new(false));
    {
        let unchecked_flag = Rc::clone(&remember_explicitly_unchecked);
        remember_check.connect_toggled(move |chk| {
            if initial_remembered_pw && !chk.is_active() {
                unchecked_flag.set(true);
            } else if chk.is_active() {
                unchecked_flag.set(false);
            }
        });
    }

    let hint_label = gtk::Label::new(None);
    hint_label.add_css_class("mumbo-auth-hint");
    hint_label.set_wrap(true);
    hint_label.set_xalign(0.0);
    hint_label.set_visible(false);
    body.append(&hint_label);

    let error_label = gtk::Label::new(None);
    error_label.add_css_class("mumbo-auth-error");
    error_label.set_wrap(true);
    error_label.set_xalign(0.0);
    error_label.set_visible(false);
    body.append(&error_label);

    let status_label = gtk::Label::new(None);
    status_label.add_css_class("mumbo-auth-hint");
    status_label.set_xalign(0.0);
    status_label.set_visible(false);
    body.append(&status_label);

    let submit_btn = gtk::Button::with_label(initial_mode.submit_label());
    submit_btn.add_css_class("suggested-action");
    submit_btn.set_hexpand(true);
    submit_btn.set_sensitive(false);
    body.append(&submit_btn);

    let pw_weak_clr = password_entry.downgrade();
    let inv_weak_clr = invite_entry.downgrade();
    let pass_weak_clr = passphrase_entry.downgrade();
    let clear_secrets: Rc<dyn Fn()> = Rc::new(move || {
        if let Some(e) = pw_weak_clr.upgrade() {
            e.set_text("");
        }
        if let Some(e) = inv_weak_clr.upgrade() {
            e.set_text("");
        }
        if let Some(e) = pass_weak_clr.upgrade() {
            e.set_text("");
        }
    });

    let caps_upd = caps.clone();
    let mode_upd = Rc::clone(&selected_mode);
    let busy_upd = Rc::clone(&in_flight);
    let ubox_w = username_box.downgrade();
    let pbox_w = password_box.downgrade();
    let dbox_w = display_name_box.downgrade();
    let ibox_w = invite_box.downgrade();
    let ppbox_w = passphrase_box.downgrade();
    let rem_w = remember_check.downgrade();
    let u_w = username_entry.downgrade();
    let p_w = password_entry.downgrade();
    let i_w = invite_entry.downgrade();
    let pp_w = passphrase_entry.downgrade();
    let hint_w = hint_label.downgrade();
    let submit_w = submit_btn.downgrade();
    let mode_btn_weaks: Vec<glib::WeakRef<gtk::ToggleButton>> = mode_buttons
        .iter()
        .map(|(_, btn)| btn.downgrade())
        .collect();
    let update_form: Rc<dyn Fn()> = Rc::new(move || {
        let mode = mode_upd.get();
        let busy = busy_upd.get();
        let show_user = matches!(
            mode,
            AccountAuthMode::LocalLogin | AccountAuthMode::LocalRegister
        );
        let show_invite = mode == AccountAuthMode::Invite
            || (mode == AccountAuthMode::LocalRegister
                && caps_upd.requires_invite_for_registration());
        let show_pass = mode == AccountAuthMode::Passphrase
            || (mode == AccountAuthMode::LocalRegister
                && caps_upd.requires_passphrase_for_registration());

        if let Some(w) = ubox_w.upgrade() {
            w.set_visible(show_user);
        }
        if let Some(w) = pbox_w.upgrade() {
            w.set_visible(show_user);
        }
        if let Some(w) = dbox_w.upgrade() {
            w.set_visible(true);
        }
        if let Some(w) = ibox_w.upgrade() {
            w.set_visible(show_invite);
        }
        if let Some(w) = ppbox_w.upgrade() {
            w.set_visible(show_pass);
        }
        if let Some(r) = rem_w.upgrade() {
            r.set_visible(mode == AccountAuthMode::LocalLogin);
        }

        let u_txt = u_w
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();
        let p_txt = p_w
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();
        let i_txt = i_w
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();
        let pp_txt = pp_w
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();

        if let Some(h) = hint_w.upgrade() {
            let hint = if mode == AccountAuthMode::LocalRegister {
                if !u_txt.trim().is_empty() {
                    validate_username(&u_txt).or_else(|| {
                        if !p_txt.is_empty() {
                            validate_registration_password(&p_txt)
                        } else {
                            None
                        }
                    })
                } else if !p_txt.is_empty() {
                    validate_registration_password(&p_txt)
                } else {
                    Some(
                        "Username: 3–64 characters ([a-z0-9_.-]). Password: at least 8 characters.",
                    )
                }
            } else {
                None
            };
            match hint {
                Some(text) => {
                    h.set_text(text);
                    h.set_visible(true);
                }
                None => {
                    h.set_text("");
                    h.set_visible(false);
                }
            }
        }

        for bw in &mode_btn_weaks {
            if let Some(b) = bw.upgrade() {
                b.set_sensitive(!busy);
            }
        }
        if let Some(sb) = submit_w.upgrade() {
            sb.set_label(mode.submit_label());
            sb.set_sensitive(!busy && can_submit(mode, &caps_upd, &u_txt, &p_txt, &i_txt, &pp_txt));
        }
    });

    for (mode, btn) in mode_buttons {
        let mode_cell = Rc::clone(&selected_mode);
        let clear_fn = Rc::clone(&clear_secrets);
        let update_fn = Rc::clone(&update_form);
        let err_w = error_label.downgrade();
        btn.connect_toggled(move |b| {
            if !b.is_active() {
                return;
            }
            clear_fn();
            if let Some(e) = err_w.upgrade() {
                e.set_text("");
                e.set_visible(false);
            }
            mode_cell.set(mode);
            update_fn();
        });
    }

    let update_u = Rc::clone(&update_form);
    username_entry.connect_changed(move |_| update_u());
    let update_p = Rc::clone(&update_form);
    password_entry.connect_changed(move |_| update_p());
    let update_i = Rc::clone(&update_form);
    invite_entry.connect_changed(move |_| update_i());
    let update_pp = Rc::clone(&update_form);
    passphrase_entry.connect_changed(move |_| update_pp());

    let ctx_sub = Rc::downgrade(ctx);
    let win_sub = win.downgrade();
    let mode_sub = Rc::clone(&selected_mode);
    let busy_sub = Rc::clone(&in_flight);
    let caps_sub = caps.clone();
    let u_sub = username_entry.downgrade();
    let p_sub = password_entry.downgrade();
    let d_sub = display_name_entry.downgrade();
    let i_sub = invite_entry.downgrade();
    let pp_sub = passphrase_entry.downgrade();
    let rem_sub = remember_check.downgrade();
    let rem_unchecked_sub = Rc::clone(&remember_explicitly_unchecked);
    let err_sub = error_label.downgrade();
    let status_sub = status_label.downgrade();
    let clear_sub = Rc::clone(&clear_secrets);
    let update_sub = Rc::clone(&update_form);
    let submit_action: Rc<dyn Fn()> = Rc::new(move || {
        if busy_sub.get() {
            return;
        }
        let Some(ctx) = ctx_sub.upgrade() else {
            return;
        };
        let mode = mode_sub.get();
        let u_txt = u_sub
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();
        let p_txt = p_sub
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();
        let d_txt = d_sub
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();
        let i_txt = i_sub
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();
        let pp_txt = pp_sub
            .upgrade()
            .map(|e| e.text().to_string())
            .unwrap_or_default();
        if !can_submit(mode, &caps_sub, &u_txt, &p_txt, &i_txt, &pp_txt) {
            return;
        }
        let req = make_session_request(mode, &caps_sub, &u_txt, &p_txt, &d_txt, &i_txt, &pp_txt);
        let remember_choice =
            mode == AccountAuthMode::LocalLogin && rem_sub.upgrade().is_some_and(|c| c.is_active());
        let explicitly_unchecked = mode == AccountAuthMode::LocalLogin && rem_unchecked_sub.get();
        let login_user_for_pw =
            (mode == AccountAuthMode::LocalLogin).then(|| normalized_username(&u_txt));
        let login_pw_for_store =
            (mode == AccountAuthMode::LocalLogin && remember_choice).then(|| p_txt.clone());
        // Immediately wipe secret entry buffers before leaving the main thread.
        clear_sub();

        let (client, scope) = match ctx.session.lock() {
            Ok(guard) => {
                let Some(client) = guard.api_client() else {
                    if let Some(el) = err_sub.upgrade() {
                        el.set_text("Not connected to a server.");
                        el.set_visible(true);
                    }
                    return;
                };
                (client, guard.capture_auth_scope())
            }
            Err(_) => return,
        };

        busy_sub.set(true);
        if let Some(el) = err_sub.upgrade() {
            el.set_text("");
            el.set_visible(false);
        }
        if let Some(sl) = status_sub.upgrade() {
            sl.set_text("Signing in…");
            sl.set_visible(true);
        }
        update_sub();

        let session = Arc::clone(&ctx.session);
        let tx = ctx.tx.clone();
        let busy_done = Rc::clone(&busy_sub);
        let win_done = win_sub.clone();
        let err_done = err_sub.clone();
        let status_done = status_sub.clone();
        let clear_done = Rc::clone(&clear_sub);
        let update_done = Rc::clone(&update_sub);
        spawn_to_main(
            move || -> Result<AuthSubmitOutcome, Option<String>> {
                let auth_resp = match client.create_auth_session(&req) {
                    Ok(resp) => resp,
                    Err(err) => {
                        let is_current = session
                            .lock()
                            .map(|g| g.is_auth_scope_current(&scope))
                            .unwrap_or(false);
                        return if is_current {
                            Err(Some(map_auth_error(&err)))
                        } else {
                            Err(None)
                        };
                    }
                };
                let (post_scope, remint_ch) = match session.lock() {
                    Ok(mut guard) => {
                        if !guard.is_auth_scope_current(&scope) {
                            return Ok(AuthSubmitOutcome::Stale);
                        }
                        let ch = match guard.apply_auth_session(&scope, &auth_resp) {
                            Ok(ch) => ch,
                            Err(err) => {
                                let msg = if err.is_transient_lock() {
                                    "Credential storage is locked. Unlock it and try again."
                                } else {
                                    "Could not save session credentials."
                                };
                                return Err(Some(msg.to_string()));
                            }
                        };
                        let pw_warn = if let Some(ref u) = login_user_for_pw {
                            if let Some(server_url) =
                                guard.active_bookmark().map(|b| b.base_url.clone())
                            {
                                guard.apply_account_auth_password_preference(
                                    &server_url,
                                    u,
                                    login_pw_for_store.as_deref().unwrap_or(""),
                                    remember_choice,
                                    explicitly_unchecked,
                                )
                            } else {
                                None
                            }
                        } else {
                            None
                        };
                        let ps = guard.capture_auth_scope();
                        let persist_toast = guard.take_latest_toast().or_else(|| {
                            pw_warn.map(|w| {
                                ToastMessage::plain(
                                    "Password saved in memory only",
                                    w,
                                    ToastSeverity::Warning,
                                )
                            })
                        });
                        let _ = tx.send(UiUpdate {
                            snapshot: guard.snapshot(),
                            toast: persist_toast,
                        });
                        (ps, ch)
                    }
                    Err(_) => return Ok(AuthSubmitOutcome::Stale),
                };

                if let Some(ch_id) = remint_ch {
                    let tok_start = Instant::now();
                    let remint_display = preferred_display_label_parts(
                        Some(&auth_resp.user.display_name),
                        auth_resp.user.username.as_deref(),
                        Some(&auth_resp.user.user_id),
                        auth_resp.user.provider == mumbo_core::AuthIdentityProvider::Guest,
                    )
                    .to_string();
                    let remint_mix_mode = session
                        .lock()
                        .map(|g| g.preferred_downlink_audio_mode())
                        .unwrap_or(DownlinkAudioMode::Mixed);
                    let remint_res = client.request_join_token_with_timing_and_routing(
                        &ch_id,
                        &JoinTokenRequest {
                            identity: auth_resp.user.user_id.clone(),
                            display_name: remint_display,
                            metadata: String::new(),
                            password: None,
                            passphrase: None,
                            preferred_audio_mix_mode: Some(remint_mix_mode),
                        },
                        Some(&auth_resp.access_token),
                    );
                    let tok_ms = tok_start.elapsed().as_millis() as u64;
                    let tx_enable = match session.lock() {
                        Ok(mut guard) => {
                            if !guard.is_auth_scope_current(&post_scope) {
                                return Ok(AuthSubmitOutcome::Stale);
                            }
                            match remint_res {
                                Ok((tok, routing, timing)) => {
                                    match guard.apply_post_auth_join_token(
                                        &post_scope,
                                        &ch_id,
                                        &tok,
                                        &routing,
                                        timing,
                                        tok_ms,
                                    ) {
                                        Ok(true) => {
                                            let ep = guard.connection_epoch();
                                            let gen = guard.switch_generation();
                                            let _ = tx.send(UiUpdate {
                                                snapshot: guard.snapshot(),
                                                toast: Some(ToastMessage::plain(
                                                    "Signed in",
                                                    "Signed in and refreshed channel session.",
                                                    ToastSeverity::Success,
                                                )),
                                            });
                                            Some((ep, gen))
                                        }
                                        Ok(false) => None,
                                        Err(_) => {
                                            guard.clear_stale_session_after_remint_failure(
                                                &post_scope,
                                            );
                                            let _ = tx.send(UiUpdate {
                                                snapshot: guard.snapshot(),
                                                toast: Some(ToastMessage::plain(
                                                    "Signed in",
                                                    "Signed in, but could not refresh the active channel session. Please rejoin the channel.",
                                                    ToastSeverity::Warning,
                                                )),
                                            });
                                            None
                                        }
                                    }
                                }
                                Err(_) => {
                                    guard.clear_stale_session_after_remint_failure(&post_scope);
                                    let _ = tx.send(UiUpdate {
                                        snapshot: guard.snapshot(),
                                        toast: Some(ToastMessage::plain(
                                            "Signed in",
                                            "Signed in, but could not refresh the active channel session. Please rejoin the channel.",
                                            ToastSeverity::Warning,
                                        )),
                                    });
                                    None
                                }
                            }
                        }
                        Err(_) => None,
                    };
                    if let Some((ep, gen)) = tx_enable {
                        if let Ok(mut guard) = session.lock() {
                            if let Ok(true) =
                                guard.enable_post_connect_transmit_for_generation(ep, gen)
                            {
                                let _ = tx.send(UiUpdate {
                                    snapshot: guard.snapshot(),
                                    toast: None,
                                });
                            }
                        }
                    }
                } else if let Ok(guard) = session.lock() {
                    if guard.is_auth_scope_current(&post_scope) {
                        let _ = tx.send(UiUpdate {
                            snapshot: guard.snapshot(),
                            toast: Some(ToastMessage::plain(
                                "Signed in",
                                "Signed in to your account.",
                                ToastSeverity::Success,
                            )),
                        });
                    }
                }
                Ok(AuthSubmitOutcome::Completed)
            },
            move |outcome| {
                busy_done.set(false);
                if let Some(sl) = status_done.upgrade() {
                    sl.set_text("");
                    sl.set_visible(false);
                }
                match outcome {
                    Ok(AuthSubmitOutcome::Completed | AuthSubmitOutcome::Stale) | Err(None) => {
                        clear_done();
                        if let Some(w) = win_done.upgrade() {
                            w.close();
                        }
                    }
                    Err(Some(msg)) => {
                        if let Some(el) = err_done.upgrade() {
                            el.set_text(&msg);
                            el.set_visible(true);
                        }
                        update_done();
                    }
                }
            },
        );
    });

    let submit_click = Rc::clone(&submit_action);
    submit_btn.connect_clicked(move |_| submit_click());

    let clear_cancel = Rc::clone(&clear_secrets);
    let win_cancel = win.downgrade();
    cancel_btn.connect_clicked(move |_| {
        clear_cancel();
        if let Some(w) = win_cancel.upgrade() {
            w.close();
        }
    });

    let key_ctrl = gtk::EventControllerKey::new();
    let clear_key = Rc::clone(&clear_secrets);
    let win_key = win.downgrade();
    let submit_key = Rc::clone(&submit_action);
    let submit_btn_key = submit_btn.downgrade();
    key_ctrl.connect_key_pressed(move |_, key, _, _| {
        if key == gdk::Key::Escape {
            clear_key();
            if let Some(w) = win_key.upgrade() {
                w.close();
            }
            return glib::Propagation::Stop;
        }
        if matches!(key, gdk::Key::Return | gdk::Key::KP_Enter)
            && submit_btn_key.upgrade().is_some_and(|b| b.is_sensitive())
        {
            submit_key();
            return glib::Propagation::Stop;
        }
        glib::Propagation::Proceed
    });
    win.add_controller(key_ctrl);

    let clear_close = Rc::clone(&clear_secrets);
    let ctx_close = Rc::downgrade(ctx);
    win.connect_close_request(move |_| {
        clear_close();
        if let Some(ctx) = ctx_close.upgrade() {
            ctx.account_auth_window.borrow_mut().take();
        }
        glib::Propagation::Proceed
    });

    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&body));
    win.set_content(Some(&toolbar));
    update_form();
    win.present();
}

fn sync_sidebar_identity_footer(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let vis = sidebar_footer_visibility(
        snapshot.is_connected,
        snapshot.is_signed_in_account(),
        snapshot.is_credential_store_locked(),
    );
    ctx.widgets
        .sidebar_leave_btn
        .set_visible(vis.show_leave_server);
    ctx.widgets
        .sidebar_sign_in_btn
        .set_visible(vis.show_sign_in);
    if !snapshot.is_connected {
        return;
    }
    if snapshot.is_credential_store_locked() {
        let name = snapshot
            .auth_summary
            .as_ref()
            .map(|s| s.preferred_display_label())
            .or_else(|| {
                snapshot
                    .local_identity
                    .as_deref()
                    .filter(|s| !s.starts_with("usr_"))
            })
            .unwrap_or("Account");
        ctx.widgets
            .sidebar_identity_icon
            .set_icon_name(Some("dialog-password-symbolic"));
        ctx.widgets
            .sidebar_identity_label
            .set_text(&format!("{name} (locked)"));
    } else if let Some(summary) = snapshot.auth_summary.as_ref().filter(|s| !s.is_guest) {
        ctx.widgets
            .sidebar_identity_icon
            .set_icon_name(Some("security-high-symbolic"));
        ctx.widgets
            .sidebar_identity_label
            .set_text(summary.preferred_display_label());
    } else {
        let guest =
            preferred_display_label_parts(None, None, snapshot.local_identity.as_deref(), true);
        ctx.widgets
            .sidebar_identity_icon
            .set_icon_name(Some("avatar-default-symbolic"));
        ctx.widgets
            .sidebar_identity_label
            .set_text(&format!("{guest} (Guest)"));
    }
}

fn apply_update(ctx: &Rc<UiContext>, update: UiUpdate) {
    apply_snapshot(ctx, update.snapshot);
    if let Some(toast) = update.toast {
        let text = if toast.message.is_empty() {
            toast.title
        } else {
            format!("{}: {}", toast.title, toast.message)
        };
        match toast.action {
            Some(ToastAction::OpenAccountAuth) => {
                let ctx_weak = Rc::downgrade(ctx);
                ctx.widgets.toast_banner.show_with_action(
                    &text,
                    toast.severity,
                    Some("Sign In"),
                    Some(Rc::new(move || {
                        if let Some(ctx) = ctx_weak.upgrade() {
                            present_account_auth_dialog(&ctx);
                        }
                    })),
                );
            }
            None => {
                ctx.widgets.toast_banner.show(&text, toast.severity);
            }
        }
    }
}

fn schedule_coalesced_snapshot(ctx: &Rc<UiContext>, snapshot: SessionSnapshot) {
    *ctx.pending_snapshot.borrow_mut() = Some(snapshot);
    let should_schedule = ctx.ui_coalescer.borrow_mut().mark(UiDirtyFlags::FULL);
    if should_schedule {
        let ctx_flush = Rc::clone(ctx);
        glib::idle_add_local_once(move || {
            let _ = ctx_flush.ui_coalescer.borrow_mut().take_pending();
            if let Some(snap) = ctx_flush.pending_snapshot.borrow_mut().take() {
                apply_snapshot(&ctx_flush, snap);
            }
        });
    }
}

/// Leaf-only audio meter update invoked on meter-only and speaking-only 50 ms ticks.
/// Never calls `rebuild_channel_tree`, `rebuild_messages`, or `pw.voice_ai_section.refresh()`.
fn sync_audio_meters_leaf(ctx: &Rc<UiContext>, meter: &AudioMeterSnapshot) {
    let preview_level = if meter.in_voice {
        f64::from(meter.local_input_monitor_level.clamp(0.0, 1.0))
    } else if meter.local_mic_preview_active {
        f64::from(meter.local_mic_preview_level.clamp(0.0, 1.0))
    } else {
        0.0
    };
    if let Some(pw) = ctx.prefs_widgets.borrow().clone() {
        pw.vad_level_state.set(preview_level);
        pw.vad_meter.queue_draw();
        let meter_sub = if meter.in_voice && (meter.is_muted || meter.is_deafened) {
            format!(
                "Live local monitor · Muted ({:.1} dBFS · zero SFU uplink)",
                meter.local_input_monitor_dbfs
            )
        } else if meter.in_voice {
            format!(
                "Live local monitor ({:.1} dBFS)",
                meter.local_input_monitor_dbfs
            )
        } else if meter.local_mic_preview_active {
            format!(
                "Live local monitor · Zero network uplink ({})",
                format_dbfs_percent_label(preview_level as f32, true)
            )
        } else {
            format!(
                "Idle (0% mic capture · {})",
                format_dbfs_percent_label(0.0, true)
            )
        };
        pw.meter_row.set_subtitle(&meter_sub);
    }
    if let Some(mw) = ctx.mixer_widgets.borrow().clone() {
        let monitor_active = meter.local_mic_preview_active || meter.in_voice;
        let status_text = if meter.in_voice && (meter.is_muted || meter.is_deafened) {
            format!(
                "Local Monitor · Muted ({:.1} dBFS · zero SFU uplink)",
                meter.local_input_monitor_dbfs
            )
        } else if meter.in_voice {
            format!(
                "Live Input Monitor ({:.1} dBFS)",
                meter.local_input_monitor_dbfs
            )
        } else if meter.local_mic_preview_active {
            "Local Monitor · Zero network uplink".to_string()
        } else {
            "Idle · Zero network uplink".to_string()
        };
        mw.status_label.set_text(&status_text);
        if monitor_active {
            mw.status_dot.remove_css_class("mumbo-status-dot-idle");
            mw.status_dot.add_css_class("mumbo-status-dot-active");
        } else {
            mw.status_dot.remove_css_class("mumbo-status-dot-active");
            mw.status_dot.add_css_class("mumbo-status-dot-idle");
        }
        let raw_input_level = preview_level;
        for tw in &mw.track_widgets {
            let gain = tw.gain_scale.value();
            let muted = tw.mute_button.is_active();
            let meter_val = if !monitor_active || muted {
                0.0
            } else {
                (raw_input_level * gain).clamp(0.0, 1.0)
            };
            tw.level_bar.set_value(meter_val);
            tw.level_label
                .set_text(&formatted_dbfs(meter_val as f32, true));
        }
    }
    if meter.loopback_mode == LoopbackMode::Server {
        let rtt_text = meter
            .loopback_rtt_ms
            .map(|ms| format!("{ms} ms RTT"))
            .unwrap_or_else(|| "— ms RTT".to_string());
        ctx.widgets.loopback_banner_rtt.set_text(&rtt_text);
    }
}

fn apply_speaking_avatar_classes(widget: &gtk::Widget, has_avatar: bool, is_speaking: bool) {
    if has_avatar {
        if is_speaking {
            widget.remove_css_class("mumbo-avatar-circle-idle");
            widget.add_css_class("mumbo-avatar-circle-speaking");
        } else {
            widget.remove_css_class("mumbo-avatar-circle-speaking");
            widget.add_css_class("mumbo-avatar-circle-idle");
        }
    } else if is_speaking {
        widget.remove_css_class("mumbo-avatar-bare-idle");
        widget.add_css_class("mumbo-avatar-bare-speaking");
    } else {
        widget.remove_css_class("mumbo-avatar-bare-speaking");
        widget.add_css_class("mumbo-avatar-bare-idle");
    }
}

/// Patches strictly speaking avatar rings and mute/deafen icons on retained
/// participant row leaf widgets without invoking `rebuild_channel_tree`.
fn patch_channel_tree_speaking_leaf(
    ctx: &Rc<UiContext>,
    active_channel_id: Option<&str>,
    local_speaking: bool,
    participants: &[ParticipantSpeakingState],
) {
    let Some(ch_id) = active_channel_id else {
        return;
    };
    let mut cache_opt = ctx.channel_tree_cache.borrow_mut();
    let Some(cache) = cache_opt.as_mut() else {
        return;
    };
    for p in participants {
        let speaking = if p.is_local {
            local_speaking
        } else {
            p.is_speaking
        };
        let key = (ch_id.to_string(), p.identity.clone());
        let mut user_muted = false;
        // Keep cached leaf state in sync so the next full snapshot sees no stale diff.
        for (ch_s, _, part_list) in &mut cache.key.channels {
            if ch_s.channel_id == ch_id {
                for (ps, pl) in part_list {
                    if ps.identity == p.identity {
                        pl.is_speaking = speaking;
                        pl.is_muted = p.is_muted;
                        pl.is_deafened = p.is_deafened;
                        user_muted = pl.user_muted;
                        break;
                    }
                }
                break;
            }
        }
        if let Some(handles) = cache.participants.get(&key) {
            apply_speaking_avatar_classes(&handles.avatar_widget, handles.has_avatar, speaking);
            if p.is_deafened {
                handles
                    .state_icon
                    .set_icon_name(Some("audio-volume-muted-symbolic"));
                handles.state_icon.set_visible(true);
            } else if p.is_muted || user_muted {
                handles
                    .state_icon
                    .set_icon_name(Some("microphone-disabled-symbolic"));
                handles.state_icon.set_visible(true);
            } else {
                handles.state_icon.set_visible(false);
            }
        }
    }
}

fn apply_snapshot(ctx: &Rc<UiContext>, snapshot: SessionSnapshot) {
    *ctx.voice_poll_telemetry.borrow_mut() = Some(VoicePollTelemetry::from_snapshot(&snapshot));
    *ctx.latest_snapshot.borrow_mut() = snapshot.clone();
    let anim_on = animations_enabled();
    sync_appearance_class(&ctx.widgets.window, snapshot.audio_settings.appearance);
    sync_reduced_motion_class(&ctx.widgets.window, anim_on);
    sync_static_glass_surfaces(ctx, anim_on);
    ctx.updater_controller
        .sync_appearance_dark(ctx.widgets.window.has_css_class("mumbo-dark"));
    ctx.updater_controller
        .sync_voice_active(crate::updater::is_voice_active(&snapshot.voice_state));
    if !snapshot.is_connected {
        cancel_typing_timers(ctx);
        ctx.typing_emitter.borrow_mut().on_disconnect();
        *ctx.last_composer_typing_target.borrow_mut() = None;
    } else {
        let next_target = current_typing_target(&snapshot);
        let target_changed = *ctx.last_composer_typing_target.borrow() != next_target;
        if target_changed {
            let cmds = ctx
                .typing_emitter
                .borrow_mut()
                .on_target_switch(next_target.clone());
            dispatch_typing_commands(ctx, cmds);
            cancel_typing_heartbeat_timer(ctx);
            *ctx.last_composer_typing_target.borrow_mut() = next_target;
        }
    }
    update_typing_indicator_from_payloads(ctx, &snapshot.active_typers, &snapshot);

    if let Some(tray) = ctx.tray.borrow().as_ref() {
        tray.update(&snapshot, ctx.widgets.window.is_visible());
    }

    ctx.widgets
        .disconnect_button
        .set_sensitive(snapshot.is_connected);
    ctx.widgets
        .refresh_button
        .set_sensitive(snapshot.is_connected);
    ctx.widgets
        .create_channel_menu_button
        .set_sensitive(snapshot.is_connected);
    ctx.widgets
        .go_live_menu_button
        .set_sensitive(snapshot.is_connected);
    ctx.widgets.audio_pill.set_visible(true);

    let subtitle = format_sidebar_subtitle(
        snapshot.server_info.as_ref().map(|info| info.name.as_str()),
        snapshot.latency_ms,
    );
    update_sidebar_subtitle_leaf(ctx, &subtitle);

    // Sync audio pill icons and semantic colors (Deafen red > Mute orange).
    *ctx.syncing_audio.borrow_mut() = true;
    ctx.widgets.mute_button.set_active(snapshot.is_muted);
    ctx.widgets.deafen_button.set_active(snapshot.is_deafened);
    ctx.widgets.audio_pill.set_tooltip_text(Some(&format!(
        "PTT: {} ({})",
        snapshot.ptt_hotkey.display_label(),
        snapshot.ptt_backend.label()
    )));
    *ctx.syncing_audio.borrow_mut() = false;

    // Sync standalone Audio Mixer window, Connection Stats, and any open per-user audio popover.
    sync_mixer_widgets(ctx, &snapshot);
    sync_connection_stats_widgets(ctx, &snapshot);
    if let Some((id, audio_mix_widgets)) = ctx.active_user_audio_popover.borrow().clone() {
        refresh_per_user_audio_mix_widgets(ctx, &audio_mix_widgets, &id, &snapshot);
    }

    let lb_active = snapshot.loopback.mode.is_active();
    let lb_server = snapshot.loopback.mode == LoopbackMode::Server;
    ctx.widgets.loopback_banner.set_visible(lb_active);
    if lb_active {
        ctx.widgets.loopback_banner_title.set_text(if lb_server {
            "Server Audio Loopback Active"
        } else {
            "Local Audio Loopback Active"
        });
        ctx.widgets.loopback_banner_subtitle.set_text(if lb_server {
            "Not transmitting to channel · Private SFU round-trip"
        } else {
            "Not transmitting to channel · Local device monitor"
        });
        ctx.widgets.loopback_banner_rtt.set_visible(lb_server);
        if lb_server {
            let rtt_text = snapshot
                .loopback
                .telemetry
                .as_ref()
                .and_then(|t| t.rtt_ms)
                .map(|ms| format!("{ms} ms RTT"))
                .unwrap_or_else(|| "— ms RTT".to_string());
            ctx.widgets.loopback_banner_rtt.set_text(&rtt_text);
        }
    }

    sync_preferences_widgets(ctx, &snapshot);
    sync_sidebar_identity_footer(ctx, &snapshot);
    set_revealer_visible(
        &ctx.widgets.dm_guest_banner_revealer,
        should_show_guest_dm_banner(
            snapshot.is_connected,
            snapshot.active_direct_target.is_some(),
            snapshot.is_signed_in_account(),
            snapshot.is_credential_store_locked(),
            snapshot.server_capabilities.guest_direct_messages,
            snapshot.direct_message_requires_account,
        ),
        MOTION_BANNER_SLIDE_MS,
    );

    ctx.widgets
        .deafen_button
        .remove_css_class("mumbo-btn-deafened");
    ctx.widgets.mute_button.remove_css_class("mumbo-btn-muted");
    ctx.widgets
        .mute_button
        .remove_css_class("mumbo-btn-deafened");
    if snapshot.is_deafened {
        ctx.widgets
            .deafen_button
            .set_icon_name("audio-volume-muted-symbolic");
        ctx.widgets
            .deafen_button
            .add_css_class("mumbo-btn-deafened");
        ctx.widgets
            .mute_button
            .set_icon_name("microphone-disabled-symbolic");
        ctx.widgets.mute_button.add_css_class("mumbo-btn-deafened");
    } else if snapshot.is_muted {
        ctx.widgets
            .deafen_button
            .set_icon_name("audio-speakers-symbolic");
        ctx.widgets
            .mute_button
            .set_icon_name("microphone-disabled-symbolic");
        ctx.widgets.mute_button.add_css_class("mumbo-btn-muted");
    } else {
        ctx.widgets
            .deafen_button
            .set_icon_name("audio-speakers-symbolic");
        ctx.widgets
            .mute_button
            .set_icon_name("audio-input-microphone-symbolic");
    }

    // Update PTT hold button visibility & active state.
    let show_ptt = snapshot.is_connected && snapshot.transmit_mode == TransmitMode::PushToTalk;
    ctx.widgets.ptt_button.set_visible(show_ptt);
    if snapshot.is_transmitting {
        ctx.widgets.ptt_button.add_css_class("mumbo-ptt-active");
        ctx.widgets.ptt_button.set_label("Transmitting…");
    } else {
        ctx.widgets.ptt_button.remove_css_class("mumbo-ptt-active");
        ctx.widgets.ptt_button.set_label(&format!(
            "Hold to Talk ({})",
            snapshot.audio_settings.ptt_shortcut
        ));
    }

    if !snapshot.is_connected {
        ctx.widgets.sidebar_stack.set_visible_child_name("welcome");
        ctx.widgets.content_stack.set_visible_child_name("welcome");
        ctx.widgets.content_title.set_title("Mumbo");
        ctx.widgets.content_title.set_subtitle("Welcome");
        set_revealer_visible(
            &ctx.widgets.leave_button_revealer,
            false,
            MOTION_FLOATING_CONTROL_MS,
        );
        ctx.widgets.leave_button.set_sensitive(false);
        ctx.search_state.borrow_mut().reset();
        ctx.search_pull_accum.set(0.0);
        if !ctx.widgets.search_entry.text().is_empty() {
            ctx.widgets.search_entry.set_text("");
        }
        sync_sidebar_search_visibility(ctx);
        ctx.last_live_fetch_channel.borrow_mut().take();
        ctx.last_history_channel.borrow_mut().take();
        cancel_deferred_post_join_refreshes(ctx);
        cancel_read_cursor_debounce(ctx);
        if let Ok(mut th) = ctx.read_cursor_throttle.lock() {
            th.in_flight = None;
            th.backoff.clear();
        }
        close_reader_inspector_popover(ctx);
        close_profile_popover(ctx);
        close_active_message_context_popover(ctx);
        cancel_editing_message(ctx, false);
        cancel_replying_message(ctx, false);
        clear_composer_notice(ctx);
        ctx.seen_pending_attachment_ids.borrow_mut().clear();
        ctx.mention_state.borrow_mut().reset();
        rebuild_mention_popover(ctx);
        ctx.last_cursor_refresh_token.borrow_mut().take();
        ctx.last_cursor_refresh_channel.borrow_mut().take();
        ctx.last_dm_history_token.borrow_mut().take();
        ctx.last_dm_history_peer.borrow_mut().take();
        ctx.last_dm_refresh_scope_gen.set(0);
        ctx.last_rendered_dm_peer.borrow_mut().take();
        ctx.was_joined.set(false);
        ctx.avatar_cache.clear_for_disconnect();
        ctx.avatar_in_flight.borrow_mut().clear();
        ctx.photo_stack_interaction_lock.set(false);
        ctx.last_sse_epoch.set(0);
        ctx.last_sse_scope_gen.set(0);
        ctx.attachment_cache.clear_for_disconnect();
        ctx.texture_cache.clear_for_disconnect();
        clear_remembered_image_dimensions();
        clear_corner_tail_cache();
        ctx.channel_tree_cache.borrow_mut().take();
        ctx.collapsed_channel_ids.borrow_mut().clear();
        ctx.timeline_cache.borrow_mut().keys.clear();
        ctx.timeline_cache.borrow_mut().rows.clear();
        ctx.voice_poll_telemetry.borrow_mut().take();
        ctx.last_cache_channel_id.borrow_mut().take();
        if let Some(stage) = ctx.live_stage.borrow().as_ref() {
            stage.apply_snapshot(&snapshot);
        }
        let maybe_gl = ctx.go_live_dialog.borrow_mut().take();
        if let Some(gl) = maybe_gl {
            gl.window.close();
        }
        sync_send_button_visibility(ctx);
        sync_switch_transition_widgets(ctx, &snapshot, anim_on);
        cancel_in_channel_health_timer(ctx);
        sync_keyring_notice_banner(ctx, &snapshot);
        rebuild_saved_identities(ctx, &snapshot);
        rebuild_favourites(ctx, &snapshot);
        sync_quick_connect_status(ctx, &snapshot);
        sync_welcome_probe_lifecycle(ctx);
        return;
    }

    cancel_welcome_probe_timers(ctx);
    sync_in_channel_health_lifecycle(ctx);
    ctx.widgets.sidebar_stack.set_visible_child_name("channels");
    ctx.widgets.content_stack.set_visible_child_name("detail");

    ctx.widgets
        .dm_section_box
        .set_visible(snapshot.is_connected);
    sync_switch_transition_widgets(ctx, &snapshot, anim_on);
    rebuild_channel_tree(ctx, &snapshot, anim_on);
    rebuild_dm_inbox_section(ctx, &snapshot);

    let in_voice = matches!(snapshot.voice_state, VoiceConnectionState::Connected { .. });
    set_revealer_visible(
        &ctx.widgets.leave_button_revealer,
        in_voice,
        MOTION_FLOATING_CONTROL_MS,
    );
    ctx.widgets.leave_button.set_sensitive(in_voice);

    let locale = ctx.reader_locale;
    if let Some(ref dm_target) = snapshot.active_direct_target {
        let is_online = snapshot.is_identity_online(&dm_target.identity);
        let online_text = dm_online_label(is_online, locale);
        let resolved_title =
            resolve_peer_display_label(Some(&dm_target.display_name), &dm_target.identity);
        let resolved_subtitle = match resolve_peer_handle(&dm_target.identity) {
            Some(handle) => format!("@{handle} · {online_text}"),
            None => online_text.to_string(),
        };
        ctx.widgets.content_title.set_title(resolved_title);
        ctx.widgets.content_title.set_subtitle(&resolved_subtitle);
        ctx.widgets
            .message_entry
            .set_placeholder_text(Some(&format!("Message {resolved_title}")));

        ctx.widgets.dm_thread_header.set_visible(true);
        ctx.widgets.dm_thread_header_name.set_text(resolved_title);
        ctx.widgets
            .dm_thread_header_sub
            .set_text(&resolved_subtitle);
        let back_lbl = format!(
            "← {}",
            dm_back_to_channel_label(&snapshot.active_channel_name(), locale)
        );
        ctx.widgets.dm_thread_back_btn.set_label(&back_lbl);
        ctx.widgets
            .dm_thread_back_btn
            .update_property(&[gtk::accessible::Property::Label(&back_lbl)]);

        while let Some(child) = ctx.widgets.dm_thread_header_avatar.first_child() {
            ctx.widgets.dm_thread_header_avatar.remove(&child);
        }
        let conv_meta = snapshot
            .direct_conversations
            .iter()
            .find(|c| c.peer_identity == dm_target.identity);
        let avatar = build_dm_avatar_with_presence(
            ctx,
            &snapshot,
            &dm_target.identity,
            resolved_title,
            conv_meta.and_then(|c| c.peer_has_avatar),
            conv_meta.and_then(|c| c.peer_avatar_etag.as_deref()),
            DM_HEADER_AVATAR_SIZE,
            is_online,
        );
        ctx.widgets.dm_thread_header_avatar.append(&avatar);

        ctx.widgets.dm_privacy_footer.set_visible(true);
        ctx.widgets
            .dm_privacy_footer_label
            .set_text(&dm_privacy_footer_label(resolved_title, locale));
        ctx.widgets.composer_plus_badge.set_visible(false);
    } else {
        ctx.widgets.dm_thread_header.set_visible(false);
        ctx.widgets.dm_privacy_footer.set_visible(false);
        let selected = snapshot.selected_channel_id.as_deref().and_then(|id| {
            snapshot
                .flat_channels
                .iter()
                .find(|e| e.channel.id == id)
                .map(|e| &e.channel)
        });

        if let Some(channel) = selected {
            ctx.widgets.content_title.set_title(&channel.name);
            ctx.widgets.content_title.set_subtitle(&channel.room_name);
            ctx.widgets
                .message_entry
                .set_placeholder_text(Some(&format!("Message #{}", channel.name)));
            let live_count = snapshot.channel_live_count(&channel.id);
            let streams_label = if live_count > 0 {
                format!("Streams ({live_count})")
            } else {
                "Streams".to_string()
            };
            if let Some(child) = ctx
                .widgets
                .composer_plus_streams_item
                .child()
                .and_then(|c| c.downcast::<gtk::Label>().ok())
            {
                child.set_text(&streams_label);
            }
            if live_count > 0 {
                ctx.widgets
                    .composer_plus_badge
                    .set_text(&live_count.to_string());
                ctx.widgets.composer_plus_badge.set_visible(true);
            } else {
                ctx.widgets.composer_plus_badge.set_visible(false);
            }
        } else {
            ctx.widgets.content_title.set_title("Channel");
            ctx.widgets.content_title.set_subtitle("");
            ctx.widgets.composer_plus_badge.set_visible(false);
        }
    }

    ctx.widgets.voice_banner.set_visible(!in_voice);
    if !in_voice {
        ctx.widgets
            .voice_banner_label
            .set_text("Microphone is idle on cold start. Right-click a channel to Join Voice.");
    }

    let (epoch, server_url, identity, current_switch_gen) = match ctx.session.lock() {
        Ok(guard) => {
            let url = guard
                .active_bookmark()
                .map(|b| b.base_url.clone())
                .unwrap_or_default();
            let id = guard.effective_local_identity().unwrap_or("").to_string();
            (guard.connection_epoch(), url, id, guard.switch_generation())
        }
        Err(_) => (
            ctx.last_cache_epoch.get(),
            String::new(),
            String::new(),
            snapshot.switch_status.switch_generation,
        ),
    };
    let current_scope = DeferredPostJoinScope {
        switch_generation: current_switch_gen,
        connection_epoch: epoch,
        session_scope_generation: snapshot.session_scope_generation,
    };
    let scope = (server_url, identity);
    let channel_changed_for_cache =
        snapshot.selected_channel_id != *ctx.last_cache_channel_id.borrow();
    if (!snapshot.is_connected && !ctx.attachment_cache.is_empty())
        || epoch != ctx.last_cache_epoch.get()
        || scope != *ctx.last_cache_scope.borrow()
    {
        cancel_deferred_post_join_refreshes(ctx);
        cancel_read_cursor_debounce(ctx);
        if let Ok(mut th) = ctx.read_cursor_throttle.lock() {
            th.in_flight = None;
            th.backoff.clear();
        }
        close_reader_inspector_popover(ctx);
        close_profile_popover(ctx);
        close_active_message_context_popover(ctx);
        cancel_editing_message(ctx, false);
        cancel_replying_message(ctx, false);
        clear_composer_notice(ctx);
        ctx.seen_pending_attachment_ids.borrow_mut().clear();
        ctx.mention_state.borrow_mut().reset();
        rebuild_mention_popover(ctx);
        ctx.last_live_fetch_channel.borrow_mut().take();
        ctx.last_history_channel.borrow_mut().take();
        ctx.last_cursor_refresh_token.borrow_mut().take();
        ctx.last_cursor_refresh_channel.borrow_mut().take();
        ctx.last_dm_history_token.borrow_mut().take();
        ctx.last_dm_history_peer.borrow_mut().take();
        ctx.last_dm_refresh_scope_gen.set(0);
        ctx.last_rendered_dm_peer.borrow_mut().take();
        ctx.was_joined.set(false);
        ctx.avatar_cache.clear_for_server_switch();
        ctx.avatar_in_flight.borrow_mut().clear();
        ctx.photo_stack_interaction_lock.set(false);
        ctx.attachment_cache.clear_for_server_switch();
        ctx.texture_cache.clear_for_server_switch();
        clear_remembered_image_dimensions();
        clear_corner_tail_cache();
        ctx.channel_tree_cache.borrow_mut().take();
        ctx.collapsed_channel_ids.borrow_mut().clear();
        ctx.timeline_cache.borrow_mut().keys.clear();
        ctx.timeline_cache.borrow_mut().rows.clear();
        ctx.last_cache_epoch.set(epoch);
        *ctx.last_cache_scope.borrow_mut() = scope;
        *ctx.last_cache_channel_id.borrow_mut() = snapshot.selected_channel_id.clone();
        ctx.last_rendered_msg_sig.borrow_mut().clear();
    } else if channel_changed_for_cache {
        close_reader_inspector_popover(ctx);
        cancel_editing_message(ctx, false);
        ctx.photo_stack_interaction_lock.set(false);
        ctx.attachment_cache.clear_for_channel_switch();
        ctx.texture_cache.clear_for_channel_switch();
        clear_corner_tail_cache();
        ctx.timeline_cache.borrow_mut().keys.clear();
        ctx.timeline_cache.borrow_mut().rows.clear();
        *ctx.last_cache_channel_id.borrow_mut() = snapshot.selected_channel_id.clone();
        ctx.last_rendered_msg_sig.borrow_mut().clear();
    }

    rebuild_pending_attachments(ctx);
    sync_send_button_visibility(ctx);
    rebuild_messages(ctx, &snapshot);
    refresh_open_reader_popover(ctx, &snapshot);

    if let Some(stage) = ctx.live_stage.borrow().clone() {
        stage.apply_snapshot(&snapshot);
    }
    if let Some(gl) = ctx.go_live_dialog.borrow().clone() {
        gl.sync_from_session(&snapshot, &ctx.session);
    }
    restart_sse_if_scope_changed(ctx, epoch, &snapshot);
    cancel_deferred_post_join_if_stale(ctx, current_scope);
    let live_ch_changed = snapshot.selected_channel_id != *ctx.last_live_fetch_channel.borrow();
    let history_ch_changed = snapshot.selected_channel_id != *ctx.last_history_channel.borrow();
    let scope_changed_for_history =
        ctx.last_history_scope_gen.get() != snapshot.session_scope_generation;
    let mut deferred_tasks = Vec::new();
    if live_ch_changed {
        let pending_ch_mismatch = ctx.last_deferred_channel.borrow().as_deref()
            != snapshot.selected_channel_id.as_deref();
        let carry_presence = if pending_ch_mismatch {
            ctx.deferred_post_join_queue
                .borrow()
                .has_pending_task(current_scope, &DeferredPostJoinTask::PresenceRefresh)
        } else {
            false
        };
        if pending_ch_mismatch {
            cancel_deferred_post_join_refreshes(ctx);
        }
        if let Some(ch_id) = snapshot.selected_channel_id.clone() {
            deferred_tasks.push(DeferredPostJoinTask::LiveStreams { channel_id: ch_id });
        }
        if carry_presence {
            deferred_tasks.push(DeferredPostJoinTask::PresenceRefresh);
        }
    }
    if history_ch_changed || scope_changed_for_history {
        *ctx.last_history_channel.borrow_mut() = snapshot.selected_channel_id.clone();
        ctx.last_history_scope_gen
            .set(snapshot.session_scope_generation);
        if let Some(ch_id) = snapshot.selected_channel_id.clone() {
            fetch_channel_history_async(ctx, ch_id);
        }
    }

    let join_token_now = ctx
        .session
        .lock()
        .ok()
        .and_then(|g| g.active_join_token().map(str::to_string));
    let is_joined_now = join_token_now.is_some();
    let joined_transition = !ctx.was_joined.get() && is_joined_now;
    let token_changed = join_token_now != *ctx.last_cursor_refresh_token.borrow();
    let dm_token_changed = join_token_now != *ctx.last_dm_history_token.borrow();
    let cursor_ch_changed =
        snapshot.selected_channel_id != *ctx.last_cursor_refresh_channel.borrow();
    ctx.was_joined.set(is_joined_now);

    if is_joined_now && (joined_transition || dm_token_changed) {
        *ctx.last_dm_history_token.borrow_mut() = join_token_now;
        ctx.last_dm_history_peer.borrow_mut().take();
    }
    if is_joined_now && (live_ch_changed || cursor_ch_changed || joined_transition || token_changed)
    {
        if let Some(ch_id) = snapshot.selected_channel_id.clone() {
            deferred_tasks.push(DeferredPostJoinTask::ReadCursors { channel_id: ch_id });
        }
        if let Some(active_ch) = snapshot.active_channel_id.clone() {
            if snapshot.selected_channel_id.as_deref() != Some(active_ch.as_str()) {
                deferred_tasks.push(DeferredPostJoinTask::ReadCursors {
                    channel_id: active_ch,
                });
            }
        }
        if ctx.last_dm_refresh_scope_gen.get() != snapshot.session_scope_generation {
            deferred_tasks.push(DeferredPostJoinTask::DirectConversations);
        }
        if joined_transition || token_changed {
            deferred_tasks.push(DeferredPostJoinTask::PresenceRefresh);
        }
    } else if !is_joined_now {
        ctx.last_cursor_refresh_token.borrow_mut().take();
        ctx.last_dm_history_token.borrow_mut().take();
    }
    if !deferred_tasks.is_empty() {
        schedule_deferred_post_join_refreshes(
            ctx,
            current_scope,
            snapshot.selected_channel_id.clone(),
            deferred_tasks,
        );
    }

    if let Some(ref dm_target) = snapshot.active_direct_target {
        if is_joined_now
            && ctx.last_dm_history_peer.borrow().as_deref() != Some(dm_target.identity.as_str())
        {
            *ctx.last_dm_history_peer.borrow_mut() = Some(dm_target.identity.clone());
            fetch_direct_history_async(ctx, dm_target.identity.clone());
        }
    } else {
        ctx.last_dm_history_peer.borrow_mut().take();
    }

    if let Some(ch_id) = snapshot.selected_channel_id.as_deref() {
        schedule_channel_read_cursor_update(ctx, ch_id, &snapshot, epoch);
    }
}

fn format_sidebar_subtitle(server_name: Option<&str>, latency_ms: Option<u64>) -> String {
    match (server_name, latency_ms) {
        (Some(name), Some(ms)) => format!("{name} ({ms} ms)"),
        (Some(name), None) => name.to_string(),
        (None, _) => "Disconnected".to_string(),
    }
}

fn update_sidebar_subtitle_leaf(ctx: &Rc<UiContext>, subtitle: &str) {
    if ctx.last_sidebar_subtitle.borrow().as_str() == subtitle {
        return;
    }
    *ctx.last_sidebar_subtitle.borrow_mut() = subtitle.to_string();
    ctx.widgets.sidebar_title.set_subtitle(subtitle);
}

fn cancel_welcome_probe_timers(ctx: &Rc<UiContext>) {
    let probe_timer = ctx.server_probe_timer.borrow_mut().take();
    if let Some(id) = probe_timer {
        id.remove();
    }
    let debounce_timer = ctx.quick_probe_debounce_timer.borrow_mut().take();
    if let Some(id) = debounce_timer {
        id.remove();
    }
    let health_timer = ctx.welcome_health_timer.borrow_mut().take();
    if let Some(id) = health_timer {
        id.remove();
    }
    let next_gen = ctx.welcome_health_loop_gen.get().wrapping_add(1).max(1);
    ctx.welcome_health_loop_gen.set(next_gen);
    ctx.welcome_health_in_flight.set(false);
}

fn cancel_in_channel_health_timer(ctx: &Rc<UiContext>) {
    let timer = ctx.in_channel_health_timer.borrow_mut().take();
    if let Some(id) = timer {
        id.remove();
    }
    let next_gen = ctx.in_channel_health_loop_gen.get().wrapping_add(1).max(1);
    ctx.in_channel_health_loop_gen.set(next_gen);
    ctx.in_channel_health_in_flight.set(false);
    ctx.in_channel_health_scope.set((0, 0));
}

fn should_run_in_channel_health_probe(ctx: &Rc<UiContext>) -> bool {
    if !ctx.latest_snapshot.borrow().is_connected || ctx.quitting.get() {
        return false;
    }
    ctx.widgets.window.is_mapped()
        && ctx.widgets.window.is_visible()
        && ctx.widgets.window.is_active()
}

fn schedule_in_channel_health_tick(ctx: &Rc<UiContext>, loop_gen: u64, epoch: u64, scope_gen: u64) {
    if ctx.in_channel_health_timer.borrow().is_some()
        || ctx.in_channel_health_in_flight.get()
        || ctx.in_channel_health_loop_gen.get() != loop_gen
        || !should_run_in_channel_health_probe(ctx)
    {
        return;
    }
    let ctx_weak = Rc::downgrade(ctx);
    let src_id = glib::timeout_add_local_once(
        Duration::from_secs(SERVER_HEALTH_POLL_INTERVAL_SECS),
        move || {
            let Some(ctx) = ctx_weak.upgrade() else {
                return;
            };
            let _ = ctx.in_channel_health_timer.borrow_mut().take();
            if ctx.in_channel_health_loop_gen.get() != loop_gen
                || ctx.in_channel_health_scope.get() != (epoch, scope_gen)
                || !should_run_in_channel_health_probe(&ctx)
            {
                return;
            }
            start_in_channel_health_probe_cycle(&ctx, loop_gen, epoch, scope_gen);
        },
    );
    *ctx.in_channel_health_timer.borrow_mut() = Some(src_id);
}

fn start_in_channel_health_probe_cycle(
    ctx: &Rc<UiContext>,
    loop_gen: u64,
    expected_epoch: u64,
    expected_scope_gen: u64,
) {
    let target = ctx.session.lock().ok().and_then(|guard| {
        if !guard.is_connected()
            || guard.connection_epoch() != expected_epoch
            || guard.session_scope_generation() != expected_scope_gen
        {
            return None;
        }
        let client = guard.api_client()?;
        Some((client.base_url().to_string(), guard.probe_transport()))
    });
    let Some((base_url, transport)) = target else {
        cancel_in_channel_health_timer(ctx);
        return;
    };

    ctx.in_channel_health_in_flight.set(true);
    let session = Arc::clone(&ctx.session);
    let ctx_weak = Rc::downgrade(ctx);
    spawn_to_main(
        move || {
            let Ok(rtt_ms) = probe_health_url_with_transport(&base_url, transport) else {
                return None;
            };
            let mut applied = None;
            let _ = session.lock().map(|mut guard| {
                if guard.apply_in_channel_latency(expected_epoch, expected_scope_gen, rtt_ms) {
                    if let Some(info) = guard.server_info() {
                        applied = Some((info.name.clone(), rtt_ms));
                    }
                }
            });
            applied
        },
        move |maybe_latency| {
            let Some(ctx) = ctx_weak.upgrade() else {
                return;
            };
            if ctx.in_channel_health_loop_gen.get() != loop_gen {
                return;
            }
            ctx.in_channel_health_in_flight.set(false);
            if let Some((server_name, rtt_ms)) = maybe_latency {
                let connected = ctx.latest_snapshot.borrow().is_connected;
                if connected
                    && ctx.in_channel_health_scope.get() == (expected_epoch, expected_scope_gen)
                {
                    {
                        let mut snap = ctx.latest_snapshot.borrow_mut();
                        snap.latency_ms = Some(rtt_ms);
                    }
                    let subtitle = format_sidebar_subtitle(Some(&server_name), Some(rtt_ms));
                    update_sidebar_subtitle_leaf(&ctx, &subtitle);
                }
            }
            if ctx.in_channel_health_loop_gen.get() == loop_gen
                && ctx.in_channel_health_scope.get() == (expected_epoch, expected_scope_gen)
                && should_run_in_channel_health_probe(&ctx)
            {
                schedule_in_channel_health_tick(&ctx, loop_gen, expected_epoch, expected_scope_gen);
            }
        },
    );
}

fn sync_in_channel_health_lifecycle(ctx: &Rc<UiContext>) {
    if !should_run_in_channel_health_probe(ctx) {
        cancel_in_channel_health_timer(ctx);
        return;
    }
    let scope = ctx.session.lock().ok().and_then(|guard| {
        if !guard.is_connected() || guard.api_client().is_none() {
            return None;
        }
        Some((guard.connection_epoch(), guard.session_scope_generation()))
    });
    let Some((epoch, scope_gen)) = scope else {
        cancel_in_channel_health_timer(ctx);
        return;
    };
    if ctx.in_channel_health_scope.get() != (epoch, scope_gen) {
        cancel_in_channel_health_timer(ctx);
        ctx.in_channel_health_scope.set((epoch, scope_gen));
    }
    let loop_gen = ctx.in_channel_health_loop_gen.get();
    schedule_in_channel_health_tick(ctx, loop_gen, epoch, scope_gen);
}

fn should_run_welcome_probes(ctx: &Rc<UiContext>) -> bool {
    if ctx.latest_snapshot.borrow().is_connected
        || ctx.welcome_connect_in_flight.load(Ordering::Acquire)
        || ctx.quitting.get()
    {
        return false;
    }
    if !ctx.welcome_sidebar_mapped.get() || !ctx.widgets.welcome_sidebar.is_mapped() {
        return false;
    }
    if !ctx.widgets.window.is_mapped()
        || !ctx.widgets.window.is_visible()
        || !ctx.widgets.window.is_active()
    {
        return false;
    }
    ctx.widgets.sidebar_stack.visible_child_name().as_deref() == Some("welcome")
}

fn collect_welcome_probe_urls(ctx: &Rc<UiContext>) -> Vec<String> {
    let mut urls = Vec::new();
    {
        let snap = ctx.latest_snapshot.borrow();
        for bookmark in &snap.bookmarks {
            urls.push(bookmark.base_url.clone());
        }
        for bookmark in &snap.recent_bookmarks {
            urls.push(bookmark.base_url.clone());
        }
    }
    let quick_url = ctx.widgets.server_url_entry.text().to_string();
    if !quick_url.trim().is_empty() {
        urls.push(quick_url);
    }
    urls
}

fn spawn_server_probe_targets(ctx: &Rc<UiContext>, urls: Vec<String>) {
    if urls.is_empty() {
        return;
    }
    let (targets, transport) = match ctx.session.lock() {
        Ok(mut guard) => {
            let now_ms = now_epoch_ms().max(0) as u64;
            let targets = guard.prepare_server_probe_targets(urls, now_ms);
            let transport = guard.probe_transport();
            (targets, transport)
        }
        Err(_) => return,
    };
    if targets.is_empty() {
        return;
    }
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    let _ = std::thread::Builder::new()
        .name("mumbo-status-probe".to_string())
        .spawn(move || {
            for chunk in targets.chunks(4) {
                std::thread::scope(|scope| {
                    for (canonical_url, generation) in chunk {
                        let url = canonical_url.clone();
                        let gen = *generation;
                        let session_c = Arc::clone(&session);
                        let tx_c = tx.clone();
                        let transport_c = Arc::clone(&transport);
                        scope.spawn(move || {
                            let res = probe_server_url_with_transport(&url, transport_c);
                            let maybe_snap = match session_c.lock() {
                                Ok(mut guard) => {
                                    let now_ms = now_epoch_ms().max(0) as u64;
                                    if guard.apply_server_probe_result_with_retry_info(
                                        &url, gen, res, now_ms,
                                    ) {
                                        Some(guard.snapshot())
                                    } else {
                                        None
                                    }
                                }
                                Err(_) => None,
                            };
                            if let Some(snapshot) = maybe_snap {
                                let _ = tx_c.send(UiUpdate {
                                    snapshot,
                                    toast: None,
                                });
                            }
                        });
                    }
                });
            }
        });
}

fn schedule_welcome_health_tick(ctx: &Rc<UiContext>, loop_gen: u64) {
    if ctx.welcome_health_timer.borrow().is_some()
        || ctx.welcome_health_in_flight.get()
        || ctx.welcome_health_loop_gen.get() != loop_gen
        || !should_run_welcome_probes(ctx)
    {
        return;
    }
    let ctx_weak = Rc::downgrade(ctx);
    let src_id = glib::timeout_add_local_once(
        Duration::from_secs(SERVER_HEALTH_POLL_INTERVAL_SECS),
        move || {
            let Some(ctx) = ctx_weak.upgrade() else {
                return;
            };
            let _ = ctx.welcome_health_timer.borrow_mut().take();
            if ctx.welcome_health_loop_gen.get() != loop_gen || !should_run_welcome_probes(&ctx) {
                return;
            }
            start_welcome_health_probe_cycle(&ctx, loop_gen);
        },
    );
    *ctx.welcome_health_timer.borrow_mut() = Some(src_id);
}

fn start_welcome_health_probe_cycle(ctx: &Rc<UiContext>, loop_gen: u64) {
    let urls = collect_welcome_probe_urls(ctx);
    if urls.is_empty() {
        schedule_welcome_health_tick(ctx, loop_gen);
        return;
    }
    let prepared = ctx.session.lock().ok().map(|mut guard| {
        let targets = guard.prepare_health_probe_targets(urls);
        let transport = guard.probe_transport();
        (targets, transport)
    });
    let Some((targets, transport)) = prepared else {
        return;
    };
    if targets.is_empty() {
        schedule_welcome_health_tick(ctx, loop_gen);
        return;
    }

    ctx.welcome_health_in_flight.set(true);
    let session = Arc::clone(&ctx.session);
    let ctx_weak = Rc::downgrade(ctx);
    spawn_to_main(
        move || {
            let mut results = Vec::with_capacity(targets.len());
            for chunk in targets.chunks(4) {
                std::thread::scope(|scope| {
                    let mut handles = Vec::with_capacity(chunk.len());
                    for (canonical_url, generation) in chunk {
                        let url = canonical_url.clone();
                        let gen = *generation;
                        let transport_c = Arc::clone(&transport);
                        handles.push(scope.spawn(move || {
                            let res = probe_health_url_with_transport(&url, transport_c);
                            (url, gen, res)
                        }));
                    }
                    for handle in handles {
                        if let Ok(item) = handle.join() {
                            results.push(item);
                        }
                    }
                });
            }
            let mut updates = Vec::new();
            let mut recovery_urls = Vec::new();
            let _ = session.lock().map(|mut guard| {
                let now_ms = now_epoch_ms().max(0) as u64;
                for (url, gen, res) in results {
                    let outcome = guard.apply_health_probe_result(&url, gen, res, now_ms);
                    if outcome.applied {
                        let probe_opt = guard.server_probe(&url).cloned();
                        let fallback_ping = guard.last_ping_ms(&url);
                        updates.push((url.clone(), probe_opt, fallback_ping));
                        if outcome.should_refresh_status {
                            recovery_urls.push(url);
                        }
                    }
                }
            });
            (updates, recovery_urls)
        },
        move |(updates, recovery_urls)| {
            let Some(ctx) = ctx_weak.upgrade() else {
                return;
            };
            if ctx.welcome_health_loop_gen.get() != loop_gen {
                return;
            }
            ctx.welcome_health_in_flight.set(false);
            if !updates.is_empty() {
                {
                    let mut snap = ctx.latest_snapshot.borrow_mut();
                    for (url, probe_opt, fallback_ping) in &updates {
                        if let Some(probe) = probe_opt {
                            snap.server_probes.insert(url.clone(), probe.clone());
                        }
                        if let Some(ms) = fallback_ping {
                            snap.last_ping_ms.insert(url.clone(), *ms);
                        }
                    }
                }
                apply_welcome_health_leaves(&ctx, &updates);
            }
            if !recovery_urls.is_empty() && should_run_welcome_probes(&ctx) {
                spawn_server_probe_targets(&ctx, recovery_urls);
            }
            if ctx.welcome_health_loop_gen.get() == loop_gen && should_run_welcome_probes(&ctx) {
                schedule_welcome_health_tick(&ctx, loop_gen);
            }
        },
    );
}

fn apply_welcome_health_leaves(
    ctx: &Rc<UiContext>,
    updates: &[(String, Option<ServerProbeSnapshot>, Option<u64>)],
) {
    if updates.is_empty() {
        return;
    }
    let now_ms = now_epoch_ms().max(0) as u64;
    let quick_key = normalize_probe_url(ctx.widgets.server_url_entry.text().as_str()).ok();
    let (bookmark_handles, recent_handles, quick_handle) = {
        let clusters = ctx.welcome_status_clusters.borrow();
        (
            clusters.bookmarks.clone(),
            clusters.recents.clone(),
            clusters.quick_connect.clone(),
        )
    };
    for (canonical_url, probe_opt, fallback_ping) in updates {
        for (key, handle) in &bookmark_handles {
            if key == canonical_url {
                handle.update(probe_opt.as_ref(), *fallback_ping, "Offline", now_ms);
            }
        }
        for (key, handle) in &recent_handles {
            if key == canonical_url {
                handle.update(probe_opt.as_ref(), *fallback_ping, "Offline", now_ms);
            }
        }
        if quick_key.as_deref() == Some(canonical_url.as_str()) {
            quick_handle.update(probe_opt.as_ref(), None, "Unreachable", now_ms);
        }
    }
}

fn sync_welcome_probe_lifecycle(ctx: &Rc<UiContext>) {
    if !should_run_welcome_probes(ctx) {
        cancel_welcome_probe_timers(ctx);
        return;
    }
    let mut started_status_loop = false;
    if ctx.server_probe_timer.borrow().is_none() {
        let ctx_weak = Rc::downgrade(ctx);
        let src_id = glib::timeout_add_local(
            Duration::from_secs(SERVER_PROBE_REFRESH_INTERVAL_SECS),
            move || {
                let Some(ctx) = ctx_weak.upgrade() else {
                    return glib::ControlFlow::Break;
                };
                if !should_run_welcome_probes(&ctx) {
                    let _ = ctx.server_probe_timer.borrow_mut().take();
                    return glib::ControlFlow::Break;
                }
                let urls = collect_welcome_probe_urls(&ctx);
                spawn_server_probe_targets(&ctx, urls);
                glib::ControlFlow::Continue
            },
        );
        *ctx.server_probe_timer.borrow_mut() = Some(src_id);
        started_status_loop = true;
    }
    let loop_gen = ctx.welcome_health_loop_gen.get();
    schedule_welcome_health_tick(ctx, loop_gen);
    if started_status_loop {
        let urls = collect_welcome_probe_urls(ctx);
        spawn_server_probe_targets(ctx, urls);
    }
}

fn lookup_server_probe<'a>(
    snapshot: &'a SessionSnapshot,
    raw_url: &str,
) -> Option<&'a ServerProbeSnapshot> {
    let canonical = normalize_probe_url(raw_url).ok()?;
    snapshot.server_probes.get(&canonical)
}

fn lookup_fallback_ping_ms(snapshot: &SessionSnapshot, raw_url: &str) -> Option<u64> {
    snapshot.last_ping_ms.get(raw_url).copied().or_else(|| {
        normalize_probe_url(raw_url)
            .ok()
            .and_then(|norm| snapshot.last_ping_ms.get(&norm).copied())
    })
}

fn sync_quick_connect_status(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let raw_url = ctx.widgets.server_url_entry.text();
    let probe = lookup_server_probe(snapshot, raw_url.as_str());
    let now_ms = now_epoch_ms().max(0) as u64;
    let quick_handle = ctx.welcome_status_clusters.borrow().quick_connect.clone();
    quick_handle.update(probe, None, "Unreachable", now_ms);
}

fn rebuild_favourites(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let now_ms = now_epoch_ms().max(0) as u64;
    let mut bookmark_handles = Vec::with_capacity(snapshot.bookmarks.len());
    while let Some(child) = ctx.widgets.favourites_box.first_child() {
        ctx.widgets.favourites_box.remove(&child);
    }
    for bookmark in &snapshot.bookmarks {
        let key =
            normalize_probe_url(&bookmark.base_url).unwrap_or_else(|_| bookmark.base_url.clone());
        let (row, handles) = build_bookmark_row(
            ctx,
            bookmark,
            lookup_server_probe(snapshot, &bookmark.base_url),
            lookup_fallback_ping_ms(snapshot, &bookmark.base_url),
            true,
            now_ms,
        );
        bookmark_handles.push((key, handles));
        ctx.widgets.favourites_box.append(&row);
    }

    let mut recent_handles = Vec::with_capacity(snapshot.recent_bookmarks.len());
    while let Some(child) = ctx.widgets.recent_box.first_child() {
        ctx.widgets.recent_box.remove(&child);
    }
    ctx.widgets
        .recent_heading
        .set_visible(!snapshot.recent_bookmarks.is_empty());
    for bookmark in &snapshot.recent_bookmarks {
        let key =
            normalize_probe_url(&bookmark.base_url).unwrap_or_else(|_| bookmark.base_url.clone());
        let (row, handles) = build_bookmark_row(
            ctx,
            bookmark,
            lookup_server_probe(snapshot, &bookmark.base_url),
            lookup_fallback_ping_ms(snapshot, &bookmark.base_url),
            false,
            now_ms,
        );
        recent_handles.push((key, handles));
        ctx.widgets.recent_box.append(&row);
    }

    {
        let mut clusters = ctx.welcome_status_clusters.borrow_mut();
        clusters.bookmarks = bookmark_handles;
        clusters.recents = recent_handles;
    }
}

fn sync_keyring_notice_banner(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    match snapshot.credential_store_fallback_notice.as_deref() {
        Some(notice) if !notice.trim().is_empty() => {
            ctx.widgets.keyring_notice_label.set_text(notice);
            ctx.widgets.keyring_notice_banner.set_visible(true);
        }
        _ => {
            ctx.widgets.keyring_notice_banner.set_visible(false);
        }
    }
}

fn rebuild_saved_identities(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    while let Some(child) = ctx.widgets.saved_identities_box.first_child() {
        ctx.widgets.saved_identities_box.remove(&child);
    }
    let mut entries: Vec<_> = snapshot
        .hydrated_identities
        .iter()
        .filter(|(_, s)| !s.is_guest)
        .collect();
    entries.sort_by_key(|(a, _)| *a);
    let has_entries = !entries.is_empty();
    ctx.widgets
        .saved_identities_heading
        .set_visible(has_entries);
    ctx.widgets.saved_identities_box.set_visible(has_entries);
    for (canonical_url, summary) in entries {
        let card = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        card.add_css_class("mumbo-saved-identity-card");

        let icon =
            gtk::Image::from_icon_name(if snapshot.hydrated_locked_urls.contains(canonical_url) {
                "dialog-password-symbolic"
            } else {
                "security-high-symbolic"
            });
        icon.set_pixel_size(14);
        icon.set_valign(gtk::Align::Center);
        card.append(&icon);

        let col = gtk::Box::new(gtk::Orientation::Vertical, 1);
        col.set_hexpand(true);
        let title = gtk::Label::new(Some(summary.preferred_display_label()));
        title.add_css_class("heading");
        title.set_xalign(0.0);
        title.set_ellipsize(gtk::pango::EllipsizeMode::End);
        let sub_text = match summary.preferred_handle() {
            Some(handle) => format!("@{handle} · {canonical_url}"),
            None => canonical_url.clone(),
        };
        let sub = gtk::Label::new(Some(&sub_text));
        sub.add_css_class("caption");
        sub.add_css_class("dim-label");
        sub.set_xalign(0.0);
        sub.set_ellipsize(gtk::pango::EllipsizeMode::End);
        col.append(&title);
        col.append(&sub);
        card.append(&col);

        let sign_out_btn = gtk::Button::with_label("Sign Out");
        sign_out_btn.add_css_class("flat");
        sign_out_btn.add_css_class("destructive-action");
        sign_out_btn.set_valign(gtk::Align::Center);
        sign_out_btn.update_property(&[gtk::accessible::Property::Label(
            "Log out and clear credentials",
        )]);
        let ctx_so = Rc::clone(ctx);
        let url_so = canonical_url.clone();
        sign_out_btn.connect_clicked(move |_| {
            confirm_saved_sign_out_dialog(&ctx_so, url_so.clone());
        });
        card.append(&sign_out_btn);
        ctx.widgets.saved_identities_box.append(&card);
    }
}

fn present_bookmark_editor_dialog(ctx: &Rc<UiContext>, bookmark: ServerBookmark) {
    if let Some(existing) = ctx
        .bookmark_editor_window
        .borrow()
        .as_ref()
        .and_then(|w| w.upgrade())
    {
        existing.present();
        return;
    }
    let snapshot = ctx.latest_snapshot.borrow().clone();
    let win = adw::Window::builder()
        .transient_for(&ctx.widgets.window)
        .modal(true)
        .default_width(420)
        .resizable(false)
        .title("Edit Server Bookmark")
        .build();
    win.add_css_class("mumbo-glass-dialog");
    sync_appearance_class(&win, snapshot.audio_settings.appearance);
    *ctx.bookmark_editor_window.borrow_mut() = Some(win.downgrade());

    let header = adw::HeaderBar::new();
    header.set_show_end_title_buttons(false);
    let cancel_btn = gtk::Button::with_label("Cancel");
    let save_btn = gtk::Button::with_label("Save");
    save_btn.add_css_class("suggested-action");
    header.pack_start(&cancel_btn);
    header.pack_end(&save_btn);

    let body = gtk::Box::new(gtk::Orientation::Vertical, 10);
    body.set_margin_start(18);
    body.set_margin_end(18);
    body.set_margin_top(14);
    body.set_margin_bottom(18);

    let name_entry = gtk::Entry::new();
    name_entry.set_placeholder_text(Some("Server label"));
    name_entry.set_text(&bookmark.name);
    let url_entry = gtk::Entry::new();
    url_entry.set_placeholder_text(Some("https://voice.example.com"));
    url_entry.set_text(&bookmark.base_url);

    let mode_bar = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    mode_bar.add_css_class("linked");
    mode_bar.set_homogeneous(true);
    mode_bar.update_property(&[gtk::accessible::Property::Label("Connection Mode")]);
    let guest_btn = gtk::ToggleButton::with_label("Guest");
    let account_btn = gtk::ToggleButton::with_label("Account");
    account_btn.set_group(Some(&guest_btn));
    if bookmark.auth_mode == BookmarkAuthMode::Account {
        account_btn.set_active(true);
    } else {
        guest_btn.set_active(true);
    }
    mode_bar.append(&guest_btn);
    mode_bar.append(&account_btn);

    let guest_identity_entry = gtk::Entry::new();
    guest_identity_entry.set_placeholder_text(Some("Guest identity"));
    guest_identity_entry.set_text(&bookmark.identity);

    let username_entry = gtk::Entry::new();
    username_entry.set_placeholder_text(Some("Username"));
    username_entry.set_text(bookmark.saved_username.as_deref().unwrap_or(
        if bookmark.auth_mode == BookmarkAuthMode::Account {
            bookmark.identity.as_str()
        } else {
            ""
        },
    ));

    let has_saved_pw = bookmark.effective_username().is_some_and(|u| {
        normalize_server_url(&bookmark.base_url)
            .ok()
            .is_some_and(|c| {
                snapshot.remembered_password_urls.contains(&c)
                    && snapshot
                        .account_password_owners
                        .get(&c)
                        .is_some_and(|o| normalized_username(o) == u)
            })
    });
    let password_entry = gtk::PasswordEntry::new();
    password_entry.set_show_peek_icon(true);
    password_entry.set_placeholder_text(Some(if has_saved_pw {
        "Password (saved in keyring)"
    } else {
        "Password"
    }));
    password_entry.update_property(&[gtk::accessible::Property::Label("Password")]);

    let display_entry = gtk::Entry::new();
    display_entry.set_placeholder_text(Some("Display Name (Optional)"));
    if !bookmark.display_name.starts_with("usr_") {
        display_entry.set_text(&bookmark.display_name);
    }

    let remember_check = gtk::CheckButton::with_label("Remember account & password");
    remember_check.set_active(bookmark.remember_password);
    let hint = gtk::Label::new(Some(
        "Passwords are stored only in the system keyring when enabled and are never included in bookmarks or exports.",
    ));
    hint.add_css_class("mumbo-auth-hint");
    hint.set_wrap(true);
    hint.set_xalign(0.0);

    let guest_w = guest_identity_entry.downgrade();
    let user_w = username_entry.downgrade();
    let pw_w = password_entry.downgrade();
    let disp_w = display_entry.downgrade();
    let rem_w = remember_check.downgrade();
    let sync_mode: Rc<dyn Fn(bool)> = Rc::new(move |is_acc| {
        if let Some(w) = guest_w.upgrade() {
            w.set_visible(!is_acc);
        }
        if let Some(w) = user_w.upgrade() {
            w.set_visible(is_acc);
        }
        if let Some(w) = pw_w.upgrade() {
            w.set_text("");
            w.set_visible(is_acc);
        }
        if let Some(w) = disp_w.upgrade() {
            w.set_visible(is_acc);
        }
        if let Some(w) = rem_w.upgrade() {
            w.set_visible(is_acc);
        }
    });
    sync_mode(bookmark.auth_mode == BookmarkAuthMode::Account);
    let sync_g = Rc::clone(&sync_mode);
    guest_btn.connect_toggled(move |b| {
        if b.is_active() {
            sync_g(false);
        }
    });
    let sync_a = Rc::clone(&sync_mode);
    account_btn.connect_toggled(move |b| {
        if b.is_active() {
            sync_a(true);
        }
    });

    // Apply password deletion strictly on Save (never on toggle) so Cancel
    // never destroys an already-remembered keyring password.
    let remember_explicitly_unchecked = Rc::new(Cell::new(false));
    {
        let initial_remember = bookmark.remember_password;
        let unchecked_flag = Rc::clone(&remember_explicitly_unchecked);
        remember_check.connect_toggled(move |chk| {
            if initial_remember && !chk.is_active() {
                unchecked_flag.set(true);
            } else if chk.is_active() {
                unchecked_flag.set(false);
            }
        });
    }

    let pw_cancel = password_entry.downgrade();
    let win_cancel = win.downgrade();
    cancel_btn.connect_clicked(move |_| {
        if let Some(p) = pw_cancel.upgrade() {
            p.set_text("");
        }
        if let Some(w) = win_cancel.upgrade() {
            w.close();
        }
    });

    let ctx_save = Rc::downgrade(ctx);
    let win_save = win.downgrade();
    let bm_id_save = bookmark.id.clone();
    let name_save = name_entry.downgrade();
    let url_save = url_entry.downgrade();
    let acc_save = account_btn.downgrade();
    let guest_save = guest_identity_entry.downgrade();
    let user_save = username_entry.downgrade();
    let pw_save = password_entry.downgrade();
    let disp_save = display_entry.downgrade();
    let rem_save = remember_check.downgrade();
    let rem_unchecked_save = Rc::clone(&remember_explicitly_unchecked);
    save_btn.connect_clicked(move |_| {
        let Some(ctx) = ctx_save.upgrade() else {
            return;
        };
        let base_url = url_save
            .upgrade()
            .map(|e| e.text().trim().to_string())
            .unwrap_or_default();
        if base_url.is_empty() {
            return;
        }
        let label = name_save
            .upgrade()
            .map(|e| e.text().trim().to_string())
            .unwrap_or_default();
        let name = if label.is_empty() {
            base_url.clone()
        } else {
            label
        };
        let is_account = acc_save.upgrade().is_some_and(|b| b.is_active());
        let pw = pw_save
            .upgrade()
            .map(|e| {
                let text = e.text().to_string();
                e.set_text("");
                text
            })
            .unwrap_or_default();
        let updated = if is_account {
            let username = user_save
                .upgrade()
                .map(|e| normalized_username(&e.text()))
                .unwrap_or_default();
            if username.is_empty() {
                return;
            }
            let disp_raw = disp_save
                .upgrade()
                .map(|e| e.text().trim().to_string())
                .unwrap_or_default();
            let display_name = if disp_raw.is_empty() || disp_raw.starts_with("usr_") {
                username.clone()
            } else {
                disp_raw
            };
            let remember = rem_save.upgrade().is_some_and(|c| c.is_active());
            ServerBookmark {
                id: bm_id_save.clone(),
                name,
                base_url,
                identity: username.clone(),
                display_name,
                auth_mode: BookmarkAuthMode::Account,
                saved_username: Some(username),
                remember_password: remember,
            }
        } else {
            let id_raw = guest_save
                .upgrade()
                .map(|e| e.text().trim().to_string())
                .unwrap_or_default();
            let guest_id = if id_raw.is_empty() {
                "linux-user".to_string()
            } else {
                id_raw
            };
            ServerBookmark {
                id: bm_id_save.clone(),
                name,
                base_url,
                identity: guest_id.clone(),
                display_name: guest_id,
                auth_mode: BookmarkAuthMode::Guest,
                saved_username: None,
                remember_password: false,
            }
        };
        let mut pw_warn: Option<String> = None;
        let explicitly_unchecked = rem_unchecked_save.get();
        if let Ok(mut guard) = ctx.session.lock() {
            let url_pw = updated.base_url.clone();
            let user_pw = updated.effective_username();
            let rem_pw = updated.remember_password;
            guard.add_or_update_bookmark(updated);
            if let Some(u) = user_pw {
                if rem_pw && !pw.is_empty() {
                    if let Err(err) = guard.save_remembered_account_password(&url_pw, &u, &pw) {
                        pw_warn = Some(credential_save_failure_notice(&err));
                    }
                } else if !rem_pw && explicitly_unchecked {
                    let _ = guard.delete_account_password_if_unreferenced(&url_pw, Some(&u), None);
                }
            }
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx, snap);
            if let Some(msg) = pw_warn {
                ctx.widgets.toast_banner.show(&msg, ToastSeverity::Warning);
            }
        };
        if let Some(w) = win_save.upgrade() {
            w.close();
        }
    });

    let pw_close = password_entry.downgrade();
    let ctx_close = Rc::downgrade(ctx);
    win.connect_close_request(move |_| {
        if let Some(p) = pw_close.upgrade() {
            p.set_text("");
        }
        if let Some(ctx) = ctx_close.upgrade() {
            ctx.bookmark_editor_window.borrow_mut().take();
        }
        glib::Propagation::Proceed
    });

    body.append(&name_entry);
    body.append(&url_entry);
    body.append(&mode_bar);
    body.append(&guest_identity_entry);
    body.append(&username_entry);
    body.append(&password_entry);
    body.append(&display_entry);
    body.append(&remember_check);
    body.append(&hint);
    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&body));
    win.set_content(Some(&toolbar));
    win.present();
}

fn present_account_password_prompt_dialog(ctx: &Rc<UiContext>, bookmark: ServerBookmark) {
    if let Some(existing) = ctx
        .account_pw_prompt_window
        .borrow()
        .as_ref()
        .and_then(|w| w.upgrade())
    {
        existing.present();
        return;
    }
    let snapshot = ctx.latest_snapshot.borrow().clone();
    let win = adw::Window::builder()
        .transient_for(&ctx.widgets.window)
        .modal(true)
        .default_width(380)
        .resizable(false)
        .title("Sign In")
        .build();
    win.add_css_class("mumbo-glass-dialog");
    sync_appearance_class(&win, snapshot.audio_settings.appearance);
    *ctx.account_pw_prompt_window.borrow_mut() = Some(win.downgrade());

    let body = gtk::Box::new(gtk::Orientation::Vertical, 12);
    body.set_margin_start(20);
    body.set_margin_end(20);
    body.set_margin_top(20);
    body.set_margin_bottom(20);

    let title = gtk::Label::new(Some("Enter your password to sign in to this account."));
    title.add_css_class("title-4");
    title.set_wrap(true);
    title.set_xalign(0.0);

    let user_lbl = gtk::Label::new(Some(&bookmark.display_subtitle_identity()));
    user_lbl.add_css_class("dim-label");
    user_lbl.set_xalign(0.0);

    let pw_entry = gtk::PasswordEntry::new();
    pw_entry.set_show_peek_icon(true);
    pw_entry.set_placeholder_text(Some("Password"));
    pw_entry.update_property(&[gtk::accessible::Property::Label("Password")]);

    let rem_check = gtk::CheckButton::with_label("Remember account & password");
    rem_check.set_active(bookmark.remember_password);

    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    actions.set_halign(gtk::Align::End);
    let cancel_btn = gtk::Button::with_label("Cancel");
    let connect_btn = gtk::Button::with_label("Sign In & Connect");
    connect_btn.add_css_class("suggested-action");

    let pw_cancel = pw_entry.downgrade();
    let win_cancel = win.downgrade();
    cancel_btn.connect_clicked(move |_| {
        if let Some(p) = pw_cancel.upgrade() {
            p.set_text("");
        }
        if let Some(w) = win_cancel.upgrade() {
            w.close();
        }
    });

    let ctx_go = Rc::downgrade(ctx);
    let win_go = win.downgrade();
    let pw_go = pw_entry.downgrade();
    let rem_go = rem_check.downgrade();
    let bm_go = bookmark.clone();
    let submit: Rc<dyn Fn()> = Rc::new(move || {
        let Some(ctx) = ctx_go.upgrade() else {
            return;
        };
        let pw = pw_go
            .upgrade()
            .map(|e| {
                let text = e.text().to_string();
                e.set_text("");
                text
            })
            .unwrap_or_default();
        if pw.is_empty() {
            return;
        }
        let rem = rem_go.upgrade().is_some_and(|c| c.is_active());
        if let Some(w) = win_go.upgrade() {
            w.close();
        }
        initiate_connect_with_auth(&ctx, bm_go.clone(), Some(pw), Some(rem));
    });
    let submit_btn_cb = Rc::clone(&submit);
    connect_btn.connect_clicked(move |_| submit_btn_cb());
    let submit_key_cb = Rc::clone(&submit);
    pw_entry.connect_activate(move |_| submit_key_cb());

    let pw_close = pw_entry.downgrade();
    let ctx_close = Rc::downgrade(ctx);
    win.connect_close_request(move |_| {
        if let Some(p) = pw_close.upgrade() {
            p.set_text("");
        }
        if let Some(ctx) = ctx_close.upgrade() {
            ctx.account_pw_prompt_window.borrow_mut().take();
        }
        glib::Propagation::Proceed
    });

    actions.append(&cancel_btn);
    actions.append(&connect_btn);
    body.append(&title);
    body.append(&user_lbl);
    body.append(&pw_entry);
    body.append(&rem_check);
    body.append(&actions);
    win.set_content(Some(&body));
    win.present();
}

fn build_bookmark_row(
    ctx: &Rc<UiContext>,
    bookmark: &ServerBookmark,
    probe: Option<&ServerProbeSnapshot>,
    fallback_ping_ms: Option<u64>,
    removable: bool,
    now_ms: u64,
) -> (gtk::Box, ServerStatusClusterHandles) {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    row.add_css_class("mumbo-fav-row");

    let text_col = gtk::Box::new(gtk::Orientation::Vertical, 2);
    text_col.set_hexpand(true);
    let title = gtk::Label::new(Some(&bookmark.name));
    title.add_css_class("mumbo-fav-title");
    title.set_xalign(0.0);
    let sub = gtk::Label::new(Some(&format!(
        "{} · {}",
        bookmark.base_url,
        bookmark.display_subtitle_identity()
    )));
    sub.add_css_class("mumbo-fav-sub");
    sub.set_xalign(0.0);
    sub.set_ellipsize(gtk::pango::EllipsizeMode::End);
    text_col.append(&title);
    text_col.append(&sub);
    row.append(&text_col);

    let status_cluster = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    status_cluster.set_valign(gtk::Align::Center);
    let status_handles = ServerStatusClusterHandles::new(&status_cluster);
    status_handles.update(probe, fallback_ping_ms, "Offline", now_ms);
    row.append(&status_cluster);

    let join_btn = gtk::Button::from_icon_name("go-next-symbolic");
    join_btn.add_css_class("flat");
    join_btn.set_tooltip_text(Some("Connect"));
    let ctx_j = Rc::clone(ctx);
    let bm_j = bookmark.clone();
    join_btn.connect_clicked(move |_| {
        initiate_connect(&ctx_j, bm_j.clone());
    });
    row.append(&join_btn);

    if removable {
        let edit_btn = gtk::Button::from_icon_name("document-edit-symbolic");
        edit_btn.add_css_class("flat");
        edit_btn.set_tooltip_text(Some("Edit bookmark"));
        let ctx_e = Rc::clone(ctx);
        let bm_e = bookmark.clone();
        edit_btn.connect_clicked(move |_| {
            present_bookmark_editor_dialog(&ctx_e, bm_e.clone());
        });
        row.append(&edit_btn);

        let del_btn = gtk::Button::from_icon_name("edit-delete-symbolic");
        del_btn.add_css_class("flat");
        del_btn.set_tooltip_text(Some("Remove favourite"));
        let ctx_d = Rc::clone(ctx);
        let id_d = bookmark.id.clone();
        del_btn.connect_clicked(move |_| {
            if let Ok(mut state) = ctx_d.session.lock() {
                state.remove_bookmark(&id_d);
                let snap = state.snapshot();
                drop(state);
                apply_snapshot(&ctx_d, snap);
            }
        });
        row.append(&del_btn);
    }

    (row, status_handles)
}

fn set_css_class_if_changed<W: WidgetExt>(widget: &W, class: &str, want: bool) {
    if widget.has_css_class(class) != want {
        if want {
            widget.add_css_class(class);
        } else {
            widget.remove_css_class(class);
        }
    }
}

fn set_visible_if_changed<W: WidgetExt>(widget: &W, want: bool) {
    if widget.is_visible() != want {
        widget.set_visible(want);
    }
}

fn cancel_switch_progress_timer(ctx: &Rc<UiContext>) {
    ctx.switch_ticker_generation.set(None);
    if let Some(src_id) = ctx.switch_progress_timer.borrow_mut().take() {
        src_id.remove();
    }
}

/// Patches only the target channel row's switching indicator accessibility value
/// without rebuilding the channel tree or touching sibling badges/labels.
fn patch_channel_tree_switch_pct_leaf(
    ctx: &Rc<UiContext>,
    target_channel_id: Option<&str>,
    pct: u32,
) {
    let Some(ch_id) = target_channel_id else {
        return;
    };
    let mut cache_opt = ctx.channel_tree_cache.borrow_mut();
    let Some(cache) = cache_opt.as_mut() else {
        return;
    };
    let mut changed = false;
    for (ch_s, ch_l, _) in &mut cache.key.channels {
        if ch_s.channel_id == ch_id {
            if ch_s.is_switching && ch_l.switch_progress_pct != pct {
                ch_l.switch_progress_pct = pct;
                changed = true;
            }
            break;
        }
    }
    if !changed {
        return;
    }
    if let Some(handles) = cache.channels.get(ch_id) {
        if let Some(ref sw) = handles.switch_indicator {
            sw.update_property(&[
                gtk::accessible::Property::Label("Switching channel"),
                gtk::accessible::Property::Description(&format!("{pct} percent")),
            ]);
        }
    }
}

/// Steps the switch progress bar on coarse `SWITCH_PROGRESS_STEP_MS` milestones
/// (zero display-rate `add_tick_callback` polling or ATK storms).
///
/// When Reduce Motion is active (`!animations_enabled()`), snaps directly to
/// the current phase milestone without installing a repeating timer.
fn start_switch_progress_ticker(ctx: &Rc<UiContext>, generation: u64, initial: f32) {
    let already_same_gen = ctx.switch_ticker_generation.get() == Some(generation);
    let anim_on = animations_enabled();
    if already_same_gen {
        if !anim_on {
            if let Some(src_id) = ctx.switch_progress_timer.borrow_mut().take() {
                src_id.remove();
            }
            return;
        }
        if ctx.switch_progress_timer.borrow().is_some() {
            return;
        }
    }
    cancel_switch_progress_timer(ctx);
    ctx.switch_ticker_generation.set(Some(generation));

    let current = ctx.switch_stage.stage(generation);
    let init_fraction = f64::from(initial.max(current.progress(0)).clamp(0.0, 1.0));
    let init_pct = u32::from(quantized_switch_progress_pct(init_fraction as f32));
    let init_phase = if current == SwitchStage::ConnectingMedia {
        "Connecting…"
    } else {
        "Preparing…"
    };
    show_switch_progress_leaf(ctx, Some(generation), init_phase, init_fraction, init_pct);
    if !anim_on {
        return;
    }

    let stage = Cell::new(current);
    let stage_since = Cell::new(Instant::now());
    let plateau_ms =
        SWITCH_PROGRESS_STEP_MS.saturating_mul(SWITCH_PROGRESS_CONNECT_STEPS.len() as u64);
    let ctx_weak = Rc::downgrade(ctx);
    let src_id =
        glib::timeout_add_local(Duration::from_millis(SWITCH_PROGRESS_STEP_MS), move || {
            let Some(ctx_tick) = ctx_weak.upgrade() else {
                return glib::ControlFlow::Break;
            };
            if ctx_tick.switch_ticker_generation.get() != Some(generation) || !animations_enabled()
            {
                let _ = ctx_tick.switch_progress_timer.borrow_mut().take();
                return glib::ControlFlow::Break;
            }
            let now_stage = ctx_tick.switch_stage.stage(generation);
            if stage.replace(now_stage) != now_stage {
                stage_since.set(Instant::now());
            }
            let elapsed_ms = stage_since.get().elapsed().as_millis() as u64;
            let target = now_stage.progress(elapsed_ms);
            let target_pct = u32::from(quantized_switch_progress_pct(target));
            let (phase_snap, target_channel_id) = {
                let snap = ctx_tick.latest_snapshot.borrow();
                (
                    snap.switch_status.phase,
                    snap.switch_status.target_channel_id.clone(),
                )
            };
            let phase_text = if phase_snap == ChannelSwitchPhase::Finalizing {
                "Finalizing…"
            } else if now_stage == SwitchStage::ConnectingMedia {
                "Connecting…"
            } else {
                "Preparing…"
            };
            if show_switch_progress_leaf(
                &ctx_tick,
                Some(generation),
                phase_text,
                f64::from(target),
                target_pct,
            ) {
                patch_channel_tree_switch_pct_leaf(
                    &ctx_tick,
                    target_channel_id.as_deref(),
                    target_pct,
                );
            }
            if now_stage == SwitchStage::ConnectingMedia && elapsed_ms >= plateau_ms {
                let _ = ctx_tick.switch_progress_timer.borrow_mut().take();
                return glib::ControlFlow::Break;
            }
            glib::ControlFlow::Continue
        });
    *ctx.switch_progress_timer.borrow_mut() = Some(src_id);
}

/// Applies leaf-only progress/phase updates to the switch bar and status pill,
/// skipping every GTK/ATK write whose value has not changed. Returns `true`
/// when the integer percent milestone changed.
fn show_switch_progress_leaf(
    ctx: &Rc<UiContext>,
    generation: Option<u64>,
    phase_text: &str,
    fraction: f64,
    pct: u32,
) -> bool {
    let clamped_fraction = fraction.clamp(0.0, 1.0);
    let clamped_pct = pct.min(100);
    let (write_progress, write_phase, write_a11y) = {
        let mut cache = ctx.switch_leaf_cache.borrow_mut();
        if generation.is_some() && cache.generation != generation {
            cache.generation = generation;
            cache.pct = None;
            cache.fraction = 0.0;
            cache.phase_text = None;
            cache.pill_a11y = None;
        }
        // Never move backwards within the same active switch generation.
        let prev_pct = cache.pct;
        let effective_pct = prev_pct.map_or(clamped_pct, |p| p.max(clamped_pct));
        let effective_fraction = clamped_fraction.max(cache.fraction);
        let pct_changed = prev_pct != Some(effective_pct);
        if pct_changed {
            cache.pct = Some(effective_pct);
            cache.fraction = effective_fraction;
        }
        let phase_changed = cache.phase_text.as_deref() != Some(phase_text);
        if phase_changed {
            cache.phase_text = Some(phase_text.to_string());
        }
        let next_a11y = cache
            .label_text
            .as_deref()
            .map(|name| format!("{phase_text} to {name} ({effective_pct}%)"));
        let a11y_to_write = match next_a11y {
            Some(a11y) if cache.pill_a11y.as_deref() != Some(a11y.as_str()) => {
                cache.pill_a11y = Some(a11y.clone());
                Some(a11y)
            }
            _ => None,
        };
        (
            pct_changed.then_some((effective_fraction, effective_pct)),
            phase_changed.then_some(phase_text),
            a11y_to_write,
        )
    };

    let w = &ctx.widgets;
    if let Some((next_fraction, next_pct)) = write_progress {
        w.switch_progress_bar.set_fraction(next_fraction);
        w.switch_progress_bar.update_property(&[
            gtk::accessible::Property::Label("Channel switch progress"),
            gtk::accessible::Property::Description(&format!("{next_pct} percent")),
        ]);
        w.switch_status_pct_label.set_text(&format!("{next_pct}%"));
    }
    if let Some(next_phase) = write_phase {
        w.switch_status_phase_label.set_text(next_phase);
    }
    if let Some(a11y) = write_a11y {
        w.switch_status_pill
            .update_property(&[gtk::accessible::Property::Label(&a11y)]);
    }
    write_progress.is_some()
}

/// Leaf-only handler for [`VoicePollDelta::SwitchProgressOnly`].
/// Never calls `schedule_coalesced_snapshot`, `apply_snapshot`,
/// `rebuild_channel_tree`, `rebuild_dm_inbox_section`, or `sync_mixer_widgets`.
fn sync_switch_progress_leaf(ctx: &Rc<UiContext>, status: &crate::voice::ChannelSwitchStatus) {
    let phase_text = match status.phase {
        ChannelSwitchPhase::RequestingToken => "Preparing…",
        ChannelSwitchPhase::ConnectingMedia => "Connecting…",
        ChannelSwitchPhase::Finalizing => "Finalizing…",
        _ => return,
    };
    ctx.latest_snapshot.borrow_mut().switch_status = status.clone();
    let pct = u32::from(quantized_switch_progress_pct(status.progress));
    let fraction = f64::from(status.progress.clamp(0.0, 1.0));
    if show_switch_progress_leaf(
        ctx,
        Some(status.switch_generation),
        phase_text,
        fraction,
        pct,
    ) {
        let target_id = status.target_channel_id.clone();
        patch_channel_tree_switch_pct_leaf(ctx, target_id.as_deref(), pct);
    }
}

fn sync_switch_transition_widgets(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot, anim_on: bool) {
    let status = &snapshot.switch_status;
    let w = &ctx.widgets;
    if !snapshot.is_connected
        || !matches!(
            status.phase,
            ChannelSwitchPhase::RequestingToken
                | ChannelSwitchPhase::ConnectingMedia
                | ChannelSwitchPhase::Finalizing
        )
    {
        cancel_switch_progress_timer(ctx);
    }
    if !snapshot.is_connected {
        let (stop_spinner, hide_bar, hide_progress, hide_pill) = {
            let mut cache = ctx.switch_leaf_cache.borrow_mut();
            let stop_sp = cache.spinner_running != Some(false);
            let hide_b = cache.bar_visible != Some(false);
            let hide_pr = cache.progress_visible != Some(false);
            let hide_pi = cache.pill_visible != Some(false);
            *cache = SwitchProgressLeafCache {
                bar_visible: Some(false),
                progress_visible: Some(false),
                pill_visible: Some(false),
                spinner_running: Some(false),
                ..SwitchProgressLeafCache::default()
            };
            (stop_sp, hide_b, hide_pr, hide_pi)
        };
        if hide_progress {
            set_visible_if_changed(&w.switch_progress_bar, false);
        }
        if hide_pill {
            set_visible_if_changed(&w.switch_status_pill, false);
        }
        if hide_bar {
            if let Some(bar) = w.switch_status_pill.parent() {
                set_visible_if_changed(&bar, false);
            }
        }
        if stop_spinner {
            w.switch_status_spinner.stop();
        }
        return;
    }

    let want_bar_visible = !matches!(
        status.phase,
        ChannelSwitchPhase::Idle | ChannelSwitchPhase::Ready
    );
    let update_bar = {
        let mut cache = ctx.switch_leaf_cache.borrow_mut();
        if cache.bar_visible != Some(want_bar_visible) {
            cache.bar_visible = Some(want_bar_visible);
            true
        } else {
            false
        }
    };
    if update_bar {
        if let Some(bar) = w.switch_status_pill.parent() {
            set_visible_if_changed(&bar, want_bar_visible);
        }
    }

    let pct = u32::from(quantized_switch_progress_pct(status.progress));
    let target_name = snapshot.switch_target_display_name().unwrap_or("Channel");

    match status.phase {
        ChannelSwitchPhase::Idle | ChannelSwitchPhase::Ready => {
            let (
                write_progress_css,
                write_fraction,
                write_progress_vis,
                write_pill_css,
                stop_spinner,
                write_spinner_vis,
                write_dot_vis,
                write_icon_vis,
                write_retry_vis,
                write_dismiss_vis,
                write_pill_vis,
            ) = {
                let mut cache = ctx.switch_leaf_cache.borrow_mut();
                let res = (
                    cache.progress_failed_css != Some(false),
                    cache.pct != Some(0) || cache.fraction != 0.0,
                    cache.progress_visible != Some(false),
                    cache.pill_failed_css != Some(false),
                    cache.spinner_running != Some(false),
                    cache.spinner_visible != Some(false),
                    cache.dot_visible != Some(false),
                    cache.icon_visible != Some(false),
                    cache.retry_visible != Some(false),
                    cache.dismiss_visible != Some(false),
                    cache.pill_visible != Some(false),
                );
                *cache = SwitchProgressLeafCache {
                    bar_visible: Some(false),
                    progress_visible: Some(false),
                    progress_failed_css: Some(false),
                    pill_visible: Some(false),
                    pill_failed_css: Some(false),
                    spinner_visible: Some(false),
                    spinner_running: Some(false),
                    dot_visible: Some(false),
                    icon_visible: Some(false),
                    retry_visible: Some(false),
                    dismiss_visible: Some(false),
                    pct: Some(0),
                    fraction: 0.0,
                    ..SwitchProgressLeafCache::default()
                };
                res
            };
            if write_progress_css {
                set_css_class_if_changed(
                    &w.switch_progress_bar,
                    "mumbo-switch-progress-failed",
                    false,
                );
            }
            if write_fraction {
                w.switch_progress_bar.set_fraction(0.0);
            }
            if write_progress_vis {
                set_visible_if_changed(&w.switch_progress_bar, false);
            }
            if write_pill_css {
                set_css_class_if_changed(&w.switch_status_pill, "mumbo-switch-pill-failed", false);
            }
            if stop_spinner {
                w.switch_status_spinner.stop();
            }
            if write_spinner_vis {
                set_visible_if_changed(&w.switch_status_spinner, false);
            }
            if write_dot_vis {
                set_visible_if_changed(&w.switch_status_dot, false);
            }
            if write_icon_vis {
                set_visible_if_changed(&w.switch_status_icon, false);
            }
            if write_retry_vis {
                set_visible_if_changed(&w.switch_retry_button, false);
            }
            if write_dismiss_vis {
                set_visible_if_changed(&w.switch_dismiss_button, false);
            }
            if write_pill_vis {
                set_visible_if_changed(&w.switch_status_pill, false);
            }
        }
        ChannelSwitchPhase::RequestingToken
        | ChannelSwitchPhase::ConnectingMedia
        | ChannelSwitchPhase::Finalizing => {
            let phase_text = match status.phase {
                ChannelSwitchPhase::RequestingToken => "Preparing…",
                ChannelSwitchPhase::ConnectingMedia => "Connecting…",
                ChannelSwitchPhase::Finalizing => "Finalizing…",
                _ => "Switching…",
            };
            let (
                write_progress_css,
                write_progress_vis,
                write_pill_css,
                write_icon_vis,
                write_retry_vis,
                write_dismiss_vis,
                write_dot_vis,
                write_spinner_vis,
                write_spinner_run,
                write_label_css,
                write_label_text,
                write_phase_vis,
                write_pct_vis,
                write_pill_vis,
            ) = {
                let mut cache = ctx.switch_leaf_cache.borrow_mut();
                if cache.generation != Some(status.switch_generation) {
                    cache.generation = Some(status.switch_generation);
                    cache.pct = None;
                    cache.fraction = 0.0;
                    cache.phase_text = None;
                    cache.pill_a11y = None;
                }
                let res = (
                    cache.progress_failed_css != Some(false),
                    cache.progress_visible != Some(true),
                    cache.pill_failed_css != Some(false),
                    cache.icon_visible != Some(false),
                    cache.retry_visible != Some(false),
                    cache.dismiss_visible != Some(false),
                    cache.dot_visible != Some(!anim_on),
                    cache.spinner_visible != Some(anim_on),
                    cache.spinner_running != Some(anim_on),
                    cache.label_is_error_css != Some(false),
                    cache.label_text.as_deref() != Some(target_name),
                    cache.phase_visible != Some(true),
                    cache.pct_visible != Some(true),
                    cache.pill_visible != Some(true),
                );
                cache.progress_failed_css = Some(false);
                cache.progress_visible = Some(true);
                cache.pill_failed_css = Some(false);
                cache.icon_visible = Some(false);
                cache.retry_visible = Some(false);
                cache.dismiss_visible = Some(false);
                cache.dot_visible = Some(!anim_on);
                cache.spinner_visible = Some(anim_on);
                cache.spinner_running = Some(anim_on);
                cache.label_is_error_css = Some(false);
                if res.10 {
                    cache.label_text = Some(target_name.to_string());
                }
                cache.phase_visible = Some(true);
                cache.pct_visible = Some(true);
                cache.pill_visible = Some(true);
                res
            };

            if write_progress_css {
                set_css_class_if_changed(
                    &w.switch_progress_bar,
                    "mumbo-switch-progress-failed",
                    false,
                );
            }
            if write_progress_vis {
                set_visible_if_changed(&w.switch_progress_bar, true);
            }
            start_switch_progress_ticker(ctx, status.switch_generation, status.progress);

            if write_pill_css {
                set_css_class_if_changed(&w.switch_status_pill, "mumbo-switch-pill-failed", false);
            }
            if write_icon_vis {
                set_visible_if_changed(&w.switch_status_icon, false);
            }
            if write_retry_vis {
                set_visible_if_changed(&w.switch_retry_button, false);
            }
            if write_dismiss_vis {
                set_visible_if_changed(&w.switch_dismiss_button, false);
            }

            if anim_on {
                if write_dot_vis {
                    set_visible_if_changed(&w.switch_status_dot, false);
                }
                if write_spinner_vis {
                    set_visible_if_changed(&w.switch_status_spinner, true);
                }
                if write_spinner_run {
                    w.switch_status_spinner.start();
                }
            } else {
                if write_spinner_run {
                    w.switch_status_spinner.stop();
                }
                if write_spinner_vis {
                    set_visible_if_changed(&w.switch_status_spinner, false);
                }
                if write_dot_vis {
                    set_visible_if_changed(&w.switch_status_dot, true);
                }
            }

            if write_label_css {
                set_css_class_if_changed(&w.switch_status_label, "mumbo-switch-pill-error", false);
                set_css_class_if_changed(&w.switch_status_label, "mumbo-switch-pill-name", true);
            }
            if write_label_text {
                w.switch_status_label.set_text(target_name);
            }
            if write_phase_vis {
                set_visible_if_changed(&w.switch_status_phase_label, true);
            }
            if write_pct_vis {
                set_visible_if_changed(&w.switch_status_pct_label, true);
            }
            show_switch_progress_leaf(
                ctx,
                Some(status.switch_generation),
                phase_text,
                f64::from(status.progress.clamp(0.0, 1.0)),
                pct,
            );
            if write_pill_vis {
                set_visible_if_changed(&w.switch_status_pill, true);
            }
        }
        ChannelSwitchPhase::Failed => {
            let reason = status
                .error
                .as_deref()
                .map(sanitize_switch_error)
                .unwrap_or_else(|| "Channel switch failed. Please retry.".to_string());
            let fail_fraction = f64::from(status.progress.clamp(0.15, 1.0));
            let fail_pct = u32::from(quantized_switch_progress_pct(fail_fraction as f32));
            let want_retry = status.target_channel_id.is_some();
            let a11y = format!("Channel switch to {target_name} failed: {reason}");

            let (
                write_progress_css,
                write_fraction,
                write_progress_vis,
                write_pill_css,
                stop_spinner,
                write_spinner_vis,
                write_dot_vis,
                write_icon_vis,
                write_label_css,
                write_label_text,
                write_phase_vis,
                write_pct_vis,
                write_retry_vis,
                write_dismiss_vis,
                write_a11y,
                write_pill_vis,
            ) = {
                let mut cache = ctx.switch_leaf_cache.borrow_mut();
                let res = (
                    cache.progress_failed_css != Some(true),
                    cache.pct != Some(fail_pct) || (cache.fraction - fail_fraction).abs() > 0.005,
                    cache.progress_visible != Some(true),
                    cache.pill_failed_css != Some(true),
                    cache.spinner_running != Some(false),
                    cache.spinner_visible != Some(false),
                    cache.dot_visible != Some(false),
                    cache.icon_visible != Some(true),
                    cache.label_is_error_css != Some(true),
                    cache.label_text.as_deref() != Some(reason.as_str()),
                    cache.phase_visible != Some(false),
                    cache.pct_visible != Some(false),
                    cache.retry_visible != Some(want_retry),
                    cache.dismiss_visible != Some(true),
                    cache.pill_a11y.as_deref() != Some(a11y.as_str()),
                    cache.pill_visible != Some(true),
                );
                cache.generation = Some(status.switch_generation);
                cache.progress_failed_css = Some(true);
                cache.pct = Some(fail_pct);
                cache.fraction = fail_fraction;
                cache.progress_visible = Some(true);
                cache.pill_failed_css = Some(true);
                cache.spinner_running = Some(false);
                cache.spinner_visible = Some(false);
                cache.dot_visible = Some(false);
                cache.icon_visible = Some(true);
                cache.label_is_error_css = Some(true);
                cache.label_text = Some(reason.clone());
                cache.phase_visible = Some(false);
                cache.pct_visible = Some(false);
                cache.retry_visible = Some(want_retry);
                cache.dismiss_visible = Some(true);
                cache.pill_a11y = Some(a11y.clone());
                cache.pill_visible = Some(true);
                res
            };

            if write_progress_css {
                set_css_class_if_changed(
                    &w.switch_progress_bar,
                    "mumbo-switch-progress-failed",
                    true,
                );
            }
            if write_fraction {
                w.switch_progress_bar.set_fraction(fail_fraction);
            }
            if write_progress_vis {
                set_visible_if_changed(&w.switch_progress_bar, true);
            }
            if write_pill_css {
                set_css_class_if_changed(&w.switch_status_pill, "mumbo-switch-pill-failed", true);
            }
            if stop_spinner {
                w.switch_status_spinner.stop();
            }
            if write_spinner_vis {
                set_visible_if_changed(&w.switch_status_spinner, false);
            }
            if write_dot_vis {
                set_visible_if_changed(&w.switch_status_dot, false);
            }
            if write_icon_vis {
                set_visible_if_changed(&w.switch_status_icon, true);
            }
            if write_label_css {
                set_css_class_if_changed(&w.switch_status_label, "mumbo-switch-pill-name", false);
                set_css_class_if_changed(&w.switch_status_label, "mumbo-switch-pill-error", true);
            }
            if write_label_text {
                w.switch_status_label.set_text(&reason);
            }
            if write_phase_vis {
                set_visible_if_changed(&w.switch_status_phase_label, false);
            }
            if write_pct_vis {
                set_visible_if_changed(&w.switch_status_pct_label, false);
            }
            if write_retry_vis {
                set_visible_if_changed(&w.switch_retry_button, want_retry);
            }
            if write_dismiss_vis {
                set_visible_if_changed(&w.switch_dismiss_button, true);
            }
            if write_a11y {
                w.switch_status_pill
                    .update_property(&[gtk::accessible::Property::Label(&a11y)]);
            }
            if write_pill_vis {
                set_visible_if_changed(&w.switch_status_pill, true);
            }
        }
    }
}

fn build_channel_tree_snapshot_key(
    snapshot: &SessionSnapshot,
    collapsed_ids: &HashSet<String>,
    anim_on: bool,
) -> ChannelTreeSnapshotKey {
    let local_by_id: HashMap<&str, &crate::voice::ParticipantState> = snapshot
        .local_participants
        .iter()
        .map(|p| (p.identity.as_str(), p))
        .collect();
    let search_active = !snapshot.search_query.trim().is_empty();
    let visible = visible_channel_entries(&snapshot.flat_channels, collapsed_ids, search_active);
    let mut channels = Vec::with_capacity(visible.len());
    for item in visible {
        let entry = item.entry;
        let ch = &entry.channel;
        let is_active = snapshot.active_channel_id.as_deref() == Some(ch.id.as_str());
        let is_selected = snapshot.selected_channel_id.as_deref() == Some(ch.id.as_str());
        let is_switching = snapshot.switch_status.phase.is_in_flight()
            && snapshot.switch_status.target_channel_id.as_deref() == Some(ch.id.as_str());
        let is_root = snapshot
            .server_info
            .as_ref()
            .is_some_and(|s| s.root_channel_id == ch.id);
        let badges_sig = format!(
            "{}|{}|{}|{}",
            item.kind.cache_tag(),
            if item.has_children { "1" } else { "0" },
            if item.is_collapsed { "1" } else { "0" },
            snapshot
                .channel_badges(&ch.id)
                .iter()
                .map(|b| format!("{}:{}", b.label, b.css_class))
                .collect::<Vec<_>>()
                .join(",")
        );
        let first_stream_sid = snapshot
            .channel_live_streams(&ch.id)
            .iter()
            .find(|s| s.status.is_active())
            .map(|s| s.track_sid.clone().unwrap_or_else(|| s.stream_id.clone()));
        let switch_progress_pct = if is_switching {
            (snapshot.switch_status.progress.clamp(0.0, 1.0) * 100.0).round() as u32
        } else {
            0
        };
        let structural = ChannelRowStructuralKey {
            channel_id: ch.id.clone(),
            name: ch.name.clone(),
            depth: entry.depth,
            max_users: u32::try_from(ch.max_users).ok(),
            is_root,
            is_active,
            is_selected,
            is_switching,
            badges_sig,
            first_stream_sid,
            anim_on,
        };
        let leaf = ChannelRowLeafKey {
            unread_count: snapshot.channel_unread_count(&ch.id),
            mention_count: snapshot.channel_mention_count(&ch.id),
            live_count: snapshot.channel_live_count(&ch.id),
            participant_count: snapshot.channel_participant_count(&ch.id),
            switch_progress_pct,
        };
        let mut rendered_ids = HashSet::<String>::new();
        let mut participants = Vec::new();
        for p in snapshot.presence.iter().filter(|p| p.channel_id == ch.id) {
            rendered_ids.insert(p.identity.clone());
            let local_p = if is_active {
                local_by_id.get(p.identity.as_str()).copied()
            } else {
                None
            };
            let is_speaking = local_p.is_some_and(|lp| {
                if lp.is_local {
                    snapshot.local_speaking
                } else {
                    lp.is_speaking
                }
            });
            let is_muted = p.is_muted || p.server_muted || local_p.is_some_and(|lp| lp.is_muted);
            let is_deafened = p.server_deafened || local_p.is_some_and(|lp| lp.is_deafened);
            let user_audio = snapshot.user_audio_setting(&p.identity);
            participants.push((
                ParticipantRowStructuralKey {
                    channel_id: ch.id.clone(),
                    identity: p.identity.clone(),
                    display_name: p.display_name.clone(),
                    has_avatar: snapshot.participant_avatar_url(&p.identity).is_some(),
                    can_move_anywhere: snapshot.can_move_any_participant(&p.identity, &ch.id),
                    is_self: snapshot.local_identity.as_deref() == Some(p.identity.as_str()),
                },
                ParticipantRowLeafKey {
                    is_speaking,
                    is_muted,
                    is_deafened,
                    user_volume_pct: (user_audio.volume * 100.0).round() as u32,
                    user_muted: user_audio.muted,
                },
            ));
        }
        if is_active {
            for lp in &snapshot.local_participants {
                if rendered_ids.contains(&lp.identity) {
                    continue;
                }
                let is_speaking = if lp.is_local {
                    snapshot.local_speaking
                } else {
                    lp.is_speaking
                };
                let user_audio = snapshot.user_audio_setting(&lp.identity);
                participants.push((
                    ParticipantRowStructuralKey {
                        channel_id: ch.id.clone(),
                        identity: lp.identity.clone(),
                        display_name: lp.display_name.clone(),
                        has_avatar: snapshot.participant_avatar_url(&lp.identity).is_some(),
                        can_move_anywhere: snapshot.can_move_any_participant(&lp.identity, &ch.id),
                        is_self: snapshot.local_identity.as_deref() == Some(lp.identity.as_str()),
                    },
                    ParticipantRowLeafKey {
                        is_speaking,
                        is_muted: lp.is_muted,
                        is_deafened: lp.is_deafened,
                        user_volume_pct: (user_audio.volume * 100.0).round() as u32,
                        user_muted: user_audio.muted,
                    },
                ));
            }
        }
        channels.push((structural, leaf, participants));
    }
    ChannelTreeSnapshotKey { channels }
}

fn apply_channel_leaf_handles(
    handles: &ChannelRowHandles,
    prev: Option<&ChannelRowLeafKey>,
    leaf: &ChannelRowLeafKey,
    locale: ReaderLocale,
) {
    if prev.is_none_or(|p| p.switch_progress_pct != leaf.switch_progress_pct) {
        if let Some(ref sw) = handles.switch_indicator {
            sw.update_property(&[
                gtk::accessible::Property::Label("Switching channel"),
                gtk::accessible::Property::Description(&format!(
                    "{} percent",
                    leaf.switch_progress_pct
                )),
            ]);
        }
    }
    if prev.is_none_or(|p| p.live_count != leaf.live_count) {
        if leaf.live_count > 0 {
            let live_text = if leaf.live_count > 1 {
                format!("LIVE {}", leaf.live_count)
            } else {
                "LIVE".to_string()
            };
            handles.live_lbl.set_text(&live_text);
            handles
                .live_pill
                .update_property(&[gtk::accessible::Property::Label(&if leaf.live_count > 1 {
                    format!("{} live streams active", leaf.live_count)
                } else {
                    "1 live stream active".to_string()
                })]);
            let becoming_visible = !handles.live_pill.is_visible();
            set_visible_if_changed(&handles.live_pill, true);
            if becoming_visible && animations_enabled() {
                handles.live_pill.add_css_class("mumbo-live-badge-enter");
            }
        } else {
            handles.live_pill.remove_css_class("mumbo-live-badge-enter");
            set_visible_if_changed(&handles.live_pill, false);
        }
    }
    if prev.is_none_or(|p| p.mention_count != leaf.mention_count) {
        if leaf.mention_count > 0 {
            handles
                .mention_lbl
                .update_property(
                    &[gtk::accessible::Property::Label(&mention_badge_a11y_label(
                        leaf.mention_count,
                        locale,
                    ))],
                );
            let becoming_visible = !handles.mention_lbl.is_visible();
            set_visible_if_changed(&handles.mention_lbl, true);
            if becoming_visible && animations_enabled() {
                handles.mention_lbl.add_css_class("mumbo-badge-pop-enter");
            }
        } else {
            handles
                .mention_lbl
                .remove_css_class("mumbo-badge-pop-enter");
            set_visible_if_changed(&handles.mention_lbl, false);
        }
    }
    if prev.is_none_or(|p| p.unread_count != leaf.unread_count) {
        if let Some(badge_text) = format_unread_badge(leaf.unread_count) {
            handles.unread_lbl.set_text(&badge_text);
            handles
                .unread_lbl
                .update_property(&[gtk::accessible::Property::Label(&format!(
                    "{} unread messages",
                    leaf.unread_count
                ))]);
            let becoming_visible = !handles.unread_lbl.is_visible();
            set_visible_if_changed(&handles.unread_lbl, true);
            if becoming_visible && animations_enabled() {
                handles.unread_lbl.add_css_class("mumbo-badge-pop-enter");
            }
        } else {
            handles.unread_lbl.remove_css_class("mumbo-badge-pop-enter");
            set_visible_if_changed(&handles.unread_lbl, false);
        }
    }
    if prev.is_none_or(|p| p.participant_count != leaf.participant_count) {
        let (count_text, is_full) = format_user_count(leaf.participant_count, handles.max_users);
        handles.count_lbl.set_text(&count_text);
        set_css_class_if_changed(&handles.count_lbl, "mumbo-count-full", is_full);
        set_css_class_if_changed(&handles.count_lbl, "mumbo-count-pill", !is_full);
    }
}

fn apply_participant_leaf_handles(handles: &ParticipantRowHandles, leaf: &ParticipantRowLeafKey) {
    apply_speaking_avatar_classes(&handles.avatar_widget, handles.has_avatar, leaf.is_speaking);
    if leaf.user_volume_pct != 100 {
        handles.volume_pill.set_text(&format_volume_percent(
            f64::from(leaf.user_volume_pct) / 100.0,
        ));
        handles.volume_pill.set_visible(true);
    } else {
        handles.volume_pill.set_visible(false);
    }
    if leaf.user_muted || leaf.is_deafened || leaf.is_muted {
        let icon_name = if leaf.is_deafened {
            "audio-volume-muted-symbolic"
        } else {
            "microphone-disabled-symbolic"
        };
        handles.state_icon.set_icon_name(Some(icon_name));
        handles.state_icon.set_visible(true);
    } else {
        handles.state_icon.set_visible(false);
    }
}

fn rebuild_channel_tree(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot, anim_on: bool) {
    let collapsed_ids = ctx.collapsed_channel_ids.borrow().clone();
    let next_key = build_channel_tree_snapshot_key(snapshot, &collapsed_ids, anim_on);
    let patch_op = {
        let cache_ref = ctx.channel_tree_cache.borrow();
        match cache_ref.as_ref() {
            Some(cache) => plan_channel_tree_patch(&cache.key, &next_key),
            None => ChannelTreePatchOp::StructuralRebuild,
        }
    };
    match patch_op {
        ChannelTreePatchOp::NoOp => return,
        ChannelTreePatchOp::PatchLeaves {
            channel_ids,
            participants,
        } => {
            if let Some(cache) = ctx.channel_tree_cache.borrow_mut().as_mut() {
                for ch_id in &channel_ids {
                    let prev_leaf = cache
                        .key
                        .channels
                        .iter()
                        .find(|(cs, _, _)| &cs.channel_id == ch_id)
                        .map(|(_, leaf, _)| leaf.clone());
                    if let (Some(handles), Some((_, leaf, _))) = (
                        cache.channels.get(ch_id),
                        next_key
                            .channels
                            .iter()
                            .find(|(cs, _, _)| &cs.channel_id == ch_id),
                    ) {
                        apply_channel_leaf_handles(
                            handles,
                            prev_leaf.as_ref(),
                            leaf,
                            ctx.reader_locale,
                        );
                    }
                }
                for (ch_id, identity) in &participants {
                    if let Some(handles) =
                        cache.participants.get(&(ch_id.clone(), identity.clone()))
                    {
                        if let Some((_, _, p_list)) = next_key
                            .channels
                            .iter()
                            .find(|(cs, _, _)| &cs.channel_id == ch_id)
                        {
                            if let Some((_, p_leaf)) =
                                p_list.iter().find(|(ps, _)| &ps.identity == identity)
                            {
                                apply_participant_leaf_handles(handles, p_leaf);
                            }
                        }
                    }
                }
                cache.key = next_key;
            }
            return;
        }
        ChannelTreePatchOp::StructuralRebuild => {}
    }

    while let Some(child) = ctx.widgets.channel_tree_box.first_child() {
        ctx.widgets.channel_tree_box.remove(&child);
    }

    let mut channel_handles: HashMap<String, ChannelRowHandles> = HashMap::new();
    let mut participant_handles: HashMap<(String, String), ParticipantRowHandles> = HashMap::new();

    // Index local voice participants by identity for speaking/deafen overlays.
    let local_by_id: HashMap<&str, &crate::voice::ParticipantState> = snapshot
        .local_participants
        .iter()
        .map(|p| (p.identity.as_str(), p))
        .collect();

    let search_active = !snapshot.search_query.trim().is_empty();
    let visible = visible_channel_entries(&snapshot.flat_channels, &collapsed_ids, search_active);

    for item in visible {
        let entry = item.entry;
        let ch = &entry.channel;
        let is_active = snapshot.active_channel_id.as_deref() == Some(ch.id.as_str());
        let is_selected = snapshot.selected_channel_id.as_deref() == Some(ch.id.as_str());
        let is_switching = snapshot.switch_status.phase.is_in_flight()
            && snapshot.switch_status.target_channel_id.as_deref() == Some(ch.id.as_str());
        let presentation = ChannelRowPresentation::resolve(item.kind, is_active, item.is_collapsed);
        let indent = (entry.depth.min(8) as i32) * 12;

        let row_btn = gtk::Button::new();
        row_btn.add_css_class("flat");
        row_btn.add_css_class("mumbo-channel-row");
        row_btn.add_css_class(presentation.row_css_class);
        if is_switching {
            row_btn.add_css_class("mumbo-channel-row-switching");
        } else if is_active || is_selected {
            row_btn.add_css_class("mumbo-channel-row-active");
        } else if presentation.uses_flat_surface_when_unselected {
            row_btn.add_css_class("mumbo-channel-row-flat");
        }
        row_btn.set_margin_start(6 + indent);
        if presentation.top_margin_px > 0 {
            row_btn.set_margin_top(2 + presentation.top_margin_px);
        }
        if presentation.resting_opacity < 1.0 {
            row_btn.set_opacity(presentation.resting_opacity);
        }
        match presentation.kind {
            ChannelPresentationKind::CategoryFolder => {
                let verb = if item.is_collapsed {
                    "expand"
                } else {
                    "collapse"
                };
                row_btn.set_tooltip_text(Some(&format!("Category folder — click to {verb}")));
            }
            ChannelPresentationKind::RestrictedChannel => {
                row_btn.set_tooltip_text(Some("Restricted: enter permission denied"));
            }
            ChannelPresentationKind::Channel | ChannelPresentationKind::PasswordChannel => {}
        }

        let row_box = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        if presentation.kind == ChannelPresentationKind::CategoryFolder {
            let chevron = gtk::Image::from_icon_name("pan-end-symbolic");
            chevron.set_pixel_size(12);
            chevron.add_css_class("mumbo-channel-category-chevron");
            chevron.add_css_class("mumbo-disclosure-chevron");
            if !item.is_collapsed {
                chevron.add_css_class("mumbo-disclosure-expanded");
            }
            let chevron_a11y = if item.is_collapsed {
                format!("Expand {}", ch.name)
            } else {
                format!("Collapse {}", ch.name)
            };
            chevron.update_property(&[gtk::accessible::Property::Label(&chevron_a11y)]);
            row_box.append(&chevron);
        }
        let icon = gtk::Image::from_icon_name(presentation.leading_icon_name);
        icon.set_pixel_size(presentation.leading_icon_pixel_size);
        icon.update_property(&[gtk::accessible::Property::Label(
            presentation.leading_icon_a11y_label,
        )]);
        if is_switching {
            icon.add_css_class("mumbo-channel-switching");
        } else if is_active {
            icon.add_css_class("mumbo-channel-active");
        } else if presentation.kind == ChannelPresentationKind::CategoryFolder {
            icon.add_css_class("mumbo-channel-category-icon");
        } else if presentation.kind == ChannelPresentationKind::RestrictedChannel {
            icon.add_css_class("mumbo-channel-restricted-icon");
        }
        row_box.append(&icon);

        let name_lbl = gtk::Label::new(Some(&ch.name));
        name_lbl.set_xalign(0.0);
        name_lbl.set_hexpand(true);
        name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
        if is_switching {
            name_lbl.add_css_class("mumbo-channel-switching");
        } else if is_active {
            name_lbl.add_css_class("mumbo-channel-active");
        } else if presentation.kind == ChannelPresentationKind::CategoryFolder {
            name_lbl.add_css_class("mumbo-channel-category-label");
        } else if presentation.kind == ChannelPresentationKind::RestrictedChannel {
            name_lbl.add_css_class("mumbo-channel-restricted-label");
        }
        row_box.append(&name_lbl);

        let switch_indicator: Option<gtk::Widget> = if is_switching {
            let pct = (snapshot.switch_status.progress.clamp(0.0, 1.0) * 100.0).round() as u32;
            if anim_on {
                let spinner = gtk::Spinner::new();
                spinner.set_size_request(13, 13);
                spinner.set_valign(gtk::Align::Center);
                spinner.update_property(&[
                    gtk::accessible::Property::Label("Switching channel"),
                    gtk::accessible::Property::Description(&format!("{pct} percent")),
                ]);
                spinner.start();
                row_box.append(&spinner);
                Some(spinner.upcast())
            } else {
                let dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
                dot.add_css_class("mumbo-switch-dot");
                dot.set_size_request(8, 8);
                dot.set_valign(gtk::Align::Center);
                dot.update_property(&[
                    gtk::accessible::Property::Label("Switching channel"),
                    gtk::accessible::Property::Description(&format!("{pct} percent")),
                ]);
                row_box.append(&dot);
                Some(dot.upcast())
            }
        } else {
            None
        };

        for badge in snapshot.channel_badges(&ch.id) {
            let short = if badge.label.starts_with("E2EE") {
                "E2EE"
            } else if badge.label == "No Screen Share" {
                "No SS"
            } else {
                "No Vid"
            };
            let b_lbl = gtk::Label::new(Some(short));
            b_lbl.set_tooltip_text(Some(&badge.label));
            b_lbl.add_css_class("mumbo-pill");
            b_lbl.add_css_class(if badge.css_class == "accent" {
                "mumbo-badge-e2ee"
            } else {
                "mumbo-badge-warn"
            });
            row_box.append(&b_lbl);
        }

        if presentation.shows_trailing_password_badge {
            let pw_icon = gtk::Image::from_icon_name("changes-prevent-symbolic");
            pw_icon.set_pixel_size(12);
            pw_icon.add_css_class("mumbo-channel-password-badge");
            pw_icon.set_tooltip_text(Some("Password required to join"));
            pw_icon.update_property(&[gtk::accessible::Property::Label("Password required")]);
            row_box.append(&pw_icon);
        }

        let live_pill = gtk::Box::new(gtk::Orientation::Horizontal, 3);
        live_pill.add_css_class("mumbo-live-badge");
        live_pill.set_valign(gtk::Align::Center);
        let live_dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        live_dot.add_css_class("mumbo-live-dot");
        live_dot.set_valign(gtk::Align::Center);
        let live_lbl = gtk::Label::new(Some("LIVE"));
        live_pill.append(&live_dot);
        live_pill.append(&live_lbl);
        row_box.append(&live_pill);

        let mention_lbl = gtk::Label::new(Some("@"));
        mention_lbl.add_css_class("mumbo-mention-badge");
        mention_lbl.set_size_request(MENTION_BADGE_MIN_WIDTH, MENTION_BADGE_HEIGHT);
        mention_lbl.set_valign(gtk::Align::Center);
        row_box.append(&mention_lbl);

        let unread_lbl = gtk::Label::new(None);
        unread_lbl.add_css_class("mumbo-unread-badge");
        row_box.append(&unread_lbl);

        let count_lbl = gtk::Label::new(None);
        count_lbl.add_css_class("mumbo-pill");
        row_box.append(&count_lbl);

        let ch_handles = ChannelRowHandles {
            unread_lbl,
            mention_lbl,
            live_pill,
            live_lbl,
            count_lbl,
            switch_indicator,
            max_users: ch.max_users,
        };
        let init_leaf = ChannelRowLeafKey {
            unread_count: snapshot.channel_unread_count(&ch.id),
            mention_count: snapshot.channel_mention_count(&ch.id),
            live_count: snapshot.channel_live_count(&ch.id),
            participant_count: snapshot.channel_participant_count(&ch.id),
            switch_progress_pct: if is_switching {
                (snapshot.switch_status.progress.clamp(0.0, 1.0) * 100.0).round() as u32
            } else {
                0
            },
        };
        apply_channel_leaf_handles(&ch_handles, None, &init_leaf, ctx.reader_locale);
        channel_handles.insert(ch.id.clone(), ch_handles);

        row_btn.set_child(Some(&row_box));
        let skip_clicked_once = Rc::new(Cell::new(false));
        let row_kind = presentation.kind;
        let ctx_sel = Rc::clone(ctx);
        let ch_id = ch.id.clone();
        let skip_click_sel = Rc::clone(&skip_clicked_once);
        row_btn.connect_clicked(move |_| {
            if skip_click_sel.replace(false) {
                return;
            }
            match resolve_channel_row_tap(row_kind, false) {
                ChannelRowTapAction::ToggleCollapse => {
                    close_profile_popover(&ctx_sel);
                    let _ = toggle_channel_collapsed(
                        &mut ctx_sel.collapsed_channel_ids.borrow_mut(),
                        &ch_id,
                    );
                    let snap = ctx_sel.latest_snapshot.borrow().clone();
                    rebuild_channel_tree(&ctx_sel, &snap, animations_enabled());
                }
                ChannelRowTapAction::Select | ChannelRowTapAction::SelectAndJoin => {
                    close_profile_popover(&ctx_sel);
                    ctx_sel.mention_state.borrow_mut().reset();
                    rebuild_mention_popover(&ctx_sel);
                    if let Ok(mut state) = ctx_sel.session.lock() {
                        state.close_direct_message();
                        state.set_selected_channel_id(Some(ch_id.clone()));
                        let snap = state.snapshot();
                        drop(state);
                        apply_snapshot(&ctx_sel, snap);
                    }
                }
            }
        });
        let double_click = gtk::GestureClick::new();
        double_click.set_button(1);
        let ctx_dbl = Rc::clone(ctx);
        let ch_id_dbl = ch.id.clone();
        let skip_click_dbl = Rc::clone(&skip_clicked_once);
        double_click.connect_pressed(move |_, n_press, _, _| {
            if n_press < 2 {
                return;
            }
            match resolve_channel_row_tap(row_kind, true) {
                ChannelRowTapAction::SelectAndJoin => {
                    skip_click_dbl.set(true);
                    close_profile_popover(&ctx_dbl);
                    ctx_dbl.mention_state.borrow_mut().reset();
                    rebuild_mention_popover(&ctx_dbl);
                    initiate_channel_switch(&ctx_dbl, ch_id_dbl.clone());
                }
                ChannelRowTapAction::ToggleCollapse => {
                    // Prevent double-clicking a category folder from bouncing closed-then-open or joining.
                    skip_click_dbl.set(true);
                }
                ChannelRowTapAction::Select => {}
            }
        });
        row_btn.add_controller(double_click);
        // Expanded channel right-click menu per docs/ui-reference/imessage-chat-v2/README.md:
        // Join Voice (enterable only), Go Live…, Watch Live (when active), Edit Channel…, Delete Channel.
        let ctx_menu = Rc::clone(ctx);
        let ch_id_menu = ch.id.clone();
        let ch_name_menu = ch.name.clone();
        let ch_desc_menu = ch.description.clone();
        let is_active_menu = is_active;
        let shows_join_menu = presentation.shows_join_menu_action;
        let is_root_menu = snapshot
            .server_info
            .as_ref()
            .is_some_and(|s| s.root_channel_id == ch.id);
        let first_stream_sid = snapshot
            .channel_live_streams(&ch.id)
            .iter()
            .find(|s| s.status.is_active())
            .map(|s| s.track_sid.clone().unwrap_or_else(|| s.stream_id.clone()));
        let right_click = gtk::GestureClick::new();
        right_click.set_button(3);
        let row_btn_weak = row_btn.downgrade();
        right_click.connect_pressed(move |_, _, x, y| {
            let Some(anchor) = row_btn_weak.upgrade() else {
                return;
            };
            let menu_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
            menu_box.set_margin_start(6);
            menu_box.set_margin_end(6);
            menu_box.set_margin_top(6);
            menu_box.set_margin_bottom(6);
            let popover = gtk::Popover::new();
            popover.set_parent(&anchor);
            popover.set_has_arrow(false);
            popover.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));

            if shows_join_menu {
                let join_label = if is_active_menu {
                    "Rejoin Voice"
                } else {
                    "Join Voice"
                };
                let join_item = make_overflow_menu_button(join_label, false);
                let pop_j = popover.clone();
                let ctx_j = Rc::clone(&ctx_menu);
                let ch_j = ch_id_menu.clone();
                join_item.connect_clicked(move |_| {
                    pop_j.popdown();
                    initiate_channel_switch(&ctx_j, ch_j.clone());
                });
                menu_box.append(&join_item);
            }

            if let Some(sid) = first_stream_sid.clone() {
                let watch_item = make_overflow_menu_button("Watch Live", false);
                let pop_w = popover.clone();
                let ctx_w = Rc::clone(&ctx_menu);
                let ch_w = ch_id_menu.clone();
                watch_item.connect_clicked(move |_| {
                    pop_w.popdown();
                    let need_join_notice = if let Ok(mut guard) = ctx_w.session.lock() {
                        guard.set_selected_channel_id(Some(ch_w.clone()));
                        let in_channel = guard.active_channel_id() == Some(ch_w.as_str());
                        if in_channel {
                            let snap = guard.snapshot();
                            drop(guard);
                            apply_snapshot(&ctx_w, snap);
                            request_watch_live_stream(&ctx_w, sid.clone());
                            false
                        } else {
                            let snap = guard.snapshot();
                            drop(guard);
                            apply_snapshot(&ctx_w, snap);
                            true
                        }
                    } else {
                        return;
                    };
                    if need_join_notice {
                        ctx_w.widgets.toast_banner.show(
                            "Join voice in this channel to watch the live stream.",
                            ToastSeverity::Info,
                        );
                    }
                });
                menu_box.append(&watch_item);
            }

            let go_live_item = make_overflow_menu_button("Go Live…", false);
            let pop_gl = popover.clone();
            let ctx_gl = Rc::clone(&ctx_menu);
            let ch_gl = ch_id_menu.clone();
            go_live_item.connect_clicked(move |_| {
                pop_gl.popdown();
                if let Ok(mut guard) = ctx_gl.session.lock() {
                    guard.set_selected_channel_id(Some(ch_gl.clone()));
                    let snap = guard.snapshot();
                    drop(guard);
                    apply_snapshot(&ctx_gl, snap);
                }
                open_go_live_dialog(&ctx_gl);
            });
            menu_box.append(&go_live_item);

            menu_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));

            let edit_item = make_overflow_menu_button("Edit Channel…", false);
            let pop_ed = popover.clone();
            let ctx_ed = Rc::clone(&ctx_menu);
            let ch_ed = ch_id_menu.clone();
            let name_ed = ch_name_menu.clone();
            let desc_ed = ch_desc_menu.clone();
            edit_item.connect_clicked(move |_| {
                pop_ed.popdown();
                open_edit_channel_info_dialog(&ctx_ed, ch_ed.clone(), &name_ed, &desc_ed);
            });
            menu_box.append(&edit_item);

            menu_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));

            let delete_item = make_overflow_menu_button("Delete Channel", true);
            delete_item.set_sensitive(!is_root_menu);
            let pop_del = popover.clone();
            let ctx_del = Rc::clone(&ctx_menu);
            let ch_del = ch_id_menu.clone();
            let name_del = ch_name_menu.clone();
            delete_item.connect_clicked(move |_| {
                pop_del.popdown();
                open_delete_channel_confirm_dialog(&ctx_del, ch_del.clone(), name_del.clone());
            });
            menu_box.append(&delete_item);

            popover.set_child(Some(&menu_box));
            popover.connect_closed(|p| {
                p.unparent();
            });
            popover.popup();
        });
        row_btn.add_controller(right_click);

        // Drop target for dragging a participant row onto this channel (#534).
        let drop_target = gtk::DropTarget::new(String::static_type(), gdk::DragAction::MOVE);
        let row_enter = row_btn.downgrade();
        drop_target.connect_enter(move |_, _, _| {
            if let Some(btn) = row_enter.upgrade() {
                btn.add_css_class("mumbo-channel-drop-target");
            }
            gdk::DragAction::MOVE
        });
        let row_leave = row_btn.downgrade();
        drop_target.connect_leave(move |_| {
            if let Some(btn) = row_leave.upgrade() {
                btn.remove_css_class("mumbo-channel-drop-target");
            }
        });
        let row_drop = row_btn.downgrade();
        let ctx_drop = Rc::clone(ctx);
        let target_ch_id = ch.id.clone();
        drop_target.connect_drop(move |_, value, _, _| {
            if let Some(btn) = row_drop.upgrade() {
                btn.remove_css_class("mumbo-channel-drop-target");
            }
            let Ok(raw) = value.get::<String>() else {
                return false;
            };
            let Some(payload) = DraggedParticipant::decode_payload(&raw) else {
                return false;
            };
            let (local_id, can_mod, move_perms) = {
                let snap = ctx_drop.latest_snapshot.borrow();
                (
                    snap.local_identity.clone(),
                    snap.can_moderate_participants,
                    snap.channel_move_permissions.clone(),
                )
            };
            match resolve_participant_move_action(
                local_id.as_deref(),
                &payload.identity,
                &payload.source_channel_id,
                &target_ch_id,
                can_mod,
                &move_perms,
            ) {
                Ok(ParticipantMoveAction::JoinSelf { target_channel_id }) => {
                    initiate_channel_switch(&ctx_drop, target_channel_id);
                    true
                }
                Ok(ParticipantMoveAction::MovePeer {
                    source_channel_id,
                    identity,
                    target_channel_id,
                }) => {
                    execute_participant_move_async(
                        &ctx_drop,
                        source_channel_id,
                        identity,
                        target_channel_id,
                        None,
                    );
                    true
                }
                Err(reject) => {
                    if reject != crate::state::MoveRejectReason::SameChannel {
                        ctx_drop
                            .widgets
                            .toast_banner
                            .show(reject.user_message(), ToastSeverity::Warning);
                    }
                    false
                }
            }
        });
        row_btn.add_controller(drop_target);

        ctx.widgets.channel_tree_box.append(&row_btn);

        // Nested participant sub-rows with avatar-only speaking glow + drag-to-move.
        let mut rendered_ids = std::collections::HashSet::<String>::new();
        for p in snapshot.presence.iter().filter(|p| p.channel_id == ch.id) {
            rendered_ids.insert(p.identity.clone());
            let local_p = if is_active {
                local_by_id.get(p.identity.as_str()).copied()
            } else {
                None
            };
            let is_speaking = local_p.is_some_and(|lp| {
                if lp.is_local {
                    snapshot.local_speaking
                } else {
                    lp.is_speaking
                }
            });
            let is_muted = p.is_muted || p.server_muted || local_p.is_some_and(|lp| lp.is_muted);
            let is_deafened = p.server_deafened || local_p.is_some_and(|lp| lp.is_deafened);
            let (row, handles) = build_participant_row(
                ctx,
                snapshot,
                &ch.id,
                &p.identity,
                &p.display_name,
                is_speaking,
                is_muted,
                is_deafened,
                indent + 16,
            );
            participant_handles.insert((ch.id.clone(), p.identity.clone()), handles);
            ctx.widgets.channel_tree_box.append(&row);
        }

        if is_active {
            for lp in &snapshot.local_participants {
                if rendered_ids.contains(&lp.identity) {
                    continue;
                }
                let (row, handles) = build_participant_row(
                    ctx,
                    snapshot,
                    &ch.id,
                    &lp.identity,
                    &lp.display_name,
                    if lp.is_local {
                        snapshot.local_speaking
                    } else {
                        lp.is_speaking
                    },
                    lp.is_muted,
                    lp.is_deafened,
                    indent + 16,
                );
                participant_handles.insert((ch.id.clone(), lp.identity.clone()), handles);
                ctx.widgets.channel_tree_box.append(&row);
            }
        }
    }

    *ctx.channel_tree_cache.borrow_mut() = Some(ChannelTreeWidgetCache {
        key: next_key,
        channels: channel_handles,
        participants: participant_handles,
    });
}

#[allow(clippy::too_many_arguments)]
fn build_participant_row(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    source_channel_id: &str,
    identity: &str,
    display_name: &str,
    is_speaking: bool,
    is_muted: bool,
    is_deafened: bool,
    indent: i32,
) -> (gtk::Box, ParticipantRowHandles) {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    row.add_css_class("mumbo-user-row");
    row.set_margin_start(6 + indent);

    // Avatar-only speaking glow: bare silhouette icon when no avatar image URL exists
    // (zero circle behind it); circular edge ring + soft glow when an avatar image exists.
    let has_avatar = snapshot.participant_avatar_url(identity).is_some();
    let avatar_widget: gtk::Widget = if has_avatar {
        let avatar_wrap = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        avatar_wrap.set_valign(gtk::Align::Center);
        let avatar = gtk::Image::from_icon_name("avatar-default-symbolic");
        avatar.set_pixel_size(16);
        avatar_wrap.append(&avatar);
        row.append(&avatar_wrap);
        avatar_wrap.upcast()
    } else {
        let avatar = gtk::Image::from_icon_name("avatar-default-symbolic");
        avatar.set_pixel_size(14);
        avatar.set_valign(gtk::Align::Center);
        row.append(&avatar);
        avatar.upcast()
    };

    let name_lbl = gtk::Label::new(Some(display_name));
    name_lbl.set_xalign(0.0);
    name_lbl.set_hexpand(true);
    name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
    row.append(&name_lbl);

    let user_audio = snapshot.user_audio_setting(identity);
    let volume_pill = gtk::Label::new(None);
    volume_pill.add_css_class("mumbo-pill");
    volume_pill.add_css_class("mumbo-volume-pill");
    row.append(&volume_pill);

    let state_icon = gtk::Image::from_icon_name("microphone-disabled-symbolic");
    state_icon.set_pixel_size(13);
    row.append(&state_icon);

    let handles = ParticipantRowHandles {
        has_avatar,
        avatar_widget,
        state_icon,
        volume_pill,
    };
    apply_participant_leaf_handles(
        &handles,
        &ParticipantRowLeafKey {
            is_speaking,
            is_muted,
            is_deafened,
            user_volume_pct: (user_audio.volume * 100.0).round() as u32,
            user_muted: user_audio.muted,
        },
    );

    // Unified participant right-click context menu ("Direct Message" + "Move to Channel…").
    let is_self = snapshot.local_identity.as_deref() == Some(identity);
    let can_move_anywhere = snapshot.can_move_any_participant(identity, source_channel_id);
    if can_move_anywhere {
        let payload = DraggedParticipant {
            identity: identity.to_string(),
            source_channel_id: source_channel_id.to_string(),
            display_name: display_name.to_string(),
        }
        .encode_payload();
        let drag_source = gtk::DragSource::new();
        drag_source.set_actions(gdk::DragAction::MOVE);
        drag_source.connect_prepare(move |_, _, _| {
            Some(gdk::ContentProvider::for_value(&payload.to_value()))
        });
        row.add_controller(drag_source);
    }
    if can_move_anywhere || !is_self {
        let right_click = gtk::GestureClick::new();
        right_click.set_button(3);
        let row_weak = row.downgrade();
        let ctx_menu = Rc::clone(ctx);
        let id_menu = identity.to_string();
        let name_menu = display_name.to_string();
        let src_menu = source_channel_id.to_string();
        right_click.connect_pressed(move |_, _, x, y| {
            let Some(anchor) = row_weak.upgrade() else {
                return;
            };
            let menu_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
            menu_box.set_margin_start(6);
            menu_box.set_margin_end(6);
            menu_box.set_margin_top(6);
            menu_box.set_margin_bottom(6);
            let popover = gtk::Popover::new();
            popover.set_parent(&anchor);
            popover.set_has_arrow(false);
            popover.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));

            if !is_self {
                let dm_item =
                    make_overflow_menu_button(dm_action_label(ctx_menu.reader_locale), false);
                let pop_dm = popover.clone();
                let ctx_dm = Rc::clone(&ctx_menu);
                let id_dm = id_menu.clone();
                let name_dm = name_menu.clone();
                dm_item.connect_clicked(move |_| {
                    pop_dm.popdown();
                    open_direct_message_view(&ctx_dm, &id_dm, Some(&name_dm));
                });
                menu_box.append(&dm_item);
            }

            if can_move_anywhere {
                let move_item = make_overflow_menu_button("Move to Channel…", false);
                let a11y_label = format!("Move {name_menu} to channel");
                move_item.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
                let pop_m = popover.clone();
                let ctx_m = Rc::clone(&ctx_menu);
                let id_m = id_menu.clone();
                let name_m = name_menu.clone();
                let src_m = src_menu.clone();
                move_item.connect_clicked(move |_| {
                    pop_m.popdown();
                    open_move_participant_dialog(
                        &ctx_m,
                        id_m.clone(),
                        name_m.clone(),
                        src_m.clone(),
                    );
                });
                menu_box.append(&move_item);
            }

            popover.set_child(Some(&menu_box));
            popover.connect_closed(|p| {
                p.unparent();
            });
            popover.popup();
        });
        row.add_controller(right_click);
    }

    // Per-user audio settings popover button (0%-300% magnetic snap, local mute, split-out, reset).
    let popover_btn = gtk::MenuButton::new();
    popover_btn.set_icon_name("audio-volume-high-symbolic");
    popover_btn.add_css_class("flat");
    popover_btn.set_tooltip_text(Some("User audio settings"));
    let popover = build_user_audio_popover(ctx, identity, display_name, user_audio, snapshot);
    popover_btn.set_popover(Some(&popover));
    row.append(&popover_btn);

    (row, handles)
}

fn sync_sidebar_search_visibility(ctx: &Rc<UiContext>) {
    let show = ctx.search_state.borrow().should_show();
    let duration = if animations_enabled() { 180 } else { 0 };
    ctx.widgets
        .search_revealer
        .set_transition_duration(duration);
    ctx.widgets.search_revealer.set_reveal_child(show);
}

fn execute_participant_move_async(
    ctx: &Rc<UiContext>,
    source_channel_id: String,
    identity: String,
    target_channel_id: String,
    password: Option<String>,
) {
    let (client, scope, source_room_name, join_token, can_moderate, admin_token) =
        match ctx.session.lock() {
            Ok(guard) => {
                let Some(client) = guard.api_client() else {
                    return;
                };
                let source_room_name = guard
                    .flat_channels()
                    .iter()
                    .find(|e| e.channel.id == source_channel_id)
                    .map(|e| e.channel.room_name.clone())
                    .unwrap_or_default();
                let scope = MoveScopeGuard {
                    epoch: guard.connection_epoch(),
                    scope_gen: guard.session_scope_generation(),
                    server_key: guard.server_key(),
                    local_identity: guard.local_identity().map(str::to_string),
                    active_join_token: guard.active_join_token().map(str::to_string),
                };
                let join_token = scope.active_join_token.clone();
                let can_moderate = guard.can_moderate_participants();
                let admin_token = guard.admin_move_bearer_token().map(str::to_string);
                (
                    client,
                    scope,
                    source_room_name,
                    join_token,
                    can_moderate,
                    admin_token,
                )
            }
            Err(_) => return,
        };

    let pw_tx = ctx.move_password_tx.clone();
    spawn_background_task(ctx, move |session, tx| {
        let move_res = execute_participant_move_with_fallback(
            &client,
            &source_channel_id,
            &source_room_name,
            &identity,
            &target_channel_id,
            None,
            password.as_deref(),
            join_token.as_deref(),
            can_moderate,
            admin_token.as_deref(),
        );
        drop(password);

        match move_res {
            Ok(_) => {
                let meta = client
                    .list_channels_with_metadata(join_token.as_deref())
                    .ok();
                let presence = client.list_presence().ok();
                let snapshot = match session.lock() {
                    Ok(mut guard) => {
                        if !participant_move_scope_matches(&guard, &scope) {
                            return;
                        }
                        if let Some(m) = meta {
                            guard.apply_refreshed_channels(m.channels);
                            guard.set_channel_capabilities(m.capabilities);
                            guard.set_channel_node_routing(m.node_routing);
                            guard.set_channel_move_permissions(m.move_permissions);
                            guard.apply_channel_read_summaries(&m.read_summaries);
                        }
                        if let Some(p) = presence {
                            guard.apply_refreshed_presence(p);
                        }
                        guard.snapshot()
                    }
                    Err(_) => return,
                };
                let _ = tx.send(UiUpdate {
                    snapshot,
                    toast: Some(ToastMessage::plain(
                        "Participant moved",
                        "Moved participant to target channel.",
                        ToastSeverity::Info,
                    )),
                });
            }
            Err(err) => {
                let snapshot = match session.lock() {
                    Ok(guard) => {
                        if !participant_move_scope_matches(&guard, &scope) {
                            return;
                        }
                        guard.snapshot()
                    }
                    Err(_) => return,
                };
                if let Some(pw_err) = move_error_needs_password_prompt(&err) {
                    let _ = pw_tx.send(MovePasswordPrompt {
                        scope,
                        source_channel_id,
                        identity,
                        target_channel_id,
                        invalid_retry: pw_err == crate::api::ChannelPasswordError::Invalid,
                    });
                    return;
                }
                let _ = tx.send(UiUpdate {
                    snapshot,
                    toast: Some(ToastMessage::plain(
                        "Move failed",
                        describe_move_error(&err),
                        ToastSeverity::Error,
                    )),
                });
            }
        }
    });
}

fn open_move_participant_dialog(
    ctx: &Rc<UiContext>,
    identity: String,
    display_name: String,
    source_channel_id: String,
) {
    let win = adw::Window::builder()
        .transient_for(&ctx.widgets.window)
        .modal(true)
        .default_width(340)
        .default_height(400)
        .title(format!("Move {display_name}"))
        .build();

    let header = adw::HeaderBar::new();
    let cancel_btn = gtk::Button::with_label("Cancel");
    let win_cancel = win.clone();
    cancel_btn.connect_clicked(move |_| win_cancel.close());
    header.pack_start(&cancel_btn);

    let filter_entry = gtk::SearchEntry::new();
    filter_entry.set_placeholder_text(Some("Filter channels…"));
    filter_entry.add_css_class("mumbo-search-capsule");
    filter_entry.set_margin_start(12);
    filter_entry.set_margin_end(12);
    filter_entry.set_margin_top(8);
    filter_entry.set_margin_bottom(6);

    let list_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    list_box.set_margin_start(8);
    list_box.set_margin_end(8);
    list_box.set_margin_bottom(8);

    let scroll = gtk::ScrolledWindow::new();
    scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    scroll.set_vexpand(true);
    scroll.set_child(Some(&list_box));
    let move_list_fade_ref = list_box.downgrade();
    let move_scroll_fade = wrap_with_scroll_edge_fade(
        &scroll,
        ScrollEdgeOrientation::Vertical,
        Rc::new(move || {
            move_list_fade_ref
                .upgrade()
                .is_some_and(|b| b.first_child().is_some())
        }),
    );

    let populate = {
        let ctx_p = Rc::clone(ctx);
        let list_weak = list_box.downgrade();
        let win_p = win.clone();
        let id_p = identity.clone();
        let src_p = source_channel_id.clone();
        move |query: &str| {
            let Some(lb) = list_weak.upgrade() else {
                return;
            };
            while let Some(child) = lb.first_child() {
                lb.remove(&child);
            }
            let snap = ctx_p.latest_snapshot.borrow().clone();
            let q = query.trim().to_ascii_lowercase();
            for entry in &snap.flat_channels {
                let ch = &entry.channel;
                if !q.is_empty() && !ch.name.to_ascii_lowercase().contains(&q) {
                    continue;
                }
                let is_current = ch.id == src_p;
                let allowed = snap.can_move_participant(&id_p, &src_p, &ch.id);
                let btn = gtk::Button::new();
                btn.add_css_class("flat");
                btn.add_css_class("mumbo-menu-item");
                btn.set_sensitive(!is_current && allowed);

                let row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
                row.set_margin_start((entry.depth.min(6) as i32) * 12);
                let label_box = gtk::Box::new(gtk::Orientation::Vertical, 1);
                label_box.set_hexpand(true);
                let name = gtk::Label::new(Some(&ch.name));
                name.set_xalign(0.0);
                name.set_ellipsize(gtk::pango::EllipsizeMode::End);
                label_box.append(&name);
                if is_current {
                    let sub = gtk::Label::new(Some("Current channel"));
                    sub.add_css_class("caption");
                    sub.add_css_class("dim-label");
                    sub.set_xalign(0.0);
                    label_box.append(&sub);
                }
                row.append(&label_box);
                if ch.has_password {
                    let lock = gtk::Image::from_icon_name("changes-prevent-symbolic");
                    lock.set_pixel_size(13);
                    row.append(&lock);
                }
                btn.set_child(Some(&row));

                let ctx_c = Rc::clone(&ctx_p);
                let win_c = win_p.clone();
                let id_c = id_p.clone();
                let src_c = src_p.clone();
                let dst_c = ch.id.clone();
                let local_id = snap.local_identity.clone();
                btn.connect_clicked(move |_| {
                    win_c.close();
                    if local_id.as_deref() == Some(id_c.as_str()) {
                        initiate_channel_switch(&ctx_c, dst_c.clone());
                    } else {
                        execute_participant_move_async(
                            &ctx_c,
                            src_c.clone(),
                            id_c.clone(),
                            dst_c.clone(),
                            None,
                        );
                    }
                });
                lb.append(&btn);
            }
        }
    };
    populate("");
    filter_entry.connect_search_changed(move |entry| {
        populate(&entry.text());
    });

    let body = gtk::Box::new(gtk::Orientation::Vertical, 0);
    body.append(&filter_entry);
    body.append(&move_scroll_fade);

    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&body));
    win.set_content(Some(&toolbar));
    win.present();
}

fn open_move_password_dialog(
    ctx: &Rc<UiContext>,
    source_channel_id: String,
    identity: String,
    target_channel_id: String,
    invalid_retry: bool,
) {
    let win = adw::Window::builder()
        .transient_for(&ctx.widgets.window)
        .modal(true)
        .default_width(320)
        .title("Channel Password Required")
        .build();

    let body = gtk::Box::new(gtk::Orientation::Vertical, 12);
    body.set_margin_start(18);
    body.set_margin_end(18);
    body.set_margin_top(18);
    body.set_margin_bottom(18);

    let prompt = gtk::Label::new(Some(if invalid_retry {
        "Incorrect password. Enter the target channel password:"
    } else {
        "Enter the target channel password to move this participant:"
    }));
    prompt.set_wrap(true);
    prompt.set_xalign(0.0);
    body.append(&prompt);

    let pw_entry = gtk::PasswordEntry::new();
    pw_entry.set_show_peek_icon(true);
    pw_entry.update_property(&[gtk::accessible::Property::Label("Channel password")]);
    body.append(&pw_entry);

    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    actions.set_halign(gtk::Align::End);
    let cancel_btn = gtk::Button::with_label("Cancel");
    let win_cancel = win.clone();
    cancel_btn.connect_clicked(move |_| win_cancel.close());
    let move_btn = gtk::Button::with_label("Move");
    move_btn.add_css_class("suggested-action");
    let ctx_m = Rc::clone(ctx);
    let win_m = win.clone();
    let pw_m = pw_entry.clone();
    move_btn.connect_clicked(move |_| {
        let entered = pw_m.text().to_string();
        pw_m.set_text("");
        win_m.close();
        if entered.is_empty() {
            return;
        }
        execute_participant_move_async(
            &ctx_m,
            source_channel_id.clone(),
            identity.clone(),
            target_channel_id.clone(),
            Some(entered),
        );
    });
    actions.append(&cancel_btn);
    actions.append(&move_btn);
    body.append(&actions);
    win.set_content(Some(&body));
    win.present();
}

fn build_user_audio_popover(
    ctx: &Rc<UiContext>,
    identity: &str,
    display_name: &str,
    setting: crate::state::UserAudioSetting,
    snapshot: &SessionSnapshot,
) -> gtk::Popover {
    let pop = gtk::Popover::new();
    let body = gtk::Box::new(gtk::Orientation::Vertical, 12);
    body.set_margin_start(14);
    body.set_margin_end(14);
    body.set_margin_top(14);
    body.set_margin_bottom(14);
    body.set_width_request(280);

    let title = gtk::Label::new(Some(display_name));
    title.add_css_class("heading");
    title.set_xalign(0.0);
    body.append(&title);

    let vol_header = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    let vol_lbl = gtk::Label::new(Some("Volume"));
    vol_lbl.set_xalign(0.0);
    vol_lbl.set_hexpand(true);
    let vol_val = gtk::Label::new(Some(&format_volume_percent(setting.volume)));
    vol_val.add_css_class("numeric");
    vol_header.append(&vol_lbl);
    vol_header.append(&vol_val);
    body.append(&vol_header);

    let vol_scale =
        gtk::Scale::with_range(gtk::Orientation::Horizontal, 0.0, USER_VOLUME_MAX, 0.01);
    vol_scale.clear_marks();
    vol_scale.set_round_digits(2);
    vol_scale.set_draw_value(false);
    vol_scale.set_value(setting.volume);
    body.append(&vol_scale);

    let mute_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    let mute_lbl = gtk::Label::new(Some("Local Mute"));
    mute_lbl.set_xalign(0.0);
    mute_lbl.set_hexpand(true);
    let mute_switch = gtk::Switch::new();
    mute_switch.set_active(setting.muted);
    mute_row.append(&mute_lbl);
    mute_row.append(&mute_switch);
    body.append(&mute_row);

    let is_self = snapshot.local_identity.as_deref() == Some(identity)
        || snapshot.active_join_token_identity.as_deref() == Some(identity);
    let audio_mix_widgets = if is_self {
        None
    } else {
        body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        let widgets = build_per_user_audio_mix_widgets(ctx, identity, snapshot);
        body.append(&widgets.root);
        Some(widgets)
    };

    let reset_btn = gtk::Button::with_label("Reset to 100%");
    body.append(&reset_btn);

    let syncing = Rc::new(Cell::new(false));
    let ctx_v = Rc::clone(ctx);
    let id_v = identity.to_string();
    let val_lbl = vol_val.clone();
    let sync_v = Rc::clone(&syncing);
    vol_scale.connect_value_changed(move |scale| {
        if sync_v.get() {
            return;
        }
        let rounded = round_to_centi(scale.value());
        let snapped = if let Ok(mut guard) = ctx_v.session.lock() {
            let s = guard.set_user_volume(&id_v, rounded);
            let snap = guard.snapshot();
            drop(guard);
            *ctx_v.latest_snapshot.borrow_mut() = snap;
            drive_audio_mix_sync(&ctx_v);
            s
        } else {
            return;
        };
        if (snapped - scale.value()).abs() > 1e-4 {
            sync_v.set(true);
            scale.set_value(snapped);
            sync_v.set(false);
        }
        val_lbl.set_text(&format_volume_percent(snapped));
    });

    let ctx_m = Rc::clone(ctx);
    let id_m = identity.to_string();
    let sync_m = Rc::clone(&syncing);
    mute_switch.connect_active_notify(move |sw| {
        if sync_m.get() {
            return;
        }
        if let Ok(mut guard) = ctx_m.session.lock() {
            guard.set_user_muted(&id_m, sw.is_active());
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_m, snap);
            drive_audio_mix_sync(&ctx_m);
        }
    });

    let ctx_r = Rc::clone(ctx);
    let id_r = identity.to_string();
    let pop_r = pop.clone();
    reset_btn.connect_clicked(move |_| {
        if let Ok(mut guard) = ctx_r.session.lock() {
            guard.reset_user_audio_setting(&id_r);
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(&ctx_r, snap);
            drive_audio_mix_sync(&ctx_r);
        }
        pop_r.popdown();
    });

    let ctx_show = Rc::clone(ctx);
    let id_show = identity.to_string();
    let scale_show = vol_scale.clone();
    let val_show = vol_val.clone();
    let mute_show = mute_switch.clone();
    let sync_show = Rc::clone(&syncing);
    let mix_show_opt = audio_mix_widgets.clone();
    pop.connect_show(move |_| {
        let snap = ctx_show.latest_snapshot.borrow().clone();
        let current = snap.user_audio_setting(&id_show);
        sync_show.set(true);
        if (scale_show.value() - current.volume).abs() > 1e-4 {
            scale_show.set_value(current.volume);
        }
        val_show.set_text(&format_volume_percent(current.volume));
        if mute_show.is_active() != current.muted {
            mute_show.set_active(current.muted);
        }
        sync_show.set(false);
        if let Some(ref mix_show) = mix_show_opt {
            refresh_per_user_audio_mix_widgets(&ctx_show, mix_show, &id_show, &snap);
            *ctx_show.active_user_audio_popover.borrow_mut() =
                Some((id_show.clone(), mix_show.clone()));
        }
    });

    if audio_mix_widgets.is_some() {
        let ctx_hide = Rc::clone(ctx);
        let id_hide = identity.to_string();
        pop.connect_closed(move |_| {
            let should_clear = ctx_hide
                .active_user_audio_popover
                .borrow()
                .as_ref()
                .is_some_and(|(id, _)| id == &id_hide);
            if should_clear {
                *ctx_hide.active_user_audio_popover.borrow_mut() = None;
            }
        });
    }

    body.add_css_class("mumbo-liquid-glass-popover");
    let audio_popover_glass =
        MumboGlassSurface::new(&body, POPOVER_CORNER_RADIUS, TIER2_BLUR_RADIUS_PX);
    pop.set_child(Some(&audio_popover_glass));
    pop
}

#[allow(clippy::too_many_arguments)]
fn build_timeline_render_keys(
    snapshot: &SessionSnapshot,
    timeline: &[ChannelMessage],
    positions: &[BubblePosition],
    is_dm_view: bool,
    watermarks: &HashMap<String, Vec<ReadCursor>>,
    latest_read_outgoing_idx: Option<usize>,
    latest_read_dm_outgoing_idx: Option<usize>,
    locale: ReaderLocale,
) -> Vec<TimelineRenderKey> {
    let mut keys = Vec::with_capacity(timeline.len());
    let mut prev: Option<&ChannelMessage> = None;
    let mut prev_non_system: Option<&ChannelMessage> = None;
    for (idx, msg) in timeline.iter().enumerate() {
        let valid_ids: Vec<String> = msg
            .attachment_ids
            .iter()
            .filter(|id| is_valid_attachment_id(id))
            .cloned()
            .collect();
        let position = positions
            .get(idx)
            .copied()
            .unwrap_or(BubblePosition::Single);
        let show_time_separator =
            !msg.is_system && should_show_time_separator(prev_non_system, msg);
        let show_header = should_render_sender_header_for_context(prev, msg, is_dm_view);
        let shows_tail = if msg.is_system || msg.deleted_at.is_some() {
            false
        } else if !msg.body.is_empty() {
            position.shows_text_tail()
        } else {
            valid_ids.len() == 1 && position.shows_image_tail(true)
        };
        let reactions_sig = if msg.is_system || msg.deleted_at.is_some() || msg.reactions.is_empty()
        {
            String::new()
        } else {
            msg.reactions
                .iter()
                .map(|r| format!("{}:{}:{}", r.emoji, r.count, u8::from(r.reacted_by_me)))
                .collect::<Vec<_>>()
                .join("|")
        };
        let (
            delivery_caption,
            watermark_sig,
            show_inline_watermark_summary,
            is_dm_read,
            dm_receipt_sig,
        ) = if msg.is_system {
            (None, String::new(), false, false, String::new())
        } else if msg.is_direct {
            let show_dm_read = msg.is_local && latest_read_dm_outgoing_idx == Some(idx);
            if show_dm_read {
                let sig = msg
                    .direct_peer
                    .as_deref()
                    .and_then(|peer| snapshot.direct_peer_receipts.get(peer))
                    .map(|r| {
                        format!(
                            "{}|{}|{}|{:?}|{:?}",
                            r.identity,
                            r.display_name.as_deref().unwrap_or(""),
                            r.updated_at.as_deref().unwrap_or(""),
                            r.has_avatar,
                            r.avatar_etag
                        )
                    })
                    .unwrap_or_default();
                (None, String::new(), false, true, sig)
            } else if msg.is_local {
                let reader_count = snapshot.channel_read_cursor_summary(&msg.channel_id, msg);
                let cap =
                    resolve_delivery_caption_with_receipts(timeline, idx, false, reader_count)
                        .label();
                (cap, String::new(), false, false, String::new())
            } else {
                (None, String::new(), false, false, String::new())
            }
        } else {
            let wm_readers: &[ReadCursor] = if is_dm_view {
                &[]
            } else {
                msg.server_id
                    .as_deref()
                    .and_then(|sid| watermarks.get(sid))
                    .map(Vec::as_slice)
                    .unwrap_or(&[])
            };
            if !wm_readers.is_empty() {
                let refs: Vec<&ReadCursor> = wm_readers.iter().collect();
                let summary = format_reader_summary_localized(&refs, 2, locale).unwrap_or_default();
                let ids = wm_readers
                    .iter()
                    .map(|r| format!("{}:{:?}:{:?}", r.identity, r.has_avatar, r.avatar_etag))
                    .collect::<Vec<_>>()
                    .join(",");
                (
                    None,
                    format!("{ids}|{summary}"),
                    latest_read_outgoing_idx == Some(idx),
                    false,
                    String::new(),
                )
            } else {
                let reader_count = snapshot.channel_read_cursor_summary(&msg.channel_id, msg);
                let cap =
                    resolve_delivery_caption_with_receipts(timeline, idx, false, reader_count)
                        .label();
                (cap, String::new(), false, false, String::new())
            }
        };
        keys.push(TimelineRenderKey {
            structural: TimelineRowStructuralKey {
                id: msg.id,
                server_id: msg.server_id.clone(),
                is_system: msg.is_system,
                is_local: msg.is_local,
                is_direct: msg.is_direct,
                sender_identity: msg.sender_identity.clone(),
                sender_display_name_hash: stable_text_hash(&msg.sender_display_name),
                body_hash: stable_text_hash(&msg.body),
                attachment_ids: valid_ids,
                timestamp_label: msg.timestamp_label.clone(),
                show_header,
                show_time_separator,
                reply_to_id: msg.reply_to_id.clone(),
                edited_at: msg.edited_at.clone(),
                deleted_at: msg.deleted_at.clone(),
            },
            position,
            shows_tail,
            reactions_sig,
            delivery_caption,
            watermark_sig,
            show_inline_watermark_summary,
            is_dm_read,
            dm_receipt_sig,
        });
        prev = Some(msg);
        if !msg.is_system {
            prev_non_system = Some(msg);
        }
    }
    keys
}

#[allow(clippy::too_many_arguments)]
fn build_message_media_group(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    msg: &ChannelMessage,
    valid_ids: Vec<String>,
    position: BubblePosition,
    is_rtl: bool,
    reduced_motion: bool,
    is_new_msg: bool,
    locale: ReaderLocale,
) -> gtk::Widget {
    let is_zh_hans = matches!(locale, ReaderLocale::ZhHans);
    let is_voice_active = snapshot.is_voice_connected();
    let is_deafened = snapshot.is_deafened;
    let is_e2ee = snapshot.active_direct_target.is_none()
        && snapshot
            .selected_channel_id
            .as_deref()
            .is_some_and(|ch| snapshot.channel_is_e2ee(ch));
    let retention_seconds = snapshot.attachment_retention_seconds();
    let (server_url, identity, api_client, bearer_token, metadata) = match ctx.session.lock() {
        Ok(guard) => {
            let url = guard
                .active_bookmark()
                .map(|b| b.base_url.clone())
                .unwrap_or_default();
            let id = guard.effective_local_identity().unwrap_or("").to_string();
            (
                url,
                id,
                guard.api_client(),
                guard.active_join_token().map(str::to_string),
                guard.attachment_metadata_map(),
            )
        }
        Err(_) => (String::new(), String::new(), None, None, HashMap::new()),
    };
    let ctx_open = Rc::clone(ctx);
    let on_open: crate::photo_stack::OpenGalleryFn = Rc::new(move |req: GalleryOpenRequest| {
        let (
            url,
            id,
            client,
            token,
            meta,
            open_voice_active,
            open_deafened,
            open_e2ee,
            open_retention,
        ) = match ctx_open.session.lock() {
            Ok(guard) => {
                let u = guard
                    .active_bookmark()
                    .map(|b| b.base_url.clone())
                    .unwrap_or_default();
                let i = guard.effective_local_identity().unwrap_or("").to_string();
                let snap = guard.snapshot();
                let ch_e2ee = snap.active_direct_target.is_none()
                    && snap
                        .selected_channel_id
                        .as_deref()
                        .is_some_and(|ch| snap.channel_is_e2ee(ch));
                (
                    u,
                    i,
                    guard.api_client(),
                    guard.active_join_token().map(str::to_string),
                    guard.attachment_metadata_map(),
                    guard.is_voice_connected(),
                    guard.is_deafened(),
                    ch_e2ee,
                    guard.attachment_retention_seconds(),
                )
            }
            Err(_) => return,
        };
        present_gallery(
            &ctx_open.widgets.window,
            GalleryOptions {
                server_url: url,
                identity: id,
                attachment_ids: req.attachment_ids,
                initial_index: req.initial_index,
                metadata: meta,
                cache: Arc::clone(&ctx_open.attachment_cache),
                api_client: client,
                bearer_token: token,
                origin_rect: req.origin_rect,
                origin_fills_bounds: req.origin_fills_bounds,
                bounds_registry: Some(Rc::clone(&ctx_open.quick_look_bounds)),
                reduced_motion: !animations_enabled(),
                is_voice_active: open_voice_active,
                is_deafened: open_deafened,
                is_e2ee: open_e2ee,
                is_zh_hans,
                attachment_retention_seconds: open_retention,
                return_focus_widget: req.return_focus_widget,
            },
            || {},
        );
    });
    let show_single_image_tail =
        valid_ids.len() == 1 && position.shows_image_tail(msg.body.is_empty());
    let is_multi_stack = valid_ids.len() >= 2;
    let lock_slot = Rc::clone(&ctx.photo_stack_interaction_lock);
    let ctx_height = Rc::clone(ctx);
    let on_context_menu: Option<crate::photo_stack::MediaContextMenuHandler> =
        if !msg.is_system && msg.deleted_at.is_none() {
            let ctx_menu = Rc::clone(ctx);
            let msg_menu = msg.clone();
            let target_menu = inspected_target_for_message(msg);
            Some(Rc::new(move |req: MediaContextMenuRequest| {
                let anchor = req.anchor.clone();
                let x = req.x;
                let y = req.y;
                present_unified_message_context_menu(
                    &ctx_menu,
                    &anchor,
                    x,
                    y,
                    &msg_menu,
                    target_menu.clone(),
                    None,
                    Some(req),
                    locale,
                );
            }))
        } else {
            None
        };
    let media_group = build_media_group(
        &ctx.widgets.window,
        PhotoStackOptions {
            server_url,
            identity,
            attachment_ids: valid_ids,
            metadata,
            cache: Arc::clone(&ctx.attachment_cache),
            texture_cache: ctx.texture_cache.clone(),
            api_client,
            bearer_token,
            is_outgoing: msg.is_local,
            show_single_image_tail,
            is_rtl,
            reduced_motion,
            is_voice_active,
            is_deafened,
            is_e2ee,
            is_zh_hans,
            attachment_retention_seconds: retention_seconds,
            bounds_registry: Some(Rc::clone(&ctx.quick_look_bounds)),
            viewport_weak: Some(
                ctx.widgets
                    .messages_scroll
                    .clone()
                    .upcast::<gtk::Widget>()
                    .downgrade(),
            ),
            on_drag_active: Some(Rc::new(move |active| {
                lock_slot.set(active);
            })),
            on_height_change: Some(Rc::new(move |card, delta| {
                compensate_media_height_change(&ctx_height, card, delta);
            })),
            on_context_menu,
        },
        on_open,
    );
    media_group.add_css_class("mumbo-msg-highlight-target");
    if is_multi_stack {
        ctx.active_photo_stack_widgets
            .borrow_mut()
            .push(media_group.clone().upcast::<gtk::Widget>().downgrade());
    }
    if !show_single_image_tail {
        if msg.is_local {
            media_group.set_margin_end(TAIL_WIDTH);
        } else {
            media_group.set_margin_start(TAIL_WIDTH);
        }
    }
    if !msg.is_system && msg.deleted_at.is_none() {
        attach_media_read_by_context_menu(
            ctx,
            &media_group,
            msg.clone(),
            inspected_target_for_message(msg),
            locale,
        );
    }
    if is_new_msg && msg.body.is_empty() {
        media_group.add_css_class(if msg.is_local {
            "mumbo-msg-enter-outgoing"
        } else {
            "mumbo-msg-enter-incoming"
        });
    }
    media_group.upcast()
}

#[allow(clippy::too_many_arguments)]
fn build_message_footer(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    timeline: &[ChannelMessage],
    idx: usize,
    msg: &ChannelMessage,
    watermarks: &HashMap<String, Vec<ReadCursor>>,
    latest_read_outgoing_idx: Option<usize>,
    latest_read_dm_outgoing_idx: Option<usize>,
    locale: ReaderLocale,
) -> Option<gtk::Widget> {
    let target_opt = inspected_target_for_message(msg);
    if msg.is_direct {
        let show_dm_read = msg.is_local && latest_read_dm_outgoing_idx == Some(idx);
        if show_dm_read {
            if let (Some(peer), Some(target)) = (msg.direct_peer.as_deref(), target_opt) {
                if let Some(receipt) = snapshot.direct_peer_receipts.get(peer) {
                    let display_name = snapshot.resolved_reader_display_name(
                        &msg.channel_id,
                        &receipt.identity,
                        receipt.display_name.as_deref(),
                    );
                    let time_hhmm = format_read_timestamp_local_hhmm(receipt.updated_at.as_deref());
                    let dm_label = format_dm_receipt_label(time_hhmm.as_deref(), locale);
                    let row = gtk::Box::new(gtk::Orientation::Horizontal, 5);
                    row.set_valign(gtk::Align::Center);
                    let avatar = build_reader_avatar_widget(
                        ctx,
                        snapshot,
                        &receipt.identity,
                        &display_name,
                        receipt.has_avatar,
                        receipt.avatar_etag.as_deref(),
                        MINI_AVATAR_SIZE,
                        true,
                    );
                    let lbl = gtk::Label::new(Some(&dm_label));
                    lbl.add_css_class("mumbo-reader-summary-label");
                    lbl.set_valign(gtk::Align::Center);
                    row.append(&avatar);
                    row.append(&lbl);

                    let btn = gtk::Button::new();
                    btn.add_css_class("flat");
                    btn.add_css_class("mumbo-reader-receipt-btn");
                    btn.set_child(Some(&row));
                    btn.set_tooltip_text(Some(inspector_hint_label(locale)));
                    let a11y_label = format!("{display_name}, {dm_label}");
                    btn.update_property(&[gtk::accessible::Property::Label(&a11y_label)]);
                    btn.set_halign(gtk::Align::End);
                    btn.set_margin_end(TAIL_WIDTH);
                    wire_reader_receipt_button(ctx, &btn, target);
                    return Some(btn.upcast());
                }
            }
        } else if msg.is_local {
            let reader_count = snapshot.channel_read_cursor_summary(&msg.channel_id, msg);
            if let Some(caption_text) =
                resolve_delivery_caption_with_receipts(timeline, idx, false, reader_count).label()
            {
                let caption = gtk::Label::new(Some(&caption_text));
                caption.add_css_class("mumbo-delivery-caption");
                caption.set_halign(gtk::Align::End);
                caption.set_margin_end(TAIL_WIDTH);
                return Some(caption.upcast());
            }
        }
        None
    } else {
        let wm_readers: &[ReadCursor] = msg
            .server_id
            .as_deref()
            .and_then(|sid| watermarks.get(sid))
            .map(Vec::as_slice)
            .unwrap_or(&[]);
        if !wm_readers.is_empty() {
            if let Some(target) = target_opt {
                let refs: Vec<&ReadCursor> = wm_readers.iter().collect();
                let summary_text = format_reader_summary_localized(&refs, 2, locale);
                let stack = build_reader_avatar_stack(ctx, snapshot, wm_readers, locale);
                let show_inline = latest_read_outgoing_idx == Some(idx);

                let content = gtk::Box::new(gtk::Orientation::Horizontal, 6);
                content.set_valign(gtk::Align::Center);
                content.append(&stack);
                if show_inline {
                    if let Some(ref text) = summary_text {
                        let lbl = gtk::Label::new(Some(text));
                        lbl.add_css_class("mumbo-reader-summary-label");
                        lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
                        lbl.set_single_line_mode(true);
                        lbl.set_valign(gtk::Align::Center);
                        content.append(&lbl);
                    }
                }

                let btn = gtk::Button::new();
                btn.add_css_class("flat");
                btn.add_css_class("mumbo-reader-receipt-btn");
                btn.set_child(Some(&content));
                btn.set_tooltip_text(Some(inspector_hint_label(locale)));
                if let Some(ref text) = summary_text {
                    btn.update_property(&[gtk::accessible::Property::Label(text)]);
                }
                btn.set_halign(if msg.is_local {
                    gtk::Align::End
                } else {
                    gtk::Align::Start
                });
                if msg.is_local {
                    btn.set_margin_end(TAIL_WIDTH);
                } else {
                    btn.set_margin_start(TAIL_WIDTH);
                }
                wire_reader_receipt_button(ctx, &btn, target);
                return Some(btn.upcast());
            }
            None
        } else {
            let reader_count = snapshot.channel_read_cursor_summary(&msg.channel_id, msg);
            if let Some(caption_text) =
                resolve_delivery_caption_with_receipts(timeline, idx, false, reader_count).label()
            {
                let caption = gtk::Label::new(Some(&caption_text));
                caption.add_css_class("mumbo-delivery-caption");
                caption.set_halign(gtk::Align::End);
                caption.set_margin_end(TAIL_WIDTH);
                return Some(caption.upcast());
            }
            None
        }
    }
}

fn build_sender_header_widget(
    ctx: &Rc<UiContext>,
    local_identity: Option<&str>,
    msg: &ChannelMessage,
    is_sticky: bool,
) -> gtk::Widget {
    if msg.is_direct {
        let header_text = format_pm_sender_header_label(
            msg.is_local,
            msg.direct_peer.as_deref(),
            &msg.sender_display_name,
        );
        let header = gtk::Label::new(Some(&header_text));
        header.add_css_class("mumbo-sender-pill");
        header.add_css_class("mumbo-sender-pill-pm");
        if is_sticky {
            header.add_css_class("mumbo-sticky-sender-pill");
        }
        header.set_halign(if msg.is_local {
            gtk::Align::End
        } else {
            gtk::Align::Start
        });
        if !is_sticky {
            if msg.is_local {
                header.set_margin_end(TAIL_WIDTH);
            } else {
                header.set_margin_start(TAIL_WIDTH);
            }
        }
        return header.upcast();
    }

    let metrics = default_sender_pill_metrics();
    let avatar_px = metrics.avatar_diameter.round() as i32;
    let pill = gtk::Box::new(gtk::Orientation::Horizontal, 6);

    let initial = msg
        .sender_display_name
        .trim()
        .chars()
        .next()
        .map(|c| c.to_uppercase().to_string())
        .unwrap_or_else(|| "?".to_string());
    let avatar_badge = gtk::Label::new(Some(&initial));
    avatar_badge.set_size_request(avatar_px, avatar_px);
    avatar_badge.set_valign(gtk::Align::Center);
    avatar_badge.set_halign(gtk::Align::Center);
    avatar_badge.add_css_class("mumbo-sender-avatar");
    if msg.is_local {
        avatar_badge.add_css_class("mumbo-sender-avatar-local");
    }

    let name_lbl = gtk::Label::new(Some(&msg.sender_display_name));
    name_lbl.set_valign(gtk::Align::Center);
    if msg.is_local {
        name_lbl.add_css_class("mumbo-sender-name-local");
    }

    if msg.is_local {
        pill.append(&name_lbl);
        pill.append(&avatar_badge);
    } else {
        pill.append(&avatar_badge);
        pill.append(&name_lbl);
    }

    let pill_btn = gtk::Button::new();
    pill_btn.add_css_class("flat");
    pill_btn.add_css_class("mumbo-sender-pill");
    pill_btn.add_css_class("mumbo-sender-pill-btn");
    if is_sticky {
        pill_btn.add_css_class("mumbo-sticky-sender-pill");
    }
    if msg.is_local {
        pill_btn.add_css_class("mumbo-sender-pill-local");
    }
    pill_btn.set_halign(if msg.is_local {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });
    if !is_sticky {
        if msg.is_local {
            pill_btn.set_margin_end(TAIL_WIDTH);
        } else {
            pill_btn.set_margin_start(TAIL_WIDTH);
        }
    }
    pill_btn.set_tooltip_text(Some("View user profile"));
    pill_btn.set_child(Some(&pill));
    let ctx_prof = Rc::clone(ctx);
    let sender_id = msg.sender_identity.clone();
    let sender_name = msg.sender_display_name.clone();
    pill_btn.connect_clicked(move |btn| {
        present_user_profile_popover(&ctx_prof, btn, &sender_id, &sender_name);
        if is_sticky {
            ctx_prof.profile_popover_is_sticky.set(true);
        }
    });
    if !msg.is_local && local_identity != Some(msg.sender_identity.as_str()) {
        attach_sender_dm_context_menu(
            ctx,
            &pill_btn,
            &msg.sender_identity,
            &msg.sender_display_name,
        );
    }
    pill_btn.upcast()
}

fn clear_sticky_sender_header(ctx: &Rc<UiContext>) {
    let (slot, prev_inline) = {
        let mut st = ctx.sticky_sender_state.borrow_mut();
        st.active_group_key = None;
        st.rounded_offset_px = None;
        (st.slot.take(), st.pinned_inline_header.take())
    };
    if ctx.profile_popover_is_sticky.get() {
        close_profile_popover(ctx);
    }
    if let Some(prev) = prev_inline.and_then(|w| w.upgrade()) {
        prev.set_opacity(1.0);
    }
    if let Some(old_slot) = slot {
        ctx.widgets.sticky_sender_fixed.remove(&old_slot);
    }
    ctx.widgets.sticky_sender_fixed.set_visible(false);
}

fn apply_sticky_slot_transform(fixed: &gtk::Fixed, slot: &gtk::Box, rounded_px: i32) {
    if rounded_px == 0 {
        fixed.set_child_transform(slot, None);
    } else {
        let transform =
            gsk::Transform::new().translate(&graphene::Point::new(0.0, rounded_px as f32));
        fixed.set_child_transform(slot, Some(&transform));
    }
}

fn sync_sticky_sender_header(ctx: &Rc<UiContext>) {
    let scroll = &ctx.widgets.messages_scroll;
    if !scroll.is_mapped() {
        clear_sticky_sender_header(ctx);
        return;
    }

    struct StickyCandidateMeta {
        header: gtk::Widget,
        msg: ChannelMessage,
    }

    let mut groups: Vec<StickySenderHeaderGroup> = Vec::new();
    let mut metas: Vec<StickyCandidateMeta> = Vec::new();
    {
        let cache = ctx.timeline_cache.borrow();
        let mut open_idx: Option<usize> = None;
        for (key, row) in cache.keys.iter().zip(cache.rows.iter()) {
            if key.structural.is_system {
                open_idx = None;
                continue;
            }
            if let (Some(header), Some(group_key), Some(header_msg)) =
                (&row.header, &row.group_key, &row.header_msg)
            {
                open_idx = None;
                let (Some(hb), Some(gb)) = (
                    header.compute_bounds(scroll),
                    row.group.as_ref().and_then(|g| g.compute_bounds(scroll)),
                ) else {
                    continue;
                };
                let header_height = f64::from(hb.height());
                let group_min_y = f64::from(hb.y());
                let group_max_y = f64::from(gb.y() + gb.height());
                if header_height <= 0.0
                    || !header_height.is_finite()
                    || !group_min_y.is_finite()
                    || !group_max_y.is_finite()
                {
                    continue;
                }
                open_idx = Some(groups.len());
                groups.push(StickySenderHeaderGroup {
                    group_key: group_key.clone(),
                    group_min_y,
                    group_max_y,
                    header_height,
                });
                metas.push(StickyCandidateMeta {
                    header: header.clone(),
                    msg: header_msg.clone(),
                });
            } else if !key.structural.show_header
                && !key.structural.show_time_separator
                && matches!(key.position, BubblePosition::Middle | BubblePosition::Last)
            {
                if let (Some(idx), Some(gb)) = (
                    open_idx,
                    row.group.as_ref().and_then(|g| g.compute_bounds(scroll)),
                ) {
                    let bottom = f64::from(gb.y() + gb.height());
                    if bottom.is_finite() {
                        groups[idx].group_max_y = groups[idx].group_max_y.max(bottom);
                    }
                }
            } else {
                open_idx = None;
            }
        }
    }

    let Some(state) = StickySenderHeaderCalculator::compute(&groups, STICKY_HEADER_TOP_INSET_PX)
    else {
        clear_sticky_sender_header(ctx);
        return;
    };
    let Some(selected_idx) = groups
        .iter()
        .position(|g| g.group_key == state.active_group_key)
    else {
        clear_sticky_sender_header(ctx);
        return;
    };
    let rounded_px = StickySenderHeaderCalculator::rounded_offset_px(state.offset_y);
    let candidate = &metas[selected_idx];

    let (key_changed, needs_offset_update, existing_slot, prev_inline) = {
        let st = ctx.sticky_sender_state.borrow();
        let same_key = st.active_group_key.as_deref() == Some(state.active_group_key.as_str())
            && st.slot.is_some();
        (
            !same_key,
            st.rounded_offset_px != Some(rounded_px),
            st.slot.clone(),
            st.pinned_inline_header.clone(),
        )
    };

    if !key_changed {
        if let Some(slot) = existing_slot {
            if needs_offset_update {
                apply_sticky_slot_transform(&ctx.widgets.sticky_sender_fixed, &slot, rounded_px);
                ctx.sticky_sender_state.borrow_mut().rounded_offset_px = Some(rounded_px);
            }
        }
        if prev_inline.and_then(|w| w.upgrade()).as_ref() != Some(&candidate.header) {
            let old = ctx
                .sticky_sender_state
                .borrow_mut()
                .pinned_inline_header
                .replace(candidate.header.downgrade());
            if let Some(prev) = old.and_then(|w| w.upgrade()) {
                prev.set_opacity(1.0);
            }
            candidate.header.set_opacity(0.0);
        }
        return;
    }

    if ctx.profile_popover_is_sticky.get() {
        close_profile_popover(ctx);
    }
    let old_slot = {
        let mut st = ctx.sticky_sender_state.borrow_mut();
        st.slot.take()
    };
    if let Some(prev) = prev_inline.and_then(|w| w.upgrade()) {
        prev.set_opacity(1.0);
    }
    if let Some(old) = old_slot {
        ctx.widgets.sticky_sender_fixed.remove(&old);
    }

    let local_identity = ctx.latest_snapshot.borrow().local_identity.clone();
    let pill = build_sender_header_widget(ctx, local_identity.as_deref(), &candidate.msg, true);
    if animations_enabled() {
        pill.add_css_class("mumbo-sticky-pill-enter");
    }
    pill.set_margin_start(STICKY_SHADOW_MARGIN_X);
    pill.set_margin_end(STICKY_SHADOW_MARGIN_X);
    pill.set_margin_top(STICKY_SHADOW_MARGIN_TOP);
    pill.set_margin_bottom(STICKY_SHADOW_MARGIN_BOTTOM);

    let slot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    slot.append(&pill);

    let fixed = &ctx.widgets.sticky_sender_fixed;
    if candidate.msg.is_local {
        fixed.set_halign(gtk::Align::End);
        fixed.set_margin_start(0);
        fixed.set_margin_end(STICKY_EDGE_MARGIN_PX);
    } else {
        fixed.set_halign(gtk::Align::Start);
        fixed.set_margin_start(STICKY_EDGE_MARGIN_PX);
        fixed.set_margin_end(0);
    }
    fixed.put(&slot, 0.0, 0.0);
    apply_sticky_slot_transform(fixed, &slot, rounded_px);
    candidate.header.set_opacity(0.0);
    fixed.set_visible(true);

    let mut st = ctx.sticky_sender_state.borrow_mut();
    st.active_group_key = Some(state.active_group_key);
    st.rounded_offset_px = Some(rounded_px);
    st.slot = Some(slot);
    st.pinned_inline_header = Some(candidate.header.downgrade());
}

#[allow(clippy::too_many_arguments)]
fn build_timeline_row(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    timeline: &[ChannelMessage],
    idx: usize,
    msg: &ChannelMessage,
    key: &TimelineRenderKey,
    watermarks: &HashMap<String, Vec<ReadCursor>>,
    latest_read_outgoing_idx: Option<usize>,
    latest_read_dm_outgoing_idx: Option<usize>,
    is_dark: bool,
    is_rtl: bool,
    reduced_motion: bool,
    is_new_msg: bool,
    locale: ReaderLocale,
) -> TimelineRowHandles {
    if msg.is_system {
        let pill = gtk::Label::new(Some(&msg.body));
        pill.add_css_class("mumbo-system-pill");
        pill.set_halign(gtk::Align::Center);
        pill.set_wrap(true);
        ctx.widgets.messages_box.append(&pill);
        return TimelineRowHandles {
            leading: Some(pill.upcast()),
            header: None,
            group_key: None,
            header_msg: None,
            group: None,
            bubble_row: None,
            media_group: None,
            reactions_row: None,
            footer: None,
        };
    }

    let mut leading = None;
    if key.structural.show_time_separator {
        let sep_text = format_time_separator_label(&msg.timestamp_label);
        if !sep_text.is_empty() {
            let sep = gtk::Label::new(Some(&sep_text));
            sep.add_css_class("mumbo-time-separator");
            sep.set_halign(gtk::Align::Center);
            ctx.widgets.messages_box.append(&sep);
            leading = Some(sep.upcast());
        }
    }

    let group = gtk::Box::new(gtk::Orientation::Vertical, 3);
    group.set_halign(if msg.is_local {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });
    if msg.is_local {
        group.set_margin_start(48);
    } else {
        group.set_margin_end(48);
    }

    let (header, group_key, header_msg) = if key.structural.show_header {
        let widget =
            build_sender_header_widget(ctx, snapshot.local_identity.as_deref(), msg, false);
        group.append(&widget);
        (
            Some(widget),
            Some(format!("grp-{}-{}", msg.id, msg.sender_identity)),
            Some(msg.clone()),
        )
    } else {
        (None, None, None)
    };

    if msg.deleted_at.is_some() {
        let tomb = gtk::Label::new(Some(deleted_tombstone_label(locale)));
        tomb.add_css_class("mumbo-msg-tombstone");
        tomb.set_halign(if msg.is_local {
            gtk::Align::End
        } else {
            gtk::Align::Start
        });
        if msg.is_local {
            tomb.set_margin_end(TAIL_WIDTH);
        } else {
            tomb.set_margin_start(TAIL_WIDTH);
        }
        group.append(&tomb);
        let footer = build_message_footer(
            ctx,
            snapshot,
            timeline,
            idx,
            msg,
            watermarks,
            latest_read_outgoing_idx,
            latest_read_dm_outgoing_idx,
            locale,
        );
        if let Some(ref f) = footer {
            group.append(f);
        }
        ctx.widgets.messages_box.append(&group);
        return TimelineRowHandles {
            leading,
            header,
            group_key,
            header_msg,
            group: Some(group),
            bubble_row: Some(tomb.upcast()),
            media_group: None,
            reactions_row: None,
            footer,
        };
    }

    if let Some(quote) = build_reply_quote_widget(ctx, timeline, msg, locale) {
        group.append(&quote);
    }

    let valid_ids = key.structural.attachment_ids.clone();
    // Attachments sit above the text bubble, which then owns the tail.
    let media_group: Option<gtk::Widget> = if !valid_ids.is_empty() {
        let mg = build_message_media_group(
            ctx,
            snapshot,
            msg,
            valid_ids,
            key.position,
            is_rtl,
            reduced_motion,
            is_new_msg,
            locale,
        );
        group.append(&mg);
        Some(mg)
    } else {
        None
    };

    let bubble_row: Option<gtk::Widget> = if !msg.body.is_empty() {
        let row = build_message_bubble_row(
            ctx,
            snapshot,
            msg,
            key.position,
            key.shows_tail,
            is_dark,
            is_rtl,
        );
        if is_new_msg {
            row.add_css_class(if msg.is_local {
                "mumbo-msg-enter-outgoing"
            } else {
                "mumbo-msg-enter-incoming"
            });
        }
        group.append(&row);
        Some(row.upcast())
    } else {
        None
    };

    let reactions_row = build_message_reactions_row(ctx, msg, None);
    if let Some(ref rx) = reactions_row {
        group.append(rx);
    }

    let footer = build_message_footer(
        ctx,
        snapshot,
        timeline,
        idx,
        msg,
        watermarks,
        latest_read_outgoing_idx,
        latest_read_dm_outgoing_idx,
        locale,
    );
    if let Some(ref f) = footer {
        group.append(f);
    }

    ctx.widgets.messages_box.append(&group);
    TimelineRowHandles {
        leading,
        header,
        group_key,
        header_msg,
        group: Some(group),
        bubble_row,
        media_group,
        reactions_row,
        footer,
    }
}

/// Messages of the open conversation, without those of ignored senders.
fn visible_timeline(snapshot: &SessionSnapshot) -> Vec<ChannelMessage> {
    snapshot
        .current_timeline_messages()
        .iter()
        .filter(|m| m.is_system || m.is_local || !snapshot.is_ignored(&m.sender_identity))
        .cloned()
        .collect()
}

fn rebuild_messages(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let has_join_token = ctx
        .session
        .lock()
        .map(|g| g.active_join_token().is_some())
        .unwrap_or(false);
    let msg_sig = compute_messages_signature(snapshot, has_join_token, ctx.reader_locale);
    if *ctx.last_rendered_msg_sig.borrow() == msg_sig {
        return;
    }
    *ctx.last_rendered_msg_sig.borrow_mut() = msg_sig;

    let dm_peer_now = snapshot
        .active_direct_target
        .as_ref()
        .map(|t| t.identity.clone());
    let channel_changed = *ctx.last_rendered_channel_id.borrow() != snapshot.selected_channel_id
        || *ctx.last_rendered_dm_peer.borrow() != dm_peer_now;
    let should_animate_new = !channel_changed && animations_enabled();
    if channel_changed {
        clear_sticky_sender_header(ctx);
        ctx.seen_message_ids.borrow_mut().clear();
        *ctx.last_rendered_dm_peer.borrow_mut() = dm_peer_now;
    }
    let prev_seen: HashSet<u64> = ctx.seen_message_ids.borrow().clone();
    let is_dark = ctx.widgets.window.has_css_class("mumbo-dark");
    let is_rtl = ctx
        .widgets
        .messages_box
        .state_flags()
        .contains(gtk::StateFlags::DIR_RTL);
    let reduced_motion = !animations_enabled();
    let is_dm_view = snapshot.active_direct_target.is_some();
    let locale = ctx.reader_locale;

    let timeline = visible_timeline(snapshot);
    if channel_changed {
        ctx.timeline_window.borrow_mut().reset();
        cancel_auto_fold(ctx);
    }
    // Rows before `window_start` stay folded; the cache only covers mounted rows.
    let window_start = {
        let ids: Vec<u64> = timeline.iter().map(|m| m.id).collect();
        ctx.timeline_window.borrow_mut().start_index(&ids)
    };

    let mut need_eager_download = false;
    let mut timeline_changed = false;
    if timeline.is_empty() {
        clear_sticky_sender_header(ctx);
        while let Some(child) = ctx.widgets.messages_box.first_child() {
            ctx.widgets.messages_box.remove(&child);
        }
        ctx.show_earlier_button.borrow_mut().take();
        ctx.active_photo_stack_widgets.borrow_mut().clear();
        ctx.timeline_cache.borrow_mut().keys.clear();
        ctx.timeline_cache.borrow_mut().rows.clear();
        ctx.seen_message_ids.borrow_mut().clear();

        if let Some(ref dm_target) = snapshot.active_direct_target {
            let empty_box = gtk::Box::new(gtk::Orientation::Vertical, 10);
            empty_box.set_halign(gtk::Align::Center);
            empty_box.set_valign(gtk::Align::Center);
            empty_box.set_margin_top(48);
            let conv_meta = snapshot
                .direct_conversations
                .iter()
                .find(|c| c.peer_identity == dm_target.identity);
            let resolved_title =
                resolve_peer_display_label(Some(&dm_target.display_name), &dm_target.identity);
            let avatar = build_reader_avatar_widget(
                ctx,
                snapshot,
                &dm_target.identity,
                resolved_title,
                conv_meta.and_then(|c| c.peer_has_avatar),
                conv_meta.and_then(|c| c.peer_avatar_etag.as_deref()),
                DM_EMPTY_AVATAR_SIZE,
                false,
            );
            avatar.set_halign(gtk::Align::Center);
            let title = gtk::Label::new(Some(&dm_empty_thread_title(resolved_title, locale)));
            title.add_css_class("title-4");
            let sub = gtk::Label::new(Some(&dm_privacy_footer_label(resolved_title, locale)));
            sub.add_css_class("dim-label");
            sub.add_css_class("caption");
            sub.set_wrap(true);
            sub.set_justify(gtk::Justification::Center);
            empty_box.append(&avatar);
            empty_box.append(&title);
            empty_box.append(&sub);
            ctx.widgets.messages_box.append(&empty_box);
        } else {
            let empty = gtk::Label::new(Some("No messages in this channel yet."));
            empty.add_css_class("dim-label");
            empty.add_css_class("caption");
            empty.set_margin_top(24);
            ctx.widgets.messages_box.append(&empty);
        }
    } else {
        let positions = classify_message_positions(&timeline);
        let watermarks = if is_dm_view {
            HashMap::new()
        } else {
            snapshot
                .selected_channel_id
                .as_deref()
                .map(|ch| snapshot.watermark_readers_by_message(ch))
                .unwrap_or_default()
        };
        let latest_read_outgoing_idx = timeline.iter().rposition(|m| {
            !m.is_system
                && !m.is_direct
                && m.is_local
                && m.server_id
                    .as_deref()
                    .is_some_and(|sid| watermarks.contains_key(sid))
        });
        let latest_read_dm_outgoing_idx = timeline.iter().rposition(|m| {
            !m.is_system
                && m.is_direct
                && m.is_local
                && m.direct_peer
                    .as_deref()
                    .is_some_and(|peer| snapshot.is_direct_message_read_by_peer(peer, m))
        });
        // Keys need the full timeline for grouping, then only the window is mounted.
        let mut next_keys = build_timeline_render_keys(
            snapshot,
            &timeline,
            &positions,
            is_dm_view,
            &watermarks,
            latest_read_outgoing_idx,
            latest_read_dm_outgoing_idx,
            locale,
        );
        next_keys.drain(..window_start);
        let diff_op = if channel_changed {
            TimelineDiffOp::Reset
        } else {
            let cache = ctx.timeline_cache.borrow();
            plan_timeline_diff(&cache.keys, &next_keys)
        };

        match diff_op {
            TimelineDiffOp::NoOp => {}
            TimelineDiffOp::Incremental {
                updated_tail_indices,
                updated_reaction_indices,
                updated_receipt_indices,
                appended_start,
            } => {
                timeline_changed = true;
                ctx.active_photo_stack_widgets
                    .borrow_mut()
                    .retain(|w| w.upgrade().is_some());

                // Patch tail-neighbor bubble corners (preserving multi-image Photo Stacks alive).
                for idx in updated_tail_indices {
                    let (Some(msg), Some(key)) =
                        (timeline.get(window_start + idx), next_keys.get(idx))
                    else {
                        continue;
                    };
                    let (group_opt, old_bubble_opt, old_media_opt) = {
                        let cache = ctx.timeline_cache.borrow();
                        match cache.rows.get(idx) {
                            Some(r) => {
                                (r.group.clone(), r.bubble_row.clone(), r.media_group.clone())
                            }
                            None => (None, None, None),
                        }
                    };
                    let Some(group) = group_opt else {
                        continue;
                    };
                    if !msg.body.is_empty() {
                        let new_bubble = build_message_bubble_row(
                            ctx,
                            snapshot,
                            msg,
                            key.position,
                            key.shows_tail,
                            is_dark,
                            is_rtl,
                        );
                        if let Some(old_bubble) = old_bubble_opt {
                            let prev_sib = old_bubble.prev_sibling();
                            group.insert_child_after(&new_bubble, prev_sib.as_ref());
                            group.remove(&old_bubble);
                        } else {
                            group.prepend(&new_bubble);
                        }
                        if let Some(r) = ctx.timeline_cache.borrow_mut().rows.get_mut(idx) {
                            r.bubble_row = Some(new_bubble.upcast());
                        }
                    } else if key.structural.attachment_ids.len() == 1 {
                        // Single-image card with no text body: only update this single card's tail.
                        let new_media = build_message_media_group(
                            ctx,
                            snapshot,
                            msg,
                            key.structural.attachment_ids.clone(),
                            key.position,
                            is_rtl,
                            reduced_motion,
                            false,
                            locale,
                        );
                        if let Some(old_media) = old_media_opt {
                            let prev_sib = old_media.prev_sibling();
                            group.insert_child_after(&new_media, prev_sib.as_ref());
                            group.remove(&old_media);
                        } else {
                            group.append(&new_media);
                        }
                        if let Some(r) = ctx.timeline_cache.borrow_mut().rows.get_mut(idx) {
                            r.media_group = Some(new_media);
                        }
                    }
                }

                // Patch reaction pills strictly in place (keeps multi-image Photo Stacks alive).
                for idx in updated_reaction_indices {
                    let Some(msg) = timeline.get(window_start + idx) else {
                        continue;
                    };
                    let (group_opt, old_rx_opt, footer_opt, prev_sig) = {
                        let cache = ctx.timeline_cache.borrow();
                        let prev_sig = cache
                            .keys
                            .get(idx)
                            .map(|k| k.reactions_sig.clone())
                            .unwrap_or_default();
                        match cache.rows.get(idx) {
                            Some(r) => (
                                r.group.clone(),
                                r.reactions_row.clone(),
                                r.footer.clone(),
                                prev_sig,
                            ),
                            None => (None, None, None, prev_sig),
                        }
                    };
                    let Some(group) = group_opt else {
                        continue;
                    };
                    let prev_emojis: HashSet<String> = prev_sig
                        .split('|')
                        .filter_map(|part| part.split(':').next())
                        .filter(|e| !e.is_empty())
                        .map(str::to_string)
                        .collect();
                    let new_rx = build_message_reactions_row(ctx, msg, Some(&prev_emojis));
                    if let Some(ref nr) = new_rx {
                        if let Some(ref old_rx) = old_rx_opt {
                            let prev_sib = old_rx.prev_sibling();
                            group.insert_child_after(nr, prev_sib.as_ref());
                            group.remove(old_rx);
                        } else if let Some(ref f) = footer_opt {
                            let prev_sib = f.prev_sibling();
                            group.insert_child_after(nr, prev_sib.as_ref());
                        } else {
                            group.append(nr);
                        }
                    } else if let Some(old_rx) = old_rx_opt {
                        group.remove(&old_rx);
                    }
                    if let Some(r) = ctx.timeline_cache.borrow_mut().rows.get_mut(idx) {
                        r.reactions_row = new_rx;
                    }
                }

                // Patch receipt/watermark/delivery footers strictly in place.
                for idx in updated_receipt_indices {
                    let Some(msg) = timeline.get(window_start + idx) else {
                        continue;
                    };
                    let (group_opt, old_footer_opt) = {
                        let cache = ctx.timeline_cache.borrow();
                        match cache.rows.get(idx) {
                            Some(r) => (r.group.clone(), r.footer.clone()),
                            None => (None, None),
                        }
                    };
                    let Some(group) = group_opt else {
                        continue;
                    };
                    if let Some(old_footer) = old_footer_opt {
                        group.remove(&old_footer);
                    }
                    let new_footer = build_message_footer(
                        ctx,
                        snapshot,
                        &timeline,
                        window_start + idx,
                        msg,
                        &watermarks,
                        latest_read_outgoing_idx,
                        latest_read_dm_outgoing_idx,
                        locale,
                    );
                    if let Some(ref nf) = new_footer {
                        group.append(nf);
                    }
                    if let Some(r) = ctx.timeline_cache.borrow_mut().rows.get_mut(idx) {
                        r.footer = new_footer;
                    }
                }

                // Append newly arrived message groups without removing existing rows.
                if appended_start < next_keys.len() {
                    need_eager_download = true;
                    let mut new_rows = Vec::with_capacity(next_keys.len() - appended_start);
                    for (idx, (msg, key)) in timeline[window_start..]
                        .iter()
                        .zip(next_keys.iter())
                        .enumerate()
                        .skip(appended_start)
                    {
                        let is_new_msg = should_animate_new && !prev_seen.contains(&msg.id);
                        new_rows.push(build_timeline_row(
                            ctx,
                            snapshot,
                            &timeline,
                            window_start + idx,
                            msg,
                            key,
                            &watermarks,
                            latest_read_outgoing_idx,
                            latest_read_dm_outgoing_idx,
                            is_dark,
                            is_rtl,
                            reduced_motion,
                            is_new_msg,
                            locale,
                        ));
                    }
                    ctx.timeline_cache.borrow_mut().rows.extend(new_rows);
                }
                ctx.timeline_cache.borrow_mut().keys = next_keys;
            }
            TimelineDiffOp::Reset => {
                timeline_changed = true;
                clear_sticky_sender_header(ctx);
                ctx.show_earlier_button.borrow_mut().take();
                while let Some(child) = ctx.widgets.messages_box.first_child() {
                    ctx.widgets.messages_box.remove(&child);
                }
                ctx.active_photo_stack_widgets.borrow_mut().clear();
                ctx.timeline_cache.borrow_mut().keys.clear();
                ctx.timeline_cache.borrow_mut().rows.clear();
                need_eager_download = true;

                sync_show_earlier_button(ctx, window_start);
                let mut rows = Vec::with_capacity(next_keys.len());
                for (idx, (msg, key)) in timeline[window_start..]
                    .iter()
                    .zip(next_keys.iter())
                    .enumerate()
                {
                    let is_new_msg = should_animate_new && !prev_seen.contains(&msg.id);
                    rows.push(build_timeline_row(
                        ctx,
                        snapshot,
                        &timeline,
                        window_start + idx,
                        msg,
                        key,
                        &watermarks,
                        latest_read_outgoing_idx,
                        latest_read_dm_outgoing_idx,
                        is_dark,
                        is_rtl,
                        reduced_motion,
                        is_new_msg,
                        locale,
                    ));
                }
                let mut cache = ctx.timeline_cache.borrow_mut();
                cache.keys = next_keys;
                cache.rows = rows;
            }
        }

        let next_seen: HashSet<u64> = timeline.iter().map(|m| m.id).collect();
        *ctx.seen_message_ids.borrow_mut() = next_seen;

        if need_eager_download {
            let mut eager_ids: Vec<String> = Vec::new();
            let mut eager_seen: HashSet<String> = HashSet::new();
            for msg in timeline[window_start..].iter().rev() {
                for att_id in &msg.attachment_ids {
                    if is_valid_attachment_id(att_id) && eager_seen.insert(att_id.clone()) {
                        eager_ids.push(att_id.clone());
                    }
                }
            }
            let is_e2ee_channel = snapshot.active_direct_target.is_none()
                && snapshot
                    .selected_channel_id
                    .as_deref()
                    .is_some_and(|ch| snapshot.channel_is_e2ee(ch));
            if !eager_ids.is_empty() && !is_e2ee_channel {
                let (server_url, identity, api_client, bearer_token) = match ctx.session.lock() {
                    Ok(guard) => {
                        let url = guard
                            .active_bookmark()
                            .map(|b| b.base_url.clone())
                            .unwrap_or_default();
                        let id = guard.effective_local_identity().unwrap_or("").to_string();
                        (
                            url,
                            id,
                            guard.api_client(),
                            guard.active_join_token().map(str::to_string),
                        )
                    }
                    Err(_) => (String::new(), String::new(), None, None),
                };
                if api_client.is_some() && bearer_token.is_some() {
                    let downloader =
                        crate::photo_stack::make_original_downloader(api_client, bearer_token);
                    ctx.attachment_cache.enqueue_eager_original_downloads(
                        &server_url,
                        &identity,
                        &eager_ids,
                        downloader,
                    );
                }
            }
        }
    }

    let prev_ch = ctx.last_rendered_channel_id.borrow().clone();
    let prev_count = ctx.last_message_count.get();
    let is_channel_open = prev_ch != snapshot.selected_channel_id;
    let should_scroll = is_channel_open || snapshot.messages.len() > prev_count;
    *ctx.last_rendered_channel_id.borrow_mut() = snapshot.selected_channel_id.clone();
    ctx.last_message_count.set(snapshot.messages.len());

    // Update red circular unread badge overlay on `scroll_to_bottom_btn`.
    let current_unread = if timeline.is_empty() {
        0
    } else {
        snapshot
            .selected_channel_id
            .as_deref()
            .map(|ch| snapshot.channel_unread_count(ch))
            .unwrap_or(0)
    };
    set_scroll_to_bottom_badge(ctx, current_unread);

    if timeline.is_empty() {
        sync_timeline_scroll_position(ctx);
    }

    if should_scroll {
        let adj = ctx.widgets.messages_scroll.vadjustment();
        if is_channel_open {
            adj.set_value((adj.upper() - adj.page_size()).max(0.0));
        }
        let ctx_sticky = Rc::clone(ctx);
        // An idle callback can run before the new rows are laid out and stop short.
        after_next_layout(&ctx.widgets.messages_scroll, move || {
            adj.set_value((adj.upper() - adj.page_size()).max(0.0));
            sync_timeline_scroll_position(&ctx_sticky);
        });
    } else if timeline_changed {
        let ctx_sticky = Rc::clone(ctx);
        after_next_layout(&ctx.widgets.messages_scroll, move || {
            sync_timeline_scroll_position(&ctx_sticky);
        });
    }
}

fn compute_messages_signature(
    snapshot: &SessionSnapshot,
    has_join_token: bool,
    locale: ReaderLocale,
) -> String {
    let dm_peer = snapshot
        .active_direct_target
        .as_ref()
        .map(|t| t.identity.as_str())
        .unwrap_or("");
    let count = snapshot.current_timeline_messages().len();
    format!(
        "{:?}|{}|{}|{}|{}|{}|{}",
        snapshot.selected_channel_id,
        dm_peer,
        has_join_token,
        snapshot.event_sequence_applied,
        count,
        snapshot.ignored_identities.len(),
        snapshot.messages_read_receipt_signature(locale),
    )
}

fn compute_pending_signature(items: &[PendingAttachmentItem]) -> String {
    let mut sig = format!("{}|", items.len());
    for item in items {
        sig.push_str(&item.local_id);
        sig.push(':');
        let code = match &item.status {
            PendingAttachmentStatus::Preparing => "P",
            PendingAttachmentStatus::Uploading => "U",
            PendingAttachmentStatus::Ready { .. } => "R",
            PendingAttachmentStatus::Failed { .. } => "F",
        };
        sig.push_str(code);
        sig.push(':');
        sig.push_str(&item.compressed_bytes.len().to_string());
        sig.push(',');
    }
    sig
}

fn show_attachment_toast(ctx: &Rc<UiContext>, title: &str, message: &str) {
    let text = format!("{title}: {message}");
    ctx.widgets.toast_banner.show(&text, ToastSeverity::Warning);
}

fn build_message_bubble_row(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    msg: &ChannelMessage,
    position: BubblePosition,
    shows_tail: bool,
    is_dark: bool,
    is_rtl: bool,
) -> gtk::Box {
    let row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
    row.add_css_class("mumbo-msg-highlight-target");
    row.set_halign(if msg.is_local {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });

    let hover_time = gtk::Label::new(Some(&msg.timestamp_label));
    hover_time.add_css_class("mumbo-msg-hover-time");
    hover_time.set_valign(gtk::Align::End);
    hover_time.set_margin_bottom(3);

    let emoji_kind = if msg.is_system {
        EmojiOnlyKind::Standard
    } else {
        classify_emoji_only(
            &msg.body,
            msg.deleted_at.is_some(),
            !msg.attachment_ids.is_empty(),
            false,
        )
    };
    let is_emoji_only = emoji_kind != EmojiOnlyKind::Standard;
    let shows_tail = shows_tail && !is_emoji_only;

    let local_id = snapshot.local_identity.as_deref().unwrap_or("");
    let is_mentioned_self_or_all =
        if !is_emoji_only && !msg.is_local && !msg.is_direct && !local_id.is_empty() {
            let core_msg = mumbo_core::ChatMessage {
                id: msg.server_id.clone().unwrap_or_default(),
                seq: msg.seq.unwrap_or(0),
                client_msg_id: msg.client_msg_id.clone().unwrap_or_default(),
                scope: mumbo_core::MessageScope::Channel,
                channel_id: Some(msg.channel_id.clone()),
                sender_identity: msg.sender_identity.clone(),
                sender_display_name: Some(msg.sender_display_name.clone()),
                recipient_identity: None,
                body: msg.body.clone(),
                format: mumbo_core::MessageFormat::Plain,
                reply_to_id: None,
                tree_root_id: None,
                attachment_ids: msg.attachment_ids.clone(),
                mention_identities: msg.mention_identities.clone(),
                mention_all: msg.mention_all,
                created_at: msg.timestamp_label.clone(),
                edited_at: msg.edited_at.clone(),
                deleted_at: msg.deleted_at.clone(),
                reactions: Vec::new(),
            };
            is_message_mentioning_user(&core_msg, local_id)
        } else {
            false
        };

    let bubble_overlay = gtk::Overlay::new();
    let bubble = gtk::Label::new(None);
    bubble.set_wrap(true);
    bubble.set_wrap_mode(gtk::pango::WrapMode::WordChar);
    bubble.set_selectable(true);
    bubble.set_xalign(0.0);
    let viewport_w = ctx.widgets.messages_scroll.width();
    if !is_emoji_only && viewport_w > 120 {
        let max_px = max_bubble_width(viewport_w);
        bubble.set_max_width_chars((max_px / 7).max(16));
    }

    let has_structured_mentions = !is_emoji_only
        && (!msg.mention_identities.is_empty() || (!msg.is_direct && msg.mention_all));
    if has_structured_mentions {
        let markup = build_mention_pango_markup(
            &msg.body,
            &msg.mention_identities,
            !msg.is_direct && msg.mention_all,
            local_id,
            msg.is_local,
            is_dark,
        );
        bubble.set_markup(&markup);
        let ctx_link = Rc::clone(ctx);
        let bubble_weak = bubble.downgrade();
        bubble.connect_activate_link(move |_, uri| {
            if let Some(target_id) = uri.strip_prefix("mumbo-mention://user/") {
                if let Some(anchor) = bubble_weak.upgrade() {
                    let snap = ctx_link.latest_snapshot.borrow().clone();
                    let disp = snap
                        .presence
                        .iter()
                        .find(|p| p.identity == target_id)
                        .map(|p| {
                            resolve_peer_display_label(Some(&p.display_name), target_id).to_string()
                        })
                        .or_else(|| {
                            snap.direct_conversations
                                .iter()
                                .find(|c| c.peer_identity == target_id)
                                .map(|c| {
                                    resolve_peer_display_label(
                                        c.peer_display_name.as_deref(),
                                        target_id,
                                    )
                                    .to_string()
                                })
                        })
                        .unwrap_or_else(|| resolve_peer_display_label(None, target_id).to_string());
                    present_user_profile_popover(&ctx_link, &anchor, target_id, &disp);
                }
                return glib::Propagation::Stop;
            }
            glib::Propagation::Proceed
        });
    } else {
        // Keep exact raw `msg.body` on the selectable label so GTK4's built-in
        // `clipboard.copy` action, Ctrl+C, primary selection, and AT-SPI always
        // preserve raw text (e.g. `" 😀  🔥 "`).
        bubble.set_text(&msg.body);
    }

    if let Some(emoji_css) = emoji_kind.css_class() {
        bubble.add_css_class(emoji_css);
    } else {
        // Dedicated 1:1 DM thread uses standard iMessage blue/gray bubbles (matching Apple #572).
        bubble.add_css_class(if msg.is_local {
            "mumbo-msg-outgoing"
        } else {
            "mumbo-msg-incoming"
        });
        bubble.add_css_class(if msg.is_local {
            "mumbo-bubble-outgoing"
        } else {
            "mumbo-bubble-incoming"
        });
        if is_mentioned_self_or_all {
            bubble.add_css_class("mumbo-msg-mention-highlight");
        }
        bubble.add_css_class(position.css_class());
        if is_rtl {
            bubble.add_css_class("mumbo-msg-rtl");
        }
        if shows_tail {
            bubble.add_css_class("mumbo-tail-shown");
        }
    }

    // Reserve `TAIL_WIDTH` on the sender edge so every bubble shares a crisp vertical spine.
    if msg.is_local {
        bubble.set_margin_end(TAIL_WIDTH);
    } else {
        bubble.set_margin_start(TAIL_WIDTH);
    }
    bubble_overlay.set_child(Some(&bubble));

    if !msg.is_system && msg.deleted_at.is_none() {
        attach_label_read_by_context_menu(
            ctx,
            &bubble,
            msg.clone(),
            inspected_target_for_message(msg),
            ctx.reader_locale,
        );
    }

    if shows_tail {
        let physical_right = (msg.is_local && !is_rtl) || (!msg.is_local && is_rtl);
        let tail = build_bubble_tail_area(physical_right, msg.is_local, false, is_dark);
        tail.set_halign(if msg.is_local {
            gtk::Align::End
        } else {
            gtk::Align::Start
        });
        tail.set_valign(gtk::Align::End);
        bubble_overlay.add_overlay(&tail);
        bubble_overlay.set_clip_overlay(&tail, false);
    }

    let bubble_content: gtk::Widget = if msg.edited_at.is_some() {
        let stack = gtk::Box::new(gtk::Orientation::Vertical, 1);
        stack.append(&bubble_overlay);
        let edited_lbl = gtk::Label::new(Some(edited_caption_label(ctx.reader_locale)));
        edited_lbl.add_css_class("mumbo-edited-caption");
        edited_lbl.set_halign(if msg.is_local {
            gtk::Align::End
        } else {
            gtk::Align::Start
        });
        if msg.is_local {
            edited_lbl.set_margin_end(TAIL_WIDTH);
        } else {
            edited_lbl.set_margin_start(TAIL_WIDTH);
        }
        stack.append(&edited_lbl);
        stack.upcast()
    } else {
        bubble_overlay.upcast()
    };

    if msg.is_local {
        row.append(&hover_time);
        row.append(&bubble_content);
    } else {
        row.append(&bubble_content);
        row.append(&hover_time);
    }

    let motion = gtk::EventControllerMotion::new();
    let hover_timer: Rc<RefCell<Option<glib::SourceId>>> = Rc::new(RefCell::new(None));
    let timer_enter = Rc::clone(&hover_timer);
    let row_enter = row.downgrade();
    // Text wraps at 90% while the timestamp shows; the resting cap comes back on leave.
    let resting_chars = bubble.max_width_chars();
    let bubble_enter = bubble.downgrade();
    motion.connect_enter(move |_, _, _| {
        if let Some(prev) = timer_enter.borrow_mut().take() {
            prev.remove();
        }
        let row_fire = row_enter.clone();
        let bubble_fire = bubble_enter.clone();
        let timer_slot = Rc::clone(&timer_enter);
        let id = glib::timeout_add_local_once(
            Duration::from_millis(HOVER_TIMESTAMP_DWELL_MS),
            move || {
                let _ = timer_slot.borrow_mut().take();
                if let Some(r) = row_fire.upgrade() {
                    r.add_css_class("mumbo-msg-row-hovered");
                }
                if let Some(b) = bubble_fire.upgrade().filter(|_| resting_chars > 0) {
                    b.set_max_width_chars(hover_max_width_chars(resting_chars));
                }
            },
        );
        *timer_enter.borrow_mut() = Some(id);
    });
    let timer_leave = Rc::clone(&hover_timer);
    let row_leave = row.downgrade();
    let bubble_leave = bubble.downgrade();
    motion.connect_leave(move |_| {
        if let Some(prev) = timer_leave.borrow_mut().take() {
            prev.remove();
        }
        if let Some(r) = row_leave.upgrade() {
            r.remove_css_class("mumbo-msg-row-hovered");
        }
        if let Some(b) = bubble_leave.upgrade() {
            b.set_max_width_chars(resting_chars);
        }
    });
    row.add_controller(motion);

    let timer_unmap = Rc::clone(&hover_timer);
    row.connect_unmap(move |_| {
        if let Some(prev) = timer_unmap.borrow_mut().take() {
            prev.remove();
        }
    });

    row
}

fn build_bubble_tail_area(
    physical_right: bool,
    is_local: bool,
    is_direct: bool,
    is_dark: bool,
) -> gtk::DrawingArea {
    let area = gtk::DrawingArea::new();
    // Flush outside the bubble body (zero overlap) to prevent double-composited
    // alpha seams on semi-transparent incoming / DM bubbles.
    area.set_content_width(TAIL_WIDTH);
    area.set_content_height(TAIL_HEIGHT + 2);
    area.set_can_target(false);
    area.set_focusable(false);

    area.set_draw_func(move |_area, cr, width, height| {
        let w = f64::from(width);
        let h = (f64::from(height) - 1.0).max(1.0);
        let tw = f64::from(TAIL_WIDTH).min(w);
        let th = f64::from(TAIL_HEIGHT).min(h);

        if !physical_right {
            cr.translate(w, 0.0);
            cr.scale(-1.0, 1.0);
        }

        // Smooth curved iMessage Bézier tail starting flush at x = 0.0.
        cr.move_to(0.0, h - th);
        cr.curve_to(0.0, h - th * 0.42, tw * 0.48, h - th * 0.14, tw, h - 0.5);
        cr.curve_to(tw * 0.48, h + 0.35, tw * 0.04, h - 0.85, 0.0, h - 2.0);
        cr.close_path();

        let (r, g, b, a) = if is_direct {
            if is_dark {
                (0.686, 0.322, 0.871, 0.22)
            } else {
                (0.686, 0.322, 0.871, 0.12)
            }
        } else if is_local {
            (0.020, 0.439, 0.961, 1.0)
        } else if is_dark {
            (1.0, 1.0, 1.0, 0.11)
        } else {
            (1.0, 1.0, 1.0, 0.84)
        };
        cr.set_source_rgba(r, g, b, a);
        let _ = cr.fill();
    });

    area
}

fn is_text_input_or_ancestor(widget: &gtk::Widget) -> bool {
    let mut current = Some(widget.clone());
    while let Some(w) = current {
        if w.is::<gtk::Editable>()
            || w.is::<gtk::TextView>()
            || w.is::<gtk::Entry>()
            || w.is::<gtk::SearchEntry>()
            || w.is::<gtk::Text>()
        {
            return true;
        }
        current = w.parent();
    }
    false
}

fn is_interactive_or_selectable(widget: &gtk::Widget, boundary: &gtk::Widget) -> bool {
    let mut current = Some(widget.clone());
    while let Some(w) = current {
        if w == *boundary {
            break;
        }
        if w.is::<gtk::Editable>()
            || w.is::<gtk::TextView>()
            || w.is::<gtk::Entry>()
            || w.is::<gtk::SearchEntry>()
            || w.is::<gtk::Text>()
            || w.is::<gtk::Button>()
            || w.is::<gtk::ToggleButton>()
            || w.is::<gtk::MenuButton>()
            || w.is::<gtk::Switch>()
            || w.is::<gtk::Scale>()
            || w.is::<gtk::Popover>()
        {
            return true;
        }
        if let Some(lbl) = w.downcast_ref::<gtk::Label>() {
            if lbl.is_selectable() || lbl.selection_bounds().is_some() {
                return true;
            }
        }
        current = w.parent();
    }
    false
}

fn install_blank_area_blur<W: IsA<gtk::Widget>>(widget: &W, window: &adw::ApplicationWindow) {
    let click = gtk::GestureClick::new();
    click.set_button(1);
    click.set_propagation_phase(gtk::PropagationPhase::Bubble);
    let w_weak = widget.upcast_ref::<gtk::Widget>().downgrade();
    let win_weak = window.downgrade();
    click.connect_released(move |_, n_press, x, y| {
        if n_press != 1 {
            return;
        }
        let (Some(boundary), Some(win)) = (w_weak.upgrade(), win_weak.upgrade()) else {
            return;
        };
        if let Some(picked) = boundary.pick(x, y, gtk::PickFlags::DEFAULT) {
            if is_interactive_or_selectable(&picked, &boundary) {
                return;
            }
        }
        if let Some(focused) = gtk::prelude::GtkWindowExt::focus(&win) {
            if is_text_input_or_ancestor(&focused) {
                gtk::prelude::GtkWindowExt::set_focus(&win, None::<&gtk::Widget>);
            }
        }
    });
    widget.add_controller(click);
}

fn set_scroll_to_bottom_visible(ctx: &Rc<UiContext>, visible: bool) {
    ctx.scroll_to_bottom_visible.set(visible);
    ctx.widgets.scroll_to_bottom_wrap.set_can_target(visible);
    if visible {
        ctx.widgets
            .scroll_to_bottom_wrap
            .add_css_class("mumbo-scroll-bottom-visible");
    } else {
        ctx.widgets
            .scroll_to_bottom_wrap
            .remove_css_class("mumbo-scroll-bottom-visible");
    }
    set_revealer_visible(
        &ctx.widgets.scroll_to_bottom_revealer,
        visible,
        MOTION_FLOATING_CONTROL_MS,
    );
}

fn set_scroll_to_bottom_badge(ctx: &Rc<UiContext>, unread_count: u64) {
    if let Some(badge_text) = format_unread_badge(unread_count) {
        ctx.widgets.scroll_to_bottom_badge.set_text(&badge_text);
        ctx.widgets
            .scroll_to_bottom_badge
            .add_css_class("mumbo-badge-pop-visible");
        set_revealer_visible(
            &ctx.widgets.scroll_to_bottom_badge_revealer,
            true,
            MOTION_BADGE_POP_MS,
        );
    } else {
        ctx.widgets
            .scroll_to_bottom_badge
            .remove_css_class("mumbo-badge-pop-visible");
        set_revealer_visible(
            &ctx.widgets.scroll_to_bottom_badge_revealer,
            false,
            MOTION_BADGE_POP_MS,
        );
    }
}

/// Updates the jump button and the auto-fold timer for the current scroll position.
fn sync_timeline_scroll_position(ctx: &Rc<UiContext>) {
    let adj = ctx.widgets.messages_scroll.vadjustment();
    let (upper, value, page_size) = (adj.upper(), adj.value(), adj.page_size());
    let has_messages = !ctx.timeline_cache.borrow().rows.is_empty();
    let want_visible = !ctx.jumping_to_bottom.get()
        && should_show_scroll_to_bottom_with_hysteresis(
            upper,
            value,
            page_size,
            has_messages,
            ctx.scroll_to_bottom_visible.get(),
        );
    set_scroll_to_bottom_visible(ctx, want_visible);
    if is_locked_to_bottom(upper, value, page_size) {
        schedule_auto_fold(ctx);
    } else {
        cancel_auto_fold(ctx);
    }
    sync_sticky_sender_header(ctx);
}

fn cancel_auto_fold(ctx: &Rc<UiContext>) {
    if let Some(source) = ctx.auto_fold_source.borrow_mut().take() {
        source.remove();
    }
}

/// Folds older mounted messages once the timeline has rested at the bottom.
fn schedule_auto_fold(ctx: &Rc<UiContext>) {
    if ctx.auto_fold_source.borrow().is_some()
        || ctx.timeline_cache.borrow().rows.len() <= AUTO_FOLD_MESSAGE_WINDOW
    {
        return;
    }
    let ctx_fire = Rc::clone(ctx);
    let source =
        glib::timeout_add_local_once(Duration::from_millis(AUTO_FOLD_IDLE_DELAY_MS), move || {
            ctx_fire.auto_fold_source.borrow_mut().take();
            if is_gallery_open() {
                schedule_auto_fold(&ctx_fire);
            } else {
                fold_older_messages(&ctx_fire);
            }
        });
    *ctx.auto_fold_source.borrow_mut() = Some(source);
}

fn is_gallery_open() -> bool {
    gtk::Window::list_toplevels()
        .iter()
        .any(|w| w.has_css_class("mumbo-gallery-window") && w.is_visible())
}

/// Unmounts rows above the newest window in place, keeping the remaining widgets.
fn fold_older_messages(ctx: &Rc<UiContext>) {
    let ids: Vec<u64> = visible_timeline(&ctx.latest_snapshot.borrow())
        .iter()
        .map(|m| m.id)
        .collect();
    let dropped = {
        let mut cache = ctx.timeline_cache.borrow_mut();
        let start = TimelineWindow::folded_start(ids.len());
        // Only fold rows that are really the ones above the new window.
        let Some(count) = cache
            .keys
            .iter()
            .position(|k| Some(&k.structural.id) == ids.get(start))
        else {
            return;
        };
        ctx.timeline_window.borrow_mut().fold(&ids);
        cache.keys.drain(..count);
        cache.rows.drain(..count).collect::<Vec<_>>()
    };
    let messages_box = &ctx.widgets.messages_box;
    for row in dropped {
        if let Some(leading) = row.leading {
            messages_box.remove(&leading);
        }
        if let Some(group) = row.group {
            messages_box.remove(&group);
        }
    }
    sync_show_earlier_button(ctx, TimelineWindow::folded_start(ids.len()));
    sync_sticky_sender_header(ctx);
    let ctx_sticky = Rc::clone(ctx);
    after_next_layout(&ctx.widgets.messages_scroll, move || {
        sync_sticky_sender_header(&ctx_sticky);
    });
}

/// Shows, updates, or removes the `Show earlier messages (N)` button.
fn sync_show_earlier_button(ctx: &Rc<UiContext>, hidden_count: usize) {
    let messages_box = &ctx.widgets.messages_box;
    let existing = ctx.show_earlier_button.borrow_mut().take();
    if hidden_count == 0 {
        if let Some(button) = existing.filter(|b| b.parent().is_some()) {
            messages_box.remove(&button);
        }
        return;
    }
    let button = existing.unwrap_or_else(|| {
        let button = gtk::Button::new();
        button.add_css_class("flat");
        button.add_css_class("mumbo-show-earlier");
        button.set_halign(gtk::Align::Center);
        let ctx_click = Rc::clone(ctx);
        button.connect_clicked(move |_| show_earlier_messages(&ctx_click));
        button
    });
    button.set_label(&format!("Show earlier messages ({hidden_count})"));
    if button.parent().is_none() {
        messages_box.prepend(&button);
    }
    *ctx.show_earlier_button.borrow_mut() = Some(button);
}

/// Mounts one more window of history without moving what the user is reading.
fn show_earlier_messages(ctx: &Rc<UiContext>) {
    // A second click before layout would anchor against stale scroll metrics.
    if ctx.showing_earlier.replace(true) {
        return;
    }
    let snapshot = ctx.latest_snapshot.borrow().clone();
    let ids: Vec<u64> = visible_timeline(&snapshot).iter().map(|m| m.id).collect();
    ctx.timeline_window.borrow_mut().show_earlier(&ids);
    cancel_auto_fold(ctx);

    let adj = ctx.widgets.messages_scroll.vadjustment();
    let from_bottom = adj.upper() - adj.value();
    ctx.last_rendered_msg_sig.borrow_mut().clear();
    rebuild_messages(ctx, &snapshot);
    let ctx_done = Rc::clone(ctx);
    after_next_layout(&ctx.widgets.messages_scroll, move || {
        ctx_done.showing_earlier.set(false);
        adj.set_value(adj.upper() - from_bottom);
        sync_sticky_sender_header(&ctx_done);
    });
}

/// Runs `action` once the pending layout pass has produced new adjustments.
fn after_next_layout<F: FnOnce() + 'static>(widget: &gtk::ScrolledWindow, action: F) {
    let action = Cell::new(Some(action));
    let frames = Cell::new(0);
    // Tick callbacks run before layout, so the second one sees the new sizes.
    widget.add_tick_callback(move |_, _| {
        frames.set(frames.get() + 1);
        if frames.get() < 2 {
            return glib::ControlFlow::Continue;
        }
        if let Some(action) = action.take() {
            action();
        }
        glib::ControlFlow::Break
    });
}

/// Keeps the viewport still when an image above it turns out taller or shorter
/// than reserved, and keeps following the newest message when resting there.
fn compensate_media_height_change(ctx: &Rc<UiContext>, card: &gtk::Widget, delta: i32) {
    if delta == 0 {
        return;
    }
    let scroll = &ctx.widgets.messages_scroll;
    let adj = scroll.vadjustment();
    let is_above_viewport = card
        .compute_bounds(scroll)
        .is_some_and(|b| b.height() > 0.0 && b.y() + b.height() <= 0.0);
    if is_locked_to_bottom(adj.upper(), adj.value(), adj.page_size()) {
        after_next_layout(scroll, move || {
            adj.set_value(adj.upper() - adj.page_size());
        });
    } else if is_above_viewport {
        after_next_layout(scroll, move || {
            adj.set_value(adj.value() + f64::from(delta));
        });
    }
}

fn scroll_messages_to_bottom(ctx: &Rc<UiContext>) {
    // Animate the jump button out right away instead of waiting for arrival.
    ctx.jumping_to_bottom.set(true);
    set_scroll_to_bottom_visible(ctx, false);
    let adj = ctx.widgets.messages_scroll.vadjustment();
    let start_val = adj.value();
    let animate = animations_enabled();
    let start_time: Cell<Option<i64>> = Cell::new(None);
    let ctx_tick = Rc::clone(ctx);
    ctx.widgets
        .messages_scroll
        .add_tick_callback(move |_, clock| {
            let now = clock.frame_time();
            let started = start_time.get().unwrap_or(now);
            start_time.set(Some(started));
            let t = if animate {
                ((now - started) as f64 / 280_000.0).clamp(0.0, 1.0)
            } else {
                1.0
            };
            let eased = 1.0 - (1.0 - t).powi(3);
            let target = (adj.upper() - adj.page_size()).max(0.0);
            adj.set_value(start_val + (target - start_val) * eased);
            if t >= 1.0 {
                ctx_tick.jumping_to_bottom.set(false);
                sync_timeline_scroll_position(&ctx_tick);
                glib::ControlFlow::Break
            } else {
                glib::ControlFlow::Continue
            }
        });
}

fn current_typing_target(snapshot: &SessionSnapshot) -> Option<TypingTarget> {
    if !snapshot.is_connected {
        return None;
    }
    if let Some(ref dm) = snapshot.active_direct_target {
        let peer = dm.identity.trim();
        if !peer.is_empty() && snapshot.local_identity.as_deref() != Some(peer) {
            return Some(TypingTarget::Direct(peer.to_string()));
        }
        return None;
    }
    snapshot
        .selected_channel_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(|s| TypingTarget::Channel(s.to_string()))
}

fn cancel_typing_heartbeat_timer(ctx: &Rc<UiContext>) {
    if let Some(id) = ctx.typing_heartbeat_source.borrow_mut().take() {
        id.remove();
    }
}

fn cancel_typing_expiry_timer(ctx: &Rc<UiContext>) {
    if let Some(id) = ctx.typing_expiry_source.borrow_mut().take() {
        id.remove();
    }
}

fn cancel_typing_timers(ctx: &Rc<UiContext>) {
    cancel_typing_heartbeat_timer(ctx);
    cancel_typing_expiry_timer(ctx);
    if let Some(tick_id) = ctx.typing_tick_id.borrow_mut().take() {
        tick_id.remove();
    }
    ctx.typing_phase_start.set(None);
}

fn dispatch_typing_commands(ctx: &Rc<UiContext>, cmds: Vec<TypingEmitCommand>) {
    if cmds.is_empty() {
        return;
    }
    let (client, token, self_id) = match ctx.session.lock() {
        Ok(guard) => {
            if !guard.is_connected() {
                return;
            }
            let (Some(client), Some(token)) = (
                guard.api_client(),
                guard.active_join_token().map(str::to_string),
            ) else {
                return;
            };
            (client, token, guard.local_identity().map(str::to_string))
        }
        Err(_) => return,
    };
    for cmd in cmds {
        if let TypingTarget::Direct(ref peer) = cmd.target {
            if peer.trim().is_empty() || self_id.as_deref() == Some(peer.trim()) {
                continue;
            }
        }
        let c = client.clone();
        let tok = token.clone();
        std::thread::spawn(move || {
            // Fire-and-forget; never log DM peer identities or typing state.
            match cmd.target {
                TypingTarget::Channel(channel_id) => {
                    let _ = c.set_channel_typing(&channel_id, cmd.is_typing, &tok);
                }
                TypingTarget::Direct(peer_identity) => {
                    let _ = c.set_direct_typing(&peer_identity, cmd.is_typing, &tok);
                }
            }
        });
    }
}

fn schedule_typing_heartbeat_tick(ctx: &Rc<UiContext>) {
    cancel_typing_heartbeat_timer(ctx);
    let now_ms = now_epoch_ms();
    let Some(delay_ms) = ctx.typing_emitter.borrow().next_tick_delay_ms(now_ms) else {
        return;
    };
    let ctx_tick = Rc::clone(ctx);
    let hb_slot = Rc::clone(&ctx.typing_heartbeat_source);
    let src_id = glib::timeout_add_local_once(Duration::from_millis(delay_ms.max(50)), move || {
        hb_slot.borrow_mut().take();
        let cmds = ctx_tick.typing_emitter.borrow_mut().on_tick(now_epoch_ms());
        dispatch_typing_commands(&ctx_tick, cmds);
        schedule_typing_heartbeat_tick(&ctx_tick);
    });
    *ctx.typing_heartbeat_source.borrow_mut() = Some(src_id);
}

fn schedule_typing_expiry_tick(ctx: &Rc<UiContext>, typers: &[TypingUpdatedPayload]) {
    cancel_typing_expiry_timer(ctx);
    let Some(delay_ms) = next_typing_expiry_delay_ms(typers, now_epoch_ms()) else {
        return;
    };
    let ctx_exp = Rc::clone(ctx);
    let exp_slot = Rc::clone(&ctx.typing_expiry_source);
    let src_id = glib::timeout_add_local_once(Duration::from_millis(delay_ms), move || {
        exp_slot.borrow_mut().take();
        let maybe_snap = ctx_exp.session.lock().ok().and_then(|mut guard| {
            if guard.prune_expired_typing(now_epoch_ms()) {
                Some(guard.snapshot())
            } else {
                None
            }
        });
        if let Some(snap) = maybe_snap {
            apply_snapshot(&ctx_exp, snap);
        } else {
            let active = ctx_exp.typing_typers.borrow().clone();
            if !active.is_empty() {
                schedule_typing_expiry_tick(&ctx_exp, &active);
            }
        }
    });
    *ctx.typing_expiry_source.borrow_mut() = Some(src_id);
}

fn build_typing_avatar_stack(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    typers: &[TypingUpdatedPayload],
) -> gtk::Fixed {
    let (visible, _overflow) = slice_avatar_stack(typers, TYPING_MAX_VISIBLE_MINI_AVATARS);
    let fixed = gtk::Fixed::new();
    fixed.set_valign(gtk::Align::Center);
    fixed.set_overflow(gtk::Overflow::Visible);
    let total_w = if visible.is_empty() {
        0
    } else {
        TYPING_MINI_AVATAR_SIZE + (visible.len().saturating_sub(1) as i32) * TYPING_MINI_AVATAR_STEP
    };
    fixed.set_size_request(total_w, TYPING_MINI_AVATAR_SIZE);

    // Insert back-to-front so leading avatars paint on top matching Apple `.zIndex(count - index)`.
    for (index, typer) in visible.iter().enumerate().rev() {
        let display_name = typer
            .display_name
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&typer.identity);
        let avatar = build_reader_avatar_widget(
            ctx,
            snapshot,
            &typer.identity,
            display_name,
            typer.has_avatar,
            typer.avatar_etag.as_deref(),
            TYPING_MINI_AVATAR_SIZE,
            true,
        );
        avatar.add_css_class("mumbo-typing-mini-avatar");
        let x = (index as i32) * TYPING_MINI_AVATAR_STEP;
        fixed.put(&avatar, f64::from(x), 0.0);
    }
    fixed
}

fn compute_typing_signature(
    typers: &[TypingUpdatedPayload],
    locale: ReaderLocale,
    snapshot: &SessionSnapshot,
) -> String {
    let mut sig = format!(
        "{}|{}|{}|",
        locale.code(),
        snapshot.server_key,
        snapshot.local_identity.as_deref().unwrap_or("")
    );
    for t in typers {
        sig.push_str(&t.identity);
        sig.push(':');
        sig.push_str(t.display_name.as_deref().unwrap_or(""));
        sig.push(':');
        sig.push_str(match t.has_avatar {
            Some(true) => "1",
            Some(false) => "0",
            None => "?",
        });
        sig.push(':');
        sig.push_str(t.avatar_etag.as_deref().unwrap_or(""));
        sig.push(';');
    }
    sig
}

fn update_typing_indicator_from_payloads(
    ctx: &Rc<UiContext>,
    typers: &[TypingUpdatedPayload],
    snapshot: &SessionSnapshot,
) {
    *ctx.typing_typers.borrow_mut() = typers.to_vec();
    let reduced_motion = !animations_enabled();
    let active = !typers.is_empty();
    set_revealer_visible(
        &ctx.widgets.typing_revealer,
        active,
        MOTION_STATE_CROSSFADE_MS,
    );
    if !active {
        cancel_typing_expiry_timer(ctx);
        if let Some(tick_id) = ctx.typing_tick_id.borrow_mut().take() {
            tick_id.remove();
        }
        ctx.typing_phase_start.set(None);
        ctx.last_rendered_typing_sig.borrow_mut().clear();
        while let Some(child) = ctx.widgets.typing_avatar_box.first_child() {
            ctx.widgets.typing_avatar_box.remove(&child);
        }
        ctx.widgets.typing_avatar_box.set_visible(false);
        ctx.widgets.typing_caption_label.set_visible(false);
        ctx.widgets.typing_caption_label.set_text("");
        return;
    }

    let sig = compute_typing_signature(typers, ctx.reader_locale, snapshot);
    if *ctx.last_rendered_typing_sig.borrow() != sig {
        *ctx.last_rendered_typing_sig.borrow_mut() = sig;
        while let Some(child) = ctx.widgets.typing_avatar_box.first_child() {
            ctx.widgets.typing_avatar_box.remove(&child);
        }
        let stack = build_typing_avatar_stack(ctx, snapshot, typers);
        ctx.widgets.typing_avatar_box.append(&stack);
        ctx.widgets.typing_avatar_box.set_visible(true);
    }

    let caption =
        format_typing_summary_localized(typers, TYPING_MAX_VISIBLE_NAMES, ctx.reader_locale)
            .unwrap_or_default();
    ctx.widgets.typing_caption_label.set_text(&caption);
    ctx.widgets
        .typing_caption_label
        .set_visible(!caption.is_empty());
    ctx.widgets
        .typing_container
        .update_property(&[gtk::accessible::Property::Label(&caption)]);

    schedule_typing_expiry_tick(ctx, typers);

    if reduced_motion {
        if let Some(tick_id) = ctx.typing_tick_id.borrow_mut().take() {
            tick_id.remove();
        }
        ctx.typing_phase_start.set(None);
        ctx.widgets.typing_dots_area.queue_draw();
        return;
    }
    let has_tick = ctx.typing_tick_id.borrow().is_some();
    if !has_tick {
        ctx.typing_phase_start.set(Some(glib::monotonic_time()));
        let area = ctx.widgets.typing_dots_area.clone();
        let tick_id = area.add_tick_callback(|widget, _clock| {
            widget.queue_draw();
            glib::ControlFlow::Continue
        });
        *ctx.typing_tick_id.borrow_mut() = Some(tick_id);
    }
}

fn rebuild_pending_attachments(ctx: &Rc<UiContext>) {
    let pending_sig = match ctx.session.lock() {
        Ok(guard) => compute_pending_signature(guard.pending_attachments()),
        Err(_) => return,
    };
    if *ctx.last_rendered_pending_sig.borrow() == pending_sig {
        return;
    }
    *ctx.last_rendered_pending_sig.borrow_mut() = pending_sig;

    let items: Vec<PendingAttachmentItem> = match ctx.session.lock() {
        Ok(guard) => guard.pending_attachments().to_vec(),
        Err(_) => return,
    };

    while let Some(child) = ctx.widgets.pending_attachments_box.first_child() {
        ctx.widgets.pending_attachments_box.remove(&child);
    }

    if items.is_empty() {
        ctx.seen_pending_attachment_ids.borrow_mut().clear();
        set_revealer_visible(
            &ctx.widgets.pending_attachments_revealer,
            false,
            MOTION_BANNER_SLIDE_MS,
        );
        return;
    }

    let anim_on = animations_enabled();
    let prev_seen = ctx.seen_pending_attachment_ids.borrow().clone();
    let next_seen: HashSet<String> = items.iter().map(|i| i.local_id.clone()).collect();
    *ctx.seen_pending_attachment_ids.borrow_mut() = next_seen;
    set_revealer_visible(
        &ctx.widgets.pending_attachments_revealer,
        true,
        MOTION_BANNER_SLIDE_MS,
    );
    let (srv_url, local_id) = {
        let snap = ctx.latest_snapshot.borrow();
        (
            snap.server_key.clone(),
            snap.local_identity.clone().unwrap_or_default(),
        )
    };
    for item in &items {
        let tex_key = DecodedTextureCacheKey::new(
            TextureCacheKind::PendingPreview,
            &srv_url,
            &local_id,
            &item.local_id,
            &item.compressed_bytes.len().to_string(),
        );
        let cached_tex = if !item.compressed_bytes.is_empty() {
            ctx.texture_cache.get(&tex_key)
        } else {
            None
        };
        let (src_w, src_h) = if item.width > 0 && item.height > 0 {
            (item.width, item.height)
        } else if let Some(ref tex) = cached_tex {
            (tex.width().max(0) as u32, tex.height().max(0) as u32)
        } else {
            (0, 0)
        };
        let (tile_w, tile_h) = compute_aspect_fit_dimensions(
            src_w,
            src_h,
            PENDING_TILE_MAX_WIDTH,
            PENDING_TILE_MAX_HEIGHT,
        )
        .unwrap_or((58, 58));

        let overlay = gtk::Overlay::new();
        overlay.add_css_class("mumbo-pending-thumb");
        if anim_on && !prev_seen.contains(&item.local_id) {
            overlay.add_css_class("mumbo-pending-thumb-enter");
        }
        overlay.set_size_request(
            tile_w.max(IMAGE_MIN_TAP_SIZE) as i32,
            tile_h.max(IMAGE_MIN_TAP_SIZE) as i32,
        );
        overlay.set_overflow(gtk::Overflow::Hidden);
        overlay.set_tooltip_text(Some(&item.filename));

        let thumb = gtk::Picture::new();
        thumb.set_content_fit(gtk::ContentFit::Contain);
        thumb.set_can_shrink(true);
        thumb.set_size_request(tile_w as i32, tile_h as i32);
        if let Some(ref tex) = cached_tex {
            thumb.set_paintable(Some(tex));
        } else if !item.compressed_bytes.is_empty() {
            let thumb_weak = thumb.downgrade();
            let overlay_weak = overlay.downgrade();
            let known_dims = item.width > 0 && item.height > 0;
            decode_texture_async(
                item.compressed_bytes.clone(),
                Some(item.mime_type.clone()),
                ctx.texture_cache.clone(),
                tex_key,
                move |maybe_tex| {
                    let (Some(pic), Some(tex)) = (thumb_weak.upgrade(), maybe_tex) else {
                        return;
                    };
                    if !known_dims {
                        if let Some((w, h)) = compute_aspect_fit_dimensions(
                            tex.width().max(0) as u32,
                            tex.height().max(0) as u32,
                            PENDING_TILE_MAX_WIDTH,
                            PENDING_TILE_MAX_HEIGHT,
                        ) {
                            pic.set_size_request(w as i32, h as i32);
                            if let Some(ov) = overlay_weak.upgrade() {
                                ov.set_size_request(
                                    w.max(IMAGE_MIN_TAP_SIZE) as i32,
                                    h.max(IMAGE_MIN_TAP_SIZE) as i32,
                                );
                            }
                        }
                    }
                    pic.set_paintable(Some(&tex));
                },
            );
        }
        overlay.set_child(Some(&thumb));

        match &item.status {
            PendingAttachmentStatus::Preparing | PendingAttachmentStatus::Uploading => {
                let scrim = gtk::Box::new(gtk::Orientation::Vertical, 0);
                scrim.add_css_class("mumbo-pending-scrim");
                scrim.set_halign(gtk::Align::Fill);
                scrim.set_valign(gtk::Align::Fill);
                let sp = gtk::Spinner::new();
                sp.set_halign(gtk::Align::Center);
                sp.set_valign(gtk::Align::Center);
                sp.set_vexpand(true);
                sp.start();
                scrim.append(&sp);
                overlay.add_overlay(&scrim);
            }
            PendingAttachmentStatus::Failed { error } => {
                overlay.set_tooltip_text(Some(error));
                let scrim = gtk::Box::new(gtk::Orientation::Vertical, 0);
                scrim.add_css_class("mumbo-pending-scrim");
                scrim.set_halign(gtk::Align::Fill);
                scrim.set_valign(gtk::Align::Fill);
                if item.can_retry() {
                    let retry_btn = gtk::Button::from_icon_name("view-refresh-symbolic");
                    retry_btn.add_css_class("mumbo-pending-retry");
                    retry_btn.set_halign(gtk::Align::Center);
                    retry_btn.set_valign(gtk::Align::Center);
                    retry_btn.set_vexpand(true);
                    retry_btn.set_tooltip_text(Some("Retry upload"));
                    let ctx_retry = Rc::clone(ctx);
                    let lid_retry = item.local_id.clone();
                    retry_btn.connect_clicked(move |_| {
                        retry_pending_attachment_upload(&ctx_retry, &lid_retry);
                    });
                    scrim.append(&retry_btn);
                }
                overlay.add_overlay(&scrim);
            }
            PendingAttachmentStatus::Ready { .. } => {}
        }

        let remove_btn = gtk::Button::from_icon_name("window-close-symbolic");
        remove_btn.add_css_class("mumbo-pending-remove");
        remove_btn.set_halign(gtk::Align::End);
        remove_btn.set_valign(gtk::Align::Start);
        remove_btn.set_margin_top(2);
        remove_btn.set_margin_end(2);
        remove_btn.set_tooltip_text(Some("Remove image"));
        let ctx_rm = Rc::clone(ctx);
        let lid_rm = item.local_id.clone();
        remove_btn.connect_clicked(move |_| {
            if let Ok(mut guard) = ctx_rm.session.lock() {
                guard.remove_pending_attachment(&lid_rm);
                let snap = guard.snapshot();
                drop(guard);
                apply_snapshot(&ctx_rm, snap);
            }
        });
        overlay.add_overlay(&remove_btn);

        ctx.widgets.pending_attachments_box.append(&overlay);
    }
}

fn sync_send_button_visibility(ctx: &Rc<UiContext>) {
    let text = ctx.widgets.message_entry.text();
    let pending_count = ctx
        .session
        .lock()
        .map(|g| g.pending_attachments().len())
        .unwrap_or(0);
    let can_send = should_show_send_button(text.as_str(), pending_count);
    ctx.widgets.message_send_button.set_visible(can_send);
    ctx.widgets
        .message_entry
        .set_margin_end(if can_send { 0 } else { 14 });
}

fn open_generic_file_dialog(ctx: &Rc<UiContext>) {
    let dialog = gtk::FileDialog::new();
    dialog.set_title("Send File");

    let ctx_done = Rc::clone(ctx);
    dialog.open_multiple(
        Some(&ctx.widgets.window),
        None::<&gio::Cancellable>,
        move |res| {
            let Ok(model) = res else {
                return;
            };
            let mut image_files = Vec::new();
            let mut rejected_names = Vec::new();
            for idx in 0..model.n_items() {
                if let Some(obj) = model.item(idx) {
                    if let Ok(file) = obj.downcast::<gio::File>() {
                        let name = file
                            .basename()
                            .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
                            .unwrap_or_else(|| "file".to_string());
                        if crate::chat_presentation::is_supported_image_filename(&name) {
                            image_files.push(file);
                        } else {
                            rejected_names.push(name);
                        }
                    }
                }
            }
            if !rejected_names.is_empty() {
                show_attachment_toast(
                    &ctx_done,
                    "Unsupported file type",
                    "Only raster image files (PNG, JPEG, WebP, GIF) can be uploaded right now.",
                );
            }
            if !image_files.is_empty() {
                handle_selected_image_files(&ctx_done, image_files);
            }
        },
    );
}

fn build_node_picker_items(
    nodes: &[MediaNode],
    for_stream: bool,
    current_id: Option<&str>,
) -> (Vec<String>, Vec<String>, u32) {
    let normalized_cur = current_id.map(str::trim).filter(|s| !s.is_empty());
    let mut ids = vec![String::new()];
    let mut labels = vec!["Default Node".to_string()];
    for node in nodes {
        let cap_ok = if for_stream {
            node.supports_stream()
        } else {
            node.supports_voice()
        };
        let is_current = normalized_cur == Some(node.id.as_str());
        if (node.enabled && cap_ok) || is_current {
            ids.push(node.id.clone());
            labels.push(node.picker_label());
        }
    }
    if let Some(cur) = normalized_cur {
        if !ids.iter().any(|id| id == cur) {
            ids.push(cur.to_string());
            labels.push(format!("{cur} (current)"));
        }
    }
    let selected_idx = normalized_cur
        .and_then(|cur| ids.iter().position(|id| id == cur))
        .unwrap_or(0) as u32;
    (ids, labels, selected_idx)
}

fn sync_node_dropdown(
    dropdown: &gtk::DropDown,
    ids_slot: &Rc<RefCell<Vec<String>>>,
    nodes: &[MediaNode],
    for_stream: bool,
    current_id: Option<&str>,
) {
    let (ids, labels, selected_idx) = build_node_picker_items(nodes, for_stream, current_id);
    let label_refs: Vec<&str> = labels.iter().map(String::as_str).collect();
    dropdown.set_model(Some(&gtk::StringList::new(&label_refs)));
    dropdown.set_selected(selected_idx);
    *ids_slot.borrow_mut() = ids;
}

fn update_split_routing_callout(
    voice_ids: &[String],
    voice_idx: u32,
    stream_ids: &[String],
    stream_idx: u32,
    callout: &gtk::Label,
) {
    let voice_id = voice_ids
        .get(voice_idx as usize)
        .map(String::as_str)
        .unwrap_or("");
    let stream_id = stream_ids
        .get(stream_idx as usize)
        .map(String::as_str)
        .unwrap_or("");
    callout.set_visible(!stream_id.is_empty() && stream_id != voice_id);
}

fn open_edit_channel_info_dialog(
    ctx: &Rc<UiContext>,
    channel_id: String,
    name: &str,
    description: &str,
) {
    let (can_edit, cached_nodes, current_routing) = match ctx.session.lock() {
        Ok(guard) => (
            guard.can_edit_media_nodes(),
            guard.admin_media_nodes().to_vec(),
            guard.channel_node_routing(&channel_id),
        ),
        Err(_) => return,
    };
    let initial_voice = current_routing.voice_node_id.clone().unwrap_or_default();
    let initial_stream = current_routing.stream_node_id.clone().unwrap_or_default();

    let win = gtk::Window::new();
    win.set_title(Some("Edit Channel"));
    win.set_modal(true);
    win.set_transient_for(Some(&ctx.widgets.window));
    win.set_default_size(430, 360);

    let body = gtk::Box::new(gtk::Orientation::Vertical, 10);
    body.set_margin_start(18);
    body.set_margin_end(18);
    body.set_margin_top(18);
    body.set_margin_bottom(18);

    let title = gtk::Label::new(Some(&format!("#{name}")));
    title.add_css_class("title-3");
    title.set_xalign(0.0);
    body.append(&title);

    let desc_text = if description.trim().is_empty() {
        "No description set."
    } else {
        description
    };
    let desc = gtk::Label::new(Some(desc_text));
    desc.set_xalign(0.0);
    desc.set_wrap(true);
    body.append(&desc);

    body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));

    // Apple-aligned Media Nodes section (docs/ui-reference/distributed-media-nodes/README.md).
    let section_hdr = gtk::Label::new(Some("Media Nodes"));
    section_hdr.add_css_class("heading");
    section_hdr.set_xalign(0.0);
    body.append(&section_hdr);

    let voice_lbl = gtk::Label::new(Some("Voice Node"));
    voice_lbl.add_css_class("caption");
    voice_lbl.set_xalign(0.0);
    let voice_dd = gtk::DropDown::from_strings(&["Default Node"]);
    voice_dd.set_hexpand(true);
    voice_dd.update_property(&[gtk::accessible::Property::Label("Voice Node")]);

    let stream_lbl = gtk::Label::new(Some("Live-Stream Node"));
    stream_lbl.add_css_class("caption");
    stream_lbl.set_xalign(0.0);
    let stream_dd = gtk::DropDown::from_strings(&["Default Node"]);
    stream_dd.set_hexpand(true);
    stream_dd.update_property(&[gtk::accessible::Property::Label("Live-Stream Node")]);

    let voice_ids: Rc<RefCell<Vec<String>>> = Rc::new(RefCell::new(vec![String::new()]));
    let stream_ids: Rc<RefCell<Vec<String>>> = Rc::new(RefCell::new(vec![String::new()]));
    let syncing = Rc::new(Cell::new(true));

    sync_node_dropdown(
        &voice_dd,
        &voice_ids,
        &cached_nodes,
        false,
        current_routing.voice_node_id.as_deref(),
    );
    sync_node_dropdown(
        &stream_dd,
        &stream_ids,
        &cached_nodes,
        true,
        current_routing.stream_node_id.as_deref(),
    );

    let has_nodes = !cached_nodes.is_empty();
    voice_dd.set_sensitive(can_edit && has_nodes);
    stream_dd.set_sensitive(can_edit && has_nodes);

    body.append(&voice_lbl);
    body.append(&voice_dd);
    body.append(&stream_lbl);
    body.append(&stream_dd);

    let split_callout = gtk::Label::new(Some(
        "Split routing active: live streams use a separate media node.",
    ));
    split_callout.add_css_class("mumbo-split-badge");
    split_callout.set_halign(gtk::Align::Start);
    split_callout.set_wrap(true);
    update_split_routing_callout(
        &voice_ids.borrow(),
        voice_dd.selected(),
        &stream_ids.borrow(),
        stream_dd.selected(),
        &split_callout,
    );
    body.append(&split_callout);

    let note_text = if !can_edit {
        "Changing media node routing requires server admin authorization."
    } else if has_nodes {
        "Default uses the primary server node; assigning a distinct Live-Stream node isolates high-bitrate streams."
    } else {
        "Loading media nodes or single-node server (default routing active)."
    };
    let note = gtk::Label::new(Some(note_text));
    note.add_css_class("caption");
    note.add_css_class("dim-label");
    note.set_xalign(0.0);
    note.set_wrap(true);
    body.append(&note);

    let status_label = gtk::Label::new(None);
    status_label.add_css_class("caption");
    status_label.add_css_class("mumbo-golive-error");
    status_label.set_xalign(0.0);
    status_label.set_wrap(true);
    status_label.set_visible(false);
    body.append(&status_label);

    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    actions.set_halign(gtk::Align::End);
    let close_btn = gtk::Button::with_label(if can_edit { "Cancel" } else { "Close" });
    let win_close_w = win.downgrade();
    close_btn.connect_clicked(move |_| {
        if let Some(w) = win_close_w.upgrade() {
            w.close();
        }
    });
    actions.append(&close_btn);

    let save_btn = gtk::Button::with_label("Save");
    save_btn.add_css_class("suggested-action");
    save_btn.set_visible(can_edit);
    save_btn.set_sensitive(false);
    actions.append(&save_btn);
    body.append(&actions);

    syncing.set(false);

    // Wire selection change handlers strictly using WeakRefs (zero GObject cycles).
    {
        let sync_v = Rc::clone(&syncing);
        let v_ids = Rc::clone(&voice_ids);
        let s_ids = Rc::clone(&stream_ids);
        let s_dd_w = stream_dd.downgrade();
        let callout_w = split_callout.downgrade();
        let save_w = save_btn.downgrade();
        let init_v = initial_voice.clone();
        let init_s = initial_stream.clone();
        voice_dd.connect_selected_notify(move |dd| {
            if sync_v.get() {
                return;
            }
            let Some(s_dd) = s_dd_w.upgrade() else {
                return;
            };
            let v_list = v_ids.borrow();
            let s_list = s_ids.borrow();
            if let Some(callout) = callout_w.upgrade() {
                update_split_routing_callout(
                    &v_list,
                    dd.selected(),
                    &s_list,
                    s_dd.selected(),
                    &callout,
                );
            }
            let cur_v = v_list
                .get(dd.selected() as usize)
                .map(String::as_str)
                .unwrap_or("");
            let cur_s = s_list
                .get(s_dd.selected() as usize)
                .map(String::as_str)
                .unwrap_or("");
            if let Some(btn) = save_w.upgrade() {
                btn.set_sensitive(cur_v != init_v || cur_s != init_s);
            }
        });
    }
    {
        let sync_s = Rc::clone(&syncing);
        let v_ids = Rc::clone(&voice_ids);
        let s_ids = Rc::clone(&stream_ids);
        let v_dd_w = voice_dd.downgrade();
        let callout_w = split_callout.downgrade();
        let save_w = save_btn.downgrade();
        let init_v = initial_voice.clone();
        let init_s = initial_stream.clone();
        stream_dd.connect_selected_notify(move |dd| {
            if sync_s.get() {
                return;
            }
            let Some(v_dd) = v_dd_w.upgrade() else {
                return;
            };
            let v_list = v_ids.borrow();
            let s_list = s_ids.borrow();
            if let Some(callout) = callout_w.upgrade() {
                update_split_routing_callout(
                    &v_list,
                    v_dd.selected(),
                    &s_list,
                    dd.selected(),
                    &callout,
                );
            }
            let cur_v = v_list
                .get(v_dd.selected() as usize)
                .map(String::as_str)
                .unwrap_or("");
            let cur_s = s_list
                .get(dd.selected() as usize)
                .map(String::as_str)
                .unwrap_or("");
            if let Some(btn) = save_w.upgrade() {
                btn.set_sensitive(cur_v != init_v || cur_s != init_s);
            }
        });
    }

    if can_edit {
        let session_save = Arc::clone(&ctx.session);
        let tx_save = ctx.tx.clone();
        let ch_save = channel_id.clone();
        let v_ids_save = Rc::clone(&voice_ids);
        let s_ids_save = Rc::clone(&stream_ids);
        let v_dd_save_w = voice_dd.downgrade();
        let s_dd_save_w = stream_dd.downgrade();
        let win_save_w = win.downgrade();
        let save_btn_w = save_btn.downgrade();
        let status_save_w = status_label.downgrade();
        let init_v = initial_voice.clone();
        let init_s = initial_stream.clone();
        save_btn.connect_clicked(move |btn| {
            let (Some(v_dd), Some(s_dd)) = (v_dd_save_w.upgrade(), s_dd_save_w.upgrade()) else {
                return;
            };
            let next_v = v_ids_save
                .borrow()
                .get(v_dd.selected() as usize)
                .cloned()
                .unwrap_or_default();
            let next_s = s_ids_save
                .borrow()
                .get(s_dd.selected() as usize)
                .cloned()
                .unwrap_or_default();
            let req = UpdateChannelRequest {
                name: None,
                description: None,
                voice_node_id: (next_v != init_v).then_some(next_v),
                stream_node_id: (next_s != init_s).then_some(next_s),
            };
            if req.voice_node_id.is_none() && req.stream_node_id.is_none() {
                if let Some(w) = win_save_w.upgrade() {
                    w.close();
                }
                return;
            }
            btn.set_sensitive(false);
            if let Some(lbl) = status_save_w.upgrade() {
                lbl.set_visible(false);
            }
            let session_bg = Arc::clone(&session_save);
            let tx_bg = tx_save.clone();
            let ch_bg = ch_save.clone();
            let win_done_w = win_save_w.clone();
            let save_done_w = save_btn_w.clone();
            let status_done_w = status_save_w.clone();
            spawn_to_main(
                move || -> Result<(), String> {
                    let (client, mut admin_tok, join_tok, epoch, scope_gen) =
                        match session_bg.lock() {
                            Ok(g) => match (g.api_client(), g.admin_move_bearer_token()) {
                                (Some(c), Some(tok)) => (
                                    c,
                                    tok.to_string(),
                                    g.active_join_token().map(str::to_string),
                                    g.connection_epoch(),
                                    g.session_scope_generation(),
                                ),
                                _ => return Err("Admin authorization required.".to_string()),
                            },
                            Err(_) => return Err("Session lock unavailable.".to_string()),
                        };
                    let patch_res = client.admin_update_channel(&ch_bg, &admin_tok, &req);
                    mumbo_voice::zeroize_string(&mut admin_tok);
                    let (updated, updated_routing) =
                        patch_res.map_err(|err| sanitize_switch_error(&err.to_string()))?;
                    let meta = client
                        .list_channels_with_metadata(join_tok.as_deref())
                        .map_err(|err| sanitize_switch_error(&err.to_string()))?;
                    let (snap, toast) = match session_bg.lock() {
                        Ok(mut guard) => {
                            if guard.connection_epoch() != epoch
                                || guard.session_scope_generation() != scope_gen
                            {
                                return Ok(());
                            }
                            guard.apply_updated_channel(updated, updated_routing, meta.channels);
                            guard.set_channel_capabilities(meta.capabilities);
                            guard.set_channel_node_routing(meta.node_routing);
                            guard.set_channel_move_permissions(meta.move_permissions);
                            guard.apply_channel_read_summaries(&meta.read_summaries);
                            (guard.snapshot(), guard.take_latest_toast())
                        }
                        Err(_) => return Ok(()),
                    };
                    let _ = tx_bg.send(UiUpdate {
                        snapshot: snap,
                        toast,
                    });
                    Ok(())
                },
                move |res| match res {
                    Ok(()) => {
                        if let Some(w) = win_done_w.upgrade() {
                            w.close();
                        }
                    }
                    Err(msg) => {
                        if let Some(b) = save_done_w.upgrade() {
                            b.set_sensitive(true);
                        }
                        if let Some(lbl) = status_done_w.upgrade() {
                            lbl.set_text(&msg);
                            lbl.set_visible(true);
                        }
                    }
                },
            );
        });

        // Refresh media node list in background (handles single-node / offline cleanly).
        let session_nodes = Arc::clone(&ctx.session);
        let sync_nodes = Rc::clone(&syncing);
        let v_ids_nodes = Rc::clone(&voice_ids);
        let s_ids_nodes = Rc::clone(&stream_ids);
        let v_dd_nodes_w = voice_dd.downgrade();
        let s_dd_nodes_w = stream_dd.downgrade();
        let callout_nodes_w = split_callout.downgrade();
        let note_nodes_w = note.downgrade();
        let status_nodes_w = status_label.downgrade();
        let cur_v_ref = current_routing.voice_node_id.clone();
        let cur_s_ref = current_routing.stream_node_id.clone();
        spawn_to_main(
            move || -> Result<Vec<MediaNode>, String> {
                let (client, mut admin_tok, epoch) = match session_nodes.lock() {
                    Ok(g) => match (g.api_client(), g.admin_move_bearer_token()) {
                        (Some(c), Some(tok)) => (c, tok.to_string(), g.connection_epoch()),
                        _ => return Ok(Vec::new()),
                    },
                    Err(_) => return Ok(Vec::new()),
                };
                let res = client.admin_list_media_nodes(&admin_tok);
                mumbo_voice::zeroize_string(&mut admin_tok);
                let nodes = res.map_err(|err| sanitize_switch_error(&err.to_string()))?;
                if let Ok(mut guard) = session_nodes.lock() {
                    if guard.connection_epoch() == epoch {
                        guard.set_admin_media_nodes(nodes.clone());
                    }
                }
                Ok(nodes)
            },
            move |res| {
                let (Some(v_dd), Some(s_dd)) = (v_dd_nodes_w.upgrade(), s_dd_nodes_w.upgrade())
                else {
                    return;
                };
                match res {
                    Ok(nodes) if !nodes.is_empty() => {
                        sync_nodes.set(true);
                        sync_node_dropdown(
                            &v_dd,
                            &v_ids_nodes,
                            &nodes,
                            false,
                            cur_v_ref.as_deref(),
                        );
                        sync_node_dropdown(&s_dd, &s_ids_nodes, &nodes, true, cur_s_ref.as_deref());
                        v_dd.set_sensitive(true);
                        s_dd.set_sensitive(true);
                        if let Some(callout) = callout_nodes_w.upgrade() {
                            update_split_routing_callout(
                                &v_ids_nodes.borrow(),
                                v_dd.selected(),
                                &s_ids_nodes.borrow(),
                                s_dd.selected(),
                                &callout,
                            );
                        }
                        if let Some(n) = note_nodes_w.upgrade() {
                            n.set_text("Default uses the primary server node; assigning a distinct Live-Stream node isolates high-bitrate streams.");
                        }
                        sync_nodes.set(false);
                    }
                    Ok(_) => {
                        v_dd.set_sensitive(false);
                        s_dd.set_sensitive(false);
                        if let Some(n) = note_nodes_w.upgrade() {
                            n.set_text("Single-node server (default routing active).");
                        }
                    }
                    Err(msg) => {
                        if let Some(lbl) = status_nodes_w.upgrade() {
                            lbl.set_text(&msg);
                            lbl.set_visible(true);
                        }
                        if let Some(n) = note_nodes_w.upgrade() {
                            n.set_text("Media node registry unavailable; showing current binding read-only.");
                        }
                    }
                }
            },
        );
    }

    win.set_child(Some(&body));
    win.present();
}

fn open_delete_channel_confirm_dialog(ctx: &Rc<UiContext>, channel_id: String, name: String) {
    let win = gtk::Window::new();
    win.set_title(Some("Delete Channel"));
    win.set_modal(true);
    win.set_transient_for(Some(&ctx.widgets.window));
    win.set_default_size(360, 160);

    let body = gtk::Box::new(gtk::Orientation::Vertical, 12);
    body.set_margin_start(18);
    body.set_margin_end(18);
    body.set_margin_top(18);
    body.set_margin_bottom(18);

    let heading = gtk::Label::new(Some(&format!("Delete \"#{name}\"?")));
    heading.add_css_class("title-4");
    heading.set_xalign(0.0);
    body.append(&heading);

    let desc = gtk::Label::new(Some("This action cannot be undone."));
    desc.add_css_class("dim-label");
    desc.set_xalign(0.0);
    body.append(&desc);

    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    actions.set_halign(gtk::Align::End);
    let cancel_btn = gtk::Button::with_label("Cancel");
    let win_cancel = win.clone();
    cancel_btn.connect_clicked(move |_| {
        win_cancel.close();
    });
    let confirm_btn = gtk::Button::with_label("Delete");
    confirm_btn.add_css_class("destructive-action");
    let ctx_del = Rc::clone(ctx);
    let win_confirm = win.clone();
    confirm_btn.connect_clicked(move |_| {
        win_confirm.close();
        let ch_id = channel_id.clone();
        spawn_background_task(&ctx_del, move |session, tx| {
            let (client, epoch, scope_gen, server_key, identity, token) = match session.lock() {
                Ok(g) => match g.api_client() {
                    Some(c) => (
                        c,
                        g.connection_epoch(),
                        g.session_scope_generation(),
                        g.server_key(),
                        g.local_identity().map(str::to_string),
                        g.active_join_token().map(str::to_string),
                    ),
                    None => {
                        drop(g);
                        send_result(&session, &tx, Err(SessionError::NotConnected));
                        return;
                    }
                },
                Err(_) => return,
            };
            let result = (|| -> Result<(), SessionError> {
                client.delete_channel(&ch_id)?;
                let meta = client.list_channels_with_metadata(token.as_deref())?;
                let mut guard = match session.lock() {
                    Ok(g) => g,
                    Err(_) => return Ok(()),
                };
                if guard.connection_epoch() != epoch
                    || guard.session_scope_generation() != scope_gen
                    || guard.server_key() != server_key
                    || guard.local_identity().map(str::to_string) != identity
                    || guard.active_join_token().map(str::to_string) != token
                {
                    return Ok(());
                }
                guard.set_channel_capabilities(meta.capabilities);
                guard.set_channel_node_routing(meta.node_routing);
                guard.set_channel_move_permissions(meta.move_permissions);
                guard.apply_channel_read_summaries(&meta.read_summaries);
                guard.apply_deleted_channel(&ch_id, meta.channels)
            })();
            send_result(&session, &tx, result);
        });
    });
    actions.append(&cancel_btn);
    actions.append(&confirm_btn);
    body.append(&actions);

    win.set_child(Some(&body));
    win.present();
}

fn open_image_file_dialog(ctx: &Rc<UiContext>) {
    let filter = gtk::FileFilter::new();
    filter.set_name(Some("Images (PNG, JPEG, WebP, GIF)"));
    for mime in ALLOWED_IMAGE_MIME_TYPES {
        filter.add_mime_type(mime);
    }
    for ext in ["png", "jpg", "jpeg", "webp", "gif"] {
        filter.add_suffix(ext);
    }
    let filters = gio::ListStore::new::<gtk::FileFilter>();
    filters.append(&filter);

    let dialog = gtk::FileDialog::new();
    dialog.set_title("Attach Images");
    dialog.set_filters(Some(&filters));
    dialog.set_default_filter(Some(&filter));

    let ctx_done = Rc::clone(ctx);
    dialog.open_multiple(
        Some(&ctx.widgets.window),
        None::<&gio::Cancellable>,
        move |res| {
            let Ok(model) = res else {
                return;
            };
            let mut files = Vec::new();
            for idx in 0..model.n_items() {
                if let Some(obj) = model.item(idx) {
                    if let Ok(file) = obj.downcast::<gio::File>() {
                        files.push(file);
                    }
                }
            }
            handle_selected_image_files(&ctx_done, files);
        },
    );
}

fn install_image_drop_target<W: IsA<gtk::Widget>>(ctx: &Rc<UiContext>, widget: &W) {
    let drop_target = gtk::DropTarget::new(gdk::FileList::static_type(), gdk::DragAction::COPY);
    let w_enter = widget.clone();
    drop_target.connect_enter(move |_, _, _| {
        w_enter.add_css_class("mumbo-drop-active");
        gdk::DragAction::COPY
    });
    let w_leave = widget.clone();
    drop_target.connect_leave(move |_| {
        w_leave.remove_css_class("mumbo-drop-active");
    });
    let ctx_drop = Rc::clone(ctx);
    let w_drop = widget.clone();
    drop_target.connect_drop(move |_, value, _, _| {
        w_drop.remove_css_class("mumbo-drop-active");
        let Ok(file_list) = value.get::<gdk::FileList>() else {
            return false;
        };
        let files = file_list.files();
        if files.is_empty() {
            return false;
        }
        handle_selected_image_files(&ctx_drop, files);
        true
    });
    widget.add_controller(drop_target);
}

fn try_paste_clipboard_images(ctx: &Rc<UiContext>) -> bool {
    let clipboard = ctx.widgets.message_entry.clipboard();
    let formats = clipboard.formats();
    let has_files = formats.contains_type(gdk::FileList::static_type());
    let has_image_mime = ALLOWED_IMAGE_MIME_TYPES
        .iter()
        .any(|mime| formats.contain_mime_type(mime));
    let has_plain_text = formats.contain_mime_type("text/plain")
        || formats.contain_mime_type("text/plain;charset=utf-8");

    match decide_clipboard_paste(has_image_mime, has_files, has_plain_text) {
        PasteDecision::PassThroughText => false,
        PasteDecision::ReadImageTexture => {
            let (is_connected, has_join_token, pending_count) = match ctx.session.lock() {
                Ok(guard) => (
                    guard.is_connected(),
                    guard.active_join_token().is_some(),
                    guard.pending_attachments().len(),
                ),
                Err(_) => (false, false, 0),
            };
            if let Some(reason) = paste_rejection_message(
                is_connected,
                has_join_token,
                pending_count,
                MAX_ATTACHMENTS_PER_MESSAGE,
            ) {
                show_attachment_toast(ctx, "Cannot paste image", &reason);
                return true;
            }
            let ctx_tex = Rc::clone(ctx);
            clipboard.read_texture_async(None::<&gio::Cancellable>, move |res| match res {
                Ok(Some(texture)) => {
                    let png_bytes = texture.save_to_png_bytes();
                    enqueue_raw_image_bytes(
                        &ctx_tex,
                        png_bytes.as_ref().to_vec(),
                        "pasted-image.png".to_string(),
                    );
                }
                Ok(None) => {
                    show_attachment_toast(
                        &ctx_tex,
                        "Paste failed",
                        "Clipboard image could not be decoded.",
                    );
                }
                Err(err) => {
                    show_attachment_toast(&ctx_tex, "Paste failed", &err.to_string());
                }
            });
            true
        }
        PasteDecision::ReadImageFiles => {
            let ctx_files = Rc::clone(ctx);
            let clipboard_fallback = clipboard.clone();
            clipboard.read_value_async(
                gdk::FileList::static_type(),
                glib::Priority::DEFAULT,
                None::<&gio::Cancellable>,
                move |res| match res {
                    Ok(val) => {
                        let Ok(file_list) = val.get::<gdk::FileList>() else {
                            if has_plain_text {
                                fallback_paste_clipboard_text(&ctx_files, &clipboard_fallback);
                            } else {
                                show_attachment_toast(
                                    &ctx_files,
                                    "Paste failed",
                                    "Could not read clipboard file list.",
                                );
                            }
                            return;
                        };
                        let files = file_list.files();
                        let names: Vec<String> = files
                            .iter()
                            .map(|f| {
                                f.basename()
                                    .and_then(|p| {
                                        p.file_name().map(|n| n.to_string_lossy().into_owned())
                                    })
                                    .unwrap_or_default()
                            })
                            .collect();
                        let name_refs: Vec<&str> = names.iter().map(String::as_str).collect();
                        let (keep_indices, skipped) = partition_image_filenames(&name_refs);
                        let image_files: Vec<gio::File> = keep_indices
                            .into_iter()
                            .filter_map(|i| files.get(i).cloned())
                            .collect();

                        if image_files.is_empty() {
                            if has_plain_text {
                                fallback_paste_clipboard_text(&ctx_files, &clipboard_fallback);
                            } else {
                                show_attachment_toast(
                                    &ctx_files,
                                    "Paste rejected",
                                    "No supported image files found (PNG, JPEG, WebP, GIF).",
                                );
                            }
                            return;
                        }

                        let (is_connected, has_join_token, pending_count) =
                            match ctx_files.session.lock() {
                                Ok(guard) => (
                                    guard.is_connected(),
                                    guard.active_join_token().is_some(),
                                    guard.pending_attachments().len(),
                                ),
                                Err(_) => (false, false, 0),
                            };
                        if let Some(reason) = paste_rejection_message(
                            is_connected,
                            has_join_token,
                            pending_count,
                            MAX_ATTACHMENTS_PER_MESSAGE,
                        ) {
                            show_attachment_toast(&ctx_files, "Cannot paste image", &reason);
                            return;
                        }

                        handle_selected_image_files(&ctx_files, image_files);
                        if skipped > 0 {
                            show_attachment_toast(
                                &ctx_files,
                                "Mixed clipboard",
                                &format!("Skipped {skipped} non-image file(s)."),
                            );
                        }
                    }
                    Err(err) => {
                        if has_plain_text {
                            fallback_paste_clipboard_text(&ctx_files, &clipboard_fallback);
                        } else {
                            show_attachment_toast(&ctx_files, "Paste failed", &err.to_string());
                        }
                    }
                },
            );
            true
        }
    }
}

fn fallback_paste_clipboard_text(ctx: &Rc<UiContext>, clipboard: &gdk::Clipboard) {
    let entry_weak = ctx.widgets.message_entry.downgrade();
    clipboard.read_text_async(None::<&gio::Cancellable>, move |res| {
        if let Ok(Some(text)) = res {
            if let Some(entry) = entry_weak.upgrade() {
                entry.delete_selection();
                let mut pos = entry.position();
                entry.insert_text(text.as_str(), &mut pos);
                entry.set_position(pos);
            }
        }
    });
}

fn handle_selected_image_files(ctx: &Rc<UiContext>, files: Vec<gio::File>) {
    let max_source_bytes = MAX_UPLOAD_BYTES.saturating_mul(2);
    for file in files {
        let filename = file
            .basename()
            .and_then(|p| p.file_name().map(|n| n.to_string_lossy().into_owned()))
            .unwrap_or_else(|| "image.png".to_string());

        if let Some(path) = file.path() {
            let ctx_read = Rc::clone(ctx);
            let (tx, rx) = mpsc::channel();
            std::thread::spawn(move || {
                use std::io::Read;
                let res = (|| -> Result<Vec<u8>, String> {
                    let fh = std::fs::File::open(&path)
                        .map_err(|err| format!("Failed to open image file: {err}"))?;
                    let mut buf = Vec::new();
                    fh.take((max_source_bytes + 1) as u64)
                        .read_to_end(&mut buf)
                        .map_err(|err| format!("Failed to read image file: {err}"))?;
                    if buf.len() > max_source_bytes {
                        return Err(
                            "Selected image exceeds maximum source size (20 MiB).".to_string()
                        );
                    }
                    Ok(buf)
                })();
                let _ = tx.send(res);
            });
            let fname = filename.clone();
            glib::timeout_add_local(Duration::from_millis(16), move || match rx.try_recv() {
                Ok(Ok(bytes)) => {
                    enqueue_raw_image_bytes(&ctx_read, bytes, fname.clone());
                    glib::ControlFlow::Break
                }
                Ok(Err(err)) => {
                    show_attachment_toast(&ctx_read, "Image rejected", &err);
                    glib::ControlFlow::Break
                }
                Err(mpsc::TryRecvError::Empty) => glib::ControlFlow::Continue,
                Err(mpsc::TryRecvError::Disconnected) => glib::ControlFlow::Break,
            });
        } else {
            let ctx_load = Rc::clone(ctx);
            let fname = filename.clone();
            file.load_bytes_async(None::<&gio::Cancellable>, move |res| match res {
                Ok((bytes, _)) => {
                    if bytes.len() > max_source_bytes {
                        show_attachment_toast(
                            &ctx_load,
                            "Image rejected",
                            "Selected image exceeds maximum source size (20 MiB).",
                        );
                        return;
                    }
                    enqueue_raw_image_bytes(&ctx_load, bytes.as_ref().to_vec(), fname);
                }
                Err(err) => {
                    show_attachment_toast(&ctx_load, "Image rejected", &err.to_string());
                }
            });
        }
    }
}

fn enqueue_raw_image_bytes(ctx: &Rc<UiContext>, raw_bytes: Vec<u8>, filename: String) {
    let seq = ctx.next_pending_id.get();
    ctx.next_pending_id.set(seq.wrapping_add(1));
    let local_id = format!("pending-{seq}");

    let snap = match ctx.session.lock() {
        Ok(mut guard) => {
            if let Err(err) = guard.enqueue_pending_attachment(PendingAttachmentItem::preparing(
                local_id.clone(),
                filename.clone(),
            )) {
                show_attachment_toast(ctx, "Attachment limit", &err);
                return;
            }
            guard.snapshot()
        }
        Err(_) => return,
    };
    apply_snapshot(ctx, snap);

    let ctx_comp = Rc::clone(ctx);
    let lid_comp = local_id.clone();
    compress_image_async(raw_bytes, filename, move |res| match res {
        Ok(compressed) => {
            let snap = match ctx_comp.session.lock() {
                Ok(mut guard) => {
                    if guard.pending_attachment(&lid_comp).is_none() {
                        return;
                    }
                    guard.set_pending_attachment_compressed(&lid_comp, compressed);
                    guard.snapshot()
                }
                Err(_) => return,
            };
            apply_snapshot(&ctx_comp, snap);
            start_pending_attachment_upload(&ctx_comp, &lid_comp);
        }
        Err(err) => {
            let snap = match ctx_comp.session.lock() {
                Ok(mut guard) => {
                    guard.set_pending_attachment_status(
                        &lid_comp,
                        PendingAttachmentStatus::Failed { error: err },
                    );
                    guard.snapshot()
                }
                Err(_) => return,
            };
            apply_snapshot(&ctx_comp, snap);
        }
    });
}

fn retry_pending_attachment_upload(ctx: &Rc<UiContext>, local_id: &str) {
    let snap = match ctx.session.lock() {
        Ok(mut guard) => {
            if guard.pending_attachment(local_id).is_none() {
                return;
            }
            guard.set_pending_attachment_status(local_id, PendingAttachmentStatus::Uploading);
            guard.snapshot()
        }
        Err(_) => return,
    };
    apply_snapshot(ctx, snap);
    start_pending_attachment_upload(ctx, local_id);
}

fn start_pending_attachment_upload(ctx: &Rc<UiContext>, local_id: &str) {
    let (api_client, bearer_token, channel_id, item) = match ctx.session.lock() {
        Ok(guard) => (
            guard.api_client(),
            guard.active_join_token().map(str::to_string),
            guard.selected_channel_id().map(str::to_string),
            guard.pending_attachment(local_id).cloned(),
        ),
        Err(_) => return,
    };

    let Some(item) = item else {
        return;
    };
    let (Some(client), Some(token)) = (api_client, bearer_token) else {
        let msg = format!(
            "Join a channel to upload images (max {MAX_ATTACHMENTS_PER_MESSAGE} per message)."
        );
        if let Ok(mut guard) = ctx.session.lock() {
            guard.set_pending_attachment_status(
                local_id,
                PendingAttachmentStatus::Failed { error: msg },
            );
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(ctx, snap);
        }
        return;
    };

    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    let lid = local_id.to_string();
    std::thread::spawn(move || {
        let result = client.upload_attachment(
            &token,
            &item.compressed_bytes,
            &item.filename,
            &item.mime_type,
            channel_id.as_deref(),
        );
        let (snapshot, toast) = match session.lock() {
            Ok(mut guard) => {
                if guard.pending_attachment(&lid).is_none() {
                    return;
                }
                let toast = match result {
                    Ok(resp) => {
                        guard.record_attachment_metadata(resp.clone());
                        guard.set_pending_attachment_status(
                            &lid,
                            PendingAttachmentStatus::Ready {
                                attachment_id: resp.id,
                            },
                        );
                        None
                    }
                    Err(err) => {
                        let msg = err.to_string();
                        guard.set_pending_attachment_status(
                            &lid,
                            PendingAttachmentStatus::Failed { error: msg.clone() },
                        );
                        Some(ToastMessage::plain(
                            "Upload failed",
                            msg,
                            ToastSeverity::Error,
                        ))
                    }
                };
                (guard.snapshot(), toast)
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate { snapshot, toast });
    });
}

fn stop_active_sse(slot: &SseStopSlot) {
    if let Ok(mut guard) = slot.lock() {
        if let Some((_, _, flag)) = guard.take() {
            flag.store(true, Ordering::Release);
        }
    }
}

fn cancel_read_cursor_debounce(ctx: &Rc<UiContext>) {
    ctx.read_cursor_debounce_gen
        .set(ctx.read_cursor_debounce_gen.get().wrapping_add(1));
    ctx.read_cursor_debounce_target.borrow_mut().take();
    if let Some(id) = ctx.read_cursor_debounce_source.borrow_mut().take() {
        id.remove();
    }
}

fn restart_sse_if_scope_changed(ctx: &Rc<UiContext>, epoch: u64, snapshot: &SessionSnapshot) {
    let scope_gen = snapshot.session_scope_generation;
    if ctx.last_sse_epoch.get() == epoch && ctx.last_sse_scope_gen.get() == scope_gen {
        return;
    }
    if let Ok(guard) = ctx.sse_stop.lock() {
        if let Some((cur_epoch, cur_scope, _)) = guard.as_ref() {
            if *cur_epoch == epoch && *cur_scope == scope_gen {
                ctx.last_sse_epoch.set(epoch);
                ctx.last_sse_scope_gen.set(scope_gen);
                return;
            }
        }
    }
    let (client, token) = match ctx.session.lock() {
        Ok(guard) => {
            if !guard.is_connected() || guard.connection_epoch() != epoch {
                return;
            }
            let Some(c) = guard.api_client() else {
                return;
            };
            (c, guard.active_join_token().map(str::to_string))
        }
        Err(_) => return,
    };
    ctx.last_sse_epoch.set(epoch);
    ctx.last_sse_scope_gen.set(scope_gen);
    start_sse_loop(
        Arc::clone(&ctx.session),
        ctx.tx.clone(),
        Arc::clone(&ctx.sse_stop),
        client,
        epoch,
        scope_gen,
        token,
    );
}

fn fetch_channel_history_async(ctx: &Rc<UiContext>, channel_id: String) {
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || {
        let (client, epoch, scope_gen, server_key, identity, token, start_ev_seq) =
            match session.lock() {
                Ok(guard) => {
                    let Some(client) = guard.api_client() else {
                        return;
                    };
                    (
                        client,
                        guard.connection_epoch(),
                        guard.session_scope_generation(),
                        guard.server_key(),
                        guard.local_identity().map(str::to_string),
                        guard.active_join_token().map(str::to_string),
                        guard.event_sequence_applied(),
                    )
                }
                Err(_) => return,
            };
        let Ok(resp) = client.list_channel_messages(&channel_id, token.as_deref(), None, Some(50))
        else {
            return;
        };
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                if guard.connection_epoch() != epoch
                    || guard.session_scope_generation() != scope_gen
                    || guard.server_key() != server_key
                    || guard.local_identity().map(str::to_string) != identity
                    || guard.active_join_token().map(str::to_string) != token
                    || guard.event_sequence_applied() != start_ev_seq
                {
                    return;
                }
                if !guard.apply_channel_history(&channel_id, &resp) {
                    return;
                }
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });
}

fn cancel_deferred_post_join_refreshes(ctx: &Rc<UiContext>) {
    if let Some(src_id) = ctx.deferred_post_join_timer.borrow_mut().take() {
        src_id.remove();
    }
    let _ = ctx.deferred_post_join_queue.borrow_mut().cancel_all();
    ctx.last_deferred_channel.borrow_mut().take();
}

fn cancel_deferred_post_join_if_stale(ctx: &Rc<UiContext>, current_scope: DeferredPostJoinScope) {
    if ctx
        .deferred_post_join_queue
        .borrow_mut()
        .cancel_if_stale(current_scope)
    {
        if let Some(src_id) = ctx.deferred_post_join_timer.borrow_mut().take() {
            src_id.remove();
        }
        ctx.last_deferred_channel.borrow_mut().take();
    }
}

fn arm_deferred_post_join_timer(ctx: &Rc<UiContext>, delay_ms: u64) {
    if let Some(src_id) = ctx.deferred_post_join_timer.borrow_mut().take() {
        src_id.remove();
    }
    let ctx_weak = Rc::downgrade(ctx);
    let src_id = glib::timeout_add_local_once(Duration::from_millis(delay_ms.max(1)), move || {
        let Some(ctx) = ctx_weak.upgrade() else {
            return;
        };
        let _ = ctx.deferred_post_join_timer.borrow_mut().take();
        let (current_scope, join_token_now, selected_ch_now) = match ctx.session.lock() {
            Ok(guard) => {
                if !guard.is_connected() {
                    let _ = ctx.deferred_post_join_queue.borrow_mut().cancel_all();
                    ctx.last_deferred_channel.borrow_mut().take();
                    return;
                }
                (
                    guard.deferred_post_join_scope(),
                    guard.active_join_token().map(str::to_string),
                    guard.selected_channel_id().map(str::to_string),
                )
            }
            Err(_) => return,
        };
        let now_ms = ctx.search_clock_origin.elapsed().as_millis() as u64;
        let ready = ctx
            .deferred_post_join_queue
            .borrow_mut()
            .take_ready(now_ms, current_scope);
        if ready.is_empty() {
            let remaining = ctx
                .deferred_post_join_queue
                .borrow()
                .pending_deadline_ms()
                .map(|deadline| deadline.saturating_sub(now_ms));
            if let Some(rem) = remaining {
                arm_deferred_post_join_timer(&ctx, rem.max(1));
            } else {
                ctx.last_deferred_channel.borrow_mut().take();
            }
            return;
        }
        ctx.last_deferred_channel.borrow_mut().take();
        // Commit refresh-dedup markers only when the deferred batch actually fires
        // so cancelling a superseded batch never permanently drops pending refreshes.
        for task in ready {
            match task {
                DeferredPostJoinTask::LiveStreams { channel_id } => {
                    *ctx.last_live_fetch_channel.borrow_mut() = Some(channel_id.clone());
                    fetch_channel_live_streams_async(&ctx, channel_id, Some(current_scope));
                }
                DeferredPostJoinTask::ReadCursors { channel_id } => {
                    if let Some(ref tok) = join_token_now {
                        *ctx.last_cursor_refresh_token.borrow_mut() = Some(tok.clone());
                        *ctx.last_cursor_refresh_channel.borrow_mut() = selected_ch_now.clone();
                    }
                    fetch_channel_read_cursors_async(&ctx, channel_id, Some(current_scope));
                }
                DeferredPostJoinTask::DirectConversations => {
                    ctx.last_dm_refresh_scope_gen
                        .set(current_scope.session_scope_generation);
                    fetch_direct_conversations_async(&ctx, Some(current_scope));
                }
                DeferredPostJoinTask::PresenceRefresh => {
                    if let Some(ref tok) = join_token_now {
                        *ctx.last_cursor_refresh_token.borrow_mut() = Some(tok.clone());
                    }
                    fetch_presence_refresh_async(&ctx, current_scope);
                }
            }
        }
    });
    *ctx.deferred_post_join_timer.borrow_mut() = Some(src_id);
}

fn schedule_deferred_post_join_refreshes(
    ctx: &Rc<UiContext>,
    scope: DeferredPostJoinScope,
    selected_channel_id: Option<String>,
    tasks: Vec<DeferredPostJoinTask>,
) {
    let now_ms = ctx.search_clock_origin.elapsed().as_millis() as u64;
    let should_arm = ctx.deferred_post_join_queue.borrow_mut().schedule(
        scope,
        now_ms,
        POST_JOIN_DEFERRED_REFRESH_DELAY_MS,
        tasks,
    );
    *ctx.last_deferred_channel.borrow_mut() = selected_channel_id;
    if should_arm || ctx.deferred_post_join_timer.borrow().is_none() {
        arm_deferred_post_join_timer(ctx, POST_JOIN_DEFERRED_REFRESH_DELAY_MS);
    }
}

fn fetch_presence_refresh_async(ctx: &Rc<UiContext>, expected_scope: DeferredPostJoinScope) {
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || {
        let (client, server_key, identity, token) = match session.lock() {
            Ok(guard) => {
                if !guard.is_connected() || guard.deferred_post_join_scope() != expected_scope {
                    return;
                }
                let Some(client) = guard.api_client() else {
                    return;
                };
                (
                    client,
                    guard.server_key(),
                    guard.local_identity().map(str::to_string),
                    guard.active_join_token().map(str::to_string),
                )
            }
            Err(_) => return,
        };
        let Ok(presence) = client.list_presence() else {
            return;
        };
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                if !guard.is_connected()
                    || !DeferredPostJoinQueue::can_commit_response(
                        expected_scope,
                        guard.deferred_post_join_scope(),
                    )
                    || guard.server_key() != server_key
                    || guard.local_identity().map(str::to_string) != identity
                    || guard.active_join_token().map(str::to_string) != token
                {
                    return;
                }
                if !guard.apply_refreshed_presence_if_changed(presence) {
                    return;
                }
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });
}

fn fetch_channel_read_cursors_async(
    ctx: &Rc<UiContext>,
    channel_id: String,
    expected_scope: Option<DeferredPostJoinScope>,
) {
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || {
        let (client, epoch, scope_gen, server_key, identity, token) = match session.lock() {
            Ok(guard) => {
                if expected_scope.is_some_and(|s| guard.deferred_post_join_scope() != s) {
                    return;
                }
                let Some(client) = guard.api_client() else {
                    return;
                };
                let Some(tok) = guard.active_join_token().map(str::to_string) else {
                    return;
                };
                (
                    client,
                    guard.connection_epoch(),
                    guard.session_scope_generation(),
                    guard.server_key(),
                    guard.local_identity().map(str::to_string),
                    tok,
                )
            }
            Err(_) => return,
        };
        let Ok(resp) = client.get_channel_read_cursors(&channel_id, &token) else {
            return;
        };
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                if expected_scope.is_some_and(|s| {
                    !DeferredPostJoinQueue::can_commit_response(s, guard.deferred_post_join_scope())
                }) || guard.connection_epoch() != epoch
                    || guard.session_scope_generation() != scope_gen
                    || guard.server_key() != server_key
                    || guard.local_identity().map(str::to_string) != identity
                    || guard.active_join_token().map(str::to_string) != Some(token)
                {
                    return;
                }
                if !guard.apply_channel_read_cursors_response(&resp) {
                    return;
                }
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });
}

fn inspected_target_for_message(msg: &ChannelMessage) -> Option<InspectedMessageTarget> {
    if msg.is_system {
        return None;
    }
    let sid = msg.server_id.as_deref()?.trim();
    if sid.is_empty() {
        return None;
    }
    Some(InspectedMessageTarget {
        channel_id: msg.channel_id.clone(),
        message_id: msg.id,
        server_message_id: sid.to_string(),
        is_direct: msg.is_direct,
    })
}

fn format_read_timestamp_local_hhmm(raw: Option<&str>) -> Option<String> {
    let trimmed = raw?.trim();
    let ms = parse_rfc3339_millis(trimmed)?;
    let secs = ms.div_euclid(1_000);
    if let Ok(local) = glib::DateTime::from_unix_utc(secs).and_then(|dt| dt.to_local()) {
        return Some(format!("{:02}:{:02}", local.hour(), local.minute()));
    }
    format_read_timestamp_utc_hhmm(Some(trimmed))
}

#[allow(clippy::too_many_arguments)]
fn build_reader_avatar_widget(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    user_id: &str,
    display_name: &str,
    has_avatar: Option<bool>,
    avatar_etag: Option<&str>,
    size_px: i32,
    is_mini: bool,
) -> gtk::Box {
    let container = gtk::Box::new(gtk::Orientation::Horizontal, 0);
    container.set_size_request(size_px, size_px);
    container.set_halign(gtk::Align::Center);
    container.set_valign(gtk::Align::Center);
    container.set_overflow(gtk::Overflow::Hidden);
    container.add_css_class(if is_mini {
        "mumbo-reader-mini-avatar"
    } else {
        "mumbo-reader-inspector-avatar"
    });

    let seed = if user_id.trim().is_empty() {
        display_name
    } else {
        user_id
    };
    let color_class = initial_fallback_css_class(seed);
    let initial = initial_character(display_name, user_id);
    let fallback_lbl = gtk::Label::new(Some(&initial));
    fallback_lbl.set_hexpand(true);
    fallback_lbl.set_vexpand(true);
    fallback_lbl.set_halign(gtk::Align::Center);
    fallback_lbl.set_valign(gtk::Align::Center);
    container.add_css_class(color_class);
    container.append(&fallback_lbl);

    if has_avatar == Some(false) || user_id.trim().is_empty() || snapshot.server_key.is_empty() {
        return container;
    }

    let local_id = snapshot.local_identity.as_deref().unwrap_or("");
    let cache_key = AvatarCacheKey::new(&snapshot.server_key, local_id, user_id);
    let known_etag = normalize_etag(avatar_etag);
    let cached_entry = ctx.avatar_cache.get(&cache_key);

    if let Some(entry) = cached_entry.as_ref() {
        let etag_matches = match (known_etag.as_deref(), entry.etag.as_deref()) {
            (Some(want), Some(have)) => etags_match(Some(want), Some(have)),
            (None, _) => true,
            (Some(_), None) => false,
        };
        if etag_matches {
            if let (Some(bytes), Some(mime)) = (entry.bytes.as_deref(), entry.mime_type.as_deref())
            {
                let tex_key = DecodedTextureCacheKey::new(
                    TextureCacheKind::Avatar,
                    &snapshot.server_key,
                    local_id,
                    user_id.trim(),
                    entry.etag.as_deref().unwrap_or(""),
                );
                if let Some(tex) = ctx.texture_cache.get(&tex_key) {
                    let pic = gtk::Picture::for_paintable(&tex);
                    pic.set_content_fit(gtk::ContentFit::Cover);
                    pic.set_can_shrink(true);
                    pic.set_hexpand(true);
                    pic.set_vexpand(true);
                    container.remove_css_class(color_class);
                    container.remove(&fallback_lbl);
                    container.append(&pic);
                    return container;
                }
                let cont_weak = container.downgrade();
                let fb_weak = fallback_lbl.downgrade();
                decode_texture_async(
                    bytes.to_vec(),
                    Some(mime.to_string()),
                    ctx.texture_cache.clone(),
                    tex_key,
                    move |maybe_tex| {
                        let (Some(cont), Some(fb), Some(tex)) =
                            (cont_weak.upgrade(), fb_weak.upgrade(), maybe_tex)
                        else {
                            return;
                        };
                        let pic = gtk::Picture::for_paintable(&tex);
                        pic.set_content_fit(gtk::ContentFit::Cover);
                        pic.set_can_shrink(true);
                        pic.set_hexpand(true);
                        pic.set_vexpand(true);
                        cont.remove_css_class(color_class);
                        cont.remove(&fb);
                        cont.append(&pic);
                    },
                );
                return container;
            }
            if entry.not_found {
                return container;
            }
        }
    }

    // Only send `If-None-Match` when cached bytes actually exist locally; sending
    // the remote `ReadCursor.avatar_etag` on a cold cache causes a 304 empty body.
    let cached_bytes_for_304 = cached_entry.and_then(|e| {
        if let (Some(bytes), Some(mime)) = (e.bytes, e.mime_type) {
            Some((bytes, mime, e.etag))
        } else {
            None
        }
    });
    let if_none_match_header = cached_bytes_for_304
        .as_ref()
        .and_then(|(_, _, etag)| etag.as_deref())
        .map(|e| format!("\"{e}\""));

    let inflight_key = format!(
        "{}|{}|{}|{}",
        snapshot.server_key,
        local_id,
        user_id.trim(),
        known_etag.as_deref().unwrap_or("")
    );
    if !ctx
        .avatar_in_flight
        .borrow_mut()
        .insert(inflight_key.clone())
    {
        return container;
    }

    let session = Arc::clone(&ctx.session);
    let cache = Arc::clone(&ctx.avatar_cache);
    let inflight = Rc::clone(&ctx.avatar_in_flight);
    let uid = user_id.trim().to_string();
    let wanted_etag = known_etag;
    let container_weak = container.downgrade();
    let fallback_weak = fallback_lbl.downgrade();
    let color_class_static = color_class;

    let (client, epoch, scope_gen, server_key, identity, token) = match session.lock() {
        Ok(guard) => {
            let Some(c) = guard.api_client() else {
                inflight.borrow_mut().remove(&inflight_key);
                return container;
            };
            let Some(tok) = guard.active_join_token().map(str::to_string) else {
                inflight.borrow_mut().remove(&inflight_key);
                return container;
            };
            (
                c,
                guard.connection_epoch(),
                guard.session_scope_generation(),
                guard.server_key(),
                guard.local_identity().map(str::to_string),
                tok,
            )
        }
        Err(_) => {
            inflight.borrow_mut().remove(&inflight_key);
            return container;
        }
    };

    let tex_cache = ctx.texture_cache.clone();
    let (expected_session_gen, expected_channel_gen) = tex_cache.generations();
    let server_key_tex = snapshot.server_key.clone();
    let local_id_tex = local_id.to_string();
    spawn_to_main(
        move || {
            let res = client.fetch_user_avatar(&token, &uid, if_none_match_header.as_deref());
            let still_current = session
                .lock()
                .map(|g| {
                    g.connection_epoch() == epoch
                        && g.session_scope_generation() == scope_gen
                        && g.server_key() == server_key
                        && g.local_identity().map(str::to_string) == identity
                        && g.active_join_token().map(str::to_string) == Some(token.clone())
                })
                .unwrap_or(false);
            if !still_current {
                return None;
            }
            let (bytes, mime, effective_etag) = match res {
                Ok(AvatarDownloadResult::Data {
                    bytes,
                    mime_type,
                    etag,
                }) => {
                    let eff = normalize_etag(etag.as_deref()).or(wanted_etag);
                    cache.insert_data(cache_key, bytes.clone(), mime_type.clone(), eff.clone());
                    (bytes, mime_type, eff)
                }
                Ok(AvatarDownloadResult::NotFound) => {
                    cache.insert_not_found(cache_key, wanted_etag);
                    return None;
                }
                Ok(AvatarDownloadResult::NotModified) => cached_bytes_for_304?,
                Err(_) => return None,
            };
            let tex = crate::image_gallery::texture_from_bytes(&bytes, Some(&mime))?;
            let tex_key = DecodedTextureCacheKey::new(
                TextureCacheKind::Avatar,
                &server_key_tex,
                &local_id_tex,
                &uid,
                effective_etag.as_deref().unwrap_or(""),
            );
            let _ = tex_cache.insert_if_current(
                tex_key,
                tex.clone(),
                expected_session_gen,
                expected_channel_gen,
            );
            Some(tex)
        },
        move |maybe_tex| {
            inflight.borrow_mut().remove(&inflight_key);
            let (Some(cont), Some(fb), Some(tex)) =
                (container_weak.upgrade(), fallback_weak.upgrade(), maybe_tex)
            else {
                return;
            };
            let pic = gtk::Picture::for_paintable(&tex);
            pic.set_content_fit(gtk::ContentFit::Cover);
            pic.set_can_shrink(true);
            pic.set_hexpand(true);
            pic.set_vexpand(true);
            cont.remove_css_class(color_class_static);
            cont.remove(&fb);
            cont.append(&pic);
        },
    );

    container
}

fn build_reader_avatar_stack(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    readers: &[ReadCursor],
    locale: ReaderLocale,
) -> gtk::Fixed {
    let (visible, overflow_count) = slice_avatar_stack(readers, MAX_VISIBLE_MINI_AVATARS);
    let fixed = gtk::Fixed::new();
    fixed.set_valign(gtk::Align::Center);
    fixed.set_overflow(gtk::Overflow::Visible);

    // Insert back-to-front so leading avatars paint on top matching Apple `.zIndex(count - index)`.
    if overflow_count > 0 {
        let cap_lbl = gtk::Label::new(Some(&format!("+{overflow_count}")));
        cap_lbl.add_css_class("mumbo-reader-overflow-capsule");
        cap_lbl.set_size_request(OVERFLOW_CAPSULE_MIN_WIDTH, OVERFLOW_CAPSULE_HEIGHT);
        cap_lbl.set_halign(gtk::Align::Center);
        cap_lbl.set_valign(gtk::Align::Center);
        let x = (visible.len() as i32) * MINI_AVATAR_STEP;
        fixed.put(&cap_lbl, f64::from(x), 0.0);
    }

    for (index, reader) in visible.iter().enumerate().rev() {
        let display_name = reader
            .display_name
            .as_deref()
            .filter(|s| !s.trim().is_empty())
            .unwrap_or(&reader.identity);
        let avatar = build_reader_avatar_widget(
            ctx,
            snapshot,
            &reader.identity,
            display_name,
            reader.has_avatar,
            reader.avatar_etag.as_deref(),
            MINI_AVATAR_SIZE,
            true,
        );
        let x = (index as i32) * MINI_AVATAR_STEP;
        fixed.put(&avatar, f64::from(x), 0.0);
    }

    let refs: Vec<&ReadCursor> = readers.iter().collect();
    if let Some(summary) = format_reader_summary_localized(&refs, 2, locale) {
        fixed.update_property(&[gtk::accessible::Property::Label(&summary)]);
    }
    fixed
}

fn wire_reader_receipt_button(
    ctx: &Rc<UiContext>,
    button: &gtk::Button,
    target: InspectedMessageTarget,
) {
    let ctx_open = Rc::clone(ctx);
    let btn_weak = button.downgrade();
    button.connect_clicked(move |_| {
        if let Some(anchor) = btn_weak.upgrade() {
            open_reader_inspector_popover(&ctx_open, &anchor, target.clone());
        }
    });
}

fn close_active_message_context_popover(ctx: &Rc<UiContext>) {
    let prev = ctx.active_message_context_popover.borrow_mut().take();
    if let Some(prev_pop) = prev.and_then(glib::WeakRef::upgrade) {
        prev_pop.popdown();
    }
}

fn attach_label_read_by_context_menu(
    ctx: &Rc<UiContext>,
    label: &gtk::Label,
    msg: ChannelMessage,
    target: Option<InspectedMessageTarget>,
    locale: ReaderLocale,
) {
    let right_click = gtk::GestureClick::new();
    right_click.set_button(3);
    right_click.set_propagation_phase(gtk::PropagationPhase::Capture);

    let ctx_rc = Rc::clone(ctx);
    let lbl_weak = label.downgrade();
    right_click.connect_pressed(move |gesture, _, x, y| {
        let Some(anchor) = lbl_weak.upgrade() else {
            return;
        };
        // Claim button-3 in capture phase so GtkLabel's built-in menu never runs,
        // never auto-selects the word under the cursor, and preserves any selection.
        gesture.set_state(gtk::EventSequenceState::Claimed);

        present_unified_message_context_menu(
            &ctx_rc,
            anchor.upcast_ref::<gtk::Widget>(),
            x,
            y,
            &msg,
            target.clone(),
            Some(anchor.downgrade()),
            None,
            locale,
        );
    });

    label.add_controller(right_click);
}

#[allow(clippy::too_many_arguments)]
fn present_unified_message_context_menu(
    ctx: &Rc<UiContext>,
    anchor: &gtk::Widget,
    x: f64,
    y: f64,
    msg: &ChannelMessage,
    read_by_target: Option<InspectedMessageTarget>,
    label_for_copy: Option<glib::WeakRef<gtk::Label>>,
    media_req: Option<MediaContextMenuRequest>,
    locale: ReaderLocale,
) {
    close_active_message_context_popover(ctx);

    let (local_identity, can_moderate) = {
        let snap = ctx.latest_snapshot.borrow();
        (snap.local_identity.clone(), snap.can_moderate_participants)
    };
    let can_edit = can_edit_message(msg, local_identity.as_deref());
    let can_delete = can_delete_message(msg, local_identity.as_deref(), can_moderate);
    let has_server_id = msg
        .server_id
        .as_deref()
        .is_some_and(|sid| !sid.trim().is_empty());

    let layout_action = media_req
        .as_ref()
        .and_then(|req| req.layout_toggle.as_ref())
        .map(|(mode, _)| match mode {
            PhotoStackMode::Stack => ImageLayoutToggleAction::ShowAsGrid,
            PhotoStackMode::Grid => ImageLayoutToggleAction::ShowAsStack,
        });
    let (is_expired, can_copy_image, can_open_ql) = match media_req.as_ref() {
        Some(req) => (req.is_expired, req.can_copy_image, req.can_open_quick_look),
        None => (true, false, false),
    };
    let model = resolve_unified_image_context_menu(
        is_expired,
        can_copy_image,
        can_open_ql,
        layout_action,
        &msg.body,
        msg.deleted_at.is_some(),
        msg.is_system,
        has_server_id,
        can_edit,
        can_delete,
        read_by_target.is_some(),
    );

    let selected_text = label_for_copy
        .as_ref()
        .and_then(glib::WeakRef::upgrade)
        .and_then(|l| {
            l.selection_bounds()
                .and_then(|(s, e)| extract_label_selected_text(l.text().as_str(), s, e))
        });
    let live_copy_action = if media_req.is_some() {
        model.copy_text_action.clone()
    } else if msg.is_system {
        crate::chat_presentation::MessageCopyAction::None
    } else {
        resolve_message_copy_action(
            &msg.body,
            msg.deleted_at.is_some(),
            selected_text.as_deref(),
        )
    };

    if !model.has_message_actions() && !model.has_image_actions() {
        return;
    }

    let menu_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    menu_box.add_css_class("mumbo-liquid-glass-popover");
    menu_box.set_margin_start(6);
    menu_box.set_margin_end(6);
    menu_box.set_margin_top(6);
    menu_box.set_margin_bottom(6);

    let popover = gtk::Popover::new();
    popover.set_parent(anchor);
    popover.set_has_arrow(false);
    popover.set_autohide(true);
    popover.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));

    // 1. Quick Reactions row (`👍 ❤️ 😂 🎉 😮 😢`) + `More Emoji…`
    if !model.quick_reaction_emojis.is_empty() {
        let emoji_bar = gtk::Box::new(gtk::Orientation::Horizontal, 2);
        emoji_bar.set_halign(gtk::Align::Center);
        emoji_bar.set_margin_bottom(2);
        for &emoji in model.quick_reaction_emojis {
            let btn = gtk::Button::with_label(emoji);
            btn.add_css_class("flat");
            btn.add_css_class("mumbo-quick-emoji-btn");
            btn.set_tooltip_text(Some(emoji));
            btn.update_property(&[gtk::accessible::Property::Label(emoji)]);
            let pop_e = popover.clone();
            let ctx_e = Rc::clone(ctx);
            let msg_e = msg.clone();
            let emoji_owned = emoji.to_string();
            btn.connect_clicked(move |_| {
                pop_e.popdown();
                trigger_toggle_message_reaction(&ctx_e, msg_e.clone(), emoji_owned.clone());
            });
            emoji_bar.append(&btn);
        }
        menu_box.append(&emoji_bar);

        if model.shows_more_emoji {
            let more_item = make_overflow_menu_button(menu_more_emoji_label(locale), false);
            let pop_more = popover.clone();
            let ctx_more = Rc::clone(ctx);
            let msg_more = msg.clone();
            let anchor_more = anchor.downgrade();
            more_item.connect_clicked(move |_| {
                pop_more.popdown();
                if let Some(a) = anchor_more.upgrade() {
                    open_more_emoji_picker_popover(&ctx_more, &a, msg_more.clone());
                }
            });
            menu_box.append(&more_item);
        }
        menu_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
    }

    // 2. Copy Text / Copy / Copy Selected Text (strictly omitted for empty-body image messages)
    if let Some(default_copy_label) = live_copy_action.menu_label(locale) {
        let copy_label = if media_req.is_some() {
            menu_copy_text_label(locale)
        } else {
            default_copy_label
        };
        let copy_item = make_overflow_menu_button(copy_label, false);
        let pop_copy = popover.clone();
        let lbl_copy = label_for_copy;
        let raw_body_copy = msg.body.clone();
        let is_deleted = msg.deleted_at.is_some();
        copy_item.connect_clicked(move |_| {
            let live_selected = lbl_copy
                .as_ref()
                .and_then(glib::WeakRef::upgrade)
                .and_then(|l| {
                    l.selection_bounds()
                        .and_then(|(s, e)| extract_label_selected_text(l.text().as_str(), s, e))
                });
            let resolved =
                resolve_message_copy_action(&raw_body_copy, is_deleted, live_selected.as_deref());
            if let Some((payload, display)) = resolved
                .payload()
                .and_then(|p| gdk::Display::default().map(|d| (p, d)))
            {
                display.clipboard().set_text(payload);
            }
            pop_copy.popdown();
        });
        menu_box.append(&copy_item);
    }

    // 3. Reply
    if model.shows_reply {
        let reply_item = make_overflow_menu_button(menu_reply_message_label(locale), false);
        let pop_reply = popover.clone();
        let ctx_reply = Rc::clone(ctx);
        let msg_reply = msg.clone();
        reply_item.connect_clicked(move |_| {
            pop_reply.popdown();
            start_replying_message(&ctx_reply, msg_reply.clone());
        });
        menu_box.append(&reply_item);
    }

    // 4. Edit (author-only when applicable)
    if model.shows_edit {
        let edit_item = make_overflow_menu_button(menu_edit_message_label(locale), false);
        let pop_edit = popover.clone();
        let ctx_edit = Rc::clone(ctx);
        let msg_edit = msg.clone();
        edit_item.connect_clicked(move |_| {
            pop_edit.popdown();
            start_editing_message(&ctx_edit, msg_edit.clone());
        });
        menu_box.append(&edit_item);
    }

    // 5. Read By…
    if let Some(target_open) = read_by_target.filter(|_| model.shows_read_by) {
        let read_by_item = make_overflow_menu_button(menu_read_by_label(locale), false);
        let pop_read_by = popover.clone();
        let ctx_open = Rc::clone(ctx);
        let anchor_open = anchor.downgrade();
        read_by_item.connect_clicked(move |_| {
            pop_read_by.popdown();
            if let Some(a) = anchor_open.upgrade() {
                open_reader_inspector_popover(&ctx_open, &a, target_open.clone());
            }
        });
        menu_box.append(&read_by_item);
    }

    // 6. Delete (destructive; author or channel moderator, never other's DM)
    if model.shows_delete {
        let delete_item = make_overflow_menu_button(menu_delete_message_label(locale), true);
        let pop_del = popover.clone();
        let ctx_del = Rc::clone(ctx);
        let msg_del = msg.clone();
        delete_item.connect_clicked(move |_| {
            pop_del.popdown();
            open_delete_message_confirm_dialog(&ctx_del, msg_del.clone());
        });
        menu_box.append(&delete_item);
    }

    // 7. Unified Image Actions (Copy Image, Open in Quick Look, Show as Grid / Show as Stack)
    if let Some(req) = media_req.filter(|_| model.has_image_actions()) {
        if model.has_message_actions() {
            menu_box.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        }
        if model.shows_copy_image {
            let copy_img_item = make_overflow_menu_button(menu_copy_image_label(locale), false);
            copy_img_item.set_sensitive(model.copy_image_enabled);
            let pop_ci = popover.clone();
            let copy_fn = Rc::clone(&req.copy_image);
            copy_img_item.connect_clicked(move |_| {
                pop_ci.popdown();
                copy_fn();
            });
            menu_box.append(&copy_img_item);
        }
        if model.shows_open_in_quick_look {
            let ql_item = make_overflow_menu_button(menu_open_quick_look_label(locale), false);
            let pop_ql = popover.clone();
            let open_fn = Rc::clone(&req.open_quick_look);
            ql_item.connect_clicked(move |_| {
                pop_ql.popdown();
                open_fn();
            });
            menu_box.append(&ql_item);
        }
        if let (Some(toggle_action), Some((_, toggle_fn))) =
            (model.layout_toggle, req.layout_toggle.as_ref())
        {
            let toggle_item = make_overflow_menu_button(
                menu_image_layout_toggle_label(toggle_action, locale),
                false,
            );
            let pop_tg = popover.clone();
            let tf = Rc::clone(toggle_fn);
            toggle_item.connect_clicked(move |_| {
                pop_tg.popdown();
                tf();
            });
            menu_box.append(&toggle_item);
        }
    }

    let ctx_closed = Rc::downgrade(ctx);
    popover.connect_closed(move |closed_pop| {
        if let Some(ctx) = ctx_closed.upgrade() {
            let is_current = ctx
                .active_message_context_popover
                .borrow()
                .as_ref()
                .and_then(glib::WeakRef::upgrade)
                .as_ref()
                .is_some_and(|p| p == closed_pop);
            if is_current {
                *ctx.active_message_context_popover.borrow_mut() = None;
            }
        }
        if closed_pop.parent().is_some() {
            closed_pop.unparent();
        }
    });
    *ctx.active_message_context_popover.borrow_mut() = Some(popover.downgrade());
    popover.set_child(Some(&menu_box));
    popover.popup();
}

fn open_more_emoji_picker_popover(ctx: &Rc<UiContext>, anchor: &gtk::Widget, msg: ChannelMessage) {
    close_active_message_context_popover(ctx);
    let popover = gtk::Popover::new();
    popover.set_parent(anchor);
    popover.set_autohide(true);

    let root = gtk::Box::new(gtk::Orientation::Vertical, 6);
    root.add_css_class("mumbo-liquid-glass-popover");
    root.set_margin_start(8);
    root.set_margin_end(8);
    root.set_margin_top(8);
    root.set_margin_bottom(8);

    let grid = gtk::Grid::new();
    grid.set_row_spacing(3);
    grid.set_column_spacing(3);
    for (idx, &emoji) in MORE_REACTION_EMOJIS.iter().enumerate() {
        let btn = gtk::Button::with_label(emoji);
        btn.add_css_class("flat");
        btn.add_css_class("mumbo-quick-emoji-btn");
        btn.update_property(&[gtk::accessible::Property::Label(emoji)]);
        let pop_e = popover.clone();
        let ctx_e = Rc::clone(ctx);
        let msg_e = msg.clone();
        let emoji_owned = emoji.to_string();
        btn.connect_clicked(move |_| {
            pop_e.popdown();
            trigger_toggle_message_reaction(&ctx_e, msg_e.clone(), emoji_owned.clone());
        });
        grid.attach(&btn, (idx % 6) as i32, (idx / 6) as i32, 1, 1);
    }
    root.append(&grid);

    let custom_entry = gtk::Entry::new();
    custom_entry.set_placeholder_text(Some(if matches!(ctx.reader_locale, ReaderLocale::ZhHans) {
        "输入自定义表情…"
    } else {
        "Custom emoji…"
    }));
    let pop_c = popover.clone();
    let ctx_c = Rc::clone(ctx);
    let msg_c = msg.clone();
    custom_entry.connect_activate(move |entry| {
        let raw = entry.text().trim().to_string();
        if !raw.is_empty() {
            pop_c.popdown();
            trigger_toggle_message_reaction(&ctx_c, msg_c.clone(), raw);
        }
    });
    root.append(&custom_entry);

    let key_ctrl = gtk::EventControllerKey::new();
    let pop_esc = popover.clone();
    key_ctrl.connect_key_pressed(move |_, key, _, _| {
        if key == gdk::Key::Escape {
            pop_esc.popdown();
            return glib::Propagation::Stop;
        }
        glib::Propagation::Proceed
    });
    popover.add_controller(key_ctrl);

    let ctx_closed = Rc::downgrade(ctx);
    popover.connect_closed(move |closed_pop| {
        if let Some(ctx) = ctx_closed.upgrade() {
            let is_current = ctx
                .active_message_context_popover
                .borrow()
                .as_ref()
                .and_then(glib::WeakRef::upgrade)
                .as_ref()
                .is_some_and(|p| p == closed_pop);
            if is_current {
                *ctx.active_message_context_popover.borrow_mut() = None;
            }
        }
        if closed_pop.parent().is_some() {
            closed_pop.unparent();
        }
    });
    *ctx.active_message_context_popover.borrow_mut() = Some(popover.downgrade());
    popover.set_child(Some(&root));
    popover.popup();
}

fn build_message_reactions_row(
    ctx: &Rc<UiContext>,
    msg: &ChannelMessage,
    prev_emojis: Option<&HashSet<String>>,
) -> Option<gtk::Widget> {
    if msg.is_system || msg.deleted_at.is_some() || msg.reactions.is_empty() {
        return None;
    }
    let anim_on = animations_enabled();
    let locale = ctx.reader_locale;
    let outer = gtk::Box::new(gtk::Orientation::Vertical, 4);
    outer.set_margin_top(2);
    outer.set_halign(if msg.is_local {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });
    if msg.is_local {
        outer.set_margin_end(TAIL_WIDTH);
    } else {
        outer.set_margin_start(TAIL_WIDTH);
    }

    let chunks: Vec<&[mumbo_core::ReactionSummary]> = msg.reactions.chunks(6).collect();
    let last_chunk_idx = chunks.len().saturating_sub(1);
    for (chunk_idx, chunk) in chunks.iter().enumerate() {
        let row = gtk::Box::new(gtk::Orientation::Horizontal, 4);
        row.set_halign(if msg.is_local {
            gtk::Align::End
        } else {
            gtk::Align::Start
        });
        for rx in *chunk {
            let content = gtk::Box::new(gtk::Orientation::Horizontal, 4);
            let emoji_lbl = gtk::Label::new(Some(&rx.emoji));
            emoji_lbl.add_css_class("mumbo-reaction-emoji");
            let count_lbl = gtk::Label::new(Some(&rx.count.to_string()));
            content.append(&emoji_lbl);
            content.append(&count_lbl);

            let pill = gtk::Button::new();
            pill.add_css_class("flat");
            pill.add_css_class("mumbo-reaction-pill");
            if rx.reacted_by_me {
                pill.add_css_class("mumbo-reaction-pill-active");
            }
            if anim_on && prev_emojis.is_some_and(|prev| !prev.contains(&rx.emoji)) {
                pill.add_css_class("mumbo-reaction-pill-enter");
            }
            pill.set_child(Some(&content));
            let a11y =
                format_reaction_pill_a11y_label(&rx.emoji, rx.count, rx.reacted_by_me, locale);
            pill.update_property(&[gtk::accessible::Property::Label(&a11y)]);

            let ctx_rx = Rc::clone(ctx);
            let msg_rx = msg.clone();
            let emoji_rx = rx.emoji.clone();
            pill.connect_clicked(move |_| {
                trigger_toggle_message_reaction(&ctx_rx, msg_rx.clone(), emoji_rx.clone());
            });
            row.append(&pill);
        }

        if chunk_idx == last_chunk_idx
            && msg
                .server_id
                .as_deref()
                .is_some_and(|sid| !sid.trim().is_empty())
        {
            let add_btn = gtk::Button::from_icon_name("list-add-symbolic");
            add_btn.add_css_class("flat");
            add_btn.add_css_class("mumbo-reaction-pill");
            add_btn.add_css_class("mumbo-reaction-add-btn");
            add_btn.set_tooltip_text(Some(menu_more_emoji_label(locale)));
            add_btn.update_property(&[gtk::accessible::Property::Label(menu_more_emoji_label(
                locale,
            ))]);
            let ctx_add = Rc::clone(ctx);
            let msg_add = msg.clone();
            add_btn.connect_clicked(move |btn| {
                open_more_emoji_picker_popover(
                    &ctx_add,
                    btn.upcast_ref::<gtk::Widget>(),
                    msg_add.clone(),
                );
            });
            row.append(&add_btn);
        }

        outer.append(&row);
    }

    Some(outer.upcast())
}

fn build_reply_quote_widget(
    ctx: &Rc<UiContext>,
    timeline: &[ChannelMessage],
    msg: &ChannelMessage,
    locale: ReaderLocale,
) -> Option<gtk::Widget> {
    let reply_id = msg
        .reply_to_id
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty())?;
    let quoted = timeline
        .iter()
        .find(|m| m.server_id.as_deref() == Some(reply_id));

    let col = gtk::Box::new(gtk::Orientation::Vertical, 1);
    let target_local_id = match quoted {
        Some(q) if q.deleted_at.is_none() => {
            let sender_lbl = gtk::Label::new(Some(&q.sender_display_name));
            sender_lbl.add_css_class("mumbo-reply-quote-sender");
            sender_lbl.set_xalign(0.0);
            sender_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
            col.append(&sender_lbl);

            let preview = if !q.body.trim().is_empty() {
                q.body.trim().replace('\n', " ")
            } else if !q.attachment_ids.is_empty() {
                "[Image]".to_string()
            } else {
                String::new()
            };
            let body_lbl = gtk::Label::new(Some(&preview));
            body_lbl.add_css_class("mumbo-reply-quote-body");
            body_lbl.set_xalign(0.0);
            body_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
            body_lbl.set_max_width_chars(36);
            col.append(&body_lbl);
            Some(q.id)
        }
        Some(_) => {
            let lbl = gtk::Label::new(Some(original_message_deleted_label(locale)));
            lbl.add_css_class("mumbo-reply-quote-body");
            lbl.set_xalign(0.0);
            col.append(&lbl);
            None
        }
        None => {
            let lbl = gtk::Label::new(Some(original_message_unavailable_label(locale)));
            lbl.add_css_class("mumbo-reply-quote-body");
            lbl.set_xalign(0.0);
            col.append(&lbl);
            None
        }
    };

    let btn = gtk::Button::new();
    btn.add_css_class("flat");
    btn.add_css_class("mumbo-reply-quote");
    btn.set_child(Some(&col));
    btn.set_halign(if msg.is_local {
        gtk::Align::End
    } else {
        gtk::Align::Start
    });
    if msg.is_local {
        btn.set_margin_end(TAIL_WIDTH);
    } else {
        btn.set_margin_start(TAIL_WIDTH);
    }

    let ctx_q = Rc::clone(ctx);
    let was_deleted = quoted.is_some_and(|q| q.deleted_at.is_some());
    btn.connect_clicked(move |_| {
        if let Some(local_id) = target_local_id {
            scroll_and_highlight_message(&ctx_q, local_id);
        } else if was_deleted {
            show_composer_notice(&ctx_q, original_message_deleted_label(ctx_q.reader_locale));
        } else {
            show_composer_notice(
                &ctx_q,
                original_message_unavailable_label(ctx_q.reader_locale),
            );
        }
    });

    Some(btn.upcast())
}

fn trigger_toggle_message_reaction(ctx: &Rc<UiContext>, msg: ChannelMessage, emoji: String) {
    let Some(server_msg_id) = msg.server_id.clone().filter(|s| !s.trim().is_empty()) else {
        return;
    };
    let is_dm = msg.is_direct;
    let target_id = if is_dm {
        msg.direct_peer.clone().unwrap_or_default()
    } else {
        msg.channel_id.clone()
    };
    if target_id.trim().is_empty() {
        return;
    }

    let (adding, previous, client, token, epoch, scope_gen, server_key, identity, next_snap) =
        match ctx.session.lock() {
            Ok(mut guard) => {
                let (Some(api_client), Some(bearer_token)) = (
                    guard.api_client(),
                    guard.active_join_token().map(str::to_string),
                ) else {
                    return;
                };
                let Some((adding, previous)) =
                    guard.begin_local_reaction_toggle(is_dm, &target_id, &server_msg_id, &emoji)
                else {
                    return;
                };
                (
                    adding,
                    previous,
                    api_client,
                    bearer_token,
                    guard.connection_epoch(),
                    guard.session_scope_generation(),
                    guard.server_key(),
                    guard.local_identity().map(str::to_string),
                    guard.snapshot(),
                )
            }
            Err(_) => return,
        };
    apply_snapshot(ctx, next_snap);

    let ctx_cb = Rc::clone(ctx);
    let session = Arc::clone(&ctx.session);
    let target_worker = target_id.clone();
    let msg_worker = server_msg_id.clone();
    let token_worker = token.clone();
    spawn_to_main(
        move || {
            if is_dm {
                client.set_direct_message_reaction(
                    &token_worker,
                    &target_worker,
                    &msg_worker,
                    &emoji,
                    adding,
                )
            } else {
                client.set_channel_message_reaction(
                    &token_worker,
                    &target_worker,
                    &msg_worker,
                    &emoji,
                    adding,
                )
            }
        },
        move |result| match result {
            Ok(resp) => {
                let snap_opt = match session.lock() {
                    Ok(mut guard) => {
                        if !guard.is_connected()
                            || guard.connection_epoch() != epoch
                            || guard.session_scope_generation() != scope_gen
                            || guard.server_key() != server_key
                            || guard.local_identity().map(str::to_string) != identity
                            || guard.active_join_token().map(str::to_string).as_deref()
                                != Some(token.as_str())
                        {
                            return;
                        }
                        if guard.confirm_local_reaction(
                            is_dm,
                            &target_id,
                            &server_msg_id,
                            resp.reactions,
                        ) {
                            Some(guard.snapshot())
                        } else {
                            None
                        }
                    }
                    Err(_) => None,
                };
                if let Some(snap) = snap_opt {
                    apply_snapshot(&ctx_cb, snap);
                }
            }
            Err(_) => {
                let snap_opt = match session.lock() {
                    Ok(mut guard) => {
                        if !guard.is_connected()
                            || guard.connection_epoch() != epoch
                            || guard.session_scope_generation() != scope_gen
                            || guard.server_key() != server_key
                            || guard.local_identity().map(str::to_string) != identity
                            || guard.active_join_token().map(str::to_string).as_deref()
                                != Some(token.as_str())
                        {
                            return;
                        }
                        let _ = guard.rollback_local_reaction(
                            is_dm,
                            &target_id,
                            &server_msg_id,
                            previous,
                        );
                        Some(guard.snapshot())
                    }
                    Err(_) => None,
                };
                if let Some(snap) = snap_opt {
                    apply_snapshot(&ctx_cb, snap);
                    let notice = if matches!(ctx_cb.reader_locale, ReaderLocale::ZhHans) {
                        "无法更新回应，请重试。"
                    } else {
                        "Could not update reaction. Please try again."
                    };
                    show_composer_notice(&ctx_cb, notice);
                }
            }
        },
    );
}

fn open_delete_message_confirm_dialog(ctx: &Rc<UiContext>, msg: ChannelMessage) {
    let locale = ctx.reader_locale;
    let win = gtk::Window::new();
    win.set_title(Some(delete_message_confirm_title(locale)));
    win.set_modal(true);
    win.set_transient_for(Some(&ctx.widgets.window));
    win.set_default_size(360, 150);

    let body = gtk::Box::new(gtk::Orientation::Vertical, 12);
    body.set_margin_start(18);
    body.set_margin_end(18);
    body.set_margin_top(18);
    body.set_margin_bottom(18);

    let heading = gtk::Label::new(Some(delete_message_confirm_title(locale)));
    heading.add_css_class("title-4");
    heading.set_xalign(0.0);
    body.append(&heading);

    let desc = gtk::Label::new(Some(delete_message_confirm_body(locale)));
    desc.add_css_class("dim-label");
    desc.set_wrap(true);
    desc.set_xalign(0.0);
    body.append(&desc);

    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    actions.set_halign(gtk::Align::End);
    let cancel_btn = gtk::Button::with_label(if matches!(locale, ReaderLocale::ZhHans) {
        "取消"
    } else {
        "Cancel"
    });
    let win_cancel = win.clone();
    cancel_btn.connect_clicked(move |_| {
        win_cancel.close();
    });
    let confirm_btn = gtk::Button::with_label(menu_delete_message_label(locale));
    confirm_btn.add_css_class("destructive-action");
    let ctx_del = Rc::clone(ctx);
    let win_confirm = win.clone();
    confirm_btn.connect_clicked(move |_| {
        win_confirm.close();
        execute_delete_message(&ctx_del, msg.clone());
    });
    actions.append(&cancel_btn);
    actions.append(&confirm_btn);
    body.append(&actions);

    win.set_child(Some(&body));
    win.present();
}

fn execute_delete_message(ctx: &Rc<UiContext>, msg: ChannelMessage) {
    let Some(server_msg_id) = msg.server_id.clone().filter(|s| !s.trim().is_empty()) else {
        return;
    };
    let is_dm = msg.is_direct;
    let target_id = if is_dm {
        msg.direct_peer.clone().unwrap_or_default()
    } else {
        msg.channel_id.clone()
    };
    if target_id.trim().is_empty() {
        return;
    }

    let (previous, client, token, epoch, scope_gen, server_key, identity, next_snap) =
        match ctx.session.lock() {
            Ok(mut guard) => {
                let (Some(api_client), Some(bearer_token)) = (
                    guard.api_client(),
                    guard.active_join_token().map(str::to_string),
                ) else {
                    return;
                };
                let Some(prev) = guard.begin_local_delete(is_dm, &target_id, &server_msg_id) else {
                    return;
                };
                (
                    prev,
                    api_client,
                    bearer_token,
                    guard.connection_epoch(),
                    guard.session_scope_generation(),
                    guard.server_key(),
                    guard.local_identity().map(str::to_string),
                    guard.snapshot(),
                )
            }
            Err(_) => return,
        };
    apply_snapshot(ctx, next_snap);

    let ctx_cb = Rc::clone(ctx);
    let session = Arc::clone(&ctx.session);
    let target_worker = target_id.clone();
    let token_worker = token.clone();
    spawn_to_main(
        move || {
            if is_dm {
                client.delete_direct_message(&token_worker, &target_worker, &server_msg_id)
            } else {
                client.delete_channel_message(&token_worker, &target_worker, &server_msg_id)
            }
        },
        move |result| match result {
            Ok(resp) => {
                let snap_opt = match session.lock() {
                    Ok(mut guard) => {
                        if !guard.is_connected()
                            || guard.connection_epoch() != epoch
                            || guard.session_scope_generation() != scope_gen
                            || guard.server_key() != server_key
                            || guard.local_identity().map(str::to_string) != identity
                            || guard.active_join_token().map(str::to_string).as_deref()
                                != Some(token.as_str())
                        {
                            return;
                        }
                        if guard.confirm_local_delete(is_dm, &target_id, &resp.message) {
                            Some(guard.snapshot())
                        } else {
                            None
                        }
                    }
                    Err(_) => None,
                };
                if let Some(snap) = snap_opt {
                    apply_snapshot(&ctx_cb, snap);
                }
            }
            Err(_) => {
                let snap_opt = match session.lock() {
                    Ok(mut guard) => {
                        if !guard.is_connected()
                            || guard.connection_epoch() != epoch
                            || guard.session_scope_generation() != scope_gen
                            || guard.server_key() != server_key
                            || guard.local_identity().map(str::to_string) != identity
                            || guard.active_join_token().map(str::to_string).as_deref()
                                != Some(token.as_str())
                        {
                            return;
                        }
                        let _ = guard.rollback_local_delete(previous);
                        Some(guard.snapshot())
                    }
                    Err(_) => None,
                };
                if let Some(snap) = snap_opt {
                    apply_snapshot(&ctx_cb, snap);
                    let notice = if matches!(ctx_cb.reader_locale, ReaderLocale::ZhHans) {
                        "无法删除消息，请重试。"
                    } else {
                        "Could not delete message. Please try again."
                    };
                    show_composer_notice(&ctx_cb, notice);
                }
            }
        },
    );
}

fn clear_edit_highlight(ctx: &Rc<UiContext>) {
    if let Some(prev_timer) = ctx.edit_highlight_timer.borrow_mut().take() {
        prev_timer.remove();
    }
    if let Some(prev_weak) = ctx.edit_highlight_widget.borrow_mut().take() {
        if let Some(w) = prev_weak.upgrade() {
            w.remove_css_class("mumbo-msg-edit-highlight");
        }
    }
}

fn scroll_and_highlight_message(ctx: &Rc<UiContext>, message_id: u64) {
    clear_edit_highlight(ctx);
    let target_widget = {
        let cache = ctx.timeline_cache.borrow();
        cache
            .keys
            .iter()
            .position(|k| k.structural.id == message_id)
            .and_then(|idx| cache.rows.get(idx))
            .and_then(|r| {
                r.bubble_row
                    .clone()
                    .or_else(|| r.media_group.clone())
                    .or_else(|| r.group.as_ref().map(|g| g.clone().upcast::<gtk::Widget>()))
            })
    };
    let Some(widget) = target_widget else {
        return;
    };
    if let Some(rect) = widget.compute_bounds(&ctx.widgets.messages_box) {
        let adj = ctx.widgets.messages_scroll.vadjustment();
        let page = adj.page_size();
        let max_val = (adj.upper() - page).max(0.0);
        let target_y =
            (f64::from(rect.y()) + f64::from(rect.height()) * 0.5 - page * 0.5).clamp(0.0, max_val);
        adj.set_value(target_y);
    }
    widget.add_css_class("mumbo-msg-edit-highlight");
    let weak = widget.downgrade();
    *ctx.edit_highlight_widget.borrow_mut() = Some(weak.clone());
    let ctx_hl = Rc::clone(ctx);
    let source_id = glib::timeout_add_local_once(Duration::from_millis(1500), move || {
        let _ = ctx_hl.edit_highlight_timer.borrow_mut().take();
        let _ = ctx_hl.edit_highlight_widget.borrow_mut().take();
        if let Some(w) = weak.upgrade() {
            w.remove_css_class("mumbo-msg-edit-highlight");
        }
    });
    *ctx.edit_highlight_timer.borrow_mut() = Some(source_id);
}

fn start_replying_message(ctx: &Rc<UiContext>, target: ChannelMessage) {
    if ctx.editing_message.borrow().is_some() {
        cancel_editing_message(ctx, false);
    }
    let locale = ctx.reader_locale;
    let preview = if !target.body.trim().is_empty() {
        target.body.trim().replace('\n', " ")
    } else if !target.attachment_ids.is_empty() {
        "[Image]".to_string()
    } else {
        String::new()
    };
    let title = reply_banner_title_label(&target.sender_display_name, locale);
    let cancel_lbl = reply_banner_cancel_label(locale);
    *ctx.replying_message.borrow_mut() = Some(target);
    ctx.widgets.edit_banner.add_css_class("mumbo-reply-banner");
    ctx.widgets.edit_banner_title.set_text(&title);
    ctx.widgets.edit_banner_preview.set_text(&preview);
    ctx.widgets
        .edit_banner_cancel_btn
        .set_tooltip_text(Some(cancel_lbl));
    ctx.widgets
        .edit_banner_cancel_btn
        .update_property(&[gtk::accessible::Property::Label(cancel_lbl)]);
    set_revealer_visible(
        &ctx.widgets.composer_banner_revealer,
        true,
        MOTION_BANNER_SLIDE_MS,
    );
    let _ = ctx.widgets.message_entry.grab_focus();
}

fn cancel_replying_message(ctx: &Rc<UiContext>, refocus: bool) {
    let was_replying = ctx.replying_message.borrow_mut().take().is_some();
    if ctx.editing_message.borrow().is_none() {
        ctx.widgets
            .edit_banner
            .remove_css_class("mumbo-reply-banner");
        ctx.widgets.edit_banner_preview.set_text("");
        set_revealer_visible(
            &ctx.widgets.composer_banner_revealer,
            false,
            MOTION_BANNER_SLIDE_MS,
        );
    }
    if was_replying && refocus {
        let _ = ctx.widgets.message_entry.grab_focus();
    }
}

fn start_editing_message(ctx: &Rc<UiContext>, target: ChannelMessage) {
    ctx.replying_message.borrow_mut().take();
    ctx.mention_state.borrow_mut().dismiss();
    rebuild_mention_popover(ctx);
    let locale = ctx.reader_locale;
    let preview = target.body.trim().replace('\n', " ");
    let target_id = target.id;
    let body = target.body.clone();
    *ctx.editing_message.borrow_mut() = Some(target);
    ctx.widgets
        .edit_banner
        .remove_css_class("mumbo-reply-banner");
    ctx.widgets
        .edit_banner_title
        .set_text(edit_banner_title_label(locale));
    ctx.widgets.edit_banner_preview.set_text(&preview);
    let cancel_lbl = edit_banner_cancel_label(locale);
    ctx.widgets
        .edit_banner_cancel_btn
        .set_tooltip_text(Some(cancel_lbl));
    ctx.widgets
        .edit_banner_cancel_btn
        .update_property(&[gtk::accessible::Property::Label(cancel_lbl)]);
    set_revealer_visible(
        &ctx.widgets.composer_banner_revealer,
        true,
        MOTION_BANNER_SLIDE_MS,
    );
    ctx.syncing_mention_entry.set(true);
    ctx.widgets.message_entry.set_text(&body);
    ctx.widgets.message_entry.set_position(-1);
    ctx.syncing_mention_entry.set(false);
    sync_send_button_visibility(ctx);
    let _ = ctx.widgets.message_entry.grab_focus();
    scroll_and_highlight_message(ctx, target_id);
}

fn restore_editing_draft(ctx: &Rc<UiContext>, target: ChannelMessage, draft_text: &str) {
    if ctx.editing_message.borrow().is_some() {
        return;
    }
    let same_view = {
        let snap = ctx.latest_snapshot.borrow();
        if target.is_direct {
            snap.active_direct_target
                .as_ref()
                .map(|t| t.identity.as_str())
                == target.direct_peer.as_deref()
        } else {
            snap.active_direct_target.is_none()
                && snap.selected_channel_id.as_deref() == Some(target.channel_id.as_str())
        }
    };
    if !same_view {
        return;
    }
    ctx.replying_message.borrow_mut().take();
    let locale = ctx.reader_locale;
    let preview = target.body.trim().replace('\n', " ");
    *ctx.editing_message.borrow_mut() = Some(target);
    ctx.widgets
        .edit_banner
        .remove_css_class("mumbo-reply-banner");
    ctx.widgets
        .edit_banner_title
        .set_text(edit_banner_title_label(locale));
    ctx.widgets.edit_banner_preview.set_text(&preview);
    set_revealer_visible(
        &ctx.widgets.composer_banner_revealer,
        true,
        MOTION_BANNER_SLIDE_MS,
    );
    ctx.syncing_mention_entry.set(true);
    ctx.widgets.message_entry.set_text(draft_text);
    ctx.widgets.message_entry.set_position(-1);
    ctx.syncing_mention_entry.set(false);
    sync_send_button_visibility(ctx);
    let _ = ctx.widgets.message_entry.grab_focus();
}

fn cancel_editing_message(ctx: &Rc<UiContext>, refocus: bool) {
    let was_editing = ctx.editing_message.borrow_mut().take().is_some();
    if ctx.replying_message.borrow().is_none() {
        ctx.widgets
            .edit_banner
            .remove_css_class("mumbo-reply-banner");
        ctx.widgets.edit_banner_preview.set_text("");
        set_revealer_visible(
            &ctx.widgets.composer_banner_revealer,
            false,
            MOTION_BANNER_SLIDE_MS,
        );
    }
    clear_edit_highlight(ctx);
    if !was_editing {
        return;
    }
    ctx.mention_state.borrow_mut().dismiss();
    rebuild_mention_popover(ctx);
    ctx.syncing_mention_entry.set(true);
    ctx.widgets.message_entry.set_text("");
    ctx.widgets.message_entry.set_position(0);
    ctx.syncing_mention_entry.set(false);
    sync_send_button_visibility(ctx);
    if refocus {
        let _ = ctx.widgets.message_entry.grab_focus();
    }
}

fn attach_media_read_by_context_menu(
    ctx: &Rc<UiContext>,
    widget: &impl IsA<gtk::Widget>,
    msg: ChannelMessage,
    target: Option<InspectedMessageTarget>,
    locale: ReaderLocale,
) {
    let right_click = gtk::GestureClick::new();
    right_click.set_button(3);
    right_click.set_propagation_phase(gtk::PropagationPhase::Bubble);
    let ctx_rc = Rc::clone(ctx);
    let widget_weak = widget.as_ref().downgrade();
    right_click.connect_pressed(move |gesture, _, x, y| {
        let Some(anchor) = widget_weak.upgrade() else {
            return;
        };
        gesture.set_state(gtk::EventSequenceState::Claimed);
        present_unified_message_context_menu(
            &ctx_rc,
            &anchor,
            x,
            y,
            &msg,
            target.clone(),
            None,
            None,
            locale,
        );
    });
    widget.as_ref().add_controller(right_click);
}

fn close_reader_inspector_popover(ctx: &Rc<UiContext>) {
    ctx.inspected_message.borrow_mut().take();
    let existing = ctx.reader_popover.borrow_mut().take();
    if let Some((popover, _)) = existing {
        popover.popdown();
        if popover.parent().is_some() {
            popover.unparent();
        }
    }
}

fn open_reader_inspector_popover(
    ctx: &Rc<UiContext>,
    anchor: &impl IsA<gtk::Widget>,
    target: InspectedMessageTarget,
) {
    close_reader_inspector_popover(ctx);

    let snapshot = ctx.latest_snapshot.borrow().clone();
    let content_box = gtk::Box::new(gtk::Orientation::Vertical, INSPECTOR_SECTION_SPACING);
    content_box.add_css_class("mumbo-reader-inspector");
    content_box.set_margin_start(INSPECTOR_H_PADDING);
    content_box.set_margin_end(INSPECTOR_H_PADDING);
    content_box.set_margin_top(INSPECTOR_V_PADDING);
    content_box.set_margin_bottom(INSPECTOR_V_PADDING);

    populate_reader_inspector_box(ctx, &content_box, &snapshot, &target);

    let scroll = gtk::ScrolledWindow::new();
    scroll.set_hscrollbar_policy(gtk::PolicyType::Never);
    scroll.set_vscrollbar_policy(gtk::PolicyType::Automatic);
    scroll.set_propagate_natural_width(true);
    scroll.set_propagate_natural_height(true);
    scroll.set_min_content_width(POPOVER_WIDTH);
    scroll.set_max_content_height(POPOVER_MAX_HEIGHT);
    scroll.set_child(Some(&content_box));
    let reader_box_fade_ref = content_box.downgrade();
    let reader_scroll_fade = wrap_with_scroll_edge_fade(
        &scroll,
        ScrollEdgeOrientation::Vertical,
        Rc::new(move || {
            reader_box_fade_ref
                .upgrade()
                .is_some_and(|b| b.first_child().is_some())
        }),
    );
    reader_scroll_fade.add_css_class("mumbo-liquid-glass-popover");
    let reader_glass = MumboGlassSurface::new(
        &reader_scroll_fade,
        POPOVER_CORNER_RADIUS,
        TIER2_BLUR_RADIUS_PX,
    );

    // Anchor to `messages_scroll` (not the transient message/badge widget) so
    // incoming SSE `read_cursor_updated` rebuilds never close an open inspector.
    let popover = gtk::Popover::new();
    popover.set_parent(&ctx.widgets.messages_scroll);
    if let Some((x, y, w, h)) = widget_bounds_in_window(anchor, &ctx.widgets.messages_scroll) {
        popover.set_pointing_to(Some(&gdk::Rectangle::new(x, y, w, h)));
    }
    popover.set_child(Some(&reader_glass));
    popover.set_has_arrow(true);

    let inspected_slot = Rc::clone(&ctx.inspected_message);
    let popover_slot = Rc::clone(&ctx.reader_popover);
    let target_match = target.clone();
    popover.connect_closed(move |closed_pop| {
        let should_clear = inspected_slot.borrow().as_ref() == Some(&target_match);
        if should_clear {
            inspected_slot.borrow_mut().take();
        }
        let remove_slot = popover_slot
            .borrow()
            .as_ref()
            .is_some_and(|(p, _)| p == closed_pop);
        if remove_slot {
            popover_slot.borrow_mut().take();
        }
        if closed_pop.parent().is_some() {
            closed_pop.unparent();
        }
    });

    *ctx.inspected_message.borrow_mut() = Some(target);
    *ctx.reader_popover.borrow_mut() = Some((popover.clone(), content_box));
    popover.popup();
}

fn refresh_open_reader_popover(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let target = ctx.inspected_message.borrow().clone();
    let Some(target) = target else {
        return;
    };
    if snapshot.selected_channel_id.as_deref() != Some(target.channel_id.as_str()) {
        close_reader_inspector_popover(ctx);
        return;
    }
    let content_box = ctx.reader_popover.borrow().as_ref().map(|(_, b)| b.clone());
    if let Some(box_widget) = content_box {
        populate_reader_inspector_box(ctx, &box_widget, snapshot, &target);
    }
}

fn populate_reader_inspector_box(
    ctx: &Rc<UiContext>,
    container: &gtk::Box,
    snapshot: &SessionSnapshot,
    target: &InspectedMessageTarget,
) {
    while let Some(child) = container.first_child() {
        container.remove(&child);
    }
    let locale = ctx.reader_locale;
    let message_opt = snapshot.messages.iter().find(|m| {
        m.server_id.as_deref() == Some(target.server_message_id.as_str())
            || m.id == target.message_id
    });
    let model = message_opt
        .map(|m| snapshot.reader_inspector_model(m))
        .unwrap_or(ReaderInspectorModel {
            readers: Vec::new(),
            unread_participants: Vec::new(),
            is_direct_message: target.is_direct,
        });

    let read_section = gtk::Box::new(gtk::Orientation::Vertical, INSPECTOR_ROW_SPACING);
    let read_header = gtk::Label::new(Some(&inspector_read_header(model.readers.len(), locale)));
    read_header.add_css_class("mumbo-reader-inspector-header");
    read_header.set_xalign(0.0);
    read_section.append(&read_header);

    if model.is_empty() {
        let empty_row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        empty_row.set_margin_top(4);
        empty_row.set_margin_bottom(4);
        let icon = gtk::Image::from_icon_name("emblem-ok-symbolic");
        icon.set_pixel_size(14);
        icon.add_css_class("dim-label");
        let empty_lbl = gtk::Label::new(Some(inspector_empty_label(locale)));
        empty_lbl.add_css_class("mumbo-reader-inspector-empty");
        empty_lbl.set_xalign(0.0);
        empty_row.append(&icon);
        empty_row.append(&empty_lbl);
        read_section.append(&empty_row);
    } else {
        for reader in &model.readers {
            let safe_disp =
                resolve_peer_display_label(Some(&reader.display_name), &reader.identity);
            let safe_handle = resolve_peer_handle(&reader.identity);
            let row = gtk::Box::new(gtk::Orientation::Horizontal, 10);
            row.set_valign(gtk::Align::Center);
            let avatar = build_reader_avatar_widget(
                ctx,
                snapshot,
                &reader.identity,
                safe_disp,
                reader.has_avatar,
                reader.avatar_etag.as_deref(),
                INSPECTOR_AVATAR_SIZE,
                false,
            );
            let text_col = gtk::Box::new(gtk::Orientation::Vertical, 1);
            text_col.set_hexpand(true);
            text_col.set_valign(gtk::Align::Center);
            let name_lbl = gtk::Label::new(Some(safe_disp));
            name_lbl.add_css_class("mumbo-reader-inspector-name");
            name_lbl.set_xalign(0.0);
            name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
            name_lbl.set_single_line_mode(true);
            text_col.append(&name_lbl);
            if let Some(handle) = safe_handle {
                let handle_lbl = gtk::Label::new(Some(&format!("@{handle}")));
                handle_lbl.add_css_class("mumbo-reader-inspector-handle");
                handle_lbl.set_xalign(0.0);
                handle_lbl.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
                handle_lbl.set_single_line_mode(true);
                text_col.append(&handle_lbl);
            }

            row.append(&avatar);
            row.append(&text_col);
            let time_text = format_read_timestamp_local_hhmm(reader.read_at.as_deref());
            if let Some(ref hhmm) = time_text {
                let time_lbl = gtk::Label::new(Some(hhmm));
                time_lbl.add_css_class("mumbo-reader-inspector-time");
                time_lbl.set_valign(gtk::Align::Center);
                row.append(&time_lbl);
            }
            let a11y = match (safe_handle, time_text.as_deref()) {
                (Some(handle), Some(hhmm)) => format!("{safe_disp}, @{handle}, {hhmm}"),
                (Some(handle), None) => format!("{safe_disp}, @{handle}"),
                (None, Some(hhmm)) => format!("{safe_disp}, {hhmm}"),
                (None, None) => safe_disp.to_string(),
            };
            row.update_property(&[gtk::accessible::Property::Label(&a11y)]);
            read_section.append(&row);
        }
    }
    container.append(&read_section);

    // Strictly omit "Not yet read in channel (M)" for DMs.
    if !model.is_direct_message && !model.unread_participants.is_empty() {
        container.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        let unread_section = gtk::Box::new(gtk::Orientation::Vertical, INSPECTOR_ROW_SPACING);
        let unread_header = gtk::Label::new(Some(&inspector_unread_header(
            model.unread_participants.len(),
            locale,
        )));
        unread_header.add_css_class("mumbo-reader-inspector-header");
        unread_header.set_xalign(0.0);
        unread_section.append(&unread_header);

        for member in &model.unread_participants {
            let safe_disp =
                resolve_peer_display_label(Some(&member.display_name), &member.identity);
            let safe_handle = resolve_peer_handle(&member.identity);
            let row = gtk::Box::new(gtk::Orientation::Horizontal, 10);
            row.set_valign(gtk::Align::Center);
            let avatar = build_reader_avatar_widget(
                ctx,
                snapshot,
                &member.identity,
                safe_disp,
                None,
                None,
                INSPECTOR_AVATAR_SIZE,
                false,
            );
            let text_col = gtk::Box::new(gtk::Orientation::Vertical, 1);
            text_col.set_hexpand(true);
            text_col.set_valign(gtk::Align::Center);
            let name_lbl = gtk::Label::new(Some(safe_disp));
            name_lbl.add_css_class("mumbo-reader-inspector-name");
            name_lbl.set_xalign(0.0);
            name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
            name_lbl.set_single_line_mode(true);
            text_col.append(&name_lbl);
            if let Some(handle) = safe_handle {
                let handle_lbl = gtk::Label::new(Some(&format!("@{handle}")));
                handle_lbl.add_css_class("mumbo-reader-inspector-handle");
                handle_lbl.set_xalign(0.0);
                handle_lbl.set_ellipsize(gtk::pango::EllipsizeMode::Middle);
                handle_lbl.set_single_line_mode(true);
                text_col.append(&handle_lbl);
            }
            row.append(&avatar);
            row.append(&text_col);
            let a11y = match safe_handle {
                Some(handle) => format!("{safe_disp}, @{handle}"),
                None => safe_disp.to_string(),
            };
            row.update_property(&[gtk::accessible::Property::Label(&a11y)]);
            unread_section.append(&row);
        }
        container.append(&unread_section);
    }
}

fn schedule_channel_read_cursor_update(
    ctx: &Rc<UiContext>,
    channel_id: &str,
    snapshot: &SessionSnapshot,
    epoch: u64,
) {
    let Some(latest) = snapshot
        .messages
        .iter()
        .rev()
        .find(|m| !m.is_system && m.server_id.is_some())
    else {
        return;
    };
    let Some(msg_id) = latest.server_id.clone() else {
        return;
    };
    let msg_seq = latest.seq;
    let scope_gen = snapshot.session_scope_generation;
    let should_send = match ctx.session.lock() {
        Ok(guard) => {
            guard.active_join_token().is_some()
                && guard.should_report_channel_read_cursor(channel_id, &msg_id, msg_seq)
        }
        Err(_) => return,
    };
    if !should_send {
        return;
    }

    let target = (channel_id.to_string(), msg_id.clone(), epoch, scope_gen);
    // Avoid overlapping PUTs or unbounded retries on failed PUTs.
    if let Ok(th) = ctx.read_cursor_throttle.lock() {
        if th.in_flight.as_ref() == Some(&target) {
            return;
        }
        if let Some((_, retry_at)) = th.backoff.get(&target) {
            if Instant::now() < *retry_at {
                return;
            }
        }
    }
    // Avoid starving an already-scheduled 350ms debounce timer on unrelated
    // 50ms voice-level or presence snapshots.
    if ctx.read_cursor_debounce_target.borrow().as_ref() == Some(&target)
        && ctx.read_cursor_debounce_source.borrow().is_some()
    {
        return;
    }

    cancel_read_cursor_debounce(ctx);
    let my_gen = ctx.read_cursor_debounce_gen.get();
    *ctx.read_cursor_debounce_target.borrow_mut() = Some(target.clone());

    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    let ch = channel_id.to_string();
    let source_slot = Rc::clone(&ctx.read_cursor_debounce_source);
    let gen_slot = Rc::clone(&ctx.read_cursor_debounce_gen);
    let target_slot = Rc::clone(&ctx.read_cursor_debounce_target);
    let throttle = Arc::clone(&ctx.read_cursor_throttle);
    let source_id = glib::timeout_add_local_once(Duration::from_millis(350), move || {
        if gen_slot.get() != my_gen {
            return;
        }
        let _ = source_slot.borrow_mut().take();
        let _ = target_slot.borrow_mut().take();
        if let Ok(mut th) = throttle.lock() {
            if th.in_flight.as_ref() == Some(&target) {
                return;
            }
            if let Some((_, retry_at)) = th.backoff.get(&target) {
                if Instant::now() < *retry_at {
                    return;
                }
            }
            th.in_flight = Some(target.clone());
        }
        let (client, cur_epoch, cur_scope_gen, server_key, identity, token) = match session.lock() {
            Ok(guard) => {
                let Some(c) = guard.api_client() else {
                    if let Ok(mut th) = throttle.lock() {
                        if th.in_flight.as_ref() == Some(&target) {
                            th.in_flight = None;
                        }
                    }
                    return;
                };
                let Some(tok) = guard.active_join_token().map(str::to_string) else {
                    if let Ok(mut th) = throttle.lock() {
                        if th.in_flight.as_ref() == Some(&target) {
                            th.in_flight = None;
                        }
                    }
                    return;
                };
                if guard.connection_epoch() != epoch
                    || guard.session_scope_generation() != scope_gen
                    || !guard.should_report_channel_read_cursor(&ch, &msg_id, msg_seq)
                {
                    if let Ok(mut th) = throttle.lock() {
                        if th.in_flight.as_ref() == Some(&target) {
                            th.in_flight = None;
                        }
                    }
                    return;
                }
                (
                    c,
                    guard.connection_epoch(),
                    guard.session_scope_generation(),
                    guard.server_key(),
                    guard.local_identity().map(str::to_string),
                    tok,
                )
            }
            Err(_) => {
                if let Ok(mut th) = throttle.lock() {
                    if th.in_flight.as_ref() == Some(&target) {
                        th.in_flight = None;
                    }
                }
                return;
            }
        };
        let req = SetReadCursorRequest {
            identity: None,
            last_read_message_id: msg_id.clone(),
        };
        std::thread::spawn(move || {
            let result = client.put_channel_read_cursor(&ch, &token, &req);
            let Ok(cursor) = result else {
                if let Ok(mut th) = throttle.lock() {
                    if th.in_flight.as_ref() == Some(&target) {
                        th.in_flight = None;
                    }
                    let attempts = th
                        .backoff
                        .get(&target)
                        .map(|(n, _)| n.saturating_add(1))
                        .unwrap_or(1);
                    let delay_secs = (2u64 << attempts.saturating_sub(1).min(4)).min(30);
                    th.backoff.insert(
                        target,
                        (attempts, Instant::now() + Duration::from_secs(delay_secs)),
                    );
                }
                return;
            };
            if let Ok(mut th) = throttle.lock() {
                if th.in_flight.as_ref() == Some(&target) {
                    th.in_flight = None;
                }
                th.backoff.remove(&target);
            }
            let snapshot = match session.lock() {
                Ok(mut guard) => {
                    if guard.connection_epoch() != cur_epoch
                        || guard.session_scope_generation() != cur_scope_gen
                        || guard.server_key() != server_key
                        || guard.local_identity().map(str::to_string) != identity
                        || guard.active_join_token().map(str::to_string) != Some(token)
                    {
                        return;
                    }
                    // Unconditionally record acknowledged self cursor even if a self
                    // `read_cursor_updated` SSE arrived first and bumped `event_sequence_applied`.
                    guard.record_reported_channel_read_cursor(&ch, &msg_id, msg_seq);
                    guard.record_reported_channel_read_cursor(
                        &ch,
                        &cursor.last_read_message_id,
                        cursor.last_read_seq,
                    );
                    if !guard.apply_channel_read_cursor(&cursor) {
                        return;
                    }
                    guard.snapshot()
                }
                Err(_) => return,
            };
            let _ = tx.send(UiUpdate {
                snapshot,
                toast: None,
            });
        });
    });
    *ctx.read_cursor_debounce_source.borrow_mut() = Some(source_id);
}

fn start_sse_loop(
    session: Arc<Mutex<MumboSessionState>>,
    tx: mpsc::Sender<UiUpdate>,
    slot: SseStopSlot,
    client: MumboApiClient,
    epoch: u64,
    scope_gen: u64,
    bearer_token: Option<String>,
) {
    let (expected_server_key, expected_identity) = match session.lock() {
        Ok(g) => {
            if !g.is_connected() || g.connection_epoch() != epoch {
                return;
            }
            (g.server_key(), g.local_identity().map(str::to_string))
        }
        Err(_) => return,
    };
    let stop = Arc::new(AtomicBool::new(false));
    if let Ok(mut guard) = slot.lock() {
        if let Some((prev_epoch, prev_scope, _)) = guard.as_ref() {
            if *prev_epoch > epoch || (*prev_epoch == epoch && *prev_scope > scope_gen) {
                return;
            }
        }
        if let Some((_, _, prev)) = guard.replace((epoch, scope_gen, Arc::clone(&stop))) {
            prev.store(true, Ordering::Release);
        }
    }

    std::thread::spawn(move || {
        let transport = StdSseTransport::new(Duration::from_secs(5), Duration::from_secs(35));
        let policy = ReconnectPolicy::default();
        let mut last_event_id: Option<String> = None;
        let mut attempt: u32 = 0;

        while !stop.load(Ordering::Acquire) {
            if !scope_is_current(
                &session,
                epoch,
                scope_gen,
                &expected_server_key,
                expected_identity.as_deref(),
                bearer_token.as_deref(),
            ) {
                break;
            }
            match client.open_events_stream_with_auth(
                &transport,
                last_event_id.as_deref(),
                bearer_token.as_deref(),
            ) {
                Ok(mut reader) => {
                    attempt = 0;
                    loop {
                        if stop.load(Ordering::Acquire)
                            || !scope_is_current(
                                &session,
                                epoch,
                                scope_gen,
                                &expected_server_key,
                                expected_identity.as_deref(),
                                bearer_token.as_deref(),
                            )
                        {
                            return;
                        }
                        match reader.next_event() {
                            Ok(Some(event)) => {
                                if matches!(event, DecodedSseEvent::Lag { .. }) {
                                    fallback_poll_sync(
                                        &session,
                                        &tx,
                                        &client,
                                        epoch,
                                        scope_gen,
                                        bearer_token.as_deref(),
                                    );
                                } else {
                                    apply_sse_event_and_emit(
                                        &session,
                                        &tx,
                                        epoch,
                                        scope_gen,
                                        &expected_server_key,
                                        expected_identity.as_deref(),
                                        bearer_token.as_deref(),
                                        &event,
                                    );
                                }
                            }
                            Ok(None) | Err(_) => {
                                last_event_id = reader.last_event_id().map(str::to_string);
                                break;
                            }
                        }
                    }
                }
                Err(err) => {
                    if should_clear_last_event_id(&err) {
                        last_event_id = None;
                    }
                }
            }

            if stop.load(Ordering::Acquire)
                || !scope_is_current(
                    &session,
                    epoch,
                    scope_gen,
                    &expected_server_key,
                    expected_identity.as_deref(),
                    bearer_token.as_deref(),
                )
            {
                break;
            }
            fallback_poll_sync(
                &session,
                &tx,
                &client,
                epoch,
                scope_gen,
                bearer_token.as_deref(),
            );

            let delay = policy
                .delay_for_attempt(attempt, 0.0)
                .unwrap_or(policy.max_delay);
            attempt = attempt.saturating_add(1).min(policy.max_attempts);
            let deadline = Instant::now() + delay;
            while Instant::now() < deadline {
                if stop.load(Ordering::Acquire)
                    || !scope_is_current(
                        &session,
                        epoch,
                        scope_gen,
                        &expected_server_key,
                        expected_identity.as_deref(),
                        bearer_token.as_deref(),
                    )
                {
                    return;
                }
                std::thread::sleep(Duration::from_millis(100));
            }
        }
    });
}

fn scope_is_current(
    session: &Arc<Mutex<MumboSessionState>>,
    epoch: u64,
    scope_gen: u64,
    server_key: &str,
    identity: Option<&str>,
    bearer_token: Option<&str>,
) -> bool {
    session
        .lock()
        .map(|g| {
            g.is_connected()
                && g.connection_epoch() == epoch
                && g.session_scope_generation() == scope_gen
                && g.server_key() == server_key
                && g.local_identity() == identity
                && g.active_join_token() == bearer_token
        })
        .unwrap_or(false)
}

#[allow(clippy::too_many_arguments)]
fn apply_sse_event_and_emit(
    session: &Arc<Mutex<MumboSessionState>>,
    tx: &mpsc::Sender<UiUpdate>,
    epoch: u64,
    scope_gen: u64,
    server_key: &str,
    identity: Option<&str>,
    bearer_token: Option<&str>,
    event: &DecodedSseEvent,
) {
    let (snapshot, mention_toast) = match session.lock() {
        Ok(mut guard) => {
            if !guard.is_connected()
                || guard.connection_epoch() != epoch
                || guard.session_scope_generation() != scope_gen
                || guard.server_key() != server_key
                || guard.local_identity() != identity
                || guard.active_join_token() != bearer_token
            {
                return;
            }
            if !guard.apply_sse_event(event) {
                return;
            }
            let notif = guard.drain_mention_notifications().into_iter().next();
            let toast = notif.map(|n| {
                ToastMessage::plain(
                    if n.is_mention_all {
                        format!("{} mentioned @all", n.sender_display_name)
                    } else {
                        format!("{} mentioned you", n.sender_display_name)
                    },
                    String::new(),
                    ToastSeverity::Info,
                )
            });
            (guard.snapshot(), toast)
        }
        Err(_) => return,
    };
    let _ = tx.send(UiUpdate {
        snapshot,
        toast: mention_toast,
    });
}

fn fallback_poll_sync(
    session: &Arc<Mutex<MumboSessionState>>,
    tx: &mpsc::Sender<UiUpdate>,
    client: &MumboApiClient,
    epoch: u64,
    scope_gen: u64,
    bearer_token: Option<&str>,
) {
    let (server_key, identity, selected_ch, start_ev_seq) = match session.lock() {
        Ok(g) => (
            g.server_key(),
            g.local_identity().map(str::to_string),
            g.selected_channel_id().map(str::to_string),
            g.event_sequence_applied(),
        ),
        Err(_) => return,
    };
    let Ok(meta) = client.list_channels_with_metadata(bearer_token) else {
        return;
    };
    let presence = client.list_presence().ok();
    let history = selected_ch.as_deref().and_then(|ch| {
        client
            .list_channel_messages(ch, bearer_token, None, Some(50))
            .ok()
    });
    let snapshot = match session.lock() {
        Ok(mut guard) => {
            if !guard.is_connected()
                || guard.connection_epoch() != epoch
                || guard.session_scope_generation() != scope_gen
                || guard.server_key() != server_key
                || guard.local_identity().map(str::to_string) != identity
                || guard.active_join_token() != bearer_token
                || guard.event_sequence_applied() != start_ev_seq
            {
                return;
            }
            guard.apply_refreshed_channels(meta.channels);
            guard.set_channel_capabilities(meta.capabilities);
            guard.set_channel_node_routing(meta.node_routing);
            guard.set_channel_move_permissions(meta.move_permissions);
            guard.apply_channel_read_summaries(&meta.read_summaries);
            if let Some(p) = presence {
                guard.apply_refreshed_presence(p);
            }
            if let (Some(ch), Some(hist)) = (selected_ch.as_deref(), history.as_ref()) {
                let _ = guard.apply_channel_history(ch, hist);
            }
            guard.snapshot()
        }
        Err(_) => return,
    };
    let _ = tx.send(UiUpdate {
        snapshot,
        toast: None,
    });
}

fn fetch_channel_live_streams_async(
    ctx: &Rc<UiContext>,
    channel_id: String,
    expected_scope: Option<DeferredPostJoinScope>,
) {
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || {
        let (client, epoch, token) = match session.lock() {
            Ok(guard) => {
                if expected_scope.is_some_and(|s| guard.deferred_post_join_scope() != s) {
                    return;
                }
                let Some(client) = guard.api_client() else {
                    return;
                };
                (
                    client,
                    guard.connection_epoch(),
                    guard.active_join_token().map(str::to_string),
                )
            }
            Err(_) => return,
        };
        let Ok(resp) = client.list_channel_live_streams(&channel_id, token.as_deref()) else {
            return;
        };
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                if expected_scope.is_some_and(|s| {
                    !DeferredPostJoinQueue::can_commit_response(s, guard.deferred_post_join_scope())
                }) || guard.connection_epoch() != epoch
                {
                    return;
                }
                if !guard.apply_channel_live_response(resp) {
                    return;
                }
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });
}

fn spawn_whip_delete(client: MumboApiClient, ch_id: String, ing_id: String, mut token: String) {
    std::thread::spawn(move || {
        let _ = client.delete_whip_ingress(&ch_id, &token, &ing_id);
        mumbo_voice::zeroize_string(&mut token);
    });
}

fn request_watch_live_stream(ctx: &Rc<UiContext>, track_sid: String) {
    let split_target = match ctx.session.lock() {
        Ok(mut guard) => {
            if guard.needs_split_stream_token(LiveStreamTokenRole::Viewer) {
                guard.active_channel_id().map(str::to_string)
            } else {
                if let Err(err) = guard.watch_live_stream(&track_sid) {
                    guard.set_live_error(Some(err.to_string()));
                }
                let snap = guard.snapshot();
                drop(guard);
                apply_snapshot(ctx, snap);
                return;
            }
        }
        Err(_) => return,
    };
    if let Some(ch_id) = split_target {
        spawn_split_stream_connect(
            ctx,
            ch_id,
            LiveStreamTokenRole::Viewer,
            Some(track_sid),
            None,
        );
    }
}

fn request_toggle_screen_share(ctx: &Rc<UiContext>, enable: bool, preset_json: String) {
    if !enable {
        if let Ok(mut guard) = ctx.session.lock() {
            let _ = guard.set_screen_share_enabled(false, Some(&preset_json));
            let snap = guard.snapshot();
            drop(guard);
            apply_snapshot(ctx, snap);
        }
        return;
    }
    let split_target = match ctx.session.lock() {
        Ok(mut guard) => {
            if guard.needs_split_stream_token(LiveStreamTokenRole::Broadcaster) {
                guard.active_channel_id().map(str::to_string)
            } else {
                let _ = guard.set_screen_share_enabled(true, Some(&preset_json));
                let snap = guard.snapshot();
                drop(guard);
                apply_snapshot(ctx, snap);
                return;
            }
        }
        Err(_) => return,
    };
    if let Some(ch_id) = split_target {
        spawn_split_stream_connect(
            ctx,
            ch_id,
            LiveStreamTokenRole::Broadcaster,
            None,
            Some(preset_json),
        );
    }
}

fn spawn_split_stream_connect(
    ctx: &Rc<UiContext>,
    channel_id: String,
    role: LiveStreamTokenRole,
    pending_watch_sid: Option<String>,
    pending_share_preset: Option<String>,
) {
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || {
        let (client, epoch, mut join_token) = match session.lock() {
            Ok(mut guard) => {
                if guard.active_channel_id() != Some(channel_id.as_str()) {
                    return;
                }
                let (Some(client), Some(tok)) = (
                    guard.api_client(),
                    guard.active_join_token().map(str::to_string),
                ) else {
                    guard.set_split_stream_error(Some(
                        "Join voice before connecting to the live-stream node.".to_string(),
                    ));
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast: None,
                    });
                    return;
                };
                (client, guard.connection_epoch(), tok)
            }
            Err(_) => return,
        };
        let res = client.request_live_stream_token(&channel_id, &join_token, role);
        mumbo_voice::zeroize_string(&mut join_token);
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                if guard.connection_epoch() != epoch
                    || guard.active_channel_id() != Some(channel_id.as_str())
                {
                    return;
                }
                match res {
                    Ok(live_tok) => {
                        if guard.apply_live_stream_token(live_tok).is_ok() {
                            if let Some(sid) = pending_watch_sid.as_deref() {
                                if let Err(err) = guard.watch_live_stream(sid) {
                                    guard.set_live_error(Some(err.to_string()));
                                }
                            } else if let Some(preset) = pending_share_preset.as_deref() {
                                let _ = guard.set_screen_share_enabled(true, Some(preset));
                            }
                        }
                    }
                    Err(err) if is_stream_not_split_error(&err) => {
                        guard.handle_live_token_fallback_not_split();
                        if let Some(sid) = pending_watch_sid.as_deref() {
                            if let Err(e) = guard.watch_live_stream(sid) {
                                guard.set_live_error(Some(e.to_string()));
                            }
                        } else if let Some(preset) = pending_share_preset.as_deref() {
                            let _ = guard.set_screen_share_enabled(true, Some(preset));
                        }
                    }
                    Err(err) => {
                        guard.set_split_stream_error(Some(map_live_api_error(&err)));
                    }
                }
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });
}

fn spawn_whip_create(
    ctx: &Rc<UiContext>,
    req: crate::api::CreateWhipIngressRequest,
    preset: crate::api::LiveStreamPreset,
) {
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || {
        let (client, epoch, channel_id, mut token) = match session.lock() {
            Ok(mut guard) => {
                let Some(client) = guard.api_client() else {
                    guard.set_live_error(Some("Not connected to a server.".to_string()));
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast: None,
                    });
                    return;
                };
                let Some(ch_id) = guard
                    .active_channel_id()
                    .or(guard.selected_channel_id())
                    .map(str::to_string)
                else {
                    guard.set_live_error(Some("Select a channel first.".to_string()));
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast: None,
                    });
                    return;
                };
                let Some(tok) = guard.active_join_token().map(str::to_string) else {
                    guard.set_live_error(Some(
                        "Join voice in this channel before creating a WHIP stream.".to_string(),
                    ));
                    let _ = tx.send(UiUpdate {
                        snapshot: guard.snapshot(),
                        toast: None,
                    });
                    return;
                };
                (client, guard.connection_epoch(), ch_id, tok)
            }
            Err(_) => return,
        };
        let result = client.create_whip_ingress(&channel_id, &token, &req);
        mumbo_voice::zeroize_string(&mut token);
        let snapshot = match session.lock() {
            Ok(mut guard) => {
                if guard.connection_epoch() != epoch {
                    return;
                }
                match result {
                    Ok(resp) => guard.set_ephemeral_whip_session(resp, preset),
                    Err(err) => guard.set_live_error(Some(format_whip_error(&err))),
                }
                guard.snapshot()
            }
            Err(_) => return,
        };
        let _ = tx.send(UiUpdate {
            snapshot,
            toast: None,
        });
    });
}

fn open_go_live_dialog(ctx: &Rc<UiContext>) {
    let existing = ctx.go_live_dialog.borrow().clone();
    if let Some(existing) = existing {
        let snap = ctx.latest_snapshot.borrow().clone();
        existing.sync_from_session(&snap, &ctx.session);
        existing.present();
        return;
    }

    let ctx_share = Rc::clone(ctx);
    let ctx_create = Rc::clone(ctx);
    let ctx_stop = Rc::clone(ctx);
    let ctx_reset = Rc::clone(ctx);
    let ctx_close = Rc::clone(ctx);
    let ctx_copy = Rc::clone(ctx);

    let dialog = GoLiveDialog::new(
        &ctx.widgets.window,
        GoLiveCallbacks {
            on_toggle_screen_share: Rc::new(move |enable, preset_json| {
                request_toggle_screen_share(&ctx_share, enable, preset_json);
            }),
            on_create_whip: Rc::new(move |req, preset| {
                spawn_whip_create(&ctx_create, req, preset);
            }),
            on_stop_whip: Rc::new(move || {
                let (client, cleanup, snap) = match ctx_stop.session.lock() {
                    Ok(mut guard) => {
                        let c = guard.api_client();
                        let cl = guard.wipe_ephemeral_whip_session();
                        guard.set_live_error(None);
                        (c, cl, guard.snapshot())
                    }
                    Err(_) => return,
                };
                if let (Some(client), Some((ch_id, ing_id, token))) = (client, cleanup) {
                    spawn_whip_delete(client, ch_id, ing_id, token);
                }
                apply_snapshot(&ctx_stop, snap);
            }),
            on_reset_whip: Rc::new(move |preset| {
                let (client, cleanup) = match ctx_reset.session.lock() {
                    Ok(mut guard) => (guard.api_client(), guard.wipe_ephemeral_whip_session()),
                    Err(_) => return,
                };
                if let (Some(client), Some((ch_id, ing_id, token))) = (client, cleanup) {
                    spawn_whip_delete(client, ch_id, ing_id, token);
                }
                spawn_whip_create(
                    &ctx_reset,
                    crate::api::CreateWhipIngressRequest {
                        title: None,
                        preset: Some(preset),
                        password: None,
                    },
                    preset,
                );
            }),
            on_wipe_on_close: Rc::new(move || {
                // Closing the dialog wipes the one-time in-memory stream_key / whip_url
                // immediately without terminating an active OBS/FFmpeg WHIP broadcast.
                // Explicit Stop Stream or Reset Key calls DELETE /live/whip/{ingressID}.
                if let Ok(mut guard) = ctx_close.session.lock() {
                    let _ = guard.wipe_ephemeral_whip_session();
                }
                ctx_close.go_live_dialog.borrow_mut().take();
            }),
            on_mark_key_copied: Rc::new(move || {
                if let Ok(mut guard) = ctx_copy.session.lock() {
                    guard.mark_whip_key_copied();
                }
            }),
        },
    );

    let snap = ctx.latest_snapshot.borrow().clone();
    dialog.sync_from_session(&snap, &ctx.session);
    *ctx.go_live_dialog.borrow_mut() = Some(dialog.clone());
    dialog.present();
}

#[cfg(debug_assertions)]
fn spawn_debug_mcp_bridge() -> Option<mumbo_core::mcp_http::McpHttpBridgeHandle> {
    let bind_addr =
        std::env::var("MUMBO_CLIENT_MCP_ADDR").unwrap_or_else(|_| "127.0.0.1:8082".to_string());
    let server = Arc::new(Mutex::new(mumbo_core::mcp::ClientMcpServer::new("linux")));
    match mumbo_core::mcp_http::spawn_loopback_http_bridge(&bind_addr, server) {
        Ok(handle) => {
            eprintln!(
                "mumbo-linux: MCP debug bridge listening on http://{}/mcp",
                handle.addr()
            );
            Some(handle)
        }
        Err(err) => {
            eprintln!("mumbo-linux: MCP debug bridge disabled ({bind_addr}): {err}");
            None
        }
    }
}

// ---------------------------------------------------------------------------
// Mentions (`@user` / `@all`) & 1:1 Direct Messaging UI Helpers (#574)
// Replicates docs/ui-reference/mentions-and-direct-messages/ (Apple #570/#572).
// ---------------------------------------------------------------------------

fn char_index_to_byte(text: &str, char_pos: i32) -> usize {
    if char_pos <= 0 {
        return 0;
    }
    text.char_indices()
        .nth(char_pos as usize)
        .map(|(idx, _)| idx)
        .unwrap_or(text.len())
}

fn build_mention_pango_markup(
    body: &str,
    mention_identities: &[String],
    mention_all: bool,
    local_identity: &str,
    is_outgoing: bool,
    is_dark: bool,
) -> String {
    let tokens = tokenize_message_mentions(body, mention_identities, mention_all);
    let mut out = String::with_capacity(body.len() + 64);
    for token in tokens {
        match token {
            MentionToken::Plain(plain) => {
                out.push_str(&glib::markup_escape_text(&plain));
            }
            MentionToken::MentionAll(raw) => {
                let escaped = glib::markup_escape_text(&raw);
                if is_outgoing {
                    // White on darkened blue pill (`#0864C2`) approximates black@24% over #0A84FF (>= 5.5:1 WCAG AA).
                    out.push_str(&format!(
                        "<span background=\"#0864C2\" foreground=\"#FFFFFF\" weight=\"bold\"> {escaped} </span>"
                    ));
                } else {
                    let (fg, bg) = if is_dark {
                        ("#FCD34D", "#4B3B16")
                    } else {
                        ("#92400E", "#FEF3C7")
                    };
                    out.push_str(&format!(
                        "<span background=\"{bg}\" foreground=\"{fg}\" weight=\"bold\"> {escaped} </span>"
                    ));
                }
            }
            MentionToken::MentionUser { raw, identity } => {
                let escaped_raw = glib::markup_escape_text(&raw);
                let escaped_id = glib::markup_escape_text(&identity);
                let is_self = !local_identity.is_empty() && identity == local_identity;
                let href = format!("mumbo-mention://user/{escaped_id}");
                if is_outgoing {
                    out.push_str(&format!(
                        "<a href=\"{href}\"><span background=\"#0864C2\" foreground=\"#FFFFFF\" weight=\"bold\"> {escaped_raw} </span></a>"
                    ));
                } else if is_self {
                    let (fg, bg) = if is_dark {
                        ("#FCD34D", "#4B3B16")
                    } else {
                        ("#92400E", "#FEF3C7")
                    };
                    out.push_str(&format!(
                        "<a href=\"{href}\"><span background=\"{bg}\" foreground=\"{fg}\" weight=\"bold\"> {escaped_raw} </span></a>"
                    ));
                } else {
                    let (fg, bg) = if is_dark {
                        ("#93C5FD", "#1F354D")
                    } else {
                        ("#1D4ED8", "#DDEAF7")
                    };
                    out.push_str(&format!(
                        "<a href=\"{href}\"><span background=\"{bg}\" foreground=\"{fg}\" weight=\"bold\"> {escaped_raw} </span></a>"
                    ));
                }
            }
        }
    }
    out
}

fn collect_mention_users(snapshot: &SessionSnapshot) -> Vec<MentionUserInfo> {
    let active_ch = snapshot.selected_channel_id.as_deref();
    let mut by_id: HashMap<String, MentionUserInfo> = HashMap::new();
    for p in &snapshot.presence {
        let id = p.identity.trim();
        if id.is_empty() {
            continue;
        }
        let in_ch = active_ch == Some(p.channel_id.as_str());
        let entry = by_id
            .entry(id.to_string())
            .or_insert_with(|| MentionUserInfo {
                identity: id.to_string(),
                display_name: p.display_name.clone(),
                alias: snapshot.social_aliases.get(id).cloned(),
                is_in_active_channel: in_ch,
                is_online: true,
                is_recent_sender: false,
                is_ignored: snapshot.is_ignored(id),
            });
        entry.is_in_active_channel |= in_ch;
        entry.is_online = true;
    }
    for msg in &snapshot.messages {
        if msg.is_system {
            continue;
        }
        let id = msg.sender_identity.trim();
        if id.is_empty() {
            continue;
        }
        let entry = by_id
            .entry(id.to_string())
            .or_insert_with(|| MentionUserInfo {
                identity: id.to_string(),
                display_name: msg.sender_display_name.clone(),
                alias: snapshot.social_aliases.get(id).cloned(),
                is_in_active_channel: false,
                is_online: false,
                is_recent_sender: true,
                is_ignored: snapshot.is_ignored(id),
            });
        entry.is_recent_sender = true;
    }
    for conv in &snapshot.direct_conversations {
        let id = conv.peer_identity.trim();
        if id.is_empty() {
            continue;
        }
        by_id
            .entry(id.to_string())
            .or_insert_with(|| MentionUserInfo {
                identity: id.to_string(),
                display_name: resolve_peer_display_label(conv.peer_display_name.as_deref(), id)
                    .to_string(),
                alias: snapshot.social_aliases.get(id).cloned(),
                is_in_active_channel: false,
                is_online: false,
                is_recent_sender: false,
                is_ignored: snapshot.is_ignored(id),
            });
    }
    by_id.into_values().collect()
}

fn rebuild_mention_popover(ctx: &Rc<UiContext>) {
    while let Some(child) = ctx.widgets.mention_list_box.first_child() {
        ctx.widgets.mention_list_box.remove(&child);
    }
    let (is_open, candidates, selected_idx) = {
        let ms = ctx.mention_state.borrow();
        (ms.is_open(), ms.candidates().to_vec(), ms.selected_index())
    };
    if !is_open {
        set_revealer_visible(
            &ctx.widgets.mention_popover_revealer,
            false,
            MOTION_BANNER_SLIDE_MS,
        );
        return;
    }

    let snap = ctx.latest_snapshot.borrow().clone();
    let locale = ctx.reader_locale;
    for (idx, cand) in candidates.iter().enumerate() {
        let row_btn = gtk::Button::new();
        row_btn.add_css_class("flat");
        row_btn.add_css_class("mumbo-mention-row");
        if idx == selected_idx {
            row_btn.add_css_class("mumbo-mention-row-selected");
        }
        let hbox = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        hbox.set_valign(gtk::Align::Center);

        if cand.is_all {
            let icon = gtk::Label::new(Some("@"));
            icon.add_css_class("mumbo-mention-all-icon");
            icon.set_size_request(MENTION_POPOVER_AVATAR_SIZE, MENTION_POPOVER_AVATAR_SIZE);
            icon.set_halign(gtk::Align::Center);
            icon.set_valign(gtk::Align::Center);
            hbox.append(&icon);

            let col = gtk::Box::new(gtk::Orientation::Vertical, 0);
            col.set_hexpand(true);
            let title = gtk::Label::new(Some("@all"));
            title.add_css_class("heading");
            title.set_xalign(0.0);
            let sub = gtk::Label::new(Some(mention_all_subtitle(locale)));
            sub.add_css_class("caption");
            sub.add_css_class("dim-label");
            sub.set_xalign(0.0);
            col.append(&title);
            col.append(&sub);
            hbox.append(&col);

            let tag = gtk::Label::new(Some("@all"));
            tag.add_css_class("caption");
            tag.add_css_class("dim-label");
            hbox.append(&tag);
            row_btn.update_property(&[gtk::accessible::Property::Label("Mention everyone (@all)")]);
        } else {
            let safe_disp = resolve_peer_display_label(Some(&cand.display_name), &cand.identity);
            let avatar = build_reader_avatar_widget(
                ctx,
                &snap,
                &cand.identity,
                safe_disp,
                None,
                None,
                MENTION_POPOVER_AVATAR_SIZE,
                true,
            );
            hbox.append(&avatar);

            let name_lbl = gtk::Label::new(Some(safe_disp));
            name_lbl.add_css_class("heading");
            name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
            hbox.append(&name_lbl);

            let a11y = if let Some(handle) = resolve_peer_handle(&cand.identity) {
                let handle_lbl = gtk::Label::new(Some(&format!("@{handle}")));
                handle_lbl.add_css_class("caption");
                handle_lbl.add_css_class("dim-label");
                handle_lbl.set_hexpand(true);
                handle_lbl.set_xalign(0.0);
                hbox.append(&handle_lbl);
                format!("{safe_disp}, @{handle}")
            } else {
                name_lbl.set_hexpand(true);
                name_lbl.set_xalign(0.0);
                safe_disp.to_string()
            };

            if cand.is_in_active_channel {
                let dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
                dot.add_css_class("mumbo-mention-online-dot");
                dot.set_valign(gtk::Align::Center);
                hbox.append(&dot);
            }
            row_btn.update_property(&[gtk::accessible::Property::Label(&a11y)]);
        }

        row_btn.set_child(Some(&hbox));
        let ctx_c = Rc::clone(ctx);
        row_btn.connect_clicked(move |_| {
            accept_selected_mention(&ctx_c, Some(idx));
        });
        ctx.widgets.mention_list_box.append(&row_btn);
    }

    set_revealer_visible(
        &ctx.widgets.mention_popover_revealer,
        true,
        MOTION_BANNER_SLIDE_MS,
    );
}

fn accept_selected_mention(ctx: &Rc<UiContext>, explicit_idx: Option<usize>) {
    let text = ctx.widgets.message_entry.text().to_string();
    let accepted = {
        let mut ms = ctx.mention_state.borrow_mut();
        match explicit_idx {
            Some(i) => ms.accept_index(&text, i),
            None => ms.accept_selected(&text),
        }
    };
    if let Some((next_text, next_cursor_byte)) = accepted {
        let char_pos = next_text[..next_cursor_byte.min(next_text.len())]
            .chars()
            .count() as i32;
        ctx.syncing_mention_entry.set(true);
        ctx.widgets.message_entry.set_text(&next_text);
        ctx.widgets.message_entry.set_position(char_pos);
        ctx.syncing_mention_entry.set(false);
        ctx.widgets.message_entry.grab_focus();
    }
    rebuild_mention_popover(ctx);
}

#[allow(clippy::too_many_arguments)]
fn build_dm_avatar_with_presence(
    ctx: &Rc<UiContext>,
    snapshot: &SessionSnapshot,
    user_id: &str,
    display_name: &str,
    has_avatar: Option<bool>,
    avatar_etag: Option<&str>,
    size_px: i32,
    is_online: bool,
) -> gtk::Overlay {
    let overlay = gtk::Overlay::new();
    overlay.set_size_request(size_px, size_px);
    overlay.set_valign(gtk::Align::Center);
    let avatar = build_reader_avatar_widget(
        ctx,
        snapshot,
        user_id,
        display_name,
        has_avatar,
        avatar_etag,
        size_px,
        false,
    );
    overlay.set_child(Some(&avatar));
    if is_online {
        let dot = gtk::Box::new(gtk::Orientation::Horizontal, 0);
        dot.add_css_class("mumbo-dm-online-dot");
        dot.set_size_request(DM_ONLINE_DOT_SIZE, DM_ONLINE_DOT_SIZE);
        dot.set_halign(gtk::Align::End);
        dot.set_valign(gtk::Align::End);
        dot.set_can_target(false);
        overlay.add_overlay(&dot);
        overlay.set_clip_overlay(&dot, false);
    }
    overlay
}

fn rebuild_dm_inbox_section(ctx: &Rc<UiContext>, snapshot: &SessionSnapshot) {
    let locale = ctx.reader_locale;
    ctx.widgets
        .dm_header_title
        .set_text(dm_section_title(locale));
    if snapshot.dm_section_expanded {
        ctx.widgets
            .dm_header_chevron
            .add_css_class("mumbo-disclosure-expanded");
    } else {
        ctx.widgets
            .dm_header_chevron
            .remove_css_class("mumbo-disclosure-expanded");
    }

    let total_unread = snapshot.total_direct_unread_count();
    if !snapshot.dm_section_expanded && total_unread > 0 {
        if let Some(text) = format_unread_badge(total_unread) {
            ctx.widgets.dm_header_unread_badge.set_text(&text);
            if total_unread < 10 {
                ctx.widgets
                    .dm_header_unread_badge
                    .add_css_class("mumbo-dm-unread-badge-single");
            } else {
                ctx.widgets
                    .dm_header_unread_badge
                    .remove_css_class("mumbo-dm-unread-badge-single");
            }
            ctx.widgets.dm_header_unread_badge.update_property(&[
                gtk::accessible::Property::Label(&dm_unread_a11y_label(total_unread, locale)),
            ]);
            let becoming_visible = !ctx.widgets.dm_header_unread_badge.is_visible();
            ctx.widgets.dm_header_unread_badge.set_visible(true);
            if becoming_visible && animations_enabled() {
                ctx.widgets
                    .dm_header_unread_badge
                    .add_css_class("mumbo-badge-pop-enter");
            }
        }
    } else {
        ctx.widgets
            .dm_header_unread_badge
            .remove_css_class("mumbo-badge-pop-enter");
        ctx.widgets.dm_header_unread_badge.set_visible(false);
    }

    set_revealer_visible(
        &ctx.widgets.dm_list_revealer,
        snapshot.dm_section_expanded,
        MOTION_STATE_CROSSFADE_MS,
    );
    if !snapshot.dm_section_expanded {
        return;
    }

    while let Some(child) = ctx.widgets.dm_list_box.first_child() {
        ctx.widgets.dm_list_box.remove(&child);
    }

    let visible_convs: Vec<_> = snapshot
        .direct_conversations
        .iter()
        .filter(|c| !snapshot.is_ignored(&c.peer_identity))
        .collect();
    if visible_convs.is_empty() {
        let empty = gtk::Label::new(Some(dm_empty_inbox_label(locale)));
        empty.add_css_class("caption");
        empty.add_css_class("dim-label");
        empty.set_xalign(0.0);
        empty.set_margin_start(10);
        empty.set_margin_top(4);
        empty.set_margin_bottom(4);
        ctx.widgets.dm_list_box.append(&empty);
        return;
    }

    let now_ms = std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map(|d| d.as_millis() as i64)
        .unwrap_or(0);
    let active_peer = snapshot
        .active_direct_target
        .as_ref()
        .map(|t| t.identity.as_str());
    let local_id = snapshot.local_identity.as_deref().unwrap_or("");

    for conv in visible_convs {
        let display_name =
            resolve_peer_display_label(conv.peer_display_name.as_deref(), &conv.peer_identity);
        let is_online = snapshot.is_identity_online(&conv.peer_identity);
        let is_selected = active_peer == Some(conv.peer_identity.as_str());
        let unread = snapshot
            .direct_unread_counts
            .get(&conv.peer_identity)
            .copied()
            .unwrap_or(conv.unread_count as u64);

        let btn = gtk::Button::new();
        btn.add_css_class("flat");
        btn.add_css_class("mumbo-dm-row");
        if is_selected {
            btn.add_css_class("mumbo-dm-row-selected");
        }

        let row = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let avatar = build_dm_avatar_with_presence(
            ctx,
            snapshot,
            &conv.peer_identity,
            display_name,
            conv.peer_has_avatar,
            conv.peer_avatar_etag.as_deref(),
            DM_ROW_AVATAR_SIZE,
            is_online,
        );
        row.append(&avatar);

        let col = gtk::Box::new(gtk::Orientation::Vertical, 1);
        col.set_hexpand(true);
        col.set_valign(gtk::Align::Center);

        let top = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        let name_lbl = gtk::Label::new(Some(display_name));
        name_lbl.add_css_class("heading");
        name_lbl.set_xalign(0.0);
        name_lbl.set_hexpand(true);
        name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
        top.append(&name_lbl);

        let rel_time = format_dm_relative_time(&conv.last_message_at, now_ms);
        if !rel_time.is_empty() {
            let time_lbl = gtk::Label::new(Some(&rel_time));
            time_lbl.add_css_class("mumbo-dm-time");
            top.append(&time_lbl);
        }
        col.append(&top);

        let bottom = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        let from_self = !local_id.is_empty() && conv.last_message_sender_identity == local_id;
        let is_image_only = conv.last_message_preview == "[Image]";
        let preview = format_dm_preview(
            if is_image_only {
                ""
            } else {
                &conv.last_message_preview
            },
            is_image_only,
            from_self,
            locale,
        );
        let preview_lbl = gtk::Label::new(Some(&preview));
        preview_lbl.add_css_class("mumbo-dm-preview");
        preview_lbl.set_xalign(0.0);
        preview_lbl.set_hexpand(true);
        preview_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
        bottom.append(&preview_lbl);

        if unread > 0 && !is_selected {
            if let Some(badge_text) = format_unread_badge(unread) {
                let badge = gtk::Label::new(Some(&badge_text));
                badge.add_css_class("mumbo-dm-unread-badge");
                if unread < 10 {
                    badge.add_css_class("mumbo-dm-unread-badge-single");
                }
                badge.set_size_request(DM_BADGE_MIN_WIDTH, DM_BADGE_HEIGHT);
                badge.set_valign(gtk::Align::Center);
                bottom.append(&badge);
            }
        }
        col.append(&bottom);
        row.append(&col);
        btn.set_child(Some(&row));

        let ctx_o = Rc::clone(ctx);
        let peer_o = conv.peer_identity.clone();
        let name_o = display_name.to_string();
        btn.connect_clicked(move |_| {
            open_direct_message_view(&ctx_o, &peer_o, Some(&name_o));
        });
        ctx.widgets.dm_list_box.append(&btn);
    }
}

fn rebuild_dm_picker_popover(ctx: &Rc<UiContext>, pop: &gtk::Popover) {
    let locale = ctx.reader_locale;
    let body = gtk::Box::new(gtk::Orientation::Vertical, 8);
    body.set_size_request(DM_PICKER_WIDTH, -1);
    body.set_margin_start(12);
    body.set_margin_end(12);
    body.set_margin_top(12);
    body.set_margin_bottom(12);

    let title = gtk::Label::new(Some(dm_new_title(locale)));
    title.add_css_class("title-4");
    title.set_xalign(0.0);
    body.append(&title);

    let search = gtk::SearchEntry::new();
    search.set_placeholder_text(Some(dm_search_placeholder(locale)));
    search.add_css_class("mumbo-search-capsule");
    body.append(&search);

    body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));

    let list_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
    let scroll = gtk::ScrolledWindow::new();
    scroll.set_policy(gtk::PolicyType::Never, gtk::PolicyType::Automatic);
    scroll.set_max_content_height(DM_PICKER_MAX_HEIGHT - 96);
    scroll.set_propagate_natural_height(true);
    scroll.set_child(Some(&list_box));
    let dm_picker_fade_ref = list_box.downgrade();
    let dm_picker_scroll_fade = wrap_with_scroll_edge_fade(
        &scroll,
        ScrollEdgeOrientation::Vertical,
        Rc::new(move || {
            dm_picker_fade_ref
                .upgrade()
                .is_some_and(|b| b.first_child().is_some())
        }),
    );
    body.append(&dm_picker_scroll_fade);

    let populate = {
        let ctx_p = Rc::clone(ctx);
        let list_ref = list_box.clone();
        let pop_ref = pop.clone();
        move |query: &str| {
            while let Some(child) = list_ref.first_child() {
                list_ref.remove(&child);
            }
            let snap = ctx_p.latest_snapshot.borrow().clone();
            let users = collect_mention_users(&snap);
            let filtered = filter_dm_picker_users(&users, query, snap.local_identity.as_deref());
            if filtered.is_empty() {
                let empty = gtk::Label::new(Some(dm_no_matching_people_label(locale)));
                empty.add_css_class("caption");
                empty.add_css_class("dim-label");
                empty.set_margin_top(12);
                empty.set_margin_bottom(12);
                list_ref.append(&empty);
                return;
            }
            for u in filtered {
                let row_btn = gtk::Button::new();
                row_btn.add_css_class("flat");
                row_btn.add_css_class("mumbo-dm-row");
                row_btn.set_size_request(-1, DM_PICKER_ROW_HEIGHT);
                let hbox = gtk::Box::new(gtk::Orientation::Horizontal, 8);
                let disp =
                    resolve_peer_display_label(Some(u.effective_display_name()), &u.identity)
                        .to_string();
                let avatar = build_dm_avatar_with_presence(
                    &ctx_p,
                    &snap,
                    &u.identity,
                    &disp,
                    None,
                    None,
                    DM_PICKER_AVATAR_SIZE,
                    u.is_online,
                );
                hbox.append(&avatar);
                let col = gtk::Box::new(gtk::Orientation::Vertical, 0);
                col.set_hexpand(true);
                let name_lbl = gtk::Label::new(Some(&disp));
                name_lbl.add_css_class("heading");
                name_lbl.set_xalign(0.0);
                name_lbl.set_ellipsize(gtk::pango::EllipsizeMode::End);
                col.append(&name_lbl);
                if let Some(handle_str) = resolve_peer_handle(&u.identity) {
                    let handle = gtk::Label::new(Some(&format!("@{handle_str}")));
                    handle.add_css_class("caption");
                    handle.add_css_class("dim-label");
                    handle.set_xalign(0.0);
                    col.append(&handle);
                }
                hbox.append(&col);
                if u.is_ignored {
                    let pill = gtk::Label::new(Some(dm_ignored_label(locale)));
                    pill.add_css_class("mumbo-dm-ignored-pill");
                    pill.set_valign(gtk::Align::Center);
                    hbox.append(&pill);
                }
                row_btn.set_child(Some(&hbox));
                let ctx_open = Rc::clone(&ctx_p);
                let pop_close = pop_ref.clone();
                let peer_id = u.identity.clone();
                let peer_name = disp.clone();
                row_btn.connect_clicked(move |_| {
                    pop_close.popdown();
                    open_direct_message_view(&ctx_open, &peer_id, Some(&peer_name));
                });
                list_ref.append(&row_btn);
            }
        }
    };
    populate("");
    search.connect_search_changed(move |entry| {
        populate(&entry.text());
    });
    body.add_css_class("mumbo-liquid-glass-popover");
    let dm_picker_glass =
        MumboGlassSurface::new(&body, POPOVER_CORNER_RADIUS, TIER2_BLUR_RADIUS_PX);
    pop.set_child(Some(&dm_picker_glass));
}

fn open_direct_message_view(ctx: &Rc<UiContext>, peer_identity: &str, display_name: Option<&str>) {
    close_profile_popover(ctx);
    close_reader_inspector_popover(ctx);
    cancel_editing_message(ctx, false);
    ctx.mention_state.borrow_mut().reset();
    rebuild_mention_popover(ctx);
    let snap = if let Ok(mut guard) = ctx.session.lock() {
        if !guard.open_direct_message(peer_identity, display_name) {
            return;
        }
        guard.snapshot()
    } else {
        return;
    };
    ctx.attachment_cache.clear_for_channel_switch();
    ctx.texture_cache.clear_for_channel_switch();
    clear_corner_tail_cache();
    ctx.timeline_cache.borrow_mut().keys.clear();
    ctx.timeline_cache.borrow_mut().rows.clear();
    ctx.last_rendered_msg_sig.borrow_mut().clear();
    apply_snapshot(ctx, snap);
}

/// Shows the system notifications that the session queued. Without a
/// notification service, GLib drops them silently.
fn show_message_alerts(ctx: &Rc<UiContext>) {
    let alerts = match ctx.session.try_lock() {
        Ok(mut guard) => guard.drain_message_alerts(),
        Err(_) => return,
    };
    // GLib reports a critical error if it has no session bus to send on.
    let Some(app) = ctx
        .widgets
        .window
        .application()
        .filter(|app| app.dbus_connection().is_some())
    else {
        return;
    };
    for alert in alerts {
        let notification = gio::Notification::new(&alert.title);
        notification.set_body(Some(&alert.body));
        notification.set_default_action_and_target_value(
            "app.open-conversation",
            Some(&alert.target.to_action_target().to_variant()),
        );
        app.send_notification(Some(&alert.message_id), &notification);
    }
}

/// Brings the window back and opens the conversation of a clicked notification.
fn open_message_alert(ctx: &Rc<UiContext>, target: &MessageAlertTarget) {
    ctx.widgets.window.set_visible(true);
    ctx.widgets.window.present();
    if let Some(tray) = ctx.tray.borrow().as_ref() {
        tray.update(&ctx.latest_snapshot.borrow(), true);
    }
    let can_open = ctx
        .session
        .lock()
        .is_ok_and(|guard| guard.can_open_alert_target(target));
    if !can_open {
        return;
    }
    if target.is_direct {
        open_direct_message_view(ctx, &target.conversation_id, None);
        return;
    }
    if let Ok(mut guard) = ctx.session.lock() {
        guard.set_selected_channel_id(Some(target.conversation_id.clone()));
    }
    close_direct_message_view(ctx);
}

fn close_direct_message_view(ctx: &Rc<UiContext>) {
    close_profile_popover(ctx);
    close_reader_inspector_popover(ctx);
    cancel_editing_message(ctx, false);
    ctx.mention_state.borrow_mut().reset();
    rebuild_mention_popover(ctx);
    let snap = if let Ok(mut guard) = ctx.session.lock() {
        guard.close_direct_message();
        guard.snapshot()
    } else {
        return;
    };
    ctx.attachment_cache.clear_for_channel_switch();
    ctx.texture_cache.clear_for_channel_switch();
    clear_corner_tail_cache();
    ctx.timeline_cache.borrow_mut().keys.clear();
    ctx.timeline_cache.borrow_mut().rows.clear();
    ctx.last_rendered_msg_sig.borrow_mut().clear();
    apply_snapshot(ctx, snap);
}

fn close_profile_popover(ctx: &Rc<UiContext>) {
    // Drop the `RefMut` guard before calling `popdown()`/`unparent()` so a
    // synchronous `connect_closed` handler never triggers `BorrowMutError`.
    ctx.profile_popover_is_sticky.set(false);
    let existing = ctx.profile_popover.borrow_mut().take();
    if let Some(pop) = existing {
        pop.popdown();
        if pop.parent().is_some() {
            pop.unparent();
        }
    }
}

fn present_user_profile_popover(
    ctx: &Rc<UiContext>,
    anchor: &impl IsA<gtk::Widget>,
    user_id: &str,
    display_name: &str,
) {
    close_profile_popover(ctx);
    let snap = ctx.latest_snapshot.borrow().clone();
    let is_self = snap.local_identity.as_deref() == Some(user_id);
    let is_ignored = snap.is_ignored(user_id);
    let locale = ctx.reader_locale;

    let pop = gtk::Popover::new();
    pop.set_parent(anchor);
    pop.set_autohide(true);

    let body = gtk::Box::new(gtk::Orientation::Vertical, 10);
    body.add_css_class("mumbo-profile-popover-body");
    body.set_size_request(PROFILE_POPOVER_WIDTH, -1);

    let safe_display = resolve_peer_display_label(Some(display_name), user_id);
    let header = gtk::Box::new(gtk::Orientation::Horizontal, 12);
    let avatar =
        build_reader_avatar_widget(ctx, &snap, user_id, safe_display, None, None, 48, false);
    header.append(&avatar);
    let info_col = gtk::Box::new(gtk::Orientation::Vertical, 2);
    info_col.set_valign(gtk::Align::Center);
    let name_lbl = gtk::Label::new(Some(safe_display));
    name_lbl.add_css_class("title-4");
    name_lbl.set_xalign(0.0);
    info_col.append(&name_lbl);
    if let Some(handle_str) = resolve_peer_handle(user_id) {
        let handle_lbl = gtk::Label::new(Some(&format!("@{handle_str}")));
        handle_lbl.add_css_class("caption");
        handle_lbl.add_css_class("dim-label");
        handle_lbl.set_xalign(0.0);
        info_col.append(&handle_lbl);
    }
    header.append(&info_col);
    body.append(&header);

    if !is_self {
        body.append(&gtk::Separator::new(gtk::Orientation::Horizontal));
        let actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);

        let msg_btn = gtk::Button::with_label(dm_action_label(locale));
        msg_btn.add_css_class("suggested-action");
        let ctx_m = Rc::clone(ctx);
        let id_m = user_id.to_string();
        let name_m = display_name.to_string();
        let pop_m = pop.clone();
        msg_btn.connect_clicked(move |_| {
            pop_m.popdown();
            open_direct_message_view(&ctx_m, &id_m, Some(&name_m));
        });
        actions.append(&msg_btn);

        let ignore_lbl = if is_ignored {
            match locale {
                ReaderLocale::En => "Unignore",
                ReaderLocale::ZhHans => "取消忽略",
            }
        } else {
            match locale {
                ReaderLocale::En => "Ignore",
                ReaderLocale::ZhHans => "忽略",
            }
        };
        let ignore_btn = gtk::Button::with_label(ignore_lbl);
        let ctx_i = Rc::clone(ctx);
        let id_i = user_id.to_string();
        let pop_i = pop.clone();
        ignore_btn.connect_clicked(move |_| {
            if let Ok(mut guard) = ctx_i.session.lock() {
                guard.set_identity_ignored(&id_i, !is_ignored);
                let next_snap = guard.snapshot();
                drop(guard);
                apply_snapshot(&ctx_i, next_snap);
            }
            pop_i.popdown();
        });
        actions.append(&ignore_btn);
        body.append(&actions);
    }

    let profile_glass = MumboGlassSurface::new(&body, POPOVER_CORNER_RADIUS, TIER2_BLUR_RADIUS_PX);
    pop.set_child(Some(&profile_glass));
    let slot = Rc::clone(&ctx.profile_popover);
    pop.connect_closed(move |p| {
        let is_same = slot.borrow().as_ref() == Some(p);
        if is_same {
            slot.borrow_mut().take();
        }
        if p.parent().is_some() {
            p.unparent();
        }
    });
    *ctx.profile_popover.borrow_mut() = Some(pop.clone());
    pop.popup();
}

fn attach_sender_dm_context_menu(
    ctx: &Rc<UiContext>,
    anchor: &impl IsA<gtk::Widget>,
    sender_identity: &str,
    sender_display_name: &str,
) {
    let right_click = gtk::GestureClick::new();
    right_click.set_button(3);
    let anchor_weak = anchor.downgrade();
    let ctx_m = Rc::clone(ctx);
    let id_m = sender_identity.to_string();
    let name_m = sender_display_name.to_string();
    right_click.connect_pressed(move |_, _, x, y| {
        let Some(target) = anchor_weak.upgrade() else {
            return;
        };
        let pop = gtk::Popover::new();
        pop.set_parent(&target);
        pop.set_has_arrow(false);
        pop.set_pointing_to(Some(&gdk::Rectangle::new(x as i32, y as i32, 1, 1)));
        let menu_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
        menu_box.set_margin_start(6);
        menu_box.set_margin_end(6);
        menu_box.set_margin_top(6);
        menu_box.set_margin_bottom(6);
        let dm_btn = make_overflow_menu_button(dm_action_label(ctx_m.reader_locale), false);
        let ctx_o = Rc::clone(&ctx_m);
        let id_o = id_m.clone();
        let name_o = name_m.clone();
        let pop_o = pop.clone();
        dm_btn.connect_clicked(move |_| {
            pop_o.popdown();
            open_direct_message_view(&ctx_o, &id_o, Some(&name_o));
        });
        menu_box.append(&dm_btn);
        pop.set_child(Some(&menu_box));
        pop.connect_closed(|p| {
            p.unparent();
        });
        pop.popup();
    });
    anchor.add_controller(right_click);
}

fn fetch_direct_conversations_async(
    ctx: &Rc<UiContext>,
    expected_scope: Option<DeferredPostJoinScope>,
) {
    let (client, token, epoch, scope_gen, server_key, identity, request_gen) =
        match ctx.session.lock() {
            Ok(g) => {
                if expected_scope.is_some_and(|s| g.deferred_post_join_scope() != s) {
                    return;
                }
                let (Some(c), Some(tok)) =
                    (g.api_client(), g.active_join_token().map(str::to_string))
                else {
                    return;
                };
                (
                    c,
                    tok,
                    g.connection_epoch(),
                    g.session_scope_generation(),
                    g.server_key(),
                    g.local_identity().map(str::to_string),
                    g.direct_conversations_mutation_generation(),
                )
            }
            Err(_) => return,
        };
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || {
        if let Some(s) = expected_scope {
            if let Ok(guard) = session.lock() {
                if !guard.is_connected() || guard.deferred_post_join_scope() != s {
                    return;
                }
            }
        }
        let Ok(resp) = client.list_direct_conversations(&token, Some(50)) else {
            return;
        };
        if let Ok(mut guard) = session.lock() {
            if !guard.is_connected()
                || expected_scope.is_some_and(|s| {
                    !DeferredPostJoinQueue::can_commit_response(s, guard.deferred_post_join_scope())
                })
                || guard.connection_epoch() != epoch
                || guard.session_scope_generation() != scope_gen
                || guard.server_key() != server_key
                || guard.local_identity().map(str::to_string) != identity
                || guard.active_join_token().map(str::to_string).as_deref() != Some(token.as_str())
            {
                return;
            }
            if guard.apply_direct_conversations_snapshot(resp.conversations, request_gen) {
                let _ = tx.send(UiUpdate {
                    snapshot: guard.snapshot(),
                    toast: None,
                });
            }
        }
    });
}

fn fetch_direct_history_async(ctx: &Rc<UiContext>, peer_identity: String) {
    let (client, token, epoch, scope_gen, server_key, identity) = match ctx.session.lock() {
        Ok(g) => {
            let (Some(c), Some(tok)) = (g.api_client(), g.active_join_token().map(str::to_string))
            else {
                return;
            };
            (
                c,
                tok,
                g.connection_epoch(),
                g.session_scope_generation(),
                g.server_key(),
                g.local_identity().map(str::to_string),
            )
        }
        Err(_) => return,
    };
    let session = Arc::clone(&ctx.session);
    let tx = ctx.tx.clone();
    std::thread::spawn(move || {
        let Ok(resp) = client.list_direct_messages(&peer_identity, &token, None, Some(50)) else {
            return;
        };
        if let Ok(mut guard) = session.lock() {
            if !guard.is_connected()
                || guard.connection_epoch() != epoch
                || guard.session_scope_generation() != scope_gen
                || guard.server_key() != server_key
                || guard.local_identity().map(str::to_string) != identity
                || guard.active_join_token().map(str::to_string).as_deref() != Some(token.as_str())
            {
                return;
            }
            if guard.apply_direct_history(&peer_identity, &resp) {
                let _ = tx.send(UiUpdate {
                    snapshot: guard.snapshot(),
                    toast: None,
                });
            }
        }
    });
}
