//! The global log (ADR 0059): one file, ~/Library/Logs/PrismShade/global.log, that every session
//! and the launcher add to. A line is `<UTC time> <source> <text>`, where the source is `launcher`
//! for what this app did, `runtime` for the lines the runtime copies in when a session opens or
//! ends or a failure is named, and `roblox` for what Roblox itself printed. Everything is cleaned
//! of what identifies a person (`log_scrub`) before it is written.

use std::fs::{self, File, OpenOptions};
use std::io::{Read, Seek, SeekFrom, Write};
use std::os::unix::fs::OpenOptionsExt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::Arc;
use std::thread::{self, JoinHandle};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use crate::log_scrub::{scrub_for_this_mac, scrub_remembering, Identity, Memory};

/// A log past this is kept as `global.log.1` and a new one is started, so the two together stay
/// under twice this.
const ROTATE_BYTES: u64 = 2 * 1024 * 1024;
const LAUNCHER: &str = "launcher";
const ROBLOX: &str = "roblox";
/// How much of one Roblox's output is kept; it is mostly noise once the game is up.
const OUTPUT_BUDGET_BYTES: u64 = 1024 * 1024;
const OUTPUT_LINE_BYTES: usize = 4096;
const RELAY_INTERVAL: Duration = Duration::from_millis(200);
const RAW_OUTPUT_PREFIX: &str = "prismshade-roblox-output-";
const RAW_OUTPUT_KEEP: Duration = Duration::from_secs(24 * 3600);

/// Appends what the launcher does on each Play to the global log: the loader's status and
/// prepare output, how Roblox ended, and the lines the runtime and Roblox add.
pub struct GlobalLog {
   path: PathBuf,
   file: File,
}

impl GlobalLog {
   pub fn open(path: &Path) -> Result<Self, String> {
      Self::open_rotating_at(path, ROTATE_BYTES)
   }

   fn open_rotating_at(path: &Path, rotate_bytes: u64) -> Result<Self, String> {
      if let Some(directory) = path.parent() {
         fs::create_dir_all(directory).map_err(|error| format!("{}: {error}", directory.display()))?;
      }

      let is_large = path
         .metadata()
         .map(|metadata| metadata.len() > rotate_bytes)
         .unwrap_or(false);

      if is_large {
         let _ = fs::rename(path, path.with_extension("log.1"));
      }

      let file = open_for_append(path)?;

      Ok(GlobalLog {
         path: path.to_path_buf(),
         file,
      })
   }

   pub fn path(&self) -> &Path {
      &self.path
   }

   pub fn section(&mut self, title: &str) {
      append_line(&mut self.file, LAUNCHER, &scrub_for_this_mac(title));
   }

   pub fn text(&mut self, text: &str) {
      for line in scrub_for_this_mac(text).lines() {
         append_line(&mut self.file, LAUNCHER, &format!("  {line}"));
      }
   }
}

fn open_for_append(path: &Path) -> Result<File, String> {
   OpenOptions::new()
      .create(true)
      .append(true)
      .mode(0o600)
      .custom_flags(libc::O_NOFOLLOW)
      .open(path)
      .map_err(|error| format!("{}: {error}", path.display()))
}

/// One write per line, so lines from the launcher, the runtime and Roblox never mix inside a line.
fn append_line(file: &mut File, source: &str, text: &str) {
   let line = format!("{} {source:<8} {text}\n", utc_timestamp());

   let _ = file.write_all(line.as_bytes());
}

/// Roblox's output is written to a file of its own in the account's private temporary folder,
/// not to a pipe, because a pipe nobody reads any more ends Roblox with SIGPIPE when this app
/// quits first. A thread copies it into the global log cleaned of anything that identifies a
/// person, and the file is removed once Roblox has ended.
pub struct OutputRelay {
   raw: PathBuf,
   stop: Arc<AtomicBool>,
   thread: Option<JoinHandle<()>>,
}

impl OutputRelay {
   /// Starts copying into the global log at `global`, and returns the two handles Roblox's
   /// standard output and error are given.
   pub fn start(global: &Path) -> Result<(OutputRelay, File, File), String> {
      Self::start_in(&std::env::temp_dir(), global, OUTPUT_BUDGET_BYTES)
   }

