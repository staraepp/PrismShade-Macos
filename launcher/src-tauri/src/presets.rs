use std::collections::HashSet;
use std::fs;
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::reshade_ini::{self, section_name, split_list, value_of, CONFIG_NAME};

// The runtime's fallback preset, in its ReShade folder next to ReShade.ini.
const DEFAULT_PRESET_NAME: &str = "ReShadePreset.ini";
const PRESET_PATH_KEY: &str = "PresetPath";
const EFFECT_SEARCH_PATHS_KEY: &str = "EffectSearchPaths";
// The runtime stops adding search folders at this many.
const MAXIMUM_SEARCH_FOLDERS: usize = 20_000;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Preset {
   name: String,
   path: PathBuf,
   effects: Vec<String>,
   // Effect files the preset turns on that the runtime won't find.
   missing_effects: Vec<String>,
   active: bool,
   // When the file last changed, in milliseconds since 1970. A preview of the preset is
   // out of date once this moves.
   modified: u64,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct PresetList {
   pub folder: PathBuf,
   has_config: bool,
   active: PathBuf,
   presets: Vec<Preset>,
}

/// The presets the overlay lists: the files next to the active preset, as
/// the runtime resolves it from `ReShade.ini`.
pub fn list(reshade: &Path) -> PresetList {
   let config = fs::read_to_string(reshade.join(CONFIG_NAME)).ok();
   let active = active_preset(config.as_deref(), reshade);
   let folder = active.parent().unwrap_or(reshade).to_path_buf();
   let effect_files = config.as_deref().map(|config| effect_file_names(config, reshade));
   let mut presets: Vec<Preset> = preset_files(&folder)
      .into_iter()
      .map(|path| {
         let text = fs::read_to_string(&path).unwrap_or_default();
         let missing_effects = effect_files
            .as_ref()
            .map(|names| missing_effect_files(&text, names))
            .unwrap_or_default();

         Preset {
            name: display_name(&path),
            effects: techniques(&text),
            missing_effects,
            active: path == active,
            modified: modified_millis(&path),
            path,
         }
      })
      .collect();

   presets.sort_by_key(|preset| preset.name.to_lowercase());

   PresetList {
      folder,
      has_config: config.is_some(),
      active,
      presets,
   }
}

fn modified_millis(path: &Path) -> u64 {
   fs::metadata(path)
      .and_then(|metadata| metadata.modified())
      .ok()
      .and_then(|time| time.duration_since(std::time::UNIX_EPOCH).ok())
      .map_or(0, |elapsed| u64::try_from(elapsed.as_millis()).unwrap_or(u64::MAX))
}

/// The name of the preset the runtime will start with, when that file exists.
pub fn active_name(reshade: &Path) -> Option<String> {
   let config = fs::read_to_string(reshade.join(CONFIG_NAME)).ok();
   let active = active_preset(config.as_deref(), reshade);

   active.is_file().then(|| display_name(&active))
}

/// The preset the runtime starts with, or is on now while Roblox runs, as `ReShade.ini` says.
pub fn active_path(reshade: &Path) -> PathBuf {
   let config = fs::read_to_string(reshade.join(CONFIG_NAME)).ok();

   active_preset(config.as_deref(), reshade)
}

/// Copies a ReShade preset into the presets folder under its own name and
/// returns the copy. A file that isn't a preset, or a name a different file
/// already has there, is refused rather than overwritten.
pub fn add(reshade: &Path, source: &Path) -> Result<PathBuf, String> {
   let not_a_preset =
      || "That isn't a ReShade preset: presets are .ini files with a Techniques line.".to_string();
   let file_name = source.file_name().ok_or_else(not_a_preset)?;
   let extension = source.extension().and_then(|extension| extension.to_str());
   let is_preset_file = matches!(extension, Some("ini" | "txt")) && file_name != CONFIG_NAME;

   if !is_preset_file {
      return Err(not_a_preset());
   }

   let bytes = fs::read(source).map_err(|error| format!("{}: {error}", source.display()))?;
   let text = String::from_utf8_lossy(&bytes);

   if !has_techniques_line(&text) {
      return Err(not_a_preset());
   }

   let folder = list(reshade).folder;
   let destination = folder.join(file_name);

   if destination.exists() {
      let is_same_file = fs::read(&destination).is_ok_and(|existing| existing == bytes);

      return if is_same_file {
         Ok(destination)
      } else {
         Err(format!(
            "A different preset named {} is already in the presets folder.",
            display_name(&destination)
         ))
      };
   }

   fs::create_dir_all(&folder).map_err(|error| format!("{}: {error}", folder.display()))?;
   fs::write(&destination, &bytes).map_err(|error| format!("{}: {error}", destination.display()))?;

   Ok(destination)
}

/// Where a new preset called `name` goes: the presets folder, beside the
/// active preset, as `<name>.ini`. The name must be new, ignoring case as the
/// Mac's disks do, and usable as a file name.
pub fn new_preset_path(reshade: &Path, name: &str) -> Result<PathBuf, String> {
   let name = name.trim();
   let usable = !name.is_empty() && !name.starts_with('.') && !name.contains(['/', ':']) && name.chars().count() <= 120;

   if !usable {
      return Err("A preset's name can't be empty, start with a dot, have / or : in it or be over 120 characters.".to_string());
   }

   let folder = list(reshade).folder;
   let destination = folder.join(format!("{name}.ini"));
   let is_config = destination.file_name().is_some_and(|file| file.eq_ignore_ascii_case(CONFIG_NAME));
   let is_taken = preset_files(&folder).iter().any(|path| display_name(path).eq_ignore_ascii_case(name));

   if is_config {
      return Err(format!("{name} is the name of ReShade's settings file. Choose another."));
   }

   if is_taken {
      return Err(format!("A preset named {name} is already in the presets folder."));
   }

   fs::create_dir_all(&folder).map_err(|error| format!("{}: {error}", folder.display()))?;

   Ok(destination)
}

/// Points `ReShade.ini` at another preset, as the overlay's preset list does.
/// Only the `PresetPath` line changes; the rest of the file is kept as is.
pub fn set_active(reshade: &Path, preset: &Path) -> Result<(), String> {
   let listed = list(reshade);
   let is_listed = listed.presets.iter().any(|entry| entry.path == preset);

   if !is_listed {
      return Err(format!("{} is not in the presets folder.", preset.display()));
   }

   let config_path = reshade.join(CONFIG_NAME);
   let config =
      fs::read_to_string(&config_path).map_err(|error| format!("{}: {error}", config_path.display()))?;
   let updated = with_preset_path(&config, &preset.to_string_lossy());
   let partial = reshade.join(format!(".{CONFIG_NAME}.partial"));

   fs::write(&partial, updated).map_err(|error| format!("{}: {error}", partial.display()))?;
   fs::rename(&partial, &config_path).map_err(|error| format!("{}: {error}", config_path.display()))
}

fn preset_files(folder: &Path) -> Vec<PathBuf> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };

   entries
      .filter_map(|entry| entry.ok().map(|entry| entry.path()))
      .filter(|path| {
         let extension = path.extension().and_then(|extension| extension.to_str());
         let is_preset_file = matches!(extension, Some("ini" | "txt"));
         let is_config = path.file_name().is_some_and(|name| name == CONFIG_NAME);

         is_preset_file && !is_config && path.is_file()
      })
      .collect()
}

