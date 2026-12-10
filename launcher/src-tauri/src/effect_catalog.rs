// Effect packs PrismShade knows how to get in one click (ADR 0052). Each is
// downloaded from its author's own GitHub repo at a commit whose files were
// hashed here, so an install is the author's release byte for byte, and is never
// copied into PrismShade, mirrored, or changed on the way in. The importer
// (effect_packs) does the installing; this module names the packs, checks what a
// download holds, and reports what the Shaders folder has.

use std::collections::{HashMap, HashSet};
use std::fs;
use std::io::{self, Read};
use std::path::{Path, PathBuf};

use serde::Serialize;
use sha2::{Digest, Sha256};

use crate::effect_packs::{self, Folders, Imported};

const EFFECT_EXTENSION: &str = "fx";
const HEADER_EXTENSION: &str = "fxh";
// Bounds a look through a Shaders folder; the biggest libraries hold a few thousand files.
const MAX_SCANNED_ENTRIES: usize = 200_000;
const HASH_BUFFER_BYTES: usize = 64 * 1024;

#[derive(Clone, Copy)]
pub struct PackFile {
   // Inside the author's repo.
   pub path: &'static str,
   pub sha256: &'static str,
}

pub struct CatalogPack {
   pub id: &'static str,
   pub name: &'static str,
   pub author: &'static str,
   pub summary: &'static str,
   pub licence: &'static str,
   pub source_url: &'static str,
   // The author's repo at the commit `files` were hashed from.
   pub pinned_link: &'static str,
   // Every file an import of the pinned link installs. Effect and header file names
   // are unique within a pack.
   pub files: &'static [PackFile],
}

impl CatalogPack {
   // Effects and headers, the files the runtime reads and the ones a person could edit.
   fn code_files(&self) -> impl Iterator<Item = &PackFile> {
      self.files.iter().filter(|file| is_code(Path::new(file.path)))
   }

   fn effect_names(&self) -> Vec<String> {
      self.files
         .iter()
         .map(|file| Path::new(file.path))
         .filter(|path| has_extension(path, EFFECT_EXTENSION))
         .map(file_name)
         .collect()
   }
}

const QUINT: CatalogPack = CatalogPack {
   id: "quint",
   name: "qUINT",
   author: "Marty McFly",
   summary: "SSR reflections, MXAO ambient occlusion, depth of field, bloom, sharpening and more.",
   licence: "Copyright Pascal Gilcher / Marty McFly, all rights reserved. The author lists qUINT in ReShade's installer, so PrismShade \
gets it the same way, from the author's page, and never changes or re-hosts it.",
   source_url: "https://github.com/martymcmodding/qUINT",
   pinned_link: "https://github.com/martymcmodding/qUINT/tree/98fed77b26669202027f575a6d8f590426c21ebd",
   files: &[
      PackFile { path: "README.md", sha256: "1c7ca8f060d58199e0b524cc6e686c4939c833294ab744e3a337a05971747085" },
      PackFile { path: "Shaders/qUINT_bloom.fx", sha256: "8973665f7db55018bc1c0585bc1aa569c25c916e2012be255835c200cb102d8e" },
      PackFile { path: "Shaders/qUINT_common.fxh", sha256: "30cf03a1869e33e9b92f09f79ac9217c001472d014ab91ef3e87e0d41e3f55ec" },
      PackFile { path: "Shaders/qUINT_deband.fx", sha256: "cd159a816bbcd78bd86d4a3a699817bd37c20df3d25495a55f789325f69f3bab" },
      PackFile { path: "Shaders/qUINT_dof.fx", sha256: "460e52412b70b96bfe2adf6ad058733b2504fa450cf2a3f2db391611642dd7a1" },
      PackFile { path: "Shaders/qUINT_lightroom.fx", sha256: "99a0d6ffadca4ab8af74415580a1810dc9d28031ddac942936137ea2c114c53c" },
      PackFile { path: "Shaders/qUINT_mxao.fx", sha256: "fdd84443706a92753ac255d9912ceb5f8e03a4bba88ddfb06a85b5654a9590e1" },
      PackFile { path: "Shaders/qUINT_sharp.fx", sha256: "71f4b879a88946bc667b2e69644dbbf518cf3eaac7600df00e89ccda6a3c21de" },
      PackFile { path: "Shaders/qUINT_ssr.fx", sha256: "41accc9496acd27d5a2ab9c040f7ef8e98ea546fdf097d9aebcefc5b15a3c877" },
   ],
};

