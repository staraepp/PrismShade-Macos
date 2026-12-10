use std::fs;
use std::path::{Path, PathBuf};

use serde::Serialize;

pub const APP_NAME: &str = "PrismShade Games";

/// Where the app is running from, which decides whether it offers to install itself.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Origin {
   // Opened from a mounted disk image or a quarantined download, so a copy should be installed.
   DiskImage,
   // Opened from an Applications folder.
   Installed,
   // Opened from a build folder or anywhere else; nothing to install.
   Elsewhere,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct InstallStatus {
   pub origin: Origin,
   pub version: String,
   pub installed_version: Option<String>,
   pub install_path: PathBuf,
}

/// The .app folder that holds the running executable.
pub fn bundle_of(executable: &Path) -> Option<PathBuf> {
   executable
      .ancestors()
      .find(|folder| folder.extension().is_some_and(|extension| extension == "app"))
      .map(Path::to_path_buf)
}

pub fn origin_of(bundle: Option<&Path>, home: Option<&Path>) -> Origin {
   let Some(bundle) = bundle else {
      return Origin::Elsewhere;
   };

   let on_disk_image = bundle.starts_with("/Volumes");
   let translocated = bundle.to_string_lossy().contains("/AppTranslocation/");
   let in_applications =
      bundle.starts_with("/Applications") || home.is_some_and(|home| bundle.starts_with(home.join("Applications")));

   if on_disk_image || translocated {
      Origin::DiskImage
   } else if in_applications {
      Origin::Installed
   } else {
      Origin::Elsewhere
   }
}

pub fn install_path(home: Option<&Path>) -> PathBuf {
   let shared = PathBuf::from("/Applications");
   let writable = fs::metadata(&shared)
      .map(|metadata| !metadata.permissions().readonly())
      .unwrap_or(false);

   match home {
      Some(home) if !writable => home.join("Applications"),
      _ => shared,
   }
   .join(format!("{APP_NAME}.app"))
}

pub fn bundle_version(bundle: &Path) -> Option<String> {
   let info = plist::Value::from_file(bundle.join("Contents/Info.plist")).ok()?;

   info.as_dictionary()?
      .get("CFBundleShortVersionString")
      .and_then(plist::Value::as_string)
      .map(str::to_string)
}

/// Copies the app through a sibling folder and a rename, so an interrupted install never leaves
/// half an app where the real one was.
pub fn copy_bundle(source: &Path, destination: &Path) -> Result<(), String> {
   let parent = destination
      .parent()
      .ok_or_else(|| format!("{} has no parent folder", destination.display()))?;

   fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;

   let partial = parent.join(format!(".{APP_NAME}.installing"));
   let _ = fs::remove_dir_all(&partial);

   let copied = std::process::Command::new("/usr/bin/ditto")
      .arg(source)
      .arg(&partial)
      .output()
      .map_err(|error| format!("ditto could not run: {error}"))?;

   if !copied.status.success() {
      let _ = fs::remove_dir_all(&partial);

      return Err(format!(
         "The copy to {} failed: {}",
         parent.display(),
         String::from_utf8_lossy(&copied.stderr).trim()
      ));
   }

   if destination.exists() {
      fs::remove_dir_all(destination).map_err(|error| format!("{}: {error}", destination.display()))?;
   }

   fs::rename(&partial, destination).map_err(|error| format!("{}: {error}", destination.display()))
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn the_bundle_is_the_app_folder_around_the_executable() {
      let executable = Path::new("/Volumes/PrismShade Games/PrismShade Games.app/Contents/MacOS/prismshade-games");

      assert_eq!(
         bundle_of(executable),
         Some(PathBuf::from("/Volumes/PrismShade Games/PrismShade Games.app"))
      );
      assert_eq!(bundle_of(Path::new("/tmp/out/prismshade-games")), None);
   }

   #[test]
   fn origin_tells_a_disk_image_from_an_installed_app() {
      let home = Path::new("/Users/someone");
      let from = |path: &str| origin_of(Some(Path::new(path)), Some(home));

      assert_eq!(from("/Volumes/PrismShade/PrismShade Games.app"), Origin::DiskImage);
      assert_eq!(
         from("/private/var/folders/x/AppTranslocation/ABC/d/PrismShade Games.app"),
         Origin::DiskImage
      );
      assert_eq!(from("/Applications/PrismShade Games.app"), Origin::Installed);
      assert_eq!(from("/Users/someone/Applications/PrismShade Games.app"), Origin::Installed);
      assert_eq!(from("/Users/someone/Downloads/PrismShade Games.app"), Origin::Elsewhere);
      assert_eq!(origin_of(None, Some(home)), Origin::Elsewhere);
   }

   #[test]
   fn copying_replaces_an_older_install() {
      let root = std::env::temp_dir().join(format!("prismshade-games-install-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);
      let source = root.join("source/PrismShade Games.app");
      let destination = root.join("apps/PrismShade Games.app");

      fs::create_dir_all(source.join("Contents")).unwrap();
      fs::write(source.join("Contents/marker"), b"new").unwrap();
      fs::create_dir_all(destination.join("Contents")).unwrap();
      fs::write(destination.join("Contents/marker"), b"old").unwrap();
      fs::write(destination.join("Contents/stale"), b"old only").unwrap();

      copy_bundle(&source, &destination).unwrap();

      assert_eq!(fs::read(destination.join("Contents/marker")).unwrap(), b"new");
      assert!(!destination.join("Contents/stale").exists());
      assert!(!root.join("apps/.PrismShade Games.installing").exists());

      fs::remove_dir_all(root).unwrap();
   }
}
