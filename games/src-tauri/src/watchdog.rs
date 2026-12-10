use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::process::Command;
use std::time::{Duration, SystemTime};

use serde::Serialize;

/// How often the watchdog looks at the running games.
pub const POLL: Duration = Duration::from_secs(3);
/// How long a game may go without presenting a frame before the watchdog looks at its stacks.
pub const STALL_BEFORE_SAMPLE_SECONDS: u64 = 20;
/// The gap between two stack samples of the same stalled game.
pub const SAMPLE_GAP_SECONDS: u64 = 10;
/// The gap between samples once two in a row found no GPU wait, so a quiet game is not sampled all day.
pub const QUIET_SAMPLE_GAP_SECONDS: u64 = 60;
/// Samples in a row that must show the game waiting on the GPU before it is quit.
pub const GPU_WAITS_BEFORE_QUIT: u32 = 2;
/// How long a game may stay silent without waiting on the GPU before the app only says so.
pub const WARN_AFTER_SECONDS: u64 = 45;
/// A session journal that has not been written for this long belongs to a game that has ended.
const JOURNAL_ALIVE_SECONDS: u64 = 30;
const SAMPLE_SECONDS: &str = "1";
const GPU_WAIT_FRAMES: [&str; 2] = ["waitUntilCompleted", "waitUntilScheduled"];
const SHARE_OF_THREAD_THAT_COUNTS_AS_STUCK: f64 = 0.9;

/// What the watchdog tells the interface and writes to its log.
#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct WatchdogEvent {
   pub kind: EventKind,
   pub game: String,
   pub pid: u32,
   pub message: String,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum EventKind {
   /// The game stopped drawing but is not waiting on the GPU. Nothing was done.
   Silent,
   /// The game is waiting on a GPU command that never finishes, and was quit.
   Quit,
}

/// What to do after one look at a game.
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum Step {
   Nothing,
   /// Look at the game's stacks now, then report the result with `record_sample`.
   Sample,
   Warn { seconds: u64 },
   Quit { seconds: u64 },
}

/// The watchdog's memory of one running game. Times are whole seconds on any steady clock.
#[derive(Clone, Debug, Default)]
pub struct Watched {
   last_presents: Option<u64>,
   flat_since: u64,
   gpu_waits_in_a_row: u32,
   quiet_samples_in_a_row: u32,
   last_sample_at: Option<u64>,
   warned: bool,
}

impl Watched {
   fn stalled_seconds(&self, now: u64) -> u64 {
      now.saturating_sub(self.flat_since)
   }

   /// One look at the frame count the runtime last wrote. A moving count resets everything.
   pub fn step(&mut self, now: u64, presents: Option<u64>) -> Step {
      let Some(presents) = presents else {
         return Step::Nothing;
      };

      let is_moving = self.last_presents != Some(presents);

      if is_moving {
         *self = Watched {
            last_presents: Some(presents),
            flat_since: now,
            ..Watched::default()
         };

         return Step::Nothing;
      }

      let stalled = self.stalled_seconds(now);

      if self.gpu_waits_in_a_row >= GPU_WAITS_BEFORE_QUIT {
         return Step::Quit { seconds: stalled };
      }

      let gap = if self.quiet_samples_in_a_row >= 2 { QUIET_SAMPLE_GAP_SECONDS } else { SAMPLE_GAP_SECONDS };
      let gap_has_passed = match self.last_sample_at {
         Some(at) => now.saturating_sub(at) >= gap,
         None => true,
      };
      let sample_is_due = stalled >= STALL_BEFORE_SAMPLE_SECONDS && gap_has_passed;

      if sample_is_due {
         return Step::Sample;
      }

      let should_warn = stalled >= WARN_AFTER_SECONDS && !self.warned && self.gpu_waits_in_a_row == 0;

      if should_warn {
         self.warned = true;

         return Step::Warn { seconds: stalled };
      }

      Step::Nothing
   }

