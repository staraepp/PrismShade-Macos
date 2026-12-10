use std::fs::File;
use std::io::{BufRead, BufReader};
use std::path::{Path, PathBuf};

use serde::Serialize;

const BEGIN_MARKER: &str = "SESSION begin";
const END_MARKER: &str = "SESSION end";
const LOADED_MARKER: &str = " loaded pid=";
const PROFILE_MARKER: &str = "GAME PROFILE ";
const GPU_MARKER: &str = "GPU name=";
const BYPASS_MARKER: &str = "BYPASS ";
const DEPTH_ATTACHMENT_MARKER: &str = "DEPTHATT ";
const DEPTH_RESOLVE_MARKER: &str = "DEPTHRESOLVE ";
const FIRST_PRESENT_MARKER: &str = "first present";
const GPU_WATCHDOG_MARKER: &str = "GPU WATCHDOG the GPU has not answered";
const MOST_BYPASS_REASONS: usize = 6;

/// What the runtime's journal says about the newest session of one game, read from the file the
/// runtime writes (ADR 0023). It describes what was observed and nothing more.
#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct SessionSummary {
   pub file: String,
   pub started: Option<String>,
   /// False when the runtime never wrote its end line: the game crashed, was force-quit, or is
   /// still running.
   pub ended_cleanly: bool,
   pub runtime: Option<String>,
   pub profile: Option<String>,
   pub gpu: Option<String>,
   pub drew_a_frame: bool,
   pub presents: Option<u64>,
   pub graded_frames: Option<u64>,
   pub depth_attachment: Option<String>,
   pub depth_resolve: Option<String>,
   pub depth_clears: Option<String>,
   /// Set when the runtime ended the game because the GPU stopped answering.
   pub gpu_watchdog: Option<String>,
   pub bypass_reasons: Vec<BypassReason>,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
pub struct BypassReason {
   pub reason: String,
   pub count: u64,
}

/// The newest journal written for a game whose process is called `process_name`, summarised.
pub fn latest(journals: &Path, process_name: &str) -> Option<SessionSummary> {
   let wanted = journal_process_name(process_name);
   let mut names: Vec<String> = std::fs::read_dir(journals)
      .ok()?
      .filter_map(|entry| entry.ok())
      .filter_map(|entry| entry.file_name().into_string().ok())
      .filter(|name| process_of_journal(name).is_some_and(|process| process == wanted))
      .collect();

   names.sort();

   let newest = names.pop()?;
   let file = journals.join(&newest);

   summarize_file(&newest, &file)
}

/// How the runtime writes a process name into a journal file name: letters and digits only.
pub fn journal_process_name(process_name: &str) -> String {
   process_name.chars().filter(|letter| letter.is_alphanumeric()).collect()
}

fn process_of_journal(name: &str) -> Option<&str> {
   let stem = name.strip_suffix(".log")?;
   let (before_pid, _pid) = stem.rsplit_once('-')?;
   let (_started, process) = before_pid.split_once('-')?;

   Some(process)
}

fn summarize_file(name: &str, file: &PathBuf) -> Option<SessionSummary> {
   let reader = BufReader::new(File::open(file).ok()?);
   let lines = reader.split(b'\n').map_while(Result::ok).map(|bytes| String::from_utf8_lossy(&bytes).into_owned());

   Some(summarize(name, lines))
}

/// The tag and the message of one journal line, which reads `+ 12.345 tag  message`.
fn split_line(line: &str) -> Option<(&str, &str)> {
   let rest = line.strip_prefix('+')?.trim_start();
   let (_seconds, rest) = rest.split_once(char::is_whitespace)?;
   let rest = rest.trim_start();
   let (tag, message) = rest.split_once(char::is_whitespace)?;

   Some((tag, message.trim_start()))
}

fn value_after<'a>(message: &'a str, key: &str) -> Option<&'a str> {
   let start = message.find(key)? + key.len();
   let rest = &message[start..];
   let end = rest.find(char::is_whitespace).unwrap_or(rest.len());

   Some(&rest[..end])
}

fn gpu_name(message: &str) -> Option<String> {
   let start = message.find(GPU_MARKER)? + GPU_MARKER.len();
   let rest = message[start..].strip_prefix('"')?;
   let end = rest.find('"')?;

   Some(rest[..end].to_string())
}

