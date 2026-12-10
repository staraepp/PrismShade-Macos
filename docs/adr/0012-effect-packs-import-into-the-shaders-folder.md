# ADR 0012: Effect packs import into the Shaders folder

Status: accepted

Date: 2026-09-27

## Context

The devs asked for a part of the launcher's Settings where people import `.fx` effects from
their files or from GitHub links, so adding effects needs no Finder work. ADR 0006 made the
Shaders folder the one place the runtime searches for effects and textures, recursively, and
said an installer would install there. On the devs' Mac that folder holds 47 packs, each a
folder with its own `Shaders` and `Textures`. Their `#include` lines name `.fxh` headers
1,378 times, `.h` files 7 times and `.fx` files twice, and their textures are `.png` and
`.jpg`; the runtime's image loader also reads BMP, TGA, GIF, HDR, PSD, DDS and `.cube`. Most effects need headers and
textures from their own repo, so one `.fx` alone often fails to compile.

The devs chose: GitHub repos, folders and single files; `.fx` and `.fxh` files, a `.zip` or a
folder from the Mac; importing the same pack again updates it; and Settings lists imported
packs with a way to remove them.

## Decision

- Each import becomes one folder in the Shaders folder, named after its source: the repo, the
  linked folder (the repo's name when that folder is called `Shaders`), the linked file, the
  picked folder or the `.zip`. Loose `.fx` and `.fxh` files all go into one folder, `My
  effects`, and add to it.
- A `.prismshade-import.json` file in the folder records the source, its label and link, and
  the import time. Folders without it were placed by hand, and the launcher never lists or
  removes them.
- The same source is the same pack whatever the branch: the owner and repo, ignoring case,
  and the path inside it, or the name of a picked folder or `.zip`. Importing it again
  replaces its folder. A hand-placed folder of the same name is moved to
  `~/Library/Application Support/PrismShade/Backups/Shaders` and replaced; a folder another
  source imported keeps its name, and the new pack takes the next free `Name 2`.
- Only effects (`.fx`), headers (`.fxh`, `.h`), textures the runtime reads, and notes (`.md`,
  `.txt`, and files such as `LICENSE` without an extension) are copied, with their folder
  structure, so includes beside an effect still resolve. Hidden files, macOS zip metadata and
  links are skipped. An import with no `.fx` is refused, except loose files and single-file
  links, which may bring only headers.
- GitHub repos and folders download as the repo archive (`github.com/<owner>/<repo>/archive/
  <ref or HEAD>.zip`), single files from `raw.githubusercontent.com`, through `/usr/bin/curl`
  over HTTPS only, within 5 minutes and 300 MB. `/usr/bin/unzip` unpacks archives that
  unpack to 1 GB at most; it drops absolute paths and `..` parts.
- Downloads and unpacking happen in `~/Library/Application Support/PrismShade/Importing`,
  outside the Shaders folder, and a finished pack moves into place with a rename, so the
  runtime never finds half an import. One import runs at a time.

## Consequences

- An imported repo keeps its headers beside its effects, so its includes resolve as in the
  repo. A single `.fx` link works only when the effect needs nothing else from its repo.
- A branch or tag whose name contains `/` can't be linked through a `tree` or `blob` link:
  the first part after `tree` or `blob` is read as the branch.
- Updating a pack deletes the previous copy of that import; only hand-placed folders are
  backed up.
- Imports work while Roblox is open. The runtime finds new effects when it reloads them; an
  effect compiling from a pack at the moment that pack is replaced can fail and is disabled,
  as any failing effect is.
- A pack that ships a modified `ReShade.fxh` can still provide it to effects in other packs,
  as ADR 0006 describes, unless the official pack is in `Shaders/reshade-shaders`.
