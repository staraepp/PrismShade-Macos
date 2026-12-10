use std::fs;
use std::io;
use std::path::{Path, PathBuf};

use base64::Engine;
use serde::Deserialize;

const MAXIMUM_BYTES: u64 = 25 * 1024 * 1024;

/// Files the devs pick to customize the launcher window itself.
#[derive(Clone, Copy, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "camelCase")]
pub enum AssetKind {
   Background,
   Logo,
   Font,
   Cursor,
}

impl AssetKind {
   pub fn name(self) -> &'static str {
      match self {
         AssetKind::Background => "background",
         AssetKind::Logo => "logo",
         AssetKind::Font => "font",
         AssetKind::Cursor => "cursor",
      }
   }

   fn accepts(self, extension: &str) -> bool {
      match self {
         AssetKind::Background | AssetKind::Logo => {
            matches!(extension, "png" | "jpg" | "jpeg" | "gif" | "webp")
         }
         AssetKind::Cursor => matches!(extension, "png"),
         AssetKind::Font => matches!(extension, "ttf" | "otf" | "woff" | "woff2"),
      }
   }
}

fn mime_type(extension: &str) -> &'static str {
   match extension {
      "png" => "image/png",
      "jpg" | "jpeg" => "image/jpeg",
      "gif" => "image/gif",
      "webp" => "image/webp",
      "ttf" => "font/ttf",
      "otf" => "font/otf",
      "woff" => "font/woff",
      "woff2" => "font/woff2",
      _ => "application/octet-stream",
   }
}

fn stored(folder: &Path, kind: AssetKind) -> Option<PathBuf> {
   stored_paths(folder, kind).into_iter().next()
}

fn stored_paths(folder: &Path, kind: AssetKind) -> Vec<PathBuf> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };

   entries
      .flatten()
      .map(|entry| entry.path())
      .filter(|path| path.file_stem().is_some_and(|stem| stem == kind.name()))
      .collect()
}

fn extension_of(path: &Path) -> String {
   path
      .extension()
      .and_then(|extension| extension.to_str())
      .unwrap_or_default()
      .to_ascii_lowercase()
}

/// Copies a picked file in, replacing the previous one of the same kind, and
/// returns it as a data URL.
pub fn import(folder: &Path, kind: AssetKind, source: &Path) -> Result<String, String> {
   let extension = extension_of(source);

   if !kind.accepts(&extension) {
      return Err(
         match kind {
            AssetKind::Font => "Choose a .ttf, .otf, .woff or .woff2 font.",
            AssetKind::Cursor => "Choose a .png image for the cursor.",
            AssetKind::Background | AssetKind::Logo => "Choose a PNG, JPEG, GIF or WebP image.",
         }
         .to_string(),
      );
   }

   let size = fs::metadata(source).map(|metadata| metadata.len()).unwrap_or(0);

   if size > MAXIMUM_BYTES {
      return Err("That file is larger than 25 MB.".to_string());
   }

   let bytes = fs::read(source).map_err(|error| format!("{}: {error}", source.display()))?;

   store(folder, kind, &extension, &bytes)
}

/// A file carried in a data URL, checked but not stored yet.
pub struct CarriedFile {
   kind: AssetKind,
   extension: &'static str,
   bytes: Vec<u8>,
}

/// Checks a file carried in a data URL, as a shared look does. The type must
/// be one `kind` accepts and the file no larger than a picked one may be.
pub fn check_data_url(kind: AssetKind, url: &str) -> Result<CarriedFile, String> {
   let invalid = || format!("The look's {} isn't a picture PrismShade can use.", kind.name());
   let (header, payload) = url
      .strip_prefix("data:")
      .and_then(|rest| rest.split_once(";base64,"))
      .ok_or_else(invalid)?;
   let extension = extension_of_mime(header).ok_or_else(invalid)?;

   if !kind.accepts(extension) {
      return Err(invalid());
   }

   let bytes = base64::engine::general_purpose::STANDARD
      .decode(payload)
      .map_err(|_| invalid())?;

   if bytes.len() as u64 > MAXIMUM_BYTES {
      return Err(format!("The look's {} is larger than 25 MB.", kind.name()));
   }

   Ok(CarriedFile {
      kind,
      extension,
      bytes,
   })
}

/// Stores a checked file, replacing the previous one of the same kind, and
/// returns it as a data URL.
pub fn store_carried(folder: &Path, file: &CarriedFile) -> Result<String, String> {
   store(folder, file.kind, file.extension, &file.bytes)
}

fn store(folder: &Path, kind: AssetKind, extension: &str, bytes: &[u8]) -> Result<String, String> {
   store_with(folder, kind, extension, bytes, |path, bytes| {
      fs::write(path, bytes)
   })
}

