//! The clip editor's preview: `prismshade-render serve` kept running while a
//! clip is open and asked for one frame at a time, a JSON line each way.

use std::fs;
use std::io::{BufRead, BufReader, Write};
use std::path::{Path, PathBuf};
use std::process::{Child, ChildStdin, ChildStdout, Command, Stdio};
use std::sync::{Arc, Mutex, MutexGuard};
use std::time::{Duration, Instant};

use serde::{Deserialize, Serialize};
use serde_json::{json, Value};

/// A recording as the preview sees it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct Timeline {
   pub frames: u32,
   pub width: u32,
   pub height: u32,
   /// Each recorded frame's time in milliseconds from the first.
   pub times: Vec<f64>,
   /// Numbers each opening, so a close meant for an earlier one is ignored.
   #[serde(default)]
   pub session: u64,
   /// The clip keeps a look of its own from an earlier edit.
   #[serde(default)]
   pub saved_look: bool,
}

/// A frame of the open clip, through the look when one was asked for.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct PreviewFrame {
   /// A JPEG data URL.
   pub picture: String,
   /// The same frame as recorded, when it was asked for beside the look.
   pub before: Option<String>,
   pub look: Option<LookProgress>,
}

/// How far the look has come on a frame.
#[derive(Debug, Clone, Serialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct LookProgress {
   /// False while effects compile or wait to draw their first frame; the
   /// frame comes back without them meanwhile.
   pub ready: bool,
   /// Effect files the look turns on that did not build.
   pub failed: Vec<String>,
   /// Why effects that built did not draw, or the GPU fault that stopped them.
   pub notice: Option<String>,
}

/// A technique the look uses, as the overlay's simple view lists it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct LookEffect {
   pub technique: u64,
   pub label: String,
   #[serde(default)]
   pub tooltip: String,
   /// The effect file, such as "Vibrance.fx".
   pub file: String,
   pub effect: u64,
   pub enabled: bool,
   /// "ready", "loading" or "failed".
   pub status: String,
   /// Why the effect failed to load.
   #[serde(default)]
   pub problem: Option<String>,
   /// The effect's settings, with the first of its techniques the look uses only.
   #[serde(default)]
   pub settings: Option<Vec<LookSetting>>,
}

/// One setting of an effect, with what the editor needs to draw it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct LookSetting {
   pub variable: u64,
   pub name: String,
   pub label: String,
   #[serde(default)]
   pub tooltip: String,
   /// Text the effect shows above the setting.
   #[serde(default)]
   pub text: String,
   #[serde(default)]
   pub category: String,
   /// A switch that shows or hides the rest of its category.
   #[serde(default)]
   pub category_toggle: bool,
   #[serde(default)]
   pub category_closed: bool,
   #[serde(default)]
   pub units: String,
   /// "float", "int", "uint" or "bool".
   #[serde(rename = "type")]
   pub kind: String,
   /// "slider", "number", "list", "checkbox", "switch-list" or "color".
   pub control: String,
   pub value: Vec<f64>,
   pub default: Vec<f64>,
   #[serde(default = "yes")]
   pub editable: bool,
   #[serde(default = "yes")]
   pub resettable: bool,
   #[serde(default)]
   pub min: Option<f64>,
   #[serde(default)]
   pub max: Option<f64>,
   #[serde(default)]
   pub step: Option<f64>,
   #[serde(default)]
   pub items: Vec<String>,
}

fn yes() -> bool {
   true
}

/// A technique of an installed effect, as the editor's "Add an effect" picker lists it.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CatalogTechnique {
   pub technique: u64,
   pub label: String,
   pub enabled: bool,
   /// Why the technique can't be turned on, or empty.
   #[serde(default)]
   pub blocked: String,
}

/// An installed effect, loaded or not, for the editor's "Add an effect" picker.
#[derive(Debug, Clone, Serialize, Deserialize, PartialEq)]
#[serde(rename_all = "camelCase")]
pub struct CatalogEffect {
   pub effect: u64,
   /// The effect file, such as "Vibrance.fx".
   pub file: String,
   /// "ready", "loading", "failed" or "skipped": not loaded, as the renderer loads only
   /// the look's effects until one is added.
   pub status: String,
   #[serde(default)]
   pub problem: Option<String>,
   /// Known once the effect has loaded.
   #[serde(default)]
   pub techniques: Vec<CatalogTechnique>,
}

/// An empty look: the preset a clip starts from when effects are added one by one.
const EMPTY_LOOK: &str = "Techniques=\nTechniqueSorting=\n";

/// The look a clip keeps, beside its movies.
pub const CLIP_LOOK: &str = "look.ini";

/// Held by the app; one clip is open at a time.
pub struct RenderHelper {
   preview: Mutex<Preview>,
   running: Arc<RunningServer>,
}

impl Default for RenderHelper {
   fn default() -> Self {
      let running = Arc::<RunningServer>::default();
      let preview = Preview {
         running: Arc::clone(&running),
         ..Preview::default()
      };

      Self {
         preview: Mutex::new(preview),
         running,
      }
   }
}

