use std::path::Path;
use std::process::ExitCode;

use prismshade_launcher_lib::game_inspect::{self, GameReport, Severity, Verdict};

fn print_report(report: &GameReport) {
   let verdict = match report.verdict {
      Verdict::Ready => "ready",
      Verdict::Caution => "proceed with caution",
      Verdict::Blocked => "blocked",
   };

   println!("{} ({})", report.name, report.bundle_path.display());
   println!("  verdict:        {verdict}");
   println!("  load method:    {:?}", report.delivery);
   println!(
      "  signature:      {:?}, hardened runtime {}",
      report.signature.kind, report.signature.hardened_runtime
   );
   println!("  architectures:  {}", report.architectures.join(", "));
   println!("  graphics:       {:?}", report.clues.graphics);
   println!("  engines:        {}", report.clues.engines.join(", "));
   println!("  entitlements:   {:?}", report.entitlements);

   if report.requires_confirmation {
      println!("  needs your confirmation before PrismShade changes the game");
   }

   for warning in &report.warnings {
      let label = match warning.severity {
         Severity::Info => "note",
         Severity::Caution => "CAUTION",
         Severity::Blocked => "BLOCKED",
      };

      println!("  [{label}] {}", warning.message);
   }
}

fn main() -> ExitCode {
   let arguments: Vec<String> = std::env::args().skip(1).collect();
   let as_json = arguments.iter().any(|argument| argument == "--json");
   let apps: Vec<&String> = arguments
      .iter()
      .filter(|argument| *argument != "--json")
      .collect();

   if apps.is_empty() {
      eprintln!("usage: inspect_game [--json] <Game.app>...");

      return ExitCode::from(2);
   }

   let mut failed = false;

   for app in apps {
      match game_inspect::inspect(Path::new(app)) {
         Ok(report) if as_json => println!("{}", serde_json::to_string_pretty(&report).unwrap_or_default()),
         Ok(report) => print_report(&report),
         Err(error) => {
            eprintln!("{app}: {error}");
            failed = true;
         }
      }
   }

   ExitCode::from(u8::from(failed))
}
