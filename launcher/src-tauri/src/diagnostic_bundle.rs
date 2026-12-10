use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime};

use crate::controls;
use crate::global_log::utc_timestamp;
use crate::log_scrub::{scrub, Identity};

/// The newest session logs looked at to find the one worth sending.
const SESSIONS_CONSIDERED: usize = 6;
const GLOBAL_TAIL_LINES: usize = 3000;
const ATTACHED_LOG_TAIL_LINES: usize = 3000;
const ROBLOX_LOGS_INCLUDED: usize = 2;
const REPORTS_INCLUDED: usize = 10;
const REPORT_MAX_AGE: Duration = Duration::from_secs(4 * 24 * 3600);
const REPORT_MAX_BYTES: u64 = 8 * 1024 * 1024;
const REPORT_EXTENSIONS: [&str; 4] = [".ips", ".crash", ".diag", ".panic"];
/// A session log stops at 8 MiB.
const SESSION_LOG_MAX_BYTES: u64 = 9 * 1024 * 1024;
const END_LOOKBACK_BYTES: u64 = 256 * 1024;
const END_LINE: &str = "SESSION end clean";
const ROOT: &str = "PrismShade diagnostics";

/// Where the pieces of a bundle come from.
pub struct Sources<'a> {
   /// Who is at this Mac, so what names them can be taken out.
   pub identity: &'a Identity,
   pub session_journals: &'a Path,
   pub global_log: &'a Path,
   pub roblox_logs: &'a Path,
   /// Folders macOS keeps crash, panic and resource reports in.
   pub report_folders: &'a [PathBuf],
}

/// Collects what the devs need to understand a crash, a freeze or a restart into one zip of two
/// logs (ADR 0059): `session.log`, the session worth looking at, and `global.log`, the history
/// across sessions with a snapshot of this Mac and the report the Diagnostics page shows at its
/// end. Apple's crash and panic reports about Roblox or PrismShade and the newest Roblox logs go
/// in `attachments`, since they are not ours. Nothing that identifies a person, nor a login
/// ticket, token or cookie, is copied. Reads only; the zip is written to `destination`.
pub fn create(sources: &Sources, report: &str, destination: &Path) -> Result<(), String> {
   let staging = std::env::temp_dir().join(format!("prismshade-bundle-{}-{}", std::process::id(), nanos()));
   let folder = staging.join(ROOT);

   fs::create_dir_all(&folder).map_err(|error| format!("{}: {error}", folder.display()))?;

   let outcome = stage(sources, report, &folder).and_then(|_| archive(&folder, destination));
   let _ = fs::remove_dir_all(&staging);

   outcome
}

fn stage(sources: &Sources, report: &str, folder: &Path) -> Result<(), String> {
   let identity = sources.identity;
   let session = session_to_send(sources.session_journals);

   if let Some(session) = &session {
      copy_cleaned(&sources.session_journals.join(&session.name), &folder.join("session.log"), identity, None)?;
   }

   write_text(
      &folder.join("global.log"),
      &global_log(sources, report, session.as_ref(), identity),
   )?;

   let attachments = folder.join("attachments");
   let roblox = attachments.join("Roblox logs");

   for name in most_recently_written(sources.roblox_logs, |name| name.ends_with(".log"), ROBLOX_LOGS_INCLUDED) {
      copy_cleaned(&sources.roblox_logs.join(&name), &roblox.join(&name), identity, Some(ATTACHED_LOG_TAIL_LINES))?;
   }

   let reports = attachments.join("Crash reports");
   let mut found = Vec::new();

   for reports_folder in sources.report_folders {
      found.extend(recent_reports(reports_folder));
   }

   found.sort_by_key(|(_, modified)| std::cmp::Reverse(*modified));

   for (path, _) in found.into_iter().take(REPORTS_INCLUDED) {
      if let Some(name) = path.file_name() {
         let clean_name = scrub(&name.to_string_lossy(), identity);

         copy_cleaned(&path, &reports.join(clean_name), identity, None)?;
      }
   }

   Ok(())
}

