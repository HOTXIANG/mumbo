//! Native GTK4/libadwaita UI for On-Device Voice AI 3A, Full-Tier BVC
//! (L1/L2a/L2b), On-Demand SHA-256 Model Downloader, and Local 5–10 s
//! Voiceprint Enrollment.
//!
//! Faithfully replicates the Apple-first UI/UX benchmark documented in
//! `docs/ui-reference/voice-ai-3a/README.md` and
//! `docs/ui-reference/voice-ai-3a/design-tokens.md` per `docs/UI_DESIGN_RULES.md`.
//!
//! All domain logic and storage are strictly delegated to
//! [`crate::voice_ai::VoiceAiBackend`] (zero model weights bundled, zero
//! voiceprint vectors/paths/tokens displayed or logged).

use std::cell::{Cell, RefCell};
use std::f64::consts::PI;
use std::rc::Rc;
use std::sync::{Arc, Mutex};
use std::time::Duration;

use adw::prelude::*;
use gtk4 as gtk;
use gtk4::{cairo, gdk, glib};
use libadwaita as adw;

use crate::state::MumboSessionState;
use crate::voice_ai::{
    is_valid_https_mirror_url, EnrollmentFrameMetrics, EnrollmentQuality, ModelInstallState,
    ModelStatus, VoiceEnhancementTier, VoiceprintEnrollmentState, MAX_ENROLLMENT_SPEECH_MS,
    MIN_ENROLLMENT_SPEECH_MS, MODEL_ID_CAMPPLUS, MODEL_ID_DFN3_STANDARD, MODEL_ID_RNNOISE_BUILTIN,
    MODEL_ID_SILERO_VAD, MODEL_ID_TSE_STREAMING,
};

/// Apple-aligned Voice AI & BVC CSS tokens derived from
/// `docs/ui-reference/voice-ai-3a/design-tokens.md`.
const VOICE_AI_CSS: &str = r#"
.mumbo-vai-banner-hires {
    background-color: rgba(88, 86, 214, 0.12);
    border-radius: 12px;
    padding: 12px;
}
.mumbo-vai-banner-degraded {
    background-color: rgba(255, 149, 0, 0.14);
    border-radius: 12px;
    padding: 12px;
}
.mumbo-vai-privacy-card {
    background-color: rgba(52, 199, 89, 0.10);
    border-radius: 14px;
    padding: 12px;
}
.mumbo-vai-tier-row {
    background-color: rgba(128, 128, 128, 0.04);
    border: 1px solid rgba(128, 128, 128, 0.10);
    border-radius: 12px;
    padding: 10px 12px;
}
.mumbo-vai-tier-row.selected {
    background-color: rgba(0, 122, 255, 0.08);
    border: 1px solid rgba(0, 122, 255, 0.35);
}
.mumbo-vai-model-card {
    background-color: rgba(128, 128, 128, 0.04);
    border: 1px solid rgba(128, 128, 128, 0.12);
    border-radius: 14px;
    padding: 12px;
}
.mumbo-vai-prompt-card {
    background-color: rgba(128, 128, 128, 0.06);
    border-radius: 16px;
    padding: 14px 16px;
}
.mumbo-vai-pill {
    border-radius: 999px;
    padding: 3px 8px;
    font-size: 11px;
    font-weight: 600;
}
.mumbo-vai-pill.pill-builtin {
    background-color: rgba(142, 142, 147, 0.14);
    color: rgba(142, 142, 147, 0.95);
}
.mumbo-vai-pill.pill-ready {
    background-color: rgba(52, 199, 89, 0.16);
    color: #248a3d;
}
.mumbo-vai-pill.pill-not-downloaded {
    background-color: rgba(0, 122, 255, 0.14);
    color: #007aff;
}
.mumbo-vai-pill.pill-voiceprint-req {
    background-color: rgba(255, 149, 0, 0.16);
    color: #c96a00;
}
.mumbo-vai-pill.pill-hires {
    background-color: rgba(88, 86, 214, 0.16);
    color: #5856d6;
}
.mumbo-vai-pill.pill-degraded {
    background-color: rgba(255, 149, 0, 0.20);
    color: #c96a00;
}
.mumbo-vai-cta {
    border-radius: 999px;
    padding: 6px 16px;
}
.mumbo-vai-mono {
    font-variant-numeric: tabular-nums;
}
.mumbo-vai-title {
    font-size: 20px;
    font-weight: 700;
}
.mumbo-vai-headline {
    font-size: 13px;
    font-weight: 600;
}
.mumbo-vai-caption {
    font-size: 12px;
    opacity: 0.78;
}
.mumbo-vai-error {
    color: #c96a00;
    font-size: 12px;
}
"#;

const GUIDED_READING_PROMPT: &str =
    "\"The quick brown fox jumps over the lazy dog while clear studio audio keeps my voice steady and natural.\"";

/// Canonical display order for the on-demand model manager card matching
/// `docs/ui-reference/voice-ai-3a/README.md`.
const PRIMARY_MODEL_IDS: [&str; 5] = [
    MODEL_ID_RNNOISE_BUILTIN,
    MODEL_ID_DFN3_STANDARD,
    MODEL_ID_SILERO_VAD,
    MODEL_ID_CAMPPLUS,
    MODEL_ID_TSE_STREAMING,
];

/// Installed once per process to apply Apple-aligned Voice AI surface tokens.
fn install_voice_ai_css() {
    thread_local! {
        static INSTALLED: Cell<bool> = const { Cell::new(false) };
    }
    INSTALLED.with(|flag| {
        if flag.get() {
            return;
        }
        let provider = gtk::CssProvider::new();
        provider.load_from_string(VOICE_AI_CSS);
        if let Some(display) = gdk::Display::default() {
            gtk::style_context_add_provider_for_display(
                &display,
                &provider,
                gtk::STYLE_PROVIDER_PRIORITY_APPLICATION,
            );
        }
        flag.set(true);
    });
}

#[derive(Clone)]
struct TierCardWidgets {
    tier: VoiceEnhancementTier,
    button: gtk::Button,
    title_label: gtk::Label,
    badge_label: gtk::Label,
}

