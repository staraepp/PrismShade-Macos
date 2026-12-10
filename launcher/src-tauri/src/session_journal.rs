use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::Path;

use serde::Serialize;

use crate::controls::journal_text as text_of;

const HEAD_BYTES: u64 = 64 * 1024;
const TAIL_BYTES: u64 = 256 * 1024;
const TAIL_LINES: usize = 14;
const BANNER_MARKER: &str = " loaded pid=";
const GPU_PREFIX: &str = "GPU name=";

/// What one Roblox session's journal says, from its first and last lines. The runtime writes
/// the journals (ADR 0023); they survive a restart, which the files in /tmp do not.
#[derive(Serialize, Debug, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct SessionJournal {
   pub file: String,
   pub started: Option<String>,
   /// False when the runtime never wrote its end line: Roblox crashed, was force-quit, or
   /// the Mac restarted.
   pub ended_cleanly: bool,
   pub last_heartbeat: Option<String>,
   pub banner: Option<String>,
   pub gpu: Option<String>,
   pub tail: String,
}

/// The newest journals, newest first. Their names start with the UTC time the session began.
pub fn recent(folder: &Path, count: usize) -> Vec<SessionJournal> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };
   let mut names: Vec<String> = entries
      .filter_map(|entry| entry.ok())
      .filter_map(|entry| entry.file_name().into_string().ok())
      .filter(|name| name.ends_with(".log"))
      .collect();

   names.sort();
   names.reverse();

   names
      .into_iter()
      .take(count)
      .filter_map(|name| {
         let (head, tail) = read_ends(&folder.join(&name))?;

         Some(summarize(&name, &head, &tail))
      })
      .collect()
}

fn read_ends(path: &Path) -> Option<(String, String)> {
   let mut file = File::open(path).ok()?;
   let length = file.metadata().ok()?.len();

   if length <= HEAD_BYTES + TAIL_BYTES {
      let mut bytes = Vec::new();
      file.read_to_end(&mut bytes).ok()?;

      let whole = String::from_utf8_lossy(&bytes).into_owned();

      return Some((whole.clone(), whole));
   }

   let mut head = vec![0; HEAD_BYTES as usize];
   file.read_exact(&mut head).ok()?;

   file.seek(SeekFrom::Start(length - TAIL_BYTES)).ok()?;
   let mut tail = Vec::new();
   file.by_ref().take(TAIL_BYTES).read_to_end(&mut tail).ok()?;

   let tail_text = String::from_utf8_lossy(&tail).into_owned();
   // The tail starts inside a line, which is dropped.
   let whole_lines = tail_text.split_once('\n').map_or("", |(_, rest)| rest).to_string();

   Some((String::from_utf8_lossy(&head).into_owned(), whole_lines))
}

fn summarize(file: &str, head: &str, tail: &str) -> SessionJournal {
   let started = head
      .lines()
      .map(text_of)
      .find(|text| text.starts_with("SESSION begin"))
      .and_then(|text| value_after(text, "utc="));
   let banner = head
      .lines()
      .map(text_of)
      .find(|text| text.contains(BANNER_MARKER))
      .map(str::to_string);
   let gpu = head
      .lines()
      .map(text_of)
      .find(|text| text.starts_with(GPU_PREFIX))
      .map(str::to_string);
   let last_heartbeat = tail
      .lines()
      .map(text_of)
      .rev()
      .find(|text| text.starts_with("HEARTBEAT"))
      .map(str::to_string);
   let ended_cleanly = tail.lines().map(text_of).any(|text| text.starts_with("SESSION end clean"));
   let lines: Vec<&str> = tail.lines().collect();
   let first_shown = lines.len().saturating_sub(TAIL_LINES);

   SessionJournal {
      file: file.to_string(),
      started,
      ended_cleanly,
      last_heartbeat,
      banner,
      gpu,
      tail: lines[first_shown..].join("\n"),
   }
}

fn value_after(text: &str, key: &str) -> Option<String> {
   let start = text.find(key)? + key.len();

   Some(text[start..].split_whitespace().next()?.to_string())
}

#[cfg(test)]
mod tests {
   use super::*;

