use std::collections::BTreeMap;
use std::fs;
use std::io::{ErrorKind, Write};
use std::path::{Component, Path, PathBuf};
use std::process::Command;
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

use crate::roblox;
use crate::roblox_settings::{self, RobloxSettings};
use crate::roblox_user_settings::{self, Property};

// Roblox's interface fonts, replaced together by a chosen font.
const FONT_TARGETS: [&str; 9] = [
   "fonts/SourceSansPro-Regular.ttf",
   "fonts/SourceSansPro-Bold.ttf",
   "fonts/SourceSansPro-It.ttf",
   "fonts/SourceSansPro-Semibold.ttf",
   "fonts/SourceSansPro-Light.ttf",
   "fonts/BuilderSans-Regular.otf",
   "fonts/BuilderSans-Medium.otf",
   "fonts/BuilderSans-Bold.otf",
   "fonts/BuilderSans-ExtraBold.otf",
];

const SESSION_FOLDER: &str = "Session";
const SET_ASIDE_PREFIX: &str = "Session set aside";
const RECORD_NAME: &str = "applied.json";
const BACKUP_FOLDER: &str = "backup";
const STAGED_FOLDER: &str = "staged";
// Play and the exit monitor both put Roblox back; they take turns.
static SESSION_LOCK: Mutex<()> = Mutex::new(());

const PASSWORD_PROMPT: &str =
   "PrismShade wants to edit Roblox's settings file so your game settings apply. Roblox's installer made that file belong to the system.";

#[derive(Serialize, Deserialize)]
struct AppliedFile {
   relative: PathBuf,
   had_original: bool,
   written: u64,
}

#[derive(Serialize, Deserialize)]
struct AppliedSettings {
   original: Option<String>,
   written: String,
}

#[derive(Serialize, Deserialize)]
struct AppliedProperty {
   kind: String,
   name: String,
   original: Option<String>,
   written: String,
   #[serde(default)]
   copies: Vec<AppliedCopy>,
}

/// A property Roblox rewrites from one PrismShade set, and what it held before.
#[derive(Serialize, Deserialize)]
struct AppliedCopy {
   kind: String,
   name: String,
   original: Option<String>,
}

/// Values set in Roblox's saved settings. Roblox rewrites that file whenever
/// its own menu changes something, so each value is put back on its own.
#[derive(Serialize, Deserialize)]
struct AppliedUserSettings {
   file: PathBuf,
   properties: Vec<AppliedProperty>,
}

/// What one Play changed inside Roblox, written before anything changes so a
/// crash or a quit still leaves enough to put Roblox back.
#[derive(Serialize, Deserialize)]
struct AppliedRecord {
   roblox_app: PathBuf,
   files: Vec<AppliedFile>,
   client_settings: Option<AppliedSettings>,
   #[serde(default)]
   user_settings: Option<AppliedUserSettings>,
}

fn content_folder(app: &Path) -> PathBuf {
   app.join("Contents/Resources/content")
}

fn client_settings_folder(app: &Path) -> PathBuf {
   app.join("Contents/MacOS/ClientSettings")
}

fn session_folder(folder: &Path) -> PathBuf {
   folder.join(SESSION_FOLDER)
}

/// The files each choice replaces, later entries winning: cursor, then font,
/// then imported mods in list order.
fn planned_files(
   folder: &Path,
   cursors: &Path,
   app: &Path,
   settings: &RobloxSettings,
) -> BTreeMap<PathBuf, PathBuf> {
   let mut plan = BTreeMap::new();
   let content = content_folder(app);

   if let Some(cursor) = &settings.cursor {
      let pack = cursors.join(cursor);

      for relative in roblox_settings::files_in(&pack) {
         plan.insert(relative.clone(), pack.join(relative));
      }
   }

   if let Some(font) = roblox_settings::font_path(folder, settings) {
      for target in FONT_TARGETS {
         let relative = PathBuf::from(target);

         if content.join(&relative).is_file() {
            plan.insert(relative, font.clone());
         }
      }
   }

   for entry in settings.mods.iter().filter(|entry| entry.enabled) {
      let root = roblox_settings::mod_folder(folder, &entry.id);

      for relative in roblox_settings::files_in(&root) {
         plan.insert(relative.clone(), root.join(relative));
      }
   }

   plan
}

#[derive(Debug)]
pub enum ApplyError {
   /// The last Play's changes couldn't be put back, so nothing new was
   /// applied. Everything needed to put them back is kept.
   Restore(String),
   Apply(String),
}

/// Applies the Roblox choices for one Play. `roblox_data` is Roblox's own
/// folder in the player's Library, which holds its saved settings. Returns
/// whether anything changed. On failure everything already changed is put
/// back.
pub fn apply(folder: &Path, cursors: &Path, app: &Path, roblox_data: &Path) -> Result<bool, ApplyError> {
   let _turn = SESSION_LOCK
      .lock()
      .unwrap_or_else(|poisoned| poisoned.into_inner());

   revert_unlocked(folder).map_err(ApplyError::Restore)?;
   apply_unlocked(folder, cursors, app, roblox_data).map_err(ApplyError::Apply)
}

fn apply_unlocked(folder: &Path, cursors: &Path, app: &Path, roblox_data: &Path) -> Result<bool, String> {
   apply_with(folder, cursors, app, roblox_data, make_client_settings_writable)
}