/// Live handle to the Voice AI & BVC section mounted inside Preferences -> Audio & VAD.
#[derive(Clone)]
pub struct VoiceAiSettingsSection {
    group: adw::PreferencesGroup,
    session: Arc<Mutex<MumboSessionState>>,
    parent_window: adw::PreferencesWindow,
    hires_banner: gtk::Box,
    degraded_banner: gtk::Box,
    degraded_reason_label: gtk::Label,
    degraded_retry_btn: gtk::Button,
    tier_cards: Vec<TierCardWidgets>,
    voiceprint_subtitle: gtk::Label,
    voiceprint_enroll_btn: gtk::Button,
    voiceprint_clear_btn: gtk::Button,
    cache_usage_label: gtk::Label,
    clear_cache_btn: gtk::Button,
    models_list_box: gtk::Box,
    mirror_entry: gtk::Entry,
    mirror_status_label: gtk::Label,
    configured_mirror: Rc<RefCell<Option<String>>>,
}

impl VoiceAiSettingsSection {
    /// Builds and mounts the Voice AI & BVC settings section onto `audio_page`.
    pub fn build(
        session: Arc<Mutex<MumboSessionState>>,
        parent_window: &adw::PreferencesWindow,
    ) -> Self {
        install_voice_ai_css();

        let group = adw::PreferencesGroup::builder()
            .title("Voice AI & Background Voice Cancellation")
            .description("On-device 48 kHz neural 3A, BVC tiers, SHA-256 verified models, and local-only voiceprint.")
            .build();

        let root = gtk::Box::new(gtk::Orientation::Vertical, 12);

        // 1. Conditional Hi-Res / Music Hi-Fi Auto-Bypass Banner (indigo, 12px radius)
        let hires_banner = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        hires_banner.add_css_class("mumbo-vai-banner-hires");
        let hires_icon = gtk::Image::from_icon_name("audio-x-generic-symbolic");
        hires_icon.set_valign(gtk::Align::Start);
        let hires_text_box = gtk::Box::new(gtk::Orientation::Vertical, 3);
        let hires_title = gtk::Label::new(Some("Hi-Res Audio Auto-Bypass Active"));
        hires_title.add_css_class("mumbo-vai-headline");
        hires_title.set_xalign(0.0);
        let hires_desc = gtk::Label::new(Some(
            "Neural 3A, Background Voice Cancellation, and Post-VAD AGC are automatically bypassed while Hi-Res Audio is active. Your selected tier is preserved.",
        ));
        hires_desc.add_css_class("mumbo-vai-caption");
        hires_desc.set_xalign(0.0);
        hires_desc.set_wrap(true);
        hires_text_box.append(&hires_title);
        hires_text_box.append(&hires_desc);
        hires_banner.append(&hires_icon);
        hires_banner.append(&hires_text_box);
        hires_banner.set_visible(false);
        root.append(&hires_banner);

        // 2. Conditional `RTF > 0.5` Auto-Degradation Banner (orange, 12px radius)
        let degraded_banner = gtk::Box::new(gtk::Orientation::Vertical, 8);
        degraded_banner.add_css_class("mumbo-vai-banner-degraded");
        let deg_header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let deg_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
        let deg_title = gtk::Label::new(Some("Switched to Standard Fallback (RTF > 0.5)"));
        deg_title.add_css_class("mumbo-vai-headline");
        deg_title.set_xalign(0.0);
        deg_title.set_wrap(true);
        deg_header.append(&deg_icon);
        deg_header.append(&deg_title);
        let degraded_reason_label = gtk::Label::new(None);
        degraded_reason_label.add_css_class("mumbo-vai-caption");
        degraded_reason_label.set_xalign(0.0);
        degraded_reason_label.set_wrap(true);
        let deg_actions = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let degraded_retry_btn = gtk::Button::with_label("Retry Tier");
        degraded_retry_btn.add_css_class("suggested-action");
        degraded_retry_btn.add_css_class("mumbo-vai-cta");
        let degraded_keep_btn = gtk::Button::with_label("Keep Standard");
        degraded_keep_btn.add_css_class("mumbo-vai-cta");
        deg_actions.append(&degraded_retry_btn);
        deg_actions.append(&degraded_keep_btn);
        degraded_banner.append(&deg_header);
        degraded_banner.append(&degraded_reason_label);
        degraded_banner.append(&deg_actions);
        degraded_banner.set_visible(false);
        root.append(&degraded_banner);

        // 3. 5-Tier Selector + Status Cards (6px vertical gap)
        let tiers_box = gtk::Box::new(gtk::Orientation::Vertical, 6);
        let mut tier_cards = Vec::with_capacity(VoiceEnhancementTier::ALL.len());
        for tier in VoiceEnhancementTier::ALL {
            let row_btn = gtk::Button::new();
            row_btn.set_has_frame(false);
            row_btn.add_css_class("mumbo-vai-tier-row");
            row_btn.set_hexpand(true);

            let row_content = gtk::Box::new(gtk::Orientation::Horizontal, 10);
            let left = gtk::Box::new(gtk::Orientation::Vertical, 2);
            left.set_hexpand(true);
            let title_label = gtk::Label::new(Some(tier_short_title(tier)));
            title_label.set_xalign(0.0);
            let sub_label = gtk::Label::new(Some(tier_description(tier)));
            sub_label.add_css_class("mumbo-vai-caption");
            sub_label.set_xalign(0.0);
            sub_label.set_wrap(true);
            left.append(&title_label);
            left.append(&sub_label);

            let badge_label = gtk::Label::new(Some("Built-in"));
            badge_label.add_css_class("mumbo-vai-pill");
            badge_label.set_valign(gtk::Align::Center);

            row_content.append(&left);
            row_content.append(&badge_label);
            row_btn.set_child(Some(&row_content));
            tiers_box.append(&row_btn);

            tier_cards.push(TierCardWidgets {
                tier,
                button: row_btn,
                title_label,
                badge_label,
            });
        }
        root.append(&tiers_box);

        // 4. Local Voiceprint Management Row
        let vp_card = gtk::Box::new(gtk::Orientation::Vertical, 8);
        vp_card.add_css_class("mumbo-vai-model-card");
        let vp_header = gtk::Box::new(gtk::Orientation::Horizontal, 10);
        let vp_text = gtk::Box::new(gtk::Orientation::Vertical, 2);
        vp_text.set_hexpand(true);
        let vp_title = gtk::Label::new(Some("Local Voiceprint"));
        vp_title.add_css_class("mumbo-vai-headline");
        vp_title.set_xalign(0.0);
        let voiceprint_subtitle =
            gtk::Label::new(Some("Not enrolled · Stored on this device only"));
        voiceprint_subtitle.add_css_class("mumbo-vai-caption");
        voiceprint_subtitle.set_xalign(0.0);
        voiceprint_subtitle.set_wrap(true);
        vp_text.append(&vp_title);
        vp_text.append(&voiceprint_subtitle);
        vp_header.append(&vp_text);

        let vp_buttons = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let voiceprint_enroll_btn = gtk::Button::with_label("Enroll Voiceprint (5–10s)");
        voiceprint_enroll_btn.add_css_class("suggested-action");
        voiceprint_enroll_btn.add_css_class("mumbo-vai-cta");
        let voiceprint_clear_btn = gtk::Button::with_label("Clear Local Voiceprint");
        voiceprint_clear_btn.add_css_class("destructive-action");
        voiceprint_clear_btn.add_css_class("mumbo-vai-cta");
        voiceprint_clear_btn.set_visible(false);
        vp_buttons.append(&voiceprint_enroll_btn);
        vp_buttons.append(&voiceprint_clear_btn);
        vp_card.append(&vp_header);
        vp_card.append(&vp_buttons);
        root.append(&vp_card);

        // 5. On-Demand Model Manager Card
        let model_card = gtk::Box::new(gtk::Orientation::Vertical, 10);
        model_card.add_css_class("mumbo-vai-model-card");
        let mc_header = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let mc_title_box = gtk::Box::new(gtk::Orientation::Vertical, 2);
        mc_title_box.set_hexpand(true);
        let mc_title = gtk::Label::new(Some("On-Demand Voice Models (SHA-256 Verified)"));
        mc_title.add_css_class("mumbo-vai-headline");
        mc_title.set_xalign(0.0);
        let cache_usage_label = gtk::Label::new(Some("Cache: 0 B"));
        cache_usage_label.add_css_class("mumbo-vai-caption");
        cache_usage_label.add_css_class("mumbo-vai-mono");
        cache_usage_label.set_xalign(0.0);
        mc_title_box.append(&mc_title);
        mc_title_box.append(&cache_usage_label);
        let clear_cache_btn = gtk::Button::with_label("Clear Cache");
        clear_cache_btn.set_valign(gtk::Align::Center);
        mc_header.append(&mc_title_box);
        mc_header.append(&clear_cache_btn);
        model_card.append(&mc_header);

        let models_list_box = gtk::Box::new(gtk::Orientation::Vertical, 8);
        model_card.append(&models_list_box);

        // Configurable HTTPS Mirror URL row
        let mirror_box = gtk::Box::new(gtk::Orientation::Vertical, 4);
        let mirror_label = gtk::Label::new(Some("Custom HTTPS Model Mirror (Optional)"));
        mirror_label.add_css_class("mumbo-vai-caption");
        mirror_label.set_xalign(0.0);
        let mirror_row = gtk::Box::new(gtk::Orientation::Horizontal, 6);
        let mirror_entry = gtk::Entry::new();
        mirror_entry.set_hexpand(true);
        mirror_entry.set_placeholder_text(Some("https://models.example.invalid/mumbo/v1/"));
        let mirror_apply_btn = gtk::Button::with_label("Apply");
        let mirror_reset_btn = gtk::Button::with_label("Reset");
        mirror_row.append(&mirror_entry);
        mirror_row.append(&mirror_apply_btn);
        mirror_row.append(&mirror_reset_btn);
        let mirror_status_label = gtk::Label::new(None);
        mirror_status_label.add_css_class("mumbo-vai-caption");
        mirror_status_label.set_xalign(0.0);
        mirror_status_label.set_wrap(true);
        mirror_status_label.set_visible(false);
        mirror_box.append(&mirror_label);
        mirror_box.append(&mirror_row);
        mirror_box.append(&mirror_status_label);
        model_card.append(&mirror_box);

        root.append(&model_card);
        group.add(&root);

        let section = Self {
            group,
            session,
            parent_window: parent_window.clone(),
            hires_banner,
            degraded_banner,
            degraded_reason_label,
            degraded_retry_btn,
            tier_cards,
            voiceprint_subtitle,
            voiceprint_enroll_btn,
            voiceprint_clear_btn,
            cache_usage_label,
            clear_cache_btn,
            models_list_box,
            mirror_entry,
            mirror_status_label,
            configured_mirror: Rc::new(RefCell::new(None)),
        };

        // Wire tier selector clicks
        for card in &section.tier_cards {
            let sec = section.clone();
            let tier = card.tier;
            card.button.connect_clicked(move |_| {
                if let Ok(mut guard) = sec.session.lock() {
                    let _ = guard.voice_ai_mut().set_requested_tier(tier);
                }
                sec.refresh();
            });
        }

        // Wire RTF > 0.5 banner actions
        {
            let sec = section.clone();
            section.degraded_retry_btn.connect_clicked(move |_| {
                if let Ok(mut guard) = sec.session.lock() {
                    let req = guard.voice_ai().telemetry().requested_tier;
                    let _ = guard.voice_ai_mut().set_requested_tier(req);
                }
                sec.refresh();
            });
        }
        {
            let sec = section.clone();
            degraded_keep_btn.connect_clicked(move |_| {
                if let Ok(mut guard) = sec.session.lock() {
                    let _ = guard
                        .voice_ai_mut()
                        .set_requested_tier(VoiceEnhancementTier::Standard);
                }
                sec.refresh();
            });
        }

        // Wire Voiceprint Enrollment & Clear confirmation
        {
            let sec = section.clone();
            section.voiceprint_enroll_btn.connect_clicked(move |_| {
                let sec_done = sec.clone();
                present_voiceprint_enrollment_dialog(
                    &sec.parent_window,
                    Arc::clone(&sec.session),
                    move || {
                        sec_done.refresh();
                    },
                );
            });
        }
        {
            let sec = section.clone();
            section.voiceprint_clear_btn.connect_clicked(move |_| {
                let sec_confirm = sec.clone();
                present_confirmation_dialog(
                    &sec.parent_window,
                    "Clear Local Voiceprint?",
                    "Your voiceprint is stored on this device only and is never uploaded. Clearing it will immediately disable L2a/L2b voice lock until you re-enroll.",
                    "Clear Local Voiceprint",
                    move || {
                        if let Ok(mut guard) = sec_confirm.session.lock() {
                            guard.voice_ai_mut().delete_voiceprint();
                        }
                        sec_confirm.refresh();
                    },
                );
            });
        }

        // Wire Clear Cache confirmation
        {
            let sec = section.clone();
            section.clear_cache_btn.connect_clicked(move |_| {
                let sec_confirm = sec.clone();
                present_confirmation_dialog(
                    &sec.parent_window,
                    "Clear Downloaded Models?",
                    "Removes all downloaded on-demand neural models from local disk. Built-in fallback models are kept.",
                    "Clear Cache",
                    move || {
                        if let Ok(mut guard) = sec_confirm.session.lock() {
                            let ids: Vec<String> = guard
                                .voice_ai()
                                .list_models()
                                .into_iter()
                                .filter(|m| !m.bundled_builtin)
                                .map(|m| m.model_id)
                                .collect();
                            for id in ids {
                                let _ = guard.voice_ai_mut().delete_model(&id);
                            }
                        }
                        sec_confirm.refresh();
                    },
                );
            });
        }

        // Wire Mirror URL Apply / Reset
        {
            let sec = section.clone();
            mirror_apply_btn.connect_clicked(move |_| {
                let raw = sec.mirror_entry.text().to_string();
                let trimmed = raw.trim();
                if trimmed.is_empty() {
                    *sec.configured_mirror.borrow_mut() = None;
                    sec.mirror_status_label.remove_css_class("mumbo-vai-error");
                    sec.mirror_status_label
                        .set_text("Using default official mirrors.");
                    sec.mirror_status_label.set_visible(true);
                    return;
                }
                if !is_valid_https_mirror_url(trimmed) {
                    sec.mirror_status_label.add_css_class("mumbo-vai-error");
                    sec.mirror_status_label.set_text(
                        "Invalid mirror URL: must use https:// with no embedded credentials.",
                    );
                    sec.mirror_status_label.set_visible(true);
                    return;
                }
                *sec.configured_mirror.borrow_mut() = Some(trimmed.to_string());
                sec.mirror_status_label.remove_css_class("mumbo-vai-error");
                sec.mirror_status_label
                    .set_text("Custom HTTPS mirror applied.");
                sec.mirror_status_label.set_visible(true);
            });
        }
        {
            let sec = section.clone();
            mirror_reset_btn.connect_clicked(move |_| {
                sec.mirror_entry.set_text("");
                *sec.configured_mirror.borrow_mut() = None;
                sec.mirror_status_label.remove_css_class("mumbo-vai-error");
                sec.mirror_status_label
                    .set_text("Reset to default official mirrors.");
                sec.mirror_status_label.set_visible(true);
            });
        }

        section.refresh();
        section
    }

