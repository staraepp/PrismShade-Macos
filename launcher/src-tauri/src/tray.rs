use tauri::image::Image;
use tauri::menu::{Menu, MenuItem, PredefinedMenuItem};
use tauri::tray::TrayIconBuilder;
use tauri::{ActivationPolicy, AppHandle, Manager, Wry};

use crate::session::Session;

const TRAY_ID: &str = "prismshade";
pub const MAIN_WINDOW: &str = "main";

struct TrayStatus(MenuItem<Wry>);

/// The menu bar item exists from start-up but is only visible while the
/// window is hidden after Play.
pub fn create(app: &AppHandle) -> tauri::Result<()> {
   let status = MenuItem::with_id(app, "status", status_text(&Session::Idle), false, None::<&str>)?;
   let show = MenuItem::with_id(app, "show", "Show PrismShade", true, None::<&str>)?;
   let quit = MenuItem::with_id(app, "quit", "Quit PrismShade", true, None::<&str>)?;
   let separator = PredefinedMenuItem::separator(app)?;
   let menu = Menu::with_items(app, &[&status, &separator, &show, &quit])?;
   let icon = Image::from_bytes(include_bytes!("../icons/tray-template.png"))?;

   let tray = TrayIconBuilder::with_id(TRAY_ID)
      .icon(icon)
      .icon_as_template(true)
      .tooltip("PrismShade")
      .menu(&menu)
      .show_menu_on_left_click(true)
      .on_menu_event(|app, event| match event.id().as_ref() {
         "show" => show_main_window(app),
         "quit" => app.exit(0),
         _ => {}
      })
      .build(app)?;

   tray.set_visible(false)?;
   app.manage(TrayStatus(status));

   Ok(())
}

pub fn show_session(app: &AppHandle, session: &Session) {
   if let Some(status) = app.try_state::<TrayStatus>() {
      let _ = status.0.set_text(status_text(session));
   }
}

/// Hides the window and the Dock icon; the menu bar item brings them back.
pub fn hide_to_menu_bar(app: &AppHandle) {
   if let Some(tray) = app.tray_by_id(TRAY_ID) {
      let _ = tray.set_visible(true);
   }

   if let Some(window) = app.get_webview_window(MAIN_WINDOW) {
      let _ = window.hide();
   }

   let _ = app.set_activation_policy(ActivationPolicy::Accessory);
}

pub fn show_main_window(app: &AppHandle) {
   let _ = app.set_activation_policy(ActivationPolicy::Regular);

   if let Some(window) = app.get_webview_window(MAIN_WINDOW) {
      let _ = window.unminimize();
      let _ = window.show();
      let _ = window.set_focus();
   }

   if let Some(tray) = app.tray_by_id(TRAY_ID) {
      let _ = tray.set_visible(false);
   }
}

fn status_text(session: &Session) -> &'static str {
   match session {
      Session::Idle => "Roblox is not running",
      Session::Checking => "Checking Roblox...",
      Session::Preparing => "Preparing Roblox...",
      Session::Launching | Session::WaitingForRuntime { .. } => "Starting Roblox...",
      Session::UpdatingRoblox => "Roblox is updating...",
      Session::Running { hooked: true, .. } => "Roblox is running with PrismShade",
      Session::Running { hooked: false, .. } => "Starting PrismShade...",
      Session::Failed { .. } => "PrismShade needs attention",
   }
}