/// The session log chosen to send and whether it ended cleanly.
struct SessionToSend {
   name: String,
   ended_cleanly: bool,
}

/// The newest session that did not end cleanly among the newest few, since a crash or a restart
/// is what a report is usually about; else the newest session.
fn session_to_send(folder: &Path) -> Option<SessionToSend> {
   let names = newest_files(folder, |name| name.ends_with(".log"), SESSIONS_CONSIDERED);
   let sessions: Vec<SessionToSend> = names
      .into_iter()
      .map(|name| {
         let ended_cleanly = ended_cleanly(&folder.join(&name));

         SessionToSend { name, ended_cleanly }
      })
      .collect();
   let unclean = sessions.iter().position(|session| !session.ended_cleanly);

   match unclean {
      Some(index) => sessions.into_iter().nth(index),
      None => sessions.into_iter().next(),
   }
}

fn ended_cleanly(path: &Path) -> bool {
   let Ok(mut file) = File::open(path) else {
      return false;
   };
   let length = file.metadata().map(|metadata| metadata.len()).unwrap_or(0);
   let start = length.saturating_sub(END_LOOKBACK_BYTES);
   let mut tail = Vec::new();

   if file.seek(SeekFrom::Start(start)).is_err() || file.read_to_end(&mut tail).is_err() {
      return false;
   }

   String::from_utf8_lossy(&tail).contains(END_LINE)
}

/// The end of the global log as it is on disk, then a snapshot written now: which session the
/// other file is, this Mac's facts and the report. Every line has the time and source the log's
/// own lines have.
fn global_log(sources: &Sources, report: &str, session: Option<&SessionToSend>, identity: &Identity) -> String {
   let on_disk = fs::read(sources.global_log)
      .map(|bytes| String::from_utf8_lossy(&bytes).into_owned())
      .unwrap_or_default();
   let mut text = controls::last_lines(&on_disk, GLOBAL_TAIL_LINES);

   if !text.is_empty() {
      text.push('\n');
   }

   let mut snapshot = vec![format!("{ROOT}, saved now")];

   snapshot.push(match session {
      Some(session) => format!(
         "session.log is {} and it {}",
         session.name,
         if session.ended_cleanly {
            "ended cleanly"
         } else {
            "has no clean end: Roblox crashed, was force-quit, or the Mac restarted"
         }
      ),
      None => "there is no session log yet".to_string(),
   });
   snapshot.push("This Mac".to_string());
   snapshot.extend(mac_facts().lines().map(|line| format!("  {line}")));
   snapshot.push("Report".to_string());
   snapshot.extend(report.lines().map(|line| format!("  {line}")));

   let now = utc_timestamp();

   for line in snapshot {
      text.push_str(&format!("{now} snapshot {line}\n"));
   }

   scrub(&text, identity)
}

fn archive(folder: &Path, destination: &Path) -> Result<(), String> {
   if let Some(parent) = destination.parent() {
      fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
   }

   let output = Command::new("/usr/bin/ditto")
      .args(["-c", "-k", "--keepParent", "--norsrc", "--noextattr", "--noqtn", "--noacl"])
      .arg(folder)
      .arg(destination)
      .output()
      .map_err(|error| format!("the zip could not be made: {error}"))?;

   if output.status.success() {
      return Ok(());
   }

   Err(format!(
      "the zip could not be made: {}",
      String::from_utf8_lossy(&output.stderr).trim()
   ))
}

fn nanos() -> u128 {
   SystemTime::now()
      .duration_since(SystemTime::UNIX_EPOCH)
      .map(|elapsed| elapsed.as_nanos())
      .unwrap_or(0)
}

fn write_text(path: &Path, text: &str) -> Result<(), String> {
   if let Some(parent) = path.parent() {
      fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
   }

   fs::write(path, text).map_err(|error| format!("{}: {error}", path.display()))
}