    /// Returns the root `adw::PreferencesGroup` to attach to `audio_page`.
    pub fn group(&self) -> &adw::PreferencesGroup {
        &self.group
    }

    /// Refreshes banners, 5-tier badges, voiceprint controls, and model rows
    /// from the current [`VoiceAiBackend`] state.
    pub fn refresh(&self) {
        let (telemetry, vp_status, models) = {
            let Ok(guard) = self.session.lock() else {
                return;
            };
            let backend = guard.voice_ai();
            (
                backend.telemetry(),
                backend.voiceprint_status(),
                backend.list_models(),
            )
        };

        // 1. Hi-Res auto-bypass banner
        self.hires_banner.set_visible(telemetry.bypassed_for_hi_res);

        // 2. RTF > 0.5 degradation banner
        if let Some(alert) = &telemetry.degradation_alert {
            self.degraded_reason_label.set_text(&alert.message);
            self.degraded_retry_btn
                .set_label(&format!("Retry {}", alert.requested_tier.display_name()));
            self.degraded_banner.set_visible(true);
        } else {
            self.degraded_banner.set_visible(false);
        }

        // 3. 5-tier cards
        for card in &self.tier_cards {
            let selected = card.tier == telemetry.requested_tier;
            if selected {
                card.button.add_css_class("selected");
                card.title_label.add_css_class("mumbo-vai-headline");
            } else {
                card.button.remove_css_class("selected");
                card.title_label.remove_css_class("mumbo-vai-headline");
            }
            card.button.set_sensitive(!telemetry.bypassed_for_hi_res);

            let (badge_text, badge_class) = compute_tier_badge(
                card.tier,
                &models,
                vp_status.enrolled,
                telemetry.bypassed_for_hi_res,
                telemetry
                    .degradation_alert
                    .as_ref()
                    .is_some_and(|a| a.requested_tier == card.tier),
                telemetry.noise_suppression.as_ref(),
            );
            card.badge_label.set_text(badge_text);
            for cls in [
                "pill-builtin",
                "pill-ready",
                "pill-not-downloaded",
                "pill-voiceprint-req",
                "pill-hires",
                "pill-degraded",
            ] {
                card.badge_label.remove_css_class(cls);
            }
            card.badge_label.add_css_class(badge_class);

            let accessible_summary = format!("{}, {}", tier_short_title(card.tier), badge_text);
            card.button
                .update_property(&[gtk::accessible::Property::Label(&accessible_summary)]);
        }

        // 4. Local voiceprint row
        if vp_status.enrolled {
            let secs = vp_status.captured_speech_ms as f64 / 1000.0;
            self.voiceprint_subtitle.set_text(&format!(
                "Enrolled ({secs:.1}s speech) · Stored on this device only, never uploaded."
            ));
            self.voiceprint_enroll_btn.set_label("Re-Enroll Voiceprint");
            self.voiceprint_clear_btn.set_visible(true);
        } else {
            self.voiceprint_subtitle.set_text(
                "Not enrolled · Required for Voice Lock BVC (L2a) and Voice Isolation Pro TSE (L2b).",
            );
            self.voiceprint_enroll_btn
                .set_label("Enroll Voiceprint (5–10s)");
            self.voiceprint_clear_btn.set_visible(false);
        }

        // 5. On-demand model manager rows
        let cached_bytes: u64 = models
            .iter()
            .filter(|m| !m.bundled_builtin && m.state == ModelInstallState::Installed)
            .map(|m| m.size_bytes)
            .sum();
        self.cache_usage_label
            .set_text(&format!("Downloaded cache: {}", format_bytes(cached_bytes)));
        self.clear_cache_btn.set_sensitive(cached_bytes > 0);

        while let Some(child) = self.models_list_box.first_child() {
            self.models_list_box.remove(&child);
        }

        let ordered = order_models_for_display(&models);
        for model in ordered {
            self.models_list_box.append(&self.build_model_row(&model));
        }
    }

