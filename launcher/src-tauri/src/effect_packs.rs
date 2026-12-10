// Effect packs imported into the Shaders folder (ADR 0012): from GitHub (a
// repo, a folder in one, or one file) or from this Mac (.fx and .fxh files, a
// .zip, or a folder). Each import becomes one folder there, which the runtime
// already searches, and carries a marker naming its source, so importing the
// same source again updates it.

use std::fs;
use std::io::{self, Read};
use std::path::{Component, Path, PathBuf};
use std::process::{Command, Stdio};
use std::sync::Mutex;
use std::time::{SystemTime, UNIX_EPOCH};

use serde::{Deserialize, Serialize};

const MARKER: &str = ".prismshade-import.json";
// Inside an import's staging folder: an updated pack's old copy, under its own
// name, while the new copy takes its place.
const PREVIOUS: &str = "previous";
const CURL: &str = "/usr/bin/curl";
const UNZIP: &str = "/usr/bin/unzip";
const DOWNLOAD_SECONDS: &str = "300";
const MAX_DOWNLOAD: &str = "300M";
const MAX_UNPACKED_BYTES: u64 = 1 << 30;
// Bounds how long unpacking takes along with the bytes; effect packs hold hundreds.
const MAX_UNPACKED_FILES: u64 = 50_000;

// Loose files picked on this Mac share one pack, which each import adds to.
const LOOSE_FILES_PACK: &str = "My effects";

const EFFECT_EXTENSIONS: &[&str] = &["fx"];
const HEADER_EXTENSIONS: &[&str] = &["fxh", "h"];
// Everything the runtime's image loader reads.
const TEXTURE_EXTENSIONS: &[&str] = &["png", "jpg", "jpeg", "bmp", "tga", "gif", "hdr", "psd", "dds", "cube"];
const NOTE_EXTENSIONS: &[&str] = &["md", "txt"];
// Kept so every pack carries its licence and credits.
const NOTE_NAMES: &[&str] = &["LICENSE", "LICENCE", "COPYING", "NOTICE", "README", "CREDITS"];

// One import at a time, since each clears the staging folder.
static IMPORTING: Mutex<()> = Mutex::new(());

/// Where imports read and write.
pub struct Folders<'a> {
   pub shaders: &'a Path,
   // Downloads and unpacking, outside the Shaders folder so the runtime never
   // sees half an import.
   pub staging: &'a Path,
   // Where a hand-placed folder goes when an import of the same name replaces it.
   pub backups: &'a Path,
   // Every pack imported from a link, outside the Shaders folder, so one whose folder or
   // effects go missing can be pulled again (repair).
   pub record: &'a Path,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Imported {
   pub folder: String,
   pub effects: usize,
   // An earlier import of the same source was replaced.
   pub updated: bool,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct ImportedPack {
   pub folder: String,
   pub label: String,
   pub url: Option<String>,
   pub imported_at: u64,
   pub effects: usize,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Marker {
   key: String,
   label: String,
   url: Option<String>,
   imported_at: u64,
}

// What `repair` pulled again, and how it went.
#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct Repair {
   pub label: String,
   pub folder: String,
   pub missing: usize,
   pub outcome: Result<Imported, String>,
}

#[derive(Clone, Debug, Default, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct Record {
   packs: Vec<RecordedPack>,
}

#[derive(Clone, Debug, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
struct RecordedPack {
   key: String,
   label: String,
   url: String,
   folder: String,
   // The .fx files the import installed, relative to its folder, with forward slashes.
   effects: Vec<String>,
}

// What one import installs, and how it is known again.
#[derive(Clone, Debug, PartialEq)]
struct Plan {
   name: String,
   key: String,
   label: String,
   url: Option<String>,
   // Loose files add to their pack instead of replacing it.
   merge: bool,
   // Loose files and single-file links may bring only headers, for other
   // effects to include.
   accepts_headers_alone: bool,
}

impl Plan {
   fn local(name: &str) -> Plan {
      let name = folder_name(name);

      Plan {
         key: format!("local:{}", name.to_lowercase()),
         name,
         label: "From this Mac".to_string(),
         url: None,
         merge: false,
         accepts_headers_alone: false,
      }
   }

   fn loose_files() -> Plan {
      Plan {
         name: LOOSE_FILES_PACK.to_string(),
         key: format!("local:{}", LOOSE_FILES_PACK.to_lowercase()),
         label: "Files from this Mac".to_string(),
         url: None,
         merge: true,
         accepts_headers_alone: true,
      }
   }
}

/// A GitHub repo, a folder in one, or one .fx or .fxh file.
#[derive(Clone, Debug, PartialEq)]
pub struct GitHubLink {
   owner: String,
   repo: String,
   // A branch, tag or commit; None is the default branch.
   reference: Option<String>,
   // Inside the repo, without surrounding slashes; empty for all of it.
   path: String,
   is_file: bool,
}

impl GitHubLink {
   pub fn parse(link: &str) -> Result<GitHubLink, String> {
      let not_a_link = || "Paste a link to a GitHub repo, a folder in one, or an .fx file.".to_string();
      let trimmed = link.trim();
      let without_scheme = trimmed
         .strip_prefix("https://")
         .or_else(|| trimmed.strip_prefix("http://"))
         .unwrap_or(trimmed);
      let without_query = without_scheme.split(['?', '#']).next().unwrap_or_default();
      let mut parts = without_query.split('/').filter(|part| !part.is_empty());
      let host = parts.next().ok_or_else(not_a_link)?.to_ascii_lowercase();
      let segments: Vec<String> = parts.map(decode_segment).collect::<Option<_>>().ok_or_else(not_a_link)?;

      let (owner, repo, reference, path, is_file) = match (host.as_str(), segments.as_slice()) {
         ("github.com" | "www.github.com", [owner, repo, rest @ ..]) => {
            let (reference, path, is_file) = match rest {
               [] => (None, Vec::new(), false),
               [kind, reference, path @ ..] if kind == "tree" => (Some(reference.clone()), path.to_vec(), false),
               [kind, reference, path @ ..] if (kind == "blob" || kind == "raw") && !path.is_empty() => {
                  (Some(reference.clone()), path.to_vec(), true)
               }
               _ => return Err(not_a_link()),
            };

            (owner, repo.strip_suffix(".git").unwrap_or(repo), reference, path, is_file)
         }
         ("raw.githubusercontent.com", [owner, repo, rest @ ..]) => {
            // Raw links name a branch either plainly or as refs/heads/<name>.
            let (reference, path) = match rest {
               [refs, kind, name, path @ ..] if refs == "refs" && (kind == "heads" || kind == "tags") => {
                  (format!("refs/{kind}/{name}"), path)
               }
               [reference, path @ ..] => (reference.clone(), path),
               [] => return Err(not_a_link()),
            };

            if path.is_empty() {
               return Err(not_a_link());
            }

            (owner, repo.as_str(), Some(reference), path.to_vec(), true)
         }
         _ => return Err(not_a_link()),
      };

      if !is_github_name(owner) || !is_github_name(repo) {
         return Err(not_a_link());
      }

      let path = path.join("/");
      let is_effect_file = has_extension(Path::new(&path), &["fx", "fxh"]);

      if is_file && !is_effect_file {
         return Err("Only .fx and .fxh files can be imported on their own. Link the repo or a folder for anything else.".to_string());
      }

      Ok(GitHubLink {
         owner: owner.clone(),
         repo: repo.to_string(),
         reference,
         path,
         is_file,
      })
   }

   /// The repo's archive, which holds a folder too.
   fn archive_url(&self) -> String {
      let reference = self.reference.as_deref().unwrap_or("HEAD");

      format!(
         "https://github.com/{}/{}/archive/{}.zip",
         self.owner,
         self.repo,
         encode_path(reference)
      )
   }

   fn raw_url(&self) -> String {
      let reference = self.reference.as_deref().unwrap_or("HEAD");

      format!(
         "https://raw.githubusercontent.com/{}/{}/{}/{}",
         self.owner,
         self.repo,
         encode_path(reference),
         encode_path(&self.path)
      )
   }

