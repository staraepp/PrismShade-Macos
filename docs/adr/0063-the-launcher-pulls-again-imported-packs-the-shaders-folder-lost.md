# ADR 0063: The launcher pulls again imported packs the Shaders folder lost

Status: accepted

Date: 2026-10-17

## Context

Effects only load from the Shaders folder (ADR 0006), and packs reach it through imports
(ADR 0012). When a pack's folder or one of its `.fx` files goes missing, through a cleanup,
a Finder slip, a sync tool or a half-copied folder, presets that use it stop loading their
effects until the pack is imported again by hand. The devs asked for the launcher to notice
and pull the files again, so a damaged Shaders folder works again without anyone importing
by hand.

Effect packs are pulled from their authors and never bundled. A pack the devs
imported from a link names the author's source, so pulling it again from that link is the
same import they already chose.

## Decision

- Every import from a link is recorded in
  `~/Library/Application Support/PrismShade/Imported packs.json`, outside the Shaders folder:
  its source key, label, link, folder and the `.fx` files it installed. Packs imported before
  the record existed are added from their `.prismshade-import.json` the first time the check
  runs.
- The check runs when the launcher starts, while no Play is active and Roblox is closed, off
  the window's thread, and again at Play before Roblox starts. A recorded pack whose folder is
  gone, whose folder now belongs to another source, or that lost any recorded `.fx` file is
  imported again from its link, through the same import (one at a time, staged in `Importing`).
- Only packs imported from a link are pulled. Hand-placed folders and packs picked from the
  Mac have no source to pull from and are left alone.
- A pack removed through the launcher is dropped from the record and stays removed.
- A pull that fails is one line in the global log under `Shaders`; the other packs are still
  repaired and Play goes on. Nothing is shown in the window.

## Consequences

A pack deleted by hand in Finder comes back at the next launcher start or Play; removing it
in the launcher's Settings is the way to remove it for good. A pack whose author deleted or
renamed the repo cannot be repaired, and the log says why each time the check runs. The check
reads the folder listing and the record only, so a complete Shaders folder costs no network
access.
