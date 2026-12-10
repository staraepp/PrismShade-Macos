//! Persistent mode (ADR 0058): PrismShade stays in a Roblox opened any other way. The loader does
//! the work, through `persist`, `unpersist` and `persistent-status`; this module keeps whether the
//! devs asked for it, reads whether it holds, and runs the switch as one session so a Play cannot
//! start halfway through.

use std::fs;
use std::io::ErrorKind;
use std::path::Path;

use serde::Serialize;
use tauri::{AppHandle, Manager};

use crate::global_log::GlobalLog;
use crate::loader::Loader;
use crate::macho;
use crate::paths::Paths;
use crate::roblox::{self, RobloxInstall};
use crate::runtime;
use crate::session::{self, Failure, Session, SessionStore};

/// What the Settings page and Home show.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Persistence {
   /// The loader can keep the runtime in a client opened any other way.
   pub supported: bool,
   /// The devs turned persistent mode on.
   pub wanted: bool,
   /// A normal launch of Roblox loads the runtime right now.
   pub active: bool,
   /// What the loader said, or why it could not say.
   pub detail: String,
}

pub fn is_wanted(marker: &Path) -> bool {
   marker.is_file()
}

pub fn set_wanted(marker: &Path, wanted: bool) -> Result<(), String> {
   if wanted {
      if let Some(folder) = marker.parent() {
         fs::create_dir_all(folder).map_err(|error| format!("{}: {error}", folder.display()))?;
      }

      return fs::write(marker, "on\n").map_err(|error| format!("{}: {error}", marker.display()));
   }

   match fs::remove_file(marker) {
      Ok(()) => Ok(()),
      Err(error) if error.kind() == ErrorKind::NotFound => Ok(()),
      Err(error) => Err(format!("{}: {error}", marker.display())),
   }
}

/// Reads only. `dylib` is where the runtime is staged.
pub fn read(loader: &Loader, marker: &Path, dylib: &Path) -> Persistence {
   let wanted = is_wanted(marker);

   match loader.persistent_status(dylib) {
      Ok(output) if output.is_unsupported() => Persistence {
         supported: false,
         wanted,
         active: false,
         detail: output.text,
      },
      Ok(output) => Persistence {
         supported: true,
         wanted,
         active: output.success,
         detail: output.text,
      },
      Err(detail) => Persistence {
         supported: false,
         wanted,
         active: false,
         detail,
      },
   }
}

/// Turns persistent mode on or off. Both change Roblox's own files, so Roblox must be closed.
pub fn change(app: &AppHandle, enabled: bool) -> Result<Persistence, Failure> {
   let paths = Paths::resolve(app).map_err(|detail| Failure::LaunchFailed { detail })?;
   let candidates = roblox::candidate_apps(paths.home.as_deref());
   let install = roblox::find_install(&candidates);

   // Without a Roblox there is nothing to undo, and nothing the devs would still want.
   if !enabled && install.is_none() {
      set_wanted(&paths.persistent_mode, false).map_err(|output| Failure::PersistenceFailed { output })?;

      return Ok(Persistence {
         supported: true,
         wanted: false,
         active: false,
         detail: "Roblox is not installed".to_string(),
      });
   }

   let install = install.ok_or_else(|| Failure::RobloxMissing {
      searched: candidates.iter().map(|app| app.display().to_string()).collect(),
   })?;

   if roblox::is_running() {
      return Err(Failure::RobloxRunning);
   }

   if !app.state::<SessionStore>().begin() {
      return Err(Failure::PersistenceFailed {
         output: "PrismShade is starting Roblox. Try again once it has started.".to_string(),
      });
   }

   session::publish(app);
   session::set(app, Session::Preparing);

   let outcome = apply(&paths, &install, enabled);

   session::set(app, Session::Idle);
   outcome
}

fn apply(paths: &Paths, install: &RobloxInstall, enabled: bool) -> Result<Persistence, Failure> {
   let loader = Loader::new(&paths.loaders, &install.app);
   let mut log = GlobalLog::open(&paths.global_log).ok();
   let dylib = if enabled {
      stage_runtime(paths, install)?
   } else {
      paths.staged_runtime.join(runtime::DYLIB_NAME)
   };

   let output = if enabled { loader.persist(&dylib) } else { loader.unpersist() }
      .map_err(|detail| Failure::LoaderUnavailable { detail })?;

   if let Some(log) = log.as_mut() {
      log.section(if enabled { "Persistent mode on" } else { "Persistent mode off" });
      log.text(&output.text);
   }

   if output.is_unsupported() {
      return Err(Failure::PersistenceFailed { output: output.text });
   }

   if !output.success {
      return Err(Failure::from_loader_output(install.app.display().to_string(), output.text));
   }

   set_wanted(&paths.persistent_mode, enabled).map_err(|output| Failure::PersistenceFailed { output })?;

   Ok(read(&loader, &paths.persistent_mode, &dylib))
}

