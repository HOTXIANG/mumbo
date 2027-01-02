//! Floating glass toast capsule replicating Apple's `ToastView.swift`.
//!
//! One static-chrome [`MumboGlassSurface`] floats above the split view. A new
//! toast replaces the current one, as on Apple; clicking it dismisses it.

use std::cell::RefCell;
use std::rc::Rc;
use std::time::Duration;

use gtk4 as gtk;
use gtk4::glib;
use gtk4::prelude::*;

use crate::chat_presentation::{effective_motion_duration_ms, MOTION_BANNER_SLIDE_MS};
use crate::liquid_glass::{MumboGlassSurface, TIER1_BLUR_RADIUS_PX};
use crate::state::ToastSeverity;

const TOAST_VISIBLE_DURATION: Duration = Duration::from_secs(5);
const TOAST_ACTION_VISIBLE_DURATION: Duration = Duration::from_secs(6);
const TOAST_CORNER_RADIUS: f64 = 24.0;

fn toast_transition_ms() -> u32 {
    let animate = gtk::Settings::default().is_none_or(|s| s.is_gtk_enable_animations());
    effective_motion_duration_ms(MOTION_BANNER_SLIDE_MS, animate)
}
const SEVERITY_CLASSES: [&str; 4] = [
    "mumbo-toast-info",
    "mumbo-toast-success",
    "mumbo-toast-warning",
    "mumbo-toast-error",
];

type ToastActionCallback = Rc<dyn Fn()>;

/// Icon name and CSS class for a toast severity.
fn severity_style(severity: ToastSeverity) -> (&'static str, &'static str) {
    match severity {
        ToastSeverity::Info => ("dialog-information-symbolic", SEVERITY_CLASSES[0]),
        ToastSeverity::Success => ("object-select-symbolic", SEVERITY_CLASSES[1]),
        ToastSeverity::Warning => ("dialog-warning-symbolic", SEVERITY_CLASSES[2]),
        ToastSeverity::Error => ("dialog-error-symbolic", SEVERITY_CLASSES[3]),
    }
}

/// Overlay host plus the single reusable toast capsule.
#[derive(Clone)]
pub struct ToastBanner {
    overlay: gtk::Overlay,
    revealer: gtk::Revealer,
    icon: gtk::Image,
    label: gtk::Label,
    action_button: gtk::Button,
    glass: MumboGlassSurface,
    hide_source: Rc<RefCell<Option<glib::SourceId>>>,
    action_callback: Rc<RefCell<Option<ToastActionCallback>>>,
}

