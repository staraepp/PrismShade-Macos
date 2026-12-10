use std::fs;
use std::io;
use std::ops::RangeInclusive;
use std::os::fd::AsRawFd;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::roblox_user_settings::Property;

// The bundled cursor packs, drawn by `branding/generate-cursor-presets.swift`.
pub const CURSOR_PRESETS: [&str; 4] = ["plasma", "moonlight", "classic-blue", "crosshair"];

const SETTINGS_NAME: &str = "settings.json";
const LOCK_NAME: &str = ".settings.lock";
const FONT_FOLDER: &str = "Font";
const MODS_FOLDER: &str = "Mods";
const MAXIMUM_FONT_BYTES: u64 = 30 * 1024 * 1024;

// Roblox's quality levels behind the in-game graphics slider.
const GRAPHICS_QUALITY_LEVELS: RangeInclusive<u8> = 1..=21;

// The frame rate caps offered. Roblox supports caps up to 240 and resets
// higher ones (docs/REFERENCES.md).
const FRAME_RATE_CAPS: [u16; 4] = [30, 60, 120, 240];

// The ranges Roblox documents for UserGameSettings.
const MASTER_VOLUME: RangeInclusive<f32> = 0.0..=1.0;
const MOUSE_SENSITIVITY: RangeInclusive<f32> = 0.0..=4.0;

// Union level-of-detail switching distances, in studs. Zero switches every
// union to its simplest version at any distance.
const UNION_DETAIL_DISTANCES: [&str; 4] = [
   "DFIntCSGLevelOfDetailSwitchingDistance",
   "DFIntCSGLevelOfDetailSwitchingDistanceL12",
   "DFIntCSGLevelOfDetailSwitchingDistanceL23",
   "DFIntCSGLevelOfDetailSwitchingDistanceL34",
];

/// The game settings the launcher offers. Most are client flags on Roblox's
/// allowlist, since Roblox ignores any other flag. Frame rate, mouse
/// sensitivity, volume, stats and reduced motion are Roblox's own saved
/// settings, the ones its in-game menu writes; Roblox keeps each of them when
/// it starts. None, or false, leaves Roblox's own choice.
#[derive(Clone, Default, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct GameFlags {
   pub graphics_quality: Option<u8>,
   pub anti_aliasing: Option<u8>,
   pub texture_quality: Option<u8>,
   pub full_resolution: bool,
   pub gray_sky: bool,
   pub simple_unions: bool,
   pub freeze_lighting: bool,
   pub frame_rate_cap: Option<u16>,
   pub mouse_sensitivity: Option<f32>,
   pub master_volume: Option<f32>,
   pub performance_stats: bool,
   pub reduced_motion: bool,
   /// Not a Roblox setting: it starts PrismShade's own work toward ray traced
   /// reflections with Roblox, so it is never written to the client flags.
   pub ray_traced_reflections: bool,
}

#[derive(Clone, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportedMod {
   pub id: String,
   pub name: String,
   pub enabled: bool,
}

/// What the Roblox pages chose. Nothing here touches Roblox until Play.
#[derive(Clone, Default, Debug, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct RobloxSettings {
   pub cursor: Option<String>,
   pub font: Option<String>,
   pub flags: GameFlags,
   pub mods: Vec<ImportedMod>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ModSummary {
   id: String,
   name: String,
   enabled: bool,
   file_count: usize,
}

impl GameFlags {
   /// What the runtime reads from its environment when Roblox starts. The geometry
   /// recorder has to hook the game's pipeline creation, which happens early in
   /// startup, so the choice is made at launch and applies from the next Play.
   pub fn runtime_environment(&self) -> Vec<(&'static str, &'static str)> {
      let mut environment = Vec::new();

      if self.ray_traced_reflections {
         environment.push(("PS_GEOMETRY_CAPTURE", "1"));
      }

      environment
   }