const PACKS: &[CatalogPack] = &[QUINT];

#[derive(Clone, Copy, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub enum PackState {
   // None of its effects are in the Shaders folder.
   Missing,
   // Some are, but not all.
   Partial,
   // All are, and at least one differs from the author's release.
   Changed,
   // All are, as the author released them.
   Ready,
}

#[derive(Clone, Debug, PartialEq, Serialize)]
#[serde(rename_all = "camelCase")]
pub struct CatalogEntry {
   pub id: String,
   pub name: String,
   pub author: String,
   pub summary: String,
   pub licence: String,
   pub source_url: String,
   // The .fx files it brings, as presets name them.
   pub effects: Vec<String>,
   pub state: PackState,
   // File names not found anywhere in the Shaders folder.
   pub missing_files: Vec<String>,
   // Copies that differ from the release, as paths inside the Shaders folder.
   pub changed_files: Vec<String>,
}

struct Inspection {
   state: PackState,
   missing: Vec<String>,
   changed: Vec<PathBuf>,
}

/// Every pack with what the Shaders folder holds of it.
pub fn list(shaders: &Path) -> Vec<CatalogEntry> {
   PACKS
      .iter()
      .map(|pack| {
         let inspection = inspect(shaders, pack);

         CatalogEntry {
            id: pack.id.to_string(),
            name: pack.name.to_string(),
            author: pack.author.to_string(),
            summary: pack.summary.to_string(),
            licence: pack.licence.to_string(),
            source_url: pack.source_url.to_string(),
            effects: pack.effect_names(),
            state: inspection.state,
            missing_files: inspection.missing,
            changed_files: inspection.changed.iter().map(|path| path.to_string_lossy().into_owned()).collect(),
         }
      })
      .collect()
}

/// The author's page, which opens in the browser.
pub fn source_url(id: &str) -> Result<&'static str, String> {
   find(id).map(|pack| pack.source_url)
}

/// Gets a pack from its author and installs it, or puts it back as released.
/// Edited copies are kept in the backups first.
pub fn install(folders: &Folders, id: &str) -> Result<Imported, String> {
   install_pack(folders, find(id)?)
}

fn install_pack(folders: &Folders, pack: &CatalogPack) -> Result<Imported, String> {
   let inspection = inspect(folders.shaders, pack);

   back_up(folders, pack, &inspection.changed)?;
   effect_packs::import_link_checked(folders, pack.pinned_link, &|tree| verify_tree(pack, tree))
}

fn find(id: &str) -> Result<&'static CatalogPack, String> {
   PACKS.iter().find(|pack| pack.id == id).ok_or_else(|| format!("PrismShade has no pack called {id}."))
}

// The download is the release the hashes were taken from, with nothing added, left out or altered.
fn verify_tree(pack: &CatalogPack, tree: &Path) -> Result<(), String> {
   let found: Vec<String> = effect_packs::wanted_files(tree)
      .map_err(|error| format!("{}: {error}", tree.display()))?
      .iter()
      .map(|path| path.to_string_lossy().into_owned())
      .collect();
   let mut expected: Vec<&str> = pack.files.iter().map(|file| file.path).collect();

   expected.sort_unstable();

   if found != expected {
      return Err(format!(
         "GitHub's copy of {} holds different files than the release PrismShade checked, so nothing was installed.",
         pack.name
      ));
   }

   for file in pack.files {
      let matches = hash_file(&tree.join(file.path)).is_ok_and(|hash| hash == file.sha256);

      if !matches {
         return Err(format!(
            "{} from GitHub doesn't match the release PrismShade checked, so nothing was installed.",
            file.path
         ));
      }
   }

   Ok(())
}

