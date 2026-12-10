use std::path::{Path, PathBuf};
use std::process::{Command, Output, Stdio};

/// Resolves the loader through `select.sh`, as `tools/psdev` does, so the
/// launcher never names a concrete loader. `$0` is `select.sh` and the
/// remaining arguments are the loader command. See `build/loaders/README.md`.
const RUN_SELECTED_LOADER: &str = r#"source "$0" && exec "$LOADER_SCRIPT" "$@""#;

pub struct Loader {
   select_script: PathBuf,
   roblox_app: PathBuf,
}

pub struct LoaderOutput {
   pub success: bool,
   pub code: Option<i32>,
   pub text: String,
}

/// What a loader exits with for a command it does not implement, such as `persist`.
const UNSUPPORTED_EXIT_CODE: i32 = 3;

impl LoaderOutput {
   pub fn is_unsupported(&self) -> bool {
      self.code == Some(UNSUPPORTED_EXIT_CODE)
   }
}

#[derive(Debug, PartialEq)]
pub enum PrepareFailure {
   AppManagementDenied,
   NotWritable,
   Other,
}

impl Loader {
   pub fn new(loaders_directory: &Path, roblox_app: &Path) -> Self {
      Loader {
         select_script: loaders_directory.join("select.sh"),
         roblox_app: roblox_app.to_path_buf(),
      }
   }

   pub fn describe(&self) -> Result<LoaderOutput, String> {
      self.run("describe")
   }

   /// Exit status zero means the client is ready for this loader. Never
   /// modifies anything.
   pub fn status(&self) -> Result<LoaderOutput, String> {
      self.run("status")
   }

   /// Idempotent. For dyld-insert this re-signs the Roblox bundle in place.
   pub fn prepare(&self) -> Result<LoaderOutput, String> {
      self.run("prepare")
   }

   /// Makes a normal launch of the client load the runtime at `dylib` (ADR 0058). Idempotent.
   /// Refuses while the client is open.
   pub fn persist(&self, dylib: &Path) -> Result<LoaderOutput, String> {
      self.run_with("persist", Some(dylib))
   }

   /// Undoes `persist`. Idempotent. Refuses while the client is open.
   pub fn unpersist(&self) -> Result<LoaderOutput, String> {
      self.run("unpersist")
   }

   /// Exit status zero means a normal launch of the client loads the runtime at `dylib`. Never
   /// modifies anything.
   pub fn persistent_status(&self, dylib: &Path) -> Result<LoaderOutput, String> {
      self.run_with("persistent-status", Some(dylib))
   }

   /// The loader `exec`s into the client, so the spawned process ID is the
   /// Roblox process ID the runtime's load banner reports.
   pub fn launch_command(&self, dylib: &Path) -> Command {
      let mut command = self.command();
      command.arg("launch").arg(dylib);
      command
   }

   fn command(&self) -> Command {
      let mut command = Command::new("/bin/bash");
      command
         .arg("-c")
         .arg(RUN_SELECTED_LOADER)
         .arg(&self.select_script)
         .env("ROBLOX_APP", &self.roblox_app);
      command
   }

   fn run(&self, loader_command: &str) -> Result<LoaderOutput, String> {
      self.run_with(loader_command, None)
   }

   fn run_with(&self, loader_command: &str, argument: Option<&Path>) -> Result<LoaderOutput, String> {
      let mut command = self.command();

      command.arg(loader_command);

      if let Some(argument) = argument {
         command.arg(argument);
      }

      let output = command
         .stdin(Stdio::null())
         .output()
         .map_err(|error| format!("the loader could not be started: {error}"))?;

      Ok(LoaderOutput {
         success: output.status.success(),
         code: output.status.code(),
         text: combined_text(&output),
      })
   }
}

fn combined_text(output: &Output) -> String {
   let stdout = String::from_utf8_lossy(&output.stdout);
   let stderr = String::from_utf8_lossy(&output.stderr);
   let parts: Vec<&str> = [stdout.trim(), stderr.trim()]
      .into_iter()
      .filter(|part| !part.is_empty())
      .collect();

   parts.join("\n")
}

