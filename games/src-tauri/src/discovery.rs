use std::fs;
use std::path::{Path, PathBuf};

use crate::bundle;

const MAXIMUM_DEPTH: usize = 3;

/// Folders a game store keeps its games in, relative to the home folder.
const HOME_STORE_FOLDERS: [&str; 2] = [
   "Library/Application Support/Steam/steamapps/common",
   "Applications",
];

const SHARED_STORE_FOLDERS: [&str; 2] = ["/Applications", "/Users/Shared/Epic Games"];

pub fn roots(home: Option<&Path>) -> Vec<PathBuf> {
   let mut roots: Vec<PathBuf> = SHARED_STORE_FOLDERS.iter().map(PathBuf::from).collect();

   if let Some(home) = home {
      roots.extend(HOME_STORE_FOLDERS.iter().map(|folder| home.join(folder)));
   }

   roots
}

/// A game found on disk: the folders searched hold many apps that are not games, so a bundle
/// counts only when it says it is one or sits in a store's game folder.
pub fn scan(roots: &[PathBuf]) -> Vec<PathBuf> {
   let mut found = Vec::new();

   for root in roots {
      let in_store_folder = is_store_folder(root);

      visit(root, 0, in_store_folder, &mut found);
   }

   found.sort();
   found.dedup();
   found
}

/// Folders the devs picked themselves: every app inside is offered, as in a store's game folder.
pub fn scan_chosen(folders: &[PathBuf]) -> Vec<PathBuf> {
   let mut found = Vec::new();

   for folder in folders {
      visit(folder, 0, true, &mut found);
   }

   found
}

fn is_store_folder(root: &Path) -> bool {
   root.ends_with("steamapps/common") || root.ends_with("Epic Games")
}

fn visit(folder: &Path, depth: usize, in_store_folder: bool, found: &mut Vec<PathBuf>) {
   let Ok(entries) = fs::read_dir(folder) else {
      return;
   };

   for entry in entries.flatten() {
      let path = entry.path();
      let is_app = path.extension().is_some_and(|extension| extension == "app");

      if is_app {
         if is_candidate(&path, in_store_folder) {
            found.push(path);
         }

         continue;
      }

      let is_folder = entry.file_type().map(|kind| kind.is_dir()).unwrap_or(false);

      if is_folder && depth + 1 < MAXIMUM_DEPTH {
         visit(&path, depth + 1, in_store_folder, found);
      }
   }
}

fn is_candidate(app: &Path, in_store_folder: bool) -> bool {
   let Some(info) = bundle::read(app) else {
      return false;
   };
   let says_game = info
      .category
      .as_deref()
      .is_some_and(bundle::is_game_category);
   let is_launcher = app.starts_with("/System") || info.name == "Steam" || info.name == "Epic Games Launcher";

   (says_game || in_store_folder) && !is_launcher
}

#[cfg(test)]
mod tests {
   use super::*;

   fn make_app(parent: &Path, name: &str, category: Option<&str>) -> PathBuf {
      let app = parent.join(format!("{name}.app"));
      fs::create_dir_all(app.join("Contents")).unwrap();
      let category = category
         .map(|value| format!("<key>LSApplicationCategoryType</key><string>{value}</string>"))
         .unwrap_or_default();
      fs::write(
         app.join("Contents/Info.plist"),
         format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>\
             <key>CFBundleName</key><string>{name}</string>{category}</dict></plist>"
         ),
      )
      .unwrap();
      app
   }

   fn scratch(name: &str) -> PathBuf {
      let root = std::env::temp_dir().join(format!("prismshade-games-scan-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);
      fs::create_dir_all(&root).unwrap();
      root
   }

   #[test]
   fn only_apps_that_say_they_are_games_are_found_in_a_general_folder() {
      let root = scratch("general");
      let game = make_app(&root, "Fun Game", Some("public.app-category.action-games"));
      make_app(&root, "Text Editor", Some("public.app-category.productivity"));
      make_app(&root, "Mystery", None);

      assert_eq!(scan(std::slice::from_ref(&root)), vec![game]);

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn every_app_in_a_steam_game_folder_counts() {
      let root = scratch("steam").join("steamapps/common");
      let game_folder = root.join("Some Game");
      fs::create_dir_all(&game_folder).unwrap();
      let game = make_app(&game_folder, "Some Game", None);

      assert_eq!(scan(std::slice::from_ref(&root)), vec![game]);

      fs::remove_dir_all(root.parent().unwrap().parent().unwrap()).unwrap();
   }

   #[test]
   fn search_stops_at_a_modest_depth() {
      let root = scratch("deep");
      let deep = root.join("a/b/c/d");
      fs::create_dir_all(&deep).unwrap();
      make_app(&deep, "Hidden", Some("public.app-category.games"));

      assert!(scan(std::slice::from_ref(&root)).is_empty());

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_missing_folder_is_skipped() {
      assert!(scan(&[PathBuf::from("/nonexistent/folder")]).is_empty());
   }
}
