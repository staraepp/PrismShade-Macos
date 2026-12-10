// Game looks (ADR 0065): a preset chosen for a game is loaded when Roblox enters that game and
// the preset that was on before comes back when it leaves. The launcher follows the game from
// Roblox's log, as Discord presence does, and asks the runtime for a preset through the
// look-request file beside ReShade.ini; the runtime takes nothing else from that file.

use std::fs;
use std::path::{Path, PathBuf};
use std::thread;
use std::time::{Duration, SystemTime};

use serde::{Deserialize, Serialize};

use crate::presets;
use crate::roblox_activity::{self, ActivityChange, ActivityTracker, Game, LineTail};
use crate::roblox_games;

const LOOK_REQUEST_NAME: &str = "look-request";
const POLL_INTERVAL: Duration = Duration::from_millis(750);
const LOG_WAIT: Duration = Duration::from_secs(120);

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GameLook {
   // A game is its universe; a place stands in when the universe is not known.
   pub universe_id: Option<u64>,
   pub place_id: u64,
   pub preset: PathBuf,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct GameLooks {
   pub looks: Vec<GameLook>,
}

impl GameLooks {
   /// The preset chosen for `game`, matched by universe, or by place when either side lacks one.
   pub fn look_for(&self, game: &Game) -> Option<&Path> {
      self
         .looks
         .iter()
         .find(|look| is_same_game(look, game.universe_id, game.place_id))
         .map(|look| look.preset.as_path())
   }

   /// Chooses `preset` for a game, or forgets the game's look when it is `None`.
   pub fn set(&mut self, universe_id: Option<u64>, place_id: u64, preset: Option<PathBuf>) {
      self.looks.retain(|look| !is_same_game(look, universe_id, place_id));

      if let Some(preset) = preset {
         self.looks.push(GameLook {
            universe_id,
            place_id,
            preset,
         });
      }
   }
}

fn is_same_game(look: &GameLook, universe_id: Option<u64>, place_id: u64) -> bool {
   match (look.universe_id, universe_id) {
      (Some(chosen), Some(played)) => chosen == played,
      _ => look.place_id == place_id,
   }
}

pub fn load(file: &Path) -> GameLooks {
   fs::read(file)
      .ok()
      .and_then(|bytes| serde_json::from_slice(&bytes).ok())
      .unwrap_or_default()
}

pub fn save(file: &Path, looks: &GameLooks) -> Result<(), String> {
   let text = serde_json::to_vec_pretty(looks).map_err(|error| error.to_string())?;
   let partial = file.with_extension("json.partial");

   if let Some(folder) = file.parent() {
      fs::create_dir_all(folder).map_err(|error| format!("{}: {error}", folder.display()))?;
   }

   fs::write(&partial, text).map_err(|error| format!("{}: {error}", partial.display()))?;
   fs::rename(&partial, file).map_err(|error| format!("{}: {error}", file.display()))
}

/// Asks the running runtime for `preset`. The request replaces any the runtime has not read yet.
pub fn request_preset(reshade: &Path, preset: &Path) -> Result<(), String> {
   let file = reshade.join(LOOK_REQUEST_NAME);
   let partial = reshade.join(format!(".{LOOK_REQUEST_NAME}.partial"));

   fs::write(&partial, format!("preset {}\n", preset.display()))
      .map_err(|error| format!("{}: {error}", partial.display()))?;
   fs::rename(&partial, &file).map_err(|error| format!("{}: {error}", file.display()))
}

/// The preset to put back if the launcher stops while a game look is on, kept on disk so a
/// later launcher can finish the session's job.
#[derive(Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LookReturn {
   pub home: PathBuf,
   pub look: PathBuf,
}

/// Puts back the preset from before a game look when the launcher that switched it stopped
/// before Roblox quit (for example Quit PrismShade during a game). Called only while no Play is
/// active and Roblox is closed. A preset the player picked since then is kept.
pub fn restore_after_lost_session(reshade: &Path, return_file: &Path) {
   let _ = fs::remove_file(reshade.join(LOOK_REQUEST_NAME));

   let Some(record) = fs::read(return_file)
      .ok()
      .and_then(|bytes| serde_json::from_slice::<LookReturn>(&bytes).ok())
   else {
      let _ = fs::remove_file(return_file);
      return;
   };

   let look_still_on = presets::active_path(reshade) == record.look;

   if look_still_on {
      let _ = presets::set_active(reshade, &record.home);
   }

   let _ = fs::remove_file(return_file);
}