/// Copies a text file with what identifies a person and the secrets removed, optionally only its
/// last lines. A file too large to be one of ours is not copied.
fn copy_cleaned(from: &Path, to: &Path, identity: &Identity, last_lines: Option<usize>) -> Result<(), String> {
   let too_large = from
      .metadata()
      .map(|metadata| metadata.len() > SESSION_LOG_MAX_BYTES.max(REPORT_MAX_BYTES))
      .unwrap_or(false);

   if too_large {
      return Ok(());
   }

   let Ok(bytes) = fs::read(from) else {
      return Ok(());
   };
   let text = String::from_utf8_lossy(&bytes);
   let kept = match last_lines {
      Some(count) => controls::last_lines(&text, count),
      None => text.into_owned(),
   };

   write_text(to, &scrub(&kept, identity))
}

/// The names of the newest files in a folder that pass `wanted`, newest name last sorted
/// first. Session log names begin with their time, so the name order is the time order.
fn newest_files(folder: &Path, wanted: impl Fn(&str) -> bool, count: usize) -> Vec<String> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };
   let mut names: Vec<String> = entries
      .filter_map(|entry| entry.ok())
      .filter_map(|entry| entry.file_name().into_string().ok())
      .filter(|name| wanted(name))
      .collect();

   names.sort();
   names.reverse();
   names.truncate(count);

   names
}

/// The names of the files in a folder that pass `wanted`, the most recently written first. Roblox's
/// own log names do not begin with a time (`RobloxPlayerInstaller_...` sorts after
/// `0.743.0.1_<time>_Player_...`), so the name order cannot say which is newest.
fn most_recently_written(folder: &Path, wanted: impl Fn(&str) -> bool, count: usize) -> Vec<String> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };
   let mut found: Vec<(SystemTime, String)> = entries
      .filter_map(|entry| entry.ok())
      .filter_map(|entry| {
         let name = entry.file_name().into_string().ok()?;
         let modified = entry.metadata().ok()?.modified().ok()?;

         wanted(&name).then_some((modified, name))
      })
      .collect();

   found.sort_by(|left, right| right.cmp(left));
   found.truncate(count);

   found.into_iter().map(|(_, name)| name).collect()
}

fn is_report_about_us(name: &str) -> bool {
   let lower = name.to_ascii_lowercase();
   let has_extension = REPORT_EXTENSIONS.iter().any(|extension| lower.ends_with(extension));
   let is_panic = lower.ends_with(".panic");
   let names_us = ["roblox", "prismshade", "prismshade"].iter().any(|word| lower.contains(word));

   has_extension && (is_panic || names_us)
}

fn recent_reports(folder: &Path) -> Vec<(PathBuf, SystemTime)> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };
   let now = SystemTime::now();

   entries
      .filter_map(|entry| entry.ok())
      .filter(|entry| is_report_about_us(&entry.file_name().to_string_lossy()))
      .filter_map(|entry| {
         let metadata = entry.metadata().ok()?;
         let modified = metadata.modified().ok()?;
         let age = now.duration_since(modified).unwrap_or_default();
         let is_recent = age <= REPORT_MAX_AGE;
         let is_small_enough = metadata.len() <= REPORT_MAX_BYTES;

         (metadata.is_file() && is_recent && is_small_enough).then_some((entry.path(), modified))
      })
      .collect()
}

