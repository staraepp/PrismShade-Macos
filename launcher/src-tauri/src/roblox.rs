use std::ffi::CString;
use std::os::unix::ffi::OsStrExt;
use std::os::unix::fs::PermissionsExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::thread;
use std::time::{Duration, Instant};

use objc2_app_kit::{NSApplicationActivationOptions, NSRunningApplication};
use serde::Serialize;

use crate::macho;

const PLAYER_PATH: &str = "Contents/MacOS/RobloxPlayer";
const PLAYER_PROCESS_NAME: &str = "RobloxPlayer";
const QUIT_TIMEOUT: Duration = Duration::from_secs(10);
const LAUNCHED_TIMEOUT: Duration = Duration::from_secs(20);

#[derive(Clone, Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RobloxInstall {
   pub app: PathBuf,
   pub version: Option<String>,
   pub writable: bool,
   pub architectures: Vec<String>,
}

/// The loader's default bundle comes first; a drag install into the home
/// folder's Applications is the other place the Roblox installer is found.
pub fn candidate_apps(home: Option<&Path>) -> Vec<PathBuf> {
   let mut candidates = vec![PathBuf::from("/Applications/Roblox.app")];

   if let Some(home) = home {
      candidates.push(home.join("Applications/Roblox.app"));
   }

   candidates
}

pub fn player_path(app: &Path) -> PathBuf {
   app.join(PLAYER_PATH)
}

pub fn find_install(candidates: &[PathBuf]) -> Option<RobloxInstall> {
   let app = candidates
      .iter()
      .find(|app| is_executable_file(&player_path(app)))?;
   let writable = is_writable(app) && is_writable(&app.join("Contents/MacOS"));

   Some(RobloxInstall {
      app: app.clone(),
      version: read_version(app),
      writable,
      architectures: macho::architectures(&player_path(app)),
   })
}

pub fn is_running() -> bool {
   Command::new("/usr/bin/pgrep")
      .args(["-x", PLAYER_PROCESS_NAME])
      .stdout(Stdio::null())
      .stderr(Stdio::null())
      .status()
      .map(|status| status.success())
      .unwrap_or(false)
}

/// Brings a running Roblox player to the front. False when none is running.
pub fn bring_to_front() -> bool {
   running_pids().into_iter().any(|pid| {
      NSRunningApplication::runningApplicationWithProcessIdentifier(pid)
         .is_some_and(|player| player.activateWithOptions(NSApplicationActivationOptions::ActivateAllWindows))
   })
}

/// Hands a `roblox://` link to the Roblox with process ID `pid`, started from
/// `app`. RobloxPlayer ignores such a link among its arguments; it takes it
/// the way a browser's Play button sends it, through Launch Services, which
/// gives it to the running copy of the app. Before macOS lists the process as
/// launched, the same request would start a second Roblox without the
/// runtime, so the link waits for that.
pub fn open_link(app: &Path, pid: u32, link: &str) -> Result<(), String> {
   if !wait_until_launched(pid) {
      return Err(format!(
         "macOS did not list Roblox (pid {pid}) as open within {} seconds.",
         LAUNCHED_TIMEOUT.as_secs()
      ));
   }

   let output = open_link_command(app, link)
      .stdin(Stdio::null())
      .output()
      .map_err(|error| format!("open could not run: {error}"))?;

   if !output.status.success() {
      return Err(format!(
         "open exited with {}: {}",
         output.status,
         String::from_utf8_lossy(&output.stderr).trim()
      ));
   }

   Ok(())
}

fn open_link_command(app: &Path, link: &str) -> Command {
   let mut command = Command::new("/usr/bin/open");
   command.arg("-a").arg(app).arg(link);
   command
}

fn wait_until_launched(pid: u32) -> bool {
   let deadline = Instant::now() + LAUNCHED_TIMEOUT;

   loop {
      if is_launched_app(pid) {
         return true;
      }

      // A Roblox that quit, to hand over to its updater for one, will never be listed.
      if !process_exists(pid) || Instant::now() >= deadline {
         return false;
      }

      thread::sleep(Duration::from_millis(250));
   }
}

fn process_exists(pid: u32) -> bool {
   let Ok(pid) = libc::pid_t::try_from(pid) else {
      return false;
   };

   // SAFETY: signal 0 only checks that the process exists and can be signalled.
   unsafe { libc::kill(pid, 0) == 0 }
}

fn is_launched_app(pid: u32) -> bool {
   let Ok(pid) = libc::pid_t::try_from(pid) else {
      return false;
   };

   NSRunningApplication::runningApplicationWithProcessIdentifier(pid).is_some_and(|app| app.isFinishedLaunching())
}