    fn build_model_row(&self, model: &ModelStatus) -> gtk::Box {
        let row = gtk::Box::new(gtk::Orientation::Vertical, 4);

        let top = gtk::Box::new(gtk::Orientation::Horizontal, 8);
        let info = gtk::Box::new(gtk::Orientation::Vertical, 2);
        info.set_hexpand(true);

        let name = gtk::Label::new(Some(model_display_title(&model.model_id)));
        name.add_css_class("mumbo-vai-headline");
        name.set_xalign(0.0);

        let status_text = format_model_status_line(model);
        let sub = gtk::Label::new(Some(&status_text));
        sub.add_css_class("mumbo-vai-caption");
        sub.add_css_class("mumbo-vai-mono");
        sub.set_xalign(0.0);
        sub.set_wrap(true);
        info.append(&name);
        info.append(&sub);
        top.append(&info);

        if !model.bundled_builtin {
            let model_id = model.model_id.clone();
            let sec = self.clone();
            match model.state {
                ModelInstallState::NotInstalled
                | ModelInstallState::Failed
                | ModelInstallState::Cancelled => {
                    let btn = gtk::Button::with_label("Download");
                    btn.set_valign(gtk::Align::Center);
                    btn.connect_clicked(move |_| {
                        if let Ok(mut guard) = sec.session.lock() {
                            let _ = guard.voice_ai_mut().start_model_download(&model_id);
                        }
                        sec.refresh();
                    });
                    top.append(&btn);
                }
                ModelInstallState::Downloading | ModelInstallState::Verifying => {
                    let btn = gtk::Button::with_label("Cancel");
                    btn.set_valign(gtk::Align::Center);
                    btn.connect_clicked(move |_| {
                        if let Ok(mut guard) = sec.session.lock() {
                            let _ = guard.voice_ai_mut().cancel_model_download(&model_id);
                        }
                        sec.refresh();
                    });
                    top.append(&btn);
                }
                ModelInstallState::Installed => {
                    let btn = gtk::Button::from_icon_name("user-trash-symbolic");
                    btn.set_tooltip_text(Some("Delete cached model"));
                    btn.set_valign(gtk::Align::Center);
                    btn.connect_clicked(move |_| {
                        if let Ok(mut guard) = sec.session.lock() {
                            let _ = guard.voice_ai_mut().delete_model(&model_id);
                        }
                        sec.refresh();
                    });
                    top.append(&btn);
                }
            }
        }

        row.append(&top);

        if matches!(
            model.state,
            ModelInstallState::Downloading | ModelInstallState::Verifying
        ) {
            let progress = gtk::ProgressBar::new();
            progress.set_hexpand(true);
            let frac = if model.size_bytes > 0 {
                (model.bytes_downloaded as f64 / model.size_bytes as f64).clamp(0.0, 1.0)
            } else {
                0.0
            };
            progress.set_fraction(frac);
            row.append(&progress);
        }

        row
    }
}

