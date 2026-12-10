// Game sound for recordings (docs/RECORDING-AND-EDITOR-PLAN.md, T9). While
// Roblox records a clip that asked for sound, the game names the clip folder in
// the recordings folder's ".current" file and posts a notification; the
// launcher then taps RobloxPlayer's sound into the clip's audio.caf and writes
// audio.json beside it: its state for the game's overlay, and anchors that tie
// sample frames to the host clock the video's frames.bin uses.

use std::ffi::{c_char, c_int, CStr};
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant, SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::audio_tap::{process_has_sound, AudioChunk, ProcessTap, TapError, TapFormat};
use crate::caf::CafWriter;
use crate::global_log::GlobalLog;

pub const CURRENT_MARKER: &str = ".current";
pub const AUDIO_FILE: &str = "audio.caf";
pub const AUDIO_INFO_FILE: &str = "audio.json";
const CLIP_INFO_FILE: &str = "clip.json";
// Posted by the game's recorder whenever a clip starts or stops.
const RECORDING_NOTIFICATION: &CStr = c"io.github.prism-shader.prismshade.recording";
// The marker is read again this often in case a notification was missed, and
// a tapped Roblox that quit without saying so is noticed.
const TICK: Duration = Duration::from_secs(1);
const PROGRESS_INTERVAL: Duration = Duration::from_secs(2);
const NOT_PLAYING_YET: &str = "Roblox has not played any sound yet";
const NO_SOUND_PLAYED: &str = "Roblox did not play any sound while recording";
const RESTARTED: &str = "PrismShade's launcher restarted while recording; the sound stops there";
const RESTARTED_UNPLACED: &str = "PrismShade's launcher restarted while recording, before the sound \
   could be placed in time; audio.caf is kept as it was";

struct Capture {
   clip: PathBuf,
   pid: u32,
   tap: ProcessTap,
   sink: Arc<Mutex<Sink>>,
}

static CAPTURE: Mutex<Option<Capture>> = Mutex::new(None);
static STOPPING: AtomicBool = AtomicBool::new(false);

/// Taps Roblox's sound into each clip that asks for it, for as long as the launcher
/// runs. `clips_changed` is called when a clip starts or stops, once its sound is
/// finished.
pub fn watch(recordings: PathBuf, log: PathBuf, clips_changed: impl Fn() + Send + 'static) {
   let spawned = std::thread::Builder::new()
      .name("recording-audio".into())
      .spawn(move || run(&recordings, &log, clips_changed));

   if let Err(error) = spawned {
      eprintln!("PrismShade: game sound for recordings could not start: {error}");
   }
}

/// Finishes the clip's sound as the launcher quits, so audio.caf is closed.
pub fn shutdown() {
   STOPPING.store(true, Ordering::SeqCst);

   if let Some(capture) = capture_slot().take() {
      finish(capture, None);
   }
}

fn capture_slot() -> MutexGuard<'static, Option<Capture>> {
   CAPTURE.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// How starting a tap for a clip went.
enum Began {
   Tapping,
   /// No tap: no sound was asked for, or retrying would not help.
   Settled,
   /// Roblox has not opened its sound yet; tried again each tick.
   NoSoundYet,
   /// clip.json did not read yet; tried again each tick.
   Unread,
}

fn run(recordings: &Path, log: &Path, clips_changed: impl Fn()) {
   let notifications = Notifications::register(RECORDING_NOTIFICATION);
   let mut settled: Option<PathBuf> = None;
   let mut waiting: Option<PathBuf> = None;
   let mut progress_written = Instant::now();
   let mut last_named: Option<PathBuf> = None;

   while !STOPPING.load(Ordering::SeqCst) {
      let named = read_marker(recordings);
      let tapping = capture_slot().as_ref().map(|capture| capture.clip.clone());
      let marker_changed = named != last_named;

      last_named = named.clone();

      // A clip that waited for Roblox's sound and is no longer named ended without any.
      let waiting_ended = waiting
         .as_deref()
         .is_some_and(|clip| named.as_deref() != Some(clip));

      if waiting_ended {
         if let Some(ended) = waiting.take() {
            end_without_sound(&ended, log);
         }
      }

      match step(named.as_deref(), tapping.as_deref(), settled.as_deref()) {
         Step::Idle => {}
         Step::Continue => {
            let mut slot = capture_slot();
            let roblox_quit = slot.as_ref().is_some_and(|capture| !process_running(capture.pid));

            if roblox_quit {
               if let Some(capture) = slot.take() {
                  finish(capture, Some(log));
               }

               settled = named;
            } else if progress_written.elapsed() >= PROGRESS_INTERVAL {
               if let Some(capture) = slot.as_ref() {
                  write_progress(capture);
               }

               progress_written = Instant::now();
            }
         }
         Step::Stop => {
            if let Some(capture) = capture_slot().take() {
               finish(capture, Some(log));
            }
         }
         Step::StopThenStart(clip) | Step::Start(clip) => {
            if let Some(capture) = capture_slot().take() {
               finish(capture, Some(log));
            }

            let announced = waiting.as_deref() == Some(clip.as_path());

            match begin(&clip, log, announced) {
               Began::NoSoundYet => waiting = Some(clip),
               Began::Tapping => waiting = None,
               Began::Settled => {
                  waiting = None;
                  settled = Some(clip);
               }
               Began::Unread => {}
            }
         }
      }

      if marker_changed {
         clips_changed();
      }

      notifications.wait(TICK);
   }
}