/// The session and process ID of the renderer running, if any. A request holds
/// the preview's lock while it waits for the renderer, so this is kept apart: a
/// close can stop a renderer that never answers.
type RunningServer = Mutex<Option<(u64, u32)>>;

#[derive(Default)]
struct Preview {
   server: Option<Server>,
   running: Arc<RunningServer>,
   renderer: PathBuf,
   clip: Option<PathBuf>,
   /// The preset the renderer applies, set again when it starts over.
   look: Option<PathBuf>,
   session: u64,
}

struct Server {
   child: Child,
   input: ChildStdin,
   output: BufReader<ChildStdout>,
   next_id: u64,
   running: Arc<RunningServer>,
}

impl Server {
   fn start(renderer: &Path, running: &Arc<RunningServer>, session: u64) -> Result<Self, String> {
      if !renderer.is_file() {
         return Err("PrismShade's clip renderer is missing from this build".to_string());
      }

      let mut child = Command::new(renderer)
         .arg("serve")
         .stdin(Stdio::piped())
         .stdout(Stdio::piped())
         .spawn()
         .map_err(|error| format!("the clip renderer could not start: {error}"))?;
      let input = child.stdin.take().ok_or("the clip renderer has no input")?;
      let output = child.stdout.take().ok_or("the clip renderer has no output")?;

      *lock(running) = Some((session, child.id()));

      Ok(Self {
         child,
         input,
         output: BufReader::new(output),
         next_id: 1,
         running: Arc::clone(running),
      })
   }

   /// Sends `request` with the next id and reads its answer. An error here
   /// means the server can't be used again.
   fn ask(&mut self, mut request: Value) -> Result<Value, Stopped> {
      let id = self.next_id;
      self.next_id += 1;
      request["id"] = json!(id);

      let mut line = request.to_string();
      line.push('\n');
      self.input.write_all(line.as_bytes()).and_then(|()| self.input.flush()).map_err(|_| Stopped)?;

      let mut reply = String::new();
      let read = self.output.read_line(&mut reply).map_err(|_| Stopped)?;

      if read == 0 {
         return Err(Stopped);
      }

      let reply: Value = serde_json::from_str(&reply).map_err(|_| Stopped)?;

      if reply["id"] != json!(id) {
         return Err(Stopped);
      }

      Ok(reply)
   }
}

impl Drop for Server {
   fn drop(&mut self) {
      // Forgotten before it is reaped, so a close never signals another process
      // that takes its ID.
      let mut running = lock(&self.running);

      if running.is_some_and(|(_, pid)| pid == self.child.id()) {
         *running = None;
      }

      drop(running);

      ask_to_stop(self.child.id());

      let deadline = Instant::now() + STOP_PATIENCE;

      while Instant::now() < deadline {
         match self.child.try_wait() {
            Ok(None) => std::thread::sleep(Duration::from_millis(20)),
            Ok(Some(_)) => return,
            Err(_) => break,
         }
      }

      let _ = self.child.kill();
      let _ = self.child.wait();
   }
}

/// How long a renderer asked to stop gets before it is killed.
const STOP_PATIENCE: Duration = Duration::from_secs(2);

/// Asks the renderer to stop. It ends at once and takes this as a stop, not a
/// crash: killed outright, the effects it was still starting would be turned
/// off the next time it runs, by the startup guard that protects the game.
fn ask_to_stop(pid: u32) {
   // SAFETY: kill only sends a signal, to a renderer not yet reaped.
   unsafe {
      libc::kill(pid as libc::pid_t, libc::SIGTERM);
   }
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
   mutex.lock().unwrap_or_else(|poisoned| poisoned.into_inner())
}

/// The server stopped or answered out of turn.
struct Stopped;

const STOPPED: &str = "The preview stopped. Open the clip again.";

/// The renderer's own reason when it refused a request.
fn refusal(reply: &Value) -> Option<String> {
   reply["error"].as_str().map(str::to_string)
}

fn data_url(jpeg: &str) -> String {
   format!("data:image/jpeg;base64,{jpeg}")
}

fn look_request(look: Option<&Path>) -> Value {
   json!({ "look": look.map(|preset| preset.to_string_lossy()) })
}

impl RenderHelper {
   /// Opens `clip` for the preview, starting the renderer if it isn't running.
   pub fn open(&self, renderer: &Path, clip: &Path) -> Result<Timeline, String> {
      let mut preview = lock(&self.preview);
      preview.renderer = renderer.to_path_buf();
      preview.clip = Some(clip.to_path_buf());
      preview.look = None;
      preview.server = None;
      preview.session += 1;

      let mut timeline = open_in(&mut preview)?;
      timeline.session = preview.session;
      timeline.saved_look = clip.join(CLIP_LOOK).is_file();

      Ok(timeline)
   }

