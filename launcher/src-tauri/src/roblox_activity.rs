// Follows a Roblox log for the game being played, after Bloxstrap's
// ActivityWatcher (MIT): a join starts at "! Joining game", is confirmed by
// "Replicator created: ", and ends at "Time to disconnect replication data:".
// These lines are Roblox's own diagnostics, not an interface, so a Roblox
// update can change them; unrecognised lines are ignored.

use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::time::SystemTime;

const JOINING: &str = "[FLog::Output] ! Joining game '";
const JOIN_LOAD_TIME: &str = "[FLog::GameJoinLoadTime] Report game_join_loadtime:";
const JOINED: &str = "[FLog::Network] Replicator created: ";
const DISCONNECTED: &str = "[FLog::Network] Time to disconnect replication data:";
const BACK_TO_APP: &str = "[FLog::SingleSurfaceApp] leaveUGCGameInternal";
pub const PLAYER_LOG_MARKER: &str = "_Player_";

#[derive(Clone, Debug, PartialEq)]
pub struct Game {
   pub place_id: u64,
   pub universe_id: Option<u64>,
   // The server, which Roblox calls the game instance.
   pub job_id: String,
   pub user_id: Option<u64>,
}

#[derive(Debug, PartialEq)]
pub enum ActivityChange {
   Joined(Game),
   Left,
}

#[derive(Default)]
pub struct ActivityTracker {
   joining: Option<Game>,
   playing: bool,
}

impl ActivityTracker {
   /// Reads one log line and reports whether the player joined or left a game.
   pub fn feed(&mut self, line: &str) -> Option<ActivityChange> {
      // Lines are "<time>,<uptime>,<thread>,<level> <message>".
      let (_, message) = line.split_once(' ')?;

      if message.starts_with(BACK_TO_APP) {
         self.joining = None;
         return None;
      }

      if self.playing {
         if message.starts_with(DISCONNECTED) {
            self.playing = false;
            return Some(ActivityChange::Left);
         }

         return None;
      }

      if let Some(rest) = message.strip_prefix(JOINING) {
         self.joining = join_of(rest).map(|(job_id, place_id)| Game {
            place_id,
            universe_id: None,
            job_id,
            user_id: None,
         });
         return None;
      }

      let joining = self.joining.as_mut()?;

      if message.starts_with(JOIN_LOAD_TIME) {
         // On macOS "universeid:" follows "userid:"; the order is not relied on.
         joining.universe_id = number_after(message, "universeid:");
         joining.user_id = number_after(message, "userid:");
         return None;
      }

      if message.starts_with(JOINED) {
         self.playing = true;
         return self.joining.take().map(ActivityChange::Joined);
      }

      None
   }
}

// "<job id>' place <place id> at <address>"
fn join_of(rest: &str) -> Option<(String, u64)> {
   let (job_id, after_job) = rest.split_once("' place ")?;
   let digits: String = after_job.chars().take_while(char::is_ascii_digit).collect();

   Some((job_id.to_string(), digits.parse().ok()?))
}

fn number_after(text: &str, key: &str) -> Option<u64> {
   let (_, rest) = text.split_once(key)?;
   let digits: String = rest.chars().take_while(char::is_ascii_digit).collect();

   digits.parse().ok()
}

/// The newest Roblox player log created at or after `since`, which is how a
/// Play finds the log of the Roblox it started: Roblox starts a new file each
/// launch, while the previous one can still be written as it quits.
pub fn newest_player_log(folder: &Path, since: SystemTime) -> Option<PathBuf> {
   fs::read_dir(folder)
      .ok()?
      .flatten()
      .filter(|entry| entry.file_name().to_string_lossy().contains(PLAYER_LOG_MARKER))
      .filter_map(|entry| {
         let metadata = entry.metadata().ok()?;
         let created = metadata.created().or_else(|_| metadata.modified()).ok()?;

         (created >= since).then(|| (created, entry.path()))
      })
      .max_by_key(|(created, _)| *created)
      .map(|(_, path)| path)
}

/// Complete lines appended to a file since the last read. Only an unfinished
/// last line is kept between reads, so a long session doesn't grow memory.
pub struct LineTail {
   path: PathBuf,
   offset: u64,
   partial: Vec<u8>,
}

impl LineTail {
   pub fn from_start(path: &Path) -> Self {
      LineTail {
         path: path.to_path_buf(),
         offset: 0,
         partial: Vec::new(),
      }
   }

   pub fn read_lines(&mut self) -> Vec<String> {
      let Ok(mut file) = File::open(&self.path) else {
         return Vec::new();
      };
      let mut appended = Vec::new();
      let read = file
         .seek(SeekFrom::Start(self.offset))
         .and_then(|_| file.read_to_end(&mut appended));

      let Ok(count) = read else {
         return Vec::new();
      };

      self.offset += count as u64;
      self.partial.extend_from_slice(&appended);

      let Some(last_newline) = self.partial.iter().rposition(|byte| *byte == b'\n') else {
         return Vec::new();
      };
      let rest = self.partial.split_off(last_newline + 1);
      let complete = std::mem::replace(&mut self.partial, rest);

      String::from_utf8_lossy(&complete)
         .lines()
         .map(str::to_string)
         .collect()
   }
}