/// Starts tapping for `clip`. Starting can wait for minutes while macOS asks
/// whether the launcher may record other apps' sound, so the capture slot is
/// not held meanwhile. `announced` says "waiting" was already written.
fn begin(clip: &Path, log: &Path, announced: bool) -> Began {
   // clip.json is written before the marker names the clip; until it reads, try again.
   let Some(request) = read_clip_request(clip) else {
      return Began::Unread;
   };

   if !request.audio {
      return Began::Settled;
   }

   // A marker left by a Roblox that quit mid-recording names a clip nothing records
   // any more, and its pid may belong to a newer process by now.
   if !recording_process(request.pid, clip) {
      if announced {
         end_without_sound(clip, log);
      } else {
         note(
            log,
            &format!(
               "Game sound: {} is not being recorded by a running Roblox; it is left as it is",
               clip_name(clip)
            ),
         );
      }

      return Began::Settled;
   }

   // An audio.caf already here was tapped by a launcher that has since restarted.
   // A new tap would start the file over, so the clip keeps the sound it has.
   if clip.join(AUDIO_FILE).exists() {
      keep_earlier_sound(clip, log);
      return Began::Settled;
   }

   match process_has_sound(request.pid) {
      Ok(true) => {}
      Ok(false) => {
         if !announced {
            write_info(clip, &state_only("waiting", NOT_PLAYING_YET), log);
         }

         return Began::NoSoundYet;
      }
      Err(error) => return settle_on(clip, log, error),
   }

   write_info(clip, &state_only("starting", ""), log);

   let sink = Arc::new(Mutex::new(Sink::new(clip)));
   let tap_sink = Arc::clone(&sink);
   let started = ProcessTap::start(request.pid, move |chunk: &AudioChunk| {
      if let Ok(mut sink) = tap_sink.lock() {
         sink.deliver(chunk);
      }
   });

   let tap = match started {
      Ok(tap) => tap,
      Err(TapError::NoSoundYet) => {
         write_info(clip, &state_only("waiting", NOT_PLAYING_YET), log);
         return Began::NoSoundYet;
      }
      Err(error) => return settle_on(clip, log, error),
   };

   let format = tap.format();
   let capture = Capture {
      clip: clip.to_path_buf(),
      pid: request.pid,
      tap,
      sink,
   };

   note(
      log,
      &format!(
         "Game sound: tapping RobloxPlayer (pid {}) into {}, {} Hz, {} channels",
         request.pid,
         clip_name(clip),
         format.sample_rate,
         format.channels
      ),
   );
   write_progress(&capture);

   // A quit that came while the tap started finishes it at once.
   if STOPPING.load(Ordering::SeqCst) {
      finish(capture, Some(log));
   } else {
      *capture_slot() = Some(capture);
   }

   Began::Tapping
}

fn settle_on(clip: &Path, log: &Path, error: TapError) -> Began {
   let (state, problem) = match error {
      TapError::Unsupported(problem) => ("unavailable", problem),
      TapError::Failed(problem) => ("failed", problem),
      TapError::NoSoundYet => ("waiting", NOT_PLAYING_YET.to_string()),
   };

   write_info(clip, &state_only(state, &problem), log);
   note(
      log,
      &format!("Game sound {state} for {}: {problem}", clip_name(clip)),
   );
   Began::Settled
}

/// Closes the sound an earlier launcher left in `clip`, as far as it got.
fn keep_earlier_sound(clip: &Path, log: &Path) {
   let earlier = std::fs::read(clip.join(AUDIO_INFO_FILE))
      .ok()
      .and_then(|bytes| serde_json::from_slice(&bytes).ok());
   let closed = close_after_restart(earlier);
   let problem = closed["problem"].as_str().unwrap_or_default().to_string();

   if let Err(error) = write_audio_info(clip, &closed) {
      note(log, &format!("Game sound: {error}"));
   }

   note(
      log,
      &format!("Game sound for {} kept as it was: {problem}", clip_name(clip)),
   );
}

/// audio.json for sound that stopped when the launcher restarted. Its anchors
/// place the samples already in audio.caf, so they are kept; without any, the
/// sound cannot be placed and the clip has none.
pub fn close_after_restart(earlier: Option<serde_json::Value>) -> serde_json::Value {
   let placed = earlier
      .as_ref()
      .and_then(|info| info["anchors"].as_array())
      .is_some_and(|anchors| !anchors.is_empty());

   let (Some(mut info), true) = (earlier, placed) else {
      return serde_json::to_value(state_only("failed", RESTARTED_UNPLACED)).unwrap_or_default();
   };

   if matches!(info["state"].as_str(), Some("failed" | "unavailable")) {
      return info;
   }

   let caution = info["problem"].as_str().unwrap_or_default();
   let problem = if caution.is_empty() {
      RESTARTED.to_string()
   } else {
      format!("{RESTARTED}; {caution}")
   };

   info["state"] = "complete".into();
   info["problem"] = problem.into();
   info
}

