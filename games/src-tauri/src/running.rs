use std::path::Path;
use std::process::Command;

/// Whether a process started from this executable is running, from `ps` output. The command
/// column holds the executable path followed by its arguments.
pub fn is_running(ps_commands: &str, executable: &Path) -> bool {
   let executable = executable.to_string_lossy();

   ps_commands.lines().any(|line| {
      let command = line.trim();

      command == executable
         || command
            .strip_prefix(executable.as_ref())
            .is_some_and(|rest| rest.starts_with(' '))
   })
}

pub fn process_commands() -> String {
   Command::new("/bin/ps")
      .args(["-axo", "command="])
      .output()
      .map(|output| String::from_utf8_lossy(&output.stdout).to_string())
      .unwrap_or_default()
}

#[cfg(test)]
mod tests {
   use super::*;

   #[test]
   fn finds_the_executable_with_or_without_arguments() {
      let executable = Path::new("/Applications/The Game.app/Contents/MacOS/Game");
      let processes = "/sbin/launchd\n/Applications/The Game.app/Contents/MacOS/Game -fullscreen\n";

      assert!(is_running(processes, executable));
      assert!(is_running("/Applications/The Game.app/Contents/MacOS/Game\n", executable));
   }

   #[test]
   fn a_longer_name_or_another_bundle_does_not_match() {
      let executable = Path::new("/Applications/The Game.app/Contents/MacOS/Game");
      let processes = "/Applications/The Game.app/Contents/MacOS/GameHelper\n/Applications/Other.app/Contents/MacOS/Game\n";

      assert!(!is_running(processes, executable));
   }
}