   pub fn to_client_flags(&self) -> Vec<(&'static str, serde_json::Value)> {
      let mut flags = Vec::new();

      if let Some(level) = self
         .graphics_quality
         .filter(|level| GRAPHICS_QUALITY_LEVELS.contains(level))
      {
         flags.push((
            "DFIntDebugFRMQualityLevelOverride",
            serde_json::Value::from(level),
         ));
      }

      if let Some(samples) = self
         .anti_aliasing
         .filter(|samples| [1, 2, 4, 8].contains(samples))
      {
         flags.push(("FIntDebugForceMSAASamples", serde_json::Value::from(samples)));
      }

      if let Some(quality) = self.texture_quality.filter(|quality| *quality <= 3) {
         flags.push((
            "DFFlagTextureQualityOverrideEnabled",
            serde_json::Value::from(true),
         ));
         flags.push(("DFIntTextureQualityOverride", serde_json::Value::from(quality)));
      }

      if self.full_resolution {
         flags.push(("DFFlagDisableDPIScale", serde_json::Value::from(true)));
      }

      if self.gray_sky {
         flags.push(("FFlagDebugSkyGray", serde_json::Value::from(true)));
      }

      if self.simple_unions {
         for name in UNION_DETAIL_DISTANCES {
            flags.push((name, serde_json::Value::from(0)));
         }
      }

      if self.freeze_lighting {
         flags.push(("DFFlagDebugPauseVoxelizer", serde_json::Value::from(true)));
      }

      flags
   }

   /// The values these settings give Roblox's saved settings.
   pub fn to_user_settings(&self) -> Vec<Property> {
      let mut properties = Vec::new();
      let mut set = |kind: &'static str, name: &'static str, value: String| {
         properties.push(Property { kind, name, value });
      };

      if let Some(cap) = self.frame_rate_cap.filter(|cap| FRAME_RATE_CAPS.contains(cap)) {
         set("int", "FramerateCap", cap.to_string());
      }

      if let Some(sensitivity) = self.mouse_sensitivity.filter(|value| MOUSE_SENSITIVITY.contains(value)) {
         set("float", "MouseSensitivity", sensitivity.to_string());
      }

      if let Some(volume) = self.master_volume.filter(|value| MASTER_VOLUME.contains(value)) {
         set("float", "MasterVolume", volume.to_string());
      }

      if self.performance_stats {
         set("bool", "PerformanceStatsVisible", "true".to_string());
      }

      if self.reduced_motion {
         set("bool", "ReducedMotion", "true".to_string());
      }

      properties
   }
}

pub fn load(folder: &Path) -> RobloxSettings {
   fs::read_to_string(folder.join(SETTINGS_NAME))
      .ok()
      .and_then(|text| serde_json::from_str(&text).ok())
      .unwrap_or_default()
}

/// Reads the settings, lets `change` edit them and saves them as one step.
/// Each page saves through its own command on its own thread, so without this
/// two quick changes could each save over the other's.
fn update<T>(folder: &Path, change: impl FnOnce(&mut RobloxSettings) -> Result<T, String>) -> Result<T, String> {
   let _turn = lock(folder)?;
   let mut settings = load(folder);
   let result = change(&mut settings)?;

   save(folder, &settings)?;
   Ok(result)
}

/// A lock on the settings folder, held until the file is dropped. It also
/// keeps a second launcher from interleaving with this one.
fn lock(folder: &Path) -> Result<fs::File, String> {
   fs::create_dir_all(folder).map_err(|error| format!("{}: {error}", folder.display()))?;

   let path = folder.join(LOCK_NAME);
   let file = fs::OpenOptions::new()
      .create(true)
      .truncate(false)
      .write(true)
      .open(&path)
      .map_err(|error| format!("{}: {error}", path.display()))?;

   // SAFETY: the descriptor stays open while `file` lives, and closing it
   // releases the lock.
   let locked = unsafe { libc::flock(file.as_raw_fd(), libc::LOCK_EX) } == 0;

   if !locked {
      return Err(format!("{}: {}", path.display(), std::io::Error::last_os_error()));
   }

   Ok(file)
}

fn save(folder: &Path, settings: &RobloxSettings) -> Result<(), String> {
   let text = serde_json::to_string_pretty(settings).map_err(|error| error.to_string())?;
   let path = folder.join(SETTINGS_NAME);
   let partial = folder.join(format!(".{SETTINGS_NAME}.partial"));

   fs::write(&partial, text).map_err(|error| format!("{}: {error}", partial.display()))?;
   fs::rename(&partial, &path).map_err(|error| format!("{}: {error}", path.display()))
}

pub fn set_cursor(folder: &Path, cursor: Option<String>) -> Result<(), String> {
   let is_known = cursor.as_deref().map_or(true, |id| CURSOR_PRESETS.contains(&id));

   if !is_known {
      return Err("That cursor isn't one of PrismShade's cursors.".to_string());
   }

   update(folder, |settings| {
      settings.cursor = cursor;
      Ok(())
   })
}