/// Copies the bundled runtime to the one path a normal launch of Roblox loads it from.
fn stage_runtime(paths: &Paths, install: &RobloxInstall) -> Result<std::path::PathBuf, Failure> {
   let bundled = runtime::bundled(&paths.bundled_runtime);

   if !bundled.available {
      return Err(Failure::RuntimeMissing {
         path: bundled.path.display().to_string(),
      });
   }

   if !macho::can_load(&install.architectures, &bundled.architectures) {
      return Err(Failure::ArchitectureMismatch {
         app: install.app.display().to_string(),
         roblox: install.architectures.clone(),
         runtime: bundled.architectures.clone(),
      });
   }

   runtime::stage(&bundled.path, &paths.staged_runtime).map_err(|detail| Failure::RuntimeStageFailed { detail })
}

/// With persistent mode wanted, a runtime that changed in a new launcher reaches the staged path
/// before any Roblox opens, since a normal launch loads whatever is there.
pub fn stage_if_wanted(app: &AppHandle) {
   let Ok(paths) = Paths::resolve(app) else {
      return;
   };

   if !is_wanted(&paths.persistent_mode) {
      return;
   }

   let bundled = runtime::bundled(&paths.bundled_runtime);

   if bundled.available {
      let _ = runtime::stage(&bundled.path, &paths.staged_runtime);
   }
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::os::unix::fs::PermissionsExt;
   use std::path::PathBuf;

   fn scratch_directory(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-persistence-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   fn fake_loader(root: &Path, body: &str) -> Loader {
      fs::create_dir_all(root.join("fake")).unwrap();
      fs::write(
         root.join("select.sh"),
         "LOADER_SCRIPT=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)/fake/loader.sh\"\n",
      )
      .unwrap();

      let script = root.join("fake/loader.sh");
      fs::write(&script, format!("#!/bin/bash\n{body}\n")).unwrap();
      fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

      Loader::new(root, Path::new("/Applications/Roblox.app"))
   }

   #[test]
   fn wanting_persistent_mode_is_a_file_that_comes_and_goes() {
      let root = scratch_directory("marker");
      let marker = root.join("support/persistent-mode");

      assert!(!is_wanted(&marker));

      set_wanted(&marker, true).unwrap();
      assert!(is_wanted(&marker));

      set_wanted(&marker, false).unwrap();
      assert!(!is_wanted(&marker));
      set_wanted(&marker, false).unwrap();

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_held_runtime_reads_as_active_and_wanted() {
      let root = scratch_directory("active");
      let marker = root.join("persistent-mode");
      set_wanted(&marker, true).unwrap();
      let loader = fake_loader(&root, "echo \"persistent: on: RobloxPlayer loads $2\"; exit 0");

      let state = read(&loader, &marker, Path::new("/tmp/PrismShade.dylib"));

      assert_eq!(
         state,
         Persistence {
            supported: true,
            wanted: true,
            active: true,
            detail: "persistent: on: RobloxPlayer loads /tmp/PrismShade.dylib".to_string(),
         }
      );

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_wanted_runtime_the_update_removed_reads_as_lost() {
      let root = scratch_directory("lost");
      let marker = root.join("persistent-mode");
      set_wanted(&marker, true).unwrap();
      let loader = fake_loader(&root, "echo \"persistent: off: RobloxPlayer does not load the runtime\"; exit 1");

      let state = read(&loader, &marker, Path::new("/tmp/PrismShade.dylib"));

      assert!(state.supported && state.wanted && !state.active);

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_loader_without_the_commands_reads_as_unsupported() {
      let root = scratch_directory("unsupported");
      let marker = root.join("persistent-mode");
      let loader = fake_loader(&root, "echo \"unsupported: a game opened any other way stays vanilla\"; exit 3");

      let state = read(&loader, &marker, Path::new("/tmp/PrismShade.dylib"));

      assert!(!state.supported && !state.wanted && !state.active);
      assert!(state.detail.starts_with("unsupported"));

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn the_page_reads_the_state_in_camel_case() {
      let json = serde_json::to_value(Persistence {
         supported: true,
         wanted: false,
         active: false,
         detail: String::new(),
      })
      .unwrap();

      assert_eq!(json["supported"], true);
      assert_eq!(json["wanted"], false);
      assert_eq!(json["active"], false);
   }
}