fn record_return(return_file: &Path, record: Option<&LookReturn>) {
   let Some(record) = record else {
      let _ = fs::remove_file(return_file);
      return;
   };

   let Ok(text) = serde_json::to_vec(record) else {
      return;
   };
   let partial = return_file.with_extension("json.partial");

   if fs::write(&partial, text).is_ok() {
      let _ = fs::rename(&partial, return_file);
   }
}

/// What a session does as Roblox moves between games, kept apart from files and threads so the
/// rules can be tested.
#[derive(Debug, Default, PartialEq)]
pub struct LookSwitcher {
   // The preset that was on before a game look replaced it.
   home: Option<PathBuf>,
   // The game look last asked for, while it is still the one on.
   applied: Option<PathBuf>,
   // The last request, while ReShade.ini still names the preset that was on when it was made:
   // the runtime has not read it yet, so the preset it asks for is the one to reason about.
   unread: Option<Request>,
}

#[derive(Debug, PartialEq)]
struct Request {
   asked: PathBuf,
   was_on: PathBuf,
}

impl LookSwitcher {
   /// The preset to ask for after `change`, given the preset on now (`active`, as ReShade.ini says).
   pub fn on_change(&mut self, looks: &GameLooks, change: &ActivityChange, active: &Path) -> Option<PathBuf> {
      let current = self.current(active);
      self.forget_if_replaced(&current);

      let wanted = match change {
         ActivityChange::Joined(game) => looks.look_for(game).map(Path::to_path_buf),
         ActivityChange::Left => None,
      };

      let request = match wanted {
         // Already on: either this game look, or the player's own preset is the same file.
         Some(look) if look == current => None,
         Some(look) => {
            if self.home.is_none() {
               self.home = Some(current);
            }

            self.applied = Some(look.clone());
            Some(look)
         }
         None => self.back_home(),
      };

      if let Some(asked) = &request {
         self.unread = Some(Request {
            asked: asked.clone(),
            was_on: active.to_path_buf(),
         });
      }

      request
   }

   /// The preset ReShade.ini should name when Roblox quits, given the preset it names now.
   pub fn on_quit(&mut self, active: &Path) -> Option<PathBuf> {
      let current = self.current(active);
      self.forget_if_replaced(&current);

      let unread = self.unread.take().map(|request| request.asked);

      self.back_home().or(unread)
   }

   /// While a game look is on: the look and the preset to come back to.
   pub fn look_return(&self) -> Option<LookReturn> {
      match (&self.home, &self.applied) {
         (Some(home), Some(look)) => Some(LookReturn {
            home: home.clone(),
            look: look.clone(),
         }),
         _ => None,
      }
   }

   #[cfg(test)]
   pub fn is_switched(&self) -> bool {
      self.applied.is_some()
   }

   // The preset on as far as the switcher is concerned: the one an unread request asks for, or
   // the one ReShade.ini names.
   fn current(&mut self, active: &Path) -> PathBuf {
      if let Some(request) = &self.unread {
         if active == request.was_on && active != request.asked {
            return request.asked.clone();
         }
      }

      self.unread = None;
      active.to_path_buf()
   }

   // The player picked another preset themselves while a game look was on: that is theirs,
   // so it is not undone and becomes the preset to come back to.
   fn forget_if_replaced(&mut self, current: &Path) {
      let player_picked = self.applied.as_deref().is_some_and(|applied| applied != current);

      if player_picked {
         self.applied = None;
         self.home = None;
      }
   }

   // The preset to come back to when a game look is on, which also ends it.
   fn back_home(&mut self) -> Option<PathBuf> {
      let applied = self.applied.take();
      let home = self.home.take();

      applied.and(home)
   }
}

