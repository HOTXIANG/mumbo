//! Native GTK4 / libadwaita settings section for desktop non-ducking audio
//! role routing (PipeWire / PulseAudio) and truthful WebRTC software AEC3
//! telemetry.
//!
//! Faithfully replicates `docs/ui-reference/desktop-non-ducking-audio/README.md`
//! using static libadwaita grouped rows (zero per-item scrolling shaders, zero
//! `GskGLShader`, and zero `wgpu`).

use std::cell::Cell;
use std::rc::Rc;
use std::sync::{Arc, Mutex};

use adw::prelude::*;
use gtk4 as gtk;
use gtk4::gdk;
use libadwaita as adw;
use mumbo_core::mcp::VoiceConnectionState;

use crate::state::{describe_audio_role_status, MumboSessionState, SessionSnapshot};
use crate::voice::AudioRole;

const AUDIO_ROLE_CSS: &str = r#"
.mumbo-audio-role-mono {
    font-variant-numeric: tabular-nums;
}
.mumbo-audio-role-warning {
    color: #c96a00;
}
"#;

const ROLE_LABELS: [&str; 2] = ["Non-Ducking Media (Default)", "OS System Call Mode"];

fn role_to_index(role: AudioRole) -> u32 {
    match role {
        AudioRole::NonDuckingMedia => 0,
        AudioRole::SystemCallMode => 1,
    }
}

fn index_to_role(idx: u32) -> AudioRole {
    match idx {
        1 => AudioRole::SystemCallMode,
        _ => AudioRole::NonDuckingMedia,
    }
}

fn install_audio_role_css() {
    thread_local! {
        static INSTALLED: Cell<bool> = const { Cell::new(false) };
    }
    INSTALLED.with(|flag| {
        if flag.get() {
            return;
        }
        let provider = gtk::CssProvider::new();
        provider.load_from_string(AUDIO_ROLE_CSS);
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

/// Live handle to the Audio Role & Echo Cancellation section mounted inside
/// `PreferencesWindow` -> **Audio & VAD**.
#[derive(Clone)]
pub struct AudioRoleSettingsSection {
    group: adw::PreferencesGroup,
    role_row: adw::ComboRow,
    backend_row: adw::ActionRow,
    backend_value_label: gtk::Label,
    restart_hint_row: adw::ActionRow,
    syncing: Rc<Cell<bool>>,
}

impl AudioRoleSettingsSection {
    /// Builds the Audio Role selector and truthful AEC3 / pre-ADM status rows.
    ///
    /// `on_change` is invoked off-lock whenever the user changes the role so
    /// the host window can apply the updated [`SessionSnapshot`]. Callers
    /// should capture weak references inside `on_change` to avoid cycles.
    pub fn build<F>(session: Arc<Mutex<MumboSessionState>>, on_change: F) -> Self
    where
        F: Fn(SessionSnapshot) + 'static,
    {
        install_audio_role_css();

        let group = adw::PreferencesGroup::builder()
            .title("Audio Role & Echo Cancellation")
            .description(
                "Controls PipeWire / PulseAudio stream role and in-app WebRTC software AEC3.",
            )
            .build();

        let role_row = adw::ComboRow::builder().title("Audio Role").build();
        role_row.set_model(Some(&gtk::StringList::new(&ROLE_LABELS)));
        role_row.set_subtitle_lines(0);

        let backend_value_label = gtk::Label::new(None);
        backend_value_label.add_css_class("caption");
        backend_value_label.add_css_class("mumbo-audio-role-mono");
        backend_value_label.add_css_class("dim-label");
        backend_value_label.set_xalign(1.0);
        backend_value_label.set_justify(gtk::Justification::Right);
        backend_value_label.set_wrap(true);
        backend_value_label.set_max_width_chars(40);
        backend_value_label.set_valign(gtk::Align::Center);

        let backend_row = adw::ActionRow::builder()
            .title("Voice Processing Backend")
            .build();
        backend_row.set_subtitle_lines(0);
        backend_row.add_suffix(&backend_value_label);

        let restart_icon = gtk::Image::from_icon_name("dialog-warning-symbolic");
        restart_icon.add_css_class("mumbo-audio-role-warning");
        restart_icon.set_valign(gtk::Align::Center);
        let restart_hint_row = adw::ActionRow::builder().title("Restart Required").build();
        restart_hint_row.set_subtitle_lines(0);
        restart_hint_row.add_prefix(&restart_icon);
        restart_hint_row.set_visible(false);

        group.add(&role_row);
        group.add(&backend_row);
        group.add(&restart_hint_row);

        let syncing = Rc::new(Cell::new(false));
        let syncing_cb = Rc::clone(&syncing);
        role_row.connect_selected_notify(move |row| {
            if syncing_cb.get() {
                return;
            }
            let next_role = index_to_role(row.selected());
            let snap = if let Ok(mut guard) = session.lock() {
                let _ = guard.set_audio_role(next_role);
                Some(guard.snapshot())
            } else {
                None
            };
            if let Some(snap) = snap {
                on_change(snap);
            }
        });

        Self {
            group,
            role_row,
            backend_row,
            backend_value_label,
            restart_hint_row,
            syncing,
        }
    }

    /// Returns the root `adw::PreferencesGroup` to attach to `audio_page`.
    pub fn group(&self) -> &adw::PreferencesGroup {
        &self.group
    }

    /// Updates controls and truthful AEC3 / pre-ADM readouts from `snapshot`.
    pub fn refresh(&self, snapshot: &SessionSnapshot) {
        let voice_connected =
            matches!(snapshot.voice_state, VoiceConnectionState::Connected { .. });
        let readout = describe_audio_role_status(
            &snapshot.audio_settings,
            &snapshot.audio_role_status,
            voice_connected,
        );

        let target_idx = role_to_index(snapshot.audio_role);
        self.syncing.set(true);
        if self.role_row.selected() != target_idx {
            self.role_row.set_selected(target_idx);
        }
        self.syncing.set(false);

        self.role_row.set_sensitive(readout.controls_enabled);
        self.role_row.set_subtitle(&readout.role_description);

        self.backend_value_label.set_text(&readout.backend_label);
        self.backend_value_label.remove_css_class("dim-label");
        self.backend_value_label
            .remove_css_class("mumbo-audio-role-warning");
        if readout.is_warning {
            self.backend_value_label
                .add_css_class("mumbo-audio-role-warning");
        } else {
            self.backend_value_label.add_css_class("dim-label");
        }
        self.backend_row.set_subtitle(&readout.env_status);
        let a11y_label = format!(
            "Voice Processing Backend: {}, {}",
            readout.backend_label, readout.env_status
        );
        self.backend_row
            .update_property(&[gtk::accessible::Property::Label(&a11y_label)]);

        if let Some(hint) = readout.restart_hint.as_deref() {
            self.restart_hint_row.set_subtitle(hint);
            self.restart_hint_row.set_visible(readout.restart_required);
        } else {
            self.restart_hint_row.set_subtitle("");
            self.restart_hint_row.set_visible(false);
        }
    }
}
