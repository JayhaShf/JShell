use std::sync::{
    Mutex,
    mpsc::{self, Receiver, Sender},
};

use rust_i18n::t;

#[cfg(not(target_os = "linux"))]
use tray_icon::menu::{Menu, MenuEvent, MenuId, MenuItem, PredefinedMenuItem};
#[cfg(not(target_os = "linux"))]
use tray_icon::{Icon, MouseButton, MouseButtonState, TrayIcon, TrayIconBuilder, TrayIconEvent};

#[cfg(target_os = "linux")]
use ksni::blocking::TrayMethods as _;

pub(crate) enum TrayRequest {
    ToggleWindow,
    /// Always restore/activate the window, regardless of how it was minimized.
    ShowWindow,
    Quit,
}

#[cfg(not(target_os = "linux"))]
const TOGGLE_WINDOW_ID: &str = "tray-toggle-window";
#[cfg(not(target_os = "linux"))]
const QUIT_ID: &str = "tray-quit";

/// Requests are forwarded through a swappable sender that is replaced each
/// time the tray is recreated.
static REQUEST_TX: Mutex<Option<Sender<TrayRequest>>> = Mutex::new(None);

#[cfg(not(target_os = "linux"))]
fn install_global_handlers() {
    use std::sync::Once;
    static INSTALLED: Once = Once::new();
    INSTALLED.call_once(|| {
        MenuEvent::set_event_handler(Some(|event: MenuEvent| {
            let request = if event.id() == &MenuId::new(TOGGLE_WINDOW_ID) {
                Some(TrayRequest::ToggleWindow)
            } else if event.id() == &MenuId::new(QUIT_ID) {
                Some(TrayRequest::Quit)
            } else {
                None
            };
            if let Some(request) = request {
                send_request(request);
            }
        }));
        TrayIconEvent::set_event_handler(Some(|event: TrayIconEvent| {
            if let TrayIconEvent::Click {
                button: MouseButton::Left,
                button_state: MouseButtonState::Up,
                ..
            } = event
            {
                // Left-click always restores the window so it never gets stuck
                // re-minimizing after the taskbar was used to minimize it.
                send_request(TrayRequest::ShowWindow);
            }
        }));
    });
}

fn send_request(request: TrayRequest) {
    if let Ok(mut tx) = REQUEST_TX.lock()
        && let Some(tx) = tx.as_mut()
    {
        let _ = tx.send(request);
    }
}

fn set_request_tx(tx: Sender<TrayRequest>) {
    *REQUEST_TX.lock().unwrap_or_else(|error| error.into_inner()) = Some(tx);
}

fn clear_request_tx() {
    *REQUEST_TX.lock().unwrap_or_else(|error| error.into_inner()) = None;
}

#[cfg(not(target_os = "linux"))]
fn build_menu() -> anyhow::Result<Menu> {
    let toggle_item = MenuItem::with_id(
        MenuId::new(TOGGLE_WINDOW_ID),
        t!("tray_toggle_window"),
        true,
        None,
    );
    let quit_item = MenuItem::with_id(MenuId::new(QUIT_ID), t!("tray_quit"), true, None);
    let menu = Menu::new();
    menu.append(&toggle_item)?;
    menu.append(&PredefinedMenuItem::separator())?;
    menu.append(&quit_item)?;
    Ok(menu)
}

#[cfg(not(target_os = "linux"))]
fn load_tray_icon() -> anyhow::Result<Icon> {
    let image = image::load_from_memory(include_bytes!("../../assets/icons/jshell.png"))
        .map_err(|error| anyhow::anyhow!("failed to decode tray icon: {error}"))?
        .into_rgba8();
    let (width, height) = image.dimensions();
    Icon::from_rgba(image.into_raw(), width, height)
        .map_err(|error| anyhow::anyhow!("failed to build tray icon: {error}"))
}

#[cfg(target_os = "linux")]
fn load_linux_tray_icon() -> anyhow::Result<Vec<ksni::Icon>> {
    let image = image::load_from_memory(include_bytes!("../../assets/icons/jshell.png"))
        .map_err(|error| anyhow::anyhow!("failed to decode tray icon: {error}"))?
        .into_rgba8();
    let (width, height) = image.dimensions();
    let mut data = image.into_raw();
    // StatusNotifierItem icon pixmaps are ARGB32 in network byte order.
    for pixel in data.as_chunks_mut::<4>().0 {
        pixel.rotate_right(1);
    }
    Ok(vec![ksni::Icon {
        width: width as i32,
        height: height as i32,
        data,
    }])
}

