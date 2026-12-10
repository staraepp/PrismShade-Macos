use std::collections::BTreeSet;
use std::fs;
use std::io::Cursor;
use std::path::{Path, PathBuf};
use std::process::Command;

use serde::Serialize;

use crate::macho;

// Everything here only reads: it never launches the game or edits the bundle. The checks work
// from the code signature, the entitlements, the Mach-O headers and the file names inside the
// bundle, so what they report are clues about a game and never proof of how it renders.

const MAXIMUM_ENTRIES_SCANNED: usize = 40_000;
const MAXIMUM_BINARIES_LINKED_CHECKED: usize = 24;
const HARDENED_RUNTIME_FLAG: u32 = 0x10000;

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum SignatureKind {
   AdHoc,
   DeveloperId,
   MacAppStore,
   Apple,
   Other,
   Unsigned,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Signature {
   pub kind: SignatureKind,
   pub hardened_runtime: bool,
   pub team_identifier: Option<String>,
   pub authority: Option<String>,
}

#[derive(Clone, Copy, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Entitlements {
   pub get_task_allow: bool,
   pub allow_dyld_environment_variables: bool,
   pub disable_library_validation: bool,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Graphics {
   Metal,
   OpenGl,
   MoltenVk,
   TranslatedWindows,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Store {
   Steam,
   EaApp,
   BattleNet,
   EpicOnlineServices,
}

#[derive(Clone, Debug, Default, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Clues {
   pub graphics: Vec<Graphics>,
   pub engines: Vec<String>,
   pub anti_cheat: Vec<String>,
   pub stores: Vec<Store>,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, PartialOrd, Ord, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Severity {
   Info,
   Caution,
   Blocked,
}

#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Verdict {
   Ready,
   Caution,
   Blocked,
}

/// How the runtime would get into the game, given what the inspection found.
#[derive(Clone, Copy, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum Delivery {
   /// The game keeps `DYLD_INSERT_LIBRARIES`, so it launches with the runtime inserted.
   DyldInsert,
   /// A debugger attaches to the running game and loads the runtime.
   DebuggerAttach,
   /// The game is re-signed ad hoc first, then launched with the runtime inserted.
   ResignThenInsert,
   /// The game is re-signed ad hoc first, then a debugger attaches.
   ResignThenAttach,
   Unavailable,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Warning {
   pub code: &'static str,
   pub severity: Severity,
   pub message: String,
   pub requires_confirmation: bool,
}

#[derive(Clone, Debug, PartialEq, Eq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct GameReport {
   pub name: String,
   pub bundle_id: Option<String>,
   pub bundle_path: PathBuf,
   pub executable: PathBuf,
   pub architectures: Vec<String>,
   pub signature: Signature,
   pub entitlements: Entitlements,
   pub clues: Clues,
   pub mac_app_store_receipt: bool,
   pub quarantined: bool,
   pub verdict: Verdict,
   pub delivery: Delivery,
   pub requires_confirmation: bool,
   pub warnings: Vec<Warning>,
}

/// What the inspection found, before any judgement of it.
#[derive(Clone, Debug)]
pub struct Facts {
   pub bundle_id: Option<String>,
   pub system_location: bool,
   pub architectures: Vec<String>,
   pub signature: Signature,
   pub entitlements: Entitlements,
   pub clues: Clues,
   pub mac_app_store_receipt: bool,
   pub quarantined: bool,
}

/// Reads `codesign -dvv` output, which codesign writes to standard error.
pub fn parse_signature(codesign_output: &str) -> Signature {
   let mut signature = Signature {
      kind: SignatureKind::Other,
      hardened_runtime: false,
      team_identifier: None,
      authority: None,
   };

   if codesign_output.contains("not signed at all") {
      signature.kind = SignatureKind::Unsigned;

      return signature;
   }

   let mut is_ad_hoc = false;

   for line in codesign_output.lines().map(str::trim) {
      if line == "Signature=adhoc" {
         is_ad_hoc = true;
      } else if let Some(value) = line.strip_prefix("Authority=") {
         signature.authority.get_or_insert_with(|| value.to_string());
      } else if let Some(value) = line.strip_prefix("TeamIdentifier=") {
         if value != "not set" {
            signature.team_identifier = Some(value.to_string());
         }
      } else if line.starts_with("CodeDirectory") {
         signature.hardened_runtime = code_directory_flags(line) & HARDENED_RUNTIME_FLAG != 0;
      }
   }

   signature.kind = match (is_ad_hoc, signature.authority.as_deref()) {
      (true, _) => SignatureKind::AdHoc,
      (false, Some(authority)) => kind_of_authority(authority),
      (false, None) => SignatureKind::Other,
   };

   signature
}

