use serde::Serialize;
use tauri::WebviewWindow;

/// What sits behind the transparent webview, so the interface can match it.
#[derive(Clone, Copy, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Material {
   LiquidGlass,
   Frosted,
   None,
}

pub struct WindowMaterial(pub Material);

/// Liquid Glass where AppKit has it (macOS 26 and later), the frosted sidebar
/// material before that. AppKit turns either one opaque by itself when Reduce
/// transparency is on.
pub fn apply(window: &WebviewWindow) -> Material {
   if liquid_glass::apply(window) {
      return Material::LiquidGlass;
   }

   let effects = tauri::window::EffectsBuilder::new()
      .effect(tauri::window::Effect::Sidebar)
      .state(tauri::window::EffectState::Active)
      .build();

   match window.set_effects(effects) {
      Ok(()) => Material::Frosted,
      Err(_) => Material::None,
   }
}

mod liquid_glass {
   use objc2::runtime::AnyClass;
   use objc2::{MainThreadMarker, MainThreadOnly};
   use objc2_app_kit::{
      NSAutoresizingMaskOptions, NSGlassEffectView, NSGlassEffectViewStyle, NSWindow, NSWindowOrderingMode,
   };
   use tauri::WebviewWindow;

   pub fn apply(window: &WebviewWindow) -> bool {
      let has_glass = AnyClass::get(c"NSGlassEffectView").is_some();
      let Some(main_thread) = MainThreadMarker::new() else {
         return false;
      };
      let Ok(pointer) = window.ns_window() else {
         return false;
      };

      if !has_glass || pointer.is_null() {
         return false;
      }

      // SAFETY: Tauri returns the live NSWindow behind this webview window,
      // and this runs on the main thread, where AppKit objects are used.
      let ns_window: &NSWindow = unsafe { &*pointer.cast::<NSWindow>() };
      let Some(content) = ns_window.contentView() else {
         return false;
      };

      let glass = NSGlassEffectView::initWithFrame(NSGlassEffectView::alloc(main_thread), content.bounds());
      glass.setStyle(NSGlassEffectViewStyle::Regular);
      glass.setAutoresizingMask(
         NSAutoresizingMaskOptions::ViewWidthSizable | NSAutoresizingMaskOptions::ViewHeightSizable,
      );
      content.addSubview_positioned_relativeTo(&glass, NSWindowOrderingMode::Below, None);

      true
   }
}
