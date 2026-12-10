use std::os::unix::process::CommandExt;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::{Duration, Instant, SystemTime};

use tauri::{AppHandle, Manager};

use crate::controls::{self, AppendedText, SessionEvidence};
use crate::discord_presence;
use crate::effect_packs;
use crate::game_looks;
use crate::join::Join;
use crate::global_log::{GlobalLog, OutputRelay};
use crate::loader::Loader;
use crate::macho;
use crate::paths::Paths;
use crate::persistence;
use crate::presets;
use crate::roblox::{self, RobloxInstall};
use crate::roblox_overlay::{self, ApplyError};
use crate::roblox_settings;
use crate::runtime;
use crate::session::{self, Failure, Session, SessionStore};
use crate::shaders;
use crate::tray;
use crate::update_handoff;

// The same windows `build/dev-run.sh` gives the load banner and the hook.
const BANNER_TIMEOUT: Duration = Duration::from_secs(30);
const HOOK_TIMEOUT: Duration = Duration::from_secs(15);
const POLL_INTERVAL: Duration = Duration::from_millis(250);
const LOG_TAIL_LINES: usize = 30;
// Allows for file times that are coarser than the launch clock.
const ROBLOX_LOG_MARGIN: Duration = Duration::from_secs(2);

type ExitRecord = Arc<Mutex<Option<String>>>;

enum Wait<T> {
   Found(T),
   Exited(String),
   TimedOut,
}

/// What one Play asks for.
#[derive(Clone)]
pub struct PlayRequest {
   pub hide_after_launch: bool,
   pub show_on_discord: bool,
   // None opens Roblox's home page.
   pub join: Option<Join>,
}

/// Starts a Play attempt on its own thread. Progress and the outcome arrive
/// as session events.
pub fn start(app: AppHandle, request: PlayRequest) -> Result<(), String> {
   // Checked first, so a bad link never starts an attempt.
   let link = request.join.as_ref().map(Join::link).transpose()?;

   if !app.state::<SessionStore>().begin() {
      return Err("PrismShade is already starting Roblox.".to_string());
   }

   session::publish(&app);

   thread::spawn(move || {
      if let Err(failure) = play(&app, &request, link, true) {
         session::set(&app, Session::Failed { failure });
      }
   });

   Ok(())
}