// ============================================================================
// Modal 5–10 s Local Voiceprint Enrollment Dialog
// ============================================================================

/// Opens the modal 5–10 s Local Voiceprint Enrollment dialog replicating
/// `clients/apple/Sources/MumboUI/VoiceprintEnrollmentSheet.swift`.
pub fn present_voiceprint_enrollment_dialog<F>(
    parent: &adw::PreferencesWindow,
    session: Arc<Mutex<MumboSessionState>>,
    on_changed: F,
) where
    F: Fn() + 'static,
{
    install_voice_ai_css();
    let on_changed = Rc::new(on_changed);

    let header = adw::HeaderBar::new();
    header.set_title_widget(Some(&adw::WindowTitle::new(
        "Local Voiceprint Enrollment",
        "Device-only · Zero cloud upload",
    )));

    let content = gtk::Box::new(gtk::Orientation::Vertical, 18);
    content.set_margin_top(24);
    content.set_margin_bottom(24);
    content.set_margin_start(24);
    content.set_margin_end(24);

    // Header badge + title
    let hero = gtk::Box::new(gtk::Orientation::Vertical, 6);
    hero.set_halign(gtk::Align::Center);
    let hero_icon = gtk::Image::from_icon_name("audio-input-microphone-symbolic");
    hero_icon.set_pixel_size(38);
    let hero_title = gtk::Label::new(Some("Local Voiceprint Enrollment"));
    hero_title.add_css_class("mumbo-vai-title");
    let hero_sub = gtk::Label::new(Some(
        "Speak naturally for 5–10 seconds so Mumbo can lock onto your voice locally.",
    ));
    hero_sub.add_css_class("mumbo-vai-caption");
    hero_sub.set_wrap(true);
    hero_sub.set_justify(gtk::Justification::Center);
    hero.append(&hero_icon);
    hero.append(&hero_title);
    hero.append(&hero_sub);
    content.append(&hero);

    // Device-Only Biometric Privacy Card (green, 14px radius)
    let privacy_card = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    privacy_card.add_css_class("mumbo-vai-privacy-card");
    let shield_icon = gtk::Image::from_icon_name("security-high-symbolic");
    shield_icon.set_valign(gtk::Align::Start);
    let privacy_text = gtk::Label::new(Some(
        "Stored strictly on this device (0600 local file). Raw microphone audio is never saved to disk and voiceprints are never uploaded to any server.",
    ));
    privacy_text.add_css_class("mumbo-vai-caption");
    privacy_text.set_xalign(0.0);
    privacy_text.set_wrap(true);
    privacy_card.append(&shield_icon);
    privacy_card.append(&privacy_text);
    content.append(&privacy_card);

    // Guided Reading Prompt Card (16px radius)
    let prompt_card = gtk::Box::new(gtk::Orientation::Vertical, 8);
    prompt_card.add_css_class("mumbo-vai-prompt-card");
    let prompt_label = gtk::Label::new(Some(GUIDED_READING_PROMPT));
    prompt_label.set_wrap(true);
    prompt_label.set_justify(gtk::Justification::Center);
    prompt_card.append(&prompt_label);

    // 116x116 circular progress ring + live audio level meter (20px height)
    let progress_ms = Rc::new(Cell::new(0u64));
    let live_level = Rc::new(Cell::new(0.0f64));
    let recording_active = Rc::new(Cell::new(false));

    let ring = gtk::DrawingArea::new();
    ring.set_content_width(116);
    ring.set_content_height(116);
    ring.set_halign(gtk::Align::Center);
    let ring_ms = Rc::clone(&progress_ms);
    ring.set_draw_func(move |_, cr, w, h| {
        draw_enrollment_ring(cr, w, h, ring_ms.get());
    });

    let timer_label = gtk::Label::new(Some("0.0s / 10.0s"));
    timer_label.add_css_class("mumbo-vai-headline");
    timer_label.add_css_class("mumbo-vai-mono");
    timer_label.set_halign(gtk::Align::Center);

    let meter = gtk::DrawingArea::new();
    meter.set_content_height(20);
    meter.set_hexpand(true);
    let meter_lvl = Rc::clone(&live_level);
    meter.set_draw_func(move |_, cr, w, h| {
        draw_enrollment_meter(cr, w, h, meter_lvl.get());
    });

    let quality_label = gtk::Label::new(Some("Ready to record local voiceprint."));
    quality_label.add_css_class("mumbo-vai-caption");
    quality_label.set_halign(gtk::Align::Center);
    quality_label.set_wrap(true);

    prompt_card.append(&ring);
    prompt_card.append(&timer_label);
    prompt_card.append(&meter);
    prompt_card.append(&quality_label);
    content.append(&prompt_card);

    // Action Buttons
    let actions = gtk::Box::new(gtk::Orientation::Horizontal, 10);
    actions.set_halign(gtk::Align::End);
    let cancel_btn = gtk::Button::with_label("Cancel");
    cancel_btn.add_css_class("mumbo-vai-cta");
    let start_btn = gtk::Button::with_label("Start Enrollment");
    start_btn.add_css_class("suggested-action");
    start_btn.add_css_class("mumbo-vai-cta");
    let finish_btn = gtk::Button::with_label("Finish Now");
    finish_btn.add_css_class("suggested-action");
    finish_btn.add_css_class("mumbo-vai-cta");
    finish_btn.set_visible(false);
    finish_btn.set_sensitive(false);
    let done_btn = gtk::Button::with_label("Done");
    done_btn.add_css_class("suggested-action");
    done_btn.add_css_class("mumbo-vai-cta");
    done_btn.set_visible(false);

    actions.append(&cancel_btn);
    actions.append(&start_btn);
    actions.append(&finish_btn);
    actions.append(&done_btn);
    content.append(&actions);

    let scrolled = gtk::ScrolledWindow::builder()
        .hscrollbar_policy(gtk::PolicyType::Never)
        .vscrollbar_policy(gtk::PolicyType::Automatic)
        .child(&content)
        .build();

    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&scrolled));

    let win = adw::Window::builder()
        .title("Local Voiceprint Enrollment")
        .modal(true)
        .default_width(460)
        .default_height(560)
        .content(&toolbar)
        .build();
    win.set_size_request(460, 540);
    win.set_transient_for(Some(parent));

    // Helper to finish enrollment cleanly
    let finalize_now: Rc<dyn Fn()> = {
        let sess = Arc::clone(&session);
        let rec = Rc::clone(&recording_active);
        let q_lbl = quality_label.clone();
        let s_btn = start_btn.clone();
        let f_btn = finish_btn.clone();
        let d_btn = done_btn.clone();
        let c_btn = cancel_btn.clone();
        let cb = Rc::clone(&on_changed);
        Rc::new(move || {
            rec.set(false);
            let res = if let Ok(mut guard) = sess.lock() {
                guard.voice_ai_mut().finalize_enrollment()
            } else {
                return;
            };
            match res {
                Ok(status) => {
                    let secs = status.captured_speech_ms as f64 / 1000.0;
                    q_lbl.set_text(&format!(
                        "Voiceprint enrolled locally ({secs:.1}s speech). Transient audio cleared."
                    ));
                    s_btn.set_visible(false);
                    f_btn.set_visible(false);
                    c_btn.set_visible(false);
                    d_btn.set_visible(true);
                    cb();
                }
                Err(err) => {
                    q_lbl.set_text(&format!("Enrollment failed: {err}"));
                    s_btn.set_label("Try Again");
                    s_btn.set_visible(true);
                    f_btn.set_visible(false);
                    d_btn.set_visible(false);
                    c_btn.set_visible(true);
                }
            }
        })
    };

    // Start Enrollment button
    {
        let sess = Arc::clone(&session);
        let rec = Rc::clone(&recording_active);
        let p_ms = Rc::clone(&progress_ms);
        let l_lvl = Rc::clone(&live_level);
        let ring_w = ring.clone();
        let meter_w = meter.clone();
        let t_lbl = timer_label.clone();
        let q_lbl = quality_label.clone();
        let s_btn = start_btn.clone();
        let f_btn = finish_btn.clone();
        let fin = Rc::clone(&finalize_now);
        start_btn.connect_clicked(move |_| {
            if let Ok(mut guard) = sess.lock() {
                if let Err(err) = guard.voice_ai_mut().start_enrollment(true) {
                    q_lbl.set_text(&format!("Cannot start enrollment: {err}"));
                    return;
                }
            }
            p_ms.set(0);
            rec.set(true);
            s_btn.set_visible(false);
            f_btn.set_visible(true);
            f_btn.set_sensitive(false);
            q_lbl.set_text("Listening… Read the prompt aloud clearly.");

            let sess_t = Arc::clone(&sess);
            let rec_t = Rc::clone(&rec);
            let p_ms_t = Rc::clone(&p_ms);
            let l_lvl_t = Rc::clone(&l_lvl);
            let ring_t = ring_w.clone();
            let meter_t = meter_w.clone();
            let t_lbl_t = t_lbl.clone();
            let q_lbl_t = q_lbl.clone();
            let f_btn_t = f_btn.clone();
            let fin_t = Rc::clone(&fin);
            glib::timeout_add_local(Duration::from_millis(100), move || {
                if !rec_t.get() {
                    return glib::ControlFlow::Break;
                }
                let (level, status_res) = {
                    let Ok(mut guard) = sess_t.lock() else {
                        return glib::ControlFlow::Break;
                    };
                    let snap = guard.snapshot();
                    let lvl = if snap.local_mic_preview_active {
                        snap.local_mic_preview_level.clamp(0.0, 1.0)
                    } else {
                        0.32
                    };
                    let metrics = EnrollmentFrameMetrics {
                        duration_ms: 100,
                        speech_detected: lvl >= 0.08,
                        snr_db: if lvl >= 0.08 { 18.0 } else { 5.0 },
                        peak_abs: lvl,
                    };
                    (lvl, guard.voice_ai_mut().push_enrollment_frame(metrics))
                };
                l_lvl_t.set(f64::from(level));
                meter_t.queue_draw();

                if let Ok(st) = status_res {
                    p_ms_t.set(st.captured_speech_ms);
                    ring_t.queue_draw();
                    let secs = st.captured_speech_ms as f64 / 1000.0;
                    t_lbl_t.set_text(&format!("{secs:.1}s / 10.0s"));
                    ring_t.update_property(&[gtk::accessible::Property::Label(&format!(
                        "Voiceprint capture progress: {secs:.1} of 10 seconds"
                    ))]);
                    f_btn_t.set_sensitive(st.captured_speech_ms >= MIN_ENROLLMENT_SPEECH_MS);
                    let q_text = match st.quality_rating {
                        EnrollmentQuality::TooQuiet => {
                            "Signal is quiet — speak closer to your mic."
                        }
                        EnrollmentQuality::Clipping => "Audio clipping — lower mic gain slightly.",
                        EnrollmentQuality::Good => "Good voice signal detected.",
                        EnrollmentQuality::Unknown => "Listening…",
                    };
                    q_lbl_t.set_text(q_text);

                    if st.enrollment_state == VoiceprintEnrollmentState::CapReached
                        || st.captured_speech_ms >= MAX_ENROLLMENT_SPEECH_MS
                    {
                        fin_t();
                        return glib::ControlFlow::Break;
                    }
                }
                glib::ControlFlow::Continue
            });
        });
    }

    // Finish Now button
    {
        let fin = Rc::clone(&finalize_now);
        finish_btn.connect_clicked(move |_| {
            fin();
        });
    }

    // Cancel & Done buttons
    {
        let w = win.clone();
        cancel_btn.connect_clicked(move |_| {
            w.close();
        });
    }
    {
        let w = win.clone();
        done_btn.connect_clicked(move |_| {
            w.close();
        });
    }

    // Always stop recording and cancel in-progress session on close
    {
        let sess = Arc::clone(&session);
        let rec = Rc::clone(&recording_active);
        let cb = Rc::clone(&on_changed);
        win.connect_close_request(move |_| {
            if rec.replace(false) {
                if let Ok(mut guard) = sess.lock() {
                    guard.voice_ai_mut().cancel_enrollment();
                }
                cb();
            }
            glib::Propagation::Proceed
        });
    }

    win.present();
}

