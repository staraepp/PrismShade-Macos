use std::fs;
use std::io::Write;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use tauri::{AppHandle, Emitter, Manager, WebviewWindow};

use crate::background_video::{self, VideoFile};
use crate::clips::{self, ClipLibrary};
use crate::diagnostic_bundle;
use crate::diagnostics::{self, Diagnostics};
use crate::discord_presence;
use crate::effect_catalog;
use crate::effect_packs::{self, Imported, ImportedPack};
use crate::game_looks::{self, GameLooks};
use crate::global_log::GlobalLog;
use crate::join::Join;
use crate::launch::{self, PlayRequest};
use crate::launcher_assets::{self, AssetKind};
use crate::launcher_looks::{self, OpenedLook};
use crate::loader::Loader;
use crate::log_scrub::Identity;
use crate::macho;
use crate::material::{Material, WindowMaterial};
use crate::paths::Paths;
use crate::presets::{self, PresetList};
use crate::clip_export::{self, ClipExports, ExportChoice, ExportUpdate, EXPORT_EVENT};
use crate::render_helper::{CatalogEffect, LookEffect, PreviewFrame, RenderHelper, Timeline};
use crate::roblox::{self, RobloxInstall};
use crate::roblox_history::{self, RecentGames};
use crate::roblox_overlay;
use crate::roblox_settings::{self, GameFlags, ModSummary};
use crate::runtime::{self, RuntimeInfo};
use crate::persistence::{self, Persistence};
use crate::session::{self, Failure, Session, SessionStore};
use crate::shaders;
use crate::youtube_background::{self, PlayerState, YoutubeVideo};

const ROBLOX_DOWNLOAD_URL: &str = "https://www.roblox.com/download";
const APP_MANAGEMENT_SETTINGS_URL: &str =
   "x-apple.systempreferences:com.apple.preference.security?Privacy_AppBundles";
const RESHADE_WEBSITE_URL: &str = "https://reshade.me";

/// The PrismShade community, named in the launcher's attribution line.
const DISCORD_INVITE_URL: &str = "https://discord.gg/prismshade";

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Overview {
   launcher_version: String,
   roblox: Option<RobloxInstall>,
   searched: Vec<String>,
   roblox_running: bool,
   preparation: Option<Preparation>,
   runtime: RuntimeInfo,
   runtime_fits_roblox: bool,
   loader: Option<String>,
   global_log: PathBuf,
   session: Session,
   discord_available: bool,
   persistence: Persistence,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Preparation {
   prepared: bool,
   detail: String,
}

/// The Roblox pages' saved choices. They reach Roblox at the next Play.
#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RobloxCustomization {
   cursor: Option<String>,
   font: Option<String>,
   flags: GameFlags,
   mods: Vec<ModSummary>,
   in_use: bool,
}

#[derive(Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Link {
   RobloxDownload,
   AppManagementSettings,
   GlobalLog,
   SessionLog,
   SessionLogs,
   PresetsFolder,
   ShadersFolder,
   ReshadeWebsite,
   DiscordInvite,
   ModsFolder,
   RecordingsFolder,
}

/// The newest session log in a folder, which is the last Roblox session. Names begin with their time.
fn newest_session_log(folder: &Path) -> Option<PathBuf> {
   let mut names: Vec<String> = fs::read_dir(folder)
      .ok()?
      .filter_map(|entry| entry.ok())
      .filter_map(|entry| entry.file_name().into_string().ok())
      .filter(|name| name.ends_with(".log"))
      .collect();

   names.sort();

   names.pop().map(|name| folder.join(name))
}

/// Everything the Play page shows. Reads only; nothing is prepared here.
#[tauri::command]
pub async fn get_overview(app: AppHandle) -> Result<Overview, String> {
   tauri::async_runtime::spawn_blocking(move || {
      restore_roblox_if_idle(&app);
      collect_overview(&app)
   })
   .await
   .map_err(|error| error.to_string())?
}

// How long a restart waits for the quit Roblox's session to end.
const RESTART_SETTLE: Duration = Duration::from_secs(5);

/// Without `join` Roblox opens its home page.
#[tauri::command]
pub fn play(app: AppHandle, hide_after_launch: bool, show_on_discord: bool, join: Option<Join>) -> Result<(), String> {
   launch::start(
      app,
      PlayRequest {
         hide_after_launch,
         show_on_discord,
         join,
      },
   )
}