pub fn set_flags(folder: &Path, flags: GameFlags) -> Result<(), String> {
   update(folder, |settings| {
      settings.flags = flags;
      Ok(())
   })
}

pub fn font_path(folder: &Path, settings: &RobloxSettings) -> Option<PathBuf> {
   settings
      .font
      .as_ref()
      .map(|name| folder.join(FONT_FOLDER).join(name))
      .filter(|path| path.is_file())
}

/// Copies a TrueType or OpenType font in; it replaces Roblox's interface
/// fonts at the next Play.
pub fn set_font(folder: &Path, source: Option<&Path>) -> Result<(), String> {
   set_font_with(folder, source, |path, bytes| fs::write(path, bytes))
}

// The new font is written beside the one in use and named in the settings before
// fonts no longer named are removed, so a failed write or save leaves the font in
// use as it was.
fn set_font_with(
   folder: &Path,
   source: Option<&Path>,
   write: impl FnOnce(&Path, &[u8]) -> io::Result<()>,
) -> Result<(), String> {
   let font_folder = folder.join(FONT_FOLDER);

   let Some(source) = source else {
      update(folder, |settings| {
         settings.font = None;
         Ok(())
      })?;
      remove_unused_fonts(folder);

      return Ok(());
   };

   let bytes = read_font(source)?;
   let name = source
      .file_name()
      .map(|name| name.to_string_lossy().into_owned())
      .ok_or_else(|| "That file has no name.".to_string())?;

   update(folder, |settings| {
      fs::create_dir_all(&font_folder).map_err(|error| format!("{}: {error}", font_folder.display()))?;

      let destination = font_folder.join(&name);
      let partial = font_folder.join(format!(".{name}.partial"));
      let written = write(&partial, &bytes).and_then(|_| fs::rename(&partial, &destination));

      if let Err(error) = written {
         let _ = fs::remove_file(&partial);

         return Err(format!("{}: {error}", source.display()));
      }

      settings.font = Some(name);
      Ok(())
   })?;
   remove_unused_fonts(folder);

   Ok(())
}

// Under the settings lock, so a font another launcher has just set stays. A font
// left behind does no harm and goes with the next change.
fn remove_unused_fonts(folder: &Path) {
   let Ok(_turn) = lock(folder) else {
      return;
   };
   let in_use = load(folder).font;
   let Ok(entries) = fs::read_dir(folder.join(FONT_FOLDER)) else {
      return;
   };

   for path in entries.flatten().map(|entry| entry.path()) {
      let used = in_use.as_deref().is_some_and(|name| path.file_name() == Some(name.as_ref()));

      if !used {
         let _ = fs::remove_file(&path);
      }
   }
}

fn read_font(path: &Path) -> Result<Vec<u8>, String> {
   let extension = path
      .extension()
      .and_then(|extension| extension.to_str())
      .map(str::to_ascii_lowercase);
   let has_font_extension = matches!(extension.as_deref(), Some("ttf" | "otf"));

   if !has_font_extension {
      return Err("Choose a TrueType (.ttf) or OpenType (.otf) font.".to_string());
   }

   let size = fs::metadata(path).map(|metadata| metadata.len()).unwrap_or(0);

   if size > MAXIMUM_FONT_BYTES {
      return Err("That font is larger than 30 MB.".to_string());
   }

   let bytes = fs::read(path).map_err(|error| format!("{}: {error}", path.display()))?;
   let signature = bytes.get(..4).unwrap_or_default();
   let is_font = matches!(signature, [0, 1, 0, 0] | b"OTTO" | b"true");

   if !is_font {
      return Err("That file isn't a TrueType or OpenType font.".to_string());
   }

   Ok(bytes)
}

pub fn mods_folder(folder: &Path) -> PathBuf {
   folder.join(MODS_FOLDER)
}

pub fn mod_folder(folder: &Path, id: &str) -> PathBuf {
   mods_folder(folder).join(id)
}