// `follow_updates` is off for the Play that follows an update, so a Roblox that hands over again
// ends as it would have before instead of looping.
fn play(app: &AppHandle, request: &PlayRequest, link: Option<String>, follow_updates: bool) -> Result<(), Failure> {
   let paths = Paths::resolve(app).map_err(|detail| Failure::LaunchFailed { detail })?;
   let candidates = roblox::candidate_apps(paths.home.as_deref());
   let install = roblox::find_install(&candidates).ok_or_else(|| Failure::RobloxMissing {
      searched: candidates.iter().map(|app| app.display().to_string()).collect(),
   })?;

   if roblox::is_running() {
      return Err(Failure::RobloxRunning);
   }

   let bundled = runtime::bundled(&paths.bundled_runtime);

   if !bundled.available {
      return Err(Failure::RuntimeMissing {
         path: bundled.path.display().to_string(),
      });
   }

   // Checked before anything is prepared: re-signing a Roblox the runtime can
   // never load into would change it for nothing.
   if !macho::can_load(&install.architectures, &bundled.architectures) {
      return Err(Failure::ArchitectureMismatch {
         app: install.app.display().to_string(),
         roblox: install.architectures.clone(),
         runtime: bundled.architectures.clone(),
      });
   }

   let dylib = runtime::stage(&bundled.path, &paths.staged_runtime)
      .map_err(|detail| Failure::RuntimeStageFailed { detail })?;
   let mut log = GlobalLog::open(&paths.global_log).ok();
   let loader = Loader::new(&paths.loaders, &install.app);
   let status = loader
      .status()
      .map_err(|detail| Failure::LoaderUnavailable { detail })?;

   write_log(&mut log, "Play", &play_summary(&install, &dylib, &status.text, request.join.as_ref()));

   // Roblox is closed here, so packs the Shaders folder lost can come back before
   // the runtime looks for them. A pack that cannot be pulled is only logged.
   let repairs = effect_packs::repair(&paths.effect_folders());

   if !repairs.is_empty() {
      write_log(&mut log, "Shaders", &effect_packs::repair_summary(&repairs));
   }

   // Roblox is closed here, so ReShade.ini can change before the runtime reads
   // it. A failure only means effects stay where the old search paths point.
   match shaders::adopt(&paths.reshade, &paths.shaders) {
      Ok(true) => write_log(&mut log, "Shaders", "ReShade.ini now searches the Shaders folder"),
      Ok(false) => {}
      Err(detail) => write_log(&mut log, "Shaders", &format!("left as it was: {detail}")),
   }

   if !status.success {
      session::set(app, Session::Preparing);
      prepare(&loader, &install, &mut log)?;
   }

   if persistence::is_wanted(&paths.persistent_mode) {
      set_up_persistence_again(app, &loader, &dylib, &mut log);
   }

   let has_mods = roblox_overlay::apply(&paths.roblox_mods, &paths.cursors, &install.app, &paths.roblox_data)
      .map_err(|error| match error {
         ApplyError::Restore(detail) => Failure::RobloxRestoreFailed { detail },
         ApplyError::Apply(detail) => Failure::RobloxModsFailed { detail },
      })?;

   if has_mods {
      write_log(
         &mut log,
         "Roblox mods",
         "applied for this session; restored when Roblox quits",
      );
   }

   let presence = (request.show_on_discord && discord_presence::is_available()).then(|| PresenceRequest {
      logs: paths.roblox_logs.clone(),
      preset: presets::active_name(&paths.reshade),
   });

   let looks = paths.game_looks.is_file().then(|| LooksRequest {
      logs: paths.roblox_logs.clone(),
      reshade: paths.reshade.clone(),
      looks_file: paths.game_looks.clone(),
      return_file: paths.game_look_return.clone(),
   });

   let join = link.map(|link| JoinLink {
      roblox_app: install.app.clone(),
      link,
   });

   let environment = roblox_settings::load(&paths.roblox_mods).flags.runtime_environment();

   if !environment.is_empty() {
      write_log(
         &mut log,
         "Ray traced reflections",
         "on for this Play: the runtime records what the game draws and traces reflections into it where the screen has no answer",
      );
   }

   let follow = follow_updates.then(|| UpdateFollow {
      request: request.clone(),
      roblox_logs: paths.roblox_logs.clone(),
      global_log: paths.global_log.clone(),
   });

   session::set(app, Session::Launching);
   launch(
      app,
      &loader,
      &dylib,
      &paths.session_journals,
      join.as_ref(),
      &mut log,
      request.hide_after_launch,
      &paths.roblox_mods,
      presence,
      looks,
      &environment,
      follow,
   )
}

// What the Play that Roblox handed to its updater needs to start again afterwards.
struct UpdateFollow {
   request: PlayRequest,
   roblox_logs: PathBuf,
   global_log: PathBuf,
}

// A game or server that opens once the Roblox a Play starts is up.
struct JoinLink {
   roblox_app: PathBuf,
   link: String,
}

// What Discord presence needs to follow the Roblox a Play starts.
struct PresenceRequest {
   logs: PathBuf,
   preset: Option<String>,
}

// What game looks need to follow the Roblox a Play starts (ADR 0065).
struct LooksRequest {
   logs: PathBuf,
   reshade: PathBuf,
   looks_file: PathBuf,
   return_file: PathBuf,
}

fn play_summary(install: &RobloxInstall, dylib: &Path, status: &str, join: Option<&Join>) -> String {
   format!(
      "Roblox {} at {}\nruntime {}\nloader status: {status}\nopens: {}",
      install.version.as_deref().unwrap_or("(unknown version)"),
      install.app.display(),
      dylib.display(),
      join.map_or("Roblox home page".to_string(), Join::describe)
   )
}