/// Turns persistent mode on or off (ADR 0058): whether a Roblox opened any other way loads
/// PrismShade. Changes Roblox's own files, so it refuses while Roblox is open.
#[tauri::command]
pub async fn set_persistent_mode(app: AppHandle, enabled: bool) -> Result<Persistence, Failure> {
   tauri::async_runtime::spawn_blocking(move || persistence::change(&app, enabled))
      .await
      .map_err(|error| Failure::PersistenceFailed {
         output: error.to_string(),
      })?
}

/// Quits Roblox and opens it again with PrismShade.
#[tauri::command]
pub async fn restart_roblox(app: AppHandle, hide_after_launch: bool, show_on_discord: bool) -> Result<(), String> {
   blocking(move || {
      roblox::quit_running()?;

      // The launched Roblox's session ends on its own thread once it exits.
      let deadline = Instant::now() + RESTART_SETTLE;

      while app.state::<SessionStore>().get().is_active() && Instant::now() < deadline {
         thread::sleep(Duration::from_millis(100));
      }

      launch::start(
         app,
         PlayRequest {
            hide_after_launch,
            show_on_discord,
            join: None,
         },
      )
   })
   .await
}

#[tauri::command]
pub fn show_roblox() -> Result<(), String> {
   if roblox::bring_to_front() {
      Ok(())
   } else {
      Err("Roblox isn't open.".to_string())
   }
}

/// Games played on this Mac, newest first, and who played them.
#[tauri::command]
pub async fn get_recent_games(app: AppHandle) -> Result<RecentGames, String> {
   blocking(move || {
      let paths = Paths::resolve(&app)?;

      Ok(roblox_history::recent(&paths.roblox_logs, &paths.game_history))
   })
   .await
}

#[tauri::command]
pub fn dismiss_failure(app: AppHandle) {
   session::set_if(
      &app,
      |session| matches!(session, Session::Failed { .. }),
      Session::Idle,
   );
}

/// Moves the last Play's Roblox changes out of the way when they can't be put
/// back, keeping their record and Roblox's original files, so Play works again.
#[tauri::command]
pub async fn set_aside_roblox_changes(app: AppHandle) -> Result<(), String> {
   blocking(move || {
      let folder = roblox_folder(&app)?;
      let mut outcome = Err("PrismShade is starting or running Roblox. Quit Roblox first.".to_string());

      app.state::<SessionStore>().while_inactive(|| {
         outcome = if roblox::is_running() {
            Err("Roblox is open. Quit it first.".to_string())
         } else {
            roblox_overlay::set_aside(&folder).map(|_| ())
         };
      });

      outcome
   })
   .await
}

#[tauri::command]
pub async fn quit_roblox() -> Result<(), String> {
   tauri::async_runtime::spawn_blocking(roblox::quit_running)
      .await
      .map_err(|error| error.to_string())?
}

#[tauri::command]
pub fn open_link(app: AppHandle, link: Link) -> Result<(), String> {
   let mut command = Command::new("/usr/bin/open");

   match link {
      Link::RobloxDownload => command.arg(ROBLOX_DOWNLOAD_URL),
      Link::AppManagementSettings => command.arg(APP_MANAGEMENT_SETTINGS_URL),
      Link::ReshadeWebsite => command.arg(RESHADE_WEBSITE_URL),
      Link::DiscordInvite => command.arg(DISCORD_INVITE_URL),
      Link::GlobalLog => {
         let log = Paths::resolve(&app)?.global_log;

         if log.is_file() {
            command.arg("-R").arg(log)
         } else {
            command.arg(log.parent().unwrap_or(&log))
         }
      }
      Link::SessionLog => {
         let folder = Paths::resolve(&app)?.session_journals;
         let newest = newest_session_log(&folder).ok_or_else(|| {
            "There's no session log yet. The runtime writes one each time Roblox starts with PrismShade.".to_string()
         })?;

         // A text editor, since the log sits in a folder Finder hides.
         command.arg("-t").arg(newest)
      }
      Link::SessionLogs => {
         let folder = Paths::resolve(&app)?.session_journals;

         if !folder.is_dir() {
            return Err("There are no session logs yet. The runtime writes one each time Roblox starts with PrismShade.".to_string());
         }

         command.arg(folder)
      }
      Link::PresetsFolder => {
         let paths = Paths::resolve(&app)?;
         let folder = presets::list(&paths.reshade).folder;

         if !folder.is_dir() {
            return Err("The presets folder appears after PrismShade runs in Roblox once.".to_string());
         }

         command.arg(folder)
      }
      Link::ShadersFolder => {
         let folder = Paths::resolve(&app)?.shaders;

         fs::create_dir_all(&folder).map_err(|error| format!("{}: {error}", folder.display()))?;
         command.arg(folder)
      }
      Link::ModsFolder => {
         let folder = roblox_settings::mods_folder(&Paths::resolve(&app)?.roblox_mods);

         fs::create_dir_all(&folder).map_err(|error| format!("{}: {error}", folder.display()))?;
         command.arg(folder)
      }
      Link::RecordingsFolder => {
         let folder = Paths::resolve(&app)?.recordings;

         fs::create_dir_all(&folder).map_err(|error| format!("{}: {error}", folder.display()))?;
         command.arg(folder)
      }
   };

   command
      .status()
      .map_err(|error| error.to_string())
      .and_then(|status| {
         status
            .success()
            .then_some(())
            .ok_or_else(|| format!("open exited with {status}"))
      })
}