/// Follows the Roblox a Play started until `is_running` turns false, switching looks by game.
/// When Roblox quits with a game look still on, ReShade.ini points at the preset from before.
pub fn follow(
   logs: &Path,
   launched: SystemTime,
   reshade: &Path,
   looks_file: &Path,
   return_file: &Path,
   is_running: impl Fn() -> bool,
) {
   let looks = load(looks_file);

   if looks.looks.is_empty() {
      return;
   }

   let Some(log) = wait_for_log(logs, launched, &is_running) else {
      return;
   };
   let mut tail = LineTail::from_start(&log);
   let mut tracker = ActivityTracker::default();
   let mut switcher = LookSwitcher::default();
   let mut recorded: Option<LookReturn> = None;

   while is_running() {
      for line in tail.read_lines() {
         let Some(change) = tracker.feed(&line).map(with_universe) else {
            continue;
         };

         let active = presets::active_path(reshade);

         if let Some(preset) = switcher.on_change(&looks, &change, &active) {
            let _ = request_preset(reshade, &preset);
         }

         let wanted_record = switcher.look_return();

         if wanted_record != recorded {
            record_return(return_file, wanted_record.as_ref());
            recorded = wanted_record;
         }
      }

      thread::sleep(POLL_INTERVAL);
   }

   let _ = fs::remove_file(reshade.join(LOOK_REQUEST_NAME));

   if let Some(home) = switcher.on_quit(&presets::active_path(reshade)) {
      let _ = presets::set_active(reshade, &home);
   }

   record_return(return_file, None);
}

// A join whose log lines did not name the universe is matched by it all the same, so a look
// chosen for a game follows it into the game's other places.
fn with_universe(change: ActivityChange) -> ActivityChange {
   match change {
      ActivityChange::Joined(mut game) if game.universe_id.is_none() => {
         game.universe_id = roblox_games::universe_of_place(game.place_id);
         ActivityChange::Joined(game)
      }
      other => other,
   }
}

fn wait_for_log(logs: &Path, launched: SystemTime, is_running: &impl Fn() -> bool) -> Option<PathBuf> {
   let started = SystemTime::now();

   while is_running() {
      if let Some(log) = roblox_activity::newest_player_log(logs, launched) {
         return Some(log);
      }

      if started.elapsed().unwrap_or_default() > LOG_WAIT {
         return None;
      }

      thread::sleep(POLL_INTERVAL);
   }

   None
}

#[cfg(test)]
mod tests {
   use super::*;

   fn game(universe_id: Option<u64>, place_id: u64) -> Game {
      Game {
         place_id,
         universe_id,
         job_id: "job".to_string(),
         user_id: None,
      }
   }

   fn looks() -> GameLooks {
      let mut looks = GameLooks::default();

      looks.set(Some(10), 100, Some(PathBuf::from("/p/Glossy.ini")));
      looks.set(None, 200, Some(PathBuf::from("/p/Night.ini")));
      looks
   }

   #[test]
   fn a_look_is_found_by_universe_or_by_place() {
      let looks = looks();

      assert_eq!(looks.look_for(&game(Some(10), 101)), Some(Path::new("/p/Glossy.ini")));
      assert_eq!(looks.look_for(&game(None, 100)), Some(Path::new("/p/Glossy.ini")));
      assert_eq!(looks.look_for(&game(Some(20), 200)), Some(Path::new("/p/Night.ini")));
      assert_eq!(looks.look_for(&game(Some(30), 300)), None);
   }

   #[test]
   fn setting_a_look_replaces_the_game_and_none_forgets_it() {
      let mut looks = looks();

      looks.set(Some(10), 105, Some(PathBuf::from("/p/Warm.ini")));
      assert_eq!(looks.looks.len(), 2);
      assert_eq!(looks.look_for(&game(Some(10), 100)), Some(Path::new("/p/Warm.ini")));

      looks.set(Some(10), 105, None);
      assert_eq!(looks.look_for(&game(Some(10), 100)), None);
   }

   #[test]
   fn a_game_look_comes_on_and_the_old_preset_comes_back() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();
      let home = Path::new("/p/Mine.ini");