// Persistent mode is wanted, so a Roblox update that removed it is undone now, while Roblox is
// closed. A Play that cannot set it up goes on without it and says so in the log.
fn set_up_persistence_again(app: &AppHandle, loader: &Loader, dylib: &Path, log: &mut Option<GlobalLog>) {
   let holds = loader.persistent_status(dylib).is_ok_and(|output| output.success);

   if holds {
      return;
   }

   session::set(app, Session::Preparing);

   let text = match loader.persist(dylib) {
      Ok(output) if output.success => format!("set up again for this Roblox\n{}", output.text),
      Ok(output) => format!("not set up again; this Play goes on without it\n{}", output.text),
      Err(detail) => format!("not set up again; this Play goes on without it\n{detail}"),
   };

   write_log(log, "Persistent mode", &text);
}

fn prepare(loader: &Loader, install: &RobloxInstall, log: &mut Option<GlobalLog>) -> Result<(), Failure> {
   let output = loader
      .prepare()
      .map_err(|detail| Failure::LoaderUnavailable { detail })?;

   write_log(log, "Prepare", &output.text);

   if !output.success {
      return Err(Failure::from_loader_output(install.app.display().to_string(), output.text));
   }

   // A bundle seal that codesign refuses leaves the original signature in
   // place without failing every step, so the result is checked again.
   let after = loader
      .status()
      .map_err(|detail| Failure::LoaderUnavailable { detail })?;

   write_log(log, "Status after prepare", &after.text);

   if !after.success {
      return Err(Failure::PrepareIncomplete { detail: after.text });
   }

   Ok(())
}