   /// Puts the open clip's frames through `preset`, or through nothing. A
   /// preset the renderer refuses leaves the look it had.
   pub fn set_look(&self, preset: Option<&Path>) -> Result<(), String> {
      let mut preview = lock(&self.preview);

      // A renderer started over for this look needn't put the last one back first.
      if preview.server.is_none() {
         preview.look = None;
      }

      ask_open(&mut preview, look_request(preset))?;
      preview.look = preset.map(Path::to_path_buf);

      Ok(())
   }

   /// Puts the frames through the look the open clip keeps.
   pub fn use_saved_look(&self) -> Result<(), String> {
      let saved = self.clip_look()?;
      self.set_look(Some(&saved))
   }

   /// Gives the open clip an empty look of its own and puts the frames through it, so
   /// effects can be added to it one by one without a preset.
   pub fn start_empty_look(&self) -> Result<(), String> {
      let saved = self.clip_look()?;

      fs::write(&saved, EMPTY_LOOK).map_err(|error| format!("The clip's look could not be written: {error}"))?;
      self.set_look(Some(&saved))
   }

   /// Every installed effect, for the "Add an effect" picker.
   pub fn catalog(&self) -> Result<Vec<CatalogEffect>, String> {
      let mut preview = lock(&self.preview);
      let reply = ask_open(&mut preview, json!({ "catalog": true }))?;

      serde_json::from_value(reply["effects"].clone())
         .map_err(|error| format!("the clip renderer's effect list was not understood: {error}"))
   }

   /// Turns on the techniques of installed effect `effect`, loading it first if the
   /// renderer skipped it; they join the look's list once it has loaded.
   pub fn add_effect(&self, effect: u64) -> Result<(), String> {
      let mut preview = lock(&self.preview);
      ask_open(&mut preview, json!({ "add": effect })).map(drop)
   }

   /// Frame `index` of the open clip, at most `height` rows. With `look`, it
   /// goes through the look, and with `before` the frame as recorded comes
   /// too. A renderer that stopped starts again with the clip and its look.
   pub fn frame(&self, index: u32, height: u32, look: bool, before: bool) -> Result<PreviewFrame, String> {
      let mut preview = lock(&self.preview);
      let mut request = json!({ "frame": index, "height": height });

      if look {
         request["effects"] = json!(true);
         request["before"] = json!(before);
      }

      let reply = ask_open(&mut preview, request)?;
      let jpeg = reply["jpeg"].as_str().ok_or("the clip renderer sent no picture")?;
      let progress = look.then(|| LookProgress {
         ready: reply["look"] == json!("ready"),
         failed: reply["failed"]
            .as_array()
            .map(|names| names.iter().filter_map(|name| name.as_str().map(str::to_string)).collect())
            .unwrap_or_default(),
         notice: reply["notice"].as_str().map(str::to_string),
      });

      Ok(PreviewFrame {
         picture: data_url(jpeg),
         before: reply["before"].as_str().map(data_url),
         look: progress,
      })
   }

   /// The techniques the look uses and their effects' settings.
   pub fn settings(&self) -> Result<Vec<LookEffect>, String> {
      let mut preview = lock(&self.preview);
      let reply = ask_open(&mut preview, json!({ "settings": true }))?;

      serde_json::from_value(reply["effects"].clone())
         .map_err(|error| format!("the clip renderer's settings were not understood: {error}"))
   }

   pub fn set_technique(&self, technique: u64, enabled: bool) -> Result<(), String> {
      let mut preview = lock(&self.preview);
      ask_open(&mut preview, json!({ "technique": technique, "enabled": enabled })).map(drop)
   }

   /// Sets a setting of `effect` to `value`, or back to its default without
   /// one; without `variable`, the whole effect goes back to its defaults.
   pub fn change_setting(&self, effect: u64, variable: Option<u64>, value: Option<Vec<f64>>) -> Result<(), String> {
      let mut preview = lock(&self.preview);
      let mut setting = json!({ "effect": effect });

      if let Some(variable) = variable {
         setting["variable"] = json!(variable);
      }

      match value {
         Some(value) => setting["value"] = json!(value),
         None => setting["reset"] = json!(true),
      }

      ask_open(&mut preview, json!({ "setting": setting })).map(drop)
   }

   /// Writes the look, with its changes, into the open clip, which a renderer
   /// that starts over then takes it from.
   pub fn save_in_clip(&self) -> Result<(), String> {
      let saved = self.clip_look()?;
      let mut preview = lock(&self.preview);

      ask_open(&mut preview, json!({ "save": saved.to_string_lossy() }))?;
      preview.look = Some(saved);

      Ok(())
   }

   /// Removes the look the open clip keeps, when the editor chooses none.
   pub fn forget_saved_look(&self) -> Result<(), String> {
      let saved = self.clip_look()?;

      match fs::remove_file(&saved) {
         Err(error) if error.kind() != std::io::ErrorKind::NotFound => {
            Err(format!("The clip's look could not be removed: {error}"))
         }
         _ => Ok(()),
      }
   }