/// macOS App Management refuses changes to another developer's app with
/// EPERM, which codesign and mv report as "Operation not permitted". Plain
/// file permissions refuse with EACCES, "Permission denied".
pub fn classify_prepare_failure(output: &str) -> PrepareFailure {
   let denied_by_app_management = output.contains("Operation not permitted");
   let denied_by_permissions = output.contains("Permission denied");

   if denied_by_app_management {
      PrepareFailure::AppManagementDenied
   } else if denied_by_permissions {
      PrepareFailure::NotWritable
   } else {
      PrepareFailure::Other
   }
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::fs;
   use std::os::unix::fs::PermissionsExt;

   fn fake_loaders(name: &str, loader_body: &str) -> PathBuf {
      let root = std::env::temp_dir().join(format!("prismshade-loader-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);
      fs::create_dir_all(root.join("fake")).unwrap();

      let select = "LOADERS_DIRECTORY=\"$(cd \"$(dirname \"${BASH_SOURCE[0]}\")\" && pwd)\"\n\
                    LOADER_NAME=\"${PS_LOADER:-fake}\"\n\
                    LOADER_SCRIPT=\"$LOADERS_DIRECTORY/$LOADER_NAME/loader.sh\"\n";
      fs::write(root.join("select.sh"), select).unwrap();

      let script = root.join("fake/loader.sh");
      fs::write(&script, format!("#!/bin/bash\n{loader_body}\n")).unwrap();
      fs::set_permissions(&script, fs::Permissions::from_mode(0o755)).unwrap();

      root
   }

   #[test]
   fn status_runs_the_selected_loader_with_the_roblox_app() {
      let root = fake_loaders("status", "echo \"$1 $ROBLOX_APP\"; exit 0");
      let loader = Loader::new(&root, Path::new("/Applications/Roblox.app"));

      let output = loader.status().unwrap();

      assert!(output.success);
      assert_eq!(output.text, "status /Applications/Roblox.app");

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_nonzero_status_means_not_prepared_and_keeps_both_streams() {
      let root = fake_loaders("unprepared", "echo \"not prepared\"; echo \"detail\" >&2; exit 1");
      let loader = Loader::new(&root, Path::new("/Applications/Roblox.app"));

      let output = loader.status().unwrap();

      assert!(!output.success);
      assert_eq!(output.text, "not prepared\ndetail");

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn persist_and_its_status_pass_the_runtime_to_the_loader() {
      let root = fake_loaders("persist", "echo \"$1 $2\"; exit 0");
      let loader = Loader::new(&root, Path::new("/Applications/Roblox.app"));
      let dylib = Path::new("/tmp/Runtime/PrismShade.dylib");

      assert_eq!(loader.persist(dylib).unwrap().text, "persist /tmp/Runtime/PrismShade.dylib");
      assert_eq!(
         loader.persistent_status(dylib).unwrap().text,
         "persistent-status /tmp/Runtime/PrismShade.dylib"
      );
      assert_eq!(loader.unpersist().unwrap().text, "unpersist");

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn a_loader_without_persistent_mode_is_told_apart_from_one_that_says_off() {
      let unsupported = fake_loaders("unsupported", "echo \"unsupported: nothing to do\"; exit 3");
      let off = fake_loaders("off", "echo \"persistent: off\"; exit 1");
      let dylib = Path::new("/tmp/PrismShade.dylib");

      let without = Loader::new(&unsupported, Path::new("/Applications/Roblox.app"))
         .persistent_status(dylib)
         .unwrap();
      let declined = Loader::new(&off, Path::new("/Applications/Roblox.app"))
         .persistent_status(dylib)
         .unwrap();

      assert!(without.is_unsupported() && !without.success);
      assert!(!declined.is_unsupported() && !declined.success);

      fs::remove_dir_all(unsupported).unwrap();
      fs::remove_dir_all(off).unwrap();
   }

   #[test]
   fn launch_passes_the_dylib_to_the_loader() {
      let root = fake_loaders("launch", "printf '%s|' \"$@\"");
      let loader = Loader::new(&root, Path::new("/Applications/Roblox.app"));

      let output = loader
         .launch_command(Path::new("/tmp/PrismShade.dylib"))
         .output()
         .unwrap();

      assert_eq!(String::from_utf8_lossy(&output.stdout), "launch|/tmp/PrismShade.dylib|");

      fs::remove_dir_all(root).unwrap();
   }

   #[test]
   fn prepare_failures_are_classified_by_their_errno_text() {
      let app_management = "/Applications/Roblox.app: replacing existing signature\n\
                            /Applications/Roblox.app: Operation not permitted";
      let permissions = "mv: rename ClientSettings: Permission denied";

      assert_eq!(
         classify_prepare_failure(app_management),
         PrepareFailure::AppManagementDenied
      );
      assert_eq!(classify_prepare_failure(permissions), PrepareFailure::NotWritable);
      assert_eq!(
         classify_prepare_failure("error: something else"),
         PrepareFailure::Other
      );
   }
}