fn code_directory_flags(line: &str) -> u32 {
   let Some((_, after)) = line.split_once("flags=0x") else {
      return 0;
   };

   let digits: String = after.chars().take_while(char::is_ascii_hexdigit).collect();

   u32::from_str_radix(&digits, 16).unwrap_or_default()
}

fn kind_of_authority(authority: &str) -> SignatureKind {
   if authority.starts_with("Developer ID Application") {
      SignatureKind::DeveloperId
   } else if authority.starts_with("Apple Mac OS Application Signing")
      || authority.starts_with("3rd Party Mac Developer Application")
   {
      SignatureKind::MacAppStore
   } else if authority == "Software Signing" {
      SignatureKind::Apple
   } else {
      SignatureKind::Other
   }
}

/// Reads the XML property list `codesign -d --entitlements :-` prints. No output means the game
/// has no entitlements.
pub fn parse_entitlements(xml: &[u8]) -> Entitlements {
   let Ok(plist::Value::Dictionary(dictionary)) = plist::Value::from_reader(Cursor::new(xml)) else {
      return Entitlements::default();
   };

   let flag = |key: &str| {
      dictionary
         .get(key)
         .and_then(plist::Value::as_boolean)
         .unwrap_or(false)
   };

   Entitlements {
      get_task_allow: flag("com.apple.security.get-task-allow"),
      allow_dyld_environment_variables: flag("com.apple.security.cs.allow-dyld-environment-variables"),
      disable_library_validation: flag("com.apple.security.cs.disable-library-validation"),
   }
}

/// The libraries `otool -L` lists, lowercased, without the version notes.
pub fn parse_linked_libraries(otool_output: &str) -> Vec<String> {
   otool_output
      .lines()
      .skip(1)
      .filter_map(|line| {
         let path = line.trim().split(" (compatibility").next()?.trim();

         (!path.is_empty()).then(|| path.to_lowercase())
      })
      .collect()
}

const NAMED_ANTI_CHEATS: [(&str, &str); 8] = [
   ("easyanticheat", "Easy Anti-Cheat"),
   ("battleye", "BattlEye"),
   ("xigncode", "XIGNCODE3"),
   ("nprotect", "nProtect GameGuard"),
   ("gameguard", "nProtect GameGuard"),
   ("punkbuster", "PunkBuster"),
   ("faceit", "FACEIT Anti-Cheat"),
   ("ricochet", "Ricochet"),
];

const GENERIC_ANTI_CHEAT_FRAGMENTS: [&str; 3] = ["anticheat", "anti-cheat", "anti_cheat"];

/// The anti-cheat a lowercased file name belongs to. A specific name wins; any other file that
/// calls itself an anti-cheat is still one.
fn anti_cheat_named_by(name: &str) -> Option<&'static str> {
   let named = NAMED_ANTI_CHEATS.iter().find(|(fragment, _)| name.contains(fragment));

   if let Some((_, anti_cheat_name)) = named {
      return Some(anti_cheat_name);
   }

   GENERIC_ANTI_CHEAT_FRAGMENTS
      .iter()
      .any(|fragment| name.contains(fragment))
      .then_some("an anti-cheat")
}