/// Ends a clip that waited for sound Roblox never played.
fn end_without_sound(clip: &Path, log: &Path) {
   write_info(clip, &state_only("failed", NO_SOUND_PLAYED), log);
   note(
      log,
      &format!("Game sound failed for {}: {NO_SOUND_PLAYED}", clip_name(clip)),
   );
}

fn write_progress(capture: &Capture) {
   let progress = capture.sink.lock().map(|sink| sink.progress());

   if let Ok(info) = progress {
      let _ = write_audio_info(&capture.clip, &info);
   }
}

fn finish(capture: Capture, log: Option<&Path>) {
   let Capture { clip, tap, sink, .. } = capture;

   // Stops the sound and waits for the buffer in hand, so none arrives after.
   drop(tap);

   let finished = {
      let mut shared = sink.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
      std::mem::replace(&mut *shared, Sink::new(&clip))
   };
   let info = finished.finish();
   let written = write_audio_info(&clip, &info);

   if let Some(log) = log {
      let problem = if info.problem.is_empty() {
         String::new()
      } else {
         format!(", {}", info.problem)
      };
      note(
         log,
         &format!(
            "Game sound {} for {}: {} frames, peak {:.3}{problem}",
            info.state,
            clip_name(&clip),
            info.frames,
            info.peak
         ),
      );

      if let Err(error) = written {
         note(log, &format!("Game sound: {error}"));
      }
   }
}

fn write_info(clip: &Path, info: &AudioInfo, log: &Path) {
   if let Err(error) = write_audio_info(clip, info) {
      note(log, &format!("Game sound: {error}"));
   }
}

fn state_only(state: &'static str, problem: &str) -> AudioInfo {
   AudioInfo {
      state,
      problem: problem.to_string(),
      file: AUDIO_FILE,
      sample_rate: 0.0,
      channels: 0,
      sample_format: SAMPLE_FORMAT,
      frames: 0,
      peak: 0.0,
      anchors: Vec::new(),
   }
}

fn note(log: &Path, text: &str) {
   if let Ok(mut log) = GlobalLog::open(log) {
      log.text(text);
   }
}

fn clip_name(clip: &Path) -> String {
   clip.file_stem().map_or_else(
      || clip.display().to_string(),
      |name| name.to_string_lossy().into_owned(),
   )
}

fn process_running(pid: u32) -> bool {
   // SAFETY: signal 0 only asks whether the process exists.
   let alive = unsafe { libc::kill(pid as libc::pid_t, 0) } == 0;

   alive || std::io::Error::last_os_error().raw_os_error() == Some(libc::EPERM)
}

/// Whether `pid` runs and started before `clip` was made, so it can be the
/// Roblox recording it rather than a newer process given the same pid.
pub fn recording_process(pid: u32, clip: &Path) -> bool {
   let made = std::fs::metadata(clip).and_then(|metadata| metadata.created());

   match (process_start(pid), made) {
      (Some(started), Ok(made)) => started <= made,
      _ => false,
   }
}

fn process_start(pid: u32) -> Option<SystemTime> {
   let pid = c_int::try_from(pid).ok()?;
   // SAFETY: proc_bsdinfo is plain data, for which zeroes are valid.
   let mut info: libc::proc_bsdinfo = unsafe { std::mem::zeroed() };
   let size = std::mem::size_of::<libc::proc_bsdinfo>() as c_int;
   // SAFETY: the buffer is a proc_bsdinfo of the size given.
   let written = unsafe {
      libc::proc_pidinfo(
         pid,
         libc::PROC_PIDTBSDINFO,
         0,
         (&mut info as *mut libc::proc_bsdinfo).cast(),
         size,
      )
   };

   if written != size {
      return None;
   }

   let since_epoch = Duration::from_secs(info.pbi_start_tvsec) + Duration::from_micros(info.pbi_start_tvusec);

   Some(UNIX_EPOCH + since_epoch)
}

extern "C" {
   fn notify_register_file_descriptor(
      name: *const c_char,
      notify_fd: *mut c_int,
      flags: c_int,
      out_token: *mut c_int,
   ) -> u32;
}

/// The recorder's notification as a file descriptor that turns readable on each post.
struct Notifications {
   fd: Option<c_int>,
}

impl Notifications {
   fn register(name: &CStr) -> Notifications {
      let mut fd: c_int = -1;
      let mut token: c_int = 0;
      // SAFETY: the name is a C string and both out pointers are valid.
      let status = unsafe { notify_register_file_descriptor(name.as_ptr(), &mut fd, 0, &mut token) };

      Notifications {
         fd: (status == 0 && fd >= 0).then_some(fd),
      }
   }

   /// Returns at the next post or after `timeout`.
   fn wait(&self, timeout: Duration) {
      let Some(fd) = self.fd else {
         std::thread::sleep(timeout);
         return;
      };
      let mut poll = libc::pollfd {
         fd,
         events: libc::POLLIN,
         revents: 0,
      };
      // SAFETY: one valid pollfd.
      let ready = unsafe { libc::poll(&mut poll, 1, timeout.as_millis() as c_int) };

      if ready > 0 {
         let mut tokens = [0u8; 64];
         // SAFETY: poll said the descriptor is readable, so this does not block.
         unsafe { libc::read(fd, tokens.as_mut_ptr().cast(), tokens.len()) };
      }
   }
}

