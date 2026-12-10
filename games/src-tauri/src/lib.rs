mod bundle;
mod discovery;
mod game_session;
mod icons;
mod installer;
mod library;
mod running;
pub mod watchdog;
mod settings;

use std::path::{Path, PathBuf};

use prismshade_launcher_lib::game_inspect::{self, GameReport};
use prismshade_launcher_lib::game_launch::{self, GamePrepare, GameRun};
use prismshade_launcher_lib::paths::Paths;
use prismshade_launcher_lib::runtime;
use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};

use crate::installer::InstallStatus;
use crate::library::Library;
use crate::settings::Settings;

const LIBRARY_FILE: &str = "Library/Application Support/PrismShade Games/Library.json";
const SETTINGS_FILE: &str = "Library/Application Support/PrismShade Games/Settings.json";
const ICON_CACHE: &str = "Library/Caches/PrismShade Games/Icons";

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GameCard {
   path: PathBuf,
   name: String,
   // A PNG of the app icon in the cache folder, when the bundle has one.
   icon: Option<PathBuf>,
   added_at: u64,
   last_played: Option<u64>,
   favorite: bool,
   handoff_env: Option<String>,
   running: bool,
   // The app is gone from disk, for example after the game was uninstalled.
   missing: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Candidate {
   path: PathBuf,
   name: String,
   icon: Option<PathBuf>,
}

fn home(app: &AppHandle) -> Result<PathBuf, String> {
   app.path()
      .home_dir()
      .map_err(|error| format!("the home folder could not be found: {error}"))
}

fn library_file(app: &AppHandle) -> Result<PathBuf, String> {
   Ok(home(app)?.join(LIBRARY_FILE))
}

fn settings_file(app: &AppHandle) -> Result<PathBuf, String> {
   Ok(home(app)?.join(SETTINGS_FILE))
}

fn icon_for(app: &AppHandle, bundle: &bundle::BundleInfo) -> Option<PathBuf> {
   let cache = home(app).ok()?.join(ICON_CACHE);

   bundle
      .icon_file
      .as_deref()
      .and_then(|icns| icons::png_for(icns, &cache))
}

fn fallback_name(path: &Path) -> String {
   path.file_stem()
      .map(|name| name.to_string_lossy().to_string())
      .unwrap_or_default()
}

#[tauri::command]
async fn list_games(app: AppHandle) -> Result<Vec<GameCard>, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let library = Library::load(&library_file(&app)?);
      let processes = running::process_commands();

      Ok(library
         .games
         .into_iter()
         .map(|entry| {
            let info = bundle::read(&entry.path);
            let missing = info.is_none();
            let name = info
               .as_ref()
               .map(|info| info.name.clone())
               .unwrap_or_else(|| fallback_name(&entry.path));
            let icon = info.as_ref().and_then(|info| icon_for(&app, info));
            let running = info
               .as_ref()
               .is_some_and(|info| running::is_running(&processes, &info.executable));

            GameCard {
               name,
               icon,
               added_at: entry.added_at,
               last_played: entry.last_played,
               favorite: entry.favorite,
               handoff_env: entry.handoff_env,
               running,
               missing,
               path: entry.path,
            }
         })
         .collect())
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn scan_for_games(app: AppHandle) -> Result<Vec<Candidate>, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let library = Library::load(&library_file(&app)?);
      let roots = discovery::roots(home(&app).ok().as_deref());
      let settings = Settings::load(&settings_file(&app)?).cleaned();
      let mut found = discovery::scan(&roots);

      found.extend(discovery::scan_chosen(&settings.scan_folders));
      found.sort();
      found.dedup();

      Ok(found
         .into_iter()
         .filter(|path| !library.games.iter().any(|entry| &entry.path == path))
         .filter_map(|path| {
            let info = bundle::read(&path)?;

            Some(Candidate {
               icon: icon_for(&app, &info),
               name: info.name,
               path,
            })
         })
         .collect())
   })
   .await
   .map_err(|error| error.to_string())?
}

fn change_library(app: &AppHandle, change: impl FnOnce(&mut Library)) -> Result<(), String> {
   let file = library_file(app)?;
   let mut library = Library::load(&file);

   change(&mut library);
   library.save(&file)
}

