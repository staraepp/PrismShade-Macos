// The recordings the game made, for the Clips page (docs/RECORDING-AND-EDITOR-PLAN.md,
// T11): what each clip.json says and how long the clip runs, the game it was
// recorded in, found in Roblox's logs and kept beside the clip as game.json, and a
// poster frame from prismshade-render, cached outside the clip. A clip leaves the
// library only by going to the Trash.

use std::collections::HashSet;
use std::fs::{self, File};
use std::io::{Read, Seek, SeekFrom};
use std::path::{Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use std::time::UNIX_EPOCH;

use objc2_foundation::{NSFileManager, NSURL};
use serde::{Deserialize, Serialize};

use crate::caf;
use crate::launcher_assets;
use crate::recording_audio::{self, AUDIO_FILE, AUDIO_INFO_FILE};
use crate::roblox_games;
use crate::roblox_history::{self, Session};

pub const CLIP_EXTENSION: &str = "prismclip";
/// Sent to the window when a clip starts or stops recording.
pub const CLIPS_CHANGED_EVENT: &str = "clips-changed";
pub const RENDERER: &str = "prismshade-render";
const CLIP_INFO_FILE: &str = "clip.json";
const COLOR_FILE: &str = "color.mov";
const FRAMES_FILE: &str = "frames.bin";
const GAME_FILE: &str = "game.json";
const FRAMES_MAGIC: &[u8; 8] = b"PSFRAMES";
const FRAMES_HEADER_SIZE: u64 = 16;
const POSTER_HEIGHT: &str = "360";

// Posters are made one at a time; each is a process that decodes a frame.
static POSTERS: Mutex<()> = Mutex::new(());

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ClipState {
   Complete,
   /// An error ended the recording; it holds what was written before.
   Failed,
   /// Roblox is recording it now.
   Recording,
   /// The recording never ended, as when Roblox quit; it holds its whole frames.
   Interrupted,
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum ClipSound {
   /// Game sound was not asked for.
   None,
   Recorded,
   /// Asked for, but the launcher has not written any yet.
   Pending,
   /// Asked for, and it stopped early; audio.caf plays up to where it stopped.
   Partial,
   /// Asked for, and none was recorded.
   Missing,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(default, rename_all = "camelCase")]
pub struct ClipGame {
   pub place_id: u64,
   pub universe_id: Option<u64>,
   pub name: Option<String>,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipSummary {
   /// The clip folder's name, which the other commands take.
   pub id: String,
   /// When the recording started, in seconds since 1970.
   pub started: u64,
   pub duration_ms: u64,
   pub frames: u64,
   pub width: u32,
   pub height: u32,
   pub frame_rate_cap: u32,
   pub size_bytes: u64,
   pub state: ClipState,
   pub stop_reason: String,
   pub sound: ClipSound,
   /// Why partial sound stopped; empty otherwise.
   pub sound_problem: String,
   pub game: Option<ClipGame>,
}

#[derive(Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ClipLibrary {
   pub folder: PathBuf,
   /// Newest first.
   pub clips: Vec<ClipSummary>,
   /// Posters and exports need prismshade-render, which the app bundles.
   pub renderer_available: bool,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default, rename_all = "camelCase")]
struct ClipInfo {
   state: String,
   stop_reason: String,
   created: String,
   pid: u32,
   width: u32,
   height: u32,
   frame_rate_cap: u32,
   frames: u64,
   duration_ns: u64,
   audio: bool,
}

#[derive(Debug, Default, Deserialize)]
#[serde(default)]
struct AudioState {
   state: String,
   problem: String,
   frames: u64,
   anchors: serde_json::Value,
}

/// Every clip in `recordings`. Games are looked up in Roblox's logs, read once,
/// for clips without game.json, and what is found is written beside them.
pub fn list(recordings: &Path, logs: &Path, renderer: &Path) -> ClipLibrary {
   let marker = recording_audio::read_marker(recordings);
   let mut sessions: Option<Vec<Session>> = None;
   let mut clips: Vec<ClipSummary> = clip_folders(recordings)
      .iter()
      .filter_map(|clip| {
         let mut summary = summarize(clip, marker.as_deref())?;

         if summary.game.is_none() {
            let found = sessions.get_or_insert_with(|| roblox_history::sessions(logs));
            summary.game = roblox_history::game_at(found, summary.started).map(|game| ClipGame {
               place_id: game.place_id,
               universe_id: game.universe_id,
               name: None,
            });

            if let Some(game) = &summary.game {
               let _ = write_game(clip, game);
            }
         }

         Some(summary)
      })
      .collect();

   clips.sort_by(|a, b| b.started.cmp(&a.started).then_with(|| b.id.cmp(&a.id)));

   ClipLibrary {
      folder: recordings.to_path_buf(),
      clips,
      renderer_available: renderer.is_file(),
   }
}

/// Looks up the names of games clips were recorded in that game.json does not
/// name yet, from Roblox's web APIs, and keeps them there.
pub fn name_games(recordings: &Path) {
   let unnamed: Vec<(PathBuf, ClipGame)> = clip_folders(recordings)
      .into_iter()
      .filter_map(|clip| {
         let game = read_game(&clip)?;

         game.name.is_none().then_some((clip, game))
      })
      .collect();

   if unnamed.is_empty() {
      return;
   }

   let mut resolved: Vec<(PathBuf, ClipGame)> = unnamed
      .into_iter()
      .map(|(clip, mut game)| {
         game.universe_id = game.universe_id.or_else(|| roblox_games::universe_of_place(game.place_id));
         (clip, game)
      })
      .collect();
   let universes: Vec<u64> = resolved
      .iter()
      .filter_map(|(_, game)| game.universe_id)
      .collect::<HashSet<u64>>()
      .into_iter()
      .collect();
   let infos = roblox_games::describe(&universes);

   for (clip, game) in resolved.iter_mut() {
      game.name = game
         .universe_id
         .and_then(|universe| infos.get(&universe))
         .and_then(|info| info.name.clone());

      if game.universe_id.is_some() {
         let _ = write_game(clip, game);
      }
   }
}

/// The poster of clip `id` as a data URL, made once and cached in `cache`.
pub fn poster(recordings: &Path, id: &str, cache: &Path, renderer: &Path) -> Result<String, String> {
   let clip = clip_path(recordings, id)?;
   let color = fs::metadata(clip.join(COLOR_FILE)).map_err(|_| format!("{} has no video yet", stem(id)))?;
   let modified = color
      .modified()
      .ok()
      .and_then(|time| time.duration_since(UNIX_EPOCH).ok())
      .map_or(0, |elapsed| elapsed.as_secs());
   let file = cache.join(poster_name(stem(id), modified, color.len()));

   if !file.is_file() {
      let _held = POSTERS.lock().unwrap_or_else(|poisoned| poisoned.into_inner());

      if !file.is_file() {
         make_poster(&clip, &file, renderer)?;
         remove_posters(cache, |name| poster_stem(name) == Some(stem(id)) && name != file_name(&file));
      }
   }

   launcher_assets::file_as_data_url(&file).ok_or_else(|| format!("the poster of {} could not be read", stem(id)))
}

/// Removes cached posters of clips that are no longer in `library`.
pub fn prune_posters(cache: &Path, library: &ClipLibrary) {
   let kept: HashSet<&str> = library.clips.iter().map(|clip| stem(&clip.id)).collect();

   remove_posters(cache, |name| poster_stem(name).is_some_and(|clip| !kept.contains(clip)));
}

/// Moves clip `id` to the Trash, where it can be put back from.
pub fn trash(recordings: &Path, id: &str) -> Result<(), String> {
   let clip = clip_path(recordings, id)?;
   let marker = recording_audio::read_marker(recordings);

   if summarize(&clip, marker.as_deref()).is_some_and(|summary| summary.state == ClipState::Recording) {
      return Err(format!("{} is still recording. Stop it in the game first.", stem(id)));
   }

   let url = NSURL::from_directory_path(&clip).ok_or_else(|| format!("{} could not be found", clip.display()))?;

   NSFileManager::defaultManager()
      .trashItemAtURL_resultingItemURL_error(&url, None)
      .map_err(|error| format!("{} could not be moved to the Trash: {}", stem(id), error.localizedDescription()))
}

/// Shows clip `id` selected in a Finder window.
pub fn reveal(recordings: &Path, id: &str) -> Result<(), String> {
   let clip = clip_path(recordings, id)?;
   let status = Command::new("/usr/bin/open")
      .arg("-R")
      .arg(&clip)
      .status()
      .map_err(|error| error.to_string())?;

   status.success().then_some(()).ok_or_else(|| format!("open exited with {status}"))
}

/// The folder of clip `id`, which must be a clip directly inside `recordings`.
pub fn clip_path(recordings: &Path, id: &str) -> Result<PathBuf, String> {
   let is_plain_name = !id.is_empty() && !id.starts_with('.') && !id.contains('/');
   let is_clip = Path::new(id).extension().is_some_and(|extension| extension == CLIP_EXTENSION);

   if !is_plain_name || !is_clip {
      return Err(format!("{id} is not a recording"));
   }

   let clip = recordings.join(id);

   if !clip.join(CLIP_INFO_FILE).is_file() {
      return Err(format!("{} is no longer in the recordings folder", stem(id)));
   }

   Ok(clip)
}

fn clip_folders(recordings: &Path) -> Vec<PathBuf> {
   let Ok(entries) = fs::read_dir(recordings) else {
      return Vec::new();
   };

   entries
      .flatten()
      .map(|entry| entry.path())
      .filter(|path| {
         let is_clip = path.extension().is_some_and(|extension| extension == CLIP_EXTENSION);

         is_clip && path.join(CLIP_INFO_FILE).is_file()
      })
      .collect()
}

fn summarize(clip: &Path, marker: Option<&Path>) -> Option<ClipSummary> {
   let id = clip.file_name()?.to_str()?.to_string();
   let info: ClipInfo = serde_json::from_slice(&fs::read(clip.join(CLIP_INFO_FILE)).ok()?).ok()?;
   let named = marker.is_some_and(|named| named.file_name() == clip.file_name());
   let state = match info.state.as_str() {
      "complete" => ClipState::Complete,
      "failed" => ClipState::Failed,
      _ if named && recording_audio::recording_process(info.pid, clip) => ClipState::Recording,
      _ => ClipState::Interrupted,
   };
   let ended = matches!(state, ClipState::Complete | ClipState::Failed);
   let (frames, duration_ns) = if ended {
      (info.frames, info.duration_ns)
   } else {
      frames_span(&clip.join(FRAMES_FILE))
   };
   let started = roblox_history::rfc3339_seconds(&info.created)
      .or_else(|| folder_created(clip))
      .unwrap_or(0);

   let (sound, sound_problem) = sound_of(clip, info.audio);

   Some(ClipSummary {
      id,
      started,
      duration_ms: duration_ns / 1_000_000,
      frames,
      width: info.width,
      height: info.height,
      frame_rate_cap: info.frame_rate_cap,
      size_bytes: folder_size(clip),
      state,
      stop_reason: info.stop_reason,
      sound,
      sound_problem,
      game: read_game(clip),
   })
}

fn sound_of(clip: &Path, asked: bool) -> (ClipSound, String) {
   if !asked {
      return (ClipSound::None, String::new());
   }

   let audio: Option<AudioState> = fs::read(clip.join(AUDIO_INFO_FILE))
      .ok()
      .and_then(|bytes| serde_json::from_slice(&bytes).ok());

   match audio {
      Some(audio) if audio.state == "complete" => (ClipSound::Recorded, String::new()),
      Some(audio) if audio.state == "recording" && audio.frames > 0 => (ClipSound::Recorded, String::new()),
      Some(audio) if matches!(audio.state.as_str(), "waiting" | "starting" | "recording") => {
         (ClipSound::Pending, String::new())
      }
      Some(audio) if audio.state == "failed" && plays_partly(clip, &audio.anchors) => {
         (ClipSound::Partial, audio.problem)
      }
      _ => (ClipSound::Missing, String::new()),
   }
}

/// Whether sound that stopped early can be exported: the renderer places it by
/// anchors that are all numbers, and needs one before the end of the samples
/// audio.caf holds.
fn plays_partly(clip: &Path, anchors: &serde_json::Value) -> bool {
   let Some(frames) = caf::playable_frames(&clip.join(AUDIO_FILE)) else {
      return false;
   };
   let anchor_frames: Option<Vec<u64>> = anchors.as_array().and_then(|listed| {
      listed
         .iter()
         .map(|anchor| anchor["hostTimeNs"].as_u64().and(anchor["frame"].as_u64()))
         .collect()
   });

   anchor_frames.is_some_and(|anchor_frames| anchor_frames.iter().any(|frame| *frame < frames))
}

/// Frames and duration from frames.bin, for a clip that never wrote its totals: the
/// whole records, and the time from the first to the last plus one average interval.
fn frames_span(path: &Path) -> (u64, u64) {
   let Ok(mut file) = File::open(path) else {
      return (0, 0);
   };
   let mut header = [0u8; FRAMES_HEADER_SIZE as usize];
   let size = file.metadata().map_or(0, |metadata| metadata.len());
   let has_header = file.read_exact(&mut header).is_ok() && &header[..8] == FRAMES_MAGIC;
   let record_size = u64::from(u32::from_le_bytes([header[12], header[13], header[14], header[15]]));

   if !has_header || record_size < 8 {
      return (0, 0);
   }

   let count = size.saturating_sub(FRAMES_HEADER_SIZE) / record_size;
   let mut host_time_at = |record: u64| -> Option<u64> {
      let mut bytes = [0u8; 8];

      file.seek(SeekFrom::Start(FRAMES_HEADER_SIZE + record * record_size)).ok()?;
      file.read_exact(&mut bytes).ok()?;

      Some(u64::from_le_bytes(bytes))
   };

   if count < 2 {
      return (count, 0);
   }

   match (host_time_at(0), host_time_at(count - 1)) {
      (Some(first), Some(last)) if last > first => {
         let span = last - first;

         (count, span + span / (count - 1))
      }
      _ => (count, 0),
   }
}

fn folder_size(clip: &Path) -> u64 {
   fs::read_dir(clip)
      .map(|entries| {
         entries
            .flatten()
            .filter_map(|entry| entry.metadata().ok())
            .filter(|metadata| metadata.is_file())
            .map(|metadata| metadata.len())
            .sum()
      })
      .unwrap_or(0)
}

fn folder_created(clip: &Path) -> Option<u64> {
   let metadata = fs::metadata(clip).ok()?;
   let created = metadata.created().or_else(|_| metadata.modified()).ok()?;

   created.duration_since(UNIX_EPOCH).ok().map(|elapsed| elapsed.as_secs())
}

fn read_game(clip: &Path) -> Option<ClipGame> {
   let bytes = fs::read(clip.join(GAME_FILE)).ok()?;
   let game: ClipGame = serde_json::from_slice(&bytes).ok()?;

   (game.place_id != 0).then_some(game)
}

fn write_game(clip: &Path, game: &ClipGame) -> Result<(), String> {
   let file = clip.join(GAME_FILE);
   let partial = clip.join(format!(".{GAME_FILE}.partial"));
   let text = serde_json::to_vec_pretty(game).map_err(|error| error.to_string())?;

   fs::write(&partial, text).map_err(|error| format!("{}: {error}", partial.display()))?;
   fs::rename(&partial, &file).map_err(|error| format!("{}: {error}", file.display()))
}

fn make_poster(clip: &Path, out: &Path, renderer: &Path) -> Result<(), String> {
   if !renderer.is_file() {
      return Err("PrismShade's clip renderer is missing from this build".to_string());
   }

   if let Some(folder) = out.parent() {
      fs::create_dir_all(folder).map_err(|error| format!("{}: {error}", folder.display()))?;
   }

   let output = Command::new(renderer)
      .arg("poster")
      .arg("--clip")
      .arg(clip)
      .arg("--out")
      .arg(out)
      .arg("--height")
      .arg(POSTER_HEIGHT)
      .output()
      .map_err(|error| format!("the clip renderer could not start: {error}"))?;

   if output.status.success() {
      return Ok(());
   }

   let said = String::from_utf8_lossy(&output.stderr).trim().to_string();

   Err(if said.is_empty() { format!("the clip renderer exited with {}", output.status) } else { said })
}

fn remove_posters(cache: &Path, doomed: impl Fn(&str) -> bool) {
   let Ok(entries) = fs::read_dir(cache) else {
      return;
   };

   for entry in entries.flatten() {
      let name = entry.file_name().to_string_lossy().into_owned();

      if doomed(&name) {
         let _ = fs::remove_file(entry.path());
      }
   }
}

// "<clip name>-<color.mov's modification time>-<its size>.jpg", so a clip that
// changed gets a new poster.
fn poster_name(clip_stem: &str, modified: u64, size: u64) -> String {
   format!("{clip_stem}-{modified}-{size}.jpg")
}

fn poster_stem(name: &str) -> Option<&str> {
   let keyed = name.strip_suffix(".jpg")?;
   let mut parts = keyed.rsplitn(3, '-');
   let size = parts.next()?;
   let modified = parts.next()?;
   let is_key = [size, modified].iter().all(|part| !part.is_empty() && part.bytes().all(|byte| byte.is_ascii_digit()));

   is_key.then(|| parts.next()).flatten()
}

fn stem(id: &str) -> &str {
   id.strip_suffix(&format!(".{CLIP_EXTENSION}")).unwrap_or(id)
}

fn file_name(path: &Path) -> &str {
   path.file_name().and_then(|name| name.to_str()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
   use base64::Engine;

   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!("prismshade-clips-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();
      folder
   }

   fn frames_bin(times_ns: &[u64]) -> Vec<u8> {
      let mut bytes = FRAMES_MAGIC.to_vec();
      bytes.extend_from_slice(&1u32.to_le_bytes());
      bytes.extend_from_slice(&32u32.to_le_bytes());

      for (index, time) in times_ns.iter().enumerate() {
         let mut record = [0u8; 32];
         record[..8].copy_from_slice(&time.to_le_bytes());
         record[8..12].copy_from_slice(&(index as u32).to_le_bytes());
         bytes.extend_from_slice(&record);
      }

      bytes
   }

   fn write_clip(recordings: &Path, name: &str, json: &str) -> PathBuf {
      let clip = recordings.join(format!("{name}.{CLIP_EXTENSION}"));
      fs::create_dir_all(&clip).unwrap();
      fs::write(clip.join(CLIP_INFO_FILE), json).unwrap();
      fs::write(clip.join(COLOR_FILE), vec![0u8; 1000]).unwrap();
      clip
   }

   const COMPLETE: &str = r#"{"state": "complete", "stopReason": "stopped from the overlay",
      "created": "2026-09-26T17:12:55-05:00", "pid": 1, "width": 1920, "height": 1080,
      "frameRateCap": 60, "frames": 600, "durationNs": 10000000000, "audio": true}"#;

   #[test]
   fn lists_clips_newest_first_with_their_totals() {
      let recordings = scratch("list");
      let logs = scratch("list-logs");
      let older = write_clip(&recordings, "Recording 2026-09-26 at 17.12.55", COMPLETE);
      let newer_json = COMPLETE.replace("17:12:55", "18:00:00").replace("\"audio\": true", "\"audio\": false");
      write_clip(&recordings, "Recording 2026-09-26 at 18.00.00", &newer_json);
      fs::write(older.join(AUDIO_INFO_FILE), r#"{"state": "complete", "frames": 480000}"#).unwrap();
      fs::create_dir_all(recordings.join("Not a clip.prismclip")).unwrap();
      fs::create_dir_all(recordings.join("Exports")).unwrap();

      let library = list(&recordings, &logs, &recordings.join(RENDERER));

      assert_eq!(library.clips.len(), 2);
      assert!(!library.renderer_available);

      let newest = &library.clips[0];
      let oldest = &library.clips[1];
      assert_eq!(newest.id, "Recording 2026-09-26 at 18.00.00.prismclip");
      assert_eq!(newest.sound, ClipSound::None);
      assert_eq!(oldest.state, ClipState::Complete);
      assert_eq!(oldest.started, 1_790_460_775);
      assert_eq!((oldest.frames, oldest.duration_ms), (600, 10_000));
      assert_eq!(oldest.sound, ClipSound::Recorded);
      assert!(oldest.size_bytes >= 1000);
      assert_eq!(oldest.game, None);

      fs::remove_dir_all(&recordings).unwrap();
      fs::remove_dir_all(&logs).unwrap();
   }

   #[test]
   fn a_library_serializes_as_the_interface_reads_it() {
      let library = ClipLibrary {
         folder: PathBuf::from("/Recordings"),
         clips: vec![ClipSummary {
            id: "Recording 2026-09-26 at 17.12.55.prismclip".to_string(),
            started: 1_790_000_000,
            duration_ms: 10_000,
            frames: 600,
            width: 1920,
            height: 1080,
            frame_rate_cap: 60,
            size_bytes: 1_000,
            state: ClipState::Interrupted,
            stop_reason: String::new(),
            sound: ClipSound::Missing,
            sound_problem: String::new(),
            game: Some(ClipGame { place_id: 100, universe_id: Some(900), name: None }),
         }],
         renderer_available: true,
      };

      let json = serde_json::to_value(&library).unwrap();
      let clip = &json["clips"][0];
      let mut fields: Vec<&str> = clip.as_object().unwrap().keys().map(String::as_str).collect();
      fields.sort_unstable();

      assert_eq!(json["folder"], "/Recordings");
      assert_eq!(json["rendererAvailable"], true);
      assert_eq!(
         fields,
         [
            "durationMs",
            "frameRateCap",
            "frames",
            "game",
            "height",
            "id",
            "sizeBytes",
            "sound",
            "soundProblem",
            "started",
            "state",
            "stopReason",
            "width"
         ]
      );
      assert_eq!(clip["state"], "interrupted");
      assert_eq!(clip["sound"], "missing");
      assert_eq!(clip["game"]["placeId"], 100);
      assert_eq!(clip["game"]["universeId"], 900);
      assert!(clip["game"]["name"].is_null());
   }

   #[test]
   fn an_interrupted_clip_counts_its_whole_frames() {
      let recordings = scratch("interrupted");
      let logs = scratch("interrupted-logs");
      let json = COMPLETE
         .replace("\"complete\"", "\"recording\"")
         .replace("\"frames\": 600", "\"frames\": 0")
         .replace("\"durationNs\": 10000000000", "\"durationNs\": 0");
      let clip = write_clip(&recordings, "Recording 2026-09-26 at 17.12.55", &json);
      let mut bytes = frames_bin(&[5_000_000_000, 5_100_000_000, 5_200_000_000, 5_300_000_000]);
      bytes.extend_from_slice(&[0u8; 20]);
      fs::write(clip.join(FRAMES_FILE), bytes).unwrap();
      fs::write(clip.join(AUDIO_INFO_FILE), r#"{"state": "failed"}"#).unwrap();

      let library = list(&recordings, &logs, &recordings.join(RENDERER));
      let summary = &library.clips[0];

      // No marker names it, so it is not being recorded.
      assert_eq!(summary.state, ClipState::Interrupted);
      assert_eq!((summary.frames, summary.duration_ms), (4, 400));
      assert_eq!(summary.sound, ClipSound::Missing);

      fs::remove_dir_all(&recordings).unwrap();
      fs::remove_dir_all(&logs).unwrap();
   }

   const STOPPED_EARLY: &str = r#"{"state": "failed", "problem": "the tap stopped", "frames": 480,
      "anchors": [{"frame": 0, "hostTimeNs": 1}]}"#;

   fn write_cut_off_sound(clip: &Path, frames: usize) {
      let mut writer = crate::caf::CafWriter::create(&clip.join(AUDIO_FILE), 48000.0, 2).unwrap();
      writer.write_interleaved(&vec![0.25; frames * 2]).unwrap();
      // Never finished, so the data size stays unknown, as after a crash.
      drop(writer);
   }

   #[test]
   fn sound_that_stopped_early_is_partial_when_its_file_plays() {
      let recordings = scratch("partial");
      let logs = scratch("partial-logs");
      let clip = write_clip(&recordings, "Recording 2026-09-26 at 17.12.55", COMPLETE);
      write_cut_off_sound(&clip, 480);
      fs::write(clip.join(AUDIO_INFO_FILE), STOPPED_EARLY).unwrap();

      let library = list(&recordings, &logs, &recordings.join(RENDERER));
      let summary = serde_json::to_value(&library.clips[0]).unwrap();

      assert_eq!(summary["sound"], "partial");
      assert_eq!(summary["soundProblem"], "the tap stopped");

      fs::remove_dir_all(&recordings).unwrap();
      fs::remove_dir_all(&logs).unwrap();
   }

   #[test]
   fn sound_that_stopped_early_is_missing_when_nothing_of_it_plays() {
      let recordings = scratch("partial-unplayable");
      let logs = scratch("partial-unplayable-logs");
      let no_file = write_clip(&recordings, "Recording 2026-09-26 at 17.12.51", COMPLETE);
      let no_frames = write_clip(&recordings, "Recording 2026-09-26 at 17.12.52", COMPLETE);
      let not_caf = write_clip(&recordings, "Recording 2026-09-26 at 17.12.53", COMPLETE);
      let no_anchors = write_clip(&recordings, "Recording 2026-09-26 at 17.12.54", COMPLETE);

      write_cut_off_sound(&no_frames, 0);
      fs::write(not_caf.join(AUDIO_FILE), vec![0u8; 4096]).unwrap();
      write_cut_off_sound(&no_anchors, 480);

      for clip in [&no_file, &no_frames, &not_caf] {
         fs::write(clip.join(AUDIO_INFO_FILE), STOPPED_EARLY).unwrap();
      }

      fs::write(
         no_anchors.join(AUDIO_INFO_FILE),
         r#"{"state": "failed", "problem": "the tap stopped", "frames": 480, "anchors": []}"#,
      )
      .unwrap();

      let library = list(&recordings, &logs, &recordings.join(RENDERER));

      for clip in &library.clips {
         let summary = serde_json::to_value(clip).unwrap();

         assert_eq!(summary["sound"], "missing", "{}", clip.id);
      }

      fs::remove_dir_all(&recordings).unwrap();
      fs::remove_dir_all(&logs).unwrap();
   }

   #[test]
   fn finds_and_keeps_the_game_a_clip_was_recorded_in() {
      let recordings = scratch("game");
      let logs = scratch("game-logs");
      let clip = write_clip(&recordings, "Recording 2026-09-26 at 17.12.55", COMPLETE);
      let log = "\
2026-09-26T22:12:50.450Z,1.0,1,6 [FLog::Output] ! Joining game '11111111-1111-4111-8111-111111111111' place 100 at 10.0.0.1
2026-09-26T22:12:50.451Z,1.0,1,6 [FLog::GameJoinLoadTime] Report game_join_loadtime: sid:0, placeid:100, userid:7, universeid:900,
2026-09-26T22:12:50.594Z,1.1,1,7 [FLog::Network] Replicator created: 0x1
2026-09-26T22:20:00.000Z,2.0,1,7 [FLog::Network] Time to disconnect replication data: 0.2
";
      fs::write(logs.join("0.740_Player_a_last.log"), log).unwrap();

      let first = list(&recordings, &logs, &recordings.join(RENDERER));
      let expected = ClipGame {
         place_id: 100,
         universe_id: Some(900),
         name: None,
      };

      assert_eq!(first.clips[0].game, Some(expected.clone()));
      assert_eq!(read_game(&clip), Some(expected.clone()));

      // Kept after Roblox deletes its log.
      fs::remove_file(logs.join("0.740_Player_a_last.log")).unwrap();
      let second = list(&recordings, &logs, &recordings.join(RENDERER));
      assert_eq!(second.clips[0].game, Some(expected));

      fs::remove_dir_all(&recordings).unwrap();
      fs::remove_dir_all(&logs).unwrap();
   }

   #[test]
   fn only_clips_inside_the_recordings_folder_are_taken() {
      let recordings = scratch("paths");
      write_clip(&recordings, "Recording 2026-09-26 at 17.12.55", COMPLETE);

      assert!(clip_path(&recordings, "Recording 2026-09-26 at 17.12.55.prismclip").is_ok());
      assert!(clip_path(&recordings, "Recording 2026-09-26 at 17.12.56.prismclip").is_err());
      assert!(clip_path(&recordings, "../Recording 2026-09-26 at 17.12.55.prismclip").is_err());
      assert!(clip_path(&recordings, "..").is_err());
      assert!(clip_path(&recordings, ".current").is_err());
      assert!(clip_path(&recordings, "Recording 2026-09-26 at 17.12.55").is_err());
      assert!(clip_path(&recordings, "").is_err());

      fs::remove_dir_all(&recordings).unwrap();
   }

   #[test]
   fn posters_are_named_by_what_they_show() {
      let name = poster_name("Recording 2026-09-26 at 17.12.55", 1_790_460_775, 123_456);

      assert_eq!(name, "Recording 2026-09-26 at 17.12.55-1790460775-123456.jpg");
      assert_eq!(poster_stem(&name), Some("Recording 2026-09-26 at 17.12.55"));
      assert_eq!(poster_stem("My-clip-1-2.jpg"), Some("My-clip"));
      assert_eq!(poster_stem("notes.txt"), None);
      assert_eq!(poster_stem("clip-a-2.jpg"), None);
   }

   #[test]
   fn pruning_keeps_only_posters_of_listed_clips() {
      let cache = scratch("posters");
      fs::write(cache.join(poster_name("Kept", 1, 2)), b"jpeg").unwrap();
      fs::write(cache.join(poster_name("Gone", 1, 2)), b"jpeg").unwrap();
      fs::write(cache.join("unrelated.txt"), b"text").unwrap();

      let library = ClipLibrary {
         folder: cache.clone(),
         clips: vec![ClipSummary {
            id: format!("Kept.{CLIP_EXTENSION}"),
            started: 0,
            duration_ms: 0,
            frames: 0,
            width: 0,
            height: 0,
            frame_rate_cap: 0,
            size_bytes: 0,
            state: ClipState::Complete,
            stop_reason: String::new(),
            sound: ClipSound::None,
            sound_problem: String::new(),
            game: None,
         }],
         renderer_available: false,
      };

      prune_posters(&cache, &library);

      assert!(cache.join(poster_name("Kept", 1, 2)).is_file());
      assert!(!cache.join(poster_name("Gone", 1, 2)).exists());
      assert!(cache.join("unrelated.txt").is_file());

      fs::remove_dir_all(&cache).unwrap();
   }

   #[test]
   fn a_clip_without_a_renderer_has_no_poster() {
      let recordings = scratch("no-renderer");
      let cache = scratch("no-renderer-cache");
      write_clip(&recordings, "Recording 2026-09-26 at 17.12.55", COMPLETE);

      let made = poster(
         &recordings,
         "Recording 2026-09-26 at 17.12.55.prismclip",
         &cache,
         &recordings.join(RENDERER),
      );

      assert!(made.unwrap_err().contains("missing"));

      fs::remove_dir_all(&recordings).unwrap();
      fs::remove_dir_all(&cache).unwrap();
   }

   // The rows and columns in a JPEG's frame header.
   fn jpeg_size(bytes: &[u8]) -> Option<(u16, u16)> {
      let mut at = 2;

      while at + 9 < bytes.len() && bytes[at] == 0xFF {
         let marker = bytes[at + 1];
         let length = u16::from_be_bytes([bytes[at + 2], bytes[at + 3]]) as usize;

         if (0xC0..=0xC3).contains(&marker) {
            let rows = u16::from_be_bytes([bytes[at + 5], bytes[at + 6]]);
            let columns = u16::from_be_bytes([bytes[at + 7], bytes[at + 8]]);

            return Some((rows, columns));
         }

         at += 2 + length;
      }

      None
   }

   // Makes a real poster with prismshade-render from a real recording, such as the one
   // the export check keeps with `PS_KEEP_EXPORTS=1 out/development/tests/prismshade_export_check`.
   // In launcher/src-tauri:
   //
   //   PS_TEST_CLIP=<the kept folder>/Recording.prismclip \
   //   PS_TEST_RENDERER=../../out/development/artifacts/prismshade-render \
   //   cargo test -- --ignored a_recording_gets_its_poster
   #[test]
   #[ignore]
   fn a_recording_gets_its_poster_once() {
      let source = PathBuf::from(std::env::var_os("PS_TEST_CLIP").expect("PS_TEST_CLIP names a recording"));
      let renderer =
         PathBuf::from(std::env::var_os("PS_TEST_RENDERER").expect("PS_TEST_RENDERER names prismshade-render"));
      let recordings = scratch("real poster");
      let cache = scratch("real poster cache");
      let id = "Recording 2026-09-26 at 17.12.55.prismclip";
      let clip = recordings.join(id);
      fs::create_dir_all(&clip).unwrap();

      for entry in fs::read_dir(&source).unwrap().flatten() {
         if entry.path().is_file() {
            fs::copy(entry.path(), clip.join(entry.file_name())).unwrap();
         }
      }

      let made = poster(&recordings, id, &cache, &renderer).unwrap();
      let cached = poster(&recordings, id, &cache, &recordings.join("no renderer here")).unwrap();
      let encoded = made.strip_prefix("data:image/jpeg;base64,").expect("a JPEG data URL");
      let jpeg = base64::engine::general_purpose::STANDARD.decode(encoded).unwrap();
      let (rows, columns) = jpeg_size(&jpeg).expect("a JPEG frame header");

      assert_eq!(&jpeg[..3], &[0xFF, 0xD8, 0xFF]);
      assert!(rows > 0 && rows <= 360 && columns > rows, "{columns}x{rows}");
      assert_eq!(made, cached, "the second ask reads the cached poster");
      assert_eq!(fs::read_dir(&cache).unwrap().count(), 1);

      fs::remove_dir_all(&recordings).unwrap();
      fs::remove_dir_all(&cache).unwrap();
   }
}