/// Owns the platform tray icon and delivers user requests through a channel
/// that the main event pump drains on the UI thread.
pub(crate) struct TrayController {
    #[cfg(not(target_os = "linux"))]
    _icon: TrayIcon,
    #[cfg(target_os = "linux")]
    _handle: ksni::blocking::Handle<LinuxTray>,
    rx: Receiver<TrayRequest>,
}

#[cfg(not(target_os = "linux"))]
impl TrayController {
    pub(crate) fn new() -> anyhow::Result<Self> {
        install_global_handlers();
        let (tx, rx) = mpsc::channel();
        set_request_tx(tx);
        let icon = load_tray_icon()?;
        let icon = TrayIconBuilder::new()
            .with_icon(icon)
            .with_tooltip("JShell")
            .with_menu(Box::new(build_menu()?))
            .build()
            .map_err(|error| anyhow::anyhow!("failed to create system tray icon: {error}"))?;
        Ok(Self { _icon: icon, rx })
    }

    pub(crate) fn try_recv(&self) -> Option<TrayRequest> {
        self.rx.try_recv().ok()
    }
}

#[cfg(target_os = "linux")]
struct LinuxTray {
    icons: Vec<ksni::Icon>,
}

#[cfg(target_os = "linux")]
impl ksni::Tray for LinuxTray {
    fn id(&self) -> String {
        "jshell".to_string()
    }

    fn title(&self) -> String {
        "JShell".to_string()
    }

    fn icon_pixmap(&self) -> Vec<ksni::Icon> {
        self.icons.clone()
    }

    fn tool_tip(&self) -> ksni::ToolTip {
        ksni::ToolTip {
            title: "JShell".to_string(),
            ..Default::default()
        }
    }

    fn activate(&mut self, _x: i32, _y: i32) {
        if ksni::current_xdg_activation_token().is_some() {
            tracing::debug!("tray activation included an XDG activation token");
        }
        // Left-click activation always restores the main window. The old
        // libappindicator backend did not implement StatusNotifierItem.Activate,
        // so hosts such as DankMaterialShell/Quickshell treated clicks as no-ops.
        send_request(TrayRequest::ShowWindow);
    }

    fn secondary_activate(&mut self, _x: i32, _y: i32) {
        send_request(TrayRequest::ShowWindow);
    }

    fn menu(&self) -> Vec<ksni::MenuItem<Self>> {
        use ksni::menu::{MenuItem, StandardItem};
        vec![
            StandardItem {
                label: t!("tray_toggle_window").to_string(),
                activate: Box::new(|_: &mut Self| send_request(TrayRequest::ToggleWindow)),
                ..Default::default()
            }
            .into(),
            MenuItem::Separator,
            StandardItem {
                label: t!("tray_quit").to_string(),
                activate: Box::new(|_: &mut Self| send_request(TrayRequest::Quit)),
                ..Default::default()
            }
            .into(),
        ]
    }
}

#[cfg(target_os = "linux")]
impl TrayController {
    /// On Linux the tray is a StatusNotifierItem served over the session bus.
    /// Using ksni instead of libappindicator gives us a real Activate handler
    /// (left click) in addition to the DBusMenu.
    pub(crate) fn new() -> anyhow::Result<Self> {
        let (tx, rx) = mpsc::channel();
        set_request_tx(tx);
        let tray = LinuxTray {
            icons: load_linux_tray_icon()?,
        };
        let handle = tray.spawn().map_err(|error| {
            anyhow::anyhow!("failed to create StatusNotifierItem tray icon: {error}")
        })?;
        Ok(Self {
            _handle: handle,
            rx,
        })
    }

    pub(crate) fn try_recv(&self) -> Option<TrayRequest> {
        self.rx.try_recv().ok()
    }
}

impl Drop for TrayController {
    fn drop(&mut self) {
        clear_request_tx();
        #[cfg(target_os = "linux")]
        if !self._handle.is_closed() {
            self._handle.shutdown().wait();
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[cfg(target_os = "linux")]
    #[test]
    fn linux_tray_activation_requests_show_window() {
        let (tx, rx) = mpsc::channel();
        set_request_tx(tx);
        let mut tray = LinuxTray { icons: Vec::new() };
        ksni::Tray::activate(&mut tray, 0, 0);
        assert!(matches!(rx.try_recv(), Ok(TrayRequest::ShowWindow)));
        clear_request_tx();
    }
}
