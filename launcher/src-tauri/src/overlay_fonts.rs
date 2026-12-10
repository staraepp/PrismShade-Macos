// The overlay's typeface, Jua, is pulled from its upstream when the launcher is installed instead of
// being bundled. The launcher puts it in the fonts folder every game's overlay reads (a font the devs
// add there works the same way), and the overlay draws in Roboto, which is bundled, until it arrives.
// Each file is pinned to one commit of google/fonts and checked against its SHA-256, so what lands
// beside the overlay is exactly the font that was reviewed, whatever the network returns.

use std::fs;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};

use crate::global_log::GlobalLog;

const CURL: &str = "/usr/bin/curl";
const SHASUM: &str = "/usr/bin/shasum";
const DOWNLOAD_SECONDS: &str = "120";
const MAX_DOWNLOAD: &str = "8M";
const UPSTREAM: &str = "https://raw.githubusercontent.com/google/fonts/c6f97839901e4707d3792b1c50f3f92eb66b3d2f";

/// One file pulled into the fonts folder.
pub struct Pulled {
   /// Its path in the upstream repository.
   pub upstream: &'static str,
   /// The name it is saved under. The overlay names a font after its file, so `Jua.ttf` is "Jua".
   pub saved_as: &'static str,
   pub sha256: &'static str,
}

/// Jua is licensed under the SIL Open Font License 1.1, which asks that the licence travel with the
/// font, so it is pulled beside it.
pub const FILES: &[Pulled] = &[
   Pulled {
      upstream: "ofl/jua/Jua-Regular.ttf",
      saved_as: "Jua.ttf",
      sha256: "769677aef240bfc3b9965f2b50748075bff885e6c6992fc591a3fb268279f898",
   },
   Pulled {
      upstream: "ofl/jua/OFL.txt",
      saved_as: "Jua-OFL.txt",
      sha256: "44a7c6e4c5572392ae122d3b1d8c6ba6fd640a7797e675384585d947f2773e3c",
   },
];

/// Pulls Jua on a thread of its own, since a slow connection can take a few seconds, and notes in the
/// global log when it pulled something or could not. A launch that finds everything there says nothing.
pub fn pull_in_background(folder: PathBuf, global_log: PathBuf) {
   std::thread::spawn(move || {
      let line = match ensure(&folder) {
         Ok(pulled) if pulled.is_empty() => return,
         Ok(pulled) => format!("Pulled {} for the overlay.", pulled.join(", ")),
         Err(error) => error,
      };

      if let Ok(mut log) = GlobalLog::open(&global_log) {
         log.section(&line);
      }
   });
}

/// Pulls whatever of Jua is missing from `folder`. A file already there is never replaced, so a Jua
/// the devs placed themselves stays. Returns the names it pulled.
pub fn ensure(folder: &Path) -> Result<Vec<&'static str>, String> {
   ensure_with(folder, FILES, &download, &sha256_of)
}

fn ensure_with(
   folder: &Path,
   files: &[Pulled],
   fetch: &dyn Fn(&str, &Path) -> Result<(), String>,
   hash: &dyn Fn(&Path) -> Result<String, String>,
) -> Result<Vec<&'static str>, String> {
   let mut pulled = Vec::new();

   for file in files {
      let destination = folder.join(file.saved_as);

      if destination.exists() {
         continue;
      }

      fs::create_dir_all(folder).map_err(|error| format!("{}: {error}", folder.display()))?;

      let partial = folder.join(format!(".{}.partial", file.saved_as));
      let url = format!("{UPSTREAM}/{}", file.upstream);

      let outcome = fetch(&url, &partial).and_then(|()| {
         let actual = hash(&partial)?;

         if actual == file.sha256 {
            return Ok(());
         }

         Err(format!(
            "{} was not the expected file (SHA-256 {actual}, expected {})",
            file.saved_as, file.sha256
         ))
      });

      if let Err(error) = outcome {
         let _ = fs::remove_file(&partial);

         return Err(format!("{} could not be pulled: {error}", file.saved_as));
      }

      fs::rename(&partial, &destination).map_err(|error| format!("{}: {error}", destination.display()))?;
      pulled.push(file.saved_as);
   }

   Ok(pulled)
}

fn download(url: &str, to: &Path) -> Result<(), String> {
   let output = Command::new(CURL)
      .args([
         "--fail",
         "--silent",
         "--show-error",
         "--location",
         "--proto",
         "=https",
         "--proto-redir",
         "=https",
         "--max-time",
         DOWNLOAD_SECONDS,
         "--max-filesize",
         MAX_DOWNLOAD,
         "--output",
      ])
      .arg(to)
      .arg(url)
      .stdin(Stdio::null())
      .output()
      .map_err(|error| format!("curl could not run: {error}"))?;

   if output.status.success() {
      return Ok(());
   }

   Err(match output.status.code() {
      Some(22) => "the upstream repository has nothing at that address".to_string(),
      Some(6 | 7) => "the upstream repository could not be reached".to_string(),
      Some(28) => "the download took more than two minutes and was stopped".to_string(),
      Some(63) => "the download is larger than 8 MB".to_string(),
      Some(code) => format!("the download failed (curl exit {code})"),
      None => "the download was stopped".to_string(),
   })
}

