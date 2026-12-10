mod audio_tap;
mod background_video;
mod caf;
mod clip_export;
mod clips;
mod commands;
pub mod controls;
mod diagnostic_bundle;
mod diagnostics;
mod discord_ipc;
mod discord_presence;
mod effect_catalog;
mod effect_packs;
mod effects_log;
pub mod game_inspect;
pub mod game_launch;
mod game_looks;
pub mod global_log;
mod instance_lock;
mod join;
mod launch;
mod launcher_assets;
mod launcher_looks;
mod loader;
pub mod log_scrub;
pub mod macho;
mod material;
mod overlay_fonts;
pub mod paths;
mod persistence;
mod presets;
mod recording_audio;
mod render_helper;
mod reshade_ini;
mod roblox;
mod roblox_activity;
mod roblox_games;
mod roblox_history;
mod roblox_overlay;
mod roblox_settings;
mod roblox_user_settings;
pub mod runtime;
mod session;
mod session_journal;
mod shaders;
mod tray;
mod update_handoff;
mod youtube_background;

use tauri::{Emitter, Manager, RunEvent, WindowEvent};

use material::{Material, WindowMaterial};
use session::SessionStore;

pub fn run() {
   let app = tauri::Builder::default()
      .plugin(tauri_plugin_dialog::init())
      .manage(SessionStore::default())
      .manage(render_helper::RenderHelper::default())
      .manage(clip_export::ClipExports::default())
      .setup(|app| {
         if let Ok(paths) = paths::Paths::resolve(app.handle()) {
            match instance_lock::claim(&paths.instance_lock) {
               Ok(instance_lock::Claim::Held(lock)) => {
                  app.manage(lock);
               }
               Ok(instance_lock::Claim::Taken) => {
                  eprintln!("PrismShade is already running; this copy closes, since two launchers would interleave their file moves");
                  std::process::exit(0);
               }
               Err(error) => eprintln!("the launcher's instance lock could not be taken: {error}"),
            }
         }

         // Reading who is at this Mac starts a process or two, so it is done before a Play needs it.
         std::thread::spawn(|| {
            let _ = log_scrub::Identity::of_this_mac();
         });

         // The overlay's typeface is pulled, not bundled, so the first launch after an install fetches it.
         if let Ok(paths) = paths::Paths::resolve(app.handle()) {
            overlay_fonts::pull_in_background(paths.overlay_fonts, paths.global_log);
         }

         tray::create(app.handle())?;

         let material = app
            .get_webview_window(tray::MAIN_WINDOW)
            .map(|window| material::apply(&window))
            .unwrap_or(Material::None);

         app.manage(WindowMaterial(material));
         commands::restore_roblox_if_idle(app.handle());
         commands::adopt_shaders_folder_if_idle(app.handle());
         persistence::stage_if_wanted(app.handle());

         if let Ok(paths) = paths::Paths::resolve(app.handle()) {
            let handle = app.handle().clone();

            recording_audio::watch(paths.recordings, paths.global_log, move || {
               let _ = handle.emit(clips::CLIPS_CHANGED_EVENT, ());
            });
         }

         Ok(())
      })
      .on_window_event(|window, event| {
         let WindowEvent::CloseRequested { api, .. } = event else {
            return;
         };

         // While a Play attempt or a launched Roblox is active, closing the
         // window keeps the launcher in the menu bar instead of quitting.
         let app = window.app_handle();
         let is_active = app.state::<SessionStore>().get().is_active();

         if is_active {
            api.prevent_close();
            tray::hide_to_menu_bar(app);
         }
      })
      .invoke_handler(tauri::generate_handler![
         commands::get_overview,
         commands::get_game_looks,
         commands::set_game_look,
         commands::play,
         commands::dismiss_failure,
         commands::set_aside_roblox_changes,
         commands::quit_roblox,
         commands::restart_roblox,
         commands::set_persistent_mode,
         commands::show_roblox,
         commands::get_recent_games,
         commands::open_link,
         commands::list_presets,
         commands::use_preset,
         commands::add_preset,
         commands::get_diagnostics,
         commands::copy_text,
         commands::quit_launcher,
         commands::window_material,
         commands::is_intel_mac,
         commands::get_roblox_customization,
         commands::set_roblox_cursor,
         commands::set_roblox_font,
         commands::read_roblox_font,
         commands::set_game_flags,
         commands::add_roblox_mod,
         commands::set_roblox_mod_enabled,
         commands::remove_roblox_mod,
         commands::import_launcher_asset,
         commands::read_launcher_asset,
         commands::import_background_video,
         commands::background_video,
         commands::look_up_youtube_video,
         commands::set_youtube_background,
         commands::youtube_player_problem,
         commands::save_diagnostic_bundle,
         commands::clean_text,
         commands::clear_launcher_asset,
         commands::export_look,
         commands::open_look,
         commands::list_effect_packs,
         commands::list_effect_catalog,
         commands::install_catalog_pack,
         commands::open_effect_source,
         commands::import_effects_from_link,
         commands::import_effects_from_files,
         commands::remove_effect_pack,
         commands::list_clips,
         commands::name_clip_games,
         commands::clip_poster,
         commands::open_clip_preview,
         commands::clip_preview_frame,
         commands::set_clip_look,
         commands::use_saved_clip_look,
         commands::clip_look_settings,
         commands::clip_look_catalog,
         commands::add_clip_effect,
         commands::start_empty_clip_look,
         commands::set_clip_technique,
         commands::change_clip_setting,
         commands::save_clip_look,
         commands::forget_clip_look,
         commands::save_clip_look_as_preset,
         commands::start_clip_export,
         commands::cancel_clip_export,
         commands::clip_export_status,
         commands::show_export,
         commands::close_clip_preview,
         commands::reveal_clip,
         commands::trash_clip,
      ])
      .build(tauri::generate_context!())
      .expect("PrismShade could not start");

   app.run(|app, event| match event {
      RunEvent::Reopen { .. } => tray::show_main_window(app),
      RunEvent::Exit => {
         recording_audio::shutdown();
         app.state::<clip_export::ClipExports>().shutdown();
      }
      _ => {}
   });
}