#[tauri::command]
pub async fn list_presets(app: AppHandle) -> Result<PresetList, String> {
   tauri::async_runtime::spawn_blocking(move || Ok(presets::list(&Paths::resolve(&app)?.reshade)))
      .await
      .map_err(|error| error.to_string())?
}

/// The runtime keeps its settings in memory while Roblox runs and writes them
/// back, so presets change here only while Roblox is closed.
#[tauri::command]
pub async fn use_preset(app: AppHandle, path: PathBuf) -> Result<(), String> {
   tauri::async_runtime::spawn_blocking(move || {
      if roblox::is_running() {
         return Err("Roblox is open. Switch presets from the overlay, or quit Roblox first.".to_string());
      }

      presets::set_active(&Paths::resolve(&app)?.reshade, &path)
   })
   .await
   .map_err(|error| error.to_string())?
}

/// The preset chosen for each game (ADR 0065).
#[tauri::command]
pub async fn get_game_looks(app: AppHandle) -> Result<GameLooks, String> {
   blocking(move || Ok(game_looks::load(&Paths::resolve(&app)?.game_looks))).await
}

/// Chooses a preset for a game, or forgets the game's look when `preset` is null. The next Play
/// follows the change; one already running keeps the looks it started with.
#[tauri::command]
pub async fn set_game_look(
   app: AppHandle,
   universe_id: Option<u64>,
   place_id: u64,
   preset: Option<PathBuf>,
) -> Result<GameLooks, String> {
   blocking(move || {
      let paths = Paths::resolve(&app)?;
      let mut looks = game_looks::load(&paths.game_looks);

      looks.set(universe_id, place_id, preset);
      game_looks::save(&paths.game_looks, &looks)?;

      Ok(looks)
   })
   .await
}

/// The overlay lists the folder's presets each time it shows them, so a
/// preset added while Roblox is open appears there too.
#[tauri::command]
pub async fn add_preset(app: AppHandle, path: PathBuf) -> Result<PathBuf, String> {
   tauri::async_runtime::spawn_blocking(move || presets::add(&Paths::resolve(&app)?.reshade, &path))
      .await
      .map_err(|error| error.to_string())?
}

/// Imported effect packs, which the runtime finds the next time it reloads
/// its effects.
#[tauri::command]
pub async fn list_effect_packs(app: AppHandle) -> Result<Vec<ImportedPack>, String> {
   tauri::async_runtime::spawn_blocking(move || Ok(effect_packs::list(&Paths::resolve(&app)?.shaders)))
      .await
      .map_err(|error| error.to_string())?
}

/// The packs PrismShade can get from their authors, and what the Shaders folder
/// holds of each.
#[tauri::command]
pub async fn list_effect_catalog(app: AppHandle) -> Result<Vec<effect_catalog::CatalogEntry>, String> {
   tauri::async_runtime::spawn_blocking(move || Ok(effect_catalog::list(&Paths::resolve(&app)?.shaders)))
      .await
      .map_err(|error| error.to_string())?
}