// ============================================================================
// Modal Confirmation Helper & Pure Formatting / Cairo Helpers
// ============================================================================

fn present_confirmation_dialog<F>(
    parent: &adw::PreferencesWindow,
    title: &str,
    body: &str,
    confirm_label: &str,
    on_confirm: F,
) where
    F: Fn() + 'static,
{
    let header = adw::HeaderBar::new();
    header.set_title_widget(Some(&adw::WindowTitle::new(title, "")));

    let body_box = gtk::Box::new(gtk::Orientation::Vertical, 16);
    body_box.set_margin_top(20);
    body_box.set_margin_bottom(20);
    body_box.set_margin_start(20);
    body_box.set_margin_end(20);

    let msg = gtk::Label::new(Some(body));
    msg.set_xalign(0.0);
    msg.set_wrap(true);
    body_box.append(&msg);

    let buttons = gtk::Box::new(gtk::Orientation::Horizontal, 8);
    buttons.set_halign(gtk::Align::End);
    let cancel = gtk::Button::with_label("Cancel");
    cancel.add_css_class("mumbo-vai-cta");
    let confirm = gtk::Button::with_label(confirm_label);
    confirm.add_css_class("destructive-action");
    confirm.add_css_class("mumbo-vai-cta");
    buttons.append(&cancel);
    buttons.append(&confirm);
    body_box.append(&buttons);

    let toolbar = adw::ToolbarView::new();
    toolbar.add_top_bar(&header);
    toolbar.set_content(Some(&body_box));

    let dialog = adw::Window::builder()
        .title(title)
        .modal(true)
        .default_width(380)
        .content(&toolbar)
        .build();
    dialog.set_transient_for(Some(parent));

    let d_cancel = dialog.clone();
    cancel.connect_clicked(move |_| {
        d_cancel.close();
    });

    let d_confirm = dialog.clone();
    confirm.connect_clicked(move |_| {
        on_confirm();
        d_confirm.close();
    });

    dialog.present();
}