// The new file is written beside the old one and renamed into place, so a failed
// write leaves the previous file of its kind as it was; one under another
// extension goes only once the new one is in.
fn store_with(
   folder: &Path,
   kind: AssetKind,
   extension: &str,
   bytes: &[u8],
   write: impl FnOnce(&Path, &[u8]) -> io::Result<()>,
) -> Result<String, String> {
   fs::create_dir_all(folder).map_err(|error| format!("{}: {error}", folder.display()))?;

   let destination = folder.join(format!("{}.{extension}", kind.name()));
   let partial = folder.join(format!(".{}.partial", kind.name()));
   let written = write(&partial, bytes).and_then(|_| fs::rename(&partial, &destination));

   if let Err(error) = written {
      let _ = fs::remove_file(&partial);

      return Err(format!("{}: {error}", destination.display()));
   }

   for previous in stored_paths(folder, kind)
      .into_iter()
      .filter(|path| *path != destination)
   {
      fs::remove_file(&previous).map_err(|error| format!("{}: {error}", previous.display()))?;
   }

   Ok(data_url(extension, bytes))
}

fn extension_of_mime(mime: &str) -> Option<&'static str> {
   match mime {
      "image/png" => Some("png"),
      "image/jpeg" => Some("jpg"),
      "image/gif" => Some("gif"),
      "image/webp" => Some("webp"),
      _ => None,
   }
}

pub fn read(folder: &Path, kind: AssetKind) -> Option<String> {
   file_as_data_url(&stored(folder, kind)?)
}

pub fn clear(folder: &Path, kind: AssetKind) -> Result<(), String> {
   match stored(folder, kind) {
      Some(path) => fs::remove_file(&path).map_err(|error| format!("{}: {error}", path.display())),
      None => Ok(()),
   }
}

pub fn file_as_data_url(path: &Path) -> Option<String> {
   let bytes = fs::read(path).ok()?;

   Some(data_url(&extension_of(path), &bytes))
}

fn data_url(extension: &str, bytes: &[u8]) -> String {
   let encoded = base64::engine::general_purpose::STANDARD.encode(bytes);

   format!("data:{};base64,{encoded}", mime_type(extension))
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-assets-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      folder
   }

   fn names_in(folder: &Path) -> Vec<String> {
      let mut names: Vec<String> = fs::read_dir(folder)
         .unwrap()
         .flatten()
         .map(|entry| entry.file_name().to_string_lossy().into_owned())
         .collect();

      names.sort_unstable();
      names
   }

   fn disk_full(path: &Path, bytes: &[u8]) -> io::Result<()> {
      fs::write(path, &bytes[..bytes.len() / 2])?;
      Err(io::Error::other("no space left on device"))
   }

   #[test]
   fn a_failed_write_keeps_the_previous_asset() {
      let folder = scratch("failed-write");

      store(&folder, AssetKind::Logo, "png", b"old logo").unwrap();

      let previous = read(&folder, AssetKind::Logo);

      assert!(store_with(&folder, AssetKind::Logo, "jpg", b"new logo", disk_full).is_err());
      assert_eq!(read(&folder, AssetKind::Logo), previous);
      assert_eq!(names_in(&folder), ["logo.png"]);
      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn a_replaced_asset_leaves_no_other_file_of_its_kind() {
      let folder = scratch("replaced");

      store(&folder, AssetKind::Background, "png", b"png").unwrap();
      store(&folder, AssetKind::Logo, "png", b"logo").unwrap();
      store(&folder, AssetKind::Background, "webp", b"webp").unwrap();

      assert_eq!(names_in(&folder), ["background.webp", "logo.png"]);
      assert_eq!(
         read(&folder, AssetKind::Background).as_deref(),
         Some("data:image/webp;base64,d2VicA==")
      );
      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn assets_are_imported_replaced_and_cleared() {
      let folder = std::env::temp_dir().join(format!("prismshade-assets-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();

      let jpeg = folder.join("photo.JPG");
      let png = folder.join("photo.png");
      fs::write(&jpeg, b"jpeg").unwrap();
      fs::write(&png, b"png").unwrap();

      let stored_folder = folder.join("Launcher");

      assert_eq!(
         import(&stored_folder, AssetKind::Background, &jpeg).unwrap(),
         "data:image/jpeg;base64,anBlZw=="
      );
      import(&stored_folder, AssetKind::Background, &png).unwrap();
      assert_eq!(
         read(&stored_folder, AssetKind::Background).as_deref(),
         Some("data:image/png;base64,cG5n")
      );
      assert!(import(&stored_folder, AssetKind::Cursor, &jpeg).is_err());

      clear(&stored_folder, AssetKind::Background).unwrap();
      assert!(read(&stored_folder, AssetKind::Background).is_none());

      let carried = check_data_url(AssetKind::Logo, "data:image/png;base64,cG5n").unwrap();

      assert!(!stored_folder.join("logo.png").exists());
      assert_eq!(
         store_carried(&stored_folder, &carried).unwrap(),
         "data:image/png;base64,cG5n"
      );
      assert!(stored_folder.join("logo.png").is_file());
      assert!(check_data_url(AssetKind::Cursor, "data:image/jpeg;base64,anBlZw==").is_err());
      assert!(check_data_url(AssetKind::Logo, "data:text/html;base64,PGh0bWw+").is_err());
      assert!(check_data_url(AssetKind::Logo, "https://example.com/logo.png").is_err());
   }
}