// A pack's effects and headers anywhere in the Shaders folder, matched by file
// name as presets and #include find them. Any copy that differs from the
// release marks the pack Changed, since the runtime may load either.
fn inspect(shaders: &Path, pack: &CatalogPack) -> Inspection {
   let expected: HashMap<String, &str> = pack
      .code_files()
      .map(|file| (file_name(Path::new(file.path)), file.sha256))
      .collect();
   let mut found: HashSet<String> = HashSet::new();
   let mut changed: Vec<PathBuf> = Vec::new();

   for relative in files_below(shaders) {
      let name = file_name(&relative);

      let Some(release_hash) = expected.get(&name) else {
         continue;
      };

      found.insert(name);

      let is_release = hash_file(&shaders.join(&relative)).is_ok_and(|hash| hash == *release_hash);

      if !is_release {
         changed.push(relative);
      }
   }

   changed.sort();

   let mut missing: Vec<String> = expected.keys().filter(|name| !found.contains(*name)).cloned().collect();

   missing.sort();

   let state = if found.is_empty() {
      PackState::Missing
   } else if !missing.is_empty() {
      PackState::Partial
   } else if !changed.is_empty() {
      PackState::Changed
   } else {
      PackState::Ready
   };

   Inspection { state, missing, changed }
}

// Edited copies go to the backups, under their paths in the Shaders folder,
// before an install puts the release back.
fn back_up(folders: &Folders, pack: &CatalogPack, changed: &[PathBuf]) -> Result<(), String> {
   if changed.is_empty() {
      return Ok(());
   }

   let destination = effect_packs::free_backup(folders.backups, Path::new(&format!("{} before repair", pack.name)));

   for relative in changed {
      let copy = destination.join(relative);

      if let Some(parent) = copy.parent() {
         fs::create_dir_all(parent).map_err(|error| format!("{}: {error}", parent.display()))?;
      }

      fs::copy(folders.shaders.join(relative), &copy).map_err(|error| format!("{}: {error}", relative.display()))?;
   }

   Ok(())
}

// Paths below `root`, relative to it. Hidden entries and links are skipped.
fn files_below(root: &Path) -> Vec<PathBuf> {
   let mut files = Vec::new();
   let mut pending = vec![PathBuf::new()];
   let mut scanned = 0;

   while let Some(relative) = pending.pop() {
      let Ok(entries) = fs::read_dir(root.join(&relative)) else {
         continue;
      };

      for entry in entries.flatten() {
         scanned += 1;

         if scanned > MAX_SCANNED_ENTRIES {
            return files;
         }

         let name = entry.file_name();
         let is_hidden = name.to_string_lossy().starts_with('.');
         let Ok(kind) = entry.file_type() else {
            continue;
         };

         if is_hidden || kind.is_symlink() {
            continue;
         }

         let path = relative.join(&name);

         if kind.is_dir() {
            pending.push(path);
         } else if kind.is_file() {
            files.push(path);
         }
      }
   }

   files
}

fn hash_file(path: &Path) -> io::Result<String> {
   let mut file = fs::File::open(path)?;
   let mut hasher = Sha256::new();
   let mut buffer = vec![0_u8; HASH_BUFFER_BYTES];

   loop {
      let read = file.read(&mut buffer)?;

      if read == 0 {
         break;
      }

      hasher.update(&buffer[..read]);
   }

   Ok(format!("{:x}", hasher.finalize()))
}

fn is_code(path: &Path) -> bool {
   has_extension(path, EFFECT_EXTENSION) || has_extension(path, HEADER_EXTENSION)
}

fn has_extension(path: &Path, extension: &str) -> bool {
   path.extension().is_some_and(|found| found == extension)
}

fn file_name(path: &Path) -> String {
   path.file_name().map(|name| name.to_string_lossy().into_owned()).unwrap_or_default()
}

#[cfg(test)]
mod tests {
   use std::cell::RefCell;

   use super::*;

   // SHA-256 of the three bytes "abc", a published test vector.
   const ABC: &str = "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad";

   const TEST_PACK: CatalogPack = CatalogPack {
      id: "test",
      name: "Test",
      author: "Someone",
      summary: "A pack for tests.",
      licence: "None.",
      source_url: "https://example.invalid/test",
      pinned_link: "https://github.com/owner/test/tree/0000000000000000000000000000000000000000",
      files: &[
         PackFile { path: "README.md", sha256: ABC },
         PackFile { path: "Shaders/Test.fx", sha256: ABC },
         PackFile { path: "Shaders/Test.fxh", sha256: ABC },
      ],
   };

   fn scratch_directory(name: &str) -> PathBuf {
      let directory = std::env::temp_dir().join(format!("prismshade-catalog-{name}-{}", std::process::id()));
      let _ = fs::remove_dir_all(&directory);
      fs::create_dir_all(&directory).unwrap();
      directory
   }