fn launch(
   app: &AppHandle,
   loader: &Loader,
   dylib: &Path,
   session_journals: &Path,
   join: Option<&JoinLink>,
   log: &mut Option<GlobalLog>,
   hide_after_launch: bool,
   mods_folder: &Path,
   presence: Option<PresenceRequest>,
   looks: Option<LooksRequest>,
   environment: &[(&'static str, &'static str)],
   follow: Option<UpdateFollow>,
) -> Result<(), Failure> {
   let mut scene = SessionEvidence::before_launch(session_journals);
   let log_path: Option<PathBuf> = log.as_ref().map(|log| log.path().to_path_buf());
   let mut roblox_output = log_path.as_deref().map(AppendedText::from_current_end);
   let mut command = loader.launch_command(dylib);
   command.envs(environment.iter().copied());
   let launched = SystemTime::now() - ROBLOX_LOG_MARGIN;

   // Roblox gets its own process group so it outlives the launcher.
   command.stdin(Stdio::null()).process_group(0);

   // Roblox's output goes to a file of its own that is cleaned into the global log as it grows.
   let (relay, output_handles) = match log_path.as_deref().map(OutputRelay::start) {
      Some(Ok((relay, stdout, stderr))) => (Some(relay), Some((stdout, stderr))),
      _ => (None, None),
   };

   match output_handles {
      Some((stdout, stderr)) => command.stdout(stdout).stderr(stderr),
      None => command.stdout(Stdio::null()).stderr(Stdio::null()),
   };

   let mut child = match command.spawn() {
      Ok(child) => child,
      Err(error) => {
         let mut detail = format!("the loader could not be started: {error}");

         if let Some(relay) = relay {
            relay.finish();
         }

         if let Err(restore) = roblox_overlay::revert(mods_folder) {
            detail.push_str(&format!("\nThe Roblox changes stay until the next Play puts them back: {restore}"));
         }

         return Err(Failure::LaunchFailed { detail });
      }
   };
   let pid = child.id();

   scene.follow(pid);
   let exit: ExitRecord = Arc::default();
   // Set before the exit is recorded, so a Play that sees the exit also sees the hand-off.
   let handed_to_updater = Arc::new(AtomicBool::new(false));

   write_log(log, "Launch", &format!("Roblox pid {pid}"));

   {
      let exit = exit.clone();
      let handed_to_updater = handed_to_updater.clone();
      let app = app.clone();
      let mods_folder = mods_folder.to_path_buf();
      let exit_log = log_path.clone();
      let started = Instant::now();

      thread::spawn(move || {
         let outcome = child.wait();
         let lasted = started.elapsed();
         let exited_cleanly = outcome.as_ref().is_ok_and(|status| status.success());
         let description = match outcome {
            Ok(status) => status.to_string(),
            Err(error) => format!("unknown ({error})"),
         };

         // What Roblox printed last is in the global log before anything reads its tail.
         if let Some(relay) = relay {
            relay.finish();
         }

         if let Some(path) = &exit_log {
            record_exit(path, pid, &description, lasted);
         }

         // Roblox mods last one session, so Roblox opened any other way
         // stays as installed.
         let _ = roblox_overlay::revert(&mods_folder);

         let follow = follow.filter(|follow| {
            update_handoff::could_be_handoff(exited_cleanly, lasted)
               && update_handoff::installer_seen(&follow.roblox_logs, launched)
         });

         handed_to_updater.store(follow.is_some(), Ordering::SeqCst);
         *exit.lock().unwrap() = Some(description);

         match follow {
            Some(follow) => {
               session::set(&app, Session::UpdatingRoblox);
               follow_update(&app, follow);
            }
            None => {
               session::set_if(&app, |session| is_hooked_session(session, pid), Session::Idle);
            }
         }
      });
   }

   if let Some(LooksRequest { logs, reshade, looks_file, return_file }) = looks {
      let exit = exit.clone();

      thread::spawn(move || {
         game_looks::follow(&logs, launched, &reshade, &looks_file, &return_file, || exit.lock().unwrap().is_none());
      });
   }

   if let Some(PresenceRequest { logs, preset }) = presence {
      let exit = exit.clone();

      thread::spawn(move || {
         discord_presence::follow(&logs, launched, preset, || exit.lock().unwrap().is_none());
      });
   }

   session::set(app, Session::WaitingForRuntime { pid });

   let banner = match wait_for(BANNER_TIMEOUT, &exit, || {
      controls::read_controls(scene.poll(), pid).banner
   }) {
      Wait::Found(banner) => banner,
      Wait::Exited(_) if handed_to_updater.load(Ordering::SeqCst) => return Ok(()),
      Wait::Exited(exit) => return Err(closed_during_startup(loader, exit, false, &mut roblox_output)),
      Wait::TimedOut => {
         return Err(Failure::RuntimeNotLoaded {
            pid,
            log_tail: tail(&mut roblox_output),
         })
      }
   };

   // The update follow-up owns the session once Roblox has handed over.
   session::set_if(
      app,
      |session| !matches!(session, Session::UpdatingRoblox),
      Session::Running {
         pid,
         banner: banner.clone(),
         hooked: false,
      },
   );

   let hook = wait_for(HOOK_TIMEOUT, &exit, || {
      controls::read_controls(scene.poll(), pid).hooked.then_some(())
   });

   match hook {
      Wait::Found(()) => {}
      Wait::Exited(_) if handed_to_updater.load(Ordering::SeqCst) => return Ok(()),
      Wait::Exited(exit) => return Err(closed_during_startup(loader, exit, true, &mut roblox_output)),
      Wait::TimedOut => return Err(Failure::HookNotInstalled { pid, banner }),
   }

   session::set_if(
      app,
      |session| !matches!(session, Session::UpdatingRoblox),
      Session::Running {
         pid,
         banner,
         hooked: true,
      },
   );

   // The exit observer only ends hooked sessions, so an exit that landed
   // between the hook control and the line above is caught here.
   if exit.lock().unwrap().is_some() {
      session::set_if(app, |session| is_hooked_session(session, pid), Session::Idle);
      return Ok(());
   }

   // Sent once the runtime is in, so the game opens in this Roblox. Roblox
   // stays open on its home page when the link can't be sent.
   if let Some(JoinLink { roblox_app, link }) = join {
      let outcome = match roblox::open_link(roblox_app, pid, link) {
         Ok(()) => "sent to Roblox".to_string(),
         Err(detail) => format!("not sent: {detail}"),
      };

      write_log(log, "Join", &outcome);
   }

   // A Roblox that ended meanwhile, to an update or otherwise, leaves nothing to hide the window for.
   if exit.lock().unwrap().is_some() {
      return Ok(());
   }

   if hide_after_launch {
      tray::hide_to_menu_bar(app);
   }

   Ok(())
}

