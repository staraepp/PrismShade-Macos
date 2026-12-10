use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};

/// The runtime writes its load banner and the layer-hook control to the session log (ADR 0059),
/// and to this file as well when a developer's run asks for the per-channel files or the
/// session log could not be opened. These are the positive controls `tools/psdev run` checks.
pub const LEGACY_SCENE_LOG: &str = "/tmp/prismshade_scene.txt";
pub const HOOK_CONTROL: &str = "nextDrawable hook installed";

#[derive(Debug, Default, PartialEq)]
pub struct RuntimeControls {
   pub banner: Option<String>,
   pub hooked: bool,
}

/// Matches the banner and hook control of exactly this process, as
/// `build/dev-run.sh` does: Roblox's crash handler can inherit the insertion
/// environment and write lines of its own. The hook control only counts after
/// that banner.
pub fn read_controls(text: &str, pid: u32) -> RuntimeControls {
   let marker = format!("loaded pid={pid} loader=");
   let hook = format!("{HOOK_CONTROL} pid={pid} ");
   let mut controls = RuntimeControls::default();

   for line in text.lines() {
      if controls.banner.is_none() {
         if line.contains(&marker) {
            controls.banner = Some(journal_text(line).trim().to_string());
         }

         continue;
      }

      if line.contains(&hook) {
         controls.hooked = true;
         break;
      }
   }

   controls
}

/// Reads what was appended to a file after a starting length, so lines from
/// earlier sessions never count. A file that shrank was recreated and is read
/// from the start.
pub struct AppendedText {
   path: PathBuf,
   offset: u64,
   text: String,
}

impl AppendedText {
   pub fn from_current_end(path: &Path) -> Self {
      let offset = path.metadata().map(|metadata| metadata.len()).unwrap_or(0);

      AppendedText {
         path: path.to_path_buf(),
         offset,
         text: String::new(),
      }
   }

   pub fn from_start(path: &Path) -> Self {
      AppendedText {
         path: path.to_path_buf(),
         offset: 0,
         text: String::new(),
      }
   }

   pub fn poll(&mut self) -> &str {
      let Ok(mut file) = File::open(&self.path) else {
         return &self.text;
      };
      let length = file.metadata().map(|metadata| metadata.len()).unwrap_or(0);

      if length < self.offset {
         self.offset = 0;
         self.text.clear();
      }

      let mut appended = Vec::new();
      let read = file
         .seek(SeekFrom::Start(self.offset))
         .and_then(|_| file.read_to_end(&mut appended));

      if let Ok(count) = read {
         self.offset += count as u64;
         self.text.push_str(&String::from_utf8_lossy(&appended));
      }

      &self.text
   }
}

/// A session log line is `+<seconds> <channel> <text>`; this is the channel and the text.
pub fn journal_parts(line: &str) -> Option<(&str, &str)> {
   let rest = line.strip_prefix('+')?;
   let after_seconds = rest.trim_start().split_once(' ').map_or("", |(_, tail)| tail).trim_start();
   let (channel, text) = after_seconds.split_once(' ').unwrap_or((after_seconds, ""));

   Some((channel, text.trim_start()))
}

/// The text of a session log line. A line without that start is returned as it is.
pub fn journal_text(line: &str) -> &str {
   journal_parts(line).map_or(line, |(_, text)| text)
}

/// What the runtime says about one Roblox process: its session log, found by the process id once
/// it exists, or the per-channel scene file when the runtime writes that instead.
pub struct SessionEvidence {
   folder: PathBuf,
   pid: Option<u32>,
   session: Option<AppendedText>,
   legacy: AppendedText,
}

impl SessionEvidence {
   /// Taken before the process starts, so lines the scene file already holds never count.
   pub fn before_launch(folder: &Path) -> Self {
      SessionEvidence {
         folder: folder.to_path_buf(),
         pid: None,
         session: None,
         legacy: AppendedText::from_current_end(Path::new(LEGACY_SCENE_LOG)),
      }
   }

   pub fn follow(&mut self, pid: u32) {
      self.pid = Some(pid);
   }

   pub fn poll(&mut self) -> &str {
      if self.session.is_none() {
         self.session = self
            .pid
            .and_then(|pid| session_log_of(&self.folder, pid))
            .map(|path| AppendedText::from_start(&path));
      }

      match self.session.as_mut() {
         Some(session) => session.poll(),
         None => self.legacy.poll(),
      }
   }
}

/// The session log of a process: `<UTC start>-<process>-<pid>.log`, the newest when a process id
/// came round again.
pub fn session_log_of(folder: &Path, pid: u32) -> Option<PathBuf> {
   let suffix = format!("-{pid}.log");
   let mut names: Vec<String> = fs::read_dir(folder)
      .ok()?
      .filter_map(|entry| entry.ok())
      .filter_map(|entry| entry.file_name().into_string().ok())
      .filter(|name| name.ends_with(&suffix))
      .collect();

   names.sort();

   names.pop().map(|name| folder.join(name))
}

