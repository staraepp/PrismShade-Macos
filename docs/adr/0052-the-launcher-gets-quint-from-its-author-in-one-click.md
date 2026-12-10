# ADR 0052: The launcher gets qUINT from its author in one click

Status: accepted

Date: 2026-10-13

Builds on [ADR 0012](0012-effect-packs-import-into-the-shaders-folder.md), whose importer it
reuses.

## Context

qUINT (screen-space reflections, ambient occlusion, depth of field, bloom, sharpening, debanding
and grading) is the effect pack the devs' presets lean on most. Getting it meant knowing its
GitHub address and pasting it into Settings, Effects. A preset that arrived without it listed
the missing files on the Presets page and offered nothing to do about it.

qUINT's files carry "Copyright (c) Pascal Gilcher / Marty McFly. All rights reserved." and the
repo has no licence file. Its README says it "is among the repositories listed in the ReShade
installer, so it can be installed and registered during ReShade installation directly", and
ReShade's own installer downloads it from the author's repo at install time. Bundling or
mirroring it in PrismShade would be redistribution the author has not granted. Two patched
copies of its SSR and MXAO files, found in the devs' Shaders folder on 2026-10-12, caused looks
that were blamed on the shaders and the presets, so a copy that differs from the author's
release is worth saying out loud.

## Decision

- The launcher knows a short catalog of packs (`src-tauri/src/effect_catalog.rs`), each with the
  author, a licence line, the author's page, a link to the author's repo at one full commit, and
  the SHA-256 of every file that commit installs. qUINT is pinned to
  `98fed77b26669202027f575a6d8f590426c21ebd` (2023-07-22, the last commit at the time), hashed
  from a download of that commit, whose files match the devs' stock qUINT copies byte for byte.
- Getting a pack downloads that commit's archive from `github.com` with the existing importer,
  and installs nothing unless the download holds exactly the pinned file set with every hash
  matching. A mismatch or an extra or missing file is refused with a message that nothing was
  installed. The files are the author's release, never copied into this repo, mirrored, or
  altered. The pack lands where a pasted link would put it (`Shaders/qUINT/`, marker key
  `github:martymcmodding/quint`), so a link import of the same repo updates it.
- State is read from the Shaders folder by file name, anywhere inside, as presets and
  `#include` find files: `missing` (none of its effects), `partial` (some, or its common
  header), `changed` (all, but a copy of one of its effects or headers differs from the
  release; any differing copy counts, since the runtime may load either) and `ready`.
- Repair is the same install. Before it runs, every differing copy goes to
  `~/Library/Application Support/PrismShade/Backups/Shaders/qUINT before repair <time>/`, under
  its path in the Shaders folder.
- Surfaces: Settings, Effects, "Get effects", with the author's name, the licence line, "View on
  GitHub" and "Use a ZIP instead" (the existing zip import, for when GitHub cannot be reached);
  Home and the Presets page show a card, "Your preset needs qUINT", when the preset in use (Home)
  or any preset (Presets) names effect files that only a catalog pack that is not installed
  brings.
- The pin moves only when the devs choose, by repinning the commit and recomputing the hashes in
  one change. The launcher does not follow the author's branch.

## Consequences

- A first-time user presses one button and gets qUINT as its author published it, from the
  author's own page, with the author named and the licence stated, as ReShade's installer does.
  This is not a legal opinion; the catalog never holds another author's files.
- An author who updates qUINT is not picked up until the devs repin. A newer copy installed by
  hand shows as `changed`, and Repair puts the pinned release back (keeping the newer copy in the
  backups).
- Other packs follow the same entry shape, one reviewed entry each. Packs whose licence forbids
  anything but the author's own links, or non-commercial or no-derivative terms, are not added
  without the devs deciding on those terms first, and a permission message to the author where
  their licence asks for one.
- A download needs the internet; the ZIP route is the offline path and is not hash-checked.
- Verified here: the hashes against the commit's archive, the unit tests (state detection,
  refusing altered, extra and missing files, the backup) and two tests run against GitHub (a real
  install and repair; a wrong hash installs nothing). The cards were checked in the browser
  preview only; the packaged app was not run.