   fn page_url(&self) -> String {
      let repo = format!("https://github.com/{}/{}", self.owner, self.repo);

      match (&self.reference, self.path.is_empty()) {
         (Some(reference), false) => {
            let kind = if self.is_file { "blob" } else { "tree" };
            format!("{repo}/{kind}/{}/{}", encode_path(reference), encode_path(&self.path))
         }
         _ => repo,
      }
   }

   fn file_name(&self) -> &str {
      self.path.rsplit('/').next().unwrap_or(&self.path)
   }

   // The pack's folder: the repo, the folder, or the file's name. A folder
   // called Shaders, as most repos have, takes the repo's name.
   fn pack_name(&self) -> String {
      if self.path.is_empty() {
         return self.repo.clone();
      }

      if self.is_file {
         let file = Path::new(self.file_name());
         return file.file_stem().map(|stem| stem.to_string_lossy().into_owned()).unwrap_or_default();
      }

      match self.file_name() {
         name if name.eq_ignore_ascii_case("shaders") => self.repo.clone(),
         name => name.to_string(),
      }
   }

   // The same repo, folder or file is the same pack, on any branch.
   fn plan(&self) -> Plan {
      let within = if self.path.is_empty() { String::new() } else { format!("/{}", self.path) };

      Plan {
         name: folder_name(&self.pack_name()),
         key: format!(
            "github:{}/{}{within}",
            self.owner.to_lowercase(),
            self.repo.to_lowercase()
         ),
         label: format!("github.com/{}/{}{within}", self.owner, self.repo),
         url: Some(self.page_url()),
         merge: false,
         accepts_headers_alone: self.is_file,
      }
   }
}

/// Downloads a GitHub link and installs it as a pack.
pub fn import_link(folders: &Folders, link: &str) -> Result<Imported, String> {
   import_link_checked(folders, link, &|_| Ok(()))
}

/// Like `import_link`, but `check` sees the downloaded files first and an error
/// from it installs nothing.
pub fn import_link_checked(
   folders: &Folders,
   link: &str,
   check: &dyn Fn(&Path) -> Result<(), String>,
) -> Result<Imported, String> {
   let link = GitHubLink::parse(link)?;
   let _serial = IMPORTING.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
   let work = Staging::new(folders)?;

   let tree = if link.is_file {
      let files = work.folder("files")?;

      download(&link.raw_url(), &files.join(link.file_name()))?;
      files
   } else {
      let archive = work.root.join("download.zip");
      let unpacked = work.folder("unpacked")?;

      download(&link.archive_url(), &archive)?;
      unzip(&archive, &unpacked)?;

      let root = single_folder(&unpacked).ok_or("GitHub's download wasn't a repo archive.")?;
      let tree = root.join(&link.path);

      if !tree.is_dir() {
         return Err(format!("{} has no folder {}.", link.repo, link.path));
      }

      tree
   };

   check(&tree)?;

   let plan = link.plan();
   let imported = install(folders, &work, &tree, &plan)?;

   remember(folders, &plan, &imported.folder)?;
   Ok(imported)
}

/// Installs files picked on this Mac: .fx and .fxh files, one .zip, or one
/// folder.
pub fn import_paths(folders: &Folders, paths: &[PathBuf]) -> Result<Imported, String> {
   let source = LocalSource::classify(paths)?;
   let _serial = IMPORTING.lock().unwrap_or_else(|poisoned| poisoned.into_inner());
   let work = Staging::new(folders)?;

   match source {
      LocalSource::Folder(folder) => {
         if is_inside(&folder, folders.shaders) {
            return Err("That folder is already in the Shaders folder.".to_string());
         }

         install(folders, &work, &folder, &Plan::local(&display_name(&folder)))
      }
      LocalSource::Zip(archive) => {
         let unpacked = work.folder("unpacked")?;

         unzip(&archive, &unpacked)?;

         let root = single_folder(&unpacked).unwrap_or(unpacked);
         let name = archive.file_stem().map(|stem| stem.to_string_lossy().into_owned()).unwrap_or_default();

         install(folders, &work, &root, &Plan::local(&name))
      }
      LocalSource::Files(files) => {
         let picked = work.folder("files")?;

         for file in &files {
            let name = file.file_name().ok_or("A picked file has no name.")?;
            fs::copy(file, picked.join(name)).map_err(|error| format!("{}: {error}", file.display()))?;
         }

         install(folders, &work, &picked, &Plan::loose_files())
      }
   }
}

/// The packs imported so far, newest first. Folders placed by hand are not
/// listed.
pub fn list(shaders: &Path) -> Vec<ImportedPack> {
   let Ok(entries) = fs::read_dir(shaders) else {
      return Vec::new();
   };

   let mut packs: Vec<ImportedPack> = entries
      .flatten()
      .filter_map(|entry| {
         let folder = entry.path();
         let marker = read_marker(&folder)?;

         Some(ImportedPack {
            folder: entry.file_name().to_string_lossy().into_owned(),
            label: marker.label,
            url: marker.url,
            imported_at: marker.imported_at,
            effects: count_effects(&folder),
         })
      })
      .collect();

   packs.sort_by(|a, b| b.imported_at.cmp(&a.imported_at).then_with(|| a.folder.cmp(&b.folder)));
   packs
}

/// Deletes an imported pack. Folders placed by hand are never removed here.
pub fn remove(folders: &Folders, folder: &str) -> Result<(), String> {
   let shaders = folders.shaders;
   let components: Vec<Component> = Path::new(folder).components().collect();
   let is_plain_name = matches!(components.as_slice(), [Component::Normal(_)]) && !folder.starts_with('.');

   if !is_plain_name {
      return Err(format!("{folder} isn't a pack in the Shaders folder."));
   }

   let pack = shaders.join(folder);

   if read_marker(&pack).is_none() {
      return Err(format!("{folder} wasn't imported by PrismShade, so it stays. Remove it from the Shaders folder by hand."));
   }

   fs::remove_dir_all(&pack).map_err(|error| format!("{}: {error}", pack.display()))?;
   forget(folders, folder)
}

/// Pulls again every pack imported from a link whose folder, or any .fx file it installed, is
/// gone, so a Shaders folder that lost files works again without importing by hand. Packs
/// imported before the record existed are added to it from their markers first. A pack removed
/// through `remove` is no longer recorded and stays removed. Returns the packs it pulled.
pub fn repair(folders: &Folders) -> Vec<Repair> {
   repair_with(folders, |url| import_link(folders, url))
}

/// One line for each pack `repair` pulled, for the global log.
pub fn repair_summary(repairs: &[Repair]) -> String {
   repairs
      .iter()
      .map(|repair| match &repair.outcome {
         Ok(imported) => format!(
            "{} had lost {} effect(s) and was pulled again into {} ({} effects)",
            repair.label, repair.missing, imported.folder, imported.effects
         ),
         Err(problem) => format!(
            "{} had lost {} effect(s) and could not be pulled again: {problem}",
            repair.label, repair.missing
         ),
      })
      .collect::<Vec<_>>()
      .join("\n")
}

fn repair_with(folders: &Folders, pull: impl Fn(&str) -> Result<Imported, String>) -> Vec<Repair> {
   let _ = record_existing_imports(folders);

   let record = read_record(folders.record);
   let mut repairs = Vec::new();

   for pack in &record.packs {
      let missing = missing_effects(folders.shaders, pack);

      if missing == 0 {
         continue;
      }

      repairs.push(Repair {
         label: pack.label.clone(),
         folder: pack.folder.clone(),
         missing,
         outcome: pull(&pack.url),
      });
   }

   repairs
}