fn display_name(path: &Path) -> String {
   path
      .file_stem()
      .map(|stem| stem.to_string_lossy().into_owned())
      .unwrap_or_else(|| path.display().to_string())
}

/// Mirrors the runtime's `gather_reload`: `PresetPath` relative to the
/// folder, Windows separators accepted, and the default preset when the
/// value is empty or its folder is missing.
fn active_preset(config: Option<&str>, reshade: &Path) -> PathBuf {
   let fallback = reshade.join(DEFAULT_PRESET_NAME);
   let Some(value) = config.and_then(preset_path_value) else {
      return fallback;
   };

   let resolved = resolve_path(&value, reshade);
   let has_folder = resolved.parent().is_some_and(Path::is_dir);

   if has_folder {
      resolved
   } else {
      fallback
   }
}

fn resolve_path(value: &str, base: &Path) -> PathBuf {
   let mut text = value.trim().replace('\\', "/");

   while text.ends_with('/') {
      text.pop();
   }

   if let Some(rest) = text.strip_prefix("./") {
      text = rest.to_string();
   }

   let path = PathBuf::from(&text);

   if path.is_absolute() {
      path
   } else {
      base.join(path)
   }
}

fn preset_path_value(config: &str) -> Option<String> {
   let value = reshade_ini::general_value(config, PRESET_PATH_KEY)?.replace(",,", ",");

   (!value.is_empty()).then_some(value)
}