   fn write(path: &Path, text: &str) {
      fs::create_dir_all(path.parent().unwrap()).unwrap();
      fs::write(path, text).unwrap();
   }

   fn write_release(root: &Path) {
      for file in TEST_PACK.files {
         write(&root.join(file.path), "abc");
      }
   }

   #[test]
   fn hashes_like_the_published_test_vector() {
      let root = scratch_directory("hash");
      write(&root.join("abc.txt"), "abc");

      assert_eq!(hash_file(&root.join("abc.txt")).unwrap(), ABC);

      let _ = fs::remove_dir_all(&root);
   }

   #[test]
   fn every_catalog_pack_is_well_formed() {
      for pack in PACKS {
         let parsed = effect_packs::GitHubLink::parse(pack.pinned_link);
         let names: Vec<String> = pack.code_files().map(|file| file_name(Path::new(file.path))).collect();
         let unique: HashSet<&String> = names.iter().collect();

         assert!(parsed.is_ok(), "{} has a link PrismShade can read", pack.id);
         assert!(pack.pinned_link.starts_with(pack.source_url), "{} is pinned on its own page", pack.id);
         assert!(pack.source_url.starts_with("https://github.com/"), "{} comes from its author's GitHub repo", pack.id);
         assert!(!pack.author.is_empty() && !pack.licence.is_empty(), "{} names its author and its licence", pack.id);
         assert_eq!(unique.len(), names.len(), "{} repeats a file name", pack.id);
         assert!(!pack.effect_names().is_empty(), "{} brings no effects", pack.id);

         for file in pack.files {
            let is_hex = file.sha256.len() == 64 && file.sha256.bytes().all(|byte| byte.is_ascii_hexdigit() && !byte.is_ascii_uppercase());

            assert!(is_hex, "{} has a hash that is not lowercase SHA-256 hex", file.path);
         }
      }
   }

   #[test]
   fn the_pinned_link_names_a_full_commit() {
      let reference = QUINT.pinned_link.rsplit('/').next().unwrap();

      assert_eq!(reference.len(), 40);
      assert!(reference.bytes().all(|byte| byte.is_ascii_hexdigit()));
   }

   #[test]
   fn reports_a_missing_pack_and_a_ready_one() {
      let root = scratch_directory("states");
      let shaders = root.join("Shaders");
      fs::create_dir_all(&shaders).unwrap();

      let empty = inspect(&shaders, &TEST_PACK);

      assert_eq!(empty.state, PackState::Missing);
      assert_eq!(empty.missing, ["Test.fx", "Test.fxh"]);

      write_release(&shaders.join("Test"));

      let ready = inspect(&shaders, &TEST_PACK);

      assert_eq!(ready.state, PackState::Ready);
      assert!(ready.missing.is_empty() && ready.changed.is_empty());

      let _ = fs::remove_dir_all(&root);
   }

   #[test]
   fn reports_a_pack_with_a_file_missing_as_partial() {
      let root = scratch_directory("partial");
      write(&root.join("Test/Shaders/Test.fx"), "abc");

      let inspection = inspect(&root, &TEST_PACK);

      assert_eq!(inspection.state, PackState::Partial);
      assert_eq!(inspection.missing, ["Test.fxh"]);

      let _ = fs::remove_dir_all(&root);
   }

   #[test]
   fn reports_an_edited_copy_even_when_a_release_copy_sits_beside_it() {
      let root = scratch_directory("changed");
      write_release(&root.join("Test"));
      write(&root.join("Test/Test.fx"), "abc patched");

      let inspection = inspect(&root, &TEST_PACK);

      assert_eq!(inspection.state, PackState::Changed);
      assert_eq!(inspection.changed, [PathBuf::from("Test/Test.fx")]);

      let _ = fs::remove_dir_all(&root);
   }

   #[test]
   fn ignores_files_of_other_names_and_hidden_folders() {
      let root = scratch_directory("others");
      write(&root.join("Other/Other.fx"), "something");
      write(&root.join(".hidden/Test.fx"), "abc");

      assert_eq!(inspect(&root, &TEST_PACK).state, PackState::Missing);

      let _ = fs::remove_dir_all(&root);
   }