/// Each file to apply is copied into the session first, and its fingerprint
/// is taken from that copy. `prepare_settings` makes Roblox's settings folder
/// writable, which can wait on a password prompt for as long as it stays open;
/// a font or mod chosen meanwhile is applied at the next Play.
fn apply_with(
   folder: &Path,
   cursors: &Path,
   app: &Path,
   roblox_data: &Path,
   prepare_settings: impl FnOnce(&Path) -> Result<(), String>,
) -> Result<bool, String> {
   let settings = roblox_settings::load(folder);
   let plan = planned_files(folder, cursors, app, &settings);
   let flags = settings.flags.to_client_flags();
   let user_settings = planned_user_settings(roblox_data, &settings.flags.to_user_settings());

   if plan.is_empty() && flags.is_empty() && user_settings.is_none() {
      return Ok(false);
   }

   let content = content_folder(app);
   let backup = session_folder(folder).join(BACKUP_FOLDER);
   let staged_folder = session_folder(folder).join(STAGED_FOLDER);

   if !plan.is_empty() && !roblox::is_writable(&content) {
      return Err(format!("Your account can't change {}.", content.display()));
   }

   let mut record = AppliedRecord {
      roblox_app: app.to_path_buf(),
      files: Vec::new(),
      client_settings: None,
      user_settings,
   };

   // One copy for each source; a font is applied to several files.
   let mut copies: BTreeMap<PathBuf, (PathBuf, u64)> = BTreeMap::new();
   let mut staged: BTreeMap<PathBuf, PathBuf> = BTreeMap::new();

   for (relative, source) in &plan {
      let original = contained(&content, relative)?;
      let had_original = original.is_file();

      if had_original {
         copy_file(&original, &contained(&backup, relative)?)?;
      }

      let (copy, written) = match copies.get(source) {
         Some(found) => found.clone(),
         None => {
            let copy = staged_folder.join(copies.len().to_string());
            let written = stage_file(source, &copy)?;

            copies.insert(source.clone(), (copy.clone(), written));
            (copy, written)
         }
      };

      record.files.push(AppliedFile {
         relative: relative.clone(),
         had_original,
         written,
      });
      staged.insert(relative.clone(), copy);
   }

   let settings_file = client_settings_folder(app).join("ClientAppSettings.json");

   if !flags.is_empty() {
      prepare_settings(app)?;

      let original = fs::read_to_string(&settings_file).ok();
      let written = with_flags(original.as_deref(), &flags);

      record.client_settings = Some(AppliedSettings { original, written });
   }

   write_record(folder, &record)?;

   let changed = write_changes(&content, &staged, &settings_file, &record);
   let _ = fs::remove_dir_all(&staged_folder);

   if let Err(detail) = changed {
      let _ = revert_unlocked(folder);
      return Err(detail);
   }

   Ok(true)
}

fn write_changes(
   content: &Path,
   staged: &BTreeMap<PathBuf, PathBuf>,
   settings_file: &Path,
   record: &AppliedRecord,
) -> Result<(), String> {
   for (relative, copy) in staged {
      copy_file(copy, &contained(content, relative)?)?;
   }

   if let Some(applied) = &record.client_settings {
      write_whole(settings_file, applied.written.as_bytes(), None)?;
   }

   if let Some(applied) = &record.user_settings {
      let text = fs::read_to_string(&applied.file).map_err(|error| format!("{}: {error}", applied.file.display()))?;
      let changed = applied.properties.iter().try_fold(text, |text, property| {
         roblox_user_settings::with_value(&text, &property.kind, &property.name, Some(&property.written))
      });
      let changed = changed.ok_or_else(|| format!("{} isn't shaped like Roblox's settings.", applied.file.display()))?;

      write_whole(&applied.file, changed.as_bytes(), None)?;
   }

   Ok(())
}

/// What Play would set in Roblox's saved settings, with the values Roblox
/// holds now. None when nothing is chosen, or Roblox has not saved its
/// settings yet, or the file is not shaped like Roblox's.
fn planned_user_settings(roblox_data: &Path, properties: &[Property]) -> Option<AppliedUserSettings> {
   if properties.is_empty() {
      return None;
   }

   let file = roblox_user_settings::settings_file(roblox_data)?;
   let text = fs::read_to_string(&file).ok()?;

   if !roblox_user_settings::is_settings_text(&text) {
      return None;
   }

   let properties = properties
      .iter()
      .map(|property| AppliedProperty {
         kind: property.kind.to_string(),
         name: property.name.to_string(),
         original: roblox_user_settings::read_value(&text, property.kind, property.name),
         written: property.value.clone(),
         copies: roblox_user_settings::copies_of(property.name)
            .iter()
            .map(|&(kind, name)| AppliedCopy {
               kind: kind.to_string(),
               name: name.to_string(),
               original: roblox_user_settings::read_value(&text, kind, name),
            })
            .collect(),
      })
      .collect();

   Some(AppliedUserSettings { file, properties })
}