   /// The result of a stack sample. Only a sample that shows the GPU wait counts toward quitting,
   /// and any other sample starts the count again.
   pub fn record_sample(&mut self, now: u64, waits_on_gpu: bool) {
      self.last_sample_at = Some(now);
      self.gpu_waits_in_a_row = if waits_on_gpu { self.gpu_waits_in_a_row + 1 } else { 0 };
      self.quiet_samples_in_a_row = if waits_on_gpu { 0 } else { self.quiet_samples_in_a_row + 1 };
   }
}

/// Whether a `sample` report shows a thread blocked on a GPU command buffer for nearly the whole
/// sample. A game that waits on the GPU for a moment, such as a screenshot, does not count.
pub fn waits_on_gpu(sample_report: &str) -> bool {
   let mut thread_total: Option<u64> = None;

   for line in sample_report.lines() {
      let trimmed = line.trim_start();
      let indent = line.len() - trimmed.len();
      let Some((count_text, rest)) = trimmed.split_once(' ') else {
         continue;
      };
      let Ok(count) = count_text.trim_start_matches('+').trim().parse::<u64>() else {
         continue;
      };

      if rest.trim_start().starts_with("Thread_") && indent <= 4 {
         thread_total = Some(count);

         continue;
      }

      let Some(total) = thread_total else {
         continue;
      };
      let waits = GPU_WAIT_FRAMES.iter().any(|name| rest.contains(name));
      let is_most_of_thread = count as f64 >= total as f64 * SHARE_OF_THREAD_THAT_COUNTS_AS_STUCK;

      if waits && is_most_of_thread && total > 0 {
         return true;
      }
   }

   false
}

/// The process id in a journal file name such as `20261010T221705Z-TheSims4-44532.log`.
pub fn pid_of_journal(name: &str) -> Option<u32> {
   name.strip_suffix(".log")?.rsplit_once('-')?.1.parse().ok()
}

/// The frame count in the newest heartbeat line of a journal's tail.
pub fn presents_in(tail: &str) -> Option<u64> {
   let line = tail.lines().rev().find(|line| line.contains("HEARTBEAT"))?;
   let start = line.find("presents=")? + "presents=".len();
   let digits: String = line[start..].chars().take_while(char::is_ascii_digit).collect();

   digits.parse().ok()
}

/// A running session: the journal that belongs to it and its process.
#[derive(Clone, Debug, PartialEq, Eq)]
pub struct Running {
   pub pid: u32,
   pub journal: PathBuf,
}

/// Journals written to within the last few seconds, which belong to processes still running.
pub fn live_journals(folder: &Path) -> Vec<Running> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };
   let now = SystemTime::now();

   entries
      .filter_map(|entry| entry.ok())
      .filter_map(|entry| {
         let name = entry.file_name().into_string().ok()?;
         let pid = pid_of_journal(&name)?;
         let written = entry.metadata().ok()?.modified().ok()?;
         let age = now.duration_since(written).unwrap_or_default();

         (age.as_secs() <= JOURNAL_ALIVE_SECONDS).then(|| Running {
            pid,
            journal: entry.path(),
         })
      })
      .collect()
}

pub fn tail_of(file: &Path) -> String {
   use std::io::{Read, Seek, SeekFrom};

   const TAIL_BYTES: u64 = 16 * 1024;

   let Ok(mut handle) = fs::File::open(file) else {
      return String::new();
   };
   let length = handle.metadata().map(|metadata| metadata.len()).unwrap_or(0);

   if handle.seek(SeekFrom::Start(length.saturating_sub(TAIL_BYTES))).is_err() {
      return String::new();
   }

   let mut bytes = Vec::new();

   let _ = handle.take(TAIL_BYTES).read_to_end(&mut bytes);

   String::from_utf8_lossy(&bytes).into_owned()
}

/// The command line of a process, or nothing when it is not running.
pub fn command_of(pid: u32) -> Option<String> {
   let output = Command::new("/bin/ps").args(["-o", "command=", "-p", &pid.to_string()]).output().ok()?;
   let text = String::from_utf8_lossy(&output.stdout).trim().to_string();

   (!text.is_empty()).then_some(text)
}