/// Sorts the lowercased file names found in a bundle and the libraries its binaries link into
/// what they hint at. A hint never proves anything: a game can link a library it never uses.
pub fn find_clues(names: &[String], linked_libraries: &[String]) -> Clues {
   let mut graphics = BTreeSet::new();
   let mut engines = BTreeSet::new();
   let mut anti_cheat = BTreeSet::new();
   let mut stores = BTreeSet::new();

   for library in linked_libraries {
      if library.contains("metal.framework") || library.contains("metalkit.framework") {
         graphics.insert(Graphics::Metal);
      }

      if library.contains("opengl.framework") {
         graphics.insert(Graphics::OpenGl);
      }
   }

   for name in names {
      if name.contains("moltenvk") || name.starts_with("libvulkan") {
         graphics.insert(Graphics::MoltenVk);
      }

      let is_wine = name == "wine" || name.starts_with("wine64") || name.starts_with("wineserver");

      if is_wine || name.contains("d3dmetal") {
         graphics.insert(Graphics::TranslatedWindows);
      }

      if name.starts_with("unityplayer") || name.starts_with("gameassembly") {
         engines.insert("Unity".to_string());
      }

      if name.starts_with("ue4") || name.starts_with("ue5") || name.starts_with("unrealengine") {
         engines.insert("Unreal Engine".to_string());
      }

      if name.contains("godot") {
         engines.insert("Godot".to_string());
      }

      if let Some(anti_cheat_name) = anti_cheat_named_by(name) {
         anti_cheat.insert(anti_cheat_name.to_string());
      }

      if name.starts_with("libsteam_api") || name == "steam_appid.txt" {
         stores.insert(Store::Steam);
      }

      if name.contains("eossdk") {
         stores.insert(Store::EpicOnlineServices);
      }
   }

   Clues {
      graphics: graphics.into_iter().collect(),
      engines: engines.into_iter().collect(),
      anti_cheat: anti_cheat.into_iter().collect(),
      stores: stores.into_iter().collect(),
   }
}

fn bundle_id_store(bundle_id: Option<&str>) -> Option<Store> {
   let lowered = bundle_id?.to_lowercase();

   if lowered.starts_with("com.ea.") || lowered.starts_with("com.electronicarts.") {
      Some(Store::EaApp)
   } else if lowered.starts_with("com.blizzard.") {
      Some(Store::BattleNet)
   } else {
      None
   }
}

fn store_name(store: Store) -> &'static str {
   match store {
      Store::Steam => "Steam",
      Store::EaApp => "EA app",
      Store::BattleNet => "Battle.net",
      Store::EpicOnlineServices => "Epic Online Services",
   }
}

fn warning(code: &'static str, severity: Severity, message: impl Into<String>) -> Warning {
   Warning {
      code,
      severity,
      message: message.into(),
      requires_confirmation: false,
   }
}

fn describe_signature(signature: &Signature) -> String {
   let how = match signature.kind {
      SignatureKind::DeveloperId => "signed by its developer",
      SignatureKind::Other => "signed with a certificate PrismShade does not recognise",
      SignatureKind::Unsigned => "not signed",
      _ => "signed",
   };

   if signature.hardened_runtime {
      format!("{how}, with the hardened runtime, which stops other code loading into the game")
   } else {
      how.to_string()
   }
}

fn environment_survives(facts: &Facts) -> bool {
   let entitlements = facts.entitlements;
   let hardened_with_consent =
      entitlements.allow_dyld_environment_variables && entitlements.disable_library_validation;

   !facts.signature.hardened_runtime || hardened_with_consent
}

fn blocking_warnings(facts: &Facts) -> Vec<Warning> {
   let mut warnings = Vec::new();

   if facts.mac_app_store_receipt || facts.signature.kind == SignatureKind::MacAppStore {
      warnings.push(warning(
         "mac-app-store",
         Severity::Blocked,
         "This is a Mac App Store app. Those are sandboxed and sealed by Apple, so PrismShade cannot load into them.",
      ));
   }

   if facts.signature.kind == SignatureKind::Apple || facts.system_location {
      warnings.push(warning(
         "apple-app",
         Severity::Blocked,
         "This is a macOS system app. macOS protects those, so PrismShade cannot load into them.",
      ));
   }

   for name in &facts.clues.anti_cheat {
      warnings.push(warning(
         "anti-cheat",
         Severity::Blocked,
         format!("This game ships {name}, an anti-cheat. PrismShade does not load into games that use one."),
      ));
   }

   warnings
}

fn graphics_warnings(facts: &Facts) -> Vec<Warning> {
   let graphics = &facts.clues.graphics;
   let has = |wanted: Graphics| graphics.contains(&wanted);
   let mut warnings = Vec::new();

   if has(Graphics::TranslatedWindows) {
      warnings.push(warning(
         "translated-windows",
         Severity::Caution,
         "This looks like a Windows game running through a translation layer. Its passes and depth differ from a native Metal game, so expect colour effects to work first and depth effects to need work.",
      ));
   } else if has(Graphics::MoltenVk) {
      warnings.push(warning(
         "moltenvk",
         Severity::Caution,
         "This game appears to draw through Vulkan on top of Metal (MoltenVK). PrismShade can only hook the Metal layer, and depth may not be readable.",
      ));
   }

   if graphics.is_empty() {
      warnings.push(warning(
         "graphics-unknown",
         Severity::Caution,
         "PrismShade could not tell how this game draws. It only works on games that present through Metal.",
      ));
   } else if !has(Graphics::Metal) && !has(Graphics::MoltenVk) && !has(Graphics::TranslatedWindows) {
      warnings.push(warning(
         "opengl-only",
         Severity::Caution,
         "Only OpenGL was found in this game. PrismShade draws through Metal, so it most likely cannot process this game.",
      ));
   }

   warnings
}

