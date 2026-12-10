# Runtime loaders

A loader is the only part of the project that knows how the PrismShade runtime enters the
Roblox client. Rendering, hooking, and the dev-run verification gates never depend on a
specific loading mechanism. Swapping or adding a loader touches this directory and one
CMake branch; nothing else changes.

The active loader is selected with `PS_LOADER` (default `dyld-insert`). The same value
selects both halves of the loader, so the load banner and dev-run gates confirm that the
runtime entered through the loader that was requested.

```text
tools/psdev run / build/launch.sh
   -> build/loaders/select.sh           resolves PS_LOADER
   -> build/loaders/<name>/loader.sh    delivery: prepare the client, then launch it
      -> client process
         -> engine/loaders/<entry>      in-process entry selected by CMake PS_LOADER
            -> ps_runtime_start()       stable runtime entry (engine/runtime/PSRuntime.h)
```

## Available loaders

| Loader | Delivery | Runtime entry |
| --- | --- | --- |
| `dyld-insert` | Ad-hoc re-signs the client without the hardened runtime, then execs `RobloxPlayer` with `DYLD_INSERT_LIBRARIES`. Persistent mode adds a weak load command with `loadcmd.pl`. See [SIGNING-NOTES.md](dyld-insert/SIGNING-NOTES.md). | `engine/loaders/PSConstructorEntry.mm` |
| `game` | Any inspected game named by `PS_GAME_APP`. The game inspector picks the delivery: `DYLD_INSERT_LIBRARIES`, or an LLDB attach after a store hand-over, with an ad-hoc re-sign first only after `PS_CONFIRM_RESIGN=1`. See [ADR 0036](../../docs/adr/0036-games-are-inspected-before-the-runtime-loads.md). | `engine/loaders/PSConstructorEntry.mm` |

## Delivery contract

`build/loaders/<name>/loader.sh` is an executable script implementing these commands:

| Command | Contract |
| --- | --- |
| `describe` | Print one line: the loader name and a short description. |
| `status` | Exit 0 when the client is ready for this loader, otherwise nonzero. Print one line explaining the state either way. Must not modify anything. |
| `prepare` | Make the client ready for this loader. Must be idempotent and safe to repeat after every client update. |
| `launch <dylib> [client-args...]` | Start the client with the runtime loaded from `<dylib>`, forwarding client arguments. Must `exec` into the client process so the caller's PID is the client PID. |

`ROBLOX_APP` overrides the client bundle path (default `/Applications/Roblox.app`). A normal
launch of that bundle must remain vanilla: loading happens only through `launch`, unless the
devs turned on persistent mode with the optional commands below (ADR 0058).

A loader may also implement persistent mode, which keeps the runtime in a client opened any
other way:

| Command | Contract |
| --- | --- |
| `persist <dylib>` | Make a normal launch of the client load the runtime at the absolute path `<dylib>`. Idempotent. Must fail open: a missing runtime must not stop the client. Refuse while the client is open. |
| `unpersist` | Undo `persist`, leaving the client as `prepare` leaves it. Idempotent. |
| `persistent-status <dylib>` | Read only. Exit 0 and print one line when a normal launch loads that runtime, nonzero otherwise. |

A loader without persistent mode prints `unsupported` and exits 3 for all three. The launcher
reads the exit status and the line, and never names the mechanism.

The `PS_*` launch probes (`PS_CONFIG`, `PS_LUT_FILE`, `PS_AO_ENABLED`, and similar) reach the
runtime through the client environment. A loader that launches the client inherits them
automatically. A loader that cannot pass environment to the client loses those probes and
must document that limitation.

## Runtime entry contract

Every loader ends by calling `ps_runtime_start` exactly once inside the client, passing its
loader name in `PSRuntimeStartInfo`. Repeated calls are ignored. The runtime writes the load
banner, installs the CAMetalLayer hook, and starts parameters, config, LUTs, and the UI. It
never branches on the loader name; the name is recorded for diagnostics only.

Loaders that map the dylib before or during client startup (environment insertion, a load
command added to the binary, or a launcher stub that loads it) reuse the constructor entry.
A loader that needs a different trigger adds its own entry source under `engine/loaders/`.

## Adding a loader

1. Create `build/loaders/<name>/loader.sh` implementing the delivery contract, plus any
   files it needs (entitlements, notes) in the same directory.
2. Append `<name>` to `PRISMSHADE_KNOWN_LOADERS` in `CMakeLists.txt` and add an
   `PS_LOADER STREQUAL "<name>"` branch naming its entry source.
3. Add a row to the table above.
4. Run `PS_LOADER=<name> PS_PROFILE=strict ./tools/psdev verify`, then
   `PS_LOADER=<name> ./tools/psdev run` for the positive controls: the PID-scoped banner
   must report `loader=<name>`, followed by the hook control and the stability window.

`tools/verify_repository.py` fails when a loader has a delivery script without a CMake entry
branch, or the reverse.