/// Copies a mod folder in. A mod mirrors Roblox's `content` folder, so
/// `sounds/ouch.ogg` in the mod replaces `content/sounds/ouch.ogg`.
pub fn add_mod(folder: &Path, source: &Path) -> Result<(), String> {
   if !source.is_dir() {
      return Err("Choose a folder.".to_string());
   }

   let name = source
      .file_name()
      .map(|name| name.to_string_lossy().into_owned())
      .unwrap_or_else(|| "Mod".to_string());

   update(folder, |settings| {
      let mut stamp = SystemTime::now()
         .duration_since(UNIX_EPOCH)
         .map(|elapsed| elapsed.as_millis())
         .unwrap_or_default();

      while mod_folder(folder, &stamp.to_string()).exists() {
         stamp += 1;
      }

      let id = stamp.to_string();
      let destination = mod_folder(folder, &id);

      copy_tree(source, &destination)?;

      if files_in(&destination).is_empty() {
         let _ = fs::remove_dir_all(&destination);
         return Err("That folder has no files in it.".to_string());
      }

      settings.mods.push(ImportedMod {
         id,
         name,
         enabled: true,
      });
      Ok(())
   })
}

pub fn set_mod_enabled(folder: &Path, id: &str, enabled: bool) -> Result<(), String> {
   update(folder, |settings| {
      for entry in settings.mods.iter_mut().filter(|entry| entry.id == id) {
         entry.enabled = enabled;
      }

      Ok(())
   })
}

pub fn remove_mod(folder: &Path, id: &str) -> Result<(), String> {
   update(folder, |settings| {
      let is_listed = settings.mods.iter().any(|entry| entry.id == id);

      if is_listed {
         let _ = fs::remove_dir_all(mod_folder(folder, id));
      }

      settings.mods.retain(|entry| entry.id != id);
      Ok(())
   })
}

pub fn summaries(folder: &Path, settings: &RobloxSettings) -> Vec<ModSummary> {
   settings
      .mods
      .iter()
      .map(|entry| ModSummary {
         id: entry.id.clone(),
         name: entry.name.clone(),
         enabled: entry.enabled,
         file_count: files_in(&mod_folder(folder, &entry.id)).len(),
      })
      .collect()
}

/// Every file under `root`, as paths relative to it. Hidden files and
/// symbolic links are skipped.
pub fn files_in(root: &Path) -> Vec<PathBuf> {
   let mut files = Vec::new();
   let mut pending = vec![root.to_path_buf()];

   while let Some(directory) = pending.pop() {
      let Ok(entries) = fs::read_dir(&directory) else {
         continue;
      };

      for entry in entries.flatten() {
         let is_hidden = entry.file_name().to_string_lossy().starts_with('.');
         let Ok(kind) = entry.file_type() else {
            continue;
         };

         if is_hidden || kind.is_symlink() {
            continue;
         }

         if kind.is_dir() {
            pending.push(entry.path());
         } else if let Ok(relative) = entry.path().strip_prefix(root) {
            files.push(relative.to_path_buf());
         }
      }
   }

   files.sort();
   files
}