/// What the watcher does next, from the clip the game names, the clip being
/// tapped, and a clip already settled without a tap: no sound asked for, or a
/// failure that retrying would not fix.
#[derive(Debug, PartialEq)]
pub enum Step {
   Idle,
   Start(PathBuf),
   Continue,
   Stop,
   StopThenStart(PathBuf),
}

pub fn step(named: Option<&Path>, tapping: Option<&Path>, settled: Option<&Path>) -> Step {
   match (named, tapping) {
      (None, Some(_)) => Step::Stop,
      (None, None) => Step::Idle,
      (Some(clip), Some(tapped)) if clip == tapped => Step::Continue,
      (Some(clip), Some(_)) => Step::StopThenStart(clip.to_path_buf()),
      (Some(clip), None) if settled == Some(clip) => Step::Idle,
      (Some(clip), None) => Step::Start(clip.to_path_buf()),
   }
}

pub fn read_marker(recordings: &Path) -> Option<PathBuf> {
   let text = std::fs::read_to_string(recordings.join(CURRENT_MARKER)).ok()?;
   let named = text.trim();

   (!named.is_empty()).then(|| PathBuf::from(named))
}

#[derive(Debug, Default, Deserialize, PartialEq)]
#[serde(default)]
pub struct ClipRequest {
   pub audio: bool,
   pub pid: u32,
}

pub fn read_clip_request(clip: &Path) -> Option<ClipRequest> {
   let text = std::fs::read_to_string(clip.join(CLIP_INFO_FILE)).ok()?;

   serde_json::from_str(&text).ok()
}

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Anchor {
   pub frame: u64,
   pub host_time_ns: u64,
}

/// Ties sample frames to host time: at the first buffer, once a second of
/// sound, and wherever the device's sample time does not follow on, as after
/// a skipped cycle.
pub struct AnchorLog {
   pub anchors: Vec<Anchor>,
   frames: u64,
   spacing: u64,
   next_anchor_frame: u64,
   next_sample_time: Option<f64>,
}

impl AnchorLog {
   pub fn new(sample_rate: f64) -> AnchorLog {
      AnchorLog {
         anchors: Vec::new(),
         frames: 0,
         spacing: sample_rate.max(1.0) as u64,
         next_anchor_frame: 0,
         next_sample_time: None,
      }
   }

   pub fn note(&mut self, sample_time: f64, host_time_ns: u64, frames: u64) {
      let follows_on = self
         .next_sample_time
         .is_some_and(|expected| (sample_time - expected).abs() < 0.5);
      let second_passed = self.frames >= self.next_anchor_frame;

      if !follows_on || second_passed {
         self.anchors.push(Anchor {
            frame: self.frames,
            host_time_ns,
         });
         self.next_anchor_frame = self.frames + self.spacing;
      }

      self.frames += frames;
      self.next_sample_time = Some(sample_time + frames as f64);
   }
}

pub fn host_ticks_to_ns(ticks: u64, numer: u32, denom: u32) -> u64 {
   (u128::from(ticks) * u128::from(numer) / u128::from(denom.max(1))) as u64
}

#[derive(Debug, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct AudioInfo {
   pub state: &'static str,
   #[serde(skip_serializing_if = "String::is_empty")]
   pub problem: String,
   pub file: &'static str,
   pub sample_rate: f64,
   pub channels: u32,
   pub sample_format: &'static str,
   pub frames: u64,
   pub peak: f32,
   pub anchors: Vec<Anchor>,
}

const SAMPLE_FORMAT: &str = "float32";
const NOTHING_ARRIVED: &str = "no sound arrived from Roblox";
const ALL_SILENT: &str = "every sample was silent; if Roblox was playing sound, macOS may not allow \
   PrismShade to record it";
// A tap macOS has not allowed can deliver silence rather than fail, so a long
// stretch of nothing but zeros is worth a word while recording.
const SILENCE_NOTICE: Duration = Duration::from_secs(5);
const SILENT_SO_FAR: &str = "nothing heard so far; if Roblox is playing sound, macOS may not allow \
   PrismShade to record it";

/// Where a tap's sound goes: audio.caf, created at the first buffer in its
/// format, the anchors, and the loudest sample.
pub struct Sink {
   clip: PathBuf,
   writer: Option<CafWriter>,
   format: Option<TapFormat>,
   anchors: Option<AnchorLog>,
   peak: f32,
   problem: String,
}

impl Sink {
   pub fn new(clip: &Path) -> Sink {
      Sink {
         clip: clip.to_path_buf(),
         writer: None,
         format: None,
         anchors: None,
         peak: 0.0,
         problem: String::new(),
      }
   }

   pub fn deliver(&mut self, chunk: &AudioChunk) {
      if !self.problem.is_empty() {
         return;
      }

      if self.writer.is_none() {
         let path = self.clip.join(AUDIO_FILE);

         match CafWriter::create(&path, chunk.format.sample_rate, chunk.format.channels) {
            Ok(writer) => self.writer = Some(writer),
            Err(error) => {
               self.problem = format!("{} could not be written: {error}", path.display());
               return;
            }
         }

         self.format = Some(chunk.format);
         self.anchors = Some(AnchorLog::new(chunk.format.sample_rate));
      }

      if let Some(Err(error)) = self
         .writer
         .as_mut()
         .map(|writer| writer.write_interleaved(chunk.samples))
      {
         self.problem = format!("{AUDIO_FILE} could not be written: {error}");
         return;
      }

      if let Some(anchors) = self.anchors.as_mut() {
         anchors.note(chunk.sample_time, chunk.host_time_ns, chunk.frames);
      }

      self.peak = chunk
         .samples
         .iter()
         .fold(self.peak, |peak, sample| peak.max(sample.abs()));
   }