   #[test]
   fn accepts_the_release_exactly() {
      let tree = scratch_directory("verify-ok");
      write_release(&tree);

      assert_eq!(verify_tree(&TEST_PACK, &tree), Ok(()));

      let _ = fs::remove_dir_all(&tree);
   }

   #[test]
   fn rejects_a_download_with_an_altered_file() {
      let tree = scratch_directory("verify-altered");
      write_release(&tree);
      write(&tree.join("Shaders/Test.fx"), "abd");

      let refusal = verify_tree(&TEST_PACK, &tree).unwrap_err();

      assert!(refusal.contains("Shaders/Test.fx"), "{refusal}");
      assert!(refusal.contains("nothing was installed"), "{refusal}");

      let _ = fs::remove_dir_all(&tree);
   }

   #[test]
   fn rejects_a_download_with_a_file_added_or_left_out() {
      let extra = scratch_directory("verify-extra");
      write_release(&extra);
      write(&extra.join("Shaders/Extra.fx"), "abc");

      let short = scratch_directory("verify-short");
      write_release(&short);
      fs::remove_file(short.join("Shaders/Test.fxh")).unwrap();

      for tree in [&extra, &short] {
         let refusal = verify_tree(&TEST_PACK, tree).unwrap_err();

         assert!(refusal.contains("different files"), "{refusal}");
      }

      let _ = fs::remove_dir_all(&extra);
      let _ = fs::remove_dir_all(&short);
   }

   #[test]
   fn keeps_an_edited_copy_in_the_backups_before_a_repair() {
      let root = scratch_directory("backup");
      let shaders = root.join("Shaders");
      let staging = root.join("Importing");
      let backups = root.join("Backups");
      let record = root.join("Imported packs.json");
      let folders = Folders { shaders: &shaders, staging: &staging, backups: &backups, record: &record };

      write_release(&shaders.join("Test"));
      write(&shaders.join("Test/Test.fx"), "my edit");

      let changed = inspect(&shaders, &TEST_PACK).changed;

      back_up(&folders, &TEST_PACK, &changed).unwrap();

      let saved: Vec<PathBuf> = files_below(&backups);

      assert_eq!(saved.len(), 1, "{saved:?}");
      assert!(saved[0].to_string_lossy().starts_with("Test before repair "), "{saved:?}");
      assert!(saved[0].ends_with("Test/Test.fx"), "{saved:?}");
      assert_eq!(fs::read_to_string(backups.join(&saved[0])).unwrap(), "my edit");

      let _ = fs::remove_dir_all(&root);
   }

   #[test]
   fn backs_up_nothing_when_nothing_was_edited() {
      let root = scratch_directory("no-backup");
      let shaders = root.join("Shaders");
      let backups = root.join("Backups");
      let staging = root.join("Importing");
      let record = root.join("Imported packs.json");
      let folders = Folders { shaders: &shaders, staging: &staging, backups: &backups, record: &record };

      back_up(&folders, &TEST_PACK, &[]).unwrap();

      assert!(!backups.exists());

      let _ = fs::remove_dir_all(&root);
   }

   #[test]
   fn lists_the_catalog_with_effect_names() {
      let root = scratch_directory("list");
      let entries = list(&root.join("missing"));

      assert_eq!(entries.len(), PACKS.len());
      assert_eq!(entries[0].id, "quint");
      assert_eq!(entries[0].state, PackState::Missing);
      assert!(entries[0].effects.contains(&"qUINT_ssr.fx".to_string()));
      assert!(entries[0].effects.contains(&"qUINT_mxao.fx".to_string()));
      assert_eq!(entries[0].effects.len(), 7);

      let _ = fs::remove_dir_all(&root);
   }

   // Reaches GitHub, so it only runs when asked: cargo test -- --ignored
   #[test]
   #[ignore]
   fn installs_qunit_from_github_checks_it_and_repairs_an_edit() {
      let root = scratch_directory("github");
      let shaders = root.join("Shaders");
      let staging = root.join("Importing");
      let backups = root.join("Backups");
      let record = root.join("Imported packs.json");
      let folders = Folders { shaders: &shaders, staging: &staging, backups: &backups, record: &record };

      let installed = install(&folders, "quint").unwrap();

      assert_eq!(installed.folder, "qUINT");
      assert_eq!(installed.effects, 7);
      assert!(shaders.join("qUINT/Shaders/qUINT_ssr.fx").is_file());
      assert_eq!(inspect(&shaders, &QUINT).state, PackState::Ready);

      write(&shaders.join("qUINT/Shaders/qUINT_ssr.fx"), "patched");

      let edited = inspect(&shaders, &QUINT);

      assert_eq!(edited.state, PackState::Changed);

      let repaired = install(&folders, "quint").unwrap();

      assert!(repaired.updated);
      assert_eq!(inspect(&shaders, &QUINT).state, PackState::Ready);
      assert_eq!(files_below(&backups).len(), 1, "the edited copy was kept");

      let _ = fs::remove_dir_all(&root);
   }