/// Puts back each value PrismShade set that still holds what it wrote, with
/// the values Roblox copied from it. One the player changed in Roblox's menu
/// since is kept, copies included. A file Roblox removed has nothing to put
/// back; one that can't be read is an error, so its record is kept.
fn revert_user_settings(applied: &AppliedUserSettings) -> Result<(), String> {
   if !roblox_user_settings::is_settings_path(&applied.file) {
      return Err(format!("{} isn't Roblox's settings file.", applied.file.display()));
   }

   let _ = fs::remove_file(partial_path(&applied.file));

   let Some(text) = if_present(&applied.file, fs::read_to_string(&applied.file))? else {
      return Ok(());
   };

   let mut restored = text.clone();

   for property in &applied.properties {
      let current = roblox_user_settings::read_value(&restored, &property.kind, &property.name);
      let still_ours = current
         .as_deref()
         .is_some_and(|value| roblox_user_settings::values_match(&property.kind, value, &property.written));

      if !still_ours {
         continue;
      }

      let copies = property.copies.iter().map(|copy| (&copy.kind, &copy.name, &copy.original));

      for (kind, name, original) in std::iter::once((&property.kind, &property.name, &property.original)).chain(copies) {
         if let Some(next) = roblox_user_settings::with_value(&restored, kind, name, original.as_deref()) {
            restored = next;
         }
      }
   }

   if restored == text {
      return Ok(());
   }

   write_whole(&applied.file, restored.as_bytes(), None)
}

/// Puts back what the last Play changed. A file that no longer holds what
/// PrismShade wrote was replaced since, most likely by a Roblox update, and is
/// left alone.
pub fn revert(folder: &Path) -> Result<(), String> {
   let _turn = SESSION_LOCK
      .lock()
      .unwrap_or_else(|poisoned| poisoned.into_inner());

   revert_unlocked(folder)
}

// The session folder is only removed once every change is put back or known
// to be replaced since. A record that can't be read, or a file that can't be
// read, keeps it and its backups, which are the only copies of Roblox's
// originals.
fn revert_unlocked(folder: &Path) -> Result<(), String> {
   let session = session_folder(folder);
   let Some(record) = read_record(folder)? else {
      // Apply writes its record before it changes Roblox, so a session
      // without one holds only backups of files that were never replaced.
      let _ = fs::remove_dir_all(&session);
      return Ok(());
   };

   let content = content_folder(&record.roblox_app);
   let backup = session.join(BACKUP_FOLDER);
   let mut problems = Vec::new();

   for file in &record.files {
      let paths = contained(&content, &file.relative)
         .and_then(|target| Ok((target, contained(&backup, &file.relative)?)));
      let (target, original) = match paths {
         Ok(paths) => paths,
         Err(detail) => {
            problems.push(detail);
            continue;
         }
      };
      let _ = fs::remove_file(partial_path(&target));

      let current = match if_present(&target, fs::read(&target)) {
         Ok(current) => current,
         Err(detail) => {
            problems.push(detail);
            continue;
         }
      };
      let still_ours = current.is_some_and(|bytes| fingerprint(&bytes) == file.written);

      if !still_ours {
         continue;
      }

      let restored = if file.had_original {
         copy_file(&original, &target)
      } else {
         fs::remove_file(&target).map_err(|error| format!("{}: {error}", target.display()))
      };

      if let Err(detail) = restored {
         problems.push(detail);
      }
   }

   if let Some(applied) = &record.user_settings {
      if let Err(detail) = revert_user_settings(applied) {
         problems.push(detail);
      }
   }

   if let Some(applied) = &record.client_settings {
      let settings_file = client_settings_folder(&record.roblox_app).join("ClientAppSettings.json");
      let _ = fs::remove_file(partial_path(&settings_file));

      let current = match if_present(&settings_file, fs::read_to_string(&settings_file)) {
         Ok(current) => current,
         Err(detail) => {
            problems.push(detail);
            None
         }
      };
      let still_ours = current.is_some_and(|text| text == applied.written);

      if still_ours {
         let restored = match &applied.original {
            Some(original) => write_whole(&settings_file, original.as_bytes(), None),
            None => fs::remove_file(&settings_file)
               .map_err(|error| format!("{}: {error}", settings_file.display())),
         };

         if let Err(detail) = restored {
            problems.push(detail);
         }
      }
   }

   if !problems.is_empty() {
      return Err(problems.join("\n"));
   }

   fs::remove_dir_all(&session).map_err(|error| format!("{}: {error}", session.display()))
}

pub fn has_applied(folder: &Path) -> bool {
   session_folder(folder).join(RECORD_NAME).is_file()
}

/// Moves a session that can't be put back out of the way, so Play works
/// again. Nothing is deleted: its record and Roblox's original files stay in
/// a folder beside it. Meant for after Roblox is reinstalled, which puts its
/// own files back.
pub fn set_aside(folder: &Path) -> Result<Option<PathBuf>, String> {
   let _turn = SESSION_LOCK
      .lock()
      .unwrap_or_else(|poisoned| poisoned.into_inner());

   let session = session_folder(folder);

   if !session.exists() {
      return Ok(None);
   }

   let seconds = SystemTime::now()
      .duration_since(UNIX_EPOCH)
      .map(|elapsed| elapsed.as_secs())
      .unwrap_or(0);
   let kept = folder.join(format!("{SET_ASIDE_PREFIX} {seconds}"));

   fs::rename(&session, &kept).map_err(|error| format!("{}: {error}", session.display()))?;

   Ok(Some(kept))
}

/// None only when no record exists. A record that can't be read or isn't
/// understood is an error, never taken for no session.
fn read_record(folder: &Path) -> Result<Option<AppliedRecord>, String> {
   let path = session_folder(folder).join(RECORD_NAME);
   let Some(text) = if_present(&path, fs::read_to_string(&path))? else {
      return Ok(None);
   };

   serde_json::from_str(&text)
      .map(Some)
      .map_err(|error| format!("{} can't be understood: {error}", path.display()))
}