/// Gets a catalog pack from its author's GitHub, or puts it back as released.
#[tauri::command]
pub async fn install_catalog_pack(app: AppHandle, id: String) -> Result<Imported, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let paths = Paths::resolve(&app)?;

      effect_catalog::install(&paths.effect_folders(), &id)
   })
   .await
   .map_err(|error| error.to_string())?
}

/// Opens a catalog pack's page in the browser.
#[tauri::command]
pub fn open_effect_source(id: String) -> Result<(), String> {
   let url = effect_catalog::source_url(&id)?;

   Command::new("/usr/bin/open")
      .arg(url)
      .status()
      .map_err(|error| error.to_string())
      .and_then(|status| {
         status
            .success()
            .then_some(())
            .ok_or_else(|| format!("open exited with {status}"))
      })
}

#[tauri::command]
pub async fn import_effects_from_link(app: AppHandle, link: String) -> Result<Imported, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let paths = Paths::resolve(&app)?;

      effect_packs::import_link(&paths.effect_folders(), &link)
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
pub async fn import_effects_from_files(app: AppHandle, paths: Vec<PathBuf>) -> Result<Imported, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let launcher_paths = Paths::resolve(&app)?;

      effect_packs::import_paths(&launcher_paths.effect_folders(), &paths)
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
pub async fn remove_effect_pack(app: AppHandle, folder: String) -> Result<(), String> {
   tauri::async_runtime::spawn_blocking(move || {
      let paths = Paths::resolve(&app)?;

      effect_packs::remove(&paths.effect_folders(), &folder)
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
pub async fn get_diagnostics(app: AppHandle) -> Result<Diagnostics, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let paths = Paths::resolve(&app)?;

      Ok(diagnostics::collect(&paths.global_log, &paths.session_journals))
   })
   .await
   .map_err(|error| error.to_string())?
}

/// Zips the evidence for the devs (the session log, the global log, crash and panic reports, the
/// report text) to the file the person chose in the Save panel. Nothing that identifies the person
/// is copied.
#[tauri::command]
pub async fn save_diagnostic_bundle(app: AppHandle, destination: String, report: String) -> Result<(), String> {
   blocking(move || {
      let paths = Paths::resolve(&app)?;
      let mut report_folders = vec![
         PathBuf::from("/Library/Logs/DiagnosticReports"),
         PathBuf::from("/Library/Logs/DiagnosticReports/Retired"),
      ];

      if let Some(home) = &paths.home {
         report_folders.insert(0, home.join("Library/Logs/DiagnosticReports"));
      }

      let identity = Identity::of_this_mac();
      let sources = diagnostic_bundle::Sources {
         identity,
         session_journals: &paths.session_journals,
         global_log: &paths.global_log,
         roblox_logs: &paths.roblox_logs,
         report_folders: &report_folders,
      };

      diagnostic_bundle::create(&sources, &report, Path::new(&destination))
   })
   .await
}

/// The text with what identifies the person at this Mac taken out (ADR 0059), for a report that is
/// copied to be sent.
#[tauri::command]
pub async fn clean_text(text: String) -> Result<String, String> {
   blocking(move || Ok(crate::log_scrub::scrub_for_this_mac(&text))).await
}

#[tauri::command]
pub fn copy_text(text: String) -> Result<(), String> {
   let mut child = Command::new("/usr/bin/pbcopy")
      .stdin(Stdio::piped())
      .spawn()
      .map_err(|error| error.to_string())?;

   if let Some(mut stdin) = child.stdin.take() {
      stdin
         .write_all(text.as_bytes())
         .map_err(|error| error.to_string())?;
   }

   let status = child.wait().map_err(|error| error.to_string())?;

   status
      .success()
      .then_some(())
      .ok_or_else(|| format!("pbcopy exited with {status}"))
}

#[tauri::command]
pub fn quit_launcher(app: AppHandle) {
   app.exit(0);
}

#[tauri::command]
pub fn window_material(app: AppHandle) -> Material {
   app.try_state::<WindowMaterial>()
      .map(|material| material.0)
      .unwrap_or(Material::None)
}

/// Whether this Mac has an Intel processor. Their integrated GPUs share the chip with the CPU, so the
/// interface draws its shader background smaller and slower there (ADR 0056). The processor name is read
/// at run time, so the Intel slice of the universal app and an Intel Mac running the Apple slice agree.
#[tauri::command]
pub fn is_intel_mac() -> bool {
   Command::new("/usr/sbin/sysctl")
      .args(["-n", "machdep.cpu.brand_string"])
      .output()
      .map(|output| brand_is_intel(&String::from_utf8_lossy(&output.stdout)))
      .unwrap_or(false)
}