/// Samples a process's stacks for one second and says whether one thread is waiting on the GPU.
/// Nothing when the sample could not be taken.
pub fn sample_waits_on_gpu(pid: u32) -> Option<bool> {
   let file = std::env::temp_dir().join(format!("prismshade-watchdog-{pid}.sample.txt"));
   let status = Command::new("/usr/bin/sample")
      .args([&pid.to_string(), SAMPLE_SECONDS, "-mayDie", "-file"])
      .arg(&file)
      .output()
      .ok()?;

   if !status.status.success() {
      return None;
   }

   let report = fs::read_to_string(&file).ok();
   let _ = fs::remove_file(&file);

   report.map(|text| waits_on_gpu(&text))
}

/// Ends a game that is stuck on the GPU. SIGKILL, because a thread blocked in the driver cannot
/// run a termination handler.
pub fn quit(pid: u32) -> Result<(), String> {
   let status = Command::new("/bin/kill")
      .args(["-KILL", &pid.to_string()])
      .status()
      .map_err(|error| error.to_string())?;

   status.success().then_some(()).ok_or_else(|| format!("kill {pid} failed"))
}

/// The watchdog's per-game state, keyed by process id, with the games it may act on.
#[derive(Default)]
pub struct Watchdog {
   watched: HashMap<u32, Watched>,
}

impl Watchdog {
   /// Looks at every live session whose process runs one of `game_executables`, and returns what
   /// happened. `now` is a steady clock in seconds.
   pub fn tick(&mut self, now: u64, journals: &Path, game_executables: &[(PathBuf, String)]) -> Vec<WatchdogEvent> {
      let sessions = live_journals(journals);
      let mut events = Vec::new();

      self.watched.retain(|pid, _| sessions.iter().any(|running| running.pid == *pid));

      for running in sessions {
         let Some(command) = command_of(running.pid) else {
            continue;
         };
         let Some((_, name)) = game_executables.iter().find(|(executable, _)| command.starts_with(&*executable.to_string_lossy())) else {
            continue;
         };

         let presents = presents_in(&tail_of(&running.journal));
         let watched = self.watched.entry(running.pid).or_default();

         match watched.step(now, presents) {
            Step::Nothing => {}
            Step::Sample => {
               if let Some(waits) = sample_waits_on_gpu(running.pid) {
                  watched.record_sample(now, waits);
               }
            }
            Step::Warn { seconds } => events.push(WatchdogEvent {
               kind: EventKind::Silent,
               game: name.clone(),
               pid: running.pid,
               message: format!(
                  "{name} has not drawn a frame for {seconds} seconds, but it is not waiting on the GPU, so PrismShade left it running."
               ),
            }),
            Step::Quit { seconds } => {
               let outcome = quit(running.pid);

               events.push(WatchdogEvent {
                  kind: EventKind::Quit,
                  game: name.clone(),
                  pid: running.pid,
                  message: match outcome {
                     Ok(()) => format!(
                        "{name} stopped drawing and has been waiting on the GPU for {seconds} seconds, so PrismShade quit it to keep macOS from hanging."
                     ),
                     Err(error) => format!("{name} is stuck waiting on the GPU, and PrismShade could not quit it: {error}"),
                  },
               });

               self.watched.remove(&running.pid);
            }
         }
      }

      events
   }
}

#[cfg(test)]
mod tests {
   use super::*;

   const STUCK_SAMPLE: &str = "\
Call graph:
    1000 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
      1000 start  (in dyld) + 6688  [0x1]
        1000 -[_MTLCommandBuffer waitUntilCompleted]  (in Metal) + 80  [0x2]
          1000 __psynch_cvwait  (in libsystem_kernel.dylib) + 8  [0x3]
    1000 Thread_2   DispatchQueue_2: com.apple.root.default-qos  (concurrent)
      1000 __workq_kernreturn  (in libsystem_kernel.dylib) + 8  [0x4]

Total number in stack (recursive counted multiple, when >=5):
";

   const BRIEF_SAMPLE: &str = "\
Call graph:
    1000 Thread_1   DispatchQueue_1: com.apple.main-thread  (serial)
      1000 start  (in dyld) + 6688  [0x1]
        1000 main  (in Game) + 4  [0x2]
          40 -[_MTLCommandBuffer waitUntilCompleted]  (in Metal) + 80  [0x3]
          900 render  (in Game) + 8  [0x4]
";