      let joined = ActivityChange::Joined(game(Some(10), 100));
      assert_eq!(switcher.on_change(&looks, &joined, home), Some(PathBuf::from("/p/Glossy.ini")));
      assert!(switcher.is_switched());

      assert_eq!(
         switcher.on_change(&looks, &ActivityChange::Left, Path::new("/p/Glossy.ini")),
         Some(PathBuf::from("/p/Mine.ini"))
      );
      assert!(!switcher.is_switched());
   }

   #[test]
   fn moving_between_games_with_looks_keeps_the_first_preset_to_come_back_to() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();

      switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), Path::new("/p/Mine.ini"));

      let next = ActivityChange::Joined(game(Some(20), 200));
      assert_eq!(
         switcher.on_change(&looks, &next, Path::new("/p/Glossy.ini")),
         Some(PathBuf::from("/p/Night.ini"))
      );
      assert_eq!(switcher.on_quit(Path::new("/p/Night.ini")), Some(PathBuf::from("/p/Mine.ini")));
   }

   #[test]
   fn a_game_without_a_look_brings_the_old_preset_back() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();

      switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), Path::new("/p/Mine.ini"));

      let plain = ActivityChange::Joined(game(Some(30), 300));
      assert_eq!(
         switcher.on_change(&looks, &plain, Path::new("/p/Glossy.ini")),
         Some(PathBuf::from("/p/Mine.ini"))
      );
   }

   #[test]
   fn a_preset_the_player_picked_is_never_undone() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();

      switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), Path::new("/p/Mine.ini"));

      // In the game the player switched to another preset from the overlay.
      assert_eq!(switcher.on_change(&looks, &ActivityChange::Left, Path::new("/p/Picked.ini")), None);
      assert_eq!(switcher.on_quit(Path::new("/p/Picked.ini")), None);
   }

   #[test]
   fn leaving_before_the_runtime_read_the_request_still_brings_the_old_preset_back() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();

      switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), Path::new("/p/Mine.ini"));

      // ReShade.ini still names the old preset: the look was asked for but not loaded yet.
      assert_eq!(
         switcher.on_change(&looks, &ActivityChange::Left, Path::new("/p/Mine.ini")),
         Some(PathBuf::from("/p/Mine.ini"))
      );
      assert!(!switcher.is_switched());
   }

   #[test]
   fn a_teleport_before_the_runtime_read_the_leave_keeps_the_look_on() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();
      let glossy = Path::new("/p/Glossy.ini");

      switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), Path::new("/p/Mine.ini"));

      // The look is on; leaving asks for the old preset, and the next place of the same game
      // is joined while ReShade.ini still names the look.
      assert_eq!(switcher.on_change(&looks, &ActivityChange::Left, glossy), Some(PathBuf::from("/p/Mine.ini")));
      assert_eq!(
         switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 101)), glossy),
         Some(PathBuf::from("/p/Glossy.ini"))
      );
      assert_eq!(switcher.on_quit(glossy), Some(PathBuf::from("/p/Mine.ini")));
   }

   #[test]
   fn quitting_before_the_runtime_read_the_leave_still_brings_the_old_preset_back() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();
      let glossy = Path::new("/p/Glossy.ini");

      switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), Path::new("/p/Mine.ini"));
      switcher.on_change(&looks, &ActivityChange::Left, glossy);

      assert_eq!(switcher.on_quit(glossy), Some(PathBuf::from("/p/Mine.ini")));
   }

   #[test]
   fn quitting_keeps_a_preset_the_player_picked_during_the_game() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();

      switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), Path::new("/p/Mine.ini"));

      // Roblox quit while still in the game, after the player switched from the overlay.
      assert_eq!(switcher.on_quit(Path::new("/p/Picked.ini")), None);
   }

   #[test]
   fn nothing_is_asked_when_the_game_look_is_already_on_or_no_game_has_one() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();
      let glossy = Path::new("/p/Glossy.ini");

      assert_eq!(switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), glossy), None);
      assert_eq!(switcher.on_change(&looks, &ActivityChange::Left, glossy), None);
      assert_eq!(
         switcher.on_change(&looks, &ActivityChange::Joined(game(Some(30), 300)), glossy),
         None
      );
   }

   #[test]
   fn looks_survive_a_save_and_a_request_names_the_preset() {
      let folder = std::env::temp_dir().join(format!("prismshade-game-looks-{}", std::process::id()));
      let file = folder.join("Game looks.json");

      save(&file, &looks()).unwrap();
      assert_eq!(load(&file), looks());

      request_preset(&folder, Path::new("/p/Night Two.ini")).unwrap();
      assert_eq!(
         fs::read_to_string(folder.join(LOOK_REQUEST_NAME)).unwrap(),
         "preset /p/Night Two.ini\n"
      );

      fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn a_look_on_has_a_return_and_coming_back_clears_it() {
      let looks = looks();
      let mut switcher = LookSwitcher::default();

      assert_eq!(switcher.look_return(), None);

      switcher.on_change(&looks, &ActivityChange::Joined(game(Some(10), 100)), Path::new("/p/Mine.ini"));
      assert_eq!(
         switcher.look_return(),
         Some(LookReturn {
            home: PathBuf::from("/p/Mine.ini"),
            look: PathBuf::from("/p/Glossy.ini"),
         })
      );

      switcher.on_change(&looks, &ActivityChange::Left, Path::new("/p/Glossy.ini"));
      assert_eq!(switcher.look_return(), None);
   }

   fn reshade_with_presets(name: &str, active: &str) -> PathBuf {
      let reshade = std::env::temp_dir().join(format!("prismshade-game-looks-{name}-{}", std::process::id()));

      fs::create_dir_all(&reshade).unwrap();
      fs::write(reshade.join("ReShade.ini"), format!("[GENERAL]\nPresetPath=.\\{active}\n")).unwrap();
      fs::write(reshade.join("Mine.ini"), "Techniques=SMAA@SMAA.fx\n").unwrap();
      fs::write(reshade.join("Glossy.ini"), "Techniques=MXAO@qUINT_mxao.fx\n").unwrap();
      fs::write(reshade.join("Picked.ini"), "Techniques=Bloom@Bloom.fx\n").unwrap();
      reshade
   }

   #[test]
   fn a_look_left_on_by_a_stopped_launcher_is_put_back_later() {
      let reshade = reshade_with_presets("lost", "Glossy.ini");
      let return_file = reshade.join("Game look return.json");
      let record = LookReturn {
         home: reshade.join("Mine.ini"),
         look: reshade.join("Glossy.ini"),
      };

      record_return(&return_file, Some(&record));
      request_preset(&reshade, &record.look).unwrap();
      restore_after_lost_session(&reshade, &return_file);

      assert_eq!(presets::active_path(&reshade), reshade.join("Mine.ini"));
      assert!(!return_file.exists());
      assert!(!reshade.join(LOOK_REQUEST_NAME).exists());

      fs::remove_dir_all(&reshade).unwrap();
   }

   #[test]
   fn a_preset_picked_after_the_launcher_stopped_is_kept() {
      let reshade = reshade_with_presets("picked", "Picked.ini");
      let return_file = reshade.join("Game look return.json");
      let record = LookReturn {
         home: reshade.join("Mine.ini"),
         look: reshade.join("Glossy.ini"),
      };

      record_return(&return_file, Some(&record));
      restore_after_lost_session(&reshade, &return_file);

      assert_eq!(presets::active_path(&reshade), reshade.join("Picked.ini"));
      assert!(!return_file.exists());

      fs::remove_dir_all(&reshade).unwrap();
   }

   #[test]
   fn a_missing_or_broken_file_is_no_looks() {
      let folder = std::env::temp_dir().join(format!("prismshade-game-looks-broken-{}", std::process::id()));

      fs::create_dir_all(&folder).unwrap();
      fs::write(folder.join("broken.json"), "{ not json").unwrap();

      assert_eq!(load(&folder.join("missing.json")), GameLooks::default());
      assert_eq!(load(&folder.join("broken.json")), GameLooks::default());

      fs::remove_dir_all(&folder).unwrap();
   }
}