fn running_pids() -> Vec<libc::pid_t> {
   let Ok(output) = Command::new("/usr/bin/pgrep")
      .args(["-x", PLAYER_PROCESS_NAME])
      .stderr(Stdio::null())
      .output()
   else {
      return Vec::new();
   };

   String::from_utf8_lossy(&output.stdout)
      .lines()
      .filter_map(|line| line.trim().parse().ok())
      .collect()
}

/// Asks every Roblox player to quit and waits for them to exit. Roblox is
/// never killed: a player that ignores the request is reported instead.
pub fn quit_running() -> Result<(), String> {
   Command::new("/usr/bin/pkill")
      .args(["-TERM", "-x", PLAYER_PROCESS_NAME])
      .status()
      .map_err(|error| format!("pkill could not run: {error}"))?;

   let deadline = Instant::now() + QUIT_TIMEOUT;

   while Instant::now() < deadline {
      if !is_running() {
         return Ok(());
      }

      thread::sleep(Duration::from_millis(250));
   }

   Err("Roblox did not quit within 10 seconds.".to_string())
}

fn read_version(app: &Path) -> Option<String> {
   let info = plist::Value::from_file(app.join("Contents/Info.plist")).ok()?;
   let dictionary = info.as_dictionary()?;

   dictionary
      .get("CFBundleShortVersionString")
      .and_then(|value| value.as_string())
      .map(str::to_string)
}

fn is_executable_file(path: &Path) -> bool {
   path
      .metadata()
      .map(|metadata| metadata.is_file() && metadata.permissions().mode() & 0o111 != 0)
      .unwrap_or(false)
}

pub fn is_writable(path: &Path) -> bool {
   let Ok(path) = CString::new(path.as_os_str().as_bytes()) else {
      return false;
   };

   // SAFETY: path is a valid NUL-terminated string for the duration of the call.
   unsafe { libc::access(path.as_ptr(), libc::W_OK) == 0 }
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::fs;

   fn scratch_directory(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-roblox-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   fn fake_app(root: &Path, version: &str) -> PathBuf {
      let app = root.join("Roblox.app");
      let player = player_path(&app);
      fs::create_dir_all(player.parent().unwrap()).unwrap();
      fs::write(&player, "#!/bin/sh\n").unwrap();
      fs::set_permissions(&player, fs::Permissions::from_mode(0o755)).unwrap();

      let mut info = plist::Dictionary::new();
      info.insert("CFBundleShortVersionString".into(), version.into());
      plist::Value::Dictionary(info)
         .to_file_xml(app.join("Contents/Info.plist"))
         .unwrap();

      app
   }

   #[test]
   fn candidates_start_with_the_loader_default() {
      let candidates = candidate_apps(Some(Path::new("/Users/someone")));

      assert_eq!(candidates[0], PathBuf::from("/Applications/Roblox.app"));
      assert_eq!(
         candidates[1],
         PathBuf::from("/Users/someone/Applications/Roblox.app")
      );
   }

   #[test]
   fn finds_the_first_install_with_a_player_and_reads_its_version() {
      let root = scratch_directory("find");
      let missing = root.join("missing/Roblox.app");
      let app = fake_app(&root, "0.740.0.7400927");

      let install = find_install(&[missing, app.clone()]).expect("install");

      assert_eq!(install.app, app);
      assert_eq!(install.version.as_deref(), Some("0.740.0.7400927"));
      assert!(install.writable);

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_link_goes_to_the_roblox_that_was_started() {
      let command = open_link_command(Path::new("/Applications/Roblox.app"), "roblox://experiences/start?placeId=1");
      let args: Vec<String> = command
         .get_args()
         .map(|arg| arg.to_string_lossy().into_owned())
         .collect();

      assert_eq!(command.get_program(), "/usr/bin/open");
      assert_eq!(args, ["-a", "/Applications/Roblox.app", "roblox://experiences/start?placeId=1"]);
   }

   #[test]
   fn a_process_that_has_gone_does_not_exist() {
      let mut child = Command::new("/usr/bin/true").spawn().unwrap();
      let pid = child.id();

      child.wait().unwrap();

      assert!(!process_exists(pid));
      assert!(process_exists(std::process::id()));
   }

   #[test]
   fn a_process_macos_does_not_list_as_an_app_is_not_launched() {
      let mut sleeper = Command::new("/bin/sleep").arg("5").spawn().unwrap();

      assert!(!is_launched_app(sleeper.id()));
      assert!(!is_launched_app(u32::MAX));

      sleeper.kill().unwrap();
      sleeper.wait().unwrap();
   }

   #[test]
   fn a_player_without_the_executable_bit_is_not_an_install() {
      let root = scratch_directory("mode");
      let app = fake_app(&root, "1.0");
      fs::set_permissions(player_path(&app), fs::Permissions::from_mode(0o644)).unwrap();

      assert!(find_install(&[app]).is_none());

      fs::remove_dir_all(root).unwrap();
   }
}
