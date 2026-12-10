// The effects runtime's lines, read back for Diagnostics from the newest Roblox session log
// (ADR 0059). The runtime writes them to the "fx" channel, and each session opens with
// "START pid=<pid> process=<name> time=<time>". The log is a file per session, so the newest one
// is the last game.

use std::fs;
use std::path::{Path, PathBuf};

use serde::Serialize;

use crate::controls;

const ROBLOX_PROCESS: &str = "RobloxPlayer";
const EFFECTS_CHANNEL: &str = "fx";
const START: &str = "START ";
const SESSION_BEGIN: &str = "SESSION begin";
// A session log stops at 8 MiB, so this reads all of it.
const MAXIMUM_READ_BYTES: u64 = 9 * 1024 * 1024;
const TAIL_LINES: usize = 40;
const CAP_NOTICE: &str = "JOURNAL size cap reached";

#[derive(Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct EffectsSession {
   pid: Option<u32>,
   started: Option<String>,
   frame: Option<String>,
   rendering: Vec<String>,
   failed: Vec<String>,
   faults: Vec<String>,
   log_tail: String,
   // False when the session log passed its size cap, so loads and faults after that may be missing.
   whole_session: bool,
}

impl EffectsSession {
   /// The same session with `clean` applied to every line of text.
   pub fn cleaned(self, clean: impl Fn(&str) -> String) -> EffectsSession {
      EffectsSession {
         started: self.started.map(|text| clean(&text)),
         frame: self.frame.map(|text| clean(&text)),
         rendering: self.rendering.iter().map(|text| clean(text)).collect(),
         failed: self.failed.iter().map(|text| clean(text)).collect(),
         faults: self.faults.iter().map(|text| clean(text)).collect(),
         log_tail: clean(&self.log_tail),
         ..self
      }
   }
}

/// The newest Roblox session's effects, from the session logs in `folder`.
pub fn last_roblox_session(folder: &Path) -> Option<EffectsSession> {
   let (pid, path) = newest_roblox_log(folder)?;

   summary_of_log(pid, &fs::read_to_string(path).ok()?)
}

fn newest_roblox_log(folder: &Path) -> Option<(u32, PathBuf)> {
   let infix = format!("-{ROBLOX_PROCESS}-");
   let mut names: Vec<String> = fs::read_dir(folder)
      .ok()?
      .filter_map(|entry| entry.ok())
      .filter_map(|entry| entry.file_name().into_string().ok())
      .filter(|name| name.ends_with(".log") && name.contains(&infix))
      .collect();

   names.sort();

   let name = names.pop()?;
   let pid = name
      .strip_suffix(".log")?
      .rsplit('-')
      .next()?
      .parse()
      .ok()?;
   let path = folder.join(&name);
   let too_large = path.metadata().map(|metadata| metadata.len() > MAXIMUM_READ_BYTES).unwrap_or(true);

   (!too_large).then_some((pid, path))
}

fn summary_of_log(pid: u32, log: &str) -> Option<EffectsSession> {
   let mut effects: Vec<&str> = Vec::new();
   let mut started: Option<String> = None;

   for line in log.lines() {
      let Some((channel, text)) = controls::journal_parts(line) else {
         continue;
      };

      if channel == EFFECTS_CHANNEL {
         effects.push(text);
      } else if text.starts_with(SESSION_BEGIN) && started.is_none() {
         started = text
            .split(' ')
            .find_map(|word| word.strip_prefix("utc="))
            .map(str::to_string);
      }
   }

   if effects.is_empty() {
      return None;
   }

   let opens_with_start = effects.first().is_some_and(|line| line.starts_with(START));
   let mut session = String::new();

   if !opens_with_start {
      session.push_str(&format!(
         "{START}pid={pid} process={ROBLOX_PROCESS} time={}\n",
         started.as_deref().unwrap_or("unknown")
      ));
   }

   session.push_str(&effects.join("\n"));

   Some(summary_of(&session, !log.contains(CAP_NOTICE)))
}

