use std::fs;
use std::path::{Path, PathBuf};

use serde::{Deserialize, Serialize};

use crate::macho;

pub const DYLIB_NAME: &str = "PrismShade.dylib";
const MANIFEST_NAME: &str = "manifest.json";

/// Written by `tools/psdev launcher stage` beside the bundled dylib.
#[derive(Clone, Debug, Deserialize, Serialize, PartialEq)]
pub struct RuntimeManifest {
   pub version: String,
   pub revision: String,
   pub profile: String,
   pub sha256: String,
}

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RuntimeInfo {
   pub available: bool,
   pub path: PathBuf,
   pub manifest: Option<RuntimeManifest>,
   pub architectures: Vec<String>,
}

pub fn bundled(runtime_directory: &Path) -> RuntimeInfo {
   let path = runtime_directory.join(DYLIB_NAME);
   let manifest = fs::read_to_string(runtime_directory.join(MANIFEST_NAME))
      .ok()
      .and_then(|text| serde_json::from_str(&text).ok());

   RuntimeInfo {
      available: path.is_file(),
      architectures: macho::architectures(&path),
      path,
      manifest,
   }
}

/// Copies the bundled runtime to a fixed path outside the app bundle. That
/// path stays stable wherever the app is opened from, including a translocated
/// copy. The copy is written through a temporary file and a rename, so a Roblox
/// process that still maps the previous copy keeps its own file.
pub fn stage(source: &Path, directory: &Path) -> Result<PathBuf, String> {
   let bytes = fs::read(source).map_err(|error| format!("{}: {error}", source.display()))?;
   let destination = directory.join(DYLIB_NAME);
   let is_current = fs::read(&destination)
      .map(|existing| existing == bytes)
      .unwrap_or(false);

   if is_current {
      return Ok(destination);
   }

   fs::create_dir_all(directory).map_err(|error| format!("{}: {error}", directory.display()))?;

   let partial = directory.join(format!(".{DYLIB_NAME}.partial"));
   fs::write(&partial, &bytes).map_err(|error| format!("{}: {error}", partial.display()))?;
   fs::rename(&partial, &destination).map_err(|error| format!("{}: {error}", destination.display()))?;

   Ok(destination)
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch_directory(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-runtime-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   #[test]
   fn bundled_reads_the_manifest_beside_the_dylib() {
      let root = scratch_directory("bundled");
      fs::write(root.join(DYLIB_NAME), b"dylib").unwrap();
      fs::write(
         root.join(MANIFEST_NAME),
         r#"{"version":"0.1.0","revision":"abc","profile":"strict","sha256":"00"}"#,
      )
      .unwrap();

      let info = bundled(&root);

      assert!(info.available);
      assert_eq!(info.manifest.unwrap().revision, "abc");

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_missing_runtime_is_reported_unavailable() {
      let root = scratch_directory("missing");

      let info = bundled(&root);

      assert!(!info.available);
      assert!(info.manifest.is_none());

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn stage_copies_once_and_replaces_changed_runtimes() {
      let root = scratch_directory("stage");
      let source = root.join("source.dylib");
      let staging = root.join("Runtime");
      fs::write(&source, b"first").unwrap();

      let staged = stage(&source, &staging).unwrap();
      assert_eq!(fs::read(&staged).unwrap(), b"first");

      fs::write(&source, b"second").unwrap();
      let staged = stage(&source, &staging).unwrap();
      assert_eq!(fs::read(&staged).unwrap(), b"second");
      assert!(!staging.join(format!(".{DYLIB_NAME}.partial")).exists());

      fs::remove_dir_all(root).unwrap();
   }
}