// How many of the pack's recorded effects are gone; a missing folder counts all of them, and
// at least one.
fn missing_effects(shaders: &Path, pack: &RecordedPack) -> usize {
   let folder = shaders.join(&pack.folder);
   let is_same_pack = read_marker(&folder).is_some_and(|marker| marker.key == pack.key);

   if !folder.is_dir() || !is_same_pack {
      return pack.effects.len().max(1);
   }

   if pack.effects.is_empty() {
      return usize::from(count_effects(&folder) == 0);
   }

   pack
      .effects
      .iter()
      .filter(|effect| !folder.join(effect).is_file())
      .count()
}

fn record_existing_imports(folders: &Folders) -> Result<(), String> {
   let mut record = read_record(folders.record);
   let Ok(entries) = fs::read_dir(folders.shaders) else {
      return Ok(());
   };
   let mut added = false;

   for entry in entries.flatten() {
      let folder = entry.path();
      let Some(marker) = read_marker(&folder) else {
         continue;
      };
      let Some(url) = marker.url.clone() else {
         continue;
      };

      if record.packs.iter().any(|pack| pack.key == marker.key) {
         continue;
      }

      record.packs.push(RecordedPack {
         key: marker.key,
         label: marker.label,
         url,
         folder: entry.file_name().to_string_lossy().into_owned(),
         effects: effect_paths(&folder),
      });
      added = true;
   }

   if added {
      write_record(folders.record, &record)?;
   }

   Ok(())
}

fn remember(folders: &Folders, plan: &Plan, folder: &str) -> Result<(), String> {
   let Some(url) = plan.url.clone() else {
      return Ok(());
   };
   let mut record = read_record(folders.record);
   let pack = RecordedPack {
      key: plan.key.clone(),
      label: plan.label.clone(),
      url,
      folder: folder.to_string(),
      effects: effect_paths(&folders.shaders.join(folder)),
   };

   record.packs.retain(|recorded| recorded.key != pack.key);
   record.packs.push(pack);
   write_record(folders.record, &record)
}

fn forget(folders: &Folders, folder: &str) -> Result<(), String> {
   let mut record = read_record(folders.record);
   let before = record.packs.len();

   record.packs.retain(|pack| pack.folder != folder);

   if record.packs.len() == before {
      return Ok(());
   }

   write_record(folders.record, &record)
}

fn effect_paths(folder: &Path) -> Vec<String> {
   wanted_files(folder)
      .map(|files| {
         files
            .iter()
            .filter(|file| has_extension(file, EFFECT_EXTENSIONS))
            .map(|file| file.to_string_lossy().replace('\\', "/"))
            .collect()
      })
      .unwrap_or_default()
}

fn read_record(path: &Path) -> Record {
   fs::read(path)
      .ok()
      .and_then(|bytes| serde_json::from_slice(&bytes).ok())
      .unwrap_or_default()
}

fn write_record(path: &Path, record: &Record) -> Result<(), String> {
   let bytes = serde_json::to_vec_pretty(record).map_err(|error| error.to_string())?;
   let partial = path.with_extension("json.partial");

   if let Some(parent) = path.parent() {
      fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
   }

   fs::write(&partial, bytes).map_err(|error| format!("{}: {error}", partial.display()))?;
   rename(&partial, path)
}

#[derive(Debug, PartialEq)]
enum LocalSource {
   Files(Vec<PathBuf>),
   Zip(PathBuf),
   Folder(PathBuf),
}

impl LocalSource {
   fn classify(paths: &[PathBuf]) -> Result<LocalSource, String> {
      let unusable = || "Pick .fx and .fxh files, one .zip, or one folder.".to_string();
      let are_effect_files = paths
         .iter()
         .all(|path| path.is_file() && has_extension(path, &["fx", "fxh"]));

      match paths {
         [] => Err(unusable()),
         [single] if single.is_dir() => Ok(LocalSource::Folder(single.clone())),
         [single] if single.is_file() && has_extension(single, &["zip"]) => Ok(LocalSource::Zip(single.clone())),
         _ if are_effect_files => Ok(LocalSource::Files(paths.to_vec())),
         _ => Err(unusable()),
      }
   }
}

// Where the new pack goes.
#[derive(Debug, PartialEq)]
enum Target {
   New(PathBuf),
   // An earlier import of the same source.
   Update(PathBuf),
   // A folder of that name placed by hand, which is backed up first.
   Replace(PathBuf),
}

fn target_for(shaders: &Path, plan: &Plan) -> Target {
   let same_source = fs::read_dir(shaders).ok().and_then(|entries| {
      entries
         .flatten()
         .map(|entry| entry.path())
         .find(|folder| read_marker(folder).is_some_and(|marker| marker.key == plan.key))
   });

   if let Some(folder) = same_source {
      return Target::Update(folder);
   }

   let wanted = shaders.join(&plan.name);

   if !wanted.exists() {
      return Target::New(wanted);
   }

   if read_marker(&wanted).is_none() {
      return Target::Replace(wanted);
   }

   // Another source already has the name.
   let free = (2..)
      .map(|number| shaders.join(format!("{} {number}", plan.name)))
      .find(|folder| !folder.exists())
      .unwrap_or(wanted);

   Target::New(free)
}

fn install(folders: &Folders, work: &Staging, tree: &Path, plan: &Plan) -> Result<Imported, String> {
   let files = wanted_files(tree).map_err(|error| format!("{}: {error}", tree.display()))?;
   let effects = files.iter().filter(|file| has_extension(file, EFFECT_EXTENSIONS)).count();
   let headers = files.iter().filter(|file| has_extension(file, HEADER_EXTENSIONS)).count();
   let is_usable = effects > 0 || (plan.accepts_headers_alone && headers > 0);

   if !is_usable {
      let source = if plan.url.is_some() { &plan.label } else { &plan.name };

      return Err(format!("No .fx effects were found in {source}."));
   }

   let pack = work.root.join("pack");

   for file in &files {
      let copy = pack.join(file);

      if let Some(parent) = copy.parent() {
         fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
      }

      fs::copy(tree.join(file), &copy).map_err(|error| format!("{}: {error}", file.display()))?;
   }

   fs::create_dir_all(folders.shaders).map_err(|error| format!("{}: {error}", folders.shaders.display()))?;

   let marker = Marker {
      key: plan.key.clone(),
      label: plan.label.clone(),
      url: plan.url.clone(),
      imported_at: now(),
   };
   let target = target_for(folders.shaders, plan);
   let updated = matches!(target, Target::Update(_));

   let folder = match target {
      Target::New(folder) => {
         write_marker(&pack, &marker)?;
         rename(&pack, &folder)?;
         folder
      }
      Target::Update(folder) | Target::Replace(folder) if plan.merge => {
         copy_over(&pack, &folder)?;
         write_marker(&folder, &marker)?;
         folder
      }
      Target::Update(folder) => {
         write_marker(&pack, &marker)?;
         // Swapped rather than deleted first: the old pack goes back if the new one
         // never takes its place (Staging).
         rename(&folder, &work.previous(&folder)?)?;
         rename(&pack, &folder)?;
         folder
      }
      Target::Replace(folder) => {
         write_marker(&pack, &marker)?;
         fs::create_dir_all(folders.backups).map_err(|error| format!("{}: {error}", folders.backups.display()))?;

         rename(&folder, &free_backup(folders.backups, &folder))?;
         rename(&pack, &folder)?;
         folder
      }
   };

   Ok(Imported {
      folder: folder.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default(),
      effects: count_effects(&folder),
      updated,
   })
}

// Every effect, header, texture and note under `root`, as paths relative to
// it. Hidden files, macOS zip metadata and links are skipped.
pub(crate) fn wanted_files(root: &Path) -> io::Result<Vec<PathBuf>> {
   let mut found = Vec::new();
   let mut pending = vec![PathBuf::new()];

   while let Some(relative) = pending.pop() {
      for entry in fs::read_dir(root.join(&relative))? {
         let entry = entry?;
         let name = entry.file_name();
         let name_text = name.to_string_lossy();
         let is_hidden = name_text.starts_with('.') || name_text == "__MACOSX";
         let kind = entry.file_type()?;

         if is_hidden || kind.is_symlink() {
            continue;
         }

         let path = relative.join(&name);

         if kind.is_dir() {
            pending.push(path);
         } else if kind.is_file() && is_wanted(&path) {
            found.push(path);
         }
      }
   }

   found.sort();
   Ok(found)
}

