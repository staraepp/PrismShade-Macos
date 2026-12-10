// A video file the devs pick for the launcher's background, copied in beside
// the launcher's other picked files. The window plays it through Tauri's asset
// protocol, which is allowed to read this one file and nothing else.

use std::fs;
use std::path::{Path, PathBuf};
use std::time::UNIX_EPOCH;

use serde::Serialize;

const STEM: &str = "video";
const MAXIMUM_BYTES: u64 = 1024 * 1024 * 1024;
// What WebKit plays on every Mac the launcher supports (macOS 14 and later).
const EXTENSIONS: [&str; 4] = ["mp4", "m4v", "mov", "webm"];

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct VideoFile {
   pub path: PathBuf,
   /// When the copy was made, in milliseconds since 1970, so a replacement
   /// with the same name still loads again.
   pub modified: u64,
}

fn extension_of(path: &Path) -> String {
   path
      .extension()
      .and_then(|extension| extension.to_str())
      .unwrap_or_default()
      .to_ascii_lowercase()
}

fn is_stored_video(path: &Path) -> bool {
   let has_stem = path.file_stem().is_some_and(|stem| stem == STEM);

   has_stem && EXTENSIONS.contains(&extension_of(path).as_str())
}

fn stored_paths(folder: &Path) -> Vec<PathBuf> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };

   entries
      .flatten()
      .map(|entry| entry.path())
      .filter(|path| is_stored_video(path))
      .collect()
}

fn video_file(path: PathBuf) -> Option<VideoFile> {
   let modified = fs::metadata(&path).ok()?.modified().ok()?;
   let milliseconds = modified.duration_since(UNIX_EPOCH).ok()?.as_millis();

   Some(VideoFile {
      path,
      modified: u64::try_from(milliseconds).unwrap_or(u64::MAX),
   })
}

/// The video in use, if one was picked.
pub fn stored(folder: &Path) -> Option<VideoFile> {
   stored_paths(folder).into_iter().next().and_then(video_file)
}

/// Copies a picked video in, replacing the previous one. The copy is written
/// beside it first, so a failed copy leaves the previous video in place.
pub fn import(folder: &Path, source: &Path) -> Result<VideoFile, String> {
   let extension = extension_of(source);

   if !EXTENSIONS.contains(&extension.as_str()) {
      return Err("Choose an MP4, MOV, M4V or WebM video.".to_string());
   }

   let size = fs::metadata(source)
      .map_err(|error| format!("{}: {error}", source.display()))?
      .len();

   if size > MAXIMUM_BYTES {
      return Err("That video is larger than 1 GB. Choose a shorter or smaller copy of it.".to_string());
   }

   fs::create_dir_all(folder).map_err(|error| format!("{}: {error}", folder.display()))?;

   let partial = folder.join(format!(".{STEM}.partial"));
   let destination = folder.join(format!("{STEM}.{extension}"));

   if let Err(error) = fs::copy(source, &partial) {
      let _ = fs::remove_file(&partial);

      return Err(format!("{}: {error}", source.display()));
   }

   for previous in stored_paths(folder) {
      fs::remove_file(&previous).map_err(|error| format!("{}: {error}", previous.display()))?;
   }

   fs::rename(&partial, &destination).map_err(|error| format!("{}: {error}", destination.display()))?;

   video_file(destination).ok_or_else(|| "The video was copied but can't be read back.".to_string())
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-video-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();

      folder
   }

   #[test]
   fn a_video_is_copied_in_and_replaces_the_previous_one() {
      let folder = scratch("replace");
      let stored_folder = folder.join("Launcher");
      let first = folder.join("Clip.MOV");
      let second = folder.join("loop.webm");
      fs::write(&first, b"first").unwrap();
      fs::write(&second, b"second").unwrap();

      assert_eq!(stored(&stored_folder), None);

      let imported = import(&stored_folder, &first).unwrap();
      assert_eq!(imported.path, stored_folder.join("video.mov"));
      assert_eq!(fs::read(&imported.path).unwrap(), b"first");
      assert_eq!(stored(&stored_folder), Some(imported));

      let replaced = import(&stored_folder, &second).unwrap();
      assert_eq!(replaced.path, stored_folder.join("video.webm"));
      assert!(!stored_folder.join("video.mov").exists());
      assert!(!stored_folder.join(".video.partial").exists());
      assert_eq!(stored(&stored_folder), Some(replaced));

      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn other_files_and_types_are_refused_or_left_alone() {
      let folder = scratch("refuse");
      let stored_folder = folder.join("Launcher");
      let picture = folder.join("video.png");
      let video = folder.join("clip.mp4");
      fs::write(&picture, b"png").unwrap();
      fs::write(&video, b"mp4").unwrap();

      assert!(import(&stored_folder, &picture).unwrap_err().contains("MP4, MOV, M4V or WebM"));
      assert!(import(&stored_folder, &folder.join("missing.mp4")).is_err());

      fs::create_dir_all(&stored_folder).unwrap();
      fs::write(stored_folder.join("background.png"), b"picture").unwrap();
      import(&stored_folder, &video).unwrap();

      assert_eq!(fs::read(stored_folder.join("background.png")).unwrap(), b"picture");

      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn a_failed_copy_keeps_the_previous_video() {
      let folder = scratch("keep");
      let stored_folder = folder.join("Launcher");
      let first = folder.join("first.mp4");
      fs::write(&first, b"first").unwrap();
      let kept = import(&stored_folder, &first).unwrap();

      assert!(import(&stored_folder, &folder.join("gone.mov")).is_err());
      assert_eq!(stored(&stored_folder), Some(kept));
      assert!(!stored_folder.join(".video.partial").exists());

      let _ = fs::remove_dir_all(&folder);
   }
}