fn sha256_of(path: &Path) -> Result<String, String> {
   let output = Command::new(SHASUM)
      .args(["-a", "256"])
      .arg(path)
      .stdin(Stdio::null())
      .output()
      .map_err(|error| format!("shasum could not run: {error}"))?;

   if !output.status.success() {
      return Err("shasum could not read the download".to_string());
   }

   String::from_utf8_lossy(&output.stdout)
      .split_whitespace()
      .next()
      .map(str::to_string)
      .ok_or_else(|| "shasum printed nothing".to_string())
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::cell::RefCell;
   use std::path::PathBuf;

   // The SHA-256 of the five bytes "hello".
   const HELLO_SHA256: &str = "2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824";

   fn scratch_directory(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-overlay-fonts-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   fn hello_file() -> Pulled {
      Pulled {
         upstream: "ofl/jua/Jua-Regular.ttf",
         saved_as: "Jua.ttf",
         sha256: HELLO_SHA256,
      }
   }

   #[test]
   fn the_pinned_files_are_named_and_hashed() {
      for file in FILES {
         assert_eq!(file.sha256.len(), 64, "{}", file.saved_as);
         assert!(file.sha256.chars().all(|c| c.is_ascii_hexdigit()), "{}", file.saved_as);
      }

      assert!(UPSTREAM.starts_with("https://"));
      assert_eq!(FILES[0].saved_as, "Jua.ttf");
   }

   #[test]
   fn a_font_that_matches_its_hash_is_saved_under_its_name() {
      let root = scratch_directory("saved");
      let folder = root.join("fonts");
      let requested = RefCell::new(Vec::new());

      let fetch = |url: &str, to: &Path| {
         requested.borrow_mut().push(url.to_string());
         fs::write(to, b"hello").map_err(|error| error.to_string())
      };

      let pulled = ensure_with(&folder, &[hello_file()], &fetch, &sha256_of).unwrap();

      assert_eq!(pulled, vec!["Jua.ttf"]);
      assert_eq!(fs::read(folder.join("Jua.ttf")).unwrap(), b"hello");
      assert!(!folder.join(".Jua.ttf.partial").exists());
      assert_eq!(requested.borrow().len(), 1);
      assert!(requested.borrow()[0].starts_with(UPSTREAM));
      assert!(requested.borrow()[0].ends_with("/ofl/jua/Jua-Regular.ttf"));

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_download_with_the_wrong_hash_is_thrown_away() {
      let root = scratch_directory("wrong");
      let folder = root.join("fonts");

      let fetch = |_: &str, to: &Path| fs::write(to, b"something else").map_err(|error| error.to_string());

      let error = ensure_with(&folder, &[hello_file()], &fetch, &sha256_of).unwrap_err();

      assert!(error.contains("not the expected file"), "{error}");
      assert!(!folder.join("Jua.ttf").exists());
      assert!(!folder.join(".Jua.ttf.partial").exists());

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_failed_download_leaves_nothing_behind() {
      let root = scratch_directory("offline");
      let folder = root.join("fonts");

      let fetch = |_: &str, to: &Path| {
         fs::write(to, b"hel").unwrap();
         Err("the upstream repository could not be reached".to_string())
      };

      let error = ensure_with(&folder, &[hello_file()], &fetch, &sha256_of).unwrap_err();

      assert!(error.starts_with("Jua.ttf could not be pulled"), "{error}");
      assert!(!folder.join("Jua.ttf").exists());
      assert!(!folder.join(".Jua.ttf.partial").exists());

      fs::remove_dir_all(root).unwrap();
   }

   // Reaches the network, so it only runs when asked: cargo test overlay_fonts -- --ignored
   #[test]
   #[ignore]
   fn the_pinned_upstream_files_download_and_match() {
      let root = scratch_directory("upstream");
      let folder = root.join("fonts");

      let pulled = ensure(&folder).unwrap();

      assert_eq!(pulled, vec!["Jua.ttf", "Jua-OFL.txt"]);
      assert!(fs::metadata(folder.join("Jua.ttf")).unwrap().len() > 1_000_000);
      assert!(ensure(&folder).unwrap().is_empty());

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_font_already_in_the_folder_is_never_replaced_or_downloaded_again() {
      let root = scratch_directory("present");
      let folder = root.join("fonts");
      fs::create_dir_all(&folder).unwrap();
      fs::write(folder.join("Jua.ttf"), b"the devs' own copy").unwrap();

      let fetch = |_: &str, _: &Path| -> Result<(), String> { panic!("nothing should be downloaded") };

      let pulled = ensure_with(&folder, &[hello_file()], &fetch, &sha256_of).unwrap();

      assert!(pulled.is_empty());
      assert_eq!(fs::read(folder.join("Jua.ttf")).unwrap(), b"the devs' own copy");

      fs::remove_dir_all(root).unwrap();
   }
}