fn store_warnings(facts: &Facts, handoff: Option<Store>) -> Vec<Warning> {
   let mut warnings = Vec::new();

   if let Some(store) = handoff {
      let message = if facts.entitlements.get_task_allow {
         format!(
            "The {} starts this game, and it hands the game over to a new process that drops anything inserted at launch. PrismShade loads after the hand-over by attaching a debugger, which needs Xcode's command-line tools.",
            store_name(store)
         )
      } else {
         format!(
            "The {} starts this game, and it hands the game over to a new process that drops anything inserted at launch. This game does not allow a debugger to attach, so PrismShade would have to re-sign it first.",
            store_name(store)
         )
      };

      warnings.push(warning("store-handoff", Severity::Caution, message));
   }

   if facts.clues.stores.contains(&Store::Steam) {
      warnings.push(warning(
         "steam",
         Severity::Caution,
         "This game uses Steam. Some Steam games check their own files or restart themselves through Steam, which can drop PrismShade or refuse a re-signed game.",
      ));
   }

   if facts.clues.stores.contains(&Store::EpicOnlineServices) {
      warnings.push(warning(
         "online-services",
         Severity::Caution,
         "This game links Epic Online Services, so it may have online features. Only use PrismShade offline.",
      ));
   }

   warnings
}

fn delivery_for(facts: &Facts, handoff: Option<Store>, blocked: bool) -> Delivery {
   if blocked {
      return Delivery::Unavailable;
   }

   let can_attach = facts.entitlements.get_task_allow;

   if handoff.is_some() {
      return if can_attach {
         Delivery::DebuggerAttach
      } else {
         Delivery::ResignThenAttach
      };
   }

   if environment_survives(facts) {
      Delivery::DyldInsert
   } else {
      Delivery::ResignThenInsert
   }
}

/// Judges the facts: a verdict, how the runtime would get in, and every warning to show.
pub fn assess(facts: &Facts) -> (Verdict, Delivery, Vec<Warning>) {
   let mut warnings = vec![warning(
      "single-player-only",
      Severity::Info,
      "PrismShade is for single-player games. Do not use it in online or competitive games; they can ban modified clients.",
   )];

   let blocking = blocking_warnings(facts);
   let blocked = !blocking.is_empty();
   let handoff = bundle_id_store(facts.bundle_id.as_deref());
   let delivery = delivery_for(facts, handoff, blocked);
   let needs_resign = matches!(delivery, Delivery::ResignThenInsert | Delivery::ResignThenAttach);

   warnings.extend(blocking);

   if !blocked {
      match facts.signature.kind {
         SignatureKind::AdHoc if !facts.signature.hardened_runtime => warnings.push(warning(
            "ad-hoc",
            Severity::Info,
            "This game is ad-hoc signed, so PrismShade can usually load into it without changing the game.",
         )),
         SignatureKind::AdHoc => {}
         _ => {
            let mut not_ad_hoc = warning(
               "not-ad-hoc",
               Severity::Caution,
               format!(
                  "Hey, this game isn't ad-hoc signed, so proceed with caution. It is {}.",
                  describe_signature(&facts.signature)
               ),
            );

            if needs_resign {
               not_ad_hoc.message.push_str(
                  " To load into it, PrismShade has to re-sign it ad hoc, which replaces the developer's signature and can break updates, store checks and saved logins. Re-signing only happens after you confirm.",
               );
               not_ad_hoc.requires_confirmation = true;
            }

            warnings.push(not_ad_hoc);
         }
      }

      if facts.signature.kind == SignatureKind::AdHoc && facts.signature.hardened_runtime && needs_resign {
         let mut hardened = warning(
            "hardened-runtime",
            Severity::Caution,
            "This game is ad-hoc signed but still uses the hardened runtime, which stops anything being inserted. PrismShade would have to re-sign it without the hardened runtime.",
         );

         hardened.requires_confirmation = true;
         warnings.push(hardened);
      }

      warnings.extend(graphics_warnings(facts));
      warnings.extend(store_warnings(facts, handoff));
   }

   if !blocked && facts.architectures.iter().all(|name| name == "x86_64") && !facts.architectures.is_empty() {
      warnings.push(warning(
         "intel-only",
         Severity::Caution,
         "This game is built for Intel only, so it runs under Rosetta and PrismShade has to load its Intel half.",
      ));
   }

   for engine in &facts.clues.engines {
      warnings.push(warning(
         "engine",
         Severity::Info,
         format!("This looks like a {engine} game. Engines differ in how they use depth, so colour effects are the safe start."),
      ));
   }

   if facts.quarantined {
      warnings.push(warning(
         "quarantine",
         Severity::Info,
         "macOS still marks this game as downloaded. It may ask you to approve it the first time it opens.",
      ));
   }

   if !blocked {
      warnings.push(warning(
         "depth-effects",
         Severity::Info,
         "On a game PrismShade has no profile for, expect colour effects such as grading, sharpening and bloom. Depth effects such as reflections, ambient occlusion and depth of field need the game's depth worked out first.",
      ));
   }

   let worst = warnings
      .iter()
      .map(|entry| entry.severity)
      .max()
      .unwrap_or(Severity::Info);

   let verdict = match worst {
      Severity::Blocked => Verdict::Blocked,
      Severity::Caution => Verdict::Caution,
      Severity::Info => Verdict::Ready,
   };

   (verdict, delivery, warnings)
}