fn copy_tree(source: &Path, destination: &Path) -> Result<(), String> {
   for relative in files_in(source) {
      let target = destination.join(&relative);

      if let Some(parent) = target.parent() {
         fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
      }

      fs::copy(source.join(&relative), &target)
         .map_err(|error| format!("{}: {error}", relative.display()))?;
   }

   Ok(())
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-roblox-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   #[test]
   fn changes_from_two_pages_at_once_both_stay() {
      use std::sync::{Arc, Barrier};
      use std::thread;

      let folder = scratch("concurrent");

      for round in 0..100 {
         let _ = fs::remove_file(folder.join(SETTINGS_NAME));

         let barrier = Arc::new(Barrier::new(2));
         let cursor = {
            let (folder, barrier) = (folder.clone(), barrier.clone());

            thread::spawn(move || {
               barrier.wait();
               set_cursor(&folder, Some("plasma".to_string()))
            })
         };
         let flags = {
            let (folder, barrier) = (folder.clone(), barrier.clone());

            thread::spawn(move || {
               barrier.wait();
               set_flags(
                  &folder,
                  GameFlags {
                     gray_sky: true,
                     ..GameFlags::default()
                  },
               )
            })
         };

         assert_eq!(cursor.join().unwrap(), Ok(()), "round {round}");
         assert_eq!(flags.join().unwrap(), Ok(()), "round {round}");

         let settings = load(&folder);
         assert_eq!(settings.cursor.as_deref(), Some("plasma"), "round {round}");
         assert!(settings.flags.gray_sky, "round {round}");
      }
   }

   #[test]
   fn ray_traced_reflections_reach_the_runtime_and_never_the_client_flags() {
      let off = GameFlags::default();
      let on = GameFlags {
         ray_traced_reflections: true,
         ..GameFlags::default()
      };

      assert!(off.runtime_environment().is_empty());
      assert_eq!(on.runtime_environment(), vec![("PS_GEOMETRY_CAPTURE", "1")]);
      assert!(on.to_client_flags().is_empty(), "Roblox must not be handed a flag for it");
      assert!(on.to_user_settings().is_empty(), "nor a saved setting");
   }

   #[test]
   fn settings_saved_before_the_switch_existed_load_with_it_off() {
      let saved = r#"{"cursor":null,"font":null,"flags":{"fullResolution":true},"mods":[]}"#;
      let settings: RobloxSettings = serde_json::from_str(saved).unwrap();

      assert!(settings.flags.full_resolution);
      assert!(!settings.flags.ray_traced_reflections);
   }

   #[test]
   fn settings_saved_with_the_retired_camera_switch_still_load() {
      // The runtime measures Roblox's camera by default since ADR 0068, so the switch is gone.
      let saved = r#"{"cursor":null,"font":null,"flags":{"measureCamera":true,"graySky":true},"mods":[]}"#;
      let settings: RobloxSettings = serde_json::from_str(saved).unwrap();

      assert!(settings.flags.gray_sky);
      assert!(settings.flags.runtime_environment().is_empty());
   }

   #[test]
   fn only_allowlisted_values_become_flags() {
      let flags = GameFlags {
         graphics_quality: Some(21),
         anti_aliasing: Some(4),
         texture_quality: Some(9),
         full_resolution: true,
         gray_sky: true,
         ..GameFlags::default()
      };
      let names: Vec<&str> = flags.to_client_flags().iter().map(|(name, _)| *name).collect();

      assert_eq!(
         names,
         vec![
            "DFIntDebugFRMQualityLevelOverride",
            "FIntDebugForceMSAASamples",
            "DFFlagDisableDPIScale",
            "FFlagDebugSkyGray"
         ]
      );
      assert!(GameFlags::default().to_client_flags().is_empty());

      let out_of_range = GameFlags {
         graphics_quality: Some(0),
         ..GameFlags::default()
      };
      assert!(out_of_range.to_client_flags().is_empty());
   }

   #[test]
   fn union_detail_and_lighting_become_allowlisted_flags() {
      let flags = GameFlags {
         simple_unions: true,
         freeze_lighting: true,
         ..GameFlags::default()
      };
      let written = flags.to_client_flags();
      let names: Vec<&str> = written.iter().map(|(name, _)| *name).collect();

      assert_eq!(
         names,
         vec![
            "DFIntCSGLevelOfDetailSwitchingDistance",
            "DFIntCSGLevelOfDetailSwitchingDistanceL12",
            "DFIntCSGLevelOfDetailSwitchingDistanceL23",
            "DFIntCSGLevelOfDetailSwitchingDistanceL34",
            "DFFlagDebugPauseVoxelizer"
         ]
      );
      assert!(written[..4].iter().all(|(_, value)| *value == serde_json::Value::from(0)));
   }

   #[test]
   fn only_supported_values_reach_roblox_saved_settings() {
      let settings = GameFlags {
         frame_rate_cap: Some(60),
         mouse_sensitivity: Some(1.5),
         master_volume: Some(0.25),
         performance_stats: true,
         reduced_motion: true,
         ..GameFlags::default()
      };
      let properties: Vec<(&str, &str, String)> = settings
         .to_user_settings()
         .into_iter()
         .map(|property| (property.kind, property.name, property.value))
         .collect();

      assert_eq!(
         properties,
         vec![
            ("int", "FramerateCap", "60".to_string()),
            ("float", "MouseSensitivity", "1.5".to_string()),
            ("float", "MasterVolume", "0.25".to_string()),
            ("bool", "PerformanceStatsVisible", "true".to_string()),
            ("bool", "ReducedMotion", "true".to_string()),
         ]
      );
      assert!(GameFlags::default().to_user_settings().is_empty());

      let unsupported = GameFlags {
         frame_rate_cap: Some(9999),
         mouse_sensitivity: Some(12.0),
         master_volume: Some(f32::NAN),
         ..GameFlags::default()
      };
      assert!(unsupported.to_user_settings().is_empty());
      assert!(unsupported.to_client_flags().is_empty());
   }

   #[test]
   fn settings_saved_with_the_grass_options_still_load() {
      let folder = scratch("grass");
      fs::write(
         folder.join(SETTINGS_NAME),
         r#"{"cursor":"plasma","flags":{"antiAliasing":4,"hideGrass":true,"stillGrass":true,"graySky":true}}"#,
      )
      .unwrap();

      let settings = load(&folder);

      assert_eq!(settings.cursor.as_deref(), Some("plasma"));
      assert_eq!(settings.flags.anti_aliasing, Some(4));
      assert!(settings.flags.gray_sky);
   }

   #[test]
   fn settings_round_trip_and_reject_unknown_cursors() {
      let folder = scratch("settings");

      set_cursor(&folder, Some("plasma".to_string())).unwrap();
      assert!(set_cursor(&folder, Some("../../evil".to_string())).is_err());
      assert_eq!(load(&folder).cursor.as_deref(), Some("plasma"));
   }

   #[test]
   fn fonts_are_checked_before_they_are_copied() {
      let folder = scratch("font");
      let fake = folder.join("fake.ttf");
      let real = folder.join("real.otf");

      fs::write(&fake, b"<html>").unwrap();
      fs::write(&real, b"OTTO rest of the font").unwrap();

      assert!(set_font(&folder, Some(&fake)).is_err());
      set_font(&folder, Some(&real)).unwrap();

      let settings = load(&folder);
      assert_eq!(settings.font.as_deref(), Some("real.otf"));
      assert!(font_path(&folder, &settings).is_some());
   }

   fn names_in(folder: &Path) -> Vec<String> {
      let mut names: Vec<String> = fs::read_dir(folder)
         .map(|entries| {
            entries
               .flatten()
               .map(|entry| entry.file_name().to_string_lossy().into_owned())
               .collect()
         })
         .unwrap_or_default();

      names.sort_unstable();
      names
   }

   #[test]
   fn a_failed_font_write_keeps_the_font_in_use() {
      let folder = scratch("font-failed");
      let first = folder.join("first.otf");
      let second = folder.join("second.ttf");

      fs::write(&first, b"OTTO first font").unwrap();
      fs::write(&second, b"true second font").unwrap();
      set_font(&folder, Some(&first)).unwrap();

      let disk_full = |path: &Path, bytes: &[u8]| {
         fs::write(path, &bytes[..bytes.len() / 2])?;
         Err(io::Error::other("no space left on device"))
      };

      assert!(set_font_with(&folder, Some(&second), disk_full).is_err());

      let settings = load(&folder);

      assert_eq!(settings.font.as_deref(), Some("first.otf"));
      assert_eq!(fs::read(font_path(&folder, &settings).unwrap()).unwrap(), b"OTTO first font");
      assert_eq!(names_in(&folder.join(FONT_FOLDER)), ["first.otf"]);
   }

   #[test]
   fn a_new_font_replaces_the_old_and_none_removes_it() {
      let folder = scratch("font-replaced");
      let first = folder.join("first.otf");
      let second = folder.join("second.ttf");

      fs::write(&first, b"OTTO first font").unwrap();
      fs::write(&second, b"true second font").unwrap();
      set_font(&folder, Some(&first)).unwrap();
      set_font(&folder, Some(&second)).unwrap();

      assert_eq!(load(&folder).font.as_deref(), Some("second.ttf"));
      assert_eq!(names_in(&folder.join(FONT_FOLDER)), ["second.ttf"]);

      set_font(&folder, None).unwrap();

      assert_eq!(load(&folder).font, None);
      assert!(names_in(&folder.join(FONT_FOLDER)).is_empty());
   }

   #[test]
   fn mods_are_copied_listed_and_removed() {
      let folder = scratch("mods");
      let source = folder.join("Oof");

      fs::create_dir_all(source.join("sounds")).unwrap();
      fs::write(source.join("sounds/ouch.ogg"), b"ogg").unwrap();
      fs::write(source.join(".DS_Store"), b"skip").unwrap();

      add_mod(&folder, &source).unwrap();

      let settings = load(&folder);
      let id = settings.mods[0].id.clone();

      assert_eq!(settings.mods[0].name, "Oof");
      assert_eq!(
         files_in(&mod_folder(&folder, &id)),
         vec![PathBuf::from("sounds/ouch.ogg")]
      );

      remove_mod(&folder, &id).unwrap();
      assert!(load(&folder).mods.is_empty());
      assert!(!mod_folder(&folder, &id).exists());
   }
}