fn brand_is_intel(brand: &str) -> bool {
   brand.contains("Intel")
}

/// Puts Roblox back when a previous Play's changes (mods, a game look) are still in place and no
/// Roblox is running, for example after the launcher quit while Roblox ran.
pub fn restore_roblox_if_idle(app: &AppHandle) {
   let Ok(paths) = Paths::resolve(app) else {
      return;
   };

   let mods_applied = roblox_overlay::has_applied(&paths.roblox_mods);
   let look_left_on = paths.game_look_return.exists();

   if !mods_applied && !look_left_on {
      return;
   }

   app.state::<SessionStore>().while_inactive(|| {
      if roblox::is_running() {
         return;
      }

      if mods_applied {
         let _ = roblox_overlay::revert(&paths.roblox_mods);
      }

      if look_left_on {
         game_looks::restore_after_lost_session(&paths.reshade, &paths.game_look_return);
      }
   });
}

/// The runtime rewrites ReShade.ini while Roblox runs, so the file is only
/// touched while no Play is active and Roblox is closed. Packs the Shaders
/// folder lost are pulled again then too, off the caller's thread; Play pulls
/// any still missing before it starts Roblox.
pub fn adopt_shaders_folder_if_idle(app: &AppHandle) {
   let Ok(paths) = Paths::resolve(app) else {
      return;
   };
   let mut idle = false;

   app.state::<SessionStore>().while_inactive(|| {
      if !roblox::is_running() {
         let _ = shaders::adopt(&paths.reshade, &paths.shaders);
         idle = true;
      }
   });

   if !idle {
      return;
   }

   std::thread::spawn(move || {
      let repairs = effect_packs::repair(&paths.effect_folders());

      if repairs.is_empty() {
         return;
      }

      if let Ok(mut log) = GlobalLog::open(&paths.global_log) {
         log.section("Shaders");
         log.text(&effect_packs::repair_summary(&repairs));
      }
   });
}

/// The recordings, newest first. Posters of clips no longer there are removed.
#[tauri::command]
pub async fn list_clips(app: AppHandle) -> Result<ClipLibrary, String> {
   blocking(move || {
      let paths = Paths::resolve(&app)?;
      let library = clips::list(&paths.recordings, &paths.roblox_logs, &paths.renderer);

      clips::prune_posters(&paths.posters, &library);
      Ok(library)
   })
   .await
}

/// Asks Roblox's web APIs for the names of games clips were recorded in and
/// keeps them with the clips.
#[tauri::command]
pub async fn name_clip_games(app: AppHandle) -> Result<(), String> {
   blocking(move || {
      clips::name_games(&Paths::resolve(&app)?.recordings);
      Ok(())
   })
   .await
}

#[tauri::command]
pub async fn clip_poster(app: AppHandle, id: String) -> Result<String, String> {
   blocking(move || {
      let paths = Paths::resolve(&app)?;

      clips::poster(&paths.recordings, &id, &paths.posters, &paths.renderer)
   })
   .await
}

/// Opens clip `id` in the editor's preview.
#[tauri::command]
pub async fn open_clip_preview(app: AppHandle, id: String) -> Result<Timeline, String> {
   blocking(move || {
      let paths = Paths::resolve(&app)?;
      let clip = clips::clip_path(&paths.recordings, &id)?;

      app.state::<RenderHelper>().open(&paths.renderer, &clip)
   })
   .await
}

/// Frame `index` of the clip in the preview, at most `height` rows; through the
/// look with `look`, and with the frame as recorded too with `before`.
#[tauri::command]
pub async fn clip_preview_frame(
   app: AppHandle,
   index: u32,
   height: u32,
   look: bool,
   before: bool,
) -> Result<PreviewFrame, String> {
   blocking(move || app.state::<RenderHelper>().frame(index, height, look, before)).await
}

/// Puts the preview's frames through the preset at `preset`, or none.
#[tauri::command]
pub async fn set_clip_look(app: AppHandle, preset: Option<PathBuf>) -> Result<(), String> {
   blocking(move || app.state::<RenderHelper>().set_look(preset.as_deref())).await
}

