//! The one running launcher. Every launcher shares the staged runtime, the shaders folder
//! and the backups that a rollback or an import moves, with locks that only hold inside a
//! process, so a second launcher would interleave its own transactions with the first's.

use std::fs::{self, File, OpenOptions, TryLockError};
use std::io;
use std::path::Path;

/// Holds the place of the only running launcher for as long as it lives.
pub struct InstanceLock {
   _file: File,
}

pub enum Claim {
   Held(InstanceLock),
   /// Another launcher holds it.
   Taken,
}

pub fn claim(path: &Path) -> io::Result<Claim> {
   if let Some(folder) = path.parent() {
      fs::create_dir_all(folder)?;
   }

   let file = OpenOptions::new()
      .create(true)
      .read(true)
      .write(true)
      .truncate(false)
      .open(path)?;

   match file.try_lock() {
      Ok(()) => Ok(Claim::Held(InstanceLock { _file: file })),
      Err(TryLockError::WouldBlock) => Ok(Claim::Taken),
      Err(TryLockError::Error(error)) => Err(error),
   }
}

#[cfg(test)]
mod tests {
   use super::*;

   fn lock_path(name: &str) -> std::path::PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-instance-{name}-{}", std::process::id()));

      let _ = fs::remove_dir_all(&folder);

      folder.join("launcher.lock")
   }

   #[test]
   fn the_first_launcher_holds_the_lock() {
      let path = lock_path("first");

      assert!(matches!(claim(&path), Ok(Claim::Held(_))));

      let _ = fs::remove_dir_all(path.parent().unwrap());
   }

   #[test]
   fn a_second_launcher_is_told_the_lock_is_taken() {
      let path = lock_path("second");
      let first = claim(&path).unwrap();

      assert!(matches!(claim(&path), Ok(Claim::Taken)));

      drop(first);
      let _ = fs::remove_dir_all(path.parent().unwrap());
   }

   #[test]
   fn the_lock_is_free_again_once_its_launcher_is_gone() {
      let path = lock_path("released");
      let first = claim(&path).unwrap();

      drop(first);

      assert!(matches!(claim(&path), Ok(Claim::Held(_))));

      let _ = fs::remove_dir_all(path.parent().unwrap());
   }

   #[test]
   fn a_lock_that_cannot_be_made_is_an_error_not_a_refusal() {
      let blocker = std::env::temp_dir().join(format!("prismshade-instance-file-{}", std::process::id()));

      fs::write(&blocker, "a file where a folder should be").unwrap();

      assert!(claim(&blocker.join("launcher.lock")).is_err());

      let _ = fs::remove_file(&blocker);
   }
}