fn mac_facts() -> String {
   let commands: [(&str, &[&str]); 7] = [
      ("/usr/bin/sw_vers", &[]),
      ("/usr/sbin/sysctl", &["hw.model", "machdep.cpu.brand_string", "hw.memsize", "hw.ncpu", "vm.swapusage"]),
      ("/usr/bin/uptime", &[]),
      ("/usr/bin/last", &["reboot"]),
      ("/bin/df", &["-h", "/"]),
      ("/usr/bin/vm_stat", &[]),
      ("/usr/sbin/system_profiler", &["SPDisplaysDataType"]),
   ];
   let mut text = String::new();

   for (program, arguments) in commands {
      text.push_str(&format!("$ {program} {}\n", arguments.join(" ")));

      match Command::new(program).args(arguments).output() {
         Ok(output) => {
            let printed = String::from_utf8_lossy(&output.stdout);

            // The reboot history is long and old; the newest entries are what matter.
            text.push_str(&controls::last_lines(&printed, if program.ends_with("last") { 12 } else { 400 }));
         }
         Err(error) => text.push_str(&format!("(could not run: {error})")),
      }

      text.push_str("\n\n");
   }

   text
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-bundle-test-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();
      folder
   }

   fn zip_entries(zip: &Path) -> Vec<String> {
      let output = Command::new("/usr/bin/unzip").arg("-Z1").arg(zip).output().unwrap();

      String::from_utf8_lossy(&output.stdout).lines().map(str::to_string).collect()
   }

   fn zip_text(zip: &Path, entry: &str) -> String {
      let output = Command::new("/usr/bin/unzip").arg("-p").arg(zip).arg(entry).output().unwrap();

      String::from_utf8_lossy(&output.stdout).into_owned()
   }

   fn session(number: u32, ended_cleanly: bool, home: &Path) -> (String, String) {
      let name = format!("2026100{number}T000000Z-RobloxPlayer-{number}.log");
      let end = if ended_cleanly { "+  9.000 session    SESSION end clean after 9.0s\n" } else { "" };
      let text = format!(
         "+  0.001 session    SESSION begin utc=2026-10-0{number}T00:00:00Z pid={number} process=RobloxPlayer\n\
          +  0.002 scene      session {number} at {}/Library token=SESSIONSECRET{number}\n{end}",
         home.display()
      );

      (name, text)
   }

   #[test]
   fn only_reports_about_roblox_or_prismshade_and_panics_are_wanted() {
      assert!(is_report_about_us("RobloxPlayer-2026-10-01-200010.ips"));
      assert!(is_report_about_us("RobloxPlayer_2026-09-30-104245_Mac.diag"));
      assert!(is_report_about_us("prismshade_font_fuzz-2026-09-30-192710.ips"));
      assert!(is_report_about_us("Kernel_2026-10-01-200010_iMac.panic"));
      assert!(!is_report_about_us("Google Chrome Helper_2026-10-01_Mac.diag"));
      assert!(!is_report_about_us("RobloxPlayer-notes.txt"));
   }

   #[test]
   fn a_bundle_is_two_logs_and_the_attachments_with_nothing_that_names_a_person() {
      let root = scratch("create");
      let home = root.join("home");
      let sessions = home.join("Library/Logs/PrismShade/Sessions");
      let global_log = home.join("Library/Logs/PrismShade/global.log");
      let roblox_logs = home.join("Library/Logs/Roblox");
      let reports = home.join("Library/Logs/DiagnosticReports");

      for folder in [&sessions, &roblox_logs, &reports] {
         fs::create_dir_all(folder).unwrap();
      }

      for number in 1..=8 {
         let (name, text) = session(number, true, &home);

         fs::write(sessions.join(name), text).unwrap();
      }

      fs::write(
         &global_log,
         format!(
            "2026-10-08T00:00:00Z launcher Play\n2026-10-08T00:00:01Z launcher   runtime {}/Library/x ticket=LAUNCHSECRET\n",
            home.display()
         ),
      )
      .unwrap();
      fs::write(roblox_logs.join("0.741_Player_a_last.log"), format!("SessionReport=AppStatusCrash userId=424242 {}\n", home.display())).unwrap();
      fs::write(reports.join("RobloxPlayer-2026-10-01-200010.ips"), "{\"exception\":\"EXC_BAD_ACCESS\"}").unwrap();
      fs::write(reports.join("Google Chrome Helper_2026-10-01_Mac.diag"), "not about us").unwrap();

      let old = reports.join("RobloxPlayer-2026-01-01-000000.ips");
      fs::write(&old, "too old").unwrap();
      fs::File::options()
         .write(true)
         .open(&old)
         .unwrap()
         .set_modified(SystemTime::now() - Duration::from_secs(30 * 24 * 3600))
         .unwrap();

      let identity = Identity::new(&home.display().to_string(), &["pat", "Pat Lee"], &[]);
      let report_folders = vec![reports.clone()];
      let sources = Sources {
         identity: &identity,
         session_journals: &sessions,
         global_log: &global_log,
         roblox_logs: &roblox_logs,
         report_folders: &report_folders,
      };
      let zip = root.join("out/bundle.zip");

      create(&sources, "report with ticket=REPORTSECRET inside, signed in as pat", &zip).unwrap();

      let entries = zip_entries(&zip);
      let has = |suffix: &str| entries.iter().any(|entry| entry.ends_with(suffix));
      let logs: Vec<&String> = entries.iter().filter(|entry| entry.ends_with(".log") && !entry.contains("/attachments/")).collect();

      assert_eq!(logs.len(), 2, "two logs and no more: {logs:?}");
      assert!(has("/session.log") && has("/global.log"));
      assert!(has("0.741_Player_a_last.log"), "Roblox's own log is an attachment");
      assert!(has("RobloxPlayer-2026-10-01-200010.ips"));
      assert!(!has("Google Chrome Helper_2026-10-01_Mac.diag"), "reports about other apps stay out");
      assert!(!has("RobloxPlayer-2026-01-01-000000.ips"), "old reports stay out");
      assert!(!has("report.txt") && !has("mac.txt") && !has("launcher.log"), "the old files are gone");

      let session_text = zip_text(&zip, &format!("{ROOT}/session.log"));
      let global_text = zip_text(&zip, &format!("{ROOT}/global.log"));
      let roblox_text = zip_text(&zip, &format!("{ROOT}/attachments/Roblox logs/0.741_Player_a_last.log"));
      let home_text = home.display().to_string();

      assert!(session_text.contains("session 8 at ~/Library token=REDACTED"), "{session_text}");
      assert!(global_text.contains("launcher Play"));
      assert!(global_text.contains("runtime ~/Library/x ticket=REDACTED"));
      assert!(global_text.contains("snapshot   report with ticket=REDACTED inside, signed in as user"), "{global_text}");
      assert!(global_text.contains("snapshot This Mac"));
      assert!(roblox_text.contains("userId=REDACTED"));

      for (name, text) in [("session", &session_text), ("global", &global_text), ("roblox", &roblox_text)] {
         assert!(!text.contains(&home_text), "{name} holds the home folder");
         assert!(!text.contains("SECRET") && !text.contains("424242"), "{name} holds a secret");
      }

      fs::remove_dir_all(&root).unwrap();
   }

   #[test]
   fn a_report_named_after_this_mac_is_sent_without_the_name_in_its_file_name() {
      let root = scratch("report-names");
      let home = root.join("home");
      let reports = home.join("Library/Logs/DiagnosticReports");

      fs::create_dir_all(&reports).unwrap();
      fs::write(
         reports.join("RobloxPlayer_2026-10-01-200010_Pats-Mac-mini.diag"),
         format!("Path: {}/Applications/Roblox.app\nHardware UUID: 9F2C0E1A-1111-2222-3333-444455556666\n", home.display()),
      )
      .unwrap();

      let identity = Identity::new(&home.display().to_string(), &["pat", "Pat Lee"], &["Pats-Mac-mini", "Pat's Mac mini"]);
      let report_folders = vec![reports.clone()];
      let sources = Sources {
         identity: &identity,
         session_journals: &root.join("none"),
         global_log: &root.join("none.log"),
         roblox_logs: &root.join("none"),
         report_folders: &report_folders,
      };
      let zip = root.join("out/bundle.zip");

      create(&sources, "report", &zip).unwrap();

      let entries = zip_entries(&zip);
      let kept = entries
         .iter()
         .find(|entry| entry.contains("/attachments/Crash reports/") && !entry.ends_with('/'))
         .expect("the report is attached");

      assert!(!kept.contains("Pats-Mac-mini") && !kept.contains("Pat"), "the file name holds the Mac's name: {kept}");
      assert!(kept.ends_with("RobloxPlayer_2026-10-01-200010_host.diag"), "{kept}");

      let text = zip_text(&zip, kept);

      assert!(text.contains("Path: ~/Applications/Roblox.app"), "{text}");
      assert!(!text.contains("9F2C0E1A"), "the hardware id is still there: {text}");

      fs::remove_dir_all(&root).unwrap();
   }

   #[test]
   fn roblox_logs_are_chosen_by_when_they_were_written_not_by_their_names() {
      let root = scratch("roblox-order");
      let logs = root.join("logs");

      fs::create_dir_all(&logs).unwrap();
      fs::write(logs.join("RobloxPlayerInstaller_2026-10-01_09:00:00.log"), "installer").unwrap();
      fs::write(logs.join("0.741.0.1_20261016T000000Z_Player_a_last.log"), "player").unwrap();
      fs::write(logs.join("0.741.0.1_20261016T000001Z_Player_b_CrashHandler_last.log"), "handler").unwrap();

      let installer = fs::File::options().write(true).open(logs.join("RobloxPlayerInstaller_2026-10-01_09:00:00.log")).unwrap();

      installer.set_modified(SystemTime::now() - Duration::from_secs(10 * 24 * 3600)).unwrap();

      let picked = most_recently_written(&logs, |name| name.ends_with(".log"), 2);

      assert_eq!(picked.len(), 2);
      assert!(picked.iter().all(|name| name.contains("_Player_")), "an old installer log is not the newest: {picked:?}");

      fs::remove_dir_all(&root).unwrap();
   }

   #[test]
   fn the_session_sent_is_the_newest_that_did_not_end_cleanly_else_the_newest() {
      let root = scratch("pick");
      let home = root.join("home");
      let sessions = root.join("sessions");

      fs::create_dir_all(&sessions).unwrap();

      for (number, clean) in [(1, true), (2, false), (3, true), (4, true)] {
         let (name, text) = session(number, clean, &home);

         fs::write(sessions.join(name), text).unwrap();
      }

      let picked = session_to_send(&sessions).unwrap();

      assert_eq!(picked.name, "20261002T000000Z-RobloxPlayer-2.log");
      assert!(!picked.ended_cleanly);

      let (name, text) = session(5, true, &home);

      fs::write(sessions.join(name), text).unwrap();
      fs::remove_file(sessions.join("20261002T000000Z-RobloxPlayer-2.log")).unwrap();

      let picked = session_to_send(&sessions).unwrap();

      assert_eq!(picked.name, "20261005T000000Z-RobloxPlayer-5.log", "all clean: the newest");
      assert!(picked.ended_cleanly);
      assert!(session_to_send(&root.join("missing")).is_none());

      fs::remove_dir_all(&root).unwrap();
   }

   #[test]
   fn a_bundle_with_no_logs_yet_still_carries_the_snapshot() {
      let root = scratch("empty");
      let identity = Identity::new("", &[], &[]);
      let sources = Sources {
         identity: &identity,
         session_journals: &root.join("none"),
         global_log: &root.join("none.log"),
         roblox_logs: &root.join("none"),
         report_folders: &[],
      };
      let zip = root.join("bundle.zip");

      create(&sources, "report", &zip).unwrap();

      let entries = zip_entries(&zip);

      assert!(!entries.iter().any(|entry| entry.ends_with("/session.log")));
      assert!(zip_text(&zip, &format!("{ROOT}/global.log")).contains("there is no session log yet"));

      fs::remove_dir_all(&root).unwrap();
   }

   #[test]
   fn a_destination_that_cannot_be_written_says_so() {
      let root = scratch("bad-destination");
      let identity = Identity::new("", &[], &[]);
      let sources = Sources {
         identity: &identity,
         session_journals: &root,
         global_log: &root.join("none.log"),
         roblox_logs: &root,
         report_folders: &[],
      };
      let blocked = root.join("file-not-folder");

      fs::write(&blocked, "x").unwrap();

      let outcome = create(&sources, "report", &blocked.join("bundle.zip"));

      assert!(outcome.is_err());

      fs::remove_dir_all(&root).unwrap();
   }
}