// The session's text opens with its START line.
fn summary_of(session_text: &str, whole_session: bool) -> EffectsSession {
   let session: Vec<&str> = session_text.lines().collect();
   let start_line = session.first().copied().unwrap_or_default();
   let mut summary = EffectsSession {
      pid: value_of(start_line, "pid").and_then(|pid| pid.parse().ok()),
      started: value_of(start_line, "time").map(str::to_string),
      log_tail: controls::last_lines(&session.join("\n"), TAIL_LINES),
      whole_session,
      ..EffectsSession::default()
   };
   // Each effect's newest compile or build decides whether it failed.
   let mut outcomes: Vec<(&str, bool)> = Vec::new();

   for line in &session {
      if let Some(frame) = line.strip_prefix("FRAME ") {
         summary.frame = Some(frame.to_string());
      } else if let Some(rendering) = line.strip_prefix("RENDERING ") {
         summary.rendering = if rendering == "nothing" {
            Vec::new()
         } else {
            rendering.split(", ").map(str::to_string).collect()
         };
      } else if let Some(fault) = line.strip_prefix("FAULT ") {
         summary.faults.push(fault.to_string());
      } else if let Some((name, succeeded)) = line
         .strip_prefix("COMPILE ")
         .or_else(|| line.strip_prefix("BUILD "))
         .and_then(outcome_of)
      {
         outcomes.retain(|(known, _)| *known != name);
         outcomes.push((name, succeeded));
      }
   }

   summary.failed = outcomes
      .into_iter()
      .filter(|(_, succeeded)| !succeeded)
      .map(|(name, _)| name.to_string())
      .collect();

   summary
}

// "key=value" in a START line; values hold no spaces.
fn value_of<'a>(line: &'a str, key: &str) -> Option<&'a str> {
   line
      .split(' ')
      .find_map(|word| word.strip_prefix(key)?.strip_prefix('='))
}

// "<effect> ok 1920x1080 ..." or "<effect> failed 1920x1080 ...". Effect file
// names can hold spaces, so the outcome is the first "ok" or "failed" that a
// frame size follows; compiler errors come later in the line.
fn outcome_of(rest: &str) -> Option<(&str, bool)> {
   [(" ok ", true), (" failed ", false)]
      .into_iter()
      .flat_map(|(word, succeeded)| {
         rest
            .match_indices(word)
            .filter(move |(position, _)| {
               rest[position + word.len()..].starts_with(|character: char| character.is_ascii_digit())
            })
            .map(move |(position, _)| (position, succeeded))
      })
      .min_by_key(|(position, _)| *position)
      .map(|(position, succeeded)| (&rest[..position], succeeded))
}

#[cfg(test)]
mod tests {
   use std::fs;

   use super::*;

   fn journal(lines: &[(&str, &str)]) -> String {
      lines
         .iter()
         .enumerate()
         .map(|(index, (channel, text))| format!("+{:>9.3} {channel:<10} {text}\n", index as f64 * 0.5))
         .collect()
   }

   const SESSION: [(&str, &str); 14] = [
      ("session", "SESSION begin utc=2026-09-26T01:20:00Z pid=20 process=RobloxPlayer log=x.log"),
      ("fx", "START pid=20 process=RobloxPlayer time=2026-09-26T01:20:00-0500"),
      ("fx", "DISCOVER 3 effects, 1 include directories, preset /p/Glossy.ini"),
      ("fx", "COMPILE qUINT_ssr.fx ok 1920x1018 40ms entry=4 techniques=1"),
      ("fx", "COMPILE Zeal_RimLight (1).fx failed 1920x1018 0ms entry=0 techniques=0 : x.fx(3, 1): error: ok 5"),
      ("fx", "COMPILE Deband.fx failed 1920x1018 0ms entry=0 techniques=1 : broken"),
      ("fx", "COMPILE Deband.fx ok 1920x1018 12ms entry=2 techniques=1"),
      ("fx", "BUILD qUINT_ssr.fx ok 1920x1018 3ms"),
      ("scene", "frame 4"),
      ("heartbeat", "HEARTBEAT utc=2026-09-26T01:21:00Z footprint=900MiB"),
      ("fx", "FRAME 1920x1018 RGB10A2"),
      ("fx", "RENDERING SSR@qUINT_ssr.fx, Deband@Deband.fx"),
      ("fx", "FAULT Turned off Deband.fx: the GPU faulted after its settings changed (timeout)."),
      ("session", "SESSION end clean after 61.0s"),
   ];