fn is_wanted(path: &Path) -> bool {
   let kinds = [EFFECT_EXTENSIONS, HEADER_EXTENSIONS, TEXTURE_EXTENSIONS, NOTE_EXTENSIONS];
   let stem = path
      .file_stem()
      .map(|stem| stem.to_string_lossy().to_uppercase())
      .unwrap_or_default();
   let is_note_name = path.extension().is_none() && NOTE_NAMES.iter().any(|name| stem.starts_with(name));

   kinds.iter().any(|extensions| has_extension(path, extensions)) || is_note_name
}

fn count_effects(folder: &Path) -> usize {
   wanted_files(folder)
      .map(|files| files.iter().filter(|file| has_extension(file, EFFECT_EXTENSIONS)).count())
      .unwrap_or(0)
}

fn copy_over(from: &Path, to: &Path) -> Result<(), String> {
   let files = wanted_files(from).map_err(|error| format!("{}: {error}", from.display()))?;

   for file in files {
      let copy = to.join(&file);

      if let Some(parent) = copy.parent() {
         fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
      }

      fs::copy(from.join(&file), &copy).map_err(|error| format!("{}: {error}", copy.display()))?;
   }

   Ok(())
}

// The folder's name and the time, numbered when that is taken.
pub(crate) fn free_backup(backups: &Path, folder: &Path) -> PathBuf {
   let name = format!("{} {}", display_name(folder), now());

   (1..)
      .map(|number| if number == 1 { backups.join(&name) } else { backups.join(format!("{name} {number}")) })
      .find(|backup| !backup.exists())
      .unwrap_or_else(|| backups.join(name))
}

fn read_marker(folder: &Path) -> Option<Marker> {
   let bytes = fs::read(folder.join(MARKER)).ok()?;

   serde_json::from_slice(&bytes).ok()
}

fn write_marker(folder: &Path, marker: &Marker) -> Result<(), String> {
   let path = folder.join(MARKER);
   let bytes = serde_json::to_vec_pretty(marker).map_err(|error| error.to_string())?;

   fs::create_dir_all(folder).map_err(|error| format!("{}: {error}", folder.display()))?;
   fs::write(&path, bytes).map_err(|error| format!("{}: {error}", path.display()))
}

fn rename(from: &Path, to: &Path) -> Result<(), String> {
   fs::rename(from, to).map_err(|error| format!("{} could not move to {}: {error}", from.display(), to.display()))
}

fn download(url: &str, to: &Path) -> Result<(), String> {
   let output = Command::new(CURL)
      .args([
         "--fail",
         "--silent",
         "--show-error",
         "--location",
         "--proto",
         "=https",
         "--proto-redir",
         "=https",
         "--max-time",
         DOWNLOAD_SECONDS,
         "--max-filesize",
         MAX_DOWNLOAD,
         "--output",
      ])
      .arg(to)
      .arg(url)
      .stdin(Stdio::null())
      .output()
      .map_err(|error| format!("curl could not run: {error}"))?;

   if output.status.success() {
      return Ok(());
   }

   Err(download_failure(output.status.code()))
}

fn download_failure(curl_exit: Option<i32>) -> String {
   match curl_exit {
      Some(22) => "GitHub has nothing at that link. Check it, and that the repo is public.".to_string(),
      Some(6 | 7) => "GitHub couldn't be reached. Check the internet connection.".to_string(),
      Some(28) => "The download took more than 5 minutes and was stopped.".to_string(),
      Some(63) => "The download is over 300 MB, too big for an effect pack.".to_string(),
      Some(code) => format!("The download failed (curl exit {code})."),
      None => "The download was stopped.".to_string(),
   }
}

fn unzip(archive: &Path, into: &Path) -> Result<(), String> {
   unzip_within(archive, into, MAX_UNPACKED_BYTES)
}

fn unzip_within(archive: &Path, into: &Path, max_bytes: u64) -> Result<(), String> {
   let listing = Command::new(UNZIP)
      .arg("-Zt")
      .arg(archive)
      .stdin(Stdio::null())
      .output()
      .map_err(|error| format!("unzip could not run: {error}"))?;

   if !listing.status.success() {
      return Err(format!("{} isn't a .zip PrismShade can open.", display_name(archive)));
   }

   let listing = String::from_utf8_lossy(&listing.stdout);
   let (Some(size), Some(files)) = (unpacked_size(&listing), listed_files(&listing)) else {
      return Err(format!("{} isn't a .zip PrismShade can open.", display_name(archive)));
   };
   let too_big = format!("{} unpacks to more than 1 GB, too big for an effect pack.", display_name(archive));

   if files > MAX_UNPACKED_FILES {
      return Err(format!("{} holds more than 50,000 files, too many for an effect pack.", display_name(archive)));
   }

   // The listing gives the sizes the archive declares, and unzip writes what
   // the data unpacks to whatever they say, so the archive is unpacked once
   // without writing anything first and what comes out is counted.
   if size > max_bytes || !unpacks_within(archive, max_bytes)? {
      return Err(too_big);
   }

   // unzip drops absolute paths and ".." parts, so nothing lands outside
   // `into`. Without input it skips a password-protected file instead of
   // waiting; exit 1 only reports warnings such as those.
   let status = Command::new(UNZIP)
      .args(["-qq", "-o"])
      .arg(archive)
      .arg("-d")
      .arg(into)
      .stdin(Stdio::null())
      .status()
      .map_err(|error| format!("unzip could not run: {error}"))?;

   if !matches!(status.code(), Some(0 | 1)) {
      return Err(format!("{} could not be unpacked.", display_name(archive)));
   }

   Ok(())
}

/// Whether everything in `archive` unpacks to at most `max_bytes`. unzip stops
/// as soon as the count goes over.
fn unpacks_within(archive: &Path, max_bytes: u64) -> Result<bool, String> {
   let mut child = Command::new(UNZIP)
      .arg("-p")
      .arg(archive)
      .stdin(Stdio::null())
      .stdout(Stdio::piped())
      .stderr(Stdio::null())
      .spawn()
      .map_err(|error| format!("unzip could not run: {error}"))?;
   // One byte past the limit is enough to know.
   let counted = match child.stdout.take() {
      Some(output) => io::copy(&mut output.take(max_bytes + 1), &mut io::sink()),
      None => Err(io::Error::other("unzip gave no output")),
   };

   let _ = child.kill();
   let _ = child.wait();

   let counted = counted.map_err(|error| format!("{} could not be read: {error}", display_name(archive)))?;

   Ok(counted <= max_bytes)
}

// From unzip's summary: "12 files, 34567 bytes uncompressed, 8910 bytes compressed:  74.2%".
fn unpacked_size(listing: &str) -> Option<u64> {
   let summary = listing.lines().last()?;
   let before = summary.split(" bytes uncompressed").next()?;

   before.rsplit(", ").next()?.trim().parse().ok()
}

// From the same summary: "12 files" or "1 file".
fn listed_files(listing: &str) -> Option<u64> {
   let summary = listing.lines().last()?;

   summary.split(' ').next()?.parse().ok()
}

// The one folder an archive unpacked into, as GitHub's archives do.
fn single_folder(folder: &Path) -> Option<PathBuf> {
   let entries: Vec<PathBuf> = fs::read_dir(folder)
      .ok()?
      .flatten()
      .filter(|entry| {
         let name = entry.file_name();
         let name = name.to_string_lossy();
         !name.starts_with('.') && name != "__MACOSX"
      })
      .map(|entry| entry.path())
      .collect();

   match entries.as_slice() {
      [only] if only.is_dir() => Some(only.clone()),
      _ => None,
   }
}

fn is_inside(folder: &Path, shaders: &Path) -> bool {
   let (Ok(folder), Ok(shaders)) = (folder.canonicalize(), shaders.canonicalize()) else {
      return false;
   };

   folder.starts_with(shaders)
}