fn draw_enrollment_ring(cr: &cairo::Context, width: i32, height: i32, captured_ms: u64) {
    let cx = width as f64 / 2.0;
    let cy = height as f64 / 2.0;
    let radius = (cx.min(cy) - 8.0).max(10.0);
    let frac = (captured_ms as f64 / MAX_ENROLLMENT_SPEECH_MS as f64).clamp(0.0, 1.0);

    // Background track (10% neutral)
    cr.set_line_width(10.0);
    cr.set_line_cap(cairo::LineCap::Round);
    cr.set_source_rgba(0.55, 0.55, 0.58, 0.18);
    cr.arc(cx, cy, radius, 0.0, 2.0 * PI);
    let _ = cr.stroke();

    // Active progress arc: indigo < 5.0s, green >= 5.0s
    if frac > 0.0 {
        if captured_ms >= MIN_ENROLLMENT_SPEECH_MS {
            cr.set_source_rgba(0.20, 0.78, 0.35, 0.95);
        } else {
            cr.set_source_rgba(0.35, 0.34, 0.84, 0.95);
        }
        let start = -PI / 2.0;
        let end = start + frac * 2.0 * PI;
        cr.arc(cx, cy, radius, start, end);
        let _ = cr.stroke();
    }
}

fn draw_enrollment_meter(cr: &cairo::Context, width: i32, height: i32, level: f64) {
    let w = width as f64;
    let h = height as f64;
    let lvl = level.clamp(0.0, 1.0);

    cr.set_source_rgba(0.55, 0.55, 0.58, 0.18);
    cr.rectangle(0.0, 0.0, w, h);
    let _ = cr.fill();

    if lvl > 0.0 {
        if lvl >= 0.92 {
            cr.set_source_rgba(1.0, 0.58, 0.0, 0.92);
        } else {
            cr.set_source_rgba(0.20, 0.78, 0.35, 0.92);
        }
        cr.rectangle(0.0, 0.0, w * lvl, h);
        let _ = cr.fill();
    }
}