fn run(program: &str, arguments: &[&str], target: &Path) -> Option<std::process::Output> {
   Command::new(program).args(arguments).arg(target).output().ok()
}

fn text_of(output: &std::process::Output) -> String {
   format!(
      "{}{}",
      String::from_utf8_lossy(&output.stderr),
      String::from_utf8_lossy(&output.stdout)
   )
}

fn collect_names(directory: &Path, depth: usize, names: &mut Vec<String>, budget: &mut usize) {
   let Ok(entries) = fs::read_dir(directory) else {
      return;
   };

   for entry in entries.flatten() {
      if *budget == 0 {
         return;
      }

      *budget -= 1;

      names.push(entry.file_name().to_string_lossy().to_lowercase());

      let is_directory = entry.file_type().map(|kind| kind.is_dir()).unwrap_or(false);

      if is_directory && depth > 1 {
         collect_names(&entry.path(), depth - 1, names, budget);
      }
   }
}

// The binaries whose linked libraries say how the game draws: the executable, then the dynamic
// libraries and framework binaries beside it, which is where engines such as Unity keep Metal.
fn binaries_to_check(contents: &Path, executable: &Path) -> Vec<PathBuf> {
   let mut binaries = vec![executable.to_path_buf()];
   let frameworks = contents.join("Frameworks");

   if let Ok(entries) = fs::read_dir(&frameworks) {
      for entry in entries.flatten() {
         let path = entry.path();
         let name = entry.file_name().to_string_lossy().to_string();

         if name.ends_with(".dylib") {
            binaries.push(path);
         } else if let Some(stem) = name.strip_suffix(".framework") {
            binaries.push(path.join(stem));
         }
      }
   }

   binaries.truncate(MAXIMUM_BINARIES_LINKED_CHECKED);
   binaries
}

fn string_key(info: &plist::Dictionary, key: &str) -> Option<String> {
   info
      .get(key)
      .and_then(plist::Value::as_string)
      .map(str::to_string)
}