/// Puts the preview's frames through the look the clip keeps.
#[tauri::command]
pub async fn use_saved_clip_look(app: AppHandle) -> Result<(), String> {
   blocking(move || app.state::<RenderHelper>().use_saved_look()).await
}

/// Gives the open clip an empty look of its own and puts the frames through it.
#[tauri::command]
pub async fn start_empty_clip_look(app: AppHandle) -> Result<(), String> {
   blocking(move || app.state::<RenderHelper>().start_empty_look()).await
}

/// The techniques the preview's look uses and their effects' settings.
#[tauri::command]
pub async fn clip_look_settings(app: AppHandle) -> Result<Vec<LookEffect>, String> {
   blocking(move || app.state::<RenderHelper>().settings()).await
}

/// Every installed effect, for the editor's "Add an effect" picker.
#[tauri::command]
pub async fn clip_look_catalog(app: AppHandle) -> Result<Vec<CatalogEffect>, String> {
   blocking(move || app.state::<RenderHelper>().catalog()).await
}

/// Turns on installed effect `effect` in the preview's look, loading it first if needed.
#[tauri::command]
pub async fn add_clip_effect(app: AppHandle, effect: u64) -> Result<(), String> {
   blocking(move || app.state::<RenderHelper>().add_effect(effect)).await
}

#[tauri::command]
pub async fn set_clip_technique(app: AppHandle, technique: u64, enabled: bool) -> Result<(), String> {
   blocking(move || app.state::<RenderHelper>().set_technique(technique, enabled)).await
}

/// Sets a setting of the look's `effect`, or resets it without `value`; without
/// `variable`, the whole effect.
#[tauri::command]
pub async fn change_clip_setting(
   app: AppHandle,
   effect: u64,
   variable: Option<u64>,
   value: Option<Vec<f64>>,
) -> Result<(), String> {
   blocking(move || app.state::<RenderHelper>().change_setting(effect, variable, value)).await
}

/// Keeps the look, with its changes, in the open clip.
#[tauri::command]
pub async fn save_clip_look(app: AppHandle) -> Result<(), String> {
   blocking(move || app.state::<RenderHelper>().save_in_clip()).await
}

/// Removes the look the open clip keeps.
#[tauri::command]
pub async fn forget_clip_look(app: AppHandle) -> Result<(), String> {
   blocking(move || app.state::<RenderHelper>().forget_saved_look()).await
}

/// Writes the look, with its changes, as a new preset called `name` beside
/// the active one, and returns its path.
#[tauri::command]
pub async fn save_clip_look_as_preset(app: AppHandle, name: String) -> Result<PathBuf, String> {
   blocking(move || {
      let destination = presets::new_preset_path(&Paths::resolve(&app)?.reshade, &name)?;
      app.state::<RenderHelper>().save_as(&destination)?;

      Ok(destination)
   })
   .await
}

/// Closes the preview `session` opened, unless a newer opening replaced it.
#[tauri::command]
pub async fn close_clip_preview(app: AppHandle, session: u64) -> Result<(), String> {
   blocking(move || {
      app.state::<RenderHelper>().close(session);
      Ok(())
   })
   .await
}

/// Exports the open clip through the look its frames go through, as chosen;
/// each step of the export reaches the window as an `EXPORT_EVENT`.
#[tauri::command]
pub async fn start_clip_export(app: AppHandle, choice: ExportChoice) -> Result<ExportUpdate, String> {
   blocking(move || {
      let paths = Paths::resolve(&app)?;
      let (clip, look) = app.state::<RenderHelper>().clip_and_look()?;
      let window = app.clone();

      app.state::<ClipExports>().start(&paths.renderer, &clip, look.as_deref(), &paths.exports, &choice, move |update| {
         let _ = window.emit(EXPORT_EVENT, update);
      })
   })
   .await
}

#[tauri::command]
pub fn cancel_clip_export(app: AppHandle, id: u64) {
   app.state::<ClipExports>().cancel(id);
}

/// The newest export's last update, running or ended.
#[tauri::command]
pub fn clip_export_status(app: AppHandle) -> Option<ExportUpdate> {
   app.state::<ClipExports>().latest()
}

/// Shows an export in the Finder with `reveal`, or opens it.
#[tauri::command]
pub async fn show_export(app: AppHandle, video: PathBuf, reveal: bool) -> Result<(), String> {
   blocking(move || clip_export::show(&Paths::resolve(&app)?.exports, &video, reveal)).await
}