/// The `Name@File.fx` entries of a preset's top-level `Techniques` list, as
/// technique name and effect file. Older presets list names alone.
fn technique_entries(preset: &str) -> Vec<(String, Option<String>)> {
   for line in reshade_ini::without_byte_order_mark(preset).lines() {
      let line = line.trim();

      if section_name(line).is_some() {
         break;
      }

      if let Some(value) = value_of(line, "Techniques") {
         return value
            .split(',')
            .map(|entry| match entry.split_once('@') {
               Some((name, file)) => (name.trim().to_string(), Some(file.trim().to_string())),
               None => (entry.trim().to_string(), None),
            })
            .filter(|(name, _)| !name.is_empty())
            .collect();
      }
   }

   Vec::new()
}

/// The effect names a preset enables.
// Every ReShade preset has one, even when it turns no effect on.
fn has_techniques_line(preset: &str) -> bool {
   reshade_ini::without_byte_order_mark(preset)
      .lines()
      .map(str::trim)
      .take_while(|line| section_name(line).is_none())
      .any(|line| value_of(line, "Techniques").is_some())
}

fn techniques(preset: &str) -> Vec<String> {
   technique_entries(preset)
      .into_iter()
      .map(|(name, _)| name)
      .collect()
}

/// Effect files the preset names that are not among `available`, each once.
fn missing_effect_files(preset: &str, available: &HashSet<String>) -> Vec<String> {
   let mut missing: Vec<String> = Vec::new();

   for file in technique_entries(preset).into_iter().filter_map(|(_, file)| file) {
      let is_new_miss = !available.contains(&file) && !missing.contains(&file);

      if is_new_miss {
         missing.push(file);
      }
   }

   missing
}

/// File names of the effects the runtime finds, searched as its
/// `find_effect_files` searches: every `EffectSearchPaths` entry resolved
/// against the ReShade folder, with `**` adding every folder below it.
fn effect_file_names(config: &str, reshade: &Path) -> HashSet<String> {
   let values = reshade_ini::general_value(config, EFFECT_SEARCH_PATHS_KEY)
      .map(|value| split_list(&value))
      .unwrap_or_default();
   let mut names = HashSet::new();

   for folder in search_folders(&values, reshade) {
      let Ok(entries) = fs::read_dir(&folder) else {
         continue;
      };

      for entry in entries.flatten() {
         let path = entry.path();
         let is_effect = path.extension().is_some_and(|extension| extension == "fx") && path.is_file();

         if is_effect {
            names.insert(entry.file_name().to_string_lossy().into_owned());
         }
      }
   }

   names
}

fn search_folders(values: &[String], reshade: &Path) -> Vec<PathBuf> {
   let mut folders = Vec::new();
   let mut seen = HashSet::new();

   for value in values {
      let text = value.trim();
      let recursive_base = text.strip_suffix("**");
      let root = resolve_path(recursive_base.unwrap_or(text), reshade);
      let mut pending = vec![root];

      while let Some(folder) = pending.pop() {
         if seen.len() >= MAXIMUM_SEARCH_FOLDERS {
            return folders;
         }

         if !folder.is_dir() || !seen.insert(folder.clone()) {
            continue;
         }

         // Like std::filesystem's recursive iterator, a linked folder is
         // searched but not descended into.
         let is_linked = fs::symlink_metadata(&folder).is_ok_and(|metadata| metadata.is_symlink());

         if recursive_base.is_some() && !is_linked {
            if let Ok(entries) = fs::read_dir(&folder) {
               pending.extend(entries.flatten().map(|entry| entry.path()));
            }
         }

         folders.push(folder);
      }
   }

   folders
}