pub fn last_lines(text: &str, count: usize) -> String {
   let lines: Vec<&str> = text.lines().collect();
   let start = lines.len().saturating_sub(count);

   lines[start..].join("\n")
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::fs::{self, OpenOptions};
   use std::io::Write;

   const BANNER: &str = "PrismShade 0.1.0 revision=abc profile=strict loaded pid=17407 loader=dyld-insert";

   #[test]
   fn the_banner_must_name_this_exact_pid() {
      let text = "PrismShade 0.1.0 revision=abc profile=strict loaded pid=1740 loader=dyld-insert\n";

      assert_eq!(read_controls(text, 17407), RuntimeControls::default());
      assert_eq!(read_controls(BANNER, 17407).banner.as_deref(), Some(BANNER));
   }

   const HOOK: &str = "nextDrawable hook installed pid=17407 (displaySyncHook:1 mode:default probe:0)";

   #[test]
   fn the_hook_control_counts_only_after_the_banner() {
      let before = format!("{HOOK}\n{BANNER}\n");
      let after = format!("{BANNER}\n{HOOK}\n");

      assert!(!read_controls(&before, 17407).hooked);
      assert!(read_controls(&after, 17407).hooked);
   }

   #[test]
   fn the_hook_control_must_name_this_exact_pid() {
      let crash_handler = "PrismShade 0.1.0 revision=abc profile=strict loaded pid=222 loader=dyld-insert";
      let its_hook = "nextDrawable hook installed pid=222 (displaySyncHook:1 mode:default probe:0)";
      let other = format!("{BANNER}\n{crash_handler}\n{its_hook}\n");
      let shorter_pid = "PrismShade 0.1.0 revision=abc profile=strict loaded pid=174 loader=dyld-insert";

      assert!(!read_controls(&other, 17407).hooked);
      assert!(!read_controls(&format!("{shorter_pid}\n{HOOK}\n"), 174).hooked);
      assert!(read_controls(&format!("{other}{HOOK}\n"), 17407).hooked);
   }

   #[test]
   fn appended_text_skips_earlier_lines_and_follows_recreated_files() {
      let path = std::env::temp_dir().join(format!("prismshade-controls-{}.txt", std::process::id()));
      fs::write(&path, "old session\n").unwrap();

      let mut reader = AppendedText::from_current_end(&path);
      assert_eq!(reader.poll(), "");

      let mut file = OpenOptions::new().append(true).open(&path).unwrap();
      writeln!(file, "new line").unwrap();
      assert_eq!(reader.poll(), "new line\n");

      fs::write(&path, "x\n").unwrap();
      assert_eq!(reader.poll(), "x\n");

      fs::remove_file(path).unwrap();
   }

   #[test]
   fn the_controls_are_read_from_the_session_log_of_this_pid() {
      let folder = std::env::temp_dir().join(format!("prismshade-evidence-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();

      let journal_banner = "+    0.120 scene      PrismShade 0.1.0 revision=abc profile=strict loaded pid=17407 loader=dyld-insert";
      let journal_hook = "+    1.870 scene      nextDrawable hook installed pid=17407 (displaySyncHook:1 mode:default probe:0)";

      fs::write(folder.join("20261016T200000Z-RobloxPlayer-17407.log"), format!("{journal_banner}\n{journal_hook}\n")).unwrap();
      fs::write(folder.join("20261016T190000Z-RobloxPlayer-2222.log"), "another process\n").unwrap();

      let mut evidence = SessionEvidence::before_launch(&folder);

      evidence.follow(17407);

      let controls = read_controls(evidence.poll(), 17407);

      assert_eq!(
         controls.banner.as_deref(),
         Some("PrismShade 0.1.0 revision=abc profile=strict loaded pid=17407 loader=dyld-insert")
      );
      assert!(controls.hooked);
      assert_eq!(
         session_log_of(&folder, 17407).unwrap().file_name().unwrap().to_string_lossy(),
         "20261016T200000Z-RobloxPlayer-17407.log"
      );
      assert!(session_log_of(&folder, 407).is_none(), "a process id is matched whole");

      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn a_session_log_that_appears_late_is_followed_from_its_start() {
      let folder = std::env::temp_dir().join(format!("prismshade-evidence-late-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();

      let mut evidence = SessionEvidence::before_launch(&folder);

      evidence.follow(31337);
      assert!(!evidence.poll().contains("loaded pid=31337"), "nothing yet");

      fs::write(
         folder.join("20261016T200100Z-RobloxPlayer-31337.log"),
         "+    0.100 scene      PrismShade 0.1.0 revision=a profile=strict loaded pid=31337 loader=dyld-insert\n",
      )
      .unwrap();

      assert!(read_controls(evidence.poll(), 31337).banner.is_some());

      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn a_session_log_line_gives_up_its_time_and_channel() {
      assert_eq!(journal_text("+    0.120 scene      loaded pid=1"), "loaded pid=1");
      assert_eq!(journal_text("+  123.456 fx         COMPILE a.fx ok"), "COMPILE a.fx ok");
      assert_eq!(journal_text("no prefix here"), "no prefix here");
      assert_eq!(journal_parts("+  123.456 fx         COMPILE a.fx ok"), Some(("fx", "COMPILE a.fx ok")));
      assert_eq!(journal_parts("+    0.000 session    "), Some(("session", "")));
      assert_eq!(journal_parts("no prefix here"), None);
   }

   #[test]
   fn last_lines_keeps_the_tail() {
      assert_eq!(last_lines("a\nb\nc\n", 2), "b\nc");
      assert_eq!(last_lines("a", 5), "a");
   }
}