// A folder name that stays one plain name.
fn folder_name(name: &str) -> String {
   let cleaned = name.replace(['/', ':'], "-");
   let cleaned = cleaned.trim().trim_start_matches('.').trim();

   if cleaned.is_empty() {
      "Imported effects".to_string()
   } else {
      cleaned.to_string()
   }
}

fn display_name(path: &Path) -> String {
   path.file_name()
      .map(|name| name.to_string_lossy().into_owned())
      .unwrap_or_else(|| path.display().to_string())
}

fn has_extension(path: &Path, extensions: &[&str]) -> bool {
   path.extension()
      .map(|extension| extension.to_string_lossy().to_lowercase())
      .is_some_and(|extension| extensions.contains(&extension.as_str()))
}

fn is_github_name(name: &str) -> bool {
   let is_dots = name == "." || name == "..";
   let is_allowed = |byte: u8| byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'_' | b'.');

   !name.is_empty() && !is_dots && name.bytes().all(is_allowed)
}

// A URL path segment with its %XX escapes decoded. Segments that would leave
// their folder are refused.
fn decode_segment(segment: &str) -> Option<String> {
   let bytes = segment.as_bytes();
   let mut decoded = Vec::with_capacity(bytes.len());
   let mut index = 0;

   while index < bytes.len() {
      if bytes[index] == b'%' {
         let hex = segment.get(index + 1..index + 3)?;

         decoded.push(u8::from_str_radix(hex, 16).ok()?);
         index += 3;
      } else {
         decoded.push(bytes[index]);
         index += 1;
      }
   }

   let text = String::from_utf8(decoded).ok()?;
   let leaves_folder = text == "." || text == ".." || text.contains(['/', '\\', '\0']);

   (!leaves_folder).then_some(text)
}

fn encode_path(path: &str) -> String {
   let encode = |byte: u8| {
      if byte.is_ascii_alphanumeric() || matches!(byte, b'-' | b'.' | b'_' | b'~' | b'/') {
         (byte as char).to_string()
      } else {
         format!("%{byte:02X}")
      }
   };

   path.bytes().map(encode).collect()
}

fn now() -> u64 {
   SystemTime::now()
      .duration_since(UNIX_EPOCH)
      .map(|elapsed| elapsed.as_secs())
      .unwrap_or(0)
}

// A folder for one import's downloads and unpacking, removed when it ends. A
// pack set aside for an update goes back to the Shaders folder first, when the
// new copy never took its place, whether the import failed or the launcher quit
// part-way; a folder holding one that could not go back is kept.
struct Staging {
   root: PathBuf,
   shaders: PathBuf,
}

impl Staging {
   // Clears what an interrupted import left behind first.
   fn new(folders: &Folders) -> Result<Staging, String> {
      let root = folders.staging.join("current");

      restore_set_aside(&root, folders.shaders)?;
      let _ = fs::remove_dir_all(folders.staging);
      fs::create_dir_all(&root).map_err(|error| format!("{}: {error}", root.display()))?;
      Ok(Staging {
         root,
         shaders: folders.shaders.to_path_buf(),
      })
   }

   /// Where `pack` waits while its update takes its place.
   fn previous(&self, pack: &Path) -> Result<PathBuf, String> {
      let name = pack.file_name().ok_or("A pack folder has no name.")?;

      Ok(self.folder(PREVIOUS)?.join(name))
   }

   fn folder(&self, name: &str) -> Result<PathBuf, String> {
      let folder = self.root.join(name);

      fs::create_dir_all(&folder).map_err(|error| format!("{}: {error}", folder.display()))?;
      Ok(folder)
   }
}

impl Drop for Staging {
   fn drop(&mut self) {
      if restore_set_aside(&self.root, &self.shaders).is_ok() {
         let _ = fs::remove_dir_all(&self.root);
      }
   }
}

/// Moves each pack set aside in `root` back to the Shaders folder, unless its
/// update took its place.
fn restore_set_aside(root: &Path, shaders: &Path) -> Result<(), String> {
   let Ok(entries) = fs::read_dir(root.join(PREVIOUS)) else {
      return Ok(());
   };

   for entry in entries.flatten() {
      let place = shaders.join(entry.file_name());

      if fs::symlink_metadata(&place).is_err() {
         rename(&entry.path(), &place)
            .map_err(|detail| format!("An earlier update could not put the old pack back: {detail}"))?;
      }
   }

   Ok(())
}

#[cfg(test)]
mod tests {
   use super::*;
   use std::os::unix::fs::symlink;

   fn scratch_directory(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-packs-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   fn write(path: &Path, text: &str) {
      fs::create_dir_all(path.parent().unwrap()).unwrap();
      fs::write(path, text).unwrap();
   }

   struct Setup {
      root: PathBuf,
      shaders: PathBuf,
      staging: PathBuf,
      backups: PathBuf,
      record: PathBuf,
   }

   impl Setup {
      fn new(name: &str) -> Setup {
         let root = scratch_directory(name);

         Setup {
            shaders: root.join("Shaders"),
            staging: root.join("Importing"),
            backups: root.join("Backups/Shaders"),
            record: root.join("Imported packs.json"),
            root,
         }
      }

      fn folders(&self) -> Folders<'_> {
         Folders {
            shaders: &self.shaders,
            staging: &self.staging,
            backups: &self.backups,
            record: &self.record,
         }
      }
   }

   impl Drop for Setup {
      fn drop(&mut self) {
         let _ = fs::remove_dir_all(&self.root);
      }
   }

   fn link(text: &str) -> GitHubLink {
      GitHubLink::parse(text).unwrap()
   }

   #[test]
   fn reads_a_repo_link_in_any_usual_form() {
      for text in [
         "https://github.com/crosire/reshade-shaders",
         "https://github.com/crosire/reshade-shaders/",
         "github.com/crosire/reshade-shaders.git",
         "http://www.github.com/crosire/reshade-shaders?tab=readme#top",
      ] {
         let parsed = link(text);

         assert_eq!(parsed.owner, "crosire", "{text}");
         assert_eq!(parsed.repo, "reshade-shaders", "{text}");
         assert_eq!(parsed.reference, None, "{text}");
         assert_eq!(parsed.path, "", "{text}");
         assert!(!parsed.is_file, "{text}");
      }
   }

   #[test]
   fn reads_a_folder_and_a_file_link() {
      let folder = link("https://github.com/owner/Pack/tree/main/Shaders/Deep%20Folder");
      let file = link("https://github.com/owner/Pack/blob/v2/Shaders/My%20Effect.fx");

      assert_eq!(folder.reference.as_deref(), Some("main"));
      assert_eq!(folder.path, "Shaders/Deep Folder");
      assert!(!folder.is_file);
      assert_eq!(file.reference.as_deref(), Some("v2"));
      assert_eq!(file.path, "Shaders/My Effect.fx");
      assert!(file.is_file);
   }

   #[test]
   fn reads_raw_file_links_with_either_branch_form() {
      let plain = link("https://raw.githubusercontent.com/owner/Pack/main/Shaders/A.fxh");
      let named = link("https://raw.githubusercontent.com/owner/Pack/refs/heads/dev/Shaders/A.fx");

      assert_eq!((plain.reference.as_deref(), plain.path.as_str()), (Some("main"), "Shaders/A.fxh"));
      assert_eq!((named.reference.as_deref(), named.path.as_str()), (Some("refs/heads/dev"), "Shaders/A.fx"));
      assert!(plain.is_file && named.is_file);
   }

   #[test]
   fn refuses_links_that_are_not_a_repo_folder_or_effect() {
      for text in [
         "",
         "https://gitlab.com/owner/repo",
         "https://github.com/owner",
         "https://github.com/owner/repo/issues/4",
         "https://github.com/owner/repo/blob/main/Textures/noise.png",
         "https://github.com/owner/repo/tree/main/%2E%2E/secret",
         "https://github.com/own er/repo",
         "https://raw.githubusercontent.com/owner/repo/main",
      ] {
         assert!(GitHubLink::parse(text).is_err(), "{text}");
      }
   }