   /// Writes the look, with its changes, as the preset at `path`.
   pub fn save_as(&self, path: &Path) -> Result<(), String> {
      let mut preview = lock(&self.preview);
      ask_open(&mut preview, json!({ "save": path.to_string_lossy() })).map(drop)
   }

   /// The open clip and the look its frames go through, for an export.
   pub fn clip_and_look(&self) -> Result<(PathBuf, Option<PathBuf>), String> {
      let preview = lock(&self.preview);
      let clip = preview.clip.clone().ok_or("No clip is open.")?;

      Ok((clip, preview.look.clone()))
   }

   fn clip_look(&self) -> Result<PathBuf, String> {
      let preview = lock(&self.preview);
      let clip = preview.clip.as_ref().ok_or("No clip is open.")?;

      Ok(clip.join(CLIP_LOOK))
   }

   /// Stops the renderer when the editor that opened `session` closes. A close
   /// that arrives after a newer opening leaves that one open.
   pub fn close(&self, session: u64) {
      // A request waiting on a renderer that never answers holds the preview;
      // stopping the renderer ends the wait.
      let running = lock(&self.running);

      if let Some((_, pid)) = running.filter(|(running_session, _)| *running_session == session) {
         ask_to_stop(pid);
      }

      drop(running);

      let mut preview = lock(&self.preview);

      if preview.session == session {
         preview.server = None;
         preview.clip = None;
      }
   }
}

/// Asks the renderer, starting it again with the clip and its look if it
/// stopped; its refusal comes back as the error.
fn ask_open(preview: &mut Preview, request: Value) -> Result<Value, String> {
   if preview.clip.is_none() {
      return Err("No clip is open.".to_string());
   }

   if preview.server.is_none() {
      open_in(preview)?;
   }

   let server = preview.server.as_mut().ok_or(STOPPED)?;
   let Ok(reply) = server.ask(request) else {
      preview.server = None;
      return Err(STOPPED.to_string());
   };

   match refusal(&reply) {
      Some(reason) => Err(reason),
      None => Ok(reply),
   }
}

fn open_in(preview: &mut Preview) -> Result<Timeline, String> {
   let clip = preview.clip.clone().ok_or("No clip is open.")?;
   let mut server = Server::start(&preview.renderer, &preview.running, preview.session)?;
   let reply = server.ask(json!({ "open": clip.to_string_lossy() })).map_err(|Stopped| STOPPED.to_string())?;

   if let Some(reason) = refusal(&reply) {
      return Err(reason);
   }

   let timeline: Timeline =
      serde_json::from_value(reply).map_err(|error| format!("the clip renderer's answer was not understood: {error}"))?;

   // A renderer started over has no look; the one the editor chose goes back on.
   if let Some(look) = preview.look.clone() {
      let reply = server.ask(look_request(Some(&look))).map_err(|Stopped| STOPPED.to_string())?;

      if let Some(reason) = refusal(&reply) {
         preview.look = None;
         preview.server = Some(server);
         return Err(reason);
      }
   }

   preview.server = Some(server);

   Ok(timeline)
}

#[cfg(test)]
mod tests {
   use super::*;

   use std::fs;
   use std::os::unix::fs::PermissionsExt;

   /// A stand-in renderer that answers each request with the next line of
   /// `replies`, and stops when they run out. It keeps the requests in
   /// `requests`, one per line.
   fn fake_renderer(folder: &Path, replies: &[&str]) -> PathBuf {
      fs::create_dir_all(folder).unwrap();
      fs::write(folder.join("replies"), replies.join("\n") + "\n").unwrap();

      let script = folder.join("prismshade-render");
      let body = format!(
         "#!/bin/sh\nwhile IFS= read -r request; do\n   printf '%s\\n' \"$request\" >> '{}'\n   IFS= read -r reply <&3 || exit 0\n   printf '%s\\n' \"$reply\"\ndone 3< '{}'\n",
         folder.join("requests").display(),
         folder.join("replies").display()
      );
      fs::write(&script, body).unwrap();
      fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

      script
   }

   /// The requests the stand-in renderer read, without their ids.
   fn requests(folder: &Path) -> Vec<Value> {
      fs::read_to_string(folder.join("requests"))
         .unwrap_or_default()
         .lines()
         .map(|line| {
            let mut request: Value = serde_json::from_str(line).unwrap();
            request.as_object_mut().unwrap().remove("id");
            request
         })
         .collect()
   }

   fn picture(jpeg: &str) -> PreviewFrame {
      PreviewFrame { picture: data_url(jpeg), before: None, look: None }
   }

   fn scratch(name: &str) -> PathBuf {
      let folder = std::env::temp_dir().join(format!("ps_render_helper_{name}_{}", std::process::id()));
      let _ = fs::remove_dir_all(&folder);

      folder
   }

   const OPENED: &str = r#"{"id":1,"frames":3,"width":1920,"height":1018,"times":[0,16.78,34.98]}"#;

