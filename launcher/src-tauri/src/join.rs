// Where a Play takes the player. Without a join Roblox opens its home page;
// with one, the Roblox the Play started is handed the deep link that
// Roblox's own "Play" buttons use, once it is up (roblox::open_link).

use serde::Deserialize;

#[derive(Clone, Debug, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Join {
   pub place_id: u64,
   // A server of that place; without one Roblox picks a server.
   pub job_id: Option<String>,
}

impl Join {
   pub fn link(&self) -> Result<String, String> {
      let Join { place_id, job_id } = self;

      match job_id {
         None => Ok(format!("roblox://experiences/start?placeId={place_id}")),
         Some(job_id) if is_job_id(job_id) => Ok(format!(
            "roblox://experiences/start?placeId={place_id}&gameInstanceId={job_id}"
         )),
         Some(_) => Err("That server ID isn't one Roblox uses.".to_string()),
      }
   }

   /// For the launch log, which bug reports carry: the server is named only
   /// as "the same server".
   pub fn describe(&self) -> String {
      match self.job_id {
         None => format!("place {}", self.place_id),
         Some(_) => format!("place {}, same server", self.place_id),
      }
   }
}

// Roblox server IDs are UUIDs, such as "8d27399f-dc4a-48fe-818f-73dc911fc3f2".
fn is_job_id(text: &str) -> bool {
   let groups: Vec<&str> = text.split('-').collect();
   let lengths: Vec<usize> = groups.iter().map(|group| group.len()).collect();
   let is_hex = groups.iter().all(|group| group.bytes().all(|byte| byte.is_ascii_hexdigit()));

   lengths == [8, 4, 4, 4, 12] && is_hex
}

#[cfg(test)]
mod tests {
   use super::*;

   fn join(place_id: u64, job_id: Option<&str>) -> Join {
      Join {
         place_id,
         job_id: job_id.map(str::to_string),
      }
   }

   #[test]
   fn links_a_game_or_one_of_its_servers() {
      assert_eq!(
         join(920587237, None).link().unwrap(),
         "roblox://experiences/start?placeId=920587237"
      );
      assert_eq!(
         join(6516141723, Some("8d27399f-dc4a-48fe-818f-73dc911fc3f2")).link().unwrap(),
         "roblox://experiences/start?placeId=6516141723&gameInstanceId=8d27399f-dc4a-48fe-818f-73dc911fc3f2"
      );
   }

   #[test]
   fn refuses_anything_but_a_server_id() {
      for job_id in [
         "",
         "8d27399f",
         "8d27399f-dc4a-48fe-818f-73dc911fc3f2&accessCode=1",
         "8d27399f-dc4a-48fe-818f-73dc911fc3fz",
         "8d27399f-dc4a-48fe-818f73dc-911fc3f2",
      ] {
         assert!(join(1, Some(job_id)).link().is_err(), "{job_id}");
      }
   }

   #[test]
   fn the_log_never_names_the_server() {
      let server = join(1, Some("8d27399f-dc4a-48fe-818f-73dc911fc3f2"));

      assert_eq!(server.describe(), "place 1, same server");
      assert_eq!(join(1, None).describe(), "place 1");
   }
}