   #[test]
   fn a_thread_blocked_on_a_command_buffer_for_the_whole_sample_is_a_gpu_wait() {
      assert!(waits_on_gpu(STUCK_SAMPLE));
   }

   #[test]
   fn a_short_wait_inside_a_busy_thread_is_not() {
      assert!(!waits_on_gpu(BRIEF_SAMPLE));
      assert!(!waits_on_gpu("Call graph:\n"));
      assert!(!waits_on_gpu(""));
   }

   #[test]
   fn a_moving_frame_count_never_triggers_anything() {
      let mut watched = Watched::default();

      for second in 0..200 {
         assert_eq!(watched.step(second, Some(second * 60)), Step::Nothing);
      }
   }

   #[test]
   fn a_missing_frame_count_triggers_nothing() {
      let mut watched = Watched::default();

      assert_eq!(watched.step(0, None), Step::Nothing);
      assert_eq!(watched.step(500, None), Step::Nothing);
   }

   #[test]
   fn a_flat_count_is_sampled_after_twenty_seconds_and_quit_after_two_gpu_waits() {
      let mut watched = Watched::default();

      assert_eq!(watched.step(0, Some(810)), Step::Nothing);
      assert_eq!(watched.step(19, Some(810)), Step::Nothing);
      assert_eq!(watched.step(20, Some(810)), Step::Sample);

      watched.record_sample(20, true);

      assert_eq!(watched.step(25, Some(810)), Step::Nothing);
      assert_eq!(watched.step(30, Some(810)), Step::Sample);

      watched.record_sample(30, true);

      assert_eq!(watched.step(33, Some(810)), Step::Quit { seconds: 33 });
   }

   #[test]
   fn a_sample_without_a_gpu_wait_starts_the_count_again() {
      let mut watched = Watched::default();

      watched.step(0, Some(1));
      assert_eq!(watched.step(20, Some(1)), Step::Sample);
      watched.record_sample(20, true);
      assert_eq!(watched.step(30, Some(1)), Step::Sample);
      watched.record_sample(30, false);
      assert_eq!(watched.step(40, Some(1)), Step::Sample);
      watched.record_sample(40, true);
      assert_ne!(watched.step(41, Some(1)), Step::Quit { seconds: 41 });
   }

   #[test]
   fn a_game_that_is_quiet_but_not_waiting_on_the_gpu_is_only_warned_about_once() {
      let mut watched = Watched::default();

      watched.step(0, Some(5));
      assert_eq!(watched.step(20, Some(5)), Step::Sample);
      watched.record_sample(20, false);
      assert_eq!(watched.step(30, Some(5)), Step::Sample);
      watched.record_sample(30, false);
      assert_eq!(watched.step(33, Some(5)), Step::Nothing);
      assert_eq!(watched.step(45, Some(5)), Step::Warn { seconds: 45 });
      assert_eq!(watched.step(46, Some(5)), Step::Nothing);
   }

   #[test]
   fn the_frame_count_moving_again_forgets_the_stall() {
      let mut watched = Watched::default();

      watched.step(0, Some(1));
      assert_eq!(watched.step(20, Some(1)), Step::Sample);
      watched.record_sample(20, true);
      assert_eq!(watched.step(21, Some(2)), Step::Nothing);
      assert_eq!(watched.step(30, Some(2)), Step::Nothing);
      assert_eq!(watched.step(41, Some(2)), Step::Sample);
   }

   #[test]
   fn reads_the_pid_and_the_frame_count_from_the_journal() {
      assert_eq!(pid_of_journal("20261010T221705Z-TheSims4-44532.log"), Some(44532));
      assert_eq!(pid_of_journal("notes.txt"), None);

      let tail = "+ 1.0 heartbeat  HEARTBEAT utc=x presents=100 grades=1\n+ 6.0 fx  COMPILE a.fx ok\n+ 11.0 heartbeat  HEARTBEAT utc=y presents=810 grades=3 gpu=1\n";

      assert_eq!(presents_in(tail), Some(810));
      assert_eq!(presents_in("no heartbeat here\n"), None);
   }
}
