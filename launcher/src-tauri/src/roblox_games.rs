// A Roblox experience's name and icon from Roblox's public web APIs, as
// Bloxstrap looks them up for its Discord presence. Only IDs from the Roblox
// log are sent; no account or session data is.

use std::collections::HashMap;
use std::process::Command;
use std::thread;

use serde::Serialize;
use serde_json::Value;

const CURL: &str = "/usr/bin/curl";
const REQUEST_SECONDS: &str = "10";

#[derive(Clone, Debug, PartialEq)]
pub struct GameDetails {
   pub name: String,
   pub icon_url: Option<String>,
}

pub fn details(universe_id: u64) -> Option<GameDetails> {
   let games = fetch_json(&format!(
      "https://games.roblox.com/v1/games?universeIds={universe_id}"
   ))?;
   let name = name_in(&games)?;
   let icons = fetch_json(&format!(
      "https://thumbnails.roblox.com/v1/games/icons?universeIds={universe_id}&size=512x512&format=Png&isCircular=false"
   ));

   Some(GameDetails {
      name,
      icon_url: icons.as_ref().and_then(icon_in),
   })
}

/// What the Play page shows of a game. Every field is optional because each
/// comes from a separate request that can fail on its own.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GameInfo {
   pub name: Option<String>,
   // The place a "join this game" link should name; a teleport can leave a
   // player in another place of the same game.
   pub root_place_id: Option<u64>,
   pub playing: Option<u64>,
   pub icon_url: Option<String>,
   pub art_url: Option<String>,
}

/// A Roblox account's public profile.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Player {
   pub user_id: u64,
   pub name: String,
   pub display_name: String,
   pub avatar_url: Option<String>,
}

/// Names, player counts, icons and art for several games at once.
pub fn describe(universe_ids: &[u64]) -> HashMap<u64, GameInfo> {
   if universe_ids.is_empty() {
      return HashMap::new();
   }

   let ids = universe_ids.iter().map(u64::to_string).collect::<Vec<_>>().join(",");
   let (games, icons, art) = thread::scope(|scope| {
      let games = scope.spawn(|| fetch_json(&format!("https://games.roblox.com/v1/games?universeIds={ids}")));
      let icons = scope.spawn(|| {
         fetch_json(&format!(
            "https://thumbnails.roblox.com/v1/games/icons?universeIds={ids}&size=512x512&format=Png&isCircular=false"
         ))
      });
      let art = scope.spawn(|| {
         fetch_json(&format!(
            "https://thumbnails.roblox.com/v1/games/multiget/thumbnails?universeIds={ids}&countPerUniverse=1&defaults=true&size=768x432&format=Png&isCircular=false"
         ))
      });

      (
         games.join().ok().flatten(),
         icons.join().ok().flatten(),
         art.join().ok().flatten(),
      )
   });

   game_infos(universe_ids, games.as_ref(), icons.as_ref(), art.as_ref())
}

pub fn player(user_id: u64) -> Option<Player> {
   let (profile, headshot) = thread::scope(|scope| {
      let profile = scope.spawn(|| fetch_json(&format!("https://users.roblox.com/v1/users/{user_id}")));
      let headshot = scope.spawn(|| {
         fetch_json(&format!(
            "https://thumbnails.roblox.com/v1/users/avatar-headshot?userIds={user_id}&size=150x150&format=Png&isCircular=false"
         ))
      });

      (profile.join().ok().flatten(), headshot.join().ok().flatten())
   });

   player_in(user_id, &profile?, headshot.as_ref())
}

/// For joins whose log carries no universe ID.
pub fn universe_of_place(place_id: u64) -> Option<u64> {
   fetch_json(&format!(
      "https://apis.roblox.com/universes/v1/places/{place_id}/universe"
   ))?["universeId"]
      .as_u64()
}

fn fetch_json(url: &str) -> Option<Value> {
   let output = Command::new(CURL)
      .args([
         "--fail",
         "--silent",
         "--max-time",
         REQUEST_SECONDS,
         "--header",
         "Accept: application/json",
         url,
      ])
      .output()
      .ok()?;

   if !output.status.success() {
      return None;
   }

   serde_json::from_slice(&output.stdout).ok()
}

fn name_in(games: &Value) -> Option<String> {
   let name = games["data"][0]["name"].as_str()?.trim();

   (!name.is_empty()).then(|| name.to_string())
}

fn icon_in(icons: &Value) -> Option<String> {
   ready_image(&icons["data"][0])
}

fn ready_image(image: &Value) -> Option<String> {
   let is_ready = image["state"] == "Completed";
   let url = image["imageUrl"].as_str()?;

   (is_ready && url.starts_with("https://")).then(|| url.to_string())
}

fn entries(response: Option<&Value>) -> &[Value] {
   response
      .and_then(|value| value["data"].as_array())
      .map(Vec::as_slice)
      .unwrap_or_default()
}