/// Roblox passed the launch to its updater. Waits for the update, closes the Roblox the updater
/// opens, which has none of what the loader prepared, and starts it again the way the Play asked.
fn follow_update(app: &AppHandle, follow: UpdateFollow) {
   let mut log = GlobalLog::open(&follow.global_log).ok();

   write_log(
      &mut log,
      "Roblox update",
      "Roblox handed this launch to its updater. PrismShade waits for the update, closes the copy the updater opens, and starts Roblox again with PrismShade.",
   );

   if let Err(detail) = wait_out_update(&mut log) {
      write_log(&mut log, "Roblox update", &detail);
      session::set(app, Session::Failed { failure: Failure::UpdateFollowFailed { detail } });
      return;
   }

   let request = follow.request;
   let link = match request.join.as_ref().map(Join::link).transpose() {
      Ok(link) => link,
      Err(detail) => {
         session::set(app, Session::Failed { failure: Failure::LaunchFailed { detail } });
         return;
      }
   };

   session::set(app, Session::Checking);

   if let Err(failure) = play(app, &request, link, false) {
      session::set(app, Session::Failed { failure });
   }
}

fn wait_out_update(log: &mut Option<GlobalLog>) -> Result<(), String> {
   let finished = update_handoff::wait_until(update_handoff::UPDATE_TIMEOUT, || !update_handoff::installer_running());

   if !finished {
      return Err("Roblox's updater was still running after 10 minutes.".to_string());
   }

   write_log(log, "Roblox update", "the updater finished");

   // The updater opens the new Roblox a moment after it finishes.
   if update_handoff::wait_until(update_handoff::REOPEN_TIMEOUT, roblox::is_running) {
      write_log(log, "Roblox update", "the updater opened Roblox; PrismShade closes that copy");
      roblox::quit_running()?;

      thread::sleep(update_handoff::SETTLE);

      if roblox::is_running() {
         roblox::quit_running()?;
      }
   } else {
      write_log(log, "Roblox update", "the updater did not open Roblox");
   }

   Ok(())
}

fn is_hooked_session(session: &Session, pid: u32) -> bool {
   matches!(session, Session::Running { pid: running, hooked: true, .. } if *running == pid)
}

fn wait_for<T>(timeout: Duration, exit: &ExitRecord, mut probe: impl FnMut() -> Option<T>) -> Wait<T> {
   let deadline = Instant::now() + timeout;

   loop {
      if let Some(found) = probe() {
         return Wait::Found(found);
      }

      let exited = exit.lock().unwrap().clone();

      if let Some(description) = exited {
         // The runtime's diagnostics are written asynchronously, so a control
         // can land just before the process is reaped.
         return match probe() {
            Some(found) => Wait::Found(found),
            None => Wait::Exited(description),
         };
      }

      if Instant::now() >= deadline {
         return Wait::TimedOut;
      }

      thread::sleep(POLL_INTERVAL);
   }
}

fn closed_during_startup(
   loader: &Loader,
   exit: String,
   runtime_loaded: bool,
   roblox_output: &mut Option<AppendedText>,
) -> Failure {
   // Roblox's updater replaces the bundle with its original signature, so a
   // client that no longer reports as prepared was most likely updated.
   let updated = loader.status().map(|status| !status.success).unwrap_or(false);

   Failure::ClosedDuringStartup {
      exit,
      runtime_loaded,
      updated,
      log_tail: tail(roblox_output),
   }
}

fn tail(roblox_output: &mut Option<AppendedText>) -> String {
   roblox_output
      .as_mut()
      .map(|output| controls::last_lines(output.poll(), LOG_TAIL_LINES))
      .unwrap_or_default()
}