   /// audio.json while the sound is still arriving.
   pub fn progress(&self) -> AudioInfo {
      let frames = self.writer.as_ref().map_or(0, CafWriter::frames);

      if !self.problem.is_empty() {
         return self.info("failed", self.problem.clone(), frames);
      }

      let sample_rate = self.format.map_or(0.0, |format| format.sample_rate);
      let silence_frames = sample_rate * SILENCE_NOTICE.as_secs_f64();
      let silent_so_far = frames > 0 && self.peak == 0.0 && frames as f64 >= silence_frames;
      let caution = if silent_so_far { SILENT_SO_FAR } else { "" };

      self.info("recording", caution.to_string(), frames)
   }

   /// Closes audio.caf and says how the sound ended.
   pub fn finish(mut self) -> AudioInfo {
      let finished = self.writer.take().map(CafWriter::finish);

      match finished {
         None if self.problem.is_empty() => self.info("failed", NOTHING_ARRIVED.into(), 0),
         None => self.info("failed", self.problem.clone(), 0),
         Some(Err(error)) => self.info(
            "failed",
            format!("{AUDIO_FILE} could not be finished: {error}"),
            0,
         ),
         Some(Ok(frames)) if !self.problem.is_empty() => self.info("failed", self.problem.clone(), frames),
         Some(Ok(frames)) if self.peak == 0.0 => self.info("complete", ALL_SILENT.into(), frames),
         Some(Ok(frames)) => self.info("complete", String::new(), frames),
      }
   }

   fn info(&self, state: &'static str, problem: String, frames: u64) -> AudioInfo {
      let format = self.format.unwrap_or(TapFormat {
         sample_rate: 0.0,
         channels: 0,
      });

      AudioInfo {
         state,
         problem,
         file: AUDIO_FILE,
         sample_rate: format.sample_rate,
         channels: format.channels,
         sample_format: SAMPLE_FORMAT,
         frames,
         peak: self.peak,
         anchors: self
            .anchors
            .as_ref()
            .map(|log| log.anchors.clone())
            .unwrap_or_default(),
      }
   }
}

/// Replaces audio.json through a renamed sibling, so the game never reads half of it.
pub fn write_audio_info(clip: &Path, info: &impl Serialize) -> Result<(), String> {
   let target = clip.join(AUDIO_INFO_FILE);
   let partial = clip.join(format!("{AUDIO_INFO_FILE}.partial"));
   let text = serde_json::to_string_pretty(info).map_err(|error| error.to_string())?;

   std::fs::write(&partial, text + "\n")
      .and_then(|_| std::fs::rename(&partial, &target))
      .map_err(|error| format!("{} could not be written: {error}", target.display()))
}

