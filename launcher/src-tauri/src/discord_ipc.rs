// A minimal client for Discord's local RPC socket, enough to set and clear a
// Rich Presence activity. Each frame is a little-endian opcode and length
// followed by JSON: https://discord.com/developers/docs/topics/rpc

use std::io::{self, Read, Write};
use std::os::unix::net::UnixStream;
use std::path::{Path, PathBuf};
use std::time::Duration;

use serde_json::{json, Value};

const OPCODE_HANDSHAKE: u32 = 0;
const OPCODE_FRAME: u32 = 1;
const OPCODE_CLOSE: u32 = 2;
const RPC_VERSION: u32 = 1;
const SOCKET_COUNT: u32 = 10;
const REPLY_TIMEOUT: Duration = Duration::from_secs(5);
// Discord's frames are small; anything larger is not a reply to us.
const MAXIMUM_FRAME_BYTES: u32 = 64 * 1024;

pub struct DiscordClient {
   stream: UnixStream,
   nonce: u64,
}

impl DiscordClient {
   /// Connects to the first Discord socket that accepts the handshake.
   pub fn connect(application_id: &str) -> io::Result<Self> {
      let mut last_error = io::Error::new(io::ErrorKind::NotFound, "Discord isn't running");

      for path in socket_paths() {
         match Self::connect_at(&path, application_id) {
            Ok(client) => return Ok(client),
            Err(error) => last_error = error,
         }
      }

      Err(last_error)
   }

   pub fn connect_at(path: &Path, application_id: &str) -> io::Result<Self> {
      let stream = UnixStream::connect(path)?;

      stream.set_read_timeout(Some(REPLY_TIMEOUT))?;
      stream.set_write_timeout(Some(REPLY_TIMEOUT))?;

      let mut client = DiscordClient { stream, nonce: 0 };
      let handshake = json!({ "v": RPC_VERSION, "client_id": application_id });

      write_frame(&mut client.stream, OPCODE_HANDSHAKE, &handshake)?;

      let (opcode, reply) = read_frame(&mut client.stream)?;
      let is_ready = opcode == OPCODE_FRAME && reply["evt"] == "READY";

      if !is_ready {
         return Err(io::Error::other(format!(
            "Discord refused the connection: {reply}"
         )));
      }

      Ok(client)
   }

   /// Shows `activity` on the account's profile. `null` clears it.
   pub fn set_activity(&mut self, activity: Value) -> io::Result<()> {
      self.nonce += 1;

      let command = json!({
         "cmd": "SET_ACTIVITY",
         "args": { "pid": std::process::id(), "activity": activity },
         "nonce": self.nonce.to_string(),
      });

      write_frame(&mut self.stream, OPCODE_FRAME, &command)?;

      let (opcode, reply) = read_frame(&mut self.stream)?;

      if opcode == OPCODE_CLOSE || reply["evt"] == "ERROR" {
         return Err(io::Error::other(format!(
            "Discord rejected the activity: {reply}"
         )));
      }

      Ok(())
   }

   pub fn clear_activity(&mut self) -> io::Result<()> {
      self.set_activity(Value::Null)
   }
}

// Discord listens on discord-ipc-0 to discord-ipc-9 in the account's
// temporary folder.
fn socket_paths() -> Vec<PathBuf> {
   let temporary = std::env::var_os("TMPDIR").map_or_else(|| PathBuf::from("/tmp"), PathBuf::from);

   (0..SOCKET_COUNT)
      .map(|index| temporary.join(format!("discord-ipc-{index}")))
      .collect()
}

fn write_frame(stream: &mut impl Write, opcode: u32, payload: &Value) -> io::Result<()> {
   let body = payload.to_string();
   let length = u32::try_from(body.len()).map_err(io::Error::other)?;
   let mut frame = Vec::with_capacity(8 + body.len());

   frame.extend_from_slice(&opcode.to_le_bytes());
   frame.extend_from_slice(&length.to_le_bytes());
   frame.extend_from_slice(body.as_bytes());
   stream.write_all(&frame)
}

fn read_frame(stream: &mut impl Read) -> io::Result<(u32, Value)> {
   let mut header = [0u8; 8];

   stream.read_exact(&mut header)?;

   let opcode = u32::from_le_bytes([header[0], header[1], header[2], header[3]]);
   let length = u32::from_le_bytes([header[4], header[5], header[6], header[7]]);

   if length > MAXIMUM_FRAME_BYTES {
      return Err(io::Error::other("Discord sent an oversized frame"));
   }

   let mut body = vec![0u8; length as usize];

   stream.read_exact(&mut body)?;

   let payload = serde_json::from_slice(&body).map_err(io::Error::other)?;

   Ok((opcode, payload))
}

#[cfg(test)]
mod tests {
   use std::os::unix::net::UnixListener;
   use std::thread;

   use super::*;

   #[test]
   fn frames_round_trip() {
      let mut bytes = Vec::new();

      write_frame(&mut bytes, OPCODE_FRAME, &json!({ "cmd": "X" })).unwrap();
      assert_eq!(&bytes[..4], &1u32.to_le_bytes());
      assert_eq!(&bytes[4..8], &11u32.to_le_bytes());

      let (opcode, payload) = read_frame(&mut bytes.as_slice()).unwrap();

      assert_eq!(opcode, OPCODE_FRAME);
      assert_eq!(payload["cmd"], "X");
   }

   #[test]
   fn shakes_hands_then_sets_and_clears_an_activity() {
      let folder = std::env::temp_dir().join(format!("prismshade-discord-{}", std::process::id()));
      let _ = std::fs::remove_dir_all(&folder);
      std::fs::create_dir_all(&folder).unwrap();

      let socket = folder.join("discord-ipc-0");
      let listener = UnixListener::bind(&socket).unwrap();
      let server = thread::spawn(move || {
         let (mut stream, _) = listener.accept().unwrap();
         let (opcode, handshake) = read_frame(&mut stream).unwrap();

         assert_eq!(opcode, OPCODE_HANDSHAKE);
         assert_eq!(handshake["client_id"], "123");
         write_frame(
            &mut stream,
            OPCODE_FRAME,
            &json!({ "cmd": "DISPATCH", "evt": "READY" }),
         )
         .unwrap();

         let mut activities = Vec::new();

         for _ in 0..2 {
            let (_, command) = read_frame(&mut stream).unwrap();

            activities.push(command["args"]["activity"].clone());
            write_frame(
               &mut stream,
               OPCODE_FRAME,
               &json!({ "cmd": "SET_ACTIVITY", "evt": null }),
            )
            .unwrap();
         }

         activities
      });

      let mut client = DiscordClient::connect_at(&socket, "123").unwrap();

      client.set_activity(json!({ "details": "Playing" })).unwrap();
      client.clear_activity().unwrap();

      assert_eq!(
         server.join().unwrap(),
         vec![json!({ "details": "Playing" }), Value::Null]
      );
   }
}