/// None when the file doesn't exist. Any other failure to read it is an error.
fn if_present<T>(path: &Path, read: std::io::Result<T>) -> Result<Option<T>, String> {
   match read {
      Ok(contents) => Ok(Some(contents)),
      Err(error) if error.kind() == ErrorKind::NotFound => Ok(None),
      Err(error) => Err(format!("{}: {error}", path.display())),
   }
}

fn write_record(folder: &Path, record: &AppliedRecord) -> Result<(), String> {
   let session = session_folder(folder);
   let text = serde_json::to_string_pretty(record).map_err(|error| error.to_string())?;

   write_whole(&session.join(RECORD_NAME), text.as_bytes(), None)
}

/// Merges PrismShade's flags into Roblox's own settings, which Roblox also
/// uses for its own flags, keeping every other key.
fn with_flags(original: Option<&str>, flags: &[(&str, serde_json::Value)]) -> String {
   let mut settings = original
      .and_then(|text| serde_json::from_str::<serde_json::Map<String, serde_json::Value>>(text).ok())
      .unwrap_or_default();

   for (name, value) in flags {
      settings.insert((*name).to_string(), value.clone());
   }

   let mut text = serde_json::to_string_pretty(&settings).unwrap_or_else(|_| "{}".to_string());
   text.push('\n');
   text
}

/// Roblox's installer creates `ClientSettings` as root. The first time, macOS
/// asks for an administrator password once to hand that folder to the current
/// account; later Plays need no prompt until a Roblox update recreates it.
fn make_client_settings_writable(app: &Path) -> Result<(), String> {
   let folder = client_settings_folder(app);
   let file = folder.join("ClientAppSettings.json");

   if !folder.exists() {
      return fs::create_dir(&folder).map_err(|error| format!("{}: {error}", folder.display()));
   }

   let is_writable = roblox::is_writable(&folder) && (!file.exists() || roblox::is_writable(&file));

   if is_writable {
      return Ok(());
   }

   // SAFETY: getuid and getgid cannot fail.
   let owner = unsafe { format!("{}:{}", libc::getuid(), libc::getgid()) };
   let output = Command::new("/usr/bin/osascript")
      .args([
         "-e",
         "on run argv",
         "-e",
         "do shell script \"/usr/sbin/chown -R \" & quoted form of (item 1 of argv) & \" \" & quoted form of (item 2 of argv) with prompt (item 3 of argv) with administrator privileges",
         "-e",
         "end run",
         &owner,
      ])
      .arg(&folder)
      .arg(PASSWORD_PROMPT)
      .output()
      .map_err(|error| error.to_string())?;

   if output.status.success() {
      return Ok(());
   }

   let reason = String::from_utf8_lossy(&output.stderr);

   if reason.contains("-128") {
      return Err(
         "The password prompt was cancelled, so Roblox's settings file stayed as it was.".to_string(),
      );
   }

   Err(format!(
      "Roblox's settings file couldn't be changed: {}",
      reason.trim()
   ))
}

/// The file `relative` names inside `root`. Refused when it could lead
/// outside: an absolute path, `..`, or a folder or file on the way that is a
/// symbolic link. Roblox's content folder has none, so one there would
/// redirect writes somewhere else.
fn contained(root: &Path, relative: &Path) -> Result<PathBuf, String> {
   let is_plain = relative.components().next().is_some()
      && relative.components().all(|component| matches!(component, Component::Normal(_)));

   if !is_plain {
      return Err(format!("{} isn't a path inside {}.", relative.display(), root.display()));
   }

   let mut path = root.to_path_buf();

   for component in relative.components() {
      path.push(component);

      let is_link = fs::symlink_metadata(&path).is_ok_and(|metadata| metadata.file_type().is_symlink());

      if is_link {
         return Err(format!("{} is a symbolic link, so PrismShade won't write through it.", path.display()));
      }
   }

   Ok(path)
}

/// Copies `source` to `copy` and returns the fingerprint of the bytes copied.
fn stage_file(source: &Path, copy: &Path) -> Result<u64, String> {
   let bytes = fs::read(source).map_err(|error| format!("{}: {error}", source.display()))?;
   let permissions = fs::metadata(source).map(|metadata| metadata.permissions()).ok();

   write_whole(copy, &bytes, permissions)?;
   Ok(fingerprint(&bytes))
}

fn copy_file(source: &Path, destination: &Path) -> Result<(), String> {
   let bytes = fs::read(source).map_err(|error| format!("{}: {error}", source.display()))?;
   let permissions = fs::metadata(source).map(|metadata| metadata.permissions()).ok();

   write_whole(destination, &bytes, permissions)
}

/// Writes through a hidden sibling renamed over the destination, so a launcher
/// killed mid-write leaves the old file or the new one. A truncated file would
/// match neither fingerprint, and restoring would take it for a Roblox update,
/// leave it broken and delete the backup.
fn write_whole(destination: &Path, bytes: &[u8], permissions: Option<fs::Permissions>) -> Result<(), String> {
   if let Some(parent) = destination.parent() {
      fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
   }

   let partial = partial_path(destination);
   let written = (|| -> std::io::Result<()> {
      // A new file every time: one left behind, or a link in its place, is
      // never written through.
      match fs::remove_file(&partial) {
         Err(error) if error.kind() != ErrorKind::NotFound => return Err(error),
         _ => {}
      }

      let mut file = fs::OpenOptions::new().write(true).create_new(true).open(&partial)?;

      file.write_all(bytes)?;

      if let Some(permissions) = permissions {
         file.set_permissions(permissions)?;
      }

      file.sync_all()?;
      fs::rename(&partial, destination)
   })();

   if let Err(error) = written {
      let _ = fs::remove_file(&partial);
      return Err(format!("{}: {error}", destination.display()));
   }

   Ok(())
}

