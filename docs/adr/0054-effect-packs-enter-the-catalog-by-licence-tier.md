# ADR 0054: Effect packs enter the one-click catalog by licence tier

Status: accepted

Date: 2026-10-14

Builds on [ADR 0052](0052-the-launcher-gets-quint-from-its-author-in-one-click.md), whose
catalog and pinning it governs.

## Context

The catalog holds one pack, qUINT. Each pack added is a statement PrismShade makes about
its author's terms, and the library the devs use holds 48 packs with very different ones.
A keyword audit of that library on 2026-10-13 (a heuristic, not legal review) found 21
packs with a permissive licence file (MIT, BSD, CC0), 5 under GPL, 4 whose licence file says
all rights reserved (LumeniteFX, METEOR, iMMERSE, ZenteonFX), and 18 with no licence file
(qUINT, reshade-shaders, Depth3D, GShade-Shaders, AstrayFX, fubax and others). Per-file
headers carry non-commercial, no-derivative or share-alike marks in AstrayFX, Depth3D,
fubax, GShade-Shaders, RSRetroArch, Barbatos, CShade, Stormshade and reshade-shaders-legacy.

Two of those licences ask for something specific. iMMERSE and METEOR (Pascal Gilcher) say
public propagation is forbidden, independently hosting a copy is prohibited and parts may not
be used in another project without permission. ZenteonFX and LumeniteFX (AGNYA licence)
allow redistribution only through the author's official links and require "websites and
blogs collecting projects similar to this project" to ask permission before listing it; a
PrismShade catalog may count as one.

ADR 0052 said the pin moves only when the devs choose, but not how to move it without a
mistake, and not which packs may be added.

## Decision

A pack is placed in one tier when its entry is written, from its licence file, its file
headers, and whether its author lists the repo in ReShade's own installer
(`EffectPackages.ini` on the `list` branch of `crosire/reshade-shaders`). The reading goes in
the entry's licence line, the text the Get effects card shows.

| Tier | The terms | What PrismShade does |
| --- | --- | --- |
| Open | A licence that permits copying: MIT, BSD, CC0, GPL, CC BY, public domain | May be offered. A first-run Starter set may preselect these once that step exists. |
| Author-listed | No licence file or "all rights reserved", but the author lists the repo in ReShade's installer and nothing in the terms forbids a link to it | One click, never preselected. The card names the author and the licence line. qUINT is here. |
| Non-commercial | Licence or headers carry NC, and possibly ND or SA, marks | One click only while PrismShade is free and non-commercial (see Assumptions). Never preselected. The card names the terms. |
| Permission first | The terms ask for permission, forbid independent hosting, or ask collections to ask | Not in the catalog until the author's permission is recorded in `docs/REFERENCES.md` with its date and channel. People can still import their own copy by link, folder or ZIP (ADR 0012); that stays their act, and PrismShade does not offer it. |

In every tier, and always:

- A pack is downloaded from its author's own GitHub repo at one full commit, checked against
  the SHA-256 of every file, and never bundled, mirrored, hosted or modified. A download that
  does not match installs nothing.
- An entry names the author, a licence line, the author's page and the pinned commit, and
  every file's hash. `every_catalog_pack_is_well_formed` rejects an entry that lacks any, or
  whose repo is not on `github.com`.
- Nothing follows a branch. A newer upstream commit is not adopted until the devs repin.

Repinning is one change by the devs' decision:

1. Run `PRISMSHADE_PACK=<id> PRISMSHADE_COMMIT=<40-hex commit> cargo test prints_the_pin
   -- --ignored --nocapture` in `launcher/src-tauri`. It downloads that commit, applies the
   importer's own rule for which files an install holds, and prints the `pinned_link` and
   every `PackFile` line to paste in. It installs nothing and refuses a branch name or a
   short hash.
2. Read what changed between the old and the new commit, including the licence and the file
   headers. A licence change on the author's side can move the pack to another tier, or out
   of the catalog.
3. Run the two live tests in `effect_catalog` (`cargo test effect_catalog -- --ignored`), and
   for qUINT check the presets again against the pinned release.
4. Update the commit in `docs/REFERENCES.md` in the same change.

## Assumptions to confirm

- PrismShade stays free and non-commercial. The devs confirmed on 2026-10-14 that they are not
  making it monetizable, and that it has a userbase. The rule stands: if it ever takes money (paid
  features, a paid tier, ads), the Non-commercial entries leave the catalog in the same change. A
  userbase means each catalog entry reaches many people, so the Permission-first tier's rule of
  asking before listing matters more here than it would for a private tool.
- The tiers are a reading of licence texts, not legal advice. The devs may choose stricter
  ones, and a pack's author may answer differently.
- The permission message to qUINT's author (draft in the devs' hands, not sent) has no answer
  yet. ADR 0052 stands without one; if the author objects, the button goes.

## Consequences

- This ADR adds no pack. The catalog is still qUINT alone, and no other pack has been chosen.
  Open-tier packs are the natural next ones, one reviewed entry each.
- The four Permission-first packs the devs use most (iMMERSE, METEOR, ZenteonFX, LumeniteFX)
  stay a manual import until their authors say yes.
- An author who changes a licence after a pin is not noticed until the next repin. The repin
  review is the checkpoint, so a pin the devs leave alone also leaves its terms unread.
- Repinning is mechanical, so a mistake in a hash or a file list fails the install test
  instead of reaching a tester.
- Verified here: for qUINT's pinned commit the helper prints exactly the nine hashes the
  catalog holds, and it refuses a branch name and an unknown pack. The catalog unit tests
  pass. The Non-commercial and Permission-first tiers have no entries to run.
