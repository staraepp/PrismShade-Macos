use std::collections::hash_map::DefaultHasher;
use std::fs;
use std::hash::{Hash, Hasher};
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::time::UNIX_EPOCH;

const ICON_SIZE: &str = "256";

/// Converts a bundle's `.icns` to a PNG the page can show, once per file and modification time.
/// `sips` ships with macOS, so nothing has to be bundled.
pub fn png_for(icns: &Path, cache: &Path) -> Option<PathBuf> {
   let modified = fs::metadata(icns)
      .ok()?
      .modified()
      .ok()?
      .duration_since(UNIX_EPOCH)
      .ok()?
      .as_secs();
   let mut hasher = DefaultHasher::new();

   icns.hash(&mut hasher);
   modified.hash(&mut hasher);

   let destination = cache.join(format!("{:016x}.png", hasher.finish()));

   if destination.is_file() {
      return Some(destination);
   }

   fs::create_dir_all(cache).ok()?;

   let converted = Command::new("/usr/bin/sips")
      .args(["-s", "format", "png", "-Z", ICON_SIZE])
      .arg(icns)
      .arg("--out")
      .arg(&destination)
      .stdout(Stdio::null())
      .stderr(Stdio::null())
      .status()
      .ok()?;

   (converted.success() && destination.is_file()).then_some(destination)
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn a_file_that_is_not_an_icon_gives_no_picture() {
      let root = std::env::temp_dir().join(format!("prismshade-games-icons-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);
      fs::create_dir_all(&root).unwrap();
      let broken = root.join("Broken.icns");
      fs::write(&broken, b"not an icon").unwrap();

      assert_eq!(png_for(&broken, &root.join("cache")), None);
      assert_eq!(png_for(&root.join("Missing.icns"), &root.join("cache")), None);

      fs::remove_dir_all(root).unwrap();
   }
}