fn partial_path(destination: &Path) -> PathBuf {
   let name = destination
      .file_name()
      .map(|name| name.to_string_lossy().into_owned())
      .unwrap_or_default();

   destination.with_file_name(format!(".{name}.prismshade-partial"))
}

// FNV-1a: stable across launcher versions, unlike the standard hasher, so a
// record written by one version is still understood by the next.
fn fingerprint(bytes: &[u8]) -> u64 {
   bytes.iter().fold(0xcbf2_9ce4_8422_2325, |hash, byte| {
      (hash ^ u64::from(*byte)).wrapping_mul(0x0100_0000_01b3)
   })
}

#[cfg(test)]
mod tests {
   use super::*;
   use crate::roblox_settings::GameFlags;

   struct Fixture {
      folder: PathBuf,
      cursors: PathBuf,
      app: PathBuf,
      data: PathBuf,
   }

   fn fixture(name: &str) -> Fixture {
      let root = std::env::temp_dir().join(format!("prismshade-overlay-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&root);

      let fixture = Fixture {
         folder: root.join("Roblox"),
         cursors: root.join("cursors"),
         app: root.join("Roblox.app"),
         data: root.join("Library/Roblox"),
      };
      let content = content_folder(&fixture.app);

      fs::create_dir_all(content.join("textures/Cursors/KeyboardMouse")).unwrap();
      fs::create_dir_all(content.join("fonts")).unwrap();
      fs::write(
         content.join("textures/Cursors/KeyboardMouse/ArrowCursor.png"),
         b"roblox arrow",
      )
      .unwrap();
      fs::write(content.join("fonts/BuilderSans-Regular.otf"), b"roblox font").unwrap();

      let pack = fixture.cursors.join("plasma/textures/Cursors/KeyboardMouse");
      fs::create_dir_all(&pack).unwrap();
      fs::write(pack.join("ArrowCursor.png"), b"plasma arrow").unwrap();

      fixture
   }

   #[test]
   fn nothing_chosen_changes_nothing() {
      let fixture = fixture("empty");

      assert!(!apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap());
      assert!(!has_applied(&fixture.folder));
   }

   #[test]
   fn a_session_is_applied_and_put_back() {
      let fixture = fixture("session");
      let content = content_folder(&fixture.app);
      let source = fixture.folder.join("incoming/sounds");

      roblox_settings::set_cursor(&fixture.folder, Some("plasma".to_string())).unwrap();
      fs::create_dir_all(&source).unwrap();
      fs::write(source.join("ouch.ogg"), b"new oof").unwrap();
      roblox_settings::add_mod(&fixture.folder, source.parent().unwrap()).unwrap();

      assert!(apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap());
      assert_eq!(
         fs::read(content.join("textures/Cursors/KeyboardMouse/ArrowCursor.png")).unwrap(),
         b"plasma arrow"
      );
      assert_eq!(fs::read(content.join("sounds/ouch.ogg")).unwrap(), b"new oof");
      assert!(has_applied(&fixture.folder));

      revert(&fixture.folder).unwrap();
      assert_eq!(
         fs::read(content.join("textures/Cursors/KeyboardMouse/ArrowCursor.png")).unwrap(),
         b"roblox arrow"
      );
      assert!(!content.join("sounds/ouch.ogg").exists());
      assert!(!has_applied(&fixture.folder));
   }

   #[test]
   fn files_replaced_after_apply_are_left_alone() {
      let fixture = fixture("updated");
      let arrow = content_folder(&fixture.app).join("textures/Cursors/KeyboardMouse/ArrowCursor.png");

      roblox_settings::set_cursor(&fixture.folder, Some("plasma".to_string())).unwrap();
      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();
      fs::write(&arrow, b"arrow from a newer Roblox").unwrap();

      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read(&arrow).unwrap(), b"arrow from a newer Roblox");
   }

   #[test]
   fn an_interrupted_write_is_cleaned_up_and_put_back() {
      let fixture = fixture("interrupted");
      let content = content_folder(&fixture.app);
      let arrow = content.join("textures/Cursors/KeyboardMouse/ArrowCursor.png");
      let sound = content.join("sounds/ouch.ogg");
      let source = fixture.folder.join("incoming/sounds");

      roblox_settings::set_cursor(&fixture.folder, Some("plasma".to_string())).unwrap();
      fs::create_dir_all(&source).unwrap();
      fs::write(source.join("ouch.ogg"), b"new oof").unwrap();
      roblox_settings::add_mod(&fixture.folder, source.parent().unwrap()).unwrap();
      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();

      // What a launcher killed mid-write leaves beside a replaced and an added file.
      fs::write(partial_path(&arrow), b"plasma ar").unwrap();
      fs::write(partial_path(&sound), b"new o").unwrap();

      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read(&arrow).unwrap(), b"roblox arrow");
      assert!(!sound.exists());
      assert!(!partial_path(&arrow).exists());
      assert!(!partial_path(&sound).exists());
   }