#[tauri::command]
pub async fn reveal_clip(app: AppHandle, id: String) -> Result<(), String> {
   blocking(move || clips::reveal(&Paths::resolve(&app)?.recordings, &id)).await
}

#[tauri::command]
pub async fn trash_clip(app: AppHandle, id: String) -> Result<(), String> {
   blocking(move || clips::trash(&Paths::resolve(&app)?.recordings, &id)).await
}

fn roblox_folder(app: &AppHandle) -> Result<PathBuf, String> {
   Ok(Paths::resolve(app)?.roblox_mods)
}

async fn blocking<T: Send + 'static>(
   work: impl FnOnce() -> Result<T, String> + Send + 'static,
) -> Result<T, String> {
   tauri::async_runtime::spawn_blocking(work)
      .await
      .map_err(|error| error.to_string())?
}

#[tauri::command]
pub async fn get_roblox_customization(app: AppHandle) -> Result<RobloxCustomization, String> {
   blocking(move || {
      let folder = roblox_folder(&app)?;
      let settings = roblox_settings::load(&folder);

      Ok(RobloxCustomization {
         mods: roblox_settings::summaries(&folder, &settings),
         in_use: roblox_overlay::has_applied(&folder),
         cursor: settings.cursor,
         font: settings.font,
         flags: settings.flags,
      })
   })
   .await
}

#[tauri::command]
pub async fn set_roblox_cursor(app: AppHandle, cursor: Option<String>) -> Result<(), String> {
   blocking(move || roblox_settings::set_cursor(&roblox_folder(&app)?, cursor)).await
}

#[tauri::command]
pub async fn set_roblox_font(app: AppHandle, path: Option<PathBuf>) -> Result<(), String> {
   blocking(move || roblox_settings::set_font(&roblox_folder(&app)?, path.as_deref())).await
}

/// The chosen Roblox font as a data URL, so the Font page can preview it.
#[tauri::command]
pub async fn read_roblox_font(app: AppHandle) -> Result<Option<String>, String> {
   blocking(move || {
      let folder = roblox_folder(&app)?;
      let settings = roblox_settings::load(&folder);

      Ok(roblox_settings::font_path(&folder, &settings)
         .and_then(|path| launcher_assets::file_as_data_url(&path)))
   })
   .await
}

#[tauri::command]
pub async fn set_game_flags(app: AppHandle, flags: GameFlags) -> Result<(), String> {
   blocking(move || roblox_settings::set_flags(&roblox_folder(&app)?, flags)).await
}

#[tauri::command]
pub async fn add_roblox_mod(app: AppHandle, path: PathBuf) -> Result<(), String> {
   blocking(move || roblox_settings::add_mod(&roblox_folder(&app)?, &path)).await
}

#[tauri::command]
pub async fn set_roblox_mod_enabled(app: AppHandle, id: String, enabled: bool) -> Result<(), String> {
   blocking(move || roblox_settings::set_mod_enabled(&roblox_folder(&app)?, &id, enabled)).await
}

#[tauri::command]
pub async fn remove_roblox_mod(app: AppHandle, id: String) -> Result<(), String> {
   blocking(move || roblox_settings::remove_mod(&roblox_folder(&app)?, &id)).await
}

#[tauri::command]
pub async fn import_launcher_asset(app: AppHandle, kind: AssetKind, path: PathBuf) -> Result<String, String> {
   blocking(move || launcher_assets::import(&Paths::resolve(&app)?.launcher_assets, kind, &path)).await
}

#[tauri::command]
pub async fn read_launcher_asset(app: AppHandle, kind: AssetKind) -> Result<Option<String>, String> {
   blocking(move || {
      Ok(launcher_assets::read(
         &Paths::resolve(&app)?.launcher_assets,
         kind,
      ))
   })
   .await
}

// The asset protocol may read the background video and nothing else.
fn allow_video(app: &AppHandle, video: &VideoFile) -> Result<(), String> {
   app.asset_protocol_scope()
      .allow_file(&video.path)
      .map_err(|error| error.to_string())
}