   fn start_in(folder: &Path, global: &Path, budget: u64) -> Result<(OutputRelay, File, File), String> {
      remove_old_raw_outputs(folder);

      let raw = folder.join(format!("{RAW_OUTPUT_PREFIX}{}-{}", std::process::id(), nanos()));
      let writer = OpenOptions::new()
         .write(true)
         .append(true)
         .create_new(true)
         .mode(0o600)
         .custom_flags(libc::O_NOFOLLOW)
         .open(&raw)
         .map_err(|error| format!("{}: {error}", raw.display()))?;
      let second = writer.try_clone().map_err(|error| format!("{}: {error}", raw.display()))?;
      let reader = File::open(&raw).map_err(|error| format!("{}: {error}", raw.display()))?;
      let mut log = open_for_append(global)?;
      let stop = Arc::new(AtomicBool::new(false));
      let stopping = stop.clone();
      let thread = thread::spawn(move || relay(reader, &mut log, &stopping, budget));

      Ok((
         OutputRelay {
            raw,
            stop,
            thread: Some(thread),
         },
         writer,
         second,
      ))
   }

   /// Copies what Roblox printed up to now and stops. Called once Roblox has exited.
   pub fn finish(mut self) {
      self.stop.store(true, Ordering::SeqCst);

      if let Some(thread) = self.thread.take() {
         let _ = thread.join();
      }

      let _ = fs::remove_file(&self.raw);
   }
}

fn nanos() -> u128 {
   SystemTime::now()
      .duration_since(UNIX_EPOCH)
      .map(|elapsed| elapsed.as_nanos())
      .unwrap_or(0)
}

/// A launcher that was closed or killed while Roblox ran leaves its file behind.
fn remove_old_raw_outputs(folder: &Path) {
   let Ok(entries) = fs::read_dir(folder) else {
      return;
   };

   for entry in entries.flatten() {
      let is_ours = entry.file_name().to_string_lossy().starts_with(RAW_OUTPUT_PREFIX);
      let age = entry
         .metadata()
         .and_then(|metadata| metadata.modified())
         .ok()
         .and_then(|modified| SystemTime::now().duration_since(modified).ok());

      if is_ours && age.is_some_and(|age| age > RAW_OUTPUT_KEEP) {
         let _ = fs::remove_file(entry.path());
      }
   }
}

fn relay(mut reader: File, log: &mut File, stop: &AtomicBool, budget: u64) {
   let mut offset = 0u64;
   let mut pending: Vec<u8> = Vec::new();
   let mut copied = 0u64;
   let mut announced = false;
   // The account's name is told once, in a field, and used for the rest of the launch.
   let mut memory = Memory::default();

   loop {
      // Read the flag before the file, so what Roblox wrote before it ended is seen.
      let stopping = stop.load(Ordering::SeqCst);
      let mut chunk = Vec::new();

      if reader.seek(SeekFrom::Start(offset)).is_ok() {
         if let Ok(count) = (&mut reader).take(256 * 1024).read_to_end(&mut chunk) {
            offset += count as u64;
         }
      }

      pending.extend_from_slice(&chunk);

      while let Some(end) = pending.iter().position(|byte| *byte == b'\n') {
         let line: Vec<u8> = pending.drain(..=end).collect();

         copy_line(log, &line[..line.len() - 1], budget, &mut copied, &mut announced, &mut memory);
      }

      if pending.len() > OUTPUT_LINE_BYTES {
         let line: Vec<u8> = pending.drain(..).collect();

         copy_line(log, &line, budget, &mut copied, &mut announced, &mut memory);
      }

      if stopping && chunk.is_empty() {
         if !pending.is_empty() {
            copy_line(log, &pending, budget, &mut copied, &mut announced, &mut memory);
         }

         return;
      }

      if chunk.is_empty() {
         thread::sleep(RELAY_INTERVAL);
      }
   }
}

fn copy_line(log: &mut File, bytes: &[u8], budget: u64, copied: &mut u64, announced: &mut bool, memory: &mut Memory) {
   let text = String::from_utf8_lossy(bytes);
   let line = text.trim_end_matches('\r');

   if line.is_empty() {
      return;
   }

   if *copied >= budget {
      if !*announced {
         *announced = true;
         append_line(log, ROBLOX, "(more output follows; the rest is not kept)");
      }

      return;
   }

   *copied += line.len() as u64 + 1;

   let cut = line.char_indices().nth(OUTPUT_LINE_BYTES).map_or(line.len(), |(at, _)| at);
   let kept = &line[..cut];
   let marker = if cut < line.len() { " [line cut]" } else { "" };

   append_line(log, ROBLOX, &format!("{}{marker}", scrub_remembering(kept, Identity::of_this_mac(), memory)));
}

pub fn utc_timestamp() -> String {
   let seconds = SystemTime::now()
      .duration_since(UNIX_EPOCH)
      .map(|elapsed| elapsed.as_secs())
      .unwrap_or(0);

   format_utc(seconds)
}