#[cfg(test)]
mod tests {
   use std::io::Write;
   use std::time::Duration;

   use super::*;

   // Lines from a macOS Roblox 0.740 player log, with the addresses, IDs and
   // join tickets replaced.
   const SESSION: &str = "\
2026-09-25T16:33:15.628Z,4.628560,6d53b000,6 [FLog::Output] ! Joining game '8d27399f-dc4a-48fe-818f-73dc911fc3f2' place 6516141723 at 10.0.0.1
2026-09-25T16:33:15.628Z,4.628588,6d53b000,6 [FLog::GameJoinLoadTime] Report game_join_loadtime: sid:0, clienttime:1790353995.69, join_time:0.26, referral_page:, placeid:6516141723, userid:1, universeid:2440500124,
2026-09-25T16:33:15.631Z,4.631150,6d53b000,7 [FLog::Network] UDMUX Address = 10.0.0.2, Port = 49570 | RCC Server Address = 10.0.0.1, Port = 49570
2026-09-25T16:33:15.742Z,4.742128,6c6cf000,7 [FLog::Network] Replicator created for player 10.0.0.2|49570
2026-09-25T16:33:15.742Z,4.742142,6c6cf000,7 [FLog::Network] Replicator created: 0x7119329d10
2026-09-25T16:33:41.699Z,30.699621,f403bf80,6,Info [FLog::UgcExperienceController] UgcExperienceController: doTeleport: joinScriptUrl https://assetgame.roblox.com/Game/Join.ashx
2026-09-25T16:33:41.728Z,30.728882,6df47000,7 [FLog::Network] Time to disconnect replication data: 0.373208
2026-09-25T16:33:41.824Z,30.824461,6c6cf000,6 [FLog::Output] ! Joining game '90b3fa75-9b50-4d28-bfec-5af0de855aa5' place 6839171747 at 10.0.0.3
2026-09-25T16:33:42.050Z,31.050777,6c6cf000,7 [FLog::Network] Replicator created: 0x71343143a8
2026-09-25T16:35:20.855Z,129.855850,f403bf80,6 [FLog::SingleSurfaceApp] leaveUGCGameInternal
2026-09-25T16:35:20.866Z,129.866257,6bcc3000,7 [FLog::Network] Time to disconnect replication data: 0.522667
";

   fn scratch(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-activity-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   #[test]
   fn follows_joins_teleports_and_leaves() {
      let mut tracker = ActivityTracker::default();
      let changes: Vec<ActivityChange> = SESSION.lines().filter_map(|line| tracker.feed(line)).collect();

      assert_eq!(
         changes,
         vec![
            ActivityChange::Joined(Game {
               place_id: 6516141723,
               universe_id: Some(2440500124),
               job_id: "8d27399f-dc4a-48fe-818f-73dc911fc3f2".to_string(),
               user_id: Some(1),
            }),
            ActivityChange::Left,
            ActivityChange::Joined(Game {
               place_id: 6839171747,
               universe_id: None,
               job_id: "90b3fa75-9b50-4d28-bfec-5af0de855aa5".to_string(),
               user_id: None,
            }),
            ActivityChange::Left,
         ]
      );
   }

   #[test]
   fn a_cancelled_join_reports_nothing() {
      let mut tracker = ActivityTracker::default();
      let lines = [
         "t,0,0,6 [FLog::Output] ! Joining game 'job' place 42 at 10.0.0.1",
         "t,0,0,6 [FLog::SingleSurfaceApp] leaveUGCGameInternal",
         "t,0,0,7 [FLog::Network] Replicator created: 0x1",
      ];

      assert!(lines.iter().all(|line| tracker.feed(line).is_none()));
   }

   #[test]
   fn tails_complete_lines_only() {
      let folder = scratch("tail");
      let path = folder.join("0.740_Player_1_last.log");
      let mut file = File::create(&path).unwrap();
      let mut tail = LineTail::from_start(&path);

      file.write_all(b"first\nsec").unwrap();
      assert_eq!(tail.read_lines(), vec!["first"]);

      file.write_all(b"ond\nthird\n").unwrap();
      assert_eq!(tail.read_lines(), vec!["second", "third"]);
      assert!(tail.read_lines().is_empty());
   }

   #[test]
   fn picks_the_newest_player_log_since_the_launch() {
      let folder = scratch("newest");
      let before = SystemTime::now() - Duration::from_secs(5);

      fs::write(folder.join("0.740_Player_a_last.log"), "a").unwrap();
      fs::write(folder.join("0.740_Studio_b_last.log"), "b").unwrap();

      assert_eq!(
         newest_player_log(&folder, before),
         Some(folder.join("0.740_Player_a_last.log"))
      );
      assert_eq!(
         newest_player_log(&folder, SystemTime::now() + Duration::from_secs(60)),
         None
      );
   }
}
