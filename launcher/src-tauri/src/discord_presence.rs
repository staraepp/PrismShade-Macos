// Shows the Roblox game being played, and the preset, on the account's Discord
// profile while a PrismShade Play runs (ADR 0007). Nothing is shown when
// Discord is closed, and the activity is cleared when Roblox quits.

use std::collections::HashMap;
use std::path::Path;
use std::thread;
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use serde_json::{json, Value};

use crate::discord_ipc::DiscordClient;
use crate::roblox_activity::{self, ActivityChange, ActivityTracker, Game, LineTail};
use crate::roblox_games::{self, GameDetails};

/// The devs' Discord application, from discord.com/developers. Presence is
/// off until it is set; its Rich Presence art must include `LOGO_ASSET`.
pub const APPLICATION_ID: &str = "";
const LOGO_ASSET: &str = "prismshade";

const POLL_INTERVAL: Duration = Duration::from_secs(1);
const LOG_WAIT: Duration = Duration::from_secs(60);
const RECONNECT_INTERVAL: Duration = Duration::from_secs(15);
// Discord accepts 128 characters in each text line.
const MAXIMUM_TEXT: usize = 120;

pub fn is_available() -> bool {
   !APPLICATION_ID.is_empty()
}

/// Follows the Roblox a Play started until `is_running` turns false.
pub fn follow(logs: &Path, launched: SystemTime, preset: Option<String>, is_running: impl Fn() -> bool) {
   let Some(log) = wait_for_log(logs, launched, &is_running) else {
      return;
   };
   let mut tail = LineTail::from_start(&log);
   let mut tracker = ActivityTracker::default();
   let mut presence = Presence::default();
   let mut known_games: HashMap<u64, Option<GameDetails>> = HashMap::new();

   while is_running() {
      for line in tail.read_lines() {
         match tracker.feed(&line) {
            Some(ActivityChange::Joined(game)) => {
               let details = details_of(&game, &mut known_games);

               presence.wanted = Some(activity(&game, details.as_ref(), preset.as_deref(), unix_now()));
               presence.shown = false;
            }
            Some(ActivityChange::Left) => {
               presence.wanted = None;
               presence.shown = false;
            }
            None => {}
         }
      }

      presence.sync();
      thread::sleep(POLL_INTERVAL);
   }

   presence.wanted = None;
   presence.shown = false;
   presence.sync();
}

fn wait_for_log(
   logs: &Path,
   launched: SystemTime,
   is_running: &impl Fn() -> bool,
) -> Option<std::path::PathBuf> {
   let started = SystemTime::now();

   while is_running() {
      if let Some(log) = roblox_activity::newest_player_log(logs, launched) {
         return Some(log);
      }

      let waited = started.elapsed().unwrap_or_default();

      if waited > LOG_WAIT {
         return None;
      }

      thread::sleep(POLL_INTERVAL);
   }

   None
}

fn details_of(game: &Game, known_games: &mut HashMap<u64, Option<GameDetails>>) -> Option<GameDetails> {
   let universe_id = game
      .universe_id
      .or_else(|| roblox_games::universe_of_place(game.place_id))?;

   known_games
      .entry(universe_id)
      .or_insert_with(|| roblox_games::details(universe_id))
      .clone()
}

// The activity Discord should show, and whether it currently does. Discord
// may start or quit at any time, so sending is retried on a slow timer.
#[derive(Default)]
struct Presence {
   client: Option<DiscordClient>,
   wanted: Option<Value>,
   shown: bool,
   last_attempt: Option<SystemTime>,
}

impl Presence {
   fn sync(&mut self) {
      if self.shown {
         return;
      }

      if self.client.is_none() {
         let is_retry_due = self
            .last_attempt
            .and_then(|attempt| attempt.elapsed().ok())
            .map_or(true, |elapsed| elapsed >= RECONNECT_INTERVAL);

         // With nothing to show and no connection, Discord shows nothing.
         if self.wanted.is_none() || !is_retry_due {
            self.shown = self.wanted.is_none();
            return;
         }

         self.last_attempt = Some(SystemTime::now());
         self.client = DiscordClient::connect(APPLICATION_ID).ok();
      }

      let Some(client) = self.client.as_mut() else {
         return;
      };

      let sent = match &self.wanted {
         Some(activity) => client.set_activity(activity.clone()),
         None => client.clear_activity(),
      };

      match sent {
         Ok(()) => self.shown = true,
         Err(_) => self.client = None,
      }
   }
}

fn activity(game: &Game, details: Option<&GameDetails>, preset: Option<&str>, started: u64) -> Value {
   let name = details.map_or("a Roblox game", |details| details.name.as_str());
   let icon = details.and_then(|details| details.icon_url.as_deref());
   let state = preset.map_or_else(
      || "With PrismShade".to_string(),
      |preset| format!("PrismShade preset: {preset}"),
   );
   let assets = match icon {
      Some(icon) => json!({
         "large_image": icon,
         "large_text": shortened(name),
         "small_image": LOGO_ASSET,
         "small_text": "PrismShade",
      }),
      None => json!({ "large_image": LOGO_ASSET, "large_text": "PrismShade" }),
   };

   json!({
      "details": shortened(&format!("Playing {name}")),
      "state": shortened(&state),
      "timestamps": { "start": started },
      "assets": assets,
      "buttons": [{
         "label": "See game page",
         "url": format!("https://www.roblox.com/games/{}", game.place_id),
      }],
   })
}

fn shortened(text: &str) -> String {
   text.chars().take(MAXIMUM_TEXT).collect()
}

fn unix_now() -> u64 {
   SystemTime::now()
      .duration_since(UNIX_EPOCH)
      .map(|elapsed| elapsed.as_secs())
      .unwrap_or_default()
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn activities_name_the_game_and_the_preset() {
      let game = Game {
         place_id: 920587237,
         universe_id: Some(383310974),
         job_id: String::new(),
         user_id: None,
      };
      let details = GameDetails {
         name: "Adopt Me!".to_string(),
         icon_url: Some("https://tr.rbxcdn.com/icon".to_string()),
      };
      let shown = activity(&game, Some(&details), Some("Glossy"), 1_790_000_000);

      assert_eq!(shown["details"], "Playing Adopt Me!");
      assert_eq!(shown["state"], "PrismShade preset: Glossy");
      assert_eq!(shown["assets"]["large_image"], "https://tr.rbxcdn.com/icon");
      assert_eq!(shown["assets"]["small_image"], LOGO_ASSET);
      assert_eq!(
         shown["buttons"][0]["url"],
         "https://www.roblox.com/games/920587237"
      );
      assert_eq!(shown["timestamps"]["start"], 1_790_000_000);
   }

   #[test]
   fn an_unknown_game_still_shows_prismshade() {
      let game = Game {
         place_id: 1,
         universe_id: None,
         job_id: String::new(),
         user_id: None,
      };
      let shown = activity(&game, None, None, 0);

      assert_eq!(shown["details"], "Playing a Roblox game");
      assert_eq!(shown["state"], "With PrismShade");
      assert_eq!(shown["assets"]["large_image"], LOGO_ASSET);
      assert!(shortened(&"x".repeat(500)).chars().count() == MAXIMUM_TEXT);
   }
}