   // Reaches GitHub. A hash that is wrong stands for a download that was altered.
   #[test]
   #[ignore]
   fn installs_nothing_when_a_downloaded_file_does_not_match() {
      const TAMPERED: CatalogPack = CatalogPack {
         files: &[
            PackFile { path: "README.md", sha256: "0000000000000000000000000000000000000000000000000000000000000000" },
            QUINT.files[1],
            QUINT.files[2],
            QUINT.files[3],
            QUINT.files[4],
            QUINT.files[5],
            QUINT.files[6],
            QUINT.files[7],
            QUINT.files[8],
         ],
         ..QUINT
      };

      let root = scratch_directory("github-tampered");
      let shaders = root.join("Shaders");
      let staging = root.join("Importing");
      let backups = root.join("Backups");
      let record = root.join("Imported packs.json");
      let folders = Folders { shaders: &shaders, staging: &staging, backups: &backups, record: &record };

      let refusal = install_pack(&folders, &TAMPERED).unwrap_err();

      assert!(refusal.contains("README.md") && refusal.contains("doesn't match"), "{refusal}");
      assert!(files_below(&shaders).is_empty(), "nothing was installed");

      let _ = fs::remove_dir_all(&root);
   }

   // Reaches GitHub. Prints the link and file hashes for a commit of a pack's repo, ready to paste
   // into the catalog when the devs repin (docs/OPERATIONS.md). It uses the importer's own rule
   // for which files an install holds, and installs nothing:
   //    PRISMSHADE_PACK=quint PRISMSHADE_COMMIT=<40 hex> cargo test prints_the_pin -- --ignored --nocapture
   #[test]
   #[ignore]
   fn prints_the_pin_for_a_commit() {
      let id = std::env::var("PRISMSHADE_PACK").expect("PRISMSHADE_PACK names a catalog pack");
      let commit = std::env::var("PRISMSHADE_COMMIT").expect("PRISMSHADE_COMMIT is a full commit hash");
      let is_full_commit = commit.len() == 40 && commit.bytes().all(|byte| byte.is_ascii_digit() || (b'a'..=b'f').contains(&byte));

      assert!(is_full_commit, "PRISMSHADE_COMMIT must be 40 lowercase hex digits, not a branch or a short hash");

      let pack = find(&id).unwrap();
      let link = format!("{}/tree/{commit}", pack.source_url);
      let root = scratch_directory("repin");
      let shaders = root.join("Shaders");
      let staging = root.join("Importing");
      let backups = root.join("Backups");
      let record = root.join("Imported packs.json");
      let folders = Folders { shaders: &shaders, staging: &staging, backups: &backups, record: &record };
      let printed = RefCell::new(String::new());

      let outcome = effect_packs::import_link_checked(&folders, &link, &|tree| {
         let mut text = format!("pinned_link: \"{link}\",\nfiles: &[\n");

         for path in effect_packs::wanted_files(tree).map_err(|error| error.to_string())? {
            let hash = hash_file(&tree.join(&path)).map_err(|error| error.to_string())?;

            text.push_str(&format!("   PackFile {{ path: \"{}\", sha256: \"{hash}\" }},\n", path.to_string_lossy()));
         }

         text.push_str("],\n");
         *printed.borrow_mut() = text;

         Err("printed".to_string())
      });

      assert_eq!(outcome.unwrap_err(), "printed");
      assert!(files_below(&shaders).is_empty(), "nothing was installed");
      println!("{}", printed.borrow());

      let _ = fs::remove_dir_all(&root);
   }

   #[test]
   fn refuses_a_pack_it_does_not_know() {
      assert!(source_url("nothing").is_err());
      assert_eq!(source_url("quint"), Ok("https://github.com/martymcmodding/qUINT"));
   }
}