   #[test]
   fn summarises_the_effects_in_a_session_log() {
      let session = summary_of_log(20, &journal(&SESSION)).unwrap();

      assert_eq!(session.pid, Some(20));
      assert_eq!(session.started.as_deref(), Some("2026-09-26T01:20:00-0500"));
      assert_eq!(session.frame.as_deref(), Some("1920x1018 RGB10A2"));
      assert_eq!(session.rendering, vec!["SSR@qUINT_ssr.fx", "Deband@Deband.fx"]);
      assert_eq!(session.failed, vec!["Zeal_RimLight (1).fx"]);
      assert_eq!(session.faults.len(), 1);
      assert!(session.log_tail.starts_with("START pid=20") || session.log_tail.contains("COMPILE"));
      assert!(!session.log_tail.contains("HEARTBEAT"), "other channels stay out");
      assert!(session.whole_session);
   }

   #[test]
   fn a_session_without_a_start_line_gets_one_from_its_file_name_and_begin_line() {
      let log = journal(&[
         ("session", "SESSION begin utc=2026-10-16T20:00:00Z pid=77 process=RobloxPlayer log=y.log"),
         ("fx", "FRAME 800x600 BGRA8"),
      ]);
      let session = summary_of_log(77, &log).unwrap();

      assert_eq!(session.pid, Some(77));
      assert_eq!(session.started.as_deref(), Some("2026-10-16T20:00:00Z"));
      assert_eq!(session.frame.as_deref(), Some("800x600 BGRA8"));
   }

   #[test]
   fn a_log_that_passed_its_size_cap_is_not_a_whole_session() {
      let mut lines = SESSION.to_vec();

      lines.insert(8, ("journal", "JOURNAL size cap reached, only lines that explain a failure follow"));

      assert!(!summary_of_log(20, &journal(&lines)).unwrap().whole_session);
   }

   #[test]
   fn a_session_with_no_effects_lines_has_none() {
      assert_eq!(
         summary_of_log(1, &journal(&[("session", "SESSION begin utc=t pid=1 process=RobloxPlayer log=z.log"), ("scene", "frame 1")])),
         None
      );
      assert_eq!(summary_of_log(1, ""), None);
   }

   #[test]
   fn the_newest_roblox_session_log_is_read_and_other_processes_are_not() {
      let folder = std::env::temp_dir().join(format!("prismshade-effects-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();

      fs::write(
         folder.join("20261016T190000Z-RobloxPlayer-10.log"),
         journal(&[("fx", "START pid=10 process=RobloxPlayer time=t10"), ("fx", "FRAME 1280x720 RGB10A2")]),
      )
      .unwrap();
      fs::write(
         folder.join("20261016T200000Z-RobloxPlayer-20.log"),
         journal(&[("fx", "START pid=20 process=RobloxPlayer time=t20"), ("fx", "FRAME 1920x1018 RGB10A2")]),
      )
      .unwrap();
      fs::write(
         folder.join("20261016T210000Z-prismshade-render-30.log"),
         journal(&[("fx", "START pid=30 process=other time=t30"), ("fx", "FRAME 1x1 RGB10A2")]),
      )
      .unwrap();

      let session = last_roblox_session(&folder).unwrap();

      assert_eq!(session.pid, Some(20));
      assert_eq!(session.frame.as_deref(), Some("1920x1018 RGB10A2"));
      assert_eq!(last_roblox_session(&folder.join("missing")), None);

      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn outcome_of_reads_names_that_hold_spaces() {
      assert_eq!(outcome_of("Zeal_RimLight (1).fx failed 1920x1018 0ms : x"), Some(("Zeal_RimLight (1).fx", false)));
      assert_eq!(outcome_of("Deband.fx ok 1920x1018 12ms"), Some(("Deband.fx", true)));
      assert_eq!(outcome_of("nothing here"), None);
   }
}