#[cfg(test)]
mod tests {
   use super::*;

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!(
         "prismshade-recording-audio-{}-{name}",
         std::process::id()
      ));
      let _ = std::fs::remove_dir_all(&folder);
      std::fs::create_dir_all(&folder).unwrap();
      folder
   }

   #[test]
   fn a_named_clip_starts_a_tap_once() {
      let clip = Path::new("/Recordings/A.prismclip");

      assert_eq!(step(Some(clip), None, None), Step::Start(clip.to_path_buf()));
      assert_eq!(step(Some(clip), Some(clip), None), Step::Continue);
      assert_eq!(
         step(Some(clip), None, Some(clip)),
         Step::Idle,
         "settled clips are not retried"
      );
   }

   #[test]
   fn the_tap_stops_when_the_clip_is_no_longer_named() {
      let clip = Path::new("/Recordings/A.prismclip");
      let next = Path::new("/Recordings/B.prismclip");

      assert_eq!(step(None, Some(clip), None), Step::Stop);
      assert_eq!(step(None, None, Some(clip)), Step::Idle);
      assert_eq!(
         step(Some(next), Some(clip), None),
         Step::StopThenStart(next.to_path_buf())
      );
   }

   #[test]
   fn the_marker_names_the_clip_folder() {
      let recordings = scratch("marker");

      assert_eq!(read_marker(&recordings), None);

      std::fs::write(recordings.join(CURRENT_MARKER), "/Recordings/A.prismclip\n").unwrap();
      assert_eq!(
         read_marker(&recordings),
         Some(PathBuf::from("/Recordings/A.prismclip"))
      );

      std::fs::write(recordings.join(CURRENT_MARKER), "\n").unwrap();
      assert_eq!(read_marker(&recordings), None, "an empty marker names nothing");
   }

   #[test]
   fn the_clip_says_whether_sound_was_asked_for_and_which_process_made_it() {
      let clip = scratch("clip");

      assert_eq!(read_clip_request(&clip), None);

      std::fs::write(
         clip.join(CLIP_INFO_FILE),
         r#"{"format": "prismshade-clip", "audio": true, "pid": 4242}"#,
      )
      .unwrap();
      assert_eq!(
         read_clip_request(&clip),
         Some(ClipRequest {
            audio: true,
            pid: 4242
         })
      );

      std::fs::write(clip.join(CLIP_INFO_FILE), "{\"audio\": tr").unwrap();
      assert_eq!(
         read_clip_request(&clip),
         None,
         "a half-written clip.json is not read"
      );
   }

   #[test]
   fn anchors_mark_the_start_each_second_and_every_gap() {
      let mut log = AnchorLog::new(48000.0);

      // Buffer 94 is the first to start a second or more after the first one.
      for buffer in 0..95u64 {
         log.note(1000.0 + (buffer * 512) as f64, 5_000_000 + buffer * 10_666, 512);
      }

      assert_eq!(
         log.anchors,
         vec![
            Anchor {
               frame: 0,
               host_time_ns: 5_000_000
            },
            Anchor {
               frame: 94 * 512,
               host_time_ns: 5_000_000 + 94 * 10_666
            },
         ]
      );

      // Two cycles skipped: the sample time jumps by more than the last buffer.
      log.note(1000.0 + (97 * 512) as f64, 6_500_000, 512);
      assert_eq!(
         log.anchors.last(),
         Some(&Anchor {
            frame: 95 * 512,
            host_time_ns: 6_500_000
         })
      );
   }

   #[test]
   fn host_ticks_become_nanoseconds_as_the_recorder_converts_them() {
      assert_eq!(host_ticks_to_ns(24_000_000, 125, 3), 1_000_000_000);
      assert_eq!(host_ticks_to_ns(7, 1, 1), 7);
      assert_eq!(
         host_ticks_to_ns(u64::MAX / 2, 125, 3),
         (u128::from(u64::MAX / 2) * 125 / 3) as u64
      );
   }

   fn chunk<'a>(samples: &'a [f32], sample_time: f64, host_time_ns: u64) -> AudioChunk<'a> {
      AudioChunk {
         format: TapFormat {
            sample_rate: 48000.0,
            channels: 2,
         },
         samples,
         frames: samples.len() as u64 / 2,
         sample_time,
         host_time_ns,
      }
   }

   #[test]
   fn the_sink_writes_the_sound_and_says_it_is_complete() {
      let clip = scratch("sink");
      let mut sink = Sink::new(&clip);

      sink.deliver(&chunk(&[0.25, -0.5, 0.125, 0.0], 100.0, 7_000));
      sink.deliver(&chunk(&[0.75, -0.25], 102.0, 7_042));

      let progress = sink.progress();
      assert_eq!((progress.state, progress.frames), ("recording", 3));

      let info = sink.finish();
      let bytes = std::fs::read(clip.join(AUDIO_FILE)).unwrap();

      assert_eq!(info.state, "complete");
      assert_eq!(info.problem, "");
      assert_eq!((info.sample_rate, info.channels, info.frames), (48000.0, 2, 3));
      assert_eq!(info.peak, 0.75);
      assert_eq!(
         info.anchors,
         vec![Anchor {
            frame: 0,
            host_time_ns: 7_000
         }]
      );
      assert_eq!(bytes.len(), 68 + 3 * 2 * 4);
   }

   #[test]
   fn a_tap_that_heard_nothing_says_so() {
      let clip = scratch("nothing");
      let info = Sink::new(&clip).finish();

      assert_eq!(info.state, "failed");
      assert_eq!(info.problem, NOTHING_ARRIVED);
      assert!(!clip.join(AUDIO_FILE).exists());
   }

   // A thousand frames a second keeps the file small; the silence notice counts seconds.
   fn mono_at_1000_hz(samples: &[f32], second: u64) -> AudioChunk<'_> {
      AudioChunk {
         format: TapFormat {
            sample_rate: 1000.0,
            channels: 1,
         },
         samples,
         frames: samples.len() as u64,
         sample_time: (second * 1000) as f64,
         host_time_ns: second,
      }
   }

   #[test]
   fn a_tap_that_hears_only_silence_says_so_while_recording() {
      let clip = scratch("quiet");
      let mut sink = Sink::new(&clip);
      let second = vec![0.0f32; 1000];

      for index in 0..4u64 {
         sink.deliver(&mono_at_1000_hz(&second, index));
      }

      assert_eq!(
         sink.progress().problem,
         "",
         "a few quiet seconds are not worth a word"
      );

      sink.deliver(&mono_at_1000_hz(&second, 4));
      let quiet = sink.progress();

      assert_eq!(
         (quiet.state, quiet.problem.as_str()),
         ("recording", SILENT_SO_FAR)
      );

      sink.deliver(&mono_at_1000_hz(&[0.25], 5));
      assert_eq!(sink.progress().problem, "", "one sound is enough");
   }

   #[test]
   fn silence_is_kept_and_noted() {
      let clip = scratch("silent");
      let mut sink = Sink::new(&clip);

      sink.deliver(&chunk(&[0.0, 0.0, 0.0, 0.0], 0.0, 1));
      let info = sink.finish();

      assert_eq!(info.state, "complete");
      assert_eq!(info.problem, ALL_SILENT);
      assert_eq!(info.frames, 2);
   }

   extern "C" {
      fn notify_post(name: *const c_char) -> u32;
   }

   fn audio_state(clip: &Path) -> Option<(String, String)> {
      let text = std::fs::read_to_string(clip.join(AUDIO_INFO_FILE)).ok()?;
      let json: serde_json::Value = serde_json::from_str(&text).ok()?;

      Some((
         json["state"].as_str()?.to_string(),
         json["problem"].as_str().unwrap_or("").to_string(),
      ))
   }

   fn wait_for<T>(mut probe: impl FnMut() -> Option<T>) -> Option<T> {
      let deadline = Instant::now() + Duration::from_secs(4);

      while Instant::now() < deadline {
         if let Some(found) = probe() {
            return Some(found);
         }

         std::thread::sleep(Duration::from_millis(50));
      }

      None
   }

   fn post_recording_notification() {
      // SAFETY: the name is a C string.
      unsafe { notify_post(RECORDING_NOTIFICATION.as_ptr()) };
   }

   fn name_clip(recordings: &Path, clip: &Path) {
      std::fs::write(recordings.join(CURRENT_MARKER), format!("{}\n", clip.display())).unwrap();
      post_recording_notification();
   }

   fn ask_for_sound(clip: &Path, pid: u32) {
      std::fs::create_dir_all(clip).unwrap();
      std::fs::write(
         clip.join(CLIP_INFO_FILE),
         format!(r#"{{"audio": true, "pid": {pid}}}"#),
      )
      .unwrap();
   }

   fn state_is<'a>(clip: &'a Path, state: &str, problem: &str) -> impl FnMut() -> Option<()> + 'a {
      let wanted = Some((state.to_string(), problem.to_string()));

      move || (audio_state(clip) == wanted).then_some(())
   }

   fn sleeper() -> std::process::Child {
      std::process::Command::new("/bin/sleep")
         .arg("20")
         .spawn()
         .unwrap()
   }

   #[test]
   fn only_a_process_older_than_the_clip_can_be_recording_it() {
      let clip = scratch("process").join("A.prismclip");
      let mut older = sleeper();

      std::fs::create_dir_all(&clip).unwrap();

      let mut newer = sleeper();
      let mut ended = std::process::Command::new("/usr/bin/true").spawn().unwrap();
      let _ = ended.wait();

      let older_records = recording_process(older.id(), &clip);
      let newer_records = recording_process(newer.id(), &clip);
      let ended_records = recording_process(ended.id(), &clip);

      for process in [&mut older, &mut newer] {
         let _ = process.kill();
         let _ = process.wait();
      }

      assert!(older_records, "the process that made the clip records it");
      assert!(
         !newer_records,
         "a process started after the clip, as with a reused pid, does not"
      );
      assert!(!ended_records, "an ended process records nothing");
      assert!(
         !recording_process(older.id(), &clip.join("Missing")),
         "nor does anything for a missing clip"
      );
   }

   // One watcher follows a recording's life, woken by the recorder's
   // notification each time. The processes named have no sound to tap, so no
   // tap is made and macOS is never asked for permission.
   #[test]
   fn the_watcher_answers_the_recorders_notification() {
      let changes = Arc::new(std::sync::atomic::AtomicUsize::new(0));
      let counted = Arc::clone(&changes);
      let recordings = scratch("watcher");
      let log = recordings.join("global.log");
      let quiet_clip = recordings.join("Quiet.prismclip");
      let silent_clip = recordings.join("Silent.prismclip");
      let stale_clip = recordings.join("Stale.prismclip");
      let mut silent = sleeper();

      std::fs::create_dir_all(&quiet_clip).unwrap();
      std::fs::write(quiet_clip.join(CLIP_INFO_FILE), r#"{"audio": false, "pid": 1}"#).unwrap();
      ask_for_sound(&silent_clip, silent.id());

      std::fs::write(
         recordings.join(CURRENT_MARKER),
         format!("{}\n", quiet_clip.display()),
      )
      .unwrap();
      watch(recordings.clone(), log.clone(), move || {
         counted.fetch_add(1, Ordering::SeqCst);
      });
      std::thread::sleep(Duration::from_millis(300));

      let posted = Instant::now();
      name_clip(&recordings, &silent_clip);
      let waiting = wait_for(state_is(&silent_clip, "waiting", NOT_PLAYING_YET));
      let answered_in = posted.elapsed();

      std::fs::remove_file(recordings.join(CURRENT_MARKER)).unwrap();
      post_recording_notification();
      let ended_silent = wait_for(state_is(&silent_clip, "failed", NO_SOUND_PLAYED));

      // Named by a marker that a Roblox which quit mid-recording left behind, with
      // its pid taken by a newer process since: the clip's finished sound stays.
      std::fs::create_dir_all(&stale_clip).unwrap();
      let finished = AudioInfo {
         frames: 48000,
         ..state_only("complete", "")
      };
      write_audio_info(&stale_clip, &finished).unwrap();
      let mut newer = sleeper();
      ask_for_sound(&stale_clip, newer.id());
      name_clip(&recordings, &stale_clip);
      let passed_over = wait_for(|| {
         let text = std::fs::read_to_string(&log).ok()?;

         text.contains("Stale is not being recorded").then_some(())
      });

      // Tapped by a launcher that has since restarted, while its Roblox still
      // records: the sound in audio.caf and the anchors placing it stay.
      let resumed_clip = recordings.join("Resumed.prismclip");
      let mut resumed = sleeper();
      ask_for_sound(&resumed_clip, resumed.id());
      let mut earlier_sound = CafWriter::create(&resumed_clip.join(AUDIO_FILE), 48000.0, 1).unwrap();
      earlier_sound.write_interleaved(&[0.5, 0.25]).unwrap();
      drop(earlier_sound);
      let earlier_bytes = std::fs::read(resumed_clip.join(AUDIO_FILE)).unwrap();
      let tapped = AudioInfo {
         frames: 2,
         anchors: vec![Anchor {
            frame: 0,
            host_time_ns: 9_000,
         }],
         ..state_only("recording", "")
      };
      write_audio_info(&resumed_clip, &tapped).unwrap();
      name_clip(&recordings, &resumed_clip);
      let kept = wait_for(state_is(&resumed_clip, "complete", RESTARTED));
      let kept_info: serde_json::Value =
         serde_json::from_slice(&std::fs::read(resumed_clip.join(AUDIO_INFO_FILE)).unwrap()).unwrap();

      for process in [&mut silent, &mut newer, &mut resumed] {
         let _ = process.kill();
         let _ = process.wait();
      }

      assert!(
         waiting.is_some(),
         "a clip whose Roblox has no sound yet waits for it"
      );
      assert!(
         answered_in < TICK,
         "the notification woke the watcher before its next tick"
      );
      assert!(
         ended_silent.is_some(),
         "a clip that ends while waiting says it has no sound"
      );
      assert!(
         passed_over.is_some(),
         "the launch log says why a stale clip gets no sound"
      );
      assert!(
         kept.is_some(),
         "a clip tapped before the launcher restarted keeps its sound and says it stops there"
      );
      assert_eq!(
         std::fs::read(resumed_clip.join(AUDIO_FILE)).unwrap(),
         earlier_bytes
      );
      assert_eq!(
         (
            kept_info["frames"].as_u64(),
            kept_info["anchors"][0]["hostTimeNs"].as_u64()
         ),
         (Some(2), Some(9_000))
      );
      assert!(
         changes.load(Ordering::SeqCst) >= 4,
         "each clip named and the marker's removal were reported as changes"
      );
      assert_eq!(
         audio_state(&stale_clip),
         Some(("complete".to_string(), String::new()))
      );
      assert_eq!(
         audio_state(&quiet_clip),
         None,
         "a clip without sound gets no audio.json"
      );
   }

   #[test]
   fn sound_cut_off_by_a_restart_keeps_what_places_it() {
      let recording = serde_json::json!({
         "state": "recording", "problem": SILENT_SO_FAR, "frames": 96000,
         "anchors": [{"frame": 0, "hostTimeNs": 12}],
      });
      let closed = close_after_restart(Some(recording));

      assert_eq!(closed["state"], "complete");
      assert_eq!(closed["problem"], format!("{RESTARTED}; {SILENT_SO_FAR}"));
      assert_eq!(
         (
            closed["frames"].as_u64(),
            closed["anchors"][0]["hostTimeNs"].as_u64()
         ),
         (Some(96000), Some(12))
      );

      let finished =
         serde_json::json!({"state": "complete", "frames": 4, "anchors": [{"frame": 0, "hostTimeNs": 1}]});
      assert_eq!(close_after_restart(Some(finished))["problem"], RESTARTED);

      let failed = serde_json::json!({"state": "failed", "problem": "the tap stopped", "anchors": [{"frame": 0, "hostTimeNs": 1}]});
      assert_eq!(
         close_after_restart(Some(failed.clone())),
         failed,
         "a failure already says why"
      );

      for unplaced in [
         None,
         Some(serde_json::json!({"state": "starting", "anchors": []})),
      ] {
         let closed = close_after_restart(unplaced);

         assert_eq!(
            (closed["state"].as_str(), closed["problem"].as_str()),
            (Some("failed"), Some(RESTARTED_UNPLACED))
         );
      }
   }

   #[test]
   fn audio_json_carries_the_state_the_game_reads() {
      let clip = scratch("info");
      let info = AudioInfo {
         state: "failed",
         problem: "the tap stopped".into(),
         file: AUDIO_FILE,
         sample_rate: 48000.0,
         channels: 2,
         sample_format: "float32",
         frames: 96000,
         peak: 0.5,
         anchors: vec![Anchor {
            frame: 0,
            host_time_ns: 12,
         }],
      };

      write_audio_info(&clip, &info).unwrap();

      let text = std::fs::read_to_string(clip.join(AUDIO_INFO_FILE)).unwrap();
      let json: serde_json::Value = serde_json::from_str(&text).unwrap();

      assert_eq!(json["state"], "failed");
      assert_eq!(json["problem"], "the tap stopped");
      assert_eq!(json["file"], "audio.caf");
      assert_eq!(json["sampleRate"], 48000.0);
      assert_eq!(json["anchors"][0]["hostTimeNs"], 12);
      assert!(!clip.join(format!("{AUDIO_INFO_FILE}.partial")).exists());
   }
}