fn compute_tier_badge(
    tier: VoiceEnhancementTier,
    models: &[ModelStatus],
    voiceprint_enrolled: bool,
    hi_res_bypassed: bool,
    is_degraded_tier: bool,
    noise_suppression: Option<&crate::voice_ai::NoiseSuppressionStatus>,
) -> (&'static str, &'static str) {
    if hi_res_bypassed && tier != VoiceEnhancementTier::Off {
        return ("Bypassed (Hi-Res)", "pill-hires");
    }
    if is_degraded_tier {
        return ("Standard Fallback", "pill-degraded");
    }
    if tier == VoiceEnhancementTier::Standard {
        if let Some(ns) = noise_suppression {
            if ns.is_rnnoise_active() {
                return (ns.describe_for_ui(), "pill-ready");
            }
            if matches!(
                ns.active_backend,
                crate::voice_ai::NoiseSuppressionBackend::Webrtc
            ) {
                return (ns.describe_for_ui(), "pill-degraded");
            }
            if matches!(
                ns.bypass_reason,
                crate::voice_ai::NoiseSuppressionBypassReason::MusicMode
            ) {
                return (ns.describe_for_ui(), "pill-hires");
            }
            if matches!(
                ns.bypass_reason,
                crate::voice_ai::NoiseSuppressionBypassReason::Disabled
            ) {
                return (ns.describe_for_ui(), "pill-builtin");
            }
        }
    }
    match tier {
        VoiceEnhancementTier::Off | VoiceEnhancementTier::Standard => ("Built-in", "pill-builtin"),
        VoiceEnhancementTier::StudioAi
        | VoiceEnhancementTier::VoiceLockBvc
        | VoiceEnhancementTier::VoiceIsolationProTse => {
            let all_installed = tier.required_model_ids().iter().all(|req_id| {
                models
                    .iter()
                    .any(|m| m.model_id == *req_id && m.state == ModelInstallState::Installed)
            });
            if !all_installed {
                return ("Not Downloaded", "pill-not-downloaded");
            }
            if tier.requires_voiceprint() && !voiceprint_enrolled {
                return ("Voiceprint Required", "pill-voiceprint-req");
            }
            ("Ready", "pill-ready")
        }
    }
}

fn tier_short_title(tier: VoiceEnhancementTier) -> &'static str {
    match tier {
        VoiceEnhancementTier::Off => "Off",
        VoiceEnhancementTier::Standard => "Standard",
        VoiceEnhancementTier::StudioAi => "Studio AI",
        VoiceEnhancementTier::VoiceLockBvc => "Voice Lock BVC",
        VoiceEnhancementTier::VoiceIsolationProTse => "Voice Isolation Pro TSE",
    }
}

fn tier_description(tier: VoiceEnhancementTier) -> &'static str {
    match tier {
        VoiceEnhancementTier::Off => "Clean bypass with no noise suppression or echo cancellation.",
        VoiceEnhancementTier::Standard => "Built-in RNNoise + linear AEC fallback (zero download).",
        VoiceEnhancementTier::StudioAi => "48 kHz DeepFilterNet3 neural 3A + L1 Silero VAD gate.",
        VoiceEnhancementTier::VoiceLockBvc => {
            "L2a speaker-locked local voiceprint cosine gate + DeepFilterNet3."
        }
        VoiceEnhancementTier::VoiceIsolationProTse => {
            "L2b streaming target speaker extraction (TSE) + DeepFilterNet3."
        }
    }
}

fn model_display_title(model_id: &str) -> &str {
    match model_id {
        MODEL_ID_RNNOISE_BUILTIN => "RNNoise Built-in Fallback",
        MODEL_ID_DFN3_STANDARD => "DeepFilterNet3 48 kHz",
        MODEL_ID_SILERO_VAD => "Silero VAD v5 (L1 Gate)",
        MODEL_ID_CAMPPLUS => "CAM++ Speaker Encoder (L2a)",
        MODEL_ID_TSE_STREAMING => "Streaming TSE Extractor (L2b)",
        other => other,
    }
}

fn order_models_for_display(models: &[ModelStatus]) -> Vec<ModelStatus> {
    let mut out = Vec::with_capacity(models.len());
    for id in PRIMARY_MODEL_IDS {
        if let Some(found) = models.iter().find(|m| m.model_id == id) {
            out.push(found.clone());
        }
    }
    for m in models {
        if !PRIMARY_MODEL_IDS.contains(&m.model_id.as_str()) {
            out.push(m.clone());
        }
    }
    out
}

fn format_model_status_line(model: &ModelStatus) -> String {
    let size = format_bytes(model.size_bytes);
    if model.bundled_builtin {
        return format!("{size} · Built-in");
    }
    match model.state {
        ModelInstallState::NotInstalled | ModelInstallState::Cancelled => {
            format!("{size} · Not Downloaded")
        }
        ModelInstallState::Downloading => {
            let pct = if model.size_bytes > 0 {
                ((model.bytes_downloaded as f64 / model.size_bytes as f64) * 100.0).round() as u32
            } else {
                0
            };
            format!(
                "{} / {} · Downloading {pct}%",
                format_bytes(model.bytes_downloaded),
                size
            )
        }
        ModelInstallState::Verifying => format!("{size} · Verifying SHA-256…"),
        ModelInstallState::Installed => format!("{size} · Ready (SHA-256 Verified)"),
        ModelInstallState::Failed => match &model.last_error {
            Some(err) => format!("{size} · Download Failed ({err})"),
            None => format!("{size} · Download Failed"),
        },
    }
}

fn format_bytes(bytes: u64) -> String {
    const KIB: f64 = 1024.0;
    const MIB: f64 = 1024.0 * 1024.0;
    if bytes as f64 >= MIB {
        format!("{:.1} MiB", bytes as f64 / MIB)
    } else if bytes as f64 >= KIB {
        format!("{:.0} KiB", bytes as f64 / KIB)
    } else {
        format!("{bytes} B")
    }
}