pub fn summarize(name: &str, lines: impl Iterator<Item = String>) -> SessionSummary {
   let mut summary = SessionSummary {
      file: name.to_string(),
      ..SessionSummary::default()
   };

   for line in lines {
      let Some((tag, message)) = split_line(&line) else {
         continue;
      };

      match tag {
         "session" if message.starts_with(BEGIN_MARKER) => {
            summary.started = value_after(message, "utc=").map(str::to_string);
         }
         "session" if message.starts_with(END_MARKER) => summary.ended_cleanly = true,
         "scene" => note_scene_line(&mut summary, message),
         "rce" => {
            if let Some(attachment) = message.strip_prefix(DEPTH_ATTACHMENT_MARKER) {
               summary.depth_attachment = Some(attachment.trim().to_string());
            }
         }
         "depth" => {
            if let Some(resolve) = message.strip_prefix(DEPTH_RESOLVE_MARKER) {
               summary.depth_resolve = Some(resolve.trim().to_string());
            }
         }
         "fx" => {
            if let Some(reason) = message.strip_prefix(BYPASS_MARKER) {
               note_bypass(&mut summary.bypass_reasons, reason.trim());
            }
         }
         "heartbeat" => note_heartbeat(&mut summary, message),
         "watchdog" if message.starts_with(GPU_WATCHDOG_MARKER) => {
            summary.gpu_watchdog = Some(message.trim_start_matches("GPU WATCHDOG ").to_string());
         }
         _ => {}
      }
   }

   summary.bypass_reasons.sort_by(|left, right| right.count.cmp(&left.count));
   summary.bypass_reasons.truncate(MOST_BYPASS_REASONS);

   summary
}

fn note_scene_line(summary: &mut SessionSummary, message: &str) {
   if message.contains(LOADED_MARKER) {
      summary.runtime = Some(message.to_string());
   } else if let Some(profile) = message.strip_prefix(PROFILE_MARKER) {
      summary.profile = Some(profile.trim().to_string());
   } else if message.contains(GPU_MARKER) {
      summary.gpu = gpu_name(message);
   } else if message.contains(FIRST_PRESENT_MARKER) {
      summary.drew_a_frame = true;
   }
}

fn note_bypass(reasons: &mut Vec<BypassReason>, reason: &str) {
   match reasons.iter_mut().find(|known| known.reason == reason) {
      Some(known) => known.count += 1,
      None => reasons.push(BypassReason {
         reason: reason.to_string(),
         count: 1,
      }),
   }
}

