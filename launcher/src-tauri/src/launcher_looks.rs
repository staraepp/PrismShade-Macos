// Shareable launcher looks: the Appearance choices, and the pictures they
// use, in one file someone else can open. Fonts stay out because most font
// licenses don't allow passing the file on.

use std::collections::BTreeMap;
use std::fs;
use std::path::Path;

use serde::Serialize;
use serde_json::{json, Map, Value};

use crate::launcher_assets::{self, AssetKind};

pub const LOOK_EXTENSION: &str = "prismshade-look";
const LOOK_FORMAT: &str = "prismshade-look";
const LOOK_VERSION: u64 = 1;
// Three pictures of at most 25 MB each, as base64.
const MAXIMUM_LOOK_BYTES: u64 = 110 * 1024 * 1024;

// Each shared picture, with the Appearance choice that uses it.
const SHARED_PICTURES: [(AssetKind, &str, &str); 3] = [
   (AssetKind::Background, "background", "image"),
   (AssetKind::Logo, "logo", "custom"),
   (AssetKind::Cursor, "cursor", "custom"),
];

#[derive(Debug, Serialize)]
pub struct OpenedLook {
   look: Map<String, Value>,
   assets: BTreeMap<&'static str, String>,
}

/// Writes `look`, and each picture it uses, to `destination`.
pub fn export(assets: &Path, destination: &Path, look: Map<String, Value>) -> Result<(), String> {
   let has_look_extension = destination
      .extension()
      .is_some_and(|extension| extension == LOOK_EXTENSION);

   if !has_look_extension {
      return Err(format!("Save the look as a .{LOOK_EXTENSION} file."));
   }

   let mut pictures = Map::new();

   for (kind, choice, uses_picture) in SHARED_PICTURES {
      let is_used = look.get(choice).is_some_and(|value| value == uses_picture);

      if let Some(url) = is_used.then(|| launcher_assets::read(assets, kind)).flatten() {
         pictures.insert(kind.name().to_string(), Value::String(url));
      }
   }

   let file = json!({
      "format": LOOK_FORMAT,
      "version": LOOK_VERSION,
      "look": look,
      "assets": pictures,
   });

   fs::write(destination, file.to_string()).map_err(|error| format!("{}: {error}", destination.display()))
}

/// Reads a look file and stores the pictures it carries. The choices come
/// back as written; the interface checks each one before using it.
pub fn open(assets: &Path, source: &Path) -> Result<OpenedLook, String> {
   let not_a_look = || "That file isn't a PrismShade look.".to_string();
   let size = fs::metadata(source).map(|metadata| metadata.len()).unwrap_or(0);

   if size > MAXIMUM_LOOK_BYTES {
      return Err("That look is larger than PrismShade opens.".to_string());
   }

   let text = fs::read_to_string(source).map_err(|_| not_a_look())?;
   let file: Value = serde_json::from_str(&text).map_err(|_| not_a_look())?;

   if file["format"] != LOOK_FORMAT {
      return Err(not_a_look());
   }

   let version = file["version"].as_u64().ok_or_else(not_a_look)?;

   if version > LOOK_VERSION {
      return Err("That look comes from a newer PrismShade. Update PrismShade to open it.".to_string());
   }

   let look = file["look"].as_object().cloned().ok_or_else(not_a_look)?;
   let mut carried = Vec::new();

   // Every picture is checked before any is stored, so a look that is refused
   // leaves the current pictures as they were.
   for (kind, _, _) in SHARED_PICTURES {
      if let Some(url) = file["assets"][kind.name()].as_str() {
         carried.push((kind.name(), launcher_assets::check_data_url(kind, url)?));
      }
   }

   let mut stored = BTreeMap::new();

   for (name, picture) in carried {
      stored.insert(name, launcher_assets::store_carried(assets, &picture)?);
   }

   Ok(OpenedLook { look, assets: stored })
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> std::path::PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-looks-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   #[test]
   fn a_look_carries_only_the_pictures_it_uses() {
      let folder = scratch("round-trip");
      let mine = folder.join("Mine");
      let theirs = folder.join("Theirs");
      let file = folder.join("Sunset.prismshade-look");

      fs::create_dir_all(&mine).unwrap();
      fs::write(folder.join("sky.png"), b"png").unwrap();
      fs::write(folder.join("me.png"), b"logo").unwrap();
      launcher_assets::import(&mine, AssetKind::Background, &folder.join("sky.png")).unwrap();
      launcher_assets::import(&mine, AssetKind::Logo, &folder.join("me.png")).unwrap();

      let look = json!({ "theme": "light", "background": "image", "logo": "default" });

      export(&mine, &file, look.as_object().unwrap().clone()).unwrap();

      let opened = open(&theirs, &file).unwrap();

      assert_eq!(Value::Object(opened.look), look);
      assert_eq!(
         opened.assets.keys().copied().collect::<Vec<_>>(),
         vec!["background"]
      );
      assert_eq!(
         launcher_assets::read(&theirs, AssetKind::Background).as_deref(),
         Some("data:image/png;base64,cG5n")
      );
      assert!(launcher_assets::read(&theirs, AssetKind::Logo).is_none());
   }

   #[test]
   fn a_look_with_one_unusable_picture_changes_none() {
      let folder = scratch("unusable");
      let mine = folder.join("Mine");
      let file = folder.join("Mixed.prismshade-look");

      fs::create_dir_all(&mine).unwrap();
      fs::write(folder.join("own.png"), b"own").unwrap();
      launcher_assets::import(&mine, AssetKind::Background, &folder.join("own.png")).unwrap();
      fs::write(
         &file,
         r#"{"format":"prismshade-look","version":1,"look":{},"assets":{
            "background":"data:image/png;base64,bmV3","logo":"data:image/svg+xml;base64,PHN2Zz4="}}"#,
      )
      .unwrap();

      assert!(open(&mine, &file).is_err());
      assert_eq!(
         launcher_assets::read(&mine, AssetKind::Background).as_deref(),
         Some("data:image/png;base64,b3du")
      );
      assert!(launcher_assets::read(&mine, AssetKind::Logo).is_none());
   }

   #[test]
   fn other_files_and_newer_looks_are_refused() {
      let folder = scratch("refused");
      let not_json = folder.join("a.prismshade-look");
      let newer = folder.join("b.prismshade-look");

      fs::write(&not_json, "hello").unwrap();
      fs::write(&newer, r#"{"format":"prismshade-look","version":9,"look":{}}"#).unwrap();

      assert!(open(&folder, &not_json).is_err());
      assert!(open(&folder, &newer).unwrap_err().contains("newer"));
      assert!(export(&folder, &folder.join("look.json"), Map::new()).is_err());
   }
}
