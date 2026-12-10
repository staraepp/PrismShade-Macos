# ADR 0065: Game looks switch the preset by game

Status: accepted

Date: 2026-10-18

## Context

People keep one look for a game they love and another for everything else, and switch by hand
in the overlay each time they join. The devs asked, for the overnight run of 2026-10-17, for
work that makes PrismShade stand out; no other Roblox shader tool found switches looks by game.

The launcher already follows the game a Roblox it started is in, from Roblox's player log, for
Discord presence (ADR 0007), and keeps a history of the games played on the Mac. The runtime
already loads a preset on request, as the overlay's preset list does, and a verification run
can ask for one through `/tmp/prismshade_fx_request`, but only with `PS_FX_CONTROL=1`, which
also opens every other control.

## Decision

- The Presets page gets a Game looks view beside the list: the six most recent games, each
  with a menu of the presets ("Your preset" means no look). Choices are kept in
  `~/Library/Application Support/PrismShade/Game looks.json`. A game is its universe; the place
  stands in when the universe is not known, as the history does.
- A Play with any game look follows the Roblox it starts with its own thread, reading the same
  player log as Discord presence through `roblox_activity`. When Roblox joins a game with a look,
  the launcher asks for that preset; when it leaves, or joins a game without one, it asks for the
  preset that was on before. A join whose log does not name the universe has it looked up, so a
  look follows the game into its other places.
- The launcher remembers its last request until `ReShade.ini` stops naming the preset that was on
  when it was made: until then the runtime has not read it, and the requested preset counts as
  the one on. A teleport (a leave, then a join of the next place) before the runtime read the
  leave therefore still asks for the look again.
- A preset the player picks in game is theirs: when `ReShade.ini` names something other than the
  look the launcher asked for (and no request is unread), nothing is undone on leaving or on
  quitting. When Roblox quits with a look still on, or with a leave still unread, the launcher
  points `ReShade.ini` back at the preset from before.
- While a look is on, the launcher also keeps the look and the preset from before in
  `Game look return.json` beside the looks. If the launcher stops before Roblox quits (Quit
  PrismShade during a game, or a crash), the next launcher puts `ReShade.ini` back once no Play
  is active and Roblox is closed, at the same point that reverts leftover Roblox mods, unless
  `ReShade.ini` names a preset other than the look by then. Any leftover request file is deleted
  there too, so a stale request cannot load a look into a later session.
- The request is a file named `look-request` beside `ReShade.ini`, written whole and renamed in.
  The runtime checks for it every 30th frame, as it does the control request, and takes only
  `preset <absolute path to an .ini or .txt file>` from it (`engine/reshade/PSFXLookRequest`);
  anything else is refused and the file is deleted either way. It logs `LOOK applied`,
  `LOOK failed` or `LOOK ignored` with the file name.
- Nothing about Roblox enters the runtime: it loads a preset it is asked for, from a file the
  launcher owns. Which game is on stays in the launcher, with the rest of Roblox's log reading.

## Consequences

- Game looks need a Roblox the launcher started (or a launcher still running beside it); a Roblox
  opened another way, such as through persistent mode, keeps whatever preset is on.
- A preset loads a moment after the game's join line reaches the log, so the first frames of a
  game can still show the earlier look. Effects the new preset needs that were not compiled yet
  compile then, as with a switch from the overlay.
- Changes on the Presets page apply from the next Play; a running Play keeps the looks it
  started with.
- Any process of the account can write the request file, as it can edit `ReShade.ini` itself; the
  file can only load a preset.
- Checked headless: the request parser's cases in `prismshade_fx_unit_tests` (only absolute
  `.ini`/`.txt` preset loads, one line, short); the switcher's rules in the launcher's Rust tests
  (a look comes on and the old preset comes back, moving between games keeps the first preset to
  return to, a game without a look restores it, a preset the player picked is never undone,
  nothing is asked when the look is already on, a look left on by a stopped launcher is put
  back later and a preset picked since is kept); the matching in Vitest; the view in the browser
  preview. Not yet run with a real Roblox joining and leaving games.
