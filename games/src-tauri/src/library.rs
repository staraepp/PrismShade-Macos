use std::fs;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

/// What the library remembers about a game. The path to the app is the game's identity.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase", default)]
pub struct Entry {
   pub path: PathBuf,
   pub added_at: u64,
   pub last_played: Option<u64>,
   pub favorite: bool,
   // The variable a store launcher hands to the process that renders, by name only.
   pub handoff_env: Option<String>,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize, Deserialize)]
#[serde(default)]
pub struct Library {
   pub games: Vec<Entry>,
}

pub fn now() -> u64 {
   SystemTime::now()
      .duration_since(UNIX_EPOCH)
      .map(|elapsed| elapsed.as_secs())
      .unwrap_or(0)
}

impl Library {
   pub fn load(file: &Path) -> Library {
      fs::read(file)
         .ok()
         .and_then(|bytes| serde_json::from_slice(&bytes).ok())
         .unwrap_or_default()
   }

   /// Written through a temporary file and a rename, so a crash never leaves half a library.
   pub fn save(&self, file: &Path) -> Result<(), String> {
      if let Some(directory) = file.parent() {
         fs::create_dir_all(directory).map_err(|error| format!("{}: {error}", directory.display()))?;
      }

      let partial = file.with_extension("json.partial");
      let bytes = serde_json::to_vec_pretty(self).map_err(|error| error.to_string())?;

      fs::write(&partial, bytes).map_err(|error| format!("{}: {error}", partial.display()))?;
      fs::rename(&partial, file).map_err(|error| format!("{}: {error}", file.display()))
   }

   pub fn add(&mut self, path: &Path, added_at: u64) -> bool {
      if self.games.iter().any(|entry| entry.path == path) {
         return false;
      }

      self.games.push(Entry {
         path: path.to_path_buf(),
         added_at,
         ..Entry::default()
      });

      true
   }

   pub fn remove(&mut self, path: &Path) {
      self.games.retain(|entry| entry.path != path);
   }

   pub fn entry_mut(&mut self, path: &Path) -> Option<&mut Entry> {
      self.games.iter_mut().find(|entry| entry.path == path)
   }
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let root = std::env::temp_dir().join(format!("prismshade-games-library-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);
      fs::create_dir_all(&root).unwrap();
      root
   }

   #[test]
   fn a_game_is_added_once_and_removed() {
      let mut library = Library::default();

      assert!(library.add(Path::new("/Applications/A.app"), 10));
      assert!(!library.add(Path::new("/Applications/A.app"), 20));
      assert_eq!(library.games.len(), 1);
      assert_eq!(library.games[0].added_at, 10);

      library.remove(Path::new("/Applications/A.app"));

      assert!(library.games.is_empty());
   }

   #[test]
   fn the_library_survives_a_save_and_a_load() {
      let root = scratch("roundtrip");
      let file = root.join("Library.json");
      let mut library = Library::default();

      library.add(Path::new("/Applications/A.app"), 10);
      library.entry_mut(Path::new("/Applications/A.app")).unwrap().favorite = true;
      library.save(&file).unwrap();

      assert_eq!(Library::load(&file), library);
      assert!(!root.join("Library.json.partial").exists());

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_missing_or_damaged_file_gives_an_empty_library() {
      let root = scratch("damaged");
      let file = root.join("Library.json");

      assert_eq!(Library::load(&file), Library::default());

      fs::write(&file, b"{not json").unwrap();

      assert_eq!(Library::load(&file), Library::default());

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn an_older_file_with_fewer_fields_still_loads() {
      let root = scratch("older");
      let file = root.join("Library.json");

      fs::write(&file, br#"{"games":[{"path":"/Applications/A.app"}]}"#).unwrap();

      let library = Library::load(&file);

      assert_eq!(library.games.len(), 1);
      assert!(!library.games[0].favorite);

      fs::remove_dir_all(root).unwrap();
   }
}
