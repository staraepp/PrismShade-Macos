use std::path::PathBuf;
use std::time::Instant;

use prismshade_games_lib::watchdog::{Watchdog, POLL};

// Watches games started outside the app, such as through the game loader, with the same
// watchdog the app runs. Usage: guard_game <Game executable path>... [--journals <folder>]
fn main() {
   let mut executables: Vec<(PathBuf, String)> = Vec::new();
   let mut journals = PathBuf::from(std::env::var("HOME").unwrap_or_default()).join("Library/Logs/PrismShade/Sessions");
   let mut arguments = std::env::args().skip(1);

   while let Some(argument) = arguments.next() {
      if argument == "--journals" {
         if let Some(folder) = arguments.next() {
            journals = PathBuf::from(folder);
         }
      } else {
         let executable = PathBuf::from(&argument);
         let name = executable.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or(argument);

         executables.push((executable, name));
      }
   }

   if executables.is_empty() {
      eprintln!("usage: guard_game <Game executable path>... [--journals <folder>]");
      std::process::exit(2);
   }

   println!("Guarding {} game(s); journals in {}", executables.len(), journals.display());

   let started = Instant::now();
   let mut guard = Watchdog::default();

   loop {
      std::thread::sleep(POLL);

      for event in guard.tick(started.elapsed().as_secs(), &journals, &executables) {
         println!("{:?}: {}", event.kind, event.message);
      }
   }
}
