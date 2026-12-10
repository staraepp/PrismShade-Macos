# ADR 0014: Techniques named OS_ are blocked

Status: accepted

Date: 2026-09-29

## Context

On 2026-09-29 the devs reported that any effect named OS_ crashed testers' Macs: the machine
froze and restarted, as in the 2026-09-28 panic report. The only such effect in the devs'
library is AstrayFX's OneShot `SnowScape.fx`, technique `OS_SnowScape`. Its first pass samples a
texture it also renders to. ReShade reports that (error X3020) but still runs the effect, and
under D3D11 the read returns zero; PrismShade binds the texture itself, which Metal leaves
undefined. That is a candidate cause, not a proven one, and running the effect to find out could
take a Mac down.

The devs chose to block these effects and to leave the engine unchanged for now.

## Decision

- A technique whose name starts with OS_, in any case, never runs.
  `ps_fx_technique_block_reason` in `engine/reshade/PSFXBlocklist.cpp` decides and gives the
  reason.
- It stays off whether a preset, its `enabled` annotation, the menu or a toggle key turns it on,
  and the render path skips it as well.
- The overlay draws its switch disabled with "(blocked)" and the reason, and a notice names the
  blocked techniques the preset turns on. The effect still compiles, so its variables and errors
  still show.
- A preset that lists a blocked technique keeps listing it when saved, so it runs again once the
  block is lifted.

## Consequences

- Presets that use OS_ effects look different from Windows until the block is lifted.
- A later ADR lifts the block once an OS_ effect has run on a spare Mac without a crash, or once
  the cause is found and fixed.
- The block does not protect against a crash from an effect with another name.
