//! Exports from the clip editor (docs/RECORDING-AND-EDITOR-PLAN.md, T15):
//! `prismshade-render export` run for the open clip through its look, one
//! export at a time, reporting its progress as it goes. An export carries on
//! when the editor closes, and the editor asks how it is doing when it opens.

use std::fs;
use std::io::{BufRead, BufReader, Read};
use std::os::unix::process::ExitStatusExt;
use std::path::{Path, PathBuf};
use std::process::{Command, ExitStatus, Stdio};
use std::sync::{Arc, Mutex, MutexGuard};
use std::thread;
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};

/// Sent to the window with each `ExportUpdate`.
pub const EXPORT_EVENT: &str = "clip-export";
const VIDEO_EXTENSION: &str = "mp4";
const CANCELLED: i32 = 130;
const LONGEST_TITLE: usize = 80;
const SHUTDOWN_WAIT: Duration = Duration::from_secs(3);

#[derive(Clone, Copy, Debug, PartialEq, Deserialize)]
#[serde(rename_all = "lowercase")]
pub enum Codec {
   H264,
   Hevc,
}

impl Codec {
   fn argument(self) -> &'static str {
      match self {
         Codec::H264 => "h264",
         Codec::Hevc => "hevc",
      }
   }
}

/// What the editor asks for. The clip and its look are the preview's.
#[derive(Clone, Debug, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportChoice {
   /// The clip's name in the editor, which names the video.
   pub title: String,
   /// The first and last recorded frames kept, both included.
   pub first: u32,
   pub last: u32,
   /// Rows, when fewer than the recording's.
   pub height: Option<u32>,
   /// Frames a second, when not the recording's cap.
   pub fps: Option<u32>,
   pub codec: Codec,
   pub sound: bool,
}

/// How an export is going.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "phase", rename_all = "camelCase")]
pub enum ExportProgress {
   /// The look's effects compile and warm up; nothing is written yet.
   Preparing,
   Writing { written: u64, frames: u64 },
   /// `notes` are what the renderer warned of, such as effects left out.
   Done { seconds: f64, notes: Vec<String> },
   Failed { reason: String },
   Cancelled,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ExportUpdate {
   pub id: u64,
   /// The recording's folder name, as the Clips page names clips.
   pub clip: String,
   pub video: PathBuf,
   pub progress: ExportProgress,
}

/// Held by the app.
#[derive(Default)]
pub struct ClipExports(Arc<Mutex<Exports>>);

#[derive(Default)]
struct Exports {
   next_id: u64,
   /// The export running now, until its output closes.
   pid: Option<u32>,
   /// The newest export's last update, kept after it ends.
   latest: Option<ExportUpdate>,
}

impl ClipExports {
   /// Starts exporting `clip` through `look`, or as recorded without one, into
   /// `exports`. Updates go to `report` from another thread until it ends.
   pub fn start(
      &self,
      renderer: &Path,
      clip: &Path,
      look: Option<&Path>,
      exports: &Path,
      choice: &ExportChoice,
      report: impl Fn(&ExportUpdate) + Send + 'static,
   ) -> Result<ExportUpdate, String> {
      let mut state = lock(&self.0);

      if state.pid.is_some() {
         return Err("An export is already running; it can be cancelled from its clip's Export panel.".to_string());
      }

      if !renderer.is_file() {
         return Err("PrismShade's clip renderer is missing from this build".to_string());
      }

      fs::create_dir_all(exports).map_err(|error| format!("{}: {error}", exports.display()))?;

      let video = video_path(exports, &choice.title, clip);
      let mut child = Command::new(renderer)
         .args(export_arguments(clip, look, &video, choice))
         .stdin(Stdio::null())
         .stdout(Stdio::piped())
         .stderr(Stdio::piped())
         .spawn()
         .map_err(|error| format!("the clip renderer could not start: {error}"))?;
      let output = child.stdout.take().ok_or("the clip renderer has no output")?;
      let mut errors = child.stderr.take().ok_or("the clip renderer has no error output")?;

      state.next_id += 1;

      let started = ExportUpdate {
         id: state.next_id,
         clip: file_name(clip),
         video,
         progress: ExportProgress::Preparing,
      };
      state.pid = Some(child.id());
      state.latest = Some(started.clone());
      drop(state);
      report(&started);

      let shared = Arc::clone(&self.0);
      let mut update = started.clone();

      thread::spawn(move || {
         let reason = thread::spawn(move || {
            let mut text = String::new();
            let _ = errors.read_to_string(&mut text);
            text
         });
         let mut notes = Vec::new();
         let mut seconds = 0.0;

         for line in BufReader::new(output).lines().map_while(Result::ok) {
            if let Some((written, frames)) = progress_line(&line) {
               update.progress = ExportProgress::Writing { written, frames };
               lock(&shared).latest = Some(update.clone());
               report(&update);
            } else if let Some(note) = note_line(&line) {
               notes.push(note);
            } else if let Some(taken) = seconds_line(&line) {
               seconds = taken;
            }
         }

         // The output can close before the renderer exits. Until it is reaped its
         // process ID stays its own, so the export keeps its slot and a Cancel still
         // reaches it; the ID is dropped, the renderer reaped and the end published
         // under one lock, so no other export starts in between.
         wait_for_exit(child.id());

         let reason = reason.join().unwrap_or_default();
         let mut state = lock(&shared);

         state.pid = None;
         update.progress = match child.wait() {
            Ok(status) => ended(status, seconds, notes, &reason),
            Err(error) => ExportProgress::Failed { reason: format!("the clip renderer was lost: {error}") },
         };
         state.latest = Some(update.clone());
         drop(state);
         report(&update);
      });

      Ok(started)
   }