fn with_preset_path(config: &str, preset: &str) -> String {
   reshade_ini::with_general_value(config, PRESET_PATH_KEY, &preset.replace(',', ",,"))
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-presets-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   #[test]
   fn a_new_preset_goes_beside_the_active_one_under_a_name_not_taken() {
      let reshade = scratch("new");
      fs::write(reshade.join(CONFIG_NAME), "[GENERAL]\nPresetPath=.\\Main.ini\n").unwrap();
      fs::write(reshade.join("Main.ini"), "Techniques=SMAA@SMAA.fx\n").unwrap();

      assert_eq!(new_preset_path(&reshade, "  Night  "), Ok(reshade.join("Night.ini")));
      assert!(new_preset_path(&reshade, "main").is_err_and(|reason| reason.contains("already")));
      assert!(new_preset_path(&reshade, "ReShade").is_err_and(|reason| reason.contains("settings file")));

      for unusable in ["", "  ", ".hidden", "a/b", "a:b"] {
         assert!(new_preset_path(&reshade, unusable).is_err(), "{unusable:?} is refused");
      }

      let longest = "é".repeat(120);
      assert_eq!(new_preset_path(&reshade, &longest), Ok(reshade.join(format!("{longest}.ini"))));
      assert!(new_preset_path(&reshade, &"é".repeat(121)).is_err_and(|reason| reason.contains("120 characters")));

      let _ = fs::remove_dir_all(&reshade);
   }

   #[test]
   fn replaces_only_the_preset_path_line() {
      let config = "[GENERAL]\r\nEffectSearchPaths=.\\a\\**\r\nPresetPath=.\\old.ini\r\n\r\n[PRISMSHADE]\r\nApplyEffectsAfterUI=1\r\n";
      let updated = with_preset_path(config, "/presets/new, one.ini");

      assert_eq!(
         updated,
         "[GENERAL]\r\nEffectSearchPaths=.\\a\\**\r\nPresetPath=/presets/new,, one.ini\r\n\r\n[PRISMSHADE]\r\nApplyEffectsAfterUI=1\r\n"
      );
   }

   #[test]
   fn adds_the_preset_path_where_it_is_missing() {
      assert_eq!(
         with_preset_path("[GENERAL]\nPerformanceMode=0\n", "/p.ini"),
         "[GENERAL]\nPresetPath=/p.ini\nPerformanceMode=0\n"
      );
      assert_eq!(
         with_preset_path("[PRISMSHADE]\nApplyEffectsAfterUI=1\n", "/p.ini"),
         "[GENERAL]\nPresetPath=/p.ini\n\n[PRISMSHADE]\nApplyEffectsAfterUI=1\n"
      );
   }

   #[test]
   fn ignores_preset_path_outside_general() {
      let config = "[PRISMSHADE]\nPresetPath=/wrong.ini\n";

      assert_eq!(preset_path_value(config), None);
   }

   #[test]
   fn reads_technique_names() {
      let preset = "PreprocessorDefinitions=\nTechniques=SMAA@SMAA.fx,qUINT_SSR@qUINT_ssr.fx\n\n[SMAA.fx]\nTechniques=Wrong@x.fx\n";

      assert_eq!(techniques(preset), vec!["SMAA", "qUINT_SSR"]);
      assert!(techniques("[SMAA.fx]\nEdgeDetectionType=1\n").is_empty());
   }

   #[test]
   fn finds_effect_files_a_preset_names_but_the_runtime_would_not() {
      let reshade = scratch("missing");
      let pack = reshade.join("Shaders").join("Pack").join("Shaders");
      let elsewhere = reshade.join("Elsewhere");

      fs::create_dir_all(&pack).unwrap();
      fs::create_dir_all(&elsewhere).unwrap();
      fs::write(pack.join("SMAA.fx"), "").unwrap();
      fs::write(pack.join("Notes.fxh"), "").unwrap();
      fs::write(elsewhere.join("Bloom.fx"), "").unwrap();
      fs::write(reshade.join("Unlisted.fx"), "").unwrap();

      let config = format!(
         "[GENERAL]\nEffectSearchPaths=.\\Shaders\\**,{}\n",
         elsewhere.display()
      );
      let names = effect_file_names(&config, &reshade);
      let preset =
         "Techniques=SMAA@SMAA.fx,Bloom@Bloom.fx,Rim@Rim (1).fx,Rim2@Rim (1).fx,Old,Top@Unlisted.fx\n";

      assert_eq!(
         names,
         HashSet::from(["SMAA.fx".to_string(), "Bloom.fx".to_string()])
      );
      assert_eq!(
         missing_effect_files(preset, &names),
         vec!["Rim (1).fx", "Unlisted.fx"]
      );
      assert_eq!(
         techniques(preset),
         vec!["SMAA", "Bloom", "Rim", "Rim2", "Old", "Top"]
      );
   }

   #[test]
   fn resolves_the_active_preset_like_the_runtime() {
      let folder = scratch("active");

      assert_eq!(
         active_preset(Some("[GENERAL]\nPresetPath=.\\Mine.ini\n"), &folder),
         folder.join("Mine.ini")
      );
      assert_eq!(
         active_preset(Some("[GENERAL]\nPresetPath=/missing/folder/Mine.ini\n"), &folder),
         folder.join(DEFAULT_PRESET_NAME)
      );
      assert_eq!(active_preset(None, &folder), folder.join(DEFAULT_PRESET_NAME));
   }

   #[test]
   fn adds_presets_without_overwriting_others() {
      let folder = scratch("add");
      let downloads = scratch("add-downloads");
      let preset = downloads.join("Sunny.ini");
      let other = downloads.join("other").join("Sunny.ini");
      let not_preset = downloads.join("notes.ini");

      fs::create_dir_all(other.parent().unwrap()).unwrap();
      fs::write(&preset, "Techniques=SMAA@SMAA.fx\n\n[SMAA.fx]\nEdge=1\n").unwrap();
      fs::write(&other, "Techniques=\n").unwrap();
      fs::write(&not_preset, "[SMAA.fx]\nEdge=1\n").unwrap();
      fs::write(downloads.join(CONFIG_NAME), "Techniques=\n").unwrap();

      let added = add(&folder, &preset).unwrap();

      assert_eq!(added, folder.join("Sunny.ini"));
      assert_eq!(list(&folder).presets[0].effects, vec!["SMAA"]);
      assert_eq!(add(&folder, &preset).unwrap(), added);
      assert!(add(&folder, &other).unwrap_err().contains("already"));
      assert!(add(&folder, &not_preset).is_err());
      assert!(add(&folder, &downloads.join(CONFIG_NAME)).is_err());
   }

   #[test]
   fn reads_presets_saved_with_a_byte_order_mark() {
      let preset = "\u{feff}Techniques=SMAA@SMAA.fx,Bloom@Bloom.fx\r\n";

      assert_eq!(techniques(preset), vec!["SMAA", "Bloom"]);
   }

   #[test]
   fn lists_and_switches_presets() {
      let folder = scratch("switch");
      let first = folder.join("Bright.ini");
      let second = folder.join("calm.ini");

      fs::write(&first, "Techniques=SMAA@SMAA.fx\n").unwrap();
      fs::write(&second, "Techniques=\n").unwrap();
      fs::write(folder.join("notes.md"), "not a preset").unwrap();
      fs::write(
         folder.join(CONFIG_NAME),
         format!("[GENERAL]\nPresetPath={}\n", first.display()),
      )
      .unwrap();

      let listed = list(&folder);
      let names: Vec<&str> = listed.presets.iter().map(|preset| preset.name.as_str()).collect();

      assert_eq!(names, vec!["Bright", "calm"]);
      assert!(listed.presets[0].active);
      assert_eq!(listed.presets[0].effects, vec!["SMAA"]);
      assert!(listed.presets[0].modified > 0);

      set_active(&folder, &second).unwrap();
      assert_eq!(list(&folder).active, second);
      assert!(set_active(&folder, &folder.join("notes.md")).is_err());
   }

   #[test]
   fn a_preset_that_changes_gets_a_later_modified_time() {
      let folder = scratch("modified");
      let preset = folder.join("Bright.ini");

      fs::write(&preset, "Techniques=SMAA@SMAA.fx\n").unwrap();
      fs::write(folder.join(CONFIG_NAME), format!("[GENERAL]\nPresetPath={}\n", preset.display())).unwrap();

      let before = list(&folder).presets[0].modified;
      let handle = fs::OpenOptions::new().write(true).open(&preset).unwrap();
      handle
         .set_modified(std::time::UNIX_EPOCH + std::time::Duration::from_millis(before + 5_000))
         .unwrap();

      assert_eq!(list(&folder).presets[0].modified, before + 5_000);
      assert_eq!(modified_millis(&folder.join("missing.ini")), 0);
   }
}
