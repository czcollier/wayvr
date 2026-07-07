use wlx_common::config::InputEmulationMethod;

use super::hid::{self, VirtualKey};

use crate::subsystem::hid::provider::HidProvider;
use crate::subsystem::hid::provider::dummy::DummyProvider;
use crate::{backend::wayvr::WvrServerState, overlays::toast::Toast, subsystem::hid::XkbKeymap};

#[derive(Debug, Copy, Clone, PartialEq, Eq)]
pub enum KeyboardFocus {
    PhysicalScreen,
    WayVR, // (wayland window id data is handled internally),
}

pub struct HidWrapper {
    pub keyboard_focus: KeyboardFocus,
    pub inner: Box<dyn HidProvider>,
    pub keymap: Option<XkbKeymap>,
}

impl HidWrapper {
    pub fn new(method: InputEmulationMethod) -> (Self, Option<Toast>) {
        let (provider, toast): (Box<dyn HidProvider>, Option<Toast>) =
            if std::env::var("WVR_DISABLE_HID").is_ok() {
                // When capturing a host compositor output (e.g. Hyprland VR-1),
                // virtual input devices on that compositor interfere with the
                // real cursor and keyboard on other workspaces. Set
                // WVR_DISABLE_HID=1 to use a no-op provider instead.
                log::info!("WVR_DISABLE_HID set: skipping virtual input devices (DummyProvider)");
                (Box::new(DummyProvider {}), None)
            } else {
                let maybe_provider = match method {
                    InputEmulationMethod::Uinput => hid::provider::uinput::initialize_uinput(),
                    InputEmulationMethod::WlVirtual => {
                        hid::provider::wl_virtual::initialize_wl_virtual()
                    }
                    InputEmulationMethod::None => hid::provider::dummy::initialize_dummy(),
                };
                maybe_provider
                    .map(|provider| (provider, None))
                    .unwrap_or_else(|toast| (Box::new(DummyProvider {}), Some(toast)))
            };

        (
            Self {
                keyboard_focus: KeyboardFocus::PhysicalScreen,
                inner: provider,
                keymap: None,
            },
            toast,
        )
    }

    pub fn send_key_routed(
        &self,
        wvr_server: Option<&mut WvrServerState>,
        key: VirtualKey,
        down: bool,
    ) {
        match self.keyboard_focus {
            KeyboardFocus::PhysicalScreen => self.inner.send_key(key, down),
            KeyboardFocus::WayVR => {
                if let Some(wvr_server) = wvr_server {
                    wvr_server.send_key(key as u32, down);
                }
            }
        }
    }

    pub fn keymap_changed(&mut self, wvr_server: Option<&mut WvrServerState>, keymap: &XkbKeymap) {
        if let Some(wvr_server) = wvr_server {
            let _ = wvr_server
                .set_keymap(&keymap.inner)
                .inspect_err(|e| log::error!("Could not set WayVR keymap: {e:?}"));
        } else {
            self.keymap = Some(keymap.clone());
            self.inner.set_keymap(&keymap);
        }

        log::info!(
            "Keymap changed: {}",
            keymap.inner.layouts().next().unwrap_or("Unknown")
        );
    }

    pub fn set_modifiers_routed(&mut self, wvr_server: Option<&mut WvrServerState>, mods: u8) {
        match self.keyboard_focus {
            KeyboardFocus::PhysicalScreen => self.inner.set_modifiers(mods),
            KeyboardFocus::WayVR => {
                if let Some(wvr_server) = wvr_server {
                    wvr_server.set_modifiers(mods);
                }
            }
        }
    }
}