// Roblox answers batched requests in its own order, so every entry is matched
// by its ID.
fn game_infos(
   universe_ids: &[u64],
   games: Option<&Value>,
   icons: Option<&Value>,
   art: Option<&Value>,
) -> HashMap<u64, GameInfo> {
   let mut infos: HashMap<u64, GameInfo> = universe_ids.iter().map(|id| (*id, GameInfo::default())).collect();

   for game in entries(games) {
      let Some(info) = game["id"].as_u64().and_then(|id| infos.get_mut(&id)) else {
         continue;
      };
      let name = game["name"].as_str().map(str::trim).unwrap_or_default();

      info.name = (!name.is_empty()).then(|| name.to_string());
      info.root_place_id = game["rootPlaceId"].as_u64();
      info.playing = game["playing"].as_u64();
   }

   for icon in entries(icons) {
      if let Some(info) = icon["targetId"].as_u64().and_then(|id| infos.get_mut(&id)) {
         info.icon_url = ready_image(icon);
      }
   }

   for game_art in entries(art) {
      if let Some(info) = game_art["universeId"].as_u64().and_then(|id| infos.get_mut(&id)) {
         info.art_url = ready_image(&game_art["thumbnails"][0]);
      }
   }

   infos
}

fn player_in(user_id: u64, profile: &Value, headshot: Option<&Value>) -> Option<Player> {
   let name = profile["name"].as_str()?.trim();
   let display_name = profile["displayName"].as_str().map(str::trim).unwrap_or_default();

   if name.is_empty() {
      return None;
   }

   Some(Player {
      user_id,
      name: name.to_string(),
      display_name: if display_name.is_empty() { name } else { display_name }.to_string(),
      avatar_url: headshot.and_then(icon_in),
   })
}

#[cfg(test)]
mod tests {
   use serde_json::json;

   use super::*;

   #[test]
   fn reads_names_and_ready_icons() {
      let games = json!({ "data": [{ "id": 383310974, "rootPlaceId": 920587237, "name": " Adopt Me! " }] });
      let ready = json!({ "data": [{ "targetId": 383310974, "state": "Completed", "imageUrl": "https://tr.rbxcdn.com/x/512/512/Image/Png" }] });
      let pending = json!({ "data": [{ "targetId": 383310974, "state": "Pending", "imageUrl": "" }] });

      assert_eq!(name_in(&games).as_deref(), Some("Adopt Me!"));
      assert_eq!(name_in(&json!({ "data": [] })), None);
      assert_eq!(
         icon_in(&ready).as_deref(),
         Some("https://tr.rbxcdn.com/x/512/512/Image/Png")
      );
      assert_eq!(icon_in(&pending), None);
   }

   #[test]
   fn matches_batched_answers_by_id() {
      let games = json!({ "data": [
         { "id": 2440500124u64, "rootPlaceId": 6516141723u64, "name": "DOORS", "playing": 47154 },
         { "id": 383310974, "rootPlaceId": 920587237, "name": " Adopt Me! ", "playing": 140032 },
      ] });
      let icons = json!({ "data": [
         { "targetId": 2440500124u64, "state": "Completed", "imageUrl": "https://tr.rbxcdn.com/doors" },
         { "targetId": 383310974, "state": "Pending", "imageUrl": "" },
      ] });
      let art = json!({ "data": [
         { "universeId": 383310974, "thumbnails": [{ "state": "Completed", "imageUrl": "https://tr.rbxcdn.com/adopt" }] },
      ] });
      let infos = game_infos(&[383310974, 2440500124, 7], Some(&games), Some(&icons), Some(&art));

      assert_eq!(
         infos[&383310974],
         GameInfo {
            name: Some("Adopt Me!".to_string()),
            root_place_id: Some(920587237),
            playing: Some(140032),
            icon_url: None,
            art_url: Some("https://tr.rbxcdn.com/adopt".to_string()),
         }
      );
      assert_eq!(infos[&2440500124].icon_url.as_deref(), Some("https://tr.rbxcdn.com/doors"));
      assert_eq!(infos[&2440500124].art_url, None);
      assert_eq!(infos[&7], GameInfo::default());
      assert_eq!(game_infos(&[7], None, None, None)[&7], GameInfo::default());
   }

   #[test]
   fn reads_profiles_and_falls_back_to_the_user_name() {
      let headshot = json!({ "data": [{ "targetId": 1, "state": "Completed", "imageUrl": "https://tr.rbxcdn.com/face" }] });
      let player = player_in(1, &json!({ "name": "Roblox", "displayName": "Builder" }), Some(&headshot)).unwrap();

      assert_eq!(player.display_name, "Builder");
      assert_eq!(player.avatar_url.as_deref(), Some("https://tr.rbxcdn.com/face"));
      assert_eq!(player_in(1, &json!({ "name": "Roblox", "displayName": "" }), None).unwrap().display_name, "Roblox");
      assert_eq!(player_in(1, &json!({ "errors": [] }), None), None);
   }
}
