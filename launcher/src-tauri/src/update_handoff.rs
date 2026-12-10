//! Roblox hands a launch to its updater when the copy on disk is behind. The player that was
//! started writes "launching finalize stage" and quits cleanly within a second, the installer
//! replaces the bundle, and it opens the new player, which has none of what the loader prepared.
//! These are the checks that tell that hand-off from a crash or a normal quit, and the waits that
//! follow it.

use std::fs;
use std::path::Path;
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

/// A player that quits cleanly this soon after it opened may have passed the launch on.
const HANDOFF_WINDOW: Duration = Duration::from_secs(30);
/// The installer's log can land a moment after the player quits.
const EVIDENCE_WAIT: Duration = Duration::from_secs(3);
const POLL_INTERVAL: Duration = Duration::from_millis(250);
/// The installer is an app inside Roblox's own bundle, and its process name is longer than the
/// sixteen characters macOS keeps, so it is found by its command line.
const INSTALLER_COMMAND_PATTERN: &str = r"RobloxPlayerInstaller\.app/Contents/MacOS/RobloxPlayerInstaller";
const INSTALLER_LOG_PREFIX: &str = "RobloxPlayerInstaller_";

/// A download can take a while on a slow connection.
pub const UPDATE_TIMEOUT: Duration = Duration::from_secs(600);
/// The updater opens the new player a couple of seconds after it finishes.
pub const REOPEN_TIMEOUT: Duration = Duration::from_secs(25);
/// A moment for an updater that opens Roblox more than once.
pub const SETTLE: Duration = Duration::from_secs(1);

/// A clean exit soon after launch is the first sign of a hand-off; the installer decides it.
pub fn could_be_handoff(exited_cleanly: bool, lasted: Duration) -> bool {
   exited_cleanly && lasted <= HANDOFF_WINDOW
}

/// Whether the installer wrote a log at or after `since`, as it does as soon as it starts.
pub fn installer_log_since(logs: &Path, since: SystemTime) -> bool {
   let Ok(entries) = fs::read_dir(logs) else {
      return false;
   };

   entries.flatten().any(|entry| {
      let is_installer_log = entry
         .file_name()
         .to_string_lossy()
         .starts_with(INSTALLER_LOG_PREFIX);
      let written_since = entry
         .metadata()
         .and_then(|metadata| metadata.modified())
         .is_ok_and(|modified| modified >= since);

      is_installer_log && written_since
   })
}

pub fn installer_running() -> bool {
   Command::new("/usr/bin/pgrep")
      .args(["-f", INSTALLER_COMMAND_PATTERN])
      .stdin(Stdio::null())
      .stdout(Stdio::null())
      .stderr(Stdio::null())
      .status()
      .map(|status| status.success())
      .unwrap_or(false)
}

/// Whether the installer ran after `since`: it is running now, or it left a log.
pub fn installer_seen(logs: &Path, since: SystemTime) -> bool {
   wait_until(EVIDENCE_WAIT, || installer_running() || installer_log_since(logs, since))
}

/// Polls `condition` until it holds or `timeout` passes.
pub fn wait_until(timeout: Duration, mut condition: impl FnMut() -> bool) -> bool {
   let deadline = Instant::now() + timeout;

   loop {
      if condition() {
         return true;
      }

      if Instant::now() >= deadline {
         return false;
      }

      thread::sleep(POLL_INTERVAL);
   }
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::fs::File;
   use std::os::unix::process::CommandExt;

   fn scratch_directory(name: &str) -> std::path::PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-handoff-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   #[test]
   fn only_a_quick_clean_exit_could_be_a_handoff() {
      assert!(could_be_handoff(true, Duration::from_secs(1)));
      assert!(could_be_handoff(true, Duration::from_secs(30)));
      assert!(!could_be_handoff(true, Duration::from_secs(31)));
      assert!(!could_be_handoff(false, Duration::from_secs(1)));
   }

   #[test]
   fn an_installer_log_written_after_the_launch_is_seen() {
      let logs = scratch_directory("log");
      let launched = SystemTime::now() - Duration::from_secs(2);
      File::create(logs.join("RobloxPlayerInstaller_2026-10-16_14:56:10.log")).unwrap();

      assert!(installer_log_since(&logs, launched));

      fs::remove_dir_all(logs).unwrap();
   }

   #[test]
   fn an_installer_log_from_an_earlier_update_is_not_this_one() {
      let logs = scratch_directory("old");
      let log = File::create(logs.join("RobloxPlayerInstaller_2026-10-01_09:00:00.log")).unwrap();
      log.set_modified(SystemTime::now() - Duration::from_secs(3600)).unwrap();

      assert!(!installer_log_since(&logs, SystemTime::now() - Duration::from_secs(5)));

      fs::remove_dir_all(logs).unwrap();
   }

   #[test]
   fn a_player_log_is_not_an_installer_log() {
      let logs = scratch_directory("player");
      File::create(logs.join("0.743.0.7431134_20261016T195616Z_Player_6b620_last.log")).unwrap();

      assert!(!installer_log_since(&logs, SystemTime::now() - Duration::from_secs(5)));
      assert!(!installer_log_since(&logs.join("missing"), SystemTime::now() - Duration::from_secs(5)));

      fs::remove_dir_all(logs).unwrap();
   }

   // The installer's real command line is the path of the app inside Roblox's bundle.
   #[test]
   fn the_installer_is_found_by_its_command_line() {
      assert!(!installer_running());

      let mut installer = Command::new("/bin/sleep")
         .arg("30")
         .arg0("/Applications/Roblox.app/Contents/MacOS/RobloxPlayerInstaller.app/Contents/MacOS/RobloxPlayerInstaller")
         .spawn()
         .unwrap();

      assert!(wait_until(Duration::from_secs(5), installer_running));

      installer.kill().unwrap();
      installer.wait().unwrap();

      assert!(wait_until(Duration::from_secs(5), || !installer_running()));
   }

   #[test]
   fn the_player_is_not_mistaken_for_the_installer() {
      let mut player = Command::new("/bin/sleep")
         .arg("30")
         .arg0("/Applications/Roblox.app/Contents/MacOS/RobloxPlayer")
         .spawn()
         .unwrap();

      thread::sleep(Duration::from_millis(500));

      assert!(!installer_running());

      player.kill().unwrap();
      player.wait().unwrap();
   }

   #[test]
   fn wait_until_returns_as_soon_as_the_condition_holds() {
      let mut checks = 0;
      let held = wait_until(Duration::from_secs(5), || {
         checks += 1;
         checks == 3
      });

      assert!(held);
      assert_eq!(checks, 3);
   }

   #[test]
   fn wait_until_gives_up_at_the_timeout() {
      assert!(!wait_until(Duration::ZERO, || false));
   }
}