/// Says in the launch log how Roblox ended: a signal is a crash, exit status 0 a normal quit.
/// Roblox's own logs only say so when it got far enough to write them.
fn record_exit(path: &Path, pid: u32, description: &str, lasted: Duration) {
   if let Ok(mut log) = GlobalLog::open(path) {
      log.section("Roblox exited");
      log.text(&exit_text(pid, description, lasted));
   }
}

fn exit_text(pid: u32, description: &str, lasted: Duration) -> String {
   format!("Roblox pid {pid}: {description} after {} s", lasted.as_secs())
}

fn write_log(log: &mut Option<GlobalLog>, title: &str, text: &str) {
   if let Some(log) = log.as_mut() {
      log.section(title);
      log.text(text);
   }
}

#[cfg(test)]
mod tests {
   use super::*;

   fn exited(description: &str) -> ExitRecord {
      Arc::new(Mutex::new(Some(description.to_string())))
   }

   #[test]
   fn the_exit_text_tells_a_crash_from_a_quit() {
      assert_eq!(
         exit_text(2210, "signal: 11 (SIGSEGV)", Duration::from_millis(2600)),
         "Roblox pid 2210: signal: 11 (SIGSEGV) after 2 s"
      );
      assert_eq!(
         exit_text(2210, "exit status: 0", Duration::from_secs(630)),
         "Roblox pid 2210: exit status: 0 after 630 s"
      );
   }

   #[test]
   fn the_exit_is_added_to_the_global_log() {
      let folder = std::env::temp_dir().join(format!("prismshade-exit-{}", std::process::id()));
      let path = folder.join("global.log");
      let _ = std::fs::remove_dir_all(&folder);

      record_exit(&path, 77, "signal: 6 (SIGABRT)", Duration::from_secs(4));

      let written = std::fs::read_to_string(&path).unwrap();

      assert!(written.contains("Z launcher Roblox exited\n"));
      assert!(written.contains("Z launcher   Roblox pid 77: signal: 6 (SIGABRT) after 4 s\n"));

      std::fs::remove_dir_all(&folder).unwrap();
   }

   #[test]
   fn wait_returns_what_the_probe_finds() {
      let exit = ExitRecord::default();
      let result = wait_for(Duration::ZERO, &exit, || Some(7));

      assert!(matches!(result, Wait::Found(7)));
   }

   #[test]
   fn wait_times_out_while_roblox_runs() {
      let exit = ExitRecord::default();
      let mut probes = 0;
      let result = wait_for(Duration::ZERO, &exit, || {
         probes += 1;
         None::<()>
      });

      assert!(matches!(result, Wait::TimedOut));
      assert_eq!(probes, 1);
   }

   #[test]
   fn wait_reports_an_exit_the_probe_never_saw() {
      let exit = exited("exit status: 1");
      let result = wait_for(Duration::from_secs(30), &exit, || None::<()>);

      assert!(matches!(result, Wait::Exited(description) if description == "exit status: 1"));
   }

   // The runtime's diagnostics are written asynchronously, so its control can
   // land just before Roblox is reaped.
   #[test]
   fn wait_prefers_a_control_that_landed_before_the_exit() {
      let exit = exited("exit status: 0");
      let mut probes = 0;
      let result = wait_for(Duration::from_secs(30), &exit, || {
         probes += 1;
         (probes == 2).then_some("banner")
      });

      assert!(matches!(result, Wait::Found("banner")));
   }

   #[test]
   fn an_exit_ends_only_the_hooked_session_of_that_pid() {
      let running = |pid, hooked| Session::Running {
         pid,
         banner: String::new(),
         hooked,
      };

      assert!(is_hooked_session(&running(5, true), 5));
      assert!(!is_hooked_session(&running(5, false), 5));
      assert!(!is_hooked_session(&running(6, true), 5));
      assert!(!is_hooked_session(&Session::WaitingForRuntime { pid: 5 }, 5));
   }
}