   #[test]
   fn writes_leave_no_partial_files_and_keep_permissions() {
      use std::os::unix::fs::PermissionsExt;

      let fixture = fixture("partials");
      let source = fixture.folder.join("incoming/sounds");
      let sound = content_folder(&fixture.app).join("sounds/ouch.ogg");

      roblox_settings::set_cursor(&fixture.folder, Some("plasma".to_string())).unwrap();
      fs::create_dir_all(&source).unwrap();
      fs::write(source.join("ouch.ogg"), b"new oof").unwrap();
      fs::set_permissions(source.join("ouch.ogg"), fs::Permissions::from_mode(0o640)).unwrap();
      roblox_settings::add_mod(&fixture.folder, source.parent().unwrap()).unwrap();

      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();
      assert_eq!(fs::metadata(&sound).unwrap().permissions().mode() & 0o777, 0o640);

      let root = fixture.folder.parent().unwrap().to_path_buf();
      let has_partial = |folder: &Path| {
         let mut pending = vec![folder.to_path_buf()];

         while let Some(next) = pending.pop() {
            for entry in fs::read_dir(&next).unwrap().flatten() {
               let path = entry.path();

               if path.is_dir() {
                  pending.push(path);
               } else if path.to_string_lossy().ends_with(".prismshade-partial") {
                  return true;
               }
            }
         }

         false
      };

      assert!(!has_partial(&root));
      revert(&fixture.folder).unwrap();
      assert!(!has_partial(&root));
   }

