# ADR 0060: The overlay is drawn in Material 3

Status: accepted

Date: 2026-10-16

Supersedes the overlay's look in [ADR 0034](0034-the-simple-view-is-a-sidebar-shell.md): the
shell stays, its colours, shapes, type and controls change. The advanced view's navigation is
superseded for the Material style only.

## Context

The overlay is a translation of ReShade's: square corners, a blue flat palette, a system font,
Fork Awesome icons, ReShade's tab strip in the advanced view. ADR 0034 put a sidebar around the
simple view, but the controls inside it were still ReShade's. The devs asked for the overlay to
stop looking like ReShade and to take the whole of Material 3: the simple and the advanced view,
before the launcher and the Games app follow.

## Decision

- `PS_STYLE_MATERIAL` is a new global style, the default for new preferences. The ReShade
  styles stay selectable in Settings. A preferences file written before this keeps what the devs
  chose themselves and moves only the stock ReShade style (and the old default font) over, once,
  recorded by an `ui_revision` key.
- The colours are a Material 3 scheme made from one seed colour, the accent. `PSMaterialColor`
  is a port of Google's HCT colour space and tonal palettes, with no ImGui in it, and is
  tested against the baseline scheme the library makes for `#6750A4`. The scheme is dark or
  light (`material_dark`), and its roles (primary, secondary container, surface containers,
  outline, error) fill the ImGui style and the shell's surfaces.
- Shapes and sizes are in dp, a sixteenth of the font height, so one set of sizes follows the
  font: pill buttons, 12 dp cards and popups, 8 dp fields, state layers of 8, 10 and 16 percent.
- Type is Jua, the typeface the launcher already uses, with a larger Jua for page titles. Jua
  is not bundled: the launcher pulls `Jua.ttf` and its licence (SIL OFL 1.1) from
  `google/fonts`, pinned to one commit and one SHA-256, into the fonts folder when it is
  installed, and the overlay finds it there like any font the devs add. It has one weight and
  only the Latin letters, so Roboto Regular is merged in behind it for the glyphs it lacks. At the
  same pixel height Jua is about a fifth wider and a sixth taller in capitals than Roboto, which
  overflowed every field laid out for Roboto, so its glyphs are baked at 88 percent of the layout
  size while the font keeps the full size for its line height and everything taken from it (dp,
  frame heights); its capitals and the icons are centred in the line box from its metrics. Until
  Jua has arrived, or if it cannot be pulled, the overlay draws in Roboto, which is bundled
  (Apache 2.0) with Roboto Medium for labels, so it never starts without a Material font. Icons
  are Material Icons Outlined, bundled (Apache 2.0), merged into the text fonts for icons inside a
  label and baked separately at 24 dp for the rail. Both replace Fork Awesome. Another font
  chosen in Settings still works; labels then keep its single weight.
- Under the Material style both views use the rail shell. The advanced view's rail adds
  Legacy, Statistics and Log, and the foot button reads Simple view. The other styles keep
  ReShade's tab strip for the advanced view.
- Controls are drawn by `ui/widgets/PSMaterialWidgets`: buttons in four emphasis levels, a
  checkbox, a radio button, a slider with a thin track, a round handle and its value in a column
  beside the track, a switch, segmented buttons, step buttons, a thin progress bar. Each takes the arguments of the ImGui widget it
  stands for and hands them straight to ImGui unless the Material style is active. ImGui still
  lays out, hit-tests and edits the checkbox and radio button, which are drawn without a frame
  of their own and painted over. The slider is ImGui's slider or drag field rebuilt from the same
  internals (`SliderBehavior`, `DragBehavior`, `TempInputScalar`) with the pointer mapped onto the
  track alone, so typing a value, keyboard navigation and drag speed are unchanged. A button given
  a width keeps its padding only as far as leaves its label room to be centred (ImGui puts a label
  wider than the padded button at the left padding edge), and text that does not fit its room ends
  in an ellipsis (`ps_md_text_fit`, `ps_md_fit_text`) instead of running off the window. Dear ImGui
  itself is not patched.

## Consequences

- Every page uses the wrappers instead of calling ImGui's widgets directly, so a page written
  with the raw widget still works but looks like ReShade.
- The scheme is cached on seed and brightness, so applying the style every frame costs a
  comparison.
- Roboto and the icon font add about 1 MB to the library and a few hundred kilobytes to the
  atlas; Fork Awesome's 219 KB goes away. Jua adds nothing to the library; the launcher's first
  launch after an install needs the network once to pull its 2 MB. The pulled file is read through
  the same font check as any font in the folder, and a file already named `Jua.ttf` is never
  replaced.
- The font folder the launcher fills is `Application Support/PrismShade/fonts`, shared by every
  game, and the overlay also reads a game's own fonts folder, where a font of the same name wins.
- Checked in the offscreen overlay preview in the dark and light schemes and by
  `prismshade_ui_layout` (the shell, the widgets and the surfaces under both styles). It has
  not been seen in a game.