#[tauri::command]
async fn add_games(app: AppHandle, paths: Vec<PathBuf>) -> Result<(), String> {
   tauri::async_runtime::spawn_blocking(move || {
      let added_at = library::now();

      change_library(&app, |library| {
         for path in paths.iter().filter(|path| bundle::read(path).is_some()) {
            library.add(path, added_at);
         }
      })
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn remove_game(app: AppHandle, path: PathBuf) -> Result<(), String> {
   tauri::async_runtime::spawn_blocking(move || change_library(&app, |library| library.remove(&path)))
      .await
      .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn set_game_favorite(app: AppHandle, path: PathBuf, favorite: bool) -> Result<(), String> {
   tauri::async_runtime::spawn_blocking(move || {
      change_library(&app, |library| {
         if let Some(entry) = library.entry_mut(&path) {
            entry.favorite = favorite;
         }
      })
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn set_game_handoff(app: AppHandle, path: PathBuf, handoff_env: Option<String>) -> Result<(), String> {
   let handoff_env = handoff_env
      .map(|name| name.trim().to_string())
      .filter(|name| !name.is_empty());

   if handoff_env
      .as_deref()
      .is_some_and(|name| !game_launch::is_environment_name(name))
   {
      return Err("A hand-over variable is a plain name such as EALaunchCode.".to_string());
   }

   tauri::async_runtime::spawn_blocking(move || {
      change_library(&app, |library| {
         if let Some(entry) = library.entry_mut(&path) {
            entry.handoff_env = handoff_env;
         }
      })
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn inspect_game(path: PathBuf) -> Result<GameReport, String> {
   tauri::async_runtime::spawn_blocking(move || game_inspect::inspect(&path))
      .await
      .map_err(|error| error.to_string())?
}

/// The newest runtime journal this game wrote, or nothing when it has never run with PrismShade.
#[tauri::command]
async fn game_session(app: AppHandle, path: PathBuf) -> Result<Option<game_session::SessionSummary>, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let paths = Paths::resolve(&app)?;
      let Some(info) = bundle::read(&path) else {
         return Ok(None);
      };
      let process_name = info
         .executable
         .file_name()
         .map(|name| name.to_string_lossy().into_owned())
         .unwrap_or(info.name);

      Ok(game_session::latest(&paths.session_journals, &process_name))
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn prepare_game(app: AppHandle, path: PathBuf, confirmed_resign: bool) -> Result<GamePrepare, String> {
   tauri::async_runtime::spawn_blocking(move || game_launch::prepare(&app, &path, confirmed_resign))
      .await
      .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn launch_game(app: AppHandle, path: PathBuf) -> Result<GameRun, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let handoff = Library::load(&library_file(&app)?)
         .games
         .into_iter()
         .find(|entry| entry.path == path)
         .and_then(|entry| entry.handoff_env);
      let run = game_launch::launch(&app, &path, handoff.as_deref())?;

      if run.started {
         let played_at = library::now();

         change_library(&app, |library| {
            if let Some(entry) = library.entry_mut(&path) {
               entry.last_played = Some(played_at);
            }
         })?;
      }

      Ok(run)
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
async fn get_settings(app: AppHandle) -> Result<Settings, String> {
   Ok(Settings::load(&settings_file(&app)?))
}

#[tauri::command]
async fn save_settings(app: AppHandle, settings: Settings) -> Result<Settings, String> {
   let settings = settings.cleaned();

   settings.save(&settings_file(&app)?)?;

   Ok(settings)
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RuntimeSummary {
   available: bool,
   version: Option<String>,
   revision: Option<String>,
   architectures: Vec<String>,
   // The copy games load from, kept outside the app so it survives moving or updating the app.
   staged: bool,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AppInfo {
   version: String,
   runtime: RuntimeSummary,
   data_folder: PathBuf,
   log_file: PathBuf,
   architecture: &'static str,
   // Intel Macs get lighter shaders; see ADR 0045.
   intel_mac: bool,
}

#[tauri::command]
async fn app_info(app: AppHandle) -> Result<AppInfo, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let paths = Paths::resolve(&app)?;
      let bundled = runtime::bundled(&paths.bundled_runtime);

      Ok(AppInfo {
         version: app.package_info().version.to_string(),
         runtime: RuntimeSummary {
            available: bundled.available,
            version: bundled.manifest.as_ref().map(|manifest| manifest.version.clone()),
            revision: bundled.manifest.map(|manifest| manifest.revision),
            architectures: bundled.architectures,
            staged: paths.staged_runtime.join(runtime::DYLIB_NAME).is_file(),
         },
         data_folder: home(&app)?.join("Library/Application Support/PrismShade Games"),
         log_file: paths.global_log,
         architecture: std::env::consts::ARCH,
         intel_mac: settings::is_intel_mac(),
      })
   })
   .await
   .map_err(|error| error.to_string())?
}

#[derive(serde::Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Place {
   Data,
   Log,
   Runtime,
}

#[tauri::command]
fn open_place(app: AppHandle, place: Place) -> Result<(), String> {
   let paths = Paths::resolve(&app)?;
   let target = match place {
      Place::Data => home(&app)?.join("Library/Application Support/PrismShade Games"),
      Place::Log => paths.global_log,
      Place::Runtime => paths.staged_runtime,
   };
   let mut command = std::process::Command::new("/usr/bin/open");

   // A file is revealed rather than opened, so a log never launches an editor by surprise.
   if target.is_file() {
      command.arg("-R");
   } else if !target.exists() {
      return Err(format!("{} does not exist yet.", target.display()));
   }

   command
      .arg(target)
      .spawn()
      .map(|_| ())
      .map_err(|error| error.to_string())
}

fn running_bundle() -> Option<PathBuf> {
   std::env::current_exe()
      .ok()
      .and_then(|executable| installer::bundle_of(&executable))
}

#[tauri::command]
fn install_status(app: AppHandle) -> InstallStatus {
   let home = home(&app).ok();
   let install_path = installer::install_path(home.as_deref());

   InstallStatus {
      origin: installer::origin_of(running_bundle().as_deref(), home.as_deref()),
      version: app.package_info().version.to_string(),
      installed_version: installer::bundle_version(&install_path),
      install_path,
   }
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Installed {
   path: PathBuf,
   runtime_version: Option<String>,
}

#[tauri::command]
async fn install_app(app: AppHandle) -> Result<Installed, String> {
   tauri::async_runtime::spawn_blocking(move || {
      let source = running_bundle().ok_or("This copy of PrismShade Games is not an app bundle.")?;
      let home = home(&app).ok();
      let destination = installer::install_path(home.as_deref());
      let paths = Paths::resolve(&app)?;
      let bundled = runtime::bundled(&paths.bundled_runtime);

      if !bundled.available {
         return Err(format!(
            "The PrismShade runtime is missing from this app at {}.",
            bundled.path.display()
         ));
      }

      let processes = running::process_commands();
      let installed_is_open = bundle::read(&destination)
         .is_some_and(|installed| running::is_running(&processes, &installed.executable));

      if installed_is_open {
         return Err("PrismShade Games is open from Applications. Quit it, then install again.".to_string());
      }

      runtime::stage(&bundled.path, &paths.staged_runtime)?;
      installer::copy_bundle(&source, &destination)?;

      Ok(Installed {
         path: destination,
         runtime_version: bundled.manifest.map(|manifest| manifest.version),
      })
   })
   .await
   .map_err(|error| error.to_string())?
}

#[tauri::command]
fn open_installed(app: AppHandle) -> Result<(), String> {
   let destination = installer::install_path(home(&app).ok().as_deref());

   std::process::Command::new("/usr/bin/open")
      .arg(destination)
      .spawn()
      .map_err(|error| error.to_string())?;

   app.exit(0);
   Ok(())
}

#[tauri::command]
fn reveal_game(path: PathBuf) -> Result<(), String> {
   std::process::Command::new("/usr/bin/open")
      .arg("-R")
      .arg(path)
      .spawn()
      .map(|_| ())
      .map_err(|error| error.to_string())
}

/// The PrismShade community, named in the interface's attribution line.
const COMMUNITY_URL: &str = "https://discord.gg/prismshade";

#[tauri::command]
fn open_community() -> Result<(), String> {
   std::process::Command::new("/usr/bin/open")
      .arg(COMMUNITY_URL)
      .spawn()
      .map(|_| ())
      .map_err(|error| error.to_string())
}

/// The event the interface listens to for what the watchdog did.
const WATCHDOG_EVENT: &str = "prismshade:watchdog";

fn watchdog_log_file(app: &AppHandle) -> Result<PathBuf, String> {
   Ok(home(app)?.join("Library/Application Support/PrismShade Games/Watchdog.log"))
}

/// Appends one line per event, so a quit game leaves a record the next session can read.
fn log_watchdog_event(file: &Path, event: &watchdog::WatchdogEvent) {
   use std::io::Write;

   if let Some(directory) = file.parent() {
      let _ = std::fs::create_dir_all(directory);
   }

   if let Ok(mut handle) = std::fs::OpenOptions::new().create(true).append(true).open(file) {
      let _ = writeln!(handle, "{}\t{:?}\t{}\tpid={}\t{}", library::now(), event.kind, event.game, event.pid, event.message);
   }
}

/// Watches the games the library knows. It runs for as long as the app does and does nothing
/// unless a game it started is silent.
fn run_watchdog(app: AppHandle) {
   let started = std::time::Instant::now();
   let mut guard = watchdog::Watchdog::default();

   loop {
      std::thread::sleep(watchdog::POLL);

      let Ok(settings_path) = settings_file(&app) else {
         continue;
      };

      if !Settings::load(&settings_path).watchdog {
         continue;
      }

      let (Ok(paths), Ok(library_path)) = (Paths::resolve(&app), library_file(&app)) else {
         continue;
      };
      let games: Vec<(PathBuf, String)> = Library::load(&library_path)
         .games
         .iter()
         .filter_map(|entry| bundle::read(&entry.path).map(|info| (info.executable, info.name)))
         .collect();

      for event in guard.tick(started.elapsed().as_secs(), &paths.session_journals, &games) {
         if let Ok(file) = watchdog_log_file(&app) {
            log_watchdog_event(&file, &event);
         }

         let _ = app.emit(WATCHDOG_EVENT, &event);
      }
   }
}

pub fn run() {
   tauri::Builder::default()
      .plugin(tauri_plugin_dialog::init())
      .setup(|app| {
         let handle = app.handle().clone();

         std::thread::spawn(move || run_watchdog(handle));

         Ok(())
      })
      .invoke_handler(tauri::generate_handler![
         list_games,
         scan_for_games,
         add_games,
         remove_game,
         set_game_favorite,
         set_game_handoff,
         inspect_game,
         game_session,
         prepare_game,
         launch_game,
         reveal_game,
         open_community,
         get_settings,
         save_settings,
         app_info,
         open_place,
         install_status,
         install_app,
         open_installed,
      ])
      .run(tauri::generate_context!())
      .expect("PrismShade Games failed to start");
}