   #[test]
   fn a_font_chosen_while_play_waits_is_left_for_the_next_play() {
      let fixture = fixture("waiting");
      let font = content_folder(&fixture.app).join("fonts/BuilderSans-Regular.otf");
      let chosen = fixture.folder.parent().unwrap().join("Chosen.otf");

      fs::create_dir_all(client_settings_folder(&fixture.app)).unwrap();
      fs::write(&chosen, b"OTTO first choice").unwrap();
      roblox_settings::set_font(&fixture.folder, Some(&chosen)).unwrap();
      roblox_settings::set_flags(
         &fixture.folder,
         GameFlags {
            gray_sky: true,
            ..GameFlags::default()
         },
      )
      .unwrap();

      // Another font with the same name is chosen while macOS asks for the password.
      let applied = apply_with(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data, |_| {
         fs::write(&chosen, b"OTTO second choice").unwrap();
         roblox_settings::set_font(&fixture.folder, Some(&chosen))
      });

      assert_eq!(applied, Ok(true));
      assert_eq!(fs::read(&font).unwrap(), b"OTTO first choice");
      assert!(!session_folder(&fixture.folder).join(STAGED_FOLDER).exists());

      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read(&font).unwrap(), b"roblox font");
   }

   #[test]
   fn flags_merge_into_roblox_settings_and_come_back_out() {
      let fixture = fixture("flags");
      let settings_folder = client_settings_folder(&fixture.app);
      let settings_file = settings_folder.join("ClientAppSettings.json");
      let original = "{\n   \"FFlagCookieStoreMacStickyEnabled\": true\n}\n";

      fs::create_dir_all(&settings_folder).unwrap();
      fs::write(&settings_file, original).unwrap();
      roblox_settings::set_flags(
         &fixture.folder,
         GameFlags {
            gray_sky: true,
            ..GameFlags::default()
         },
      )
      .unwrap();

      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();

      let merged: serde_json::Value =
         serde_json::from_str(&fs::read_to_string(&settings_file).unwrap()).unwrap();
      assert_eq!(merged["FFlagCookieStoreMacStickyEnabled"], true);
      assert_eq!(merged["FFlagDebugSkyGray"], true);

      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read_to_string(&settings_file).unwrap(), original);
   }

   const SAVED_SETTINGS: &str = "<roblox version=\"4\">\n\
\t<Item class=\"UserGameSettings\" referent=\"RBX1\">\n\
\t\t<Properties>\n\
\t\t\t<int name=\"FramerateCap\">240</int>\n\
\t\t\t<float name=\"MasterVolume\">0.100000001</float>\n\
\t\t</Properties>\n\
\t</Item>\n\
</roblox>\n";

   fn with_saved_settings(fixture: &Fixture) -> PathBuf {
      let file = fixture.data.join("GlobalBasicSettings_13.xml");

      fs::create_dir_all(&fixture.data).unwrap();
      fs::write(&file, SAVED_SETTINGS).unwrap();
      roblox_settings::set_flags(
         &fixture.folder,
         GameFlags {
            frame_rate_cap: Some(60),
            master_volume: Some(0.3),
            performance_stats: true,
            ..GameFlags::default()
         },
      )
      .unwrap();

      file
   }

   #[test]
   fn saved_settings_are_set_for_a_session_and_put_back() {
      let fixture = fixture("saved-settings");
      let file = with_saved_settings(&fixture);

      assert!(apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap());

      let during = fs::read_to_string(&file).unwrap();
      assert_eq!(roblox_user_settings::read_value(&during, "int", "FramerateCap").as_deref(), Some("60"));
      assert_eq!(roblox_user_settings::read_value(&during, "float", "MasterVolume").as_deref(), Some("0.3"));
      assert_eq!(
         roblox_user_settings::read_value(&during, "bool", "PerformanceStatsVisible").as_deref(),
         Some("true")
      );

      // Roblox saves the file again as it quits, floats with more digits.
      fs::write(&file, during.replace(">0.3<", ">0.300000012<")).unwrap();

      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read_to_string(&file).unwrap(), SAVED_SETTINGS);
      assert!(!has_applied(&fixture.folder));
   }

   #[test]
   fn a_setting_changed_in_roblox_during_the_session_is_kept() {
      let fixture = fixture("saved-settings-changed");
      let file = with_saved_settings(&fixture);

      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();

      let during = fs::read_to_string(&file).unwrap();
      fs::write(&file, during.replace(">60<", ">144<")).unwrap();

      revert(&fixture.folder).unwrap();

      let after = fs::read_to_string(&file).unwrap();
      assert_eq!(roblox_user_settings::read_value(&after, "int", "FramerateCap").as_deref(), Some("144"));
      assert_eq!(
         roblox_user_settings::read_value(&after, "float", "MasterVolume").as_deref(),
         Some("0.100000001")
      );
      assert_eq!(roblox_user_settings::read_value(&after, "bool", "PerformanceStatsVisible"), None);
   }

   const SENSITIVITY_SETTINGS: &str = "<roblox version=\"4\">\n\
\t<Item class=\"UserGameSettings\" referent=\"RBX1\">\n\
\t\t<Properties>\n\
\t\t\t<float name=\"GamepadCameraSensitivity\">1</float>\n\
\t\t\t<float name=\"MouseSensitivity\">1</float>\n\
\t\t\t<Vector2 name=\"MouseSensitivityFirstPerson\">\n\
\t\t\t\t<X>1</X>\n\
\t\t\t\t<Y>1</Y>\n\
\t\t\t</Vector2>\n\
\t\t\t<Vector2 name=\"MouseSensitivityThirdPerson\">\n\
\t\t\t\t<X>1</X>\n\
\t\t\t\t<Y>1</Y>\n\
\t\t\t</Vector2>\n\
\t\t</Properties>\n\
\t</Item>\n\
</roblox>\n";

   // What Roblox saves after a session at `sensitivity`: it copies the mouse
   // sensitivity into the gamepad and the first and third person values.
   fn saved_at_sensitivity(sensitivity: &str) -> String {
      SENSITIVITY_SETTINGS.replace(">1<", &format!(">{sensitivity}<"))
   }

   fn with_sensitivity_settings(fixture: &Fixture) -> PathBuf {
      let file = fixture.data.join("GlobalBasicSettings_13.xml");

      fs::create_dir_all(&fixture.data).unwrap();
      fs::write(&file, SENSITIVITY_SETTINGS).unwrap();
      roblox_settings::set_flags(
         &fixture.folder,
         GameFlags {
            mouse_sensitivity: Some(0.5),
            ..GameFlags::default()
         },
      )
      .unwrap();

      file
   }

   #[test]
   fn the_sensitivities_roblox_copies_are_put_back_with_mouse_sensitivity() {
      let fixture = fixture("sensitivity-copies");
      let file = with_sensitivity_settings(&fixture);

      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();

      let during = fs::read_to_string(&file).unwrap();
      assert_eq!(roblox_user_settings::read_value(&during, "float", "MouseSensitivity").as_deref(), Some("0.5"));

      fs::write(&file, saved_at_sensitivity("0.5")).unwrap();
      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read_to_string(&file).unwrap(), SENSITIVITY_SETTINGS);
   }

   #[test]
   fn a_sensitivity_changed_in_roblox_keeps_its_copies() {
      let fixture = fixture("sensitivity-changed");
      let file = with_sensitivity_settings(&fixture);

      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();
      fs::write(&file, saved_at_sensitivity("2")).unwrap();
      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read_to_string(&file).unwrap(), saved_at_sensitivity("2"));
   }

   #[test]
   fn saved_settings_wait_until_roblox_has_saved_its_own() {
      let fixture = fixture("saved-settings-missing");
      let file = with_saved_settings(&fixture);

      fs::remove_file(&file).unwrap();

      assert!(!apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap());
      assert!(!file.exists());
   }

   #[test]
   fn a_record_from_before_saved_settings_still_puts_roblox_back() {
      let fixture = fixture("old-record");
      let session = session_folder(&fixture.folder);
      let record = format!(
         "{{\"roblox_app\": {:?}, \"files\": [], \"client_settings\": null}}",
         fixture.app
      );

      fs::create_dir_all(&session).unwrap();
      fs::write(session.join(RECORD_NAME), record).unwrap();
      assert!(has_applied(&fixture.folder));

      revert(&fixture.folder).unwrap();
      assert!(!has_applied(&fixture.folder));
   }

   const ARROW: &str = "textures/Cursors/KeyboardMouse/ArrowCursor.png";

   fn with_plasma_applied(fixture: &Fixture) -> PathBuf {
      roblox_settings::set_cursor(&fixture.folder, Some("plasma".to_string())).unwrap();
      assert!(apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap());

      content_folder(&fixture.app).join(ARROW)
   }

   #[test]
   fn a_record_that_cant_be_understood_keeps_the_backups() {
      let fixture = fixture("corrupt-record");
      let arrow = with_plasma_applied(&fixture);
      let session = session_folder(&fixture.folder);

      fs::write(session.join(RECORD_NAME), "{\"roblox_app\": ").unwrap();

      assert!(revert(&fixture.folder).is_err());
      assert!(matches!(
         apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data),
         Err(ApplyError::Restore(_))
      ));
      assert!(has_applied(&fixture.folder));
      assert_eq!(fs::read(session.join(BACKUP_FOLDER).join(ARROW)).unwrap(), b"roblox arrow");
      assert_eq!(fs::read(&arrow).unwrap(), b"plasma arrow");
   }

   #[test]
   fn a_session_set_aside_keeps_its_files_and_frees_play() {
      let fixture = fixture("set-aside");
      let arrow = with_plasma_applied(&fixture);

      fs::write(session_folder(&fixture.folder).join(RECORD_NAME), "not json").unwrap();

      let kept = set_aside(&fixture.folder).unwrap().unwrap();
      assert!(!has_applied(&fixture.folder));
      assert!(kept.join(RECORD_NAME).is_file());
      assert_eq!(fs::read(kept.join(BACKUP_FOLDER).join(ARROW)).unwrap(), b"roblox arrow");

      // What reinstalling Roblox leaves.
      fs::write(&arrow, b"roblox arrow").unwrap();

      assert!(apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap());
      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read(&arrow).unwrap(), b"roblox arrow");
      assert!(set_aside(&fixture.folder).unwrap().is_none());
   }

   #[test]
   fn a_replaced_file_that_cant_be_read_keeps_the_session() {
      let fixture = fixture("unreadable-file");
      let arrow = with_plasma_applied(&fixture);

      fs::remove_file(&arrow).unwrap();
      fs::create_dir(&arrow).unwrap();

      assert!(revert(&fixture.folder).is_err());
      assert!(has_applied(&fixture.folder));

      fs::remove_dir(&arrow).unwrap();
      fs::write(&arrow, b"plasma arrow").unwrap();

      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read(&arrow).unwrap(), b"roblox arrow");
   }

   #[test]
   fn saved_settings_that_cant_be_read_keep_their_originals() {
      let fixture = fixture("saved-settings-unreadable");
      let file = with_saved_settings(&fixture);
      let aside = file.with_extension("aside");

      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();
      fs::rename(&file, &aside).unwrap();
      fs::create_dir(&file).unwrap();

      assert!(revert(&fixture.folder).is_err());
      assert!(has_applied(&fixture.folder));

      fs::remove_dir(&file).unwrap();
      fs::rename(&aside, &file).unwrap();

      revert(&fixture.folder).unwrap();
      assert_eq!(fs::read_to_string(&file).unwrap(), SAVED_SETTINGS);
      assert!(!has_applied(&fixture.folder));
   }

   #[test]
   fn saved_settings_roblox_removed_have_nothing_to_put_back() {
      let fixture = fixture("saved-settings-removed");
      let file = with_saved_settings(&fixture);

      apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data).unwrap();
      fs::remove_file(&file).unwrap();

      revert(&fixture.folder).unwrap();
      assert!(!file.exists());
      assert!(!has_applied(&fixture.folder));
   }

   #[test]
   fn mods_never_write_through_a_linked_folder() {
      let fixture = fixture("linked-folder");
      let outside = fixture.folder.parent().unwrap().join("outside");
      let source = fixture.folder.join("incoming/sounds");

      fs::create_dir_all(&outside).unwrap();
      fs::write(outside.join("ouch.ogg"), b"outside file").unwrap();
      std::os::unix::fs::symlink(&outside, content_folder(&fixture.app).join("sounds")).unwrap();
      fs::create_dir_all(&source).unwrap();
      fs::write(source.join("ouch.ogg"), b"new oof").unwrap();
      roblox_settings::add_mod(&fixture.folder, source.parent().unwrap()).unwrap();

      assert!(matches!(
         apply(&fixture.folder, &fixture.cursors, &fixture.app, &fixture.data),
         Err(ApplyError::Apply(_))
      ));
      assert_eq!(fs::read(outside.join("ouch.ogg")).unwrap(), b"outside file");
      assert!(!has_applied(&fixture.folder));
   }

   #[test]
   fn a_record_naming_a_path_outside_roblox_is_refused() {
      let fixture = fixture("record-outside");
      let session = session_folder(&fixture.folder);
      let outside = fixture.folder.parent().unwrap().join("outside.png");

      with_plasma_applied(&fixture);
      fs::write(&outside, b"plasma arrow").unwrap();

      // Restoring a file that had no original removes it.
      let record = fs::read_to_string(session.join(RECORD_NAME))
         .unwrap()
         .replace(ARROW, "../../../../outside.png")
         .replace("\"had_original\": true", "\"had_original\": false");
      fs::write(session.join(RECORD_NAME), record).unwrap();

      assert!(revert(&fixture.folder).is_err());
      assert_eq!(fs::read(&outside).unwrap(), b"plasma arrow");
      assert!(has_applied(&fixture.folder));
   }

   #[test]
   fn a_link_left_where_a_partial_file_goes_is_not_written_through() {
      let root = std::env::temp_dir().join(format!("prismshade-overlay-partial-link-{}", std::process::id()));
      let outside = root.join("outside.txt");
      let destination = root.join("content/file.txt");

      let _ = fs::remove_dir_all(&root);
      fs::create_dir_all(destination.parent().unwrap()).unwrap();
      fs::write(&outside, b"outside file").unwrap();
      std::os::unix::fs::symlink(&outside, partial_path(&destination)).unwrap();

      write_whole(&destination, b"new file", None).unwrap();
      assert_eq!(fs::read(&outside).unwrap(), b"outside file");
      assert_eq!(fs::read(&destination).unwrap(), b"new file");
      assert!(fs::symlink_metadata(partial_path(&destination)).is_err());
   }

   #[test]
   fn fingerprints_are_stable() {
      assert_eq!(fingerprint(b""), 0xcbf2_9ce4_8422_2325);
      assert_eq!(fingerprint(b"a"), 0xaf63_dc4c_8601_ec8c);
   }
}