#[tauri::command]
pub async fn import_background_video(app: AppHandle, path: PathBuf) -> Result<VideoFile, String> {
   let folder = Paths::resolve(&app)?.launcher_assets;
   let video = blocking(move || background_video::import(&folder, &path)).await?;

   allow_video(&app, &video)?;

   Ok(video)
}

#[tauri::command]
pub async fn background_video(app: AppHandle) -> Result<Option<VideoFile>, String> {
   let folder = Paths::resolve(&app)?.launcher_assets;
   let video = blocking(move || Ok(background_video::stored(&folder))).await?;

   if let Some(video) = &video {
      allow_video(&app, video)?;
   }

   Ok(video)
}

#[tauri::command]
pub async fn look_up_youtube_video(link: String) -> Result<YoutubeVideo, String> {
   blocking(move || youtube_background::look_up(&link)).await
}

#[tauri::command]
pub async fn set_youtube_background(window: WebviewWindow, state: Option<PlayerState>) -> Result<(), String> {
   youtube_background::set_player(&window, state)
}

#[tauri::command]
pub async fn youtube_player_problem(window: WebviewWindow) -> Result<Option<String>, String> {
   blocking(move || youtube_background::player_problem(&window)).await
}

#[tauri::command]
pub async fn export_look(
   app: AppHandle,
   path: PathBuf,
   look: serde_json::Map<String, serde_json::Value>,
) -> Result<(), String> {
   blocking(move || launcher_looks::export(&Paths::resolve(&app)?.launcher_assets, &path, look)).await
}

#[tauri::command]
pub async fn open_look(app: AppHandle, path: PathBuf) -> Result<OpenedLook, String> {
   blocking(move || launcher_looks::open(&Paths::resolve(&app)?.launcher_assets, &path)).await
}

#[tauri::command]
pub async fn clear_launcher_asset(app: AppHandle, kind: AssetKind) -> Result<(), String> {
   blocking(move || launcher_assets::clear(&Paths::resolve(&app)?.launcher_assets, kind)).await
}

fn collect_overview(app: &AppHandle) -> Result<Overview, String> {
   let paths = Paths::resolve(app)?;
   let candidates = roblox::candidate_apps(paths.home.as_deref());
   let install = roblox::find_install(&candidates);
   let loader_app = install
      .as_ref()
      .map(|install| install.app.clone())
      .unwrap_or_else(|| candidates[0].clone());
   let loader = Loader::new(&paths.loaders, &loader_app);

   let preparation = install.as_ref().map(|_| match loader.status() {
      Ok(output) => Preparation {
         prepared: output.success,
         detail: output.text,
      },
      Err(detail) => Preparation {
         prepared: false,
         detail,
      },
   });

   let description = loader
      .describe()
      .ok()
      .filter(|output| output.success)
      .map(|output| output.text);

   let runtime = runtime::bundled(&paths.bundled_runtime);
   let runtime_fits_roblox = install.as_ref().map_or(true, |install| {
      macho::can_load(&install.architectures, &runtime.architectures)
   });
   let persistence = match install {
      Some(_) => persistence::read(
         &loader,
         &paths.persistent_mode,
         &paths.staged_runtime.join(runtime::DYLIB_NAME),
      ),
      None => Persistence {
         supported: true,
         wanted: persistence::is_wanted(&paths.persistent_mode),
         active: false,
         detail: String::new(),
      },
   };

   Ok(Overview {
      launcher_version: app.package_info().version.to_string(),
      roblox: install,
      searched: candidates.iter().map(|app| app.display().to_string()).collect(),
      roblox_running: roblox::is_running(),
      preparation,
      runtime,
      runtime_fits_roblox,
      loader: description,
      global_log: paths.global_log,
      session: app.state::<SessionStore>().get(),
      discord_available: discord_presence::is_available(),
      persistence,
   })
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn the_discord_link_is_named_by_the_page_and_points_at_the_invite() {
      let link: Link = serde_json::from_str("\"discordInvite\"").unwrap();

      assert!(matches!(link, Link::DiscordInvite));
      assert_eq!(DISCORD_INVITE_URL, "https://discord.gg/prismshade");
   }

   #[test]
   fn only_an_intel_processor_name_counts_as_an_intel_mac() {
      assert!(brand_is_intel("Intel(R) Core(TM) i7-9750H CPU @ 2.60GHz\n"));
      assert!(!brand_is_intel("Apple M2 Pro\n"));
      assert!(!brand_is_intel(""));
   }
}
