use std::sync::Mutex;

use serde::Serialize;
use tauri::{AppHandle, Emitter, Manager};

use crate::loader::{self, PrepareFailure};
use crate::tray;

pub const SESSION_EVENT: &str = "session";

/// One Play attempt, from the checks to Roblox closing. The launcher reports
/// what it observed; the UI owns the wording.
#[derive(Clone, Debug, Default, PartialEq, Serialize)]
#[serde(tag = "phase", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Session {
   #[default]
   Idle,
   Checking,
   Preparing,
   Launching,
   WaitingForRuntime {
      pid: u32,
   },
   /// Roblox handed the launch to its updater; PrismShade waits and starts it again.
   UpdatingRoblox,
   Running {
      pid: u32,
      banner: String,
      hooked: bool,
   },
   Failed {
      failure: Failure,
   },
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(tag = "kind", rename_all = "camelCase", rename_all_fields = "camelCase")]
pub enum Failure {
   RobloxMissing {
      searched: Vec<String>,
   },
   RobloxRunning,
   RuntimeMissing {
      path: String,
   },
   RuntimeStageFailed {
      detail: String,
   },
   LoaderUnavailable {
      detail: String,
   },
   AppManagementDenied {
      app: String,
      output: String,
   },
   RobloxNotWritable {
      app: String,
      output: String,
   },
   PrepareFailed {
      output: String,
   },
   PrepareIncomplete {
      detail: String,
   },
   LaunchFailed {
      detail: String,
   },
   ClosedDuringStartup {
      exit: String,
      runtime_loaded: bool,
      updated: bool,
      log_tail: String,
   },
   RuntimeNotLoaded {
      pid: u32,
      log_tail: String,
   },
   HookNotInstalled {
      pid: u32,
      banner: String,
   },
   RobloxModsFailed {
      detail: String,
   },
   RobloxRestoreFailed {
      detail: String,
   },
   ArchitectureMismatch {
      app: String,
      roblox: Vec<String>,
      runtime: Vec<String>,
   },
   UpdateFollowFailed {
      detail: String,
   },
   PersistenceFailed {
      output: String,
   },
}

impl Failure {
   /// What a loader's `prepare`, `persist` or `unpersist` output says went wrong, as macOS words
   /// it: App Management refusing, plain permissions, or anything else.
   pub fn from_loader_output(app: String, output: String) -> Failure {
      match loader::classify_prepare_failure(&output) {
         PrepareFailure::AppManagementDenied => Failure::AppManagementDenied { app, output },
         PrepareFailure::NotWritable => Failure::RobloxNotWritable { app, output },
         PrepareFailure::Other => Failure::PrepareFailed { output },
      }
   }
}

impl Session {
   /// A Play attempt or a Roblox session started by the launcher is active.
   pub fn is_active(&self) -> bool {
      matches!(
         self,
         Session::Checking
            | Session::Preparing
            | Session::Launching
            | Session::WaitingForRuntime { .. }
            | Session::UpdatingRoblox
            | Session::Running { .. }
      )
   }
}

#[derive(Default)]
pub struct SessionStore {
   current: Mutex<Session>,
}

impl SessionStore {
   pub fn get(&self) -> Session {
      self.current.lock().unwrap().clone()
   }

   /// Starts a Play attempt unless one is already active.
   pub fn begin(&self) -> bool {
      let mut current = self.current.lock().unwrap();

      if current.is_active() {
         return false;
      }

      *current = Session::Checking;
      true
   }

   /// Runs `work` only while no Play attempt or launched Roblox is active,
   /// holding the session so a Play cannot begin halfway through.
   pub fn while_inactive(&self, work: impl FnOnce()) {
      let current = self.current.lock().unwrap();

      if !current.is_active() {
         work();
      }
   }

   /// Replaces the session only while `expected` still holds, so a late
   /// observer cannot overwrite a newer state.
   fn replace_if(&self, expected: impl Fn(&Session) -> bool, next: Session) -> bool {
      let mut current = self.current.lock().unwrap();

      if !expected(&current) {
         return false;
      }

      *current = next;
      true
   }

   fn replace(&self, next: Session) {
      *self.current.lock().unwrap() = next;
   }
}

pub fn set(app: &AppHandle, next: Session) {
   app.state::<SessionStore>().replace(next);
   publish(app);
}

pub fn set_if(app: &AppHandle, expected: impl Fn(&Session) -> bool, next: Session) -> bool {
   let replaced = app.state::<SessionStore>().replace_if(expected, next);

   if replaced {
      publish(app);
   }

   replaced
}

pub fn publish(app: &AppHandle) {
   let session = app.state::<SessionStore>().get();

   tray::show_session(app, &session);
   let _ = app.emit(SESSION_EVENT, &session);
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn begin_refuses_while_a_session_is_active() {
      let store = SessionStore::default();

      assert!(store.begin());
      assert!(!store.begin());

      store.replace(Session::Running {
         pid: 1,
         banner: String::new(),
         hooked: true,
      });
      assert!(!store.begin());

      store.replace(Session::Failed {
         failure: Failure::RobloxRunning,
      });
      assert!(store.begin());
   }

   #[test]
   fn replace_if_keeps_newer_states() {
      let store = SessionStore::default();
      store.replace(Session::Failed {
         failure: Failure::RobloxRunning,
      });

      let replaced = store.replace_if(
         |session| matches!(session, Session::Running { .. }),
         Session::Idle,
      );

      assert!(!replaced);
      assert!(matches!(store.get(), Session::Failed { .. }));
   }

   #[test]
   fn loader_output_becomes_the_failure_macos_describes() {
      let app = "/Applications/Roblox.app".to_string();

      assert!(matches!(
         Failure::from_loader_output(app.clone(), "codesign: Operation not permitted".into()),
         Failure::AppManagementDenied { .. }
      ));
      assert!(matches!(
         Failure::from_loader_output(app.clone(), "mv: Permission denied".into()),
         Failure::RobloxNotWritable { .. }
      ));
      assert!(matches!(
         Failure::from_loader_output(app, "error: something else".into()),
         Failure::PrepareFailed { .. }
      ));
   }

   #[test]
   fn an_update_hand_off_blocks_another_play() {
      let store = SessionStore::default();

      store.replace(Session::UpdatingRoblox);

      assert!(Session::UpdatingRoblox.is_active());
      assert!(!store.begin());
      assert_eq!(
         serde_json::to_value(&Session::UpdatingRoblox).unwrap()["phase"],
         "updatingRoblox"
      );
   }

   #[test]
   fn sessions_serialize_with_camel_case_tags_and_fields() {
      let session = Session::Failed {
         failure: Failure::ClosedDuringStartup {
            exit: "exit status 1".into(),
            runtime_loaded: false,
            updated: true,
            log_tail: String::new(),
         },
      };

      let json = serde_json::to_value(&session).unwrap();

      assert_eq!(json["phase"], "failed");
      assert_eq!(json["failure"]["kind"], "closedDuringStartup");
      assert_eq!(json["failure"]["runtimeLoaded"], false);
      assert_eq!(json["failure"]["logTail"], "");
   }
}
