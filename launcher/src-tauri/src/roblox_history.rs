// Games played on this Mac, read from Roblox's player logs. Roblox deletes its
// older logs, so what they showed is kept in a file and merged with every
// read. A visit counts once Roblox confirms the join (see roblox_activity), so
// a join that was cancelled or failed is not listed.

use std::collections::HashMap;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::roblox_activity::{ActivityChange, ActivityTracker, Game, PLAYER_LOG_MARKER};
use crate::roblox_games::{self, GameInfo, Player};

const MAXIMUM_GAMES: usize = 50;
// The newest games the Play page shows, and the only ones looked up online.
const SHOWN_GAMES: usize = 12;

// Places looked up online at once, each waiting up to roblox_games' request limit.
const LOOKUPS_AT_ONCE: usize = 4;
// A place whose lookup failed is not looked up again for this long, so a stalled
// network delays the Play page once rather than on every visit to it.
const RETRY_LOOKUP_AFTER: Duration = Duration::from_secs(5 * 60);

// One read or write of the history file at a time. Nothing waits on the network
// while it is held.
static HISTORY_FILE: Mutex<()> = Mutex::new(());
// Places whose lookup failed, and when.
static FAILED_LOOKUPS: Mutex<Vec<(u64, Instant)>> = Mutex::new(Vec::new());

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct PlayedGame {
   pub universe_id: Option<u64>,
   // The place and server of the latest visit.
   pub place_id: u64,
   pub job_id: String,
   // Seconds since 1970 at the log line that confirmed the join.
   pub last_played: u64,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct History {
   // The account of the newest visit.
   pub user_id: Option<u64>,
   // Newest first, one entry per game.
   pub games: Vec<PlayedGame>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecentGame {
   #[serde(flatten)]
   pub played: PlayedGame,
   #[serde(flatten)]
   pub info: GameInfo,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
pub struct RecentGames {
   pub games: Vec<RecentGame>,
   pub player: Option<Player>,
}

#[derive(Clone, Debug, PartialEq)]
struct Visit {
   game: Game,
   at: u64,
}

impl History {
   fn add(&mut self, visit: Visit) {
      let Visit { game, at } = visit;
      let is_newest = self.games.first().map_or(true, |newest| at >= newest.last_played);

      if is_newest && game.user_id.is_some() {
         self.user_id = game.user_id;
      }

      let existing = self.games.iter_mut().find(|played| is_same_game(played, &game));

      match existing {
         Some(played) if played.last_played > at => {
            played.universe_id = played.universe_id.or(game.universe_id);
         }
         Some(played) => {
            played.universe_id = game.universe_id.or(played.universe_id);
            played.place_id = game.place_id;
            played.job_id = game.job_id;
            played.last_played = at;
         }
         None => self.games.push(PlayedGame {
            universe_id: game.universe_id,
            place_id: game.place_id,
            job_id: game.job_id,
            last_played: at,
         }),
      }

      self.tidy();
   }

   // The shown places whose log named no game.
   fn places_without_universe(&self) -> Vec<u64> {
      self.games
         .iter()
         .take(SHOWN_GAMES)
         .filter(|played| played.universe_id.is_none())
         .map(|played| played.place_id)
         .collect()
   }

   // Looks up the game of places whose log named none, which happens after a
   // teleport, and merges them into the game they belong to.
   fn find_universes(&mut self, universe_of_place: impl Fn(u64) -> Option<u64>) {
      for played in self.games.iter_mut().take(SHOWN_GAMES) {
         if played.universe_id.is_none() {
            played.universe_id = universe_of_place(played.place_id);
         }
      }

      self.tidy();
   }

   fn tidy(&mut self) {
      let mut seen = Vec::new();

      self.games.sort_by(|a, b| b.last_played.cmp(&a.last_played));
      self.games.retain(|played| {
         let key = (played.universe_id, played.universe_id.is_none().then_some(played.place_id));
         let is_first = !seen.contains(&key);

         seen.push(key);
         is_first
      });
      self.games.truncate(MAXIMUM_GAMES);
   }
}

// Places of one game share its universe; without a universe only the place
// can tell games apart.
fn is_same_game(played: &PlayedGame, game: &Game) -> bool {
   match (played.universe_id, game.universe_id) {
      (Some(known), Some(visited)) => known == visited,
      _ => played.place_id == game.place_id,
   }
}

/// The newest games with what Roblox's web APIs say about them, and the
/// profile of the account that played last.
pub fn recent(logs: &Path, file: &Path) -> RecentGames {
   let history = stored_history(logs, file, roblox_games::universe_of_place);

   let shown: Vec<PlayedGame> = history.games.into_iter().take(SHOWN_GAMES).collect();
   let universe_ids: Vec<u64> = shown.iter().filter_map(|played| played.universe_id).collect();
   let (mut infos, player) = thread::scope(|scope| {
      let player = scope.spawn(|| history.user_id.and_then(roblox_games::player));

      (roblox_games::describe(&universe_ids), player.join().ok().flatten())
   });

   let games = shown
      .into_iter()
      .map(|played| RecentGame {
         info: played
            .universe_id
            .and_then(|id| infos.remove(&id))
            .unwrap_or_default(),
         played,
      })
      .collect();

   RecentGames { games, player }
}

// The stored history with the visits the logs show, and the game of each shown
// place whose log named none. Places are looked up with the history file free and
// what was found merged into it as stored then, so visits saved meanwhile stay.
fn stored_history(
   logs: &Path,
   file: &Path,
   universe_of_place: impl Fn(u64) -> Option<u64> + Sync,
) -> History {
   let visits = visits_in_logs(logs);
   let add_visits = |history: &mut History| {
      for visit in &visits {
         history.add(visit.clone());
      }
   };
   let history = update_stored(file, add_visits);
   let found = look_up_universes(&history.places_without_universe(), &universe_of_place);

   if found.is_empty() {
      return history;
   }

   update_stored(file, |history| {
      add_visits(history);
      history.find_universes(|place| found.get(&place).copied());
   })
}

// The game of each place, LOOKUPS_AT_ONCE at a time, skipping places whose lookup
// failed in the last RETRY_LOOKUP_AFTER.
fn look_up_universes(
   places: &[u64],
   universe_of_place: &(impl Fn(u64) -> Option<u64> + Sync),
) -> HashMap<u64, u64> {
   let failed_lately = |place: &u64| {
      let failed = FAILED_LOOKUPS.lock().unwrap_or_else(|poisoned| poisoned.into_inner());

      failed.iter().any(|(failed_place, at)| failed_place == place && at.elapsed() < RETRY_LOOKUP_AFTER)
   };
   let due: Vec<u64> = places.iter().copied().filter(|place| !failed_lately(place)).collect();
   let mut found = HashMap::new();

   for batch in due.chunks(LOOKUPS_AT_ONCE) {
      let results: Vec<(u64, Option<u64>)> = thread::scope(|scope| {
         let lookups: Vec<_> = batch
            .iter()
            .map(|&place| scope.spawn(move || (place, universe_of_place(place))))
            .collect();

         lookups.into_iter().filter_map(|lookup| lookup.join().ok()).collect()
      });
      let mut failed = FAILED_LOOKUPS.lock().unwrap_or_else(|poisoned| poisoned.into_inner());

      failed.retain(|(place, at)| at.elapsed() < RETRY_LOOKUP_AFTER && !batch.contains(place));

      for (place, universe) in results {
         match universe {
            Some(universe) => {
               found.insert(place, universe);
            }
            None => failed.push((place, Instant::now())),
         }
      }
   }

   found
}

// Applies `change` to the history as stored, saving it if that changed it, with
// the history file held. Unsaved history is read again from the logs next time.
fn update_stored(file: &Path, change: impl FnOnce(&mut History)) -> History {
   let _held = HISTORY_FILE.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
   let stored = load(file);
   let mut history = stored.clone();

   change(&mut history);

   if history != stored {
      let _ = save(file, &history);
   }

   history
}

// History is rebuilt from the logs Roblox still has, so an unreadable file
// starts over instead of blocking the Play page.
fn load(file: &Path) -> History {
   fs::read(file)
      .ok()
      .and_then(|bytes| serde_json::from_slice(&bytes).ok())
      .unwrap_or_default()
}

fn save(file: &Path, history: &History) -> Result<(), String> {
   let describe = |error: std::io::Error| format!("{}: {error}", file.display());
   let partial = file.with_extension("json.partial");
   let text = serde_json::to_vec_pretty(history).map_err(|error| error.to_string())?;

   if let Some(folder) = file.parent() {
      fs::create_dir_all(folder).map_err(describe)?;
   }

   fs::write(&partial, text).map_err(describe)?;
   fs::rename(&partial, file).map_err(describe)
}

fn player_logs(folder: &Path) -> Vec<PathBuf> {
   let Ok(entries) = fs::read_dir(folder) else {
      return Vec::new();
   };

   entries
      .flatten()
      .filter(|entry| entry.file_name().to_string_lossy().contains(PLAYER_LOG_MARKER))
      .map(|entry| entry.path())
      .collect()
}

fn visits_in_logs(folder: &Path) -> Vec<Visit> {
   player_logs(folder)
      .iter()
      .filter_map(|path| fs::read(path).ok())
      .flat_map(|bytes| visits_in(&String::from_utf8_lossy(&bytes)))
      .collect()
}

// Roblox can hold log lines back for a while before writing them.
const LOG_WRITE_SLACK_SECONDS: u64 = 300;

/// A stretch of play in one game, in seconds since 1970.
#[derive(Debug, PartialEq)]
pub struct Session {
   pub joined: u64,
   pub until: u64,
   pub game: Game,
}

/// Every session in the Roblox logs still on disk. A session a log ends inside
/// lasts until the log was last written, so a Roblox that quit without a
/// disconnect line does not claim what came after it.
pub fn sessions(folder: &Path) -> Vec<Session> {
   player_logs(folder)
      .iter()
      .flat_map(|path| {
         let written = fs::metadata(path)
            .and_then(|metadata| metadata.modified())
            .ok()
            .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
            .map(|elapsed| elapsed.as_secs());
         let text = fs::read(path).unwrap_or_default();

         match written {
            Some(written) => sessions_in(&String::from_utf8_lossy(&text), written + LOG_WRITE_SLACK_SECONDS),
            None => Vec::new(),
         }
      })
      .collect()
}

fn sessions_in(text: &str, log_end: u64) -> Vec<Session> {
   let mut tracker = ActivityTracker::default();
   let mut playing: Option<(u64, Game)> = None;
   let mut found = Vec::new();

   for line in text.lines() {
      match tracker.feed(line) {
         Some(ActivityChange::Joined(game)) => {
            playing = line_time(line).map(|joined| (joined, game));
         }
         Some(ActivityChange::Left) => {
            if let (Some((joined, game)), Some(until)) = (playing.take(), line_time(line)) {
               found.push(Session { joined, until, game });
            }
         }
         None => {}
      }
   }

   if let Some((joined, game)) = playing {
      found.push(Session {
         joined,
         until: log_end.max(joined),
         game,
      });
   }

   found
}

/// The game being played at `at`: the latest joined of the sessions that cover it.
pub fn game_at(sessions: &[Session], at: u64) -> Option<&Game> {
   sessions
      .iter()
      .filter(|session| session.joined <= at && at <= session.until)
      .max_by_key(|session| session.joined)
      .map(|session| &session.game)
}

/// Seconds since 1970 for a time such as "2026-09-30T09:00:00-05:00" or
/// "2026-09-30T14:00:00Z", as clip.json's "created" gives it.
pub fn rfc3339_seconds(text: &str) -> Option<u64> {
   let stamp = text.get(..19)?;
   let utc = line_time(&format!("{stamp}Z"))?;
   let mut zone = &text[19..];

   if let Some(rest) = zone.strip_prefix('.') {
      zone = rest.trim_start_matches(|letter: char| letter.is_ascii_digit());
   }

   if zone == "Z" {
      return Some(utc);
   }

   let sign = match zone.as_bytes().first()? {
      b'+' => 1i64,
      b'-' => -1i64,
      _ => return None,
   };
   let digits: String = zone[1..].chars().filter(|letter| *letter != ':').collect();
   let is_offset = digits.len() == 4 && digits.chars().all(|letter| letter.is_ascii_digit());

   if !is_offset {
      return None;
   }

   let hours: i64 = digits[..2].parse().ok()?;
   let minutes: i64 = digits[2..].parse().ok()?;
   let local = i64::try_from(utc).ok()?;

   u64::try_from(local - sign * (hours * 3_600 + minutes * 60)).ok()
}

fn visits_in(text: &str) -> Vec<Visit> {
   let mut tracker = ActivityTracker::default();

   text.lines()
      .filter_map(|line| match tracker.feed(line)? {
         ActivityChange::Joined(game) => Some(Visit {
            game,
            at: line_time(line)?,
         }),
         ActivityChange::Left => None,
      })
      .collect()
}

// Log lines start with a UTC time such as "2026-09-26T22:12:50.594Z,".
fn line_time(line: &str) -> Option<u64> {
   let stamp = line.get(..19)?.as_bytes();
   let has_separators = stamp[4] == b'-' && stamp[7] == b'-' && stamp[10] == b'T' && stamp[13] == b':' && stamp[16] == b':';
   let number = |start: usize, length: usize| -> Option<u64> {
      let digits = &stamp[start..start + length];

      digits
         .iter()
         .all(u8::is_ascii_digit)
         .then(|| digits.iter().fold(0, |value, digit| value * 10 + u64::from(digit - b'0')))
   };

   if !has_separators {
      return None;
   }

   let days = days_since_1970(number(0, 4)?, number(5, 2)?, number(8, 2)?)?;
   let (hour, minute, second) = (number(11, 2)?, number(14, 2)?, number(17, 2)?);

   Some(days * 86_400 + hour * 3_600 + minute * 60 + second)
}

// Howard Hinnant's days_from_civil, for dates from 1970 on.
fn days_since_1970(year: u64, month: u64, day: u64) -> Option<u64> {
   let is_valid = year >= 1970 && (1..=12).contains(&month) && (1..=31).contains(&day);

   if !is_valid {
      return None;
   }

   let year = if month <= 2 { year - 1 } else { year };
   let era = year / 400;
   let year_of_era = year - era * 400;
   let day_of_year = (153 * ((month + 9) % 12) + 2) / 5 + day - 1;
   let day_of_era = year_of_era * 365 + year_of_era / 4 - year_of_era / 100 + day_of_year;

   Some(era * 146_097 + day_of_era - 719_468)
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::sync::atomic::{AtomicUsize, Ordering};
   use std::sync::mpsc;

   // A join, a teleport to another place of the same game, and a second game,
   // from a macOS Roblox 0.740 player log with the IDs and addresses replaced.
   const SESSION: &str = "\
2026-09-26T22:12:50.450Z,1.0,1,6 [FLog::Output] ! Joining game '11111111-1111-4111-8111-111111111111' place 100 at 10.0.0.1
2026-09-26T22:12:50.451Z,1.0,1,6 [FLog::GameJoinLoadTime] Report game_join_loadtime: sid:0, placeid:100, userid:7, universeid:900,
2026-09-26T22:12:50.594Z,1.1,1,7 [FLog::Network] Replicator created: 0x1
2026-09-26T22:13:00.000Z,2.0,1,7 [FLog::Network] Time to disconnect replication data: 0.2
2026-09-26T22:13:01.000Z,3.0,1,6 [FLog::Output] ! Joining game '22222222-2222-4222-8222-222222222222' place 101 at 10.0.0.2
2026-09-26T22:13:02.000Z,3.1,1,7 [FLog::Network] Replicator created: 0x2
2026-09-26T22:14:00.000Z,4.0,1,6 [FLog::SingleSurfaceApp] leaveUGCGameInternal
2026-09-26T22:14:00.100Z,4.0,1,7 [FLog::Network] Time to disconnect replication data: 0.2
2026-09-26T22:15:15.381Z,5.0,1,6 [FLog::Output] ! Joining game '33333333-3333-4333-8333-333333333333' place 200 at 10.0.0.3
2026-09-26T22:15:15.382Z,5.0,1,6 [FLog::GameJoinLoadTime] Report game_join_loadtime: sid:0, placeid:200, userid:8, universeid:950,
2026-09-26T22:15:15.600Z,5.2,1,7 [FLog::Network] Replicator created: 0x3
";

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-history-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();
      folder
   }

   fn history_of(text: &str) -> History {
      let mut history = History::default();

      for visit in visits_in(text) {
         history.add(visit);
      }

      history
   }

   #[test]
   fn reads_utc_times_from_log_lines() {
      // The log's own "clienttime:1790460770.608" for this join.
      assert_eq!(line_time("2026-09-26T22:12:50.594Z,1.1,1,7 x"), Some(1_790_460_770));
      assert_eq!(line_time("2000-02-29T00:00:00.000Z"), Some(951_782_400));
      assert_eq!(line_time("1970-01-01T00:00:00.000Z"), Some(0));
      assert_eq!(line_time("2026-13-01T00:00:00.000Z"), None);
      assert_eq!(line_time("2026-09-26 22:12:50.594Z"), None);
      assert_eq!(line_time("[FLog::Output] ! Joining"), None);
   }

   #[test]
   fn lists_each_game_once_newest_first() {
      let history = history_of(SESSION);

      assert_eq!(history.user_id, Some(8));
      assert_eq!(
         history.games,
         vec![
            PlayedGame {
               universe_id: Some(950),
               place_id: 200,
               job_id: "33333333-3333-4333-8333-333333333333".to_string(),
               last_played: 1_790_460_915,
            },
            // The teleport's log names no universe, so it stays apart until
            // the universe is looked up.
            PlayedGame {
               universe_id: None,
               place_id: 101,
               job_id: "22222222-2222-4222-8222-222222222222".to_string(),
               last_played: 1_790_460_782,
            },
            PlayedGame {
               universe_id: Some(900),
               place_id: 100,
               job_id: "11111111-1111-4111-8111-111111111111".to_string(),
               last_played: 1_790_460_770,
            },
         ]
      );
   }

   #[test]
   fn a_found_universe_merges_the_teleport_into_its_game() {
      let mut history = history_of(SESSION);

      history.find_universes(|place| (place == 101).then_some(900));

      assert_eq!(history.games.len(), 2);
      assert_eq!(history.games[1].place_id, 101);
      assert_eq!(history.games[1].universe_id, Some(900));
      assert_eq!(history.games[1].job_id, "22222222-2222-4222-8222-222222222222");
   }

   #[test]
   fn an_older_visit_never_replaces_a_newer_one() {
      let lines: Vec<&str> = SESSION.lines().collect();
      let newest_game = lines[8..].join("\n");
      let first_game = lines[..4].join("\n");
      let mut history = history_of(&newest_game);

      for visit in visits_in(&first_game) {
         history.add(visit);
      }

      // Reading the same logs again changes nothing.
      for visit in visits_in(SESSION) {
         history.add(visit);
      }

      assert_eq!(history.user_id, Some(8));
      assert_eq!(history.games[0].place_id, 200);
      assert_eq!(history, history_of(SESSION));

      // An earlier visit to the same game, from a log read later.
      history.add(Visit {
         game: Game {
            place_id: 201,
            universe_id: Some(950),
            job_id: "44444444-4444-4444-8444-444444444444".to_string(),
            user_id: Some(9),
         },
         at: 1_790_000_000,
      });

      assert_eq!(history, history_of(SESSION));
   }

   #[test]
   fn finds_the_game_being_played_at_a_time() {
      let found = sessions_in(SESSION, 1_790_470_000);
      let place_at = |at: u64| game_at(&found, at).map(|game| game.place_id);

      // 22:12:55, inside the first game; 22:13:30, after the teleport.
      assert_eq!(place_at(1_790_460_775), Some(100));
      assert_eq!(place_at(1_790_460_810), Some(101));
      // 22:14:30, between leaving and the next join.
      assert_eq!(place_at(1_790_460_870), None);
      // 22:20:00, in the last game, which the log ends inside.
      assert_eq!(place_at(1_790_461_200), Some(200));

      // The same time, but the log was last written before it.
      let written_earlier = sessions_in(SESSION, 1_790_461_000);
      assert_eq!(game_at(&written_earlier, 1_790_461_200), None);
   }

   #[test]
   fn the_latest_join_across_logs_names_the_game() {
      let folder = scratch("game-at");
      let lines: Vec<&str> = SESSION.lines().collect();

      fs::write(folder.join("0.740_Player_a_last.log"), lines[..4].join("\n")).unwrap();
      fs::write(folder.join("0.740_Player_b_last.log"), lines[8..].join("\n")).unwrap();
      fs::write(folder.join("0.740_Studio_c_last.log"), SESSION).unwrap();

      let found = sessions(&folder);
      let place_at = |at: u64| game_at(&found, at).map(|game| game.place_id);

      assert_eq!(found.len(), 2);
      assert_eq!(place_at(1_790_460_775), Some(100));
      assert_eq!(place_at(1_790_460_920), Some(200));
      assert_eq!(place_at(1_790_460_000), None);
      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn reads_clip_times_with_their_offsets() {
      assert_eq!(rfc3339_seconds("2026-09-26T22:12:50Z"), Some(1_790_460_770));
      assert_eq!(rfc3339_seconds("2026-09-26T17:12:50-05:00"), Some(1_790_460_770));
      assert_eq!(rfc3339_seconds("2026-09-27T00:12:50+02:00"), Some(1_790_460_770));
      assert_eq!(rfc3339_seconds("2026-09-26T17:12:50.25-0500"), Some(1_790_460_770));
      assert_eq!(rfc3339_seconds("2026-09-26T17:12:50"), None);
      assert_eq!(rfc3339_seconds("2026-09-26T17:12:50+5"), None);
      assert_eq!(rfc3339_seconds(""), None);
   }

   #[test]
   fn a_cancelled_join_is_not_a_visit() {
      let text = "\
2026-09-26T22:12:50.450Z,1.0,1,6 [FLog::Output] ! Joining game '11111111-1111-4111-8111-111111111111' place 100 at 10.0.0.1
2026-09-26T22:12:51.000Z,1.0,1,6 [FLog::SingleSurfaceApp] leaveUGCGameInternal
";

      assert!(visits_in(text).is_empty());
   }

   #[test]
   fn keeps_what_roblox_deleted_and_skips_other_logs() {
      let folder = scratch("merge");
      let logs = folder.join("Logs");
      let file = folder.join("history.json");
      let lines: Vec<&str> = SESSION.lines().collect();

      fs::create_dir_all(&logs).unwrap();
      fs::write(logs.join("0.740_Player_a_last.log"), lines[..4].join("\n")).unwrap();
      fs::write(logs.join("0.740_Studio_b_last.log"), lines[8..].join("\n")).unwrap();

      let mut history = load(&file);

      for visit in visits_in_logs(&logs) {
         history.add(visit);
      }

      save(&file, &history).unwrap();
      fs::remove_file(logs.join("0.740_Player_a_last.log")).unwrap();

      assert_eq!(load(&file), history);
      assert_eq!(history.games.len(), 1);
      assert_eq!(history.games[0].place_id, 100);
      assert!(!folder.join("history.json.partial").exists());
   }

   #[test]
   fn places_are_looked_up_without_holding_the_history_file() {
      let folder = scratch("lookup-lock");
      let logs = folder.join("Logs");
      let file = folder.join("history.json");
      let (started, lookup_started) = mpsc::channel();
      let (release, released) = mpsc::channel::<()>();
      let released = Mutex::new(released);

      fs::create_dir_all(&logs).unwrap();
      fs::write(logs.join("0.740_Player_a_last.log"), SESSION.replace("place 101", "place 7101")).unwrap();

      thread::scope(|scope| {
         let reading = scope.spawn(|| {
            stored_history(&logs, &file, |place| {
               let _ = started.send(place);
               let _ = released.lock().unwrap().recv_timeout(Duration::from_secs(10));

               (place == 7101).then_some(900)
            })
         });

         assert_eq!(lookup_started.recv_timeout(Duration::from_secs(10)), Ok(7101));

         let (finished, other_finished) = mpsc::channel();
         let other_file = file.clone();

         scope.spawn(move || {
            update_stored(&other_file, |_| {});
            let _ = finished.send(());
         });

         let other_waited = other_finished.recv_timeout(Duration::from_secs(2)).is_err();
         let _ = release.send(());
         let history = reading.join().unwrap();

         assert!(!other_waited, "another read waited while a place was looked up");
         assert_eq!(history.games.len(), 2);
         assert_eq!(history.games[1].universe_id, Some(900));
         assert_eq!(load(&file), history);
      });
   }

   #[test]
   fn looks_up_a_few_places_at_once() {
      let places: Vec<u64> = (8000..8012).collect();
      let running = AtomicUsize::new(0);
      let most = AtomicUsize::new(0);
      let found = look_up_universes(&places, &|place| {
         let now = running.fetch_add(1, Ordering::SeqCst) + 1;

         most.fetch_max(now, Ordering::SeqCst);
         thread::sleep(Duration::from_millis(30));
         running.fetch_sub(1, Ordering::SeqCst);

         Some(place + 1)
      });
      let most = most.load(Ordering::SeqCst);

      assert_eq!(found.len(), 12);
      assert_eq!(found.get(&8005), Some(&8006));
      assert!(most > 1 && most <= LOOKUPS_AT_ONCE, "{most} lookups ran at once");
   }

   #[test]
   fn a_place_whose_lookup_failed_waits_before_the_next() {
      let calls = AtomicUsize::new(0);
      let failing = |_| {
         calls.fetch_add(1, Ordering::SeqCst);

         None
      };

      assert!(look_up_universes(&[8101], &failing).is_empty());
      assert!(look_up_universes(&[8101], &failing).is_empty());
      assert_eq!(calls.load(Ordering::SeqCst), 1);
      assert_eq!(look_up_universes(&[8102], &|place| Some(place + 1)).get(&8102), Some(&8103));
   }

   #[test]
   fn an_unreadable_file_starts_over() {
      let folder = scratch("unreadable");
      let file = folder.join("history.json");

      fs::write(&file, "{ not json").unwrap();

      assert_eq!(load(&file), History::default());
      assert_eq!(load(&folder.join("missing.json")), History::default());
   }

   #[test]
   fn keeps_the_newest_fifty_games() {
      let mut history = History::default();

      for place in 0..60u64 {
         history.add(Visit {
            game: Game {
               place_id: place,
               universe_id: Some(place),
               job_id: String::new(),
               user_id: None,
            },
            at: place,
         });
      }

      assert_eq!(history.games.len(), MAXIMUM_GAMES);
      assert_eq!(history.games[0].place_id, 59);
      assert_eq!(history.games[MAXIMUM_GAMES - 1].place_id, 10);
   }
}