impl ToastBanner {
    /// Wraps `content` so toasts float above it.
    pub fn new(content: &impl IsA<gtk::Widget>) -> Self {
        let icon = gtk::Image::new();
        icon.set_pixel_size(16);
        icon.set_valign(gtk::Align::Center);

        let label = gtk::Label::new(None);
        label.set_wrap(true);
        label.set_xalign(0.0);
        label.set_max_width_chars(72);

        let action_button = gtk::Button::new();
        action_button.add_css_class("suggested-action");
        action_button.add_css_class("mumbo-toast-action");
        action_button.set_valign(gtk::Align::Center);
        action_button.set_visible(false);

        let capsule = gtk::Box::builder()
            .orientation(gtk::Orientation::Horizontal)
            .spacing(10)
            .accessible_role(gtk::AccessibleRole::Alert)
            .build();
        capsule.add_css_class("mumbo-toast");
        capsule.append(&icon);
        capsule.append(&label);
        capsule.append(&action_button);
        let glass = MumboGlassSurface::new(&capsule, TOAST_CORNER_RADIUS, TIER1_BLUR_RADIUS_PX);
        glass.set_margin_start(16);
        glass.set_margin_end(16);
        glass.set_margin_top(8);
        glass.set_margin_bottom(16);

        let revealer = gtk::Revealer::new();
        revealer.set_halign(gtk::Align::Center);
        revealer.set_valign(gtk::Align::Start);
        revealer.set_transition_type(gtk::RevealerTransitionType::SlideDown);
        revealer.set_child(Some(&glass));
        // An empty capsule must not intercept clicks meant for the titlebar.
        revealer.set_visible(false);
        revealer.connect_child_revealed_notify(|r| {
            if !r.reveals_child() && !r.is_child_revealed() {
                r.set_visible(false);
            }
        });

        let overlay = gtk::Overlay::new();
        overlay.set_child(Some(content));
        overlay.add_overlay(&revealer);

        let banner = Self {
            overlay,
            revealer,
            icon,
            label,
            action_button,
            glass,
            hide_source: Rc::new(RefCell::new(None)),
            action_callback: Rc::new(RefCell::new(None)),
        };

        let revealer_weak_act = banner.revealer.downgrade();
        let hide_source_act = Rc::clone(&banner.hide_source);
        let callback_slot = Rc::clone(&banner.action_callback);
        banner.action_button.connect_clicked(move |_| {
            if let Some(source) = hide_source_act.borrow_mut().take() {
                source.remove();
            }
            if let Some(r) = revealer_weak_act.upgrade() {
                r.set_transition_duration(toast_transition_ms());
                r.set_reveal_child(false);
            }
            let cb = callback_slot.borrow_mut().take();
            if let Some(cb) = cb {
                cb();
            }
        });

        let click = gtk::GestureClick::new();
        let revealer_weak = banner.revealer.downgrade();
        let hide_source = Rc::clone(&banner.hide_source);
        let callback_slot_dismiss = Rc::clone(&banner.action_callback);
        click.connect_released(move |_, _, _, _| {
            if let Some(source) = hide_source.borrow_mut().take() {
                source.remove();
            }
            callback_slot_dismiss.borrow_mut().take();
            if let Some(r) = revealer_weak.upgrade() {
                r.set_transition_duration(toast_transition_ms());
                r.set_reveal_child(false);
            }
        });
        banner.glass.add_controller(click);
        banner
    }

    /// Root widget hosting the wrapped content and the toast layer.
    pub fn widget(&self) -> &gtk::Overlay {
        &self.overlay
    }

    /// Glass surface to keep in sync with animation and contrast settings.
    pub fn glass_surface(&self) -> &MumboGlassSurface {
        &self.glass
    }

    /// Shows `text`, replacing any toast that is still visible.
    pub fn show(&self, text: &str, severity: ToastSeverity) {
        self.show_with_action(text, severity, None, None);
    }

    /// Shows `text` with an optional inline CTA button, replacing any visible toast.
    pub fn show_with_action(
        &self,
        text: &str,
        severity: ToastSeverity,
        action_label: Option<&str>,
        on_action: Option<ToastActionCallback>,
    ) {
        let (icon_name, css_class) = severity_style(severity);
        self.icon.set_icon_name(Some(icon_name));
        for class in SEVERITY_CLASSES {
            self.icon.remove_css_class(class);
        }
        self.icon.add_css_class(css_class);
        self.label.set_text(text);

        let has_action = match (action_label, on_action) {
            (Some(lbl), Some(cb)) => {
                self.action_button.set_label(lbl);
                self.action_button
                    .update_property(&[gtk::accessible::Property::Label(lbl)]);
                self.action_button.set_visible(true);
                *self.action_callback.borrow_mut() = Some(cb);
                true
            }
            _ => {
                self.action_button.set_visible(false);
                self.action_callback.borrow_mut().take();
                false
            }
        };

        self.revealer.set_transition_duration(toast_transition_ms());
        self.revealer.set_visible(true);
        self.revealer.set_reveal_child(true);

        if let Some(previous) = self.hide_source.borrow_mut().take() {
            previous.remove();
        }
        let revealer_weak = self.revealer.downgrade();
        let slot = Rc::clone(&self.hide_source);
        let cb_slot = Rc::clone(&self.action_callback);
        let duration = if has_action {
            TOAST_ACTION_VISIBLE_DURATION
        } else {
            TOAST_VISIBLE_DURATION
        };
        let source = glib::timeout_add_local_once(duration, move || {
            slot.borrow_mut().take();
            cb_slot.borrow_mut().take();
            if let Some(r) = revealer_weak.upgrade() {
                r.set_transition_duration(toast_transition_ms());
                r.set_reveal_child(false);
            }
        });
        *self.hide_source.borrow_mut() = Some(source);
    }
}
