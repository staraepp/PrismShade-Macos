use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::{Deserialize, Serialize};

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Accent {
   #[default]
   Blue,
   Violet,
   Teal,
   Rose,
   Amber,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum TileSize {
   Small,
   #[default]
   Medium,
   Large,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum StartPage {
   #[default]
   Library,
   LastGame,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum Animations {
   #[default]
   Full,
   Reduced,
}

/// The app's own preferences. Per-game choices live in the library file instead.
#[derive(Clone, Debug, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Settings {
   pub onboarded: bool,
   pub accent: Accent,
   pub tile_size: TileSize,
   pub start_page: StartPage,
   pub show_featured: bool,
   pub show_running_dots: bool,
   pub animated_background: bool,
   pub animations: Animations,
   // Quits a game that has stopped drawing while it waits on the GPU, so macOS is not left hanging.
   pub watchdog: bool,
   // Folders the devs chose to search besides the usual store folders.
   pub scan_folders: Vec<PathBuf>,
}

impl Default for Settings {
   fn default() -> Self {
      Settings {
         onboarded: false,
         accent: Accent::default(),
         tile_size: TileSize::default(),
         start_page: StartPage::default(),
         show_featured: true,
         show_running_dots: true,
         animated_background: true,
         animations: Animations::default(),
         watchdog: true,
         scan_folders: Vec::new(),
      }
   }
}

/// True on a Mac with an Intel processor. The processor name is read at run time, so the Intel
/// slice of the universal app and an Intel Mac running the Apple slice answer the same way.
pub fn is_intel_mac() -> bool {
   Command::new("/usr/sbin/sysctl")
      .args(["-n", "machdep.cpu.brand_string"])
      .output()
      .map(|output| String::from_utf8_lossy(&output.stdout).contains("Intel"))
      .unwrap_or(false)
}

impl Settings {
   /// What a Mac with no settings file gets. Intel Macs start without the moving shader backdrop
   /// because their integrated GPUs pay for it; the toggle in Settings turns it back on.
   pub fn first_run(intel_mac: bool) -> Settings {
      Settings {
         animated_background: !intel_mac,
         ..Settings::default()
      }
   }

   pub fn load(file: &Path) -> Settings {
      fs::read(file)
         .ok()
         .and_then(|bytes| serde_json::from_slice(&bytes).ok())
         .unwrap_or_else(|| Settings::first_run(is_intel_mac()))
   }

   /// Keeps only folders that exist, once each, so a stale or repeated entry never reaches a scan.
   pub fn cleaned(mut self) -> Settings {
      let mut kept: Vec<PathBuf> = Vec::new();

      for folder in self.scan_folders {
         if folder.is_dir() && !kept.contains(&folder) {
            kept.push(folder);
         }
      }

      self.scan_folders = kept;
      self
   }

   pub fn save(&self, file: &Path) -> Result<(), String> {
      if let Some(directory) = file.parent() {
         fs::create_dir_all(directory).map_err(|error| format!("{}: {error}", directory.display()))?;
      }

      let partial = file.with_extension("json.partial");
      let bytes = serde_json::to_vec_pretty(self).map_err(|error| error.to_string())?;

      fs::write(&partial, bytes).map_err(|error| format!("{}: {error}", partial.display()))?;
      fs::rename(&partial, file).map_err(|error| format!("{}: {error}", file.display()))
   }
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let root = std::env::temp_dir().join(format!("prismshade-games-settings-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);
      fs::create_dir_all(&root).unwrap();
      root
   }

   #[test]
   fn a_missing_or_broken_file_gives_the_first_run_settings() {
      let root = scratch("broken");
      let file = root.join("Settings.json");
      let expected = Settings::first_run(is_intel_mac());

      assert_eq!(Settings::load(&file), expected);

      fs::write(&file, b"not json").unwrap();
      assert_eq!(Settings::load(&file), expected);

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn an_intel_mac_starts_without_the_moving_backdrop() {
      assert!(!Settings::first_run(true).animated_background);
      assert!(Settings::first_run(false).animated_background);
      assert_eq!(
         Settings {
            animated_background: true,
            ..Settings::first_run(true)
         },
         Settings::first_run(false)
      );
   }

   #[test]
   fn settings_survive_a_round_trip() {
      let root = scratch("round-trip");
      let file = root.join("Settings.json");
      let settings = Settings {
         onboarded: true,
         accent: Accent::Teal,
         tile_size: TileSize::Large,
         start_page: StartPage::LastGame,
         show_featured: false,
         animated_background: false,
         animations: Animations::Reduced,
         ..Settings::default()
      };

      settings.save(&file).unwrap();

      assert_eq!(Settings::load(&file), settings);

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_file_from_an_older_version_fills_in_the_new_fields() {
      let root = scratch("older");
      let file = root.join("Settings.json");
      fs::write(&file, br#"{"onboarded":true}"#).unwrap();

      let settings = Settings::load(&file);

      assert!(settings.onboarded);
      assert!(settings.show_featured);
      assert!(settings.animated_background);
      assert!(settings.watchdog);
      assert_eq!(settings.animations, Animations::Full);
      assert_eq!(settings.accent, Accent::Blue);

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn cleaning_drops_missing_and_repeated_folders() {
      let root = scratch("clean");
      let settings = Settings {
         scan_folders: vec![root.clone(), root.clone(), root.join("gone")],
         ..Settings::default()
      }
      .cleaned();

      assert_eq!(settings.scan_folders, vec![root.clone()]);

      fs::remove_dir_all(root).unwrap();
   }
}