   /// Stops export `id`, which removes what it wrote.
   pub fn cancel(&self, id: u64) {
      let state = lock(&self.0);
      let is_current = state.latest.as_ref().is_some_and(|latest| latest.id == id);

      if let Some(pid) = state.pid.filter(|_| is_current) {
         terminate(pid);
      }
   }

   /// The newest export's last update: the one running, or how the last ended.
   pub fn latest(&self) -> Option<ExportUpdate> {
      lock(&self.0).latest.clone()
   }

   /// Stops a running export as the app quits, and gives it a moment to remove
   /// what it wrote.
   pub fn shutdown(&self) {
      if let Some(pid) = lock(&self.0).pid {
         terminate(pid);
      }

      let deadline = Instant::now() + SHUTDOWN_WAIT;

      while lock(&self.0).pid.is_some() && Instant::now() < deadline {
         thread::sleep(Duration::from_millis(20));
      }
   }
}

/// Shows `video`, which must be an export in `exports`, selected in the Finder,
/// or opens it in its default app.
pub fn show(exports: &Path, video: &Path, reveal: bool) -> Result<(), String> {
   let is_export = video.parent() == Some(exports)
      && video.extension().is_some_and(|extension| extension == VIDEO_EXTENSION);

   if !is_export {
      return Err(format!("{} is not an export", video.display()));
   }

   if !video.is_file() {
      return Err(format!("{} is no longer in the exports folder", file_name(video)));
   }

   let mut open = Command::new("/usr/bin/open");

   if reveal {
      open.arg("-R");
   }

   let status = open.arg(video).status().map_err(|error| error.to_string())?;

   status.success().then_some(()).ok_or_else(|| format!("open exited with {status}"))
}

fn lock(state: &Mutex<Exports>) -> MutexGuard<'_, Exports> {
   state.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// Blocks until process `pid`, a child, has exited, and leaves it to be reaped.
fn wait_for_exit(pid: u32) {
   loop {
      // SAFETY: waitid writes only into `info`; WNOWAIT leaves the child unreaped.
      let exited = unsafe {
         let mut info: libc::siginfo_t = std::mem::zeroed();

         libc::waitid(libc::P_PID, pid as libc::id_t, &mut info, libc::WEXITED | libc::WNOWAIT) == 0
      };

      if exited || std::io::Error::last_os_error().kind() != std::io::ErrorKind::Interrupted {
         return;
      }
   }
}

fn terminate(pid: u32) {
   // SAFETY: kill only sends a signal; the export stops and removes its partial file.
   unsafe {
      libc::kill(pid as libc::pid_t, libc::SIGTERM);
   }
}

fn export_arguments(clip: &Path, look: Option<&Path>, video: &Path, choice: &ExportChoice) -> Vec<String> {
   let mut arguments = vec![
      "export".to_string(),
      "--clip".to_string(),
      clip.to_string_lossy().into_owned(),
      "--out".to_string(),
      video.to_string_lossy().into_owned(),
   ];

   if let Some(look) = look {
      arguments.extend(["--preset".to_string(), look.to_string_lossy().into_owned()]);
   }

   arguments.extend([
      "--first".to_string(),
      choice.first.to_string(),
      "--last".to_string(),
      choice.last.to_string(),
      "--codec".to_string(),
      choice.codec.argument().to_string(),
   ]);

   if let Some(height) = choice.height {
      arguments.extend(["--height".to_string(), height.to_string()]);
   }

   if let Some(fps) = choice.fps {
      arguments.extend(["--fps".to_string(), fps.to_string()]);
   }

   if !choice.sound {
      arguments.push("--no-sound".to_string());
   }

   arguments
}

/// "<game> <when it was recorded>.mp4" in `exports`, numbered when that is
/// taken, so an export never replaces another.
fn video_path(exports: &Path, title: &str, clip: &Path) -> PathBuf {
   let stem = clip.file_stem().map(|stem| stem.to_string_lossy().into_owned()).unwrap_or_default();
   let recorded = stem.strip_prefix("Recording ").unwrap_or(&stem);
   let name = format!("{} {recorded}", usable_title(title));

   (1..)
      .map(|number| match number {
         1 => name.clone(),
         _ => format!("{name} {number}"),
      })
      .map(|name| exports.join(format!("{name}.{VIDEO_EXTENSION}")))
      .find(|video| !video.exists() && !partial_path(video).exists())
      .expect("some number is free")
}

/// The title with what a file name can't hold taken out.
fn usable_title(title: &str) -> String {
   let cleaned: String = title
      .chars()
      .filter(|character| !character.is_control())
      .map(|character| if matches!(character, '/' | ':') { '-' } else { character })
      .take(LONGEST_TITLE)
      .collect();
   let cleaned = cleaned.trim().trim_start_matches('.').trim();

   if cleaned.is_empty() { "Roblox".to_string() } else { cleaned.to_string() }
}

/// Where the renderer writes until the export is complete.
fn partial_path(video: &Path) -> PathBuf {
   video.with_file_name(format!(".{}.partial", file_name(video)))
}

fn file_name(path: &Path) -> String {
   path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default()
}

/// "progress <written> <frames>"
fn progress_line(line: &str) -> Option<(u64, u64)> {
   let mut numbers = line.strip_prefix("progress ")?.split(' ').map(str::parse::<u64>);

   match (numbers.next(), numbers.next(), numbers.next()) {
      (Some(Ok(written)), Some(Ok(frames)), None) => Some((written, frames)),
      _ => None,
   }
}

/// A warning, or the recording ending before the frames asked for.
fn note_line(line: &str) -> Option<String> {
   if let Some(warning) = line.strip_prefix("warning: ") {
      return Some(warning.to_string());
   }

   line.starts_with("the recording's movies end at frame").then(|| line.to_string())
}

/// "exported <path> in <seconds> s"
fn seconds_line(line: &str) -> Option<f64> {
   let rest = line.strip_prefix("exported ")?.strip_suffix(" s")?;

   rest.rsplit_once(" in ")?.1.parse().ok()
}

fn ended(status: ExitStatus, seconds: f64, notes: Vec<String>, reason: &str) -> ExportProgress {
   let was_stopped = status.code() == Some(CANCELLED) || status.signal() == Some(libc::SIGTERM);

   if status.success() {
      return ExportProgress::Done { seconds, notes };
   }

   if was_stopped {
      return ExportProgress::Cancelled;
   }

   let said = reason.lines().rev().map(str::trim).find(|line| !line.is_empty());

   ExportProgress::Failed {
      reason: said.map_or_else(|| format!("the clip renderer stopped ({status})"), str::to_string),
   }
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::os::unix::fs::PermissionsExt;
   use std::sync::mpsc::{self, Receiver};

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!("ps_clip_export_{name}_{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);
      fs::create_dir_all(&folder).unwrap();

      folder
   }

   /// A stand-in renderer that keeps its arguments beside it and runs `body`,
   /// with the output path as `$out`.
   fn fake_renderer(folder: &Path, body: &str) -> PathBuf {
      let script = folder.join("prismshade-render");
      let text = format!(
         "#!/bin/sh\nprintf '%s\\n' \"$@\" > '{}'\nout=$5\n{body}\n",
         folder.join("arguments").display()
      );
      fs::write(&script, text).unwrap();
      fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

      script
   }

   fn arguments(folder: &Path) -> Vec<String> {
      fs::read_to_string(folder.join("arguments")).unwrap().lines().map(str::to_string).collect()
   }

   fn choice() -> ExportChoice {
      ExportChoice {
         title: "Natural Disaster Survival".to_string(),
         first: 12,
         last: 240,
         height: None,
         fps: None,
         codec: Codec::H264,
         sound: true,
      }
   }

   fn reporter() -> (impl Fn(&ExportUpdate) + Send + 'static, Receiver<ExportUpdate>) {
      let (sender, receiver) = mpsc::channel();
      let sender = Mutex::new(sender);

      (move |update: &ExportUpdate| drop(sender.lock().unwrap().send(update.clone())), receiver)
   }

   /// Updates until the export ends.
   fn updates(receiver: &Receiver<ExportUpdate>) -> Vec<ExportProgress> {
      let mut seen = Vec::new();

      while let Ok(update) = receiver.recv_timeout(Duration::from_secs(60)) {
         let running = matches!(update.progress, ExportProgress::Preparing | ExportProgress::Writing { .. });
         seen.push(update.progress);

         if !running {
            break;
         }
      }

      seen
   }

   #[test]
   fn an_export_reports_its_progress_and_its_video() {
      let folder = scratch("done");
      let clip = folder.join("Recording 2026-09-30 at 10.42.28.prismclip");
      let exports = folder.join("Exports");
      let renderer = fake_renderer(
         &folder,
         "echo 'export 229 frames at 60 fps'\necho 'progress 0 229'\necho 'warning: the preset uses effects that are not installed; the export leaves them out'\necho 'progress 229 229'\necho \"exported $out in 1.25 s\"",
      );
      let exporter = ClipExports::default();
      let (report, receiver) = reporter();

      let started = exporter
         .start(&renderer, &clip, Some(&clip.join("look.ini")), &exports, &choice(), report)
         .unwrap();
      let seen = updates(&receiver);

      assert_eq!(started.video, exports.join("Natural Disaster Survival 2026-09-30 at 10.42.28.mp4"));
      assert_eq!(started.clip, "Recording 2026-09-30 at 10.42.28.prismclip");
      assert_eq!(seen, [
         ExportProgress::Preparing,
         ExportProgress::Writing { written: 0, frames: 229 },
         ExportProgress::Writing { written: 229, frames: 229 },
         ExportProgress::Done {
            seconds: 1.25,
            notes: vec!["the preset uses effects that are not installed; the export leaves them out".to_string()],
         },
      ]);
      assert_eq!(arguments(&folder), [
         "export",
         "--clip",
         &clip.to_string_lossy(),
         "--out",
         &started.video.to_string_lossy(),
         "--preset",
         &clip.join("look.ini").to_string_lossy(),
         "--first",
         "12",
         "--last",
         "240",
         "--codec",
         "h264",
      ]);
      assert_eq!(exporter.latest().map(|latest| latest.progress), seen.last().cloned());
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn the_size_rate_format_and_sound_chosen_reach_the_renderer() {
      let folder = scratch("choices");
      let renderer = fake_renderer(&folder, "exit 0");
      let exporter = ClipExports::default();
      let (report, receiver) = reporter();
      let chosen = ExportChoice { height: Some(720), fps: Some(30), codec: Codec::Hevc, sound: false, ..choice() };

      exporter.start(&renderer, &folder.join("A.prismclip"), None, &folder, &chosen, report).unwrap();
      updates(&receiver);

      assert_eq!(arguments(&folder)[5..], [
         "--first", "12", "--last", "240", "--codec", "hevc", "--height", "720", "--fps", "30", "--no-sound",
      ]);
      let _ = fs::remove_dir_all(&folder);
   }

   /// Waits for the first update past preparing, then for its output to be read to
   /// the end.
   fn first_step(receiver: &Receiver<ExportUpdate>) {
      while let Ok(update) = receiver.recv_timeout(Duration::from_secs(10)) {
         if update.progress != ExportProgress::Preparing {
            break;
         }
      }

      thread::sleep(Duration::from_millis(300));
   }

   #[test]
   fn a_renderer_that_closes_its_output_early_keeps_the_export_running() {
      let folder = scratch("closed-output");
      let renderer = fake_renderer(&folder, "echo 'progress 0 10'\nexec 1>&-\nexec sleep 1");
      let exporter = ClipExports::default();
      let (report, receiver) = reporter();

      exporter.start(&renderer, &folder.join("A.prismclip"), None, &folder, &choice(), report).unwrap();
      first_step(&receiver);

      let (second_report, _second) = reporter();
      let second =
         exporter.start(&renderer, &folder.join("B.prismclip"), None, &folder, &choice(), second_report);

      assert!(second.is_err(), "a second export started while the first renderer ran");
      assert_eq!(updates(&receiver).last(), Some(&ExportProgress::Done { seconds: 0.0, notes: Vec::new() }));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn cancel_reaches_a_renderer_that_closed_its_output_early() {
      let folder = scratch("closed-output-cancel");
      let renderer = fake_renderer(&folder, "echo 'progress 0 10'\nexec 1>&-\nexec sleep 1");
      let exporter = ClipExports::default();
      let (report, receiver) = reporter();

      let started = exporter
         .start(&renderer, &folder.join("A.prismclip"), None, &folder, &choice(), report)
         .unwrap();
      first_step(&receiver);
      exporter.cancel(started.id);

      assert_eq!(updates(&receiver).last(), Some(&ExportProgress::Cancelled));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn a_failed_export_passes_the_renderers_reason_on() {
      let folder = scratch("failed");
      let renderer = fake_renderer(
         &folder,
         "echo 'progress 0 10'\necho 'the effects were not ready within 120 s: MXAO.fx' >&2\nexit 1",
      );
      let exporter = ClipExports::default();
      let (report, receiver) = reporter();

      exporter.start(&renderer, &folder.join("A.prismclip"), None, &folder, &choice(), report).unwrap();

      assert_eq!(updates(&receiver).last(), Some(&ExportProgress::Failed {
         reason: "the effects were not ready within 120 s: MXAO.fx".to_string()
      }));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn cancelling_stops_the_export_and_another_can_start_only_after() {
      let folder = scratch("cancel");
      let renderer = fake_renderer(
         &folder,
         "trap 'echo cancelled; exit 130' TERM\necho 'progress 0 100'\nwhile :; do sleep 0.02; done",
      );
      let exporter = ClipExports::default();
      let (report, receiver) = reporter();
      let clip = folder.join("A.prismclip");

      let started = exporter.start(&renderer, &clip, None, &folder, &choice(), report).unwrap();
      assert_eq!(receiver.recv_timeout(Duration::from_secs(5)).unwrap().progress, ExportProgress::Preparing);
      assert!(matches!(
         receiver.recv_timeout(Duration::from_secs(5)).unwrap().progress,
         ExportProgress::Writing { .. }
      ));

      let (again, _) = reporter();
      let refused = exporter.start(&renderer, &clip, None, &folder, &choice(), again);
      exporter.cancel(started.id + 1);
      exporter.cancel(started.id);

      assert!(refused.is_err_and(|reason| reason.contains("already running")));
      assert_eq!(updates(&receiver), [ExportProgress::Cancelled]);

      let (after, receiver) = reporter();
      fs::write(&renderer, "#!/bin/sh\nexit 0\n").unwrap();
      assert!(exporter.start(&renderer, &clip, None, &folder, &choice(), after).is_ok());
      assert!(matches!(updates(&receiver).last(), Some(ExportProgress::Done { .. })));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn videos_are_named_after_the_game_and_never_replace_one() {
      let folder = scratch("names");
      let clip = Path::new("/Clips/Recording 2026-09-30 at 10.42.28.prismclip");

      assert_eq!(video_path(&folder, "TTD 3", clip), folder.join("TTD 3 2026-09-30 at 10.42.28.mp4"));

      fs::write(folder.join("TTD 3 2026-09-30 at 10.42.28.mp4"), "").unwrap();
      fs::write(folder.join(".TTD 3 2026-09-30 at 10.42.28 2.mp4.partial"), "").unwrap();

      assert_eq!(video_path(&folder, "TTD 3", clip), folder.join("TTD 3 2026-09-30 at 10.42.28 3.mp4"));
      assert_eq!(usable_title(" ..Obby: 2/3 "), "Obby- 2-3");
      assert_eq!(usable_title("\n"), "Roblox");
      assert_eq!(usable_title(&"a".repeat(200)).len(), LONGEST_TITLE);
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn only_exports_are_shown() {
      let folder = scratch("show");

      assert!(show(&folder, &folder.join("../secret.mp4"), true).is_err());
      assert!(show(&folder, &folder.join("notes.txt"), true).is_err());
      assert!(show(&folder, &folder.join("gone.mp4"), true).is_err_and(|reason| reason.contains("no longer")));
      let _ = fs::remove_dir_all(&folder);
   }

   /// Exports the first half second of a real recording through the real renderer:
   /// `PS_TEST_CLIP=<recording.prismclip> PS_TEST_RENDERER=<prismshade-render>
   /// [PS_TEST_PRESET=<preset.ini>] cargo test a_real_recording_exports -- --ignored`,
   /// from `launcher/src-tauri`. With a preset it renders effects on the GPU.
   #[test]
   #[ignore]
   fn a_real_recording_exports() {
      let clip = PathBuf::from(std::env::var_os("PS_TEST_CLIP").expect("PS_TEST_CLIP names a recording"));
      let renderer = PathBuf::from(std::env::var_os("PS_TEST_RENDERER").expect("PS_TEST_RENDERER names the renderer"));
      let preset = std::env::var_os("PS_TEST_PRESET").map(PathBuf::from);
      let folder = scratch("real");
      let exporter = ClipExports::default();
      let (report, receiver) = reporter();
      let chosen = ExportChoice { first: 0, last: 29, height: Some(360), ..choice() };

      let started = exporter.start(&renderer, &clip, preset.as_deref(), &folder, &chosen, report).unwrap();
      let seen = updates(&receiver);

      println!("{seen:?}");
      assert!(seen.iter().any(|progress| matches!(progress, ExportProgress::Writing { .. })));
      assert!(matches!(seen.last(), Some(ExportProgress::Done { seconds, .. }) if *seconds > 0.0));
      assert!(fs::metadata(&started.video).is_ok_and(|video| video.len() > 0));
      assert!(!partial_path(&started.video).exists());
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn renderer_lines_are_read_as_the_export_writes_them() {
      assert_eq!(progress_line("progress 12 229"), Some((12, 229)));
      assert_eq!(progress_line("progress 12"), None);
      assert_eq!(progress_line("progress 1 2 3"), None);
      assert_eq!(seconds_line("exported /Movies/a in b.mp4 in 12.50 s"), Some(12.5));
      assert_eq!(
         note_line("the recording's movies end at frame 90; the export stops there").as_deref(),
         Some("the recording's movies end at frame 90; the export stops there")
      );
      assert_eq!(note_line("sound: none recorded"), None);
   }
}