   #[test]
   fn downloads_the_archive_or_the_raw_file() {
      assert_eq!(
         link("https://github.com/owner/Pack").archive_url(),
         "https://github.com/owner/Pack/archive/HEAD.zip"
      );
      assert_eq!(
         link("https://github.com/owner/Pack/tree/dev/Shaders").archive_url(),
         "https://github.com/owner/Pack/archive/dev.zip"
      );
      assert_eq!(
         link("https://github.com/owner/Pack/blob/main/Shaders/My Effect.fx").raw_url(),
         "https://raw.githubusercontent.com/owner/Pack/main/Shaders/My%20Effect.fx"
      );
   }

   #[test]
   fn names_the_pack_after_the_repo_folder_or_file() {
      assert_eq!(link("https://github.com/owner/CShade").plan().name, "CShade");
      assert_eq!(link("https://github.com/owner/CShade/tree/main/Shaders").plan().name, "CShade");
      assert_eq!(link("https://github.com/owner/CShade/tree/main/Shaders/Extras").plan().name, "Extras");
      assert_eq!(link("https://github.com/owner/CShade/blob/main/Shaders/Bloom.fx").plan().name, "Bloom");
   }

   #[test]
   fn the_same_source_on_another_branch_is_the_same_pack() {
      let main = link("https://github.com/Owner/CShade/tree/main/Shaders").plan();
      let dev = link("https://github.com/owner/cshade/tree/dev/Shaders").plan();
      let whole = link("https://github.com/owner/CShade").plan();

      assert_eq!(main.key, dev.key);
      assert_ne!(main.key, whole.key);
   }

   #[test]
   fn keeps_effects_headers_textures_and_notes_only() {
      let setup = Setup::new("wanted");
      let tree = setup.root.join("tree");

      write(&tree.join("Shaders/Bloom.fx"), "effect");
      write(&tree.join("Shaders/Include/Common.fxh"), "header");
      write(&tree.join("Shaders/Old.h"), "header");
      write(&tree.join("Textures/Dirt.PNG"), "image");
      write(&tree.join("Textures/Look.cube"), "lut");
      write(&tree.join("LICENSE"), "licence");
      write(&tree.join("README.md"), "readme");
      write(&tree.join("addon/Helper.addon64"), "binary");
      write(&tree.join("preset.ini"), "preset");
      write(&tree.join(".github/workflow.yml"), "ci");
      write(&tree.join("__MACOSX/Shaders/._Bloom.fx"), "metadata");
      write(&tree.join(".DS_Store"), "finder");
      symlink(tree.join("Shaders/Bloom.fx"), tree.join("Shaders/Linked.fx")).unwrap();

      let files = wanted_files(&tree).unwrap();

      assert_eq!(
         files,
         [
            "LICENSE",
            "README.md",
            "Shaders/Bloom.fx",
            "Shaders/Include/Common.fxh",
            "Shaders/Old.h",
            "Textures/Dirt.PNG",
            "Textures/Look.cube",
         ]
         .map(PathBuf::from)
      );
   }

   #[test]
   fn installs_a_pack_with_its_source_and_lists_it() {
      let setup = Setup::new("install");
      let tree = setup.root.join("Pack");

      write(&tree.join("Shaders/Bloom.fx"), "effect");
      write(&tree.join("Shaders/Blur.fx"), "effect");
      write(&tree.join("Textures/Dirt.png"), "image");

      let plan = link("https://github.com/owner/Pack").plan();
      let work = Staging::new(&setup.folders()).unwrap();
      let imported = install(&setup.folders(), &work, &tree, &plan).unwrap();

      assert_eq!(imported, Imported { folder: "Pack".into(), effects: 2, updated: false });
      assert!(setup.shaders.join("Pack/Textures/Dirt.png").is_file());

      let packs = list(&setup.shaders);

      assert_eq!(packs.len(), 1);
      assert_eq!(packs[0].folder, "Pack");
      assert_eq!(packs[0].label, "github.com/owner/Pack");
      assert_eq!(packs[0].url.as_deref(), Some("https://github.com/owner/Pack"));
      assert_eq!(packs[0].effects, 2);
   }

   #[test]
   fn importing_the_same_source_again_replaces_it() {
      let setup = Setup::new("update");
      let plan = link("https://github.com/owner/Pack").plan();
      let first = setup.root.join("first");
      let second = setup.root.join("second");

      write(&first.join("Shaders/Old.fx"), "old");
      write(&second.join("Shaders/New.fx"), "new");

      install(&setup.folders(), &Staging::new(&setup.folders()).unwrap(), &first, &plan).unwrap();
      let imported = install(&setup.folders(), &Staging::new(&setup.folders()).unwrap(), &second, &plan).unwrap();

      assert!(imported.updated);
      assert!(setup.shaders.join("Pack/Shaders/New.fx").is_file());
      assert!(!setup.shaders.join("Pack/Shaders/Old.fx").exists());
      assert_eq!(list(&setup.shaders).len(), 1);
   }

   #[test]
   fn an_update_cut_off_between_its_moves_gets_the_old_pack_back() {
      let setup = Setup::new("cut-off");
      let plan = link("https://github.com/owner/Pack").plan();
      let first = setup.root.join("first");
      let other = setup.root.join("other");

      write(&first.join("Shaders/Old.fx"), "old");
      write(&other.join("Shaders/Other.fx"), "other");
      install(&setup.folders(), &Staging::new(&setup.folders()).unwrap(), &first, &plan).unwrap();

      // What a launcher that quit after moving the old pack aside, before the new
      // one took its place, leaves behind.
      let aside = setup.staging.join("current").join(PREVIOUS).join("Pack");
      fs::create_dir_all(aside.parent().unwrap()).unwrap();
      fs::rename(setup.shaders.join("Pack"), &aside).unwrap();

      let other_plan = link("https://github.com/owner/Other").plan();
      install(&setup.folders(), &Staging::new(&setup.folders()).unwrap(), &other, &other_plan).unwrap();

      assert!(setup.shaders.join("Pack/Shaders/Old.fx").is_file());
      assert_eq!(list(&setup.shaders).len(), 2);
   }

   #[test]
   fn a_pack_set_aside_goes_back_unless_its_place_was_taken() {
      let setup = Setup::new("set-aside");
      let installed = setup.shaders.join("Pack");
      let replaced = setup.shaders.join("Replaced");

      write(&installed.join("Old.fx"), "old");
      write(&replaced.join("Old.fx"), "old");

      let work = Staging::new(&setup.folders()).unwrap();
      fs::rename(&installed, work.previous(&installed).unwrap()).unwrap();
      fs::rename(&replaced, work.previous(&replaced).unwrap()).unwrap();
      write(&replaced.join("New.fx"), "new");
      drop(work);

      assert!(installed.join("Old.fx").is_file(), "a failed update puts the old pack back");
      assert!(replaced.join("New.fx").is_file());
      assert!(!replaced.join("Old.fx").exists(), "a finished update keeps the new pack");
      assert!(!setup.staging.join("current").exists());
   }

   #[test]
   fn a_hand_placed_folder_of_the_same_name_is_backed_up_first() {
      let setup = Setup::new("replace");
      let tree = setup.root.join("tree");

      write(&setup.shaders.join("Pack/Shaders/Mine.fx"), "hand placed");
      write(&tree.join("Shaders/New.fx"), "new");

      let imported = install(
         &setup.folders(),
         &Staging::new(&setup.folders()).unwrap(),
         &tree,
         &link("https://github.com/owner/Pack").plan(),
      )
      .unwrap();

      let backups: Vec<PathBuf> = fs::read_dir(&setup.backups).unwrap().flatten().map(|entry| entry.path()).collect();

      assert!(!imported.updated);
      assert!(setup.shaders.join("Pack/Shaders/New.fx").is_file());
      assert_eq!(backups.len(), 1);
      assert!(backups[0].join("Shaders/Mine.fx").is_file());
   }

