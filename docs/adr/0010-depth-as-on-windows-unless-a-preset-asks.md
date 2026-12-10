# ADR 0010: Effects read depth as on Windows unless a preset asks for distance

Status: accepted

Date: 2026-09-26

Supersedes the part of ADR 0009 that gave every effect and preset depth as distance with no
way to turn it off. The encoding ADR 0009 describes stands, for presets that ask for it.

## Context

After ADR 0009 the devs found MXAO too strong and SSR off, and asked for effects that feel
like ReShade on Windows. Windows presets are tuned on Roblox's own depth: the community's
definitions for Roblox are a far plane of 1000 and reversed depth, the same as here, and
Roblox's near plane is 0.1 studs here (measured) and on Windows (a DevForum report). On
that curve one depth unit near the camera is about 0.1 stud, so values measured in depth
units were tuned for it. The devs' presets set qUINT SSR's field of view to 13.5 and 28.4
degrees against Roblox's roughly 70, and MXAO's radius to 8.6 with an amount of 4.3. With
distances in studs those radii cover about ten times more of the scene, and those fields of
view stretch the geometry SSR rebuilds.

## Decision

- By default effects read Roblox's depth unchanged, as ReShade does on Windows.
- A preset can ask for depth as distance with `PrismShadeRealDepth=1` in its global
  section. Its effects then get ADR 0009's encoding. ReShade's INI code writes back keys
  it never reads (`ini_file.cpp`), so the preset still loads on Windows, with depth as
  there.
- The overlay's Home page has a Real distances checkbox beside Effects over UI. It is saved
  in the current preset, and turning it off removes the key, so a preset that never used it
  stays as it was written.
- Loading a preset applies its choice.

## Consequences

- Windows presets look as they were tuned, MXAO and SSR included.
- qUINT's depth of field clamps at its hyperfocal depth on Roblox's curve, where 0.1 is
  about 11 studs. A preset that wants background blur either raises Hyperfocal depth,
  about 1.0 also working on Windows, or turns on Real distances.
- A preset made for Real distances needs radii, fields of view and fog distances in studs,
  and looks different on Windows.
- Only presets with Real distances on need the clip planes.