/// Inspects a game bundle without launching it or changing anything in it.
pub fn inspect(app: &Path) -> Result<GameReport, String> {
   let contents = app.join("Contents");
   let info_path = contents.join("Info.plist");

   if !info_path.is_file() {
      return Err(format!(
         "{} is not an app bundle: it has no Contents/Info.plist",
         app.display()
      ));
   }

   let info = plist::Value::from_file(&info_path)
      .ok()
      .and_then(plist::Value::into_dictionary)
      .ok_or_else(|| format!("{} could not be read", info_path.display()))?;

   let executable_name = string_key(&info, "CFBundleExecutable")
      .ok_or_else(|| "the app's Info.plist names no executable".to_string())?;

   let executable = contents.join("MacOS").join(&executable_name);
   let bundle_id = string_key(&info, "CFBundleIdentifier");

   let name = string_key(&info, "CFBundleDisplayName")
      .or_else(|| string_key(&info, "CFBundleName"))
      .unwrap_or(executable_name);

   let signature_output = run("codesign", &["-dvv"], app).ok_or("codesign could not run")?;
   let entitlements_output = run("codesign", &["-d", "--entitlements", ":-"], app);

   let signature = parse_signature(&text_of(&signature_output));

   let entitlements = entitlements_output
      .as_ref()
      .map(|output| parse_entitlements(&output.stdout))
      .unwrap_or_default();

   let mut names = Vec::new();
   let mut budget = MAXIMUM_ENTRIES_SCANNED;

   collect_names(&contents, 1, &mut names, &mut budget);

   for (folder, depth) in [
      ("MacOS", 3),
      ("Frameworks", 3),
      ("PlugIns", 3),
      ("SharedSupport", 3),
      ("Resources", 2),
   ] {
      collect_names(&contents.join(folder), depth, &mut names, &mut budget);
   }

   let mut linked = Vec::new();

   for binary in binaries_to_check(&contents, &executable) {
      if let Some(output) = run("otool", &["-L"], &binary) {
         linked.extend(parse_linked_libraries(&String::from_utf8_lossy(&output.stdout)));
      }
   }

   let mut clues = find_clues(&names, &linked);

   if let Some(store) = bundle_id_store(bundle_id.as_deref()) {
      if !clues.stores.contains(&store) {
         clues.stores.push(store);
         clues.stores.sort();
      }
   }

   let facts = Facts {
      bundle_id: bundle_id.clone(),
      system_location: app.starts_with("/System"),
      architectures: macho::architectures(&executable),
      signature: signature.clone(),
      entitlements,
      clues: clues.clone(),
      mac_app_store_receipt: contents.join("_MASReceipt").exists(),
      quarantined: run("xattr", &["-p", "com.apple.quarantine"], app)
         .map(|output| output.status.success())
         .unwrap_or(false),
   };

   let (verdict, delivery, warnings) = assess(&facts);

   Ok(GameReport {
      name,
      bundle_id,
      bundle_path: app.to_path_buf(),
      executable,
      architectures: facts.architectures,
      signature,
      entitlements,
      clues,
      mac_app_store_receipt: facts.mac_app_store_receipt,
      quarantined: facts.quarantined,
      verdict,
      delivery,
      requires_confirmation: warnings.iter().any(|entry| entry.requires_confirmation),
      warnings,
   })
}

#[cfg(test)]
mod tests {
   use super::*;

   const AD_HOC_OUTPUT: &str = "Executable=/Applications/Roblox.app/Contents/MacOS/RobloxPlayer\n\
      Identifier=com.roblox.RobloxPlayer\n\
      CodeDirectory v=20400 size=224784 flags=0x2(adhoc) hashes=7014+7 location=embedded\n\
      Signature=adhoc\n\
      TeamIdentifier=not set\n";

   const DEVELOPER_ID_OUTPUT: &str = "Executable=/Applications/Game.app/Contents/MacOS/Game\n\
      CodeDirectory v=20500 size=9000 flags=0x10000(runtime) hashes=270+7 location=embedded\n\
      Authority=Developer ID Application: Studio Ltd (ABCDE12345)\n\
      Authority=Developer ID Certification Authority\n\
      Authority=Apple Root CA\n\
      TeamIdentifier=ABCDE12345\n";

   fn names(list: &[&str]) -> Vec<String> {
      list.iter().map(|name| name.to_string()).collect()
   }

   fn ad_hoc_facts() -> Facts {
      Facts {
         bundle_id: Some("com.studio.game".to_string()),
         system_location: false,
         architectures: names(&["arm64"]),
         signature: parse_signature(AD_HOC_OUTPUT),
         entitlements: Entitlements::default(),
         clues: Clues {
            graphics: vec![Graphics::Metal],
            ..Clues::default()
         },
         mac_app_store_receipt: false,
         quarantined: false,
      }
   }

   fn developer_id_facts() -> Facts {
      Facts {
         signature: parse_signature(DEVELOPER_ID_OUTPUT),
         ..ad_hoc_facts()
      }
   }