   #[test]
   fn another_source_with_the_same_name_gets_its_own_folder() {
      let setup = Setup::new("collide");
      let tree = setup.root.join("tree");

      write(&tree.join("Shaders/A.fx"), "effect");

      let folders = setup.folders();
      let first = install(&folders, &Staging::new(&setup.folders()).unwrap(), &tree, &link("github.com/one/Pack").plan()).unwrap();
      let second = install(&folders, &Staging::new(&setup.folders()).unwrap(), &tree, &link("github.com/two/Pack").plan()).unwrap();

      assert_eq!(first.folder, "Pack");
      assert_eq!(second.folder, "Pack 2");
      assert_eq!(list(&setup.shaders).len(), 2);
   }

   #[test]
   fn loose_files_add_to_one_pack() {
      let setup = Setup::new("loose");
      let first = setup.root.join("Bloom.fx");
      let second = setup.root.join("Blur.fx");
      let header = setup.root.join("Common.fxh");

      write(&first, "bloom one");
      write(&second, "blur");
      write(&header, "header");

      import_paths(&setup.folders(), &[first.clone(), header]).unwrap();
      write(&first, "bloom two");
      let imported = import_paths(&setup.folders(), &[first, second]).unwrap();

      let pack = setup.shaders.join(LOOSE_FILES_PACK);

      assert_eq!(imported.effects, 2);
      assert!(pack.join("Common.fxh").is_file());
      assert_eq!(fs::read_to_string(pack.join("Bloom.fx")).unwrap(), "bloom two");
   }

   #[test]
   fn a_zip_installs_under_its_own_name() {
      let setup = Setup::new("zip");
      let source = setup.root.join("source");

      write(&source.join("Cool Pack/Shaders/Glow.fx"), "effect");
      write(&source.join("Cool Pack/Textures/Glow.png"), "image");

      let archive = setup.root.join("Downloaded.zip");
      let zipped = Command::new("/usr/bin/ditto")
         .args(["-c", "-k", "--keepParent"])
         .arg(source.join("Cool Pack"))
         .arg(&archive)
         .status()
         .unwrap();

      assert!(zipped.success());

      let imported = import_paths(&setup.folders(), &[archive]).unwrap();

      assert_eq!(imported.folder, "Downloaded");
      assert!(setup.shaders.join("Downloaded/Shaders/Glow.fx").is_file());
      assert!(setup.shaders.join("Downloaded/Textures/Glow.png").is_file());
      assert!(!setup.staging.join("current").exists());
   }

   #[test]
   fn a_folder_without_effects_is_refused() {
      let setup = Setup::new("empty");
      let folder = setup.root.join("Docs");

      write(&folder.join("README.md"), "no effects");

      let error = import_paths(&setup.folders(), &[folder]).unwrap_err();

      assert_eq!(error, "No .fx effects were found in Docs.");
      assert!(list(&setup.shaders).is_empty());
   }

   #[test]
   fn a_folder_already_in_the_shaders_folder_is_refused() {
      let setup = Setup::new("inside");
      let folder = setup.shaders.join("Pack");

      write(&folder.join("Shaders/A.fx"), "effect");

      assert!(import_paths(&setup.folders(), &[folder]).is_err());
   }

   #[test]
   fn picks_are_files_one_zip_or_one_folder() {
      let setup = Setup::new("classify");
      let effect = setup.root.join("A.fx");
      let header = setup.root.join("A.fxh");
      let archive = setup.root.join("Pack.zip");
      let texture = setup.root.join("Dirt.png");

      for file in [&effect, &header, &archive, &texture] {
         write(file, "x");
      }

      assert_eq!(
         LocalSource::classify(&[effect.clone(), header.clone()]),
         Ok(LocalSource::Files(vec![effect.clone(), header]))
      );
      assert_eq!(LocalSource::classify(&[archive.clone()]), Ok(LocalSource::Zip(archive.clone())));
      assert_eq!(LocalSource::classify(&[setup.root.clone()]), Ok(LocalSource::Folder(setup.root.clone())));
      assert!(LocalSource::classify(&[effect, archive]).is_err());
      assert!(LocalSource::classify(&[texture]).is_err());
      assert!(LocalSource::classify(&[]).is_err());
   }

   #[test]
   fn removes_only_imported_packs() {
      let setup = Setup::new("remove");
      let tree = setup.root.join("tree");

      write(&tree.join("Shaders/A.fx"), "effect");
      write(&setup.shaders.join("Mine/Shaders/B.fx"), "hand placed");
      install(&setup.folders(), &Staging::new(&setup.folders()).unwrap(), &tree, &link("github.com/owner/Pack").plan()).unwrap();

      assert!(remove(&setup.folders(), "Mine").is_err());
      assert!(remove(&setup.folders(), "../Shaders").is_err());
      assert!(remove(&setup.folders(), "").is_err());
      remove(&setup.folders(), "Pack").unwrap();

      assert!(!setup.shaders.join("Pack").exists());
      assert!(setup.shaders.join("Mine/Shaders/B.fx").is_file());
   }

   #[test]
   fn reads_the_unpacked_size_from_the_listing() {
      assert_eq!(unpacked_size("5 files, 327 bytes uncompressed, 175 bytes compressed:  46.5%\n"), Some(327));
      assert_eq!(unpacked_size("not a listing"), None);
      assert_eq!(listed_files("5 files, 327 bytes uncompressed, 175 bytes compressed:  46.5%\n"), Some(5));
      assert_eq!(listed_files("1 file, 3 bytes uncompressed, 5 bytes compressed:  -66.7%\n"), Some(1));
      assert_eq!(listed_files("not a listing"), None);
   }

   // Pack/Big.fx, 131072 bytes of "A" deflated to 145, as Python's zipfile writes it.
   const DEFLATED_ZIP: [u8; 265] = [
         0x50, 0x4b, 0x03, 0x04, 0x14, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x3e, 0x5d, 0x76, 0xaa,
         0xc3, 0x0f, 0x91, 0x00, 0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x50, 0x61,
         0x63, 0x6b, 0x2f, 0x42, 0x69, 0x67, 0x2e, 0x66, 0x78, 0xed, 0xc1, 0x31, 0x01, 0x00, 0x00, 0x00,
         0xc2, 0xa0, 0x6c, 0xeb, 0x5f, 0xca, 0xc3, 0x1a, 0x40, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0xdc, 0x00, 0x50, 0x4b, 0x01, 0x02, 0x14, 0x03,
         0x14, 0x00, 0x00, 0x00, 0x08, 0x00, 0x00, 0x00, 0x3e, 0x5d, 0x76, 0xaa, 0xc3, 0x0f, 0x91, 0x00,
         0x00, 0x00, 0x00, 0x00, 0x02, 0x00, 0x0b, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
         0x00, 0x00, 0xa4, 0x01, 0x00, 0x00, 0x00, 0x00, 0x50, 0x61, 0x63, 0x6b, 0x2f, 0x42, 0x69, 0x67,
         0x2e, 0x66, 0x78, 0x50, 0x4b, 0x05, 0x06, 0x00, 0x00, 0x00, 0x00, 0x01, 0x00, 0x01, 0x00, 0x39,
         0x00, 0x00, 0x00, 0xba, 0x00, 0x00, 0x00, 0x00, 0x00,
   ];

