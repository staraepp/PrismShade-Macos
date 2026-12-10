use std::path::{Path, PathBuf};

/// The few facts the library shows about a game before it is inspected, read straight from the
/// bundle's Info.plist.
#[derive(Clone, Debug, PartialEq)]
pub struct BundleInfo {
   pub name: String,
   pub executable: PathBuf,
   pub icon_file: Option<PathBuf>,
   pub category: Option<String>,
}

pub fn read(app: &Path) -> Option<BundleInfo> {
   let info = plist::Value::from_file(app.join("Contents/Info.plist")).ok()?;
   let info = info.as_dictionary()?;
   let text = |key: &str| info.get(key).and_then(plist::Value::as_string).map(str::to_string);

   let fallback_name = app.file_stem()?.to_string_lossy().to_string();
   let name = text("CFBundleDisplayName")
      .or_else(|| text("CFBundleName"))
      .unwrap_or(fallback_name);
   let executable = app
      .join("Contents/MacOS")
      .join(text("CFBundleExecutable").unwrap_or_else(|| name.clone()));
   let icon_file = text("CFBundleIconFile").and_then(|file| icon_path(app, &file));

   Some(BundleInfo {
      name,
      executable,
      icon_file,
      category: text("LSApplicationCategoryType"),
   })
}

fn icon_path(app: &Path, file: &str) -> Option<PathBuf> {
   let resources = app.join("Contents/Resources");
   let named = resources.join(file);
   let with_extension = resources.join(format!("{file}.icns"));

   [named, with_extension]
      .into_iter()
      .find(|candidate| candidate.extension().is_some_and(|extension| extension == "icns") && candidate.is_file())
}

pub fn is_game_category(category: &str) -> bool {
   category.starts_with("public.app-category.") && category.ends_with("games")
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::fs;

   fn bundle(name: &str, plist_body: &str) -> PathBuf {
      let root = std::env::temp_dir().join(format!("prismshade-games-bundle-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);
      let app = root.join("Some Game.app");
      fs::create_dir_all(app.join("Contents/Resources")).unwrap();
      fs::write(
         app.join("Contents/Info.plist"),
         format!(
            "<?xml version=\"1.0\" encoding=\"UTF-8\"?><plist version=\"1.0\"><dict>{plist_body}</dict></plist>"
         ),
      )
      .unwrap();
      app
   }

   #[test]
   fn reads_name_executable_icon_and_category() {
      let app = bundle(
         "full",
         "<key>CFBundleName</key><string>Some Game</string>\
          <key>CFBundleExecutable</key><string>somegame</string>\
          <key>CFBundleIconFile</key><string>AppIcon</string>\
          <key>LSApplicationCategoryType</key><string>public.app-category.action-games</string>",
      );
      fs::write(app.join("Contents/Resources/AppIcon.icns"), b"icns").unwrap();

      let info = read(&app).unwrap();

      assert_eq!(info.name, "Some Game");
      assert_eq!(info.executable, app.join("Contents/MacOS/somegame"));
      assert_eq!(info.icon_file, Some(app.join("Contents/Resources/AppIcon.icns")));
      assert!(is_game_category(info.category.as_deref().unwrap()));

      fs::remove_dir_all(app.parent().unwrap()).unwrap();
   }

   #[test]
   fn a_bundle_without_names_falls_back_to_its_folder_name() {
      let app = bundle("bare", "");

      let info = read(&app).unwrap();

      assert_eq!(info.name, "Some Game");
      assert_eq!(info.icon_file, None);

      fs::remove_dir_all(app.parent().unwrap()).unwrap();
   }

   #[test]
   fn only_games_categories_count() {
      assert!(is_game_category("public.app-category.games"));
      assert!(is_game_category("public.app-category.role-playing-games"));
      assert!(!is_game_category("public.app-category.productivity"));
      assert!(!is_game_category("games"));
   }

   #[test]
   fn a_folder_without_an_info_plist_is_not_a_bundle() {
      assert_eq!(read(Path::new("/nonexistent/Nothing.app")), None);
   }
}
