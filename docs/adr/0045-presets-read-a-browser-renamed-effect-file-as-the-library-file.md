# ADR 0045: Presets read a browser-renamed effect file as the library's file

Status: proposed

Date: 2026-10-10

## Context

A browser names the second download of a file "Name (1).fx". A preset saved on a machine
that holds such a copy names it in its technique lists (`RimLight@Zeal_RimLight (1).fx`) and as
its settings section (`[Zeal_RimLight (1).fx]`). ReShade matches those names to the effect
files it found in the search paths, so the preset works on the machine it was made on, and
nowhere else unless the other machine has a file with the same name.

The devs' copy of Usta's MM2 preset is such a preset. The library holds `Zeal_RimLight.fx`, so
the entry matched no file and RimLight stayed off while the other five techniques ran. The
session log listed RimLight in neither the active nor the rendering effects. Against real
ReShade 6.8.0 on the synthetic scene, with the preset's own values, the missing technique left a
frame that differed by a mean of 1.146 (mid camera) and 2.903 (near camera) of 255, with edge
peaks of 121 and 181.

## Decision

- When a preset is read (at start, on reload and when the preset is switched), each file name it
  names that the library does not have is checked for a browser suffix, a space and a number in
  brackets before the extension (`Name (1).fx`, `Name (12).fx`). If the name without the suffix
  is a library file, the preset reads it as that file: the entries in `Techniques` and
  `TechniqueSorting` and the settings section move to the library's name. The runtime logs
  `PRESET reads <preset name> as <library name>`.
- Nothing is renamed when the library has the name as written, when the library lacks the plain
  file, or when the preset also names the plain file. Two different files are never merged, and
  a name the library cannot resolve stays as the preset wrote it and is reported missing as before.
- Only the bracketed number counts. `Name 2.fx`, `Name(1).fx` and `Name (copy).fx` are other
  files.
- The change is made to the preset in memory. The preset file on disk is rewritten only when
  PrismShade saves it for another reason, and then under the library's names, which is what
  ReShade would write for the file it found.

## Consequences

- Presets made against a renamed download load on a library that holds the plain file. The
  devs' copy of Usta's preset now runs all six techniques.
- A preset saved by PrismShade after such a rename names the plain file. On a machine that holds
  only the renamed copy, that preset no longer matches until the copy is renamed.
- Other renaming patterns (a number without brackets, "copy", a case difference) are not
  resolved. They stay missing, as before.

## Verification

- `prismshade_fx_unit_tests`: `test_renamed_effect_files` covers the suffix rule, the rewrite of
  both lists and the section, and four controls: a library that holds the renamed file as
  written, a library without the plain file, a preset that names both files, and a preset with
  no renamed file. Removing the rewrite, the check for a library file written as is, the check for
  the plain file, the check for a preset that names both, or the bracket rule each fails a check.
- The devs' copy of Usta's preset (original text, `Zeal_RimLight (1).fx`) through the reference
  render host, against real ReShade 6.8.0 running all six techniques: mean difference 0.000 (mid)
  and 0.001 (near), against 1.146 and 2.903 before the change. The log line above appeared.
- Measured headless on an Apple M2 Pro. Not run in Roblox.
