use std::fs;
use std::path::Path;

use crate::reshade_ini::{self, CONFIG_NAME};

const EFFECT_SEARCH_PATHS: &str = "EffectSearchPaths";
const TEXTURE_SEARCH_PATHS: &str = "TextureSearchPaths";

// What the runtime wrote into a new ReShade.ini before the Shaders folder
// (ADR 0006): ReShade's own default, beside ReShade.ini.
const LEGACY_EFFECT_PATH: &str = ".\\reshade-shaders\\Shaders\\**";
const LEGACY_TEXTURE_PATH: &str = ".\\reshade-shaders\\Textures\\**";
const LEGACY_EFFECT_FOLDER: &str = "reshade-shaders/Shaders";
const LEGACY_TEXTURE_FOLDER: &str = "reshade-shaders/Textures";

// Where the official pack sits inside the Shaders folder. It is listed first
// so its ReShade.fxh wins over modified copies other packs ship.
const OFFICIAL_PACK_FOLDER: &str = "reshade-shaders";

/// Makes sure the Shaders folder exists, and moves a ReShade.ini that still
/// has the runtime's old default search paths over to it, with the official
/// pack's folder first. Search paths set any other way are left alone. An old
/// folder that holds any file stays listed after the Shaders folder, so no
/// effect disappears. Returns whether ReShade.ini changed.
pub fn adopt(reshade: &Path, shaders: &Path) -> Result<bool, String> {
   fs::create_dir_all(shaders).map_err(|error| format!("{}: {error}", shaders.display()))?;

   let config_path = reshade.join(CONFIG_NAME);
   let Ok(config) = fs::read_to_string(&config_path) else {
      return Ok(false);
   };

   let updated = adopted_config(&config, reshade, shaders);

   if updated == config {
      return Ok(false);
   }

   let partial = reshade.join(format!(".{CONFIG_NAME}.partial"));

   fs::write(&partial, updated).map_err(|error| format!("{}: {error}", partial.display()))?;
   fs::rename(&partial, &config_path).map_err(|error| format!("{}: {error}", config_path.display()))?;
   Ok(true)
}

fn adopted_config(config: &str, reshade: &Path, shaders: &Path) -> String {
   let shaders_paths = search_paths(shaders);
   let keys = [
      (EFFECT_SEARCH_PATHS, LEGACY_EFFECT_PATH, LEGACY_EFFECT_FOLDER),
      (TEXTURE_SEARCH_PATHS, LEGACY_TEXTURE_PATH, LEGACY_TEXTURE_FOLDER),
   ];
   let mut updated = config.to_string();

   for (key, legacy_path, legacy_folder) in keys {
      let is_legacy_default =
         reshade_ini::general_value(&updated, key).is_some_and(|value| value == legacy_path);

      if !is_legacy_default {
         continue;
      }

      // Earlier search paths win, so the Shaders folder comes first.
      let value = if holds_files(&reshade.join(legacy_folder)) {
         format!("{shaders_paths},{legacy_path}")
      } else {
         shaders_paths.clone()
      };

      updated = reshade_ini::with_general_value(&updated, key, &value);
   }

   updated
}

/// The Shaders folder's search paths as written in ReShade.ini, where a comma
/// inside a path is doubled.
fn search_paths(shaders: &Path) -> String {
   let escape = |path: &Path| path.to_string_lossy().replace(',', ",,");

   format!(
      "{}/**,{}/**",
      escape(&shaders.join(OFFICIAL_PACK_FOLDER)),
      escape(shaders)
   )
}

fn holds_files(folder: &Path) -> bool {
   let Ok(entries) = fs::read_dir(folder) else {
      return false;
   };

   entries.flatten().any(|entry| {
      let path = entry.path();
      let is_finder_metadata = entry.file_name() == ".DS_Store";

      if path.is_dir() {
         holds_files(&path)
      } else {
         !is_finder_metadata
      }
   })
}

#[cfg(test)]
mod tests {
   use std::path::PathBuf;

   use super::*;

   const LEGACY_CONFIG: &str =
      "[GENERAL]\r\nEffectSearchPaths=.\\reshade-shaders\\Shaders\\**\r\nTextureSearchPaths=.\\reshade-shaders\\Textures\\**\r\nPresetPath=.\\ReShadePreset.ini\r\n";

   fn scratch(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-shaders-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   #[test]
   fn the_old_default_moves_to_the_shaders_folder() {
      let reshade = scratch("legacy");
      let shaders = reshade.join("Shaders");
      fs::write(reshade.join(CONFIG_NAME), LEGACY_CONFIG).unwrap();
      fs::create_dir_all(reshade.join(LEGACY_EFFECT_FOLDER)).unwrap();
      fs::write(reshade.join(LEGACY_EFFECT_FOLDER).join(".DS_Store"), "").unwrap();

      assert!(adopt(&reshade, &shaders).unwrap());
      assert!(shaders.is_dir());

      let expected = format!(
         "[GENERAL]\r\nEffectSearchPaths={0}/reshade-shaders/**,{0}/**\r\nTextureSearchPaths={0}/reshade-shaders/**,{0}/**\r\nPresetPath=.\\ReShadePreset.ini\r\n",
         shaders.display()
      );
      assert_eq!(fs::read_to_string(reshade.join(CONFIG_NAME)).unwrap(), expected);
      assert!(!adopt(&reshade, &shaders).unwrap());
   }

   #[test]
   fn an_old_folder_with_effects_stays_listed_after_the_shaders_folder() {
      let reshade = scratch("kept");
      let shaders = reshade.join("Shaders");
      let effects = reshade.join(LEGACY_EFFECT_FOLDER).join("Pack");
      fs::write(reshade.join(CONFIG_NAME), LEGACY_CONFIG).unwrap();
      fs::create_dir_all(&effects).unwrap();
      fs::write(effects.join("Mine.fx"), "technique Mine {}").unwrap();

      adopt(&reshade, &shaders).unwrap();

      let config = fs::read_to_string(reshade.join(CONFIG_NAME)).unwrap();
      assert_eq!(
         reshade_ini::general_value(&config, EFFECT_SEARCH_PATHS),
         Some(format!("{},{LEGACY_EFFECT_PATH}", search_paths(&shaders)))
      );
      assert_eq!(
         reshade_ini::general_value(&config, TEXTURE_SEARCH_PATHS),
         Some(search_paths(&shaders))
      );
   }

   #[test]
   fn chosen_search_paths_and_missing_files_are_left_alone() {
      let reshade = scratch("chosen");
      let shaders = reshade.join("Shaders");

      assert!(!adopt(&reshade, &shaders).unwrap());
      assert!(shaders.is_dir());

      let chosen = "[GENERAL]\nEffectSearchPaths=/Users/me/fx/**,.\\reshade-shaders\\Shaders\\**\nTextureSearchPaths=/Users/me/fx/**\n";
      fs::write(reshade.join(CONFIG_NAME), chosen).unwrap();

      assert!(!adopt(&reshade, &shaders).unwrap());
      assert_eq!(fs::read_to_string(reshade.join(CONFIG_NAME)).unwrap(), chosen);
   }
}