fn note_heartbeat(summary: &mut SessionSummary, message: &str) {
   let number = |key: &str| value_after(message, key).and_then(|text| text.parse::<u64>().ok());

   if let Some(presents) = number("presents=") {
      summary.presents = Some(presents);
   }

   if let Some(grades) = number("grades=") {
      summary.graded_frames = Some(grades);
   }

   if let Some(start) = message.find("depth_clears=") {
      let text = &message[start + "depth_clears=".len()..];
      let end = text.find(char::is_whitespace).unwrap_or(text.len());

      summary.depth_clears = Some(text[..end].to_string());
   }
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::fs;

   const SESSION: &str = "\
+    0.009 session    SESSION begin utc=2026-10-10T15:57:09Z pid=73212 process=The Sims 4
+    0.001 scene      PrismShade 0.1.0 revision=c55e43157fd9 profile=strict loaded pid=73212 loader=game
+    0.001 scene      GAME PROFILE sims4 process=The Sims 4 depth=standard (not measured)
+    1.840 scene      GPU name=\"Apple M2 Pro\" apple_family=1 unified_memory=1 low_power=0 removable=0 process=arm64
+    1.904 scene      first present via drawable present
+    1.968 rce        DEPTHATT fmt=252 1920x1018 samples=1 usage=0x5 load=2 store=1 clear=0.000
+    1.975 depth      DEPTHRESOLVE max filter verified on Apple M2 Pro: fmt=252 samples=4 max=0.8000
+    2.090 fx         BYPASS enabled effects are still compiling or failed
+    9.000 fx         BYPASS enabled effects are still compiling or failed
+   12.000 fx         BYPASS paused, frames with effects were too slow on the GPU
+    5.000 heartbeat  HEARTBEAT utc=2026-10-10T17:56:45Z presents=100 grades=90 gpu_allocated=1MiB depth_clears=reversed(zero=40,one=0,other=0)
+    9.000 heartbeat  HEARTBEAT utc=2026-10-10T17:56:50Z presents=638 grades=600 gpu_allocated=1MiB depth_clears=reversed(zero=90,one=0,other=0)
";

   fn lines(text: &str) -> impl Iterator<Item = String> + '_ {
      text.lines().map(str::to_string)
   }

   #[test]
   fn reads_what_the_runtime_observed() {
      let summary = summarize("a.log", lines(SESSION));

      assert_eq!(summary.started.as_deref(), Some("2026-10-10T15:57:09Z"));
      assert_eq!(summary.gpu.as_deref(), Some("Apple M2 Pro"));
      assert!(summary.drew_a_frame);
      assert_eq!(summary.profile.as_deref(), Some("sims4 process=The Sims 4 depth=standard (not measured)"));
      assert_eq!(summary.presents, Some(638));
      assert_eq!(summary.graded_frames, Some(600));
      assert_eq!(summary.depth_clears.as_deref(), Some("reversed(zero=90,one=0,other=0)"));
      assert!(summary.depth_attachment.as_deref().is_some_and(|text| text.starts_with("fmt=252")));
      assert!(summary.depth_resolve.as_deref().is_some_and(|text| text.starts_with("max filter")));
   }

   #[test]
   fn reads_the_line_the_runtime_writes_when_it_ends_a_game_on_a_stalled_gpu() {
      let journal = format!(
         "{SESSION}+  30.000 watchdog   GPU WATCHDOG the GPU has not answered for 8 seconds, so the game is ending before it hangs macOS\n"
      );
      let summary = summarize("a.log", lines(&journal));

      assert!(summary.gpu_watchdog.as_deref().is_some_and(|text| text.starts_with("the GPU has not answered for 8 seconds")));
      assert_eq!(summarize("a.log", lines(SESSION)).gpu_watchdog, None);
   }

   #[test]
   fn a_session_without_an_end_line_did_not_end_cleanly() {
      assert!(!summarize("a.log", lines(SESSION)).ended_cleanly);

      let ended = format!("{SESSION}+ 20.000 session    SESSION end clean after 20.0s\n");

      assert!(summarize("a.log", lines(&ended)).ended_cleanly);
   }

   #[test]
   fn counts_each_bypass_reason_and_lists_the_most_common_first() {
      let summary = summarize("a.log", lines(SESSION));

      assert_eq!(summary.bypass_reasons.len(), 2);
      assert_eq!(summary.bypass_reasons[0].count, 2);
      assert!(summary.bypass_reasons[0].reason.contains("still compiling"));
   }

   #[test]
   fn an_empty_or_broken_journal_gives_an_empty_summary() {
      let summary = summarize("a.log", lines("garbage\n+ not a line\n"));

      assert_eq!(summary.started, None);
      assert!(!summary.drew_a_frame);
      assert!(summary.bypass_reasons.is_empty());
   }

   #[test]
   fn journal_names_belong_to_the_process_that_wrote_them() {
      assert_eq!(journal_process_name("The Sims 4"), "TheSims4");
      assert_eq!(process_of_journal("20261010T155709Z-TheSims4-73212.log"), Some("TheSims4"));
      assert_eq!(process_of_journal("notes.txt"), None);
   }

   #[test]
   fn finds_the_newest_journal_of_one_game() {
      let root = std::env::temp_dir().join(format!("prismshade-games-session-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);
      fs::create_dir_all(&root).unwrap();

      fs::write(root.join("20261009T100000Z-TheSims4-1.log"), "+ 0.001 session    SESSION begin utc=old pid=1\n").unwrap();
      fs::write(root.join("20261010T100000Z-TheSims4-2.log"), "+ 0.001 session    SESSION begin utc=new pid=2\n").unwrap();
      fs::write(root.join("20261011T100000Z-RobloxPlayer-3.log"), "+ 0.001 session    SESSION begin utc=other pid=3\n").unwrap();

      let summary = latest(&root, "The Sims 4").unwrap();

      assert_eq!(summary.started.as_deref(), Some("new"));
      assert!(latest(&root, "Stray").is_none());

      fs::remove_dir_all(root).unwrap();
   }
}