   #[test]
   fn a_clip_opens_with_its_frame_times_and_frames_come_back_as_data_urls() {
      let folder = scratch("frames");
      let renderer = fake_renderer(&folder, &[OPENED, r#"{"id":2,"frame":1,"jpeg":"/9j/AA=="}"#]);
      let helper = RenderHelper::default();

      let timeline = helper.open(&renderer, Path::new("/Clips/A clip.prismclip")).unwrap();
      let frame = helper.frame(1, 360, false, false).unwrap();

      assert_eq!(timeline, Timeline {
         frames: 3,
         width: 1920,
         height: 1018,
         times: vec![0.0, 16.78, 34.98],
         session: 1,
         saved_look: false
      });
      assert_eq!(frame, picture("/9j/AA=="));
      assert_eq!(requests(&folder)[1], json!({ "frame": 1, "height": 360 }));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn the_renderers_reason_is_passed_on() {
      let folder = scratch("refused");
      let renderer = fake_renderer(&folder, &[
         r#"{"id":1,"error":"A.prismclip can't be opened: no clip.json"}"#,
      ]);

      let opened = RenderHelper::default().open(&renderer, Path::new("/Clips/A.prismclip"));

      assert_eq!(opened, Err("A.prismclip can't be opened: no clip.json".to_string()));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn a_renderer_that_stops_is_reported_and_started_again_for_the_next_frame() {
      let folder = scratch("stopped");
      let renderer = fake_renderer(&folder, &[OPENED]);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();

      let lost = helper.frame(0, 360, false, false);
      fs::write(folder.join("replies"), format!("{OPENED}\n{}\n", r#"{"id":2,"frame":0,"jpeg":"AA=="}"#)).unwrap();
      let again = helper.frame(0, 360, false, false);

      assert_eq!(lost, Err(STOPPED.to_string()));
      assert_eq!(again, Ok(picture("AA==")));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn an_answer_out_of_turn_stops_the_preview() {
      let folder = scratch("turn");
      let renderer = fake_renderer(&folder, &[OPENED, r#"{"id":7,"frame":0,"jpeg":"AA=="}"#]);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();

      assert_eq!(helper.frame(0, 360, false, false), Err(STOPPED.to_string()));
      let _ = fs::remove_dir_all(&folder);
   }

   /// A stand-in renderer that opens the clip, then never answers again.
   fn hung_renderer(folder: &Path) -> PathBuf {
      fs::create_dir_all(folder).unwrap();

      let script = folder.join("prismshade-render");
      let body = format!(
         "#!/bin/sh\nIFS= read -r request\nprintf '%s\\n' '{OPENED}'\nIFS= read -r request\nexec sleep 20\n"
      );
      fs::write(&script, body).unwrap();
      fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

      script
   }

   /// A stand-in renderer that opens the clip, then idles until it is asked to
   /// stop, which it notes in `stopped`, as the real one removes its guard.
   fn stoppable_renderer(folder: &Path) -> PathBuf {
      fs::create_dir_all(folder).unwrap();

      let script = folder.join("prismshade-render");
      let body = format!(
         "#!/bin/sh\ntrap 'echo asked > \"{}\"; exit 0' TERM\nIFS= read -r request\nprintf '%s\\n' '{OPENED}'\nwhile :; do sleep 0.02; done\n",
         folder.join("stopped").display()
      );
      fs::write(&script, body).unwrap();
      fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

      script
   }

   #[test]
   fn closing_asks_the_renderer_to_stop_rather_than_killing_it() {
      let folder = scratch("stop");
      let renderer = stoppable_renderer(&folder);
      let helper = RenderHelper::default();
      let timeline = helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();

      helper.close(timeline.session);

      let stopped = folder.join("stopped");
      let deadline = Instant::now() + Duration::from_secs(5);

      while !stopped.is_file() && Instant::now() < deadline {
         std::thread::sleep(Duration::from_millis(20));
      }

      assert_eq!(fs::read_to_string(&stopped).ok().as_deref(), Some("asked\n"), "the renderer was killed outright");
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn a_preview_left_behind_asks_its_renderer_to_stop_too() {
      let folder = scratch("stop-drop");
      let renderer = stoppable_renderer(&folder);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();

      drop(helper);

      assert_eq!(fs::read_to_string(folder.join("stopped")).ok().as_deref(), Some("asked\n"));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn closing_stops_a_renderer_that_never_answers() {
      let folder = scratch("hung");
      let renderer = hung_renderer(&folder);
      let helper = std::sync::Arc::new(RenderHelper::default());
      let timeline = helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();
      let asking = {
         let helper = std::sync::Arc::clone(&helper);
         std::thread::spawn(move || helper.frame(0, 360, false, false))
      };

      // The frame request is waiting on the renderer.
      std::thread::sleep(std::time::Duration::from_millis(300));

      let (closed, close_returned) = std::sync::mpsc::channel();
      {
         let helper = std::sync::Arc::clone(&helper);
         std::thread::spawn(move || {
            helper.close(timeline.session);
            let _ = closed.send(());
         });
      }

      assert!(
         close_returned.recv_timeout(std::time::Duration::from_secs(5)).is_ok(),
         "the close waited for the renderer to answer"
      );
      assert_eq!(asking.join().unwrap(), Err(STOPPED.to_string()));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn a_close_meant_for_an_earlier_opening_leaves_the_clip_open() {
      let folder = scratch("sessions");
      let renderer = fake_renderer(&folder, &[OPENED]);
      let helper = RenderHelper::default();
      let first = helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();

      fs::write(folder.join("replies"), format!("{OPENED}\n{}\n", r#"{"id":2,"frame":0,"jpeg":"AA=="}"#)).unwrap();
      let second = helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();
      helper.close(first.session);

      assert_eq!(helper.frame(0, 360, false, false), Ok(picture("AA==")));

      helper.close(second.session);
      assert_eq!(helper.frame(0, 360, false, false), Err("No clip is open.".to_string()));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn no_frame_without_an_open_clip() {
      let helper = RenderHelper::default();

      assert_eq!(helper.frame(0, 360, false, false), Err("No clip is open.".to_string()));
      assert_eq!(helper.set_look(Some(Path::new("/Presets/Vivid.ini"))), Err("No clip is open.".to_string()));
   }

   #[test]
   fn a_look_goes_to_the_renderer_and_its_frames_say_how_far_it_has_come() {
      let folder = scratch("look");
      let renderer = fake_renderer(&folder, &[
         OPENED,
         r#"{"id":2,"look":"Vivid.ini"}"#,
         r#"{"id":3,"frame":2,"jpeg":"AA==","before":"BB==","look":"preparing","failed":[]}"#,
         r#"{"id":4,"frame":2,"jpeg":"CC==","look":"ready","failed":["Broken.fx"],"notice":"paused"}"#,
      ]);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();

      helper.set_look(Some(Path::new("/Presets/Vivid.ini"))).unwrap();
      let preparing = helper.frame(2, 360, true, true).unwrap();
      let ready = helper.frame(2, 360, true, false).unwrap();

      assert_eq!(preparing, PreviewFrame {
         picture: data_url("AA=="),
         before: Some(data_url("BB==")),
         look: Some(LookProgress { ready: false, failed: vec![], notice: None }),
      });
      assert_eq!(ready.look, Some(LookProgress {
         ready: true,
         failed: vec!["Broken.fx".to_string()],
         notice: Some("paused".to_string()),
      }));
      assert_eq!(requests(&folder)[1..], [
         json!({ "look": "/Presets/Vivid.ini" }),
         json!({ "frame": 2, "height": 360, "effects": true, "before": true }),
         json!({ "frame": 2, "height": 360, "effects": true, "before": false }),
      ]);
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn a_refused_look_keeps_the_last_one_which_comes_back_when_the_renderer_starts_again() {
      let folder = scratch("refused_look");
      let renderer = fake_renderer(&folder, &[
         OPENED,
         r#"{"id":2,"look":"Vivid.ini"}"#,
         r#"{"id":3,"error":"Gone.ini is not a preset file"}"#,
      ]);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();
      helper.set_look(Some(Path::new("/Presets/Vivid.ini"))).unwrap();

      let refused = helper.set_look(Some(Path::new("/Presets/Gone.ini")));
      let lost = helper.frame(0, 360, true, false);
      fs::remove_file(folder.join("requests")).unwrap();
      fs::write(folder.join("replies"), [
         OPENED,
         r#"{"id":2,"look":"Vivid.ini"}"#,
         r#"{"id":3,"frame":0,"jpeg":"AA==","look":"ready","failed":[]}"#,
      ].join("\n") + "\n").unwrap();
      let again = helper.frame(0, 360, true, false);

      assert_eq!(refused, Err("Gone.ini is not a preset file".to_string()));
      assert_eq!(lost, Err(STOPPED.to_string()));
      assert!(again.is_ok_and(|frame| frame.look.is_some_and(|look| look.ready)));
      assert_eq!(requests(&folder)[1], json!({ "look": "/Presets/Vivid.ini" }));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn no_look_takes_effects_off_and_a_new_clip_starts_without_one() {
      let folder = scratch("no_look");
      let renderer = fake_renderer(&folder, &[
         OPENED,
         r#"{"id":2,"look":"Vivid.ini"}"#,
         r#"{"id":3,"look":null}"#,
      ]);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();
      helper.set_look(Some(Path::new("/Presets/Vivid.ini"))).unwrap();
      helper.set_look(None).unwrap();

      fs::remove_file(folder.join("requests")).unwrap();
      fs::write(folder.join("replies"), format!("{OPENED}\n")).unwrap();
      helper.open(&renderer, Path::new("/Clips/B.prismclip")).unwrap();

      assert_eq!(requests(&folder), [json!({ "open": "/Clips/B.prismclip" })]);
      let _ = fs::remove_dir_all(&folder);
   }

   const TINT: &str = r#"{"id":3,"effects":[{"technique":4,"label":"Darken","tooltip":"","file":"Tint.fx","effect":2,"enabled":true,"status":"ready","settings":[{"variable":0,"name":"Amount","label":"Amount","tooltip":"How much darker","text":"","category":"Look","categoryToggle":false,"categoryClosed":false,"units":"","type":"float","control":"slider","value":[0.5],"default":[0.5],"editable":true,"resettable":true,"min":0,"max":1,"step":0.001,"items":[]}]},{"technique":5,"label":"Darken more","file":"Tint.fx","effect":2,"enabled":false,"status":"ready"}]}"#;

   #[test]
   fn the_looks_settings_come_typed_with_one_list_per_effect() {
      let folder = scratch("settings");
      let renderer = fake_renderer(&folder, &[OPENED, r#"{"id":2,"look":"tint.ini"}"#, TINT]);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();
      helper.set_look(Some(Path::new("/Presets/tint.ini"))).unwrap();

      let effects = helper.settings().unwrap();

      assert_eq!(effects.len(), 2);
      assert_eq!((effects[0].label.as_str(), effects[0].file.as_str(), effects[0].enabled), ("Darken", "Tint.fx", true));
      assert_eq!(effects[1].settings, None);

      let amount = &effects[0].settings.as_ref().unwrap()[0];
      assert_eq!((amount.kind.as_str(), amount.control.as_str()), ("float", "slider"));
      assert_eq!((amount.value.clone(), amount.min, amount.max), (vec![0.5], Some(0.0), Some(1.0)));
      assert_eq!(requests(&folder)[2], json!({ "settings": true }));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn switches_and_settings_go_to_the_renderer_as_asked() {
      let folder = scratch("changes");
      let renderer = fake_renderer(&folder, &[
         OPENED,
         r#"{"id":2,"look":"tint.ini"}"#,
         r#"{"id":3}"#,
         r#"{"id":4}"#,
         r#"{"id":5}"#,
         r#"{"id":6}"#,
         r#"{"id":7,"error":"the effect has no setting 9"}"#,
      ]);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();
      helper.set_look(Some(Path::new("/Presets/tint.ini"))).unwrap();

      helper.set_technique(4, false).unwrap();
      helper.change_setting(2, Some(0), Some(vec![0.25])).unwrap();
      helper.change_setting(2, Some(0), None).unwrap();
      helper.change_setting(2, None, None).unwrap();
      let refused = helper.change_setting(2, Some(9), Some(vec![1.0]));

      assert_eq!(refused, Err("the effect has no setting 9".to_string()));
      assert_eq!(requests(&folder)[2..], [
         json!({ "technique": 4, "enabled": false }),
         json!({ "setting": { "effect": 2, "variable": 0, "value": [0.25] } }),
         json!({ "setting": { "effect": 2, "variable": 0, "reset": true } }),
         json!({ "setting": { "effect": 2, "reset": true } }),
         json!({ "setting": { "effect": 2, "variable": 9, "value": [1.0] } }),
      ]);
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn the_catalog_comes_typed_and_an_effect_is_added_by_its_index() {
      let folder = scratch("catalog");
      let renderer = fake_renderer(&folder, &[
         OPENED,
         r#"{"id":2,"look":"tint.ini"}"#,
         r#"{"id":3,"effects":[{"effect":0,"file":"Vibrance.fx","status":"ready","techniques":[{"technique":4,"label":"Vibrance","enabled":true,"blocked":""}]},{"effect":1,"file":"MXAO.fx","status":"skipped","techniques":[]}]}"#,
         r#"{"id":4}"#,
         r#"{"id":5,"error":"there is no effect 9"}"#,
      ]);
      let helper = RenderHelper::default();
      helper.open(&renderer, Path::new("/Clips/A.prismclip")).unwrap();
      helper.set_look(Some(Path::new("/Presets/tint.ini"))).unwrap();

      let catalog = helper.catalog().unwrap();
      helper.add_effect(1).unwrap();
      let refused = helper.add_effect(9);

      assert_eq!(catalog, vec![
         CatalogEffect {
            effect: 0,
            file: "Vibrance.fx".to_string(),
            status: "ready".to_string(),
            problem: None,
            techniques: vec![CatalogTechnique { technique: 4, label: "Vibrance".to_string(), enabled: true, blocked: String::new() }],
         },
         CatalogEffect { effect: 1, file: "MXAO.fx".to_string(), status: "skipped".to_string(), problem: None, techniques: vec![] },
      ]);
      assert_eq!(refused, Err("there is no effect 9".to_string()));
      assert_eq!(requests(&folder)[2..], [json!({ "catalog": true }), json!({ "add": 1 }), json!({ "add": 9 })]);
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn an_empty_look_is_written_into_the_clip_and_set() {
      let folder = scratch("empty_look");
      let clip = folder.join("A.prismclip");
      fs::create_dir_all(&clip).unwrap();
      let renderer = fake_renderer(&folder, &[OPENED, r#"{"id":2,"look":"look.ini"}"#]);
      let helper = RenderHelper::default();
      helper.open(&renderer, &clip).unwrap();

      helper.start_empty_look().unwrap();

      assert_eq!(fs::read_to_string(clip.join(CLIP_LOOK)).unwrap(), "Techniques=\nTechniqueSorting=\n");
      assert_eq!(requests(&folder)[1], json!({ "look": clip.join(CLIP_LOOK).to_string_lossy() }));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn a_look_saved_in_the_clip_is_what_a_renderer_starting_over_takes() {
      let folder = scratch("saved_look");
      let clip = folder.join("A.prismclip");
      fs::create_dir_all(&clip).unwrap();
      let renderer = fake_renderer(&folder, &[OPENED, r#"{"id":2,"look":"tint.ini"}"#, r#"{"id":3}"#]);
      let helper = RenderHelper::default();

      let opened = helper.open(&renderer, &clip).unwrap();
      helper.set_look(Some(Path::new("/Presets/tint.ini"))).unwrap();
      helper.save_in_clip().unwrap();
      let lost = helper.frame(0, 360, true, false);

      fs::remove_file(folder.join("requests")).unwrap();
      fs::write(folder.join("replies"), [
         OPENED,
         r#"{"id":2,"look":"look.ini"}"#,
         r#"{"id":3,"frame":0,"jpeg":"AA==","look":"ready","failed":[]}"#,
      ].join("\n") + "\n").unwrap();
      let again = helper.frame(0, 360, true, false);

      assert!(!opened.saved_look);
      assert_eq!(lost, Err(STOPPED.to_string()));
      assert!(again.is_ok());
      assert_eq!(requests(&folder)[1], json!({ "look": clip.join(CLIP_LOOK).to_string_lossy() }));
      let _ = fs::remove_dir_all(&folder);
   }

   #[test]
   fn a_clip_with_a_look_says_so_and_forgetting_it_removes_it() {
      let folder = scratch("forget_look");
      let clip = folder.join("A.prismclip");
      fs::create_dir_all(&clip).unwrap();
      fs::write(clip.join(CLIP_LOOK), "Techniques=Tint@Tint.fx\n").unwrap();
      let renderer = fake_renderer(&folder, &[OPENED, r#"{"id":2,"look":"look.ini"}"#]);
      let helper = RenderHelper::default();

      let opened = helper.open(&renderer, &clip).unwrap();
      helper.use_saved_look().unwrap();
      helper.forget_saved_look().unwrap();

      assert!(opened.saved_look);
      assert_eq!(requests(&folder)[1], json!({ "look": clip.join(CLIP_LOOK).to_string_lossy() }));
      assert!(!clip.join(CLIP_LOOK).exists());
      assert_eq!(helper.forget_saved_look(), Ok(()));
      let _ = fs::remove_dir_all(&folder);
   }

   /// Runs the real renderer on a real recording:
   /// `PS_TEST_CLIP=<recording.prismclip> PS_TEST_RENDERER=<prismshade-render>
   /// cargo test a_real_recording_previews -- --ignored`, from `launcher/src-tauri`.
   /// With `PS_TEST_PRESET=<preset.ini>` too, a frame goes through that look.
   #[test]
   #[ignore]
   fn a_real_recording_previews() {
      let clip = PathBuf::from(std::env::var("PS_TEST_CLIP").expect("PS_TEST_CLIP"));
      let renderer = PathBuf::from(std::env::var("PS_TEST_RENDERER").expect("PS_TEST_RENDERER"));
      let helper = RenderHelper::default();

      let timeline = helper.open(&renderer, &clip).unwrap();
      let last = helper.frame(timeline.frames - 1, 90, false, false).unwrap();
      let beyond = helper.frame(timeline.frames, 90, false, false);

      assert_eq!(timeline.times.len(), timeline.frames as usize);
      assert!(timeline.times.windows(2).all(|pair| pair[0] < pair[1]));
      assert!(last.picture.starts_with("data:image/jpeg;base64,/9j/"));
      assert!(beyond.is_err_and(|reason| reason.contains("no frame")));

      let Ok(preset) = std::env::var("PS_TEST_PRESET") else {
         return;
      };

      helper.set_look(Some(Path::new(&preset))).unwrap();
      let started = std::time::Instant::now();
      let mut frame = helper.frame(0, 90, true, true).unwrap();

      while !frame.look.as_ref().is_some_and(|look| look.ready) && started.elapsed().as_secs() < 30 {
         std::thread::sleep(std::time::Duration::from_millis(100));
         frame = helper.frame(0, 90, true, true).unwrap();
      }

      let look = frame.look.unwrap();
      println!("look ready after {:?}: failed {:?}, notice {:?}", started.elapsed(), look.failed, look.notice);
      assert!(look.ready);
      assert!(frame.before.is_some_and(|before| before != frame.picture));
   }
}
