use std::path::PathBuf;

use tauri::{AppHandle, Manager};

/// Where the launcher reads its bundled files and keeps its own.
pub struct Paths {
   pub home: Option<PathBuf>,
   pub loaders: PathBuf,
   pub bundled_runtime: PathBuf,
   pub staged_runtime: PathBuf,
   /// The global log (ADR 0059): the launcher, the runtime and Roblox add to it across sessions.
   pub global_log: PathBuf,
   /// The runtime's session logs (ADR 0023, 0059), one for each Roblox session.
   pub session_journals: PathBuf,
   pub reshade: PathBuf,
   /// The fonts folder every game's overlay reads; Jua is pulled into it (overlay_fonts.rs).
   pub overlay_fonts: PathBuf,
   pub shaders: PathBuf,
   pub effect_import_staging: PathBuf,
   pub shader_backups: PathBuf,
   pub shader_record: PathBuf,
   pub roblox_mods: PathBuf,
   pub roblox_logs: PathBuf,
   pub roblox_data: PathBuf,
   pub game_history: PathBuf,
   pub game_looks: PathBuf,
   /// The preset to put back if a launcher stopped while a game look was on.
   pub game_look_return: PathBuf,
   /// Held while a launcher runs, so only one moves the files below.
   pub instance_lock: PathBuf,
   /// Exists while the devs want PrismShade kept in a normally opened Roblox (ADR 0058).
   pub persistent_mode: PathBuf,
   pub launcher_assets: PathBuf,
   pub cursors: PathBuf,
   /// Where the game records clips; PS_RECORD_DIR moves it, as it moves the game's.
   pub recordings: PathBuf,
   /// Where the clip editor's exports go.
   pub exports: PathBuf,
   /// prismshade-render, bundled beside the runtime.
   pub renderer: PathBuf,
   pub posters: PathBuf,
}

impl Paths {
   /// Where effect pack imports read and write.
   pub fn effect_folders(&self) -> crate::effect_packs::Folders<'_> {
      crate::effect_packs::Folders {
         shaders: &self.shaders,
         staging: &self.effect_import_staging,
         backups: &self.shader_backups,
         record: &self.shader_record,
      }
   }

   pub fn resolve(app: &AppHandle) -> Result<Self, String> {
      let resources = app
         .path()
         .resource_dir()
         .map_err(|error| format!("the app's resource folder could not be found: {error}"))?;
      let home = app.path().home_dir().ok();
      let library = home
         .clone()
         .unwrap_or_else(|| PathBuf::from("/tmp"))
         .join("Library");

      let support = library.join("Application Support/PrismShade");
      let exports = home
         .clone()
         .unwrap_or_else(|| PathBuf::from("/tmp"))
         .join("Movies/PrismShade/Exports");
      let recordings = std::env::var_os("PS_RECORD_DIR")
         .map(PathBuf::from)
         .unwrap_or_else(|| {
            home
               .clone()
               .unwrap_or_else(|| PathBuf::from("/tmp"))
               .join("Movies/PrismShade/Recordings")
         });

      Ok(Paths {
         home,
         loaders: resources.join("loaders"),
         bundled_runtime: resources.join("runtime"),
         renderer: resources.join("runtime").join(crate::clips::RENDERER),
         posters: library.join("Caches/PrismShade/Posters"),
         cursors: resources.join("cursors"),
         staged_runtime: support.join("Runtime"),
         roblox_mods: support.join("Roblox"),
         launcher_assets: support.join("Launcher"),
         global_log: library.join("Logs/PrismShade/global.log"),
         session_journals: library.join("Logs/PrismShade/Sessions"),
         roblox_logs: library.join("Logs/Roblox"),
         roblox_data: library.join("Roblox"),
         game_history: support.join("Game history.json"),
         game_looks: support.join("Game looks.json"),
         game_look_return: support.join("Game look return.json"),
         instance_lock: support.join("launcher.lock"),
         persistent_mode: support.join("persistent-mode"),
         reshade: library.join("Application Support/PrismShade/reshade"),
         overlay_fonts: library.join("Application Support/PrismShade/fonts"),
         shaders: support.join("Shaders"),
         effect_import_staging: support.join("Importing"),
         shader_backups: support.join("Backups/Shaders"),
         shader_record: support.join("Imported packs.json"),
         recordings,
         exports,
      })
   }
}
