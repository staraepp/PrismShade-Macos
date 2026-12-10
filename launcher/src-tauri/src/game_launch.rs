use std::fs;
use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant};

use serde::Serialize;
use tauri::AppHandle;

use crate::controls::{self, SessionEvidence};
use crate::game_inspect::{self, Delivery};
use crate::global_log::{GlobalLog, OutputRelay};
use crate::macho;
use crate::paths::Paths;
use crate::runtime;

const POLL_INTERVAL: Duration = Duration::from_millis(250);
// A game launched with the runtime inserted is the loader's own process, so a banner either
// appears quickly or the runtime did not load.
const INSERT_TIMEOUT: Duration = Duration::from_secs(25);
// An attach waits for the game to start, which can include a store launcher's own handover.
const ATTACH_TIMEOUT: Duration = Duration::from_secs(200);
// The banner is written a moment after the loader's last step.
const BANNER_GRACE: Duration = Duration::from_secs(12);
const LOG_TAIL_LINES: usize = 12;
const NEEDS_CONFIRMATION_EXIT: i32 = 3;

type ExitRecord = Arc<Mutex<Option<bool>>>;

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GamePrepare {
   pub success: bool,
   // True when the loader changed nothing because the player has not agreed to a re-sign.
   pub needs_confirmation: bool,
   pub output: String,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GameRun {
   // The game is running after the loader finished or handed over.
   pub started: bool,
   // The runtime's load banner for the game process was seen.
   pub runtime_loaded: bool,
   pub pid: Option<u32>,
   pub detail: String,
}

/// Where the loader finds the inspector: the launcher binary itself answers `--json <game>`.
pub const INSPECT_FLAG: &str = "--json";

pub fn prepare(app: &AppHandle, game: &Path, confirmed_resign: bool) -> Result<GamePrepare, String> {
   let paths = Paths::resolve(app)?;
   let mut command = loader_command(&paths.loaders, game, None)?;

   command.arg("prepare").stdin(Stdio::null());

   if confirmed_resign {
      command.env("PS_CONFIRM_RESIGN", "1");
   }

   let output = command
      .output()
      .map_err(|error| format!("the game loader could not be started: {error}"))?;
   let text = combined_text(&output.stdout, &output.stderr);

   if let Ok(mut log) = GlobalLog::open(&paths.global_log) {
      log.section(&format!("Prepare game {}", game.display()));
      log.text(&text);
   }

   Ok(GamePrepare {
      success: output.status.success(),
      needs_confirmation: output.status.code() == Some(NEEDS_CONFIRMATION_EXIT),
      output: text,
   })
}

pub fn launch(app: &AppHandle, game: &Path, handoff_env: Option<&str>) -> Result<GameRun, String> {
   let paths = Paths::resolve(app)?;
   let report = game_inspect::inspect(game)?;
   let bundled = runtime::bundled(&paths.bundled_runtime);

   if !bundled.available {
      return Err(format!(
         "the PrismShade runtime is missing at {}",
         bundled.path.display()
      ));
   }

   if !macho::can_load(&report.architectures, &bundled.architectures) {
      return Err(format!(
         "{} runs as {} and the PrismShade runtime is {}, so it cannot load into it.",
         report.name,
         report.architectures.join(" and "),
         bundled.architectures.join(" and ")
      ));
   }

   let dylib = runtime::stage(&bundled.path, &paths.staged_runtime)?;
   let pid_file = std::env::temp_dir().join(format!("prismshade-game-pid-{}", std::process::id()));
   let _ = fs::remove_file(&pid_file);

   let mut log = GlobalLog::open(&paths.global_log).ok();
   let mut command = loader_command(&paths.loaders, game, handoff_env)?;
   command
      .arg("launch")
      .arg(&dylib)
      .env("PS_CLIENT_PID_FILE", &pid_file)
      .stdin(Stdio::null())
      // The game gets its own process group so it outlives the launcher.
      .process_group(0);

   // The game's output goes to a file of its own that is cleaned into the global log as it grows.
   let (relay, output_handles) = match log.as_ref().map(|log| OutputRelay::start(log.path())) {
      Some(Ok((relay, stdout, stderr))) => (Some(relay), Some((stdout, stderr))),
      _ => (None, None),
   };

   match output_handles {
      Some((stdout, stderr)) => command.stdout(stdout).stderr(stderr),
      None => command.stdout(Stdio::null()).stderr(Stdio::null()),
   };

   if let Some(log) = log.as_mut() {
      log.section(&format!("Launch game {}", game.display()));
      log.text(&format!(
         "delivery {:?}\nruntime {}",
         report.delivery,
         dylib.display()
      ));
   }

   let log_path = log.as_ref().map(|log| log.path().to_path_buf());
   let mut scene = SessionEvidence::before_launch(&paths.session_journals);
   let mut child = match command.spawn() {
      Ok(child) => child,
      Err(error) => {
         if let Some(relay) = relay {
            relay.finish();
         }

         return Err(format!("the game loader could not be started: {error}"));
      }
   };
   let loader_pid = child.id();
   let exit: ExitRecord = Arc::default();

   {
      let exit = exit.clone();

      thread::spawn(move || {
         let succeeded = child.wait().map(|status| status.success()).unwrap_or(false);

         // What the game printed last is in the global log before anything reads its tail.
         if let Some(relay) = relay {
            relay.finish();
         }

         *exit.lock().unwrap() = Some(succeeded);
      });
   }

   let attaches = matches!(
      report.delivery,
      Delivery::DebuggerAttach | Delivery::ResignThenAttach
   );
   let timeout = if attaches { ATTACH_TIMEOUT } else { INSERT_TIMEOUT };
   let started = Instant::now();
   let mut exited_at: Option<Instant> = None;

   let run = loop {
      let game_pid = if attaches {
         read_pid(&pid_file)
      } else {
         Some(loader_pid)
      };

      if let Some(pid) = game_pid {
         scene.follow(pid);

         if controls::read_controls(scene.poll(), pid).banner.is_some() {
            break GameRun {
               started: true,
               runtime_loaded: true,
               pid: Some(pid),
               detail: "The runtime is loaded into the game.".to_string(),
            };
         }
      }

      let loader_result = *exit.lock().unwrap();

      if let Some(succeeded) = loader_result {
         let since_exit = *exited_at.get_or_insert_with(Instant::now);

         // An insert-launched game is the loader process, so its exit is the game closing. An
         // attach loader exits once the runtime is loaded, and the banner follows.
         let finished = !succeeded || !attaches || since_exit.elapsed() >= BANNER_GRACE;

         if finished {
            break GameRun {
               started: attaches && succeeded,
               runtime_loaded: false,
               pid: game_pid,
               detail: failure_detail(attaches, succeeded, log_path.as_deref()),
            };
         }
      }

      if started.elapsed() >= timeout {
         break GameRun {
            started: !attaches,
            runtime_loaded: false,
            pid: game_pid,
            detail: if attaches {
               "The game did not open in time, or the runtime could not attach to it.".to_string()
            } else {
               "The game started, but the runtime's load banner never appeared.".to_string()
            },
         };
      }

      thread::sleep(POLL_INTERVAL);
   };

   let _ = fs::remove_file(&pid_file);

   if let Some(log) = log.as_mut() {
      log.section("Game result");
      log.text(&format!("{run:?}"));
   }

   Ok(run)
}

fn failure_detail(attaches: bool, succeeded: bool, log_path: Option<&Path>) -> String {
   let tail = log_path
      .and_then(|path| fs::read_to_string(path).ok())
      .map(|text| controls::last_lines(&text, LOG_TAIL_LINES))
      .unwrap_or_default();

   let headline = match (attaches, succeeded) {
      (true, true) => "The loader finished, but the runtime did not announce itself in the game.",
      (true, false) => "The loader could not attach to the game.",
      (false, _) => "The game closed before the runtime announced itself.",
   };

   if tail.is_empty() {
      headline.to_string()
   } else {
      format!("{headline}\n{tail}")
   }
}

fn read_pid(file: &Path) -> Option<u32> {
   fs::read_to_string(file).ok()?.trim().parse().ok()
}

fn loader_command(loaders: &Path, game: &Path, handoff_env: Option<&str>) -> Result<Command, String> {
   let script: PathBuf = loaders.join("game").join("loader.sh");

   if !script.is_file() {
      return Err(format!("the game loader is missing at {}", script.display()));
   }

   let inspector =
      std::env::current_exe().map_err(|error| format!("the launcher could not find itself: {error}"))?;
   let mut command = Command::new("/bin/bash");

   command
      .arg(&script)
      .env("PS_GAME_APP", game)
      .env("PS_INSPECT_BIN", inspector);

   if let Some(name) = handoff_env.filter(|name| is_environment_name(name)) {
      command.env("PS_HANDOFF_ENV", name);
   }

   Ok(command)
}

/// The name of a variable a store launcher hands to the game it starts. Only the name is passed
/// on, so it is held to the characters such names are made of.
pub fn is_environment_name(name: &str) -> bool {
   let mut characters = name.chars();
   let starts_well = characters
      .next()
      .is_some_and(|first| first.is_ascii_alphabetic() || first == '_');

   starts_well && characters.all(|character| character.is_ascii_alphanumeric() || character == '_')
}

fn combined_text(stdout: &[u8], stderr: &[u8]) -> String {
   let stdout = String::from_utf8_lossy(stdout);
   let stderr = String::from_utf8_lossy(stderr);
   let parts: Vec<&str> = [stdout.trim(), stderr.trim()]
      .into_iter()
      .filter(|part| !part.is_empty())
      .collect();

   parts.join("\n")
}

/// Answers the loader's `--json <game>` call without starting the launcher's window.
pub fn answer_inspection_request(arguments: &[String]) -> Option<i32> {
   let [flag, game] = arguments else {
      return None;
   };

   if flag != INSPECT_FLAG {
      return None;
   }

   Some(match game_inspect::inspect(Path::new(game)) {
      Ok(report) => {
         println!("{}", serde_json::to_string_pretty(&report).unwrap_or_default());
         0
      }
      Err(error) => {
         eprintln!("{game}: {error}");
         1
      }
   })
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn environment_names_are_plain_identifiers() {
      assert!(is_environment_name("EALaunchCode"));
      assert!(is_environment_name("_STEAM_APP_1"));
      assert!(!is_environment_name(""));
      assert!(!is_environment_name("1ABC"));
      assert!(!is_environment_name("A B"));
      assert!(!is_environment_name("A=1"));
      assert!(!is_environment_name("A;rm"));
   }

   #[test]
   fn only_the_loaders_exact_call_is_an_inspection_request() {
      let call = |parts: &[&str]| {
         answer_inspection_request(&parts.iter().map(|part| part.to_string()).collect::<Vec<_>>())
      };

      assert_eq!(call(&[]), None);
      assert_eq!(call(&["--json"]), None);
      assert_eq!(call(&["--other", "/Applications/X.app"]), None);
      assert_eq!(call(&["--json", "/nonexistent/Nothing.app"]), Some(1));
   }
}
