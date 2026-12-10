# ADR 0011: Depth-of-field effects read depth as distance in every preset

Status: accepted

Date: 2026-09-27

Supersedes the part of ADR 0010 that gave depth-of-field effects Roblox's depth unchanged
in presets without Real distances. Everything else in ADR 0010 stands.

## Context

The devs found qUINT's depth of field leaving the background sharp with every preset they
tried. ReShade's linearization assumes a near plane of 1 unit, and Roblox's is 0.1 studs, so
on Roblox's curve with a far plane of 1000 a linearized depth of 0.1 is about 11 studs. The
presets keep qUINT's default Hyperfocal depth of 0.1, and qUINT treats everything past it as
equally far. With the camera focused about 9 studs out, as the depth probe logged in play,
the far blur tops out at about 7% of its radius, a pixel or two at most. The devs asked for a fix
in the runtime rather than in each preset.

Moving every effect to distance (ADR 0009) fixes depth of field but changes Windows-tuned
MXAO and SSR, which is why ADR 0010 made Roblox's own curve the default. Focus and
hyperfocal settings are distances the camera sees, and on distance they behave as their
controls say; the settings of the other effects were tuned on the curve.

## Decision

- Depth-of-field effects read depth as distance (ADR 0009's encoding) in every preset,
  whether Real distances is on or off. They are matched by file name, ignoring case:
  `CinematicDOF.fx`, `DOF.fx`, `FocalDOF.fx`, `LightDoF.fx`, `Pirate_Depth_DOF.fx` and
  `qUINT_dof.fx`, the depth-of-field effects in the devs' effect library.
- Every other effect keeps ADR 0010: Roblox's depth unchanged unless the preset turns on
  Real distances.
- The runtime picks the depth for each technique, so one frame can carry both.

## Consequences

- Depth of field blurs the background with presets made on Windows. It no longer matches
  Windows, where the effect reads Roblox's own curve; by the numbers above the same settings
  would leave the background about as sharp there, but that has not been checked.
- A depth-of-field effect under another file name reads Roblox's depth unchanged until it
  is added to the list.
- A depth-of-field effect whose `RESHADE_DEPTH_*` definitions don't fold to a number gets
  no depth in every preset, where before it got Roblox's depth unchanged.
- Presets that raised Hyperfocal depth to work on Roblox's curve now blur more, since
  their focus settings are read as distance.
- Every frame with a depth-of-field effect needs the clip planes.