   const HEAD: &str = "\
+    0.005 session    SESSION begin utc=2026-10-01T20:00:10Z pid=2210 process=RobloxPlayer app_version=0.741.0.7411056 os=\"Version 26.6.2 (Build 25G83)\" model=iMac20,1
+    0.002 scene      PrismShade 0.1.0 revision=b7d71d265691 profile=strict loaded pid=2210 loader=dyld-insert
+    0.468 scene      GPU name=\"AMD Radeon Pro 5300\" apple_family=0 unified_memory=0 low_power=0 removable=0 process=x86_64
";

   fn scratch(name: &str) -> std::path::PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-journal-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();
      folder
   }

   #[test]
   fn reads_the_start_of_a_session() {
      let summary = summarize("a.log", HEAD, HEAD);

      assert_eq!(summary.started.as_deref(), Some("2026-10-01T20:00:10Z"));
      assert!(summary.banner.unwrap().ends_with("loaded pid=2210 loader=dyld-insert"));
      assert!(summary.gpu.unwrap().starts_with("GPU name=\"AMD Radeon Pro 5300\""));
   }

   #[test]
   fn a_session_without_an_end_line_did_not_end_cleanly() {
      let text = format!(
         "{HEAD}+  10.020 heartbeat  HEARTBEAT utc=2026-10-01T20:00:20Z footprint=900MiB swap=3100MiB pressure=critical\n"
      );
      let summary = summarize("a.log", &text, &text);

      assert!(!summary.ended_cleanly);
      assert_eq!(
         summary.last_heartbeat.as_deref(),
         Some("HEARTBEAT utc=2026-10-01T20:00:20Z footprint=900MiB swap=3100MiB pressure=critical")
      );
   }

   #[test]
   fn an_end_line_means_a_normal_exit_and_the_newest_heartbeat_wins() {
      let text = format!(
         "{HEAD}+   5.000 heartbeat  HEARTBEAT utc=a\n+  10.000 heartbeat  HEARTBEAT utc=b\n+  10.300 session    SESSION end clean after 10.3s\n"
      );
      let summary = summarize("a.log", &text, &text);

      assert!(summary.ended_cleanly);
      assert_eq!(summary.last_heartbeat.as_deref(), Some("HEARTBEAT utc=b"));
   }

   #[test]
   fn the_tail_keeps_the_last_lines_only() {
      let text: String = (0..40).map(|number| format!("+ {number}.000 ui         line {number}\n")).collect();
      let summary = summarize("a.log", &text, &text);

      assert_eq!(summary.tail.lines().count(), TAIL_LINES);
      assert!(summary.tail.ends_with("line 39"));
   }

   #[test]
   fn lists_the_newest_journals_first() {
      let folder = scratch("recent");

      fs::write(folder.join("20261001T100000Z-RobloxPlayer-1.log"), HEAD).unwrap();
      fs::write(folder.join("20261001T200000Z-RobloxPlayer-3.log"), HEAD).unwrap();
      fs::write(folder.join("20261001T150000Z-RobloxPlayer-2.log"), HEAD).unwrap();
      fs::write(folder.join("notes.txt"), "not a journal").unwrap();

      let found = recent(&folder, 2);

      assert_eq!(found.len(), 2);
      assert_eq!(found[0].file, "20261001T200000Z-RobloxPlayer-3.log");
      assert_eq!(found[1].file, "20261001T150000Z-RobloxPlayer-2.log");
      assert!(recent(&folder.join("missing"), 3).is_empty());

      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn a_large_journal_is_read_from_both_ends() {
      let folder = scratch("large");
      let mut text = String::from(HEAD);

      for second in 0..9000 {
         text.push_str(&format!("+{second:9}.000 fx         COMPILE filler line to make the file large enough number {second}\n"));
      }

      text.push_str("+ 9001.000 heartbeat  HEARTBEAT utc=late footprint=1MiB\n");
      text.push_str("+ 9002.000 session    SESSION end clean after 9002.0s\n");
      fs::write(folder.join("20261001T200000Z-RobloxPlayer-1.log"), &text).unwrap();

      assert!(text.len() as u64 > HEAD_BYTES + TAIL_BYTES);

      let found = recent(&folder, 1);

      assert_eq!(found[0].started.as_deref(), Some("2026-10-01T20:00:10Z"));
      assert!(found[0].ended_cleanly);
      assert_eq!(found[0].last_heartbeat.as_deref(), Some("HEARTBEAT utc=late footprint=1MiB"));
      assert!(found[0].tail.ends_with("SESSION end clean after 9002.0s"));

      fs::remove_dir_all(&folder).unwrap();
   }
}