fn format_utc(seconds: u64) -> String {
   let (year, month, day) = civil_from_days((seconds / 86_400) as i64);
   let time = seconds % 86_400;

   format!(
      "{year:04}-{month:02}-{day:02}T{:02}:{:02}:{:02}Z",
      time / 3600,
      time % 3600 / 60,
      time % 60
   )
}

/// Days since 1970-01-01 to a proleptic Gregorian date (Howard Hinnant's
/// civil_from_days).
fn civil_from_days(days: i64) -> (i64, u32, u32) {
   let shifted = days + 719_468;
   let era = shifted.div_euclid(146_097);
   let day_of_era = shifted.rem_euclid(146_097);
   let year_of_era = (day_of_era - day_of_era / 1460 + day_of_era / 36_524 - day_of_era / 146_096) / 365;
   let day_of_year = day_of_era - (365 * year_of_era + year_of_era / 4 - year_of_era / 100);
   let month_index = (5 * day_of_year + 2) / 153;
   let day = (day_of_year - (153 * month_index + 2) / 5 + 1) as u32;
   let month = if month_index < 10 {
      month_index + 3
   } else {
      month_index - 9
   } as u32;
   let year = year_of_era + era * 400 + i64::from(month <= 2);

   (year, month, day)
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-global-log-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();
      folder
   }

   #[test]
   fn formats_utc_dates() {
      assert_eq!(format_utc(0), "1970-01-01T00:00:00Z");
      assert_eq!(format_utc(951_782_400), "2000-02-29T00:00:00Z");
      assert_eq!(format_utc(1_790_000_000), "2026-09-21T14:13:20Z");
   }

   #[test]
   fn sections_and_indented_text_are_appended_with_their_source() {
      let folder = scratch("sections");
      let path = folder.join("global.log");
      let mut log = GlobalLog::open(&path).unwrap();

      log.section("Play");
      log.text("prepared: yes\nsecond");
      drop(log);

      let written = fs::read_to_string(&path).unwrap();
      let lines: Vec<&str> = written.lines().collect();

      assert_eq!(lines.len(), 3);
      assert!(lines[0].ends_with("Z launcher Play"), "{}", lines[0]);
      assert!(lines[1].ends_with("Z launcher   prepared: yes"), "{}", lines[1]);
      assert!(lines[2].ends_with("Z launcher   second"), "{}", lines[2]);

      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn what_the_launcher_writes_has_no_secret_and_no_home_folder() {
      let folder = scratch("clean");
      let path = folder.join("global.log");
      let home = std::env::var("HOME").unwrap_or_default();
      let mut log = GlobalLog::open(&path).unwrap();

      log.section("Play ticket=SECRETVALUE");
      log.text(&format!("runtime {home}/Library/Application Support/PrismShade/Runtime/PrismShade.dylib"));
      drop(log);

      let written = fs::read_to_string(&path).unwrap();

      assert!(written.contains("ticket=REDACTED"));
      assert!(!written.contains("SECRETVALUE"));

      if home.len() > 1 {
         assert!(!written.contains(&home), "{written}");
         assert!(written.contains("~/Library/Application Support/PrismShade/Runtime"));
      }

      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn a_large_log_is_kept_as_the_previous_one() {
      let folder = scratch("rotate");
      let path = folder.join("global.log");

      fs::write(&path, "x".repeat(100)).unwrap();

      let mut log = GlobalLog::open_rotating_at(&path, 50).unwrap();

      log.section("Play");
      drop(log);

      assert_eq!(fs::read_to_string(folder.join("global.log.1")).unwrap(), "x".repeat(100));
      assert!(fs::read_to_string(&path).unwrap().contains("Play"));

      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn the_global_log_is_private_and_a_planted_link_is_not_followed() {
      use std::os::unix::fs::{symlink, PermissionsExt};

      let folder = scratch("private");
      let target = folder.join("elsewhere.txt");
      let path = folder.join("global.log");

      fs::write(&target, "keep").unwrap();
      symlink(&target, &path).unwrap();

      assert!(GlobalLog::open(&path).is_err(), "a symlink is refused");
      assert_eq!(fs::read_to_string(&target).unwrap(), "keep");

      fs::remove_file(&path).unwrap();
      drop(GlobalLog::open(&path).unwrap());

      assert_eq!(fs::metadata(&path).unwrap().permissions().mode() & 0o777, 0o600);

      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn roblox_output_reaches_the_global_log_cleaned_and_the_raw_file_goes() {
      let folder = scratch("relay");
      let global = folder.join("global.log");
      let home = std::env::var("HOME").unwrap_or_default();
      let (relay, mut stdout, mut stderr) = OutputRelay::start_in(&folder, &global, OUTPUT_BUDGET_BYTES).unwrap();

      writeln!(stdout, "loaded with ticket=ABC123 from {home}/Library").unwrap();
      write!(stderr, "dyld: incompatible architecture\nlast line without a newline").unwrap();
      drop((stdout, stderr));
      relay.finish();

      let written = fs::read_to_string(&global).unwrap();

      assert!(written.contains("Z roblox   loaded with ticket=REDACTED"), "{written}");
      assert!(!written.contains("ABC123"));
      assert!(written.contains("Z roblox   dyld: incompatible architecture"));
      assert!(written.contains("Z roblox   last line without a newline"), "an unfinished last line is kept");

      if home.len() > 1 {
         assert!(!written.contains(&home));
      }

      let leftovers: Vec<_> = fs::read_dir(&folder)
         .unwrap()
         .flatten()
         .filter(|entry| entry.file_name().to_string_lossy().starts_with(RAW_OUTPUT_PREFIX))
         .collect();

      assert!(leftovers.is_empty(), "the raw output is removed");

      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn the_account_name_told_on_one_line_is_replaced_on_the_lines_after_it() {
      let folder = scratch("remembered");
      let global = folder.join("global.log");
      let (relay, mut stdout, _stderr) = OutputRelay::start_in(&folder, &global, OUTPUT_BUDGET_BYTES).unwrap();

      writeln!(stdout, r#"joined {{\"UserId\"%3a2228760992%2c\"UserName\"%3a\"harper9\"%2c\"x\"%3a1}}"#).unwrap();
      writeln!(stdout, "[FLog::Error] Asset failed in Workspace.harper9.Animation.AnimationId").unwrap();
      drop(stdout);
      relay.finish();

      let written = fs::read_to_string(&global).unwrap();

      assert!(!written.contains("harper9") && !written.contains("2228760992"), "{written}");
      assert!(written.contains("Asset failed in Workspace.user.Animation.AnimationId"), "{written}");

      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn output_is_copied_while_roblox_runs_not_only_at_the_end() {
      let folder = scratch("live");
      let global = folder.join("global.log");
      let (relay, mut stdout, _stderr) = OutputRelay::start_in(&folder, &global, OUTPUT_BUDGET_BYTES).unwrap();

      writeln!(stdout, "first line while running").unwrap();

      let deadline = std::time::Instant::now() + Duration::from_secs(5);
      let mut seen = false;

      while std::time::Instant::now() < deadline && !seen {
         seen = fs::read_to_string(&global).is_ok_and(|text| text.contains("first line while running"));
         thread::sleep(Duration::from_millis(50));
      }

      assert!(seen, "the line reached the global log before Roblox ended");

      relay.finish();
      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn a_flood_of_output_is_limited_and_says_so() {
      let folder = scratch("flood");
      let global = folder.join("global.log");
      let (relay, mut stdout, _stderr) = OutputRelay::start_in(&folder, &global, 2000).unwrap();

      for number in 0..500 {
         writeln!(stdout, "noise line number {number} with some padding").unwrap();
      }

      relay.finish();

      let written = fs::read_to_string(&global).unwrap();

      assert!(written.contains("noise line number 0 "));
      assert!(!written.contains("noise line number 499 "));
      assert_eq!(written.matches("the rest is not kept").count(), 1);
      assert!(written.len() < 6000, "{} bytes", written.len());

      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn a_very_long_line_is_cut() {
      let folder = scratch("long");
      let global = folder.join("global.log");
      let (relay, mut stdout, _stderr) = OutputRelay::start_in(&folder, &global, OUTPUT_BUDGET_BYTES).unwrap();

      writeln!(stdout, "{}", "a".repeat(10_000)).unwrap();
      relay.finish();

      let written = fs::read_to_string(&global).unwrap();

      assert!(written.contains("[line cut]"));
      assert!(written.len() < 5000);

      fs::remove_dir_all(folder).unwrap();
   }

   #[test]
   fn raw_output_left_by_a_closed_launcher_is_removed_once_it_is_old() {
      let folder = scratch("stale");
      let old = folder.join(format!("{RAW_OUTPUT_PREFIX}1-1"));
      let fresh = folder.join(format!("{RAW_OUTPUT_PREFIX}2-2"));
      let other = folder.join("unrelated.txt");

      for path in [&old, &fresh, &other] {
         fs::write(path, "x").unwrap();
      }

      File::options()
         .write(true)
         .open(&old)
         .unwrap()
         .set_modified(SystemTime::now() - Duration::from_secs(3 * 24 * 3600))
         .unwrap();
      remove_old_raw_outputs(&folder);

      assert!(!old.exists());
      assert!(fresh.exists() && other.exists());

      fs::remove_dir_all(folder).unwrap();
   }
}