   fn codes(warnings: &[Warning]) -> Vec<&'static str> {
      warnings.iter().map(|entry| entry.code).collect()
   }

   #[test]
   fn an_ad_hoc_signature_has_no_hardened_runtime_or_team() {
      let signature = parse_signature(AD_HOC_OUTPUT);

      assert_eq!(signature.kind, SignatureKind::AdHoc);
      assert!(!signature.hardened_runtime);
      assert_eq!(signature.team_identifier, None);
   }

   #[test]
   fn a_developer_id_signature_reads_its_runtime_flag_and_team() {
      let signature = parse_signature(DEVELOPER_ID_OUTPUT);

      assert_eq!(signature.kind, SignatureKind::DeveloperId);
      assert!(signature.hardened_runtime);
      assert_eq!(signature.team_identifier.as_deref(), Some("ABCDE12345"));
      assert_eq!(
         signature.authority.as_deref(),
         Some("Developer ID Application: Studio Ltd (ABCDE12345)")
      );
   }

   #[test]
   fn store_system_and_unsigned_signatures_are_told_apart() {
      let store = "Authority=Apple Mac OS Application Signing\nTeamIdentifier=XYZ\n";
      let system = "Authority=Software Signing\nAuthority=Apple Code Signing Certification Authority\n";
      let none = "/Applications/Game.app: code object is not signed at all\n";

      assert_eq!(parse_signature(store).kind, SignatureKind::MacAppStore);
      assert_eq!(parse_signature(system).kind, SignatureKind::Apple);
      assert_eq!(parse_signature(none).kind, SignatureKind::Unsigned);
   }

   #[test]
   fn entitlements_read_only_the_three_that_decide_loading() {
      let xml = br#"<?xml version="1.0" encoding="UTF-8"?>
         <plist version="1.0"><dict>
         <key>com.apple.security.get-task-allow</key><true/>
         <key>com.apple.security.cs.allow-dyld-environment-variables</key><false/>
         <key>com.apple.security.device.camera</key><true/>
         </dict></plist>"#;

      let entitlements = parse_entitlements(xml);

      assert!(entitlements.get_task_allow);
      assert!(!entitlements.allow_dyld_environment_variables);
      assert!(!entitlements.disable_library_validation);
      assert_eq!(parse_entitlements(b""), Entitlements::default());
   }

   #[test]
   fn linked_libraries_drop_their_version_notes() {
      let output = "/Apps/G.app/Contents/MacOS/G:\n\t/System/Library/Frameworks/Metal.framework/Versions/A/Metal (compatibility version 1.0.0, current version 1.0.0)\n\t/usr/lib/libSystem.B.dylib (compatibility version 1.0.0)\n";

      assert_eq!(
         parse_linked_libraries(output),
         names(&[
            "/system/library/frameworks/metal.framework/versions/a/metal",
            "/usr/lib/libsystem.b.dylib"
         ])
      );
   }

   #[test]
   fn clues_name_the_engine_graphics_anti_cheat_and_store() {
      let clues = find_clues(
         &names(&[
            "unityplayer.dylib",
            "libmoltenvk.dylib",
            "easyanticheat_bootstrapper",
            "libsteam_api.dylib",
         ]),
         &names(&["/system/library/frameworks/metal.framework/versions/a/metal"]),
      );

      assert_eq!(clues.graphics, vec![Graphics::Metal, Graphics::MoltenVk]);
      assert_eq!(clues.engines, names(&["Unity"]));
      assert_eq!(clues.anti_cheat, names(&["Easy Anti-Cheat"]));
      assert_eq!(clues.stores, vec![Store::Steam]);
   }

   #[test]
   fn more_anti_cheats_are_named_and_unnamed_ones_are_still_found() {
      let clues = find_clues(
         &names(&["punkbuster.dylib", "faceitclient", "ricochet_driver", "my_anti_cheat_helper", "easyanticheat_setup"]),
         &[],
      );

      assert_eq!(
         clues.anti_cheat,
         names(&["Easy Anti-Cheat", "FACEIT Anti-Cheat", "PunkBuster", "Ricochet", "an anti-cheat"])
      );
      assert!(find_clues(&names(&["anticheatless_game_data", "libsteam_api.dylib"]), &[]).anti_cheat.len() == 1);
      assert!(find_clues(&names(&["unityplayer.dylib", "data.assets"]), &[]).anti_cheat.is_empty());
   }

   #[test]
   fn an_ad_hoc_metal_game_is_ready_and_loads_by_insertion() {
      let (verdict, delivery, warnings) = assess(&ad_hoc_facts());

      assert_eq!(verdict, Verdict::Ready);
      assert_eq!(delivery, Delivery::DyldInsert);
      assert!(codes(&warnings).contains(&"ad-hoc"));
      assert!(!codes(&warnings).contains(&"not-ad-hoc"));
      assert!(warnings.iter().all(|entry| !entry.requires_confirmation));
   }

   #[test]
   fn a_hardened_developer_id_game_says_proceed_with_caution_and_asks_before_re_signing() {
      let (verdict, delivery, warnings) = assess(&developer_id_facts());
      let not_ad_hoc = warnings.iter().find(|entry| entry.code == "not-ad-hoc").unwrap();

      assert_eq!(verdict, Verdict::Caution);
      assert_eq!(delivery, Delivery::ResignThenInsert);
      assert!(not_ad_hoc
         .message
         .contains("isn't ad-hoc signed, so proceed with caution"));
      assert!(not_ad_hoc.requires_confirmation);
   }

   #[test]
   fn a_hardened_ad_hoc_game_is_not_called_ready_to_load() {
      let mut facts = ad_hoc_facts();
      facts.signature.hardened_runtime = true;

      let (verdict, delivery, warnings) = assess(&facts);

      assert_eq!(verdict, Verdict::Caution);
      assert_eq!(delivery, Delivery::ResignThenInsert);
      assert!(!codes(&warnings).contains(&"ad-hoc"));
      assert!(codes(&warnings).contains(&"hardened-runtime"));
   }

   #[test]
   fn a_hardened_game_that_allows_insertion_needs_no_re_sign() {
      let mut facts = developer_id_facts();

      facts.entitlements.allow_dyld_environment_variables = true;
      facts.entitlements.disable_library_validation = true;

      let (verdict, delivery, warnings) = assess(&facts);

      assert_eq!(verdict, Verdict::Caution);
      assert_eq!(delivery, Delivery::DyldInsert);
      assert!(warnings.iter().all(|entry| !entry.requires_confirmation));
   }

   #[test]
   fn anti_cheat_store_and_system_apps_are_blocked() {
      let mut anti_cheat = ad_hoc_facts();
      anti_cheat.clues.anti_cheat = names(&["BattlEye"]);

      let mut store = ad_hoc_facts();
      store.mac_app_store_receipt = true;

      let mut system = ad_hoc_facts();
      system.system_location = true;

      for facts in [anti_cheat, store, system] {
         let (verdict, delivery, _) = assess(&facts);

         assert_eq!(verdict, Verdict::Blocked);
         assert_eq!(delivery, Delivery::Unavailable);
      }
   }

   #[test]
   fn a_launcher_hand_over_needs_a_debugger_attach() {
      let mut facts = ad_hoc_facts();
      facts.bundle_id = Some("com.ea.thesims4".to_string());
      facts.entitlements.get_task_allow = true;

      let (verdict, delivery, warnings) = assess(&facts);

      assert_eq!(verdict, Verdict::Caution);
      assert_eq!(delivery, Delivery::DebuggerAttach);
      assert!(codes(&warnings).contains(&"store-handoff"));

      facts.entitlements.get_task_allow = false;

      assert_eq!(assess(&facts).1, Delivery::ResignThenAttach);
   }

   #[test]
   fn graphics_that_are_not_plain_metal_say_so() {
      let mut opengl = ad_hoc_facts();
      opengl.clues.graphics = vec![Graphics::OpenGl];

      let mut unknown = ad_hoc_facts();
      unknown.clues.graphics = Vec::new();

      let mut translated = ad_hoc_facts();
      translated.clues.graphics = vec![Graphics::Metal, Graphics::TranslatedWindows];

      assert!(codes(&assess(&opengl).2).contains(&"opengl-only"));
      assert!(codes(&assess(&unknown).2).contains(&"graphics-unknown"));
      assert!(codes(&assess(&translated).2).contains(&"translated-windows"));
   }

   #[test]
   fn an_intel_only_game_is_flagged_for_rosetta() {
      let mut facts = ad_hoc_facts();
      facts.architectures = names(&["x86_64"]);

      assert!(codes(&assess(&facts).2).contains(&"intel-only"));

      facts.architectures = names(&["x86_64", "arm64"]);

      assert!(!codes(&assess(&facts).2).contains(&"intel-only"));
   }

   #[test]
   fn every_report_reminds_that_the_tool_is_for_single_player() {
      for facts in [ad_hoc_facts(), developer_id_facts()] {
         assert_eq!(codes(&assess(&facts).2)[0], "single-player-only");
      }
   }
}
