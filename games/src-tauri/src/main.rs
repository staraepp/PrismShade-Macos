fn main() {
   let arguments: Vec<String> = std::env::args().skip(1).collect();

   // The game loader asks this binary for an inspection, so the window stays closed.
   if let Some(code) = prismshade_launcher_lib::game_launch::answer_inspection_request(&arguments) {
      std::process::exit(code);
   }

   prismshade_games_lib::run();
}