   #[test]
   fn an_archive_is_held_to_the_size_it_unpacks_to_not_the_size_it_declares() {
      let setup = Setup::new("declared");
      let honest = setup.root.join("Honest.zip");
      let understated = setup.root.join("Understated.zip");
      let mut lying = DEFLATED_ZIP.to_vec();
      let central = lying.windows(4).position(|bytes| bytes == b"PK\x01\x02").unwrap();

      // Both of its records say the file unpacks to one byte.
      lying[22..26].copy_from_slice(&1u32.to_le_bytes());
      lying[central + 24..central + 28].copy_from_slice(&1u32.to_le_bytes());
      fs::write(&honest, DEFLATED_ZIP).unwrap();
      fs::write(&understated, &lying).unwrap();

      let within = setup.root.join("within");
      let over = setup.root.join("over");
      fs::create_dir_all(&within).unwrap();
      fs::create_dir_all(&over).unwrap();

      assert!(unzip_within(&honest, &within, 1 << 20).is_ok());
      assert_eq!(fs::metadata(within.join("Pack/Big.fx")).unwrap().len(), 131072);
      assert!(unzip_within(&honest, &over, 1 << 16).is_err(), "the honest archive is over a smaller limit");
      assert!(unzip_within(&understated, &over, 1 << 16).is_err());
      assert_eq!(fs::read_dir(&over).unwrap().count(), 0, "nothing is written before the size is known");
   }

   #[test]
   fn explains_download_failures() {
      assert!(download_failure(Some(22)).contains("nothing at that link"));
      assert!(download_failure(Some(6)).contains("couldn't be reached"));
      assert!(download_failure(Some(63)).contains("300 MB"));
   }

   // Installs `files` as a pack imported from `url`, as import_link would after its download.
   fn import_from(folders: &Folders, url: &str, files: &[(&str, &str)]) -> Result<Imported, String> {
      let name = url.rsplit('/').next().unwrap_or("pack").to_string();
      let source = folders.staging.parent().unwrap().join("sources").join(&name);
      let _ = fs::remove_dir_all(&source);

      for (file, text) in files {
         write(&source.join(file), text);
      }

      let plan = Plan {
         name: name.clone(),
         key: format!("github:test/{}", name.to_lowercase()),
         label: format!("github.com/test/{name}"),
         url: Some(url.to_string()),
         merge: false,
         accepts_headers_alone: false,
      };
      let work = Staging::new(folders)?;
      let imported = install(folders, &work, &source, &plan)?;

      remember(folders, &plan, &imported.folder)?;
      Ok(imported)
   }

   const QUINT: &str = "https://github.com/test/qUINT";
   const QUINT_FILES: &[(&str, &str)] = &[
      ("Shaders/qUINT_ssr.fx", "ssr"),
      ("Shaders/qUINT_mxao.fx", "mxao"),
      ("Shaders/qUINT_common.fxh", "common"),
   ];

   #[test]
   fn leaves_complete_packs_alone() {
      let setup = Setup::new("repair-complete");
      let folders = setup.folders();

      import_from(&folders, QUINT, QUINT_FILES).unwrap();

      let repairs = repair_with(&folders, |_| panic!("nothing should be pulled"));

      assert!(repairs.is_empty());
   }

   #[test]
   fn pulls_again_a_pack_whose_folder_is_gone() {
      let setup = Setup::new("repair-folder");
      let folders = setup.folders();
      let imported = import_from(&folders, QUINT, QUINT_FILES).unwrap();

      fs::remove_dir_all(setup.shaders.join(&imported.folder)).unwrap();

      let repairs = repair_with(&folders, |url| {
         assert_eq!(url, QUINT);
         import_from(&folders, url, QUINT_FILES)
      });

      assert_eq!(repairs.len(), 1);
      assert_eq!(repairs[0].missing, 2);
      assert!(repairs[0].outcome.is_ok());
      assert!(setup.shaders.join(&imported.folder).join("Shaders/qUINT_ssr.fx").is_file());
   }

   #[test]
   fn pulls_again_a_pack_missing_one_effect() {
      let setup = Setup::new("repair-file");
      let folders = setup.folders();
      let imported = import_from(&folders, QUINT, QUINT_FILES).unwrap();
      let ssr = setup.shaders.join(&imported.folder).join("Shaders/qUINT_ssr.fx");

      fs::remove_file(&ssr).unwrap();

      let repairs = repair_with(&folders, |url| import_from(&folders, url, QUINT_FILES));

      assert_eq!(repairs.len(), 1);
      assert_eq!(repairs[0].missing, 1);
      assert!(ssr.is_file());
      assert!(repair_with(&folders, |_| panic!("repaired once")).is_empty());
   }

   #[test]
   fn a_pack_removed_in_the_launcher_stays_removed() {
      let setup = Setup::new("repair-removed");
      let folders = setup.folders();
      let imported = import_from(&folders, QUINT, QUINT_FILES).unwrap();

      remove(&folders, &imported.folder).unwrap();

      assert!(repair_with(&folders, |_| panic!("a removed pack is pulled")).is_empty());
   }

   #[test]
   fn records_packs_imported_before_the_record_existed() {
      let setup = Setup::new("repair-earlier");
      let folders = setup.folders();
      let imported = import_from(&folders, QUINT, QUINT_FILES).unwrap();

      fs::remove_file(&setup.record).unwrap();
      assert!(repair_with(&folders, |_| panic!("the pack is whole")).is_empty());
      assert!(setup.record.is_file());

      fs::remove_file(setup.shaders.join(&imported.folder).join("Shaders/qUINT_mxao.fx")).unwrap();

      let repairs = repair_with(&folders, |url| import_from(&folders, url, QUINT_FILES));

      assert_eq!(repairs.len(), 1);
      assert!(repairs[0].outcome.is_ok());
   }

   #[test]
   fn a_failed_pull_is_reported_and_the_other_packs_still_repaired() {
      let setup = Setup::new("repair-failed");
      let folders = setup.folders();
      let first = import_from(&folders, QUINT, QUINT_FILES).unwrap();
      let other = import_from(&folders, "https://github.com/test/Other", &[("Other.fx", "o")]).unwrap();

      fs::remove_dir_all(setup.shaders.join(&first.folder)).unwrap();
      fs::remove_dir_all(setup.shaders.join(&other.folder)).unwrap();

      let repairs = repair_with(&folders, |url| {
         if url == QUINT {
            Err("GitHub could not be reached.".to_string())
         } else {
            import_from(&folders, url, &[("Other.fx", "o")])
         }
      });

      assert_eq!(repairs.len(), 2);
      assert!(repairs.iter().any(|repair| repair.outcome.is_err()));
      assert!(setup.shaders.join(&other.folder).join("Other.fx").is_file());
   }

   #[test]
   fn hand_placed_and_local_packs_are_never_pulled() {
      let setup = Setup::new("repair-local");
      let folders = setup.folders();

      write(&setup.shaders.join("Mine/Mine.fx"), "mine");

      let work = Staging::new(&folders).unwrap();
      let source = setup.root.join("picked");

      write(&source.join("Local.fx"), "local");
      install(&folders, &work, &source, &Plan::local("Local")).unwrap();
      drop(work);
      fs::remove_dir_all(setup.shaders.join("Mine")).unwrap();
      fs::remove_dir_all(setup.shaders.join("Local")).unwrap();

      assert!(repair_with(&folders, |_| panic!("only linked packs can be pulled")).is_empty());
   }

   // Reaches GitHub, so it only runs when asked: cargo test -- --ignored
   #[test]
   #[ignore]
   fn imports_from_github() {
      let setup = Setup::new("github");
      let folders = setup.folders();

      let repo = import_link(&folders, "https://github.com/crosire/reshade-shaders/tree/slim").unwrap();
      let header = import_link(&folders, "https://github.com/crosire/reshade-shaders/blob/slim/Shaders/ReShade.fxh").unwrap();

      assert!(repo.effects > 0, "{repo:?}");
      assert!(setup.shaders.join("reshade-shaders/Shaders/ReShade.fxh").is_file());
      assert_eq!(header.folder, "ReShade");
      assert!(setup.shaders.join("ReShade/ReShade.fxh").is_file());
      assert!(import_link(&folders, "https://github.com/crosire/reshade-shaders/tree/slim/NoSuchFolder").is_err());

      let default_branch = import_link(&folders, "https://github.com/crosire/reshade-shaders").unwrap();

      assert!(default_branch.updated, "the same repo on its default branch updates the pack");
      assert_eq!(default_branch.folder, "reshade-shaders");
   }
}
