use std::fs;
use std::path::Path;
use std::process::Command;

use serde::Serialize;

use crate::controls;
use crate::effects_log::{self, EffectsSession};
use crate::log_scrub::scrub_for_this_mac;
use crate::session_journal::{self, SessionJournal};
use crate::youtube_background;

const LOG_TAIL_LINES: usize = 60;
const SESSIONS_SHOWN: usize = 3;

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct MacInfo {
   macos_version: Option<String>,
   macos_build: Option<String>,
   model: Option<String>,
   chip: Option<String>,
   memory_bytes: Option<u64>,
   architecture: &'static str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Diagnostics {
   mac: MacInfo,
   last_banner: Option<String>,
   last_gpu: Option<String>,
   youtube_problem: Option<String>,
   global_log_tail: String,
   effects: Option<EffectsSession>,
   /// The newest Roblox sessions' logs, newest first. They outlive a restart.
   sessions: Vec<SessionJournal>,
}

/// Facts for bug reports: this Mac, the runtime's most recent load banner and the GPU it drew on,
/// the effects in the last Roblox session, the newest session logs and the end of the global log
/// (ADR 0059). Reads only. A log written before the logs were cleaned may still hold a name or a
/// home folder, so everything read is cleaned again.
pub fn collect(global_log: &Path, session_journals: &Path) -> Diagnostics {
   let log = fs::read_to_string(global_log).unwrap_or_default();
   let sessions: Vec<SessionJournal> = session_journal::recent(session_journals, SESSIONS_SHOWN)
      .into_iter()
      .map(cleaned_session)
      .collect();
   let last_banner = sessions.iter().find_map(|session| session.banner.clone());
   let last_gpu = sessions.iter().find_map(|session| session.gpu.clone());

   Diagnostics {
      mac: mac_info(),
      last_banner,
      last_gpu,
      youtube_problem: youtube_background::last_problem().map(|problem| scrub_for_this_mac(&problem)),
      global_log_tail: scrub_for_this_mac(&controls::last_lines(&log, LOG_TAIL_LINES)),
      effects: effects_log::last_roblox_session(session_journals).map(cleaned_effects),
      sessions,
   }
}

fn cleaned_session(session: SessionJournal) -> SessionJournal {
   SessionJournal {
      last_heartbeat: session.last_heartbeat.map(|text| scrub_for_this_mac(&text)),
      banner: session.banner.map(|text| scrub_for_this_mac(&text)),
      gpu: session.gpu.map(|text| scrub_for_this_mac(&text)),
      tail: scrub_for_this_mac(&session.tail),
      ..session
   }
}

fn cleaned_effects(effects: EffectsSession) -> EffectsSession {
   effects.cleaned(scrub_for_this_mac)
}

fn mac_info() -> MacInfo {
   MacInfo {
      macos_version: output_of("/usr/bin/sw_vers", &["-productVersion"]),
      macos_build: output_of("/usr/bin/sw_vers", &["-buildVersion"]),
      model: output_of("/usr/sbin/sysctl", &["-n", "hw.model"]),
      chip: output_of("/usr/sbin/sysctl", &["-n", "machdep.cpu.brand_string"]),
      memory_bytes: output_of("/usr/sbin/sysctl", &["-n", "hw.memsize"]).and_then(|text| text.parse().ok()),
      architecture: std::env::consts::ARCH,
   }
}

fn output_of(program: &str, arguments: &[&str]) -> Option<String> {
   let output = Command::new(program).args(arguments).output().ok()?;
   let text = String::from_utf8_lossy(&output.stdout).trim().to_string();

   (output.status.success() && !text.is_empty()).then_some(text)
}

#[cfg(test)]
mod tests {
   use super::*;

   fn journal_with(name: &str, lines: &[&str]) -> (std::path::PathBuf, String) {
      let folder = std::env::temp_dir().join(format!("prismshade-diagnostics-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();

      let text: String = lines.iter().map(|line| format!("{line}\n")).collect();

      (folder, text)
   }

   #[test]
   fn the_banner_and_gpu_come_from_the_newest_session_logs() {
      let (folder, older) = journal_with(
         "banner",
         &[
            "+    0.100 session    SESSION begin utc=2026-10-15T10:00:00Z pid=1 process=RobloxPlayer",
            "+    0.200 scene      PrismShade 0.1.0 revision=a profile=strict loaded pid=1 loader=dyld-insert",
            "+    0.300 scene      GPU name=\"AMD Radeon Pro 5500M\" apple_family=0 unified_memory=0 process=x86_64",
         ],
      );
      let newer = [
         "+    0.100 session    SESSION begin utc=2026-10-16T10:00:00Z pid=2 process=RobloxPlayer",
         "+    0.200 scene      PrismShade 0.1.0 revision=b profile=strict loaded pid=2 loader=dyld-insert",
         "+    0.300 scene      GPU name=\"Apple M2 Pro\" apple_family=1 unified_memory=1 process=arm64",
      ]
      .join("\n");

      fs::write(folder.join("20261015T100000Z-RobloxPlayer-1.log"), older).unwrap();
      fs::write(folder.join("20261016T100000Z-RobloxPlayer-2.log"), newer).unwrap();

      let diagnostics = collect(&folder.join("global.log"), &folder);

      assert_eq!(
         diagnostics.last_banner.as_deref(),
         Some("PrismShade 0.1.0 revision=b profile=strict loaded pid=2 loader=dyld-insert")
      );
      assert!(diagnostics.last_gpu.as_deref().unwrap().contains("Apple M2 Pro"));
      assert_eq!(diagnostics.sessions.len(), 2);

      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn a_log_from_before_the_logs_were_cleaned_is_cleaned_when_it_is_read() {
      let home = std::env::var("HOME").unwrap_or_default();
      let (folder, text) = journal_with(
         "clean",
         &[
            "+    0.100 session    SESSION begin utc=2026-10-16T10:00:00Z pid=2 process=RobloxPlayer",
            &format!("+    0.200 scene      config at {home}/Library/x ticket=SECRET9"),
         ],
      );

      fs::write(folder.join("20261016T100000Z-RobloxPlayer-2.log"), text).unwrap();
      fs::write(
         folder.join("global.log"),
         format!("2026-10-16T10:00:00Z launcher  runtime {home}/Library/y ticket=SECRET9\n"),
      )
      .unwrap();

      let diagnostics = collect(&folder.join("global.log"), &folder);
      let everything = format!("{} {}", diagnostics.global_log_tail, diagnostics.sessions[0].tail);

      assert!(!everything.contains("SECRET9"), "{everything}");

      if home.len() > 1 {
         assert!(!everything.contains(&home), "{everything}");
      }

      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn reports_this_architecture() {
      assert!(!mac_info().architecture.is_empty());
   }
}
